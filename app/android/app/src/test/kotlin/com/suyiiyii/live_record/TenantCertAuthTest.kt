package com.suyiiyii.live_record

import com.google.crypto.tink.subtle.Ed25519Sign
import com.google.crypto.tink.subtle.Ed25519Verify
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.File

class TenantCertAuthTest {
    private val vectors = JSONObject(generateSequence(File("").absoluteFile) { it.parentFile }
        .map { File(it, "docs/test-vectors/tenant_cert_auth_v2.json") }.first { it.isFile }.readText())
    private val phones = vectors.getJSONObject("phones")
    private val tenants = vectors.getJSONObject("tenants")
    private val issued = vectors.getLong("issued_at")
    private fun JSONObject.rows(k: String) = getJSONArray(k).let { list ->
        (0 until list.length()).map { list.getJSONObject(it) }
    }
    private fun String.hex() = chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    private fun JSONObject.bytes(k: String) = getString(k).hex()
    private fun phone(id: String) = phones.getJSONObject(id)
    private fun key(id: String) = Ed25519Sign.KeyPair.newKeyPairFromSeed(
        sha256(("LR2/test/phone/" + phone(id).getString("device")).toByteArray()))
    private fun credential(id: String, raw: ByteArray = phone(id).bytes("cert"), at: Long = issued) =
        TenantCertAuth.verify(tenants.getJSONObject(phone(id).getString("tenant")).getString("tenant_id"), key(id), raw, at)

    @Test fun fourValidFourInvalidAndExpiry() {
        assertEquals(4, phones.length())
        for (id in phones.keys()) {
            val cert = phone(id).bytes("cert")
            val tenant = tenants.getJSONObject(phone(id).getString("tenant"))
            assertArrayEquals(tenant.bytes("tenant_id_hash"), cert.copyOfRange(1, 33))
            assertArrayEquals(tenant.bytes("tenant_root_pub"), cert.copyOfRange(33, 65))
            assertArrayEquals(phone(id).bytes("phone_pub"), key(id).publicKey)
            credential(id)
            credential(id, at = vectors.getLong("expires_at") - 1)
            assertThrows(Exception::class.java) { credential(id, at = issued - 1) }
            assertThrows(Exception::class.java) { credential(id, at = vectors.getLong("expires_at")) }
        }
        val invalid = vectors.getJSONObject("invalid_certificates")
        assertEquals(4, invalid.length())
        for (k in invalid.keys()) assertThrows(Exception::class.java) { credential("A1", invalid.bytes(k)) }
        assertThrows(Exception::class.java) { credential("A2", phone("A1").bytes("cert")) }
        assertThrows(Exception::class.java) { credential("A1", phone("A1").bytes("cert").copyOf(176)) }
    }

    @Test fun allSevenGroupsTenTraces52Messages278Frames() {
        val cases = vectors.getJSONObject("cases")
        assertEquals(7, cases.length())
        var traces = 0
        var messages = 0
        var pieces = 0
        for (group in cases.keys()) for (trace in cases.rows(group)) {
            val id = trace.getString("phone")
            val expected = trace.getJSONObject("expected")
            val bodies = mutableMapOf<Int, ByteArray>()
            val incoming = ArrayDeque<ByteArray>()
            val outgoing = ArrayDeque<ByteArray>()
            for (message in trace.rows("messages")) {
                val type = message.getInt("type")
                val body = message.bytes("body")
                bodies[type] = body
                val frames = TenantCertAuth.frames(type, body)
                val wire = message.getJSONArray("frames")
                assertEquals(wire.length(), frames.size)
                for ((i, frame) in frames.withIndex()) {
                    assertArrayEquals(wire.getString(i).hex(), frame)
                    assertTrue(frame.size <= 20)
                    assertEquals(i == frames.lastIndex, TenantCertAuth.lastPiece(frame))
                    if (type in listOf(1, 3, 5)) outgoing.add(frame) else incoming.add(frame)
                    pieces++
                }
                messages++
            }
            traces++
            val challenge = bodies.getValue(2)
            assertEquals(trace.getInt("state"), challenge[1].toInt())
            val proof = bodies.getValue(3)
            val cert = proof.copyOf(177)
            assertArrayEquals(phone(id).bytes("cert"), cert)
            val verify = Ed25519Verify(phone(id).bytes("phone_pub"))
            val validProof = runCatching {
                verify.verify(proof.copyOfRange(177, 241), "LR2/PROOF".toByteArray() + challenge + sha256(cert))
            }.isSuccess
            val ready = bodies[4]
            val secure = bodies[5]
            val validSecure = ready != null && secure != null && runCatching {
                verify.verify(secure, "LR2/SEC".toByteArray() + challenge + ready + sha256(cert))
            }.isSuccess
            val owner = phone(id).getString("tenant")
            val same = !trace.isNull("anchor") && credential(id).anchor == credential(
                phones.keys().asSequence().first { phone(it).getString("tenant") == trace.getString("anchor") }
            ).anchor
            val status = when {
                !validProof -> 5
                challenge[1].toInt() == 1 && !same -> 8
                !validSecure -> 5
                else -> 0
            }
            assertEquals(expected.getInt("status"), status)
            if (status != 0) assertArrayEquals(byteArrayOf(status.toByte(), expected.getInt("failed_type").toByte()), bodies[7])
            if (ready != null) assertEquals(expected.getInt("erase_required"), ready[0].toInt())

            assertEquals(if (status == 0) 1 else trace.getInt("state"), expected.getInt("state"))
            assertEquals(if (status == 0) owner else trace.get("anchor"), expected.get("anchor"))

            // Give the phone the original inputs. Only the simulated board sees the
            // substituted certificate, replayed proof or modified READY on the wire.
            fun original(type: Int, field: String) {
                if (!trace.has(field)) return
                val replacement = TenantCertAuth.frames(type, trace.bytes(field)).iterator()
                for (index in incoming.indices) {
                    if (incoming[index][1].toInt() == type) incoming[index] = replacement.next()
                }
            }
            original(2, "signed_challenge")
            original(4, "signed_ready")
            val signed = if (trace.has("signed_cert")) trace.bytes("signed_cert") else cert
            var paired = false
            val result = runCatching {
                credential(id, signed).exchange({ 0L }, { type, frame, _ ->
                    if (type == 5) paired = true
                    val wire = outgoing.removeFirst()
                    if (type == 3 && trace.has("signed_cert")) {
                        val offset = frame[2].toInt() and 255
                        if (offset < 177) cert.copyInto(frame, 6, offset, minOf(177, offset + 14))
                    }
                    assertArrayEquals(wire, frame)
                }, { incoming.removeFirst() }, { true })
            }
            assertFalse(result.exceptionOrNull() is AssertionError)
            assertEquals(expected.getBoolean("pairing_allowed"), paired)
            assertEquals(expected.getBoolean("business_allowed"), result.isSuccess)
            if (result.isSuccess) assertEquals(expected.getInt("outcome"), result.getOrThrow())
            assertEquals(expected.getBoolean("wipe_completed"), result.getOrNull() == 3)
            assertTrue(outgoing.isEmpty() && incoming.isEmpty())
        }
        assertEquals(listOf(10, 52, 278), listOf(traces, messages, pieces))
    }

    @Test fun secureSignatureCannotMoveToAnotherCertificateForTheSamePhone() {
        val challenge = byteArrayOf(1, 2) + ByteArray(32)
        val ready = ByteArray(33)
        val incoming = (TenantCertAuth.frames(2, challenge) + TenantCertAuth.frames(4, ready) +
            TenantCertAuth.frames(6, byteArrayOf(0, 2))).iterator()
        var signature = byteArrayOf()
        credential("A1").exchange({ 0 }, { type, frame, _ ->
            if (type == 5) signature += frame.copyOfRange(6, frame.size)
        }, { incoming.next() }, { false })
        val verify = Ed25519Verify(key("A1").publicKey)
        fun verifyFor(id: String) = verify.verify(signature,
            "LR2/SEC".toByteArray() + challenge + ready + sha256(phone(id).bytes("cert")))
        verifyFor("A1")
        assertThrows(Exception::class.java) { verifyFor("A1_prime") }
    }

    @Test fun onlyConfirmedEraseExtendsResultWaitPastTheHandshake() {
        val auth = credential("A1")
        fun transfer(erase: Boolean, resultDelay: Long, pairingDelay: Long = 10_000): Int {
            val ready = ByteArray(33)
            if (erase) ready[0] = 1
            val result = byteArrayOf(0, if (erase) 3 else 2)
            val incoming = (TenantCertAuth.frames(2, byteArrayOf(1, 2) + ByteArray(32)) +
                TenantCertAuth.frames(4, ready) + TenantCertAuth.frames(6, result)).iterator()
            var time = 0L
            return auth.exchange({ time }, { type, frame, limit ->
                if (type == 5 && frame[2].toInt() == 0) {
                    assertEquals(60_000L - time, limit)
                    time += pairingDelay
                } else assertEquals(5000L, limit)
            }, { limit ->
                val frame = incoming.next()
                if (frame[1].toInt() == 6) {
                    assertEquals(if (erase) 120_000L else 5000L, limit)
                    time += resultDelay
                } else assertEquals(5000L, limit)
                frame
            }, { limit ->
                assertTrue(erase)
                assertEquals(45_000L, limit)
                time += 44_000
                true
            })
        }
        assertEquals(3, transfer(true, 119_999))
        assertThrows(IllegalStateException::class.java) { transfer(true, 120_000) }
        assertThrows(IllegalStateException::class.java) { transfer(true, 120_001) }
        assertEquals(2, transfer(false, 4999))
        assertThrows(IllegalStateException::class.java) { transfer(false, 5000) }
        assertThrows(IllegalStateException::class.java) { transfer(true, 0, pairingDelay = 16_000) }
    }

    @Test fun onlyAnotherAccountsRecorderAsksForItsButton() {
        assertTrue(TenantCertAuth.otherOwner(byteArrayOf(2, 7, 0, 0, 2, 0, 8, 3)))
        for (status in listOf<Byte>(1, 2, 5, 7, 9, 10)) assertFalse(TenantCertAuth.otherOwner(byteArrayOf(2, 7, 0, 0, 2, 0, status, 3)))
        assertEquals("otherOwner", Ownership.deniedCode(TenantCertAuth.OtherOwner()))
        assertEquals("accountUnverified", Ownership.deniedCode(TenantCertStore.Unavailable()))
        assertEquals("permission_denied", Ownership.deniedCode(IllegalStateException()))  // an erase turned down, too
    }

    @Test fun malformedFramesCancellationAndDeadlinesFailClosed() {
        val auth = credential("A1")
        for (fault in listOf("order", "short", "long", "duplicate", "type", "total", "version", "capability",
            "state", "flags", "erase", "cancel", "status", "outcome", "readTimeout", "writeTimeout", "roundTimeout")) {
            val challenge = byteArrayOf(1, 2) + ByteArray(32)
            val ready = ByteArray(33)
            val result = byteArrayOf(0, 2)
            when (fault) {
                "capability" -> challenge[0] = 3
                "state" -> challenge[1] = 3
                "flags" -> ready[0] = 2
                "erase" -> { challenge[1] = 1; ready[0] = 1 }
                "cancel" -> ready[0] = 1
                "status" -> result[0] = 5
                "outcome" -> result[1] = 3
            }
            val queue = ArrayDeque(TenantCertAuth.frames(2, challenge) + TenantCertAuth.frames(4, ready) +
                TenantCertAuth.frames(6, result))
            when (fault) {
                "order" -> queue.removeFirst()
                "short" -> queue[0] = queue[0].copyOf(19)
                "long" -> queue[0] += 0.toByte()
                "duplicate" -> queue[1] = queue[0]
                "type" -> queue[1][1] = 4
                "total" -> queue[1][4]++
                "version" -> queue[0][0]--
            }
            var time = 0L
            var paired = false
            assertThrows(fault, Exception::class.java) {
                auth.exchange({ time }, { type, _, _ ->
                    if (type == 5) paired = true
                    if (fault == "writeTimeout") time += 5000
                    if (fault == "roundTimeout") time += 3500
                }, { if (fault == "readTimeout") time += 5000; queue.removeFirst() }, { false })
            }
            assertEquals(fault in listOf("status", "outcome"), paired)
        }
    }
}
