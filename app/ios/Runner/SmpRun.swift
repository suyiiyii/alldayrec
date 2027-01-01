// The update of a recorder with MCUboot (SmpDfu.swift has its steps) over CoreBluetooth: to the recorder itself, which
// records on meanwhile, on the bond iOS has with it (the characteristic takes only an encrypted link). Ends as
// DfuRun.swift's do: the ownership permit given back and the app's own link up again, whatever happened.
import CoreBluetooth
import CryptoKit
import ZIPFoundation

extension Dfu {
  private static func sha(_ b: [UInt8]) -> [UInt8] { [UInt8](SHA256.hash(data: b)) }

  /// Reads the files of a .zip in memory: nothing of it is written anywhere.
  private static func member(_ data: Data) -> SmpImage.Member {
    { name, max in
      guard let zip = try? Archive(data: data, accessMode: .read, pathEncoding: nil) else { throw SmpError.package("neither an MCUboot image nor a .zip") }
      guard let entry = zip[name] else { return nil }
      var out: [UInt8] = []
      _ = try zip.extract(entry) {  // its CRC goes unchecked: SmpImage checks the hashes
        guard out.count + $0.count <= max else { throw SmpError.package("\(name) over \(max) B") }
        out += $0
      }
      return out
    }
  }

  static func isSmp(_ data: Data) -> Bool { SmpImage.isSmp([UInt8](data), member: member(data)) }

  /// Updates the recorder with peripheral identifier `id`; throws when `data` is no package for it.
  static func startSmp(_ id: UUID, _ data: Data, model: String?, version: String?, hash: String?) throws {
    let image = try SmpImage.package([UInt8](data), model: model, version: version, hash: hash, sha256: sha, member: member(data))
    begin(id, data.count)
    let run = SmpRun(id)
    Thread.detachNewThread { run.run(image) }  // holds it until the end
  }
}

/// One connection for one update. CoreBluetooth's callbacks come on `q`; the update waits for them on its own thread.
private final class SmpRun: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, SmpLink {
  private let id: UUID
  private let q = DispatchQueue(label: "smp")
  private var central: CBCentralManager?  // these four on q
  private var recorder: CBPeripheral?
  private var chr: CBCharacteristic?
  private var wrote = false
  private let events = Inbox<Result<[UInt8], SmpError>>()  // a step's end, then the notifications
  private let room = DispatchSemaphore(value: 0)           // iOS takes writes again

  init(_ id: UUID) { self.id = id }

  func run(_ image: SmpImage) {
    do {
      try connect()
      main { Dfu.state = ["code": "dfuStarting"]; Dfu.log?.reached("boot"); SmpRun.glance() }
      var from = 0, since: Date?
      try SmpDfu(self, log: { NSLog("live-record smp: %@", $0) }).upgrade(image) { sent, total in
        guard let t0 = since else {  // the first answer: where the recorder goes on from, after a cut upload not 0
          from = sent
          since = Date()
          return self.main { Dfu.log?.reached("send"); Dfu.progress(sent * 100 / total, bytesPerSecond: 0) }
        }
        let speed = Double(sent - from) / max(0.001, -t0.timeIntervalSinceNow)
        self.main { Dfu.progress(sent * 100 / total, bytesPerSecond: max(0, speed)) }
      }
      close()
      main { Dfu.done() }
    } catch {
      NSLog("live-record smp: %@", "\(error)")
      close()
      let e = error as? SmpError ?? SmpError(code: "\(error)")
      main {
        if let said = DfuRun.said[e.code] {
          Dfu.failed(e.code, said + (e.detail.isEmpty ? "" : "（\(e.detail)）"), detail: e.detail.isEmpty ? nil : e.detail)
        } else {
          Dfu.failed(nil, e.description, detail: e.description, code: e.rc)
        }
      }
    }
  }

  private func main(_ f: @escaping () -> Void) { DispatchQueue.main.async(execute: f) }

  private static func glance() {
    if #available(iOS 17.0, *) { Glance.requestTick(urgent: true) }
  }

  private func close() {
    q.sync {
      guard let c = central else { return }
      c.delegate = nil
      if c.state == .poweredOn, let p = recorder { c.cancelPeripheralConnection(p) }
    }
  }

  // MARK: connecting, step by step

  /// Starts a step on `q` and waits for the callback that ends it; fails with `why` after `s` seconds.
  private func step(_ s: TimeInterval, _ why: String, _ start: @escaping () -> Void) throws {
    q.async(execute: start)
    guard let end = events.poll(s) else { throw SmpError(code: why) }
    _ = try end.get()
  }

  private func connect() throws {
    try step(10, "dfuNoBluetooth") { self.central = CBCentralManager(delegate: self, queue: self.q) }
    guard let p = q.sync(execute: { central?.retrievePeripherals(withIdentifiers: [id]).first }) else { throw SmpError(code: "dfuUnknown") }
    main { Dfu.state = ["code": "connecting"]; SmpRun.glance() }
    try step(20, "dfuNoConnect") {
      self.recorder = p
      p.delegate = self
      self.central?.connect(p)
    }
    try step(15, "dfuNoService") { p.discoverServices([Ble.smp]) }
    guard let s = q.sync(execute: { p.services?.first { $0.uuid == Ble.smp } }) else { throw SmpError(code: "dfuNoService") }
    try step(15, "dfuNoService") { p.discoverCharacteristics([Ble.smpChr], for: s) }
    guard let c = q.sync(execute: { s.characteristics?.first { $0.uuid == Ble.smpChr } }) else { throw SmpError(code: "dfuNoService") }
    try step(30, "dfuNoService") {  // iOS encrypts the link for this one
      self.chr = c
      p.setNotifyValue(true, for: c)
    }
  }

  private func end(_ error: Error?, _ why: String) {
    events.put(error.map { .failure(SmpError(code: why, detail: $0.localizedDescription)) } ?? .success([]))
  }

  func centralManagerDidUpdateState(_ c: CBCentralManager) {
    if c.state == .poweredOn { events.put(.success([])) } else if c.state != .unknown { down(SmpError(code: "dfuNoBluetooth")) }
  }

  func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) { events.put(.success([])) }

  func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) { down(SmpError(code: "dfuNoConnect")) }

  func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
    NSLog("live-record smp: disconnected: %@", error.map { "\($0)" } ?? "-")
    down(.dropped)
  }

  private func down(_ e: SmpError) {
    events.put(.failure(e))
    room.signal()
  }

  func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) { end(error, "dfuNoService") }

  func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) { end(error, "dfuNoService") }

  func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) { end(error, "dfuRefused") }

  func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
    if error == nil, let v = c.value { events.put(.success([UInt8](v))) }
  }

  func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) { room.signal() }

  // MARK: SmpLink

  var payload: Int { q.sync { recorder?.maximumWriteValueLength(for: .withoutResponse) ?? 20 } }

  func write(_ piece: [UInt8]) throws {
    let until = DispatchTime.now() + 10
    while try !q.sync(execute: { try send(piece) }) {
      guard room.wait(timeout: until) == .success else { throw SmpError.timeout }
    }
  }

  /// false: iOS has no room, peripheralIsReady follows. Before the first write it may say so for no reason (Nordic's
  /// library goes around that the same way).
  private func send(_ piece: [UInt8]) throws -> Bool {
    guard let p = recorder, p.state == .connected, let c = chr else { throw SmpError.dropped }
    guard !wrote || p.canSendWriteWithoutResponse else { return false }
    wrote = true
    p.writeValue(Data(piece), for: c, type: .withoutResponse)
    return true
  }

  func notification(_ seconds: TimeInterval) throws -> [UInt8] {
    guard let e = events.poll(seconds) else { throw SmpError.timeout }
    return try e.get()
  }
}
