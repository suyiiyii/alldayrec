package com.suyiiyii.live_record

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import org.json.JSONObject

/** The record stream as the phone takes it: mirror (LIVE with holes READ again), pieces dated by the nearest 'T',
 *  frames held for a boot without one, closed files finished and deletable once their pieces are uploaded. */
class StoreTest {
    @get:Rule val folder = TemporaryFolder()  // deleted after each test, failed or not
    private val fixture = JSONObject(javaClass.getResource("/record-stream.json")!!.readText())
    private fun hex(s: String) = s.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    private fun frames(file: File): Long {
        val b = file.readBytes()
        val last = String(b, Charsets.ISO_8859_1).lastIndexOf("OggS")
        return ByteBuffer.wrap(b).order(ByteOrder.LITTLE_ENDIAN).getLong(last + 6) / 480
    }

    @Test fun sharedArchive() {
        val v = fixture.getJSONObject("archive")
        val files = v.getJSONArray("files")
        val m = Mirror(tmp()); val out = tmp(); val undated = tmp()
        val sizes = mutableMapOf<Long, Long>()
        for (i in 0 until files.length()) {
            val f = files.getJSONObject(i)
            val bytes = hex(f.getString("hex"))
            m.put(f.getLong("file"), 0, bytes)
            sizes[f.getLong("file")] = bytes.size.toLong()
        }
        m.listed(sizes, 4L shl 16)
        m.pieces(out, undated, "X", 15, 4)
        val runs = v.getJSONArray("runs")
        for (i in 0 until runs.length()) {
            val r = runs.getJSONArray(i)
            val file = if (r.isNull(0)) undated.listFiles()!!.single() else File(out, "${r.getLong(0)}@X.ogg")
            assertEquals(r.getLong(1), frames(file))
        }
        assertEquals(runs.length() - 1, out.listFiles()!!.size)
    }
    /** A board's frame clock ~74 ppm fast: the boot's rate learned from its 'T' pairs (late, another boot's, too
     *  close ones left out), its closed file's run dated by it; too few pairs: 10 ms a frame. */
    @Test fun sharedRate() {
        val v = fixture.getJSONObject("rate")
        val cases = v.getJSONArray("cases")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val syncs = c.getJSONArray("syncs")
            val ts = (0 until syncs.length()).map { syncs.getJSONArray(it) }
                .map { longArrayOf(it.getLong(0), it.getLong(1)) }
            assertEquals(c.getString("what"), c.getDouble("rate"), Store.bootRate(ts), 1e-12)
            val at = c.getJSONArray("at")
            for (j in 0 until at.length()) {
                val q = at.getJSONArray(j)
                assertEquals(c.getString("what"), q.getLong(1), Store.at(ts, q.getLong(0)))
            }
        }
        val f = v.getLong("file"); val b = hex(v.getString("hex"))
        val m = Mirror(tmp()); val out = tmp()
        m.put(f, 0, b)
        m.listed(mapOf(f to b.size.toLong()), 6L shl 16)
        val runs = v.getJSONArray("runs")
        assertEquals(runs.getJSONArray(0).getLong(0), m.nextStart(f))
        assertEquals(1, m.pieces(out, tmp(), "X", 15, 6))
        assertEquals((0 until runs.length()).map { "${runs.getJSONArray(it).getLong(0)}@X.ogg" }, names(out))
        // a board 92 ppm fast, 8 days into one boot: still this boot at its rate (at 10 ms a frame 64 s off)
        val ru = v.getJSONObject("reuse"); val rf = ru.getLong("file"); val rc = ru.getJSONArray("cases")
        for (i in 0 until rc.length()) {
            val c = rc.getJSONObject(i)
            val r = Mirror(tmp())
            r.put(rf, 0, hex(ru.getString("hex")))
            val got = r.reused(rf shr 16, c.getLong("frame"), c.getLong("at"), tmp(), tmp(), "X")
            assertEquals(c.getString("what"), c.getBoolean("reused"), got)
        }
    }

    private fun pieceNames(v: JSONObject, count: Int) = (0 until count).map {
        "${v.getJSONArray("pieces").getJSONArray(it).getLong(0)}@LR-P1-BDAE.ogg"
    }

    @Test fun sharedReuseBoundaries() {
        val v = fixture.getJSONObject("reuse")
        val cases = v.getJSONArray("cases")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val m = Mirror(tmp())
            val f = v.getLong("file")
            m.put(f, 0, hex(v.getString("hex")))
            assertEquals(c.getBoolean("reused"), m.reused(f shr 16, c.getLong("frame"),
                c.getLong("at"), tmp(), tmp(), "X"))
        }
    }
    private fun le(n: Int, fill: ByteBuffer.() -> Unit) = ByteBuffer.allocate(n).order(ByteOrder.LITTLE_ENDIAN).apply(fill).array()
    private fun a(first: Int, n: Int) = le(6) { put('A'.code.toByte()); put(n.toByte()); putInt(first) } +
        (0 until n).flatMap { listOf<Byte>(2, it.toByte(), it.toByte()) }.toByteArray()
    private fun t(frame: Int, epoch: Long) = le(13) { put('T'.code.toByte()); putInt(frame); putLong(epoch) }
    private fun tmp() = folder.newFolder()
    private fun names(out: File) = out.list()!!.filter { it.endsWith(".ogg") }.sortedBy { it.substringBefore("@").toLong() }

    @Test fun mirror() {
        val dir = tmp(); val out = tmp(); val undated = tmp()
        val v = fixture.getJSONObject("mirror")
        val f = v.getLong("file")
        val stream = hex(v.getString("hex"))
        val m = Mirror(dir)
        val deliveries = v.getJSONArray("deliveries")
        for (i in 0 until deliveries.length()) {
            val d = deliveries.getJSONObject(i)
            val hole = if (d.isNull("hole")) null else d.getLong("hole")
            assertEquals(hole, m.put(f, d.getLong("start"), stream.copyOfRange(d.getInt("start"), d.getInt("end"))))
        }
        assertEquals(stream.size.toLong(), m.have(f))
        m.listed(mapOf(f to 80L), f)

        // the open file: pieces of >= 15 frames at record ends, a gap ends one, the last frames wait
        assertEquals(2, m.pieces(out, undated, "LR-P1-BDAE", 15, 1))
        assertEquals(pieceNames(v, 2), names(out))

        // the stream moved on (the board rebooted: boot 2): this file is closed and whole, its last frames go too
        val g = 2L shl 16
        assertNull(m.put(g, 0, a(0, 5)))  // boot 2, no 'T' yet: waits
        m.listed(mapOf(f to stream.size.toLong(), g to 21L), g)
        assertEquals(1, m.pieces(out, undated, "LR-P1-BDAE", 15, 2))
        assertEquals(pieceNames(v, 3).last(), names(out).last())
        assertEquals(emptyList<Long>(), m.done(out))  // pieces not uploaded yet
        val entries = mapOf(f to stream.size.toLong(), g to 21L)
        val queued = out.listFiles()!!.sumOf { it.length() }
        assertEquals(3 to queued, m.pending(entries, f, out, "LR-P1-BDAE"))
        assertEquals(4 to queued + 21L, m.pending(entries, null, out, "LR-P1-BDAE"))
        out.listFiles()!!.forEach { it.delete() }   // the uploader took them
        assertEquals(listOf(f), m.done(out))

        // state survives a restart; boot 2 gets its 'T' later in the stream and its frames go then
        val m2 = Mirror(dir)
        assertEquals(listOf(f), m2.done(out))
        assertNull(m2.put(g, 21, t(5, 2_000_000)))
        assertEquals(0, m2.pieces(out, undated, "LR-P1-BDAE", 15, 2))  // 5 frames of the open file: wait for more
        assertNull(m2.put(g, 34, a(5, 10)))
        assertEquals(1, m2.pieces(out, undated, "LR-P1-BDAE", 15, 2))
        assertEquals(listOf("1999950@LR-P1-BDAE.ogg"), names(out))
        m2.drop(f)
        assertEquals(0L, m2.have(f))
    }

    @Test fun rewindAndFormatKeepQueuedAudio() {
        val dir = tmp(); val out = tmp(); val undated = tmp()
        val f = 1L shl 16; val open = f + 1
        val audio = t(0, 1000000) + a(0, 10)
        val size = audio.size.toLong()
        val m = Mirror(dir)
        m.listed(mapOf(f to size, open to size), open)
        m.put(f, 0, audio)
        assertEquals(1, m.pieces(out, undated, "LR", 15, 1))
        assertTrue(m.files.getValue(f).finished)
        m.files.getValue(f).unsure = true
        assertFalse(m.rewind(open))
        assertTrue(m.rewind(f))
        assertEquals(0L, m.have(f))
        assertTrue(Mirror(dir).missing().contains(f to 0L))
        val fresh = m.files.getValue(f)
        assertTrue(!fresh.finished && !fresh.unsure && fresh.cut == 0L && fresh.pieces.isEmpty())
        assertEquals(1, names(out).size)
        out.listFiles()!!.forEach { it.delete() } // simulate upload
        m.put(f, 0, audio)
        assertEquals(1, m.pieces(out, undated, "LR", 15, 1))
        val queued = out.listFiles()!!.single()
        val bytes = queued.readBytes()
        m.drop(f)
        assertFalse(Mirror(dir).files.containsKey(f))
        assertTrue(m.files.containsKey(open))
        m.put(open, 0, audio)
        m.formatted()
        val next = Mirror(dir)
        assertTrue(next.files.isEmpty())
        assertEquals(0L, next.have(open))
        assertArrayEquals(bytes, queued.readBytes())
        next.listed(mapOf(open to size), open + 1)
        next.put(open, 0, t(0, 2000000) + a(0, 10))
        assertEquals(1, next.pieces(out, undated, "LR", 15, 1))
        assertEquals(listOf("1000000", "2000000"), names(out).map { it.substringBefore('@') })
    }

    /** The hold goes once the backlog is all up: the last READ's bytes cut into pieces first, and all of it up to
     *  where LIVE began, not to the hold a minute before (10-08: let go 1-3 s early, the backlog's last minute queued). */
    @Test fun backlogUp() {
        val dir = tmp(); val out = tmp(); val undated = tmp()
        val f = 1L shl 16; val g = 1L shl 16 or 1  // the backlog file, and the one LIVE goes on in
        val backlog = t(0, 1_000_000) + a(0, 10) + a(10, 10)  // 200 ms from 1_000_000
        val m = Mirror(dir)
        m.listed(mapOf(f to backlog.size.toLong()), g)
        assertNull(m.put(f, 0, backlog))  // READ to its end
        val live = 1_000_200L; val hold = live - 60_000  // holdAhead
        assertTrue("its bytes not cut yet: up, so cut first", m.up(out, live))
        assertEquals(1, m.pieces(out, undated, "LR-P3-BDAE", 15, 1))
        assertFalse("its piece is queued, after the hold, before LIVE began", m.up(out, live))
        assertTrue("up to the hold only: it would go now", m.up(out, hold))
        out.listFiles()!!.forEach { it.delete() }  // the uploader took it
        assertTrue(m.up(out, live))
    }

    /** A boot number counted before. 10-10's boot 1: file 3 uploaded, file 4 cut but for its last frames; boot 1
     *  again on 10-13 (the card's count read as 0), at frame 1000. The mirror's boot 1, read back from its state.txt,
     *  is that earlier boot's: file 4's last frames go up by 10-10's 'T', both files and the 'T' go, and today's file 3
     *  (the same name) is taken from 0 and dated by today's 'T', not 10-10's. */
    @Test fun bootReused() {
        val dir = tmp(); val out = tmp(); val undated = tmp()
        val old = 1_791_000_000_000L; val now = old + 3 * 86_400_000
        val f3 = 1L shl 16 or 3; val f4 = 1L shl 16 or 4
        val m0 = Mirror(dir)
        m0.put(f3, 0, t(7_000_000, old) + a(7_000_000, 10))
        m0.put(f4, 0, a(7_000_010, 10) + a(7_000_020, 10) + a(7_000_030, 5))
        m0.listed(mapOf(f3 to 49L, f4 to 108L), f4)
        assertEquals(2, m0.pieces(out, undated, "X", 15, 1))  // 10-10's pieces
        out.listFiles()!!.forEach { it.delete() }  // uploaded
        assertEquals(listOf(f3), m0.done(out))
        val m = Mirror(dir)  // the state as the app left it
        assertTrue("boot 1 again: an earlier boot's", m.reused(1, 1000, now, out, undated, "X"))
        assertEquals(listOf("${old + 300}@X.ogg"), names(out))  // file 4's last frames, dated by 10-10's 'T'
        assertEquals(listOf(0L, 0L, 0L), listOf(m.files.size.toLong(), m.have(f3), m.have(f4)))  // boot 1's files gone
        assertEquals(emptyList<Long>(), m.done(out))  // nothing of the card's to delete
        out.listFiles()!!.forEach { it.delete() }
        val today = t(900, now - 1000) + a(1000, 10) + a(1010, 10)
        assertNull(m.put(f3, 0, today))  // today's file 3 from offset 0
        assertEquals(today.size.toLong(), m.have(f3))  // taken, not passed over as bytes the mirror had
        m.listed(mapOf(f3 to today.size.toLong()), f3)
        assertEquals(1, m.pieces(out, undated, "X", 15, 1))
        assertEquals(listOf("$now@X.ogg"), names(out))  // dated by today's 'T'
        // the same boot later: its start 30 s off the 'T' it wrote (lost frames, drift) is still it
        assertFalse(Mirror(dir).reused(1, 7000, now + 90_000, out, undated, "X"))
        assertEquals(today.size.toLong(), Mirror(dir).have(f3))

        // a boot that began within the margin of the last one (10-13 11:18 and 11:24 were both boot 1): its frames are behind
        val n = Mirror(tmp()); val g = 7L shl 16
        n.put(g, 0, t(5000, old + 50_000) + a(5000, 10))
        assertTrue("frames went back", n.reused(7, 3000, old + 55_000 + 30_000, out, undated, "X"))
        // the same boot, the link gone before the READ reached its 'T' (older firmware: the 'T' at the end of a
        // file recorded for hours): the mirror has its frames and no 'T'. Reconnected, they stay, and are dated once it comes
        val u = Mirror(tmp()); val offline = a(0, 10) + a(10, 10)
        u.put(g, 0, offline)
        assertFalse("no 'T' yet: this boot's", u.reused(7, 360_000, now, out, undated, "X"))
        assertEquals(offline.size.toLong(), u.have(g))  // its frames kept
        u.put(g, offline.size.toLong(), t(359_000, now - 10_000))
        assertFalse("its 'T' agrees", u.reused(7, 360_100, now + 1000, out, undated, "X"))
        assertFalse("boot 0: no count to reuse", u.reused(0, 100, now, out, undated, "X"))
    }

    /** What is said now sent ahead of a backlog still on the card: where its first piece starts, before it is made. */
    @Test fun nextStart() {
        val dir = tmp(); val out = tmp(); val undated = tmp()
        val m = Mirror(dir)
        val old = 1L shl 16 or 1; val open = 1L shl 16 or 2  // a closed file not read yet; the one the stream goes on in
        m.listed(mapOf(old to 72L, open to 85L), open)
        assertNull(m.nextStart(open))  // nothing of the open file yet
        m.put(open, 0, t(100, 5_000_000) + a(100, 10) + a(110, 10))
        assertEquals(5_000_000L, m.nextStart(open))  // its first frame, by its 'T'
        assertEquals(1, m.pieces(out, undated, "X", 15, 1))
        assertEquals(listOf("5000000@X.ogg"), names(out))  // starts where nextStart said
        assertNull(m.nextStart(open))  // all of it in pieces
        m.put(old, 0, a(80, 10) + a(90, 10))  // the backlog, read off the card afterwards
        assertNull(m.nextStart(open))  // older files are not ahead
        assertEquals(4_999_800L, m.nextStart(old))  // dated by the same boot's 'T'
        assertEquals(1, m.pieces(out, undated, "X", 15, 1))
        assertEquals(listOf("4999800@X.ogg", "5000000@X.ogg"), names(out))  // older than what went ahead
    }

    /** A piece appends one line to the state instead of writing all of it again (at 1 s pieces that grew with
     *  every piece of the open file); a restart reads the lines back, finds the 'T' again and goes on where it was. */
    @Test fun stateAppended() {
        val dir = tmp(); val out = tmp(); val undated = tmp()
        val f = 1L shl 16 or 1; val state = File(dir, "state.txt")
        fun key() = Files.readAttributes(state.toPath(), java.nio.file.attribute.BasicFileAttributes::class.java).fileKey()
        val m = Mirror(dir)
        var off = t(0, 1_000_000).size.toLong()
        m.put(f, 0, t(0, 1_000_000))
        m.listed(mapOf(f to off), f)  // as LIST leaves it
        val key = key(); val size = state.length()
        for (s in 0 until 60) {  // a minute in 1 s pieces (the foreground slice), one pieces() a second
            for (i in 0 until 10) { val r = a(s * 100 + i * 10, 10); m.put(f, off, r); off += r.size }
            assertEquals(1, m.pieces(out, undated, "LR-P1-BDAE", 100, 1))
        }
        assertEquals(key, key())  // appended to, never replaced
        assertEquals(true, (state.length() - size) / 60 < 40)  // a line a piece
        val m2 = Mirror(dir)
        assertEquals(m.files[f]!!.cut, m2.files[f]!!.cut)
        assertEquals(m.files[f]!!.pieces, m2.files[f]!!.pieces)
        assertEquals(0, m2.pieces(out, undated, "LR-P1-BDAE", 100, 1))  // nothing made again
        for (i in 0 until 10) { val r = a(6000 + i * 10, 10); m2.put(f, off, r); off += r.size }
        assertEquals(1, m2.pieces(out, undated, "LR-P1-BDAE", 100, 1))
        assertEquals(61, names(out).size)
        assertEquals("1060000@LR-P1-BDAE.ogg", names(out).last())  // dated by the 'T' scanned again
        m2.listed(mapOf(f to off), f)  // the next whole save folds the lines in
        assertEquals(false, state.readText().contains("\nC "))
        assertEquals(61, Mirror(dir).files[f]!!.pieces.size)
    }

    @Test fun undated() {
        val dir = tmp(); val out = tmp(); val undated = tmp()
        val m = Mirror(dir)
        val f = 4L shl 16  // boot 4 lost power before any phone came: no 'T', and boot 5 runs now
        m.put(f, 0, a(0, 10) + a(20, 3))  // two runs (frames 10..19 lost): one undated file
        m.listed(mapOf(f to 51L, (5L shl 16) to 0L, (3L shl 16) to 0L), 5L shl 16)  // boot 3's file: listed, empty
        assertEquals(0, m.pieces(out, undated, "LR-X1-567E", 500, 5))
        assertEquals(1, undated.list()!!.size)
        assertEquals(listOf(3L shl 16, f), m.done(out))  // the empty file too: nothing in it, nothing to wait for
    }

    @Test fun fullList() {
        val m = Mirror(tmp())
        val old = 6L shl 16; val open = 7L shl 16 or 2
        m.put(old, 0, a(0, 10))
        // 64 other files: a full LIST, which may have left out `old` and the open file: neither is closed
        m.listed((0L until 64L).associate { (1L shl 16 or it) to 0L }, open)
        assertEquals(false, m.files[old]!!.closed)
        assertEquals(false, m.files[open]!!.closed)
        m.listed(mapOf(open to 0L), open)  // a short LIST: `old` is gone from the card
        assertEquals(true, m.files[old]!!.closed)
    }

    /** READs of a closed file that send nothing (Ble's stalls): noMore() takes what the mirror has, but the card may
     *  still hold the rest: no DELETE until a LIST says its size again; that LIST sends the READ on to the end. */
    @Test fun noMore() {
        val out = tmp(); val undated = tmp()
        val m = Mirror(tmp())
        val f = 1L shl 16; val g = 1L shl 16 or 1  // a closed file half read; the one the stream goes on in
        val head = t(0, 1_000_000) + a(0, 10); val rest = a(10, 10); val size = (head.size + rest.size).toLong()
        m.put(f, 0, head)
        m.listed(mapOf(f to size, g to 0L), g)
        assertEquals(listOf(f to head.size.toLong()), m.missing())
        assertEquals(size, m.noMore(f))  // the fourth empty READ: cut
        assertEquals(emptyList<Pair<Long, Long>>(), m.missing())  // no more READs of it this session
        assertEquals(1, m.pieces(out, undated, "X", 15, 1))
        out.listFiles()!!.forEach { it.delete() }  // the uploader took it
        assertEquals("no LIST since the cut", emptyList<Long>(), m.done(out))
        assertEquals(listOf(Triple(f, head.size.toLong(), size)), m.listed(mapOf(f to size, g to 0L), g))  // size back
        assertEquals("the card has more", emptyList<Long>(), m.done(out))
        assertEquals(listOf(f to head.size.toLong()), m.missing())  // READ again from where the mirror ends
        assertNull(m.put(f, head.size.toLong(), rest))
        assertEquals(1, m.pieces(out, undated, "X", 15, 1))
        out.listFiles()!!.forEach { it.delete() }
        assertEquals(listOf(f), m.done(out))
    }

    /** The server's coverage (GET /api/coverage; the owner, 11-23: from the first bind on, whichever phone sent it): of
     *  a closed file of three 60 s pieces, those the server has are not written (the first dated 2 s apart by another
     *  phone, inside a longer span), and the file goes off the card once the rest is up; one that ends before the first bind is not written and
     *  the file stays on the card, after a restart too; no coverage: all written, as before; a file noMore() cut stays
     *  though the server has it all (#409); `wait`: nothing of a closed file cut; another recorder's coverage (a re-bind)
     *  judges nothing; what the server lacks some of is sent (#414's review: these were taken as had). StoreCheck's case. */
    @Test fun coverage() {
        val e = 1_000_000_000L
        val f = 1L shl 16; val g = 1L shl 16 or 1
        val body = (0 until 72).fold(t(0, e)) { acc, k -> acc + a(k * 250, 250) }  // 18,000 frames: 180 s
        fun closed(dir: File, size: Int = body.size) = Mirror(dir).apply { put(f, 0, body); listed(mapOf(f to size.toLong(), g to 0L), g) }
        val other = Coverage("X", e - 1000, listOf(longArrayOf(e - 8000, e + 66_000), longArrayOf(e + 116_000, e + 190_000)))
        run {
            val out = tmp(); val m = closed(tmp())
            assertEquals("waits for the coverage", 0, m.pieces(out, tmp(), "X", 15, 1, other, wait = true))
            assertEquals("nothing cut meanwhile", 0L, m.files[f]!!.cut)
            assertEquals("the minute the server lacks", 1, m.pieces(out, tmp(), "X", 15, 1, other))
            assertEquals(listOf("${e + 60_000}@X.ogg"), names(out))
            assertEquals(listOf(120_000L, 0L), listOf(m.had, m.before))
            out.listFiles()!!.forEach { it.delete() }
            assertEquals("the rest up: off the card", listOf(f), m.done(out))
        }
        run {
            val dir = tmp(); val out = tmp(); val m = closed(dir)
            assertEquals("after the first bind", 2, m.pieces(out, tmp(), "X", 15, 1, Coverage("X", e + 60_000, emptyList())))
            assertEquals(listOf("${e + 60_000}@X.ogg", "${e + 120_000}@X.ogg"), names(out))
            assertEquals(60_000L, m.before)
            out.listFiles()!!.forEach { it.delete() }
            assertEquals("not this account's minute: kept on the card", emptyList<Long>(), m.done(out))
            assertEquals("after a restart too", emptyList<Long>(), Mirror(dir).done(out))
        }
        run {
            val out = tmp(); val m = closed(tmp())
            assertEquals("no coverage: all of it", 3, m.pieces(out, tmp(), "X", 15, 1))
            out.listFiles()!!.forEach { it.delete() }
            assertEquals(listOf(f), m.done(out))
        }
        run {
            val out = tmp(); val m = closed(tmp(), body.size + 32)
            assertEquals((body.size + 32).toLong(), m.noMore(f))
            assertEquals("all had", 0, m.pieces(out, tmp(), "X", 15, 1, Coverage("X", 0, listOf(longArrayOf(e - 4000, e + 184_000)))))
            assertEquals("cut, not listed again: kept although the server has it", emptyList<Long>(), m.done(out))
        }
        run {
            val out = tmp(); val m = closed(tmp())
            assertEquals("recorder A's coverage, recorder B's file of the same minutes: all of it", 3,
                m.pieces(out, tmp(), "B", 15, 1, Coverage("A", e + 200_000, listOf(longArrayOf(e - 4000, e + 184_000)))))
            assertEquals("not off B's card before its pieces are up", emptyList<Long>(), m.done(out))
        }
        run {
            val out = tmp(); val m = closed(tmp())
            val some = Coverage("X", 0, (0 until 36L).map { longArrayOf(e + it * 5000, e + it * 5000 + 1100) })
            assertEquals("1.1 s of every 5 s had (22 %): all of it", 3, m.pieces(out, tmp(), "X", 15, 1, some))
            assertEquals("not off the card before its pieces are up", emptyList<Long>(), m.done(out))
        }
        fun has(spans: List<LongArray>, ms: Long = 60_000) = Coverage("X", 0, spans).has(e, e + ms)
        assertFalse("nothing of it had", has(emptyList()))
        assertFalse("3 s missing mid-way", has(listOf(longArrayOf(e - 5000, e + 28_500), longArrayOf(e + 31_500, e + 65_000))))
        assertFalse("3.5 s missing at each end", has(listOf(longArrayOf(e + 3500, e + 56_500))))
        assertFalse("0.2 s of 7 s had (3 %)", has(listOf(longArrayOf(e + 3400, e + 3600)), 7000))
        assertFalse("6.1 s of every 10 s had (61 %)", has((0 until 6L).map { longArrayOf(e + it * 10_000, e + it * 10_000 + 6100) }))
        assertFalse("1.1 s of every 5 s had (22 %)", has((0 until 12L).map { longArrayOf(e + it * 5000, e + it * 5000 + 1100) }))
        assertFalse("dated 2 s apart at a span's end: sent again", has(listOf(longArrayOf(e + 2000, e + 62_000))))
        assertTrue("inside a span, 4 s in from both ends: had", has(listOf(longArrayOf(e - 4000, e + 64_000))))
        assertTrue("dated 2 s apart inside a longer span: had", has(listOf(longArrayOf(e - 8000, e + 72_000))))
    }

    /** The cut kept over a reconnect (a new Mirror on the same dir, as each BLE session makes): that session's first
     *  LIST, cut at LIST_MAX without the file, says nothing of it. */
    @Test fun noMoreKept() {
        val dir = tmp(); val out = tmp(); val undated = tmp()
        val m = Mirror(dir)
        val f = 1L shl 16; val g = 1L shl 16 or 1
        val head = t(0, 1_000_000) + a(0, 10); val size = head.size + 32L
        m.put(f, 0, head)
        m.listed(mapOf(f to size, g to 0L), g)
        assertEquals(size, m.noMore(f))
        assertEquals(1, m.pieces(out, undated, "X", 15, 1))
        out.listFiles()!!.forEach { it.delete() }
        val m2 = Mirror(dir)
        m2.listed(mapOf(g to 0L) + (2L..Mirror.LIST_MAX).associate { (1L shl 16 or it) to 100L }, g)
        assertEquals("a full LIST without it", emptyList<Long>(), m2.done(out))
        m2.listed(mapOf(f to size, g to 0L), g)
        assertEquals(f to head.size.toLong(), m2.missing().first())  // listed again: READ the rest
    }

    /** A LIST the card failed (opendir: no files, an error) says nothing of the files it leaves out: a half-read file
     *  is still READ, not deleted. */
    @Test fun listFailed() {
        val out = tmp(); val undated = tmp()
        val m = Mirror(tmp())
        val f = 1L shl 16; val g = 1L shl 16 or 1
        val head = t(0, 1_000_000) + a(0, 10); val size = head.size + 32L
        m.put(f, 0, head)
        m.listed(mapOf(f to size, g to 0L), g)
        m.listed(emptyMap(), g, failed = true)
        assertEquals(listOf(f to head.size.toLong()), m.missing())
        m.pieces(out, undated, "X", 15, 1)
        out.listFiles()!!.forEach { it.delete() }
        assertEquals("not deleted", emptyList<Long>(), m.done(out))
    }

    @Test fun ogg() {
        val v = fixture.getJSONObject("ogg")
        val ogg = Store.oggOpus(List(v.getInt("count")) { hex(v.getString("packetHex")) })
        assertEquals(v.getInt("pages"), Regex("OggS").findAll(String(ogg, Charsets.ISO_8859_1)).count())
    }
}

/** The list names a recorder without its scan response (10-04: a recorder busy with another phone gave none). */
class NameTest {
    @Test fun name() {
        assertEquals("LR-N6-2022-ABCD", Ble.fullName(listOf("LR-N6-2022"), "AB:CD"))
        assertEquals("LR-N6-2022-ABCD", Ble.fullName(listOf("LR-N6-2022", "LR-N6-2022-ABCD"), "AB:CD"))
        val raw = Ble.rawStatus(ByteArray(59) + 1.toByte(), byteArrayOf(1, 2, 3, 4))
        assertEquals("AQ==", raw["time_extra_b64"])
        assertEquals("BA==", raw["adv_extra_b64"])
        assertTrue(Ble.formatFrame(0x12345678, false).contentEquals(byteArrayOf(9,120,86,52,18)))
        assertTrue(Ble.formatFrame(0x12345678, true).contentEquals(byteArrayOf(9,120,86,52,18,1)))
        for (op in 0..255) assertEquals(op in 48..127, Ble.allowedCommand(op, 240))
        assertFalse(Ble.allowedCommand(64, 241))
        fun field(type: Int, name: String) = byteArrayOf((name.length + 1).toByte(), type.toByte()) + name.toByteArray()
        val short = field(8, "LR-N6-2022")
        assertEquals(null, Ble.completeName(short))
        assertEquals(null, Ble.completeName(field(8, "LR-N6")))
        assertEquals("LR-N6-2022-2022", Ble.completeName(short + field(9, "LR-N6-2022-2022")))
        assertEquals(null, Ble.completeName(byteArrayOf(20, 9)))
        assertTrue(Ble.fullName("LR-N6-2022-ABCD"))
        assertFalse(Ble.fullName("LR-N6--ABCD"))
        assertFalse(Ble.fullName("LR-N6-2022-ZZZZ"))
        assertEquals("LR-X1-3F2A", Ble.fullName(listOf("LR-X1-3F2A", null), "C0:FF:EE:00:3F:2A"))  // scan response
        assertEquals("LR-X1-3F2A", Ble.fullName(listOf("LR-X1", null), "C0:FF:EE:00:3F:2A"))       // advertisement only
        assertEquals("LR-P1-1A2B", Ble.fullName(listOf(null, "LR-P1-1A2B"), "C0:FF:EE:00:1A:2B"))  // the name cache
        assertEquals(null, Ble.fullName(listOf("Omi", null), "C0:FF:EE:00:1A:2B"))
    }
}

/** Status parsing from TIME reads (features, mic gain, card state, store errno) and CTRL 0x08 ACK encoding. */
class BleStatusTest {
    private fun status(store: Int) = ByteArray(48).also { java.nio.ByteBuffer.wrap(it).order(java.nio.ByteOrder.LITTLE_ENDIAN).putShort(6, store.toShort()) }

    @Test fun ack() {
        assertEquals(false, Ble.acks(status(0)))  // older firmware: 48 bytes, no features byte
        assertEquals(false, Ble.acks(status(0) + byteArrayOf(0)))
        assertEquals(true, Ble.acks(status(0) + byteArrayOf(1)))
        assertEquals(true, Ble.acks(status(0) + byteArrayOf(3, 9)))  // more bits, more bytes later
        // the board's mic gain (firmware #358 byte 53): none in 53 bytes, int8 half dB in 54
        assertEquals(null, Ble.micGainDb(status(0) + ByteArray(5)))
        assertEquals(listOf(0.0, 6.0, -6.0, 20.0, -20.0), listOf(0, 12, -12, 40, -40).map { Ble.micGainDb(status(0) + ByteArray(5) + byteArrayOf(it.toByte())) })
        assertEquals(null, Ble.card(status(0) + byteArrayOf(1)))  // older firmware: no card state, no card_kb
        assertEquals("blank", Ble.card(status(-19) + byteArrayOf(9) + ByteArray(4)))  // ACK | card 4 << 1: no file system
        assertEquals("ok", Ble.card(status(0) + byteArrayOf(2) + ByteArray(4)))  // card 1 << 1
        assertEquals("foreign", Ble.card(status(-19) + byteArrayOf(13) + ByteArray(4)))  // ACK | card 6 << 1: GPT, a volume it cannot mount
        assertEquals(null, Ble.card(status(0) + byteArrayOf(14) + ByteArray(4)))  // card 7 << 1: a state this app does not know
        assertEquals(listOf(8, 0x02, 0x00, 0x03, 0x00, 0x10, 0x32, 0x54, 0x00),  // file 0003_0002 up to 0x543210
                     Ble.ack(0x00030002, 0x543210).map { it.toInt() and 0xff })
        assertEquals(listOf(8) + List(8) { 0xff }, Ble.ack(0xffffffffL, 0xffffffffL).map { it.toInt() and 0xff })
    }

    @Test fun storeErrno() {
        assertEquals(-16, Ble.store(status(-16)))
        assertEquals(-5, Ble.store(status(-5)))
    }

    @Test fun batteryVoltage() {
        fun u16(v: Int) = ByteBuffer.allocate(2).order(ByteOrder.LITTLE_ENDIAN).putShort(v.toShort()).array()
        val legacy55 = ByteArray(55)
        assertNull(Ble.batteryMv(legacy55))
        assertNull(Ble.rawBatteryMv(legacy55))
        assertNull(Ble.batteryMv(legacy55 + byteArrayOf(0xec.toByte())))
        assertNull(Ble.batteryMv(legacy55 + u16(0)))
        val withAvg = legacy55 + u16(1400)
        assertEquals(1400, Ble.batteryMv(withAvg))
        assertNull(Ble.rawBatteryMv(withAvg))
        val withBoth = legacy55 + u16(3820) + u16(3845)
        assertEquals(3820, Ble.batteryMv(withBoth))
        assertEquals(3845, Ble.rawBatteryMv(withBoth))
        assertNull(Ble.rawBatteryMv(legacy55 + u16(3820) + u16(0)))
    }
}
