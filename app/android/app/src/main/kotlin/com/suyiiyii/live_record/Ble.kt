package com.suyiiyii.live_record

import android.os.SystemClock
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.SharedPreferences
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import java.util.concurrent.BlockingQueue
import java.util.concurrent.CompletableFuture
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** The BLE recorder (XIAO / ProMicro nRF52840, our firmware): one record stream (firmware src/lr_store.h) it writes to
 *  its card and sends to a phone that follows it, the same bytes at the same file and offset. */
object Ble {
    val STORE: UUID = UUID.fromString("7c3e0000-1a2b-4c5d-8e9f-6c6976657265")
    val AUTH: UUID = UUID.fromString("7c3e0006" + STORE.toString().substring(8))
    val SECURE: UUID = UUID.fromString("7c3e0007" + STORE.toString().substring(8))
    val TIME: UUID = UUID.fromString("7c3e0001-1a2b-4c5d-8e9f-6c6976657265")
    val CTRL: UUID = UUID.fromString("7c3e0002-1a2b-4c5d-8e9f-6c6976657265")
    val DATA: UUID = UUID.fromString("7c3e0003-1a2b-4c5d-8e9f-6c6976657265")
    val LIVE: UUID = UUID.fromString("7c3e0004-1a2b-4c5d-8e9f-6c6976657265")
    val FIND: UUID = UUID.fromString("7c3e0005-1a2b-4c5d-8e9f-6c6976657265")
    val BAS: UUID = UUID.fromString("0000180f-0000-1000-8000-00805f9b34fb")
    val BATTERY: UUID = UUID.fromString("00002a19-0000-1000-8000-00805f9b34fb")
    val DIS: UUID = UUID.fromString("0000180a-0000-1000-8000-00805f9b34fb")
    val MODEL: UUID = UUID.fromString("00002a24-0000-1000-8000-00805f9b34fb")
    val FW_REV: UUID = UUID.fromString("00002a26-0000-1000-8000-00805f9b34fb")
    val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
    const val TIME_EVERY_MS = 10 * 60_000L  // the phone's clock into the stream again: the board's drifts

    /** Determines OTA transport from discovered GATT services (docs/PROTOCOLS.md §10.5). */
    fun detectOtaTransport(hasSmpServiceAndChar: Boolean, hasLegacyDfuService: Boolean): String =
        if (hasSmpServiceAndChar) SmpDfu.TRANSPORT_MCUMGR
        else if (hasLegacyDfuService) SmpDfu.TRANSPORT_LEGACY
        else SmpDfu.TRANSPORT_LEGACY

    fun detectOtaTransport(g: BluetoothGatt): String {
        val hasSmp = g.getService(SmpDfu.SMP_SERVICE_UUID)?.getCharacteristic(SmpDfu.SMP_CHAR_UUID) != null
        val hasLegacy = g.getService(SmpDfu.LEGACY_DFU_SERVICE_UUID) != null
        return detectOtaTransport(hasSmp, hasLegacy)
    }

    /** Runtime permissions the BLE recorder needs: scanning and connecting (location before Android 12). */
    val permissions = if (Build.VERSION.SDK_INT >= 31) listOf(android.Manifest.permission.BLUETOOTH_SCAN, android.Manifest.permission.BLUETOOTH_CONNECT)
                      else listOf(android.Manifest.permission.ACCESS_FINE_LOCATION)

    /** What the Ogg muxer needs for 16 kHz mono Opus: OpusHead, codec delay, seek pre-roll. The muxer writes csd-0
     *  into the file as is, so `preSkip` (48 kHz samples, RFC 7845 §5.1) is what the decoder drops at the start. */
    fun opusFormat(preSkip: Int = 0): MediaFormat = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, 16000, 1).apply {
        fun le(n: Int, fill: ByteBuffer.() -> Unit) = ByteBuffer.allocate(n).order(ByteOrder.LITTLE_ENDIAN).apply { fill(); flip() }
        setByteBuffer("csd-0", le(19) { put("OpusHead".toByteArray()); put(1); put(1); putShort(preSkip.toShort()); putInt(16000); putShort(0); put(0) })
        setByteBuffer("csd-1", le(8) { putLong(preSkip * 1_000_000_000L / 48000) })
        setByteBuffer("csd-2", le(8) { putLong(80_000_000) })
    }

    /** A unit's full name (LR-P1-XXXX: board and address); the advertisement alone carries only LR-P1. */
    fun fullName(n: String?) = n != null && Regex("LR-[A-Z0-9]+(?:-[A-Z0-9]+)*-[0-9A-F]{4}").matches(n)

    /** A unit's full name without its scan response: the board name in the advertisement (LR-P1) and the last two
     *  bytes of its address, as the firmware makes it (transport.c lr_set_name). A phone gets few scan responses from
     *  a recorder busy with another phone (slow non-connectable advertising, 10-04), so the list must not need them. */
    fun fullName(names: List<String?>, address: String): String? {
        val suffix = address.takeLast(5).replace(":", "").uppercase()
        val candidates = names.filterNotNull().sortedByDescending { it.length }
        if (!Regex("[0-9A-F]{4}").matches(suffix)) return candidates.firstOrNull(::fullName)
        // The model itself may end in four hex digits (e.g. LR-N6-2022).
        return candidates.firstOrNull { fullName(it) && it.endsWith("-$suffix") }
            ?: candidates.firstOrNull { Regex("LR-[A-Z0-9]+(?:-[A-Z0-9]+)*").matches(it) }?.let { "$it-$suffix" }
    }

    fun rawStatus(time: ByteArray, adv: ByteArray?) = buildMap<String, String> {
        fun add(key: String, bytes: ByteArray, known: Int, limit: Int) {
            if (bytes.size !in 1..limit) return
            val encoder = java.util.Base64.getEncoder()
            put("raw_" + key + "_b64", encoder.encodeToString(bytes))
            if (bytes.size > known) put(key + "_extra_b64", encoder.encodeToString(bytes.copyOfRange(known, bytes.size)))
        }
        add("time", time, 59, 512)
        if (adv != null) add("adv", adv, 3, 64)
    }

    fun formatFrame(kb: Long, force: Boolean): ByteArray =
        ByteBuffer.allocate(5).order(ByteOrder.LITTLE_ENDIAN).put(9).putInt(kb.toInt()).array() +
            (if (force) byteArrayOf(1) else byteArrayOf())

    fun allowedCommand(op: Int, size: Int) = op in 0x30..0x7f && size in 0..240

    // Android's deviceName combines AD 0x08 (shortened) and 0x09 (complete).
    // Neither a cached name nor a matching address suffix proves the model is complete.
    fun completeName(bytes: ByteArray?): String? {
        if (bytes == null) return null
        var pos = 0
        while (pos < bytes.size) {
            val len = bytes[pos].toInt() and 255
            if (len == 0 || pos + len >= bytes.size) break
            if (bytes[pos + 1].toInt() == 9) {
                return String(bytes, pos + 2, len - 1, Charsets.US_ASCII).takeIf { fullName(it) }
            }
            pos += len + 1
        }
        return null
    }

    fun fullName(r: ScanResult) = fullName(listOf(r.scanRecord?.deviceName, r.device.name), r.device.address)

    /** The name pieces carry and the server sees: safe in a file name (the web gateway cleans it the same way). */
    fun tag(n: String) = n.replace(Regex("[^A-Za-z0-9._-]"), "_")

    /** The recorder's state in its scan response (firmware transport.c lr_status, company 0xFFFF); -1: an older
     *  firmware without it. */
    const val BOUND = 1
    const val CONNECTED = 2
    const val PAUSED = 4
    const val AUTHS = 0x20
    const val CLAIMED = 0x40
    const val FIND_UNBOUND_DEFAULT_S = 5
    const val FIND_UNBOUND_MAX_S = 10

    /** Unpaired FIND (7c3e0005) is allowed only for nearby LR recorders advertising neither BOUND (0x01)
     *  nor CLAIMED (0x40). Third-party D3200 beans, unknown state (-1), or bound/claimed units are rejected. */
    fun canUnpairedFind(name: String?, state: Int): Boolean =
        !name.isNullOrBlank() && !Bean.isBean(name) && name.startsWith("LR-") && state >= 0 && (state and (BOUND or CLAIMED)) == 0

    /** Clamp duration for unencrypted FIND (7c3e0005): 0 stops, 1..10 s rings (firmware unencrypted cap). */
    fun clampUnpairedFindSeconds(seconds: Int): Int = seconds.coerceIn(0, FIND_UNBOUND_MAX_S)

    /** Only drop an existing Android bond when explicitly re-adding the exact legacy recorder
     *  whose previous pairing was marked kicked (never another device B). */
    internal fun shouldRemoveKickedBond(
        adding: Boolean,
        prefs: SharedPreferences,
        targetName: String,
        bonded: Boolean,
    ): Boolean = adding && bonded && (
        BoundDeviceStore.find(prefs, targetName)?.kicked == true ||
            (prefs.getBoolean("bleKicked", false) && prefs.getString("bleName", null) == targetName)
    )

    /** Confirm board pairing clear only when the post-FORGET advertisement explicitly reports BOUND=0. */
    internal fun isBoardClearConfirmed(state: Int, elapsedMs: Long): Boolean =
        state >= 0 && (state and BOUND) == 0 && elapsedMs in 0..30_000L

    /** Coordinates per-address unpaired FIND short-links with bind/reconnect so they never collide on the same radio
     *  while leaving other devices completely independent. */
    internal val addressGate = BleAddressGate()

    /** Hands off connect() to a poster (main thread) while holding an address gate:
     *  post failure or timeout atomically cancels an unstarted task and returns false for backoff retry;
     *  if the task already started running before timeout, waits until it finishes before releasing the gate. */
    internal fun runCancellableHandoff(
        timeoutMs: Long = 5_000L,
        post: (Runnable) -> Boolean,
        run: () -> Unit,
        onCancel: () -> Unit,
    ): Boolean {
        val claimed = java.util.concurrent.atomic.AtomicBoolean(false)
        val done = CompletableFuture<Unit>()
        val enqueued = post(Runnable {
            if (!claimed.compareAndSet(false, true)) return@Runnable
            try {
                run()
            } finally {
                done.complete(Unit)
            }
        })
        if (!enqueued) {
            if (claimed.compareAndSet(false, true)) onCancel()
            return false
        }
        return try {
            done.get(timeoutMs, TimeUnit.MILLISECONDS)
            true
        } catch (_: Exception) {
            if (claimed.compareAndSet(false, true)) {
                onCancel()
                false
            } else {
                var interrupted = false
                while (true) {
                    try {
                        done.get()
                        break
                    } catch (_: InterruptedException) {
                        interrupted = true
                    } catch (_: Exception) {
                        break
                    }
                }
                if (interrupted) Thread.currentThread().interrupt()
                true
            }
        }
    }
    fun state(r: ScanResult) = r.scanRecord?.getManufacturerSpecificData(0xFFFF)?.firstOrNull()?.toInt()?.and(0xff) ?: -1
    /** The two bytes after it: the battery, mV / 20, and the card, the store's errno; -1: an older
     *  firmware, or no scan response in this result. */
    fun extra(r: ScanResult, i: Int) = r.scanRecord?.getManufacturerSpecificData(0xFFFF)?.getOrNull(i)?.toInt()?.and(0xff) ?: -1

    /** What the recorder runs on, from its status read (firmware lr_power.h, byte 47): "battery", "charging" (a board
     *  that cannot read its charger says so whenever it is on USB), "full", "usb_idle" (on USB, charger idle / not
     *  charging); null: an older firmware or unknown state. */
    fun charge(status: ByteArray): String? =
        status.getOrNull(47)?.toInt()?.and(0xff)?.let { listOf("battery", "charging", "full", "usb_idle").getOrNull(it) }
    const val CHARGE_EVERY_MS = 5_000L  // that byte read this often while no READ runs: a plug or unplug shows within seconds

    /** The card as the board sees it (byte 48 bits 1-3, firmware lr_store.h): "ok" (it records to it, or it is full or
     *  busy), "none" (no card answers), "failing", "blank" (no file system: formatCard takes it), "formatting",
     *  "foreign" (GPT, or a FAT/exFAT volume it cannot mount: never formatted); null: an older firmware. */
    fun card(status: ByteArray): String? =
        if (status.size > 52) listOf("ok", "none", "failing", "blank", "formatting", "foreign").getOrNull((status[48].toInt() shr 1 and 7) - 1) else null

    /** The card's state in a status read (bytes 6-7): 0 storing, else -errno (-16: busy / legacy firmware card lent). */
    fun store(status: ByteArray): Int = ByteBuffer.wrap(status).order(ByteOrder.LITTLE_ENDIAN).getShort(6).toInt()

    /** The board takes ACK (status byte 48 bit 0; firmware phone mode: it keeps what the phone acked off its card).
     *  Older firmware has no such byte, and would take an ACK as a command that ends its READ: none is sent to it. */
    fun acks(status: ByteArray): Boolean = (status.getOrNull(48)?.toInt() ?: 0) and 1 != 0

    /** The board's PDM gain in force (status byte 53, int8 in 0.5 dB steps, 0 = 0x28: firmware lr_store.h), dB: sent as
     *  hw mic_gain_db; null: an older firmware (53 bytes). */
    fun micGainDb(status: ByteArray): Double? = status.getOrNull(53)?.let { it / 2.0 }

    /** Filtered battery voltage from TIME bytes 55-56 (uint16 LE, mV); null on older 55-byte firmware or when 0. */
    fun batteryMv(status: ByteArray): Int? {
        if (status.size < 57) return null
        val v = ByteBuffer.wrap(status).order(ByteOrder.LITTLE_ENDIAN).getShort(55).toInt() and 0xffff
        return v.takeIf { it > 0 }
    }

    /** Unfiltered battery voltage from TIME bytes 57-58 (uint16 LE, mV); null on older <59-byte firmware or when 0. */
    fun rawBatteryMv(status: ByteArray): Int? {
        if (status.size < 59) return null
        val v = ByteBuffer.wrap(status).order(ByteOrder.LITTLE_ENDIAN).getShort(57).toInt() and 0xffff
        return v.takeIf { it > 0 }
    }

    /** CTRL 0x08 ACK: the mirror has [f] up to [have], all of it (of other files it says nothing). */
    fun ack(f: Long, have: Long): ByteArray =
        ByteBuffer.allocate(9).order(ByteOrder.LITTLE_ENDIAN).put(8).putInt(f.toInt()).putInt(have.toInt()).array()
    const val ACK_EVERY_MS = 5_000L  // the board writes its RAM to the card after 8 s without one

    /** The phone's own bond goes too (hidden API, as BLE libraries call it): a bond the recorder has forgotten would
     *  only fail to encrypt when this phone binds it again. */
    fun removeBond(d: BluetoothDevice): Boolean = try {
        d.javaClass.getMethod("removeBond").invoke(d) as Boolean
    } catch (e: Exception) { Log.w("live-record", "ble removeBond: $e"); false }

    data class FindLogEntry(
        val device: String, val text: String, val level: String?,
        val path: String, val target: String, val seconds: Int, val ms: Long, val error: String?,
    )

    /** Aligned find/identify log entry for `DeviceLog.app(device, "find", ...)` (mirrors Ble.swift `findLogEntry`). */
    fun findLogEntry(path: String, target: String?, seconds: Int, ms: Long, error: String?, fallbackDevice: String): FindLogEntry {
        val sec = seconds.coerceIn(0, 60)
        val elapsed = maxOf(0L, ms)
        val validName = target?.trim()?.takeIf { it.isNotEmpty() }
        val device = validName?.let(::tag) ?: fallbackDevice
        val shownTarget = validName ?: fallbackDevice
        val pathLabel = if (path == "bound") "已连链路" else "附近直连"
        val action = if (sec > 0) "找录音豆（响 $sec 秒）" else "停止找录音豆"
        val text = if (error != null) "${action}失败：$shownTarget（$pathLabel，$error，$elapsed ms）"
                   else "$action：$shownTarget（$pathLabel，$elapsed ms）"
        val level = if (error != null && error != "cancelled") "warn" else null
        return FindLogEntry(device, text, level, path, shownTarget, sec, elapsed, error)
    }

    fun logFind(path: String, target: String?, seconds: Int, ms: Long, error: String?, events: DeviceLog.Channel) {
        val e = findLogEntry(path, target, seconds, ms, error, DeviceLog.mine())
        val fields = LinkedHashMap<String, Any?>(6).apply {
            put("path", e.path)
            put("target", e.target)
            put("seconds", e.seconds)
            put("ms", e.ms)
            put("ok", e.error == null)
            if (e.error != null) put("error", e.error)
        }
        events.app(e.device, "find", e.text, e.level, fields)
    }
}

/** Per-address exclusive gate shared by unpaired FIND, bind, and BleLink reconnect flows.
 *  FIND is rejected whenever the same address already has an active/pending FIND, bind, or reconnect;
 *  bind/reconnect waits until an in-flight FIND finishes disconnect()+close() and releases the slot,
 *  and fails/retries via onTimeout instead of proceeding concurrently on timeout. Different addresses never block. */
internal class BleAddressGate {
    private enum class Owner { FIND, LINK }
    private val lock = java.util.concurrent.locks.ReentrantLock()
    private val changed = lock.newCondition()
    private val active = HashMap<String, Owner>()
    private val pendingLinks = HashMap<String, Int>()
    private fun key(address: String) = address.trim().uppercase()

    fun <T> runFind(address: String, rejected: () -> T, block: () -> T): T {
        val k = key(address)
        var acquired = false
        lock.lock()
        try {
            if (!active.containsKey(k) && (pendingLinks[k] ?: 0) == 0) {
                active[k] = Owner.FIND
                acquired = true
            }
        } finally {
            lock.unlock()
        }
        if (!acquired) return rejected()
        return try {
            block()
        } finally {
            lock.lock()
            try {
                if (active[k] == Owner.FIND) active.remove(k)
                changed.signalAll()
            } finally {
                lock.unlock()
            }
        }
    }

    fun <T> withExclusive(
        address: String,
        waitMs: Long = 10_000L,
        onTimeout: () -> T,
        block: () -> T,
    ): T {
        val k = key(address)
        var remainingNs = TimeUnit.MILLISECONDS.toNanos(waitMs.coerceAtLeast(0L))
        var acquired = false
        lock.lock()
        try {
            pendingLinks[k] = (pendingLinks[k] ?: 0) + 1
            try {
                while (active.containsKey(k)) {
                    if (remainingNs <= 0L) break
                    remainingNs = changed.awaitNanos(remainingNs)
                }
                if (!active.containsKey(k)) {
                    active[k] = Owner.LINK
                    acquired = true
                }
            } finally {
                if (!acquired) {
                    val left = (pendingLinks[k] ?: 1) - 1
                    if (left <= 0) pendingLinks.remove(k) else pendingLinks[k] = left
                    changed.signalAll()
                }
            }
        } finally {
            lock.unlock()
        }
        if (!acquired) return onTimeout()
        return try {
            block()
        } finally {
            lock.lock()
            try {
                if (active[k] == Owner.LINK) active.remove(k)
                val left = (pendingLinks[k] ?: 1) - 1
                if (left <= 0) pendingLinks.remove(k) else pendingLinks[k] = left
                changed.signalAll()
            } finally {
                lock.unlock()
            }
        }
    }

    fun <T> withBind(address: String, waitMs: Long = 10_000L, block: () -> T): T =
        withExclusive(
            address,
            waitMs,
            onTimeout = { throw java.util.concurrent.TimeoutException("bleAddressBusy") },
            block = block,
        )
}

/** Atomic single-shot lifecycle gate for an unpaired FIND short-link:
 *  GATT callbacks only report terminal outcomes (never close the handle directly); the initiating waiter
 *  thread solely owns disconnect()+close() and runs it synchronously at most once before releasing the address gate. */
internal class UnpairedFindSession<T : Any>(private val closeHandle: (T) -> Unit) {
    private val lock = Any()
    private val done = CompletableFuture<String?>()
    private var handle: T? = null
    private var closed = false
    private var closeInvoked = false
    private var writeAttempted = false

    fun isClosed(): Boolean = synchronized(lock) { closed }

    /** Registers the handle from an early callback before connectGatt returns, or verifies it matches. */
    fun matches(candidate: T): Boolean = synchronized(lock) {
        if (closed || closeInvoked) return false
        if (handle == null) handle = candidate
        handle === candidate
    }

    /** Attaches the handle returned by connectGatt on the waiting thread without ever re-opening a closed handle. */
    fun attach(opened: T) {
        synchronized(lock) {
            if (!closeInvoked && handle == null) handle = opened
        }
    }

    fun tryWrite(validate: () -> String?, write: () -> Boolean): Boolean = synchronized(lock) {
        if (closed || done.isDone || writeAttempted) return false
        val err = validate()
        if (err != null) {
            done.complete(err)
            closed = true
            return false
        }
        writeAttempted = true
        val ok = try { write() } catch (_: Exception) { false }
        if (!ok) {
            done.complete("findWriteFailed")
            closed = true
        }
        ok
    }

    fun onWriteResult(success: Boolean) {
        synchronized(lock) {
            if (closed || done.isDone) return
            done.complete(if (success) null else "findWriteFailed")
            closed = true
        }
    }

    fun fail(code: String) {
        synchronized(lock) {
            if (closed || done.isDone) return
            done.complete(code)
            closed = true
        }
    }

    fun awaitAndClose(timeoutMs: Long): String? {
        val out = try {
            done.get(timeoutMs, TimeUnit.MILLISECONDS)
        } catch (_: Exception) {
            synchronized(lock) {
                if (done.isDone) done.getNow("findTimeout")
                else {
                    done.complete("findTimeout")
                    "findTimeout"
                }
            }
        }
        closeOnce()
        return out
    }

    fun closeOnce() {
        val target = synchronized(lock) {
            closed = true
            if (!done.isDone) done.complete("findConnectFailed")
            if (closeInvoked) return
            closeInvoked = true
            val h = handle
            handle = null
            h
        }
        if (target != null) {
            try { closeHandle(target) } catch (_: Exception) {}
        }
    }
}

/** Tracks nearby scan entries with an independent `stateAt` timestamp so scan frames lacking
 *  the manufacturer status byte never renew a stale unbound state. */
internal class NearbyScanCache(private val now: () -> Long = System::currentTimeMillis) {
    data class Entry(
        val name: String,
        val fullNameConfirmed: Boolean,
        val rssi: Int,
        val state: Int,
        val stateAt: Long,
        val mv: Int,
        val card: Int,
        val busy: Boolean,
        val at: Long,
        val flags: Int = -1,
    )

    private val entries = java.util.concurrent.ConcurrentHashMap<String, Entry>()

    fun recordBean(address: String, name: String, rssi: Int, busy: Boolean, flags: Int) {
        val t = now()
        entries[address] = Entry(name, true, rssi, 0, t, -1, -1, busy, t, flags)
    }

    fun recordLr(
        address: String,
        confirmedName: String?,
        fallbackName: String?,
        rssi: Int,
        rawState: Int,
        rawMv: Int,
        rawCard: Int,
        busy: Boolean,
    ): String? {
        val old = entries[address]
        val confirmed = confirmedName ?: old?.takeIf { it.fullNameConfirmed }?.name
        val name = confirmed ?: fallbackName ?: return null
        val t = now()
        val hasState = rawState >= 0
        val st = if (hasState) rawState else old?.state ?: -1
        val stAt = if (hasState) t else old?.stateAt ?: 0L
        val mv = if (rawMv >= 0) rawMv else old?.mv ?: -1
        val card = if (rawCard >= 0) rawCard else old?.card ?: -1
        entries[address] = Entry(name, confirmed != null, rssi, st, stAt, mv, card, busy, t)
        return name
    }

    fun list(maxAgeMs: Long = 5000L): List<Map<String, Any>> {
        val t = now()
        return entries.entries.filter { t - it.value.at < maxAgeMs }.sortedByDescending { it.value.rssi }
            .map { (address, s) ->
                mapOf(
                    "name" to s.name,
                    "fullNameConfirmed" to s.fullNameConfirmed,
                    "address" to address,
                    "rssi" to s.rssi,
                    "state" to s.state,
                    "mv" to s.mv,
                    "card" to s.card,
                    "busy" to s.busy,
                    "flags" to s.flags,
                )
            }
    }

    /** Re-validates latest name, non-negative status byte, and `stateAt` freshness before connecting or writing FIND.
     *  Returns Pair(resolvedTargetName, errorCodeOrNull). */
    fun checkUnpairedFind(address: String, requestedName: String?, maxAgeMs: Long = 10_000L): Pair<String?, String?> {
        val t = now()
        val entry = entries[address]
        if (entry == null || t - entry.at >= maxAgeMs) return requestedName to "findNotFound"
        val target = entry.name.takeIf { it.isNotBlank() } ?: requestedName
        if (!requestedName.isNullOrBlank() && entry.name != requestedName) return target to "permission_denied"
        if (entry.state >= 0 && (entry.state and (Ble.BOUND or Ble.CLAIMED)) != 0) return target to "permission_denied"
        if (!Ble.canUnpairedFind(target, entry.state)) return target to "permission_denied"
        if (entry.stateAt <= 0L || t - entry.stateAt >= maxAgeMs) return target to "permission_denied"
        if (entry.busy || (entry.state and Ble.CONNECTED) != 0) return target to "findConnectFailed"
        return target to null
    }
}

/** The add-recorder page's list: the recorders around and the state each advertises; D3200 recorder beans too
 *  (BeanLink.kt), with the flags byte they advertise (a bean has no binding of ours to say: state 0). */
@SuppressLint("MissingPermission")
class Nearby(private val ctx: Context) {
    private val events = DeviceLog.channel()
    private val cache = NearbyScanCache()
    private val devices = java.util.concurrent.ConcurrentHashMap<String, BluetoothDevice>()
    private val adapter = ctx.getSystemService(BluetoothManager::class.java).adapter
    private val scanner = adapter.bluetoothLeScanner
    private val cb = object : ScanCallback() {
        override fun onScanResult(type: Int, r: ScanResult) {
            beanAdv(r)?.let { (n, flags) ->
                cache.recordBean(r.device.address, n, r.rssi, !r.isConnectable, flags)
                return
            }
            val confirmed = Ble.completeName(r.scanRecord?.bytes)
            val fallback = Ble.fullName(r)
            val st = Ble.state(r)
            val mv = Ble.extra(r, 1).takeIf { it >= 0 }?.times(20) ?: -1
            val card = Ble.extra(r, 2)
            if (cache.recordLr(r.device.address, confirmed, fallback, r.rssi, st, mv, card, !r.isConnectable) != null) {
                devices[r.device.address] = r.device
            }
        }
    }

    fun start() = scanner?.startScan(listOf(ScanFilter.Builder().setServiceUuid(ParcelUuid(Ble.STORE)).build(),
            ScanFilter.Builder().setServiceUuid(ParcelUuid(Bean.SERVICE)).build()),
        ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(), cb)

    fun stop() = scanner?.stopScan(cb)

    internal fun unique(name: String, addr: String, clear: Boolean = false) =
        RecorderScan.unique(list(), name, addr, clear)

    /** Brief unencrypted GATT write to LR_FIND (7c3e0005) on an unbound nearby LR recorder, then close cleanly.
     *  Serialized per address against bind/reconnect, re-validates fresh state before writing, never pairs or calls server. */
    @Suppress("DEPRECATION")
    fun identify(address: String, seconds: Int, name: String?): String? {
        val t0 = SystemClock.elapsedRealtime()
        val secInt = Ble.clampUnpairedFindSeconds(seconds)
        if (!adapter.isEnabled) {
            Ble.logFind("nearby", name, secInt, 0L, "bluetoothOff", events)
            return "bluetoothOff"
        }
        val (initialTarget, initialErr) = cache.checkUnpairedFind(address, name)
        if (initialErr != null) {
            Ble.logFind("nearby", initialTarget, secInt, SystemClock.elapsedRealtime() - t0, initialErr, events)
            return initialErr
        }
        return Ble.addressGate.runFind(address, rejected = {
            Ble.logFind("nearby", initialTarget, secInt, SystemClock.elapsedRealtime() - t0, "findConnectFailed", events)
            "findConnectFailed"
        }) {
            val (target, preErr) = cache.checkUnpairedFind(address, name)
            if (preErr != null) {
                Ble.logFind("nearby", target, secInt, SystemClock.elapsedRealtime() - t0, preErr, events)
                return@runFind preErr
            }
            val dev = devices[address] ?: try { adapter.getRemoteDevice(address) } catch (_: Exception) { null }
            if (dev == null) {
                Ble.logFind("nearby", target, secInt, SystemClock.elapsedRealtime() - t0, "findNotFound", events)
                return@runFind "findNotFound"
            }
            val sec = secInt.toByte()
            val session = UnpairedFindSession<BluetoothGatt> { g ->
                try { g.disconnect() } catch (_: Exception) {}
                try { g.close() } catch (_: Exception) {}
            }
            var outErr: String? = "findConnectFailed"
            try {
                val opened = dev.connectGatt(ctx, false, object : BluetoothGattCallback() {
                    override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
                        if (!session.matches(g)) return
                        if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
                            if (!g.discoverServices()) session.fail("findConnectFailed")
                        } else if (newState == BluetoothProfile.STATE_DISCONNECTED || status != BluetoothGatt.GATT_SUCCESS) {
                            session.fail("findConnectFailed")
                        }
                    }
                    override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
                        if (!session.matches(g)) return
                        if (status != BluetoothGatt.GATT_SUCCESS) { session.fail("findConnectFailed"); return }
                        val ch = g.getService(Ble.STORE)?.getCharacteristic(Ble.FIND)
                        if (ch == null) { session.fail("findUnsupported"); return }
                        val payload = byteArrayOf(sec)
                        session.tryWrite(
                            validate = { cache.checkUnpairedFind(address, name).second },
                            write = {
                                if (Build.VERSION.SDK_INT >= 33) {
                                    g.writeCharacteristic(ch, payload, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) == BluetoothGatt.GATT_SUCCESS
                                } else {
                                    ch.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                                    ch.value = payload
                                    g.writeCharacteristic(ch)
                                }
                            },
                        )
                    }
                    override fun onCharacteristicWrite(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) {
                        if (!session.matches(g)) return
                        session.onWriteResult(status == BluetoothGatt.GATT_SUCCESS)
                    }
                }, BluetoothDevice.TRANSPORT_LE)
                if (opened == null) {
                    session.fail("findConnectFailed")
                    outErr = session.awaitAndClose(0)
                } else {
                    session.attach(opened)
                    outErr = session.awaitAndClose(8_000L)
                }
                outErr
            } finally {
                session.closeOnce()
                Ble.logFind("nearby", target ?: dev.name, secInt, SystemClock.elapsedRealtime() - t0, outErr, events)
            }
        }
    }

    fun list() = cache.list()
}

/** One physical link. Every reconnect repeats scan and authorization. */
@SuppressLint("MissingPermission")
class BleLink(private val ctx: Context, private val prefs: SharedPreferences, private val chunks: File, private val undated: File,
              private val sliceS: () -> Int, private val onPiece: (Int) -> Unit,
              private val onName: (String) -> Unit, private val report: (String, Map<String, Any?>) -> Unit,
              val targetName: String? = null) {
    private val events = DeviceLog.channel()
    private val uploads = RecorderService.uploader
    private fun boundName(): String? = targetName ?: prefs.getString("bleName", null)
    private fun boundEntry(): BoundDeviceStore.BoundDevice? = boundName()?.let { BoundDeviceStore.find(prefs, it) }
    private fun boundAddress(): String? = boundEntry()?.address ?: prefs.getString("bleAddress", null)
    private fun isKicked(): Boolean = boundEntry()?.kicked ?: prefs.getBoolean("bleKicked", false)
    companion object {
        // what Android reports when the link cannot be encrypted with the keys it has
        val AUTH_FAILED = setOf("GATT 5", "GATT 15", "GATT 137")
    }

    @Volatile var state: Map<String, Any?> = say("scanning")  // what the link does, as a code (say()) the app words
    @Volatile var hw: Map<String, Any?> = emptyMap()
    @Volatile private var on = true
    private val adapter = ctx.getSystemService(BluetoothManager::class.java).adapter
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var advertisement: ByteArray? = null
    @Volatile private var mtuBytes = 23
    @Volatile private var gatt: BluetoothGatt? = null
    @Volatile private var sessionId = ""

    /** Turning Bluetooth off tears the link down without a callback (10-03: the link stayed "connected" with no data). */
    private val adapterState = object : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) {
            when (i.getIntExtra(BluetoothAdapter.EXTRA_STATE, 0)) {
                BluetoothAdapter.STATE_TURNING_OFF -> {
                    Log.i("live-record", "ble adapter off")
                    // the link goes without a disconnect callback (gatt is gone first): said here
                    events.app(DeviceLog.mine(), "bluetooth", "手机蓝牙关了" + if (gatt != null) "，连接随之断开" else "", "warn", mapOf("on" to false))
                    main.removeCallbacksAndMessages(null)
                    gatt?.let { abort(it) }
                    gatt?.close(); gatt = null
                    permit?.close()
                    state = say("bluetoothOff")
                }
                BluetoothAdapter.STATE_ON -> {
                    events.app(DeviceLog.mine(), "bluetooth", "手机蓝牙开了", fields = mapOf("on" to true))
                    if (on && gatt == null) { Log.i("live-record", "ble adapter on"); main.removeCallbacksAndMessages(null); scan() }
                }
            }
        }
    }

    @Volatile private var permit: Ownership? = null
    @Volatile private var trial: CompletableFuture<Boolean>? = null
    @Volatile var clearing = false
        private set
    private val auth = LinkedBlockingQueue<ByteArray>()
    @Volatile private var tenantReply = 0
    @Volatile private var otherOwner = false  // the recorder said so, this link
    private var disconnected = CompletableFuture<Boolean>()
    private var timeout = 0L
    fun prepareDfu() = authorized() && permit?.prepareDfu() == true
    val managedClear get() = permit?.managed == true
    fun authorized() = permit?.active() == true && gatt != null && !clearing

    internal fun trial(d: BluetoothDevice, access: Ownership) {
        val ready = CompletableFuture<Boolean>()
        trial = ready
        permit = access
        try {
            connect(d, false)
            check(ready.get(access.trialTimeoutMs, TimeUnit.MILLISECONDS))
        } catch (e: java.util.concurrent.ExecutionException) {
            throw e.cause ?: e
        } finally {
            on = false
            gatt?.let { it.disconnect(); it.close() }
            gatt = null
        }
    }

    // On earlier Android releases the peripheral enforces LESC through the encrypted
    // write permission on AUTH_SECURE. Inspect the live LE link where the OS exposes it.
    private fun encrypted(d: BluetoothDevice): Boolean = runCatching {
        if (Build.VERSION.SDK_INT >= 37 &&
            d.getBondStatus(BluetoothDevice.TRANSPORT_LE)?.pairingAlgorithm != BluetoothDevice.PAIRING_ALGORITHM_SC)
            return false
        if (Build.VERSION.SDK_INT >= 36 && Build.VERSION.SDK_INT_FULL >= Build.VERSION_CODES_FULL.BAKLAVA_1) {
            val link = d.getEncryptionStatus(BluetoothDevice.TRANSPORT_LE) ?: return false
            return link.algorithm == BluetoothDevice.ENCRYPTION_ALGORITHM_AES && link.keySize == 16
        }
        d.bondState == BluetoothDevice.BOND_BONDED
    }.getOrDefault(false)

    private fun proveTenant(g: BluetoothGatt, access: Ownership) {
        try {
            val outcome = access.proveV2({ type, frame, ms ->
                check(gatt === g && auth.isEmpty())
                timeout = ms
                // The indication can race the final write response but cannot precede that write.
                if (TenantCertAuth.lastPiece(frame)) tenantReply = type + 1
                // Only the 05 write can ask Android for encryption. Always wait for its response.
                write(g, Ble.STORE, if (type == 5) Ble.SECURE else Ble.AUTH, frame, SystemClock.elapsedRealtime() + ms)
            }, { ms ->
                val frame = auth.poll(ms, TimeUnit.MILLISECONDS) ?: throw Gone()
                check(gatt === g && on)
                if (frame.getOrNull(1)?.toInt() == 6) check(auth.isEmpty() && encrypted(g.device))
                frame
            })
            if (outcome == 3) events.app(Ble.tag(access.name), "recorder_transferred",
                "设备已转到当前账号，设备上的旧录音已擦除，重新同步", "warn")
        } catch (e: Exception) {
            throw if (otherOwner) TenantCertAuth.OtherOwner() else e
        } finally {
            tenantReply = 0
            timeout = 0
            auth.clear()
        }
    }

    fun start() {
        Ownership.migrate(prefs)
        ctx.registerReceiver(adapterState, IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED))
        scan()
    }

    fun stop() {
        on = false
        listen(false)
        ctx.unregisterReceiver(adapterState)
        main.removeCallbacksAndMessages(null)
        try { adapter.bluetoothLeScanner?.stopScan(scanCb) } catch (_: Exception) {}
        gatt?.let { abort(it); it.disconnect(); it.close() }
        gatt = null
        permit?.close()
    }

    private fun scan() {
        val scanner = adapter.bluetoothLeScanner ?: return retry(say("bluetoothNotOn")) { scan() }
        val bound = boundEntry()?.name ?: run { state = say("unbound"); return }
        if (isKicked()) { state = say("kicked"); return }
        matches.clear()
        state = say("scanning", "name" to bound)
        // filtered by service: unfiltered scans are paused while the screen is off
        scanner.startScan(listOf(ScanFilter.Builder().setServiceUuid(ParcelUuid(Ble.STORE)).build()),
            ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(), scanCb)
    }

    private val matches = mutableSetOf<String>()
    private val scanCb = object : ScanCallback() {
        override fun onScanResult(type: Int, r: ScanResult) {
            val name = Ble.fullName(r) ?: return
            if (name != boundName()) return
            val st = Ble.state(r)
            advertisement = r.scanRecord?.getManufacturerSpecificData(0xFFFF)
            if (!matches.add(r.device.address) || matches.size != 1) return
            main.postDelayed({
                adapter.bluetoothLeScanner?.stopScan(this)
                if (!on || gatt != null) return@postDelayed
                if (matches.size != 1 || !r.isConnectable || boundAddress() != r.device.address)
                    return@postDelayed retry(say("away")) { scan() }
                Thread {
                    try {
                        val started = Ble.addressGate.withExclusive(
                            r.device.address,
                            onTimeout = { false },
                        ) {
                            val bonded = r.device.bondState == BluetoothDevice.BOND_BONDED
                            check(bonded && (st < 0 || st and 1 != 0))
                            val flags = Ownership.scan(ctx, name, r.device.address).flags
                            check(flags < 0 || flags and 1 != 0)
                            val access = Ownership(ctx, prefs, name, r.device.address, flags)
                            access.prepareLink()
                            Ble.runCancellableHandoff(
                                post = { task -> main.post(task) },
                                run = {
                                    if (on && gatt == null && access.valid() && BoundDeviceStore.contains(prefs, name, access.address)) {
                                        permit = access
                                        connect(r.device, false)
                                    } else access.close()
                                },
                                onCancel = { access.close() },
                            )
                        }
                        if (!started) main.post { if (on && gatt == null) retry(say("away")) { scan() } }
                    } catch (_: Exception) {
                        main.post { if (on && gatt == null) retry(say("linkError", "detail" to "permission_denied"), 30000) { scan() } }
                    }
                }.start()
            }, 2000)
        }
        override fun onScanFailed(code: Int) = retry(say("scanFailed", "err" to code)) { scan() }
    }

    private fun retry(why: Map<String, Any?>, delayMs: Long = 5000, what: () -> Unit) {
        state = why + ("s" to delayMs / 1000)
        if (on) main.postDelayed({ if (on) what() }, delayMs)
    }

    /** The first try connects directly (quick); after a drop autoConnect waits for the device without a timeout. */
    private fun connect(d: BluetoothDevice, auto: Boolean) {
        state = if (auto) say("away", "lastSeen" to lastSeen) else say("connecting")
        sessionId = UUID.randomUUID().toString()
        otherOwner = false
        disconnected = CompletableFuture()
        check(on && permit?.valid() == true)
        gatt = d.connectGatt(ctx, false, cb, BluetoothDevice.TRANSPORT_LE)
        if (gatt == null) {
            permit?.close()
            if (trial != null) { trial?.complete(false); return }
            return retry(say("connectFailed")) { scan() }
        }
        val bound = gatt
        fun watch() {
            if (gatt !== bound || !on) return
            val a = permit
            if (a == null || !a.valid() || a.committed && trial == null &&
                (!a.active() || a.v2 && !encrypted(d))) bound?.disconnect()
            else main.postDelayed({ watch() }, 1000)
        }
        watch()
    }

    @Volatile private var pairingFailed = false
    @Volatile private var lastSeen: Long? = null  // wall ms the link last went down
    @Volatile var pausedUntil = 0L                   // wall ms the recorder's pause ends (0: recording), as last known

    //
    // One GATT operation at a time: the session thread starts one and waits for its callback
    //
    private class Gone : Exception("link gone")
    @Volatile private var pending: CompletableFuture<ByteArray>? = null
    private val ctrl = LinkedBlockingQueue<ByteArray>()
    // Only the BLE session writes. Wait for the reply off that thread so ACK and LIVE keep moving.
    private val extensions = LinkedBlockingQueue<ByteArray>(8)
    private val commandBusy = java.util.concurrent.atomic.AtomicBoolean()

    fun command(device: String, op: Int, payload: ByteArray, expect: Boolean, timeout: Int): Pair<String?, ByteArray?> {
        if (!authorized()) return "permission_denied" to null
        if (op !in 0x30..0x7f) return "opcode_forbidden" to null
        if (!Ble.allowedCommand(op, payload.size)) return "invalid_params" to null
        if (!Ble.fullName(device)) return "device_not_supported" to null
        val bound = gatt ?: return "device_not_connected" to null
        fun ready() = authorized() && on && gatt === bound && state["code"] == "connected" && hw["name"] == device &&
            boundName() == device && BoundDeviceStore.contains(prefs, device)
        if (!ready()) return "device_not_connected" to null
        if (!commandBusy.compareAndSet(false, true)) return "busy" to null
        val end = android.os.SystemClock.elapsedRealtime() + timeout.coerceIn(1000, 30000)
        fun left() = end - android.os.SystemClock.elapsedRealtime()
        val sent = CompletableFuture<String?>()
        try {
            jobs.put { g, _ ->
                try {
                    when {
                        g !== bound || !ready() -> sent.complete("device_not_connected")
                        left() <= 0 -> sent.complete("expired_before_write")
                        payload.size + 1 > mtuBytes - 3 -> sent.complete("invalid_params")
                        else -> {
                            extensions.clear()
                            write(g, Ble.STORE, Ble.CTRL, byteArrayOf(op.toByte()) + payload, end)
                            sent.complete(null)
                        }
                    }
                } catch (_: Exception) { sent.complete("io_error") }
            }
            sent.get(left(), TimeUnit.MILLISECONDS)?.let { return it to null }
            if (!expect) return null to null
            while (left() > 0 && ready()) {
                val frame = extensions.poll(minOf(left(), 200L), TimeUnit.MILLISECONDS) ?: continue
                if (frame.firstOrNull() != (op or 0x80).toByte()) continue
                if (frame.size > 244) return "reply_oversize" to null
                return null to frame
            }
            return (if (ready()) "timeout" else "reply_disconnected") to null
        } catch (_: java.util.concurrent.TimeoutException) {
            return "timeout" to null
        } finally {
            commandBusy.set(false)
        }
    }
    private val data = LinkedBlockingQueue<ByteArray>()
    private val live = LinkedBlockingQueue<ByteArray>()

    private fun abort(@Suppress("UNUSED_PARAMETER") g: BluetoothGatt) { pending?.completeExceptionally(Gone()) }

    private fun op(what: String, timeoutS: Long = 15, start: () -> Boolean): ByteArray {
        val f = CompletableFuture<ByteArray>()
        pending = f
        var tries = 0
        val access = permit ?: throw Gone()
        val bound = gatt ?: throw Gone()
        while (true) {
            if (!on || !access.valid() || bound !== gatt || permit !== access ||
                access.committed && trial == null && !access.active()) throw Gone()
            if (start()) break
            if (++tries > 20 || gatt == null) throw Exception("$what could not start")
            Thread.sleep(50)
        }
        try { return f.get(minOf(timeout.takeIf { it > 0 } ?: (timeoutS * 1000), permit?.left() ?: 0), TimeUnit.MILLISECONDS) } catch (e: java.util.concurrent.ExecutionException) { throw e.cause!! }
    }

    private fun done(status: Int, value: ByteArray = ByteArray(0)) {
        val f = pending ?: return
        if (status == BluetoothGatt.GATT_SUCCESS) f.complete(value) else f.completeExceptionally(Exception("GATT $status"))
    }

    private fun chr(g: BluetoothGatt, s: UUID, c: UUID) = g.getService(s)?.getCharacteristic(c) ?: throw Exception("no $c on the device")

    private fun read(g: BluetoothGatt, s: UUID, c: UUID) = chr(g, s, c).let { ch -> op("read $c") { g.readCharacteristic(ch) } }

    @Suppress("DEPRECATION")
    private fun write(g: BluetoothGatt, s: UUID, c: UUID, v: ByteArray, deadline: Long? = null) {
        val ch = chr(g, s, c)
        op("write $c") {
            if (deadline != null && (gatt !== g || !on || android.os.SystemClock.elapsedRealtime() >= deadline)) throw Gone()
            if (Build.VERSION.SDK_INT >= 33) g.writeCharacteristic(ch, v, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) == BluetoothGatt.GATT_SUCCESS
            else { ch.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT; ch.value = v; g.writeCharacteristic(ch) }
        }
    }

    @Suppress("DEPRECATION")
    private fun subscribe(g: BluetoothGatt, s: UUID, c: UUID, on: Boolean = true) {
        val ch = chr(g, s, c)
        val enabled = g.setCharacteristicNotification(ch, on)
        if (c == Ble.AUTH) check(enabled)
        val d = ch.getDescriptor(Ble.CCCD)
        val v = if (c == Ble.AUTH) BluetoothGattDescriptor.ENABLE_INDICATION_VALUE else if (on) BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE else BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE
        op("${if (on) "subscribe" else "unsubscribe"} $c") {
            if (Build.VERSION.SDK_INT >= 33) g.writeDescriptor(d, v) == BluetoothGatt.GATT_SUCCESS
            else { d.value = v; g.writeDescriptor(d) }
        }
    }

    private fun le(b: ByteArray) = ByteBuffer.wrap(b).order(ByteOrder.LITTLE_ENDIAN)

    /** Bonded or not at all: the firmware asks for encryption on connect, so Android pairs by itself (Just Works). */
    private fun bond(d: BluetoothDevice): Boolean {
        if (d.bondState == BluetoothDevice.BOND_BONDED) return true
        state = say("pairing")
        if (d.bondState == BluetoothDevice.BOND_NONE) d.createBond()
        val until = System.currentTimeMillis() + 60_000
        Thread.sleep(500)
        while (d.bondState == BluetoothDevice.BOND_BONDING && System.currentTimeMillis() < until) Thread.sleep(200)
        return d.bondState == BluetoothDevice.BOND_BONDED
    }

    /** Runs one step of a session, shown on the app's status bar ([code]) and logged ([what]) with how long it took. */
    private fun <T> step(code: String, what: String, block: () -> T): T {
        state = say(code)
        val t0 = android.os.SystemClock.elapsedRealtime()
        return block().also { val ms = android.os.SystemClock.elapsedRealtime() - t0; Log.i("live-record", "ble $code: $ms ms"); events.step(what, ms) }
    }

    private fun session(g: BluetoothGatt) {
        val access = permit ?: return g.disconnect()
        val name = access.name
        try {
            step("mtu", "已连接，协商包长") { op("mtu") { g.requestMtu(512) } }  // a record per notify
            val adding = access.explicit
            step("services", "读取设备服务") { op("services") { g.discoverServices() } }
            val service = checkNotNull(g.getService(Ble.STORE))
            val a = service.getCharacteristic(Ble.AUTH)
            val b = service.getCharacteristic(Ble.SECURE)
            access.discover(a != null, b != null)
            if (access.v2) {
                check(a.properties and 0x28 == 0x28 && b.properties and 8 != 0)
                auth.clear()
                subscribe(g, Ble.STORE, Ble.AUTH)
                proveTenant(g, access)
                if (!access.committed) { trial?.complete(true); return }
            } else {
                if (Ble.shouldRemoveKickedBond(adding, prefs, name, g.device.bondState == BluetoothDevice.BOND_BONDED)) {
                    check(Ble.removeBond(g.device))
                    // removeBond only queues the request. Do not reuse stale keys.
                    val until = SystemClock.elapsedRealtime() + 5000
                    while (g.device.bondState != BluetoothDevice.BOND_NONE) {
                        check(on && gatt === g && access.valid() && SystemClock.elapsedRealtime() < until)
                        Thread.sleep(50)
                    }
                    check(on && gatt === g && access.valid())
                }
                if (g.device.bondState != BluetoothDevice.BOND_BONDED) {
                    if (!adding) return kicked(g, "this phone's bond is gone")
                    if (!step("pairing", "正在配对") { bond(g.device) }) {
                        Log.w("live-record", "ble pairing with $name failed")
                        pairingFailed = true
                        state = say("pairingFailed")
                        g.disconnect()
                        return
                    }
                }
                // the first encrypted read: a recorder that no longer knows this phone fails it
                try { read(g, Ble.STORE, Ble.TIME) } catch (e: Exception) {
                    if (!adding && e.message in AUTH_FAILED) return kicked(g, "${e.message}") else throw e
                }
                access.commit()
            }
            check(access.valid() && gatt === g && on)
            if (trial != null) {
                trial?.complete(true)
                return
            }
            access.select()
            onName(Ble.tag(name))
            jobs.clear(); live.clear(); ctrl.clear(); data.clear()
            syncDoneKb = 0; syncTotalKb = 0; syncLiveKb = 0
            subscribe(g, Ble.STORE, Ble.CTRL)  // replies to LIST/READ/DELETE/FORMAT
            subscribe(g, Ble.STORE, Ble.DATA)
            subscribe(g, Ble.STORE, Ble.LIVE)  // first: nothing the stream adds after LIST is missed
            var synced = step("clock", "给设备对时") { sync(g) }
            val st = step("status", "读取设备状态") { status(g, name, fresh = true) }
            Log.i("live-record", "ble status: boot ${st.boot} frame ${st.frame} " + hw.entries.joinToString(" ") { "${it.key}=${it.value}" })
            val m = Mirror(File(chunks.parentFile, "recorder/" + Ble.tag(name) + "/" + access.generation))
            mirrorName = Ble.tag(name); boot = st.boot
            if (m.reused(st.boot.toLong(), st.frame, st.at, chunks, undated, mirrorName)) {
                Log.w("live-record", "ble boot ${st.boot} was counted before: the mirror's files and 'T' records of it dropped")
                events.app(mirrorName, "boot_reused", "开机号 ${st.boot} 以前用过：手机上这个开机号的旧 TIME 记录和文件状态作废，卡上的文件从头再取",
                              "warn", mapOf("boot" to st.boot, "frame" to st.frame))
            }
            open = -1; liveFloor = -1; ahead = -1; reading = null; needList = true; listFull = false; liveRead = true; stalls.clear()
            holeAt = -1; refollow = false; abandoned = -1; liveGaps = 0; settleUntil = android.os.SystemClock.elapsedRealtime() + 3000
            caught = 0; caughtSince = 0
            cover = null; coverAt = 0  // asked anew: the recorder may be another one now (a re-bind)
            state = say("joining")
            var live0 = false  // LIVE taken since the file it goes on in was caught up
            var lastStatus = android.os.SystemClock.elapsedRealtime()
            var lastCharge = lastStatus
            var lastPieces = 0L
            var lastAck = -Ble.ACK_EVERY_MS
            // caught up with the live file (and the one before it): the mirror has it all up to its end. No endRead:
            // the board takes an ACK alongside a READ. Every 5 s, and before what may hold this loop up past the board's
            // 8 s (an endRead, the minute's status, LOG and DELETEs, a job)
            fun ack() {
                if (!acks || liveRead || open < 0) return
                write(g, Ble.STORE, Ble.CTRL, Ble.ack(open, m.have(open)))
                lastAck = android.os.SystemClock.elapsedRealtime()
            }
            // One loop for the link: LIVE as it comes, and one READ at a time alongside it for what the mirror
            // lacks (nextRead). LIVE waits only while the file it goes on in is READ (at connect, after a hole, at a new
            // file): a backlog of days no longer holds back what is said now
            while (gatt === g && on && !clearing) {
                check(access.active())
                if (refollow) {  // a hole in the live file no card can fill: LIVE goes on in a new file, dated at once
                    refollow = false
                    follow(g)
                    synced = sync(g)
                }
                var took = false
                if (!liveRead) {
                    var p = live.poll(if (reading == null) 1000L else 0L, TimeUnit.MILLISECONDS)  // nothing to READ: wait for LIVE here
                    if (gatt !== g || !on) break
                    while (p != null) {
                        took = true
                        if (takeLive(g, m, p)) break
                        p = live.poll()
                    }
                }
                if (reading != null) took = takeData(g, m) || took
                if (!live0 && !liveRead) {  // the live file caught up: LIVE from here on
                    live0 = true
                    events.read(mirrorName, { write(g, Ble.STORE, Ble.CTRL, it) }, ctrl, data)
                    events.connected(mirrorName)
                    state = say("connected")
                }
                if (reading == null) nextRead(g, m)
                val now = android.os.SystemClock.elapsedRealtime()
                if (now - lastAck >= Ble.ACK_EVERY_MS) ack()
                if (now - lastPieces >= 500) { pieces(m); lastPieces = now }
                if (System.currentTimeMillis() - synced > Ble.TIME_EVERY_MS) { ack(); endRead(g, m); synced = sync(g) }
                // not while a READ is in flight: the backlog's DATA keeps the link; the minute's status reads it then
                // plugged or unplugged, or card state changed
                val changed = reading == null && now - lastCharge >= Ble.CHARGE_EVERY_MS &&
                    run { lastCharge = now; read(g, Ble.STORE, Ble.TIME).let { Ble.charge(it) != hw["charge"] || Ble.store(it) != hw["store"] } }
                if (changed || now - lastStatus > 60_000) {
                    ack()
                    status(g, name)
                    if (live0) {
                        ack()
                        endRead(g, m)
                        ack()
                        events.read(mirrorName, { write(g, Ble.STORE, Ble.CTRL, it) }, ctrl, data)
                        clean(g, m, ::ack)
                    }
                    unhold(m)
                    lastStatus = now
                    Log.i("live-record", "ble status: battery ${hw["battery"]}% card ${hw["store"]} free ${hw["free_kb"]} KB")
                }
                jobs.poll()?.let { ack(); endRead(g, m); it(g, m) }
                if (!took && reading != null) Thread.sleep(10)  // a READ's DATA on its way
            }
        } catch (e: Gone) {
            g.disconnect()
        } catch (e: TenantCertStore.Unavailable) {
            state = say("linkError", "detail" to Ownership.deniedCode(e))
            trial?.completeExceptionally(e)
            g.disconnect()
        } catch (e: Exception) {
            if (!access.committed) {
                state = say("linkError", "detail" to Ownership.deniedCode(e))
                trial?.completeExceptionally(e)
                g.disconnect()
                return
            }
            Log.w("live-record", "ble session: $e")
            if (gatt === g) { state = say("linkError", "detail" to (e.message ?: "$e")); g.disconnect() }
        } finally {
            trial?.complete(false)
            syncDoneKb = 0; syncTotalKb = 0; syncLiveKb = 0  // no link, no catch-up under way
        }
    }

    /** The phone's clock into the stream: the board puts a 'T' record (this frame was at this time) where it is. */
    private fun sync(g: BluetoothGatt): Long {
        val now = System.currentTimeMillis()
        write(g, Ble.STORE, Ble.TIME, le(ByteArray(8)).putLong(now).array())
        return now
    }

    private class Status(val boot: Int, val frame: Long, val store: Int, val at: Long)  // at: the phone's clock as it was read

    /** The recorder no longer knows this phone: no pairing behind the person's back, no reconnecting. */
    private fun kicked(g: BluetoothGatt, why: String) {
        Log.w("live-record", "ble kicked: $why")
        val target = boundName()
        if (target != null) BoundDeviceStore.update(prefs, target) { it.copy(kicked = true) }
        else prefs.edit().putBoolean("bleKicked", true).apply()
        events.app(Ble.tag(target ?: g.device.address), "kicked", "录音设备不再认这台手机（$why），不再重连", "error")
        state = say("kicked")
        g.disconnect()
    }

    /** Pause the recording for `s` seconds (0: go on now); the recorder keeps the time itself. */
    fun pause(s: Int) {
        if (!authorized()) throw Exception("permission_denied")
        jobs.put { g, _ -> writePause(g, s) }
    }

    private fun writePause(g: BluetoothGatt, s: Int) {
        write(g, Ble.STORE, Ble.CTRL, le(ByteArray(5)).put(0x20).putInt(s).array())  // PAUSE
        pausedUntil = if (s > 0) System.currentTimeMillis() + s * 1000L else 0L
        events.app(mirrorName, if (s > 0) "pause" else "resume", if (s > 0) "暂停录音 ${if (s % 60 == 0) "${s / 60} 分钟" else "$s 秒"}" else "恢复录音")
        Log.i("live-record", "ble pause $s s")
    }

    /** Trigger or stop the Find-My-Recorder buzzer + dual-LED alert on the connected recorder (CTRL 0x22: 0 stop, 1..60 s).
     *  Returns null on success, or an error code ("notConnected", "findUnsupported", "findWriteFailed", "findTimeout"). */
    fun find(seconds: Int, logNotConnected: Boolean = true): String? {
        val t0 = android.os.SystemClock.elapsedRealtime()
        val secInt = seconds.coerceIn(0, 60)
        val target = boundName() ?: mirrorName.takeIf { it.isNotEmpty() }
        if (!authorized()) {
            if (logNotConnected) Ble.logFind("bound", target, secInt, 0L, "notConnected", events)
            return "notConnected"
        }
        val done = CompletableFuture<String?>()
        jobs.put { g, _ -> done.complete(writeFind(g, secInt)) }
        val outErr = try { done.get(8, TimeUnit.SECONDS) } catch (_: Exception) { "findTimeout" }
        Ble.logFind("bound", target, secInt, android.os.SystemClock.elapsedRealtime() - t0, outErr, events)
        return outErr
    }

    private fun writeFind(g: BluetoothGatt, seconds: Int): String? = try {
        if (g.getService(Ble.STORE)?.getCharacteristic(Ble.FIND) == null) "findUnsupported"
        else {
            write(g, Ble.STORE, Ble.CTRL, byteArrayOf(0x22, seconds.toByte()))
            Log.i("live-record", "ble find $seconds s")
            null
        }
    } catch (_: Exception) { "findWriteFailed" }

    @Volatile var listening: Listen? = null  // the recorder's sound played on this phone too (Listen.kt)
        private set

    /** Listening on this phone, or not. On, the session puts the phone's clock into the stream now: the lines go by the
     *  stream's 'T' records, which come only on connect and every 10 minutes otherwise. */
    fun listen(on: Boolean) {
        if (!on) { val l = listening; listening = null; l?.stop(); return }
        if (listening != null) return
        listening = Listen()
        jobs.put { g, _ -> sync(g) }
    }

    /** Unbinding: the recorder forgets every phone, this one too (FORGET all), and the link goes. False: not connected. */
    fun matchesSession(id: String) = id == sessionId && gatt != null && on && state["code"] == "connected"

    fun forgetAll(expected: String?): Boolean {
        val bound = gatt ?: return false
        val access = permit ?: return false
        if (!authorized() || expected == null || expected != sessionId) return false
        val done = CompletableFuture<Boolean>()
        val start = SystemClock.elapsedRealtime()
        jobs.put { g, _ ->
            if (g !== bound || SystemClock.elapsedRealtime() - start > 5000) done.complete(false)
            else try {
                clearing = true
                ctrl.clear()
                val sent = SystemClock.elapsedRealtime()
                val reply = reply(g, byteArrayOf(5, 1), 0x85)
                check(reply?.size == 5 && disconnected.get(6, TimeUnit.SECONDS))
                val state = Ownership.scan(ctx, access.name, access.address, clear = true).flags
                check(Ble.isBoardClearConfirmed(state, SystemClock.elapsedRealtime() - sent))
                done.complete(true)
            } catch (_: Exception) {
                done.complete(false)
            } finally { g.disconnect() }
        }
        return runCatching { done.get(45, TimeUnit.SECONDS) }.getOrDefault(false)
    }

    /** What the app asks of the connected board, run on the session thread between status reads. */
    private val jobs = LinkedBlockingQueue<(BluetoothGatt, Mirror) -> Unit>()
    @Volatile var syncNote: Map<String, Any?>? = null  // the last catch-up, for the app's recorder page
    @Volatile var syncDoneKb = 0L           // the catch-up under way: taken of total (0 of 0: none)
    @Volatile var syncTotalKb = 0L
    @Volatile var syncLiveKb = 0L           // of it, what LIVE still waits for: the file being recorded
    /** The sync summary as a bean's (BeanSync.ledger(): the status's `sync`): the card's files lacking, in bytes; it
     *  records all the time. */
    val ledger get() = BeanSync.ledger(0, 0, 0, 0, false, false, null, true, false, syncDoneKb, syncTotalKb, (hw["backlog_eta_s"] as Number?)?.toLong())

    // The session loop has ACKed and ended READ before each job. A queued job
    // can neither follow a reconnect nor start after its caller has timed out.
    fun boardAction(device: String, action: String, args: Map<*, *>): Map<String, Any> {
        fun error(code: String) = mapOf("error" to code)
        if (!authorized()) return error("permission_denied")
        val bound = gatt ?: return error("device_not_connected")
        val deadline = android.os.SystemClock.elapsedRealtime() + 15000
        val done = CompletableFuture<Map<String, Any>>()
        jobs.put { g, m ->
            fun ready() = authorized() && on && g === bound && gatt === g && state["code"] == "connected" &&
                Ble.fullName(device) && hw["name"] == device && boundName() == device && BoundDeviceStore.contains(prefs, device)
            fun valid() = ready() && android.os.SystemClock.elapsedRealtime() < deadline
            try {
                if (!valid()) { done.complete(error("device_not_connected")); return@put }
                val file = (args["file"] as? Number)?.toLong()
                val value = (args["value"] as? Number)?.toInt() ?: 0
                val session = sessionId
                if (action != "inspect" && args["session"] != session) {
                    done.complete(error("cancelled")); return@put
                }
                when (action) {
                    "inspect", "delete", "reread_file", "format" -> {
                        status(g, device)
                        val kb = (hw["card_kb"] as? Number)?.toLong() ?: 0L
                        val card = hw["card"] as? String ?: ""
                        val entries = if (card == "blank") emptyMap() else if (noCard) null else list(g, m)
                        if (file != null && file == open) {
                            done.complete(error("busy")); return@put
                        }
                        if (file != null && entries?.containsKey(file) != true) {
                            done.complete(error("invalid_params")); return@put
                        }
                        if (!valid()) { done.complete(error("expired_before_write")); return@put }
                        if (action == "inspect") {
                            val facts = mutableMapOf<String, Any>("session" to session, "kb" to kb, "card" to card)
                            if (file != null) facts["size"] = entries!!.getValue(file)
                            if (entries != null && (file != null || entries.size < Mirror.LIST_MAX)) {
                                m.pending(entries, file, chunks, device)?.let { (count, bytes) ->
                                    facts["count"] = count
                                    facts["bytes"] = bytes
                                }
                            }
                            done.complete(facts); return@put
                        }
                        if (kb != (args["kb"] as? Number)?.toLong() || card != args["card"]) {
                            done.complete(error("cancelled")); return@put
                        }
                        when (action) {
                            "delete" -> {
                                if (file == null || entries?.get(file) != (args["size"] as? Number)?.toLong()) { done.complete(error("busy")); return@put }
                                val r = reply(g, le(ByteArray(5)).put(4).putInt(file.toInt()).array(), 0x84)
                                if (r == null || r.size != 6 || le(r).getInt(1) != file.toInt() || r[5].toInt() != 0) {
                                    done.complete(error(if (r?.getOrNull(5)?.toInt() == -16) "busy" else "io_error")); return@put
                                }
                                m.drop(file)
                                stalls.remove(file)
                                list(g, m)
                                unhold(m)
                            }
                            "reread_file" -> {
                                if (file == null || !m.rewind(file)) { done.complete(error("busy")); return@put }
                                stalls.remove(file)
                                startRead(g, m, file)
                            }
                            "format" -> {
                                val force = args["force"] == true
                                if (kb <= 0 || card !in listOf("blank", "ok")) { done.complete(error("invalid_params")); return@put }
                                val frame = Ble.formatFrame(kb, force)
                                val answer = reply(g, frame, 0x89, 180_000)
                                val err = answer?.takeIf { it.size == 6 }?.get(5)?.toInt()
                                needList = true
                                if (err == 0) {
                                    prefs.edit().remove("hold:$mirrorName").apply()
                                    live.clear()
                                    m.formatted()
                                    holeAt = -1; abandoned = -1; refollow = false
                                    stalls.clear(); caught = 0; caughtSince = 0; ahead = -1
                                    liveFloor = -1; open = -1; liveRead = true
                                }
                                status(g, device)
                                if (err == 0) {
                                    sync(g)
                                    list(g, m); behind(m)
                                }
                                done.complete(if (err == null) error("timeout") else mapOf("status" to err)); return@put
                            }
                        }
                    }
                    "sync_now" -> { sync(g); list(g, m) }
                    "fetch_logs" -> events.read(mirrorName, { write(g, Ble.STORE, Ble.CTRL, it) }, ctrl, data)
                    "gain" -> {
                        require(value in 0..80)
                        write(g, Ble.STORE, Ble.CTRL, byteArrayOf(0x21, value.toByte()))
                        status(g, device)
                    }
                    "pause" -> {
                        require(value in 0..86400)
                        writePause(g, value)
                    }
                    "find" -> {
                        require(value in 0..60)
                        val start = android.os.SystemClock.elapsedRealtime()
                        val err = writeFind(g, value)
                        Ble.logFind("bound", device, value, android.os.SystemClock.elapsedRealtime() - start, err, events)
                        if (err != null) {
                            done.complete(error(if (err == "findUnsupported") "device_not_supported" else "io_error"))
                            return@put
                        }
                    }
                    else -> done.complete(error("invalid_params"))
                }
                done.complete(emptyMap())
            } finally { done.complete(error("io_error")) }
        }
        return try { done.get(if (action == "format") 225L else 35L, TimeUnit.SECONDS) }
            catch (_: Exception) { error("timeout") }
    }

    /** A CTRL command and its reply (op), other replies passed over; null: none in [waitMs]. */
    private fun reply(g: BluetoothGatt, cmd: ByteArray, op: Int, waitMs: Long = 15_000): ByteArray? {
        ctrl.removeIf { it.isNotEmpty() && it[0] == op.toByte() }
        write(g, Ble.STORE, Ble.CTRL, cmd)
        val until = System.currentTimeMillis() + waitMs
        while (System.currentTimeMillis() < until) {
            val r = ctrl.poll(1, TimeUnit.SECONDS) ?: continue
            if (r.isEmpty()) throw Gone()
            if (r[0] == op.toByte()) return r
        }
        return null
    }

    /** The board's state, kept for the app's page and sent to the server under the board's name. Its model and revision
     *  are read again on each connection ([fresh]): a board flashed over USB meanwhile came back on another one, and the
     *  page offered it the update it already ran. */
    private fun status(g: BluetoothGatt, name: String, fresh: Boolean = false): Status {
        val raw = read(g, Ble.STORE, Ble.TIME)
        val t = le(raw)
        val s = Status(t.getShort(0).toInt() and 0xffff, t.getInt(2).toLong() and 0xffffffffL, Ble.store(raw), System.currentTimeMillis())
        noCard = s.store < 0 && t.getInt(12) == 0
        acks = Ble.acks(raw)
        val left = syncTotalKb - syncDoneKb
        val rate = if (caughtSince > 0) caught * 1000.0 / maxOf(1000L, android.os.SystemClock.elapsedRealtime() - caughtSince) else 0.0
        val h = mutableMapOf<String, Any?>("name" to name, "store" to s.store, "free_kb" to (t.getInt(8).toLong() and 0xffffffffL),
            "total_kb" to (t.getInt(12).toLong() and 0xffffffffL), "battery" to read(g, Ble.BAS, Ble.BATTERY).firstOrNull()?.toInt(),
            "charge" to Ble.charge(raw), "card" to Ble.card(raw),
            // the card's size as it answered, file system or not: formatCard's code
            "card_kb" to if (raw.size > 52) t.getInt(49).toLong() and 0xffffffffL else null,
            "mic_gain_db" to Ble.micGainDb(raw),
            "mv" to Ble.batteryMv(raw), "raw_mv" to Ble.rawBatteryMv(raw),
            // a backlog read in the background: what is left, and when it is done at this pace
            "backlog_kb" to left, "backlog_eta_s" to if (rate > 0 && left > 0) (left * 1024 / rate).toLong() else null,
            "live_gaps" to liveGaps,  // holes in LIVE the card could not fill this session (follow())
            "rssi" to rssi(g))
        if (t.limit() >= 47) pausedUntil = t.getInt(43).toLong().let { if (it > 0) System.currentTimeMillis() + it * 1000 else 0L }
        for ((k, c) in listOf("model" to Ble.MODEL, "fw" to Ble.FW_REV))
            h[k] = (if (fresh) null else hw[k]) ?: try { String(read(g, Ble.DIS, c)) } catch (e: Exception) { null }
        if (fresh) {
            // Optional DIS Software Revision (2A28). Older boards expose only the application revision.
            val software = UUID.fromString(Ble.FW_REV.toString().replaceFirst("2a26", "2a28"))
            val revision = if (g.getService(Ble.DIS)?.getCharacteristic(software) == null) null
                else try { String(read(g, Ble.DIS, software)) } catch (e: Exception) { null }
            val boot = Dfu.bootVersion(revision) ?: Dfu.bootVersion(h["fw"] as? String)
            val otaTransport = Ble.detectOtaTransport(g)
            BoundDeviceStore.update(prefs, name) {
                it.copy(
                    bootloader = boot,
                    bootAddress = g.device.address,
                    otaTransport = otaTransport,
                    otaTransportAddress = g.device.address,
                )
            }
        }
        h.putAll(Ble.rawStatus(raw, advertisement))
        hw = h
        BoundDeviceStore.update(prefs, name) {
            it.copy(model = h["model"] as String?, fw = h["fw"] as String?)
        }  // for an update later
        Dfu.back(h["fw"] as String?)  // the first status after an update, for its log
        report(Ble.tag(name), h - "name")
        return s
    }

    /** The link's signal in dBm (a timeout drop from distance, the case's effect); null: the stack had none. */
    private fun rssi(g: BluetoothGatt): Int? = try { op("rssi") { g.readRemoteRssi() }[0].toInt() } catch (e: Gone) { throw e } catch (e: Exception) { null }

    //
    // What the mirror lacks, READ alongside LIVE. At most one READ at a time; the board ends one at any other
    // command or TIME write, so the session ends it first (endRead) and the next READ goes on from what the mirror has.
    // Order: the file LIVE goes on in (and the one before it, after a new file) while LIVE waits; then the rest, oldest
    // first: what the board recorded while the phone was away, files of earlier boots, a lost notify
    //
    private class Reading(val f: Long, val from: Long, var last: Long)
    private var reading: Reading? = null
    private var open = -1L       // the file the stream goes on in
    private var liveFloor = -1L  // LIVE waits for the files from here on (liveRead); older ones are the backlog
    private var ahead = -1L      // a backlog under way: pieces of the files from here on go up ahead of it
    private var liveRead = true  // the live file (and the one before it) first: LIVE goes on from where its READ ends
    private var needList = true
    private var listFull = false  // the last LIST was cut at Mirror.LIST_MAX: more files once some are deleted
    private var holeAt = -1L      // LIVE went on at this offset past a hole in the live file: its READ has to reach it
    private var refollow = false  // that READ did not: no card to fill it from (none in the board, or it failed)
    private var abandoned = -1L   // the live file given up for a new one (follow()): what LIVE still sends of it is dropped
    private var liveGaps = 0
    // no card (store < 0, none mounted this boot): nothing to LIST or READ; each READ kept the link on its fast interval
    // (2420, 10-07: 15 ms for an hour). A hole in LIVE is a new file at once (follow())
    private var noCard = false
    private var acks = false      // the board takes ACK (Ble.acks)
    private var settleUntil = 0L  // elapsedRealtime; after a subscribe LIVE still sends the file before the new one, from mid-way
    private val stalls = HashMap<Long, Int>()
    private var caught = 0L       // a catch-up under way: bytes taken since (elapsedRealtime; 0: none)
    private var caughtSince = 0L
    @Volatile private var cover: Coverage? = null  // the server's, for pieces() (coverage()), of cover.device only; null: none, or no answer
    @Volatile private var covering = false
    private var coverAt = 0L
    @Volatile private var coverFailed = false
    @Volatile private var coverSaid = false
    private var fastAt = -60_000L

    /** LIST: the card's files with their sizes into the mirror, and the file the stream goes on in. */
    private fun list(g: BluetoothGatt, m: Mirror): Map<Long, Long>? {
        val r = mutableMapOf<Long, Long>()
        ctrl.removeIf { it[0] == 0x81.toByte() || it[0] == 0x80.toByte() }
        write(g, Ble.STORE, Ble.CTRL, byteArrayOf(1))  // LIST
        var o = -1L; var err = 0
        while (true) {
            val x = ctrl.poll(10, TimeUnit.SECONDS) ?: throw Exception("LIST timed out")
            if (x[0] == 0x81.toByte()) r[le(x).getInt(1).toLong() and 0xffffffffL] = le(x).getInt(5).toLong() and 0xffffffffL
            if (x[0] == 0x80.toByte()) {
                err = x[1].toInt()
                if (x.size >= 6) o = le(x).getInt(2).toLong() and 0xffffffffL
                break
            }
        }
        if (o >= 0) open = o
        if (liveFloor < 0) liveFloor = open
        if (err != 0) {  // the card failed (opendir, readdir): what it left out is still on it
            Log.w("live-record", "ble LIST error $err")
            events.app(mirrorName, "list_error", "列录音设备上的文件出错（$err），只列到 ${r.size} 个：没列到的先不当成已删", "warn",
                mapOf("err" to err, "files" to r.size))
        }
        for ((f, was, now) in m.listed(r, open, err != 0)) {
            events.app(mirrorName, "list_size", "录音设备上的文件 ${f.toString(16)} 长度变了：${was / 1024} KB → ${now / 1024} KB",
                fields = mapOf("file" to f, "from" to was, "to" to now))
        }
        needList = false
        listFull = r.size >= Mirror.LIST_MAX
        Log.i("live-record", "ble LIST: ${r.size} files, open %08X, missing ${m.missing().map { "%08X".format(it.first) }}".format(open))
        return r.takeIf { err == 0 }
    }

    /** Bytes on the card the mirror lacks: the live file's while LIVE waits for it, and the backlog (older files). A
     *  backlog makes the pieces of what is said now go up ahead of it (pieces(), the hold); the progress of both is
     *  the app's and the server's (status()). */
    private fun behind(m: Mirror): Long {
        var backlog = 0L
        var cur = 0L
        for ((f, from) in m.missing()) {
            val n = maxOf(0L, m.files[f]!!.size - from)
            if (f < liveFloor) backlog += n else if (liveRead) cur += n
        }
        if (backlog > 0 && ahead < 0) ahead = liveFloor
        if (backlog + cur > 0 && caughtSince == 0L) caughtSince = android.os.SystemClock.elapsedRealtime()
        syncDoneKb = caught / 1024
        syncTotalKb = if (backlog + cur > 0) (caught + backlog + cur) / 1024 else 0
        syncLiveKb = cur / 1024
        return backlog + cur
    }

    /** The next READ, or LIST first; none: caught up. */
    private fun nextRead(g: BluetoothGatt, m: Mirror) {
        if (noCard) {  // what a LIST would say, without asking: no files, the stream goes on in the live one
            if (needList) { m.listed(emptyMap(), open); needList = false }
            liveRead = false
            return
        }
        if (needList) list(g, m)
        val missing = m.missing()
        if (liveRead && open < 0) liveRead = false  // a LIST without the open file: nothing to wait for
        if (liveRead) {
            // the file before the live one, its end (LIVE may have missed it), then the live one: once, up to the
            // stream's end as the READ starts; LIVE (subscribed first) has every record from there. Reading on never
            // ended while recording: each READ found what the last one took time for
            missing.firstOrNull { it.first >= liveFloor && it.first != open }?.let { return startRead(g, m, it.first) }
            return startRead(g, m, open)
        }
        missing.firstOrNull { it.first != open }?.let { return startRead(g, m, it.first) }
        if (caughtSince > 0 && behind(m) == 0L) {  // caught up
            val s = (android.os.SystemClock.elapsedRealtime() - caughtSince) / 1000
            Log.i("live-record", "ble caught up: $caught B in $s s")
            syncNote = say("synced", "at" to System.currentTimeMillis(), "kb" to caught / 1024)
            if (caught > 0) {
                events.app(mirrorName, "sync", "补传 ${caught / 1024} KB，用时 $s s" +
                    (if (m.had + m.before > 0) "；没上传的：服务端已有 ${m.had / 1000} s，第一次绑定之前录的 ${m.before / 1000} s" else ""),
                    fields = mapOf("kb" to caught / 1024, "had_s" to m.had / 1000, "before_s" to m.before / 1000))
                m.had = 0; m.before = 0
            }
            caught = 0; caughtSince = 0; ahead = -1
            unhold(m)
        }
    }

    private fun startRead(g: BluetoothGatt, m: Mirror, f: Long) {
        val from = m.have(f)
        data.clear()
        ctrl.removeIf { it[0] == 0x82.toByte() }
        val now = android.os.SystemClock.elapsedRealtime()
        // a short interval for it (logged by onConnectionUpdated); the recorder puts its slow one back after the last READ
        if (now - fastAt > 60_000) { g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH); fastAt = now }
        write(g, Ble.STORE, Ble.CTRL, le(ByteArray(9)).put(2).putInt(f.toInt()).putInt(from.toInt()).array())  // READ
        reading = Reading(f, from, System.currentTimeMillis())
    }

    /** The READ's DATA so far into the mirror; true when there was any. It ends at its 0x82 (the DATA came before it),
     *  at a lost notify (a hole: STOP, and the rest of it is not taken), or after 10 s without DATA. */
    private fun takeData(g: BluetoothGatt, m: Mirror): Boolean {
        val r = reading ?: return false
        var took = false
        while (true) {
            val d = data.poll() ?: break
            took = true
            r.last = System.currentTimeMillis()
            if (d.size <= 4) continue
            val had = m.have(r.f)
            m.put(r.f, le(d).getInt(0).toLong() and 0xffffffffL, d.copyOfRange(4, d.size))?.let { hole ->
                Log.i("live-record", "ble DATA hole in %08X at $hole (got ${le(d).getInt(0)}): STOP".format(r.f))
                endRead(g, m, keep = false)
                return true
            }
            caught += m.have(r.f) - had
            if (m.have(r.f) % 32768 < d.size) behind(m)
        }
        if (ctrl.any { it[0] == 0x82.toByte() } && data.isEmpty() || System.currentTimeMillis() - r.last > 10_000) finishRead(m, false)
        return took
    }

    /** The READ in flight ended before anything else goes on CTRL or TIME; what it sent so far kept (keep: false
     *  after a hole: what comes after it is not the mirror's yet). */
    private fun endRead(g: BluetoothGatt, m: Mirror, keep: Boolean = true) {
        val r = reading ?: return
        write(g, Ble.STORE, Ble.CTRL, byteArrayOf(3))  // STOP
        val until = System.currentTimeMillis() + 3000
        while (ctrl.none { it[0] == 0x82.toByte() } && System.currentTimeMillis() < until) Thread.sleep(50)
        // no end: its DATA may still come and be taken for what goes next on DATA (LOG): the link again instead
        if (ctrl.none { it[0] == 0x82.toByte() }) throw Exception("READ does not stop")
        while (keep) {
            val d = data.poll() ?: break
            if (d.size <= 4) continue
            val had = m.have(r.f)
            if (m.put(r.f, le(d).getInt(0).toLong() and 0xffffffffL, d.copyOfRange(4, d.size)) != null) break
            caught += m.have(r.f) - had
        }
        data.clear()
        finishRead(m, true)
    }

    private fun finishRead(m: Mirror, stopped: Boolean) {
        val r = reading ?: return
        reading = null
        ctrl.removeIf { it[0] == 0x82.toByte() }
        val got = m.have(r.f) - r.from
        when {
            r.f == open && !stopped -> {
                // a hole the card did not fill: without a card nothing ever will, and every LIVE packet after it found
                // the hole again and was dropped (2420 with no card, 10-07: an hour of LIVE, no piece)
                if (holeAt > m.have(r.f)) refollow = true
                holeAt = -1
                liveRead = false  // LIVE goes on from where this READ ended
            }
            got > 0 || stopped -> stalls.remove(r.f)
            (stalls[r.f] ?: 0) >= 3 -> m.noMore(r.f)?.let { was ->  // the card has no more of it
                events.app(mirrorName, "read_short", "录音设备上的文件 ${r.f.toString(16)} 连续几次没读出东西：这次先按手机已有的 ${m.have(r.f) / 1024} KB 算（列表上是 ${was / 1024} KB），再列一次文件之前不删",
                    "warn", mapOf("file" to r.f, "size" to was, "have" to m.have(r.f)))
            }
            else -> stalls[r.f] = (stalls[r.f] ?: 0) + 1
        }
        behind(m)
    }

    /** One LIVE packet into the mirror; true when LIVE has to wait for a READ: a new file (LIST says how the last one
     *  ended), a hole in the live file (a lost notify). */
    private fun takeLive(g: BluetoothGatt, m: Mirror, p: ByteArray): Boolean {
        if (p.size <= 8) return false
        val b = le(p)
        val f = b.getInt(0).toLong() and 0xffffffffL
        if (f <= abandoned) return false
        if (f > open) {
            liveFloor = open; open = f; needList = true; liveRead = true
            endRead(g, m)
        }
        val hole = m.put(f, b.getInt(4).toLong() and 0xffffffffL, p.copyOfRange(8, p.size))
        if (hole != null && f == open && noCard) {
            if (android.os.SystemClock.elapsedRealtime() > settleUntil) refollow = true
            return refollow
        }
        if (hole != null && f == open) {
            Log.i("live-record", "ble LIVE hole in %08X at $hole: READ".format(f))
            liveFloor = open; liveRead = true; holeAt = b.getInt(4).toLong() and 0xffffffffL
            endRead(g, m)
        }
        return liveRead
    }

    /** LIVE from a new file: the board starts one for a phone that subscribes, so LIVE has it from offset 0 again.
     *  What the old one lacks is lost (the board had no card for it); the caller dates the new one (boot 0 dates each
     *  file by its own 'T'). */
    private fun follow(g: BluetoothGatt) {
        abandoned = open
        liveGaps++
        settleUntil = android.os.SystemClock.elapsedRealtime() + 3000
        Log.i("live-record", "ble LIVE hole in %08X the card cannot fill (card ${hw["store"]}): a new file".format(open))
        if (liveGaps == 1) events.app(mirrorName, "live_gap", "实时音频断了一小段，录音设备上没有卡可以补，从新文件接着收", "warn")
        subscribe(g, Ble.STORE, Ble.LIVE, on = false)
        subscribe(g, Ble.STORE, Ble.LIVE)
    }

    /** Where the server's finalization waits while a backlog goes up after what is said now (prefs hold:<name>, sent
     *  with every upload): a minute before the first piece that goes ahead of it (its start, as pieces() will put
     *  it, may still move by the clock's drift). Set before that piece exists, so no upload has it without the hold. */
    private fun holdAhead(m: Mirror) {
        if (ahead < 0 || mirrorName.isEmpty() || prefs.contains("hold:$mirrorName")) return
        val at = m.nextStart(ahead) ?: return
        prefs.edit().putLong("hold:$mirrorName", at - HOLD_MARGIN_MS).apply()
        Log.i("live-record", "ble hold $mirrorName at ${at - HOLD_MARGIN_MS}: the backlog goes up after what is said now")
    }

    /** No backlog left, and none of its pieces waiting to go up: the server may finalize past the hold. The last READ's
     *  bytes are cut first, and the backlog runs up to where LIVE began, the hold plus its margin (Mirror.up). */
    private fun unhold(m: Mirror) {
        val h = prefs.getLong("hold:$mirrorName", -1)
        if (h < 0 || behind(m) > 0) return
        pieces(m)
        if (coverWait || !m.up(chunks, h + HOLD_MARGIN_MS)) return  // the closed files not cut yet
        prefs.edit().remove("hold:$mirrorName").apply()
        Log.i("live-record", "ble hold $mirrorName let go")
    }

    private val HOLD_MARGIN_MS = 60_000L  // the hold before where LIVE began: the clock's drift
    @Volatile private var mirrorName = ""  // the session's: the board's name as pieces carry it, its boot now
    private var boot = 0

    /** The mirror into dated pieces (Mirror.pieces): the live file in pieces as long as the app's slice. */
    /** The mirror into dated pieces (Mirror.pieces): of the closed files only what the server lacks, from the first bind on (coverage()). */
    private fun pieces(m: Mirror) {
        holdAhead(m)
        coverage(m)
        val n = m.pieces(chunks, undated, mirrorName, sliceS() * 100, boot, cover, coverWait)
        if (n > 0) onPiece(n)
    }
    private val coverWait get() = covering && cover?.device != mirrorName && !coverFailed  // the first answer still to come

    /** GET /api/coverage, off the link's thread (the board wants an ACK within 8 s): once a closed file is still to be
     *  cut and five minutes after the last, for the 31 days before now (the server's limit). No answer: no cover, all sent. */
    private fun coverage(m: Mirror) {
        val now = android.os.SystemClock.elapsedRealtime()
        if (covering || (coverAt > 0 && now - coverAt < 300_000) || m.files.values.none { it.closed && !it.finished }) return
        covering = true; coverAt = now
        val tag = mirrorName; val t = System.currentTimeMillis()
        Thread {
            val c = uploads?.coverage(tag, t - 31 * 86_400_000L + 60_000, t + 60_000)
            if (mirrorName != tag) { covering = false; return@Thread }  // re-bound meanwhile: not the recorder's now
            cover = c?.let { Coverage(tag, it.first, it.second) }
            if (c == null && !coverFailed) events.app(tag, "coverage", "问不到服务端已有哪些（离线，或服务端没有这个接口），照旧都上传", "warn")
            if (c != null && (coverFailed || !coverSaid)) {
                coverSaid = true
                events.app(tag, "coverage", "服务端近 31 天已有 ${c.second.size} 段：卡上录完的文件里，服务端已有的、第一次绑定之前录的都不再上传",
                    fields = mapOf("spans" to c.second.size, "first_bind" to c.first))
            }
            coverFailed = c == null
            covering = false
        }.start()
    }

    /** Files mirrored whole and uploaded: off the card (DELETE) and out of the mirror. An ACK before each: a DELETE
     *  may power the card up, several in a row may hold the loop past the board's 8 s. */
    private fun clean(g: BluetoothGatt, m: Mirror, ack: () -> Unit) {
        if (noCard) return
        val done = m.done(chunks)
        if (done.isNotEmpty() && listFull) needList = true  // room in the next LIST for files it left out
        val refused = mutableListOf<Long>(); var why = 0
        for (f in done) {
            ack()
            val r = reply(g, le(ByteArray(5)).put(4).putInt(f.toInt()).array(), 0x84) ?: break  // DELETE
            val err = r[5].toInt()
            Log.i("live-record", "ble DELETE %08X: $err".format(f))
            if (err != 0 && err != -2) { refused += f; why = err; continue }
            val other = f in m.served  // some of it the server had already: not sent again
            events.app(mirrorName, "delete", "删录音设备上的文件 ${f.toString(16)}（${m.have(f) / 1024} KB，已全部上传${if (other) "，有的服务端原来就有" else ""}）：" + if (err == 0) "删了" else "卡上已经没有",
                fields = mapOf("file" to f, "size" to m.have(f), "err" to err, "coverage" to other))
            m.drop(f)  // gone (-2: not on this card)
        }
        // once each time what is refused changes, not each minute (a card that fails refuses every file)
        if (refused.isNotEmpty()) events.appChanged(mirrorName, "delete_refused", "录音设备没删成 ${refused.size} 个已全部上传的文件（$why）：${refused.joinToString("、") { it.toString(16) }}",
            mapOf("files" to refused, "err" to why), "warn")
    }

    private val cb = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            Log.i("live-record", "ble state=$newState status=$status")
            if (g !== gatt) return
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                Thread { session(g) }.start()
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                disconnected.complete(true)
                abort(g)
                if (clearing) ctrl.offer(byteArrayOf()) // after any already queued clear reply
                if (!clearing && trial == null) {
                    auth.offer(byteArrayOf())
                    permit?.close()
                }
                g.close()
                if (gatt !== g) return  // an old link, already given up (Bluetooth turned off)
                gatt = null
                if (trial != null || clearing) {
                    if (!clearing) trial?.complete(false)
                    auth.offer(byteArrayOf())
                    return
                }
                events.disconnected(mirrorName.ifEmpty { Ble.tag(g.device.name ?: g.device.address) }, status)
                lastSeen = System.currentTimeMillis()
                // a pairing that did not finish (a dialog left alone) waits a little; unbound or kicked: no reconnecting
                val wait = if (pairingFailed) 30_000L else 0L
                pairingFailed = false
                if (on && boundEntry() != null && !isKicked())
                    main.postDelayed({ if (on) scan() }, wait)
            }
        }

        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
            if (g === gatt) mtuBytes = if (status == BluetoothGatt.GATT_SUCCESS) mtu else 23
            Log.i("live-record", "ble mtu=$mtu status=$status")
            done(BluetoothGatt.GATT_SUCCESS)
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) { if (g === gatt) done(status) }

        override fun onCharacteristicRead(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray, status: Int) { if (g === gatt) done(status, value) }

        @Deprecated("before Android 13")
        @Suppress("DEPRECATION")
        override fun onCharacteristicRead(g: BluetoothGatt, c: BluetoothGattCharacteristic, status: Int) =
            onCharacteristicRead(g, c, c.value ?: ByteArray(0), status)

        override fun onCharacteristicWrite(g: BluetoothGatt, c: BluetoothGattCharacteristic, status: Int) { if (g === gatt) done(status) }

        override fun onDescriptorWrite(g: BluetoothGatt, d: BluetoothGattDescriptor, status: Int) { if (g === gatt) done(status) }

        override fun onReadRemoteRssi(g: BluetoothGatt, rssi: Int, status: Int) { if (g === gatt) done(status, byteArrayOf(rssi.toByte())) }

        override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray) {
            if (g !== gatt || permit?.valid() != true) return
            if (c.uuid == Ble.AUTH) {
                val expected = tenantReply
                if (permit?.v2 == true && (expected == 0 || value.size !in 7..20 ||
                        value[0].toInt() != 2 || value[1].toInt() != expected || auth.size >= 3)) {
                    // ERROR or malformed indication, including during an outstanding write.
                    if (TenantCertAuth.otherOwner(value)) otherOwner = true
                    permit?.close()
                    abort(g)
                    auth.offer(byteArrayOf())
                    g.disconnect()
                } else {
                    if (expected != 0 && TenantCertAuth.lastPiece(value)) tenantReply = 0
                    auth.offer(value.copyOf())
                }
                return
            }
            if (!authorized() && !(clearing && c.uuid == Ble.CTRL)) return
            when (c.uuid) {
                Ble.LIVE -> { live.put(value); listening?.feed(value) }
                Ble.CTRL -> if (value.isNotEmpty()) {
                    if ((value[0].toInt() and 255) in 0xb0..0xff) {
                        if (commandBusy.get() && g === gatt) extensions.offer(value)
                    } else ctrl.put(value)
                }
                Ble.DATA -> data.put(value)
            }
        }

        @Deprecated("before Android 13")
        @Suppress("DEPRECATION")
        override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic) =
            onCharacteristicChanged(g, c, c.value.clone())

        /** Hidden in the SDK but called on every connection parameter update (the Nordic BLE library relies on it). */
        @Suppress("unused")
        fun onConnectionUpdated(g: BluetoothGatt, interval: Int, latency: Int, timeout: Int, status: Int) {
            Log.i("live-record", "ble connection interval=${interval * 1.25} ms latency=$latency timeout=${timeout * 10} ms status=$status")
        }
    }
}
