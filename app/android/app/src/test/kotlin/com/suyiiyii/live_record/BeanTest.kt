package com.suyiiyii.live_record

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.math.BigInteger
import java.nio.ByteBuffer
import java.security.KeyFactory
import java.security.KeyPair
import java.security.interfaces.ECPublicKey
import java.security.spec.ECPrivateKeySpec

/** The bean's protocol against ws/soundcore's byte vectors (fixtures/bean-crypto.json, 0BSD), and BeanSync against a
 *  fake bean (FakeBean below: synthetic keys, files and audio, a made-up serial and MAC; nothing of a real bean). */
class BeanTest {
    @get:Rule val tmp = TemporaryFolder()  // deleted after each test, failed or not
    private val v = JSONObject(javaClass.getResource("/bean-crypto.json")!!.readText())
    private fun hex(s: String) = s.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    private fun field(o: String, k: String) = hex(v.getJSONObject(o).getString(k))

    @Test fun commands() {  // ws/soundcore's command vectors
        assertEquals("08ee0000000101" + "0a0002", Bean.hex(Bean.info()))
        assertEquals("08ee0000001a0e0c0000002a", Bean.hex(Bean.list(0)))
        assertEquals("04030201fb", Bean.hex(Bean.clock(0x01020304, -5).let { it.copyOfRange(9, it.size - 1) }))
        assertEquals("a60000000403020101", Bean.hex(Bean.transfer(0x01020304, 166, true).let { it.copyOfRange(9, it.size - 1) }))
        for (f in listOf(Bean.info(), Bean.list(3), Bean.clock(1, 8), Bean.transfer(1, 0, false), Bean.hello(ByteArray(65)))) assertTrue(Bean.allowed(f))
    }

    @Test fun onlyFiveCommandsGoOut() {
        assertEquals(setOf(0x0101, 0x01A6, 0x2E01, 0x1A0E, 0x1A07), Bean.SENDS)
        // bind, auth, unbind, the record button, delete, Wi-Fi, completion ack, SPP reads, factory reset and OTA, a log read
        for (cmd in listOf(0x0B87, 0x0B8B, 0x0B01, 0x01B8, 0x1882, 0x1A10, 0x1A05, 0x1A02, 0x1A0A, 0x1A0F, 0x1A11, 0xFF20, 0xFF01, 0x1B0E))
            assertThrows(IllegalArgumentException::class.java) { Bean.frame(cmd shr 8, cmd and 255) }
        // a frame made some other way: well formed, and still not sent
        fun made(type: Int, id: Int, vararg p: Byte) = byteArrayOf(0x08, 0xEE.toByte(), 0, 0, 0, type.toByte(), id.toByte(), (10 + p.size).toByte(), 0)
            .plus(p).let { it + it.sum().toByte() }
        assertFalse(Bean.allowed(made(0x0B, 0x87)))
        // the record button: its start alone (the frame sent to the owner's bean, 10-25), never a stop (00) or pause (02)
        assertEquals("08ee00000018820b00019c", Bean.hex(Bean.start()))
        assertTrue(Bean.allowed(Bean.start()))
        assertArrayEquals(Bean.start(), made(0x18, 0x82, 1))
        for (p in listOf<Byte>(0, 2)) assertFalse(Bean.allowed(made(0x18, 0x82, p)))
        assertFalse(Bean.allowed(made(0x18, 0x82)))
        assertFalse(Bean.allowed(made(0x18, 0x82, 1, 0)))
        val info = Bean.info()
        assertFalse(Bean.allowed(info.copyOf().also { it[9] = 0 }))  // a wrong sum
        // a delete: only of a file the server has whole, framed and sent for that file alone (ws/soundcore's vector)
        assertThrows(IllegalArgumentException::class.java) { Bean.delete(0x01020304, emptySet()) }
        assertThrows(IllegalArgumentException::class.java) { Bean.delete(0x01020304, setOf(7)) }
        val del = Bean.delete(0x01020304, setOf(0x01020304))
        assertEquals("08ee0000001a100e00" + "04030201", Bean.hex(del).dropLast(2))
        assertTrue(Bean.allowed(del, setOf(0x01020304)))
        assertFalse(Bean.allowed(del))
        assertFalse(Bean.allowed(del, setOf(7)))
    }

    @Test fun reader() {  // ws/soundcore's framing vectors: one frame, and one split over notifications after junk
        val r = Bean.Reader()
        val f = r.push(hex("09ff00000110a20a00c5")).single()
        assertEquals(listOf(0x10, 0xA2, 1, 0), listOf(f.type, f.id, f.status, f.payload.size))
        assertTrue(r.push(hex("de09")).isEmpty())
        assertTrue(r.push(hex("ff00000110a2")).isEmpty())
        assertEquals(0x10A2, r.push(hex("0a00c5")).single().cmd)
        // a frame whose sum is off is skipped, the next one is read
        assertEquals(0x10A2, r.push(hex("09ff00000110a20a00c4") + hex("09ff00000110a20a00c5")).single().cmd)
        assertFalse(Bean.Frame(0x01, 0x01, 0x11, ByteArray(0)).ok)  // device commands: status 1 only
        assertTrue(Bean.Frame(0x1A, 0x07, 0x11, ByteArray(0)).ok)
    }

    @Test fun crypto() {
        assertArrayEquals(field("aes_256_ctr", "ciphertext_hex"),
            Bean.ctr(field("aes_256_ctr", "key_hex"), field("aes_256_ctr", "iv_hex"), field("aes_256_ctr", "plaintext_hex")))
        assertArrayEquals(field("hkdf_sha256", "derived_key_hex"), Bean.hkdf(field("hkdf_sha256", "shared_secret_hex")))
        // ECDH: the app's private value 3, the device's public key (its private value 4)
        val like = Bean.keys().public as ECPublicKey
        val app = Bean.point(field("ecdh_p256", "app_public_key_hex"), like)
        assertArrayEquals(field("ecdh_p256", "app_public_key_hex"), Bean.pub(app))
        val mine = KeyPair(app, KeyFactory.getInstance("EC").generatePrivate(ECPrivateKeySpec(BigInteger.valueOf(3), like.params)))
        val device = field("ecdh_p256", "device_public_key_hex")
        val shared = field("ecdh_p256", "shared_secret_hex")
        assertArrayEquals(shared, Bean.shared(mine, Bean.point(device, like)))
        assertArrayEquals(Bean.hkdf(shared), Bean.session(mine, device + shared))
        assertThrows(IllegalArgumentException::class.java) { Bean.session(mine, device + ByteArray(32)) }  // not the secret we got
        assertArrayEquals(field("file_key", "file_key_hex"),
            Bean.fileKey(field("file_key", "session_key_hex"), field("file_key", "session_nonce_hex"), field("file_key", "encrypted_file_key_hex")))
        val nonce = field("audio_counter", "nonce_hex")
        assertArrayEquals(field("audio_counter", "counter_hex"), Bean.iv(nonce, 3))
        assertArrayEquals(field("audio_counter", "max_counter_hex"), Bean.iv(nonce, Bean.MAX_SEQ))
        assertThrows(IllegalArgumentException::class.java) { Bean.iv(nonce, Bean.MAX_SEQ + 1) }
        assertArrayEquals(field("audio_slice", "plaintext_hex"),
            Bean.opus(field("file_key", "file_key_hex"), nonce, Bean.Slice(3, 0, field("audio_slice", "ciphertext_hex"))))
    }

    @Test fun parsing() {
        val unit = Bean.le32(7) + byteArrayOf(5) + ByteArray(160) { it.toByte() } + byteArrayOf(0)
        val s = Bean.slices(unit + unit).first()
        assertEquals(7L, s.seq); assertEquals(5, s.flags)
        assertArrayEquals(ByteArray(160) { it.toByte() }, s.data)
        assertThrows(IllegalArgumentException::class.java) { Bean.slices(unit.copyOf(165)) }
        val hw = Bean.info(FakeBean(0).info())
        assertEquals(listOf(80, "battery", "01.00", 20_000_000L, 60, false), listOf(hw["battery"], hw["charge"], hw["fw"], hw["free_kb"], hw["case_battery"], hw["recording"]))
        assertEquals("fake000000000001", Bean.serial(FakeBean(0).info()))
        assertEquals(listOf(10, 100, 100), listOf(Bean.pct(0), Bean.pct(9), Bean.pct(100)))
        val l = Bean.listing(Bean.u16le(2) + Bean.le32(11) + Bean.le32(2000) + Bean.le32(12) + Bean.le32(4000) + Bean.le32(13) + ByteArray(4))
        assertEquals(listOf(11L to 2000L, 12L to 4000L), l.files)
        assertEquals(13L, l.open)
        // the name is from the MAC in the manufacturer data (company id first), whatever address it comes from
        val adv = byteArrayOf(0, 0, 0x0A, 0x0B, 0x91.toByte(), 0, 0)
        assertEquals("D3200-0A0B", Bean.name(0x0002, adv))
        assertEquals(0x91, Bean.flags(0x0002, adv))
        assertNull(Bean.name(0x0002, byteArrayOf(1, 2, 3)))
        assertTrue(Bean.isBean("D3200-0A0B")); assertFalse(Bean.isBean("LR-P3-0A0B"))
    }

    /** What a fake bean records goes up as pieces, each unit once and dated by its seq: the file being recorded from
     *  its start (begun 30 s before) on to live, on in the next file it rotates to, a drop mid-file resumed by its byte
     *  offset, a hole asked for again once the recording stops, then the end after everything uploads. A file from
     *  before the bean was added is never asked for. */
    @Test fun sync() {
        val dir = tmp.newFolder()
        val chunks = File(dir, "chunks"); val state = File(dir, "state.json")
        val t0 = 1_793_000_000_000L
        val since = t0 - 3_600_000
        val bean = FakeBean(t0)
        val a = (t0 - 30_000) / 1000; val old = since / 1000 - 100
        var b = 0L
        bean.recording = true; bean.open = a; bean.listed[old] = 60_000
        bean.onTransfer = { file, from, live ->
            when {
                file == bean.open && file == a -> {  // from the offset asked (realtime=0), on to live
                    bean.header(file, 0xFFFFFFFFL)
                    bean.units(file, (from..1749L).toList(), last = 1749)
                    bean.complete(file)
                    b = (bean.now + 5000) / 1000 + 1
                    bean.rotation(b); bean.open = b; bean.listed[a] = 35_000
                }
                file == bean.open && file == b && from == 0L -> {
                    bean.header(file, 0xFFFFFFFFL)
                    bean.units(file, (0L..199L).toList())
                    bean.script += { throw IOException("link dropped") }
                }
                file == bean.open && file == b -> {  // again after the drop, from its offset; ten units lost on the way
                    bean.header(file, 0xFFFFFFFFL)
                    bean.units(file, (200L..249L) + (260L..299L), last = 299)
                    bean.complete(file)
                    bean.push(0x1882, byteArrayOf(0))
                    bean.recording = false; bean.open = 0; bean.listed[b] = 6000
                }
                file != bean.open && file == a -> { bean.header(file, 1750L * Bean.UNIT); bean.units(file, (from..1749L).toList(), last = 1749); bean.complete(file) }
                file != bean.open && file == b -> { bean.header(file, 300L * Bean.UNIT); bean.units(file, (from..299L).toList(), last = 299); bean.complete(file) }
                else -> fail("asked for $file from $from live $live")
            }
        }
        val one = BeanSync("D3200-0A0B", state, chunks, bean)
        assertEquals("link dropped", assertThrows(IOException::class.java) { one.session(since, "") }.message)
        val anchorA = one.files[a]!!.anchor
        val anchors = one.files.mapValues { it.value.anchor }  // the files go once deleted on the bean
        assertEquals("the bean's clock: a read from 0 starts behind, its first unit is not now", a * 1000, anchorA)
        assertNull("closed A is pending while B records: no hold", bean.held)
        assertTrue("live never sets a hold", bean.holds.isEmpty())
        assertEquals("each live transfer: its pieces go up ahead of a backlog", listOf(anchors[a]!! - 60_000, anchors[b]!! - 60_000), bean.liveFroms)
        assertTrue(Bean.u32(bean.sentOf(0x01A6), 0) in t0 / 1000 - 1..t0 / 1000 + 1)

        // a new session (what the phone knows of the files read back): on in B from its offset, then the backlog
        val pieces = mutableListOf<Pair<Long, List<ByteArray>>>()
        bean.script += {  // the uploader takes every piece, then time goes on
            for (f in Uploader.queue(chunks)) { pieces += Uploader.startMs(f) to packets(f); f.delete() }
            bean.now += 1000
        }
        bean.script += { bean.now += 6000 }
        val two = BeanSync("D3200-0A0B", state, chunks, bean)
        bean.confirmed = { two.deletable }
        assertThrows(IOException::class.java) { two.session(since, "") }
        assertEquals(listOf(Triple(a, 0L, false), Triple(b, 0L, false), Triple(b, 200L, false), Triple(b, 250L, false)), bean.transfers)
        assertTrue(bean.logs.any { it.first == "bean_gap" && "250..259" in it.second })
        assertEquals("live again from its offset; the backlog sets none", listOf(anchors[b]!! + 200 * 20 - 60_000), bean.liveFroms.drop(2))

        val seen = mutableMapOf<Long, MutableList<Long>>()
        for ((start, ps) in pieces) {
            assertEquals("stereo", 2, ps[0][9].toInt())
            for ((i, p) in ps.drop(2).withIndex()) {
                val seq = ByteBuffer.wrap(p, 1, 4).int.toLong()
                val file = if (p[5] == (a % 251).toByte()) a else b
                assertEquals(0xBC.toByte(), p[0])  // decrypted
                assertEquals("dated by its seq", anchors[file]!! + seq * 20, start + i * 20)
                seen.getOrPut(file) { mutableListOf() } += seq
            }
        }
        assertEquals("each unit once", (0L..1749L).toList(), seen[a]!!.sorted())
        assertEquals((0L..299L).toList(), seen[b]!!.sorted())
        assertNull("all up: no hold", bean.held)
        assertEquals(listOf(anchors[b]!! + 300 * 20), bean.ends)
        assertFalse(bean.transfers.any { it.first == old })
        assertEquals("whole on the server: off the bean, once", listOf(a, b), bean.deleted)
    }

    @Test fun rolloverWithoutComplete() = rollover(false)

    @Test fun rolloverWithLateComplete() = rollover(true)

    @Test fun handStopThenRecordDoesNotStallOldFile() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val a = t0 / 1000; val b = a + 60
        val bean = FakeBean(t0)
        bean.recording = true; bean.open = a; bean.listed[a] = 0
        bean.onTransfer = { file, _, _ ->
            if (file == bean.open) {
                bean.header(file, 0xFFFFFFFFL); bean.units(file, (0L..24L).toList())
            } else {
                bean.header(file, 25L * Bean.UNIT, code = 3)
            }
        }
        bean.script += {
            bean.recording = false; bean.open = 0; bean.listed[a] = 500
            bean.push(0x1882, byteArrayOf(0)); bean.complete(a)
        }
        repeat(40) { bean.script += {} }
        bean.script += {
            bean.recording = true; bean.open = b; bean.listed[b] = 0
            bean.push(0x1882, byteArrayOf(1)); bean.rotation(b)
        }
        bean.script += {}
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        assertThrows(IOException::class.java) { sync.session(t0 - 1000, "") }
        assertEquals(0, bean.logs.count { it.first == "bean_stall" })
        assertEquals("a's tail from its last unit had: its length unknown", listOf(Triple(a, 0L, false), Triple(a, 24L, false), Triple(b, 0L, false)), bean.transfers)
        assertEquals("the button alone restarts recording", 0, bean.starts)
    }

    /** A link that stays up but slows (the iPhone in the background, 10-28): once a live transfer has caught up (within
     *  10 s), the status says how far behind it is (live_lag_s), and bean_lag is logged once past a minute and once back
     *  within 10 s, not for every unit. Before that it is filling a tail: not live audio running late. */
    @Test fun slowLiveLinkReportsLag() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        bean.recording = true; bean.open = t0 / 1000; bean.listed[t0 / 1000] = 0
        bean.onTransfer = { file, _, _ ->
            bean.header(file, 0xFFFFFFFFL)
            bean.units(file, (0L until 1800L).toList(), ms = 60)  // a third of real time: 36 s of audio in 108 s, 72 s behind
            bean.units(file, (1800L until 6000L).toList(), ms = 5)  // then four times: 9 s behind at the end
        }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        assertThrows(IOException::class.java) { sync.session(t0 + 1000, "") }  // begun before the bean was added: realtime=1
        assertEquals(listOf(Triple(t0 / 1000, 0L, true)), bean.transfers)
        assertFalse("not live yet when connected", "live_lag_s" in bean.reports.first())
        val lags = bean.reports.mapNotNull { it["live_lag_s"] as Long? }
        assertEquals("a status a minute", 2, lags.size)
        assertTrue("two thirds of the first minute behind: ${lags[0]}", lags[0] in 38L..42L)
        assertTrue("catching up, 12 s in: ${lags[1]}", lags[1] in 33L..39L)
        assertEquals(listOf(false, true), bean.logs.filter { it.first == "bean_lag" }.map { "追上了" in it.second })
        val lag = bean.logFields[bean.logs.indexOfFirst { it.first == "bean_lag" }]
        assertTrue("units a second so far: ${lag["units_s"]}", (lag["units_s"] as Double) in 15.0..18.0)
        assertTrue("the bean's side with it", "bean_case_charging" in lag)
        assertEquals(0, bean.logs.count { it.first == "bean_stall" })
    }

    @Test fun tailFillIsNotLag() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0 + 120_000)  // recording for 2 min: its tail read from unit 0 with realtime=0
        bean.recording = true; bean.open = t0 / 1000; bean.listed[t0 / 1000] = 0
        bean.onTransfer = { file, _, _ ->
            bean.header(file, 0xFFFFFFFFL)
            bean.units(file, (0L until 450L).toList(), ms = 60)  // slow at first: 147 s behind after 27 s (no slower for a minute: slow())
            bean.units(file, (450L until 14000L).toList(), ms = 10)  // twice real time: caught up (2.5 s) 135.5 s on
            bean.units(file, (14000L until 18000L).toList())  // then live for 80 s
        }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") }
        assertEquals(listOf(Triple(t0 / 1000, 0L, false)), bean.transfers)
        val lags = bean.reports.drop(1).map { it["live_lag_s"] }
        // units that keep coming as recorded 2.5 s after their seq says date the file anew (reanchor()): the lag goes
        assertEquals("filling the tail at the first two, caught up, then dated anew", listOf(null, null, 2L, 0L), lags)
        assertEquals(0, bean.logs.count { it.first == "bean_lag" })
    }

    /** A live read (realtime=1) the bean takes back to unit 0 (11-08 16:42 on iOS: 20704→0 in one transfer), sends all again
     *  fast, then goes on live as far behind as that took, steadily: those units come late by the resend, not by the bean's
     *  clock, so they date nothing (the file went 41 s late for 2.5 h, and the fix at 19:05 overlapped 39 s). */
    @Test fun liveReadTakenBackDatesNothing() {
        val dir = tmp.newFolder(); val chunks = File(dir, "chunks")
        val t0 = 1_793_000_000_000L
        val openAt = t0 - 600_000; val a = openAt / 1000
        val bean = FakeBean(t0)
        bean.recording = true; bean.open = a; bean.listed[a] = 0
        bean.onTransfer = { file, _, _ ->
            bean.header(file, 0xFFFFFFFFL)
            bean.units(file, (30_000L until 31_500L).toList())  // live for 30 s
            bean.units(file, (0L until 31_500L).toList(), ms = 1)  // back to 0, 31.5 s
            bean.units(file, (31_500L until 36_000L).toList())  // then live again, 31.5 s behind, for 90 s
        }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), chunks, bean)
        assertThrows(IOException::class.java) { sync.session(t0 - 300_000, "") }  // begun before: read live only
        assertEquals(listOf(Triple(a, 0L, true)), bean.transfers)
        assertEquals("no jump from the resend", emptyList<String>(),
            bean.logs.filter { it.first == "bean_clock" && !it.second.contains("起点") }.map { it.second })
        assertEquals(0, sync.files[a]!!.anchors.size)
        assertEquals("units sent again are not late", 0, bean.logs.count { it.first == "bean_gap_time" })
        val late = piecesIn(chunks).filter { it.second >= 31_500 }.maxOf { kotlin.math.abs(it.first - (openAt + it.second * 20)) }
        assertTrue("dated by seq as before: $late ms off", late <= 100)
    }

    @Test fun reconnectAfterMissedResumeRestoresLiveGuard() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val id = t0 / 1000
        val bean = FakeBean(t0)
        bean.recording = true; bean.open = id; bean.listed[id] = 0
        bean.onTransfer = { file, _, _ ->
            bean.header(file, 0xFFFFFFFFL); bean.units(file, (0L..24L).toList())
            bean.push(0x1882, byteArrayOf(2))
        }
        repeat(40) { bean.script += {} }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        assertThrows(IOException::class.java) { sync.session(t0 - 1000, "") }
        assertEquals(0, bean.logs.count { it.first == "bean_stall" })
        // The bean resumes off-link: info says recording, with no 18/82 resume push on this connection.
        bean.onTransfer = { file, _, _ -> bean.header(file, 0xFFFFFFFFL) }
        repeat(40) { bean.script += {} }
        val before = bean.now
        val stalled = assertThrows(BeanSync.Again::class.java) { sync.session(t0 - 1000, "") }
        assertEquals("file $id: no audio for 30 s", stalled.message)
        assertFalse(stalled.naturalRollover)
        assertTrue(bean.now - before in 30_000L..36_000L)
        assertEquals(1, bean.logs.count { it.first == "bean_stall" })
        assertEquals(listOf(Triple(id, 0L, false), Triple(id, 25L, false)), bean.transfers)
        assertEquals(0, bean.starts)
    }

    /** 暂停 5 分钟 from the notification or the lock screen (SU-776): the bean's own pause (18/82 02, only then), the end
     *  kept across a kill, and the start (18/82 01) from the session that sees it pass; not paused when not recording,
     *  nothing started at the end once the button stopped it. */
    @Test fun personPausesTheBean() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val id = t0 / 1000
        fun made(type: Int, id: Int, vararg p: Byte) = byteArrayOf(0x08, 0xEE.toByte(), 0, 0, 0, type.toByte(), id.toByte(), (10 + p.size).toByte(), 0)
            .plus(p).let { it + it.sum().toByte() }
        assertFalse(Bean.allowed(Bean.pause())); assertTrue(Bean.allowed(Bean.pause(), pause = true))
        assertArrayEquals(made(0x18, 0x82, 2), Bean.pause())
        assertFalse("never a stop", Bean.allowed(Bean.stop(), pause = true))

        val bean = FakeBean(t0)
        bean.recording = true; bean.open = id; bean.listed[id] = 0
        bean.onTransfer = { file, _, _ -> bean.header(file, 0xFFFFFFFFL); bean.units(file, (0L..24L).toList()) }
        repeat(8) { bean.script += {} }
        var sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        bean.pausing = { sync.pausing }
        bean.onReady = { sync.request(BeanSync.Action.PAUSE, 60) }
        assertThrows(Exception::class.java) { sync.session(t0 - 1000, "") }
        val paused = bean.sent.filter { it.contentEquals(Bean.pause()) }
        assertEquals("one pause sent", 1, paused.size)
        assertTrue("${bean.logs}", bean.logs.any { it == "pause" to "暂停录音 1 分钟" })
        val until = sync.pausedUntil
        assertTrue(until > t0 && until == bean.pauseKept)
        assertEquals("no start of its own: the bean was recording", 0, bean.sent.count { it.contentEquals(Bean.start()) })

        // the app killed meanwhile: a new sync reads the end back and starts the bean once the time is up
        sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        bean.pausing = { sync.pausing }
        assertEquals(until, sync.pausedUntil)
        repeat(90) { bean.script += {} }
        assertThrows(Exception::class.java) { sync.session(t0 - 1000, "") }
        assertTrue("${bean.logs}", bean.logs.any { it == "resume" to "暂停到时，恢复录音" })
        assertTrue("started after the end", bean.sentAt[bean.sent.indexOfLast { it.contentEquals(Bean.start()) }] >= until)
        assertEquals(0L, sync.pausedUntil); assertEquals(0L, bean.pauseKept)

        // not recording: no pause
        bean.recording = false; bean.open = 0; bean.listed.clear()
        val before = bean.sent.size
        repeat(4) { bean.script += {} }
        bean.onReady = { sync.request(BeanSync.Action.PAUSE, 300) }
        assertThrows(Exception::class.java) { sync.session(t0 - 1000, "") }
        assertFalse(bean.sent.drop(before).any { it.contentEquals(Bean.pause()) })
        assertTrue(bean.logs.any { it.first == "pause" && "没在录音" in it.second })

        // An unconfirmed pause must never schedule a start.
        bean.recording = true; bean.open = id; bean.listed[id] = 0; bean.pauseLost = true
        val sent = bean.sent.size
        repeat(30) { bean.script += {} }
        bean.onReady = { sync.request(BeanSync.Action.PAUSE, 300) }
        assertThrows(Exception::class.java) { sync.session(t0 - 1000, "") }
        assertTrue("${bean.logs}", bean.logs.any { it.first == "pause" && "没成" in it.second })
        assertFalse("failed pause cannot start", bean.sent.drop(sent).any { it.contentEquals(Bean.start()) })
        assertEquals(0L, sync.pausedUntil)
    }

    @Test fun stopCancelsPersistedPauseEvenOnFailure() {
        for (echoOnly in listOf(false, true)) {
            val bean = FakeBean(wt0)
            bean.recording = true; bean.open = wt0 / 1000; bean.listed[bean.open] = 0
            bean.pauseKept = wt0 + 5000; bean.stopEchoOnly = echoOnly
            val sync = wifiSync(bean, tmp.newFolder())
            bean.stopping = { sync.stopping }
            val replies = mutableListOf<Boolean>()
            assertFalse(sync.request(BeanSync.Action.START))
            bean.onReady = {
                assertTrue(sync.request(BeanSync.Action.STOP) { replies += it })
                assertEquals(0L, bean.pauseKept)
                assertFalse(sync.request(BeanSync.Action.START))
            }
            repeat(12) { bean.script += {} }
            assertThrows(IOException::class.java) { sync.session(wt0 - 1000, "") }
            assertEquals(listOf(!echoOnly), replies)
            assertEquals(echoOnly, sync.recording)
            assertEquals(0L, sync.pausedUntil)
            assertTrue(bean.now > wt0 + 5000)
            assertEquals(1, bean.sent.count { it.contentEquals(Bean.stop()) })
            assertFalse(bean.sent.any { it.contentEquals(Bean.start()) })
        }
    }

    @Test fun vanishedFilesDropOnlyServerConfirmedRanges() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val whole = t0 / 1000 - 600; val queued = whole + 1; val refused = whole + 2; val hole = whole + 3
        val open = t0 / 1000
        val chunks = File(dir, "chunks").apply { mkdirs() }
        val state = File(dir, "state.json")
        state.writeText("{" + listOf(whole, queued, refused, hole).joinToString(",") { id ->
            "\"$id\":{\"a\":${id * 1000},\"h\":[[0,${if (id == hole) 5 else 10}]],\"t\":10,\"r\":0}"
        } + "}")
        File(chunks, "${queued * 1000}@D3200-0A0B.ogg").writeBytes(ByteArray(8))
        val bean = FakeBean(t0)
        bean.recording = true; bean.open = open; bean.listed[open] = 0
        bean.refused = setOf(refused * 1000)
        bean.onTransfer = { file, _, _ -> bean.header(file, 0xFFFFFFFFL); bean.units(file, (0L..24L).toList()) }
        val sync = BeanSync("D3200-0A0B", state, chunks, bean)
        repeat(2) { assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") } }
        assertEquals(setOf(queued, refused, hole, open), sync.files.keys)
        val restored = BeanSync("D3200-0A0B", state, chunks, bean)
        assertEquals(sync.files.keys, restored.files.keys)
        assertEquals(listOf(queued, refused, hole).map { sync.gap(sync.files[it]!!) }, listOf(null, null, 5L))
        assertEquals(1, bean.logs.count { it.first == "bean_gone" && "$whole" in it.second })
        assertTrue("listing cleanup never sends a delete", bean.deleted.isEmpty())
        assertEquals(setOf(open), bean.listed.keys)
    }

    @Test fun reconnectListingKeepsClosedFileRanges() {
        val dir = tmp.newFolder()
        val chunks = File(dir, "chunks")
        val t0 = 1_793_000_000_000L
        val a = t0 / 1000; val b = a + 1
        val c = a - 1
        val state = File(dir, "state.json")
        // State flushed by the old live connection before rollover; the bean briefly lists only the new file.
        state.writeText("""{"$a":{"a":$t0,"h":[[0,25]],"t":-1,"r":0},"$c":{"a":${t0 - 1000},"h":[[0,25]],"t":25,"r":0}}""")
        chunks.mkdirs()
        File(chunks, "${(c * 1000)}@D3200-0A0B.ogg").writeBytes(ByteArray(8))
        val bean = FakeBean(t0 + 5000)
        bean.recording = true; bean.open = b; bean.listed[b] = 0
        val sync = BeanSync("D3200-0A0B", state, chunks, bean)
        bean.onTransfer = { file, from, _ ->
            if (file == bean.open) {
                assertEquals(b, file)
                assertEquals("listing must keep closed files with received ranges", setOf(a, c), sync.files.keys)
                assertEquals(25L, sync.gap(sync.files[a]!!))
                val restored = BeanSync("D3200-0A0B", state, chunks, bean)
                assertEquals("ranges also survive saving and reloading", 25L, restored.gap(restored.files[a]!!))
                assertNull("a complete file must not be fetched again either", restored.gap(restored.files[c]!!))
                bean.header(b, 0xFFFFFFFFL); bean.units(b, (0L..24L).toList(), last = 24)
                bean.script += {
                    bean.recording = false; bean.open = 0; bean.listed[a] = 600; bean.listed[b] = 500
                    bean.push(0x1882, byteArrayOf(0)); bean.complete(b)
                }
            } else {
                assertEquals(a, file); assertEquals("only the real tail is fetched, from the last unit had: its length unknown", 24L, from)
                bean.header(a, 30L * Bean.UNIT); bean.units(a, (from..29L).toList(), last = 29); bean.complete(a)
            }
        }
        assertThrows(IOException::class.java) { sync.session(t0 - 1000, "") }
        assertEquals(listOf(Triple(b, 0L, false), Triple(a, 24L, false)), bean.transfers)
        assertNull(sync.gap(sync.files[a]!!))
    }

    /** The bean may open the next file without ending the old transfer; its tail waits until recording stops. */
    @Test fun manualStopStartDoesNotQualifyAsNaturalRollover() = rollover(false, manual = true)

    @Test fun pausedFileChangeDoesNotQualifyAsNaturalRollover() = rollover(false, paused = true)

    private fun rollover(late: Boolean, manual: Boolean = false, paused: Boolean = false) {
        val dir = tmp.newFolder()
        val chunks = File(dir, "chunks")
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        val a = t0 / 1000; val b = a + 1
        bean.recording = true; bean.open = a; bean.listed[a] = 0
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), chunks, bean)
        bean.onTransfer = { file, from, live ->
            when {
                file == bean.open && file == a -> {
                    bean.header(file, 0xFFFFFFFFL)
                    bean.units(file, (0L..24L).toList())
                    if (manual) {
                        bean.push(0x1882, byteArrayOf(0))
                        bean.push(0x1882, byteArrayOf(1))
                    }
                    if (paused) bean.push(0x1882, byteArrayOf(2))
                    bean.rotation(b, wait = 500)
                    bean.open = b; bean.listed[a] = 600; bean.listed[b] = 0
                }
                file == bean.open && file == b -> {
                    assertEquals("rollover flushed the old partial piece", 25, packets(Uploader.queue(chunks).single()).size - 2)
                    assertEquals("old tail remains pending", 25L, sync.gap(sync.files[a]!!))
                    assertEquals(-1L, sync.files[a]!!.total)
                    bean.header(file, 0xFFFFFFFFL)
                    bean.units(file, (0L..11L).toList())
                    if (late) bean.complete(a)
                    bean.units(file, (12L..24L).toList(), last = 24)
                    bean.script += {
                        assertEquals("old completion cannot end the new transfer", 1, bean.logs.count { it.first == "bean_xfer" && "文件 $a 传完" in it.second })
                        bean.push(0x1882, byteArrayOf(0)); bean.complete(b)
                        bean.recording = false; bean.open = 0; bean.listed[b] = 500
                    }
                }
                file != bean.open && file == a -> {
                    assertEquals("its length unknown: from the last unit had (backlog())", 24L, from)
                    bean.header(file, 30L * Bean.UNIT)
                    bean.units(file, (from..29L).toList(), last = 29); bean.complete(file)
                }
                else -> fail("asked for $file from $from live $live")
            }
        }
        val again = assertThrows(BeanSync.Again::class.java) { sync.session(t0 - 3_600_000, "") }
        assertEquals("file $a: rolled over to $b", again.message)
        assertEquals(!manual && !paused, again.naturalRollover)
        assertEquals("no rejoin on the old connection", listOf(Triple(a, 0L, false)), bean.transfers)
        assertEquals(25, packets(Uploader.queue(chunks).single()).size - 2)
        assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") }
        assertEquals(listOf(Triple(a, 0L, false), Triple(b, 0L, false), Triple(a, 24L, false)), bean.transfers)
        val seen = mutableMapOf<Long, MutableList<Long>>()
        for (piece in Uploader.queue(chunks)) for ((i, p) in packets(piece).drop(2).withIndex()) {
            val file = if (p[5] == (a % 251).toByte()) a else b
            val seq = ByteBuffer.wrap(p, 1, 4).int.toLong()
            assertEquals(0xBC.toByte(), p[0])
            assertTrue("anchor near the file's start", sync.files[file]!!.anchor - file * 1000 in 0L..3000L)
            assertEquals("dated by its own file and seq", sync.files[file]!!.anchor + seq * Bean.FRAME_MS, Uploader.startMs(piece) + i * Bean.FRAME_MS)
            seen.getOrPut(file) { mutableListOf() } += seq
        }
        assertEquals("old units and recovered tail, each once", (0L..29L).toList(), seen[a]!!.sorted())
        assertEquals("new units, including after the late completion", (0L..24L).toList(), seen[b]!!.sorted())
        assertEquals(2, bean.logs.count { it.first == "bean_xfer" && "文件 $a 传完" in it.second })  // live, then its missing tail
        assertEquals(1, bean.logs.count { it.first == "bean_xfer" && "文件 $b 传完" in it.second })
        assertNull(sync.gap(sync.files[a]!!))
    }

    /** 11-09: the button starts a recording mid catch-up (only 1A/06, no 18/82). No more of the old file comes: the
     *  session ends at once, not 30 s on and not a try of that file; the next goes live in the new file from its unit 0,
     *  and once the recording stops the old file goes on from where it stopped. */
    @Test fun recordingMidCatchUpGoesLiveAtOnce() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        val a = t0 / 1000 - 600; val b = t0 / 1000 + 10
        bean.listed[a] = 300 * Bean.FRAME_MS
        bean.script += {}  // the start: only echoed
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        bean.confirmed = { sync.deletable }
        var pressed = 0L
        bean.onTransfer = { file, from, realtime ->
            when {
                file == a && from == 0L -> {
                    bean.header(file, 300L * Bean.UNIT)
                    bean.units(file, (0L..99L).toList())
                    bean.script += {
                        pressed = bean.now
                        bean.recording = true; bean.open = b; bean.openAt = bean.now; bean.listed[b] = 0; bean.rotation(b, wait = 400)
                    }
                }
                file == b && !bean.recording -> bean.header(file, 30L * Bean.UNIT, code = 3)  // closed: its length, nothing after
                file == b -> {
                    bean.answer(file, from, realtime); bean.more(30)
                    bean.script += { bean.push(0x1882, byteArrayOf(0)); bean.complete(b); bean.recording = false; bean.open = 0; bean.listed[b] = 30 * Bean.FRAME_MS }
                }
                file == a -> { bean.header(file, 300L * Bean.UNIT); bean.units(file, (from..299L).toList(), last = 299); bean.complete(file) }
                else -> fail("asked for $file from $from realtime $realtime")
            }
        }
        val again = assertThrows(BeanSync.Again::class.java) { sync.session(t0 - 3_600_000, "") }
        assertEquals("file $a: the bean began recording $b", again.message)
        assertTrue("at once, not after the 30 s guard", bean.now - pressed < 1000)
        assertEquals("not a try", 0, sync.files[a]!!.tries)
        assertEquals(listOf(listOf(0L, 100L)), sync.files[a]!!.have.map { it.toList() })
        assertTrue(bean.logs.any { it.first == "bean_xfer" && "补传文件 $a 停在单元 100" in it.second })
        assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") }
        assertEquals("b's length unknown: from its last unit", listOf(a to 0L, b to 0L, a to 100L, b to 29L), bean.transfers.map { it.first to it.second })
        assertEquals("live in the new file from its unit 0", listOf(listOf(0L, 30L)), sync.files[b]!!.have.map { it.toList() })
        assertNull("the rest after the stop", sync.gap(sync.files[a]!!))
        assertEquals(0, sync.files[a]!!.tries)
    }

    @Test fun silentLiveStallReconnects() {
        val dir = tmp.newFolder()
        val chunks = File(dir, "chunks")
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        val id = t0 / 1000
        bean.recording = true; bean.open = id; bean.listed[id] = 0
        bean.onTransfer = { file, _, _ ->
            bean.header(file, 0xFFFFFFFFL)
            bean.units(file, (0L..24L).toList())
        }
        repeat(30) { bean.script += {} }
        bean.script += { bean.push(0x0103, byteArrayOf(7, 5), wait = 1001) }  // the link is up, but no audio arrives
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), chunks, bean)
        assertEquals("file $id: no audio for 30 s", assertThrows(BeanSync.Again::class.java) { sync.session(t0 - 3_600_000, "") }.message)
        assertEquals(25L, sync.gap(sync.files[id]!!))
        assertEquals(25, packets(Uploader.queue(chunks).single()).size - 2)
        assertEquals(1, bean.logs.count { it.first == "bean_stall" && "30 s" in it.second })

        // A fresh handshake discards any old stream still in flight before joining at the saved offset.
        bean.units(id, listOf(25L))
        bean.onTransfer = { file, from, live ->
            assertFalse("realtime=0, from the offset", live); assertEquals(25L, from)
            bean.header(file, 0xFFFFFFFFL); bean.units(file, (30L..54L).toList())
        }
        assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") }
        assertEquals(listOf(Triple(id, 0L, false), Triple(id, 25L, false)), bean.transfers)
        val seqs = Uploader.queue(chunks).flatMap { packets(it).drop(2).map { p -> ByteBuffer.wrap(p, 1, 4).int.toLong() } }
        assertEquals((0L..24L).toList() + (30L..54L).toList(), seqs.sorted())
        for (piece in Uploader.queue(chunks)) for ((i, p) in packets(piece).drop(2).withIndex()) {
            val seq = ByteBuffer.wrap(p, 1, 4).int.toLong()
            assertEquals(sync.files[id]!!.anchor + seq * Bean.FRAME_MS, Uploader.startMs(piece) + i * Bean.FRAME_MS)
        }
    }

    @Test fun liveHeaderWithoutUnitsReconnects() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        val id = t0 / 1000
        bean.recording = true; bean.open = id; bean.listed[id] = 0
        bean.onTransfer = { file, _, _ -> bean.header(file, 0xFFFFFFFFL) }
        repeat(100) { bean.script += {} }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        repeat(2) {
            val before = bean.now
            assertEquals("file $id: no audio for 30 s", assertThrows(BeanSync.Again::class.java) { sync.session(t0 - 1000, "") }.message)
            assertTrue("each reconnect waits for 30 s, even without BeanLink backoff", bean.now - before in 30_000L..36_000L)
        }
        assertEquals("one warning for the whole silent streak", 1, bean.logs.count { it.first == "bean_stall" })
    }

    @Test fun rolloverCode4LoopReconnects() {
        val dir = tmp.newFolder()
        val chunks = File(dir, "chunks")
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        val a = t0 / 1000; val b = a + 1
        bean.recording = true; bean.open = a; bean.listed[a] = 0
        bean.onTransfer = { file, _, _ ->
            if (file == a) {
                bean.header(a, 0xFFFFFFFFL); bean.units(a, (0L..24L).toList()); bean.rotation(b)
                bean.open = b; bean.listed[b] = 0
            } else bean.header(b, 0xFFFFFFFFL, code = 4)
        }
        repeat(150) { bean.script += {} }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), chunks, bean)
        assertEquals("file $a: rolled over to $b", assertThrows(BeanSync.Again::class.java) { sync.session(t0 - 1000, "") }.message)
        assertEquals(25, packets(Uploader.queue(chunks).single()).size - 2)
        repeat(2) {
            val before = bean.now
            assertEquals("file $b: no audio for 30 s", assertThrows(BeanSync.Again::class.java) { sync.session(t0 - 1000, "") }.message)
            assertTrue("code 4 cannot cause rapid reconnects", bean.now - before in 30_000L..36_000L)
        }
        assertTrue("several code-4 answers per connection", bean.transfers.count { it.first == b } > 4)
        assertEquals(1, bean.logs.count { "code 4" in it.second })
        assertEquals(1, bean.logs.count { it.first == "bean_stall" })
    }

    @Test fun pausedLiveDoesNotStall() {
        for (audio in listOf(false, true)) {
            val dir = tmp.newFolder()
            val t0 = 1_793_000_000_000L
            val bean = FakeBean(t0)
            val id = t0 / 1000
            bean.recording = true; bean.open = id; bean.listed[id] = 0
            bean.onTransfer = { file, _, _ ->
                bean.header(file, 0xFFFFFFFFL)
                if (audio) bean.units(file, (0L..24L).toList())
                bean.push(0x1882, byteArrayOf(2))
            }
            repeat(45) { bean.script += {} }
            bean.script += {
                assertTrue("pause passed 30 s without reconnect", bean.now - t0 >= 45_000)
                bean.push(0x1882, byteArrayOf(1))
            }
            repeat(20) { bean.script += {} }
            bean.script += { bean.units(id, listOf(25L)) }
            val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
            assertThrows(IOException::class.java) { sync.session(t0 - 1000, "") }
            assertEquals("resume gets a fresh grace period", 0, bean.logs.count { it.first == "bean_stall" })
            assertEquals(1, bean.transfers.size)
        }
    }

    /** A closed file is pending while live runs in another file. It cannot be fetched until stop, so live never
     *  sets a hold for it, and a previous app's persisted hold is released after its queued older pieces upload. */
    @Test fun closedBacklogWhileRecordingDoesNotHold() {
        for (persisted in listOf(false, true)) {
            val dir = tmp.newFolder()
            val t0 = 1_793_000_000_000L
            val bean = FakeBean(t0)
            val open = t0 / 1000
            val chunks = File(dir, "chunks").also { it.mkdirs() }
            bean.recording = true; bean.open = open
            bean.listed[open - 600] = 60_000; bean.listed[open] = 0
            if (persisted) bean.held = t0 - 60_000
            val queued = if (persisted) File(chunks, "${t0 - 1000}@D3200-0A0B.ogg").also { it.writeBytes(ByteArray(0)) } else null
            bean.onTransfer = { file, _, _ ->
                assertEquals("only the open file is read while recording", open, file)
                bean.header(file, 0xFFFFFFFFL)
                bean.units(file, (24L..123L).toList())
            }
            bean.script += { bean.now += 6000 }
            bean.script += {
                if (persisted) assertEquals("queued older pieces still hold", t0 - 60_000, bean.held)
                queued?.delete()  // the uploader takes the already-cut older piece
                bean.now += 6000
            }
            val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), chunks, bean)
            assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") }
            assertNull("closed backlog cannot hold a recording run", bean.held)
            assertTrue("no transient hold either", bean.holds.none { it != null })
        }
    }

    /** Live starts half a second into a file, then resumes past holes on reconnect. None of these holes should block
     *  finals while it records. */
    @Test fun openFileHolesDoNotHold() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        val id = t0 / 1000
        bean.recording = true; bean.open = id; bean.listed[id] = 0
        var seq = 24L
        bean.onTransfer = { file, _, _ ->
            bean.header(file, 0xFFFFFFFFL)
            bean.units(file, (seq..seq + 99).toList())
            bean.script += { throw IOException("link dropped") }
        }
        for (first in listOf(24L, 1600L, 4500L)) {
            seq = first
            val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
            assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") }
            assertNull("open-file hole at $first does not hold", bean.held)
        }
        assertFalse(bean.logs.any { it.first == "hold" })
    }

    /** An old app's persisted hold must go after upgrading, once its already-cut older pieces are uploaded,
     *  even though the open file still has a hole. */
    @Test fun oldOpenFileHoldIsReleased() {
        val dir = tmp.newFolder()
        val chunks = File(dir, "chunks")
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        bean.recording = true; bean.open = t0 / 1000; bean.listed[bean.open] = 0
        bean.held = t0 - 60_000
        bean.onTransfer = { file, _, _ ->
            bean.header(file, 0xFFFFFFFFL)
            bean.units(file, (24L..123L).toList())
        }
        repeat(2) { bean.script += { bean.now += 6000 } }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), chunks, bean)
        assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") }
        assertNull(bean.held)
        assertTrue(bean.logs.any { it.first == "hold" && "不再压住定稿" in it.second })
        assertEquals("the head the bean did not send is still missing", 0L, sync.gap(sync.files[bean.open]!!))
    }

    /** A transfer asked for right after the one before ended got code 4 (10-25): the next waits 200 ms as the SDK does,
     *  and a code 4 is asked again after a moment without counting as a try. */
    @Test fun paced() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        val p = t0 / 1000 - 600; val q = p + 100
        bean.listed[p] = 200; bean.listed[q] = 200
        var busy = true
        bean.onTransfer = { file, _, _ ->
            if (file == q && busy) { busy = false; bean.header(file, 10L * Bean.UNIT, code = 4) }
            else { bean.header(file, 10L * Bean.UNIT); bean.units(file, (0L..9L).toList(), last = 9); bean.complete(file) }
        }
        repeat(20) { bean.script += {} }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") }
        assertEquals(listOf(p, q, q), bean.transfers.map { it.first })
        val asked = bean.sent.indices.filter { bean.sent[it][5] == 0x1A.toByte() && bean.sent[it][6] == 0x07.toByte() }.map { bean.sentAt[it] }
        assertTrue("200 ms after p's end", asked[1] - asked[0] >= 200 + 10 * 20)
        assertTrue("and after the code 4", asked[2] - asked[1] >= 200)
        assertEquals("not a try", 0, sync.files[q]!!.tries)
        assertNull(sync.gap(sync.files[q]!!))
        assertEquals(1, bean.logs.count { "code 4" in it.second })
    }

    /** A closed file the phone has units 36..7322 of (a live read that began late and missed the end, 10-25): the
     *  re-pull from 0 is cut once unit 35 is in (the link goes: the bean cannot be stopped otherwise), not 7287 more
     *  units; the next connection asks from the tail's offset. */
    @Test fun headAndTail() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        val c = t0 / 1000 - 600
        val state = File(dir, "state.json").apply { writeText("""{"$c":{"a":${c * 1000},"t":-1,"r":0,"h":[[36,7323]]}}""") }
        bean.listed[c] = 7330L * 20
        bean.onTransfer = { file, from, _ -> bean.header(file, 7330L * Bean.UNIT); bean.units(file, (from..7329L).toList(), last = 7329); bean.complete(file) }
        bean.script += {}
        val sync = BeanSync("D3200-0A0B", state, File(dir, "chunks"), bean)
        assertThrows(BeanSync.Again::class.java) { sync.session(t0 - 3_600_000, "") }
        assertTrue("the rest not taken", bean.queued > 2000)
        assertEquals(7323L, sync.gap(sync.files[c]!!))
        assertTrue(bean.logs.any { "断开连接" in it.second })
        assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") }  // connected again
        assertEquals(listOf(Triple(c, 0L, false), Triple(c, 7323L, false)), bean.transfers)
        assertNull("all of it on the phone", sync.gap(sync.files[c]!!))
        assertEquals("the cut is not a try", 0, sync.files[c]!!.tries)
    }

    /** 10-25 T2: live, the link drops (the phone's Bluetooth off 30 s), back: the file from where the phone lacks it
     *  on to live, the bean stops; the tail on the same connection; then the app is killed before the pieces are up.
     *  The recording's end still goes to the server, once, after all of it is up. */
    @Test fun endAfterDropFillsAndKill() {
        val dir = tmp.newFolder()
        val chunks = File(dir, "chunks")
        val state = File(dir, "state.json")
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        val c = t0 / 1000
        bean.recording = true; bean.open = c; bean.openAt = t0; bean.listed[c] = 0
        var live = 0
        bean.onTransfer = { file, from, realtime ->
            if (file == bean.open && live++ == 0) {
                bean.answer(file, from, realtime); bean.more(1092)
                bean.script += { throw IOException("link gone") }
            } else if (file == bean.open) {
                bean.answer(file, from, realtime); bean.more(5688 - from.toInt())
                bean.push(0x1882, byteArrayOf(0)); bean.complete(file)
                bean.recording = false; bean.open = 0; bean.listed[c] = 5699L * 20
            } else {
                bean.header(file, 5699L * Bean.UNIT); bean.units(file, (from..5698L).toList(), last = 5698); bean.complete(file)
                if (from > 0) bean.script += { throw IOException("app killed") }
            }
        }
        val since = t0 - 3_600_000
        val sync = BeanSync("D3200-0A0B", state, chunks, bean)
        bean.confirmed = { sync.deletable }
        assertEquals("link gone", assertThrows(IOException::class.java) { sync.session(since, "") }.message)
        bean.now += 30_000
        assertEquals("app killed", assertThrows(IOException::class.java) { sync.session(since, "") }.message)
        assertEquals(listOf(Triple(c, 0L, false), Triple(c, 1092L, false), Triple(c, 5687L, false)), bean.transfers)  // the tail from the last unit had: its length unknown
        val anchor = sync.files[c]!!.anchor
        assertEquals("not yet: its pieces are not up", emptyList<Long>(), bean.ends)
        assertTrue("nothing off the bean before the server has it", bean.deleted.isEmpty())

        val again = BeanSync("D3200-0A0B", state, chunks, bean)  // the app back
        bean.confirmed = { again.deletable }
        bean.script += { for (f in Uploader.queue(chunks)) f.delete(); bean.now += 1000 }  // all of it goes up
        repeat(12) { bean.script += {} }
        assertThrows(IOException::class.java) { again.session(since, "") }
        assertEquals("the end, once", listOf(anchor + 5699L * 20), bean.ends)
        assertEquals(3, bean.transfers.size)
        assertEquals(listOf(c), bean.deleted)
    }

    /** A double tap is logged once, not again when a re-pull reads its units; a realtime unit far later on the wall
     *  clock than its seq says is logged (a pause would date what follows early). */
    @Test fun marksOnceAndTimeJumps() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        val d = t0 / 1000
        bean.recording = true; bean.open = d
        bean.onTransfer = { file, from, _ ->
            if (file == bean.open) {
                bean.header(file, 0xFFFFFFFFL)
                bean.units(file, (10L..60L).toList(), marks = setOf(40, 41, 42))
                bean.units(file, (61L..99L).toList(), last = 99, wait = 10_000)
                bean.push(0x1882, byteArrayOf(0)); bean.complete(file)
                bean.recording = false; bean.open = 0; bean.listed[d] = 100L * 20
            } else { bean.header(file, 100L * Bean.UNIT); bean.units(file, (from..99L).toList(), last = 99, marks = setOf(40, 41, 42)); bean.complete(file) }
        }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") }
        assertEquals(listOf(Triple(d, 0L, false), Triple(d, 0L, false)), bean.transfers)
        assertNull(sync.gap(sync.files[d]!!))
        assertEquals(1, bean.logs.count { it.first == "mark" })
        assertEquals(1, bean.logs.count { it.first == "bean_gap_time" })
    }

    /** Only an explicit start begins a file. A physical stop holds across reconnects. */
    @Test fun manualStart() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val since = t0 - 3_600_000
        val bean = FakeBean(t0)
        bean.startable = true
        bean.onTransfer = { file, from, _ ->
            if (file == bean.open) {  // units 0..35 lost on the way, until the button stops it
                bean.header(file, 0xFFFFFFFFL)
                bean.units(file, (36L..1999L).toList())
                bean.push(0x1882, byteArrayOf(0)); bean.complete(file)
                bean.recording = false; bean.open = 0; bean.listed[file] = 2000L * 20
            } else { bean.header(file, 2000L * Bean.UNIT); bean.units(file, (from..1999L).toList(), last = 1999); bean.complete(file) }
        }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        bean.onReady = { sync.request(BeanSync.Action.START) }
        assertThrows(BeanSync.Again::class.java) { sync.session(since, "") }
        val c = t0 / 1000  // the file the start began
        assertEquals(listOf(Triple(c, 0L, false), Triple(c, 0L, false)), bean.transfers)
        assertEquals(1, bean.starts)
        assertEquals(1, bean.sent.count { it.contentEquals(Bean.start()) })
        assertThrows(IOException::class.java) { sync.session(since, "") }  // the app's own reconnect: the stop holds
        assertEquals(1, bean.starts)
        assertNull("all of it on the phone", sync.gap(sync.files[c]!!))
        bean.startable = false
        bean.script += {}  // the wait for its new file
        assertThrows(IOException::class.java) { sync.session(since, "") }  // a new connection
        assertEquals("a new connection leaves the bean idle", 1, bean.starts)
        assertTrue(bean.sent.filter { it[5] == 0x18.toByte() }.all { it.contentEquals(Bean.start()) })
    }

    /** A live transfer never polls info: reports must follow the new file, stop, and battery/charge pushes. */
    @Test fun liveStatusFollowsPushes() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        bean.startable = true
        bean.onTransfer = { file, _, _ ->
            assertEquals(bean.open, file)
            bean.header(file, 0xFFFFFFFFL)
        }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        bean.onReady = { sync.request(BeanSync.Action.START) }
        bean.script += {
            assertTrue("new file updates hardware immediately", sync.hw["recording"] == true)
            bean.push(0x0103, byteArrayOf(8, 6))
            bean.push(0x0104, byteArrayOf(1, 1))
        }
        repeat(3) { seq -> bean.script += { bean.units(bean.open, listOf(seq.toLong()), wait = 20_000) } }
        bean.script += {
            val hw = bean.reports.last()
            assertEquals(listOf(true, 90, 70, "charging", true),
                listOf(hw["recording"], hw["battery"], hw["case_battery"], hw["charge"], hw["case_charging"]))
            bean.push(0x1882, byteArrayOf(0))
            bean.push(0x0104, byteArrayOf(0, 0))
            bean.push(0x0103, byteArrayOf(7, 5))
        }
        repeat(3) { seq -> bean.script += { bean.units(bean.open, listOf(seq + 3L), wait = 20_000) } }
        // begun before the bean was added: realtime=1 (a realtime=0 fill this slow would fall back: slowFillFallsBackToLive)
        assertThrows(IOException::class.java) { sync.session(t0 + 1000, "") }
        assertFalse(sync.recording)
        assertEquals(listOf(false, 80, 60, "battery", false), bean.reports.last().let {
            listOf(it["recording"], it["battery"], it["case_battery"], it["charge"], it["case_charging"])
        })
        assertEquals("no info command during live", 1, bean.sent.count { it[5] == 1.toByte() && it[6] == 1.toByte() })
        assertEquals("free space remains the last info reading", 20_000_000L, bean.reports.last()["free_kb"])
        assertEquals("previous reports are immutable snapshots", false, bean.reports.first()["recording"])
    }

    /** A button's record push updates status even before a file notification. */
    @Test fun buttonStatusFollowsPushes() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        repeat(3) { bean.script += {} }
        bean.script += {
            assertFalse(sync.recording)
            assertEquals(false, sync.hw["recording"])
            bean.push(0x1882, byteArrayOf(1))
        }
        bean.script += {
            assertTrue(sync.recording)
            assertEquals(true, sync.hw["recording"])
            bean.push(0x1882, byteArrayOf(0))
        }
        bean.script += {
            assertFalse(sync.recording)
            assertEquals(false, sync.hw["recording"])
        }
        assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") }
    }

    /** A one-byte charge notification updates the bean alone; an empty push changes nothing. */
    @Test fun shortChargePushKeepsCaseStatus() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        bean.recording = true; bean.open = t0 / 1000
        bean.onTransfer = { file, _, _ ->
            bean.header(file, 0xFFFFFFFFL)
            bean.push(0x0104, byteArrayOf(0, 1))
        }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        bean.script += {
            assertEquals("battery", sync.hw["charge"])
            assertEquals(true, sync.hw["case_charging"])
            bean.push(0x0104, byteArrayOf(1))
            bean.push(0x0104, byteArrayOf())
            bean.push(0x0103, byteArrayOf(0))
        }
        assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") }
        assertEquals("charging", sync.hw["charge"])
        assertEquals(true, sync.hw["case_charging"])
        assertEquals(80, sync.hw["battery"])
        assertEquals(60, sync.hw["case_battery"])
    }

    /** The bean echoes the start and records nothing (03.44 does, per ws/soundcore): not taken for a start; logged,
     *  not asked again, and the backlog goes on. */
    @Test fun startEchoedOnly() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        val p = t0 / 1000 - 600
        bean.listed[p] = 200
        bean.onTransfer = { file, _, _ -> bean.header(file, 10L * Bean.UNIT); bean.units(file, (0L..9L).toList(), last = 9); bean.complete(file) }
        repeat(3) { bean.script += {} }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        bean.onReady = { sync.request(BeanSync.Action.START) }
        assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") }
        assertEquals(1, bean.starts)
        assertTrue(bean.logs.any { "未收到录音状态" in it.second })
        assertFalse(sync.recording)
        assertEquals(false, sync.hw["recording"])
        assertEquals(listOf(Triple(p, 0L, false)), bean.transfers)
    }

    /** Recording at connect, its button pressed to stop it during the handshake (after the info, before the start is
     *  settled): that stop holds, no start. */
    @Test fun stopInHandshake() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        bean.recording = true; bean.open = t0 / 1000
        bean.onSend = { if (it == 0x01A6) { bean.push(0x1882, byteArrayOf(0)); bean.recording = false; bean.open = 0 } }
        repeat(3) { bean.script += {} }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        assertThrows(IOException::class.java) { sync.session(t0 - 3_600_000, "") }
        assertTrue(bean.logs.any { it.first == "bean_stop" })
        assertEquals("the stop holds", 0, bean.starts)
        assertEquals(false, sync.hw["recording"])
    }

    /** A transfer stalled 30 s ends the session (the link is let go), as a cut does: no new connection either, so a
     *  stop by hand still holds. */
    @Test fun stopHoldsAfterAStall() {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val since = t0 - 3_600_000
        val bean = FakeBean(t0)
        bean.startable = true
        var pulls = 0
        bean.onTransfer = { file, from, _ ->
            if (file == bean.open) {  // units 0..35 lost on the way
                bean.header(file, 0xFFFFFFFFL)
                bean.units(file, (36L..1999L).toList())
                bean.push(0x1882, byteArrayOf(0)); bean.complete(file)
                bean.recording = false; bean.open = 0; bean.listed[file] = 2000L * 20
            } else if (pulls++ == 0) { bean.header(file, 2000L * Bean.UNIT); bean.units(file, (0L..9L).toList()) }  // then nothing
            else { bean.header(file, 2000L * Bean.UNIT); bean.units(file, (from..1999L).toList(), last = 1999); bean.complete(file) }
        }
        repeat(40) { bean.script += {} }
        val sync = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean)
        bean.onReady = { sync.request(BeanSync.Action.START) }
        assertEquals("file ${t0 / 1000}: no audio for 30 s", assertThrows(BeanSync.Again::class.java) { sync.session(since, "") }.message)
        assertEquals(1, bean.starts)
        bean.script.clear()
        assertThrows(BeanSync.Again::class.java) { sync.session(since, "") }  // back for the rest of the head
        assertEquals("the bean stays stopped", 1, bean.starts)
    }

    /** Off the bean go only files the server has whole: not one with a hole, one with a piece the server refused or
     *  still queued, the file being recorded, or one from before the bean was added here; a whole one, once. */
    @Test fun prune() {
        val dir = tmp.newFolder()
        val chunks = File(dir, "chunks").apply { mkdirs() }; val state = File(dir, "state.json")
        val t0 = 1_793_000_000_000L
        val since = t0 - 3_600_000
        val old = since / 1000 - 100; val hole = t0 / 1000 - 900; val refused = hole + 100; val queued = hole + 200
        val whole = hole + 300; val open = hole + 400; val nay = hole + 500
        fun f(id: Long, h: String, wait: Long = 0) = "\"$id\":{\"a\":${id * 1000},\"t\":10,\"w\":$wait,\"h\":$h}"
        state.writeText("{" + listOf(f(old, "[[0,10]]"), f(hole, "[[0,4],[6,10]]", wait = t0 + 3_600_000), f(refused, "[[0,10]]"), f(queued, "[[0,10]]"),
            f(whole, "[[0,10]]"), f(open, "[[0,10]]"), f(nay, "[[0,10]]")).joinToString(",") + "}")
        File(chunks, "${queued * 1000}@D3200-0A0B.ogg").writeBytes(ByteArray(8))
        val bean = FakeBean(t0)
        for (id in listOf(old, hole, refused, queued, whole, nay)) bean.listed[id] = 200
        bean.refuseDelete = setOf(nay)  // the bean says no: it stays, and is not asked again
        bean.open = open
        bean.refused = setOf(refused * 1000 + 60)
        val sync = BeanSync("D3200-0A0B", state, chunks, bean)
        bean.confirmed = { sync.deletable }
        repeat(6) { bean.script += {} }
        bean.script += { File(chunks, "${queued * 1000}@D3200-0A0B.ogg").delete() }  // its last piece up
        repeat(12) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(since, "") }
        assertEquals(listOf(whole, nay, queued), bean.deleted)
        assertEquals(setOf(old, hole, refused, nay), bean.listed.keys)
        assertTrue(nay in sync.files)
        assertTrue(bean.logs.any { it.first == "bean_delete" && "$whole" in it.second && "10 个单元" in it.second })
        assertFalse(whole in sync.files)
        assertTrue(sync.deletable.isEmpty())
    }

    /** An Ogg file's packets (OpusHead, OpusTags, then the audio). */

    @Test fun timingIoFailuresDoNotChangeAuthenticationAudioOrTransportFailure() {
        for (failTransport in listOf(false, true)) {
            val dir = tmp.newFolder()
            val chunks = File(dir, "chunks")
            val t0 = 1_793_000_000_000L
            val id = t0 / 1000
            val bean = FakeBean(t0)
            bean.recording = true; bean.open = id; bean.listed[id] = 0
            bean.onTransfer = { file, _, _ ->
                bean.header(file, 0xFFFFFFFFL)
                bean.units(file, (0L..24L).toList())
            }
            val io = object : BeanSync.Io by bean {
                override fun send(frame: ByteArray) {
                    if (failTransport) throw IOException("original transport failure")
                    bean.send(frame)
                }
                override fun log(kind: String, text: String, level: String?, fields: Map<String, Any?>, at: Long?) {
                    if (kind == "bean_connect_step") throw IOException("timing log failure")
                    bean.log(kind, text, level, fields, at)
                }
            }
            val sync = BeanSync("D3200-ABCD", File(dir, "state.json"), chunks, io)
            val error = assertThrows(IOException::class.java) { sync.session(t0 - 1000, "") }
            if (failTransport) {
                assertEquals("original transport failure", error.message)
                assertTrue(bean.transfers.isEmpty())
            } else {
                assertEquals("out of script", error.message)
                assertEquals(listOf(Triple(id, 0L, false)), bean.transfers)
                assertEquals(25, packets(Uploader.queue(chunks).single()).size - 2)
            }
        }
    }

    /** 11-23: the bean stops while a realtime=0 read of the file being recorded is still behind (from unit 0, hours of
     *  it); the bean goes on sending it. The session ends at the stop with a log, and the rest is read as the closed
     *  file's catch-up on the next connection (syncTotal, the device page's progress), from where the phone lacks it;
     *  each unit once. */
    @Test fun stopWhileBehindGoesOnAsCatchUp() {
        val r = rec(600, emptyList(), watched = false)  // the bean at unit 30000, none of it here
        var total = 0L
        r.bean.onTransfer = { file, from, realtime ->
            if (file == r.bean.open) {
                r.bean.answer(file, from, realtime); r.bean.more(300)
                r.bean.push(0x1882, byteArrayOf(0)); r.bean.more(300)  // stopped: the read goes on
                r.bean.recording = false; r.bean.open = 0; r.bean.listed[r.id] = 30000L * 20
            } else {
                total = r.sync.syncTotalKb
                r.bean.header(file, 30000L * Bean.UNIT); r.bean.units(file, (from..29999L).toList(), last = 29999); r.bean.complete(file)
            }
        }
        assertEquals("file ${r.id}: the bean stopped, the rest as a catch-up",
            assertThrows(BeanSync.Again::class.java) { r.sync.session(0, "") }.message)
        assertTrue(r.bean.logs.any { it.first == "bean_xfer" && "豆子停录时还没追上实时" in it.second })
        assertThrows(IOException::class.java) { r.sync.session(0, "") }
        assertTrue("a catch-up: the device page's progress", total > 0)
        assertEquals("from the last unit had: its length unknown", listOf(Triple(r.id, 0L, false), Triple(r.id, 299L, false)), r.bean.transfers)
        assertTrue(r.bean.logs.any { it.first == "bean_xfer" && it.second.startsWith("补传文件 ${r.id} 开始：首单元 299") })
        assertEquals(listOf(0L, 30000L), r.f.have.single().toList())
        assertNull(r.sync.gap(r.f))
        assertEquals("each unit once", 30000L, piecesIn(r.chunks).sumOf { it.third })
        onlyReads(r.bean)
    }

    /** The bean stops while no read is on (here a refused live read's 30 s wait): the file just closed is listed anew
     *  and read as a catch-up in this connection, not the next. */
    @Test fun stopWithNoReadOnCatchesUpAtOnce() {
        val r = rec(100, listOf(0L to 5000L), watched = false)
        r.bean.onTransfer = { file, from, _ ->
            if (file == r.bean.open) r.bean.header(file, 0xFFFFFFFFL, code = 2)  // refused: liveAgain
            else { r.bean.header(file, 5050L * Bean.UNIT); r.bean.units(file, (from..5049L).toList(), last = 5049); r.bean.complete(file) }
        }
        r.bean.script += {}
        r.bean.script += { r.bean.push(0x1882, byteArrayOf(0)); r.bean.recording = false; r.bean.open = 0; r.bean.listed[r.id] = 5050L * 20 }
        assertThrows(IOException::class.java) { r.sync.session(0, "") }
        assertEquals("the closed file's tail in the same connection",
            listOf(Triple(r.id, 5000L, false), Triple(r.id, 4999L, false)), r.bean.transfers)
        assertEquals(listOf(0L, 5050L), r.f.have.single().toList())
        assertNull(r.sync.gap(r.f))
        onlyReads(r.bean)
    }

    /** The bean paused 3 min in the file it records, then on in it: the edge stays where the pause began (no backlog
     *  said meanwhile), the read goes on after it in the same transfer (not too_slow, not behind by the pause), each
     *  unit once. */
    @Test fun pauseFreezesTheEdge() {
        val r = rec(100, listOf(0L to 5000L), watched = false, units = 1500)  // fill_tail, caught up: live at unit 6500
        val during = mutableListOf<Map<String, Any?>>()
        r.bean.script += { r.bean.push(0x1882, byteArrayOf(2)) }
        repeat(180) { r.bean.script += { during += r.sync.owed } }
        r.bean.script += { r.bean.push(0x1882, byteArrayOf(1)); r.bean.openAt += 180_000; r.bean.more(7500) }
        r.bean.script += { during += r.sync.owed }
        assertThrows(IOException::class.java) { r.sync.session(0, "") }
        assertEquals("no backlog while paused nor after", emptyList<Any?>(), during.mapNotNull { it["backlog_s"] })
        assertEquals("one read across the pause", listOf(Triple(r.id, 5000L, false)), r.bean.transfers)
        assertEquals(listOf("fill_tail"), r.reasons)
        assertEquals(listOf(0L, 14000L), r.f.have.single().toList())
        assertTrue("units after it dated by the new anchor", (r.f.latest - r.f.anchor) in 179_900L..180_100L)
        assertEquals("the anchor past the pause: edge() by it alone", 0L, r.f.pausedMs)
        assertEquals("each unit once", 9000L, piecesIn(r.chunks).sumOf { it.third })
        onlyReads(r.bean)
    }

    /** Any read ends 30 s after its last unit: here a live read caught up when the bean stops, which then sends nothing
     *  more (no 1A/0A). The live guard is off once stopped (liveFile 0) and #408's end is for a read still behind;
     *  before, the session waited on with no end. */
    @Test fun stopThenSilenceEndsTheRead() {
        val r = rec(100, listOf(0L to 5000L), watched = false, units = 1500)  // fill_tail, caught up: live at unit 6500
        var stopped = 0L
        r.bean.script += { r.bean.push(0x1882, byteArrayOf(0)); r.bean.recording = false; r.bean.open = 0; r.bean.listed[r.id] = 6500L * 20; stopped = r.bean.now }
        repeat(60) { r.bean.script += {} }
        assertEquals("file ${r.id}: no audio for 30 s", assertThrows(BeanSync.Again::class.java) { r.sync.session(0, "") }.message)
        assertTrue("ended ${r.bean.now - stopped} ms after the stop", r.bean.now - stopped <= 31_000)
        assertEquals(listOf(0L, 6500L), r.f.have.single().toList())
        onlyReads(r.bean)
    }

    /** Paused over 30 s, then stopped: the pause is no silence of the read's 30 s, the end comes 30 s after the stop less
     *  the silence before the pause (the review: at once before). */
    @Test fun pauseThenStopEndsTheRead30sLater() {
        val r = rec(100, listOf(0L to 5000L), watched = false, units = 1500)
        var stopped = 0L
        r.bean.script += { r.bean.push(0x1882, byteArrayOf(2)) }
        repeat(45) { r.bean.script += {} }
        r.bean.script += { r.bean.push(0x1882, byteArrayOf(0)); r.bean.recording = false; r.bean.open = 0; r.bean.listed[r.id] = 6500L * 20; stopped = r.bean.now }
        repeat(60) { r.bean.script += {} }
        assertEquals("file ${r.id}: no audio for 30 s", assertThrows(BeanSync.Again::class.java) { r.sync.session(0, "") }.message)
        assertTrue("ended ${r.bean.now - stopped} ms after the stop", r.bean.now - stopped in 25_000..31_000)
    }

    /** The same with a unit 20 s into the pause (a read from behind still bringing stored units): only the silence since
     *  that unit is the pause's, the end still 30 s after the stop (the second review: 51 s, the whole pause added). */
    @Test fun unitInPauseThenStopEndsTheRead30sLater() {
        val r = rec(100, listOf(0L to 5000L), watched = false, units = 1500)
        var stopped = 0L
        r.bean.script += { r.bean.push(0x1882, byteArrayOf(2)) }
        repeat(20) { r.bean.script += {} }
        r.bean.script += { r.bean.units(r.id, listOf(6500L)) }
        repeat(40) { r.bean.script += {} }
        r.bean.script += { r.bean.push(0x1882, byteArrayOf(0)); r.bean.recording = false; r.bean.open = 0; r.bean.listed[r.id] = 6501L * 20; stopped = r.bean.now }
        repeat(60) { r.bean.script += {} }
        assertEquals("file ${r.id}: no audio for 30 s", assertThrows(BeanSync.Again::class.java) { r.sync.session(0, "") }.message)
        assertTrue("ended ${r.bean.now - stopped} ms after the stop", r.bean.now - stopped in 25_000..31_000)
    }

    /** The chip while read live only goes by the count, not fallback()'s 10 min: 11 min into one live read it still
     *  says 等停录后补 (held: recording), not 补传中 with no ETA (the review: held null after 10 min, till the next reconnect). */
    @Test fun liveOnlyChipHeldPast10Min() {
        val r = rec(100, listOf(0L to 5000L), watched = false)
        r.bean.onTransfer = { file, from, realtime ->
            if (!realtime) r.bean.header(file, 0xFFFFFFFFL, code = 2)  // refused
            else { r.bean.answer(file, from, realtime); r.bean.more(50) }
        }
        repeat(10) {
            if (r.bean.transfers.none { it.third }) { repeat(40) { r.bean.script += {} }; try { r.sync.session(0, "") } catch (_: Exception) {}; r.bean.script.clear() }
        }
        val held = mutableListOf<Any?>()
        repeat(700) { i -> r.bean.script += { r.bean.more(50); if (i % 100 == 99) held += r.sync.sync["held"] } }
        try { r.sync.session(0, "") } catch (_: Exception) {}
        assertTrue("one live read", r.bean.transfers.last().third)
        assertEquals(List(7) { "recording" }, held)
    }

    /** The review's D: a file read live only after TRIES realtime=0 misses (here refusals) is read at realtime=0 again
     *  once 10 min have gone since the last; before, never again until the app restarted. */
    @Test fun liveOnlyTriesRealtime0AgainAfter10Min() {
        val r = rec(100, listOf(0L to 5000L), watched = false)
        r.bean.onTransfer = { file, from, realtime ->
            if (!realtime) r.bean.header(file, 0xFFFFFFFFL, code = 2)  // refused
            else { r.bean.answer(file, from, realtime); r.bean.more(50) }
        }
        fun once() { repeat(40) { r.bean.script += {} }; try { r.sync.session(0, "") } catch (_: Exception) {}; r.bean.script.clear() }
        repeat(10) { if (r.bean.transfers.none { it.third }) once() }
        assertEquals("three refused, then live only", listOf(false, false, false, true), r.bean.transfers.map { it.third })
        once()
        assertTrue("within 10 min: live only still", r.bean.transfers.last().third)
        r.bean.now += BeanSync.FILL_MS
        once()
        assertEquals("10 min on: realtime=0 once, refused, then live only again", listOf(false, true), r.bean.transfers.takeLast(2).map { it.third })
        assertEquals(listOf("fill_hole", "live_fallback"), r.reasons.takeLast(2))
    }

    /** The file being recorded, begun `s` seconds ago, of which the phone has `have`; the bean as the 10-27 probe found
     *  it (FakeBean.answer): `units` of it a 1A/07, then the link goes. */
    private class Rec(val bean: FakeBean, val sync: BeanSync, val id: Long, val chunks: File) {
        val f get() = sync.files[id]!!
        val reasons get() = bean.logFields.mapNotNull { it["reason"] }
    }
    private fun rec(s: Long, have: List<Pair<Long, Long>>, watched: Boolean, units: Int = 600, total: Long = -1,
                    anchors: List<Pair<Long, Long>> = emptyList()): Rec {
        val dir = tmp.newFolder()
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        bean.openAt = t0 - s * 1000; bean.open = bean.openAt / 1000; bean.recording = true; bean.listed[bean.open] = 0
        bean.watched = watched
        val state = File(dir, "state.json")
        fun pairs(l: List<Pair<Long, Long>>) = l.joinToString(",", "[", "]") { "[${it.first},${it.second}]" }
        if (have.isNotEmpty()) state.writeText("""{"${bean.open}":{"a":${bean.openAt},"t":$total,"r":0,"h":${pairs(have)},"p":${pairs(anchors)}}}""")
        bean.onTransfer = { file, from, realtime -> bean.answer(file, from, realtime); bean.more(units) }
        val chunks = File(dir, "chunks")
        return Rec(bean, BeanSync("D3200-0A0B", state, chunks, bean), bean.open, chunks)
    }
    /** Only the five reads went out: no start (recording), no delete (the file is open). */
    private fun onlyReads(bean: FakeBean) {
        assertTrue(bean.sent.all { ((it[5].toInt() and 255) shl 8 or (it[6].toInt() and 255)) in Bean.SENDS })
        assertTrue(bean.deleted.isEmpty())
    }

    /** The live page open, the tail hole 50 s: read with realtime=0 from its start, caught up faster than real time,
     *  then on live in the same transfer; no hole left. */
    @Test fun watchedShortTailIsFilled() {
        val r = rec(190, listOf(0L to 7000L), watched = true, units = 6000)  // the bean at unit 9500
        assertThrows(IOException::class.java) { r.sync.session(0, "") }
        assertEquals(listOf(Triple(r.id, 7000L, false)), r.bean.transfers)
        assertEquals(listOf("tail_short"), r.reasons)
        assertFalse("50 s behind is no backlog", "backlog_s" in r.bean.reports.first())
        assertEquals(2500L, r.bean.logFields.first { it["reason"] != null }["hole_units"])
        assertTrue(r.bean.logs.any { "首单元 7000（请求从 7000 起）" in it.second })
        assertEquals(listOf(0L, 13000L), r.f.have.single().toList())
        assertTrue("caught up: the last units came as recorded", r.bean.now - r.bean.openAt in 13000L * 20..13000L * 20 + 100)
        onlyReads(r.bean)
    }

    /** The live page open, the tail hole 100 s: live now (realtime=1, from where the bean is), the hole kept. */
    @Test fun watchedLongTailGoesLive() {
        val r = rec(240, listOf(0L to 7000L), watched = true, units = 300)  // the bean at unit 12000
        assertThrows(IOException::class.java) { r.sync.session(0, "") }
        assertEquals(listOf(Triple(r.id, 7000L, true)), r.bean.transfers)
        assertEquals(listOf("live_now"), r.reasons)
        assertEquals(listOf(100L, "live"), r.bean.reports.first().let { listOf(it["backlog_s"], it["backlog_held"]) })
        assertEquals(listOf(listOf(0L, 7000L), listOf(12000L, 12300L)), r.f.have.map { it.toList() })
        onlyReads(r.bean)
    }

    /** Nobody watching: the older hole first (realtime=0), cut where the long stretch the phone has begins, then the
     *  tail from its own offset, on into live. */
    @Test fun unwatchedFillsOldestFirst() {
        val r = rec(80, listOf(0L to 100L, 400L to 2500L), watched = false, units = 3000)  // the bean at unit 4000
        assertThrows(BeanSync.Again::class.java) { r.sync.session(0, "") }
        assertEquals(listOf(listOf(0L, 2500L)), r.f.have.map { it.toList() })
        assertThrows(IOException::class.java) { r.sync.session(0, "") }
        assertEquals(listOf(Triple(r.id, 100L, false), Triple(r.id, 2500L, false)), r.bean.transfers)
        assertEquals(listOf("fill_hole", "fill_tail"), r.reasons)
        assertEquals(listOf(0L, 5500L), r.f.have.single().toList())
        onlyReads(r.bean)
    }

    /** The live page opens while a fill is over a minute behind: it ends (the link goes), the next start is live now
     *  and what was not read stays on the bean. */
    @Test fun watchedMidFillAborts() {
        val r = rec(202, listOf(0L to 100L), watched = false)  // the bean at unit 10100
        r.bean.script += { r.bean.watched = true; r.bean.more(300) }
        assertTrue(assertThrows(BeanSync.Again::class.java) { r.sync.session(0, "") }.message!!.startsWith("file ${r.id}: the live page opened"))
        val read = r.f.have.single()[1]
        assertTrue(read in 700L..1000L)
        assertThrows(IOException::class.java) { r.sync.session(0, "") }
        assertEquals(listOf(Triple(r.id, 100L, false), Triple(r.id, read, true)), r.bean.transfers)
        assertEquals(listOf("fill_tail", "watched_abort", "live_now"), r.reasons)
        // being read at first (no estimate before a minute of it: owe()), then held by the page
        assertEquals(listOf(200L, null, null), r.bean.reports.first().let { listOf(it["backlog_s"], it["backlog_held"], it["backlog_eta_s"]) })
        assertEquals("live", r.bean.reports.last()["backlog_held"])
        assertEquals("the hole stays", 2, r.f.have.size)
        onlyReads(r.bean)
    }

    /** The sync summary (ledger()) from its facts, the table iOS's BeanCheck reads too (fixtures/sync-ledger.json): what
     *  is lacking, why it waits and how long it takes, at the rate the backlog went down lately (none measured yet, under
     *  6 s a minute or held back: no estimate); closed files wait for the stop even while the open file is read or the
     *  page is open (11-08: 3.5 h said 补传中); a file the bean would not give is not 已同步 (11-19). */
    @Test fun ledger() {
        val rows = JSONObject(javaClass.getResource("/sync-ledger.json")!!.readText()).getJSONArray("ledger")
        for (i in 0 until rows.length()) {
            val row = rows.getJSONObject(i); val x = row.getJSONObject("in"); val out = row.getJSONObject("out")
            fun n(k: String) = x.optLong(k, 0)
            val got = BeanSync.ledger(n("now"), n("closed"), n("idle"), n("stuck"), x.optBoolean("watched"), x.optBoolean("live"),
                if (x.isNull("rate")) null else x.getDouble("rate"), x.optBoolean("recording", true), x.optBoolean("wifi"),
                n("done_kb"), n("total_kb"), if (x.isNull("kb_eta")) null else x.getLong("kb_eta"))
            val want = out.keys().asSequence().associateWith { k -> if (out.isNull(k)) null else out.get(k).let { if (it is Number) it.toLong() else it } }
            assertEquals(row.getString("name"), want, got)
        }
    }

    /** A new file (the bean rolled over, the phone back 1.5 s later) is read from unit 0, watched or not, and dated by
     *  the bean's clock (its first unit came late, not as recorded). */
    @Test fun newFileHeadIsFilled() {
        for (watched in listOf(false, true)) {
            val r = rec(10, emptyList(), watched)
            val a = r.id; val b = a + 11
            r.bean.script += { r.bean.now = b * 1000; r.bean.open = b; r.bean.openAt = b * 1000; r.bean.listed[b] = 0; r.bean.rotation(b) }
            assertTrue(assertThrows(BeanSync.Again::class.java) { r.sync.session(0, "") }.naturalRollover)
            r.bean.now += 1500
            assertThrows(IOException::class.java) { r.sync.session(0, "") }
            assertEquals(listOf(Triple(a, 0L, false), Triple(b, 0L, false)), r.bean.transfers)
            assertEquals(List(2) { if (watched) "tail_short" else "fill_tail" }, r.reasons)
            assertTrue(r.bean.logs.any { "文件 $b 开始：首单元 0（请求从 0 起）" in it.second })
            assertEquals(0L, r.sync.files[b]!!.have.first()[0])
            assertEquals(b * 1000, r.sync.files[b]!!.anchor)
            onlyReads(r.bean)
        }
    }

    /** A read the bean honoured (its first unit the offset asked) clears the file's misses: only misses in a row switch
     *  it to realtime=1. */
    @Test fun honouredFillClearsMisses() {
        val r = rec(100, listOf(0L to 1000L), watched = false)
        var n = 0
        r.bean.onTransfer = { file, from, realtime ->
            when (++n) {
                3 -> { r.bean.answer(file, from, realtime); r.bean.more(30); r.bean.script.addFirst { throw IOException("drop") } }
                6 -> { r.bean.answer(file, from, realtime); r.bean.more(30); r.bean.script.clear(); r.bean.script += { throw IOException("done") } }
                else -> r.bean.header(file, 0xFFFFFFFFL, code = 2)
            }
        }
        repeat(300) { r.bean.script += {} }
        for (i in 0..19) if (assertThrows(Exception::class.java) { r.sync.session(0, "") }.message == "done") break
        assertEquals(List(6) { false }, r.bean.transfers.map { it.third })
        assertEquals(List(6) { "fill_tail" }, r.reasons)
        assertEquals(listOf(0L, 1060L), r.f.have.single().toList())
    }

    /** The live page closes during a live read it began with a hole left behind (live_now): the read ends, the hole
     *  is filled with a cut, then the tail, on live. */
    @Test fun watchedEndFillsTheHole() {
        val r = rec(240, listOf(0L to 7000L), watched = true, units = 6000)  // the bean at unit 12000
        r.bean.script += { r.bean.watched = false; r.bean.more(300) }
        assertTrue(assertThrows(BeanSync.Again::class.java) { r.sync.session(0, "") }.message!!.startsWith("file ${r.id}: the live page closed"))
        assertThrows(BeanSync.Again::class.java) { r.sync.session(0, "") }  // the hole, cut where the live stretch begins
        assertEquals(listOf(0L, 18003L), r.f.have.single().toList())
        assertThrows(IOException::class.java) { r.sync.session(0, "") }
        assertEquals(listOf(Triple(r.id, 7000L, true), Triple(r.id, 7000L, false), Triple(r.id, 18003L, false)), r.bean.transfers)
        assertEquals(listOf("live_now", "watched_end", "fill_hole", "fill_tail"), r.reasons)
        assertEquals(5000L, r.bean.logFields.first { it["reason"] == "watched_end" }["hole_units"])
        assertEquals(listOf(0L, 24003L), r.f.have.single().toList())
        onlyReads(r.bean)
    }

    /** A live read not begun for the page (live_fallback, a file begun before the bean was added here) goes on when the
     *  page closes, even with a hole behind it. */
    @Test fun livePageClosingEndsOnlyItsOwnReads() {
        val r = rec(100, listOf(0L to 1000L), watched = false)
        var refused = 0
        r.bean.onTransfer = { file, from, realtime ->
            if (realtime) {
                r.bean.watched = false; r.bean.answer(file, from, true); r.bean.more(30)
                r.bean.script.clear(); r.bean.script += { throw IOException("done") }
            } else { r.bean.header(file, 0xFFFFFFFFL, code = 2); if (++refused == 3) r.bean.watched = true }
        }
        repeat(300) { r.bean.script += {} }
        for (i in 0..9) {
            val e = assertThrows(Exception::class.java) { r.sync.session(0, "") }
            if (e is BeanSync.Again) continue
            assertEquals("done", e.message); break
        }
        assertEquals(List(3) { "fill_tail" } + "live_fallback", r.reasons)
        val p = rec(100, emptyList(), watched = true, units = 30)
        p.bean.script += { p.bean.watched = false; p.bean.more(30) }
        assertThrows(IOException::class.java) { p.sync.session((p.id + 50) * 1000, "") }
        assertEquals(listOf("live_now"), p.reasons)
        assertEquals(listOf(5000L, 5060L), p.f.have.single().toList())
    }

    /** A bean that ignored the offset of the open file (starting where it is) cuts each fill of an older hole at once:
     *  three tries, then realtime=1 for that file. */
    @Test fun unfillableOpenHoleStopsAfterTries() {
        val r = rec(80, listOf(0L to 100L, 400L to 2500L), watched = false, units = 30)
        r.bean.onTransfer = { file, _, _ -> r.bean.answer(file, 0, realtime = true); r.bean.more(30) }
        repeat(3) { assertThrows(BeanSync.Again::class.java) { r.sync.session(0, "") } }
        assertThrows(IOException::class.java) { r.sync.session(0, "") }
        assertEquals(listOf(100L, 100L, 100L), r.bean.transfers.take(3).map { it.second })
        assertEquals(listOf("fill_hole", "fill_hole", "fill_hole", "live_fallback"), r.reasons)
        assertTrue(r.bean.transfers[3].third)
        onlyReads(r.bean)
    }

    /** A bean that refuses realtime=0 for the file it records (code 2, code 3, no answer, or a header and no unit in
     *  30 s): three tries, then live as before (realtime=1); the holes stay for after the stop. */
    @Test fun refusedFillFallsBackToLive() {
        for (code in listOf(2, 3, null, 0)) {
            val r = rec(100, listOf(0L to 1000L), watched = false)
            r.bean.onTransfer = { file, from, realtime ->
                if (realtime) {
                    r.bean.answer(file, from, true); r.bean.more(30)
                    r.bean.script.clear(); r.bean.script += { throw IOException("done") }
                } else if (code != null) r.bean.header(file, 0xFFFFFFFFL, code = code)
            }
            repeat(300) { r.bean.script += {} }
            for (i in 0..9) {  // the live guard may end a session meanwhile (Again): BeanLink connects again
                val e = assertThrows(Exception::class.java) { r.sync.session(0, "") }
                if (e is BeanSync.Again) continue
                assertEquals("done", e.message); break
            }
            assertEquals("code $code", List(3) { false } + true, r.bean.transfers.map { it.third })
            assertEquals(List(3) { "fill_tail" } + "live_fallback", r.reasons)
            assertEquals(1000L, r.f.have.first()[1])
            assertEquals(2, r.f.have.size)
        }
    }

    /** A realtime=0 read of the open file slower than real time (11-08: 0.67, one unit every 30 ms) never gets to live:
     *  a minute on, over a minute behind and no nearer, that file goes realtime=1 (live_fallback), its hole after the stop. */
    @Test fun slowFillFallsBackToLive() {
        val r = rec(100, listOf(0L to 1000L), watched = false)  // the bean at unit 5000
        r.bean.onTransfer = { file, from, realtime ->
            if (realtime) {
                r.bean.answer(file, from, true); r.bean.more(30)
                r.bean.script.clear(); r.bean.script += { throw IOException("done") }
            } else { r.bean.header(file, 0xFFFFFFFFL); r.bean.units(file, (from until from + 6000).toList(), ms = 30) }
        }
        for (i in 0..9) {
            val e = assertThrows(Exception::class.java) { r.sync.session(0, "") }
            if (e is BeanSync.Again) continue
            assertEquals("done", e.message); break
        }
        assertEquals(listOf("fill_tail", "too_slow", "live_fallback"), r.reasons)
        assertEquals(listOf(false, true), r.bean.transfers.map { it.third })
        val slow = r.bean.logFields.first { it["reason"] == "too_slow" }
        assertEquals(0.67, slow["pace"])
        assertEquals(33.3, slow["units_s"])
        assertTrue("the bean's side with it", "bean_battery" in slow)
        assertTrue("${slow["hole_units"]} units behind", (slow["hole_units"] as Long) in 5000L..5100L)
        assertEquals(2, r.f.have.size)  // the hole stays for after the stop
    }

    /** The open file with its length known and all of it on the phone (a live header that carried a size, or a unit
     *  with the end flag, kept in the state file): nothing older to fill, on from the tail; before, plan() threw at
     *  every connection (PR #230 review: a crash on iOS, reconnects without end here). */
    @Test fun openFileWholeGoesOnFromTail() {
        val r = rec(150, listOf(0L to 7000L), watched = false, total = 7000)  // the bean at unit 7500
        assertThrows(IOException::class.java) { r.sync.session(0, "") }
        assertEquals(listOf(Triple(r.id, 7000L, false)), r.bean.transfers)
        assertEquals(listOf("fill_tail"), r.reasons)
    }

    /** A file the bean began before it was added here: live only (realtime=1), its start is not this phone's (10-14). */
    @Test fun openFileBeforeSinceGoesLive() {
        val r = rec(100, emptyList(), watched = false, units = 30)  // the bean at unit 5000
        assertThrows(IOException::class.java) { r.sync.session((r.id + 50) * 1000, "") }
        assertEquals(listOf(Triple(r.id, 0L, true)), r.bean.transfers)
        assertEquals(listOf("live_now"), r.reasons)
        assertEquals(listOf(5000L, 5030L), r.f.have.single().toList())
    }

    /** Code 3 (nothing from that offset) for the file being recorded is not its end: no length, the rest still due. */
    @Test fun openFileCode3IsNoEnd() {
        val r = rec(10, listOf(0L to 400L), watched = false)
        r.bean.onTransfer = { file, _, _ -> r.bean.header(file, 0xFFFFFFFFL, code = 3) }
        assertThrows(IOException::class.java) { r.sync.session(0, "") }
        assertEquals(-1L, r.f.total)
        assertEquals(400L, r.sync.gap(r.f))
    }

    /** The pieces in the queue: start, first seq, units. */
    private fun piecesIn(chunks: File) = Uploader.queue(chunks).map { f ->
        val a = packets(f).drop(2)
        Triple(Uploader.startMs(f), ByteBuffer.wrap(a.first(), 1, 4).int.toLong(), a.size.toLong())
    }

    /** #233: a bean whose units take 20.015 ms by the phone's clock (750 ppm slow, as one was for half an hour on
     *  11-05), live 30 min, the link gone 2 min, then back (the app restarted: the file's anchors from the state file),
     *  with each slice the app uses (1 s in front, 20 s iOS in the background, 60 s Android with the screen off): each
     *  live piece within 60 ms of when its first unit was recorded, those read on return (the 2 min and the
     *  catch-up) by the anchor from before, off by what the bean drifted meanwhile (by seq × 20 ms alone the last were
     *  1.5 s early); each piece within 10 ms of where the one before ends, so the server's decoder goes on from it
     *  (audio.before()); bean_clock at most once in 10 min. */
    @Test fun driftingBeanIsDatedAnew() { for (slice in listOf(50, 1000, 3000)) drifting(slice) }
    private fun drifting(slice: Int) {
        val dir = tmp.newFolder()
        val chunks = File(dir, "chunks"); val state = File(dir, "state.json")
        val t0 = 1_793_000_000_000L
        val bean = FakeBean(t0)
        bean.slice = slice
        bean.unitUs = 20_015; bean.openAt = t0 - 1000; bean.open = bean.openAt / 1000; bean.recording = true; bean.listed[bean.open] = 0
        var n = 90_000
        bean.onTransfer = { file, from, realtime -> bean.answer(file, from, realtime); bean.more(n) }
        val one = BeanSync("D3200-0A0B", state, chunks, bean)
        assertThrows(IOException::class.java) { one.session(0, "") }
        val moves = one.files[bean.open]!!.anchors.size
        assertTrue("1.35 s in steps of 5–9 ms: $moves", moves in 100..300)
        val said = bean.logs.count { it.first == "bean_clock" }
        assertTrue("bean_clock $said", said in 1..3)
        bean.now += 120_000; n = 12_000
        val again = BeanSync("D3200-0A0B", state, chunks, bean)
        assertEquals("kept in the state file", one.files[bean.open]!!.anchors.map { it.toList() }, again.files[bean.open]!!.anchors.map { it.toList() })
        assertThrows(IOException::class.java) { again.session(0, "") }
        assertEquals(listOf(Triple(bean.open, 0L, false), Triple(bean.open, 90_000L, false)), bean.transfers)
        val ps = piecesIn(chunks)
        assertEquals("each unit once", 102_000L, ps.sumOf { it.third })
        var worst = 0L; var back = 0L; var end = 0L
        for ((start, seq, units) in ps) {
            val off = kotlin.math.abs(start - (bean.openAt + seq * bean.unitUs / 1000))
            if (seq in 90_000L until 102_000L) back = maxOf(back, off) else worst = maxOf(worst, off)
            assertTrue("slice $slice: piece at $seq ${start - end} ms after the one before", end == 0L || kotlin.math.abs(start - end) < 10)
            end = start + units * 20
        }
        assertTrue("slice $slice: live pieces within 60 ms (a minute of 750 ppm) of their time: $worst ms", worst <= 60)
        assertTrue("slice $slice: read on return within 0.25 s: $back ms", back <= 250)
    }

    /** A hole of the file being recorded filled later (#230, #187) is dated by the anchors in force at its units, not
     *  the latest: each piece by one of them. */
    @Test fun filledHoleKeepsItsAnchor() {
        val a = 1_793_000_000_000L - 80_000
        val r = rec(80, listOf(0L to 1000L, 2000L to 4000L), watched = false, units = 1500, anchors = listOf(1525L to a + 300, 2500L to a + 900))
        assertThrows(BeanSync.Again::class.java) { r.sync.session(0, "") }
        assertEquals(listOf(0L, 4000L), r.f.have.single().toList())
        val ps = piecesIn(r.chunks)
        assertEquals(1000L, ps.sumOf { it.third })
        for ((start, seq, units) in ps) {
            assertEquals("unit $seq", (if (seq < 1525) a else a + 300) + seq * 20, start)  // 1525: inside a 50-unit slice
            assertFalse("a piece across 1525", seq < 1525 && seq + units > 1525)
        }
        assertEquals(a + 900 + 2600 * 20, r.f.at(2600))
    }

    //
    // Wi-Fi fast transfer (#431), as iOS's BeanCheck: a closed file of 60 s (3000 units), the bean idle
    //

    @Test fun hotspotFrames() {
        assertEquals("08ee0000001a052700" + "0b" + Bean.hex("LR-1a2b3c4d".toByteArray()) + "10" + Bean.hex("0123456789abcdef".toByteArray()) + "d8",
            Bean.hex(Bean.wifiOn("LR-1a2b3c4d", "0123456789abcdef")))
        assertEquals("08ee0000001a020a001c", Bean.hex(Bean.wifiOff()))
        // Eliqi797's request, its last byte 0x1B as the vendor SDK and ws/soundcore send it, not the sum (cb)
        assertEquals("08ee0000001a07120000000000" + "1434f06a" + "1b", Bean.hex(Bean.wifiTransfer(1_794_126_868, 0)))
        assertEquals("08ee0000001a0a0b0001" + "26", Bean.hex(Bean.wifiDone()))  // a file's 1A/0A answered (the vendor SDK)
        // over Wi-Fi only (the hotspot's WebSocket): the request ending 0x1B and the 1A/0A answer; never over BLE
        for (f in listOf(Bean.wifiTransfer(1, 166), Bean.wifiDone())) {
            assertFalse(Bean.allowed(f)); assertFalse(Bean.allowed(f, hotspot = true)); assertTrue(Bean.allowed(f, wifi = true))
        }
        val sumTail = Bean.wifiTransfer(1, 166).also { it[17] = it.copyOf(17).sum().toByte() }
        assertTrue("the request with its sum still one of the five", Bean.allowed(sumTail) && Bean.allowed(sumTail, wifi = true))
        val bleTail = Bean.transfer(1, 0, false).also { it[18] = 0x1B }
        assertFalse("0x1B in place of the sum: the Wi-Fi request's 18 bytes only", Bean.allowed(bleTail, wifi = true))
        fun made(type: Int, id: Int, vararg p: Byte) = byteArrayOf(0x08, 0xEE.toByte(), 0, 0, 0, type.toByte(), id.toByte(), (10 + p.size).toByte(), 0)
            .plus(p).let { it + it.sum().toByte() }
        for (p in listOf(byteArrayOf(0), byteArrayOf(2), byteArrayOf(1, 0), byteArrayOf()))
            assertFalse("1A/0A: its 01 alone", Bean.allowed(made(0x1A, 0x0A, *p), wifi = true))
        assertFalse("1A/0A's sum still checked", Bean.allowed(Bean.wifiDone().also { it[10] = 0x1B }, wifi = true))
        for (cmd in listOf(0x0B87, 0x0B01, 0x1A10, 0x1A0F, 0xFF20, 0x1A05, 0x1A02)) assertFalse("$cmd over Wi-Fi", Bean.allowed(made(cmd shr 8, cmd and 255), wifi = true))
        for (f in listOf(Bean.wifiOn("x", "password1"), Bean.wifiOff())) {
            assertFalse("the hotspot only while the fast transfer asks for it", Bean.allowed(f))
            assertTrue(Bean.allowed(f, hotspot = true))
        }
        assertEquals("192.168.43.1:443", Bean.endpoint(byteArrayOf(1, 0x2B, 0xA8.toByte(), 0xC0.toByte(), 0xBB.toByte(), 1)))
        assertNull(Bean.endpoint(ByteArray(0)))
    }

    private val wt0 = 1_793_000_000_000L
    private fun wifiBean(): FakeBean = FakeBean(wt0).also { bean ->
        bean.listed[wt0 / 1000 - 600] = 60_000
        bean.onTransfer = { file, from, _ -> bean.header(file, 3000L * Bean.UNIT); bean.units(file, (from until 3000L).toList(), last = 2999, ms = 1); bean.complete(file) }
        repeat(40) { bean.script += {} }
    }
    private fun wifiSync(bean: FakeBean, dir: File) = BeanSync("D3200-0A0B", File(dir, "state.json"), File(dir, "chunks"), bean).also { s ->
        bean.confirmed = { s.deletable }; bean.hotspot = { s.hotspot }; bean.stopping = { s.stopping }
    }
    private fun seqs(chunks: File) = Uploader.queue(chunks).flatMap { f -> packets(f).drop(2).map { ByteBuffer.wrap(it, 1, 4).int.toLong() } }.sorted()
    private fun FakeBean.sentCmds() = sent.map { (it[5].toInt() and 255) shl 8 or (it[6].toInt() and 255) }

    /** Over BLE the hotspot of a new name (1A/05, only while BeanSync asks for it: FakeBean.send), its answer to wifiJoin;
     *  over the WebSocket the file from unit 0 (1A/07, no realtime flag) into pieces as over BLE, a tap meanwhile ignored;
     *  then back to BLE (Again), whose next session turns the hotspot off (1A/02). */
    @Test fun wifiFastTransfer() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        bean.wifiAsk = true
        val sync = wifiSync(bean, dir)
        val steps = mutableListOf<Any?>()  // the device page's steps (wifiStep), in order
        bean.onJoin = { steps += sync.wifiStep?.get("step") }
        bean.onTransfer = { file, from, _ ->
            assertTrue("the backlog over Wi-Fi only", bean.onWifi)
            steps += sync.wifiStep?.get("step")
            bean.header(file, 3000L * Bean.UNIT); bean.units(file, (from until 3000L).toList(), last = 2999, ms = 1); bean.complete(file)
            bean.wifiAsk = true  // tapped again meanwhile (11-08): not another one after it
        }
        val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(again.message, "都取到了" in again.message!!)
        steps += sync.wifiStep?.get("step")
        assertEquals(listOf("join", "transfer", "back"), steps)
        assertEquals("all", sync.wifiStep?.get("end"))
        assertEquals("the minute of audio it got", 60L, (sync.wifiStep?.get("s") as Number).toLong())
        assertEquals(1, bean.joins.size)
        val on = bean.sentOf(0x1A05); val n = on[0].toInt()
        assertEquals(String(on, 1, n), bean.joins[0].first); assertEquals(String(on, 2 + n, on.size - 2 - n), bean.joins[0].second)
        assertTrue(bean.joins[0].first.matches(Regex("LR-[0-9a-f]{8}")))
        assertArrayEquals(byteArrayOf(1, 0x2B, 0xA8.toByte(), 0xC0.toByte(), 0xBB.toByte(), 1), bean.joins[0].third)
        assertFalse("the hotspot left", bean.onWifi)
        assertFalse(sync.hotspot)
        assertNull("nothing to say of one that read", sync.wifiNote)
        assertEquals(listOf(Triple(a, 0L, false)), bean.transfers)
        assertEquals("each unit once, in order", (0L until 3000L).toList(), seqs(File(dir, "chunks")))
        assertTrue(bean.logs.any { it.first == "bean_wifi_hotspot" } && bean.logs.any { it.first == "bean_wifi_done" })
        assertFalse("off in the next session", 0x1A02 in bean.sentCmds())
        val k = bean.sent.size
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals(listOf(0x2E01, 0x0101, 0x01A6, 0x1A02), bean.sentCmds().drop(k).take(4))
        assertTrue(bean.logs.any { it.first == "bean_wifi_back" } && bean.logs.any { it.first == "bean_wifi_off" })
        assertEquals("Bluetooth back: done, how it ended kept", listOf("done", "all"), listOf(sync.wifiStep?.get("step"), sync.wifiStep?.get("end")))
        assertEquals("the tap during it dropped", 1, bean.sentCmds().count { it == 0x1A05 })
        assertTrue(bean.logs.any { it.first == "bean_wifi_ask" })
        assertEquals("all of it here: nothing more over BLE", 1, bean.transfers.size)
    }

    /** The timeline (SU-722), as on iOS: BLE connections, each hotspot's open and close (the close: the phone left it), the
     *  gap from the close before, the round before's end, the phone's heat and power saver; in /state and, as at the
     *  join, for bean_wifi_socket (Bean.Timeline.atJoin); null where not known yet. */
    @Test fun wifiTimeline() {
        val dir = tmp.newFolder()
        val bean = wifiBean()
        bean.wifiAsk = true
        val sync = wifiSync(bean, dir)
        assertEquals("nothing yet, no phone state: null", mapOf("ble_sessions" to 0, "ble_ms" to null, "hotspot_opens" to 0, "hotspot_on" to false,
            "hotspot_opened_at" to null, "hotspot_closed_at" to null, "hotspot_gap_ms" to null, "hotspot_unclosed" to false, "last_read" to null,
            "last_read_why" to null, "thermal" to null, "low_power" to null), sync.timeline.fields(bean.now, emptyMap()))
        val hot = sync.timeline.fields(bean.now, mapOf("thermal" to "severe", "low_power" to true, "call" to false))
        assertEquals("the phone's heat and power saver, as heat() says", listOf("severe", true, false), listOf(hot["thermal"], hot["low_power"], "call" in hot))
        // opened again with no close seen (1A/02 never answered): no gap, unclosed; closed, opened: a gap again
        val tl = Bean.Timeline()
        tl.opened(1000, 1000); tl.closed(2000, 2000); tl.opened(5000, 5000)
        assertEquals("closed, opened: the gap", 3000L, tl.gapMs); assertFalse(tl.unclosed)
        tl.opened(9000, 9000)
        assertEquals("opened again with no close seen: no gap, unclosed", listOf(null, true, true, null),
            listOf(tl.gapMs, tl.unclosed, tl.fields(9000, emptyMap())["hotspot_unclosed"], tl.fields(9000, emptyMap())["hotspot_gap_ms"]))
        assertEquals(3, tl.opens)
        tl.closed(10_000, 10_000); tl.opened(12_000, 12_000)
        assertEquals("closed again: a gap", 2000L, tl.gapMs); assertFalse(tl.unclosed)
        bean.heatNow = mapOf("thermal" to "light", "low_power" to false)
        val atJoin = mutableListOf<Map<String, Any?>>()
        bean.onJoin = { atJoin += Bean.Timeline.atJoin }
        val s0 = bean.now
        assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals(1, atJoin.size)
        assertEquals(listOf(1, 1, true, null, null, null), listOf(atJoin[0]["ble_sessions"], atJoin[0]["hotspot_opens"], atJoin[0]["hotspot_on"],
            atJoin[0]["hotspot_gap_ms"], atJoin[0]["last_read"], atJoin[0]["hotspot_closed_at"]))
        val opened1 = atJoin[0]["hotspot_opened_at"] as Long
        assertTrue(opened1 >= s0)
        assertEquals("BLE's session to the open", opened1 - s0, atJoin[0]["ble_ms"])
        assertEquals("heat()'s", listOf("light", false), listOf(atJoin[0]["thermal"], atJoin[0]["low_power"]))
        val hotspotLog = bean.logFields[bean.logs.indexOfLast { it.first == "bean_wifi_hotspot" }]
        assertEquals("bean_wifi_hotspot: the open's, as at the join", atJoin[0], hotspotLog.filterKeys { it in atJoin[0] })
        assertNull("the debug server off: no 01/01 kept", sync.timeline.infoRaw)
        var f = sync.timeline.fields(bean.now, emptyMap())
        assertEquals("left: closed; the round's end", listOf(false, "all", "都取到了"), listOf(f["hotspot_on"], f["last_read"], f["last_read_why"]))
        val closed1 = f["hotspot_closed_at"] as Long
        assertTrue(closed1 >= opened1)
        // BLE back 5 s on (1A/02 answered: closed already, kept), two minutes, then another tap whose join fails
        bean.now += 5_000
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals(2, sync.timeline.fields(bean.now, emptyMap())["ble_sessions"])
        assertEquals("closed already: kept", closed1, sync.timeline.fields(bean.now, emptyMap())["hotspot_closed_at"])
        bean.now += 120_000
        bean.listed[bean.now / 1000 - 300] = 60_000; bean.wifiAsk = true
        bean.joinFails = IOException("join: not on the hotspot")
        repeat(40) { bean.script += {} }
        BeanDebug.on = true
        try {
            val s2 = bean.now
            assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertEquals(2, atJoin.size)
            val gap = atJoin[1]["hotspot_gap_ms"] as Long; val opened2 = atJoin[1]["hotspot_opened_at"] as Long
            assertEquals("this open after the close before", opened2 - closed1, gap)
            assertTrue(gap >= 120_000 && opened2 >= s2)
            assertEquals(listOf(3, 2), listOf(atJoin[1]["ble_sessions"], atJoin[1]["hotspot_opens"]))
            assertEquals("at the join: the round before's", "all", atJoin[1]["last_read"])
            assertEquals(closed1, atJoin[1]["hotspot_closed_at"])
            assertEquals("closed before; the 01/01 raw in no log", listOf(false, false), listOf(atJoin[1]["hotspot_unclosed"], "info_raw" in atJoin[1]))
            assertEquals("the debug server on: the latest 01/01, raw", Bean.hex(bean.info()), sync.timeline.infoRaw)
            assertTrue(sync.timeline.infoAt!! >= s2)
            f = sync.timeline.fields(bean.now, emptyMap())
            assertEquals("the failed join: fail, left", listOf("fail", false), listOf(f["last_read"], f["hotspot_on"]))
            val shown = BeanDebug.snapshot["timeline"] as Map<*, *>
            assertEquals("in /state (as at its last second)", f.keys + setOf("info_raw", "info_raw_ms"), shown.keys)
            assertEquals(Bean.hex(bean.info()), shown["info_raw"])
        } finally { BeanDebug.on = false; BeanDebug.reset(); bean.joinFails = null }
        // a tap whose BLE goes before 1A/05's answer: an open, a round with no join (fail); BLE back 5 s on, 1A/02
        // answered with the phone never on it: that is the close
        val closed2 = f["hotspot_closed_at"] as Long
        bean.now += 60_000
        bean.listed[bean.now / 1000 - 300] = 60_000; bean.wifiAsk = true; bean.dropOnWifi = true
        repeat(40) { bean.script += {} }
        assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        bean.dropOnWifi = false
        f = sync.timeline.fields(bean.now, emptyMap())
        assertEquals("BLE gone at 1A/05: an open", listOf(3, 4, true, false),
            listOf(f["hotspot_opens"], f["ble_sessions"], f["hotspot_on"], f["hotspot_unclosed"]))
        assertEquals("after the failed join's close", f["hotspot_opened_at"] as Long - closed2, f["hotspot_gap_ms"])
        assertEquals("a round with no join: fail", listOf("fail", "问热点时蓝牙先断了"), listOf(f["last_read"], f["last_read_why"]))
        assertEquals(2, atJoin.size)
        bean.now += 5_000
        val back = bean.now
        bean.script.clear(); repeat(5) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        f = sync.timeline.fields(bean.now, emptyMap())
        assertEquals("1A/02 answered, the phone never on it: closed", false, f["hotspot_on"])
        assertTrue(f["hotspot_closed_at"] as Long >= back)
    }

    /** The debug interface's reads (SU-710), as on iOS: over Wi-Fi from a unit the phone has, to a unit, nothing uploaded,
     *  though nothing of it lacks; over BLE from a unit to a unit, what the phone lacked of it uploaded; neither a try. */
    @Test fun debugReads() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        File(dir, "state.json").writeText("{\"$a\":{\"a\":${a * 1000},\"t\":3000,\"h\":[[0,2000]],\"p\":[]}}")
        val sync = wifiSync(bean, dir)
        BeanDebug.on = true  // the interface open (MainActivity's debug("on"))
        try {
            BeanDebug.ask(mapOf("do" to "read", "file" to a, "from" to 1000, "to" to 1999, "via" to "wifi", "upload" to false))
            var again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertTrue(again.message, "调试读到了单元 1999" in again.message!!)
            assertEquals("from the unit asked for, not the phone's first lack (2000)", listOf(Triple(a, 1000L, false)), bean.transfers)
            assertEquals(1, bean.joins.size)
            assertEquals("upload false: nothing written", emptyList<Long>(), seqs(File(dir, "chunks")))
            assertEquals(listOf(listOf(0L, 2000L)), sync.files[a]!!.have.map { it.toList() })
            assertEquals("not all: nothing starts the bean after it", "part", sync.wifiStep?.get("end"))
            assertTrue(bean.logs.any { it.first == "bean_debug" && "Wi-Fi 读文件 $a 单元 1000 起到 1999，不上传" in it.second })
            assertEquals(0, BeanDebug.queued())

            BeanDebug.ask(mapOf("do" to "read", "file" to a, "from" to 1500, "to" to 2499, "via" to "ble"))
            repeat(40) { bean.script += {} }
            again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertTrue(again.message, "the rest is here already" in again.message!!)
            assertEquals("over BLE from the unit asked for, before the backlog's own", Triple(a, 1500L, false), bean.transfers.last())
            assertEquals("what the phone lacked of it, once", (2000L until 2500L).toList(), seqs(File(dir, "chunks")))
            assertEquals("no try", 0, sync.files[a]!!.tries)
            assertFalse(bean.logs.any { "仍不全" in it.second })
        } finally { BeanDebug.on = false; BeanDebug.reset() }
    }

    /** The knobs (SU-710): a stall after 2 s over Wi-Fi, no new hotspot after it whatever `reopens` says. */
    @Test fun debugStallNoReopen() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        val sync = wifiSync(bean, dir)
        BeanDebug.on = true  // the interface open (MainActivity's debug("on"))
        try {
            assertEquals(2L, BeanDebug.set(mapOf("stall_s" to 2, "reopens" to 3, "keepalive" to false))["stall_s"])
            assertFalse(BeanDebug.keepalive)
            bean.onTransfer = { file, from, _ -> bean.header(file, 3000L * Bean.UNIT); bean.units(file, (from until 1200L).toList(), ms = 1) }
            BeanDebug.ask(mapOf("do" to "read", "file" to a, "from" to 100, "via" to "wifi"))
            val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertTrue(again.message, "2 s 没收到单元" in again.message!!)
            assertTrue("no new hotspot for a debug read", bean.logs.any { it.first == "bean_wifi_stall" && "结束快传" in it.second })
            assertEquals("back", sync.wifiStep?.get("step"))
        } finally { BeanDebug.on = false; BeanDebug.reset() }
        assertEquals(10L, BeanDebug.flags()["stall_s"]); assertTrue(BeanDebug.keepalive)
    }

    /** What a Wi-Fi read says it got (SU-722, 12-13 N5 on iOS: one frame ~1750 times, logged as 0 again, 0 lacking), as
     *  in BeanCheck: a frame sent again and again, whole frames skipped, a stop mid-way; kept (upload) or not, the same
     *  counts, what is written as ever; the units the phone had already counted though not kept; a hole skipped then
     *  sent late (filled, not again). */
    @Test fun wifiReadCounts() {
        val repeat = (0L until 300L).toList() + List(50) { listOf(297L, 298L, 299L) }.flatten()
        val skip = (0L until 300L).toList() + (600L until 3000L).toList()
        val stop = (0L until 1200L).toList()
        val fill = (0L until 300L).toList() + (600L until 1000L).toList() + (300L until 600L).toList()
        for ((name, seqs, last, upload) in listOf(
            listOf("again", repeat, -1L, true), listOf("again", repeat, -1L, false),
            listOf("skip", skip, 2999L, true), listOf("skip", skip, 2999L, false),
            listOf("stop", stop, -1L, true), listOf("stop", stop, -1L, false), listOf("had", stop, -1L, true), listOf("had", stop, -1L, false),
            listOf("fill", fill, -1L, true), listOf("fill", fill, -1L, false))) {
            name as String; seqs as List<*>; last as Long; upload as Boolean
            val dir = tmp.newFolder()
            val bean = wifiBean(); val a = wt0 / 1000 - 600
            if (name == "had") File(dir, "state.json").writeText("{\"$a\":{\"a\":${a * 1000},\"t\":3000,\"h\":[[0,600]],\"p\":[]}}")
            val sync = wifiSync(bean, dir)
            BeanDebug.on = true
            try {
                BeanDebug.set(mapOf("stall_s" to 2))
                bean.onTransfer = { file, _, _ ->
                    bean.header(file, 3000L * Bean.UNIT); bean.units(file, seqs.map { it as Long }, last = last, ms = 1)
                    if (last >= 0) bean.complete(file)
                }
                BeanDebug.ask(mapOf("do" to "read", "file" to a, "from" to 0, "via" to "wifi", "upload" to upload))
                assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
                val want = mapOf(
                    "again" to mapOf("again" to 150L, "lost" to 0L, "short" to 2700L, "new" to 300L, "dupes" to if (upload) 150L else 0L, "units" to 450L),
                    "skip" to mapOf("again" to 0L, "lost" to 300L, "short" to 0L, "new" to 2700L, "dupes" to 0L, "units" to 2700L),
                    "stop" to mapOf("again" to 0L, "lost" to 0L, "short" to 1800L, "new" to 1200L, "dupes" to 0L, "units" to 1200L),
                    "had" to mapOf("again" to 0L, "lost" to 0L, "short" to 1800L, "new" to 600L, "dupes" to 600L, "units" to 1200L),
                    "fill" to mapOf("again" to 0L, "lost" to 0L, "short" to 2000L, "new" to 1000L, "dupes" to 0L, "units" to 1000L, "filled" to 300L))[name]!!
                val xf = bean.logFields[bean.logs.indexOfLast { it.first == "bean_xfer" }]
                for (k in listOf("again", "lost", "short", "dupes", "units")) assertEquals("$name upload $upload: bean_xfer $k", want[k], (xf[k] as Number).toLong())
                assertEquals("$name upload $upload: bean_xfer filled", want["filled"] ?: 0L, (xf["filled"] as Number).toLong())
                val done = bean.logFields[bean.logs.indexOfLast { it.first == "bean_wifi_done" }]
                for (k in listOf("again", "lost", "short", "new", "dupes", "units")) assertEquals("$name upload $upload: bean_wifi_done $k", want[k], (done[k] as Number).toLong())
                assertEquals("$name: new to the phone, not all that came", want["new"]!! * Bean.FRAME_MS / 1000, (done["new_s"] as Number).toLong())
                val said = bean.logs.last { it.first == "bean_xfer" }.second
                assertTrue("$name: said $said", "豆子重发 ${want["again"]}，缺 ${want["lost"]}" in said && "，没来 ${want["short"]}" in said)
                assertEquals(name == "fill", "跳过后补回 300" in said)
                val lacked = seqs.map { it as Long }.distinct().sorted().filter { name != "had" || it >= 600 }  // what the phone lacked of it
                assertEquals("$name upload $upload: each unit it lacked written once, as before", if (upload) lacked else emptyList(), seqs(File(dir, "chunks")))
                assertEquals("in /state", setOf("units", "dupes", "again", "new", "lost", "short"), (BeanDebug.snapshot["wifi_read"] as Map<*, *>).keys)
            } finally { BeanDebug.on = false; BeanDebug.reset() }
        }
    }

    /** The pace and the asks again (SU-722): max_kbps holds the next socket read by what came beyond its pace; a debug
     *  read stalled over Wi-Fi asked again on the same socket from the unit after the last, `reasks` times, then it ends. */
    @Test fun debugPaceAndReask() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        val sync = wifiSync(bean, dir)
        BeanDebug.on = true
        try {
            assertEquals("no pace by default", 0L, BeanDebug.hold(1_000_000, 0))
            assertEquals(300, BeanDebug.set(mapOf("max_kbps" to 300, "stall_s" to 2, "reasks" to 2))["max_kbps"])
            assertEquals("a 300 KB message 0.4 s after the read before it, at 300 KB/s: 0.6 s more", 600L, BeanDebug.hold(307_200, 400))
            assertEquals("set mid-way, 50 MB in already: a message waits its own pace only, not minutes", 13L, BeanDebug.hold(4096, 0))
            assertEquals("after a pause: that message at once", 0L, BeanDebug.hold(4096, 60_000))
            assertEquals("and the next as paced: no rush to catch up", 13L, BeanDebug.hold(4096, 0))
            BeanDebug.set(mapOf("max_kbps" to 0))
            assertEquals("the knob off: no more wait, asked a piece (HOLD_PIECE) at a time", 0L, BeanDebug.hold(307_200, 0))
            assertEquals(200L, BeanDebug.HOLD_PIECE)
            BeanDebug.set(mapOf("read_gap_ms" to 50))
            assertEquals("read_gap_ms: from the read before", listOf(50L, 30L, 0L), listOf(BeanDebug.hold(4096, 0), BeanDebug.hold(4096, 20), BeanDebug.hold(4096, 80)))
            BeanDebug.set(mapOf("max_kbps" to 300))
            assertEquals("with max_kbps: the longer of the two", listOf(1000L, 50L), listOf(BeanDebug.hold(307_200, 0), BeanDebug.hold(1024, 0)))
            BeanDebug.set(mapOf("read_gap_ms" to 0))
            bean.onTransfer = { file, from, _ -> bean.header(file, 3000L * Bean.UNIT); bean.units(file, (from until from + 200).toList(), ms = 1) }
            BeanDebug.ask(mapOf("do" to "read", "file" to a, "from" to 100, "via" to "wifi", "upload" to false))
            val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertTrue(again.message, "2 s 没收到单元" in again.message!!)
            assertEquals("from the unit after each stop, twice", listOf(Triple(a, 100L, false), Triple(a, 300L, false), Triple(a, 500L, false)), bean.transfers)
            assertEquals(2, bean.logs.count { it.first == "bean_debug" && "在同一个 WebSocket 上从单元" in it.second })
            val stall = bean.logs.indexOfLast { it.first == "bean_wifi_stall" }.let { bean.logFields[it] }
            assertEquals("each answer's units taken", listOf("699", "600"), listOf(stall["seq"], stall["units"]).map { "$it" })
        } finally { BeanDebug.on = false; BeanDebug.reset() }
        assertEquals(listOf(0, 0), listOf(BeanDebug.flags()["max_kbps"], BeanDebug.flags()["reasks"]))
    }

    /** The frame log (SU-722): nothing while off; on, each message's bean frames (the first's command, the first and
     *  last units of those with audio, a request's hex too), the oldest gone once there are FRAME_CAP; none after reset. */
    /** The wire log (SU-722): fixtures/wire-log.json's calls give its events, as on iOS; nothing while off, the oldest
     *  gone once there are WIRE_CAP, nothing after the reset. */
    @Test fun debugWireLog() {
        val w = JSONObject(javaClass.getResource("/wire-log.json")!!.readText())
        fun canon(o: Any?): String = when (o) {
            null, JSONObject.NULL -> "null"
            is Map<*, *> -> o.keys.map { "$it" }.sorted().joinToString(",", "{", "}") { "\"$it\":" + canon(o[it]) }
            is JSONObject -> canon(o.keys().asSequence().associateWith { o.get(it) })
            is List<*> -> o.joinToString(",", "[", "]") { canon(it) }
            is org.json.JSONArray -> canon(List(o.length()) { o.get(it) })
            is Number -> if (o.toDouble() % 1.0 == 0.0) "${o.toLong()}" else "${o.toDouble()}"
            is String -> "\"$o\""
            else -> "$o"
        }
        fun map(o: JSONObject) = o.keys().asSequence().associateWith { k -> o.get(k).let { v -> if (v is org.json.JSONArray) List(v.length()) { v.get(it) } else v } }
        fun play() {
            val calls = w.getJSONArray("calls")
            for (n in 0 until calls.length()) {
                val c = calls.getJSONObject(n); val ms = c.getLong("ms")
                when (c.getString("t")) {
                    "frame" -> BeanDebug.wireFrame(ms, c.getString("dir"), c.getString("op"), if (c.isNull("fin")) null else c.getBoolean("fin"),
                        if (c.isNull("masked")) null else c.getBoolean("masked"), if (c.isNull("data")) null else hex(c.getString("data")))
                    "tls" -> BeanDebug.wireTls(ms, map(c.getJSONObject("got")))
                    else -> BeanDebug.wireTcp(ms, map(c.getJSONObject("got")))
                }
            }
        }
        @Suppress("UNCHECKED_CAST") fun events() = BeanDebug.wireKept()["events"] as List<Map<String, Any?>>
        try {
            BeanDebug.reset()
            play()
            assertEquals("off: nothing kept", 0, events().size)
            BeanDebug.set(mapOf("wire_log" to true))
            play()
            assertEquals("the same events as iOS's", canon(w.getJSONArray("events")), canon(events()))
            assertEquals("android", BeanDebug.wireKept()["platform"])
            repeat(BeanDebug.WIRE_CAP) { BeanDebug.wireTcp(1000L + it, emptyMap()) }
            assertEquals("full: the oldest WIRE_DROP gone at once", listOf(BeanDebug.WIRE_CAP - BeanDebug.WIRE_DROP + 5, BeanDebug.WIRE_DROP),
                listOf(events().size, BeanDebug.wireKept()["dropped"]))
            assertEquals(1000L + BeanDebug.WIRE_DROP - 5, events().first()["ms"])
            BeanDebug.set(mapOf("wire_log" to true))
            assertTrue("on already: kept", events().isNotEmpty())
            BeanDebug.set(mapOf("wire_log" to false)); BeanDebug.set(mapOf("wire_log" to true))
            assertEquals("turned on: emptied, as frame_log", listOf(0, 0), listOf(events().size, BeanDebug.wireKept()["dropped"]))
            play()
            BeanDebug.clearWire()
            assertEquals(listOf(0, 0), listOf(events().size, BeanDebug.wireKept()["dropped"]))
            play()
            assertEquals(mapOf("keepalive" to true, "read_gap_ms" to 0, "max_kbps" to 0, "frame_log" to false, "wire_log" to true), BeanDebug.socketFlags())
        } finally { BeanDebug.reset() }
        assertEquals(listOf(0, false, 0), listOf(events().size, BeanDebug.wireLog, BeanDebug.readGapMs))
    }

    @Test fun debugFrameLog() {
        fun beanFrame(type: Int, id: Int, p: ByteArray): ByteArray {
            val n = p.size + 10
            val b = byteArrayOf(0x09, 0xFF.toByte(), 0, 0, 1, type.toByte(), id.toByte(), n.toByte(), (n shr 8).toByte()) + p
            return b + byteArrayOf(b.fold(0) { a, x -> a + x }.toByte())
        }
        fun units(vararg seqs: Int) = seqs.fold(ByteArray(0)) { a, q -> a + byteArrayOf(q.toByte(), 0, 0, 0) + ByteArray(Bean.UNIT - 4) }
        @Suppress("UNCHECKED_CAST") fun kept() = BeanDebug.framesKept()["frames"] as List<Map<String, Any?>>
        try {
            BeanDebug.frame(1, "in", "binary", beanFrame(0x1A, 0x08, units(7)))
            assertEquals("off: nothing kept", 0, kept().size)
            BeanDebug.set(mapOf("frame_log" to true))
            BeanDebug.frame(2, "in", "binary", beanFrame(0x1A, 0x08, units(7, 8)) + beanFrame(0x1A, 0x08, units(9)))
            BeanDebug.frame(3, "out", "text", Bean.hex(Bean.wifiTransfer(5, 0)).toByteArray())
            BeanDebug.frame(4, "in", "ping", ByteArray(0))
            val f = kept()
            assertEquals(listOf("1A08", "1A07", null), f.map { it["cmd"] })
            assertEquals(listOf(7L, 9L, 3 * Bean.UNIT + 20), listOf(f[0]["first"], f[0]["last"], f[0]["len"]))
            assertEquals("no audio: null", listOf(null, null), listOf(f[1]["first"], f[2]["first"]))
            assertEquals(listOf("2 in binary", "3 out text", "4 in ping"), f.map { "${it["ms"]} ${it["dir"]} ${it["op"]}" })
            repeat(BeanDebug.FRAME_CAP) { BeanDebug.frame(10L + it, "in", "pong", ByteArray(0)) }
            assertEquals(BeanDebug.FRAME_CAP, kept().size)
            assertEquals("the three oldest gone", 3, BeanDebug.framesKept()["dropped"])
            assertEquals(10L, kept().first()["ms"])
            BeanDebug.set(mapOf("frame_log" to true))
            assertEquals("on already: kept", BeanDebug.FRAME_CAP, kept().size)
            BeanDebug.set(mapOf("frame_log" to false)); BeanDebug.set(mapOf("frame_log" to true))
            assertEquals("turned on: emptied", listOf(0, 0), listOf(kept().size, BeanDebug.framesKept()["dropped"]))
            repeat(BeanDebug.FRAME_CAP + 2) { BeanDebug.frame(it.toLong(), "in", "pong", ByteArray(0)) }
        } finally { BeanDebug.reset() }
        assertEquals(listOf(0, 0), listOf(kept().size, BeanDebug.framesKept()["dropped"]))
        assertFalse(BeanDebug.frameLog)
    }

    /** The new sockets (SU-722): units stopped reconnect_s: a new socket on the same hotspot from the next unit, its header
     *  taken again, up to `reconnects` times; then reasks; then the stall ends it. reconnect_s at or above stall_s: never.
     *  A new socket that does not come up: the stall at once. */
    @Test fun debugReconnect() {
        fun run(flags: Map<String, Any>, fails: Boolean = false, answer: ((FakeBean, Long, Long) -> Unit)? = null): Pair<FakeBean, Long> {
            val dir = tmp.newFolder()
            val bean = wifiBean(); val a = wt0 / 1000 - 600
            bean.reconnectFails = fails
            repeat(80) { bean.script += {} }
            val sync = wifiSync(bean, dir)
            BeanDebug.reset(); BeanDebug.on = true
            BeanDebug.set(flags)
            repeat(BeanDebug.FRAME_CAP + 2) { BeanDebug.frame(it.toLong(), "in", "pong", ByteArray(0)) }  // a read before (frame_log on)
            BeanDebug.wireTcp(1, emptyMap())  // a read before this one's (wire_log on)
            bean.onTransfer = { file, from, _ ->
                if (answer != null) answer(bean, file, from) else {
                    bean.header(file, 3000L * Bean.UNIT); bean.units(file, (from until from + 200).toList(), ms = 1)
                    // the old socket stopped mid-frame: not read on into the new one
                    if (from == 100L) bean.raw(byteArrayOf(0x09, 0xFF.toByte(), 0, 0, 1, 0x1A, 0x08, 0xFF.toByte(), 0xFF.toByte()))
                }
            }
            BeanDebug.ask(mapOf("do" to "read", "file" to a, "from" to 100, "via" to "wifi", "upload" to false))
            assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            return bean to a
        }
        try {
            var (bean, a) = run(mapOf("stall_s" to 10, "reconnect_s" to 2, "reconnects" to 2, "reasks" to 1))
            assertEquals("two new sockets, then the ask again", listOf(100L, 300L, 500L, 700L).map { Triple(a, it, false) }, bean.transfers)
            assertEquals("the same hotspot", listOf(2, 1), listOf(bean.reconnected, bean.joins.size))
            assertEquals(listOf(true, true), bean.logs.filter { it.first == "bean_wifi_reconnect" }.mapIndexed { i, l -> "从单元 ${300 + 200 * i} 再要" in l.second })
            assertEquals(1, bean.logs.count { it.first == "bean_debug" && "在同一个 WebSocket 上从单元 700" in it.second })
            val stall = bean.logFields[bean.logs.indexOfLast { it.first == "bean_wifi_stall" }]
            assertEquals("each answer's units taken", 899L, stall["seq"])

            run(mapOf("stall_s" to 5, "reconnect_s" to 5)).let { (b, _) -> bean = b }
            assertEquals("reconnect_s at stall_s: the stall first", listOf(0, 1), listOf(bean.reconnected, bean.transfers.size))

            run(mapOf("stall_s" to 10, "reconnect_s" to 2, "reasks" to 1), fails = true).let { (b, _) -> bean = b }
            assertEquals("one try, no ask after it, reasks or not", listOf(1, 1), listOf(bean.reconnected, bean.transfers.size))
            assertTrue("as long as it waited (over 2 s), not stall_s", bean.logs.any { it.first == "bean_wifi_stall" && "后 3 s 没收到单元" in it.second })
            assertTrue(bean.logs.any { it.first == "bean_wifi_reconnect" && "没成" in it.second })
            assertTrue("the stall at once, as ever", bean.logs.any { it.first == "bean_wifi_stall" })

            // reasks with no unit come yet: asked again from where it was asked, not unit 0
            run(mapOf("reasks" to 1)) { b, file, _ -> b.header(file, 3000L * Bean.UNIT) }.let { (b, a2) ->
                // by default (SU-758) three new sockets first, none having come yet: each from 100 too
                assertEquals("from 100 again, not 0", List(5) { Triple(a2, 100L, false) }, b.transfers)
                assertEquals(3, b.reconnected)
            }
            // asked again and the bean says busy (code 4): said so, not as a read that got through. The frames and the wire
            // log of a read before it (frame_log, wire_log on) gone once this one begins: the fake bean has no socket to log any
            run(mapOf("stall_s" to 2, "reasks" to 1, "frame_log" to true, "wire_log" to true)) { b, file, from ->
                if (from == 100L) { b.header(file, 3000L * Bean.UNIT); b.units(file, (100L until 300L).toList(), ms = 1) } else b.header(file, 0, code = 4)
            }.let { (b, _) ->
                assertEquals(listOf(100L, 300L), b.transfers.map { it.second })
                assertTrue("${b.logs}", b.logs.any { it.first == "bean_wifi_reask" && "读到单元 299 为止，不是读完" in it.second })
                assertEquals("a debug read begun: the frames before it gone", listOf(0, 0),
                    listOf((BeanDebug.framesKept()["frames"] as List<*>).size, BeanDebug.framesKept()["dropped"]))
                assertEquals("a debug read begun: the wire log emptied", 0, (BeanDebug.wireKept()["events"] as List<*>).size)
            }
        } finally { BeanDebug.on = false; BeanDebug.reset() }
    }

    /** The asks that change the bean (SU-710): no start of its own; the delete of a file the server
     *  has not confirmed, the start and the stop, each as asked, and nothing put back after. */
    @Test fun debugRecordAndDelete() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        bean.startable = true
        val sync = wifiSync(bean, dir)
        fun made(type: Int, id: Int, vararg p: Byte) = byteArrayOf(0x08, 0xEE.toByte(), 0, 0, 0, type.toByte(), id.toByte(), (10 + p.size).toByte(), 0)
            .plus(p).let { it + it.sum().toByte() }
        assertFalse(Bean.allowed(Bean.stop())); assertTrue(Bean.allowed(Bean.stop(), stop = true))
        assertFalse("never a pause", Bean.allowed(made(0x18, 0x82, 2), stop = true))
        BeanDebug.on = true  // the interface open (MainActivity's debug("on"))
        try {
            assertFalse("auto_start" in BeanDebug.flags())
            BeanDebug.ask(mapOf("do" to "delete", "file" to a))
            BeanDebug.ask(mapOf("do" to "record", "on" to true))
            BeanDebug.ask(mapOf("do" to "record", "on" to false))
            val stop = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertEquals("the live read the start began goes first", "debug record: the transfer of file ${bean.open} stops", stop.message)
            assertTrue(bean.recording)
            bean.script.clear(); repeat(10) { bean.script += {} }
            assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertEquals(listOf(a), bean.deleted)
            assertEquals("the start asked for, then its stop (the same command); none of the session's own", 2, bean.starts)
            assertArrayEquals(Bean.stop(), bean.sent.last { it[5] == 0x18.toByte() })
            assertFalse("stopped, and not started again", bean.recording)
            assertEquals(3, bean.logs.count { it.first == "bean_debug" })
            assertNull("deleted: out of what the phone keeps", sync.files[a])
            assertEquals("noted as gone, as prune() does: listed again later, it is no backlog", "[[$a,60000]]", File(dir, "state.gone.json").readText())
        } finally { BeanDebug.on = false; BeanDebug.reset() }
    }

    /** The interface closed mid Wi-Fi read (SU-717 review): the read ends there. */
    @Test fun debugReadClosedMidway() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        val sync = wifiSync(bean, dir)
        BeanDebug.on = true
        bean.onTransfer = { file, from, _ -> BeanDebug.on = false; bean.header(file, 3000L * Bean.UNIT); bean.units(file, (from until 1200L).toList(), ms = 1) }
        BeanDebug.ask(mapOf("do" to "read", "file" to a, "from" to 100, "via" to "wifi"))
        try {
            val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertTrue(again.message, "调试接口关了" in again.message!!)
            assertEquals(1, bean.joins.size)
        } finally { BeanDebug.on = false; BeanDebug.reset() }
    }

    /** The fast transfer stopped only while one is under way (POST /bean/wifi {on: false}). */
    @Test fun debugHalt() {
        try {
            assertEquals(listOf(false, false, false, false), listOf(null, "done", "back").map { BeanDebug.halt(it) } + BeanDebug.stopWifi)
            for (step in listOf("hotspot", "join", "socket", "transfer")) {
                BeanDebug.reset()
                assertEquals(step, listOf(true, true), listOf(BeanDebug.halt(step), BeanDebug.stopWifi))
            }
        } finally { BeanDebug.reset() }
    }

    /** A Wi-Fi read the session took as the interface closed (SU-710 review): not done after it. */
    @Test fun debugReadAfterClose() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        val sync = wifiSync(bean, dir)
        BeanDebug.ask(mapOf("do" to "read", "file" to a, "from" to 100, "via" to "wifi"))
        try { sync.session(wt0 - 3_600_000, "") } catch (_: Exception) {} finally { BeanDebug.reset() }
        assertEquals("no hotspot", 0, bean.joins.size)
        assertTrue(bean.logs.any { it.first == "bean_debug" && "调试接口关了" in it.second })
    }

    /** A relaunch closes a leftover hotspot. Neither that connection nor later ones start recording. */
    @Test fun wifiKilledMidTransferRelaunch() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val since = wt0 - 3_600_000
        bean.wifiAsk = true
        val sync = wifiSync(bean, dir)
        var killed: Pair<Boolean, Long>? = null
        bean.onJoin = { killed = bean.kept }  // the app killed here, joining the hotspot
        assertThrows(BeanSync.Again::class.java) { sync.session(since, "") }
        val k = killed!!
        assertTrue("the hotspot asked for: kept", k.first)
        assertTrue("the fast transfer under way: kept with when it began", k.second in wt0..wt0 + 10_000)
        assertThrows(IOException::class.java) { sync.session(since, "") }  // Bluetooth back: 1A/02, done
        assertEquals("done: nothing kept", false to 0L, bean.kept)

        fun relaunch(k: Pair<Boolean, Long>): BeanSync {
            bean.kept = k; bean.sent.clear(); bean.starts = 0; bean.startable = true; bean.recording = false; bean.open = 0
            bean.script.clear(); bean.script += {}
            return wifiSync(bean, dir)
        }
        var again = relaunch(k)
        bean.script += { throw BeanSync.Again("a stalled read") }  // the app's own reconnect
        assertThrows(BeanSync.Again::class.java) { again.session(since, "") }
        assertEquals("the hotspot off first", listOf(0x2E01, 0x0101, 0x01A6, 0x1A02), bean.sentCmds().take(4))
        assertEquals("killed in a fast transfer: no start on the first connection", 0, bean.starts)
        assertEquals(false to 0L, bean.kept)
        bean.script += {}
        assertThrows(IOException::class.java) { again.session(since, "") }  // a new connection, the link not lost before
        assertEquals("still idle after reconnect", 0, bean.starts)
        assertEquals(1, bean.sentCmds().count { it == 0x1A02 })

        again = relaunch(false to bean.now - 60_000)  // killed at the tap (no hotspot yet)
        assertThrows(IOException::class.java) { again.session(since, "") }
        assertEquals(0, bean.starts)
        again = relaunch(bean.kept)  // relaunched again, the prefs as left: the mark was used once
        assertThrows(IOException::class.java) { again.session(since, "") }
        assertEquals("the mark used once", 0, bean.starts)
        again = relaunch(false to bean.now - 60_000)
        bean.now += 1_800_000L  // the bean first comes 30 min after the relaunch (out of range meanwhile)
        assertThrows(IOException::class.java) { again.session(since, "") }
        assertEquals("still idle after 30 min", 0, bean.starts)

        again = relaunch(false to 0L)  // a plain relaunch, nothing kept: still idle
        assertThrows(IOException::class.java) { again.session(since, "") }
        assertEquals(0, bean.starts); assertFalse(0x1A02 in bean.sentCmds())
        again = relaunch(true to bean.now - 1_800_000L - 1)  // one begun over 30 min ago
        assertThrows(IOException::class.java) { again.session(since, "") }
        assertEquals("over 30 min: stays idle", 0, bean.starts); assertTrue("the hotspot still off first", 0x1A02 in bean.sentCmds())

        // SU-866 (12-15 17:43): the first connection after the kill, a tap while BLE reads the backlog: the read stops
        // (Again), and the reconnect it makes is the tap's, no start on it (the bean recording would skip the fast transfer)
        again = relaunch(false to bean.now - 60_000)
        val b = (bean.now - 300_000) / 1000
        bean.listed[b] = 60_000
        var tapped = false
        bean.onTransfer = { file, from, _ ->
            bean.header(file, 3000L * Bean.UNIT)
            if (!tapped) { tapped = true; bean.units(file, (from until from + 10).toList(), last = 2999, ms = 1); bean.wifiAsk = true }
            else { bean.units(file, (from until 3000L).toList(), last = 2999, ms = 1); bean.complete(file) }
        }
        repeat(40) { bean.script += {} }
        val joins = bean.joins.size
        assertThrows(BeanSync.Again::class.java) { again.session(since, "") }
        assertTrue("a BLE read under way at the tap", tapped); assertEquals(0, bean.starts)
        repeat(40) { bean.script += {} }
        assertThrows(BeanSync.Again::class.java) { again.session(since, "") }
        assertEquals("the tap's connection: no start", 0, bean.starts)
        assertEquals("the fast transfer, not skipped for a recording bean", joins + 1, bean.joins.size)
    }

    /** Over Wi-Fi the widest hole first (11-24): an older file lacking only its first 200 units, a newer one 2500 units
     *  from 500. The bean sends to the end of each, so the newer one goes first, from 500, and the older from 0 after it. */
    @Test fun wifiWidestHoleFirst() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600; val b = wt0 / 1000 - 300
        bean.listed[b] = 60_000
        File(dir, "state.json").writeText("""{"$a":{"a":${a * 1000},"t":3000,"r":0,"h":[[200,3000]]},"$b":{"a":${b * 1000},"t":3000,"r":0,"h":[[0,500]]}}""")
        bean.wifiAsk = true
        val sync = wifiSync(bean, dir)
        val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(again.message, "都取到了" in again.message!!)
        assertEquals(listOf(Triple(b, 500L, false), Triple(a, 0L, false)), bean.transfers)
        // each file read whole answered (1A/0A 01), the next asked for 600 ms after it (the vendor SDK)
        val cmd = { f: ByteArray -> (f[5].toInt() and 255) shl 8 or (f[6].toInt() and 255) }
        assertEquals(listOf(0x1A07, 0x1A0A, 0x1A07, 0x1A0A), bean.sent.map(cmd).filter { it == 0x1A07 || it == 0x1A0A })
        val ack = bean.sent.indexOfFirst { cmd(it) == 0x1A0A }; val next = bean.sent.indexOfLast { cmd(it) == 0x1A07 }
        assertArrayEquals(Bean.wifiDone(), bean.sent[ack])
        assertTrue("${bean.sentAt[next] - bean.sentAt[ack]} ms between", bean.sentAt[next] - bean.sentAt[ack] >= BeanSync.WIFI_DONE_MS)
        assertEquals(0x1B.toByte(), bean.sent[next].last())
    }

    /** A file's 1A/0A with a failure code over Wi-Fi: not answered (the vendor SDK answers only a file read whole). */
    @Test fun wifiFailedFileNotAnswered() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); bean.wifiAsk = true
        val sync = wifiSync(bean, dir)
        bean.onTransfer = { file, from, _ ->
            bean.header(file, 3000L * Bean.UNIT); bean.units(file, (from until 3000).toList(), last = 2999, ms = 1)
            bean.push(0x1A0A, byteArrayOf(2) + Bean.le32(0) + Bean.le32(file))
        }
        assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(bean.transfers.isNotEmpty())
        assertFalse("no answer to a failed file", bean.sent.any { it[5] == 0x1A.toByte() && it[6] == 0x0A.toByte() })
    }

    /** Over Wi-Fi holes wider the later in the file (#426 review): each read to its end brings the widest, none is a try,
     *  so all of them come over Wi-Fi, none left to BLE. */
    @Test fun wifiWiderHolesLaterNoTries() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        File(dir, "state.json").writeText("""{"$a":{"a":${a * 1000},"t":3000,"r":0,"h":[[100,200],[400,500],[800,900],[1300,1400]]}}""")
        bean.wifiAsk = true
        val sync = wifiSync(bean, dir)
        val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(again.message, "都取到了" in again.message!!)
        assertEquals(listOf(1400L, 900L, 500L, 200L, 0L).map { Triple(a, it, false) }, bean.transfers)
        assertFalse("no read a try", bean.logs.any { "仍不全" in it.second })
    }

    /** A file of unknown length over Wi-Fi from its widest hole, after a unit the phone has (backlog()), and nothing after
     *  it (code 3, #426 review): as long as that unit and the ones before, not one short. */
    @Test fun wifiCode3LengthAfterUnitHad() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        bean.listed[a] = 1000L * 20
        File(dir, "state.json").writeText("""{"$a":{"a":${a * 1000},"t":-1,"r":0,"h":[[0,100],[200,300]]}}""")
        bean.wifiAsk = true
        val sync = wifiSync(bean, dir)
        var total = 0L
        bean.onTransfer = { file, from, _ ->
            if (from == 299L) bean.header(file, 300L * Bean.UNIT, code = 3) else {
                total = sync.files[a]!!.total
                bean.header(file, 300L * Bean.UNIT); bean.units(file, (from until 300L).toList(), last = 299, ms = 1); bean.complete(file)
            }
        }
        val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(again.message, "都取到了" in again.message!!)
        assertEquals(listOf(Triple(a, 299L, false), Triple(a, 100L, false)), bean.transfers)
        assertEquals("its length after code 3", 300L, total)
    }

    /** BLE not back for WIFI_WAIT_MS while a fast transfer waits for it (#422 review N1): at back, reopen or asked the
     *  step ends (back: how it ended kept), the page says why, a device_log line; the next session an ordinary one, the
     *  hotspot off (1A/02) and no new one. */
    @Test fun wifiWaitEnds() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        bean.wifiAsk = true
        val sync = wifiSync(bean, dir)
        assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("back", sync.wifiStep?.get("step"))
        fun waited(ms: Long) { sync.wifiWait(); bean.now += ms; sync.wifiWait() }
        waited(BeanSync.WIFI_WAIT_MS - 1)
        assertEquals("not yet", "back", sync.wifiStep?.get("step"))
        bean.now += 1; sync.wifiWait()
        assertEquals("over, what it got kept", listOf("done", "all"), listOf(sync.wifiStep?.get("step"), sync.wifiStep?.get("end")))
        assertEquals("beanWifiNoBle", sync.wifiNote?.get("code"))
        assertEquals("bean_wifi_fail", bean.logs.last().first); assertEquals("back", bean.logFields.last()["at"])
        assertNotEquals("the page's fast transfer over", "wifi", sync.sync["phase"])
        var n = bean.sent.size
        bean.script.clear(); repeat(10) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue("back at last: the hotspot off", 0x1A02 in bean.sentCmds().drop(n))
        // reopen: a read stopped mid-file, then BLE not back for the new hotspot
        bean.listed[a + 100] = 60_000; bean.wifiAsk = true
        bean.onTransfer = { file, from, _ -> bean.header(file, 3000L * Bean.UNIT); bean.units(file, (from until from + 500).toList(), ms = 1) }
        bean.script.clear(); repeat(60) { bean.script += {} }
        assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("reopen", sync.wifiStep?.get("step"))
        waited(BeanSync.WIFI_WAIT_MS)
        // the first hotspot's 500 units and its three new sockets' (SU-758) 500 each
        assertEquals("over: what the first hotspot got (2,000 units)", listOf("done", "part", 40L),
            listOf(sync.wifiStep?.get("step"), sync.wifiStep?.get("end"), sync.wifiStep?.get("s")))
        assertEquals("beanWifiNoBle", sync.wifiNote?.get("code"))
        n = bean.sent.size
        bean.script.clear(); repeat(10) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue("the hotspot off", 0x1A02 in bean.sentCmds().drop(n))
        assertFalse("no new hotspot", 0x1A05 in bean.sentCmds().drop(n))
        // asked with the bean away: the tap dropped
        sync.wifiStep = mapOf("step" to "asked"); bean.wifiAsk = true
        waited(BeanSync.WIFI_WAIT_MS)
        assertEquals(mapOf("step" to "done", "end" to "fail"), sync.wifiStep)
        assertFalse("not asked for once it is back", bean.wifiAsk)
        // a session in between: the wait starts anew (a second reopen is not timed from the first)
        sync.wifiStep = mapOf("step" to "reopen"); sync.wifiWait(); bean.now += BeanSync.WIFI_WAIT_MS
        bean.script.clear(); repeat(10) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        sync.wifiStep = mapOf("step" to "reopen"); sync.wifiWait()
        assertEquals("reopen", sync.wifiStep?.get("step"))
        // back after a failure (#423 review L2): its note kept under the timeout's, what to do about it not lost
        bean.listed[a + 200] = 60_000; bean.wifiAsk = true; bean.joinFails = Bean.Fail("socket: no answer in 15 s", "beanWifiNoSocket")
        bean.script.clear(); repeat(40) { bean.script += {} }
        assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals(listOf("back", "fail"), listOf(sync.wifiStep?.get("step"), sync.wifiStep?.get("end")))
        waited(BeanSync.WIFI_WAIT_MS)
        assertEquals("beanWifiNoBle", sync.wifiNote?.get("code"))
        assertEquals("the failure kept", "beanWifiNoSocket", (sync.wifiNote?.get("before") as? Map<*, *>)?.get("code"))
        // asked: the note before is the last tap's, not kept
        sync.wifiStep = mapOf("step" to "asked"); waited(BeanSync.WIFI_WAIT_MS)
        assertNull("asked: nothing of the last tap's", sync.wifiNote?.get("before"))
    }

    /** No fast transfer asked for: no 1A/05 ever, whatever the backlog (the plain BLE read). */
    @Test fun noHotspotUnasked() {
        val dir = tmp.newFolder()
        val bean = wifiBean()
        val sync = wifiSync(bean, dir)
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals((0L until 3000L).toList(), seqs(File(dir, "chunks")))
        assertFalse(bean.sentCmds().any { it in Bean.HOTSPOT })
        assertTrue(bean.joins.isEmpty())
    }

    /** The join fails (the person cancels Android's dialog, or it times out): back to BLE, which reads all of the file,
     *  none of its tries used, and turns the hotspot off. */
    @Test fun wifiJoinSuccessAtAnyAgeKeepsTheFirstHotspot() {
        for (ms in listOf(20_000L, 33_642L)) {
            val dir = tmp.newFolder()
            val bean = wifiBean()
            bean.wifiAsk = true
            bean.onJoin = { bean.now += ms }
            val sync = wifiSync(bean, dir)
            assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertEquals("all", sync.wifiStep?.get("end"))
            assertEquals(listOf(120_000L), bean.joinTimeouts)
            assertEquals(0, bean.starts)
        }
    }

    @Test fun wifiLateFailureReopensWithANewNameOnlyAfterClosingTheOldOne() {
        val dir = tmp.newFolder()
        val bean = wifiBean()
        bean.wifiAsk = true
        bean.onJoin = {
            if (bean.joins.size == 1) {
                bean.now += 40_000
                throw Bean.Fail("unavailable", "beanWifiUnavailable")
            }
        }
        val sync = wifiSync(bean, dir)
        assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("reopen", sync.wifiStep?.get("step"))
        assertNull("no final failure during retry", sync.wifiNote)
        assertTrue(bean.transfers.isEmpty())
        assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals(listOf(0x1A05, 0x1A02, 0x1A05), bean.sentCmds().filter { it == 0x1A05 || it == 0x1A02 })
        assertNotEquals(bean.joins[0].first, bean.joins[1].first)
        assertEquals("all", sync.wifiStep?.get("end"))
        assertEquals((0L until 3000L).toList(), seqs(File(dir, "chunks")))
        assertFalse("no recording command", 0x1882 in bean.sentCmds())
    }

    @Test fun wifiUnansweredDialogsExhaustOneTapThenBleReadsEveryUnit() {
        val dir = tmp.newFolder()
        val bean = wifiBean()
        bean.config = BeanHotspotConfig(joinTimeoutMs = 45_000, maxRestarts = 2)
        bean.wifiAsk = true
        bean.onJoin = {
            bean.config = BeanHotspotConfig()  // new settings only apply to the next tap
            bean.now += bean.joinTimeouts.last()
            throw Bean.Fail("timeout", "beanWifiJoinTimeout")
        }
        val sync = wifiSync(bean, dir)
        for (step in listOf("reopen", "reopen", "back")) {
            assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertEquals(step, sync.wifiStep?.get("step"))
            assertEquals(2, sync.wifiStep?.get("maxRestarts"))
            assertTrue(bean.transfers.isEmpty())
        }
        assertEquals("beanWifiJoinTimeout", sync.wifiNote?.get("code"))
        assertEquals(listOf(45_000L, 45_000L, 45_000L), bean.joinTimeouts)
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("done", sync.wifiStep?.get("step"))
        assertEquals(3, bean.sentCmds().count { it == 0x1A02 })
        assertEquals(3, bean.joins.size)
        assertFalse(0x1882 in bean.sentCmds())
        assertTrue(bean.deleted.isEmpty())
        assertEquals((0L until 3000L).toList(), seqs(File(dir, "chunks")))
    }

    @Test fun wifiLateJoinsHaveTheirOwnLimitWithinTheTapBudget() {
        for (budget in listOf(0, 3)) {
            val bean = wifiBean()
            if (budget == 0) bean.config = BeanHotspotConfig(maxJoinRestarts = 0)
            bean.wifiAsk = true
            bean.onJoin = { bean.now += 120_000; throw Bean.Fail("timeout", "beanWifiJoinTimeout") }
            val sync = wifiSync(bean, tmp.newFolder())
            repeat(budget) {
                assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
                assertEquals("reopen", sync.wifiStep?.get("step"))
                assertEquals(budget, sync.wifiStep?.get("maxRestarts"))
            }
            assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertEquals("back", sync.wifiStep?.get("step"))
            assertEquals(budget + 1, bean.joins.size)
        }
    }

    @Test fun wifiDoesNotReopenIfRecordingStartedWhileWaitingForBle() {
        val bean = wifiBean()
        bean.wifiAsk = true
        bean.onJoin = { bean.now += 40_000; throw Bean.Fail("unavailable", "beanWifiUnavailable") }
        val sync = wifiSync(bean, tmp.newFolder())
        assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("reopen", sync.wifiStep?.get("step"))
        bean.recording = true
        bean.open = bean.now / 1000
        bean.listed[bean.open] = 0
        bean.onTransfer = { file, _, _ -> bean.header(file, 0xFFFFFFFFL) }
        bean.script.clear()
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("beanWifiRecording", sync.wifiNote?.get("code"))
        assertEquals(1, bean.joins.size)
        assertFalse(0x1882 in bean.sentCmds())
        assertTrue(bean.recording)
    }

    @Test fun wifiOnlyRestartsJoinFailuresAtTheConfiguredAge() {
        for ((age, reason, expected) in listOf(
            Triple(39_999L, "beanWifiUnavailable", "back"), Triple(40_000L, "beanWifiNoJoin", "reopen"),
            Triple(60_000L, "beanWifiNoSocket", "back"), Triple(60_000L, "beanWifiNoHotspot", "back")
        )) {
            val bean = wifiBean()
            bean.config = BeanHotspotConfig(restartAfterMs = 40_000)
            bean.wifiAsk = true
            bean.onJoin = { bean.now += age; throw Bean.Fail(reason, reason) }
            val sync = wifiSync(bean, tmp.newFolder())
            assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertEquals(expected, sync.wifiStep?.get("step"))
        }
    }

    @Test fun wifiJoinRefusedBackToBle() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        bean.wifiAsk = true; bean.joinFails = Bean.Fail("join: unavailable", "beanWifiUnavailable")
        val sync = wifiSync(bean, dir)
        val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(again.message, "join: unavailable" in again.message!!)
        assertEquals("the device page says why", "beanWifiUnavailable", sync.wifiNote?.get("code"))
        assertEquals(mapOf("step" to "back", "end" to "fail"), sync.wifiStep?.filterKeys { it in setOf("step", "end") })
        assertEquals("on the way back: what it lacked kept, not 已同步", listOf("wifi", 60L), listOf(sync.sync["phase"], sync.sync["owed_s"]))
        assertTrue(bean.transfers.isEmpty())
        assertTrue(bean.logs.any { it.first == "bean_wifi_done" })
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("done", sync.wifiStep?.get("step"))
        assertTrue(0x1A02 in bean.sentCmds())
        assertEquals(listOf(Triple(a, 0L, false)), bean.transfers)
        assertEquals("BLE read it all after", (0L until 3000L).toList(), seqs(File(dir, "chunks")))
        assertEquals(0, sync.files[a]!!.tries)
    }

    /** Asked for while the bean records (iOS 11-08/09: over Wi-Fi it answered no 1A/07): no hotspot, the live read over
     *  BLE goes on, not cut. */
    @Test fun wifiWhileRecordingRefused() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val a = wt0 / 1000 - 600; val b = wt0 / 1000 - 900
        bean.recording = true; bean.open = a; bean.listed[b] = 60_000; bean.listed[a] = 0
        bean.onTransfer = { file, _, _ ->
            bean.header(file, 0xFFFFFFFFL)
            bean.units(file, (0L until 300L).toList(), ms = 1)
            bean.script += { bean.wifiAsk = true; bean.units(file, (300L until 600L).toList(), ms = 1) }  // the tap, mid-read
        }
        val sync = wifiSync(bean, dir)
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertFalse("no hotspot while recording", 0x1A05 in bean.sentCmds())
        assertTrue(bean.joins.isEmpty())
        assertEquals("the live read not cut for it", 1, bean.transfers.size)
        assertTrue(bean.logs.any { it.first == "bean_wifi_skip" && "在录音" in it.second })
        assertEquals("beanWifiRecording", sync.wifiNote?.get("code"))
        assertEquals(mapOf("step" to "done", "end" to "fail"), sync.wifiStep?.filterKeys { it in setOf("step", "end") })
        sync.hw = sync.hw + ("recording" to false)
        assertNull("gone once the bean is not recording", sync.wifiNote)
    }

    /** The phone's Wi-Fi off at the tap, or turned off between the tap and the transfer (#416): no hotspot asked for, BLE
     *  kept, the page says why. */
    @Test fun wifiPhoneOffKeepsBle() {
        for (atTap in listOf(true, false)) {
            val dir = tmp.newFolder()
            val bean = wifiBean(); var asked = 0
            bean.wifiAsk = true
            bean.phoneWifi = { if (atTap) false else asked++ == 0 }
            val sync = wifiSync(bean, dir)
            bean.script += {}
            assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertFalse("no hotspot, atTap=$atTap", 0x1A05 in bean.sentCmds())
            assertTrue(bean.joins.isEmpty())
            assertTrue(bean.logs.any { it.first == "bean_wifi_skip" })
            assertEquals("beanWifiPhoneOff", sync.wifiNote?.get("code"))
            assertEquals(mapOf("step" to "done", "end" to "fail"), sync.wifiStep?.filterKeys { it in setOf("step", "end") })
        }
    }

    /** BLE gone as the fast transfer lists a file just closed, before the hotspot (#405 review): the device page's step
     *  ends with why, not stuck at asked (its button off, read every 0.05 s); no hotspot asked for. */
    @Test fun wifiGoneWhileListing() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0)
        val b = wt0 / 1000  // its 100 units come as recorded: caught up when the button stops it
        bean.recording = true; bean.open = b; bean.listed[b] = 0
        bean.onTransfer = { file, _, _ ->  // live, until the button stops it: the file just closed, its length unknown yet
            bean.header(file, 0xFFFFFFFFL); bean.units(file, (0L..99L).toList())
            bean.push(0x1882, byteArrayOf(0)); bean.complete(file)
            bean.recording = false; bean.open = 0; bean.listed[file] = 100 * Bean.FRAME_MS
            bean.onSend = { cmd -> if (cmd == 0x0101) { bean.wifiAsk = true; bean.dropOnList = true } }  // tapped as it asks the info
        }
        repeat(10) { bean.script += {} }
        val sync = wifiSync(bean, dir)
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue("the info that says it came", bean.dropOnList)
        assertFalse(0x1A05 in bean.sentCmds())
        assertEquals("beanWifiGone", sync.wifiNote?.get("code"))
        assertEquals(mapOf("step" to "done", "end" to "fail"), sync.wifiStep?.filterKeys { it in setOf("step", "end") })
    }

    /** Nothing lacking: no hotspot. */
    @Test fun wifiNothingLacking() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0)
        bean.wifiAsk = true
        repeat(5) { bean.script += {} }
        val sync = wifiSync(bean, dir)
        repeat(2) { try { sync.session(wt0 - 3_600_000, "") } catch (_: Exception) {} }
        assertFalse("no hotspot for nothing", 0x1A05 in bean.sentCmds())
        assertTrue(bean.logs.any { it.first == "bean_wifi_skip" && "没有积压" in it.second })
        assertEquals(mapOf("step" to "done", "end" to "none"), sync.wifiStep?.filterKeys { it in setOf("step", "end") })
    }

    /** The bean answering no 1A/07 over Wi-Fi, tapped four times (iOS #262 review): those misses are Wi-Fi's, not the
     *  file's BLE tries, so BLE still reads all of it after. */
    @Test fun wifiMissesLeaveBleTries() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        bean.wifiIgnore[a] = 1000
        val sync = wifiSync(bean, dir)
        repeat(4) {
            bean.wifiAsk = true; bean.script.clear(); repeat(60) { bean.script += {} }
            val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertTrue(again.message, "豆子没回音" in again.message!!)
            assertEquals("beanWifiNoAnswer", sync.wifiNote?.get("code"))
        }
        assertEquals(4, bean.joins.size)
        assertEquals("an ask, three new sockets (SU-758), two asks again: a tap, all over Wi-Fi", listOf(24, 12), listOf(bean.transfers.size, bean.reconnected))
        assertTrue("同热点重连已用 3 次" in bean.logs.last { it.first == "bean_xfer" }.second)
        bean.script.clear(); repeat(5) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("then over BLE from unit 0", Triple(a, 0L, false), bean.transfers.last())
        assertEquals("BLE read it all after", (0L until 3000L).toList(), seqs(File(dir, "chunks")))
    }

    /** A 1A/07 unanswered over Wi-Fi (ws/soundcore: the first on a fresh socket is sometimes ignored): asked again every
     *  8 s, three times in all; by default (SU-758) each on a new socket on the same hotspot, with reconnect_s 0 on the
     *  same socket as before. */
    @Test fun wifiAsksThreeTimes() {
        try {
            for (reconnectS in listOf(3, 0)) {
                val dir = tmp.newFolder()
                val bean = wifiBean(); val a = wt0 / 1000 - 600
                bean.wifiAsk = true; bean.wifiIgnore[a] = 2
                BeanDebug.reset(); BeanDebug.set(mapOf("reconnect_s" to reconnectS))
                val sync = wifiSync(bean, dir)
                val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
                assertTrue(again.message, again.message!!.startsWith("Wi-Fi transfer over"))
                assertEquals("asked three times", List(3) { Triple(a, 0L, false) }, bean.transfers)
                assertEquals(3000, seqs(File(dir, "chunks")).size)
                if (reconnectS == 0) {
                    assertEquals("the same socket asked again, answered", listOf(2, 0), listOf(bean.logs.count { "次再要" in it.second }, bean.reconnected))
                    continue
                }
                assertEquals(listOf(0, 2), listOf(bean.logs.count { "次再要" in it.second }, bean.reconnected))
                // over 8 s from each ask (the fake bean's steps are a second), not reconnect_s's 3: the bean answers 2 s after one
                assertEquals(listOf(true, true), bean.logs.filter { it.first == "bean_wifi_reconnect" }.map { "到单元 -1 后 9 s 没收到单元" in it.second && "从单元 0 再要" in it.second })
                assertEquals("no header came", listOf(false, false), bean.logs.indices.filter { bean.logs[it].first == "bean_wifi_reconnect" }.map { bean.logFields[it]["head"] })
                assertEquals("the second new socket's units", 1, bean.logs.count { it.first == "bean_wifi_resumed" })
            }
        } finally { BeanDebug.reset() }
    }

    /** SU-758: by default an ordinary fast transfer (not the debug interface's) whose units stop for 3 s closes its socket
     *  and opens a new one on the same hotspot, from the next unit, and reads on to the end there: no new hotspot. With no
     *  unit yet (the bean silent right at the ask), 8 s after the ask, from where it asked. reconnect_s 0: as before, the
     *  stall after stall_s and a new hotspot. */
    @Test fun wifiStopReconnectsOnTheSameHotspot() {
        class Run(val bean: FakeBean, val sync: BeanSync, val why: String, val got: List<Long>, val a: Long)
        fun run(flags: Map<String, Any>?, stopAt: Long?): Run {
            val dir = tmp.newFolder()
            val bean = wifiBean(); val a = wt0 / 1000 - 600
            bean.wifiAsk = true
            bean.onTransfer = { file, from, _ ->
                bean.header(file, 3000L * Bean.UNIT)
                if (bean.onWifi && bean.reconnected == 0 && bean.joins.size == 1) {  // the first socket: stops at stopAt (null: no unit)
                    if (stopAt != null) bean.units(file, (from until stopAt).toList(), ms = 1)
                } else { bean.units(file, (from until 3000L).toList(), last = 2999, ms = 1); bean.complete(file) }
            }
            bean.script.clear(); repeat(60) { bean.script += {} }
            BeanDebug.reset()
            if (flags != null) BeanDebug.set(flags)
            val sync = wifiSync(bean, dir)
            val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            return Run(bean, sync, again.message!!, seqs(File(dir, "chunks")), a)
        }
        try {
            BeanDebug.reset()
            assertEquals("the default", 3L, BeanDebug.flags()["reconnect_s"]); assertEquals(3, BeanDebug.flags()["reconnects"])

            // units stop at 1200: a new socket 3 s on, from 1200, read to the end over the same hotspot
            var r = run(null, 1200L)
            assertTrue(r.why, "都取到了" in r.why)
            assertEquals("a new socket, the same hotspot", listOf(1, 1), listOf(r.bean.reconnected, r.bean.joins.size))
            assertEquals(listOf(Triple(r.a, 0L, false), Triple(r.a, 1200L, false)), r.bean.transfers)
            assertEquals("each unit once", (0L until 3000L).toList(), r.got)
            assertEquals("all", r.sync.wifiStep?.get("end"))
            var f = r.bean.logFields[r.bean.logs.indexOfFirst { it.first == "bean_wifi_reconnect" }]
            assertEquals(listOf(1, 1199L, 1200L, true), listOf(f["reconnect"], f["seq"], f["from"], f["ok"]))
            assertTrue("over 3 s: $f", (f["waited_ms"] as Long) in 3001L..4000L)
            assertTrue("how long the new socket took", f["ms"] is Long)
            f = r.bean.logFields[r.bean.logs.indexOfFirst { it.first == "bean_wifi_resumed" }]
            assertEquals(1, f["reconnect"]); assertEquals("the new socket brought units: its first", 1200L, f["seq"])
            assertTrue(f["ms"] is Long)
            assertEquals("once a new socket", 1, r.bean.logs.count { it.first == "bean_wifi_resumed" })
            assertFalse(r.bean.logs.any { it.first == "bean_wifi_stall" })

            // no unit at all on the first socket (its header only): a new socket 8 s after the ask, not 3, from unit 0
            r = run(null, null)
            assertTrue(r.why, "都取到了" in r.why)
            assertEquals(listOf(1, 1), listOf(r.bean.reconnected, r.bean.joins.size))
            assertEquals("from where it asked", listOf(Triple(r.a, 0L, false), Triple(r.a, 0L, false)), r.bean.transfers)
            assertEquals("each unit once", (0L until 3000L).toList(), r.got)
            f = r.bean.logFields[r.bean.logs.indexOfFirst { it.first == "bean_wifi_reconnect" }]
            assertEquals(listOf(-1L, 0L), listOf(f["seq"], f["from"]))
            assertTrue("over 8 s: $f", (f["waited_ms"] as Long) in 8001L..9000L)
            assertEquals("its header came, no unit", true, f["head"])
            assertEquals(0L, r.bean.logFields[r.bean.logs.indexOfFirst { it.first == "bean_wifi_resumed" }]["seq"])

            // stuck sending one frame again and again (units 1176–1199): no unit new to it for 3 s, a new socket from 1200,
            // though units still come (the stall goes by any unit: not decided yet, unchanged)
            fun stuck() {
                val dir = tmp.newFolder()
                val bean = wifiBean(); val a = wt0 / 1000 - 600
                bean.wifiAsk = true
                bean.onTransfer = { file, from, _ ->
                    bean.header(file, 3000L * Bean.UNIT)
                    if (bean.reconnected == 0) {  // 0–1199, then that frame again for 14 s, past stall_s
                        bean.units(file, (0L until 1200L).toList(), ms = 1)
                        repeat(60) { bean.units(file, (1176L until 1200L).toList(), ms = 10) }
                    } else { bean.units(file, (from until 3000L).toList(), last = 2999, ms = 1); bean.complete(file) }
                }
                bean.script.clear(); repeat(60) { bean.script += {} }
                BeanDebug.reset()
                val sync = wifiSync(bean, dir)
                val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
                assertTrue(again.message, "都取到了" in again.message!!)
                assertEquals(listOf(1, 1), listOf(bean.reconnected, bean.joins.size))
                assertEquals("from the unit after the frame sent again", listOf(Triple(a, 0L, false), Triple(a, 1200L, false)), bean.transfers)
                assertEquals("each unit once", (0L until 3000L).toList(), seqs(File(dir, "chunks")))
                val f = bean.logFields[bean.logs.indexOfFirst { it.first == "bean_wifi_reconnect" }]
                assertTrue("only units sent again since: $f", (f["again_since"] as Int) > 0)
                assertTrue("3 s after the last new unit: $f", (f["waited_ms"] as Long) in 3001L..4000L)
                assertTrue("只有重发的" in bean.logs.first { it.first == "bean_wifi_reconnect" }.second)
                assertEquals("its ask's header came", true, f["head"])
                assertFalse(bean.logs.any { it.first == "bean_wifi_stall" })
            }
            stuck()

            // the old socket's last message, taken in with its first frame, has a frame of new units still to take
            // (1200–1202) when the new socket goes; the new socket's bean sends the stuck frame again first, its next units
            // 4 s on: neither is the new socket going on (no bean_wifi_resumed, the 8 s kept), so one new socket, from
            // 1200, and all read
            fun oldFrames() {
                val dir = tmp.newFolder()
                val bean = wifiBean(); val a = wt0 / 1000 - 600
                bean.wifiAsk = true
                bean.onTransfer = { file, from, _ ->
                    bean.header(file, 3000L * Bean.UNIT)
                    if (bean.reconnected == 0) {
                        bean.units(file, (0L until 1200L).toList(), ms = 1)
                        repeat(12) { bean.units(file, (1176L until 1200L).toList(), ms = 10) }  // 2.9 s
                        bean.together { bean.units(file, listOf(1197L, 1198L, 1199L), wait = 400, ms = 10); bean.units(file, listOf(1200L, 1201L, 1202L), ms = 10) }
                    } else {
                        bean.units(file, (1176L until 1200L).toList(), ms = 1)
                        bean.units(file, (from until 3000L).toList(), last = 2999, wait = 4000, ms = 1); bean.complete(file)
                    }
                }
                bean.script.clear(); repeat(60) { bean.script += {} }
                BeanDebug.reset()
                val sync = wifiSync(bean, dir)
                val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
                assertTrue(again.message, "都取到了" in again.message!!)
                assertEquals("one new socket: ${bean.logs.filter { it.first.startsWith("bean_wifi_re") }}", listOf(1, 1), listOf(bean.reconnected, bean.joins.size))
                assertEquals(listOf(Triple(a, 0L, false), Triple(a, 1200L, false)), bean.transfers)
                assertEquals("each unit once", (0L until 3000L).toList(), seqs(File(dir, "chunks")))
                val r = bean.logFields[bean.logs.indexOfFirst { it.first == "bean_wifi_resumed" }]
                assertTrue("a unit new to it, of the new socket: $r", (r["seq"] as Long) >= 1200L)
                assertTrue("4 s on, not the old socket's at once: $r", (r["ms"] as Long) >= 4000L)
                assertEquals(1, bean.logs.count { it.first == "bean_wifi_resumed" })
            }
            oldFrames()

            // read to its end, no 1A/0A: no new socket (it would be answered 3, said as a read cut short); the stall as ever
            fun atTheEnd() {
                val dir = tmp.newFolder()
                val bean = wifiBean(); val a = wt0 / 1000 - 600
                bean.wifiAsk = true
                bean.onTransfer = { file, from, _ -> bean.header(file, 3000L * Bean.UNIT); bean.units(file, (from until 3000L).toList(), last = 2999, ms = 1) }
                bean.script.clear(); repeat(60) { bean.script += {} }
                BeanDebug.reset()
                val sync = wifiSync(bean, dir)
                assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
                assertEquals("${bean.logs.filter { it.first.startsWith("bean_wifi_re") }}", 0, bean.reconnected)
                assertEquals(listOf(Triple(a, 0L, false)), bean.transfers)
                assertFalse(bean.logs.any { it.first == "bean_wifi_reask" })
            }
            atTheEnd()
            r = run(null, 1200L)
            assertEquals("nothing came: none sent again", 0, r.bean.logFields[r.bean.logs.indexOfFirst { it.first == "bean_wifi_reconnect" }]["again_since"])

            // reconnect_s 0: as before, no new socket; the stall after 10 s, a new hotspot reads the rest
            r = run(mapOf("reconnect_s" to 0), 1200L)
            assertTrue(r.why, "10 s 没收到单元" in r.why)
            assertEquals(listOf(0, 1), listOf(r.bean.reconnected, r.bean.joins.size))
            assertEquals(listOf(Triple(r.a, 0L, false)), r.bean.transfers)
            val stall = r.bean.logFields[r.bean.logs.indexOfFirst { it.first == "bean_wifi_stall" }]
            assertEquals(listOf(true, 0), listOf(stall["reopen"], stall["reconnects"]))
            assertEquals("reopen", r.sync.wifiStep?.get("step"))
        } finally { BeanDebug.reset() }
    }

    /** Over Wi-Fi units came, then none for the rest of that hotspot whatever is asked (iOS 11-23: the phone still on it,
     *  the same socket's ask unanswered): 10 s on, the hotspot off (1A/02) and a new one (1A/05, a new name) in the next
     *  session, where the rest comes over Wi-Fi. */
    @Test fun wifiStopReopensTheHotspot() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        bean.wifiAsk = true
        bean.onTransfer = { file, from, _ ->
            if (!(bean.onWifi && bean.joins.size == 1 && from > 0)) {  // the first hotspot: silent since it stopped
                bean.header(file, 3000L * Bean.UNIT)
                if (bean.joins.size == 1) bean.units(file, (from until 2000L).toList(), ms = 1)
                else { bean.units(file, (from until 3000L).toList(), last = 2999, ms = 1); bean.complete(file) }
            }
        }
        val sync = wifiSync(bean, dir)
        val steps = mutableListOf<String>()  // the device page's steps (wifiStep) and their hotspot anew, in order
        val step = { steps += "${sync.wifiStep?.get("step")}/${sync.wifiStep?.get("reopen")}" }
        bean.onJoin = { step() }
        bean.onSend = { if (it == 0x1A02 || it == 0x1A05) step() }
        val stop = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(stop.message, "10 s 没收到单元" in stop.message!!)
        step()
        val stall = bean.logFields[bean.logs.indexOfFirst { it.first == "bean_wifi_stall" }]
        assertEquals("where it stopped", 1999L, stall["seq"])
        assertEquals("a new hotspot next", true, stall["reopen"])
        // SU-758: by default three new sockets on the same hotspot first, none bringing a unit, then the new hotspot
        assertEquals("nothing asked again on that socket, three new ones", listOf(Triple(a, 0L, false)) + List(3) { Triple(a, 2000L, false) }, bean.transfers)
        assertEquals(listOf(3, 1), listOf(bean.reconnected, bean.joins.size))
        assertEquals(3, stall["reconnects"]); assertTrue("同热点重连已用 3 次" in bean.logs.first { it.first == "bean_wifi_stall" }.second)
        // the first ask answered; the new sockets' not at all (this bean is silent there): the header did not come
        assertEquals(listOf(true, false, false), bean.logs.indices.filter { bean.logs[it].first == "bean_wifi_reconnect" }.map { bean.logFields[it]["head"] })
        assertEquals(false, stall["head"])
        assertFalse("none brought a unit", bean.logs.any { it.first == "bean_wifi_resumed" })
        bean.script.clear(); repeat(60) { bean.script += {} }
        val n = bean.sent.size
        val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(again.message, "都取到了" in again.message!!)
        val cmds = bean.sentCmds().drop(n)
        assertTrue("the old hotspot off before the new one", cmds.indexOf(0x1A02) in 0 until cmds.indexOf(0x1A05))
        assertEquals(2, bean.joins.size); assertNotEquals("a new name", bean.joins[0].first, bean.joins[1].first)
        assertEquals("reopen", bean.logFields.last { it["reopens"] != null && it["reason"] != null }["reason"])
        assertEquals("the rest from where it stopped, over the new hotspot", listOf(Triple(a, 0L, false)) + List(4) { Triple(a, 2000L, false) }, bean.transfers)
        assertNull("units came: no failure for the page", sync.wifiNote)
        assertEquals("each unit once", (0L until 3000L).toList(), seqs(File(dir, "chunks")))
        step()
        // #405 on #406: from the stop to the new hotspot not done (the page goes on, its buttons off), each step its reopen
        assertEquals(listOf("hotspot/0", "join/0", "reopen/1", "reopen/1", "hotspot/1", "join/1", "back/1"), steps)
        assertEquals("all", sync.wifiStep?.get("end"))
        assertEquals("both hotspots' minute of audio", 60L, sync.wifiStep?.get("s"))
        val took = bean.logs.indices.filter { bean.logs[it].first == "bean_wifi_done" }.map { bean.logFields[it]["ms"] as Long }
        assertEquals(2, took.size); assertEquals("both hotspots' time", took.sum(), sync.wifiStep?.get("ms"))
        bean.script.clear(); repeat(5) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("Bluetooth back", listOf("done", "all"), listOf(sync.wifiStep?.get("step"), sync.wifiStep?.get("end")))
    }

    /** A bean that stops on every hotspot, each one having sent units new to the phone: WIFI_REOPENS new ones since the
     *  tap (12-10: 3 were not enough), then the fast transfer ends and BLE reads the rest; a tap after it starts the
     *  count again. */
    @Test fun wifiStopsOnEveryHotspot() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600; val total = 6000L
        bean.listed[a] = total * 20; bean.wifiAsk = true
        val heard = mutableSetOf<Int>()  // the hotspots that sent: each one once, then silent
        bean.onTransfer = { file, from, _ ->
            if (!(bean.onWifi && bean.joins.size in heard)) {
                bean.header(file, total * Bean.UNIT)
                if (bean.onWifi) { heard += bean.joins.size; bean.units(file, (from until from + 500).toList(), ms = 1) }
                else { bean.units(file, (from until total).toList(), last = total - 1, ms = 1); bean.complete(file) }
            }
        }
        val sync = wifiSync(bean, dir)
        val n = BeanSync.WIFI_REOPENS
        repeat(1 + n) { i ->
            bean.script.clear(); repeat(60) { bean.script += {} }
            val stop = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertTrue(stop.message, "10 s 没收到单元" in stop.message!!)
            // a new hotspot next, its number; the last: back, part, all nine hotspots' audio (500 units each)
            assertEquals(if (i < n) listOf("reopen", i + 1) else listOf("back", n),
                listOf(sync.wifiStep?.get("step"), sync.wifiStep?.get("reopen")))
        }
        assertEquals("part", sync.wifiStep?.get("end"))
        assertEquals(500L * (1 + n) * Bean.FRAME_MS / 1000, sync.wifiStep?.get("s"))
        assertEquals("the cap the device page says (recorder_status.dart wifiReopens)", 8, BeanSync.WIFI_REOPENS)
        assertEquals("the tap's hotspot and 8 new ones", 9, bean.joins.size)
        assertEquals(n, bean.logFields.count { it["reopen"] == true })
        assertEquals("the last stop ends it", false, bean.logFields.last { it["reopen"] != null }["reopen"])
        bean.script.clear(); repeat(5) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("no more hotspots", 1 + n, bean.joins.size)
        assertEquals("then BLE from where Wi-Fi stopped", Triple(a, 500L * (1 + n), false), bean.transfers.last())
        assertEquals("each unit once", (0L until total).toList(), seqs(File(dir, "chunks")))
        bean.listed[a + 100] = 60_000; bean.wifiAsk = true; bean.script.clear(); repeat(60) { bean.script += {} }
        assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("a tap: new hotspots again", true, bean.logFields.last { it["reopen"] != null }["reopen"])
    }

    /** A hotspot that brings nothing new (the one after the tap's answers and sends no unit): the fast transfer ends
     *  there, no third hotspot; what the first got is kept and BLE reads the rest. */
    @Test fun wifiEndsOnAHotspotWithNothingNew() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        bean.wifiAsk = true
        bean.onTransfer = { file, from, _ ->
            bean.header(file, 3000L * Bean.UNIT)
            if (!bean.onWifi) { bean.units(file, (from until 3000L).toList(), last = 2999, ms = 1); bean.complete(file) }
            else if (bean.joins.size == 1) bean.units(file, (from until from + 500).toList(), ms = 1)  // the new hotspot: not a unit
        }
        val sync = wifiSync(bean, dir)
        bean.script.clear(); repeat(60) { bean.script += {} }
        assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("500 new units: a new hotspot", "reopen", sync.wifiStep?.get("step"))
        bean.script.clear(); repeat(60) { bean.script += {} }
        val stop = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(stop.message, "30 s 没收到单元" in stop.message!!)
        assertEquals("nothing new: it ends", listOf("back", 1, "part"),
            listOf(sync.wifiStep?.get("step"), sync.wifiStep?.get("reopen"), sync.wifiStep?.get("end")))
        val last = bean.logFields.last { it["reopen"] != null }
        assertEquals(listOf(false, 0), listOf(last["reopen"], last["new"]))
        bean.script.clear(); repeat(5) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("no third hotspot", 2, bean.joins.size)
        assertEquals("three new sockets a hotspot (SU-758): the first's each brought 500 units, the second's none", 6, bean.reconnected)
        assertEquals("BLE from where Wi-Fi stopped", Triple(a, 2000L, false), bean.transfers.last())
    }

    /** A hotspot that sends only units the phone has (units, none new: a file read live only, its length unknown, is
     *  asked from the phone's last unit, which the bean sends and then stops): the fast transfer ends, no new hotspot. */
    @Test fun wifiEndsOnAHotspotWithOnlyUnitsHad() {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val a = wt0 / 1000 - 600
        File(dir, "state.json").writeText("""{"$a":{"a":${a * 1000},"t":-1,"r":0,"h":[[0,500]]}}""")
        bean.wifiAsk = true
        bean.onTransfer = { file, from, _ ->
            bean.header(file, 3000L * Bean.UNIT)
            if (bean.onWifi) { if (from == 499L) bean.units(file, listOf(from), ms = 1) }  // the new sockets (SU-758): the header only
            else { bean.units(file, (from until 3000L).toList(), last = 2999, ms = 1); bean.complete(file) }
        }
        val sync = wifiSync(bean, dir)
        bean.script.clear(); repeat(60) { bean.script += {} }
        val stop = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(stop.message, "10 s 没收到单元" in stop.message!!)
        assertEquals("asked from the unit the phone has last", Triple(a, 499L, false), bean.transfers.first())
        assertEquals(3, bean.reconnected)
        val stall = bean.logFields[bean.logs.indexOfLast { it.first == "bean_wifi_stall" }]
        assertEquals("a unit, none new", listOf(1, 0, false), listOf(stall["units"], stall["new"], stall["reopen"]))
        assertEquals("it ends: no new hotspot", "back", sync.wifiStep?.get("step"))
        assertEquals(1, bean.joins.size)
    }

    /** Writing the last piece fails as the fast transfer ends (a full disk): the hotspot is left all the same, so BLE
     *  does not go on over a dead Wi-Fi. */
    @Test fun wifiLeftWhenTheLastPieceFails() {
        val dir = tmp.newFolder(); val chunks = File(dir, "chunks")
        val bean = wifiBean()
        bean.wifiAsk = true
        bean.onTransfer = { file, from, _ ->
            bean.header(file, 3000L * Bean.UNIT); bean.units(file, (from until 2984L).toList(), ms = 1)
            bean.script.addFirst { chunks.renameTo(File(dir, "gone")); chunks.writeText("") }  // once those are in: no dir to write to
        }
        val sync = wifiSync(bean, dir)
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertFalse("the hotspot left", bean.onWifi)
    }

    /** The bean starts recording during a fast transfer (its button): Wi-Fi ends there, what came is kept. */
    @Test fun wifiEndsWhenTheBeanRecords() {
        val dir = tmp.newFolder()
        val bean = wifiBean()
        bean.wifiAsk = true
        bean.onTransfer = { file, _, _ -> bean.header(file, 3000L * Bean.UNIT); bean.units(file, (0L until 1500L).toList(), ms = 1); bean.push(0x1882, byteArrayOf(1)) }
        val sync = wifiSync(bean, dir)
        val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(again.message, "豆子开始录音" in again.message!!)
        assertFalse("the hotspot left", bean.onWifi)
        assertEquals(1, bean.transfers.size)
        assertEquals("what came before is kept", (0L until 1500L).toList(), seqs(File(dir, "chunks")))
    }

    /** The bean below 30% (it opens no hotspot then): no 1A/05, the device page says so; at 30% it is asked for. */
    @Test fun wifiLowBattery() {
        for ((byte, pct) in listOf(1 to 20, 2 to 30)) {
            val dir = tmp.newFolder()
            val bean = wifiBean(); bean.battery = byte.toByte(); bean.wifiAsk = true
            val sync = wifiSync(bean, dir)
            try { sync.session(wt0 - 3_600_000, "") } catch (_: Exception) {}
            assertEquals("$pct%", pct >= 30, 0x1A05 in bean.sentCmds())
            if (pct < 30) {
                assertEquals(mapOf("code" to "beanWifiLowBattery", "battery" to 20), sync.wifiNote)
                assertEquals(mapOf("step" to "done", "end" to "fail"), sync.wifiStep?.filterKeys { it in setOf("step", "end") })
                bean.battery = 7; bean.wifiAsk = true; bean.script.clear(); repeat(40) { bean.script += {} }
                try { sync.session(wt0 - 3_600_000, "") } catch (_: Exception) {}
                assertNull("asked again: the note of the one before gone", sync.wifiNote)
            }
        }
    }

    /** Retry 1A/02 after a drop without restarting the bean. */
    @Test fun wifiOffRetried() { for (drops in listOf(1, BeanSync.TRIES)) wifiOff(drops) }
    private fun wifiOff(drops: Int) {
        val dir = tmp.newFolder()
        val bean = wifiBean(); val b = wt0 / 1000 - 300
        bean.wifiAsk = true
        val sync = wifiSync(bean, dir)
        assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        val starts = bean.starts
        bean.dropOnWifiOff = drops
        repeat(drops) {
            val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertTrue(again.message, "1A/02" in again.message!!)
        }
        bean.listed[b] = 60_000  // a new file: BLE reads it, not held up by 1A/02
        bean.script.clear(); repeat(5) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("1A/02 again after BLE went, $drops drops", if (drops == 1) 2 else drops, bean.sentCmds().count { it == 0x1A02 })
        assertEquals(drops == BeanSync.TRIES, bean.logs.any { it.first == "bean_wifi_off" && "不再发" in it.second })
        assertEquals("no start after 1A/02", starts, bean.starts)
        assertEquals("then BLE as before", Triple(b, 0L, false), bean.transfers.last())
    }

    /** Every Wi-Fi outcome preserves a manual stop, including an empty or complete transfer. */
    @Test fun wifiKeepsAStopByHand() { for (kind in listOf("all", "fail", "late", "part", "none")) stopByHand(kind) }
    private fun stopByHand(kind: String) {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val a = wt0 / 1000 - 60
        bean.recording = true; bean.open = a; bean.listed[a] = 0; bean.startable = true
        bean.onTransfer = { file, from, _ ->
            if (!bean.onWifi) {
                // none: BLE gets the closed file itself; else live over BLE, nothing until the stop, then busy (code 4)
                if (kind == "none" && !bean.recording) { bean.header(file, 3000L * Bean.UNIT); bean.units(file, (from until 3000L).toList(), last = 2999, ms = 1); bean.complete(file) }
                else bean.header(file, 0xFFFFFFFFL, code = if (bean.recording) 0 else 4)
            } else {
                bean.header(file, 3000L * Bean.UNIT)
                if (kind != "part") { bean.units(file, (from until 3000L).toList(), last = 2999, ms = 1); bean.complete(file) }
                else if (bean.joins.size == 1) bean.units(file, (from until from + 500).toList(), ms = 1)  // part: 500 units, the next hotspot none
            }
        }
        if (kind == "none") bean.confirmed = { setOf(a) }
        bean.script += { bean.push(0x1882, byteArrayOf(0)); bean.complete(a); bean.recording = false; bean.open = 0; bean.listed[a] = 60_000 }
        bean.script += { bean.wifiAsk = true }
        if (kind == "part") repeat(60) { bean.script += {} }  // 10 s with no unit
        val sync = wifiSync(bean, dir)
        bean.dropOnWifi = kind == "fail"
        if (kind == "none") {
            runCatching { sync.session(wt0 - 3_600_000, "") }
            assertTrue(bean.logs.any { it.first == "bean_wifi_skip" && "没有积压" in it.second })
            assertEquals("none", sync.wifiStep?.get("end"))
            assertEquals("nothing to fetch: stays idle", 0, bean.starts)
        } else {
            val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertTrue(again.message, (mapOf("fail" to "BLE went", "part" to "10 s 没收到单元")[kind] ?: "都取到了") in again.message!!)
            assertEquals("it was recording: no start", 0, bean.starts)
            while (kind == "part" && sync.wifiStep?.get("step") == "reopen") {  // new hotspots while each brings units, then back
                bean.script.clear(); repeat(60) { bean.script += {} }
                assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
            }
            if (kind == "late") { sync.wifiWait(); bean.now += BeanSync.WIFI_WAIT_MS; sync.wifiWait() }
            assertEquals(kind, listOf(if (kind == "late") "done" else "back", mapOf("fail" to "fail", "part" to "part")[kind] ?: "all"),
                listOf(sync.wifiStep?.get("step"), sync.wifiStep?.get("end")))
            assertEquals("$kind: no start before BLE is back", 0, bean.starts)
            bean.script.clear()
            assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertEquals("$kind: Wi-Fi never starts the bean", 0, bean.starts)
            assertTrue(0x1A02 in bean.sentCmds())
        }
        bean.script.clear()
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("$kind: a link lost: still idle", 0, bean.starts)
    }

    /** A closed file BLE cannot get whole, refused (code 2), ended short (0) or not on the bean (1): given up after its
     *  tries of the day (code 1: at once), and said so once, the summary 取不到 meanwhile, not 已同步 (11-19); the next
     *  day it is asked for again. */
    @Test fun givingUpIsSaid() {
        for ((code, asks) in listOf(2 to BeanSync.DAY_TRIES, 0 to BeanSync.DAY_TRIES, 1 to 1)) {
            val dir = tmp.newFolder()
            val bean = FakeBean(wt0)
            bean.listed[wt0 / 1000 - 600] = 60_000
            bean.onTransfer = { file, _, _ -> bean.header(file, 3000L * Bean.UNIT, code = code); if (code == 0) bean.complete(file) }
            repeat(20) { bean.script += {} }
            val sync = wifiSync(bean, dir)
            var said = emptyMap<String, Any?>()
            bean.script += { said = sync.sync }
            assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertEquals("code $code", asks, bean.transfers.size)
            assertEquals("code $code", "stuck", said["phase"])
            assertEquals("code $code", 60L, said["stuck_s"])
            assertEquals("code $code", 1, bean.logs.count { "取不到，明天再试" in it.second })
            bean.now += 86_400_000
            repeat(20) { bean.script += {} }
            assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
            assertEquals("code $code: the next day", 2 * asks, bean.transfers.size)
        }
    }

    /** A file deleted here that the bean lists again (iOS 12-09: its header answered, never a unit; the backlog held at
     *  0 KB on it for 7 h, the fast transfer and unbinding with it): not read, not counted, deleted once more an app run;
     *  bean_list says it. */
    @Test fun deletedListedAgainIsNotRead() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val a = wt0 / 1000 - 600
        File(dir, "state.json").writeText("""{"$a":{"a":${a * 1000},"t":3000,"h":[[0,3000]]}}""")
        bean.listed[a] = 60_000
        bean.onTransfer = { file, _, _ -> bean.header(file, 3000L * Bean.UNIT) }  // a header, never a unit
        var sync = wifiSync(bean, dir)
        fun run(steps: Int = 40) { repeat(steps) { bean.script += {} }; assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") } }
        run(10)
        assertEquals("whole on the server: deleted", listOf(a), bean.deleted)
        var said = emptyMap<String, Any?>()
        repeat(2) {
            bean.listed[a] = 60_000  // listed again, the bean confirming each delete
            run(); bean.script += { said = sync.sync }; runCatching { sync.session(wt0 - 3_600_000, "") }
        }
        assertEquals("never read", 0, bean.transfers.size)
        assertEquals("deleted once more, once a run", listOf(a, a), bean.deleted)
        assertEquals("nothing lacking", "synced", said["phase"])
        assertTrue(bean.logs.any { it.first == "bean_list" && "$a 60 s（删过又列出）" in it.second })
        assertEquals("said when the listing changed only", 3, bean.logs.count { it.first == "bean_list" })
        bean.listed[a] = 60_000
        sync = wifiSync(bean, dir)  // the app restarted: kept in the state file
        run()
        assertEquals("never read after a restart", 0, bean.transfers.size)
        assertEquals("deleted once more in the new run", listOf(a, a, a), bean.deleted)
    }

    /** keep_files (SU-722): while it is on, prune() sends no delete at all, each file it leaves said once; /bean/delete
     *  still deletes; off again, prune() deletes as before (nothing about the files left was noted). */
    @Test fun keepFiles() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val a = wt0 / 1000 - 600; val b = wt0 / 1000 - 500
        File(dir, "state.json").writeText("""{"$a":{"a":${a * 1000},"t":3000,"h":[[0,3000]]},"$b":{"a":${b * 1000},"t":3000,"h":[[0,3000]]}}""")
        bean.listed[a] = 60_000; bean.listed[b] = 60_000
        val sync = wifiSync(bean, dir)
        fun run(steps: Int = 30) { repeat(steps) { bean.script += {} }; assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") } }
        BeanDebug.reset()
        try {
            BeanDebug.set(mapOf("keep_files" to true))
            run(); run()
            assertFalse("keep_files: no delete sent", bean.sent.any { it[5] == 0x1A.toByte() && it[6] == 0x10.toByte() })
            assertEquals("each file said once over two connections", listOf("keep_files 开着，豆子上的文件 $a 没删", "keep_files 开着，豆子上的文件 $b 没删"),
                bean.logs.filter { it.first == "bean_delete" }.map { it.second })
            assertEquals("whole on the server: not read either", 0, bean.transfers.size)
            BeanDebug.ask(mapOf("do" to "delete", "file" to a))
            run(10)
            assertEquals("/bean/delete deletes with keep_files on", listOf(a), bean.deleted)
            BeanDebug.set(mapOf("keep_files" to false))
            run(10)
            assertEquals("off: prune() deletes again", listOf(a, b), bean.deleted)
            assertTrue(bean.logs.last { it.first == "bean_delete" }.second.startsWith("豆子上的文件 $b 删了"))
        } finally { BeanDebug.reset() }
        assertFalse(BeanDebug.keepFiles)
    }

    /** keep_files on and the interface closed (reset()) while it is (SU-732's gap): off, and the next prune() deletes. */
    @Test fun keepFilesGoesWithTheReset() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val a = wt0 / 1000 - 600
        File(dir, "state.json").writeText("""{"$a":{"a":${a * 1000},"t":3000,"h":[[0,3000]]}}""")
        bean.listed[a] = 60_000
        val sync = wifiSync(bean, dir)
        BeanDebug.set(mapOf("keep_files" to true))
        BeanDebug.reset()
        assertFalse("the reset: keep_files off", BeanDebug.keepFiles)
        repeat(10) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("and the next prune() deletes", listOf(a), bean.deleted)
    }

    /** A closed file the bean gives no unit of (its header, then none in 30 s; or code 4 on and on: 20 a read, then a new
     *  connection), never deleted here: after TRIES such reads the server's spans say. They lack 1.4 s of it (the
     *  server's own gap, within MARGIN_UNITS): had, deleted once, not read again, the next file read. They lack 5 s, 10 s,
     *  all of it, or no coverage came: a day's wait, the summary 读不出来 (stuck), nothing deleted, the next file read, and
     *  the day after it is asked for again. */
    @Test fun unreadableFileIsHadOrWaits() {
        // gap: ms the server lacks after the file's first 30 s; -1: none of it; -2: no coverage at all (offline)
        for ((gap, how, had) in listOf(Triple(1400L, "silent", true), Triple(5000L, "silent", false), Triple(10000L, "silent", false),
                Triple(-1L, "silent", false), Triple(-2L, "silent", false), Triple(1400L, "busy", true), Triple(-1L, "busy", false))) {
            val what = "$gap $how"
            val dir = tmp.newFolder()
            val bean = FakeBean(wt0); val n = 3000L; val g = wt0 / 1000 - 900; val b = wt0 / 1000 - 600
            bean.listed[g] = n * 20; bean.listed[b] = n * 20
            bean.cover = { _, _ -> if (gap == -2L) null else (wt0 - 3_600_000) to
                if (gap < 0) emptyList() else listOf(longArrayOf(g * 1000, g * 1000 + 30_000), longArrayOf(g * 1000 + 30_000 + gap, g * 1000 + n * 20 + 60_000)) }
            bean.onTransfer = { file, from, _ ->
                if (file == b) { bean.header(file, n * Bean.UNIT); bean.units(file, (from until n).toList(), last = n - 1, ms = 1); bean.complete(file) }
                else if (how == "busy") bean.header(file, 0, code = 4) else bean.header(file, n * Bean.UNIT)
            }
            val sync = wifiSync(bean, dir)
            var said = emptyMap<String, Any?>()
            repeat(6) { repeat(100) { bean.script += {} }; bean.script += { said = sync.sync }; runCatching { sync.session(wt0 - 3_600_000, "") } }
            val s = if (gap < 0) 60 else gap / 1000
            assertEquals(what, if (how == "busy") 60 else BeanSync.TRIES, bean.transfers.count { it.first == g })
            assertEquals("$what: the next file read after it", b, bean.transfers.last().first)
            assertEquals("$what: b's pieces still queued here", if (had) listOf(g) else emptyList(), bean.deleted)
            assertTrue(what, bean.logs.any { "补传文件 $g 连着 3 次没读出单元，" + (if (had) "服务端都有（只缺 1 s）" else "服务端还缺 $s s：豆子上这个文件读不出来") in it.second })
            assertEquals(what, if (had) "synced" else "stuck", said["phase"])
            assertEquals(what, !had, ((said["stuck_s"] as? Long) ?: -1L) > 0)
            val asked = bean.transfers.size
            bean.now += 86_400_000
            repeat(5) { bean.script += {} }
            runCatching { sync.session(wt0 - 3_600_000, "") }
            assertEquals("$what: asked again the next day only while the server lacks it", !had, bean.transfers.size > asked)
        }
    }

    /** The empty reads are kept in the state file: killed after two, the third after the relaunch gives the file its day's wait. */
    @Test fun emptyReadsSurviveARelaunch() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val g = wt0 / 1000 - 900
        bean.listed[g] = 60_000
        bean.onTransfer = { file, _, _ -> bean.header(file, 3000L * Bean.UNIT) }
        var sync = wifiSync(bean, dir)
        repeat(2) { repeat(40) { bean.script += {} }; runCatching { sync.session(wt0 - 3_600_000, "") } }
        assertEquals(2, bean.transfers.size)
        sync = wifiSync(bean, dir)
        repeat(3) { repeat(40) { bean.script += {} }; runCatching { sync.session(wt0 - 3_600_000, "") } }
        assertEquals("the third read the last before the wait", 3, bean.transfers.size)
        assertTrue(bean.logs.any { "补传文件 $g 连着 3 次没读出单元" in it.second })
    }

    /** An id deleted here listed longer or shorter than it was, none of it on the server: the bean's clock gave a new file
     *  that id; read as any other, not deleted. */
    @Test fun goneIdListedAtAnotherLengthIsRead() {
        for (n in listOf(6000L, 1500L)) {
            val dir = tmp.newFolder()
            val bean = FakeBean(wt0); val a = wt0 / 1000 - 600
            File(dir, "state.gone.json").writeText("[[$a,60000]]")
            bean.listed[a] = n * 20
            bean.cover = { _, _ -> (wt0 - 3_600_000) to emptyList() }
            bean.onTransfer = { file, from, _ -> bean.header(file, n * Bean.UNIT); bean.units(file, (from until n).toList(), last = n - 1, ms = 1); bean.complete(file) }
            val sync = wifiSync(bean, dir)
            repeat(20) { bean.script += {} }
            runCatching { sync.session(wt0 - 3_600_000, "") }
            assertEquals("$n: read", listOf(Triple(a, 0L, false)), bean.transfers)
            assertEquals("$n: not deleted, its pieces not up yet", emptyList<Long>(), bean.deleted)
            assertEquals("$n: all of it here", null, sync.gap(sync.files[a]!!))
            assertTrue("$n", bean.logs.any { it.first == "bean_reuse" && "当时 60 s" in it.second && "现在列出 ${n / 50} s" in it.second })
        }
    }

    /** A fast transfer's code 4s (the bean busy over Wi-Fi) are not the next BLE read's: 19 of its own there and then
     *  the file, in the same connection (no new one for 20). */
    @Test fun wifiBusyIsNotTheNextRead() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val g = wt0 / 1000 - 600; val n = 3000L
        bean.listed[g] = n * 20; bean.wifiAsk = true
        var ble = 0
        bean.onTransfer = { file, from, _ ->
            if (bean.onWifi) bean.header(file, 0, code = 4)
            else if (++ble < 20) bean.header(file, 0, code = 4)
            else { bean.header(file, n * Bean.UNIT); bean.units(file, (from until n).toList(), last = n - 1, ms = 1); bean.complete(file) }
        }
        val sync = wifiSync(bean, dir)
        repeat(200) { bean.script += {} }
        val wifi = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(wifi.message, "一直忙" in wifi.message!!)
        bean.script.clear(); repeat(100) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals(20, ble)
        assertEquals("read whole after its own 19", null, sync.gap(sync.files[g]!!))
    }

    /** A closed file read live only, its length never come (11-19: four code 2s asked at the unit the phone had it to,
     *  then given up; the review: past its end): asked from a unit the phone has, the header says its length, all of
     *  it is here, and it goes off the bean as a whole one. */
    @Test fun lengthUnknownIsAskedFromALastUnit() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val a = wt0 / 1000 - 600; val n = 3000L
        bean.listed[a] = n * 20
        File(dir, "state.json").writeText("""{"$a":{"a":${a * 1000},"t":-1,"r":0,"h":[[0,$n]]}}""")
        bean.onTransfer = { file, from, _ ->  // past its end: refused
            if (from >= n) bean.header(file, 0, code = 2)
            else { bean.header(file, n * Bean.UNIT); bean.units(file, (from until n).toList(), last = n - 1); bean.complete(file) }
        }
        repeat(20) { bean.script += {} }
        val sync = wifiSync(bean, dir)
        assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }  // cut at the header: all here
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("from its last unit on the phone: its length, no code 2", listOf(Triple(a, n - 1, false)), bean.transfers)
        assertEquals("whole: off the bean", listOf(a), bean.deleted)
    }

    /** A closed file read live only, shorter on the bean than the phone has (11-08: live had 14,340 units, the bean's
     *  file 12,000): the unit before the phone's end is refused (code 2), not a try; asked from unit 0, the header says
     *  its length, the phone has it all: cut at once, whole, off the bean. */
    @Test fun shorterOnTheBeanIsWhole() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val a = wt0 / 1000 - 600; val had = 3000L; val n = 2000L
        bean.listed[a] = n * 20
        File(dir, "state.json").writeText("""{"$a":{"a":${a * 1000},"t":-1,"h":[[0,$had]]}}""")
        bean.onTransfer = { file, from, _ ->  // past its end: refused
            if (from >= n) bean.header(file, 0, code = 2)
            else { bean.header(file, n * Bean.UNIT); bean.units(file, (from until n).toList(), last = n - 1); bean.complete(file) }
        }
        repeat(20) { bean.script += {} }
        val sync = wifiSync(bean, dir)
        assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }  // cut at the header: all here
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("refused at its end, then from unit 0 for its length", listOf(Triple(a, had - 1, false), Triple(a, 0L, false)), bean.transfers)
        assertEquals("whole: off the bean", listOf(a), bean.deleted)
        assertEquals("not given up", false, bean.logs.any { "取不到" in it.second })
        assertEquals("cut at the header, nothing sent again", 0, bean.logFields.last { it["cut"] == true }["units"])
    }

    /** A read that brings units new to the phone clears its tries (the review: ten slow reads, each with some, made a
     *  file wait a day): 9 tries saved, a short read with new units, then the rest the same day. */
    @Test fun newUnitsClearTries() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val a = wt0 / 1000 - 600; val n = 3000L
        bean.listed[a] = n * 20
        File(dir, "state.json").writeText("""{"$a":{"a":${a * 1000},"t":$n,"n":9,"h":[[0,1000]]}}""")
        var short = true
        bean.onTransfer = { file, from, _ ->
            bean.header(file, n * Bean.UNIT)
            if (short) { short = false; bean.units(file, (from until from + 100).toList(), ms = 1) } else bean.units(file, (from until n).toList(), last = n - 1, ms = 1)
            bean.complete(file)
        }
        repeat(20) { bean.script += {} }
        val sync = wifiSync(bean, dir)
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("short with new units, then the rest", listOf(Triple(a, 1000L, false), Triple(a, 1100L, false)), bean.transfers)
        assertNull("all of it on the phone", sync.gap(sync.files[a]!!))
    }

    /** A closed file the bean refuses (code 2) four times running, then gives (11-19: four in 0.27 s, then never asked
     *  for again): each ask waits longer than the one before, and it is read whole after. */
    @Test fun refusedFourTimesIsReadAfter() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val a = wt0 / 1000 - 600; val n = 3000L
        bean.listed[a] = n * 20
        var refusals = 4; val asked = mutableListOf<Long>()
        bean.onTransfer = { file, from, _ ->
            asked += bean.now
            if (refusals > 0) { refusals--; bean.header(file, 0, code = 2) }
            else { bean.header(file, n * Bean.UNIT); bean.units(file, (from until n).toList(), last = n - 1, ms = 1); bean.complete(file) }
        }
        repeat(20) { bean.script += {} }
        val sync = wifiSync(bean, dir)
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("four refused, then read", 5, bean.transfers.size)
        assertNull("all of it on the phone", sync.gap(sync.files[a]!!))
        assertEquals("a pause that grows", listOf(200L, 400L, 600L, 800L), asked.zipWithNext { x, y -> y - x })
    }

    /** A state file from before, a file given up for good in it ("r": 4, 11-19's): read again after the update. */
    @Test fun oldGivenUpIsReadAgain() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val a = wt0 / 1000 - 600; val n = 3000L
        bean.listed[a] = n * 20
        File(dir, "state.json").writeText("""{"$a":{"a":${a * 1000},"t":$n,"r":4,"h":[[0,1000]]}}""")
        bean.onTransfer = { file, from, _ -> bean.header(file, n * Bean.UNIT); bean.units(file, (from until n).toList(), last = n - 1, ms = 1); bean.complete(file) }
        repeat(20) { bean.script += {} }
        val sync = wifiSync(bean, dir)
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("asked for again", listOf(Triple(a, 1000L, false)), bean.transfers)
        assertNull(sync.gap(sync.files[a]!!))
    }

    /** Back on BLE after a fast transfer (iOS 11-23 11:24: 5,555 s left said 48 s, by Wi-Fi's speed; BLE then cut every
     *  30 s at a stretch the phone had, so no read was long enough to be measured): the estimate is how fast the backlog
     *  went down over the last minutes on BLE, reconnects and all. */
    @Test fun etaAfterWifiIsBles() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val a = wt0 / 1000 - 2000; val b = wt0 / 1000 - 1000; val n = 50_000L
        bean.listed[a] = 3000L * 20; bean.listed[b] = n * 20; bean.wifiAsk = true; bean.wifiIgnore[b] = 6  // its ask, 3 new sockets', 2 asks again
        // b: holes of 1,000 units (20 s), each before a stretch of 1,500 the phone has
        val have = (0 until 20).joinToString(",") { "[${it * 2500 + 1000},${(it + 1) * 2500}]" }
        File(dir, "state.json").writeText("""{"$b":{"a":${b * 1000},"t":$n,"r":0,"h":[$have]}}""")
        bean.onTransfer = { file, from, _ ->
            if (file == a) { bean.header(file, 3000L * Bean.UNIT); bean.units(file, (from until 3000L).toList(), last = 2999, ms = 1); bean.complete(file) }
            else { bean.header(file, n * Bean.UNIT); bean.units(file, (from until from + 1000).toList(), ms = 10) }  // twice real time, cut at the stretch
        }
        repeat(200) { bean.script += {} }
        val sync = wifiSync(bean, dir)
        val wifi = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(wifi.message, "没回音" in wifi.message!!)
        assertNull("a over Wi-Fi, at 20 times real time", sync.gap(sync.files[a]!!))
        repeat(12) {
            bean.now += 2500  // a new connection
            assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        }
        assertEquals("b's holes one a connection over BLE", Triple(b, 11L * 2500, false), bean.transfers.last())
        val last = bean.reports.last()
        val s = (last["backlog_s"] as Number).toDouble(); val eta = (last["backlog_eta_s"] as Number?)?.toDouble() ?: 0.0
        // 20 s of audio a connection: 10 s of units at twice real time, 2.5 s to connect again
        assertTrue("$s s left in $eta s", s / maxOf(1.0, eta) in 1.4..1.8)
    }

    /** The server's coverage (GET /api/coverage; the owner, 11-23: audio from the first bind on is the account's,
     *  whichever phone sent it). A file the server has whole is not read, only its last unit for its length, and goes off
     *  the bean; one it has half of is read from where it lacks; one begun before the first bind is not read, though after
     *  this phone's own bind; two another phone dated 2 s later and 2 s earlier: only their ends read again, 4 s in from the spans. */
    @Test fun coverageSkipsAndDeletes() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val n = 3000L; val ms = n * 20
        val old = (wt0 - 3_500_000) / 1000; val a = (wt0 - 3_000_000) / 1000; val b = (wt0 - 2_000_000) / 1000
        val c = (wt0 - 1_000_000) / 1000; val d = (wt0 - 500_000) / 1000
        for (f in listOf(old, a, b, c, d)) bean.listed[f] = ms
        val bind = a * 1000 - 1000  // after old began; this phone's own bind (since) before it
        bean.cover = { _, _ -> bind to listOf(longArrayOf(a * 1000 - 5000, a * 1000 + ms + 5000), longArrayOf(b * 1000 - 5000, b * 1000 + ms / 2 + 4000),
            longArrayOf(c * 1000 + 2000, c * 1000 + ms + 2000), longArrayOf(d * 1000 - 2000, d * 1000 + ms - 2000)) }
        bean.onTransfer = { file, from, _ -> bean.header(file, n * Bean.UNIT); bean.units(file, (from until n).toList(), last = n - 1, ms = 1); bean.complete(file) }
        val sync = wifiSync(bean, dir)
        repeat(8) { repeat(20) { bean.script += {} }; runCatching { sync.session(wt0 - 3_600_000, "") } }
        assertEquals("a its length only; b's second half (from the unit before: its length); c its first 6 s, d its last 6 s; then the margins left: c's last 2 s, d's first 2 s",
            listOf(Triple(a, n - 1, false), Triple(b, n / 2 - 1, false), Triple(c, 0L, false), Triple(d, 2699L, false), Triple(c, 2900L, false),
                Triple(d, 0L, false)), bean.transfers)
        assertEquals("once, not each connection", 1, bean.coverAsks.size)
        assertTrue("all the closed files", bean.coverAsks[0].first <= old * 1000 && bean.coverAsks[0].second >= d * 1000 + ms)
        assertEquals("whole on the server: off the bean; what b, c, d lacked still queued here", listOf(a), bean.deleted)
        assertEquals(1, bean.logFields.count { it["coverage"] == true })
        assertEquals(1, bean.logs.count { it.first == "bean_coverage" })
        assertEquals((n + n / 2 + 2 * (n - 400)) * 20 / 1000, bean.logFields.first { it["had_s"] != null }["had_s"])
    }

    /** No coverage (offline, or a server without GET /api/coverage: 404): as before, every file since this phone's bind
     *  read whole, none deleted while its pieces wait to go up; said once. */
    @Test fun noCoverageAsBefore() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val n = 3000L; val a = (wt0 - 3_000_000) / 1000
        bean.listed[a] = n * 20
        bean.onTransfer = { file, from, _ -> bean.header(file, n * Bean.UNIT); bean.units(file, (from until n).toList(), last = n - 1, ms = 1); bean.complete(file) }
        repeat(20) { bean.script += {} }
        val sync = wifiSync(bean, dir)
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        bean.now += 300_000; repeat(5) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("asked again 5 min on", 2, bean.coverAsks.size)
        assertEquals(listOf(Triple(a, 0L, false)), bean.transfers)
        assertEquals("nothing deleted by a coverage that did not come", emptyList<Long>(), bean.deleted)
        assertEquals("said once", 1, bean.logs.count { it.first == "bean_coverage" })
    }

    /** What the server lacks is read, however short each stretch (#413's and #414's reviews: these were taken as had and
     *  the file deleted unread): 3 s missing mid-file, 3.5 s at each end, a 7 s file of which it has 0.2 s (3 %), 3.9 s
     *  of every 10 s (61 %), 3.9 s of every 5 s (22 %). */
    @Test fun coverageHolesRead() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0)
        val f = (0 until 5L).map { (wt0 - 3_000_000 + it * 100_000) / 1000 }
        val ms = listOf(60_000L, 60_000L, 7000L, 60_000L, 60_000L)
        for (k in f.indices) bean.listed[f[k]] = ms[k]
        val at = f.map { it * 1000 }
        bean.cover = { _, _ -> at[0] - 1000 to listOf(longArrayOf(at[0], at[0] + 28_500), longArrayOf(at[0] + 31_500, at[0] + 60_000),
            longArrayOf(at[1] + 3500, at[1] + 56_500), longArrayOf(at[2] + 3400, at[2] + 3600)) +
            (0 until 6L).map { longArrayOf(at[3] + it * 10_000, at[3] + it * 10_000 + 6100) } + (0 until 12L).map { longArrayOf(at[4] + it * 5000, at[4] + it * 5000 + 1100) } }
        bean.onTransfer = { file, from, _ ->
            val n = ms[f.indexOf(file)] / 20
            bean.header(file, n * Bean.UNIT); bean.units(file, (from until n).toList(), last = n - 1, ms = 1); bean.complete(file)
        }
        val sync = wifiSync(bean, dir)
        repeat(8) { repeat(20) { bean.script += {} }; runCatching { sync.session(wt0 - 3_600_000, "") } }
        assertEquals("each read, not its length only", List(5) { true },
            f.indices.map { k -> bean.transfers.any { it.first == f[k] && it.second < ms[k] / 20 - 1 } })
        assertEquals("none deleted unread", emptyList<Long>(), bean.deleted)
    }

    /** Files over 31 days apart: asked in parts of 31 days at most (the server's limit, a 400 past it), both had. */
    @Test fun coverageOver31Days() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val n = 3000L; val ms = n * 20
        val a = (wt0 - 40 * 86_400_000L) / 1000; val b = (wt0 - 3_000_000) / 1000
        for (x in listOf(a, b)) bean.listed[x] = ms
        bean.cover = { _, _ -> a * 1000 - 10_000 to listOf(longArrayOf(a * 1000 - 5000, a * 1000 + ms + 5000), longArrayOf(b * 1000 - 5000, b * 1000 + ms + 5000)) }
        bean.onTransfer = { file, from, _ -> bean.header(file, n * Bean.UNIT); bean.units(file, (from until n).toList(), last = n - 1, ms = 1); bean.complete(file) }
        val sync = wifiSync(bean, dir)
        repeat(4) { repeat(20) { bean.script += {} }; runCatching { sync.session(wt0 - 3_600_000, "") } }
        assertEquals("two parts", 2, bean.coverAsks.size)
        assertTrue("each 31 days at most", bean.coverAsks.all { it.second - it.first <= 31 * 86_400_000L })
        assertEquals("both had: their length only", listOf(Triple(a, n - 1, false), Triple(b, n - 1, false)), bean.transfers)
        assertEquals(listOf(a, b), bean.deleted)
    }

    @Test fun rebindShowsClosedFilesDuringLiveRead() {
        val bean = FakeBean(wt0)
        val old = wt0 / 1000 - 3600; val live = wt0 / 1000
        bean.listed[old] = 120_000; bean.listed[live] = 0; bean.recording = true; bean.open = live
        bean.holdCover = true
        bean.cover = { _, _ -> old * 1000 to emptyList() }
        val sync = wifiSync(bean, tmp.newFolder())
        bean.onTransfer = { file, _, _ ->
            bean.header(file, 0xFFFF_FFFFL)
            bean.units(file, (0L until 350).toList())
            bean.coverWork.forEach { it() }; bean.coverWork.clear()
            bean.script += {
                assertEquals(120L, sync.owed["backlog_s"])
                assertEquals("recording", sync.owed["backlog_held"])
                throw IOException("link dropped")
            }
        }
        assertThrows(IOException::class.java) { sync.session(wt0, "") }
        assertEquals(listOf(live), bean.transfers.map { it.first })
        assertEquals(1, bean.coverAsks.size)
    }

    /** The coverage asked off the link's thread (11-24: a request held it up to 10 s, twice, iOS then suspended the app):
     *  the file being recorded is read live while it is asked; the backlog waits for its first answer (what the server
     *  has is not read), then the file the server has whole is read for its length only and goes off the bean. */
    @Test fun coverageOffTheLink() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); bean.holdCover = true
        val n = 3000L; val ms = n * 20; val a = (wt0 - 3_000_000) / 1000; val o = (wt0 - 10_000) / 1000
        bean.listed[a] = ms; bean.listed[o] = 0; bean.recording = true; bean.open = o
        bean.cover = { _, _ -> a * 1000 - 1000 to listOf(longArrayOf(a * 1000 - 5000, a * 1000 + ms + 5000)) }
        bean.onTransfer = { file, from, _ ->
            if (file == o) { bean.header(o, 0xFFFF_FFFFL); bean.units(o, (from until from + 50).toList()); bean.script += { throw IOException("link dropped") } }
            else { bean.header(file, n * Bean.UNIT); bean.units(file, (from until n).toList(), last = n - 1, ms = 1); bean.complete(file) }
        }
        val sync = wifiSync(bean, dir)
        repeat(5) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("live while the coverage is asked", o, bean.transfers.firstOrNull()?.first)
        assertEquals("its answer not in yet", 0, bean.coverAsks.size)
        bean.recording = false; bean.open = 0; bean.listed.remove(o); bean.transfers.clear()
        repeat(5) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("the backlog waits for the first answer", emptyList<Triple<Long, Long, Boolean>>(), bean.transfers)
        bean.coverWork.forEach { it() }; bean.coverWork.clear()
        repeat(3) { repeat(20) { bean.script += {} }; runCatching { sync.session(wt0 - 3_600_000, "") } }
        assertEquals(1, bean.coverAsks.size)
        assertEquals("had on the server: its length only", listOf(Triple(a, n - 1, false)), bean.transfers)
        assertEquals(listOf(a), bean.deleted)
    }

    /** cover()'s margins last (11-24: each old file's first and last 4 s, which the server has, read before hours it
     *  lacked): x lacks only those, y a hole mid-file too. y's hole is read first (x only for its length), then, nothing
     *  else lacking, the margins on BLE; once those pieces are up, both whole: off the bean. */
    @Test fun coverageMarginsLast() {
        val dir = tmp.newFolder(); val chunks = File(dir, "chunks")
        val bean = FakeBean(wt0); val n = 6000L; val ms = n * 20
        val x = (wt0 - 3_000_000) / 1000; val y = (wt0 - 2_000_000) / 1000
        bean.listed[x] = ms; bean.listed[y] = ms
        bean.cover = { _, _ -> x * 1000 - 1000 to listOf(longArrayOf(x * 1000, x * 1000 + ms), longArrayOf(y * 1000, y * 1000 + 20_000),
            longArrayOf(y * 1000 + 40_000, y * 1000 + ms)) }
        bean.onTransfer = { file, from, _ -> bean.header(file, n * Bean.UNIT); bean.units(file, (from until n).toList(), last = n - 1, ms = 1); bean.complete(file) }
        val sync = wifiSync(bean, dir)
        repeat(8) { repeat(20) { bean.script += {} }; runCatching { sync.session(wt0 - 3_600_000, "") } }
        assertEquals("x its length (its last 4 s on the way), y's hole with its margins (from the unit before: its length), then each margin left",
            listOf(Triple(x, n - 201, false), Triple(y, 799L, false), Triple(x, 0L, false), Triple(y, 0L, false), Triple(y, n - 200, false)), bean.transfers)
        assertEquals("pieces not up yet", emptyList<Long>(), bean.deleted)
        for (f in Uploader.queue(chunks)) f.delete()
        repeat(20) { bean.script += {} }; runCatching { sync.session(wt0 - 3_600_000, "") }
        assertEquals("margins read: whole, off the bean", listOf(x, y), bean.deleted)
    }

    /** Over Wi-Fi cover()'s margins are not read (the bean sends on to the end): a lacks only its first and last 200
     *  units, which the server has, b a hole of 500 it lacks. b is read, then Wi-Fi ends, a's margins left to BLE. */
    @Test fun wifiSkipsMargins() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val a = wt0 / 1000 - 600; val b = wt0 / 1000 - 300
        bean.listed[a] = 60_000; bean.listed[b] = 60_000
        File(dir, "state.json").writeText("""{"$a":{"a":${a * 1000},"t":3000,"r":0,"h":[[200,2800]]},"$b":{"a":${b * 1000},"t":3000,"r":0,"h":[[500,3000]]}}""")
        bean.cover = { _, _ -> a * 1000 - 1000 to listOf(longArrayOf(a * 1000, a * 1000 + 60_000)) }
        bean.onTransfer = { file, from, _ ->
            if (!bean.onWifi) bean.script.addFirst { throw IOException("link dropped") }  // BLE: the coverage only
            else { bean.header(file, 3000L * Bean.UNIT); bean.units(file, (from until 3000L).toList(), last = 2999, ms = 1); bean.complete(file) }
        }
        val sync = wifiSync(bean, dir)
        repeat(5) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        bean.transfers.clear(); bean.wifiAsk = true; repeat(40) { bean.script += {} }
        val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(again.message, "都取到了" in again.message!!)
        assertEquals("a's margins not over Wi-Fi", listOf(Triple(b, 0L, false)), bean.transfers)
    }

    /** Wi-Fi waits for the first coverage too (the review of #428: tapped while it was asked, the hotspot went on a file the
     *  server had whole): nothing read meanwhile; once it is in, nothing over Wi-Fi, then on BLE its length only, off the bean. */
    @Test fun wifiWaitsForCoverage() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); bean.holdCover = true
        val n = 3000L; val ms = n * 20; val a = (wt0 - 3_000_000) / 1000
        bean.listed[a] = ms
        bean.cover = { _, _ -> a * 1000 - 1000 to listOf(longArrayOf(a * 1000 - 5000, a * 1000 + ms + 5000)) }
        bean.onTransfer = { file, from, _ ->
            assertFalse("nothing over Wi-Fi: the server has it", bean.onWifi)
            bean.header(file, n * Bean.UNIT); bean.units(file, (from until n).toList(), last = n - 1, ms = 1); bean.complete(file)
        }
        val sync = wifiSync(bean, dir)
        repeat(5) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        bean.wifiAsk = true; repeat(5) { bean.script += {} }  // tapped while it is asked
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertEquals("nothing read while the coverage is asked", emptyList<Triple<Long, Long, Boolean>>(), bean.transfers)
        bean.coverWork.forEach { it() }; bean.coverWork.clear()
        repeat(3) { repeat(20) { bean.script += {} }; runCatching { sync.session(wt0 - 3_600_000, "") } }
        assertEquals("on BLE its length only", listOf(Triple(a, n - 1, false)), bean.transfers)
        assertEquals(listOf(a), bean.deleted)
    }

    /** Over Wi-Fi no margins of a file of unknown length either (the review of #428: hole() has one in it always, so Wi-Fi
     *  went on the oldest file from its start): a and u lack only the margins the server has; nothing over Wi-Fi. */
    @Test fun wifiSkipsUnknownMargins() {
        val dir = tmp.newFolder()
        val bean = FakeBean(wt0); val a = wt0 / 1000 - 600; val u = wt0 / 1000 - 300
        bean.listed[a] = 60_000; bean.listed[u] = 60_000
        File(dir, "state.json").writeText("""{"$a":{"a":${a * 1000},"t":3000,"r":0,"h":[[200,2800]]},"$u":{"a":${u * 1000},"t":-1,"r":0,"h":[[200,2800]]}}""")
        bean.cover = { _, _ -> a * 1000 - 1000 to listOf(longArrayOf(a * 1000, a * 1000 + 60_000), longArrayOf(u * 1000, u * 1000 + 60_000)) }
        bean.onTransfer = { file, from, _ ->
            if (!bean.onWifi) bean.script.addFirst { throw IOException("link dropped") }  // BLE: the coverage only
            else { bean.header(file, 3000L * Bean.UNIT); bean.units(file, (from until 3000L).toList(), last = 2999, ms = 1); bean.complete(file) }
        }
        val sync = wifiSync(bean, dir)
        repeat(5) { bean.script += {} }
        assertThrows(IOException::class.java) { sync.session(wt0 - 3_600_000, "") }
        bean.transfers.clear(); bean.wifiAsk = true; repeat(40) { bean.script += {} }
        val again = assertThrows(BeanSync.Again::class.java) { sync.session(wt0 - 3_600_000, "") }
        assertTrue(again.message, "都取到了" in again.message!!)
        assertEquals("margins left to BLE", emptyList<Triple<Long, Long, Boolean>>(), bean.transfers)
    }

    /** P1-A: tap-to-acquire fast-transfer lock must be released when BeanSync finishes early (e.g. no backlog),
     *  allowing a second D3200 to acquire the mutex cleanly. */
    @Test fun wifiNoBacklogReleasesMutexForSecondBean() {
        BeanWifiMutex.reset()
        try {
            val dir = tmp.newFolder()
            val beanA = FakeBean(wt0)
            var leaseA = BeanWifiMutex.acquire("D3200-AAAA")
            assertTrue(leaseA != null)
            beanA.onWifiFinished = {
                val l = leaseA
                leaseA = null
                if (l != null) BeanWifiMutex.release("D3200-AAAA", lease = l)
            }
            val syncA = wifiSync(beanA, dir)
            syncA.wifiStep = mapOf("step" to "asked")
            beanA.wifiAsk = true
            repeat(10) { beanA.script += {} }
            // Session runs wifiOn(), sees no backlog, ends with step="done" -> wifiFinished() releases mutex
            assertThrows(IOException::class.java) { syncA.session(wt0 - 3_600_000, "") }
            assertEquals("done", syncA.wifiStep?.get("step"))
            assertNull("mutex released on early no-backlog finish", BeanWifiMutex.holder())
            val leaseB = BeanWifiMutex.acquire("D3200-BBBB")
            assertTrue("second bean acquires mutex after first bean finishes early", leaseB != null)
            assertEquals("D3200-BBBB", BeanWifiMutex.holder())
        } finally {
            BeanWifiMutex.reset()
        }
    }

    private fun packets(f: File): List<ByteArray> {
        val b = f.readBytes(); val out = mutableListOf<ByteArray>(); var cur = ByteArrayOutputStream(); var p = 0
        while (p < b.size) {
            assertEquals("OggS", String(b, p, 4))
            val n = b[p + 26].toInt() and 255
            var body = p + 27 + n
            for (i in 0 until n) {
                val l = b[p + 27 + i].toInt() and 255
                cur.write(b, body, l); body += l
                if (l < 255) { out += cur.toByteArray(); cur = ByteArrayOutputStream() }
            }
            p = body
        }
        return out
    }
}

/** A bean as the protocol has it, scripted, for BeanSync: it answers the five commands and the start (`startable`: it
 *  records in a new file, else it only echoes it), wraps file keys in the session key of each connection and encrypts each
 *  unit as a bean does; `onTransfer` says what a 1A/07 starts and `script` what happens when the phone waits a second
 *  or more and nothing is on its way (out of script: the link goes). */
class FakeBean(var now: Long) : BeanSync.Io {
    private val keys = Bean.keys()
    private var session = ByteArray(0)
    private val rnd = java.util.Random(1)
    private val out = ArrayDeque<Pair<ByteArray, Long>>()  // notifications, and the ms before each
    private val fileKeys = mutableMapOf<Long, Pair<ByteArray, ByteArray>>()
    var recording = false
    var open = 0L
    val listed = linkedMapOf<Long, Long>()
    val sent = mutableListOf<ByteArray>()
    val sentAt = mutableListOf<Long>()
    var completedAt = -1L  // when the last 1A/0A came
    val queued get() = out.size  // notifications not taken yet
    val transfers = mutableListOf<Triple<Long, Long, Boolean>>()
    var onTransfer: (Long, Long, Boolean) -> Unit = { _, _, _ -> }
    val script = ArrayDeque<() -> Unit>()
    val logs = mutableListOf<Pair<String, String>>()
    val logFields = mutableListOf<Map<String, Any?>>()  // each log's fields, as `logs`
    var watched = false  // the live page is open (Io.watched)
    var held: Long? = null
    val holds = mutableListOf<Long?>()
    val ends = mutableListOf<Long>()
    var refused = emptySet<Long>()
    val deleted = mutableListOf<Long>()  // each 1A/10 asked
    var refuseDelete = emptySet<Long>()
    var confirmed: () -> Set<Long> = { emptySet() }  // what the phone may delete (BeanSync.deletable)
    var startable = false
    var starts = 0  // each 18/82 asked
    var onSend: (Int) -> Unit = {}  // after the bean's answer to each command
    var hotspot: () -> Boolean = { false }  // BeanSync.hotspot: 1A/05 and 1A/02 only while it is set
    var stopping: () -> Boolean = { false }  // BeanSync.stopping: 18/82 00 only on explicit request
    var pausing: () -> Boolean = { false }  // BeanSync.pausing: 18/82 02 only while the person's pause goes
    var onReady: (() -> Unit)? = null
    var pauseKept = 0L  // prefs pause:<tag> (Io.pauseKeep)
    var stopEchoOnly = false
    var pauseLost = false  // 18/82 02 gets no answer
    var battery: Byte = 7  // 80% (Bean.pct)
    var wifiAsk = false  // the device page's button (Io.wifiAsked)
    var onJoin: () -> Unit = {}
    var onWifi = false  // joined (wifiJoin) and not left yet
    var dropOnWifi = false
    var dropOnWifiOff = 0
    var heatNow: Map<String, Any?> = emptyMap()  // Io.heat()'s
    override fun heat() = heatNow
    var dropOnList = false
    val wifiIgnore = mutableMapOf<Long, Int>()  // 1A/07s over Wi-Fi left unanswered: so many
    var joinFails: Exception? = null  // what wifiJoin throws: the person cancelling the system's dialog, no answer
    val joins = mutableListOf<Triple<String, String, ByteArray>>()
    var phoneWifi: () -> Boolean = { true }
    override fun wifiAsked() = wifiAsk.also { wifiAsk = false }
    override fun wifiOn() = phoneWifi()
    override fun pauseKeep(until: Long) { pauseKept = until }
    override fun pauseKept() = pauseKept
    var kept = false to 0L  // the prefs (wifiOpen:, wifiAt:): kept across a BeanSync made anew
    override fun wifiKeep(open: Boolean, fastAt: Long) { kept = open to fastAt }
    override fun wifiKept() = kept
    var config = BeanHotspotConfig()
    override fun hotspotConfig() = config
    val joinTimeouts = mutableListOf<Long>()
    override fun wifiJoin(ssid: String, password: String, endpoint: ByteArray, timeoutMs: Long) {
        joinTimeouts += timeoutMs
        joins += Triple(ssid, password, endpoint)
        onJoin()
        joinFails?.let { throw it }
        onWifi = true
    }
    override fun wifiLeave() { onWifi = false }
    var onWifiFinished: () -> Unit = {}
    override fun wifiFinished() = onWifiFinished()
    var reconnected = 0  // wifiReconnect()'s calls
    var reconnectFails = false  // none comes up
    override fun wifiReconnect() {
        reconnected++
        if (reconnectFails) throw java.io.IOException("no answer in 5 s")
        out.clear()  // what the old socket had on its way never comes
    }

    fun sentOf(cmd: Int) = sent.last { (it[5].toInt() and 255) shl 8 or (it[6].toInt() and 255) == cmd }.let { it.copyOfRange(9, it.size - 1) }

    override fun send(frame: ByteArray) {
        assertTrue("only the five commands, a delete of a confirmed file, the start and the hotspot while asked for reach the bean",
            Bean.allowed(frame, confirmed(), hotspot(), onWifi, stopping(), pausing()))
        if (frame[5] == 0x1A.toByte() && frame[6] == 0x0A.toByte()) assertTrue("1A/0A answered over Wi-Fi only", onWifi)
        sent += frame; sentAt += now
        val p = frame.copyOfRange(9, frame.size - 1)
        when ((frame[5].toInt() and 255) shl 8 or (frame[6].toInt() and 255)) {
            0x2E01 -> {  // a new connection: nothing of the one before is on its way
                out.clear()
                val s = Bean.shared(keys, Bean.point(p, keys.public as ECPublicKey))
                session = Bean.hkdf(s)
                push(0x2E01, Bean.pub(keys.public as ECPublicKey) + s)
            }
            0x0101 -> push(0x0101, info())
            0x01A6 -> push(0x01A6, ByteArray(0))
            0x1A0E -> if (dropOnList) script.addFirst { throw IOException("gone while listing") }  // BLE goes before the answer
                else push(0x1A0E, if (Bean.u16(p, 0) > 0) Bean.u16le(0) + Bean.le32(open) + ByteArray(4)
                else listed.entries.fold(Bean.u16le(listed.size)) { acc, (id, ms) -> acc + Bean.le32(id) + Bean.le32(ms) } + Bean.le32(open) + ByteArray(4))
            0x1A10 -> Bean.u32(p, 0).let {
                deleted += it
                if (it in refuseDelete) push(0x1A10, ByteArray(0), status = 2) else { listed.remove(it); push(0x1A10, ByteArray(0)) }
            }
            0x1882 -> if (pauseLost && p[0] == 2.toByte()) Unit else {  // as the owner's bean (10-25): the command echoed (01 9c) whatever it does, the new file 850 ms on
                starts++
                push(0x1882, byteArrayOf(p[0], frame.last()))
                if (p[0] == 0.toByte() && !stopEchoOnly) { recording = false; open = 0; push(0x1882, byteArrayOf(0)) }  // the debug interface's stop
                else if (startable) { recording = true; open = now / 1000; rotation(open, wait = 850) }
            }
            0x1A05 -> if (dropOnWifi) script.addFirst { throw IOException("dropped for the hotspot") }  // BLE goes before the answer
                else push(0x1A05, byteArrayOf(1, 0x2B, 0xA8.toByte(), 0xC0.toByte(), 0xBB.toByte(), 1))  // 192.168.43.1:443 (ws/soundcore's capture)
            0x1A02 -> if (dropOnWifiOff > 0) { dropOnWifiOff--; script.addFirst { throw IOException("gone before 1A/02's answer") } }
                else push(0x1A02, ByteArray(0))
            0x1A07 -> {
                assertEquals("1A/07 over Wi-Fi has no realtime flag, over BLE it has", onWifi, p.size == 8)
                val t = Triple(Bean.u32(p, 4), Bean.u32(p, 0) / Bean.UNIT, p.getOrNull(8) == 1.toByte())
                transfers += t
                val ignore = wifiIgnore[t.first] ?: 0
                if (onWifi && ignore > 0) wifiIgnore[t.first] = ignore - 1  // the bean leaving a request unanswered
                else onTransfer(t.first, t.second, t.third)
            }
        }
        onSend((frame[5].toInt() and 255) shl 8 or (frame[6].toInt() and 255))
    }

    override fun receive(ms: Long): ByteArray? {
        if (out.isEmpty() && ms < 1000) { now += ms; return null }  // the pause between transfers: not a script step
        if (out.isEmpty()) (script.removeFirstOrNull() ?: throw IOException("out of script"))()
        val (b, wait) = out.removeFirstOrNull() ?: run { now += ms; return null }
        now += wait
        if (b[0] == 0x09.toByte() && b[5] == 0x1A.toByte() && b[6] == 0x0A.toByte()) completedAt = now
        return b
    }

    override fun now() = now
    override fun monotonicNow() = now
    var slice = 50  // live units a piece (the app's slice)
    override fun liveUnits() = slice
    override fun log(kind: String, text: String, level: String?, fields: Map<String, Any?>, at: Long?) { logs += kind to text; logFields += fields }
    override fun watched() = watched
    val reports = mutableListOf<Map<String, Any?>>()
    override fun report(hw: Map<String, Any?>) { reports += hw.toMap(); onReady?.invoke(); onReady = null }
    override fun hold(at: Long?) { holds += at; held = at }
    override fun held() = held
    val liveFroms = mutableListOf<Long>()
    override fun liveFrom(at: Long) { liveFroms += at }
    override fun end(at: Long) { ends += at }
    override fun piece() {}
    override fun refused() = refused
    var cover: (Long, Long) -> Pair<Long, List<LongArray>>? = { _, _ -> null }  // GET /api/coverage's answer
    val coverAsks = mutableListOf<Pair<Long, Long>>()
    override fun coverage(since: Long, until: Long): Pair<Long, List<LongArray>>? {
        coverAsks += since to until; return if (until - since <= 31 * 86_400_000L) cover(since, until) else null  // the server: a 400 past 31 days
    }
    var holdCover = false  // detach()'s work kept in coverWork until run (a slow server), else run at once
    val coverWork = mutableListOf<() -> Unit>()
    override fun detach(work: () -> Unit) { if (holdCover) coverWork += work else work() }

    fun info() = ByteArray(57).also { b ->
        b[0] = 1; b[1] = battery; b[38] = 5
        "01.00".toByteArray().copyInto(b, 3); "fake000000000001".toByteArray().copyInto(b, 8)
        Bean.le32(30_000_000).copyInto(b, 24); Bean.le32(20_000_000).copyInto(b, 28)
        byteArrayOf(2, 0, 0, 0, 0x0A, 0x0B).copyInto(b, 39)
        b[50] = if (recording) 1 else 0
    }

    /** A frame from the bean (status 1: done), in notifications of up to 200 B. */
    /** Bytes as they are, a frame's start without its rest: a socket that stopped mid-frame. */
    fun raw(b: ByteArray) { out += b to 0L }
    /** What `send` queues, in one read (a message of several frames: BeanSync parses all of them at once), as late */
    fun together(send: () -> Unit) {
        val n = out.size
        send()
        val m = out.drop(n)
        repeat(m.size) { out.removeLast() }
        out += m.fold(ByteArray(0)) { acc, p -> acc + p.first } to m.sumOf { it.second }
    }
    fun push(cmd: Int, payload: ByteArray, wait: Long = 0, status: Int = 1) {
        val n = payload.size + 10
        val f = byteArrayOf(0x09, 0xFF.toByte(), 0, 0, status.toByte(), (cmd shr 8).toByte(), cmd.toByte(), n.toByte(), (n shr 8).toByte()) + payload
        val whole = f + f.sum().toByte()
        for ((i, c) in whole.toList().chunked(200).withIndex()) out += c.toByteArray() to if (i == 0) wait else 0L
    }

    fun header(file: Long, size: Long, code: Int = 0) {
        // a new nonce each answer, as a bean may
        val (k, n) = ((fileKeys[file]?.first ?: ByteArray(32).also(rnd::nextBytes)) to ByteArray(16).also(rnd::nextBytes)).also { fileKeys[file] = it }
        val sn = ByteArray(16).also(rnd::nextBytes)
        push(0x1A07, Bean.le32(file) + Bean.le32(size) + n + Bean.ctr(session, sn, "soundcored3200".toByteArray() + k) + sn + byteArrayOf(code.toByte()))
    }

    /** Units three to a frame, `ms` each; the audio says its file and seq. */
    fun units(file: Long, seqs: List<Long>, last: Long = -1, marks: Set<Long> = emptySet(), wait: Long = 0, ms: Long = 20) {
        val (k, n) = fileKeys[file]!!
        for ((i, c) in seqs.chunked(3).withIndex()) push(0x1A08, c.fold(ByteArray(0)) { acc, s ->
            val flags = (if (s == last) 4 else if (s == 0L) 2 else 0) or (if (s in marks) 1 else 0)
            acc + Bean.le32(s) + byteArrayOf(flags.toByte()) + Bean.ctr(k, Bean.iv(n, s), audio(file, s)) + byteArrayOf(0)
        }, ms * c.size + if (i == 0) wait else 0)
    }

    /** The file being recorded as the bean answers a 1A/07 for it (the 10-27 probe): realtime=1 from the
     *  unit it is at, whatever the offset; realtime=0 from the offset, at 2.5× real time while behind, then on as it
     *  records; never an end. A closed file asked for meanwhile: the open file from 0 (10-26). `openAt`: its unit 0. */
    var openAt = 0L
    private var next = 0L    // its next unit on the way
    private var nextAt = 0L  // when the last went
    var unitUs = 20_000L  // how long a unit takes the bean to record by the phone's clock (#233: up to 20.015 ms)
    fun answer(file: Long, from: Long, realtime: Boolean) {
        header(open, 0xFFFFFFFFL)
        next = if (file != open) 0 else if (realtime) (now - openAt) * 1000 / unitUs else from
        nextAt = now
    }
    /** `n` more of those units, three to a frame. */
    fun more(n: Int) {
        nextAt = maxOf(nextAt, now)
        for (c in (next until next + n).chunked(3)) {
            val at = maxOf(nextAt + 8L * c.size, openAt + (c.last() + 1) * unitUs / 1000)
            units(open, c, wait = at - nextAt, ms = 0)
            nextAt = at
        }
        next += n
    }

    fun complete(file: Long) = push(0x1A0A, byteArrayOf(0) + Bean.le32(0) + Bean.le32(file))
    fun rotation(file: Long, wait: Long = 0) = push(0x1A06, Bean.le32(file) + byteArrayOf(0), wait)
    private fun audio(file: Long, seq: Long) = ByteArray(160).also { ByteBuffer.wrap(it).put(0xBC.toByte()).putInt(seq.toInt()).put((file % 251).toByte()) }
}
