package com.suyiiyii.live_record

import android.content.Context
import android.content.SharedPreferences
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

/** Pure decision planner for tapping Start/Stop/Resume on Android widgets (manual bean rules). */
sealed class WidgetTogglePlan {
    data object StartMic : WidgetTogglePlan()
    data object StopMic : WidgetTogglePlan()
    data object BeanStart : WidgetTogglePlan()
    data object BeanStop : WidgetTogglePlan()
    data object BeanResume : WidgetTogglePlan()
    data object BleStartLink : WidgetTogglePlan()
    data object BlePause : WidgetTogglePlan()
    data object BleResume : WidgetTogglePlan()
    data object NeedSignIn : WidgetTogglePlan()
    data class Reject(val reasonCode: String) : WidgetTogglePlan()
}

object WidgetSourceGuard {
    const val KEY_SOURCE = "source"
    const val KEY_SOURCE_GEN = "sourceGen"
    private val lock = Any()

    /** Serializes all source reads, read-increment-write updates, and start validations under one
     *  lock so main-thread source switches, background unbind, and RecorderService starts can never
     *  lose a `sourceGen` increment or race a delayed mic start against a newly selected BLE source. */
    fun setSource(
        prefs: SharedPreferences,
        source: String,
        mutate: SharedPreferences.Editor.() -> Unit = {},
    ): Long = synchronized(lock) {
        val next = prefs.getLong(KEY_SOURCE_GEN, 0L) + 1L
        prefs.edit().apply {
            mutate()
            putString(KEY_SOURCE, source)
            putLong(KEY_SOURCE_GEN, next)
        }.commit()
        next
    }

    fun current(prefs: SharedPreferences): Pair<String?, Long> = synchronized(lock) {
        prefs.getString(KEY_SOURCE, null) to prefs.getLong(KEY_SOURCE_GEN, 0L)
    }

    /** Atomically validates a start intent against the persisted source/generation plus the widget
     *  store's freeze flag and clear generation, and runs [apply] while holding the guard lock.
     *  Returns `false` if a stale widget start was rejected. */
    fun validateAndApplyStart(
        prefs: SharedPreferences,
        widgetStart: Boolean,
        expectedSource: String?,
        expectedSourceGen: Long,
        expectedClearGen: Long = -1L,
        currentClearGen: Long = -1L,
        frozen: Boolean = false,
        apply: (persistedSource: String?, persistedSourceGen: Long) -> Unit,
    ): Boolean = synchronized(lock) {
        val currentSource = prefs.getString(KEY_SOURCE, null)
        val currentGen = prefs.getLong(KEY_SOURCE_GEN, 0L)
        if (widgetStart && !allowWidgetStart(
                intentSource = expectedSource,
                intentSourceGen = expectedSourceGen,
                persistedSource = currentSource,
                persistedSourceGen = currentGen,
                expectedClearGen = expectedClearGen,
                currentClearGen = currentClearGen,
                frozen = frozen,
            )
        ) {
            return false
        }
        apply(currentSource, currentGen)
        true
    }

    /** Validates whether a delayed widget-initiated start intent is still allowed to start
     *  recording. Rejects any intent if the widget store is frozen, if a clear/unfreeze occurred
     *  (`clearGen` changed), or if source/sourceGen disagrees with the persisted recording source. */
    fun allowWidgetStart(
        intentSource: String?,
        intentSourceGen: Long,
        persistedSource: String?,
        persistedSourceGen: Long,
        expectedClearGen: Long = -1L,
        currentClearGen: Long = -1L,
        frozen: Boolean = false,
    ): Boolean {
        if (frozen) return false
        if (expectedClearGen >= 0L && expectedClearGen != currentClearGen) return false
        if (intentSource != "mic" && intentSource != "ble") return false
        if (intentSourceGen >= 0L && intentSourceGen != persistedSourceGen) return false
        if (persistedSource != null && persistedSource != intentSource) return false
        return true
    }
}

object WidgetTogglePlanner {
    /** Fail-closed source resolver: never defaults null/unknown to `"mic"`, and rejects any explicit
     *  conflict among persisted, snapshot, and active sources (never sending `BeanStart` or `StartMic`
     *  when sources disagree). */
    fun resolveSource(
        prefsSource: String?,
        snapshotSource: String?,
        activeSource: String?,
    ): String? {
        fun norm(raw: String?): String? {
            val s = raw?.trim().orEmpty()
            return if (s == "mic" || s == "ble" || s == "both") s else null
        }
        val p = norm(prefsSource)
        val snap = norm(snapshotSource)
        val act = norm(activeSource)
        // Multi-source active ("both": phone mic + hardware running together) is compatible with either target;
        // prefer the persisted/snapshot target (defaulting to "mic" when toggling phone mic).
        val effAct = if (act == "both") (p ?: snap ?: "mic") else act
        val effSnap = if (snap == "both") (p ?: effAct ?: "mic") else snap
        val effP = if (p == "both") (effSnap ?: effAct ?: "mic") else p
        val present = buildSet {
            if (effP != null) add(effP)
            if (effSnap != null) add(effSnap)
            if (effAct != null) add(effAct)
        }
        if (present.size != 1) return null
        val only = present.first()
        if (only == "mic" && effP != "mic") return null
        return only
    }

    fun plan(
        signedIn: Boolean,
        source: String?,
        boundName: String?,
        connected: Boolean,
        running: Boolean,
        hwRecording: Boolean,
        paused: Boolean,
        snapshotSource: String? = null,
        activeSource: String? = null,
    ): WidgetTogglePlan {
        if (!signedIn) return WidgetTogglePlan.NeedSignIn
        val effectiveSource = resolveSource(
            prefsSource = source,
            snapshotSource = snapshotSource,
            activeSource = activeSource,
        ) ?: return WidgetTogglePlan.Reject("sourceUnknown")
        if (effectiveSource != "ble") {
            return if (running) WidgetTogglePlan.StopMic else WidgetTogglePlan.StartMic
        }
        val name = boundName?.trim().orEmpty()
        if (name.isEmpty()) return WidgetTogglePlan.Reject("noRecorderBound")
        if (Bean.isBean(name)) {
            if (!connected) return WidgetTogglePlan.Reject("beanNotConnected")
            if (paused) return WidgetTogglePlan.BeanResume
            return if (hwRecording) WidgetTogglePlan.BeanStop else WidgetTogglePlan.BeanStart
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

/** Thread-safe epoch-guarded state container (pure JVM-testable) ensuring late callbacks or stale
 *  desktop-publish threads from an earlier account or before a clear can never overwrite a cleared
 *  snapshot or push stale text onto the home screen. */
class WidgetEpochGate(private var epoch: Long = 0L) {
    private var snapshot: WidgetSnapshot = WidgetSnapshot.signedOut()
    private var frozen: Boolean = false

    @Synchronized
    fun currentEpoch(): Long = epoch

    @Synchronized
    fun isFrozen(): Boolean = frozen

    @Synchronized
    fun current(): WidgetSnapshot = snapshot

    @Synchronized
    fun unfreeze() {
        frozen = false
        epoch += 1L
    }

    @Synchronized
    fun clear(newEpoch: Long? = null, freeze: Boolean = false) {
        epoch = if (newEpoch != null && newEpoch > epoch) newEpoch else epoch + 1L
        if (freeze) frozen = true
        snapshot = WidgetSnapshot.signedOut()
    }

    @Synchronized
    fun writeIfCurrent(expectedEpoch: Long, next: WidgetSnapshot): Boolean {
        if (frozen || expectedEpoch != epoch) return false
        if (!next.signedIn) {
            epoch += 1L
            snapshot = WidgetSnapshot.signedOut()
            return false
        }
        snapshot = next
        return true
    }

    /** Atomically checks [expectedEpoch] and invokes [publish] with the current snapshot under the
     *  same lock as [clear]/[writeIfCurrent], preventing a stale reader from publishing old text
     *  after logout cleared the desktop. */
    @Synchronized
    fun publishIfCurrent(expectedEpoch: Long, publish: (WidgetSnapshot) -> Unit): Boolean {
        if (expectedEpoch != epoch) return false
        publish(snapshot)
        return true
    }
}

/** SharedPreferences-backed store for Android AppWidgets. All reads, writes, clears, AND desktop
 *  AppWidget publications are strictly serialized under [storeLock] and gated by
 *  `(RecordingAccount.epoch, clearGen)` + a logout freeze flag so stale threads or late BLE/stop
 *  callbacks after logout or account switch can never republish old account data onto the desktop. */
object WidgetSnapshotStore {
    private const val PREF_NAME = "alldayrec_widget"
    private const val KEY_SNAPSHOT = "snapshot_v1"
    private val storeLock = Any()
    private var clearGen: Long = 0L
    private var frozen: Boolean = false

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE)

    @JvmStatic
    fun isFrozen(): Boolean = synchronized(storeLock) { frozen }

    /** Executes [block] under [storeLock] with the current `(frozen, clearGen)` snapshot, preserving
     *  a consistent `storeLock -> WidgetSourceGuard.lock` acquisition order. */
    @JvmStatic
    fun <T> withFreezeState(block: (frozen: Boolean, currentClearGen: Long) -> T): T = synchronized(storeLock) {
        block(frozen, clearGen)
    }

    @JvmStatic
    fun unfreeze() = synchronized(storeLock) {
        frozen = false
        clearGen += 1L
    }

    @JvmStatic
    fun currentToken(context: Context): Pair<Long, Long> = synchronized(storeLock) {
        currentGuardLocked(context)
    }

    @JvmStatic
    fun save(context: Context, json: String?, expectedAccountEpoch: Long? = null): Boolean = synchronized(storeLock) {
        saveLocked(context, json, expectedAccountEpoch)
    }

    @JvmStatic
    fun saveAndPublish(
        context: Context,
        json: String?,
        expectedAccountEpoch: Long? = null,
        unfreezeIfSignedIn: Boolean = false,
        publish: (WidgetSnapshot) -> Unit,
    ): Boolean = synchronized(storeLock) {
        if (!saveLocked(context, json, expectedAccountEpoch, unfreezeIfSignedIn)) return false
        publish(loadLocked(context))
        true
    }

    @JvmStatic
    fun save(
        context: Context,
        snapshot: WidgetSnapshot,
        expectedGuard: Pair<Long, Long>? = null,
    ): Boolean = synchronized(storeLock) {
        if (frozen) return false
        if (expectedGuard != null && currentGuardLocked(context) != expectedGuard) return false
        if (!snapshot.signedIn) {
            clearLocked(context, freeze = false)
            return false
        }
        prefs(context).edit().putString(KEY_SNAPSHOT, snapshot.encode()).commit()
        true
    }

    /** Atomically reads, transforms, persists, and publishes the snapshot only if not frozen and
     *  the account epoch + clear generation still match [expectedGuard]. */
    @JvmStatic
    fun updateIfCurrent(
        context: Context,
        expectedGuard: Pair<Long, Long>,
        transform: (WidgetSnapshot) -> WidgetSnapshot?,
    ): Boolean = synchronized(storeLock) {
        updateLocked(context, expectedGuard, transform) != null
    }

    @JvmStatic
    fun updateAndPublish(
        context: Context,
        expectedGuard: Pair<Long, Long>,
        transform: (WidgetSnapshot) -> WidgetSnapshot?,
        publish: (WidgetSnapshot) -> Unit,
    ): Boolean = synchronized(storeLock) {
        val written = updateLocked(context, expectedGuard, transform) ?: return false
        publish(written)
        true
    }

    @JvmStatic
    fun loadAndPublish(
        context: Context,
        expectedGuard: Pair<Long, Long>? = null,
        publish: (WidgetSnapshot) -> Unit,
    ): Boolean = synchronized(storeLock) {
        if (expectedGuard != null && currentGuardLocked(context) != expectedGuard) return false
        publish(loadLocked(context))
        true
    }

    @JvmStatic
    fun load(context: Context): WidgetSnapshot = synchronized(storeLock) {
        loadLocked(context)
    }

    @JvmStatic
    fun clear(context: Context, freeze: Boolean = false) = synchronized(storeLock) {
        clearLocked(context, freeze = freeze)
    }

    @JvmStatic
    fun clearAndPublish(
        context: Context,
        freeze: Boolean = false,
        publish: (WidgetSnapshot) -> Unit,
    ) = synchronized(storeLock) {
        clearLocked(context, freeze = freeze)
        publish(WidgetSnapshot.signedOut())
    }

    private fun currentGuardLocked(context: Context): Pair<Long, Long> =
        runCatching { RecordingAccount.epoch(context) }.getOrDefault(0L) to clearGen

    private fun saveLocked(
        context: Context,
        json: String?,
        expectedAccountEpoch: Long?,
        unfreezeIfSignedIn: Boolean = false,
    ): Boolean {
        val currentEpoch = runCatching { RecordingAccount.epoch(context) }.getOrDefault(0L)
        if (expectedAccountEpoch != null && expectedAccountEpoch != currentEpoch) return false
        val parsed = WidgetSnapshot.decode(json)
        if (parsed == null || !parsed.signedIn) {
            clearLocked(context, freeze = false)
            return false
        }
        if (frozen) {
            if (!unfreezeIfSignedIn) return false
            frozen = false
            clearGen += 1L
        }
        prefs(context).edit().putString(KEY_SNAPSHOT, json).commit()
        return true
    }

    private fun updateLocked(
        context: Context,
        expectedGuard: Pair<Long, Long>,
        transform: (WidgetSnapshot) -> WidgetSnapshot?,
    ): WidgetSnapshot? {
        if (frozen) return null
        if (currentGuardLocked(context) != expectedGuard) return null
        val existing = loadLocked(context)
        val next = transform(existing) ?: return null
        if (!next.signedIn) {
            clearLocked(context, freeze = false)
            return null
        }
        prefs(context).edit().putString(KEY_SNAPSHOT, next.encode()).commit()
        return next
    }

    private fun loadLocked(context: Context): WidgetSnapshot {
        val raw = runCatching { prefs(context).getString(KEY_SNAPSHOT, null) }.getOrNull()
        return WidgetSnapshot.decode(raw)?.takeIf { it.signedIn } ?: WidgetSnapshot.signedOut()
    }

    private fun clearLocked(context: Context, freeze: Boolean) {
        clearGen += 1L
        if (freeze) frozen = true
        runCatching {
            prefs(context).edit().remove(KEY_SNAPSHOT).commit()
        }
    }
}
