// The D3200 recorder bean on the iPhone (Runner/Bean.swift), the cases of the Android app's BeanTest.kt: the protocol
// against ws/soundcore's byte vectors (fixtures/bean-crypto.json, 0BSD), and BeanSync against a fake bean (FakeBean
// below: synthetic keys, files and audio, a made-up serial and MAC; nothing of a real bean). CryptoKit and CommonCrypto,
// so macOS only (CI: the app workflow's bean-check job):
//   cd app/ios && swiftc -o /tmp/beancheck Runner/Bean.swift Runner/BeanSync.swift Runner/Store.swift "$PWD/BeanCheck/main.swift" && /tmp/beancheck
import CryptoKit
import Foundation
import Network

func check<T: Equatable>(_ got: T, _ want: T, _ what: String = "", line: Int = #line) {
  if got != want { print("FAIL line \(line) \(what): got \(got), want \(want)"); exit(1) }
}
func throwsError(_ what: String = "", line: Int = #line, _ block: () throws -> Void) {
  do { try block(); print("FAIL line \(line) \(what): no error"); exit(1) } catch {}
}
func error<E: Error>(_ type: E.Type, line: Int = #line, _ block: () throws -> Void) -> E {
  do { try block() } catch let e as E { return e } catch { print("FAIL line \(line): \(error)"); exit(1) }
  print("FAIL line \(line): no error"); exit(1)
}

let fixtureURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("fixtures/bean-crypto.json")
let v = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as! [String: Any]
func hex(_ s: String) -> [UInt8] {
  let c = Array(s)
  return stride(from: 0, to: c.count, by: 2).map { UInt8(String(c[$0...($0 + 1)]), radix: 16)! }
}
func field(_ o: String, _ k: String) -> [UInt8] { hex((v[o] as! [String: Any])[k] as! String) }
let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("beancheck-\(UUID().uuidString)")
atexit { try? FileManager.default.removeItem(at: tmpRoot) }  // every tmp() of the run, also after a FAIL's exit(1)
func tmp() -> URL {
  let d = tmpRoot.appendingPathComponent(UUID().uuidString)
  try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
  return d
}
func sum(_ b: [UInt8]) -> UInt8 { b.reduce(0, &+) }
func made(_ type: UInt8, _ id: UInt8, _ p: [UInt8] = []) -> [UInt8] {
  let head: [UInt8] = [0x08, 0xEE, 0, 0, 0, type, id, UInt8(10 + p.count), 0]
  let b = head + p
  return b + [sum(b)]
}

// commands: ws/soundcore's vectors
check(Bean.hex(Bean.info()), "08ee0000000101" + "0a0002")
check(Bean.hex(Bean.list(0)), "08ee0000001a0e0c0000002a")
check(Bean.hex(Array(Bean.clock(0x0102_0304, -5).dropFirst(9).dropLast())), "04030201fb")
check(Bean.hex(Array(Bean.transfer(0x0102_0304, 166, true).dropFirst(9).dropLast())), "a60000000403020101")
for f in [Bean.info(), Bean.list(3), Bean.clock(1, 8), Bean.transfer(1, 0, false), Bean.hello([UInt8](repeating: 0, count: 65))] { check(Bean.allowed(f), true) }

// only five commands go out, and the Wi-Fi hotspot's on and off (#431)
check(Bean.sends, [0x0101, 0x01A6, 0x2E01, 0x1A0E, 0x1A07, 0x1A05, 0x1A02])
check(Bean.hex(Bean.wifiOn("LR-1a2b3c4d", "0123456789abcdef")), "08ee0000001a052700" + "0b" + Bean.hex(Array("LR-1a2b3c4d".utf8)) + "10" +
      Bean.hex(Array("0123456789abcdef".utf8)) + "d8")
check(Bean.hex(Bean.wifiOff()), "08ee0000001a020a001c")
// Eliqi797's WebSocket request, its last byte 0x1B as the vendor SDK and ws/soundcore send it, not the sum (cb)
check(Bean.hex(Bean.wifiTransfer(1_794_126_868, 0)), "08ee0000001a07120000000000" + "1434f06a" + "1b")
check(Bean.hex(Bean.wifiDone()), "08ee0000001a0a0b0001" + "26")  // a file's 1A/0A answered (the vendor SDK)
for f in [Bean.wifiOn("x", "password1"), Bean.wifiOff()] { check(Bean.allowed(f), true) }
// over Wi-Fi only (the hotspot's WebSocket): the request ending 0x1B and the 1A/0A answer; never over BLE
for f in [Bean.wifiTransfer(1, 166), Bean.wifiDone()] { check([Bean.allowed(f), Bean.allowed(f, wifi: true)], [false, true]) }
var sumTail = Bean.wifiTransfer(1, 166); sumTail[17] = sum(Array(sumTail.dropLast()))
check([Bean.allowed(sumTail), Bean.allowed(sumTail, wifi: true)], [true, true], "the request with its sum still one of the five")
var bleTail = Bean.transfer(1, 0, false); bleTail[18] = 0x1B
check(Bean.allowed(bleTail, wifi: true), false, "0x1B in place of the sum: the Wi-Fi request's 18 bytes only")
for p: [UInt8] in [[0], [2], [1, 0], []] { check(Bean.allowed(made(0x1A, 0x0A, p), wifi: true), false, "1A/0A: its 01 alone") }
var ackSum = Bean.wifiDone(); ackSum[10] = 0x1B
check(Bean.allowed(ackSum, wifi: true), false, "1A/0A's sum still checked")
for cmd in [0x0B87, 0x0B01, 0x1A10, 0x1A0F, 0xFF20] { check(Bean.allowed(made(UInt8(cmd >> 8), UInt8(cmd & 255)), wifi: true), false, "\(cmd) over Wi-Fi") }
// bind, auth, unbind, the record button, delete, completion ack, SPP reads, factory reset and OTA, a log read
for cmd in [0x0B87, 0x0B8B, 0x0B01, 0x01B8, 0x1882, 0x1A10, 0x1A0A, 0x1A0F, 0x1A11, 0xFF20, 0xFF01, 0x1B0E] {
  throwsError("\(cmd)") { _ = try Bean.frame(cmd >> 8, cmd & 255) }
}
check(Bean.allowed(made(0x0B, 0x87)), false)  // a frame made some other way: well formed, and still not sent
// the record button: its start alone (the frame sent to the owner's bean, 10-25), never a stop (00) or pause (02)
check(Bean.hex(Bean.startFrame()), "08ee00000018820b00019c")
check(Bean.allowed(Bean.startFrame()), true)
check(Bean.startFrame(), made(0x18, 0x82, [1]))
for p: UInt8 in [0, 2] { check(Bean.allowed(made(0x18, 0x82, [p])), false) }
check(Bean.allowed(made(0x18, 0x82)), false)
check(Bean.allowed(made(0x18, 0x82, [1, 0])), false)
var badSum = Bean.info(); badSum[9] = 0
check(Bean.allowed(badSum), false)
// a delete: only of a file the server has whole, framed and sent for that file alone (ws/soundcore's vector)
throwsError { _ = try Bean.delete(0x0102_0304, []) }
throwsError { _ = try Bean.delete(0x0102_0304, [7]) }
let del = try Bean.delete(0x0102_0304, [0x0102_0304])
check(String(Bean.hex(del).dropLast(2)), "08ee0000001a100e00" + "04030201")
check(Bean.allowed(del, [0x0102_0304]), true)
check(Bean.allowed(del), false)
check(Bean.allowed(del, [7]), false)

// reader: ws/soundcore's framing vectors, one frame, and one split over notifications after junk
let r = Bean.Reader()
let f1 = r.push(hex("09ff00000110a20a00c5"))
check(f1.count, 1)
check([f1[0].type, f1[0].id, f1[0].status, f1[0].payload.count], [0x10, 0xA2, 1, 0])
check(r.push(hex("de09")).isEmpty, true)
check(r.push(hex("ff00000110a2")).isEmpty, true)
check(r.push(hex("0a00c5")).map(\.cmd), [0x10A2])
check(r.push(hex("09ff00000110a20a00c4") + hex("09ff00000110a20a00c5")).map(\.cmd), [0x10A2])  // a bad sum skipped
check(Bean.Frame(type: 0x01, id: 0x01, status: 0x11, payload: []).ok, false)  // device commands: status 1 only
check(Bean.Frame(type: 0x1A, id: 0x07, status: 0x11, payload: []).ok, true)

// crypto
check(try Bean.ctr(field("aes_256_ctr", "key_hex"), field("aes_256_ctr", "iv_hex"), field("aes_256_ctr", "plaintext_hex")),
      field("aes_256_ctr", "ciphertext_hex"))
check(Bean.hkdf(field("hkdf_sha256", "shared_secret_hex")), field("hkdf_sha256", "derived_key_hex"))
// ECDH: the app's private value 3, the device's public key (its private value 4)
let mine = try P256.KeyAgreement.PrivateKey(rawRepresentation: [UInt8](repeating: 0, count: 31) + [3])
check(Bean.pub(mine), field("ecdh_p256", "app_public_key_hex"))
let device = field("ecdh_p256", "device_public_key_hex"), shared = field("ecdh_p256", "shared_secret_hex")
check(try Bean.shared(mine, device), shared)
check(try Bean.session(mine, device + shared), Bean.hkdf(shared))
throwsError("not the secret we got") { _ = try Bean.session(mine, device + [UInt8](repeating: 0, count: 32)) }
check(try Bean.fileKey(field("file_key", "session_key_hex"), field("file_key", "session_nonce_hex"), field("file_key", "encrypted_file_key_hex")),
      field("file_key", "file_key_hex"))
let nonce = field("audio_counter", "nonce_hex")
check(try Bean.iv(nonce, 3), field("audio_counter", "counter_hex"))
check(try Bean.iv(nonce, Bean.maxSeq), field("audio_counter", "max_counter_hex"))
throwsError { _ = try Bean.iv(nonce, Bean.maxSeq + 1) }
check(try Bean.opus(field("file_key", "file_key_hex"), nonce, Bean.Slice(seq: 3, flags: 0, data: field("audio_slice", "ciphertext_hex"))),
      field("audio_slice", "plaintext_hex"))

/// A bean as the protocol has it, scripted, for BeanSync (FakeBean in BeanTest.kt): it answers the five commands and
/// the start (`startable`: it records in a new file, else it only echoes it), wraps file keys in the session key of
/// each connection and encrypts each unit as a bean does; `onTransfer` says what a 1A/07 starts and `script` what
/// happens when the phone waits a second or more and nothing is on its way (out of script: the link goes).
final class FakeBean: BeanIo {
  var t: Int64
  private let keys = Bean.keys()
  private var session: [UInt8] = []
  private var rnd = SystemRandomNumberGenerator()
  private var out: [([UInt8], Int64)] = []  // notifications, and the ms before each
  private var fileKeys: [Int64: ([UInt8], [UInt8])] = [:]
  var recording = false
  var open: Int64 = 0
  var listed: [(Int64, Int64)] = []  // in order, as the bean lists them
  var sent: [[UInt8]] = []
  var sentAt: [Int64] = []  // when each of `sent` went
  var transfers: [[Int64]] = []  // file, from unit, live
  var onTransfer: (Int64, Int64, Bool) -> Void = { _, _, _ in }
  var script: [() throws -> Void] = []
  var logs: [(String, String)] = []
  var logFields: [[String: Any]] = []  // each log's fields, as `logs`
  var pageOpen = false  // the live page is open (BeanIo.watched)
  var heldAt: Int64?
  var holds: [Int64?] = []
  var ends: [Int64] = []
  var refusedStarts: Set<Int64> = []
  var deleted: [Int64] = []
  var refuseDelete: Set<Int64> = []
  var confirmed: () -> Set<Int64> = { [] }
  var startable = false
  var debugDeletes: Set<Int64> = [], debugStop = false  // what the debug interface may send besides (SU-710)
  var pausing: () -> Bool = { false }  // BeanSync.pausing: 18/82 02 only while the person's pause goes (SU-776)
  var onReady: (() -> Void)?
  var keptPause: Int64 = 0  // defaults pause:<tag> (BeanIo.pauseKeep)
  var stopEchoOnly = false
  var pauseLost = false  // 18/82 02 gets no answer
  var starts = 0
  var reports: [[String: Any]] = []
  var customHotspotConfig = BeanHotspotConfig()
  func hotspotConfig() -> BeanHotspotConfig { customHotspotConfig }

  init(_ now: Int64) { t = now }

  func list(_ id: Int64, _ ms: Int64) { if let i = listed.firstIndex(where: { $0.0 == id }) { listed[i].1 = ms } else { listed.append((id, ms)) } }
  func sentOf(_ cmd: Int) -> [UInt8] { Array(sent.last { Int($0[5]) << 8 | Int($0[6]) == cmd }!.dropFirst(9).dropLast()) }

  func send(_ frame: [UInt8]) throws {
    check(Bean.allowed(frame, confirmed().union(debugDeletes), wifi: onWifi, stop: debugStop, pause: pausing()), true,
          "only the five commands, a delete of a confirmed file and the start reach the bean (and what the debug interface asks)")
    sent.append(frame); sentAt.append(t)
    let p = Array(frame[9..<(frame.count - 1)])
    switch Int(frame[5]) << 8 | Int(frame[6]) {
    case 0x2E01:  // a new connection: nothing of the one before is on its way
      out = []
      let s = try Bean.shared(keys, p)
      session = Bean.hkdf(s)
      push(0x2E01, Bean.pub(keys) + s)
    case 0x0101: push(0x0101, info())
    case 0x1A05:  // 192.168.43.1:443 (ws/soundcore's capture); dropOnWifi: BLE goes before the answer
      let name = String(decoding: p[1..<(1 + Int(p[0]))], as: UTF8.self)
      if dropOnWifi { script.insert({ throw BeanSync.Gone("dropped for the hotspot") }, at: 0) }
      else if !ssids.insert(name).inserted { push(0x1A05, []) } else if let hotspot { push(0x1A05, hotspot) }
    case 0x1A02:  // dropOnWifiOff: BLE goes before the answer, so many times
      if dropOnWifiOff > 0 { dropOnWifiOff -= 1; script.insert({ throw BeanSync.Gone("gone before 1A/02's answer") }, at: 0) } else { push(0x1A02, []) }
    case 0x01A6: push(0x01A6, [])
    case 0x1A0A: check(onWifi, true, "1A/0A answered over Wi-Fi only")
    case 0x1A0E:
      if dropOnList { script.insert({ throw BeanSync.Gone("gone while listing") }, at: 0); break }  // BLE goes before the answer
      if silentList { break }  // no answer at all: ask() times out
      let page: [UInt8] = Bean.u16(p, 0) > 0 ? Bean.u16le(0) : listed.reduce(Bean.u16le(listed.count)) { $0 + Bean.le32($1.0) + Bean.le32($1.1) }
      push(0x1A0E, [page, Bean.le32(open), [0, 0, 0, 0]].flatMap { $0 })
    case 0x1A10:
      let id = Bean.u32(p, 0)
      deleted.append(id)
      if refuseDelete.contains(id) { push(0x1A10, [], status: 2) } else { listed.removeAll { $0.0 == id }; push(0x1A10, []) }
    case 0x1882:  // as the owner's bean (10-25): the command echoed (01 9c) whatever it does, the new file 850 ms on
      if pauseLost && p[0] == 2 { break }
      starts += 1
      push(0x1882, [p[0], frame.last!])
      if p[0] == 0 && !stopEchoOnly { recording = false; open = 0; push(0x1882, [0]) }  // the debug interface's stop: the button's state after
      else if startable { recording = true; open = t / 1000; rotation(open, wait: 850) }
    case 0x1A07:
      check(p.count == 8, onWifi, "1A/07 over Wi-Fi has no realtime flag, over BLE it has")
      let t = [Bean.u32(p, 4), Bean.u32(p, 0) / Int64(Bean.unit), p.count > 8 && p[8] == 1 ? 1 : 0]
      transfers.append(t)
      if onWifi, let n = wifiIgnore[t[0]], n > 0 { wifiIgnore[t[0]] = n - 1; break }  // the bean ignoring a request
      onTransfer(t[0], t[1], t[2] == 1)
    default: break
    }
    onSend(Int(frame[5]) << 8 | Int(frame[6]))
  }

  func receive(_ ms: Int64) throws -> [UInt8]? {
    if out.isEmpty && ms < 1000 { t += ms; return nil }  // the pause between transfers: not a script step
    if out.isEmpty {
      guard !script.isEmpty else { throw BeanSync.Gone("out of script") }
      try script.removeFirst()()
    }
    guard !out.isEmpty else { t += ms; return nil }
    let (b, wait) = out.removeFirst()
    t += wait
    return b
  }

  func now() -> Int64 { t }
  func monotonicNow() -> Int64 { t }
  var slice = 50  // live units a piece (the app's slice)
  func liveUnits() -> Int { slice }
  func watched() -> Bool { pageOpen }
  func log(_ kind: String, _ text: String, _ level: String?, _ fields: [String: Any], _ at: Int64?) { logs.append((kind, text)); logFields.append(fields) }
  func report(_ hw: [String: Any]) { reports.append(hw); onReady?(); onReady = nil }
  var phoneStateNow: [String: Any] = ["foreground": false, "locked": true, "net": ["wifi"]]
  func phoneState() -> [String: Any] { phoneStateNow }
  var heatNow: [String: Any] = [:]  // BeanIo.heat()'s
  var slept: Int64 = 0  // what bootNow() has more than monotonicNow(): the phone's sleep
  func bootNow() -> Int64 { t + slept }
  func heat() -> [String: Any] { heatNow }
  func notifications() -> [String: Any] { ["ble_notes_s": 33.0] }
  func hold(_ at: Int64?) { holds.append(at); heldAt = at }
  func held() -> Int64? { heldAt }
  var liveFroms: [Int64] = []
  func liveFrom(_ at: Int64) { liveFroms.append(at) }
  func end(_ at: Int64) { ends.append(at) }
  func piece() {}
  func refused() -> Set<Int64> { refusedStarts }
  var cover: (Int64, Int64) -> (bind: Int64, spans: [(Int64, Int64)])? = { _, _ in nil }  // GET /api/coverage's answer
  var coverAsks: [[Int64]] = []
  func coverage(_ since: Int64, _ until: Int64) -> (bind: Int64, spans: [(Int64, Int64)])? {
    coverAsks.append([since, until]); return until - since <= 31 * 86_400_000 ? cover(since, until) : nil  // the server: a 400 past 31 days
  }
  var holdCover = false, coverWork: [() -> Void] = []  // detach()'s work kept until run (a slow server), else run at once
  func detach(_ work: @escaping () -> Void) { if holdCover { coverWork.append(work) } else { work() } }
  var wifiAsk = false, onWifi = false, dropOnWifi = false, dropOnWifiOff = 0, dropOnList = false, silentList = false
  var onSend: (Int) -> Void = { _ in }  // after the bean's answer to each command
  var hotspot: [UInt8]? = [1, 0x2B, 0xA8, 0xC0, 0xBB, 1]  // 1A/05's answer (nil: none)
  var ssids: Set<String> = []  // the names 1A/05 had: a repeated one gets an empty answer (Bean.wifiOn)
  var battery: UInt8 = 7  // 01/01's level: 7 is 80%
  var wifiIgnore: [Int64: Int] = [:]  // 1A/07s over Wi-Fi left unanswered: so many
  var joins: [(String, String, [UInt8])] = []
  func wifiAsked() -> Bool { defer { wifiAsk = false }; return wifiAsk }
  var isDfuBusy = false
  func dfuBusy() -> Bool { isDfuBusy }
  var slowReconnectAsk = false
  func slowReconnectAsked() -> Bool { defer { slowReconnectAsk = false }; return slowReconnectAsk }
  func pauseKeep(_ until: Int64) { keptPause = until }
  func pauseKept() -> Int64 { keptPause }
  var back = false  // the app in the background (BeanIo.away)
  func away() -> Bool { back }
  var task = BeanSync.Kept.none, fastHolds: [String] = [], shown: [(Int64, Int64)] = []  // FastTask's, as BeanSync has it
  func fastHold(_ on: Bool, early: Bool) { fastHolds.append(on ? "on" : early ? "early" : "off") }
  func fastKept() -> BeanSync.Kept { task }
  func fastProgress(_ doneKb: Int64, _ totalKb: Int64) { shown.append((doneKb, totalKb)) }
  var kept: (open: Bool, fastAt: Int64) = (false, 0)  // the prefs (wifiOpen:, wifiAt:): kept across a BeanSync made anew
  func wifiKeep(_ open: Bool, _ fastAt: Int64) { kept = (open, fastAt) }
  func wifiKept() -> (open: Bool, fastAt: Int64) { kept }
  var onJoin: () -> Void = {}
  var joinFails: [Error] = []  // the next joins' ends, one each (BeanWifi.open's, its own tries all done)
  func wifiJoin(_ ssid: String, _ password: String, _ endpoint: [UInt8]) throws {
    joins.append((ssid, password, endpoint))
    onJoin()
    if !joinFails.isEmpty { throw joinFails.removeFirst() }
    onWifi = true
  }
  func wifiLeave() { onWifi = false }
  var onWifiFinished: () -> Void = {}
  func wifiFinished() { onWifiFinished() }
  var reconnected = 0, reconnectFails = false  // wifiReconnect()'s calls; true: none comes up
  func wifiReconnect() throws {
    reconnected += 1
    if reconnectFails { throw Bean.Fail("no answer in 5 s") }
    out.removeAll()  // what the old socket had on its way never comes
  }

  func info() -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 57)
    b[0] = 1; b[1] = battery; b[38] = 5
    b.replaceSubrange(3..<8, with: Array("01.00".utf8)); b.replaceSubrange(8..<24, with: Array("fake000000000001".utf8))
    b.replaceSubrange(24..<28, with: Bean.le32(30_000_000)); b.replaceSubrange(28..<32, with: Bean.le32(20_000_000))
    b.replaceSubrange(39..<45, with: [2, 0, 0, 0, 0x0A, 0x0B])
    b[50] = recording ? 1 : 0
    return b
  }

  /// A frame from the bean (status 1: done), in notifications of up to 200 B.
  /// Bytes as they are, a frame's start without its rest: a socket that stopped mid-frame.
  func raw(_ b: [UInt8]) { out.append((b, 0)) }
  /// What `send` queues, in one read (a message of several frames: BeanSync parses all of them at once), as late
  func together(_ send: () -> Void) {
    let n = out.count
    send()
    let m = out[n...]
    out.removeSubrange(n...)
    out.append((m.flatMap { $0.0 }, m.reduce(0) { $0 + $1.1 }))
  }
  func push(_ cmd: Int, _ payload: [UInt8], wait: Int64 = 0, status: UInt8 = 1) {
    let n = payload.count + 10
    let head: [UInt8] = [0x09, 0xFF, 0, 0, status, UInt8(cmd >> 8), UInt8(cmd & 255), UInt8(n & 255), UInt8(n >> 8)]
    let f = head + payload
    let whole = f + [sum(f)]
    for (i, start) in stride(from: 0, to: whole.count, by: 200).enumerated() {
      out.append((Array(whole[start..<min(start + 200, whole.count)]), i == 0 ? wait : 0))
    }
  }

  func random(_ n: Int) -> [UInt8] { (0..<n).map { _ in UInt8.random(in: 0...255, using: &rnd) } }

  func header(_ file: Int64, _ size: Int64, code: UInt8 = 0) {
    fileKeys[file] = (fileKeys[file]?.0 ?? random(32), random(16))  // a new nonce each answer, as a bean may
    let (k, n) = fileKeys[file]!
    let sn = random(16)
    let wrapped: [UInt8] = try! Bean.ctr(session, sn, Array("soundcored3200".utf8) + k)
    push(0x1A07, [Bean.le32(file), Bean.le32(size), n, wrapped, sn, [code]].flatMap { $0 })
  }

  /// Units three to a frame, `ms` each (20: real time); the audio says its file and seq.
  func units(_ file: Int64, _ seqs: [Int64], last: Int64 = -1, marks: Set<Int64> = [], wait: Int64 = 0, ms: Int64 = 20) {
    let (k, n) = fileKeys[file]!
    for (i, c) in stride(from: 0, to: seqs.count, by: 3).map({ Array(seqs[$0..<min($0 + 3, seqs.count)]) }).enumerated() {
      push(0x1A08, c.reduce([UInt8]()) { acc, s in
        let flags = UInt8((s == last ? 4 : s == 0 ? 2 : 0) | (marks.contains(s) ? 1 : 0))
        let enc: [UInt8] = try! Bean.ctr(k, Bean.iv(n, s), audio(file, s))
        return acc + [Bean.le32(s), [flags], enc, [0]].flatMap { $0 }
      }, wait: ms * Int64(c.count) + (i == 0 ? wait : 0))
    }
  }

  /// The file being recorded as the bean answers a 1A/07 for it (the 10-27 probe): realtime=1 from the unit it is at,
  /// whatever the offset; realtime=0 from the offset, at 2.5× real time while behind, then on as it records; never an
  /// end. A closed file asked for meanwhile: the open file from 0 (10-26). `openAt`: its unit 0.
  var openAt: Int64 = 0
  private var nextSeq: Int64 = 0  // its next unit on the way
  private var nextAt: Int64 = 0   // when the last went
  func answer(_ file: Int64, _ from: Int64, _ realtime: Bool) {
    header(open, 0xFFFF_FFFF)
    nextSeq = file != open ? 0 : realtime ? (t - openAt) * 1000 / unitUs : from
    nextAt = t
  }
  var unitUs: Int64 = 20_000  // how long a unit takes the bean to record by the phone's clock (#233: up to 20.015 ms)
  /// `n` more of those units, three to a frame.
  func more(_ n: Int) {
    nextAt = max(nextAt, t)
    for c in stride(from: nextSeq, to: nextSeq + Int64(n), by: 3).map({ Array($0..<min($0 + 3, nextSeq + Int64(n))) }) {
      let at = max(nextAt + 8 * Int64(c.count), openAt + (c.last! + 1) * unitUs / 1000)
      units(open, c, wait: at - nextAt, ms: 0)
      nextAt = at
    }
    nextSeq += Int64(n)
  }

  func complete(_ file: Int64) { push(0x1A0A, [[0], Bean.le32(0), Bean.le32(file)].flatMap { $0 }) }
  func rotation(_ file: Int64, wait: Int64 = 0) { push(0x1A06, Bean.le32(file) + [0], wait: wait) }
  private func audio(_ file: Int64, _ seq: Int64) -> [UInt8] {
    let s = UInt32(seq)
    let head: [UInt8] = [0xBC, UInt8(s >> 24), UInt8(s >> 16 & 255), UInt8(s >> 8 & 255), UInt8(s & 255), UInt8(file % 251)]
    return head + [UInt8](repeating: 0, count: 154)
  }
}

/// An Ogg file's packets (OpusHead, OpusTags, then the audio).
func packets(_ f: URL) -> [[UInt8]] {
  let b = [UInt8](try! Data(contentsOf: f))
  var out: [[UInt8]] = [], cur: [UInt8] = [], p = 0
  while p < b.count {
    check(Array(b[p..<(p + 4)]), Array("OggS".utf8))
    let n = Int(b[p + 26])
    var body = p + 27 + n
    for i in 0..<n {
      let l = Int(b[p + 27 + i])
      cur += b[body..<(body + l)]; body += l
      if l < 255 { out.append(cur); cur = [] }
    }
    p = body
  }
  return out
}
func queue(_ chunks: URL) -> [URL] {
  ((try? FileManager.default.contentsOfDirectory(at: chunks, includingPropertiesForKeys: nil)) ?? [])
    .filter { $0.pathExtension == "ogg" }.sorted { startMs($0) < startMs($1) }
}
func startMs(_ f: URL) -> Int64 { Int64(f.deletingPathExtension().lastPathComponent.split(separator: "@")[0])! }
func seqOf(_ p: [UInt8]) -> Int64 { Int64(p[1]) << 24 | Int64(p[2]) << 16 | Int64(p[3]) << 8 | Int64(p[4]) }

// parsing
let unit: [UInt8] = [Bean.le32(7), [5], (0..<160).map { UInt8($0) }, [0]].flatMap { $0 }
let s0 = try Bean.slices(unit + unit)[0]
check([s0.seq, Int64(s0.flags)], [7, 5])
check(s0.data, (0..<160).map { UInt8($0) })
throwsError { _ = try Bean.slices(Array(unit.prefix(165))) }
let hw0 = try Bean.info(FakeBean(0).info())
check(hw0["battery"] as? Int, 80); check(hw0["charge"] as? String, "battery"); check(hw0["fw"] as? String, "01.00")
check(hw0["free_kb"] as? Int64, 20_000_000); check(hw0["case_battery"] as? Int, 60); check(hw0["recording"] as? Bool, false)
check(Bean.serial(FakeBean(0).info()), "fake000000000001")
check([Bean.pct(0), Bean.pct(9), Bean.pct(100)], [10, 100, 100])
let l = try Bean.listing([Bean.u16le(2), Bean.le32(11), Bean.le32(2000), Bean.le32(12), Bean.le32(4000), Bean.le32(13), [0, 0, 0, 0]].flatMap { $0 })
check(l.files.map { [$0.id, $0.ms] }, [[11, 2000], [12, 4000]])
check(l.open, 13)
// the name is from the MAC in the manufacturer data (company id first, as iOS gives it), whatever address it comes from
let adv: [UInt8] = [0x02, 0x00] + [0, 0, 0x0A, 0x0B, 0x91, 0, 0]
check(Bean.name(adv), "D3200-0A0B")
check(Bean.flags(adv), 0x91)
check(Bean.name([0x02, 0x00, 1, 2, 3]), nil)
check(Bean.flags([0x02, 0x00, 1, 2, 3]), -1)
check(Bean.isBean("D3200-0A0B"), true); check(Bean.isBean("LR-P3-0A0B"), false); check(Bean.isBean("xD3200-0A0B"), false)

let t0: Int64 = 1_793_000_000_000

/// What a fake bean records goes up as pieces, each unit once and dated by its seq: the file being recorded from its
/// start (begun 30 s before) on to live, on in the next file it rotates to, a drop mid-file resumed by its byte offset,
/// a hole asked for again once the recording stops, then the end after everything uploads. A file from before the bean
/// was added is never asked for.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks"), state = dir.appendingPathComponent("state.json")
  let since = t0 - 3_600_000
  let bean = FakeBean(t0)
  let a = (t0 - 30_000) / 1000, old = since / 1000 - 100
  var b: Int64 = 0
  bean.recording = true; bean.open = a; bean.list(old, 60_000)
  bean.onTransfer = { file, from, live in
    switch (file == bean.open, file) {
    case (true, a):  // from the offset asked (realtime=0), on to live
      bean.header(file, 0xFFFF_FFFF)
      bean.units(file, Array(from...1749), last: 1749)
      bean.complete(file)
      b = (bean.t + 5000) / 1000 + 1
      bean.rotation(b); bean.open = b; bean.list(a, 35_000)
    case (true, b) where from == 0:
      bean.header(file, 0xFFFF_FFFF)
      bean.units(file, Array(0...199))
      bean.script.append { throw BeanSync.Gone("link dropped") }
    case (true, b):  // again after the drop, from its offset; ten units lost on the way
      bean.header(file, 0xFFFF_FFFF)
      bean.units(file, Array(200...249) + Array(260...299), last: 299)
      bean.complete(file)
      bean.push(0x1882, [0])
      bean.recording = false; bean.open = 0; bean.list(b, 6000)
    case (false, a): bean.header(file, 1750 * Int64(Bean.unit)); bean.units(file, Array(from...1749), last: 1749); bean.complete(file)
    case (false, b): bean.header(file, 300 * Int64(Bean.unit)); bean.units(file, Array(from...299), last: 299); bean.complete(file)
    default: check("asked for \(file) from \(from) live \(live)", "")
    }
  }
  let one = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  check(error(BeanSync.Gone.self) { try one.session(since: since, steps: "") }.description, "link dropped")
  let anchors = one.files.mapValues(\.anchor)  // the files go once deleted on the bean
  check(anchors[a]!, a * 1000, "the bean's clock: a read from 0 starts behind, its first unit is not now")
  check(bean.heldAt, nil, "closed A is pending while B records: no hold")
  check(bean.holds.isEmpty, true, "live never sets a hold")
  check(bean.liveFroms, [anchors[a]! - 60_000, anchors[b]! - 60_000], "each live transfer: its pieces go up ahead of a backlog")
  check((t0 / 1000 - 1...t0 / 1000 + 1).contains(Bean.u32(bean.sentOf(0x01A6), 0)), true)

  // a new session (what the phone knows of the files read back): on in B from its offset, then the backlog
  var pieces: [(Int64, [[UInt8]])] = []
  bean.script.append {  // the uploader takes every piece, then time goes on
    for f in queue(chunks) { pieces.append((startMs(f), packets(f))); try FileManager.default.removeItem(at: f) }
    bean.t += 1000
  }
  bean.script.append { bean.t += 6000 }
  let two = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  bean.confirmed = { two.deletable }
  _ = error(BeanSync.Gone.self) { try two.session(since: since, steps: "") }
  check(bean.transfers, [[a, 0, 0], [b, 0, 0], [b, 200, 0], [b, 250, 0]])
  check(bean.logs.contains { $0.0 == "bean_gap" && $0.1.contains("250..259") }, true)
  check(Array(bean.liveFroms.dropFirst(2)), [anchors[b]! + 200 * 20 - 60_000], "live again from its offset; the backlog sets none")
  var seen: [Int64: [Int64]] = [:]
  for (start, ps) in pieces {
    check(ps[0][9], 2, "stereo")
    for (i, p) in ps.dropFirst(2).enumerated() {
      let file = p[5] == UInt8(a % 251) ? a : b
      check(p[0], 0xBC, "decrypted")
      check(anchors[file]! + seqOf(p) * 20, start + Int64(i) * 20, "dated by its seq")
      seen[file, default: []].append(seqOf(p))
    }
  }
  check(seen[a]!.sorted(), Array(0...1749), "each unit once")
  check(seen[b]!.sorted(), Array(0...299))
  check(bean.heldAt, nil, "all up: no hold")
  check(bean.ends, [anchors[b]! + 300 * 20])
  check(bean.transfers.contains { $0[0] == old }, false)
  check(bean.deleted, [a, b], "whole on the server: off the bean, once")
}

/// The natural 6-hour file rollover: the old partial piece is flushed, the session ends (natural rollover), the next
/// connection goes live in the new file and the old tail is fetched once the recording stops; each unit once, dated by
/// its own file.
func rollover(late: Bool, manual: Bool = false, paused: Bool = false) {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = t0 / 1000, b = a + 1
  bean.recording = true; bean.open = a; bean.list(a, 0)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  bean.onTransfer = { file, from, live in
    switch (file == bean.open, file) {
    case (true, a):
      bean.header(file, 0xFFFF_FFFF)
      bean.units(file, Array(0...24))
      if manual { bean.push(0x1882, [0]); bean.push(0x1882, [1]) }
      if paused { bean.push(0x1882, [2]) }
      bean.rotation(b, wait: 500)
      bean.open = b; bean.list(a, 600); bean.list(b, 0)
    case (true, b):
      check(packets(queue(chunks)[0]).count - 2, 25, "rollover flushed the old partial piece")
      check(sync.gap(sync.files[a]!), 25, "old tail remains pending")
      check(sync.files[a]!.total, -1)
      bean.header(file, 0xFFFF_FFFF)
      bean.units(file, Array(0...11))
      if late { bean.complete(a) }
      bean.units(file, Array(12...24), last: 24)
      bean.script.append {
        check(bean.logs.filter { $0.0 == "bean_xfer" && $0.1.contains("文件 \(a) 传完") }.count, 1, "old completion cannot end the new transfer")
        bean.push(0x1882, [0]); bean.complete(b)
        bean.recording = false; bean.open = 0; bean.list(b, 500)
      }
    case (false, a):
      check(from, 24, "its length unknown: from the last unit had (backlog())")
      bean.header(file, 30 * Int64(Bean.unit))
      bean.units(file, Array(from...29), last: 29); bean.complete(file)
    default: check("asked for \(file) from \(from) live \(live)", "")
    }
  }
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description, "file \(a): rolled over to \(b)")
  check(again.naturalRollover, !manual && !paused)
  check(bean.transfers, [[a, 0, 0]], "no rejoin on the old connection")
  check(packets(queue(chunks)[0]).count - 2, 25)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers, [[a, 0, 0], [b, 0, 0], [a, 24, 0]])
  var seen: [Int64: [Int64]] = [:]
  for piece in queue(chunks) {
    for (i, p) in packets(piece).dropFirst(2).enumerated() {
      let file = p[5] == UInt8(a % 251) ? a : b
      check(p[0], 0xBC)
      check((0...3000).contains(sync.files[file]!.anchor - file * 1000), true, "anchor near the file's start")
      check(sync.files[file]!.anchor + seqOf(p) * Bean.frameMs, startMs(piece) + Int64(i) * Bean.frameMs, "dated by its own file and seq")
      seen[file, default: []].append(seqOf(p))
    }
  }
  check(seen[a]!.sorted(), Array(0...29), "old units and recovered tail, each once")
  check(seen[b]!.sorted(), Array(0...24), "new units, including after the late completion")
  check(bean.logs.filter { $0.0 == "bean_xfer" && $0.1.contains("文件 \(a) 传完") }.count, 2)  // live, then its missing tail
  check(bean.logs.filter { $0.0 == "bean_xfer" && $0.1.contains("文件 \(b) 传完") }.count, 1)
  check(sync.gap(sync.files[a]!), nil)
}
rollover(late: false)
rollover(late: true)
rollover(late: false, manual: true)
rollover(late: false, paused: true)

/// 11-09: the button starts a recording mid catch-up (only 1A/06, no 18/82). No more of the old file comes: the session
/// ends at once, not 30 s on and not a try of that file; the next goes live in the new file from its unit 0, and once
/// the recording stops the old file goes on from where it stopped.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = t0 / 1000 - 600, b = t0 / 1000 + 10
  bean.list(a, 300 * Bean.frameMs)
  bean.script.append {}  // the start: only echoed
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.confirmed = { sync.deletable }
  var pressed: Int64 = 0
  bean.onTransfer = { file, from, realtime in
    switch file {
    case a where from == 0:
      bean.header(file, 300 * Int64(Bean.unit))
      bean.units(file, Array(0...99))
      bean.script.append {
        pressed = bean.t
        bean.recording = true; bean.open = b; bean.openAt = bean.t; bean.list(b, 0); bean.rotation(b, wait: 400)
      }
    case b where !bean.recording: bean.header(file, 30 * Int64(Bean.unit), code: 3)  // closed: its length, nothing after
    case b:
      bean.answer(file, from, realtime); bean.more(30)
      bean.script.append { bean.push(0x1882, [0]); bean.complete(b); bean.recording = false; bean.open = 0; bean.list(b, 30 * Bean.frameMs) }
    case a: bean.header(file, 300 * Int64(Bean.unit)); bean.units(file, Array(from...299), last: 299); bean.complete(file)
    default: check("asked for \(file) from \(from) realtime \(realtime)", "")
    }
  }
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description, "file \(a): the bean began recording \(b)")
  check(bean.t - pressed < 1000, true, "at once, not after the 30 s guard")
  check(sync.files[a]!.tries, 0, "not a try")
  check(sync.files[a]!.have.map { [$0.0, $0.1] }, [[0, 100]])
  check(bean.logs.contains { $0.0 == "bean_xfer" && $0.1.contains("补传文件 \(a) 停在单元 100") }, true)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers.map { [$0[0], $0[1]] }, [[a, 0], [b, 0], [a, 100], [b, 29]], "b's length unknown: from its last unit")
  check(sync.files[b]!.have.map { [$0.0, $0.1] }, [[0, 30]], "live in the new file from its unit 0")
  check(sync.gap(sync.files[a]!), nil, "the rest after the stop")
  check(sync.files[a]!.tries, 0)
}

/// Only an explicit start begins a file. A physical stop holds across reconnects.
do {
  let dir = tmp()
  let since = t0 - 3_600_000
  let bean = FakeBean(t0)
  bean.startable = true
  bean.onTransfer = { file, from, _ in
    if file == bean.open {  // units 0..35 lost on the way, until the button stops it
      bean.header(file, 0xFFFF_FFFF)
      bean.units(file, Array(36...1999))
      bean.push(0x1882, [0]); bean.complete(file)
      bean.recording = false; bean.open = 0; bean.list(file, 2000 * 20)
    } else { bean.header(file, 2000 * Int64(Bean.unit)); bean.units(file, Array(from...1999), last: 1999); bean.complete(file) }
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.onReady = { sync.request(.start) }
  _ = error(BeanSync.Again.self) { try sync.session(since: since, steps: "") }
  let c = t0 / 1000  // the file the start began
  check(bean.transfers, [[c, 0, 0], [c, 0, 0]])
  check(bean.starts, 1)
  check(bean.sent.filter { $0 == Bean.startFrame() }.count, 1)
  _ = error(BeanSync.Gone.self) { try sync.session(since: since, steps: "") }  // the app's own reconnect: the stop holds
  check(bean.starts, 1)
  check(sync.gap(sync.files[c]!), nil, "all of it on the phone")
  bean.startable = false
  bean.script.append {}  // the wait for its new file
  _ = error(BeanSync.Gone.self) { try sync.session(since: since, steps: "") }  // a new connection
  check(bean.starts, 1, "a new connection leaves the bean idle")
  var result: Bool?
  bean.onReady = { sync.request(.start) { result = $0 } }
  bean.script = [{}, {}]
  _ = error(BeanSync.Gone.self) { try sync.session(since: since, steps: "") }
  check(result, false, "echo only")
  check(sync.recording, false)
  check(bean.starts, 2)
  check(bean.sent.filter { $0[5] == 0x18 }.allSatisfy { $0 == Bean.startFrame() }, true)
}

/// Off the bean go only files the server has whole: not one with a hole, one with a piece the server refused or still
/// queued, the file being recorded, or one from before the bean was added here; a whole one, once.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks"), state = dir.appendingPathComponent("state.json")
  try FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true)
  let since = t0 - 3_600_000
  let old = since / 1000 - 100, hole = t0 / 1000 - 900, refused = hole + 100, queued = hole + 200
  let whole = hole + 300, open = hole + 400, nay = hole + 500
  func f(_ id: Int64, _ h: String, wait: Int64 = 0) -> String { "\"\(id)\":{\"a\":\(id * 1000),\"t\":10,\"w\":\(wait),\"h\":\(h)}" }
  try ("{" + [f(old, "[[0,10]]"), f(hole, "[[0,4],[6,10]]", wait: t0 + 3_600_000), f(refused, "[[0,10]]"), f(queued, "[[0,10]]"),
              f(whole, "[[0,10]]"), f(open, "[[0,10]]"), f(nay, "[[0,10]]")].joined(separator: ",") + "}").write(to: state, atomically: true, encoding: .utf8)
  let q = chunks.appendingPathComponent("\(queued * 1000)@D3200-0A0B.ogg")
  try Data(count: 8).write(to: q)
  let bean = FakeBean(t0)
  for id in [old, hole, refused, queued, whole, nay] { bean.list(id, 200) }
  bean.refuseDelete = [nay]  // the bean says no: it stays, and is not asked again
  bean.open = open
  bean.refusedStarts = [refused * 1000 + 60]
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  bean.confirmed = { sync.deletable }
  for _ in 0..<6 { bean.script.append {} }
  bean.script.append { try FileManager.default.removeItem(at: q) }  // its last piece up
  for _ in 0..<12 { bean.script.append {} }
  _ = error(BeanSync.Gone.self) { try sync.session(since: since, steps: "") }
  check(bean.deleted, [whole, nay, queued])
  check(Set(bean.listed.map(\.0)), [old, hole, refused, nay])
  check(sync.files[nay] != nil, true)
  check(bean.logs.contains { $0.0 == "bean_delete" && $0.1.contains("\(whole)") && $0.1.contains("10 个单元") }, true)
  check(sync.files[whole] == nil, true)
  check(sync.deletable.isEmpty, true)
}

/// A piece that cannot be written (no room on the phone) loses its units, not the file: they are not marked had, so no
/// later piece spans the hole they leave (here 60..89, lost on the way), the hole is asked for again, and the file stays
/// on the bean until it is whole (PR #186 review).
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks"), fm = FileManager.default
  let bean = FakeBean(t0)
  let a = t0 / 1000 - 3600
  bean.list(a, 120 * 20)
  var pieces: [(Int64, [[UInt8]])] = []
  let upload: () throws -> Void = { for f in queue(chunks) { pieces.append((startMs(f), packets(f))); try fm.removeItem(at: f) } }
  bean.onTransfer = { file, from, live in
    check(live, false)
    bean.header(file, 120 * Int64(Bean.unit))
    if bean.transfers.count == 1 {
      try! fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: chunks.path)  // no room: no piece is written
      let lossy: [Int64] = Array(0..<60) + Array(90..<120)
      bean.units(file, lossy, last: 119)
      bean.script.append { try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: chunks.path); bean.complete(file) }
    } else {
      check(bean.deleted, [], "nothing deleted before the file is whole")
      bean.units(file, Array(from..<120), last: 119)
      bean.complete(file)
      bean.script.append(upload)
      for _ in 0..<8 { bean.script.append {} }
    }
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  bean.confirmed = { sync.deletable }
  bean.script.append {}  // the wait after the start, which this bean only echoes
  _ = error(BeanSync.Gone.self) { try sync.session(since: a * 1000 - 1000, steps: "") }
  check(bean.logs.filter { $0.0 == "bean_piece" }.count, 1, "said once")
  check(bean.transfers.count, 2)
  check(bean.transfers[1][1] <= 60, true, "60..89 asked for again")
  var seen: [Int64] = []
  for (start, ps) in pieces {
    let seqs = ps.dropFirst(2).map(seqOf)
    check(seqs, Array(seqs[0]...seqs[seqs.count - 1]), "no piece spans a hole")
    check(start, a * 1000 + seqs[0] * Bean.frameMs, "dated by its first unit")
    seen += seqs
  }
  check(seen.sorted(), Array(0..<120), "each unit once")
  check(bean.deleted, [a], "whole on the server: off the bean")
}

/// A link that stays up but slows (the iPhone in the background, 10-28): the status says how far live audio is behind
/// (live_lag_s), and bean_lag is logged once past a minute and once back within 10 s, not for every unit.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = t0 / 1000
  bean.recording = true; bean.open = a; bean.list(a, 0)
  bean.onTransfer = { file, _, _ in
    bean.header(file, 0xFFFF_FFFF)
    bean.units(file, Array(0..<1800), ms: 60)  // a third of real time: 36 s of audio in 108 s, 72 s behind
    bean.units(file, Array(1800..<6000), ms: 5)  // then four times: 9 s behind at the end
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.reports.first!["live_lag_s"] == nil, true, "not live yet when connected")
  let lags = bean.reports.compactMap { $0["live_lag_s"] as? Int64 }
  check(lags.count, 2, "a status a minute")
  let rates = bean.reports.compactMap { $0["link_units_s"] as? Double }
  check(rates.count, 2, "the link's rate with each status during the transfer")
  check((15.0...18.0).contains(rates[0]), true, "the first minute at a third of real time: \(rates[0])")
  check((50.0...56.0).contains(rates[1]), true, "the next one's own units, not since the start: \(rates[1])")
  let st = bean.reports.first { $0["link_units_s"] != nil }!
  check([st["xfer_live"] as? Bool, st["xfer_realtime"] as? Bool, st["watched"] as? Bool, st["foreground"] as? Bool, st["locked"] as? Bool],
        [true, false, false, false, true], "what is read, the page and the phone's side with it")
  check(st["ble_notes_s"] as? Double, 33.0, "the link's notifications with it")
  // CI does not compile BeanLink.swift: the fake's keys must be the ones it returns, or a typo there passes unseen
  let link = try! String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Runner/BeanLink.swift"), encoding: .utf8)
  for k in Array(bean.phoneState().keys) + Array(bean.notifications().keys) { check(link.contains("\"\(k)\":"), true, "BeanLink.swift returns \(k)") }
  let behind = st["live_behind_s"] as! Int64
  check((38...42).contains(behind), true, "how far from the bean, as live_lag_s: \(behind)")
  check((38...42).contains(lags[0]), true, "two thirds of the first minute behind: \(lags[0])")
  check((33...39).contains(lags[1]), true, "catching up, 12 s in: \(lags[1])")
  check(bean.logs.filter { $0.0 == "bean_lag" }.map { $0.1.contains("追上了") }, [false, true])
  let lag = zip(bean.logs, bean.logFields).first { $0.0.0 == "bean_lag" }!.1
  check((15.0...18.0).contains(lag["units_s"] as! Double), true, "units a second so far: \(lag["units_s"]!)")
  check(lag.keys.contains("bean_case_charging"), true, "the bean's side with it")
  check(bean.logs.contains { $0.0 == "bean_stall" }, false)
}

/// A live transfer from a unit behind (recording for 2 min, nothing of it here yet) starts behind by what it fills:
/// no live_lag_s nor bean_lag until it has caught up, then as above; units that keep coming as recorded 2.5 s after
/// their seq says date the file anew (reanchor()), so the lag is gone a minute on.
do {
  let dir = tmp()
  let bean = FakeBean(t0 + 120_000)
  let a = t0 / 1000
  bean.recording = true; bean.open = a; bean.list(a, 0)
  bean.onTransfer = { file, _, _ in
    bean.header(file, 0xFFFF_FFFF)
    bean.units(file, Array(0..<450), ms: 60)  // slow at first: 147 s behind after 27 s (no slower for a minute: slow())
    bean.units(file, Array(450..<14000), ms: 10)  // twice real time: caught up (2.5 s) 135.5 s on
    bean.units(file, Array(14000..<18000))  // then live for 80 s
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers, [[a, 0, 0]])
  check(bean.reports.dropFirst().map { $0["live_lag_s"] as? Int64 }, [nil, nil, 2, 0], "filling the tail at the first two, caught up, then dated anew")
  let behinds = bean.reports.dropFirst().map { $0["live_behind_s"] as? Int64 ?? -1 }
  check(behinds[0] > 100 && behinds[1] > 30 && behinds[2] <= 3, true, "live_behind_s while live_lag_s is not there yet: \(behinds)")
  check(bean.logs.contains { $0.0 == "bean_lag" }, false)
}

/// Wi-Fi fast transfer (#431), the bean not recording, a closed file of 60 s none of it here: over BLE the hotspot of a
/// new name (1A/05), its answer to wifiJoin; over the WebSocket the file from unit 0 (1A/07, no realtime flag) into
/// pieces as over BLE, a tap meanwhile ignored; then back to BLE (Again), whose next session turns the hotspot off (1A/02).
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  var steps: [String?] = []  // the device page's steps (wifiStep), in order
  bean.onJoin = { steps.append(sync.wifiStep?["step"] as? String) }
  bean.onTransfer = { file, from, _ in
    check(bean.onWifi, true, "the backlog over Wi-Fi only")
    steps.append(sync.wifiStep?["step"] as? String)
    bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
    bean.wifiAsk = true  // tapped again meanwhile (11-08): not another one after it
  }
  bean.script = Array(repeating: {}, count: 40)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("都取到了"), true, again.description)
  steps.append(sync.wifiStep?["step"] as? String)
  check(steps, ["join", "transfer", "back"])
  check(sync.wifiStep?["end"] as? String, "all")
  check(sync.wifiStep?["s"] as? Int64, 60, "the minute of audio it got")
  check(bean.joins.count, 1)
  let on = bean.sentOf(0x1A05), ssid = Array(on[1..<(1 + Int(on[0]))]), pw = Array(on[(2 + Int(on[0]))...])
  check(String(decoding: ssid, as: UTF8.self), bean.joins[0].0); check(String(decoding: pw, as: UTF8.self), bean.joins[0].1)
  check(bean.joins[0].2, [1, 0x2B, 0xA8, 0xC0, 0xBB, 1])
  check(bean.onWifi, false, "the hotspot left")
  check(bean.transfers, [[a, 0, 0]])
  let got = queue(chunks).flatMap { packets($0).dropFirst(2) }.map(seqOf)
  check(got == Array(0..<3000), true, "each unit once, in order: \(got.count)")
  check(bean.logs.contains { $0.0 == "bean_wifi_done" }, true)
  check(bean.sent.contains { $0[5] == 0x1A && $0[6] == 0x02 }, false, "off in the next session")
  let n = bean.sent.count
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.sent[n...].map { Int($0[5]) << 8 | Int($0[6]) }.prefix(4), [0x2E01, 0x0101, 0x01A6, 0x1A02])
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["done", "all"], "Bluetooth back: done, how it ended kept")
  check(bean.sent.filter { $0[5] == 0x1A && $0[6] == 0x05 }.count, 1, "the tap during it dropped")
  check(bean.logs.contains { $0.0 == "bean_wifi_ask" }, true)
  check(bean.transfers.count, 1, "all of it here: nothing more over BLE")
}

/// The timeline (SU-722): BLE connections, each hotspot's open and close (the close: the phone left it), the gap from
/// the close before, the round before's end, the phone's heat and low power mode; in /state and, as at the join, for
/// bean_wifi_socket (Bean.Timeline.atJoin); null where not known yet.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  check(json(sync.timeline.fields(bean.t, [:])),
        json(["ble_sessions": 0, "ble_ms": NSNull(), "hotspot_opens": 0, "hotspot_on": false, "hotspot_opened_at": NSNull(), "hotspot_closed_at": NSNull(),
              "hotspot_gap_ms": NSNull(), "hotspot_unclosed": false, "last_read": NSNull(), "last_read_why": NSNull(), "thermal": NSNull(),
              "low_power": NSNull()] as [String: Any]),
        "nothing yet, no phone state: null")
  let hot = sync.timeline.fields(bean.t, ["thermal": "serious", "low_power": true, "call": false])
  check([hot["thermal"] as? String, "\(hot["low_power"]!)"], ["serious", "true"], "the phone's heat and low power mode, as heat() says")
  check(hot["call"] == nil, true, "nothing else of it")
  // opened again with no close seen (1A/02 never answered): no gap, unclosed; closed, opened: a gap again
  var tl = Bean.Timeline()
  tl.opened(1000, 1000); tl.closed(2000, 2000); tl.opened(5000, 5000)
  check([tl.gapMs, tl.unclosed ? 1 : 0], [3000, 0], "closed, opened: the gap")
  tl.opened(9000, 9000)
  check([tl.gapMs == nil, tl.unclosed, tl.fields(9000, [:])["hotspot_unclosed"] as? Bool == true, tl.fields(9000, [:])["hotspot_gap_ms"] is NSNull],
        [true, true, true, true], "opened again with no close seen: no gap, unclosed")
  check(tl.opens, 3)
  tl.closed(10_000, 10_000); tl.opened(12_000, 12_000)
  check([tl.gapMs == 2000, tl.unclosed], [true, false], "closed again: a gap")
  bean.heatNow = ["thermal": "fair", "low_power": false]
  bean.slept = 1_000_000  // monotonicNow() would not do: the gap counts the phone's sleep
  var atJoin: [[String: Any]] = []
  bean.onJoin = { atJoin.append(Bean.Timeline.atJoin) }
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 40)
  let s0 = bean.t
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(atJoin.count, 1)
  check([atJoin[0]["ble_sessions"] as? Int, atJoin[0]["hotspot_opens"] as? Int], [1, 1])
  check([atJoin[0]["hotspot_on"] as? Bool, atJoin[0]["hotspot_gap_ms"] is NSNull, atJoin[0]["last_read"] is NSNull, atJoin[0]["hotspot_closed_at"] is NSNull],
        [true, true, true, true], "the first hotspot: no close before it, no round before it")
  let opened1 = atJoin[0]["hotspot_opened_at"] as! Int64
  check(opened1 >= s0, true)
  check((atJoin[0]["ble_ms"] as! Int64) == opened1 - s0, true, "BLE's session to the open")
  check([atJoin[0]["thermal"] as? String, "\(atJoin[0]["low_power"]!)"], ["fair", "false"], "heat()'s")
  let hotspotLog = bean.logFields[bean.logs.lastIndex { $0.0 == "bean_wifi_hotspot" }!]
  check(json(hotspotLog.filter { atJoin[0][$0.key] != nil }), json(atJoin[0]), "bean_wifi_hotspot: the open's, as at the join")
  check(sync.timeline.infoRaw == nil, true, "the debug server off: no 01/01 kept")
  var f = sync.timeline.fields(bean.t, [:])
  check([f["hotspot_on"] as? Bool, f["last_read"] as? String == "all", f["last_read_why"] as? String == "都取到了"], [false, true, true], "left: closed; the round's end")
  let closed1 = f["hotspot_closed_at"] as! Int64
  check(closed1 >= opened1, true)
  // BLE back 5 s on (1A/02 answered: closed already, kept), two minutes, then another tap whose join fails
  bean.t += 5_000
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(sync.timeline.fields(bean.t, [:])["ble_sessions"] as? Int, 2)
  check(sync.timeline.fields(bean.t, [:])["hotspot_closed_at"] as? Int64, closed1, "closed already: kept")
  bean.t += 120_000; bean.slept += 600_000  // two minutes, ten more asleep
  bean.list((bean.t - 300_000) / 1000, 60_000); bean.wifiAsk = true
  bean.joinFails = [Bean.Fail("join: not on the hotspot after 4 tries", note: "beanWifiNoJoin")]
  bean.script = Array(repeating: {}, count: 40)
  BeanDebug.on = true
  let s2 = bean.t
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(atJoin.count, 2)
  let gap = atJoin[1]["hotspot_gap_ms"] as! Int64, opened2 = atJoin[1]["hotspot_opened_at"] as! Int64
  check(gap, opened2 - closed1 + 600_000, "this open after the close before, its sleep too")
  check(opened2 >= s2, true)
  check([atJoin[1]["ble_sessions"] as? Int, atJoin[1]["hotspot_opens"] as? Int], [3, 2])
  check(atJoin[1]["last_read"] as? String, "all", "at the join: the round before's")
  check(atJoin[1]["hotspot_closed_at"] as? Int64, closed1)
  check([atJoin[1]["hotspot_unclosed"] as? Bool, atJoin[1]["info_raw"] == nil], [false, true], "closed before; the 01/01 raw in no log")
  check(sync.timeline.infoRaw, Bean.hex(bean.info()), "the debug server on: the latest 01/01, raw")
  check(sync.timeline.infoAt.map { $0 >= s2 }, true)
  f = sync.timeline.fields(bean.t, [:])
  check([f["last_read"] as? String, f["hotspot_on"] as? Bool == false ? "closed" : "on"], ["fail", "closed"], "the failed join: fail, left")
  let shown = BeanDebug.snapshot["timeline"] as? [String: Any]
  check(shown.map { Set($0.keys) }, Set(f.keys).union(["info_raw", "info_raw_ms"]), "in /state (as at its last second)")
  check(shown?["info_raw"] as? String, Bean.hex(bean.info()))
  // a tap whose BLE goes before 1A/05's answer: an open, a round with no join (fail); BLE back 5 s on, 1A/02 answered
  // with the phone never on it: that is the close
  let closed2 = f["hotspot_closed_at"] as! Int64
  bean.t += 60_000
  bean.list((bean.t - 300_000) / 1000, 60_000); bean.wifiAsk = true; bean.dropOnWifi = true
  bean.script = Array(repeating: {}, count: 40)
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  bean.dropOnWifi = false
  f = sync.timeline.fields(bean.t, [:])
  check([f["hotspot_opens"] as? Int, f["ble_sessions"] as? Int], [3, 4], "BLE gone at 1A/05: an open")
  check([f["hotspot_on"] as? Bool, f["hotspot_unclosed"] as? Bool], [true, false])
  check(f["hotspot_gap_ms"] as? Int64, (f["hotspot_opened_at"] as! Int64) - closed2, "after the failed join's close")
  check([f["last_read"] as? String, f["last_read_why"] as? String], ["fail", "问热点时蓝牙先断了"], "a round with no join: fail")
  bean.t += 5_000
  let back = bean.t
  bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  f = sync.timeline.fields(bean.t, [:])
  check(f["hotspot_on"] as? Bool, false, "1A/02 answered, the phone never on it: closed")
  check((f["hotspot_closed_at"] as! Int64) >= back, true)
  // to the background while the bean opens it: an open, no join, fail
  let closed3 = f["hotspot_closed_at"] as! Int64
  bean.list((bean.t - 300_000) / 1000, 60_000); bean.wifiAsk = true
  bean.onSend = { cmd in if cmd == 0x1A05 { bean.back = true } }
  bean.script = Array(repeating: {}, count: 40)
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  bean.onSend = { _ in }; bean.back = false
  f = sync.timeline.fields(bean.t, [:])
  check([f["hotspot_opens"] as? Int, atJoin.count], [4, 2], "opened, not joined")
  check(f["hotspot_gap_ms"] as? Int64, (f["hotspot_opened_at"] as! Int64) - closed3)
  check([f["last_read"] as? String, f["last_read_why"] as? String], ["fail", "热点开了，App 已在后台"], "the app gone: fail")
  BeanDebug.reset(); BeanDebug.on = false
  func json(_ o: Any) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self) }
}

/// Over Wi-Fi the widest hole first (11-24): an older file lacking only its first 200 units, a newer one 2500 units from
/// 500. The bean sends to the end of each, so the newer one goes first, from 500, and the older from 0 after it.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000, b = (t0 - 300_000) / 1000
  bean.list(a, 60_000); bean.list(b, 60_000); bean.wifiAsk = true
  try! "{\"\(a)\":{\"a\":\(a * 1000),\"t\":3000,\"r\":0,\"h\":[[200,3000]],\"p\":[]},\"\(b)\":{\"a\":\(b * 1000),\"t\":3000,\"r\":0,\"h\":[[0,500]],\"p\":[]}}"
    .write(to: state, atomically: true, encoding: .utf8)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.onTransfer = { file, from, _ in bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file) }
  bean.script = Array(repeating: {}, count: 40)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("都取到了"), true, again.description)
  check(bean.transfers, [[b, 500, 0], [a, 0, 0]])
  // each file read whole answered (1A/0A 01), the next asked for 600 ms after it (the vendor SDK)
  let cmds = bean.sent.map { Int($0[5]) << 8 | Int($0[6]) }.filter { $0 == 0x1A07 || $0 == 0x1A0A }
  check(cmds, [0x1A07, 0x1A0A, 0x1A07, 0x1A0A])
  let ack = bean.sent.firstIndex { $0[5] == 0x1A && $0[6] == 0x0A }!, next = bean.sent.lastIndex { $0[5] == 0x1A && $0[6] == 0x07 }!
  check(bean.sent[ack], Bean.wifiDone())
  check(bean.sentAt[next] - bean.sentAt[ack] >= BeanSync.wifiDoneMs, true, "\(bean.sentAt[next] - bean.sentAt[ack]) ms between")
  check(bean.sent[next].last, 0x1B)
}

/// A file's 1A/0A with a failure code over Wi-Fi: not answered (the vendor SDK answers only a file read whole).
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1)
    bean.push(0x1A0A, [[2], Bean.le32(0), Bean.le32(file)].flatMap { $0 })
  }
  bean.script = Array(repeating: {}, count: 40)
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.sent.contains { $0[5] == 0x1A && $0[6] == 0x0A }, false, "no answer to a failed file")
}

// the bean's BLE during a fast transfer (BeanLink): logged at once with its reason; nothing off Wi-Fi
check(Bean.wifiBle("disconnect", NSError(domain: "CBErrorDomain", code: 6), step: nil) == nil, true)
if let (text, f) = Bean.wifiBle("disconnect", NSError(domain: "CBErrorDomain", code: 6, userInfo: [NSLocalizedDescriptionKey: "timed out"]), step: "transfer") {
  check(text.contains("蓝牙断开") && text.contains("timed out") && text.contains("transfer"), true, text)
  check([f["event"] as? String, f["step"] as? String, f["domain"] as? String], ["disconnect", "transfer", "CBErrorDomain"])
  check(f["code"] as? Int, 6)
} else { check(false, true, "a disconnect on Wi-Fi logged") }
check(Bean.wifiBle("discover", nil, step: "join")?.1["event"] as? String, "discover")
check(Bean.wifiBle("connect", nil, step: "socket")?.0.contains("又连上"), true)

/// Over Wi-Fi holes wider the later in the file (#426 review): each read to its end brings the widest, none is a try, so
/// all of them come over Wi-Fi, none left to BLE.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  try! "{\"\(a)\":{\"a\":\(a * 1000),\"t\":3000,\"r\":0,\"h\":[[100,200],[400,500],[800,900],[1300,1400]],\"p\":[]}}"
    .write(to: state, atomically: true, encoding: .utf8)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.onTransfer = { file, from, _ in bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file) }
  bean.script = Array(repeating: {}, count: 40)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("都取到了"), true, again.description)
  check(bean.transfers, [[a, 1400, 0], [a, 900, 0], [a, 500, 0], [a, 200, 0], [a, 0, 0]])
  check(bean.logs.contains { $0.1.contains("仍不全") }, false, "no read a try")
}

/// A file of unknown length over Wi-Fi from its widest hole, after a unit the phone has (backlog()), and nothing after
/// it (code 3, #426 review): as long as that unit and the ones before, not one short.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 1000 * Bean.frameMs); bean.wifiAsk = true
  try! "{\"\(a)\":{\"a\":\(a * 1000),\"t\":-1,\"r\":0,\"h\":[[0,100],[200,300]],\"p\":[]}}".write(to: state, atomically: true, encoding: .utf8)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: dir.appendingPathComponent("chunks"), io: bean)
  var total: Int64 = 0
  bean.onTransfer = { file, from, _ in
    if from == 299 { return bean.header(file, 300 * Int64(Bean.unit), code: 3) }
    total = sync.files[a]!.total
    bean.header(file, 300 * Int64(Bean.unit)); bean.units(file, Array(from..<300), last: 299, ms: 1); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 40)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("都取到了"), true, again.description)
  check(bean.transfers, [[a, 299, 0], [a, 100, 0]])
  check(total, 300, "its length after code 3")
}

/// BLE not back for `wifiWaitMs` while a fast transfer waits for it (#422 review N1): at back, reopen or asked the step
/// ends (back: how it ended kept), the page says why, a device_log line; the next session an ordinary one, the hotspot
/// off (1A/02) and no new one.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  bean.script = Array(repeating: {}, count: 40)
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(sync.wifiStep?["step"] as? String, "back")
  func waited(_ ms: Int64) { sync.wifiWait(); bean.t += ms; sync.wifiWait() }
  waited(BeanSync.wifiWaitMs - 1)
  check(sync.wifiStep?["step"] as? String, "back", "not yet")
  bean.t += 1; sync.wifiWait()
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["done", "all"], "over, what it got kept")
  check(sync.wifiNote?["code"] as? String, "beanWifiNoBle")
  check(bean.logs.last?.0, "bean_wifi_fail"); check(bean.logFields.last?["at"] as? String, "back")
  check(sync.sync["phase"] as? String == "wifi", false, "the page's fast transfer over")
  var n = bean.sent.count
  bean.script = Array(repeating: {}, count: 10)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.sent[n...].contains { $0[5] == 0x1A && $0[6] == 0x02 }, true, "back at last: the hotspot off")
  // reopen: a late join, then BLE not back for the new hotspot
  bean.list(a + 100, 60_000); bean.wifiAsk = true
  bean.joinFails = [Bean.Fail("join: answered 77 s after the hotspot opened", note: "beanWifiJoinLate")]
  bean.script = Array(repeating: {}, count: 60)
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(sync.wifiStep?["step"] as? String, "reopen")
  waited(BeanSync.wifiWaitMs)
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["done", "fail"])
  check(sync.wifiNote?["code"] as? String, "beanWifiNoBle")
  n = bean.sent.count
  bean.script = Array(repeating: {}, count: 10)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.sent[n...].contains { $0[5] == 0x1A && $0[6] == 0x02 }, true, "the hotspot off")
  check(bean.sent[n...].contains { $0[5] == 0x1A && $0[6] == 0x05 }, false, "no new hotspot")
  // asked with the bean away: the tap dropped
  sync.wifiStep = ["step": "asked"]; bean.wifiAsk = true
  waited(BeanSync.wifiWaitMs)
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String, "\(sync.wifiStep?["s"] ?? "-")"], ["done", "fail", "-"])
  check(bean.wifiAsk, false, "not asked for once it is back")
  // a session in between: the wait starts anew (a second reopen is not timed from the first)
  sync.wifiStep = ["step": "reopen"]; sync.wifiWait(); bean.t += BeanSync.wifiWaitMs
  bean.script = Array(repeating: {}, count: 10)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  sync.wifiStep = ["step": "reopen"]; sync.wifiWait()
  check(sync.wifiStep?["step"] as? String, "reopen")
  // back after a failure (#423 review L2): its note kept under the timeout's, what to do about it not lost
  bean.list(a + 200, 60_000); bean.wifiAsk = true
  bean.joinFails = [Bean.Fail("socket: no answer in 15 s", note: "beanWifiNoSocket")]
  bean.script = Array(repeating: {}, count: 40)
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["back", "fail"])
  waited(BeanSync.wifiWaitMs)
  check(sync.wifiNote?["code"] as? String, "beanWifiNoBle")
  check((sync.wifiNote?["before"] as? [String: Any])?["code"] as? String, "beanWifiNoSocket", "the failure kept")
  // asked: the note before is the last tap's, not kept
  sync.wifiStep = ["step": "asked"]; waited(BeanSync.wifiWaitMs)
  check(sync.wifiNote?["before"] == nil, true, "asked: nothing of the last tap's")
}

/// BLE gone as the fast transfer lists a file just closed, before the hotspot (#405 review): the device page's step ends
/// with why, not stuck at asked (its button off, read every 0.05 s); no hotspot asked for.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  let b = t0 / 1000  // its 100 units come as recorded: caught up when the button stops it
  bean.recording = true; bean.open = b; bean.list(b, 0)
  bean.onTransfer = { file, _, _ in  // live, until the button stops it: the file just closed, its length unknown yet
    bean.header(file, 0xFFFF_FFFF); bean.units(file, Array(0...99))
    bean.push(0x1882, [0]); bean.complete(file)
    bean.recording = false; bean.open = 0; bean.list(file, 100 * Bean.frameMs)
    bean.onSend = { cmd in if cmd == 0x0101 { bean.wifiAsk = true; bean.dropOnList = true } }  // tapped as it asks the info
  }
  bean.script = Array(repeating: {}, count: 10)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.dropOnList, true, "the info that says it came")
  check(bean.sent.contains { $0[5] == 0x1A && $0[6] == 0x05 }, false)
  check(sync.wifiNote?["code"] as? String, "beanWifiGone")
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["done", "fail"])
}

/// The same, the list unanswered (1A/0E timing out, SU-666 review): any error there ends the fast transfer, the step
/// done and the screen let go, not held while the page waits.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  let b = t0 / 1000
  bean.recording = true; bean.open = b; bean.list(b, 0)
  bean.onTransfer = { file, _, _ in
    bean.header(file, 0xFFFF_FFFF); bean.units(file, Array(0...99))
    bean.push(0x1882, [0]); bean.complete(file)
    bean.recording = false; bean.open = 0; bean.list(file, 100 * Bean.frameMs)
    bean.onSend = { cmd in
      if cmd == 0x0101 { bean.wifiAsk = true; bean.silentList = true; sync.wifiStep = ["step": "asked"]; check(Awake.on, true, "held from the tap") }
    }
  }
  bean.script = Array(repeating: {}, count: 40)
  do { try sync.session(since: t0 - 3_600_000, steps: "") } catch {}
  check(bean.silentList, true, "the tap came")
  check(bean.sent.contains { $0[5] == 0x1A && $0[6] == 0x05 }, false, "no hotspot")
  check(sync.wifiNote?["code"] as? String, "beanWifiFailed")
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["done", "fail"])
  check(Awake.on, false, "the screen let go")
}

/// The bean answering no 1A/07 over Wi-Fi, tapped four times (#262 review P2-1): those misses are Wi-Fi's, not the
/// file's BLE tries, so BLE still reads all of it after.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiIgnore = [a: 1000]
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  for _ in 0..<4 {
    bean.wifiAsk = true; bean.script = Array(repeating: {}, count: 60)
    let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    check(again.description.contains("豆子没回音"), true, again.description)
    check(sync.wifiNote?["code"] as? String, "beanWifiNoAnswer")
    check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["back", "fail"])
    check([sync.sync["phase"] as? String, "\(sync.sync["owed_s"]!)"], ["wifi", "60"], "on the way back: what it lacked kept, not 已同步")
  }
  check(bean.joins.count, 4)
  check([bean.transfers.count, bean.reconnected], [24, 12], "an ask, three new sockets (SU-758), two asks again: a tap, all over Wi-Fi")
  check(bean.logs.last { $0.0 == "bean_xfer" }?.1.contains("同热点重连已用 3 次"), true)
  bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers.last!, [a, 0, 0], "then over BLE from unit 0")
  let got = queue(chunks).flatMap { packets($0).dropFirst(2) }.map(seqOf)
  check(got == Array(0..<3000), true, "BLE read it all after: \(got.count)")
}

/// A closed file BLE cannot get whole, refused (code 2), ended short (0) or not on the bean (1): given up after its
/// tries of the day (code 1: at once), and said so (refused or not there, before #262's reviews it was not), the summary
/// 取不到 meanwhile, not 已同步 (11-19); the next day it is asked for again.
for (code, asks) in [(UInt8(2), BeanSync.dayTries), (0, BeanSync.dayTries), (1, 1)] {
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000)
  bean.onTransfer = { file, _, _ in bean.header(file, 3000 * Int64(Bean.unit), code: code); if code == 0 { bean.complete(file) } }
  bean.script = Array(repeating: {}, count: 20)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  var said: [String: Any] = [:]
  bean.script.append { said = sync.sync }
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers.count, asks, "code \(code)")
  check(said["phase"] as? String, "stuck", "code \(code)")
  check(said["stuck_s"] as? Int64, 60, "code \(code)")
  check(bean.logs.filter { $0.1.contains("取不到，明天再试") }.count, 1, "code \(code)")
  bean.t += 86_400_000
  bean.script = Array(repeating: {}, count: 20)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers.count, 2 * asks, "code \(code): the next day")
}

/// A file deleted here that the bean lists again (12-09: its header answered, never a unit; the backlog held at 0 KB on it
/// for 7 h, the fast transfer and unbinding with it): not read, not counted, deleted once more an app run; bean_list says it.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json"), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  try "{\"\(a)\":{\"a\":\(a * 1000),\"t\":3000,\"h\":[[0,3000]]}}".write(to: state, atomically: true, encoding: .utf8)
  bean.list(a, 60_000)
  bean.onTransfer = { file, _, _ in bean.header(file, 3000 * Int64(Bean.unit)) }  // a header, never a unit
  var sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  bean.confirmed = { sync.deletable }
  func run(_ steps: Int = 40) { bean.script = Array(repeating: {}, count: steps); _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") } }
  run(10)
  check(bean.deleted, [a], "whole on the server: deleted")
  var said: [String: Any] = [:]
  for _ in 0..<2 {
    bean.list(a, 60_000)  // listed again, the bean confirming each delete
    run(); bean.script = [{ said = sync.sync }]; _ = try? sync.session(since: t0 - 3_600_000, steps: "")
  }
  check(bean.transfers, [], "never read")
  check(bean.deleted, [a, a], "deleted once more, once a run")
  check(said["phase"] as? String, "synced", "nothing lacking")
  check(bean.logs.contains { $0.0 == "bean_list" && $0.1.contains("\(a) 60 s（删过又列出）") }, true)
  check(bean.logs.filter { $0.0 == "bean_list" }.count, 3, "said when the listing changed only")
  bean.list(a, 60_000)
  sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)  // the app restarted: kept in the state file
  run()
  check(bean.transfers, [], "never read after a restart")
  check(bean.deleted, [a, a, a], "deleted once more in the new run")
}

/// keep_files (SU-722): while it is on, prune() sends no delete at all, each file it leaves said once; /bean/delete still
/// deletes; off again, prune() deletes as before (nothing about the files left was noted).
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json"), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000, b = (t0 - 500_000) / 1000
  try "{\"\(a)\":{\"a\":\(a * 1000),\"t\":3000,\"h\":[[0,3000]]},\"\(b)\":{\"a\":\(b * 1000),\"t\":3000,\"h\":[[0,3000]]}}"
    .write(to: state, atomically: true, encoding: .utf8)
  bean.list(a, 60_000); bean.list(b, 60_000)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  bean.confirmed = { sync.deletable }
  func run(_ steps: Int = 30) { bean.script = Array(repeating: {}, count: steps); _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") } }
  BeanDebug.reset()
  _ = BeanDebug.set(["keep_files": true])
  run(); run()
  check(bean.sent.contains { $0[5] == 0x1A && $0[6] == 0x10 }, false, "keep_files: no delete sent")
  check(bean.logs.filter { $0.0 == "bean_delete" }.map(\.1), ["keep_files 开着，豆子上的文件 \(a) 没删", "keep_files 开着，豆子上的文件 \(b) 没删"],
        "each file said once over two connections")
  check(bean.transfers, [], "whole on the server: not read either")
  BeanDebug.ask(["do": "delete", "file": a])
  run(10)
  check(bean.deleted, [a], "/bean/delete deletes with keep_files on")
  _ = BeanDebug.set(["keep_files": false])
  run(10)
  check(bean.deleted, [a, b], "off: prune() deletes again")
  check(bean.logs.last { $0.0 == "bean_delete" }?.1.hasPrefix("豆子上的文件 \(b) 删了"), true)
  BeanDebug.reset()
  check(BeanDebug.keepFiles, false)
}

/// keep_files on and the interface closed (reset()) while it is (SU-732's gap): off, and the next prune() deletes.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json"), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  try "{\"\(a)\":{\"a\":\(a * 1000),\"t\":3000,\"h\":[[0,3000]]}}".write(to: state, atomically: true, encoding: .utf8)
  bean.list(a, 60_000)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  bean.confirmed = { sync.deletable }
  _ = BeanDebug.set(["keep_files": true])
  BeanDebug.reset()
  check(BeanDebug.keepFiles, false, "the reset: keep_files off")
  bean.script = Array(repeating: {}, count: 10)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.deleted, [a], "and the next prune() deletes")
}

/// A closed file the bean gives no unit of (its header, then none in 30 s; or code 4 on and on: 20 a read, then a new
/// connection), never deleted here: after `tries` such reads the server's spans say. They lack 1.4 s of it (the server's
/// own gap, within marginUnits): had, deleted once, not read again, the next file read. They lack 5 s, 10 s, all of it, or
/// no coverage came: a day's wait, the summary 读不出来 (stuck), nothing deleted, the next file read, and the day after it
/// is asked for again.
for (gap, how, had) in [(Int64(1400), "silent", true), (5000, "silent", false), (10000, "silent", false), (-1, "silent", false),
                        (-2, "silent", false), (1400, "busy", true), (-1, "busy", false)] {
  let dir = tmp()
  let bean = FakeBean(t0)
  let n: Int64 = 3000, g = (t0 - 900_000) / 1000, b = (t0 - 600_000) / 1000
  bean.list(g, n * 20); bean.list(b, n * 20)
  // gap: ms the server lacks after the file's first 30 s; -1: none of it; -2: no coverage at all (offline)
  bean.cover = { _, _ in gap == -2 ? nil : (t0 - 3_600_000, gap < 0 ? [] : [(g * 1000, g * 1000 + 30_000), (g * 1000 + 30_000 + gap, g * 1000 + n * 20 + 60_000)]) }
  bean.onTransfer = { file, from, _ in
    if file == b { bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1, ms: 1); bean.complete(file) }
    else if how == "busy" { bean.header(file, 0, code: 4) } else { bean.header(file, n * Int64(Bean.unit)) }
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.confirmed = { sync.deletable }
  var said: [String: Any] = [:]
  for _ in 0..<6 { bean.script = Array(repeating: {}, count: 100) + [{ said = sync.sync }]; _ = try? sync.session(since: t0 - 3_600_000, steps: "") }
  let what = "\(gap) \(how)", s = gap < 0 ? 60 : gap / 1000
  check(bean.transfers.filter { $0[0] == g }.count, how == "busy" ? 60 : BeanSync.tries, what)
  check(bean.transfers.last?[0], b, "\(what): the next file read after it")
  check(bean.deleted, had ? [g] : [], "\(what): b's pieces still queued here")
  check(bean.logs.contains { $0.1.contains("补传文件 \(g) 连着 3 次没读出单元，" + (had ? "服务端都有（只缺 1 s）" : "服务端还缺 \(s) s：豆子上这个文件读不出来")) }, true, what)
  check(said["phase"] as? String, had ? "synced" : "stuck", what)
  check((said["stuck_s"] as? Int64 ?? -1) > 0, !had, what)
  let asked = bean.transfers.count
  bean.t += 86_400_000
  bean.script = Array(repeating: {}, count: 5)
  _ = try? sync.session(since: t0 - 3_600_000, steps: "")
  check(bean.transfers.count > asked, !had, "\(what): asked again the next day only while the server lacks it")
}

/// The empty reads are kept in the state file: killed after two, the third after the relaunch gives the file its day's wait.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json"), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let g = (t0 - 900_000) / 1000
  bean.list(g, 60_000)
  bean.onTransfer = { file, _, _ in bean.header(file, 3000 * Int64(Bean.unit)) }
  var sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  for _ in 0..<2 { bean.script = Array(repeating: {}, count: 40); _ = try? sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers.count, 2)
  sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  for _ in 0..<3 { bean.script = Array(repeating: {}, count: 40); _ = try? sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers.count, 3, "the third read the last before the wait")
  check(bean.logs.contains { $0.1.contains("补传文件 \(g) 连着 3 次没读出单元") }, true)
}

/// An id deleted here listed longer or shorter than it was, none of it on the server: the bean's clock gave a new file
/// that id; read as any other, not deleted.
for n: Int64 in [6000, 1500] {
  let dir = tmp(), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  try "[[\(a),60000]]".write(to: dir.appendingPathComponent("state.gone.json"), atomically: true, encoding: .utf8)
  bean.list(a, n * 20)
  bean.cover = { _, _ in (t0 - 3_600_000, []) }
  bean.onTransfer = { file, from, _ in bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1, ms: 1); bean.complete(file) }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.confirmed = { sync.deletable }
  bean.script = Array(repeating: {}, count: 20)
  _ = try? sync.session(since: t0 - 3_600_000, steps: "")
  check(bean.transfers, [[a, 0, 0]], "\(n): read")
  check(bean.deleted, [], "\(n): not deleted, its pieces not up yet")
  check(sync.files[a].map { sync.gap($0) == nil } ?? false, true, "\(n): all of it here")
  check(bean.logs.contains { $0.0 == "bean_reuse" && $0.1.contains("当时 60 s") && $0.1.contains("现在列出 \(n / 50) s") }, true, "\(n)")
}

/// A gone file that cannot be read: said, and started anew (as Android).
do {
  let dir = tmp(), bean = FakeBean(t0)
  try "{".write(to: dir.appendingPathComponent("state.gone.json"), atomically: true, encoding: .utf8)
  _ = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  check(bean.logs.contains { $0.0 == "bean_state" && $0.1.contains("删过的录音豆文件记录读不了") }, true)
}

/// A fast transfer's code 4s (the bean busy over Wi-Fi) are not the next BLE read's: 19 of its own there and then the
/// file, in the same connection (no new one for 20).
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let g = (t0 - 600_000) / 1000, n: Int64 = 3000
  bean.list(g, n * 20); bean.wifiAsk = true
  var ble = 0
  bean.onTransfer = { file, from, _ in
    if bean.onWifi { bean.header(file, 0, code: 4); return }
    ble += 1
    if ble < 20 { bean.header(file, 0, code: 4) } else { bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1, ms: 1); bean.complete(file) }
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.script = Array(repeating: {}, count: 200)
  let wifi = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(wifi.description.contains("一直忙"), true, wifi.description)
  bean.script = Array(repeating: {}, count: 100)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(ble, 20)
  check(sync.files[g].map { sync.gap($0) == nil } ?? false, true, "read whole after its own 19")
}

/// Retry 1A/02 after a drop without restarting the bean.
for drops in [1, BeanSync.tries] {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000, b = (t0 - 300_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 40)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  let starts = bean.starts
  bean.dropOnWifiOff = drops
  for _ in 0..<drops {
    let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    check(again.description.contains("1A/02"), true, again.description)
  }
  bean.list(b, 60_000)  // a new file: BLE reads it, not held up by 1A/02
  bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.sent.filter { $0[5] == 0x1A && $0[6] == 0x02 }.count, drops == 1 ? 2 : drops, "1A/02 again after BLE went, \(drops) drops")
  check(bean.logs.contains { $0.0 == "bean_wifi_off" && $0.1.contains("不再发") }, drops == BeanSync.tries)
  check(bean.starts, starts, "BLE returns without a start")
  check(bean.transfers.last!, [b, 0, 0], "then BLE as before")
}

/// Over Wi-Fi units came, then none, and none for the rest of that hotspot whatever is asked (11-23: the phone still on it,
/// the same socket's ask unanswered): 10 s on, the hotspot off (1A/02) and a
/// new one asked for (1A/05, a new name) in the next session, where the rest comes over Wi-Fi. The screen kept on
/// (Awake) from the tap to done, the new hotspot's wait included, then left to the microphone's hold.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  bean.onTransfer = { file, from, _ in
    if bean.onWifi && bean.joins.count == 1 && from > 0 { return }  // the first hotspot: silent since it stopped
    bean.header(file, 3000 * Int64(Bean.unit))
    if bean.joins.count == 1 { bean.units(file, Array(from..<2000), ms: 1) } else { bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file) }
  }
  bean.script = Array(repeating: {}, count: 60)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  var steps: [String] = []  // the device page's steps (wifiStep) and their hotspot anew, in order
  var awake: [Bool] = []  // Awake.on at each step
  func step() { steps.append("\(sync.wifiStep?["step"] as? String ?? "nil")/\(sync.wifiStep?["reopen"] as? Int ?? -1)"); awake.append(Awake.on) }
  Awake.hold("bean", false)  // whatever a check before left
  sync.wifiStep = ["step": "asked"]  // the tap (Recorder)
  check(Awake.on, true, "the screen on from the tap")
  bean.onJoin = step
  bean.onSend = { cmd in if cmd == 0x1A02 || cmd == 0x1A05 { step() } }
  let stop = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(stop.description.contains("10 s 没收到单元"), true, stop.description)
  step()
  let stall = bean.logFields[bean.logs.firstIndex { $0.0 == "bean_wifi_stall" }!]
  check(stall["seq"] as? Int64, 1999, "where it stopped")
  check(stall["reopen"] as? Bool, true, "a new hotspot next")
  // SU-758: by default three new sockets on the same hotspot first, none bringing a unit, then the new hotspot
  check(bean.transfers, [[a, 0, 0]] + Array(repeating: [a, 2000, 0], count: 3), "nothing asked again on that socket, three new ones")
  check([bean.reconnected, bean.joins.count], [3, 1])
  check(stall["reconnects"] as? Int, 3); check(bean.logs.first { $0.0 == "bean_wifi_stall" }!.1.contains("同热点重连已用 3 次"), true)
  // the first ask answered; the new sockets' not at all (this bean is silent there): the header did not come
  check(bean.logs.indices.filter { bean.logs[$0].0 == "bean_wifi_reconnect" }.map { bean.logFields[$0]["head"] as? Bool }, [true, false, false])
  check(stall["head"] as? Bool, false)
  check(bean.logs.contains { $0.0 == "bean_wifi_resumed" }, false, "none brought a unit")
  bean.script = Array(repeating: {}, count: 60)
  let n = bean.sent.count
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("都取到了"), true, again.description)
  let cmds = bean.sent[n...].map { Int($0[5]) << 8 | Int($0[6]) }
  check(cmds.firstIndex(of: 0x1A02)! < cmds.firstIndex(of: 0x1A05)!, true, "the old hotspot off before the new one")
  check(bean.joins.count, 2); check(bean.joins[0].0 != bean.joins[1].0, true, "a new name")
  check(bean.logFields.last { $0["reason"] != nil && $0["reopens"] != nil }?["reason"] as? String, "reopen")
  check(bean.transfers, [[a, 0, 0]] + Array(repeating: [a, 2000, 0], count: 4), "the rest from where it stopped, over the new hotspot")
  check(sync.wifiNote == nil, true, "units came: no failure for the page")
  let got = queue(chunks).flatMap { packets($0).dropFirst(2) }.map(seqOf)
  check(got == Array(0..<3000), true, "each unit once: \(got.count)")
  step()
  // #405 on #406: from the stop to the new hotspot not done (the page goes on, its buttons off), each step its reopen
  check(steps, ["hotspot/0", "join/0", "reopen/1", "reopen/1", "hotspot/1", "join/1", "back/1"])
  check(sync.wifiStep?["end"] as? String, "all")
  check(sync.wifiStep?["s"] as? Int64, 60, "both hotspots' minute of audio")
  let took = zip(bean.logs, bean.logFields).filter { $0.0.0 == "bean_wifi_done" }.compactMap { $0.1["ms"] as? Int64 }
  check(took.count, 2); check(sync.wifiStep?["ms"] as? Int64, took.reduce(0, +), "both hotspots' time")
  bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["done", "all"], "Bluetooth back")
  check(awake, steps.map { !$0.hasPrefix("done/") }, "the screen on till done, the new hotspot's wait too: \(steps)")
  check(Awake.on, false, "the screen left to iOS once done")
  Awake.hold("mic", true)  // the microphone recording: a fast transfer ending does not turn its screen off
  sync.wifiStep = ["step": "asked"]; sync.wifiStep = ["step": "done", "end": "none"]
  check(Awake.on, true, "the microphone's hold kept")
  Awake.hold("mic", false)
  check(Awake.on, false)
}

/// BeanWifi.open()'s tries iOS said joined, the phone not on the hotspot, as they came (apply ms, ms from the hotspot up
/// to iOS's answer): iOS answering at once, asking nothing (11-11 16:36, 16:38) ends it; 加入 tapped at 72 s (11-23 22:29) gives up on the
/// hotspot; 加入 in time and the tries failing anyway (11-11 14:10, tries 3-4 past 30 s by the waits) go on to all 4.
check([(0, 15, 5_015), (0, 8, 5_008)].map { Bean.joinMissed($0.0, applied: $0.1, answered: $0.2) }, ["beanWifiNoAsk", "beanWifiNoAsk"])
check(Bean.joinMissed(0, applied: 72_157, answered: 77_167), "beanWifiJoinLate")
check([(0, 5_769, 10_778), (1, 5_067, 27_956), (2, 4_157, 46_225), (3, 3_169, 67_505)].map {
  Bean.joinMissed($0.0, applied: $0.1, answered: $0.2) }, [String?](repeating: nil, count: 4), "11-11 14:10: the 4 tries, beanWifiNoJoin")

/// 加入 tapped late (BeanWifi.open(): beanWifiJoinLate): a new hotspot, of a new name (the bean opens none of a repeated
/// one), the rest over it, the page told nothing meanwhile; `tries` such, then BLE and the page says why. iOS asking
/// nothing (beanWifiNoAsk) or tries all failed in time (beanWifiNoJoin): no new hotspot, the page says why.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
  }
  let late = Bean.Fail("join: answered 77 s after the hotspot opened", note: "beanWifiJoinLate")
  bean.joinFails = [late]
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  bean.script = Array(repeating: {}, count: 60)
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(sync.wifiStep?["step"] as? String, "reopen", "not over: a new hotspot next")
  check(sync.wifiNote == nil, true, "reopening: no failure for the page yet")
  check(bean.transfers.count, 0)
  bean.script = Array(repeating: {}, count: 60)
  let n = bean.sent.count
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("都取到了"), true, again.description)
  let cmds = bean.sent[n...].map { Int($0[5]) << 8 | Int($0[6]) }
  check(cmds.firstIndex(of: 0x1A02)! < cmds.firstIndex(of: 0x1A05)!, true, "the old hotspot off before the new one")
  check(bean.joins.count, 2); check(bean.joins[0].0 != bean.joins[1].0, true, "a new name")
  check(sync.wifiNote == nil, true, "joined after all: no failure for the page")
  check(sync.wifiStep?["end"] as? String, "all")
  // late on every hotspot: `tries` new ones, the page told nothing till the last
  bean.list(a + 100, 60_000); bean.wifiAsk = true
  bean.joinFails = Array(repeating: late, count: 1 + BeanSync.tries)
  for i in 0...BeanSync.tries {
    bean.script = Array(repeating: {}, count: 60)
    _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    if i < BeanSync.tries { check(sync.wifiNote == nil, true, "reopen \(i + 1): no failure for the page yet") }
  }
  check(bean.joins.count, 3 + BeanSync.tries, "the tap's hotspot and `tries` new ones")
  check(Set(bean.joins.map { $0.0 }).count, bean.joins.count, "a new name each")
  check(sync.wifiNote?["code"] as? String, "beanWifiJoinLate")
  check(sync.wifiStep?["end"] as? String, "fail")
  for code in ["beanWifiNoAsk", "beanWifiNoJoin"] {
    bean.list(a + 200, 60_000); bean.wifiAsk = true
    bean.joinFails = [Bean.Fail("join: \(code)", note: code)]
    let joins = bean.joins.count
    bean.script = Array(repeating: {}, count: 60)
    _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    check(bean.joins.count, joins + 1, code)
    check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["back", "fail"], "\(code): no new hotspot")
    check(sync.wifiNote?["code"] as? String, code)
  }
}

/// SU-758: by default an ordinary fast transfer (not the debug interface's) whose units stop for 3 s closes its socket
/// and opens a new one on the same hotspot, from the next unit, and reads on to the end there: no new hotspot. With no
/// unit yet (the bean silent right at the ask), 8 s after the ask, from where it asked. reconnect_s 0: as before, the
/// stall after stall_s and a new hotspot.
do {
  func run(_ flags: [String: Any]?, stopAt: Int64?) -> (FakeBean, BeanSync, String, [Int64], Int64) {
    let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
    let bean = FakeBean(t0)
    let a = (t0 - 600_000) / 1000
    bean.list(a, 60_000); bean.wifiAsk = true
    bean.onTransfer = { file, from, _ in
      bean.header(file, 3000 * Int64(Bean.unit))
      if bean.onWifi && bean.reconnected == 0 && bean.joins.count == 1 {  // the first socket: stops at stopAt (nil: no unit)
        if let stopAt { bean.units(file, Array(from..<stopAt), ms: 1) }
        return
      }
      bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
    }
    BeanDebug.reset()
    if let flags { _ = BeanDebug.set(flags) }
    bean.script = Array(repeating: {}, count: 60)
    let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
    let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    return (bean, sync, again.description, queue(chunks).flatMap { packets($0).dropFirst(2) }.map(seqOf), a)
  }
  BeanDebug.reset()
  check(BeanDebug.flags["reconnect_s"] as? Int64, 3, "the default"); check(BeanDebug.flags["reconnects"] as? Int, 3)

  // units stop at 1200: a new socket 3 s on, from 1200, read to the end over the same hotspot
  var (bean, sync, why, got, a) = run(nil, stopAt: 1200)
  check(why.contains("都取到了"), true, why)
  check([bean.reconnected, bean.joins.count], [1, 1], "a new socket, the same hotspot")
  check(bean.transfers, [[a, 0, 0], [a, 1200, 0]])
  check(got == Array(0..<3000), true, "each unit once: \(got.count)")
  check(sync.wifiStep?["end"] as? String, "all")
  var f = bean.logFields[bean.logs.firstIndex { $0.0 == "bean_wifi_reconnect" }!]
  check(f["reconnect"] as? Int, 1); check([f["seq"] as? Int64, f["from"] as? Int64], [1199, 1200])
  check([f["ok"] as? Bool, (f["waited_ms"] as? Int64).map { (3001...4000).contains($0) }], [true, true], "over 3 s: \(f)")
  check(f["ms"] is Int64, true, "how long the new socket took")
  f = bean.logFields[bean.logs.firstIndex { $0.0 == "bean_wifi_resumed" }!]
  check(f["reconnect"] as? Int, 1); check(f["seq"] as? Int64, 1200, "the new socket brought units: its first")
  check(f["ms"] is Int64, true)
  check(bean.logs.filter { $0.0 == "bean_wifi_resumed" }.count, 1, "once a new socket")
  check(bean.logs.contains { $0.0 == "bean_wifi_stall" }, false)

  // no unit at all on the first socket (its header only): a new socket 8 s after the ask, not 3, from unit 0
  (bean, sync, why, got, a) = run(nil, stopAt: nil)
  check(why.contains("都取到了"), true, why)
  check([bean.reconnected, bean.joins.count], [1, 1])
  check(bean.transfers, [[a, 0, 0], [a, 0, 0]], "from where it asked")
  check(got == Array(0..<3000), true, "each unit once: \(got.count)")
  f = bean.logFields[bean.logs.firstIndex { $0.0 == "bean_wifi_reconnect" }!]
  check([f["seq"] as? Int64, f["from"] as? Int64], [-1, 0])
  check((f["waited_ms"] as? Int64).map { (8001...9000).contains($0) }, true, "over 8 s: \(f)")
  check(f["head"] as? Bool, true, "its header came, no unit")
  check(bean.logFields[bean.logs.firstIndex { $0.0 == "bean_wifi_resumed" }!]["seq"] as? Int64, 0)

  // stuck sending one frame again and again (units 1176–1199): no unit new to it for 3 s, a new socket from 1200, though
  // units still come (the stall goes by any unit: not decided yet, unchanged)
  do {
    let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
    let bean = FakeBean(t0)
    let a = (t0 - 600_000) / 1000
    bean.list(a, 60_000); bean.wifiAsk = true
    bean.onTransfer = { file, from, _ in
      bean.header(file, 3000 * Int64(Bean.unit))
      if bean.reconnected == 0 {  // 0–1199, then that frame again for 14 s, past stall_s
        bean.units(file, Array(0..<1200), ms: 1)
        for _ in 0..<60 { bean.units(file, Array(1176..<1200), ms: 10) }
        return
      }
      bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
    }
    BeanDebug.reset()
    bean.script = Array(repeating: {}, count: 60)
    let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
    let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    check(again.description.contains("都取到了"), true, again.description)
    check([bean.reconnected, bean.joins.count], [1, 1])
    check(bean.transfers, [[a, 0, 0], [a, 1200, 0]], "from the unit after the frame sent again")
    let got = queue(chunks).flatMap { packets($0).dropFirst(2) }.map(seqOf)
    check(got == Array(0..<3000), true, "each unit once: \(got.count)")
    let f = bean.logFields[bean.logs.firstIndex { $0.0 == "bean_wifi_reconnect" }!]
    check((f["again_since"] as? Int).map { $0 > 0 }, true, "only units sent again since: \(f)")
    check((f["waited_ms"] as? Int64).map { (3001...4000).contains($0) }, true, "3 s after the last new unit: \(f)")
    check(bean.logs.first { $0.0 == "bean_wifi_reconnect" }!.1.contains("只有重发的"), true)
    check(f["head"] as? Bool, true, "its ask's header came")
    check(bean.logs.contains { $0.0 == "bean_wifi_stall" }, false)
  }

  // the old socket's last message, taken in with its first frame, has a frame of new units still to take (1200–1202)
  // when the new socket goes; the new socket's bean sends the stuck frame again first, its next units 4 s on: neither
  // is the new socket going on (no bean_wifi_resumed, the 8 s kept), so one new socket, from 1200, and all read
  do {
    let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
    let bean = FakeBean(t0)
    let a = (t0 - 600_000) / 1000
    bean.list(a, 60_000); bean.wifiAsk = true
    bean.onTransfer = { file, from, _ in
      bean.header(file, 3000 * Int64(Bean.unit))
      if bean.reconnected == 0 {
        bean.units(file, Array(0..<1200), ms: 1)
        for _ in 0..<12 { bean.units(file, Array(1176..<1200), ms: 10) }  // 2.9 s
        bean.together { bean.units(file, [1197, 1198, 1199], wait: 400, ms: 10); bean.units(file, [1200, 1201, 1202], ms: 10) }
        return
      }
      bean.units(file, Array(1176..<1200), ms: 1)
      bean.units(file, Array(from..<3000), last: 2999, wait: 4000, ms: 1); bean.complete(file)
    }
    BeanDebug.reset()
    bean.script = Array(repeating: {}, count: 60)
    let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
    let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    check(again.description.contains("都取到了"), true, again.description)
    check([bean.reconnected, bean.joins.count], [1, 1], "one new socket: \(bean.logs.filter { $0.0.hasPrefix("bean_wifi_re") })")
    check(bean.transfers, [[a, 0, 0], [a, 1200, 0]])
    let got = queue(chunks).flatMap { packets($0).dropFirst(2) }.map(seqOf)
    check(got == Array(0..<3000), true, "each unit once: \(got.count)")
    let r = bean.logFields[bean.logs.firstIndex { $0.0 == "bean_wifi_resumed" }!]
    check((r["seq"] as? Int64).map { $0 >= 1200 }, true, "a unit new to it, of the new socket: \(r)")
    check((r["ms"] as? Int64).map { $0 >= 4000 }, true, "4 s on, not the old socket's at once: \(r)")
    check(bean.logs.filter { $0.0 == "bean_wifi_resumed" }.count, 1)
  }

  // read to its end, no 1A/0A: no new socket (it would be answered 3, said as a read cut short); the stall as ever
  do {
    let dir = tmp()
    let bean = FakeBean(t0)
    let a = (t0 - 600_000) / 1000
    bean.list(a, 60_000); bean.wifiAsk = true
    bean.onTransfer = { file, from, _ in bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1) }
    BeanDebug.reset()
    bean.script = Array(repeating: {}, count: 60)
    let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
    _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    check(bean.reconnected, 0, "\(bean.logs.filter { $0.0.hasPrefix("bean_wifi_re") })")
    check(bean.transfers, [[a, 0, 0]])
    check(bean.logs.contains { $0.0 == "bean_wifi_reask" }, false)
  }
  (bean, sync, why, got, a) = run(nil, stopAt: 1200)
  check((bean.logFields[bean.logs.firstIndex { $0.0 == "bean_wifi_reconnect" }!]["again_since"] as? Int), 0, "nothing came: none sent again")

  // reconnect_s 0: as before, no new socket; the stall after 10 s, a new hotspot reads the rest
  (bean, sync, why, got, a) = run(["reconnect_s": 0], stopAt: 1200)
  check(why.contains("10 s 没收到单元"), true, why)
  check([bean.reconnected, bean.joins.count], [0, 1])
  check(bean.transfers, [[a, 0, 0]])
  let stall = bean.logFields[bean.logs.firstIndex { $0.0 == "bean_wifi_stall" }!]
  check([stall["reopen"] as? Bool, stall["reconnects"] as? Int == 0], [true, true])
  check(sync.wifiStep?["step"] as? String, "reopen")
  BeanDebug.reset()
}

/// A bean that stops on every hotspot, each one having sent units new to the phone: `reopens` new ones since the tap
/// (12-10: 3 were not enough), then the fast transfer ends and BLE reads the rest; a tap after it starts the count again.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000, total: Int64 = 6000
  bean.list(a, total * 20); bean.wifiAsk = true
  var heard = Set<Int>()  // the hotspots that sent: each one once, then silent
  bean.onTransfer = { file, from, _ in
    if bean.onWifi && heard.contains(bean.joins.count) { return }
    bean.header(file, total * Int64(Bean.unit))
    if bean.onWifi { heard.insert(bean.joins.count); bean.units(file, Array(from..<(from + 500)), ms: 1) }
    else { bean.units(file, Array(from..<total), last: total - 1, ms: 1); bean.complete(file) }
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  for n in 0...BeanSync.reopens {
    bean.script = Array(repeating: {}, count: 60)
    let stop = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    check(stop.description.contains("10 s 没收到单元"), true, stop.description)
    // a new hotspot next, its number; the last: back, part, all nine hotspots' audio (500 units each)
    check("\(sync.wifiStep?["step"] as? String ?? "nil")/\(sync.wifiStep?["reopen"] as? Int ?? -1)", n < BeanSync.reopens ? "reopen/\(n + 1)" : "back/\(BeanSync.reopens)")
  }
  check(sync.wifiStep?["end"] as? String, "part")
  check(sync.wifiStep?["s"] as? Int64, Int64(500 * (1 + BeanSync.reopens)) * Bean.frameMs / 1000)
  check(BeanSync.reopens, 8, "the cap the device page says (recorder_status.dart wifiReopens)")
  check(bean.joins.count, 9, "the tap's hotspot and 8 new ones")
  check(bean.logFields.filter { $0["reopen"] as? Bool == true }.count, BeanSync.reopens)
  check(bean.logFields.last { $0["reopen"] != nil }?["reopen"] as? Bool, false, "the last stop ends it")
  bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.joins.count, 1 + BeanSync.reopens, "no more hotspots")
  check(bean.transfers.last!, [a, Int64(500 * (1 + BeanSync.reopens)), 0], "then BLE from where Wi-Fi stopped")
  let got = queue(chunks).flatMap { packets($0).dropFirst(2) }.map(seqOf)
  check(got == Array(0..<total), true, "each unit once: \(got.count)")
  bean.list(a + 100, 60_000); bean.wifiAsk = true; bean.script = Array(repeating: {}, count: 60)
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.logFields.last { $0["reopen"] != nil }?["reopen"] as? Bool, true, "a tap: new hotspots again")
}

/// A hotspot that brings nothing new (the one after the tap's answers and sends no unit): the fast transfer ends there, no
/// third hotspot; what the first got is kept and BLE reads the rest.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit))
    if bean.onWifi && bean.joins.count > 1 { return }  // the new hotspot: its header, then not a unit
    if bean.onWifi { bean.units(file, Array(from..<(from + 500)), ms: 1) } else { bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file) }
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  bean.script = Array(repeating: {}, count: 60)
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(sync.wifiStep?["step"] as? String, "reopen", "500 new units: a new hotspot")
  bean.script = Array(repeating: {}, count: 60)
  let stop = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(stop.description.contains("30 s 没收到单元"), true, stop.description)
  check("\(sync.wifiStep?["step"] as? String ?? "nil")/\(sync.wifiStep?["reopen"] as? Int ?? -1)", "back/1", "nothing new: it ends")
  check(sync.wifiStep?["end"] as? String, "part")
  check(bean.logFields.last { $0["reopen"] != nil }?["reopen"] as? Bool, false)
  check(bean.logFields.last { $0["reopen"] != nil }?["new"] as? Int, 0)
  bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.joins.count, 2, "no third hotspot")
  check(bean.reconnected, 6, "three new sockets a hotspot (SU-758): the first's each brought 500 units, the second's none")
  check(bean.transfers.last!, [a, 2000, 0], "BLE from where Wi-Fi stopped")
}

/// A hotspot that sends only units the phone has (units, none new: a file read live only, its length unknown, is asked
/// from the phone's last unit, which the bean sends and then stops): the fast transfer ends, no new hotspot.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  let state = ["\(a)": ["a": a * 1000, "t": -1, "r": 0, "h": [[0, 500]], "p": [[Int64]]()] as [String: Any]]
  try! JSONSerialization.data(withJSONObject: state).write(to: dir.appendingPathComponent("state.json"))
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit))
    if bean.onWifi { if from == 499 { bean.units(file, [from], ms: 1) } }  // the new sockets (SU-758): the header only
    else { bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file) }
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  bean.script = Array(repeating: {}, count: 60)
  let stop = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(stop.description.contains("10 s 没收到单元"), true, stop.description)
  check(bean.transfers.first, [a, 499, 0], "asked from the unit the phone has last")
  check(bean.reconnected, 3)
  let stall = bean.logFields[bean.logs.lastIndex { $0.0 == "bean_wifi_stall" }!]
  check([stall["units"] as? Int, stall["new"] as? Int], [1, 0], "a unit, none new")
  check(stall["reopen"] as? Bool, false)
  check(sync.wifiStep?["step"] as? String, "back", "it ends: no new hotspot")
  check(bean.joins.count, 1)
}

/// The app to the background mid fast transfer (12-09: iOS suspended it, the bean's hotspot on 6 h): with no
/// continued-processing task the transfer goes on `awayMs`, then ends, no new hotspot, back to BLE (which turns the
/// hotspot off); BLE back with the app still in the background
/// after a stop (a new hotspot due): none opened, the fast transfer ends; gone while the bean opened its hotspot: not
/// joined, back to BLE. None of these paths should restart the bean.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  var sending: (file: Int64, at: Int64) = (0, 0), wentAt: Int64 = 0
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit))
    guard bean.onWifi else { bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file); return }
    bean.units(file, Array(from..<(from + 500)), ms: 1); sending = (file, from + 500)
    bean.script.insert({ bean.back = true; wentAt = bean.t }, at: 0)  // after those units: to the background
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  // the bean sending on, 60 units a second, in the background
  bean.script = Array(repeating: { if bean.back && bean.onWifi { bean.units(sending.file, Array(sending.at..<(sending.at + 60)), ms: 16); sending.at += 60 } }, count: 60)
  let left = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(left.description.contains("App 进了后台"), true, left.description)
  check((BeanSync.awayMs..<BeanSync.awayMs + 2000).contains(bean.t - wentAt), true, "\(bean.t - wentAt) ms on in the background, no task")
  check(bean.logFields[bean.logs.firstIndex { $0.0 == "bean_wifi_bg" }!]["kept"] as? String, "none")
  check(bean.fastHolds, ["on"], "held from the tap, still on the way back")
  check(bean.shown.last.map { $0.0 > 0 && $0.0 <= $0.1 } ?? false, true, "progress: the backlog's KB read of all")
  check(bean.onWifi, false, "the hotspot left")
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["back", "part"], "no new hotspot: back to BLE")
  check(bean.logs.contains { $0.0 == "bean_wifi_stall" }, false, "not waited out as a stop")
  check(bean.joins.count, 1)
  check(sync.wifiNote?["code"] as? String, "beanWifiLeft", "units came, the page still says the app left")
  var starts = bean.starts
  bean.back = false; bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.sent.contains { $0[5] == 0x1A && $0[6] == 0x02 }, true, "BLE back: the hotspot off")
  check(bean.fastHolds, ["on", "off"], "let go once done, after the grace")
  check(bean.joins.count, 1, "no more hotspots")
  check(bean.starts, starts, "BLE returns without a start")
  // a stop, then BLE back with the app in the background
  bean.list(a + 100, 60_000); bean.wifiAsk = true
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit))
    if bean.onWifi { bean.units(file, Array(from..<(from + 500)), ms: 1) }  // then silent: a stop
    else { bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file) }
  }
  bean.script = Array(repeating: {}, count: 60)
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(sync.wifiStep?["step"] as? String, "reopen")
  bean.back = true; bean.script = Array(repeating: {}, count: 5)
  starts = bean.starts
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.joins.count, 2, "no hotspot opened in the background")
  check(bean.sent.filter { $0[5] == 0x1A && $0[6] == 0x05 }.count, 2)
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["done", "part"])
  check(sync.wifiNote?["code"] as? String, "beanWifiLeft")
  check(bean.starts, starts, "BLE returns without a start")
  // to the background while the bean opens its hotspot: not joined, back to BLE
  bean.back = false; bean.list(a + 200, 60_000); bean.wifiAsk = true
  bean.onSend = { cmd in if cmd == 0x1A05 { bean.back = true } }
  bean.script = Array(repeating: {}, count: 60)
  let gone = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(gone.description.contains("background"), true, gone.description)
  check(bean.joins.count, 2, "not joined")
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["back", "fail"])
  check(sync.wifiNote?["code"] as? String, "beanWifiLeft")
  bean.onSend = { _ in }; bean.back = false; bean.script = Array(repeating: {}, count: 5)
  starts = bean.starts
  let offs = bean.sent.filter { $0[5] == 0x1A && $0[6] == 0x02 }.count
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.sent.filter { $0[5] == 0x1A && $0[6] == 0x02 }.count, offs + 1, "BLE back: the hotspot off")
  check(bean.starts, starts, "BLE returns without a start")
  // to the background while the bean opens its hotspot, BLE gone before its answer: the bean stays idle
  bean.list(a + 300, 60_000); bean.wifiAsk = true; bean.dropOnWifi = true
  bean.onSend = { cmd in if cmd == 0x1A05 { bean.back = true } }
  bean.script = Array(repeating: {}, count: 60)
  let dropped = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(dropped.description.contains("BLE went"), true, dropped.description)
  check(bean.logFields[bean.logs.lastIndex { $0.0 == "bean_wifi_fail" }!]["away"] as? Bool, true, "the log says the app left")
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["back", "fail"])
  check(sync.wifiNote?["code"] as? String, "beanWifiLeft")
  bean.onSend = { _ in }; bean.dropOnWifi = false; bean.back = false; bean.script = Array(repeating: {}, count: 5)
  starts = bean.starts
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.starts, starts, "BLE returns without a start")
}

/// SU-722: iOS 26's continued-processing task (FastTask) running, the app in the background: the transfer goes on past
/// `awayMs`, to its end; the task stopped (the person, or iOS): it ends at once, as for the background. Either way no
/// new socket on the same hotspot in the background: iOS may suspend the app mid-way
do {
  /// A transfer of a 3000-unit file the bean sends at 60 units a second once the app goes, after 500; `silent`: none then.
  /// `stop`: the task stopped after so many seconds in the background
  func away(_ task: BeanSync.Kept, stop: Int? = nil, silent: Bool = false) -> (FakeBean, BeanSync, String, Int64) {
    let dir = tmp(), bean = FakeBean(t0), a = (t0 - 600_000) / 1000
    bean.list(a, 60_000); bean.wifiAsk = true; bean.task = task
    var sending: (file: Int64, at: Int64) = (0, 0), wentAt: Int64 = 0, steps = 0
    bean.onTransfer = { file, from, _ in
      bean.header(file, 3000 * Int64(Bean.unit))
      guard bean.onWifi else { bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file); return }
      bean.units(file, Array(from..<(from + 500)), ms: 1); sending = (file, from + 500)
      bean.script.insert({ bean.back = true; wentAt = bean.t }, at: 0)
    }
    bean.script = Array(repeating: {
      guard bean.back && bean.onWifi && !silent else { return }
      steps += 1
      if steps == stop { bean.task = .stopped }
      let to = min(3000, sending.at + 60)
      bean.units(sending.file, Array(sending.at..<to), last: to == 3000 ? 2999 : -1, ms: 16); sending.at = to
      if to == 3000 { bean.complete(sending.file) }
    }, count: 90)
    let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
    let left = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    return (bean, sync, left.description, bean.t - wentAt)
  }
  var (bean, sync, why, ms) = away(.running)
  check(why.contains("都取到了"), true, why)
  check(ms > BeanSync.awayMs, true, "\(ms) ms in the background, on to the end")
  check(bean.logFields[bean.logs.firstIndex { $0.0 == "bean_wifi_bg" }!]["kept"] as? String, "running")
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["back", "all"])
  check(bean.joins.count, 1)
  (bean, sync, why, ms) = away(.running, stop: 5)
  check(why.contains("App 进了后台"), true, why)
  check((4000..<7000).contains(ms), true, "\(ms) ms: ended once stopped")
  check(sync.wifiNote?["code"] as? String, "beanWifiLeft")
  for task in [BeanSync.Kept.none, .running] {
    (bean, sync, why, ms) = away(task, silent: true)
    check(bean.reconnected, 0, "\(task): no new socket in the background")
    check(bean.logs.contains { $0.0 == "bean_wifi_stall" }, true, "\(task): the stop as ever")
  }
}

/// Ended for the background, BLE back only after `wifiWaitMs` (wifiWait at back): the bean stays idle.
/// A tap after it that stops mid-way with the app in front holds the stop as ever (tap again): the background is the
/// last tap's, not this one's.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  var toBack = true
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit))
    guard bean.onWifi else { bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file); return }
    guard toBack || bean.joins.count == 2 else { return }  // the second tap: 500 units on its first hotspot, none after
    bean.units(file, Array(from..<(from + 500)), ms: 1)
    if toBack { bean.script.insert({ bean.back = true; bean.task = .stopped }, at: 0) }  // ended at once: its task stopped
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  bean.script = Array(repeating: {}, count: 60)
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["back", "part"])
  sync.wifiWait(); bean.t += BeanSync.wifiWaitMs; sync.wifiWait()
  check(sync.wifiStep?["step"] as? String, "done", "BLE waited out")
  var starts = bean.starts
  bean.back = false; bean.task = .none; bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.starts, starts, "BLE returns without a start")
  // a tap again, in front: 500 units, then a stop
  toBack = false; bean.list(a + 100, 60_000); bean.wifiAsk = true
  bean.script = Array(repeating: {}, count: 60)
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  starts = bean.starts
  while sync.wifiStep?["step"] as? String == "reopen" {
    bean.script = Array(repeating: {}, count: 60)
    _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  }
  check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String], ["back", "part"])
  check(sync.wifiNote?["code"] as? String == "beanWifiLeft", false)
  bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.starts, starts, "stopped mid-way in front: the stop holds")
}

/// Over Wi-Fi a hole before a long stretch the phone has (11-11 14:01: a 6 h file mostly read live, 589,543 of 677,496
/// units it sent the phone had): read through, one socket (11-20 10:13: the bean answered nothing on a second one and the
/// fast transfer ended), each hole written once. The widest hole first (11-24: a hotspot sends for seconds only), then the
/// file again from its first. What the phone had is counted apart.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 1_000_000) / 1000, n: Int64 = 40_000
  bean.list(a, n * 20); bean.wifiAsk = true
  let state = ["\(a)": ["a": a * 1000, "t": n, "r": 0, "h": [[1000, 35_000], [36_000, 37_000]], "p": [[Int64]]()] as [String: Any]]
  try! JSONSerialization.data(withJSONObject: state).write(to: dir.appendingPathComponent("state.json"))
  bean.onTransfer = { file, from, _ in
    check(bean.onWifi, true, "over Wi-Fi only")
    bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1, ms: 0); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 40)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("都取到了"), true, again.description)
  check(bean.transfers, [[a, 37_000, 0], [a, 0, 0]], "the widest hole, then one read through 1000..35,000 and 36,000..40,000 (had)")
  let got = queue(chunks).flatMap { packets($0).dropFirst(2) }.map(seqOf)
  check(got.count, 5000, "each hole once")
  check(Set(got), Set(Array(0..<1000) + Array(35_000..<36_000) + Array(37_000..<n)), "the holes")
  let done = bean.logFields[bean.logs.firstIndex { $0.0 == "bean_wifi_done" }!]
  check(done["new_s"] as? Int64, 100, "5,000 units the phone lacked")
  check(done["dupes"] as? Int, 38_000, "the stretches the phone had")
}

/// The bean goes on with the file before, behind the next file's header (#318 review): those units carry no file and
/// would decrypt to noise as the next file's, then count as had. A first unit not at the offset asked for ends Wi-Fi
/// with nothing of it written, and BLE reads that file whole.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 1_000_000) / 1000, b = (t0 - 100_000) / 1000, n: Int64 = 40_000
  bean.list(a, n * 20); bean.list(b, 60_000); bean.wifiAsk = true
  let state = ["\(a)": ["a": a * 1000, "t": n, "r": 0, "h": [[4000, n]], "p": [[Int64]]()] as [String: Any]]  // wider than b: first
  try! JSONSerialization.data(withJSONObject: state).write(to: dir.appendingPathComponent("state.json"))
  bean.onTransfer = { file, from, _ in
    let units: Int64 = file == a ? n : 3000
    bean.header(file, units * Int64(Bean.unit))
    if bean.onWifi && file == b { bean.units(a, Array(1000..<1003), ms: 0) }  // a's, still on its way
    bean.units(file, Array(from..<units), last: units - 1, ms: 0); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 40)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("不是要的 0"), true, again.description)
  bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers, [[a, 0, 0], [b, 0, 0], [b, 0, 0]], "a's hole over Wi-Fi, b over Wi-Fi refused, then b over BLE")
  let got = queue(chunks).flatMap { packets($0).dropFirst(2) }
  check(got.count, 4000 + 3000, "a's hole and b, nothing else")
  check(got.filter { $0[5] == UInt8(b % 251) }.map(seqOf), Array(0..<3000), "b's own audio, each unit once")
  check(got.allSatisfy { $0[5] == UInt8(a % 251) || $0[5] == UInt8(b % 251) }, true, "no noise")
}

/// A file Wi-Fi gives up on (each read ends short, tries over): the fast transfer ends saying so, not 「都取到了」.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  bean.onTransfer = { file, from, _ in bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<(from + 10)), ms: 0); bean.complete(file) }
  bean.script = Array(repeating: {}, count: 40)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("取不全"), true, again.description)
  check(bean.transfers.count, BeanSync.tries + 1)
}

/// Asked for while the bean records (11-08 22:36, 23:41, 11-09 10:12: over Wi-Fi it answered no 1A/07, for the file it
/// records nor a closed one; Anker's SDK demo refuses it): no hotspot, the live read over BLE goes on, not cut.
do {
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000, b = (t0 - 900_000) / 1000
  bean.recording = true; bean.open = a; bean.list(b, 60_000); bean.list(a, 0)
  bean.onTransfer = { file, _, _ in
    bean.header(file, 0xFFFF_FFFF)
    bean.units(file, Array(0..<300), ms: 1)
    bean.wifiAsk = true  // the tap, mid-read
    bean.units(file, Array(300..<600), ms: 1)
  }
  let dir = tmp()
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  sync.wifiStep = ["step": "asked"]  // the tap (Recorder), its ask mid-read
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.sent.contains { $0[5] == 0x1A && $0[6] == 0x05 }, false, "no hotspot while recording")
  check(bean.joins.count, 0)
  check(bean.transfers.count, 1, "the live read not cut for it")
  check(bean.logs.contains { $0.0 == "bean_wifi_skip" && $0.1.contains("在录音") }, true)
  check(sync.wifiNote?["code"] as? String, "beanWifiRecording", "the page says to stop it first")
  check(bean.fastHolds, ["on", "early"], "a skip: the task let go at once (SU-859)")
}

/// The join given up (BeanWifi.open: iOS's tries are its own, a try a later one got past is no failure): the page gets
/// that reason, nothing read; the next fast transfer, joined, clears it.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  bean.joinFails = [Bean.Fail("join: not on the hotspot after 4 tries", note: "beanWifiNoJoin"), Bean.Fail("socket: no answer in 15 s", note: "beanWifiNoSocket"),
                    BeanSync.Gone("Wi-Fi socket closed")]
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  for want in ["beanWifiNoJoin", "beanWifiNoSocket", "beanWifiFailed"] {
    bean.wifiAsk = true; bean.script = Array(repeating: {}, count: 40)
    _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    check(sync.wifiNote?["code"] as? String, want)
  }
  check(sync.wifiNote?["detail"] as? String, "Wi-Fi socket closed", "anything else: what it was")
  check(bean.transfers.count, 0, "nothing asked for over a hotspot not joined")
  bean.wifiAsk = true; bean.script = Array(repeating: {}, count: 40)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("都取到了"), true, again.description)
  check(sync.wifiNote == nil, true, "a fast transfer that went: the last one's failure gone")
}

/// Over Wi-Fi the bean may let a 1A/07 go unanswered (ws/soundcore: "the first request on a fresh socket is sometimes
/// ignored"): asked again every 8 s, three times in all; by default (SU-758) each on a new socket on the same hotspot,
/// with reconnect_s 0 on the same socket as before.
for reconnectS in [3, 0] {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 120_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true; bean.wifiIgnore = [a: 2]
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
  }
  BeanDebug.reset(); _ = BeanDebug.set(["reconnect_s": reconnectS])
  bean.script = Array(repeating: {}, count: 40)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.hasPrefix("Wi-Fi transfer over"), true, again.description)
  check(bean.transfers, [[a, 0, 0], [a, 0, 0], [a, 0, 0]], "asked three times")
  check(queue(chunks).flatMap { packets($0).dropFirst(2) }.count, 3000, "all it sent on the third")
  if reconnectS == 0 {
    check([bean.logs.filter { $0.1.contains("次再要") }.count, bean.reconnected], [2, 0], "the same socket asked again, answered")
    continue
  }
  check([bean.logs.filter { $0.1.contains("次再要") }.count, bean.reconnected], [0, 2])
  // over 8 s from each ask (the fake bean's steps are a second), not reconnect_s's 3: the bean answers 2 s after one
  check(bean.logs.filter { $0.0 == "bean_wifi_reconnect" }.map { $0.1.contains("到单元 -1 后 9 s 没收到单元") && $0.1.contains("从单元 0 再要") }, [true, true])
  check(bean.logs.indices.filter { bean.logs[$0].0 == "bean_wifi_reconnect" }.map { bean.logFields[$0]["head"] as? Bool }, [false, false], "no header came")
  check(bean.logs.filter { $0.0 == "bean_wifi_resumed" }.count, 1, "the second new socket's units")
}
BeanDebug.reset()

/// The bean starts recording during a fast transfer (its button): Wi-Fi ends there, back to BLE for live.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  bean.onTransfer = { file, _, _ in
    bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(0..<1500), ms: 1); bean.push(0x1882, [1])
  }
  bean.script = Array(repeating: {}, count: 40)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("豆子开始录音"), true, again.description)
  check(bean.onWifi, false, "the hotspot left")
  check(bean.transfers.count, 1)
  check(queue(chunks).flatMap { packets($0).dropFirst(2) }.count, 1500, "what came before is kept")
  check(sync.wifiNote == nil, true, "units came: no failure for the page")
}

/// Fast transfers that end with nothing read, each with its reason for the page: the bean began recording (gone from
/// the page once a connection finds it stopped), it stayed busy (code 4), its header and no unit in 30 s.
for (end, want) in [("recording", "beanWifiRecording"), ("busy", "beanWifiBusy"), ("silent", "beanWifiNoUnits")] {
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true
  bean.onTransfer = { file, _, _ in
    switch end {
    case "recording": bean.header(file, 3000 * Int64(Bean.unit)); bean.push(0x1882, [1])
    case "busy": bean.header(file, 0, code: 4)
    default: bean.header(file, 3000 * Int64(Bean.unit))
    }
  }
  bean.script = Array(repeating: {}, count: 200)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(sync.wifiNote?["code"] as? String, want, "\(end): \(again.description)")
  if end == "recording" {
    bean.onTransfer = { _, _, _ in }; bean.script = []
    _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    check(sync.wifiNote == nil, true, "a connection that finds it stopped: 「正在录音」 gone")
  }
}

/// 「豆子正在录音」 (the tap while it records) goes at the bean's stop, not at the next tap.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.recording = true; bean.open = a; bean.list(a, 0)
  bean.onTransfer = { file, _, _ in bean.header(file, 0xFFFF_FFFF); bean.units(file, Array(0..<300), ms: 1) }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  var said: String?
  bean.script = [{ bean.wifiAsk = true }, {}, { said = sync.wifiNote?["code"] as? String; bean.push(0x1882, [0]); bean.recording = false }, {}]
  do { try sync.session(since: t0 - 3_600_000, steps: "") } catch {}
  check(said, "beanWifiRecording")
  check(sync.wifiNote == nil, true, "stopped: gone")
}

/// No fast transfer below 30% (the bean opens no hotspot), nor when its hotspot does not come up (an answer without
/// its address, or none): the page says which.
for (battery, reply, want) in [(UInt8(1), [UInt8]?([]), "beanWifiLowBattery"), (7, [], "beanWifiNoHotspot"), (7, nil, "beanWifiNoHotspot")] {
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.wifiAsk = true; bean.battery = battery; bean.hotspot = reply
  bean.script = Array(repeating: {}, count: 60)  // 1A/05 waited for 45 s
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  do { try sync.session(since: t0 - 3_600_000, steps: "") } catch {}
  check(sync.wifiNote?["code"] as? String, want, "\(reply.map(Bean.hex) ?? "no answer")")
  check(bean.joins.count, 0, "no join")
  if battery == 1 { check(sync.wifiNote?["battery"] as? Int, 20) }
}

/// Nothing lacking: no hotspot.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  bean.wifiAsk = true
  bean.script = Array(repeating: {}, count: 5)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  sync.wifiStep = ["step": "asked"]  // the tap (Recorder)
  for _ in 0..<2 { do { try sync.session(since: t0 - 3_600_000, steps: "") } catch {} }
  check(bean.sent.contains { $0[5] == 0x1A && $0[6] == 0x05 }, false, "no hotspot for nothing")
  check(bean.logs.contains { $0.0 == "bean_wifi_skip" && $0.1.contains("没有积压") }, true)
  check(bean.fastHolds, ["on", "early"], "a skip: the task let go at once (SU-859)")
}

/// Every Wi-Fi outcome preserves a manual stop, including an empty or complete transfer.
for kind in ["all", "fail", "late", "part", "none"] {
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = (t0 - 60_000) / 1000
  bean.recording = true; bean.open = a; bean.list(a, 0); bean.startable = true
  bean.onTransfer = { file, from, _ in
    if !bean.onWifi {
      // none: BLE gets the closed file itself; else live over BLE, nothing until the stop, then busy (code 4)
      if kind == "none" && !bean.recording { bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file) }
      else { bean.header(file, 0xFFFF_FFFF, code: bean.recording ? 0 : 4) }
      return
    }
    bean.header(file, 3000 * Int64(Bean.unit))
    if kind == "part" {
      if bean.joins.count == 1 { bean.units(file, Array(from..<(from + 500)), ms: 1) }  // part: 500 units, the next hotspot none
      return
    }
    bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
  }
  if kind == "none" { bean.confirmed = { [a] } }
  bean.script = [
    { bean.push(0x1882, [0]); bean.complete(a); bean.recording = false; bean.open = 0; bean.list(a, 60_000) },
    { bean.wifiAsk = true },
  ] + Array(repeating: {}, count: kind == "part" ? 60 : 0)  // part: 10 s with no unit
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.dropOnWifi = kind == "fail"
  if kind == "none" {
    do { try sync.session(since: t0 - 3_600_000, steps: "") } catch {}
    check(bean.logs.contains { $0.0 == "bean_wifi_skip" && $0.1.contains("没有积压") }, true)
    check(sync.wifiStep?["end"] as? String, "none")
    check(bean.starts, 0, "nothing to fetch: stays idle")
  } else {
    let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    check(again.description.contains(["fail": "BLE went", "part": "10 s 没收到单元"][kind] ?? "都取到了"), true, again.description)
    check(sync.wifiNote?["code"] as? String, kind == "fail" ? "beanWifiNoHotspot" : nil)
    check(bean.starts, 0, "it was recording: no start")
    while kind == "part" && sync.wifiStep?["step"] as? String == "reopen" {  // new hotspots while each brings units, then back
      bean.script = Array(repeating: {}, count: 60)
      _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    }
    if kind == "late" { sync.wifiWait(); bean.t += BeanSync.wifiWaitMs; sync.wifiWait() }
    check([sync.wifiStep?["step"] as? String, sync.wifiStep?["end"] as? String],
          [kind == "late" ? "done" : "back", ["fail": "fail", "part": "part"][kind] ?? "all"], kind)
    check(bean.starts, 0, "\(kind): no start before BLE is back")
    bean.script = []
    _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    check(bean.starts, 0, "Wi-Fi never starts the bean")
    check(bean.sent.contains { $0[5] == 0x1A && $0[6] == 0x02 }, true)
  }
  bean.script = []
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.starts, 0, "\(kind): a link lost (Gone): still idle")
}

/// A live read (realtime=1) the bean takes back to unit 0 (11-08 16:42: 20704→0 in one transfer), sends all again fast,
/// then goes on live as far behind as that took, steadily: those units come late by the resend, not by the bean's
/// clock, so they date nothing (on 11-08 the file went 41 s late for 2.5 h, and the fix at 19:05 overlapped 39 s).
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let openAt = t0 - 600_000, a = openAt / 1000
  bean.recording = true; bean.open = a; bean.list(a, 0)
  bean.onTransfer = { file, _, _ in
    bean.header(file, 0xFFFF_FFFF)
    bean.units(file, Array(30_000..<31_500))  // live for 30 s
    bean.units(file, Array(0..<31_500), ms: 1)  // back to 0, 31.5 s
    bean.units(file, Array(31_500..<36_000))  // then live again, 31.5 s behind, for 90 s
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 300_000, steps: "") }  // begun before: read live only
  check(bean.transfers, [[a, 0, 1]])
  check(bean.logs.filter { $0.0 == "bean_clock" }.map { $0.1 }.filter { !$0.contains("起点") }, [], "no jump from the resend")
  check(sync.files[a]!.anchors.count, 0)
  check(bean.logs.filter { $0.0 == "bean_gap_time" }.count, 0, "units sent again are not late")
  let late = piecesIn(chunks).filter { $0.seq >= 31_500 }.map { abs($0.start - (openAt + $0.seq * 20)) }.max() ?? -1
  check((0...100).contains(late), true, "dated by seq as before: \(late) ms off")
}

/// The session's thread lives as long as the link: what Foundation autoreleases in its loop (the queue listed every 5 s,
/// each piece and the state written) is drained every pass, so its memory stays flat. 1.5.9 had no pool there: +0.87
/// MB a minute on the iPhone, 10-28.
do {
  func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) } }
    return Double(info.phys_footprint) / 1_048_576
  }
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = t0 / 1000
  bean.recording = true; bean.open = a; bean.list(a, 0)
  let minutes = 60
  bean.onTransfer = { file, _, _ in
    bean.header(file, 0xFFFF_FFFF)
    for s in 0..<(minutes * 60) {  // a second of audio a step; the uploader takes what is queued now and then
      bean.script.append {
        bean.units(file, Array(Int64(s) * 50..<Int64(s + 1) * 50))
        if s % 20 == 0 { for f in queue(chunks) { try FileManager.default.removeItem(at: f) } }
      }
    }
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  var mb = 0.0
  let done = DispatchSemaphore(value: 0)
  Thread.detachNewThread {  // as BeanLink's: no pool of its own
    let before = footprintMB()
    _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    mb = footprintMB() - before
    done.signal()
  }
  done.wait()
  print(String(format: "bean session, %d min of live audio: %.1f MB kept", minutes, mb))
  check(bean.t - t0 >= Int64(minutes) * 60_000, true, "the hour went through")
  check(mb < 5, true, "a pool per pass keeps the session's memory flat")
}

// The file being recorded, read from where the phone lacks it on to live (plan(), Bean.kt; the owner, 10-27)

/// The file being recorded, begun `s` seconds ago, of which the phone has `have`; the bean as the 10-27 probe found it
/// (FakeBean.answer): `units` of it a 1A/07, then the link goes.
final class Rec {
  let bean: FakeBean, sync: BeanSync, id: Int64, chunks: URL
  init(_ bean: FakeBean, _ sync: BeanSync, _ id: Int64, _ chunks: URL) { self.bean = bean; self.sync = sync; self.id = id; self.chunks = chunks }
  var f: BeanSync.F { sync.files[id]! }
  var have: [[Int64]] { f.have.map { [$0.0, $0.1] } }
  var reasons: [String] { bean.logFields.compactMap { $0["reason"] as? String } }
}
func rec(_ s: Int64, _ have: [(Int64, Int64)], watched: Bool, units: Int = 600, total: Int64 = -1, anchors: [(Int64, Int64)] = []) -> Rec {
  let dir = tmp(), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  bean.openAt = t0 - s * 1000; bean.open = bean.openAt / 1000; bean.recording = true; bean.list(bean.open, 0)
  bean.pageOpen = watched
  if !have.isEmpty {
    func pairs(_ l: [(Int64, Int64)]) -> String { "[" + l.map { "[\($0.0),\($0.1)]" }.joined(separator: ",") + "]" }
    try! "{\"\(bean.open)\":{\"a\":\(bean.openAt),\"t\":\(total),\"r\":0,\"h\":\(pairs(have)),\"p\":\(pairs(anchors))}}"
      .write(to: state, atomically: true, encoding: .utf8)
  }
  bean.onTransfer = { file, from, realtime in bean.answer(file, from, realtime); bean.more(units) }
  let chunks = dir.appendingPathComponent("chunks")
  return Rec(bean, BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean), bean.open, chunks)
}
/// Only the five reads went out: no start (recording), no delete (the file is open).
func onlyReads(_ bean: FakeBean, line: Int = #line) {
  check(bean.sent.allSatisfy { Bean.sends.contains(Int($0[5]) << 8 | Int($0[6])) }, true, "only reads", line: line)
  check(bean.deleted.isEmpty, true, "nothing deleted", line: line)
}
/// Sessions one after another (BeanLink connects again after each) until one ends with `end`.
func until(_ r: Rec, _ end: String = "done", since: Int64 = 0, line: Int = #line) {
  for _ in 0..<20 {
    do { try r.sync.session(since: since, steps: "") } catch { if "\(error)" == end { return } }
  }
  check("never \(end)", "", line: line)
}
func session<E: Error>(_ r: Rec, _ type: E.Type, since: Int64 = 0, line: Int = #line) -> E {
  error(type, line: line) { try r.sync.session(since: since, steps: "") }
}

/// The live page open, the tail hole 50 s: read with realtime=0 from its start, caught up faster than real time, then
/// on live in the same transfer; no hole left.
do {
  let r = rec(190, [(0, 7000)], watched: true, units: 6000)  // the bean at unit 9500
  _ = session(r, BeanSync.Gone.self)
  check(r.bean.transfers, [[r.id, 7000, 0]])
  check(r.reasons, ["tail_short"])
  check(r.bean.logFields.first { $0["reason"] != nil }!["hole_units"] as? Int64, 2500)
  check(r.bean.logs.contains { $0.1.contains("首单元 7000（请求从 7000 起）") }, true)
  check(r.have, [[0, 13000]])
  check((13000 * 20...13000 * 20 + 100).contains(r.bean.t - r.bean.openAt), true, "caught up: the last units came as recorded")
  onlyReads(r.bean)
}

/// The live page open, the tail hole 100 s: live now (realtime=1, from where the bean is), the hole kept.
do {
  let r = rec(240, [(0, 7000)], watched: true, units: 300)  // the bean at unit 12000
  _ = session(r, BeanSync.Gone.self)
  check(r.bean.transfers, [[r.id, 7000, 1]])
  check(r.reasons, ["live_now"])
  check(r.have, [[0, 7000], [12000, 12300]])
  onlyReads(r.bean)
}

/// Nobody watching: the older hole first (realtime=0), cut where the long stretch the phone has begins, then the tail
/// from its own offset, on into live.
do {
  let r = rec(80, [(0, 100), (400, 2500)], watched: false, units: 3000)  // the bean at unit 4000
  _ = session(r, BeanSync.Again.self)
  check(r.have, [[0, 2500]])
  _ = session(r, BeanSync.Gone.self)
  check(r.bean.transfers, [[r.id, 100, 0], [r.id, 2500, 0]])
  check(r.reasons, ["fill_hole", "fill_tail"])
  check(r.have, [[0, 5500]])
  onlyReads(r.bean)
}

/// The live page opens while a fill is over a minute behind: it ends (the link goes), the next start is live now and
/// what was not read stays on the bean.
do {
  let r = rec(202, [(0, 100)], watched: false)  // the bean at unit 10100
  r.bean.script.append { r.bean.pageOpen = true; r.bean.more(300) }
  check(session(r, BeanSync.Again.self).description.hasPrefix("file \(r.id): the live page opened"), true)
  check(r.f.have.count, 1)
  let read = r.f.have[0].1
  check((700...1000).contains(read), true, "read \(read)")
  _ = session(r, BeanSync.Gone.self)
  check(r.bean.transfers, [[r.id, 100, 0], [r.id, read, 1]])
  check(r.reasons, ["fill_tail", "watched_abort", "live_now"])
  check(r.f.have.count, 2, "the hole stays")
  onlyReads(r.bean)
}

/// A new file (the bean rolled over, the phone back 1.5 s later) is read from unit 0, watched or not, and dated by the
/// bean's clock (its first unit came late, not as recorded). Before (iOS 1.6.0) it was read with realtime=1 and its
/// first seconds waited for the stop.
for watched in [false, true] {
  let r = rec(10, [], watched: watched)
  let a = r.id, b = a + 11
  r.bean.script.append { r.bean.t = b * 1000; r.bean.open = b; r.bean.openAt = b * 1000; r.bean.list(b, 0); r.bean.rotation(b) }
  check(session(r, BeanSync.Again.self).naturalRollover, true)
  r.bean.t += 1500
  _ = session(r, BeanSync.Gone.self)
  check(r.bean.transfers, [[a, 0, 0], [b, 0, 0]])
  check(r.reasons, Array(repeating: watched ? "tail_short" : "fill_tail", count: 2))
  check(r.bean.logs.contains { $0.1.contains("文件 \(b) 开始：首单元 0（请求从 0 起）") }, true)
  check(r.sync.files[b]!.have.first!.0, 0)
  check(r.sync.files[b]!.anchor, b * 1000)
  onlyReads(r.bean)
}

/// A read the bean honoured (its first unit the offset asked) clears the file's misses: only misses in a row switch it
/// to realtime=1.
do {
  let r = rec(100, [(0, 1000)], watched: false)
  var n = 0
  r.bean.onTransfer = { file, from, realtime in
    n += 1
    switch n {
    case 3: r.bean.answer(file, from, realtime); r.bean.more(30); r.bean.script.insert({ throw BeanSync.Gone("drop") }, at: 0)
    case 6: r.bean.answer(file, from, realtime); r.bean.more(30); r.bean.script = [{ throw BeanSync.Gone("done") }]
    default: r.bean.header(file, 0xFFFF_FFFF, code: 2)
    }
  }
  for _ in 0..<300 { r.bean.script.append {} }
  until(r)
  check(r.bean.transfers.map { $0[2] }, Array(repeating: 0, count: 6))
  check(r.reasons, Array(repeating: "fill_tail", count: 6))
  check(r.have, [[0, 1060]])
}

/// The live page closes during a live read it began with a hole left behind (live_now): the read ends, the hole is
/// filled with a cut, then the tail, on live.
do {
  let r = rec(240, [(0, 7000)], watched: true, units: 6000)  // the bean at unit 12000
  r.bean.script.append { r.bean.pageOpen = false; r.bean.more(300) }
  check(session(r, BeanSync.Again.self).description.hasPrefix("file \(r.id): the live page closed"), true)
  _ = session(r, BeanSync.Again.self)  // the hole, cut where the live stretch begins
  check(r.have, [[0, 18003]])
  _ = session(r, BeanSync.Gone.self)
  check(r.bean.transfers, [[r.id, 7000, 1], [r.id, 7000, 0], [r.id, 18003, 0]])
  check(r.reasons, ["live_now", "watched_end", "fill_hole", "fill_tail"])
  check(r.bean.logFields.first { $0["reason"] as? String == "watched_end" }!["hole_units"] as? Int64, 5000)
  check(r.have, [[0, 24003]])
  onlyReads(r.bean)
}

/// A live read not begun for the page (live_fallback, a file begun before the bean was added here) goes on when the
/// page closes, even with a hole behind it.
do {
  let r = rec(100, [(0, 1000)], watched: false)
  var refused = 0
  r.bean.onTransfer = { file, from, realtime in
    if realtime {
      r.bean.pageOpen = false; r.bean.answer(file, from, true); r.bean.more(30)
      r.bean.script = [{ throw BeanSync.Gone("done") }]
    } else { r.bean.header(file, 0xFFFF_FFFF, code: 2); refused += 1; if refused == 3 { r.bean.pageOpen = true } }
  }
  for _ in 0..<300 { r.bean.script.append {} }
  until(r)
  check(r.reasons, ["fill_tail", "fill_tail", "fill_tail", "live_fallback"])
  let p = rec(100, [], watched: true, units: 30)
  p.bean.script.append { p.bean.pageOpen = false; p.bean.more(30) }
  _ = session(p, BeanSync.Gone.self, since: (p.id + 50) * 1000)
  check(p.reasons, ["live_now"])
  check(p.have, [[5000, 5060]])
}

/// A bean that ignored the offset of the open file (starting where it is) cuts each fill of an older hole at once:
/// three tries, then realtime=1 for that file.
do {
  let r = rec(80, [(0, 100), (400, 2500)], watched: false, units: 30)
  r.bean.onTransfer = { file, _, _ in r.bean.answer(file, 0, true); r.bean.more(30) }
  for _ in 0..<3 { _ = session(r, BeanSync.Again.self) }
  _ = session(r, BeanSync.Gone.self)
  check(r.bean.transfers.prefix(3).map { $0[1] }, [100, 100, 100])
  check(r.reasons, ["fill_hole", "fill_hole", "fill_hole", "live_fallback"])
  check(r.bean.transfers[3][2], 1)
  onlyReads(r.bean)
}

/// A bean that refuses realtime=0 for the file it records (code 2, code 3, no answer, or a header and no unit in 30 s):
/// three tries, then live as before (realtime=1); the holes stay for after the stop.
for code: UInt8? in [2, 3, nil, 0] {
  let r = rec(100, [(0, 1000)], watched: false)
  r.bean.onTransfer = { file, from, realtime in
    if realtime {
      r.bean.answer(file, from, true); r.bean.more(30)
      r.bean.script = [{ throw BeanSync.Gone("done") }]
    } else if let code { r.bean.header(file, 0xFFFF_FFFF, code: code) }
  }
  for _ in 0..<300 { r.bean.script.append {} }
  until(r)  // the live guard may end a session meanwhile (Again): BeanLink connects again
  check(r.bean.transfers.map { $0[2] }, [0, 0, 0, 1], "code \(String(describing: code))")
  check(r.reasons, ["fill_tail", "fill_tail", "fill_tail", "live_fallback"])
  check(r.f.have.first!.1, 1000)
  check(r.f.have.count, 2)
}

/// A realtime=0 read of the open file slower than real time (11-08: 0.67, one unit every 30 ms) never gets to live: a
/// minute on, over a minute behind and no nearer, that file goes realtime=1 (live_fallback), its hole after the stop.
do {
  let r = rec(100, [(0, 1000)], watched: false)  // the bean at unit 5000
  r.bean.onTransfer = { file, from, realtime in
    if realtime {
      r.bean.answer(file, from, true); r.bean.more(30)
      r.bean.script = [{ throw BeanSync.Gone("done") }]
    } else { r.bean.header(file, 0xFFFF_FFFF); r.bean.units(file, Array(from..<(from + 6000)), ms: 30) }
  }
  until(r)
  check(r.reasons, ["fill_tail", "too_slow", "live_fallback"])
  check(r.bean.transfers.map { $0[2] }, [0, 1])
  let slow = r.bean.logFields.first { $0["reason"] as? String == "too_slow" }!
  check(slow["pace"] as? Double, 0.67)
  check(slow["units_s"] as? Double, 33.3)
  check(slow.keys.contains("bean_battery"), true, "the bean's side with it")
  check((5000...5100).contains(slow["hole_units"] as! Int64), true, "\(slow["hole_units"]!) units behind")
  check(r.f.have.first!.0, 0)
  check(r.f.have.count, 2, "the hole stays for after the stop")
}

/// The sync summary (ledger()) from its facts, the table Android's BeanTest reads too (fixtures/sync-ledger.json): closed
/// files wait for the stop even while the open file is read or the page is open (11-08: 3.5 h of a closed file said
/// 补传中); how long, at the rate the backlog went down lately (none measured yet, or under 6 s a minute: none said); a
/// file the bean would not give is not 已同步 (11-19).
do {
  let url = fixtureURL.deletingLastPathComponent().appendingPathComponent("sync-ledger.json")
  let table = (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any])["ledger"] as! [[String: Any]]
  for row in table {
    let i = row["in"] as! [String: Any]
    func n(_ k: String) -> Int64 { (i[k] as? NSNumber)?.int64Value ?? 0 }
    let got = BeanSync.ledger(now: n("now"), closed: n("closed"), idle: n("idle"), stuck: n("stuck"), watched: i["watched"] as? Bool ?? false,
                              live: i["live"] as? Bool ?? false, rate: (i["rate"] as? NSNumber)?.doubleValue, recording: i["recording"] as? Bool ?? true,
                              wifi: i["wifi"] as? Bool ?? false, doneKb: n("done_kb"), totalKb: n("total_kb"), kbEta: (i["kb_eta"] as? NSNumber)?.int64Value)
    check(got as NSDictionary, row["out"] as! NSDictionary, row["name"] as! String)
  }
}

/// The open file with its length known and all of it on the phone (a live header that carried a size, or a unit with the
/// end flag, kept in the state file): nothing older to fill, on from the tail; before, plan() crashed the app here
/// (PR #230 review) at every connection.
do {
  let r = rec(150, [(0, 7000)], watched: false, total: 7000)  // the bean at unit 7500
  _ = session(r, BeanSync.Gone.self)
  check(r.bean.transfers, [[r.id, 7000, 0]])
  check(r.reasons, ["fill_tail"])
}

/// A file the bean began before it was added here: live only (realtime=1), its start is not this phone's (10-14).
do {
  let r = rec(100, [], watched: false, units: 30)  // the bean at unit 5000
  _ = session(r, BeanSync.Gone.self, since: (r.id + 50) * 1000)
  check(r.bean.transfers, [[r.id, 0, 1]])
  check(r.reasons, ["live_now"])
  check(r.have, [[5000, 5030]])
}

/// Code 3 (nothing from that offset) for the file being recorded is not its end: no length, the rest still due.
do {
  let r = rec(10, [(0, 400)], watched: false)
  r.bean.onTransfer = { file, _, _ in r.bean.header(file, 0xFFFF_FFFF, code: 3) }
  _ = session(r, BeanSync.Gone.self)
  check(r.f.total, -1)
  check(r.sync.gap(r.f), 400)
}

/// 10-25 T2: live, the link drops (the phone's Bluetooth off 30 s), back: the file from where the phone lacks it on to
/// live, the bean stops; the tail on the same connection; then the app is killed before the pieces are up. The
/// recording's end still goes to the server, once, after all of it is up, and only then is the file deleted.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks"), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  let c = t0 / 1000
  bean.recording = true; bean.open = c; bean.openAt = t0; bean.list(c, 0)
  var live = 0
  bean.onTransfer = { file, from, realtime in
    if file == bean.open && live == 0 {
      live += 1
      bean.answer(file, from, realtime); bean.more(1092)
      bean.script.append { throw BeanSync.Gone("link gone") }
    } else if file == bean.open {
      bean.answer(file, from, realtime); bean.more(5688 - Int(from))
      bean.push(0x1882, [0]); bean.complete(file)
      bean.recording = false; bean.open = 0; bean.list(c, 5699 * 20)
    } else {
      bean.header(file, 5699 * Int64(Bean.unit)); bean.units(file, Array(from...5698), last: 5698); bean.complete(file)
      if from > 0 { bean.script.append { throw BeanSync.Gone("app killed") } }
    }
  }
  let since = t0 - 3_600_000
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  bean.confirmed = { sync.deletable }
  check(error(BeanSync.Gone.self) { try sync.session(since: since, steps: "") }.description, "link gone")
  bean.t += 30_000
  check(error(BeanSync.Gone.self) { try sync.session(since: since, steps: "") }.description, "app killed")
  check(bean.transfers, [[c, 0, 0], [c, 1092, 0], [c, 5687, 0]], "the tail from the last unit had: its length unknown")
  let anchor = sync.files[c]!.anchor
  check(bean.ends, [], "not yet: its pieces are not up")
  check(bean.deleted, [], "nothing off the bean before the server has it")
  let again = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)  // the app back
  bean.confirmed = { again.deletable }
  bean.script.append { for f in queue(chunks) { try FileManager.default.removeItem(at: f) }; bean.t += 1000 }  // all of it goes up
  for _ in 0..<12 { bean.script.append {} }
  _ = error(BeanSync.Gone.self) { try again.session(since: since, steps: "") }
  check(bean.ends, [anchor + 5699 * 20], "the end, once")
  check(bean.transfers.count, 3)
  check(bean.deleted, [c])
}

/// 11-23: the bean stops while a realtime=0 read of the file being recorded is still behind (from unit 0, hours of it);
/// the bean goes on sending it. The session ends at the stop with a log, and the rest is read as the closed file's
/// catch-up on the next connection (syncTotal, the device page's progress), from where the phone lacks it; each unit once.
do {
  let r = rec(600, [], watched: false)  // the bean at unit 30000, none of it here
  r.bean.onTransfer = { file, from, realtime in
    if file == r.bean.open {
      r.bean.answer(file, from, realtime); r.bean.more(300)
      r.bean.push(0x1882, [0]); r.bean.more(300)  // stopped: the read goes on
      r.bean.recording = false; r.bean.open = 0; r.bean.list(r.id, 30000 * 20)
    } else {
      check(r.sync.syncTotalKb > 0, true, "a catch-up: the device page's progress")
      r.bean.header(file, 30000 * Int64(Bean.unit)); r.bean.units(file, Array(from...29999), last: 29999); r.bean.complete(file)
    }
  }
  check(session(r, BeanSync.Again.self).description, "file \(r.id): the bean stopped, the rest as a catch-up")
  check(r.bean.logs.contains { $0.0 == "bean_xfer" && $0.1.contains("豆子停录时还没追上实时") }, true)
  _ = session(r, BeanSync.Gone.self)
  check(r.bean.transfers, [[r.id, 0, 0], [r.id, 299, 0]], "from the last unit had: its length unknown")
  check(r.bean.logs.contains { $0.0 == "bean_xfer" && $0.1.hasPrefix("补传文件 \(r.id) 开始：首单元 299") }, true)
  check(r.have, [[0, 30000]])
  check(r.sync.gap(r.f), nil)
  check(piecesIn(r.chunks).reduce(Int64(0)) { $0 + $1.n }, 30000, "each unit once")
  onlyReads(r.bean)
}

/// The bean stops while no read is on (here a refused live read's 30 s wait): the file just closed is listed anew and
/// read as a catch-up in this connection, not the next.
do {
  let r = rec(100, [(0, 5000)], watched: false)
  r.bean.onTransfer = { file, from, _ in
    if file == r.bean.open { r.bean.header(file, 0xFFFF_FFFF, code: 2); return }  // refused: liveAgain
    r.bean.header(file, 5050 * Int64(Bean.unit)); r.bean.units(file, Array(from...5049), last: 5049); r.bean.complete(file)
  }
  r.bean.script = [{}, { r.bean.push(0x1882, [0]); r.bean.recording = false; r.bean.open = 0; r.bean.list(r.id, 5050 * 20) }]
  _ = session(r, BeanSync.Gone.self)
  check(r.bean.transfers, [[r.id, 5000, 0], [r.id, 4999, 0]], "the closed file's tail in the same connection")
  check(r.have, [[0, 5050]])
  check(r.sync.gap(r.f), nil)
  onlyReads(r.bean)
}

/// The bean paused 3 min in the file it records, then on in it: the edge stays where the pause began (no backlog said
/// meanwhile), the read goes on after it in the same transfer (not too_slow, not behind by the pause), each unit once.
do {
  let r = rec(100, [(0, 5000)], watched: false, units: 1500)  // fill_tail, caught up: live at unit 6500
  var during: [[String: Any]] = []
  r.bean.script.append { r.bean.push(0x1882, [2]) }
  for _ in 0..<180 { r.bean.script.append { during.append(r.sync.owed) } }
  r.bean.script.append { r.bean.push(0x1882, [1]); r.bean.openAt += 180_000; r.bean.more(7500) }
  r.bean.script.append { during = [r.sync.owed] + during }
  _ = session(r, BeanSync.Gone.self)
  check(during.allSatisfy { $0["backlog_s"] == nil }, true, "no backlog while paused nor after: \(during.compactMap { $0["backlog_s"] })")
  check(r.bean.transfers, [[r.id, 5000, 0]], "one read across the pause")
  check(r.reasons, ["fill_tail"])
  check(r.have, [[0, 14000]])
  check((179_900...180_100).contains(r.f.latest - r.f.anchor), true, "units after it dated by the new anchor")
  check(r.f.pausedMs, 0, "the anchor past the pause: edge() by it alone")
  check(piecesIn(r.chunks).reduce(Int64(0)) { $0 + $1.n }, 9000, "each unit once")
  onlyReads(r.bean)
}

/// The pieces in the queue: start, first seq, units.
func piecesIn(_ chunks: URL) -> [(start: Int64, seq: Int64, n: Int64)] {
  queue(chunks).map { f in let a = packets(f).dropFirst(2); return (startMs(f), seqOf(a.first!), Int64(a.count)) }
}

/// #233: a bean whose units take 20.015 ms by the phone's clock (750 ppm slow, as one was for half an hour on 11-05),
/// live 30 min, the link gone 2 min, then back (the app restarted: the file's anchors from the state file), with each
/// slice the app uses (1 s in front, 20 s iOS in the background, 60 s Android with the screen off): each live piece
/// within 60 ms of when its first unit was recorded, those read on return (the 2 min and the catch-up) by the anchor
/// from before, off by what the bean drifted meanwhile (by seq × 20 ms alone the last were 1.5 s early); each piece
/// within 10 ms of where the one before ends, so the server's decoder goes on from it (audio.before()); bean_clock
/// at most once in 10 min.
for slice in [50, 1000, 3000] {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks"), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  bean.slice = slice
  bean.unitUs = 20_015; bean.openAt = t0 - 1000; bean.open = bean.openAt / 1000; bean.recording = true; bean.list(bean.open, 0)
  var n = 90_000
  bean.onTransfer = { file, from, realtime in bean.answer(file, from, realtime); bean.more(n) }
  let one = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  _ = error(BeanSync.Gone.self) { try one.session(since: 0, steps: "") }
  let moves = one.files[bean.open]!.anchors.count
  check((100...300).contains(moves), true, "1.35 s in steps of 5–9 ms: \(moves)")
  check((1...3).contains(bean.logs.filter { $0.0 == "bean_clock" }.count), true, "bean_clock \(bean.logs.filter { $0.0 == "bean_clock" }.count)")
  bean.t += 120_000; n = 12_000
  let again = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  check(again.files[bean.open]!.anchors.map { [$0.0, $0.1] }, one.files[bean.open]!.anchors.map { [$0.0, $0.1] }, "kept in the state file")
  _ = error(BeanSync.Gone.self) { try again.session(since: 0, steps: "") }
  check(bean.transfers, [[bean.open, 0, 0], [bean.open, 90_000, 0]])
  let ps = piecesIn(chunks)
  check(ps.reduce(Int64(0)) { $0 + $1.n }, 102_000, "each unit once")
  var worst: Int64 = 0, back: Int64 = 0, end: Int64 = 0
  for p in ps {
    let off = abs(p.start - (bean.openAt + p.seq * bean.unitUs / 1000))
    if (90_000..<102_000).contains(p.seq) { back = max(back, off) } else { worst = max(worst, off) }
    check(end == 0 || abs(p.start - end) < 10, true, "slice \(slice): piece at \(p.seq) \(p.start - end) ms after the one before")
    end = p.start + p.n * 20
  }
  check(worst <= 60, true, "slice \(slice): live pieces within 60 ms (a minute of 750 ppm) of their time: \(worst) ms")
  check(back <= 250, true, "slice \(slice): read on return within 0.25 s: \(back) ms")
  print("drift check, slice \(slice / 50) s: live \(worst) ms, on return \(back) ms, \(ps.count) pieces")
}

/// A hole of the file being recorded filled later (#230, #187) is dated by the anchors in force at its units, not the
/// latest: each piece by one of them.
do {
  let a = t0 - 80_000
  let r = rec(80, [(0, 1000), (2000, 4000)], watched: false, units: 1500, anchors: [(1525, a + 300), (2500, a + 900)])
  _ = session(r, BeanSync.Again.self)
  check(r.have, [[0, 4000]])
  let ps = piecesIn(r.chunks)
  check(ps.reduce(Int64(0)) { $0 + $1.n }, 1000)
  for p in ps {
    check(p.start, (p.seq < 1525 ? a : a + 300) + p.seq * 20, "unit \(p.seq)")  // 1525: inside a 50-unit slice
    check(p.seq < 1525 && p.seq + p.n > 1525, false, "a piece across 1525")
  }
  check(r.f.at(2600), a + 900 + 2600 * 20)
}

/// A closed file read live only, its length never come (11-19: four code 2s asked at the unit the phone had it to, then
/// given up; the review: past its end): asked from a unit the phone has, the header says its length, all of it is
/// here, and it goes off the bean as a whole one.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000, n: Int64 = 3000
  bean.list(a, n * 20)
  try! "{\"\(a)\":{\"a\":\(a * 1000),\"t\":-1,\"r\":0,\"h\":[[0,\(n)]]}}".write(to: state, atomically: true, encoding: .utf8)
  bean.onTransfer = { file, from, _ in  // past its end: refused
    if from >= n { bean.header(file, 0, code: 2); return }
    bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 20)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.confirmed = { sync.deletable }
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }  // cut at the header: all here
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers, [[a, n - 1, 0]], "from its last unit on the phone: its length, no code 2")
  check(bean.deleted, [a], "whole: off the bean")
}

/// A closed file read live only, shorter on the bean than the phone has (11-08: live had 14,340 units, the bean's file
/// 12,000): the unit before the phone's end is refused (code 2), not a try; asked from unit 0, the header says its
/// length, the phone has it all: cut at once, whole, off the bean.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000, had: Int64 = 3000, n: Int64 = 2000
  bean.list(a, had * 20)  // stale listing too: still exercise the code 2 fallback
  try! "{\"\(a)\":{\"a\":\(a * 1000),\"t\":-1,\"h\":[[0,\(had)]]}}".write(to: state, atomically: true, encoding: .utf8)
  bean.onTransfer = { file, from, _ in  // past its end: refused
    if from >= n { bean.header(file, 0, code: 2); return }
    bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 20)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.confirmed = { sync.deletable }
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }  // cut at the header: all here
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers, [[a, had - 1, 0], [a, 0, 0]], "refused at its end, then from unit 0 for its length")
  check(bean.deleted, [a], "whole: off the bean")
  check(bean.logs.contains { $0.1.contains("取不到") }, false, "not given up")
  check((bean.logFields.last { $0["cut"] as? Bool == true }?["units"] as? Int) ?? -1, 0, "cut at the header, nothing sent again")
}

// A transient interface change can recover, a lost hotspot must end the retry loop.
do {
  var ticks = 0
  check(Bean.canRetrySocket(onHotspot: { true }, wait: { ticks += 1 }), true)
  check(ticks, 0)
  check(Bean.canRetrySocket(onHotspot: { ticks == 3 }, wait: { ticks += 1 }), true)
  check(ticks, 3)
  ticks = 0
  check(Bean.canRetrySocket(onHotspot: { false }, wait: { ticks += 1 }), false)
  check(ticks, 6)
}

// A short list entry is a hint for a header probe, never grounds for deletion.
// Read the newer missing audio before reconnecting just to verify an old length.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000, b = a + 120
  bean.list(a, 40_000); bean.list(b, 2000)
  try! "{\"\(a)\":{\"a\":\(a * 1000),\"t\":-1,\"h\":[[0,3000]]}}".write(to: state, atomically: true, encoding: .utf8)
  bean.onTransfer = { file, from, _ in
    let n: Int64 = file == a ? 2000 : 100
    bean.header(file, n * Int64(Bean.unit))
    bean.units(file, Array(from..<n), last: n - 1); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 30)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.confirmed = { sync.deletable }
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers, [[b, 0, 0], [a, 1999, 0]], "missing audio before the length probe")
}

// The bean claims 9000 units but answers the last two with sequence zero twice.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0), a = (t0 - 600_000) / 1000
  bean.list(a, 180_000)
  try! "{\"\(a)\":{\"a\":\(a * 1000),\"t\":9000,\"h\":[[0,8998]]}}".write(to: state, atomically: true, encoding: .utf8)
  bean.onTransfer = { file, _, _ in
    bean.header(file, 9000 * Int64(Bean.unit)); bean.units(file, [0, 0]); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 40)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: dir.appendingPathComponent("chunks"), io: bean)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers, Array(repeating: [a, 8998, 0], count: 3))
  check(sync.gap(sync.files[a]!), 8998)
  check(sync.files[a]!.wait > bean.now(), true)
  check(bean.deleted, [])
}

/// A read that brings units new to the phone clears its tries (the review: ten slow reads, each with some, made a file
/// wait a day): 9 tries saved, a short read with new units, then the rest the same day.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000, n: Int64 = 3000
  bean.list(a, n * 20)
  try! "{\"\(a)\":{\"a\":\(a * 1000),\"t\":\(n),\"n\":9,\"h\":[[0,1000]]}}".write(to: state, atomically: true, encoding: .utf8)
  var short = true
  bean.onTransfer = { file, from, _ in
    bean.header(file, n * Int64(Bean.unit))
    if short { short = false; bean.units(file, Array(from..<from + 100), ms: 1) } else { bean.units(file, Array(from..<n), last: n - 1, ms: 1) }
    bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 20)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: dir.appendingPathComponent("chunks"), io: bean)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers, [[a, 1000, 0], [a, 1100, 0]], "short with new units, then the rest")
  check(sync.gap(sync.files[a]!), nil, "all of it on the phone")
}

/// A closed file the bean refuses (code 2) four times running, then gives (11-19: four in 0.27 s, then never asked for
/// again): each ask waits longer than the one before, and it is read whole after.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000, n: Int64 = 3000
  bean.list(a, n * 20)
  var refusals = 4, asked: [Int64] = []
  bean.onTransfer = { file, from, _ in
    asked.append(bean.t)
    if refusals > 0 { refusals -= 1; bean.header(file, 0, code: 2); return }
    bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1, ms: 1); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 20)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers.count, 5, "four refused, then read")
  check(sync.gap(sync.files[a]!), nil, "all of it on the phone")
  check(zip(asked, asked.dropFirst()).map { $1 - $0 }, [200, 400, 600, 800], "a pause that grows")
}

/// A state file from before, a file given up for good in it ("r": 4, 11-19's): read again after the update.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000, n: Int64 = 3000
  bean.list(a, n * 20)
  try! "{\"\(a)\":{\"a\":\(a * 1000),\"t\":\(n),\"r\":4,\"h\":[[0,1000]]}}".write(to: state, atomically: true, encoding: .utf8)
  bean.onTransfer = { file, from, _ in
    bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1, ms: 1); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 20)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: dir.appendingPathComponent("chunks"), io: bean)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers, [[a, 1000, 0]], "asked for again")
  check(sync.gap(sync.files[a]!), nil)
}

/// Back on BLE after a fast transfer (11-23 11:24: 5,555 s left said 48 s, by Wi-Fi's speed; BLE then cut every 30 s
/// at a stretch the phone had, so no read was long enough to be measured): the estimate is how fast the backlog went
/// down over the last minutes on BLE, reconnects and all.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  let a = (t0 - 2_000_000) / 1000, b = (t0 - 1_000_000) / 1000, n: Int64 = 50_000
  bean.list(a, 3000 * 20); bean.list(b, n * 20); bean.wifiAsk = true; bean.wifiIgnore = [b: 6]  // its ask, 3 new sockets', 2 asks again
  // b: holes of 1,000 units (20 s), each before a stretch of 1,500 the phone has
  let have = (0..<20).map { "[\($0 * 2500 + 1000),\(($0 + 1) * 2500)]" }.joined(separator: ",")
  try! "{\"\(b)\":{\"a\":\(b * 1000),\"t\":\(n),\"r\":0,\"h\":[\(have)]}}".write(to: state, atomically: true, encoding: .utf8)
  bean.onTransfer = { file, from, _ in
    if file == a { bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file); return }
    bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<(from + 1000)), ms: 10)  // twice real time, cut at the stretch
  }
  bean.script = Array(repeating: {}, count: 200)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: dir.appendingPathComponent("chunks"), io: bean)
  let wifi = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(wifi.description.contains("没回音"), true, wifi.description)
  check(sync.gap(sync.files[a]!), nil, "a over Wi-Fi, at 20 times real time")
  for _ in 0..<12 {
    bean.t += 2500  // a new connection
    _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  }
  check(bean.transfers.last!, [b, Int64(11 * 2500), 0], "b's holes one a connection over BLE")
  let last = bean.reports.last!
  let s = last["backlog_s"] as! Int64, eta = last["backlog_eta_s"] as? Int64 ?? 0
  // 20 s of audio a connection: 10 s of units at twice real time, 2.5 s to connect again
  check((1.4...1.8).contains(Double(s) / Double(max(1, eta))), true, "\(s) s left in \(eta) s")
}

/// The server's coverage (GET /api/coverage; the owner, 11-23: audio from the first bind on is the account's, whichever
/// phone sent it). A file the server has whole is not read, only its last unit for its length, and goes off the bean;
/// one it has half of is read from where it lacks; one begun before the first bind is not read, though after this phone's
/// own bind; two another phone dated 2 s later and 2 s earlier: only their ends read again, 4 s in from the spans.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let n: Int64 = 3000, ms = n * 20
  let old = (t0 - 3_500_000) / 1000, a = (t0 - 3_000_000) / 1000, b = (t0 - 2_000_000) / 1000
  let c = (t0 - 1_000_000) / 1000, d = (t0 - 500_000) / 1000
  for f in [old, a, b, c, d] { bean.list(f, ms) }
  let bind = a * 1000 - 1000  // after old began; this phone's own bind (since) before it
  bean.cover = { _, _ in (bind, [(a * 1000 - 5000, a * 1000 + ms + 5000), (b * 1000 - 5000, b * 1000 + ms / 2 + 4000),
                                 (c * 1000 + 2000, c * 1000 + ms + 2000), (d * 1000 - 2000, d * 1000 + ms - 2000)]) }
  bean.onTransfer = { file, from, _ in
    bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1, ms: 1); bean.complete(file)
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.confirmed = { sync.deletable }
  for _ in 0..<8 { bean.script = Array(repeating: {}, count: 20); try? sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers, [[b, n / 2 - 1, 0], [c, 0, 0], [d, 2699, 0], [a, n - 1, 0], [c, 2900, 0], [d, 0, 0]],
        "b's second half; c its first 6 s, d its last 6 s; a its length only; then the margins left: c's last 2 s, d's first 2 s")
  check(bean.coverAsks.count, 1, "once, not each connection")
  check(bean.coverAsks[0][0] <= old * 1000 && bean.coverAsks[0][1] >= d * 1000 + ms, true, "all the closed files")
  check(bean.deleted, [a], "whole on the server: off the bean; what b, c, d lacked still queued here")
  check(bean.logFields.filter { $0["coverage"] as? Bool == true }.count, 1)
  check(bean.logs.filter { $0.0 == "bean_coverage" }.count, 1)
  check(bean.logFields.first { $0["had_s"] != nil }?["had_s"] as? Int64, (n + n / 2 + 2 * (n - 400)) * 20 / 1000)
}

/// No coverage (offline, or a server without GET /api/coverage: 404): as before, every file since this phone's bind read
/// whole, none deleted while its pieces wait to go up; said once.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let n: Int64 = 3000, a = (t0 - 3_000_000) / 1000
  bean.list(a, n * 20)
  bean.onTransfer = { file, from, _ in
    bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1, ms: 1); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 20)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.confirmed = { sync.deletable }
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  bean.t += 300_000; bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.coverAsks.count, 2, "asked again 5 min on")
  check(bean.transfers, [[a, 0, 0]])
  check(bean.deleted, [], "nothing deleted by a coverage that did not come")
  check(bean.logs.filter { $0.0 == "bean_coverage" }.count, 1, "said once")
}

/// What the server lacks is read, however short each stretch (#413's and #414's reviews: these were taken as had and the
/// file deleted unread): 3 s missing mid-file, 3.5 s at each end, a 7 s file of which it has 0.2 s (3 %), 3.9 s of every
/// 10 s (61 %), 3.9 s of every 5 s (22 %).
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let f = (0..<Int64(5)).map { (t0 - 3_000_000 + $0 * 100_000) / 1000 }
  let ms: [Int64] = [60_000, 60_000, 7000, 60_000, 60_000]
  for (k, x) in f.enumerated() { bean.list(x, ms[k]) }
  let at = f.map { $0 * 1000 }
  var spans: [(Int64, Int64)] = [(at[0], at[0] + 28_500), (at[0] + 31_500, at[0] + 60_000), (at[1] + 3500, at[1] + 56_500), (at[2] + 3400, at[2] + 3600)]
  for k in 0..<Int64(6) { spans.append((at[3] + k * 10_000, at[3] + k * 10_000 + 6100)) }
  for k in 0..<Int64(12) { spans.append((at[4] + k * 5000, at[4] + k * 5000 + 1100)) }
  let bind = at[0] - 1000, had = spans
  bean.cover = { _, _ in (bind, had) }
  bean.onTransfer = { file, from, _ in
    let n = ms[f.firstIndex(of: file)!] / 20
    bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1, ms: 1); bean.complete(file)
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.confirmed = { sync.deletable }
  for _ in 0..<8 { bean.script = Array(repeating: {}, count: 20); try? sync.session(since: t0 - 3_600_000, steps: "") }
  for (k, x) in f.enumerated() { check(bean.transfers.contains { $0[0] == x && $0[1] < ms[k] / 20 - 1 }, true, "file \(k) read, not its length only") }
  check(bean.deleted, [], "none deleted unread")
}

/// Files over 31 days apart: asked in parts of 31 days at most (the server's limit, a 400 past it), both had.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let n: Int64 = 3000, ms = n * 20
  let a = (t0 - 40 * 86_400_000) / 1000, b = (t0 - 3_000_000) / 1000
  for x in [a, b] { bean.list(x, ms) }
  bean.cover = { _, _ in (a * 1000 - 10_000, [(a * 1000 - 5000, a * 1000 + ms + 5000), (b * 1000 - 5000, b * 1000 + ms + 5000)]) }
  bean.onTransfer = { file, from, _ in
    bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1, ms: 1); bean.complete(file)
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.confirmed = { sync.deletable }
  for _ in 0..<4 { bean.script = Array(repeating: {}, count: 20); try? sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.coverAsks.count, 2, "two parts")
  check(bean.coverAsks.allSatisfy { $0[1] - $0[0] <= 31 * 86_400_000 }, true, "each 31 days at most")
  check(bean.transfers, [[a, n - 1, 0], [b, n - 1, 0]], "both had: their length only")
  check(bean.deleted, [a, b])
}

/// Rebinding starts at "now". A delayed first-bind reply must update the ledger during the same live read.
do {
  let dir = tmp(), bean = FakeBean(t0)
  let old = t0 / 1000 - 3600, live = t0 / 1000
  bean.list(old, 120_000); bean.list(live, 0); bean.recording = true; bean.open = live
  bean.holdCover = true
  bean.cover = { _, _ in (old * 1000, []) }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.onTransfer = { file, _, _ in
    bean.header(file, 0xFFFF_FFFF)
    bean.units(file, Array(0..<350))
    bean.coverWork.forEach { $0() }; bean.coverWork = []
    bean.script.append {
      check(sync.owed["backlog_s"] as? Int64, 120, "first bind during live")
      check(sync.owed["backlog_held"] as? String, "recording")
      throw BeanSync.Gone("link dropped")
    }
  }
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0, steps: "") }
  check(bean.transfers.map { $0[0] }, [live])
  check(bean.coverAsks.count, 1)
}

/// The coverage asked off the link's thread (11-24: a request held it up to 10 s, twice, iOS then suspended the app):
/// the file being recorded is read live while it is asked; the backlog waits for its first answer (what the server has
/// is not read), then the file the server has whole is read for its length only and goes off the bean.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  bean.holdCover = true
  let n: Int64 = 3000, ms = n * 20, a = (t0 - 3_000_000) / 1000, o = (t0 - 10_000) / 1000
  bean.list(a, ms); bean.list(o, 0); bean.recording = true; bean.open = o
  bean.cover = { _, _ in (a * 1000 - 1000, [(a * 1000 - 5000, a * 1000 + ms + 5000)]) }
  bean.onTransfer = { file, from, _ in
    if file == o { bean.header(o, 0xFFFF_FFFF); bean.units(o, Array(from..<(from + 50))); bean.script.append { throw BeanSync.Gone("link dropped") }; return }
    bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1, ms: 1); bean.complete(file)
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.confirmed = { sync.deletable }
  bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers.first?[0], o, "live while the coverage is asked")
  check(bean.coverAsks.count, 0, "its answer not in yet")
  bean.recording = false; bean.open = 0; bean.listed.removeAll { $0.0 == o }; bean.transfers = []
  bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers, [], "the backlog waits for the first answer")
  bean.coverWork.forEach { $0() }; bean.coverWork = []
  for _ in 0..<3 { bean.script = Array(repeating: {}, count: 20); try? sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.coverAsks.count, 1)
  check(bean.transfers, [[a, n - 1, 0]], "had on the server: its length only")
  check(bean.deleted, [a])
}

/// cover()'s margins last (11-24: each old file's first and last 4 s, which the server has, read before hours it
/// lacked): x lacks only those, y a hole mid-file too. y's hole is read first (x only for its length), then, nothing
/// else lacking, the margins on BLE; once those pieces are up, both whole: off the bean.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let n: Int64 = 6000, ms = n * 20, x = (t0 - 3_000_000) / 1000, y = (t0 - 2_000_000) / 1000
  bean.list(x, ms); bean.list(y, ms)
  bean.cover = { _, _ in (x * 1000 - 1000, [(x * 1000, x * 1000 + ms), (y * 1000, y * 1000 + 20_000), (y * 1000 + 40_000, y * 1000 + ms)]) }
  bean.onTransfer = { file, from, _ in
    bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1, ms: 1); bean.complete(file)
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  bean.confirmed = { sync.deletable }
  for _ in 0..<8 { bean.script = Array(repeating: {}, count: 20); try? sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers, [[x, n - 201, 0], [y, 799, 0], [x, 0, 0], [y, 0, 0], [y, n - 200, 0]],
        "x its length (its last 4 s on the way), y's hole with its margins (from the unit before: its length), then each margin left")
  check(bean.deleted, [], "pieces not up yet")
  for f in queue(chunks) { try FileManager.default.removeItem(at: f) }
  bean.script = Array(repeating: {}, count: 20); try? sync.session(since: t0 - 3_600_000, steps: "")
  check(bean.deleted, [x, y], "margins read: whole, off the bean")
}

/// Over Wi-Fi cover()'s margins are not read (the bean sends on to the end): a lacks only its first and last 200 units,
/// which the server has, b a hole of 500 it lacks. b is read, then Wi-Fi ends, a's margins left to BLE.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000, b = (t0 - 300_000) / 1000
  bean.list(a, 60_000); bean.list(b, 60_000)
  try! "{\"\(a)\":{\"a\":\(a * 1000),\"t\":3000,\"r\":0,\"h\":[[200,2800]],\"p\":[]},\"\(b)\":{\"a\":\(b * 1000),\"t\":3000,\"r\":0,\"h\":[[500,3000]],\"p\":[]}}"
    .write(to: state, atomically: true, encoding: .utf8)
  bean.cover = { _, _ in (a * 1000 - 1000, [(a * 1000, a * 1000 + 60_000)]) }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.onTransfer = { file, from, _ in
    guard bean.onWifi else { bean.script.insert({ throw BeanSync.Gone("link dropped") }, at: 0); return }  // BLE: the coverage only
    bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  bean.transfers = []; bean.wifiAsk = true; bean.script = Array(repeating: {}, count: 40)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("都取到了"), true, again.description)
  check(bean.transfers, [[b, 0, 0]], "a's margins not over Wi-Fi")
}

/// Wi-Fi waits for the first coverage too (the review of #428: tapped while it was asked, the hotspot went on a file the
/// server had whole): nothing read meanwhile; once it is in, nothing over Wi-Fi, then on BLE its length only, off the bean.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  bean.holdCover = true
  let n: Int64 = 3000, ms = n * 20, a = (t0 - 3_000_000) / 1000
  bean.list(a, ms)
  bean.cover = { _, _ in (a * 1000 - 1000, [(a * 1000 - 5000, a * 1000 + ms + 5000)]) }
  bean.onTransfer = { file, from, _ in
    check(bean.onWifi, false, "nothing over Wi-Fi: the server has it")
    bean.header(file, n * Int64(Bean.unit)); bean.units(file, Array(from..<n), last: n - 1, ms: 1); bean.complete(file)
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.confirmed = { sync.deletable }
  bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  bean.wifiAsk = true; bean.script = Array(repeating: {}, count: 5)  // tapped while it is asked
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers, [], "nothing read while the coverage is asked")
  bean.coverWork.forEach { $0() }; bean.coverWork = []
  for _ in 0..<3 { bean.script = Array(repeating: {}, count: 20); try? sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.transfers, [[a, n - 1, 0]], "on BLE its length only")
  check(bean.deleted, [a])
}

/// Over Wi-Fi no margins of a file of unknown length either (the review of #428: hole() has one in it always, so Wi-Fi
/// went on the oldest file from its start): a and u lack only the margins the server has; nothing over Wi-Fi.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000, u = (t0 - 300_000) / 1000
  bean.list(a, 60_000); bean.list(u, 60_000)
  try! "{\"\(a)\":{\"a\":\(a * 1000),\"t\":3000,\"r\":0,\"h\":[[200,2800]],\"p\":[]},\"\(u)\":{\"a\":\(u * 1000),\"t\":-1,\"r\":0,\"h\":[[200,2800]],\"p\":[]}}"
    .write(to: state, atomically: true, encoding: .utf8)
  bean.cover = { _, _ in (a * 1000 - 1000, [(a * 1000, a * 1000 + 60_000), (u * 1000, u * 1000 + 60_000)]) }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.onTransfer = { file, from, _ in
    guard bean.onWifi else { bean.script.insert({ throw BeanSync.Gone("link dropped") }, at: 0); return }  // BLE: the coverage only
    bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 5)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  bean.transfers = []; bean.wifiAsk = true; bean.script = Array(repeating: {}, count: 40)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("都取到了"), true, again.description)
  check(bean.transfers, [], "margins left to BLE")
}

/// Any read ends 30 s after its last unit: here a live read caught up when the bean stops, which then sends nothing more
/// (no 1A/0A). The live guard is off once stopped (liveFile 0) and #408's end is for a read still behind; before, the
/// session waited on with no end.
do {
  let r = rec(100, [(0, 5000)], watched: false, units: 1500)  // fill_tail, caught up: live at unit 6500
  var stopped: Int64 = 0
  r.bean.script = [{ r.bean.push(0x1882, [0]); r.bean.recording = false; r.bean.open = 0; r.bean.list(r.id, 6500 * 20); stopped = r.bean.t }]
    + Array(repeating: {}, count: 60)
  check(session(r, BeanSync.Again.self).description, "file \(r.id): no audio for 30 s")
  check(r.bean.t - stopped <= 31_000, true, "ended \(r.bean.t - stopped) ms after the stop")
  check(r.have, [[0, 6500]])
  onlyReads(r.bean)
}

/// Paused over 30 s, then stopped: the pause is no silence of the read's 30 s, the end comes 30 s after the stop less
/// the silence before the pause (the review: at once before).
do {
  let r = rec(100, [(0, 5000)], watched: false, units: 1500)
  var stopped: Int64 = 0
  r.bean.script = [{ r.bean.push(0x1882, [2]) }] + Array(repeating: {}, count: 45)
    + [{ r.bean.push(0x1882, [0]); r.bean.recording = false; r.bean.open = 0; r.bean.list(r.id, 6500 * 20); stopped = r.bean.t }]
    + Array(repeating: {}, count: 60)
  check(session(r, BeanSync.Again.self).description, "file \(r.id): no audio for 30 s")
  check((25_000...31_000).contains(r.bean.t - stopped), true, "ended \(r.bean.t - stopped) ms after the stop")
}

/// The same with a unit 20 s into the pause (a read from behind still bringing stored units): only the silence since
/// that unit is the pause's, the end still 30 s after the stop (the second review: 51 s, the whole pause added).
do {
  let r = rec(100, [(0, 5000)], watched: false, units: 1500)
  var stopped: Int64 = 0
  r.bean.script = [{ r.bean.push(0x1882, [2]) }] + Array(repeating: {}, count: 20) + [{ r.bean.units(r.id, [6500]) }]
    + Array(repeating: {}, count: 40)
    + [{ r.bean.push(0x1882, [0]); r.bean.recording = false; r.bean.open = 0; r.bean.list(r.id, 6501 * 20); stopped = r.bean.t }]
    + Array(repeating: {}, count: 60)
  check(session(r, BeanSync.Again.self).description, "file \(r.id): no audio for 30 s")
  check((25_000...31_000).contains(r.bean.t - stopped), true, "ended \(r.bean.t - stopped) ms after the stop")
}

/// The review's D: a file read live only after `tries` realtime=0 misses (here refusals) is read at realtime=0 again
/// once 10 min have gone since the last; before, never again until the app restarted.
do {
  let r = rec(100, [(0, 5000)], watched: false)
  r.bean.onTransfer = { file, from, realtime in
    if !realtime { r.bean.header(file, 0xFFFF_FFFF, code: 2); return }  // refused
    r.bean.answer(file, from, realtime); r.bean.more(50)
  }
  for _ in 0..<10 where !r.bean.transfers.contains(where: { $0[2] == 1 }) {
    r.bean.script = Array(repeating: {}, count: 40); _ = try? r.sync.session(since: 0, steps: "")
  }
  check(r.bean.transfers.map { $0[2] }, [0, 0, 0, 1], "three refused, then live only")
  r.bean.script = Array(repeating: {}, count: 40); _ = try? r.sync.session(since: 0, steps: "")
  check(r.bean.transfers.last![2], 1, "within 10 min: live only still")
  r.bean.t += BeanSync.fillMs
  r.bean.script = Array(repeating: {}, count: 40); _ = try? r.sync.session(since: 0, steps: "")
  check(r.bean.transfers.suffix(2).map { $0[2] }, [0, 1], "10 min on: realtime=0 once, refused, then live only again")
  check(Array(r.reasons.suffix(2)), ["fill_hole", "live_fallback"])
}

/// The chip while read live only goes by the count, not fallback()'s 10 min: 11 min into one live read it still says
/// 等停录后补 (held: recording), not 补传中 with no ETA (the review: held null after 10 min, till the next reconnect).
do {
  let r = rec(100, [(0, 5000)], watched: false)
  r.bean.onTransfer = { file, from, realtime in
    if !realtime { r.bean.header(file, 0xFFFF_FFFF, code: 2); return }  // refused
    r.bean.answer(file, from, realtime); r.bean.more(50)
  }
  for _ in 0..<10 where !r.bean.transfers.contains(where: { $0[2] == 1 }) {
    r.bean.script = Array(repeating: {}, count: 40); _ = try? r.sync.session(since: 0, steps: "")
  }
  var held: [String] = []
  r.bean.script = (0..<700).map { i in { r.bean.more(50); if i % 100 == 99 { held.append("\(r.sync.sync["held"]!)") } } }
  _ = try? r.sync.session(since: 0, steps: "")
  check(r.bean.transfers.last![2], 1, "one live read")
  check(held, Array(repeating: "recording", count: 7))
}

/// A relaunch closes a leftover hotspot. Neither that connection nor later ones start recording.
do {
  let dir = tmp(), state = dir.appendingPathComponent("state.json"), chunks = dir.appendingPathComponent("chunks")
  let since = t0 - 3_600_000, a = (t0 - 600_000) / 1000
  let bean = FakeBean(t0)
  bean.list(a, 60_000); bean.wifiAsk = true
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  var killed: (open: Bool, fastAt: Int64)?
  bean.onJoin = { killed = bean.kept }  // the app killed here, joining the hotspot
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 40)
  _ = error(BeanSync.Again.self) { try sync.session(since: since, steps: "") }
  check(killed!.open, true, "the hotspot asked for: kept")
  check((t0...t0 + 10_000).contains(killed!.fastAt), true, "the fast transfer under way: kept with when it began")
  _ = error(BeanSync.Gone.self) { try sync.session(since: since, steps: "") }  // Bluetooth back: 1A/02, done
  check(bean.kept.open, false); check(bean.kept.fastAt, 0, "done: nothing kept")

  func relaunch(_ k: (open: Bool, fastAt: Int64)) -> BeanSync {
    bean.kept = k; bean.sent = []; bean.starts = 0; bean.startable = true; bean.recording = false; bean.open = 0
    return BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  }
  let cmds = { bean.sent.map { Int($0[5]) << 8 | Int($0[6]) } }
  var again = relaunch(killed!)
  bean.script = [{}, { throw BeanSync.Again(description: "a stalled read") }]  // the app's own reconnect
  _ = error(BeanSync.Again.self) { try again.session(since: since, steps: "") }
  check(cmds().prefix(4), [0x2E01, 0x0101, 0x01A6, 0x1A02], "the hotspot off first")
  check(bean.starts, 0, "killed in a fast transfer: no start on the first connection")
  check(bean.kept.open, false); check(bean.kept.fastAt, 0)
  bean.script = [{}]
  _ = error(BeanSync.Gone.self) { try again.session(since: since, steps: "") }  // a new connection, the link not lost before
  check(bean.starts, 0, "still idle after reconnect")
  check(cmds().filter { $0 == 0x1A02 }.count, 1)

  again = relaunch((false, bean.t - 60_000)); bean.script = [{}]  // killed at the tap (no hotspot yet)
  _ = error(BeanSync.Gone.self) { try again.session(since: since, steps: "") }
  check(bean.starts, 0)
  again = relaunch(bean.kept); bean.script = [{}]  // relaunched again, the prefs as left: the mark was used once
  _ = error(BeanSync.Gone.self) { try again.session(since: since, steps: "") }
  check(bean.starts, 0, "the mark used once")
  again = relaunch((false, bean.t - 60_000)); bean.script = [{}]
  bean.t += 1_800_000  // the bean first comes 30 min after the relaunch (out of range meanwhile)
  _ = error(BeanSync.Gone.self) { try again.session(since: since, steps: "") }
  check(bean.starts, 0, "still idle after 30 min")

  again = relaunch((false, 0)); bean.script = [{}]  // a plain relaunch, nothing kept: still idle
  _ = error(BeanSync.Gone.self) { try again.session(since: since, steps: "") }
  check(bean.starts, 0); check(cmds().contains(0x1A02), false)
  again = relaunch((true, bean.t - 1_800_000 - 1)); bean.script = [{}]  // one begun over 30 min ago
  _ = error(BeanSync.Gone.self) { try again.session(since: since, steps: "") }
  check(bean.starts, 0, "over 30 min: stays idle"); check(cmds().contains(0x1A02), true, "the hotspot still off first")

  // SU-866 (12-15 17:43): the first connection after the kill, a tap while BLE reads the backlog: the read stops (Again),
  // and the reconnect it makes is the tap's, no start on it (the bean recording would skip the fast transfer)
  again = relaunch((false, bean.t - 60_000))
  let b = (bean.t - 300_000) / 1000
  bean.list(b, 60_000)
  var tapped = false
  bean.onTransfer = { file, from, _ in
    bean.header(file, 3000 * Int64(Bean.unit))
    if !tapped { tapped = true; bean.units(file, Array(from..<from + 10), last: 2999, ms: 1); bean.wifiAsk = true; return }
    bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file)
  }
  bean.script = Array(repeating: {}, count: 40)
  let joins = bean.joins.count
  _ = error(BeanSync.Again.self) { try again.session(since: since, steps: "") }
  check(tapped, true, "a BLE read under way at the tap"); check(bean.starts, 0)
  bean.script = Array(repeating: {}, count: 40)
  _ = error(BeanSync.Again.self) { try again.session(since: since, steps: "") }
  check(bean.starts, 0, "the tap's connection: no start")
  check(bean.joins.count, joins + 1, "the fast transfer, not skipped for a recording bean")
}

// the debug interface (SU-710): the stop of a recording only while it is asked for (BeanSync.stopping)
check(Bean.hex(Bean.stopFrame()), "08ee00000018820b00009b")
check([Bean.allowed(Bean.stopFrame()), Bean.allowed(Bean.stopFrame(), stop: true)], [false, true])
check(Bean.allowed(made(0x18, 0x82, [2]), stop: true), false, "never a pause")

BeanDebug.on = true  // the interface open (Recorder's debug("on")) for what follows

/// The debug interface's reads (SU-710): over Wi-Fi from a unit the phone has, to a unit, nothing uploaded, though
/// nothing of it lacks; over BLE from a unit to a unit, what the phone lacked of it uploaded; neither a try.
do {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks"), state = dir.appendingPathComponent("state.json")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000)
  try! "{\"\(a)\":{\"a\":\(a * 1000),\"t\":3000,\"h\":[[0,2000]],\"p\":[]}}".write(to: state, atomically: true, encoding: .utf8)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  bean.onTransfer = { file, from, _ in bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<3000), last: 2999, ms: 1); bean.complete(file) }
  BeanDebug.ask(["do": "read", "file": a, "from": 1000, "to": 1999, "via": "wifi", "upload": false])
  bean.script = Array(repeating: {}, count: 40)
  var again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("调试读到了单元 1999"), true, again.description)
  check(bean.transfers, [[a, 1000, 0]], "from the unit asked for, not the phone's first lack (2000)")
  check(bean.joins.count, 1)
  check(queue(chunks).isEmpty, true, "upload false: nothing written")
  check(sync.files[a]!.have.map { [$0.0, $0.1] }, [[0, 2000]])
  check(sync.wifiStep?["end"] as? String, "part", "not all: nothing starts the bean after it")
  check(bean.logs.contains { $0.0 == "bean_debug" && $0.1.contains("Wi-Fi 读文件 \(a) 单元 1000 起到 1999，不上传") }, true)
  check(BeanDebug.queued, 0)

  BeanDebug.ask(["do": "read", "file": a, "from": 1500, "to": 2499, "via": "ble"])
  bean.script = Array(repeating: {}, count: 40)
  again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("the rest is here already"), true, again.description)
  check(bean.transfers.last!, [a, 1500, 0], "over BLE from the unit asked for, before the backlog's own")
  let got = queue(chunks).flatMap { packets($0).dropFirst(2) }.map(seqOf)
  check(got == Array(2000..<2500), true, "what the phone lacked of it, once: \(got.first ?? -1)..\(got.last ?? -1)")
  check(sync.files[a]!.tries, 0, "no try")
  check(bean.logs.contains { $0.1.contains("仍不全") }, false)
}

/// The knobs (SU-710): a stall after 2 s over Wi-Fi, no new hotspot after it whatever `reopens` says.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  check(BeanDebug.set(["stall_s": 2, "reopens": 3])["stall_s"] as? Int64, 2)
  bean.onTransfer = { file, from, _ in bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<1200), ms: 1) }
  BeanDebug.ask(["do": "read", "file": a, "from": 100, "via": "wifi"])
  bean.script = Array(repeating: {}, count: 40)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("2 s 没收到单元"), true, again.description)
  check(bean.logs.contains { $0.0 == "bean_wifi_stall" && $0.1.contains("结束快传") }, true, "no new hotspot for a debug read")
  check(sync.wifiStep?["step"] as? String, "back")
  BeanDebug.reset()
  check(BeanDebug.flags["stall_s"] as? Int64, 10)
}

/// What a Wi-Fi read says it got (SU-722, 12-13 N5: one frame ~1750 times, logged as 0 again, 0 lacking): a frame sent
/// again and again, whole frames skipped, a stop mid-way; kept (upload) or not, the same counts, what is written as ever;
/// the units the phone had already counted though not kept; a hole skipped then sent late (filled, not again).
let head: [Int64] = Array(0..<300), frame: [Int64] = [297, 298, 299]
let repeated: [Int64] = head + Array(Array(repeating: frame, count: 50).joined())
let skipped: [Int64] = head + Array(600..<3000), stopped: [Int64] = Array(0..<1200)
let filledBack: [Int64] = head + Array(600..<1000) + Array(300..<600)
let readCases: [(String, [Int64], Int64, Bool)] = [
  ("again", repeated, -1, true), ("again", repeated, -1, false), ("skip", skipped, 2999, true), ("skip", skipped, 2999, false),
  ("stop", stopped, -1, true), ("stop", stopped, -1, false), ("had", stopped, -1, true), ("had", stopped, -1, false),
  ("fill", filledBack, -1, true), ("fill", filledBack, -1, false),
]
for (name, seqs, last, upload) in readCases {
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks")
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000)
  if name == "had" {  // the phone has units 0..<600 of it
    try! "{\"\(a)\":{\"a\":\(a * 1000),\"t\":3000,\"h\":[[0,600]],\"p\":[]}}".write(to: dir.appendingPathComponent("state.json"), atomically: true, encoding: .utf8)
  }
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: chunks, io: bean)
  _ = BeanDebug.set(["stall_s": 2])  // BeanDebug.on: the interface open since above
  bean.onTransfer = { file, _, _ in
    bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, seqs, last: last, ms: 1)
    if last >= 0 { bean.complete(file) }
  }
  BeanDebug.ask(["do": "read", "file": a, "from": 0, "via": "wifi", "upload": upload])
  bean.script = Array(repeating: {}, count: 40)
  _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  let kept: Int64 = upload ? 150 : 0
  let wants: [String: [String: Int64]] = [
    "again": ["again": 150, "lost": 0, "short": 2700, "new": 300, "dupes": kept, "units": 450],
    "skip": ["again": 0, "lost": 300, "short": 0, "new": 2700, "dupes": 0, "units": 2700],
    "stop": ["again": 0, "lost": 0, "short": 1800, "new": 1200, "dupes": 0, "units": 1200],
    "had": ["again": 0, "lost": 0, "short": 1800, "new": 600, "dupes": 600, "units": 1200],
    "fill": ["again": 0, "lost": 0, "short": 2000, "new": 1000, "dupes": 0, "units": 1000, "filled": 300],
  ]
  let want = wants[name]!
  let xf = bean.logFields[bean.logs.lastIndex { $0.0 == "bean_xfer" }!]
  func n(_ v: Any?) -> Int64 { (v as? Int).map(Int64.init) ?? v as? Int64 ?? -1 }
  for k in ["again", "lost", "short", "dupes", "units"] { check(n(xf[k]), want[k]!, "\(name) upload \(upload): bean_xfer \(k)") }
  check(n(xf["filled"]), want["filled"] ?? 0, "\(name) upload \(upload): bean_xfer filled")
  let done = bean.logFields[bean.logs.lastIndex { $0.0 == "bean_wifi_done" }!]
  for k in ["again", "lost", "short", "new", "dupes", "units"] { check(n(done[k]), want[k]!, "\(name) upload \(upload): bean_wifi_done \(k)") }
  check(n(done["new_s"]), want["new"]! * Bean.frameMs / 1000, "\(name): new to the phone, not all that came")
  let said = bean.logs.last { $0.0 == "bean_xfer" }!.1
  check(said.contains("豆子重发 \(want["again"]!)，缺 \(want["lost"]!)") && said.contains("，没来 \(want["short"]!)"), true, "\(name): said")
  check(said.contains("跳过后补回 300"), name == "fill")
  let got = queue(chunks).flatMap { packets($0).dropFirst(2) }.map(seqOf)
  let lacked: [Int64] = Array(Set(seqs)).sorted().filter { name != "had" || $0 >= 600 }  // what the phone lacked of it
  check(got.count == (upload ? lacked.count : 0) && (!upload || got.sorted() == lacked), true, "\(name) upload \(upload): each unit it lacked written once, as before (\(got.count))")
  check((BeanDebug.snapshot["wifi_read"] as? [String: Any]).map { Set($0.keys) }, ["units", "dupes", "again", "new", "lost", "short"], "in /state")
  BeanDebug.reset()
}

/// The pace and the asks again (SU-722): max_kbps holds the next socket read by what came beyond its pace; a debug read
/// stalled over Wi-Fi asked again on the same socket from the unit after the last, `reasks` times, then it ends.
do {
  check(BeanDebug.hold(1_000_000, 0), 0, "no pace by default")
  check(BeanDebug.set(["max_kbps": 300, "stall_s": 2, "reasks": 2])["max_kbps"] as? Int, 300)
  check(BeanDebug.hold(307_200, 400), 600, "a 300 KB message 0.4 s after the read before it, at 300 KB/s: 0.6 s more")
  check(BeanDebug.hold(4096, 0), 13, "set mid-way, 50 MB in already: a message waits its own pace only, not minutes")
  check(BeanDebug.hold(4096, 60_000), 0, "after a pause: that message at once")
  check(BeanDebug.hold(4096, 0), 13, "and the next as paced: no rush to catch up")
  _ = BeanDebug.set(["max_kbps": 0])
  check(BeanDebug.hold(307_200, 0), 0, "the knob off: no more wait, asked a piece (holdPiece) at a time")
  check(BeanDebug.holdPiece, 200)
  _ = BeanDebug.set(["read_gap_ms": 50])
  check([BeanDebug.hold(4096, 0), BeanDebug.hold(4096, 20), BeanDebug.hold(4096, 80)], [50, 30, 0], "read_gap_ms: from the read before")
  _ = BeanDebug.set(["max_kbps": 300])
  check(BeanDebug.hold(307_200, 0), 1000, "with max_kbps: the longer of the two")
  check(BeanDebug.hold(1024, 0), 50)
  _ = BeanDebug.set(["read_gap_ms": 0])
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  bean.onTransfer = { file, from, _ in bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<(from + 200)), ms: 1) }
  BeanDebug.ask(["do": "read", "file": a, "from": 100, "via": "wifi", "upload": false])
  bean.script = Array(repeating: {}, count: 40)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("2 s 没收到单元"), true, again.description)
  check(bean.transfers, [[a, 100, 0], [a, 300, 0], [a, 500, 0]], "from the unit after each stop, twice")
  check(bean.joins.count, 1, "the same hotspot")
  check(bean.logs.filter { $0.0 == "bean_debug" && $0.1.contains("在同一个 WebSocket 上从单元") }.count, 2)
  let stall = bean.logFields[bean.logs.lastIndex { $0.0 == "bean_wifi_stall" }!]
  check([stall["seq"] as? Int64, Int64(stall["units"] as? Int ?? -1)], [699, 600], "each answer's units taken")
  BeanDebug.reset()
  check([BeanDebug.flags["max_kbps"] as? Int, BeanDebug.flags["reasks"] as? Int], [0, 0])
}

/// The wire log (SU-722): fixtures/wire-log.json's calls give its events, as on Android; nothing while off, the oldest
/// gone once there are wireCap, nothing after the reset.
do {
  let w = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL.deletingLastPathComponent().appendingPathComponent("wire-log.json"))) as! [String: Any]
  func json(_ o: Any) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self) }
  func events() -> [[String: Any]] { BeanDebug.wireKept["events"] as! [[String: Any]] }
  func play() {
    for c in w["calls"] as! [[String: Any]] {
      let ms = (c["ms"] as! NSNumber).int64Value
      switch c["t"] as! String {
      case "frame": BeanDebug.wireFrame(ms, c["dir"] as! String, c["op"] as! String, fin: c["fin"] as? Bool, masked: c["masked"] as? Bool, (c["data"] as? String).map(hex))
      case "tls": BeanDebug.wireTls(ms, c["got"] as! [String: Any])
      default: BeanDebug.wireTcp(ms, c["got"] as! [String: Any])
      }
    }
  }
  BeanDebug.reset()
  play()
  check(events().count, 0, "off: nothing kept")
  _ = BeanDebug.set(["wire_log": true])
  play()
  check(json(events()), json(w["events"]!), "the same events as Android's")
  check(BeanDebug.wireKept["platform"] as? String, "ios")
  for i in 0..<BeanDebug.wireCap { BeanDebug.wireTcp(Int64(1000 + i), [:]) }
  check([events().count, BeanDebug.wireKept["dropped"] as? Int ?? -1], [BeanDebug.wireCap - BeanDebug.wireDrop + 5, BeanDebug.wireDrop],
        "full: the oldest wireDrop gone at once")
  check(events().first?["ms"] as? Int64, Int64(1000 + BeanDebug.wireDrop - 5))
  _ = BeanDebug.set(["wire_log": true])
  check(events().count > 0, true, "on already: kept")
  _ = BeanDebug.set(["wire_log": false]); _ = BeanDebug.set(["wire_log": true])
  check([events().count, BeanDebug.wireKept["dropped"] as? Int ?? -1], [0, 0], "turned on: emptied, as frame_log")
  play()
  BeanDebug.clearWire()
  check([events().count, BeanDebug.wireKept["dropped"] as? Int ?? -1], [0, 0])
  play()
  BeanDebug.reset()
  check([events().count, BeanDebug.wireLog ? 1 : 0], [0, 0])
}

/// udp_keepalive_ms's sender (SU-722): every so many ms, each send counted; to a port nobody listens on (ICMP port
/// unreachable, as the bean answers) it goes on sending, none failed, as Android's unconnected DatagramSocket; 0 or
/// stop() ends it.
do {
  func udp() -> (Int32, UInt16) {
    let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1")
    var n = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, n); return getsockname(s, $0, &n) } }
    return (s, UInt16(bigEndian: a.sin_port))
  }
  let q = DispatchQueue(label: "keep")
  let (rx, port) = udp()
  var tv = timeval(tv_sec: 0, tv_usec: 300_000)
  setsockopt(rx, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
  @Shared var every = 20
  let k = UdpKeep(host: "127.0.0.1", port: port, ifname: nil, q: q)!
  k.start { every }
  var got = 0, last = [UInt8]()
  for _ in 0..<5 { var b = [UInt8](repeating: 0, count: 64); let n = recv(rx, &b, 64, 0); if n > 0 { got += 1; last = Array(b[0..<n]) } }
  check(got, 5, "every 20 ms")
  check(last, UdpKeep.hello, "Android's payload")
  every = 0
  let endedBy = Date().addingTimeInterval(3)  // not by time: its next send sees the 0
  while k.on && Date() < endedBy { Thread.sleep(forTimeInterval: 0.02) }
  check([k.on ? 1 : 0, k.failed], [0, 0], "0: ended")
  close(rx)
  let (gone, deaf) = udp(); close(gone)  // nobody on that port: each send answered ICMP port unreachable
  every = 20
  let d = UdpKeep(host: "127.0.0.1", port: deaf, ifname: nil, q: q)!
  d.start { every }
  let until = Date().addingTimeInterval(3)  // not by time: a slow CI machine sends fewer; a connected socket has some fail (ECONNREFUSED)
  while d.sent + d.failed < 5 && Date() < until { Thread.sleep(forTimeInterval: 0.02) }
  d.stop()
  Thread.sleep(forTimeInterval: 0.05)
  check(d.sent >= 5 && d.failed == 0 && !d.on, true, "to a port nobody listens on: sent \(d.sent), failed \(d.failed) (errno \(d.lastError))")
  let f = UdpKeep(host: "255.255.255.255", port: 9, ifname: nil, q: q)!  // broadcast: refused (EACCES, or no route on CI)
  f.start { 20 }
  let refusedBy = Date().addingTimeInterval(3)  // not by time, as above
  while f.sent + f.failed < 3 && Date() < refusedBy { Thread.sleep(forTimeInterval: 0.02) }
  f.stop()
  Thread.sleep(forTimeInterval: 0.05)
  check([f.sent, f.failed >= 3 ? 1 : 0, f.lastError != 0 ? 1 : 0], [0, 1, 1], "a send refused: counted as failed (errno \(f.lastError)), and it goes on")
  check(UdpKeep(host: "nope", port: 1, ifname: nil, q: q) == nil, true, "no such address: none")
  check(UdpKeep(host: "127.0.0.1", port: 1, ifname: "no-such-if0", q: q) == nil, true, "no such interface: none")
}

/// ws_impl nw's WebSocket (SU-722, Ws): the handshake as Android's; frames the phone sends, masked with the key given,
/// split by frame_max; frames the bean sends read whole however the bytes are cut, each into its message.
do {
  check(Ws.accept("dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", "RFC 6455's example")
  check(Data(base64Encoded: Ws.key())?.count, 16)
  check(String(decoding: Ws.request("k==", "192.168.43.1", 443), as: UTF8.self),
        "GET / HTTP/1.1\r\nHost: 192.168.43.1:443\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: k==\r\n" +
        "Sec-WebSocket-Version: 13\r\nUser-Agent: okhttp/3.12.13.18\r\n\r\n", "Android's headers")
  let key = "dGhlIHNhbXBsZSBub25jZQ=="
  let ok = Array("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n".utf8)
  for cut in 0..<ok.count { check(try! Ws.answer(Array(ok[..<cut]), key: key) == nil, true, "the head not all in: wait (\(cut) B)") }
  check(try! Ws.answer(ok + [0x82, 0x01, 0x07], key: key), [0x82, 0x01, 0x07], "what came after it: frames")
  check(try! Ws.answer(ok, key: key), [])
  throwsError("not 101") { _ = try Ws.answer(Array("HTTP/1.1 400 Bad Request\r\n\r\n".utf8), key: key) }
  throwsError("the accept another key's") { _ = try Ws.answer(ok, key: "a2V5a2V5a2V5a2V5a2V5aw==") }
  throwsError("no end in 8 KB") { _ = try Ws.answer([UInt8](repeating: 0x41, count: 8192), key: key) }
  check(try! Ws.answer([UInt8](repeating: 0x41, count: 8191), key: key) == nil, true, "under 8 KB: wait")
  throwsError("the end past 8 KB not looked for") { _ = try Ws.answer([UInt8](repeating: 0x41, count: 8200) + ok, key: key) }

  // out: RFC 6455's masked "Hello", the key fixed
  let k: [UInt8] = [0x37, 0xfa, 0x21, 0x3d]
  let hello = Ws.frames(1, Array("Hello".utf8))
  check(hello, [Ws.Frame(fin: true, op: 1, data: Array("Hello".utf8), masked: true)])
  check(Ws.encode(hello[0], k), [0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58], "RFC 6455 5.7")
  check(Ws.encode(hello[0], nil), [0x81, 0x05] + Array("Hello".utf8), "unmasked, as a server's")
  check(Ws.encode(Ws.frames(9, [])[0], [0, 0, 0, 0]), [0x89, 0x80, 0, 0, 0, 0], "an empty ping")
  for (n, head) in [(125, [0x82, 0x7D]), (126, [0x82, 0x7E, 0x00, 0x7E]), (65535, [0x82, 0x7E, 0xFF, 0xFF]),
                    (65536, [0x82, 0x7F, 0, 0, 0, 0, 0, 1, 0, 0])] as [(Int, [UInt8])] {
    check(Array(Ws.encode(Ws.frames(2, [UInt8](repeating: 1, count: n))[0], nil).prefix(head.count)), head, "the length of \(n) B")
  }
  // frame_max: a message over it in frames of at most that, the first its opcode, the rest continuations, FIN on the last
  let split = Ws.frames(1, Array("0123456789".utf8), max: 4)
  check(split.map { "\($0.op) \($0.fin) \(String(decoding: $0.data, as: UTF8.self))" }, ["1 false 0123", "0 false 4567", "0 true 89"])
  check(Ws.frames(1, Array("01234567".utf8), max: 4).map(\.data.count), [4, 4], "exactly two")
  check(Ws.frames(1, Array("0123".utf8), max: 4).count, 1, "not over: one")
  check(Ws.frames(9, Array("0123456789".utf8), max: 4).count, 1, "a control frame never split")
  check(Ws.frames(1, Array("0123456789".utf8)).count, 1, "frame_max 0: one")

  // in: the bean's frames however the bytes come, cut at each point
  let ping = Ws.encode(Ws.Frame(fin: true, op: 9, data: [7], masked: false), nil)
  let first = Ws.encode(Ws.Frame(fin: false, op: 2, data: [1, 2, 3], masked: false), nil)
  let last = Ws.encode(Ws.Frame(fin: true, op: 0, data: [4, 5], masked: false), nil)
  let big = Ws.encode(Ws.Frame(fin: true, op: 2, data: (0..<70000).map { UInt8($0 & 255) }, masked: false), nil)  // 64-bit length
  let mid = Ws.encode(Ws.Frame(fin: true, op: 1, data: [UInt8](repeating: 0x61, count: 300), masked: false), nil)  // 16-bit length
  let masked = Ws.encode(hello[0], k)  // a masked one (a client's) read unmasked
  let stream = first + ping + last + big + mid + masked
  func read(_ pieces: [[UInt8]]) -> (frames: [Ws.Frame], messages: [String]) {
    let r = Ws.Reader()
    var frames: [Ws.Frame] = [], messages: [String] = []
    for p in pieces {
      for f in try! r.feed(p) {
        frames.append(f)
        if f.op < 8, let m = try! r.message(f) { messages.append("\(m.op):\(m.data.count):\(m.data.prefix(5).map(String.init).joined(separator: ","))") }
      }
    }
    return (frames, messages)
  }
  let whole = read([stream])
  check(whole.frames.map { "\($0.op) \($0.fin) \($0.masked) \($0.data.count)" }, ["2 false false 3", "9 true false 1", "0 true false 2", "2 true false 70000",
                                                                            "1 true false 300", "1 true true 5"])
  check(whole.frames.last?.data, Array("Hello".utf8), "unmasked")
  check(whole.messages, ["2:5:1,2,3,4,5", "2:70000:0,1,2,3,4", "1:300:97,97,97,97,97", "1:5:72,101,108,108,111"], "a ping between a message's frames")
  for cut in 1..<min(stream.count, 200) + 1 {  // each cut in the first frames' heads and bodies
    check(read([Array(stream[..<cut]), Array(stream[cut...])]).frames, whole.frames, "cut at \(cut)")
  }
  let bigAt: Int = first.count + ping.count + last.count, maskedAt: Int = stream.count - masked.count
  let cuts: [Int] = [bigAt + 1, bigAt + 9, maskedAt - 1, maskedAt + 2, maskedAt + 5, stream.count - 1]
  for cut in cuts {  // in the 64-bit length, before and in a mask
    check(read([Array(stream[..<cut]), Array(stream[cut...])]).frames, whole.frames, "cut at \(cut)")
  }
  check(read(stream.map { [$0] }).frames, whole.frames, "a byte at a time")
  check(read(stride(from: 0, to: stream.count, by: 4096).map { Array(stream[$0..<min($0 + 4096, stream.count)]) }).messages, whole.messages, "read_chunk 4096")
  let r = Ws.Reader()
  throwsError("a continuation of no message") { _ = try r.message(Ws.Frame(fin: true, op: 0, data: [1], masked: false)) }
  throwsError("a frame over 4 MB") { _ = try Ws.Reader().feed([0x82, 0x7F, 0, 0, 0, 0, 0, 0x40, 0, 1]) }
  throwsError("a 64-bit length's top bit") { _ = try Ws.Reader().feed([0x82, 0x7F, 0x80, 0, 0, 0, 0, 0, 0, 0]) }
  let r2 = Ws.Reader()
  _ = try! r2.message(Ws.Frame(fin: false, op: 2, data: [UInt8](repeating: 0, count: Ws.maxMessage), masked: false))
  throwsError("a message over 4 MB") { _ = try r2.message(Ws.Frame(fin: true, op: 0, data: [1], masked: false)) }
  // take(): what BeanWifi does with them: pings to answer, messages whole, nothing after a close
  let r3 = Ws.Reader()
  let close = Ws.encode(Ws.Frame(fin: true, op: 8, data: [0x03, 0xE8], masked: false), nil)
  let pong = Ws.encode(Ws.Frame(fin: true, op: 10, data: [], masked: false), nil)
  var t = r3.take(Array((first + ping).prefix(first.count + 2)))
  check([t.frames.count, t.messages.count, t.pings.count, t.close == nil ? 0 : 1, t.bad == nil ? 0 : 1], [1, 0, 0, 0, 0], "a message's first frame, a ping cut")
  t = r3.take(Array((ping + last + pong + mid + close + big).dropFirst(2)))
  check(t.pings, [[7]], "the ping, its payload for the pong")
  check(t.messages.map { "\($0.op):\($0.data.count)" }, ["2:5", "1:300"])
  check(t.frames.count, 5, "up to the close, nothing of after it")
  check(t.frames.map(\.op), [9, 0, 10, 1, 8])
  check(t.close, [0x03, 0xE8], "the close's payload: its code, sent back")
  // a bad frame: the frames before it kept (the wire log shows what the bean sent), and a bad one read whole too
  let stray = Ws.encode(Ws.Frame(fin: true, op: 0, data: [9, 9], masked: false), nil)
  t = Ws.Reader().take(mid + ping + stray + big)
  check(t.frames.map(\.op), [1, 9, 0], "up to the continuation of no message, it too")
  check([t.messages.count, t.pings.count], [1, 1])
  check(t.bad, "a continuation of no message")
  t = Ws.Reader().take(mid + [0x82, 0x7F, 0, 0, 0, 0, 0, 0x40, 0, 1] + big)
  check(t.frames.map(\.op), [1], "the frame before one too big")
  check(t.bad, "a frame of 4194305 B (head 827f0000000000400001)", "its head said")
  // each(): a read's messages paced one by one, the next read after the last's: as many holds as messages
  var did: [String] = []
  Ws.each([3, 5, 7], put: { did.append("put \($0)") }, pace: { did.append("pace \($0)"); $1() }) { did.append("read") }
  check(did, ["put 3", "pace 3", "put 5", "pace 5", "put 7", "pace 7", "read"], "a hold per message")
  did = []
  Ws.each([Int](), put: { did.append("put \($0)") }, pace: { _, on in on() }) { did.append("read") }
  check(did, ["read"], "none: read on")
  did = []
  var later: [() -> Void] = []
  Ws.each([1, 2], put: { did.append("put \($0)") }, pace: { did.append("pace \($0)"); later.append($1) }) { did.append("read") }
  check(did, ["put 1", "pace 1"], "held: nothing more until its pace passed")
  later.removeFirst()()
  check(did, ["put 1", "pace 1", "put 2", "pace 2"])
  later.removeFirst()()
  check(did, ["put 1", "pace 1", "put 2", "pace 2", "read"])
  var n = 0
  Ws.each([Int](repeating: 1, count: 200_000), put: { n += $0 }, pace: { _, on in on() }) { n += 1 }
  check(n, 200_001, "many at once: no deeper stack each")
  check([Ws.opName(0), Ws.opName(1), Ws.opName(2), Ws.opName(8), Ws.opName(9), Ws.opName(10), Ws.opName(3)],
        ["cont", "text", "binary", "close", "ping", "pong", "other"], "as Android's OPS")
}

/// The socket's knobs (SU-722): all as by default, the parameters as ever (Network.framework's TCP, pings answered by
/// it, said nothing of in the log's text); each set, the parameters say it; the reset puts them back.
do {
  BeanDebug.reset()
  func params() -> (tcp: NWProtocolTCP.Options, ws: NWProtocolWebSocket.Options) {
    let p = Bean.wifiParameters(NWProtocolTLS.Options())
    check(p.defaultProtocolStack.applicationProtocols.first is NWProtocolWebSocket.Options, true, "the WebSocket over the TLS")
    return (p.defaultProtocolStack.transportProtocol as! NWProtocolTCP.Options, Bean.wifiWebSocket())
  }
  var p = params()
  check([p.tcp.noDelay, p.tcp.disableECN, p.tcp.disableAckStretching, p.ws.autoReplyPing], [false, false, false, true], "by default: as ever")
  check(p.ws.maximumMessageSize, 4 << 20)
  check(BeanDebug.socketSaid, "")
  check(BeanDebug.tlsVersion("default") == nil && BeanDebug.tlsSuites().isEmpty, true, "iOS's own TLS")
  _ = BeanDebug.set(["nodelay": true, "pong": "manual", "ecn": false, "tls_min": "1.2", "tls_max": "1.3", "tls_ciphers": ["C030", "1301"],
                     "alpn": "http/1.1", "udp_keepalive_ms": 100, "ping_ms": 1000, "wire_log": true])
  p = params()
  check([p.tcp.noDelay, p.tcp.disableECN, p.tcp.disableAckStretching, p.ws.autoReplyPing], [true, true, false, false], "set: nodelay, no ECN, pongs by hand")
  check([BeanDebug.tlsVersion(BeanDebug.tlsMin), BeanDebug.tlsVersion(BeanDebug.tlsMax)], [.TLSv12, .TLSv13])
  check(BeanDebug.tlsSuites().map(\.rawValue), [0xC030, 0x1301], "the suites as given, in order")
  check([BeanDebug.tlsName(.TLSv12), BeanDebug.tlsName(.TLSv13)], ["1.2", "1.3"])
  check(BeanDebug.socketSaid, "；调试接口：alpn=http/1.1 ecn=false nodelay=true ping_ms=1000 pong=manual tls_ciphers=[\"c030\", \"1301\"] tls_max=1.3 tls_min=1.2 udp_keepalive_ms=100 wire_log=true")
  check(BeanDebug.socketFlags.count, 18, "each knob a socket reads, in bean_wifi_socket")
  BeanDebug.reset()
  p = params()
  check([p.tcp.noDelay, p.tcp.disableECN, p.ws.autoReplyPing], [false, false, true], "the reset: as ever")
  _ = BeanDebug.set(["nodelay": true])
  check(params().tcp.noDelay, true, "nodelay alone")
  BeanDebug.reset()
  check(json(BeanDebug.flags.filter { ["nodelay", "tls_min", "tls_max", "tls_ciphers", "alpn", "udp_keepalive_ms", "ping_ms", "pong", "read_gap_ms", "wire_log",
                                        "ws_impl", "read_chunk", "mask", "frame_max"].contains($0.key) }),
        json(["nodelay": false, "tls_min": "default", "tls_max": "default", "tls_ciphers": [String](), "alpn": "default", "udp_keepalive_ms": 0,
              "ping_ms": 0, "pong": "auto", "read_gap_ms": 0, "wire_log": false, "ws_impl": "default", "read_chunk": 65536, "mask": "random",
              "frame_max": 0] as [String: Any]))
  // ws_impl nw: TLS and TCP only, the WebSocket the app's (Ws); the other knobs on those as before
  check(Bean.wifiParameters(NWProtocolTLS.Options(), webSocket: false).defaultProtocolStack.applicationProtocols.count, 1, "as the caller read it")
  _ = BeanDebug.set(["ws_impl": "nw", "nodelay": true, "read_chunk": 4096, "mask": "0A0B0C0D", "frame_max": 8])
  let nw = Bean.wifiParameters(NWProtocolTLS.Options())
  check(nw.defaultProtocolStack.applicationProtocols.count, 1, "nw: no WebSocket of Network.framework's")
  check(nw.defaultProtocolStack.applicationProtocols.first is NWProtocolTLS.Options, true, "nw: the TLS")
  check((nw.defaultProtocolStack.transportProtocol as! NWProtocolTCP.Options).noDelay, true)
  check([BeanDebug.readChunk, BeanDebug.frameMax], [4096, 8])
  check(BeanDebug.maskKey(), [0x0A, 0x0B, 0x0C, 0x0D], "a fixed mask, as set")
  check(BeanDebug.socketSaid, "；调试接口：frame_max=8 mask=0a0b0c0d nodelay=true read_chunk=4096 ws_impl=nw")
  BeanDebug.reset()
  check(Bean.wifiParameters(NWProtocolTLS.Options()).defaultProtocolStack.applicationProtocols.count, 2, "the reset: the WebSocket back")
  check(BeanDebug.maskKey() == BeanDebug.maskKey(), false, "random: a new key each frame")
  func json(_ o: Any) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self) }
}

/// The frame log (SU-722): nothing while off; on, each message's bean frames (the first's command, the first and last
/// units of those with audio, a request's hex too), the oldest gone once there are frameCap; nothing after the reset.
do {
  func beanFrame(_ type: UInt8, _ id: UInt8, _ p: [UInt8]) -> [UInt8] {
    let n = p.count + 10
    let b: [UInt8] = [0x09, 0xFF, 0, 0, 1, type, id, UInt8(n & 255), UInt8(n >> 8)] + p
    return b + [b.reduce(0, &+)]
  }
  func units(_ seqs: [UInt8]) -> [UInt8] { seqs.flatMap { [$0, 0, 0, 0] + [UInt8](repeating: 0, count: Bean.unit - 4) } }
  func kept() -> [[String: Any]] { BeanDebug.framesKept["frames"] as! [[String: Any]] }
  BeanDebug.frame(1, "in", "binary", beanFrame(0x1A, 0x08, units([7])))
  check(kept().count, 0, "off: nothing kept")
  _ = BeanDebug.set(["frame_log": true])
  BeanDebug.frame(2, "in", "binary", beanFrame(0x1A, 0x08, units([7, 8])) + beanFrame(0x1A, 0x08, units([9])))
  BeanDebug.frame(3, "out", "text", Array(Bean.hex(Bean.wifiTransfer(5, 0)).utf8))
  BeanDebug.frame(4, "in", "ping", [])
  let f = kept()
  check(f.map { $0["cmd"] as? String }, ["1A08", "1A07", nil])
  check([f[0]["first"] as? Int64, f[0]["last"] as? Int64, f[0]["len"] as? Int64 ?? Int64(f[0]["len"] as? Int ?? -1)], [7, 9, Int64(3 * Bean.unit + 20)])
  check([f[1]["first"] is NSNull, f[2]["first"] is NSNull], [true, true], "no audio: null")
  check(f.map { "\($0["ms"]!) \($0["dir"]!) \($0["op"]!)" }, ["2 in binary", "3 out text", "4 in ping"])
  for i in 0..<BeanDebug.frameCap { BeanDebug.frame(Int64(10 + i), "in", "pong", []) }
  check(kept().count, BeanDebug.frameCap)
  check(BeanDebug.framesKept["dropped"] as? Int, 3, "the three oldest gone")
  check(kept().first?["ms"] as? Int64, 10)
  _ = BeanDebug.set(["frame_log": true])
  check(kept().count, BeanDebug.frameCap, "on already: kept")
  _ = BeanDebug.set(["frame_log": false]); _ = BeanDebug.set(["frame_log": true])
  check([kept().count, BeanDebug.framesKept["dropped"] as? Int ?? -1], [0, 0], "turned on: emptied")
  for i in 0..<(BeanDebug.frameCap + 2) { BeanDebug.frame(Int64(i), "in", "pong", []) }
  BeanDebug.reset()
  check([kept().count, BeanDebug.framesKept["dropped"] as? Int ?? -1], [0, 0])
  check(BeanDebug.frameLog, false)
}

/// The new sockets (SU-722): units stopped reconnect_s: a new socket on the same hotspot from the next unit, its header
/// taken again, up to `reconnects` times; then reasks; then the stall ends it. reconnect_s at or above stall_s: never.
/// A new socket that does not come up: the stall at once.
do {
  func run(_ flags: [String: Any], fails: Bool = false) -> (FakeBean, BeanSync, BeanSync.Again, Int64) {
    let dir = tmp()
    let bean = FakeBean(t0)
    let a = (t0 - 600_000) / 1000
    bean.list(a, 60_000); bean.reconnectFails = fails
    let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
    BeanDebug.reset()
    _ = BeanDebug.set(flags)
    bean.onTransfer = { file, from, _ in
      bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<(from + 200)), ms: 1)
      if from == 100 { bean.raw([0x09, 0xFF, 0, 0, 1, 0x1A, 0x08, 0xFF, 0xFF]) }  // the old socket stopped mid-frame: not read on into the new one
    }
    BeanDebug.ask(["do": "read", "file": a, "from": 100, "via": "wifi", "upload": false])
    bean.script = Array(repeating: {}, count: 80)
    let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    return (bean, sync, again, a)
  }
  var (bean, _, again, a) = run(["stall_s": 10, "reconnect_s": 2, "reconnects": 2, "reasks": 1])
  check(again.description.contains("10 s 没收到单元"), true, again.description)
  check(bean.transfers, [[a, 100, 0], [a, 300, 0], [a, 500, 0], [a, 700, 0]], "two new sockets, then the ask again")
  check([bean.reconnected, bean.joins.count], [2, 1], "the same hotspot")
  check(bean.logs.filter { $0.0 == "bean_wifi_reconnect" }.map { $0.1.contains("从单元 \($0.1.contains("第 1 次") ? 300 : 500) 再要") }, [true, true])
  check(bean.logs.filter { $0.0 == "bean_debug" && $0.1.contains("在同一个 WebSocket 上从单元 700") }.count, 1)
  let stall = bean.logFields[bean.logs.lastIndex { $0.0 == "bean_wifi_stall" }!]
  check(stall["seq"] as? Int64, 899, "each answer's units taken")

  (bean, _, again, a) = run(["stall_s": 5, "reconnect_s": 5])
  check([bean.reconnected, bean.transfers.count], [0, 1], "reconnect_s at stall_s: the stall first")

  (bean, _, again, a) = run(["stall_s": 10, "reconnect_s": 2, "reasks": 1], fails: true)
  check([bean.reconnected, bean.transfers.count], [1, 1], "one try, no ask after it, reasks or not")
  check(again.description.contains("3 s 没收到单元"), true, "as long as it waited (over 2 s), not stall_s: \(again.description)")
  check(bean.logs.contains { $0.0 == "bean_wifi_reconnect" && $0.1.contains("没成") }, true)
  check(bean.logs.contains { $0.0 == "bean_wifi_stall" }, true, "the stall at once, as ever")

  // reasks with no unit come yet: asked again from where it was asked, not unit 0
  do {
    let dir = tmp()
    let bean = FakeBean(t0)
    let a = (t0 - 600_000) / 1000
    bean.list(a, 60_000)
    let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
    BeanDebug.reset()
    _ = BeanDebug.set(["reasks": 1])
    bean.onTransfer = { file, _, _ in bean.header(file, 3000 * Int64(Bean.unit)) }
    BeanDebug.ask(["do": "read", "file": a, "from": 100, "via": "wifi", "upload": false])
    bean.script = Array(repeating: {}, count: 80)
    _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    // by default (SU-758) three new sockets first, none having come yet: each from 100 too
    check(bean.transfers, Array(repeating: [a, 100, 0], count: 5), "from 100 again, not 0")
    check(bean.reconnected, 3)
  }

  // A successful end frame alone is insufficient. The two tail frames may
  // both repeat sequence zero instead of completing the file.
  for missing in [true, false] {
    let dir = tmp(), bean = FakeBean(t0)
    let a = (t0 - 600_000) / 1000
    bean.list(a, 2000)
    let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
    BeanDebug.reset()
    BeanDebug.ask(["do": "read", "file": a, "from": 0, "via": "wifi", "upload": false])
    bean.onTransfer = { file, _, _ in
      bean.header(file, 100 * Int64(Bean.unit))
      let tail: [Int64] = missing ? [0, 0] : [98, 99]
      bean.units(file, Array(0..<98) + tail, ms: 1)
      bean.complete(file)
    }
    bean.script = Array(repeating: {}, count: 80)
    _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    let end = bean.logFields[bean.logs.lastIndex { $0.0 == "bean_wifi_done" }!]
    check(end["why"] as? String, missing ? "调试读取未完成" : "调试读完")
    check(end["short"] as? Int64, missing ? 2 : 0)
  }

  // A header with no audio, then busy on the new socket. A debug read must
  // report the refusal; normal catch-up can resume after the busy response.
  for debug in [true, false] {
    let dir = tmp(), bean = FakeBean(t0)
    let a = (t0 - 600_000) / 1000
    bean.list(a, 60_000)
    let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
    BeanDebug.reset()
    if debug { BeanDebug.ask(["do": "read", "file": a, "from": 0, "via": "wifi", "upload": false]) }
    else { bean.wifiAsk = true }
    bean.onTransfer = { file, _, _ in
      if bean.transfers.count == 2 { bean.header(file, 0, code: 4); return }
      bean.header(file, 3000 * Int64(Bean.unit))
      if bean.transfers.count == 3 { bean.units(file, Array(0..<3000), last: 2999, ms: 1); bean.complete(file) }
    }
    bean.script = Array(repeating: {}, count: 100)
    _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    let codes = bean.logs.indices.filter { bean.logs[$0].0 == "bean_wifi_header" }.compactMap { bean.logFields[$0]["code"] as? Int }
    check(codes, debug ? [0, 4] : [0, 4, 0])
    let end = bean.logFields[bean.logs.lastIndex { $0.0 == "bean_wifi_done" }!]
    check(end["why"] as? String, debug ? "豆子一直忙（code 4）" : "都取到了")
    check(end["units"] as? Int, debug ? 0 : 3000)
    check(bean.deleted, [])
  }

  // asked again and the bean says busy (code 4): said so, not as a read that got through
  do {
    let dir = tmp()
    let bean = FakeBean(t0)
    let a = (t0 - 600_000) / 1000
    bean.list(a, 60_000)
    let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
    BeanDebug.reset()
    _ = BeanDebug.set(["stall_s": 2, "reasks": 1, "frame_log": true, "wire_log": true])
    for i in 0..<(BeanDebug.frameCap + 2) { BeanDebug.frame(Int64(i), "in", "pong", []) }  // a read before this one's
    BeanDebug.wireTcp(1, [:])
    bean.onTransfer = { file, from, _ in
      if from == 100 { bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(100..<300), ms: 1) } else { bean.header(file, 0, code: 4) }
    }
    BeanDebug.ask(["do": "read", "file": a, "from": 100, "via": "wifi", "upload": false])
    bean.script = Array(repeating: {}, count: 80)
    _ = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
    check([(BeanDebug.framesKept["frames"] as! [Any]).count, BeanDebug.framesKept["dropped"] as? Int ?? -1], [0, 0],
          "a debug read begun: the frames before it gone (the fake bean has no socket to log any)")
    check(bean.transfers.map { $0[1] }, [100, 300])
    check(bean.logs.contains { $0.0 == "bean_wifi_reask" && $0.1.contains("读到单元 299 为止，不是读完") }, true, "\(bean.logs.filter { $0.0.hasPrefix("bean_wifi") || $0.0 == "bean_xfer" })")
    check((BeanDebug.wireKept["events"] as! [Any]).count, 0, "a debug read begun: the wire log emptied (the fake bean has no socket to log any)")
  }
  BeanDebug.reset()
}

/// The asks that change the bean (SU-710): no start of its own; the delete of a file the server has
/// not confirmed, the start and the stop, each as asked, and nothing put back after.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000); bean.startable = true; bean.debugStop = true; bean.debugDeletes = [a]
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  check(BeanDebug.flags["auto_start"] == nil, true)
  BeanDebug.ask(["do": "delete", "file": a])
  BeanDebug.ask(["do": "record", "on": true])
  BeanDebug.ask(["do": "record", "on": false])
  bean.script = Array(repeating: {}, count: 10)
  let stop = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(stop.description, "debug record: the transfer of file \(bean.open) stops", "the live read the start began goes first")
  check(bean.recording, true)
  bean.script = Array(repeating: {}, count: 10)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(bean.deleted, [a])
  check(bean.starts, 2, "the start asked for, then its stop (the same command); none of the session's own")
  check(bean.sent.last { $0[5] == 0x18 }!, Bean.stopFrame())
  check(bean.recording, false, "stopped, and not started again")
  check(bean.logs.filter { $0.0 == "bean_debug" }.count, 3)
  check(sync.files[a] == nil, true, "deleted: out of what the phone keeps")
  check(try! String(contentsOf: dir.appendingPathComponent("state.gone.json"), encoding: .utf8), "[[\(a),60000]]",
        "noted as gone, as prune() does: listed again later, it is no backlog")
  BeanDebug.reset()
  check(sync.recording, false, "reset cannot start the bean")
}

/// A Wi-Fi read the session took as the interface closed (SU-710 review): not done after it.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  BeanDebug.ask(["do": "read", "file": a, "from": 100, "via": "wifi"])
  BeanDebug.on = false
  bean.script = Array(repeating: {}, count: 10)
  do { try sync.session(since: t0 - 3_600_000, steps: "") } catch {}
  check(bean.joins.count, 0, "no hotspot")
  check(bean.logs.contains { $0.0 == "bean_debug" && $0.1.contains("调试接口关了") }, true)
  BeanDebug.reset()
}

/// The interface closed mid Wi-Fi read (SU-717 review): the read ends there.
do {
  let dir = tmp()
  let bean = FakeBean(t0)
  let a = (t0 - 600_000) / 1000
  bean.list(a, 60_000)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  BeanDebug.on = true
  bean.onTransfer = { file, from, _ in BeanDebug.on = false; bean.header(file, 3000 * Int64(Bean.unit)); bean.units(file, Array(from..<1200), ms: 1) }
  BeanDebug.ask(["do": "read", "file": a, "from": 100, "via": "wifi"])
  bean.script = Array(repeating: {}, count: 40)
  let again = error(BeanSync.Again.self) { try sync.session(since: t0 - 3_600_000, steps: "") }
  check(again.description.contains("调试接口关了"), true, again.description)
  check(bean.joins.count, 1)
  BeanDebug.reset()
}

// the fast transfer stopped only while one is under way (POST /bean/wifi {on: false})
check([nil, "done", "back"].map { BeanDebug.halt(step: $0) } + [BeanDebug.stopWifi], [false, false, false, false])
for step in ["hotspot", "join", "socket", "transfer"] {
  BeanDebug.reset()
  check([BeanDebug.halt(step: step), BeanDebug.stopWifi], [true, true], step)
}
BeanDebug.reset()

/// 暂停 5 分钟 from the lock screen (SU-776), as BeanTest.personPausesTheBean: the bean's own pause (18/82 02, only
/// then), the end kept across a kill, and the start (18/82 01) from the session that sees it pass; not paused when not
/// recording.
do {
  check(Bean.hex(Bean.pauseFrame()), Bean.hex(made(0x18, 0x82, [2])))
  check([Bean.allowed(Bean.pauseFrame()), Bean.allowed(Bean.pauseFrame(), pause: true), Bean.allowed(Bean.stopFrame(), pause: true)],
        [false, true, false])
  let dir = tmp(), chunks = dir.appendingPathComponent("chunks"), state = dir.appendingPathComponent("state.json")
  let t1: Int64 = 1_793_000_000_000, id = t1 / 1000
  let bean = FakeBean(t1)
  bean.recording = true; bean.open = id; bean.list(id, 0)
  bean.onTransfer = { file, _, _ in bean.header(file, 0xFFFF_FFFF); bean.units(file, Array(0...24)) }
  bean.script = Array(repeating: {}, count: 8)
  var sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)
  bean.pausing = { [unowned sync] in sync.pausing }
  bean.onReady = { sync.request(.pause(60)) }
  _ = error(BeanSync.Gone.self) { try sync.session(since: t1 - 1000, steps: "") }
  check(bean.sent.filter { $0 == Bean.pauseFrame() }.count, 1, "one pause sent")
  check(bean.logs.contains { $0 == ("pause", "暂停录音 1 分钟") }, true, "\(bean.logs)")
  let until = sync.pausedUntil
  check(until > t1 && until == bean.keptPause, true)
  check(bean.sent.filter { $0 == Bean.startFrame() }.count, 0, "no start of its own: the bean was recording")

  sync = BeanSync(tag: "D3200-0A0B", stateFile: state, chunks: chunks, io: bean)  // the app killed meanwhile
  bean.pausing = { [unowned sync] in sync.pausing }
  check(sync.pausedUntil, until)
  bean.script = Array(repeating: {}, count: 90)
  // the end of the script, or the stall guard back on after the resume (this fake sends no live audio after it)
  _ = error((any Error).self) { try sync.session(since: t1 - 1000, steps: "") }
  check(bean.logs.contains { $0 == ("resume", "暂停到时，恢复录音") }, true, "\(bean.logs)")
  check(bean.sentAt[bean.sent.lastIndex { $0 == Bean.startFrame() }!] >= until, true, "started after the end")
  check([sync.pausedUntil, bean.keptPause], [0, 0])

  bean.recording = false; bean.open = 0; bean.listed = []
  let before = bean.sent.count
  bean.script = Array(repeating: {}, count: 4)
  bean.onReady = { sync.request(.pause(300)) }
  _ = error(BeanSync.Gone.self) { try sync.session(since: t1 - 1000, steps: "") }
  check(bean.sent.dropFirst(before).contains { $0 == Bean.pauseFrame() }, false, "not recording: no pause")
  check(bean.logs.contains { $0.0 == "pause" && $0.1.contains("没在录音") }, true)

  // An unconfirmed pause must never schedule a start.
  bean.recording = true; bean.open = id; bean.list(id, 0); bean.pauseLost = true
  let sent = bean.sent.count
  bean.script = Array(repeating: {}, count: 30)
  bean.onReady = { sync.request(.pause(300)) }
  _ = error(BeanSync.Gone.self) { try sync.session(since: t1 - 1000, steps: "") }
  check(bean.logs.contains { $0.0 == "pause" && $0.1.contains("没成") }, true, "\(bean.logs)")
  check(bean.sent.dropFirst(sent).contains { $0 == Bean.startFrame() }, false, "failed pause cannot start")
  check(sync.pausedUntil, 0)
}

/// Stop cancels the persisted pause immediately. An echo alone must not report success.
for echoOnly in [false, true] {
  let dir = tmp(), bean = FakeBean(t0)
  bean.recording = true; bean.open = t0 / 1000; bean.list(bean.open, 0)
  bean.keptPause = t0 + 5000; bean.stopEchoOnly = echoOnly; bean.debugStop = true
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"), chunks: dir.appendingPathComponent("chunks"), io: bean)
  var replies: [Bool] = []
  check(sync.request(.start), false)
  bean.onReady = {
    check(sync.request(.stop) { replies.append($0) }, true)
    check(bean.keptPause, 0)
    check(sync.request(.start), false)
  }
  bean.script = Array(repeating: {}, count: 12)
  _ = error(BeanSync.Gone.self) { try sync.session(since: t0 - 1000, steps: "") }
  check(replies, [!echoOnly])
  check(sync.recording, echoOnly)
  check(sync.pausedUntil, 0)
  check(bean.t > t0 + 5000, true)
  check(bean.sent.filter { $0 == Bean.stopFrame() }.count, 1)
  check(bean.sent.contains(Bean.startFrame()), false)
}

/// FastTask's ledger (SU-859): a task a tap. 12-15 17:43 a tap 16 s after a skip went on with the skip's task (100%,
/// 「快传结束」) and iOS expired it a second into the background.
do {
  final class Task {}
  // a skip, a tap at once: the skip's task completed then, the next tap's task its own
  let l = FastLedger<Task>(), t1 = Task(), t2 = Task()
  var b = l.begin()
  check(b.tap, 1); check(b.old == nil, true)
  check(l.launched(t1, 1, 1000), true); check(l.kept, .running)
  let e = l.end(early: true)
  check(e.task === t1, true, "a skip: completed now"); check(l.kept, .none)
  check(l.graceOver(e.tap) == nil, true, "nothing left for a grace")
  b = l.begin()
  check(b.tap, 2); check(b.old == nil, true, "not the skip's task")
  check(l.launched(t2, 2, 2000), true); check(l.kept, .running)
  check(l.expired(t1, 3000) == nil, true, "the skip's task not this tap's")
  check(l.kept, .running)
}
do {
  final class Task {}
  // a tap within the 20 s after a transfer: the last task completed at once, a new one submitted
  let l = FastLedger<Task>(), t1 = Task(), t2 = Task()
  _ = l.begin(); _ = l.launched(t1, 1, 0)
  check(l.progress(500, 1000, 10_000), 500)
  check(l.progress(2000, 1000, 11_000), 999, "the whole only at the end")
  let e = l.end(early: false)
  check(e.task === t1, true); check(l.kept, .running, "kept for the grace")
  let b = l.begin()
  check(b.tap, 2); check(b.old === t1, true, "the last task completed at the tap"); check(l.kept, .none)
  check(l.graceOver(e.tap) == nil, true, "the grace's end leaves the new tap alone")
  check(l.launched(t1, 1, 12_000), false, "a late launch of the last tap's: completed")
  check(l.launched(t2, 2, 12_000), true); check(l.kept, .running)
  check(l.progress(100, 1000, 12_500), 100, "the new task starts from its own progress")
  // its end, the grace over: completed then
  let e2 = l.end(early: false)
  check(l.graceOver(e.tap) == nil, true, "the last tap's timer leaves this tap's grace alone"); check(l.kept, .running)
  check(l.graceOver(e2.tap) === t2, true); check(l.kept, .none)
}
do {
  final class Task {}
  // expired in the background mid-transfer: stopped, with what to tell the causes apart
  let l = FastLedger<Task>(), t = Task()
  _ = l.begin(); _ = l.launched(t, 1, 1000)
  _ = l.progress(300, 1000, 5000)
  let f = l.expired(t, 6200)
  check(l.kept, .stopped)
  check(f?["completed"] as? Int64, 300); check(f?["total"] as? Int, 1000)
  check(f?["since_progress_ms"] as? Int64, 1200); check(f?["age_ms"] as? Int64, 5200)
  check(f?["tap"] as? Int, 1); check(f?["transfer"] as? Bool, true)
  check(l.progress(400, 1000, 7000) == nil, true, "no task: nothing shown")
  check(l.expired(t, 7000) == nil, true, "once")
  // a tap after it: not stopped any more
  _ = l.end(early: false); _ = l.begin(); check(l.kept, .none)
  // ended before iOS ran it: its launch completes it
  _ = l.end(early: true)
  check(l.launched(Task(), 2, 8000), false); check(l.kept, .none)
}

/// Stopping the bean during a realtime=1 live read (e.g. after too_slow fallback on a 0.67x BLE link, where the bean
/// still has minutes of buffered tail units queued after 0x1882 [0]): cuts at once instead of waiting minutes to drain
/// the tail without syncTotal, and the next connection starts closed-file catch-up (syncTotalKb > 0) for both the hole
/// and the tail; each unit once, no auto-restart.
do {
  let r = rec(100, [(0, 1000)], watched: false)  // the bean at unit 5000, phone has 0..<1000
  var stoppedAt: Int64 = 0
  var totalUnits: Int64 = 0
  r.bean.onTransfer = { file, from, realtime in
    if file == r.bean.open && !realtime {
      // slow realtime=0 at 33.3 u/s (30 ms/unit) -> triggers too_slow after 60 s -> switches to live_fallback (realtime=1)
      r.bean.header(file, 0xFFFF_FFFF)
      r.bean.units(file, Array(from..<(from + 6000)), ms: 30)
    } else if file == r.bean.open && realtime {
      // realtime=1 starts at live (~8000), runs at 33.3 u/s, then bean stops while 6000 buffered tail units (~3 min at
      // 30 ms/unit) are still queued behind the stop event
      let start = max(Int64(0), (r.bean.t - r.bean.openAt) / Bean.frameMs)
      r.bean.header(file, 0xFFFF_FFFF)
      r.bean.units(file, Array(start..<(start + 300)), ms: 30)
      r.bean.script.append {
        stoppedAt = r.bean.t
        totalUnits = start + 6300
        r.bean.recording = false; r.bean.open = 0; r.bean.list(r.id, totalUnits * Bean.frameMs)
        r.bean.push(0x1882, [0])
        // 6000 more buffered tail units at 30 ms each = 180 s (3 min) if not cut at stop
        r.bean.units(file, Array((start + 300)..<totalUnits), ms: 30)
      }
    } else {
      check(r.sync.syncTotalKb > 0, true, "closed-file catch-up shows syncTotalKb progress immediately")
      r.bean.header(file, totalUnits * Int64(Bean.unit))
      r.bean.units(file, Array(from..<totalUnits), last: totalUnits - 1, ms: 1)
      r.bean.complete(file)
    }
  }
  // Session 1: realtime=0 triggers too_slow -> Again
  check(session(r, BeanSync.Again.self).description.contains("of real time"), true)
  // Session 2: live_fallback realtime=1 hits stop -> must cut immediately (< 1 s after stop, NOT 180 s!)
  check(session(r, BeanSync.Again.self).description, "file \(r.id): the bean stopped, the rest as a catch-up")
  check(stoppedAt > 0, true, "stop fired")
  check(r.bean.t - stoppedAt < 1000, true, "cut immediately on stop (\(r.bean.t - stoppedAt) ms), not after draining 3-min tail")
  check(r.bean.logs.contains { $0.0 == "bean_xfer" && $0.1.contains("结束实时读并断开重连") }, true)
  // Session 3+: closed-file backlog fetches the pre-fallback hole and post-stop tail cleanly
  for _ in 0..<4 {
    do { try r.sync.session(since: 0, steps: "") } catch is BeanSync.Again { continue } catch is BeanSync.Gone { break } catch { check("unexpected \(error)", "") }
  }
  check(r.have, [[0, totalUnits]])
  check(r.sync.gap(r.f), nil)
  check(r.bean.starts, 0, "stop holds across catch-up reconnect: no auto-start")
  check(piecesIn(r.chunks).reduce(Int64(0)) { $0 + $1.n }, totalUnits - 1000, "each newly fetched unit once")
  onlyReads(r.bean)
}

/// BeanSlowWatch: detects sustained 0.67x BLE throttling (3 consecutive >=30 s windows in [15, 42) u/s), ignores
/// 1-2 min transient dips, short windows, stalls (<15 u/s) and duplicate samples in the same minute, keeps the same
/// episode across slow samples and single normal blips, clears after 2 normal (>=45 u/s) windows or 30 min idle.
do {
  var w = BeanSlowWatch()
  // 1-min dip -> no trigger
  check(w.observe(unitsS: 34.0, windowMs: 60_000, now: 60_000), false)
  check(w.active, false)
  check(w.observe(unitsS: 50.0, windowMs: 60_000, now: 120_000), false)
  check(w.active, false)
  // 2-min dip -> no trigger
  check(w.observe(unitsS: 35.0, windowMs: 60_000, now: 180_000), false)
  check(w.observe(unitsS: 34.0, windowMs: 60_000, now: 240_000), false)
  check(w.active, false)
  // short window (<30 s) and duplicate (<45 s) ignored
  check(w.observe(unitsS: 33.0, windowMs: 10_000, now: 300_000), false)
  check(w.active, false)
  check(w.observe(unitsS: 33.0, windowMs: 60_000, now: 260_000), false)
  check(w.active, false)
  // 3rd consecutive slow window -> enters episode 1
  check(w.observe(unitsS: 33.6, windowMs: 60_000, now: 300_000), true)
  check(w.active, true)
  check(w.episode, 1)
  check(w.since, 120_000)
  check(w.unitsS, 33.6)
  // single normal blip & hysteresis band [42, 45) keep episode 1 active
  check(w.observe(unitsS: 50.0, windowMs: 60_000, now: 360_000), false)
  check(w.active, true)
  check(w.observe(unitsS: 43.0, windowMs: 60_000, now: 420_000), false)
  check(w.active, true)
  check(w.observe(unitsS: 34.2, windowMs: 60_000, now: 480_000), false)
  check(w.episode, 1)
  check(w.unitsS, 34.2)
  // 2 consecutive normal windows -> clears episode 1
  check(w.observe(unitsS: 50.0, windowMs: 60_000, now: 540_000), false)
  check(w.active, true)
  check(w.observe(unitsS: 50.1, windowMs: 60_000, now: 600_000), true)
  check(w.active, false)
  check(w.state == nil, true)
  // new sustained slow episode -> episode 2
  check(w.observe(unitsS: 34.0, windowMs: 60_000, now: 660_000), false)
  check(w.observe(unitsS: 34.0, windowMs: 60_000, now: 720_000), false)
  check(w.observe(unitsS: 34.0, windowMs: 60_000, now: 780_000), true)
  check(w.active, true)
  check(w.episode, 2)
  // 30-minute idle gap expires active episode
  check(w.expire(now: 780_000 + BeanSlowWatch.staleMs - 1), false)
  check(w.active, true)
  check(w.expire(now: 780_000 + BeanSlowWatch.staleMs), true)
  check(w.active, false)
  // stall (<15 u/s) never enters slow mode
  check(w.observe(unitsS: 2.0, windowMs: 60_000, now: 3_000_000), false)
  check(w.observe(unitsS: 2.0, windowMs: 60_000, now: 3_060_000), false)
  check(w.observe(unitsS: 2.0, windowMs: 60_000, now: 3_120_000), false)
  check(w.active, false)
}

/// BeanSync integrates BeanSlowWatch across too_slow reconnects and emits bleSlow + bean_ble_slow once per episode.
do {
  let r = rec(100, [(0, 1000)], watched: false)
  r.bean.onTransfer = { file, from, realtime in
    if !realtime {
      // 1st minute: slow realtime=0 -> triggers too_slow -> feeds 1st slow sample
      r.bean.header(file, 0xFFFF_FFFF)
      r.bean.units(file, Array(from..<(from + 6000)), ms: 30)
    } else {
      // 2nd & 3rd minutes: realtime=1 stays at 33.3 u/s -> triggers bleSlow episode 1 on the 3rd minute
      let start = max(Int64(0), (r.bean.t - r.bean.openAt) / Bean.frameMs)
      r.bean.header(file, 0xFFFF_FFFF)
      r.bean.units(file, Array(start..<(start + 4500)), ms: 30)  // 135 s at 33.3 u/s (two 60 s reports)
      r.bean.script = [{ throw BeanSync.Gone("done") }]
    }
  }
  until(r)
  check(r.sync.bleSlow?["episode"] as? Int, 1)
  check((30.0...36.0).contains(r.sync.bleSlow?["units_s"] as? Double ?? 0), true)
  check(r.bean.logs.filter { $0.0 == "bean_ble_slow" }.count, 1, "logged once on entering episode 1")
}

/// BeanSlowReconnect unit checks: gating (CarAudio/watched/Wi-Fi/DFU/paused/not_slow/episode_used/in_flight/cooldown),
/// 15-25 s jitter bounds, teardown wait/held tracking, and >=45 u/s recovery判定.
do {
  var c = BeanSlowReconnect()
  // CarAudio detection checks both audio_out and audio_in
  check(BeanSlowReconnect.isCarAudio(["audio_out": ["Speaker"]]), false)
  check(BeanSlowReconnect.isCarAudio(["audio_out": ["CarAudio"]]), true)
  check(BeanSlowReconnect.isCarAudio(["audio_in": ["CarAudio"]]), true)

  // Auto gates
  check(c.autoGate(slowActive: false, episode: 1, currentRate: 33.5, carAudio: false, watched: false, wifi: false, dfu: false, paused: false), .block("not_slow"))
  check(c.autoGate(slowActive: true, episode: 1, currentRate: 48.0, carAudio: false, watched: false, wifi: false, dfu: false, paused: false), .block("not_slow"))
  check(c.autoGate(slowActive: true, episode: 1, currentRate: 5.0, carAudio: false, watched: false, wifi: false, dfu: false, paused: false), .block("not_slow"))
  check(c.autoGate(slowActive: true, episode: 1, currentRate: 33.5, carAudio: true, watched: false, wifi: false, dfu: false, paused: false), .block("car_audio"))
  check(c.autoGate(slowActive: true, episode: 1, currentRate: 33.5, carAudio: false, watched: true, wifi: false, dfu: false, paused: false), .block("watched"))
  check(c.autoGate(slowActive: true, episode: 1, currentRate: 33.5, carAudio: false, watched: false, wifi: true, dfu: false, paused: false), .block("wifi"))
  check(c.autoGate(slowActive: true, episode: 1, currentRate: 33.5, carAudio: false, watched: false, wifi: false, dfu: true, paused: false), .block("dfu"))
  check(c.autoGate(slowActive: true, episode: 1, currentRate: 33.5, carAudio: false, watched: false, wifi: false, dfu: false, paused: true), .block("paused"))
  check(c.autoGate(slowActive: true, episode: 1, currentRate: 33.5, carAudio: false, watched: false, wifi: false, dfu: false, paused: false), .allow)

  // Jitter bounds & deterministic mapping
  let pMin = c.begin(trigger: .auto, episode: 1, rateBefore: 33.64, carAudio: false, watched: false, recording: true, now: 1_000_000, jitter: 0.0)
  check(pMin.delayMs, 15_000)
  check(pMin.rateBefore, 33.6)
  check(c.autoGate(slowActive: true, episode: 1, currentRate: 33.5, carAudio: false, watched: false, wifi: false, dfu: false, paused: false), .block("in_flight"))
  check(c.manualGate(wifi: false, dfu: false, now: 1_001_000), .block("in_flight"))

  // Wait result with held=false, then post-reconnect outcome (>=45 u/s recovered)
  let pending = c.noteWait(heldAfterCancel: true, heldBeforeReconnect: false, heldReleasedMs: 1_400, actualDelayMs: 15_000, abortedWhy: nil)
  check(pending?.heldBeforeReconnect, false)
  // Same episode blocked forever for auto; manual blocked by 90 s cooldown
  check(c.autoGate(slowActive: true, episode: 1, currentRate: 33.5, carAudio: false, watched: false, wifi: false, dfu: false, paused: false), .block("episode_used"))
  check(c.manualGate(wifi: false, dfu: false, now: 1_089_999), .block("cooldown"))
  check(c.manualGate(wifi: false, dfu: false, now: 1_090_000), .allow)
  check(c.manualGate(wifi: true, dfu: false, now: 1_090_000), .block("wifi"))
  check(c.manualGate(wifi: false, dfu: true, now: 1_090_000), .block("dfu"))

  // Post-reconnect rate evaluation: ignores short window (<30 s), accepts >=30 s window, boundary 45.0 vs 44.9
  c.noteConnected(now: 1_016_000)
  check(c.observePostRate(unitsS: 50.0, windowMs: 15_000, carAudio: false, watched: false, now: 1_031_000) == nil, true)
  let out1 = c.observePostRate(unitsS: 45.0, windowMs: 60_000, carAudio: false, watched: false, now: 1_076_000)
  check(out1?.recovered, true)
  check(out1?.rateAfter, 45.0)
  check(out1?.heldBeforeReconnect, false)
  check(out1?.heldReleasedMs, 1_400)
  // Consumed once
  check(c.observePostRate(unitsS: 50.0, windowMs: 60_000, carAudio: false, watched: false, now: 1_136_000) == nil, true)

  // Episode 2 allowed; rounding boundary consistency (44.94 -> 44.9/false, 44.96 -> 45.0/true);
  // bg_expire and bg_low still track outcome, while no_bg_task/wifi/dfu/stopped drop it.
  check(c.autoGate(slowActive: true, episode: 2, currentRate: 34.0, carAudio: false, watched: false, wifi: false, dfu: false, paused: false), .allow)
  let pMax = c.begin(trigger: .auto, episode: 2, rateBefore: 34.0, carAudio: false, watched: false, recording: true, now: 2_000_000, jitter: 1.0)
  check(pMax.delayMs, 25_000)
  _ = c.noteWait(heldAfterCancel: true, heldBeforeReconnect: true, heldReleasedMs: nil, actualDelayMs: 19_500, abortedWhy: "bg_expire")
  c.noteConnected(now: 2_021_000)
  let out2 = c.observePostRate(unitsS: 44.94, windowMs: 60_000, carAudio: false, watched: false, now: 2_081_000)
  check(out2?.rateAfter, 44.9)
  check(out2?.recovered, false)
  check(out2?.abortedWhy, "bg_expire")
  check(out2?.heldBeforeReconnect, true)

  // 44.96 rounds to 45.0 -> recovered must also be true (consistent with rate_after)
  _ = c.begin(trigger: .manual, episode: 2, rateBefore: 33.8, carAudio: false, watched: false, recording: true, now: 2_200_000, jitter: 0.5)
  _ = c.noteWait(heldAfterCancel: nil, heldBeforeReconnect: nil, heldReleasedMs: nil, actualDelayMs: 18_000, abortedWhy: "bg_low")
  c.noteConnected(now: 2_219_000)
  let outRound = c.observePostRate(unitsS: 44.96, windowMs: 60_000, carAudio: false, watched: false, now: 2_279_000)
  check(outRound?.rateAfter, 45.0)
  check(outRound?.recovered, true)
  check(outRound?.abortedWhy, "bg_low")
  check(outRound?.heldBeforeReconnect == nil, true)

  // Aborted by no_bg_task or wifi does not record pendingOutcome
  for abortWhy in ["no_bg_task", "wifi"] {
    _ = c.begin(trigger: .manual, episode: 2, rateBefore: 34.0, carAudio: false, watched: false, recording: false, now: 3_000_000, jitter: 0.5)
    _ = c.noteWait(heldAfterCancel: false, heldBeforeReconnect: false, heldReleasedMs: 0, actualDelayMs: 0, abortedWhy: abortWhy)
    c.noteConnected(now: 3_010_000)
    check(c.observePostRate(unitsS: 50.0, windowMs: 60_000, carAudio: false, watched: false, now: 3_070_000) == nil, true, "\(abortWhy) drops pendingOutcome")
  }

  // Random jitter stays strictly within [15_000, 25_000] ms
  for i in 0..<40 {
    var rnd = BeanSlowReconnect()
    let p = rnd.begin(trigger: .auto, episode: 1, rateBefore: 33.3, carAudio: false, watched: false, recording: true, now: Int64(i) * 1000)
    check((BeanSlowReconnect.minDelayMs...BeanSlowReconnect.maxDelayMs).contains(p.delayMs), true, "delayMs in 15..25 s: \(p.delayMs)")
  }
}

/// BeanSync Scheme B auto slow-BLE reconnect: triggers at most once per episode with 15-25 s plan, keeps recording
/// intact (onlyReads), records start/reconnect/outcome device_log fields, and reports recovered=true at >=45 u/s.
do {
  let r = rec(100, [(0, 1000)], watched: false)
  r.sync.slowReconnectJitter = 0.5  // 20.0 s
  var sessionIdx = 0
  r.bean.onTransfer = { file, from, realtime in
    sessionIdx += 1
    if sessionIdx == 1 {
      // Minute 1: slow realtime=0 -> too_slow (slow streak 1)
      r.bean.header(file, 0xFFFF_FFFF)
      r.bean.units(file, Array(from..<(from + 6000)), ms: 30)
    } else if sessionIdx == 2 {
      // Minutes 2 & 3: slow realtime=1 -> enters episode 1 at minute 3 -> triggers auto slowReconnect Again
      let start = max(Int64(0), (r.bean.t - r.bean.openAt) / Bean.frameMs)
      r.bean.header(file, 0xFFFF_FFFF)
      r.bean.units(file, Array(start..<(start + 6000)), ms: 30)
    } else {
      // Post-reconnect session: recovers to 50.0 u/s (20 ms/unit) for >65 s -> emits outcome(recovered: true)
      let start = max(Int64(0), (r.bean.t - r.bean.openAt) / Bean.frameMs)
      r.bean.header(file, 0xFFFF_FFFF)
      r.bean.units(file, Array(start..<(start + 3500)), ms: 20)
      r.bean.script = [{ throw BeanSync.Gone("done") }]
    }
  }
  // Session 1: too_slow (no slowReconnect yet)
  let e1 = session(r, BeanSync.Again.self)
  check(e1.slowReconnect == nil, true, "no slow reconnect on 1st slow minute")
  // Session 2: 3rd slow minute triggers auto slowReconnect with 20 s delay
  let e2 = session(r, BeanSync.Again.self)
  check(e2.slowReconnect?.trigger, BeanSlowReconnect.Trigger.auto)
  check(e2.slowReconnect?.episode, 1)
  check(e2.slowReconnect?.delayMs, 20_000)
  // Simulate BeanLink teardown wait (held=true -> held=false in 1.2 s, total 20.0 s)
  r.bean.t += 20_000
  r.sync.slowReconnectWaited(heldAfterCancel: true, heldBeforeReconnect: false, heldReleasedMs: 1_200, actualDelayMs: 20_000, abortedWhy: nil)
  // Session 3: reconnects and runs at 50 u/s -> outcome logged with recovered=true
  r.bean.t += 1_000
  check(session(r, BeanSync.Gone.self).description, "done")
  let phases = r.bean.logFields.enumerated().compactMap { i, f in r.bean.logs[i].0 == "bean_ble_slow_reconnect" ? f["phase"] as? String : nil }
  check(phases, ["start", "reconnect", "outcome"])
  let out = r.bean.logFields.enumerated().first { i, f in r.bean.logs[i].0 == "bean_ble_slow_reconnect" && f["phase"] as? String == "outcome" }!.1
  check(out["episode"] as? Int, 1)
  check(out["trigger"] as? String, "auto")
  check(out["delay_s"] as? Double, 20.0)
  check(out["held_before_reconnect"] as? Bool, false)
  check(out["car_audio"] as? Bool, false)
  check(out["watched"] as? Bool, false)
  check(out["recovered"] as? Bool, true)
  check((out["rate_after"] as? Double ?? 0) >= 45.0, true)
  onlyReads(r.bean)  // recording stayed untouched on the bean
}

/// BeanSync Scheme B gating & anti-storm: CarAudio, watched, and DFU block auto reconnect (logging skip once per
/// episode); once CarAudio clears in the same episode, auto triggers once and never loops even if still slow.
do {
  // 1) CarAudio blocks auto, then clearing CarAudio allows the single auto attempt, then staying slow does not retry
  let r = rec(100, [(0, 1000)], watched: false)
  r.bean.phoneStateNow["audio_out"] = ["CarAudio"]
  r.sync.slowReconnectJitter = 0.25  // 17.5 s
  var sessionIdx = 0
  r.bean.onTransfer = { file, from, realtime in
    sessionIdx += 1
    if sessionIdx == 1 {
      r.bean.header(file, 0xFFFF_FFFF)
      r.bean.units(file, Array(from..<(from + 6000)), ms: 30)
    } else if sessionIdx == 2 {
      // Minutes 2 & 3 under CarAudio (minute 3 enters ep 1 -> skipped), then minute 4 without CarAudio -> triggers auto!
      let start = max(Int64(0), (r.bean.t - r.bean.openAt) / Bean.frameMs)
      r.bean.header(file, 0xFFFF_FFFF)
      r.bean.units(file, Array(start..<(start + 4500)), ms: 30)  // 135 s (2 reports under CarAudio)
      r.bean.script.append {
        r.bean.phoneStateNow["audio_out"] = ["Speaker"]
        r.bean.units(file, Array((start + 4500)..<(start + 7500)), ms: 30)  // +90 s without CarAudio -> triggers auto
      }
    } else {
      // Stays slow for 3 more minutes after reconnect -> must NOT trigger a 2nd auto reconnect in episode 1
      let start = max(Int64(0), (r.bean.t - r.bean.openAt) / Bean.frameMs)
      r.bean.header(file, 0xFFFF_FFFF)
      r.bean.units(file, Array(start..<(start + 6500)), ms: 30)  // 195 s (3 slow reports)
      r.bean.script = [{ throw BeanSync.Gone("done") }]
    }
  }
  _ = session(r, BeanSync.Again.self)  // too_slow
  let e2 = session(r, BeanSync.Again.self)  // auto slow reconnect after CarAudio clears
  check(e2.slowReconnect?.episode, 1)
  check(e2.slowReconnect?.delayMs, 17_500)
  r.bean.t += 17_500
  r.sync.slowReconnectWaited(heldAfterCancel: false, heldBeforeReconnect: false, heldReleasedMs: 0, actualDelayMs: 17_500, abortedWhy: nil)
  check(session(r, BeanSync.Gone.self).description, "done")
  let logs = r.bean.logFields.enumerated().compactMap { i, f in r.bean.logs[i].0 == "bean_ble_slow_reconnect" ? f : nil }
  check(logs.filter { $0["phase"] as? String == "skip" && $0["reason"] as? String == "car_audio" }.count, 1)
  check(logs.filter { $0["phase"] as? String == "start" }.count, 1, "at most 1 auto reconnect per episode")
  let outcome = logs.first { $0["phase"] as? String == "outcome" }!
  check(outcome["recovered"] as? Bool, false)
  onlyReads(r.bean)

  // 2) watched=true and dfuBusy=true each block auto reconnect completely
  for mode in ["watched", "dfu"] {
    let g = rec(100, [(0, 1000)], watched: mode == "watched")
    g.bean.isDfuBusy = mode == "dfu"
    g.bean.onTransfer = { file, from, realtime in
      if !realtime {
        g.bean.header(file, 0xFFFF_FFFF)
        g.bean.units(file, Array(from..<(from + 6000)), ms: 30)
      } else {
        let start = max(Int64(0), (g.bean.t - g.bean.openAt) / Bean.frameMs)
        g.bean.header(file, 0xFFFF_FFFF)
        g.bean.units(file, Array(start..<(start + 6500)), ms: 30)  // >3 min slow
        g.bean.script = [{ throw BeanSync.Gone("done") }]
      }
    }
    until(g)
    let evs = g.bean.logFields.enumerated().compactMap { i, f in g.bean.logs[i].0 == "bean_ble_slow_reconnect" ? f : nil }
    check(evs.contains { $0["phase"] as? String == "start" }, false, "\(mode) blocks auto slow reconnect")
    check(evs.contains { $0["phase"] as? String == "skip" && $0["reason"] as? String == mode }, true, "\(mode) skip logged")
  }
}

/// BeanSync manual slow-BLE reconnect: uses same 15-25 s teardown path, enforces 90 s cooldown, blocks during DFU.
do {
  let r = rec(100, [(0, 1000)], watched: false)
  r.sync.slowReconnectJitter = 0.0  // 15.0 s
  r.bean.phoneStateNow["audio_out"] = ["CarAudio"]  // keep auto blocked so manual is exercised cleanly
  var sessionIdx = 0
  r.bean.onTransfer = { file, from, realtime in
    sessionIdx += 1
    if sessionIdx == 1 {
      r.bean.header(file, 0xFFFF_FFFF)
      r.bean.units(file, Array(from..<(from + 6000)), ms: 30)
    } else if sessionIdx == 2 {
      let start = max(Int64(0), (r.bean.t - r.bean.openAt) / Bean.frameMs)
      r.bean.header(file, 0xFFFF_FFFF)
      r.bean.units(file, Array(start..<(start + 4500)), ms: 30)  // enters ep 1 under CarAudio
      r.bean.script.append {
        r.bean.slowReconnectAsk = true  // manual trigger from UI
        r.bean.units(file, Array((start + 4500)..<(start + 4600)), ms: 30)
      }
    } else {
      // Immediately ask manual again within 90 s cooldown -> must be skipped, then recover at 50 u/s
      let start = max(Int64(0), (r.bean.t - r.bean.openAt) / Bean.frameMs)
      r.bean.header(file, 0xFFFF_FFFF)
      r.bean.units(file, Array(start..<(start + 100)), ms: 20)
      r.bean.script.append {
        r.bean.slowReconnectAsk = true  // within cooldown -> skipped!
        r.bean.units(file, Array((start + 100)..<(start + 3500)), ms: 20)
      }
      r.bean.script.append { throw BeanSync.Gone("done") }
    }
  }
  _ = session(r, BeanSync.Again.self)  // too_slow
  let manual = session(r, BeanSync.Again.self)
  check(manual.slowReconnect?.trigger, BeanSlowReconnect.Trigger.manual)
  check(manual.slowReconnect?.delayMs, 15_000)
  check(manual.slowReconnect?.carAudio, true)
  r.bean.t += 15_000
  r.sync.slowReconnectWaited(heldAfterCancel: true, heldBeforeReconnect: false, heldReleasedMs: 800, actualDelayMs: 15_000, abortedWhy: nil)
  check(session(r, BeanSync.Gone.self).description, "done")
  let evs = r.bean.logFields.enumerated().compactMap { i, f in r.bean.logs[i].0 == "bean_ble_slow_reconnect" ? f : nil }
  check(evs.filter { $0["phase"] as? String == "start" && $0["trigger"] as? String == "manual" }.count, 1)
  check(evs.contains { $0["phase"] as? String == "skip" && $0["trigger"] as? String == "manual" && $0["reason"] as? String == "cooldown" }, true)
  check(evs.contains { $0["phase"] as? String == "outcome" && $0["trigger"] as? String == "manual" && $0["recovered"] as? Bool == true }, true)
  onlyReads(r.bean)
}

/// Source contract check: BeanLink.swift, Dfu.swift, and Recorder.swift wire Scheme B teardown wait, background
/// safety, held probe, thread-safe Dfu.busy, and manual trigger.
do {
  let runner = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Runner")
  let link = try! String(contentsOf: runner.appendingPathComponent("BeanLink.swift"), encoding: .utf8)
  for sym in ["waitForSlowReconnect", "slowReconnectWaited", "askSlowReconnect", "retrieveConnectedPeripherals",
              "cancelPeripheralConnection", "func dfuBusy()", "func slowReconnectAsked()", "bleSlowReconnect",
              "no_bg_task", "bg_low", "backgroundTimeRemaining", "defer { endSlowWaitTask() }",
              "isPeripheralHeld(cancelIfConnected: Bool = false) -> Bool?"] {
    check(link.contains(sym), true, "BeanLink.swift contains \(sym)")
  }
  let recSwift = try! String(contentsOf: runner.appendingPathComponent("Recorder.swift"), encoding: .utf8)
  check(recSwift.contains("case \"beanSlowReconnect\":"), true, "Recorder.swift handles beanSlowReconnect")
  let dfuSwift = try! String(contentsOf: runner.appendingPathComponent("Dfu.swift"), encoding: .utf8)
  check(dfuSwift.contains("@Shared static var busy = false"), true, "Dfu.swift marks busy @Shared")
}

// MARK: capture_upload BeanHotspotConfig wiring (PROTOCOLS.md §2.7)
do {
  // Custom lateMs threshold in Bean.joinMissed
  check(Bean.joinMissed(0, applied: 10_000, answered: 10_000, lateMs: 10_000), "beanWifiJoinLate", "custom lateMs=10s triggers at 10s")
  check(Bean.joinMissed(0, applied: 9_999, answered: 9_999, lateMs: 10_000), nil, "custom lateMs=10s ignores 9.999s")
  check(Bean.joinMissed(0, applied: 500, answered: 15_000, lateMs: 10_000), "beanWifiNoAsk", "applied < 1s returns beanWifiNoAsk")

  // Custom joinReopens=1 caps late-join reopens to 1 (2 opens total: initial + 1 reopen)
  let dir = tmp()
  let bean = FakeBean(t0)
  bean.customHotspotConfig = BeanHotspotConfig(joinTimeoutS: 60, joinLateS: 10, joinReopens: 1, reopens: 8,
                                               fileRetries: 2, dayTries: 5, packetGapMs: 0, fileGapMs: 0)
  bean.list((t0 - 600_000) / 1000, 60_000)
  bean.wifiAsk = true
  bean.joinFails = Array(repeating: Bean.Fail("join: answered 12 s after the hotspot opened", note: "beanWifiJoinLate"), count: 5)
  bean.script = Array(repeating: {}, count: 120)
  let sync = BeanSync(tag: "D3200-0A0B", stateFile: dir.appendingPathComponent("state.json"),
                      chunks: dir.appendingPathComponent("chunks"), io: bean)
  for _ in 0..<4 {
    do {
      try sync.session(since: t0 - 3_600_000, steps: "")
    } catch is BeanSync.Again {
      continue
    } catch is BeanSync.Gone {
      break
    } catch {
      print("unexpected error: \(error)"); exit(1)
    }
  }
  var hotspotOpens = 0
  for pkt in bean.sent where pkt.count > 6 {
    if pkt[5] == 0x1A && pkt[6] == 0x05 { hotspotOpens += 1 }
  }
  check(hotspotOpens, 2, "custom joinReopens=1 opens hotspot twice (initial + 1 reopen)")

  // Lowering bean_day_tries below accumulated tries still triggers 24 h wait via >= comparison
  let d2 = tmp()
  let b2 = FakeBean(t0)
  b2.customHotspotConfig = BeanHotspotConfig(dayTries: 5)
  let fid = (t0 - 600_000) / 1000
  b2.list(fid, 60_000)
  b2.onTransfer = { file, _, _ in b2.header(file, 0, code: 2) }
  b2.script = Array(repeating: {}, count: 30)
  let s2 = BeanSync(tag: "D3200-0A0B", stateFile: d2.appendingPathComponent("state.json"),
                    chunks: d2.appendingPathComponent("chunks"), io: b2)
  _ = error(BeanSync.Gone.self) { try s2.session(since: t0 - 3_600_000, steps: "") }
  // Simulate tries already at 3 and server lowering dayTries to 2
  s2.files[fid]?.tries = 3
  s2.files[fid]?.wait = 0
  b2.customHotspotConfig = BeanHotspotConfig(dayTries: 2)
  b2.script = Array(repeating: {}, count: 10)
  _ = error(BeanSync.Gone.self) { try s2.session(since: t0 - 3_600_000, steps: "") }
  check((s2.files[fid]?.wait ?? 0) > b2.t, true, "lowering dayTries triggers 24h wait via >=")
}

// MARK: P1-A fast-transfer mutex lifecycle (early finish releases lock; reopen keeps lock until done)
do {
  BeanWifiMutex.reset()
  defer { BeanWifiMutex.reset() }
  let dir = tmp()
  let beanA = FakeBean(t0)
  var leaseA = BeanWifiMutex.acquire("D3200-AAAA")
  check(leaseA != nil, true, "bean A acquires fast-transfer mutex on tap")
  beanA.onWifiFinished = {
    if let l = leaseA {
      leaseA = nil
      BeanWifiMutex.release("D3200-AAAA", lease: l)
    }
  }
  let syncA = BeanSync(tag: "D3200-AAAA", stateFile: dir.appendingPathComponent("stateA.json"),
                       chunks: dir.appendingPathComponent("chunksA"), io: beanA)
  syncA.wifiStep = ["step": "asked"]
  beanA.wifiAsk = true
  beanA.script = Array(repeating: {}, count: 10)
  _ = error(BeanSync.Gone.self) { try syncA.session(since: t0 - 3_600_000, steps: "") }
  check(syncA.wifiStep?["step"] as? String, "done", "no-backlog fast transfer reaches step=done")
  check(BeanWifiMutex.holder(), nil, "mutex released when bean A finishes early with no backlog")
  let leaseB = BeanWifiMutex.acquire("D3200-BBBB")
  check(leaseB != nil, true, "bean B can acquire mutex after bean A early finish")
  check(BeanWifiMutex.holder(), "D3200-BBBB", "bean B now holds mutex")
}

print("bean check: all passed")
