import Foundation

private typealias Object = [String: Any]
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Per-UUID serializer for short-lived FIND, bind/trial, and BleLink reconnects.
/// Guarantees operations on the same peripheral UUID never overlap or receive each other's
/// teardown callbacks, while operations on different UUIDs never interfere.
enum BleDeviceGate {
  enum Kind { case find, link }
  static var defaultTimeout: TimeInterval = 10

  final class Lease {
    let id: UUID
    fileprivate let token: UUID
    private let lock = NSLock()
    private var released = false
    fileprivate init(id: UUID, token: UUID) { self.id = id; self.token = token }
    @discardableResult func setCancelFind(_ cancel: @escaping () -> Void) -> Bool {
      BleDeviceGate.setCancelFind(id: id, token: token, cancel: cancel)
    }
    func release() {
      let first: Bool = lock.withLock {
        if released { return false }
        released = true
        return true
      }
      if first { BleDeviceGate.release(id: id, token: token) }
    }
    deinit { release() }
  }

  private final class Waiter {
    let token = UUID()
    let kind: Kind
    let cancelFind: Bool
    let sem = DispatchSemaphore(value: 0)
    var granted = false
    var timedOut = false
    init(kind: Kind, cancelFind: Bool) { self.kind = kind; self.cancelFind = cancelFind }
  }

  private final class Slot {
    var holder: UUID
    var kind: Kind
    var onCancelFind: (() -> Void)?
    var cancelPending = false
    var waiters: [Waiter] = []
    init(holder: UUID, kind: Kind) { self.holder = holder; self.kind = kind }
  }

  private static let lock = NSLock()
  private static var slots: [UUID: Slot] = [:]

  /// Blocks the calling thread (never call on a CoreBluetooth callback queue) until this UUID is free.
  /// Returns nil on timeout: callers MUST fail and never proceed concurrently.
  static func acquire(_ id: UUID, kind: Kind, cancelFind: Bool, timeout: TimeInterval = defaultTimeout) -> Lease? {
    let waiter = Waiter(kind: kind, cancelFind: cancelFind)
    var cancelToRun: (() -> Void)? = nil
    let immediate: Lease? = lock.withLock {
      if let slot = slots[id] {
        slot.waiters.append(waiter)
        if cancelFind && slot.kind == .find {
          if let fn = slot.onCancelFind {
            slot.onCancelFind = nil
            cancelToRun = fn
          } else {
            slot.cancelPending = true
          }
        }
        return nil
      }
      slots[id] = Slot(holder: waiter.token, kind: kind)
      return Lease(id: id, token: waiter.token)
    }
    if let immediate { return immediate }
    cancelToRun?()
    _ = waiter.sem.wait(timeout: .now() + max(0, timeout))
    return lock.withLock {
      if waiter.granted { return Lease(id: id, token: waiter.token) }
      waiter.timedOut = true
      if let slot = slots[id] { slot.waiters.removeAll { $0 === waiter } }
      return nil
    }
  }

  private static func setCancelFind(id: UUID, token: UUID, cancel: @escaping () -> Void) -> Bool {
    let runNow: Bool = lock.withLock {
      guard let slot = slots[id], slot.holder == token, slot.kind == .find else { return false }
      if slot.cancelPending {
        slot.cancelPending = false
        return true
      }
      slot.onCancelFind = cancel
      return false
    }
    return runNow
  }

  private static func release(id: UUID, token: UUID) {
    lock.withLock {
      guard let slot = slots[id], slot.holder == token else { return }
      while let next = slot.waiters.first {
        slot.waiters.removeFirst()
        if next.timedOut { continue }
        slot.holder = next.token
        slot.kind = next.kind
        slot.onCancelFind = nil
        slot.cancelPending = next.kind == .find && slot.waiters.contains { !$0.timedOut && $0.cancelFind }
        next.granted = true
        next.sem.signal()
        return
      }
      slots[id] = nil
    }
  }
}

enum BoundDeviceError: Error, Equatable {
  case deviceLimitReached(max: Int)
}

/// Persistent registry of bound hardware recorders (`devices[]`) + independent phone-mic enablement.
/// Foundation-only and restricted to the minimal `UserDefaults` surface (`string/bool/object/set/removeObject`)
/// so `OwnershipClientCheck` and `BleLinkCheck` compile it cleanly.
enum BoundDeviceStore {
  static let maxDevices = 3
  static let keyDevices = "boundDevicesJson"
  static let keyMicEnabled = "micEnabled"
  static let kindLr = "lr"
  static let kindBean = "bean"

  struct Device: Equatable {
    var name: String
    var address: String
    var kind: String
    var enabled: Bool
    var model: String?
    var fw: String?
    var otaTransport: String?
    var kicked: Bool
    var addedAt: Int64

    var isBean: Bool { kind == BoundDeviceStore.kindBean || Bean.isBean(name) }

    func toDict() -> [String: Any] {
      var d: [String: Any] = [
        "name": name,
        "address": address,
        "kind": kind,
        "enabled": enabled,
        "kicked": kicked,
        "addedAt": addedAt,
      ]
      if let model { d["model"] = model }
      if let fw { d["fw"] = fw }
      if let otaTransport { d["otaTransport"] = otaTransport }
      return d
    }

    func toFlutterMap() -> [String: Any] {
      [
        "name": name,
        "address": address,
        "kind": kind,
        "enabled": enabled,
        "model": model ?? NSNull(),
        "fw": fw ?? NSNull(),
        "otaTransport": otaTransport ?? NSNull(),
        "kicked": kicked,
        "addedAt": addedAt,
      ]
    }

    static func fromDict(_ o: [String: Any]) -> Device? {
      guard let rawName = o["name"] as? String else { return nil }
      let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { return nil }
      let kind = (o["kind"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (Bean.isBean(name) ? kindBean : kindLr)
      return Device(
        name: name,
        address: o["address"] as? String ?? "",
        kind: kind,
        enabled: o["enabled"] as? Bool ?? true,
        model: (o["model"] as? String).flatMap { $0.isEmpty ? nil : $0 },
        fw: (o["fw"] as? String).flatMap { $0.isEmpty ? nil : $0 },
        otaTransport: (o["otaTransport"] as? String).flatMap { $0.isEmpty ? nil : $0 },
        kicked: o["kicked"] as? Bool ?? false,
        addedAt: (o["addedAt"] as? NSNumber)?.int64Value ?? 0
      )
    }
  }

  private static let lock = NSLock()

  private static func readLegacyDevice(_ prefs: UserDefaults) -> Device? {
    guard let rawName = prefs.string(forKey: "bleName")?.trimmingCharacters(in: .whitespacesAndNewlines),
          !rawName.isEmpty else { return nil }
    let source = prefs.string(forKey: "source")
    let enabled = source == "ble" || (source == nil && prefs.bool(forKey: "active"))
    return Device(
      name: rawName,
      address: prefs.string(forKey: "bleId") ?? "",
      kind: Bean.isBean(rawName) ? kindBean : kindLr,
      enabled: enabled,
      model: prefs.string(forKey: "bleModel"),
      fw: prefs.string(forKey: "bleFw"),
      otaTransport: prefs.string(forKey: "bleOtaTransport"),
      kicked: prefs.bool(forKey: "bleKicked"),
      addedAt: 0
    )
  }

  private static func parseList(_ raw: String?) -> [Device] {
    guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8),
          let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
    var seen = Set<String>()
    var out: [Device] = []
    for obj in arr {
      if let dev = Device.fromDict(obj), seen.insert(dev.name).inserted {
        out.append(dev)
      }
    }
    return out
  }

  private static func serializeList(_ devices: [Device]) -> String {
    let arr = devices.map { $0.toDict() }
    guard let data = try? JSONSerialization.data(withJSONObject: arr),
          let str = String(data: data, encoding: .utf8) else { return "[]" }
    return str
  }

  private static func mirrorPrimary(_ prefs: UserDefaults, _ devices: [Device]) {
    if let primary = devices.first(where: { $0.enabled }) ?? devices.first {
      prefs.set(primary.name, forKey: "bleName")
      prefs.set(primary.address, forKey: "bleId")
      if let m = primary.model { prefs.set(m, forKey: "bleModel") } else { prefs.removeObject(forKey: "bleModel") }
      if let f = primary.fw { prefs.set(f, forKey: "bleFw") } else { prefs.removeObject(forKey: "bleFw") }
      if let t = primary.otaTransport { prefs.set(t, forKey: "bleOtaTransport") } else { prefs.removeObject(forKey: "bleOtaTransport") }
      if primary.kicked { prefs.set(true, forKey: "bleKicked") } else { prefs.removeObject(forKey: "bleKicked") }
    } else {
      for k in ["bleName", "bleId", "bleModel", "bleFw", "bleOtaTransport", "bleKicked"] {
        prefs.removeObject(forKey: k)
      }
    }
  }

  private static func writeLocked(_ prefs: UserDefaults, _ devices: [Device]) {
    prefs.set(serializeList(devices), forKey: keyDevices)
    mirrorPrimary(prefs, devices)
  }

  static func ensureMigrated(_ prefs: UserDefaults) {
    lock.lock()
    defer { lock.unlock() }
    if prefs.object(forKey: keyDevices) == nil {
      let migrated = readLegacyDevice(prefs).map { [$0] } ?? []
      writeLocked(prefs, migrated)
    }
    if prefs.object(forKey: keyMicEnabled) == nil {
      let source = prefs.string(forKey: "source")
      let active = prefs.bool(forKey: "active")
      prefs.set(active && source != "ble", forKey: keyMicEnabled)
    }
  }

  static func list(_ prefs: UserDefaults) -> [Device] {
    lock.lock()
    defer { lock.unlock() }
    return listLocked(prefs)
  }

  private static func listLocked(_ prefs: UserDefaults) -> [Device] {
    if let raw = prefs.string(forKey: keyDevices) {
      let stored = parseList(raw)
      if stored.count > 1 { return stored }
      if stored.count == 1 {
        let legName = prefs.string(forKey: "bleName")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if legName == nil || legName!.isEmpty { return [] }
        if legName == stored[0].name {
          var d = stored[0]
          if let legId = prefs.string(forKey: "bleId"), !legId.isEmpty { d.address = legId }
          return [d]
        }
        return readLegacyDevice(prefs).map { [$0] } ?? stored
      }
      if let legacy = readLegacyDevice(prefs) { return [legacy] }
      return []
    }
    return readLegacyDevice(prefs).map { [$0] } ?? []
  }

  static func find(_ prefs: UserDefaults, name: String) -> Device? {
    list(prefs).first { $0.name == name }
  }

  static func contains(_ prefs: UserDefaults, name: String, address: String? = nil) -> Bool {
    guard let dev = find(prefs, name: name) else { return false }
    return address == nil || dev.address == address
  }

  static func canAdd(_ prefs: UserDefaults, name: String) -> Bool {
    let cur = list(prefs)
    return cur.contains { $0.name == name } || cur.count < maxDevices
  }

  @discardableResult
  static func upsert(_ prefs: UserDefaults, name: String, address: String, enabled: Bool = true,
                     nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> Device {
    lock.lock()
    defer { lock.unlock() }
    var cur = listLocked(prefs)
    let kind = Bean.isBean(name) ? kindBean : kindLr
    if let idx = cur.firstIndex(where: { $0.name == name }) {
      var d = cur[idx]
      let changed = d.address != address
      d.address = address
      d.kind = kind
      d.enabled = enabled
      d.kicked = false
      if changed { d.otaTransport = nil }
      cur[idx] = d
      writeLocked(prefs, cur)
      return d
    }
    guard cur.count < maxDevices else { throw BoundDeviceError.deviceLimitReached(max: maxDevices) }
    let entry = Device(name: name, address: address, kind: kind, enabled: enabled, model: nil, fw: nil, otaTransport: nil, kicked: false, addedAt: nowMs)
    cur.append(entry)
    writeLocked(prefs, cur)
    return entry
  }

  @discardableResult
  static func update(_ prefs: UserDefaults, name: String, _ transform: (inout Device) -> Void) -> Device? {
    lock.lock()
    defer { lock.unlock() }
    var cur = listLocked(prefs)
    guard let idx = cur.firstIndex(where: { $0.name == name }) else { return nil }
    transform(&cur[idx])
    writeLocked(prefs, cur)
    return cur[idx]
  }

  @discardableResult
  static func setEnabled(_ prefs: UserDefaults, name: String, enabled: Bool) -> Device? {
    update(prefs, name: name) { $0.enabled = enabled }
  }

  @discardableResult
  static func remove(_ prefs: UserDefaults, name: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    var cur = listLocked(prefs)
    let before = cur.count
    cur.removeAll { $0.name == name }
    guard cur.count != before else { return false }
    writeLocked(prefs, cur)
    return true
  }

  static func isMicEnabled(_ prefs: UserDefaults) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if prefs.object(forKey: keyMicEnabled) != nil { return prefs.bool(forKey: keyMicEnabled) }
    return prefs.bool(forKey: "active") && prefs.string(forKey: "source") != "ble"
  }

  static func setMicEnabled(_ prefs: UserDefaults, _ enabled: Bool) {
    lock.lock()
    defer { lock.unlock() }
    prefs.set(enabled, forKey: keyMicEnabled)
  }
}

struct RecorderScan {
  let address: String, flags: Int
  static func unique(_ rows: [[String: Any]], _ name: String, _ address: String, rotation: Bool) throws -> RecorderScan {
    let matches = rows.filter { $0["name"] as? String == name }
    guard matches.count == 1, let row = matches.first, row["fullNameConfirmed"] as? Bool == true,
          row["busy"] as? Bool == false, let found = row["address"] as? String, !found.isEmpty,
          Bean.isBean(name) || found == address || (rotation && name.hasPrefix("LR-R2C-")),
          let flags = row[Bean.isBean(name) ? "flags" : "state"] as? Int
    else { throw OwnershipError.denied }
    return RecorderScan(address: found, flags: flags)
  }
}

/// One physical link. Two paths:
///  1. LR boards advertising LR_AUTHS (0x20) or exposing AUTH+AUTH_SECURE (or previously known as v2): long-term
///     offline tenant certificates (docs/PROTOCOLS.md section 9, protocol_version 2), BLE encryption and delayed erase.
///  2. Legacy LR firmware (no LR_AUTHS, no AUTH) and third-party D3200 beans: pure offline direct connections with no
///     server calls or leases.
final class Ownership {
  private final class Login {
    let queue: UploadQueue, bearer: String
    init(_ queue: UploadQueue, _ bearer: String) { self.queue = queue; self.bearer = bearer }
  }
  @Shared private static var login: Login? = nil
  static func updateLogin(_ queue: UploadQueue, _ value: String?) {
    defer { prepare(queue) }
    guard let value, !value.isEmpty else { login = nil; return }
    if login?.queue !== queue || login?.bearer != value { login = Login(queue, value) }
  }
  static func maySwitch(_ p: UserDefaults) -> Bool {
    let devices = BoundDeviceStore.list(p)
    if devices.count > 1 { return true }
    guard let name = p.string(forKey: "bleName") else { return false }
    return !name.isEmpty
  }

  private static let certificateEndpoint = "/api/recorder-ownership/certificate"
  private let bearer: String?  // nil: a managed account not yet signed in again (offline): cached certificate only
  private static let web: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.httpCookieStorage = nil
    c.httpShouldSetCookies = false
    c.urlCredentialStorage = nil
    c.urlCache = nil
    c.timeoutIntervalForResource = 10
    return URLSession(configuration: c, delegate: NoRedirect(), delegateQueue: nil)
  }()
  static var transport: (String, String, String, [String: Any]?) throws -> [String: Any] = http
  /// Blocks its thread, never CoreBluetooth's or main.
  private static func http(_ base: String, _ bearer: String, _ path: String, _ body: Object? = nil) throws -> Object {
    guard let url = URL(string: base + "/api/" + path) else { throw OwnershipError.denied }
    var req = URLRequest(url: url, timeoutInterval: 10)
    req.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
    req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    if let body {
      req.httpMethod = "POST"
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    let box = Shared<Result<Data, Error>>(wrappedValue: .failure(OwnershipError.denied))
    let sem = DispatchSemaphore(value: 0)
    let task = web.dataTask(with: req) { data, response, error in
      defer { sem.signal() }
      if let error { box.wrappedValue = .failure(error) }
      else if let data, (response as? HTTPURLResponse)?.statusCode == 200 { box.wrappedValue = .success(data) }
    }
    task.resume()
    guard sem.wait(timeout: .now() + 10) == .success else { task.cancel(); throw URLError(.timedOut) }
    guard let r = try JSONSerialization.jsonObject(with: box.wrappedValue.get()) as? Object else { throw OwnershipError.denied }
    return r
  }

  // The certificate of the signed-in tenant (TenantCertAuth.swift). Each account's prefs name its instance and tenant
  // on a server, so that the Keychain item is found again without the server.
  private static func tenantKey(_ base: String) -> String { "certTenant:" + base }
  private static func seconds() -> Int64 { Int64(Date().timeIntervalSince1970) }
  private static func trimmed(_ server: String) -> String { server.hasSuffix("/") ? String(server.dropLast()) : server }
  private typealias Tenant = (who: String, me: TenantIdentity)
  private static func cached(_ base: String, _ p: UserDefaults) throws -> Tenant? {
    guard let who = p.string(forKey: tenantKey(base)), let tenant = who.split(separator: "/").last else { return nil }
    return try TenantVault.cached(base + "\n" + who, tenant: String(tenant), now: seconds()).map { (who, $0) }
  }
  private static func certificate(_ base: String, _ bearer: String, _ p: UserDefaults) throws -> Tenant {
    // The tenant's root is trusted from this answer on: never over plain HTTP.
    try requireOwnership(base.lowercased().hasPrefix("https://"))
    guard let cap = try transport(base, bearer, "client-config", nil)["recorder_ownership"] as? Object,
          try versions(cap).contains(2) else { throw TenantAuthError.noCertificate }
    if let endpoint = cap["certificate_endpoint"] {
      guard let s = endpoint as? String, s == certificateEndpoint else { throw OwnershipError.denied }
    }
    let tenant = try cap.id("tenant_uid"), who = try cap.id("instance_id") + "/" + tenant
    let me = try TenantVault.identity(base + "\n" + who, tenant: tenant, now: seconds()) {
      try transport(base, bearer, "recorder-ownership/certificate", $0)
    }
    p.set(who, forKey: tenantKey(base))
    return (who, me)
  }
  private static func versions(_ cap: Object) throws -> [Int] {
    guard let list = cap["protocol_versions"] as? [Any] else { throw OwnershipError.denied }
    return try list.map { try ["v": $0].number("v") }
  }
  @Shared private static var prepared: String? = nil
  /// At sign-in and each start, once an account and server address (it may move): the certificate is there before the
  /// first recorder is, and a server set up anew under the same address is noticed.
  private static func prepare(_ queue: UploadQueue) {
    guard let a = queue.target else { return }
    let p = queue.prefs, base = trimmed(a.server), id = queue.key + "\n" + base
    guard prepared != id, base.lowercased().hasPrefix("https://"),
          let bearer = p.bool(forKey: "managedAuth") ? login?.bearer : a.token else { return }
    prepared = id
    Thread.detachNewThread {
      if (try? certificate(base, bearer, p)) == nil, prepared == id { prepared = nil }  // again at the next sync
    }
  }

  static func scan(_ name: String, _ addr: String, clear: Bool = false) throws -> RecorderScan {
    let n = Nearby()
    defer { n.stop() }
    Thread.sleep(forTimeInterval: clear ? 5 : 2.5)
    return try n.unique(name, addr, clear: clear)
  }

  // Candidate links stop after commit. They never create a live subscription or stop an existing source.
  static func perform(_ p: UserDefaults, _ name: String, _ address: String, scan: Nearby? = nil, select: Bool = false) throws {
    if select && !BoundDeviceStore.canAdd(p, name: name) {
      throw BoundDeviceError.deviceLimitReached(max: BoundDeviceStore.maxDevices)
    }
    let seen = try scan?.unique(name, address) ?? Self.scan(name, address)
    let a = try Ownership(p, name, seen.address, seen.flags, explicit: select)
    defer { a.close() }
    try a.open()
    if Bean.isBean(name) {
      let bean = BeanLink(chunks: a.queue.chunks, state: a.queue.support.appendingPathComponent("bean"),
                          sliceS: { 5 }, report: { _, _ in }, candidate: name)
      try bean.trial(a)
    } else {
      let gate: BleDeviceGate.Lease?
      if let uuid = UUID(uuidString: seen.address) {
        guard let acquired = BleDeviceGate.acquire(uuid, kind: .link, cancelFind: true) else {
          throw OwnershipError.denied
        }
        gate = acquired
      } else {
        gate = nil
      }
      defer { gate?.release() }
      let link = BleLink(chunks: a.queue.chunks, undated: a.queue.support, mirrors: a.queue.support,
                         sliceS: { 5 }, report: { _, _ in })
      try link.trial(a)
    }
    if select || (Bean.isBean(name) && a.active) {
      try a.select()
    }
  }

  static func migrate(_ p: UserDefaults) {
    if p.bool(forKey: "bindPending") || p.bool(forKey: "bindForce") {
      for k in ["bleName", "bleId", "bleModel", "bleFw", "bleOtaTransport"] { p.removeObject(forKey: k) }
      if p.string(forKey: "source") == "ble" { p.removeObject(forKey: "source"); p.set(false, forKey: "active") }
    }
    p.removeObject(forKey: "bindPending")
    p.removeObject(forKey: "bindForce")
    BoundDeviceStore.ensureMigrated(p)
  }

  private let store = UserDefaults.standard
  let prefs: UserDefaults, name: String, explicit: Bool
  private(set) var address: String
  private let account: UploadTarget, flags: Int, base: String, queue: UploadQueue
  private(set) var generation = ""
  private var me: TenantIdentity?, tenant: String?  // section 9 v2: long-term offline tenant certificate
  var offline: Bool { me != nil }
  var managed: Bool { offline }
  @Shared private var ended = false
  @Shared private(set) var committed = false
  private var now: Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }
  private var current: Bool {
    guard !ended && Recorder.queue === queue && queue.target?.server == account.server else { return false }
    if offline { return prefs.string(forKey: Self.tenantKey(base)) == tenant }
    return true
  }
  var valid: Bool { current }
  var active: Bool { valid && committed && BoundDeviceStore.contains(prefs, name: name, address: Bean.isBean(name) ? nil : address) }

  init(_ p: UserDefaults, _ n: String, _ addr: String, _ state: Int, explicit: Bool = false) throws {
    queue = Recorder.queue
    guard let a = queue.target, queue.prefs === p, Bean.isBean(n) || Ble.isFull(n) else { throw OwnershipError.denied }
    let session = Self.login
    bearer = !p.bool(forKey: "managedAuth") ? a.token : session?.queue === queue ? session?.bearer : nil
    account = a
    base = Self.trimmed(a.server)
    prefs = p; name = n; address = addr; flags = state; self.explicit = explicit
  }

  private func openV2() throws {
    do {
      let known = try Self.cached(base, prefs)
      guard let (who, id) = known ?? bearer.flatMap({ try? Self.certificate(base, $0, prefs) }) else {
        throw TenantAuthError.noCertificate
      }
      tenant = who
      me = id
      setGeneration()
      try requireOwnership(valid)
    } catch {
      Ble.authFailed(name, error)
      throw error
    }
  }

  /// The mirror's folder: a v2 recorder that starts empty for this tenant gets a new one.
  private func setGeneration(fresh: Bool = false) {
    let k = "v2fresh:" + name, n = prefs.object(forKey: k) as? Int ?? 0
    if fresh { prefs.set(n + 1, forKey: k) }
    generation = "v2." + (me?.anchor ?? "") + ".\(fresh ? n + 1 : n)"
  }

  func open() throws {
    try requireOwnership(current)
    if Bean.isBean(name) { return }  // D3200: pure offline direct link
    let advV2 = flags >= 0 && (flags & Ble.authsFlag) != 0
    if advV2 { store.set(true, forKey: "v2:" + name) }
    if advV2 || store.bool(forKey: "v2:" + name) || store.bool(forKey: "managed:" + name) {
      try openV2()
    }
  }

  func discover(_ auth: Bool, _ secure: Bool) throws {
    try requireOwnership(valid && !Bean.isBean(name))
    if auth || secure { store.set(true, forKey: "v2:" + name) }
    if auth && secure {
      if !offline { try openV2() }
      return
    }
    // Fail closed: half-present AUTH/AUTH_SECURE or a recorder previously seen as v2 never downgrades.
    try requireOwnership(!auth && !secure && !offline && !store.bool(forKey: "v2:" + name) && !store.bool(forKey: "managed:" + name))
  }

  func prove(send: (Int, Data, Double) throws -> Void, receive: (Double) throws -> Data, alive: () -> Bool) throws -> Data {
    guard let me else { throw OwnershipError.denied }
    do {
      let outcome = try TenantCertAuth.exchange(me, clock: { now }, enter: { state in
        try requireOwnership(valid)
        store.set(true, forKey: "v2:" + name)  // from now on never anything older
        // Claiming or re-binding is the person's act (adding it, or one-tap re-pair), never a reconnection's.
        if state != TenantCertAuth.bound && !explicit { throw TenantAuthError.notConfirmed }
        // Before the proof, not after the receipt: a lost receipt must not leave the old mirror in use.
        if state == TenantCertAuth.unbound { setGeneration(fresh: true) }
      }, erase: { seconds in
        guard Recorder.confirmErase(name, seconds, stillValid: { alive() && valid && Recorder.foregroundApp }), valid else { throw TenantAuthError.notConfirmed }
        setGeneration(fresh: true)
      }, send: { type, frame, limit in
        try requireOwnership(valid)
        try send(type, frame, limit)
      }, receive: receive)
      return Data([0, UInt8(outcome)])
    } catch {
      Ble.authFailed(name, error)
      throw error
    }
  }

  func commit(_ result: Data? = nil) throws {
    try requireOwnership(valid && managed == (result != nil))
    committed = true
  }

  func select() throws {
    try requireOwnership(valid && committed)
    let existing = BoundDeviceStore.find(prefs, name: name)
    _ = try BoundDeviceStore.upsert(prefs, name: name, address: address, enabled: existing?.enabled ?? true)
    if !generation.isEmpty { prefs.set(generation, forKey: "owner:" + name) }
  }

  // Main-thread, one-shot handoff from an authorized LR link to OTA DFU (both v2 and legacy firmware).
  @Shared private static var dfu: Ownership? = nil
  private static var waiting = false
  func prepareDfu() -> Bool {
    guard active, Self.dfu == nil, !Bean.isBean(name) else { return false }
    Self.dfu = self
    Self.waiting = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
      if let self, Self.dfu === self && Self.waiting { Self.finishDfu() }
    }
    return true
  }
  static func takeDfu(deviceName: String? = nil) -> Bool {
    guard waiting, dfu?.active == true else { return false }
    if let deviceName, dfu?.name != deviceName { return false }
    waiting = false
    return true
  }
  static func finishDfu() {
    let old = dfu
    dfu = nil; waiting = false
    old?.close()
  }

  func close() {
    if Self.dfu === self { return }
    ended = true
    committed = false
  }
}
