// Post-consent manual iOS Sentry initialization and whole-event whitelist sanitizer (design §2.2 & §4.2).
// Strictly zero Sentry initialization occurs at process launch; Info.plist carries no SentryDSN.
import Flutter
import Foundation
import Sentry
import UIKit

enum Telemetry {
  private static let channelName = "live_record/telemetry"
  private static let allowedTagKeys: Set<String> = [
    "app_version",
    "build_number",
    "channel",
    "platform",
    "os_major",
    "device_ram_tier",
    "daily_ephemeral_id",
  ]
  private static let allowedChannels: Set<String> = [
    "app_store",
    "google_play",
    "github_apk",
    "testflight",
  ]
  private static let allowedRamTiers: Set<String> = [
    "le_4g",
    "6g",
    "8g",
    "ge_12g",
  ]

  private static let lock = NSLock()
  private static var enabled = false
  private static var activeChannel: String?
  private static var optionsSnapshot: [String: Any] = [:]

  static func register(_ messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: channelName, binaryMessenger: messenger).setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "nativeIsEnabled":
        lock.lock()
        let on = enabled && SentrySDK.isEnabled
        lock.unlock()
        result(on)
      case "nativeInit":
        result(startNativeSdk(args: args))
      case "nativeClose":
        closeNativeSdk()
        result("closed")
      case "nativeFlush":
        let timeout = args["timeout"] as? Double ?? 5.0
        if SentrySDK.isEnabled {
          SentrySDK.flush(timeout: timeout)
        }
        result("flushed")
      case "nativeDeviceInfo":
        result(collectDeviceInfo())
      case "getScenario":
        #if DEBUG
        result(testScenario())
        #else
        result("")
        #endif
      case "appendProbe":
        #if DEBUG
        if !testScenario().isEmpty {
          appendProbe(args["line"] as? String ?? "")
        }
        #endif
        result(nil)
      case "nativeProbe":
        #if DEBUG
        if !testScenario().isEmpty {
          result(probeNativeSdk())
        } else {
          result(FlutterMethodNotImplemented)
        }
        #else
        result(FlutterMethodNotImplemented)
        #endif
      case "nativeCanary":
        #if DEBUG
        if !testScenario().isEmpty {
          result(runNativeCanary(args: args))
        } else {
          result(FlutterMethodNotImplemented)
        }
        #else
        result(FlutterMethodNotImplemented)
        #endif
      case "nativeCrashNSException":
        #if DEBUG
        if !testScenario().isEmpty {
          triggerNSExceptionCrash(args: args)
        } else {
          result(FlutterMethodNotImplemented)
        }
        #else
        result(FlutterMethodNotImplemented)
        #endif
      case "nativeCrashSignal":
        #if DEBUG
        if !testScenario().isEmpty {
          triggerSignalCrash()
        } else {
          result(FlutterMethodNotImplemented)
        }
        #else
        result(FlutterMethodNotImplemented)
        #endif
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  // MARK: - Manual native init & close

  private static func startNativeSdk(args: [String: Any]) -> String {
    let dsn = (args["dsn"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !dsn.isEmpty else {
      return "error:empty-dsn"
    }
    let release = (args["release"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "alldayrec@\(DeviceLog.version)"
    let dist = (args["dist"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "0"
    let environment = (args["environment"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "production"
    let channelArg = (args["channel"] as? String).flatMap { allowedChannels.contains($0) ? $0 : nil }
    let rawTags = args["tags"] as? [String: String]
    let cleanTags = whitelistTags(rawTags, enforcedChannel: channelArg)

    lock.lock()
    activeChannel = channelArg
    enabled = true
    lock.unlock()

    if !SentrySDK.isEnabled {
      SentrySDK.start { options in
        options.dsn = dsn
        options.releaseName = release
        options.dist = dist
        options.environment = environment
        options.debug = false

        // Table B (design v5 §4.2 + POC audit): explicitly disable every default collector.
        options.sendDefaultPii = false
        options.enableCrashHandler = true
        options.enableAutoSessionTracking = false
        options.enableWatchdogTerminationTracking = false
        options.attachStacktrace = false
        options.attachAllThreads = false
        options.enableAppHangTracking = false
        options.enableAutoPerformanceTracing = false
        options.enableUIViewControllerTracing = false
        options.enableUserInteractionTracing = false
        options.enableSwizzling = false
        options.enableNetworkTracking = false
        options.enableNetworkBreadcrumbs = false
        options.enableCaptureFailedRequests = false
        options.enableAutoBreadcrumbTracking = false
        options.sendClientReports = false
        options.maxBreadcrumbs = 0
        options.tracesSampleRate = nil
        options.enableLogs = false
        options.enableMetrics = false
        options.enableMetricKit = false
        options.enableScopePersistence = false
        options.enablePersistingTracesWhenCrashing = false
        options.enablePreWarmedAppStartTracing = false
        options.enableStandaloneAppStartTracing = false
        options.enableTimeToFullDisplayTracing = false
        options.attachScreenshot = false
        options.attachViewHierarchy = false
        options.enableFileIOTracing = false
        options.enableCoreDataTracing = false
        options.enableDataSwizzling = false
        options.enableFileManagerSwizzling = false
        options.enableGraphQLOperationTracking = false
        options.enablePropagateTraceparent = false
        options.sessionReplay.sessionSampleRate = 0
        options.sessionReplay.onErrorSampleRate = 0
        options.beforeSendLog = { _ in nil }
        options.beforeSendMetric = { _ in nil }
        options.beforeSend = { event in
          Telemetry.whitelistEvent(event)
        }

        let snapshot: [String: Any] = [
          "dsnSet": options.dsn != nil,
          "sendDefaultPii": options.sendDefaultPii,
          "enableCrashHandler": options.enableCrashHandler,
          "enableAutoSessionTracking": options.enableAutoSessionTracking,
          "enableWatchdogTerminationTracking": options.enableWatchdogTerminationTracking,
          "attachStacktrace": options.attachStacktrace,
          "attachAllThreads": options.attachAllThreads,
          "enableAppHangTracking": options.enableAppHangTracking,
          "enableAutoPerformanceTracing": options.enableAutoPerformanceTracing,
          "enableUIViewControllerTracing": options.enableUIViewControllerTracing,
          "enableUserInteractionTracing": options.enableUserInteractionTracing,
          "enableSwizzling": options.enableSwizzling,
          "enableNetworkTracking": options.enableNetworkTracking,
          "enableNetworkBreadcrumbs": options.enableNetworkBreadcrumbs,
          "enableCaptureFailedRequests": options.enableCaptureFailedRequests,
          "enableAutoBreadcrumbTracking": options.enableAutoBreadcrumbTracking,
          "sendClientReports": options.sendClientReports,
          "maxBreadcrumbs": options.maxBreadcrumbs,
          "tracesSampleRateIsNil": options.tracesSampleRate == nil,
          "enableLogs": options.enableLogs,
          "enableMetrics": options.enableMetrics,
          "enableMetricKit": options.enableMetricKit,
          "enableScopePersistence": options.enableScopePersistence,
          "enablePersistingTracesWhenCrashing": options.enablePersistingTracesWhenCrashing,
          "enablePreWarmedAppStartTracing": options.enablePreWarmedAppStartTracing,
          "enableStandaloneAppStartTracing": options.enableStandaloneAppStartTracing,
          "enableTimeToFullDisplayTracing": options.enableTimeToFullDisplayTracing,
          "attachScreenshot": options.attachScreenshot,
          "attachViewHierarchy": options.attachViewHierarchy,
          "enableFileIOTracing": options.enableFileIOTracing,
          "enableCoreDataTracing": options.enableCoreDataTracing,
          "enableDataSwizzling": options.enableDataSwizzling,
          "enableFileManagerSwizzling": options.enableFileManagerSwizzling,
          "enableGraphQLOperationTracking": options.enableGraphQLOperationTracking,
          "enablePropagateTraceparent": options.enablePropagateTraceparent,
          "replaySessionSampleRate": Double(options.sessionReplay.sessionSampleRate),
          "replayOnErrorSampleRate": Double(options.sessionReplay.onErrorSampleRate),
          "beforeSendLogSet": options.beforeSendLog != nil,
          "beforeSendMetricSet": options.beforeSendMetric != nil,
        ]
        lock.lock()
        optionsSnapshot = snapshot
        lock.unlock()
      }
    }

    SentrySDK.configureScope { scope in
      for (k, v) in cleanTags {
        scope.setTag(value: v, key: k)
      }
    }
    return "ok"
  }

  private static func closeNativeSdk() {
    lock.lock()
    enabled = false
    lock.unlock()
    if SentrySDK.isEnabled {
      SentrySDK.close()
    }
  }

  // MARK: - Device tier info (pure local, zero network)

  private static func ramTier(physicalMemoryBytes: UInt64) -> String {
    let gb = Double(physicalMemoryBytes) / (1024.0 * 1024.0 * 1024.0)
    if gb <= 4.5 { return "le_4g" }
    if gb <= 6.5 { return "6g" }
    if gb <= 9.0 { return "8g" }
    return "ge_12g"
  }

  private static func collectDeviceInfo() -> [String: Any] {
    let info = ProcessInfo.processInfo
    let osMajor = max(1, min(99, info.operatingSystemVersion.majorVersion))
    let tier = ramTier(physicalMemoryBytes: info.physicalMemory)
    let thermal = max(0, min(10, info.thermalState.rawValue))
    return [
      "osMajor": osMajor,
      "deviceRamTier": tier,
      "thermalPeak": thermal,
    ]
  }

  // MARK: - Whole-event whitelist reconstruction

  private static func stripPath(_ value: String?) -> String? {
    guard let value = value, !value.isEmpty else { return nil }
    let normalized = value.replacingOccurrences(of: "\\", with: "/")
    let parts = normalized.split(separator: "/", omittingEmptySubsequences: false)
    guard let last = parts.last, !last.isEmpty else { return nil }
    return String(last)
  }

  private static func safeIdentifier(_ value: String?) -> String? {
    guard let value = value, !value.isEmpty else { return nil }
    let candidate: String?
    if value.contains("/") || value.contains("\\") ||
      value.range(of: "^[A-Za-z]:", options: .regularExpression) != nil {
      candidate = stripPath(value)
    } else {
      candidate = value
    }
    guard let clean = candidate, !clean.isEmpty,
      clean.range(of: "^[A-Za-z0-9_.:$<>\\-]+$", options: .regularExpression) != nil else {
      return nil
    }
    return clean
  }

  private static func tagValueAllowed(_ key: String, _ value: String) -> Bool {
    let safeValue = value.range(of: "^[0-9A-Za-z._+-]{1,32}$", options: .regularExpression) != nil
    switch key {
    case "app_version", "build_number":
      return safeValue
    case "channel":
      return allowedChannels.contains(value)
    case "platform":
      return value == "ios" || value == "android"
    case "os_major":
      return value.range(of: "^[0-9]{1,3}$", options: .regularExpression) != nil
    case "device_ram_tier":
      return allowedRamTiers.contains(value)
    case "daily_ephemeral_id":
      return value.range(of: "^[0-9a-f]{16}$", options: .regularExpression) != nil
    default:
      return false
    }
  }

  private static func whitelistTags(_ tags: [String: String]?, enforcedChannel: String?) -> [String: String] {
    var out: [String: String] = [:]
    if let tags = tags {
      for (key, value) in tags where allowedTagKeys.contains(key) && tagValueAllowed(key, value) {
        out[key] = value
      }
    }
    if let enforcedChannel = enforcedChannel, allowedChannels.contains(enforcedChannel) {
      out["channel"] = enforcedChannel
    }
    if out["channel"] == "testflight" || enforcedChannel == "testflight" {
      out.removeValue(forKey: "daily_ephemeral_id")
    }
    return out
  }

  private static func sanitizeFrame(_ frame: Frame, executableName: String?) -> Frame {
    let out = Frame()
    let pkg = safeIdentifier(frame.package)
    let mod = safeIdentifier(frame.module)
    out.symbolAddress = frame.symbolAddress
    out.function = safeIdentifier(frame.function)
    out.module = mod
    out.package = pkg
    out.imageAddress = frame.imageAddress
    out.platform = frame.platform
    out.instructionAddress = frame.instructionAddress
    if let inApp = frame.inApp {
      out.inApp = inApp
    } else if let exec = executableName, pkg == exec || mod == exec || pkg == "Runner" || mod == "Runner" {
      out.inApp = NSNumber(value: true)
    }
    out.fileName = stripPath(frame.fileName)
    out.lineNumber = frame.lineNumber
    out.columnNumber = frame.columnNumber
    // Intentionally dropped: contextLine, preContext, postContext, vars, parentIndex, sampleCount, stackStart.
    return out
  }

  private static func fallbackThreadStacktrace(
    for exception: Exception,
    threads: [SentryThread]?
  ) -> SentryStacktrace? {
    guard let threads = threads, !threads.isEmpty else { return nil }
    if let tid = exception.threadId,
       let matched = threads.first(where: { thread in
         guard thread.threadId == tid, let st = thread.stacktrace else { return false }
         return !st.frames.isEmpty
       }) {
      return matched.stacktrace
    }
    if let crashed = threads.first(where: { thread in
      guard thread.crashed?.boolValue == true, let st = thread.stacktrace else { return false }
      return !st.frames.isEmpty
    }) {
      return crashed.stacktrace
    }
    return nil
  }

  private static func sanitizeException(
    _ exception: Exception,
    threads: [SentryThread]?,
    executableName: String?
  ) -> Exception {
    let cleanType = safeIdentifier(exception.type) ?? "Error"
    let out = Exception(value: "", type: cleanType)
    out.type = cleanType
    out.value = ""
    out.module = safeIdentifier(exception.module)
    // Intentionally dropped: threadId, mechanism.description, data.
    let sourceStacktrace: SentryStacktrace?
    if let st = exception.stacktrace, !st.frames.isEmpty {
      sourceStacktrace = st
    } else {
      sourceStacktrace = fallbackThreadStacktrace(for: exception, threads: threads)
    }
    if let st = sourceStacktrace {
      let frames = st.frames.map { sanitizeFrame($0, executableName: executableName) }
      out.stacktrace = SentryStacktrace(frames: frames, registers: [:])
    }
    if let mech = exception.mechanism {
      let cleanMech = Mechanism(type: mech.type)
      cleanMech.handled = mech.handled
      cleanMech.synthetic = mech.synthetic
      out.mechanism = cleanMech
    }
    return out
  }

  private static func sanitizeDebugMeta(_ images: [DebugMeta]) -> [DebugMeta] {
    return images.map { image in
      let out = DebugMeta()
      out.debugID = image.debugID
      out.type = image.type
      out.imageSize = image.imageSize
      out.imageAddress = image.imageAddress
      out.imageVmAddress = image.imageVmAddress
      out.codeFile = stripPath(image.codeFile)
      return out
    }
  }

  private static func whitelistEvent(_ event: Event) -> Event? {
    lock.lock()
    let isEnabled = enabled
    let channel = activeChannel
    lock.unlock()
    guard isEnabled else { return nil }

    let execName = Bundle.main.object(forInfoDictionaryKey: "CFBundleExecutable") as? String
    let out = Event()
    out.eventId = event.eventId
    out.timestamp = event.timestamp
    out.platform = event.platform
    out.level = event.level
    out.releaseName = event.releaseName
    out.dist = event.dist
    out.tags = whitelistTags(event.tags, enforcedChannel: channel)
    if let exceptions = event.exceptions {
      out.exceptions = exceptions.map {
        sanitizeException($0, threads: event.threads, executableName: execName)
      }
    }
    if let debugMeta = event.debugMeta {
      out.debugMeta = sanitizeDebugMeta(debugMeta)
    }
    return out
  }

  // MARK: - Debug-only test harness (never compiled into Release builds)

  #if DEBUG
  private static func testScenario() -> String {
    let args = ProcessInfo.processInfo.arguments
    if let idx = args.firstIndex(of: "-telemetryScenario"), idx + 1 < args.count {
      return args[idx + 1]
    }
    return ""
  }

  private static func appendProbe(_ line: String) {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let url = docs.appendingPathComponent("telemetry_probe.log")
    let data = (line + "\n").data(using: .utf8)!
    if FileManager.default.fileExists(atPath: url.path) {
      if let fh = try? FileHandle(forWritingTo: url) {
        fh.seekToEndOfFile()
        fh.write(data)
        fh.closeFile()
      }
    } else {
      try? data.write(to: url)
    }
    NSLog("TELEMETRY_PROBE %@", line)
  }

  private static func probeNativeSdk() -> [String: Any] {
    var scopeTags: [String: String] = [:]
    if SentrySDK.isEnabled {
      SentrySDK.configureScope { scope in
        if let tags = scope.serialize()["tags"] as? [String: String] {
          scopeTags = tags
        }
      }
    }
    lock.lock()
    let on = enabled
    let snap = optionsSnapshot
    lock.unlock()
    return [
      "platform": "ios",
      "enabled": on,
      "isEnabled": SentrySDK.isEnabled,
      "lastRunStatus": String(describing: SentrySDK.lastRunStatus),
      "options": snap,
      "scopeTags": scopeTags,
    ]
  }

  private static func runNativeCanary(args: [String: Any]) -> [String: Any] {
    guard SentrySDK.isEnabled else { return ["skipped": true] }
    let secret = args["canaryKey"] as? String ?? "canary-value"
    let path = args["path"] as? String ?? "/canary-path/recording.m4a"
    let person = args["person"] as? String ?? "canary-person"
    let userId = args["userId"] as? String ?? "canary-user-id"
    let email = args["email"] as? String ?? "canary-email"
    let tag = args["tag"] as? String ?? "canary-tag-value"
    let extra = args["extra"] as? String ?? "canary-extra-value"
    let ctx = args["context"] as? String ?? "canary-context-value"
    let crumbMsg = args["breadcrumb"] as? String ?? "canary-breadcrumb-msg"
    let message = args["message"] as? String ?? "canary-exception-message"
    let logMsg = args["log"] as? String ?? "canary-log-message"
    let metricKey = args["metric"] as? String ?? "canary-metric-key"

    let canaryUser = User(userId: userId)
    canaryUser.username = person
    canaryUser.name = person
    canaryUser.email = email
    canaryUser.data = ["canary_key": secret]

    SentrySDK.configureScope { scope in
      scope.setUser(canaryUser)
      scope.setTag(value: tag, key: "canary_tag")
      scope.setTag(value: path, key: "canary_path")
      scope.setTag(value: "0123456789abcdef", key: "daily_ephemeral_id")
      scope.setExtra(value: extra, key: "canary_extra")
      scope.setContext(value: ["canary": ctx], key: "canary_context")
      let crumb = Breadcrumb(level: .error, category: "canary-category")
      crumb.message = crumbMsg
      crumb.setData(value: secret, key: "canary_data")
      scope.addBreadcrumb(crumb)
    }

    let eventId = SentrySDK.capture(message: "\(message) \(secret) \(person) \(path)")
    SentrySDK.logger.info("\(logMsg) \(secret)", attributes: [
      "canary_attr": secret,
      "canary_path": path,
    ])
    SentrySDK.metrics.count(metricKey, value: 1)
    return [
      "nativeCaptureEventId": eventId.sentryIdString,
      "logAndMetricCalled": true,
    ]
  }

  private static func triggerNSExceptionCrash(args: [String: Any]) {
    let secret = args["canaryKey"] as? String ?? "canary-value"
    let path = args["path"] as? String ?? "/canary-path/recording.m4a"
    let person = args["person"] as? String ?? "canary-person"
    let message = args["message"] as? String ?? "canary-exception-message"
    let exception = NSException(
      name: NSExceptionName("TelemetrySyntheticException"),
      reason: "\(message) \(secret) \(person) \(path)",
      userInfo: ["canary": secret, "path": path, "person": person]
    )
    exception.raise()
  }

  private static func triggerSignalCrash() {
    let badPointer = UnsafeMutablePointer<Int>(bitPattern: 0x1)!
    badPointer.pointee = 1
  }
  #endif
}
