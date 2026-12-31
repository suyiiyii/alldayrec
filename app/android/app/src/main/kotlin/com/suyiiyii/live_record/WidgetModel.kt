package com.suyiiyii.live_record

import android.content.Context
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject

/** Recording state rendered by Small / Medium / Large Android AppWidgets. */
enum class WidgetRecordingState(val wire: String) {
    RECORDING("recording"),
    PAUSED("paused"),
    IDLE("idle"),
    DISCONNECTED("disconnected"),
    STOPPED("stopped"),
    SIGNED_OUT("signedOut");

    companion object {
        fun parse(raw: String?): WidgetRecordingState =
            entries.firstOrNull { it.wire == raw } ?: SIGNED_OUT
    }
}

enum class WidgetSize { SMALL, MEDIUM, LARGE }

/** Abnormal-only alert: null when battery and upload/sync backlog are normal. */
sealed class WidgetAnomaly {
    data class LowBattery(val percent: Int) : WidgetAnomaly()
    data object ChargeAnomaly : WidgetAnomaly()
    data object UploadBlocked : WidgetAnomaly()
    data object UploadFailing : WidgetAnomaly()
    data class RecorderBacklog(val minutes: Int) : WidgetAnomaly()
    data class PhoneBacklog(val pieces: Int, val minutes: Int) : WidgetAnomaly()
}

/** One conversation entry carried in the canonical `v: 1` widget snapshot. */
data class WidgetConversation(
    val id: String,
    val title: String,
    val summary: String = "",
    val speakers: List<String> = emptyList(),
    val speakerCount: Int = speakers.size,
    val updatedAtMs: Long = 0L,
    val ongoing: Boolean = false,
) {
    val effectiveTitle: String? get() = WidgetSnapshot.cleanText(title)
    val effectiveSummary: String? get() = WidgetSnapshot.cleanText(summary)
    val effectiveSpeakers: List<String>
        get() = speakers.map { it.trim() }.filter { it.isNotEmpty() && it != "S?" }.distinct()
    val effectiveSpeakerCount: Int
        get() = maxOf(speakerCount, effectiveSpeakers.size)

    val deepLink: String
        get() = if (isValidConversationId(id)) "alldayrec://conversation/${id.trim()}" else "alldayrec://live"

    fun toJson(): JSONObject = JSONObject().apply {
        put("id", id)
        put("title", title)
        put("summary", summary)
        put("speakers", JSONArray(effectiveSpeakers))
        put("speakerCount", effectiveSpeakerCount)
        put("updatedAtMs", updatedAtMs)
        put("ongoing", ongoing)
    }

    companion object {
        private val safeId = Regex("^[A-Za-z0-9._-]+$")

        fun isValidConversationId(raw: String?): Boolean {
            val s = raw?.trim().orEmpty()
            return s.isNotEmpty() && s != "." && s != ".." && safeId.matches(s)
        }

        fun fromJson(obj: JSONObject?): WidgetConversation? {
            if (obj == null) return null
            val title = WidgetSnapshot.cleanText(obj.optString("title", "")).orEmpty()
            val summary = WidgetSnapshot.cleanText(obj.optString("summary", "")).orEmpty()
            if (title.isEmpty() && summary.isEmpty()) return null
            val id = obj.optString("id", "").trim().takeIf { isValidConversationId(it) }.orEmpty()
            val arr = obj.optJSONArray("speakers")
            val speakers = buildList {
                if (arr != null) {
                    for (i in 0 until arr.length()) {
                        val s = arr.optString(i, "").trim()
                        if (s.isNotEmpty() && s != "S?" && s !in this) add(s)
                    }
                }
            }
            val count = maxOf(obj.optInt("speakerCount", speakers.size), speakers.size)
            return WidgetConversation(
                id = id,
                title = title,
                summary = summary,
                speakers = speakers,
                speakerCount = count,
                updatedAtMs = obj.optLong("updatedAtMs", 0L),
                ongoing = obj.optBoolean("ongoing", false),
            )
        }
    }
}

/** Canonical `v: 1` widget snapshot shared identically with Dart and iOS WidgetKit. */
data class WidgetSnapshot(
    val v: Int = SCHEMA_VERSION,
    val signedIn: Boolean,
    val updatedAtMs: Long = 0L,
    val recordingState: WidgetRecordingState,
    val source: String = "mic",
    val deviceKind: String = "mic",
    val deviceName: String? = null,
    val connected: Boolean = false,
    val todaySeconds: Int = 0,
    val lowBattery: Boolean = false,
    val batteryPercent: Int? = null,
    val chargeAnomaly: Boolean = false,
    val backlogSevere: Boolean = false,
    val backlogCode: String? = null,
    val backlogMinutes: Int = 0,
    val backlogPieces: Int = 0,
    val actionFeedback: String? = null,
    val actionFeedbackAtMs: Long = 0L,
    val current: WidgetConversation? = null,
    val recent: List<WidgetConversation> = emptyList(),
) {
    /** Highest-priority anomaly to display, or null when everything is normal (hidden when normal). */
    val anomaly: WidgetAnomaly?
        get() {
            if (!signedIn) return null
            if (backlogSevere) {
                return when (backlogCode) {
                    "uploadBlocked" -> WidgetAnomaly.UploadBlocked
                    "uploadFailing" -> WidgetAnomaly.UploadFailing
                    "phoneBacklog" -> WidgetAnomaly.PhoneBacklog(backlogPieces, backlogMinutes)
                    else -> WidgetAnomaly.RecorderBacklog(backlogMinutes)
                }
            }
            if (lowBattery && batteryPercent != null) return WidgetAnomaly.LowBattery(batteryPercent)
            if (chargeAnomaly) return WidgetAnomaly.ChargeAnomaly
            return null
        }

    val hasAnomaly: Boolean get() = anomaly != null
    val isActivelyRecording: Boolean get() = recordingState == WidgetRecordingState.RECORDING

    fun activeFeedback(nowMs: Long): String? {
        val msg = cleanText(actionFeedback) ?: return null
        if (actionFeedbackAtMs > 0L && nowMs - actionFeedbackAtMs > FEEDBACK_TTL_MS) return null
        return msg
    }

    fun toJson(): JSONObject = JSONObject().apply {
        put("v", v)
        put("signedIn", signedIn)
        put("updatedAtMs", updatedAtMs)
        put("recordingState", recordingState.wire)
        put("source", source)
        put("deviceKind", deviceKind)
        put("deviceName", deviceName ?: JSONObject.NULL)
        put("connected", connected)
        put("todaySeconds", maxOf(0, todaySeconds))
        put("lowBattery", lowBattery)
        put("batteryPercent", batteryPercent ?: JSONObject.NULL)
        put("chargeAnomaly", chargeAnomaly)
        put("backlogSevere", backlogSevere)
        put("backlogCode", backlogCode ?: JSONObject.NULL)
        put("backlogMinutes", maxOf(0, backlogMinutes))
        put("backlogPieces", maxOf(0, backlogPieces))
        put("actionFeedback", actionFeedback ?: JSONObject.NULL)
        put("actionFeedbackAtMs", actionFeedbackAtMs)
        put("current", current?.toJson() ?: JSONObject.NULL)
        put("recent", JSONArray().apply { recent.take(MAX_RECENT).forEach { put(it.toJson()) } })
    }

    fun encode(): String = toJson().toString()

    companion object {
        const val SCHEMA_VERSION = 1
        const val MAX_RECENT = 5
        const val FEEDBACK_TTL_MS = 30_000L

        private val whitespace = Regex("\\s+")
        private val shellTexts = setOf("无", "暂无", "无内容", "无摘要", "none", "n/a", "null", "empty")

        fun cleanText(raw: String?): String? {
            val cleaned = raw?.replace(whitespace, " ")?.trim().orEmpty()
            if (cleaned.isEmpty()) return null
            if (cleaned.lowercase(Locale.ROOT) in shellTexts) return null
            if (cleaned.none { Character.isLetterOrDigit(it) }) return null
            return cleaned
        }

        /** Empty signed-out snapshot with zero residual conversation titles, summaries, or account info. */
        fun signedOut(updatedAtMs: Long = 0L): WidgetSnapshot = WidgetSnapshot(
            signedIn = false,
            updatedAtMs = updatedAtMs,
            recordingState = WidgetRecordingState.SIGNED_OUT,
            source = "mic",
            deviceKind = "mic",
            deviceName = null,
            connected = false,
            todaySeconds = 0,
            lowBattery = false,
            batteryPercent = null,
            chargeAnomaly = false,
            backlogSevere = false,
            backlogCode = null,
            backlogMinutes = 0,
            backlogPieces = 0,
            actionFeedback = null,
            actionFeedbackAtMs = 0L,
            current = null,
            recent = emptyList(),
        )

        fun decode(raw: String?): WidgetSnapshot? {
            if (raw.isNullOrBlank()) return null
            return runCatching {
                val obj = JSONObject(raw)
                val signedIn = obj.optBoolean("signedIn", false)
                val updatedAtMs = obj.optLong("updatedAtMs", 0L)
                if (!signedIn) return signedOut(updatedAtMs)
                val source = if (obj.optString("source") == "ble") "ble" else "mic"
                val rawKind = obj.optString("deviceKind", "")
                val deviceKind = if (rawKind in setOf("mic", "lr", "bean")) rawKind else if (source == "ble") "lr" else "mic"
                val recentArr = obj.optJSONArray("recent")
                val recent = buildList {
                    if (recentArr != null) {
                        for (i in 0 until minOf(recentArr.length(), MAX_RECENT)) {
                            WidgetConversation.fromJson(recentArr.optJSONObject(i))?.let(::add)
                        }
                    }
                }
                val current = WidgetConversation.fromJson(obj.optJSONObject("current")) ?: recent.firstOrNull()
                val rawBatt = if (obj.isNull("batteryPercent")) null else obj.optInt("batteryPercent", -1).takeIf { it >= 0 }
                WidgetSnapshot(
                    v = obj.optInt("v", SCHEMA_VERSION),
                    signedIn = true,
                    updatedAtMs = updatedAtMs,
                    recordingState = WidgetRecordingState.parse(obj.optString("recordingState")),
                    source = source,
                    deviceKind = deviceKind,
                    deviceName = obj.optString("deviceName", "").takeIf { !obj.isNull("deviceName") && it.isNotBlank() },
                    connected = obj.optBoolean("connected", false),
                    todaySeconds = maxOf(0, obj.optInt("todaySeconds", 0)),
                    lowBattery = obj.optBoolean("lowBattery", false),
                    batteryPercent = rawBatt,
                    chargeAnomaly = obj.optBoolean("chargeAnomaly", false),
                    backlogSevere = obj.optBoolean("backlogSevere", false),
                    backlogCode = obj.optString("backlogCode", "").takeIf { !obj.isNull("backlogCode") && it.isNotBlank() },
                    backlogMinutes = maxOf(0, obj.optInt("backlogMinutes", 0)),
                    backlogPieces = maxOf(0, obj.optInt("backlogPieces", 0)),
                    actionFeedback = cleanText(if (obj.isNull("actionFeedback")) null else obj.optString("actionFeedback", "")),
                    actionFeedbackAtMs = obj.optLong("actionFeedbackAtMs", 0L),
                    current = current,
                    recent = recent,
                )
            }.getOrNull()
        }
    }
}

/** Pure SU-1709 decision planner for tapping Start/Stop on Android widgets. */
sealed class WidgetTogglePlan {
    data object StartMic : WidgetTogglePlan()
    data object StopMic : WidgetTogglePlan()
    data object BeanStart : WidgetTogglePlan()
    data object BeanStop : WidgetTogglePlan()
    data object BleStartLink : WidgetTogglePlan()
    data object BlePause : WidgetTogglePlan()
    data object BleResume : WidgetTogglePlan()
    data object NeedSignIn : WidgetTogglePlan()
    data class Reject(val reasonCode: String) : WidgetTogglePlan()
}

object WidgetTogglePlanner {
    fun plan(
        signedIn: Boolean,
        source: String,
        boundName: String?,
        connected: Boolean,
        running: Boolean,
        hwRecording: Boolean,
        paused: Boolean,
    ): WidgetTogglePlan {
        if (!signedIn) return WidgetTogglePlan.NeedSignIn
        if (source != "ble") {
            return if (running) WidgetTogglePlan.StopMic else WidgetTogglePlan.StartMic
        }
        val name = boundName?.trim().orEmpty()
        if (name.isEmpty()) return WidgetTogglePlan.Reject("noRecorderBound")
        if (Bean.isBean(name)) {
            if (!connected) return WidgetTogglePlan.Reject("beanNotConnected")
            return if (hwRecording || paused) WidgetTogglePlan.BeanStop else WidgetTogglePlan.BeanStart
        }
        if (!running) return WidgetTogglePlan.BleStartLink
        if (!connected) return WidgetTogglePlan.Reject("recorderNotConnected")
        return if (paused) WidgetTogglePlan.BleResume else WidgetTogglePlan.BlePause
    }
}

data class WidgetStrings(
    val statusRecording: String,
    val statusPaused: String,
    val statusIdle: String,
    val statusBeanIdle: String,
    val statusDisconnected: String,
    val statusBeanDisconnected: String,
    val statusStopped: String,
    val statusSignedOut: String,
    val btnStart: String,
    val btnStop: String,
    val btnPause: String,
    val btnResume: String,
    val btnSignIn: String,
    val noConversations: String,
    val noConversationsHint: String,
    val signedOutHint: String,
    val untitledConversation: String,
    val ongoingSummary: String,
    val pendingSummary: String,
    val updatedPrefix: String,
    val notUpdated: String,
    val anomalyLowBattery: (Int) -> String,
    val anomalyChargeIssue: String,
    val anomalyUploadBlocked: String,
    val anomalyUploadFailing: String,
    val anomalyRecorderBacklog: (Int) -> String,
    val anomalyPhoneBacklog: (Int) -> String,
    val formatDuration: (Int) -> String,
    val formatSpeakersCount: (Int) -> String,
)

data class WidgetRowSpec(
    val title: String,
    val summary: String,
    val timeLabel: String,
    val deepLink: String,
)

data class WidgetRenderSpec(
    val signedIn: Boolean,
    val statusLabel: String,
    val todayDuration: String,
    val updatedLabel: String,
    val anomalyLabel: String?,
    val anomalySevere: Boolean,
    val buttonLabel: String,
    val isRecording: Boolean,
    val title: String,
    val summary: String,
    val speakersLine: String?,
    val feedback: String?,
    val primaryDeepLink: String,
    val rows: List<WidgetRowSpec>,
)

/** Pure JVM-testable presenter for Small, Medium, and Large Android AppWidgets. */
object WidgetPresentation {
    const val LARGE_MAX_ROWS = 4

    fun defaultClock(ms: Long): String {
        if (ms <= 0L) return ""
        return SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date(ms))
    }

    fun render(
        snapshot: WidgetSnapshot,
        size: WidgetSize,
        nowMs: Long,
        strings: WidgetStrings,
        clock: (Long) -> String = ::defaultClock,
    ): WidgetRenderSpec {
        if (!snapshot.signedIn) {
            return WidgetRenderSpec(
                signedIn = false,
                statusLabel = strings.statusSignedOut,
                todayDuration = "",
                updatedLabel = "",
                anomalyLabel = null,
                anomalySevere = false,
                buttonLabel = strings.btnSignIn,
                isRecording = false,
                title = strings.statusSignedOut,
                summary = strings.signedOutHint,
                speakersLine = null,
                feedback = null,
                primaryDeepLink = "alldayrec://live",
                rows = emptyList(),
            )
        }

        val statusLabel = when (snapshot.recordingState) {
            WidgetRecordingState.RECORDING -> strings.statusRecording
            WidgetRecordingState.PAUSED -> strings.statusPaused
            WidgetRecordingState.IDLE -> if (snapshot.deviceKind == "bean") strings.statusBeanIdle else strings.statusIdle
            WidgetRecordingState.DISCONNECTED -> if (snapshot.deviceKind == "bean") strings.statusBeanDisconnected else strings.statusDisconnected
            WidgetRecordingState.STOPPED -> strings.statusStopped
            WidgetRecordingState.SIGNED_OUT -> strings.statusSignedOut
        }

        val buttonLabel = when (snapshot.recordingState) {
            WidgetRecordingState.RECORDING -> if (snapshot.deviceKind == "lr") strings.btnPause else strings.btnStop
            WidgetRecordingState.PAUSED -> strings.btnResume
            else -> strings.btnStart
        }

        val anomalyPair: Pair<String, Boolean>? = when (val a = snapshot.anomaly) {
            is WidgetAnomaly.LowBattery -> strings.anomalyLowBattery(a.percent) to false
            is WidgetAnomaly.ChargeAnomaly -> strings.anomalyChargeIssue to false
            is WidgetAnomaly.UploadBlocked -> strings.anomalyUploadBlocked to true
            is WidgetAnomaly.UploadFailing -> strings.anomalyUploadFailing to true
            is WidgetAnomaly.RecorderBacklog -> strings.anomalyRecorderBacklog(a.minutes) to false
            is WidgetAnomaly.PhoneBacklog -> strings.anomalyPhoneBacklog(a.pieces) to false
            null -> null
        }

        val cur = snapshot.current
        val title = cur?.effectiveTitle ?: strings.noConversations
        val summary = when {
            cur == null -> strings.noConversationsHint
            cur.effectiveSummary != null -> cur.effectiveSummary!!
            cur.ongoing -> strings.ongoingSummary
            else -> strings.pendingSummary
        }
        val speakersLine = cur?.let { item ->
            val names = item.effectiveSpeakers
            val count = item.effectiveSpeakerCount
            when {
                names.isNotEmpty() -> {
                    val head = names.take(3).joinToString(" · ")
                    val extra = maxOf(0, count - minOf(3, names.size))
                    if (extra > 0) "$head +$extra" else head
                }
                count > 0 -> strings.formatSpeakersCount(count)
                else -> null
            }
        }
        val updatedClock = clock(snapshot.updatedAtMs)
        val updatedLabel = if (updatedClock.isNotEmpty()) "${strings.updatedPrefix} $updatedClock" else strings.notUpdated

        val primaryDeepLink = when {
            cur != null && WidgetConversation.isValidConversationId(cur.id) -> cur.deepLink
            snapshot.anomaly is WidgetAnomaly.UploadBlocked ||
                snapshot.anomaly is WidgetAnomaly.UploadFailing ||
                snapshot.anomaly is WidgetAnomaly.PhoneBacklog -> "alldayrec://upload"
            snapshot.source == "ble" -> "alldayrec://device"
            else -> "alldayrec://live"
        }

        val rows = if (size == WidgetSize.LARGE) {
            snapshot.recent.take(LARGE_MAX_ROWS).map { item ->
                WidgetRowSpec(
                    title = item.effectiveTitle ?: strings.untitledConversation,
                    summary = item.effectiveSummary ?: if (item.ongoing) strings.ongoingSummary else strings.pendingSummary,
                    timeLabel = clock(item.updatedAtMs),
                    deepLink = item.deepLink,
                )
            }
        } else {
            emptyList()
        }

        return WidgetRenderSpec(
            signedIn = true,
            statusLabel = statusLabel,
            todayDuration = strings.formatDuration(snapshot.todaySeconds),
            updatedLabel = updatedLabel,
            anomalyLabel = anomalyPair?.first,
            anomalySevere = anomalyPair?.second == true,
            buttonLabel = buttonLabel,
            isRecording = snapshot.isActivelyRecording,
            title = title,
            summary = summary,
            speakersLine = speakersLine,
            feedback = snapshot.activeFeedback(nowMs),
            primaryDeepLink = primaryDeepLink,
            rows = rows,
        )
    }
}

/** SharedPreferences-backed store for Android AppWidgets. Synchronous `commit()` on clear prevents
 *  any old account's titles or summaries from lingering across logout or server switches. */
object WidgetSnapshotStore {
    private const val PREF_NAME = "alldayrec_widget"
    private const val KEY_SNAPSHOT = "snapshot_v1"

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE)

    @JvmStatic
    fun save(context: Context, json: String?) {
        val parsed = WidgetSnapshot.decode(json)
        if (parsed == null || !parsed.signedIn) {
            clear(context)
            return
        }
        prefs(context).edit().putString(KEY_SNAPSHOT, json).apply()
    }

    @JvmStatic
    fun save(context: Context, snapshot: WidgetSnapshot) {
        if (!snapshot.signedIn) {
            clear(context)
            return
        }
        prefs(context).edit().putString(KEY_SNAPSHOT, snapshot.encode()).apply()
    }

    @JvmStatic
    fun load(context: Context): WidgetSnapshot {
        val raw = runCatching { prefs(context).getString(KEY_SNAPSHOT, null) }.getOrNull()
        return WidgetSnapshot.decode(raw)?.takeIf { it.signedIn } ?: WidgetSnapshot.signedOut()
    }

    @JvmStatic
    fun clear(context: Context) {
        runCatching {
            prefs(context).edit().remove(KEY_SNAPSHOT).commit()
        }
    }
}
