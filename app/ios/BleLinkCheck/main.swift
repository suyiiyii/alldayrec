// Run by OwnershipClientCheck/check.py: the app's own BleLink and Ownership against a fake recorder (CertCheck) on a fake
// radio (CoreBluetooth.swift). One scenario a process: how a link ends and whether the phone connects again, with the
// certificate and without (an older recorder), and ringing one nobody has bound. The server is never reachable.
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
  var keys: [String] { lock.withLock { data.keys.sorted() } }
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
  static func isBean(_ n: String) -> Bool { n.hasPrefix("D3200-") }
  static func name(_ m: [UInt8]) -> String? { "D3200-CAFE" }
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

func wait(_ s: Double, _ until: () -> Bool) -> Bool {
  let end = Date(timeIntervalSinceNow: s)
  while !until() { if Date() > end { return false }; RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
  return true
}
func advertising(_ name: String, _ state: UInt8?) -> [String: Any] {
  [CBAdvertisementDataLocalNameKey: name].merging(state.map { [CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, $0])] } ?? [:]) { $1 }
}

let scenario = CommandLine.arguments[1], name = "LR-R2C-A1B2", prefs = Recorder.defaults, server = Recorder.queue.target!.server
let auth = CBCharacteristic(Ble.auth, [.indicate, .write]), secure = CBCharacteristic(Ble.secure, .write)

// A recorder nobody has bound rings on a link of its own: one byte to FIND, nothing else written, read or stored.
if scenario == "find" {
  func ring(_ state: UInt8?, _ seconds: Int, name: String = name, bean: Bool = false, other: Bool = false) -> (said: String?, wrote: [Data], connects: Int) {
    let find = CBCharacteristic(Ble.find, .write), p = CBPeripheral(name, advertising(name, state), [CBService(Ble.store, [auth, secure, find])])
    if bean { p.advertisement[CBAdvertisementDataServiceUUIDsKey] = [BeanLink.service] }
    var wrote = [Data](), said: String??
    p.onWrite = { p, c, d in
      precondition(c === find)
      wrote.append(d)
      p.delegate!.peripheral(p, didWriteValueFor: c, error: nil)
    }
    p.onRead = { _, _ in preconditionFailure("read") }
    CBPeripheral.only = p
    let n = Nearby()
    defer { n.stop() }
    precondition(wait(2) { !n.list().isEmpty })
    n.identify(other ? UUID().uuidString : p.identifier.uuidString, seconds: seconds, name: name) { said = .some($0) }
    precondition(wait(2) { said != nil } && wait(2) { p.state == .disconnected })
    return (said!, wrote, p.connects)
  }
  for state: UInt8 in [0x00, 0x20] {
    for (asked, sent) in [(5, 5), (60, 10), (0, 0), (-1, 0)] as [(Int, UInt8)] {
      let r = ring(state, asked)
      precondition(r.said == nil && r.wrote == [Data([sent])] && r.connects == 1, "\(state) \(r)")
    }
  }
  for state: UInt8? in [0x01, 0x40, 0x41, 0x21, 0x60, 0x61, nil] {  // bound or claimed, or it did not say
    let r = ring(state, 5)
    precondition(r.said == "permission_denied" && r.wrote.isEmpty && r.connects == 0, "\(String(describing: state)) \(r)")
  }
  let bean = ring(0, 5, name: "D3200-CAFE", bean: true), gone = ring(0, 5, other: true)
  precondition(bean.said == "findUnsupported" && bean.connects == 0 && gone.said == "findNotFound" && gone.connects == 0)
  precondition(prefs.keys.isEmpty && UserDefaults.standard.keys.isEmpty)
  exit(0)
}

let clock = UInt64(Date().timeIntervalSince1970), phone = testKey("phone", "t")
let cert = issue(testKey("root", "t"), "t", phone.publicKey.rawRepresentation, at: clock - 60)
TenantVault.read = { $0 == server + "\ni/t" ? phone.rawRepresentation + cert : nil }
TenantVault.write = { _, _ in }

let plain = ["plain", "stripped"].contains(scenario)  // no AUTH; stripped: this phone knows the recorder has it
let board = FakeBoard(1, anchor: scenario == "refused" ? Data(count: 64) : FakeBoard.anchor(cert))  // refused: another tenant's
let ctrl = CBCharacteristic(Ble.ctrl, []), clockRead = CBCharacteristic(Ble.time, [])
let recorder = CBPeripheral(name, advertising(name, plain ? 1 : 33),
                            [CBService(Ble.store, [ctrl, clockRead, CBCharacteristic(Ble.data, []), CBCharacteristic(Ble.live, []),
                                                   CBCharacteristic(Ble.find, .write)] + (plain ? [] : [auth, secure]))])
CBPeripheral.only = recorder
var secured = false  // over all its connections: the phone got as far as the encrypted write
var reads = 0, commands = [Data]()
recorder.onConnect = { board.connect() }
recorder.onRead = { p, c in
  reads += 1
  c.value = Data([1, 0] + [UInt8](repeating: 0, count: 4) + [0xFF, 0xFF] + [UInt8](repeating: 0, count: 8))  // its state: no card
  p.delegate!.peripheral(p, didUpdateValueFor: c, error: nil)
}
recorder.onWrite = { p, c, frame in
  let d = p.delegate!
  if c === ctrl {
    commands.append(frame)
    d.peripheral(p, didWriteValueFor: c, error: nil)
    if [5, 7].contains(frame[0]) {  // FORGET, LOG
      c.value = Data([frame[0] | 0x80, 0, 0, 0, 0])
      d.peripheral(p, didUpdateValueFor: c, error: nil)
    }
    if frame == Data([5, 1]) {
      if scenario == "unbind" { board.longPress(); p.advertisement = advertising(name, 0x60) }  // plain: it stays bound
      p.drop()
    }
    return
  }
  if c !== auth && c !== secure { return d.peripheral(p, didWriteValueFor: c, error: nil) }
  if c === secure { secured = true }
  if scenario == "stale" && c === secure { return d.peripheral(p, didWriteValueFor: c, error: CBError(.peerRemovedPairingInformation)) }
  board.write(Int(frame[1]), frame)
  d.peripheral(p, didWriteValueFor: c, error: nil)
  while let f = board.indication() {
    auth.value = f
    d.peripheral(p, didUpdateValueFor: auth, error: nil)
    // In the same turn of the queue: the link is gone before the session's thread has read what came last.
    if (f[1] == 7 && scenario != "unbind") || (scenario == "lost" && f[1] == 2) { return p.drop() }
  }
}
prefs.set("ble", forKey: "source")
prefs.set(name, forKey: "bleName")
prefs.set(recorder.identifier.uuidString, forKey: "bleId")
if scenario != "plain" { prefs.set("i/t", forKey: "certTenant:" + server) }  // plain: no certificate to be had
if !["plain", "accepted"].contains(scenario) { UserDefaults.standard.set(true, forKey: "v2:" + name) }

let link = BleLink(chunks: Recorder.queue.chunks, undated: Recorder.queue.support, mirrors: Recorder.queue.support, sliceS: { 5 }, report: { _, _ in })
link.start()
precondition(wait(8) { recorder.connects >= 1 }, "never connected")
func code() -> String? { link.state["code"] as? String }
func unbind() -> String? {
  precondition(wait(8) { code() == "connected" }, "\(link.state)")
  let session = link.boardAction(name, "inspect", [:])["session"] as? String
  precondition(link.forgetAll("another") == "permission_denied" && commands.allSatisfy { $0 != Data([5, 1]) })
  return link.forgetAll(session)
}
switch scenario {
case "plain":  // it works on with no server; the recorder in use rings for longer, over its own link
  precondition(wait(8) { code() == "connected" } && link.find(60) == nil && commands.last == Data([0x22, 60]))
  precondition(!link.managedClear && unbind() == "uncertain" && wait(8) { recorder.connects == 2 && code() == "connected" })
case "unbind": precondition(unbind() == nil && link.managedClear && recorder.connects == 1)
default:
  let again = wait(4) { recorder.connects > 1 }, kicked = prefs.bool(forKey: "bleKicked")
  switch scenario {
  case "refused", "stale": precondition(kicked && !again && code() == "kicked", "\(link.state) \(recorder.connects)")
  case "lost", "stripped": precondition(!kicked && !again, "\(link.state) \(recorder.connects)")  // tried again after 30 s
  case "accepted": precondition(!kicked && again)  // found out on the first link, and a proven one that drops later: again at once
  default: preconditionFailure(scenario)
  }
}
precondition(scenario != "stripped" || (reads == 0 && commands.isEmpty && prefs.object(forKey: "bleOtaTransport") == nil))
precondition(secured == ["stale", "accepted", "unbind"].contains(scenario))
