package com.suyiiyii.live_record

import com.google.crypto.tink.subtle.Ed25519Sign
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class RecorderAuthTest {
    private val v = JSONObject(javaClass.getResourceAsStream("/ownership.json")!!.bufferedReader().use { it.readText() })
    private fun JSONObject.bytes(k: String) = getString(k).chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    @Test fun simulatedPeripheral() {
        val rounds = v.getJSONArray("rounds")
        val phone = Ed25519Sign.KeyPair.newKeyPairFromSeed(v.bytes("phone"))
        for (i in 0 until rounds.length()) {
            val r = rounds.getJSONObject(i)
            for (fault in listOf("none", "version", "length", "offset", "error", "signature", "issuer", "device",
                "epoch", "pieceTimeout", "powerLoss", "lostReceipt", "badReceipt", "badGrant", "hash", "expired")) {
                val incoming = ArrayDeque<ByteArray>()
                val expected = ArrayDeque<ByteArray>()
                var left = 300000L
                var clears = 0
                for ((j, name) in listOf("hello", "challenge", "grant", "ready", "prove", "result").withIndex()) {
                    val data = r.bytes(name)
                    if (j == 1 && fault == "signature" || j == 5 && fault == "badReceipt") data[data.lastIndex]++
                    if (j == 3 && fault == "hash") data[0]++
                    if (j == 5 && fault == "lostReceipt") continue
                    (if (j % 2 == 0) expected else incoming).addAll(RecorderAuth.frames(j + 1, data))
                }
                when (fault) {
                    "version" -> incoming[0][0]++
                    "length" -> incoming[0] += 0.toByte()
                    "offset" -> incoming[1][2] = 0
                    "error" -> incoming[0] = byteArrayOf(1, 7, 0, 0, 2, 0, 8, 1)
                }
                val action = r.getString("action")
                val result = runCatching {
                    RecorderAuth.exchange(action, r.bytes("hello").copyOfRange(1, 17),
                        if (fault == "device") v.bytes("board") else RecorderAuth.hash(v.bytes("board")),
                        r.getLong("epoch") + (if (fault == "epoch") 1 else 0),
                        v.bytes(if (fault == "issuer") "board" else "issuer"), { left },
                        { type, frame, _ ->
                            if (type == 0) {
                                assertTrue(expected.isEmpty())
                                assertArrayEquals(byteArrayOf(5, 1), frame)
                                clears++
                            } else {
                                assertTrue(frame.size <= 20)
                                assertArrayEquals(expected.removeFirst(), frame)
                            }
                            if (fault == "pieceTimeout") left -= 5000
                            if (type == 5 && fault == "powerLoss") error("disconnect")
                        }, { incoming.removeFirst() }, { _, _ ->
                            if (fault == "expired") left = 0
                            r.bytes("grant").also { if (fault == "badGrant") it[150]++ } to v.bytes("board")
                        }, phone)
                }
                if (fault == "none") {
                    assertArrayEquals(r.bytes("result"), result.getOrThrow())
                    assertEquals(if (action == "board_clear") 1 else 0, clears)
                    assertTrue(expected.isEmpty() && incoming.isEmpty())
                } else assertTrue(fault, result.isFailure && result.exceptionOrNull() !is AssertionError)
                assertTrue(clears <= 1)
            }
        }
    }
}
