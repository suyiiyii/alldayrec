// Run by OwnershipClientCheck/check.py: the app's own BleLink and Ownership against a fake recorder (CertCheck) on a fake
// radio (CoreBluetooth.swift). One scenario a process: how a v2 link ends, and whether the phone connects again.
import CoreBluetooth

final class UserDefaults {
  static let standard = UserDefaults()
  private var data = [String: Any]()
  private let lock = NSLock()
  func object(forKey k: String) -> Any? { lock.withLock { data[k] } }
  func bool(forKey k: String) -> Bool { object(forKey: k) as? Bool ?? false }
  func integer(forKey k: String) -> Int { (object(forKey: k) as? NSNumber)?.intValue ?? 0 }
  func string(forKey k: String) -> String? { object(forKey: k) as? String }
  func dictionary(forKey k: String) -> [String: Any]? { object(forKey: k) as? [String: Any] }
  func removeObject(forKey k: String) { lock.withLock { data[k] = nil } }
  func set(_ v: Any?, forKey k: String) { lock.withLock { data[k] = v } }
}
final class UploadQueue {
  let key = "account", prefs = UserDefaults(), support = URL(fileURLWithPath: "."), chunks = URL(fileURLWithPath: ".")
  var target: UploadTarget? = UploadTarget("https://127.0.0.1:1", "example")
  func hold(_ tag: String) -> Int64? { nil }
}
final class Uploader { func coverage(_ d: String, _ a: Int64, _ b: Int64) -> (bind: Int64, spans: [(Int64, Int64)])? { nil } }
enum Recorder {
  static let queue = UploadQueue(), uploader: Uploader? = nil, foregroundApp = true
  static var defaults: UserDefaults { queue.prefs }
  static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
  static func confirmErase(_ name: String, _ seconds: Double, stillValid: () -> Bool) -> Bool { false }
}
enum Bean {
  static func isBean(_ n: String) -> Bool { false }
  static func name(_ m: [UInt8]) -> String? { nil }
  static func flags(_ m: [UInt8]) -> Int { -1 }
}
enum BeanSync {
  static func ledger(now: Int64, closed: Int64, idle: Int64, stuck: Int64, watched: Bool, live: Bool, rate: Double?,
                     recording: Bool, wifi: Bool, doneKb: Int64, totalKb: Int64, kbEta: Int64?) -> [String: Any] { [:] }
}
final class BeanLink {
  static let service = CBUUID(string: "bean")
  init(chunks: URL, state: URL, sliceS: () -> Int, report: (String, Any) -> Void, candidate: String) {}
  func trial(_ a: Ownership) throws {}
}
final class Listen {
  let lines = [[String: Any]]()
  init() throws {}
  func feed(_ b: [UInt8]) {}
  func stop() {}
}

let scenario = CommandLine.arguments[1], name = "LR-R2C-A1B2", prefs = Recorder.defaults, server = Recorder.queue.target!.server
let clock = UInt64(Date().timeIntervalSince1970), phone = testKey("phone", "t")
let cert = issue(testKey("root", "t"), "t", phone.publicKey.rawRepresentation, at: clock - 60)
TenantVault.read = { $0 == server + "\ni/t" ? phone.rawRepresentation + cert : nil }
TenantVault.write = { _, _ in }

let board = FakeBoard(1, anchor: scenario == "refused" ? Data(count: 64) : FakeBoard.anchor(cert))  // refused: another tenant's
let auth = CBCharacteristic(Ble.auth, [.indicate, .write]), secure = CBCharacteristic(Ble.secure, .write)
let recorder = CBPeripheral(name, [CBAdvertisementDataLocalNameKey: name, CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, 33])],
                            [CBService(Ble.store, [auth, secure])])
CBPeripheral.only = recorder
var secured = false  // over all its connections: the phone got as far as the encrypted write
recorder.onConnect = { board.connect() }
recorder.onWrite = { p, c, frame in
  let d = p.delegate!
  if c === secure { secured = true }
  if scenario == "stale" && c === secure { return d.peripheral(p, didWriteValueFor: c, error: CBError(.peerRemovedPairingInformation)) }
  board.write(Int(frame[1]), frame)
  d.peripheral(p, didWriteValueFor: c, error: nil)
  while let f = board.indication() {
    auth.value = f
    d.peripheral(p, didUpdateValueFor: auth, error: nil)
    // In the same turn of the queue: the link is gone before the session's thread has read what came last.
    if f[1] == 7 || (scenario == "lost" && f[1] == 2) { return p.drop() }
  }
}
prefs.set("ble", forKey: "source")
prefs.set(name, forKey: "bleName")
prefs.set(recorder.identifier.uuidString, forKey: "bleId")
prefs.set("i/t", forKey: "certTenant:" + server)

let link = BleLink(chunks: Recorder.queue.chunks, undated: Recorder.queue.support, mirrors: Recorder.queue.support, sliceS: { 5 }, report: { _, _ in })
link.start()
func wait(_ s: Double, _ until: () -> Bool) -> Bool {
  let end = Date(timeIntervalSinceNow: s)
  while !until() { if Date() > end { return false }; Thread.sleep(forTimeInterval: 0.02) }
  return true
}
precondition(wait(8) { recorder.connects == 1 }, "never connected")
// A reconnection without a pause looks for the recorder 2.5 s first.
let again = wait(4) { recorder.connects > 1 }, kicked = prefs.bool(forKey: "bleKicked")
switch scenario {
case "refused", "stale": precondition(kicked && !again && link.state["code"] as? String == "kicked", "\(link.state) \(recorder.connects)")
case "lost": precondition(!kicked && !again, "\(link.state) \(recorder.connects)")  // tried again after 30 s
case "accepted": precondition(!kicked && again)  // a proven link that drops later: again at once
default: preconditionFailure(scenario)
}
precondition(secured == ["stale", "accepted"].contains(scenario))
