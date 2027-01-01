package com.suyiiyii.live_record

import android.annotation.SuppressLint
import android.app.PendingIntent
import android.app.ActivityManager
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.BluetoothLeScanner
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.BroadcastReceiver
import android.content.Intent
import android.content.IntentFilter
import android.content.SharedPreferences
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import android.os.ParcelUuid
import android.os.PowerManager
import android.os.SystemClock
import android.net.Uri
import android.util.Log
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.io.Writer
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ExecutionException
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.UUID

/** The exiting owner retries stop immediately, even when cancelled; PI cancellation is an auxiliary OS cleanup.
 * Android 14 GattService registers a CancelListener which calls stopScan(PendingIntent). Neither a returned
 * cancel request nor a returned stop call proves radio state. Never start a replacement after an unconfirmed stop. */
internal fun beanStopScan(stop: () -> Unit, cancel: () -> Unit, diagnostic: (Exception) -> Unit = {}) {
    var failure: Exception? = null
    try {
        repeat(2) {
            try { stop(); return }
            catch (e: Exception) {
                beanTiming { diagnostic(e) }
                if (failure == null) failure = e else if (failure !== e) failure!!.addSuppressed(e)
            }
        }
        throw BeanScanWait.CleanupFailure(failure!!)
    } finally {
        try { cancel() }  // Always after explicit stop attempts, including service cancellation and Bluetooth-off.
        catch (e: Exception) {
            beanTiming { diagnostic(e) }
            if (failure == null) throw BeanScanWait.CleanupFailure(e)
            else if (failure !== e) failure!!.addSuppressed(e)
        }
    }
}

/** Keep the original platform identity through failures, for both restored and newly started scans. */
internal class BeanScanOwner<T : Any>(private val stop: (T) -> Unit, private val cancel: (T) -> Unit,
                                     private val diagnostic: (Exception) -> Unit = {}) {
    private var owned: T? = null
    fun own(registration: T) { check(owned == null); owned = registration }
    fun clean() {
        val registration = owned ?: return
        beanStopScan({ stop(registration) }, { cancel(registration) }, diagnostic)
        owned = null  // A cancelled PI must never be reconstructed in place of an original whose stop failed.
    }
}

/** One system scan at a time; duplicate or late deliveries cannot start a second connection. */
internal class BeanScanWait<T>(private val name: String, private val start: () -> Unit, private val stop: () -> Unit,
                               private val now: () -> Long = { System.nanoTime() / 1_000_000 }) {
    private var found: CompletableFuture<T>? = null
    private var retryAfter = 0L
    @Volatile var retrying = false
        private set
    internal class ScanFailure(cause: Exception) : IOException(cause.message, cause)
    internal class CleanupFailure(cause: Exception) : IOException(cause.message, cause)
    internal open class Unavailable : IOException("link unavailable")

    fun await(timeoutMs: Long = TimeUnit.MINUTES.toMillis(10), deadline: Long? = null,
              register: () -> Unit = start, unregister: () -> Unit = stop): T? {
        val f = CompletableFuture<T>()
        synchronized(this) { check(found == null); found = f }
        var failure: Throwable? = null
        try {
            try { register() }
            catch (e: InterruptedException) { throw e }
            catch (e: Unavailable) { throw e }
            catch (e: CleanupFailure) { throw e }
            catch (e: Exception) { throw ScanFailure(e) }
            val remaining = deadline?.let { (it - now()).coerceAtLeast(0) } ?: timeoutMs
            return f.get(remaining, TimeUnit.MILLISECONDS)
        } catch (_: TimeoutException) { return null }  // registration failures may arrive without an error intent
        catch (e: ExecutionException) { failure = e.cause!!; throw e.cause!! }
        catch (e: Throwable) { failure = e; throw e }
        finally {
            synchronized(this) { found = null }
            try { unregister() }
            catch (cleanup: Exception) {
                if (failure is InterruptedException || failure is Unavailable) {
                    failure.addSuppressed(cleanup)  // Preserve cancellation/Bluetooth-off and their retry semantics.
                } else {
                    failure?.let { cleanup.addSuppressed(it) }
                    throw if (cleanup is CleanupFailure) cleanup else CleanupFailure(cleanup)
                }
            }
        }
    }

    @Synchronized fun deliver(beanName: String, connectable: Boolean, value: T) =
        beanName == name && connectable && now() >= retryAfter && (found?.complete(value) ?: false)
    @Synchronized fun fail(e: Exception, scanError: Boolean = true) {
        found?.completeExceptionally(if (scanError) ScanFailure(e) else e)
    }

    /** Register the next scan immediately; only its results wait out a failed attempt. Log once per streak. */
    @Synchronized fun backoff(): Boolean {
        retryAfter = now() + 5000
        return (!retrying).also { retrying = true }
    }
    @Synchronized fun connected() { retryAfter = 0; retrying = false }

    /** The service and JVM regression tests use the same exception/retry path. */
    fun loop(on: () -> Boolean, attempt: () -> Boolean, retry: (Exception) -> Boolean, log: (Exception) -> Unit) {
        while (on()) {
            try { if (!attempt()) return }
            catch (_: InterruptedException) { return }
            catch (e: Exception) {
                if (retry(e) && backoff()) log(e)
                // No scan survives a registration/system error. Keep connection failures result-driven.
                if (e is ScanFailure || e is CleanupFailure) try { Thread.sleep(5000) } catch (_: InterruptedException) { return }
            }
        }
    }
}

/** One rollover allowance, consumed even when unavailable. The service and JVM tests share this path. */
internal class BeanDiscovery<T>(name: String, private val now: () -> Long,
    private val start: (Mode, String) -> Boolean, private val stop: (Mode, String) -> Unit,
    private val report: (Map<String, Any?>) -> Unit = {}) {
    enum class Mode { FAST, POWER }
    val wait = BeanScanWait<T>(name, {}, {}, now)
    private var rollover = false
    private var lastFast: Long? = null
    private var reason = "ordinary"
    /** System scan broadcasts (results or an error), the results in them (any bean: the filter is the bean service),
     *  whether this bean was among them, and the age of its oldest result when delivered (now − ScanResult.timestampNanos). */
    private class Heard { var callbacks = 0; var results = 0; var sawBean = false; var beanAgeMs: Long? = null }
    private class Registration(val id: String, val deadline: Long?) { val heard = Heard() }
    @Volatile private var active: Registration? = null
    /** Broadcasts for an ended (or expired) registration since the last report: never delivered, only counted. */
    private var late = Heard()

    fun again(e: BeanSync.Again) { rollover = e.naturalRollover }
    private fun timing(fields: Map<String, Any?>) = beanTiming { report(fields) }

    fun find(foreground: Boolean, available: () -> Boolean): T? {
        val natural = rollover
        rollover = false
        reason = if (natural) "natural_rollover" else "ordinary"
        if (!available()) return null
        val t = now()
        val eligible = natural && foreground && lastFast?.let { t - it < 60_000 } != true
        timing(mapOf("event" to "eligibility", "reason" to reason, "foregroundImportance" to foreground,
            "fastEligible" to eligible, "fastBudgetMs" to 2000, "cooldownMs" to 60_000))
        if (eligible) {
            lastFast = t
            try { phase(Mode.FAST, 2000, t + 2000)?.let { return if (available()) it else null } }
            catch (_: BeanScanWait.ScanFailure) { /* Only scan errors fall back, never cancellation or Bluetooth off. */ }
        }
        if (!available()) return null
        val result = phase(Mode.POWER, TimeUnit.MINUTES.toMillis(10))
        return if (available()) result else null
    }

    private fun phase(mode: Mode, budget: Long, deadline: Long? = null): T? {
        val registration = Registration(UUID.randomUUID().toString(), deadline)
        val began = deadline?.minus(budget) ?: now()
        var outcome = "exception"
        return try {
            val result = wait.await(budget, deadline, register = {
                synchronized(this) { active = registration }
                check(start(mode, registration.id)) { "scan registration rejected" }
            }, unregister = {
                synchronized(this) { active = null }  // Reject deliveries before stopping, including synchronous stop callbacks.
                stop(mode, registration.id)
            })
            outcome = if (result == null) "timeout" else "found"
            result
        } catch (e: InterruptedException) { outcome = "cancelled"; throw e }
        catch (e: BeanScanWait.Unavailable) { outcome = "unavailable"; throw e }
        catch (e: BeanScanWait.ScanFailure) { outcome = "scan_error"; throw e }
        finally {
            timing(mapOf("phase" to registration.id, "requestedMode" to if (mode == Mode.FAST) "LOW_LATENCY" else "LOW_POWER",
                "reason" to reason, "budgetMs" to budget, "elapsedMs" to (now() - began), "outcome" to outcome) +
                synchronized(this) { val h = registration.heard; val l = late; late = Heard()
                    mapOf("callbacks" to h.callbacks, "results" to h.results, "sawBean" to h.sawBean, "beanAgeMs" to h.beanAgeMs,
                        "lateCallbacks" to l.callbacks, "lateResults" to l.results, "lateSawBean" to l.sawBean, "lateBeanAgeMs" to l.beanAgeMs) })
        }
    }

    @Synchronized fun accepts(id: String): Boolean =
        active?.let { it.id == id && (it.deadline == null || now() < it.deadline) } == true
    /** A system scan callback for registration `id`, counted in the next phase report: under its own round while that
     *  round accepts it, else as `late` (held back by the system and handed over after the round ended). */
    @Synchronized fun heard(id: String, results: Int, beanAgeMs: Long?) {
        val h = if (accepts(id)) active!!.heard else late
        h.callbacks++; h.results += results
        if (beanAgeMs != null) { h.sawBean = true; h.beanAgeMs = maxOf(h.beanAgeMs ?: beanAgeMs, beanAgeMs) }
    }
    @Synchronized fun deliver(id: String, name: String, connectable: Boolean, value: T): Boolean =
        accepts(id) && wait.deliver(name, connectable, value)
    @Synchronized fun fail(id: String, error: Exception) { if (active?.id == id) wait.fail(error) }
    fun unavailable(error: Exception) { wait.fail(error, scanError = false) }
}

/** The existing connectedDevice service owns the sessions; this receiver wakes every active bean's scan waiter. */
class BeanScanReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) {
        RecorderService.beanLinks.values.forEach { it.scanResult(intent) }
    }
}

/** A scan result's bean: its name (from the MAC in its manufacturer data) and the flags byte it advertises (bit 7:
 *  bound to the vendor app); null when it is no bean. */
fun beanAdv(r: ScanResult): Pair<String, Int>? {
    val rec = r.scanRecord ?: return null
    if (rec.serviceUuids?.contains(ParcelUuid(Bean.SERVICE)) != true) return null
    val m = rec.manufacturerSpecificData ?: return null
    if (m.size() == 0) return null
    return (Bean.name(m.keyAt(0), m.valueAt(0)) ?: return null) to Bean.flags(m.keyAt(0), m.valueAt(0))
}

/** The D3200 recorder bean the person added (prefs bleName, D3200-XXXX), over BLE: found by scanning for its service
 *  and its MAC (its address changes), connected without pairing (the bean asks for none), its notifications into
 *  BeanSync, which does the rest. One thread: scan, connect, session, then scan again as soon as the link goes.
 *  What it advertises is logged when its flags or connectability change (the vendor-bound bit). A debug capture of
 *  each session's frames, keys and audio goes to <external files>/bean-capture/ while a file `on` is there (adb), for replays. */
@SuppressLint("MissingPermission")
class BeanLink(private val ctx: Context, private val prefs: SharedPreferences, chunks: File,
               private val sliceS: () -> Int, private val onPiece: (Int) -> Unit, private val onName: (String) -> Unit,
               private val onReport: (String, Map<String, Any?>) -> Unit,
               val name: String = prefs.getString("bleName", null) ?: "") {
    @Volatile private var access: Ownership? = null
    private fun checkAccess() {
        val a = access ?: throw Gone()
        if (!on || !a.valid() || a.committed && !a.active()) throw Gone()
    }
    internal fun trial(d: BluetoothDevice, a: Ownership) = connect(d, a)
    /** Wi-Fi fast transfer asked for (MainActivity's beanWifi, the device page): BeanSync's next pass takes it */
    @Volatile var wifiWanted = false
    @Volatile var wifiLease: String? = null
    @Volatile private var wifi: BeanWifi? = null  // while there is one, BeanSync's bytes go over it

    fun releaseWifiLock() {
        val lease = wifiLease
        wifiLease = null
        if (lease != null) BeanWifiMutex.release(name, lease)
    }
    private val adapter = ctx.getSystemService(BluetoothManager::class.java).adapter
    @Volatile private var on = true
    @Volatile private var gatt: BluetoothGatt? = null
    @Volatile private var linkState: Map<String, Any?> = say("scanning", "name" to name)
    @Volatile private var inSession = false
    @Volatile private var lastSeen: Long? = null
    @Volatile private var rssi: Int? = null
    @Volatile private var mtu = 23
    @Volatile private var downStatus = 0
    private var advFlags = -2
    private var advConnectable: Boolean? = null
    private var capture: Writer? = null
    private var captured = 0L
    private var linkEstablished = false
    private var connectionPhase: String? = null

    private class Gone : BeanScanWait.Unavailable()
    private val GONE = ByteArray(0)
    private val notes = LinkedBlockingQueue<ByteArray>()

    private val events = DeviceLog.channel()
    private val uploads = RecorderService.uploader
    private val io = object : BeanSync.Io {
        override fun send(frame: ByteArray) {
            checkAccess()
            wifi?.let { check(Bean.allowed(frame, sync.deletable, wifi = true)) { "not sent: ${Bean.hex(frame)}" }; return it.send(frame) }
            write(gatt ?: throw Gone(), frame)
        }
        override fun receive(ms: Long): ByteArray? {
            checkAccess()
            wifi?.let { return it.receive(ms) }
            if (adapter?.isEnabled != true) throw Gone()  // Bluetooth off: no disconnect callback comes
            val b = notes.poll(ms, TimeUnit.MILLISECONDS) ?: return null
            if (b === GONE) { notes.put(GONE); throw Gone() }
            return b
        }
        override fun now() = System.currentTimeMillis()
        override fun monotonicNow() = SystemClock.elapsedRealtime()
        override fun heat() = DeviceLog.heat()
        override fun liveUnits() = sliceS() * 50
        override fun watched() = SystemClock.elapsedRealtime() < Uploader.watchedUntil
        override fun log(kind: String, text: String, level: String?, fields: Map<String, Any?>, at: Long?) {
            Log.i("live-record", "bean $kind: $text")
            events.app(name, kind, text, level,
                if (kind == "bean_connect_step") fields + ("phase" to connectionPhase) else fields, at)
        }
        override fun report(hw: Map<String, Any?>) = onReport(name, hw + mapOf("name" to name, "rssi" to rssi))
        override fun hold(at: Long?) = prefs.edit().apply { if (at == null) remove("hold:$name") else putLong("hold:$name", at) }.apply()
        override fun held() = prefs.getLong("hold:$name", -1).takeIf { it >= 0 }
        override fun liveFrom(at: Long) = prefs.edit().putLong("live:$name", at).apply()
        override fun wifiKeep(open: Boolean, fastAt: Long) = prefs.edit().apply {
            if (open) putBoolean("wifiOpen:$name", true) else remove("wifiOpen:$name")
            if (fastAt > 0) putLong("wifiAt:$name", fastAt) else remove("wifiAt:$name")
        }.apply()
        override fun wifiKept() = prefs.getBoolean("wifiOpen:$name", false) to prefs.getLong("wifiAt:$name", 0)
        override fun refused() = prefs.getStringSet("refused:$name", null).orEmpty().map(String::toLong).toSet()
        override fun coverage(since: Long, until: Long) = uploads?.coverage(name, since, until)
        override fun end(at: Long) { prefs.edit().putLong("end:$name", at).commit() }  // Uploader.ends() sends it
        override fun piece() = onPiece(1)
        /** A Bluetooth headset shares the phone's radio (SCO: a headset in call mode), as may a call or a recording
         *  (MODE_IN_COMMUNICATION: this app's voice question too); power, and whether the app is in front. */
        override fun phoneState(): Map<String, Any?> {
            val am = ctx.getSystemService(AudioManager::class.java)
            val bt = mapOf(AudioDeviceInfo.TYPE_BLUETOOTH_SCO to "BluetoothSCO", AudioDeviceInfo.TYPE_BLUETOOTH_A2DP to "BluetoothA2DP",
                26 to "BluetoothLE", 27 to "BluetoothLE")  // TYPE_BLE_HEADSET, TYPE_BLE_SPEAKER (API 31)
            val me = ActivityManager.RunningAppProcessInfo().also(ActivityManager::getMyMemoryState)
            return DeviceLog.phone().filterKeys { it in setOf("phone_battery", "phone_charging", "low_power", "thermal") } + mapOf(
                "audio_out" to am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).mapNotNull { bt[it.type] }.distinct(),
                "audio_mode" to am.mode, "call" to (am.mode == AudioManager.MODE_IN_CALL || am.mode == AudioManager.MODE_IN_COMMUNICATION),
                "other_audio" to am.isMusicActive,
                "foreground" to (me.importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND))
        }
        override fun wifiAsked() = wifiWanted.also { wifiWanted = false }
        override fun hotspotConfig(): BeanHotspotConfig = CaptureUploadStore.effective(prefs).beanHotspot
        override fun wifiOn() = AndroidNet.wifiOn(ctx)
        override fun pauseKeep(until: Long) = prefs.edit().apply { if (until > 0) putLong("pause:$name", until) else remove("pause:$name") }.apply()
        override fun pauseKept() = prefs.getLong("pause:$name", 0)
        override fun wifiJoin(ssid: String, password: String, endpoint: ByteArray, timeoutMs: Long) =
            wifiJoin(ssid, password, endpoint, timeoutMs, hotspotConfig().packetGapMs)
        override fun wifiJoin(ssid: String, password: String, endpoint: ByteArray, timeoutMs: Long, packetGapMs: Int) {
            // the BLE link goes meanwhile (the bean drops it): its GONE waits in `notes` for the way back, which ends the session
            checkAccess()
            val lease = BeanWifiMutex.acquire(name, lease = wifiLease)
            if (lease == null) {
                val other = BeanWifiMutex.holder()
                log("bean_wifi_busy", "另一台录音设备（${other ?: "?"}）正在 Wi-Fi 快传，先继续蓝牙传输", "warn", mapOf("holder" to other), null)
                throw Bean.Fail("another bean holds Wi-Fi fast transfer ($other)", "beanWifiOtherBusy")
            }
            wifiLease = lease
            val w = BeanWifi(ssid, password, AndroidNet(ctx) { k, t, l, f -> log(k, t, l, f, null) },
                packetGapMs = packetGapMs) { k, t, l, f -> log(k, t, l, f, null) }
            w.onStep = { step, n -> sync.wifiAt(mapOf("step" to step, "try" to n)) }
            wifi = w
            try { w.open(endpoint, timeoutMs) } catch (e: Exception) { wifiLeave(); throw e }
        }
        override fun wifiLeave() {
            try { wifi?.close() } finally {
                wifi = null
            }
        }
        override fun wifiFinished() = releaseWifiLock()
        override fun wifiReconnect() { checkAccess(); (wifi ?: throw IOException("no Wi-Fi socket")).reconnect() }
        override fun trace(what: String, v: Map<String, Any?>) {
            val w = capture ?: return
            val line = JSONObject(v + mapOf("t" to System.currentTimeMillis(), "what" to what)).toString()
            captured += line.length
            if (captured > 200L shl 20) { w.close(); capture = null; return }  // 200 MB: a capture is for a short test
            w.write(line); w.write("\n"); w.flush()  // each line: an app killed mid-session keeps what it had
        }
    }

    private val pieces = chunks
    private var generation = ""
    @Volatile private var sync: BeanSync = BeanSync(name, File(chunks.parentFile, "bean/$name.json"), chunks, io)
    private val thread = Thread { loop() }

    val state get() = if (inSession) sync.state else linkState
    /** The session is up (its key exchange and first reads done): recording or not. */
    val connected get() = access?.active() == true && inSession && sync.state["code"] in setOf("beanIdle", "joining", "connected")
    val hw get() = sync.hw + sync.owed + mapOf("name" to name)
    val wifiNote get() = sync.wifiNote
    var wifiStep
        get() = sync.wifiStep
        set(value) { sync.wifiStep = value }
    val syncDoneKb get() = sync.syncDoneKb
    val syncTotalKb get() = sync.syncTotalKb
    /** The sync summary (BeanSync.ledger()): the status's `sync`. */
    val ledger get() = sync.sync
    /** When the person's pause ends (wall ms), as the status's pausedUntil; 0: none. */
    val pausedUntil get() = sync.pausedUntil

    fun control(action: BeanSync.Action, seconds: Int = 0, done: (Boolean) -> Unit = {}) =
        connected && sync.request(action, seconds, done)

    fun start() { Ownership.migrate(prefs); thread.start() }

    /** A fast transfer waiting for BLE that has not come back (BeanSync.wifiWait()): checked while no session runs. */
    fun wifiWait() { if (!inSession) sync.wifiWait() }

    fun stop() {
        on = false
        thread.interrupt()
        gatt?.disconnect()
        wifi?.close()
        wifi = null
        releaseWifiLock()
        access?.close()
    }

    private fun loop() = scan.loop({ on }, {
        linkEstablished = false
        if (!Bean.isBean(name) || !BoundDeviceStore.contains(prefs, name)) {
            linkState = say("unbound")
            false
        } else {
            if (adapter?.isEnabled != true) {
                discovery.find(false) { false }  // Consume a rollover allowance even while Bluetooth is unavailable.
                linkState = say("bluetoothOff"); Thread.sleep(5000)
            } else find()?.let { if (available()) { connect(it) } }
            true
        }
    }, { e ->
        when (e) {
            is BeanSync.Again -> {
                discovery.again(e)
                scanTiming(mapOf("event" to "session_again", "reason" to if (e.naturalRollover) "natural_rollover" else "other_again"))
                false
            }  // straight back; only natural rollover allows fast discovery
            is Gone -> !linkEstablished
            else -> {
                if (on) linkState = say("linkError", "detail" to (e.message ?: "$e"))
                true
            }
        }
    }, { e -> Log.w("live-record", "bean: $e; retry on scan results after 5 s") })

    private fun scanIntent(mode: BeanDiscovery.Mode, id: String): PendingIntent {
        val reqCode = (name.hashCode() * 31) + mode.ordinal
        return PendingIntent.getBroadcast(ctx, reqCode, Intent(ctx, BeanScanReceiver::class.java)
            .setAction("${ctx.packageName}.BEAN_SCAN.${mode.name}.${Ble.tag(name)}").setData(Uri.parse("bean-scan:$id")),
            PendingIntent.FLAG_UPDATE_CURRENT or (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0))
    }
    private fun available() = on && !Thread.currentThread().isInterrupted && adapter?.isEnabled == true &&
        BoundDeviceStore.contains(prefs, name)
    private var cleanedScans = false
    private val scanOwner = BeanScanOwner<Pair<BluetoothLeScanner, PendingIntent>>(
        { (scanner, intent) -> scanner.stopScan(intent) }, { (_, intent) -> intent.cancel() }, { e ->
            Log.w("live-record", "bean scan cleanup: ${e.javaClass.simpleName}")
        })

    private fun stopOwnedScan() {
        try { scanOwner.clean() }
        catch (e: Exception) {
            cleanedScans = false
            throw e  // Retain the ORIGINAL PI object for any later explicit cleanup, even after cancel().
        }
    }

    @Suppress("DEPRECATION")
    internal fun scanResult(intent: Intent) {
        if (!on || !BoundDeviceStore.contains(prefs, name)) return
        val id = intent.data?.schemeSpecificPart ?: return
        val results = intent.getParcelableArrayListExtra<ScanResult>(BluetoothLeScanner.EXTRA_LIST_SCAN_RESULT).orEmpty()
        beanTiming {
            val at = SystemClock.elapsedRealtimeNanos()
            discovery.heard(id, results.size, results.filter { beanAdv(it)?.first == name }.maxOfOrNull { (at - it.timestampNanos) / 1_000_000 })
        }
        if (!discovery.accepts(id)) return
        val error = intent.getIntExtra(BluetoothLeScanner.EXTRA_ERROR_CODE, 0)
        if (error != 0) { discovery.fail(id, Exception("scan failed: $error")); return }
        for (r in results) {
            val (n, flags) = beanAdv(r) ?: continue
            if (n != name || !on || !BoundDeviceStore.contains(prefs, name)) continue
            rssi = r.rssi
            if (flags != advFlags || r.isConnectable != advConnectable) {
                advFlags = flags; advConnectable = r.isConnectable
                events.app(name, "bean_adv", "豆子在广播：标志 0x%02X（%s），%s，信号 %d dBm".format(flags,
                    if (flags >= 0 && flags and 0x80 != 0) "已绑定厂商 App" else "未绑定厂商 App", if (r.isConnectable) "可连接" else "不可连接", r.rssi),
                    fields = mapOf("flags" to flags, "connectable" to r.isConnectable, "rssi" to r.rssi))
            }
            if (discovery.deliver(id, n, r.isConnectable, r.device) && !scan.retrying) {
                val power = ctx.getSystemService(PowerManager::class.java)
                val interactive = power.isInteractive
                val idle = power.isDeviceIdleMode
                val text = "系统扫描发现豆子，开始重连（interactive=$interactive，deviceIdle=$idle）"
                Log.i("live-record", "bean connect: $text")
                events.app(name, "connect", text, fields = mapOf("path" to "pendingIntent",
                    "interactive" to interactive, "deviceIdle" to idle))
            }
        }
    }

    /** A filtered PendingIntent scan wakes us in the background without a wake lock.
     *  The bean is unpaired and changes address, so autoConnect to an old address is insufficient. Android's BLE
     *  background guide recommends this API: https://developer.android.com/develop/connectivity/bluetooth/ble/background
     *  Keep ALL_MATCHES: a bean can first advertise as non-connectable, then become connectable at the same address.
     *  Renew after 10 minutes: Android can silently drop a failed PendingIntent scanner registration. */
    private val discovery by lazy {
        BeanDiscovery<BluetoothDevice>(name, { SystemClock.elapsedRealtime() }, { mode, id ->
            if (Thread.currentThread().isInterrupted) throw InterruptedException()
            if (!available()) throw Gone()
            val scanner = adapter?.bluetoothLeScanner ?: throw Gone()
            stopOwnedScan()  // An unconfirmed prior stop must finish before any replacement registration.
            // Remember per-device scan identities so a new process can remove registrations left by a killed service.
            if (!cleanedScans) {
                for (oldMode in BeanDiscovery.Mode.entries) {
                    prefs.getString("beanScan:$name:${oldMode.name}", null)?.let {
                        val old = scanIntent(oldMode, it)
                        scanOwner.own(scanner to old)
                        stopOwnedScan()
                    }
                    prefs.getString("beanScan:${oldMode.name}", null)?.let {
                        val oldLegacy = PendingIntent.getBroadcast(ctx, 0,
                            Intent(ctx, BeanScanReceiver::class.java)
                                .setAction("${ctx.packageName}.BEAN_SCAN.${oldMode.name}").setData(Uri.parse("bean-scan:$it")),
                            PendingIntent.FLAG_UPDATE_CURRENT or (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0))
                        scanOwner.own(scanner to oldLegacy)
                        stopOwnedScan()
                    }
                }
                val legacy = PendingIntent.getBroadcast(ctx, 0,
                    Intent(ctx, BeanScanReceiver::class.java).setAction("${ctx.packageName}.BEAN_SCAN"),
                    PendingIntent.FLAG_UPDATE_CURRENT or (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0))
                scanOwner.own(scanner to legacy)
                stopOwnedScan()
                cleanedScans = true
            }
            check(prefs.edit().putString("beanScan:$name:${mode.name}", id).commit()) { "cannot retain scan cleanup identity" }
            val intent = scanIntent(mode, id)
            scanOwner.own(scanner to intent)
            val error = scanner.startScan(listOf(ScanFilter.Builder().setServiceUuid(ParcelUuid(Bean.SERVICE)).build()),
                ScanSettings.Builder().setScanMode(if (mode == BeanDiscovery.Mode.FAST) ScanSettings.SCAN_MODE_LOW_LATENCY
                    else ScanSettings.SCAN_MODE_LOW_POWER).setCallbackType(ScanSettings.CALLBACK_TYPE_ALL_MATCHES)
                    .setReportDelay(0).build(), intent)
            scanTiming(mapOf("phase" to id, "requestedMode" to if (mode == BeanDiscovery.Mode.FAST) "LOW_LATENCY" else "LOW_POWER",
                "registrationCode" to error, "event" to "registration_returned"))
            error == 0  // Accepted request is not evidence of the mode actually used by the platform.
        }, { _, _ -> stopOwnedScan() }, ::scanTiming)
    }
    private val scan get() = discovery.wait

    private fun scanTiming(fields: Map<String, Any?>) {
        if (fields["outcome"] == "found") connectionPhase = fields["phase"] as? String
        val timed = fields + ("atElapsedMs" to SystemClock.elapsedRealtime())
        beanTiming {
            Log.i("live-record", "bean scan: $timed")
            events.app(name, "bean_scan", "扫描阶段计时（请求模式，非实际模式）", fields = timed)
        }
    }

    private fun find(): BluetoothDevice? {
        val bluetooth = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context, intent: Intent) {
                if (intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.ERROR) != BluetoothAdapter.STATE_ON)
                    discovery.unavailable(Gone())  // the Bluetooth-off path already waits before retrying
            }
        }
        linkState = lastSeen?.let { say("away", "lastSeen" to it) } ?: say("scanning", "name" to name)
        ctx.registerReceiver(bluetooth, IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED))
        return try {
            val process = ActivityManager.RunningAppProcessInfo()
            ActivityManager.getMyMemoryState(process)
            discovery.find(process.importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND_SERVICE, ::available)
        } finally { ctx.unregisterReceiver(bluetooth) }
    }

    private fun connect(found: BluetoothDevice, candidate: Ownership? = null) {
        val a = candidate ?: try {
            val seen = Ownership.scan(ctx, name, found.address)
            Ownership(ctx, prefs, name, seen.address, seen.flags).also { it.openOffline() }
        } catch (_: Exception) { error("permission_denied") }
        if (!on || !a.valid()) { a.close(); throw Gone() }
        access = a
        if (generation != a.generation) {
            sync = BeanSync(name, File(pieces.parentFile, "bean/$name/${a.generation}.json"), pieces, io)
            generation = a.generation
        }
        val steps = StringBuilder()
        fun <T> step(code: String, what: String, block: () -> T): T {
            linkState = say(code)
            val t0 = android.os.SystemClock.elapsedRealtime()
            try { return block() }
            finally {
                val elapsed = SystemClock.elapsedRealtime() - t0
                steps.append(if (steps.isEmpty()) "" else "，").append("$what $elapsed ms")
                beanTiming {
                    events.app(name, "bean_connect_step", what, fields = mapOf("step" to what, "elapsedMs" to elapsed,
                        "phase" to connectionPhase))
                }
            }
        }
        notes.clear(); downStatus = 0
        var up = false
        try {
            val d = if (found.address == a.address) found else checkNotNull(adapter).getRemoteDevice(a.address)
            step("connecting", "连接") { op("connect", 30) { d.connectGatt(ctx, false, cb, BluetoothDevice.TRANSPORT_LE).also { gatt = it } != null } }
            val g = gatt ?: throw Gone()
            up = true
            linkEstablished = true
            scan.connected()
            step("mtu", "协商包长") { op("mtu") { g.requestMtu(512) } }
            if (mtu < 78) throw Exception("MTU $mtu: too small for the key exchange")
            step("services", "读取设备服务") { op("services") { g.discoverServices() } }
            val s = g.getService(Bean.SERVICE) ?: throw Exception("no bean service on ${d.address}")
            cmd = s.getCharacteristic(Bean.WRITE) ?: throw Exception("no write characteristic")
            val n = s.getCharacteristic(Bean.NOTIFY) ?: throw Exception("no notify characteristic")
            step("services", "订阅通知") { subscribe(g, n) }
            capture = File(ctx.getExternalFilesDir("bean-capture") ?: ctx.filesDir, "on").takeIf { it.exists() }
                ?.let { File(it.parentFile, "${System.currentTimeMillis()}-$name.jsonl").bufferedWriter() }
            captured = 0
            val since = prefs.getLong("beanSince:$name", 0)
            sync.session(since, "$steps（MTU $mtu）") {
                try { a.commit() } catch (_: Exception) { error("permission_denied") }
                if (candidate != null) false else {
                    a.select()
                    onName(name)
                    prefs.edit().putLong("beanSince:$name", since).apply()
                    inSession = true
                    true
                }
            }
        } finally {
            inSession = false
            capture?.close(); capture = null
            gatt?.let { it.disconnect(); it.close() }
            gatt = null
            if (candidate == null) a.close()
            access = null
            if (up) { lastSeen = System.currentTimeMillis(); events.disconnected(name, downStatus) }
        }
    }

    //
    // One GATT operation at a time (as BleLink): the session thread starts one and waits for its callback
    //
    @Volatile private var pending: CompletableFuture<ByteArray>? = null
    @Volatile private var cmd: BluetoothGattCharacteristic? = null

    private fun op(what: String, timeoutS: Long = 15, start: () -> Boolean): ByteArray {
        val f = CompletableFuture<ByteArray>()
        pending = f
        var tries = 0
        while (true) {
            if (!on || access?.valid() != true) throw Gone()
            if (start()) break
            if (++tries > 20) throw Exception("$what could not start")
            Thread.sleep(50)
        }
        try { return f.get(timeoutS, TimeUnit.SECONDS) }
        catch (e: ExecutionException) { throw e.cause!! }
        catch (e: TimeoutException) { throw Exception("$what: no answer in $timeoutS s") }
    }

    private fun done(status: Int, value: ByteArray = ByteArray(0)) {
        val f = pending ?: return
        if (status == BluetoothGatt.GATT_SUCCESS) f.complete(value) else f.completeExceptionally(Exception("GATT $status"))
    }

    /** To the bean's command characteristic only (never the OTA service), and only what BeanSync lets through. */
    @Suppress("DEPRECATION")
    private fun write(g: BluetoothGatt, v: ByteArray) {
        check(Bean.allowed(v, sync.deletable, sync.hotspot, stop = sync.stopping, pause = sync.pausing) && v.size <= mtu - 3) { "not sent: ${v.size} B" }
        val ch = cmd ?: throw Gone()
        op("write") {
            if (Build.VERSION.SDK_INT >= 33) g.writeCharacteristic(ch, v, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) == BluetoothGatt.GATT_SUCCESS
            else { ch.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT; ch.value = v; g.writeCharacteristic(ch) }
        }
    }

    @Suppress("DEPRECATION")
    private fun subscribe(g: BluetoothGatt, ch: BluetoothGattCharacteristic) {
        g.setCharacteristicNotification(ch, true)
        val d = ch.getDescriptor(Ble.CCCD) ?: throw Exception("no CCCD")
        op("subscribe") {
            if (Build.VERSION.SDK_INT >= 33) g.writeDescriptor(d, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) == BluetoothGatt.GATT_SUCCESS
            else { d.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE; g.writeDescriptor(d) }
        }
    }

    private val cb = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            if (g !== gatt) return
            Log.i("live-record", "bean state=$newState status=$status")
            if (newState == BluetoothProfile.STATE_CONNECTED) done(BluetoothGatt.GATT_SUCCESS)
            else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                downStatus = status
                pending?.completeExceptionally(Gone())
                notes.put(GONE)
            }
        }
        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
            if (g !== gatt) return
            Log.i("live-record", "bean mtu=$mtu status=$status")
            if (status == BluetoothGatt.GATT_SUCCESS) this@BeanLink.mtu = mtu
            done(BluetoothGatt.GATT_SUCCESS)
        }
        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) { if (g === gatt) done(status) }
        override fun onCharacteristicWrite(g: BluetoothGatt, c: BluetoothGattCharacteristic, status: Int) { if (g === gatt) done(status) }
        override fun onDescriptorWrite(g: BluetoothGatt, d: BluetoothGattDescriptor, status: Int) { if (g === gatt) done(status) }
        override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray) {
            if (g === gatt && access?.valid() == true && c.uuid == Bean.NOTIFY) notes.put(value)
        }
        @Deprecated("before Android 13")
        @Suppress("DEPRECATION")
        override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic) = onCharacteristicChanged(g, c, c.value.clone())
    }
}
