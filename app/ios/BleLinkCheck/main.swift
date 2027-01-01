// Run by OwnershipClientCheck/check.py: the app's own BleLink, Nearby and Ownership against a fake recorder (CertCheck)
// on a fake radio (CoreBluetooth.swift). One scenario a process: v2 link lifecycle, legacy offline direct connect,
// unpaired FIND (7c3e0005) allow/deny/freshness/serialization rules, and clear confirmation.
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

// P1-1 R4: stop() followed immediately by bind (+ stop() with no disconnect callback releasing central cleanly),
// per-session isolation against stale didFailToConnect / didDisconnectPeripheral + real B didFailToConnect,
// and late didConnect during .disconnecting (single shared cancelRequested flag).
if scenario == "find_stop_then_bind" {
  let name = "LR-P1-570B"
  let findChr = CBCharacteristic(Ble.find, .write)
  let timeChr = CBCharacteristic(Ble.time, [.read, .write])
  let ctrlChr = CBCharacteristic(Ble.ctrl, [.write, .notify])
  let dataChr = CBCharacteristic(Ble.data, .notify)
  let liveChr = CBCharacteristic(Ble.live, .notify)
  let adv: [String: Any] = [CBAdvertisementDataLocalNameKey: name,
                            CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, 0x00]),
                            CBAdvertisementDataIsConnectable: true]
  let recorder = CBPeripheral(name, adv, [CBService(Ble.store, [timeChr, ctrlChr, dataChr, liveChr, findChr])])
  recorder.disconnectDelay = 0.15
  CBPeripheral.only = recorder

  var nearbyFind: Nearby? = Nearby()
  let nearbyBind = Nearby()
  defer { nearbyBind.stop() }
  precondition(wait(2) { !(nearbyFind?.list().isEmpty ?? true) && !nearbyBind.list().isEmpty })

  var timeReads = 0
  recorder.onRead = { p, c in
    if c === timeChr {
      timeReads += 1
      c.value = Data(count: 16)
      p.delegate?.peripheral(p, didUpdateValueFor: c, error: nil)
    }
  }
  var findCalls = 0, findErr: String? = "unset"
  var bindOk = false, bindDone = false
  var stoppedTriggered = false
  recorder.onDiscoverCharacteristics = { _, _ in
    // While FIND is active in .writing, call stop() and drop the Nearby ref (as Recorder.swift does),
    // then immediately launch bind on the same UUID.
    if !stoppedTriggered {
      stoppedTriggered = true
      DispatchQueue.global().async {
        nearbyFind?.stop()
        nearbyFind = nil
        bindOk = (try? Ownership.perform(prefs, name, recorder.identifier.uuidString, scan: nearbyBind, select: true)) != nil
        bindDone = true
      }
    }
  }
  recorder.onWrite = { p, c, _ in
    p.delegate?.peripheral(p, didWriteValueFor: c, error: nil)
  }
  nearbyFind!.identify(recorder.identifier.uuidString, seconds: 5, name: name) { e in
    findErr = e; findCalls += 1
  }
  precondition(wait(5) { findCalls == 1 && bindDone }, "stop+bind did not complete: findCalls=\(findCalls) bindDone=\(bindDone)")
  precondition(findErr == "cancelled" || findErr == nil, "unexpected findErr: \(String(describing: findErr))")
  precondition(bindOk && timeReads == 1 && recorder.maxConcurrentConnects == 1, "bind overlapped or failed: ok=\(bindOk) max=\(recorder.maxConcurrentConnects)")
  precondition(prefs.string(forKey: "bleName") == name && prefs.string(forKey: "bleId") == recorder.identifier.uuidString)

  // P2: stop() while peripheral NEVER delivers didDisconnectPeripheral must still release central & gate at teardownTimeout!
  Nearby.teardownTimeout = 0.12
  let stall = CBPeripheral("LR-P1-57A1", [CBAdvertisementDataLocalNameKey: "LR-P1-57A1",
                                          CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, 0x20]),
                                          CBAdvertisementDataIsConnectable: true],
                           [CBService(Ble.store, [CBCharacteristic(Ble.find, .write)])])
  stall.neverDisconnect = true
  CBPeripheral.only = stall
  let nearbyStall = Nearby()
  precondition(wait(2) { !nearbyStall.list().isEmpty })
  var stallStopFired = false, stallDone = false, stallErr: String? = "unset"
  stall.onDiscoverCharacteristics = { _, _ in
    if !stallStopFired {
      stallStopFired = true
      DispatchQueue.global().async { nearbyStall.stop() }
    }
  }
  nearbyStall.identify(stall.identifier.uuidString, seconds: 5, name: "LR-P1-57A1") { e in
    stallErr = e; stallDone = true
  }
  precondition(wait(3) { stallDone } && stallErr == "cancelled", "stalled stop did not finish: \(String(describing: stallErr))")
  precondition(!nearbyStall.hasScanCentral && !nearbyStall.hasActiveCentral, "central leaked after stop() + teardownTimeout")
  let gateCheck = BleDeviceGate.acquire(stall.identifier, kind: .link, cancelFind: false, timeout: 0.2)
  precondition(gateCheck != nil, "gate was not released after stop() + teardownTimeout")
  gateCheck?.release()
  exit(0)
}

if scenario == "find_teardown_timeout_retry" {
  let name = "LR-P1-710E"
  let findChr = CBCharacteristic(Ble.find, .write)
  let adv: [String: Any] = [CBAdvertisementDataLocalNameKey: name,
                            CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, 0x20]),
                            CBAdvertisementDataIsConnectable: true]
  let recorder = CBPeripheral(name, adv, [CBService(Ble.store, [findChr])])
  CBPeripheral.only = recorder

  Nearby.teardownTimeout = 0.08
  recorder.disconnectDelay = 0.30

  var written = [Data]()
  recorder.onWrite = { p, c, d in
    written.append(d)
    p.delegate?.peripheral(p, didWriteValueFor: c, error: nil)
  }

  let nearby = Nearby()
  defer { nearby.stop() }
  precondition(wait(2) { !nearby.list().isEmpty })

  // 1) Round A times out in teardown while its own session central (centralA) still has a stale callback pending.
  var calls1 = 0, err1: String? = "unset"
  nearby.identify(recorder.identifier.uuidString, seconds: 5, name: name) { e in err1 = e; calls1 += 1 }
  precondition(wait(2) { calls1 == 1 } && err1 == nil, "Round A failed: \(String(describing: err1))")
  let centralA = CBCentralManager.last!
  precondition(centralA.delegate == nil, "Round A central delegate must be unbound on complete()")

  // 2) Round B is in .connecting when stale didFailToConnect AND stale didDisconnectPeripheral fire on centralA -> B succeeds!
  Nearby.teardownTimeout = 1.0
  recorder.connectDelay = 0.20
  recorder.disconnectDelay = 0.02
  var calls2 = 0, err2: String? = "unset"
  nearby.identify(recorder.identifier.uuidString, seconds: 5, name: name) { e in err2 = e; calls2 += 1 }
  DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
    centralA.emitFailToConnect(recorder)
    centralA.emitDisconnect(recorder)
  }
  precondition(wait(4) { calls2 == 1 } && err2 == nil, "Round B killed by centralA stale callbacks: \(String(describing: err2))")
  precondition(written == [Data([5]), Data([5])])

  // 3) Round C is in .disconnecting (slow disconnect 0.25s) when stale didDisconnectPeripheral fires on centralA at 0.05s:
  // Round C MUST NOT finish early on centralA's callback — it waits for its own centralC disconnect!
  recorder.connectDelay = 0
  recorder.disconnectDelay = 0.25
  var calls3 = 0, err3: String? = "unset"
  var staleEmittedAt: Date?
  var finishedAt: Date?
  recorder.onCancel = {
    if staleEmittedAt == nil {
      staleEmittedAt = Date()
      DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
        centralA.emitDisconnect(recorder)
      }
    }
  }
  nearby.identify(recorder.identifier.uuidString, seconds: 5, name: name) { e in
    err3 = e; calls3 += 1; finishedAt = Date()
  }
  precondition(wait(4) { calls3 == 1 } && err3 == nil, "Round C failed: \(String(describing: err3))")
  precondition(finishedAt!.timeIntervalSince(staleEmittedAt!) >= 0.20, "Round C completed prematurely on centralA's stale disconnect")

  // 4) Round D receives its OWN real didFailToConnect on centralD -> MUST fail with findConnectFailed!
  recorder.onCancel = {}
  recorder.disconnectDelay = 0
  recorder.failNextConnect = true
  var calls4 = 0, err4: String? = "unset"
  nearby.identify(recorder.identifier.uuidString, seconds: 5, name: name) { e in err4 = e; calls4 += 1 }
  precondition(wait(3) { calls4 == 1 } && err4 == "findConnectFailed", "Round D real didFailToConnect must fail, got \(String(describing: err4))")
  precondition(written == [Data([5]), Data([5]), Data([5])])
  exit(0)
}

if scenario == "find_late_connect_during_disconnecting" {
  let name = "LR-P1-1A7E"
  let findChr = CBCharacteristic(Ble.find, .write)
  let adv: [String: Any] = [CBAdvertisementDataLocalNameKey: name,
                            CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, 0x20]),
                            CBAdvertisementDataIsConnectable: true]
  let recorder = CBPeripheral(name, adv, [CBService(Ble.store, [findChr])])
  CBPeripheral.only = recorder

  Nearby.opTimeout = 0.08
  Nearby.teardownTimeout = 0.50
  recorder.connectDelay = 0.16     // arrives AFTER opTimeout put session into .disconnecting
  recorder.disconnectDelay = 0.25  // stays in .disconnecting until AFTER late didConnect arrives
  recorder.allowLateConnect = true

  var written = [Data]()
  recorder.onWrite = { p, c, d in
    written.append(d)
    p.delegate?.peripheral(p, didWriteValueFor: c, error: nil)
  }

  let nearby = Nearby()
  defer { nearby.stop() }
  precondition(wait(2) { !nearby.list().isEmpty })

  var calls1 = 0, err1: String? = "unset"
  nearby.identify(recorder.identifier.uuidString, seconds: 5, name: name) { e in err1 = e; calls1 += 1 }
  precondition(wait(3) { calls1 == 1 } && err1 == "findTimeout", "expected findTimeout, got \(String(describing: err1))")
  precondition(written.isEmpty, "late didConnect during .disconnecting must never write FIND")
  precondition(recorder.cancels == 1, "shared cancelRequested must cancel strictly once, got \(recorder.cancels)")

  // Follow-up FIND succeeds cleanly after gate release.
  Nearby.opTimeout = 5
  recorder.connectDelay = 0
  recorder.disconnectDelay = 0
  recorder.allowLateConnect = false
  var calls2 = 0, err2: String? = "unset"
  nearby.identify(recorder.identifier.uuidString, seconds: 5, name: name) { e in err2 = e; calls2 += 1 }
  precondition(wait(3) { calls2 == 1 } && err2 == nil && written == [Data([5])])
  exit(0)
}

// P2-1: clear confirmation strictly requires a known non-negative state with BOUND == 0 within 30 s.
if scenario == "clear_confirm" {
  precondition(!Ble.isClearConfirmed(state: -1, elapsed: 1))
  precondition(!Ble.isClearConfirmed(state: 0x01, elapsed: 1))
  precondition(!Ble.isClearConfirmed(state: 0x21, elapsed: 1))
  precondition(!Ble.isClearConfirmed(state: 0x61, elapsed: 1))
  precondition(Ble.isClearConfirmed(state: 0x00, elapsed: 1))
  precondition(Ble.isClearConfirmed(state: 0x20, elapsed: 5))
  precondition(Ble.isClearConfirmed(state: 0x60, elapsed: 30))
  precondition(!Ble.isClearConfirmed(state: 0x20, elapsed: 30.1))
  exit(0)
}

// P1-2: stateAt is tracked separately from entry.at (missing-state frames never renew stateAt) and re-verified before FIND write.
if scenario == "find_stale_state" {
  let name = "LR-R2C-57A1"
  let findChr = CBCharacteristic(Ble.find, .write)
  let validAdv: [String: Any] = [CBAdvertisementDataLocalNameKey: name,
                                 CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, 0x20]),
                                 CBAdvertisementDataIsConnectable: true]
  let bareAdv: [String: Any] = [CBAdvertisementDataLocalNameKey: name,
                                CBAdvertisementDataIsConnectable: true]
  let boundAdv: [String: Any] = [CBAdvertisementDataLocalNameKey: name,
                                 CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, 0x61]),
                                 CBAdvertisementDataIsConnectable: true]
  let recorder = CBPeripheral(name, validAdv, [CBService(Ble.store, [findChr])])
  CBPeripheral.only = recorder
  var written = [Data]()
  recorder.onWrite = { p, c, d in
    written.append(d)
    p.delegate?.peripheral(p, didWriteValueFor: c, error: nil)
  }

  let clockLock = NSLock()
  var fakeNow = Date(timeIntervalSince1970: 1_900_000_000)
  let nearby = Nearby(clock: { clockLock.withLock { fakeNow } })
  defer { nearby.stop() }
  precondition(wait(2) { !nearby.list().isEmpty }, "nearby scan missed initial valid state")
  let nearbyCentral = CBCentralManager.last!

  // 1) Bare frame without state byte at +6s and +11s refreshes entry.at but MUST NOT renew stateAt (t=0).
  clockLock.withLock { fakeNow = fakeNow.addingTimeInterval(6) }
  nearbyCentral.emitDiscover(recorder, advertisementData: bareAdv)
  clockLock.withLock { fakeNow = fakeNow.addingTimeInterval(5) }  // t = +11s; entry.at is 5s ago, stateAt is 11s ago
  nearbyCentral.emitDiscover(recorder, advertisementData: bareAdv)
  var done1 = false, err1: String? = "unset"
  nearby.identify(recorder.identifier.uuidString, seconds: 5, name: name) { e in err1 = e; done1 = true }
  precondition(wait(3) { done1 } && err1 == "findNotFound", "expected stale stateAt refusal, got \(String(describing: err1))")
  precondition(recorder.connects == 0 && written.isEmpty)

  // 2) Fresh state at t=+11s starts connect; before FIND write, clock advances +11s + bare frame -> pre-write re-check refuses.
  nearbyCentral.emitDiscover(recorder, advertisementData: validAdv)
  recorder.onDiscoverCharacteristics = { _, _ in
    clockLock.withLock { fakeNow = fakeNow.addingTimeInterval(11) }
    nearby.centralManager(nearbyCentral, didDiscover: recorder, advertisementData: bareAdv, rssi: -50)
  }
  var done2 = false, err2: String? = "unset"
  nearby.identify(recorder.identifier.uuidString, seconds: 5, name: name) { e in err2 = e; done2 = true }
  precondition(wait(3) { done2 } && err2 == "findNotFound", "expected pre-write stale refusal, got \(String(describing: err2))")
  precondition(written.isEmpty && wait(2) { recorder.state == .disconnected })

  // 3) Fresh state starts connect; before FIND write, device flips to BOUND|CLAIMED (0x61) -> pre-write returns permission_denied.
  nearbyCentral.emitDiscover(recorder, advertisementData: validAdv)
  recorder.onDiscoverCharacteristics = { _, _ in
    nearby.centralManager(nearbyCentral, didDiscover: recorder, advertisementData: boundAdv, rssi: -50)
  }
  var done3 = false, err3: String? = "unset"
  nearby.identify(recorder.identifier.uuidString, seconds: 5, name: name) { e in err3 = e; done3 = true }
  precondition(wait(3) { done3 } && err3 == "permission_denied", "expected pre-write permission_denied, got \(String(describing: err3))")
  precondition(written.isEmpty && wait(2) { recorder.state == .disconnected })
  exit(0)
}

// P1-1: per-UUID serialization across immediate FIND retry, immediate bind, timeout refusal (never concurrent),
// non-interference across distinct UUIDs, and single-cancel on late didConnect.
if scenario == "find_retry_and_bind" {
  let nameA = "LR-P1-A001", nameB = "LR-P1-B002"
  let findA = CBCharacteristic(Ble.find, .write)
  let timeA = CBCharacteristic(Ble.time, [.read, .write])
  let ctrlA = CBCharacteristic(Ble.ctrl, [.write, .notify])
  let dataA = CBCharacteristic(Ble.data, .notify)
  let liveA = CBCharacteristic(Ble.live, .notify)
  let advA: [String: Any] = [CBAdvertisementDataLocalNameKey: nameA,
                             CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, 0x00]),
                             CBAdvertisementDataIsConnectable: true]
  let recorderA = CBPeripheral(nameA, advA, [CBService(Ble.store, [timeA, ctrlA, dataA, liveA, findA])])
  recorderA.disconnectDelay = 0.12  // simulate real async CoreBluetooth disconnect

  let findB = CBCharacteristic(Ble.find, .write)
  let advB: [String: Any] = [CBAdvertisementDataLocalNameKey: nameB,
                             CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, 0x00]),
                             CBAdvertisementDataIsConnectable: true]
  let recorderB = CBPeripheral(nameB, advB, [CBService(Ble.store, [findB])])

  CBPeripheral.all = [recorderA, recorderB]
  var writtenA = [Data](), writtenB = [Data]()
  var retryTriggered = false
  var err1: String? = "unset", calls1 = 0
  var err2: String? = "unset", calls2 = 0

  let nearby = Nearby()
  defer { nearby.stop() }
  precondition(wait(2) { nearby.list().count == 2 }, "nearby missed both peripherals")

  // 1) Immediate retry while FIND #1 is entering disconnecting (before didDisconnectPeripheral fires):
  // FIND #1 completes once with nil; FIND #2 waits for real disconnect and succeeds without findConnectFailed.
  recorderA.onWrite = { p, c, d in
    if c === findA {
      writtenA.append(d)
      p.delegate?.peripheral(p, didWriteValueFor: c, error: nil)
      if !retryTriggered {
        retryTriggered = true
        DispatchQueue.global().async {
          nearby.identify(recorderA.identifier.uuidString, seconds: 5, name: nameA) { e in
            err2 = e; calls2 += 1
          }
        }
      }
    }
  }
  nearby.identify(recorderA.identifier.uuidString, seconds: 5, name: nameA) { e in
    err1 = e; calls1 += 1
  }
  precondition(wait(5) { calls1 == 1 && calls2 == 1 }, "retry did not finish: c1=\(calls1) c2=\(calls2)")
  precondition(err1 == nil && err2 == nil, "retry errors: \(String(describing: err1)) / \(String(describing: err2))")
  precondition(writtenA == [Data([5]), Data([5])] && recorderA.maxConcurrentConnects == 1 && recorderA.cancels == 2)
  precondition(wait(2) { recorderA.state == .disconnected })

  // 2) Immediate bind right as FIND #3 enters disconnecting on the SAME UUID:
  // Ownership.perform waits for FIND #3's real disconnect, then binds cleanly without overlap.
  var bindTriggered = false
  var err3: String? = "unset", calls3 = 0
  let bindDone = DispatchSemaphore(value: 0)
  var bindOk = false
  var timeReads = 0
  recorderA.onRead = { p, c in
    if c === timeA {
      timeReads += 1
      c.value = Data(count: 16)
      p.delegate?.peripheral(p, didUpdateValueFor: c, error: nil)
    }
  }
  recorderA.onWrite = { p, c, d in
    if c === findA {
      writtenA.append(d)
      p.delegate?.peripheral(p, didWriteValueFor: c, error: nil)
      if !bindTriggered {
        bindTriggered = true
        Thread.detachNewThread {
          bindOk = (try? Ownership.perform(prefs, nameA, recorderA.identifier.uuidString, scan: nearby, select: true)) != nil
          bindDone.signal()
        }
      }
    }
  }
  nearby.identify(recorderA.identifier.uuidString, seconds: 5, name: nameA) { e in
    err3 = e; calls3 += 1
  }
  precondition(wait(5) { calls3 == 1 }, "FIND #3 did not finish")
  precondition(bindDone.wait(timeout: .now() + 5) == .success && bindOk, "immediate bind failed")
  precondition(err3 == nil && timeReads == 1 && recorderA.maxConcurrentConnects == 1)
  precondition(prefs.string(forKey: "bleName") == nameA && prefs.string(forKey: "bleId") == recorderA.identifier.uuidString)

  // 3) Gate timeout MUST refuse (never proceed concurrently), while a different UUID (recorderB) runs undisturbed.
  BleDeviceGate.defaultTimeout = 0.2
  let held = BleDeviceGate.acquire(recorderA.identifier, kind: .link, cancelFind: false)!
  let connectsBefore = recorderA.connects
  var errTimeout: String? = "unset", callsTimeout = 0
  nearby.identify(recorderA.identifier.uuidString, seconds: 5, name: nameA) { e in
    errTimeout = e; callsTimeout += 1
  }
  precondition(wait(2) { callsTimeout == 1 } && errTimeout == "findTimeout", "expected findTimeout, got \(String(describing: errTimeout))")
  precondition(recorderA.connects == connectsBefore, "timed-out FIND must not connect concurrently")
  precondition((try? Ownership.perform(prefs, nameA, recorderA.identifier.uuidString, scan: nearby, select: true)) == nil)
  precondition(recorderA.connects == connectsBefore, "timed-out bind must not connect concurrently")

  recorderB.onWrite = { p, c, d in
    if c === findB { writtenB.append(d); p.delegate?.peripheral(p, didWriteValueFor: c, error: nil) }
  }
  var errB: String? = "unset", callsB = 0
  nearby.identify(recorderB.identifier.uuidString, seconds: 5, name: nameB) { e in errB = e; callsB += 1 }
  precondition(wait(3) { callsB == 1 } && errB == nil && writtenB == [Data([5])], "other UUID must not be blocked")
  held.release()
  BleDeviceGate.defaultTimeout = 10
  exit(0)
}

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
let uncached = scenario.hasSuffix("uncached")
if uncached { Ownership.transport = { _, _, _, _ in throw URLError(.notConnectedToInternet) } }
TenantVault.read = { !uncached && $0 == server + "\ni/t" ? phone.rawRepresentation + cert : nil }
TenantVault.write = { _, _ in }

let board = FakeBoard(1, anchor: scenario.hasSuffix("refused") ? Data(count: 64) : FakeBoard.anchor(cert))  // refused: another tenant's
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
prefs.set("i/t", forKey: "certTenant:" + server)
// Adding a recorder says why it was refused, also when the certificate is only asked for once its services are read.
if scenario.hasPrefix("bind_") {
  let a = try Ownership(prefs, name, recorder.identifier.uuidString, uncached ? -1 : 33, explicit: true)
  try a.open()
  let link = BleLink(chunks: Recorder.queue.chunks, undated: Recorder.queue.support, mirrors: Recorder.queue.support, sliceS: { 5 }, report: { _, _ in })
  var code: String?
  do { try link.trial(a) } catch { code = deniedCode(error) }
  precondition(code == (uncached ? "accountUnverified" : "otherOwner") && !secured && !a.committed, "\(code ?? "-")")
  exit(0)
}
prefs.set("ble", forKey: "source")
prefs.set(name, forKey: "bleName")
prefs.set(recorder.identifier.uuidString, forKey: "bleId")

let link = BleLink(chunks: Recorder.queue.chunks, undated: Recorder.queue.support, mirrors: Recorder.queue.support, sliceS: { 5 }, report: { _, _ in })
link.start()
if uncached {
  precondition(wait(8) { link.state["detail"] as? String == "accountUnverified" } && recorder.connects == 0, "\(link.state)")
  exit(0)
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
