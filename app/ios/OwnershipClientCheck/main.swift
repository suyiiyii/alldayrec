// Run check.py from app/. Exercises v2-only client-config, pure offline D3200/legacy LR links,
// and offline v2 tenant-certificate auth with fail-closed downgrade protection.
import CryptoKit
import Foundation

@propertyWrapper final class Shared<T> {
  private var value: T
  private let lock = NSLock()
  init(wrappedValue: T) { value = wrappedValue }
  var wrappedValue: T {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
}

final class UserDefaults {
  static let standard = UserDefaults()
  private var data = [String: Any]()
  func bool(forKey k: String) -> Bool { data[k] as? Bool ?? false }
  func object(forKey k: String) -> Any? { data[k] }
  func string(forKey k: String) -> String? { data[k] as? String }
  func removeObject(forKey k: String) { data[k] = nil }
  func set(_ v: Any?, forKey k: String) { data[k] = v }
}
struct UploadTarget: Equatable { let server: String; var token = "example" }
final class UploadQueue {
  let key = "account", prefs = UserDefaults(), support = URL(fileURLWithPath: "."), chunks = URL(fileURLWithPath: ".")
  var target: UploadTarget? = UploadTarget(server: CommandLine.arguments[1])
}
enum Recorder {
  static let queue = UploadQueue()
  static func now() -> Int64 { 123456 }
  static var erase = false, asked = 0, foregroundApp = true
  static func confirmErase(_ name: String, _ seconds: Double, stillValid: () -> Bool) -> Bool {
    asked += 1
    return stillValid() && erase
  }
}
enum Bean { static func isBean(_ n: String) -> Bool { n.hasPrefix("D3200-") } }
enum Ble {
  static let authsFlag = 0x20
  static func isFull(_ n: String) -> Bool { n.hasPrefix("LR-") }
  static var failures = [TenantAuthError?]()
  static func authFailed(_ name: String, _ error: Error) { failures.append(error as? TenantAuthError) }
}
final class Nearby {
  var rows = [[String: Any]]()
  func stop() {}
  func unique(_ n: String, _ a: String, clear: Bool = false) throws -> RecorderScan {
    try RecorderScan.unique(rows, n, a, rotation: clear)
  }
}
final class BeanLink {
  init(chunks: URL, state: URL, sliceS: () -> Int, report: (String, Any) -> Void, candidate: String) {}
  func trial(_ a: Ownership) throws {
    precondition(a.address == "fresh" && a.prefs.string(forKey: "bleId") == "old" && !a.managed)
    try a.commit()
  }
}
final class BleLink {
  init(chunks: URL, undated: URL, mirrors: URL, sliceS: () -> Int, report: (String, Any) -> Void) {}
  func trial(_ a: Ownership) throws { fatalError("unexpected LR connection") }
}

let prefs = Recorder.queue.prefs, bean = "D3200-CAFE", legacyLr = "LR-P1-1234", r2c = "LR-R2C-C3D4"
let queue = Recorder.queue

// 1. D3200 bean: pure offline direct path (even against plain http:// server, zero HTTP calls)
prefs.set("mic", forKey: "source")
prefs.set(bean, forKey: "bleName")
prefs.set("old", forKey: "bleId")
let scan = Nearby()
let row: [String: Any] = ["name": bean, "address": "fresh", "fullNameConfirmed": true, "busy": false, "flags": 128]
for invalid in [["address": "another"], ["busy": true], ["fullNameConfirmed": false]] as [[String: Any]] {
  scan.rows = [row.merging(invalid) { _, new in new }]
  if invalid["address"] != nil { scan.rows.append(row) }
  precondition((try? scan.unique(bean, "old")) == nil)
}
scan.rows = [row]
try Ownership.perform(prefs, bean, "old", scan: scan, select: true)
precondition(Ownership.maySwitch(prefs) && prefs.string(forKey: "bleId") == "fresh")
prefs.removeObject(forKey: "bleName")
precondition(!Ownership.maySwitch(prefs))
prefs.set(bean, forKey: "bleName")
precondition(Ownership.maySwitch(prefs))  // bound device stays switchable from mic -> ble without v1 verifySource
let reconnect = try Ownership(prefs, bean, "next", 0)
try reconnect.open()
precondition(!reconnect.managed && !reconnect.offline)
try reconnect.commit()
precondition(reconnect.active)
try reconnect.select()
precondition(prefs.string(forKey: "bleId") == "next")
precondition(!reconnect.prepareDfu())  // beans do not run LR DFU
reconnect.close()
precondition(!reconnect.valid)

// 2. Legacy LR firmware (no LR_AUTHS, no AUTH): pure offline direct path + OTA DFU handoff
let legacy = try Ownership(prefs, legacyLr, "legacy-id", 1)
try legacy.open()
precondition(!legacy.managed && !legacy.offline)
try legacy.discover(false, false)
precondition(!legacy.managed)
try legacy.commit()
try legacy.select()
precondition(legacy.active && legacy.generation.isEmpty)
precondition(legacy.prepareDfu())
legacy.close()  // held across deliberate disconnect for DFU
precondition(legacy.valid && Ownership.takeDfu())
Ownership.finishDfu()
precondition(!legacy.valid)

// Address rotation scan check for R2C boards
scan.rows = [["name": "LR-R2C-A1B2", "address": "new", "fullNameConfirmed": true, "busy": false, "state": 32]]
precondition((try? scan.unique("LR-R2C-A1B2", "old")) == nil)
let rotated = try scan.unique("LR-R2C-A1B2", "old", clear: true)
precondition(rotated.address == "new" && rotated.flags == 32)

// 3. v2-only client-config parsing (only protocol_versions: [2], certificate_endpoint, instance_id, tenant_uid — no issuer_key or v1 fields)
var items = [String: Data]()
TenantVault.read = { items[$0] }
TenantVault.write = { items[$0] = $1 }
let server = "https://127.0.0.1:1", clock = UInt64(Date().timeIntervalSince1970)
queue.target = UploadTarget(server: server, token: "example")
var httpPaths = [String]()
var configBlock: [String: Any] = [
  "instance_id": "inst-v2",
  "tenant_uid": "tenant-v2",
  "protocol_versions": [2],
  "certificate_endpoint": "/api/recorder-ownership/certificate",
]
let issuing: (String, String, String, [String: Any]?) throws -> [String: Any] = { base, bearer, path, body in
  precondition(base == server && !bearer.isEmpty)
  httpPaths.append(path)
  if path == "client-config" {
    return ["recorder_ownership": configBlock]
  }
  precondition(path == "recorder-ownership/certificate")
  let phone = try body!.binary("phone_pub", 32)
  let root = testKey("root", "v2")
  let cert = issue(root, "tenant-v2", phone, at: clock)
  return [
    "ok": true, "protocol_version": 2, "cert_version": 1,
    "tenant_id": "tenant-v2",
    "tenant_id_hash": TenantCert.sha256(Data("tenant-v2".utf8)).encoded,
    "tenant_root_pub": root.publicKey.rawRepresentation.encoded,
    "phone_pub": phone.encoded,
    "issued_at": Int(clock), "expires_at": Int(clock) + 3_153_600_000,
    "cert": cert.encoded,
  ]
}
Ownership.transport = issuing
// Reject v1-only config and bad certificate_endpoint before accepting v2-only config
configBlock["protocol_versions"] = [1]
precondition((try? Ownership(prefs, "LR-R2C-V2CFG", "p", 0x20).open()) == nil)
configBlock["protocol_versions"] = [2]
configBlock["certificate_endpoint"] = "/api/evil"
precondition((try? Ownership(prefs, "LR-R2C-V2CFG", "p", 0x20).open()) == nil)
configBlock["certificate_endpoint"] = "/api/recorder-ownership/certificate"
httpPaths.removeAll()
let fetched = try Ownership(prefs, "LR-R2C-V2CFG", "p", 0x20)
try fetched.open()
precondition(fetched.managed && fetched.offline && httpPaths == ["client-config", "recorder-ownership/certificate"])
precondition(prefs.string(forKey: "certTenant:" + server) == "inst-v2/tenant-v2")
fetched.close()

// Subsequent links with server unreachable: uncached fails with .noCertificate, cached succeeds with ZERO network calls.
var offlineCalls = 0
Ownership.transport = { _, _, _, _ in
  offlineCalls += 1
  throw URLError(.notConnectedToInternet)
}
items.removeAll()
prefs.removeObject(forKey: "certTenant:" + server)
Ble.failures.removeAll()

// 4. Offline v2 tenant certificates (section 9 v2), fail-closed anti-downgrade, and GATT upgrade from flags == -1
func seed(_ tenant: String) {
  let key = testKey("phone", tenant)
  items[server + "\ni/" + tenant] = key.rawRepresentation + issue(testKey("root", tenant), tenant, key.publicKey.rawRepresentation, at: clock - 60)
}
var linked = true
func link(_ board: FakeBoard, explicit: Bool = false, flags: Int = 33, device: String = r2c) throws -> Ownership {
  let a = try Ownership(prefs, device, "peer", flags, explicit: explicit)
  try a.open()
  board.connect()
  try a.discover(true, true)
  precondition(a.managed && a.offline)
  try a.commit(a.prove(send: { type, frame, _ in board.write(type, frame) }, receive: { _ in
    guard let f = board.indication() else { throw OwnershipError.denied }
    return f
  }, alive: { linked }))
  try a.select()
  precondition(a.active)
  return a
}
let board = FakeBoard()
precondition((try? link(board)) == nil && Ble.failures == [.noCertificate] && board.writes.isEmpty)  // none cached: no pairing either
func refusal(_ explicit: Bool = false) -> String? {
  do { _ = try link(board, explicit: explicit); return nil } catch { return deniedCode(error) }
}
precondition(refusal() == "accountUnverified" && refusal(true) == "accountUnverified")
// A cached certificate that is not valid now: renewed online, and offline the account cannot be verified. Issued an hour
// ahead, as one that lasts 100 years cannot have run out yet; cached() refuses both the same way.
do {
  let offline = Ownership.transport, account = server + "\ninst-v2/tenant-v2", phone = testKey("phone", "tenant-v2")
  let invalid = phone.rawRepresentation + issue(testKey("root", "tenant-v2"), "tenant-v2", phone.publicKey.rawRepresentation, at: clock + 3600)
  items[account] = invalid
  prefs.set("inst-v2/tenant-v2", forKey: "certTenant:" + server)
  precondition(refusal() == "accountUnverified" && items[account] == invalid && board.writes.isEmpty)
  Ownership.transport = issuing
  let renewed = try Ownership(prefs, r2c, "peer", 33)
  try renewed.open()
  precondition(renewed.offline && items[account] != invalid && items[account]!.prefix(32) == phone.rawRepresentation)
  renewed.close()
  Ownership.transport = offline
  precondition((try? Ownership(prefs, r2c, "peer", 33).open()) != nil)  // the renewed one is cached
  items.removeAll()
}
seed("t"); seed("u")
prefs.set("i/t", forKey: "certTenant:" + server)
prefs.set(true, forKey: "managedAuth")  // a managed account restored without its session: no bearer
offlineCalls = 0
precondition((try? link(board)) == nil && Ble.failures.last == .notConfirmed && board.state == 0)
let claimed = try link(board, explicit: true), again = try link(board)
precondition(offlineCalls == 0)
precondition(claimed.generation.hasPrefix("v2.") && claimed.generation == again.generation)  // one mirror from the claim on
precondition(again.prepareDfu() && Ownership.takeDfu())
Ownership.finishDfu()
let again2 = try link(board)
precondition(offlineCalls == 0)
Ownership.updateLogin(queue, "renewed")
queue.target?.token = "renewed"
precondition(again2.active)

// GATT discovery of AUTH+AUTH_SECURE upgrades a flags == -1 LR link to v2 on the fly and pins v2:<name>
BoundDeviceStore.remove(prefs, name: legacyLr)
let hiddenBoard = FakeBoard()
let upgraded = try link(hiddenBoard, explicit: true, flags: -1, device: "LR-R2C-HIDE")
precondition(upgraded.managed && upgraded.offline)
let downgraded = try Ownership(prefs, "LR-R2C-HIDE", "peer", 1)
try downgraded.open()
precondition(downgraded.offline)
precondition((try? downgraded.discover(false, false)) == nil)

// Fail-closed: a known v2 recorder that stops advertising LR_AUTHS or loses AUTH/AUTH_SECURE cannot downgrade
let old = try Ownership(prefs, r2c, "peer", 1)
try old.open()
precondition(old.offline)
for (auth, secure) in [(false, false), (true, false), (false, true)] { precondition((try? old.discover(auth, secure)) == nil) }
precondition((try? old.commit()) == nil && !old.active)

// Foreign tenant & delayed erase confirmation
prefs.set("i/u", forKey: "certTenant:" + server)
precondition(!again2.valid)  // another tenant signed in
precondition(refusal(true) == "otherOwner" && Ble.failures.last == .rejected(status: 8, failed: 3) && !board.paired)
board.longPress()
precondition((try? link(board)) == nil && Recorder.asked == 0)
precondition(refusal(true) == "permission_denied" && Recorder.asked == 1 && !board.paired && board.recordings == ["old"])  // erase declined
Recorder.erase = true
linked = false  // the link, or the person, gone while asking: nothing is erased
precondition((try? link(board, explicit: true)) == nil && Recorder.asked == 2)
linked = true
Recorder.foregroundApp = false
precondition((try? link(board, explicit: true)) == nil && Recorder.asked == 3 && board.recordings == ["old"])
Recorder.foregroundApp = true
let taken = try link(board, explicit: true)
precondition(board.recordings.isEmpty && Recorder.asked == 4 && taken.generation != claimed.generation)
prefs.set("i/t", forKey: "certTenant:" + server)
board.longPress()
let back = try link(board, explicit: true)
precondition(back.generation != claimed.generation)  // erased since: not the old mirror
board.longPress()
precondition(try! link(board, explicit: true).generation == back.generation && Recorder.asked == 5)  // kept: the same one
queue.target = nil
precondition(!back.valid)
board.connect()
queue.target = UploadTarget(server: "http://127.0.0.1:1")  // a certificate is never fetched over plain HTTP
precondition((try? link(board)) == nil && board.writes.isEmpty)

// 5. BoundDeviceStore: legacy migration, multi-device soft cap (3), independent enable/remove
do {
  // Smooth legacy migration: bound device while on mic (stopped) preserves binding with enabled=false & micEnabled=false
  let leg = UserDefaults()
  leg.set("mic", forKey: "source")
  leg.set(false, forKey: "active")
  leg.set("D3200-1111", forKey: "bleName")
  leg.set("id-1", forKey: "bleId")
  BoundDeviceStore.ensureMigrated(leg)
  precondition(!BoundDeviceStore.isMicEnabled(leg))
  let migrated = BoundDeviceStore.list(leg)
  precondition(migrated.count == 1 && migrated[0].name == "D3200-1111" && !migrated[0].enabled)

  // Soft cap of 3 + independent disable/remove
  let multi = UserDefaults()
  _ = try BoundDeviceStore.upsert(multi, name: "D3200-0001", address: "u1")
  _ = try BoundDeviceStore.upsert(multi, name: "LR-P1-0002", address: "u2")
  _ = try BoundDeviceStore.upsert(multi, name: "D3200-0003", address: "u3")
  precondition(BoundDeviceStore.list(multi).count == 3)
  precondition(!BoundDeviceStore.canAdd(multi, name: "LR-P1-0004"))
  precondition(BoundDeviceStore.canAdd(multi, name: "LR-P1-0002"))
  var hitLimit = false
  do { _ = try BoundDeviceStore.upsert(multi, name: "LR-P1-0004", address: "u4") }
  catch BoundDeviceError.deviceLimitReached(let m) { hitLimit = (m == 3) }
  precondition(hitLimit)
  BoundDeviceStore.setEnabled(multi, name: "LR-P1-0002", enabled: false)
  precondition(BoundDeviceStore.find(multi, name: "LR-P1-0002")?.enabled == false)
  precondition(BoundDeviceStore.find(multi, name: "D3200-0001")?.enabled == true)
  precondition(BoundDeviceStore.remove(multi, name: "D3200-0001"))
  precondition(BoundDeviceStore.list(multi).count == 2 && BoundDeviceStore.canAdd(multi, name: "LR-P1-0004"))
}
