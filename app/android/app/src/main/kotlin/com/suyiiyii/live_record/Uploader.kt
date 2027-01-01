package com.suyiiyii.live_record

import android.content.SharedPreferences
import android.util.Log
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** Uploads the .ogg files in start order; a file is archived or deleted once the server has it, so the directory is
 *  the offline queue. What an answer means is answer(): a 5xx or no answer is tried again, forever; a piece the server
 *  says it cannot decode leaves the queue; any other 4xx stops the uploads with the queue kept (haltedAt).
 *  Back-to-back pieces waiting together go as one request (each piece is a whole Ogg stream, so their bytes in a row
 *  decode as one): with 1 s pieces one request per piece cannot keep up when a request takes over a second (10-03:
 *  the queue grew to 16 s). */
class Uploader(private val prefs: android.content.SharedPreferences, private val dir: File, server: String, token: String, private val device: String,
               private val archive: File?, private val resolver: android.content.ContentResolver? = null,
               private val extraQueues: () -> List<Triple<String, File, SharedPreferences>> = { emptyList() },
               private val onExtraDrained: (String) -> Unit = {}) : Thread() {
    private val events = DeviceLog.channel()
    @Volatile var target = UploadTarget.from(server, token)
        private set
    @Volatile var running = true
    @Volatile private var sessionGen = 0L
    @Volatile private var pausedForSwitch = false
    val isPausedForSwitch: Boolean get() = pausedForSwitch
    private val changes = Any()

    internal fun pauseForSwitch() = synchronized(changes) {
        pausedForSwitch = true
    }

    internal fun resumeAfterSwitch() = synchronized(changes) {
        pausedForSwitch = false
        if (retry.availablePermits() == 0) retry.release()
    }

    private fun haltRank(reason: String?): Int = when (reason) {
        "identityChanged" -> 3
        "auth", "forbidden" -> 2
        "refused" -> 1
        else -> 0
    }

    internal fun pauseForReason(reason: String, nowMs: Long = System.currentTimeMillis()) {
        // Compute pending count OUTSIDE `changes` to avoid AB-BA lock inversion with QueueIdentity.stateLock.
        val pendingTotal = totalPendingCount()
        synchronized(changes) {
            // Advance sessionGen atomically so any in-flight upload/end reply started before this pause
            // fails `current(account, gen)` and cannot delete files, clear haltedAt, or overwrite note.
            sessionGen++
            if (haltedAt > 0L && haltRank(reason) < haltRank(haltedReason)) {
                if (retry.availablePermits() == 0) retry.release()
                return
            }
            haltedAt = nowMs
            haltedReason = reason
            prefs.edit().putLong("haltedAt", nowMs).putString("haltedReason", reason).apply()
            note = noteForHaltedReason(reason, pendingTotal)
            if (retry.availablePermits() == 0) retry.release()
        }
    }

    /** Only RecordingAccount can decide that the next credential owns this same queue. */
    internal fun refresh(account: UploadTarget?, clearHalt: Boolean = true) = synchronized(changes) {
        if (running) {
            target = account
            sessionGen++
            pausedForSwitch = false
            if (clearHalt) {
                haltedAt = 0
                haltedReason = null
                prefs.edit().remove("haltedAt").remove("haltedReason").apply()
                if (note?.get("code") in HALT_NOTE_CODES) note = null
            }
            if (retry.availablePermits() == 0) retry.release()
        }
    }

    internal fun retire() = synchronized(changes) {
        running = false
        target = null
        sessionGen++
        pausedForSwitch = false
        if (retry.availablePermits() == 0) retry.release()
    }

    private fun current(account: UploadTarget, gen: Long) = running && target === account && sessionGen == gen

    /** When an answer no retry fixes (answer(): AUTH, FORBIDDEN, REFUSED, or identityChanged) came (wall ms; 0: none):
     *  nothing goes up, the queue stays, until a credential update/explicit retry clears it (or HALT_MS on for REFUSED). */
    @Volatile var haltedAt = 0L
    @Volatile var haltedReason: String? = null
    @Volatile var sent = 0
    @Volatile var note: Map<String, Any?>? = null
    @Volatile private var fails = 0      // in a row, and since when (wall ms)
    private var failedAt = 0L
    @Volatile private var okAt = 0L      // the last upload the server took (wall ms; 0: none since the start)

    init {
        val persistedAt = (prefs.all?.get("haltedAt") as? Number)?.toLong() ?: 0L
        val persistedReason = prefs.all?.get("haltedReason") as? String
        if (persistedAt > 0L) {
            haltedAt = persistedAt
            haltedReason = persistedReason
            note = noteForHaltedReason(persistedReason, totalPendingCount())
        }
    }

    private fun noteForHaltedReason(reason: String?, pending: Int, detail: String? = null): Map<String, Any?>? = when (reason) {
        "auth" -> say("uploadUnauthorized", "pending" to pending)
        "forbidden" -> say("uploadForbidden", "pending" to pending)
        "identityChanged" -> say("uploadIdentityChanged", "pending" to pending)
        "refused" -> say("uploadRefused", "detail" to (detail ?: "HTTP 400"))
        else -> null
    }

    private fun totalPendingCount(): Int =
        queue(dir).size + extraQueues().sumOf { (_, d, _) -> queue(d).size }

    private fun applyHalt(account: UploadTarget, gen: Long, a: Answer, code: Int, reportDev: String): Boolean {
        val reason = when (a) {
            Answer.AUTH -> "auth"
            Answer.FORBIDDEN -> "forbidden"
            else -> "refused"
        }
        // Compute pending count OUTSIDE `changes` to eliminate AB-BA lock inversion with QueueIdentity.stateLock.
        val pendingTotal = totalPendingCount()
        val applied = synchronized(changes) {
            if (!current(account, gen)) return@synchronized false
            if (haltedAt > 0L && haltRank(reason) < haltRank(haltedReason)) return@synchronized false
            sessionGen++
            val nowMs = System.currentTimeMillis()
            haltedAt = nowMs
            haltedReason = reason
            prefs.edit().putLong("haltedAt", nowMs).putString("haltedReason", reason).apply()
            note = noteForHaltedReason(reason, pendingTotal, "HTTP $code")
            true
        }
        if (!applied) return false
        events.app(reportDev, "upload_refused", "上传被拒绝（HTTP $code），暂停上传，" +
            "$pendingTotal 块留在手机上；重新登录或保存设置后马上再试", "error", mapOf("code" to code, "pieces" to pendingTotal))
        return true
    }

    companion object {
        // Use this queue's permission even when a background service starts before Flutter.
        // Legacy upgrade boundary: if `glancePollTalk` existed before `managedAuth` was introduced,
        // fail closed (`""`) until Flutter explicitly rebinds and writes `managedAuth`.
        internal fun glanceQuery(glance: Boolean, prefs: SharedPreferences): String =
            if (glance && prefs.contains("managedAuth") && !prefs.getBoolean("managedAuth", true) && prefs.getBoolean("glancePollTalk", false)) "&glance=1" else ""

        private val HALT_NOTE_CODES = setOf("uploadUnauthorized", "uploadForbidden", "uploadRefused", "uploadIdentityChanged")
        const val MAX_BATCH = 30        // pieces in one request
        const val BATCH_GAP_MS = 1500L  // starts further apart than this are not one stretch (only 1 s pieces get batched)
        const val HALT_MS = 30 * 60_000L  // a refused queue tries again after this on its own (haltedAt)
        const val LIVE_RECENCY_MS = 300_000L  // pieces within 5 min without an older hold/liveFrom marker count as live
        /** The latest upload's answer said the live page is open (slice.watched): until a minute after it (elapsedRealtime). */
        @Volatile var watchedUntil = 0L
        /** The pieces waiting, oldest first: the directory is the queue. */
        fun queue(dir: File) = dir.listFiles { f -> f.name.endsWith(".ogg") }?.sortedWith(compareBy(::startMs, File::getName)) ?: emptyList()
        /** Distinguishes an empty/missing queue directory from an I/O listing error (returns null on I/O failure). */
        fun queueOrNull(dir: File): List<File>? {
            if (!dir.exists()) return emptyList()
            val listed = dir.listFiles { f -> f.name.endsWith(".ogg") } ?: return null
            return listed.sortedWith(compareBy(::startMs, File::getName))
        }
        /** A piece's file name is its start (ms), optional `_g<dB>` for microphone gain, and for BLE '@' and the device name before .ogg */
        fun startMs(f: File) = f.nameWithoutExtension.substringBefore('@').substringBefore('_').toLong()
        /** Since when (ms) the longest-waiting piece is in the queue: closed as it is queued (0: gone up meanwhile). */
        fun oldestQueued(dir: File) = queue(dir).map { it.lastModified() }.filter { it > 0 }.minOrNull()
        fun deviceOf(f: File) = f.nameWithoutExtension.substringAfter('@', "")
        /** Microphone piece capture gain encoded at recording time (`<start>_g<dB>.ogg`), defaulting to 0 dB for legacy files. */
        fun gainDbOf(f: File): Int {
            if (deviceOf(f).isNotEmpty()) return 0
            val base = f.nameWithoutExtension.substringBefore('@')
            val suffix = base.substringAfter("_g", "")
            return suffix.toIntOrNull() ?: Slicer.CAPTURE_GAIN_DB
        }

        enum class Answer { OK, BAD_AUDIO, AUTH, FORBIDDEN, REFUSED, RETRY }
        /** What an upload's answer means for its pieces (live-record#328), as web/src/lib/upload.ts reads it. BAD_AUDIO
         *  only for the server's own "not audio" (400 with exactly that detail; it keeps the bytes in recordings/rejected/):
         *  the pieces go. AUTH (401: credential revoked/expired), FORBIDDEN (403: permission denied), and REFUSED (any
         *  other 4xx: a proxy's, a wrong address): kept, paused without touching retention or device recording state.
         *  RETRY: 5xx, 408, 429, anything else. */
        fun answer(code: Int, body: ByteArray?): Answer = when {
            code == 200 -> Answer.OK
            code == 400 && body != null && (try { org.json.JSONObject(String(body)).opt("detail") } catch (_: Exception) { null }) == "could not decode" -> Answer.BAD_AUDIO
            code == 401 -> Answer.AUTH
            code == 403 -> Answer.FORBIDDEN
            code in 400..499 && code != 408 && code != 429 -> Answer.REFUSED
            else -> Answer.RETRY
        }

        /** Whether an HTTP status code counts toward capture_upload automatic fallback (PROTOCOLS.md §2.7):
         *  only 408, 429, and 500..599. Other RETRY statuses (e.g. 202, 204, 304) still keep pieces queued
         *  and retry without reverting server-delivered capture_upload parameters. */
        fun countsForConfigFallback(code: Int): Boolean = code == 408 || code == 429 || code in 500..599

        /** Whether an upload exception counts toward capture_upload automatic fallback (PROTOCOLS.md §2.7):
         *  only HTTP 408/429/500..599 or genuine network transport/timeout IOExceptions (excluding local URL
         *  syntax, local file I/O, or non-IOException runtime errors such as ClassCastException). */
        fun countsForConfigFallback(e: Throwable): Boolean = when (e) {
            is RetryableHttpException -> countsForConfigFallback(e.code)
            is java.net.MalformedURLException,
            is java.net.ProtocolException,
            is java.io.FileNotFoundException,
            is java.nio.file.FileSystemException -> false
            is java.io.IOException -> true
            else -> false
        }

        private class RetryableHttpException(val code: Int) : Exception("HTTP $code")

        /** The first pieces of the queue `q` of one device that follow each other without a gap (a stop or a kill
         *  leaves one), at most [maxBatch]: one request, one stretch from its first piece's start. Following means
         *  later: with what is said now first, the backlog after it is older and goes on its own. Never batches across
         *  different devices or different microphone capture gains. */
        fun batch(q: List<File>, maxBatch: Int = MAX_BATCH, batchGapMs: Long = BATCH_GAP_MS): List<File> {
            val out = mutableListOf(q[0])
            val dev0 = deviceOf(q[0])
            val gain0 = if (dev0.isEmpty()) gainDbOf(q[0]) else 0
            for (f in q.drop(1)) {
                if (out.size >= maxBatch || startMs(f) - startMs(out.last()) !in 1..batchGapMs || deviceOf(f) != dev0) break
                if (dev0.isEmpty() && gainDbOf(f) != gain0) break
                out += f
            }
            return out
        }

        /** Cross-device live-first queue prioritization: ANY device's live pieces (phone mic or any connected hardware)
         *  always go ahead of ANY device's historical offline backlog (e.g. a bean's SD card catch-up or Wi-Fi fast
         *  transfer backlog). Within each tier, chronological start order is preserved. */
        fun prioritizeQueue(
            q: List<File>,
            holdOf: (String) -> Long?,
            liveFromOf: (String) -> Long?,
            nowMs: Long = System.currentTimeMillis(),
        ): List<File> {
            if (q.size <= 1) return q
            val latestInQueue = q.maxOf { startMs(it) }
            // Real epoch-ms timestamps (>= 1e12) compare against wall-clock nowMs so hours-old backlog never looks
            // live; synthetic small test timestamps compare against the latest queued timestamp.
            val refMs = if (latestInQueue < 1_000_000_000_000L) latestInQueue else maxOf(nowMs, latestInQueue)
            val isLive = { f: File ->
                val d = deviceOf(f)
                val t = startMs(f)
                // Always enforce a recency window: BeanSync never clears live:<dev>, so a hours-old
                // disconnected or Wi-Fi catch-up backlog must NEVER pre-empt another device's live pieces.
                val recent = t >= refMs - LIVE_RECENCY_MS && t <= refMs + 60_000L
                if (!recent) {
                    false
                } else if (d.isNotEmpty()) {
                    val marker = holdOf(d) ?: liveFromOf(d)
                    marker == null || t >= marker
                } else {
                    true
                }
            }
            return q.filter(isLive) + q.filterNot(isLive)
        }
    }

    /** Any device's live pieces go first, ahead of any device's historical offline backlog (11-20: after a Wi-Fi
     *  fast transfer the live page waited 4 min; multi-device: a bean's backlog never stalls phone mic or another bean's live). */
    private fun files(): List<File> =
        prioritizeQueue(queue(dir), ::hold, ::liveFrom)

    /** Where the server's finalization waits for a recorder's backlog (BleLink.holdAhead), null: it does not. */
    private fun hold(device: String) = prefs.getLong("hold:$device", -1).takeIf { device.isNotEmpty() && it >= 0 }
    /** Where a bean's latest live transfer began (BeanSync.Io.liveFrom), null: none yet. */
    private fun liveFrom(device: String) = prefs.getLong("live:$device", -1).takeIf { device.isNotEmpty() && it >= 0 }

    /** Recorders whose last upload went with a hold: the server waits until an upload comes without it. At start, those
     *  with one in the prefs (the app may have gone between the upload and the let go). */
    private val holding = prefs.all?.keys.orEmpty().filter { it.startsWith("hold:") }.map { it.removePrefix("hold:") }.toMutableSet()

    /** A hold let go with none of that recorder's pieces left to say so (a recorder that stopped, its backlog all up):
     *  told on its own (10-25: the bean's hold stayed on the server until unbind), after the upload that carried it. */
    private fun letGo(q: List<File>, account: UploadTarget, gen: Long) {
        for (d in holding.filter { d -> hold(d) == null && q.none { deviceOf(it) == d } }) try {
            if (!current(account, gen)) return
            val code = post(account, gen, "/api/hold/release?device=${enc(d)}", ByteArray(0), null)
            Log.i("live-record", "hold of $d let go: HTTP $code")
            if (code == 200 && current(account, gen)) holding -= d
        } catch (e: Exception) { Log.w("live-record", "hold of $d not let go: ${e.message}"); sleep(5000) }
    }

    private val retry = java.util.concurrent.Semaphore(0)

    fun retryNow() = synchronized(changes) {
        haltedAt = 0
        haltedReason = null
        prefs.edit().remove("haltedAt").remove("haltedReason").apply()
        if (note?.get("code") in HALT_NOTE_CODES) note = null
        if (retry.availablePermits() == 0) retry.release()
    }

    override fun run() {
        while (running) {
            if (pausedForSwitch) {
                retry.tryAcquire(200, java.util.concurrent.TimeUnit.MILLISECONDS)
                continue
            }
            val (account, gen) = synchronized(changes) { Pair(target, sessionGen) }
            if (account == null) {
                synchronized(changes) {
                    if (target == null && sessionGen == gen) note = say("connectionRequired")
                }
                sleep(1000)
                continue
            }
            synchronized(changes) {
                if (current(account, gen) && note?.get("code") == "connectionRequired") note = null
            }
            val snap = CaptureUploadStore.snapshot(prefs)
            val cfg = snap.config
            if (haltedAt > 0) {
                val permanentPause = haltedReason in setOf("auth", "forbidden", "identityChanged")
                if (permanentPause || System.currentTimeMillis() - haltedAt < cfg.refusedCooldownMs) {
                    retry.tryAcquire(2, java.util.concurrent.TimeUnit.SECONDS)
                    continue
                }
                synchronized(changes) {
                    if (current(account, gen) && haltedReason !in setOf("auth", "forbidden", "identityChanged")) {
                        haltedAt = 0
                        haltedReason = null
                    }
                }
            }
            if (archive != null) RecordingCopies.maintain(archive, prefs)
            val primaryQ = files()
            letGo(primaryQ, account, gen)
            ends(primaryQ, prefs, account, gen)
            if (haltedAt > 0) continue

            // Pick primary queue first (live-first), otherwise drain registered historical queues for the same queueOwner sequentially.
            var activeDir = dir
            var activePrefs = prefs
            var q = primaryQ
            if (q.isEmpty()) {
                for ((scopeKey, extraDir, extraPrefs) in extraQueues()) {
                    if (!current(account, gen) || haltedAt > 0) break
                    // Distinguish I/O directory listing error (null) from genuinely empty so we never drop an unreadable queue.
                    val eq = queueOrNull(extraDir) ?: continue
                    ends(eq, extraPrefs, account, gen)
                    if (haltedAt > 0) break
                    val stillEnds = extraPrefs.all?.keys.orEmpty().any { it.startsWith("end:") }
                    if (eq.isEmpty() && !stillEnds) {
                        if (current(account, gen)) onExtraDrained(scopeKey)
                        continue
                    }
                    if (eq.isNotEmpty()) {
                        activeDir = extraDir
                        activePrefs = extraPrefs
                        q = eq
                        break
                    }
                }
            }
            if (haltedAt > 0) continue
            if (q.isEmpty()) { sleep(200); continue }
            val b = batch(q, cfg.batchMax, cfg.batchGapMs.toLong())
            // Read local queue bytes separately so local file I/O errors never trigger capture_upload auto-fallback.
            val body = try {
                b.fold(ByteArray(0)) { acc, f -> acc + f.readBytes() }
            } catch (e: Exception) {
                val stillCurrent = synchronized(changes) {
                    if (!current(account, gen)) return@synchronized false
                    note = say("uploadFailed", "detail" to e.message)
                    true
                }
                if (!stillCurrent) continue
                Log.w("live-record", "local queue read failed (${fails + 1}): ${e.message}")
                if (++fails == 1) {
                    failedAt = System.currentTimeMillis()
                    events.app(deviceOf(b[0]).ifEmpty { device }, "upload_fail", "上传失败：${e.message}", "error")
                }
                retry.tryAcquire(cfg.retryDelayMs(fails), java.util.concurrent.TimeUnit.MILLISECONDS)
                continue
            }
            if (!current(account, gen)) continue  // account changed during queue or file I/O
            var uploadDoneOk = false
            try {
                // the hold with every upload while there is one: the server lets go when an upload comes without it
                val held = if (activePrefs === prefs) hold(deviceOf(b[0])) else null
                var got: ByteArray? = null
                val gQuery = glanceQuery(RecorderService.glance, prefs)
                val reqToken = CaptureUploadStore.beginRequest()
                val code = post(account, gen, "/api/chunks?device=${enc(deviceOf(b[0]).ifEmpty { device })}&start=${startMs(b[0])}" +
                                (held?.let { "&hold=$it" } ?: "") + (if (deviceOf(b[0]).isEmpty()) "&capture_gain_db=${gainDbOf(b[0])}" else "") +
                                gQuery,
                                body, "audio/ogg",
                                connectTimeoutMs = cfg.connectTimeoutMs, readTimeoutMs = cfg.readTimeoutMs) { got = it }
                // A stale success cannot remove a frozen file or publish its conversation in a new account or generation.
                if (!current(account, gen)) continue
                val a = answer(code, got)
                if (a == Answer.OK) synchronized(changes) {
                    if (current(account, gen)) {
                        CaptureUploadStore.onUploadNonRetryableOutcome(prefs, snap.sessionGen, snap.signature)
                        got?.let { slices(it); captureUpload(it, reqToken); talk(it, polledGlance = gQuery.isNotEmpty()) }
                    }
                }
                if (!current(account, gen)) continue
                Log.i("live-record", "upload ${b.size} pieces of ${deviceOf(b[0]).ifEmpty { device }} from ${startMs(b[0])}: HTTP $code $a")
                if ((a == Answer.OK || a == Answer.BAD_AUDIO) && activePrefs === prefs) { if (held != null) holding += deviceOf(b[0]) else holding -= deviceOf(b[0]) }  // the server took the hold either way
                when (a) {
                    Answer.OK -> {
                        val okStillCurrent = synchronized(changes) {
                            if (!current(account, gen)) return@synchronized false
                            note = null
                            true
                        }
                        if (!okStillCurrent) continue
                        uploadDoneOk = true
                        okAt = System.currentTimeMillis()
                        if (fails > 0) {
                            val s = (okAt - failedAt) / 1000
                            events.app(deviceOf(b[0]).ifEmpty { device }, "upload_ok", "上传恢复（之前连续失败 $fails 次，${if (s < 120) "$s 秒" else "${s / 60} 分钟"}）",
                                fields = mapOf("fails" to fails, "ms" to okAt - failedAt))
                        }
                        fails = 0
                    }
                    Answer.BAD_AUDIO -> {  // quarantine the bytes without blocking later pieces
                        CaptureUploadStore.onUploadNonRetryableOutcome(prefs, snap.sessionGen, snap.signature)
                        val bytes = b.sumOf { it.length() }
                        // a bean's file with these in it stays on the bean (BeanSync.confirmed): said before they leave the queue
                        val k = "refused:${deviceOf(b[0])}"
                        activePrefs.edit().putStringSet(k, activePrefs.getStringSet(k, null).orEmpty() + b.map { "${startMs(it)}" }).commit()
                        try {
                            val rejected = File(activeDir, "rejected")
                            b.forEach { RecordingCopies.isolate(it, rejected) }
                            events.app(deviceOf(b[0]).ifEmpty { device }, "upload_rejected", "服务端无法解码 ${b.size} 块" +
                                "（起于 ${SimpleDateFormat("HH:mm:ss", Locale.US).format(Date(startMs(b[0])))}，${bytes / 1024} KB），留在手机上",
                                "error", mapOf("start" to startMs(b[0]), "pieces" to b.size, "bytes" to bytes))
                            synchronized(changes) {
                                if (current(account, gen)) note = say("rejected")
                            }
                        } catch (e: Exception) {
                            // Local quarantine I/O error: keep pieces queued, back off, never mark removed, never trigger capture_upload fallback.
                            Log.w("live-record", "quarantine rejected audio failed (${fails + 1}): ${e.message}")
                            if (++fails == 1) {
                                failedAt = System.currentTimeMillis()
                                events.app(deviceOf(b[0]).ifEmpty { device }, "upload_fail", "隔离无法解码分片失败：${e.message}", "error")
                            }
                            synchronized(changes) {
                                if (current(account, gen)) note = say("archiveFailed", "detail" to (e.message ?: e.javaClass.simpleName))
                            }
                            retry.tryAcquire(CaptureUploadStore.effective(prefs).retryDelayMs(fails), java.util.concurrent.TimeUnit.MILLISECONDS)
                        }
                    }
                    Answer.AUTH, Answer.FORBIDDEN, Answer.REFUSED -> {  // 401 credential expired, 403 forbidden, other 4xx refused: pieces stay
                        CaptureUploadStore.onUploadNonRetryableOutcome(prefs, snap.sessionGen, snap.signature)
                        applyHalt(account, gen, a, code, deviceOf(b[0]).ifEmpty { device })
                    }
                    Answer.RETRY -> throw RetryableHttpException(code)
                }
            } catch (e: Exception) {
                val stillCurrent = synchronized(changes) {
                    if (!current(account, gen)) return@synchronized false
                    note = say("uploadFailed", "detail" to e.message)
                    true
                }
                if (!stillCurrent) continue
                Log.w("live-record", "upload failed (${fails + 1}): ${e.message}")
                val reason = e.message ?: e.javaClass.simpleName
                val reportDev = deviceOf(b[0]).ifEmpty { device }
                if (countsForConfigFallback(e)) {
                    CaptureUploadStore.onUploadRetryableFailure(prefs, reason, snap.sessionGen, snap.signature) { count, why ->
                        events.app(reportDev, "capture_upload_fallback",
                            "下发参数连续上传失败 $count 次，已自动退回内置默认值（$why）", "warn",
                            mapOf("failures" to count, "reason" to why))
                        report(reportDev, emptyMap())
                    }
                }
                if (++fails == 1) {
                    failedAt = System.currentTimeMillis()
                    events.app(reportDev, "upload_fail", "上传失败：${e.message}", "error")
                }
                val retryCfg = CaptureUploadStore.effective(prefs)
                retry.tryAcquire(retryCfg.retryDelayMs(fails), java.util.concurrent.TimeUnit.MILLISECONDS)
            }
            if (uploadDoneOk) {
                // Local archive/cleanup runs outside network retryable-failure accounting.
                if (!current(account, gen)) continue
                try {
                    b.forEach { RecordingToday.recordUploaded(prefs, it); keep(it, okAt) }
                    sent += b.size
                } catch (e: Exception) {
                    if (!current(account, gen)) continue
                    Log.w("live-record", "local archive failed (${fails + 1}): ${e.message}")
                    if (++fails == 1) failedAt = System.currentTimeMillis()
                    retry.tryAcquire(CaptureUploadStore.effective(prefs).retryDelayMs(fails), java.util.concurrent.TimeUnit.MILLISECONDS)
                }
            }
        }
    }

    internal var phoneInfoProvider: () -> Map<String, Any?> = { DeviceLog.phone() }

    /** What the phone last read from its BLE recorder, for the server's progress page, with the phone's own state and
     *  this recorder's upload queue; best effort, off this thread. */
    fun report(device: String, hw: Map<String, Any?>) = Thread {
        val (account, gen) = synchronized(changes) { Pair(target, sessionGen) }
        if (account == null) return@Thread
        try { post(account, gen, "/api/device-status?device=${enc(device)}", statusPayload(device, hw).toString().toByteArray(), "application/json") } catch (_: Exception) {}
    }.start()

    internal fun statusPayload(device: String, hw: Map<String, Any?>, phone: Map<String, Any?> = phoneInfoProvider()): org.json.JSONObject {
        val cu = CaptureUploadStore.statusReport(prefs, RecorderService.activeMicCapture())
        return org.json.JSONObject(hw + phone + queued(device) + ("capture_upload" to cu))
    }

    /** `device`'s pieces waiting (how many, KB, the oldest's age in s) and how uploads go: failures in a row, s since the
     *  last one the server took (null: none since the app started). */
    fun queued(device: String, now: Long = System.currentTimeMillis()): Map<String, Any?> {
        val q = queue(dir).filter { deviceOf(it).ifEmpty { this.device } == device }
        return mapOf("queue_n" to q.size, "queue_kb" to q.sumOf { it.length() } / 1024, "queue_age_s" to q.firstOrNull()?.let { (now - startMs(it)) / 1000 },
                     "upload_fails" to fails, "upload_ok_s" to okAt.takeIf { it > 0 }?.let { (now - it) / 1000 })
    }

    /** GET /api/coverage (BeanSync.cover()): the device's first bind and the spans [from, to) of it the server has; null
     *  unless the server answered it (offline, an older server's 404). */
    fun coverage(d: String, since: Long, until: Long): Pair<Long, List<LongArray>>? {
        val (account, gen) = synchronized(changes) { Pair(target, sessionGen) }
        if (account == null) return null
        return try {
            val c = URL("${account.server}/api/coverage?device=${enc(d)}&since=$since&until=$until").openConnection() as HttpURLConnection
            c.connectTimeout = 10_000; c.readTimeout = 10_000
            c.setRequestProperty("Authorization", "Bearer ${account.token}")
            if (c.responseCode != 200) { c.errorStream?.use { it.readBytes() }; null } else {
                val o = org.json.JSONObject(c.inputStream.use { String(it.readBytes()) })
                val s = o.getJSONArray("spans")
                if (!current(account, gen)) return null
                o.getLong("first_bind") to (0 until s.length()).map { s.getJSONArray(it).let { a -> longArrayOf(a.getLong(0), a.getLong(1)) } }
            }
        } catch (e: Exception) { null }
    }

    /** Tells the server device `d` stopped at `atMs`; true: it took it.
     *  Shares 401/403/4xx halt classification with chunk uploads so auth/forbidden/refused never spin in a 5s retry loop. */
    private fun end(atMs: Long, d: String, account: UploadTarget, gen: Long): Boolean {
        if (!current(account, gen)) return false
        var got: ByteArray? = null
        val code = try { post(account, gen, "/api/chunks/end?device=${enc(d)}&t=$atMs", ByteArray(0), null) { got = it } }
                   catch (e: Exception) {
                       Log.w("live-record", "end of $d not sent: ${e.message}")
                       synchronized(changes) { if (current(account, gen)) note = say("endFailed", "detail" to e.message) }
                       return false
                   }
        Log.i("live-record", "end of $d at $atMs: HTTP $code")
        val a = answer(code, got)
        return when (a) {
            Answer.OK -> synchronized(changes) {
                if (!current(account, gen)) return@synchronized false
                if (note?.get("code") == "endFailed") note = null
                true
            }
            Answer.AUTH, Answer.FORBIDDEN, Answer.REFUSED -> {
                applyHalt(account, gen, a, code, d)
                false
            }
            else -> {
                synchronized(changes) { if (current(account, gen)) note = say("endFailed", "detail" to "HTTP $code") }
                false
            }
        }
    }

    /** A recording's end (`end:<device of its pieces>`: a stop on the phone, or BeanLink's bean that stopped): told once
     *  none of its pieces is left, again until the server takes it (10-25: a bean's end never reached the server; it had
     *  one request, no retry, no log). */
    private fun ends(q: List<File>, scopePrefs: SharedPreferences, account: UploadTarget, gen: Long) {
        for (k in scopePrefs.all?.keys.orEmpty().filter { it.startsWith("end:") }) {
            if (!current(account, gen) || haltedAt > 0L) return
            val d = k.removePrefix("end:")
            val at = scopePrefs.getLong(k, 0)
            val left = q.filter { deviceOf(it) == d }.map(::startMs)
            when {
                left.any { it >= at } -> { endDue -= k; scopePrefs.edit().remove(k).apply() }  // recording again: it carries on the conversation, no end
                left.isNotEmpty() || System.currentTimeMillis() < (endDue[k] ?: 0) -> {}
                end(at, d.ifEmpty { device }, account, gen) -> { endDue -= k; if (scopePrefs.getLong(k, 0) == at) scopePrefs.edit().remove(k).apply() }
                haltedAt > 0L -> return  // 401/403/4xx halted uploads; stop retrying immediately
                else -> endDue[k] = System.currentTimeMillis() + 5000  // the pieces meanwhile go on
            }
        }
    }
    private val endDue = mutableMapOf<String, Long>()  // an end that failed: not tried again before (this thread only)

    /** The piece lengths in the server's answer to an upload (`slice`, shorter while the live page is open): the running
     *  slicer cuts with them and a restart reads them, as the app's "slices" call does. From here because the Dart side
     *  that asks /api/client-config does not run in the background or with the screen off. */
    private fun slices(reply: ByteArray) {
        val s = try { org.json.JSONObject(String(reply)).optJSONObject("slice") } catch (_: Exception) { null } ?: return
        watchedUntil = if (s.optBoolean("watched")) android.os.SystemClock.elapsedRealtime() + 60_000 else 0
        val fg = s.optInt("foreground"); val bg = s.optInt("background"); val off = s.optInt("screenOff")
        if (minOf(fg, bg, off) < 1) return
        RecorderService.updateSlices(fg, bg, off)
        if (prefs.getInt("foreground", 0) == fg && prefs.getInt("background", 0) == bg && prefs.getInt("screenOff", 0) == off) return
        prefs.edit().putInt("foreground", fg).putInt("background", bg).putInt("screenOff", off).apply()  // on a change only: an answer a second
        Log.i("live-record", "slices from the server: fg=$fg bg=$bg off=$off")
    }

    /** Independently parses `capture_upload` from the upload's HTTP 200 JSON (works in background/screen-off
     *  without Dart or `slice` succeeding). Missing/null/empty restores built-in defaults. */
    private fun captureUpload(reply: ByteArray, reqToken: CaptureUploadStore.RequestToken) {
        val root = try { org.json.JSONObject(String(reply)) } catch (_: Exception) { return }
        val cu = root.optJSONObject("capture_upload")
        val (_, changed) = CaptureUploadStore.applySnapshotResult(prefs, cu, token = reqToken)
        if (changed && RecorderService.activeMicCapture() != null) {
            report(device, emptyMap())
        }
    }

    /** The device's conversation in the answer (`talk`, SU-776 / SU-1772), plus upload-response live-summary fallback. */
    internal fun applyTalkResponse(parsed: org.json.JSONObject?, polledGlance: Boolean, nowMs: Long = System.currentTimeMillis()) {
        val nowSec = nowMs / 1000L
        if (!RecorderService.glance) {
            RecorderService.talk = parsed
            RecorderService.talkAt = nowMs
            return
        }
        if (parsed == null) {
            RecorderService.talk = null
            RecorderService.talkAt = 0L
            if (polledGlance) LiveSummaryStore.clearTalkSynced()
            RecorderService.refreshLiveSummary()
            return
        }
        val payload = LiveSummaryPayload.fromTalkJson(parsed, nowSec, nowMs)
        if (payload == null) {
            RecorderService.talk = null
            RecorderService.talkAt = 0L
            if (polledGlance) LiveSummaryStore.clearTalkSynced()
        } else if (!LiveSummaryStore.allowsTalkPayload(payload, nowSec)) {
            // P2-1: Reject stale going/pending/done Source.TALK responses predating this session's
            // cross-conversation dismiss high-water mark before writing into RecorderService.talk.
            if (polledGlance) LiveSummaryStore.clearTalkSynced()
        } else {
            RecorderService.talk = parsed
            RecorderService.talkAt = nowMs
            if (!payload.going && !payload.pendingSummary) {
                LiveSummaryStore.applyActive(payload, nowSec, source = LiveSummaryStore.Source.TALK)
            }
        }
        RecorderService.refreshLiveSummary()
    }

    private fun talk(reply: ByteArray, polledGlance: Boolean = false) {
        val parsed = try { org.json.JSONObject(String(reply)).optJSONObject("talk") } catch (_: Exception) { null }
        applyTalkResponse(parsed, polledGlance)
    }

    private fun keep(f: File, ack: Long) {
        if (archive == null) { f.delete(); return }
        val days = prefs.getInt(RecordingCopies.DAYS, RecordingCopies.FOREVER)
        try {
            RecordingCopies.acknowledged(f, archive, days, ack) {
                RecordingCopies.export(checkNotNull(resolver), checkNotNull(prefs.getString(RecordingCopies.TREE, null)), it)
            }
        } catch (e: Exception) {
            note = say("archiveFailed", "detail" to e.javaClass.simpleName)
            if (f.exists()) throw e // even the same-volume fallback failed: leave queued and back off
        }
    }

    /** `reply` gets the body of the answer, whatever its code. */
    private fun post(
        account: UploadTarget,
        gen: Long,
        url: String,
        body: ByteArray,
        type: String?,
        connectTimeoutMs: Int? = null,
        readTimeoutMs: Int? = null,
        reply: (ByteArray) -> Unit = {},
    ): Int {
        if (!current(account, gen)) throw java.io.InterruptedIOException("Upload session changed")
        val cfg = if (connectTimeoutMs == null || readTimeoutMs == null) CaptureUploadStore.effective(prefs) else null
        val c = URL(account.server + url).openConnection() as HttpURLConnection
        c.requestMethod = "POST"
        c.connectTimeout = connectTimeoutMs ?: cfg!!.connectTimeoutMs
        c.readTimeout = readTimeoutMs ?: cfg!!.readTimeoutMs
        c.doOutput = true
        c.setRequestProperty("Authorization", "Bearer ${account.token}")
        if (type != null) c.setRequestProperty("Content-Type", type)
        c.outputStream.use { it.write(body) }
        val code = c.responseCode
        val got = (if (code < 400) c.inputStream else c.errorStream)?.use { it.readBytes() }  // read to the end: the connection is reused
        if (got != null) reply(got)
        return code
    }

    private fun enc(s: String) = URLEncoder.encode(s, "UTF-8")
}
