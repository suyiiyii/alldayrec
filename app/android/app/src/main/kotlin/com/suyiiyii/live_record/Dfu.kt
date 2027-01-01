package com.suyiiyii.live_record

import android.content.Context
import android.net.Uri
import no.nordicsemi.android.dfu.DfuBaseService
import no.nordicsemi.android.dfu.DfuDeviceSelector
import no.nordicsemi.android.dfu.DfuProgressListenerAdapter
import no.nordicsemi.android.dfu.DfuServiceInitiator
import no.nordicsemi.android.dfu.DfuServiceListenerHelper
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** Firmware updates over Bluetooth with Nordic's DFU library: the app asks the running firmware to reboot into the
 *  Adafruit bootloader (legacy DFU, as firmware/devkit/lr_dfu.py does) and sends the package for its model, which
 *  the recorder page downloaded from the server (firmware.dart, server/firmware.py). Only while not recording: the
 *  recorder takes one connection at a time. */
object Dfu {
    // A DIS software/firmware revision by itself is NOT a bootloader version.
    private val bootTag = Regex("""(?i)\b(?:bootloader|bl)[\s:=_-]*v?(\d+\.\d+\.\d+)\b""")
    fun bootVersion(revision: String?) = revision?.let { bootTag.find(it)?.groupValues?.get(1) }

    fun bootRefusal(version: String?, confirmed: Boolean): String? = when {
        version == "0.6.0" -> "dfuUsbRequired"
        (version == null || !Regex("""\d+\.\d+\.\d+""").matches(version)) && !confirmed -> "dfuBootUnknown"
        else -> null
    }

    /** Prevents cross-channel flashing between `mcumgr_smp` and `legacy_dfu` (docs/PROTOCOLS.md §10.5). */
    fun transportRefusal(packageTransport: String?, deviceTransport: String?): Map<String, Any?>? {
        val pkg = packageTransport ?: SmpDfu.TRANSPORT_LEGACY
        val dev = deviceTransport ?: SmpDfu.TRANSPORT_LEGACY
        val valid = setOf(SmpDfu.TRANSPORT_LEGACY, SmpDfu.TRANSPORT_MCUMGR)
        if (pkg !in valid || dev !in valid || pkg != dev) {
            return say("transportMismatch", "want" to pkg, "device" to dev)
        }
        return null
    }

    @Volatile var state: Map<String, Any?>? = null  // a code (say()) the recorder page words
    @Volatile var busy = false  // from start until done, aborted or failed: the app keeps the recorder link down
    @Volatile var activeDeviceName: String? = null
    @Volatile var log: DfuLog? = null  // the update under way, or the last one until its recorder is back

    /** The recorder's revision as a status read it (BleLink): the first one after an update ends goes into its log. */
    @Synchronized fun back(fw: String?) {
        val l = log?.takeIf { it.ended != null } ?: return
        log = null
        l.back(fw)
    }

    const val MIN_BATTERY_PCT = 20
    const val MIN_BATTERY_MV = 3650

    /** Refuses OTA on battery below 20% or 3.65 V (3650 mV) to prevent mid-flash brownout; external USB power
     *  ("charging" / "full" / "usb_idle") bypasses the floor (for "usb_idle", the app warns not to disturb the cable). */
    fun lowBatteryRefusal(battery: Int?, mv: Int?, charge: String?): Map<String, Any?>? {
        if (charge == "charging" || charge == "full" || charge == "usb_idle") return null
        val pctLow = battery != null && battery < MIN_BATTERY_PCT
        val mvLow = mv != null && mv > 0 && mv < MIN_BATTERY_MV
        if (!pctLow && !mvLow) return null
        val out = linkedMapOf<String, Any?>("code" to "lowBattery", "min" to MIN_BATTERY_PCT, "minMv" to MIN_BATTERY_MV)
        if (battery != null) out["battery"] = battery
        if (mv != null && mv > 0) out["mv"] = mv
        return out
    }

    /** Why the package may not go onto the bound recorder (a code with its values, the method channel's error), as Dfu.refusal in Dfu.swift: the model
     *  the recorder said it is must be the package's, its revision as last read ([running]) not the package's [version]
     *  (the same build sent again, a page that offered it from a stale revision), its battery above the OTA safety
     *  floor unless charging or explicitly overridden ([allowLowBattery]), and the bytes must be the ones the server listed ([expected]). Null: go on. */
    fun refusal(want: String?, model: String?, address: String?, linked: Boolean, sha256: String, expected: String?,
                version: String?, running: String?,
                battery: Int? = null, mv: Int? = null, charge: String? = null,
                allowLowBattery: Boolean = false,
                packageTransport: String? = SmpDfu.TRANSPORT_LEGACY,
                deviceTransport: String? = SmpDfu.TRANSPORT_LEGACY): Map<String, Any?>? {
        if (busy) return say("updating")
        if (linked) return say("linked")
        if (address == null || model == null) return say("noModel")
        if (want != model) return say("model", "want" to (want ?: "?"), "model" to model)
        transportRefusal(packageTransport, deviceTransport)?.let { return it }
        if (version != null && version == running) return say("same", "version" to version)
        if (!allowLowBattery) lowBatteryRefusal(battery, mv, charge)?.let { return it }
        if (sha256 != expected) return say("sha256")
        return null
    }

    fun start(ctx: Context, address: String, name: String, zip: File) {
        val prefs = RecordingAccount.prefs(ctx)
        val session = RecordingAccount.epoch(ctx)
        DfuServiceInitiator.createDfuNotificationChannel(ctx)
        DfuServiceListenerHelper.registerProgressListener(ctx, object : DfuProgressListenerAdapter() {
            var asked = false  // the recorder was told to reboot into its bootloader: the next start is there
            override fun onDeviceConnecting(a: String) { state = say("connecting") }
            override fun onEnablingDfuMode(a: String) { state = say("dfuRebooting"); asked = true }
            override fun onDfuProcessStarting(a: String) { state = say("dfuStarting"); if (asked) log?.reached("boot") }
            override fun onDfuProcessStarted(a: String) { log?.reached("send") }
            override fun onProgressChanged(a: String, percent: Int, speed: Float, avgSpeed: Float, part: Int, parts: Int) {
                state = say("dfuProgress", "pct" to percent, "kbps" to Math.round(avgSpeed * 10) / 10.0)
                log?.progress(percent, avgSpeed.toDouble())
            }
            override fun onDfuCompleted(a: String) {
                log?.done(); state = say("dfuDone"); busy = false
                // what the page shows until the link reads it
                log?.let { BoundDeviceStore.update(prefs, name) { d -> d.copy(fw = it.to) } }
                ended()
            }
            override fun onDfuAborted(a: String) { log?.fail(null, "升级已取消"); state = say("dfuAborted"); busy = false; ended() }
            override fun onError(a: String, error: Int, errorType: Int, message: String?) {
                log?.fail(error, message ?: "")
                state = say("dfuFailed", "detail" to message); busy = false
                android.util.Log.w("live-record", "dfu error $error type $errorType: $message")
                ended()
            }
            fun ended() { activeDeviceName = null; Ownership.finishDfu(); DfuServiceListenerHelper.unregisterProgressListener(ctx, this); if (RecordingAccount.epoch(ctx) == session) RecorderService.relink(ctx, name) }
        })
        state = say("dfuPreparing"); busy = true; activeDeviceName = name
        android.util.Log.i("live-record", "dfu ${zip.name} to $address")
        DfuServiceInitiator(address).setDeviceName(name).setKeepBond(true)
            .setForceDfu(false)
            .setForceScanningForNewAddressInLegacyDfu(true)  // the bootloader advertises as AdaDFU on another address
            // As lr_dfu.py: the Adafruit bootloader stalls mid-image on PRN 16 (XIAO) and on big packets.
            // The library asks for MTU 517 and sends MTU-3 bytes a packet (244 at the bootloader's 247): keep 20 B.
            .setPacketsReceiptNotificationsValue(8)
            .disableMtuRequest()
            .setZip(Uri.fromFile(zip))
            .start(ctx, DfuService::class.java)
    }
}

class DfuService : DfuBaseService() {
    override fun getNotificationTarget(): Class<MainActivity> = MainActivity::class.java

    // Nordic 2.5.0 scans with an empty filter or none; all addresses reach this callback.
    override fun getDeviceSelector() = DfuDeviceSelector { device, _, record, original, incremented ->
        matchesBootloader(device.address, original, incremented, record) { device.name }
    }
}

/** Keep Nordic's address matches. After a pairing reset the app address can rotate while
 *  Adafruit DFU keeps its factory address. Check the advertised service and name as on iOS. */
internal fun matchesBootloader(address: String, original: String, incremented: String, record: ByteArray,
                               cachedName: () -> String?): Boolean {
    if (address == original || address == incremented) return true
    val data = ByteBuffer.wrap(record).order(ByteOrder.LITTLE_ENDIAN)
    var dfu = false
    var named = false
    while (data.hasRemaining()) {
        val length = data.get().toInt() and 0xff
        if (length == 0) break
        if (length > data.remaining()) return false
        val end = data.position() + length
        when (data.get().toInt()) {
            0x02, 0x03 -> while (data.position() < end) {
                if (end - data.position() < 2) return false
                if (data.short.toInt() == 0x1530) dfu = true
            }
            0x06, 0x07 -> while (data.position() < end) {
                if (end - data.position() < 16) return false
                // Legacy DFU UUID, least significant half first on the air.
                val low = data.long
                val high = data.long
                if (low == 0x1523785feabcd123L && high == 0x000015301212efdeL) dfu = true
            }
            0x08, 0x09 -> { // Shortened or complete local name, possibly after the service list.
                if (String(record, data.position(), length - 1, Charsets.UTF_8).startsWith("LR-")) return false
                if (length > 1) named = true
            }
        }
        data.position(end)
    }
    return dfu && (named || cachedName()?.startsWith("LR-") != true)
}

/** What an update leaves in the device log (DeviceLog, kind "dfu"), as DfuLog in Dfu.swift: its start, the recorder
 *  found in its bootloader ("boot"), the transfer's start ("send") and every 25 % ("progress"), its end ("done", or
 *  "fail" with the stage it got to) and the recorder's first status after it ("back": the revision it runs); each with
 *  `step` and `ms` since the start (since the end for "back"). The server's upgrades() (db.py) joins them with the
 *  recorder's own DFU and BOOT records. */
class DfuLog(val device: String, from: String?, val to: String, bytes: Int, sha256: String, battery: Int?,
             private val out: (String, String, String?, Map<String, Any?>) -> Unit = { d, t, l, f -> DeviceLog.app(d, "dfu", t, l, f) },
             allowLowBattery: Boolean = false) {
    var t0 = System.currentTimeMillis(); @Volatile var ended: Long? = null  // the test moves them back; Dfu.back reads it on the BLE thread
    private var stage = "start"; private var pct = 0; private var failed = false

    init {
        val fields = linkedMapOf<String, Any?>("ms" to 0L, "from" to from, "to" to to, "bytes" to bytes, "sha" to sha256.take(8), "battery" to battery)
        if (allowLowBattery) fields["allow_low_battery"] = true
        note("start", "开始升级 ${from ?: "?"} → $to，${bytes / 1024} KB，sha ${sha256.take(8)}，电量 ${battery?.let { "$it%" } ?: "未知"}${if (allowLowBattery) "（强制忽略低电限制）" else ""}",
             fields)  // by definition, not the clock
    }

    /** "boot" (connected to the bootloader) or "send" (the image goes out). */
    fun reached(s: String) {
        stage = s
        note(s, "${if (s == "boot") "进入升级模式" else "开始传输"}，开始后 ${span(System.currentTimeMillis() - t0)}")
    }

    fun progress(p: Int, kbps: Double) {
        if (p < 100 && p / 25 > pct / 25) note("progress", "传输 $p%，平均 ${"%.1f".format(kbps)} KB/s", mapOf("pct" to p, "kbps" to Math.round(kbps * 10) / 10.0))
        pct = p
    }

    fun done() {
        ended = System.currentTimeMillis()
        note("done", "升级完成，用时 ${span(ended!! - t0)}")
    }

    /** `code`: the library's error code, null for the app's own reasons. */
    fun fail(code: Int?, error: String) {
        ended = System.currentTimeMillis(); failed = true
        val at = when (stage) { "start" -> "进入升级模式前"; "boot" -> "进入升级模式后、传输前"; else -> "传输到 $pct%" }
        note("fail", "升级失败（$at）：$error${code?.let { "（错误 $it）" } ?: ""}",
             mapOf("stage" to stage, "pct" to pct, "code" to code, "error" to error), "error")
    }

    fun back(fw: String?) {
        val ok = fw == to; val ms = System.currentTimeMillis() - (ended ?: t0)
        note("back", "${if (failed) "升级失败后" else "升级后"}连回，用时 ${span(ms)}，固件 ${fw ?: "?"}${if (ok) "（目标版本）" else "，不是目标版本"}",
             mapOf("ms" to ms, "fw" to fw, "ok" to ok), if (ok || failed) null else "warn")
    }

    private fun note(step: String, text: String, fields: Map<String, Any?> = emptyMap(), level: String? = null) =
        out(device, text, level, mapOf("step" to step, "ms" to System.currentTimeMillis() - t0) + fields)

    companion object {
        fun span(ms: Long) = if (ms < 60_000) "${ms / 1000} 秒" else "${ms / 60_000} 分 ${ms / 1000 % 60} 秒"
    }
}
