package com.suyiiyii.live_record

import android.content.ContentResolver
import android.content.SharedPreferences
import android.net.Uri
import android.provider.DocumentsContract
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** Only the uploader's positive-ACK branch hands files to this object.
 * The queue, rejected audio and failed exports are siblings, never cleanup roots. */
internal object RecordingCopies {
    const val FOLDER = -2
    const val FOREVER = -1
    const val DAYS = "copyDays"
    const val TREE = "copyTree"
    private const val DAY = 86_400_000L
    private val date = Regex("""\d{4}-\d{2}-\d{2}""")
    private val audio = Regex("""\d+(@[^/]+)?\.ogg""")

    fun initial(saved: Int?, old: Boolean?) = saved ?: when (old) {
        false -> 0
        true -> FOREVER // no deletion until an explicit choice
        null -> 3
    }

    fun save(p: SharedPreferences, days: Int, tree: String? = null) {
        require(days in listOf(FOLDER, FOREVER, 0, 3, 30) && (days == FOLDER) == (tree != null))
        val edit = p.edit().putInt(DAYS, days).putString(TREE, tree).remove("copySweep")
        // Legacy moves preserved the capture time on some systems. Give them a full grace period.
        if (!p.contains("copySince")) edit.putLong("copySince", System.currentTimeMillis())
        val previous = p.all
        if (!edit.commit()) {
            // SharedPreferences updates its in-memory map even on a failed disk write.
            val restore = p.edit()
            for (key in listOf(DAYS, TREE, "copySince", "copySweep")) {
                when (val value = previous[key]) {
                    is Int -> restore.putInt(key, value)
                    is String -> restore.putString(key, value)
                    is Long -> restore.putLong(key, value)
                    else -> restore.remove(key)
                }
            }
            restore.apply()
            throw IllegalStateException("Cannot save recording settings")
        }
    }

    fun maintain(root: File, p: SharedPreferences) {
        val now = System.currentTimeMillis()
        val days = p.getInt(DAYS, FOREVER)
        if (days !in listOf(3, 30) || now - p.getLong("copySweep", 0) < 3_600_000) return
        p.edit().putLong("copySweep", now).apply()
        Thread {
            sweep(root, now, days, p.getLong("copySince", now)) { p.getInt(DAYS, FOREVER) == days }
        }.start()
    }

    fun sweep(root: File, now: Long, days: Int, since: Long, active: () -> Boolean = { true }) {
        if (days !in listOf(3, 30) || now - since < days * DAY || Files.isSymbolicLink(root.toPath())) return
        for (day in root.listFiles().orEmpty()) {
            if (!date.matches(day.name) || !day.isDirectory || Files.isSymbolicLink(day.toPath())) continue
            for (file in day.listFiles().orEmpty()) {
                if (!active()) return
                if (!audio.matches(file.name) || !file.isFile || Files.isSymbolicLink(file.toPath())) continue
                val ack = file.lastModified()
                if (ack > 0 && now - ack >= days * DAY) file.delete()
            }
        }
    }

    fun pending(dir: File) = File(dir.parentFile, "unsaved-recordings")

    fun export(resolver: ContentResolver, tree: String, file: File) {
        val uri = Uri.parse(tree)
        val parent = DocumentsContract.buildDocumentUriUsingTree(uri, DocumentsContract.getTreeDocumentId(uri))
        val dest = DocumentsContract.createDocument(resolver, parent, "audio/ogg", "AllDayRec-" + file.name)
            ?: throw IOException("Cannot create recording")
        val copied = resolver.openOutputStream(dest)?.use { output -> file.inputStream().use { it.copyTo(output) } }
        if (copied != file.length()) throw IOException("Incomplete recording")
    }

    /** A failed copy never consumes its source. The fallback is on the queue's own volume. */
    fun acknowledged(file: File, root: File, days: Int, ack: Long, export: (File) -> Unit) {
        try {
            when (days) {
                0 -> Unit
                FOLDER -> export(file)
                else -> {
                    val day = File(root, SimpleDateFormat("yyyy-MM-dd", Locale.US).format(Date(Uploader.startMs(file))))
                    day.mkdirs()
                    val dest = File(day, file.name)
                    val tmp = File.createTempFile("copy-", ".tmp", day)
                    try {
                        file.inputStream().use { input -> tmp.outputStream().use { out ->
                            check(input.copyTo(out) == file.length())
                            out.fd.sync()
                        } }
                        if (!tmp.setLastModified(ack)) throw IOException("Cannot date recording")
                        Files.move(tmp.toPath(), dest.toPath())
                    } finally { tmp.delete() }
                }
            }
        } catch (e: Exception) {
            val pending = pending(file.parentFile!!).apply { mkdirs() }
            val dest = File(pending, file.name)
            if (!dest.exists()) file.renameTo(dest)
            throw e
        }
        if (!file.delete()) throw IOException("Cannot finish recording")
    }
}
