package com.suyiiyii.live_record

import com.google.crypto.tink.subtle.Ed25519Sign
import com.google.crypto.tink.subtle.Ed25519Verify
import java.security.MessageDigest

/** One synchronous exchange on the link's serial worker. No session material crosses the UI bridge. */
internal object RecorderAuth {
    val actions = listOf("", "connect", "repair", "renew", "claim", "board_clear", "release")
    private val sizes = intArrayOf(0, 49, 133, 151, 64, 64, 117, 2)
    fun hash(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes)
    private fun le(n: Long, count: Int) = ByteArray(count) { (n shr (it * 8)).toByte() }
    private fun header(t: Int, offset: Int) = byteArrayOf(1, t.toByte()) + le(offset.toLong(), 2) + le(sizes[t].toLong(), 2)
    fun frames(type: Int, value: ByteArray): List<ByteArray> {
        require(type in 1..7 && value.size == sizes[type])
        return (value.indices step 14).map { header(type, it) + value.copyOfRange(it, minOf(value.size, it + 14)) }
    }

    fun exchange(action: String, request: ByteArray, device: ByteArray, epoch: Long, issuer: ByteArray,
                 leftMs: () -> Long, send: (Int, ByteArray, Long) -> Unit, receive: (Long) -> ByteArray,
                 grant: (ByteArray, ByteArray) -> Pair<ByteArray, ByteArray>,
                 phone: Ed25519Sign.KeyPair = Ed25519Sign.KeyPair.newKeyPair()): ByteArray {
        val code = actions.indexOf(action)
        require(code > 0 && request.size == 16 && device.size == 32 && epoch in 0..0xffffffffL)
        val start = leftMs()
        fun budget() = minOf(leftMs(), leftMs() - start + 60000, 5000L).also { check(it > 0) }
        fun write(t: Int, body: ByteArray) {
            for (frame in frames(t, body)) {
                val before = leftMs()
                val limit = budget()
                send(t, frame, limit)
                check(before - leftMs() < limit)
            }
        }
        fun read(t: Int): ByteArray {
            val body = ByteArray(sizes[t])
            for (off in body.indices step 14) {
                val before = leftMs()
                val limit = budget()
                val f = receive(limit)
                check(before - leftMs() < limit)
                check(f.size == 6 + minOf(14, body.size - off) && f.copyOf(6).contentEquals(header(t, off)))
                f.copyInto(body, off, 6)
            }
            return body
        }
        val prefix = byteArrayOf(code.toByte()) + request
        val hello = prefix + phone.publicKey
        write(1, hello)
        val challenge = read(2)
        val target = device + le(epoch, 4)
        check(challenge[0].toInt() == (if (code == 4) 1 else 3) && challenge.copyOfRange(1, 37).contentEquals(target))
        val (ticket, board) = grant(hello, challenge)
        budget()
        check(hash(board).contentEquals(device) && ticket.size == 151)
        val verifier = Ed25519Verify(board)
        verifier.verify(challenge.copyOfRange(69, 133), "LR1/C".toByteArray() + hello + challenge.copyOf(69))
        check(ticket.copyOf(85).contentEquals(prefix + target + hash(hello + challenge)))
        check(((ticket[85].toInt() and 255) + 256 * (ticket[86].toInt() and 255)) in 1..299)
        Ed25519Verify(issuer).verify(ticket.copyOfRange(87, 151), "LR1/G".toByteArray() + ticket.copyOf(87))
        write(3, ticket)
        val ready = read(4)
        val digest = hash(ticket)
        check(ready.copyOf(32).contentEquals(digest))
        write(5, Ed25519Sign(phone.privateKey).sign("LR1/P".toByteArray() + ready))
        if (code == 5) send(0, byteArrayOf(5, 1), budget())
        val result = read(6)
        val after = if (code == 4 || code == 6) epoch + 1 else epoch
        check(after <= 0xffffffffL && result.copyOf(53).contentEquals(byteArrayOf(0) + request + le(after, 4) + digest))
        verifier.verify(result.copyOfRange(53, 117), "LR1/R".toByteArray() + result.copyOf(53))
        budget()
        return result
    }
}
