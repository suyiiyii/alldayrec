import Foundation
import Security

private typealias Object = [String: Any]
private func randomId() throws -> String {
  var b = [UInt8](repeating: 0, count: 16)
  try requireOwnership(SecRandomCopyBytes(kSecRandomDefault, 16, &b) == errSecSuccess)
  return Data(b).encoded
}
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

// One physical link. Only its serial worker requests or commits permits.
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
  private struct Selection {
    let queue: UploadQueue, name: String, address: String, until: Double
  }
  @Shared private static var selection: Selection? = nil
  static func maySwitch(_ p: UserDefaults) -> Bool {
    if p.string(forKey: "source") == "ble" { return p.string(forKey: "bleName") != nil }
    guard let s = selection else { return false }
    return s.queue === Recorder.queue && s.until > Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
      && p.string(forKey: "bleName") == s.name && p.string(forKey: "bleId") == s.address
  }
  static func clearSelection() { selection = nil }
  private let session: Login?, bearer: String?  // nil: a managed account not yet signed in again (offline): certificates only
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
  private static func certificate(_ base: String, _ bearer: String, _ p: UserDefaults, _ config: Object? = nil) throws -> Tenant {
    // The tenant's root is trusted from this answer on: never over plain HTTP.
    try requireOwnership(base.lowercased().hasPrefix("https://"))
    guard let cap = try (config ?? http(base, bearer, "client-config"))["recorder_ownership"] as? Object,
          try versions(cap).contains(2) else { throw TenantAuthError.noCertificate }
    let tenant = try cap.id("tenant_uid"), who = try cap.id("instance_id") + "/" + tenant
    let me = try TenantVault.identity(base + "\n" + who, tenant: tenant, now: seconds()) {
      try http(base, bearer, "recorder-ownership/certificate", $0)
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
    guard prepared != id, base.lowercased().hasPrefix("https://"), let bearer = p.bool(forKey: "managedAuth") ? login?.bearer : a.token else { return }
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
  static func perform(_ p: UserDefaults, _ name: String, _ address: String, scan: Nearby? = nil,
                      find: Int? = nil, media: String? = nil, select: Bool = false) throws {
    for round in 0...1 {
      let seen = try media == nil
        ? (round == 0 ? scan : nil)?.unique(name, address) ?? Self.scan(name, address)
        : RecorderScan(address: address, flags: -1)
      let a = try Ownership(p, name, seen.address, seen.flags, explicit: select)
      defer { a.close(wait: true) }
      let repair = !Bean.isBean(name) && select && p.string(forKey: "bleName") == name && p.string(forKey: "owner:" + name) != nil
        && (p.string(forKey: "bleId") != address || p.bool(forKey: "bleKicked"))
      try a.open(repair: repair, media: media)
      if media != nil { try a.locateRelease { try Self.scan(name, address, clear: true) } }
      if !a.managed && ["claim", "release"].contains(a.action) { try a.commit() }
      else if Bean.isBean(name) {
        try requireOwnership(find == nil)
        let bean = BeanLink(chunks: a.queue.chunks, state: a.queue.support.appendingPathComponent("bean"),
                            sliceS: { 5 }, report: { _, _ in }, candidate: name)
        try bean.trial(a)
      } else {
        let link = BleLink(chunks: a.queue.chunks, undated: a.queue.support, mirrors: a.queue.support,
                           sliceS: { 5 }, report: { _, _ in })
        try link.trial(a, find: find)
      }
      if a.action == "claim" { continue }
      if select || (Bean.isBean(name) && media == nil && a.active) {
        if p.string(forKey: "bleName") != name { for k in ["bleModel", "bleFw", "bleOtaTransport"] { p.removeObject(forKey: k) } }
        try a.select()
      }
      if find == nil && media == nil && a.active {
        selection = Selection(queue: a.queue, name: name, address: a.address, until: a.now + 30)
      }
      return
    }
    throw OwnershipError.denied
  }

  static func migrate(_ p: UserDefaults) {
    if p.bool(forKey: "bindPending") || p.bool(forKey: "bindForce") {
      for k in ["bleName", "bleId", "bleModel", "bleFw", "bleOtaTransport"] { p.removeObject(forKey: k) }
      if p.string(forKey: "source") == "ble" { p.removeObject(forKey: "source"); p.set(false, forKey: "active") }
    }
    p.removeObject(forKey: "bindPending")
    p.removeObject(forKey: "bindForce")
  }
  private struct Permit { let op: String, request: String, lease: String, until: Double, expires: Int }
  private static let lock = NSLock()
  private let store = UserDefaults.standard
  let prefs: UserDefaults, name: String, explicit: Bool
  private(set) var address: String
  private let account: UploadTarget, flags: Int, base: String, queue: UploadQueue
  private var common: Object, target: Object, issuer = Data(), owner = false, manage = false, legacy = false
  private(set) var generation = ""
  private var me: TenantIdentity?, tenant: String?  // section 9 v2: this connection needs no server
  var offline: Bool { me != nil }
  // Never wait for the HTTP worker on the CoreBluetooth callback queue.
  private let transaction = NSLock()
  private var cancellable: Permit?
  @Shared private var pending: Permit? = nil
  @Shared private var use: Permit? = nil
  @Shared private var deadline = 0.0
  @Shared private var ended = false
  @Shared private(set) var committed = false
  var managed: Bool { offline || !issuer.isEmpty }
  var action: String { pending?.op ?? "connect" }
  // v2: the recorder itself keeps one tenant's audio only, whichever of its phones recorded first
  var floor: Int64 { legacy || offline ? 0 : (prefs.object(forKey: "floor:" + generation) as? NSNumber)?.int64Value ?? Int64.max }
  var due: Bool { !legacy && left <= 120 }
  private var now: Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }
  var left: Double { deadline - now }
  private var current: Bool {
    guard !ended && Recorder.queue === queue else { return false }
    // a renewed sign-in of the same account does not end a link that never needed it
    if offline { return queue.target?.server == account.server && prefs.string(forKey: Self.tenantKey(base)) == tenant }
    return session === Self.login && queue.target == account
  }
  var valid: Bool { current && left > 0 }
  var active: Bool { valid && committed && prefs.string(forKey: "bleName") == name && (Bean.isBean(name) || prefs.string(forKey: "bleId") == address) }

  init(_ p: UserDefaults, _ n: String, _ addr: String, _ state: Int, explicit: Bool = false) throws {
    queue = Recorder.queue
    guard let a = queue.target, queue.prefs === p, Bean.isBean(n) || Ble.isFull(n) else { throw OwnershipError.denied }
    session = Self.login
    bearer = !p.bool(forKey: "managedAuth") ? a.token : session?.queue === queue ? session?.bearer : nil
    account = a
    base = Self.trimmed(a.server)
    prefs = p; name = n; address = addr; flags = state; self.explicit = explicit
    common = ["ownership_version": 1, "session_id": try randomId()]
    target = ["family": Bean.isBean(n) ? "bean" : "lr", "device_name": n]
  }
  private func call(_ path: String, _ body: Object? = nil) throws -> Object {
    let cleanup = path == "close" || (path == "commit" && ["cancelled", "uncertain"].contains(body?["outcome"] as? String ?? ""))
    try requireOwnership(cleanup || current)
    guard let bearer else { throw OwnershipError.denied }
    let r = try Self.http(base, bearer, body == nil ? "client-config" : "recorder-ownership/" + path, body)
    // Keep a late permit response so cleanup can still return it to the original session.
    try requireOwnership(cleanup || current || !["config", "query", "grant", "result"].contains(path))
    return r
  }
  private func post(_ path: String, _ id: String, _ op: String, _ decision: String, _ args: Object) throws -> Object {
    var body = common.merging(args) { a, _ in a }
    body["request_id"] = id
    let r = try call(path, body)
    guard try r.number("ownership_version") == 1, r["request_id"] as? String == id,
          r["action"] as? String == op, r["decision"] as? String == decision,
          decision == "uncertain" ? r["reason"] as? String == "verify_required" : r["reason"] is NSNull
    else { throw OwnershipError.denied }
    return r
  }
  private func reference(_ p: Permit) -> Object { target.merging(["lease_id": p.lease, "action": p.op]) { a, _ in a } }
  private func echoes(_ r: Object, grant: Bool = false) throws {
    for (k, v) in target { try requireOwnership((v as? NSObject)?.isEqual(r[k]) == true) }
    guard try r.number("owner_epoch") == target.number("owner_epoch"), try r.number("min_protocol") == (managed ? 1 : 0),
          try r.number("server_time") > 0, try r.number("expires_at") > 0,
          try (grant ? 1...300 : 300...300).contains(r.number("expires_at") - r.number("server_time")) else { throw OwnershipError.denied }
  }
  private func reserve(_ op: String, _ media: String? = nil) throws {
    transaction.lock(); defer { transaction.unlock() }
    var args = target, path = op
    switch op {
    case "renew": args["lease_id"] = use?.lease
    case "claim", "release": args["confirmed"] = true; args["media"] = media
    default:
      path = "lease"; args["action"] = op
      if op == "board_clear" { args["confirmed"] = true; args["previous_lease_id"] = use?.lease }
    }
    let id = try randomId(), start = now
    let r = try post(path, id, op, "permitted", args)
    try echoes(r)
    pending = Permit(op: op, request: id, lease: try r.binary("lease_id", 16).encoded, until: start + 300, expires: try r.number("expires_at"))
    cancellable = op == "board_clear" ? nil : pending
    deadline = min(use?.until ?? .infinity, start + 300)
    guard valid else { close(); throw OwnershipError.denied }
  }

  private func openOffline(_ config: Object? = nil, media: String?) throws {
    do {
      try requireOwnership(media == nil)  // v2 has no transfer on the server: a long press, then the other tenant's phone
      let config = config?["recorder_ownership"] == nil ? nil : config  // a server that no longer knows of recorders: as without one
      let known = try config == nil ? Self.cached(base, prefs) : nil
      guard let (who, id) = known ?? bearer.flatMap({ try? Self.certificate(base, $0, prefs, config) }) else { throw TenantAuthError.noCertificate }
      tenant = who
      me = id
      deadline = .infinity
      setGeneration()
      try requireOwnership(valid)
    } catch {
      Ble.authFailed(name, error)
      throw error
    }
  }
  /// The mirror's folder: a recorder that starts empty for this tenant gets a new one.
  private func setGeneration(fresh: Bool = false) {
    let k = "v2fresh:" + name, n = prefs.object(forKey: k) as? Int ?? 0
    if fresh { prefs.set(n + 1, forKey: k) }
    generation = "v2." + (me?.anchor ?? "") + ".\(fresh ? n + 1 : n)"
  }

  func open(repair: Bool = false, media: String? = nil) throws {
    let bean = Bean.isBean(name), adv = !bean && flags >= 0 && flags & 32 != 0
    if adv { store.set(true, forKey: "managed:" + name) }
    // A recorder that asks for proof speaks v2 unless it was set up for v1: a pinned key here, or the server's record.
    let pinned = store.string(forKey: "instance:" + base).flatMap { store.string(forKey: "hw:" + $0 + ":" + name) } != nil
    let proof = !bean && store.bool(forKey: "managed:" + name)
    if proof && store.bool(forKey: "v2:" + name) { return try openOffline(media: media) }
    let config: Object
    do { config = try call("config") } catch {
      if proof && !pinned { return try openOffline(media: media) }
      throw error
    }
    if proof && !pinned, (try? Self.versions(config["recorder_ownership"] as? Object ?? [:]).contains(1)) != true {
      return try openOffline(config, media: media)
    }
    if config["recorder_ownership"] == nil {
      // CoreBluetooth has no API to attest an existing LR bond before an encrypted read.
      try requireOwnership(bean && !explicit && !repair && media == nil && !store.bool(forKey: "v1:" + base)
        && prefs.string(forKey: "bleName") == name
        && prefs.object(forKey: "beanSince:" + name) != nil && !prefs.bool(forKey: "bleKicked"))
      legacy = true; deadline = .infinity
      return
    }
    store.set(true, forKey: "v1:" + base)
    guard let cap = config["recorder_ownership"] as? Object, try cap.number("ownership_version") == 1,
          let rights = cap["permissions"] as? [String], rights.allSatisfy({ ["use","manage"].contains($0) }),
          let versions = try? Self.versions(cap) else { throw OwnershipError.denied }
    if !(cap["credential_id"] is NSNull) { _ = try cap.id("credential_id") }
    manage = rights.contains("manage")
    let ids = ["instance_id","tenant_uid","subject_id"]
    for k in ids { common[k] = try cap.id(k) }
    let instance = try cap.id("instance_id"), key = instance + ":" + name
    try Self.lock.withLock {
      if let old = store.string(forKey: "instance:" + base) { try requireOwnership(old == instance) }
      store.set(instance, forKey: "instance:" + base)
      let install = try store.string(forKey: "ownershipInstall") ?? randomId()
      store.set(install, forKey: "ownershipInstall"); common["install_id"] = install
    }
    let known = store.string(forKey: "ref:" + key)
    if repair { try requireOwnership(known != nil) }
    target["device_ref"] = known as Any? ?? NSNull()
    target["hardware_id"] = store.object(forKey: "hw:" + key) ?? NSNull()
    let view = try post("query", randomId(), "query", "ok", target)
    guard let r = view["record"] as? Object, let state = view["state"] as? String,
          r["family"] as? String == target["family"] as? String, r["device_name"] as? String == name,
          ["private","tenant"].contains(try r.id("shared_scope")) else { throw OwnershipError.denied }
    owner = state == "owned_by_me"
    if owner {
      guard let who = r["owner_subject"] as? Object else { throw OwnershipError.denied }
      for k in ids { try requireOwnership(try who.id(k) == cap.id(k)) }
    }
    let ref = try r.id("device_ref"), epoch = try r.number("owner_epoch")
    try requireOwnership((known == nil || known == ref) && (0...0xffffffff).contains(epoch))
    target["device_ref"] = ref; target["owner_epoch"] = epoch
    generation = "\(instance).\(ref).\(epoch)"
    if try r.number("min_protocol") == 1 {
      store.set(true, forKey: "managed:" + name)
      try requireOwnership(!bean && (flags < 0 || adv) && r["identity_level"] as? String == "verified"
                           && versions.contains(1) && base.hasPrefix("https://"))
      let hw = try r.binary("hardware_id", 32).encoded
      issuer = try cap.binary("issuer_key", 32)
      if let old = store.string(forKey: "issuer:" + instance) { try requireOwnership(old == issuer.encoded) }
      if let old = store.string(forKey: "hw:" + key) { try requireOwnership(old == hw) }
      target["hardware_id"] = hw
      store.set(issuer.encoded, forKey: "issuer:" + instance); store.set(hw, forKey: "hw:" + key)
    } else {
      if proof && !pinned { return try openOffline(config, media: media) }
      guard !proof, try r.number("min_protocol") == 0,
            r["identity_level"] as? String == "legacy", r["hardware_id"] is NSNull else { throw OwnershipError.denied }
    }
    store.set(ref, forKey: "ref:" + key)
    if let media {
      try requireOwnership(owner && manage && ["cleared", "replaced"].contains(media))
      try reserve("release", media)
    } else if state == "unowned" {
      try requireOwnership(explicit && !repair && manage && rights.contains("use") && r["owner_subject"] is NSNull)
      try reserve("claim")
    } else {
      try requireOwnership(RecorderAccess.canUse(state, use: rights.contains("use"), shared: r["shared_scope"] as? String == "tenant"))
      if !owner { try requireOwnership(r["owner_subject"] == nil) }
      if repair { try requireOwnership(prefs.string(forKey: "owner:" + name) == generation) }
      try reserve(repair ? "repair" : "connect")
    }
  }

  func locateRelease(_ scan: () throws -> RecorderScan) throws {
    try requireOwnership(action == "release" && valid)
    guard managed else { return }
    let seen = try scan()
    try requireOwnership(seen.flags >= 0 && seen.flags & 32 != 0 && valid)
    address = seen.address // The challenge must still prove the pinned hardware key.
  }

  func discover(_ auth: Bool, _ secure: Bool) throws {
    if auth || secure { store.set(true, forKey: "managed:" + name) }
    try requireOwnership(valid && auth == managed && secure == managed)
  }
  func next(clear: Bool) throws {
    try requireOwnership(active && !legacy && !offline && (!clear || RecorderAccess.canClear(bean: Bean.isBean(name), owner: owner, manage: manage)))
    committed = false
    try reserve(clear ? "board_clear" : "renew")
  }
  private func proveOffline(_ me: TenantIdentity, send: (Int, Data, Double) throws -> Void, receive: (Double) throws -> Data, alive: () -> Bool) throws -> Data {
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
  func prove(send: (Int, Data, Double) throws -> Void, receive: (Double) throws -> Data, alive: () -> Bool) throws -> Data {
    if let me { return try proveOffline(me, send: send, receive: receive, alive: alive) }
    guard let p = pending else { throw OwnershipError.denied }
    let req: Object = ["request_id": p.request]
    return try RecorderAuth.exchange(action: p.op, request: req.binary("request_id", 16),
      device: target.binary("hardware_id", 32), epoch: target.number("owner_epoch"), issuer: issuer,
      left: { valid ? left : 0 }, send: send, receive: receive, grant: { hello, challenge in
        var args = reference(p)
        args["hello"] = hello.encoded; args["challenge"] = challenge.encoded
        try transaction.withLock {
          try requireOwnership(valid)
          if p.op == "claim" || p.op == "release" { cancellable = nil }
        }
        let r = try post("grant", p.request, p.op, "permitted", args)
        try echoes(r, grant: true)
        let ticket = try r.binary("grant", 151)
        let ttl = Int(ticket[85]) + 256 * Int(ticket[86])
        try requireOwnership(try r.number("expires_at") == p.expires && r["lease_id"] as? String == p.lease
          && ttl == p.expires - r.number("server_time") - 1)
        return try (ticket, r.binary("board_key", 32))
      })
  }
  func commit(_ result: Data? = nil) throws {
    transaction.lock(); defer { transaction.unlock() }
    try requireOwnership(valid)
    try requireOwnership(managed == (result != nil))
    if legacy || offline { committed = true; return }
    guard let p = pending else { throw OwnershipError.denied }
    var args = reference(p)
    args["outcome"] = "ok"; args["result"] = result?.encoded
    func submit() throws -> Object { try post("commit", p.request, p.op, "committed", args) }
    let view: Object
    do { view = try submit() } catch is URLError {
      var query = common; query["request_id"] = p.request
      let status = try call("result", query)
      try requireOwnership(status["request_id"] as? String == p.request && status["action"] as? String == p.op && valid)
      view = try status["decision"] as? String == "permitted" ? submit() : status
    }
    let changed = ["claim", "release"].contains(p.op)
    let expected = p.op == "release" ? "unowned" : owner || p.op == "claim" ? "owned_by_me" : "shared_with_me"
    try requireOwnership(try view.number("ownership_version") == 1 && view["decision"] as? String == "committed")
    cancellable = nil
    use = changed || p.op == "board_clear" ? nil : p
    guard valid, view["state"] as? String == expected, let r = view["record"] as? Object,
          view["reason"] is NSNull, try r.id("family") == target.id("family"), try r.id("device_name") == name,
          try r.number("min_protocol") == (managed ? 1 : 0), try r.id("device_ref") == target.id("device_ref"), (r["hardware_id"] as? NSObject)?.isEqual(target["hardware_id"]) == true,
          try r.number("owner_epoch") == target.number("owner_epoch") + (changed ? 1 : 0) else { throw OwnershipError.denied }
    guard use != nil else { return }
    deadline = p.until
    if prefs.object(forKey: "floor:" + generation) == nil { prefs.set(Recorder.now(), forKey: "floor:" + generation) }
    committed = true
  }
  func select() throws {
    try requireOwnership(valid && committed)
    prefs.set(name, forKey: "bleName"); prefs.set(address, forKey: "bleId")
    prefs.set(generation, forKey: "owner:" + name); prefs.removeObject(forKey: "bleKicked")
  }
  @discardableResult func uncertain() -> Bool {
    guard let p = pending else { return false }
    var args = reference(p); args["outcome"] = "uncertain"
    return (try? post("commit", p.request, p.op, "uncertain", args)) != nil
  }
  // Main-thread, one-shot handoff. Retain the lease across the deliberate disconnect only.
  @Shared private static var dfu: Ownership? = nil
  private static var waiting = false
  func prepareDfu() -> Bool {
    guard !legacy, active, left > 120, Self.dfu == nil, !Bean.isBean(name) else { return false }
    Self.dfu = self
    Self.waiting = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
      if let self, Self.dfu === self && Self.waiting { Self.finishDfu() }
    }
    if left.isFinite {
      DispatchQueue.main.asyncAfter(deadline: .now() + left) { [weak self] in
        if let self, Self.dfu === self { Self.finishDfu() }
      }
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
  func close(wait: Bool = false) {
    if Self.dfu === self { return }
    ended = true; committed = false
    if wait { releaseLeases() }
    else { Thread.detachNewThread { [self] in releaseLeases() } }
  }

  private func releaseLeases() {
    transaction.lock(); defer { transaction.unlock() }
    let reservation = cancellable, active = use
    cancellable = nil; use = nil; committed = false
    if let p = reservation {
      var args = reference(p)
      args["outcome"] = "cancelled"
      _ = try? post("commit", p.request, p.op, "cancelled", args)
    }
    if let p = active { _ = try? post("close", p.request, p.op, "ok", reference(p)) }
  }
}
