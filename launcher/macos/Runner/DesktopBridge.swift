import Cocoa
import FlutterMacOS
import IOKit.pwr_mgt
import ServiceManagement
import UserNotifications

/// Native macOS host bridge for AllDayRec Launcher.
///
/// Handles menu bar tray (NSStatusItem), close-to-tray window lifecycle,
/// sleep prevention (IOPMAssertion), launch-at-login (SMAppService / LaunchAgent),
/// system notifications (UNUserNotificationCenter), and NSWorkspace helpers.
final class DesktopBridge: NSObject, NSWindowDelegate, UNUserNotificationCenterDelegate {
  static let channelName = "com.alldayrec.launcher/desktop"
  private static let launchAgentLabel = "com.alldayrec.launcher"
  private static let pairingCategoryId = "ALLDAYREC_PAIRING_REQUEST"
  private static let pairingAllowActionId = "ALLOW_PAIRING"
  private static let pairingRejectActionId = "REJECT_PAIRING"

  private let channel: FlutterMethodChannel
  private weak var window: NSWindow?

  private var statusItem: NSStatusItem?
  private var closeToTray: Bool = true
  private var isTerminating: Bool = false
  private var pendingQuitReply: Bool = false

  private var sleepAssertionID: IOPMAssertionID = 0
  private var hasSleepAssertion: Bool = false

  // Cached tray state for dynamic menu rendering
  private var trayStatus: String = "stopped"
  private var trayStatusLabel: String = "已停止"
  private var trayUptime: String = ""
  private var trayPendingCount: Int = 0
  private var trayPairingCount: Int = 0
  private var trayCanStart: Bool = true

  private var notificationsSetup: Bool = false

  init(window: NSWindow, messenger: FlutterBinaryMessenger) {
    self.window = window
    self.channel = FlutterMethodChannel(
      name: DesktopBridge.channelName,
      binaryMessenger: messenger
    )
    super.init()

    window.delegate = self
    channel.setMethodCallHandler(handleMethodCall)
    setupTray()
    setupNotifications()
  }

  // MARK: - Window & Termination Lifecycle

  func showWindow() {
    DispatchQueue.main.async {
      guard let window = self.window else { return }
      NSApp.setActivationPolicy(.regular)
      window.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
    }
  }

  func hideWindow() {
    DispatchQueue.main.async {
      self.window?.orderOut(nil)
    }
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if closeToTray && !isTerminating {
      sender.orderOut(nil)
      return false
    }
    return true
  }

  func requestQuitFromApp() -> NSApplication.TerminateReply {
    if isTerminating {
      return .terminateNow
    }
    pendingQuitReply = true
    emitTrayAction("quit")
    // Safety fallback so macOS logout/quit never hangs indefinitely if Dart is unresponsive.
    // Must exceed ServerSupervisor.gracefulStopTimeout (12s) so SIGTERM completes cleanly.
    DispatchQueue.main.asyncAfter(deadline: .now() + 15.0) { [weak self] in
      guard let self = self, self.pendingQuitReply else { return }
      self.completeTermination()
    }
    return .terminateLater
  }

  private func completeTermination() {
    releaseSleepAssertion()
    isTerminating = true
    if pendingQuitReply {
      pendingQuitReply = false
      NSApp.reply(toApplicationShouldTerminate: true)
    } else {
      NSApp.terminate(nil)
    }
  }

  // MARK: - MethodChannel Handler

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "updateTray":
      trayStatus = args["status"] as? String ?? "stopped"
      trayStatusLabel = args["statusLabel"] as? String ?? "已停止"
      trayUptime = args["uptime"] as? String ?? ""
      trayPendingCount = args["pendingRecordings"] as? Int ?? 0
      trayPairingCount = args["pendingPairings"] as? Int ?? 0
      trayCanStart = args["canStart"] as? Bool ?? true
      refreshTray()
      result(nil)

    case "showWindow":
      showWindow()
      result(nil)

    case "hideWindow":
      hideWindow()
      result(nil)

    case "setCloseToTray":
      closeToTray = args["enabled"] as? Bool ?? true
      result(nil)

    case "quitApp":
      result(nil)
      DispatchQueue.main.async {
        self.completeTermination()
      }

    case "isAutoStartEnabled":
      result(isAutoStartEnabled())

    case "setAutoStart":
      let enabled = args["enabled"] as? Bool ?? false
      do {
        try setAutoStart(enabled: enabled)
        result(true)
      } catch {
        result(FlutterError(
          code: "AUTOSTART_ERROR",
          message: error.localizedDescription,
          details: nil
        ))
      }

    case "setPreventSleep":
      let enabled = args["enabled"] as? Bool ?? false
      let reason = args["reason"] as? String ?? "AllDayRec server is running"
      if enabled {
        acquireSleepAssertion(reason: reason)
      } else {
        releaseSleepAssertion()
      }
      result(hasSleepAssertion)

    case "requestNotificationPermission":
      requestNotificationPermission(result: result)

    case "showPairingNotification":
      let requestId = args["requestId"] as? String ?? ""
      let deviceName = args["deviceName"] as? String ?? "手机设备"
      let code = args["verificationCode"] as? String ?? ""
      showPairingNotification(requestId: requestId, deviceName: deviceName, code: code, result: result)

    case "clearPairingNotification":
      if let requestId = args["requestId"] as? String, !requestId.isEmpty {
        clearPairingNotification(requestId: requestId)
      }
      result(nil)

    case "openUrl":
      guard let urlString = args["url"] as? String, let url = URL(string: urlString) else {
        result(false)
        return
      }
      result(NSWorkspace.shared.open(url))

    case "revealPath":
      guard let path = args["path"] as? String, !path.isEmpty else {
        result(false)
        return
      }
      let url = URL(fileURLWithPath: path)
      var isDir: ObjCBool = false
      if FileManager.default.fileExists(atPath: path, isDirectory: &isDir) {
        if isDir.boolValue {
          result(NSWorkspace.shared.open(url))
        } else {
          NSWorkspace.shared.activateFileViewerSelecting([url])
          result(true)
        }
      } else {
        result(false)
      }

    case "getRuntimeInfo":
      let bundledFfmpeg = Bundle.main.resourceURL?
        .appendingPathComponent("bin/ffmpeg").path ?? ""
      let bundledServer = Bundle.main.resourceURL?
        .appendingPathComponent("server/alldayrec").path ?? ""
      let appSupport = FileManager.default.urls(
        for: .applicationSupportDirectory,
        in: .userDomainMask
      ).first?.appendingPathComponent("alldayrec").path ?? ""
      result([
        "platform": "macos",
        "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
        "bundlePath": Bundle.main.bundlePath,
        "bundledFfmpegPath": bundledFfmpeg,
        "bundledServerPath": bundledServer,
        "defaultDataDir": appSupport,
      ])

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Menu Bar Tray (NSStatusItem)

  private func setupTray() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    statusItem = item
    refreshTray()
  }

  private func refreshTray() {
    DispatchQueue.main.async {
      guard let item = self.statusItem else { return }
      if let button = item.button {
        let symbolName: String
        switch self.trayStatus {
        case "running", "externalRunning":
          symbolName = self.trayPairingCount > 0
            ? "waveform.badge.exclamationmark"
            : "waveform.circle.fill"
        case "setupRequired":
          symbolName = "gearshape.circle.fill"
        case "failed", "error", "portConflict":
          symbolName = "exclamationmark.triangle.fill"
        case "starting", "restarting", "updating":
          symbolName = "arrow.triangle.2.circlepath.circle"
        default:
          symbolName = "waveform.circle"
        }
        if let image = NSImage(
          systemSymbolName: symbolName,
          accessibilityDescription: "AllDayRec"
        ) {
          image.isTemplate = true
          button.image = image
        } else {
          button.title = "ADR"
        }
        button.title = self.trayPairingCount > 0 ? " \(self.trayPairingCount)" : ""
        button.toolTip = "AllDayRec · \(self.trayStatusLabel)"
      }

      let menu = NSMenu()

      let statusLine = self.trayUptime.isEmpty
        ? "AllDayRec · \(self.trayStatusLabel)"
        : "AllDayRec · \(self.trayStatusLabel) (\(self.trayUptime))"
      let header = NSMenuItem(title: statusLine, action: nil, keyEquivalent: "")
      header.isEnabled = false
      menu.addItem(header)

      if self.trayPendingCount > 0 {
        let pendingItem = NSMenuItem(
          title: "待处理录音：\(self.trayPendingCount) 条",
          action: nil,
          keyEquivalent: ""
        )
        pendingItem.isEnabled = false
        menu.addItem(pendingItem)
      }

      if self.trayPairingCount > 0 {
        let pairItem = NSMenuItem(
          title: "有 \(self.trayPairingCount) 个手机连接请求（点击处理）",
          action: #selector(self.onTrayOpenWindow),
          keyEquivalent: ""
        )
        pairItem.target = self
        menu.addItem(pairItem)
      }

      menu.addItem(NSMenuItem.separator())

      let showItem = NSMenuItem(
        title: "显示管理窗口",
        action: #selector(self.onTrayOpenWindow),
        keyEquivalent: ""
      )
      showItem.target = self
      menu.addItem(showItem)

      let openWebItem = NSMenuItem(
        title: "打开网页",
        action: #selector(self.onTrayOpenWeb),
        keyEquivalent: ""
      )
      openWebItem.target = self
      menu.addItem(openWebItem)

      let connectItem = NSMenuItem(
        title: "连接手机",
        action: #selector(self.onTrayConnectPhone),
        keyEquivalent: ""
      )
      connectItem.target = self
      menu.addItem(connectItem)

      menu.addItem(NSMenuItem.separator())

      let toggleTitle = self.trayCanStart ? "启动服务" : "停止服务"
      let toggleItem = NSMenuItem(
        title: toggleTitle,
        action: #selector(self.onTrayToggleService),
        keyEquivalent: ""
      )
      toggleItem.target = self
      menu.addItem(toggleItem)

      let logsItem = NSMenuItem(
        title: "查看日志",
        action: #selector(self.onTrayOpenLogs),
        keyEquivalent: ""
      )
      logsItem.target = self
      menu.addItem(logsItem)

      let updateItem = NSMenuItem(
        title: "检查更新…",
        action: #selector(self.onTrayCheckUpdates),
        keyEquivalent: ""
      )
      updateItem.target = self
      menu.addItem(updateItem)

      menu.addItem(NSMenuItem.separator())

      let quitItem = NSMenuItem(
        title: "退出 AllDayRec",
        action: #selector(self.onTrayQuit),
        keyEquivalent: "q"
      )
      quitItem.target = self
      menu.addItem(quitItem)

      item.menu = menu
    }
  }

  private func emitTrayAction(_ action: String) {
    DispatchQueue.main.async {
      self.channel.invokeMethod("onTrayAction", arguments: ["action": action])
    }
  }

  @objc private func onTrayOpenWindow() {
    showWindow()
    emitTrayAction("openWindow")
  }

  @objc private func onTrayOpenWeb() {
    emitTrayAction("openWeb")
  }

  @objc private func onTrayConnectPhone() {
    emitTrayAction("connectPhone")
  }

  @objc private func onTrayToggleService() {
    emitTrayAction("toggleService")
  }

  @objc private func onTrayOpenLogs() {
    showWindow()
    emitTrayAction("openLogs")
  }

  @objc private func onTrayCheckUpdates() {
    showWindow()
    emitTrayAction("checkUpdates")
  }

  @objc private func onTrayQuit() {
    emitTrayAction("quit")
  }

  // MARK: - Prevent Sleep (IOKit)

  private func acquireSleepAssertion(reason: String) {
    if hasSleepAssertion {
      return
    }
    var assertionID: IOPMAssertionID = 0
    let result = IOPMAssertionCreateWithName(
      kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
      IOPMAssertionLevel(kIOPMAssertionLevelOn),
      reason as CFString,
      &assertionID
    )
    if result == kIOReturnSuccess {
      sleepAssertionID = assertionID
      hasSleepAssertion = true
    }
  }

  private func releaseSleepAssertion() {
    guard hasSleepAssertion else { return }
    IOPMAssertionRelease(sleepAssertionID)
    sleepAssertionID = 0
    hasSleepAssertion = false
  }

  // MARK: - Launch at Login (SMAppService + LaunchAgent fallback)

  private var launchAgentURL: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/LaunchAgents")
      .appendingPathComponent("\(DesktopBridge.launchAgentLabel).plist")
  }

  private func isAutoStartEnabled() -> Bool {
    if #available(macOS 13.0, *) {
      if SMAppService.mainApp.status == .enabled {
        return true
      }
    }
    return FileManager.default.fileExists(atPath: launchAgentURL.path)
  }

  private func setAutoStart(enabled: Bool) throws {
    if #available(macOS 13.0, *), Bundle.main.bundleURL.pathExtension == "app" {
      do {
        if enabled {
          try SMAppService.mainApp.register()
          try? FileManager.default.removeItem(at: launchAgentURL)
          return
        } else {
          if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
            try SMAppService.mainApp.unregister()
          }
          try? FileManager.default.removeItem(at: launchAgentURL)
          return
        }
      } catch let nsError as NSError {
        // Respect user refusal / approval requirement in System Settings; never bypass
        // SMAppService policy by silently writing a LaunchAgent plist.
        let status = SMAppService.mainApp.status
        if status == .requiresApproval || nsError.code == Int(EPERM) || nsError.code == Int(EACCES) {
          throw NSError(
            domain: "com.alldayrec.launcher",
            code: nsError.code,
            userInfo: [
              NSLocalizedDescriptionKey: "请在「系统设置 → 通用 → 登录项」中允许 AllDayRec 开机启动。",
            ]
          )
        }
        // Only fall back to per-user LaunchAgent when SMAppService is unavailable for
        // an unsigned/dev bundle outside standard macOS registration.
      }
    }

    if enabled {
      let dir = launchAgentURL.deletingLastPathComponent()
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let executable = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? ""
      let plist: [String: Any] = [
        "Label": DesktopBridge.launchAgentLabel,
        "ProgramArguments": [executable],
        "RunAtLoad": true,
        "KeepAlive": false,
      ]
      let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
      try data.write(to: launchAgentURL, options: .atomic)
    } else {
      if FileManager.default.fileExists(atPath: launchAgentURL.path) {
        try FileManager.default.removeItem(at: launchAgentURL)
      }
    }
  }

  // MARK: - System Notifications (UNUserNotificationCenter)

  private func canUseNotificationCenter() -> Bool {
    return Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
  }

  private func setupNotifications() {
    guard canUseNotificationCenter(), !notificationsSetup else { return }
    let center = UNUserNotificationCenter.current()
    center.delegate = self

    let allowAction = UNNotificationAction(
      identifier: DesktopBridge.pairingAllowActionId,
      title: "允许连接",
      options: [.foreground]
    )
    let rejectAction = UNNotificationAction(
      identifier: DesktopBridge.pairingRejectActionId,
      title: "拒绝",
      options: [.destructive]
    )
    let category = UNNotificationCategory(
      identifier: DesktopBridge.pairingCategoryId,
      actions: [allowAction, rejectAction],
      intentIdentifiers: [],
      options: []
    )
    center.setNotificationCategories([category])
    notificationsSetup = true
  }

  private func requestNotificationPermission(result: @escaping FlutterResult) {
    guard canUseNotificationCenter() else {
      result(false)
      return
    }
    setupNotifications()
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
      DispatchQueue.main.async {
        result(granted)
      }
    }
  }

  private func showPairingNotification(
    requestId: String,
    deviceName: String,
    code: String,
    result: @escaping FlutterResult
  ) {
    guard canUseNotificationCenter() else {
      result(false)
      return
    }
    setupNotifications()
    let content = UNMutableNotificationContent()
    content.title = "手机请求连接 AllDayRec"
    content.subtitle = deviceName
    content.body = "请核对手机上的数字：\(code)（仅核对，无需输入）"
    content.sound = .default
    content.categoryIdentifier = DesktopBridge.pairingCategoryId
    content.userInfo = ["requestId": requestId]

    let request = UNNotificationRequest(
      identifier: "pairing-\(requestId)",
      content: content,
      trigger: nil
    )
    UNUserNotificationCenter.current().add(request) { error in
      DispatchQueue.main.async {
        result(error == nil)
      }
    }
  }

  private func clearPairingNotification(requestId: String) {
    guard canUseNotificationCenter() else { return }
    let id = "pairing-\(requestId)"
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .sound, .list])
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let requestId = response.notification.request.content.userInfo["requestId"] as? String ?? ""
    let action: String
    switch response.actionIdentifier {
    case DesktopBridge.pairingAllowActionId:
      action = "allow"
    case DesktopBridge.pairingRejectActionId:
      action = "reject"
    default:
      action = "open"
      showWindow()
    }
    DispatchQueue.main.async {
      self.channel.invokeMethod("onPairingNotificationAction", arguments: [
        "requestId": requestId,
        "action": action,
      ])
    }
    completionHandler()
  }
}
