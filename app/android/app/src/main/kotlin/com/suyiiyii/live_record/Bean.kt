package com.suyiiyii.live_record

import java.io.IOException
import java.math.BigInteger
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlin.concurrent.thread

/** Timing is diagnostic only: storage/logging failures must not change protocol or cancellation outcomes. */
internal fun beanTiming(block: () -> Unit) { try { block() } catch (_: Exception) {} }

/*
 * The Feishu recorder bean (Anker soundcore D3200, firmware 4.92): its BLE protocol, as bytes in and bytes out (no
 * Android Bluetooth here: BeanLink.kt carries the bytes, the unit tests run BeanSync against a fake bean).
 * Ported from ws/soundcore (0BSD, Will Smidlein) and Eliqi797/open-feishu-recording-bean (MIT, Copyright (c) 2026
 * Eliqi797); see THIRD_PARTY_NOTICES.md. Not affiliated with Anker or Feishu.
 */
object Bean {
    val SERVICE: UUID = UUID.fromString("020cf5da-0000-1000-8000-00805f9b34fb")
    val WRITE: UUID = UUID.fromString("00007777-0000-1000-8000-00805f9b34fb")
    val NOTIFY: UUID = UUID.fromString("00008888-0000-1000-8000-00805f9b34fb")
    const val UNIT = 166        // a transport unit: seq u32 LE, flags, 160 B of encrypted Opus, a pad byte
    const val FRAME_MS = 20L    // the Opus packet in a unit: 20 ms of 16 kHz stereo, 160 B (64 kbps CBR)
    const val PIECE_UNITS = 3000  // a backlog piece: 60 s
    const val MAX_SEQ = 429_496_729L  // seq × 10 still fits the counter's 32 bits

    /** The commands a bean is sent: its info (01/01), its clock (01/A6), the key exchange (2E/01), its files (1A/0E),
     *  a file's audio (1A/07); a delete (1A/10, DELETE) only of a file the server has whole (delete()); and the start of
     *  a recording (18/82 01, START: start()), its pause (02) only when the person asks for one (BeanSync.pause(), SU-776),
     *  never its stop (00); its Wi-Fi hotspot on (1A/05) and off
     *  (1A/02, HOTSPOT) only while the fast transfer asks for them (BeanSync.hotspot). Nothing that binds or unbinds
     *  (0B/xx), resets, updates firmware (FF/xx, and never the OTA service) or reads device logs. */
    val SENDS = setOf(0x0101, 0x01A6, 0x2E01, 0x1A0E, 0x1A07)
    val HOTSPOT = setOf(0x1A05, 0x1A02)
    const val DELETE = 0x1A10
    const val START = 0x1882

    /** A fast transfer's failure, `note` the device page's code for it (BeanSync.wifiNote). */
    class Fail(why: String, val note: String) : IOException(why)

    fun isBean(name: String?) = name != null && Regex("D3200-[0-9A-F]{4}").matches(name)

    /** A bean's name from its advertisement's manufacturer data (company id and payload, as the SDK reads them: one
     *  buffer, the bean's MAC first): the address it advertises from changes, its MAC does not. */
    fun name(company: Int, payload: ByteArray): String? {
        val b = byteArrayOf(company.toByte(), (company shr 8).toByte()) + payload
        return if (b.size < 6) null else "D3200-%02X%02X".format(b[4], b[5])
    }

    /** The advertisement's flags byte (bit 7: bound to a Feishu account), -1 without one. */
    fun flags(company: Int, payload: ByteArray): Int = payload.getOrNull(4)?.toInt()?.and(255) ?: -1

    //
    // Frames: phone to bean 08 EE 00 00 00 type id len16 payload sum8, bean to phone 09 FF 00 00 status type id len16
    // payload sum8; len counts the whole frame, sum8 every byte before it
    //

    class Frame(val type: Int, val id: Int, val status: Int, val payload: ByteArray) {
        val cmd get() = type shl 8 or id
        /** Answered as done: status 1 (device commands), else its low nibble 1. */
        val ok get() = if (type == 0x01) status == 1 else status and 0x0F == 1
    }

    fun frame(type: Int, id: Int, payload: ByteArray = ByteArray(0)): ByteArray {
        require(type shl 8 or id in SENDS) { "%02X/%02X is never sent to a bean".format(type, id) }
        return build(type, id, payload)
    }

    private fun build(type: Int, id: Int, payload: ByteArray): ByteArray {
        val n = payload.size + 10
        val b = byteArrayOf(0x08, 0xEE.toByte(), 0, 0, 0, type.toByte(), id.toByte(), n.toByte(), (n shr 8).toByte()) + payload
        return b + sum(b, 0, b.size)
    }

    /** A frame on its way to the radio is one of SENDS, the delete of a file in `confirmed`, or the start: checked again
     *  right before the write (BeanSync.send, BeanLink.write). `wifi`: over the hotspot's WebSocket, where Feishu's SDK
     *  also sends a file's 1A/0A answered (01) and ends a 1A/07 with 0x1B, no sum (wifiTransfer, wifiDone): those two
     *  there only, never over BLE. */
    fun allowed(f: ByteArray, confirmed: Set<Long> = emptySet(), hotspot: Boolean = false, wifi: Boolean = false, stop: Boolean = false,
                pause: Boolean = false): Boolean {
        if (f.size < 10 || f[0] != 0x08.toByte() || f[1] != 0xEE.toByte()) return false
        val c = (f[5].toInt() and 255) shl 8 or (f[6].toInt() and 255)
        val ok = c in SENDS || hotspot && c in HOTSPOT || c == DELETE && f.size == 14 && u32(f, 9) in confirmed ||
            c == START && f.size == 11 && f[9] == 1.toByte() || wifi && c == 0x1A0A && f.size == 11 && f[9] == 1.toByte() ||
            stop && c == START && f.size == 11 && f[9] == 0.toByte() ||  // the debug interface's stop (BeanSync.debug(), SU-710)
            pause && c == START && f.size == 11 && f[9] == 2.toByte()  // the person's 暂停 (BeanSync.pause(), SU-776)
        val tail = f.last() == sum(f, 0, f.size - 1) || wifi && c == 0x1A07 && f.size == 18 && f[17] == 0x1B.toByte()
        return ok && u16(f, 7) == f.size && tail
    }

    private fun sum(b: ByteArray, from: Int, to: Int): Byte {
        var s = 0
        for (i in from until to) s += b[i]
        return s.toByte()
    }

    fun info() = frame(0x01, 0x01)
    /** The bean's clock: unix seconds and the time zone's hours; its file ids are its clock as each file began. */
    fun clock(unixS: Long, tzHours: Int) = frame(0x01, 0xA6, le32(unixS) + tzHours.toByte())
    fun hello(publicKey: ByteArray) = frame(0x2E, 0x01, publicKey)
    fun list(page: Int) = frame(0x1A, 0x0E, u16le(page))
    /** A file's audio from `offset` bytes on (whole units); realtime: the file being recorded, as it is. */
    fun transfer(file: Long, offset: Long, realtime: Boolean) = frame(0x1A, 0x07, le32(offset) + le32(file) + (if (realtime) 1 else 0).toByte())
    /** Over the hotspot's WebSocket (ws/soundcore wifi.rs): a file's audio from `offset` bytes on, no realtime flag, its
     *  last byte 0x1B where the sum would be (Feishu's SDK, ws/soundcore's wifi_file_header, Eliqi797). */
    fun wifiTransfer(file: Long, offset: Long) = frame(0x1A, 0x07, le32(offset) + le32(file)).also { it[it.size - 1] = 0x1B }
    /** A file's 1A/0A answered, over the hotspot's WebSocket only (Feishu's SDK: on a file read whole, 600 ms before the next). */
    fun wifiDone() = build(0x1A, 0x0A, byteArrayOf(1))
    /** The hotspot on, by a name it has not had (a repeated one gets an empty answer and no hotspot): its answer is its
     *  address, IPv4 reversed and the port LE; off. Sent only while BeanSync.hotspot (allowed()). */
    fun wifiOn(ssid: String, password: String): ByteArray {
        val s = ssid.toByteArray(); val p = password.toByteArray()
        return build(0x1A, 0x05, byteArrayOf(s.size.toByte()) + s + p.size.toByte() + p)
    }
    fun wifiOff() = build(0x1A, 0x02, ByteArray(0))
    /** A 1A/05 answer's address, a.b.c.d:port; null: no hotspot. */
    fun endpoint(p: ByteArray): String? = if (p.size < 6) null else "${p[3].toInt() and 255}.${p[2].toInt() and 255}.${p[1].toInt() and 255}.${p[0].toInt() and 255}:${u16(p, 4)}"
    /** Deletes a file on the bean: only one in `confirmed`, the files the server has whole (BeanSync.deletable). */
    fun delete(file: Long, confirmed: Set<Long>): ByteArray {
        require(file in confirmed) { "file $file is not whole on the server: never deleted" }
        return build(0x1A, 0x10, le32(file))
    }
    /** Starts recording, as a press of the button does when the bean is idle, but silently (10-25: no vibration). */
    fun start() = build(0x18, 0x82, byteArrayOf(1))
    /** Stops recording (18/82 00): only an agent's ask through the debug interface (BeanSync.debug()), never the sync's own. */
    fun stop() = build(0x18, 0x82, byteArrayOf(0))
    /** Pauses recording (18/82 02), as the button does: only the person's 暂停 (BeanSync.pause()); start() goes on. */
    fun pause() = build(0x18, 0x82, byteArrayOf(2))

    /** Frames out of notifications: one may span several, junk before one is skipped, as is a frame whose sum is off. */
    class Reader {
        private var buf = ByteArray(0)
        fun push(b: ByteArray): List<Frame> {
            buf += b
            val out = mutableListOf<Frame>()
            var i = 0
            while (buf.size - i >= 10) {
                val n = u16(buf, i + 7)
                if (buf[i] != 0x09.toByte() || buf[i + 1] != 0xFF.toByte() || buf[i + 2] != 0.toByte() || buf[i + 3] != 0.toByte() || n < 10) { i++; continue }
                if (buf.size - i < n) break
                if (sum(buf, i, i + n - 1) != buf[i + n - 1]) { i++; continue }
                out += Frame(buf[i + 5].toInt() and 255, buf[i + 6].toInt() and 255, buf[i + 4].toInt() and 255, buf.copyOfRange(i + 9, i + n - 1))
                i += n
            }
            buf = buf.copyOfRange(i, buf.size)
            return out
        }
    }

    //
    // Keys: P-256 ECDH, the session key by HKDF-SHA256 (salt and info 01 02 03), each file's key wrapped in it (AES-CTR)
    //

    fun keys(): KeyPair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()

    /** An uncompressed P-256 point: 04, X, Y. */
    fun pub(k: ECPublicKey): ByteArray = byteArrayOf(4) + fixed(k.w.affineX) + fixed(k.w.affineY)
    private fun fixed(n: BigInteger) = n.toByteArray().takeLast(32).toByteArray().let { ByteArray(32 - it.size) + it }

    fun point(b: ByteArray, like: ECPublicKey): ECPublicKey {
        require(b.size >= 65 && b[0] == 4.toByte()) { "not a P-256 point" }
        return KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(ECPoint(BigInteger(1, b.copyOfRange(1, 33)),
            BigInteger(1, b.copyOfRange(33, 65))), like.params)) as ECPublicKey
    }

    fun shared(mine: KeyPair, theirs: ECPublicKey): ByteArray =
        KeyAgreement.getInstance("ECDH").apply { init(mine.private); doPhase(theirs, true) }.generateSecret()

    /** The session key from the bean's answer to hello: its public key (65 B) and the secret it got (32 B), ours too. */
    fun session(mine: KeyPair, reply: ByteArray): ByteArray {
        require(reply.size >= 97) { "key exchange answer of ${reply.size} B" }
        val s = shared(mine, point(reply, mine.public as ECPublicKey))
        require(MessageDigest.isEqual(s, reply.copyOfRange(65, 97))) { "the bean's shared secret is not ours" }
        return hkdf(s)
    }

    fun hkdf(shared: ByteArray): ByteArray = hmac(hmac(byteArrayOf(1, 2, 3), shared), byteArrayOf(1, 2, 3, 1))
    private fun hmac(key: ByteArray, v: ByteArray) = Mac.getInstance("HmacSHA256").run { init(SecretKeySpec(key, "HmacSHA256")); doFinal(v) }

    fun ctr(key: ByteArray, iv: ByteArray, b: ByteArray): ByteArray =
        Cipher.getInstance("AES/CTR/NoPadding").run { init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), IvParameterSpec(iv)); doFinal(b) }

    private val MAGIC = "soundcored3200".toByteArray()

    /** A file's audio key: unwrapped with the session key, behind a fixed text. */
    fun fileKey(session: ByteArray, sessionNonce: ByteArray, wrapped: ByteArray): ByteArray {
        val k = ctr(session, sessionNonce, wrapped)
        require(k.size == MAGIC.size + 32 && k.copyOfRange(0, MAGIC.size).contentEquals(MAGIC)) { "the file key does not unwrap" }
        return k.copyOfRange(MAGIC.size, k.size)
    }

    /** A unit's counter: the file's nonce (12 B), then seq × 10 (each unit is ten AES blocks). */
    fun iv(nonce: ByteArray, seq: Long): ByteArray {
        require(seq in 0..MAX_SEQ) { "unit $seq out of range" }
        return nonce.copyOf(12) + ByteBuffer.allocate(4).putInt((seq * 10).toInt()).array()
    }

    //
    // What the bean says
    //

    /** A 1A/07 answer: the file, its bytes (0xFFFFFFFF: still recording), its nonce, its key (none when code is not 0:
     *  1 no such file, 2 the bean could not read it, 3 nothing left from that offset). */
    class Header(val file: Long, val size: Long, val nonce: ByteArray, val code: Int, val key: ByteArray?)

    fun header(session: ByteArray, p: ByteArray): Header {
        require(p.size >= 87) { "file header of ${p.size} B" }
        val code = p[86].toInt() and 255
        val key = if (code == 0 || code == 255) fileKey(session, p.copyOfRange(70, 86), p.copyOfRange(24, 70)) else null
        return Header(u32(p, 0), u32(p, 4), p.copyOfRange(8, 24), if (code == 255) 0 else code, key)
    }

    /** flags: 0x01 a double-tap mark, 0x02 the file's first unit, 0x04 its last. */
    class Slice(val seq: Long, val flags: Int, val data: ByteArray)

    fun slices(p: ByteArray): List<Slice> {
        require(p.size % UNIT == 0) { "audio of ${p.size} B is not whole units" }
        return (p.indices step UNIT).map { Slice(u32(p, it), p[it + 4].toInt() and 255, p.copyOfRange(it + 5, it + 165)) }
    }

    fun opus(key: ByteArray, nonce: ByteArray, s: Slice) = ctr(key, iv(nonce, s.seq), s.data)

    /** The bean's hotspots and BLE sessions since recording (the bean link) started (stopping the recording and starting
     *  it again clears them), the round before's end, and the phone's heat and power saver (Io.heat(): Android's names,
     *  none to shutdown; iOS's differ) (SU-722), as on iOS (Bean.swift): for /state (BeanSync.snap()), bean_wifi_hotspot
     *  and each socket's bean_wifi_socket (`atJoin`), to see where a run of stopped reads began. Monotonic ms are
     *  Io.monotonicNow()'s (elapsedRealtime(): on while the phone sleeps). The bean's own uptime is in none of 01/01's
     *  named fields nor its pushes; its bytes 56-57 and from 62 on nobody upstream has named: the debug server shows the
     *  latest 01/01 (`infoRaw`). */
    class Timeline {
        var bleSessions = 0; var bleAt = 0L  // sessions; the latest's start (ble_ms runs on after the bean drops BLE for its hotspot)
        var opens = 0; var on = false; var unclosed = false  // unclosed: opened again with no close seen (1A/02 unanswered): no gap
        var openedAt: Long? = null; var closedAt: Long? = null; var closedMono: Long? = null  // wall clock, and the close's monotonic
        var gapMs: Long? = null  // the latest open after the close before it
        var lastEnd: String? = null; var lastWhy: String? = null  // the round before's: all, part, fail; and why it ended
        var infoRaw: String? = null; var infoAt: Long? = null  // the debug server's only (never a log's): the latest 01/01 payload, and when

        fun connected(mono: Long) { bleSessions++; bleAt = mono }
        fun opened(mono: Long, wall: Long) { unclosed = on; gapMs = if (on) null else closedMono?.let { mono - it }; opens++; on = true; openedAt = wall }
        /** The phone left it or the bean said it off (1A/02): the first of them, once an open. */
        fun closed(mono: Long, wall: Long) { if (!on) return; on = false; closedMono = mono; closedAt = wall }
        fun ended(end: String, why: String) { lastEnd = end; lastWhy = why }
        /** `phone`: Io.heat(), its thermal and low_power taken (null without them). */
        fun fields(mono: Long, phone: Map<String, Any?>): Map<String, Any?> = mapOf(
            "ble_sessions" to bleSessions, "ble_ms" to (if (bleSessions > 0) mono - bleAt else null), "hotspot_opens" to opens, "hotspot_on" to on,
            "hotspot_opened_at" to openedAt, "hotspot_closed_at" to closedAt, "hotspot_gap_ms" to gapMs, "hotspot_unclosed" to unclosed,
            "last_read" to lastEnd, "last_read_why" to lastWhy, "thermal" to phone["thermal"], "low_power" to phone["low_power"])

        companion object {
            /** The fields as they were when the socket's hotspot was joined (BeanWifi's bean_wifi_socket). */
            @Volatile var atJoin: Map<String, Any?> = emptyMap()
        }
    }

    /** 01/01: battery (a level 0-9, or a percent above), charging, firmware, card, the case, recording now. */
    fun info(p: ByteArray): Map<String, Any?> {
        require(p.size >= 45) { "device info of ${p.size} B" }
        return mapOf("model" to "D3200", "battery" to pct(p[1]), "charge" to if (p[2] == 1.toByte()) "charging" else "battery",
            "fw" to ascii(p, 3, 8), "total_kb" to u32(p, 24), "free_kb" to u32(p, 28), "case_battery" to pct(p[38]),
            "case_charging" to (p[32] == 1.toByte()), "recording" to (p.getOrNull(50) == 1.toByte()))
    }

    fun serial(p: ByteArray) = ascii(p, 8, 24).lowercase()
    fun pct(b: Byte) = (b.toInt() and 255).let { if (it <= 9) (it + 1) * 10 else minOf(it, 100) }
    private fun ascii(p: ByteArray, from: Int, to: Int) = String(p, from, to - from, Charsets.US_ASCII).trimEnd('\u0000', ' ')

    /** 1A/0E, a page of the bean's files: (id, ms) each, and the file being recorded (0: none). */
    class Listing(val files: List<Pair<Long, Long>>, val open: Long)

    fun listing(p: ByteArray): Listing {
        if (p.isEmpty()) return Listing(emptyList(), 0)
        val n = u16(p, 0)
        require(p.size >= 2 + n * 8 + 4) { "file list of ${p.size} B for $n files" }
        return Listing((0 until n).map { u32(p, 2 + it * 8) to u32(p, 6 + it * 8) }, u32(p, 2 + n * 8))
    }

    fun u32(b: ByteArray, i: Int) = ByteBuffer.wrap(b, i, 4).order(ByteOrder.LITTLE_ENDIAN).int.toLong() and 0xFFFFFFFFL
    fun u16(b: ByteArray, i: Int) = (b[i].toInt() and 255) or ((b[i + 1].toInt() and 255) shl 8)
    fun le32(v: Long) = ByteArray(4) { (v ushr (8 * it)).toByte() }
    fun u16le(v: Int) = byteArrayOf(v.toByte(), (v shr 8).toByte())
    fun hex(b: ByteArray) = b.toHexString()
    /** Hex text as bytes (a request sent over Wi-Fi); empty where it is not hex. */
    fun unhex(m: ByteArray): ByteArray {
        if (m.size % 2 != 0) return ByteArray(0)
        val out = ByteArray(m.size / 2)
        for (i in out.indices) out[i] = String(m, i * 2, 2, Charsets.US_ASCII).toIntOrNull(16)?.toByte() ?: return ByteArray(0)
        return out
    }
    /** The bean frames a WebSocket message holds, for the frame log (BeanDebug.frame): the first one's command (1A08),
     *  and the first and last units of those with audio (1A08, 1A12); null where there are none. */
    fun peek(m: ByteArray): Triple<String?, Long?, Long?> {
        var i = 0; var cmd: String? = null; var first: Long? = null; var last: Long? = null
        while (m.size - i >= 10 && (m[i] == 0x09.toByte() && m[i + 1] == 0xFF.toByte() || m[i] == 0x08.toByte() && m[i + 1] == 0xEE.toByte())) {
            val n = u16(m, i + 7); val c = "%02X%02X".format(m[i + 5], m[i + 6])
            if (n < 10 || i + n > m.size) break
            if (cmd == null) cmd = c
            if ((c == "1A08" || c == "1A12") && n - 10 >= UNIT && (n - 10) % UNIT == 0) {
                if (first == null) first = u32(m, i + 9)
                last = u32(m, i + n - 1 - UNIT)
            }
            i += n
        }
        return Triple(cmd, first, last)
    }
}

/**
 * One bean, session after session (BeanLink connects, then calls session()): the key exchange, its info and clock, its
 * files, its start when idle (start(), once a connection), then one transfer at a time, as the bean allows no more
 * and cannot be stopped mid-file: the file being recorded, from where the phone lacks it on to live (plan()), else the
 * oldest file this phone lacks units of (the backlog, files begun since its first bind: `since`, the server's by cover()). Units go
 * into dated Ogg pieces in `chunks` (the Uploader's queue).
 *
 * Per file (`state`, JSON, kept after every piece): when its unit 0 was on the phone's clock (its anchor: the file id,
 * the bean's clock as it began, set at each connect; the phone's own clock when the file is first met by a realtime=1
 * read and the two agree within seconds), the anchors it was dated by anew while live (reanchor(): the bean's units do
 * not keep the phone's time) and which units are in pieces already. A unit's time is the anchor in force at its seq +
 * seq × 20 ms; a transfer after a drop starts at the first unit missing (its byte offset), units had already are dropped, a
 * hole is asked for again (three times); when a long stretch the phone has follows it, the session ends once the hole is in and the
 * next hole is asked for from its own offset (rest()), not by taking that stretch again. A pause inside a file dates
 * what follows it early until the next anchor (the app never pauses the bean): logged as bean_gap_time. Live transfers never hold
 * finals; closed files are fetched only after recording stops. The end of the last recording goes to the server once
 * its pieces are up. A file the server has whole is then deleted on the
 * bean (prune()); nothing else is.
 */
/** The app's debug interface (SU-710, app/lib/debug_server.dart), as on iOS (Bean.swift): what an agent on a computer
 *  asks of the bean's session (a read from a unit of a file, the recording on or off, a delete: BeanSync.debug(); the
 *  fast transfer stopped) and the knobs it turns, from the main thread; the session's thread takes them. All of it while
 *  the interface is open: reset() when it closes, so nothing of it outlives the debugging. */
object BeanDebug {
    private val asks = ArrayDeque<Map<String, Any?>>()
    @Volatile var on = false  // BeanSync.snap() keeps `snapshot` for /state while it is
    @Volatile var snapshot: Map<String, Any?> = emptyMap()
    @Volatile var stopWifi = false  // the fast transfer under way ends (wifiLoop())
    @Volatile var stallMs = 10_000L  // over Wi-Fi no unit this long after some came: the read stopped (wifiLoop())
    @Volatile var reopens = BeanSync.WIFI_REOPENS  // new hotspots after such stops since the tap
    @Volatile var autoStart = true  // the bean started when nobody stopped it (BeanSync.start())
    @Volatile var keepalive = true  // BeanWifi's UDP keep-alive (iOS has none since 12-10)
    @Volatile var maxKbps = 0  // over Wi-Fi the socket read no faster than this, KB/s as bean_wifi_progress says; 0: as it comes
    @Volatile var reasks = 0  // a debug read stalled over Wi-Fi: asked again on the same socket from the next unit, this often
    /** Over Wi-Fi no unit this long (0: never; none yet or none since a new socket: 8 s at least): the socket closed and a
     *  new one on the same hotspot, from the next unit, up to `reconnects` times a hotspot; before reasks and the stall
     *  (wifiLoop()), so only below stall_s. On by default (SU-758): any read, not only the debug interface's.
     *  (ecn and ack_stretch are iOS's only: debug_server.dart refuses them here.) */
    @Volatile var reconnectMs = 3000L
    @Volatile var reconnects = 3
    @Volatile var frameLog = false  // each WebSocket frame kept (frame()), the latest FRAME_CAP
    const val FRAME_CAP = 5000
    private val frames = ArrayDeque<Map<String, Any?>>()
    private var dropped = 0
    /** The bean's files left on it, whatever the server has (prune(): each said once, in `keptSaid`), so a test reads
     *  one again and again; /bean/delete still deletes. */
    @Volatile var keepFiles = false
    private val keptSaid = mutableSetOf<Long>()
    @Volatile var readGapMs = 0  // the next socket read at least this long after the one before (hold())
    /** The wire log (GET /bean/wire, as iOS's): each WebSocket frame's head, the TLS agreed, the TCP every 100 ms; the
     *  latest WIRE_CAP, emptied as a /bean/read begins. (The TLS and TCP knobs are iOS's: debug_server.dart refuses them.) */
    @Volatile var wireLog = false
    const val WIRE_CAP = 20_000
    const val WIRE_HEAD = 32
    const val WIRE_DROP = 2000  // a tenth at once once full, as on iOS
    val TLS_KEYS = listOf("min", "max", "ciphers", "alpn", "version", "cipher", "alpn_got")
    val TCP_KEYS = listOf("win_ms", "rx_app", "rx_stack", "rx_tcp", "rx_dup", "rx_ooo", "retx", "srtt_ms", "rcv_avail", "rcvbuf", "udp_ok", "udp_fail")
    private val wire = ArrayDeque<Map<String, Any?>>()
    private var wireDropped = 0

    @Synchronized fun ask(a: Map<String, Any?>) { asks.addLast(a) }
    @Synchronized fun peek(): Map<String, Any?>? = asks.firstOrNull()
    @Synchronized fun pop() { asks.removeFirstOrNull() }
    @Synchronized fun queued() = asks.size
    fun flags() = mapOf("stall_s" to stallMs / 1000, "reopens" to reopens, "auto_start" to autoStart, "keepalive" to keepalive,
        "max_kbps" to maxKbps, "reasks" to reasks, "reconnect_s" to reconnectMs / 1000, "reconnects" to reconnects, "frame_log" to frameLog,
        "keep_files" to keepFiles,
        "read_gap_ms" to readGapMs, "wire_log" to wireLog)
    /** What a socket was opened with (bean_wifi_socket): each knob it reads, as it was. */
    fun socketFlags() = mapOf("keepalive" to keepalive, "read_gap_ms" to readGapMs, "max_kbps" to maxKbps, "frame_log" to frameLog, "wire_log" to wireLog)
    /** What /flags sets (debug_server.dart says which and their ranges): the knobs as they are now. */
    fun set(f: Map<*, *>): Map<String, Any?> {
        (f["stall_s"] as? Int)?.let { stallMs = maxOf(1L, it.toLong()) * 1000 }
        (f["reopens"] as? Int)?.let { reopens = maxOf(0, it) }
        (f["auto_start"] as? Boolean)?.let { autoStart = it }
        (f["keepalive"] as? Boolean)?.let { keepalive = it }
        (f["max_kbps"] as? Int)?.let { maxKbps = maxOf(0, it) }
        (f["reasks"] as? Int)?.let { reasks = maxOf(0, it) }
        (f["reconnect_s"] as? Int)?.let { reconnectMs = maxOf(0, it) * 1000L }
        (f["reconnects"] as? Int)?.let { reconnects = maxOf(0, it) }
        (f["frame_log"] as? Boolean)?.let { if (it && !frameLog) clearFrames(); frameLog = it }
        (f["keep_files"] as? Boolean)?.let { keepFiles = it }
        (f["read_gap_ms"] as? Int)?.let { readGapMs = maxOf(0, it) }
        (f["wire_log"] as? Boolean)?.let { if (it && !wireLog) clearWire(); wireLog = it }
        return flags()
    }
    /** A WebSocket frame (`ms`: monotonic, `dir`: in or out, `op`: binary, text, ping, pong, close) while frame_log is on:
     *  its length, and the bean frames in it (Bean.peek). The oldest goes once there are FRAME_CAP. */
    fun frame(ms: Long, dir: String, op: String, m: ByteArray) {
        if (!frameLog) return
        val (cmd, first, last) = Bean.peek(if (op == "text") Bean.unhex(m) else m)
        val f = mapOf("ms" to ms, "dir" to dir, "op" to op, "len" to m.size, "cmd" to cmd, "first" to first, "last" to last)
        synchronized(this) { frames.addLast(f); if (frames.size > FRAME_CAP) { frames.removeFirst(); dropped++ } }
    }
    /** The frames kept so far gone: frame_log turned on, a debug read begun (BeanSync.debug()), so none of before mixes in. */
    @Synchronized fun clearFrames() { frames.clear(); dropped = 0 }
    /** Whether file `id`, left on the bean by keep_files, is said for the first time since the interface opened. */
    @Synchronized fun firstKept(id: Long) = keptSaid.add(id)
    /** A WebSocket frame for the wire log: its opcode, FIN and mask bit (null: not known), its length (null: not known)
     *  and its first WIRE_HEAD bytes as hex, unmasked. */
    fun wireFrame(ms: Long, dir: String, op: String, fin: Boolean?, masked: Boolean?, m: ByteArray?) {
        if (!wireLog) return
        wired(mapOf("t" to "frame", "ms" to ms, "dir" to dir, "op" to op, "fin" to fin, "masked" to masked, "len" to m?.size,
            "head" to m?.let { Bean.hex(it.copyOf(minOf(it.size, WIRE_HEAD))) }))
    }
    /** The TLS a socket asked for and agreed on (TLS_KEYS; null: not known). */
    fun wireTls(ms: Long, got: Map<String, Any?>) = wired(mapOf("t" to "tls", "ms" to ms) + TLS_KEYS.associateWith { got[it] })
    /** The TCP over the last win_ms (TCP_KEYS; null: not known). */
    fun wireTcp(ms: Long, got: Map<String, Any?>) = wired(mapOf("t" to "tcp", "ms" to ms) + TCP_KEYS.associateWith { got[it] })
    private fun wired(e: Map<String, Any?>) {
        if (!wireLog) return
        synchronized(this) { wire.addLast(e); if (wire.size > WIRE_CAP) { repeat(WIRE_DROP) { wire.removeFirst() }; wireDropped += WIRE_DROP } }
    }
    /** GET /bean/wire: the events kept, oldest first, and how many went for room. */
    @Synchronized fun wireKept() = mapOf("platform" to "android", "events" to wire.toList(), "dropped" to wireDropped)
    /** The wire log emptied: a debug read begun (BeanSync.debug()), so none of before mixes in. */
    @Synchronized fun clearWire() { wire.clear(); wireDropped = 0 }
    /** GET /bean/frames: those kept, oldest first, and how many went for room. */
    @Synchronized fun framesKept() = mapOf("frames" to frames.toList(), "dropped" to dropped)
    /** How long the next socket read still waits, a message of `size` bytes having come and `ms` gone since the read
     *  before it: max_kbps's pace for that message alone (0: none), so a pace set mid-way, a pause or the knob off take
     *  effect at the next message. Waited HOLD_PIECE at a time, each asking anew. */
    fun hold(size: Long, ms: Long) = maxOf(0L, (if (maxKbps > 0) size * 1000 / (maxKbps * 1024L) else 0L) - ms, readGapMs - ms)  // read_gap_ms too
    const val HOLD_PIECE = 200L
    /** The fast transfer under way stopped (POST /bean/wifi {on: false}): only one whose step on the device page
     *  (BeanSync.wifiStep) says it is under way; whether there was one. */
    fun halt(step: String?): Boolean {
        val under = step in listOf("hotspot", "join", "socket", "transfer")
        if (under) stopWifi = true
        return under
    }
    fun reset() {
        synchronized(this) { asks.clear(); frames.clear(); dropped = 0; keptSaid.clear(); wire.clear(); wireDropped = 0 }
        snapshot = emptyMap(); stopWifi = false; stallMs = 10_000L; reopens = BeanSync.WIFI_REOPENS; autoStart = true; keepalive = true; maxKbps = 0; reasks = 0
        reconnectMs = 3000L; reconnects = 3; frameLog = false; keepFiles = false; readGapMs = 0; wireLog = false
    }
}
