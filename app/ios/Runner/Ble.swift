// The BLE recorder (LR-X1 / LR-P1, our firmware) on iOS: port of the Android app's Ble.kt over CoreBluetooth. The
// record stream itself (mirror, dated Ogg pieces) is Store.swift. Where iOS differs:
//  - no Bluetooth address: a recorder is its peripheral identifier (stable on this phone), and its full name
//    (LR-P1-XXXX) comes only with the scan response (the advertisement has LR-P1)
//  - no bond API: iOS pairs by itself when the recorder asks for encryption (its own dialog) and keeps the keys until
//    the person forgets the recorder in Settings › Bluetooth. A recorder that has forgotten this phone fails the
//    encryption ("peer removed pairing information") and iOS does not pair again until then: binding it again needs
//    that step, which the app asks for
//  - a connect request never times out (Android's autoConnect); the `bluetooth-central` background mode wakes the app
//    for the recorder's notifications, and state restoration relaunches it in the background after the system ended
//    it (not after the person swiped it away)
import CoreBluetooth
import Foundation

enum Ble {
  static func uuid(_ n: Int) -> CBUUID { CBUUID(string: String(format: "7c3e%04x-1a2b-4c5d-8e9f-6c6976657265", n)) }
  static let store = uuid(0), time = uuid(1), ctrl = uuid(2), data = uuid(3), live = uuid(4), find = uuid(5), auth = uuid(6), secure = uuid(7)
  static let bas = CBUUID(string: "180F"), battery = CBUUID(string: "2A19")
  static let dis = CBUUID(string: "180A"), model = CBUUID(string: "2A24"), fwRev = CBUUID(string: "2A26")
  static let smp = CBUUID(string: "8D53DC1D-1DB7-4CD3-868B-8A527460AA84"), smpChr = CBUUID(string: "DA2E7828-FBCE-4E01-AE9E-261174997C48")
  static let timeEveryMs: Int64 = 10 * 60_000  // the phone's clock into the stream again: the board's drifts
  static let boundFlag = 0x01
  static let connectedFlag = 0x02
  static let pausedFlag = 0x04
  static let authsFlag = 0x20
  static let claimedFlag = 0x40
  static let findUnboundMaxS = 10

  /// Unpaired FIND (7c3e0005) is allowed only for nearby LR recorders advertising neither BOUND (0x01)
  /// nor CLAIMED (0x40). Third-party D3200 beans, unknown state (-1), or bound/claimed units are rejected.
  static func canUnpairedFind(name: String?, state: Int) -> Bool {
    guard let name, !name.isEmpty, !Bean.isBean(name), name.hasPrefix("LR-") else { return false }
    return state >= 0 && (state & (boundFlag | claimedFlag)) == 0
  }

  /// Clamp duration for unencrypted FIND (7c3e0005): 0 stops, 1..10 s rings (firmware unencrypted cap).
  static func clampUnpairedFindSeconds(_ seconds: Int) -> UInt8 {
    UInt8(max(0, min(findUnboundMaxS, seconds)))
  }

  /// After FORGET all, confirm the recorder advertises a known unbound state (BOUND bit cleared) within 30 s.
  /// Unknown state (-1) is never treated as a confirmed clear.
  static func isClearConfirmed(state: Int, elapsed: TimeInterval) -> Bool {
    state >= 0 && (state & boundFlag) == 0 && elapsed <= 30
  }

  /// A unit's full name (LR-P1-XXXX: board and address).
  static func isFull(_ n: String?) -> Bool { Store.fullName(n) }

  /// The best name of `names` (advertisement or scan response, iOS's name cache): a full one, else the board name.
  static func name(_ names: [String?]) -> String? {
    Store.boardName(names)
  }

  /// The name pieces carry and the server sees: safe in a file name (the web gateway cleans it the same way).
  static func tag(_ n: String) -> String { n.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression) }

  /// The recorder's state in its scan response (firmware transport.c lr_status: company 0xFFFF, then bit 0 bound, bit 1
  /// connected, bit 2 paused); -1: not in this advertisement.
  static func state(_ adv: [String: Any]) -> Int {
    guard let d = adv[CBAdvertisementDataManufacturerDataKey] as? Data, d.count >= 3, d.prefix(2) == Data([0xFF, 0xFF]) else { return -1 }
    return Int(d[d.startIndex + 2])
  }

  /// The two bytes after it: the battery, mV / 20, and the card, the store's errno; -1: an older
  /// firmware, or no scan response in this advertisement.
  static func extra(_ adv: [String: Any], _ i: Int) -> Int {
    guard let d = adv[CBAdvertisementDataManufacturerDataKey] as? Data, d.count > 2 + i, d.prefix(2) == Data([0xFF, 0xFF]) else { return -1 }
    return Int(d[d.startIndex + 2 + i])
  }

  static func u32(_ b: [UInt8], _ at: Int) -> Int64 { Int64(Store.le(b, at, 4)) }

  /// What the recorder runs on, from its status read (firmware lr_power.h, byte 47): "battery", "charging" (a board that
  /// cannot read its charger says so whenever it is on USB), "full", "usb_idle" (on USB, charger idle / not charging);
  /// nil: an older firmware or unknown state.
  static func charge(_ status: [UInt8]) -> String? { Store.charge(status) }

  /// Filtered / raw battery voltage from TIME bytes 55-56 / 57-58 (uint16 LE, mV); nil on older 55-byte firmware or 0.
  static func batteryMv(_ status: [UInt8]) -> Int? { Store.batteryMv(status) }
  static func rawBatteryMv(_ status: [UInt8]) -> Int? { Store.rawBatteryMv(status) }
  static let chargeEvery: TimeInterval = 5  // that byte read this often while no READ runs: a plug or unplug shows within seconds

  /// The card as the board sees it (byte 48 bits 1-3, firmware lr_store.h): "ok" (it records to it, or it is full or
  /// busy), "none" (no card answers), "failing", "blank" (no file system: formatCard takes it), "formatting", "foreign"
  /// (GPT, or a FAT/exFAT volume it cannot mount: never formatted); nil: an older firmware.
  static func card(_ status: [UInt8]) -> String? {
    let c = status.count > 52 ? Int(status[48] >> 1 & 7) : 0
    return c >= 1 && c <= 6 ? ["ok", "none", "failing", "blank", "formatting", "foreign"][c - 1] : nil
  }

  /// The card's state in a status read (bytes 6-7): 0 storing, else -errno (-16: busy / legacy firmware card lent).
  static func store(_ status: [UInt8]) -> Int { Int(Int16(truncatingIfNeeded: Store.le(status, 6, 2))) }

  struct FindLogEntry: Equatable {
    let device: String, text: String, level: String?, path: String, target: String, seconds: Int, ms: Int, error: String?
  }

  /// Aligned find/identify log entry for `DeviceLog.app(device, "find", ...)` (mirrors Ble.kt `findLogEntry`).
  static func findLogEntry(path: String, target: String?, seconds: Int, ms: Int, error: String?, fallbackDevice: String) -> FindLogEntry {
    let sec = max(0, min(60, seconds))
    let elapsed = max(0, ms)
    let trimmed = target?.trimmingCharacters(in: .whitespacesAndNewlines)
    let validName = (trimmed?.isEmpty == false) ? trimmed! : nil
    let device = validName.map(Ble.tag) ?? fallbackDevice
    let shownTarget = validName ?? fallbackDevice
    let pathLabel = path == "bound" ? "已连链路" : "附近直连"
    let action = sec > 0 ? "找录音豆（响 \(sec) 秒）" : "停止找录音豆"
    let text: String
    let level: String?
    if let error {
      text = "\(action)失败：\(shownTarget)（\(pathLabel)，\(error)，\(elapsed) ms）"
      level = error == "cancelled" ? nil : "warn"
    } else {
      text = "\(action)：\(shownTarget)（\(pathLabel)，\(elapsed) ms）"
      level = nil
    }
    return FindLogEntry(device: device, text: text, level: level, path: path, target: shownTarget, seconds: sec, ms: elapsed, error: error)
  }

  /// Why a recorder's certificate check failed (TenantCertAuth.swift): codes only, nothing of the exchange.
  static func authFailed(_ name: String, _ error: Error) {
    let text: String, fields: [String: Any]
    switch error as? TenantAuthError {
    case .rejected(let status, let failed)?:
      text = status == 8 ? "这个录音设备属于另一个账号，没有连接" : "录音设备拒绝了账号验证（状态 \(status)，步骤 \(failed)）"
      fields = ["status": status, "failedType": failed]
    case .noCertificate?: (text, fields) = ("暂时无法验证账号，请联网重试。仍无法连接时，请重新登录。", ["reason": "no_certificate"])
    case .notConfirmed?: (text, fields) = ("录音设备等待重新绑定，没有得到确认", ["reason": "not_confirmed"])
    case nil: (text, fields) = ("账号验证没有完成", ["reason": "incomplete"])
    }
    DeviceLog.app(tag(name), "tenant_auth", text, level: "warn", fields: fields)
  }

  static func logFind(path: String, target: String?, seconds: Int, ms: Int, error: String?) {
    let e = findLogEntry(path: path, target: target, seconds: seconds, ms: ms, error: error, fallbackDevice: DeviceLog.mine())
    var fields: [String: Any] = ["path": e.path, "target": e.target, "seconds": e.seconds, "ms": e.ms, "ok": e.error == nil]
    if let err = e.error { fields["error"] = err }
    DeviceLog.app(e.device, "find", e.text, level: e.level, fields: fields)
  }

  static func log(_ s: String) { NSLog("live-record ble %@", s) }
}

/// A queue one thread waits on: notifications in, the session takes them.
final class Inbox<T> {
  private var items: [T] = []
  private let c = NSCondition()
  func put(_ x: T) { c.lock(); items.append(x); c.signal(); c.unlock() }
  /// The oldest, waiting up to `s` seconds for one.
  func poll(_ s: TimeInterval = 0) -> T? {
    c.lock(); defer { c.unlock() }
    let until = Date(timeIntervalSinceNow: s)
    while items.isEmpty { if !c.wait(until: until) { return nil } }
    return items.removeFirst()
  }
  func clear(where match: (T) -> Bool = { _ in true }) { c.lock(); items.removeAll(where: match); c.unlock() }
  func contains(where match: (T) -> Bool) -> Bool { c.lock(); defer { c.unlock() }; return items.contains(where: match) }
  var isEmpty: Bool { c.lock(); defer { c.unlock() }; return items.isEmpty }
}

/// The add-recorder page's list: the recorders around and the state each advertises; D3200 recorder beans too
/// (BeanLink.swift), with the flags byte they advertise (a bean has no binding of ours to say: state 0).
/// Scanning uses `central`; each short-lived unpaired FIND runs in an isolated `IdentifySession` with its own
/// `CBCentralManager`, so stale callbacks from a timed-out round can never reach a subsequent round on the same UUID.
final class Nearby: NSObject, CBCentralManagerDelegate {
  static let findStateMaxAge: TimeInterval = 10
  static var opTimeout: TimeInterval = 8
  static var teardownTimeout: TimeInterval = 2.5

  private struct Seen {
    let name: String, fullNameConfirmed: Bool, rssi: Int, state: Int, stateAt: Date?, mv: Int, card: Int, busy: Bool, at: Date
    var flags = -1
  }

  /// Isolated per-round FIND connection owning its own `CBCentralManager` and `BleDeviceGate.Lease`.
  /// All methods run on `Nearby`'s serial queue `q`.
  private final class IdentifySession: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private enum Phase { case starting, connecting, writing, disconnecting, done }

    let token: UUID
    let id: UUID
    private let sec: UInt8, target: String?, t0: Date
    private let q: DispatchQueue
    private let lease: BleDeviceGate.Lease
    private let validate: () -> String?
    private let done: (String?) -> Void
    private var onFinish: (() -> Void)?  // retains Nearby until complete() so nearby.stop(); nearby = nil still finishes teardown
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var phase: Phase = .starting
    private var pendingError: String?
    private var opTimer: DispatchWorkItem?
    private var disconnectTimer: DispatchWorkItem?
    private var cancelRequested = false

    var hasCentral: Bool { central != nil }

    init(token: UUID = UUID(), id: UUID, sec: UInt8, target: String?, t0: Date, q: DispatchQueue,
         lease: BleDeviceGate.Lease, validate: @escaping () -> String?,
         done: @escaping (String?) -> Void, onFinish: @escaping () -> Void) {
      self.token = token; self.id = id; self.sec = sec; self.target = target; self.t0 = t0; self.q = q
      self.lease = lease; self.validate = validate; self.done = done; self.onFinish = onFinish
      super.init()
    }

    func start() {
      let timer = DispatchWorkItem { [weak self] in
        self?.beginTeardown(error: "findTimeout")
      }
      opTimer = timer
      q.asyncAfter(deadline: .now() + Nearby.opTimeout, execute: timer)
      central = CBCentralManager(delegate: self, queue: q)
    }

    func cancel() {
      if phase == .starting || phase == .connecting || phase == .writing {
        beginTeardown(error: "cancelled")
      }
    }

    /// Single-completion terminal step on `q`: unbinds this round's own `CBCentralManager` and peripheral delegates
    /// immediately so no stale callback from this round can ever fire again or leak resources, then releases the gate.
    private func complete(error: String?) {
      guard phase != .done else { return }
      phase = .done
      opTimer?.cancel(); opTimer = nil
      disconnectTimer?.cancel(); disconnectTimer = nil
      peripheral?.delegate = nil
      peripheral = nil
      central?.delegate = nil
      central = nil
      let finish = onFinish
      onFinish = nil
      finish?()
      lease.release()
      let ms = max(0, Int(-t0.timeIntervalSinceNow * 1000))
      DispatchQueue.main.async { self.done(error) }
      Ble.logFind(path: "nearby", target: target, seconds: Int(sec), ms: ms, error: error)
    }

    /// Enters explicit `.disconnecting` state, cancels at most once via shared `cancelRequested`, and waits for
    /// this session's `didDisconnectPeripheral` (or safety `teardownTimeout`) before completing and releasing the gate.
    private func beginTeardown(error: String?, alreadyDisconnected: Bool = false) {
      guard phase != .done else { return }
      if phase == .disconnecting {
        if alreadyDisconnected { complete(error: pendingError) }
        return
      }
      phase = .disconnecting
      pendingError = error
      opTimer?.cancel(); opTimer = nil
      guard !alreadyDisconnected, let p = peripheral, p.state != .disconnected,
            let c = central, c.state == .poweredOn else {
        complete(error: error)
        return
      }
      if !cancelRequested {
        cancelRequested = true
        c.cancelPeripheralConnection(p)
      }
      let timer = DispatchWorkItem { [weak self] in
        guard let self else { return }
        self.complete(error: self.pendingError)
      }
      disconnectTimer = timer
      q.asyncAfter(deadline: .now() + Nearby.teardownTimeout, execute: timer)
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
      guard central === c, phase != .done else { return }
      switch c.state {
      case .poweredOn:
        guard phase == .starting else { return }
        if let err = validate() {
          complete(error: err)
          return
        }
        guard let p = c.retrievePeripherals(withIdentifiers: [id]).first else {
          complete(error: "findNotFound")
          return
        }
        peripheral = p
        p.delegate = self
        phase = .connecting
        c.connect(p, options: nil)
      case .poweredOff, .resetting, .unauthorized:
        complete(error: phase == .disconnecting ? pendingError : "bluetoothOff")
      default:
        break
      }
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
      guard central === c, p.identifier == id, phase != .done else { return }
      switch phase {
      case .connecting:
        phase = .writing
        p.discoverServices([Ble.store])
      case .disconnecting:
        // Shared cancelRequested prevents duplicate cancelPeripheralConnection on late didConnect.
        if !cancelRequested {
          cancelRequested = true
          c.cancelPeripheralConnection(p)
        }
      case .starting, .writing, .done:
        break
      }
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
      guard central === c, p.identifier == id, phase != .done else { return }
      beginTeardown(error: phase == .disconnecting ? pendingError : "findConnectFailed", alreadyDisconnected: true)
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
      guard central === c, p.identifier == id, phase != .done else { return }
      beginTeardown(error: phase == .disconnecting ? pendingError : "findConnectFailed", alreadyDisconnected: true)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
      guard peripheral === p, phase == .writing else { return }
      guard error == nil, let s = p.services?.first(where: { $0.uuid == Ble.store }) else {
        beginTeardown(error: "findUnsupported")
        return
      }
      p.discoverCharacteristics([Ble.find], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
      guard peripheral === p, phase == .writing else { return }
      guard error == nil, let ch = service.characteristics?.first(where: { $0.uuid == Ble.find }) else {
        beginTeardown(error: "findUnsupported")
        return
      }
      // Re-verify latest state byte & freshness right before writing FIND.
      if let err = validate() {
        beginTeardown(error: err)
        return
      }
      p.writeValue(Data([sec]), for: ch, type: .withResponse)
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
      guard peripheral === p, phase == .writing else { return }
      beginTeardown(error: error == nil ? nil : "findWriteFailed")
    }
  }

  private let clock: () -> Date
  private var seen: [UUID: Seen] = [:]  // on q
  private var peripherals: [UUID: CBPeripheral] = [:]  // on q
  private var sessions: [UUID: IdentifySession] = [:]  // on q: active per-UUID FIND sessions
  private var stopped = false  // on q
  private let q = DispatchQueue(label: "nearby", autoreleaseFrequency: .workItem)
  private var central: CBCentralManager?

  var hasScanCentral: Bool { q.sync { central != nil } }
  var hasActiveCentral: Bool { q.sync { central != nil || sessions.values.contains { $0.hasCentral } } }

  init(clock: @escaping () -> Date = Date.init) {
    self.clock = clock
    super.init()
    central = CBCentralManager(delegate: self, queue: q)
  }

  func centralManagerDidUpdateState(_ c: CBCentralManager) {
    guard central === c else { return }
    if c.state == .poweredOn && !stopped {
      c.scanForPeripherals(withServices: [Ble.store, BeanLink.service], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }
  }

  func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData a: [String: Any], rssi: NSNumber) {
    guard central === c, !stopped else { return }
    let now = clock()
    let old = seen[p.identifier]
    if (a[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.contains(BeanLink.service) == true {
      guard let m = (a[CBAdvertisementDataManufacturerDataKey] as? Data).map({ [UInt8]($0) }), let name = Bean.name(m) else { return }
      seen[p.identifier] = Seen(name: name, fullNameConfirmed: true, rssi: rssi.intValue == 127 ? old?.rssi ?? -100 : rssi.intValue,
                                state: 0, stateAt: nil, mv: -1, card: -1,
                                busy: a[CBAdvertisementDataIsConnectable] as? Bool == false, at: now, flags: Bean.flags(m))
      return
    }
    // the full name once seen is kept: a recorder busy with another phone seldom gets its scan response across
    let advertised = a[CBAdvertisementDataLocalNameKey] as? String
    let st = Ble.state(a)
    let confirmed = (Store.fullNameConfirmed(advertised, state: st) ? advertised : nil)
      ?? old.flatMap { $0.fullNameConfirmed ? $0.name : nil }
    guard let name = confirmed ?? Ble.name([advertised, p.name, old?.name]) else { return }
    // a non-connectable advertisement is a recorder connected to another phone, scan response or not
    let busy = (a[CBAdvertisementDataIsConnectable] as? Bool).map { !$0 } ?? old?.busy ?? false
    let mv = Ble.extra(a, 1), card = Ble.extra(a, 2)
    peripherals[p.identifier] = p
    // Keep stateAt tied strictly to the last valid non-negative state byte; frames without state never renew it.
    let nextState = st >= 0 ? st : old?.state ?? -1
    let nextStateAt = st >= 0 ? now : old?.stateAt
    seen[p.identifier] = Seen(name: name, fullNameConfirmed: confirmed != nil,
                              rssi: rssi.intValue == 127 ? old?.rssi ?? -100 : rssi.intValue,
                              state: nextState, stateAt: nextStateAt,
                              mv: mv >= 0 ? mv * 20 : old?.mv ?? -1, card: card >= 0 ? card : old?.card ?? -1,
                              busy: busy, at: now)
  }

  func unique(_ name: String, _ addr: String, clear: Bool = false) throws -> RecorderScan {
    try RecorderScan.unique(list(), name, addr, rotation: clear)
  }

  /// Validates the latest observed state byte and freshness (`stateAt` < 10 s) for `uuid` on `q`.
  /// Returns nil if eligible for unpaired FIND, or the error code ("findNotFound" / "permission_denied").
  private func validateUnpairedFind(_ uuid: UUID, explicitName: String?) -> String? {
    if stopped { return "cancelled" }
    let now = clock()
    let trimmed = explicitName?.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasExplicit = trimmed?.isEmpty == false
    if let trimmed, hasExplicit, Bean.isBean(trimmed) { return "permission_denied" }
    guard let entry = seen[uuid], now.timeIntervalSince(entry.at) < Self.findStateMaxAge else {
      return "findNotFound"
    }
    if Bean.isBean(entry.name) || !entry.name.hasPrefix("LR-") { return "permission_denied" }
    if hasExplicit && !trimmed!.hasPrefix("LR-") { return "permission_denied" }
    if entry.state >= 0 && (entry.state & (Ble.boundFlag | Ble.claimedFlag)) != 0 {
      return "permission_denied"
    }
    guard let stateAt = entry.stateAt, entry.state >= 0 else { return "permission_denied" }
    if now.timeIntervalSince(stateAt) >= Self.findStateMaxAge { return "findNotFound" }
    guard Ble.canUnpairedFind(name: entry.name, state: entry.state),
          !hasExplicit || Ble.canUnpairedFind(name: trimmed, state: entry.state) else {
      return "permission_denied"
    }
    return nil
  }

  private func cancelFind(_ id: UUID, token: UUID) {
    q.async { [weak self] in
      guard let self, let session = self.sessions[id], session.token == token else { return }
      session.cancel()
    }
  }

  /// Brief unencrypted GATT write to LR_FIND (7c3e0005) on an unbound nearby LR recorder, then disconnect cleanly.
  /// Serialized per peripheral UUID via `BleDeviceGate`; each round uses an isolated `IdentifySession` + `CBCentralManager`.
  func identify(_ address: String, seconds: Int, name: String? = nil, done: @escaping (String?) -> Void) {
    let t0 = Date()
    let sec = Ble.clampUnpairedFindSeconds(seconds)
    let explicitName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasExplicit = explicitName?.isEmpty == false
    let fail = { (code: String, target: String?) in
      let ms = max(0, Int(-t0.timeIntervalSinceNow * 1000))
      DispatchQueue.main.async { done(code) }
      Ble.logFind(path: "nearby", target: target, seconds: Int(sec), ms: ms, error: code)
    }
    // Fast-path validation on q before taking the per-UUID gate (never block q waiting on the gate).
    let preflight: (uuid: UUID?, target: String?, error: String?) = q.sync {
      let uuid = UUID(uuidString: address)
      let target = (hasExplicit ? explicitName : nil) ?? uuid.flatMap { seen[$0]?.name }
      guard !stopped else { return (nil, target, "cancelled") }
      guard let c = central, c.state == .poweredOn else { return (nil, target, "bluetoothOff") }
      if let explicitName, hasExplicit, Bean.isBean(explicitName) { return (nil, target, "permission_denied") }
      guard let uuid else { return (nil, target, "findNotFound") }
      if let err = validateUnpairedFind(uuid, explicitName: explicitName) { return (nil, target, err) }
      guard peripherals[uuid] != nil || !c.retrievePeripherals(withIdentifiers: [uuid]).isEmpty else {
        return (nil, target, "findNotFound")
      }
      return (uuid, target, nil)
    }
    if let err = preflight.error { return fail(err, preflight.target) }
    guard let uuid = preflight.uuid else { return fail("findNotFound", preflight.target) }

    Thread.detachNewThread { [weak self] in
      guard let owner = self else { return fail("cancelled", preflight.target) }
      // Serialize per UUID; cancel any prior FIND on the same UUID and wait until it truly disconnects.
      // Never proceed concurrently on timeout.
      guard let lease = BleDeviceGate.acquire(uuid, kind: .find, cancelFind: true) else {
        return fail("findTimeout", preflight.target)
      }
      owner.q.async { [weak owner] in
        guard let owner else { lease.release(); return fail("cancelled", preflight.target) }
        let target = (hasExplicit ? explicitName : nil) ?? owner.seen[uuid]?.name
        guard !owner.stopped else { lease.release(); return fail("cancelled", target) }
        guard owner.central?.state == .poweredOn else { lease.release(); return fail("bluetoothOff", target) }
        if let err = owner.validateUnpairedFind(uuid, explicitName: explicitName) {
          lease.release()
          return fail(err, target)
        }
        let fallbackName = owner.peripherals[uuid]?.name
        let token = UUID()
        let session = IdentifySession(
          token: token, id: uuid, sec: sec, target: target ?? fallbackName, t0: t0, q: owner.q, lease: lease,
          validate: { [weak owner] in
            guard let owner else { return "cancelled" }
            return owner.validateUnpairedFind(uuid, explicitName: explicitName)
          },
          done: done,
          onFinish: { [owner] in
            if owner.sessions[uuid]?.token == token { owner.sessions[uuid] = nil }
          }
        )
        owner.sessions[uuid] = session
        if lease.setCancelFind({ [weak owner] in owner?.cancelFind(uuid, token: token) }) {
          session.cancel()
        } else {
          session.start()
        }
      }
    }
  }

  func stop() {
    q.sync {
      stopped = true
      if central?.state == .poweredOn { central?.stopScan() }
      central?.delegate = nil
      central = nil
      peripherals.removeAll()
      // Each active IdentifySession owns its own CBCentralManager and tears down through .disconnecting
      // until didDisconnectPeripheral (or teardownTimeout), releasing its central and gate cleanly.
      for session in Array(sessions.values) {
        session.cancel()
      }
    }
  }

  /// Seen in the last 5 s, nearest first; "address" is the peripheral identifier. One that can be bound only once its
  /// full name is known (its scan response; pieces go up under it): within a second for one not busy with a phone.
  func list() -> [[String: Any]] {
    q.sync {
      let now = clock()
      return seen.filter { now.timeIntervalSince($0.value.at) < 5 }
        .sorted { $0.value.rssi > $1.value.rssi }
        .map { ["name": $0.value.name, "fullNameConfirmed": $0.value.fullNameConfirmed, "address": $0.key.uuidString, "rssi": $0.value.rssi, "state": $0.value.state, "mv": $0.value.mv,
                "card": $0.value.card, "busy": $0.value.busy, "flags": $0.value.flags] }
    }
  }
}

/// Each connection is authorized independently, including after CoreBluetooth restoration.
final class BleLink: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
  static let restoreId = "live-record.recorder"

  @Shared var state: [String: Any] = ["code": "scanning"]  // what the link does, as a code the app words (recorder_status.dart)
  @Shared var hw: [String: Any] = [:]
  @Shared var tag: String?             // the board's name as pieces carry it
  @Shared var files = 0                // pieces made
  @Shared var pausedUntil: Int64 = 0   // wall ms the recorder's pause ends (0: recording), as last known
  @Shared var syncNote: [String: Any]?  // the last catch-up, for the app's recorder page
  @Shared var syncDoneKb: Int64 = 0    // the catch-up under way: taken of total (0 of 0: none)
  @Shared var syncTotalKb: Int64 = 0
  @Shared var syncLiveKb: Int64 = 0    // of it, what LIVE still waits for: the file being recorded
  @Shared var repairCandidate: [String: Any]?  // foreground away probe hit: same-name unbound peripheral ready to re-pair
  /// The sync summary as a bean's (BeanSync.ledger(): the status's `sync`): the card's files lacking, in bytes; it
  /// records all the time
  var ledger: [String: Any] {
    BeanSync.ledger(now: 0, closed: 0, idle: 0, stuck: 0, watched: false, live: false, rate: nil, recording: true, wifi: false,
                    doneKb: syncDoneKb, totalKb: syncTotalKb, kbEta: (hw["backlog_eta_s"] as? Int).map(Int64.init))
  }
  @Shared private(set) var listening: Listen?  // the recorder's sound played on this phone too (Listen.swift)

  private let prefs = Recorder.defaults
  private let owner = Recorder.queue
  private let sender = Recorder.uploader
  private let targetName: String?
  private let chunks: URL, undated: URL, mirrors: URL
  private let sliceS: () -> Int
  private let report: (String, [String: Any]) -> Void
  private let q = DispatchQueue(label: "ble", autoreleaseFrequency: .workItem)  // CoreBluetooth's: its callbacks, and every call into it

  private func boundName() -> String? { targetName ?? prefs.string(forKey: "bleName") }
  private func boundEntry() -> BoundDeviceStore.Device? { boundName().flatMap { BoundDeviceStore.find(prefs, name: $0) } }
  private func boundId() -> String? {
    if let e = boundEntry(), !e.address.isEmpty { return e.address }
    return targetName == nil ? prefs.string(forKey: "bleId") : nil
  }
  private func isKicked() -> Bool {
    if let e = boundEntry() { return e.kicked }
    return targetName == nil ? prefs.bool(forKey: "bleKicked") : false
  }
  private var central: CBCentralManager?
  @Shared private var on = true
  @Shared private var peripheral: CBPeripheral?
  @Shared private var advertisement: Data? = nil
  @Shared private var conn: Conn?  // the connection a session belongs to (nil: none up)
  private let one = NSLock()       // one session at a time: an old one may still be finishing
  @Shared private var pairingFailed = false
  @Shared private var lastSeen: Int64?    // wall ms the link last went down
  @Shared private var staleNote: [String: Any]?  // iOS still has keys the recorder forgot: what the person has to do
  @Shared private var bluetoothOff = false  // as last logged
  @Shared private var waiting = false  // a reconnect request said in the device log, until the link is up again
  private var repairProbe = BleRepairProbe()  // on q
  private var repairForeground = false        // on q
  private var repairPeripheral: CBPeripheral? // on q
  private var repairStartWork: DispatchWorkItem?   // on q
  private var repairStopWork: DispatchWorkItem?    // on q
  private var repairExpireWork: DispatchWorkItem?  // on q

  @Shared private var permit: Ownership? = nil
  @Shared private var linkGate: BleDeviceGate.Lease? = nil
  @Shared private(set) var clearing = false
  private var restored: [CBPeripheral] = []
  private var checking = false
  private var trial: Inbox<Bool>?
  @Shared private var refusal: Error? = nil  // why the session ended before the commit
  private let auth = Inbox<Data>()
  private var disconnected = Inbox<Bool>()
  private var authTimeout: Double?
  func prepareDfu() -> Bool { authorized && permit?.prepareDfu() == true }
  var managedClear: Bool { permit?.managed == true }
  var authorized: Bool { permit?.active == true && !clearing && conn != nil }

  func trial(_ access: Ownership) throws {
    let result = Inbox<Bool>()
    trial = result; permit = access
    defer {
      let waitDisconnect: Bool = q.sync {
        guard central?.state == .poweredOn, let p = peripheral, p.state != .disconnected else { return false }
        central?.cancelPeripheralConnection(p)
        return true
      }
      if waitDisconnect { _ = disconnected.poll(Nearby.teardownTimeout) }
      stop()
    }
    q.sync { central = CBCentralManager(delegate: self, queue: q) }
    guard result.poll(240) == true else {  // a v2 recorder of another account may erase first
      // The recorder drops the link right after its refusal: let the session read what it said.
      if one.lock(before: Date(timeIntervalSinceNow: 2)) { one.unlock() }
      throw refusal ?? OwnershipError.denied
    }
  }

  private func prove(_ c: Conn, _ access: Ownership) throws -> Data {
    auth.clear()
    defer { authTimeout = nil }
    return try access.prove(send: { type, data, timeout in
      authTimeout = timeout
      try write(c, type == 0 ? Ble.ctrl : type == 5 ? Ble.secure : Ble.auth, [UInt8](data))
    }, receive: { timeout in
      guard let bytes = auth.poll(timeout) else { throw OwnershipError.denied }
      return bytes
    }, alive: { alive(c) })
  }

  private static func mono() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

  init(chunks: URL, undated: URL, mirrors: URL, sliceS: @escaping () -> Int, foreground: Bool = true, report: @escaping (String, [String: Any]) -> Void, deviceName: String? = nil) {
    self.chunks = chunks; self.undated = undated; self.mirrors = mirrors; self.sliceS = sliceS; self.repairForeground = foreground; self.report = report; self.targetName = deviceName
    super.init()
    tag = boundName().map(Ble.tag)  // for the end signal, connected or not
  }

  /// One connection. iOS hands back the same CBPeripheral after a drop, so a session tells its own connection from the
  /// next one by this.
  private final class Conn {
    let sessionId = UUID().uuidString
    let p: CBPeripheral
    init(_ p: CBPeripheral) { self.p = p }
  }

  private func begin(_ p: CBPeripheral) {
    // its session runs already: iOS connected while the app was not running, the restored link started one at
    // poweredOn and iOS still says didConnect (10-09, 10-15: services read twice)
    if conn?.p === p { return }
    clearRepairProbe(connected: true)
    let c = Conn(p)
    conn = c
    Thread.detachNewThread { self.session(c) }
  }

  /// With a restore identifier: iOS keeps the connection (or the request for one) when it ends the app and relaunches
  /// it in the background for the recorder (AppDelegate starts the link again, centralManager(_:willRestoreState:)).
  func start() {
    Ownership.migrate(prefs)
    let rid = targetName.map { "\(BleLink.restoreId).\(Ble.tag($0))" } ?? BleLink.restoreId
    q.sync { central = CBCentralManager(delegate: self, queue: q, options: [CBCentralManagerOptionRestoreIdentifierKey: rid]) }
  }

  func stop() {
    on = false
    try? listen(false)
    q.sync {
      clearRepairProbe(connected: false)
      conn = nil
      abort()
      if central?.state == .poweredOn {
        central?.stopScan()
        if let p = peripheral { central?.cancelPeripheralConnection(p) }
      }
      peripheral = nil
      central?.delegate = nil
      central = nil
      linkGate?.release(); linkGate = nil
    }
    if trial == nil { permit?.close() }
  }

  /// App entered or left foreground: stops any active away probe immediately when backgrounded.
  func setForeground(_ fg: Bool) {
    q.async { [self] in
      repairForeground = fg
      syncRepairProbe()
    }
  }

  /// Explicit user tap on "Re-pair": switches `bleId` to the discovered same-name unbound peripheral and starts
  /// system pairing in place, preserving `bleName`, `Mirror` directory, and upload queue.
  func repair(id: String, name: String) -> String? {
    q.sync {
      guard on, let c = central else { return "notStarted" }
      guard c.state == .poweredOn else { return "bluetoothOff" }
      if conn != nil || peripheral?.state == .connected {
        clearRepairProbe(connected: true)
        return nil
      }
      let bound = boundName()
      let oldId = boundId()
      let isAway = state["code"] as? String == "away"
      guard let nextId = BleRepairProbe.validSwitch(boundName: bound, expectedName: name, currentId: oldId,
                                                    targetId: id, candidate: repairProbe.candidate,
                                                    foreground: repairForeground, away: isAway),
            let uuid = UUID(uuidString: nextId) else {
        return "repairNotFound"
      }
      let cached = repairPeripheral?.identifier == uuid ? repairPeripheral : nil
      guard let target = cached ?? c.retrievePeripherals(withIdentifiers: [uuid]).first else {
        clearRepairProbe(connected: false)
        return "repairNotFound"
      }
      guard target.identifier == uuid else { return "repairNotFound" }
      clearRepairProbe(connected: false)
      authorize(target, repair: true)
      return nil
    }
  }

  private var hasBoundDeviceForRepair: Bool {
    guard on, central?.state == .poweredOn, conn == nil, peripheral?.state != .connected, staleNote == nil else { return false }
    guard !isKicked() else { return false }
    guard let bound = boundEntry()?.name, Store.fullName(bound) else { return false }
    guard let id = boundId(), !id.isEmpty else { return false }
    return true
  }

  private func stopRepairTimers() {
    repairStartWork?.cancel(); repairStartWork = nil
    repairStopWork?.cancel(); repairStopWork = nil
    repairExpireWork?.cancel(); repairExpireWork = nil
  }

  private func scheduleRepairExpiry(after delay: TimeInterval) {
    repairExpireWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.repairExpireWork = nil
      self.syncRepairProbe()
    }
    repairExpireWork = work
    q.asyncAfter(deadline: .now() + max(0.1, delay), execute: work)
  }

  /// Synchronously stops any active repair probe scan and clears candidate/timers on `q` without disturbing a live
  /// connection (used by native `unbind` before `forgetAll`).
  func cancelRepairProbe() {
    q.sync { clearRepairProbe(connected: false) }
  }

  private var awayState: [String: Any] { ["code": "away", "lastSeen": lastSeen ?? NSNull()] }

  private var isAwayOrMissingRecovery: Bool {
    let code = state["code"] as? String
    return code == "away" || (repairProbe.missingPeripheral && code == "scanning")
  }

  private func startRepairScan(_ duration: TimeInterval, now: TimeInterval) {
    repairStartWork?.cancel(); repairStartWork = nil
    repairStopWork?.cancel()
    guard let c = central, c.state == .poweredOn else {
      _ = repairProbe.finishScan(now: now)
      return
    }
    Ble.log("repair probe scan start (\(Int(duration)) s)")
    c.scanForPeripherals(withServices: [Ble.store], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    let stop = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.repairStopWork = nil
      self.finishRepairScan()
    }
    repairStopWork = stop
    q.asyncAfter(deadline: .now() + duration, execute: stop)
  }

  private func syncRepairProbe() {
    let now = Self.mono()
    let action = repairProbe.update(foreground: repairForeground,
                                    away: isAwayOrMissingRecovery,
                                    hasBoundDevice: hasBoundDeviceForRepair,
                                    now: now)
    if repairProbe.candidate == nil && (repairCandidate != nil || repairPeripheral != nil || repairExpireWork != nil) {
      repairCandidate = nil
      repairPeripheral = nil
      repairExpireWork?.cancel()
      repairExpireWork = nil
    }
    switch action {
    case .none:
      if !repairProbe.scanning {
        repairStartWork?.cancel()
        repairStartWork = nil
      }
    case .scheduleStart(let delay):
      repairStartWork?.cancel()
      let work = DispatchWorkItem { [weak self] in
        guard let self else { return }
        self.repairStartWork = nil
        self.syncRepairProbe()
      }
      repairStartWork = work
      q.asyncAfter(deadline: .now() + max(0.05, delay), execute: work)
    case .startScan(let duration):
      startRepairScan(duration, now: now)
    case .stopScan:
      repairStartWork?.cancel(); repairStartWork = nil
      repairStopWork?.cancel(); repairStopWork = nil
      if central?.state == .poweredOn { central?.stopScan() }
      if repairProbe.missingPeripheral && state["code"] as? String == "scanning" {
        state = awayState
      }
      Ble.log("repair probe scan stop")
    }
  }

  private func finishRepairScan() {
    let now = Self.mono()
    if repairProbe.finishScan(now: now) == .stopScan {
      if central?.state == .poweredOn { central?.stopScan() }
      Ble.log("repair probe scan end")
    }
    if repairProbe.missingPeripheral && state["code"] as? String == "scanning" {
      state = awayState
    }
    syncRepairProbe()
  }

  private func clearRepairProbe(connected: Bool) {
    stopRepairTimers()
    let wasScanning = repairProbe.scanning
    if connected {
      repairProbe.onConnected()
    } else {
      _ = repairProbe.update(foreground: repairForeground, away: false, hasBoundDevice: false, now: Self.mono())
    }
    if wasScanning && central?.state == .poweredOn { central?.stopScan() }
    repairCandidate = nil
    repairPeripheral = nil
  }

  // on q from here to the session

  func centralManagerDidUpdateState(_ c: CBCentralManager) {
    Ble.log("central state \(c.state.rawValue)")
    switch c.state {
    case .poweredOn:
      if bluetoothOff { bluetoothOff = false; DeviceLog.app(DeviceLog.mine(), "bluetooth", "手机蓝牙开了", fields: ["on": true]) }
      for p in restored { p.delegate = nil; c.cancelPeripheralConnection(p) }
      restored = []
      if let trial {
        guard let a = permit, let id = UUID(uuidString: a.address),
              let p = c.retrievePeripherals(withIdentifiers: [id]).first else { trial.put(false); return }
        connect(p, auto: false)
      } else { find() }
    case .poweredOff, .resetting:  // the link goes without a callback: said here
      if !bluetoothOff {
        bluetoothOff = true
        DeviceLog.app(DeviceLog.mine(), "bluetooth", "手机蓝牙关了" + (conn != nil ? "，连接随之断开" : ""), level: "warn", fields: ["on": false])
      }
      clearRepairProbe(connected: false)
      permit?.close()
      conn = nil
      abort()
      peripheral = nil
      linkGate?.release(); linkGate = nil
      state = ["code": "bluetoothOff"]
    case .unauthorized:
      clearRepairProbe(connected: false)
      state = ["code": "noPermission"]
    default: break
    }
  }

  /// The app relaunched in the background for the recorder: what iOS kept for it. The launch's options never said so
  /// (no .bluetoothCentrals in 13 background launches).
  func centralManager(_ c: CBCentralManager, willRestoreState dict: [String: Any]) {
    restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
    for p in restored { p.delegate = nil }
  }

  /// The bound recorder by its identifier; scanning for it only when iOS does not know that one (anymore).
  private func find() {
    guard on, let c = central else { return }
    guard let bound = boundEntry()?.name else { state = ["code": "unbound"]; return }
    if isKicked() { state = ["code": "kicked"]; return }
    if let storedId = boundId(), !storedId.isEmpty {
      if let id = UUID(uuidString: storedId), let p = c.retrievePeripherals(withIdentifiers: [id]).first {
        return authorize(p)
      }
      // Stored bleId missed iOS's peripheral cache: run bounded recovery (reconnect original UUID if seen, or surface
      // a same-name unbound candidate for one-tap re-pair without silently overwriting bleId; fall back to away).
      let now = Self.mono()
      let action = repairProbe.beginMissingPeripheralLookup(foreground: repairForeground,
                                                            hasBoundDevice: hasBoundDeviceForRepair,
                                                            now: now)
      switch action {
      case .startScan(let duration):
        state = ["code": "scanning", "name": bound]
        Ble.log("bounded recovery scan for \(bound) (cached \(storedId) missing)")
        startRepairScan(duration, now: now)
      default:
        state = awayState
        syncRepairProbe()
      }
      return
    }
    state = ["code": "scanning", "name": bound]
    Ble.log("scanning for \(bound)")
    c.scanForPeripherals(withServices: [Ble.store])
  }

  func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData a: [String: Any], rssi: NSNumber) {
    if repairProbe.scanning {
      let advertised = a[CBAdvertisementDataLocalNameKey] as? String
      let st = Ble.state(a)
      let connectable = a[CBAdvertisementDataIsConnectable] as? Bool
      let bound = boundName()
      let currentId = boundId()
      let rssiVal = rssi.intValue == 127 ? -100 : rssi.intValue
      switch repairProbe.handleDiscover(boundName: bound, currentId: currentId,
                                        discoveredId: p.identifier.uuidString,
                                        advertisedName: advertised, state: st,
                                        connectable: connectable, rssi: rssiVal,
                                        allowOriginalReconnect: peripheral == nil,
                                        now: Self.mono()) {
      case .ignore:
        break
      case .reconnectOriginal(let id):
        stopRepairTimers()
        c.stopScan()
        advertisement = a[CBAdvertisementDataManufacturerDataKey] as? Data
        Ble.log("recovery scan found original \(id) rssi=\(rssiVal)")
        authorize(p)
      case .candidate(let cand):
        stopRepairTimers()
        c.stopScan()
        if state["code"] as? String == "scanning" { state = awayState }
        repairPeripheral = p
        repairCandidate = ["name": cand.name, "id": cand.id, "rssi": cand.rssi]
        Ble.log("repair candidate \(cand.id) \(cand.name) state=\(st) rssi=\(cand.rssi)")
        DeviceLog.app(Ble.tag(cand.name), "repair_found", "发现同名未绑定录音设备，可一键重新配对",
                      fields: ["from": currentId ?? NSNull(), "to": cand.id, "state": st, "rssi": cand.rssi])
        scheduleRepairExpiry(after: repairProbe.candidateTtl)
      }
      return
    }
    // Never silently overwrite an already stored bleId from a late buffered repair-scan callback.
    if let storedId = boundId(), !storedId.isEmpty { return }
    let name = Ble.name([a[CBAdvertisementDataLocalNameKey] as? String, p.name])
    // in the background iOS asks for no scan responses: a full name never comes (binding saves the identifier for that)
    guard let bound = boundEntry()?.name, name == bound else {
      return Ble.log("scan: \(name ?? "-") (advertised \(a[CBAdvertisementDataLocalNameKey] as? String ?? "no name")) \(p.identifier)")
    }
    if a[CBAdvertisementDataIsConnectable] as? Bool == false { state = ["code": "elsewhere", "name": bound]; return }
    advertisement = a[CBAdvertisementDataManufacturerDataKey] as? Data
    c.stopScan()
    Ble.log("found \(p.identifier) \(bound) rssi=\(rssi)")
    authorize(p)
  }

  private func authorize(_ p: CBPeripheral, repair: Bool = false) {
    guard on, !checking, conn == nil, !clearing, let name = boundEntry()?.name else { return }
    checking = true
    Thread.detachNewThread { [self] in
      var matched = false
      do {
        let flags = try Ownership.scan(name, p.identifier.uuidString).flags
        try requireOwnership(repair ? flags >= 0 && flags & 1 == 0 : flags < 0 || flags & 1 != 0)
        matched = true
        let a = try Ownership(prefs, name, p.identifier.uuidString, flags, explicit: repair)
        try a.open()
        guard let gate = BleDeviceGate.acquire(p.identifier, kind: .link, cancelFind: true) else {
          a.close()
          throw OwnershipError.denied
        }
        q.async { [self] in
          checking = false
          guard on, a.valid, BoundDeviceStore.contains(prefs, name: name), !isKicked(),
                repair ? repairForeground : boundId() == a.address else {
            gate.release()
            a.close()
            return
          }
          linkGate?.release()
          linkGate = gate
          permit = a
          connect(p, auto: false)
        }
      } catch {
        q.async { [self, matched] in
          checking = false
          guard on, conn == nil else { return }
          peripheral = nil
          state = matched ? ["code": "linkError", "detail": deniedCode(error)] : awayState
          syncRepairProbe()
          if !repair { q.asyncAfter(deadline: .now() + 20) { [self] in
            if on && peripheral == nil && conn == nil && !repairProbe.scanning && repairCandidate == nil { find() }
          } }
        }
      }
    }
  }

  private func watch(_ p: CBPeripheral, _ a: Ownership) {
    guard on, peripheral === p, permit === a else { return }
    if !a.valid || (a.committed && trial == nil && !a.active) { central?.cancelPeripheralConnection(p); return }
    q.asyncAfter(deadline: .now() + 1) { [weak self] in self?.watch(p, a) }
  }

  private func connect(_ p: CBPeripheral, auto: Bool) {
    guard on, let c = central, c.state == .poweredOn,
          let access = permit, access.valid && access.address == p.identifier.uuidString else {
      linkGate?.release(); linkGate = nil
      return
    }
    disconnected = Inbox<Bool>()
    let away: [String: Any] = ["code": "away", "lastSeen": lastSeen ?? NSNull()]
    state = staleNote ?? (auto ? away : ["code": "connecting"])
    p.delegate = self
    peripheral = p
    c.connect(p)
    watch(p, access)
    syncRepairProbe()
    // the request waits for the recorder as long as it takes: after a while, say where it is
    if !auto {
      q.asyncAfter(deadline: .now() + 10) {
        if self.peripheral === p && p.state == .connecting && self.staleNote == nil {
          self.state = away
          self.syncRepairProbe()
        }
      }
    }
  }

  func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
    Ble.log("connected")
    guard p === peripheral, permit?.valid == true else {
      p.delegate = nil
      c.cancelPeripheralConnection(p)
      return
    }
    clearRepairProbe(connected: true)
    begin(p)
  }

  func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) { gone(p, error) }

  func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) { gone(p, error) }

  private func gone(_ p: CBPeripheral, _ error: Error?) {
    Ble.log("disconnected: \(error.map { "\($0)" } ?? "-")")
    guard p === peripheral else { return }  // an old link, already given up
    disconnected.put(true)
    if clearing {
      linkGate?.release(); linkGate = nil
      // Wake waiters behind any already delivered receipt. Keep the permit until commit.
      auth.put(Data()); ctrl.put([]); abort()
      return
    }
    if let trial {
      trial.put(false)
      auth.put(Data()); abort(); return
    }
    linkGate?.release(); linkGate = nil
    permit?.close()
    auth.put(Data())
    conn = nil  // its session ends at its next step
    abort()
    DeviceLog.disconnected(tag ?? p.identifier.uuidString, error?.localizedDescription, owner: prefs)
    lastSeen = Recorder.now()
    if BleLink.stale(error) { forgotten(p) }
    // a pairing that did not finish (a dialog left alone) waits a little; unbound or kicked: no reconnecting
    let wait = pairingFailed ? 30.0 : 0
    pairingFailed = false
    q.asyncAfter(deadline: .now() + wait) {
      if self.on && self.peripheral === p && self.boundEntry() != nil && !self.isKicked() {
        if !self.waiting {  // once an outage: the request stays until the recorder is back, the app ended or not
          self.waiting = true
          DeviceLog.app(self.tag ?? p.identifier.uuidString, "waiting", "在等录音设备：连接请求已交给 iOS，录音设备一回到附近就连上")
        }
        self.peripheral = nil
        self.authorize(p)
      }
    }
  }

  /// iOS's keys for a recorder that no longer has its own: "peer removed pairing information".
  private static func stale(_ e: Error?) -> Bool { (e as? CBError)?.code == .peerRemovedPairingInformation }

  /// The recorder forgot this phone while iOS kept its keys. Not adding it: kicked. Adding it: iOS must forget it too
  /// (no API for that) before it pairs again; asked of the person, tried again every 30 s (gone()).
  private func forgotten(_ p: CBPeripheral) {
    clearRepairProbe(connected: false)
    if permit?.explicit != true { return kicked(p, "peer removed pairing information") }
    staleNote = ["code": "stalePairing", "name": boundName() ?? NSNull()]
    state = staleNote!
    pairingFailed = true
  }

  /// The recorder no longer knows this phone: no pairing behind the person's back, no reconnecting. Must run on q.
  private func kicked(_ p: CBPeripheral, _ why: String) {
    Ble.log("kicked: \(why)")
    clearRepairProbe(connected: false)
    if let n = boundName() {
      BoundDeviceStore.update(prefs, name: n) { $0.kicked = true }
    } else {
      prefs.set(true, forKey: "bleKicked")
    }
    DeviceLog.app(tag ?? p.identifier.uuidString, "kicked", "配对已失效（设备可能被重置或被其他手机绑定：\(why)），不再自动重连", level: "error")
    state = ["code": "kicked"]
    central?.cancelPeripheralConnection(p)
  }

  //
  // One GATT operation at a time: the session thread starts one on q and waits for its callback
  //
  private struct Gone: Error {}
  private struct Fail: Error, CustomStringConvertible { let description: String }
  private final class Op { let sem = DispatchSemaphore(value: 0); var result: Result<Data, Error> = .failure(Gone()) }
  @Shared private var pending: Op?
  private let ctrl = Inbox<[UInt8]>(), data = Inbox<[UInt8]>(), live = Inbox<[UInt8]>()
  private let jobs = Inbox<(Conn, Mirror) throws -> Void>()  // what the app asks of the connected board

  private func abort() { if let o = pending { pending = nil; o.result = .failure(Gone()); o.sem.signal() } }

  private func done(_ error: Error?, _ value: Data = Data()) {
    guard let o = pending else { return }
    pending = nil
    o.result = error.map { .failure($0) } ?? .success(value)
    o.sem.signal()
  }

  private func op(_ c: Conn, _ what: String, timeout: TimeInterval = 15, _ start: @escaping () -> Void) throws -> Data {
    guard alive(c), let access = permit, access.valid else { throw Gone() }
    let o = Op()
    pending = o
    q.async { [self] in
      guard alive(c), access.valid, pending === o, !access.committed || trial != nil || access.active
      else { abort(); return }
      start()
    }
    guard o.sem.wait(timeout: .now() + (authTimeout ?? timeout)) == .success else {
      q.sync { if pending === o { pending = nil } }  // a late callback must not complete the next operation
      throw Fail(description: "\(what) timed out")
    }
    return try o.result.get()
  }

  private func chr(_ c: Conn, _ s: CBUUID, _ u: CBUUID) throws -> CBCharacteristic {
    guard let ch = q.sync(execute: { c.p.services?.first { $0.uuid == s }?.characteristics?.first { $0.uuid == u } }) else {
      throw Fail(description: "no \(u) on the device")
    }
    return ch
  }

  private func read(_ c: Conn, _ s: CBUUID, _ u: CBUUID, timeout: TimeInterval = 15) throws -> [UInt8] {
    let ch = try chr(c, s, u)
    return [UInt8](try op(c, "read \(u)", timeout: timeout) { c.p.readValue(for: ch) })
  }

  private func write(_ c: Conn, _ u: CBUUID, _ v: [UInt8], until: DispatchTime? = nil) throws {
    let ch = try chr(c, Ble.store, u)
    _ = try op(c, "write \(u)") { [self] in
      if let until, DispatchTime.now() >= until || !alive(c) { done(Gone()); return }
      c.p.writeValue(Data(v), for: ch, type: .withResponse)
    }
  }

  /// Already on: a connection iOS kept for the app while it was not running (state restoration).
  private func subscribe(_ c: Conn, _ u: CBUUID) throws {
    let ch = try chr(c, Ble.store, u)
    if q.sync(execute: { ch.isNotifying }) { return }
    _ = try op(c, "subscribe \(u)") { c.p.setNotifyValue(true, for: ch) }
  }

  func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) { if conn?.p === p { done(error) } }

  func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) { if conn?.p === p { done(error) } }

  func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) { if conn?.p === p { done(error) } }

  func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) { if conn?.p === p { done(error) } }

  func peripheral(_ p: CBPeripheral, didReadRSSI rssi: NSNumber, error: Error?) { done(error, Data([UInt8(bitPattern: rssi.int8Value)])) }

  /// Notifications (LIVE, CTRL, DATA) and read responses (the rest) come here alike, in the order they arrived.
  func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
    guard conn?.p === p, permit?.valid == true else { return }
    let v = c.value ?? Data()
    if c.uuid == Ble.auth { auth.put(error == nil ? v : Data()); return }
    if c.uuid == Ble.secure { return }
    if [Ble.live, Ble.data, Ble.ctrl].contains(c.uuid) && !authorized && !(clearing && c.uuid == Ble.ctrl) { return }
    switch c.uuid {
    case Ble.live:
      let b = [UInt8](v)
      live.put(b)
      listening?.feed(b)
    case Ble.ctrl:
      if let code = v.first, (0xB0...0xFF).contains(code) {
        if commandBusy && conn?.p === p { extensions.put([UInt8](v)) }
      } else if !v.isEmpty { ctrl.put([UInt8](v)) }
    case Ble.data: data.put([UInt8](v))
    default: done(error, v)
    }
  }

  /// Runs one step of a session, shown on the app's status bar (`code`) and logged (`what`) with how long it took.
  private func step<T>(_ code: String, _ what: String, _ block: () throws -> T) rethrows -> T {
    state = ["code": code]
    let t0 = Date()
    defer { let ms = Int(-t0.timeIntervalSinceNow * 1000); Ble.log("\(code): \(ms) ms"); DeviceLog.step(what, ms) }
    return try block()
  }

  private func alive(_ c: Conn) -> Bool { on && conn === c }

  private func session(_ p: Conn) {
    one.lock()
    defer { syncDoneKb = 0; syncTotalKb = 0; syncLiveKb = 0; one.unlock() }  // no link, no catch-up under way
    guard alive(p) else { return }
    DeviceLog.connecting()
    guard let access = permit, access.valid else { return }
    defer { trial?.put(false) }
    let name = access.name, adding = access.explicit
    do {
      try step("services", "读取设备服务") {
        _ = try op(p, "services") { p.p.discoverServices([Ble.store, Ble.bas, Ble.dis, Ble.smp]) }
        for s in q.sync(execute: { p.p.services ?? [] }) { _ = try op(p, "characteristics") { p.p.discoverCharacteristics(nil, for: s) } }
      }
      guard let chars = q.sync(execute: { p.p.services?.first { $0.uuid == Ble.store }?.characteristics })
      else { throw OwnershipError.denied }
      let a = chars.first { $0.uuid == Ble.auth }, b = chars.first { $0.uuid == Ble.secure }
      try access.discover(a != nil, b != nil)
      if access.managed {
        try requireOwnership(a?.properties.contains([.indicate, .write]) == true && b?.properties.contains(.write) == true)
        try subscribe(p, Ble.auth)
        pairingFailed = true  // set first: a refusal ends with the recorder dropping the link (gone())
        try step(adding ? "pairingDialog" : "encrypting", "验证账号并建立加密连接") {
          let result = try prove(p, access), outcome = Int(result[1])
          try access.commit(result)
          let what = ["录音设备认出了这个账号", "录音设备已归这个账号", "录音设备重新配对，原有录音都在", "录音设备换到这个账号，旧录音已清除"]
          DeviceLog.app(Ble.tag(name), "tenant_auth", what[outcome], fields: ["outcome": outcome])
        }
        staleNote = nil
        pairingFailed = false
        if !access.committed { trial?.put(true); return }
      } else {
        // the first encrypted read: iOS pairs here if it has no keys for the recorder (its dialog: up to the recorder's
        // 30 s for an unencrypted link); a recorder that no longer knows this phone fails it
        pairingFailed = adding  // set first: a pairing left alone ends with the recorder dropping the link (gone())
        do {
          _ = try step(adding ? "pairingDialog" : "encrypting", adding ? "正在配对：在弹出的对话框里点「配对」" : "正在建立加密连接") { try read(p, Ble.store, Ble.time, timeout: 40) }
          staleNote = nil
          pairingFailed = false
        } catch {
          Ble.log("first read: \(error)")
          if BleLink.stale(error) {
            return q.async {
              guard self.alive(p) else { return }
              self.forgotten(p.p)
              self.central?.cancelPeripheralConnection(p.p)
            }
          }
          if !adding, let e = error as? CBATTError, [.insufficientAuthentication, .insufficientEncryption].contains(e.code) {
            return q.async {
              guard self.alive(p) else { return }
              self.kicked(p.p, "\(error)")  // no keys any more, and the person did not pair again in iOS's dialog
            }
          }
          if adding {
            q.sync { if self.alive(p) { self.state = ["code": "pairingFailed"] } }
          }
          throw error
        }
        try access.commit()
      }
      try requireOwnership(alive(p) && access.valid)
      if let trial {
        trial.put(true)
        return
      }
      try access.select()
      // for its next update (Recorder's "recorder" and "dfu"): MCUboot's recorders have SMP in place of the legacy DFU service
      let detectedOta = (try? chr(p, Ble.smp, Ble.smpChr)) == nil ? Dfu.legacy : Dfu.smp
      BoundDeviceStore.update(prefs, name: name) { $0.otaTransport = detectedOta }
      tag = Ble.tag(name)
      jobs.clear(); live.clear(); ctrl.clear(); data.clear()
      syncDoneKb = 0; syncTotalKb = 0; syncLiveKb = 0
      try subscribe(p, Ble.ctrl)  // replies to LIST/READ/DELETE/FORMAT
      try subscribe(p, Ble.data)
      try subscribe(p, Ble.live)  // before LIST: nothing the stream adds after it is missed
      var synced = try step("clock", "给设备对时") { try sync(p) }
      let st = try step("status", "读取设备状态") { try status(p, name, fresh: true) }
      Ble.log("status: boot \(st.boot) frame \(st.frame) mtu \(q.sync { p.p.maximumWriteValueLength(for: .withoutResponse) } + 3) \(hw)")
      let m = Mirror(mirrors.appendingPathComponent(Ble.tag(name)).appendingPathComponent(access.generation))
      if try m.reused(boot: Int64(st.boot), frame: st.frame, at: st.at, out: chunks, undated: undated, tag: Ble.tag(name)) {
        Ble.log("boot \(st.boot) was counted before: the mirror's files and 'T' records of it dropped")
        DeviceLog.app(Ble.tag(name), "boot_reused", "开机号 \(st.boot) 以前用过：手机上这个开机号的旧 TIME 记录和文件状态作废，卡上的文件从头再取",
                      level: "warn", fields: ["boot": st.boot, "frame": st.frame])
      }
      boot = st.boot
      open = -1; liveFloor = -1; ahead = -1; reading = nil; needList = true; listFull = false; liveRead = true; stalls = [:]
      holeAt = -1; refollow = false; abandoned = -1; liveGaps = 0; settleUntil = Date(timeIntervalSinceNow: 3)
      caught = 0; caughtSince = nil
      cover = nil; coverAt = .distantPast  // asked anew: the recorder may be another one now (a re-bind)
      state = ["code": "joining"]
      var live0 = false  // LIVE taken since the file it goes on in was caught up
      var lastStatus = Date(), lastPieces = Date.distantPast, lastCharge = Date(), lastAck = Date.distantPast
      // caught up with the live file (and the one before it): the mirror has it all up to its end. No endRead: the board
      // takes an ACK alongside a READ. Every 5 s, and before what may hold this loop up past the board's 8 s (an endRead,
      // the minute's status, LOG and DELETEs, a job)
      func ack() throws {
        guard acks && !liveRead && open >= 0 else { return }
        try write(p, Ble.ctrl, Store.ack(open, m.have(open)))
        lastAck = Date()
      }
      // One loop for the link: LIVE as it comes, and one READ at a time alongside it for what the mirror lacks
      // (nextRead). LIVE waits only while the file it goes on in is READ (at connect, after a hole, at a new file):
      // a backlog of days no longer holds back what is said now
      while alive(p) && !clearing {
        try requireOwnership(access.active)
        // a pool per pass: this thread lives as long as the link, and what Foundation autoreleases here (each pieces()'s
        // read of the live file) would stay until it ends: 3.4 GB and killed by iOS within hours on 10-06
        try autoreleasepool {
          if refollow {  // a hole in the live file no card can fill: LIVE goes on in a new file, dated at once
            refollow = false
            try follow(p)
            synced = try sync(p)
          }
          var took = false
          if !liveRead {
            var pk = live.poll(reading == nil ? 1 : 0)  // nothing to READ: wait for LIVE here
            guard alive(p) else { return }
            while let x = pk {
              took = true
              if try takeLive(p, m, x) { break }
              pk = live.poll(0)
            }
          }
          if reading != nil { took = try takeData(p, m) || took }
          if !live0 && !liveRead {  // the live file caught up: LIVE from here on
            live0 = true
            readLog(p)
            DeviceLog.connected(Ble.tag(name))
            waiting = false
            state = ["code": "connected"]
          }
          if reading == nil { try nextRead(p, m) }
          if -lastAck.timeIntervalSinceNow >= Store.ackEvery { try ack() }
          if -lastPieces.timeIntervalSinceNow >= 0.5 { try pieces(m); lastPieces = Date() }
          if Recorder.now() - synced > Ble.timeEveryMs { try ack(); try endRead(p, m); synced = try sync(p) }
          var changed = false  // plugged or unplugged, or card state changed
          // not while a READ is in flight: the backlog's DATA keeps the link; the minute's status reads it then
          if reading == nil && -lastCharge.timeIntervalSinceNow >= Ble.chargeEvery {
            lastCharge = Date()
            let t = try read(p, Ble.store, Ble.time)
            changed = Ble.charge(t) != hw["charge"] as? String || Ble.store(t) != hw["store"] as? Int
          }
          if changed || -lastStatus.timeIntervalSinceNow > 60 {
            try ack()
            _ = try status(p, name)
            if live0 {
              try ack()
              try endRead(p, m)
              try ack()
              readLog(p)
              try clean(p, m, ack)
            }
            try unhold(m)
            lastStatus = Date()
            Ble.log("status: battery \(hw["battery"] ?? "-")% card \(hw["store"] ?? "-") free \(hw["free_kb"] ?? "-") KB")
          }
          if let job = jobs.poll() { try ack(); try endRead(p, m); try job(p, m) }
          if !took && reading != nil { Thread.sleep(forTimeInterval: 0.01) }  // a READ's DATA on its way
        }
      }
    } catch is Gone {
    } catch {
      if !access.committed {
        refusal = error
        q.sync {
          // The recorder drops the link right after its refusal: gone() may have been here first. What it said still
          // counts for the bound recorder.
          if trial == nil, on, conn === p || peripheral === p.p
              || (conn == nil && BoundDeviceStore.contains(prefs, name: name, address: access.address)) {
            if case .rejected(8, _)? = error as? TenantAuthError {
              return kicked(p.p, "belongs to another account")  // asking again changes nothing
            }
            if access.offline && BleLink.stale(error) {
              forgotten(p.p)
              central?.cancelPeripheralConnection(p.p)
              return
            }
          }
          guard alive(p) else { return }
          state = ["code": "linkError", "detail": deniedCode(error)]
          central?.cancelPeripheralConnection(p.p)
        }
        return
      }
      Ble.log("session: \(error)")
      q.async {
        guard self.alive(p) else { return }
        if self.state["code"] as? String != "pairingFailed" { self.state = ["code": "linkError", "detail": "\(error)"] }
        self.central?.cancelPeripheralConnection(p.p)
      }
    }
  }

  /// The phone's clock into the stream: the board puts a 'T' record (this frame was at this time) where it is.
  private func sync(_ p: Conn) throws -> Int64 {
    let now = Recorder.now()
    try write(p, Ble.time, Store.le(UInt64(now)))
    return now
  }

  private struct Status { let boot: Int, frame: Int64, store: Int, at: Int64 }  // at: the phone's clock as it was read

  /// The board's state, kept for the app's page and sent to the server under the board's name. Its model and revision
  /// are read again on each connection (`fresh`): a board flashed over USB meanwhile came back on another one, and the
  /// page offered it the update it already ran.
  private func status(_ p: Conn, _ name: String, fresh: Bool = false) throws -> Status {
    let t = try read(p, Ble.store, Ble.time)
    guard t.count >= 16 else { throw Fail(description: "status of \(t.count) bytes") }
    let s = Status(boot: Int(Store.le(t, 0, 2)), frame: Ble.u32(t, 2), store: Ble.store(t), at: Recorder.now())
    noCard = s.store < 0 && Ble.u32(t, 12) == 0
    acks = Store.acks(t)
    let left = syncTotalKb - syncDoneKb, rate = caughtSince.map { Double(caught) / max(1, -$0.timeIntervalSinceNow) } ?? 0
    let dbm = try rssi(p)
    var h: [String: Any] = ["name": name, "store": s.store, "free_kb": Ble.u32(t, 8), "total_kb": Ble.u32(t, 12),
                            // a backlog read in the background: what is left, and when it is done at this pace
                            "backlog_kb": left, "backlog_eta_s": rate > 0 && left > 0 ? Int(Double(left * 1024) / rate) : NSNull(),
                            // optional: macOS cannot publish 180F, so the Mac's fake recorder (app/ios/e2e) has none
                            "battery": (try? read(p, Ble.bas, Ble.battery))?.first.map { Int($0) } ?? NSNull(),
                            "live_gaps": liveGaps,  // holes in LIVE the card could not fill this session (follow())
                            "rssi": dbm ?? NSNull(),
                            "charge": Ble.charge(t) ?? NSNull(), "card": Ble.card(t) ?? NSNull(),
                            // the card's size as it answered, file system or not: formatCard's code
                            "card_kb": t.count > 52 ? Ble.u32(t, 49) : NSNull(), "mic_gain_db": Store.micGainDb(t) ?? NSNull(),
                            "mv": Ble.batteryMv(t) ?? NSNull(), "raw_mv": Ble.rawBatteryMv(t) ?? NSNull()]
    if t.count >= 47 {
      let left = Int64(Int32(truncatingIfNeeded: Store.le(t, 43, 4)))
      pausedUntil = left > 0 ? Recorder.now() + left * 1000 : 0
    }
    for (k, c) in [("model", Ble.model), ("fw", Ble.fwRev)] {
      h[k] = (fresh ? nil : hw[k] as? String) ?? (try? read(p, Ble.dis, c)).map { String(decoding: $0, as: UTF8.self) } ?? NSNull()
    }
    for (key, value) in Store.rawStatus(t, advertisement) { h[key] = value }
    hw = h
    BoundDeviceStore.update(prefs, name: name) {
      $0.model = h["model"] as? String
      $0.fw = h["fw"] as? String
    }  // for the page while not connected
    DispatchQueue.main.async { Dfu.back(h["fw"] as? String) }  // the first status after an update, for its log
    report(Ble.tag(name), h.filter { $0.key != "name" })
    return s
  }

  /// The link's signal in dBm (a timeout drop from distance, the case's effect); nil: iOS had none.
  private func rssi(_ c: Conn) throws -> Int? {
    do { return Int(Int8(bitPattern: try op(c, "rssi") { c.p.readRSSI() }.first ?? 0)) } catch is Gone { throw Gone() } catch { return nil }
  }

  /// Pause the recording for `s` seconds (0: go on now); the recorder keeps the time itself.
  func pause(_ s: Int) throws {
    guard authorized else { throw OwnershipError.denied }
    guard peripheral?.state == .connected else { throw Fail(description: "not connected") }
    jobs.put { [self] p, _ in try writePause(p, s) }
  }

  private func writePause(_ p: Conn, _ s: Int) throws {
    try write(p, Ble.ctrl, [0x20] + Store.le(UInt32(s)))  // PAUSE
    pausedUntil = s > 0 ? Recorder.now() + Int64(s) * 1000 : 0
    DeviceLog.app(tag ?? "", s > 0 ? "pause" : "resume", s > 0 ? "暂停录音 \(s % 60 == 0 ? "\(s / 60) 分钟" : "\(s) 秒")" : "恢复录音")
    Ble.log("pause \(s) s")
  }

  /// Trigger or stop the Find-My-Recorder buzzer + dual-LED alert on the connected recorder (CTRL 0x22: 0 stop, 1..60 s).
  /// Returns nil on success, or an error code ("notConnected", "findUnsupported", "findWriteFailed", "findTimeout").
  func find(_ seconds: Int, logNotConnected: Bool = true) -> String? {
    let t0 = Date()
    let sec = UInt8(max(0, min(60, seconds)))
    let target = boundName() ?? tag
    guard authorized && peripheral?.state == .connected else {
      if logNotConnected { Ble.logFind(path: "bound", target: target, seconds: Int(sec), ms: 0, error: "notConnected") }
      return "notConnected"
    }
    let done = DispatchSemaphore(value: 0)
    var err: String? = "findTimeout"
    jobs.put { [self] p, _ in
      defer { done.signal() }
      err = writeFind(p, sec)
    }
    let outErr = done.wait(timeout: .now() + 8) == .success ? err : "findTimeout"
    let ms = max(0, Int(-t0.timeIntervalSinceNow * 1000))
    Ble.logFind(path: "bound", target: target, seconds: Int(sec), ms: ms, error: outErr)
    return outErr
  }

  private func writeFind(_ p: Conn, _ sec: UInt8) -> String? {
    let hasFind = p.p.services?.first(where: { $0.uuid == Ble.store })?.characteristics?.contains(where: { $0.uuid == Ble.find }) == true
    if !hasFind { return "findUnsupported" }
    do {
      try write(p, Ble.ctrl, [0x22, sec])
      Ble.log("find \(sec) s")
      return nil
    } catch {
      return "findWriteFailed"
    }
  }

  /// Listening on this phone, or not. On, the session puts the phone's clock into the stream now: the lines go by the
  /// stream's 'T' records, which come only on connect and every 10 minutes otherwise.
  func listen(_ on: Bool) throws {
    if !on {
      let l = listening
      listening = nil
      l?.stop()
      return
    }
    if listening != nil { return }
    listening = try Listen()
    jobs.put { [self] p, _ in _ = try sync(p) }
  }

  /// Unbinding: the recorder forgets every phone, this one too (FORGET all), and the link goes. False: not connected.
  /// This iPhone's own keys stay (no API): the person forgets the recorder in Settings › Bluetooth.
  func matchesSession(_ id: String) -> Bool { conn?.sessionId == id && peripheral?.state == .connected }

  func forgetAll(_ expected: String?) -> Bool {
    guard authorized, let access = permit, let bound = conn, expected == bound.sessionId else { return false }
    let until = DispatchTime.now() + 5, done = Inbox<Bool>()
    jobs.put { [self] p, _ in
      guard p === bound, DispatchTime.now() < until else { done.put(false); return }
      defer { q.async { [self] in central?.cancelPeripheralConnection(p.p) } }
      do {
        clearing = true
        let start = Self.mono()
        let ack = try reply(p, [5, 1], 0x85)
        try requireOwnership(ack?.count == 5 && disconnected.poll(6) == true)
        let state = try Ownership.scan(access.name, access.address, clear: true).flags
        try requireOwnership(Ble.isClearConfirmed(state: state, elapsed: Self.mono() - start))
        done.put(true)
      } catch {
        done.put(false)
      }
    }
    return done.poll(45) == true
  }

  private let commandLock = NSLock()
  @Shared private var commandBusy = false
  private let extensions = Inbox<[UInt8]>()

  // Called off the main thread. Serialize the write with card operations, but let
  // the session continue sending ACKs while this caller waits for the notification.
  func command(_ device: String, _ op: Int, _ payload: Data, _ expect: Bool, _ timeout: Int) -> (String?, Data?) {
    guard authorized else { return ("permission_denied", nil) }
    guard (0x30...0x7F).contains(op) else { return ("opcode_forbidden", nil) }
    guard Store.allowedCommand(op, payload.count) else { return ("invalid_params", nil) }
    guard Ble.isFull(device) else { return ("device_not_supported", nil) }
    guard let bound = conn else { return ("device_not_connected", nil) }
    func ready() -> Bool {
      alive(bound) && state["code"] as? String == "connected" && tag == device && BoundDeviceStore.contains(prefs, name: device)
    }
    guard ready() else { return ("device_not_connected", nil) }
    guard commandLock.try() else { return ("busy", nil) }
    commandBusy = true
    defer { commandBusy = false; commandLock.unlock() }
    let deadline = DispatchTime.now() + .milliseconds(min(30000, max(1000, timeout)))
    let sent = Inbox<String>()
    jobs.put { [self] p, _ in
      guard p === bound, ready() else { sent.put("device_not_connected"); return }
      guard DispatchTime.now() < deadline else { sent.put("expired_before_write"); return }
      guard payload.count + 1 <= q.sync(execute: { p.p.maximumWriteValueLength(for: .withoutResponse) }) else {
        sent.put("invalid_params"); return
      }
      do {
        extensions.clear()
        try write(p, Ble.ctrl, [UInt8(op)] + [UInt8](payload), until: deadline)
        sent.put("")
      } catch { sent.put("io_error") }
    }
    func remaining() -> TimeInterval {
      max(0, Double(Int64(deadline.uptimeNanoseconds) - Int64(DispatchTime.now().uptimeNanoseconds)) / 1e9)
    }
    guard let error = sent.poll(remaining()) else { return ("timeout", nil) }
    if !error.isEmpty { return (error, nil) }
    if !expect { return (nil, nil) }
    while remaining() > 0 && ready() {
      guard let frame = extensions.poll(min(remaining(), 0.2)), frame.first == UInt8(op | 0x80) else { continue }
      guard frame.count <= 244 else { return ("reply_oversize", nil) }
      return (nil, Data(frame))
    }
    return (ready() ? "timeout" : "reply_disconnected", nil)
  }

  // Run on the link loop, after ACK and endRead. Inspect and execute
  // independently so the user never holds up sync while reading a prompt.
  func boardAction(_ device: String, _ action: String, _ args: [String: Any]) -> [String: Any] {
    guard authorized else { return ["error": "permission_denied"] }
    guard let bound = conn else { return ["error": "device_not_connected"] }
    let deadline = DispatchTime.now() + 15
    let done = Inbox<[String: Any]>()
    jobs.put { [self] p, m in
      func ready() -> Bool {
        self.authorized && p === bound && self.alive(p) && self.state["code"] as? String == "connected" &&
          Ble.isFull(device) && self.tag == device && BoundDeviceStore.contains(self.prefs, name: device) &&
          DispatchTime.now() < deadline
      }
      guard ready() else { done.put(["error": "device_not_connected"]); return }
      let session = bound.sessionId
      guard action == "inspect" || args["session"] as? String == session else { done.put(["error": "cancelled"]); return }
      let file = (args["file"] as? NSNumber)?.int64Value
      let value = args["value"] as? Int ?? 0
      do {
        switch action {
        case "inspect", "delete", "reread_file", "format":
          _ = try status(p, device)
          let kb = hw["card_kb"] as? Int64 ?? 0
          let card = hw["card"] as? String ?? ""
          let entries: [Int64: Int64]? = card == "blank" ? [:] : noCard ? nil : try list(p, m)
          if let file {
            if file == open { done.put(["error": "busy"]); return }
            guard entries?[file] != nil else { done.put(["error": "invalid_params"]); return }
          }
          guard ready() else { done.put(["error": "expired_before_write"]); return }
          if action == "inspect" {
            var facts: [String: Any] = ["session": session, "kb": kb, "card": card]
            if let file { facts["size"] = entries?[file] }
            if let entries, file != nil || entries.count < Mirror.listMax {
              if let (count, bytes) = m.pending(entries, file, chunks, device) {
                facts["count"] = count
                facts["bytes"] = bytes
              }
            }
            done.put(facts); return
          }
          guard kb == (args["kb"] as? NSNumber)?.int64Value, card == args["card"] as? String else {
            done.put(["error": "cancelled"]); return
          }
          if action == "format" {
            guard kb > 0, kb <= UInt32.max, ["ok", "blank"].contains(card) else { done.put(["error": "invalid_params"]); return }
            let frame = Store.formatFrame(UInt32(kb), force: args["force"] as? Bool == true)
            let answer = try reply(p, frame, 0x89, wait: 180)
            needList = true
            let err = answer.flatMap { $0.count == 6 ? Int(Int8(bitPattern: $0[5])) : nil }
            if err == 0 {
              prefs.removeObject(forKey: "hold:\(device)")
              live.clear()
              try m.formatted()
              holeAt = -1; abandoned = -1; refollow = false
              stalls = [:]; caught = 0; caughtSince = nil; ahead = -1
              liveFloor = -1; open = -1; liveRead = true
            }
            _ = try status(p, device)
            guard let err else { done.put(["error": "timeout"]); return }
            if err == 0 {
              _ = try sync(p)
              try list(p, m); _ = behind(m)
            }
            done.put(["status": err]); return
          }
          guard let file, let number = UInt32(exactly: file) else { done.put(["error": "invalid_params"]); return }
          if action == "delete" {
            guard file != open, entries?[file] == (args["size"] as? NSNumber)?.int64Value else { done.put(["error": "busy"]); return }
            guard let r = try reply(p, [4] + Store.le(number), 0x84), r.count == 6, Ble.u32(r, 1) == file else {
              done.put(["error": "io_error"]); return
            }
            guard r[5] == 0 else { done.put(["error": r[5] == 240 ? "busy" : "io_error"]); return }
            try m.drop(file)
            stalls[file] = nil
            try list(p, m)
            try unhold(m)
          } else {
            guard try m.rewind(file) else { done.put(["error": "busy"]); return }
            stalls[file] = nil
            try startRead(p, m, file)
          }
        case "sync_now": _ = try sync(p); try list(p, m)
        case "fetch_logs": readLog(p)
        case "gain" where (0...80).contains(value):
          try write(p, Ble.ctrl, [0x21, UInt8(value)])
          _ = try status(p, device)
        case "pause" where (0...86400).contains(value):
          try writePause(p, value)
        case "find" where (0...60).contains(value):
          let start = Date()
          let err = writeFind(p, UInt8(value))
          Ble.logFind(path: "bound", target: device, seconds: value, ms: max(0, Int(-start.timeIntervalSinceNow * 1000)), error: err)
          if let err {
            done.put(["error": err == "findUnsupported" ? "device_not_supported" : "io_error"])
            return
          }
        default: done.put(["error": "invalid_params"]); return
        }
        done.put([:])
      } catch {
        done.put(["error": "io_error"])
        throw error
      }
    }
    return done.poll(action == "format" ? 225 : 35) ?? ["error": "timeout"]
  }

  /// A CTRL command and its reply (op), other replies passed over; nil: none in `wait` seconds.
  private func reply(_ p: Conn, _ cmd: [UInt8], _ op: UInt8, wait: TimeInterval = 15) throws -> [UInt8]? {
    ctrl.clear { $0.first == op }
    try write(p, Ble.ctrl, cmd)
    let until = Date(timeIntervalSinceNow: wait)
    while Date() < until && alive(p) {
      if let r = ctrl.poll(1) {
        if r.isEmpty { throw Gone() }
        if r.first == op { return r }
      }
    }
    return nil
  }

  //
  // What the mirror lacks, READ alongside LIVE. At most one READ at a time; the board ends one at any other
  // command or TIME write, so the session ends it first (endRead) and the next READ goes on from what the mirror has.
  // Order: the file LIVE goes on in (and the one before it, after a new file) while LIVE waits; then the rest, oldest
  // first: what the board recorded while the phone was away, files of earlier boots, a lost notify
  //
  private struct Reading { let f: Int64, from: Int64; var last: Date }
  private var reading: Reading?
  private var open: Int64 = -1      // the file the stream goes on in
  private var liveFloor: Int64 = -1     // LIVE waits for the files from here on (liveRead); older ones are the backlog
  private var ahead: Int64 = -1     // a backlog under way: pieces of the files from here on go up ahead of it
  private var liveRead = true       // the live file (and the one before it) first: LIVE goes on from where its READ ends
  private var needList = true
  private var listFull = false      // the last LIST was cut at Mirror.listMax: more files once some are deleted
  private var stalls: [Int64: Int] = [:]
  private var holeAt: Int64 = -1    // LIVE went on at this offset past a hole in the live file: its READ has to reach it
  private var refollow = false      // that READ did not: no card to fill it from (none in the board, or it failed)
  private var abandoned: Int64 = -1  // the live file given up for a new one (follow()): what LIVE still sends of it is dropped
  private var liveGaps = 0
  // no card (store < 0, none mounted this boot): nothing to LIST or READ; each READ kept the link on its fast interval
  // (2420, 10-07: 15 ms for an hour). A hole in LIVE is a new file at once (follow())
  private var noCard = false
  private var acks = false  // the board takes ACK (Store.acks)
  private var settleUntil = Date.distantPast  // after a subscribe: LIVE still sends the file before the new one, from mid-way
  private var caught: Int64 = 0     // a catch-up under way: bytes taken since
  private var caughtSince: Date?
  @Shared private var cover: Coverage?  // the server's, for pieces() (coverage()), of cover.device only; nil: none, or no answer
  @Shared private var covering = false
  private var coverAt = Date.distantPast
  @Shared private var coverFailed = false

  /// LIST: the card's files with their sizes into the mirror, and the file the stream goes on in.
  @discardableResult private func list(_ p: Conn, _ m: Mirror) throws -> [Int64: Int64]? {
    var r: [Int64: Int64] = [:]
    ctrl.clear { $0.first == 0x81 || $0.first == 0x80 }
    try write(p, Ble.ctrl, [1])  // LIST
    var o: Int64 = -1, err: Int8 = 0
    for waited in 0... {
      guard alive(p) else { throw Gone() }
      guard let x = ctrl.poll(1) else { if waited >= 10 { throw Fail(description: "LIST timed out") }; continue }
      if x.first == 0x81 && x.count >= 9 { r[Ble.u32(x, 1)] = Ble.u32(x, 5) }
      if x.first == 0x80 {
        if x.count > 1 { err = Int8(bitPattern: x[1]) }
        if x.count >= 6 { o = Ble.u32(x, 2) }
        break
      }
    }
    if o >= 0 { open = o }
    if liveFloor < 0 { liveFloor = open }
    if err != 0 {  // the card failed (opendir, readdir): what it left out is still on it
      Ble.log("LIST error \(err)")
      DeviceLog.app(tag ?? "", "list_error", "列录音设备上的文件出错（\(err)），只列到 \(r.count) 个：没列到的先不当成已删", level: "warn",
                    fields: ["err": Int(err), "files": r.count])
    }
    for (f, was, now) in m.listed(r, open: open, failed: err != 0) {
      DeviceLog.app(tag ?? "", "list_size", "录音设备上的文件 \(String(f, radix: 16)) 长度变了：\(was / 1024) KB → \(now / 1024) KB",
                    fields: ["file": f, "from": was, "to": now])
    }
    needList = false
    listFull = r.count >= Mirror.listMax
    Ble.log("LIST: \(r.count) files, open \(String(open, radix: 16)), missing \(m.missing().map { String($0.0, radix: 16) })")
    return err == 0 ? r : nil
  }

  /// Bytes on the card the mirror lacks: the live file's while LIVE waits for it, and the backlog (older files). A
  /// backlog makes the pieces of what is said now go up ahead of it (pieces(), the hold); the progress of both is the
  /// app's and the server's (status()).
  private func behind(_ m: Mirror) -> Int64 {
    var backlog: Int64 = 0, live: Int64 = 0
    for (f, from) in m.missing() {
      let n = max(0, m.files[f]!.size - from)
      if f < liveFloor { backlog += n } else if liveRead { live += n }
    }
    if backlog > 0 && ahead < 0 { ahead = liveFloor }
    if backlog + live > 0 && caughtSince == nil { caughtSince = Date() }
    syncDoneKb = caught / 1024
    syncTotalKb = backlog + live > 0 ? (caught + backlog + live) / 1024 : 0
    syncLiveKb = live / 1024
    return backlog + live
  }

  /// The next READ, or LIST first; none: caught up.
  private func nextRead(_ p: Conn, _ m: Mirror) throws {
    if noCard {  // what a LIST would say, without asking: no files, the stream goes on in the live one
      if needList { m.listed([:], open: open); needList = false }
      liveRead = false
      return
    }
    if needList { try list(p, m) }
    let missing = m.missing()
    if liveRead && open < 0 { liveRead = false }  // a LIST without the open file: nothing to wait for
    if liveRead {
      // the file before the live one, its end (LIVE may have missed it), then the live one: once, up to the stream's
      // end as the READ starts; LIVE (subscribed first) has every record from there. Reading on never ended while
      // recording: each READ found what the last one took time for
      if let (f, _) = missing.first(where: { $0.0 >= liveFloor && $0.0 != open }) { return try startRead(p, m, f) }
      return try startRead(p, m, open)
    }
    if let (f, _) = missing.first(where: { $0.0 != open }) { return try startRead(p, m, f) }
    if let t0 = caughtSince, behind(m) == 0 {  // caught up
      Ble.log("caught up: \(caught) B in \(Int(-t0.timeIntervalSinceNow)) s")
      syncNote = ["code": "synced", "at": Recorder.now(), "kb": caught / 1024]
      if caught > 0 {
        DeviceLog.app(tag ?? "", "sync", "补传 \(caught / 1024) KB，用时 \(Int(-t0.timeIntervalSinceNow)) s" +
                      (m.had + m.before > 0 ? "；没上传的：服务端已有 \(m.had / 1000) s，第一次绑定之前录的 \(m.before / 1000) s" : ""),
                      fields: ["kb": caught / 1024, "had_s": m.had / 1000, "before_s": m.before / 1000])
      }
      m.had = 0; m.before = 0
      caught = 0; caughtSince = nil; ahead = -1
      try unhold(m)
    }
  }

  private func startRead(_ p: Conn, _ m: Mirror, _ f: Int64) throws {
    data.clear()
    ctrl.clear { $0.first == 0x82 }
    let from = m.have(f)
    try write(p, Ble.ctrl, [2] + Store.le(UInt32(f)) + Store.le(UInt32(from)))  // READ
    reading = Reading(f: f, from: from, last: Date())
  }

  /// The READ's DATA so far into the mirror; true when there was any. It ends at its 0x82 (the DATA came before it),
  /// at a lost notify (a hole: STOP, and the rest of it is not taken), or after 10 s without DATA.
  private func takeData(_ p: Conn, _ m: Mirror) throws -> Bool {
    guard var r = reading else { return false }
    var took = false
    while let d = data.poll(0) {
      took = true
      r.last = Date()
      guard d.count > 4 else { continue }
      let had = m.have(r.f)
      if let hole = try autoreleasepool(invoking: { try m.put(r.f, Ble.u32(d, 0), Data(d[4...])) }) {
        Ble.log("DATA hole in \(String(r.f, radix: 16)) at \(hole) (got \(Ble.u32(d, 0))): STOP")
        try endRead(p, m, keep: false)
        return true
      }
      caught += m.have(r.f) - had
      if m.have(r.f) % 32768 < d.count { _ = behind(m) }
    }
    reading = r
    if ctrl.contains(where: { $0.first == 0x82 }) && data.isEmpty || -r.last.timeIntervalSinceNow > 10 { finishRead(m, stopped: false) }
    return took
  }

  /// The READ in flight ended before anything else goes on CTRL or TIME; what it sent so far kept (keep: false after
  /// a hole: what comes after it is not the mirror's yet).
  private func endRead(_ p: Conn, _ m: Mirror, keep: Bool = true) throws {
    guard let r = reading else { return }
    try write(p, Ble.ctrl, [3])  // STOP
    let until = Date(timeIntervalSinceNow: 3)
    while !ctrl.contains(where: { $0.first == 0x82 }) && Date() < until && alive(p) { Thread.sleep(forTimeInterval: 0.05) }
    // no end: its DATA may still come and be taken for what goes next on DATA (LOG): the link again instead
    guard ctrl.contains(where: { $0.first == 0x82 }) else { throw Fail(description: "READ does not stop") }
    while keep, let d = data.poll(0), d.count > 4 {
      let had = m.have(r.f)
      if try m.put(r.f, Ble.u32(d, 0), Data(d[4...])) != nil { break }
      caught += m.have(r.f) - had
    }
    data.clear()
    finishRead(m, stopped: true)
  }

  private func finishRead(_ m: Mirror, stopped: Bool) {
    guard let r = reading else { return }
    reading = nil
    ctrl.clear { $0.first == 0x82 }
    let got = m.have(r.f) - r.from
    if r.f == open && !stopped {
      // a hole the card did not fill: without a card nothing ever will, and every LIVE packet after it found the hole
      // again and was dropped (2420 with no card, 10-07: an hour of LIVE, no piece)
      if holeAt > m.have(r.f) { refollow = true }
      holeAt = -1
      liveRead = false  // LIVE goes on from where this READ ended
    } else if got > 0 || stopped {
      stalls[r.f] = nil
    } else if (stalls[r.f] ?? 0) >= 3 {
      if let was = m.noMore(r.f) {  // the card has no more of it
        DeviceLog.app(tag ?? "", "read_short", "录音设备上的文件 \(String(r.f, radix: 16)) 连续几次没读出东西：这次先按手机已有的 \(m.have(r.f) / 1024) KB 算（列表上是 \(was / 1024) KB），再列一次文件之前不删",
                      level: "warn", fields: ["file": r.f, "size": was, "have": m.have(r.f)])
      }
    } else {
      stalls[r.f, default: 0] += 1
    }
    _ = behind(m)
  }

  /// One LIVE packet into the mirror; true when LIVE has to wait for a READ: a new file (LIST says how the last one
  /// ended), a hole in the live file (a lost notify).
  private func takeLive(_ p: Conn, _ m: Mirror, _ pk: [UInt8]) throws -> Bool {
    guard pk.count > 8 else { return false }
    let f = Ble.u32(pk, 0)
    if f <= abandoned { return false }
    if f > open {
      liveFloor = open; open = f; needList = true; liveRead = true
      try endRead(p, m)
    }
    if let hole = try m.put(f, Ble.u32(pk, 4), Data(pk[8...])), f == open {
      if noCard {
        if Date() > settleUntil { refollow = true }
        return refollow
      }
      Ble.log("LIVE hole in \(String(f, radix: 16)) at \(hole): READ")
      liveFloor = open; liveRead = true; holeAt = Ble.u32(pk, 4)
      try endRead(p, m)
    }
    return liveRead
  }

  /// LIVE from a new file: the board starts one for a phone that subscribes, so LIVE has it from offset 0 again.
  /// What the old one lacks is lost (the board had no card for it); the caller dates the new one (boot 0 dates each
  /// file by its own 'T').
  private func follow(_ p: Conn) throws {
    abandoned = open
    liveGaps += 1
    settleUntil = Date(timeIntervalSinceNow: 3)
    Ble.log("LIVE hole in \(String(open, radix: 16)) the card cannot fill (card \(hw["store"] ?? "-")): a new file")
    if liveGaps == 1, let tag { DeviceLog.app(tag, "live_gap", "实时音频断了一小段，录音设备上没有卡可以补，从新文件接着收", level: "warn") }
    let ch = try chr(p, Ble.store, Ble.live)
    _ = try op(p, "unsubscribe live") { p.p.setNotifyValue(false, for: ch) }
    try subscribe(p, Ble.live)
  }

  /// Where the server's finalization waits while a backlog goes up after what is said now (`hold:<tag>`, sent with
  /// every upload): a minute before the first piece that goes ahead of it (its start, as pieces() will put it,
  /// may still move by the clock's drift). Set before that piece exists, so no upload has it without the hold.
  private func holdAhead(_ m: Mirror) {
    guard ahead >= 0, let tag, owner.hold(tag) == nil, let at = m.nextStart(from: ahead) else { return }
    prefs.set(at - Self.holdMarginMs, forKey: "hold:\(tag)")
    Ble.log("hold \(tag) at \(at - Self.holdMarginMs): the backlog goes up after what is said now")
  }

  private static let holdMarginMs: Int64 = 60_000  // the hold before where LIVE began: the clock's drift

  /// No backlog left, and none of its pieces waiting to go up: the server may finalize past the hold. The last READ's
  /// bytes are cut first, and the backlog runs up to where LIVE began, the hold plus its margin (Mirror.up).
  private func unhold(_ m: Mirror) throws {
    guard let tag, let h = owner.hold(tag), behind(m) == 0 else { return }
    try pieces(m)
    guard !coverWait, m.up(chunks, before: h + Self.holdMarginMs) else { return }  // the closed files not cut yet
    prefs.removeObject(forKey: "hold:\(tag)")
    Ble.log("hold \(tag) let go")
  }

  private var boot = 0  // the session's

  /// The recorder's event log since the last read (DeviceLog), with nothing else in flight on the link. A log that
  /// started over (erased: next below where we were) is read from 0.
  private func readLog(_ p: Conn) {
    guard let tag else { return }
    do {
      var from = DeviceLog.from(tag)
      for _ in 0..<2 {
        data.clear()
        guard let r = try reply(p, [7] + Store.le(UInt32(from)), 0x87), r.count >= 5 else { throw Fail(description: "LOG: no answer") }  // LOG
        let next = Ble.u32(r, 1)
        if next < from { Ble.log("devlog \(tag): log restarted at \(next) (had \(from))"); from = 0; continue }
        var packets: [[UInt8]] = []
        while let d = data.poll() { packets.append(d) }  // its DATA came before the reply
        DeviceLog.took(tag, packets, next: next, owner: prefs)
        Ble.log("devlog \(tag): \(packets.count) packets from \(from), next \(next)")
        return
      }
    } catch { Ble.log("devlog \(tag) read: \(error)") }
  }

  /// The mirror into dated pieces (Mirror.pieces): the live file in pieces as long as the app's slice; of the closed
  /// files only what the server lacks, from the first bind on (coverage()).
  private func pieces(_ m: Mirror) throws {
    holdAhead(m)
    coverage(m)
    files += try m.pieces(chunks, undated, tag: tag ?? "recorder", liveFrames: sliceS() * 100, boot: boot, cover: cover, wait: coverWait)
  }
  private var coverWait: Bool { covering && cover?.device != tag && !coverFailed }  // the first answer still to come

  /// GET /api/coverage, off the link's thread (the board wants an ACK within 8 s): once a closed file is still to be cut
  /// and five minutes after the last, for the 31 days before now (the server's limit). No answer: no cover, all sent.
  private func coverage(_ m: Mirror) {
    guard let tag, !covering, -coverAt.timeIntervalSinceNow >= 300, m.files.values.contains(where: { $0.closed && !$0.finished }) else { return }
    covering = true; coverAt = Date()
    let now = Recorder.now()
    Thread.detachNewThread { [self] in
      let c = sender?.coverage(tag, now - 31 * 86_400_000 + 60_000, now + 60_000)
      guard owner.target != nil, self.tag == tag else { covering = false; return }  // re-bound meanwhile: not the recorder's now
      cover = c.map { Coverage(device: tag, bind: $0.bind, spans: $0.spans) }
      if c == nil && !coverFailed { DeviceLog.app(tag, "coverage", "问不到服务端已有哪些（离线，或服务端没有这个接口），照旧都上传", level: "warn") }
      if let c, coverFailed || !coverSaid {
        coverSaid = true
        DeviceLog.app(tag, "coverage", "服务端近 31 天已有 \(c.spans.count) 段：卡上录完的文件里，服务端已有的、第一次绑定之前录的都不再上传",
                      fields: ["spans": c.spans.count, "first_bind": c.bind])
      }
      coverFailed = c == nil
      covering = false
    }
  }
  @Shared private var coverSaid = false

  /// Files mirrored whole and uploaded: off the card (DELETE) and out of the mirror. An ACK before each: a DELETE may
  /// power the card up, several in a row may hold the loop past the board's 8 s.
  private func clean(_ p: Conn, _ m: Mirror, _ ack: () throws -> Void) throws {
    if noCard { return }
    let done = m.done(chunks)
    if !done.isEmpty && listFull { needList = true }  // room in the next LIST for files it left out
    var refused: [Int64] = [], why: Int8 = 0
    for f in done {
      try ack()
      guard let r = try reply(p, [4] + Store.le(UInt32(f)), 0x84), r.count >= 6 else { break }  // DELETE
      let err = Int8(bitPattern: r[5])
      Ble.log("DELETE \(String(f, radix: 16)): \(err)")
      guard err == 0 || err == -2 else { refused.append(f); why = err; continue }
      let other = m.served.contains(f)  // some of it the server had already: not sent again
      DeviceLog.app(tag ?? "", "delete", "删录音设备上的文件 \(String(f, radix: 16))（\(m.have(f) / 1024) KB，已全部上传\(other ? "，有的服务端原来就有" : "")）：" + (err == 0 ? "删了" : "卡上已经没有"),
                    fields: ["file": f, "size": m.have(f), "err": Int(err), "coverage": other])
      try m.drop(f)  // gone (-2: not on this card)
    }
    if !refused.isEmpty {  // once each time what is refused changes, not each minute (a card that fails refuses every file)
      DeviceLog.appChanged(tag ?? "", "delete_refused", "录音设备没删成 \(refused.count) 个已全部上传的文件（\(why)）：\(refused.map { String($0, radix: 16) }.joined(separator: "、"))",
                           level: "warn", fields: ["files": refused, "err": Int(why)])
    }
  }
}
