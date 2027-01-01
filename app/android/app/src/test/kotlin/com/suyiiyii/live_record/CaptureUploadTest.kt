package com.suyiiyii.live_record

import android.content.SharedPreferences
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.lang.reflect.Proxy
import java.math.BigInteger
import java.net.DatagramSocket
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

/** Tests PROTOCOLS.md §2.7 capture_upload parsing, validation, guardrails, uploader integration, and BeanWifi config. */
class CaptureUploadTest {
    @get:Rule val tmp = TemporaryFolder()

    private fun fakePrefs(initial: Map<String, Any?> = emptyMap()): SharedPreferences {
        val store = ConcurrentHashMap<String, Any>()
        initial.forEach { (k, v) -> if (v != null) store[k] = v }
        fun makeEditor(): SharedPreferences.Editor {
            val staged = mutableMapOf<String, Any?>()
            var clear = false
            lateinit var editor: SharedPreferences.Editor
            editor = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { _, m, args ->
                when (m.name) {
                    "putString", "putInt", "putLong", "putBoolean", "putFloat", "putStringSet" -> {
                        staged[args[0] as String] = args[1]
                        editor
                    }
                    "remove" -> {
                        staged[args[0] as String] = null
                        editor
                    }
                    "clear" -> {
                        clear = true
                        editor
                    }
                    "apply", "commit" -> {
                        if (clear) store.clear()
                        for ((k, v) in staged) {
                            if (v == null) store.remove(k) else store[k] = v
                        }
                        if (m.name == "commit") true else null
                    }
                    else -> editor
                }
            } as SharedPreferences.Editor
            return editor
        }
        return Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, args ->
            when (m.name) {
                "getString" -> store[args[0] as String] as? String ?: args[1]
                "getInt" -> (store[args[0] as String] as? Number)?.toInt() ?: args[1]
                "getLong" -> (store[args[0] as String] as? Number)?.toLong() ?: args[1]
                "getBoolean" -> store[args[0] as String] as? Boolean ?: args[1]
                "getStringSet" -> @Suppress("UNCHECKED_CAST") (store[args[0] as String] as? Set<String> ?: args[1])
                "contains" -> store.containsKey(args[0] as String)
                "getAll" -> HashMap(store)
                "edit" -> makeEditor()
                else -> null
            }
        } as SharedPreferences
    }

    @Test fun parseAll22FieldsRejectBadTypesAndClampBeforeIntNarrowing() {
        val raw = mapOf<String, Any?>(
            "batch_max" to 0,
            "batch_gap_ms" to BigInteger("99999999999999999999"),
            "connect_timeout_s" to Long.MAX_VALUE,
            "read_timeout_s" to true,            // bool rejected
            "retry_min_s" to 25,
            "retry_max_s" to 10,                 // raised to retry_min_s=25
            "refused_cooldown_s" to 12.5,        // float rejected
            "phone_gain_db" to -999,             // clamped to -12
            "android_audio_source" to "UNPROCESSED",
            "opus_bitrate_bps" to "32000",       // string rejected
            "bean_join_timeout_s" to 20,
            "bean_join_late_s" to 80,            // clamped down to joinTimeoutS=20
            "bean_join_reopens" to 99,           // clamped to 8
            "bean_reopens" to -5,                // clamped to 0
            "bean_file_retries" to null,         // null rejected
            "bean_day_tries" to 12.0,            // float rejected
            "bean_packet_gap_ms" to 50,
            "bean_file_gap_ms" to 5000,          // clamped to 2000
            "low_battery_pct" to 150,            // clamped to 100
            "pending_age_s" to 10,               // clamped to 30, explicit=true
            "recorder_backlog_s" to 300,
            "pause_s" to 999999,                 // clamped to 86400
            "frame_ms" to 10,                    // protocol-fixed ignored
            "sample_rate" to 48000,              // protocol-fixed ignored
        )
        val cfg = CaptureUploadConfig.parseMap(raw)
        assertEquals(1, cfg.batchMax)
        assertEquals(3000, cfg.batchGapMs)
        assertEquals(60, cfg.connectTimeoutS)
        assertEquals(60, cfg.readTimeoutS)
        assertEquals(25, cfg.retryMinS)
        assertEquals(25, cfg.retryMaxS)
        assertEquals(1800, cfg.refusedCooldownS)
        assertEquals(-12, cfg.phoneGainDb)
        assertEquals("UNPROCESSED", cfg.androidAudioSource)
        assertEquals(24000, cfg.opusBitrateBps)
        assertEquals(20_000L, cfg.beanHotspot.joinTimeoutMs)
        assertEquals(20_000L, cfg.beanHotspot.restartAfterMs)
        assertEquals(8, cfg.beanHotspot.maxJoinRestarts)
        assertEquals(0, cfg.beanHotspot.maxRestarts)
        assertEquals(3, cfg.beanHotspot.fileRetries)
        assertEquals(10, cfg.beanHotspot.dayTries)
        assertEquals(50, cfg.beanHotspot.packetGapMs)
        assertEquals(2000L, cfg.beanHotspot.fileGapMs)
        assertEquals(100, cfg.lowBatteryPct)
        assertEquals(30, cfg.pendingAgeS)
        assertTrue(cfg.pendingAgeExplicit)
        assertEquals(30, cfg.widgetPendingAgeS)
        assertEquals(300, cfg.recorderBacklogS)
        assertEquals(86400, cfg.pauseS)

        // Effective map contains all 22 Android keys + widget_pending_age_s inside effective
        val eff = cfg.toEffectiveMap()
        assertEquals(23, eff.size)
        assertEquals(30, eff["widget_pending_age_s"])
        assertEquals("UNPROCESSED", eff["android_audio_source"])

        // Default pending_age_s keeps notification (>120) vs widget (>=600) distinction
        val def = CaptureUploadConfig.DEFAULT
        assertFalse(def.pendingAgeExplicit)
        assertEquals(120, def.pendingAgeS)
        assertEquals(600, def.widgetPendingAgeS)
        assertFalse(def.notificationBacklogExceeded(120_000L))
        assertTrue(def.notificationBacklogExceeded(121_000L))
        assertTrue(cfg.notificationBacklogExceeded(30_000L))
        assertFalse(cfg.notificationBacklogExceeded(29_000L))
    }

    @Test fun staleResponseAndThreeFailureFallbackStateMachine() {
        val prefs = fakePrefs()
        CaptureUploadStore.resetSession()

        CaptureUploadStore.applySnapshotMap(prefs, mapOf("batch_max" to 12, "retry_min_s" to 2), requestStartedAtMs = 2000L)
        assertEquals(12, CaptureUploadStore.effective(prefs).batchMax)

        // Earlier request arriving late is ignored
        CaptureUploadStore.applySnapshotMap(prefs, mapOf("batch_max" to 5), requestStartedAtMs = 1000L)
        assertEquals(12, CaptureUploadStore.effective(prefs).batchMax)

        // Non-retryable outcome resets failure count before reaching 3
        var logged: Pair<Int, String>? = null
        assertFalse(CaptureUploadStore.onUploadRetryableFailure(prefs, "HTTP 500") { c, r -> logged = c to r })
        assertFalse(CaptureUploadStore.onUploadRetryableFailure(prefs, "HTTP 502") { c, r -> logged = c to r })
        CaptureUploadStore.onUploadNonRetryableOutcome(prefs)
        assertFalse(CaptureUploadStore.onUploadRetryableFailure(prefs, "HTTP 503") { c, r -> logged = c to r })
        assertFalse(CaptureUploadStore.onUploadRetryableFailure(prefs, "timeout") { c, r -> logged = c to r })
        assertTrue(CaptureUploadStore.onUploadRetryableFailure(prefs, "HTTP 429") { c, r -> logged = c to r })
        assertEquals(3 to "HTTP 429", logged)
        assertTrue(CaptureUploadStore.isFallback(prefs))
        assertEquals(CaptureUploadConfig.DEFAULT, CaptureUploadStore.effective(prefs))

        // Survives restart and repeated delivery of the exact same bad combination
        CaptureUploadStore.resetSession()
        assertTrue(CaptureUploadStore.isFallback(prefs))
        CaptureUploadStore.applySnapshotMap(prefs, mapOf("batch_max" to 12, "retry_min_s" to 2), requestStartedAtMs = 3000L)
        assertTrue(CaptureUploadStore.isFallback(prefs))
        assertEquals(30, CaptureUploadStore.effective(prefs).batchMax)

        // Different valid combination lifts fallback
        CaptureUploadStore.applySnapshotMap(prefs, mapOf("batch_max" to 10, "retry_min_s" to 2), requestStartedAtMs = 4000L)
        assertFalse(CaptureUploadStore.isFallback(prefs))
        assertEquals(10, CaptureUploadStore.effective(prefs).batchMax)

        // Trigger fallback again, then server withdrawal (null) lifts fallback
        repeat(3) { CaptureUploadStore.onUploadRetryableFailure(prefs, "HTTP 500") }
        assertTrue(CaptureUploadStore.isFallback(prefs))
        CaptureUploadStore.applySnapshot(prefs, null, requestStartedAtMs = 5000L)
        assertFalse(CaptureUploadStore.isFallback(prefs))
        assertEquals(CaptureUploadConfig.DEFAULT, CaptureUploadStore.effective(prefs))

        // JSONObject serialization produces nested effective object (not Kotlin Map toString)
        val report = CaptureUploadStore.statusReport(prefs, ActiveCaptureParams(phoneGainDb = 6, androidAudioSource = "MIC", opusBitrateBps = 32000))
        val serialized = JSONObject(mapOf("capture_upload" to report))
        val cuObj = serialized.getJSONObject("capture_upload")
        assertEquals(false, cuObj.getBoolean("fallback"))
        val effObj = cuObj.getJSONObject("effective")
        assertEquals(6, effObj.getInt("phone_gain_db"))
        assertEquals(32000, effObj.getInt("opus_bitrate_bps"))
        assertEquals(600, effObj.getInt("widget_pending_age_s"))
    }

    @Test fun applyPcmGainMatchesSoftLimiterAndZeroDbPassThrough() {
        val pcm0 = byteArrayOf(0x10, 0x04, 0xF0.toByte(), 0xFB.toByte())
        val copy0 = pcm0.copyOf()
        CaptureUploadStore.applyPcmGain(pcm0, pcm0.size, 0)
        assertEquals(copy0.toList(), pcm0.toList())

        // High-amplitude sample +12 dB must soft-limit below 32767 without integer wrap-around
        val loud = byteArrayOf(0x00, 0x70) // 28672 (~0.875 full scale)
        CaptureUploadStore.applyPcmGain(loud, 2, 12)
        val sample = ((loud[1].toInt() shl 8) or (loud[0].toInt() and 0xFF)).toShort().toInt()
        assertTrue("soft limiter keeps positive sample in (28672..32767], got $sample", sample in 28673..32767)
    }

    @Test fun uploaderBackgroundDeliveryGainIsolationAndAutoFallback() {
        val dir = tmp.newFolder()
        val prefs = fakePrefs()
        CaptureUploadStore.resetSession()

        // Two consecutive mic pieces recorded with different gains: must NOT batch together and must keep recording-time gain
        File(dir, "1000.ogg").writeBytes(ByteArray(32))
        File(dir, "2000_g6.ogg").writeBytes(ByteArray(32))
        val q = Uploader.queue(dir)
        assertEquals(listOf(1000L, 2000L), q.map { Uploader.startMs(it) })
        assertEquals(0, Uploader.gainDbOf(q[0]))
        assertEquals(6, Uploader.gainDbOf(q[1]))
        assertEquals(1, Uploader.batch(q).size)

        val requests = LinkedBlockingQueue<String>()
        val statusPayloads = LinkedBlockingQueue<String>()
        val phase = AtomicLong(0)
        val http = ServerSocket(0)
        val serverThread = Thread {
            while (!http.isClosed) try {
                http.accept().use { c ->
                    val r = c.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                    val path = r.readLine().split(" ")[1]
                    val headers = generateSequence { r.readLine() }.takeWhile { it.isNotEmpty() }.toList()
                    val len = headers.firstOrNull { it.startsWith("Content-Length:", true) }?.substringAfter(":")?.trim()?.toInt() ?: 0
                    val bodyChars = CharArray(len)
                    var read = 0
                    while (read < len) {
                        val n = r.read(bodyChars, read, len - read)
                        if (n <= 0) break
                        read += n
                    }
                    if (path.startsWith("/api/device-status")) {
                        statusPayloads += String(bodyChars, 0, read)
                        c.getOutputStream().write("HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}".toByteArray())
                        return@use
                    }
                    requests += path
                    val idx = phase.incrementAndGet()
                    if (idx == 1L) {
                        // HTTP 200 with malformed slice + valid capture_upload (retry_min_s=1 for fast fallback test)
                        val json = """{"seconds":1,"slice":{"foreground":0},"capture_upload":{"batch_max":12,"retry_min_s":1,"retry_max_s":5}}"""
                        c.getOutputStream().write(("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${json.length}\r\nConnection: close\r\n\r\n$json").toByteArray())
                    } else {
                        // 3 consecutive HTTP 500s on the second piece -> trigger auto-fallback, piece stays queued
                        c.getOutputStream().write("HTTP/1.1 500 Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".toByteArray())
                    }
                }
            } catch (_: Exception) {}
        }.apply { start() }

        val activeSlicer = Slicer(dir, 1, 20, 60, ble = false, captureGainDb = 6, requestedAudioSource = "UNPROCESSED", opusBitrateBps = 32000)
        RecorderService.slicer = activeSlicer
        val up = Uploader(prefs, dir, "http://127.0.0.1:${http.localPort}", "test", "phone", null).apply {
            phoneInfoProvider = { emptyMap() }
            start()
        }
        try {
            assertEquals("/api/chunks?device=phone&start=1000&capture_gain_db=0", requests.poll(5, TimeUnit.SECONDS))
            // Config change on active phone mic automatically POSTs /api/device-status with active capture snapshot
            val updateStatus = JSONObject(statusPayloads.poll(5, TimeUnit.SECONDS)!!)
            val updateCu = updateStatus.getJSONObject("capture_upload")
            assertFalse(updateCu.getBoolean("fallback"))
            assertEquals(12, updateCu.getJSONObject("effective").getInt("batch_max"))
            assertEquals(6, updateCu.getJSONObject("effective").getInt("phone_gain_db"))
            assertEquals("UNPROCESSED", updateCu.getJSONObject("effective").getString("android_audio_source"))

            // Wait for 3 retryable failures on 2000_g6.ogg
            repeat(3) {
                assertEquals("/api/chunks?device=phone&start=2000&capture_gain_db=6", requests.poll(10, TimeUnit.SECONDS))
            }
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (!CaptureUploadStore.isFallback(prefs) && System.nanoTime() < deadline) Thread.sleep(20)
            assertTrue("fallback triggered after 3 consecutive 500s", CaptureUploadStore.isFallback(prefs))
            assertEquals(30, CaptureUploadStore.effective(prefs).batchMax)
            assertTrue("queued chunk preserved during fallback", File(dir, "2000_g6.ogg").exists())

            // Auto-fallback automatically POSTs /api/device-status with fallback=true and widget_pending_age_s inside effective
            val fallbackStatus = JSONObject(statusPayloads.poll(5, TimeUnit.SECONDS)!!)
            val cu = fallbackStatus.getJSONObject("capture_upload")
            assertTrue(cu.getBoolean("fallback"))
            assertEquals(30, cu.getJSONObject("effective").getInt("batch_max"))
            assertEquals(600, cu.getJSONObject("effective").getInt("widget_pending_age_s"))
        } finally {
            RecorderService.slicer = null
            up.running = false
            up.join(3000)
            http.close()
            serverThread.join(1000)
        }
    }

    @Test fun beanWifiForwardsCustomJoinTimeoutFromHotspotConfig() {
        val endpoint = byteArrayOf(1, 0x2B, 0xA8.toByte(), 0xC0.toByte(), 0xBB.toByte(), 1)
        var lastJoinTimeout = -1L

        val timeoutNet = object : BeanWifi.Net {
            override fun join(ssid: String, password: String, ms: Long): Boolean? {
                lastJoinTimeout = ms
                return null
            }
            override fun address() = null
            override fun connect(host: String, port: Int, ms: Int): Socket = throw UnsupportedOperationException()
            override fun udp(): DatagramSocket = throw UnsupportedOperationException()
            override fun leave() {}
        }
        val cfg = CaptureUploadConfig.parseMap(mapOf("bean_join_timeout_s" to 45, "bean_join_late_s" to 10, "bean_join_reopens" to 2)).beanHotspot
        assertEquals(45_000L, cfg.joinTimeoutMs)
        assertEquals(10_000L, cfg.restartAfterMs)
        assertEquals(2, cfg.maxJoinRestarts)
        val wifi = BeanWifi("LR-00000000", "0123456789abcdef", timeoutNet, packetGapMs = cfg.packetGapMs) { _, _, _, _ -> }
        assertEquals("beanWifiJoinTimeout", assertThrows(Bean.Fail::class.java) { wifi.open(endpoint, cfg.joinTimeoutMs) }.note)
        assertEquals(45_000L, lastJoinTimeout)
    }

    @Test fun recordingCopiesHandlesPositiveAndNegativeGainFilenames() {
        val root = tmp.newFolder("recordings")
        val queue = tmp.newFolder("chunks")
        val dayMs = 86_400_000L
        val now = 1_800_000_000_000L
        val oldDay = File(root, "2026-12-01").apply { mkdirs() }
        val posGain = File(oldDay, "1700000000000_g6.ogg").apply { writeBytes(ByteArray(16)); setLastModified(now - 5 * dayMs) }
        val negGain = File(oldDay, "1700000001000_g-6.ogg").apply { writeBytes(ByteArray(16)); setLastModified(now - 5 * dayMs) }
        val collided = File(oldDay, "1700000002000_g-6@dup1.ogg").apply { writeBytes(ByteArray(16)); setLastModified(now - 5 * dayMs) }
        val fresh = File(oldDay, "1700000003000_g6.ogg").apply { writeBytes(ByteArray(16)); setLastModified(now - dayMs) }

        RecordingCopies.sweep(root, now, days = 3, since = now - 10 * dayMs)
        assertFalse("expired positive gain copy deleted", posGain.exists())
        assertFalse("expired negative gain copy deleted", negGain.exists())
        assertFalse("expired collided gain copy deleted", collided.exists())
        assertTrue("fresh gain copy kept", fresh.exists())

        // Failed export isolates negative-gain file into unsaved-recordings, and retry() succeeds cleanly
        val queuedNeg = File(queue, "1700000005000_g-6.ogg").apply { writeBytes(ByteArray(24)) }
        assertThrows(java.io.IOException::class.java) {
            RecordingCopies.acknowledged(queuedNeg, root, RecordingCopies.FOLDER, now) { throw java.io.IOException("disk full") }
        }
        assertFalse("original removed from queue on isolate", queuedNeg.exists())
        val pendingDir = RecordingCopies.pending(queue)
        val isolated = File(pendingDir, "1700000005000_g-6.ogg")
        assertTrue("isolated negative-gain file exists in unsaved-recordings", isolated.exists())

        RecordingCopies.retry(isolated, root, days = 3) {}
        assertFalse("retried negative-gain file removed from unsaved-recordings", isolated.exists())
        val archivedDay = java.text.SimpleDateFormat("yyyy-MM-dd", java.util.Locale.US).format(java.util.Date(1700000005000L))
        assertTrue("retried negative-gain file archived into capture day folder", File(File(root, archivedDay), "1700000005000_g-6.ogg").exists())
    }

    @Test fun crossConfigInFlightFailureSameMsOrderingAndNetworkKeyIsolation() {
        val prefs = fakePrefs()
        CaptureUploadStore.resetSession()

        // Network JSON cannot inject internal _pending_age_explicit flag
        val injected = CaptureUploadConfig.parse(JSONObject("""{"batch_max":12,"_pending_age_explicit":true}"""))
        assertFalse(injected.pendingAgeExplicit)
        assertEquals(600, injected.widgetPendingAgeS)

        // Same-millisecond monotonic seq prevents older request from overwriting newer request
        val tok1 = CaptureUploadStore.beginRequest(startedAtMs = 5000L)
        val tok2 = CaptureUploadStore.beginRequest(startedAtMs = 5000L)
        CaptureUploadStore.applySnapshot(prefs, JSONObject("""{"batch_max":20}"""), token = tok2)
        assertEquals(20, CaptureUploadStore.effective(prefs).batchMax)
        CaptureUploadStore.applySnapshot(prefs, JSONObject("""{"batch_max":5}"""), token = tok1)
        assertEquals(20, CaptureUploadStore.effective(prefs).batchMax)

        // Config A in-flight failure after switching to Config B must NOT charge against Config B
        val snapA = CaptureUploadStore.snapshot(prefs)
        CaptureUploadStore.applySnapshotMap(prefs, mapOf("batch_max" to 14), requestStartedAtMs = 6000L)
        val snapB = CaptureUploadStore.snapshot(prefs)
        assertTrue(snapA.signature != snapB.signature)
        repeat(3) {
            assertFalse(CaptureUploadStore.onUploadRetryableFailure(prefs, "stale A fail", snapA.sessionGen, snapA.signature))
        }
        assertFalse("Config B unaffected by Config A failures", CaptureUploadStore.isFallback(prefs))
        assertEquals(14, CaptureUploadStore.effective(prefs).batchMax)

        // Only 3 failures matching Config B's snapshot trigger fallback
        assertFalse(CaptureUploadStore.onUploadRetryableFailure(prefs, "B1", snapB.sessionGen, snapB.signature))
        assertFalse(CaptureUploadStore.onUploadRetryableFailure(prefs, "B2", snapB.sessionGen, snapB.signature))
        assertTrue(CaptureUploadStore.onUploadRetryableFailure(prefs, "B3", snapB.sessionGen, snapB.signature))
        assertTrue(CaptureUploadStore.isFallback(prefs))

        // Account clear bumps sessionGen so in-flight old-session token cannot write back after clear
        val oldToken = CaptureUploadStore.beginRequest(startedAtMs = 7000L)
        CaptureUploadStore.clear(prefs)
        CaptureUploadStore.applySnapshot(prefs, JSONObject("""{"batch_max":9}"""), token = oldToken)
        assertEquals(CaptureUploadConfig.DEFAULT, CaptureUploadStore.effective(prefs))
    }

    @Test fun localFileIoErrorDoesNotTriggerCaptureUploadFallback() {
        val dir = tmp.newFolder()
        val prefs = fakePrefs()
        CaptureUploadStore.resetSession()
        CaptureUploadStore.applySnapshotMap(prefs, mapOf("batch_max" to 10, "retry_min_s" to 1, "retry_max_s" to 5), requestStartedAtMs = 1000L)

        // Directory named *.ogg causes File.readBytes() to throw FileNotFoundException / IOException locally
        File(dir, "1000.ogg").mkdir()
        val up = Uploader(prefs, dir, "http://127.0.0.1:1", "test", "phone", null).apply { start() }
        try {
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(6)
            fun failCount() = (up.queued("phone")["upload_fails"] as? Int) ?: 0
            while (failCount() < 3 && System.nanoTime() < deadline) Thread.sleep(50)
            assertTrue("uploader retried local I/O error at least 3 times, got ${failCount()}", failCount() >= 3)
            assertFalse("local I/O error must NOT trigger capture_upload fallback", CaptureUploadStore.isFallback(prefs))
            assertEquals(10, CaptureUploadStore.effective(prefs).batchMax)
        } finally {
            up.running = false
            up.join(3000)
        }
    }

    @Test fun activeMicCaptureAndDynamicPauseActionLabel() {
        val dir = tmp.newFolder()
        val prefs = fakePrefs()
        CaptureUploadStore.resetSession()
        val slicer = Slicer(dir, 1, 20, 60, ble = false, captureGainDb = 6, requestedAudioSource = "UNPROCESSED", opusBitrateBps = 32000)
        try {
            RecorderService.slicer = slicer
            val up = Uploader(prefs, dir, "http://127.0.0.1:1", "test", "phone", null)
            val payload = up.statusPayload("phone", emptyMap(), phone = emptyMap())
            val eff = payload.getJSONObject("capture_upload").getJSONObject("effective")
            assertEquals(6, eff.getInt("phone_gain_db"))
            assertEquals("UNPROCESSED", eff.getString("android_audio_source"))
            assertEquals(32000, eff.getInt("opus_bitrate_bps"))
        } finally {
            RecorderService.slicer = null
        }

        // Dynamic pause action labels
        assertEquals("暂停 5 分钟", RecorderService.pauseActionLabel(300, "暂停 5 分钟", isZh = true))
        assertEquals("暂停 10 分钟", RecorderService.pauseActionLabel(600, "暂停 5 分钟", isZh = true))
        assertEquals("暂停 90 秒", RecorderService.pauseActionLabel(90, "暂停 5 分钟", isZh = true))
        assertEquals("Pause 10 min", RecorderService.pauseActionLabel(600, "Pause 5 min", isZh = false))
        assertEquals("Pause 90 s", RecorderService.pauseActionLabel(90, "Pause 5 min", isZh = false))
    }

    @Test fun nonFallbackRetryHttp204DoesNotTriggerCaptureUploadFallback() {
        for (code in listOf(202, 204, 304)) {
            assertEquals(Uploader.Companion.Answer.RETRY, Uploader.answer(code, null))
            assertFalse("HTTP $code must not count toward config fallback", Uploader.countsForConfigFallback(code))
        }
        for (code in listOf(400, 401, 403)) {
            assertFalse("HTTP $code must not count toward config fallback", Uploader.countsForConfigFallback(code))
        }
        for (code in listOf(408, 429, 500, 502, 503, 599)) {
            assertTrue("HTTP $code must count toward config fallback", Uploader.countsForConfigFallback(code))
        }

        val dir = tmp.newFolder()
        val prefs = fakePrefs()
        CaptureUploadStore.resetSession()
        CaptureUploadStore.applySnapshotMap(prefs, mapOf("batch_max" to 10, "retry_min_s" to 1, "retry_max_s" to 1), requestStartedAtMs = 1000L)
        val piece = File(dir, "1700000000000.ogg").apply { writeBytes(ByteArray(32) { 1 }) }

        val server = java.net.ServerSocket(0, 16, java.net.InetAddress.getByName("127.0.0.1"))
        val reqCount = java.util.concurrent.atomic.AtomicInteger(0)
        val acceptThread = Thread {
            while (!server.isClosed) {
                try {
                    server.accept().use { sock ->
                        val inp = sock.getInputStream().bufferedReader()
                        var len = 0
                        while (true) {
                            val line = inp.readLine() ?: break
                            if (line.isEmpty()) break
                            if (line.startsWith("Content-Length:", ignoreCase = true)) {
                                len = line.substringAfter(':').trim().toIntOrNull() ?: 0
                            }
                        }
                        if (len > 0) repeat(len) { inp.read() }
                        reqCount.incrementAndGet()
                        sock.getOutputStream().write("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".toByteArray())
                        sock.getOutputStream().flush()
                    }
                } catch (_: Exception) { break }
            }
        }.apply { isDaemon = true; start() }

        val up = Uploader(prefs, dir, "http://127.0.0.1:${server.localPort}", "tok", "phone", null).apply { start() }
        try {
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(8)
            while (reqCount.get() < 3 && System.nanoTime() < deadline) Thread.sleep(50)
            assertTrue("expected >= 3 HTTP 204 attempts, got ${reqCount.get()}", reqCount.get() >= 3)
            Thread.sleep(150)
            assertTrue("piece must stay queued on 204 retry", piece.exists())
            assertFalse("3 consecutive HTTP 204 must NOT trigger capture_upload fallback", CaptureUploadStore.isFallback(prefs))
            assertEquals(10, CaptureUploadStore.effective(prefs).batchMax)
        } finally {
            up.running = false
            up.join(3000)
            runCatching { server.close() }
            acceptThread.join(1000)
        }
    }

    @Test fun badAudioQuarantineIoFailureKeepsQueuedAndDoesNotTriggerFallback() {
        val dir = tmp.newFolder()
        val prefs = fakePrefs()
        CaptureUploadStore.resetSession()
        CaptureUploadStore.applySnapshotMap(prefs, mapOf("batch_max" to 10, "retry_min_s" to 1, "retry_max_s" to 1), requestStartedAtMs = 1000L)
        val piece = File(dir, "1700000000000.ogg").apply { writeBytes(ByteArray(32) { 2 }) }
        // Regular file at dir/rejected forces RecordingCopies.isolate() to throw IOException.
        File(dir, "rejected").writeText("block-directory-creation")

        val bodyJson = """{"detail":"could not decode"}"""
        val server = java.net.ServerSocket(0, 16, java.net.InetAddress.getByName("127.0.0.1"))
        val reqCount = java.util.concurrent.atomic.AtomicInteger(0)
        val acceptThread = Thread {
            while (!server.isClosed) {
                try {
                    server.accept().use { sock ->
                        val inp = sock.getInputStream().bufferedReader()
                        var len = 0
                        while (true) {
                            val line = inp.readLine() ?: break
                            if (line.isEmpty()) break
                            if (line.startsWith("Content-Length:", ignoreCase = true)) {
                                len = line.substringAfter(':').trim().toIntOrNull() ?: 0
                            }
                        }
                        if (len > 0) repeat(len) { inp.read() }
                        reqCount.incrementAndGet()
                        val resp = "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: ${bodyJson.length}\r\nConnection: close\r\n\r\n$bodyJson"
                        sock.getOutputStream().write(resp.toByteArray())
                        sock.getOutputStream().flush()
                    }
                } catch (_: Exception) { break }
            }
        }.apply { isDaemon = true; start() }

        val up = Uploader(prefs, dir, "http://127.0.0.1:${server.localPort}", "tok", "phone", null).apply { start() }
        try {
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(6)
            while (((up.queued("phone")["upload_fails"] as? Int) ?: 0) < 2 && System.nanoTime() < deadline) Thread.sleep(50)
            val fails = (up.queued("phone")["upload_fails"] as? Int) ?: 0
            assertTrue("expected quarantine failure to record failure & back off, got fails=$fails", fails >= 2)
            assertTrue("piece must stay queued when quarantine fails", piece.exists())
            assertEquals("archiveFailed", up.note?.get("code"))
            assertFalse("local quarantine I/O error must NOT trigger capture_upload fallback", CaptureUploadStore.isFallback(prefs))
            assertEquals(10, CaptureUploadStore.effective(prefs).batchMax)
        } finally {
            up.running = false
            up.join(3000)
            runCatching { server.close() }
            acceptThread.join(1000)
        }
    }

    @Test fun buildStatusDisplayUsesCustomLowBatteryAndExplicitPendingAgeBoundary() {
        val str: (Int, Array<out Any?>) -> String = { id, args ->
            when (id) {
                R.string.notice_battery_low -> "LOW_BATT:${args.firstOrNull()}"
                R.string.notice_pending -> "PENDING:${args.firstOrNull()}"
                R.string.notice_recording -> "REC"
                R.string.recording_today_m -> "TODAY_M:${args.firstOrNull()}"
                R.string.notice_public_recording -> "PUB_REC"
                R.string.notice_battery -> "BATT:${args.firstOrNull()}"
                else -> "S$id"
            }
        }
        val now = 1_700_000_000_000L
        val statusLowBatt = mapOf<String, Any?>(
            "running" to true,
            "connected" to true,
            "source" to "ble",
            "hw" to mapOf("battery" to 30),
            "pending" to 1,
            "oldest" to (now - 60_000L),
            "todayS" to 120,
        )
        // Custom lowBatteryPct=35 flags 30% battery; exact explicit pendingAgeS=60 triggers >= boundary
        val custom = RecorderService.buildStatusDisplay(
            statusLowBatt,
            now = now,
            str = str,
            pendingAgeS = 60,
            pendingAgeExplicit = true,
            lowBatteryPct = 35,
        )
        assertEquals("LOW_BATT:30", custom.idleTitle)
        assertTrue("issueLine includes low battery", custom.issueLine?.contains("LOW_BATT:30") == true)
        assertTrue("issueLine includes pending at exact >= boundary", custom.issueLine?.contains("PENDING:1") == true)
        assertTrue("uploadStalled true at exact >= boundary", custom.uploadStalled)

        // 1 ms under explicit threshold does not trigger backlog, and default lowBatteryPct=20 does not flag 30%
        val under = RecorderService.buildStatusDisplay(
            statusLowBatt + ("oldest" to (now - 59_999L)),
            now = now,
            str = str,
            pendingAgeS = 60,
            pendingAgeExplicit = true,
            lowBatteryPct = 20,
        )
        assertFalse("30% not flagged under default 20% threshold", under.idleTitle.contains("LOW_BATT"))
        assertFalse("59999ms < 60000ms not stalled", under.uploadStalled)
    }

    @Test fun sameMsNullTokenCannotOverwriteNativeRequestToken() {
        val prefs = fakePrefs()
        CaptureUploadStore.resetSession()
        val nativeTok = CaptureUploadStore.beginRequest(startedAtMs = 9000L)
        CaptureUploadStore.applySnapshot(prefs, JSONObject("""{"batch_max":11}"""), token = nativeTok)
        assertEquals(11, CaptureUploadStore.effective(prefs).batchMax)

        // Same-ms client-config response (no native RequestToken) must not overwrite the adopted native token
        val (cfgSameMs, changedSameMs) = CaptureUploadStore.applySnapshotMapResult(
            prefs, mapOf("batch_max" to 5), requestStartedAtMs = 9000L, token = null
        )
        assertFalse(changedSameMs)
        assertEquals(11, cfgSameMs.batchMax)
        assertEquals(11, CaptureUploadStore.effective(prefs).batchMax)

        // Strictly newer ms (9001) without token still applies normally
        val (cfgNewer, changedNewer) = CaptureUploadStore.applySnapshotMapResult(
            prefs, mapOf("batch_max" to 5), requestStartedAtMs = 9001L, token = null
        )
        assertTrue(changedNewer)
        assertEquals(5, cfgNewer.batchMax)
    }

    @Test fun localNonTransportExceptionsDoNotTriggerCaptureUploadFallback() {
        // Whitelist checks: genuine network/timeout IOExceptions count; local URL/file/runtime exceptions do not.
        assertTrue(Uploader.countsForConfigFallback(java.net.SocketTimeoutException("timeout")))
        assertTrue(Uploader.countsForConfigFallback(java.net.ConnectException("refused")))
        assertTrue(Uploader.countsForConfigFallback(java.net.UnknownHostException("dns")))
        assertTrue(Uploader.countsForConfigFallback(javax.net.ssl.SSLException("tls")))
        assertFalse(Uploader.countsForConfigFallback(ClassCastException("bad pref type")))
        assertFalse(Uploader.countsForConfigFallback(java.net.MalformedURLException("bad url")))
        assertFalse(Uploader.countsForConfigFallback(java.net.ProtocolException("too many follow-up requests")))
        assertFalse(Uploader.countsForConfigFallback(IllegalArgumentException("bad arg")))
        assertFalse(Uploader.countsForConfigFallback(java.io.FileNotFoundException("missing")))

        // 3 consecutive ProtocolException errors (e.g. redirect loop) must NOT trigger capture_upload fallback.
        val protoPrefs = fakePrefs()
        CaptureUploadStore.resetSession()
        CaptureUploadStore.applySnapshotMap(protoPrefs, mapOf("batch_max" to 10), requestStartedAtMs = 1000L)
        val protoSnap = CaptureUploadStore.snapshot(protoPrefs)
        repeat(3) {
            val err = java.net.ProtocolException("Too many redirects")
            if (Uploader.countsForConfigFallback(err)) {
                CaptureUploadStore.onUploadRetryableFailure(protoPrefs, err.message ?: "proto", protoSnap.sessionGen, protoSnap.signature)
            }
        }
        assertFalse("3 consecutive ProtocolException must NOT trigger capture_upload fallback", CaptureUploadStore.isFallback(protoPrefs))
        assertEquals(10, CaptureUploadStore.effective(protoPrefs).batchMax)

        // End-to-end Uploader: 3+ consecutive ClassCastException failures inside the upload try block must NOT trigger fallback.
        val dir = tmp.newFolder()
        val basePrefs = fakePrefs(mapOf("managedAuth" to false))
        val badPrefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, args ->
            if (m.name == "getBoolean" && args?.firstOrNull() == "glancePollTalk") {
                throw ClassCastException("glancePollTalk is not Boolean")
            }
            if (args == null) m.invoke(basePrefs) else m.invoke(basePrefs, *args)
        } as SharedPreferences
        CaptureUploadStore.resetSession()
        CaptureUploadStore.applySnapshotMap(basePrefs, mapOf("batch_max" to 10, "retry_min_s" to 1, "retry_max_s" to 1), requestStartedAtMs = 1000L)
        File(dir, "1700000000000.ogg").writeBytes(ByteArray(32) { 3 })
        val prevGlance = RecorderService.glance
        RecorderService.glance = true
        val up = Uploader(badPrefs, dir, "http://127.0.0.1:1", "tok", "phone", null).apply { start() }
        try {
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(8)
            fun failCount() = (up.queued("phone")["upload_fails"] as? Int) ?: 0
            while (failCount() < 3 && System.nanoTime() < deadline) Thread.sleep(50)
            assertTrue("expected >= 3 local ClassCastException retries, got ${failCount()}", failCount() >= 3)
            assertFalse("local ClassCastException must NOT trigger capture_upload fallback", CaptureUploadStore.isFallback(basePrefs))
            assertEquals(10, CaptureUploadStore.effective(basePrefs).batchMax)
        } finally {
            RecorderService.glance = prevGlance
            up.running = false
            up.join(3000)
        }
    }
}
