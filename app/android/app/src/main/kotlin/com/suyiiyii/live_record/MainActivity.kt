package com.suyiiyii.live_record

import android.Manifest
import android.app.DownloadManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import android.view.WindowManager
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    private var nearby: Nearby? = null  // the add-recorder page's scan, while it is open
    private var picked: MethodChannel.Result? = null  // a web page's file picker, open: its answer (onActivityResult)
    private var folder: Pair<String, MethodChannel.Result>? = null
    private var network: MethodChannel.Result? = null
    private var recorderChannel: MethodChannel? = null
    private var entries: MethodChannel? = null
    private var pendingDeepLink: String? = null

    // Called only by the explicit add flow, from its BLE worker. No confirmation survives a link.
    private fun confirmTransfer(name: String, timeoutMs: Long): Boolean {
        val answer = java.util.concurrent.CompletableFuture<Boolean>()
        var dialog: android.app.AlertDialog? = null
        runOnUiThread {
            if (answer.isDone || isFinishing || isDestroyed || !hasWindowFocus()) {
                answer.complete(false)
                return@runOnUiThread
            }
            dialog = android.app.AlertDialog.Builder(this)
                .setTitle(R.string.recorder_transfer_title)
                .setMessage(getString(R.string.recorder_transfer_message, name))
                .setNegativeButton(android.R.string.cancel, null)
                .setPositiveButton(R.string.recorder_transfer_accept) { _, _ -> answer.complete(true) }
                .setOnDismissListener { answer.complete(false) }
                .show()
        }
        return try { answer.get(timeoutMs, java.util.concurrent.TimeUnit.MILLISECONDS) }
        finally {
            answer.complete(false)
            runOnUiThread { dialog?.dismiss() }
        }
    }

    private fun captureDeepLink(intent: Intent?) {
        val raw = intent?.getStringExtra(LiveSummaryPushReceiver.EXTRA_DEEP_LINK)?.takeIf { it.startsWith("alldayrec://") }
            ?: intent?.getStringExtra("localLink")?.takeIf { it.startsWith("local:") }
            ?: intent?.dataString?.takeIf { it.startsWith("alldayrec://") }
            ?: return
        pendingDeepLink = raw
        recorderChannel?.let { ch -> runOnUiThread { ch.invokeMethod("deepLink", raw) } }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Ownership.migrate(RecordingAccount.prefs(this))
        // configureFlutterEngine can run again for an old task. Only a fresh
        // launch or an actual onNewIntent represents a new user action.
        if (isFreshLaunch(savedInstanceState != null, intent.flags)) {
            SystemEntries.receive(applicationContext, intent)
            captureDeepLink(intent)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        SystemEntries.receive(applicationContext, intent)
        captureDeepLink(intent)
    }

    private fun boot(p: android.content.SharedPreferences): String? =
        p.getString("bleBoot", null)?.takeIf { p.getString("bleAddress", null) == p.getString("bleBootAddress", null) }

    private fun otaTransport(p: android.content.SharedPreferences): String =
        p.getString("bleOtaTransport", null)
            ?.takeIf { p.getString("bleAddress", null) == p.getString("bleOtaTransportAddress", null) }
            ?.takeIf { it == SmpDfu.TRANSPORT_MCUMGR || it == SmpDfu.TRANSPORT_LEGACY }
            ?: SmpDfu.TRANSPORT_LEGACY

    private fun granted(p: String) = checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED

    /** The debug interface's native side, as on iOS (Recorder.debug): on (or off: what it asked dropped, its knobs back),
     *  the log of each call (debug_call), the events since a number (DeviceLog.tap), the bean's session
     *  (BeanDebug.snapshot), an ask of it, the fast transfer stopped, the knobs. */
    private fun debug(a: Map<*, *>): Any? = when (a["action"]) {
        "on" -> {
            val on = a["on"] == true
            DeviceLog.tap = on; BeanDebug.on = on
            if (!on) BeanDebug.reset()
            null
        }
        "log" -> {
            DeviceLog.app(RecorderService.bean?.name ?: DeviceLog.mine(), "debug_call",
                "调试接口：${a["caller"] ?: "?"} ${a["method"] ?: ""} ${a["path"] ?: ""} → ${a["status"] ?: "?"}",
                fields = mapOf("caller" to a["caller"], "method" to a["method"], "path" to a["path"], "params" to a["params"],
                    "status" to a["status"], "result" to a["result"]))
            null
        }
        "events" -> DeviceLog.tapped((a["after"] as? Number)?.toInt() ?: 0).let { (n, e) -> mapOf("next" to n, "events" to e) }
        "state" -> mapOf("bean" to BeanDebug.snapshot, "flags" to BeanDebug.flags(), "queued" to BeanDebug.queued(),
            "phone" to mapOf("vpn" to AndroidNet.vpn(this), "front" to RecorderService.foregroundApp))
        "ask" -> if (RecorderService.bean?.connected != true) mapOf("error" to "permission_denied") else {
            @Suppress("UNCHECKED_CAST") BeanDebug.ask(a["ask"] as? Map<String, Any?> ?: emptyMap())
            mapOf("queued" to BeanDebug.queued())
        }
        "stopWifi" -> (RecorderService.bean?.wifiStep?.get("step") as? String).let { mapOf("stopping" to BeanDebug.halt(it), "step" to it) }
        "flags" -> BeanDebug.set(a["flags"] as? Map<*, *> ?: emptyMap<String, Any?>())
        "frames" -> BeanDebug.framesKept()
        "wire" -> BeanDebug.wireKept()
        else -> mapOf("error" to "unknown")
    }

    // The app's own update (update.dart), downloaded by the system's DownloadManager: it goes on with the app in the
    // background, closed or killed, and resumes after a drop (the server's ETag). Its id and versionCode in "update".
    private val updates get() = getSharedPreferences("update", MODE_PRIVATE)
    private val downloads get() = getSystemService(DownloadManager::class.java)

    /** The update download of versionCode [code]: status (running/waiting/done/failed), bytes so far, size, a failure's reason;
     *  null when there is none (another version's is dropped, one cleared in the system's settings forgotten). */
    private fun updateState(code: Int): Map<String, Any>? {
        val id = updates.getLong("id", -1)
        if (id < 0) return null
        if (updates.getInt("code", 0) != code) return null.also { dropUpdate() }
        downloads.query(DownloadManager.Query().setFilterById(id)).use { c ->
            if (!c.moveToFirst()) return null.also { updates.edit().clear().apply() }
            fun col(k: String) = c.getLong(c.getColumnIndexOrThrow(k))
            val status = when (col(DownloadManager.COLUMN_STATUS).toInt()) {
                DownloadManager.STATUS_SUCCESSFUL -> "done"
                DownloadManager.STATUS_FAILED -> "failed"
                DownloadManager.STATUS_RUNNING -> "running"
                else -> "waiting"  // pending (offline from the start it stays so) or paused: the network, Wi-Fi or a retry
            }
            return mapOf("status" to status, "done" to col(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR),
                         "total" to col(DownloadManager.COLUMN_TOTAL_SIZE_BYTES), "reason" to col(DownloadManager.COLUMN_REASON))
        }
    }

    private fun dropUpdate() {  // the download and its file
        updates.getLong("id", -1).let { if (it >= 0) downloads.remove(it) }
        updates.edit().clear().apply()
        File(getExternalFilesDir(null), "update.apk").delete()  // one left by a download forgotten: the next would be update-1.apk
    }

    private var discovery: ServerDiscovery? = null

    private fun discover(result: MethodChannel.Result) {
        if (discovery != null || (Build.VERSION.SDK_INT >= 37 && !granted(Manifest.permission.ACCESS_LOCAL_NETWORK))) {
            return result.success(emptyList<Any>())
        }
        val nsd = getSystemService(android.net.nsd.NsdManager::class.java)
            ?: return result.success(emptyList<Any>())
        discovery = ServerDiscovery(nsd) { rows ->
            discovery = null
            result.success(rows)
        }
        discovery?.start()
    }

    /** The page gone for good (back, or the system took it), not turned: the debug interface (Dart's) went with its
     *  engine, so the native side's goes too; the recorder service may live on (debugReset() covers a new engine). */
    override fun onDestroy() {
        discovery?.finish()
        network?.success(false)
        network = null
        LiveSummaryPushReceiver.attachFlutterEmitter(null)
        SystemEntries.detach(entries)
        recorderChannel = null
        if (!isChangingConfigurations) debug(mapOf("action" to "on", "on" to false))
        super.onDestroy()
    }

    private var cameraPermission: MethodChannel.Result? = null

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == LOCAL_NETWORK) {
            network?.success(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
            network = null
        }
        if (requestCode == 4) {
            cameraPermission?.success(granted(Manifest.permission.CAMERA))
            cameraPermission = null
        }
    }

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        registerQrScanner(this, engine) { result ->
            when {
                granted(Manifest.permission.CAMERA) -> result.success(true)
                cameraPermission != null -> result.success(false)
                else -> {
                    cameraPermission = result
                    requestPermissions(arrayOf(Manifest.permission.CAMERA), 4)
                }
            }
        }
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)  // the page is meant to be watched
        DeviceLog.start(this, "打开界面")
        val ch = MethodChannel(engine.dartExecutor.binaryMessenger, "live_record/recorder")
        recorderChannel = ch
        entries = MethodChannel(engine.dartExecutor.binaryMessenger, "live_record/entries").also {
            SystemEntries.attach(applicationContext, it)
        }
        LiveSummaryPushReceiver.attachFlutterEmitter { event ->
            runOnUiThread { recorderChannel?.invokeMethod("pushToken", event) }
        }
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                "recordingCopies" -> {
                    val p = RecordingAccount.prefs(this)
                    val root = File(RecordingAccount.external(this), "recordings")
                    val days = RecordingCopies.initialize(this, p, root)
                    val prompt = !p.contains(RecordingCopies.DAYS)
                    RecordingCopies.maintain(root, p)
                    result.success(mapOf("days" to days, "prompt" to prompt, "free" to filesDir.usableSpace,
                        "failed" to (RecordingCopies.pending(File(RecordingAccount.root(this), "chunks")).list()?.isNotEmpty() == true)))
                }
                "setRecordingCopies" -> {
                    val days = call.argument<Int>("days")!!
                    if (days == RecordingCopies.FOLDER) {
                        if (folder != null) return@setMethodCallHandler result.error("busy", null, null)
                        folder = RecordingAccount.scope(this) to result
                        try {
                            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(
                                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION), PICK_FOLDER)
                        } catch (e: Exception) { folder = null; result.error("folder", null, null) }
                    } else {
                        RecordingCopies.save(RecordingAccount.prefs(this), days)
                        result.success(true)
                    }
                }
                "retryCopies" -> {
                    val p = RecordingAccount.prefs(this)
                    val root = File(RecordingAccount.external(this), "recordings")
                    val days = RecordingCopies.initialize(this, p, root)
                    if (days != call.argument<Int>("days")) return@setMethodCallHandler result.success(false)
                    val tree = p.getString(RecordingCopies.TREE, null)
                    val pending = RecordingCopies.pending(File(RecordingAccount.root(this), "chunks"))
                    Thread {
                        val ok = runCatching {
                            for (file in checkNotNull(pending.listFiles())) {
                                check(p.getString(RecordingCopies.TREE, null) == tree)
                                check(p.getInt(RecordingCopies.DAYS, RecordingCopies.FOREVER) == days)
                                RecordingCopies.retry(file, root, days) {
                                    RecordingCopies.export(contentResolver, checkNotNull(tree), it)
                                }
                            }
                        }.isSuccess
                        runOnUiThread { result.success(ok) }
                    }.start()
                }
                "localNetwork" -> {
                    if (Build.VERSION.SDK_INT < 37 || granted(Manifest.permission.ACCESS_LOCAL_NETWORK)) result.success(true)
                    else if (network != null) result.success(false)
                    else {
                        network = result
                        requestPermissions(arrayOf(Manifest.permission.ACCESS_LOCAL_NETWORK), LOCAL_NETWORK)
                    }
                }
                "discoverServers" -> discover(result)
                "rememberMove" -> result.success(RecordingAccount.rememberMove(this, call.argument("from"), call.argument("to")))
                "verifyEd25519" -> {
                    val pub = call.argument<String>("pub")
                    val sig = call.argument<String>("sig")
                    val msg = call.argument<String>("message")
                    result.success(verifyServerEd25519(pub, sig, msg))
                }
                "prepareSwitch" -> {
                    RecorderService.slicer?.requestSeal()
                    RecorderService.uploader?.pauseForSwitch()
                    result.success(true)
                }
                "resumeSwitch" -> {
                    RecorderService.uploader?.resumeAfterSwitch()
                    result.success(true)
                }
                "pauseUpload" -> {
                    val reason = call.argument<String>("reason") ?: "identityChanged"
                    val nowMs = System.currentTimeMillis()
                    val p = RecordingAccount.prefs(this)
                    p.edit().putLong("haltedAt", nowMs).putString("haltedReason", reason).apply()
                    RecorderService.uploader?.pauseForReason(reason, nowMs)
                    result.success(true)
                }
                "startMic" -> {
                    val account = UploadTarget.from(call.argument("server"), call.argument("token"))
                    if (account == null)
                        return@setMethodCallHandler result.error("connectionRequired", null, null)
                    if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
                        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
                    if (!granted(Manifest.permission.RECORD_AUDIO))
                        return@setMethodCallHandler result.error("permission", null, null)
                    RecordingAccount.bind(
                        this,
                        account,
                        call.argument("accountId"),
                        allowGlancePoll = call.argument<Boolean>("pollTalk"),
                        hasUploadToken = !call.argument<String>("uploadToken").isNullOrBlank(),
                        queueOwner = call.argument("queueOwner"),
                        instanceId = call.argument("instanceId"),
                        serverId = call.argument("serverId"),
                        clearHalt = false,
                    )
                    Ownership.login(this, call.argument("ownershipBearer"))
                    val i = RecordingAccount.intent(this).setAction("startMic")
                    call.argument<String>("device")?.let { i.putExtra("device", it) }
                    for (k in listOf("foreground", "background", "screenOff")) {
                        call.argument<Int>(k)?.let { i.putExtra(k, it) }
                    }
                    i.putExtra("nonce", System.currentTimeMillis())
                    startForegroundService(i)
                    result.success(null)
                }
                "stopMic" -> {
                    startService(RecordingAccount.intent(this).setAction("stopMic"))
                    result.success(null)
                }
                "stopDevice" -> {
                    val dev = call.argument<String>("device")
                    if (dev.isNullOrBlank()) return@setMethodCallHandler result.error("invalid_params", null, null)
                    startService(RecordingAccount.intent(this).setAction("stopDevice").putExtra("deviceName", dev))
                    result.success(null)
                }
                "setDeviceEnabled" -> {
                    val dev = call.argument<String>("device")
                    val enabled = call.argument<Boolean>("enabled")
                    if (dev.isNullOrBlank() || enabled == null)
                        return@setMethodCallHandler result.error("invalid_params", null, null)
                    val p = RecordingAccount.prefs(this)
                    if (BoundDeviceStore.find(p, dev) == null)
                        return@setMethodCallHandler result.error("permission_denied", null, null)
                    if (enabled) {
                        val account = UploadTarget.from(call.argument("server"), call.argument("token")) ?: p.uploadTarget()
                        if (account == null)
                            return@setMethodCallHandler result.error("connectionRequired", null, null)
                        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
                            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
                        val need = Ble.permissions.filterNot(::granted)
                        if (need.isNotEmpty()) {
                            requestPermissions(need.toTypedArray(), 2)
                            return@setMethodCallHandler result.error("permission", null, null)
                        }
                        if (call.argument<String>("server") != null) {
                            RecordingAccount.bind(
                                this,
                                account,
                                call.argument("accountId"),
                                allowGlancePoll = call.argument<Boolean>("pollTalk"),
                                hasUploadToken = !call.argument<String>("uploadToken").isNullOrBlank(),
                                queueOwner = call.argument("queueOwner"),
                                instanceId = call.argument("instanceId"),
                                serverId = call.argument("serverId"),
                                clearHalt = false,
                            )
                            Ownership.login(this, call.argument("ownershipBearer"))
                        }
                        BoundDeviceStore.setEnabled(p, dev, true)
                        val i = RecordingAccount.intent(this).setAction("syncDevices")
                        call.argument<String>("deviceName")?.let { i.putExtra("device", it) }
                        for (k in listOf("foreground", "background", "screenOff")) {
                            call.argument<Int>(k)?.let { i.putExtra(k, it) }
                        }
                        i.putExtra("nonce", System.currentTimeMillis())
                        startForegroundService(i)
                    } else {
                        BoundDeviceStore.setEnabled(p, dev, false)
                        startService(RecordingAccount.intent(this).setAction("stopDevice").putExtra("deviceName", dev))
                    }
                    result.success(null)
                }
                "syncDevices" -> {
                    val account = UploadTarget.from(call.argument("server"), call.argument("token"))
                    if (account == null)
                        return@setMethodCallHandler result.error("connectionRequired", null, null)
                    RecordingAccount.bind(
                        this,
                        account,
                        call.argument("accountId"),
                        allowGlancePoll = call.argument<Boolean>("pollTalk"),
                        hasUploadToken = !call.argument<String>("uploadToken").isNullOrBlank(),
                        queueOwner = call.argument("queueOwner"),
                        instanceId = call.argument("instanceId"),
                        serverId = call.argument("serverId"),
                        clearHalt = false,
                    )
                    Ownership.login(this, call.argument("ownershipBearer"))
                    val p = RecordingAccount.prefs(this)
                    val enabled = BoundDeviceStore.list(p).any { it.enabled }
                    if (enabled) {
                        val need = Ble.permissions.filterNot(::granted)
                        if (need.isNotEmpty()) {
                            requestPermissions(need.toTypedArray(), 2)
                            return@setMethodCallHandler result.error("permission", null, null)
                        }
                    }
                    if (!enabled && !RecorderService.anyActive()) {
                        return@setMethodCallHandler result.success(null)
                    }
                    val i = RecordingAccount.intent(this).setAction("syncDevices")
                    call.argument<String>("device")?.let { i.putExtra("device", it) }
                    for (k in listOf("foreground", "background", "screenOff")) {
                        call.argument<Int>(k)?.let { i.putExtra(k, it) }
                    }
                    i.putExtra("nonce", System.currentTimeMillis())
                    startForegroundService(i)
                    result.success(null)
                }
                "start" -> {
                    val account = UploadTarget.from(call.argument("server"), call.argument("token"))
                    if (account == null)
                        return@setMethodCallHandler result.error("connectionRequired", null, null)
                    if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
                        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
                    if (call.argument<String>("source") == "ble") {
                        val need = Ble.permissions.filterNot(::granted)
                        if (need.isNotEmpty()) {
                            requestPermissions(need.toTypedArray(), 2)
                            return@setMethodCallHandler result.error("permission", null, null)
                        }
                    }
                    // A delayed or redelivered intent must never restore credentials cleared by logout.
                    RecordingAccount.bind(
                        this,
                        account,
                        call.argument("accountId"),
                        allowGlancePoll = call.argument<Boolean>("pollTalk"),
                        hasUploadToken = !call.argument<String>("uploadToken").isNullOrBlank(),
                        queueOwner = call.argument("queueOwner"),
                        instanceId = call.argument("instanceId"),
                        serverId = call.argument("serverId"),
                        clearHalt = false,
                    )
                    Ownership.login(this, call.argument("ownershipBearer"))
                    if (call.argument<String>("source") == "ble" && !Ownership.maySwitch(this))
                        return@setMethodCallHandler result.error("permission_denied", null, null)
                    val i = RecordingAccount.intent(this)
                    for (k in listOf("device", "source")) i.putExtra(k, call.argument<String>(k))
                    for (k in listOf("foreground", "background", "screenOff")) i.putExtra(k, call.argument<Int>(k)!!)
                    i.putExtra("nonce", System.currentTimeMillis())
                    startForegroundService(i)
                    result.success(null)
                }
                "stop" -> { startService(RecordingAccount.intent(this).setAction("stop")); result.success(null) }
                "foreground" -> {
                    val on = call.argument<Boolean>("on")!!
                    if (on != RecorderService.foregroundApp) DeviceLog.app(DeviceLog.mine(), if (on) "foreground" else "background", if (on) "App 回到前台" else "App 进了后台")
                    RecorderService.foregroundApp = on
                    RecorderService.slicer?.foreground = on
                    result.success(null)
                }
                "slices" -> {  // new lengths from the server: the running slicer cuts its next piece with them, a restart reads them
                    val fg = call.argument<Int>("foreground")!!; val bg = call.argument<Int>("background")!!; val off = call.argument<Int>("screenOff")!!
                    RecordingAccount.prefs(this).edit().putInt("foreground", fg).putInt("background", bg).putInt("screenOff", off).apply()
                    RecorderService.updateSlices(fg, bg, off)
                    result.success(null)
                }
                "captureUpload" -> {
                    val prefs = RecordingAccount.prefs(this)
                    val raw = call.argument<Map<*, *>>("config")
                    val reqAt = (call.argument<Number>("requestedAt"))?.toLong() ?: 0L
                    val (_, changed) = CaptureUploadStore.applySnapshotMapResult(prefs, raw, reqAt)
                    val active = RecorderService.activeMicCapture()
                    if (changed && active != null) RecorderService.reportPhoneStatus(prefs)
                    result.success(CaptureUploadStore.statusReport(prefs, active))
                }
                "upload", "retryUpload" -> {  // pieces left from a stop, a kill or a lost network: send them without recording; not while refused
                    // and only in the foreground: that resets the day's 6 h of dataSync, from the background (with a battery
                    // exemption) every tick would start a service the system then refuses or times out again
                    val prefs = RecordingAccount.prefs(this)
                    if (call.method == "retryUpload") {
                        prefs.edit().remove("haltedAt").remove("haltedReason").apply()
                        RecorderService.uploader?.retryNow()
                    }
                    val haltedAt = prefs.getLong("haltedAt", 0L)
                    val haltedReason = prefs.getString("haltedReason", null)
                    val cooldownMs = CaptureUploadStore.effective(prefs).refusedCooldownMs
                    val blockedByHalt = haltedAt > 0L && (
                        haltedReason in setOf("auth", "forbidden", "identityChanged") ||
                        System.currentTimeMillis() - haltedAt < cooldownMs
                    )
                    if (RecorderService.foregroundApp && !RecorderService.anyActive() && RecorderService.uploader == null &&
                        !blockedByHalt && prefs.uploadTarget() != null)
                        try { startForegroundService(RecordingAccount.intent(this).setAction("upload")) } catch (e: Exception) { Log.w("live-record", "upload: $e") }
                    result.success(null)
                }
                "account" -> {
                    if (call.argument<Boolean>("verifyOnly") == true) {
                        RecordingAccount.verify(this, call.argument("server"), call.argument("accountId"))
                    } else {
                        val account = UploadTarget.from(call.argument("server"), call.argument("token"))
                        RecordingAccount.bind(
                            this,
                            account,
                            call.argument("accountId"),
                            allowGlancePoll = call.argument<Boolean>("pollTalk"),
                            hasUploadToken = !call.argument<String>("uploadToken").isNullOrBlank(),
                            queueOwner = call.argument("queueOwner"),
                            instanceId = call.argument("instanceId"),
                            serverId = call.argument("serverId"),
                            clearHalt = call.argument<Boolean>("clearHalt") == true,
                        )
                    }
                    Ownership.login(this, call.argument("ownershipBearer"))
                    result.success(null)
                }
                "status" -> RecordingAccount.chunks(this).let {
                    val extras = RecordingAccount.drainQueues(this).map { (_, d, _) -> d }
                    result.success(RecorderService.status(it, RecordingAccount.prefs(this), extraDirs = extras) + ("oldestQueued" to Uploader.oldestQueued(it)))
                }
                "progress" -> {  // the device page's 0.05 s poll from the tap to the fast transfer's end: status() lists the upload queue
                    val target = call.argument<String>("device")
                    val b = if (!target.isNullOrBlank()) RecorderService.beanLinks[target] else RecorderService.bean
                    val step = b?.wifiStep
                    result.success(mapOf("wifi" to (step != null && step["step"] != "done"), "wifiStep" to step, "wifiNote" to b?.wifiNote,
                        "syncDone" to (b?.syncDoneKb ?: 0L), "syncTotal" to (b?.syncTotalKb ?: 0L), "sync" to b?.ledger,
                        "wifiBusyOther" to (b != null && BeanWifiMutex.isBusyFor(b.name))))
                }
                "open" -> {  // a link out of the server's pages, the privacy policy: the default browser; false: nothing opens it
                    result.success(try {
                        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(call.argument<String>("url"))).addCategory(Intent.CATEGORY_BROWSABLE)
                        call.argument<String>("package")?.takeIf { it.isNotBlank() }?.let { intent.setPackage(it) }
                        startActivity(intent)
                        true
                    } catch (e: Exception) { Log.w("live-record", "open: $e"); false })
                }
                "packageName" -> result.success(packageName)  // its page in the app store (update.dart)
                "version" -> result.success(DeviceLog.version)  // 设置 › 版本与开源许可
                "cacheDir" -> result.success(cacheDir.path)
                "shareText" -> {
                    val send = Intent(Intent.ACTION_SEND).setType("text/plain")
                        .putExtra(Intent.EXTRA_TEXT, call.argument<String>("text"))
                    try {
                        startActivity(Intent.createChooser(send, null))
                        result.success(null)
                    } catch (_: ActivityNotFoundException) { result.error("unavailable", null, null) }
                }
                "notifyLocal" -> {
                    val manager = getSystemService(NotificationManager::class.java)
                    val channel = "local"
                    manager.createNotificationChannel(NotificationChannel(channel, "AllDayRec", NotificationManager.IMPORTANCE_DEFAULT))
                    if ((Build.VERSION.SDK_INT >= 33 && !granted(Manifest.permission.POST_NOTIFICATIONS)) ||
                        !manager.areNotificationsEnabled() || manager.getNotificationChannel(channel).importance == NotificationManager.IMPORTANCE_NONE) {
                        result.error("permission_denied", null, null)
                    } else {
                        val tag = call.argument<String>("tag") ?: java.util.UUID.randomUUID().toString()
                        val tap = call.argument<String>("link")?.let { link ->
                            val target = Intent(this, MainActivity::class.java).setAction("local:$tag").putExtra("localLink", link)
                            PendingIntent.getActivity(this, 0, target, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
                        }
                        manager.notify("local:$tag", 0, Notification.Builder(this, channel).setContentIntent(tap)
                            .setSmallIcon(android.R.drawable.ic_dialog_info).setAutoCancel(true)
                            .setContentTitle(call.argument<String>("title")).setContentText(call.argument<String>("body")).build())
                        result.success(null)
                    }
                }
                "share" -> {  // 导出音频: a file under cacheDir/share (res/xml/share_paths.xml) to the system share sheet
                    val uri = FileProvider.getUriForFile(this, "$packageName.share", File(call.argument<String>("path")!!))
                    val send = Intent(Intent.ACTION_SEND).setType(call.argument<String>("type")).putExtra(Intent.EXTRA_STREAM, uri)
                        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION).apply { clipData = ClipData.newRawUri(null, uri) }
                    startActivity(Intent.createChooser(send, null))
                    result.success(null)
                }
                "error" -> {  // an error the Flutter side did not catch: its type and first frames, no message
                    DeviceLog.app(DeviceLog.mine(), "app_error", "界面出错：${call.argument<String>("type")} ${call.argument<String>("stack")}", "error")
                    result.success(null)
                }
                "deviceName" -> result.success(Settings.Global.getString(contentResolver, Settings.Global.DEVICE_NAME) ?: Build.MODEL)  // the name in the system settings
                "recorder" -> {  // bound BLE recorders, what each last said, and how a firmware update goes
                    val p = RecordingAccount.prefs(this)
                    val devices = BoundDeviceStore.list(p)
                    val target = call.argument<String>("device")
                    val dev = (if (!target.isNullOrBlank()) devices.firstOrNull { it.name == target } else null)
                        ?: devices.firstOrNull { it.enabled }
                        ?: devices.firstOrNull()
                    result.success(mapOf(
                        "name" to (dev?.name ?: p.getString("bleName", null)),
                        "model" to (dev?.model ?: p.getString("bleModel", null)),
                        "fw" to (dev?.fw ?: p.getString("bleFw", null)),
                        "bootloader" to (dev?.validBootloader() ?: boot(p)),
                        "otaTransport" to (dev?.validOtaTransport() ?: otaTransport(p)),
                        "dfu" to Dfu.state,
                        "kicked" to (dev?.kicked ?: p.getBoolean("bleKicked", false)),
                        "devices" to devices.map { it.toMap() },
                        "maxDevices" to BoundDeviceStore.MAX_DEVICES,
                    ))
                }
                "permissions" -> result.success(mapOf(  // what adding a recorder asks for, and what is granted
                    "bluetooth" to Ble.permissions.all(::granted),
                    "notifications" to (Build.VERSION.SDK_INT < 33 || granted(Manifest.permission.POST_NOTIFICATIONS)),
                    "battery" to getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(packageName),
                    "bluetoothOn" to getSystemService(BluetoothManager::class.java).adapter.isEnabled,
                    // locked in recents, autostart, no power saving: none of it can be read, the person says it is done
                    "xiaomi" to (!DeviceLog.xiaomi || RecordingAccount.prefs(this).getBoolean("xiaomiDone", false))))
                "askPermission" -> {
                    when (call.argument<String>("which")) {
                        "settings" -> startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
                        "bluetooth" -> requestPermissions(Ble.permissions.toTypedArray(), 2)
                        "notifications" -> if (Build.VERSION.SDK_INT >= 33) requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
                        // the link lives in the background all day: without this, the system stops it. A store build may not
                        // ask for it directly (Play's Doze rules): the system's list, where the person picks the app
                        "battery" -> startActivity(if (BuildConfig.STORE) Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                            else Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName")))
                        // Xiaomi's own pages: without autostart the system may not start the service again, a power saving
                        // other than 无限制 stops it in the background; a system without them gets the app's details
                        "autostart" -> xiaomiPage(Intent().setClassName("com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity"))
                        "powerSaver" -> xiaomiPage(Intent().setClassName("com.miui.powerkeeper", "com.miui.powerkeeper.ui.HiddenAppsConfigActivity")
                            .putExtra("package_name", packageName).putExtra("package_label", applicationInfo.loadLabel(packageManager)))
                        "xiaomi" -> RecordingAccount.prefs(this).edit().putBoolean("xiaomiDone", true).apply()
                    }
                    result.success(null)
                }
                "cleaned" -> {  // when Xiaomi's cleanup last stopped the app (DeviceLog.exits), once; null: not since
                    val p = RecordingAccount.prefs(this)
                    result.success(p.getLong("cleanedAt", 0).takeIf { it > 0 })
                    p.edit().remove("cleanedAt").apply()
                }
                "scan" -> {  // the add-recorder page opens (true) or closes
                    nearby?.stop(); nearby = null
                    if (call.argument<Boolean>("on")!! && Ble.permissions.all(::granted)) nearby = Nearby(this).also { it.start() }
                    result.success(null)
                }
                "nearby" -> result.success(nearby?.list() ?: emptyList<Map<String, Any>>())
                "find" -> {
                    val addr = call.argument<String>("address")
                    val name = call.argument<String>("name")
                    val sec = (call.argument<Number>("seconds")?.toInt() ?: Ble.FIND_UNBOUND_DEFAULT_S).coerceIn(0, 60)
                    val p = RecordingAccount.prefs(this)
                    val boundDevices = BoundDeviceStore.list(p)
                    val matchedBound = boundDevices.firstOrNull {
                        (name != null && it.name == name) || (addr != null && it.address == addr)
                    } ?: if (addr == null && name == null) boundDevices.firstOrNull() else null
                    val boundName = matchedBound?.name ?: if (name == null && addr == null) p.getString("bleName", null) else null
                    val isBound = matchedBound != null
                    val activeLink = when {
                        matchedBound != null -> RecorderService.bleLinks[matchedBound.name]
                        name == null && addr == null -> RecorderService.link
                        else -> null
                    }
                    val scan = nearby
                    val canFallback = addr != null && scan != null
                    val events = DeviceLog.channel()
                    Thread {
                        var err: String? = null
                        if (isBound && activeLink != null) {
                            err = activeLink.find(sec, logNotConnected = !canFallback)
                            if (err == "notConnected" && addr != null && scan != null) err = scan.identify(addr, sec, name ?: boundName)
                        } else if (addr == null) {
                            err = "notConnected"
                            Ble.logFind(if (isBound) "bound" else "nearby", name ?: boundName, sec, 0L, err, events)
                        } else if (scan == null) {
                            err = "findNotFound"
                            Ble.logFind("nearby", name, sec, 0L, err, events)
                        } else {
                            err = scan.identify(addr, sec, name)
                        }
                        runOnUiThread {
                            if (err == null) result.success(null) else result.error(err, null, null)
                        }
                    }.start()
                }
                "bind" -> {
                    val p = RecordingAccount.prefs(this)
                    val name = call.argument<String>("name")
                    val address = call.argument<String>("address")
                    val scan = nearby
                    if (name == null || address == null || scan == null || call.argument<Boolean>("confirmed") != true)
                        return@setMethodCallHandler result.error("permission_denied", null, null)
                    if (!BoundDeviceStore.canAdd(p, name))
                        return@setMethodCallHandler result.error("deviceLimitReached", null, mapOf("max" to BoundDeviceStore.MAX_DEVICES))
                    Thread {
                        val attempt = runCatching {
                            check(p === RecordingAccount.prefs(this))
                            Ownership.perform(this, name, address, scan = scan, select = true,
                                confirmErase = { ms -> confirmTransfer(name, ms) })
                        }
                        runOnUiThread {
                            val err = attempt.exceptionOrNull()
                            if (attempt.isSuccess && p === RecordingAccount.prefs(this)) result.success(null)
                            else if (err is BoundDeviceStore.DeviceLimitException)
                                result.error("deviceLimitReached", null, mapOf("max" to err.max))
                            else if (err is TenantCertStore.Unavailable)
                                result.error("linkError", getString(R.string.recorder_certificate_missing), null)
                            else result.error("permission_denied", null, null)
                        }
                    }.start()
                }
                "commandLog" -> {
                    val fields = call.argument<Map<String, Any?>>("fields").orEmpty()
                    DeviceLog.app(DeviceLog.mine(), "device_command", "设备命令 ${call.argument<String>("label")} · ${fields["outcome"]}", fields = fields)
                    result.success(null)
                }
                "deviceCommand" -> {
                    val device = call.argument<String>("device").orEmpty()
                    val link = if (device.isNotBlank()) RecorderService.bleLinks[device] else RecorderService.link
                    val op = call.argument<Any>("op") as? Int
                    val payload = call.argument<ByteArray>("payload")
                    val expect = call.argument<Boolean>("expect") ?: true
                    val timeout = call.argument<Int>("timeout") ?: 10000
                    when {
                        op == null || op !in 0x30..0x7f -> result.error("opcode_forbidden", null, null)
                        payload == null || payload.size > 240 -> result.error("invalid_params", null, null)
                        Bean.isBean(device) || !Ble.fullName(device) -> result.error("device_not_supported", null, null)
                        link == null -> result.error("device_not_connected", null, null)
                        else -> Thread {
                            val (error, reply) = link.command(device, op, payload, expect, timeout)
                            runOnUiThread { if (error != null) result.error(error, null, null) else result.success(reply) }
                        }.start()
                    }
                }
                "boardAction" -> {
                    val device = call.argument<String>("device").orEmpty()
                    val link = if (device.isNotBlank()) RecorderService.bleLinks[device] else RecorderService.link
                    val action = call.argument<String>("action").orEmpty()
                    if (link == null) result.error("device_not_connected", null, null)
                    else Thread {
                        val response = link.boardAction(device, action, call.arguments as Map<*, *>)
                        runOnUiThread { result.success(response) }
                    }.start()
                }
                "unbind", "local_remove" -> {
                    val p = RecordingAccount.prefs(this)
                    val session = RecordingAccount.epoch(this)
                    val target = call.argument<String>("device")
                    val bound = target?.let { BoundDeviceStore.find(p, it) }
                    val link = target?.let { RecorderService.bleLinks[it] }
                    val clear = call.method == "unbind"
                    val verified = link?.managedClear == true
                    val expected = call.argument<String>("session")
                    if (target == null || bound == null ||
                        clear && (expected == null || link?.matchesSession(expected) != true || !link.authorized()))
                        return@setMethodCallHandler result.error("permission_denied", null, null)
                    Thread {
                        val ok = !clear || link?.forgetAll(expected) == true
                        runOnUiThread {
                            if (!ok || session != RecordingAccount.epoch(this) || BoundDeviceStore.find(p, target) == null)
                                result.error(when { ok -> "cancelled"; link?.clearing == true -> "uncertain"; else -> "permission_denied" }, null, null)
                            else {
                                RecorderService.removeRecorder(this, target)
                                BoundDeviceStore.remove(p, target)
                                if (BoundDeviceStore.list(p).isEmpty()) {
                                    WidgetSourceGuard.setSource(p, "mic")
                                }
                                AllDayRecWidgetUpdater.syncNativeState(this, null)
                                if (clear) result.success(if (verified) "verified" else "legacy") else result.success(true)
                            }
                        }
                    }.start()
                }
                "listen" -> {  // the recorder's sound played on this phone as it comes (Listen.kt), or not; off when the app leaves the front
                    val on = call.argument<Boolean>("on")!!
                    val target = call.argument<String>("device")
                    val link = if (!target.isNullOrBlank()) RecorderService.bleLinks[target] else RecorderService.link
                    if (link == null) { if (on) result.error("notStarted", null, null) else result.success(null) }
                    else try { link.listen(on); result.success(null) } catch (e: Exception) { result.error("listen", e.message, null) }
                }
                "beanWifi" -> {  // the bean's Wi-Fi fast transfer, by hand (#431): its session takes it before the next transfer
                    val target = call.argument<String>("device")
                    val b = (if (!target.isNullOrBlank()) RecorderService.beanLinks[target] else RecorderService.bean)
                        ?: return@setMethodCallHandler result.error("notStarted", null, null)
                    if (!b.connected) return@setMethodCallHandler result.error("permission_denied", null, null)
                    if (BeanWifiMutex.isBusyFor(b.name)) {
                        DeviceLog.app(b.name, "bean_wifi_ask", "要 Wi-Fi 快传（手动）：另一台设备正在快传", "warn",
                            mapOf("holder" to BeanWifiMutex.holder()))
                        return@setMethodCallHandler result.success("busy")
                    }
                    // Android 13+: joining a hotspot by name needs 附近的设备 (neverForLocation), asked at the tap; tap again once allowed
                    val need = buildList {
                        if (Build.VERSION.SDK_INT >= 33) add(Manifest.permission.NEARBY_WIFI_DEVICES)
                        if (Build.VERSION.SDK_INT >= 37) add(Manifest.permission.ACCESS_LOCAL_NETWORK)
                    }.filterNot(::granted)
                    if (need.isNotEmpty()) {
                        requestPermissions(need.toTypedArray(), 3)
                        DeviceLog.app(b.name, "bean_wifi_ask", "要 Wi-Fi 快传（手动）：没有「附近的设备」权限，先申请", "warn", mapOf("permission" to false))
                        return@setMethodCallHandler result.success("permission")
                    }
                    if (b.hw["recording"] != true && !AndroidNet.wifiOn(this)) {  // the person turns it on, then taps again (#416)
                        DeviceLog.app(b.name, "bean_wifi_ask", "要 Wi-Fi 快传（手动）：手机 Wi-Fi 没开，先打开", "warn", mapOf("wifi_off" to true))
                        try { startActivity(Intent(if (Build.VERSION.SDK_INT >= 29) Settings.Panel.ACTION_WIFI else Settings.ACTION_WIFI_SETTINGS)) }
                        catch (_: ActivityNotFoundException) {}  // the page's note says what to do
                        return@setMethodCallHandler result.success("wifiOff")
                    }
                    val recording = b.hw["recording"] == true
                    if (!recording) {
                        val lease = BeanWifiMutex.acquire(b.name, lease = b.wifiLease)
                        if (lease == null) {
                            DeviceLog.app(b.name, "bean_wifi_ask", "要 Wi-Fi 快传（手动）：另一台设备正在快传", "warn",
                                mapOf("holder" to BeanWifiMutex.holder()))
                            return@setMethodCallHandler result.success("busy")
                        }
                        b.wifiLease = lease
                    }
                    b.wifiWanted = true  // while the bean records BeanSync logs bean_wifi_skip and goes on over BLE
                    b.wifiStep = mapOf("step" to "asked")  // until BeanSync's loop takes it: a BLE transfer under way stops first
                    val vpn = AndroidNet.vpn(this)  // a VPN may keep the bean's sockets off the hotspot: say so at the tap
                    DeviceLog.app(b.name, "bean_wifi_ask", "要 Wi-Fi 快传（手动）" + (if (vpn) "；开着 VPN" else "") + (if (recording) "；豆子在录音" else ""),
                        fields = mapOf("vpn" to vpn, "recording" to recording))
                    result.success(if (recording) "recording" else if (vpn) "vpn" else "ok")
                }
                "beanControl" -> {
                    val target = call.argument<String>("device")
                    val b = if (!target.isNullOrBlank()) RecorderService.beanLinks[target] else RecorderService.bean
                    val seconds = call.argument<Int>("seconds") ?: 0
                    val action = when (call.argument<String>("action")) {
                        "start" -> BeanSync.Action.START
                        "stop" -> BeanSync.Action.STOP
                        "pause" -> BeanSync.Action.PAUSE
                        "resume" -> BeanSync.Action.RESUME
                        else -> return@setMethodCallHandler result.error("beanControlFailed", null, null)
                    }
                    if (b == null || !b.connected) result.error("notConnected", null, null)
                    else if (!b.control(action, seconds) { ok ->
                        runOnUiThread { if (ok) result.success(null) else result.error("beanControlFailed", null, null) }
                    }) result.error("beanControlFailed", null, null)
                }
                "pause" -> {  // a connected recorder (an LR board or a bean) keeps nothing for s seconds (0: records again)
                    if (RecorderService.pause(call.argument<Int>("s")!!, call.argument<String>("device"))) result.success(null)
                    else result.error("notConnected", null, null)
                }
                "glance" -> {  // 设置 › 锁屏显示对话内容 (SU-776): the conversation on the lock screen too
                    val on = call.argument<Boolean>("on") == true
                    val p = RecordingAccount.prefs(this)
                    val isManaged = p.getBoolean("managedAuth", false) || !p.getString("accountId", null).isNullOrBlank()
                    val allowPoll = !isManaged && call.argument<Boolean>("pollTalk") == true
                    p.edit().putBoolean("glance", on)
                        .putBoolean("managedAuth", isManaged)
                        .putBoolean("glancePollTalk", allowPoll).apply()
                    RecorderService.glance = on
                    RecorderService.glanceKnown = true
                    if (!on) LiveSummaryPushReceiver.clear(this) else RecorderService.refreshLiveSummary()
                    result.success(null)
                }
                "clearLiveSummary" -> {
                    LiveSummaryPushReceiver.clear(this)
                    result.success(null)
                }
                "widgetSnapshot" -> {
                    val epoch = RecordingAccount.epoch(this)
                    if (RecordingAccount.scope(this) != QueueIdentity.OFF) {
                        AllDayRecWidgetUpdater.saveAndRefresh(
                            this,
                            call.argument<String>("json"),
                            expectedAccountEpoch = epoch,
                            unfreezeIfSignedIn = true,
                        )
                    }
                    result.success(null)
                }
                "clearWidgetSnapshot" -> {
                    AllDayRecWidgetUpdater.clearAndRefresh(this, freeze = true)
                    result.success(null)
                }
                "unfreezeWidget" -> {
                    if (RecordingAccount.scope(this) != QueueIdentity.OFF &&
                        RecordingAccount.prefs(this).uploadTarget() != null
                    ) {
                        WidgetSnapshotStore.unfreeze()
                    }
                    result.success(null)
                }
                "source" -> {
                    val src = call.argument<String>("source")
                    if (src == "mic" || src == "ble") {
                        if (src == "ble" && !Ownership.maySwitch(this)) {
                            if (call.argument<Boolean>("restore") == true) return@setMethodCallHandler result.success(null)
                            return@setMethodCallHandler result.error("permission_denied", null, null)
                        }
                        WidgetSourceGuard.setSource(RecordingAccount.prefs(this), src)
                        AllDayRecWidgetUpdater.syncNativeState(this, null)
                    }
                    result.success(null)
                }
                "pushTokens" -> result.success(LiveSummaryPushReceiver.cachedTokens(this))
                "takeLink" -> {
                    val link = pendingDeepLink
                    pendingDeepLink = null
                    result.success(link)
                }
                "prepareDfu" -> {
                    val target = call.argument<String>("device")
                    val link = if (!target.isNullOrBlank()) RecorderService.bleLinks[target] else RecorderService.link
                    if (link?.prepareDfu() == true) result.success(null)
                    else result.error("permission_denied", null, null)
                }
                "dfu" -> {  // a package from the server for `model`: only onto a recorder that said it is that model
                    val p = RecordingAccount.prefs(this)
                    val targetName = call.argument<String>("device")
                    val boundDev = (if (!targetName.isNullOrBlank()) BoundDeviceStore.find(p, targetName) else null)
                        ?: BoundDeviceStore.list(p).firstOrNull { !it.isBean }
                    val devName = boundDev?.name ?: p.getString("bleName", null)
                    val addr = boundDev?.address?.takeIf { it.isNotBlank() } ?: p.getString("bleAddress", null)
                    val model = boundDev?.model ?: p.getString("bleModel", null)
                    val fw = boundDev?.fw ?: p.getString("bleFw", null)
                    val devTransport = boundDev?.validOtaTransport() ?: otaTransport(p)
                    val devBoot = boundDev?.validBootloader() ?: boot(p)
                    val pkgTransport = call.argument<String>("transport") ?: SmpDfu.TRANSPORT_LEGACY
                    Dfu.transportRefusal(pkgTransport, devTransport)?.let { mismatch ->
                        return@setMethodCallHandler result.error(mismatch["code"] as String, null, mismatch)
                    }
                    if (devTransport != SmpDfu.TRANSPORT_MCUMGR) {
                        val block = Dfu.bootRefusal(devBoot, call.argument<Boolean>("unknownBootConfirmed") == true)
                        if (block != null) return@setMethodCallHandler result.error(block, null, null)
                    }
                    val want = call.argument<String>("model"); val zip = call.argument<ByteArray>("zip")!!
                    val sha = java.security.MessageDigest.getInstance("SHA-256").digest(zip).joinToString("") { "%02x".format(it) }
                    val allowLowBattery = call.argument<Boolean>("allowLowBattery") == true
                    val isLinked = if (devName != null) RecorderService.bleLinks.containsKey(devName) else RecorderService.link != null
                    val no = Dfu.refusal(want, model, addr, isLinked, sha, call.argument<String>("sha256"),
                                         call.argument<String>("version"), fw,
                                         call.argument<Int>("battery"), call.argument<Int>("mv"), call.argument<String>("charge"),
                                         allowLowBattery, pkgTransport, devTransport)
                    if (no != null) {
                        result.error(no["code"] as String, null, no)
                    } else if (devTransport == SmpDfu.TRANSPORT_MCUMGR) {
                        val parsed = try {
                            SmpDfu.extractPackage(
                                payload = zip,
                                expectedModel = model,
                                expectedVersion = call.argument<String>("version"),
                                expectedMcubootHashHex = call.argument<String>("mcubootHash"),
                            )
                        } catch (e: SmpException) {
                            if (e.code == "transportMismatch") {
                                val mismatch = say("transportMismatch", "want" to pkgTransport, "device" to devTransport)
                                result.error("transportMismatch", e.message, mismatch)
                            } else {
                                result.error("zip", e.message, say("zip", "detail" to e.message))
                            }
                            return@setMethodCallHandler
                        }
                        val session = RecordingAccount.epoch(this)
                        if (!Ownership.takeDfu(devName)) result.error("permission_denied", null, null)
                        else {
                            try {
                                Dfu.activeDeviceName = devName
                                SmpDfu.launchWithOwnershipHandoff(
                                    setState = { Dfu.state = it },
                                    setBusy = { Dfu.busy = it; if (!it) Dfu.activeDeviceName = null },
                                    finishDfu = { Dfu.activeDeviceName = null; Ownership.finishDfu() },
                                    relink = { if (RecordingAccount.epoch(this) == session) RecorderService.relink(this, devName) },
                                ) { cleanupOnce ->
                                    val events = DeviceLog.channel()
                                    val logName = devName ?: model!!
                                    Dfu.log = DfuLog(Ble.tag(logName), fw,
                                                     call.argument<String>("version") ?: "?", parsed.bytes.size, sha, call.argument<Int>("battery"),
                                                     out = { d, t, l, f -> events.app(d, "dfu", t, l, f) },
                                                     allowLowBattery = allowLowBattery)
                                    SmpDfu.start(this, addr!!, logName, parsed, cleanupOnce)
                                }
                                result.success(null)
                            } catch (e: Throwable) {
                                val detail = e.message ?: "$e"
                                result.error("dfuFailed", detail, say("dfuFailed", "detail" to detail))
                            }
                        }
                    } else {
                        try {
                            SmpDfu.validateLegacyDfuPackage(zip)
                        } catch (e: SmpException) {
                            if (e.code == "transportMismatch") {
                                val mismatch = say("transportMismatch", "want" to SmpDfu.TRANSPORT_MCUMGR, "device" to devTransport)
                                result.error("transportMismatch", e.message, mismatch)
                            } else {
                                result.error("zip", e.message, say("zip", "detail" to e.message))
                            }
                            return@setMethodCallHandler
                        }
                        val session = RecordingAccount.epoch(this)
                        if (!Ownership.takeDfu(devName)) result.error("permission_denied", null, null)
                        else {  // refusal() and positive legacy ZIP validation passed
                            try {
                                SmpDfu.launchWithOwnershipHandoff(
                                    setState = { Dfu.state = it },
                                    setBusy = { Dfu.busy = it },
                                    finishDfu = { Ownership.finishDfu() },
                                    relink = { if (RecordingAccount.epoch(this) == session) RecorderService.relink(this, devName) },
                                ) { _ ->
                                    val f = File(cacheDir, "$model.zip").apply { writeBytes(zip) }
                                    val events = DeviceLog.channel()
                                    val logName = devName ?: model!!
                                    Dfu.log = DfuLog(Ble.tag(logName), fw,
                                                     call.argument<String>("version") ?: "?", zip.size, sha, call.argument<Int>("battery"),
                                                     out = { d, t, l, f -> events.app(d, "dfu", t, l, f) },
                                                     allowLowBattery = allowLowBattery)
                                    Dfu.start(this, addr!!, logName, f)
                                }
                                result.success(null)
                            } catch (e: Throwable) {
                                val detail = e.message ?: "$e"
                                result.error("dfuFailed", detail, say("dfuFailed", "detail" to detail))
                            }
                        }
                    }
                }
                "app" -> result.success(packageManager.getPackageInfo(packageName, 0).longVersionCode)  // this build
                "allowInstalls" -> {  // before the download: false opens the setting (the installer's own prompt for it comes back here, not to the install)
                    val ok = packageManager.canRequestPackageInstalls()
                    if (!ok) startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName")))
                    result.success(ok)
                }
                "download" -> {  // the update of versionCode "code" from "url" with "token": the one already going or done, else a new one
                    val code = call.argument<Int>("code")!!
                    if (updateState(code)?.get("status").let { it == null || it == "failed" }) {
                        dropUpdate()
                        val r = DownloadManager.Request(Uri.parse(call.argument<String>("url")))
                            .setTitle("${applicationInfo.loadLabel(packageManager)} ${call.argument<String>("version")}")
                            .setMimeType("application/vnd.android.package-archive")
                            .addRequestHeader("Authorization", "Bearer ${call.argument<String>("token")}")  // not ?token=: its 303 sets a cookie
                            .setDestinationInExternalFilesDir(this, null, "update.apk")  // the app's own: not purged like the download cache
                        updates.edit().putLong("id", downloads.enqueue(r)).putInt("code", code).apply()
                    }
                    result.success(null)
                }
                "downloaded" -> result.success(updateState(call.argument<Int>("code")!!))  // the update's download, see updateState
                "dropDownload" -> { dropUpdate(); result.success(null) }  // installed or no longer offered
                "install" -> {  // the downloaded update to the system installer
                    startActivity(Intent(Intent.ACTION_VIEW).setDataAndType(downloads.getUriForDownloadedFile(updates.getLong("id", -1)),
                        "application/vnd.android.package-archive").addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))
                    result.success(null)
                }
                "pickFiles" -> {  // a web page's <input type=file> (导入录音): the system's picker, by the accept's MIME types (audio/*; not its .m4a)
                    picked?.success(emptyList<String>())
                    picked = null
                    val types = call.argument<List<String>>("types").orEmpty().filter { "/" in it }.ifEmpty { listOf("*/*") }
                    try {
                        startActivityForResult(Intent(Intent.ACTION_GET_CONTENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*")
                            .putExtra(Intent.EXTRA_MIME_TYPES, types.toTypedArray())
                            .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, call.argument<Boolean>("multiple") == true), PICK_FILES)
                        picked = result
                    } catch (e: Exception) {  // no picker (ActivityNotFoundException): no files, the page's input stays usable
                        result.success(emptyList<String>())
                    }
                }
                "debug" -> result.success(debug(call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()))  // the debug interface (SU-710)
                else -> result.notImplemented()
            }
        }
    }

    private fun xiaomiPage(i: Intent) = try { startActivity(i) } catch (e: Exception) {  // not found, or not exported to us
        Log.w("live-record", "xiaomi page: $e")
        startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == PICK_FOLDER) {
            val (scope, result) = folder ?: return
            folder = null
            val tree = data?.data
            if (resultCode != RESULT_OK || tree == null) return result.success(false)
            try {
                check(scope == RecordingAccount.scope(this))
                contentResolver.takePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                RecordingCopies.save(RecordingAccount.prefs(this), RecordingCopies.FOLDER, tree.toString())
                result.success(true)
            } catch (e: Exception) { result.error("folder", null, null) }
            return
        }
        if (requestCode != PICK_FILES) return  // the files a page's picker chose, or none when it was closed
        val clip = data?.clipData
        val uris = if (clip != null) (0 until clip.itemCount).map { clip.getItemAt(it).uri } else listOfNotNull(data?.data)
        picked?.success(if (resultCode == RESULT_OK) uris.map { it.toString() } else emptyList())
        picked = null
    }

    private companion object {
        const val PICK_FILES = 3
        const val PICK_FOLDER = 41
        const val LOCAL_NETWORK = 42
    }
}

/** 导出音频's files to the app they are shared to; a class of its own, so no plugin's FileProvider entry clashes with it. */
class ShareProvider : FileProvider()
