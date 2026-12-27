package com.suyiiyii.live_record

import io.sentry.Breadcrumb
import io.sentry.SentryEvent
import io.sentry.SentryLevel
import io.sentry.protocol.DebugImage
import io.sentry.protocol.DebugMeta
import io.sentry.protocol.Mechanism
import io.sentry.protocol.Message
import io.sentry.protocol.SentryException
import io.sentry.protocol.SentryStackFrame
import io.sentry.protocol.SentryStackTrace
import io.sentry.protocol.User
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TelemetryTest {
    private val canarySecret = listOf("sk", "canary", "secret", "7f3a9b2c").joinToString("-")
    private val canaryPath = listOf("", "Users", "canary-owner", "private", "recording.m4a").joinToString("/")
    private val canaryEmail = listOf("canary-person-lin", "canary.invalid").joinToString("@")

    @Test
    fun sanitizeEventEnforcesWholeEventWhitelistAndStripsCanaries() {
        val event = SentryEvent().apply {
            level = SentryLevel.ERROR
            platform = "java"
            release = "alldayrec@1.8.0+100"
            dist = "100"
            environment = "canary-env"
            serverName = "canary-host"
            logger = "canary-logger"
            transaction = "/canary/tx"
            message = Message().apply { formatted = "canary-exception-message $canarySecret" }
            user = User().apply {
                id = "canary-user-id"
                username = "canary-person-lin"
                email = canaryEmail
            }
            setTag("app_version", "1.8.0")
            setTag("build_number", "100")
            setTag("channel", "testflight")
            setTag("platform", "android")
            setTag("os_major", "14")
            setTag("device_ram_tier", "8g")
            setTag("daily_ephemeral_id", "0123456789abcdef")
            setTag("canary_tag", "canary-tag-value")
            setExtra("canary_extra", "canary-extra-value")
            contexts["canary_ctx"] = mapOf("k" to "canary-context-value")
            addBreadcrumb(Breadcrumb("canary-breadcrumb-msg"))
            exceptions = listOf(
                SentryException().apply {
                    type = "RuntimeException"
                    value = "canary-exception-message $canarySecret $canaryPath"
                    module = "com.suyiiyii.live_record"
                    mechanism = Mechanism().apply {
                        type = "UncaughtExceptionHandler"
                        isHandled = false
                        description = canarySecret
                    }
                    stacktrace = SentryStackTrace(
                        listOf(
                            SentryStackFrame().apply {
                                filename = canaryPath
                                absPath = canaryPath
                                function = "run"
                                module = "com.suyiiyii.live_record.MainActivity"
                                lineno = 42
                                contextLine = "val s = \"$canarySecret\""
                                vars = mapOf("token" to canarySecret)
                            }
                        )
                    )
                }
            )
            debugMeta = DebugMeta().apply {
                images = listOf(
                    DebugImage().apply {
                        type = "elf"
                        debugId = "abc123"
                        codeFile = canaryPath
                        debugFile = canaryPath
                    }
                )
            }
        }

        val clean = TelemetrySanitizer.sanitizeEvent(
            event = event,
            enabled = true,
            enforcedChannel = "testflight",
            inAppPrefixes = setOf("com.suyiiyii.live_record"),
        )
        assertNotNull(clean)
        clean!!

        // Cleared blocks
        assertNull(clean.user)
        assertNull(clean.request)
        assertNull(clean.breadcrumbs)
        assertNull(clean.extras)
        assertNull(clean.serverName)
        assertNull(clean.environment)
        assertNull(clean.logger)
        assertNull(clean.transaction)
        assertNull(clean.message)
        assertNull(clean.sdk)
        assertTrue(clean.contexts.isEmpty())

        // L1/L2 serialized wire-JSON check (allowing sentry-java's known empty contexts:{})
        val sw = java.io.StringWriter()
        io.sentry.JsonSerializer(io.sentry.SentryOptions()).serialize(clean, sw)
        val wireJson = org.json.JSONObject(sw.toString())
        val allowed = setOf("event_id", "timestamp", "platform", "level", "release", "dist", "tags", "exception", "debug_meta")
        val keys = wireJson.keys().asSequence().toSet()
        val extraKeys = keys - allowed - setOf("contexts")
        assertEquals(emptySet<String>(), extraKeys)
        if (wireJson.has("contexts")) {
            assertEquals(0, wireJson.getJSONObject("contexts").length())
        }
        val wireLower = sw.toString().lowercase()
        assertFalse(wireLower.contains(canarySecret.lowercase()))
        assertFalse(wireLower.contains("canary-owner"))
        assertFalse(wireLower.contains("canary-person-lin"))
        assertFalse(wireLower.contains("canary-tag-value"))
        assertFalse(wireLower.contains("canary-extra-value"))
        assertFalse(wireLower.contains("canary-context-value"))
        assertFalse(wireLower.contains("canary-breadcrumb-msg"))
        assertFalse(wireLower.contains("canary-exception-message"))
        assertFalse(wireLower.contains("/users/"))

        // Whitelisted tags, no canary, no daily_ephemeral_id on testflight
        val tags = clean.tags!!
        assertEquals("testflight", tags["channel"])
        assertEquals("1.8.0", tags["app_version"])
        assertFalse(tags.containsKey("canary_tag"))
        assertFalse(tags.containsKey("daily_ephemeral_id"))

        // Exception & frame sanitized
        val exc = clean.exceptions!!.first()
        assertEquals("RuntimeException", exc.type)
        assertEquals("", exc.value)
        assertNull(exc.mechanism!!.description)
        val frame = exc.stacktrace!!.frames!!.first()
        assertEquals("recording.m4a", frame.filename)
        assertNull(frame.absPath)
        assertNull(frame.contextLine)
        assertNull(frame.vars)
        assertEquals(true, frame.isInApp)

        // debug_meta basenames only
        val img = clean.debugMeta!!.images!!.first()
        assertEquals("recording.m4a", img.codeFile)
        assertEquals("recording.m4a", img.debugFile)
    }

    @Test
    fun sanitizeEventReturnsNullWhenDisabled() {
        val event = SentryEvent()
        assertNull(TelemetrySanitizer.sanitizeEvent(event, enabled = false))
    }

    @Test
    fun whitelistTagsValidatesShapesAndHandlesChannels() {
        val storeTags = TelemetrySanitizer.whitelistTags(
            mapOf(
                "app_version" to "bad version with spaces",
                "build_number" to "88",
                "channel" to "google_play",
                "daily_ephemeral_id" to "0123456789abcdef",
                "os_major" to "14.1",
            )
        )
        assertEquals(
            mapOf(
                "build_number" to "88",
                "channel" to "google_play",
                "daily_ephemeral_id" to "0123456789abcdef",
            ),
            storeTags,
        )

        val tfTags = TelemetrySanitizer.whitelistTags(
            mapOf(
                "channel" to "testflight",
                "daily_ephemeral_id" to "0123456789abcdef",
            )
        )
        assertEquals(mapOf("channel" to "testflight"), tfTags)
    }

    @Test
    fun safeIdentifierRevalidatesBasenameAfterStrippingPaths() {
        val urlWithQuery = "https://host.invalid/api?k=$canarySecret"
        val spacedPath = listOf("", "Users", "alice", "My Note.m4a").joinToString("/")
        val cleanPath = listOf("", "build", "out", "MainActivity.kt").joinToString("/")
        assertNull(TelemetrySanitizer.safeIdentifier(urlWithQuery))
        assertNull(TelemetrySanitizer.safeIdentifier(spacedPath))
        assertNull(TelemetrySanitizer.safeIdentifier("C:\\Users\\alice\\My Note.m4a"))
        assertEquals("MainActivity.kt", TelemetrySanitizer.safeIdentifier(cleanPath))
        assertEquals("com.suyiiyii.live_record.Telemetry", TelemetrySanitizer.safeIdentifier("com.suyiiyii.live_record.Telemetry"))
    }

    @Test
    fun ramTierAndOsMajorParsing() {
        val gb = 1024L * 1024L * 1024L
        assertEquals("le_4g", TelemetrySanitizer.ramTier(4L * gb))
        assertEquals("6g", TelemetrySanitizer.ramTier(6L * gb))
        assertEquals("8g", TelemetrySanitizer.ramTier(8L * gb))
        assertEquals("ge_12g", TelemetrySanitizer.ramTier(12L * gb))
        assertEquals(14, TelemetrySanitizer.parseOsMajor("14"))
        assertEquals(15, TelemetrySanitizer.parseOsMajor("15.1.2"))
        assertEquals(1, TelemetrySanitizer.parseOsMajor(""))
    }
}
