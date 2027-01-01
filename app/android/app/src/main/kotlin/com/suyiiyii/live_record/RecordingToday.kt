package com.suyiiyii.live_record

import android.content.SharedPreferences
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject

/** Pure JVM-testable per-day recorded-duration ledger for Android (counterpart of iOS RecordingToday).
 *  Counts actual audio duration (including offline and silent recordings), deduplicates overlapping
 *  timestamps across concurrent recording devices via time-interval union, persists uploaded/deleted
 *  intervals per local calendar day, and automatically resets to 0 on midnight day rollover. */
class TodayLedger(
    private val dayFormatter: (Long) -> String = ::localDayKey,
    private val dayStartResolver: (Long) -> Long = ::localDayStartMs,
) {
    private val unpositionedLiveSeconds = HashMap<String, Double>()
    private val liveIntervalsByName = HashMap<String, List<Triple<String, Long, Long>>>()
    private val seenLive = HashSet<String>()

    /** Legacy duration-only totals (used for upgrade compat & unpositioned addLive/recordDeleted calls). */
    private val legacyDeletedSeconds = HashMap<String, Double>()
    /** Merged disjoint `[startMs, endMs)` intervals per day for uploaded/deleted timestamped pieces. */
    private val deletedIntervals = HashMap<String, MutableList<LongArray>>()
    private val seenDeleted = HashSet<String>()
    private val unpositionedSpansByName = HashMap<String, List<Pair<String, Double>>>()

    @Synchronized
    fun restoreDeleted(saved: Map<String, Double>) {
        legacyDeletedSeconds.clear()
        for ((k, v) in saved) {
            if (k.length == 10 && v > 0.0) {
                legacyDeletedSeconds[k] = v
            }
        }
    }

    @Synchronized
    fun restoreDeletedIntervals(saved: Map<String, List<LongArray>>) {
        deletedIntervals.clear()
        for ((k, list) in saved) {
            if (k.length == 10 && list.isNotEmpty()) {
                val merged = mergeIntervals(list)
                if (merged.isNotEmpty()) {
                    deletedIntervals[k] = merged
                }
            }
        }
    }

    @Synchronized
    fun snapshotLegacyDeleted(): Map<String, Double> {
        val out = HashMap<String, Double>()
        for ((k, v) in legacyDeletedSeconds) if (v > 0.0) out[k] = v
        return out
    }

    @Synchronized
    fun snapshotDeleted(): Map<String, Double> {
        val out = HashMap<String, Double>()
        for ((k, v) in legacyDeletedSeconds) if (v > 0.0) out[k] = v
        for ((k, list) in deletedIntervals) {
            val sec = intervalSeconds(list)
            if (sec > 0.0) out[k] = (out[k] ?: 0.0) + sec
        }
        return out
    }

    @Synchronized
    fun snapshotDeletedIntervals(): Map<String, List<LongArray>> {
        val out = HashMap<String, List<LongArray>>()
        for ((k, list) in deletedIntervals) {
            if (list.isNotEmpty()) out[k] = list.map { longArrayOf(it[0], it[1]) }
        }
        return out
    }

    /** Splits a recorded piece `[startMs, startMs + seconds*1000)` across local midnight boundaries
     *  so pieces straddling 00:00 contribute the exact portion belonging to each calendar day. */
    private fun splitIntervalsByDay(startMs: Long, seconds: Double): List<Triple<String, Long, Long>> {
        if (seconds <= 0.0 || startMs <= 0L) return emptyList()
        val durMs = Math.round(seconds * 1000.0)
        if (durMs <= 0L) return emptyList()
        val endMs = startMs + durMs
        val out = ArrayList<Triple<String, Long, Long>>(2)
        var cursor = startMs
        while (cursor < endMs) {
            val dayKey = dayFormatter(cursor)
            val nextMidnight = nextDayStartMs(cursor)
            val segEnd = minOf(endMs, nextMidnight)
            if (segEnd > cursor) {
                out += Triple(dayKey, cursor, segEnd)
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
        unpositionedSpansByName[name] = listOf(day to seconds)
        unpositionedLiveSeconds[day] = (unpositionedLiveSeconds[day] ?: 0.0) + seconds
    }

    @Synchronized
    fun addLiveSpan(name: String, startMs: Long, seconds: Double) {
        if (seconds <= 0.0 || name in seenLive || name in seenDeleted) return
        val spans = splitIntervalsByDay(startMs, seconds)
        if (spans.isEmpty()) return
        seenLive += name
        liveIntervalsByName[name] = spans
    }

    @Synchronized
    fun recordDeleted(name: String, day: String, seconds: Double) {
        if (name in seenDeleted) return
        val liveIntervals = liveIntervalsByName.remove(name)
        if (liveIntervals != null) {
            seenLive.remove(name)
            seenDeleted += name
            for ((d, s, e) in liveIntervals) addDeletedIntervalLocked(d, s, e)
            pruneOldDays(keepDay = liveIntervals.lastOrNull()?.first ?: day)
            return
        }
        val spans = unpositionedSpansByName.remove(name) ?: if (seconds > 0.0) listOf(day to seconds) else emptyList()
        if (seenLive.remove(name)) {
            for ((d, sec) in spans) {
                unpositionedLiveSeconds[d] = maxOf(0.0, (unpositionedLiveSeconds[d] ?: 0.0) - sec)
            }
        }
        seenDeleted += name
        for ((d, sec) in spans) {
            if (sec > 0.0) legacyDeletedSeconds[d] = (legacyDeletedSeconds[d] ?: 0.0) + sec
        }
        pruneOldDays(keepDay = day)
    }

    @Synchronized
    fun recordDeletedSpan(name: String, startMs: Long, seconds: Double) {
        if (name in seenDeleted) return
        val spans = liveIntervalsByName.remove(name) ?: splitIntervalsByDay(startMs, seconds)
        seenLive.remove(name)
        unpositionedSpansByName.remove(name)?.let { old ->
            for ((d, sec) in old) {
                unpositionedLiveSeconds[d] = maxOf(0.0, (unpositionedLiveSeconds[d] ?: 0.0) - sec)
            }
        }
        seenDeleted += name
        for ((d, s, e) in spans) {
            addDeletedIntervalLocked(d, s, e)
        }
        val keepDay = spans.lastOrNull()?.first ?: dayFormatter(startMs)
        pruneOldDays(keepDay = keepDay)
    }

    private fun addDeletedIntervalLocked(day: String, startMs: Long, endMs: Long) {
        if (endMs <= startMs) return
        val list = deletedIntervals.getOrPut(day) { ArrayList() }
        list += longArrayOf(startMs, endMs)
        deletedIntervals[day] = mergeIntervals(list)
    }

    /** Returns recorded seconds for [day] = time-interval union of finalized pieces (uploaded/deleted + live queue)
     *  plus the currently open unflushed `.part` piece starting at [activeStartMs] (0 when idle), plus any legacy
     *  unpositioned seconds, clipped to midnight so overnight recordings roll over cleanly without double-counting
     *  concurrent devices. */
    @Synchronized
    fun secondsForDay(day: String, activeStartMs: Long = 0L, nowMs: Long = 0L): Int {
        val intervals = ArrayList<LongArray>()
        deletedIntervals[day]?.let { intervals.addAll(it) }
        for (spans in liveIntervalsByName.values) {
            for ((d, s, e) in spans) {
                if (d == day && e > s) intervals += longArrayOf(s, e)
            }
        }
        if (activeStartMs > 0L && nowMs > activeStartMs) {
            val todayKey = dayFormatter(nowMs)
            if (todayKey == day) {
                val clippedStart = maxOf(activeStartMs, dayStartResolver(nowMs))
                if (nowMs > clippedStart) {
                    intervals += longArrayOf(clippedStart, nowMs)
                }
            }
        }
        val unionSec = intervalSeconds(mergeIntervals(intervals))
        val unpositioned = (unpositionedLiveSeconds[day] ?: 0.0) + (legacyDeletedSeconds[day] ?: 0.0)
        return maxOf(0, Math.round(unionSec + unpositioned).toInt())
    }

    @Synchronized
    fun secondsNow(nowMs: Long, activeStartMs: Long = 0L): Int =
        secondsForDay(dayFormatter(nowMs), activeStartMs = activeStartMs, nowMs = nowMs)

    @Synchronized
    fun reset() {
        unpositionedLiveSeconds.clear()
        liveIntervalsByName.clear()
        seenLive.clear()
        legacyDeletedSeconds.clear()
        deletedIntervals.clear()
        seenDeleted.clear()
        unpositionedSpansByName.clear()
    }

    private fun pruneOldDays(keepDay: String) {
        val allDays = (legacyDeletedSeconds.keys + deletedIntervals.keys).sortedDescending()
        if (allDays.size <= 3) return
        for (old in allDays.drop(3)) {
            if (old != keepDay) {
                legacyDeletedSeconds.remove(old)
                deletedIntervals.remove(old)
            }
        }
    }

    companion object {
        fun mergeIntervals(raw: List<LongArray>): MutableList<LongArray> {
            if (raw.isEmpty()) return ArrayList()
            val valid = raw.filter { it.size >= 2 && it[1] > it[0] }
                .sortedWith(compareBy<LongArray>({ it[0] }, { it[1] }))
            if (valid.isEmpty()) return ArrayList()
            val merged = ArrayList<LongArray>(valid.size)
            var curStart = valid[0][0]
            var curEnd = valid[0][1]
            for (i in 1 until valid.size) {
                val s = valid[i][0]
                val e = valid[i][1]
                if (s <= curEnd) {
                    if (e > curEnd) curEnd = e
                } else {
                    merged += longArrayOf(curStart, curEnd)
                    curStart = s
                    curEnd = e
                }
            }
            merged += longArrayOf(curStart, curEnd)
            return merged
        }

        fun intervalSeconds(merged: List<LongArray>): Double =
            merged.sumOf { (it[1] - it[0]) } / 1000.0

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
    private const val PREF_DELETED_INTERVALS = "todayDeletedIntervalsJson"
    private const val PREF_LEGACY_BASE = "todayLegacyBaseJson"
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
        val rawIntervals = runCatching { prefs.getString(PREF_DELETED_INTERVALS, null) }.getOrNull()
        if (!rawIntervals.isNullOrBlank()) {
            runCatching {
                val obj = JSONObject(rawIntervals)
                val map = HashMap<String, List<LongArray>>()
                val keys = obj.keys()
                while (keys.hasNext()) {
                    val k = keys.next()
                    val arr = obj.optJSONArray(k) ?: continue
                    val list = ArrayList<LongArray>(arr.length())
                    for (i in 0 until arr.length()) {
                        val pair = arr.optJSONArray(i) ?: continue
                        if (pair.length() >= 2) {
                            list += longArrayOf(pair.optLong(0, 0L), pair.optLong(1, 0L))
                        }
                    }
                    if (list.isNotEmpty()) map[k] = list
                }
                ledger.restoreDeletedIntervals(map)
            }
        }
        val hasLegacyBase = runCatching { prefs.contains(PREF_LEGACY_BASE) }.getOrDefault(false)
        val rawLegacy = runCatching {
            prefs.getString(if (hasLegacyBase) PREF_LEGACY_BASE else PREF_DELETED, null)
        }.getOrNull()
        if (!rawLegacy.isNullOrBlank()) {
            runCatching {
                val obj = JSONObject(rawLegacy)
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
        if (!hasLegacyBase) {
            // Freeze pre-upgrade same-day seconds into PREF_LEGACY_BASE so adding new intervals never wipes or double-counts them.
            val legacyObj = JSONObject()
            for ((k, v) in ledger.snapshotLegacyDeleted()) legacyObj.put(k, v)
            runCatching { prefs.edit()?.putString(PREF_LEGACY_BASE, legacyObj.toString())?.apply() }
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
        val durObj = JSONObject()
        for ((k, v) in ledger.snapshotDeleted()) {
            durObj.put(k, v)
        }
        val intObj = JSONObject()
        for ((k, list) in ledger.snapshotDeletedIntervals()) {
            val arr = JSONArray()
            for (pair in list) {
                arr.put(JSONArray().put(pair[0]).put(pair[1]))
            }
            intObj.put(k, arr)
        }
        val legacyObj = JSONObject()
        for ((k, v) in ledger.snapshotLegacyDeleted()) {
            legacyObj.put(k, v)
        }
        runCatching {
            prefs.edit()
                ?.putString(PREF_DELETED, durObj.toString())
                ?.putString(PREF_DELETED_INTERVALS, intObj.toString())
                ?.putString(PREF_LEGACY_BASE, legacyObj.toString())
                ?.apply()
        }
    }
}
