package com.suyiiyii.live_record

import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import org.junit.Assert.assertEquals
import org.junit.Test

class QrScannerTest {
    private val signIn = "https://example.org/rec/?token=a%2Bb"

    // Build a screenshot with the same ARGB pixel layout as ImageDecoder + Bitmap.getPixels.
    private fun photo(vararg texts: String, inverted: Boolean = false): List<String> {
        val width = 800
        val height = 480
        val bg = if (inverted) 0xff000000.toInt() else -1
        val pixels = IntArray(width * height) { bg }
        texts.forEachIndexed { i, text ->
            val qr = QRCodeWriter().encode(text, BarcodeFormat.QR_CODE, 300, 300)
            for (y in 0 until 300) for (x in 0 until 300) {
                if (qr[x, y]) pixels[(80 + y) * width + 45 + i * 400 + x] = bg xor 0xffffff
            }
        }
        return decodeQrPixels(width, height, pixels)
    }

    @Test fun signInPhoto() = assertEquals(listOf(signIn), photo(signIn))
    @Test fun darkModePhoto() = assertEquals(listOf(signIn), photo(signIn, inverted = true))
    @Test fun noQrPhoto() = assertEquals(emptyList<String>(), photo())
    @Test fun unrelatedQrDoesNotHideSignIn() = assertEquals(setOf("hello", signIn), photo("hello", signIn).toSet())

    @Test fun sidewaysCameraFrameWithRowPadding() {
        val qr = QRCodeWriter().encode(signIn, BarcodeFormat.QR_CODE, 320, 320)
        val stride = 672
        val bytes = ByteArray(stride * 480) { -1 }
        for (y in 0 until 320) for (x in 0 until 320) {
            if (qr[x, y]) bytes[(80 + x) * stride + 479 - y] = 0
        }
        assertEquals(listOf(signIn), decodeQrFrame(bytes, stride, 640, 480))
    }
}
