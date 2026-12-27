package com.suyiiyii.live_record

import android.app.Activity
import android.app.ActivityManager
import android.content.Context
import android.os.Build
import android.os.Debug
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.sentry.Breadcrumb
import io.sentry.Sentry
import io.sentry.SentryEvent
import io.sentry.SentryLevel
import io.sentry.SentryOptions
import io.sentry.android.core.SentryAndroid
import io.sentry.android.core.SentryAndroidOptions
import io.sentry.flutter.SentryFlutterPlugin
import io.sentry.protocol.DebugImage
import io.sentry.protocol.DebugMeta
import io.sentry.protocol.Mechanism
import io.sentry.protocol.SentryException
import io.sentry.protocol.SentryStackFrame
import io.sentry.protocol.SentryStackTrace
import io.sentry.protocol.User
import java.io.File

/**
 * Pure Kotlin whole-event whitelist sanitizer for Android native Sentry events (design §2.2).
 * Kept free of Android framework calls so JVM unit tests can assert every invariant directly.
 */
object TelemetrySanitizer {
    val ALLOWED_TAG_KEYS = setOf(
        "app_version",
        "build_number",
        "channel",
        "platform",
        "os_major",
        "device_ram_tier",
        "daily_ephemeral_id",
    )

    val ALLOWED_CHANNELS = setOf("app_store", "google_play", "github_apk", "testflight")
    val ALLOWED_RAM_TIERS = setOf("le_4g", "6g", "8g", "ge_12g")

    private val safeVersionRe = Regex("^[0-9A-Za-z._+-]{1,32}$")
    private val osMajorRe = Regex("^[0-9]{1,3}$")
    private val ephemeralIdRe = Regex("^[0-9a-f]{16}$")
    private val identifierRe = Regex("^[A-Za-z0-9_.:$<>-]+$")
    private val windowsDriveRe = Regex("^[A-Za-z]:")

    fun tagValueAllowed(key: String, value: String): Boolean = when (key) {
        "app_version", "build_number" -> safeVersionRe.matches(value)
        "channel" -> value in ALLOWED_CHANNELS
        "platform" -> value == "ios" || value == "android"
        "os_major" -> osMajorRe.matches(value)
        "device_ram_tier" -> value in ALLOWED_RAM_TIERS
        "daily_ephemeral_id" -> ephemeralIdRe.matches(value)
        else -> false
    }

    fun whitelistTags(
        tags: Map<String, String>?,
        enforcedChannel: String? = null,
    ): Map<String, String> {
        val clean = mutableMapOf<String, String>()
        tags?.forEach { (key, value) ->
            if (ALLOWED_TAG_KEYS.contains(key) && tagValueAllowed(key, value)) {
                clean[key] = value
            }
        }
        if (enforcedChannel != null && enforcedChannel in ALLOWED_CHANNELS) {
            clean["channel"] = enforcedChannel
        }
        if (clean["channel"] == "testflight" || enforcedChannel == "testflight") {
            clean.remove("daily_ephemeral_id")
        }
        return clean
    }

    fun basename(value: String?): String? {
        if (value.isNullOrEmpty()) return null
        val normalized = value.replace('\\', '/')
        val last = normalized.substringAfterLast('/')
        return last.ifEmpty { null }
    }

    fun safeIdentifier(value: String?): String? {
        if (value.isNullOrEmpty()) return null
        val candidate = if (value.contains('/') || value.contains('\\') || windowsDriveRe.containsMatchIn(value)) {
            basename(value)
        } else {
            value
        }
        if (candidate.isNullOrEmpty()) return null
        if (!identifierRe.matches(candidate)) return null
        return candidate
    }

    fun ramTier(totalMemBytes: Long): String {
        val gb = totalMemBytes.toDouble() / (1024.0 * 1024.0 * 1024.0)
        return when {
            gb <= 4.5 -> "le_4g"
            gb <= 6.5 -> "6g"
            gb <= 9.0 -> "8g"
            else -> "ge_12g"
        }
    }

    fun parseOsMajor(release: String?): Int {
        val lead = release.orEmpty().trim().takeWhile { it.isDigit() }.toIntOrNull() ?: 1
        return lead.coerceIn(1, 99)
    }

    fun isInAppModule(module: String?, pkg: String?, inAppPrefixes: Set<String>): Boolean {
        for (prefix in inAppPrefixes) {
            if (module != null && (module == prefix || module.startsWith("$prefix."))) return true
            if (pkg != null && (pkg == prefix || pkg.startsWith("$prefix."))) return true
        }
        return pkg == "libapp.so"
    }

    fun sanitizeFrame(frame: SentryStackFrame, inAppPrefixes: Set<String> = emptySet()): SentryStackFrame {
        val out = SentryStackFrame()
        val module = safeIdentifier(frame.getModule())
        val pkg = safeIdentifier(frame.getPackage())
        out.setFilename(basename(frame.getFilename() ?: frame.getAbsPath()))
        out.setFunction(safeIdentifier(frame.getFunction()))
        out.setModule(module)
        out.setPackage(pkg)
        out.setLineno(frame.getLineno())
        out.setColno(frame.getColno())
        val resolvedInApp = frame.isInApp() ?: if (isInAppModule(module, pkg, inAppPrefixes)) true else null
        out.setInApp(resolvedInApp)
        out.setPlatform(frame.getPlatform())
        out.setImageAddr(frame.getImageAddr())
        out.setSymbolAddr(frame.getSymbolAddr())
        out.setInstructionAddr(frame.getInstructionAddr())
        // Intentionally dropped: absPath, contextLine, preContext, postContext, vars, framesOmitted, unknown.
        return out
    }

    fun sanitizeException(exception: SentryException, inAppPrefixes: Set<String> = emptySet()): SentryException {
        val out = SentryException()
        out.setType(safeIdentifier(exception.getType()) ?: "Error")
        out.setValue("")
        out.setModule(safeIdentifier(exception.getModule()))
        val frames = exception.getStacktrace()?.getFrames()?.map { sanitizeFrame(it, inAppPrefixes) }
        if (frames != null) {
            out.setStacktrace(SentryStackTrace(frames))
        }
        exception.getMechanism()?.let { m ->
            val clean = Mechanism()
            clean.setType(m.getType())
            clean.setHandled(m.isHandled())
            clean.setSynthetic(m.getSynthetic())
            out.setMechanism(clean)
        }
        return out
    }

    fun sanitizeDebugMeta(debugMeta: DebugMeta): DebugMeta? {
        val images = debugMeta.getImages()?.map { image ->
            val out = DebugImage()
            out.setType(image.getType())
            out.setDebugId(image.getDebugId())
            out.setImageAddr(image.getImageAddr())
            out.setImageSize(image.getImageSize())
            out.setArch(image.getArch())
            out.setCodeId(image.getCodeId())
            out.setUuid(image.getUuid())
            out.setCodeFile(basename(image.getCodeFile()))
            out.setDebugFile(basename(image.getDebugFile()))
            out
        }
        if (images.isNullOrEmpty()) return null
        val clean = DebugMeta()
        clean.setImages(images)
        return clean
    }

    /**
     * Whole-event whitelist reconstruction for Android `beforeSend`.
     * Returns null immediately when telemetry has been disabled.
     */
    fun sanitizeEvent(
        event: SentryEvent,
        enabled: Boolean,
        enforcedChannel: String? = null,
        inAppPrefixes: Set<String> = emptySet(),
    ): SentryEvent? {
        if (!enabled) return null
        val cleanTags = whitelistTags(event.getTags(), enforcedChannel)
        event.setTags(if (cleanTags.isEmpty()) null else cleanTags)
        event.getExceptions()?.let { list ->
            event.setExceptions(list.map { sanitizeException(it, inAppPrefixes) })
        }
        event.setThreads(null)
        event.setUser(null)
        event.setRequest(null)
        event.setBreadcrumbs(null)
        event.setExtras(null)
        event.getContexts().clear()
        event.setServerName(null)
        event.setModules(null)
        event.setEnvironment(null)
        event.setFingerprints(null)
        event.setLogger(null)
        event.setTransaction(null)
        event.setMessage(null)
        event.setSdk(null)
        event.setUnknown(null)
        event.getDebugMeta()?.let { dm -> event.setDebugMeta(sanitizeDebugMeta(dm)) }
        return event
    }
}

/**
 * Post-consent manual Android Sentry initialization and device-tier bridge.
 * Strictly zero Sentry initialization occurs at process or Activity startup.
 */
object Telemetry {
    private const val CHANNEL_NAME = "live_record/telemetry"
    private const val PROBE_TAG = "TELEMETRY_PROBE"

    @Volatile private var enabled = false
    @Volatile private var activeChannel: String? = null
    private val optionsSnapshot = mutableMapOf<String, Any>()

    fun register(activity: Activity, messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL_NAME).setMethodCallHandler { call, result ->
            val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any>()
            when (call.method) {
                "nativeIsEnabled" -> result.success(enabled && Sentry.isEnabled())
                "nativeInit" -> result.success(startNativeSdk(activity.applicationContext, args))
                "nativeClose" -> {
                    closeNativeSdk()
                    result.success("closed")
                }
                "nativeFlush" -> {
                    val timeout = ((args["timeout"] as? Number)?.toLong() ?: 5L) * 1000L
                    if (Sentry.isEnabled()) Sentry.flush(timeout)
                    result.success("flushed")
                }
                "nativeDeviceInfo" -> result.success(collectDeviceInfo(activity.applicationContext))
                // Test-only harness methods: strictly unavailable unless both DEBUG and LR_TELEMETRY_TEST_MODE=true.
                "getScenario" -> {
                    if (BuildConfig.DEBUG && BuildConfig.TELEMETRY_TEST_MODE) {
                        result.success(activity.intent?.getStringExtra("telemetryScenario") ?: "")
                    } else {
                        result.success("")
                    }
                }
                "appendProbe" -> {
                    if (BuildConfig.DEBUG && BuildConfig.TELEMETRY_TEST_MODE) {
                        appendProbe(activity.applicationContext, args["line"] as? String ?: "")
                    }
                    result.success(null)
                }
                "nativeProbe" -> {
                    if (BuildConfig.DEBUG && BuildConfig.TELEMETRY_TEST_MODE) {
                        result.success(probeNativeSdk())
                    } else {
                        result.notImplemented()
                    }
                }
                "nativeCanary" -> {
                    if (BuildConfig.DEBUG && BuildConfig.TELEMETRY_TEST_MODE) {
                        result.success(runNativeCanary(args))
                    } else {
                        result.notImplemented()
                    }
                }
                "nativeCrashJava" -> {
                    if (BuildConfig.DEBUG && BuildConfig.TELEMETRY_TEST_MODE) {
                        val msg = args["message"] as? String ?: "synthetic-native-crash"
                        result.success("crashing")
                        Handler(Looper.getMainLooper()).post {
                            throw RuntimeException(msg)
                        }
                    } else {
                        result.notImplemented()
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun startNativeSdk(context: Context, args: Map<*, *>): String {
        val dsn = (args["dsn"] as? String).orEmpty().trim()
        if (dsn.isEmpty()) return "error:empty-dsn"
        val release = (args["release"] as? String).orEmpty().ifEmpty { "alldayrec@${DeviceLog.version}" }
        val dist = (args["dist"] as? String).orEmpty().ifEmpty { "0" }
        val environment = (args["environment"] as? String).orEmpty().ifEmpty { "production" }
        val channel = (args["channel"] as? String)?.takeIf { it in TelemetrySanitizer.ALLOWED_CHANNELS }
        @Suppress("UNCHECKED_CAST")
        val rawTags = (args["tags"] as? Map<*, *>)
            ?.entries
            ?.mapNotNull { (k, v) -> if (k is String && v is String) k to v else null }
            ?.toMap()
        val cleanTags = TelemetrySanitizer.whitelistTags(rawTags, channel)

        activeChannel = channel
        enabled = true

        val inAppPrefixes = buildSet {
            add("com.suyiiyii.live_record")
            if (context.packageName.isNotBlank()) add(context.packageName)
        }

        if (!Sentry.isEnabled()) {
            SentryAndroid.init(context.applicationContext) { options: SentryAndroidOptions ->
                options.setDsn(dsn)
                options.setRelease(release)
                options.setDist(dist)
                options.setEnvironment(environment)
                options.setDebug(false)

                // Table B (design v5 §4.2 + POC audit): explicitly disable every default collector.
                options.setSendDefaultPii(false)
                options.setEnableAutoSessionTracking(false)
                options.setAnrEnabled(false)
                options.setEnableScopeSync(false)
                options.setSendClientReports(false)
                options.setAttachStacktrace(false)
                options.setAttachThreads(false)
                options.setAttachServerName(false)
                options.setMaxBreadcrumbs(0)
                options.enableAllAutoBreadcrumbs(false)
                options.setEnableAutoActivityLifecycleTracing(false)
                options.setEnableFramesTracking(false)
                options.setEnableRootCheck(false)
                options.setEnablePerformanceV2(false)
                options.setEnableActivityLifecycleTracingAutoFinish(false)
                options.setEnableAutoTraceIdGeneration(false)
                options.setEnableSpotlight(false)
                options.setTombstoneEnabled(false)
                options.setReportHistoricalTombstones(false)
                options.setAttachRawTombstone(false)
                options.setEnableActivityLifecycleBreadcrumbs(false)
                options.setEnableAppLifecycleBreadcrumbs(false)
                options.setEnableAnrWarningBreadcrumbs(false)
                options.setEnableSystemEventBreadcrumbs(false)
                options.setEnableAppComponentBreadcrumbs(false)
                options.setEnableNetworkEventBreadcrumbs(false)
                options.setEnableSystemEventBreadcrumbsExtras(false)
                options.sessionReplay.setSessionSampleRate(0.0)
                options.sessionReplay.setOnErrorSampleRate(0.0)
                options.sessionReplay.setTrackConfiguration(false)
                options.setTracesSampleRate(null)
                options.setEnableNdk(true)
                options.setEnableNdkAppHangTracking(false)
                options.setAttachScreenshot(false)
                options.setAttachViewHierarchy(false)
                options.setCollectAdditionalContext(false)
                options.setEnableScopePersistence(false)
                options.setSendModules(false)

                // Mark our own packages as in-app so release R8 frames group correctly.
                for (prefix in inAppPrefixes) {
                    options.addInAppInclude(prefix)
                }

                // Hard blocks for native logger and metrics bypasses.
                options.logs.setEnabled(false)
                options.logs.setBeforeSend(object : SentryOptions.Logs.BeforeSendLogCallback {
                    override fun execute(event: io.sentry.SentryLogEvent): io.sentry.SentryLogEvent? = null
                })
                options.metrics.setEnabled(false)
                options.metrics.setBeforeSend(object : SentryOptions.Metrics.BeforeSendMetricCallback {
                    override fun execute(
                        event: io.sentry.SentryMetricsEvent,
                        hint: io.sentry.Hint,
                    ): io.sentry.SentryMetricsEvent? = null
                })

                options.setBeforeSend(SentryOptions.BeforeSendCallback { event, _ ->
                    TelemetrySanitizer.sanitizeEvent(event, enabled, activeChannel, inAppPrefixes)
                })

                // PR2 requirement: manual native init bypasses sentry_flutter auto-init;
                // configure R8 ProGuard UUID after configureFlutterEngine when applicationContext is ready.
                SentryFlutterPlugin.setupProguardUuid(options)

                optionsSnapshot["sendDefaultPii"] = options.isSendDefaultPii
                optionsSnapshot["enableAutoSessionTracking"] = options.isEnableAutoSessionTracking
                optionsSnapshot["anrEnabled"] = options.isAnrEnabled
                optionsSnapshot["enableScopeSync"] = options.isEnableScopeSync
                optionsSnapshot["sendClientReports"] = options.isSendClientReports
                optionsSnapshot["attachStacktrace"] = options.isAttachStacktrace
                optionsSnapshot["attachThreads"] = options.isAttachThreads
                optionsSnapshot["maxBreadcrumbs"] = options.getMaxBreadcrumbs()
                optionsSnapshot["tracesSampleRateIsNull"] = options.getTracesSampleRate() == null
                optionsSnapshot["enableNdk"] = options.isEnableNdk
                optionsSnapshot["enableAutoActivityLifecycleTracing"] = options.isEnableAutoActivityLifecycleTracing
                optionsSnapshot["enableFramesTracking"] = options.isEnableFramesTracking
                optionsSnapshot["enableRootCheck"] = options.isEnableRootCheck
                optionsSnapshot["logsEnabled"] = options.logs.isEnabled
                optionsSnapshot["logsBeforeSendSet"] = options.logs.getBeforeSend() != null
                optionsSnapshot["metricsEnabled"] = options.metrics.isEnabled
                optionsSnapshot["metricsBeforeSendSet"] = options.metrics.getBeforeSend() != null
                optionsSnapshot["beforeSendSet"] = options.getBeforeSend() != null
            }
        }

        Sentry.configureScope { scope ->
            for ((k, v) in cleanTags) {
                scope.setTag(k, v)
            }
        }
        return "ok"
    }

    private fun closeNativeSdk() {
        enabled = false
        if (Sentry.isEnabled()) {
            Sentry.close()
        }
    }

    private fun collectDeviceInfo(context: Context): Map<String, Any?> {
        val am = context.getSystemService(ActivityManager::class.java)
        val memInfo = ActivityManager.MemoryInfo()
        am?.getMemoryInfo(memInfo)
        val ramTier = if (memInfo.totalMem > 0L) TelemetrySanitizer.ramTier(memInfo.totalMem) else "le_4g"
        val pssMb = Debug.getPss() / 1024L
        val memBucket = (((pssMb + 8L) / 16L) * 16L).toInt().coerceAtLeast(0)
        val thermal = try {
            context.getSystemService(PowerManager::class.java)?.currentThermalStatus?.coerceIn(0, 10)
        } catch (_: Throwable) {
            null
        }
        val exits = mutableMapOf<String, Int>()
        if (Build.VERSION.SDK_INT >= 30 && am != null) {
            try {
                for (info in am.getHistoricalProcessExitReasons(null, 0, 16)) {
                    if (info.processName != context.packageName) continue
                    val token = when (info.reason) {
                        3 -> "low_memory"
                        4 -> "crash"
                        5 -> "native_crash"
                        6 -> "anr"
                        9 -> "excessive_resource"
                        10 -> "user_requested"
                        else -> "other"
                    }
                    exits[token] = (exits[token] ?: 0) + 1
                }
            } catch (_: Throwable) {}
        }
        return mapOf(
            "osMajor" to TelemetrySanitizer.parseOsMajor(Build.VERSION.RELEASE),
            "deviceRamTier" to ramTier,
            "memPeakMbBucket" to memBucket,
            "thermalPeak" to thermal,
            "exitReasonCounts" to exits,
        )
    }

    private fun appendProbe(context: Context, line: String) {
        Log.i(PROBE_TAG, line)
        try {
            File(context.filesDir, "telemetry_probe.log").appendText("$line\n")
        } catch (e: Exception) {
            Log.e(PROBE_TAG, "appendProbe failed", e)
        }
    }

    private fun probeNativeSdk(): Map<String, Any> {
        val scopeTags = mutableMapOf<String, String>()
        if (Sentry.isEnabled()) {
            Sentry.configureScope { scope -> scopeTags.putAll(scope.getTags()) }
        }
        return mapOf(
            "platform" to "android",
            "enabled" to enabled,
            "isEnabled" to Sentry.isEnabled(),
            "options" to optionsSnapshot.toMap(),
            "scopeTags" to scopeTags,
        )
    }

    private fun runNativeCanary(args: Map<*, *>): Map<String, Any> {
        val secret = args["canaryKey"] as? String ?: "canary-value"
        val path = args["path"] as? String ?: "/canary-path/recording.m4a"
        val person = args["person"] as? String ?: "canary-person"
        val userId = args["userId"] as? String ?: "canary-user-id"
        val email = args["email"] as? String ?: "canary-email"
        val tag = args["tag"] as? String ?: "canary-tag-value"
        val extra = args["extra"] as? String ?: "canary-extra-value"
        val ctx = args["context"] as? String ?: "canary-context-value"
        val crumbMsg = args["breadcrumb"] as? String ?: "canary-breadcrumb-msg"
        val message = args["message"] as? String ?: "canary-exception-message"
        val logMsg = args["log"] as? String ?: "canary-log-message"
        val metricKey = args["metric"] as? String ?: "canary-metric-key"

        val details = mutableMapOf<String, Any>()
        if (!Sentry.isEnabled()) {
            details["skipped"] = true
            return details
        }

        val user = User()
        user.setId(userId)
        user.setUsername(person)
        user.setName(person)
        user.setEmail(email)
        user.setData(mapOf("canary_key" to secret))

        Sentry.configureScope { scope ->
            scope.setUser(user)
            scope.setTag("canary_tag", tag)
            scope.setTag("canary_path", path)
            scope.setTag("daily_ephemeral_id", "0123456789abcdef")
            scope.setExtra("canary_extra", extra)
            scope.setContexts("canary_context", mapOf("canary" to ctx))
            val crumb = Breadcrumb(crumbMsg)
            crumb.setCategory("canary")
            crumb.setData("canary", secret)
            crumb.setLevel(SentryLevel.ERROR)
            scope.addBreadcrumb(crumb)
        }

        val eventId = Sentry.captureMessage("$message $secret $person $path")
        details["nativeCaptureEventId"] = eventId.toString()

        Sentry.logger().info("$logMsg $secret")
        Sentry.metrics().count(metricKey)
        details["logAndMetricCalled"] = true
        return details
    }
}
