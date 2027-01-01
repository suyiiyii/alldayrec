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
struct UploadTarget: Equatable { let server: String, token = "example" }
final class UploadQueue {
  let prefs = UserDefaults(), support = URL(fileURLWithPath: "."), chunks = URL(fileURLWithPath: ".")
  let target: UploadTarget? = UploadTarget(server: CommandLine.arguments[1])
}
enum Recorder {
  static let queue = UploadQueue()
  static func now() -> Int64 { 123456 }
}
enum Bean { static func isBean(_ n: String) -> Bool { n.hasPrefix("D3200-") } }
enum Ble { static func isFull(_ n: String) -> Bool { n.hasPrefix("LR-") } }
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
  func trial(_ a: Ownership, find: Int?) throws { fatalError("unexpected LR connection") }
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
try Ownership.perform(prefs, bean, "old", scan: scan)
precondition(Ownership.maySwitch(prefs) && prefs.string(forKey: "bleId") == "fresh")
let reconnect = try Ownership(prefs, bean, "next", 0)
try reconnect.open()
try reconnect.commit()
precondition(reconnect.active)
try reconnect.select()
precondition(prefs.string(forKey: "bleId") == "next")
reconnect.close(wait: true)

let pending = try Ownership(prefs, lr, "old", 1)
try pending.open()
DispatchQueue.concurrentPerform(iterations: 4) { _ in pending.close(wait: true) }
precondition(!pending.valid)
for clear in [false, true] {
  let link = try Ownership(prefs, lr, "old", 1)
  try link.open()
  try link.commit()
  try link.select()
  try link.next(clear: clear)
  if clear { precondition(link.uncertain()) }
  link.close(wait: true)
}
try Ownership.perform(prefs, bean, "", media: "cleared")
scan.rows = [["name": lr, "address": "new", "fullNameConfirmed": true, "busy": false, "state": 32]]
precondition((try? scan.unique(lr, "old")) == nil)
let rotated = try scan.unique(lr, "old", clear: true)
precondition(rotated.address == "new" && rotated.flags == 32)
