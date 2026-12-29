package com.suyiiyii.live_record

import java.net.URI

/** Publish a validated endpoint and its bearer as one snapshot, including on logout. */
class UploadTarget private constructor(val server: String, val token: String) {
    companion object {
        fun from(server: String?, token: String?): UploadTarget? {
            if (server.isNullOrBlank() || token.isNullOrBlank()) return null
            val uri = runCatching { URI(server) }.getOrNull() ?: return null
            if (uri.scheme?.lowercase() !in listOf("http", "https") || uri.host.isNullOrBlank() ||
                uri.port == 0 || uri.port > 65535 || uri.userInfo != null || uri.query != null || uri.fragment != null) return null
            return UploadTarget(server, token)
        }
    }
}

/** Count consecutive quiet PCM16 mono samples, independent of UI polling and piece boundaries. */
class MicInput(private val sampleRate: Int) {
    @Volatile private var quiet = 0
    val quietMs get() = quiet * 1000 / sampleRate

    fun observe(pcm: ByteArray, bytes: Int) {
        val n = bytes / 2
        if (n == 0) return
        var energy = 0L
        for (i in 0 until n) {
            val v = (pcm[2 * i].toInt() and 255) or (pcm[2 * i + 1].toInt() shl 8)
            energy += v.toLong() * v
        }
        // -85 dBFS mean square, scaled to signed 16-bit samples.
        quiet = if (energy < n * 3.39547) minOf(quiet + n, 5 * sampleRate) else 0
    }
}
