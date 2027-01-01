package com.suyiiyii.live_record

import org.json.JSONObject
import org.junit.Assert.assertTrue
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Test
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/** The foreground notification says what the link and the upload are doing (10-06: it never changed), in the phone's
 *  language: getString on the strings in res/values-zh (Chinese) and res/values (any other language). */
class NoticeTest {
    private val now = 1_800_000_000_000L
    private val hw = mapOf("battery" to 68, "store" to 0)
    private val names = R.string::class.java.fields.associate { it.getInt(null) to it.name }
    private fun strings(dir: String): (Int, Array<out Any?>) -> String {
        val n = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(File("src/main/res/$dir/strings.xml")).getElementsByTagName("string")
        val s = (0 until n.length).associate { n.item(it).attributes.getNamedItem("name").nodeValue to n.item(it).textContent.replace("\\'", "'") }
        return { id, a -> String.format(s[names[id]]!!, *a) }
    }
    private val zh = strings("values-zh")
    private val en = strings("values")
    private fun ble(vararg kv: Pair<String, Any?>, str: (Int, Array<out Any?>) -> String = zh) =
        RecorderService.notice(mapOf("running" to true, "source" to "ble", "pending" to 0) + kv, now, str)
    private val live = arrayOf("link" to say("connected"), "connected" to true)
    /** The sync summary (BeanSync.ledger()) with a read's KB, and the old fields beside it as native sends them. */
    private fun kb(done: Long, total: Long) =
        arrayOf("syncDone" to done, "syncTotal" to total, "sync" to mapOf("phase" to "catching", "done_kb" to done, "total_kb" to total))

    @Test fun link() {
        assertEquals("服务端无法解码，已在手机上单独保留", RecorderService.said(say("rejected"), zh))
        assertEquals("正在找 LR-X1-567E" to "", ble("link" to say("scanning", "name" to "LR-X1-567E"), "hw" to hw))  // the battery read before is stale
        assertEquals("已连接 · 实时上传" to "电量 68%", ble(*live, "hw" to hw, "pending" to 1, "oldest" to now - 25_000))
        // at connect only the file being recorded holds back LIVE, not the backlog (old firmware: up to 16 MiB; newer firmware: none)
        assertEquals("接上实时前先取正在录的这段 · 还差 1.2 MB" to "电量 68%",
            ble("link" to say("joining"), "hw" to hw, *kb(512, 45568), "syncLive" to 1228L))
        assertEquals("正在接上实时" to "", ble("link" to say("joining"), "hw" to hw))
        assertEquals("实时上传 · 后台补传 1.5 / 44.5 MB" to "电量 68%",  // a backlog no longer holds back what is said now
            ble(*live, "hw" to hw, *kb(1536, 45568)))
        assertEquals("已连接 · 实时上传" to "上传失败 HTTP 502 · 已暂停，还剩 15 分钟 · 电量 9% · 存储卡已满 · 待传 40 块",
            ble(*live, "note" to say("uploadFailed", "detail" to "HTTP 502"), "pausedUntil" to now + 14 * 60_000 + 1,
                "hw" to mapOf("battery" to 9, "store" to -28), "pending" to 40, "oldest" to now - 300_000))
        assertEquals("扫描失败 2，5 秒后重试" to "", ble("link" to say("scanFailed", "err" to 2, "s" to 5L)))
        assertEquals("录音设备出错：GATT 133" to "", ble("link" to say("linkError", "detail" to "GATT 133")))
        // a refused link says what to do, never its code; only another account's recorder asks for its button
        for (str in listOf(zh, en)) for (code in listOf("permission_denied", "accountUnverified", "otherOwner")) {
            val said = ble("link" to say("linkError", "detail" to code), str = str).first
            assertFalse(said, code in said)
            assertEquals(said, code == "otherOwner", "10" in said)
        }
        assertEquals("正在启动" to "", ble())
        // a bean's backlog: it is not recording, nothing goes up live
        assertEquals("补传录音豆里的录音 1.5 / 44.5 MB" to "电量 68%",
            ble("link" to say("beanIdle"), "connected" to true, "hw" to hw, *kb(1536, 45568)))
        assertEquals("录音豆已连上 · 没在录音" to "电量 68%", ble("link" to say("beanIdle"), "connected" to true, "hw" to hw))
    }

    /** The notification's title says what the app's chip, card and device page say, for each status of the shared table
     *  (fixtures/sync-ledger.json, flutter test/sync_state_test.dart; 11-23: the chip turned 「⟳ 77 分钟」 while this said
     *  已连接 · 实时上传). */
    @Test fun sameAsTheApp() {
        fun map(o: JSONObject): Map<String, Any?> = o.keys().asSequence().associateWith { k ->
            o.get(k).let { v -> when (v) { JSONObject.NULL -> null; is JSONObject -> map(v); is Int -> v.toLong(); else -> v } }
        }
        val rows = JSONObject(javaClass.getResource("/sync-ledger.json")!!.readText()).getJSONArray("readers")
        for (i in 0 until rows.length()) {
            val row = rows.getJSONObject(i)
            assertEquals(row.getString("name"), row.getString("notice"), RecorderService.notice(map(row.getJSONObject("status")), now, zh).first)
        }
    }

    @Test fun english() {
        assertEquals("Connected · live upload" to "Upload failed: HTTP 502 · Paused, 15 min left · Battery 9% · Card full · 40 pieces to upload",
            ble(*live, "note" to say("uploadFailed", "detail" to "HTTP 502"), "pausedUntil" to now + 14 * 60_000 + 1,
                "hw" to mapOf("battery" to 9, "store" to -28), "pending" to 40, "oldest" to now - 300_000, str = en))
        assertEquals("Live upload · catching up 1.5 / 44.5 MB" to "Battery 68% · Charging",
            ble(*live, "hw" to hw + ("charge" to "charging"), *kb(1536, 45568), str = en))
        assertEquals("Reading the recorder's status" to "", ble("link" to say("status"), str = en))
        assertEquals("AllDayRec is uploading · 7 pieces left" to "Undecodable audio kept separately on this phone",
            RecorderService.notice(mapOf("running" to false, "pending" to 7, "note" to say("rejected")), now, en))
    }

    @Test fun everyCode() {  // each code the link and the uploader say has its words in both languages
        val codes = listOf("scanning", "bluetoothOff", "unbound", "kicked", "elsewhere", "bluetoothNotOn", "scanFailed", "connectFailed",
            "away", "connecting", "mtu", "pairing", "pairingFailed", "services", "clock", "status", "joining", "connected",
            "encrypting", "beanIdle", "linkError", "rejected", "uploadFailed", "endFailed", "archiveFailed")
        for (str in listOf(zh, en)) for (c in codes) assertNotEquals(c, RecorderService.said(say(c, "lastSeen" to now), str))
        assertEquals("录音设备不在附近，它在离线录音，回来后自动补传", RecorderService.said(say("away", "lastSeen" to null), zh))
    }

    @Test fun card() {  // an errno, never shown as one: no card (LR-P3-2420, 10-07: -116 mounting, total 0) or a failed one
        assertEquals("已连接 · 实时上传" to "电量 97% · 没插存储卡",
            ble(*live, "hw" to mapOf("battery" to 97, "store" to -116, "total_kb" to 0L)))
        assertEquals("电量 97% · 没插存储卡", ble(*live, "hw" to mapOf("battery" to 97, "store" to -19, "total_kb" to 0L)).second)
        assertEquals("电量 97% · 存储卡出错", ble(*live, "hw" to mapOf("battery" to 97, "store" to -5, "total_kb" to 31_000_000L)).second)
        assertEquals("电量 97% · 存储卡暂不可用，请在电脑上推出后拔掉 USB", ble(*live, "hw" to mapOf("battery" to 97, "store" to -16, "total_kb" to 31_000_000L)).second)
        assertEquals("Battery 97% · Card unavailable; eject on computer and unplug USB", ble(*live, "hw" to mapOf("battery" to 97, "store" to -16, "total_kb" to 31_000_000L), str = en).second)
    }

    @Test fun charge() {  // the status read's byte 47 (firmware lr_power.h), legacy fallback, and the line it makes
        assertEquals(listOf(null, "battery", "charging", "full", "usb_idle", null, null),
            listOf(
                ByteArray(47),
                ByteArray(48),
                ByteArray(48).also { it[47] = 1 },
                ByteArray(48).also { it[47] = 2 },
                ByteArray(48).also { it[47] = 3 },
                ByteArray(48).also { it[47] = 4 },
                ByteArray(48).also { it[47] = 7 },
            ).map(Ble::charge))
        assertEquals("已连接 · 实时上传" to "电量 68% · 充电中", ble(*live, "hw" to hw + ("charge" to "charging")))
        assertEquals("已连接 · 实时上传" to "电量 0% · 已插电 · 充电异常",
            ble(*live, "hw" to mapOf("battery" to 0, "store" to 0, "charge" to "usb_idle", "mv" to 1400)))
        assertEquals("Connected · live upload" to "Battery 0% · Plugged in · charging issue",
            ble(*live, "hw" to mapOf("battery" to 0, "store" to 0, "charge" to "usb_idle", "mv" to 1400), str = en))
        // Legacy firmware fallback: charge=="full" with battery < 80% or 0 < mv < 3950 downgrades to anomaly
        assertEquals("已连接 · 实时上传" to "电量 0% · 已插电 · 充电异常",
            ble(*live, "hw" to mapOf("battery" to 0, "store" to 0, "charge" to "full")))
        assertEquals("Connected · live upload" to "Battery 79% · Plugged in · charging issue",
            ble(*live, "hw" to mapOf("battery" to 79, "store" to 0, "charge" to "full"), str = en))
        assertEquals("已连接 · 实时上传" to "电量 80% · 已充满",
            ble(*live, "hw" to mapOf("battery" to 80, "store" to 0, "charge" to "full")))
        assertEquals("已连接 · 实时上传" to "电量 90% · 已插电 · 充电异常",
            ble(*live, "hw" to mapOf("battery" to 90, "store" to 0, "charge" to "full", "mv" to 3949)))
        assertEquals("已连接 · 实时上传" to "电量 90% · 已充满",
            ble(*live, "hw" to mapOf("battery" to 90, "store" to 0, "charge" to "full", "mv" to 3950)))
    }

    @Test fun storageFull() {
        val s = mapOf("running" to true, "source" to "mic", "error" to "storageFull", "pending" to 0)
        assertTrue(RecorderService.notice(s, now, zh).second.contains("存储空间已满"))
        assertTrue(RecorderService.notice(s, now, en).second.contains("Storage full"))
    }

    @Test fun micAndUpload() {
        assertEquals("AllDayRec 正在录音" to "", RecorderService.notice(mapOf("running" to true, "source" to "mic", "pending" to 0), now, zh))
        assertEquals("AllDayRec 正在上传 · 剩 7 块" to "", RecorderService.notice(mapOf("running" to false, "pending" to 7), now, zh))
    }

    /** The conversation line and what goes over the title (SU-776): in the phone's language, gone once the answer is old. */
    @Test fun talkAndHeadline() {
        val going = JSONObject(mapOf("state" to "going", "speech_s" to 190, "people" to 2, "topic" to null))
        assertEquals("对话中 · 2 人 · 已说 3 分钟", RecorderService.talkLine(going, now - 10_000, now, zh))
        assertEquals("In a conversation · 2 people · 3 min of speech", RecorderService.talkLine(going, now, now, en))
        going.put("topic", "周五上线的排期").put("people", 0).put("speech_s", 20)
        assertEquals("对话中 · 已说 1 分钟\n周五上线的排期", RecorderService.talkLine(going, now, now, zh))
        assertEquals("an old answer: not shown", null, RecorderService.talkLine(going, now - RecorderService.TALK_MS - 1, now, zh))
        val done = JSONObject(mapOf("state" to "done", "summarized" to false, "todos" to 0))
        assertEquals("对话已结束 · 纪要生成中", RecorderService.talkLine(done, now, now, zh))
        done.put("summarized", true)
        assertEquals("已生成纪要", RecorderService.talkLine(done, now, now, zh))
        done.put("todos", 2)
        assertEquals("已生成纪要 · 2 条待办", RecorderService.talkLine(done, now, now, zh))
        assertEquals(null, RecorderService.talkLine(null, now, now, zh))

        val s = mapOf("running" to true, "source" to "ble", "connected" to true, "hw" to mapOf("battery" to 68))
        assertEquals(null, RecorderService.headline(s, now, zh))
        assertEquals("已暂停录音 · 还剩 5 分钟", RecorderService.headline(s + ("pausedUntil" to now + 4 * 60_000 + 1), now, zh))
        assertEquals("录音设备电量低 15%", RecorderService.headline(s + ("hw" to mapOf("battery" to 15)), now, zh))
        assertEquals("not connected: the last read is stale", null,
            RecorderService.headline(s + ("hw" to mapOf("battery" to 15)) + ("connected" to false), now, zh))
    }

    @Test fun statusDisplayIdleAndProblems() {
        // Nobody speaking (mic, healthy): shows today's duration, never "静默运行中".
        val idleZh = RecorderService.buildStatusDisplay(
            mapOf("running" to true, "source" to "mic", "pending" to 0, "todayS" to (2 * 3600 + 15 * 60)),
            now,
            zh,
        )
        assertEquals("录音中 · 今天已录 2 小时 15 分", idleZh.idleTitle)
        assertEquals("", idleZh.idleBody)
        assertEquals(null, idleZh.issueLine)
        assertEquals("AllDayRec 正在录音", idleZh.publicTitle)

        val idleShortEn = RecorderService.buildStatusDisplay(
            mapOf("running" to true, "source" to "mic", "pending" to 0, "todayS" to 480),
            now,
            en,
        )
        assertEquals("Recording · 8 min today", idleShortEn.idleTitle)
        assertEquals("AllDayRec is recording", idleShortEn.publicTitle)

        // Device disconnected: clearly states disconnection both when idle and as issueLine.
        val away = RecorderService.buildStatusDisplay(
            mapOf("running" to true, "source" to "ble", "connected" to false, "link" to say("away", "lastSeen" to null), "pending" to 0, "todayS" to 600),
            now,
            zh,
        )
        assertTrue(away.idleTitle.contains("不在附近"))
        assertTrue(away.issueLine!!.contains("不在附近"))

        // Upload failure + backlog: issueLine carries both and uploadStalled is true.
        val failing = RecorderService.buildStatusDisplay(
            mapOf("running" to true, "source" to "mic", "pending" to 15, "oldest" to now - 300_000,
                "note" to say("uploadFailed", "detail" to "HTTP 502"), "todayS" to 900),
            now,
            zh,
        )
        assertTrue(failing.uploadStalled)
        assertTrue(failing.issueLine!!.contains("上传失败 HTTP 502"))
        assertTrue(failing.issueLine.contains("待传 15 块"))
    }
}
