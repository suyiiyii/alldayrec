package com.suyiiyii.live_record

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.content.Context
import android.os.Build
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.zip.ZipInputStream

/** Machine-readable exception raised by the pure-Kotlin MCUboot/SMP client (docs/PROTOCOLS.md §10). */
class SmpException(
    val code: String,
    override val message: String,
    val errorCode: Int? = null,
) : Exception(message)

/** Signalled by [SmpGattTransport.readNotifyChunk] when the BLE link drops. */
class SmpDisconnectedException(message: String = "BLE disconnected") : Exception(message)

/** Zero-dependency deterministic RFC 8949 CBOR codec tailored for SMP/MCUmgr (docs/PROTOCOLS.md §10.2).
 *  Encodes deterministic definite-length CBOR with canonical bytewise-lexicographic map keys; decodes both
 *  definite-length and Zephyr zcbor indefinite-length containers (0x9F/0xBF ... 0xFF). */
object SmpCbor {
    private const val MAX_DEPTH = 32

    fun encode(value: Any?): ByteArray {
        val out = ByteArrayOutputStream()
        encodeInto(out, value, 0)
        return out.toByteArray()
    }

    fun decode(bytes: ByteArray): Any? {
        val reader = Reader(bytes)
        val result = reader.readValue(0)
        if (reader.pos != bytes.size) {
            throw SmpException("bad_cbor", "Trailing bytes after CBOR value (${bytes.size - reader.pos} bytes)")
        }
        return result
    }

    private fun encodeInto(out: ByteArrayOutputStream, value: Any?, depth: Int) {
        if (depth > MAX_DEPTH) throw SmpException("bad_cbor", "CBOR nesting depth exceeded")
        when (value) {
            null -> out.write(0xF6)
            is Boolean -> out.write(if (value) 0xF5 else 0xF4)
            is Byte -> encodeInt(out, value.toLong())
            is Short -> encodeInt(out, value.toLong())
            is Int -> encodeInt(out, value.toLong())
            is Long -> encodeInt(out, value)
            is ByteArray -> {
                writeHead(out, 2, value.size.toLong())
                out.write(value)
            }
            is String -> {
                val utf8 = value.toByteArray(Charsets.UTF_8)
                writeHead(out, 3, utf8.size.toLong())
                out.write(utf8)
            }
            is List<*> -> {
                writeHead(out, 4, value.size.toLong())
                for (item in value) encodeInto(out, item, depth + 1)
            }
            is Map<*, *> -> {
                val entries = value.entries.map { (k, v) ->
                    encode(k) to encode(v)
                }.sortedWith { a, b -> compareUnsignedBytes(a.first, b.first) }
                for (i in 1 until entries.size) {
                    if (entries[i - 1].first.contentEquals(entries[i].first)) {
                        throw SmpException("bad_cbor", "Duplicate CBOR map key")
                    }
                }
                writeHead(out, 5, entries.size.toLong())
                for ((k, v) in entries) {
                    out.write(k)
                    out.write(v)
                }
            }
            else -> throw SmpException("bad_cbor", "Unsupported CBOR value type: ${value::class.java.name}")
        }
    }

    private fun encodeInt(out: ByteArrayOutputStream, v: Long) {
        if (v >= 0L) {
            writeHead(out, 0, v)
        } else {
            writeHead(out, 1, -1L - v)
        }
    }

    private fun writeHead(out: ByteArrayOutputStream, major: Int, n: Long) {
        require(n >= 0L) { "CBOR unsigned argument must be non-negative" }
        val prefix = (major and 0x07) shl 5
        when {
            n <= 23L -> out.write(prefix or n.toInt())
            n <= 0xFFL -> {
                out.write(prefix or 24)
                out.write(n.toInt())
            }
            n <= 0xFFFFL -> {
                out.write(prefix or 25)
                out.write((n ushr 8).toInt() and 0xFF)
                out.write(n.toInt() and 0xFF)
            }
            n <= 0xFFFFFFFFL -> {
                out.write(prefix or 26)
                out.write((n ushr 24).toInt() and 0xFF)
                out.write((n ushr 16).toInt() and 0xFF)
                out.write((n ushr 8).toInt() and 0xFF)
                out.write(n.toInt() and 0xFF)
            }
            else -> {
                out.write(prefix or 27)
                for (shift in 56 downTo 0 step 8) {
                    out.write((n ushr shift).toInt() and 0xFF)
                }
            }
        }
    }

    private fun compareUnsignedBytes(a: ByteArray, b: ByteArray): Int {
        val len = minOf(a.size, b.size)
        for (i in 0 until len) {
            val ai = a[i].toInt() and 0xFF
            val bi = b[i].toInt() and 0xFF
            if (ai != bi) return ai - bi
        }
        return a.size - b.size
    }

    private class Reader(private val data: ByteArray) {
        var pos = 0

        fun readValue(depth: Int): Any? {
            if (depth > MAX_DEPTH) throw SmpException("bad_cbor", "CBOR nesting depth exceeded")
            val initial = readByte()
            val major = (initial ushr 5) and 0x07
            val ai = initial and 0x1F
            return when (major) {
                0 -> readUint(ai)
                1 -> {
                    val u = readUint(ai)
                    -1L - u
                }
                2 -> {
                    if (ai == 31) readIndefiniteBytes(2)
                    else readBytes(readLength(ai))
                }
                3 -> {
                    if (ai == 31) String(readIndefiniteBytes(3), Charsets.UTF_8)
                    else String(readBytes(readLength(ai)), Charsets.UTF_8)
                }
                4 -> {
                    val list = mutableListOf<Any?>()
                    if (ai == 31) {
                        while (true) {
                            if (peekByte() == 0xFF) { pos++; break }
                            list.add(readValue(depth + 1))
                        }
                    } else {
                        val count = readLength(ai)
                        repeat(count) { list.add(readValue(depth + 1)) }
                    }
                    list
                }
                5 -> {
                    val map = LinkedHashMap<Any?, Any?>()
                    if (ai == 31) {
                        while (true) {
                            if (peekByte() == 0xFF) { pos++; break }
                            val k = readValue(depth + 1)
                            if (pos >= data.size || (data[pos].toInt() and 0xFF) == 0xFF) {
                                throw SmpException("bad_cbor", "Truncated indefinite CBOR map entry")
                            }
                            val v = readValue(depth + 1)
                            map[k] = v
                        }
                    } else {
                        val count = readLength(ai)
                        repeat(count) {
                            val k = readValue(depth + 1)
                            val v = readValue(depth + 1)
                            map[k] = v
                        }
                    }
                    map
                }
                7 -> when (ai) {
                    20 -> false
                    21 -> true
                    22, 23 -> null  // null (0xF6) and undefined (0xF7)
                    else -> throw SmpException("bad_cbor", "Unsupported CBOR simple/float value ai=$ai")
                }
                else -> throw SmpException("bad_cbor", "Unsupported CBOR major type $major")
            }
        }

        private fun readIndefiniteBytes(expectedMajor: Int): ByteArray {
            val out = ByteArrayOutputStream()
            while (true) {
                if (peekByte() == 0xFF) { pos++; break }
                val b = readByte()
                val m = (b ushr 5) and 0x07
                val ai = b and 0x1F
                if (m != expectedMajor || ai == 31) {
                    throw SmpException("bad_cbor", "Invalid chunk in indefinite CBOR string")
                }
                out.write(readBytes(readLength(ai)))
            }
            return out.toByteArray()
        }

        private fun peekByte(): Int {
            if (pos >= data.size) throw SmpException("bad_cbor", "Unexpected EOF in CBOR")
            return data[pos].toInt() and 0xFF
        }

        private fun readByte(): Int {
            if (pos >= data.size) throw SmpException("bad_cbor", "Unexpected EOF in CBOR")
            return data[pos++].toInt() and 0xFF
        }

        private fun readUint(ai: Int): Long = when {
            ai <= 23 -> ai.toLong()
            ai == 24 -> readByte().toLong()
            ai == 25 -> {
                val b0 = readByte().toLong()
                val b1 = readByte().toLong()
                (b0 shl 8) or b1
            }
            ai == 26 -> {
                var v = 0L
                repeat(4) { v = (v shl 8) or readByte().toLong() }
                v
            }
            ai == 27 -> {
                var v = 0L
                repeat(8) { v = (v shl 8) or readByte().toLong() }
                if (v < 0L) throw SmpException("bad_cbor", "CBOR uint64 exceeds signed Long range")
                v
            }
            else -> throw SmpException("bad_cbor", "Invalid CBOR additional info $ai")
        }

        private fun readLength(ai: Int): Int {
            val v = readUint(ai)
            if (v < 0L || v > data.size - pos) {
                throw SmpException("bad_cbor", "CBOR length $v out of bounds (remaining ${data.size - pos})")
            }
            return v.toInt()
        }

        private fun readBytes(len: Int): ByteArray {
            if (len < 0 || pos + len > data.size) {
                throw SmpException("bad_cbor", "Unexpected EOF reading $len CBOR bytes")
            }
            val slice = data.copyOfRange(pos, pos + len)
            pos += len
            return slice
        }
    }
}

/** 8-byte Big-Endian SMP v1/v2 frame header (docs/PROTOCOLS.md §10.2). */
data class SmpHeader(
    val version: Int,
    val op: Int,
    val flags: Int,
    val length: Int,
    val group: Int,
    val seq: Int,
    val commandId: Int,
) {
    fun encode(): ByteArray {
        val out = ByteArray(SmpDfu.HEADER_SIZE)
        out[0] = (((version and 0x03) shl 3) or (op and 0x07)).toByte()
        out[1] = (flags and 0xFF).toByte()
        out[2] = ((length ushr 8) and 0xFF).toByte()
        out[3] = (length and 0xFF).toByte()
        out[4] = ((group ushr 8) and 0xFF).toByte()
        out[5] = (group and 0xFF).toByte()
        out[6] = (seq and 0xFF).toByte()
        out[7] = (commandId and 0xFF).toByte()
        return out
    }

    companion object {
        fun decode(bytes: ByteArray): SmpHeader {
            if (bytes.size < SmpDfu.HEADER_SIZE) {
                throw SmpException("bad_frame", "SMP header truncated (${bytes.size} bytes)")
            }
            val b0 = bytes[0].toInt() and 0xFF
            if ((b0 and 0xE0) != 0) {
                throw SmpException("bad_frame", "Reserved SMP header bits non-zero: 0x${b0.toString(16)}")
            }
            val ver = (b0 ushr 3) and 0x03
            val op = b0 and 0x07
            if (ver != SmpDfu.SMP_VER_V1 && ver != SmpDfu.SMP_VER_V2) {
                throw SmpException("bad_frame", "Unsupported SMP version $ver")
            }
            val flags = bytes[1].toInt() and 0xFF
            val len = ((bytes[2].toInt() and 0xFF) shl 8) or (bytes[3].toInt() and 0xFF)
            val group = ((bytes[4].toInt() and 0xFF) shl 8) or (bytes[5].toInt() and 0xFF)
            val seq = bytes[6].toInt() and 0xFF
            val id = bytes[7].toInt() and 0xFF
            return SmpHeader(ver, op, flags, len, group, seq, id)
        }
    }
}

/** Complete SMP frame encode/decode helper. */
object SmpFrame {
    fun encode(
        version: Int,
        op: Int,
        group: Int,
        seq: Int,
        commandId: Int,
        body: Map<String, Any?>,
        flags: Int = 0,
    ): ByteArray {
        val bodyBytes = SmpCbor.encode(body)
        if (SmpDfu.HEADER_SIZE + bodyBytes.size > SmpDfu.MAX_FRAME_SIZE) {
            throw SmpException("bad_frame", "Encoded SMP frame exceeds ${SmpDfu.MAX_FRAME_SIZE} bytes")
        }
        val header = SmpHeader(version, op, flags, bodyBytes.size, group, seq, commandId)
        return header.encode() + bodyBytes
    }

    @Suppress("UNCHECKED_CAST")
    fun decode(frameBytes: ByteArray): Pair<SmpHeader, Map<String, Any?>> {
        if (frameBytes.size < SmpDfu.HEADER_SIZE || frameBytes.size > SmpDfu.MAX_FRAME_SIZE) {
            throw SmpException("bad_frame", "Invalid SMP frame size ${frameBytes.size}")
        }
        val header = SmpHeader.decode(frameBytes)
        val expected = SmpDfu.HEADER_SIZE + header.length
        if (frameBytes.size != expected) {
            throw SmpException("bad_frame", "SMP frame size ${frameBytes.size} != expected $expected")
        }
        val bodyRaw = SmpCbor.decode(frameBytes.copyOfRange(SmpDfu.HEADER_SIZE, frameBytes.size))
        if (bodyRaw !is Map<*, *>) {
            throw SmpException("bad_frame", "SMP CBOR body is not a map")
        }
        val map = LinkedHashMap<String, Any?>(bodyRaw.size)
        for ((k, v) in bodyRaw) {
            if (k is String) map[k] = v
        }
        return header to map
    }
}

/** Reassembles fragmented SMP BLE notifications into complete `8 + len` frames. */
class SmpReassembler(private val maxFrameSize: Int = SmpDfu.MAX_FRAME_SIZE) {
    private val buf = ByteArrayOutputStream()

    fun reset() = buf.reset()

    /** Feeds one notification chunk; returns the complete frame once `8 + len` bytes arrive, or null while partial. */
    fun feed(chunk: ByteArray): ByteArray? {
        if (chunk.isEmpty()) return null
        if (buf.size() + chunk.size > maxFrameSize) {
            buf.reset()
            throw SmpException("bad_frame", "SMP reassembly exceeded max frame size $maxFrameSize")
        }
        buf.write(chunk)
        val cur = buf.toByteArray()
        if (cur.size < SmpDfu.HEADER_SIZE) return null
        val declaredLen = ((cur[2].toInt() and 0xFF) shl 8) or (cur[3].toInt() and 0xFF)
        val expected = SmpDfu.HEADER_SIZE + declaredLen
        if (expected > maxFrameSize) {
            buf.reset()
            throw SmpException("bad_frame", "SMP declared frame length $expected exceeds $maxFrameSize")
        }
        if (cur.size > expected) {
            buf.reset()
            throw SmpException("bad_frame", "SMP notification overflow: got ${cur.size} bytes, expected $expected")
        }
        if (cur.size == expected) {
            buf.reset()
            return cur
        }
        return null
    }
}

/** Validated MCUboot signed binary image (docs/PROTOCOLS.md §10.4). */
data class McubootImage(
    val bytes: ByteArray,
    val hdrSize: Int,
    val imgSize: Int,
    val protectTlvSize: Int,
    val tlvTotalSize: Int,
    val version: String,
    val fileSha256: ByteArray,
    val mcubootHash: ByteArray,
) {
    val fileSha256Hex: String get() = SmpDfu.toHex(fileSha256)
    val mcubootHashHex: String get() = SmpDfu.toHex(mcubootHash)
}

/** One image slot entry returned by SMP `Image State Read` / `Image State Write`. */
data class SmpImageSlot(
    val slot: Int,
    val version: String?,
    val hash: ByteArray,
    val bootable: Boolean,
    val pending: Boolean,
    val confirmed: Boolean,
    val active: Boolean,
    val permanent: Boolean,
)

/** Injectable GATT transport abstraction for 100% deterministic JVM state-machine testing. */
interface SmpGattTransport {
    val mtu: Int
    fun writeChunk(chunk: ByteArray)
    fun readNotifyChunk(timeoutMs: Long): ByteArray?
    /** Waits up to [timeoutMs] for remote disconnect on this same connection; returns true once disconnected. */
    fun waitForDisconnect(timeoutMs: Long): Boolean
}

/** Pure-Kotlin SMP/MCUmgr AB dual-slot OTA state machine (docs/PROTOCOLS.md §10.3). */
class SmpClient(
    private val transport: SmpGattTransport,
    private val version: Int = SmpDfu.SMP_VER_V2,
    private val clockMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val maxFrameBytes: Int = SmpDfu.DEFAULT_MAX_UPLINK_FRAME_BYTES,
    private val resetDisconnectTimeoutMs: Long = SmpDfu.TIMEOUT_RESET_DISCONNECT_MS,
) {
    private var nextSeq = 1
    private val reassembler = SmpReassembler()

    fun readImageState(): List<SmpImageSlot> {
        val rsp = exchange(
            op = SmpDfu.OP_READ_REQ,
            group = SmpDfu.GROUP_IMAGE,
            commandId = SmpDfu.CMD_IMAGE_STATE,
            body = emptyMap(),
            timeoutMs = SmpDfu.TIMEOUT_NORMAL_MS,
        ) ?: throw SmpException("disconnected", "Disconnected during Image State Read")
        return parseSlots(rsp)
    }

    /** Marks [hash] for Test mode (`confirm = false`, default) or optional permanent confirm (`confirm = true`). */
    fun writeImageState(hash: ByteArray, confirm: Boolean = false): List<SmpImageSlot> {
        val rsp = exchange(
            op = SmpDfu.OP_WRITE_REQ,
            group = SmpDfu.GROUP_IMAGE,
            commandId = SmpDfu.CMD_IMAGE_STATE,
            body = mapOf("hash" to hash, "confirm" to confirm),
            timeoutMs = SmpDfu.TIMEOUT_NORMAL_MS,
        ) ?: throw SmpException("disconnected", "Disconnected during Image State Write")
        return parseSlots(rsp)
    }

    /** Optional explicit confirm helper for diagnostics/future extensions (never used by default OTA path). */
    fun confirmImage(hash: ByteArray): List<SmpImageSlot> = writeImageState(hash, confirm = true)

    fun reset() {
        // Distinguish pre-commit disconnect (error) from post-commit disconnect (expected reboot):
        // if the device disconnects before all Reset write chunks are committed, exchange() throws.
        // If the device acknowledges Reset before rebooting (e.g. ~0.5 s later after closing storage),
        // stay on the same GATT connection and wait up to resetDisconnectTimeoutMs (monotonic) for remote disconnect.
        val rsp = exchange(
            op = SmpDfu.OP_WRITE_REQ,
            group = SmpDfu.GROUP_OS,
            commandId = SmpDfu.CMD_OS_RESET,
            body = emptyMap(),
            timeoutMs = SmpDfu.TIMEOUT_NORMAL_MS,
            allowDisconnectAfterCommit = true,
        )
        if (rsp == null) {
            return
        }
        val deadline = clockMs() + resetDisconnectTimeoutMs
        while (true) {
            val remaining = deadline - clockMs()
            if (remaining <= 0L) {
                throw SmpException(
                    "reset_no_disconnect",
                    "Device acknowledged OS Reset but did not disconnect within ${resetDisconnectTimeoutMs / 1000}s",
                )
            }
            if (transport.waitForDisconnect(remaining)) {
                return
            }
        }
    }

    /** Executes the safe AB dual-slot upgrade:
     *  Image State Read -> Image Upload (resumable, match check) -> post-upload Image State Read
     *  -> Image State Write (confirm=false Test mode) -> OS Reset. */
    fun upgrade(
        image: McubootImage,
        onStage: (String) -> Unit = {},
        onProgress: (pct: Int, kbps: Double) -> Unit = { _, _ -> },
    ) {
        val initialSlots = readImageState()
        val slot0 = initialSlots.firstOrNull { it.slot == 0 }
        if (slot0 == null || !slot0.active || !slot0.confirmed) {
            throw SmpException("slot0_unconfirmed", "Slot 0 is not active and confirmed")
        }

        val existingSlot1 = initialSlots.firstOrNull { it.slot == 1 }
        val alreadyUploaded = existingSlot1 != null &&
            existingSlot1.bootable &&
            existingSlot1.hash.contentEquals(image.mcubootHash)

        if (!alreadyUploaded) {
            onStage("send")
            uploadImage(image, onProgress)

            val postSlots = readImageState()
            val slot1 = postSlots.firstOrNull { it.slot == 1 }
            if (slot1 == null || !slot1.bootable || !slot1.hash.contentEquals(image.mcubootHash)) {
                throw SmpException("slot1_hash_mismatch", "Post-upload slot 1 missing, not bootable, or hash mismatch")
            }
        }

        // Default Test mode ONLY (confirm=false); new firmware self-confirms after health check.
        val testSlots = writeImageState(image.mcubootHash, confirm = false)
        val pendingSlot1 = testSlots.firstOrNull { it.slot == 1 && it.hash.contentEquals(image.mcubootHash) }
        if (pendingSlot1 == null || !pendingSlot1.pending || pendingSlot1.permanent) {
            throw SmpException("test_mark_failed", "Slot 1 did not enter pending test state")
        }

        reset()
    }

    private fun uploadImage(image: McubootImage, onProgress: (pct: Int, kbps: Double) -> Unit) {
        val bytes = image.bytes
        val total = bytes.size
        var offset = 0
        val startMs = clockMs()

        while (offset < total) {
            val chunkLen = SmpDfu.computeUploadChunkSize(offset, total, transport.mtu, maxFrameBytes)
            val dataSlice = bytes.copyOfRange(offset, offset + chunkLen)
            val reqBody: Map<String, Any?> = if (offset == 0) {
                mapOf(
                    "image" to 0,
                    "len" to total,
                    "off" to 0,
                    "sha" to image.fileSha256,
                    "data" to dataSlice,
                )
            } else {
                mapOf(
                    "off" to offset,
                    "data" to dataSlice,
                )
            }
            val timeout = if (offset == 0) SmpDfu.TIMEOUT_FIRST_UPLOAD_MS else SmpDfu.TIMEOUT_NORMAL_MS
            val rsp = exchange(
                op = SmpDfu.OP_WRITE_REQ,
                group = SmpDfu.GROUP_IMAGE,
                commandId = SmpDfu.CMD_IMAGE_UPLOAD,
                body = reqBody,
                timeoutMs = timeout,
            ) ?: throw SmpException("disconnected", "Disconnected during Image Upload at offset $offset")

            val nextOffRaw = rsp["off"]
            if (nextOffRaw !is Byte && nextOffRaw !is Short && nextOffRaw !is Int && nextOffRaw !is Long) {
                throw SmpException("bad_frame", "Missing or non-integer off in Image Upload response")
            }
            val nextOffLong = (nextOffRaw as Number).toLong()
            if (nextOffLong < 0L || nextOffLong > total.toLong() || nextOffLong <= offset.toLong()) {
                throw SmpException(
                    "invalid_offset",
                    "Invalid upload offset $nextOffLong (previous=$offset, total=$total)",
                )
            }
            val nextOff = nextOffLong.toInt()

            if (nextOff == total) {
                when (val matchVal = rsp["match"]) {
                    false -> throw SmpException("match_false", "Firmware image hash verification failed (match=false)")
                    null, true -> Unit
                    else -> throw SmpException("bad_frame", "Invalid match field in final upload response")
                }
            }

            offset = nextOff
            val elapsedSec = maxOf(0.05, (clockMs() - startMs) / 1000.0)
            val pct = ((offset.toLong() * 100L) / total.toLong()).toInt().coerceIn(0, 100)
            val kbps = (offset / 1024.0) / elapsedSec
            onProgress(pct, kbps)
        }
    }

    private fun exchange(
        op: Int,
        group: Int,
        commandId: Int,
        body: Map<String, Any?>,
        timeoutMs: Long,
        allowDisconnectAfterCommit: Boolean = false,
    ): Map<String, Any?>? {
        val seq = nextSeq and 0xFF
        nextSeq = (nextSeq + 1) and 0xFF
        val frame = SmpFrame.encode(version, op, group, seq, commandId, body)
        val expectedRspOp = op + 1

        reassembler.reset()
        // Never swallow disconnects while committing request write chunks.
        for (chunk in SmpDfu.fragmentFrame(frame, transport.mtu)) {
            try {
                transport.writeChunk(chunk)
            } catch (e: SmpDisconnectedException) {
                throw SmpException("disconnected", e.message ?: "BLE disconnected before request commit")
            }
        }

        val deadline = clockMs() + timeoutMs
        while (true) {
            val remaining = deadline - clockMs()
            if (remaining <= 0L) {
                throw SmpException("timeout", "SMP response timed out (group=$group id=$commandId seq=$seq)")
            }
            val notify = try {
                transport.readNotifyChunk(remaining)
            } catch (e: SmpDisconnectedException) {
                if (allowDisconnectAfterCommit) return null
                throw SmpException("disconnected", e.message ?: "BLE disconnected")
            } ?: throw SmpException("timeout", "SMP response timed out (group=$group id=$commandId seq=$seq)")

            val rspBytes = reassembler.feed(notify) ?: continue
            val (hdr, rspBody) = SmpFrame.decode(rspBytes)
            if (hdr.op != expectedRspOp || hdr.group != group || hdr.commandId != commandId || hdr.seq != seq) {
                Log.w("live-record", "smp ignoring mismatched response op=${hdr.op} group=${hdr.group} id=${hdr.commandId} seq=${hdr.seq}")
                continue
            }
            SmpDfu.checkSmpError(rspBody)
            return rspBody
        }
    }

    private fun parseSlots(rsp: Map<String, Any?>): List<SmpImageSlot> {
        val rawImages = rsp["images"] as? List<*>
            ?: throw SmpException("bad_frame", "Missing images list in Image State response")
        return rawImages.map { item ->
            val m = item as? Map<*, *> ?: throw SmpException("bad_frame", "Invalid image slot entry")
            val slot = SmpDfu.requireUnsignedInt(m["slot"], "slot", maxValue = 0xFFFF)
            val hash = m["hash"] as? ByteArray ?: throw SmpException("bad_frame", "Missing slot hash")
            SmpImageSlot(
                slot = slot,
                version = m["version"] as? String,
                hash = hash,
                bootable = m["bootable"] == true,
                pending = m["pending"] == true,
                confirmed = m["confirmed"] == true,
                active = m["active"] == true,
                permanent = m["permanent"] == true,
            )
        }
    }
}

/** Pure-Kotlin MCUboot/SMP BLE OTA client, image validator, and Android GATT transport runner. */
object SmpDfu {
    val SMP_SERVICE_UUID: UUID = UUID.fromString("8D53DC1D-1DB7-4CD3-868B-8A527460AA84")
    val SMP_CHAR_UUID: UUID = UUID.fromString("DA2E7828-FBCE-4E01-AE9E-261174997C48")
    val LEGACY_DFU_SERVICE_UUID: UUID = UUID.fromString("00001530-1212-EFDE-1523-785FEABCD123")

    const val TRANSPORT_LEGACY = "legacy_dfu"
    const val TRANSPORT_MCUMGR = "mcumgr_smp"

    const val HEADER_SIZE = 8
    const val MAX_FRAME_SIZE = 4096
    const val DEFAULT_MAX_UPLINK_FRAME_BYTES = 384
    const val MIN_FIRST_UPLOAD_DATA_BYTES = 32

    const val SMP_VER_V1 = 0
    const val SMP_VER_V2 = 1

    const val OP_READ_REQ = 0
    const val OP_READ_RSP = 1
    const val OP_WRITE_REQ = 2
    const val OP_WRITE_RSP = 3

    const val GROUP_OS = 0
    const val GROUP_IMAGE = 1

    const val CMD_OS_RESET = 5
    const val CMD_IMAGE_STATE = 0
    const val CMD_IMAGE_UPLOAD = 1

    const val TIMEOUT_NORMAL_MS = 10_000L
    const val TIMEOUT_FIRST_UPLOAD_MS = 20_000L
    const val TIMEOUT_RESET_DISCONNECT_MS = 15_000L

    const val MCUBOOT_MAGIC = 0x96F3B83DL
    const val MCUBOOT_HEADER_MIN_SIZE = 32
    const val MCUBOOT_TLV_PROT_INFO_MAGIC = 0x6908
    const val MCUBOOT_TLV_INFO_MAGIC = 0x6907
    const val MCUBOOT_TLV_SHA256 = 0x0010

    const val MAX_IMAGE_BYTES = 16 * 1024 * 1024
    const val MAX_MANIFEST_BYTES = 256 * 1024
    private const val MAX_ZIP_ENTRIES = 64

    private val HEX64 = Regex("^[0-9a-fA-F]{64}$")

    fun attPayloadSize(mtu: Int): Int = maxOf(20, mtu - 3)

    /** Slices a complete SMP frame into sequential ATT Write Without Response chunks (`<= max(20, mtu - 3)`). */
    fun fragmentFrame(frame: ByteArray, mtu: Int): List<ByteArray> {
        val step = attPayloadSize(mtu)
        if (frame.isEmpty()) return emptyList()
        val out = ArrayList<ByteArray>((frame.size + step - 1) / step)
        var pos = 0
        while (pos < frame.size) {
            val end = minOf(pos + step, frame.size)
            out.add(frame.copyOfRange(pos, end))
            pos = end
        }
        return out
    }

    /** Computes the 8-byte-aligned upload chunk size for [offset], enforcing `>= 32 B` on `off == 0`
     *  (MCUboot fixed header constraint) and exact remaining length on the final chunk. */
    fun computeUploadChunkSize(
        offset: Int,
        totalLength: Int,
        mtu: Int,
        maxFrameBytes: Int = DEFAULT_MAX_UPLINK_FRAME_BYTES,
    ): Int {
        val remaining = totalLength - offset
        if (remaining <= 0) return 0
        val minData = if (offset == 0) minOf(remaining, MIN_FIRST_UPLOAD_DATA_BYTES) else minOf(remaining, 8)
        val frameCap = minOf(attPayloadSize(mtu), maxFrameBytes)
        // Reserve SMP header (8 B) + worst-case CBOR map & bstr header bytes (3 B for bstr length up to 65535).
        val overhead = if (offset == 0) {
            val probe = SmpCbor.encode(
                mapOf("image" to 0, "len" to totalLength, "off" to 0, "sha" to ByteArray(32), "data" to ByteArray(0)),
            )
            HEADER_SIZE + probe.size + 3
        } else {
            val probe = SmpCbor.encode(mapOf("off" to offset, "data" to ByteArray(0)))
            HEADER_SIZE + probe.size + 3
        }
        val budget = frameCap - overhead
        if (budget < minData) {
            // Small MTU (e.g. MTU=23): assemble full SMP frame with minData and fragment across ATT writes.
            return minData
        }
        if (remaining <= budget) return remaining
        return maxOf(minData, (budget / 8) * 8)
    }

    /** Validates that [value] is an integer within `0..maxValue` before narrowing to Int (no 64->32 truncation). */
    internal fun requireUnsignedInt(value: Any?, field: String, maxValue: Int = Int.MAX_VALUE): Int {
        if (value !is Byte && value !is Short && value !is Int && value !is Long) {
            throw SmpException("bad_frame", "Missing or non-integer $field in SMP response")
        }
        val v = (value as Number).toLong()
        if (v < 0L || v > maxValue.toLong()) {
            throw SmpException("bad_frame", "Out-of-range $field=$v in SMP response")
        }
        return v.toInt()
    }

    /** Checks SMP v1 (`rc != 0`) and SMP v2 (`err.rc != 0`) error bodies without 64-to-32 bit truncation. */
    fun checkSmpError(body: Map<String, Any?>) {
        if (body.containsKey("rc") && body["rc"] != null) {
            val rcRaw = body["rc"]
            if (rcRaw !is Byte && rcRaw !is Short && rcRaw !is Int && rcRaw !is Long) {
                throw SmpException("bad_frame", "Non-integer rc in SMP response")
            }
            val rcLong = (rcRaw as Number).toLong()
            if (rcLong != 0L) {
                val rcInt = if (rcLong in Int.MIN_VALUE.toLong()..Int.MAX_VALUE.toLong()) rcLong.toInt() else null
                throw SmpException("smp_error", "SMP error rc=$rcLong", errorCode = rcInt)
            }
        }
        if (body.containsKey("err") && body["err"] != null) {
            val err = body["err"] as? Map<*, *>
                ?: throw SmpException("bad_frame", "Non-map err in SMP response")
            if (err.containsKey("group") && err["group"] != null) {
                requireUnsignedInt(err["group"], "err.group", maxValue = 0xFFFF)
            }
            if (err.containsKey("rc") && err["rc"] != null) {
                val errRcRaw = err["rc"]
                if (errRcRaw !is Byte && errRcRaw !is Short && errRcRaw !is Int && errRcRaw !is Long) {
                    throw SmpException("bad_frame", "Non-integer err.rc in SMP response")
                }
                val errRcLong = (errRcRaw as Number).toLong()
                if (errRcLong != 0L) {
                    val errGroup = (err["group"] as? Number)?.toLong()
                    val errRcInt = if (errRcLong in Int.MIN_VALUE.toLong()..Int.MAX_VALUE.toLong()) errRcLong.toInt() else null
                    throw SmpException(
                        "smp_error",
                        "SMP v2 error group=${errGroup ?: "?"} rc=$errRcLong",
                        errorCode = errRcInt,
                    )
                }
            }
        }
    }

    /** Validates an MCUboot signed binary image per docs/PROTOCOLS.md §10.4. */
    fun parseMcubootImage(data: ByteArray): McubootImage {
        if (data.size < MCUBOOT_HEADER_MIN_SIZE) {
            throw SmpException("truncated", "MCUboot image too short for 32-byte header")
        }
        val bb = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN)
        val magic = bb.getInt(0).toLong() and 0xFFFFFFFFL
        if (magic != MCUBOOT_MAGIC) {
            throw SmpException("bad_magic", "Invalid MCUboot magic 0x${magic.toString(16)}")
        }
        val hdrSize = bb.getShort(8).toInt() and 0xFFFF
        val protectTlvSize = bb.getShort(10).toInt() and 0xFFFF
        val imgSize = bb.getInt(12).toLong() and 0xFFFFFFFFL
        val verMajor = data[20].toInt() and 0xFF
        val verMinor = data[21].toInt() and 0xFF
        val verRev = bb.getShort(22).toInt() and 0xFFFF
        val verBuild = bb.getInt(24).toLong() and 0xFFFFFFFFL

        if (hdrSize < MCUBOOT_HEADER_MIN_SIZE || imgSize <= 0L) {
            throw SmpException("bad_header", "Invalid MCUboot hdr_size=$hdrSize img_size=$imgSize")
        }
        val protStart = hdrSize.toLong() + imgSize
        if (protStart > data.size.toLong()) {
            throw SmpException("truncated", "MCUboot image payload truncated")
        }
        if (protectTlvSize > 0) {
            if (protectTlvSize < 4 || protStart + protectTlvSize.toLong() > data.size.toLong()) {
                throw SmpException("truncated", "MCUboot protected TLV area truncated")
            }
            val protMagic = bb.getShort(protStart.toInt()).toInt() and 0xFFFF
            val protTot = bb.getShort(protStart.toInt() + 2).toInt() and 0xFFFF
            if (protMagic != MCUBOOT_TLV_PROT_INFO_MAGIC) {
                throw SmpException("bad_tlv_magic", "Invalid MCUboot protected TLV magic 0x${protMagic.toString(16)}")
            }
            if (protTot != protectTlvSize) {
                throw SmpException("bad_tlv_size", "MCUboot protected TLV size mismatch ($protTot != $protectTlvSize)")
            }
            walkTlvEntries(data, protStart.toInt() + 4, protStart.toInt() + protTot)
        }

        val tlvStart = protStart + protectTlvSize.toLong()
        if (tlvStart + 4L > data.size.toLong()) {
            throw SmpException("truncated", "MCUboot TLV info header truncated")
        }
        val tlvMagic = bb.getShort(tlvStart.toInt()).toInt() and 0xFFFF
        val tlvTot = bb.getShort(tlvStart.toInt() + 2).toInt() and 0xFFFF
        if (tlvMagic != MCUBOOT_TLV_INFO_MAGIC) {
            throw SmpException("bad_tlv_magic", "Invalid MCUboot TLV info magic 0x${tlvMagic.toString(16)}")
        }
        if (tlvTot < 4 || tlvStart + tlvTot.toLong() > data.size.toLong()) {
            throw SmpException("truncated", "MCUboot TLV area truncated")
        }

        val entries = walkTlvEntries(data, tlvStart.toInt() + 4, tlvStart.toInt() + tlvTot)
        val shaEntries = entries.filter { it.first == MCUBOOT_TLV_SHA256 }.map { it.second }
        if (shaEntries.size != 1 || shaEntries[0].size != 32) {
            throw SmpException("missing_sha256_tlv", "Missing or invalid MCUboot IMAGE_TLV_SHA256")
        }
        val tlvSha256 = shaEntries[0]
        val computed = sha256(data, 0, tlvStart.toInt())
        if (!MessageDigest.isEqual(computed, tlvSha256)) {
            throw SmpException("sha256_mismatch", "MCUboot IMAGE_TLV_SHA256 does not match image bytes")
        }

        return McubootImage(
            bytes = data,
            hdrSize = hdrSize,
            imgSize = imgSize.toInt(),
            protectTlvSize = protectTlvSize,
            tlvTotalSize = tlvTot,
            version = "$verMajor.$verMinor.$verRev+$verBuild",
            fileSha256 = sha256(data, 0, data.size),
            mcubootHash = tlvSha256,
        )
    }

    private fun walkTlvEntries(data: ByteArray, start: Int, end: Int): List<Pair<Int, ByteArray>> {
        val bb = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN)
        val out = mutableListOf<Pair<Int, ByteArray>>()
        var pos = start
        while (pos < end) {
            if (pos + 4 > end) throw SmpException("truncated", "Truncated MCUboot TLV entry header")
            val type = bb.getShort(pos).toInt() and 0xFFFF
            val len = bb.getShort(pos + 2).toInt() and 0xFFFF
            pos += 4
            if (pos + len > end) throw SmpException("truncated", "Truncated MCUboot TLV entry payload")
            out.add(type to data.copyOfRange(pos, pos + len))
            pos += len
        }
        return out
    }

    /** Positively validates a Legacy Adafruit/Nordic DFU ZIP package before [Ownership.takeDfu] and Nordic launch.
     *  Requires: unique readable `manifest.json`, no top-level `files`, `transport` omitted or `"legacy_dfu"`,
     *  `manifest.application` pointing to existing safe `bin_file` and `dat_file`, and `bin_file` not carrying
     *  MCUboot image magic. Cross-channel/mixed packages throw `SmpException("transportMismatch", ...)`;
     *  corrupted/unreadable packages throw `SmpException("zip", ...)`. */
    fun validateLegacyDfuPackage(payload: ByteArray) {
        if (payload.isEmpty() || payload.size > MAX_IMAGE_BYTES) {
            throw SmpException("zip", "Legacy DFU package size invalid (${payload.size} bytes)")
        }
        if (hasMcubootMagic(payload)) {
            throw SmpException("transportMismatch", "Raw MCUboot image cannot be flashed over $TRANSPORT_LEGACY")
        }
        if (!looksLikeZip(payload)) {
            throw SmpException("zip", "Legacy DFU package is not a valid ZIP archive")
        }
        val entries = readZipEntriesSafe(payload)
        val manifestBytes = entries["manifest.json"]
            ?: throw SmpException("zip", "Legacy DFU ZIP missing manifest.json")
        val manifest = try {
            JSONObject(String(manifestBytes, Charsets.UTF_8))
        } catch (e: Exception) {
            throw SmpException("zip", "Invalid legacy DFU manifest.json: ${e.message}")
        }

        if (manifest.has("transport")) {
            val mTransport = if (manifest.isNull("transport")) null else manifest.opt("transport") as? String
            if (mTransport == null) {
                throw SmpException("zip", "Legacy DFU manifest transport must be a string")
            }
            if (mTransport != TRANSPORT_LEGACY) {
                throw SmpException(
                    "transportMismatch",
                    "ZIP manifest transport is $mTransport, expected $TRANSPORT_LEGACY",
                )
            }
        }
        if (manifest.has("files")) {
            throw SmpException("transportMismatch", "Ambiguous manifest with files list cannot run on $TRANSPORT_LEGACY")
        }

        val inner = manifest.optJSONObject("manifest")
            ?: throw SmpException("zip", "Legacy DFU manifest.json requires manifest.application")
        val app = inner.optJSONObject("application")
            ?: throw SmpException("zip", "Legacy DFU manifest.json requires manifest.application")
        val binFile = (app.opt("bin_file") as? String)?.takeIf { isSafeZipPath(it) }
            ?: throw SmpException("zip", "Legacy DFU manifest requires valid bin_file")
        val datFile = (app.opt("dat_file") as? String)?.takeIf { isSafeZipPath(it) }
            ?: throw SmpException("zip", "Legacy DFU manifest requires valid dat_file")
        val binBytes = entries[binFile]
            ?: throw SmpException("zip", "Legacy DFU bin_file $binFile missing from ZIP")
        val datBytes = entries[datFile]
            ?: throw SmpException("zip", "Legacy DFU dat_file $datFile missing from ZIP")
        if (binBytes.isEmpty() || binBytes.size > MAX_IMAGE_BYTES) {
            throw SmpException("zip", "Legacy DFU bin_file size invalid")
        }
        if (datBytes.isEmpty() || datBytes.size > MAX_MANIFEST_BYTES) {
            throw SmpException("zip", "Legacy DFU dat_file size invalid")
        }
        if (hasMcubootMagic(binBytes)) {
            throw SmpException("transportMismatch", "Legacy DFU bin_file carries MCUboot magic")
        }
    }

    /** Convenience helper: true when [payload] is rejected as cross-channel MCUboot/SMP on the legacy DFU path. */
    fun looksLikeMcubootPackage(payload: ByteArray): Boolean = try {
        validateLegacyDfuPackage(payload)
        false
    } catch (e: SmpException) {
        e.code == "transportMismatch"
    }

    private fun readZipEntriesSafe(payload: ByteArray): LinkedHashMap<String, ByteArray> {
        val entries = LinkedHashMap<String, ByteArray>()
        var totalUncompressed = 0L
        try {
            ZipInputStream(ByteArrayInputStream(payload)).use { zis ->
                var entry = zis.nextEntry
                var count = 0
                while (entry != null) {
                    count++
                    if (count > MAX_ZIP_ENTRIES) {
                        throw SmpException("zip", "ZIP archive contains too many entries")
                    }
                    val name = entry.name
                    if (!isSafeZipPath(name)) {
                        throw SmpException("zip", "Unsafe ZIP entry path: $name")
                    }
                    if (!entry.isDirectory) {
                        if (entries.containsKey(name)) {
                            throw SmpException("zip", "Duplicate ZIP entry: $name")
                        }
                        val limit = if (name == "manifest.json") MAX_MANIFEST_BYTES else MAX_IMAGE_BYTES
                        val bytes = readLimitedStream(zis, limit) { added ->
                            totalUncompressed += added
                            if (totalUncompressed > MAX_IMAGE_BYTES.toLong() + MAX_MANIFEST_BYTES.toLong()) {
                                throw SmpException("zip", "ZIP uncompressed size limit exceeded")
                            }
                        }
                        entries[name] = bytes
                    }
                    zis.closeEntry()
                    entry = zis.nextEntry
                }
            }
        } catch (e: SmpException) {
            throw e
        } catch (e: Exception) {
            throw SmpException("zip", "Corrupted or unreadable ZIP archive: ${e.message}")
        }
        return entries
    }

    /** Extracts and strictly validates an MCUboot `.bin` or SMP `.zip` firmware package per docs/PROTOCOLS.md §10.4. */
    fun extractPackage(
        payload: ByteArray,
        expectedModel: String? = null,
        expectedVersion: String? = null,
        expectedMcubootHashHex: String? = null,
    ): McubootImage {
        if (payload.isEmpty() || payload.size > MAX_IMAGE_BYTES) {
            throw SmpException("zip", "Firmware package size invalid (${payload.size} bytes)")
        }
        val image = when {
            looksLikeZip(payload) -> extractZipPackage(payload, expectedModel, expectedVersion)
            hasMcubootMagic(payload) -> parseMcubootImage(payload)
            else -> throw SmpException("zip", "Not a valid MCUboot .bin or SMP .zip package")
        }
        if (expectedMcubootHashHex != null) {
            if (!HEX64.matches(expectedMcubootHashHex) ||
                !expectedMcubootHashHex.lowercase().equals(image.mcubootHashHex, ignoreCase = false)
            ) {
                throw SmpException("sha256_mismatch", "mcuboot_hash metadata does not match image TLV SHA-256")
            }
        }
        return image
    }

    private fun extractZipPackage(
        payload: ByteArray,
        expectedModel: String?,
        expectedVersion: String?,
    ): McubootImage {
        val entries = readZipEntriesSafe(payload)

        val manifestBytes = entries["manifest.json"]
            ?: throw SmpException("zip", "SMP ZIP missing manifest.json")
        val manifest = try {
            JSONObject(String(manifestBytes, Charsets.UTF_8))
        } catch (e: Exception) {
            throw SmpException("zip", "Invalid manifest.json: ${e.message}")
        }

        val mTransport = if (manifest.has("transport") && !manifest.isNull("transport")) {
            manifest.opt("transport") as? String
        } else {
            null
        }
        if (mTransport != TRANSPORT_MCUMGR || manifest.has("manifest")) {
            throw SmpException("transportMismatch", "ZIP manifest transport is ${mTransport ?: "legacy_dfu"}, expected $TRANSPORT_MCUMGR")
        }
        if (manifest.has("format") && manifest.optString("format") != "mcuboot_zip") {
            throw SmpException("zip", "Unsupported MCUboot zip format: ${manifest.optString("format")}")
        }
        if (expectedModel != null && manifest.has("model") && manifest.optString("model") != expectedModel) {
            throw SmpException("model", "Manifest model does not match $expectedModel")
        }
        if (expectedVersion != null && manifest.has("version") && manifest.optString("version") != expectedVersion) {
            throw SmpException("zip", "Manifest version does not match $expectedVersion")
        }

        val files = manifest.optJSONArray("files")
            ?: throw SmpException("zip", "MCUboot manifest missing files array")
        val primary = mutableListOf<JSONObject>()
        for (i in 0 until files.length()) {
            val item = files.optJSONObject(i) ?: continue
            val idxObj = if (item.has("image_index")) item.get("image_index") else 0
            if (idxObj is Boolean || (idxObj !is Int && idxObj !is Long)) continue
            if ((idxObj as Number).toLong() == 0L) primary.add(item)
        }
        if (primary.size != 1) {
            throw SmpException("zip", "MCUboot manifest must contain exactly one image_index=0 entry")
        }
        val entryObj = primary[0]
        val member = entryObj.opt("file") as? String
        if (member == null || !isSafeZipPath(member)) {
            throw SmpException("zip", "Invalid MCUboot manifest file path")
        }
        val binBytes = entries[member]
            ?: throw SmpException("zip", "MCUboot image $member missing from ZIP")

        if (!entryObj.has("size") || !entryObj.has("sha256") || !entryObj.has("mcuboot_hash")) {
            throw SmpException("zip", "MCUboot manifest primary entry requires size, sha256, and mcuboot_hash")
        }
        val sizeObj = entryObj.get("size")
        if (sizeObj is Boolean || sizeObj !is Number || sizeObj.toLong() != binBytes.size.toLong()) {
            throw SmpException("zip", "MCUboot manifest size mismatch")
        }
        val shaStr = entryObj.opt("sha256") as? String
        if (shaStr == null || !HEX64.matches(shaStr)) {
            throw SmpException("zip", "MCUboot manifest sha256 invalid")
        }
        val actualFileSha = toHex(sha256(binBytes, 0, binBytes.size))
        if (!shaStr.lowercase().equals(actualFileSha, ignoreCase = false)) {
            throw SmpException("sha256_mismatch", "MCUboot manifest sha256 mismatch")
        }

        val parsed = parseMcubootImage(binBytes)
        val mhStr = entryObj.opt("mcuboot_hash") as? String
        if (mhStr == null || !HEX64.matches(mhStr)) {
            throw SmpException("zip", "MCUboot manifest mcuboot_hash invalid")
        }
        if (!mhStr.lowercase().equals(parsed.mcubootHashHex, ignoreCase = false)) {
            throw SmpException("sha256_mismatch", "MCUboot manifest mcuboot_hash mismatch")
        }
        return parsed
    }

    internal fun isSafeZipPath(name: String): Boolean {
        if (name.isEmpty() || name.startsWith("/") || name.contains("\\") || name.contains('\u0000')) return false
        val trimmed = name.trimEnd('/')
        if (trimmed.isEmpty()) return false
        return trimmed.split('/').none { it.isEmpty() || it == "." || it == ".." }
    }

    private fun looksLikeZip(data: ByteArray): Boolean =
        data.size >= 4 && data[0] == 0x50.toByte() && data[1] == 0x4B.toByte() &&
            data[2] == 0x03.toByte() && data[3] == 0x04.toByte()

    private fun hasMcubootMagic(data: ByteArray): Boolean =
        data.size >= 4 &&
            data[0] == 0x3D.toByte() && data[1] == 0xB8.toByte() &&
            data[2] == 0xF3.toByte() && data[3] == 0x96.toByte()

    private fun readLimitedStream(
        input: java.io.InputStream,
        maxBytes: Int,
        onRead: (Int) -> Unit,
    ): ByteArray {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(8192)
        var total = 0
        while (true) {
            val n = input.read(buf)
            if (n < 0) break
            total += n
            if (total > maxBytes) throw SmpException("zip", "ZIP entry exceeds $maxBytes bytes")
            onRead(n)
            out.write(buf, 0, n)
        }
        return out.toByteArray()
    }

    fun sha256(data: ByteArray, offset: Int = 0, length: Int = data.size): ByteArray {
        val md = MessageDigest.getInstance("SHA-256")
        md.update(data, offset, length)
        return md.digest()
    }

    fun toHex(bytes: ByteArray): String = bytes.joinToString("") { "%02x".format(it) }

    fun fromHex(hex: String): ByteArray {
        require(hex.length % 2 == 0) { "Hex string must have even length" }
        return ByteArray(hex.length / 2) { i ->
            hex.substring(i * 2, i * 2 + 2).toInt(16).toByte()
        }
    }

    /** Guards all post-[Ownership.takeDfu] initialization (DfuLog, temp files, worker/service launch) until
     *  the background runner has successfully taken ownership. Guarantees [setBusy](false), [finishDfu], and [relink]
     *  run exactly once even if logging or launch throws. */
    internal fun launchWithOwnershipHandoff(
        setState: (Map<String, Any?>) -> Unit,
        setBusy: (Boolean) -> Unit,
        finishDfu: () -> Unit,
        relink: () -> Unit,
        prepareAndStart: (cleanupOnce: () -> Unit) -> Unit,
    ) {
        val cleaned = AtomicBoolean(false)
        val cleanupOnce: () -> Unit = {
            if (cleaned.compareAndSet(false, true)) {
                runCatching { setBusy(false) }
                runCatching { finishDfu() }
                runCatching { relink() }
            }
        }
        var handedOff = false
        try {
            prepareAndStart(cleanupOnce)
            handedOff = true
        } catch (t: Throwable) {
            runCatching { setState(say("dfuFailed", "detail" to (t.message ?: "$t"))) }
            throw t
        } finally {
            if (!handedOff) cleanupOnce()
        }
    }

    /** Executes an SMP upgrade with guaranteed state/log/ownership/relink teardown on every exit path.
     *  Log I/O errors never abort cleanup. Extracted so JVM unit tests can assert cleanup guarantees. */
    internal fun runManagedUpgrade(
        image: McubootImage,
        log: DfuLog?,
        setState: (Map<String, Any?>) -> Unit,
        setBusy: (Boolean) -> Unit,
        onCompleteVersion: (String) -> Unit,
        finishDfu: () -> Unit,
        relink: () -> Unit,
        connectAndRun: (onConnected: () -> Unit, runClient: (SmpGattTransport) -> Unit) -> Unit,
        cleanupOnce: (() -> Unit)? = null,
        clientFactory: (SmpGattTransport) -> SmpClient = { SmpClient(it) },
    ) {
        val localCleaned = AtomicBoolean(false)
        val doCleanup = cleanupOnce ?: {
            if (localCleaned.compareAndSet(false, true)) {
                runCatching { setBusy(false) }
                runCatching { finishDfu() }
                runCatching { relink() }
            }
        }
        setState(say("dfuPreparing"))
        setBusy(true)
        try {
            setState(say("connecting"))
            connectAndRun(
                {
                    setState(say("dfuStarting"))
                    runCatching { log?.reached("boot") }
                },
                { transport ->
                    val client = clientFactory(transport)
                    client.upgrade(
                        image = image,
                        onStage = { stage -> runCatching { log?.reached(stage) } },
                        onProgress = { pct, kbps ->
                            val rounded = Math.round(kbps * 10) / 10.0
                            setState(say("dfuProgress", "pct" to pct, "kbps" to rounded))
                            runCatching { log?.progress(pct, kbps) }
                        },
                    )
                },
            )
            runCatching { log?.done() }
            setState(say("dfuDone"))
            log?.let { runCatching { onCompleteVersion(it.to) } }
        } catch (e: SmpException) {
            runCatching { log?.fail(e.errorCode, e.message) }
            setState(say("dfuFailed", "detail" to e.message))
            Log.w("live-record", "smp dfu failed [${e.code}]: ${e.message}")
        } catch (e: Throwable) {
            val detail = e.message ?: "$e"
            runCatching { log?.fail(null, detail) }
            setState(say("dfuFailed", "detail" to detail))
            Log.w("live-record", "smp dfu failed: $detail", e)
        } finally {
            doCleanup()
        }
    }

    /** Creates and starts the SMP worker thread with full pre-handoff exception protection. */
    internal fun startManagedWorker(
        image: McubootImage,
        log: DfuLog?,
        setState: (Map<String, Any?>) -> Unit,
        setBusy: (Boolean) -> Unit,
        onCompleteVersion: (String) -> Unit,
        finishDfu: () -> Unit,
        relink: () -> Unit,
        connectAndRun: (onConnected: () -> Unit, runClient: (SmpGattTransport) -> Unit) -> Unit,
        cleanupOnce: (() -> Unit)? = null,
        startThread: (Runnable) -> Unit = { r -> Thread(r, "smp-dfu").start() },
    ) {
        val localCleaned = AtomicBoolean(false)
        val doCleanup = cleanupOnce ?: {
            if (localCleaned.compareAndSet(false, true)) {
                runCatching { setBusy(false) }
                runCatching { finishDfu() }
                runCatching { relink() }
            }
        }
        setState(say("dfuPreparing"))
        setBusy(true)
        var handedOff = false
        try {
            startThread(
                Runnable {
                    runManagedUpgrade(
                        image = image,
                        log = log,
                        setState = setState,
                        setBusy = setBusy,
                        onCompleteVersion = onCompleteVersion,
                        finishDfu = finishDfu,
                        relink = relink,
                        connectAndRun = connectAndRun,
                        cleanupOnce = doCleanup,
                    )
                },
            )
            handedOff = true
        } catch (e: Throwable) {
            val detail = e.message ?: "thread start failed"
            runCatching { log?.fail(null, detail) }
            runCatching { setState(say("dfuFailed", "detail" to detail)) }
            Log.w("live-record", "smp dfu worker start failed: $detail", e)
            throw e
        } finally {
            if (!handedOff) doCleanup()
        }
    }

    /** Starts an asynchronous BLE SMP/MCUmgr OTA session to [address].
     *  Caller must already have validated model/transport/battery/SHA-256 and acquired [Ownership.takeDfu]. */
    @SuppressLint("MissingPermission")
    fun start(ctx: Context, address: String, name: String, image: McubootImage, cleanupOnce: (() -> Unit)? = null) {
        val prefs = RecordingAccount.prefs(ctx)
        val session = RecordingAccount.epoch(ctx)
        val activeLog = Dfu.log
        Log.i("live-record", "smp dfu ${image.version} (${image.bytes.size} B, hash ${image.mcubootHashHex.take(8)}) to $name ($address)")
        startManagedWorker(
            image = image,
            log = activeLog,
            setState = { Dfu.state = it },
            setBusy = { Dfu.busy = it },
            onCompleteVersion = { ver -> BoundDeviceStore.update(prefs, name) { d -> d.copy(fw = ver) } },
            finishDfu = { Ownership.finishDfu() },
            relink = { if (RecordingAccount.epoch(ctx) == session) RecorderService.relink(ctx, name) },
            connectAndRun = { onReady, runClient ->
                val sessionRunner = AndroidBleSmpSession(ctx, address)
                sessionRunner.use {
                    sessionRunner.open()
                    onReady()
                    runClient(sessionRunner)
                }
            },
            cleanupOnce = cleanupOnce,
        )
    }

    /** Single-use Android BLE GATT session for SMP Write-Without-Response + Notify transport. */
    @SuppressLint("MissingPermission")
    private class AndroidBleSmpSession(
        private val ctx: Context,
        private val address: String,
    ) : SmpGattTransport, AutoCloseable {
        private sealed class NotifyItem {
            class Data(val bytes: ByteArray) : NotifyItem()
            class Disconnected(val status: Int) : NotifyItem()
        }

        private val notifications = LinkedBlockingQueue<NotifyItem>()
        private val connectedFuture = CompletableFuture<Unit>()
        private val disconnectedFuture = CompletableFuture<Unit>()
        @Volatile private var mtuFuture: CompletableFuture<Int>? = null
        @Volatile private var servicesFuture: CompletableFuture<Unit>? = null
        @Volatile private var descriptorFuture: CompletableFuture<Unit>? = null
        @Volatile private var writeFuture: CompletableFuture<Unit>? = null
        @Volatile private var disconnected = false
        @Volatile private var gatt: BluetoothGatt? = null
        @Volatile private var smpChar: BluetoothGattCharacteristic? = null
        @Volatile override var mtu: Int = 23
            private set

        private val callback = object : BluetoothGattCallback() {
            override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
                if (g !== gatt) return
                if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
                    connectedFuture.complete(Unit)
                } else if (newState == BluetoothProfile.STATE_DISCONNECTED || status != BluetoothGatt.GATT_SUCCESS) {
                    disconnected = true
                    disconnectedFuture.complete(Unit)
                    val err = SmpDisconnectedException("BLE disconnected (status=$status)")
                    connectedFuture.completeExceptionally(err)
                    mtuFuture?.completeExceptionally(err)
                    servicesFuture?.completeExceptionally(err)
                    descriptorFuture?.completeExceptionally(err)
                    writeFuture?.completeExceptionally(err)
                    notifications.offer(NotifyItem.Disconnected(status))
                }
            }

            override fun onMtuChanged(g: BluetoothGatt, newMtu: Int, status: Int) {
                if (g !== gatt) return
                val effective = if (status == BluetoothGatt.GATT_SUCCESS && newMtu >= 23) newMtu else 23
                mtu = effective
                mtuFuture?.complete(effective)
            }

            override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
                if (g !== gatt) return
                if (status == BluetoothGatt.GATT_SUCCESS) servicesFuture?.complete(Unit)
                else servicesFuture?.completeExceptionally(SmpException("dfuNoService", "GATT service discovery failed ($status)", status))
            }

            override fun onDescriptorWrite(g: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) {
                if (g !== gatt) return
                if (status == BluetoothGatt.GATT_SUCCESS) descriptorFuture?.complete(Unit)
                else descriptorFuture?.completeExceptionally(SmpException("dfuRefused", "CCCD write failed ($status)", status))
            }

            override fun onCharacteristicWrite(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) {
                if (g !== gatt) return
                if (status == BluetoothGatt.GATT_SUCCESS) writeFuture?.complete(Unit)
                else writeFuture?.completeExceptionally(SmpException("write_failed", "SMP write failed ($status)", status))
            }

            override fun onCharacteristicChanged(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic, value: ByteArray) {
                if (g !== gatt || characteristic.uuid != SMP_CHAR_UUID) return
                notifications.offer(NotifyItem.Data(value.clone()))
            }

            @Deprecated("before Android 13")
            @Suppress("DEPRECATION")
            override fun onCharacteristicChanged(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic) {
                val bytes = characteristic.value ?: return
                onCharacteristicChanged(g, characteristic, bytes)
            }
        }

        fun open() {
            val adapter = ctx.getSystemService(BluetoothManager::class.java)?.adapter
                ?: throw SmpException("dfuNoBluetooth", "Bluetooth adapter unavailable")
            if (!adapter.isEnabled) throw SmpException("dfuNoBluetooth", "Bluetooth is turned off")
            val device = adapter.getRemoteDevice(address)
            val g = device.connectGatt(ctx, false, callback, BluetoothDevice.TRANSPORT_LE)
                ?: throw SmpException("dfuNoConnect", "connectGatt returned null")
            gatt = g

            awaitFuture(connectedFuture, 15_000L, "dfuNoConnect", "Timed out connecting to device")

            // Request MTU 517; smoothly fall back to 23 if unsupported or timed out.
            val mf = CompletableFuture<Int>()
            mtuFuture = mf
            if (g.requestMtu(517)) {
                mtu = runCatching { mf.get(5, TimeUnit.SECONDS) }.getOrDefault(23).coerceAtLeast(23)
            } else {
                mtu = 23
            }
            Log.i("live-record", "smp dfu negotiated mtu=$mtu")

            val sf = CompletableFuture<Unit>()
            servicesFuture = sf
            if (!g.discoverServices()) {
                throw SmpException("dfuNoService", "discoverServices failed to start")
            }
            awaitFuture(sf, 15_000L, "dfuNoService", "Service discovery timed out")

            val ch = g.getService(SMP_SERVICE_UUID)?.getCharacteristic(SMP_CHAR_UUID)
                ?: throw SmpException("dfuNoService", "SMP service/characteristic not found on device")
            smpChar = ch

            if (!g.setCharacteristicNotification(ch, true)) {
                throw SmpException("dfuRefused", "setCharacteristicNotification failed")
            }
            val cccd = ch.getDescriptor(Ble.CCCD)
                ?: throw SmpException("dfuNoService", "SMP CCCD descriptor missing")
            val df = CompletableFuture<Unit>()
            descriptorFuture = df
            val ok = writeDescriptorCompat(g, cccd, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)
            if (!ok) throw SmpException("dfuRefused", "Failed to write SMP CCCD")
            awaitFuture(df, 10_000L, "dfuRefused", "Timed out enabling SMP notifications")
        }

        override fun writeChunk(chunk: ByteArray) {
            if (disconnected) throw SmpDisconnectedException()
            val g = gatt ?: throw SmpDisconnectedException()
            val ch = smpChar ?: throw SmpException("dfuNoService", "SMP characteristic unavailable")
            val wf = CompletableFuture<Unit>()
            writeFuture = wf
            var started = false
            for (attempt in 0 until 20) {
                if (disconnected) throw SmpDisconnectedException()
                if (writeNoResponseCompat(g, ch, chunk)) {
                    started = true
                    break
                }
                Thread.sleep(25)
            }
            if (!started) {
                throw SmpException("write_failed", "SMP Write Without Response could not start")
            }
            awaitFuture(wf, 5_000L, "timeout", "SMP characteristic write timed out")
        }

        override fun readNotifyChunk(timeoutMs: Long): ByteArray? {
            if (disconnected && notifications.isEmpty()) throw SmpDisconnectedException()
            val item = notifications.poll(timeoutMs, TimeUnit.MILLISECONDS) ?: return null
            return when (item) {
                is NotifyItem.Data -> item.bytes
                is NotifyItem.Disconnected -> throw SmpDisconnectedException("BLE disconnected (status=${item.status})")
            }
        }

        override fun waitForDisconnect(timeoutMs: Long): Boolean {
            if (disconnected) return true
            if (timeoutMs <= 0L) return false
            return try {
                disconnectedFuture.get(timeoutMs, TimeUnit.MILLISECONDS)
                true
            } catch (_: java.util.concurrent.TimeoutException) {
                false
            } catch (_: Exception) {
                disconnected
            }
        }

        override fun close() {
            val g = gatt
            gatt = null
            runCatching { g?.disconnect() }
            runCatching { g?.close() }
        }

        private fun <T> awaitFuture(f: CompletableFuture<T>, timeoutMs: Long, timeoutCode: String, timeoutMsg: String): T {
            return try {
                f.get(timeoutMs, TimeUnit.MILLISECONDS)
            } catch (e: java.util.concurrent.TimeoutException) {
                throw SmpException(timeoutCode, timeoutMsg)
            } catch (e: java.util.concurrent.ExecutionException) {
                val cause = e.cause
                when (cause) {
                    is SmpException -> throw cause
                    is SmpDisconnectedException -> throw cause
                    else -> throw SmpException(timeoutCode, cause?.message ?: timeoutMsg)
                }
            }
        }

        @Suppress("DEPRECATION")
        private fun writeDescriptorCompat(g: BluetoothGatt, d: BluetoothGattDescriptor, value: ByteArray): Boolean =
            if (Build.VERSION.SDK_INT >= 33) g.writeDescriptor(d, value) == BluetoothGatt.GATT_SUCCESS
            else {
                d.value = value
                g.writeDescriptor(d)
            }

        @Suppress("DEPRECATION")
        private fun writeNoResponseCompat(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray): Boolean =
            if (Build.VERSION.SDK_INT >= 33) {
                g.writeCharacteristic(c, value, BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE) == BluetoothGatt.GATT_SUCCESS
            } else {
                c.writeType = BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
                c.value = value
                g.writeCharacteristic(c)
            }
    }
}
