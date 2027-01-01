// Run by OwnershipClientCheck/check.py: the app's own BleLink, Nearby and Ownership against a fake recorder (CertCheck)
// on a fake radio (CoreBluetooth.swift). One scenario a process: v2 link lifecycle, legacy offline direct connect,
// and unpaired FIND (7c3e0005) allow/deny rules.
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
  static func isBean(_ n: String) -> Bool { n.hasPrefix("D3200-") }
  static func name(_ m: [UInt8]) -> String? { m.count >= 2 && m[0] == 0xD3 ? "D3200-CAFE" : nil }
  static func flags(_ m: [UInt8]) -> Int { m.count >= 2 ? Int(m[1]) : -1 }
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
  while !until() {
    if Date() > end { return false }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
  }
  return true
}

let scenario = CommandLine.arguments[1], prefs = Recorder.defaults, server = Recorder.queue.target!.server
Ownership.transport = { _, _, path, _ in preconditionFailure("unexpected server call: \(path)") }

// Helper scenarios testing Nearby.identify (unpaired FIND 7c3e0005)
if scenario == "find_unbound" || scenario == "find_unbound_legacy" || scenario == "find_bound_denied" {
  // Unit checks for Ble.canUnpairedFind and clampUnpairedFindSeconds
  precondition(Ble.canUnpairedFind(name: "LR-R2C-A1B2", state: 0x00))
  precondition(Ble.canUnpairedFind(name: "LR-R2C-A1B2", state: 0x20))  // LR_AUTHS, unbound & unclaimed
  precondition(Ble.canUnpairedFind(name: "LR-R2C-A1B2", state: 0x28))  // LR_AUTHS + charging, unbound & unclaimed
  precondition(!Ble.canUnpairedFind(name: "LR-R2C-A1B2", state: 0x01))  // BOUND
  precondition(!Ble.canUnpairedFind(name: "LR-R2C-A1B2", state: 0x40))  // CLAIMED (rebind pending)
  precondition(!Ble.canUnpairedFind(name: "LR-R2C-A1B2", state: 0x61))  // BOUND | AUTHS | CLAIMED
  precondition(!Ble.canUnpairedFind(name: "LR-R2C-A1B2", state: -1))    // unknown state
  precondition(!Ble.canUnpairedFind(name: "D3200-CAFE", state: 0x00))   // D3200 bean
  precondition(!Ble.canUnpairedFind(name: "", state: 0x00))
  precondition(Ble.clampUnpairedFindSeconds(-3) == 0)
  precondition(Ble.clampUnpairedFindSeconds(0) == 0)
  precondition(Ble.clampUnpairedFindSeconds(5) == 5)
  precondition(Ble.clampUnpairedFindSeconds(10) == 10)
  precondition(Ble.clampUnpairedFindSeconds(30) == 10)

  if scenario == "find_unbound" || scenario == "find_unbound_legacy" {
    let name = "LR-R2C-F1D0"
    let stateByte: UInt8 = scenario == "find_unbound" ? 0x20 : 0x00
    let findChr = CBCharacteristic(Ble.find, .write)
    let authChr = CBCharacteristic(Ble.auth, [.indicate, .write])
    let secureChr = CBCharacteristic(Ble.secure, .write)
    let timeChr = CBCharacteristic(Ble.time, [.read, .write])
    let chars = scenario == "find_unbound" ? [timeChr, findChr, authChr, secureChr] : [timeChr, findChr]
    let recorder = CBPeripheral(name, [CBAdvertisementDataLocalNameKey: name,
                                       CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, stateByte]),
                                       CBAdvertisementDataIsConnectable: true],
                                [CBService(Ble.store, chars)])
    CBPeripheral.only = recorder
    var written = [Data]()
    var touchedOther = false
    recorder.onRead = { _, _ in touchedOther = true }
    recorder.onWrite = { p, c, d in
      if c === findChr { written.append(d) } else { touchedOther = true }
      p.delegate?.peripheral(p, didWriteValueFor: c, error: nil)
    }
    // Preserve an existing bound recorder record: unpaired FIND must never touch it.
    prefs.set("LR-R2C-KEEP", forKey: "bleName")
    prefs.set("KEEP-ID", forKey: "bleId")

    let nearby = Nearby()
    defer { nearby.stop() }
    precondition(wait(2) { !nearby.list().isEmpty }, "nearby scan missed unbound recorder")

    // Default 5s identify
    var err1: String? = "unset"
    var done1 = false
    nearby.identify(recorder.identifier.uuidString, seconds: 5, name: name) { e in err1 = e; done1 = true }
    precondition(wait(5) { done1 } && err1 == nil, "find 5s failed: \(String(describing: err1))")
    precondition(written == [Data([5])] && !touchedOther && recorder.connects == 1)
    precondition(wait(2) { recorder.state == .disconnected }, "did not disconnect after FIND")

    // Clamped 30s -> 10s identify
    var err2: String? = "unset"
    var done2 = false
    nearby.identify(recorder.identifier.uuidString, seconds: 30, name: name) { e in err2 = e; done2 = true }
    precondition(wait(5) { done2 } && err2 == nil, "find 30s->10s failed: \(String(describing: err2))")
    precondition(written == [Data([5]), Data([10])] && !touchedOther && recorder.connects == 2)
    precondition(prefs.string(forKey: "bleName") == "LR-R2C-KEEP" && prefs.string(forKey: "bleId") == "KEEP-ID")
    exit(0)
  }

  // find_bound_denied: reject BOUND (0x01), CLAIMED (0x40), BOUND|AUTHS|CLAIMED (0x61), unknown state (-1), and D3200
  let cases: [(String, [String: Any])] = [
    ("LR-R2C-B001", [CBAdvertisementDataLocalNameKey: "LR-R2C-B001", CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, 0x01]), CBAdvertisementDataIsConnectable: true]),
    ("LR-R2C-B040", [CBAdvertisementDataLocalNameKey: "LR-R2C-B040", CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, 0x40]), CBAdvertisementDataIsConnectable: true]),
    ("LR-R2C-B061", [CBAdvertisementDataLocalNameKey: "LR-R2C-B061", CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, 0x61]), CBAdvertisementDataIsConnectable: true]),
    ("LR-R2C-FFFF", [CBAdvertisementDataLocalNameKey: "LR-R2C-FFFF", CBAdvertisementDataIsConnectable: true]),
    ("D3200-CAFE", [CBAdvertisementDataServiceUUIDsKey: [BeanLink.service], CBAdvertisementDataManufacturerDataKey: Data([0xD3, 0x00]), CBAdvertisementDataIsConnectable: true]),
  ]
  for (targetName, adv) in cases {
    let findChr = CBCharacteristic(Ble.find, .write)
    let recorder = CBPeripheral(targetName, adv, [CBService(Ble.store, [findChr])])
    CBPeripheral.only = recorder
    let nearby = Nearby()
    precondition(wait(2) { !nearby.list().isEmpty }, "nearby missed \(targetName)")
    var err: String? = "unset"
    var done = false
    nearby.identify(recorder.identifier.uuidString, seconds: 5, name: targetName) { e in err = e; done = true }
    precondition(wait(5) { done } && err == "permission_denied", "\(targetName): got \(String(describing: err))")
    precondition(recorder.connects == 0, "\(targetName) should not connect")
    nearby.stop()
  }
  exit(0)
}

// Legacy firmware pure offline direct connect (no LR_AUTHS, no AUTH/AUTH_SECURE, no server)
if scenario == "legacy_offline" {
  let name = "LR-P1-1234"
  let timeChr = CBCharacteristic(Ble.time, [.read, .write])
  let ctrlChr = CBCharacteristic(Ble.ctrl, [.write, .notify])
  let dataChr = CBCharacteristic(Ble.data, .notify)
  let liveChr = CBCharacteristic(Ble.live, .notify)
  let recorder = CBPeripheral(name, [CBAdvertisementDataLocalNameKey: name,
                                     CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, 0x01]),
                                     CBAdvertisementDataIsConnectable: true],
                              [CBService(Ble.store, [timeChr, ctrlChr, dataChr, liveChr])])
  CBPeripheral.only = recorder
  var timeReads = 0
  recorder.onRead = { p, c in
    if c === timeChr {
      timeReads += 1
      c.value = Data(count: 16)
      p.delegate?.peripheral(p, didUpdateValueFor: c, error: nil)
    }
  }
  let a = try Ownership(prefs, name, recorder.identifier.uuidString, 0x01, explicit: true)
  try a.open()
  precondition(!a.managed && !a.offline)
  let link = BleLink(chunks: Recorder.queue.chunks, undated: Recorder.queue.support, mirrors: Recorder.queue.support, sliceS: { 5 }, report: { _, _ in })
  try link.trial(a)
  precondition(timeReads == 1 && a.committed && !a.managed)
  try a.select()
  precondition(a.active && a.prepareDfu() && Ownership.takeDfu())
  Ownership.finishDfu()
  exit(0)
}

// v2 BleLink lifecycle scenarios: refused, stale, lost, accepted
let name = "LR-R2C-A1B2"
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
