package com.suyiiyii.live_record

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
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
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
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
    fun hex(b: ByteArray) = b.joinToString("") { "%02x".format(it) }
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

class BeanSync(private val tag: String, private val stateFile: File, private val chunks: File, private val io: Io) {
    interface Io {
        fun send(frame: ByteArray)
        /** The next notification, null after `ms` without one; throws once the link is gone. */
        fun receive(ms: Long): ByteArray?
        fun now(): Long
        fun monotonicNow(): Long = System.nanoTime() / 1_000_000
        /** Units in a piece while recording live: the app's slice. */
        fun liveUnits(): Int
        /** The live page is open: the latest upload's answer said so (slice.watched) and is under a minute old. */
        fun watched(): Boolean
        fun log(kind: String, text: String, level: String? = null, fields: Map<String, Any?> = emptyMap(), at: Long? = null)
        fun report(hw: Map<String, Any?>)
        /** prefs hold:<tag>, sent with every upload while set (Uploader); null: let go. */
        fun hold(at: Long?)
        fun held(): Long?
        /** prefs live:<tag>: where the latest live transfer began; the Uploader sends its pieces from there on ahead of
         *  a backlog (what is said now first), the server not asked to wait (no hold: older audio after its finals goes late). */
        fun liveFrom(at: Long)
        /** The bean's last recording ended at `at` (wall ms) and all of it is up: the server is told (BeanLink: kept in the
         *  prefs until it takes it). */
        fun end(at: Long)
        fun piece()
        /** Starts of this bean's pieces the server could not decode (Uploader.answer BAD_AUDIO): their files stay on the bean. */
        fun refused(): Set<Long>
        /** A debug capture of the session (off unless asked for: BeanLink). */
        fun trace(what: String, v: Map<String, Any?>) {}
        /** The phone's side of a slow link, for bean_lag and too_slow (diag()): its audio route, a call, power, front. */
        fun phoneState(): Map<String, Any?> = emptyMap()
        /** Just its heat and power saver (DeviceLog.heat()), cheap: for Timeline, each second in /state. */
        fun heat(): Map<String, Any?> = emptyMap()
        /** The fast transfer was asked for (once: reading it clears it). */
        fun wifiAsked(): Boolean = false
        /** The person's 暂停 (seconds; 0: go on now), once: reading it clears it (BeanSync.pause()). */
        fun pauseAsked(): Int? = null
        /** prefs pause:<tag>: when the person's pause ends (0: none), across a kill. */
        fun pauseKeep(until: Long) {}
        fun pauseKept(): Long = 0L
        /** prefs wifiOpen:<tag>, a hotspot asked for (the next session sends 1A/02), and wifiAt:<tag>, when the fast
         *  transfer under way began (0: none): across the app being killed; unbinding forgets the second. */
        fun wifiKeep(open: Boolean, fastAt: Long) {}
        fun wifiKept(): Pair<Boolean, Long> = false to 0L
        /** Joins the bean's hotspot and opens its WebSocket (`endpoint`: the 1A/05 answer); send and receive go over it
         *  then, until wifiLeave() (FINISH, the hotspot left). */
        fun wifiJoin(ssid: String, password: String, endpoint: ByteArray): Unit = throw Exception("no Wi-Fi")
        fun wifiLeave() {}
        /** reconnect_s (SU-722): the WebSocket closed and a new one on the same hotspot, within about 5 s, or it throws. */
        fun wifiReconnect(): Unit = throw Exception("no Wi-Fi")
        /** GET /api/coverage for this bean over [since, until) (unix ms): its first bind and the spans [from, to) of its
         *  audio the server has; null without an answer (offline, an older server's 404): nothing is skipped or deleted by it. */
        fun coverage(since: Long, until: Long): Pair<Long, List<LongArray>>? = null
        /** Runs `work` off the session's thread (coverage(): up to 10 s a request, the link's thread not held by it). */
        fun detach(work: () -> Unit) { thread(isDaemon = true) { work() } }
    }

    /** anchors: (seq, anchor), from that unit on the file is dated by that anchor instead (step()), in order. */
    class F(var anchor: Long, val have: MutableList<LongArray> = mutableListOf(), var total: Long = -1, var tries: Int = 0,
            var wait: Long = 0, val anchors: MutableList<LongArray> = mutableListOf()) {  // wait: not read before (tried())
        /** A unit's time on the phone's clock: by the anchor in force at its seq. */
        fun at(seq: Long) = (anchors.lastOrNull { it[0] <= seq }?.get(1) ?: anchor) + seq * Bean.FRAME_MS
        val latest get() = anchors.lastOrNull()?.get(1) ?: anchor
        var wifiTries = 0  // over Wi-Fi in this fast transfer (wifi()), not saved: BLE keeps all of `tries` (tried())
        var fromStart = false  // its length unknown, the unit before the phone's end refused: asked from unit 0 (header())
        var raw: List<LongArray> = emptyList()  // the units the server's spans hold, their margins too (cover()); not saved
        var pausedMs = 0L  // paused this long while recorded, the anchor not past it yet (edge()); not saved
        var empty = 0  // reads of it in a row that brought no unit (unreadable()), saved: a relaunch goes on counting
        var busy = 0  // code 4s in a row to its BLE reads (header()); not saved
    }

    /** live: the file being recorded (pieces of the app's slice, the stall guard); realtime: the wire's flag (plan());
     *  watched: begun for the live page (tail_short, live_now): ended when the page closes or opens (loop()). */
    private class Xfer(val file: Long, val live: Boolean, val from: Long, val realtime: Boolean = false, val watched: Boolean = false) {
        /** The debug interface's read (debugXfer()): from its unit whatever the phone or the server has, to its `until`;
         *  no try counted. keep false: its units counted only, nothing written, so nothing uploaded */
        var debug = false
        var keep = true
        var rekey = false  // asked again after a stall (BeanDebug.reasks): its answer's header taken again
        var reconnected = 0L  // a new socket's ask went then (wifiLoop()), no unit since: the first says bean_wifi_resumed
        var until = -1L  // the phone has the rest of the file from here: the link goes once this unit is in (rest())
        var cut = false
        var key: ByteArray? = null
        var nonce = ByteArray(16)
        var first = -1L
        var last = -1L
        var units = 0
        var dupes = 0
        var again = 0  // units the bean sent again in this transfer (seq ≤ the highest before: 12-13 one frame ~1750 times)
        /** The holes its jumps left (`lost` counts them all, for complete()'s try): a unit that comes late into one is
         *  `filled`, not again; what is lacking at the end, for the logs, is lost − filled. */
        val holes = mutableListOf<LongArray>()
        var filled = 0L
        fun fill(seq: Long): Boolean {
            val i = holes.indexOfFirst { seq >= it[0] && seq < it[1] }
            if (i < 0) return false
            val (a, b) = holes.removeAt(i).let { it[0] to it[1] }
            if (seq + 1 < b) holes.add(i, longArrayOf(seq + 1, b))
            if (a < seq) holes.add(i, longArrayOf(a, seq))
            return true
        }
        var lost = 0L
        var at = 0L
        var asked = 1  // over Wi-Fi: how often its 1A/07 went (the bean may ignore the first on a fresh socket, ws/soundcore)
        var seen = 0L  // when its last unit came
        /** When its last unit new to it came (above the highest, or into a hole), and the units sent again since: the
         *  same hotspot's new socket (wifiLoop()) goes by these, a bean stuck sending one frame again and again too (SU-758) */
        var fresh = 0L
        var againSince = 0
        var firstAt = 0L  // when its first unit came (bean_lag: units a second)
        var half = -1L  // reanchor(): this half minute's first seq and fastest, the last one's
        var fastest = Long.MAX_VALUE
        var before: Long? = null
        var target: Long? = null  // the anchor the units' timing says, live (reanchor()); pieces go there a step at a time (step())
        var clockSaid = 0L  // when bean_clock was last logged
        var resent = false  // live, the bean went back in the file: what comes after is late by the resend, no clock
        var lag: Long? = null  // live, once within 10 s: how long after its end its last unit came (report(), bean_lag)
        var gainAt = 0L  // slow(): this minute's start, how far behind then and its last unit
        var gainBehind = 0L
        var gainLast = 0L
    }

    @Volatile var state: Map<String, Any?> = say("encrypting")
    // Immutable status snapshots; free_kb stays at the last 01/01 reading while a transfer is live.
    @Volatile var hw: Map<String, Any?> = emptyMap()
        set(value) {  // 「豆子正在录音」 says what is now: gone once it is not (its stop, or a connection that finds it stopped)
            field = value
            if (value["recording"] != true && wifiNote?.get("code") == "beanWifiRecording") wifiNote = null
        }
    @Volatile var syncDoneKb = 0L
    @Volatile var syncTotalKb = 0L
    /** What of the bean's recording this phone lacks, for the status and its reports (owe()): sync's fields as they were
     *  before it (backlog_s, backlog_eta_s, backlog_held), read still by the web, the server and phones on older builds. */
    @Volatile var owed: Map<String, Any?> = emptyMap()
    /** What owe() counted last, ledger()'s facts but the fast transfer's step and the bytes read (as on iOS). */
    private class Counted(val now: Long = 0, val closed: Long = 0, val idle: Long = 0, val stuck: Long = 0, val watched: Boolean = false,
                          val live: Boolean = false, val rate: Double? = null)
    @Volatile private var counted = Counted()
    /** The sync summary every page reads (the status's `sync`: Flutter's syncSpec(), the notification), afresh. */
    val sync: Map<String, Any?> get() = counted.let {
        ledger(it.now, it.closed, it.idle, it.stuck, it.watched, it.live, it.rate, recording, wifiStep?.let { w -> w["step"] != "done" } ?: false,
            syncDoneKb, syncTotalKb)
    }
    /** Why the last fast transfer got nothing, for the device page (recorder_status.dart), as on iOS: its end only;
     *  null once one starts. */
    @Volatile var wifiNote: Map<String, Any?>? = null
    /** Where the fast transfer asked for last is, for the device page (recorder_status.dart), as on iOS: step asked, hotspot,
     *  join and socket (with its try), transfer, reopen (a new hotspot asked for after a stop: wifiLoop()), then back (the
     *  way back to BLE) and done, with how it ended (end: all, part, none, fail; s of audio it got, ms it took, all the
     *  tap's hotspots); each with the hotspot anew it is at (reopen: 0 the tap's own, wifiAt()); null before the first. */
    @Volatile var wifiStep: Map<String, Any?>? = null
        set(value) {  // under way from the tap to done, kept in the prefs (io.wifiKeep) with when it began: a kill meanwhile is seen (init)
            field = value
            val on = value != null && value["step"] != "done"
            if (on != (fastAt > 0)) { fastAt = if (on) io.now() else 0; keep() }
        }
    private var fastAt = 0L  // when the fast transfer under way began (wifiStep), 0: none
    var recording: Boolean
        get() = hw["recording"] == true
        private set(value) { hw = hw + ("recording" to value) }
    /** The file being deleted, while it is: the one id a 1A/10 may carry (Bean.allowed). */
    @Volatile var deletable: Set<Long> = emptySet()
        private set
    /** While the fast transfer asks for the hotspot on or off: the only time a 1A/05 or 1A/02 may go (Bean.allowed). */
    @Volatile var hotspot = false
        private set
    /** The debug interface's stop on its way: 18/82 00 may go (Bean.allowed). */
    @Volatile var stopping = false
        private set
    /** The person's pause on its way: 18/82 02 may go (Bean.allowed). */
    @Volatile var pausing = false
        private set
    /** When the person's pause ends (wall ms; 0: none): the session sends the start then (pause()). Kept by the Io
     *  (pauseKeep) across a kill: the bean keeps no time and would stay paused. */
    @Volatile var pausedUntil = io.pauseKept()
        private set
    private var pauseTryAt = 0L  // a start at the pause's end that failed: not tried again before
    /** The debug interface's read over Wi-Fi (debug()): wifi() reads it alone, then ends; begun once its 1A/07 went */
    private class DebugRead(val file: Long, val from: Long, val to: Long, val keep: Boolean)
    private var debugRead: DebugRead? = null
    private var debugBegun = false
    private var debugReasked = 0
    private var wifiReconnected = 0  // this hotspot's new sockets after units stopped (BeanDebug.reconnectMs)
    private var snapAt = 0L
    private val kept = mutableSetOf<Long>()  // a delete the bean did not confirm: not asked again until the app restarts
    /** Files deleted here, or taken as had though the bean gives none of them (unreadable()): kept in the state file, out
     *  of the listing if the bean lists them again (iOS 12-09: one deleted, listed again 2 h on, its header answered and
     *  never a unit: the backlog held at 0 KB on it for 7 h, the fast transfer and unbinding too); those listed (`ghosts`)
     *  are deleted once more an app run (prune()). Each with its listed ms: one listed at another length is a new file of
     *  that id (list()). A file of its own (`goneFile`), so an older build reading the state file keeps its records. */
    private val gone = mutableMapOf<Long, Long>()
    private val goneFile = File(stateFile.path.removeSuffix(".json") + ".gone.json")
    private val ghosts = sortedSetOf<Long>()
    private var listSaid: List<List<Long>> = emptyList()  // the listing bean_list said last (list())
    val files = sortedMapOf<Long, F>()
    private var key = ByteArray(0)
    private var reader = Bean.Reader()
    private val inbox = ArrayDeque<Bean.Frame>()
    private var listing = Bean.Listing(emptyList(), 0)
    private var needList = true
    private var listedAt = 0L
    private var askedAt = 0L
    private var liveAgain = 0L   // when a refused realtime transfer is tried again
    private var quietUntil = 0L  // no 1A/07 before: the bean has just ended a transfer (code 4 when asked at once)
    private var busy = 0         // code 4s in a row
    private var paused = false  // only the bean's button state can suspend the live silence guard
    private var pausedAt = 0L  // when it paused: edge() stays there
    private var liveFile = 0L
    private var liveSeen = 0L   // includes waiting for a header and gaps between code-4 retries
    private var liveStalled = false  // one warning until audio resumes, across reconnects
    private var lagging = false  // live audio over a minute behind: one warning until it is back within 10 s
    private var xfer: Xfer? = null
    private var since = 0L
    private var bind: Long? = null  // the server's first bind of the bean (cover()): `since` once known, the phone's own bind before
    private var coverAt = 0L
    private var coverFailed = false
    private var coverSaid = false
    private var asking = false  // a coverage asked for, not taken yet (askCover())
    private var heard = false  // one taken since the app began
    @Volatile private var answer: Answer? = null  // what askCover()'s thread got, for cover() on the session's
    private class Answer(val c: Pair<Long, List<LongArray>>?)
    private val served = mutableSetOf<Long>()  // files the server's coverage gave units of (cover()), for bean_delete
    private var pendingEnd = 0L  // kept in the state file: a kill before the pieces are up does not lose it (complete()
                                 // is not run again for a file that is whole)
    private var caught = 0L      // backlog units taken since the backlog began
    private var caughtSince = 0L
    private val shrunk = ArrayDeque<LongArray>()  // owe(): (when, units lacking), the last 3 min of this catch-up and channel
    private var marked = false
    private val unknown = mutableSetOf<Int>()
    private val run = mutableListOf<ByteArray>()
    private val fills = mutableMapOf<Long, Pair<Int, Long>>()  // realtime=0 reads of the open file that came to nothing, the last when (missed())
    private var runFile = -1L
    private var runFrom = 0L
    private var overWifi = false  // wifi(): the transfers go over the hotspot's WebSocket
    @Volatile private var wifiNext = false  // asked for: before the next transfer (cleared by wifiWait() too)
    private var wifiOpen = false  // a hotspot was asked for: the next session closes it (1A/02), the app killed too
        set(value) { field = value; keep() }
    private var wifiOffs = 0  // 1A/02s BLE went before the answer of, in a row: given up at TRIES (wifiOff())
    private var wifiUnits = 0; private var wifiDupes = 0  // over Wi-Fi: units come, and those the phone had already
    /** Over Wi-Fi, this round's: units sent again (Xfer.again), new to the phone (neither had nor again), skipped by the
     *  bean and not sent later (Xfer.lost − filled), and not come by a transfer's end (complete()'s `short`; not counted
     *  when it ends failed, by BLE going or by the debug interface): bean_wifi_done, /state. Uploading, wifiDupes has
     *  the units sent again too (they are had by then); it stays as it is, for reopen and tries. */
    private var wifiAgain = 0; private var wifiNew = 0; private var wifiLost = 0L; private var wifiShort = 0L
    private var wifiReopens = 0  // hotspots opened anew after a read stopped mid-file, since the last tap (wifiLoop())
    private var wifiGot = 0; private var wifiTook = 0L  // since the last tap, all its hotspots: units over Wi-Fi, ms they took (wifiEnd())
    private var wifiEnded = 0L
    val timeline = Bean.Timeline()  // since recording (the bean link) started (SU-722): /state, bean_wifi_socket
    /** The debug server on: the 01/01 just come, raw, for /state (its unnamed bytes: an uptime among them?). No log has it. */
    private fun rawInfo(p: ByteArray) { if (BeanDebug.on) { timeline.infoRaw = Bean.hex(p); timeline.infoAt = io.monotonicNow() } }
    private var wifiBattery: Any? = null  // for the log of the way back (wifiOff())
    @Volatile private var waiting: Pair<String, Long>? = null  // wifiWait(): the step BLE is waited for at, since when
    @Volatile private var startDone = false  // this connection's start is settled (sent, the bean was recording, or its
                                             // button was pressed): a stop by hand holds until the link goes (an
                                             // IOException), not across the app's own reconnects (a cut re-pull, a stalled
                                             // transfer); volatile: wifiWait() clears it on the 2 s thread
    private var killedAt = 0L  // the fast transfer the app was killed in began then (init), 0: none; the next start only

    init {
        chunks.mkdirs()
        if (goneFile.exists()) try {
            val g = JSONArray(goneFile.readText())
            for (i in 0 until g.length()) g.getJSONArray(i).let { gone[it.getLong(0)] = it.getLong(1) }
        } catch (e: Exception) { io.log("bean_state", "手机上删过的录音豆文件记录读不了（$e），从头记", "warn") }
        if (stateFile.exists()) try {
            val o = JSONObject(stateFile.readText())
            for (k in o.keys()) {
                if (k == "end") { pendingEnd = o.getLong(k); continue }
                val f = o.getJSONObject(k)
                fun pairs(a: JSONArray) = MutableList(a.length()) { longArrayOf(a.getJSONArray(it).getLong(0), a.getJSONArray(it).getLong(1)) }
                // "r", before: tries for good (11-19's file, given up), not read: such a file is read again
                files[k.toLong()] = F(f.getLong("a"), pairs(f.getJSONArray("h")), f.getLong("t"), f.optInt("n"), f.optLong("w"),
                    pairs(f.optJSONArray("p") ?: JSONArray())).also { it.empty = f.optInt("e") }
            }
        } catch (e: Exception) { io.log("bean_state", "手机上的录音豆文件记录读不了（$e），从头记", "warn") }
        // the report's 6 (11-19 23:53): killed with a hotspot on, the app never closed it; killed in a fast transfer, the
        // bean was started on the next connection. Now 1A/02 first, and that start held as on the app's own reconnect (Q4)
        val (open, at) = io.wifiKept()
        wifiOpen = open  // its setter keeps fastAt 0: once, a relaunch after this one starts the bean as ever
        killedAt = at
    }

    private fun keep() = io.wifiKeep(wifiOpen, fastAt)

    private fun save() {
        val o = JSONObject()
        for ((id, f) in files) o.put("$id", JSONObject().put("a", f.anchor).put("t", f.total).put("n", f.tries).put("w", f.wait).put("e", f.empty)
            .put("h", JSONArray(f.have.map { JSONArray(listOf(it[0], it[1])) })).put("p", JSONArray(f.anchors.map { JSONArray(listOf(it[0], it[1])) })))
        if (pendingEnd > 0) o.put("end", pendingEnd)
        stateFile.parentFile?.mkdirs()
        val tmp = File(stateFile.path + ".tmp")
        tmp.writeText(o.toString())
        tmp.renameTo(stateFile)
    }

    private fun saveGone() {
        val g = JSONArray(gone.keys.sorted().takeLast(500).map { JSONArray(listOf(it, gone[it])) })  // shortcut: the newest 500; a bean lists far fewer
        goneFile.parentFile?.mkdirs()
        val tmp = File(goneFile.path + ".tmp")
        tmp.writeText(g.toString())
        tmp.renameTo(goneFile)
    }

    /** One connection, from the key exchange until the link goes (io.receive throws). `steps`: the link's own, for the log. */
    fun session(since: Long, steps: String) {
        this.since = bind ?: since
        timeline.connected(io.monotonicNow())
        reader = Bean.Reader(); inbox.clear(); xfer = null; needList = true; askedAt = io.now(); liveFile = 0
        // the person's pause still on (pause()): paused as the bean's own would be, its guards with it (after a kill from now)
        if (pausedUntil > io.now()) { if (!paused) pausedAt = io.now(); paused = true } else paused = false
        waiting = null
        val t = StringBuilder(steps)
        fun <T> step(code: String, what: String, block: () -> T): T {
            state = say(code)
            val t0 = io.monotonicNow()
            try { return block() }
            finally {
                val elapsed = io.monotonicNow() - t0
                t.append(if (t.isEmpty()) "" else "，").append("$what $elapsed ms")
                beanTiming { io.log("bean_connect_step", what, fields = mapOf("step" to what, "elapsedMs" to elapsed)) }
            }
        }
        try {
            val mine = Bean.keys()
            key = step("encrypting", "密钥交换") { Bean.session(mine, ask(Bean.hello(Bean.pub(mine.public as ECPublicKey)), 0x2E01).payload) }
            io.trace("session", mapOf("key" to Bean.hex(key)))
            val p = step("status", "读设备信息") { ask(Bean.info(), 0x0101).payload }
            rawInfo(p)
            hw = Bean.info(p)
            step("clock", "对时") { clock() }
            if (wifiOpen) wifiOff()
            listing = step("status", "读文件列表") { list() }
            io.log("connect", "连上：$t；固件 ${hw["fw"]}，序列号 ${Bean.serial(p)}，电量 ${hw["battery"]}%，" +
                (if (recording) "在录音（文件 ${listing.open}）" else "没在录音") + "，豆子上 ${listing.files.size} 个文件",
                fields = hw + mapOf("files" to listing.files.size, "open" to listing.open))
            owe()
            io.report(hw + owed)
            // killed in a fast transfer under 30 min before this connection (not the relaunch: the bean may come hours
            // later): this one start skipped, the next connection's as ever (more recorded rather than less)
            val ago = io.now() - killedAt
            val skip = killedAt > 0 && ago in 0 until FAST_MS
            if (skip) io.log("bean_start", "App 在 Wi-Fi 快传途中被关掉后重新拉起：这次连上不自动开始录音", fields = mapOf("since_ms" to ago))
            killedAt = 0
            // a tap's reconnect (SU-866, a BLE read stopped for it): no start, the fast transfer would skip a recording
            // bean; its end decides, as after a stop by hand (wifiOff(), wifi())
            if (!startDone && !skip) { startDone = true; if (!recording && !wifiNext && pausedUntil <= io.now()) start() }  // a pause of the person's: loop() ends it
            loop()
        } catch (e: IOException) {
            startDone = false  // the link went: the next connection starts the bean again
            throw e
        } finally {
            flush()
            xfer = null
            syncDoneKb = 0; syncTotalKb = 0; owed = emptyMap()
            // a fast transfer not over (back to BLE, a new hotspot): what it lacked stays till the next owe(), never 已同步 meanwhile
            if ((wifiStep?.get("step") ?: "done") == "done") counted = Counted()
        }
    }

    private fun loop() {
        var reported = io.now()
        var settled = 0L
        while (true) {
            snap()
            BeanDebug.peek()?.let { debug(it) }
            io.pauseAsked()?.let(::pause)
            if (pausedUntil in 1..io.now() && io.now() >= pauseTryAt) pause(0)  // its time is up
            if (io.wifiAsked()) {  // a transfer cannot be stopped but by the link going: Wi-Fi first in the next session
                wifiReopens = 0; wifiGot = 0; wifiTook = 0
                if (recording) wifiRecording() else {
                    wifiNext = true
                    if (xfer != null) { flush(); xfer = null; throw Again("Wi-Fi asked for: the transfer stops") }
                }
            }
            // nor Wi-Fi before the first coverage: it would send what the server has (the review of #428); a failed one is heard
            if (xfer == null && wifiNext && !(asking && !heard)) { wifiNext = false; wifi() }
            if (xfer == null && io.now() >= quietUntil) {
                if (needList || recording && listing.open == 0L && io.now() - listedAt > 10_000) listing = list()
                if (!asking && io.now() - coverAt >= COVER_MS) askCover()
                answer?.let { answer = null; asking = false; heard = true; cover(it.c) }
                val open = listing.open
                // the backlog waits for the first coverage (what the server has is not read), live does not (11-24: the
                // link's thread held up to 10 s by it twice, iOS then suspended the app)
                val x = when {
                    recording && open != 0L && io.now() >= liveAgain -> plan(open)
                    recording || wifiNext || asking && !heard -> null
                    else -> backlog()
                }
                if (x != null) begin(x) else state = say("beanIdle")
            }
            val quiet = quietUntil - io.now()
            next(if (xfer == null && quiet > 0) quiet else 1000)?.let(::take)
            xfer?.takeIf { it.cut }?.let { x ->
                complete(x, 0)
                if (files[x.file]?.let(::gap)?.let { it <= x.from } == true) missed(x)
                throw Again("file ${x.file}: the rest is here already")
            }
            xfer?.takeIf { it.live && !it.realtime && !it.watched && io.watched() }?.let { x ->  // the live page opened
                val at = if (x.last >= 0) x.last + 1 else x.from
                val behind = edge(x.file) - at
                if (behind > WATCHED_GAP_UNITS) {
                    flush()
                    io.log("bean_xfer", "实时页开了：实时文件 ${x.file} 补到单元 $at，离实时还差 ${behind * Bean.FRAME_MS / 1000} s，" +
                        "超过 1 分钟：断开重连再定，没取的留在豆子上", fields = mapOf("file" to x.file, "realtime" to false,
                        "reason" to "watched_abort", "from" to at, "hole_units" to behind, "hole_ms" to behind * Bean.FRAME_MS, "watched" to true))
                    throw Again("file ${x.file}: the live page opened $behind units behind")
                }
            }
            xfer?.takeIf { it.live && it.realtime && it.watched && it.first >= 0 && !io.watched() }?.let { x ->  // the page closed
                val f = files[x.file] ?: return@let
                val g = gap(f)?.takeIf { it < x.first } ?: return@let  // a hole live_now left: the next start fills it
                val hole = (f.have.firstOrNull { it[0] > g }?.get(0) ?: x.first) - g
                flush()
                io.log("bean_xfer", "实时页关了：实时文件 ${x.file} 单元 $g 起缺 ${hole * Bean.FRAME_MS / 1000} s，断开重连去补",
                    fields = mapOf("file" to x.file, "realtime" to true, "reason" to "watched_end", "from" to g, "hole_units" to hole,
                        "hole_ms" to hole * Bean.FRAME_MS, "watched" to false))
                throw Again("file ${x.file}: the live page closed, a hole from $g")
            }
            xfer?.let { x ->
                val (behind, pace) = slow(x) ?: return@let
                flush()
                fills[x.file] = TRIES to io.now()
                io.log("bean_xfer", "实时文件 ${x.file} 补读 1 分钟没追近：读到单元 ${x.last}，离实时还差 ${behind * Bean.FRAME_MS / 1000} s，" +
                    "读速 ${"%.2f".format(Locale.US, pace)} 倍：这个文件改实时读，缺的停录后补", "warn",
                    mapOf("file" to x.file, "realtime" to false, "reason" to "too_slow", "from" to x.last + 1, "hole_units" to behind,
                        "hole_ms" to behind * Bean.FRAME_MS, "pace" to Math.round(pace * 100) / 100.0, "watched" to x.watched) +
                        diag(pace * 1000 / Bean.FRAME_MS))
                throw Again("file ${x.file}: read at $pace of real time, $behind units behind")
            }
            val now = io.now()
            if (paused) liveSeen = now
            if ((recording || xfer?.live == true) && !paused && liveFile != 0L && now - liveSeen > 30_000) {
                flush()
                if (!liveStalled) io.log("bean_stall", "实时文件 $liveFile 30 s 没收到单元，断开重连", "warn", mapOf("file" to liveFile))
                liveStalled = true
                xfer?.takeIf { it.units == 0 }?.let(::missed)
                throw Again("file $liveFile: no audio for 30 s")
            }
            xfer?.let { x ->  // the bean did not answer, or a transfer stopped: on with the next
                if (x.key == null && now - x.at > 15_000) failed(x, "no answer")
                // the bean cannot be stopped mid-file: a new connection starts it afresh, no stray units of this file
                // then go to the next one's. Any read: a live one too once the bean stopped (liveFile 0, the guard above
                // off: the review's window, a read from behind not yet within 10 s of live at the stop)
                else if ((!x.live || liveFile == 0L) && now - x.seen > 30_000) {
                    complete(x, -1, "；30 s 没收到单元，断开重连")
                    if (x.units == 0) unreadable(x)
                    throw Again("file ${x.file}: no audio for 30 s")
                }
            }
            if (xfer == null && now - askedAt > 60_000) {  // not during a transfer: its pushes say battery and charging
                askedAt = now
                val info = Bean.info(ask(Bean.info(), 0x0101).payload.also(::rawInfo))
                if (info["recording"] == true && !recording) needList = true
                hw = info
            }
            if (now - settled >= 5000) { settled = now; settle(); owe(); if (xfer == null && !recording) prune() }
            if (now - reported >= 60_000) {
                reported = now
                io.report(hw + owed + (xfer?.lag?.let { mapOf("live_lag_s" to it / 1000) } ?: emptyMap()))
            }
        }
    }

    /** The owner, 10-26: a bean connected records. Its answer only echoes the command (01 9c, 10-25); it has started
     *  once its new file comes (1A/06, 850 ms on, 10-25) or its button's state says so (take()). Not asked again in the
     *  connection; never stopped by the app, paused only when the person asks (pause()). */
    /** auto false: an agent's ask (debug()), whatever BeanDebug.autoStart says. */
    private fun start(auto: Boolean = true) {
        if (auto && !BeanDebug.autoStart) return io.log("bean_start", "调试接口关了自动开始录音：这次不开始", fields = mapOf("auto_start" to false))
        val why = try {
            ask(Bean.start(), Bean.START, 3000)
            val until = io.now() + 3000
            while (!recording) take(next(until - io.now()) ?: break)
            if (recording) { io.log("bean_start", "自动开始录音"); return }
            "答了，3 s 内没开始录新文件"
        } catch (e: IOException) { throw e } catch (e: InterruptedException) { throw e } catch (e: Exception) { e.message }
        io.log("bean_start", "自动开始录音没成功（$why），这次连接不再试", "warn")
    }

    /** 暂停 from the notification or the lock screen (SU-776): the bean's own pause (18/82 02) for `s` seconds, then its
     *  start (18/82 01) from the session that sees the time pass (loop()); `s` 0: the start now. Only a recording bean
     *  pauses. The bean keeps no time: a connection after a kill starts it as ever (startDone); a failed start at the end
     *  is tried again every 10 s (more recorded rather than less). Its 18/82 state answer clears the time (take()). */
    private fun pause(s: Int) {
        try {
            if (s > 0) {
                if (!recording) return io.log("pause", "豆子没在录音，不暂停", "warn")
                keepPause(io.now() + s * 1000L)  // first: an answer lost after the bean paused still has it resumed
                pausing = true
                try { ask(Bean.pause(), Bean.START, 3000) } finally { pausing = false }
                pausedNow(true)  // ask() took the answer: no button state comes for it
                io.log("pause", "暂停录音 ${if (s % 60 == 0) "${s / 60} 分钟" else "$s 秒"}", fields = mapOf("s" to s))
            } else if (pausedUntil > 0 || paused) {
                val due = pausedUntil in 1..io.now()
                ask(Bean.start(), Bean.START, 3000)
                pausedNow(false)
                keepPause(0)
                io.log("resume", if (due) "暂停到时，恢复录音" else "恢复录音")
            }
        } catch (e: IOException) { throw e } catch (e: InterruptedException) { throw e } catch (e: Again) { throw e }
        catch (e: Exception) {
            if (s > 0) keepPause(io.now())  // it may have paused all the same: START in 10 s, harmless if it records
            pauseTryAt = io.now() + 10_000
            io.log("pause", "${if (s > 0) "暂停" else "恢复录音"}没成（${e.message}）", "warn")
        }
    }

    /** The bean paused (true) or records again (false): its button's state, or the app's pause and its end. */
    private fun pausedNow(on: Boolean) {
        if (on && !paused) pausedAt = io.now()
        if (!on && paused) { liveSeen = io.now(); files[listing.open]?.let { it.pausedMs += io.now() - pausedAt } }
        paused = on
    }

    private fun keepPause(until: Long) { if (pausedUntil != until) { pausedUntil = until; io.pauseKeep(until) } }

    /** An ask of the debug interface (BeanDebug, SU-710), as on iOS (Bean.swift): taken once no transfer is under way (one
     *  under way stops first: the link goes, the next session takes the ask). read: a file from a unit (to `to`, -1 its
     *  end) over BLE now, or over Wi-Fi (wifi() with it alone), what the phone or the server has not looked at, its units
     *  uploaded unless upload is false; record: the bean's recording on or off; delete: a file off the bean, whatever the
     *  server has. The agent asked for each: nothing is put back after it. Each one's outcome in the log (bean_debug). */
    private fun debug(a: Map<String, Any?>) {
        val what = a["do"] as? String ?: ""
        xfer?.let { x -> flush(); xfer = null; throw Again("debug $what: the transfer of file ${x.file} stops") }
        BeanDebug.pop()
        fun n(k: String) = (a[k] as? Number)?.toLong()
        fun said(text: String, level: String? = null, more: Map<String, Any?> = emptyMap()) = io.log("bean_debug", "调试接口：$text", level, a + more)
        try {
            when (what) {
                "read" -> {
                    val file = n("file") ?: return said("读文件没给文件号", "warn")
                    BeanDebug.clearFrames()
                    BeanDebug.clearWire()
                    val from = maxOf(0L, n("from") ?: 0L); val to = n("to") ?: -1L; val keep = a["upload"] as? Boolean ?: true
                    val range = "文件 $file 单元 $from 起" + (if (to >= from) "到 $to" else "到结尾") + if (keep) "" else "，不上传"
                    if (a["via"] == "ble") {
                        begin(debugXfer(file, from, to, keep))
                        said("蓝牙读$range")
                    } else {
                        debugRead = DebugRead(file, from, to, keep); wifiNext = true
                        wifiReopens = 0; wifiGot = 0; wifiTook = 0
                        said("Wi-Fi 读$range" + if (recording) "；豆子在录音，Wi-Fi 快传要停录后才行" else "", if (recording) "warn" else null)
                    }
                }
                "record" -> {
                    if (a["on"] == true) { start(auto = false); return said("开始录音：${if (recording) "在录" else "没开始"}") }
                    stopping = true
                    val f = try { ask(Bean.stop(), Bean.START, 3000) } finally { stopping = false }
                    startDone = true  // stopped by hand: the app's own start waits for the link to go
                    BeanDebug.autoStart = false  // and after it, until the interface closes (the owner: nothing put back after)
                    said("停止录音：豆子答了（${Bean.hex(f.payload)}）")
                }
                "delete" -> {
                    val file = n("file") ?: return said("删文件没给文件号", "warn")
                    deletable = setOf(file)
                    val f = try { ask(Bean.delete(file, deletable), Bean.DELETE, 3000) } finally { deletable = emptySet() }
                    forget(file)
                    needList = true
                    said("删了豆子上的文件 $file（${Bean.hex(f.payload)}）")
                }
                else -> said("不认识的动作 $what", "warn")
            }
        } catch (e: Bean.Fail) { said("$what 没成（${e.message}）", "warn") }
        catch (e: IOException) { said("$what 途中蓝牙断了（$e）", "warn"); throw e }
        catch (e: Again) { throw e } catch (e: InterruptedException) { throw e }
        catch (e: Exception) { said("$what 没成（${e.message}）", "warn") }
    }

    private fun debugXfer(file: Long, from: Long, to: Long, keep: Boolean) = Xfer(file, false, from).also {
        it.debug = true; it.keep = keep
        if (to >= from) it.until = to + 1  // cut once unit `to` is in (unit())
    }

    /** The session as the debug interface's /state shows it, at most once a second, while the interface is open. */
    private fun snap() {
        val t = io.monotonicNow()
        if (!BeanDebug.on || t - snapAt < 1000) return
        snapAt = t
        BeanDebug.snapshot = mapOf(
            "at" to io.now(), "state" to state, "recording" to recording, "open" to listing.open, "over_wifi" to overWifi,
            "listing" to listing.files.map { (id, ms) -> mapOf("file" to id, "ms" to ms) },
            "files" to files.keys.sorted().map { id -> files[id]!!.let { f ->
                mapOf("file" to id, "total" to f.total, "have" to f.have.map { listOf(it[0], it[1]) }, "tries" to f.tries, "wait" to f.wait, "wifi_tries" to f.wifiTries)
            } },
            "xfer" to xfer?.let { mapOf("file" to it.file, "from" to it.from, "first" to it.first, "last" to it.last, "units" to it.units,
                "dupes" to it.dupes, "again" to it.again, "lost" to it.lost - it.filled, "filled" to it.filled, "live" to it.live, "realtime" to it.realtime, "debug" to it.debug, "upload" to it.keep) },
            "wifi_read" to mapOf("units" to wifiUnits, "dupes" to wifiDupes, "again" to wifiAgain, "new" to wifiNew, "lost" to wifiLost, "short" to wifiShort),
            "wifi_reopens" to wifiReopens, "timeline" to timeline.fields(t, io.heat()) + mapOf("info_raw" to timeline.infoRaw, "info_raw_ms" to timeline.infoAt))
    }

    /** Wi-Fi fast transfer (#431; by hand: the device page's button), as on iOS (Bean.swift). The bean opens a hotspot of
     *  a new name (1A/05; its BLE goes, ws/soundcore), the phone joins it (io.wifiJoin) and reads what it lacks over its
     *  WebSocket as over BLE, into the same pieces (the same units, dated the same): the backlog, only while the bean is
     *  not recording (wifiRecording()). Then back to BLE (Again), whose next session turns the hotspot off (1A/02) in case
     *  it is on still. */
    private fun wifi() {
        try { wifiOn() } finally { debugRead = null }  // read once, whatever came of it
    }

    private fun wifiOn() {
        debugBegun = false; debugReasked = 0; wifiReconnected = 0; BeanDebug.stopWifi = false
        if (debugRead != null && !BeanDebug.on) return io.log("bean_debug", "调试接口关了：这次 Wi-Fi 读不做了")
        if (recording) return wifiRecording()
        val battery = hw["battery"] as Int?
        io.log("bean_wifi_start", "开始 Wi-Fi 快传（${if (wifiReopens > 0) "断流后重开热点，第 $wifiReopens 次" else "手动"}）：" +
            "电量 ${battery?.let { "$it%" } ?: "?"}，没在录音，积压 ${owed["backlog_s"] ?: 0} s",
            fields = mapOf("reason" to (if (wifiReopens > 0) "reopen" else "manual"), "reopens" to wifiReopens, "battery" to battery, "recording" to recording, "open" to listing.open,
                "backlog_s" to (owed["backlog_s"] ?: 0), "files" to listing.files.size))
        wifiNote = null
        if (needList) listing = try { list() } catch (e: IOException) {  // a file just closed: its length; gone: the page's step ends, not stuck at asked with its button off
            io.log("bean_wifi_fail", "读文件列表时蓝牙断了（$e），没开热点", "warn", mapOf("step" to "list"))
            wifiNote = say("beanWifiGone"); wifiEnd("done", "fail")
            throw e
        }
        owe()
        if (owed.isEmpty() && debugRead == null) {  // nothing lacking (a minute or less behind live is none: owe()): 11-08 a second tap did one for nothing
            io.log("bean_wifi_skip", "没有积压，不开热点", fields = mapOf("battery" to battery, "recording" to recording))
            wifiEnd("done", "none")
            if (!recording && pausedUntil <= io.now()) start()  // the owner, 11-27: nothing to fetch ends the stop the tap needed, as one that got all
            return
        }
        if (battery != null && battery < 30) {  // the bean opens no hotspot below 30% (Feishu's manual), and it costs power
            io.log("bean_wifi_fail", "电量 $battery% 低于 30%，不开热点，接着用蓝牙", "warn", mapOf("step" to "battery", "battery" to battery))
            wifiNote = say("beanWifiLowBattery", "battery" to battery)
            wifiEnd("done", "fail")
            return
        }
        wifiBattery = battery
        val r = ByteArray(12).also(java.security.SecureRandom()::nextBytes)
        val ssid = "LR-" + Bean.hex(r.copyOfRange(0, 4)); val password = Bean.hex(r.copyOfRange(4, 12))
        val t0 = io.monotonicNow()
        wifiAt(mapOf("step" to "hotspot"))
        val a = try { hotspot = true; ask(Bean.wifiOn(ssid, password), 0x1A05, 45_000) }
        catch (e: IOException) {  // the bean dropped BLE for its hotspot before the answer came: not a link lost (a stop by hand holds)
            wifiOpen = true
            timeline.opened(io.monotonicNow(), io.now())  // most likely: its BLE went for it
            timeline.ended("fail", "问热点时蓝牙先断了")
            io.log("bean_wifi_fail", "问热点时蓝牙先断了（$e），没拿到地址，回蓝牙", "warn", mapOf("step" to "hotspot"))
            wifiNote = say("beanWifiNoHotspot")
            wifiEnd("back", "fail")  // the next session's wifiOff() says done
            throw Again("BLE went while asking for the hotspot")
        } catch (e: Again) { throw e } catch (e: InterruptedException) { throw e }
        catch (e: Exception) {
            io.log("bean_wifi_fail", "豆子没开热点（$e），接着用蓝牙", "warn", mapOf("step" to "hotspot"))
            wifiNote = say("beanWifiNoHotspot"); wifiEnd("done", "fail")
            return
        }
        finally { hotspot = false }
        wifiOpen = true
        val opened = io.monotonicNow() - t0
        val at = Bean.endpoint(a.payload) ?: run {
            io.log("bean_wifi_fail", "豆子没开热点（回了 ${Bean.hex(a.payload)}，状态 ${a.status}），接着用蓝牙", "warn",
                mapOf("step" to "hotspot", "ms" to opened, "reply" to Bean.hex(a.payload), "status" to a.status))
            wifiNote = say("beanWifiNoHotspot"); wifiEnd("done", "fail")
            return
        }
        timeline.opened(io.monotonicNow(), io.now())
        val tl = timeline.fields(io.monotonicNow(), io.heat())  // the open's: here and at the join (Timeline.atJoin)
        io.log("bean_wifi_hotspot", "豆子开了热点 $ssid（$opened ms）：回复 ${Bean.hex(a.payload)}，地址 $at",
            fields = mapOf("ms" to opened, "reply" to Bean.hex(a.payload), "endpoint" to at, "ssid" to ssid) + tl)
        overWifi = true; wifiUnits = 0; wifiDupes = 0; wifiAgain = 0; wifiNew = 0; wifiLost = 0; wifiShort = 0
        files.values.forEach { it.wifiTries = 0 }
        state = say("beanWifi")
        wifiAt(mapOf("step" to "join", "try" to 1))  // io.wifiJoin says its tries and the socket's
        var t1 = io.monotonicNow(); var why: String; var rollover = false; var note: String? = null
        Bean.Timeline.atJoin = tl
        try {
            try {
                io.wifiJoin(ssid, password, a.payload)
                t1 = io.monotonicNow()
                wifiAt(mapOf("step" to "transfer"))
                reader = Bean.Reader(); inbox.clear()
                why = wifiLoop()
            } catch (e: Again) { why = "豆子换了文件"; rollover = e.naturalRollover }
            catch (e: InterruptedException) { throw e }  // the app stops (BeanLink.stop)
            catch (e: Exception) { why = e.message ?: "$e"; note = (e as? Bean.Fail)?.note ?: "beanWifiFailed" }  // as iOS: no class name
            if (wifiUnits == 0) (note ?: WIFI_ENDS[why])?.let { wifiNote = say(it, "detail" to why) }
            xfer?.let { complete(it, -1, "；Wi-Fi 快传结束") }
        } finally {  // complete() writes files and may throw (a full disk): the hotspot is left all the same
            overWifi = false; shrunk.clear()  // BLE's own rate from here
            io.wifiLeave()
        }
        wifiEnded = io.monotonicNow()
        timeline.closed(wifiEnded, io.now())
        val ms = maxOf(1L, wifiEnded - t1); val kb = wifiUnits.toLong() * Bean.UNIT / 1024
        val audio = wifiUnits * Bean.FRAME_MS; val x = audio.toDouble() / ms
        val q = queued().size  // what is still to go up: the bean gives faster than the phone uploads (11-08: 200× vs 40×)
        val fresh = wifiNew * Bean.FRAME_MS / 1000  // what the backlog went down by
        io.log("bean_wifi_done", "Wi-Fi 快传结束（$why）：$wifiUnits 个单元（${audio / 1000} s 音频，手机没有的 $fresh s，已有的 $wifiDupes 个，" +
            "豆子重发的 $wifiAgain 个，跳过没补的 $wifiLost 个，没来的 $wifiShort 个），$kb KB，用时 ${ms / 1000} s，" +
            "%.0f KB/s，%.1f 倍实时".format(Locale.US, kb * 1000.0 / ms, x) + "；上传队列还有 $q 块", if (wifiUnits == 0) "warn" else null,
            // uploading, dupes has the units sent again too; lost: skipped and not sent later; short: complete()'s only
            mapOf("why" to why, "units" to wifiUnits, "dupes" to wifiDupes, "again" to wifiAgain, "new" to wifiNew, "lost" to wifiLost,
                "short" to wifiShort, "new_s" to fresh, "kb" to kb, "ms" to ms, "kbps" to kb * 1000.0 / ms, "x" to x, "queued" to q))
        if (wifiUnits > 0) { wifiGot += wifiUnits; wifiTook += ms }
        timeline.ended(if (wifiUnits == 0) "fail" else if (why == "都取到了") "all" else "part", why)
        // a new hotspot next (wifiLoop()): not over yet, the page goes on (the next session's wifiOff() leaves it)
        if (wifiNext) wifiAt(mapOf("step" to "reopen")) else wifiEnd("back", if (wifiUnits == 0) "fail" else if (why == "都取到了") "all" else "part")
        throw Again("Wi-Fi transfer over: $why", rollover)
    }

    /** wifi()'s transfers, one at a time as over BLE, until the backlog is in or the bean records. The reason they ended. */
    private fun wifiLoop(): String {
        var at = io.monotonicNow(); var was = 0
        while (true) {
            val t = io.monotonicNow()
            if (io.wifiAsked()) io.log("bean_wifi_ask", "已在 Wi-Fi 快传，这次请求忽略")  // not kept for after it (11-08)
            if (t - at >= 10_000) {  // progress: what came in the last 10 s, and the upload queue (does it drain meanwhile?)
                val n = wifiUnits - was; val kbps = n * Bean.UNIT / 1.024 / (t - at); val x = n * Bean.FRAME_MS.toDouble() / (t - at)
                val q = queued().size
                io.log("bean_wifi_progress", "Wi-Fi 快传：共 %d 个单元，近 10 s %.0f KB/s，%.1f 倍实时，".format(Locale.US, wifiUnits, kbps, x) +
                    "文件 ${xfer?.file ?: 0} 到单元 ${xfer?.last ?: -1}，上传队列 $q 块",
                    fields = mapOf("units" to wifiUnits, "kb" to wifiUnits.toLong() * Bean.UNIT / 1024, "kbps" to kbps, "x" to x,
                        "file" to (xfer?.file ?: 0), "seq" to (xfer?.last ?: -1), "lag_s" to xfer?.lag?.let { it / 1000 }, "queued" to q))
                at = t; was = wifiUnits
            }
            if (recording) return "豆子开始录音，回蓝牙"  // its button: it answers nothing over Wi-Fi then (wifiRecording())
            if (BeanDebug.stopWifi) { BeanDebug.stopWifi = false; return "调试接口停了快传" }
            if (debugRead != null && !BeanDebug.on) return "调试接口关了"
            snap()
            if (xfer == null) {
                if (io.now() < quietUntil) { next(quietUntil - io.now())?.let(::take); continue }
                if (busy > 20) return "豆子一直忙（code 4）"
                val r = debugRead
                if (r != null) {  // the debug interface's read alone (debug())
                    if (debugBegun) return "调试读完"
                    debugBegun = true
                    begin(debugXfer(r.file, r.from, r.to, r.keep))
                    continue
                }
                begin(backlog() ?: return "都取到了")
            }
            next(1000)?.let(::take)
            val x = xfer ?: continue
            if (x.cut) { complete(x, 0); return "调试读到了单元 ${x.until - 1}" }  // only a debug read has an `until` over Wi-Fi
            val now = io.now()
            // units came, then none: over Wi-Fi the bean sends far faster than real time, and 11-09 (iOS) it stopped 16
            // units short of the end, sending no 1A/0A either; a new hotspot or BLE fills what is left (no 30 s wait for nothing)
            val idle = if (x.last >= 0) BeanDebug.stallMs else 30_000L
            var lost = false  // a new socket did not come up: the stop as ever, now
            // SU-722: a new socket on the same hotspot, from the next unit (its header taken again), before the asks
            // again, reasks and the stall; at or above stall_s the stall comes first, so never. A second client joining or
            // leaving the hotspot stops the bean mid-file or right at the ask (12-14, iOS: no answer, the asks again on that
            // socket neither), so with no unit yet too. An ask's first unit (none yet, or none since a new socket) waited
            // for 8 s at least: the bean answers 2 s after an ask and its first unit came 2.3–4.3 s on (12-14 frame logs)
            val r = BeanDebug.reconnectMs
            val wait = if (x.last < 0 || x.reconnected > 0) maxOf(r, 8000L) else r
            // read to its end (no 1A/0A yet): nothing to ask a new socket for (it would answer 3, said as a read cut short)
            val end = files[x.file]?.let { it.total >= 0 && x.last + 1 >= it.total } ?: false
            if (r > 0 && !end && wait < idle && now - x.fresh > wait && wifiReconnected < BeanDebug.reconnects) {
                wifiReconnected++
                val at = io.monotonicNow(); val from = maxOf(x.last + 1, x.from); val waited = now - x.fresh; val again = x.againSince
                val head = x.key != null && !x.rekey  // the last ask's header came (the first, or the last new socket's)
                try {
                    io.wifiReconnect()
                    val ms = io.monotonicNow() - at
                    x.rekey = true; x.seen = io.now(); x.fresh = x.seen; x.againSince = 0; x.reconnected = x.seen
                    reader = Bean.Reader(); inbox.clear()  // what the old socket sent and was not taken yet: not the new one's
                    if (x.key == null) x.at = x.seen  // unanswered: asked again 8 s after this ask, not the first
                    io.log("bean_wifi_reconnect", "Wi-Fi 上文件 ${x.file} 到单元 ${x.last} 后 ${waited / 1000} s 没收到" + (if (again > 0) "新单元（只有重发的 $again 个）" else "单元") + "，同一个热点上新开 WebSocket（第 $wifiReconnected 次，$ms ms），从单元 $from 再要",
                        "warn", mapOf("file" to x.file, "seq" to x.last, "from" to from, "reconnect" to wifiReconnected, "ms" to ms, "waited_ms" to waited, "again_since" to again, "head" to head, "ok" to true))
                    send(Bean.wifiTransfer(x.file, from * Bean.UNIT))
                    continue
                } catch (e: InterruptedException) { throw e } catch (e: Exception) {
                    io.log("bean_wifi_reconnect", "Wi-Fi 上文件 ${x.file} 到单元 ${x.last} 后新开 WebSocket 没成（第 $wifiReconnected 次，${io.monotonicNow() - at} ms）：$e",
                        "warn", mapOf("file" to x.file, "seq" to x.last, "reconnect" to wifiReconnected, "ms" to io.monotonicNow() - at, "waited_ms" to waited, "again_since" to again, "head" to head, "ok" to false, "error" to "$e"))
                    lost = true
                }
            }
            if (!lost && x.key == null && now - x.at > 8000) {  // ws/soundcore: 3 asks 8 s apart
                if (x.asked < 3) {
                    x.asked++; x.at = now
                    io.log("bean_xfer", "补传文件 ${x.file} Wi-Fi 上 8 s 没回音，第 ${x.asked} 次再要", "warn",
                        mapOf("file" to x.file, "from" to x.from, "asked" to x.asked, "recording" to recording))
                    send(Bean.wifiTransfer(x.file, x.from * Bean.UNIT))
                    continue
                }
                failed(x, "Wi-Fi 上要了 3 次都没回音（同热点重连已用 $wifiReconnected 次）")
                return "豆子没回音"
            }
            if (!lost && now - x.seen <= idle) continue
            if (!lost && x.debug && debugReasked < BeanDebug.reasks) {  // SU-722: does the bean go on, asked again on the same socket?
                debugReasked++
                x.rekey = true; x.seen = now
                val from = maxOf(x.last + 1, x.from)  // none came: from where it was asked, not unit 0
                io.log("bean_debug", "Wi-Fi 上文件 ${x.file} 到单元 ${x.last} 后 ${idle / 1000} s 没收到单元，在同一个 WebSocket 上从单元 $from 再要（第 $debugReasked 次）",
                    "warn", mapOf("file" to x.file, "seq" to x.last, "from" to from, "reask" to debugReasked))
                send(Bean.wifiTransfer(x.file, from * Bean.UNIT))
                continue
            }
            val waited = (if (lost) now - x.seen else idle) / 1000  // a new socket that did not come up: as long as it was
            complete(x, -1, "；$waited s 没收到单元")
            // the bean's (iOS 11-19..23, as on iOS: Bean.swift): neither the same socket nor a new one on the same hotspot
            // got it going again, a new hotspot did each time. So the hotspot off and a new one (the next session: 1A/02,
            // then wifi()), while each hotspot brings units new to the phone (none: it ends), up to WIFI_REOPENS since the last tap
            val reopen = debugRead == null && wifiUnits > wifiDupes && wifiReopens < BeanDebug.reopens
            if (reopen) { wifiReopens++; wifiNext = true }
            io.log("bean_wifi_stall", "Wi-Fi 上文件 ${x.file} 到单元 ${x.last} 后 $waited s 没收到单元（同热点重连已用 $wifiReconnected 次），" +
                (if (reopen) "关掉热点，新开一个再要（第 $wifiReopens 次）" else "结束快传"), "warn",
                mapOf("file" to x.file, "seq" to x.last, "units" to x.units, "new" to wifiNew, "reopen" to reopen, "reopens" to wifiReopens, "reconnects" to wifiReconnected,
                    "head" to (x.key != null && !x.rekey)))
            return "$waited s 没收到单元"
        }
    }

    /** No fast transfer while the bean records: over Wi-Fi it answers no 1A/07 then, for the file it records or a closed
     *  one (iOS 11-08/09: three asks each, nothing), and Anker's SDK demo refuses it (「正在录音中，无法传输文件」). BLE goes on live. */
    private fun wifiRecording() {
        io.log("bean_wifi_skip", "豆子在录音，Wi-Fi 快传要停录后用；接着用蓝牙", fields = mapOf("recording" to true, "backlog_s" to (owed["backlog_s"] ?: 0)))
        wifiNote = say("beanWifiRecording")
        wifiEnd("done", "fail")
    }

    /** Between sessions (RecorderService's 2 s thread, the link not up: BeanLink.wifiWait()): a fast transfer waiting for
     *  BLE at asked, reopen or back for WIFI_WAIT_MS ends, the page says why; the next session is an ordinary one, its
     *  wifiOff() turns a hotspot off. */
    fun wifiWait() {
        val step = wifiStep; val s = step?.get("step") as? String
        if (step == null || s !in setOf("asked", "reopen", "back")) { waiting = null; return }
        val now = io.monotonicNow(); val w = waiting
        if (w == null || w.first != s) { waiting = s!! to now; return }
        if (now - w.second < WIFI_WAIT_MS) return
        waiting = null; wifiNext = false; io.wifiAsked()  // no hotspot asked for when it comes back
        io.log("bean_wifi_fail", "快传停在 $s 等蓝牙 ${WIFI_WAIT_MS / 1000} s 没等到豆子，结束这次快传，之后照常用蓝牙连" +
            (if (wifiOpen) "（连回后先关热点）" else ""), "warn", mapOf("step" to "wait", "at" to s, "ms" to now - w.second, "hotspot" to wifiOpen))
        wifiNote = say("beanWifiNoBle", "before" to wifiNote.takeIf { s != "asked" })  // this tap's own failure said first, what to do about it kept (asked: the last tap's)
        when (s) {
            "back" -> {  // how it ended kept; one that got all ends the stop it needed, BLE just came back late (wifiOff())
                wifiStep = step + ("step" to "done")
                if (step["end"] == "all") startDone = false
            }
            "asked" -> wifiStep = mapOf("step" to "done", "end" to "fail")  // nothing got this tap (wifiGot is the last one's)
            else -> wifiEnd("done", "fail")
        }
    }

    /** The device page's step (wifiStep), with the hotspot anew it is at since the tap (reopen: 0 the tap's own). */
    fun wifiAt(step: Map<String, Any?>) { wifiStep = step + ("reopen" to wifiReopens) }

    /** How the tap's fast transfer ended: all its hotspots' audio and time. One that got some ended all (nothing left) or
     *  part, whatever the last hotspot did. */
    private fun wifiEnd(step: String, end: String) = wifiAt(mapOf("step" to step,
        "end" to if (wifiGot == 0) end else if (end == "all" || end == "none") "all" else "part", "s" to wifiGot * Bean.FRAME_MS / 1000, "ms" to wifiTook))

    /** After a fast transfer: the hotspot off, in case it is on still. */
    private fun wifiOff() {
        val back = if (wifiEnded > 0) io.monotonicNow() - wifiEnded else -1
        io.log("bean_wifi_back", "快传后蓝牙连回来了：离开热点后 ${back / 1000} s；电量 ${wifiBattery ?: "?"} → ${hw["battery"] ?: "?"}%",
            fields = mapOf("ms" to back, "battery_before" to wifiBattery, "battery" to hw["battery"], "recording" to recording))
        wifiStep?.takeIf { it["step"] == "back" }?.let {
            wifiStep = it + ("step" to "done")
            // the owner, 11-27: one that got all ends the stop it needed, the bean records again; failed or part: held (tap again)
            if (it["end"] == "all") startDone = false
        }
        try {
            val f = try { hotspot = true; ask(Bean.wifiOff(), 0x1A02, 5000) } finally { hotspot = false }
            timeline.closed(io.monotonicNow(), io.now())  // if the phone had not left it (the app went before the join)
            io.log("bean_wifi_off", "关了热点（1A/02，状态 ${f.status}，" + (if (f.payload.isEmpty()) "回复不带数据）" else "回复 ${Bean.hex(f.payload)}）"),
                fields = mapOf("reply" to Bean.hex(f.payload), "status" to f.status))
        } catch (e: IOException) {  // the next session sends it again, up to TRIES in all: a bean that never answers blocks no BLE sync
            if (++wifiOffs >= TRIES) {
                io.log("bean_wifi_off", "关热点 $wifiOffs 次都没等到回复（蓝牙先断了），不再发 1A/02", "warn", mapOf("tries" to wifiOffs))
                wifiOpen = false; wifiOffs = 0
            }
            // not a link lost (an IOException would start the bean on the next connection): a stop by hand holds, as at 1A/05
            throw Again("BLE went before 1A/02's answer")
        } catch (e: InterruptedException) { throw e }
        catch (e: Exception) { io.log("bean_wifi_off", "关热点没有回音（$e）", "warn", mapOf("error" to "$e")) }
        wifiOpen = false; wifiOffs = 0  // only now: BLE gone before the answer, the next session sends 1A/02 again
    }

    /** This bean's pieces still in the upload queue, by start. */
    private fun queued() = Uploader.queue(chunks).filter { Uploader.deviceOf(it) == tag }.map(Uploader::startMs)

    private fun clock() {
        val now = io.now()
        val tz = TimeZone.getDefault().getOffset(now) / 3_600_000
        try { ask(Bean.clock(now / 1000, tz), 0x01A6, 3000) }
        catch (e: Exception) { io.log("bean_clock", "对时没有回音（${e.message}），文件时间按豆子自己的钟", "warn") }
    }

    /** Every page of the bean's files: page by page until one adds none. */
    private fun list(): Bean.Listing {
        val all = LinkedHashMap<Long, Long>()
        var open = 0L
        for (page in 0 until 64) {
            val l = Bean.listing(ask(Bean.list(page), 0x1A0E).payload)
            if (page == 0) open = l.open
            val n = all.size
            l.files.forEach { all[it.first] = it.second }
            if (all.size == n) break
        }
        needList = false; listedAt = io.now()
        // listed at another length than when it went: the bean's clock gave a new file that id (a reset clock), read as any
        // other; one that holds no unit goes by the server's coverage after TRIES reads (unreadable())
        for ((id, ms) in all) gone[id]?.takeIf { ms != it }?.let { was ->
            io.log("bean_reuse", "文件 $id 删过（当时 ${was / 1000} s），现在列出 ${ms / 1000} s，长度不同：当新文件照常读", "warn",
                mapOf("file" to id, "was_ms" to was, "ms" to ms))
            gone.remove(id); saveGone()
        }
        ghosts.clear(); ghosts += all.keys.filter { it in gone && it != open }
        // the files as listed, each time that changes (iOS 12-09: a deleted file listed again went unseen); the one recorded by its id
        val said = all.map { (id, ms) -> if (id == open) listOf(id) else listOf(id, ms) }
        if (said != listSaid) {
            listSaid = said
            io.log("bean_list", if (all.isEmpty()) "豆子上没有文件" else "豆子上的文件：" + all.entries.joinToString("，") { (id, ms) ->
                "$id ${ms / 1000} s" + if (id == open) "（在录）" else if (id in ghosts) "（删过又列出）" else "" },
                fields = mapOf("files" to all.map { (id, ms) -> listOf(id, ms) }, "open" to open, "again" to ghosts.toList()))
        }
        // A just-closed file can be absent briefly. Keep its ranges until the server has every piece.
        val q = Uploader.queue(chunks).filter { Uploader.deviceOf(it) == tag }.map(Uploader::startMs) + io.refused()
        for (id in files.filter { (id, f) -> id !in all && id != open && (f.have.isEmpty() ||
            gap(f) == null && q.none { it in f.at(0) until f.at(f.total) }) }.keys) {
            val f = files.remove(id)!!
            if (id * 1000 >= since) {
                val missing = gap(f) != null
                io.log("bean_gone", "文件 $id 已不在豆子上，" + (if (missing) "手机还缺它的一部分" else "服务端都有了，清掉手机记录"),
                    if (missing) "warn" else null, mapOf("file" to id))
            }
        }
        save()
        return Bean.Listing(all.toList().filter { it.first !in ghosts }, open)
    }

    /** What the server has of the bean's closed files (GET /api/coverage; the owner, 11-23: only the first bind starts the
     *  account's audio, a later one is the bean handed between phones): had here too, so not read, not sent, and a file
     *  it has whole goes off the bean (prune()); audio begun before its first bind is not this account's (`since`). Of
     *  each span the server has, only what lies MARGIN_UNITS in from both its ends counts as had (two phones' anchors apart):
     *  at worst a few seconds are read again, never one the server lacks taken as had. All it lacks is read, whatever its
     *  cause (a trim's silence too: once read it is had, not read again). No answer: as before, nothing skipped. */
    private fun cover(c: Pair<Long, List<LongArray>>?) {
        val closed = listing.files.filter { it.first != listing.open }
        val margin = MARGIN_UNITS * Bean.FRAME_MS
        val (b, spans) = c ?: run {
            if (!coverFailed) io.log("bean_coverage", "问不到服务端已有哪些（离线，或服务端没有这个接口），照旧读、照旧删", "warn")
            coverFailed = true
            return
        }
        coverFailed = false
        bind = b; since = b
        var got = 0L
        for ((id, ms) in closed) {
            if (id * 1000 < since) continue
            val f = files[id] ?: F(id * 1000)
            val n = if (f.total >= 0) f.total else ms / Bean.FRAME_MS
            val was = covered(f)
            f.raw = spans.flatMap { units(f, it[0], it[1], n) }
            for (r in spans.flatMap { units(f, it[0] + margin, it[1] - margin, n) }) add(f, r[0], r[1])
            if (covered(f) > was) { files[id] = f; served += id; got += covered(f) - was }
        }
        if (got > 0) save()
        if (got == 0L && coverSaid) return
        coverSaid = true
        val left = lacking(pending())
        io.log("bean_coverage", "服务端已有 ${spans.size} 段：豆子上 ${closed.size} 个录完的文件里，新算作已有 ${got * Bean.FRAME_MS / 1000} s（不读、不传），" +
            "还缺 ${left * Bean.FRAME_MS / 1000} s", fields = mapOf("spans" to spans.size, "files" to closed.size,
            "had_s" to got * Bean.FRAME_MS / 1000, "lacking_s" to left * Bean.FRAME_MS / 1000, "first_bind" to b))
    }

    /** GET /api/coverage over the closed files, off the session's thread (io.detach()): cover() takes the answer. */
    private fun askCover() {
        coverAt = io.now()
        val closed = listing.files.filter { it.first != listing.open }
        val hi = closed.maxOfOrNull { (id, ms) -> id * 1000 + ms } ?: return
        val lo = closed.minOf { (id, _) -> files[id]?.at(0) ?: (id * 1000) }
        val margin = MARGIN_UNITS * Bean.FRAME_MS
        asking = true
        io.detach {
            // shortcut: files begun over a year before the newest (a bean's clock unset) are read as before; ask further if that matters
            var c: Pair<Long, List<LongArray>>? = null; var from = maxOf(lo - margin, hi + margin - 12 * 31 * 86_400_000L)
            do {  // the server answers 31 days at most at a time
                val to = minOf(from + 31 * 86_400_000L, hi + margin)
                val p = io.coverage(from, to)
                c = p?.let { it.first to c?.second.orEmpty() + it.second }
                from = to
            } while (c != null && from < hi + margin)
            answer = Answer(c)
        }
    }

    /** The units of `f` (of `n`) wholly in [a, b) (unix ms), by the anchors it is dated by: a range per anchor. */
    private fun units(f: F, a: Long, b: Long, n: Long): List<LongArray> {
        val by = listOf(longArrayOf(0, f.anchor)) + f.anchors
        return by.indices.mapNotNull { i ->
            val t = by[i][1]
            val s1 = if (i + 1 < by.size) by[i + 1][0] else n
            // before the anchor: the division rounds toward 0, up for a negative a - t, and lo is at least by[i][0] ≥ 0 anyway
            val lo = maxOf(by[i][0], (a - t + Bean.FRAME_MS - 1) / Bean.FRAME_MS)
            val hi = minOf(s1, (b - t) / Bean.FRAME_MS)
            if (lo < hi) longArrayOf(lo, hi) else null
        }
    }

    /** The oldest file begun since the bean was added here that this phone lacks units of. */
    private fun pending() = listing.files.filter { (id, _) -> id * 1000 >= since && id != listing.open && files[id]?.let { !done(it) } ?: true }
        .sortedBy { it.first }

    /** Units of these files the phone lacks. */
    private fun lacking(p: List<Pair<Long, Long>>) =
        p.sumOf { (id, ms) -> files[id]?.let { f -> maxOf(0L, (if (f.total >= 0) f.total else ms / Bean.FRAME_MS) - covered(f)) } ?: (ms / Bean.FRAME_MS) }

    /** Over Wi-Fi the bean sends on to the file's end, units the phone has too (header()): the file and unit the widest hole
     *  of these begins at, the older on a tie (11-24: each hotspot went on an old file's first 4 s, cover()'s margin, then
     *  6 h of units had, while 4.5 h lacking waited in the newest two). A file of unknown length is as long as listed.
     *  None, no hole but margins (hole() has one in a file of unknown length): those are BLE's (backlog()). */
    private fun widest(p: List<Pair<Long, Long>>): Pair<Long, Long>? {
        var best: Pair<Long, Long>? = null
        var most = 0L
        for ((id, ms) in p) {
            val f = files[id]
            if (f == null) { if (ms / Bean.FRAME_MS > most) { most = ms / Bean.FRAME_MS; best = id to 0L }; continue }
            val n = if (f.total >= 0) f.total else ms / Bean.FRAME_MS
            var at = 0L
            for (r in (f.have + f.raw).sortedBy { it[0] } + listOf(longArrayOf(n, n))) {  // margins are no hole (hole())
                if (r[0] - at > most) { most = r[0] - at; best = id to at }
                at = maxOf(at, r[1])
            }
        }
        return best
    }

    /** What of the bean's recording this phone lacks (the owner, 11-07: the app said 已同步 with 42 min on the bean, held
     *  back by the live page), in the status and its reports: `backlog_s`, how long until it is all here at the rate it
     *  went down lately (`backlog_eta_s`) and why it waits (`backlog_held`: `live`, the live
     *  page is open, plan()'s live_now; `recording`, it goes after the bean stops: files closed meanwhile, a file read
     *  live only); none: being read. A minute or less behind is no backlog (WATCHED_GAP_UNITS: the live page's own line). */
    private fun owe() {
        val open = if (recording) listing.open else 0L
        // units of the file being recorded, begun since the bean was added here
        var now = if (open != 0L && open * 1000 >= since) maxOf(0L, edge(open) - (files[open]?.let(::covered) ?: 0L)) else 0L
        if (now <= WATCHED_GAP_UNITS) now = 0
        val closed = lacking(pending())
        // closed files given up for a day (tried()): out of pending(), still lacking (11-19's file said 已同步)
        val stuck = lacking(listing.files.filter { (id, _) -> id * 1000 >= since && id != listing.open && files[id]?.let { gap(it) != null && io.now() < it.wait } == true })
        // the rate is the backlog's own over 1–3 min, reconnects and units had included (iOS 11-23 11:25: 3.3 times real
        // time, one read's speed said 6–10; after Wi-Fi, Wi-Fi's 116)
        val t = io.now()
        while (shrunk.isNotEmpty() && t - shrunk.first()[0] > 180_000) shrunk.removeFirst()
        shrunk.addLast(longArrayOf(t, now + closed))
        val (at, was) = shrunk.first()
        val rate = if (t - at >= 60_000) (was - now - closed) * Bean.FRAME_MS.toDouble() / (t - at) else null
        // the count alone (not fallback()'s 10 min): the chip says 等停录后补 while read live only, its realtime=0 retry is plan()'s
        counted = Counted(now, if (recording) closed else 0, if (recording) 0 else closed, stuck, io.watched(), (fills[open]?.first ?: 0) >= TRIES, rate)
        val l = sync
        owed = if (l["owed_s"] as Long > 0) mapOf("backlog_s" to l["owed_s"], "backlog_eta_s" to l["eta_s"], "backlog_held" to l["held"]) else emptyMap()
        if (l["held"] != null || owed.isEmpty()) shrunk.clear()  // the next catch-up measured afresh
    }

    private fun backlog(): Xfer? {
        val p = pending()
        if (p.isEmpty()) {
            if (caught > 0) io.log("sync", "补传 ${caught * Bean.UNIT / 1024} KB，用时 ${(io.now() - caughtSince) / 1000} s")
            caught = 0; syncDoneKb = 0; syncTotalKb = 0
            return null
        }
        if (caught == 0L) caughtSince = io.now()
        val left = lacking(p)
        syncTotalKb = (caught + left) * Bean.UNIT / 1024; syncDoneKb = caught * Bean.UNIT / 1024
        // holes first, margins last (hole()): on BLE once no file has a hole, the bean idle; never over Wi-Fi (on to the end)
        val real = p.firstOrNull { (id, _) -> files[id]?.let { hole(it) != null } ?: true }
        if (overWifi && real == null) return null
        val (id, from) = (if (overWifi) widest(p) else real?.let { (id, _) -> id to (files[id]?.let(::hole) ?: 0L) }
            ?: (p.first().first to (files[p.first().first]?.let(::gap) ?: 0L))) ?: return null
        val f = files[id]
        // read live only, its length never came (11-19: code 2 four times, asked where the phone's units end; the review:
        // past its end): from the phone's last unit, so the header says it, and one the phone has whole is so (deleted then)
        return Xfer(id, false, if ((f?.total ?: 0) < 0 && from > 0) (if (f!!.fromStart) 0 else from - 1) else from)
    }

    /** The file being recorded, from where the phone lacks it (the owner, 10-27). realtime=0 reads it from the offset at
     *  about twice real time, then goes on live with no end (10-27 probe); realtime=1 starts where the bean is, whatever
     *  the offset. While the live page is open a tail hole of up to a minute is read first, a longer one is left until
     *  the page closes (watched_end) and live starts now; else the holes go oldest first, each cut where a long stretch the phone has begins
     *  (rest(); the link goes, the next hole from its own offset), then the tail, which carries on live. */
    private fun plan(open: Long): Xfer {
        val f = files[open]
        val tail = f?.have?.lastOrNull()?.get(1) ?: 0L  // the first unit after the phone's latest stretch
        val gap = f?.let(::gap) ?: tail  // all of it here (its length known): nothing older to fill, on from the tail
        val watched = io.watched()
        val edge = edge(open)
        val mine = open * 1000 >= since  // a file begun before the bean was added here: live only, its start is not this phone's
        val fallback = fallback(open)  // realtime=0 came to nothing TRIES times: live, the holes after stop
        val x = when {
            !mine || fallback -> Xfer(open, true, tail, realtime = true)  // not for the page: the page closing never ends it
            watched -> Xfer(open, true, tail, realtime = edge - tail > WATCHED_GAP_UNITS, watched = true)
            gap < tail -> Xfer(open, true, gap).also { it.until = rest(f!!, gap) }
            else -> Xfer(open, true, tail)
        }
        val older = x.from < tail
        val hole = if (older) f!!.have.first { it[0] > x.from }[0] - x.from else maxOf(0L, edge - tail)
        val reason = if (mine && fallback) "live_fallback" else if (x.realtime) "live_now" else if (watched) "tail_short"
            else if (older) "fill_hole" else "fill_tail"
        val s = hole * Bean.FRAME_MS / 1000
        io.log("bean_xfer", "实时文件 $open 从单元 ${x.from} 起" + when (reason) {
            "live_now" -> "直接实时（realtime=1）：" + if (mine) "实时页开着，尾部缺 $s s，超过 1 分钟，留到以后补" else "文件在豆子加到这台手机前就开始了"
            "live_fallback" -> "直接实时（realtime=1）：realtime=0 取不到或追不上实时，这个文件改回实时，缺的停录后补"
            "tail_short" -> "补尾部 $s s（realtime=0）：实时页开着，不超过 1 分钟，补上接着实时"
            "fill_hole" -> "补前面的洞 $s s（realtime=0）" + if (x.until > 0) "，单元 ${x.until} 起手机已有，到那里断开" else "，补完接着实时"
            else -> "补尾部 $s s（realtime=0），补上接着实时"
        }, fields = mapOf("file" to open, "realtime" to x.realtime, "reason" to reason, "from" to x.from, "hole_units" to hole,
            "hole_ms" to hole * Bean.FRAME_MS, "watched" to watched))
        return x
    }

    /** The unit the bean is at in the file it records, by the phone's clock (a pause would put it early). */
    /** A realtime=0 read of the file being recorded that does not gain on it never gets to live: 11-07/08 the bean sent it
     *  at 0.67 of real time for hours (one unit a notification, 33 a second; the same bean's closed files 5 times faster;
     *  nothing in 1A/07 sets a rate), the server's audio ever later. Each minute of such a read: (units behind, its pace)
     *  when still over a minute behind and no nearer than a minute before (then live_fallback: realtime=1, the holes after
     *  the stop), else null. */
    private fun slow(x: Xfer): Pair<Long, Double>? {
        val now = io.now()
        if (!x.live || x.realtime || x.last < 0 || paused) { x.gainAt = 0; return null }
        val behind = edge(x.file) - x.last - 1
        if (x.gainAt == 0L) { x.gainAt = now; x.gainBehind = behind; x.gainLast = x.last; return null }
        if (now - x.gainAt < 60_000) return null
        val pace = (x.last - x.gainLast) * Bean.FRAME_MS.toDouble() / (now - x.gainAt)
        val stuck = behind > WATCHED_GAP_UNITS && behind >= x.gainBehind
        x.gainAt = now; x.gainBehind = behind; x.gainLast = x.last
        return if (stuck) behind to pace else null
    }

    /** What may slow a live read, logged with bean_lag and too_slow (11-08: 0.67 for hours, cause unknown; a Bluetooth
     *  headset in call mode that day?): the phone's side (Io.phoneState), the bean's battery and case, units a second. */
    private fun diag(unitsS: Double): Map<String, Any?> = io.phoneState() +
        listOf("battery", "charge", "case_battery", "case_charging").associate { "bean_$it" to hw[it] } +
        ("units_s" to Math.round(unitsS * 10) / 10.0)

    /** The unit the bean is at in the file it records, by the phone's clock less its pauses seen (one before the
     *  connection would put it early). */
    private fun edge(file: Long): Long {
        val f = files[file]
        return maxOf(0L, ((if (paused) pausedAt else io.now()) - (f?.latest ?: (file * 1000)) - (f?.pausedMs ?: 0)) / Bean.FRAME_MS)
    }

    private fun begin(x: Xfer) {
        xfer = x; x.at = io.now(); x.seen = x.at; x.fresh = x.at; marked = false
        if (x.live && liveFile != x.file) { liveFile = x.file; liveSeen = x.at }
        if (!overWifi) state = say(if (x.live) "joining" else "beanIdle")
        if (x.live) { syncDoneKb = 0; syncTotalKb = 0 }  // a backlog waits while the bean records
        send(if (overWifi) Bean.wifiTransfer(x.file, x.from * Bean.UNIT) else Bean.transfer(x.file, x.from * Bean.UNIT, x.realtime))
    }

    /** Closed files still to fetch. The bean reads them only after recording stops. */
    private fun older() = pending().isNotEmpty()

    /** Release legacy holds while recording: even closed-file backlog cannot be fetched then. After a stop,
     *  finish reading it first. Already-cut older pieces must be uploaded before letting go in either case. */
    private fun settle() {
        if (!recording && older()) return
        val q = Uploader.queue(chunks).filter { Uploader.deviceOf(it) == tag }.map(Uploader::startMs)
        io.held()?.let { h -> if (q.none { it < h + HOLD_MARGIN_MS }) { io.hold(null); io.log("hold", "旧录音不再压住定稿") } }
        if (!recording && xfer == null && pendingEnd > 0 && q.isEmpty()) {
            io.log("end", "录音到 ${SimpleDateFormat("HH:mm:ss", Locale.US).format(Date(pendingEnd))} 结束，都上传了：告诉服务端", fields = mapOf("at" to pendingEnd))
            io.end(pendingEnd); pendingEnd = 0; save()
        }
    }

    /** Files the server has whole: begun since the bean was added here, closed on the bean, every unit on the phone and
     *  every piece of them taken by the server (none queued still, none refused). */
    private fun confirmed(): List<Long> {
        val q = Uploader.queue(chunks).filter { Uploader.deviceOf(it) == tag }.map(Uploader::startMs) + io.refused()
        return listing.files.map { it.first }.filter { id ->
            val f = files[id]
            f != null && id * 1000 >= since && id != listing.open && gap(f) == null && q.none { it in f.at(0) until f.at(f.total) }
        }
    }

    /** The files the server has whole go off the bean, one at a time, each once (the owner, 10-25: what stays on it can
     *  be read by anyone near while no phone is connected; Feishu deletes too). An unclear answer leaves the file. */
    private fun prune() {
        for (id in confirmed() + ghosts.toList() - kept) {
            if (BeanDebug.keepFiles) {  // SU-722: nothing noted, so with it off the next prune() deletes as ever
                if (BeanDebug.firstKept(id)) io.log("bean_delete", "keep_files 开着，豆子上的文件 $id 没删", fields = mapOf("file" to id, "keep_files" to true))
                continue
            }
            val again = id in ghosts
            if (again) kept += id  // listed again after it went: once an app run, whatever the answer
            deletable = setOf(id)
            try { ask(Bean.delete(id, deletable), Bean.DELETE, 3000) }  // the SDK's 3 s
            catch (e: Exception) {
                kept += id
                io.log("bean_delete", if (again) "豆子上又列出的文件 $id 没删掉（${e.message}），不再要它" else "豆子上的文件 $id 没删掉（${e.message}），留在豆子上",
                    "warn", mapOf("file" to id, "again" to again))
                continue
            } finally { deletable = emptySet() }
            if (again) {
                ghosts -= id
                io.log("bean_delete", "豆子上又列出的文件 $id 再删了一次：服务端都有了", fields = mapOf("file" to id, "again" to true))
                continue
            }
            val f = files[id]!!
            forget(id)
            val other = id in served  // some of it from the server's coverage: another phone's, or this one's before
            io.log("bean_delete", "豆子上的文件 $id 删了：服务端都有了${if (other) "（有的是服务端原有的）" else ""}（${f.total} 个单元，${f.total * Bean.FRAME_MS / 1000} 秒）",
                fields = mapOf("file" to id, "units" to f.total, "s" to f.total * Bean.FRAME_MS / 1000, "coverage" to other))
        }
    }

    /** A file deleted off the bean (prune(), debug()): noted as gone, as a bean lists such a file again hours after
     *  (list()), and out of what the phone keeps. */
    private fun forget(id: Long) {
        (listing.files.firstOrNull { it.first == id }?.second ?: files[id]?.let { it.total * Bean.FRAME_MS })?.let { gone[id] = it; saveGone() }
        files.remove(id)
        listing = Bean.Listing(listing.files.filter { it.first != id }, listing.open)
        save()
    }

    private fun take(f: Bean.Frame) {
        val x = xfer
        val p = f.payload
        when (f.cmd) {
            0x1A07 -> if (x != null && (x.key == null || x.rekey)) {
                val again = x.rekey
                x.rekey = false
                header(x, f)
                // asked again (reconnect_s, reasks) and not answered 0 (code 4: busy still): it ends here, not read through
                if (again && xfer !== x) io.log("bean_wifi_reask", "Wi-Fi 上再要文件 ${x.file} 时豆子没给（状态 ${f.status}，回复 ${Bean.hex(f.payload.takeLast(1).toByteArray())}），这次读到单元 ${x.last} 为止，不是读完",
                    "warn", mapOf("file" to x.file, "seq" to x.last, "status" to f.status, "code" to (f.payload.lastOrNull()?.toInt()?.and(255) ?: -1)))
            }
            0x1A08, 0x1A12 -> if (x?.key != null) Bean.slices(p).forEach { unit(x, it) }
            0x1A0A -> if (x != null && (p.size < 9 || Bean.u32(p, 5).let { it == 0L || it == x.file })) {
                val result = p.getOrNull(0)?.toInt()?.and(255) ?: 0
                complete(x, result)
                // over Wi-Fi, a file read whole: answered, and the next asked for 600 ms on (Feishu's SDK)
                if (overWifi && result == 0) { send(Bean.wifiDone()); quietUntil = maxOf(quietUntil, io.now() + WIFI_DONE_MS) }
            }
            0x1A06 -> if (p.size >= 4) {  // a new file: recording began, or the bean went on in the next file
                val open = Bean.u32(p, 0)
                val naturalRollover = x != null && liveFile == x.file && recording && !paused
                paused = false
                if (x != null && x.live && x.file != open) {
                    // The bean may skip 1A/0A at rollover: flush as usual, fetch the old tail after stop.
                    complete(x, 0, "；豆子开始录新文件 $open，缺的停录后补传")
                    liveAgain = 0
                    throw Again("file ${x.file}: rolled over to $open", naturalRollover = naturalRollover)
                }
                if (x != null && !x.live) {
                    // Recording began mid catch-up: the bean sends no more of it. Live at once on a new connection, not a try.
                    flush()
                    io.log("bean_xfer", "豆子开始录音，补传文件 ${x.file} 停在单元 ${maxOf(x.last + 1, x.from)}，停录后接着补",
                        fields = mapOf("file" to x.file, "open" to open, "units" to x.units, "last" to x.last))
                    xfer = null
                    liveAgain = 0
                    save()
                    throw Again("file ${x.file}: the bean began recording $open")
                }
                recording = true
                listing = Bean.Listing(listing.files, open)
                io.log("bean_file", "豆子开始录新文件 ${listing.open}", fields = mapOf("file" to listing.open, "pre" to (p.getOrNull(if (p.size > 8) 8 else 4)?.toInt() ?: -1)))
            }
            0x1882 -> when (p.getOrNull(0)?.toInt()) {  // the bean's button: 0 stopped, 1 recording, 2 paused
                0 -> {
                    if (paused) x?.let { it.seen += io.now() - maxOf(pausedAt, it.seen) }  // stopped from a pause: the pause is no silence of the read's 30 s
                    liveFile = 0; paused = false; recording = false; startDone = true; io.log("bean_stop", "豆子停止录音")
                    keepPause(0)  // stopped from the button: nothing to start at the pause's end
                    needList = true  // the file just closed: a catch-up now, though no read is on (a refused live read's wait)
                    // 11-23: a live read still behind (realtime=0 from unit 0, 3.6 h) went on after the stop unseen: no
                    // syncTotal, no log, no stall guard. The file is closed now: the rest as its catch-up on a new connection.
                    if (x != null && x.live && !x.realtime && x.first >= 0 && x.lag == null) {  // a read from behind: units came, not caught up yet
                        complete(x, 0, "；豆子停录时还没追上实时，断开重连，剩下的按补传接着取")
                        throw Again("file ${x.file}: the bean stopped, the rest as a catch-up")
                    }
                }
                1 -> {
                    if (!recording) needList = true
                    pausedNow(false); recording = true; io.log("bean_record", "豆子开始录音")
                    keepPause(0)  // going on (the pause's end, or the button)
                }
                2 -> { pausedNow(true); startDone = true; io.log("bean_pause", "豆子暂停录音") }
            }
            0x0103 -> if (p.size >= 2) hw = hw + mapOf("battery" to Bean.pct(p[0]), "case_battery" to Bean.pct(p[1]))
            0x0104 -> if (p.isNotEmpty()) {
                hw = hw + mapOf("charge" to if (p[0] == 1.toByte()) "charging" else "battery") +
                    (p.getOrNull(1)?.let { mapOf("case_charging" to (it == 1.toByte())) } ?: emptyMap())
            }
            else -> if (unknown.add(f.cmd)) io.log("bean_frame", "豆子发来 %02X/%02X（%d B），不认识，略过".format(f.type, f.id, p.size))
        }
    }

    private fun header(x: Xfer, fr: Bean.Frame) {
        if (!fr.ok) return failed(x, "status ${fr.status}")
        val h = Bean.header(key, fr.payload)
        if (h.file != x.file) return failed(x, "it answered with file ${h.file}")
        when (h.code) {
            0 -> {
                x.key = h.key; x.nonce = h.nonce; if (!x.live) { busy = 0; files[x.file]?.busy = 0 }
                if (x.live) liveSeen = io.now()
                if (!x.live || h.size != 0xFFFFFFFFL) {
                    if (h.size % Bean.UNIT != 0L) return failed(x, "file of ${h.size} B")
                    file(x.file, x.file * 1000).let { f ->
                        f.total = h.size / Bean.UNIT
                        if (!x.live && !overWifi && !x.debug) x.until = rest(f, x.from)  // over Wi-Fi a cut would cost more than the rest
                        // the phone has it all (a length-unknown file shorter on the bean, 11-08): cut now, not all of it sent again
                        if (!x.live && !overWifi && !x.debug && gap(f) == null) { x.until = x.from; x.cut = true }
                    }
                }
                io.trace("file", mapOf("file" to x.file, "key" to Bean.hex(h.key!!), "nonce" to Bean.hex(h.nonce), "size" to h.size))
            }
            3 -> if (x.live) failed(x, "code 3")  // the file being recorded goes on: never its end
                else { file(x.file, x.file * 1000).let { if (it.total < 0) it.total = maxOf(if (has(it, x.from)) x.from + 1 else x.from, gap(it) ?: 0) }; xfer = null; save() }  // nothing after `from`: all of it is here
            // 11-08: live had 14,340 units, the bean's file 12,000, refused past its end: its length from unit 0, not a try
            2 -> if (!x.live && x.from > 0 && file(x.file, x.file * 1000).total < 0) {
                io.log("bean_xfer", "补传文件 ${x.file} 从单元 ${x.from} 要被拒（code 2），长度不明：从单元 0 再要一次取长度", fields = mapOf("file" to x.file, "from" to x.from))
                files[x.file]!!.fromStart = true; xfer = null
            } else failed(x, "code 2")
            1 -> { file(x.file, x.file * 1000).tries = DAY_TRIES - 1; failed(x, "no such file") }  // its last try today
            4 -> {  // still at the transfer before (10-25: asked 2 ms after its end): again in a moment, not a try
                if (busy++ == 0) io.log("bean_xfer", "${if (x.live) "实时" else "补传"}文件 ${x.file} 豆子还忙（code 4），稍后再要", fields = mapOf("file" to x.file))
                quietUntil = io.now() + minOf(5000L, PACE_MS * busy)
                xfer = null
                // its own 20 in a row over BLE (about a minute and more; Wi-Fi's and live reads' not counted): a read that
                // brought nothing, and a new connection, the bean perhaps stuck in a transfer before
                if (!x.live && !overWifi) file(x.file, x.file * 1000).let { f ->
                    if (++f.busy >= 20) { f.busy = 0; unreadable(x); throw Again("file ${x.file}: busy (code 4) 20 times") }
                }
            }
            else -> failed(x, "code ${h.code}")
        }
    }

    private fun failed(x: Xfer, why: String) {
        io.log("bean_xfer", "${if (x.live) "实时" else "补传"}文件 ${x.file} 没开始：$why", "warn",
            mapOf("file" to x.file, "from" to x.from, "realtime" to x.realtime))
        if (x.live) { liveAgain = io.now() + 30_000; missed(x) } else if (!x.debug) tried(x.file, file(x.file, x.file * 1000))
        xfer = null
        save()
    }

    /** A read of a closed file over BLE that brought no unit (its header and none in 30 s, 20 code 4s in a row). TRIES in
     *  a row: the bean does not give it. The server's spans lacking at most MARGIN_UNITS of it: had (gone), deleted once
     *  more, never read or counted again; else it waits a day (as tried()), the device page saying the bean's file cannot
     *  be read, the backlog, the fast transfer and unbinding not held by it. */
    private fun unreadable(x: Xfer) {
        if (x.live || overWifi || x.debug) return
        val f = file(x.file, x.file * 1000)
        if (++f.empty < TRIES) return save()
        f.empty = 0
        val n = if (f.total >= 0) f.total else (listing.files.firstOrNull { it.first == x.file }?.second ?: 0L) / Bean.FRAME_MS
        val lack = maxOf(0L, n - f.raw.sumOf { it[1] - it[0] })
        val s = lack * Bean.FRAME_MS / 1000
        if (n > 0 && f.raw.isNotEmpty() && lack <= MARGIN_UNITS) {
            gone[x.file] = listing.files.firstOrNull { it.first == x.file }?.second ?: (n * Bean.FRAME_MS); saveGone()
            ghosts += x.file; files.remove(x.file)
            listing = Bean.Listing(listing.files.filter { it.first != x.file }, listing.open)
            io.log("bean_xfer", "补传文件 ${x.file} 连着 $TRIES 次没读出单元，服务端都有（只缺 $s s）：当作已有，删一次，不再要它", "warn",
                mapOf("file" to x.file, "lack_s" to s, "gone" to true))
        } else {
            f.tries = 0; f.wait = io.now() + 86_400_000
            io.log("bean_xfer", "补传文件 ${x.file} 连着 $TRIES 次没读出单元，服务端还缺 $s s：豆子上这个文件读不出来，明天再试", "error",
                mapOf("file" to x.file, "lack_s" to s, "gone" to false))
        }
        save()
    }

    /** A read of a closed file that left it short: a try. Over Wi-Fi one of its own for this fast transfer, so Wi-Fi going
     *  wrong leaves BLE all of its tries (iOS #262 review: four taps the bean did not answer over Wi-Fi left a file unread). */
    private fun tried(id: Long, f: F) {
        if (overWifi) f.wifiTries++ else {
            f.tries++
            // 11-19: refused four times in 0.27 s, then never asked again: each ask waits longer, up to 5 s, as for code 4
            quietUntil = maxOf(quietUntil, io.now() + minOf(5000L, PACE_MS * f.tries))
        }
        val n = if (overWifi) f.wifiTries else f.tries
        if (n != if (overWifi) TRIES + 1 else DAY_TRIES) return
        if (!overWifi) { f.tries = 0; f.wait = io.now() + 86_400_000 }  // the next day, its tries anew
        io.log("bean_xfer", "文件 $id 从单元 ${gap(f) ?: -1} 起${if (overWifi) "在 Wi-Fi 上" else ""}取了 $n 次仍不全，" +
            (if (overWifi) "这次快传不再取它，留给蓝牙" else "取不到，明天再试"), if (overWifi) "warn" else "error", mapOf("file" to id, "gap" to (gap(f) ?: -1), "wifi" to overWifi))
    }

    /** A realtime=0 read of the open file came to nothing: refused, no answer, no unit in 30 s, or cut with its hole
     *  where it was (the bean did not honour the offset). After TRIES in a row (a read from its offset clears them:
     *  first()) that file is read realtime=1, as before (plan()). */
    private fun missed(x: Xfer) { if (x.live && !x.realtime) fills[x.file] = ((fills[x.file]?.first ?: 0) + 1) to io.now() }

    /** The file being recorded is read live only (plan()): TRIES misses, the last under FILL_MS ago. After that one
     *  realtime=0 read again (the review's D: one too_slow held a file live only for hours, till the app restarted). */
    private fun fallback(open: Long) = fills[open]?.let { (n, at) -> n >= TRIES && io.now() - at < FILL_MS } ?: false

    private fun file(id: Long, anchor: Long) = files.getOrPut(id) { F(anchor) }

    private fun unit(x: Xfer, s: Bean.Slice) {
        if (x.debug && x.until >= 1 && s.seq >= x.until) return  // past the debug read's `to`, in the same notification
        val audio = Bean.opus(x.key!!, x.nonce, s)
        io.trace("unit", mapOf("file" to x.file, "seq" to s.seq, "flags" to s.flags, "enc" to Bean.hex(s.data), "opus" to Bean.hex(audio)))
        if (x.first < 0) first(x, s, audio)
        val f = files[x.file]!!
        if (x.last >= 0 && s.seq > x.last + 1) {  // units the bean did not send: the file has a hole, asked for again later
            x.lost += s.seq - x.last - 1
            x.holes += longArrayOf(x.last + 1, s.seq)
            if (overWifi) wifiLost += s.seq - x.last - 1
            io.log("bean_gap", "文件 ${x.file} 缺单元 ${x.last + 1}..${s.seq - 1}（${(s.seq - x.last - 1) * Bean.FRAME_MS} ms）", "warn",
                mapOf("file" to x.file, "from" to x.last + 1, "to" to s.seq))
        }
        val now = io.now()
        val late = now - x.seen - (s.seq - x.last) * Bean.FRAME_MS
        // the bean paused mid-file (the app never asks it to) or the link stalled; a unit sent again (seq ≤ the highest seen)
        // is not late, else a resend logs one warn per unit (11-08 16:42 would have been ~20,000)
        if (x.live && x.last >= 0 && s.seq > x.last && late > 5000)
            io.log("bean_gap_time", "文件 ${x.file} 实时单元 ${x.last}→${s.seq} 之间过了 ${(now - x.seen) / 1000} s：豆子若暂停过，" +
                "之后的单元按序号排会早 ${late / 1000} s", "warn", mapOf("file" to x.file, "seq" to s.seq, "late_ms" to late))
        if (x.live && x.last >= 0 && s.seq <= x.last && !x.resent) {  // 11-08 16:42 (iOS): 20704→0, then 41 s behind all along
            x.resent = true
            io.log("bean_xfer", "实时文件 ${x.file} 豆子从单元 ${x.last} 退回到 ${s.seq} 重发：这次传输之后的单元不再用来对钟", "warn",
                mapOf("file" to x.file, "from" to x.last, "to" to s.seq))
        }
        val back = x.last >= 0 && s.seq <= x.last
        val filled = back && x.fill(s.seq)  // into a hole it skipped: sent late, not again
        val again = back && !filled
        if (filled) { x.filled++; if (overWifi) wifiLost-- }
        if (again) x.againSince++ else { x.fresh = now; x.againSince = 0 }
        if (x.reconnected > 0 && !again) {  // the new socket brought units new to it (SU-758: does the bean go on there?)
            io.log("bean_wifi_resumed", "Wi-Fi 上同一个热点新开 WebSocket（第 $wifiReconnected 次）后 ${now - x.reconnected} ms 收到单元 ${s.seq}",
                fields = mapOf("file" to x.file, "seq" to s.seq, "reconnect" to wifiReconnected, "ms" to now - x.reconnected))
            x.reconnected = 0
        }
        x.units++; x.last = maxOf(x.last, s.seq); x.seen = now
        if (overWifi) wifiUnits++
        if (again) { x.again++; if (overWifi) wifiAgain++ }
        if (x.live) {
            liveSeen = now; liveStalled = false; busy = 0
            // the link can slow to a fraction of real time and stay up (iOS in the background, 10-28): how far behind, once
            // the transfer has caught up (a realtime=0 read starts behind by the hole it fills)
            if (!x.resent) reanchor(x, f, s.seq, now - (s.seq + 1) * Bean.FRAME_MS)
            val lag = now - f.at(s.seq + 1)
            if (x.lag != null || lag <= 10_000) {
                x.lag = lag
                if (if (lagging) lag <= 10_000 else lag > 60_000) {
                    lagging = !lagging
                    val fields = mapOf("file" to x.file, "seq" to s.seq, "lag_s" to lag / 1000)
                    io.log("bean_lag", "实时文件 ${x.file} " + if (lagging) "落后 ${lag / 1000} s" else "追上了，落后 ${lag / 1000} s",
                        if (lagging) "warn" else null,
                        if (lagging) fields + diag((s.seq - x.first + 1) * 1000.0 / maxOf(1L, now - x.firstAt)) else fields)
                }
            }
        }
        if (s.flags and 4 != 0) f.total = s.seq + 1
        val dupe = has(f, s.seq) || runFile == x.file && s.seq in runFrom until runFrom + run.size
        val mark = s.flags and 1 != 0
        if (mark && !marked && !dupe) io.log("mark", "双击标记", fields = mapOf("file" to x.file, "seq" to s.seq), at = f.at(s.seq))
        marked = mark  // also on units had already: a mark that goes on past them is not a new one
        if (x.until in 1..s.seq + 1) x.cut = true
        // counted kept or not: a debug read with no upload (12-13 N5, iOS) said 0 of ~42,000 sent again
        if (dupe) { x.dupes++; if (overWifi) wifiDupes++ } else if (!again && overWifi) wifiNew++
        if (!x.keep || dupe) return
        val n = run.size  // a piece is dated by one anchor
        if (run.isNotEmpty() && (runFile != x.file || s.seq != runFrom + n || f.at(s.seq) != f.at(runFrom) + n * Bean.FRAME_MS)) flush()
        if (run.isEmpty()) { runFile = x.file; runFrom = s.seq; if (x.live) step(x, f, s.seq) }
        run += audio
        if (!x.live) { caught++; syncDoneKb = caught * Bean.UNIT / 1024 }
        // off the target (step()): a live piece ends at 5 s, the next one a step nearer, whatever the slice (iOS in the
        // background 20 s, Android with the screen off 60 s: a step a piece could not keep up with 750 ppm)
        val owed = x.target?.let { kotlin.math.abs(it - f.latest) >= 5 } ?: false
        if (run.size >= if (!x.live) Bean.PIECE_UNITS else if (owed) minOf(io.liveUnits(), STEP_UNITS) else io.liveUnits()) flush()
    }

    /** The bean's units do not keep the phone's time (#233: up to 750 ppm slow for half an hour, then on time, 2–3 s over
     *  six hours): while live the file's anchor is measured each half minute. A unit never comes before its end, so the
     *  fastest one of a half minute (`est`: now − (seq + 1) × 20 ms) says it; when two halves in a row agree within
     *  50 ms the units come as recorded (not a fill catching up, not a link slowed to a fraction) and that is the target. */
    private fun reanchor(x: Xfer, f: F, seq: Long, est: Long) {
        if (x.half < 0 || seq < x.half) { x.half = seq; x.fastest = est; x.before = null; return }
        x.fastest = minOf(x.fastest, est)
        if (seq - x.half + 1 < CLOCK_UNITS) return
        val b = x.before
        if (b != null && kotlin.math.abs(x.fastest - b) <= 50) {
            val d = x.fastest - f.latest
            val now = io.now()
            if (kotlin.math.abs(d) >= 200 || kotlin.math.abs(d) >= 20 && now - x.clockSaid >= 600_000) {  // a jump, else at most once in 10 min
                x.clockSaid = now
                io.log("bean_clock", "文件 ${x.file} 到单元 $seq 按序号排比手机的钟${if (d >= 0) "早" else "晚"} ${kotlin.math.abs(d)} ms，之后的块逐段对齐",
                    fields = mapOf("file" to x.file, "seq" to seq, "ms" to d))
            }
            x.target = x.fastest
        }
        x.before = x.fastest; x.half = seq + 1; x.fastest = Long.MAX_VALUE
    }

    /** A live piece begins at `seq`: from it on the file is dated a step nearer the target, at most 9 ms so the server's
     *  decoder goes on from the piece before (audio.before(): a join within 10 ms, else a click), at once when 0.2 s or
     *  more off. Units before keep their dates, a hole among them filled later too.
     *  ponytail: what is read on return from an absence (the tail before live) goes by the anchor from before it, off by
     *  what the bean drifted meanwhile (≤ 750 ppm × the absence); extrapolate by the last rate if that matters. */
    private fun step(x: Xfer, f: F, seq: Long) {
        val t = x.target ?: return
        if (seq <= (f.anchors.lastOrNull()?.get(0) ?: 0)) return
        val d = t - f.latest
        if (kotlin.math.abs(d) < 5) return
        val move = if (kotlin.math.abs(d) >= 200) d else d.coerceIn(-9L, 9L)
        if (move > 0) f.pausedMs = maxOf(0L, f.pausedMs - move)  // the anchor past a pause: edge() goes by it alone
        f.anchors += longArrayOf(seq, f.latest + move)
    }

    /** A transfer's first unit: establish the file's anchor. Live never holds finals: backlog is read only after stop. */
    private fun first(x: Xfer, s: Bean.Slice, audio: ByteArray) {
        x.first = s.seq; x.firstAt = io.now()
        if (x.live && !x.realtime && s.seq == x.from) fills.remove(x.file)  // the bean honoured the offset: misses start again
        val now = io.now()
        val byId = x.file * 1000
        val est = now - s.seq * Bean.FRAME_MS
        if (x.file !in files) {
            val phone = x.realtime && est - byId in -2000L..3000L  // realtime=0 starts behind: its first unit is not now
            file(x.file, if (phone) est else byId)
            if (x.realtime) io.log("bean_clock", "文件 ${x.file} 的起点按${if (phone) "手机" else "豆子"}的钟：豆子的钟比手机${if (est >= byId) "慢" else "快"} ${kotlin.math.abs(est - byId)} ms",
                fields = mapOf("file" to x.file, "ms" to est - byId))
        }
        files[x.file]!!.empty = 0
        io.log("bean_xfer", "${if (x.live) "实时" else "补传"}文件 ${x.file} 开始：首单元 ${s.seq}（请求从 ${x.from} 起），Opus 配置 ${(audio.getOrNull(0)?.toInt() ?: 0) and 255 shr 3}",
            fields = mapOf("file" to x.file, "seq" to s.seq, "from" to x.from, "realtime" to x.realtime, "toc" to ((audio.getOrNull(0)?.toInt() ?: 0) and 255)))
        if (x.live) { state = say("connected"); io.liveFrom(files[x.file]!!.at(s.seq) - HOLD_MARGIN_MS) }
    }

    private fun complete(x: Xfer, result: Int, why: String = "") {
        flush()
        xfer = null
        quietUntil = io.now() + PACE_MS
        val f = files[x.file]
        // what of it never came, to where it was to end (the debug read's `to`, rest()'s cut, else the file's end): null unknown
        val end = if (x.until >= 1) x.until else f?.total ?: -1
        val short = if (x.cut) 0L else if (end > 0) maxOf(0L, end - maxOf(x.last + 1, x.from)) else null
        if (overWifi && short != null) wifiShort += short
        io.log("bean_xfer", "${if (x.live) "实时" else "补传"}文件 ${x.file} ${if (x.cut) "缺的取到了" else "传完（结果 $result）"}：${x.units} 个单元，seq ${x.first}..${x.last}，" +
            "重复 ${x.dupes}，豆子重发 ${x.again}，缺 ${x.lost - x.filled}" + (if (x.filled > 0) "（跳过后补回 ${x.filled}）" else "") +
            (short?.let { "，没来 $it" } ?: "") + "，用时 ${(io.now() - x.at) / 1000} s" +
            (if (x.cut) "；单元 ${x.until} 起的一段手机已有，断开连接让豆子停下，缺的再从各自的位置要" else "") + why,
            if (result == 0 && x.lost == 0L && x.again == 0) null else "warn",
            // lost: skipped and not sent later; filled: skipped, sent later. Uploading, dupes has the units sent again too
            mapOf("file" to x.file, "units" to x.units, "first" to x.first, "last" to x.last, "dupes" to x.dupes, "again" to x.again,
                "lost" to x.lost - x.filled, "filled" to x.filled,
                "short" to short, "result" to result, "cut" to x.cut))
        if (x.live) {
            listing = Bean.Listing(listing.files, 0); needList = true; askedAt = 0  // recording on? the info says
            if (x.units == 0) liveAgain = io.now() + 30_000
        }
        if (f == null || x.debug) return  // a debug read is no try
        if (x.live) {
            if (x.last >= 0) pendingEnd = maxOf(pendingEnd, f.at(x.last + 1))
        } else if (gap(f) == null) {
            pendingEnd = maxOf(pendingEnd, f.at(f.total))
        // cut with the hole filled, or over Wi-Fi read whole to its end (holes before it: widest() picks again): not a try
        } else if (!(x.cut && (hole(f) ?: gap(f)!!) > x.from) && !(overWifi && result == 0 && x.lost == 0L && x.last + 1 == f.total)) {
            if (x.units > x.dupes) f.tries = 0  // units new to the phone: only reads in a row that bring none count
            tried(x.file, f)
        }
        save()
    }

    /** The units taken so far into a piece, dated by its file's anchor. */
    private fun flush() {
        if (run.isEmpty()) return
        val f = files[runFile] ?: return run.clear()
        val start = f.at(runFrom)
        val part = File(chunks, "$start@$tag.part")
        part.writeBytes(Store.oggOpus(run, Bean.FRAME_MS, 2))
        part.renameTo(File(chunks, "$start@$tag.ogg"))
        add(f, runFrom, runFrom + run.size)
        run.clear()
        save()
        io.piece()
    }

    private fun has(f: F, seq: Long) = f.have.any { seq >= it[0] && seq < it[1] }
    private fun covered(f: F) = f.have.sumOf { it[1] - it[0] }

    private fun add(f: F, from: Long, to: Long) {
        f.have += longArrayOf(from, to)
        f.have.sortBy { it[0] }
        val merged = mutableListOf<LongArray>()
        for (r in f.have) if (merged.isNotEmpty() && r[0] <= merged.last()[1]) merged.last()[1] = maxOf(merged.last()[1], r[1]) else merged += r
        f.have.clear(); f.have += merged
    }

    /** The first unit this phone lacks; null: it has the whole file (its length known). */
    fun gap(f: F): Long? {
        var at = 0L
        for (r in f.have) if (r[0] > at) break else at = maxOf(at, r[1])
        return if (f.total in 0..at) null else at
    }

    /** Where the phone's first lack holding a unit the server's spans do not starts (its margins with it): cover()'s
     *  margins alone wait until no file has one (11-24: an old file's first and last 4 s, which the server has, read
     *  before hours it lacked), still read, so a file the server has whole goes off the bean (prune(), by gap() alone).
     *  null: only margins lacking. */
    private fun hole(f: F): Long? {
        var at = 0L
        for (r in (f.have + f.raw).sortedBy { it[0] }) if (r[0] > at) break else at = maxOf(at, r[1])
        return if (f.total in 0..at) null else f.have.lastOrNull { it[1] <= at }?.get(1) ?: 0L
    }

    private fun done(f: F) = gap(f) == null || io.now() < f.wait || overWifi && f.wifiTries > TRIES

    /** Where the first range the phone has after `from` that is long enough to skip begins: a new connection costs less
     *  than taking it again (the bean sends from the offset to the end and cannot be stopped mid-file, 10-25: 1831
     *  units in 6 s to fill 36). The next hole is then asked for from its own offset. -1: take it all. */
    private fun rest(f: F, from: Long): Long = f.have.firstOrNull { it[0] > from && it[1] - it[0] >= REST_UNITS }?.get(0) ?: -1

    /** The session ends on purpose: the link goes, which is how a transfer stops early; BeanLink connects again. */
    class Again(why: String, val naturalRollover: Boolean = false) : Exception(why)

    private fun send(frame: ByteArray) {
        check(Bean.allowed(frame, deletable, hotspot, overWifi, stopping, pausing)) { "not sent: ${Bean.hex(frame)}" }  // the last check before the radio
        io.trace("tx", mapOf("hex" to Bean.hex(frame)))
        io.send(frame)
    }

    private fun next(ms: Long): Bean.Frame? {
        val until = io.now() + ms
        while (inbox.isEmpty()) {
            val left = until - io.now()
            if (left <= 0) return null
            val b = io.receive(left) ?: return null
            io.trace("rx", mapOf("hex" to Bean.hex(b)))
            inbox += reader.push(b)
        }
        return inbox.removeFirst()
    }

    /** A command and its answer; what else comes meanwhile (a push, audio) is taken as it comes. */
    private fun ask(frame: ByteArray, cmd: Int, ms: Long = 10_000): Bean.Frame {
        send(frame)
        val until = io.now() + ms
        while (true) {
            val f = next(until - io.now()) ?: throw Exception("no answer to %02X/%02X".format(cmd shr 8, cmd and 255))
            if (f.cmd != cmd) { take(f); continue }
            if (!f.ok) throw Exception("%02X/%02X refused (status %d)".format(f.type, f.id, f.status))
            return f
        }
    }

    companion object {
        const val TRIES = 3
        /** Hotspots opened anew after a stop since the tap, each after one that brought units new to the phone (wifiLoop()):
         *  12-10 (iOS) every hotspot sent 3–8 min of audio and stopped, and TRIES of them left the rest to BLE */
        const val WIFI_REOPENS = 8
        const val DAY_TRIES = 10  // reads of a closed file that left it short before it waits a day (tried())
        /** wifiLoop()'s ends that, nothing read, the device page says (wifiNote), as on iOS */
        val WIFI_ENDS = mapOf("豆子没回音" to "beanWifiNoAnswer", "豆子开始录音，回蓝牙" to "beanWifiRecording",
            "豆子一直忙（code 4）" to "beanWifiBusy", "30 s 没收到单元" to "beanWifiNoUnits")
        const val PACE_MS = 200L  // between transfers (ws/soundcore: the SDK's 200 ms)
        const val WIFI_DONE_MS = 600L  // over Wi-Fi after a file's 1A/0A answered, before the next 1A/07 (Feishu's SDK)
        const val REST_UNITS = 1500L  // 30 s of audio, 5 s to send (about 300 units/s): about what a new connection costs
        /** The sync summary from the three facts (what the bean has, the phone has, the server has: units lacking,
         *  owe()), the fast transfer's step and the bytes of closed files read now; the one answer of the top bar's chip,
         *  the status panel, the device page and the notification (11-23: the chip said 补传中, the device page 已连接).
         *  As iOS's, same table: fixtures/sync-ledger.json. Units lacking: `now` of the file being recorded, `closed` of
         *  files that wait for the bean to stop, `idle` of files read now (the bean stopped), `stuck` of files the bean
         *  would not give (tried again in a day); `live`: the recorded file is read live only (live_fallback); `rate`: s
         *  of it gone a s lately (owe()); `doneKb` / `totalKb`: closed files read now (the LR recorder's card too),
         *  `kbEta` its own end. phase: wifi (from the tap to Bluetooth back), catching (lacking: read now, or `held`
         *  back: live, recording), stuck (lacking only what the bean would not give), live (recording, all here), synced
         *  (not recording, all here). */
        fun ledger(now: Long, closed: Long, idle: Long, stuck: Long, watched: Boolean, live: Boolean, rate: Double?, recording: Boolean,
                   wifi: Boolean, doneKb: Long, totalKb: Long, kbEta: Long? = null): Map<String, Any?> {
            val s = (now + closed + idle) * Bean.FRAME_MS / 1000
            // closed files wait for the stop whatever the page does (11-08: 3.5 h of one said 补传中)
            val held = if (now > 0 && live || closed > 0) "recording" else if (now > 0 && watched) "live" else null
            // held, or under 6 s a minute (live, or a read not gaining on the recording): no end in sight, none said
            val eta = if (s > 0) (if (held == null && rate != null && rate >= 0.1) (s / rate).toLong() else null) else if (totalKb > 0) kbEta else null
            val phase = if (wifi) "wifi" else if (s > 0 || totalKb > 0) "catching" else if (stuck > 0) "stuck" else if (recording) "live" else "synced"
            return mapOf("phase" to phase, "owed_s" to s, "eta_s" to eta, "held" to held, "stuck_s" to stuck * Bean.FRAME_MS / 1000,
                "done_kb" to doneKb, "total_kb" to totalKb)
        }
        const val WATCHED_GAP_UNITS = 3000L  // the owner, 10-27: a hole of up to a minute is read first even while /live watches
        const val CLOCK_UNITS = 1500L  // half a minute of live units: the fastest of each dates the file (reanchor())
        const val STEP_UNITS = 250  // while a live file is off its target, pieces of 5 s: a step each (step(), ≤ 1800 ppm)
        const val HOLD_MARGIN_MS = 60_000L  // the hold a minute before what is said now: the clocks' drift
        const val COVER_MS = 300_000L  // the server's coverage asked again after (cover())
        const val MARGIN_UNITS = 200L  // 4 s in from each end of what the server has: two phones' anchors apart (1–3 s) (cover())
        /** A fast transfer's wait for BLE (asked, reopen, back) before it ends (wifiWait()): back took 2–92 s in 53 of 53
         *  (11-08 to 11-23), the bean's own ~90 s after the phone left a stalled read (3 of 3); twice the longest. */
        const val WIFI_WAIT_MS = 180_000L
        const val FILL_MS = 600_000L  // a file read live only after TRIES misses is tried at realtime=0 again after (fallback())
        const val FAST_MS = 1_800_000L  // a fast transfer the app was killed in holds the start this long at most (init)
    }
}
