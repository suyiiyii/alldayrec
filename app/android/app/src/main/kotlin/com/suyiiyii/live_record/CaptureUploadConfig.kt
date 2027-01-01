package com.suyiiyii.live_record

import android.content.SharedPreferences
import org.json.JSONObject
import java.math.BigInteger
import kotlin.math.abs
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.tanh

/** Capture parameters snapshotted when a phone-microphone recording starts (never changed mid-recording). */
data class ActiveCaptureParams(
    val phoneGainDb: Int,
    val androidAudioSource: String,
    val opusBitrateBps: Int,
)

/** Normalized Android recording, upload, bean fast-transfer, and reminder parameters (PROTOCOLS.md §2.7). */
data class CaptureUploadConfig(
    val batchMax: Int = 30,
    val batchGapMs: Int = 1500,
    val connectTimeoutS: Int = 15,
    val readTimeoutS: Int = 60,
    val retryMinS: Int = 5,
    val retryMaxS: Int = 30,
    val refusedCooldownS: Int = 1800,
    val phoneGainDb: Int = 0,
    val androidAudioSource: String = "MIC",
    val opusBitrateBps: Int = 24000,
    val beanJoinTimeoutS: Int = 120,
    val beanJoinLateS: Int = 30,
    val beanJoinReopens: Int = 3,
    val beanReopens: Int = 8,
    val beanFileRetries: Int = 3,
    val beanDayTries: Int = 10,
    val beanPacketGapMs: Int = 0,
    val beanFileGapMs: Int = 200,
    val lowBatteryPct: Int = 20,
    val pendingAgeS: Int = 120,
    val pendingAgeExplicit: Boolean = false,
    val recorderBacklogS: Int = 1800,
    val pauseS: Int = 300,
) {
    val widgetPendingAgeS: Int get() = if (pendingAgeExplicit) pendingAgeS else DEFAULT_WIDGET_PENDING_AGE_S
    val connectTimeoutMs: Int get() = connectTimeoutS * 1000
    val readTimeoutMs: Int get() = readTimeoutS * 1000
    val refusedCooldownMs: Long get() = refusedCooldownS * 1000L
    val beanHotspot: BeanHotspotConfig
        get() = BeanHotspotConfig(
            joinTimeoutMs = beanJoinTimeoutS * 1000L,
            restartAfterMs = beanJoinLateS * 1000L,
            maxRestarts = beanReopens,
            maxJoinRestarts = beanJoinReopens,
            fileRetries = beanFileRetries,
            dayTries = beanDayTries,
            packetGapMs = beanPacketGapMs,
            fileGapMs = beanFileGapMs.toLong(),
        )

    fun retryDelayMs(fails: Int): Long {
        val step = maxOf(1, fails).toLong()
        val maxS = maxOf(retryMaxS, retryMinS).toLong()
        return minOf(step * retryMinS.toLong(), maxS) * 1000L
    }

    fun notificationBacklogExceeded(ageMs: Long): Boolean =
        if (pendingAgeExplicit) ageMs >= pendingAgeS * 1000L else ageMs > 120_000L

    fun isDefault(): Boolean = this == DEFAULT

    /** Effective values reported in `POST /api/device-status` under `hw.capture_upload.effective`.
     *  `widget_pending_age_s` is placed inside `effective` on both platforms for consistency. */
    fun toEffectiveMap(activeCapture: ActiveCaptureParams? = null): Map<String, Any> = linkedMapOf(
        "batch_max" to batchMax,
        "batch_gap_ms" to batchGapMs,
        "connect_timeout_s" to connectTimeoutS,
        "read_timeout_s" to readTimeoutS,
        "retry_min_s" to retryMinS,
        "retry_max_s" to retryMaxS,
        "refused_cooldown_s" to refusedCooldownS,
        "phone_gain_db" to (activeCapture?.phoneGainDb ?: phoneGainDb),
        "android_audio_source" to (activeCapture?.androidAudioSource ?: androidAudioSource),
        "opus_bitrate_bps" to (activeCapture?.opusBitrateBps ?: opusBitrateBps),
        "bean_join_timeout_s" to beanJoinTimeoutS,
        "bean_join_late_s" to beanJoinLateS,
        "bean_join_reopens" to beanJoinReopens,
        "bean_reopens" to beanReopens,
        "bean_file_retries" to beanFileRetries,
        "bean_day_tries" to beanDayTries,
        "bean_packet_gap_ms" to beanPacketGapMs,
        "bean_file_gap_ms" to beanFileGapMs,
        "low_battery_pct" to lowBatteryPct,
        "pending_age_s" to pendingAgeS,
        "widget_pending_age_s" to widgetPendingAgeS,
        "recorder_backlog_s" to recorderBacklogS,
        "pause_s" to pauseS,
    )

    fun toStorageJson(): JSONObject = JSONObject(toEffectiveMap(null)).apply {
        put("_pending_age_explicit", pendingAgeExplicit)
    }

    /** Canonical signature for fallback deduplication and persistence across restarts. */
    fun signature(): String = toEffectiveMap(null).entries
        .sortedBy { it.key }
        .joinToString("|") { "${it.key}=${it.value}" } + "|explicit=$pendingAgeExplicit"

    companion object {
        const val DEFAULT_WIDGET_PENDING_AGE_S = 600
        val VALID_AUDIO_SOURCES = setOf("MIC", "VOICE_RECOGNITION", "UNPROCESSED")
        val DEFAULT = CaptureUploadConfig()

        /** Strict JSON integer parser: rejects booleans, floats, strings, null, and clamps before Int conversion. */
        internal fun clampStrictInt(raw: Any?, min: Int, max: Int): Int? = when (raw) {
            is Int -> raw.coerceIn(min, max)
            is Long -> raw.coerceIn(min.toLong(), max.toLong()).toInt()
            is BigInteger -> raw.coerceIn(BigInteger.valueOf(min.toLong()), BigInteger.valueOf(max.toLong())).toInt()
            else -> null
        }

        private fun normalize(lookup: (String) -> Any?, explicitPendingFlag: Boolean? = null): CaptureUploadConfig {
            val batchMax = clampStrictInt(lookup("batch_max"), 1, 60) ?: DEFAULT.batchMax
            val batchGapMs = clampStrictInt(lookup("batch_gap_ms"), 1, 3000) ?: DEFAULT.batchGapMs
            val connectTimeoutS = clampStrictInt(lookup("connect_timeout_s"), 3, 60) ?: DEFAULT.connectTimeoutS
            val readTimeoutS = clampStrictInt(lookup("read_timeout_s"), 5, 180) ?: DEFAULT.readTimeoutS
            val retryMinS = clampStrictInt(lookup("retry_min_s"), 1, 30) ?: DEFAULT.retryMinS
            val retryMaxRaw = clampStrictInt(lookup("retry_max_s"), 5, 300) ?: DEFAULT.retryMaxS
            val retryMaxS = maxOf(retryMaxRaw, retryMinS)
            val refusedCooldownS = clampStrictInt(lookup("refused_cooldown_s"), 30, 86400) ?: DEFAULT.refusedCooldownS
            val phoneGainDb = clampStrictInt(lookup("phone_gain_db"), -12, 12) ?: DEFAULT.phoneGainDb
            val rawSource = lookup("android_audio_source")
            val androidAudioSource = if (rawSource is String && rawSource in VALID_AUDIO_SOURCES) rawSource else DEFAULT.androidAudioSource
            val opusBitrateBps = clampStrictInt(lookup("opus_bitrate_bps"), 12000, 64000) ?: DEFAULT.opusBitrateBps
            val beanJoinTimeoutS = clampStrictInt(lookup("bean_join_timeout_s"), 15, 240) ?: DEFAULT.beanJoinTimeoutS
            val beanJoinLateRaw = clampStrictInt(lookup("bean_join_late_s"), 5, 120) ?: DEFAULT.beanJoinLateS
            val beanJoinLateS = minOf(beanJoinLateRaw, beanJoinTimeoutS)
            val beanJoinReopens = clampStrictInt(lookup("bean_join_reopens"), 0, 8) ?: DEFAULT.beanJoinReopens
            val beanReopens = clampStrictInt(lookup("bean_reopens"), 0, 16) ?: DEFAULT.beanReopens
            val beanFileRetries = clampStrictInt(lookup("bean_file_retries"), 0, 10) ?: DEFAULT.beanFileRetries
            val beanDayTries = clampStrictInt(lookup("bean_day_tries"), 1, 30) ?: DEFAULT.beanDayTries
            val beanPacketGapMs = clampStrictInt(lookup("bean_packet_gap_ms"), 0, 200) ?: DEFAULT.beanPacketGapMs
            val beanFileGapMs = clampStrictInt(lookup("bean_file_gap_ms"), 0, 2000) ?: DEFAULT.beanFileGapMs
            val lowBatteryPct = clampStrictInt(lookup("low_battery_pct"), 1, 100) ?: DEFAULT.lowBatteryPct
            val parsedPending = clampStrictInt(lookup("pending_age_s"), 30, 86400)
            val pendingAgeExplicit = explicitPendingFlag ?: (parsedPending != null)
            val pendingAgeS = parsedPending ?: DEFAULT.pendingAgeS
            val recorderBacklogS = clampStrictInt(lookup("recorder_backlog_s"), 60, 86400) ?: DEFAULT.recorderBacklogS
            val pauseS = clampStrictInt(lookup("pause_s"), 1, 86400) ?: DEFAULT.pauseS
            return CaptureUploadConfig(
                batchMax = batchMax,
                batchGapMs = batchGapMs,
                connectTimeoutS = connectTimeoutS,
                readTimeoutS = readTimeoutS,
                retryMinS = retryMinS,
                retryMaxS = retryMaxS,
                refusedCooldownS = refusedCooldownS,
                phoneGainDb = phoneGainDb,
                androidAudioSource = androidAudioSource,
                opusBitrateBps = opusBitrateBps,
                beanJoinTimeoutS = beanJoinTimeoutS,
                beanJoinLateS = beanJoinLateS,
                beanJoinReopens = beanJoinReopens,
                beanReopens = beanReopens,
                beanFileRetries = beanFileRetries,
                beanDayTries = beanDayTries,
                beanPacketGapMs = beanPacketGapMs,
                beanFileGapMs = beanFileGapMs,
                lowBatteryPct = lowBatteryPct,
                pendingAgeS = pendingAgeS,
                pendingAgeExplicit = pendingAgeExplicit,
                recorderBacklogS = recorderBacklogS,
                pauseS = pauseS,
            )
        }

        /** Network parser: ignores internal storage-only keys such as `_pending_age_explicit`. */
        fun parse(raw: JSONObject?): CaptureUploadConfig {
            if (raw == null) return DEFAULT
            return normalize({ k -> if (raw.has(k)) raw.opt(k) else null }, null)
        }

        /** Local storage parser for persisted SharedPreferences JSON only. */
        internal fun parseStored(raw: JSONObject?): CaptureUploadConfig {
            if (raw == null) return DEFAULT
            val storedExplicit = if (raw.has("_pending_age_explicit")) raw.optBoolean("_pending_age_explicit", false) else null
            return normalize({ k -> if (raw.has(k)) raw.opt(k) else null }, storedExplicit)
        }

        fun parseMap(raw: Map<*, *>?): CaptureUploadConfig {
            if (raw == null) return DEFAULT
            return normalize({ k -> raw[k] })
        }
    }
}

/** Per-account persistence, stale-response gating, and 3-failure auto-fallback state machine for `capture_upload`. */
object CaptureUploadStore {
    const val FALLBACK_THRESHOLD = 3
    private const val KEY_SERVER_JSON = "cu_server_json"
    private const val KEY_SERVER_SIG = "cu_server_sig"
    private const val KEY_DISABLED_SIG = "cu_disabled_sig"
    private const val KEY_FALLBACK = "cu_fallback"
    private const val KEY_FAILS = "cu_consecutive_fails"
    private const val SOFT_KNEE = 0.9f

    data class Snapshot(
        val config: CaptureUploadConfig,
        val signature: String,
        val sessionGen: Long,
    )

    data class RequestToken(
        val sessionGen: Long,
        val startedAtMs: Long,
        val seq: Long,
    )

    private val lock = Any()
    private var sessionGen: Long = 0L
    private var requestSeq: Long = 0L
    private var lastAdoptedRequestMs: Long = 0L
    private var lastAdoptedRequestSeq: Long = 0L

    fun resetSession() = synchronized(lock) {
        sessionGen++
        lastAdoptedRequestMs = 0L
        lastAdoptedRequestSeq = 0L
    }

    fun clear(prefs: SharedPreferences?) {
        synchronized(lock) {
            sessionGen++
            lastAdoptedRequestMs = 0L
            lastAdoptedRequestSeq = 0L
            if (prefs == null) return
            runCatching {
                prefs.edit()
                    ?.remove(KEY_SERVER_JSON)
                    ?.remove(KEY_SERVER_SIG)
                    ?.remove(KEY_DISABLED_SIG)
                    ?.remove(KEY_FALLBACK)
                    ?.remove(KEY_FAILS)
                    ?.commit()
            }
        }
    }

    fun beginRequest(startedAtMs: Long = System.currentTimeMillis()): RequestToken = synchronized(lock) {
        requestSeq++
        RequestToken(sessionGen = sessionGen, startedAtMs = startedAtMs, seq = requestSeq)
    }

    fun snapshot(prefs: SharedPreferences?): Snapshot = synchronized(lock) {
        val cfg = effectiveLocked(prefs)
        val sig = if (cfg.isDefault()) cfg.signature()
        else runCatching { prefs?.getString(KEY_SERVER_SIG, null) }.getOrNull() ?: cfg.signature()
        Snapshot(config = cfg, signature = sig, sessionGen = sessionGen)
    }

    fun effective(prefs: SharedPreferences?): CaptureUploadConfig = synchronized(lock) {
        effectiveLocked(prefs)
    }

    fun isFallback(prefs: SharedPreferences?): Boolean = synchronized(lock) {
        isFallbackLocked(prefs)
    }

    private fun isFallbackLocked(prefs: SharedPreferences?): Boolean {
        if (prefs == null) return false
        return runCatching {
            val fb = prefs.getBoolean(KEY_FALLBACK, false)
            val disabled = prefs.getString(KEY_DISABLED_SIG, null)
            fb && !disabled.isNullOrEmpty()
        }.getOrDefault(false)
    }

    private fun effectiveLocked(prefs: SharedPreferences?): CaptureUploadConfig {
        if (prefs == null) return CaptureUploadConfig.DEFAULT
        return runCatching {
            if (isFallbackLocked(prefs)) return CaptureUploadConfig.DEFAULT
            val sig = prefs.getString(KEY_SERVER_SIG, null) ?: return CaptureUploadConfig.DEFAULT
            val disabled = prefs.getString(KEY_DISABLED_SIG, null)
            if (sig == disabled) return CaptureUploadConfig.DEFAULT
            val raw = prefs.getString(KEY_SERVER_JSON, null) ?: return CaptureUploadConfig.DEFAULT
            CaptureUploadConfig.parseStored(JSONObject(raw))
        }.getOrDefault(CaptureUploadConfig.DEFAULT)
    }

    fun applySnapshot(prefs: SharedPreferences?, raw: JSONObject?, requestStartedAtMs: Long = 0L, token: RequestToken? = null): CaptureUploadConfig =
        applyCandidate(prefs, CaptureUploadConfig.parse(raw), requestStartedAtMs, token).first

    fun applySnapshotResult(prefs: SharedPreferences?, raw: JSONObject?, requestStartedAtMs: Long = 0L, token: RequestToken? = null): Pair<CaptureUploadConfig, Boolean> =
        applyCandidate(prefs, CaptureUploadConfig.parse(raw), requestStartedAtMs, token)

    fun applySnapshotMap(prefs: SharedPreferences?, raw: Map<*, *>?, requestStartedAtMs: Long = 0L, token: RequestToken? = null): CaptureUploadConfig =
        applyCandidate(prefs, CaptureUploadConfig.parseMap(raw), requestStartedAtMs, token).first

    fun applySnapshotMapResult(prefs: SharedPreferences?, raw: Map<*, *>?, requestStartedAtMs: Long = 0L, token: RequestToken? = null): Pair<CaptureUploadConfig, Boolean> =
        applyCandidate(prefs, CaptureUploadConfig.parseMap(raw), requestStartedAtMs, token)

    private fun applyCandidate(
        prefs: SharedPreferences?,
        candidate: CaptureUploadConfig,
        requestStartedAtMs: Long,
        token: RequestToken?,
    ): Pair<CaptureUploadConfig, Boolean> = synchronized(lock) {
        if (prefs == null) return CaptureUploadConfig.DEFAULT to false
        if (token != null && token.sessionGen != sessionGen) {
            return effectiveLocked(prefs) to false
        }
        val reqMs = token?.startedAtMs ?: requestStartedAtMs
        if (reqMs > 0L) {
            val staleSameMs = reqMs == lastAdoptedRequestMs && (
                (token != null && token.seq < lastAdoptedRequestSeq) ||
                (token == null && lastAdoptedRequestSeq > 0L)
            )
            if (reqMs < lastAdoptedRequestMs || staleSameMs) {
                return effectiveLocked(prefs) to false
            }
            if (reqMs > lastAdoptedRequestMs) {
                lastAdoptedRequestMs = reqMs
                lastAdoptedRequestSeq = token?.seq ?: 0L
            } else if (token != null && token.seq > lastAdoptedRequestSeq) {
                lastAdoptedRequestSeq = token.seq
            }
        }
        val beforeEffective = effectiveLocked(prefs)
        val beforeFallback = isFallbackLocked(prefs)
        val sig = candidate.signature()
        val prevSig = runCatching { prefs.getString(KEY_SERVER_SIG, null) }.getOrNull()
        val disabledSig = runCatching { prefs.getString(KEY_DISABLED_SIG, null) }.getOrNull()

        if (candidate.isDefault()) {
            // Server withdrew capture_upload or returned built-in defaults: lift any fallback and reset.
            val hadState = prevSig != null || disabledSig != null ||
                beforeFallback || runCatching { prefs.getInt(KEY_FAILS, 0) }.getOrDefault(0) != 0
            if (hadState) {
                runCatching {
                    prefs.edit()
                        ?.remove(KEY_SERVER_JSON)
                        ?.remove(KEY_SERVER_SIG)
                        ?.remove(KEY_DISABLED_SIG)
                        ?.remove(KEY_FALLBACK)
                        ?.remove(KEY_FAILS)
                        ?.commit()
                }
            }
            val changed = beforeEffective != CaptureUploadConfig.DEFAULT || beforeFallback
            return CaptureUploadConfig.DEFAULT to changed
        }

        if (disabledSig != null && sig == disabledSig) {
            // Same bad combination re-sent via /api/client-config or /api/chunks: stay in fallback.
            runCatching {
                prefs.edit()
                    ?.putString(KEY_SERVER_JSON, candidate.toStorageJson().toString())
                    ?.putString(KEY_SERVER_SIG, sig)
                    ?.putBoolean(KEY_FALLBACK, true)
                    ?.putInt(KEY_FAILS, 0)
                    ?.commit()
            }
            return CaptureUploadConfig.DEFAULT to (!beforeFallback || beforeEffective != CaptureUploadConfig.DEFAULT)
        }

        if (sig == prevSig && !beforeFallback) {
            return candidate to false
        }

        // New valid non-default combination: lift previous fallback and reset consecutive failure count.
        runCatching {
            prefs.edit()
                ?.putString(KEY_SERVER_JSON, candidate.toStorageJson().toString())
                ?.putString(KEY_SERVER_SIG, sig)
                ?.remove(KEY_DISABLED_SIG)
                ?.putBoolean(KEY_FALLBACK, false)
                ?.putInt(KEY_FAILS, 0)
                ?.commit()
        }
        val changed = beforeEffective != candidate || beforeFallback
        return candidate to changed
    }

    /** Records a retryable `/api/chunks` failure for the exact snapshotted session & config signature.
     *  Returns true when this failure triggers auto-fallback. */
    fun onUploadRetryableFailure(
        prefs: SharedPreferences?,
        reason: String,
        expectedSessionGen: Long? = null,
        expectedSignature: String? = null,
        onFallback: ((failures: Int, reason: String) -> Unit)? = null,
    ): Boolean {
        var triggered = false
        synchronized(lock) {
            if (prefs == null || isFallbackLocked(prefs)) return false
            if (expectedSessionGen != null && expectedSessionGen != sessionGen) return false
            val active = effectiveLocked(prefs)
            if (active.isDefault()) return false
            val activeSig = runCatching { prefs.getString(KEY_SERVER_SIG, null) }.getOrNull() ?: active.signature()
            if (expectedSignature != null && activeSig != expectedSignature) return false
            val nextFails = runCatching { prefs.getInt(KEY_FAILS, 0) }.getOrDefault(0) + 1
            if (nextFails >= FALLBACK_THRESHOLD) {
                runCatching {
                    prefs.edit()
                        ?.putString(KEY_DISABLED_SIG, activeSig)
                        ?.putBoolean(KEY_FALLBACK, true)
                        ?.putInt(KEY_FAILS, 0)
                        ?.commit()
                }
                triggered = true
            } else {
                runCatching {
                    prefs.edit()?.putInt(KEY_FAILS, nextFails)?.apply()
                }
            }
        }
        if (triggered) onFallback?.invoke(FALLBACK_THRESHOLD, reason)
        return triggered
    }

    /** Resets consecutive retryable failure count on 200 OK or any non-retryable 4xx outcome. */
    fun onUploadNonRetryableOutcome(
        prefs: SharedPreferences?,
        expectedSessionGen: Long? = null,
        expectedSignature: String? = null,
    ) {
        synchronized(lock) {
            if (prefs == null) return
            if (expectedSessionGen != null && expectedSessionGen != sessionGen) return
            if (expectedSignature != null) {
                val activeSig = runCatching { prefs.getString(KEY_SERVER_SIG, null) }.getOrNull()
                if (activeSig != expectedSignature) return
            }
            val prev = runCatching { prefs.getInt(KEY_FAILS, 0) }.getOrDefault(0)
            if (prev != 0) {
                runCatching { prefs.edit()?.putInt(KEY_FAILS, 0)?.apply() }
            }
        }
    }

    fun statusReport(prefs: SharedPreferences?, activeCapture: ActiveCaptureParams? = null): Map<String, Any> =
        synchronized(lock) {
            mapOf(
                "effective" to effectiveLocked(prefs).toEffectiveMap(activeCapture),
                "fallback" to isFallbackLocked(prefs),
            )
        }

    /** Applies software gain (`phone_gain_db`) in-place to 16-bit signed little-endian PCM samples with the
     *  same 0.9 tanh soft-limiter knee used on iOS (`Capture.louder`). No-op when `gainDb == 0`. */
    fun applyPcmGain(pcm: ByteArray, length: Int, gainDb: Int) {
        if (gainDb == 0) return
        val gain = 10.0.pow(gainDb / 20.0).toFloat()
        val end = minOf(length, pcm.size) and -2
        var i = 0
        while (i < end) {
            val lo = pcm[i].toInt() and 0xff
            val hi = pcm[i + 1].toInt() shl 8
            val sample = (hi or lo).toShort().toFloat() / 32768f
            val y = sample * gain
            val a = abs(y)
            val limited = if (a <= SOFT_KNEE) y
            else (if (y < 0f) -1f else 1f) * (SOFT_KNEE + (1f - SOFT_KNEE) * tanh(((a - SOFT_KNEE) / (1f - SOFT_KNEE)).toDouble()).toFloat())
            val out = (limited * 32767f).roundToInt().coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt())
            pcm[i] = (out and 0xff).toByte()
            pcm[i + 1] = ((out ushr 8) and 0xff).toByte()
            i += 2
        }
    }
}
