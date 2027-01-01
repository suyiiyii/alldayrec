package com.suyiiyii.live_record

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.random.Random

/** The BLE recorder's record stream (firmware src/lr_store.h, reference client firmware/devkit/lr_sync.py): files of
 *  'A' records (consecutive 10 ms Opus frames from `first`) and 'T' records (frame `frame` was at the phone's
 *  `epochMs`), named boot << 16 | segment. A frame's wall time is its boot's nearest 'T' + the frames since at the
 *  boot's rate (Store.bootRate, ~10 ms). Plain Kotlin: the unit test runs it. */
object Store {
    const val FRAME_MS = 10L
    /** bootRate's 'T' pairs: at least 20 min apart (a TIME comes up to ~20 ms either way, ~15 ppm on a pair), rates
     *  within 300 ppm of 10 ms */
    const val RATE_MIN_FRAMES = 120_000L
    const val RATE_MAX_PPM = 300.0

    /** A boot's ms per frame on the phone's clock (lr_sync.py boot_rate): the frame clock runs off the board's 32 MHz
     *  crystal, up to ~90 ppm off. The median of its 'T' pairs' rates (each 'T' by frame and the first one
     *  RATE_MIN_FRAMES after it), 10 until 3 pairs. `ts`: (frame, epoch ms). */
    fun bootRate(ts: List<LongArray>): Double {
        val s = ts.sortedWith(compareBy<LongArray>({ it[0] }, { it[1] }))
        val r = mutableListOf<Double>()
        var j = 0
        for (a in s) {
            while (j < s.size && s[j][0] - a[0] < RATE_MIN_FRAMES) j++
            if (j == s.size) break
            val d = (s[j][1] - a[1]).toDouble() / (s[j][0] - a[0]).toDouble()
            if (Math.abs(d - FRAME_MS.toDouble()) <= FRAME_MS.toDouble() * RATE_MAX_PPM / 1e6) r += d
        }
        r.sort()
        if (r.size < 3) return FRAME_MS.toDouble()
        val m = r.size / 2
        return if (r.size % 2 == 1) r[m] else (r[m - 1] + r[m]) / 2
    }

    /** When `frame` was (lr_sync.py cur_time): the nearest 'T' + the frames since at the boot's rate, rounded half
     *  up. */
    fun at(ts: List<LongArray>, frame: Long, rate: Double = bootRate(ts)): Long {
        val near = ts.minBy { Math.abs(it[0] - frame) }
        return near[1] + Math.floor((frame - near[0]).toDouble() * rate + 0.5).toLong()
    }

    const val OLD_PIECE_FRAMES = 6000  // a file the board has closed goes up in 60 s pieces

    sealed class Rec
    class Audio(val first: Long, val frames: List<ByteArray>) : Rec()
    class Sync(val frame: Long, val epochMs: Long) : Rec()

    /** The whole records of `b` and the offset each ends at (relative to `base`); a record cut short ends the list. */
    fun scan(b: ByteArray, base: Long = 0): List<Pair<Rec, Long>> {
        val out = mutableListOf<Pair<Rec, Long>>()
        val v = ByteBuffer.wrap(b).order(ByteOrder.LITTLE_ENDIAN)
        var i = 0
        while (i < b.size) {
            if (b[i] == 'A'.code.toByte() && i + 6 <= b.size) {
                val n = b[i + 1].toInt() and 0xff
                val first = v.getInt(i + 2).toLong() and 0xffffffffL
                var j = i + 6
                val frames = ArrayList<ByteArray>(n)
                repeat(n) {
                    if (j >= b.size) return out
                    val len = b[j].toInt() and 0xff
                    if (j + 1 + len > b.size) return out
                    frames += b.copyOfRange(j + 1, j + 1 + len)
                    j += 1 + len
                }
                i = j
                out += Audio(first, frames) to base + i
            } else if (b[i] == 'T'.code.toByte() && i + 13 <= b.size) {
                out += Sync(v.getInt(i + 1).toLong() and 0xffffffffL, v.getLong(i + 5)) to base + i + 13
                i += 13
            } else return out
        }
        return out
    }

    private val CRC = IntArray(256) { i ->
        var r = i shl 24
        repeat(8) { r = if (r and 0x80000000.toInt() != 0) (r shl 1) xor 0x04c11db7 else r shl 1 }
        r
    }

    private fun page(packets: List<ByteArray>, flags: Int, granule: Long, serial: Int, seq: Int): ByteArray {
        val lacing = ByteArrayOutputStream()
        for (p in packets) {
            var n = p.size
            while (true) { lacing.write(minOf(n, 255)); if (n < 255) break; n -= 255 }
        }
        val lace = lacing.toByteArray()
        val body = packets.sumOf { it.size }
        val out = ByteBuffer.allocate(27 + lace.size + body).order(ByteOrder.LITTLE_ENDIAN)
        out.put("OggS".toByteArray()).put(0).put(flags.toByte()).putLong(granule).putInt(serial).putInt(seq).putInt(0)
            .put(lace.size.toByte()).put(lace)
        packets.forEach { out.put(it) }
        val a = out.array()
        var crc = 0
        for (b in a) crc = (crc shl 8) xor CRC[((crc ushr 24) xor (b.toInt() and 0xff)) and 0xff]
        ByteBuffer.wrap(a, 22, 4).order(ByteOrder.LITTLE_ENDIAN).putInt(crc)
        return a
    }

    /** 16 kHz Opus packets of [frameMs] each into one Ogg Opus file (RFC 7845), as web/src/lib/ogg.ts does: pre-skip 0
     *  (the encoder runs on across pieces), granule counting every frame from the piece's start. The bean's (Bean.kt):
     *  20 ms frames, stereo. */
    fun oggOpus(frames: List<ByteArray>, frameMs: Long = FRAME_MS, channels: Int = 1): ByteArray {
        val serial = Random.nextInt()
        val head = ByteBuffer.allocate(19).order(ByteOrder.LITTLE_ENDIAN)
            .put("OpusHead".toByteArray()).put(1).put(channels.toByte()).putShort(0).putInt(16000).putShort(0).put(0).array()
        val tags = "OpusTags".toByteArray() + ByteArray(8)
        val out = ByteArrayOutputStream()
        out.write(page(listOf(head), 2, 0, serial, 0))
        out.write(page(listOf(tags), 0, 0, serial, 1))
        var seq = 2
        for (i in frames.indices step 50) {
            val end = minOf(i + 50, frames.size)
            out.write(page(frames.subList(i, end), if (end == frames.size) 4 else 0, end * frameMs * 48, serial, seq++))
        }
        return out.toByteArray()
    }
}

/** The recorder's files mirrored byte for byte in `dir` (<file>.BIN, as on its card), and how far each has become Ogg
 *  pieces for the upload queue. One thread uses it (the BLE session's). State in `dir`/state.txt:
 *    F file closed size cut tscan finished piece,piece...   per file: closed (the stream goes on in another), its
 *                                  size on the card (-1: unknown), bytes turned into pieces, bytes scanned for 'T',
 *                                  all of it in pieces, the pieces written
 *    T clock frame epochMs                         the 'T' records seen; clock: the boot, or the file for boot 0 (no
 *                                                  card to count boots: each such boot has its own files)
 *    C file cut [piece]                            a piece made since (or frames passed over): appended, see cut()
 *    U file                                        cut by noMore(), no LIST since: kept on the card (done()) */
/** GET /api/coverage of a recorder (Mirror.pieces): which one, its first bind, and the spans [from, to) of its audio the
 *  server has. */
class Coverage(val device: String, val bind: Long, val spans: List<LongArray>) {
    /** The server has [a, b): it lies in one of its spans, MARGIN_MS in from both ends. At worst a piece at a span's end
     *  goes up again; one the server lacks any of is never taken as had. */
    fun has(a: Long, b: Long) = spans.any { it[0] + MARGIN_MS <= a && b <= it[1] - MARGIN_MS }
    companion object { const val MARGIN_MS = 4000L }  // in from each end of what the server has: two phones' clocks apart (1–3 s)
}

class Mirror(private val dir: File) {
    var floor = 0L
    companion object {
        const val LIST_MAX = 64
        /** How far one boot's 'T' records may disagree on when it began (epochMs - frames at the boot's rate,
         *  Store.bootRate): TIME's jitter and frames a stalled codec lost move it on. At 10 ms a frame a board 92 ppm
         *  fast passed it after 7.5 days of one boot, and its mirror was taken for another boot's. */
        const val SAME_BOOT_MS = 60_000L
    }

    class F(var closed: Boolean = false, var size: Long = -1, var cut: Long = 0, var tscan: Long = 0,
            val pieces: MutableList<String> = mutableListOf(), var finished: Boolean = false, var unsure: Boolean = false) {
        var foreign = false  // some of it recorded before the first bind (Coverage): not sent, so never deleted (done())
    }

    /** ms of closed files' audio pieces() did not write, the server having it or it being from before the first bind
     *  (the app's log of a catch-up resets them), and the files of the first */
    var had = 0L
    var before = 0L
    val served = mutableSetOf<Long>()

    val files = sortedMapOf<Long, F>()
    private val syncs = HashMap<Long, MutableList<LongArray>>()
    private val state = File(dir, "state.txt")

    init {
        dir.mkdirs()
        if (state.exists()) for (l in state.readLines()) {
            val p = l.split(' ')
            when (p[0]) {
                "F" -> files[p[1].toLong(16)] = F(p[2] == "1", p[3].toLong(), p[4].toLong(), p[5].toLong(),
                    p.getOrElse(7) { "" }.split(',').filter { it.isNotEmpty() }.toMutableList(), p[6] == "1")
                "T" -> syncs.getOrPut(p[1].toLong(16)) { mutableListOf() } += longArrayOf(p[2].toLong(), p[3].toLong())
                "U" -> files[p[1].toLong(16)]?.unsure = true
                "N" -> files[p[1].toLong(16)]?.foreign = true
                "C" -> if (p.size >= 3) files.getOrPut(p[1].toLong(16)) { F() }.apply { cut = p[2].toLong(); if (p.size > 3) pieces += p[3] }
            }
        }
    }

    private fun save() {
        val tmp = File(dir, "state.tmp")
        tmp.writeText(buildString {
            for ((f, s) in files) {
                append("F %08X %d %d %d %d %d %s\n".format(f, if (s.closed) 1 else 0, s.size, s.cut, s.tscan, if (s.finished) 1 else 0, s.pieces.joinToString(",")))
                if (s.unsure) append("U %08X\n".format(f))
                if (s.foreign) append("N %08X\n".format(f))
            }
            for ((c, ts) in syncs) for (t in ts) append("T %08X %d %d\n".format(c, t[0], t[1]))
        })
        tmp.renameTo(state)
    }

    /** A piece made (`name`) or frames passed over: one line appended, not the whole state again. save() per piece wrote
     *  every piece name of the open file each time: at 1 s pieces ~150 MB an hour, more the longer the file. The
     *  next save() folds these lines in; tscan is not in them: a restart scans again from the saved one, finding the
     *  same 'T' records. */
    private fun cut(f: Long, name: String?) {
        if (!state.exists()) return save()
        state.appendText("C %08X %d%s\n".format(f, files[f]!!.cut, name?.let { " $it" } ?: ""))
    }

    private fun bin(f: Long) = File(dir, "%08X.BIN".format(f))
    fun have(f: Long) = bin(f).length()
    private fun clock(f: Long) = if (f shr 16 == 0L) f else f shr 16

    /** Bytes of file `f` at `off` (LIVE, or READ's DATA). Returns where a hole starts when they come after one (the
     *  caller READs from there), null when taken. Bytes the mirror has already are the same: skipped. */
    fun put(f: Long, off: Long, b: ByteArray): Long? {
        val s = files.getOrPut(f) { F() }
        val h = have(f)
        if (off > h) return h
        if (off + b.size > h) FileOutputStream(bin(f), true).use { it.write(b, (h - off).toInt(), (off + b.size - h).toInt()) }
        if (s.finished && have(f) > h) s.finished = false
        return null
    }

    /** What LIST says: files on the card with their sizes, and the one the stream goes on in (kept, listed or not). A
     *  LIST gives at most LIST_MAX files (firmware list()), so only a shorter one says that a file it leaves out is no
     *  longer on the card (deleted elsewhere, another card): closed at what the mirror has. One that [failed] (the card
     *  could not be read: its files are still there) says nothing of the files it leaves out. Returns the closed files
     *  whose size it changed: (file, was, now). */
    fun listed(card: Map<Long, Long>, open: Long, failed: Boolean = false): List<Triple<Long, Long, Long>> {
        val changed = mutableListOf<Triple<Long, Long, Long>>()
        fun size(f: Long, s: F, n: Long) {
            if (s.closed && s.size >= 0 && s.size != n) changed += Triple(f, s.size, n)
            s.size = n
            s.unsure = false
        }
        for ((f, n) in card) files.getOrPut(f) { F() }.apply { size(f, this, n); closed = f != open }
        if (open >= 0) files.getOrPut(open) { F() }.closed = false
        if (!failed && card.size < LIST_MAX) for ((f, s) in files) if (f !in card && f != open) { s.closed = true; size(f, s, have(f)) }
        save()
        return changed
    }

    /** Files the stream has moved on from (a LIVE packet of `open` arrived): closed; LIST tells their size. */
    fun moved(open: Long) {
        for ((f, s) in files) if (f != open && !s.closed) s.closed = true
        save()
    }

    /** Files with bytes on the card the mirror lacks: (file, from). */
    fun missing(): List<Pair<Long, Long>> = files.filter { (f, s) -> s.size > have(f) }.map { (f, _) -> f to have(f) }

    /** A file whose card copy cannot give more (its READ ends where the mirror does): take what the mirror has. Returns
     *  the size it had when that cut it. A card that fails READs may still hold the rest: not deleted (done()) until a
     *  LIST says its size again. */
    fun noMore(f: Long): Long? {
        val s = files[f] ?: return null
        if (s.size <= have(f)) return null
        val was = s.size
        s.size = have(f)
        s.unsure = true
        save()
        return was
    }

    private fun bytes(f: Long, from: Long, max: Long = Long.MAX_VALUE): ByteArray = if (!bin(f).exists()) ByteArray(0) else RandomAccessFile(bin(f), "r").use { r ->
        r.seek(from); ByteArray(minOf(r.length() - from, max).toInt()).also { r.readFully(it) }
    }

    /** Every 'T' record the mirror has: a later file may date an earlier one. */
    private fun scanSyncs() {
        for ((f, s) in files) if (have(f) > s.tscan) {
            for ((r, end) in Store.scan(bytes(f, s.tscan), s.tscan)) {
                if (r is Store.Sync) syncs.getOrPut(clock(f)) { mutableListOf() }.let { ts -> if (ts.none { it[0] == r.frame }) ts += longArrayOf(r.frame, r.epochMs) }
                s.tscan = end
            }
        }
    }

    /** Where the next piece of the files from `f0` on will start (unix ms), as pieces() will name it; null when none of
     *  them has a dated frame yet. A phone sending these ahead of older audio still on the card says so first. */
    fun nextStart(f0: Long): Long? {
        scanSyncs()
        for ((f, s) in files.tailMap(f0)) {
            val ts = syncs[clock(f)]
            if (s.finished || ts.isNullOrEmpty()) continue
            for ((r, _) in Store.scan(bytes(f, s.cut, 8192), s.cut)) if (r is Store.Audio) {  // a record is at most 2.6 KB
                return Store.at(ts, r.first)
            }
        }
        return null
    }

    /** Turns what the mirror has into Ogg pieces in `out`, `start@tag.ogg`, `start` = the frame's boot's nearest 'T' +
     *  the frames since at the boot's rate (Store.at). Pieces end at a gap in the frames, at `liveFrames` (the open
     *  file) or 60 s (a closed one), and at the end of a closed file the mirror has whole; a file's last frames
     *  otherwise wait for more. Frames of a boot with no 'T' yet wait for one; a file of a boot that is over (`boot` is
     *  the live one) and never had one goes to `undated` once the mirror has it whole, as one Ogg of all its frames
     *  (its runs back to back: no time to put them at anyway).
     *  A closed file's piece the server has (`cover`, the owner 11-23: from the first bind on, whichever phone sent it)
     *  is not written, nor one that ends before the first bind (not this account's: the file stays on the card). Without
     *  `cover` (no answer) all are written; `wait`: the closed files wait for it.
     *  Returns the number of pieces written. */
    fun pieces(out: File, undated: File, tag: String, liveFrames: Int, boot: Int, cover: Coverage? = null, wait: Boolean = false): Int {
        scanSyncs()
        @Suppress("NAME_SHADOWING") val cover = cover?.takeIf { it.device == tag }  // another recorder's (a re-bind) never judges this one's
        var n = 0
        for ((f, s) in files) {
            if (wait && s.closed) continue
            val whole = s.closed && s.size in 0..have(f)
            if (s.finished || (have(f) <= s.cut && !whole)) continue
            val max = if (s.closed) Store.OLD_PIECE_FRAMES else liveFrames
            val ts = syncs[clock(f)]
            val dead = if (f shr 16 == 0L) whole else (f shr 16) < boot
            if (ts.isNullOrEmpty() && !(dead && whole)) continue  // waits for this boot's first 'T'
            var first = -1L
            val run = mutableListOf<ByteArray>()
            val lost = mutableListOf<ByteArray>()  // frames that will never have a time
            fun emit(end: Long) {
                var piece: String? = null
                if (run.isNotEmpty()) {
                    val at = if (ts.isNullOrEmpty()) 0 else Store.at(ts, first)
                    val to = if (ts.isNullOrEmpty()) 0 else Store.at(ts, first + run.size)
                    if (floor > 0 && (at < floor || to <= at || to > System.currentTimeMillis() + 60000)) {
                        if (!s.foreign) { s.foreign = true; save() }
                    } else if (ts.isNullOrEmpty()) {
                        lost += run
                    } else if (s.closed && cover != null && to <= cover.bind) {
                        before += to - at
                        if (!s.foreign) { s.foreign = true; save() }  // before its cut moves past it: a kill then must not let it go
                    } else if (s.closed && cover != null && cover.has(at, to)) {
                        had += to - at; served += f
                    } else {
                        val name = "$at@$tag"
                        val part = File(out, "$name.part")
                        part.writeBytes(Store.oggOpus(run))
                        part.renameTo(File(out, "$name.ogg"))
                        s.pieces += name
                        piece = name
                        n++
                    }
                }
                s.cut = end
                run.clear()
                cut(f, piece)
            }
            var last = s.cut  // where the last whole record ends
            for ((r, end) in Store.scan(bytes(f, s.cut), s.cut)) {
                if (r is Store.Audio) {
                    if (run.isNotEmpty() && r.first != first + run.size) emit(last)  // a gap: frames lost on the way
                    if (run.isEmpty()) first = r.first
                    run += r.frames
                }
                last = end
                if (run.isEmpty()) s.cut = end else if (run.size >= max) emit(end)
            }
            if (whole) {
                emit(last)
                if (lost.isNotEmpty()) undated.mkdirs().also { File(undated, "$tag-%08X.ogg".format(f)).writeBytes(Store.oggOpus(lost)) }
                s.finished = true
                save()
            }
        }
        return n
    }

    /** Closed files the mirror has whole (as the last LIST says: none cut by noMore() since), all turned into pieces,
     *  the pieces uploaded (gone from `out`): the card may delete them. */
    // Count each queued piece once and only the uncut suffix on the board.
    fun pending(entries: Map<Long, Long>, file: Long?, out: File, tag: String): Pair<Int, Long>? {
        val names = file?.let { files[it]?.pieces.orEmpty().toSet() }
        val queued = out.listFiles()?.filter {
            it.name.endsWith("@$tag.ogg") && (names == null || it.nameWithoutExtension in names)
        } ?: return null
        var count = queued.size
        var bytes = queued.sumOf { it.length() }
        for ((id, size) in entries) {
            if (file != null && id != file) continue
            val s = files[id]
            if (s?.unsure == true || s?.foreign == true) return null
            val left = size - (s?.cut ?: 0L)
            if (left < 0) return null
            if (left > 0) { count++; bytes += left }
        }
        return count to bytes
    }

    fun done(out: File): List<Long> = files.filter { (f, s) ->
        s.closed && s.finished && s.size <= have(f) && !s.unsure && !s.foreign && s.pieces.none { File(out, "$it.ogg").exists() || File(out, "$it.part").exists() }
    }.keys.toList()

    /** None of the pieces it cut that start before [until] is still in [out] waiting to go up. With [until] where LIVE
     *  began and pieces() run just before, the backlog is all up and the server's hold may go. 10-08: the hold
     *  went 1-3 s early, before the last READ's bytes were cut, and while the backlog's last minute (between the hold and
     *  where LIVE began) was still queued; those pieces came in behind the server's queue. */
    fun up(out: File, until: Long): Boolean = files.values.none { s ->
        s.pieces.any { n -> (n.substringBefore("@").toLongOrNull() ?: Long.MAX_VALUE) < until && (File(out, "$n.ogg").exists() || File(out, "$n.part").exists()) }
    }

    /** A file the card has deleted: gone from the mirror too (its 'T' records stay for the rest of the boot). */
    fun drop(f: Long, persist: Boolean = true) {
        val path = bin(f)
        check(path.delete() || !path.exists()) { "could not discard recorder file" }
        files.remove(f)
        served.remove(f)
        if (persist) save()
    }

    // Only a closed file from the last LIST may be rewound. Keep its length
    // so a disconnect halfway through READ leaves a resumable backlog.
    fun rewind(f: Long): Boolean {
        val old = files[f] ?: return false
        if (!old.closed || old.size < 0) return false
        drop(f, persist = false)
        files[f] = F(closed = true, size = old.size)
        save()
        return true
    }

    fun formatted() {
        // A crash can leave a BIN ahead of state.txt. Never touch the upload directory.
        val ids = files.keys.toMutableSet()
        for (name in checkNotNull(dir.list())) {
            if (name.length == 12 && name.endsWith(".BIN")) name.take(8).toLongOrNull(16)?.let { ids.add(it) }
        }
        for (id in ids) drop(id, persist = false)
        syncs.clear()
        had = 0; before = 0
        save()
    }

    /** The board is on boot [b] at [frame] now ([at]: the phone's clock then). A boot number can come back: the card's
     *  count read as 0 and it counted from 1 again (10-13: the new audio dated by 10-10's 'T' records of boot 1,
     *  three days back; its files taken for 10-10's of the same name: not READ, deleted from the card). Firmware e4cefed
     *  counts past the chip's own count too, which an erased chip still loses. The mirror's files and 'T' records of
     *  boot [b] are an earlier boot's when a 'T' is at a later frame than now (a boot's frames only go on) or puts the
     *  boot's start elsewhere. Files of [b] with no 'T' at all are taken for this boot's: a link that dropped before the
     *  READ reached this boot's 'T' leaves just that (older firmware wrote it at the end of a file of hours).
     *  Those files are cut into pieces as far as the mirror has them, by their own 'T' records, then gone with the 'T'
     *  records: the card's files of that name are this boot's, READ from 0. True: there was such a boot. */
    fun reused(b: Long, frame: Long, at: Long, out: File, undated: File, tag: String): Boolean {
        if (b == 0L) return false  // no card at boot: each file is its own clock
        scanSyncs()
        val mine = files.keys.filter { it shr 16 == b }; val ts = syncs[b].orEmpty(); val rate = Store.bootRate(ts)
        fun ms(n: Long) = Math.floor(n.toDouble() * rate + 0.5).toLong()
        val began = at - ms(frame)
        if (ts.none { it[0] > frame || Math.abs(it[1] - ms(it[0]) - began) > SAME_BOOT_MS }) return false
        for (f in mine) files[f]!!.apply { closed = true; size = have(f) }
        pieces(out, undated, tag, Store.OLD_PIECE_FRAMES, (b + 1).toInt())  // that boot is over
        for (f in mine) { bin(f).delete(); files.remove(f) }
        syncs.remove(b)
        save()
        return true
    }
}
