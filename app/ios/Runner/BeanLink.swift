// The D3200 recorder bean the person added (prefs bleName, D3200-XXXX) over CoreBluetooth: port of the Android app's
// BeanLink.kt. Found by scanning for its service and its name from the MAC in its manufacturer data (its address
// changes; when iOS gives no manufacturer data, by the peripheral identifier it last had), connected without pairing
// (the bean asks for none), its notifications into BeanSync (Bean.swift), which does the rest. One thread: find,
// connect, session, then find again as soon as the link goes. Where iOS differs from Android:
//  - no scan modes (Android's fast discovery after a rollover, #185): a connect request for the identifier the bean last
//    had and a scan for its service, both of which iOS keeps while the app is suspended or ended and relaunches it for
//    (state restoration, its own identifier); the same timing logs (bean_scan)
//  - no MTU request: iOS negotiates it; the connect line says what it got
//  - no debug capture of sessions (Android's bean-capture over adb)
import AVFoundation
import CoreBluetooth
import Foundation
import Network
import UIKit

final class BeanLink: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, BeanIo {
  static let restoreId = "live-record.bean"
  /// The phone's network, for phoneState(): Wi-Fi on 2.4 GHz shares the radio with BLE
  private static let path: NWPathMonitor = { let m = NWPathMonitor(); m.start(queue: DispatchQueue(label: "bean-path")); return m }()
  static let service = CBUUID(string: Bean.service), write = CBUUID(string: Bean.write), notify = CBUUID(string: Bean.notify)

  let name: String
  @Shared var files = 0  // pieces made
  @Shared private var linkState: [String: Any]
  @Shared private var inSession = false
  private let prefs = Recorder.defaults
  private let owner = Recorder.queue
  private let sender = Recorder.uploader
  private let sliceS: () -> Int
  private let onReport: (String, [String: Any]) -> Void
  private let q = DispatchQueue(label: "bean", autoreleaseFrequency: .workItem)  // CoreBluetooth's: its callbacks, and every call into it
  private var central: CBCentralManager?
  private var restored: [CBPeripheral] = []  // on q: what iOS kept for the app when it relaunched it
  private var waitFor: CBPeripheral?  // on q: find()'s connect request
  private var advFlags = -2, advConnectable: Bool?  // on q: what the bean advertised last, logged when it changes
  private var round: String?, bareSaid = false  // on q: this scan, and whether it said it saw the service without a name
  @Shared private var on = true
  @Shared private var radio: CBManagerState = .unknown  // as the central last said
  private var poweredOn: Bool { radio == .poweredOn }
  @Shared private var peripheral: CBPeripheral?
  @Shared private var cmd: CBCharacteristic?
  @Shared private var mtu = 23
  @Shared private var rssi: Int?
  private var noted = (n: 0, bytes: 0, gap: 0.0, last: 0.0, since: 0.0)  // on q: notifications since notifications()
  @Shared private var lastSeen: Int64?
  @Shared private var downWhy: String?
  @Shared private var established = false  // the link came up this round: a drop is not a failure to back off from
  @Shared private var natural = false  // the last session ended at the bean's natural file rollover (the scan log's reason)
  @Shared private var phase: String?   // the scan that found the bean, for the connect steps' log
  private let notes = Inbox<[UInt8]?>()  // nil: the link is gone
  private let found = Inbox<(CBPeripheral, String)>()  // and how: scan, request
  private var generation = ""
  @Shared private var sync: BeanSync! = nil
  @Shared private var access: Ownership? = nil
  private var trialAccess: Ownership?
  private let ready = DispatchSemaphore(value: 0)
  func trial(_ a: Ownership) throws {
    trialAccess = a
    defer { stop() }
    q.sync { central = CBCentralManager(delegate: self, queue: q) }
    guard ready.wait(timeout: .now() + 5) == .success, let uuid = UUID(uuidString: a.address),
          let p = q.sync(execute: { central?.retrievePeripherals(withIdentifiers: [uuid]).first })
    else { throw OwnershipError.denied }
    try connect(p, "scan")
  }
  private func checkAccess() throws {
    guard on, let a = access, a.valid, !a.committed || a.active else { throw BeanSync.Gone() }
  }
  /// Wi-Fi fast transfer asked for (Recorder's beanWifi, the device page): BeanSync's next pass takes it
  @Shared var wifiWanted = false { didSet { if wifiWanted { slowWake.signal() } } }
  @Shared var wifiLease: String? = nil
  /// Manual slow-BLE teardown reconnect asked for (Recorder's beanSlowReconnect): BeanSync's next pass takes it
  @Shared private var slowReconnectWanted = false
  @Shared private var wifi: BeanWifi?  // while there is one, BeanSync's bytes go over it

  private func releaseWifiLock() {
    let lease = wifiLease
    wifiLease = nil
    if let lease { BeanWifiMutex.release(name, lease: lease) }
    if BeanWifiMutex.holder() == nil { Awake.hold("bean", false) }
  }
  private var wifiHeard = false  // on q: an advertisement of the bean logged in this fast transfer (bean_wifi_ble)
  @Shared private var back = false  // the app in the background (away())
  private var wifiTask = UIBackgroundTaskIdentifier.invalid  // on main: wentBack()'s, until find() asks for the bean again
  private var slowWaitTask = UIBackgroundTaskIdentifier.invalid  // on main: protects 15–25 s slow reconnect wait in background
  private let slowWake = DispatchSemaphore(value: 0)  // wakes waitForSlowReconnect() early on stop/wifi/DFU/bg-expire
  @Shared private var slowWaitAbort: String? = nil
  private var observers: [NSObjectProtocol] = []  // on main

  /// What the link does, as a code the app words (recorder_status.dart): the session's while one runs.
  var state: [String: Any] { inSession ? sync.state : linkState }
  /// The session is up (its key exchange and first reads done): recording or not.
  var connected: Bool { access?.active == true && inSession && ["beanIdle", "joining", "connected"].contains(sync.state["code"] as? String ?? "") }  // beanWifi: BLE is down
  var hw: [String: Any] { sync.hw.merging(sync.owed) { $1 }.merging(["name": name]) { $1 } }
  var bleSlow: [String: Any]? { sync.bleSlow }
  var wifiNote: [String: Any]? { sync.wifiNote }
  var wifiStep: [String: Any]? {
    get { sync.wifiStep }
    set { sync.wifiStep = newValue }
  }
  var syncDoneKb: Int64 { sync.syncDoneKb }
  var syncTotalKb: Int64 { sync.syncTotalKb }
  /// The sync summary (BeanSync.ledger()): the status's `sync`
  var ledger: [String: Any] { sync.sync }
  /// When the person's pause ends (wall ms), as the status's pausedUntil; 0: none
  var pausedUntil: Int64 { sync.pausedUntil }

  func control(_ action: BeanSync.Action, done: @escaping (Bool) -> Void = { _ in }) -> Bool {
    connected && sync.request(action, done: done)
  }

  /// Manual slow-BLE teardown reconnect requested from the UI (Recorder's beanSlowReconnect).
  func askSlowReconnect() -> String {
    if Dfu.busy { return "dfu" }
    if wifi != nil || wifiWanted || (sync.wifiStep != nil && sync.wifiStep?["step"] as? String != "done") { return "wifi" }
    if !connected { return "notConnected" }
    if sync.slowReconnectInFlight { return "inFlight" }
    if sync.slowReconnectCooldownLeftS() > 0 { return "cooldown" }
    slowReconnectWanted = true
    return "ok"
  }

  init(chunks: URL, state: URL, sliceS: @escaping () -> Int, report: @escaping (String, [String: Any]) -> Void, candidate: String? = nil) {
    name = candidate ?? Recorder.defaults.string(forKey: "bleName") ?? ""
    linkState = ["code": "scanning", "name": name]
    self.sliceS = sliceS; onReport = report
    super.init()
    sync = BeanSync(tag: name, stateFile: state.appendingPathComponent("\(name).json"), chunks: chunks, io: self)
  }

  func start() {
    Ownership.migrate(prefs)
    _ = BeanLink.path  // start the monitor now: one started on the first read still reports [] unsatisfied
    let rid = "\(BeanLink.restoreId).\(Ble.tag(name))"
    q.sync { central = CBCentralManager(delegate: self, queue: q, options: [CBCentralManagerOptionRestoreIdentifierKey: rid]) }
    Thread.detachNewThread { self.loop() }
    DispatchQueue.main.async { [self] in
      back = UIApplication.shared.applicationState == .background
      let c = NotificationCenter.default
      observers = [c.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in self?.wentBack(true) },
                   c.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in self?.wentBack(false) }]
    }
  }

  /// The app to the background or back. Mid fast transfer iOS suspends it within seconds and the transfer with it (12-09:
  /// 6 h, the bean's hotspot on, BLE not asked for): BeanSync ends it (away(); iOS 26's FastTask keeps it running), the
  /// time to leave the hotspot and ask for the bean again (find()) a background task's.
  private func wentBack(_ on: Bool) {
    back = on
    guard on, wifiTask == .invalid, ["hotspot", "join", "socket", "transfer"].contains(sync.wifiStep?["step"] as? String ?? "") else { return }
    wifiTask = UIApplication.shared.beginBackgroundTask(withName: "wifi") { [weak self] in self?.wifiDone() }  // not ended on expiry = killed
  }

  private func wifiDone() {
    let end = { [self] in if wifiTask != .invalid { UIApplication.shared.endBackgroundTask(wifiTask); wifiTask = .invalid } }
    if Thread.isMainThread { end() } else { DispatchQueue.main.async(execute: end) }  // on expiry: ended before the handler returns
  }

  private func beginSlowWaitTask() -> Bool {
    let start = { [self] () -> Bool in
      if slowWaitTask != .invalid { return true }
      var id = UIBackgroundTaskIdentifier.invalid
      id = UIApplication.shared.beginBackgroundTask(withName: "bleSlowReconnect") { [weak self] in
        self?.slowWaitAbort = "bg_expire"
        self?.slowWake.signal()
        if let self, self.slowWaitTask == id { self.slowWaitTask = .invalid }
        if id != .invalid {
          UIApplication.shared.endBackgroundTask(id)
          id = .invalid
        }
      }
      slowWaitTask = id
      return id != .invalid
    }
    return Thread.isMainThread ? start() : DispatchQueue.main.sync(execute: start)
  }

  private func bgTimeRemaining() -> TimeInterval {
    let read = { UIApplication.shared.backgroundTimeRemaining }
    return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
  }

  private func endSlowWaitTask() {
    let end = { [self] in
      if slowWaitTask != .invalid {
        let id = slowWaitTask
        slowWaitTask = .invalid
        UIApplication.shared.endBackgroundTask(id)
      }
    }
    if Thread.isMainThread { end() } else { DispatchQueue.main.async(execute: end) }
  }

  func stop() {
    on = false
    // Offload hotspot teardown (text("FINISH") + getConfiguredSSIDs wait up to 15 s) off the caller/main thread.
    let activeWifi = wifi
    wifi = nil
    let lease = wifiLease
    wifiLease = nil
    let devName = name
    if activeWifi != nil || lease != nil {
      DispatchQueue.global(qos: .userInitiated).async {
        activeWifi?.close()
        if let lease { BeanWifiMutex.release(devName, lease: lease) }
        if BeanWifiMutex.holder() == nil { Awake.hold("bean", false) }
      }
    }
    access?.close()
    slowWake.signal()
    DispatchQueue.main.async { [self] in observers.forEach { NotificationCenter.default.removeObserver($0) }; observers = [] }
    wifiDone()
    endSlowWaitTask()
    notes.put(nil)
    q.sync {
      abort()
      if central?.state == .poweredOn {
        central?.stopScan()
        if let p = peripheral ?? waitFor { central?.cancelPeripheralConnection(p) }
      }
      central?.delegate = nil
      central = nil
    }
  }

  //
  // The thread: scan, connect, session, again
  //

  private func loop() {
    defer { endSlowWaitTask() }
    // a pool per pass, as BeanSync.loop: this thread lives as long as the app, and what Foundation autoreleases here
    // (the bound name read every 5 s with Bluetooth off, each scan and connection) would stay until it ends
    while on && autoreleasepool(invoking: pass) {}
  }

  private func isBound() -> Bool { BoundDeviceStore.contains(prefs, name: name) }
  private func storedBleId() -> UUID? {
    guard let addr = BoundDeviceStore.find(prefs, name: name)?.address else { return nil }
    return UUID(uuidString: addr)
  }

  /// A scan and a session, or a wait for Bluetooth. false: unbound, the thread ends.
  private func pass() -> Bool {
    sync.wifiWait()
    guard Bean.isBean(name), isBound() else { endSlowWaitTask(); linkState = ["code": "unbound"]; return false }
    switch radio {
    case .poweredOn: break
    case .unknown, .resetting: endSlowWaitTask(); Thread.sleep(forTimeInterval: 0.2); return true  // the central's first word still to come
    case .unauthorized: endSlowWaitTask(); linkState = ["code": "noPermission"]; Thread.sleep(forTimeInterval: 5); return true
    default:
      endSlowWaitTask()
      natural = false  // a rollover allowance is used up even while Bluetooth is off (as on Android)
      linkState = ["code": "bluetoothOff"]
      Thread.sleep(forTimeInterval: 5)
      return true
    }
    established = false
    do {
      if case let (p, path)? = find() { try connect(p, path) }
    } catch let e as BeanSync.Again {  // straight back, unless slow BLE reconnect asks for a 15–25 s teardown wait
      natural = e.naturalRollover
      scanTiming(["event": "session_again",
                  "reason": e.slowReconnect != nil ? "ble_slow_reconnect" : natural ? "natural_rollover" : "other_again"])
      if let plan = e.slowReconnect { waitForSlowReconnect(plan) }
    } catch is OwnershipError {
      if on { linkState = ["code": "linkError", "detail": "permission_denied"]; Thread.sleep(forTimeInterval: 5) }
    } catch is BeanSync.Gone {
      if !established && on { Thread.sleep(forTimeInterval: 5) }  // it never came up: results wait out 5 s
    } catch {
      Ble.log("bean: \(error)")
      if on { linkState = ["code": "linkError", "detail": "\(error)"]; Thread.sleep(forTimeInterval: 5) }
    }
    return true
  }

  // ms since this link was made: only time between its own events leaves the phone (atElapsedMs in the device log),
  // never the boot time itself (the privacy manifest's SystemBootTime 35F9.1)
  private let born = ProcessInfo.processInfo.systemUptime
  private func mono() -> Int64 { Int64((ProcessInfo.processInfo.systemUptime - born) * 1000) }

  /// The bean, by a connect request for the identifier it last had or a scan for its service (its address, so the
  /// identifier, may have changed), whichever comes first. The request has no timeout: iOS keeps it while the app is
  /// suspended or ended and wakes the app when it completes (a scan alone left a suspended app 90 minutes without the
  /// bean after a rollover), at once when iOS still holds a link to the bean (`held`: another app's, or right after a
  /// session this app's own, not torn down yet). The scan runs up to 10 minutes, then a new round, which asks again.
  /// nil: none (time up, unbound, Bluetooth off, stopped).
  private func find() -> (CBPeripheral, String)? {
    let reason = natural ? "natural_rollover" : "ordinary"
    natural = false
    let id = UUID().uuidString, t0 = mono(), budget: Int64 = 600_000
    q.sync { round = id; bareSaid = false }
    linkState = lastSeen.map { ["code": "away", "lastSeen": $0] } ?? ["code": "scanning", "name": name]
    found.clear()
    let known = storedBleId()
    let held = q.sync { () -> Bool in
      guard let c = central else { return false }
      let held = known.map { id in c.retrieveConnectedPeripherals(withServices: [BeanLink.service]).contains { $0.identifier == id } } ?? false
      c.scanForPeripherals(withServices: [BeanLink.service], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
      return held
    }
    scanTiming(["phase": id, "event": "registration_returned", "reason": reason, "request": known != nil, "held": held])
    wifiDone()  // a fast transfer the app went to the background in is over: iOS wakes it for the bean
    endSlowWaitTask()  // find() has re-registered connect + scan with CoreBluetooth; slow wait protection is done
    var p: (CBPeripheral, String)?
    while p == nil && on && poweredOn && isBound() && mono() - t0 < budget { sync.wifiWait(); p = found.poll(1) }
    // time up, or an app suspended past it woken by the request completing: what woke it comes in now
    if p == nil && on && poweredOn && isBound() { p = found.poll(1) }
    q.sync {
      if central?.state == .poweredOn {
        central?.stopScan()
        if let w = waitFor, p?.0 !== w { central?.cancelPeripheralConnection(w) }  // not taken up: the next round asks again
      }
      waitFor = nil
    }
    let outcome = p != nil ? "found" : !on ? "cancelled" : !poweredOn ? "unavailable"
      : !isBound() ? "unbound" : "timeout"
    if p != nil { phase = id }
    scanTiming(["phase": id, "reason": reason, "budgetMs": budget, "elapsedMs": mono() - t0, "outcome": outcome, "path": p?.1 ?? NSNull()])
    return on && poweredOn ? p : nil
  }

  private func scanTiming(_ fields: [String: Any]) {
    let timed = fields.merging(["atElapsedMs": mono()]) { $1 }
    Ble.log("bean scan: \(timed)")
    DeviceLog.app(name, "bean_scan", "扫描阶段计时", fields: timed)
  }

  private func isPeripheralHeld(cancelIfConnected: Bool = false) -> Bool? {
    let known = storedBleId()
    return q.sync { () -> Bool? in
      guard let c = central, c.state == .poweredOn, let known else { return nil }
      let matched = c.retrieveConnectedPeripherals(withServices: [BeanLink.service]).filter { $0.identifier == known }
      if cancelIfConnected {
        for p in matched { c.cancelPeripheralConnection(p) }
      }
      return !matched.isEmpty
    }
  }

  /// After connect()'s defer has called cancelPeripheralConnection(p), holds off find() for plan.delayMs (15–25 s
  /// jittered) while checking retrieveConnectedPeripherals (`held`) so iOS tears down the ACL link before reconnecting.
  private func waitForSlowReconnect(_ plan: BeanSlowReconnect.Plan) {
    linkState = lastSeen.map { ["code": "away", "lastSeen": $0] } ?? ["code": "scanning", "name": name]
    slowWaitAbort = nil
    while slowWake.wait(timeout: .now()) == .success {}
    let hasBgTask = beginSlowWaitTask()
    let t0 = mono()
    let heldAfterCancel = isPeripheralHeld()
    var heldReleasedMs: Int64? = heldAfterCancel == false ? 0 : nil
    var retriedCancel = false
    var aborted: String? = nil
    if back && !hasBgTask {
      aborted = "no_bg_task"
    } else {
      while mono() - t0 < plan.delayMs {
        if !on || !isBound() { aborted = "stopped"; break }
        if !poweredOn { aborted = "bluetooth_off"; break }
        if wifiWanted { aborted = "wifi"; break }
        if Dfu.busy { aborted = "dfu"; break }
        if let why = slowWaitAbort { aborted = why; break }
        if back {
          if !hasBgTask { aborted = "no_bg_task"; break }
          if bgTimeRemaining() < 5.0 { aborted = "bg_low"; break }
        }
        let rem = plan.delayMs - (mono() - t0)
        if rem <= 0 { break }
        let sliceMs = Int(min(rem, 1000))
        _ = slowWake.wait(timeout: .now() + .milliseconds(sliceMs))
        let elapsed = mono() - t0
        if heldReleasedMs == nil {
          let retryCancel = !retriedCancel && elapsed >= 2000
          if retryCancel { retriedCancel = true }
          if isPeripheralHeld(cancelIfConnected: retryCancel) == false { heldReleasedMs = elapsed }
        }
      }
    }
    let actualDelayMs = max(0, mono() - t0)
    let heldBeforeReconnect = isPeripheralHeld()
    if heldBeforeReconnect == false && heldReleasedMs == nil { heldReleasedMs = actualDelayMs }
    sync.slowReconnectWaited(heldAfterCancel: heldAfterCancel, heldBeforeReconnect: heldBeforeReconnect,
                             heldReleasedMs: heldReleasedMs, actualDelayMs: actualDelayMs, abortedWhy: aborted)
    if aborted == "stopped" || aborted == "dfu" || aborted == "bluetooth_off" { endSlowWaitTask() }
  }

  private func connect(_ found: CBPeripheral, _ path: String) throws {
    let a: Ownership
    if let trialAccess { a = trialAccess }
    else {
      a = try Ownership(prefs, name, found.identifier.uuidString, advFlags)
      try a.open()
    }
    defer { if trialAccess == nil { a.close() }; access = nil }
    try requireOwnership(on && a.valid)
    guard let id = UUID(uuidString: a.address),
          let p = id == found.identifier ? found : q.sync(execute: { central?.retrievePeripherals(withIdentifiers: [id]).first })
    else { throw OwnershipError.denied }
    access = a
    if generation != a.generation {
      let path = owner.support.appendingPathComponent("bean").appendingPathComponent(name + "-" + a.generation + ".json")
      sync = BeanSync(tag: name, stateFile: path, chunks: owner.chunks, io: self)
      generation = a.generation
    }
    var steps = ""
    func step<T>(_ code: String, _ what: String, _ block: () throws -> T) rethrows -> T {
      linkState = ["code": code]
      let t0 = mono()
      defer {
        let elapsed = mono() - t0
        steps += (steps.isEmpty ? "" : "，") + "\(what) \(elapsed) ms"
        DeviceLog.app(name, "bean_connect_step", what, fields: ["step": what, "elapsedMs": elapsed, "phase": phase ?? NSNull()])
      }
      return try block()
    }
    notes.clear(); downWhy = nil
    peripheral = p
    defer {
      inSession = false
      q.sync { if central?.state == .poweredOn { central?.cancelPeripheralConnection(p) } }
      peripheral = nil; cmd = nil
      if established { lastSeen = Recorder.now(); DeviceLog.disconnected(name, downWhy, owner: prefs) }
    }
    DeviceLog.app(name, "connect", (path == "request" ? "连接请求等到了豆子" : "扫描发现豆子") + "，开始连接", fields: ["path": path])
    _ = try step("connecting", "连接") {
      try op("connect", 30) {
        p.delegate = self
        if p.state == .connected { self.done(nil) } else { self.central?.connect(p) }  // find()'s request completed already
      }
    }
    established = true
    let s = try step("services", "读取设备服务") { () throws -> CBService in
      _ = try op("services") { p.discoverServices([BeanLink.service]) }
      guard let s = q.sync(execute: { p.services?.first { $0.uuid == BeanLink.service } }) else { throw Bean.Fail("no bean service") }
      _ = try op("characteristics") { p.discoverCharacteristics([BeanLink.write, BeanLink.notify], for: s) }
      return s
    }
    let (w, n) = q.sync { (s.characteristics?.first { $0.uuid == BeanLink.write }, s.characteristics?.first { $0.uuid == BeanLink.notify }) }
    guard let w else { throw Bean.Fail("no write characteristic") }
    guard let n else { throw Bean.Fail("no notify characteristic") }
    cmd = w
    mtu = q.sync { p.maximumWriteValueLength(for: .withoutResponse) } + 3
    if mtu < 78 {  // iOS may still be negotiating it right after the connect: once more a second on
      let first = mtu
      Thread.sleep(forTimeInterval: 1)
      mtu = q.sync { p.maximumWriteValueLength(for: .withoutResponse) } + 3
      DeviceLog.app(name, "bean_mtu", "连上时 MTU \(first)，1 s 后 \(mtu)", level: mtu < 78 ? "warn" : nil, fields: ["first": first, "mtu": mtu])
    }
    if mtu < 78 { throw Bean.Fail("MTU \(mtu): too small for the key exchange") }
    try step("services", "订阅通知") { if !q.sync(execute: { n.isNotifying }) { _ = try op("subscribe") { p.setNotifyValue(true, for: n) } } }
    let since = (prefs.object(forKey: "beanSince:" + name) as? NSNumber)?.int64Value ?? Recorder.now()
    try sync.session(since: since, steps: "\(steps)（MTU \(mtu)）") {
      try a.commit()
      if self.trialAccess != nil { return false }
      try a.select()
      self.prefs.set(since, forKey: "beanSince:" + self.name)
      self.inSession = true
      return true
    }
  }

  //
  // One GATT operation at a time (as BleLink): the session thread starts one on q and waits for its callback
  //

  private final class Op { let sem = DispatchSemaphore(value: 0); var result: Result<Data, Error> = .failure(BeanSync.Gone()) }
  @Shared private var pending: Op?

  private func op(_ what: String, _ timeout: TimeInterval = 15, _ start: @escaping () -> Void) throws -> Data {
    guard on else { throw BeanSync.Gone() }
    let o = Op()
    pending = o
    q.async { [self] in
      guard on, access?.valid == true, pending === o else { abort(); return }
      start()
    }
    guard o.sem.wait(timeout: .now() + timeout) == .success else {
      q.sync { if pending === o { pending = nil } }  // a late callback must not complete the next operation
      throw Bean.Fail("\(what): no answer in \(Int(timeout)) s")
    }
    return try o.result.get()
  }

  private func done(_ error: Error?, _ value: Data = Data()) {
    guard let o = pending else { return }
    pending = nil
    o.result = error.map { .failure($0) } ?? .success(value)
    o.sem.signal()
  }

  private func abort() { if let o = pending { pending = nil; o.result = .failure(BeanSync.Gone()); o.sem.signal() } }

  //
  // BeanSync's bytes
  //

  /// To the bean's command characteristic only (never the OTA service), and only what BeanSync lets through.
  func send(_ frame: [UInt8]) throws {
    try checkAccess()
    if let w = wifi { guard Bean.allowed(frame, sync.deletable, wifi: true) else { throw Bean.Fail("not sent: \(Bean.hex(frame))") }; return try w.send(frame) }
    guard Bean.allowed(frame, sync.deletable, stop: sync.stopping, pause: sync.pausing), frame.count <= mtu - 3 else { throw Bean.Fail("not sent: \(frame.count) B") }
    guard let p = peripheral, let ch = cmd else { throw BeanSync.Gone() }
    _ = try op("write") { p.writeValue(Data(frame), for: ch, type: .withResponse) }
  }

  func receive(_ ms: Int64) throws -> [UInt8]? {
    try checkAccess()
    // Bluetooth off: no disconnect callback comes; unbound: this phone no longer connects to it
    guard on, trialAccess != nil || isBound() else { throw BeanSync.Gone() }
    if let w = wifi { return try w.receive(ms) }
    guard poweredOn else { throw BeanSync.Gone() }
    guard let note = notes.poll(Double(ms) / 1000) else { return nil }
    guard let b = note else { notes.put(nil); throw BeanSync.Gone() }
    return b
  }

  func now() -> Int64 { Recorder.now() }
  func monotonicNow() -> Int64 { mono() }
  func bootNow() -> Int64 { Uploader.monoMs() }
  func heat() -> [String: Any] { Recorder.heat() }
  func liveUnits() -> Int { sliceS() * 50 }
  func watched() -> Bool { Uploader.monoMs() < (sender?.watchedUntil ?? 0) }

  func log(_ kind: String, _ text: String, _ level: String?, _ fields: [String: Any], _ at: Int64?) {
    Ble.log("bean \(kind): \(text)")
    DeviceLog.app(name, kind, text, level: level, fields: kind == "bean_connect_step" ? fields.merging(["phase": phase ?? NSNull()]) { $1 } : fields, at: at, owner: prefs)
  }

  func report(_ hw: [String: Any]) { onReport(name, hw.merging(["name": name, "rssi": rssi ?? NSNull()]) { $1 }) }
  func hold(_ at: Int64?) { if let at { prefs.set(at, forKey: "hold:\(name)") } else { prefs.removeObject(forKey: "hold:\(name)") } }
  func held() -> Int64? { owner.hold(name) }
  func liveFrom(_ at: Int64) { prefs.set(at, forKey: "live:\(name)") }
  func end(_ at: Int64) { prefs.set(at, forKey: "end:\(name)") }  // Uploader.ends() sends it
  func wifiKeep(_ open: Bool, _ fastAt: Int64) {
    if open { prefs.set(true, forKey: "wifiOpen:\(name)") } else { prefs.removeObject(forKey: "wifiOpen:\(name)") }
    if fastAt > 0 { prefs.set(fastAt, forKey: "wifiAt:\(name)") } else { prefs.removeObject(forKey: "wifiAt:\(name)") }
  }
  func wifiKept() -> (open: Bool, fastAt: Int64) {
    (prefs.bool(forKey: "wifiOpen:\(name)"), (prefs.object(forKey: "wifiAt:\(name)") as? NSNumber)?.int64Value ?? 0)
  }
  func piece() { files += 1 }
  func wifiAsked() -> Bool { defer { wifiWanted = false }; return wifiWanted }
  func dfuBusy() -> Bool { Dfu.busy }
  func slowReconnectAsked() -> Bool { defer { slowReconnectWanted = false }; return slowReconnectWanted }
  func pauseKeep(_ until: Int64) { if until > 0 { prefs.set(until, forKey: "pause:\(name)") } else { prefs.removeObject(forKey: "pause:\(name)") } }
  func pauseKept() -> Int64 { (prefs.object(forKey: "pause:\(name)") as? NSNumber)?.int64Value ?? 0 }
  func away() -> Bool { back }
  func fastHold(_ on: Bool, early: Bool) {
    if !on { return FastTask.end(early: early) }
    // iOS stopped it: the background task wentBack() gives, for the hotspot left and BLE asked for (the transfer ends)
    FastTask.begin(name) { [weak self] in
      let get = { if let self { self.wentBack(self.back) } }
      if Thread.isMainThread { get() } else { DispatchQueue.main.sync(execute: get) }  // had before FastTask completes
    }
  }
  func fastKept() -> BeanSync.Kept { FastTask.kept }
  func fastProgress(_ doneKb: Int64, _ totalKb: Int64) { FastTask.progress(doneKb, totalKb) }
  func hotspotConfig() -> BeanHotspotConfig { CaptureUploadStore.effective(prefs).beanHotspot }
  func wifiJoin(_ ssid: String, _ password: String, _ endpoint: [UInt8]) throws {
    try wifiJoin(ssid, password, endpoint, config: hotspotConfig())
  }
  func wifiJoin(_ ssid: String, _ password: String, _ endpoint: [UInt8], config: BeanHotspotConfig) throws {
    try checkAccess()
    guard let lease = BeanWifiMutex.acquire(name, lease: wifiLease) else {
      let other = BeanWifiMutex.holder()
      log("bean_wifi_busy", "另一台录音设备（\(other ?? "?")）正在 Wi-Fi 快传，先继续蓝牙传输", "warn", ["holder": other ?? NSNull()], nil)
      throw Bean.Fail("another bean holds Wi-Fi fast transfer (\(other ?? "?"))", note: "beanWifiOtherBusy")
    }
    wifiLease = lease
    q.sync { wifiHeard = false }
    let w = BeanWifi(device: name, ssid: ssid, password: password, hotspotConfig: config)
    w.onStep = { [weak self] step, n in self?.sync.wifiAt(["step": step, "try": n]) }
    wifi = w  // the BLE link goes meanwhile (the bean drops it): its end must not end the session
    do { try w.open(endpoint) } catch { wifiLeave(); throw error }
  }
  func wifiLeave() {
    let activeWifi = wifi
    wifi = nil
    activeWifi?.close()
  }
  func wifiFinished() {
    releaseWifiLock()
  }
  func wifiReconnect() throws {
    try checkAccess()
    guard let w = wifi else { throw BeanSync.Gone("no Wi-Fi socket") }
    try w.reconnect()
  }
  /// With the bean's BLE as iOS has it now: a link to it held (this app's or another's, a reconnect), its peripheral's state.
  func wifiState() -> [String: Any] {
    let ble = q.sync { () -> [String: Any] in
      let known = storedBleId()
      let held = central.flatMap { c in c.state != .poweredOn ? nil : known.map { id in c.retrieveConnectedPeripherals(withServices: [BeanLink.service]).contains { $0.identifier == id } } }
      return ["ble_held": held ?? NSNull(), "ble_state": peripheral.map { $0.state.rawValue } ?? NSNull()]
    }
    return (wifi?.state() ?? [:]).merging(ble) { $1 }
  }

  /// BLE of the bean while a fast transfer is on, logged as it comes (Bean.wifiBle): nothing done about it.
  private func wifiBle(_ event: String, _ error: Error? = nil) {
    let step = sync.wifiStep?["step"] as? String
    guard let (text, fields) = Bean.wifiBle(event, error, step: wifi != nil || ["hotspot", "join", "socket", "transfer"].contains(step ?? "") ? step ?? "?" : nil) else { return }
    log("bean_wifi_ble", text, "warn", fields, nil)
  }
  func refused() -> Set<Int64> { Set((prefs.stringArray(forKey: "refused:\(name)") ?? []).compactMap { Int64($0) }) }
  func coverage(_ since: Int64, _ until: Int64) -> (bind: Int64, spans: [(Int64, Int64)])? { sender?.coverage(name, since, until) }
  /// A Bluetooth headset shares the phone's radio (BluetoothHFP: AirPods in call mode), as may a call or a recording
  /// (category PlayAndRecord: this app's voice question too), and Wi-Fi; power, and whether the app is in front.
  func phoneState() -> [String: Any] {
    let p = BeanLink.path.currentPath, net = [NWInterface.InterfaceType.wifi, .cellular, .wiredEthernet, .other].filter(p.usesInterfaceType)
    let s = AVAudioSession.sharedInstance(), r = s.currentRoute
    let (front, locked) = DispatchQueue.main.sync {  // locked: with a passcode, ~10 s after the screen locks
      (Recorder.foregroundApp, !UIApplication.shared.isProtectedDataAvailable)
    }
    let power = Recorder.phone().filter { ["phone_battery", "phone_charging", "low_power", "thermal"].contains($0.key) }
    return power.merging(["audio_out": r.outputs.map(\.portType.rawValue), "audio_in": r.inputs.map(\.portType.rawValue),
                          "audio_category": s.category.rawValue, "other_audio": s.isOtherAudioPlaying,
                          "foreground": front, "locked": locked, "net": net.map { "\($0)" }, "net_status": "\(p.status)"]) { $1 }
  }

  //
  // CoreBluetooth, on q
  //

  func centralManagerDidUpdateState(_ c: CBCentralManager) {
    Ble.log("bean central state \(c.state.rawValue)")
    radio = c.state
    switch c.state {
    case .poweredOn:
      for p in restored where p.state != .disconnected { c.cancelPeripheralConnection(p) }  // a session starts afresh
      restored = []
      ready.signal()
    case .poweredOff, .resetting:  // the link goes without a callback: the session ends at its next receive
      slowWake.signal()
      abort()
      notes.put(nil)
    default: break
    }
  }

  /// The app relaunched in the background for the bean (a scan result or a connection iOS kept): what it kept.
  func centralManager(_ c: CBCentralManager, willRestoreState dict: [String: Any]) {
    restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
    let scanning = dict[CBCentralManagerRestoredStateScanServicesKey] != nil
    DeviceLog.app(name, "restore", "iOS 恢复蓝牙：" + (scanning ? "还在扫描录音豆" : "没有扫描") + "，\(restored.count) 个连接",
                  fields: ["scanning": scanning, "peripherals": restored.map { $0.state.rawValue }])
  }

  func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData a: [String: Any], rssi dbm: NSNumber) {
    guard on, isBound() else { return }
    let mfr = (a[CBAdvertisementDataManufacturerDataKey] as? Data).map { [UInt8]($0) }
    let n = mfr.flatMap(Bean.name), known = storedBleId() == p.identifier
    if n == nil && !bareSaid {  // once a scan: does the name come only in the scan response (none in the background)?
      bareSaid = true
      DeviceLog.app(name, "bean_scan", "扫到录音豆的服务，广播里没有厂商数据（没有名字）：按上次的设备标识\(known ? "认出" : "没认出")",
                    fields: ["phase": round ?? NSNull(), "event": "no_manufacturer_data", "bleIdMatched": known, "atElapsedMs": mono()])
    }
    guard n == name || n == nil && known else { return }
    let connectable = a[CBAdvertisementDataIsConnectable] as? Bool ?? true
    if dbm.intValue != 127 { rssi = dbm.intValue }
    let flags = mfr.map(Bean.flags) ?? -1
    if flags != advFlags || connectable != advConnectable {
      advFlags = flags; advConnectable = connectable
      DeviceLog.app(name, "bean_adv", String(format: "豆子在广播：标志 0x%02X（%@），%@，信号 %d dBm", max(flags, 0),
                                             flags >= 0 && flags & 0x80 != 0 ? "已绑定厂商 App" : "未绑定厂商 App", connectable ? "可连接" : "不可连接", dbm.intValue),
                    fields: ["flags": flags, "connectable": connectable, "rssi": dbm.intValue])
    }
    if !wifiHeard && (wifi != nil) { wifiHeard = true; wifiBle("discover") }
    if connectable { found.put((p, "scan")) }
  }

  func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
    if wifi != nil { wifiBle("connect") }
    if p === peripheral { done(nil) } else if p === waitFor { found.put((p, "request")) }
  }

  func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
    if p === peripheral { done(error ?? Bean.Fail("connect failed")) }
  }

  func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
    Ble.log("bean disconnected: \(error.map { "\($0)" } ?? "-")")
    guard p === peripheral else { return }
    wifiBle("disconnect", error)
    downWhy = error?.localizedDescription
    abort()
    notes.put(nil)
  }

  func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) { if p === peripheral { done(error) } }
  func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) { if p === peripheral { done(error) } }
  func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) { if p === peripheral { done(error) } }
  func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) { if p === peripheral { done(error) } }
  func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
    guard p === peripheral, access?.valid == true, c.uuid == BeanLink.notify, let v = c.value else { return }
    let t = ProcessInfo.processInfo.systemUptime
    if noted.last > 0 { noted.gap = max(noted.gap, t - noted.last) }
    noted.n += 1; noted.bytes += v.count; noted.last = t
    notes.put([UInt8](v))
  }

  func notifications() -> [String: Any] {
    q.sync {
      let t = ProcessInfo.processInfo.systemUptime, s = noted
      noted = (0, 0, 0, s.last, t)
      guard s.since > 0, t > s.since else { return [:] }
      return ["ble_notes_s": (Double(s.n) / (t - s.since) * 10).rounded() / 10, "ble_note_bytes": s.n > 0 ? s.bytes / s.n : NSNull(),
              "ble_gap_ms": Int(s.gap * 1000)]
    }
  }
}
