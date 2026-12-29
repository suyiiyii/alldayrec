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

enum Recorder {
  static var slicer: Slicer?
  static var link: BleLink?  // the BLE recorder, when it is the source instead of the microphone
  static var bean: BeanLink?  // or a Feishu recorder bean (Bean.swift)
  static var nearby: Nearby?  // the add-recorder page's scan, while it is open
  static var probe: CBCentralManager?  // whether Bluetooth is on, for that page
  static var uploader: Uploader?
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
  private static var hasCredentials: Bool {
    UploadTarget(defaults.string(forKey: "server"), defaults.string(forKey: "token")) != nil
  }
  /// The device's conversation from the latest upload's answer (`talk`, SU-776), and when it came (wall ms).
  @Shared static var talk: [String: Any]? = nil
  @Shared static var talkAt: Int64 = 0
  static var markedAt: Int64 = 0  // 标记这一刻, last pressed (wall ms)
  static let defaults = UserDefaults(suiteName: "recorder")!
  static let dir: URL = {
    let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("chunks")
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
  }()

  static func register(_ messenger: FlutterBinaryMessenger) {
    Recorder.messenger = messenger
    FlutterMethodChannel(name: "live_record/recorder", binaryMessenger: messenger).setMethodCallHandler { call, result in
      let a = call.arguments as? [String: Any] ?? [:]
      switch call.method {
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
      case "status": result(status())
      case "takeLink":
        result(DeepLink.take())  // a Live Activity tap before Flutter was ready
      case "progress":  // the device page's 0.05 s poll from the tap to the fast transfer's end: status() lists the upload queue
        let b = bean, step = b?.wifiStep
        result(["wifi": step != nil && step?["step"] as? String != "done", "wifiStep": step ?? NSNull(), "wifiNote": b?.wifiNote ?? NSNull(),
                "syncDone": b?.syncDoneKb ?? 0, "syncTotal": b?.syncTotalKb ?? 0, "sync": b?.ledger ?? NSNull()] as [String: Any])
      case "open":  // a link out of the server's pages, the privacy policy: Safari
        if let s = a["url"] as? String, let u = URL(string: s) { UIApplication.shared.open(u) }
        result(nil)
      case "version": result(DeviceLog.version)  // 我的 › 关于
      case "cacheDir": result(NSTemporaryDirectory())
      case "share":  // 导出音频: a file to the system share sheet, answered as it opens (as Android's): no way out of the sheet
        // can leave the page waiting; the file stays until the next export clears it (home.dart _shareAudio)
        let scene = UIApplication.shared.connectedScenes.first { $0.activationState == .foregroundActive } as? UIWindowScene
        guard let path = a["path"] as? String, var top = scene?.keyWindow?.rootViewController else { return result(nil) }
        while let p = top.presentedViewController { top = p }
        let sheet = UIActivityViewController(activityItems: [URL(fileURLWithPath: path)], applicationActivities: nil)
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
      case "upload": if Uploader.pending(dir) > 0 { upload() }; result(nil)
      case "account":  // settings saved (a new server or token, a scan to sign in again): the queue goes there now, a refused
        // one tries again (Uploader.haltedAt); with a recorder as the source no start would bring them
        for k in ["server", "token"] { defaults.set(a[k] as? String ?? "", forKey: k) }
        if !hasCredentials {
          cancelMicRecoveryRetry()
          micRecoveryPending = false
          micRecovery = nil
          defaults.set(false, forKey: "active")
          defaults.removeObject(forKey: "micActiveAt")
          if uploader?.note?["code"] as? String == "killed" { uploader?.note = nil }
          applyNotice(.clear)
        }
        if let u = uploader {
          u.target = UploadTarget(a["server"] as? String, a["token"] as? String)
          u.haltedAt = 0
          if let c = u.note?["code"] as? String, ["uploadUnauthorized", "uploadRefused"].contains(c) { u.note = nil }
        }
        if #available(iOS 17.0, *) { Glance.requestTick(urgent: true) }
        result(nil)
      case "recorder":  // the bound BLE recorder, what it last said, and how a firmware update goes
        result(["name": defaults.string(forKey: "bleName") ?? NSNull(), "model": defaults.string(forKey: "bleModel") ?? NSNull(),
                "fw": defaults.string(forKey: "bleFw") ?? NSNull(), "dfu": Dfu.state ?? NSNull(), "kicked": defaults.bool(forKey: "bleKicked")] as [String: Any])
      case "permissions":  // what adding a recorder asks for: on iOS only Bluetooth (no notification, no battery setting)
        let ok = CBManager.authorization == .allowedAlways
        if ok && probe == nil { probe = CBCentralManager(delegate: nil, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: false]) }
        result(["bluetooth": ok, "notifications": true, "battery": true, "bluetoothOn": probe.map { $0.state != .poweredOff } ?? true])
      case "askPermission":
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
        let boundName = defaults.string(forKey: "bleName")
        let boundId = defaults.string(forKey: "bleId")
        let isBound = (addr == nil && name == nil) || (addr != nil && addr == boundId) || (name != nil && name == boundName)
        let scan = nearby
        if isBound, let l = link {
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
      case "bind":  // the recorder the person chose (address: its identifier): the link pairs with it next
        if let old = defaults.string(forKey: "bleName"), old != a["name"] as? String {
          defaults.removeObject(forKey: "hold:\(Ble.tag(old))")  // its backlog no longer comes from here (Dart: releaseHold)
        }
        defaults.set(a["name"] as? String, forKey: "bleName")
        defaults.set(a["address"] as? String, forKey: "bleId")
        defaults.set(true, forKey: "bindPending")
        defaults.set(a["force"] as? Bool ?? false, forKey: "bindForce")  // the recorder then forgets its other phones
        for k in ["bleKicked", "bleModel", "bleFw"] { defaults.removeObject(forKey: k) }
        result(nil)
      case "formatCard":  // the connected board's card with no file system formatted: its answer (Ble.formatCard)
        guard let l = link else { return result(FlutterError(code: "notConnected", message: nil, details: nil)) }
        let code = (a["code"] as? NSNumber)?.int64Value ?? -1
        Thread.detachNewThread {
          let err = l.formatCard(code)
          DispatchQueue.main.async { result(err ?? FlutterError(code: "notConnected", message: nil, details: nil)) }
        }
      case "unbind":  // the recorder forgets every phone (when connected); this iPhone's keys stay (no API: Settings)
        Thread.detachNewThread {
          let name = defaults.string(forKey: "bleName")
          // first: the link must not reconnect when the recorder drops it
          for k in ["bleName", "bleId", "bleModel", "bleFw", "bindPending", "bindForce", "bleKicked"] { defaults.removeObject(forKey: k) }
          if let name {  // its backlog no longer comes from here, nor a fast transfer it was in
            for k in ["hold", "wifiAt"] { defaults.removeObject(forKey: "\(k):\(Ble.tag(name))") }
          }
          let forgot = link?.forgetAll() ?? false  // a bean is told nothing: only this phone forgets it
          if let name {
            DeviceLog.app(Ble.tag(name), "unbind", forgot ? "解除绑定：录音设备忘掉了所有手机"
              : Bean.isBean(name) ? "解除绑定：这台手机不再连这颗录音豆（豆子那边什么也不改）" : "解除绑定：录音设备没连上，只有这台手机忘掉了它")
          }
          DispatchQueue.main.async { result(forgot) }
        }
      case "listen":  // the recorder's sound played on this phone as it comes (Listen.swift), or not; off when the app leaves the front
        let on = a["on"] as? Bool ?? false
        guard let l = link else { return result(on ? FlutterError(code: "notStarted", message: nil, details: nil) : nil) }
        do { try l.listen(on); result(nil) } catch { result(FlutterError(code: "listen", message: error.localizedDescription, details: nil)) }
      case "beanWifi":  // the bean's Wi-Fi fast transfer, by hand (#431): its session takes it before the next transfer
        guard let b = bean else { return result(FlutterError(code: "notStarted", message: nil, details: nil)) }
        b.wifiWanted = true  // while the bean records BeanSync logs bean_wifi_skip and goes on over BLE
        b.wifiStep = ["step": "asked"]  // until BeanSync's loop takes it: a BLE transfer under way stops first
        let vpn = BeanWifi.vpn()  // Shadowrocket's tunnel can take the socket (11-08): say so at the tap
        let recording = b.hw["recording"] as? Bool == true
        DeviceLog.app(b.name, "bean_wifi_ask", "要 Wi-Fi 快传（手动）" + (vpn ? "；开着 VPN" : "") + (recording ? "；豆子在录音" : ""),
                      fields: ["vpn": vpn, "recording": recording])
        result(recording ? "recording" : vpn ? "vpn" : "ok")
      case "beanSlowReconnect":  // manual BLE 0.67x slow-mode teardown + 15–25 s delayed reconnect
        guard let b = bean else { return result(FlutterError(code: "notStarted", message: nil, details: nil)) }
        result(b.askSlowReconnect())
      case "pause":  // the connected recorder (an LR board or a bean) keeps nothing for s seconds (0: records again)
        let ok = pause(a["s"] as? Int ?? 0)
        if #available(iOS 17.0, *), ok { Glance.requestTick(urgent: true) }
        result(ok ? nil : FlutterError(code: "notConnected", message: nil, details: nil))
      case "glance":  // 设置 › 锁屏显示对话内容 (SU-776): the conversation on the lock screen too; uploads ask for its topic
        let on = a["on"] as? Bool == true
        defaults.set(on, forKey: "glance")
        if #available(iOS 17.0, *) { if on { Glance.tick(urgent: true) } else { Glance.privacyChanged() } }
        result(nil)
      case "dfu":  // a package from the server for `model`: only onto a recorder that said it is that model (DfuRun.swift)
        let zip = (a["zip"] as? FlutterStandardTypedData)?.data ?? Data(), id = defaults.string(forKey: "bleId")
        let allowLowBattery = a["allowLowBattery"] as? Bool == true
        if let no = Dfu.refusal(want: a["model"] as? String, model: defaults.string(forKey: "bleModel"), id: id,
                                linked: slicer != nil || link != nil || bean != nil, sha256: Dfu.sha256(zip), expected: a["sha256"] as? String,
                                version: a["version"] as? String, running: defaults.string(forKey: "bleFw"),
                                battery: a["battery"] as? Int, mv: a["mv"] as? Int, charge: a["charge"] as? String,
                                allowLowBattery: allowLowBattery) {
          return result(FlutterError(code: no["code"] as! String, message: nil, details: no))
        }
        Dfu.log = DfuLog(device: Ble.tag(defaults.string(forKey: "bleName") ?? id!), from: defaults.string(forKey: "bleFw"),
                         to: a["version"] as? String ?? "?", bytes: zip.count, sha256: a["sha256"] as? String ?? "",
                         battery: a["battery"] as? Int, allowLowBattery: allowLowBattery)
        do { try Dfu.start(UUID(uuidString: id!)!, zip); result(nil) }  // refusal() checked the identifier
        catch {
          Dfu.log?.fail(nil, "固件包打不开：\(error)")
          result(FlutterError(code: "zip", message: "\(error)", details: nil))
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
      guard bean != nil else { return ["error": "notStarted"] }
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
    let q = Uploader.files(dir)
    let bytes = q.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    let l = link, b = bean
    return ["micQuietMs": slicer?.micQuietMs ?? 0, "running": slicer != nil || l != nil || b != nil, "uploading": uploader != nil && !q.isEmpty, "files": slicer?.files ?? l?.files ?? b?.files ?? NSNull(),
            "slice": slicer?.sliceS() ?? (l != nil || b != nil ? sliceS() : nil) ?? NSNull(), "error": slicer?.error ?? NSNull(), "sent": uploader?.sent ?? NSNull(),
            "pending": q.count, "pendingBytes": bytes, "oldest": q.first.flatMap { Store.piece($0)?.start } ?? NSNull(),
            "note": uploader?.note ?? NSNull(), "interruptedAt": interruptedAt ?? NSNull(),
            "micRetrying": (slicer?.isRetrying ?? false) || micRecoveryRetry.active,
            "micRecovery": micRecovery ?? NSNull(),
            "uploadFails": uploader?.uploadFails ?? 0, "uploadHaltedAt": uploader?.haltedAt ?? 0,
            "source": (slicer != nil ? "mic" : l != nil || b != nil ? "ble" : nil) ?? NSNull(), "link": l?.state ?? b?.state ?? NSNull(),
            "connected": l?.state["code"] as? String == "connected" || b?.connected == true, "tag": l?.tag ?? b?.name ?? NSNull(),
            "hw": l?.hw ?? b?.hw ?? NSNull(), "bleSlow": b?.bleSlow ?? NSNull(), "wifiNote": b?.wifiNote ?? NSNull(), "wifiStep": b?.wifiStep ?? NSNull(), "lastSync": l?.syncNote ?? NSNull(),
            "syncDone": l?.syncDoneKb ?? b?.syncDoneKb ?? NSNull(), "syncTotal": l?.syncTotalKb ?? b?.syncTotalKb ?? NSNull(), "syncLive": l?.syncLiveKb ?? NSNull(), "sync": l?.ledger ?? b?.ledger ?? NSNull(), "pausedUntil": l?.pausedUntil ?? b?.pausedUntil ?? NSNull(),
            "dfu": Dfu.state ?? NSNull(), "dfuBusy": Dfu.busy, "listen": l?.listening?.lines ?? NSNull()]
  }

  /// 暂停 the connected recorder for `s` seconds (0: go on now): an LR board, or a bean (BeanLink.pause); false: none
  /// to pause (the microphone, nothing connected).
  @discardableResult static func pause(_ s: Int) -> Bool {
    let ok: Bool
    if let l = link { ok = (try? l.pause(s)) != nil }
    else if let b = bean, b.connected { b.pause(s); ok = true }  // not connected: the ask would wait for its next session
    else { ok = false }
    return ok
  }

  /// 标记这一刻 (the lock screen's button): a mark in the device log at this moment, as a bean's double tap is.
  static func mark() {
    markedAt = now()
    DeviceLog.app(DeviceLog.mine(), "mark", "手机上标记", fields: ["from": "live_activity"], at: markedAt)
  }

  /// A firmware update ended (DfuRun.swift): the BLE link back at once, set up as the last start left it. The home
  /// page's ticker would start it, but iOS does not run it in the background, and nothing else wakes the app with the
  /// link down: after an update in the background, 18 min without LIVE until iOS relaunched the app. Started
  /// here, the link's connect request waits for the recorder's reboot and wakes the app for it.
  static func relink() {
    guard slicer == nil, link == nil, bean == nil, defaults.string(forKey: "source") == "ble" else { return }
    _ = start(Dictionary(uniqueKeysWithValues: ["server", "token", "device", "source", "archive", "foreground", "background"]
      .compactMap { k in defaults.object(forKey: k).map { (k, $0) } }))
  }

  /// New lengths from the server (the "slices" call, or Uploader from an upload's answer): the running slicer cuts its
  /// next piece with them, the link reads them. On the main thread.
  static func slices(_ a: [String: Any]) {
    slicer?.setSlices(fg: a["foreground"] as? Int ?? 1, bg: a["background"] as? Int ?? 20)
    for k in ["foreground", "background"] { defaults.set(a[k] as? Int ?? 20, forKey: k) }
  }

  /// The piece length the BLE link cuts the live file into (the microphone's Slicer has its own).
  static func sliceS() -> Int { max(1, defaults.integer(forKey: foregroundApp ? "foreground" : "background")) }

  private static func start(_ a: [String: Any]) -> String? {
    guard UploadTarget(a["server"] as? String, a["token"] as? String) != nil else { return "connectionRequired" }
    if slicer != nil || link != nil || bean != nil { return nil }
    for k in ["server", "token", "device", "source"] { defaults.set(a[k] as? String ?? "", forKey: k) }
    defaults.set(a["archive"] as? Bool ?? true, forKey: "archive")
    defaults.set(a["foreground"] as? Int ?? 1, forKey: "foreground")
    defaults.set(a["background"] as? Int ?? 20, forKey: "background")
    if defaults.string(forKey: "source") == "ble" {
      cancelMicRecoveryRetry()
      micRecoveryPending = false
      micRecovery = nil
      applyNotice(.clear)
      if uploader?.note?["code"] as? String == "killed" { uploader?.note = nil }
      defaults.removeObject(forKey: "micActiveAt")
      startLink()
    } else {
      let s = Slicer(dir: dir, fgS: a["foreground"] as? Int ?? 1, bgS: a["background"] as? Int ?? 20)
      s.setForeground(foregroundApp)
      do { try s.start() } catch { return "\(error)" }
      cancelMicRecoveryRetry()
      micRecoveryPending = false
      micRecovery = nil
      applyNotice(.clear)
      if uploader?.note?["code"] as? String == "killed" { uploader?.note = nil }
      slicer = s
      defaults.set(now(), forKey: "micActiveAt")
      Awake.hold("mic", true)  // the page is meant to be watched
      if foregroundApp { requestMicNotificationPermissionIfNeeded() }
    }
    interruptedAt = nil
    defaults.set(true, forKey: "active")
    defaults.removeObject(forKey: "endAt")  // a new recording carries on: no end for the last stop
    defaults.removeObject(forKey: "endDevice")
    upload()
    return nil
  }

  private static func startLink() {
    let fm = FileManager.default
    let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    if Bean.isBean(defaults.string(forKey: "bleName")) {  // one recorder at a time: a bean has its own link
      bean = BeanLink(chunks: dir, state: support.appendingPathComponent("bean"), sliceS: sliceS, report: { name, hw in
        uploader?.report(name, hw)
        if #available(iOS 17.0, *) { Glance.requestTick() }  // battery, link and sync change the card as they happen
      })
      bean!.start()
      return
    }
    let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]  // undated audio: in the Files app, as on Android
    link = BleLink(chunks: dir, undated: docs.appendingPathComponent("undated"), mirrors: support.appendingPathComponent("recorder"),
                   sliceS: sliceS, report: { name, hw in
      uploader?.report(name, hw)
      if #available(iOS 17.0, *) { Glance.requestTick() }
    })
    link!.start()
  }

  private static func stop() {
    defaults.set(false, forKey: "active")
    defaults.removeObject(forKey: "micActiveAt")
    cancelMicRecoveryRetry()
    micRecoveryPending = false
    micRecovery = nil
    if uploader?.note?["code"] as? String == "killed" { uploader?.note = nil }
    applyNotice(.clear)
    if defaults.object(forKey: "endAt") == nil {  // set already: the recording stopped earlier, at a gap (gap(from:))
      defaults.set(now(), forKey: "endAt")  // sent after the last piece, also by a later launch if this one is killed first
    }
    Awake.hold("mic", false)
    Awake.hold("bean", false)  // a fast transfer stopped with it never reaches done
    slicer?.stop(); slicer = nil
    if let l = link { defaults.set(l.tag, forKey: "endDevice"); l.stop(); link = nil }  // the end goes under the recorder's name
    if let b = bean { defaults.set(b.name, forKey: "endDevice"); b.stop(); bean = nil }
    // iOS gives about 30 s after the app leaves the screen; what is not sent by then goes on the next launch
    var task = UIBackgroundTaskIdentifier.invalid
    let release = {
      DispatchQueue.main.async {
        if task != .invalid { UIApplication.shared.endBackgroundTask(task); task = .invalid }
      }
    }
    task = UIApplication.shared.beginBackgroundTask(withName: "stop", expirationHandler: release)  // not ended on expiry = killed
    endAfterQueue(release)
  }

  /// Once every piece is up (however long that takes, across suspensions), the saved end, unless recording started
  /// or resumed meanwhile (which removes it).
  private static func endAfterQueue(_ done: @escaping () -> Void = {}) {
    Thread.detachNewThread {
      while autoreleasepool(invoking: { Uploader.pending(dir) > 0 && defaults.object(forKey: "endAt") != nil }) {  // see Uploader.main
        Thread.sleep(forTimeInterval: 0.5)
      }
      if let at = defaults.object(forKey: "endAt") as? Int64 {  // the server may close the conversation now
        uploader?.end(at, device: defaults.string(forKey: "endDevice"))
        defaults.removeObject(forKey: "endAt")
        defaults.removeObject(forKey: "endDevice")
      }
      done()
    }
  }

  /// The system stopped the recording at `at` and it could not resume: the server gets `at` as the recording's end
  /// once the pieces before it are up, so its conversation closes instead of waiting for audio that is not coming.
  static func gap(from at: Int64) {
    guard defaults.object(forKey: "endAt") == nil else { return }
    defaults.set(at, forKey: "endAt")
    endAfterQueue()
  }

  static func resumed(after at: Int64) {
    interruptedAt = at
    defaults.removeObject(forKey: "endAt")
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
    if foregroundApp {
      onForeground(force: forceRecover)
    } else {
      cancelMicRecoveryRetry()
    }
    if #available(iOS 17.0, *), on, urgentGlance { Glance.tick(urgent: true) }
  }

  /// Triggered from UIApplication.didBecomeActive, Flutter foreground(true), or a notification tap: reliably resumes
  /// an interrupted live mic slicer or recovers an active mic session after an iOS background kill.
  private static func onForeground(force: Bool) {
    if let s = slicer, s.isInterrupted {
      s.resume(retryInForeground: true, force: force)
    } else if slicer == nil && link == nil && bean == nil && micRecoveryPending {
      recoverMicAfterKill(force: force)
    }
  }

  /// Explicit user tap on the in-app "Resume recording" CTA (live interrupted slicer or post-kill recovery).
  private static func resumeMicFromUser() -> Bool {
    if let s = slicer, s.isInterrupted {
      s.resume(retryInForeground: true, force: true)
      return !s.isInterrupted
    }
    if slicer == nil && link == nil && bean == nil && micRecoveryPending {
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
  /// was active. Uses the same bounded short-interval foreground backoff as Slicer.resume() for transient AVAudioSession
  /// errors, and leaves `micRecovery` set (with `active` still true) if blocked so the UI shows a one-tap resume banner.
  private static func recoverMicAfterKill(force: Bool) {
    guard micRecoveryPending, slicer == nil, link == nil, bean == nil, hasCredentials,
          defaults.bool(forKey: "active"), defaults.string(forKey: "source") != "ble", foregroundApp else { return }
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
    guard micRecoveryPending, slicer == nil, link == nil, bean == nil, hasCredentials,
          defaults.bool(forKey: "active"), defaults.string(forKey: "source") != "ble" else {
      cancelMicRecoveryRetry()
      return
    }
    let fgRaw = defaults.integer(forKey: "foreground"), bgRaw = defaults.integer(forKey: "background")
    let s = Slicer(dir: dir, fgS: fgRaw > 0 ? fgRaw : 1, bgS: bgRaw > 0 ? bgRaw : 20)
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
      defaults.removeObject(forKey: "endAt")
      defaults.removeObject(forKey: "endDevice")
      if uploader?.note?["code"] as? String == "killed" { uploader?.note = nil }
      applyNotice(.clear)
      DeviceLog.app(DeviceLog.mine(), "mic_recovered", "上次手机麦克风录音被系统终止，重新打开 App 后已自动恢复")
      upload()
      if #available(iOS 17.0, *) { Glance.tick(urgent: true) }
    } catch {
      micRecovery = MicKillRecovery.recoveryNote(code: "killed", at: micRecoveryAt, detail: error.localizedDescription)
      let canRetry = micRecoveryPending && slicer == nil && hasCredentials && defaults.bool(forKey: "active")
      if let next = micRecoveryRetry.nextDelay(foreground: foregroundApp, canRetry: canRetry, now: ProcessInfo.processInfo.systemUptime) {
        let work = DispatchWorkItem {
          micRecoveryWork = nil
          guard micRecoveryRetry.isValid(next.generation, foreground: foregroundApp,
                                         canRetry: micRecoveryPending && slicer == nil && hasCredentials && defaults.bool(forKey: "active")) else { return }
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
      for (k, v) in d {
        let u = k.hasPrefix("flutter.") ? UserDefaults.standard : defaults  // flutter.*: the Dart side's shared_preferences
        if v is NSNull { u.removeObject(forKey: k) } else { u.set(v, forKey: k) }
      }
    }
    // app/ios/e2e/uitest.sh kill: the process ends itself after LR_E2E_KILL seconds, as when iOS ends it (not the person
    // swiping it away), to see iOS relaunch it in the background for the recorder (state restoration)
    if let s = ProcessInfo.processInfo.environment["LR_E2E_KILL"].flatMap(Double.init) {
      DispatchQueue.main.asyncAfter(deadline: .now() + s) { kill(getpid(), SIGKILL) }
    }
    DeviceLog.start(dir: dir.deletingLastPathComponent(), prefs: defaults)
    foregroundApp = UIApplication.shared.applicationState != .background
    installLifecycleObservers()
    // what the app says of itself: this launch (in the background: iOS brought it back for the
    // recorder, state restoration: BleLink's restore event says what it kept), how its processes ended and crashed
    // (MetricKit, a day later), what it may do
    DeviceLog.app(DeviceLog.mine(), "launch", foregroundApp ? "App 启动" : "App 启动（在后台被系统拉起）")
    MXMetricManager.shared.add(Metrics.shared)
    permissions(UIApplication.shared.backgroundRefreshStatus)
    let fm = FileManager.default
    var last: Int64 = 0
    for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
      let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
      last = max(last, m)
      if f.lastPathComponent.contains(".part.") {  // no sample count: <start>_g<dB>.ogg (or <start>.aac from the app before)
        try? fm.moveItem(at: f, to: dir.appendingPathComponent(f.lastPathComponent.replacingOccurrences(of: ".part.", with: ".")))
      }
    }
    if #available(iOS 17.0, *) { Glance.run() }
    let wasActive = defaults.bool(forKey: "active")
    let source = defaults.string(forKey: "source")
    switch MicKillRecovery.launchAction(wasActive: wasActive, source: source, hasCredentials: hasCredentials, foreground: foregroundApp) {
    case .restoreBLE:
      startLink()
      upload()
    case .none:
      guard Uploader.pending(dir) > 0 || defaults.object(forKey: "endAt") != nil else { return }
      upload()
      endAfterQueue()
    case .clearStale:
      defaults.set(false, forKey: "active")
      defaults.removeObject(forKey: "micActiveAt")
    case .deferUntilForeground:
      // Keep `active == true` so returning to the foreground auto-recovers without losing the user's recording intent.
      let savedAt = (defaults.object(forKey: "micActiveAt") as? NSNumber)?.int64Value ?? 0
      micRecoveryPending = true
      micRecoveryAt = last > 0 ? last : (savedAt > 0 ? savedAt : now())
      micRecovery = MicKillRecovery.recoveryNote(code: "killed", at: micRecoveryAt)
      upload()
      if last > 0 { defaults.set(last, forKey: "endAt") }
      endAfterQueue()
    case .autoRecoverNow:
      let savedAt = (defaults.object(forKey: "micActiveAt") as? NSNumber)?.int64Value ?? 0
      micRecoveryPending = true
      micRecoveryAt = last > 0 ? last : (savedAt > 0 ? savedAt : now())
      upload()
      if last > 0 { defaults.set(last, forKey: "endAt") }
      recoverMicAfterKill(force: true)
    }
  }

  /// One uploader for the queue directory; a new start only refreshes its settings, so no piece goes twice.
  private static func upload() {
    guard hasCredentials else { return }
    let archive = defaults.bool(forKey: "archive")
      ? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("recordings") : nil
    let u = uploader ?? Uploader(dir: dir)
    u.target = UploadTarget(defaults.string(forKey: "server"), defaults.string(forKey: "token"))
    u.device = defaults.string(forKey: "device") ?? "phone"
    u.archive = archive
    u.haltedAt = 0  // a start tries a refused queue again, with the server and token it brings
    if let c = u.note?["code"] as? String, ["uploadUnauthorized", "uploadRefused"].contains(c) { u.note = nil }
    if uploader == nil { uploader = u; u.start() }
  }

  static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

  /// Where finished pieces are archived while the 设置 › 保存录音 switch is on (nil: they are dropped after upload).
  static func archiveURL() -> URL? {
    guard defaults.bool(forKey: "archive") else { return nil }
    return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("recordings")
  }

  /// Where the server's finalization waits for a recorder's backlog (BleLink.holdAhead), nil: it does not.
  static func hold(_ tag: String) -> Int64? { (defaults.object(forKey: "hold:\(tag)") as? NSNumber)?.int64Value }
  /// Where a bean's latest live transfer began (BeanIo.liveFrom), nil: none yet.
  static func liveFrom(_ tag: String) -> Int64? { (defaults.object(forKey: "live:\(tag)") as? NSNumber)?.int64Value }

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

/// The input node's stream, resampled to 16 kHz mono and encoded as Ogg Opus pieces (OggOpus.swift) whose length
/// follows the app state, each named by the wall time of its first sample and its sample count. A run is one
/// encoder over continuous audio; an interruption (a call), a route change (AirPods) or a media services reset ends
/// it, and the next run re-anchors the wall time. Everything that starts or stops the engine runs on the main
/// thread; the run and the files belong to `q`.
final class Slicer {
  /// PlayAndRecord options for phone-microphone capture (#547): mixable with other apps, Bluetooth A2DP output kept
  /// available without pulling AirPods into HFP call mic, and defaultToSpeaker routes to bottom speaker when no wired
  /// or Bluetooth headphones are connected (connected headphones still take precedence).
  static let audioCategoryOptions: AVAudioSession.CategoryOptions = [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker]

  var foreground = true
  private(set) var files = 0
  private(set) var error: Any?  // a code the app words (recorder_status.dart), or the system's own message
  var isInterrupted: Bool { gapFrom != nil }
  var isRetrying: Bool { resumeRetry.active }
  private let dir: URL
  private var fgS: Int, bgS: Int  // set on q
  private var engine = AVAudioEngine()  // new after a media services reset
  private let out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: OpusPieces.rate, channels: 1, interleaved: false)!
  private let q = DispatchQueue(label: "slicer")  // owns run, anchorMs, fileSlice
  private var run: OpusPieces?
  private var inputLevel = MicInput() // owned by q
  @Shared private(set) var micQuietMs = 0
  private var anchorMs: Int64 = 0, fileSlice = 0
  private var gapFrom: Int64?  // main: the system stopped the recording at this time and it has not resumed yet
  private var observers: [NSObjectProtocol] = []
  private var resumeRetry = MicResumeRetry()  // main: bounded foreground backoff retries after transient route errors
  private var retryWork: DispatchWorkItem?  // main
  private var stopped = false  // main: set on manual stop so no delayed retry can restart recording
  private var interruptNotice = MicInterruptNotice()  // main
  // What the server's timeline says of this recording, as device-log events of the phone's audio name:
  // why it heard nothing (mic_lost, its reason, then mic_back), and when the phone played media aloud (media_on/off)
  private let device = Recorder.defaults.string(forKey: "device") ?? "phone"  // the pieces' device (Recorder.upload)
  private var lost: String?  // main: the reason of the mic_lost sent, until its mic_back
  private var aloud = false  // q: media_on sent, until its media_off
  private var mediaTimer: DispatchSourceTimer?  // q

  init(dir: URL, fgS: Int, bgS: Int) { self.dir = dir; self.fgS = fgS; self.bgS = bgS }

  func sliceS() -> Int { foreground ? fgS : bgS }

  func setSlices(fg: Int, bg: Int) { q.async { self.fgS = fg; self.bgS = bg } }

  func setForeground(_ on: Bool) {
    foreground = on
    if !on { cancelRetry() }
  }

  private func cancelRetry() {
    retryWork?.cancel()
    retryWork = nil
    resumeRetry.cancel()
  }

  func start() throws {
    try activate()
    try restart()
    watchMedia()
    let nc = NotificationCenter.default, session = AVAudioSession.sharedInstance()
    observers = [
      nc.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] n in
        guard let self, !self.stopped, let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
        // ended: resume whether or not it says shouldResume. It may never come; then the app coming to the front resumes
        if AVAudioSession.InterruptionType(rawValue: raw) == .began {
          self.cancelRetry()
          self.pause()
          // a call, or another app (or Siri) took the microphone: iOS says neither which nor whose. CallKit's
          // CXCallObserver would tell a call, but the App Store in China refuses apps that link CallKit
          self.lose("interrupted")
          if let from = self.gapFrom { Recorder.applyNotice(self.interruptNotice.onInterruptionBegan(at: from)) }
        } else {
          self.resume(retryInForeground: self.foreground)
        }
      },
      // the output moved (headphones in or out): whether media is aloud may have changed with it
      nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: nil) { [weak self] _ in
        self?.q.async { self?.checkMedia() }
      },
      nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
        guard let self, !self.stopped else { return }
        self.cancelRetry()
        self.pause()
        self.engine = AVAudioEngine()  // every audio object of before is dead; the session is set up again in resume
        self.resume(retryInForeground: self.foreground)
      },
      nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] n in
        guard let self, !self.stopped, n.object as AnyObject === self.engine, self.gapFrom == nil else { return }
        do { try self.restart() } catch {
          self.pause()
          self.failed("routeFailed", error)
          if self.foreground, let gen = self.resumeRetry.beginCycle(now: ProcessInfo.processInfo.systemUptime, force: true) {
            self.scheduleNextRetry(gen: gen)
          }
        }
      },
    ]
  }

  func stop() {
    stopped = true
    cancelRetry()
    Recorder.applyNotice(interruptNotice.onRecoveredOrStopped())
    observers.forEach(NotificationCenter.default.removeObserver)
    q.sync {
      mediaTimer?.cancel()
      mediaTimer = nil
      if aloud { aloud = false; DeviceLog.app(device, "media_off", "停止录音，不再看手机外放") }
    }
    if lost != nil { lost = nil; DeviceLog.app(device, "mic_back", "停止录音") }
    engine.inputNode.removeTap(onBus: 0)
    engine.stop()
    q.sync { finishRun() }
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  /// Mixable, so playing a video or a podcast neither silences it nor interrupts the recording (.record did both);
  /// recording is passive and keeps playback on the user's output: .allowBluetoothA2DP keeps AirPods/Bluetooth
  /// headphones available as an output (playAndRecord hides them otherwise; A2DP is output only), and
  /// .defaultToSpeaker routes playback to the bottom speaker instead of the top earpiece when no wired or Bluetooth
  /// headphones are connected (connected headphones still take precedence). No .allowBluetooth: the input would move
  /// to the AirPods' call microphone. .measurement: no voice processing.
  private func activate() throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playAndRecord, mode: .measurement, options: Self.audioCategoryOptions)
    if #available(iOS 14.5, *) { try session.setPrefersNoInterruptionsFromSystemAlerts(true) }  // a call as a banner: only answering it interrupts
    try session.setActive(true)
  }

  /// The system took the microphone: the piece being written ends here and the gap starts.
  private func pause() {
    if gapFrom == nil { gapFrom = Recorder.now() }
    error = ["code": "interrupted", "at": gapFrom!]
    q.sync { finishRun() }
  }

  /// Records again after a pause (interruption over, media services back, the app back in front). iOS may refuse
  /// to start recording from the background: then the gap stays open, a local reminder notification alerts the user,
  /// the server gets its start as the end of the recording, and returning to the foreground runs bounded retries
  /// (0.5 s / 1.5 s / 3.0 s) so transient post-call audio-route teardown errors self-heal reliably.
  func resume(retryInForeground: Bool = false, force: Bool = false) {
    guard !stopped, gapFrom != nil else { return }
    if retryInForeground && foreground {
      guard let gen = resumeRetry.beginCycle(now: ProcessInfo.processInfo.systemUptime, force: force) else { return }
      retryWork?.cancel()
      retryWork = nil
      attemptResume(gen: gen, allowRetry: true)
    } else {
      cancelRetry()
      attemptResume(gen: nil, allowRetry: false)
    }
  }

  private func attemptResume(gen: UInt64?, allowRetry: Bool) {
    guard !stopped, let from = gapFrom else {
      cancelRetry()
      return
    }
    do {
      try activate()
      try restart()
      cancelRetry()
      gapFrom = nil
      error = nil
      Recorder.applyNotice(interruptNotice.onRecoveredOrStopped())
      Recorder.resumed(after: from)
      if lost != nil { lost = nil; DeviceLog.app(device, "mic_back", "手机麦克风接着录了") }
      if #available(iOS 17.0, *) { Glance.tick(urgent: true) }
    } catch {
      failed("resumeFailed", error)
      if allowRetry, let gen { scheduleNextRetry(gen: gen) }
    }
  }

  private func scheduleNextRetry(gen: UInt64) {
    guard let next = resumeRetry.nextDelay(foreground: foreground, canRetry: !stopped && gapFrom != nil,
                                           now: ProcessInfo.processInfo.systemUptime),
          next.generation == gen else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.retryWork = nil
      guard self.resumeRetry.isValid(next.generation, foreground: self.foreground,
                                     canRetry: !self.stopped && self.gapFrom != nil) else { return }
      self.attemptResume(gen: next.generation, allowRetry: true)
    }
    retryWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + next.delay, execute: work)
  }

  private func failed(_ code: String, _ e: Error) {
    let from = gapFrom ?? Recorder.now()
    error = ["code": code, "at": from, "detail": e.localizedDescription]
    lose(code == "routeFailed" ? "route" : "system")  // resumeFailed after an interruption: its reason stays
    Recorder.gap(from: from)
    Recorder.applyNotice(interruptNotice.onResumeFailed(at: from, foreground: foreground))
  }

  /// The microphone heard nothing from now: why (interrupted, route, system), once until it records again.
  private func lose(_ reason: String) {
    if lost != nil { return }
    lost = reason
    let why = ["interrupted": "通话中，或麦克风被其他 App 或 Siri 占用", "route": "麦克风切换后没能接着录"][reason] ?? "系统暂停了录音"
    DeviceLog.app(device, "mic_lost", "手机麦克风没在录：\(why)", level: "warn", fields: ["reason": reason])
  }

  /// Every 2 s while recording: another app plays music or video (not mixable: secondaryAudioShouldBeSilencedHint, so
  /// not navigation prompts or a silent keep-alive) and not into headphones or another room's speaker (the microphone
  /// hears it). A Bluetooth speaker, CarPlay, AirPlay and HDMI count as headphones: no telling where they play, and
  /// leaving media unmarked costs less than marking people as media. Not while interrupted (a call is on the receiver).
  private func watchMedia() {
    let t = DispatchSource.makeTimerSource(queue: q)
    t.schedule(deadline: .now() + 2, repeating: 2, leeway: .seconds(1))
    t.setEventHandler { [weak self] in self?.checkMedia() }
    t.resume()
    q.sync { mediaTimer = t }
  }

  private static let quiet: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio, .carAudio, .airPlay, .HDMI]

  private func checkMedia() {  // on q
    let s = AVAudioSession.sharedInstance()
    if run == nil { return }  // interrupted, or between runs: keep what was said
    let now = s.secondaryAudioShouldBeSilencedHint && !s.currentRoute.outputs.contains { Slicer.quiet.contains($0.portType) }
    if now == aloud || mediaTimer == nil { return }
    aloud = now
    DeviceLog.app(device, now ? "media_on" : "media_off", now ? "手机在外放音乐或视频" : "手机停止外放")
  }

  /// (Re)attach the tap with the input's current format and start a new run at the current wall time. Each tap
  /// has its own resampler and run, so a buffer of the old tap still on its way cannot reach the new ones.
  private func restart() throws {
    let input = engine.inputNode
    input.removeTap(onBus: 0)
    engine.stop()
    let format = input.outputFormat(forBus: 0)
    guard let resampler = AVAudioConverter(from: format, to: out) else { throw NSError(domain: "Slicer", code: 1, userInfo: [NSLocalizedDescriptionKey: "no input (\(format))"]) }
    let run = try q.sync { () throws -> OpusPieces in
      finishRun()
      anchorMs = Recorder.now()
      let r = try OpusPieces(open: { [unowned self] first in
        fileSlice = sliceS()
        return dir.appendingPathComponent(String(format: "%lld_g%g.part.ogg", anchorMs + first * 1000 / Int64(OpusPieces.rate), Capture.gainDb))
      }, full: { [unowned self] n in  // the slice length is up, or the state changed to a shorter slice that is already over
        let sr = Int64(OpusPieces.rate), state = sliceS()
        return n >= Int64(fileSlice) * sr || (state < fileSlice && n >= Int64(state) * sr)
      }, closed: { [unowned self] url, _, n in  // <start>_g<dB>.part.ogg becomes <start>_g<dB>_<n>.ogg (Store.piece)
        let dest = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent.replacingOccurrences(of: ".part.ogg", with: "_\(n).ogg"))
        do {
          try FileManager.default.moveItem(at: url, to: dest)
          Store.pieceCreated?(dest)
        } catch {}
        files += 1
      })
      self.run = r
      return r
    }
    input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buf, _ in self?.convert(buf, resampler, run) }
    logCapture()
    engine.prepare()
    try engine.start()
  }

  /// How this run captures, in the device log when a value changed (also across runs and launches: DeviceLog.appChanged):
  /// the app's gain, the session mode and the system's own input gain (whether iOS lets it be set: level calibration,
  /// 11-19 E5). Records only.
  private func logCapture() {
    let s = AVAudioSession.sharedInstance()
    let f: [String: Any] = ["capture_gain_db": Capture.gainDb, "session_mode": s.mode.rawValue, "input_gain": s.inputGain,
                            "input_gain_settable": s.isInputGainSettable]
    DeviceLog.appChanged(device, "capture", String(format: "采集：App 增益 %+g dB · %@ · 系统输入增益 %.2f（%@）", Capture.gainDb,
                                                   s.mode.rawValue, s.inputGain, s.isInputGainSettable ? "可调" : "不可调"), fields: f)
  }

  private func convert(_ buf: AVAudioPCMBuffer, _ resampler: AVAudioConverter, _ run: OpusPieces) {
    guard let o = AVAudioPCMBuffer(pcmFormat: out, frameCapacity: AVAudioFrameCount(Double(buf.frameLength) * out.sampleRate / buf.format.sampleRate) + 16)
    else { return }
    var fed = false, err: NSError?
    resampler.convert(to: o, error: &err) { _, status in
      if fed { status.pointee = .noDataNow; return nil }
      fed = true; status.pointee = .haveData; return buf
    }
    if let err { error = "\(err)"; return }
    guard o.frameLength > 0 else { return }
    q.async {
      let samples = UnsafeMutableBufferPointer(start: o.floatChannelData![0], count: Int(o.frameLength))
      self.inputLevel.observe(UnsafeBufferPointer(samples))
      self.micQuietMs = self.inputLevel.quietMs
      Capture.louder(samples)
      do { try run.write(o) } catch { self.error = "\(error)" }
    }
  }

  private func finishRun() {  // on q
    inputLevel = MicInput()
    micQuietMs = 0
    do { try run?.finish() } catch { self.error = "\(error)" }
    run = nil
  }
}

/// Uploads the .ogg files (.aac from the app before) in start order; a file is archived or deleted once the server has it,
/// so the directory is the offline queue. What an answer means is UploadAnswer (Store.swift): a 5xx or no answer is tried
/// again, forever; a piece the server says it cannot decode leaves the queue; any other 4xx stops the uploads with the
/// queue kept (haltedAt). The BLE recorder's back-to-back pieces waiting together go
/// as one request, as on Android (each is a whole Ogg stream, so their bytes in a row decode as one): with 1 s pieces
/// one request per piece cannot keep up when a request takes over a second.
final class Uploader: Thread {
  @Shared var target: UploadTarget? = nil
  var device = "phone", archive: URL?
  private(set) var sent = 0
  var note: [String: Any]?  // a code the app words (recorder_status.dart)
  private let dir: URL
  @Shared private var fails = 0      // in a row, and since when (unix ms)
  var uploadFails: Int { fails }     // the status' uploadFails: for the lock screen's upload warning
  private var failedAt: Int64 = 0
  @Shared private var okAt: Int64 = 0  // the last upload the server took (unix ms; 0: none since the launch)
  /// When an answer no retry fixes came (UploadAnswer .auth, .refused; unix ms, 0: none): nothing goes up, the queue
  /// stays, until settings saved in the app or a start clear it (Recorder "account", Recorder.upload, with the server and
  /// token they bring), or UploadAnswer.haltMs on, when it tries once more.
  @Shared var haltedAt: Int64 = 0

  init(dir: URL) { self.dir = dir }

  /// The latest upload's answer said the live page is open (slice.watched): until a minute after it, for BeanSync
  /// (BeanLink.watched()); monotonic ms that go on while the phone sleeps (systemUptime does not).
  @Shared static var watchedUntil: Int64 = 0
  static func monoMs() -> Int64 { Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000) }

  /// The first pieces of the queue of one BLE recorder that follow each other (a stop or a kill leaves a gap), at most
  /// 30: one request, one stretch from its first piece's start. Following means later: with what is said now first,
  /// the backlog after it is older and goes on its own. The microphone's go one at a time, each with its n.
  private func batch(_ q: [URL]) -> [URL] {
    guard let d = Store.piece(q[0])?.device else { return [q[0]] }
    var out = [q[0]]
    for f in q.dropFirst() {
      guard out.count < 30, let p = Store.piece(f), p.device == d, (1...1500).contains(p.start - Store.piece(out.last!)!.start) else { break }
      out.append(f)
    }
    return out
  }

  static func files(_ dir: URL) -> [URL] {
    ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
      .compactMap { f in Store.piece(f).map { (f, $0.start) } }
      .sorted { $0.1 < $1.1 }.map { $0.0 }
  }

  static func pending(_ dir: URL) -> Int { files(dir).count }

  /// A pool per pass: this thread never ends, and what Foundation autoreleases on it (the directory listed every second,
  /// each batch read) would otherwise stay for good.
  override func main() { while true { autoreleasepool(invoking: pass) } }

  private func pass() {
    guard let account = target else {
      if note?["code"] as? String != "connectionRequired" { note = ["code": "connectionRequired"] }
      Thread.sleep(forTimeInterval: 1)
      return
    }
    if note?["code"] as? String == "connectionRequired" { note = nil }
    if UploadAnswer.waits(haltedAt: haltedAt, now: Recorder.now(), beanWifi: UploadPath.device != nil) { Thread.sleep(forTimeInterval: 2); return }
    // a recorder's pieces from its hold (a bean's: its live transfer) on go first: what is said now, ahead of a
    // backlog read off its card or left by an outage (11-20: after a Wi-Fi fast transfer the live page waited 4 min)
    let all = Uploader.files(dir), ahead = { (f: URL) in
      Store.piece(f).map { p in p.device.flatMap { Recorder.hold($0) ?? Recorder.liveFrom($0) }.map { p.start >= $0 } ?? false } ?? false
    }
    let q = all.filter(ahead) + all.filter { !ahead($0) }
    ends(q)
    guard let f = q.first, let p = Store.piece(f) else { Thread.sleep(forTimeInterval: 1); return }
    let b = batch(q)
    // the hold with every upload while there is one: the server lets go when an upload comes without it
    let hold = p.device.flatMap(Recorder.hold).map { "&hold=\($0)" } ?? ""
    do {
      var got: Data?
      let body = try b.reduce(Data()) { $0 + (try Data(contentsOf: $1)) }
      guard target == account else { return }  // signed out or switched during queue or file I/O
      let code = try post(account, "/api/chunks?device=\(enc(p.device ?? device))&start=\(p.start)" + (p.n.map { "&n=\($0)" } ?? "") + hold
                          + (p.gainDb.map { String(format: "&capture_gain_db=%g", $0) } ?? "")
                          + (Recorder.defaults.bool(forKey: "glance") ? "&glance=1" : ""),
                          body, f.pathExtension == "ogg" ? "audio/ogg" : "audio/aac",
                          reply: { got = $0 })
      let answer = UploadAnswer.of(code, got)
      if answer == .ok, let got {
        Uploader.slices(got)
        Recorder.talk = (try? JSONSerialization.jsonObject(with: got) as? [String: Any])?["talk"] as? [String: Any]
        Recorder.talkAt = Recorder.now()
      }
      switch answer {
      case .ok:
        note = nil  // first: an archive failure in keep() below must stay visible
        haltedAt = 0
        okAt = Recorder.now()
        if fails > 0 {
          let s = (okAt - failedAt) / 1000
          DeviceLog.app(p.device ?? device, "upload_ok", "上传恢复（之前连续失败 \(fails) 次，\(s < 120 ? "\(s) 秒" : "\(s / 60) 分钟")）",
                        fields: ["fails": fails, "ms": okAt - failedAt])
        }
        fails = 0
        b.forEach(keep); sent += b.count
        if #available(iOS 17.0, *) { Glance.requestTick() }
      case .badAudio:  // the server keeps the bytes (recordings/rejected/); this phone says it lost them
        let bytes = b.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        DeviceLog.app(p.device ?? device, "upload_rejected", "服务端无法解码 \(b.count) 块（起于 \(Recorder.clock(p.start))，\(bytes / 1024) KB），已丢弃",
                      level: "error", fields: ["start": p.start, "pieces": b.count, "bytes": bytes])
        // a bean's file with these in it stays on the bean (BeanSync.confirmed): said before they leave the queue
        if let d = p.device {
          let k = "refused:\(d)", u = Recorder.defaults
          u.set(Array(Set((u.stringArray(forKey: k) ?? []) + b.compactMap { Store.piece($0).map { "\($0.start)" } })), forKey: k)
        }
        b.forEach { try? FileManager.default.removeItem(at: $0) }; note = ["code": "rejected"]
        if #available(iOS 17.0, *) { Glance.requestTick() }
      case .auth, .refused:  // not the server's "not audio": a proxy's, a token's; the pieces stay
        haltedAt = Recorder.now()
        let n = Uploader.pending(dir)
        DeviceLog.app(p.device ?? device, "upload_refused", "上传被拒绝（HTTP \(code)），暂停上传，\(n) 块留在手机上；保存设置后马上再试，否则 30 分钟后再试",
                      level: "error", fields: ["code": code, "pieces": n])
        note = ["code": answer == .auth ? "uploadUnauthorized" : "uploadRefused", "detail": "HTTP \(code)"]
        if #available(iOS 17.0, *) { Glance.requestTick() }
      case .retry: throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"])
      }
    } catch {
      fails += 1
      if fails == 1 {
        failedAt = Recorder.now()
        DeviceLog.app(p.device ?? device, "upload_fail", "上传失败：\(DeviceLog.why(error, server: account.server))", level: "error")
      }
      note = ["code": "uploadFailed", "detail": error.localizedDescription]
      if #available(iOS 17.0, *) { Glance.requestTick() }
      Thread.sleep(forTimeInterval: 5 * Double(min(fails, 6)))
    }
  }

  /// The piece lengths in the server's answer to an upload (`slice`, shorter while the live page is open; iOS cuts only
  /// by foreground and background): from here because Dart, which asks /api/client-config, does not run in the
  /// background.
  private static func slices(_ reply: Data) {
    let d = Recorder.defaults
    guard let s = (try? JSONSerialization.jsonObject(with: reply) as? [String: Any])?["slice"] as? [String: Any] else { return }
    watchedUntil = Store.watchedUntil(s, now: monoMs())
    guard let fg = s["foreground"] as? Int, let bg = s["background"] as? Int, min(fg, bg) >= 1,
          fg != d.integer(forKey: "foreground") || bg != d.integer(forKey: "background") else { return }  // on a change only: an answer a second
    NSLog("live-record slices from the server: fg=%d bg=%d", fg, bg)
    DispatchQueue.main.async { Recorder.slices(s) }
  }

  /// True: the server took it.
  @discardableResult func end(_ atMs: Int64, device ble: String? = nil) -> Bool {
    do {
      guard let account = target else { return false }
      let code = try post(account, "/api/chunks/end?device=\(enc(ble ?? device))&t=\(atMs)", Data(), nil)
      if code == 200 {
        if note?["code"] as? String == "endFailed" { note = nil }
      } else {
        note = ["code": "endFailed", "detail": "HTTP \(code)"]
      }
      if #available(iOS 17.0, *) { Glance.requestTick() }
      return code == 200
    } catch { note = ["code": "endFailed", "detail": error.localizedDescription]; if #available(iOS 17.0, *) { Glance.requestTick() }; return false }
  }

  /// GET /api/coverage (BeanSync.cover()): the device's first bind and the spans [from, to) of it the server has; nil
  /// unless the server answered it (offline, an older server's 404).
  func coverage(_ device: String, _ since: Int64, _ until: Int64) -> (bind: Int64, spans: [(Int64, Int64)])? {
    guard let target, let u = URL(string: "\(target.server)/api/coverage?device=\(enc(device))&since=\(since)&until=\(until)") else { return nil }
    var r = URLRequest(url: u, timeoutInterval: 10)
    r.setValue("Bearer \(target.token)", forHTTPHeaderField: "Authorization")
    var code = 0, got: Data?
    let done = DispatchSemaphore(value: 0)
    Uploader.session.dataTask(with: r) { data, resp, _ in code = (resp as? HTTPURLResponse)?.statusCode ?? 0; got = data; done.signal() }.resume()
    done.wait()
    guard code == 200, let o = got.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
          let bind = (o["first_bind"] as? NSNumber)?.int64Value, let spans = o["spans"] as? [[NSNumber]] else { return nil }
    return (bind, spans.compactMap { $0.count == 2 ? ($0[0].int64Value, $0[1].int64Value) : nil })
  }

  /// A bean's recording end (`end:<device>`, BeanLink: the bean stopped and all of it is up): told once none of its
  /// pieces is left, again until the server takes it, as on Android (10-25: a bean's end never reached the server).
  private func ends(_ q: [URL]) {
    let d = Recorder.defaults
    for k in d.dictionaryRepresentation().keys where k.hasPrefix("end:") {
      let device = String(k.dropFirst(4)), at = (d.object(forKey: k) as? NSNumber)?.int64Value ?? 0
      let left = q.compactMap { Store.piece($0) }.filter { $0.device == device }.map(\.start)
      if left.contains(where: { $0 >= at }) { d.removeObject(forKey: k); continue }  // recording again: no end
      if !left.isEmpty || Recorder.now() < endDue[k] ?? 0 { continue }
      if end(at, device: device) { endDue[k] = nil; if (d.object(forKey: k) as? NSNumber)?.int64Value == at { d.removeObject(forKey: k) } }
      else { endDue[k] = Recorder.now() + 5000 }  // the pieces meanwhile go on
    }
  }
  private var endDue: [String: Int64] = [:]  // an end that failed: not tried again before (this thread only)

  /// What the phone last read from its BLE recorder, for the server's progress page, with the phone's own state and this
  /// recorder's upload queue; best effort, off this thread.
  func report(_ device: String, _ hw: [String: Any]) {
    Thread.detachNewThread { [self] in
      let body = hw.merging(Recorder.phone()) { a, _ in a }.merging(queued(device)) { a, _ in a }
      guard let account = target else { return }
      _ = try? post(account, "/api/device-status?device=\(enc(device))", (try? JSONSerialization.data(withJSONObject: body)) ?? Data(), "application/json")
    }
  }

  /// `device`'s pieces waiting (how many, KB, the oldest's age in s) and how uploads go: failures in a row, s since the
  /// last one the server took (nil: none since the launch).
  func queued(_ device: String) -> [String: Any] {
    let q = Uploader.files(dir).filter { Store.piece($0)?.device == device }, now = Recorder.now()
    let bytes = q.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    return ["queue_n": q.count, "queue_kb": bytes / 1024, "queue_age_s": q.first.flatMap { Store.piece($0).map { (now - $0.start) / 1000 } } ?? NSNull(),
            "upload_fails": fails, "upload_ok_s": okAt > 0 ? (now - okAt) / 1000 : NSNull()]
  }

  private func keep(_ f: URL) {
    let fm = FileManager.default
    guard let archive else {
      // Not saved on disk: count the piece in today's total before it leaves the queue.
      RecordingToday.addDeleted(f)
      try? fm.removeItem(at: f)
      return
    }
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX"); fmt.dateFormat = "yyyy-MM-dd"
    let day = archive.appendingPathComponent(fmt.string(from: Date(timeIntervalSince1970: Double(Store.piece(f)!.start) / 1000)))
    do {
      try fm.createDirectory(at: day, withIntermediateDirectories: true)
      let dest = day.appendingPathComponent(f.lastPathComponent)
      try? fm.removeItem(at: dest)
      try fm.moveItem(at: f, to: dest)
      RecordingToday.pieceFinished(dest)  // idempotent: usually already counted when the piece finished
    } catch {
      note = ["code": "archiveFailed", "detail": error.localizedDescription]
      RecordingToday.addDeleted(f)
      try? fm.removeItem(at: f)
    }
  }

  /// No URL cache: the shared session's kept ~25 KB for every new URL, and each upload's has its piece's start in it
  /// (memory grew with the audio sent, 10-28).
  private static let session: URLSession = {
    let c = URLSessionConfiguration.default
    c.urlCache = nil
    return URLSession(configuration: c)
  }()

  /// `reply` gets the body of a 2xx answer.
  private func post(_ account: UploadTarget, _ url: String, _ body: Data, _ type: String?, reply: (Data) -> Void = { _ in }) throws -> Int {
    guard let u = URL(string: account.server + url) else { throw URLError(.badURL) }
    var r = URLRequest(url: u, timeoutInterval: 60)
    r.httpMethod = "POST"
    r.setValue("Bearer \(account.token)", forHTTPHeaderField: "Authorization")
    if let type { r.setValue(type, forHTTPHeaderField: "Content-Type") }
    // the request finishes even if iOS would suspend the app meanwhile (the BLE link keeps it awake only while the
    // recorder sends): up to the ~30 s iOS gives
    var task = UIBackgroundTaskIdentifier.invalid
    let release = { DispatchQueue.main.async { if task != .invalid { UIApplication.shared.endBackgroundTask(task); task = .invalid } } }
    task = UIApplication.shared.beginBackgroundTask(withName: "upload", expirationHandler: release)  // not ended on expiry = killed
    defer { release() }
    var code = 0, err: Error?, got: Data?
    let done = DispatchSemaphore(value: 0)
    Uploader.session.uploadTask(with: r, from: body) { data, resp, e in
      code = (resp as? HTTPURLResponse)?.statusCode ?? 0; got = data; err = e; done.signal()
    }.resume()
    done.wait()
    if let err { throw err }
    if let got { reply(got) }  // whatever the code: the upload reads a 400's detail (UploadAnswer)
    return code
  }

  private func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s }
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
  private static var scheduleRefusedSaid = false
  private static var busy = false
  private static var pendingKick = false
  private static var pendingUrgent = false
  private static var pendingReset = false
  private static var tickWaiters: [CheckedContinuation<Void, Never>] = []
  private static var delayedTick: DispatchWorkItem?
  private static var scheduleBackoffUntil = Date.distantPast
  private static var syncWatch = GlanceSyncWatch()
  private static var idleWatch = GlanceIdleWatch()

  static func run() {  // at launch, on main
    guard timer == nil else { return }
    Store.pieceCreated = { RecordingToday.pieceFinished($0) }
    RecordingToday.bootstrap(queue: Recorder.dir, archive: Recorder.archiveURL(), prefs: Recorder.defaults, now: Recorder.now())
    RecordingActions.pause = { s in
      _ = await MainActor.run { Recorder.pause(s) }
      await performTick(urgent: true)
    }
    RecordingActions.mark = {
      await MainActor.run { Recorder.mark() }
      await performTick(urgent: true)
    }
    let t = DispatchSource.makeTimerSource(queue: .main)
    t.schedule(deadline: .now() + 1, repeating: 2)
    t.setEventHandler { tick() }
    t.resume()
    timer = t
  }

  /// Called from uploader/link threads: coalesce to the next main turn. The tick itself throttles updates.
  static func requestTick(urgent: Bool = false) {
    DispatchQueue.main.async { tick(urgent: urgent) }
  }

  /// 设置 › 锁屏显示对话内容 turned off: cancel a pending card snapshot made with the old privacy choice and
  /// reschedule it with the neutral one.
  static func privacyChanged() {
    pendingReset = true
    requestTick(urgent: true)
  }

  /// Schedule a main-actor tick without blocking the caller.
  static func tick(urgent: Bool = false) {
    Task { @MainActor in await performTick(urgent: urgent) }
  }

  static var supportsScheduled: Bool {
    if #available(iOS 26.0, *) { return true }
    return false
  }

  private static func severity(of s: RecordingAttributes.ContentState) -> GlanceSeverity {
    GlanceModel.severity(mode: s.mode, battery: s.battery, uploadIssue: s.uploadIssue, behindS: s.behindS,
                         behindDeferred: s.behindDeferred, dfuStage: s.dfuStage)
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
    guard let mode = GlanceModel.mode(running: s["running"] as? Bool == true, source: source, connected: connected,
                                      hwRecording: hw["recording"] as? Bool, pausedUntil: pausedUntil, now: now) else { return nil }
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
    let issue = GlanceModel.uploadIssue(noteCode: note?["code"] as? String,
                                        fails: (s["uploadFails"] as? NSNumber)?.intValue ?? 0,
                                        haltedAt: (s["uploadHaltedAt"] as? NSNumber)?.int64Value ?? 0,
                                        pending: pending, pendingAgeS: pendingAge, behindS: behind,
                                        syncStalled: syncStalled, behindDeferred: deferred)
    func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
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
      behindDeferred: deferred && behindMin > 0)
    if glance, let t = talk, now - talkAt <= talkMs, let state = t["state"] as? String, state == "going" || state == "done" {
      st.talk = RecordingAttributes.Talk(going: state == "going", people: (t["people"] as? NSNumber)?.intValue ?? 0,
                                         minutes: ((t["speech_s"] as? NSNumber)?.intValue ?? 0) / 60,
                                         topic: (t["topic"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                         summarized: t["summarized"] as? Bool == true, todos: (t["todos"] as? NSNumber)?.intValue ?? 0)
    }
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

  private static func startNow(_ st: RecordingAttributes.ContentState, now: Date) -> Bool {
    guard ActivityAuthorizationInfo().areActivitiesEnabled else { return false }
    do {
      let a = try Activity.request(attributes: RecordingAttributes(startedAt: now),
                                   content: content(st, staleDate: now.addingTimeInterval(GlanceModel.staleAfterS)), pushType: nil)
      shown = st; shownId = a.id; shownAt = now; startRefusedSaid = false
      return true
    } catch {
      if !startRefusedSaid {
        startRefusedSaid = true  // once a launch: iOS refuses while it is off for the app, or too many are on
        DeviceLog.app(DeviceLog.mine(), "live_activity", "锁屏实时活动没开起来：\(error)", level: "warn")
      }
      return false
    }
  }

  /// iOS 26+ foreground only: schedule the next activity to start as the current one reaches the 8-hour limit. The
  /// pending card gets a neutral snapshot (no conversation, mark, battery or queue state) and the first tick after it
  /// activates refreshes the real state. One foreground visit schedules one replacement (16 hours total in background).
  private static func schedule(at: Date, state st: RecordingAttributes.ContentState) {
    guard UIApplication.shared.applicationState == .active else { return }  // request(start:) is foreground-only
    if #available(iOS 26.0, *) {
      guard ActivityAuthorizationInfo().areActivitiesEnabled, Date() >= scheduleBackoffUntil else { return }
      let body: LocalizedStringResource = Words.zh ? "录音仍在进行" : "Recording continues"
      let alert = AlertConfiguration(title: "AllDayRec", body: body, sound: .named("live-activity-silent.aiff"))
      let neutral = st.neutralForPending
      do {
        _ = try Activity.request(attributes: RecordingAttributes(startedAt: at),
                                 content: content(neutral, staleDate: at.addingTimeInterval(GlanceModel.staleAfterS)),
                                 pushType: nil, style: .standard, alertConfiguration: alert, start: at)
        Recorder.defaults.set(at.timeIntervalSince1970, forKey: "glancePendingAt")
        scheduleBackoffUntil = .distantPast
        scheduleRefusedSaid = false
      } catch {
        scheduleBackoffUntil = Date().addingTimeInterval(60)  // retry after a minute, not every 2 s tick
        if !scheduleRefusedSaid {
          scheduleRefusedSaid = true
          DeviceLog.app(DeviceLog.mine(), "live_activity", "锁屏实时活动续期没排上：\(error)", level: "warn")
        }
      }
    }
  }

  /// Called when the app is terminated normally: no Live Activity may outlive the recording. Wait briefly for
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
      return state(raw, talk: nil, talkAt: 0, glance: Recorder.defaults.bool(forKey: "glance"),
                   markedAt: 0, todayS: 0, now: nowMs, syncStalled: false, dfuStage: dfuStage)
    }
    let source = raw["source"] as? String ?? "mic"
    let hw = raw["hw"] as? [String: Any] ?? [:]
    let pausedUntil = raw["pausedUntil"] as? Int64 ?? 0
    guard GlanceModel.mode(running: raw["running"] as? Bool == true, source: source, connected: connected,
                           hwRecording: hw["recording"] as? Bool, pausedUntil: pausedUntil, now: nowMs) != nil else {
      syncWatch.reset()
      return nil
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
    return state(raw, talk: Recorder.talk, talkAt: Recorder.talkAt, glance: Recorder.defaults.bool(forKey: "glance"),
                 markedAt: Recorder.markedAt,
                 todayS: RecordingToday.seconds(now: nowMs, queue: Recorder.dir, archive: Recorder.archiveURL(), prefs: Recorder.defaults),
                 now: nowMs, syncStalled: stalled)
  }

  private static func scheduleDelayedTick(after delay: TimeInterval) {
    guard delayedTick == nil else { return }
    let item = DispatchWorkItem {
      delayedTick = nil
      tick()
    }
    delayedTick = item
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0.1, delay), execute: item)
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
    let now = Date(timeIntervalSince1970: Double(nowMs) / 1000)
    let all = Activity<RecordingAttributes>.activities
    var entries: [(Activity<RecordingAttributes>, GlanceActivity.State)] = []
    for a in all { if let s = stateOf(a) { entries.append((a, s)) } }
    let hasActive = entries.contains { $0.1 == .active || $0.1 == .stale }
    let rawState = currentState(nowMs: nowMs)
    let st = idleWatch.shouldShow(mode: rawState?.mode, uploadIssue: rawState?.uploadIssue,
                                  hasActivity: hasActive, now: now) ? rawState : nil
    let storedPending = Recorder.defaults.double(forKey: "glancePendingAt")
    let storedTarget = storedPending > 0 ? Date(timeIntervalSince1970: storedPending) : nil
    let dirtyPending = entries.contains { item in
      guard item.1 == .pending else { return false }
      let c = item.0.content.state
      return c.talk != nil || c.markedAt != nil || c.battery != nil || c.deviceName != nil || c.uploadIssue != nil ||
        c.behindS > 0 || c.pendingPieces > 0 || c.todayS > 0 || c.mode != .recording || c.pausedUntil != nil ||
        c.dfuStage != nil || c.dfuPct != nil || c.dfuKbps != nil
    }
    let reset = pendingReset || dirtyPending
    pendingReset = false
    let appActive = UIApplication.shared.applicationState == .active
    let plan = GlanceModel.plan(recording: st != nil,
                                activities: entries.map { GlanceActivity(startedAt: $0.0.attributes.startedAt, state: $0.1) },
                                pendingTarget: reset ? nil : storedTarget,
                                appActive: appActive, supportsScheduled: supportsScheduled, now: now)
    if plan.endAll {
      for (a, _) in entries { await a.end(nil, dismissalPolicy: .immediate) }
      Recorder.defaults.removeObject(forKey: "glancePendingAt")
      shown = nil; shownId = nil; shownAt = .distantPast
      return
    }
    guard let st else { return }
    let active = entries.filter { $0.1 == .active || $0.1 == .stale }
      .sorted { ($0.0.attributes.startedAt ?? .distantPast) > ($1.0.attributes.startedAt ?? .distantPast) }

    if plan.endExtraActive {
      for (a, _) in active.dropFirst() { await a.end(nil, dismissalPolicy: .immediate) }
    }

    if plan.startNow {
      for (a, _) in entries { await a.end(nil, dismissalPolicy: .immediate) }
      Recorder.defaults.removeObject(forKey: "glancePendingAt")
      // Re-read after the awaits: the recording may have stopped meanwhile, and a background app must not start one.
      let againMs = Recorder.now()
      let againNow = Date(timeIntervalSince1970: Double(againMs) / 1000)
      let freshRaw = currentState(nowMs: againMs)
      let fresh = idleWatch.shouldShow(mode: freshRaw?.mode, uploadIssue: freshRaw?.uploadIssue,
                                       hasActivity: false, now: againNow) ? freshRaw : nil
      if let fresh, UIApplication.shared.applicationState == .active {
        let startedAt = Date()
        if startNow(fresh, now: startedAt), supportsScheduled {
          schedule(at: startedAt.addingTimeInterval(GlanceModel.maxActivityS + GlanceModel.scheduleGapS), state: fresh)
        }
      } else {
        shown = nil; shownId = nil; shownAt = .distantPast
      }
      return
    }

    let pendingActivities = entries.filter { $0.1 == .pending }
    if plan.endPending {
      for (a, _) in pendingActivities { await a.end(nil, dismissalPolicy: .immediate) }
      Recorder.defaults.removeObject(forKey: "glancePendingAt")
    } else if reset && pendingActivities.isEmpty {
      Recorder.defaults.removeObject(forKey: "glancePendingAt")
    }

    if plan.update, let primary = active.first {
      let newId = shownId != primary.0.id
      let contentChanged = shown != st
      var severityChanged = true
      if let prev = shown { severityChanged = severity(of: prev) != severity(of: st) }
      let nowDate = Date()
      if newId || GlanceModel.shouldPush(now: nowDate, last: shownAt, contentChanged: contentChanged,
                                          severityChanged: severityChanged, urgent: urgent) {
        shown = st; shownId = primary.0.id; shownAt = nowDate
        await primary.0.update(content(st, staleDate: nowDate.addingTimeInterval(GlanceModel.staleAfterS)))
      } else if contentChanged {
        scheduleDelayedTick(after: GlanceModel.minUpdateGapS - nowDate.timeIntervalSince(shownAt))
      }
    }
    if let at = plan.scheduleAt { schedule(at: at, state: st) }
  }
}

/// A Live Activity tap arrives as a deep link (alldayrec://live|device|upload): deliver it to Flutter if it is
/// running, otherwise keep it until Flutter asks (`takeLink`).
enum DeepLink {
  static let key = "glanceLink"

  static func receive(_ url: URL) {
    guard GlanceLink.host(url) != nil else { return }
    let link = url.absoluteString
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
