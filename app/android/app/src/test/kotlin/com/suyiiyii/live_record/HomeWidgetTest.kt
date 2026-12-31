package com.suyiiyii.live_record

import java.util.Calendar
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
        assertEquals("alldayrec://live", large.rows[3].deepLink)
    }

    @Test
    fun togglePlannerP0FailClosedAndP1PausedBeanResume() {
        // P0: switched from mic to disconnected bean before BLE link starts -> NEVER starts phone mic
        assertEquals(
            WidgetTogglePlan.Reject("sourceUnknown"),
            WidgetTogglePlanner.plan(
                signedIn = true,
                source = "mic",
                boundName = "D3200-A1B2",
                connected = false,
                running = false,
                hwRecording = false,
                paused = false,
                snapshotSource = "ble",
                activeSource = null,
            ),
        )
        // P0: connected explicit conflict (prefs vs snapshot) rejects without sending BeanStart
        assertEquals(
            WidgetTogglePlan.Reject("sourceUnknown"),
            WidgetTogglePlanner.plan(
                signedIn = true,
                source = "mic",
                boundName = "D3200-A1B2",
                connected = true,
                running = true,
                hwRecording = false,
                paused = false,
                snapshotSource = "ble",
                activeSource = null,
            ),
        )
        assertEquals(
            WidgetTogglePlan.Reject("sourceUnknown"),
            WidgetTogglePlanner.plan(
                signedIn = true,
                source = "ble",
                boundName = "D3200-A1B2",
                connected = true,
                running = true,
                hwRecording = false,
                paused = false,
                snapshotSource = "mic",
                activeSource = null,
            ),
        )
        // P0: delayed mic widget start rejected after source switched to ble or sourceGen bumped
        assertFalse(WidgetSourceGuard.allowWidgetStart("mic", 1L, "ble", 2L))
        assertFalse(WidgetSourceGuard.allowWidgetStart("mic", 1L, "mic", 2L))
        assertFalse(WidgetSourceGuard.allowWidgetStart("mic", 2L, "ble", 2L))
        assertTrue(WidgetSourceGuard.allowWidgetStart("mic", 2L, "mic", 2L))

        // P1-1: queued widget start rejected if frozen OR if frozen-then-unfrozen (clearGen bumped)
        assertFalse(
            WidgetSourceGuard.allowWidgetStart(
                intentSource = "mic",
                intentSourceGen = 2L,
                persistedSource = "mic",
                persistedSourceGen = 2L,
                expectedClearGen = 5L,
                currentClearGen = 6L,
                frozen = true,
            ),
        )
        assertFalse(
            WidgetSourceGuard.allowWidgetStart(
                intentSource = "mic",
                intentSourceGen = 2L,
                persistedSource = "mic",
                persistedSourceGen = 2L,
                expectedClearGen = 5L,
                currentClearGen = 7L,
                frozen = false,
            ),
        )
        assertTrue(
            WidgetSourceGuard.allowWidgetStart(
                intentSource = "mic",
                intentSourceGen = 2L,
                persistedSource = "mic",
                persistedSourceGen = 2L,
                expectedClearGen = 7L,
                currentClearGen = 7L,
                frozen = false,
            ),
        )
        // P0: unknown/missing source fails closed -> NEVER starts phone mic
        assertEquals(
            WidgetTogglePlan.Reject("sourceUnknown"),
            WidgetTogglePlanner.plan(
                signedIn = true,
                source = null,
                boundName = null,
                connected = false,
                running = false,
                hwRecording = false,
                paused = false,
            ),
        )
        // P1-2: connected paused bean -> BeanResume (NOT BeanStop)
        assertEquals(
            WidgetTogglePlan.BeanResume,
            WidgetTogglePlanner.plan(true, "ble", "D3200-A1B2", true, true, false, true),
        )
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
            WidgetTogglePlanner.plan(true, "mic", "D3200-A1B2", false, false, false, false, snapshotSource = "mic"),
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

    @Test
    fun epochGateDropsLateCallbackAfterLogoutOrSwitch() {
        val gate = WidgetEpochGate(1L)
        val acctA = WidgetSnapshot(
            signedIn = true,
            updatedAtMs = 1_798_740_000_000L,
            recordingState = WidgetRecordingState.RECORDING,
            source = "ble",
            deviceKind = "bean",
            current = WidgetConversation(id = "a1", title = "Account A secret"),
            recent = listOf(WidgetConversation(id = "a1", title = "Account A secret")),
        )
        val tokenA = gate.currentEpoch()
        assertTrue(gate.writeIfCurrent(tokenA, acctA))
        assertEquals("Account A secret", gate.current().current?.title)

        // Account switch / logout clears gate with freeze and advances epoch
        gate.clear(newEpoch = 2L, freeze = true)
        assertTrue(gate.isFrozen())
        assertFalse(gate.current().signedIn)
        assertNull(gate.current().current)

        // Late BLE callback or stale desktop publisher thread carrying old epoch MUST be dropped
        assertFalse(gate.writeIfCurrent(tokenA, acctA.copy(todaySeconds = 999)))
        var publishedStale = false
        assertFalse(gate.publishIfCurrent(tokenA) { publishedStale = true })
        assertFalse(publishedStale)
        // Even with current epoch, writes stay blocked while frozen until new session activates
        assertFalse(gate.writeIfCurrent(gate.currentEpoch(), acctA))
        assertFalse(gate.current().signedIn)

        // New session unfreezes and can publish cleanly
        gate.unfreeze()
        val tokenB = gate.currentEpoch()
        val acctB = acctA.copy(current = WidgetConversation(id = "b1", title = "Account B"))
        assertTrue(gate.writeIfCurrent(tokenB, acctB))
        var publishedTitle: String? = null
        assertTrue(gate.publishIfCurrent(tokenB) { publishedTitle = it.current?.title })
        assertEquals("Account B", publishedTitle)
    }

    @Test
    fun todayLedgerTracksOggOpusRotationUploadStopAndMidnight() {
        // Build a real 2.5s Ogg Opus file (250 frames * 10 ms)
        val oggBytes = Store.oggOpus(List(250) { byteArrayOf(0x00, 0x01) }, frameMs = 10L)
        assertEquals(2.5, TodayLedger.oggOpusSeconds(oggBytes), 0.01)

        val ledger = TodayLedger()
        val sessionStart = Calendar.getInstance().apply {
            set(2027, Calendar.JANUARY, 1, 10, 0, 0)
            set(Calendar.MILLISECOND, 0)
        }.timeInMillis

        // Simulate 60s continuous mic recording with 5s piece rotation:
        // 11 finalized pieces (55s) + 1 currently open piece started at +55s (5s elapsed at +60s)
        // Must equal 60s total — NEVER 55s + 60s = 115s!
        for (i in 0 until 11) {
            val pieceStart = sessionStart + i * 5_000L
            val name = "$pieceStart.ogg"
            ledger.addLiveSpan(name, pieceStart, 5.0)
            if (i < 6) {
                // First 6 pieces already uploaded and deleted from queue
                ledger.recordDeletedSpan(name, pieceStart, 5.0)
            }
        }
        val activePieceStart = sessionStart + 55_000L
        val nowAt60s = sessionStart + 60_000L
        assertEquals(60, ledger.secondsNow(nowMs = nowAt60s, activeStartMs = activePieceStart))

        // Final 12th piece rotates and recording stops (activePieceStart resets to 0)
        ledger.addLiveSpan("$activePieceStart.ogg", activePieceStart, 5.0)
        assertEquals(60, ledger.secondsNow(nowMs = nowAt60s, activeStartMs = 0L))
        // Upload deletes the final piece; today total stays 60s
        ledger.recordDeletedSpan("$activePieceStart.ogg", activePieceStart, 5.0)
        assertEquals(60, ledger.secondsNow(nowMs = nowAt60s + 2_000L, activeStartMs = 0L))

        // Midnight straddling piece: starts 23:59:55 on Jan 1, lasts 10s (5s on Jan 1 + 5s on Jan 2)
        val midnightLedger = TodayLedger()
        val beforeMidnight = Calendar.getInstance().apply {
            set(2027, Calendar.JANUARY, 1, 23, 59, 55)
            set(Calendar.MILLISECOND, 0)
        }.timeInMillis
        val afterMidnight3s = beforeMidnight + 8_000L  // 00:00:03 Jan 2
        val jan1Key = TodayLedger.localDayKey(beforeMidnight)
        val jan2Key = TodayLedger.localDayKey(afterMidnight3s)

        // While open at 00:00:03, clipped active piece gives 3s on Jan 2
        assertEquals(3, midnightLedger.secondsNow(nowMs = afterMidnight3s, activeStartMs = beforeMidnight))
        // When rotated at 00:00:05, split across midnight: 5s on Jan 1, 5s on Jan 2
        midnightLedger.addLiveSpan("$beforeMidnight.ogg", beforeMidnight, 10.0)
        assertEquals(5, midnightLedger.secondsForDay(jan1Key))
        assertEquals(5, midnightLedger.secondsForDay(jan2Key))
        // After upload deletes it, totals remain 5s on Jan 1 and 5s on Jan 2
        midnightLedger.recordDeletedSpan("$beforeMidnight.ogg", beforeMidnight, 10.0)
        assertEquals(5, midnightLedger.secondsForDay(jan1Key))
        assertEquals(5, midnightLedger.secondsForDay(jan2Key))
    }
}
