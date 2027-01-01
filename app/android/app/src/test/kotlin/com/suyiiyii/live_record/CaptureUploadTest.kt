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
                    val len = generateSequence { r.readLine() }.takeWhile { it.isNotEmpty() }
                        .firstOrNull { it.startsWith("Content-Length:", true) }?.substringAfter(":")?.trim()?.toInt() ?: 0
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

        val up = Uploader(prefs, dir, "http://127.0.0.1:${http.localPort}", "test", "phone", null).apply { start() }
        try {
            assertEquals("/api/chunks?device=phone&start=1000&capture_gain_db=0", requests.poll(5, TimeUnit.SECONDS))
            // Wait for 3 retryable failures on 2000_g6.ogg
            repeat(3) {
                assertEquals("/api/chunks?device=phone&start=2000&capture_gain_db=6", requests.poll(10, TimeUnit.SECONDS))
            }
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (!CaptureUploadStore.isFallback(prefs) && System.nanoTime() < deadline) Thread.sleep(20)
            assertTrue("fallback triggered after 3 consecutive 500s", CaptureUploadStore.isFallback(prefs))
            assertEquals(30, CaptureUploadStore.effective(prefs).batchMax)
            assertTrue("queued chunk preserved during fallback", File(dir, "2000_g6.ogg").exists())

            // Device status payload includes hw.capture_upload with fallback=true and widget_pending_age_s inside effective
            val statusJson = up.statusPayload("phone", mapOf("battery" to 80), phone = emptyMap())
            val cu = statusJson.getJSONObject("capture_upload")
            assertTrue(cu.getBoolean("fallback"))
            assertEquals(30, cu.getJSONObject("effective").getInt("batch_max"))
            assertEquals(600, cu.getJSONObject("effective").getInt("widget_pending_age_s"))
        } finally {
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
}
