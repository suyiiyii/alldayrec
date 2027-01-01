package com.suyiiyii.live_record

import android.app.NotificationManager
import android.content.Context
import android.content.SharedPreferences
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.lang.reflect.Proxy

/** Unit tests for Android silent live-summary notification policy, API 36 Live Updates guard,
 *  FCM data-message / upload-response fallback parsing, and account-switch / glance-off cleanup. */
class LiveSummaryNotificationTest {
    private val nowSec = 1_767_034_800L

    private val activeDataMap = mapOf(
        "type" to "live_summary",
        "schema_version" to "1",
        "event" to "active",
        "conversation_id" to "c2026123001",
        "title" to "晚间发版对齐",
        "summary" to "确认双端静默灵动岛方案，无有效分析完全不亮。",
        "speakers" to """["Alice","Bob"]""",
        "speaker_count" to "2",
        "updated_at" to "$nowSec",
        "stale_after" to "${nowSec + 1800}",
        "deep_link" to "alldayrec://conversation/c2026123001",
    )

    @Before
    fun setUp() {
        LiveSummaryPushReceiver.resetForTest()
        RecorderService.glance = false
        RecorderService.talk = null
        RecorderService.talkAt = 0L
    }

    @After
    fun tearDown() {
        LiveSummaryPushReceiver.resetForTest()
        RecorderService.glance = false
        RecorderService.talk = null
        RecorderService.talkAt = 0L
    }

    @Test
    fun silentChannelPolicyIsImportanceLowWithNoSoundVibrationOrBadge() {
        val policy = LiveSummaryNotificationPlanner.channelPolicy
        assertEquals(RecorderService.CHANNEL, policy.channelId)
        assertFalse(policy.channelId == "live_record")
        assertEquals(NotificationManager.IMPORTANCE_LOW, policy.importance)
        assertFalse(policy.soundEnabled)
        assertFalse(policy.vibrationEnabled)
        assertFalse(policy.showBadge)
    }

    @Test
    fun noSummaryOrEmptyShellOrExpiredStaysMinimalSilentKeepAlive() {
        val none = LiveSummaryNotificationPlanner.build(
            payload = null,
            glanceEnabled = true,
            nowSec = nowSec,
            sdkInt = 36,
            keepAliveTitle = "AllDayRec 静默运行中",
            keepAliveBody = "",
            fallbackSummaryTitle = "最新对话总结",
            speakerCountText = { "$it 位说话人" },
        )
        assertFalse(none.active)
        assertEquals("AllDayRec 静默运行中", none.title)
        assertEquals("", none.body)
        assertFalse(none.promoteLiveUpdate)
        assertNull(none.shortCriticalText)
        assertNull(none.deepLink)
        assertTrue(none.silent)

        // Empty title & summary shell or title-only without summary never lights up (P1-7).
        val emptyPayload = LiveSummaryPayload(
            event = "active",
            conversationId = "c_empty",
            title = "   ",
            summary = "",
            staleAfter = nowSec + 1800,
        )
        assertFalse(emptyPayload.isActive(nowSec))

        val titleOnlyPayload = LiveSummaryPayload(
            event = "active",
            conversationId = "c_title_only",
            title = "仅有标题没有正文",
            summary = "   ",
            staleAfter = nowSec + 1800,
        )
        assertFalse(titleOnlyPayload.isActive(nowSec))
        val titleOnlyTalk = JSONObject(
            mapOf(
                "state" to "done",
                "summarized" to true,
                "conversation_id" to "c_title_only",
                "title" to "仅有标题没有正文",
                "summary" to "   ",
                "updated_at" to nowSec,
                "stale_after" to nowSec + 1800,
            ),
        )
        assertNull(LiveSummaryPayload.fromTalkJson(titleOnlyTalk, nowSec))

        // Placeholder summaries (aligned with Server & iOS) are treated as empty and skipped.
        for (shell in listOf("无摘要", "暂无", "无内容", "无", "...", "…", "-", "--", "none", "N/A", "null")) {
            val shellPayload = LiveSummaryPayload.fromDataMap(activeDataMap + ("summary" to shell))!!
            assertFalse("placeholder '$shell' must not activate", shellPayload.isActive(nowSec))
            val shellTalk = JSONObject(
                mapOf(
                    "state" to "done",
                    "summarized" to true,
                    "conversation_id" to "c_shell",
                    "title" to "周会",
                    "summary" to shell,
                    "updated_at" to nowSec,
                    "stale_after" to nowSec + 1800,
                ),
            )
            assertNull("placeholder '$shell' talk must be skipped", LiveSummaryPayload.fromTalkJson(shellTalk, nowSec))
        }

        // Expired past stale_after returns to minimal silent keep-alive.
        val parsed = LiveSummaryPayload.fromDataMap(activeDataMap)!!
        val expired = LiveSummaryNotificationPlanner.build(
            payload = parsed,
            glanceEnabled = true,
            nowSec = nowSec + 1800,
            sdkInt = 36,
            keepAliveTitle = "AllDayRec 静默运行中",
            keepAliveBody = "",
            fallbackSummaryTitle = "最新对话总结",
            speakerCountText = { "$it 位说话人" },
        )
        assertFalse(expired.active)
        assertFalse(expired.promoteLiveUpdate)
        assertNull(expired.shortCriticalText)
    }

    @Test
    fun activePayloadRendersTitleSpeakersSummaryAndDeepLinkOnlyWhenGlanceOn() {
        val payload = LiveSummaryPayload.fromDataMap(activeDataMap)
        assertNotNull(payload)
        payload!!
        assertEquals(1, payload.schemaVersion)
        assertEquals("c2026123001", payload.conversationId)
        assertEquals(listOf("Alice", "Bob"), payload.speakers)
        assertEquals(2, payload.speakerCount)

        // Glance off -> strictly hidden.
        val hidden = LiveSummaryNotificationPlanner.build(
            payload = payload,
            glanceEnabled = false,
            nowSec = nowSec + 60,
            sdkInt = 36,
            keepAliveTitle = "AllDayRec 静默运行中",
            keepAliveBody = "",
            fallbackSummaryTitle = "最新对话总结",
            speakerCountText = { "$it 位说话人" },
        )
        assertFalse(hidden.active)
        assertFalse(hidden.promoteLiveUpdate)
        assertNull(hidden.deepLink)

        // Glance on -> renders title, speakers, summary, deep link.
        val rendered = LiveSummaryNotificationPlanner.build(
            payload = payload,
            glanceEnabled = true,
            nowSec = nowSec + 60,
            sdkInt = 35,
            keepAliveTitle = "AllDayRec 静默运行中",
            keepAliveBody = "",
            fallbackSummaryTitle = "最新对话总结",
            speakerCountText = { "$it 位说话人" },
        )
        assertTrue(rendered.active)
        assertEquals("晚间发版对齐", rendered.title)
        assertEquals("Alice · Bob\n确认双端静默灵动岛方案，无有效分析完全不亮。", rendered.body)
        assertEquals("alldayrec://conversation/c2026123001", rendered.deepLink)
        assertFalse(rendered.promoteLiveUpdate)
        assertNull(rendered.shortCriticalText)

        // Upload-response fallback JSON (`talk`) also converts cleanly when finalized.
        val talkJson = JSONObject(
            mapOf(
                "state" to "done",
                "summarized" to true,
                "conversation_id" to "c2026123002",
                "title" to "需求复核",
                "summary" to "确认了开源底座与商业插件边界。",
                "speakers" to listOf("我", "Bob"),
                "speaker_count" to 2,
                "updated_at" to nowSec,
                "stale_after" to nowSec + 1800,
                "deep_link" to "alldayrec://conversation/c2026123002",
            ),
        )
        val fallback = LiveSummaryPayload.fromTalkJson(talkJson, nowSec + 30)
        assertNotNull(fallback)
        assertEquals("c2026123002", fallback!!.conversationId)
        assertEquals(listOf("我", "Bob"), fallback.speakers)

        // Ongoing conversation from old server (topic only, no display_title/display_body) falls back to topic title.
        val oldServerGoing = JSONObject(mapOf("state" to "going", "people" to 2, "speech_s" to 120, "topic" to "闲聊"))
        val oldGoingPayload = LiveSummaryPayload.fromTalkJson(oldServerGoing, nowSec, nowSec * 1000L)
        assertNotNull(oldGoingPayload)
        assertTrue(oldGoingPayload!!.going)
        val oldGoingSpec = LiveSummaryNotificationPlanner.build(
            payload = oldGoingPayload,
            glanceEnabled = true,
            nowSec = nowSec,
            sdkInt = 35,
            keepAliveTitle = "录音中 · 今天已录 5 分钟",
            keepAliveBody = "",
            fallbackSummaryTitle = "最新对话总结",
            speakerCountText = { "$it 位说话人" },
            publicTitle = "AllDayRec 正在录音",
        )
        assertTrue(oldGoingSpec.active)
        assertEquals("闲聊", oldGoingSpec.title)
        assertEquals("对话中 · 2 人 · 已说 2 分钟", oldGoingSpec.body)
        assertEquals(android.app.Notification.VISIBILITY_PRIVATE, oldGoingSpec.visibility)
        assertEquals("AllDayRec 正在录音", oldGoingSpec.publicTitle)
        assertFalse(oldGoingSpec.publicTitle.contains("闲聊"))
    }

    @Test
    fun ongoingServerDisplayTextIssueSecondLineStaleExpiryAndPrivacy() {
        // 1. Server-rendered ongoing summary (display_title + display_body) renders verbatim and respects length caps.
        val ongoingJson = JSONObject(
            mapOf(
                "state" to "going",
                "start" to "2027-01-01T10:00:00.000",
                "people" to 3,
                "speech_s" to 660,
                "topic" to "发版节奏",
                "display_title" to "发版节奏",
                "display_body" to "确认今晚合入并部署\n决定：明天先内测\n待办：老王：核对清单\n3 人 · 已说 11 分钟 · 更新 10:11",
                "updated_at" to nowSec,
                "stale_after" to nowSec + 180,
                "deep_link" to "alldayrec://live",
            ),
        )
        val goingPayload = LiveSummaryPayload.fromTalkJson(ongoingJson, nowSec + 10, nowSec * 1000L)
        assertNotNull(goingPayload)
        val withIssue = LiveSummaryNotificationPlanner.build(
            payload = goingPayload,
            glanceEnabled = true,
            nowSec = nowSec + 10,
            sdkInt = 35,
            keepAliveTitle = "录音中 · 今天已录 11 分钟",
            keepAliveBody = "",
            fallbackSummaryTitle = "最新对话总结",
            speakerCountText = { "$it 位说话人" },
            issueLine = "上传失败 HTTP 502 · 待传 12 块",
            uploadStalled = true,
            publicTitle = "AllDayRec 正在录音",
        )
        assertTrue(withIssue.active)
        assertEquals("发版节奏", withIssue.title)
        assertTrue(withIssue.body.contains("确认今晚合入并部署"))
        assertTrue(withIssue.body.contains("决定：明天先内测"))
        assertTrue(withIssue.body.endsWith("\n上传失败 HTTP 502 · 待传 12 块"))
        assertEquals(android.app.Notification.VISIBILITY_PRIVATE, withIssue.visibility)
        assertEquals("AllDayRec 正在录音", withIssue.publicTitle)
        assertEquals("", withIssue.publicBody)
        assertEquals("alldayrec://live", withIssue.deepLink)

        // 2. Ongoing without summary yet, while upload stalls: appends update time and keeps issue on next line.
        val goingNoSummary = JSONObject(
            mapOf(
                "state" to "going",
                "people" to 2,
                "speech_s" to 90,
                "display_title" to "对话中 · 2 人 · 已说 1 分钟",
                "display_body" to "",
                "updated_at" to nowSec,
                "stale_after" to nowSec + 180,
            ),
        )
        val noSummaryPayload = LiveSummaryPayload.fromTalkJson(goingNoSummary, nowSec + 70, nowSec * 1000L)
        assertNotNull(noSummaryPayload)
        val stalledSpec = LiveSummaryNotificationPlanner.build(
            payload = noSummaryPayload,
            glanceEnabled = true,
            nowSec = nowSec + 70,
            sdkInt = 35,
            keepAliveTitle = "录音中 · 今天已录 5 分钟",
            keepAliveBody = "",
            fallbackSummaryTitle = "最新对话总结",
            speakerCountText = { "$it 位说话人" },
            issueLine = "上传失败 timeout",
            uploadStalled = true,
            publicTitle = "AllDayRec 正在录音",
            updatedAtText = { "更新 10:11" },
        )
        assertEquals("对话中 · 2 人 · 已说 1 分钟", stalledSpec.title)
        assertEquals("更新 10:11\n上传失败 timeout", stalledSpec.body)

        // 3. Once stale_after or TALK_MS passes without uploads, ongoing talk expires and collapses.
        assertNull(LiveSummaryPayload.fromTalkJson(ongoingJson, nowSec + 180, nowSec * 1000L))
        assertNull(LiveSummaryPayload.fromTalkJson(ongoingJson, nowSec + 181, nowSec * 1000L))

        // 4. Just ended (summarized=false) shows 纪要生成中, and deep-links to conversation.
        val pendingDone = JSONObject(
            mapOf(
                "state" to "done",
                "summarized" to false,
                "conversation_id" to "c_pending",
                "display_title" to "纪要生成中",
                "display_body" to "",
                "updated_at" to nowSec,
                "stale_after" to nowSec + 1800,
                "deep_link" to "alldayrec://conversation/c_pending",
            ),
        )
        val pendingPayload = LiveSummaryPayload.fromTalkJson(pendingDone, nowSec + 5, nowSec * 1000L)
        assertNotNull(pendingPayload)
        assertTrue(pendingPayload!!.pendingSummary)
        val pendingSpec = LiveSummaryNotificationPlanner.build(
            payload = pendingPayload,
            glanceEnabled = true,
            nowSec = nowSec + 5,
            sdkInt = 35,
            keepAliveTitle = "录音中 · 今天已录 15 分钟",
            keepAliveBody = "",
            fallbackSummaryTitle = "最新对话总结",
            speakerCountText = { "$it 位说话人" },
            publicTitle = "AllDayRec 正在录音",
        )
        assertTrue(pendingSpec.active)
        assertEquals("纪要生成中", pendingSpec.title)
        assertEquals("alldayrec://conversation/c_pending", pendingSpec.deepLink)
        assertEquals(android.app.Notification.VISIBILITY_PRIVATE, pendingSpec.visibility)

        // 5. Length caps are enforced defensively on oversized server strings.
        val hugeJson = JSONObject(
            mapOf(
                "state" to "going",
                "display_title" to "标".repeat(120),
                "display_body" to "正".repeat(500),
                "updated_at" to nowSec,
                "stale_after" to nowSec + 180,
            ),
        )
        val hugePayload = LiveSummaryPayload.fromTalkJson(hugeJson, nowSec, nowSec * 1000L)!!
        assertTrue(hugePayload.displayTitle.length <= LiveSummaryPayload.MAX_DISPLAY_TITLE_CHARS)
        assertTrue(hugePayload.displayBody.length <= LiveSummaryPayload.MAX_DISPLAY_BODY_CHARS)
    }

    @Test
    fun api36GuardOnlyEnablesLiveUpdatesOnSdk36AndAbove() {
        // Real Android 36.1 / 37 signature: setRequestPromotedOngoing(boolean) + setShortCriticalText(String)
        class FakeApi37Builder {
            var promoted: Boolean? = null
            var chip: String? = null

            @Suppress("unused")
            fun setRequestPromotedOngoing(value: Boolean): FakeApi37Builder {
                promoted = value
                return this
            }

            @Suppress("unused")
            fun setShortCriticalText(text: String?): FakeApi37Builder {
                chip = text
                return this
            }
        }

        // Real Android 36.0 signature: NO setRequestPromotedOngoing(boolean), only addExtras(Bundle) + setShortCriticalText(String)
        class FakeApi360Builder {
            var addExtrasCalled = false
            var chip: String? = null

            @Suppress("unused")
            fun addExtras(@Suppress("UNUSED_PARAMETER") extras: android.os.Bundle?): FakeApi360Builder {
                addExtrasCalled = true
                return this
            }

            @Suppress("unused")
            fun setShortCriticalText(text: String?): FakeApi360Builder {
                chip = text
                return this
            }
        }

        val payload = LiveSummaryPayload.fromDataMap(activeDataMap)!!
        val spec35 = LiveSummaryNotificationPlanner.build(
            payload = payload,
            glanceEnabled = true,
            nowSec = nowSec + 10,
            sdkInt = 35,
            keepAliveTitle = "AllDayRec 静默运行中",
            keepAliveBody = "",
            fallbackSummaryTitle = "最新对话总结",
            speakerCountText = { "$it 位说话人" },
        )
        val b35 = FakeApi37Builder()
        assertFalse(LiveSummaryNotificationPlanner.applyApi36LiveUpdate(b35, spec35.promoteLiveUpdate, spec35.shortCriticalText, sdkInt = 35))
        assertNull(b35.promoted)
        assertNull(b35.chip)
        assertFalse(LiveSummaryNotificationPlanner.standaloneOngoing(spec35))

        val spec36 = LiveSummaryNotificationPlanner.build(
            payload = payload,
            glanceEnabled = true,
            nowSec = nowSec + 10,
            sdkInt = 36,
            keepAliveTitle = "AllDayRec 静默运行中",
            keepAliveBody = "",
            fallbackSummaryTitle = "最新对话总结",
            speakerCountText = { "$it 位说话人" },
        )
        assertTrue(spec36.promoteLiveUpdate)
        assertEquals("晚间发版对齐", spec36.shortCriticalText)
        assertTrue(LiveSummaryNotificationPlanner.standaloneOngoing(spec36))
        assertEquals(1_790_000L, LiveSummaryNotificationPlanner.standaloneTimeoutMs(payload, nowSec + 10))
        assertEquals(0L, LiveSummaryNotificationPlanner.standaloneTimeoutMs(payload, nowSec + 1800))

        // API 36.1 / 37 path
        val b37 = FakeApi37Builder()
        assertTrue(LiveSummaryNotificationPlanner.applyApi36LiveUpdate(b37, spec36.promoteLiveUpdate, spec36.shortCriticalText, sdkInt = 36))
        assertEquals(true, b37.promoted)
        assertEquals("晚间发版对齐", b37.chip)

        // API 36.0 path: falls back to official extra without skipping setShortCriticalText(String)
        val b360 = FakeApi360Builder()
        val capturedExtras = mutableMapOf<String, Boolean>()
        assertTrue(
            LiveSummaryNotificationPlanner.applyApi36LiveUpdate(
                b360,
                spec36.promoteLiveUpdate,
                spec36.shortCriticalText,
                sdkInt = 36,
            ),
        )
        assertTrue(b360.addExtrasCalled)
        assertEquals("晚间发版对齐", b360.chip)

        val b360ExtraCheck = FakeApi360Builder()
        assertTrue(
            LiveSummaryNotificationPlanner.applyApi36LiveUpdate(
                b360ExtraCheck,
                spec36.promoteLiveUpdate,
                spec36.shortCriticalText,
                sdkInt = 36,
                extraApplier = { _, k, v -> capturedExtras[k] = v; true },
            ),
        )
        assertEquals(true, capturedExtras[LiveSummaryNotificationPlanner.EXTRA_REQUEST_PROMOTED_ONGOING])
        assertEquals("晚间发版对齐", b360ExtraCheck.chip)
    }

    @Test
    fun monotonicStorePreventsDismissResurrectionAndStaleDismissOverwrite() {
        val t1 = nowSec
        val p1 = LiveSummaryPayload.fromDataMap(
            activeDataMap + ("conversation_id" to "c1") + ("updated_at" to "$t1") + ("stale_after" to "${t1 + 1800}"),
        )!!
        RecorderService.talk = JSONObject(
            mapOf(
                "state" to "done",
                "summarized" to true,
                "conversation_id" to "c1",
                "title" to "晚间发版对齐",
                "summary" to "确认双端静默灵动岛方案。",
                "updated_at" to t1,
                "stale_after" to t1 + 1800,
            ),
        )
        RecorderService.talkAt = t1 * 1000L

        assertTrue(LiveSummaryStore.applyActive(p1, t1))
        assertEquals("c1", LiveSummaryStore.current(t1)?.conversationId)

        // Dismiss clears both active summary and cached Uploader.talk
        assertTrue(LiveSummaryStore.applyDismiss("c1", t1, t1 + 10))
        assertNull(LiveSummaryStore.current(t1 + 10))
        assertNull(RecorderService.liveSummary)
        assertNull(RecorderService.talk)

        // Late Uploader.talk or FCM active with same or older updatedAt MUST NOT resurrect dismissed summary
        assertFalse(LiveSummaryStore.applyActive(p1, t1 + 15))
        assertFalse(LiveSummaryStore.applyActive(p1.copy(updatedAt = t1 - 5), t1 + 15))
        assertNull(LiveSummaryStore.current(t1 + 15))

        // A genuinely newer version (updatedAt > dismissedAt) IS accepted
        val p2 = p1.copy(updatedAt = t1 + 60, staleAfter = t1 + 1860, summary = "补充了新决定。")
        assertTrue(LiveSummaryStore.applyActive(p2, t1 + 60))
        assertEquals("补充了新决定。", LiveSummaryStore.current(t1 + 60)?.summary)

        // A stale dismiss (updatedAt < current) MUST NOT clear the newer active summary
        assertFalse(LiveSummaryStore.applyDismiss("c1", t1 + 30, t1 + 65))
        assertEquals("补充了新决定。", LiveSummaryStore.current(t1 + 65)?.summary)

        // Dismiss for a different conversation MUST NOT clear c1
        assertFalse(LiveSummaryStore.applyDismiss("c_other", t1 + 100, t1 + 70))
        assertEquals("补充了新决定。", LiveSummaryStore.current(t1 + 70)?.summary)
    }

    @Test
    fun crossConversationDismissHighWaterMarkBlocksStaleTalkResurrection() {
        val base = nowSec
        // 1. Upload fallback caches conversation A(updatedAt = base + 100).
        val talkA = JSONObject(
            mapOf(
                "state" to "done",
                "summarized" to true,
                "conversation_id" to "conv_A",
                "title" to "旧对话 A",
                "summary" to "旧对话 A 的摘要。",
                "updated_at" to (base + 100),
                "stale_after" to (base + 1900),
            ),
        )
        RecorderService.talk = talkA
        RecorderService.talkAt = (base + 100) * 1000L
        val payloadA = LiveSummaryPayload.fromTalkJson(talkA, base + 105)!!
        assertTrue(LiveSummaryStore.applyActive(payloadA, base + 105, source = LiveSummaryStore.Source.TALK))

        // 2. Push delivers newer conversation B(updatedAt = base + 110).
        val payloadB = payloadA.copy(
            conversationId = "conv_B",
            title = "新对话 B",
            summary = "新对话 B 的摘要。",
            updatedAt = base + 110,
            staleAfter = base + 1910,
        )
        assertTrue(LiveSummaryStore.applyActive(payloadB, base + 110, source = LiveSummaryStore.Source.PUSH))
        assertEquals("conv_B", LiveSummaryStore.current(base + 110)?.conversationId)

        // 3. Push dismisses B at base + 120.
        assertTrue(LiveSummaryStore.applyDismiss("conv_B", base + 120, base + 120))
        assertNull(LiveSummaryStore.current(base + 120))
        assertNull(RecorderService.talk)

        // 4. Stale Source.TALK A(100) — whether done, going, or pending — MUST NOT resurrect after B(120) dismiss! (P2-1)
        assertFalse(LiveSummaryStore.applyActive(payloadA, base + 125, source = LiveSummaryStore.Source.TALK))
        assertNull(LiveSummaryStore.current(base + 125))

        val staleGoingTalk = JSONObject(
            mapOf(
                "state" to "going",
                "start" to "2027-01-01T10:00:00.000",
                "people" to 2,
                "speech_s" to 120,
                "topic" to "迟到的进行中话题 A",
                "updated_at" to (base + 100),
                "stale_after" to (base + 300),
            ),
        )
        assertNull(
            "stale going Source.TALK predating dismissHighWaterAt must be rejected",
            LiveSummaryStore.resolveTalkForDisplay(staleGoingTalk, base + 125, (base + 125) * 1000L),
        )

        val stalePendingTalk = JSONObject(
            mapOf(
                "state" to "done",
                "summarized" to false,
                "summary_status" to "pending",
                "conversation_id" to "conv_A",
                "updated_at" to (base + 100),
                "stale_after" to (base + 1900),
            ),
        )
        assertNull(
            "stale pending Source.TALK predating dismissHighWaterAt must be rejected",
            LiveSummaryStore.resolveTalkForDisplay(stalePendingTalk, base + 125, (base + 125) * 1000L),
        )

        // Uploader.applyTalkResponse also blocks writing stale going/pending talk into RecorderService.talk.
        val uploader = Uploader(fakePrefs(), java.io.File("/tmp"), "https://self.invalid", "tok", "phone", null)
        RecorderService.glance = true
        RecorderService.talk = null
        uploader.applyTalkResponse(staleGoingTalk, polledGlance = true, nowMs = (base + 125) * 1000L)
        assertNull("stale going response must not write into RecorderService.talk", RecorderService.talk)
        uploader.applyTalkResponse(stalePendingTalk, polledGlance = true, nowMs = (base + 125) * 1000L)
        assertNull("stale pending response must not write into RecorderService.talk", RecorderService.talk)

        // 5. Genuinely newer Source.TALK C(125) (going, pending, and done) IS accepted.
        val freshGoingTalk = JSONObject(
            mapOf(
                "state" to "going",
                "start" to "2027-01-01T10:05:00.000",
                "people" to 2,
                "speech_s" to 120,
                "topic" to "新对话 C",
                "updated_at" to (base + 125),
                "stale_after" to (base + 305),
            ),
        )
        assertEquals(
            "新对话 C",
            LiveSummaryStore.resolveTalkForDisplay(freshGoingTalk, base + 125, (base + 125) * 1000L)?.topic,
        )

        val payloadC = payloadA.copy(
            conversationId = "conv_C",
            title = "最新对话 C",
            summary = "最新对话 C 的摘要。",
            updatedAt = base + 125,
            staleAfter = base + 1925,
        )
        assertTrue(LiveSummaryStore.applyActive(payloadC, base + 125, source = LiveSummaryStore.Source.TALK))
        assertEquals("conv_C", LiveSummaryStore.current(base + 125)?.conversationId)

        // 6. Account switch resets dismissHighWaterAt so a new account's own going/pending talk is never blocked.
        LiveSummaryStore.bindSession("scope-new", "https://new-self.invalid", null, 2L, nowSec = base + 130)
        assertEquals(
            "迟到的进行中话题 A",
            LiveSummaryStore.resolveTalkForDisplay(staleGoingTalk, base + 135, (base + 135) * 1000L)?.topic,
        )
        assertTrue(
            LiveSummaryStore.resolveTalkForDisplay(stalePendingTalk, base + 135, (base + 135) * 1000L)?.pendingSummary == true,
        )
    }

    @Test
    fun dismissAccountSwitchAndFcmTokenBridgeWorkWithoutFirebase() {
        val prefs = fakePrefs()
        val ctx = fakeContext(prefs)
        val receivedTokens = mutableListOf<Map<String, Any?>>()
        LiveSummaryPushReceiver.attachFlutterEmitter { receivedTokens += it }

        // 1. FCM token bridge emits and caches unified token contract.
        LiveSummaryPushReceiver.onFcmToken(ctx, "fcm-test-token-123")
        assertEquals(1, receivedTokens.size)
        assertEquals("android", receivedTokens.single()["platform"])
        assertEquals("fcm", receivedTokens.single()["kind"])
        assertEquals("fcm-test-token-123", receivedTokens.single()["token"])
        assertEquals(1, LiveSummaryPushReceiver.cachedTokens(ctx).size)

        // 2. Signed-out account (scope=OFF) ignores remote payload even if stale glance pref was true (P0-1).
        prefs.edit().putString("scope", QueueIdentity.OFF).putBoolean("glance", true).apply()
        RecorderService.glance = true
        RecorderService.glanceKnown = true
        val freshNow = System.currentTimeMillis() / 1000L
        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            activeDataMap + ("updated_at" to "$freshNow") + ("stale_after" to "${freshNow + 1800}"),
        )
        assertNull(RecorderService.liveSummary)

        // 3. Signed-in account with glance=false ignores remote payload even if disk pref still had true.
        prefs.edit().putString("scope", "acct-1").putBoolean("glance", true).apply()
        RecorderService.glance = false
        RecorderService.glanceKnown = true
        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            activeDataMap + ("updated_at" to "$freshNow") + ("stale_after" to "${freshNow + 1800}"),
        )
        assertNull(RecorderService.liveSummary)

        // 4. Signed-in + glance=true rejects pre-clear push, accepts post-clear push, then dismiss clears it.
        RecorderService.glance = true
        RecorderService.glanceKnown = true
        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            activeDataMap + ("updated_at" to "$freshNow") + ("stale_after" to "${freshNow + 1800}"),
            freshNow,
        )
        assertNull("pre-clear push must be rejected", RecorderService.liveSummary)

        val postClearNow = freshNow + 2
        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            activeDataMap + ("updated_at" to "$postClearNow") + ("stale_after" to "${postClearNow + 1800}"),
            postClearNow,
        )
        assertNotNull(RecorderService.liveSummary)
        assertEquals("c2026123001", RecorderService.liveSummary!!.conversationId)

        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            mapOf("type" to "live_summary", "event" to "dismiss", "conversation_id" to "c2026123001", "updated_at" to "$postClearNow"),
            postClearNow,
        )
        assertNull(RecorderService.liveSummary)

        // 5. Account detach (logout / account switch) clears liveSummary immediately.
        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            activeDataMap + ("conversation_id" to "c2026123002") + ("updated_at" to "${postClearNow + 5}") + ("stale_after" to "${postClearNow + 1805}"),
            postClearNow + 5,
        )
        assertNotNull(RecorderService.liveSummary)
        RecorderService.detach()
        assertNull(RecorderService.liveSummary)
    }

    @Test
    fun delayedPushAfterAccountSwitchLogoutReloginOrClearIsRejected() {
        val prefs = fakePrefs()
        val ctx = fakeContext(prefs)
        val t0 = nowSec
        // 1. Account A active at t0.
        prefs.edit()
            .putString("scope", "scope-a")
            .putString("server", "https://cloud-a.example.invalid")
            .putString("accountId", "user-a")
            .putLong(QueueIdentity.EPOCH, 1L)
            .apply()
        RecorderService.glance = true
        RecorderService.glanceKnown = true
        LiveSummaryPushReceiver.onSessionChanged(ctx, "scope-a", "https://cloud-a.example.invalid", "user-a", 1L, nowSec = t0)
        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            activeDataMap + mapOf(
                "conversation_id" to "c-a1",
                "account_id" to "user-a",
                "server" to "https://cloud-a.example.invalid",
                "updated_at" to "${t0 + 10}",
                "stale_after" to "${t0 + 1810}",
            ),
            t0 + 10,
        )
        assertEquals("c-a1", RecorderService.liveSummary?.conversationId)

        // 2. Switch A -> B at t0 + 20.
        val tSwitch = t0 + 20
        prefs.edit()
            .putString("scope", "scope-b")
            .putString("server", "https://cloud-b.example.invalid")
            .putString("accountId", "user-b")
            .putLong(QueueIdentity.EPOCH, 2L)
            .apply()
        LiveSummaryPushReceiver.onSessionChanged(ctx, "scope-b", "https://cloud-b.example.invalid", "user-b", 2L, nowSec = tSwitch)
        assertNull(RecorderService.liveSummary)

        // Delayed push from Account A carrying A's account_id (even with newer timestamp) MUST be rejected.
        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            activeDataMap + mapOf(
                "conversation_id" to "c-a-late",
                "account_id" to "user-a",
                "server" to "https://cloud-a.example.invalid",
                "updated_at" to "${tSwitch + 5}",
                "stale_after" to "${tSwitch + 1805}",
            ),
            tSwitch + 5,
        )
        assertNull("delayed A push with mismatched account_id must be rejected on B", RecorderService.liveSummary)

        // Delayed push from Account A without account_id but created before switch (updated_at <= tSwitch) MUST be rejected.
        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            activeDataMap + mapOf(
                "conversation_id" to "c-a-unscoped",
                "updated_at" to "${tSwitch - 1}",
                "stale_after" to "${tSwitch + 1799}",
            ),
            tSwitch + 5,
        )
        assertNull("pre-switch delayed push without account_id must be rejected on B", RecorderService.liveSummary)

        // Valid push for Account B after switch succeeds.
        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            activeDataMap + mapOf(
                "conversation_id" to "c-b1",
                "account_id" to "user-b",
                "server" to "https://cloud-b.example.invalid",
                "updated_at" to "${tSwitch + 10}",
                "stale_after" to "${tSwitch + 1810}",
            ),
            tSwitch + 10,
        )
        assertEquals("c-b1", RecorderService.liveSummary?.conversationId)

        // 3. Logout B -> re-login B at tSwitch + 30: pre-logout push for B MUST be rejected even though account_id matches.
        val tRelogin = tSwitch + 30
        LiveSummaryPushReceiver.onSessionChanged(ctx, QueueIdentity.OFF, null, null, 3L, nowSec = tRelogin)
        prefs.edit().putLong(QueueIdentity.EPOCH, 4L).apply()
        LiveSummaryPushReceiver.onSessionChanged(ctx, "scope-b", "https://cloud-b.example.invalid", "user-b", 4L, nowSec = tRelogin)
        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            activeDataMap + mapOf(
                "conversation_id" to "c-b-prelogout",
                "account_id" to "user-b",
                "server" to "https://cloud-b.example.invalid",
                "updated_at" to "${tRelogin - 2}",
                "stale_after" to "${tRelogin + 1798}",
            ),
            tRelogin + 1,
        )
        assertNull("pre-logout push must be rejected after re-login to same account", RecorderService.liveSummary)

        // 4. Mid-clear race: a payload captured at an older mutationSeq is rejected after clearAll().
        val seqBeforeClear = LiveSummaryStore.currentSession().mutationSeq
        LiveSummaryStore.clearAll(tRelogin + 5)
        val latePayload = LiveSummaryPayload.fromDataMap(
            activeDataMap + mapOf(
                "conversation_id" to "c-b-midclear",
                "account_id" to "user-b",
                "updated_at" to "${tRelogin + 10}",
                "stale_after" to "${tRelogin + 1810}",
            ),
        )!!
        assertFalse(
            LiveSummaryStore.applyActive(
                latePayload,
                tRelogin + 10,
                source = LiveSummaryStore.Source.PUSH,
                expectedMutationSeq = seqBeforeClear,
            ),
        )
        assertNull(LiveSummaryStore.current(tRelogin + 10))
    }

    @Test
    fun realBindDetachSwitchAllowsConsecutiveNewAccountPushes() {
        // P1-1a regression: REAL QueueIdentity.bind(A) -> QueueIdentity.bind(B) WITH real RecorderService.detach()
        // must NOT double-increment generation/epoch, so consecutive B pushes with updatedAt == receiveTime succeed.
        val indexPrefs = fakePrefs()
        val perScopePrefs = mutableMapOf<String, SharedPreferences>()
        val pushPrefs = fakePrefs()
        fun scopePrefs(scope: String) = perScopePrefs.getOrPut(scope) { fakePrefs() }
        val ctx = object : android.content.ContextWrapper(null) {
            override fun getApplicationContext(): Context = this
            override fun getSharedPreferences(name: String?, mode: Int): SharedPreferences = when {
                name == "recorder-accounts" -> indexPrefs
                name == "live_summary_push" -> pushPrefs
                name == "recorder" -> scopePrefs(QueueIdentity.LEGACY)
                name != null && name.startsWith("recorder-") -> scopePrefs(name.removePrefix("recorder-"))
                else -> fakePrefs()
            }
            override fun getSystemService(name: String): Any? = null
            override fun getContentResolver(): android.content.ContentResolver? = null
        }

        // Use current wall clock so RecorderService.detach()'s real clearAll(System.currentTimeMillis()/1000)
        // shares the same timeline as the subsequent account switch and incoming FCM pushes.
        val t0 = System.currentTimeMillis() / 1000L
        val targetA = UploadTarget.from("https://cloud-a.example.invalid", "tok-a")!!
        val targetB = UploadTarget.from("https://cloud-b.example.invalid", "tok-b")!!

        // 1. Bind Account A (with real RecorderService.detach()).
        val scopeA = QueueIdentity.bind(indexPrefs, QueueIdentity.OFF, ::scopePrefs, targetA, "user-a",
            allowGlancePoll = false, hasUploadToken = true) { RecorderService.detach() }
        val epochA = indexPrefs.getLong(QueueIdentity.EPOCH, 0L)
        LiveSummaryPushReceiver.onSessionChanged(ctx, scopeA, targetA.server, "user-a", epochA, nowSec = t0)
        RecorderService.glance = true
        RecorderService.glanceKnown = true

        // 2. Switch A -> B (with real RecorderService.detach() firing LiveSummaryStore.clearAll() BEFORE epoch++).
        val tSwitch = t0 + 10
        val scopeB = QueueIdentity.bind(indexPrefs, scopeA, ::scopePrefs, targetB, "user-b",
            allowGlancePoll = false, hasUploadToken = true) { RecorderService.detach() }
        val epochB = indexPrefs.getLong(QueueIdentity.EPOCH, 0L)
        assertEquals(epochA + 1L, epochB)
        LiveSummaryPushReceiver.onSessionChanged(ctx, scopeB, targetB.server, "user-b", epochB, nowSec = tSwitch)
        assertEquals("accountEpoch must stay aligned with persisted EPOCH", epochB, LiveSummaryStore.currentSession().accountEpoch)

        // 3. Receive TWO consecutive Account B pushes (with updatedAt == nowSec, matching real FCM delivery).
        val posted = mutableListOf<String>()
        LiveSummaryPushReceiver.standalonePosterOverride = { _, payload, _ -> posted += payload.conversationId }

        val tPush1 = tSwitch + 5
        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            activeDataMap + mapOf(
                "conversation_id" to "c-b-1",
                "account_id" to "user-b",
                "server" to targetB.server,
                "updated_at" to "$tPush1",
                "stale_after" to "${tPush1 + 1800}",
            ),
            nowSec = tPush1,
        )
        assertEquals("c-b-1", RecorderService.liveSummary?.conversationId)

        val tPush2 = tSwitch + 15
        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            activeDataMap + mapOf(
                "conversation_id" to "c-b-2",
                "account_id" to "user-b",
                "server" to targetB.server,
                "updated_at" to "$tPush2",
                "stale_after" to "${tPush2 + 1800}",
            ),
            nowSec = tPush2,
        )
        assertEquals("c-b-2", RecorderService.liveSummary?.conversationId)
        assertEquals(listOf("c-b-1", "c-b-2"), posted)
        assertEquals("floorSec must not spuriously jump on same-epoch pushes", tSwitch, LiveSummaryStore.currentSession().floorSec)
    }

    @Test
    fun remotePublishAndClearAreSerializedAgainstStaleStandalonePost() {
        // P1-1b: Publishing standalone notification and clear() share publishLock so clear() waits for
        // an in-flight publish to finish and then cancels it, and no delayed post can overtake clear().
        val prefs = fakePrefs()
        val ctx = fakeContext(prefs)
        val t0 = nowSec
        prefs.edit()
            .putString("scope", "scope-b")
            .putString("server", "https://cloud-b.example.invalid")
            .putString("accountId", "user-b")
            .putLong(QueueIdentity.EPOCH, 1L)
            .apply()
        LiveSummaryPushReceiver.onSessionChanged(ctx, "scope-b", "https://cloud-b.example.invalid", "user-b", 1L, nowSec = t0)
        RecorderService.glance = true
        RecorderService.glanceKnown = true

        val events = java.util.Collections.synchronizedList(mutableListOf<String>())
        val inPoster = java.util.concurrent.CountDownLatch(1)
        val releasePoster = java.util.concurrent.CountDownLatch(1)
        LiveSummaryPushReceiver.standalonePosterOverride = { _, payload, _ ->
            events += "post:${payload.conversationId}"
            inPoster.countDown()
            releasePoster.await(2, java.util.concurrent.TimeUnit.SECONDS)
            events += "post-done:${payload.conversationId}"
        }

        val tPush = Thread {
            LiveSummaryPushReceiver.onRemotePayload(
                ctx,
                activeDataMap + mapOf(
                    "conversation_id" to "c-race",
                    "account_id" to "user-b",
                    "updated_at" to "${t0 + 5}",
                    "stale_after" to "${t0 + 1805}",
                ),
                nowSec = t0 + 5,
            )
        }
        tPush.start()
        assertTrue(inPoster.await(2, java.util.concurrent.TimeUnit.SECONDS))

        val clearStarted = java.util.concurrent.CountDownLatch(1)
        val tClear = Thread {
            clearStarted.countDown()
            LiveSummaryPushReceiver.clear(ctx, nowSec = t0 + 10)
            events += "cleared"
        }
        tClear.start()
        assertTrue(clearStarted.await(2, java.util.concurrent.TimeUnit.SECONDS))
        Thread.sleep(30)
        assertFalse("clear must wait for publishLock while post is running", events.contains("cleared"))

        releasePoster.countDown()
        tPush.join(2000)
        tClear.join(2000)
        assertEquals(listOf("post:c-race", "post-done:c-race", "cleared"), events)
        assertNull(RecorderService.liveSummary)
    }

    @Test
    fun failedEmptyAndLegacyTalkSummariesAreDistinguishedCorrectly() {
        // 1. P1-5: summary_status="failed" returns null and is NEVER treated as pending ("纪要生成中").
        val failedTalk = JSONObject(
            mapOf(
                "state" to "done",
                "summarized" to false,
                "summary_status" to "failed",
                "updated_at" to nowSec,
                "stale_after" to nowSec + 1800,
            ),
        )
        assertNull(LiveSummaryPayload.fromTalkJson(failedTalk, nowSec))

        // 2. summary_status="done" with empty summary returns null (silent skip).
        val emptyDoneTalk = JSONObject(
            mapOf(
                "state" to "done",
                "summarized" to true,
                "summary_status" to "done",
                "summary" to "",
                "updated_at" to nowSec,
                "stale_after" to nowSec + 1800,
            ),
        )
        assertNull(LiveSummaryPayload.fromTalkJson(emptyDoneTalk, nowSec))

        // 3. summary_status="pending" parses as pendingSummary=true ("纪要生成中").
        val pendingTalk = JSONObject(
            mapOf(
                "state" to "done",
                "summarized" to false,
                "summary_status" to "pending",
                "conversation_id" to "c-pend",
                "updated_at" to nowSec,
                "stale_after" to nowSec + 1800,
                "display_title" to "纪要生成中",
            ),
        )
        val pending = LiveSummaryPayload.fromTalkJson(pendingTalk, nowSec)
        assertNotNull(pending)
        assertTrue(pending!!.pendingSummary)

        // 3b. P1-5: Empty `{}` and bare `{"state":"done"}` or `{"state":"done","summarized":false}` (no anchor)
        //     must NEVER be misclassified as pending ("纪要生成中").
        assertNull(LiveSummaryPayload.fromTalkJson(JSONObject("{}"), nowSec))
        assertNull(LiveSummaryPayload.fromTalkJson(JSONObject("""{"state":"done"}"""), nowSec))
        assertNull(LiveSummaryPayload.fromTalkJson(JSONObject("""{"state":"done","summarized":false}"""), nowSec))

        // Legacy pending payload WITH explicit summarized=false AND end/conversation anchor still enters pending.
        val legacyPendingTalk = JSONObject(
            mapOf(
                "state" to "done",
                "summarized" to false,
                "end" to "2027-01-01T10:00:00.000",
            ),
        )
        val legacyPending = LiveSummaryPayload.fromTalkJson(legacyPendingTalk, nowSec, nowSec * 1000L)
        assertNotNull(legacyPending)
        assertTrue(legacyPending!!.pendingSummary)

        // 4. Legacy server payload without `summarized` or `summary_status` but WITH summary text renders summary.
        val legacyTalk = JSONObject(
            mapOf(
                "state" to "done",
                "conversation_id" to "c-legacy",
                "title" to "旧服纪要",
                "summary" to "旧服没有 summarized 字段，但有完整摘要内容。",
                "updated_at" to nowSec,
                "stale_after" to nowSec + 1800,
            ),
        )
        val legacy = LiveSummaryPayload.fromTalkJson(legacyTalk, nowSec)
        assertNotNull(legacy)
        assertFalse("legacy summary must not be misclassified as pending", legacy!!.pendingSummary)
        assertEquals("旧服没有 summarized 字段，但有完整摘要内容。", legacy.summary)

        // 5. P2-1: clearTalkSynced clears talk-sourced cache when server stops returning `talk`,
        //    without wiping an independent FCM push summary.
        LiveSummaryStore.bindSession("self", "https://self.invalid", null, 1L, nowSec = nowSec - 10)
        assertTrue(LiveSummaryStore.applyActive(legacy, nowSec, source = LiveSummaryStore.Source.TALK))
        assertNotNull(LiveSummaryStore.current(nowSec))
        LiveSummaryStore.clearTalkSynced()
        assertNull(LiveSummaryStore.current(nowSec))

        val pushPayload = LiveSummaryPayload.fromDataMap(activeDataMap)!!
        assertTrue(LiveSummaryStore.applyActive(pushPayload, nowSec, source = LiveSummaryStore.Source.PUSH))
        LiveSummaryStore.clearTalkSynced()
        assertEquals("c2026123001", LiveSummaryStore.current(nowSec)?.conversationId)
    }

    @Test
    fun emojiBodyCountsUnicodeCodePointsAndPreservesTrailingMetaLine() {
        // P2-2: 280 Unicode code points containing emojis (> 280 UTF-16 code units) must stay intact.
        val metaLine = "2 人 · 已说 12 分钟 · 更新 14:30"
        val emojis = "🚀".repeat(30) // 30 code points, 60 UTF-16 code units
        val fillerLen = LiveSummaryPayload.MAX_DISPLAY_BODY_CHARS -
            LiveSummaryPayload.codePointLength(emojis) - 1 - LiveSummaryPayload.codePointLength(metaLine)
        val exactBody = emojis + "测".repeat(fillerLen) + "\n" + metaLine
        assertEquals(LiveSummaryPayload.MAX_DISPLAY_BODY_CHARS, LiveSummaryPayload.codePointLength(exactBody))
        assertTrue("UTF-16 length exceeds 280 because of surrogate pairs", exactBody.length > LiveSummaryPayload.MAX_DISPLAY_BODY_CHARS)
        val cleanedExact = LiveSummaryPayload.cleanMultiline(exactBody)
        assertEquals(exactBody, cleanedExact)
        assertTrue(cleanedExact.endsWith(metaLine))

        // Oversized emoji body truncates the head by code points and STILL preserves the trailing meta line.
        val overBody = "🎉".repeat(160) + "会议重点内容".repeat(30) + "\n" + metaLine
        val cleanedOver = LiveSummaryPayload.cleanMultiline(overBody)
        assertTrue(LiveSummaryPayload.codePointLength(cleanedOver) <= LiveSummaryPayload.MAX_DISPLAY_BODY_CHARS)
        assertTrue("trailing meta line must survive truncation", cleanedOver.endsWith("\n$metaLine"))
        // Ensure no lone UTF-16 surrogate was produced by mid-emoji truncation.
        assertFalse(cleanedOver.any { Character.isHighSurrogate(it) } &&
            cleanedOver.indices.any { i ->
                val c = cleanedOver[i]
                (Character.isHighSurrogate(c) && (i + 1 >= cleanedOver.length || !Character.isLowSurrogate(cleanedOver[i + 1]))) ||
                    (Character.isLowSurrogate(c) && (i == 0 || !Character.isHighSurrogate(cleanedOver[i - 1])))
            })

        // Chip truncation with emojis also respects code points without splitting surrogates.
        val chip = LiveSummaryNotificationPlanner.truncateChip("🚀🔥🎯🎉✨🌟💡📌🔔📝📣🎬🏆", 6)
        assertEquals(6, LiveSummaryPayload.codePointLength(chip))
        assertTrue(chip.endsWith("…"))
    }

    private fun fakePrefs(): SharedPreferences {
        val store = mutableMapOf<String, Any?>()
        lateinit var editor: SharedPreferences.Editor
        editor = Proxy.newProxyInstance(
            SharedPreferences.Editor::class.java.classLoader,
            arrayOf(SharedPreferences.Editor::class.java),
        ) { _, m, args ->
            when (m.name) {
                "putString" -> { store[args[0] as String] = args[1]; editor }
                "putBoolean" -> { store[args[0] as String] = args[1]; editor }
                "putLong" -> { store[args[0] as String] = args[1]; editor }
                "remove" -> { store.remove(args[0] as String); editor }
                "clear" -> { store.clear(); editor }
                "apply" -> Unit
                "commit" -> true
                else -> editor
            }
        } as SharedPreferences.Editor
        return Proxy.newProxyInstance(
            SharedPreferences::class.java.classLoader,
            arrayOf(SharedPreferences::class.java),
        ) { _, m, args ->
            when (m.name) {
                "getString" -> store[args[0] as String] as? String ?: args[1]
                "getBoolean" -> store[args[0] as String] as? Boolean ?: args[1]
                "getLong" -> store[args[0] as String] as? Long ?: args[1]
                "contains" -> store.containsKey(args[0] as String)
                "edit" -> editor
                "getAll" -> store.toMap()
                else -> null
            }
        } as SharedPreferences
    }

    private fun fakeContext(prefs: SharedPreferences): Context {
        return object : android.content.ContextWrapper(null) {
            override fun getApplicationContext(): Context = this
            override fun getSharedPreferences(name: String?, mode: Int): SharedPreferences = prefs
            override fun getSystemService(name: String): Any? = null
            override fun getContentResolver(): android.content.ContentResolver? = null
        }
    }
}
