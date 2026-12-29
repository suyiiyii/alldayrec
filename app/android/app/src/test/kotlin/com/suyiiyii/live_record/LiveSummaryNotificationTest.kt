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

        // Empty title & summary shell never lights up.
        val emptyPayload = LiveSummaryPayload(
            event = "active",
            conversationId = "c_empty",
            title = "   ",
            summary = "",
            staleAfter = nowSec + 1800,
        )
        assertFalse(emptyPayload.isActive(nowSec))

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

        // Unfinalized or non-summary `talk` does not activate.
        val unfinalized = JSONObject(mapOf("state" to "going", "people" to 2, "speech_s" to 120, "topic" to "闲聊"))
        assertNull(LiveSummaryPayload.fromTalkJson(unfinalized, nowSec))
    }

    @Test
    fun api36GuardOnlyEnablesLiveUpdatesOnSdk36AndAbove() {
        class FakeNotificationBuilder {
            var promoted: Boolean? = null
            var chip: CharSequence? = null

            @Suppress("unused")
            fun setRequestPromotedOngoing(value: Boolean): FakeNotificationBuilder {
                promoted = value
                return this
            }

            @Suppress("unused")
            fun setShortCriticalText(text: CharSequence?): FakeNotificationBuilder {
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
        val b35 = FakeNotificationBuilder()
        assertFalse(LiveSummaryNotificationPlanner.applyApi36LiveUpdate(b35, spec35.promoteLiveUpdate, spec35.shortCriticalText, sdkInt = 35))
        assertNull(b35.promoted)
        assertNull(b35.chip)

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
        val b36 = FakeNotificationBuilder()
        assertTrue(LiveSummaryNotificationPlanner.applyApi36LiveUpdate(b36, spec36.promoteLiveUpdate, spec36.shortCriticalText, sdkInt = 36))
        assertEquals(true, b36.promoted)
        assertEquals("晚间发版对齐", b36.chip)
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

        // 2. Remote payload ignored when glance is off.
        RecorderService.glance = false
        LiveSummaryPushReceiver.onRemotePayload(ctx, activeDataMap)
        assertNull(RecorderService.liveSummary)

        // 3. Remote payload stored when glance is on, then cleared by dismiss.
        RecorderService.glance = true
        val freshNow = System.currentTimeMillis() / 1000L
        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            activeDataMap + ("updated_at" to "$freshNow") + ("stale_after" to "${freshNow + 1800}"),
        )
        assertNotNull(RecorderService.liveSummary)
        assertEquals("c2026123001", RecorderService.liveSummary!!.conversationId)

        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            mapOf("type" to "live_summary", "event" to "dismiss", "conversation_id" to "c2026123001"),
        )
        assertNull(RecorderService.liveSummary)

        // 4. Account detach (logout / account switch) clears liveSummary immediately.
        LiveSummaryPushReceiver.onRemotePayload(
            ctx,
            activeDataMap + ("updated_at" to "$freshNow") + ("stale_after" to "${freshNow + 1800}"),
        )
        assertNotNull(RecorderService.liveSummary)
        RecorderService.detach()
        assertNull(RecorderService.liveSummary)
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
