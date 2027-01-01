// Which of the two ways a recorder is connected to. One that asks for proof (LR_AUTHS in its advertisement, or AUTH among
// its characteristics) gets the signed-in tenant's certificate (docs/PROTOCOLS.md section 9, TenantCertAuth.swift), which
// needs the server once. An older one and the D3200 are plain Bluetooth: no server and no account check.
import Foundation

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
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

/// One physical link's leave to use its recorder, for the account that was signed in as it was made.
final class Ownership {
  @Shared private static var login: (queue: UploadQueue, bearer: String)? = nil  // a managed account's, for its certificate only
  static func updateLogin(_ queue: UploadQueue, _ value: String?) {
    login = value.flatMap { $0.isEmpty ? nil : (queue, $0) }
    prepare(queue)
  }
  /// nil: a managed account not yet signed in again (offline)
  private static func bearer(_ queue: UploadQueue) -> String? {
    guard queue.prefs.bool(forKey: "managedAuth") else { return queue.target?.token }
    return login.flatMap { $0.queue === queue ? $0.bearer : nil }
  }
  private static let web: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.httpCookieStorage = nil
    c.httpShouldSetCookies = false
    c.urlCredentialStorage = nil
    c.urlCache = nil
    c.timeoutIntervalForResource = 10
    return URLSession(configuration: c, delegate: NoRedirect(), delegateQueue: nil)
  }()
  /// Blocks its thread, never CoreBluetooth's or main.
  private static func http(_ base: String, _ bearer: String, _ path: String, _ body: [String: Any]? = nil) throws -> [String: Any] {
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
    guard let r = try JSONSerialization.jsonObject(with: box.wrappedValue.get()) as? [String: Any] else { throw OwnershipError.denied }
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
    let (instance, tenant) = try account(http(base, bearer, "client-config")), who = instance + "/" + tenant
    let me = try TenantVault.identity(base + "\n" + who, tenant: tenant, now: seconds()) {
      try http(base, bearer, "recorder-ownership/certificate", $0)
    }
    p.set(who, forKey: tenantKey(base))
    return (who, me)
  }
  /// The signed-in account as client-config names it; throws when the server issues no certificates.
  static func account(_ config: [String: Any]) throws -> (instance: String, tenant: String) {
    guard let cap = config["recorder_ownership"] as? [String: Any], (cap["protocol_versions"] as? [Int])?.contains(2) == true
    else { throw TenantAuthError.noCertificate }
    return try (cap.id("instance_id"), cap.id("tenant_uid"))
  }
  @Shared private static var prepared: String? = nil
  /// At sign-in and each start, once an account and server address (it may move): the certificate is there before the
  /// first recorder is, and a server set up anew under the same address is noticed.
  private static func prepare(_ queue: UploadQueue) {
    guard let a = queue.target else { return }
    let p = queue.prefs, base = trimmed(a.server), id = queue.key + "\n" + base
    guard prepared != id, base.lowercased().hasPrefix("https://"), let bearer = bearer(queue) else { return }
    prepared = id
    Thread.detachNewThread {
      if (try? certificate(base, bearer, p)) == nil, prepared == id { prepared = nil }  // again at the next sync
    }
  }

  /// What a recorder told to forget its phones advertises now: it may go by a new address, so a new identifier.
  static func forgotten(_ name: String, _ addr: String) throws -> RecorderScan {
    let n = Nearby()
    defer { n.stop() }
    Thread.sleep(forTimeInterval: 5)
    return try n.unique(name, addr, clear: true)
  }

  /// The person adds a recorder: paired with (and claimed, if it asks for proof) on a link of its own, which streams
  /// nothing and leaves the source in use alone; then it is the bound one.
  static func bind(_ p: UserDefaults, _ name: String, _ address: String, scan: Nearby) throws {
    let seen = try scan.unique(name, address)
    let a = try Ownership(p, name, seen.address, seen.flags, explicit: true), q = a.queue
    defer { a.close() }
    try a.open()
    if Bean.isBean(name) {
      try BeanLink(chunks: q.chunks, state: q.support.appendingPathComponent("bean"), sliceS: { 5 }, report: { _, _ in },
                   candidate: name).trial(a)
    } else {
      try BleLink(chunks: q.chunks, undated: q.support, mirrors: q.support, sliceS: { 5 }, report: { _, _ in }).trial(a)
    }
    if p.string(forKey: "bleName") != name {
      for k in ["bleModel", "bleFw", "bleOtaTransport"] { p.removeObject(forKey: k) }
      if Bean.isBean(name) { p.set(Recorder.now(), forKey: "beanSince:" + name) }  // its files from here on are this phone's
    }
    try a.select()
  }

  static func migrate(_ p: UserDefaults) {
    if p.bool(forKey: "bindPending") || p.bool(forKey: "bindForce") {
      for k in ["bleName", "bleId", "bleModel", "bleFw", "bleOtaTransport"] { p.removeObject(forKey: k) }
      if p.string(forKey: "source") == "ble" { p.removeObject(forKey: "source"); p.set(false, forKey: "active") }
    }
    p.removeObject(forKey: "bindPending")
    p.removeObject(forKey: "bindForce")
  }

  private let store = UserDefaults.standard
  let prefs: UserDefaults, name: String, address: String, explicit: Bool
  private let server: String, flags: Int, base: String, queue: UploadQueue
  private(set) var generation = ""  // the mirror's folder under the recorder's: a plain one's is the recorder's own
  private var me: TenantIdentity?, tenant: String?
  private var proven = false
  @Shared private var ended = false
  @Shared private(set) var committed = false
  /// This recorder gets the certificate; false: a plain link.
  var managed: Bool { me != nil }
  /// The account is still the one the link was made for. A renewed sign-in of it ends nothing.
  var valid: Bool {
    !ended && Recorder.queue === queue && queue.target?.server == server
      && (me == nil || prefs.string(forKey: Self.tenantKey(base)) == tenant)
  }
  var active: Bool { valid && committed && prefs.string(forKey: "bleName") == name && (Bean.isBean(name) || prefs.string(forKey: "bleId") == address) }

  init(_ p: UserDefaults, _ n: String, _ addr: String, _ state: Int = -1, explicit: Bool = false) throws {
    queue = Recorder.queue
    guard let a = queue.target, queue.prefs === p, Bean.isBean(n) || Ble.isFull(n) else { throw OwnershipError.denied }
    server = a.server
    base = Self.trimmed(a.server)
    prefs = p; name = n; address = addr; flags = state; self.explicit = explicit
  }

  /// Before the connection: the certificate for a recorder that asks for proof, or ever did (`v2:<name>`): never
  /// anything older again. The cached one needs no server; none to be had means no connection, so no pairing either.
  func open() throws {
    if Bean.isBean(name) { return }
    if flags >= 0 && flags & 32 != 0 { store.set(true, forKey: "v2:" + name) }
    guard store.bool(forKey: "v2:" + name) else { return }
    do {
      guard let (who, id) = try Self.cached(base, prefs) ?? Self.bearer(queue).flatMap({ try? Self.certificate(base, $0, prefs) })
      else { throw TenantAuthError.noCertificate }
      tenant = who
      me = id
      setGeneration()
      try requireOwnership(valid)
    } catch {
      Ble.authFailed(name, error)
      throw error
    }
  }
  /// A recorder that starts empty for this tenant gets a new folder.
  private func setGeneration(fresh: Bool = false) {
    let k = "v2fresh:" + name, n = prefs.object(forKey: k) as? Int ?? 0
    if fresh { prefs.set(n + 1, forKey: k) }
    generation = "v2." + (me?.anchor ?? "") + ".\(fresh ? n + 1 : n)"
  }

  /// What the connected recorder has. One that asks for proof unannounced is refused this once: open() knows it next time.
  func discover(_ auth: Bool, _ secure: Bool) throws {
    if auth || secure { store.set(true, forKey: "v2:" + name) }
    try requireOwnership(valid && auth == managed && secure == managed)
  }

  /// This link found out that the recorder asks for proof: the next one brings it.
  var learned: Bool { !managed && store.bool(forKey: "v2:" + name) }

  /// The certificate exchange; its outcome (section 9.D).
  func prove(send: (Int, Data, Double) throws -> Void, receive: (Double) throws -> Data, alive: () -> Bool) throws -> Int {
    do {
      guard let me else { throw OwnershipError.denied }
      let outcome = try TenantCertAuth.exchange(me, clock: { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }, enter: { state in
        try requireOwnership(valid)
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
      proven = true
      return outcome
    } catch {
      Ble.authFailed(name, error)
      throw error
    }
  }
  /// Nothing of the recorder is used before this.
  func commit() throws {
    try requireOwnership(valid && proven == managed)
    committed = true
  }
  func select() throws {
    try requireOwnership(valid && committed)
    prefs.set(name, forKey: "bleName"); prefs.set(address, forKey: "bleId")
    prefs.removeObject(forKey: "bleKicked")
  }

  // Main-thread, one-shot handoff: an update goes only to the recorder this app was just connected to.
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
  static func takeDfu() -> Bool {
    guard waiting, dfu?.active == true else { return false }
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
    ended = true; committed = false
  }
}
