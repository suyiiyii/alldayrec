package com.suyiiyii.live_record

import android.Manifest
import android.app.DownloadManager
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.content.ClipData
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaFormat
import android.media.MediaMuxer
import android.media.MediaRecorder
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import android.view.WindowManager
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer

class MainActivity : FlutterActivity() {
    private var nearby: Nearby? = null  // the add-recorder page's scan, while it is open
    private var picked: MethodChannel.Result? = null  // a web page's file picker, open: its answer (onActivityResult)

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
        "ask" -> if (RecorderService.bean == null) mapOf("error" to "notStarted") else {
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

    /** The page gone for good (back, or the system took it), not turned: the debug interface (Dart's) went with its
     *  engine, so the native side's goes too; the recorder service may live on (debugReset() covers a new engine). */
    override fun onDestroy() {
        if (!isChangingConfigurations) debug(mapOf("action" to "on", "on" to false))
        super.onDestroy()
    }

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)  // the page is meant to be watched
        DeviceLog.start(this, "打开界面")
        Telemetry.register(this, engine.dartExecutor.binaryMessenger)
        MethodChannel(engine.dartExecutor.binaryMessenger, "live_record/recorder").setMethodCallHandler { call, result ->
            when (call.method) {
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
                    getSharedPreferences("recorder", MODE_PRIVATE).edit()
                        .putString("server", account.server).putString("token", account.token).apply()
                    val i = Intent(this, RecorderService::class.java)
                    for (k in listOf("device", "source")) i.putExtra(k, call.argument<String>(k))
                    for (k in listOf("foreground", "background", "screenOff")) i.putExtra(k, call.argument<Int>(k)!!)
                    i.putExtra("archive", call.argument<Boolean>("archive") ?: true)
                    i.putExtra("nonce", System.currentTimeMillis())
                    startForegroundService(i)
                    result.success(null)
                }
                "stop" -> { startService(Intent(this, RecorderService::class.java).setAction("stop")); result.success(null) }
                "foreground" -> {
                    val on = call.argument<Boolean>("on")!!
                    if (on != RecorderService.foregroundApp) DeviceLog.app(DeviceLog.mine(), if (on) "foreground" else "background", if (on) "App 回到前台" else "App 进了后台")
                    RecorderService.foregroundApp = on
                    RecorderService.slicer?.foreground = on
                    result.success(null)
                }
                "slices" -> {  // new lengths from the server: the running slicer cuts its next piece with them, a restart reads them
                    val fg = call.argument<Int>("foreground")!!; val bg = call.argument<Int>("background")!!; val off = call.argument<Int>("screenOff")!!
                    getSharedPreferences("recorder", MODE_PRIVATE).edit().putInt("foreground", fg).putInt("background", bg).putInt("screenOff", off).apply()
                    RecorderService.slicer?.apply { fgS = fg; bgS = bg; offS = off }
                    result.success(null)
                }
                "upload" -> {  // pieces left from a stop, a kill or a lost network: send them without recording; not while refused
                    // and only in the foreground: that resets the day's 6 h of dataSync, from the background (with a battery
                    // exemption) every tick would start a service the system then refuses or times out again
                    val prefs = getSharedPreferences("recorder", MODE_PRIVATE)
                    val haltedAt = prefs.getLong("haltedAt", 0L)
                    if (RecorderService.foregroundApp && RecorderService.slicer == null && RecorderService.uploader == null &&
                        System.currentTimeMillis() - haltedAt >= Uploader.HALT_MS && prefs.uploadTarget() != null)
                        try { startForegroundService(Intent(this, RecorderService::class.java).setAction("upload")) } catch (e: Exception) { Log.w("live-record", "upload: $e") }
                    result.success(null)
                }
                "account" -> {  // settings saved (a new server or token, a scan to sign in again): the queue goes there now,
                    // a refused one tries again (Uploader.haltedAt); with a recorder as the source no start would bring them
                    val server = call.argument<String>("server")!!; val token = call.argument<String>("token")!!
                    getSharedPreferences("recorder", MODE_PRIVATE).edit().putString("server", server).putString("token", token).remove("haltedAt").apply()
                    RecorderService.uploader?.apply { target = UploadTarget.from(server, token); haltedAt = 0 }
                    result.success(null)
                }
                "status" -> result.success(RecorderService.status(File(filesDir, "chunks")))
                "progress" -> {  // the device page's 0.05 s poll from the tap to the fast transfer's end: status() lists the upload queue
                    val b = RecorderService.bean; val step = b?.wifiStep
                    result.success(mapOf("wifi" to (step != null && step["step"] != "done"), "wifiStep" to step, "wifiNote" to b?.wifiNote,
                        "syncDone" to (b?.syncDoneKb ?: 0L), "syncTotal" to (b?.syncTotalKb ?: 0L), "sync" to b?.ledger))
                }
                "open" -> {  // a link out of the server's pages, the privacy policy: the default browser
                    try { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(call.argument<String>("url"))).addCategory(Intent.CATEGORY_BROWSABLE)) } catch (e: Exception) { Log.w("live-record", "open: $e") }
                    result.success(null)
                }
                "version" -> result.success(DeviceLog.version)  // 我的 › 关于
                "cacheDir" -> result.success(cacheDir.path)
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
                "recorder" -> {  // the bound BLE recorder, what it last said, and how a firmware update goes
                    val p = getSharedPreferences("recorder", MODE_PRIVATE)
                    result.success(mapOf("name" to p.getString("bleName", null), "model" to p.getString("bleModel", null),
                        "fw" to p.getString("bleFw", null), "dfu" to Dfu.state,
                        "kicked" to p.getBoolean("bleKicked", false)))
                }
                "permissions" -> result.success(mapOf(  // what adding a recorder asks for, and what is granted
                    "bluetooth" to Ble.permissions.all(::granted),
                    "notifications" to (Build.VERSION.SDK_INT < 33 || granted(Manifest.permission.POST_NOTIFICATIONS)),
                    "battery" to getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(packageName),
                    "bluetoothOn" to getSystemService(BluetoothManager::class.java).adapter.isEnabled,
                    // locked in recents, autostart, no power saving: none of it can be read, the person says it is done
                    "xiaomi" to (!DeviceLog.xiaomi || getSharedPreferences("recorder", MODE_PRIVATE).getBoolean("xiaomiDone", false))))
                "askPermission" -> {
                    when (call.argument<String>("which")) {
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
                        "xiaomi" -> getSharedPreferences("recorder", MODE_PRIVATE).edit().putBoolean("xiaomiDone", true).apply()
                    }
                    result.success(null)
                }
                "cleaned" -> {  // when Xiaomi's cleanup last stopped the app (DeviceLog.exits), once; null: not since
                    val p = getSharedPreferences("recorder", MODE_PRIVATE)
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
                    val sec = (call.argument<Number>("seconds")?.toInt() ?: 5).coerceIn(0, 60)
                    val p = getSharedPreferences("recorder", MODE_PRIVATE)
                    val boundName = p.getString("bleName", null)
                    val boundAddr = p.getString("bleAddress", null)
                    val isBound = (addr == null && name == null) || (addr != null && addr == boundAddr) || (name != null && name == boundName)
                    val activeLink = RecorderService.link
                    val scan = nearby
                    val canFallback = addr != null && scan != null
                    Thread {
                        var err: String? = null
                        if (isBound && activeLink != null) {
                            err = activeLink.find(sec, logNotConnected = !canFallback)
                            if (err == "notConnected" && addr != null && scan != null) err = scan.identify(addr, sec, name ?: boundName)
                        } else if (addr == null) {
                            err = "notConnected"
                            Ble.logFind(if (isBound) "bound" else "nearby", name ?: boundName, sec, 0L, err)
                        } else if (scan == null) {
                            err = "findNotFound"
                            Ble.logFind("nearby", name, sec, 0L, err)
                        } else {
                            err = scan.identify(addr, sec, name)
                        }
                        runOnUiThread {
                            if (err == null) result.success(null) else result.error(err, null, null)
                        }
                    }.start()
                }
                "bind" -> {  // the recorder the person chose: the link pairs with it next (force: it then forgets its other phones)
                    val addr = call.argument<String>("address")!!
                    val d = getSystemService(BluetoothManager::class.java).adapter.getRemoteDevice(addr)
                    // an old bond the recorder may have forgotten; a bean is never paired (one Feishu paired stays as it is)
                    if (d.bondState == BluetoothDevice.BOND_BONDED && !Bean.isBean(call.argument<String>("name"))) Ble.removeBond(d)
                    val p = getSharedPreferences("recorder", MODE_PRIVATE)
                    val e = p.edit().putString("bleName", call.argument<String>("name"))
                        .putString("bleAddress", addr).putBoolean("bindPending", true).putBoolean("bindForce", call.argument<Boolean>("force")!!)
                        .remove("bleKicked").remove("bleModel").remove("bleFw")
                    // the one bound before: its backlog no longer comes from here (Dart: releaseHold)
                    p.getString("bleName", null)?.takeIf { it != call.argument<String>("name") }?.let { e.remove("hold:${Ble.tag(it)}") }
                    e.apply()
                    result.success(null)
                }
                "formatCard" -> {  // the connected board's card with no file system formatted: its answer (Ble.formatCard)
                    val link = RecorderService.link
                    val code = call.argument<Number>("code")?.toLong() ?: -1L
                    if (link == null) result.error("notConnected", null, null)
                    else Thread { val err = link.formatCard(code); runOnUiThread { if (err == null) result.error("notConnected", null, null) else result.success(err) } }.start()
                }
                "unbind" -> Thread {  // the recorder forgets every phone (when connected), then this phone forgets it
                    val p = getSharedPreferences("recorder", MODE_PRIVATE)
                    val addr = p.getString("bleAddress", null); val name = p.getString("bleName", null)
                    // first: the link must not reconnect when the recorder drops it
                    val e = p.edit().remove("bleName").remove("bleAddress").remove("bleModel").remove("bleFw").remove("bindPending")
                        .remove("bindForce").remove("bleKicked")
                    name?.let { e.remove("hold:${Ble.tag(it)}").remove("wifiAt:${Ble.tag(it)}") }  // its backlog no longer comes from here, nor a fast transfer it was in
                    e.commit()
                    val forgot = RecorderService.link?.forgetAll() ?: false
                    name?.let { DeviceLog.app(Ble.tag(it), "unbind", if (forgot) "解除绑定：录音设备忘掉了所有手机"
                        else if (Bean.isBean(it)) "解除绑定：这台手机不再连这颗录音豆（豆子那边什么也不改）" else "解除绑定：录音设备没连上，只有这台手机忘掉了它") }
                    if (addr != null && BluetoothAdapter.checkBluetoothAddress(addr) && !Bean.isBean(name))
                        Ble.removeBond(getSystemService(BluetoothManager::class.java).adapter.getRemoteDevice(addr))
                    runOnUiThread { result.success(forgot) }
                }.start()
                "listen" -> {  // the recorder's sound played on this phone as it comes (Listen.kt), or not; off when the app leaves the front
                    val on = call.argument<Boolean>("on")!!
                    val link = RecorderService.link
                    if (link == null) { if (on) result.error("notStarted", null, null) else result.success(null) }
                    else try { link.listen(on); result.success(null) } catch (e: Exception) { result.error("listen", e.message, null) }
                }
                "beanWifi" -> {  // the bean's Wi-Fi fast transfer, by hand (#431): its session takes it before the next transfer
                    val b = RecorderService.bean ?: return@setMethodCallHandler result.error("notStarted", null, null)
                    // Android 13+: joining a hotspot by name needs 附近的设备 (neverForLocation), asked at the tap; tap again once allowed
                    if (Build.VERSION.SDK_INT >= 33 && !granted(Manifest.permission.NEARBY_WIFI_DEVICES)) {
                        requestPermissions(arrayOf(Manifest.permission.NEARBY_WIFI_DEVICES), 3)
                        DeviceLog.app(b.name, "bean_wifi_ask", "要 Wi-Fi 快传（手动）：没有「附近的设备」权限，先申请", "warn", mapOf("permission" to false))
                        return@setMethodCallHandler result.success("permission")
                    }
                    b.wifiWanted = true  // while the bean records BeanSync logs bean_wifi_skip and goes on over BLE
                    b.wifiStep = mapOf("step" to "asked")  // until BeanSync's loop takes it: a BLE transfer under way stops first
                    val vpn = AndroidNet.vpn(this)  // a VPN may keep the bean's sockets off the hotspot: say so at the tap
                    val recording = b.hw["recording"] == true
                    DeviceLog.app(b.name, "bean_wifi_ask", "要 Wi-Fi 快传（手动）" + (if (vpn) "；开着 VPN" else "") + (if (recording) "；豆子在录音" else ""),
                        fields = mapOf("vpn" to vpn, "recording" to recording))
                    result.success(if (recording) "recording" else if (vpn) "vpn" else "ok")
                }
                "pause" -> {  // the connected recorder (an LR board or a bean) keeps nothing for s seconds (0: records again)
                    if (RecorderService.pause(call.argument<Int>("s")!!)) result.success(null) else result.error("notConnected", null, null)
                }
                "glance" -> {  // 设置 › 锁屏显示对话内容 (SU-776): the conversation on the lock screen too; uploads ask for its topic
                    RecorderService.glance = call.argument<Boolean>("on")!!
                    getSharedPreferences("recorder", MODE_PRIVATE).edit().putBoolean("glance", RecorderService.glance).apply()
                    result.success(null)
                }
                "dfu" -> {  // a package from the server for `model`: only onto a recorder that said it is that model
                    val p = getSharedPreferences("recorder", MODE_PRIVATE)
                    val addr = p.getString("bleAddress", null); val model = p.getString("bleModel", null)
                    val want = call.argument<String>("model"); val zip = call.argument<ByteArray>("zip")!!
                    val sha = java.security.MessageDigest.getInstance("SHA-256").digest(zip).joinToString("") { "%02x".format(it) }
                    val allowLowBattery = call.argument<Boolean>("allowLowBattery") == true
                    val no = Dfu.refusal(want, model, addr, RecorderService.slicer != null, sha, call.argument<String>("sha256"),
                                         call.argument<String>("version"), p.getString("bleFw", null),
                                         call.argument<Int>("battery"), call.argument<Int>("mv"), call.argument<String>("charge"),
                                         allowLowBattery)
                    if (no != null) result.error(no["code"] as String, null, no)
                    else {  // refusal() checked both
                        val f = File(cacheDir, "$model.zip").apply { writeBytes(zip) }
                        Dfu.log = DfuLog(Ble.tag(p.getString("bleName", null) ?: model!!), p.getString("bleFw", null),
                                         call.argument<String>("version") ?: "?", zip.size, sha, call.argument<Int>("battery"),
                                         allowLowBattery = allowLowBattery)
                        Dfu.start(this, addr!!, p.getString("bleName", null) ?: model!!, f); result.success(null)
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
        if (requestCode != PICK_FILES) return  // the files a page's picker chose, or none when it was closed
        val clip = data?.clipData
        val uris = if (clip != null) (0 until clip.itemCount).map { clip.getItemAt(it).uri } else listOfNotNull(data?.data)
        picked?.success(if (resultCode == RESULT_OK) uris.map { it.toString() } else emptyList())
        picked = null
    }

    private companion object { const val PICK_FILES = 3 }
}

/** Opus frames from the microphone's encoder cut into self-contained Ogg files whose length depends on the app state,
 *  named by the wall time of their first frame. With the BLE recorder as the source (`ble`) the microphone stays off:
 *  BleLink makes the pieces, as long as sliceS() says, and counts them in `files`. */
class Slicer(private val dir: File, @Volatile var fgS: Int, @Volatile var bgS: Int, @Volatile var offS: Int,
             private val ble: Boolean = false, private val am: AudioManager? = null, private val device: String = "phone") {
    @Volatile var foreground = true
    @Volatile var screenOff = false
    @Volatile private var running = false
    @Volatile var files = 0
    @Volatile var error: String? = null
    /** The BLE recorder's name: pieces carry it in their file name (start@name.ogg) and go up as that device. */
    @Volatile var tag: String? = null
    private var thread: Thread? = null
    private val sr = 16000
    val input = MicInput(sr)

    // the piece being written; only the slicer thread touches these
    private var format: MediaFormat? = null
    private var muxer: MediaMuxer? = null
    private var track = 0
    private var part: File? = null
    private var fileStartUs = 0L
    private var fileSlice = 0

    fun sliceS() = if (screenOff) offS else if (foreground) fgS else bgS

    fun start() {
        android.util.Log.i("live-record", "slicer start fg=$fgS bg=$bgS off=$offS ble=$ble")
        running = true
        if (!ble) thread = Thread { try { micLoop() } catch (e: Exception) { error = e.toString() } }.also { it.start() }
    }

    fun stop() { android.util.Log.i("live-record", "slicer stop"); running = false; thread?.join(5000) }

    /** One Opus packet at `ptsUs` after `wallMs`: rotates at a frame boundary when the slice length is up, or the
     *  length now is shorter and the piece is already that long (the app came to the front, a page started watching),
     *  as on iOS. */
    private fun write(buf: ByteBuffer, offset: Int, size: Int, flags: Int, wallMs: Long, ptsUs: Long) {
        val state = sliceS()
        if (muxer != null && (ptsUs - fileStartUs >= fileSlice * 1_000_000L ||
                (state < fileSlice && ptsUs - fileStartUs >= state * 1_000_000L))) closeFile()
        if (muxer == null) {
            part = File(dir, "${wallMs + ptsUs / 1000}${tag?.let { "@$it" } ?: ""}.part")
            muxer = MediaMuxer(part!!.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_OGG).also {
                track = it.addTrack(format!!)
                it.start()
            }
            fileStartUs = ptsUs
            fileSlice = state
        }
        muxer!!.writeSampleData(track, buf, MediaCodec.BufferInfo().apply { set(offset, size, ptsUs - fileStartUs, flags) })
    }

    private fun closeFile() {
        muxer?.let { it.stop(); it.release() }
        muxer = null
        part?.let { it.renameTo(File(it.path.removeSuffix(".part") + ".ogg")); files++ }
        part = null
    }

    // What the server's timeline says of this recording, as device-log events of the phone's audio
    // name: why it heard nothing (mic_lost, its reason, then mic_back), and when the phone played media aloud (media_on/off)
    private var lost: String? = null  // the mic_lost sent, until its mic_back; the slicer thread's
    private var aloud = false         // media_on sent, until its media_off

    /** Since Android 10 the system silences a recording while a call or another app holds the microphone (the app gets
     *  zeros, no error): its recording configuration says so. Media counts as aloud while something plays and no
     *  headphones are connected; a Bluetooth or BLE speaker counts as headphones (no telling them apart: leaving media
     *  unmarked costs less than marking people as media). This app's own 收听 counts as media (isMusicActive cannot
     *  tell whose): only a note for the summary's model. */
    private fun watch(rec: AudioRecord) {
        val am = am ?: return
        if (rec.activeRecordingConfiguration?.isClientSilenced == true) {
            if (lost == null) {
                val call = am.mode == AudioManager.MODE_IN_CALL || am.mode == AudioManager.MODE_IN_COMMUNICATION
                lost = if (call) "call" else "other_app"  // Android names no app
                DeviceLog.app(device, "mic_lost", "手机麦克风没在录：${if (call) "通话中" else "麦克风被其他 App 占用"}", "warn", mapOf("reason" to lost))
            }
            return  // not media meanwhile: a call plays on the receiver
        } else if (lost != null) {
            lost = null
            DeviceLog.app(device, "mic_back", "手机麦克风接着录了")
        }
        val now = am.isMusicActive && am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).none { it.type in QUIET }
        if (now != aloud) {
            aloud = now
            DeviceLog.app(device, if (now) "media_on" else "media_off", if (now) "手机在外放音乐或视频" else "手机停止外放")
        }
    }

    companion object {
        /** The app adds no gain of its own (the phone is louder than the standard already), and each microphone piece
         *  goes up with it (capture_gain_db); MIC until the 11-19 AGC test picks a source. A change needs a new
         *  calibration. */
        const val CAPTURE_GAIN_DB = 0
        const val SOURCE = MediaRecorder.AudioSource.MIC
        private val QUIET = setOf(AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES, AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO, AudioDeviceInfo.TYPE_USB_HEADSET, AudioDeviceInfo.TYPE_BLE_HEADSET,
            AudioDeviceInfo.TYPE_BLE_SPEAKER, AudioDeviceInfo.TYPE_HEARING_AID)
    }

    private fun micLoop() {
        val startWall = System.currentTimeMillis()
        val minBuf = AudioRecord.getMinBufferSize(sr, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val rec = AudioRecord(SOURCE, sr, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, minBuf * 4)
        val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
        codec.configure(MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, sr, 1).apply {
            setInteger(MediaFormat.KEY_BIT_RATE, 24000)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, sr * 2)  // one second of PCM
        }, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        codec.start()
        rec.startRecording()
        DeviceLog.appChanged(device, "capture", "采集：App 增益 $CAPTURE_GAIN_DB dB · 音源 MIC", mapOf("capture_gain_db" to CAPTURE_GAIN_DB, "audio_source" to "MIC"))
        // The encoder's own header says pre-skip 104: its 6.5 ms lookahead counted at 16 kHz, in a 48 kHz field
        // (AOSP C2SoftOpusEnc), and every piece repeated it, cutting 2.2 ms of real audio at each seam. The
        // encoder runs on across pieces, so only the run's first piece has the delay to skip: 6.5 ms = 312 at 48 kHz.
        val rest = Ble.opusFormat(0)
        format = Ble.opusFormat(312)
        val pcm = ByteArray(sr * 2 / 50)  // 20 ms
        var samples = 0L                  // fed to the encoder
        val info = MediaCodec.BufferInfo()
        var reads = 0

        fun drain(eos: Boolean) {
            while (true) {
                val i = codec.dequeueOutputBuffer(info, if (eos) 10000 else 0)
                if (i == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) continue
                if (i < 0) { if (eos && i == MediaCodec.INFO_TRY_AGAIN_LATER) continue else break }
                if (info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                    write(codec.getOutputBuffer(i)!!, info.offset, info.size, info.flags, startWall, info.presentationTimeUs)
                    format = rest
                }
                codec.releaseOutputBuffer(i, false)
                if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
            }
        }

        while (running) {
            val n = rec.read(pcm, 0, pcm.size)
            if (++reads % 100 == 0) watch(rec)  // every 2 s
            if (n <= 0) continue
            input.observe(pcm, n)
            val i = codec.dequeueInputBuffer(100_000)
            if (i >= 0) {
                codec.getInputBuffer(i)!!.apply { clear(); put(pcm, 0, n) }
                codec.queueInputBuffer(i, 0, n, samples * 1_000_000L / sr, 0)
                samples += n / 2
            }
            drain(false)
        }
        rec.stop(); rec.release()
        if (lost != null) { lost = null; DeviceLog.app(device, "mic_back", "停止录音") }
        if (aloud) { aloud = false; DeviceLog.app(device, "media_off", "停止录音，不再看手机外放") }
        val i = codec.dequeueInputBuffer(100_000)
        if (i >= 0) codec.queueInputBuffer(i, 0, 0, samples * 1_000_000L / sr, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
        drain(true)
        closeFile()
        codec.stop(); codec.release()
    }
}

/** 导出音频's files to the app they are shared to; a class of its own, so no plugin's FileProvider entry clashes with it. */
class ShareProvider : FileProvider()
