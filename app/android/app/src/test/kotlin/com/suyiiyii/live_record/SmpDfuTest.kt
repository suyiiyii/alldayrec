package com.suyiiyii.live_record

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.ArrayDeque
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/** Deterministic byte-level golden vector tests (docs/test-vectors/mcumgr_smp_v1.json) and simulated
 *  SMP peripheral state-machine tests for SmpDfu, Ble.detectOtaTransport, and Dfu.transportRefusal. */
class SmpDfuTest {

    private fun loadVectors(): JSONObject {
        var dir = File(System.getProperty("user.dir") ?: ".").canonicalFile
        while (true) {
            val candidate = File(dir, "docs/test-vectors/mcumgr_smp_v1.json")
            if (candidate.isFile) return JSONObject(candidate.readText(Charsets.UTF_8))
            val parent = dir.parentFile ?: error("Could not locate docs/test-vectors/mcumgr_smp_v1.json")
            dir = parent
        }
    }

    private fun jsonToCborModel(v: Any?): Any? = when (v) {
        null, JSONObject.NULL -> null
        is Boolean -> v
        is Int -> v.toLong()
        is Long -> v
        is Number -> v.toLong()
        is String -> v
        is JSONArray -> List(v.length()) { i -> jsonToCborModel(v.get(i)) }
        is JSONObject -> {
            if (v.length() == 1 && v.has("\$bytes_hex")) {
                SmpDfu.fromHex(v.getString("\$bytes_hex"))
            } else {
                val map = LinkedHashMap<String, Any?>()
                for (k in v.keys()) map[k] = jsonToCborModel(v.get(k))
                map
            }
        }
        else -> error("Unsupported JSON value: $v")
    }

    private fun assertCborEquals(expected: Any?, actual: Any?, path: String) {
        when (expected) {
            null -> assertNull(path, actual)
            is ByteArray -> {
                assertTrue("$path expected ByteArray but got ${actual?.javaClass}", actual is ByteArray)
                assertArrayEquals(path, expected, actual as ByteArray)
            }
            is Number -> {
                assertTrue("$path expected Number but got ${actual?.javaClass}", actual is Number)
                assertEquals(path, expected.toLong(), (actual as Number).toLong())
            }
            is Boolean, is String -> assertEquals(path, expected, actual)
            is List<*> -> {
                assertTrue("$path expected List but got ${actual?.javaClass}", actual is List<*>)
                val act = actual as List<*>
                assertEquals("$path size", expected.size, act.size)
                for (i in expected.indices) assertCborEquals(expected[i], act[i], "$path[$i]")
            }
            is Map<*, *> -> {
                assertTrue("$path expected Map but got ${actual?.javaClass}", actual is Map<*, *>)
                val act = actual as Map<*, *>
                assertEquals("$path keys", expected.keys, act.keys)
                for ((k, ev) in expected) assertCborEquals(ev, act[k], "$path.$k")
            }
            else -> assertEquals(path, expected, actual)
        }
    }

    private fun makeZip(entries: Map<String, ByteArray>): ByteArray {
        val baos = ByteArrayOutputStream()
        ZipOutputStream(baos).use { zos ->
            for ((name, bytes) in entries) {
                zos.putNextEntry(ZipEntry(name))
                zos.write(bytes)
                zos.closeEntry()
            }
        }
        return baos.toByteArray()
    }

    private fun validVectorImage(name: String = "valid_basic"): McubootImage {
        val images = loadVectors().getJSONArray("mcuboot_images")
        for (i in 0 until images.length()) {
            val item = images.getJSONObject(i)
            if (item.getString("name") == name) {
                return SmpDfu.parseMcubootImage(SmpDfu.fromHex(item.getString("image_hex")))
            }
        }
        error("Vector image $name not found")
    }

    // -------------------------------------------------------------------------
    // 1. Golden vector suite (docs/test-vectors/mcumgr_smp_v1.json)
    // -------------------------------------------------------------------------

    @Test
    fun goldenConstantsAndUuidsMatchSpec() {
        val root = loadVectors()
        val uuids = root.getJSONObject("uuids")
        assertEquals(uuids.getString("smp_service").lowercase(), SmpDfu.SMP_SERVICE_UUID.toString().lowercase())
        assertEquals(uuids.getString("smp_characteristic").lowercase(), SmpDfu.SMP_CHAR_UUID.toString().lowercase())
        assertEquals(uuids.getString("legacy_dfu_service").lowercase(), SmpDfu.LEGACY_DFU_SERVICE_UUID.toString().lowercase())

        val smp = root.getJSONObject("smp_constants")
        assertEquals(smp.getInt("header_size"), SmpDfu.HEADER_SIZE)
        assertEquals(smp.getInt("max_frame_size"), SmpDfu.MAX_FRAME_SIZE)
        assertEquals(smp.getInt("min_first_upload_data_bytes"), SmpDfu.MIN_FIRST_UPLOAD_DATA_BYTES)

        val mcuboot = root.getJSONObject("mcuboot_constants")
        assertEquals(mcuboot.getLong("image_magic"), SmpDfu.MCUBOOT_MAGIC)
        assertEquals(mcuboot.getInt("tlv_prot_info_magic"), SmpDfu.MCUBOOT_TLV_PROT_INFO_MAGIC)
        assertEquals(mcuboot.getInt("tlv_info_magic"), SmpDfu.MCUBOOT_TLV_INFO_MAGIC)
        assertEquals(mcuboot.getInt("tlv_type_sha256"), SmpDfu.MCUBOOT_TLV_SHA256)
    }

    @Test
    fun goldenCborVectorsAll33EncodeDecodeAnd2IndefiniteDecode() {
        val root = loadVectors()
        val vectors = root.getJSONArray("cbor_vectors")
        assertEquals("Expected 33 deterministic CBOR vectors", 33, vectors.length())
        for (i in 0 until vectors.length()) {
            val v = vectors.getJSONObject(i)
            val name = v.getString("name")
            val model = jsonToCborModel(v.get("value"))
            val expectedHex = v.getString("cbor_hex")

            val encoded = SmpCbor.encode(model)
            assertEquals("encode $name", expectedHex, SmpDfu.toHex(encoded))

            val decoded = SmpCbor.decode(SmpDfu.fromHex(expectedHex))
            assertCborEquals(model, decoded, "decode $name")
        }

        val decodeOnly = root.getJSONArray("cbor_decode_only_vectors")
        assertEquals("Expected 2 indefinite-length decode vectors", 2, decodeOnly.length())
        for (i in 0 until decodeOnly.length()) {
            val v = decodeOnly.getJSONObject(i)
            val name = v.getString("name")
            val expected = jsonToCborModel(v.get("expected"))
            val decoded = SmpCbor.decode(SmpDfu.fromHex(v.getString("cbor_hex")))
            assertCborEquals(expected, decoded, "decode_only $name")
        }
    }

    @Test
    fun goldenSmpFramesAllEncodeDecodeAndErrorDetection() {
        val root = loadVectors()
        val frames = root.getJSONArray("smp_frames")
        assertEquals("Expected 21 SMP frame vectors", 21, frames.length())
        var sawMatchTrue = false
        var sawMatchFalse = false
        var sawMatchOmitted = false
        var sawV1RcErr = false
        var sawV2GroupErr = false

        for (i in 0 until frames.length()) {
            val f = frames.getJSONObject(i)
            val name = f.getString("name")
            val ver = f.getInt("ver")
            val op = f.getInt("op")
            val flags = f.getInt("flags")
            val len = f.getInt("len")
            val group = f.getInt("group")
            val seq = f.getInt("seq")
            val id = f.getInt("id")
            @Suppress("UNCHECKED_CAST")
            val body = jsonToCborModel(f.getJSONObject("body")) as Map<String, Any?>
            val expectedBodyHex = f.getString("body_cbor_hex")
            val expectedFrameHex = f.getString("frame_hex")

            assertEquals("body_cbor $name", expectedBodyHex, SmpDfu.toHex(SmpCbor.encode(body)))
            val encoded = SmpFrame.encode(ver, op, group, seq, id, body, flags)
            assertEquals("frame_hex $name", expectedFrameHex, SmpDfu.toHex(encoded))

            val (hdr, decodedBody) = SmpFrame.decode(SmpDfu.fromHex(expectedFrameHex))
            assertEquals("$name ver", ver, hdr.version)
            assertEquals("$name op", op, hdr.op)
            assertEquals("$name flags", flags, hdr.flags)
            assertEquals("$name len", len, hdr.length)
            assertEquals("$name group", group, hdr.group)
            assertEquals("$name seq", seq, hdr.seq)
            assertEquals("$name id", id, hdr.commandId)
            assertCborEquals(body, decodedBody, "$name body")

            when (name) {
                "image_upload_final_rsp_v2_match_true" -> {
                    sawMatchTrue = true
                    SmpDfu.checkSmpError(decodedBody)
                    assertEquals(true, decodedBody["match"])
                }
                "image_upload_final_rsp_v2_match_false" -> {
                    sawMatchFalse = true
                    SmpDfu.checkSmpError(decodedBody)
                    assertEquals(false, decodedBody["match"])
                }
                "image_upload_final_rsp_v2_match_omitted" -> {
                    sawMatchOmitted = true
                    SmpDfu.checkSmpError(decodedBody)
                    assertFalse(decodedBody.containsKey("match"))
                }
                "image_upload_err_v1_rc" -> {
                    sawV1RcErr = true
                    val ex = assertThrowsSmp { SmpDfu.checkSmpError(decodedBody) }
                    assertEquals("smp_error", ex.code)
                    assertEquals(3, ex.errorCode)
                }
                "image_upload_err_v2_group_err" -> {
                    sawV2GroupErr = true
                    val ex = assertThrowsSmp { SmpDfu.checkSmpError(decodedBody) }
                    assertEquals("smp_error", ex.code)
                    assertEquals(20, ex.errorCode)
                }
                "image_upload_err_v2_invalid_hash" -> {
                    val ex = assertThrowsSmp { SmpDfu.checkSmpError(decodedBody) }
                    assertEquals("smp_error", ex.code)
                    assertEquals(24, ex.errorCode)
                }
            }
        }
        assertTrue(sawMatchTrue && sawMatchFalse && sawMatchOmitted && sawV1RcErr && sawV2GroupErr)
    }

    @Test
    fun goldenReassemblyVectorsAll4() {
        val root = loadVectors()
        val vectors = root.getJSONArray("reassembly_vectors")
        assertEquals("Expected 4 reassembly vectors", 4, vectors.length())

        for (i in 0 until vectors.length()) {
            val v = vectors.getJSONObject(i)
            val name = v.getString("name")
            val expectOk = v.getBoolean("expect_ok")
            val chunks = v.getJSONArray("chunks_hex")
            val reassembler = SmpReassembler()

            if (expectOk) {
                var result: ByteArray? = null
                for (c in 0 until chunks.length()) {
                    val chunkBytes = SmpDfu.fromHex(chunks.getString(c))
                    val out = reassembler.feed(chunkBytes)
                    if (c < chunks.length() - 1) {
                        assertNull("$name chunk $c should be partial", out)
                    } else {
                        result = out
                    }
                }
                assertNotNull("$name should yield complete frame", result)
                assertEquals(name, v.getString("expected_frame_hex"), SmpDfu.toHex(result!!))
            } else {
                val expectedErr = v.getString("expected_error")
                val ex = assertThrowsSmp {
                    for (c in 0 until chunks.length()) {
                        reassembler.feed(SmpDfu.fromHex(chunks.getString(c)))
                    }
                }
                assertEquals(name, expectedErr, ex.code)
            }
        }
    }

    @Test
    fun goldenWriteFragmentationVectorsAll2() {
        val root = loadVectors()
        val vectors = root.getJSONArray("write_fragmentation_vectors")
        assertEquals("Expected 2 write fragmentation vectors", 2, vectors.length())

        for (i in 0 until vectors.length()) {
            val v = vectors.getJSONObject(i)
            val name = v.getString("name")
            val mtu = v.getInt("mtu")
            val attPayload = v.getInt("att_payload")
            val frame = SmpDfu.fromHex(v.getString("frame_hex"))
            val expectedChunks = v.getJSONArray("write_chunks_hex")

            assertEquals("$name att_payload", attPayload, SmpDfu.attPayloadSize(mtu))
            val actual = SmpDfu.fragmentFrame(frame, mtu)
            assertEquals("$name chunk count", expectedChunks.length(), actual.size)
            for (c in actual.indices) {
                assertEquals("$name chunk $c", expectedChunks.getString(c), SmpDfu.toHex(actual[c]))
            }
            // Verify min_first_data_bytes constraint on MTU=23
            assertEquals(32, SmpDfu.computeUploadChunkSize(0, 204, mtu))
        }
    }

    @Test
    fun goldenMcubootImageVectorsAll6() {
        val root = loadVectors()
        val images = root.getJSONArray("mcuboot_images")
        assertEquals("Expected 6 MCUboot image vectors", 6, images.length())

        for (i in 0 until images.length()) {
            val v = images.getJSONObject(i)
            val name = v.getString("name")
            val bytes = SmpDfu.fromHex(v.getString("image_hex"))
            if (v.getBoolean("expect_valid")) {
                val parsed = SmpDfu.parseMcubootImage(bytes)
                assertEquals("$name size", v.getInt("size"), parsed.bytes.size)
                assertEquals("$name hdr_size", v.getInt("hdr_size"), parsed.hdrSize)
                assertEquals("$name img_size", v.getInt("img_size"), parsed.imgSize)
                assertEquals("$name protect_tlv_size", v.getInt("protect_tlv_size"), parsed.protectTlvSize)
                assertEquals("$name tlv_total_size", v.getInt("tlv_total_size"), parsed.tlvTotalSize)
                assertEquals("$name version", v.getString("version"), parsed.version)
                assertEquals("$name file_sha256", v.getString("file_sha256_hex"), parsed.fileSha256Hex)
                assertEquals("$name mcuboot_hash", v.getString("mcuboot_hash_hex"), parsed.mcubootHashHex)
            } else {
                val ex = assertThrowsSmp { SmpDfu.parseMcubootImage(bytes) }
                assertEquals(name, v.getString("expected_error"), ex.code)
            }
        }
    }

    // -------------------------------------------------------------------------
    // 2. Simulated SMP peripheral state-machine tests
    // -------------------------------------------------------------------------

    private class FakeSmpPeripheral(
        override val mtu: Int = 247,
        private val notifyChunkSize: Int = 20,
        private val responseVersion: Int = SmpDfu.SMP_VER_V2,
        private val useIndefiniteCbor: Boolean = true,
        private val slot0Hash: ByteArray = ByteArray(32) { 0x10 },
        private val slot0Confirmed: Boolean = true,
        private val preloadedSlot1Hash: ByteArray? = null,
        private val resumePrefixBytes: ByteArray? = null,
        private val finalMatchValue: Boolean? = true,
        private val omitFinalMatch: Boolean = false,
        private val failUploadWithV1Rc: Int? = null,
        private val failUploadWithV2Err: Pair<Int, Int>? = null,
        private val corruptSlot1HashAfterUpload: Boolean = false,
        private val badOffsetReturn: Int? = null,
        private val disconnectAtUploadChunk: Int? = null,
        private val timeoutAtUploadChunk: Int? = null,
        private val disconnectOnReset: Boolean = true,
        private val disconnectBeforeResetWriteCommit: Boolean = false,
        private val delayedDisconnectAfterResetMs: Long? = null,
        private val advanceClock: ((Long) -> Unit)? = null,
        private val onWaitForDisconnect: (() -> Unit)? = null,
    ) : SmpGattTransport {
        private sealed class FakeEvent {
            class Data(val bytes: ByteArray) : FakeEvent()
            object Disconnect : FakeEvent()
        }

        private val rxReassembler = SmpReassembler()
        private val notifyQueue = ArrayDeque<FakeEvent>()
        private var disconnected = false
        private var waitingResetDisconnectElapsedMs = 0L

        var uploadPackets = 0
        var firstUploadDataLen = -1
        var receivedBytes = ByteArray(0)
        var stateWriteCalls = mutableListOf<Pair<ByteArray, Boolean>>()
        var resetCalls = 0
        var waitForDisconnectCalls = 0
        private var uploadedHash: ByteArray? = preloadedSlot1Hash
        private var slot1Pending = false
        private var slot1Permanent = false

        override fun writeChunk(chunk: ByteArray) {
            if (disconnected) throw SmpDisconnectedException("link dropped")
            assertTrue("Uplink write chunk exceeds ATT MTU-3", chunk.size <= SmpDfu.attPayloadSize(mtu))
            if (disconnectBeforeResetWriteCommit && chunk.size >= SmpDfu.HEADER_SIZE) {
                val hdr = runCatching { SmpHeader.decode(chunk) }.getOrNull()
                if (hdr != null && hdr.group == SmpDfu.GROUP_OS && hdr.commandId == SmpDfu.CMD_OS_RESET) {
                    disconnected = true
                    throw SmpDisconnectedException("link dropped before Reset write commit")
                }
            }
            val fullFrame = rxReassembler.feed(chunk) ?: return
            handleRequest(fullFrame)
        }

        override fun readNotifyChunk(timeoutMs: Long): ByteArray? {
            if (notifyQueue.isEmpty()) {
                if (disconnected) throw SmpDisconnectedException("link dropped")
                return null
            }
            return when (val next = notifyQueue.removeFirst()) {
                is FakeEvent.Data -> next.bytes
                FakeEvent.Disconnect -> {
                    disconnected = true
                    throw SmpDisconnectedException("link dropped")
                }
            }
        }

        override fun waitForDisconnect(timeoutMs: Long): Boolean {
            waitForDisconnectCalls++
            onWaitForDisconnect?.invoke()
            if (disconnected) return true
            val delay = delayedDisconnectAfterResetMs
            if (delay != null) {
                val step = minOf(timeoutMs, delay - waitingResetDisconnectElapsedMs)
                if (step > 0) {
                    waitingResetDisconnectElapsedMs += step
                    advanceClock?.invoke(step)
                }
                if (waitingResetDisconnectElapsedMs >= delay) {
                    disconnected = true
                    return true
                }
                return false
            }
            // Peripheral never disconnects: consume full remaining timeout on fake monotonic clock.
            advanceClock?.invoke(timeoutMs)
            return false
        }

        private fun handleRequest(frameBytes: ByteArray) {
            val (hdr, body) = SmpFrame.decode(frameBytes)
            val rspOp = hdr.op + 1
            when {
                hdr.group == SmpDfu.GROUP_IMAGE && hdr.commandId == SmpDfu.CMD_IMAGE_STATE && hdr.op == SmpDfu.OP_READ_REQ -> {
                    enqueueResponse(rspOp, hdr.group, hdr.seq, hdr.commandId, buildStateBody())
                }
                hdr.group == SmpDfu.GROUP_IMAGE && hdr.commandId == SmpDfu.CMD_IMAGE_UPLOAD && hdr.op == SmpDfu.OP_WRITE_REQ -> {
                    uploadPackets++
                    if (disconnectAtUploadChunk == uploadPackets) {
                        notifyQueue.addLast(FakeEvent.Disconnect)
                        return
                    }
                    if (timeoutAtUploadChunk == uploadPackets) {
                        return
                    }
                    failUploadWithV1Rc?.let { rc ->
                        enqueueResponse(rspOp, hdr.group, hdr.seq, hdr.commandId, mapOf("rc" to rc))
                        return
                    }
                    failUploadWithV2Err?.let { (g, rc) ->
                        enqueueResponse(rspOp, hdr.group, hdr.seq, hdr.commandId, mapOf("err" to mapOf("group" to g, "rc" to rc)))
                        return
                    }
                    val off = (body["off"] as Number).toInt()
                    val data = body["data"] as ByteArray
                    if (off == 0) {
                        firstUploadDataLen = data.size
                        val totalLen = (body["len"] as Number).toInt()
                        receivedBytes = ByteArray(totalLen)
                        if (resumePrefixBytes != null) {
                            System.arraycopy(resumePrefixBytes, 0, receivedBytes, 0, resumePrefixBytes.size)
                            enqueueResponse(rspOp, hdr.group, hdr.seq, hdr.commandId, mapOf("off" to resumePrefixBytes.size, "rc" to 0))
                            return
                        }
                    }
                    badOffsetReturn?.let { bad ->
                        enqueueResponse(rspOp, hdr.group, hdr.seq, hdr.commandId, mapOf("off" to bad, "rc" to 0))
                        return
                    }
                    System.arraycopy(data, 0, receivedBytes, off, data.size)
                    val newOff = off + data.size
                    val rsp = LinkedHashMap<String, Any?>()
                    rsp["off"] = newOff
                    if (newOff == receivedBytes.size) {
                        val parsed = runCatching { SmpDfu.parseMcubootImage(receivedBytes) }.getOrNull()
                        uploadedHash = when {
                            corruptSlot1HashAfterUpload -> ByteArray(32) { 0xEE.toByte() }
                            parsed != null -> parsed.mcubootHash
                            else -> ByteArray(32) { 0x99.toByte() }
                        }
                        if (!omitFinalMatch && finalMatchValue != null) {
                            rsp["match"] = finalMatchValue
                        }
                    }
                    enqueueResponse(rspOp, hdr.group, hdr.seq, hdr.commandId, rsp)
                }
                hdr.group == SmpDfu.GROUP_IMAGE && hdr.commandId == SmpDfu.CMD_IMAGE_STATE && hdr.op == SmpDfu.OP_WRITE_REQ -> {
                    val hash = body["hash"] as ByteArray
                    val confirm = body["confirm"] == true
                    stateWriteCalls.add(hash to confirm)
                    if (uploadedHash != null && hash.contentEquals(uploadedHash)) {
                        slot1Pending = true
                        if (confirm) slot1Permanent = true
                    }
                    enqueueResponse(rspOp, hdr.group, hdr.seq, hdr.commandId, buildStateBody())
                }
                hdr.group == SmpDfu.GROUP_OS && hdr.commandId == SmpDfu.CMD_OS_RESET && hdr.op == SmpDfu.OP_WRITE_REQ -> {
                    resetCalls++
                    if (disconnectOnReset) {
                        notifyQueue.addLast(FakeEvent.Disconnect)
                    } else {
                        enqueueResponse(rspOp, hdr.group, hdr.seq, hdr.commandId, emptyMap())
                    }
                }
                else -> fail("Unexpected SMP command group=${hdr.group} id=${hdr.commandId} op=${hdr.op}")
            }
        }

        private fun buildStateBody(): Map<String, Any?> {
            val images = mutableListOf<Map<String, Any?>>(
                mapOf(
                    "slot" to 0,
                    "version" to "1.0.0",
                    "hash" to slot0Hash,
                    "bootable" to true,
                    "pending" to false,
                    "confirmed" to slot0Confirmed,
                    "active" to true,
                    "permanent" to false,
                ),
            )
            uploadedHash?.let { h ->
                images.add(
                    mapOf(
                        "slot" to 1,
                        "version" to "1.2.3.4",
                        "hash" to h,
                        "bootable" to true,
                        "pending" to slot1Pending,
                        "confirmed" to false,
                        "active" to false,
                        "permanent" to slot1Permanent,
                    ),
                )
            }
            return mapOf("images" to images, "splitStatus" to 0)
        }

        private fun enqueueResponse(op: Int, group: Int, seq: Int, id: Int, body: Map<String, Any?>) {
            val bodyBytes = if (useIndefiniteCbor) encodeIndefiniteMap(body) else SmpCbor.encode(body)
            val hdr = SmpHeader(responseVersion, op, 0, bodyBytes.size, group, seq, id).encode()
            val frame = hdr + bodyBytes
            var pos = 0
            while (pos < frame.size) {
                val end = minOf(pos + notifyChunkSize, frame.size)
                notifyQueue.addLast(FakeEvent.Data(frame.copyOfRange(pos, end)))
                pos = end
            }
        }

        /** Simulates Zephyr zcbor indefinite-length map/array encoding (`0xBF ... 0xFF`, `0x9F ... 0xFF`). */
        private fun encodeIndefiniteMap(map: Map<*, *>): ByteArray {
            val out = ByteArrayOutputStream()
            out.write(0xBF)
            for ((k, v) in map) {
                out.write(SmpCbor.encode(k))
                when (v) {
                    is Map<*, *> -> out.write(encodeIndefiniteMap(v))
                    is List<*> -> {
                        out.write(0x9F)
                        for (item in v) {
                            if (item is Map<*, *>) out.write(encodeIndefiniteMap(item))
                            else out.write(SmpCbor.encode(item))
                        }
                        out.write(0xFF)
                    }
                    else -> out.write(SmpCbor.encode(v))
                }
            }
            out.write(0xFF)
            return out.toByteArray()
        }
    }

    @Test
    fun normalAbUpgradeMtu23AndMtu517WithTestModeOnly() {
        val img = validVectorImage("valid_basic")
        for (mtu in listOf(23, 247, 517)) {
            val peripheral = FakeSmpPeripheral(mtu = mtu, notifyChunkSize = 20, useIndefiniteCbor = true)
            val stages = mutableListOf<String>()
            val pcts = mutableListOf<Int>()
            SmpClient(peripheral).upgrade(
                image = img,
                onStage = { stages.add(it) },
                onProgress = { pct, _ -> pcts.add(pct) },
            )
            assertTrue("MTU=$mtu first upload data must be >= 32 B", peripheral.firstUploadDataLen >= 32)
            assertArrayEquals("MTU=$mtu full image bytes", img.bytes, peripheral.receivedBytes)
            assertEquals(listOf("send"), stages)
            assertEquals(100, pcts.last())
            assertEquals("Must send exactly one Image State Write", 1, peripheral.stateWriteCalls.size)
            assertArrayEquals(img.mcubootHash, peripheral.stateWriteCalls[0].first)
            assertFalse("Default AB OTA MUST use confirm=false (Test mode)", peripheral.stateWriteCalls[0].second)
            assertEquals("Must send OS Reset", 1, peripheral.resetCalls)
        }
    }

    @Test
    fun optionalConfirmImageSendsConfirmTrue() {
        val img = validVectorImage("valid_basic")
        val peripheral = FakeSmpPeripheral(mtu = 247, preloadedSlot1Hash = img.mcubootHash)
        val slots = SmpClient(peripheral).confirmImage(img.mcubootHash)
        assertEquals(1, peripheral.stateWriteCalls.size)
        assertTrue(peripheral.stateWriteCalls[0].second)
        assertTrue(slots.first { it.slot == 1 }.permanent)
    }

    @Test
    fun resumeFromNonZeroOffsetReturnedByFirmware() {
        val img = validVectorImage("valid_with_protected_tlv")
        val peripheral = FakeSmpPeripheral(mtu = 23, resumePrefixBytes = img.bytes.copyOfRange(0, 96))
        SmpClient(peripheral).upgrade(img)
        assertArrayEquals(img.bytes, peripheral.receivedBytes)
        assertEquals(1, peripheral.stateWriteCalls.size)
        assertFalse(peripheral.stateWriteCalls[0].second)
        assertEquals(1, peripheral.resetCalls)
    }

    @Test
    fun skipsUploadWhenSlot1AlreadyHasMatchingBootableImage() {
        val img = validVectorImage("valid_basic")
        val peripheral = FakeSmpPeripheral(mtu = 247, preloadedSlot1Hash = img.mcubootHash)
        SmpClient(peripheral).upgrade(img)
        assertEquals(0, peripheral.uploadPackets)
        assertEquals(1, peripheral.stateWriteCalls.size)
        assertFalse(peripheral.stateWriteCalls[0].second)
        assertEquals(1, peripheral.resetCalls)
    }

    @Test
    fun abortsImmediatelyOnFinalMatchFalseWithoutTestOrReset() {
        val img = validVectorImage("valid_basic")
        val peripheral = FakeSmpPeripheral(mtu = 247, finalMatchValue = false)
        val ex = assertThrowsSmp { SmpClient(peripheral).upgrade(img) }
        assertEquals("match_false", ex.code)
        assertEquals("MUST NOT call Image State Write on match=false", 0, peripheral.stateWriteCalls.size)
        assertEquals("MUST NOT call OS Reset on match=false", 0, peripheral.resetCalls)
    }

    @Test
    fun allowsOmittedMatchOnFinalUploadResponse() {
        val img = validVectorImage("valid_basic")
        val peripheral = FakeSmpPeripheral(mtu = 247, omitFinalMatch = true)
        SmpClient(peripheral).upgrade(img)
        assertEquals(1, peripheral.stateWriteCalls.size)
        assertEquals(1, peripheral.resetCalls)
    }

    @Test
    fun abortsOnSmpV1RcAndSmpV2ErrWithoutTestOrReset() {
        val img = validVectorImage("valid_basic")

        val pV1 = FakeSmpPeripheral(mtu = 247, responseVersion = SmpDfu.SMP_VER_V1, failUploadWithV1Rc = 3)
        val ex1 = assertThrowsSmp { SmpClient(pV1).upgrade(img) }
        assertEquals("smp_error", ex1.code)
        assertEquals(3, ex1.errorCode)
        assertEquals(0, pV1.stateWriteCalls.size)
        assertEquals(0, pV1.resetCalls)

        val pV2 = FakeSmpPeripheral(mtu = 247, responseVersion = SmpDfu.SMP_VER_V2, failUploadWithV2Err = 1 to 20)
        val ex2 = assertThrowsSmp { SmpClient(pV2).upgrade(img) }
        assertEquals("smp_error", ex2.code)
        assertEquals(20, ex2.errorCode)
        assertEquals(0, pV2.stateWriteCalls.size)
        assertEquals(0, pV2.resetCalls)
    }

    @Test
    fun abortsOnSlot1HashMismatchOrUnconfirmedSlot0OrBadOffset() {
        val img = validVectorImage("valid_basic")

        val badSlot1 = FakeSmpPeripheral(mtu = 247, corruptSlot1HashAfterUpload = true)
        val exHash = assertThrowsSmp { SmpClient(badSlot1).upgrade(img) }
        assertEquals("slot1_hash_mismatch", exHash.code)
        assertEquals(0, badSlot1.stateWriteCalls.size)
        assertEquals(0, badSlot1.resetCalls)

        val unconfirmed0 = FakeSmpPeripheral(mtu = 247, slot0Confirmed = false)
        val exSlot0 = assertThrowsSmp { SmpClient(unconfirmed0).upgrade(img) }
        assertEquals("slot0_unconfirmed", exSlot0.code)
        assertEquals(0, unconfirmed0.uploadPackets)

        val badOff = FakeSmpPeripheral(mtu = 247, badOffsetReturn = 999999)
        val exOff = assertThrowsSmp { SmpClient(badOff).upgrade(img) }
        assertEquals("invalid_offset", exOff.code)
        assertEquals(0, badOff.stateWriteCalls.size)
    }

    @Test
    fun managedUpgradeAlwaysReleasesOwnershipBusyAndRelinksOnSuccessDisconnectAndTimeout() {
        val img = validVectorImage("valid_basic")

        // 1) Success path
        run {
            val events = mutableListOf<String>()
            val states = mutableListOf<String>()
            var busy = false
            var finishedDfu = 0
            var relinked = 0
            var savedFw: String? = null
            val log = DfuLog("LR-R2C-1234", "20270101.000000-1111111", "20270101.120000-abcdef0",
                img.bytes.size, img.fileSha256Hex, 85,
                out = { _, _, _, f -> events.add(f["step"] as String) })

            SmpDfu.runManagedUpgrade(
                image = img,
                log = log,
                setState = { states.add(it["code"] as String) },
                setBusy = { busy = it },
                onCompleteVersion = { savedFw = it },
                finishDfu = { finishedDfu++ },
                relink = { relinked++ },
                connectAndRun = { onReady, runClient ->
                    onReady()
                    runClient(FakeSmpPeripheral(mtu = 23))
                },
            )
            assertFalse(busy)
            assertEquals(1, finishedDfu)
            assertEquals(1, relinked)
            assertEquals("20270101.120000-abcdef0", savedFw)
            assertEquals("dfuDone", states.last())
            assertTrue(events.containsAll(listOf("start", "boot", "send", "done")))
        }

        // 2) Mid-upload disconnect
        run {
            val events = mutableListOf<String>()
            val states = mutableListOf<String>()
            var busy = false
            var finishedDfu = 0
            var relinked = 0
            val log = DfuLog("LR-R2C-1234", "old", "new", img.bytes.size, img.fileSha256Hex, 80,
                out = { _, _, _, f -> events.add(f["step"] as String) })

            SmpDfu.runManagedUpgrade(
                image = img,
                log = log,
                setState = { states.add(it["code"] as String) },
                setBusy = { busy = it },
                onCompleteVersion = { fail("Should not persist version on failure") },
                finishDfu = { finishedDfu++ },
                relink = { relinked++ },
                connectAndRun = { onReady, runClient ->
                    onReady()
                    runClient(FakeSmpPeripheral(mtu = 23, disconnectAtUploadChunk = 2))
                },
            )
            assertFalse(busy)
            assertEquals(1, finishedDfu)
            assertEquals(1, relinked)
            assertEquals("dfuFailed", states.last())
            assertEquals("fail", events.last())
        }

        // 3) Mid-upload timeout
        run {
            var busy = false
            var finishedDfu = 0
            var relinked = 0
            var lastState: String? = null
            SmpDfu.runManagedUpgrade(
                image = img,
                log = null,
                setState = { lastState = it["code"] as String },
                setBusy = { busy = it },
                onCompleteVersion = { fail("Should not persist version on timeout") },
                finishDfu = { finishedDfu++ },
                relink = { relinked++ },
                connectAndRun = { onReady, runClient ->
                    onReady()
                    runClient(FakeSmpPeripheral(mtu = 23, timeoutAtUploadChunk = 1))
                },
            )
            assertFalse(busy)
            assertEquals(1, finishedDfu)
            assertEquals(1, relinked)
            assertEquals("dfuFailed", lastState)
        }
    }

    // -------------------------------------------------------------------------
    // 3. Cross-channel protection, GATT transport detection & ZIP package checks
    // -------------------------------------------------------------------------

    @Test
    fun gattTransportDetectionAndCrossChannelRefusal() {
        assertEquals(SmpDfu.TRANSPORT_MCUMGR, Ble.detectOtaTransport(hasSmpServiceAndChar = true, hasLegacyDfuService = false))
        assertEquals(SmpDfu.TRANSPORT_MCUMGR, Ble.detectOtaTransport(hasSmpServiceAndChar = true, hasLegacyDfuService = true))
        assertEquals(SmpDfu.TRANSPORT_LEGACY, Ble.detectOtaTransport(hasSmpServiceAndChar = false, hasLegacyDfuService = true))
        assertEquals(SmpDfu.TRANSPORT_LEGACY, Ble.detectOtaTransport(hasSmpServiceAndChar = false, hasLegacyDfuService = false))

        assertNull(Dfu.transportRefusal(SmpDfu.TRANSPORT_LEGACY, SmpDfu.TRANSPORT_LEGACY))
        assertNull(Dfu.transportRefusal(SmpDfu.TRANSPORT_MCUMGR, SmpDfu.TRANSPORT_MCUMGR))
        assertEquals("transportMismatch", Dfu.transportRefusal(SmpDfu.TRANSPORT_MCUMGR, SmpDfu.TRANSPORT_LEGACY)?.get("code"))
        assertEquals("transportMismatch", Dfu.transportRefusal(SmpDfu.TRANSPORT_LEGACY, SmpDfu.TRANSPORT_MCUMGR)?.get("code"))
        assertEquals("transportMismatch", Dfu.transportRefusal("unknown", SmpDfu.TRANSPORT_LEGACY)?.get("code"))

        val sha = "ab".repeat(32)
        val refusal = Dfu.refusal(
            want = "LR-R2C",
            model = "LR-R2C",
            address = "AA:BB:CC:DD:EE:FF",
            linked = false,
            sha256 = sha,
            expected = sha,
            version = "20270101.120000-abcdef0",
            running = "20270101.000000-1111111",
            battery = 85,
            mv = 4050,
            charge = "battery",
            allowLowBattery = false,
            packageTransport = SmpDfu.TRANSPORT_MCUMGR,
            deviceTransport = SmpDfu.TRANSPORT_LEGACY,
        )
        assertEquals("transportMismatch", refusal?.get("code"))
    }

    @Test
    fun packageExtractionSupportsRawBinValidZipAndRejectsTamperedOrCrossChannelOrTraversal() {
        val img = validVectorImage("valid_basic")

        // Raw signed .bin
        val parsedBin = SmpDfu.extractPackage(img.bytes, "LR-R2C", "20270101.120000-abcdef0", img.mcubootHashHex)
        assertEquals(img.mcubootHashHex, parsedBin.mcubootHashHex)
        assertTrue(SmpDfu.looksLikeMcubootPackage(img.bytes))

        // Valid mcuboot_zip
        val validManifest = JSONObject().apply {
            put("transport", "mcumgr_smp")
            put("format", "mcuboot_zip")
            put("model", "LR-R2C")
            put("version", "20270101.120000-abcdef0")
            put(
                "files",
                JSONArray().put(
                    JSONObject().apply {
                        put("file", "app_update.bin")
                        put("image_index", 0)
                        put("size", img.bytes.size)
                        put("sha256", img.fileSha256Hex)
                        put("mcuboot_hash", img.mcubootHashHex)
                    },
                ),
            )
        }
        val validZip = makeZip(
            mapOf(
                "manifest.json" to validManifest.toString().toByteArray(Charsets.UTF_8),
                "app_update.bin" to img.bytes,
            ),
        )
        val parsedZip = SmpDfu.extractPackage(validZip, "LR-R2C", "20270101.120000-abcdef0", img.mcubootHashHex)
        assertEquals(img.mcubootHashHex, parsedZip.mcubootHashHex)
        assertTrue(SmpDfu.looksLikeMcubootPackage(validZip))

        // Reject metadata mcuboot_hash mismatch
        val wrongMeta = assertThrowsSmp {
            SmpDfu.extractPackage(validZip, "LR-R2C", "20270101.120000-abcdef0", "ff".repeat(32))
        }
        assertEquals("sha256_mismatch", wrongMeta.code)

        // Reject Legacy DFU zip passed to SMP channel
        val legacyZip = makeZip(
            mapOf(
                "manifest.json" to """{"manifest":{"application":{"bin_file":"app.bin","dat_file":"app.dat"}}}""".toByteArray(),
                "app.bin" to byteArrayOf(1, 2, 3, 4),
                "app.dat" to byteArrayOf(5, 6),
            ),
        )
        assertFalse(SmpDfu.looksLikeMcubootPackage(legacyZip))
        val legacyOnSmp = assertThrowsSmp { SmpDfu.extractPackage(legacyZip, "LR-R2C", "v1", null) }
        assertEquals("transportMismatch", legacyOnSmp.code)

        // Reject path traversal in ZIP
        val traversalZip = makeZip(
            mapOf(
                "manifest.json" to validManifest.toString().toByteArray(Charsets.UTF_8),
                "../evil.bin" to img.bytes,
            ),
        )
        val travEx = assertThrowsSmp { SmpDfu.extractPackage(traversalZip, "LR-R2C", "20270101.120000-abcdef0", null) }
        assertEquals("zip", travEx.code)

        // Reject missing mandatory fields in manifest primary entry
        val incompleteManifest = JSONObject(validManifest.toString())
        incompleteManifest.getJSONArray("files").getJSONObject(0).remove("mcuboot_hash")
        val incompleteZip = makeZip(
            mapOf(
                "manifest.json" to incompleteManifest.toString().toByteArray(Charsets.UTF_8),
                "app_update.bin" to img.bytes,
            ),
        )
        val incEx = assertThrowsSmp { SmpDfu.extractPackage(incompleteZip, "LR-R2C", "20270101.120000-abcdef0", null) }
        assertEquals("zip", incEx.code)
    }

    // -------------------------------------------------------------------------
    // 4. P1-1: OS Reset commit-state & 15s remote disconnect wait (all 4 orders)
    // -------------------------------------------------------------------------

    @Test
    fun resetFourOrderingsCommitAndDisconnectWait() {
        val img = validVectorImage("valid_basic")

        // (1) Reply first, then delayed remote disconnect after 500 ms -> SUCCESS;
        //     keeps busy=true and GATT open while waiting, marks dfuDone & bleFw only after disconnect.
        run {
            var nowMs = 1000L
            var busy = false
            var gattClosed = false
            var busyDuringWait = false
            var gattOpenDuringWait = false
            var savedFw: String? = null
            var lastState: String? = null
            var finishedDfu = 0
            var relinked = 0
            val peripheral = FakeSmpPeripheral(
                mtu = 247,
                preloadedSlot1Hash = img.mcubootHash,
                disconnectOnReset = false,
                delayedDisconnectAfterResetMs = 500L,
                advanceClock = { nowMs += it },
                onWaitForDisconnect = {
                    busyDuringWait = busy
                    gattOpenDuringWait = !gattClosed
                    assertNull("bleFw must not be written before remote disconnect", savedFw)
                },
            )
            val log = DfuLog("LR-R2C-1234", "old", "new-ver", img.bytes.size, img.fileSha256Hex, 90, out = { _, _, _, _ -> })
            SmpDfu.runManagedUpgrade(
                image = img,
                log = log,
                setState = { lastState = it["code"] as String },
                setBusy = { busy = it },
                onCompleteVersion = { savedFw = it },
                finishDfu = { finishedDfu++ },
                relink = { relinked++ },
                connectAndRun = { onReady, runClient ->
                    onReady()
                    try {
                        runClient(peripheral)
                    } finally {
                        gattClosed = true
                    }
                },
                clientFactory = { t -> SmpClient(t, clockMs = { nowMs }) },
            )
            assertTrue("Must stay busy while waiting for remote disconnect", busyDuringWait)
            assertTrue("Must keep GATT open while waiting for remote disconnect", gattOpenDuringWait)
            assertEquals(1, peripheral.waitForDisconnectCalls)
            assertEquals(1500L, nowMs)
            assertEquals("dfuDone", lastState)
            assertEquals("new-ver", savedFw)
            assertFalse(busy)
            assertTrue(gattClosed)
            assertEquals(1, finishedDfu)
            assertEquals(1, relinked)
        }

        // (2) Reply first, NO disconnect within 15 s -> FAILURE (reset_no_disconnect),
        //     must NOT mark dfuDone or persist bleFw, must still clean up after 15 s.
        run {
            var nowMs = 2000L
            var busy = false
            var savedFw: String? = null
            var lastState: String? = null
            var finishedDfu = 0
            var relinked = 0
            val peripheral = FakeSmpPeripheral(
                mtu = 247,
                preloadedSlot1Hash = img.mcubootHash,
                disconnectOnReset = false,
                delayedDisconnectAfterResetMs = null,
                advanceClock = { nowMs += it },
            )
            val log = DfuLog("LR-R2C-1234", "old", "new-ver", img.bytes.size, img.fileSha256Hex, 90, out = { _, _, _, _ -> })
            SmpDfu.runManagedUpgrade(
                image = img,
                log = log,
                setState = { lastState = it["code"] as String },
                setBusy = { busy = it },
                onCompleteVersion = { savedFw = it },
                finishDfu = { finishedDfu++ },
                relink = { relinked++ },
                connectAndRun = { onReady, runClient ->
                    onReady()
                    runClient(peripheral)
                },
                clientFactory = { t -> SmpClient(t, clockMs = { nowMs }) },
            )
            assertEquals("Must wait full 15s monotonic deadline", 2000L + SmpDfu.TIMEOUT_RESET_DISCONNECT_MS, nowMs)
            assertEquals("dfuFailed", lastState)
            assertNull("Must NOT persist bleFw when device never disconnected", savedFw)
            assertFalse(busy)
            assertEquals(1, finishedDfu)
            assertEquals(1, relinked)
        }

        // (3) Disconnect BEFORE Reset write commits -> FAILURE (must NOT swallow disconnect).
        run {
            var savedFw: String? = null
            var lastState: String? = null
            var finishedDfu = 0
            var relinked = 0
            val peripheral = FakeSmpPeripheral(
                mtu = 247,
                preloadedSlot1Hash = img.mcubootHash,
                disconnectBeforeResetWriteCommit = true,
            )
            val log = DfuLog("LR-R2C-1234", "old", "new-ver", img.bytes.size, img.fileSha256Hex, 90, out = { _, _, _, _ -> })
            SmpDfu.runManagedUpgrade(
                image = img,
                log = log,
                setState = { lastState = it["code"] as String },
                setBusy = {},
                onCompleteVersion = { savedFw = it },
                finishDfu = { finishedDfu++ },
                relink = { relinked++ },
                connectAndRun = { onReady, runClient ->
                    onReady()
                    runClient(peripheral)
                },
            )
            assertEquals(0, peripheral.resetCalls)
            assertEquals("dfuFailed", lastState)
            assertNull("Must NOT persist bleFw on pre-commit disconnect", savedFw)
            assertEquals(1, finishedDfu)
            assertEquals(1, relinked)
        }

        // (4) Reset write commits, then remote disconnects immediately without reply -> SUCCESS.
        run {
            var savedFw: String? = null
            var lastState: String? = null
            var finishedDfu = 0
            var relinked = 0
            val peripheral = FakeSmpPeripheral(
                mtu = 247,
                preloadedSlot1Hash = img.mcubootHash,
                disconnectOnReset = true,
            )
            val log = DfuLog("LR-R2C-1234", "old", "new-ver", img.bytes.size, img.fileSha256Hex, 90, out = { _, _, _, _ -> })
            SmpDfu.runManagedUpgrade(
                image = img,
                log = log,
                setState = { lastState = it["code"] as String },
                setBusy = {},
                onCompleteVersion = { savedFw = it },
                finishDfu = { finishedDfu++ },
                relink = { relinked++ },
                connectAndRun = { onReady, runClient ->
                    onReady()
                    runClient(peripheral)
                },
            )
            assertEquals(1, peripheral.resetCalls)
            assertEquals(0, peripheral.waitForDisconnectCalls)
            assertEquals("dfuDone", lastState)
            assertEquals("new-ver", savedFw)
            assertEquals(1, finishedDfu)
            assertEquals(1, relinked)
        }
    }

    // -------------------------------------------------------------------------
    // 5. P1-2: Positive Legacy DFU ZIP validation (blocks Nordic start on bad/mixed)
    // -------------------------------------------------------------------------

    @Test
    fun legacyPositiveValidationAcceptsRealLegacyAndRejectsCrossChannelMixedOrCorruptBeforeNordic() {
        val img = validVectorImage("valid_basic")

        fun tryLegacyFlow(payload: ByteArray): Pair<String?, Boolean> {
            var nordicStarted = false
            return try {
                SmpDfu.validateLegacyDfuPackage(payload)
                nordicStarted = true
                null to nordicStarted
            } catch (e: SmpException) {
                e.code to nordicStarted
            }
        }

        // Valid real legacy DFU package (transport omitted & transport="legacy_dfu")
        val realLegacyZip = makeZip(
            mapOf(
                "manifest.json" to """{"manifest":{"application":{"bin_file":"zephyr.bin","dat_file":"zephyr.dat"}}}""".toByteArray(),
                "zephyr.bin" to byteArrayOf(0x00, 0x20, 0x00, 0x20, 0x01, 0x02),
                "zephyr.dat" to byteArrayOf(0x10, 0x20, 0x30),
            ),
        )
        assertEquals(null to true, tryLegacyFlow(realLegacyZip))

        val explicitLegacyZip = makeZip(
            mapOf(
                "manifest.json" to """{"transport":"legacy_dfu","manifest":{"application":{"bin_file":"zephyr.bin","dat_file":"zephyr.dat"}}}""".toByteArray(),
                "zephyr.bin" to byteArrayOf(0x00, 0x20, 0x00, 0x20),
                "zephyr.dat" to byteArrayOf(0x10, 0x20),
            ),
        )
        assertEquals(null to true, tryLegacyFlow(explicitLegacyZip))

        // Cross-channel & mixed packages MUST return transportMismatch and NEVER start Nordic
        assertEquals("transportMismatch" to false, tryLegacyFlow(img.bytes))

        val smpZip = makeZip(
            mapOf(
                "manifest.json" to """{"transport":"mcumgr_smp","files":[{"file":"app.bin"}]}""".toByteArray(),
                "app.bin" to img.bytes,
            ),
        )
        assertEquals("transportMismatch" to false, tryLegacyFlow(smpZip))

        val mixedZip = makeZip(
            mapOf(
                "manifest.json" to """{"manifest":{"application":{"bin_file":"app.bin","dat_file":"app.dat"}},"files":[{"file":"app.bin"}]}""".toByteArray(),
                "app.bin" to byteArrayOf(1, 2, 3, 4),
                "app.dat" to byteArrayOf(5, 6),
            ),
        )
        assertEquals("transportMismatch" to false, tryLegacyFlow(mixedZip))

        val unknownTransportZip = makeZip(
            mapOf(
                "manifest.json" to """{"transport":"future_ota","manifest":{"application":{"bin_file":"app.bin","dat_file":"app.dat"}}}""".toByteArray(),
                "app.bin" to byteArrayOf(1, 2, 3, 4),
                "app.dat" to byteArrayOf(5, 6),
            ),
        )
        assertEquals("transportMismatch" to false, tryLegacyFlow(unknownTransportZip))

        val mcubootDisguisedAsLegacyZip = makeZip(
            mapOf(
                "manifest.json" to """{"manifest":{"application":{"bin_file":"zephyr.bin","dat_file":"zephyr.dat"}}}""".toByteArray(),
                "zephyr.bin" to img.bytes,
                "zephyr.dat" to byteArrayOf(1, 2, 3),
            ),
        )
        assertEquals("transportMismatch" to false, tryLegacyFlow(mcubootDisguisedAsLegacyZip))

        // Corrupted / unreadable / incomplete packages MUST return zip and NEVER start Nordic
        assertEquals("zip" to false, tryLegacyFlow(byteArrayOf()))
        assertEquals("zip" to false, tryLegacyFlow("not a zip".toByteArray()))
        assertEquals("zip" to false, tryLegacyFlow(byteArrayOf(0x50, 0x4B, 0x03, 0x04, 0xFF.toByte(), 0xFF.toByte())))

        val missingManifestZip = makeZip(mapOf("zephyr.bin" to byteArrayOf(1, 2, 3)))
        assertEquals("zip" to false, tryLegacyFlow(missingManifestZip))

        val badJsonZip = makeZip(mapOf("manifest.json" to "{not-json".toByteArray()))
        assertEquals("zip" to false, tryLegacyFlow(badJsonZip))

        val nullTransportZip = makeZip(
            mapOf(
                "manifest.json" to """{"transport":null,"manifest":{"application":{"bin_file":"zephyr.bin","dat_file":"zephyr.dat"}}}""".toByteArray(),
                "zephyr.bin" to byteArrayOf(0x00, 0x20, 0x00, 0x20),
                "zephyr.dat" to byteArrayOf(0x10, 0x20),
            ),
        )
        assertEquals("zip" to false, tryLegacyFlow(nullTransportZip))

        val missingAppZip = makeZip(mapOf("manifest.json" to """{"manifest":{}}""".toByteArray()))
        assertEquals("zip" to false, tryLegacyFlow(missingAppZip))

        val missingDatZip = makeZip(
            mapOf(
                "manifest.json" to """{"manifest":{"application":{"bin_file":"zephyr.bin","dat_file":"zephyr.dat"}}}""".toByteArray(),
                "zephyr.bin" to byteArrayOf(1, 2, 3, 4),
            ),
        )
        assertEquals("zip" to false, tryLegacyFlow(missingDatZip))

        val traversalLegacyZip = makeZip(
            mapOf(
                "manifest.json" to """{"manifest":{"application":{"bin_file":"../zephyr.bin","dat_file":"zephyr.dat"}}}""".toByteArray(),
                "zephyr.dat" to byteArrayOf(1, 2),
            ),
        )
        assertEquals("zip" to false, tryLegacyFlow(traversalLegacyZip))

        // Duplicate manifest.json entry in ZIP (patch placeholder name in raw ZIP bytes to bypass ZipOutputStream guard)
        val rawTwoManifests = makeZip(
            mapOf(
                "manifest.json" to """{"manifest":{"application":{"bin_file":"a.bin","dat_file":"a.dat"}}}""".toByteArray(),
                "manif2st.json" to """{"transport":"mcumgr_smp"}""".toByteArray(),
                "a.bin" to byteArrayOf(1, 2, 3, 4),
                "a.dat" to byteArrayOf(5, 6),
            ),
        )
        val dupManifestZip = String(rawTwoManifests, Charsets.ISO_8859_1)
            .replace("manif2st.json", "manifest.json")
            .toByteArray(Charsets.ISO_8859_1)
        assertEquals("zip" to false, tryLegacyFlow(dupManifestZip))
    }

    // -------------------------------------------------------------------------
    // 6. P1-3: Post-takeDfu() handoff, log I/O exception, and thread start failure
    // -------------------------------------------------------------------------

    @Test
    fun postTakeDfuCleanupRunsExactlyOnceOnLogIoAndThreadStartFailures() {
        val img = validVectorImage("valid_basic")

        // (1) DfuLog construction throws IOException before worker handoff
        run {
            var busy = true
            var finishedDfu = 0
            var relinked = 0
            var lastState: String? = null
            var threw = false
            try {
                SmpDfu.launchWithOwnershipHandoff(
                    setState = { lastState = it["code"] as String },
                    setBusy = { busy = it },
                    finishDfu = { finishedDfu++ },
                    relink = { relinked++ },
                ) {
                    throw java.io.IOException("disk full writing DfuLog")
                }
            } catch (_: java.io.IOException) {
                threw = true
            }
            assertTrue(threw)
            assertEquals("dfuFailed", lastState)
            assertFalse(busy)
            assertEquals(1, finishedDfu)
            assertEquals(1, relinked)
        }

        // (2) Worker thread start throws AND log.fail() also throws IOException:
        //     shared cleanupOnce guarantees busy=false, finishDfu(), relink() each execute EXACTLY once.
        run {
            var busy = true
            var finishedDfu = 0
            var relinked = 0
            var lastState: String? = null
            var logCalls = 0
            val throwingLog = DfuLog("LR-R2C-1234", "old", "new", img.bytes.size, img.fileSha256Hex, 80, out = { _, _, _, _ ->
                logCalls++
                if (logCalls > 1) throw java.io.IOException("log sink I/O error")
            })
            var threw = false
            try {
                SmpDfu.launchWithOwnershipHandoff(
                    setState = { lastState = it["code"] as String },
                    setBusy = { busy = it },
                    finishDfu = { finishedDfu++ },
                    relink = { relinked++ },
                ) { cleanupOnce ->
                    SmpDfu.startManagedWorker(
                        image = img,
                        log = throwingLog,
                        setState = { lastState = it["code"] as String },
                        setBusy = { busy = it },
                        onCompleteVersion = {},
                        finishDfu = { finishedDfu++ },
                        relink = { relinked++ },
                        connectAndRun = { _, _ -> fail("worker should not have started") },
                        cleanupOnce = cleanupOnce,
                        startThread = { throw OutOfMemoryError("unable to create native thread") },
                    )
                }
            } catch (_: OutOfMemoryError) {
                threw = true
            }
            assertTrue(threw)
            assertEquals("dfuFailed", lastState)
            assertFalse(busy)
            assertEquals(1, finishedDfu)
            assertEquals(1, relinked)
        }

        // (3) Worker runs and log.done() / log.progress() throw IOException:
        //     must NOT block dfuDone state or cleanup; cleanup still runs EXACTLY once.
        run {
            var busy = true
            var finishedDfu = 0
            var relinked = 0
            var lastState: String? = null
            var logCalls = 0
            val throwingLog = DfuLog("LR-R2C-1234", "old", "new", img.bytes.size, img.fileSha256Hex, 80, out = { _, _, _, _ ->
                logCalls++
                if (logCalls > 1) throw java.io.IOException("log I/O broken during run")
            })
            SmpDfu.launchWithOwnershipHandoff(
                setState = { lastState = it["code"] as String },
                setBusy = { busy = it },
                finishDfu = { finishedDfu++ },
                relink = { relinked++ },
            ) { cleanupOnce ->
                SmpDfu.startManagedWorker(
                    image = img,
                    log = throwingLog,
                    setState = { lastState = it["code"] as String },
                    setBusy = { busy = it },
                    onCompleteVersion = {},
                    finishDfu = { finishedDfu++ },
                    relink = { relinked++ },
                    connectAndRun = { onReady, runClient ->
                        onReady()
                        runClient(FakeSmpPeripheral(mtu = 247))
                    },
                    cleanupOnce = cleanupOnce,
                    startThread = { r -> r.run() }, // synchronous handoff in test
                )
            }
            assertEquals("dfuDone", lastState)
            assertFalse(busy)
            assertEquals(1, finishedDfu)
            assertEquals(1, relinked)
        }
    }

    // -------------------------------------------------------------------------
    // 7. Unsigned 64-bit bounds checks (prevent 64 -> 32 truncation)
    // -------------------------------------------------------------------------

    @Test
    fun rejectsOutOfRangeUint64FieldsWithoutLow32Truncation() {
        // CBOR uint64 with high bit set (>= 2^63)
        val exCbor = assertThrowsSmp { SmpCbor.decode(SmpDfu.fromHex("1b8000000000000000")) }
        assertEquals("bad_cbor", exCbor.code)

        // SMP v1 rc = 2^32 (0x1_0000_0000L): toInt() would truncate to 0! Must throw smp_error.
        val exRc = assertThrowsSmp { SmpDfu.checkSmpError(mapOf("rc" to 0x1_0000_0000L)) }
        assertEquals("smp_error", exRc.code)

        // SMP v2 err.rc = 2^32: toInt() would truncate to 0! Must throw smp_error.
        val exV2Rc = assertThrowsSmp { SmpDfu.checkSmpError(mapOf("err" to mapOf("group" to 1L, "rc" to 0x1_0000_0000L))) }
        assertEquals("smp_error", exV2Rc.code)

        // SMP v2 err.group > 0xFFFF: must throw bad_frame.
        val exGroup = assertThrowsSmp { SmpDfu.checkSmpError(mapOf("err" to mapOf("group" to 0x1_0001L, "rc" to 0L))) }
        assertEquals("bad_frame", exGroup.code)

        // Image State Read slot = 0x1_0000_0001L (low 32 bits == 1) -> must reject as bad_frame!
        val spoofedSlotTransport = object : SmpGattTransport {
            override val mtu = 247
            private val q = ArrayDeque<ByteArray>()
            override fun writeChunk(chunk: ByteArray) {
                val (hdr, _) = SmpFrame.decode(chunk)
                val body = mapOf(
                    "images" to listOf(
                        mapOf(
                            "slot" to 0x1_0000_0001L,
                            "hash" to ByteArray(32) { 0x11 },
                            "active" to true,
                            "confirmed" to true,
                        ),
                    ),
                )
                q.addLast(SmpFrame.encode(SmpDfu.SMP_VER_V2, hdr.op + 1, hdr.group, hdr.seq, hdr.commandId, body))
            }
            override fun readNotifyChunk(timeoutMs: Long): ByteArray? = q.pollFirst()
            override fun waitForDisconnect(timeoutMs: Long): Boolean = true
        }
        val exSlot = assertThrowsSmp { SmpClient(spoofedSlotTransport).readImageState() }
        assertEquals("bad_frame", exSlot.code)

        // Image Upload off = 0x1_0000_0040L (low 32 bits == 64) -> must reject as invalid_offset!
        val img = validVectorImage("valid_basic")
        val spoofedOffTransport = object : SmpGattTransport {
            override val mtu = 247
            private val q = ArrayDeque<ByteArray>()
            override fun writeChunk(chunk: ByteArray) {
                val (hdr, _) = SmpFrame.decode(chunk)
                val body: Map<String, Any?> = if (hdr.commandId == SmpDfu.CMD_IMAGE_STATE) {
                    mapOf(
                        "images" to listOf(
                            mapOf("slot" to 0, "hash" to ByteArray(32) { 0x10 }, "active" to true, "confirmed" to true, "bootable" to true),
                        ),
                    )
                } else {
                    mapOf("off" to 0x1_0000_0040L, "rc" to 0L)
                }
                q.addLast(SmpFrame.encode(SmpDfu.SMP_VER_V2, hdr.op + 1, hdr.group, hdr.seq, hdr.commandId, body))
            }
            override fun readNotifyChunk(timeoutMs: Long): ByteArray? = q.pollFirst()
            override fun waitForDisconnect(timeoutMs: Long): Boolean = true
        }
        val exOff = assertThrowsSmp { SmpClient(spoofedOffTransport).upgrade(img) }
        assertEquals("invalid_offset", exOff.code)
    }

    private fun assertThrowsSmp(block: () -> Unit): SmpException {
        try {
            block()
        } catch (e: SmpException) {
            return e
        }
        fail("Expected SmpException to be thrown")
        throw AssertionError("unreachable")
    }
}
