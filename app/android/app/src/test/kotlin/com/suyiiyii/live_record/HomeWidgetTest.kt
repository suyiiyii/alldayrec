package com.suyiiyii.live_record

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class HomeWidgetTest {

    private val testStrings = WidgetStrings(
        statusRecording = "录音中",
        statusPaused = "已暂停",
        statusIdle = "未在录音",
        statusBeanIdle = "录音豆未录",
        statusDisconnected = "设备未连",
        statusBeanDisconnected = "录音豆未连",
        statusStopped = "未在录音",
        statusSignedOut = "未登录",
        btnStart = "开始",
        btnStop = "停止",
        btnPause = "暂停",
        btnResume = "继续",
        btnSignIn = "去登录",
        noConversations = "今日暂无对话",
        noConversationsHint = "点击开始录音后，最新对话摘要会显示在这里。",
        signedOutHint = "打开 App 登录或连接服务器后查看录音与今日对话。",
        untitledConversation = "未命名对话",
        ongoingSummary = "正在记录当前对话…",
        pendingSummary = "摘要整理中…",
        updatedPrefix = "更新",
        notUpdated = "未更新",
        anomalyLowBattery = { pct -> "低电量 $pct%" },
        anomalyChargeIssue = "充电异常",
        anomalyUploadBlocked = "上传受阻",
        anomalyUploadFailing = "上传失败",
        anomalyRecorderBacklog = { min -> "积压 ${min}分" },
        anomalyPhoneBacklog = { pieces -> "待传 ${pieces}块" },
        formatDuration = { sec ->
            val m = maxOf(0, sec) / 60
            val h = m / 60
            val rem = m % 60
            if (h > 0) "${h}小时${rem}分" else "${m}分钟"
        },
        formatSpeakersCount = { n -> "$n 位说话人" },
    )

    @Test
    fun snapshotRoundTripAndSignedOutClearing() {
        val conv1 = WidgetConversation(
            id = "conv_01",
            title = "设计评审",
            summary = "确定小组件默认展示内容、不做隐私开关。",
            speakers = listOf("Alice", "Bob", "S?"),
            speakerCount = 2,
            updatedAtMs = 1_798_739_700_000L,
        )
        val snap = WidgetSnapshot(
            signedIn = true,
            updatedAtMs = 1_798_740_000_000L,
            recordingState = WidgetRecordingState.RECORDING,
            source = "ble",
            deviceKind = "bean",
            deviceName = "D3200-A1B2",
            connected = true,
            todaySeconds = 4200,
            current = conv1,
            recent = listOf(conv1),
        )

        val decoded = WidgetSnapshot.decode(snap.encode())!!
        assertTrue(decoded.signedIn)
        assertEquals(WidgetRecordingState.RECORDING, decoded.recordingState)
        assertEquals(4200, decoded.todaySeconds)
        assertEquals("设计评审", decoded.current?.effectiveTitle)
        assertEquals(listOf("Alice", "Bob"), decoded.current?.effectiveSpeakers)
        assertEquals("alldayrec://conversation/conv_01", decoded.current?.deepLink)
        assertNull(decoded.anomaly)

        // Signed-out JSON must strip any leaked conversation content
        val signedOutJson = """{"v":1,"signedIn":false,"current":{"id":"c1","title":"Leaked","summary":"Leaked"},"recent":[{"id":"c1","title":"Leaked"}]}"""
        val signedOut = WidgetSnapshot.decode(signedOutJson)!!
        assertFalse(signedOut.signedIn)
        assertNull(signedOut.current)
        assertTrue(signedOut.recent.isEmpty())
        assertEquals(0, signedOut.todaySeconds)
        assertNull(signedOut.anomaly)
    }

    @Test
    fun anomalyHiddenWhenNormalAndVisibleOnlyWhenAbnormal() {
        val base = WidgetSnapshot(
            signedIn = true,
            updatedAtMs = 1_798_740_000_000L,
            recordingState = WidgetRecordingState.RECORDING,
            source = "ble",
            deviceKind = "bean",
            connected = true,
            todaySeconds = 1800,
        )
        val normalSpec = WidgetPresentation.render(base, WidgetSize.MEDIUM, 1_798_740_000_000L, testStrings) { "10:00" }
        assertNull(normalSpec.anomalyLabel)

        val lowBattSpec = WidgetPresentation.render(
            base.copy(lowBattery = true, batteryPercent = 14),
            WidgetSize.SMALL,
            1_798_740_000_000L,
            testStrings,
        ) { "10:00" }
        assertEquals("低电量 14%", lowBattSpec.anomalyLabel)
        assertFalse(lowBattSpec.anomalySevere)

        val backlogSpec = WidgetPresentation.render(
            base.copy(backlogSevere = true, backlogCode = "uploadBlocked"),
            WidgetSize.MEDIUM,
            1_798_740_000_000L,
            testStrings,
        ) { "10:00" }
        assertEquals("上传受阻", backlogSpec.anomalyLabel)
        assertTrue(backlogSpec.anomalySevere)
    }

    @Test
    fun smallMediumAndLargePresentationAndDeepLinks() {
        val convs = (1..5).map { i ->
            WidgetConversation(
                id = if (i == 4) "../bad" else "conv_0$i",
                title = "对话 $i",
                summary = "摘要内容 $i",
                speakers = listOf("Alice", "Bob"),
                speakerCount = 2,
                updatedAtMs = 1_798_740_000_000L - i * 60_000L,
            )
        }
        val snap = WidgetSnapshot(
            signedIn = true,
            updatedAtMs = 1_798_740_000_000L,
            recordingState = WidgetRecordingState.RECORDING,
            source = "mic",
            deviceKind = "mic",
            todaySeconds = 5400,
            current = convs.first(),
            recent = convs,
        )

        val small = WidgetPresentation.render(snap, WidgetSize.SMALL, 1_798_740_000_000L, testStrings) { "10:30" }
        assertEquals("录音中", small.statusLabel)
        assertEquals("1小时30分", small.todayDuration)
        assertEquals("对话 1", small.title)
        assertEquals("停止", small.buttonLabel)
        assertEquals("更新 10:30", small.updatedLabel)
        assertTrue(small.rows.isEmpty())

        val medium = WidgetPresentation.render(snap, WidgetSize.MEDIUM, 1_798_740_000_000L, testStrings) { "10:30" }
        assertEquals("摘要内容 1", medium.summary)
        assertEquals("Alice · Bob", medium.speakersLine)
        assertEquals("更新 10:30", medium.updatedLabel)

        val large = WidgetPresentation.render(snap, WidgetSize.LARGE, 1_798_740_000_000L, testStrings) { "10:30" }
        assertEquals(4, large.rows.size)
        assertEquals("alldayrec://conversation/conv_01", large.rows[0].deepLink)
        assertEquals("alldayrec://conversation/conv_02", large.rows[1].deepLink)
        assertEquals("alldayrec://live", large.rows[3].deepLink) // traversal id rejected
    }

    @Test
    fun togglePlannerNeverFallsBackToPhoneMicWhenBeanDisconnected() {
        val disconnectedBean = WidgetTogglePlanner.plan(
            signedIn = true,
            source = "ble",
            boundName = "D3200-A1B2",
            connected = false,
            running = true,
            hwRecording = false,
            paused = false,
        )
        assertEquals(WidgetTogglePlan.Reject("beanNotConnected"), disconnectedBean)

        assertEquals(
            WidgetTogglePlan.BeanStart,
            WidgetTogglePlanner.plan(true, "ble", "D3200-A1B2", true, true, false, false),
        )
        assertEquals(
            WidgetTogglePlan.BeanStop,
            WidgetTogglePlanner.plan(true, "ble", "D3200-A1B2", true, true, true, false),
        )
        assertEquals(
            WidgetTogglePlan.Reject("recorderNotConnected"),
            WidgetTogglePlanner.plan(true, "ble", "LR-N6-2022-A1B2", false, true, false, false),
        )
        assertEquals(
            WidgetTogglePlan.Reject("noRecorderBound"),
            WidgetTogglePlanner.plan(true, "ble", null, false, false, false, false),
        )
        assertEquals(
            WidgetTogglePlan.StartMic,
            WidgetTogglePlanner.plan(true, "mic", "D3200-A1B2", false, false, false, false),
        )
        assertEquals(
            WidgetTogglePlan.StopMic,
            WidgetTogglePlanner.plan(true, "mic", null, false, true, false, false),
        )
        assertEquals(
            WidgetTogglePlan.NeedSignIn,
            WidgetTogglePlanner.plan(false, "mic", null, false, false, false, false),
        )
    }
}
