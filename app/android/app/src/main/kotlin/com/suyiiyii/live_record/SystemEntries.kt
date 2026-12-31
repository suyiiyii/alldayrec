package com.suyiiyii.live_record

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.OpenableColumns
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors

internal fun isFreshLaunch(restored: Boolean, flags: Int) =
    !restored && flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0

/** The OS URI grant can expire before login or Flutter startup. Publish only complete files. */
object SystemEntries {
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null
    private var toggleAt: Long? = null
    private var initialized = false
    private var failed = false
    private var copying = 0
    private fun inbox(ctx: Context) = File(ctx.noBackupFilesDir, "incoming-audio")

    fun attach(ctx: Context, ch: MethodChannel) {
        val state = ctx.getSharedPreferences("incoming-audio", Context.MODE_PRIVATE)
        if (!initialized) {
            initialized = true
            failed = state.getBoolean("unfinished", false)
            // A killed provider read may have left a partial file. Never publish it.
            worker.execute {
                inbox(ctx).listFiles()?.filter { it.isFile && it.name.startsWith(".") }?.forEach { it.delete() }
            }
        }
        channel = ch
        ch.setMethodCallHandler { call, result ->
            if (call.method != "take") return@setMethodCallHandler result.notImplemented()
            val tap = toggleAt
            toggleAt = null
            val expired = tap != null && SystemClock.elapsedRealtime() - tap > 30000
            result.success(mapOf("directory" to inbox(ctx).path, "failed" to failed,
                "command" to if (expired) "expired" else if (tap != null) "toggle" else null))
            if (failed && copying == 0) state.edit().remove("unfinished").apply()
            failed = false
        }
    }

    fun detach(ch: MethodChannel?) {
        if (channel === ch) channel = null
    }

    @Suppress("DEPRECATION")
    fun receive(ctx: Context, intent: Intent) {
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        if (intent.component?.className == TILE_ENTRY) {
            toggleAt = SystemClock.elapsedRealtime()
            channel?.invokeMethod("ready", null)
            return
        }
        if (intent.action !in listOf(Intent.ACTION_SEND, Intent.ACTION_SEND_MULTIPLE)) return
        val items = runCatching {
            val clip = intent.clipData
            val streams = when (intent.action) {
                Intent.ACTION_SEND -> listOfNotNull(intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
                else -> intent.getParcelableArrayListExtra<android.os.Parcelable>(Intent.EXTRA_STREAM).orEmpty().map { it as Uri }
            }
            streams.ifEmpty { (0 until (clip?.itemCount ?: 0)).mapNotNull { clip?.getItemAt(it)?.uri } }
        }.getOrDefault(emptyList())
        val audio = intent.type?.startsWith("audio/") == true
        val state = ctx.getSharedPreferences("incoming-audio", Context.MODE_PRIVATE)
        copying++
        state.edit().putBoolean("unfinished", true).apply()
        worker.execute {
            var error = !audio || items.isEmpty()
            if (audio) for (uri in items) {
                try {
                    copy(ctx, uri)
                } catch (_: Exception) {
                    error = true
                }
            }
            main.post {
                failed = failed || error
                copying--
                if (copying == 0 && !failed) state.edit().remove("unfinished").apply()
                channel?.invokeMethod("ready", null)
            }
        }
    }

    private fun copy(ctx: Context, uri: Uri) {
        require(uri.scheme == "content" && uri.authority != ctx.packageName + ".share")
        val resolver = ctx.contentResolver
        val type = resolver.getType(uri)
        require(type == null || type.startsWith("audio/") || type == "application/octet-stream")
        val name = runCatching {
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) it.getString(0) else null
            }
        }.getOrNull()?.substringAfterLast('/')?.filterNot { it.isISOControl() }?.takeLast(48).orEmpty()
        val dir = inbox(ctx).apply { mkdirs() }
        val id = UUID.randomUUID().toString()
        val part = File(dir, ".$id")
        try {
            requireNotNull(resolver.openAssetFileDescriptor(uri, "r")).use { asset ->
                val length = asset.length
                asset.createInputStream().use { input ->
                    val bytes = part.outputStream().use { output ->
                        input.copyTo(output).also { output.fd.sync() }
                    }
                    check(bytes > 0 && (length < 0 || length == bytes))
                }
            }
            check(part.renameTo(File(dir, "$id-${name.ifBlank { "Audio" }}")))
        } finally {
            part.delete()
        }
    }
}
