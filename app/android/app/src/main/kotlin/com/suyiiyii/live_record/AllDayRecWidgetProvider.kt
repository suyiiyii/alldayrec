package com.suyiiyii.live_record

import android.Manifest
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.util.Log
import android.view.View
import android.widget.RemoteViews

/** Coordinates updating all Small, Medium, and Large AllDayRec Android home-screen widgets.
 *  All reads, writes, clears, and AppWidgetManager publications are serialized inside
 *  [WidgetSnapshotStore] so a stale worker thread can never push pre-logout text over a cleared desktop. */
object AllDayRecWidgetUpdater {
    private fun publishAllLocked(appCtx: Context, snapshot: WidgetSnapshot) {
        val mgr = AppWidgetManager.getInstance(appCtx) ?: return
        updateProvider(appCtx, mgr, AllDayRecSmallWidgetProvider::class.java, WidgetSize.SMALL, snapshot)
        updateProvider(appCtx, mgr, AllDayRecMediumWidgetProvider::class.java, WidgetSize.MEDIUM, snapshot)
        updateProvider(appCtx, mgr, AllDayRecLargeWidgetProvider::class.java, WidgetSize.LARGE, snapshot)
    }

    @JvmStatic
    fun refreshAll(context: Context, expectedGuard: Pair<Long, Long>? = null) {
        runCatching {
            val appCtx = context.applicationContext ?: context
            WidgetSnapshotStore.loadAndPublish(appCtx, expectedGuard) { snapshot ->
                publishAllLocked(appCtx, snapshot)
            }
        }.onFailure {
            Log.w("live-record", "widget refreshAll failed: ${it.message}")
        }
    }

    @JvmStatic
    fun clearAndRefresh(context: Context, freeze: Boolean = false) {
        runCatching {
            val appCtx = context.applicationContext ?: context
            WidgetSnapshotStore.clearAndPublish(appCtx, freeze = freeze) { snapshot ->
                publishAllLocked(appCtx, snapshot)
            }
        }.onFailure {
            Log.w("live-record", "widget clearAndRefresh failed: ${it.message}")
        }
    }

    @JvmStatic
    fun saveAndRefresh(
        context: Context,
        json: String?,
        expectedAccountEpoch: Long? = null,
        unfreezeIfSignedIn: Boolean = false,
    ) {
        runCatching {
            val appCtx = context.applicationContext ?: context
            WidgetSnapshotStore.saveAndPublish(
                appCtx,
                json,
                expectedAccountEpoch,
                unfreezeIfSignedIn = unfreezeIfSignedIn,
            ) { snapshot ->
                publishAllLocked(appCtx, snapshot)
            }
        }.onFailure {
            Log.w("live-record", "widget saveAndRefresh failed: ${it.message}")
        }
    }

    /** Merges current native recording status into the cached widget snapshot (preserving same-account
     *  conversations) and publishes all widgets atomically under the store lock. Immediately clears
     *  when signed out, and drops writes while frozen or when [expectedGuard] is stale. */
    @JvmStatic
    fun syncNativeState(
        context: Context,
        feedback: String? = null,
        expectedGuard: Pair<Long, Long>? = null,
    ) {
        runCatching {
            val appCtx = context.applicationContext ?: context
            if (WidgetSnapshotStore.isFrozen()) return
            val guard = expectedGuard ?: WidgetSnapshotStore.currentToken(appCtx)
            val signedIn = RecordingAccount.scope(appCtx) != QueueIdentity.OFF &&
                RecordingAccount.prefs(appCtx).uploadTarget() != null
            if (!signedIn) {
                if (expectedGuard == null) {
                    clearAndRefresh(appCtx, freeze = true)
                }
                return
            }
            val prefs = RecordingAccount.prefs(appCtx)
            val nowMs = System.currentTimeMillis()
            val status = RecorderService.status(RecordingAccount.chunks(appCtx), prefs)
            WidgetSnapshotStore.updateAndPublish(
                context = appCtx,
                expectedGuard = guard,
                transform = { existing ->
                    val mic = status["mic"] as? Map<*, *>
                    val micRunning = mic?.get("running") == true || status["source"] == "both" ||
                        (status["source"] == "mic" && status["running"] == true)
                    val prefsSource = WidgetSourceGuard.current(prefs).first
                    val resolvedSource = when {
                        micRunning -> "mic"
                        prefsSource == "ble" || prefsSource == "mic" -> prefsSource
                        (status["source"] as? String) in setOf("ble", "mic") -> status["source"] as String
                        existing.signedIn -> existing.source
                        else -> "mic"
                    }
                    val ble = resolvedSource == "ble"
                    val running = status["running"] == true
                    val connected = ble && status["connected"] == true
                    val hw = status["hw"] as? Map<*, *> ?: emptyMap<Any?, Any?>()
                    val boundName = (status["tag"] as? String) ?: prefs.getString("bleName", null)
                    val isBean = ble && Bean.isBean(boundName)
                    val pausedUntil = (status["pausedUntil"] as? Number)?.toLong() ?: 0L
                    val paused = connected && pausedUntil > nowMs
                    val hwRecording = hw["recording"] as? Boolean

                    val recState = when {
                        !ble -> if (running) WidgetRecordingState.RECORDING else WidgetRecordingState.STOPPED
                        !connected -> WidgetRecordingState.DISCONNECTED
                        paused -> WidgetRecordingState.PAUSED
                        hwRecording == false -> WidgetRecordingState.IDLE
                        running -> WidgetRecordingState.RECORDING
                        else -> WidgetRecordingState.DISCONNECTED
                    }

                    val todayS = maxOf(0, (status["todayS"] as? Number)?.toInt() ?: 0)
                    if (!existing.signedIn) {
                        WidgetSnapshot(
                            signedIn = true,
                            updatedAtMs = 0L,
                            recordingState = recState,
                            source = if (ble) "ble" else "mic",
                            deviceKind = if (!ble) "mic" else if (isBean) "bean" else "lr",
                            deviceName = boundName,
                            connected = connected,
                            todaySeconds = todayS,
                            actionFeedback = feedback,
                            actionFeedbackAtMs = if (feedback != null) nowMs else 0L,
                        )
                    } else {
                        val keepFeedback = feedback != null ||
                            (existing.actionFeedback != null && nowMs - existing.actionFeedbackAtMs < WidgetSnapshot.FEEDBACK_TTL_MS)
                        existing.copy(
                            recordingState = recState,
                            source = if (ble) "ble" else "mic",
                            deviceKind = if (!ble) "mic" else if (isBean) "bean" else "lr",
                            deviceName = boundName,
                            connected = connected,
                            todaySeconds = todayS,
                            actionFeedback = feedback ?: if (keepFeedback) existing.actionFeedback else null,
                            actionFeedbackAtMs = if (feedback != null) nowMs else if (keepFeedback) existing.actionFeedbackAtMs else 0L,
                        )
                    }
                },
                publish = { snapshot -> publishAllLocked(appCtx, snapshot) },
            )
        }.onFailure {
            Log.w("live-record", "widget syncNativeState failed: ${it.message}")
        }
    }

    internal fun updateProvider(
        context: Context,
        manager: AppWidgetManager,
        providerClass: Class<out AppWidgetProvider>,
        size: WidgetSize,
        snapshot: WidgetSnapshot,
    ) {
        val ids = manager.getAppWidgetIds(ComponentName(context, providerClass))
        if (ids.isEmpty()) return
        val strings = loadStrings(context)
        val spec = WidgetPresentation.render(snapshot, size, System.currentTimeMillis(), strings)
        for (appWidgetId in ids) {
            val views = buildRemoteViews(context, size, spec, appWidgetId)
            manager.updateAppWidget(appWidgetId, views)
        }
    }

    internal fun loadStrings(context: Context): WidgetStrings = WidgetStrings(
        statusRecording = context.getString(R.string.widget_status_recording),
        statusPaused = context.getString(R.string.widget_status_paused),
        statusIdle = context.getString(R.string.widget_status_idle),
        statusBeanIdle = context.getString(R.string.widget_status_bean_idle),
        statusDisconnected = context.getString(R.string.widget_status_disconnected),
        statusBeanDisconnected = context.getString(R.string.widget_status_bean_disconnected),
        statusStopped = context.getString(R.string.widget_status_stopped),
        statusSignedOut = context.getString(R.string.widget_status_signed_out),
        btnStart = context.getString(R.string.widget_btn_start),
        btnStop = context.getString(R.string.widget_btn_stop),
        btnPause = context.getString(R.string.widget_btn_pause),
        btnResume = context.getString(R.string.widget_btn_resume),
        btnSignIn = context.getString(R.string.widget_btn_sign_in),
        noConversations = context.getString(R.string.widget_no_conversations),
        noConversationsHint = context.getString(R.string.widget_no_conversations_hint),
        signedOutHint = context.getString(R.string.widget_signed_out_hint),
        untitledConversation = context.getString(R.string.widget_untitled),
        ongoingSummary = context.getString(R.string.widget_ongoing_summary),
        pendingSummary = context.getString(R.string.widget_pending_summary),
        updatedPrefix = context.getString(R.string.widget_updated_prefix),
        notUpdated = context.getString(R.string.widget_not_updated),
        anomalyLowBattery = { pct -> context.getString(R.string.widget_anomaly_low_battery, pct) },
        anomalyChargeIssue = context.getString(R.string.widget_anomaly_charge_issue),
        anomalyUploadBlocked = context.getString(R.string.widget_anomaly_upload_blocked),
        anomalyUploadFailing = context.getString(R.string.widget_anomaly_upload_failing),
        anomalyRecorderBacklog = { min ->
            if (min > 0) context.getString(R.string.widget_anomaly_recorder_backlog, min)
            else context.getString(R.string.widget_anomaly_backlog_generic)
        },
        anomalyPhoneBacklog = { pieces ->
            if (pieces > 0) context.getString(R.string.widget_anomaly_phone_backlog, pieces)
            else context.getString(R.string.widget_anomaly_backlog_generic)
        },
        formatDuration = { sec ->
            val m = maxOf(0, sec) / 60
            val h = m / 60
            val rem = m % 60
            if (h > 0) context.getString(R.string.notice_hours_minutes, h, rem)
            else context.getString(R.string.notice_minutes, m)
        },
        formatSpeakersCount = { n -> context.getString(R.string.live_summary_speakers, n) },
    )

    private fun openAppIntent(context: Context, deepLink: String, requestCode: Int): PendingIntent {
        val intent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(LiveSummaryPushReceiver.EXTRA_DEEP_LINK, deepLink)
        }
        return PendingIntent.getActivity(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }

    private fun toggleIntent(context: Context, requestCode: Int): PendingIntent {
        val intent = Intent(context, AllDayRecWidgetActionReceiver::class.java).apply {
            action = AllDayRecWidgetActionReceiver.ACTION_TOGGLE
        }
        return PendingIntent.getBroadcast(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }

    private fun buildRemoteViews(
        context: Context,
        size: WidgetSize,
        spec: WidgetRenderSpec,
        appWidgetId: Int,
    ): RemoteViews {
        val layoutId = when (size) {
            WidgetSize.SMALL -> R.layout.widget_small
            WidgetSize.MEDIUM -> R.layout.widget_medium
            WidgetSize.LARGE -> R.layout.widget_large
        }
        val views = RemoteViews(context.packageName, layoutId)
        views.setTextViewText(R.id.widget_status, spec.statusLabel)
        views.setTextViewText(R.id.widget_today, spec.todayDuration)
        views.setViewVisibility(R.id.widget_today, if (spec.todayDuration.isNotEmpty()) View.VISIBLE else View.GONE)

        views.setTextViewText(R.id.widget_button, spec.buttonLabel)
        views.setInt(
            R.id.widget_button,
            "setBackgroundResource",
            if (spec.isRecording) R.drawable.widget_btn_stop_bg else R.drawable.widget_btn_start_bg,
        )
        views.setOnClickPendingIntent(
            R.id.widget_button,
            if (spec.signedIn) toggleIntent(context, appWidgetId * 10 + 1)
            else openAppIntent(context, "alldayrec://live", appWidgetId * 10 + 1),
        )

        views.setOnClickPendingIntent(
            R.id.widget_root,
            openAppIntent(context, spec.primaryDeepLink, appWidgetId * 10 + 2),
        )

        // Anomaly badge: strictly hidden when normal.
        if (spec.anomalyLabel != null) {
            views.setTextViewText(R.id.widget_anomaly, spec.anomalyLabel)
            views.setViewVisibility(R.id.widget_anomaly, View.VISIBLE)
        } else {
            views.setViewVisibility(R.id.widget_anomaly, View.GONE)
        }

        // Transient action feedback (e.g., bean disconnected, never fell back to phone mic).
        if (spec.feedback != null) {
            views.setTextViewText(R.id.widget_feedback, spec.feedback)
            views.setViewVisibility(R.id.widget_feedback, View.VISIBLE)
        } else {
            views.setViewVisibility(R.id.widget_feedback, View.GONE)
        }

        views.setTextViewText(R.id.widget_updated, spec.updatedLabel)
        views.setViewVisibility(R.id.widget_updated, if (spec.updatedLabel.isNotEmpty()) View.VISIBLE else View.GONE)

        when (size) {
            WidgetSize.SMALL -> {
                views.setTextViewText(R.id.widget_title, spec.title)
            }
            WidgetSize.MEDIUM -> {
                views.setTextViewText(R.id.widget_title, spec.title)
                views.setTextViewText(R.id.widget_summary, spec.summary)
                if (!spec.speakersLine.isNullOrBlank()) {
                    views.setTextViewText(R.id.widget_speakers, spec.speakersLine)
                    views.setViewVisibility(R.id.widget_speakers, View.VISIBLE)
                } else {
                    views.setViewVisibility(R.id.widget_speakers, View.GONE)
                }
            }
            WidgetSize.LARGE -> {
                val rowContainers = intArrayOf(R.id.widget_row_0, R.id.widget_row_1, R.id.widget_row_2, R.id.widget_row_3)
                val rowTitles = intArrayOf(R.id.widget_row_0_title, R.id.widget_row_1_title, R.id.widget_row_2_title, R.id.widget_row_3_title)
                val rowSummaries = intArrayOf(R.id.widget_row_0_summary, R.id.widget_row_1_summary, R.id.widget_row_2_summary, R.id.widget_row_3_summary)
                val rowTimes = intArrayOf(R.id.widget_row_0_time, R.id.widget_row_1_time, R.id.widget_row_2_time, R.id.widget_row_3_time)

                if (spec.rows.isEmpty()) {
                    views.setTextViewText(R.id.widget_empty, if (spec.signedIn) spec.summary else spec.summary)
                    views.setViewVisibility(R.id.widget_empty, View.VISIBLE)
                    for (id in rowContainers) views.setViewVisibility(id, View.GONE)
                } else {
                    views.setViewVisibility(R.id.widget_empty, View.GONE)
                    for (i in rowContainers.indices) {
                        if (i < spec.rows.size) {
                            val row = spec.rows[i]
                            views.setViewVisibility(rowContainers[i], View.VISIBLE)
                            views.setTextViewText(rowTitles[i], row.title)
                            views.setTextViewText(rowSummaries[i], row.summary)
                            views.setTextViewText(rowTimes[i], row.timeLabel)
                            views.setOnClickPendingIntent(
                                rowContainers[i],
                                openAppIntent(context, row.deepLink, appWidgetId * 10 + 3 + i),
                            )
                        } else {
                            views.setViewVisibility(rowContainers[i], View.GONE)
                        }
                    }
                }
            }
        }
        return views
    }
}

abstract class BaseAllDayRecWidgetProvider(private val size: WidgetSize) : AppWidgetProvider() {
    override fun onUpdate(context: Context, appWidgetManager: AppWidgetManager, appWidgetIds: IntArray) {
        WidgetSnapshotStore.loadAndPublish(context) { snapshot ->
            AllDayRecWidgetUpdater.updateProvider(context, appWidgetManager, this::class.java, size, snapshot)
        }
    }
}

class AllDayRecSmallWidgetProvider : BaseAllDayRecWidgetProvider(WidgetSize.SMALL)
class AllDayRecMediumWidgetProvider : BaseAllDayRecWidgetProvider(WidgetSize.MEDIUM)
class AllDayRecLargeWidgetProvider : BaseAllDayRecWidgetProvider(WidgetSize.LARGE)

/** Non-exported receiver handling widget Start/Stop/Resume taps without ever falling back to phone mic. */
class AllDayRecWidgetActionReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_TOGGLE = "com.suyiiyii.live_record.ACTION_WIDGET_TOGGLE"
    }

    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != ACTION_TOGGLE) return
        val appCtx = context.applicationContext ?: context
        if (WidgetSnapshotStore.isFrozen()) return
        val guard = WidgetSnapshotStore.currentToken(appCtx)
        val prefs = RecordingAccount.prefs(appCtx)
        val signedIn = RecordingAccount.scope(appCtx) != QueueIdentity.OFF && prefs.uploadTarget() != null
        val existingSnap = WidgetSnapshotStore.load(appCtx)
        val status = RecorderService.status(RecordingAccount.chunks(appCtx), prefs)
        val (prefsSource, expectedSourceGen) = WidgetSourceGuard.current(prefs)
        val boundName = (status["tag"] as? String) ?: prefs.getString("bleName", null)
        val connected = status["connected"] == true
        val running = status["running"] == true
        val hw = status["hw"] as? Map<*, *> ?: emptyMap<Any?, Any?>()
        val hwRecording = hw["recording"] == true
        val nowMs = System.currentTimeMillis()
        val paused = connected && ((status["pausedUntil"] as? Number)?.toLong() ?: 0L) > nowMs

        when (val plan = WidgetTogglePlanner.plan(
            signedIn = signedIn,
            source = prefsSource,
            boundName = boundName,
            connected = connected,
            running = running,
            hwRecording = hwRecording,
            paused = paused,
            snapshotSource = existingSnap.takeIf { it.signedIn }?.source,
            activeSource = status["source"] as? String,
        )) {
            WidgetTogglePlan.NeedSignIn -> {
                openApp(appCtx, "alldayrec://live")
            }
            is WidgetTogglePlan.Reject -> {
                val msg = when (plan.reasonCode) {
                    "beanNotConnected" -> appCtx.getString(R.string.widget_feedback_bean_disconnected)
                    "noRecorderBound" -> appCtx.getString(R.string.widget_feedback_no_recorder)
                    "sourceUnknown" -> appCtx.getString(R.string.widget_feedback_source_unknown)
                    else -> appCtx.getString(R.string.widget_feedback_recorder_disconnected)
                }
                AllDayRecWidgetUpdater.syncNativeState(appCtx, feedback = msg, expectedGuard = guard)
            }
            WidgetTogglePlan.StopMic -> {
                val stopped = runCatching { appCtx.startService(RecordingAccount.intent(appCtx).setAction("stopMic")); true }
                    .onFailure { Log.w("live-record", "widget stop mic failed: ${it.message}") }
                    .getOrDefault(false)
                if (!stopped) {
                    AllDayRecWidgetUpdater.syncNativeState(
                        appCtx,
                        feedback = appCtx.getString(R.string.widget_feedback_open_app_to_start),
                        expectedGuard = guard,
                    )
                    openApp(appCtx, "alldayrec://widget/toggle")
                } else {
                    AllDayRecWidgetUpdater.syncNativeState(appCtx, feedback = null, expectedGuard = guard)
                }
            }
            WidgetTogglePlan.StartMic -> {
                val hasMic = appCtx.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
                if (!hasMic) {
                    AllDayRecWidgetUpdater.syncNativeState(
                        appCtx,
                        feedback = appCtx.getString(R.string.widget_feedback_no_mic_permission),
                        expectedGuard = guard,
                    )
                    openApp(appCtx, "alldayrec://widget/toggle")
                    return
                }
                val startIntent = RecordingAccount.intent(appCtx).apply {
                    putExtra("widgetStart", true)
                    putExtra("expectedSource", "mic")
                    putExtra("expectedSourceGen", expectedSourceGen)
                    putExtra("expectedClearGen", guard.second)
                    putExtra("device", prefs.getString("device", "phone") ?: "phone")
                    putExtra("source", "mic")
                    putExtra("foreground", prefs.getInt("foreground", 5))
                    putExtra("background", prefs.getInt("background", 20))
                    putExtra("screenOff", prefs.getInt("screenOff", 60))
                    putExtra("nonce", System.currentTimeMillis())
                }
                // Stage 1: Android 14+ restricts background microphone FGS starts; surface visible feedback
                // and fall back to opening the app so the user can start in the foreground.
                val started = runCatching { appCtx.startForegroundService(startIntent); true }
                    .onFailure { Log.w("live-record", "widget startForegroundService refused: ${it.message}") }
                    .getOrDefault(false)
                if (!started) {
                    AllDayRecWidgetUpdater.syncNativeState(
                        appCtx,
                        feedback = appCtx.getString(R.string.widget_feedback_open_app_to_start),
                        expectedGuard = guard,
                    )
                    openApp(appCtx, "alldayrec://widget/toggle")
                } else {
                    AllDayRecWidgetUpdater.syncNativeState(appCtx, feedback = null, expectedGuard = guard)
                }
            }
            WidgetTogglePlan.BeanStart -> {
                val b = RecorderService.bean
                if (b == null || !b.connected) {
                    AllDayRecWidgetUpdater.syncNativeState(appCtx, feedback = appCtx.getString(R.string.widget_feedback_bean_disconnected), expectedGuard = guard)
                } else {
                    b.control(BeanSync.Action.START, 0) {
                        AllDayRecWidgetUpdater.syncNativeState(appCtx, feedback = null, expectedGuard = guard)
                    }
                }
            }
            WidgetTogglePlan.BeanStop -> {
                val b = RecorderService.bean
                if (b == null || !b.connected) {
                    AllDayRecWidgetUpdater.syncNativeState(appCtx, feedback = appCtx.getString(R.string.widget_feedback_bean_disconnected), expectedGuard = guard)
                } else {
                    b.control(BeanSync.Action.STOP, 0) {
                        AllDayRecWidgetUpdater.syncNativeState(appCtx, feedback = null, expectedGuard = guard)
                    }
                }
            }
            WidgetTogglePlan.BeanResume -> {
                val b = RecorderService.bean
                if (b == null || !b.connected) {
                    AllDayRecWidgetUpdater.syncNativeState(appCtx, feedback = appCtx.getString(R.string.widget_feedback_bean_disconnected), expectedGuard = guard)
                } else {
                    b.control(BeanSync.Action.RESUME, 0) {
                        AllDayRecWidgetUpdater.syncNativeState(appCtx, feedback = null, expectedGuard = guard)
                    }
                }
            }
            WidgetTogglePlan.BleStartLink -> {
                RecorderService.relink(appCtx)
                AllDayRecWidgetUpdater.syncNativeState(appCtx, feedback = null, expectedGuard = guard)
            }
            WidgetTogglePlan.BlePause -> {
                RecorderService.pause(CaptureUploadStore.effective(prefs).pauseS)
                AllDayRecWidgetUpdater.syncNativeState(appCtx, feedback = null, expectedGuard = guard)
            }
            WidgetTogglePlan.BleResume -> {
                RecorderService.pause(0)
                AllDayRecWidgetUpdater.syncNativeState(appCtx, feedback = null, expectedGuard = guard)
            }
        }
    }

    private fun openApp(context: Context, deepLink: String) {
        runCatching {
            val i = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                putExtra(LiveSummaryPushReceiver.EXTRA_DEEP_LINK, deepLink)
            }
            context.startActivity(i)
        }.onFailure {
            Log.w("live-record", "widget openApp failed ($deepLink): ${it.message}")
        }
    }
}
