package com.suyiiyii.live_record

import android.content.SharedPreferences
import com.suyiiyii.live_record.Uploader.Companion.Answer as A
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.lang.reflect.Proxy
import java.net.ServerSocket
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** One request is one stretch from its first piece's start: the backlog queued after what is said now is older
 *  and must not ride along in its batch (the emulator run lost 2 min of backlog that way). */
class UploaderTest {
    @get:Rule val tmp = TemporaryFolder()  // deleted after each test, failed or not
    private fun f(start: Long, dev: String = "LR-EMU-BEEF") = File("$start@$dev.ogg")

    @Test fun foregroundUploadAndRelinkRecheckCredentialsOnDelivery() {
        val values = mutableMapOf<String, String>()
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, method, args ->
            if (method.name == "getString") values[args[0] as String] else null
        } as SharedPreferences
        assertEquals(null, prefs.uploadTarget())
        values["server"] = "example.com"
        values["token"] = "test"
        assertEquals(null, prefs.uploadTarget())
        values["server"] = "https://example.com"
        assertEquals("https://example.com", prefs.uploadTarget()?.server)
        values.remove("token")  // logout between request and service delivery
        assertEquals(null, prefs.uploadTarget())
        values["token"] = " "
        assertEquals(null, prefs.uploadTarget())
        values.clear()
        assertEquals(null, prefs.uploadTarget())
    }

    @Test fun unconfiguredQueueKeepsAudio() {
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, _, _ -> null } as SharedPreferences
        val dir = tmp.newFolder()
        val file = File(dir, "1000.ogg").apply { writeBytes(ByteArray(32)) }
        for (bad in listOf("", "host", "https://", "http:///path", "ftp://example.com")) {
            assertEquals(null, UploadTarget.from(bad, "test"))
        }
        assertEquals(null, UploadTarget.from("https://example.com", ""))
        val up = Uploader(prefs, dir, "", "test", "phone", null).apply { start() }
        try {
            val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(2)
            while (up.note == null && System.nanoTime() < until) Thread.sleep(10)
            assertEquals("connectionRequired", up.note?.get("code"))
            assertEquals(32L, file.length())
            assertEquals(0, up.sent)
        } finally { up.running = false; up.join(2000) }
    }

    @Test fun waitsSinceThePieceWasQueuedNotSinceItsAudio() {
        val dir = tmp.newFolder()
        assertEquals(null, Uploader.oldestQueued(dir))
        File(dir, "1000.ogg").apply { writeBytes(ByteArray(8)) }.setLastModified(900_000)  // a card's backlog, read just now
        File(dir, "61000.ogg").apply { writeBytes(ByteArray(8)) }.setLastModified(121_000)
        File(dir, "2000.part").apply { writeBytes(ByteArray(8)) }.setLastModified(1_000)  // still being written
        assertEquals(121_000L, Uploader.oldestQueued(dir))
        assertEquals(1000L, Uploader.startMs(Uploader.queue(dir).first()))
    }

    @Test fun silentMic() {
        val mic = MicInput(16000)
        val quiet = ByteArray(640) { if (it % 2 == 0) 1 else 0 }
        repeat(249) { mic.observe(quiet, quiet.size) }
        assertEquals(4980, mic.quietMs)
        mic.observe(quiet, quiet.size)
        assertEquals(5000, mic.quietMs)
        mic.observe(byteArrayOf(-2, -1), 2)
        assertEquals(0, mic.quietMs)
    }

    @Test fun batch() {
        val now = (0 until 3).map { f(1_000_000L + it * 1000) }
        assertEquals(now, Uploader.batch(now + f(900_000)))  // the backlog piece is older: not in it
        assertEquals(now.take(1), Uploader.batch(now.take(1) + f(1_000_000L + 2600)))  // a gap: not in it
        assertEquals(now.take(2), Uploader.batch(now.take(2) + f(1_002_000, "LR-P1-BDAE")))  // another device
        assertEquals(listOf(f(900_000)), Uploader.batch(listOf(f(900_000), f(960_000))))  // 60 s pieces go one by one
    }

    /** A recorder's queue in its status: only its own finished pieces, the oldest's age from its start. */
    @Test fun queued() {
        val dir = tmp.newFolder()
        File(dir, "1000@LR-EMU-BEEF.ogg").writeBytes(ByteArray(2048))
        File(dir, "2000@LR-EMU-BEEF.ogg").writeBytes(ByteArray(1024))
        File(dir, "500@LR-P1-BDAE.ogg").writeBytes(ByteArray(4096))   // another recorder's
        File(dir, "3000@LR-EMU-BEEF.part").writeBytes(ByteArray(4096))  // still being written
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, _, _ -> null } as SharedPreferences
        assertEquals(mapOf<String, Any?>("queue_n" to 2, "queue_kb" to 3L, "queue_age_s" to 60L, "upload_fails" to 0, "upload_ok_s" to null),
                     Uploader(prefs, dir, "", "", "phone", null).queued("LR-EMU-BEEF", now = 61_000))
        dir.deleteRecursively()
    }

    /** A recorder that stopped with its backlog all up sends nothing more to say the hold is gone: the uploader tells the
     *  server on its own, once, after the upload that carried it (10-25: the bean's hold stayed until unbind). */
    @Test fun letGo() {
        val dir = tmp.newFolder()
        File(dir, "1000@D3200-0A0B.ogg").writeBytes(ByteArray(64))
        val kv = java.util.concurrent.ConcurrentHashMap<String, Long>(mapOf("hold:D3200-0A0B" to 500L))
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, a ->
            if (m.name == "getLong") kv[a[0] as String] ?: a[1] else null } as SharedPreferences
        val got = LinkedBlockingQueue<String>()
        val http = ServerSocket(0)
        Thread {  // one request per connection: the line, the headers, the body
            while (!http.isClosed) try { http.accept().use { c ->
                val r = c.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                val path = r.readLine().split(" ")[1]
                val n = generateSequence { r.readLine() }.takeWhile { it.isNotEmpty() }
                    .firstOrNull { it.startsWith("Content-Length:", true) }?.substringAfter(":")?.trim()?.toInt() ?: 0
                repeat(n) { r.read() }
                if (path.startsWith("/api/chunks")) kv.remove("hold:D3200-0A0B")  // the backlog's last piece: let go
                got += path
                c.getOutputStream().write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".toByteArray())
            } } catch (_: Exception) {}
        }.start()
        val up = Uploader(prefs, dir, "http://127.0.0.1:${http.localPort}", "test", "phone", null).apply { start() }
        try {
            assertEquals("/api/chunks?device=D3200-0A0B&start=1000&hold=500", got.poll(5, TimeUnit.SECONDS))
            assertEquals("/api/hold/release?device=D3200-0A0B", got.poll(5, TimeUnit.SECONDS))
            assertEquals(null, got.poll(1, TimeUnit.SECONDS))  // once
        } finally { up.running = false; up.join(2000); http.close(); dir.deleteRecursively() }
    }

    /** A bean's pieces from where its live transfer began (`live:<device>`) go up first, without a hold; the backlog
     *  queued before them (11-20: a Wi-Fi fast transfer's, the live page waited 4 min behind it) goes after, oldest first. */
    @Test fun liveFirst() {
        val dir = tmp.newFolder()
        for (start in listOf(1000L, 61_000L, 900_000L)) File(dir, "$start@D3200-0A0B.ogg").writeBytes(ByteArray(64))
        val kv = mapOf("live:D3200-0A0B" to 840_000L)
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, a ->
            if (m.name == "getLong") kv[a[0] as String] ?: a[1] else null } as SharedPreferences
        val got = LinkedBlockingQueue<String>()
        val http = ServerSocket(0)
        Thread {
            while (!http.isClosed) try { http.accept().use { c ->
                val r = c.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                val path = r.readLine().split(" ")[1]
                val n = generateSequence { r.readLine() }.takeWhile { it.isNotEmpty() }
                    .firstOrNull { it.startsWith("Content-Length:", true) }?.substringAfter(":")?.trim()?.toInt() ?: 0
                repeat(n) { r.read() }
                got += path
                c.getOutputStream().write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".toByteArray())
            } } catch (_: Exception) {}
        }.start()
        val up = Uploader(prefs, dir, "http://127.0.0.1:${http.localPort}", "test", "phone", null).apply { start() }
        try {
            assertEquals(listOf(900_000L, 1000L, 61_000L).map { "/api/chunks?device=D3200-0A0B&start=$it" },
                         List(3) { got.poll(5, TimeUnit.SECONDS) })
        } finally { up.running = false; up.join(2000); http.close(); dir.deleteRecursively() }
    }

    /** A recording's end (`end:<device>`: the bean's own, or a stop on the phone) goes once its pieces are up, again
     *  until the server takes it (10-25: T2's end never reached the server); none when that device records again before
     *  it went (it carries on). */
    @Test fun ends() {
        val dir = tmp.newFolder()
        File(dir, "1000@D3200-0A0B.ogg").writeBytes(ByteArray(64))  // the recording's last piece, still queued
        File(dir, "9500@D3200-0C0D.ogg").writeBytes(ByteArray(64))  // recording again since its end at 9000
        File(dir, "2000.ogg").writeBytes(ByteArray(64))  // the microphone's last piece before a stop at 3000
        val kv = java.util.concurrent.ConcurrentHashMap<String, Long>(mapOf("end:D3200-0A0B" to 5000L, "end:D3200-0C0D" to 9000L, "end:" to 3000L))
        lateinit var edit: SharedPreferences.Editor
        edit = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { _, m, a ->
            when (m.name) { "remove" -> { kv.remove(a[0] as String); edit }; "commit" -> true; else -> null } } as SharedPreferences.Editor
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, a ->
            when (m.name) { "getLong" -> kv[a[0] as String] ?: a[1]; "getAll" -> kv; "edit" -> edit; else -> null } } as SharedPreferences
        val got = LinkedBlockingQueue<String>()
        val at = java.util.concurrent.ConcurrentHashMap<String, Long>()  // when each came
        var failed = false
        val http = ServerSocket(0)
        Thread {
            while (!http.isClosed) try { http.accept().use { c ->
                val r = c.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                val path = r.readLine().split(" ")[1]
                val n = generateSequence { r.readLine() }.takeWhile { it.isNotEmpty() }
                    .firstOrNull { it.startsWith("Content-Length:", true) }?.substringAfter(":")?.trim()?.toInt() ?: 0
                repeat(n) { r.read() }
                val code = if (path.startsWith("/api/chunks/end?device=D3200-0A0B") && !failed) { failed = true; 500 } else 200
                at["$code $path"] = System.currentTimeMillis(); got += "$code $path"
                c.getOutputStream().write("HTTP/1.1 $code X\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".toByteArray())
            } } catch (_: Exception) {}
        }.start()
        val up = Uploader(prefs, dir, "http://127.0.0.1:${http.localPort}", "test", "phone", null).apply { start() }
        try {
            val until = System.currentTimeMillis() + 15_000
            while (kv.isNotEmpty() && System.currentTimeMillis() < until) Thread.sleep(100)
            Thread.sleep(500)
            val all = got.toList()
            val (up1, upMic, upNew) = listOf("200 /api/chunks?device=D3200-0A0B&start=1000", "200 /api/chunks?device=phone&start=2000&capture_gain_db=0",
                                             "200 /api/chunks?device=D3200-0C0D&start=9500")
            val (lost, end1, endMic) = listOf("500 /api/chunks/end?device=D3200-0A0B&t=5000", "200 /api/chunks/end?device=D3200-0A0B&t=5000",
                                              "200 /api/chunks/end?device=phone&t=3000")
            assertEquals(listOf(up1, upMic, upNew, lost, end1, endMic).sorted(), all.sorted())  // no end for D3200-0C0D
            assertTrue(all.indexOf(up1) < all.indexOf(lost) && all.indexOf(lost) < all.indexOf(end1))
            assertTrue(all.indexOf(upMic) < all.indexOf(endMic))
            assertTrue("the microphone's piece, queued as the end failed, waits for nothing", at[upMic]!! - at[lost]!! < 1000)
            assertTrue("the end again after 5 s", at[end1]!! - at[lost]!! in 4900..7000)
            assertEquals(emptyMap<String, Long>(), kv.toMap())
        } finally { up.running = false; up.join(7000); http.close(); dir.deleteRecursively() }
    }

    /** The piece lengths in an upload's answer (shorter while the live page is open) go to the running slicer and to the
     *  prefs a restart reads; an answer without them changes nothing. Its `watched` is what BeanSync asks (Io.watched). */
    @Test fun slices() {
        val dir = tmp.newFolder()
        val kv = java.util.concurrent.ConcurrentHashMap<String, Int>(mapOf("foreground" to 1, "background" to 20, "screenOff" to 60))
        lateinit var edit: SharedPreferences.Editor
        edit = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { _, m, a ->
            if (m.name == "putInt") kv[a[0] as String] = a[1] as Int
            edit } as SharedPreferences.Editor
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, a ->
            when (m.name) { "getInt" -> kv[a[0] as String] ?: a[1]; "getLong" -> a[1]; "edit" -> edit; else -> null } } as SharedPreferences
        val http = ServerSocket(0)
        Thread {  // one request per connection; the piece at 5000 is answered while the live page is open
            while (!http.isClosed) try { http.accept().use { c ->
                val r = c.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                val path = r.readLine().split(" ")[1]
                val n = generateSequence { r.readLine() }.takeWhile { it.isNotEmpty() }
                    .firstOrNull { it.startsWith("Content-Length:", true) }?.substringAfter(":")?.trim()?.toInt() ?: 0
                repeat(n) { r.read() }
                val body = if ("start=5000" in path) """{"seconds":1.0,"slice":{"foreground":1,"background":2,"screenOff":2,"watched":true}}"""
                    else if ("start=9000" in path) """{"seconds":1.0,"slice":{"foreground":1,"background":20,"screenOff":60,"watched":false}}"""
                    else """{"seconds":1.0}"""
                c.getOutputStream().write("HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n$body".toByteArray())
            } } catch (_: Exception) {}
        }.start()
        val slicer = Slicer(dir, 1, 20, 60).also { RecorderService.slicer = it }
        val up = Uploader(prefs, dir, "http://127.0.0.1:${http.localPort}", "test", "phone", null).apply { start() }
        fun sent(start: Long) {  // gone from the queue: taken, and its answer applied
            val f = File(dir, "$start.ogg").apply { writeBytes(ByteArray(64)) }
            val until = System.currentTimeMillis() + 5000
            while (f.exists() && System.currentTimeMillis() < until) Thread.sleep(20)
            assertEquals(false, f.exists())
        }
        try {
            sent(1000)
            assertEquals(listOf(1, 20, 60), listOf(slicer.fgS, slicer.bgS, slicer.offS))
            assertEquals(mapOf("foreground" to 1, "background" to 20, "screenOff" to 60), kv.toMap())
            sent(5000)
            assertEquals(listOf(1, 2, 2), listOf(slicer.fgS, slicer.bgS, slicer.offS))
            assertEquals(mapOf("foreground" to 1, "background" to 2, "screenOff" to 2), kv.toMap())
            assertTrue("watched for a minute from the answer", Uploader.watchedUntil > 0)
            sent(9000)
            assertEquals(0L, Uploader.watchedUntil)
        } finally { up.running = false; up.join(2000); http.close(); RecorderService.slicer = null; dir.deleteRecursively() }
    }

    /** Only the server's own "not audio" drops pieces; another 4xx keeps them and stops (live-record#328). */
    @Test fun answer() {
        fun a(code: Int, body: String?) = Uploader.answer(code, body?.toByteArray())
        assertEquals(A.OK, a(200, """{"seconds":1.0}"""))
        assertEquals(A.BAD_AUDIO, a(400, """{"detail":"could not decode"}"""))
        assertEquals("a proxy's 400", A.REFUSED, a(400, "<html><body>400 Bad Request</body></html>"))
        assertEquals(A.REFUSED, a(400, null))
        assertEquals(A.REFUSED, a(400, """{"detail":"something else"}"""))
        assertEquals(A.REFUSED, a(422, """{"detail":[{"msg":"field required"}]}"""))
        assertEquals(A.REFUSED, a(404, null))
        assertEquals(A.REFUSED, a(413, null))
        assertEquals(A.AUTH, a(401, """{"detail":"could not decode"}"""))
        assertEquals(A.FORBIDDEN, a(403, null))
        for (c in listOf(0, 204, 302, 408, 429, 500, 502, 503)) assertEquals("$c", A.RETRY, a(c, null))
    }

    /** A proxy's 400 leaves the piece in the queue and stops the uploads (it was deleted, and the LR-P3's card file
     *  with it); half an hour on the refusal is over (settings saved or a start end it at once) and it tries once more, a lost network then is only that. The server's "not audio" isolates it and the next goes. */
    @Test fun refusedKeeps() {
        val dir = tmp.newFolder()
        val kept = File(dir, "1000.ogg").apply { writeBytes(ByteArray(64)) }
        lateinit var edit: SharedPreferences.Editor
        val saved = mutableMapOf<String, Any?>()
        edit = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { _, m, a ->
            if (m.name == "putLong") saved[a[0] as String] = a[1]
            if (m.name == "commit") true else edit } as SharedPreferences.Editor
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, a ->
            when (m.name) { "getLong" -> a[1]; "getStringSet" -> a[1]; "edit" -> edit; else -> null } } as SharedPreferences
        val got = LinkedBlockingQueue<String>()
        val proxy = java.util.concurrent.atomic.AtomicBoolean(true)
        val down = java.util.concurrent.atomic.AtomicBoolean(false)
        val http = ServerSocket(0)
        Thread {
            while (!http.isClosed) try { http.accept().use { c ->
                val r = c.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                val path = r.readLine().split(" ")[1]
                val n = generateSequence { r.readLine() }.takeWhile { it.isNotEmpty() }
                    .firstOrNull { it.startsWith("Content-Length:", true) }?.substringAfter(":")?.trim()?.toInt() ?: 0
                repeat(n) { r.read() }
                val (code, body) = when {
                    down.get() -> 503 to ""
                    proxy.get() -> 400 to "<html>400 Bad Request</html>"
                    "start=1000" in path -> 400 to """{"detail":"could not decode"}"""
                    else -> 200 to """{"seconds":1.0}"""
                }
                got += "$code $path"
                c.getOutputStream().write("HTTP/1.1 $code X\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n$body".toByteArray())
            } } catch (_: Exception) {}
        }.start()
        val up = Uploader(prefs, dir, "http://127.0.0.1:${http.localPort}", "test", "phone", null).apply { start() }
        try {
            assertEquals("400 /api/chunks?device=phone&start=1000&capture_gain_db=0", got.poll(5, TimeUnit.SECONDS))
            assertEquals("stopped: no second try", null, got.poll(3, TimeUnit.SECONDS))
            assertTrue(up.haltedAt > 0 && kept.exists())
            assertEquals("kept for MainActivity's upload gate", up.haltedAt, saved["haltedAt"])
            assertEquals("uploadRefused", up.note?.get("code"))
            up.haltedAt = System.currentTimeMillis() - Uploader.HALT_MS  // half an hour on: it tries once more on its own
            assertEquals("400 /api/chunks?device=phone&start=1000&capture_gain_db=0", got.poll(5, TimeUnit.SECONDS))
            assertEquals("stopped again", null, got.poll(3, TimeUnit.SECONDS))
            assertTrue(up.haltedAt > System.currentTimeMillis() - 10_000 && kept.exists())
            down.set(true); up.haltedAt = System.currentTimeMillis() - Uploader.HALT_MS  // half an hour on, the network down
            assertEquals("503 /api/chunks?device=phone&start=1000&capture_gain_db=0", got.poll(5, TimeUnit.SECONDS))
            assertEquals("the refusal is over: a stop's drain must not report it", 0L, up.haltedAt)
            File(dir, "5000.ogg").writeBytes(ByteArray(64))  // not batched with it: over BATCH_GAP_MS apart
            down.set(false); proxy.set(false)  // the network back, the proxy fixed: the next try (5 s on) goes through
            assertEquals("400 /api/chunks?device=phone&start=1000&capture_gain_db=0", got.poll(10, TimeUnit.SECONDS))
            assertEquals("200 /api/chunks?device=phone&start=5000&capture_gain_db=0", got.poll(5, TimeUnit.SECONDS))
            Thread.sleep(200)
            assertEquals(emptyList<File>(), Uploader.queue(dir))
            assertEquals(64L, File(dir, "rejected/1000.ogg").length())
            assertEquals(0L, up.haltedAt)
        } finally { up.running = false; up.join(3000); http.close(); dir.deleteRecursively() }
    }

    @Test fun unauthorized401KeepsThreePiecesAndEndThenResumesChronologicallyAfterNewToken() {
        val dir = tmp.newFolder()
        val extraDir = tmp.newFolder()
        // 3 offline pieces in primary + 1 historical piece in secondary queue + end:phone
        for (start in listOf(10_000L, 20_000L, 30_000L)) {
            File(dir, "$start.ogg").writeBytes(ByteArray(48))
        }
        File(extraDir, "5000.ogg").writeBytes(ByteArray(48))
        val kv = java.util.concurrent.ConcurrentHashMap<String, Any>(mapOf("end:" to 35_000L))
        lateinit var edit: SharedPreferences.Editor
        edit = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { _, m, a ->
            when (m.name) {
                "putLong", "putString", "putBoolean", "putInt" -> { kv[a[0] as String] = a[1]; edit }
                "remove" -> { kv.remove(a[0] as String); edit }
                "commit" -> true
                else -> edit
            }
        } as SharedPreferences.Editor
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, a ->
            when (m.name) {
                "getAll" -> kv.toMap()
                "getLong", "getString", "getBoolean", "getInt" -> kv[a[0] as String] ?: a[1]
                "contains" -> kv.containsKey(a[0] as String)
                "edit" -> edit
                else -> null
            }
        } as SharedPreferences
        val emptyExtraPrefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, a ->
            when (m.name) { "getAll" -> emptyMap<String, Any>(); "edit" -> edit; else -> null }
        } as SharedPreferences

        val drainedScopes = java.util.concurrent.CopyOnWriteArrayList<String>()
        val got = LinkedBlockingQueue<String>()
        val http = ServerSocket(0)
        Thread {
            while (!http.isClosed) try { http.accept().use { c ->
                val r = c.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                val path = r.readLine().split(" ")[1]
                var auth = ""
                var len = 0
                generateSequence { r.readLine() }.takeWhile { it.isNotEmpty() }.forEach { line ->
                    if (line.startsWith("Authorization:", true)) auth = line.substringAfter(":").trim()
                    if (line.startsWith("Content-Length:", true)) len = line.substringAfter(":").trim().toInt()
                }
                repeat(len) { r.read() }
                val code = if (auth == "Bearer new-token") 200 else 401
                got += "$code $auth $path"
                val body = if (code == 200) """{"seconds":1.0}""" else """{"detail":"unauthorized"}"""
                c.getOutputStream().write("HTTP/1.1 $code X\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n$body".toByteArray())
            } } catch (_: Exception) {}
        }.start()

        val up = Uploader(
            prefs, dir, "http://127.0.0.1:${http.localPort}", "revoked-token", "phone", null,
            extraQueues = { if ("extra-1" in drainedScopes) emptyList() else listOf(Triple("extra-1", extraDir, emptyExtraPrefs)) },
            onExtraDrained = { drainedScopes += it },
        ).apply { start() }
        try {
            // 1. Revoked token hits 401 -> paused with all 3 primary + 1 extra pieces and end: preserved
            val first = got.poll(5, TimeUnit.SECONDS)
            assertTrue("expected 401 with revoked token, got $first", first?.startsWith("401 Bearer revoked-token ") == true)
            assertEquals(null, got.poll(1, TimeUnit.SECONDS))
            assertTrue(up.haltedAt > 0)
            assertEquals("uploadUnauthorized", up.note?.get("code"))
            assertEquals(4, up.note?.get("pending"))
            assertEquals("auth", kv["haltedReason"])
            assertEquals(3, Uploader.queue(dir).size)
            assertEquals(1, Uploader.queue(extraDir).size)
            assertEquals(35_000L, kv["end:"])

            // 2. Same account re-logs in with new token -> immediately resumes and drains all pieces + end:
            up.refresh(UploadTarget.from("http://127.0.0.1:${http.localPort}", "new-token"))
            val received = List(5) { got.poll(5, TimeUnit.SECONDS) }
            assertEquals(
                listOf(
                    "200 Bearer new-token /api/chunks?device=phone&start=10000&capture_gain_db=0",
                    "200 Bearer new-token /api/chunks?device=phone&start=20000&capture_gain_db=0",
                    "200 Bearer new-token /api/chunks?device=phone&start=30000&capture_gain_db=0",
                    "200 Bearer new-token /api/chunks/end?device=phone&t=35000",
                    "200 Bearer new-token /api/chunks?device=phone&start=5000&capture_gain_db=0",
                ),
                received,
            )
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
            while ((Uploader.queue(dir).isNotEmpty() || Uploader.queue(extraDir).isNotEmpty() || "extra-1" !in drainedScopes) && System.nanoTime() < deadline) {
                Thread.sleep(50)
            }
            assertTrue(Uploader.queue(dir).isEmpty())
            assertTrue(Uploader.queue(extraDir).isEmpty())
            assertEquals(listOf("extra-1"), drainedScopes.toList())
            assertEquals(null, kv["end:"])
            assertEquals(0L, up.haltedAt)
        } finally { up.retire(); up.join(3000); http.close(); dir.deleteRecursively(); extraDir.deleteRecursively() }
    }

    @Test fun staleGenerationReplyCannotDeleteNewSessionFileOrOverwriteState() {
        val dir = tmp.newFolder()
        val piece = File(dir, "1000.ogg").apply { writeBytes(ByteArray(32)) }
        val kv = java.util.concurrent.ConcurrentHashMap<String, Any>()
        lateinit var edit: SharedPreferences.Editor
        edit = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { _, m, a ->
            when (m.name) {
                "putLong", "putString", "putBoolean", "putInt" -> { kv[a[0] as String] = a[1]; edit }
                "remove" -> { kv.remove(a[0] as String); edit }
                "commit" -> true
                else -> edit
            }
        } as SharedPreferences.Editor
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, a ->
            when (m.name) {
                "getAll" -> kv.toMap()
                "getLong", "getString", "getBoolean", "getInt" -> kv[a[0] as String] ?: a[1]
                "contains" -> kv.containsKey(a[0] as String)
                "edit" -> edit
                else -> null
            }
        } as SharedPreferences
        val entered = java.util.concurrent.CountDownLatch(1)
        val release = java.util.concurrent.CountDownLatch(1)
        val http = ServerSocket(0)
        Thread {
            try { http.accept().use { c ->
                val r = c.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                r.readLine()
                var len = 0
                generateSequence { r.readLine() }.takeWhile { it.isNotEmpty() }.forEach { line ->
                    if (line.startsWith("Content-Length:", true)) len = line.substringAfter(":").trim().toInt()
                }
                repeat(len) { r.read() }
                entered.countDown()
                release.await(5, TimeUnit.SECONDS)
                c.getOutputStream().write("HTTP/1.1 200 OK\r\nContent-Length: 15\r\nConnection: close\r\n\r\n{\"seconds\":1.0}".toByteArray())
            } } catch (_: Exception) {}
        }.start()

        val up = Uploader(prefs, dir, "http://127.0.0.1:${http.localPort}", "same-token", "phone", null).apply { start() }
        try {
            assertTrue(entered.await(5, TimeUnit.SECONDS))
            // Advance generation with the EXACT same server/token (simulating A -> B -> A or credential refresh),
            // then pause for switch so the new generation doesn't start a second upload yet.
            up.pauseForSwitch()
            up.refresh(UploadTarget.from("http://127.0.0.1:${http.localPort}", "same-token"))
            up.pauseForSwitch()
            release.countDown()
            Thread.sleep(300)
            // Stale 200 OK from old generation MUST NOT delete the piece or increment sent!
            assertTrue("stale reply must not delete piece", piece.exists())
            assertEquals(0, up.sent)
        } finally { up.retire(); release.countDown(); up.join(3000); http.close(); dir.deleteRecursively() }
    }

    @Test fun identityMismatchPauseAndEndEvent401HaltWithoutRetryLoop() {
        val dir = tmp.newFolder()
        val piece = File(dir, "1000.ogg").apply { writeBytes(ByteArray(32)) }
        val kv = java.util.concurrent.ConcurrentHashMap<String, Any>()
        lateinit var edit: SharedPreferences.Editor
        edit = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { _, m, a ->
            when (m.name) {
                "putLong", "putString", "putBoolean", "putInt" -> { kv[a[0] as String] = a[1]; edit }
                "remove" -> { kv.remove(a[0] as String); edit }
                "commit" -> true
                else -> edit
            }
        } as SharedPreferences.Editor
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, a ->
            when (m.name) {
                "getAll" -> kv.toMap()
                "getLong", "getString", "getBoolean", "getInt" -> kv[a[0] as String] ?: a[1]
                "contains" -> kv.containsKey(a[0] as String)
                "edit" -> edit
                else -> null
            }
        } as SharedPreferences
        val hits = LinkedBlockingQueue<String>()
        val http = ServerSocket(0)
        Thread {
            while (!http.isClosed) try { http.accept().use { c ->
                val r = c.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                val line = r.readLine() ?: return@use
                var len = 0
                generateSequence { r.readLine() }.takeWhile { it.isNotEmpty() }.forEach {
                    if (it.startsWith("Content-Length:", true)) len = it.substringAfter(":").trim().toInt()
                }
                repeat(len) { r.read() }
                hits += line
                c.getOutputStream().write("HTTP/1.1 401 Unauthorized\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}".toByteArray())
            } } catch (_: Exception) {}
        }.start()

        // 1. Persisted identityChanged halt pauses uploader immediately: 0 requests sent, piece kept, refresh(clearHalt=false) keeps pause.
        kv["haltedAt"] = System.currentTimeMillis()
        kv["haltedReason"] = "identityChanged"
        val up = Uploader(prefs, dir, "http://127.0.0.1:${http.localPort}", "tok", "phone", null).apply { start() }
        try {
            assertEquals("identityChanged must send 0 uploads", null, hits.poll(800, TimeUnit.MILLISECONDS))
            assertTrue(piece.exists())
            assertEquals("uploadIdentityChanged", up.note?.get("code"))
            // Hardware sync refresh(clearHalt = false) must NOT wipe the halt.
            up.refresh(UploadTarget.from("http://127.0.0.1:${http.localPort}", "tok"), clearHalt = false)
            assertEquals("clearHalt=false must stay paused", null, hits.poll(600, TimeUnit.MILLISECONDS))
            assertTrue(up.haltedAt > 0L)

            // 2. end: event receiving HTTP 401 halts as uploadUnauthorized (NOT endFailed) with no retry loop.
            piece.delete()
            kv["end:"] = 2000L
            up.retryNow()
            val endReq = hits.poll(5, TimeUnit.SECONDS)
            assertTrue("expected /api/chunks/end, got $endReq", endReq?.contains("/api/chunks/end") == true)
            assertEquals("401 on end: must halt instead of retrying", null, hits.poll(800, TimeUnit.MILLISECONDS))
            assertEquals("uploadUnauthorized", up.note?.get("code"))
            assertEquals("auth", kv["haltedReason"])
            assertEquals(2000L, kv["end:"])

            // 3. queueOrNull returns null on non-directory I/O path so unreadable queues are never marked drained.
            val regularFile = File(tmp.root, "not-a-dir").apply { writeText("x") }
            assertEquals(null, Uploader.queueOrNull(regularFile))
            assertEquals(emptyList<File>(), Uploader.queueOrNull(File(tmp.root, "absent-dir")))
        } finally { up.retire(); up.join(3000); http.close(); dir.deleteRecursively() }
    }

    @Test fun inFlight200AndRefusedRepliesCannotClearOrDowngradeIdentityChangedPause() {
        for (lateStatus in listOf("200 OK", "400 Bad Request")) {
            val dir = tmp.newFolder()
            val p1 = File(dir, "1000.ogg").apply { writeBytes(ByteArray(32)) }
            val p2 = File(dir, "5000.ogg").apply { writeBytes(ByteArray(32)) }
            val kv = java.util.concurrent.ConcurrentHashMap<String, Any>()
            lateinit var edit: SharedPreferences.Editor
            edit = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { _, m, a ->
                when (m.name) {
                    "putLong", "putString", "putBoolean", "putInt" -> { kv[a[0] as String] = a[1]; edit }
                    "remove" -> { kv.remove(a[0] as String); edit }
                    "commit" -> true
                    else -> edit
                }
            } as SharedPreferences.Editor
            val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, a ->
                when (m.name) {
                    "getAll" -> kv.toMap()
                    "getLong", "getString", "getBoolean", "getInt" -> kv[a[0] as String] ?: a[1]
                    "contains" -> kv.containsKey(a[0] as String)
                    "edit" -> edit
                    else -> null
                }
            } as SharedPreferences
            val entered = java.util.concurrent.CountDownLatch(1)
            val release = java.util.concurrent.CountDownLatch(1)
            val reqCount = java.util.concurrent.atomic.AtomicInteger(0)
            val http = ServerSocket(0)
            Thread {
                while (!http.isClosed) try { http.accept().use { c ->
                    val r = c.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                    r.readLine() ?: return@use
                    var len = 0
                    generateSequence { r.readLine() }.takeWhile { it.isNotEmpty() }.forEach {
                        if (it.startsWith("Content-Length:", true)) len = it.substringAfter(":").trim().toInt()
                    }
                    repeat(len) { r.read() }
                    reqCount.incrementAndGet()
                    entered.countDown()
                    release.await(5, TimeUnit.SECONDS)
                    val body = if (lateStatus.startsWith("200")) "{\"seconds\":1.0}" else "{\"detail\":\"bad\"}"
                    c.getOutputStream().write("HTTP/1.1 $lateStatus\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n$body".toByteArray())
                } } catch (_: Exception) {}
            }.start()

            val up = Uploader(prefs, dir, "http://127.0.0.1:${http.localPort}", "tok", "phone", null).apply { start() }
            try {
                assertTrue("request should enter server ($lateStatus)", entered.await(5, TimeUnit.SECONDS))
                // Identity mismatch pauses uploads while request #1 is still in flight.
                up.pauseForReason("identityChanged")
                release.countDown()
                Thread.sleep(600)
                // Late 200 or 400 refused MUST NOT clear or downgrade identityChanged, delete files, or send batch #2.
                assertTrue("must stay halted ($lateStatus)", up.haltedAt > 0L)
                assertEquals("identityChanged", up.haltedReason)
                assertEquals("identityChanged", kv["haltedReason"])
                assertEquals("uploadIdentityChanged", up.note?.get("code"))
                assertTrue("p1 must stay queued ($lateStatus)", p1.exists())
                assertTrue("p2 must stay queued ($lateStatus)", p2.exists())
                assertEquals("sent must stay 0 ($lateStatus)", 0, up.sent)
                assertEquals("must not send second batch before re-login ($lateStatus)", 1, reqCount.get())
            } finally { up.retire(); release.countDown(); up.join(3000); http.close(); dir.deleteRecursively() }
        }
    }
}
