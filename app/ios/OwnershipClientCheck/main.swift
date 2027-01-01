// Run check.py from app/. Use the production HTTP client with in-memory preferences and fake radios.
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
    precondition(a.address == "fresh" && a.prefs.string(forKey: "bleId") == "old")
    try a.commit()
  }
}
final class BleLink {
  init(chunks: URL, undated: URL, mirrors: URL, sliceS: () -> Int, report: (String, Any) -> Void) {}
  static var trials = 0
  func trial(_ a: Ownership) throws {
    Self.trials += 1
    precondition(!a.managed && a.explicit)
    try a.discover(false, false)
    try a.commit()
  }
}

let prefs = Recorder.queue.prefs, bean = "D3200-CAFE", lr = "LR-R2C-A1B2"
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
// The D3200 and recorders that ask for no proof: plain Bluetooth, and check.py sees that the server is asked nothing.
prefs.set("1.0", forKey: "bleFw")
try Ownership.bind(prefs, bean, "old", scan: scan)
precondition(prefs.string(forKey: "bleId") == "fresh" && prefs.string(forKey: "bleFw") == "1.0" && prefs.object(forKey: "beanSince:" + bean) == nil)
let reconnect = try Ownership(prefs, bean, "next")
try reconnect.commit()
try reconnect.select()
precondition(reconnect.active && !reconnect.managed && reconnect.generation.isEmpty && prefs.string(forKey: "bleId") == "next")
scan.rows = [["name": lr, "address": "new", "fullNameConfirmed": true, "busy": false, "state": 0]]
try Ownership.bind(prefs, lr, "new", scan: scan)
precondition(prefs.string(forKey: "bleName") == lr && prefs.string(forKey: "bleId") == "new" && prefs.object(forKey: "bleFw") == nil)
precondition(BleLink.trials == 1 && !reconnect.active)
let plain = try Ownership(prefs, lr, "new")
try plain.open()
precondition((try? plain.select()) == nil)
try plain.discover(false, false)
try plain.commit()
precondition(plain.active && !plain.managed && plain.generation.isEmpty)
plain.close()
precondition(!plain.valid)
scan.rows = [row]
prefs.set("old", forKey: "bleId")
try Ownership.bind(prefs, bean, "old", scan: scan)
precondition(prefs.object(forKey: "beanSince:" + bean) as? Int64 == Recorder.now())  // added anew: what it recorded before is not this phone's
// AUTH without the advertisement: refused this once, the certificate from then on.
let unannounced = try Ownership(prefs, "LR-R2C-E5F6", "x")
try unannounced.open()
precondition((try? unannounced.discover(true, true)) == nil)
precondition((try? Ownership(prefs, "LR-R2C-E5F6", "x").open()) == nil && Ble.failures == [.noCertificate])
Ble.failures = []
scan.rows = [["name": lr, "address": "new", "fullNameConfirmed": true, "busy": false, "state": 32]]
precondition((try? scan.unique(lr, "old")) == nil)
let rotated = try scan.unique(lr, "old", clear: true)
precondition(rotated.address == "new" && rotated.flags == 32)

// client-config: the v2 fields are all it needs, and v1 alone is no certificate server.
func account(_ versions: Any?, _ more: [String: Any] = ["instance_id": "i", "tenant_uid": "t"]) -> String? {
  let cap = more.merging(["certificate_endpoint": "/api/recorder-ownership/certificate"]) { $1 }.merging(versions.map { ["protocol_versions": $0] } ?? [:]) { $1 }
  return (try? Ownership.account(["recorder_ownership": cap])).map { $0.instance + "/" + $0.tenant }
}
precondition(account([2]) == "i/t" && account([1, 2]) == "i/t")
precondition(account([1]) == nil && account([Int]()) == nil && account(nil) == nil && account([2], ["instance_id": "i"]) == nil)
precondition((try? Ownership.account([:])) == nil)

// Tenant certificates (section 9 v2), in a server that cannot be reached: nothing below may need it.
var items = [String: Data]()
TenantVault.read = { items[$0] }
TenantVault.write = { items[$0] = $1 }
let server = "https://127.0.0.1:1", r2c = "LR-R2C-C3D4", queue = Recorder.queue, clock = UInt64(Date().timeIntervalSince1970)
queue.target = UploadTarget(server: server)
func seed(_ tenant: String) {
  let key = testKey("phone", tenant)
  items[server + "\ni/" + tenant] = key.rawRepresentation + issue(testKey("root", tenant), tenant, key.publicKey.rawRepresentation, at: clock - 60)
}
var linked = true
func link(_ board: FakeBoard, explicit: Bool = false) throws -> Ownership {
  let a = try Ownership(prefs, r2c, "peer", 33, explicit: explicit)
  try a.open()
  board.connect()
  try a.discover(true, true)
  precondition(a.managed && (try? a.commit()) == nil)
  _ = try a.prove(send: { type, frame, _ in board.write(type, frame) }, receive: { _ in
    guard let f = board.indication() else { throw OwnershipError.denied }
    return f
  }, alive: { linked })
  try a.commit()
  try a.select()
  precondition(a.active)
  return a
}
let board = FakeBoard()
precondition((try? link(board)) == nil && Ble.failures == [.noCertificate] && board.writes.isEmpty)  // none cached: no pairing either
seed("t"); seed("u")
prefs.set("i/t", forKey: "certTenant:" + server)
prefs.set(true, forKey: "managedAuth")  // a managed account restored without its session: no bearer
precondition((try? link(board)) == nil && Ble.failures.last == .notConfirmed && board.state == 0)
let claimed = try link(board, explicit: true), again = try link(board)
precondition(claimed.generation.hasPrefix("v2.") && claimed.generation == again.generation)  // one mirror from the claim on
Ownership.updateLogin(queue, "renewed")
queue.target?.token = "renewed"
precondition(again.active)
let old = try Ownership(prefs, r2c, "peer", 1)  // it stopped saying so in its advertisement, or lost the characteristics
try old.open()
precondition(old.managed)
for (auth, secure) in [(false, false), (true, false), (false, true)] { precondition((try? old.discover(auth, secure)) == nil) }
precondition((try? old.commit()) == nil && !old.active)

prefs.set("i/u", forKey: "certTenant:" + server)
precondition(!again.valid)  // another tenant signed in
precondition((try? link(board, explicit: true)) == nil && Ble.failures.last == .rejected(status: 8, failed: 3) && !board.paired)
board.longPress()
precondition((try? link(board)) == nil && Recorder.asked == 0)
precondition((try? link(board, explicit: true)) == nil && Recorder.asked == 1 && !board.paired && board.recordings == ["old"])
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
