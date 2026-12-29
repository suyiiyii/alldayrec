package com.suyiiyii.live_record

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.provider.Settings
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject

/** Canonical silent live-summary JSON contract (`schema_version: 1`) shared with the server and iOS. */
data class LiveSummaryPayload(
    val schemaVersion: Int = SCHEMA_VERSION,
    val event: String,
    val conversationId: String,
    val title: String = "",
    val summary: String = "",
    val speakers: List<String> = emptyList(),
    val speakerCount: Int = speakers.size,
    val updatedAt: Long = 0L,
    val staleAfter: Long = 0L,
    val deepLink: String = defaultDeepLink(conversationId),
) {
    fun isActive(nowSec: Long): Boolean {
        if (event != EVENT_ACTIVE) return false
        if (title.isBlank() && summary.isBlank()) return false
        if (staleAfter > 0L && nowSec >= staleAfter) return false
        return true
    }

    companion object {
        const val SCHEMA_VERSION = 1
        const val EVENT_ACTIVE = "active"
        const val EVENT_DISMISS = "dismiss"
        const val MESSAGE_TYPE = "live_summary"

        private val safeConvId = Regex("^[A-Za-z0-9._-]+$")

        fun defaultDeepLink(conversationId: String): String {
            val cid = conversationId.trim()
            return if (cid.isNotEmpty() && cid != "." && cid != ".." && safeConvId.matches(cid)) {
                "alldayrec://conversation/$cid"
            } else {
                "alldayrec://live"
            }
        }

        private fun parseSpeakers(raw: String?): List<String> {
            val text = raw?.trim().orEmpty()
            if (text.isEmpty()) return emptyList()
            val out = LinkedHashSet<String>()
            if (text.startsWith("[")) {
                runCatching {
                    val arr = JSONArray(text)
                    for (i in 0 until arr.length()) {
                        val s = arr.optString(i, "").trim()
                        if (s.isNotEmpty() && s != "S?") out.add(s)
                    }
                }.onSuccess { return out.toList() }
            }
            for (part in text.split(",")) {
                val s = part.trim()
                if (s.isNotEmpty() && s != "S?") out.add(s)
            }
            return out.toList()
        }

        private fun parseSpeakersJson(arr: JSONArray?): List<String> {
            if (arr == null) return emptyList()
            val out = LinkedHashSet<String>()
            for (i in 0 until arr.length()) {
                val s = arr.optString(i, "").trim()
                if (s.isNotEmpty() && s != "S?") out.add(s)
            }
            return out.toList()
        }

        /** Parses a silent FCM data-only message map into a [LiveSummaryPayload], or null if unrelated/invalid. */
        fun fromDataMap(dataMap: Map<String, String?>): LiveSummaryPayload? {
            val type = dataMap["type"]?.trim().orEmpty()
            if (type.isNotEmpty() && type != MESSAGE_TYPE) return null
            val event = dataMap["event"]?.trim()?.lowercase().orEmpty()
            if (event != EVENT_ACTIVE && event != EVENT_DISMISS) return null
            val conversationId = dataMap["conversation_id"]?.trim().orEmpty()
            val title = dataMap["title"]?.trim().orEmpty()
            val summary = dataMap["summary"]?.trim().orEmpty()
            val speakers = parseSpeakers(dataMap["speakers"])
            val parsedCount = dataMap["speaker_count"]?.trim()?.toIntOrNull()
            val speakerCount = maxOf(parsedCount ?: 0, speakers.size)
            val updatedAt = dataMap["updated_at"]?.trim()?.toLongOrNull() ?: 0L
            val staleAfter = dataMap["stale_after"]?.trim()?.toLongOrNull() ?: 0L
            val schemaVersion = dataMap["schema_version"]?.trim()?.toIntOrNull() ?: SCHEMA_VERSION
            val deepLink = dataMap["deep_link"]?.trim()?.takeIf { it.startsWith("alldayrec://") }
                ?: defaultDeepLink(conversationId)
            return LiveSummaryPayload(
                schemaVersion = schemaVersion,
                event = event,
                conversationId = conversationId,
                title = title,
                summary = summary,
                speakers = speakers,
                speakerCount = speakerCount,
                updatedAt = updatedAt,
                staleAfter = staleAfter,
                deepLink = deepLink,
            )
        }

        /** Upload-response fallback: converts `/api/chunks?glance=1` `talk` JSON when finalized analysis is present. */
        fun fromTalkJson(talk: JSONObject?, nowSec: Long): LiveSummaryPayload? {
            if (talk == null) return null
            if (talk.optString("state") != "done" || !talk.optBoolean("summarized", false)) return null
            val title = talk.optString("title", "").trim()
            val summary = talk.optString("summary", "").trim()
            if (title.isEmpty() && summary.isEmpty()) return null
            val conversationId = talk.optString("conversation_id", "").trim()
                .ifEmpty { talk.optString("conversationId", "").trim() }
            val speakers = parseSpeakersJson(talk.optJSONArray("speakers"))
            val count = maxOf(
                talk.optInt("speaker_count", talk.optInt("people", 0)),
                speakers.size,
            )
            val updatedAt = talk.optLong("updated_at", talk.optLong("updatedAt", nowSec))
            val staleAfter = talk.optLong("stale_after", talk.optLong("staleAfter", 0L))
            val deepLink = talk.optString("deep_link", "").trim().takeIf { it.startsWith("alldayrec://") }
                ?: defaultDeepLink(conversationId)
            val payload = LiveSummaryPayload(
                schemaVersion = SCHEMA_VERSION,
                event = EVENT_ACTIVE,
                conversationId = conversationId,
                title = title,
                summary = summary,
                speakers = speakers,
                speakerCount = count,
                updatedAt = updatedAt,
                staleAfter = staleAfter,
                deepLink = deepLink,
            )
            return payload.takeIf { it.isActive(nowSec) }
        }
    }
}

/** Pure rendering specification for Android's silent foreground / live-summary notification. */
data class LiveSummaryNotificationSpec(
    val active: Boolean,
    val title: String,
    val body: String,
    val shortCriticalText: String?,
    val promoteLiveUpdate: Boolean,
    val deepLink: String?,
    val silent: Boolean = true,
)

/** Channel policy constants + pure planner testable under JVM unit tests without an Android emulator. */
object LiveSummaryNotificationPlanner {
    const val MIN_LIVE_UPDATES_SDK = 36
    const val MAX_CHIP_CHARS = 12
    const val MAX_DISPLAY_SPEAKERS = 4

    /** Channel contract: IMPORTANCE_LOW, zero sound, zero vibration, zero launcher badge. */
    data class SilentChannelPolicy(
        val channelId: String = RecorderService.CHANNEL,
        val importance: Int = NotificationManager.IMPORTANCE_LOW,
        val soundEnabled: Boolean = false,
        val vibrationEnabled: Boolean = false,
        val showBadge: Boolean = false,
    )

    val channelPolicy = SilentChannelPolicy()

    fun createSilentChannel(name: CharSequence): NotificationChannel =
        NotificationChannel(channelPolicy.channelId, name, channelPolicy.importance).apply {
            setSound(null, null)
            enableVibration(channelPolicy.vibrationEnabled)
            setShowBadge(channelPolicy.showBadge)
        }

    fun truncateChip(text: String, maxChars: Int = MAX_CHIP_CHARS): String {
        val cleaned = text.trim().replace(Regex("\\s+"), " ")
        if (cleaned.length <= maxChars) return cleaned
        return cleaned.take(maxChars - 1).trimEnd() + "…"
    }

    fun build(
        payload: LiveSummaryPayload?,
        glanceEnabled: Boolean,
        nowSec: Long,
        sdkInt: Int,
        keepAliveTitle: String,
        keepAliveBody: String,
        fallbackSummaryTitle: String,
        speakerCountText: (Int) -> String,
    ): LiveSummaryNotificationSpec {
        if (!glanceEnabled || payload == null || !payload.isActive(nowSec)) {
            return LiveSummaryNotificationSpec(
                active = false,
                title = keepAliveTitle,
                body = keepAliveBody,
                shortCriticalText = null,
                promoteLiveUpdate = false,
                deepLink = null,
                silent = true,
            )
        }
        val title = payload.title.ifBlank { fallbackSummaryTitle }
        val speakerLine = when {
            payload.speakers.isNotEmpty() -> {
                val head = payload.speakers.take(MAX_DISPLAY_SPEAKERS).joinToString(" · ")
                val extra = maxOf(payload.speakerCount, payload.speakers.size) - minOf(MAX_DISPLAY_SPEAKERS, payload.speakers.size)
                if (extra > 0) "$head +$extra" else head
            }
            payload.speakerCount > 0 -> speakerCountText(payload.speakerCount)
            else -> null
        }
        val body = listOfNotNull(speakerLine, payload.summary.ifBlank { null }).joinToString("\n")
        val promote = sdkInt >= MIN_LIVE_UPDATES_SDK
        val chip = if (promote) truncateChip(title) else null
        return LiveSummaryNotificationSpec(
            active = true,
            title = title,
            body = body,
            shortCriticalText = chip,
            promoteLiveUpdate = promote,
            deepLink = payload.deepLink.takeIf { it.startsWith("alldayrec://") },
            silent = true,
        )
    }

    /** Safely applies Android 16 (API 36+) Live Updates flags without crashing on older SDKs or JVM test doubles. */
    fun applyApi36LiveUpdate(
        builder: Any,
        promote: Boolean,
        shortCriticalText: String?,
        sdkInt: Int = Build.VERSION.SDK_INT,
    ): Boolean {
        if (sdkInt < MIN_LIVE_UPDATES_SDK || !promote) return false
        return runCatching {
            val promoteMethod = builder.javaClass.getMethod("setRequestPromotedOngoing", Boolean::class.javaPrimitiveType)
            promoteMethod.invoke(builder, true)
            if (!shortCriticalText.isNullOrBlank()) {
                val chipMethod = builder.javaClass.getMethod("setShortCriticalText", CharSequence::class.java)
                chipMethod.invoke(builder, shortCriticalText)
            }
            true
        }.getOrElse {
            Log.w("live-record", "API 36 Live Update flags unavailable: ${it.message}")
            false
        }
    }
}

/** Public static entry points for pluggable FCM overlays (zero Firebase dependencies in the open-source repo). */
object LiveSummaryPushReceiver {
    const val LIVE_SUMMARY_NOTIFICATION_ID = 2
    const val EXTRA_DEEP_LINK = "alldayrec_deep_link"
    private const val PREF_PUSH = "live_summary_push"
    private const val KEY_FCM_REG = "fcm_reg"

    @Volatile private var cachedFcmEvent: Map<String, Any?>? = null
    @Volatile private var flutterEmitter: ((Map<String, Any?>) -> Unit)? = null

    /** Attaches MainActivity's MethodChannel callback so live FCM token updates reach Flutter immediately. */
    @JvmStatic
    fun attachFlutterEmitter(emitter: ((Map<String, Any?>) -> Unit)?) {
        flutterEmitter = emitter
        val existing = cachedFcmEvent
        if (emitter != null && existing != null) {
            runCatching { emitter(existing) }
        }
    }

    /** Called by an optional FirebaseMessagingService overlay in `onNewToken(token)`. */
    @JvmStatic
    fun onFcmToken(context: Context, token: String?) {
        val cleaned = token?.trim().orEmpty()
        if (cleaned.isEmpty()) return
        val appCtx = context.applicationContext ?: context
        runCatching {
            appCtx.getSharedPreferences(PREF_PUSH, Context.MODE_PRIVATE)
                .edit().putString(KEY_FCM_REG, cleaned).apply()
        }
        val event = buildTokenEvent(appCtx, cleaned)
        cachedFcmEvent = event
        flutterEmitter?.let { emit -> runCatching { emit(event) } }
    }

    /** Called by an optional FirebaseMessagingService overlay in `onMessageReceived(remoteMessage)`. */
    @JvmStatic
    fun onRemotePayload(context: Context, dataMap: Map<String, String?>) {
        val payload = LiveSummaryPayload.fromDataMap(dataMap) ?: return
        val appCtx = context.applicationContext ?: context
        val glanceEnabled = RecorderService.glance || runCatching {
            RecordingAccount.prefs(appCtx).getBoolean("glance", false)
        }.getOrDefault(false)
        val nowSec = System.currentTimeMillis() / 1000L

        if (!glanceEnabled || payload.event == LiveSummaryPayload.EVENT_DISMISS || !payload.isActive(nowSec)) {
            clear(appCtx)
            return
        }

        RecorderService.liveSummary = payload
        if (RecorderService.refreshLiveSummary()) {
            cancelStandalone(appCtx)
            return
        }
        postStandaloneSilentSummary(appCtx, payload, nowSec)
    }

    /** Clears active live summary state, cancels any standalone summary notification, and restores minimal FGS copy. */
    @JvmStatic
    fun clear(context: Context) {
        RecorderService.liveSummary = null
        val appCtx = context.applicationContext ?: context
        cancelStandalone(appCtx)
        RecorderService.refreshLiveSummary()
    }

    /** Returns any cached FCM token event for Flutter's cold-start `pushTokens` pull. */
    @JvmStatic
    fun cachedTokens(context: Context): List<Map<String, Any?>> {
        val current = cachedFcmEvent
        if (current != null) return listOf(current)
        val appCtx = context.applicationContext ?: context
        val saved = runCatching {
            appCtx.getSharedPreferences(PREF_PUSH, Context.MODE_PRIVATE).getString(KEY_FCM_REG, null)
        }.getOrNull()?.trim().orEmpty()
        if (saved.isEmpty()) return emptyList()
        val rebuilt = buildTokenEvent(appCtx, saved)
        cachedFcmEvent = rebuilt
        return listOf(rebuilt)
    }

    /** Resets in-memory state for JVM unit tests. */
    internal fun resetForTest() {
        cachedFcmEvent = null
        flutterEmitter = null
        RecorderService.liveSummary = null
    }

    private fun buildTokenEvent(context: Context, token: String): Map<String, Any?> {
        val deviceId = runCatching {
            Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME)
        }.getOrNull()?.takeIf { it.isNotBlank() } ?: Build.MODEL ?: "android"
        return mapOf(
            "platform" to "android",
            "kind" to "fcm",
            "token" to token,
            "activity_id" to null,
            "device_id" to deviceId,
            "app_version" to DeviceLog.version,
        )
    }

    private fun cancelStandalone(context: Context) {
        runCatching {
            context.getSystemService(NotificationManager::class.java)?.cancel(LIVE_SUMMARY_NOTIFICATION_ID)
        }
    }

    private fun postStandaloneSilentSummary(context: Context, payload: LiveSummaryPayload, nowSec: Long) {
        runCatching {
            val nm = context.getSystemService(NotificationManager::class.java) ?: return
            nm.createNotificationChannel(
                LiveSummaryNotificationPlanner.createSilentChannel(context.getString(R.string.recording_channel)),
            )
            val spec = LiveSummaryNotificationPlanner.build(
                payload = payload,
                glanceEnabled = true,
                nowSec = nowSec,
                sdkInt = Build.VERSION.SDK_INT,
                keepAliveTitle = context.getString(R.string.keepalive_running),
                keepAliveBody = "",
                fallbackSummaryTitle = context.getString(R.string.live_summary_title),
                speakerCountText = { n -> context.getString(R.string.live_summary_speakers, n) },
            )
            if (!spec.active) {
                nm.cancel(LIVE_SUMMARY_NOTIFICATION_ID)
                return
            }
            val openIntent = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                spec.deepLink?.let { putExtra(EXTRA_DEEP_LINK, it) }
            }
            val open = PendingIntent.getActivity(
                context,
                LIVE_SUMMARY_NOTIFICATION_ID,
                openIntent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val builder = Notification.Builder(context, RecorderService.CHANNEL)
                .setContentTitle(spec.title)
                .setContentText(spec.body)
                .setStyle(Notification.BigTextStyle().bigText(spec.body))
                .setSmallIcon(android.R.drawable.ic_btn_speak_now)
                .setContentIntent(open)
                .setOngoing(false)
                .setAutoCancel(true)
                .setOnlyAlertOnce(true)
            LiveSummaryNotificationPlanner.applyApi36LiveUpdate(
                builder,
                promote = spec.promoteLiveUpdate,
                shortCriticalText = spec.shortCriticalText,
            )
            nm.notify(LIVE_SUMMARY_NOTIFICATION_ID, builder.build())
        }
    }
}
