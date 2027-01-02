// iOS counterpart of RecorderService.kt + Slicer: the microphone stays open under the `audio` background mode,
// the stream is cut into Ogg Opus pieces (a piece cut short by a kill still decodes) and uploaded in order.
// iOS has no START_STICKY: after a kill, the next launch uploads what was left and automatically recovers an active
// phone-microphone recording (or surfaces a one-tap resume banner if permission or the audio session is blocked).
// With the BLE recorder as the source (Ble.swift) the microphone stays off: the link makes the pieces, and it comes back
// by itself at launch, also when iOS relaunches the app in the background for the recorder.
import ActivityKit
import AVFoundation
import CoreBluetooth
import Flutter
import MetricKit
import UIKit
import UserNotifications
import UniformTypeIdentifiers
import WidgetKit

enum Recorder {
  static var slicer: Slicer?
  /// Concurrent hardware links keyed by bound device name (`LR-...` or `D3200-...`).
  static var bleLinks: [String: BleLink] = [:]
  static var beanLinks: [String: BeanLink] = [:]
  /// Backwards-compatible primary LR / bean link accessors.
  static var link: BleLink? {
    bleLinks.values.first { $0.authorized && $0.state["code"] as? String == "connected" } ?? bleLinks.values.first
  }
  static var bean: BeanLink? {
    beanLinks.values.first { $0.connected } ?? beanLinks.values.first
  }
  static var anyActive: Bool { slicer != nil || !bleLinks.isEmpty || !beanLinks.isEmpty }
  static var nearby: Nearby?  // the add-recorder page's scan, while it is open
  static var probe: CBCentralManager?  // whether Bluetooth is on, for that page
  @Shared static var uploader: Uploader? = nil
  static var interruptedAt: Int64?
  static var foregroundApp = true
  static var messenger: FlutterBinaryMessenger?  // for a deep link from the Live Activity while the app runs
  /// Post-kill phone-microphone recovery state: non-nil when mic recording was active before iOS terminated the app
  /// and auto-recovery has not yet succeeded (e.g. audio session still busy or mic permission revoked).
  private static var micRecovery: [String: Any]?
  private static var micRecoveryPending = false
  private static var micRecoveryAt: Int64 = 0
  private static var micRecoveryRetry = MicResumeRetry()
  private static var micRecoveryWork: DispatchWorkItem?
  private static var lifecycleObservers: [NSObjectProtocol] = []
  private static var noticeGeneration: UInt64 = 0  // main: invalidates stale async notification callbacks
  fileprivate static var hasCredentials: Bool { queue.target != nil }
  /// The device's conversation from the latest upload's answer (`talk`, SU-776), and when it came (wall ms).
  @Shared static var talk: [String: Any]? = nil
  @Shared static var talkAt: Int64 = 0
  static var markedAt: Int64 = 0  // 标记这一刻, last pressed (wall ms)
  private static let accounts = UploadQueues(
    support: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
    settings: UserDefaults(suiteName: "recorder")!, suite: "recorder")
  @Shared private(set) static var queue = accounts.restore()
  static var defaults: UserDefaults { queue.prefs }
  static var dir: URL { queue.chunks }

  static var activeCaptureParams: ActiveCaptureParams? {
    slicer?.activeCapture
  }

  private static var eraseAlert: UIAlertController?  // main: one such question at a time
  /// Before a recorder of another account is taken over: everything on it goes. Blocks the link's thread for the
  /// answer. No answer in time, nobody at the screen, or the link or account gone (`stillValid`) is a no.
  static func confirmErase(_ name: String, _ seconds: Double, stillValid: () -> Bool) -> Bool {
    guard seconds > 1 else { return false }
    let answer = DispatchSemaphore(value: 0), until = DispatchTime.now() + seconds
    let over = Shared(wrappedValue: false)  // said at once: main may be busy, its queue still holding the question
    var yes = false, alert: UIAlertController?  // main
    DispatchQueue.main.async {
      let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
      guard !over.wrappedValue, eraseAlert == nil, var top = scene?.keyWindow?.rootViewController else { answer.signal(); return }
      while let p = top.presentedViewController { top = p }
      if top.isBeingPresented || top.isBeingDismissed || top is UIAlertController { answer.signal(); return }
      let a = UIAlertController(title: NSLocalizedString("Erase and use this recorder?", comment: ""),
                                message: String(format: NSLocalizedString("Make sure %@ is in your hand. Continuing permanently erases all recordings on this recorder. Any recordings not yet uploaded will be lost forever.", comment: ""), name),
                                preferredStyle: .alert)
      func end(_ erase: Bool) { eraseAlert = nil; yes = erase; answer.signal() }
      a.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel) { _ in end(false) })
      a.addAction(UIAlertAction(title: NSLocalizedString("Erase and use", comment: ""), style: .destructive) { _ in end(true) })
      alert = a
      eraseAlert = a
      top.present(a, animated: true) { if over.wrappedValue { a.dismiss(animated: true) } }
    }
    while answer.wait(timeout: min(until, .now() + 0.25)) == .timedOut {
      if .now() < until && stillValid() { continue }
      over.wrappedValue = true
      DispatchQueue.main.async {  // still coming up: taken down once it is there (above)
        guard let a = alert, eraseAlert === a else { return }
        eraseAlert = nil
        if a.presentingViewController != nil && !a.isBeingPresented { a.dismiss(animated: true) }
      }
      return false
    }
    return yes
  }

  private static func hasQueueBacklog(_ chunks: URL, prefs: UserDefaults) -> Bool {
    if (prefs.object(forKey: "endAt") as? NSNumber) != nil ||
        prefs.dictionaryRepresentation().keys.contains(where: { $0.hasPrefix("end:") }) {
      return true
    }
    return !Uploader.files(chunks).isEmpty
  }

  private static func hasAnyBacklog(_ q: UploadQueue) -> Bool {
    if q.hasBacklog { return true }
    return accounts.drainQueues(for: q).contains { hasQueueBacklog($0.chunks, prefs: $0.prefs) }
  }

  private static func isBlockedByPersistedHalt(_ prefs: UserDefaults) -> Bool {
    let haltedAt = (prefs.object(forKey: "haltedAt") as? NSNumber)?.int64Value ?? 0
    guard haltedAt > 0 else { return false }
    let reason = prefs.string(forKey: "haltedReason")
    if reason == "auth" || reason == "forbidden" || reason == "identityChanged" { return true }
    let cooldownMs = CaptureUploadStore.effective(prefs).refusedCooldownMs
    return now() - haltedAt < cooldownMs
  }

  /// Main thread only. An already running producer never learns another owner's paths.
  private static func selectAccount(_ a: [String: Any], resumeQueue: Bool, clearHalt: Bool = false) {
    defer { Ownership.updateLogin(queue, a["ownershipBearer"] as? String) }
    let prevTarget = queue.target
    let next = accounts.select(UploadTarget(a["server"] as? String, a["token"] as? String),
                               accountId: a["accountId"] as? String,
                               queueOwner: a["queueOwner"] as? String,
                               instanceId: a["instanceId"] as? String,
                               serverId: a["serverId"] as? String)
    let hasUploadToken = !(a["uploadToken"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let explicitPollTalk = a["pollTalk"] as? Bool
    let targetChanged = prevTarget != next.target
    let shouldClearHalt = targetChanged || clearHalt
    if queue.refresh(from: next) {
      let priorManaged = defaults.bool(forKey: "managedAuth")
      let isManaged = next.accountId != nil || hasUploadToken || explicitPollTalk == false || (explicitPollTalk == nil && priorManaged)
      defaults.set(isManaged, forKey: "managedAuth")
      if shouldClearHalt {
        defaults.removeObject(forKey: "haltedAt")
        defaults.removeObject(forKey: "haltedReason")
      }
      if isManaged {
        defaults.set(false, forKey: "glancePollTalk")
      } else if let explicitPollTalk {
        defaults.set(explicitPollTalk, forKey: "glancePollTalk")
      }
      if #available(iOS 17.0, *) { GlanceSessionStore.save(Glance.currentSessionScope()) }
      if shouldClearHalt { uploader?.retry() }
    } else {
      WidgetSharedStore.clear(freeze: true)
      WidgetCenter.shared.reloadAllTimelines()
      queue.revoke()
      uploader?.cancel()
      if anyActive { stop() }
      uploader = nil
      cancelMicRecoveryRetry()
      micRecoveryPending = false
      micRecovery = nil
      defaults.set(false, forKey: "active")
      defaults.removeObject(forKey: "micActiveAt")
      CaptureUploadStore.clear(defaults)
      interruptedAt = nil
      talk = nil
      talkAt = 0
      markedAt = 0
      applyNotice(.clear)
      queue = next
      Ownership.migrate(defaults)
      let signedIn = next.target != nil
      let isManaged = signedIn && (next.accountId != nil || hasUploadToken || explicitPollTalk == false)
      let allowPoll = signedIn && !isManaged && (explicitPollTalk ?? false)
      next.prefs.set(signedIn, forKey: "glance")
      next.prefs.set(isManaged, forKey: "managedAuth")
      next.prefs.set(allowPoll, forKey: "glancePollTalk")
      next.prefs.removeObject(forKey: "haltedAt")
      next.prefs.removeObject(forKey: "haltedReason")
      if next.target == nil { CaptureUploadStore.clear(next.prefs) }
      else { CaptureUploadStore.resetSession() }
      WidgetSharedStore.clear(freeze: true)
      WidgetCenter.shared.reloadAllTimelines()
      if #available(iOS 17.0, *) { Glance.onSessionChanged(nowSec: now() / 1000) }
      DeviceLog.start(dir: next.support, prefs: next.prefs, target: { next.target })
      next.recoverPieces()
      RecordingToday.bootstrap(queue: dir, archive: archiveURL(), prefs: defaults, now: now())
    }
    if resumeQueue && hasCredentials && uploader == nil && hasAnyBacklog(queue) && !isBlockedByPersistedHalt(defaults) {
      upload(clearHalt: shouldClearHalt)
      endAfterQueue()
    }
  }

  private static let discovery = ServerDiscovery()

  static func register(_ messenger: FlutterBinaryMessenger) {
    Recorder.messenger = messenger
    if #available(iOS 17.0, *) { Glance.flushPushTokens() }
    FlutterMethodChannel(name: "live_record/recorder", binaryMessenger: messenger).setMethodCallHandler { call, result in
      let a = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "recordingCopies":
        let prompt = defaults.dictionary(forKey: "copies") == nil
        queue.maintainCopies()
        let free = (try? queue.support.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
          .volumeAvailableCapacityForImportantUsage) ??
          (try? queue.support.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init)
        let failed = (try? FileManager.default.contentsOfDirectory(atPath: queue.unsaved.path).isEmpty) == false
        result(["days": queue.copyDays, "prompt": prompt, "free": free ?? -1, "failed": failed])
      case "setRecordingCopies":
        guard let days = a["days"] as? Int, [-2, -1, 0, 3, 30].contains(days) else {
          result(FlutterError(code: "copies", message: nil, details: nil)); return
        }
        if days == -2 { RecordingFolder.shared.choose(queue, result: result) }
        else { queue.chooseCopies(days); result(true) }
      case "retryCopies":
        let owner = queue
        guard let days = a["days"] as? Int, days == owner.copyDays else { result(false); return }
        DispatchQueue.global(qos: .utility).async {
          do {
            try owner.retryCopies(days: days, root: owner.copies, export: owner.exportCopy)
            DispatchQueue.main.async { result(true) }
          } catch { DispatchQueue.main.async { result(false) } }
        }
      case "startMic":
        guard UploadTarget(a["server"] as? String, a["token"] as? String) != nil else {
          result(FlutterError(code: "connectionRequired", message: nil, details: nil)); return
        }
        result(startMic(a).map { FlutterError(code: "start", message: $0, details: nil) })
      case "stopMic":
        stopMic()
        result(nil)
      case "stopDevice":
        guard let dev = a["device"] as? String, !dev.isEmpty else {
          result(FlutterError(code: "invalid_params", message: nil, details: nil)); return
        }
        stopDevice(dev)
        result(nil)
      case "setDeviceEnabled":
        guard let dev = a["device"] as? String, !dev.isEmpty, let enabled = a["enabled"] as? Bool else {
          result(FlutterError(code: "invalid_params", message: nil, details: nil)); return
        }
        guard BoundDeviceStore.find(defaults, name: dev) != nil else {
          result(FlutterError(code: "permission_denied", message: nil, details: nil)); return
        }
        if enabled {
          if a["server"] != nil { selectAccount(a, resumeQueue: false) }
          guard hasCredentials else {
            result(FlutterError(code: "connectionRequired", message: nil, details: nil)); return
          }
          if let fg = a["foreground"] as? Int, let bg = a["background"] as? Int {
            slices(["foreground": fg, "background": bg])
          }
          if let dn = a["deviceName"] as? String, !dn.isEmpty { defaults.set(dn, forKey: "device") }
          BoundDeviceStore.setEnabled(defaults, name: dev, enabled: true)
          syncDevices()
        } else {
          BoundDeviceStore.setEnabled(defaults, name: dev, enabled: false)
          stopDevice(dev)
        }
        result(nil)
      case "syncDevices":
        if a["server"] != nil {
          guard UploadTarget(a["server"] as? String, a["token"] as? String) != nil else {
            result(FlutterError(code: "connectionRequired", message: nil, details: nil)); return
          }
          selectAccount(a, resumeQueue: false)
        }
        if let dn = a["device"] as? String, !dn.isEmpty { defaults.set(dn, forKey: "device") }
        if let fg = a["foreground"] as? Int, let bg = a["background"] as? Int {
          slices(["foreground": fg, "background": bg])
        }
        syncDevices()
        result(nil)
      case "start":
        guard UploadTarget(a["server"] as? String, a["token"] as? String) != nil else {
          result(FlutterError(code: "connectionRequired", message: nil, details: nil)); return
        }
        result(start(a).map { FlutterError(code: "start", message: $0, details: nil) })
      case "stop": stop(); result(nil)
      case "resume": result(resumeMicFromUser())
      case "foreground":
        let on = a["on"] as? Bool ?? true
        setForegroundApp(on, urgentGlance: true)
        result(nil)
      case "slices": slices(a); result(nil)
      case "captureUpload":
        let raw = a["config"] as? [String: Any]
        let reqAt = (a["requestedAt"] as? NSNumber)?.int64Value ?? 0
        let (_, changed) = CaptureUploadStore.applySnapshotResult(defaults, raw: raw, requestStartedAtMs: reqAt)
        if changed { reportPhoneStatus() }
        result(CaptureUploadStore.statusReport(defaults, activeCapture: activeCaptureParams))
      case "status": result(status().merging(["oldestQueued": Uploader.oldestQueued(dir) ?? NSNull()]) { $1 })
      case "takeLink":
        result(DeepLink.take())  // a Live Activity tap before Flutter was ready
      case "progress":  // the device page's 0.05 s poll from the tap to the fast transfer's end: status() lists the upload queue
        let target = a["device"] as? String
        let b = target.flatMap { !$0.isEmpty ? beanLinks[$0] : nil } ?? bean
        let step = b?.wifiStep
        result(["wifi": step != nil && step?["step"] as? String != "done", "wifiStep": step ?? NSNull(), "wifiNote": b?.wifiNote ?? NSNull(),
                "syncDone": b?.syncDoneKb ?? 0, "syncTotal": b?.syncTotalKb ?? 0, "sync": b?.ledger ?? NSNull(),
                "wifiBusyOther": b.map { BeanWifiMutex.isBusyFor($0.name) } ?? false] as [String: Any])
      case "open":  // a link out of the server's pages, the privacy policy: Safari
        guard let s = a["url"] as? String, let u = URL(string: s) else { return result(false) }
        UIApplication.shared.open(u, options: [:]) { ok in result(ok) }
      case "version": result(DeviceLog.version)  // 我的 › 关于
      case "cacheDir": result(NSTemporaryDirectory())
      case "notifyLocal":
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = a["title"] as? String ?? ""
        content.body = a["body"] as? String ?? ""
        if let link = a["link"] as? String { content.userInfo = ["localLink": link] }
        let tag = a["tag"] as? String ?? UUID().uuidString
        center.requestAuthorization(options: [.alert]) { allowed, _ in
          guard allowed else {
            DispatchQueue.main.async { result(FlutterError(code: "permission_denied", message: nil, details: nil)) }
            return
          }
          center.add(UNNotificationRequest(identifier: "local-" + tag, content: content, trigger: nil)) { error in
            DispatchQueue.main.async {
              if error != nil { result(FlutterError(code: "unavailable", message: nil, details: nil)) }
              else { result(nil) }
            }
          }
        }
      case "share", "shareText":
        // can leave the page waiting; the file stays until the next export clears it (home.dart _shareAudio)
        let scene = UIApplication.shared.connectedScenes.first { $0.activationState == .foregroundActive } as? UIWindowScene
        let item: Any
        if let text = a["text"] as? String { item = text }
        else if let path = a["path"] as? String { item = URL(fileURLWithPath: path) }
        else { return result(FlutterError(code: "invalid", message: nil, details: nil)) }
        guard var top = scene?.keyWindow?.rootViewController else { return result(FlutterError(code: "unavailable", message: nil, details: nil)) }
        while let p = top.presentedViewController { top = p }
        let sheet = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        if let pop = sheet.popoverPresentationController {  // an iPad's sheet is a popover: in the middle, no arrow
          pop.sourceView = top.view
          pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
          pop.permittedArrowDirections = []
        }
        top.present(sheet, animated: true)
        result(nil)
      case "error":  // an error the Flutter side did not catch: its type and first frames, no message
        DeviceLog.app(DeviceLog.mine(), "app_error", "界面出错：\(a["type"] as? String ?? "?") \(a["stack"] as? String ?? "")", level: "error")
        result(nil)
      case "deviceName": result(UIDevice.current.name)  // "iPhone" since iOS 16 without the user-assigned-device-name entitlement
      case "retryUpload":
        defaults.removeObject(forKey: "haltedAt")
        defaults.removeObject(forKey: "haltedReason")
        if hasAnyBacklog(queue) { upload(clearHalt: true); uploader?.wakeRetry() }
        result(nil)
      case "upload":
        if hasAnyBacklog(queue) && !isBlockedByPersistedHalt(defaults) { upload() }
        result(nil)
      case "discoverServers": discovery.start { rows in result(rows) }
      case "rememberMove": result(accounts.rememberMove(from: a["from"] as? String, to: a["to"] as? String))
      case "verifyEd25519":
        result(UploadQueue.verifyServerEd25519(
          pubB64: a["pub"] as? String,
          sigB64: a["sig"] as? String,
          message: a["message"] as? String
        ))
      case "prepareSwitch":
        slicer?.requestSeal()
        uploader?.pauseForSwitch()
        result(true)
      case "resumeSwitch":
        uploader?.resumeAfterSwitch()
        result(true)
      case "pauseUpload":
        let reason = a["reason"] as? String ?? "identityChanged"
        let ts = now()
        defaults.set(ts, forKey: "haltedAt")
        defaults.set(reason, forKey: "haltedReason")
        uploader?.pauseForReason(reason, at: ts)
        if #available(iOS 17.0, *) { Glance.requestTick() }
        result(true)
      case "account":
        if a["verifyOnly"] as? Bool == true {
          Ownership.updateLogin(queue, nil)
          if !queue.verifiesManaged(server: a["server"] as? String, accountId: a["accountId"] as? String) {
            selectAccount([:], resumeQueue: false)
          }
        } else {
          selectAccount(a, resumeQueue: true, clearHalt: a["clearHalt"] as? Bool ?? false)
        }
        if #available(iOS 17.0, *) { Glance.requestTick(urgent: true) }
        result(nil)
      case "recorder":  // bound BLE recorders, what each last said, and how a firmware update goes
        let devices = BoundDeviceStore.list(defaults)
        let target = a["device"] as? String
        let dev = target.flatMap { t in devices.first { $0.name == t } }
          ?? devices.first { $0.enabled }
          ?? devices.first
        result(["name": dev?.name ?? defaults.string(forKey: "bleName") ?? NSNull(),
                "model": dev?.model ?? defaults.string(forKey: "bleModel") ?? NSNull(),
                "fw": dev?.fw ?? defaults.string(forKey: "bleFw") ?? NSNull(),
                "otaTransport": dev?.otaTransport ?? defaults.string(forKey: "bleOtaTransport") ?? NSNull(),
                "dfu": Dfu.state ?? NSNull(),
                "kicked": dev?.kicked ?? defaults.bool(forKey: "bleKicked"),
                "devices": devices.map { $0.toFlutterMap() },
                "maxDevices": BoundDeviceStore.maxDevices] as [String: Any])
      case "permissions":  // what adding a recorder asks for: on iOS only Bluetooth (no notification, no battery setting)
        let ok = CBManager.authorization == .allowedAlways
        if ok && probe == nil { probe = CBCentralManager(delegate: nil, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: false]) }
        result(["bluetooth": ok, "notifications": true, "battery": true, "bluetoothOn": probe.map { $0.state != .poweredOff } ?? true])
      case "askPermission":
        if a["which"] as? String == "settings", let url = URL(string: UIApplication.openSettingsURLString) {
          UIApplication.shared.open(url)
        }
        if a["which"] as? String == "bluetooth" {
          if CBManager.authorization == .notDetermined { probe = CBCentralManager(delegate: nil, queue: nil) }  // iOS asks now
          else if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }  // refused once: only Settings
        }
        result(nil)
      case "scan":  // the add-recorder page opens (true; again every 30 s: one scan goes on, keeping the names it has) or closes
        if a["on"] as? Bool != true { nearby?.stop(); nearby = nil }
        else if nearby == nil && CBManager.authorization == .allowedAlways { nearby = Nearby() }
        result(nil)
      case "nearby": result(nearby?.list() ?? [])
      case "find":
        let addr = a["address"] as? String
        let name = a["name"] as? String
        let sec = max(0, min(60, a["seconds"] as? Int ?? 5))
        let boundDevices = BoundDeviceStore.list(defaults)
        let matched = boundDevices.first { (name != nil && $0.name == name) || (addr != nil && $0.address == addr) }
          ?? (addr == nil && name == nil ? boundDevices.first : nil)
        let boundName = matched?.name ?? (addr == nil && name == nil ? defaults.string(forKey: "bleName") : nil)
        let isBound = matched != nil
        let activeLink: BleLink? = matched != nil ? bleLinks[matched!.name] : (addr == nil && name == nil ? link : nil)
        let scan = nearby
        if isBound, let l = activeLink {
          let canFallback = addr != nil && scan != nil
          Thread.detachNewThread {
            let err = l.find(sec, logNotConnected: !canFallback)
            if err == nil {
              DispatchQueue.main.async { result(nil) }
            } else if err == "notConnected", let addr, let n = scan {
              n.identify(addr, seconds: sec, name: name ?? boundName) { e in
                result(e == nil ? nil : FlutterError(code: e!, message: nil, details: nil))
              }
            } else {
              DispatchQueue.main.async { result(FlutterError(code: err!, message: nil, details: nil)) }
            }
          }
          return
        }
        guard let addr else {
          Ble.logFind(path: isBound ? "bound" : "nearby", target: name ?? boundName, seconds: sec, ms: 0, error: "notConnected")
          return result(FlutterError(code: "notConnected", message: nil, details: nil))
        }
        guard let n = scan else {
          Ble.logFind(path: "nearby", target: name, seconds: sec, ms: 0, error: "findNotFound")
          return result(FlutterError(code: "findNotFound", message: nil, details: nil))
        }
        n.identify(addr, seconds: sec, name: name) { err in
          result(err == nil ? nil : FlutterError(code: err!, message: nil, details: nil))
        }
      case "bind":
        let p = defaults, scan = nearby
        guard let name = a["name"] as? String, let addr = a["address"] as? String,
              a["force"] as? Bool != true, scan != nil, a["confirmed"] as? Bool == true
        else { return result(FlutterError(code: "permission_denied", message: nil, details: nil)) }
        guard BoundDeviceStore.canAdd(p, name: name) else {
          return result(FlutterError(code: "deviceLimitReached", message: nil, details: ["max": BoundDeviceStore.maxDevices]))
        }
        Thread.detachNewThread {
          do {
            try Ownership.perform(p, name, addr, scan: scan, select: true)
            DispatchQueue.main.async {
              guard p === defaults else { return result(FlutterError(code: "cancelled", message: nil, details: nil)) }
              result(nil)
            }
          } catch BoundDeviceError.deviceLimitReached(let max) {
            DispatchQueue.main.async { result(FlutterError(code: "deviceLimitReached", message: nil, details: ["max": max])) }
          } catch {
            DispatchQueue.main.async { result(FlutterError(code: deniedCode(error), message: nil, details: nil)) }
          }
        }
      case "repair":
        guard let name = a["name"] as? String, let address = a["address"] as? String else {
          return result(FlutterError(code: "repairNotFound", message: nil, details: nil))
        }
        guard let l = bleLinks[name] else {
          return result(FlutterError(code: "notStarted", message: nil, details: nil))
        }
        if let err = l.repair(id: address, name: name) {
          result(FlutterError(code: err, message: nil, details: nil))
        } else {
          syncWidgetRecordingState(feedback: nil)
          result(nil)
        }
      case "commandLog":
        let fields = a["fields"] as? [String: Any] ?? [:]
        DeviceLog.app(DeviceLog.mine(), "device_command", "设备命令 \(a["label"] ?? "-") · \(fields["outcome"] ?? "-")", fields: fields)
        result(nil)
      case "deviceCommand":
        guard let op = a["op"] as? Int, (0x30...0x7F).contains(op) else {
          return result(FlutterError(code: "opcode_forbidden", message: nil, details: nil))
        }
        guard let payload = (a["payload"] as? FlutterStandardTypedData)?.data, payload.count <= 240 else {
          return result(FlutterError(code: "invalid_params", message: nil, details: nil))
        }
        guard let device = a["device"] as? String, Ble.isFull(device), !Bean.isBean(device) else {
          return result(FlutterError(code: "device_not_supported", message: nil, details: nil))
        }
        guard let board = bleLinks[device] else { return result(FlutterError(code: "device_not_connected", message: nil, details: nil)) }
        let expect = a["expect"] as? Bool ?? true, timeout = a["timeout"] as? Int ?? 10000
        Thread.detachNewThread {
          let (error, reply) = board.command(device, op, payload, expect, timeout)
          DispatchQueue.main.async {
            if let error { result(FlutterError(code: error, message: nil, details: nil)) }
            else { result(reply.map { FlutterStandardTypedData(bytes: $0) }) }
          }
        }
      case "boardAction":
        let device = a["device"] as? String ?? "", action = a["action"] as? String ?? ""
        guard let board = device.isEmpty ? link : bleLinks[device] else { return result(FlutterError(code: "device_not_connected", message: nil, details: nil)) }
        Thread.detachNewThread {
          let response = board.boardAction(device, action, a)
          DispatchQueue.main.async { result(response) }
        }
      case "unbind", "local_remove":
        let p = defaults, clear = call.method == "unbind"
        guard let name = a["device"] as? String, BoundDeviceStore.find(p, name: name) != nil else {
          return result(FlutterError(code: "permission_denied", message: nil, details: nil))
        }
        let board = bleLinks[name]
        let verified = board?.managedClear == true
        let expected = a["session"] as? String
        guard !clear || (board?.authorized == true && expected.map { board?.matchesSession($0) == true } == true) else {
          return result(FlutterError(code: "permission_denied", message: nil, details: nil))
        }
        Thread.detachNewThread {
          let ok = !clear || board?.forgetAll(expected) == true
          DispatchQueue.main.async {
            guard ok, defaults === p, BoundDeviceStore.find(p, name: name) != nil else {
              let failure = board?.clearing == true ? "uncertain" : "permission_denied"
              return result(FlutterError(code: ok ? "cancelled" : failure, message: nil, details: nil))
            }
            stopDevice(name)
            BoundDeviceStore.remove(p, name: name)
            if BoundDeviceStore.list(p).isEmpty { p.set("mic", forKey: "source") }
            syncWidgetRecordingState(feedback: nil)
            if clear { result(verified ? "verified" : "legacy") } else { result(true) }
          }
        }
      case "listen":  // the recorder's sound played on this phone as it comes (Listen.swift), or not; off when the app leaves the front
        let on = a["on"] as? Bool ?? false
        let target = a["device"] as? String
        let l: BleLink? = (target != nil && !target!.isEmpty) ? bleLinks[target!] : link
        guard let l else {
          return result(on ? FlutterError(code: "notStarted", message: nil, details: nil) : nil)
        }
        do { try l.listen(on); result(nil) } catch { result(FlutterError(code: "listen", message: error.localizedDescription, details: nil)) }
      case "beanWifi":  // the bean's Wi-Fi fast transfer, by hand (#431): its session takes it before the next transfer
        let target = a["device"] as? String
        let b: BeanLink? = (target != nil && !target!.isEmpty) ? beanLinks[target!] : bean
        guard let b else {
          return result(FlutterError(code: "notStarted", message: nil, details: nil))
        }
        guard b.connected else { return result(FlutterError(code: "permission_denied", message: nil, details: nil)) }
        let recording = b.hw["recording"] as? Bool == true
        if !recording {
          guard let lease = BeanWifiMutex.acquire(b.name, lease: b.wifiLease) else {
            DeviceLog.app(b.name, "bean_wifi_ask", "要 Wi-Fi 快传（手动）：另一台设备正在快传", level: "warn",
                          fields: ["holder": BeanWifiMutex.holder() ?? NSNull()])
            return result("busy")
          }
          b.wifiLease = lease
        } else if BeanWifiMutex.isBusyFor(b.name) {
          DeviceLog.app(b.name, "bean_wifi_ask", "要 Wi-Fi 快传（手动）：另一台设备正在快传", level: "warn",
                        fields: ["holder": BeanWifiMutex.holder() ?? NSNull()])
          return result("busy")
        }
        b.wifiWanted = true  // while the bean records BeanSync logs bean_wifi_skip and goes on over BLE
        b.wifiStep = ["step": "asked"]  // until BeanSync's loop takes it: a BLE transfer under way stops first
        let vpn = BeanWifi.vpn()  // Shadowrocket's tunnel can take the socket (11-08): say so at the tap
        DeviceLog.app(b.name, "bean_wifi_ask", "要 Wi-Fi 快传（手动）" + (vpn ? "；开着 VPN" : "") + (recording ? "；豆子在录音" : ""),
                      fields: ["vpn": vpn, "recording": recording])
        result(recording ? "recording" : vpn ? "vpn" : "ok")
      case "beanSlowReconnect":  // manual BLE 0.67x slow-mode teardown + 15–25 s delayed reconnect
        let target = a["device"] as? String
        let b: BeanLink? = (target != nil && !target!.isEmpty) ? beanLinks[target!] : bean
        guard let b else {
          return result(FlutterError(code: "notStarted", message: nil, details: nil))
        }
        result(b.askSlowReconnect())
      case "beanControl":
        let target = a["device"] as? String
        let b: BeanLink? = (target != nil && !target!.isEmpty) ? beanLinks[target!] : bean
        guard let b, b.connected else {
          return result(FlutterError(code: "notConnected", message: nil, details: nil))
        }
        let action: BeanSync.Action
        switch a["action"] as? String {
        case "start": action = .start
        case "stop": action = .stop
        case "pause": action = .pause(a["seconds"] as? Int ?? 0)
        case "resume": action = .resume
        default: return result(FlutterError(code: "beanControlFailed", message: nil, details: nil))
        }
        let accepted = b.control(action) { ok in
          DispatchQueue.main.async {
            if #available(iOS 17.0, *) { Glance.requestTick(urgent: true) }
            result(ok ? nil : FlutterError(code: "beanControlFailed", message: nil, details: nil))
          }
        }
        if !accepted { result(FlutterError(code: "beanControlFailed", message: nil, details: nil)) }
      case "pause":  // a connected recorder (an LR board or a bean) keeps nothing for s seconds (0: records again)
        let ok = pause(a["s"] as? Int ?? 0, device: a["device"] as? String)
        if #available(iOS 17.0, *), ok { Glance.requestTick(urgent: true) }
        result(ok ? nil : FlutterError(code: "notConnected", message: nil, details: nil))
      case "glance":  // 设置 › 锁屏显示对话内容 (SU-776): the conversation on the lock screen too
        let on = a["on"] as? Bool == true
        let isManaged = queue.accountId != nil || defaults.bool(forKey: "managedAuth")
        defaults.set(isManaged, forKey: "managedAuth")
        defaults.set(!isManaged && (a["pollTalk"] as? Bool == true), forKey: "glancePollTalk")
        defaults.set(on, forKey: "glance")
        if !on {
          talk = nil
          talkAt = 0
        }
        if #available(iOS 17.0, *) {
          if on {
            Glance.tick(urgent: true)
            result(nil)
          } else {
            Glance.clearLiveSummary { result(nil) }
          }
        } else {
          result(nil)
        }
      case "clearLiveSummary":
        talk = nil
        talkAt = 0
        if #available(iOS 17.0, *) {
          Glance.clearLiveSummary { result(nil) }
        } else {
          result(nil)
        }
      case "widgetSnapshot":
        if hasCredentials, let json = a["json"] as? String {
          if WidgetSharedStore.save(json: json, unfreezeIfSignedIn: true) {
            WidgetCenter.shared.reloadAllTimelines()
          }
        }
        result(nil)
      case "clearWidgetSnapshot":
        WidgetSharedStore.clear(freeze: true)
        WidgetCenter.shared.reloadAllTimelines()
        result(nil)
      case "unfreezeWidget":
        if hasCredentials {
          WidgetSharedStore.unfreeze()
        }
        result(nil)
      case "source":
        if let src = a["source"] as? String, (src == "mic" || src == "ble") {
          if src == "ble" && !Ownership.maySwitch(defaults) {
            if a["restore"] as? Bool == true { return result(nil) }
            return result(FlutterError(code: "permission_denied", message: nil, details: nil))
          }
          defaults.set(src, forKey: "source")
          syncWidgetRecordingState(feedback: nil)
        }
        result(nil)
      case "pushTokens":
        if #available(iOS 17.0, *) { result(Glance.cachedPushTokens()) } else { result([]) }
      case "prepareDfu":
        let target = a["device"] as? String
        let l = target.flatMap { !$0.isEmpty ? bleLinks[$0] : nil } ?? link
        guard l?.prepareDfu() == true else { return result(FlutterError(code: "permission_denied", message: nil, details: nil)) }
        result(nil)
      case "dfu":  // a package from the server for `model`: only onto a recorder that said it is that model (DfuRun.swift, SmpRun.swift)
        let zip = (a["zip"] as? FlutterStandardTypedData)?.data ?? Data()
        let target = a["device"] as? String
        let boundDev = target.flatMap { !$0.isEmpty ? BoundDeviceStore.find(defaults, name: $0) : nil }
          ?? BoundDeviceStore.list(defaults).first { !$0.isBean }
        let devName = boundDev?.name ?? defaults.string(forKey: "bleName")
        let id = (boundDev?.address.isEmpty == false ? boundDev?.address : nil) ?? defaults.string(forKey: "bleId")
        let model = boundDev?.model ?? defaults.string(forKey: "bleModel")
        let fw = boundDev?.fw ?? defaults.string(forKey: "bleFw")
        let ota = boundDev?.otaTransport ?? defaults.string(forKey: "bleOtaTransport")
        let allowLowBattery = a["allowLowBattery"] as? Bool == true
        let isLinked = devName.map { bleLinks[$0] != nil } ?? (link != nil)
        if let no = Dfu.refusal(want: a["model"] as? String, model: model, id: id,
                                linked: isLinked, sha256: Dfu.sha256(zip), expected: a["sha256"] as? String,
                                version: a["version"] as? String, running: fw,
                                transport: a["transport"] as? String, otaTransport: ota,
                                battery: a["battery"] as? Int, mv: a["mv"] as? Int, charge: a["charge"] as? String,
                                allowLowBattery: allowLowBattery) {
          return result(FlutterError(code: no["code"] as! String, message: nil, details: no))
        }
        guard Ownership.takeDfu(deviceName: devName) else { return result(FlutterError(code: "permission_denied", message: nil, details: nil)) }
        Dfu.activeDeviceName = devName
        Dfu.log = DfuLog(device: Ble.tag(devName ?? id!), from: fw,
                         to: a["version"] as? String ?? "?", bytes: zip.count, sha256: a["sha256"] as? String ?? "",
                         battery: a["battery"] as? Int, allowLowBattery: allowLowBattery)
        do {
          let to = UUID(uuidString: id!)!  // refusal() checked the identifier, and that the recorder takes this transport
          if a["transport"] as? String == Dfu.smp {
            try Dfu.startSmp(to, zip, model: a["model"] as? String, version: a["version"] as? String, hash: a["mcubootHash"] as? String)
          } else {
            try Dfu.start(to, zip)
          }
          result(nil)
        } catch {
          Dfu.activeDeviceName = nil
          Ownership.finishDfu()
          Dfu.log?.fail(nil, "固件包打不开：\(error)")
          result(FlutterError(code: error as? SmpError == .transport ? "transportMismatch" : "zip", message: "\(error)", details: nil))
        }
      case "debug": result(debug(a))  // the debug interface (app/lib/debug_server.dart, SU-710)
      default: result(FlutterMethodNotImplemented)
      }
    }
  }

  /// The debug interface's native side: on (or off: what it asked dropped, its knobs back), the log of each call
  /// (debug_call), the events since a number (DeviceLog.tap), the bean's session (BeanDebug.snapshot), an ask of it, the
  /// fast transfer stopped, the knobs.
  static func debug(_ a: [String: Any]) -> Any? {
    switch a["action"] as? String {
    case "on":
      let on = a["on"] as? Bool == true
      DeviceLog.tap = on; BeanDebug.on = on
      if !on { BeanDebug.reset() }
      return nil
    case "log":
      let what = "\(a["method"] as? String ?? "") \(a["path"] as? String ?? "")"
      DeviceLog.app(bean?.name ?? DeviceLog.mine(), "debug_call", "调试接口：\(a["caller"] as? String ?? "?") \(what) → \(a["status"] ?? "?")",
                    fields: ["caller": a["caller"] ?? NSNull(), "method": a["method"] ?? NSNull(), "path": a["path"] ?? NSNull(),
                             "params": a["params"] ?? NSNull(), "status": a["status"] ?? NSNull(), "result": a["result"] ?? NSNull()])
      return nil
    case "events":
      let t = DeviceLog.tapped(after: a["after"] as? Int ?? 0)
      return ["next": t.next, "events": t.events]
    case "state":
      return ["bean": BeanDebug.snapshot, "flags": BeanDebug.flags, "queued": BeanDebug.queued, "phone": BeanWifi.context()]
    case "ask":
      guard bean?.connected == true else { return ["error": "permission_denied"] }
      BeanDebug.ask(a["ask"] as? [String: Any] ?? [:])
      return ["queued": BeanDebug.queued]
    case "stopWifi":
      let step = bean?.wifiStep?["step"] as? String
      return ["stopping": BeanDebug.halt(step: step), "step": step.map { $0 as Any } ?? NSNull()]
    case "flags": return BeanDebug.set(a["flags"] as? [String: Any] ?? [:])
    case "frames": return BeanDebug.framesKept
    case "wire": return BeanDebug.wireKept
    default: return ["error": "unknown"]
    }
  }

  static func status() -> [String: Any] {
    let primaryQ = Uploader.files(dir)
    let extraQ = accounts.drainQueues(for: queue).flatMap { Uploader.files($0.chunks) }
    let q = extraQ.isEmpty ? primaryQ : (primaryQ + extraQ).sorted { (Store.piece($0)?.start ?? 0) < (Store.piece($1)?.start ?? 0) }
    let fileSize: (URL) -> Int = { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
    let bytes = q.reduce(0) { $0 + fileSize($1) }
    let boundDevices = BoundDeviceStore.list(defaults)
    let wifiHolder = BeanWifiMutex.holder()
    let micPieces = q.filter { Store.piece($0)?.device == nil }
    let micRunning = slicer != nil
    let micMap: [String: Any] = [
      "enabled": BoundDeviceStore.isMicEnabled(defaults),
      "running": micRunning,
      "files": slicer?.files ?? NSNull(),
      "slice": slicer?.sliceS() ?? NSNull(),
      "micQuietMs": slicer?.micQuietMs ?? 0,
      "error": slicer?.error ?? NSNull(),
      "retrying": (slicer?.isRetrying ?? false) || micRecoveryRetry.active,
      "recovery": micRecovery ?? NSNull(),
      "pending": micPieces.count,
      "pendingBytes": micPieces.reduce(0) { $0 + fileSize($1) },
      "oldest": micPieces.first.flatMap { Store.piece($0)?.start } ?? NSNull(),
    ]

    var order: [String] = []
    var seen = Set<String>()
    for d in boundDevices where seen.insert(d.name).inserted { order.append(d.name) }
    for name in bleLinks.keys.sorted() where seen.insert(name).inserted { order.append(name) }
    for name in beanLinks.keys.sorted() where seen.insert(name).inserted { order.append(name) }

    let devicesList: [[String: Any]] = order.map { name in
      let meta = boundDevices.first { $0.name == name }
      let l = bleLinks[name], b = beanLinks[name]
      let isBean = meta?.isBean ?? (b != nil || Bean.isBean(name))
      let tag = Ble.tag(name)
      let devPieces = q.filter { let d = Store.piece($0)?.device; return d == tag || d == name }
      let devConnected = (l?.authorized == true && l?.state["code"] as? String == "connected") || (b?.connected == true)
      return [
        "name": name,
        "address": meta?.address ?? "",
        "kind": meta?.kind ?? (isBean ? BoundDeviceStore.kindBean : BoundDeviceStore.kindLr),
        "enabled": meta?.enabled ?? (l != nil || b != nil),
        "model": meta?.model ?? (l?.hw["model"] as? String) ?? NSNull(),
        "fw": meta?.fw ?? (l?.hw["fw"] as? String) ?? NSNull(),
        "otaTransport": meta?.otaTransport ?? NSNull(),
        "kicked": meta?.kicked ?? false,
        "running": l != nil || b != nil,
        "connected": devConnected,
        "link": l?.state ?? b?.state ?? NSNull(),
        "repairCandidate": l?.repairCandidate ?? NSNull(),
        "hw": l?.hw ?? b?.hw ?? NSNull(),
        "bleSlow": b?.bleSlow ?? NSNull(),
        "sync": l?.ledger ?? b?.ledger ?? NSNull(),
        "syncDone": l?.syncDoneKb ?? b?.syncDoneKb ?? NSNull(),
        "syncTotal": l?.syncTotalKb ?? b?.syncTotalKb ?? NSNull(),
        "syncLive": l?.syncLiveKb ?? NSNull(),
        "lastSync": l?.syncNote ?? NSNull(),
        "wifiNote": b?.wifiNote ?? NSNull(),
        "wifiStep": b?.wifiStep ?? NSNull(),
        "wifiBusyOther": isBean && wifiHolder != nil && wifiHolder != name,
        "pausedUntil": l?.pausedUntil ?? b?.pausedUntil ?? NSNull(),
        "listen": l?.listening?.lines ?? NSNull(),
        "pending": devPieces.count,
        "pendingBytes": devPieces.reduce(0) { $0 + fileSize($1) },
        "oldest": devPieces.first.flatMap { Store.piece($0)?.start } ?? NSNull(),
      ]
    }

    let primaryDev = devicesList.first { $0["connected"] as? Bool == true }
      ?? devicesList.first { $0["running"] as? Bool == true }
    let hwRunning = !bleLinks.isEmpty || !beanLinks.isEmpty
    let running = micRunning || hwRunning
    let source: String? = !running ? nil : (micRunning && !hwRunning ? "mic" : (!micRunning && hwRunning ? "ble" : "both"))
    let l = link, b = bean

    let persistedHalted = (defaults.object(forKey: "haltedAt") as? NSNumber)?.int64Value ?? 0
    let haltedAtVal = uploader?.haltedAt ?? persistedHalted
    let isUploadPaused = haltedAtVal > 0 || (uploader?.isPausedForSwitch == true)
    let persistedNote: [String: Any]? = {
      guard uploader?.note == nil, persistedHalted > 0 else { return nil }
      switch defaults.string(forKey: "haltedReason") {
      case "auth": return ["code": "uploadUnauthorized", "pending": q.count]
      case "forbidden": return ["code": "uploadForbidden", "pending": q.count]
      case "identityChanged": return ["code": "uploadIdentityChanged", "pending": q.count]
      case "refused": return ["code": "uploadRefused"]
      default: return nil
      }
    }()

    return ["micQuietMs": slicer?.micQuietMs ?? 0, "running": running, "uploading": uploader != nil && !q.isEmpty && !isUploadPaused,
            "uploadPaused": isUploadPaused,
            "files": slicer?.files ?? l?.files ?? b?.files ?? NSNull(),
            "slice": slicer?.sliceS() ?? (hwRunning ? sliceS() : nil) ?? NSNull(), "error": slicer?.error ?? NSNull(),
            "sent": uploader?.sent ?? NSNull(),
            "pending": q.count, "pendingBytes": bytes, "oldest": q.first.flatMap { Store.piece($0)?.start } ?? NSNull(),
            "note": uploader?.note ?? persistedNote ?? NSNull(), "interruptedAt": interruptedAt ?? NSNull(),
            "micRetrying": (slicer?.isRetrying ?? false) || micRecoveryRetry.active,
            "micRecovery": micRecovery ?? NSNull(),
            "uploadFails": uploader?.uploadFails ?? 0, "uploadHaltedAt": haltedAtVal,
            "source": source ?? NSNull(), "link": primaryDev?["link"] ?? NSNull(),
            "repairCandidate": primaryDev?["repairCandidate"] ?? NSNull(),
            "connected": primaryDev?["connected"] as? Bool ?? false,
            "tag": (primaryDev?["name"] as? String).map(Ble.tag) ?? NSNull(),
            "hw": primaryDev?["hw"] ?? NSNull(), "bleSlow": primaryDev?["bleSlow"] ?? NSNull(),
            "wifiNote": primaryDev?["wifiNote"] ?? NSNull(), "wifiStep": primaryDev?["wifiStep"] ?? NSNull(),
            "wifiHolder": wifiHolder ?? NSNull(), "lastSync": primaryDev?["lastSync"] ?? NSNull(),
            "syncDone": primaryDev?["syncDone"] ?? NSNull(), "syncTotal": primaryDev?["syncTotal"] ?? NSNull(),
            "syncLive": primaryDev?["syncLive"] ?? NSNull(), "sync": primaryDev?["sync"] ?? NSNull(),
            "pausedUntil": primaryDev?["pausedUntil"] ?? NSNull(),
            "dfu": Dfu.state ?? NSNull(), "dfuBusy": Dfu.busy, "listen": primaryDev?["listen"] ?? NSNull(),
            "mic": micMap, "devices": devicesList, "maxDevices": BoundDeviceStore.maxDevices,
            "todayS": RecordingToday.seconds(now: now(), queue: dir, archive: archiveURL(), prefs: defaults),
            "captureUpload": CaptureUploadStore.statusReport(defaults, activeCapture: activeCaptureParams)]
  }

  /// 暂停 a connected recorder for `s` seconds (0: go on now): targets `device` when specified, else the exact
  /// primary connected device matching `status()` (avoiding cross-device pause when both a bean and an LR exist).
  @discardableResult static func pause(_ s: Int, device: String? = nil) -> Bool {
    if let device, !device.isEmpty {
      if let l = bleLinks[device] { return (try? l.pause(s)) != nil }
      if let b = beanLinks[device] { return b.control(s == 0 ? .resume : .pause(s)) }
      return false
    }
    let bound = BoundDeviceStore.list(defaults)
    for dev in bound {
      if let l = bleLinks[dev.name], l.authorized && l.state["code"] as? String == "connected" {
        return (try? l.pause(s)) != nil
      }
      if let b = beanLinks[dev.name], b.connected {
        return b.control(s == 0 ? .resume : .pause(s))
      }
    }
    if let l = link { return (try? l.pause(s)) != nil }
    if let b = bean { return b.control(s == 0 ? .resume : .pause(s)) }
    return false
  }

  /// 标记这一刻 (the lock screen's button): a mark in the device log at this moment, as a bean's double tap is.
  static func mark() {
    markedAt = now()
    DeviceLog.app(DeviceLog.mine(), "mark", "手机上标记", fields: ["from": "live_activity"], at: markedAt)
  }

  /// Syncs the native recording state into the shared WidgetKit snapshot (preserving cached conversations
  /// for the active account) and reloads timelines. Signed-out state immediately clears the store.
  /// If `expectedEpoch` is provided and no longer matches `WidgetSharedStore.currentEpoch()`, the stale
  /// async callback is dropped without overwriting a post-logout cleared store.
  static func syncWidgetRecordingState(feedback: String?, expectedEpoch: UInt64? = nil) {
    if WidgetSharedStore.isFrozen() { return }
    if let expected = expectedEpoch, expected != WidgetSharedStore.currentEpoch() {
      return
    }
    guard hasCredentials else {
      WidgetSharedStore.clear(freeze: true)
      WidgetCenter.shared.reloadAllTimelines()
      return
    }
    var snap = WidgetSharedStore.load()
    let nowMs = now()
    let st = status()
    let mic = st["mic"] as? [String: Any]
    let micRunning = (mic?["running"] as? Bool == true) || (st["source"] as? String == "both") ||
      (st["source"] as? String == "mic" && st["running"] as? Bool == true)
    let prefsSource = defaults.string(forKey: "source")
    let resolvedSource: String
    if micRunning {
      resolvedSource = "mic"
    } else if prefsSource == "ble" || prefsSource == "mic" {
      resolvedSource = prefsSource!
    } else {
      resolvedSource = (st["source"] as? String) ?? (snap.signedIn ? snap.source : "mic")
    }
    let ble = resolvedSource == "ble"
    let connected = ble && (st["connected"] as? Bool == true)
    let running = st["running"] as? Bool == true
    let hw = st["hw"] as? [String: Any] ?? [:]
    let boundName = (st["tag"] as? String) ?? defaults.string(forKey: "bleName")
    let isBean = ble && (boundName?.hasPrefix("D3200-") == true)
    let pausedUntil = (st["pausedUntil"] as? NSNumber)?.int64Value ?? 0
    let paused = connected && pausedUntil > nowMs
    let hwRecording = hw["recording"] as? Bool

    let recState: WidgetRecordingState
    if !ble {
      recState = running ? .recording : .stopped
    } else if !connected {
      recState = .disconnected
    } else if paused {
      recState = .paused
    } else if hwRecording == false {
      recState = .idle
    } else if running {
      recState = .recording
    } else {
      recState = .disconnected
    }

    let todayS = max(0, RecordingToday.seconds(now: nowMs, queue: dir, archive: archiveURL(), prefs: defaults))
    if !snap.signedIn {
      snap = WidgetSnapshot(signedIn: true, updatedAtMs: 0, recordingState: recState,
                            source: ble ? "ble" : "mic", deviceKind: !ble ? "mic" : (isBean ? "bean" : "lr"),
                            deviceName: boundName, connected: connected, todaySeconds: todayS)
    } else {
      snap.recordingState = recState
      snap.source = ble ? "ble" : "mic"
      snap.deviceKind = !ble ? "mic" : (isBean ? "bean" : "lr")
      snap.deviceName = boundName
      snap.connected = connected
      snap.todaySeconds = todayS
    }
    if let feedback {
      snap.actionFeedback = feedback
      snap.actionFeedbackAtMs = nowMs
    } else if snap.actionFeedbackAtMs > 0 && nowMs - snap.actionFeedbackAtMs > WidgetSnapshot.feedbackTtlMs {
      snap.actionFeedback = nil
      snap.actionFeedbackAtMs = 0
    }
    if WidgetSharedStore.save(snapshot: snap, expectedEpoch: expectedEpoch) {
      WidgetCenter.shared.reloadAllTimelines()
    }
  }

  /// Handles interactive Start/Stop/Resume from iOS 17+ Home Screen widgets inside the host app process.
  /// Fail-closed toggle: a disconnected bean, LR recorder, or unknown source NEVER falls back to phone mic.
  static func handleWidgetToggle() async {
    await MainActor.run {
      guard !WidgetSharedStore.isFrozen() else { return }
      let epoch = WidgetSharedStore.currentEpoch()
      let nowMs = now()
      let st = status()
      let existingSnap = WidgetSharedStore.load()
      let prefsSource = defaults.string(forKey: "source")
      let boundName = (st["tag"] as? String) ?? defaults.string(forKey: "bleName")
      let connected = st["connected"] as? Bool == true
      let running = st["running"] as? Bool == true
      let hw = st["hw"] as? [String: Any] ?? [:]
      let hwRecording = hw["recording"] as? Bool == true
      let pausedUntil = (st["pausedUntil"] as? NSNumber)?.int64Value ?? 0
      let paused = connected && pausedUntil > nowMs
      let plan = WidgetToggleEvaluator.evaluate(
        signedIn: hasCredentials,
        source: prefsSource,
        boundName: boundName,
        connected: connected,
        running: running,
        hwRecording: hwRecording,
        paused: paused,
        snapshotSource: existingSnap.signedIn ? existingSnap.source : nil,
        activeSource: st["source"] as? String
      )
      switch plan {
      case .needSignIn:
        syncWidgetRecordingState(feedback: WidgetWords.feedbackText(for: "notSignedIn"), expectedEpoch: epoch)
      case .reject(let code):
        syncWidgetRecordingState(feedback: WidgetWords.feedbackText(for: code), expectedEpoch: epoch)
      case .stopMic:
        stopMic()
      case .startMic:
        guard AVAudioSession.sharedInstance().recordPermission == .granted else {
          syncWidgetRecordingState(feedback: WidgetWords.feedbackText(for: "noMicPermission"), expectedEpoch: epoch)
          return
        }
        guard let target = queue.target else {
          syncWidgetRecordingState(feedback: WidgetWords.feedbackText(for: "notSignedIn"), expectedEpoch: epoch)
          return
        }
        let values: [String: Any] = [
          "server": target.server,
          "token": target.token,
          "accountId": queue.accountId ?? "",
          "pollTalk": defaults.bool(forKey: "glancePollTalk") && !defaults.bool(forKey: "managedAuth"),
          "device": defaults.string(forKey: "device") ?? UIDevice.current.name,
          "source": "mic",
          "archive": defaults.object(forKey: "archive") as? Bool ?? true,
          "foreground": max(1, defaults.integer(forKey: "foreground")),
          "background": max(1, defaults.integer(forKey: "background")),
        ]
        if start(values, restoring: true) != nil {
          syncWidgetRecordingState(feedback: WidgetWords.feedbackText(for: "openAppToStart"), expectedEpoch: epoch)
        }
      case .beanStart:
        guard let b = bean, b.connected else {
          syncWidgetRecordingState(feedback: WidgetWords.feedbackText(for: "beanNotConnected"), expectedEpoch: epoch)
          return
        }
        _ = b.control(.start) { _ in
          DispatchQueue.main.async { syncWidgetRecordingState(feedback: nil, expectedEpoch: epoch) }
        }
      case .beanStop:
        guard let b = bean, b.connected else {
          syncWidgetRecordingState(feedback: WidgetWords.feedbackText(for: "beanNotConnected"), expectedEpoch: epoch)
          return
        }
        _ = b.control(.stop) { _ in
          DispatchQueue.main.async { syncWidgetRecordingState(feedback: nil, expectedEpoch: epoch) }
        }
      case .beanResume:
        guard let b = bean, b.connected else {
          syncWidgetRecordingState(feedback: WidgetWords.feedbackText(for: "beanNotConnected"), expectedEpoch: epoch)
          return
        }
        _ = b.control(.resume) { _ in
          DispatchQueue.main.async { syncWidgetRecordingState(feedback: nil, expectedEpoch: epoch) }
        }
      case .bleStartLink:
        relink()
        syncWidgetRecordingState(feedback: nil, expectedEpoch: epoch)
      case .blePause:
        _ = pause(CaptureUploadStore.effective(defaults).pauseS)
        syncWidgetRecordingState(feedback: nil, expectedEpoch: epoch)
      case .bleResume:
        _ = pause(0)
        syncWidgetRecordingState(feedback: nil, expectedEpoch: epoch)
      }
    }
  }

  /// A firmware update ended (DfuRun.swift) or a widget asked to reconnect BLE: sync enabled bound devices
  /// (or `device` specifically) without disturbing phone mic or other running links.
  static func relink(device: String? = nil) {
    guard hasCredentials else { return }
    let devices = BoundDeviceStore.list(defaults)
    let needs = device.map { d in devices.contains { $0.name == d && $0.enabled } && bleLinks[d] == nil && beanLinks[d] == nil }
      ?? devices.contains { $0.enabled && bleLinks[$0.name] == nil && beanLinks[$0.name] == nil }
    guard needs else { return }
    syncDevices()
  }

  /// New lengths from the server (the "slices" call, or Uploader from an upload's answer): the running slicer cuts its
  /// next piece with them, the links read them. On the main thread.
  static func slices(_ a: [String: Any]) {
    slicer?.setSlices(fg: a["foreground"] as? Int ?? 1, bg: a["background"] as? Int ?? 20)
    for k in ["foreground", "background"] { defaults.set(a[k] as? Int ?? 20, forKey: k) }
  }

  /// The piece length the BLE links cut the live file into (the microphone's Slicer has its own).
  static func sliceS() -> Int { max(1, defaults.integer(forKey: foregroundApp ? "foreground" : "background")) }

  private static func startMic(_ a: [String: Any], restoring: Bool = false) -> String? {
    guard UploadTarget(a["server"] as? String, a["token"] as? String) != nil else { return "connectionRequired" }
    if !restoring { selectAccount(a, resumeQueue: false) }
    if let dev = a["device"] as? String, !dev.isEmpty { defaults.set(dev, forKey: "device") }
    if let fg = a["foreground"] as? Int { defaults.set(fg, forKey: "foreground") }
    if let bg = a["background"] as? Int { defaults.set(bg, forKey: "background") }
    if slicer != nil {
      BoundDeviceStore.setMicEnabled(defaults, true)
      defaults.set(true, forKey: "active")
      upload()
      return nil
    }
    let cu = CaptureUploadStore.effective(defaults)
    let fg = max(1, defaults.integer(forKey: "foreground"))
    let bg = max(1, defaults.integer(forKey: "background"))
    let s = Slicer(dir: dir, fgS: fg > 0 ? fg : 1, bgS: bg > 0 ? bg : 20,
                   captureGainDb: cu.phoneGainDb, opusBitrateBps: cu.opusBitrateBps)
    s.setForeground(foregroundApp)
    do { try s.start() } catch { return "\(error)" }
    cancelMicRecoveryRetry()
    micRecoveryPending = false
    micRecovery = nil
    applyNotice(.clear)
    if uploader?.note?["code"] as? String == "killed" { uploader?.note = nil }
    slicer = s
    BoundDeviceStore.setMicEnabled(defaults, true)
    defaults.set(now(), forKey: "micActiveAt")
    defaults.set(true, forKey: "active")
    defaults.removeObject(forKey: "end:")  // phone mic's own end marker only
    interruptedAt = nil
    Awake.hold("mic", true)
    if foregroundApp { requestMicNotificationPermissionIfNeeded() }
    upload()
    reportPhoneStatus()
    syncWidgetRecordingState(feedback: nil)
    return nil
  }

  private static func stopMic() {
    BoundDeviceStore.setMicEnabled(defaults, false)
    defaults.removeObject(forKey: "micActiveAt")
    cancelMicRecoveryRetry()
    micRecoveryPending = false
    micRecovery = nil
    if uploader?.note?["code"] as? String == "killed" { uploader?.note = nil }
    applyNotice(.clear)
    if slicer != nil {
      if defaults.object(forKey: "end:") == nil { defaults.set(now(), forKey: "end:") }
      slicer?.stop()
      slicer = nil
    }
    Awake.hold("mic", false)
    defaults.set(anyActive, forKey: "active")
    syncWidgetRecordingState(feedback: nil)
    scheduleDrainAfterStop()
  }

  private static func stopDevice(_ name: String) {
    let tag = Ble.tag(name)
    var stopped = false
    if let l = bleLinks.removeValue(forKey: name) { l.stop(); stopped = true }
    if let b = beanLinks.removeValue(forKey: name) { b.stop(); stopped = true }
    if stopped { defaults.set(now(), forKey: "end:\(tag)") }
    if BeanWifiMutex.holder() == nil || beanLinks.isEmpty { Awake.hold("bean", false) }
    defaults.set(anyActive, forKey: "active")
    syncWidgetRecordingState(feedback: nil)
    scheduleDrainAfterStop()
  }

  private static func syncDevices() {
    guard hasCredentials else { return }
    let bound = BoundDeviceStore.list(defaults)
    let wanted = Dictionary(uniqueKeysWithValues: bound.filter(\.enabled).map { ($0.name, $0) })
    let ts = now()

    for name in Array(bleLinks.keys) where wanted[name] == nil {
      bleLinks.removeValue(forKey: name)?.stop()
      defaults.set(ts, forKey: "end:\(Ble.tag(name))")
    }
    for name in Array(beanLinks.keys) where wanted[name] == nil {
      beanLinks.removeValue(forKey: name)?.stop()
      defaults.set(ts, forKey: "end:\(Ble.tag(name))")
    }
    if BeanWifiMutex.holder() == nil || beanLinks.isEmpty { Awake.hold("bean", false) }

    if !wanted.isEmpty {
      upload()
      let sender = uploader
      let fm = FileManager.default
      let support = queue.support
      let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
      for dev in bound where dev.enabled {
        // Never reconnect a device currently undergoing DFU / SMP OTA when mic or another device toggles.
        if Dfu.busy && (Dfu.activeDeviceName == nil || Dfu.activeDeviceName == dev.name) { continue }
        if dev.isBean {
          guard beanLinks[dev.name] == nil else { continue }
          defaults.removeObject(forKey: "end:\(Ble.tag(dev.name))")
          defaults.removeObject(forKey: "end:\(dev.name)")
          let b = BeanLink(chunks: dir, state: support.appendingPathComponent("bean"), sliceS: sliceS, report: { name, hw in
            sender?.report(name, hw)
            if #available(iOS 17.0, *) { Glance.requestTick() }
          }, candidate: dev.name)
          beanLinks[dev.name] = b
          b.start()
        } else {
          guard bleLinks[dev.name] == nil else { continue }
          defaults.removeObject(forKey: "end:\(Ble.tag(dev.name))")
          let l = BleLink(chunks: dir, undated: queue.documentFolder(docs, "undated"), mirrors: support.appendingPathComponent("recorder"),
                          sliceS: sliceS, foreground: foregroundApp, report: { name, hw in
            sender?.report(name, hw)
            if #available(iOS 17.0, *) { Glance.requestTick() }
          }, deviceName: dev.name)
          bleLinks[dev.name] = l
          l.start()
        }
      }
    }
    defaults.set(anyActive, forKey: "active")
    syncWidgetRecordingState(feedback: nil)
  }

  private static func start(_ a: [String: Any], restoring: Bool = false) -> String? {
    guard UploadTarget(a["server"] as? String, a["token"] as? String) != nil else { return "connectionRequired" }
    if !restoring { selectAccount(a, resumeQueue: false) }
    let src = a["source"] as? String ?? "mic"
    if src == "ble" && !Ownership.maySwitch(defaults) { return "permission_denied" }
    for k in ["device", "source"] { if let v = a[k] as? String { defaults.set(v, forKey: k) } }
    defaults.set(a["foreground"] as? Int ?? 1, forKey: "foreground")
    defaults.set(a["background"] as? Int ?? 20, forKey: "background")
    if src == "ble" {
      syncDevices()
      return nil
    }
    let err = startMic(a, restoring: true)
    if err == nil { syncDevices() }
    return err
  }

  /// Reports phone-mic `hw.capture_upload` status to `/api/device-status` when phone-mic recording is active.
  static func reportPhoneStatus() {
    guard activeCaptureParams != nil else { return }
    let dev = defaults.string(forKey: "device") ?? "phone"
    uploader?.report(dev, [:])
  }

  private static func stop() {
    let ts = now()
    defaults.set(false, forKey: "active")
    BoundDeviceStore.setMicEnabled(defaults, false)
    defaults.removeObject(forKey: "micActiveAt")
    cancelMicRecoveryRetry()
    micRecoveryPending = false
    micRecovery = nil
    if uploader?.note?["code"] as? String == "killed" { uploader?.note = nil }
    applyNotice(.clear)
    Awake.hold("mic", false)
    Awake.hold("bean", false)
    if slicer != nil {
      if defaults.object(forKey: "end:") == nil { defaults.set(ts, forKey: "end:") }
      slicer?.stop()
      slicer = nil
    }
    for (name, l) in bleLinks {
      defaults.set(ts, forKey: "end:\(Ble.tag(name))")
      l.stop()
    }
    bleLinks.removeAll()
    for (name, b) in beanLinks {
      defaults.set(ts, forKey: "end:\(Ble.tag(name))")
      b.stop()
    }
    beanLinks.removeAll()
    syncWidgetRecordingState(feedback: nil)
    scheduleDrainAfterStop()
  }

  private static func scheduleDrainAfterStop() {
    guard hasCredentials, hasAnyBacklog(queue), !isBlockedByPersistedHalt(defaults) else { return }
    upload()
    var task = UIBackgroundTaskIdentifier.invalid
    let release = {
      DispatchQueue.main.async {
        if task != .invalid { UIApplication.shared.endBackgroundTask(task); task = .invalid }
      }
    }
    task = UIApplication.shared.beginBackgroundTask(withName: "stop", expirationHandler: release)
    endAfterQueue(release)
  }

  /// Waits briefly in the background while Uploader drains pending pieces and per-device `end:<device>` markers.
  private static func endAfterQueue(_ done: @escaping () -> Void = {}) {
    let owner = queue
    guard owner.target != nil, hasAnyBacklog(owner), !isBlockedByPersistedHalt(owner.prefs) else { done(); return }
    upload()
    Thread.detachNewThread {
      defer { done() }
      var waited = 0
      while owner.target != nil && hasAnyBacklog(owner) && (uploader?.haltedAt ?? 0) == 0 && waited < 60 {
        Thread.sleep(forTimeInterval: 0.5)
        waited += 1
      }
    }
  }

  /// The system stopped phone-mic recording at `at` and it could not resume: record `end:` (phone mic only)
  /// without ever interfering with any concurrent hardware recorder's `end:<device>`.
  static func gap(from at: Int64) {
    guard defaults.object(forKey: "end:") == nil else { return }
    defaults.set(at, forKey: "end:")
    endAfterQueue()
  }

  static func resumed(after at: Int64) {
    interruptedAt = at
    defaults.removeObject(forKey: "end:")
  }

  /// Request local notification permission once when the user explicitly starts phone-microphone recording in the
  /// foreground, so interruption reminders can fire if a call or VoIP app pauses recording in the background.
  private static func requestMicNotificationPermissionIfNeeded() {
    let center = UNUserNotificationCenter.current()
    center.getNotificationSettings { settings in
      guard settings.authorizationStatus == .notDetermined else { return }
      center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
  }

  /// Apply a MicInterruptNotice policy action to UNUserNotificationCenter (fixed identifier for deduplication).
  /// Monotonic `noticeGeneration` ensures an earlier async `getNotificationSettings` callback cannot post a ghost
  /// notification after `.clear` or overwrite an immediate `.deliverNow` with an older delayed trigger.
  static func applyNotice(_ action: MicInterruptNotice.Action) {
    if !Thread.isMainThread { DispatchQueue.main.async { applyNotice(action) }; return }
    let center = UNUserNotificationCenter.current()
    let id = MicInterruptNotice.identifier
    switch action {
    case .none:
      return
    case .clear:
      noticeGeneration &+= 1
      center.removePendingNotificationRequests(withIdentifiers: [id])
      center.removeDeliveredNotifications(withIdentifiers: [id])
    case .schedule(let delay):
      noticeGeneration &+= 1
      scheduleInterruptNotice(center: center, id: id, delay: delay, gen: noticeGeneration)
    case .deliverNow:
      noticeGeneration &+= 1
      scheduleInterruptNotice(center: center, id: id, delay: nil, gen: noticeGeneration)
    }
  }

  private static func scheduleInterruptNotice(center: UNUserNotificationCenter, id: String, delay: TimeInterval?, gen: UInt64) {
    center.getNotificationSettings { settings in
      let allowed: Bool
      switch settings.authorizationStatus {
      case .authorized, .provisional, .ephemeral: allowed = true
      default: allowed = false
      }
      guard allowed else { return }
      DispatchQueue.main.async {
        guard gen == noticeGeneration else { return }
        let zh = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        let copy = MicInterruptNotice.copy(zh: zh)
        let content = UNMutableNotificationContent()
        content.title = copy.title
        content.body = copy.body
        content.sound = .default
        let trigger: UNNotificationTrigger? = delay.map { UNTimeIntervalNotificationTrigger(timeInterval: max(1, $0), repeats: false) }
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
      }
    }
  }

  /// Called when the user taps the local interruption reminder notification: clear it and trigger immediate recovery.
  static func handleMicInterruptNotificationTap() {
    let work = {
      applyNotice(.clear)
      setForegroundApp(true, forceRecover: true)
    }
    if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
  }

  /// Unified foreground/background state transition shared by Flutter's `foreground` channel and UIKit lifecycle
  /// notifications so `DeviceLog` never misses a transition regardless of which signal arrives first.
  private static func setForegroundApp(_ on: Bool, urgentGlance: Bool = false, forceRecover: Bool = false) {
    if on != foregroundApp {
      DeviceLog.app(DeviceLog.mine(), on ? "foreground" : "background", on ? "App 回到前台" : "App 进了后台")
    }
    foregroundApp = on
    slicer?.setForeground(foregroundApp)
    bleLinks.values.forEach { $0.setForeground(foregroundApp) }
    if foregroundApp {
      onForeground(force: forceRecover)
      if #available(iOS 17.0, *) { Glance.tick(urgent: true) }
    } else {
      cancelMicRecoveryRetry()
    }
    if #available(iOS 17.0, *), on, urgentGlance { Glance.tick(urgent: true) }
  }

  /// Triggered from UIApplication.didBecomeActive, Flutter foreground(true), or a notification tap: reliably resumes
  /// an interrupted live mic slicer or recovers an active mic session after an iOS background kill (even when BLE links are active).
  private static func onForeground(force: Bool) {
    if let s = slicer, s.isInterrupted {
      s.resume(retryInForeground: true, force: force)
    } else if slicer == nil && micRecoveryPending {
      recoverMicAfterKill(force: force)
    }
  }

  /// Explicit user tap on the in-app "Resume recording" CTA (live interrupted slicer or post-kill recovery).
  private static func resumeMicFromUser() -> Bool {
    if let s = slicer, s.isInterrupted {
      s.resume(retryInForeground: true, force: true)
      return !s.isInterrupted
    }
    if slicer == nil && micRecoveryPending {
      recoverMicAfterKill(force: true)
      return slicer != nil
    }
    return false
  }

  private static func cancelMicRecoveryRetry() {
    micRecoveryWork?.cancel()
    micRecoveryWork = nil
    micRecoveryRetry.cancel()
  }

  /// Attempts to automatically restart phone-microphone recording after the process was terminated while mic recording
  /// was active. Independent of BLE links: mic recovery succeeds even while BLE recorders are already restored.
  private static func recoverMicAfterKill(force: Bool) {
    guard micRecoveryPending, slicer == nil, hasCredentials,
          BoundDeviceStore.isMicEnabled(defaults), foregroundApp else { return }
    if AVAudioSession.sharedInstance().recordPermission != .granted {
      cancelMicRecoveryRetry()
      micRecovery = MicKillRecovery.recoveryNote(code: "killedPermission", at: micRecoveryAt)
      DeviceLog.app(DeviceLog.mine(), "killed", "上次手机麦克风录音被系统终止，当前无麦克风权限无法自动恢复", level: "warn")
      endAfterQueue()
      return
    }
    guard let gen = micRecoveryRetry.beginCycle(now: ProcessInfo.processInfo.systemUptime, force: force) else { return }
    micRecoveryWork?.cancel()
    micRecoveryWork = nil
    attemptMicRecovery(gen: gen)
  }

  private static func attemptMicRecovery(gen: UInt64) {
    guard micRecoveryPending, slicer == nil, hasCredentials,
          BoundDeviceStore.isMicEnabled(defaults) else {
      cancelMicRecoveryRetry()
      return
    }
    let fgRaw = defaults.integer(forKey: "foreground"), bgRaw = defaults.integer(forKey: "background")
    let cu = CaptureUploadStore.effective(defaults)
    let s = Slicer(dir: dir, fgS: fgRaw > 0 ? fgRaw : 1, bgS: bgRaw > 0 ? bgRaw : 20,
                   captureGainDb: cu.phoneGainDb, opusBitrateBps: cu.opusBitrateBps)
    s.setForeground(foregroundApp)
    do {
      try s.start()
      cancelMicRecoveryRetry()
      slicer = s
      Awake.hold("mic", true)
      micRecoveryPending = false
      micRecovery = nil
      interruptedAt = micRecoveryAt
      defaults.set(now(), forKey: "micActiveAt")
      defaults.set(true, forKey: "active")
      defaults.removeObject(forKey: "end:")
      upload()
      reportPhoneStatus()
      if uploader?.note?["code"] as? String == "killed" { uploader?.note = nil }
      applyNotice(.clear)
      DeviceLog.app(DeviceLog.mine(), "mic_recovered", "上次手机麦克风录音被系统终止，重新打开 App 后已自动恢复")
      if #available(iOS 17.0, *) { Glance.tick(urgent: true) }
    } catch {
      micRecovery = MicKillRecovery.recoveryNote(code: "killed", at: micRecoveryAt, detail: error.localizedDescription)
      let canRetry = micRecoveryPending && slicer == nil && hasCredentials && BoundDeviceStore.isMicEnabled(defaults)
      if let next = micRecoveryRetry.nextDelay(foreground: foregroundApp, canRetry: canRetry, now: ProcessInfo.processInfo.systemUptime) {
        let work = DispatchWorkItem {
          micRecoveryWork = nil
          guard micRecoveryRetry.isValid(next.generation, foreground: foregroundApp,
                                         canRetry: micRecoveryPending && slicer == nil && hasCredentials && BoundDeviceStore.isMicEnabled(defaults)) else { return }
          attemptMicRecovery(gen: next.generation)
        }
        micRecoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + next.delay, execute: work)
      } else {
        if Uploader.pending(dir) > 0 { uploader?.note = ["code": "killed", "count": Uploader.pending(dir)] }
        DeviceLog.app(DeviceLog.mine(), "killed", "上次用手机麦克风录音时被系统终止，自动恢复失败：\(error.localizedDescription)", level: "warn")
        endAfterQueue()
      }
    }
  }

  private static func installLifecycleObservers() {
    guard lifecycleObservers.isEmpty else { return }
    let nc = NotificationCenter.default
    lifecycleObservers = [
      nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
        setForegroundApp(true)
      },
      nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
        setForegroundApp(false)
      },
    ]
  }

  /// At launch (AppDelegate, before any UI: iOS may be relaunching the app in the background for the BLE recorder): a
  /// piece being written when the process died still decodes up to its last page; send what is left over. The BLE link
  /// comes back by itself: the recorder records anyway, and the link is always on (Android's sticky service).
  static func launch() {
    Store.pieceCreated = { RecordingToday.pieceFinished($0) }  // before any link can write a piece
    // app/ios/e2e/run.sh: settings in the launch environment (only devicectl or a debugger sets one); null removes a key
    if let j = ProcessInfo.processInfo.environment["LR_E2E"], let d = try? JSONSerialization.jsonObject(with: Data(j.utf8)) as? [String: Any] {
      _ = queue  // snapshot any pre-upgrade credentials before applying test settings
      if d.keys.contains("server") || d.keys.contains("token") {
        queue = accounts.select(UploadTarget(d["server"] as? String, d["token"] as? String), accountId: d["accountId"] as? String)
      }
      for (k, v) in d where !["server", "token", "accountId", UploadQueues.selection].contains(k) {
        let u = k.hasPrefix("flutter.") ? UserDefaults.standard : defaults  // flutter.*: the Dart side's shared_preferences
        if v is NSNull { u.removeObject(forKey: k) } else { u.set(v, forKey: k) }
      }
    }
    // app/ios/e2e/uitest.sh kill: the process ends itself after LR_E2E_KILL seconds, as when iOS ends it (not the person
    // swiping it away), to see iOS relaunch it in the background for the recorder (state restoration)
    if let s = ProcessInfo.processInfo.environment["LR_E2E_KILL"].flatMap(Double.init) {
      DispatchQueue.main.asyncAfter(deadline: .now() + s) { kill(getpid(), SIGKILL) }
    }
    let restored = queue
    Ownership.migrate(defaults)
    DeviceLog.start(dir: restored.support, prefs: restored.prefs, target: { restored.target })
    foregroundApp = UIApplication.shared.applicationState != .background
    installLifecycleObservers()
    // what the app says of itself: this launch (in the background: iOS brought it back for the
    // recorder, state restoration: BleLink's restore event says what it kept), how its processes ended and crashed
    // (MetricKit, a day later), what it may do
    DeviceLog.app(DeviceLog.mine(), "launch", foregroundApp ? "App 启动" : "App 启动（在后台被系统拉起）")
    MXMetricManager.shared.add(Metrics.shared)
    permissions(UIApplication.shared.backgroundRefreshStatus)
    let last = queue.recoverPieces()
    WidgetActions.toggleRecording = { await handleWidgetToggle() }
    if #available(iOS 17.0, *) { Glance.run() }
    let enabledDevices = BoundDeviceStore.list(defaults).filter(\.enabled).map(\.name)
    let micWanted = BoundDeviceStore.isMicEnabled(defaults)
    let plan = MicKillRecovery.launchPlan(
      micEnabled: micWanted,
      enabledBleDevices: enabledDevices,
      hasCredentials: hasCredentials,
      foreground: foregroundApp
    )
    // 1. Background BLE restoration runs independently of phone-mic state.
    if !plan.restoreBleDevices.isEmpty {
      syncDevices()
    }
    // 2. Phone-mic recovery runs independently in foreground or defers until foreground.
    switch plan.micAction {
    case .none:
      if plan.restoreBleDevices.isEmpty && hasAnyBacklog(queue) && !isBlockedByPersistedHalt(defaults) {
        upload()
        endAfterQueue()
      }
    case .clearStale:
      BoundDeviceStore.setMicEnabled(defaults, false)
      defaults.set(false, forKey: "active")
      defaults.removeObject(forKey: "micActiveAt")
    case .deferUntilForeground:
      let savedAt = (defaults.object(forKey: "micActiveAt") as? NSNumber)?.int64Value ?? 0
      micRecoveryPending = true
      micRecoveryAt = last > 0 ? last : (savedAt > 0 ? savedAt : now())
      micRecovery = MicKillRecovery.recoveryNote(code: "killed", at: micRecoveryAt)
      upload()
      if last > 0 { defaults.set(last, forKey: "end:") }
      endAfterQueue()
    case .autoRecoverNow:
      let savedAt = (defaults.object(forKey: "micActiveAt") as? NSNumber)?.int64Value ?? 0
      micRecoveryPending = true
      micRecoveryAt = last > 0 ? last : (savedAt > 0 ? savedAt : now())
      upload()
      if last > 0 { defaults.set(last, forKey: "end:") }
      recoverMicAfterKill(force: true)
    }
  }

  /// One uploader for the queue directory; a new start only refreshes its settings, so no piece goes twice.
  /// Never clears a persisted 401/403/identityChanged upload halt unless `clearHalt` is explicitly requested.
  private static func upload(clearHalt: Bool = false) {
    guard hasCredentials else { return }
    let activeQueue = queue
    let u = uploader ?? Uploader(
      owner: activeQueue,
      extraQueues: { accounts.drainQueues(for: activeQueue) },
      onExtraDrained: { scope in accounts.markDrainScopeFinished(scope, ownerKey: activeQueue.queueOwnerKey) }
    )
    u.device = defaults.string(forKey: "device") ?? "phone"
    if clearHalt { u.retry() }
    if uploader == nil { uploader = u; u.start() }
  }

  static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

  /// Where finished pieces are archived while the 设置 › 保存录音 switch is on (nil: they are dropped after upload).
  static func archiveURL() -> URL? {
    return queue.copyDays == 0 ? nil : queue.copies
  }

  /// The phone, for the status sent with its recorder's: this build, the system, the model identifier
  /// (iPhone18,1; never the name the person gave the phone), its battery and whether it saves power or runs hot (iOS
  /// slows or ends apps then), and this app's memory. Off the main thread (UIDevice is read on it).
  static func phone() -> [String: Any] {
    var u = utsname()
    uname(&u)
    let machine = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    let (level, battery) = DispatchQueue.main.sync {
      UIDevice.current.isBatteryMonitoringEnabled = true
      permissions(UIApplication.shared.backgroundRefreshStatus)  // with each status: a change while the app runs
      return (UIDevice.current.batteryLevel, UIDevice.current.batteryState)
    }
    let p = ProcessInfo.processInfo, v = p.operatingSystemVersion
    return ["app": DeviceLog.version, "os": "iOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)", "phone": machine,
            "phone_battery": level >= 0 ? Int((level * 100).rounded()) : NSNull(),
            "phone_charging": battery == .unknown ? NSNull() : battery != .unplugged, "app_mb": footprintMB()].merging(heat()) { $1 }
  }

  /// Whether the phone saves power or runs hot: ProcessInfo's, any thread, not the main one's.
  static func heat() -> [String: Any] {
    let p = ProcessInfo.processInfo
    return ["low_power": p.isLowPowerModeEnabled, "thermal": ["nominal", "fair", "serious", "critical"][min(p.thermalState.rawValue, 3)]]
  }

  /// What the app may do, logged when it changes and the first time: Bluetooth, without which nothing connects;
  /// background app refresh (also off in Low Power Mode). On the main thread.
  static func permissions(_ refresh: UIBackgroundRefreshStatus) {
    let ble = CBManager.authorization
    let line = [ble == .allowedAlways ? "蓝牙权限 有" : ble == .notDetermined ? "蓝牙权限 还没问" : "蓝牙权限 无",
                refresh == .available ? "后台刷新 开" : "后台刷新 关"].joined(separator: " · ")
    guard line != defaults.string(forKey: "perms") else { return }
    defaults.set(line, forKey: "perms")
    DeviceLog.app(DeviceLog.mine(), "permissions", "权限：\(line)", level: ble == .allowedAlways ? nil : "warn")
  }

  /// This process's memory as iOS counts it against the app's limit (phys_footprint), in MB.
  static func footprintMB() -> Int {
    var info = task_vm_info_data_t()
    var n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) }
    }
    return kr == KERN_SUCCESS ? Int(info.phys_footprint >> 20) : -1
  }

  static func clock(_ ms: Int64) -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
  }
}

/// What iOS reports of the app afterwards (MetricKit): every day how its processes ended in front and in
/// the background (the memory limit, memory pressure, the watchdog, a crash...), and on the next launch each crash (its
/// kind, the reason iOS gave, the first frames as binary+offset), hang, CPU or disk-write overrun. No data.
final class Metrics: NSObject, MXMetricManagerSubscriber {
  static let shared = Metrics()

  func didReceive(_ payloads: [MXMetricPayload]) {
    for p in payloads {
      guard let x = p.applicationExitMetrics else { continue }
      let f = x.foregroundExitData, b = x.backgroundExitData
      let fg = ["正常": f.cumulativeNormalAppExitCount, "内存超限": f.cumulativeMemoryResourceLimitExitCount, "看门狗": f.cumulativeAppWatchdogExitCount,
                "非法访问": f.cumulativeBadAccessExitCount, "非法指令": f.cumulativeIllegalInstructionExitCount, "异常": f.cumulativeAbnormalExitCount]
      let bg = ["正常": b.cumulativeNormalAppExitCount, "内存超限": b.cumulativeMemoryResourceLimitExitCount, "内存紧张": b.cumulativeMemoryPressureExitCount,
                "CPU 超限": b.cumulativeCPUResourceLimitExitCount, "看门狗": b.cumulativeAppWatchdogExitCount, "非法访问": b.cumulativeBadAccessExitCount,
                "非法指令": b.cumulativeIllegalInstructionExitCount, "异常": b.cumulativeAbnormalExitCount,
                "挂起时占着文件": b.cumulativeSuspendedWithLockedFileExitCount, "后台任务超时": b.cumulativeBackgroundTaskAssertionTimeoutExitCount]
      let said = { (c: [String: Int]) in c.filter { $0.value > 0 }.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: "、") }
      guard !(fg.values.allSatisfy { $0 == 0 } && bg.values.allSatisfy { $0 == 0 }) else { continue }
      let bad = (fg.merging(bg) { $0 + $1 }).contains { $0.key != "正常" && $0.value > 0 }
      DeviceLog.app(DeviceLog.mine(), "exits", "App 进程结束（过去一天）：前台 \(said(fg).isEmpty ? "无" : said(fg))；后台 \(said(bg).isEmpty ? "无" : said(bg))",
                    level: bad ? "warn" : nil, fields: ["fg": fg.filter { $0.value > 0 }, "bg": bg.filter { $0.value > 0 }, "build": p.metaData?.applicationBuildVersion ?? NSNull()],
                    at: Metrics.ms(p.timeStampEnd))
    }
  }

  func didReceive(_ payloads: [MXDiagnosticPayload]) {
    for p in payloads {
      let at = Metrics.ms(p.timeStampEnd)
      for c in p.crashDiagnostics ?? [] {
        let frames = DeviceLog.frames(c.callStackTree.jsonRepresentation())
        DeviceLog.app(DeviceLog.mine(), "crash", "崩溃：exception \(c.exceptionType?.intValue ?? -1) code \(c.exceptionCode?.intValue ?? -1) signal \(c.signal?.intValue ?? -1)" +
                      (c.terminationReason.map { "，\($0.prefix(120))" } ?? "") + "；\(frames.joined(separator: " < "))", level: "error",
                      fields: ["build": c.metaData.applicationBuildVersion, "frames": frames], at: at)
      }
      let hangs = p.hangDiagnostics ?? [], cpu = p.cpuExceptionDiagnostics ?? [], disk = p.diskWriteExceptionDiagnostics ?? []
      guard !hangs.isEmpty || !cpu.isEmpty || !disk.isEmpty else { continue }
      let longest = hangs.map { $0.hangDuration.converted(to: .seconds).value }.max() ?? 0
      let wrote = disk.map { $0.totalWritesCaused.converted(to: .megabytes).value }.reduce(0, +)
      DeviceLog.app(DeviceLog.mine(), "diagnostics", [hangs.isEmpty ? nil : "卡顿 \(hangs.count) 次（最长 \(String(format: "%.1f", longest)) 秒）",
                                                      cpu.isEmpty ? nil : "CPU 超限 \(cpu.count) 次",
                                                      disk.isEmpty ? nil : "写盘超限 \(disk.count) 次（\(Int(wrote)) MB）"].compactMap { $0 }.joined(separator: "，"),
                    level: "warn", fields: ["hangs": hangs.count, "cpu": cpu.count, "disk": disk.count], at: at)
    }
  }

  static func ms(_ d: Date) -> Int64 { Int64(d.timeIntervalSince1970 * 1000) }
}

/// The recording on the lock screen and in the Dynamic Island (LiveActivity/): one Live Activity for the recording,
/// begun while the app is in front, refreshed when its state changes or every few minutes, ended with the recording.
/// The 8-hour ActivityKit limit is renewed without duplicates: one foreground visit may schedule one replacement for
/// iOS 26+ (a background chain therefore covers at most 16 hours before the next foreground); in the foreground an
/// expiring card is replaced early; on older iOS the next foreground starts a new one.
/// The conversation only with 设置 › 锁屏显示对话内容 on (off by default).
@available(iOS 17.0, *)
enum Glance {
  static let talkMs: Int64 = 180_000  // an answer older than this (no uploads: offline, stopped) is not shown
  private static var timer: DispatchSourceTimer?
  private static var shown: RecordingAttributes.ContentState?
  private static var shownId: String?
  private static var shownAt = Date.distantPast
  private static var startRefusedSaid = false
  private static var busy = false
  private static var pendingKick = false
  private static var pendingUrgent = false
  private static var pendingReset = false
  private static var tickWaiters: [CheckedContinuation<Void, Never>] = []
  private static var delayedTick: DispatchWorkItem?
  private static var delayedTickAt: Date?
  private static var syncWatch = GlanceSyncWatch()
  private static var idleWatch = GlanceIdleWatch()
  private static var pushTokenTasksStarted = false
  private static var observedUpdateActivityIds = Set<String>()
  private static var latestStartToken: [String: Any]?
  private static var latestUpdateTokens: [String: [String: Any]] = [:]
  private static let sessionStore = UserDefaults(suiteName: "recorder")!
  private static let sessionGenKey = "glanceSessionGen"
  private static let sessionFloorKey = "glanceSessionFloorSec"
  private static var sessionGeneration: UInt64 = {
    let saved = (sessionStore.object(forKey: "glanceSessionGen") as? NSNumber)?.uint64Value ?? 0
    return max(1, saved)
  }()
  private static var sessionFloorSec: Int64 = (sessionStore.object(forKey: "glanceSessionFloorSec") as? NSNumber)?.int64Value ?? 0

  /// Signed-in default ON, immediately OFF on sign-out or explicit `glance(false)`.
  private static var isGlanceEnabled: Bool {
    Recorder.hasCredentials && (Recorder.defaults.object(forKey: "glance") as? Bool ?? true)
  }

  /// Current session binding (account, server, generation, monotonic clear floor) passed into GlanceModel (P1-1).
  static func currentSessionScope() -> GlanceModel.SessionScope {
    GlanceModel.SessionScope(
      ownerKey: Recorder.hasCredentials ? Recorder.queue.key : "",
      server: Recorder.queue.target?.server,
      accountId: Recorder.queue.accountId,
      generation: sessionGeneration,
      floorSec: sessionFloorSec)
  }

  /// Synchronously advances generation & monotonic clear floor and mirrors the active session scope
  /// into the App Group store so the LiveActivity widget extension hides wrong-owner cards immediately (P1-1b).
  private static func advanceSessionFloor(nowSec: Int64) {
    sessionGeneration &+= 1
    if sessionGeneration == 0 { sessionGeneration = 1 }
    if nowSec > sessionFloorSec { sessionFloorSec = nowSec }
    sessionStore.set(NSNumber(value: sessionGeneration), forKey: sessionGenKey)
    sessionStore.set(NSNumber(value: sessionFloorSec), forKey: sessionFloorKey)
    GlanceSessionStore.save(currentSessionScope())
  }

  static func onSessionChanged(nowSec: Int64, completion: (() -> Void)? = nil) {
    advanceSessionFloor(nowSec: nowSec)
    clearLiveSummary(advanceFloor: false, completion: completion)
  }

  private static var lastPauseTarget: String?

  static func run() {  // at launch, on main
    guard timer == nil else { return }
    GlanceSessionStore.save(currentSessionScope())
    Store.pieceCreated = { RecordingToday.pieceFinished($0) }
    RecordingToday.bootstrap(queue: Recorder.dir, archive: Recorder.archiveURL(), prefs: Recorder.defaults, now: Recorder.now())
    RecordingActions.pause = { s in
      _ = await MainActor.run { Recorder.pause(s, device: lastPauseTarget) }
      await performTick(urgent: true)
    }
    RecordingActions.mark = {
      await MainActor.run { Recorder.mark() }
      await performTick(urgent: true)
    }
    startPushTokenObservers()
    let t = DispatchSource.makeTimerSource(queue: .main)
    t.schedule(deadline: .now() + 1, repeating: 2)
    t.setEventHandler { tick() }
    t.resume()
    timer = t
    tick(urgent: true)
  }

  /// Cached silent-push token events (`apns_live_start` + live non-OTA `apns_live_update`) for cold-start Flutter sync.
  static func cachedPushTokens() -> [[String: Any]] {
    var out: [[String: Any]] = []
    if let start = latestStartToken { out.append(start) }
    out.append(contentsOf: latestUpdateTokens.values)
    return out
  }

  /// Re-deliver any cached ActivityKit push tokens once Flutter attaches its MethodChannel.
  static func flushPushTokens() {
    DispatchQueue.main.async {
      guard let m = Recorder.messenger else { return }
      let ch = FlutterMethodChannel(name: "live_record/recorder", binaryMessenger: m)
      for payload in cachedPushTokens() {
        ch.invokeMethod("pushToken", arguments: payload)
      }
    }
  }

  @MainActor
  private static func emitPushToken(kind: String, tokenData: Data, activityId: String?) {
    let hex = GlanceModel.hexToken(tokenData)
    guard !hex.isEmpty else { return }
    var payload: [String: Any] = [
      "platform": "ios",
      "kind": kind,
      "token": hex,
      "device_id": Recorder.defaults.string(forKey: "device") ?? UIDevice.current.name,
      "app_version": DeviceLog.version,
    ]
    if kind == "apns_live_start" {
      latestStartToken = payload
    } else if let activityId, !activityId.isEmpty {
      payload["activity_id"] = activityId
      latestUpdateTokens[activityId] = payload
    } else {
      return
    }
    if let m = Recorder.messenger {
      FlutterMethodChannel(name: "live_record/recorder", binaryMessenger: m).invokeMethod("pushToken", arguments: payload)
    }
  }

  /// Clears a finished/dismissed live-summary activity's `apns_live_update` token from cache and notifies Flutter,
  /// while keeping device-level `apns_live_start` intact.
  @MainActor
  private static func revokeUpdateToken(activityId: String) {
    observedUpdateActivityIds.remove(activityId)
    let removed = latestUpdateTokens.removeValue(forKey: activityId)
    guard let removed else { return }
    var payload: [String: Any] = [
      "platform": "ios",
      "kind": "apns_live_update",
      "activity_id": activityId,
    ]
    if let tok = removed["token"] as? String {
      payload["token"] = tok
    }
    if let m = Recorder.messenger {
      FlutterMethodChannel(name: "live_record/recorder", binaryMessenger: m).invokeMethod("pushTokenRevoked", arguments: payload)
    }
  }

  @MainActor
  private static func observePushTokens(for activity: Activity<RecordingAttributes>) {
    guard GlanceModel.shouldObserveUpdateToken(mode: activity.content.state.mode) else { return }
    let id = activity.id
    guard observedUpdateActivityIds.insert(id).inserted else { return }
    Task {
      for await tokenData in activity.pushTokenUpdates {
        let allowed = GlanceModel.shouldObserveUpdateToken(mode: activity.content.state.mode)
        if !allowed { continue }
        await MainActor.run { emitPushToken(kind: "apns_live_update", tokenData: tokenData, activityId: id) }
      }
      await MainActor.run { revokeUpdateToken(activityId: id) }
    }
    Task {
      for await state in activity.activityStateUpdates {
        if state == .ended || state == .dismissed {
          await MainActor.run { revokeUpdateToken(activityId: id) }
          break
        } else if state == .stale {
          await MainActor.run { requestTick(urgent: true) }
        }
      }
    }
  }

  private static func startPushTokenObservers() {
    guard !pushTokenTasksStarted else { return }
    pushTokenTasksStarted = true
    if #available(iOS 17.2, *) {
      Task {
        for await tokenData in Activity<RecordingAttributes>.pushToStartTokenUpdates {
          await MainActor.run { emitPushToken(kind: "apns_live_start", tokenData: tokenData, activityId: nil) }
        }
      }
    }
    Task { @MainActor in
      for a in Activity<RecordingAttributes>.activities where GlanceModel.shouldObserveUpdateToken(mode: a.content.state.mode) {
        observePushTokens(for: a)
      }
    }
    Task {
      for await activity in Activity<RecordingAttributes>.activityUpdates {
        await MainActor.run { observePushTokens(for: activity) }
      }
    }
  }

  /// Called from uploader/link threads: coalesce to the next main turn. The tick itself throttles updates.
  static func requestTick(urgent: Bool = false) {
    DispatchQueue.main.async { tick(urgent: urgent) }
  }

  /// 设置 › 锁屏显示对话内容 turned off: cancel a pending card snapshot made with the old privacy choice and
  /// immediately dismiss any active live-summary Live Activity.
  static func privacyChanged() {
    pendingReset = true
    requestTick(urgent: true)
  }

  /// Immediately dismiss every non-OTA Live Activity and revoke its `apns_live_update` token
  /// (called on glance off, logout, or account switch). Invokes `completion` on MainActor only after
  /// every `Activity.end(..., dismissalPolicy: .immediate)` finishes.
  static func clearLiveSummary(advanceFloor: Bool = true, completion: (() -> Void)? = nil) {
    if advanceFloor {
      advanceSessionFloor(nowSec: Recorder.now() / 1000)
    }
    let clearGen = sessionGeneration
    pendingReset = true
    Task { @MainActor in
      cancelDelayedTick()
      let liveActivities = Activity<RecordingAttributes>.activities.filter { $0.content.state.mode != .updating }
      for a in liveActivities {
        await a.end(nil, dismissalPolicy: .immediate)
        revokeUpdateToken(activityId: a.id)
      }
      for staleId in Array(latestUpdateTokens.keys) {
        revokeUpdateToken(activityId: staleId)
      }
      if shown?.mode != .updating {
        shown = nil; shownId = nil; shownAt = .distantPast
      }
      if sessionGeneration == clearGen {
        await performTick(urgent: true)
      }
      completion?()
    }
  }

  /// Schedule a main-actor tick without blocking the caller.
  static func tick(urgent: Bool = false) {
    Task { @MainActor in await performTick(urgent: urgent) }
  }

  private static func severity(of s: RecordingAttributes.ContentState) -> GlanceSeverity {
    GlanceModel.severity(mode: s.mode, battery: s.battery, uploadIssue: s.uploadIssue, behindS: s.behindS,
                         behindDeferred: s.behindDeferred, dfuStage: s.dfuStage,
                         lowBatteryPct: s.lowBatteryPct, backlogBehindS: s.backlogBehindS)
  }

  /// What it shows for a status() (Recorder.status), or nil: nothing recording. `glance`: the conversation and the
  /// recorder's Bluetooth name too (off: a generic name).
  static func state(_ s: [String: Any], talk: [String: Any]?, talkAt: Int64, glance: Bool, markedAt: Int64,
                    todayS: Int, now: Int64, syncStalled: Bool = false, dfuStage: GlanceDfuStage? = nil) -> RecordingAttributes.ContentState? {
    if let dfuStage {
      let dfu = s["dfu"] as? [String: Any]
      let name = glance ? ((s["tag"] as? String) ?? Recorder.defaults.string(forKey: "bleName").map(Ble.tag)) : nil
      let pct: Int?
      switch dfuStage {
      case .uploading: pct = (dfu?["pct"] as? NSNumber).map { max(0, min(100, $0.intValue)) }
      case .done: pct = 100
      default: pct = nil
      }
      let kbps: Double? = dfuStage == .uploading ? (dfu?["kbps"] as? NSNumber)?.doubleValue : nil
      return RecordingAttributes.ContentState(
        mode: .updating, source: "ble", deviceName: name, pausable: false,
        dfuStage: dfuStage, dfuPct: pct, dfuKbps: kbps)
    }
    let source = s["source"] as? String ?? "mic"
    let ble = source == "ble", connected = s["connected"] as? Bool == true
    let hw = s["hw"] as? [String: Any] ?? [:]
    let pausedUntil = s["pausedUntil"] as? Int64 ?? 0
    let parsedTalk: RecordingAttributes.Talk? = {
      guard glance, let t = talk else { return nil }
      let stateStr = t["state"] as? String
      guard stateStr == "going" || stateStr == "done" else { return nil }
      let summaryStatus = ((t["summary_status"] as? String) ?? (t["summaryStatus"] as? String))?
        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if summaryStatus == "failed" { return nil }
      let convId = (t["conversation_id"] as? String) ?? (t["conversationId"] as? String)
      let title = (t["title"] as? String).flatMap { let s = $0.trimmingCharacters(in: .whitespacesAndNewlines); return s.isEmpty ? nil : s }
      let summary = (t["summary"] as? String).flatMap { let s = $0.trimmingCharacters(in: .whitespacesAndNewlines); return s.isEmpty ? nil : s }
      let displayTitle = (t["display_title"] as? String ?? t["displayTitle"] as? String)
        .flatMap { GlanceModel.cleanSummaryText($0, maxChars: GlanceModel.maxDisplayTitleChars) }
      let displayBody = (t["display_body"] as? String ?? t["displayBody"] as? String)
        .flatMap { GlanceModel.cleanDisplayBody($0, maxChars: GlanceModel.maxDisplayBodyChars) }
      let deepLink = (t["deep_link"] as? String ?? t["deepLink"] as? String)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let speakers = (t["speakers"] as? [String])?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
      let rawUpdatedAt = (t["updated_at"] as? NSNumber)?.int64Value ?? (t["updatedAt"] as? NSNumber)?.int64Value
      let rawStaleAfter = (t["stale_after"] as? NSNumber)?.int64Value ?? (t["staleAfter"] as? NSNumber)?.int64Value
      let rawSummarized = t["summarized"] as? Bool
      let summarized = rawSummarized == true
      let isGoing = stateStr == "going"
      let nowSec = now / 1000
      if isGoing {
        if talkAt > 0 && now - talkAt > talkMs { return nil }
        if let stale = rawStaleAfter, stale > 0, nowSec >= stale { return nil }
      } else {
        if let stale = rawStaleAfter, stale > 0 {
          if nowSec >= stale { return nil }
        } else if talkAt > 0 && now - talkAt > talkMs {
          return nil
        }
      }
      let effectiveUpdatedAt: Int64? = (rawUpdatedAt ?? 0) > 0 ? rawUpdatedAt : (talkAt > 0 ? talkAt / 1000 : nil)
      let effectiveStaleAfter: Int64? = {
        if let stale = rawStaleAfter, stale > 0 { return stale }
        if talkAt > 0 { return (talkAt / 1000) + (talkMs / 1000) }
        return nil
      }()
      let hasEnd = !((t["end"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
      let explicitSummarizedPresent = rawSummarized != nil && (convId != nil || hasEnd || (rawStaleAfter ?? 0) > 0 || displayTitle != nil)
      let candidate = RecordingAttributes.Talk(
        going: isGoing,
        people: (t["speaker_count"] as? NSNumber)?.intValue ?? (t["people"] as? NSNumber)?.intValue ?? (speakers?.count ?? 0),
        minutes: ((t["speech_s"] as? NSNumber)?.intValue ?? 0) / 60,
        topic: (t["topic"] as? String).flatMap { $0.isEmpty ? nil : $0 },
        summarized: summarized || (!isGoing && summary != nil),
        todos: (t["todos"] as? NSNumber)?.intValue ?? 0,
        conversationId: convId,
        title: title,
        summary: summary,
        speakers: speakers,
        updatedAt: effectiveUpdatedAt,
        staleAfter: effectiveStaleAfter,
        displayTitle: displayTitle,
        displayBody: displayBody,
        deepLink: deepLink,
        summaryStatus: summaryStatus,
        accountId: Recorder.queue.accountId,
        server: Recorder.queue.target?.server,
        ownerKey: Recorder.hasCredentials ? Recorder.queue.key : nil,
        summarizedPresent: explicitSummarizedPresent || summary != nil)
      return candidate.hasLiveSummary ? candidate : nil
    }()
    let activeOwner = Recorder.hasCredentials ? Recorder.queue.key : nil
    let devices = (s["devices"] as? [[String: Any]]) ?? []
    let primaryDev = devices.first { $0["connected"] as? Bool == true } ?? devices.first { $0["running"] as? Bool == true }
    lastPauseTarget = primaryDev?["name"] as? String
    let anyUnpausedHwRecording = devices.contains { d in
      let conn = d["connected"] as? Bool == true
      let devPaused = (d["pausedUntil"] as? NSNumber)?.int64Value ?? 0 > now
      let devHw = d["hw"] as? [String: Any]
      let isBean = (d["kind"] as? String) == BoundDeviceStore.kindBean || (d["name"] as? String)?.hasPrefix("D3200-") == true
      return conn && !devPaused && (!isBean || devHw?["recording"] as? Bool == true)
    }
    let effectivePausedUntil: Int64 = (source == "both" || anyUnpausedHwRecording) ? 0 : pausedUntil
    guard let mode = GlanceModel.mode(running: s["running"] as? Bool == true, source: source, connected: connected,
                                      hwRecording: hw["recording"] as? Bool, pausedUntil: effectivePausedUntil, now: now) else {
      if let liveTalk = parsedTalk, liveTalk.hasLiveSummary {
        return RecordingAttributes.ContentState(mode: .recording, source: source, talk: liveTalk,
                                                ownerKey: activeOwner, sessionGen: sessionGeneration)
      }
      return nil
    }
    let note = s["note"] as? [String: Any]
    let pending = (s["pending"] as? NSNumber)?.intValue ?? 0
    let oldest = (s["oldest"] as? NSNumber)?.int64Value ?? 0
    let pendingAge = oldest > 0 ? max(0, Int((now - oldest) / 1000)) : 0
    let sync = s["sync"] as? [String: Any]
    let owed = (sync?["owed_s"] as? NSNumber)?.intValue ?? 0
    let stuck = (sync?["stuck_s"] as? NSNumber)?.intValue ?? 0
    let eta = (sync?["eta_s"] as? NSNumber)?.intValue ?? (hw["backlog_eta_s"] as? NSNumber)?.intValue ?? 0
    let total = (sync?["total_kb"] as? NSNumber)?.int64Value ?? 0
    let done = (sync?["done_kb"] as? NSNumber)?.int64Value ?? 0
    let leftKb = max(0, total - done)
    let behind = GlanceModel.behindSeconds(owedS: owed, stuckS: stuck, leftKb: leftKb, etaS: eta)
    // held until recording stops, or parked for a retry: the phone cannot hurry it, so it never warns
    let deferred = sync?["held"] as? String != nil || sync?["phase"] as? String == "stuck"
    let cu = CaptureUploadStore.effective(Recorder.defaults)
    let issue = GlanceModel.uploadIssue(noteCode: note?["code"] as? String,
                                        fails: (s["uploadFails"] as? NSNumber)?.intValue ?? 0,
                                        haltedAt: (s["uploadHaltedAt"] as? NSNumber)?.int64Value ?? 0,
                                        pending: pending, pendingAgeS: pendingAge, behindS: behind,
                                        syncStalled: syncStalled, behindDeferred: deferred,
                                        backlogBehindS: cu.recorderBacklogS, pendingBacklogAgeS: cu.pendingAgeS)
    func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
    // Compute warning flags at exact second resolution before rounding display values to whole minutes.
    let behindWarn = GlanceModel.warnsBehind(behind, deferred: deferred, thresholdS: cu.recorderBacklogS)
    let pendingWarn = pending > 0 && pendingAge >= cu.pendingAgeS
    // Whole minutes in the content state: seconds would change every tick and make the app push far too often.
    let behindMin = behind >= 60 ? behind / 60 * 60 : 0
    let pendingAgeMin = pendingAge >= 60 ? pendingAge / 60 * 60 : 0
    let todayMin = todayS >= 60 ? todayS / 60 * 60 : 0
    var st = RecordingAttributes.ContentState(
      mode: mode, source: source, deviceName: ble && glance ? (s["tag"] as? String) : nil,
      pausedUntil: mode == .paused ? date(pausedUntil) : nil,
      battery: ble && connected ? (hw["battery"] as? NSNumber)?.intValue : nil,
      behindS: behindMin, pendingPieces: pending, pendingAgeS: pendingAgeMin, uploadIssue: issue,
      pausable: ble && connected && mode != .idle,
      markedAt: markedAt > 0 && now - markedAt < 60_000 ? date(markedAt) : nil, todayS: max(0, todayMin),
      behindDeferred: deferred && behindMin > 0,
      ownerKey: activeOwner, sessionGen: sessionGeneration,
      lowBatteryPct: cu.lowBatteryPct, backlogBehindS: cu.recorderBacklogS,
      pendingBacklogAgeS: cu.pendingAgeS, pauseS: cu.pauseS,
      behindWarn: behindWarn, pendingWarn: pendingWarn)
    st.talk = parsedTalk
    return st
  }

  private static func content(_ st: RecordingAttributes.ContentState, staleDate: Date) -> ActivityContent<RecordingAttributes.ContentState> {
    ActivityContent(state: st, staleDate: staleDate)
  }

  private static func stateOf(_ a: Activity<RecordingAttributes>) -> GlanceActivity.State? {
    if #available(iOS 26.0, *), a.activityState == .pending { return .pending }
    switch a.activityState {
    case .active: return .active
    case .stale: return .stale
    default: return nil
    }
  }

  private static func staleDate(for st: RecordingAttributes.ContentState, now: Date) -> Date {
    if let staleAfter = st.talk?.staleAfter, staleAfter > 0 {
      return Date(timeIntervalSince1970: Double(staleAfter))
    }
    return now.addingTimeInterval(GlanceModel.staleAfterS)
  }

  @MainActor
  private static func startNow(_ st: RecordingAttributes.ContentState, now: Date) -> Bool {
    guard ActivityAuthorizationInfo().areActivitiesEnabled else { return false }
    let targetStale = staleDate(for: st, now: now)
    do {
      let activity: Activity<RecordingAttributes>
      if st.mode == .updating {
        // Hardware OTA stays strictly local: never request or report an APNs push-to-update token.
        activity = try Activity.request(attributes: RecordingAttributes(startedAt: now),
                                        content: content(st, staleDate: targetStale), pushType: nil)
      } else {
        do {
          // Prefer pushType: .token so APNs Push-to-Update/End can silently refresh or dismiss the summary.
          activity = try Activity.request(attributes: RecordingAttributes(startedAt: now),
                                          content: content(st, staleDate: targetStale), pushType: .token)
        } catch {
          // Self-hosted builds or simulators without push entitlements fall back cleanly to local updates.
          activity = try Activity.request(attributes: RecordingAttributes(startedAt: now),
                                          content: content(st, staleDate: targetStale), pushType: nil)
        }
        observePushTokens(for: activity)
      }
      shown = st; shownId = activity.id; shownAt = now; startRefusedSaid = false
      return true
    } catch {
      if !startRefusedSaid {
        startRefusedSaid = true  // once a launch: iOS refuses while it is off for the app, or too many are on
        DeviceLog.app(DeviceLog.mine(), "live_activity", "锁屏实时活动没开起来：\(error)", level: "warn")
      }
      return false
    }
  }

  /// Called when the app is terminated normally: no Live Activity may outlive the session. Wait briefly for
  /// Activity.end; keep the stored pending target when the wait timed out so the next launch can clean it up.
  static func shutdown() {
    let all = Activity<RecordingAttributes>.activities
    if all.isEmpty {
      Recorder.defaults.removeObject(forKey: "glancePendingAt")
    } else {
      let done = DispatchSemaphore(value: 0)
      Task.detached {
        for a in all { await a.end(nil, dismissalPolicy: .immediate) }
        done.signal()
      }
      if done.wait(timeout: .now() + 0.8) == .success {
        Recorder.defaults.removeObject(forKey: "glancePendingAt")
      }
    }
    latestUpdateTokens.removeAll()
    observedUpdateActivityIds.removeAll()
    cancelDelayedTick()
    shown = nil; shownId = nil; shownAt = .distantPast
    syncWatch.reset()
    idleWatch.reset()
  }

  private static func currentState(nowMs: Int64) -> RecordingAttributes.ContentState? {
    let raw = Recorder.status()
    let connected = raw["connected"] as? Bool == true
    let dfu = raw["dfu"] as? [String: Any]
    if let dfuStage = GlanceModel.dfuStage(busy: raw["dfuBusy"] as? Bool == true, code: dfu?["code"] as? String,
                                           endedAtMs: Dfu.endedAt, connected: connected, nowMs: nowMs) {
      syncWatch.reset()
      return state(raw, talk: nil, talkAt: 0, glance: isGlanceEnabled,
                   markedAt: 0, todayS: 0, now: nowMs, syncStalled: false, dfuStage: dfuStage)
    }
    let source = raw["source"] as? String ?? "mic"
    let hw = raw["hw"] as? [String: Any] ?? [:]
    let pausedUntil = raw["pausedUntil"] as? Int64 ?? 0
    let glanceEnabled = isGlanceEnabled
    guard GlanceModel.mode(running: raw["running"] as? Bool == true, source: source, connected: connected,
                           hwRecording: hw["recording"] as? Bool, pausedUntil: pausedUntil, now: nowMs) != nil else {
      syncWatch.reset()
      return state(raw, talk: Recorder.talk, talkAt: Recorder.talkAt, glance: glanceEnabled,
                   markedAt: 0, todayS: 0, now: nowMs, syncStalled: false)
    }
    let sync = raw["sync"] as? [String: Any]
    let owed = (sync?["owed_s"] as? NSNumber)?.intValue ?? 0
    let stuck = (sync?["stuck_s"] as? NSNumber)?.intValue ?? 0
    let eta = (sync?["eta_s"] as? NSNumber)?.intValue ?? (hw["backlog_eta_s"] as? NSNumber)?.intValue ?? 0
    let total = (sync?["total_kb"] as? NSNumber)?.int64Value ?? 0
    let done = (sync?["done_kb"] as? NSNumber)?.int64Value ?? 0
    let leftKb = max(0, total - done)
    let behind = GlanceModel.behindSeconds(owedS: owed, stuckS: stuck, leftKb: leftKb, etaS: eta)
    let stalled = source == "ble" && syncWatch.observe(
      connected: connected, phase: sync?["phase"] as? String, held: sync?["held"] as? String,
      behindS: behind, stuckS: stuck, leftKb: leftKb, doneKb: done,
      now: Date(timeIntervalSince1970: Double(nowMs) / 1000))
    return state(raw, talk: Recorder.talk, talkAt: Recorder.talkAt, glance: glanceEnabled,
                 markedAt: Recorder.markedAt,
                 todayS: RecordingToday.seconds(now: nowMs, queue: Recorder.dir, archive: Recorder.archiveURL(), prefs: Recorder.defaults),
                 now: nowMs, syncStalled: stalled)
  }

  private static func cancelDelayedTick() {
    delayedTick?.cancel()
    delayedTick = nil
    delayedTickAt = nil
  }

  private static func scheduleDelayedTick(after delay: TimeInterval, urgent: Bool = false) {
    let clamped = max(0.1, delay)
    let target = Date().addingTimeInterval(clamped)
    if let existingAt = delayedTickAt, delayedTick != nil, existingAt <= target {
      return
    }
    delayedTick?.cancel()
    let item = DispatchWorkItem {
      delayedTick = nil
      delayedTickAt = nil
      tick(urgent: urgent)
    }
    delayedTick = item
    delayedTickAt = target
    DispatchQueue.main.asyncAfter(deadline: .now() + clamped, execute: item)
  }

  private static func scheduleExpiryCleanupIfNeeded(for st: RecordingAttributes.ContentState, nowSec: Int64) {
    guard let delay = GlanceModel.expiryCleanupDelay(state: st, nowSec: nowSec) else { return }
    // Fire just after staleAfter so `nowSec >= staleAfter` holds on the cleanup tick.
    scheduleDelayedTick(after: delay + 0.5, urgent: true)
  }

  @MainActor
  static func performTick(urgent: Bool = false) async {
    var urgentNow = urgent
    while true {
      if busy {
        pendingKick = true
        pendingUrgent = pendingUrgent || urgentNow
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in tickWaiters.append(c) }
        return
      }
      busy = true
      await tickBody(urgent: urgentNow)
      busy = false
      if pendingKick {
        urgentNow = pendingUrgent
        pendingKick = false; pendingUrgent = false
        continue
      }
      break
    }
    let ws = tickWaiters
    tickWaiters.removeAll()
    for c in ws { c.resume() }
  }

  @MainActor
  private static func tickBody(urgent: Bool) async {
    let nowMs = Recorder.now()
    let nowSec = nowMs / 1000
    let now = Date(timeIntervalSince1970: Double(nowMs) / 1000)
    let all = Activity<RecordingAttributes>.activities
    var entries: [(Activity<RecordingAttributes>, GlanceActivity.State)] = []
    for a in all {
      if let s = stateOf(a) {
        entries.append((a, s))
        observePushTokens(for: a)
      }
    }
    let activeSorted = entries.filter { $0.1 == .active || $0.1 == .stale }
      .sorted { ($0.0.attributes.startedAt ?? .distantPast) > ($1.0.attributes.startedAt ?? .distantPast) }
    let primaryEntry = activeSorted.first
    let existingRemoteState = primaryEntry?.0.content.state
    let existingRemoteStale = primaryEntry?.1 == .stale
    let glanceEnabled = isGlanceEnabled
    let session = currentSessionScope()
    let rawState = currentState(nowMs: nowMs)
    let st = GlanceModel.resolveLiveSummaryState(
      localState: rawState,
      existingRemoteState: existingRemoteState,
      existingRemoteStale: existingRemoteStale,
      glanceEnabled: glanceEnabled,
      nowSec: nowSec,
      session: session)
    let reset = pendingReset || entries.contains { $0.1 == .pending }
    pendingReset = false
    let appActive = UIApplication.shared.applicationState == .active
    // Neither live summaries (30 min TTL) nor short OTA transfers ever schedule 8-hour "Recording continues" renewals.
    let plan = GlanceModel.plan(recording: st != nil,
                                activities: entries.map { GlanceActivity(startedAt: $0.0.attributes.startedAt, state: $0.1) },
                                pendingTarget: nil,
                                appActive: appActive, supportsScheduled: false, now: now)
    if plan.endAll {
      cancelDelayedTick()
      for (a, _) in entries {
        await a.end(nil, dismissalPolicy: .immediate)
        revokeUpdateToken(activityId: a.id)
      }
      Recorder.defaults.removeObject(forKey: "glancePendingAt")
      shown = nil; shownId = nil; shownAt = .distantPast
      return
    }
    guard let st else { return }

    if plan.endExtraActive {
      for (a, _) in activeSorted.dropFirst() {
        await a.end(nil, dismissalPolicy: .immediate)
        revokeUpdateToken(activityId: a.id)
      }
    }

    let replaceForModeSwitch = GlanceModel.needsActivityReplacement(
      existingMode: primaryEntry?.0.content.state.mode,
      targetMode: st.mode)
    if plan.startNow || replaceForModeSwitch {
      // Never reuse a push-enabled summary activity in-place for OTA (or vice versa):
      // end all existing activities and revoke any apns_live_update tokens first, then start fresh.
      for (a, _) in entries {
        await a.end(nil, dismissalPolicy: .immediate)
        revokeUpdateToken(activityId: a.id)
      }
      Recorder.defaults.removeObject(forKey: "glancePendingAt")
      // Re-read after the awaits: settings or recording state may have changed meanwhile.
      let againMs = Recorder.now()
      let fresh = GlanceModel.resolveLiveSummaryState(
        localState: currentState(nowMs: againMs),
        existingRemoteState: nil,
        existingRemoteStale: false,
        glanceEnabled: isGlanceEnabled,
        nowSec: againMs / 1000,
        session: currentSessionScope())
      if let fresh, UIApplication.shared.applicationState == .active {
        let startedAt = Date()
        if startNow(fresh, now: startedAt) {
          scheduleExpiryCleanupIfNeeded(for: fresh, nowSec: Int64(startedAt.timeIntervalSince1970))
        }
      } else {
        cancelDelayedTick()
        shown = nil; shownId = nil; shownAt = .distantPast
      }
      return
    }

    let pendingActivities = entries.filter { $0.1 == .pending }
    if plan.endPending || !pendingActivities.isEmpty {
      for (a, _) in pendingActivities {
        await a.end(nil, dismissalPolicy: .immediate)
        revokeUpdateToken(activityId: a.id)
      }
      Recorder.defaults.removeObject(forKey: "glancePendingAt")
    } else if reset {
      Recorder.defaults.removeObject(forKey: "glancePendingAt")
    }

    if plan.update, let primary = primaryEntry {
      let newId = shownId != primary.0.id
      let contentChanged = shown != st
      var severityChanged = true
      if let prev = shown { severityChanged = severity(of: prev) != severity(of: st) }
      let nowDate = Date()
      if newId || primary.1 == .stale || GlanceModel.shouldPush(now: nowDate, last: shownAt, contentChanged: contentChanged,
                                          severityChanged: severityChanged, urgent: urgent) {
        shown = st; shownId = primary.0.id; shownAt = nowDate
        await primary.0.update(content(st, staleDate: staleDate(for: st, now: nowDate)))
      } else if contentChanged {
        scheduleDelayedTick(after: GlanceModel.minUpdateGapS - nowDate.timeIntervalSince(shownAt))
      }
      scheduleExpiryCleanupIfNeeded(for: st, nowSec: Int64(nowDate.timeIntervalSince1970))
    }
  }
}

/// A Live Activity tap arrives as a deep link (alldayrec://live|device|upload): deliver it to Flutter if it is
/// running, otherwise keep it until Flutter asks (`takeLink`).
enum DeepLink {
  static let key = "glanceLink"

  static func receive(_ url: URL) {
    guard GlanceLink.host(url) != nil else { return }
    deliver(url.absoluteString)
  }

  static func deliver(_ link: String) {
    Recorder.defaults.set(link, forKey: key)
    let deliver = {
      if let m = Recorder.messenger {
        FlutterMethodChannel(name: "live_record/recorder", binaryMessenger: m).invokeMethod("deepLink", arguments: link)
      }
    }
    if Thread.isMainThread { deliver() } else { DispatchQueue.main.async(execute: deliver) }
  }

  static func take() -> String? {
    guard let link = Recorder.defaults.string(forKey: key), !link.isEmpty else { return nil }
    Recorder.defaults.removeObject(forKey: key)
    return link
  }
}

private final class RecordingFolder: NSObject, UIDocumentPickerDelegate {
  static let shared = RecordingFolder()
  private var pending: (UploadQueue, FlutterResult)?

  func choose(_ owner: UploadQueue, result: @escaping FlutterResult) {
    guard pending == nil, var view = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
      .first(where: { $0.activationState == .foregroundActive })?.keyWindow?.rootViewController else {
      result(FlutterError(code: "folder", message: nil, details: nil)); return
    }
    while let next = view.presentedViewController { view = next }
    pending = (owner, result)
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
    picker.delegate = self
    picker.modalPresentationStyle = .fullScreen
    view.present(picker, animated: true)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pending?.1(false)
    pending = nil
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let (owner, result) = pending else { return }
    pending = nil
    guard owner === Recorder.queue, let folder = urls.first, folder.startAccessingSecurityScopedResource() else {
      result(FlutterError(code: "folder", message: nil, details: nil)); return
    }
    defer { folder.stopAccessingSecurityScopedResource() }
    do {
      let data = try folder.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
      owner.chooseCopies(-2, bookmark: data)
      result(true)
    } catch { result(FlutterError(code: "folder", message: nil, details: nil)) }
  }
}
