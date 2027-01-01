package com.suyiiyii.live_record

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.SharedPreferences
import android.content.pm.ServiceInfo
import android.media.AudioManager
import android.os.IBinder
import android.os.PowerManager
import android.os.Process
import android.util.Log
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** What the app shows, said as a code and its values for the app to word in the phone's language (recorder_status.dart
 *  nativeText): a link state, a note, a firmware update's step. */
fun say(code: String, vararg kv: Pair<String, Any?>): Map<String, Any?> = mapOf("code" to code, *kv)

/** Runs each step, one that throws logged and the rest run all the same (the service's 2 s thread: a fast transfer's
 *  wait for BLE, then the notification). */
fun eachAlone(vararg steps: () -> Unit) = steps.forEach { try { it() } catch (e: Exception) { Log.w("live-record", "2 s thread: $e") } }

/** Recheck on delivery as well: a queued foreground start can arrive after sign-out. */
internal fun SharedPreferences.uploadTarget() = UploadTarget.from(getString("server", null), getString("token", null))

/** Foreground service that owns recording and uploading, so neither needs the Flutter UI alive. Uploading does not
 *  depend on recording: after a stop (or a launch, or a kill, with pieces left) the service stays up as a dataSync
 *  service until the queue is empty, sends the end signal after the last piece and stops itself.
 *  START_STICKY: when the system kills the process the service comes back with a null intent and
 *  resumes from the config saved in SharedPreferences, noting the interruption. */
class RecorderService : Service() {
    companion object {
        // Android retains sound settings on existing channels across upgrades.
        const val CHANNEL = "live_record_silent_v2"
        private var activeService: RecorderService? = null

        /** Method-channel calls and service lifecycle transitions are serialized on the main thread. */
        internal fun removeRecorder(ctx: android.content.Context) {
            if (link != null || bean != null) activeService?.stopRecording(RecordingAccount.prefs(ctx), RecordingAccount.chunks(ctx))
        }

        internal fun detach() {
            activeService?.retireAccount()
            talk = null
            talkAt = 0
            LiveSummaryStore.clearAll()
            markedAt = 0
            interruptedAt = 0
            startedAt = 0
            Uploader.watchedUntil = 0
        }

        /** Triggers an immediate foreground notification refresh when the service is active; returns true if running. */
        internal fun refreshLiveSummary(): Boolean {
            val svc = activeService ?: return false
            return svc.refreshIfForeground()
        }
        @Volatile var slicer: Slicer? = null
        @Volatile var uploader: Uploader? = null
        @Volatile var link: BleLink? = null  // the BLE recorder, when it is the source instead of the microphone
        @Volatile var bean: BeanLink? = null  // or a D3200 recorder bean (Bean.kt)
        @Volatile var interruptedAt: Long = 0
        @Volatile var foregroundApp = true
        /** The device's conversation from the latest upload's answer (`talk`, SU-776), and when it came (wall ms). */
        @Volatile var talk: org.json.JSONObject? = null
        @Volatile var talkAt = 0L
        /** Latest finalized silent live summary (from FCM data-only push or upload-response fallback). */
        @Volatile var liveSummary: LiveSummaryPayload? = null
        @Volatile var markedAt = 0L  // the notification's 标记这一刻, last pressed (wall ms)
        /** 设置 › 锁屏显示对话内容 (prefs glance; MainActivity "glance"): show the conversation on the lock screen. */
        @Volatile var glance = false
        /** True once this process has explicitly synced `glance` from Flutter, account switch, or service start. */
        @Volatile var glanceKnown = false
        @Volatile var startedAt = 0L  // this recording's start (wall ms), the notification's elapsed time
        const val TALK_MS = 180_000L  // an answer older than this (no uploads: offline, stopped) is not shown
        const val LOW_BATTERY = 20  // the recorder's battery at or below this is said first
        const val PAUSE_S = 300  // the notification's and the lock screen's 暂停 5 分钟

        /** 暂停 the connected recorder for `s` seconds (0: go on now): an LR board, or a bean (BeanLink.pause); false:
         *  none to pause (the microphone, nothing connected: a bean's ask would wait for its next session). */
        fun pause(s: Int): Boolean {
            link?.let { return runCatching { it.pause(s) }.isSuccess }  // throws when the board is out of reach
            bean?.let { return it.control(if (s == 0) BeanSync.Action.RESUME else BeanSync.Action.PAUSE, s) }
            return false
        }

        /** 标记这一刻: a mark in the device log at this moment, as a bean's double tap is (BeanSync: kind mark). */
        fun mark(now: Long = System.currentTimeMillis()) {
            markedAt = now
            DeviceLog.app(DeviceLog.mine(), "mark", "手机上标记", fields = mapOf("from" to "notification"), at = now)
        }

        /** The conversation line (SU-776): 对话中 · 2 人 · 已说 3 分钟 and the newest topic, or 已生成纪要 · 2 条待办 for a
         *  while after it closed; null: none, or the answer too old. As the lock screen's on iOS (LiveActivity.swift). */
        fun talkLine(t: org.json.JSONObject?, at: Long, now: Long, str: (Int, Array<out Any?>) -> String): String? {
            fun s(id: Int, vararg a: Any?) = str(id, a)
            if (t == null || now - at > TALK_MS) return null
            return when (t.optString("state")) {
                "going" -> {
                    val people = t.optInt("people"); val min = maxOf(1, t.optInt("speech_s") / 60)
                    listOfNotNull(s(R.string.talk_going), if (people > 0) s(R.string.talk_people, people) else null, s(R.string.talk_said, min))
                        .joinToString(" · ") + (t.optString("topic").takeIf { it.isNotEmpty() && !t.isNull("topic") }?.let { "\n$it" } ?: "")
                }
                "done" -> if (!t.optBoolean("summarized")) s(R.string.talk_summarizing)
                    else t.optInt("todos").let { n -> s(R.string.talk_done) + if (n > 0) " · " + s(R.string.talk_todos, n) else "" }
                else -> null
            }
        }

        /** What goes first, over the notice()'s title: a pause (已暂停录音 · 还剩 4 分钟) or the recorder's low battery. */
        fun headline(s: Map<String, Any?>, now: Long, str: (Int, Array<out Any?>) -> String, lowBatteryPct: Int = LOW_BATTERY): String? {
            val paused = (s["pausedUntil"] as Long? ?: 0L) - now
            if (s["running"] == true && paused > 0) return str(R.string.notice_paused_title, arrayOf((paused + 59_999) / 60_000))
            val battery = (s["hw"] as Map<*, *>?)?.get("battery") as Number?
            if (s["running"] == true && s["connected"] == true && battery != null && battery.toInt() <= lowBatteryPct)
                return str(R.string.notice_battery_low, arrayOf(battery))
            return null
        }
        /** Active phone-microphone capture snapshot; null whenever BLE is active or not recording. */
        fun activeMicCapture(): ActiveCaptureParams? =
            if (slicer != null && link == null && bean == null) slicer?.activeCapture else null

        /** Reports phone-mic `hw.capture_upload` status to `/api/device-status` when pure mic recording is active. */
        fun reportPhoneStatus(prefs: SharedPreferences) {
            if (activeMicCapture() == null) return
            val deviceName = prefs.getString("device", "phone") ?: "phone"
            uploader?.report(deviceName, emptyMap())
        }

        /** Dynamic pause button label aligned with `capture_upload.pause_s`. */
        fun pauseActionLabel(pauseS: Int, defaultLabel: String, isZh: Boolean): String {
            if (pauseS == 300) return defaultLabel
            if (pauseS % 60 == 0) {
                val mins = pauseS / 60
                return if (isZh) "暂停 $mins 分钟" else "Pause $mins min"
            }
            return if (isZh) "暂停 $pauseS 秒" else "Pause $pauseS s"
        }

        fun status(dir: File, prefs: SharedPreferences? = null): Map<String, Any?> {
            val q = Uploader.queue(dir)
            val l = link; val b = bean
            val micActive = slicer != null && l == null && b == null
            return mapOf(
                "running" to (slicer != null), "uploading" to (uploader != null), "files" to slicer?.files, "slice" to slicer?.sliceS(),
                "micQuietMs" to slicer?.input?.quietMs, "error" to slicer?.error, "sent" to uploader?.sent, "note" to uploader?.note,
                "pending" to q.size, "pendingBytes" to q.sumOf { it.length() }, "oldest" to q.firstOrNull()?.let(Uploader::startMs),
                "interruptedAt" to if (interruptedAt > 0) interruptedAt else null, "link" to (l?.state ?: b?.state),
                "connected" to (l?.authorized() == true && l.state["code"] == "connected" || b?.connected == true), "tag" to slicer?.tag, "hw" to (l?.hw ?: b?.hw),
                "dfu" to Dfu.state, "dfuBusy" to Dfu.busy, "source" to (if (slicer == null) null else if (l != null || b != null) "ble" else "mic"), "wifiNote" to b?.wifiNote, "wifiStep" to b?.wifiStep, "lastSync" to l?.syncNote,
                "syncDone" to (l?.syncDoneKb ?: b?.syncDoneKb), "syncTotal" to (l?.syncTotalKb ?: b?.syncTotalKb), "syncLive" to l?.syncLiveKb, "sync" to (l?.ledger ?: b?.ledger), "pausedUntil" to (l?.pausedUntil ?: b?.pausedUntil),
                "listen" to link?.listening?.lines,
                "todayS" to RecordingToday.seconds(dir, prefs = prefs, useTrackedActive = micActive),
                "captureUpload" to CaptureUploadStore.statusReport(prefs, activeMicCapture()))
        }

        /** A firmware update ended (Dfu.kt): the BLE link back at once, set up as the last start left it, as the home
         *  page's ticker would bring it (on iOS the ticker does not run in the background: 18 min without LIVE).
         *  From the background the system may refuse a foreground service start: the ticker is left to it then. */
        fun relink(ctx: Context) {
            val p = RecordingAccount.prefs(ctx)
            if (slicer != null || p.getString("source", "mic") != "ble" || p.uploadTarget() == null) return
            val i = RecordingAccount.intent(ctx).putExtra("nonce", System.currentTimeMillis())
            for (k in listOf("device", "source")) i.putExtra(k, p.getString(k, null))
            for (k in listOf("foreground", "background", "screenOff")) i.putExtra(k, p.getInt(k, 20))
            try { ctx.startForegroundService(i) } catch (e: Exception) { Log.w("live-record", "relink after dfu: $e") }
        }

        /** The recorder's card when it does not record to it, as recorder_status.dart cardState says it: store an errno,
         *  total_kb 0 when none mounted this boot (no card, or one not seated: -19, a mount that timed out -116). */
        fun cardLine(store: Int?, totalKb: Long?, card: String? = null): Int? = when {
            store == null || store == 0 -> null
            store == -28 -> R.string.card_full
            store == -16 -> R.string.card_busy
            card == "blank" || card == "formatting" -> R.string.card_blank  // a card with no file system (Ble.card)
            card == "foreign" -> R.string.card_foreign  // GPT, or a volume the board cannot mount
            (totalKb ?: 0L) == 0L -> R.string.card_none
            else -> R.string.card_error
        }

        const val BACKLOG_MS = 120_000L  // a piece waiting longer (the longest slice is 60 s, then its upload) is a backlog

        /** A code from say() in words, as recorder_status.dart nativeText says it: the ones the notification shows (the
         *  link's and the upload's). [str]: getString. */
        fun said(v: Map<*, *>?, str: (Int, Array<out Any?>) -> String): String? {
            fun s(id: Int, vararg a: Any?) = str(id, a)
            return when (v?.get("code") ?: return null) {
                "scanning" -> v["name"]?.let { s(R.string.link_scanning_name, it) } ?: s(R.string.link_scanning)
                "bluetoothOff" -> s(R.string.link_bluetooth_off)
                "unbound" -> s(R.string.link_unbound)
                "kicked" -> s(R.string.link_kicked)
                "elsewhere" -> s(R.string.link_elsewhere, v["name"])
                "bluetoothNotOn" -> s(R.string.link_bluetooth_not_on, v["s"])
                "scanFailed" -> s(R.string.link_scan_failed, v["err"], v["s"])
                "connectFailed" -> s(R.string.link_connect_failed, v["s"])
                "away" -> (v["lastSeen"] as Long?)?.let { s(R.string.link_away_since, SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date(it))) }
                    ?: s(R.string.link_away)
                "connecting" -> s(R.string.link_connecting)
                "mtu" -> s(R.string.link_mtu)
                "pairing" -> s(R.string.link_pairing)
                "pairingFailed" -> s(R.string.link_pairing_failed)
                "services" -> s(R.string.link_services)
                "clock" -> s(R.string.link_clock)
                "status" -> s(R.string.link_status)
                "joining" -> s(R.string.link_joining)
                "connected" -> s(R.string.link_connected)
                "encrypting" -> s(R.string.link_encrypting)
                "beanIdle" -> s(R.string.link_bean_idle)
                "beanWifi" -> s(R.string.link_bean_wifi)
                "linkError" -> s(R.string.link_error, v["detail"])
                "rejected" -> s(R.string.note_rejected)
                "uploadFailed" -> s(R.string.note_upload_failed, v["detail"])
                "endFailed" -> s(R.string.note_end_failed, v["detail"])
                "archiveFailed" -> s(R.string.note_archive_failed, v["detail"])
                else -> "${v["code"]}"
            }
        }

        const val CHARGE_FULL_MIN_BATTERY_PCT = 80
        const val CHARGE_FULL_MIN_MV = 3950

        /** Normalizes [charge] with legacy-firmware fallback: `'full'` with battery < 80% or 0 < mv < 3950 mV
         *  downgrades to `'usb_idle'` (plugged in, charging issue). */
        fun effectiveCharge(charge: String?, battery: Int? = null, mv: Int? = null): String? {
            if (charge == "full") {
                val pctLow = battery != null && battery < CHARGE_FULL_MIN_BATTERY_PCT
                val mvLow = mv != null && mv > 0 && mv < CHARGE_FULL_MIN_MV
                if (pctLow || mvLow) return "usb_idle"
            }
            return charge
        }

        /** Idle recording title when nobody is speaking: shows today's recorded duration instead of "running silently". */
        fun todayRecordingTitle(todayS: Int, str: (Int, Array<out Any?>) -> String): String {
            val mins = maxOf(0, todayS) / 60
            val h = mins / 60
            val m = mins % 60
            return if (h > 0) str(R.string.recording_today_hm, arrayOf(h, m))
            else str(R.string.recording_today_m, arrayOf(m))
        }

        /** Pure status-line planner for idle recording, issues/backlog second line, and lock-screen public fallback. */
        data class StatusDisplay(
            val idleTitle: String,
            val idleBody: String,
            val issueLine: String?,
            val uploadStalled: Boolean,
            val publicTitle: String,
            val publicBody: String,
        )

        fun buildStatusDisplay(
            s: Map<String, Any?>,
            now: Long = System.currentTimeMillis(),
            str: (Int, Array<out Any?>) -> String,
            pendingAgeS: Int = 120,
            pendingAgeExplicit: Boolean = false,
            lowBatteryPct: Int = LOW_BATTERY,
        ): StatusDisplay {
            fun t(id: Int, vararg a: Any?) = str(id, a)
            val running = s["running"] == true
            val (noticeTitle, noticeBody) = notice(s, now, str, pendingAgeS = pendingAgeS, pendingAgeExplicit = pendingAgeExplicit)
            val head = headline(s, now, str, lowBatteryPct = lowBatteryPct)
            val noteMap = s["note"] as Map<*, *>?
            val noteCode = noteMap?.get("code") as String?
            val noteText = said(noteMap, str)
            val errorText = (s["error"] as String?)?.let {
                t(R.string.notice_recording_error, if (it == "storageFull") t(R.string.storage_full) else it)
            }
            val oldest = s["oldest"] as Long?
            val phoneBacklog = oldest != null && (if (pendingAgeExplicit) now - oldest >= pendingAgeS * 1000L else now - oldest > BACKLOG_MS)
            val backlogText = if (phoneBacklog) t(R.string.notice_pending, s["pending"]) else null

            val ble = s["source"] == "ble"
            val connected = s["connected"] == true
            val linkCode = (s["link"] as Map<*, *>?)?.get("code") as String?
            val sync = s["sync"] as Map<*, *>? ?: emptyMap<String, Any?>()
            val owedS = (sync["owed_s"] as Number?)?.toLong() ?: 0L
            val totalKb = (sync["total_kb"] as Number?)?.toLong() ?: 0L
            val phase = sync["phase"] as String?
            val hasRecorderSync = owedS > 0L || totalKb > 0L || phase == "stuck" || phase == "wifi"
            val disconnectedBle = running && ble && !connected
            val beanIdle = running && ble && linkCode == "beanIdle"

            val hw = (s["hw"] as Map<*, *>?).takeIf { connected || phase in setOf("catching", "wifi", "stuck") }
            val cardIssue = cardLine(
                (hw?.get("store") as Number?)?.toInt(),
                (hw?.get("total_kb") as Number?)?.toLong(),
                hw?.get("card") as String?,
            )?.let { t(it) }
            val batt = (hw?.get("battery") as Number?)?.toInt()
            val mv = (hw?.get("mv") as Number?)?.toInt()
            val chargeAnomaly = if (effectiveCharge(hw?.get("charge") as String?, batt, mv) == "usb_idle") {
                t(R.string.charge_anomaly)
            } else {
                null
            }

            val uploadStalled = noteCode in setOf(
                "uploadFailed", "uploadUnauthorized", "uploadRefused", "rejected", "endFailed", "archiveFailed",
            ) || phoneBacklog

            // Build concise issue line for the second line when a conversation summary is active.
            val issues = LinkedHashSet<String>()
            if (errorText != null) issues += errorText
            if (head != null) issues += head
            if (disconnectedBle || beanIdle || hasRecorderSync) issues += noticeTitle
            if (noteText != null) issues += noteText
            if (cardIssue != null) issues += cardIssue
            if (chargeAnomaly != null) issues += chargeAnomaly
            if (backlogText != null) issues += backlogText
            val issueLine = issues.joinToString(" · ").ifBlank { null }

            val todayS = (s["todayS"] as Number?)?.toInt() ?: 0
            val (idleTitle, idleBody) = when {
                !running -> noticeTitle to noticeBody
                head != null -> head to noticeBody
                disconnectedBle || beanIdle || hasRecorderSync -> noticeTitle to noticeBody
                else -> todayRecordingTitle(todayS, str) to noticeBody
            }

            val publicTitle = if (running) t(R.string.notice_public_recording) else t(R.string.notice_public_uploading)
            return StatusDisplay(
                idleTitle = idleTitle,
                idleBody = idleBody,
                issueLine = issueLine,
                uploadStalled = uploadStalled,
                publicTitle = publicTitle,
                publicBody = "",
            )
        }

        /** The notification for a status(): title and text, as the app's status sheet puts it (home.dart _bleBody). The BLE
         *  recorder's battery only while connected: the last read stays in hw after the link is gone. [str]: getString. */
        fun notice(s: Map<String, Any?>, now: Long = System.currentTimeMillis(), str: (Int, Array<out Any?>) -> String,
                   pendingAgeS: Int = 120, pendingAgeExplicit: Boolean = false): Pair<String, String> {
            fun t(id: Int, vararg a: Any?) = str(id, a)
            val note = said(s["note"] as Map<*, *>?, str)
            if (s["running"] != true) return t(R.string.notice_uploading, s["pending"]) to (note ?: "")
            // the sync summary (BeanSync.ledger()), as the app's chip, card and device page read it (recorder_status.dart syncSpec)
            val y = s["sync"] as Map<*, *>? ?: emptyMap<String, Any?>()
            fun n(k: String) = (y[k] as Number?)?.toLong() ?: 0L
            val phase = y["phase"]; val done = n("done_kb"); val total = n("total_kb"); val owed = n("owed_s")
            fun time(sec: Long) = ((sec + 30) / 60).let { m -> if (m >= 60) t(R.string.notice_hours_minutes, m / 60, m % 60) else t(R.string.notice_minutes, m) }
            // a fast transfer waiting for Bluetooth (asked, between hotspots, on the way back): the link's own state, as
            // the chip (syncSpec's reading; a bean gone meanwhile: 正在找 …)
            val back = phase == "wifi" && s["connected"] != true && (s["wifiStep"] as Map<*, *>?)?.get("step") in setOf("asked", "reopen", "back")
            val title = when {
                s["source"] != "ble" -> t(R.string.notice_recording)
                back -> said(s["link"] as Map<*, *>?, str) ?: t(R.string.notice_starting)
                phase == "wifi" && total == 0L -> t(R.string.link_bean_wifi)  // from the tap to Bluetooth back, before the bytes
                // LIVE goes on while the backlog is read; before that only the file being recorded is waited for
                total > 0 -> if (phase == "wifi" || (s["link"] as Map<*, *>?)?.get("code") == "beanIdle")  // a bean's backlog: it is not recording
                    t(R.string.notice_bean_catching_up, done / 1024.0, total / 1024.0)
                else if (s["connected"] == true)
                    t(R.string.notice_live_catching_up, done / 1024.0, total / 1024.0)
                else t(R.string.notice_fetching_current, (s["syncLive"] as Long? ?: 0L) / 1024.0)
                owed > 0 -> listOfNotNull(t(R.string.notice_bean_behind, time(owed)),
                    when (y["held"]) { "live" -> t(R.string.notice_bean_held_live); "recording" -> t(R.string.notice_bean_held_recording); else -> t(R.string.notice_catching_up) },
                    (y["eta_s"] as Number?)?.toLong()?.takeIf { it > 0 }?.let { t(R.string.notice_bean_eta, time(it)) }).joinToString(" · ")
                phase == "stuck" -> t(R.string.notice_bean_behind, time(n("stuck_s"))) + " · " + t(R.string.notice_bean_stuck)
                else -> said(s["link"] as Map<*, *>?, str) ?: t(R.string.notice_starting)
            }
            val hw = (s["hw"] as Map<*, *>?).takeIf { s["connected"] == true || !back && phase in setOf("catching", "wifi", "stuck") }
            val paused = (s["pausedUntil"] as Long? ?: 0L) - now
            val oldest = s["oldest"] as Long?
            val batt = (hw?.get("battery") as Number?)?.toInt()
            val mv = (hw?.get("mv") as Number?)?.toInt()
            val charge = effectiveCharge(hw?.get("charge") as String?, batt, mv)
            return title to listOfNotNull(
                (s["error"] as String?)?.let { t(R.string.notice_recording_error, if (it == "storageFull") t(R.string.storage_full) else it) },
                note,
                if (paused > 0) t(R.string.notice_paused, (paused + 59_999) / 60_000) else null,
                hw?.get("battery")?.let { t(R.string.notice_battery, it) },
                mapOf(
                    "battery" to R.string.on_battery,
                    "charging" to R.string.charging,
                    "full" to R.string.charged,
                    "usb_idle" to R.string.charge_anomaly,
                )[charge]?.let { t(it) },
                cardLine((hw?.get("store") as Number?)?.toInt(), (hw?.get("total_kb") as Number?)?.toLong(), hw?.get("card") as String?)?.let { t(it) },
                if (oldest != null && (if (pendingAgeExplicit) now - oldest >= pendingAgeS * 1000L else now - oldest > BACKLOG_MS)) t(R.string.notice_pending, s["pending"]) else null,
                (s["interruptedAt"] as Long?)?.let { t(R.string.notice_interrupted, SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date(it))) },
            ).joinToString(" · ")
        }
    }

    private val screen = object : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) {
            val off = i.action == Intent.ACTION_SCREEN_OFF
            slicer?.screenOff = off
            DeviceLog.app(DeviceLog.mine(), if (off) "screen_off" else "screen_on", if (off) "手机熄屏" else "手机亮屏")
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        Ownership.migrate(RecordingAccount.prefs(this))
        activeService = this
        (getSystemService(NOTIFICATION_SERVICE) as NotificationManager)
            .createNotificationChannel(LiveSummaryNotificationPlanner.createSilentChannel(getString(R.string.recording_channel)))
        registerReceiver(screen, IntentFilter().apply { addAction(Intent.ACTION_SCREEN_OFF); addAction(Intent.ACTION_SCREEN_ON) })
        val prefs = RecordingAccount.prefs(this)
        glance = RecordingAccount.scope(this) != QueueIdentity.OFF && prefs.uploadTarget() != null
        glanceKnown = true
        DeviceLog.start(this, "录音服务启动")
        Thread {
            while (alive) {
                // a fast transfer's wait for BLE timed here: the link's own thread waits on a scan up to 10 min
                eachAlone({ bean?.wifiWait() }, { refresh() })
                Thread.sleep(2000)
            }
        }.apply { isDaemon = true }.start()
    }

    private var latestStart = 0

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        latestStart = startId
        if (intent != null && !RecordingAccount.current(this, intent)) {
            if (slicer != null || uploader != null) return START_STICKY
            finishUnusedStart(startId)
            return START_NOT_STICKY
        }
        val prefs = RecordingAccount.prefs(this)
        RecordingCopies.initialize(this, prefs, File(RecordingAccount.external(this), "recordings"))
        Log.i("live-record", "onStartCommand action=${intent?.action} extras=${intent?.extras != null} slicer=${slicer != null} pid=${Process.myPid()} lastPid=${prefs.getInt("pid", 0)}")
        val dir = RecordingAccount.chunks(this).apply { mkdirs() }
        if (intent?.action == "stop") {
            stopRecording(prefs, dir)
            return START_STICKY
        }
        if (intent?.action == "upload") {  // from the UI: pieces left (and maybe an end) after a kill or a lost network
            if (slicer == null) uploadOnly(prefs, dir, startId)
            return START_STICKY
        }
        if (intent?.action == "pause" || intent?.action == "mark") {  // the notification's buttons (SU-776)
            val defaultPause = CaptureUploadStore.effective(prefs).pauseS
            if (intent.action == "mark") mark() else pause(intent.getIntExtra("s", defaultPause))
            refresh()
            return START_STICKY
        }
        val account = prefs.uploadTarget()
        if (account == null) {
            prefs.edit().putBoolean("active", false).apply()
            finishUnusedStart(if (intent != null) startId else null)
            return START_NOT_STICKY
        }
        // a start from the UI carries a fresh nonce; after a kill the system restarts us with no intent or
        // redelivers the old one, so: same or no nonce while the last run was still active = we were killed
        val nonce = intent?.getLongExtra("nonce", 0L) ?: 0L
        if (nonce != 0L && nonce != prefs.getLong("nonce", 0L)) {
            interruptedAt = 0
            prefs.edit().putLong("nonce", nonce).apply()
        } else if (slicer == null && prefs.getBoolean("active", false) && prefs.getInt("pid", 0) != Process.myPid()) {
            interruptedAt = System.currentTimeMillis()
            Log.w("live-record", "restarted after being killed")
            DeviceLog.app(DeviceLog.mine(), "restart", "被系统结束后自动恢复录音", "warn")
        }
        val widgetStart = intent?.getBooleanExtra("widgetStart", false) == true
        val expectedSource = intent?.getStringExtra("expectedSource")
        val expectedGen = intent?.getLongExtra("expectedSourceGen", -1L) ?: -1L
        val expectedClearGen = intent?.getLongExtra("expectedClearGen", -1L) ?: -1L
        val allowed = WidgetSnapshotStore.withFreezeState { frozen, currentClearGen ->
            WidgetSourceGuard.validateAndApplyStart(
                prefs = prefs,
                widgetStart = widgetStart,
                expectedSource = expectedSource,
                expectedSourceGen = expectedGen,
                expectedClearGen = expectedClearGen,
                currentClearGen = currentClearGen,
                frozen = frozen,
            ) { prevSource, prevGen ->
                if (intent?.extras != null) {
                    val nextSource = intent.getStringExtra("source")
                    val bumpGen = nextSource != null && nextSource != prevSource
                    prefs.edit().apply {
                        for (k in listOf("device", "source")) putString(k, intent.getStringExtra(k))
                        if (bumpGen) putLong(WidgetSourceGuard.KEY_SOURCE_GEN, prevGen + 1L)
                        for (k in listOf("foreground", "background", "screenOff")) putInt(k, intent.getIntExtra(k, 20))
                    }.commit()
                    uploader?.refresh(account)  // a start tries a refused queue again
                    prefs.edit().remove("haltedAt").apply()
                }
            }
        }
        if (!allowed) {
            Log.w("live-record", "rejected stale widget start: expected=$expectedSource@$expectedGen clearGen=$expectedClearGen")
            AllDayRecWidgetUpdater.syncNativeState(this, feedback = getString(R.string.widget_feedback_source_unknown))
            finishUnusedStart(startId)
            return if (slicer != null || uploader != null) START_STICKY else START_NOT_STICKY
        }
        if (intent?.extras == null && !prefs.getBoolean("active", false)) {  // restarted after a kill while only uploading, or nothing to do
            // a store build uploads only when the person starts it (上传's 立即上传, a stop): the pieces wait for that
            if (BuildConfig.STORE) { background(); stopSelf() } else uploadOnly(prefs, dir)
            return START_STICKY
        }
        prefs.edit().putBoolean("active", true).putInt("pid", Process.myPid()).apply()
        val ble = WidgetSourceGuard.current(prefs).first == "ble"
        // Stage 2: Android 14+ can reject foreground microphone promotion inside onStartCommand.
        val fgError = runCatching {
            foreground(if (ble) ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE else ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            null
        }.getOrElse { it }
        if (fgError != null) {
            Log.w("live-record", "Stage 2 startForeground refused (ble=$ble): ${fgError.message}")
            prefs.edit().putBoolean("active", false).apply()
            AllDayRecWidgetUpdater.syncNativeState(this, feedback = getString(R.string.widget_feedback_open_app_to_start))
            stopSelfResult(startId)
            return START_NOT_STICKY
        }
        if (slicer == null) {
            Log.i("live-record", "starting slicer")
            startedAt = System.currentTimeMillis()
            val cu = CaptureUploadStore.effective(prefs)
            val deviceName = prefs.getString("device", "phone")!!
            val uploads = ensureUploader(prefs, dir)
            slicer = Slicer(dir, prefs.getInt("foreground", 5), prefs.getInt("background", 20), prefs.getInt("screenOff", 60), ble,
                getSystemService(AudioManager::class.java), deviceName,
                onPieceStart = { startMs -> RecordingToday.onActivePieceStart(startMs) },
                onPieceHandoff = { publish -> RecordingToday.handoffPublishedPiece(dir, prefs, publish) },
                captureGainDb = cu.phoneGainDb,
                requestedAudioSource = cu.androidAudioSource,
                opusBitrateBps = cu.opusBitrateBps,
                onCaptureReady = if (!ble) { { uploads.report(deviceName, emptyMap()) } } else null).also {
                it.foreground = foregroundApp
                it.screenOff = !(getSystemService(POWER_SERVICE) as PowerManager).isInteractive
                it.start()
            }
            prefs.edit().remove("end:${prefs.getString("endDevice", "")}").remove("endDevice").apply()
            // Capture the actual owners. A late BLE callback cannot update another recorder or its transport.
            val recording = checkNotNull(slicer)
            val piece = { n: Int -> recording.files += n }
            val tag = { name: String -> recording.tag = name }
            val report = { name: String, hw: Map<String, Any?> -> uploads.report(name, hw) }
            if (ble && Bean.isBean(prefs.getString("bleName", null))) {
                bean = BeanLink(this, prefs, dir, recording::sliceS, piece, tag, report).also { it.start() }
            } else if (ble) {
                link = BleLink(this, prefs, dir, File(RecordingAccount.external(this), "undated"),
                    recording::sliceS, piece, tag, report).also { it.start() }
            }
            refresh()  // recording now, not the upload foreground() saw a moment ago
            AllDayRecWidgetUpdater.syncNativeState(this, null)
        }
        return START_STICKY
    }

    private fun ensureUploader(prefs: android.content.SharedPreferences, dir: File): Uploader {
        uploader?.let { return it }
        val archive = File(RecordingAccount.external(this), "recordings")
        return Uploader(prefs, dir, prefs.getString("server", "")!!, prefs.getString("token", "")!!, prefs.getString("device", "phone")!!, archive, contentResolver)
            .also { uploader = it; it.start() }
    }

    /** The microphone goes now; the queue keeps uploading, the end signal goes after its last piece (Uploader.ends). */
    private fun stopRecording(prefs: android.content.SharedPreferences, dir: File) {
        val tag = slicer?.tag ?: ""  // the pieces' device: "" for the microphone's
        prefs.edit().putBoolean("active", false).putLong("end:$tag", System.currentTimeMillis()).putString("endDevice", tag).apply()
        link?.stop(); link = null
        bean?.stop(); bean = null
        slicer?.stop(); slicer = null
        RecordingToday.onActivePieceStart(0L)
        AllDayRecWidgetUpdater.syncNativeState(this, null)
        uploadOnly(prefs, dir)
    }

    /** An explicit foreground start still needs a notification if the queue emptied or the user signed out
     *  in transit. Never start the microphone, BLE or an uploader here. Do not stop a newer request. */
    private fun finishUnusedStart(startId: Int?) {
        if (startId == null) { background(); stopSelf(); return }
        if (shown == null) {
            try { foreground(ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC) }
            catch (e: Exception) { Log.w("live-record", "foreground start refused: $e") }
        }
        if (stopSelfResult(startId)) background()
    }

    /** Stays up while pieces or an end (Uploader.ends) are left and nothing records; then stops. A refused queue
     *  (Uploader.haltedAt) stops it too: Android 15+ gives a dataSync service 6 h a day, a refused queue would hold it
     *  for good; the app's "upload" brings it back once the halt is over or settings are saved. */
    private fun uploadOnly(prefs: SharedPreferences, dir: File, startId: Int? = null) {
        val left = { Uploader.queue(dir).isNotEmpty() || prefs.all.keys.any { it.startsWith("end:") } }
        if (prefs.uploadTarget() == null || !left()) { finishUnusedStart(startId); return }
        try { foreground(ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC) } catch (e: Exception) {  // Android 15+: the day's 6 h used up
            DeviceLog.app(DeviceLog.mine(), "upload_fgs_refused", "系统不让再开后台上传（${e.message}），" +
                "${Uploader.queue(dir).size} 块留在手机上，打开 App 后继续", "warn")
            background(); stopSelf(); return
        }
        val u = ensureUploader(prefs, dir)
        if (draining === u) return
        draining = u
        Thread {
            while (slicer == null && left() && u.running && u.target != null && u.haltedAt == 0L) Thread.sleep(2000)
            mainExecutor.execute {
                // A queued completion can run after a stop, a new start, or a switch back to the original scope.
                if (draining !== u || uploader !== u || activeService !== this) return@execute
                draining = null
                if (slicer != null || !u.running) return@execute
                if (u.haltedAt == 0L && u.target != null && left()) {
                    uploadOnly(prefs, dir)
                    return@execute
                }
                if (u.haltedAt > 0) DeviceLog.app(DeviceLog.mine(), "upload_halted_stop", "上传被拒，停止后台上传，" +
                    "${Uploader.queue(dir).size} 块留在手机上；保存设置后或 30 分钟后打开 App 时再试", "warn")
                u.retire()
                uploader = null
                if (stopSelfResult(latestStart)) background()
            }
        }.start()
    }

    /** Android 15+: the dataSync service ran its 6 h of the day (only uploading uses that type: recording is microphone
     *  or connectedDevice). It has a few seconds to stop, or the app is killed; the pieces stay for the next upload. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        DeviceLog.app(DeviceLog.mine(), "upload_fgs_timeout", "后台上传到了系统每天 6 小时的上限，停止上传，" +
            "${Uploader.queue(RecordingAccount.chunks(this)).size} 块留在手机上，打开 App 后继续", "warn", mapOf("type" to fgsType))
        uploader?.retire(); uploader = null
        draining = null
        background(); stopSelf()
    }

    private var draining: Uploader? = null
    @Volatile private var alive = true
    private var shown: Shown? = null  // what the notification says; null: not in the foreground

    /** What the foreground notification displays: either an on-demand silent live summary or minimal silent keep-alive. */
    private data class Shown(
        val spec: LiveSummaryNotificationSpec,
        val paused: Boolean,
        val pausable: Boolean,
        val pauseS: Int,
        val marked: String?,
        val uploadingOnly: Boolean,
    )

    private fun activeLiveSummary(nowSec: Long): LiveSummaryPayload? {
        if (!glance) return null
        return LiveSummaryStore.resolveTalkForDisplay(talk, nowSec, talkAt)
    }

    private fun shownNow(): Shown {
        val prefs = RecordingAccount.prefs(this)
        val cu = CaptureUploadStore.effective(prefs)
        val s = status(RecordingAccount.chunks(this), prefs)
        val now = System.currentTimeMillis()
        val nowSec = now / 1000L
        val str = { id: Int, a: Array<out Any?> -> getString(id, *a) }
        val display = buildStatusDisplay(
            s,
            now,
            str,
            pendingAgeS = cu.pendingAgeS,
            pendingAgeExplicit = cu.pendingAgeExplicit,
            lowBatteryPct = cu.lowBatteryPct,
        )
        val spec = LiveSummaryNotificationPlanner.build(
            payload = activeLiveSummary(nowSec),
            glanceEnabled = glance,
            nowSec = nowSec,
            sdkInt = android.os.Build.VERSION.SDK_INT,
            keepAliveTitle = display.idleTitle,
            keepAliveBody = display.idleBody,
            fallbackSummaryTitle = getString(R.string.live_summary_title),
            speakerCountText = { n -> getString(R.string.live_summary_speakers, n) },
            issueLine = display.issueLine,
            uploadStalled = display.uploadStalled,
            publicTitle = display.publicTitle,
            publicBody = display.publicBody,
            goingFallbackTitle = { people, minutes ->
                listOfNotNull(
                    getString(R.string.talk_going),
                    if (people > 0) getString(R.string.talk_people, people) else null,
                    getString(R.string.talk_said, maxOf(1, minutes)),
                ).joinToString(" · ")
            },
            generatingFallbackTitle = getString(R.string.talk_generating),
            updatedAtText = { sec ->
                if (sec > 0L) {
                    getString(R.string.talk_updated_at, SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date(sec * 1000L)))
                } else {
                    null
                }
            },
        )
        val marked = markedAt.takeIf { now - it < 60_000 }?.let {
            getString(R.string.notice_marked, SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date(it)))
        }
        return Shown(
            spec = spec,
            paused = (s["pausedUntil"] as Long? ?: 0L) > now,
            pausable = slicer != null && s["connected"] == true &&
                (bean == null || bean?.hw?.get("recording") == true || (s["pausedUntil"] as Long? ?: 0L) > now),
            pauseS = cu.pauseS,
            marked = marked,
            uploadingOnly = slicer == null,
        )
    }

    private fun foreground(type: Int) = synchronized(this) {
        shown = shownNow().also { startForeground(1, notification(it), type) }
        LiveSummaryPushReceiver.cancelStandalone(this)
    }

    /** The notification stays strictly silent: checked every 2 s, posted only when what it says changed, and
     *  never out of the foreground. */
    private fun refresh() = synchronized(this) {
        val n = shownNow()
        if (shown != null && n != shown) {
            shown = n
            getSystemService(NotificationManager::class.java).notify(1, notification(n))
        }
        if (shown != null) LiveSummaryPushReceiver.cancelStandalone(this)
    }

    private fun refreshIfForeground(): Boolean = synchronized(this) {
        if (shown == null) return false
        val n = shownNow()
        if (n != shown) {
            shown = n
            getSystemService(NotificationManager::class.java).notify(1, notification(n))
        }
        LiveSummaryPushReceiver.cancelStandalone(this)
        true
    }

    private fun background() = synchronized(this) { shown = null; stopForeground(STOP_FOREGROUND_REMOVE) }

    /** Silent foreground notification: shows ongoing conversation / AI summary when active, or recording duration
     *  and device/upload status when idle. Conversation content uses VISIBILITY_PRIVATE with a conversation-free
     *  publicVersion so the OS lock-screen privacy setting hides sensitive content automatically. */
    private fun notification(n: Shown): Notification {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            n.spec.deepLink?.let { putExtra(LiveSummaryPushReceiver.EXTRA_DEEP_LINK, it) }
        }
        val open = PendingIntent.getActivity(
            this,
            0,
            openIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val smallIcon = if (n.uploadingOnly) android.R.drawable.stat_sys_upload else android.R.drawable.ic_btn_speak_now
        val text = listOfNotNull(n.spec.body.ifBlank { null }, n.marked).joinToString("\n")
        return Notification.Builder(this, CHANNEL)
            .setContentTitle(n.spec.title)
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setSmallIcon(smallIcon)
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setVisibility(n.spec.visibility)
            .apply {
                if (n.spec.visibility == Notification.VISIBILITY_PRIVATE) {
                    val publicNotif = Notification.Builder(this@RecorderService, CHANNEL)
                        .setContentTitle(n.spec.publicTitle)
                        .apply { if (n.spec.publicBody.isNotBlank()) setContentText(n.spec.publicBody) }
                        .setSmallIcon(smallIcon)
                        .setOngoing(true)
                        .setOnlyAlertOnce(true)
                        .build()
                    setPublicVersion(publicNotif)
                }
                LiveSummaryNotificationPlanner.applyApi36LiveUpdate(
                    this,
                    promote = n.spec.promoteLiveUpdate,
                    shortCriticalText = n.spec.shortCriticalText,
                )
                if (n.pausable) {
                    val isZh = Locale.getDefault().language.startsWith("zh")
                    val pauseLabel = if (n.paused) getString(R.string.action_resume)
                        else pauseActionLabel(n.pauseS, getString(R.string.action_pause), isZh)
                    addAction(actionText(pauseLabel, "pause", if (n.paused) 0 else n.pauseS))
                }
                if (!n.uploadingOnly) {
                    addAction(actionText(getString(R.string.action_mark), "mark", 0))
                }
            }.build()
    }

    private fun actionText(label: String, what: String, s: Int) = Notification.Action.Builder(null, label,
        PendingIntent.getService(this, what.hashCode() + s + RecordingAccount.epoch(this).hashCode(), RecordingAccount.intent(this).setAction(what).putExtra("s", s),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)).build()

    private fun disconnect() {
        draining = null
        uploader?.retire(); uploader = null
        val board = link; link = null
        val recorder = bean; bean = null
        val capture = slicer; slicer = null
        eachAlone({ board?.stop() }, { recorder?.stop() }, { capture?.stop() })
    }

    private fun retireAccount() {
        val recording = slicer
        val prefs = RecordingAccount.prefs(this)
        disconnect()
        if (recording != null) {
            val tag = recording.tag.orEmpty()
            prefs.edit().putLong("end:$tag", System.currentTimeMillis()).putString("endDevice", tag).apply()
        }
        background()
        if (latestStart != 0) stopSelfResult(latestStart)
    }

    override fun onDestroy() {
        Log.w("live-record", "onDestroy slicer=${slicer != null}")
        alive = false
        background()
        unregisterReceiver(screen)
        if (activeService === this) {
            disconnect()
            activeService = null
        }
        super.onDestroy()
    }
}
