package com.suyiiyii.live_record

import android.content.Context
import android.graphics.ImageDecoder
import android.os.SystemClock
import android.util.Size
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.LuminanceSource
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.RGBLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.multi.qrcode.QRCodeMultiReader
import com.google.zxing.qrcode.QRCodeReader
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.io.File
import java.util.concurrent.Executors
import kotlin.concurrent.thread

private const val QR = "live_record/qr"

internal fun registerQrScanner(activity: MainActivity, engine: FlutterEngine, requestCamera: (MethodChannel.Result) -> Unit) {
    val messenger = engine.dartExecutor.binaryMessenger
    MethodChannel(messenger, QR).setMethodCallHandler { call, result ->
        when (call.method) {
            "cameraGranted" -> result.success(
                activity.checkSelfPermission(android.Manifest.permission.CAMERA) == android.content.pm.PackageManager.PERMISSION_GRANTED
            )
            "cameraAccess" -> requestCamera(result)
            "decodePhoto" -> thread {
                val texts = try {
                    decodePhoto(File(call.arguments as String))
                } catch (_: Exception) {
                    emptyList()
                }
                activity.runOnUiThread { result.success(texts) }
            }
            else -> result.notImplemented()
        }
    }
    engine.platformViewsController.registry.registerViewFactory(QR, object : PlatformViewFactory(null) {
        override fun create(context: Context, viewId: Int, args: Any?) =
            QrCamera(context, activity, MethodChannel(messenger, "$QR/$viewId"))
    })
}

private fun decodePhoto(file: File): List<String> {
    // Respect EXIF orientation and bound the pixel buffers for full-resolution camera photos.
    val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(file)) { decoder, info, _ ->
        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
        val longest = maxOf(info.size.width, info.size.height)
        if (longest > 2560) decoder.setTargetSize(info.size.width * 2560 / longest, info.size.height * 2560 / longest)
    }
    val width = bitmap.width
    val height = bitmap.height
    val pixels = IntArray(width * height)
    bitmap.getPixels(pixels, 0, width, 0, 0, width, height)
    bitmap.recycle()
    return decodeQrPixels(width, height, pixels)
}

internal fun decodeQrPixels(width: Int, height: Int, pixels: IntArray): List<String> {
    val source = RGBLuminanceSource(width, height, pixels)
    val hints = mapOf(DecodeHintType.TRY_HARDER to true)
    return listOf(source, source.invert()).flatMap { luminance ->
        val image = BinaryBitmap(HybridBinarizer(luminance))
        val texts = try {
            QRCodeMultiReader().decodeMultiple(image, hints).map { it.text }
        } catch (_: ReaderException) {
            emptyList()
        }
        texts.ifEmpty { readSingle(image, hints) }
    }.distinct()
}

private fun readSingle(image: BinaryBitmap, hints: Map<DecodeHintType, Boolean> = emptyMap()): List<String> =
    try {
        listOf(QRCodeReader().decode(image, hints).text)
    } catch (_: ReaderException) {
        emptyList()
    }

// CameraX supplies YUV_420_888. ZXing only needs the luma plane, including its row padding.
private fun decodeFrame(frame: ImageProxy): List<String> {
    val y = frame.planes[0]
    val buffer = y.buffer.duplicate()
    val bytes = ByteArray(y.rowStride * frame.height)
    buffer.get(bytes, 0, minOf(bytes.size, buffer.remaining()))
    return decodeQrFrame(bytes, y.rowStride, frame.width, frame.height)
}

internal fun decodeQrFrame(bytes: ByteArray, stride: Int, width: Int, height: Int): List<String> {
    val source = PlanarYUVLuminanceSource(bytes, stride, height, 0, 0, width, height, false)
    fun scan(luma: LuminanceSource) = readSingle(BinaryBitmap(HybridBinarizer(luma)))
    return scan(source).ifEmpty { scan(source.invert()) }
}

private class QrCamera(context: Context, activity: MainActivity, private val channel: MethodChannel) : PlatformView {
    private val view = PreviewView(context).apply { implementationMode = PreviewView.ImplementationMode.COMPATIBLE }
    private val preview = Preview.Builder().build()
    private val analysis = ImageAnalysis.Builder()
        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
        .setResolutionSelector(ResolutionSelector.Builder().setResolutionStrategy(
            ResolutionStrategy(Size(1280, 720), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER)
        ).build())
        .build()
    private val executor = Executors.newSingleThreadExecutor()
    private var provider: ProcessCameraProvider? = null
    private var disposed = false
    private var nextFrame = 0L

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method != "start") return@setMethodCallHandler result.notImplemented()
            val future = ProcessCameraProvider.getInstance(activity)
            future.addListener({
                if (disposed) return@addListener result.success(false)
                try {
                    val cameras = future.get()
                    provider = cameras
                    preview.setSurfaceProvider(view.surfaceProvider)
                    analysis.setAnalyzer(executor) { frame ->
                        try {
                            val now = SystemClock.elapsedRealtime()
                            if (now >= nextFrame) {
                                nextFrame = now + 200
                                val texts = decodeFrame(frame)
                                if (texts.isNotEmpty()) activity.runOnUiThread {
                                    if (!disposed) channel.invokeMethod("codes", texts)
                                }
                            }
                        } catch (_: Exception) {
                            // Drop a bad frame without taking the recording service down with the analyzer.
                        } finally {
                            frame.close()
                        }
                    }
                    cameras.bindToLifecycle(activity, CameraSelector.DEFAULT_BACK_CAMERA, preview, analysis)
                    result.success(true)
                } catch (_: Exception) {
                    result.success(false)
                }
            }, activity.mainExecutor)
        }
    }

    override fun getView() = view

    override fun dispose() {
        disposed = true
        channel.setMethodCallHandler(null)
        analysis.clearAnalyzer()
        provider?.unbind(preview, analysis)
        executor.shutdown()
    }
}
