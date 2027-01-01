package com.suyiiyii.live_record

import com.google.crypto.tink.subtle.Ed25519Sign
import com.google.crypto.tink.subtle.Ed25519Verify
import java.math.BigInteger
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest

internal fun sha256(bytes: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(bytes)

/** Verify an unpadded base64url Ed25519 signature over [message] using [pubB64] (RFC 8032). */
internal fun verifyServerEd25519(pubB64: String?, sigB64: String?, message: String?): Boolean {
    if (pubB64.isNullOrBlank() || sigB64.isNullOrBlank() || message == null) return false
    return try {
        val dec = java.util.Base64.getUrlDecoder()
        val enc = java.util.Base64.getUrlEncoder().withoutPadding()
        val pub = dec.decode(pubB64)
        val sig = dec.decode(sigB64)
        if (pub.size != 32 || sig.size != 64) return false
        if (enc.encodeToString(pub) != pubB64 || enc.encodeToString(sig) != sigB64) return false
        TenantCertAuth.validatePublicKey(pub)
        Ed25519Verify(pub).verify(sig, message.toByteArray(Charsets.UTF_8))
        true
    } catch (_: Exception) {
        false
    }
}

/** A verified phone credential. Per-link challenges and proofs never leave exchange(). */
internal class TenantCertAuth private constructor(
    private val signer: Ed25519Sign, private val cert: ByteArray, val anchor: String,
) {
    class OtherOwner : Exception()

    companion object {
        const val LIFETIME = 100L * 365 * 86400
        private val sizes = intArrayOf(0, 1, 34, 241, 33, 64, 2, 2)

        // Same public point checks as the issuer (RFC 8032 §5.1.3). Tink verifies the
        // signature. Only public data enters BigInteger, never the phone seed.
        private val p = BigInteger.ONE.shiftLeft(255) - 19.toBigInteger()
        private val d = (-121665).toBigInteger() * 121666.toBigInteger().modInverse(p)
        internal fun validatePublicKey(root: ByteArray) = checkRoot(root)

        private fun checkRoot(root: ByteArray) {
            val y = BigInteger(1, root.reversedArray()).clearBit(255)
            require(y > BigInteger.ONE && y < p - BigInteger.ONE)
            val yy = y * y % p
            val xx = (yy - BigInteger.ONE) * (BigInteger.ONE + d * yy).modInverse(p) % p
            require(xx.modPow(p.shiftRight(1), p) == BigInteger.ONE && (xx + yy).mod(p).signum() != 0)
        }

        fun verify(tenant: String, phone: Ed25519Sign.KeyPair, raw: ByteArray, now: Long): TenantCertAuth {
            require(raw.size == 177 && raw[0].toInt() == 1)
            val cert = raw.copyOf()
            require(cert.copyOfRange(1, 33).contentEquals(sha256(tenant.toByteArray())))
            require(cert.copyOfRange(65, 97).contentEquals(phone.publicKey))
            val times = ByteBuffer.wrap(cert).order(ByteOrder.LITTLE_ENDIAN)
            val issued = times.getLong(97)
            val expiry = times.getLong(105)
            require(issued in 0..now && now < expiry && expiry - issued == LIFETIME)
            val root = cert.copyOfRange(33, 65)
            checkRoot(root)
            Ed25519Verify(root).verify(cert.copyOfRange(113, 177), "LR2/CERT".toByteArray() + cert.copyOf(113))
            return TenantCertAuth(Ed25519Sign(phone.privateKey), cert, sha256(cert.copyOfRange(1, 65)).encoded())
        }

        /** The recorder's 07 ERROR with status 8: another account holds it. */
        fun otherOwner(frame: ByteArray) = frame.contentEquals(frames(7, byteArrayOf(8, 3)).single())

        fun lastPiece(frame: ByteArray): Boolean {
            val header = ByteBuffer.wrap(frame).order(ByteOrder.LITTLE_ENDIAN)
            return header.getShort(2) + frame.size - 6 == header.getShort(4).toInt()
        }

        private fun header(type: Int, offset: Int) = ByteBuffer.allocate(6).order(ByteOrder.LITTLE_ENDIAN)
            .put(2).put(type.toByte()).putShort(offset.toShort()).putShort(sizes[type].toShort()).array()

        fun frames(type: Int, body: ByteArray): List<ByteArray> {
            require(type in 1..7 && body.size == sizes[type])
            return (body.indices step 14).map { header(type, it) + body.copyOfRange(it, minOf(body.size, it + 14)) }
        }
    }

    fun exchange(now: () -> Long, send: (Int, ByteArray, Long) -> Unit, receive: (Long) -> ByteArray,
                 confirmErase: (Long) -> Boolean): Int {
        val end = now() + 60_000
        fun piece(type: Int, first: Boolean, wipes: Boolean = false, operation: (Long) -> Unit) {
            val start = now()
            val limit = when {
                // Android can prompt for pairing on the first encrypted write.
                type == 5 && first -> end - start
                // A committed wipe outlives the handshake. Only its first RESULT can take longer.
                type == 6 -> if (wipes && first) 120_000L else 5000L
                else -> minOf(5000L, end - start)
            }
            check(limit > 0)
            operation(limit)
            check(now() - start < limit)
        }
        fun write(type: Int, body: ByteArray) {
            for ((i, frame) in frames(type, body).withIndex()) piece(type, i == 0) { send(type, frame, it) }
        }
        fun read(type: Int, wipes: Boolean = false): ByteArray {
            val body = ByteArray(sizes[type])
            for (off in body.indices step 14) piece(type, off == 0, wipes) { limit ->
                val frame = receive(limit)
                // ERROR, disconnect, wrong version/type, duplicate and short frames all terminate this link.
                check(frame.size == 6 + minOf(14, body.size - off) && frame.copyOf(6).contentEquals(header(type, off)))
                frame.copyInto(body, off, 6)
            }
            return body
        }

        write(1, byteArrayOf(0))
        val challenge = read(2)
        val state = challenge[1].toInt()
        check(challenge[0].toInt() == 1 && state in 0..2)
        val digest = sha256(cert)
        write(3, cert + signer.sign("LR2/PROOF".toByteArray() + challenge + digest))
        val ready = read(4)
        val expected = when (ready[0].toInt()) {
            0 -> intArrayOf(1, 0, 2)[state]
            1 -> {
                val promptMs = end - now() - 15_000 // Leave time for system pairing.
                check(state == 2 && promptMs > 0 && confirmErase(promptMs))
                3
            }
            else -> error("invalid READY")
        }
        write(5, signer.sign("LR2/SEC".toByteArray() + challenge + ready + digest))
        val result = read(6, wipes = expected == 3)
        check(result[0].toInt() == 0 && result[1].toInt() == expected)
        return expected
    }
}
