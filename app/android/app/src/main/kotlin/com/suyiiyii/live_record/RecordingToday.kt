package com.suyiiyii.live_record

import android.content.SharedPreferences
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import org.json.JSONObject

/** Pure JVM-testable per-day recorded-duration ledger for Android (counterpart of iOS RecordingToday).
 *  Counts actual audio duration (including offline and silent recordings), persists uploaded/deleted
 *  pieces per local calendar day, and automatically resets to 0 on midnight day rollover. */
class TodayLedger(
    private val dayFormatter: (Long) -> String = ::localDayKey,
    private val dayStartResolver: (Long) -> Long = ::localDayStartMs,
) {
    private val liveSeconds = HashMap<String, Double>()
    private val seenLive = HashSet<String>()
    private val deletedSeconds = HashMap<String, Double>()
    private val seenDeleted = HashSet<String>()
    private val spansByName = HashMap<String, List<Pair<String, Double>>>()

    @Synchronized
    fun restoreDeleted(saved: Map<String, Double>) {
        deletedSeconds.clear()
        for ((k, v) in saved) {
            if (k.length == 10 && v > 0.0) deletedSeconds[k] = v
        }
    }

    @Synchronized
    fun snapshotDeleted(): Map<String, Double> = HashMap(deletedSeconds)

    /** Splits a recorded piece `[startMs, startMs + seconds*1000)` across local midnight boundaries
     *  so pieces straddling 00:00 contribute the exact portion belonging to each calendar day. */
    private fun splitByDay(startMs: Long, seconds: Double): List<Pair<String, Double>> {
        if (seconds <= 0.0 || startMs <= 0L) return emptyList()
        val endMs = startMs + (seconds * 1000.0).toLong()
        val out = ArrayList<Pair<String, Double>>(2)
        var cursor = startMs
        while (cursor < endMs) {
            val dayKey = dayFormatter(cursor)
            val nextMidnight = nextDayStartMs(cursor)
            val segEnd = minOf(endMs, nextMidnight)
            if (segEnd > cursor) {
                out += dayKey to ((segEnd - cursor) / 1000.0)
            }
            if (nextMidnight <= cursor) break
            cursor = segEnd
        }
        return out
    }

    private fun nextDayStartMs(epochMs: Long): Long {
        val start = dayStartResolver(epochMs)
        val probe = start + 25L * 3600_000L
        val nextStart = dayStartResolver(probe)
        return if (nextStart > start) nextStart else start + 24L * 3600_000L
    }

    @Synchronized
    fun addLive(name: String, day: String, seconds: Double) {
        if (seconds <= 0.0 || name in seenLive || name in seenDeleted) return
        seenLive += name
        val spans = listOf(day to seconds)
        spansByName[name] = spans
        liveSeconds[day] = (liveSeconds[day] ?: 0.0) + seconds
    }

    @Synchronized
    fun addLiveSpan(name: String, startMs: Long, seconds: Double) {
        if (seconds <= 0.0 || name in seenLive || name in seenDeleted) return
        val spans = splitByDay(startMs, seconds)
        if (spans.isEmpty()) return
        seenLive += name
        spansByName[name] = spans
        for ((d, sec) in spans) {
            liveSeconds[d] = (liveSeconds[d] ?: 0.0) + sec
        }
    }

    @Synchronized
    fun recordDeleted(name: String, day: String, seconds: Double) {
        if (name in seenDeleted) return
        val spans = spansByName[name] ?: if (seconds > 0.0) listOf(day to seconds) else emptyList()
        applyDeletedLocked(name, spans, keepDay = day)
    }

    @Synchronized
    fun recordDeletedSpan(name: String, startMs: Long, seconds: Double) {
        if (name in seenDeleted) return
        val spans = spansByName[name] ?: splitByDay(startMs, seconds)
        val keepDay = spans.lastOrNull()?.first ?: dayFormatter(startMs)
        applyDeletedLocked(name, spans, keepDay = keepDay)
    }

    private fun applyDeletedLocked(name: String, spans: List<Pair<String, Double>>, keepDay: String) {
        if (seenLive.remove(name)) {
            for ((d, sec) in spans) {
                liveSeconds[d] = maxOf(0.0, (liveSeconds[d] ?: 0.0) - sec)
            }
        }
        seenDeleted += name
        for ((d, sec) in spans) {
            if (sec > 0.0) deletedSeconds[d] = (deletedSeconds[d] ?: 0.0) + sec
        }
        pruneOldDays(keepDay = keepDay)
    }

    /** Returns recorded seconds for [day] = finalized pieces (live + uploaded/deleted) plus only
     *  the currently open unflushed `.part` piece starting at [activePieceStartMs] (0 when idle or
     *  immediately after rotation), clipped to midnight so overnight recordings roll over cleanly. */
    @Synchronized
    fun secondsForDay(day: String, activeStartMs: Long = 0L, nowMs: Long = 0L): Int {
        var total = (liveSeconds[day] ?: 0.0) + (deletedSeconds[day] ?: 0.0)
        if (activeStartMs > 0L && nowMs > activeStartMs) {
            val todayKey = dayFormatter(nowMs)
            if (todayKey == day) {
                val clippedStart = maxOf(activeStartMs, dayStartResolver(nowMs))
                if (nowMs > clippedStart) {
                    total += (nowMs - clippedStart) / 1000.0
                }
            }
        }
        return maxOf(0, Math.round(total).toInt())
    }

    @Synchronized
    fun secondsNow(nowMs: Long, activeStartMs: Long = 0L): Int =
        secondsForDay(dayFormatter(nowMs), activeStartMs = activeStartMs, nowMs = nowMs)

    @Synchronized
    fun reset() {
        liveSeconds.clear()
        seenLive.clear()
        deletedSeconds.clear()
        seenDeleted.clear()
        spansByName.clear()
    }

    private fun pruneOldDays(keepDay: String) {
        if (deletedSeconds.size <= 3) return
        val sorted = deletedSeconds.keys.sortedDescending()
        for (old in sorted.drop(3)) {
            if (old != keepDay) deletedSeconds.remove(old)
        }
    }

    companion object {
        fun localDayKey(epochMs: Long): String =
            SimpleDateFormat("yyyy-MM-dd", Locale.US).format(Date(epochMs))

        fun localDayStartMs(epochMs: Long): Long = Calendar.getInstance().apply {
            timeInMillis = epochMs
            set(Calendar.HOUR_OF_DAY, 0)
            set(Calendar.MINUTE, 0)
            set(Calendar.SECOND, 0)
            set(Calendar.MILLISECOND, 0)
        }.timeInMillis

        /** Parses Ogg Opus duration in seconds from the final `OggS` page granule position (48 kHz clock). */
        fun oggOpusSeconds(bytes: ByteArray): Double {
            if (bytes.size < 27) return 0.0
            val start = maxOf(0, bytes.size - 65_536)
            for (i in bytes.size - 14 downTo start) {
                if (bytes[i] == 'O'.code.toByte() &&
                    bytes[i + 1] == 'g'.code.toByte() &&
                    bytes[i + 2] == 'g'.code.toByte() &&
                    bytes[i + 3] == 'S'.code.toByte()
                ) {
                    val granule = ByteBuffer.wrap(bytes, i + 6, 8)
                        .order(ByteOrder.LITTLE_ENDIAN)
                        .long
                    if (granule > 0L) return granule / 48_000.0
                }
            }
            return 0.0
        }

        fun pieceSeconds(file: File): Double = runCatching {
            if (!file.isFile || file.length() < 27L) return 0.0
            val bytes = file.readBytes()
            oggOpusSeconds(bytes)
        }.getOrDefault(0.0)
    }
}

/** Process-wide Android today's recorded-duration tracker scoped to the active account queue. */
object RecordingToday {
    private const val PREF_DELETED = "todayDeletedJson"
    private val lock = Any()
    private val ledger = TodayLedger()
    private var activeDirPath: String? = null
    private var lastSyncedDirMs: Long = 0L
    private var activePieceStartMs: Long = 0L

    fun reset() {
        synchronized(lock) {
            ledger.reset()
            activeDirPath = null
            lastSyncedDirMs = 0L
            activePieceStartMs = 0L
        }
    }

    fun onActivePieceStart(startMs: Long) {
        synchronized(lock) {
            activePieceStartMs = if (startMs > 0L) startMs else 0L
        }
    }

    /** Atomically clears the active `.part` piece timer, renames `.part` -> `.ogg`, and records the
     *  finalized piece in [ledger] under the same [lock] used by [seconds], eliminating any single-tick
     *  duplicate-read or zero-drop window during piece rotation. */
    fun handoffPublishedPiece(dir: File, prefs: SharedPreferences?, publish: () -> File): File {
        synchronized(lock) {
            activePieceStartMs = 0L
            val file = publish()
            val startMs = Uploader.startMs(file)
            if (startMs > 0L) {
                val sec = TodayLedger.pieceSeconds(file)
                if (sec > 0.0) {
                    if (prefs != null) ensureLoadedLocked(prefs, dir)
                    else if (activeDirPath != dir.absolutePath) activeDirPath = dir.absolutePath
                    ledger.addLiveSpan(file.name, startMs, sec)
                }
            }
            return file
        }
    }

    fun recordLive(dir: File, prefs: SharedPreferences?, file: File) {
        val startMs = Uploader.startMs(file)
        if (startMs <= 0L) return
        val sec = TodayLedger.pieceSeconds(file)
        if (sec <= 0.0) return
        synchronized(lock) {
            if (prefs != null) ensureLoadedLocked(prefs, dir)
            else if (activeDirPath != dir.absolutePath) activeDirPath = dir.absolutePath
            ledger.addLiveSpan(file.name, startMs, sec)
        }
    }

    fun recordUploaded(prefs: SharedPreferences, file: File) {
        val startMs = Uploader.startMs(file)
        if (startMs <= 0L) return
        val sec = TodayLedger.pieceSeconds(file)
        if (sec <= 0.0) return
        synchronized(lock) {
            ensureLoadedLocked(prefs, file.parentFile)
            ledger.recordDeletedSpan(file.name, startMs, sec)
            persistDeletedLocked(prefs)
        }
    }

    fun seconds(
        dir: File,
        prefs: SharedPreferences? = null,
        activeStartMs: Long = 0L,
        useTrackedActive: Boolean = false,
        nowMs: Long = System.currentTimeMillis(),
    ): Int {
        synchronized(lock) {
            if (prefs != null) ensureLoadedLocked(prefs, dir)
            if (nowMs - lastSyncedDirMs >= 5_000L || activeDirPath != dir.absolutePath) {
                activeDirPath = dir.absolutePath
                lastSyncedDirMs = nowMs
                scanQueueLocked(dir)
            }
            val effectiveActive = if (useTrackedActive) activePieceStartMs else activeStartMs
            return ledger.secondsNow(nowMs = nowMs, activeStartMs = effectiveActive)
        }
    }

    private fun ensureLoadedLocked(prefs: SharedPreferences, dir: File?) {
        val path = dir?.absolutePath
        if (path != null && activeDirPath == path) return
        ledger.reset()
        activeDirPath = path
        lastSyncedDirMs = 0L
        val raw = runCatching { prefs.getString(PREF_DELETED, null) }.getOrNull()
        if (!raw.isNullOrBlank()) {
            runCatching {
                val obj = JSONObject(raw)
                val map = HashMap<String, Double>()
                val keys = obj.keys()
                while (keys.hasNext()) {
                    val k = keys.next()
                    val v = obj.optDouble(k, 0.0)
                    if (v > 0.0) map[k] = v
                }
                ledger.restoreDeleted(map)
            }
        }
    }

    private fun scanQueueLocked(dir: File) {
        val files = dir.listFiles { f -> f.isFile && f.name.endsWith(".ogg") } ?: return
        for (f in files) {
            val startMs = Uploader.startMs(f)
            if (startMs <= 0L) continue
            val sec = TodayLedger.pieceSeconds(f)
            if (sec > 0.0) ledger.addLiveSpan(f.name, startMs, sec)
        }
    }

    private fun persistDeletedLocked(prefs: SharedPreferences) {
        val obj = JSONObject()
        for ((k, v) in ledger.snapshotDeleted()) {
            obj.put(k, v)
        }
        runCatching {
            prefs.edit()?.putString(PREF_DELETED, obj.toString())?.apply()
        }
    }
}
