// Firmware updates over Bluetooth, the iOS side of the Android app's Dfu.kt: what the recorder page shows, the checks
// before an update starts, and what it leaves in the device log. The update itself is DfuRun.swift (Nordic's DFU
// library, which the Linux check in CI cannot build) or, on a recorder with MCUboot, SmpDfu.swift and SmpRun.swift.
// Foundation only, so app/ios/StoreCheck runs the checks.
import Foundation

enum Dfu {
  /// How a recorder takes its updates, by the services it has (Ble.swift), and what a package is made for (docs/PROTOCOLS.md §10.5).
  static let legacy = "legacy_dfu", smp = "mcumgr_smp"

  static var state: [String: Any]?  // a code the recorder page words; on the main thread, as the method channel reads it
  @Shared static var busy = false  // from start until done, aborted or failed: the app keeps the recorder link down
  static var endedAt: Int64?  // wall ms when the last update ended (for brief Live Activity terminal state); main thread
  static var log: DfuLog?  // the update under way, or the last one until its recorder is back; main thread

  /// The recorder's revision as a status read it (BleLink): the first one after an update ends goes into its log.
  static func back(_ fw: String?) {
    guard let l = log, l.ended != nil else { return }
    log = nil
    l.back(fw)
  }

  static let minBatteryPct = 20
  static let minBatteryMv = 3650

  /// Refuses OTA on battery below 20% or 3.65 V (3650 mV) to prevent mid-flash brownout; external USB power
  /// (`"charging"` / `"full"` / `"usb_idle"`) bypasses the floor (for `"usb_idle"`, the app warns not to disturb the cable).
  static func lowBatteryRefusal(battery: Int?, mv: Int?, charge: String?) -> [String: Any]? {
    if charge == "charging" || charge == "full" || charge == "usb_idle" { return nil }
    let pctLow = battery.map { $0 < minBatteryPct } ?? false
    let mvLow = mv.map { $0 > 0 && $0 < minBatteryMv } ?? false
    guard pctLow || mvLow else { return nil }
    var out: [String: Any] = ["code": "lowBattery", "min": minBatteryPct, "minMv": minBatteryMv]
    if let battery { out["battery"] = battery }
    if let mv, mv > 0 { out["mv"] = mv }
    return out
  }

  /// Why the package may not go onto the bound recorder (a code with its values, the method channel's error), as Dfu.refusal in Dfu.kt: the model the
  /// recorder said it is must be the package's, the way it takes updates (`otaTransport`) the package's `transport` (nil,
  /// from an older server or a recorder last read by an older app: legacy), its revision as last read (`running`) not the package's `version`
  /// (the same build sent again, a page that offered it from a stale revision), its battery above the OTA safety floor
  /// unless charging or explicitly overridden (`allowLowBattery`), and the bytes must be the ones the server listed. Nil: go on.
  static func refusal(want: String?, model: String?, id: String?, linked: Bool, sha256: String, expected: String?,
                      version: String?, running: String?, transport: String? = nil, otaTransport: String? = nil,
                      battery: Int? = nil, mv: Int? = nil, charge: String? = nil,
                      allowLowBattery: Bool = false) -> [String: Any]? {
    if busy { return ["code": "updating"] }
    if linked { return ["code": "linked"] }
    guard let model, id.flatMap(UUID.init(uuidString:)) != nil else { return ["code": "noModel"] }
    if want != model { return ["code": "model", "want": want ?? "?", "model": model] }
    let made = transport ?? legacy, takes = otaTransport ?? legacy
    if made != takes { return ["code": "transportMismatch", "want": made, "transport": takes] }
    if let version, version == running { return ["code": "same", "version": version] }
    if !allowLowBattery, let low = lowBatteryRefusal(battery: battery, mv: mv, charge: charge) { return low }
    if sha256 != expected { return ["code": "sha256"] }
    return nil
  }
}

/// What an update leaves in the device log (DeviceLog, kind "dfu"), as DfuLog in Dfu.kt: its start, the recorder found
/// in its bootloader ("boot"), the transfer's start ("send") and every 25 % ("progress"), its end ("done", or "fail" with
/// the stage it got to) and the recorder's first status after it ("back": the revision it runs); each with `step` and
/// `ms` since the start (since the end for "back"). The server's upgrades() (db.py) joins them with the recorder's own
/// DFU and BOOT records.
final class DfuLog {
  typealias Out = (_ device: String, _ text: String, _ level: String?, _ fields: [String: Any]) -> Void
  let device: String, to: String
  var t0 = Date(), ended: Date?  // the check moves them back
  private var stage = "start", pct = 0, failed = false
  private let out: Out

  init(device: String, from: String?, to: String, bytes: Int, sha256: String, battery: Int?,
       allowLowBattery: Bool = false,
       out: @escaping Out = { DeviceLog.app($0, "dfu", $1, level: $2, fields: $3) }) {
    self.device = device
    self.to = to
    self.out = out
    var fields: [String: Any] = ["from": from ?? NSNull(), "to": to, "bytes": bytes, "sha": String(sha256.prefix(8)), "battery": battery ?? NSNull()]
    if allowLowBattery { fields["allow_low_battery"] = true }
    note("start", "开始升级 \(from ?? "?") → \(to)，\(bytes / 1024) KB，sha \(sha256.prefix(8))，电量 \(battery.map { "\($0)%" } ?? "未知")\(allowLowBattery ? "（强制忽略低电限制）" : "")",
         fields)
  }

  private static func ms(_ since: Date) -> Int { Int(-since.timeIntervalSinceNow * 1000) }
  static func span(_ ms: Int) -> String { ms < 60_000 ? "\(ms / 1000) 秒" : "\(ms / 60_000) 分 \(ms / 1000 % 60) 秒" }

  /// "boot" (connected to the bootloader) or "send" (the image goes out).
  func reached(_ s: String) {
    stage = s
    note(s, "\(s == "boot" ? "进入升级模式" : "开始传输")，开始后 \(DfuLog.span(DfuLog.ms(t0)))")
  }

  func progress(_ p: Int, kbps: Double) {
    defer { pct = p }
    guard p < 100, p / 25 > pct / 25 else { return }
    note("progress", String(format: "传输 %d%%，平均 %.1f KB/s", p, kbps), ["pct": p, "kbps": (kbps * 10).rounded() / 10])
  }

  func done() {
    ended = Date()
    note("done", "升级完成，用时 \(DfuLog.span(DfuLog.ms(t0)))")
  }

  /// `code`: the library's error code, nil for the app's own reasons.
  func fail(_ code: Int?, _ error: String) {
    ended = Date()
    failed = true
    let at = stage == "start" ? "进入升级模式前" : stage == "boot" ? "进入升级模式后、传输前" : "传输到 \(pct)%"
    note("fail", "升级失败（\(at)）：\(error)\(code.map { "（错误 \($0)）" } ?? "")",
         ["stage": stage, "pct": pct, "code": code ?? NSNull(), "error": error], level: "error")
  }

  func back(_ fw: String?) {
    let ok = fw == to, ms = DfuLog.ms(ended ?? t0)
    note("back", "\(failed ? "升级失败后" : "升级后")连回，用时 \(DfuLog.span(ms))，固件 \(fw ?? "?")\(ok ? "（目标版本）" : "，不是目标版本")",
         ["ms": ms, "fw": fw ?? NSNull(), "ok": ok], level: ok || failed ? nil : "warn")
  }

  private func note(_ step: String, _ text: String, _ fields: [String: Any] = [:], level: String? = nil) {
    out(device, text, level, fields.merging(["step": step, "ms": DfuLog.ms(t0)]) { a, _ in a })
  }
}
