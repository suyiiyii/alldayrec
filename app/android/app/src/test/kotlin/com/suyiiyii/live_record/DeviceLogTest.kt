package com.suyiiyii.live_record

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import org.json.JSONObject

/** The event log case of firmware/devkit/lr_sync.py --selftest: boot 7's TIME fell out of the log, boot 8's frames
 *  are dated by its TIME at frame 1000; LOG packets out of order, one sent twice. */
class DeviceLogTest {
    @get:Rule val tmp = TemporaryFolder()  // deleted after each test, failed or not
    private val T = 1_700_000_000_000L
    private fun r(boot: Int, t: Int, code: Int, x: Int = 0, a: Long = 0, b: Long = 0) = ByteBuffer.allocate(16).order(ByteOrder.LITTLE_ENDIAN)
        .putShort(boot.toShort()).putInt(t).put(code.toByte()).put(x.toByte()).putInt(a.toInt()).putInt(b.toInt()).array()
    private fun pkt(seq: Int, vararg recs: ByteArray) = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(seq).array() + recs.reduce(ByteArray::plus)

    private val packets = listOf(
        pkt(5003, r(8, 400, 9, 0, 24, 400), r(8, 1000, 14, 0, T and 0xffffffffL, T shr 32)),
        pkt(5000, r(7, 123456, 22, 200, 2048, 7), r(8, 1500, 1 or 0x80, 205, 0x4, 0x1abcdefL or (1L shl 28))),
        pkt(5002, r(8, 3200, 3 or 0x80, 1, -5L and 0xffffffffL)),
        pkt(5003, r(8, 400, 9, 0, 24, 400)),
        pkt(5005, r(8, 2000, 10, 0x13), r(8, 2100, 0x63, 1, 2, 3)))

    @Test fun records() {
        val recs = DeviceLog.records(packets)
        assertEquals((5000L..5006L).toList(), recs.map { it.seq })
        assertEquals(DeviceLog.Rec(5004, 8, 1000, 14, 0, T and 0xffffffffL, T shr 32), recs[4])
        assertEquals(DeviceLog.Rec(5002, 8, 3200, 0x83, 1, 0xfffffffbL, 0), recs[2])  // u32 fields stay unsigned
        assertEquals(0x1abcdefL or (1L shl 28), recs[1].b)
    }

    @Test fun dates() {
        val recs = DeviceLog.records(packets)
        // boot 7 undated; boot 8's uptime records at its frame 0 (T - 10 s); frames 10 ms each from the TIME at 1000
        assertEquals(listOf(null, T - 10_000, T - 10_000, T - 6_000, T, T + 10_000, T + 11_000), DeviceLog.dates(recs, emptyMap()))
        // a later read of the same boot, its TIME known from the read before
        val later = DeviceLog.records(listOf(pkt(5007, r(8, 61_000, 22, 190))))
        assertEquals(listOf(T + 600_000), DeviceLog.dates(later, mapOf(8 to (1000L to T))))
        assertEquals(listOf<Long?>(null), DeviceLog.dates(later, mapOf(7 to (1000L to T))))  // another boot's TIME: no
    }

    /** fixtures/record-stream.json's rate cases: their 'T's as TIME records, then one record at each frame asked,
     *  dated as the pieces are (a boot's rate learned from its TIMEs). */
    @Test fun sharedRate() {
        val fixture = JSONObject(javaClass.getResource("/record-stream.json")!!.readText())
        val cases = fixture.getJSONObject("rate").getJSONArray("cases")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i); val syncs = c.getJSONArray("syncs"); val at = c.getJSONArray("at")
            val recs = (0 until syncs.length()).map { syncs.getJSONArray(it) }
                .map { Triple(it.getLong(0), 14, it.getLong(1)) } +
                (0 until at.length()).map { Triple(at.getJSONArray(it).getLong(0), 9, 0L) }
            val got = DeviceLog.dates(recs.mapIndexed { n, (t, code, e) ->
                DeviceLog.Rec(n.toLong(), 1, t, code, 0, e and 0xffffffffL, e shr 32) }, emptyMap())
            val want = (0 until at.length()).map { at.getJSONArray(it).getLong(1) }
            assertEquals(c.getString("what"), want, got.takeLast(at.length()))
        }
    }

    @Test fun cursor() {
        val recs = DeviceLog.records(packets)
        assertEquals(5007L, DeviceLog.cursor(recs, 5007))                   // all there
        assertEquals(5002L, DeviceLog.cursor(recs.filter { it.seq != 5002L }, 5007))  // a notify lost: read again from it
        assertEquals(5007L, DeviceLog.cursor(emptyList(), 5007))            // nothing new
    }

    /** A queue past the cap loses its oldest files first, never the newest; under it nothing goes. */
    @Test fun trim() {
        val dir = tmp.newFolder()
        val q = (1..4).map { File(dir, "devlog-$it.send").apply { writeBytes(ByteArray(400)) } }
        assertEquals(0L, DeviceLog.trim(q, 1600))
        assertEquals(800L, DeviceLog.trim(q, 1000))
        assertEquals(listOf(false, false, true, true), q.map { it.exists() })
        assertEquals(400L, DeviceLog.trim(q.drop(2), 0))  // the newest stays, whatever the cap
        assertTrue(q[3].exists())
        dir.deleteRecursively()
    }

    /** A crash as classes and frames, its cause after it; the message (it may carry data) left out. */
    @Test fun trace() {
        val e = IllegalStateException("secret", java.io.IOException("also secret"))
        val t = DeviceLog.trace(e)
        assertTrue(t, t.startsWith("java.lang.IllegalStateException DeviceLogTest.trace:"))
        assertTrue(t, " ← java.io.IOException DeviceLogTest.trace:" in t)
        assertTrue(t, "secret" !in t)
    }

    /** Xiaomi's cleanup, as its phones record it (ApplicationExitInfo reason 10, REASON_USER_REQUESTED). */
    @Test fun cleaned() {
        val pkg = "com.suyiiyii.live_record"
        for (how in listOf("SwipeUpClean", "OneKeyClean", "GarbageClean"))
            assertTrue(how, DeviceLog.cleaned(10, "[FORCE STOP] stop $pkg due to $how", xiaomi = true))
        assertEquals(false, DeviceLog.cleaned(10, "[FORCE STOP] stop $pkg due to SwipeUpClean", xiaomi = false))  // another make
        assertEquals(false, DeviceLog.cleaned(3, "[FORCE STOP] stop $pkg due to OneKeyClean", xiaomi = true))  // low memory
        assertEquals(false, DeviceLog.cleaned(10, "stop $pkg due to from pid 4451", xiaomi = true))  // adb am force-stop (AOSP)
        assertEquals(false, DeviceLog.cleaned(10, null, xiaomi = true))
    }

    /** The capture event (Slicer.micLoop) once per values, not per recording: the last ones in prefs, so a new process
     *  reading the same prefs logs the same values no more. */
    @Test fun changedAcrossLaunches() {
        val kv = HashMap<String, String>()
        fun prefs(): android.content.SharedPreferences {  // a launch: a new prefs object over what is on disk
            lateinit var edit: android.content.SharedPreferences.Editor
            edit = java.lang.reflect.Proxy.newProxyInstance(javaClass.classLoader, arrayOf(android.content.SharedPreferences.Editor::class.java)) { _, m, a ->
                if (m.name == "putString") kv[a[0] as String] = a[1] as String
                if (m.name == "commit") true else edit } as android.content.SharedPreferences.Editor
            return java.lang.reflect.Proxy.newProxyInstance(javaClass.classLoader, arrayOf(android.content.SharedPreferences::class.java)) { _, m, a ->
                when (m.name) { "getString" -> kv[a[0] as String] ?: a[1]; "edit" -> edit; else -> null } } as android.content.SharedPreferences
        }
        val v = mapOf("capture_gain_db" to 0, "audio_source" to "MIC").toSortedMap().toString()
        assertEquals(true, DeviceLog.changed(prefs(), "logLast:capture:phone", v))
        assertEquals("same values, next recording", false, DeviceLog.changed(prefs(), "logLast:capture:phone", v))
        assertEquals("same values in another order", false,
                     DeviceLog.changed(prefs(), "logLast:capture:phone", mapOf("audio_source" to "MIC", "capture_gain_db" to 0).toSortedMap().toString()))
        assertEquals("a value changed", true, DeviceLog.changed(prefs(), "logLast:capture:phone", mapOf("capture_gain_db" to 3, "audio_source" to "MIC").toSortedMap().toString()))
    }

    /** The debug interface's /events (SU-710): the newest 2000 while it is open, by number, none kept once it closes. */
    @Test fun tapped() {
        DeviceLog.tap = true
        val base = DeviceLog.tapped(0).first
        DeviceLog.tap((1..2500).map { JSONObject().put("i", it) })
        fun ns(after: Int) = DeviceLog.tapped(after).second.map { JSONObject(it).getInt("n") - base }
        assertEquals(base + 2500, DeviceLog.tapped(0).first)
        assertEquals((501..2500).toList(), ns(0))
        assertEquals((2401..2500).toList(), ns(base + 2400))
        assertEquals(emptyList<Int>(), ns(base + 2500))
        assertEquals(2400, JSONObject(DeviceLog.tapped(base + 2399).second.first()).getInt("i"))
        DeviceLog.tap = false
        DeviceLog.tap(listOf(JSONObject()))
        assertEquals(emptyList<String>(), DeviceLog.tapped(0).second)
    }

    /** Find-my-recorder log formatting (Ble.findLogEntry, aligned with Ble.swift): bound/nearby path, ring/stop,
     *  clamping, error codes and fallback device name. */
    @Test fun findLogEntry() {
        val okBound = Ble.findLogEntry("bound", "LR-R2C-8C83", 15, 42, null, "phone")
        assertEquals(Ble.FindLogEntry("LR-R2C-8C83", "找录音豆（响 15 秒）：LR-R2C-8C83（已连链路，42 ms）", null,
            "bound", "LR-R2C-8C83", 15, 42, null), okBound)

        val stopBound = Ble.findLogEntry("bound", "LR-R2C-8C83", 0, 35, null, "phone")
        assertEquals("停止找录音豆：LR-R2C-8C83（已连链路，35 ms）", stopBound.text)
        assertEquals(null, stopBound.level)

        val okNearby = Ble.findLogEntry("nearby", "LR-R2C-9A01", 99, -5, null, "phone")
        assertEquals(Ble.FindLogEntry("LR-R2C-9A01", "找录音豆（响 60 秒）：LR-R2C-9A01（附近直连，0 ms）", null,
            "nearby", "LR-R2C-9A01", 60, 0, null), okNearby)

        for (code in listOf("findUnsupported", "findTimeout", "findConnectFailed", "findWriteFailed", "notConnected", "findNotFound", "bluetoothOff")) {
            val fail = Ble.findLogEntry("nearby", "LR-P3-116C", 5, 210, code, "phone")
            assertEquals("找录音豆（响 5 秒）失败：LR-P3-116C（附近直连，$code，210 ms）", fail.text)
            assertEquals("warn", fail.level)
            assertEquals("LR-P3-116C", fail.device)
        }

        val cancelled = Ble.findLogEntry("nearby", "LR-P3-116C", 5, 120, "cancelled", "phone")
        assertEquals(null, cancelled.level)
        assertEquals("找录音豆（响 5 秒）失败：LR-P3-116C（附近直连，cancelled，120 ms）", cancelled.text)

        val fallback = Ble.findLogEntry("nearby", "   ", 5, 10, "findNotFound", "LR-R2C-0001")
        assertEquals("LR-R2C-0001", fallback.device)
        assertEquals("LR-R2C-0001", fallback.target)
        assertEquals("warn", fallback.level)

        val cleaned = Ble.findLogEntry("nearby", "LR-R2C 0001", 5, 10, null, "phone")
        assertEquals("LR-R2C_0001", cleaned.device)
    }
}
