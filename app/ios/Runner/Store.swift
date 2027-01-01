// The BLE recorder's record stream (firmware src/lr_store.h, reference client firmware/devkit/lr_sync.py), port of the
// Android app's Store.kt: files of 'A' records (consecutive 10 ms Opus frames from `first`) and 'T' records (frame
// `frame` was at the phone's `epochMs`), named boot << 16 | segment. A frame's wall time is its boot's nearest 'T' +
// the frames since at the boot's rate (Store.bootRate, ~10 ms). Foundation only (UIKit for Awake, where there is one):
// app/ios/StoreCheck runs it on a Mac and in CI (Linux).
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(UIKit)
import UIKit
#endif

#if !canImport(ObjectiveC)
/// Linux (StoreCheck in CI) has no autorelease pools: the body as is.
func autoreleasepool<Result>(invoking body: () throws -> Result) rethrows -> Result { try body() }
#endif

enum Store {
  static func fullName(_ n: String?) -> Bool {
    n?.range(of: "^LR-[A-Z0-9]+(?:-[A-Z0-9]+)*-[0-9A-F]{4}$", options: .regularExpression) != nil
  }
  static func boardName(_ names: [String?]) -> String? {
    let candidates = names.compactMap { $0 }.sorted { $0.count > $1.count }
    return candidates.first(where: { fullName($0) }) ?? candidates.first {
      $0.range(of: "^LR-[A-Z0-9]+(?:-[A-Z0-9]+)*$", options: .regularExpression) != nil
    }
  }

  // CoreBluetooth does not expose the AD name type. LR manufacturer data
  // accompanies the full name in the scan response, unlike a bare shortened name.
  static func fullNameConfirmed(_ name: String?, state: Int) -> Bool {
    fullName(name) && state >= 0
  }

  static func rawStatus(_ time: [UInt8], _ adv: Data?) -> [String: String] {
    var out = [String: String]()
    func add(_ key: String, _ bytes: Data, _ known: Int, _ limit: Int) {
      guard (1...limit).contains(bytes.count) else { return }
      out["raw_\(key)_b64"] = bytes.base64EncodedString()
      if bytes.count > known { out["\(key)_extra_b64"] = bytes.dropFirst(known).base64EncodedString() }
    }
    add("time", Data(time), 59, 512)
    if let adv, adv.prefix(2) == Data([255, 255]) { add("adv", adv.dropFirst(2), 3, 64) }
    return out
  }

  static func formatFrame(_ kb: UInt32, force: Bool) -> [UInt8] {
    [9] + le(kb) + (force ? [1] : [])
  }

  static func allowedCommand(_ op: Int, _ size: Int) -> Bool { (0x30...0x7F).contains(op) && (0...240).contains(size) }

  static let frameMs: Int64 = 10
  /// Called on the thread that wrote a finished piece into the queue (set by Recorder at launch for 今日已录).
  static var pieceCreated: ((URL) -> Void)?
  /// bootRate's 'T' pairs: at least 20 min apart (a TIME comes up to ~20 ms either way, ~15 ppm on a pair), rates
  /// within 300 ppm of 10 ms
  static let rateMinFrames: Int64 = 120_000, rateMaxPpm = 300.0

  /// A boot's ms per frame on the phone's clock (lr_sync.py boot_rate): the frame clock runs off the board's 32 MHz
  /// crystal, up to ~90 ppm off. The median of its 'T' pairs' rates (each 'T' by frame and the first one rateMinFrames
  /// after it), 10 until 3 pairs.
  static func bootRate(_ ts: [(frame: Int64, epochMs: Int64)]) -> Double {
    let s = ts.sorted { $0.frame != $1.frame ? $0.frame < $1.frame : $0.epochMs < $1.epochMs }
    var r: [Double] = [], j = 0
    for a in s {
      while j < s.count && s[j].frame - a.frame < rateMinFrames { j += 1 }
      if j == s.count { break }
      let d = Double(s[j].epochMs - a.epochMs) / Double(s[j].frame - a.frame)
      if abs(d - Double(frameMs)) <= Double(frameMs) * rateMaxPpm / 1e6 { r.append(d) }
    }
    if r.count < 3 { return Double(frameMs) }
    r.sort()
    let m = r.count / 2
    return r.count % 2 == 1 ? r[m] : (r[m - 1] + r[m]) / 2
  }

  /// When `frame` was (lr_sync.py cur_time): the nearest 'T' + the frames since at the boot's rate, rounded half up.
  static func at(_ ts: [(frame: Int64, epochMs: Int64)], _ frame: Int64, rate: Double? = nil) -> Int64 {
    let near = ts.min { abs($0.frame - frame) < abs($1.frame - frame) }!
    return near.epochMs + Int64((Double(frame - near.frame) * (rate ?? bootRate(ts)) + 0.5).rounded(.down))
  }

  static let oldPieceFrames = 6000  // a file the board has closed goes up in 60 s pieces

  enum Rec {
    case audio(first: Int64, frames: [Data])
    case sync(frame: Int64, epochMs: Int64)
  }

  /// Little-endian unsigned integer of `n` bytes at `at`.
  static func le(_ b: [UInt8], _ at: Int, _ n: Int) -> UInt64 { (0..<n).reduce(0) { $0 | UInt64(b[at + $1]) << (8 * $1) } }

  static func le<T: FixedWidthInteger>(_ v: T) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

  /// What the recorder runs on, from its status read (firmware lr_power.h, byte 47): "battery", "charging" (a board that
  /// cannot read its charger says so whenever it is on USB), "full", "usb_idle" (on USB, charger idle / not charging);
  /// nil: an older firmware or unknown state.
  static func charge(_ status: [UInt8]) -> String? {
    status.count > 47 && status[47] < 4 ? ["battery", "charging", "full", "usb_idle"][Int(status[47])] : nil
  }

  /// The board takes ACK (status byte 48 bit 0; firmware phone mode: it keeps what the phone acked off its card). Older
  /// firmware has no such byte, and would take an ACK as a command that ends its READ: none is sent to it.
  static func acks(_ status: [UInt8]) -> Bool { status.count > 48 && status[48] & 1 != 0 }

  /// The board's PDM gain in force (status byte 53, int8 in 0.5 dB steps, 0 = 0x28: firmware lr_store.h), dB: sent as hw
  /// mic_gain_db; nil: an older firmware (53 bytes).
  static func micGainDb(_ status: [UInt8]) -> Double? { status.count > 53 ? Double(Int8(bitPattern: status[53])) / 2 : nil }

  /// Filtered battery voltage from TIME bytes 55-56 (uint16 LE, mV); nil on older 55-byte firmware or when 0.
  static func batteryMv(_ status: [UInt8]) -> Int? {
    guard status.count >= 57 else { return nil }
    let v = Int(le(status, 55, 2))
    return v > 0 ? v : nil
  }

  /// Unfiltered battery voltage from TIME bytes 57-58 (uint16 LE, mV); nil on older <59-byte firmware or when 0.
  static func rawBatteryMv(_ status: [UInt8]) -> Int? {
    guard status.count >= 59 else { return nil }
    let v = Int(le(status, 57, 2))
    return v > 0 ? v : nil
  }

  /// CTRL 0x08 ACK: the mirror has `f` up to `have`, all of it (of other files it says nothing).
  static func ack(_ f: Int64, _ have: Int64) -> [UInt8] {
    [8] + le(UInt32(truncatingIfNeeded: f)) + le(UInt32(truncatingIfNeeded: have))
  }
  static let ackEvery: TimeInterval = 5  // the board writes its RAM to the card after 8 s without one

  /// The whole records of `d` and the offset each ends at (relative to `base`); a record cut short ends the list.
  static func scan(_ d: Data, base: Int64 = 0) -> [(rec: Rec, end: Int64)] {
    let b = [UInt8](d)
    var out: [(rec: Rec, end: Int64)] = []
    var i = 0
    while i < b.count {
      if b[i] == 0x41 && i + 6 <= b.count {  // 'A'
        let n = Int(b[i + 1]), first = Int64(le(b, i + 2, 4))
        var j = i + 6, frames: [Data] = []
        for _ in 0..<n {
          guard j < b.count, j + 1 + Int(b[j]) <= b.count else { return out }
          frames.append(Data(b[(j + 1)..<(j + 1 + Int(b[j]))]))
          j += 1 + Int(b[j])
        }
        i = j
        out.append((.audio(first: first, frames: frames), base + Int64(i)))
      } else if b[i] == 0x54 && i + 13 <= b.count {  // 'T'
        out.append((.sync(frame: Int64(le(b, i + 1, 4)), epochMs: Int64(bitPattern: le(b, i + 5, 8))), base + Int64(i + 13)))
        i += 13
      } else {
        return out
      }
    }
    return out
  }

  /// Until when the live page counts as open after an upload's answer, from its `slice`: a minute on from `now` while
  /// it says watched, else 0 (Uploader.watchedUntil, for BeanSync; the server's slices()).
  static func watchedUntil(_ slice: [String: Any], now: Int64) -> Int64 { slice["watched"] as? Bool == true ? now + 60_000 : 0 }

  /// 16 kHz Opus packets of `ms` each into one Ogg Opus file (RFC 7845), as Store.kt and web/src/lib/ogg.ts do:
  /// pre-skip 0 (the board's encoder runs on across pieces), granule counting every frame from the piece's start. The
  /// bean's (Bean.swift): 20 ms frames, stereo.
  static func oggOpus(_ frames: [Data], frameMs ms: Int64 = frameMs, channels: UInt8 = 1) -> Data {
    let serial = UInt32.random(in: 0...UInt32.max)
    var head = Data("OpusHead".utf8)
    for part in [[1, channels], le(UInt16(0)), le(UInt32(16000)), [0, 0, 0]] { head.append(contentsOf: part) }  // version, channels, pre-skip, rate, gain, mapping
    var out = Ogg.page([head], flags: 2, granule: 0, serial: serial, seq: 0)
    out += Ogg.page([Data("OpusTags".utf8) + Data(count: 8)], flags: 0, granule: 0, serial: serial, seq: 1)
    var seq: UInt32 = 2
    for i in stride(from: 0, to: frames.count, by: 50) {
      let end = min(i + 50, frames.count)
      out += Ogg.page(Array(frames[i..<end]), flags: end == frames.count ? 4 : 0, granule: Int64(end) * ms * 48, serial: serial, seq: seq)
      seq += 1
    }
    return out
  }
}

/// A value several threads read and one writes (a link's state for the app's page).
@propertyWrapper final class Shared<T> {
  private var v: T
  private let l = NSLock()
  init(wrappedValue: T) { v = wrappedValue }
  var wrappedValue: T {
    get { l.lock(); defer { l.unlock() }; return v }
    set { l.lock(); v = newValue; l.unlock() }
  }
}

/// Who keeps the screen on (iOS's idle timer off): the microphone's recording (Recorder), a bean's fast transfer
/// (BeanSync.wifiStep). One set for both: the one ending leaves the screen on for the other.
enum Awake {
  private static var who: Set<String> = []
  private static let l = NSLock()
  static var on: Bool { l.lock(); defer { l.unlock() }; return !who.isEmpty }
  static func hold(_ w: String, _ keep: Bool) {
    l.lock()
    if keep { who.insert(w) } else { who.remove(w) }
    l.unlock()
    #if canImport(UIKit)
    DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = Awake.on }  // read on main: the last hold wins
    #endif
  }
}

/// One Ogg page (RFC 3533), for the microphone's pieces (OggOpus.swift) and the recorder's (Store.oggOpus).
enum Ogg {
  static func page(_ packets: [Data], flags: UInt8, granule: Int64, serial: UInt32, seq: UInt32) -> Data {
    var lacing: [UInt8] = []
    for p in packets {
      var n = p.count
      while true { lacing.append(UInt8(min(n, 255))); if n < 255 { break }; n -= 255 }
    }
    var out = Data("OggS".utf8)
    for part in [[0, flags], Store.le(UInt64(granule)), Store.le(serial), Store.le(seq), Store.le(UInt32(0)), [UInt8(lacing.count)], lacing] {
      out.append(contentsOf: part)
    }
    for p in packets { out.append(p) }
    var c: UInt32 = 0
    for b in out { c = (c << 8) ^ crc[Int(((c >> 24) ^ UInt32(b)) & 0xff)] }
    out.replaceSubrange(22..<26, with: Store.le(c))
    return out
  }

  private static let crc: [UInt32] = (0..<256).map { i in
    var r = UInt32(i) << 24
    for _ in 0..<8 { r = r & 0x8000_0000 != 0 ? (r << 1) ^ 0x04c1_1db7 : r << 1 }
    return r
  }
}

/// The recorder's files mirrored byte for byte in `dir` (<file>.BIN, as on its card), and how far each has become Ogg
/// pieces for the upload queue. One thread uses it (the BLE session's). State in `dir`/state.txt, as Store.kt keeps it:
///   F file closed size cut tscan finished piece,piece...   per file: closed (the stream goes on in another), its
///                                 size on the card (-1: unknown), bytes turned into pieces, bytes scanned for 'T',
///                                 all of it in pieces, the pieces written
///   T clock frame epochMs                        the 'T' records seen; clock: the boot, or the file for boot 0 (no
///                                                card to count boots: each such boot has its own files)
///   C file cut [piece]                           a piece made since (or frames passed over): appended, see cut()
///   U file                                       cut by noMore(), no LIST since: kept on the card (done())
/// GET /api/coverage of a recorder (Mirror.pieces): which one, its first bind, and the spans [from, to) of its audio the
/// server has.
struct Coverage {
  let device: String, bind: Int64, spans: [(Int64, Int64)]
  static let marginMs: Int64 = 4000  // in from each end of what the server has: two phones' clocks apart (1–3 s)

  /// The server has [a, b): it lies in one of its spans, marginMs in from both ends. At worst a piece at a span's end
  /// goes up again; one the server lacks any of is never taken as had.
  func has(_ a: Int64, _ b: Int64) -> Bool { spans.contains { $0.0 + Coverage.marginMs <= a && b <= $0.1 - Coverage.marginMs } }
}

final class Mirror {
  var floor: Int64 = 0
  static let listMax = 64

  final class F {
    var closed = false, size: Int64 = -1, cut: Int64 = 0, tscan: Int64 = 0, pieces: [String] = [], finished = false
    var unsure = false
    var foreign = false  // some of it recorded before the first bind (Coverage): not sent, so never deleted (done())
  }

  /// ms of closed files' audio pieces() did not write, the server having it or it being from before the first bind
  /// (the app's log of a catch-up resets them), and the files of the first
  var had: Int64 = 0, before: Int64 = 0
  private(set) var served: Set<Int64> = []

  private(set) var files: [Int64: F] = [:]
  private var syncs: [Int64: [(frame: Int64, epochMs: Int64)]] = [:]
  private let dir: URL, state: URL
  private let fm = FileManager.default

  init(_ dir: URL) {
    self.dir = dir
    state = dir.appendingPathComponent("state.txt")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    for l in ((try? String(contentsOf: state, encoding: .utf8)) ?? "").split(separator: "\n") {
      let p = l.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
      if p[0] == "F", p.count >= 7, let f = Int64(p[1], radix: 16) {
        let s = F()
        s.closed = p[2] == "1"; s.size = Int64(p[3]) ?? -1; s.cut = Int64(p[4]) ?? 0; s.tscan = Int64(p[5]) ?? 0
        s.finished = p[6] == "1"; s.pieces = p.count > 7 ? p[7].split(separator: ",").map(String.init) : []
        files[f] = s
      } else if p[0] == "T", p.count >= 4, let c = Int64(p[1], radix: 16), let fr = Int64(p[2]), let e = Int64(p[3]) {
        syncs[c, default: []].append((fr, e))
      } else if p[0] == "C", p.count >= 3, let f = Int64(p[1], radix: 16), let c = Int64(p[2]) {
        let s = file(f)
        s.cut = c
        if p.count > 3 { s.pieces.append(p[3]) }
      } else if p[0] == "U", p.count >= 2, let f = Int64(p[1], radix: 16) {
        files[f]?.unsure = true
      } else if p[0] == "N", p.count >= 2, let f = Int64(p[1], radix: 16) {
        files[f]?.foreign = true
      }
    }
  }

  private static func hex(_ f: Int64) -> String {
    let s = String(f, radix: 16, uppercase: true)
    return String(repeating: "0", count: max(0, 8 - s.count)) + s
  }

  private func save() {
    var t = ""
    for f in files.keys.sorted() {
      let s = files[f]!
      t += "F \(Mirror.hex(f)) \(s.closed ? 1 : 0) \(s.size) \(s.cut) \(s.tscan) \(s.finished ? 1 : 0) \(s.pieces.joined(separator: ","))\n"
      if s.unsure { t += "U \(Mirror.hex(f))\n" }
      if s.foreign { t += "N \(Mirror.hex(f))\n" }
    }
    for (c, ts) in syncs { for x in ts { t += "T \(Mirror.hex(c)) \(x.frame) \(x.epochMs)\n" } }
    try? Data(t.utf8).write(to: state, options: .atomic)
  }

  /// A piece made (`name`) or frames passed over: one line appended, not the whole state again. save() per piece wrote
  /// every piece name of the open file each time: at 1 s pieces ~150 MB an hour, more the longer the file. The
  /// next save() folds these lines in; tscan is not in them: a restart scans again from the saved one, finding the
  /// same 'T' records.
  private func cut(_ f: Int64, _ name: String?) {
    guard let h = FileHandle(forWritingAtPath: state.path) else { return save() }  // no state yet
    defer { try? h.close() }
    _ = try? h.seekToEnd()
    try? h.write(contentsOf: Data("C \(Mirror.hex(f)) \(files[f]!.cut)\(name.map { " \($0)" } ?? "")\n".utf8))
  }

  private func bin(_ f: Int64) -> URL { dir.appendingPathComponent("\(Mirror.hex(f)).BIN") }

  func have(_ f: Int64) -> Int64 {
    guard let h = FileHandle(forReadingAtPath: bin(f).path) else { return 0 }
    defer { try? h.close() }
    return Int64((try? h.seekToEnd()) ?? 0)
  }

  private func clock(_ f: Int64) -> Int64 { f >> 16 == 0 ? f : f >> 16 }

  private func file(_ f: Int64) -> F {
    if let s = files[f] { return s }
    let s = F()
    files[f] = s
    return s
  }

  /// Bytes of file `f` at `off` (LIVE, or READ's DATA). Returns where a hole starts when they come after one (the
  /// caller READs from there), nil when taken. Bytes the mirror has already are the same: skipped.
  func put(_ f: Int64, _ off: Int64, _ b: Data) throws -> Int64? {
    let s = file(f)
    let h = have(f)
    if off > h { return h }
    if off + Int64(b.count) > h {
      if !fm.fileExists(atPath: bin(f).path) { _ = fm.createFile(atPath: bin(f).path, contents: nil) }
      guard let w = FileHandle(forWritingAtPath: bin(f).path) else { throw CocoaError(.fileWriteUnknown) }
      defer { try? w.close() }
      try w.seekToEnd()
      try w.write(contentsOf: b.suffix(from: b.startIndex + Int(h - off)))
    }
    if s.finished && have(f) > h { s.finished = false }
    return nil
  }

  /// What LIST says: files on the card with their sizes, and the one the stream goes on in (kept, listed or not). A
  /// LIST gives at most listMax files (firmware list()), so only a shorter one says that a file it leaves out is no
  /// longer on the card (deleted elsewhere, another card): closed at what the mirror has. One that `failed` (the card
  /// could not be read: its files are still there) says nothing of the files it leaves out.
  /// Returns the closed files whose size it changed: (file, was, now).
  @discardableResult
  func listed(_ card: [Int64: Int64], open: Int64, failed: Bool = false) -> [(Int64, Int64, Int64)] {
    var changed: [(Int64, Int64, Int64)] = []
    func size(_ f: Int64, _ s: F, _ n: Int64) {
      if s.closed && s.size >= 0 && s.size != n { changed.append((f, s.size, n)) }
      s.size = n
      s.unsure = false
    }
    for (f, n) in card { let s = file(f); size(f, s, n); s.closed = f != open }
    if open >= 0 { file(open).closed = false }
    if !failed && card.count < Mirror.listMax {
      for (f, s) in files where card[f] == nil && f != open { s.closed = true; size(f, s, have(f)) }
    }
    save()
    return changed
  }

  /// Files with bytes on the card the mirror lacks: (file, from).
  func missing() -> [(Int64, Int64)] { files.keys.sorted().filter { files[$0]!.size > have($0) }.map { ($0, have($0)) } }

  /// A file whose card copy cannot give more (its READ ends where the mirror does): take what the mirror has. Returns the
  /// size it had when that cut it. A card that fails READs may still hold the rest: not deleted (done()) until a LIST
  /// says its size again.
  @discardableResult
  func noMore(_ f: Int64) -> Int64? {
    guard let s = files[f], s.size > have(f) else { return nil }
    let was = s.size
    s.size = have(f)
    s.unsure = true
    save()
    return was
  }

  private func bytes(_ f: Int64, _ from: Int64, max: Int? = nil) -> Data {
    guard let h = FileHandle(forReadingAtPath: bin(f).path) else { return Data() }
    defer { try? h.close() }
    try? h.seek(toOffset: UInt64(from))
    return (try? max.map { try h.read(upToCount: $0) ?? Data() } ?? h.readToEnd()) ?? Data()
  }

  /// Every 'T' record the mirror has: a later file may date an earlier one.
  private func scanSyncs() {
    for f in files.keys.sorted() where have(f) > files[f]!.tscan {
      let s = files[f]!
      for (r, end) in Store.scan(bytes(f, s.tscan), base: s.tscan) {
        if case let .sync(frame, epochMs) = r, !(syncs[clock(f)] ?? []).contains(where: { $0.frame == frame }) {
          syncs[clock(f), default: []].append((frame, epochMs))
        }
        s.tscan = end
      }
    }
  }

  /// Where the next piece of the files from `f0` on will start (unix ms), as pieces() will name it; nil when none of
  /// them has a dated frame yet. A phone sending these ahead of older audio still on the card says so first.
  func nextStart(from f0: Int64) -> Int64? {
    scanSyncs()
    for f in files.keys.sorted() where f >= f0 {
      let s = files[f]!
      guard !s.finished, let ts = syncs[clock(f)], !ts.isEmpty else { continue }
      for (r, _) in Store.scan(bytes(f, s.cut, max: 8192), base: s.cut) {  // a record is at most 2.6 KB
        if case let .audio(first, _) = r {
          return Store.at(ts, first)
        }
      }
    }
    return nil
  }

  /// Turns what the mirror has into Ogg pieces in `out`, `start@tag.ogg`, `start` = the frame's boot's nearest 'T' +
  /// the frames since at the boot's rate (Store.at). Pieces end at a gap in the frames, at `liveFrames` (the open file)
  /// or 60 s (a closed one), and at the end of a closed file the mirror has whole; a file's last frames otherwise wait
  /// for more. Frames of a boot with no 'T' yet wait for one; a file of a boot that is over (`boot` is the live one)
  /// and never had one goes to `undated` once the mirror has it whole, as one Ogg of all its frames (its runs back to
  /// back: no time to put them at anyway).
  /// A closed file's piece the server has (`cover`, the owner 11-23: from the first bind on, whichever phone sent it) is
  /// not written, nor one that ends before the first bind (not this account's: the file stays on the card). Without
  /// `cover` (no answer) all are written; `wait`: the closed files wait for it.
  /// Returns the number of pieces written.
  func pieces(_ out: URL, _ undated: URL, tag: String, liveFrames: Int, boot: Int, cover: Coverage? = nil, wait: Bool = false) throws -> Int {
    scanSyncs()
    let cover = cover?.device == tag ? cover : nil  // another recorder's (a re-bind) never judges this one's
    var n = 0
    for f in files.keys.sorted() {
      let s = files[f]!
      if wait && s.closed { continue }
      let whole = s.closed && s.size >= 0 && s.size <= have(f)
      if s.finished || (have(f) <= s.cut && !whole) { continue }
      let max = s.closed ? Store.oldPieceFrames : liveFrames
      let ts = syncs[clock(f)] ?? []
      let dead = f >> 16 == 0 ? whole : Int(f >> 16) < boot
      if ts.isEmpty && !(dead && whole) { continue }  // waits for this boot's first 'T'
      var first: Int64 = -1
      var run: [Data] = []
      var lost: [Data] = []  // frames that will never have a time
      func emit(_ end: Int64) throws {
        var piece: String?
        if !run.isEmpty {
          let at = ts.isEmpty ? 0 : Store.at(ts, first), to = ts.isEmpty ? 0 : Store.at(ts, first + Int64(run.count))
          if floor > 0 && (at < floor || to <= at || to > Int64(Date().timeIntervalSince1970 * 1000) + 60000) {
            if !s.foreign { s.foreign = true; save() }
          } else if ts.isEmpty {
            lost += run
          } else if s.closed, let cover, to <= cover.bind {
            before += to - at
            if !s.foreign { s.foreign = true; save() }  // before its cut moves past it: a kill then must not let it go
          } else if s.closed, let cover, cover.has(at, to) {
            had += to - at; served.insert(f)
          } else {
            let name = "\(at)@\(tag)"
            let part = out.appendingPathComponent("\(name).part"), ogg = out.appendingPathComponent("\(name).ogg")
            try Store.oggOpus(run).write(to: part)
            try? fm.removeItem(at: ogg)  // the same piece again (a kill before the state was saved)
            try fm.moveItem(at: part, to: ogg)
            Store.pieceCreated?(ogg)
            s.pieces.append(name)
            piece = name
            n += 1
          }
        }
        s.cut = end
        run.removeAll()
        cut(f, piece)
      }
      var last = s.cut  // where the last whole record ends
      for (r, end) in Store.scan(bytes(f, s.cut), base: s.cut) {
        if case let .audio(rf, frames) = r {
          if !run.isEmpty && rf != first + Int64(run.count) { try emit(last) }  // a gap: frames lost on the way
          if run.isEmpty { first = rf }
          run += frames
        }
        last = end
        if run.isEmpty { s.cut = end } else if run.count >= max { try emit(end) }
      }
      if whole {
        try emit(last)
        if !lost.isEmpty {
          try fm.createDirectory(at: undated, withIntermediateDirectories: true)
          try Store.oggOpus(lost).write(to: undated.appendingPathComponent("\(tag)-\(Mirror.hex(f)).ogg"))
        }
        s.finished = true
        save()
      }
    }
    return n
  }

  /// Closed files the mirror has whole (as the last LIST says: none cut by noMore() since), all turned into pieces, the
  /// pieces uploaded (gone from `out`): the card may delete them.
  // Count each queued piece once and only the uncut suffix on the board.
  func pending(_ entries: [Int64: Int64], _ file: Int64?, _ out: URL, _ tag: String) -> (Int, Int64)? {
    let names = file.map { Set(files[$0]?.pieces ?? []) }
    guard let queued = try? fm.contentsOfDirectory(at: out, includingPropertiesForKeys: [.fileSizeKey]) else { return nil }
    var count = 0, bytes: Int64 = 0
    for url in queued where url.lastPathComponent.hasSuffix("@\(tag).ogg") {
      if let names, !names.contains(url.deletingPathExtension().lastPathComponent) { continue }
      guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
      count += 1; bytes += Int64(size)
    }
    for (id, size) in entries where file == nil || file == id {
      let s = files[id]
      if s?.unsure == true || s?.foreign == true { return nil }
      let left = size - (s?.cut ?? 0)
      if left < 0 { return nil }
      if left > 0 { count += 1; bytes += left }
    }
    return (count, bytes)
  }

  func done(_ out: URL) -> [Int64] {
    files.keys.sorted().filter { f in
      let s = files[f]!
      return s.closed && s.finished && s.size <= have(f) && !s.unsure && !s.foreign && !s.pieces.contains {
        fm.fileExists(atPath: out.appendingPathComponent("\($0).ogg").path) || fm.fileExists(atPath: out.appendingPathComponent("\($0).part").path)
      }
    }
  }

  /// None of the pieces it cut that start before `until` is still in `out` waiting to go up. With `until` where LIVE
  /// began and pieces() run just before, the backlog is all up and the server's hold may go. 10-08: the hold went
  /// 1-3 s early, before the last READ's bytes were cut, and while the backlog's last minute (between the hold and where
  /// LIVE began) was still queued; those pieces came in behind the server's queue.
  func up(_ out: URL, before until: Int64) -> Bool {
    !files.values.contains { s in
      s.pieces.contains { n in
        (Int64(n.prefix { $0 != "@" }) ?? .max) < until
          && ["ogg", "part"].contains { fm.fileExists(atPath: out.appendingPathComponent("\(n).\($0)").path) }
      }
    }
  }

  /// A file the card has deleted: gone from the mirror too (its 'T' records stay for the rest of the boot).
  func drop(_ f: Int64, persist: Bool = true) throws {
    if fm.fileExists(atPath: bin(f).path) { try fm.removeItem(at: bin(f)) }
    files[f] = nil
    served.remove(f)
    if persist { save() }
  }

  // Preserve the listed length so a partial reread can resume after a disconnect.
  func rewind(_ f: Int64) throws -> Bool {
    guard let old = files[f], old.closed, old.size >= 0 else { return false }
    try drop(f, persist: false)
    let fresh = file(f)
    fresh.size = old.size; fresh.closed = true
    save()
    return true
  }

  func formatted() throws {
    // A crash can leave a BIN ahead of state.txt. Never touch the upload directory.
    var ids = Set(files.keys)
    for name in try fm.contentsOfDirectory(atPath: dir.path) where name.count == 12 && name.hasSuffix(".BIN") {
      if let id = Int64(name.prefix(8), radix: 16) { ids.insert(id) }
    }
    for id in ids { try drop(id, persist: false) }
    syncs.removeAll()
    had = 0; before = 0
    save()
  }

  /// How far one boot's 'T' records may disagree on when it began (epochMs - frames at the boot's rate,
  /// Store.bootRate): TIME's jitter and frames a stalled codec lost move it on. At 10 ms a frame a board 92 ppm fast
  /// passed it after 7.5 days of one boot, and its mirror was taken for another boot's.
  static let sameBootMs: Int64 = 60_000

  /// The board is on boot `b` at `frame` now (`at`: the phone's clock then). A boot number can come back: the card's
  /// count read as 0 and it counted from 1 again (10-13: the new audio dated by 10-10's 'T' records of boot 1,
  /// three days back; its files taken for 10-10's of the same name: not READ, deleted from the card). Firmware e4cefed
  /// counts past the chip's own count too, which an erased chip still loses. The mirror's files and 'T' records of
  /// boot `b` are an earlier boot's when a 'T' is at a later frame than now (a boot's frames only go on) or puts the
  /// boot's start elsewhere. Files of `b` with no 'T' at all are taken for this boot's: a link that dropped before the
  /// READ reached this boot's 'T' leaves just that (older firmware wrote it at the end of a file of hours).
  /// Those files are cut into pieces as far as the mirror has them, by their own 'T' records, then gone with the 'T'
  /// records: the card's files of that name are this boot's, READ from 0. True: there was such a boot.
  func reused(boot b: Int64, frame: Int64, at: Int64, out: URL, undated: URL, tag: String) throws -> Bool {
    if b == 0 { return false }  // no card at boot: each file is its own clock
    scanSyncs()
    let mine = files.keys.filter { $0 >> 16 == b }, ts = syncs[b] ?? [], rate = Store.bootRate(ts)
    let ms = { (n: Int64) in Int64((Double(n) * rate + 0.5).rounded(.down)) }, began = at - ms(frame)
    if !ts.contains(where: { $0.frame > frame || abs($0.epochMs - ms($0.frame) - began) > Mirror.sameBootMs }) {
      return false
    }
    for f in mine { files[f]!.closed = true; files[f]!.size = have(f) }
    _ = try pieces(out, undated, tag: tag, liveFrames: Store.oldPieceFrames, boot: Int(b) + 1)  // that boot is over
    for f in mine { try? fm.removeItem(at: bin(f)); files[f] = nil }
    syncs[b] = nil
    save()
    return true
  }
}

/// What an upload's answer means for its pieces (live-record#328), as the Android Uploader.answer and
/// web/src/lib/upload.ts read it; what is deleted off a recorder follows (Mirror.done: once the pieces left the queue).
/// badAudio only for the server's own "not audio" (400 with exactly that detail; it keeps the bytes in
/// recordings/rejected/): the pieces go. auth (401: credential revoked/expired), forbidden (403: permission denied),
/// and refused (any other 4xx: a proxy's, a wrong address): kept, paused without touching retention.
/// retry: 5xx, 408, 429, anything else.
enum UploadAnswer: Equatable {
  case ok, badAudio, auth, forbidden, refused, retry

  static func of(_ code: Int, _ body: Data?) -> UploadAnswer {
    switch code {
    case 200: return .ok
    case 400 where body.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }?["detail"] as? String == "could not decode":
      return .badAudio
    case 401: return .auth
    case 403: return .forbidden
    case 408, 429: return .retry
    case 400..<500: return .refused
    default: return .retry
    }
  }
  /// Whether an HTTP status code counts toward `capture_upload` automatic fallback (PROTOCOLS.md §2.7):
  /// only 408, 429, and 500...599. Other `.retry` statuses (e.g. 202, 204, 304) still keep pieces queued
  /// and retry without reverting server-delivered `capture_upload` parameters.
  static func countsForConfigFallback(_ code: Int) -> Bool {
    code == 408 || code == 429 || (500...599).contains(code)
  }

  /// Explicit whitelist of `NSURLErrorDomain` transport/timeout error codes that count toward
  /// `capture_upload` automatic fallback (excludes local errors such as `.badURL` (-1000),
  /// `.unsupportedURL` (-1002), `.cancelled` (-999), and local file I/O errors).
  private static let retryableTransportUrlErrorCodes: Set<Int> = [
    -1001, // timedOut
    -1003, // cannotFindHost
    -1004, // cannotConnectToHost
    -1005, // networkConnectionLost
    -1006, // dnsLookupFailed
    -1008, // resourceUnavailable
    -1009, // notConnectedToInternet
    -1011, // badServerResponse
    -1014, // zeroByteResource
    -1018, // internationalRoamingOff
    -1019, // callIsActive
    -1020, // dataNotAllowed
    -1200, // secureConnectionFailed
    -1201, // serverCertificateHasBadDate
    -1202, // serverCertificateUntrusted
    -1203, // serverCertificateHasUnknownRoot
    -1204, // serverCertificateNotYetValid
    -1205, // clientCertificateRejected
    -1206, // clientCertificateRequired
    -2000, // cannotLoadFromNetwork
  ]

  /// Whether a thrown upload error counts toward `capture_upload` automatic fallback:
  /// only genuine network transport/timeout errors; local errors never revert server config.
  static func countsForConfigFallback(_ error: Error) -> Bool {
    let ns = error as NSError
    guard ns.domain == NSURLErrorDomain else { return false }
    return retryableTransportUrlErrorCodes.contains(ns.code)
  }
  /// A refused queue (.auth, .refused) tries again on its own this long after (a proxy fixed meanwhile: a recorder as the
  /// source has no start to tap), as the Android Uploader.HALT_MS.
  static let haltMs: Int64 = 30 * 60_000
  /// Uploads wait: stopped at `haltedAt` (unix ms; 0: not stopped) and not yet haltMs on, or while a bean's Wi-Fi fast
  /// transfer is on (UploadPath.device): every device's, the hotspot has no internet (11-09: -1005 with a VPN on).
  static func waits(haltedAt: Int64, now: Int64, beanWifi: Bool = false, haltMs: Int64 = UploadAnswer.haltMs) -> Bool {
    beanWifi || haltedAt > 0 && now - haltedAt < haltMs
  }
}

/// Snapshot of D3200 bean Wi-Fi fast-transfer and sync parameters (PROTOCOLS.md §2.7).
struct BeanHotspotConfig: Equatable {
  var joinTimeoutS: Int = 120
  var joinLateS: Int = 30
  var joinReopens: Int = 3
  var reopens: Int = 8
  var fileRetries: Int = 3
  var dayTries: Int = 10
  var packetGapMs: Int = 0
  var fileGapMs: Int = 200

  var joinLateMs: Int64 { Int64(min(joinLateS, joinTimeoutS)) * 1000 }
}

/// Phone-microphone capture parameters snapshotted at recording start (never changed mid-recording).
struct ActiveCaptureParams: Equatable {
  var phoneGainDb: Int
  var opusBitrateBps: Int
}

/// Normalized iOS recording, upload, bean fast-transfer, and reminder parameters (PROTOCOLS.md §2.7).
/// Unsupported Android-only fields (`connect_timeout_s`, `android_audio_source`) are ignored and omitted from `effective`.
struct CaptureUploadConfig: Equatable {
  static let defaultConfig = CaptureUploadConfig()

  var batchMax: Int = 30
  var batchGapMs: Int = 1500
  var readTimeoutS: Int = 60
  var retryMinS: Int = 5
  var retryMaxS: Int = 30
  var refusedCooldownS: Int = 1800
  var phoneGainDb: Int = 6
  var opusBitrateBps: Int = 24000
  var beanJoinTimeoutS: Int = 120
  var beanJoinLateS: Int = 30
  var beanJoinReopens: Int = 3
  var beanReopens: Int = 8
  var beanFileRetries: Int = 3
  var beanDayTries: Int = 10
  var beanPacketGapMs: Int = 0
  var beanFileGapMs: Int = 200
  var lowBatteryPct: Int = 20
  var pendingAgeS: Int = 600
  var recorderBacklogS: Int = 1800
  var pauseS: Int = 300

  var widgetPendingAgeS: Int { pendingAgeS }
  var refusedCooldownMs: Int64 { Int64(refusedCooldownS) * 1000 }
  var beanHotspot: BeanHotspotConfig {
    BeanHotspotConfig(
      joinTimeoutS: beanJoinTimeoutS,
      joinLateS: beanJoinLateS,
      joinReopens: beanJoinReopens,
      reopens: beanReopens,
      fileRetries: beanFileRetries,
      dayTries: beanDayTries,
      packetGapMs: beanPacketGapMs,
      fileGapMs: beanFileGapMs
    )
  }

  func retryDelayS(fails: Int) -> TimeInterval {
    let step = max(1, fails)
    let maxS = max(retryMaxS, retryMinS)
    return TimeInterval(min(step * retryMinS, maxS))
  }

  var isDefault: Bool { self == Self.defaultConfig }

  /// Effective values reported in `POST /api/device-status` under `hw.capture_upload.effective`.
  /// Omits Android-only fields (`connect_timeout_s`, `android_audio_source`) and includes `widget_pending_age_s`.
  func toEffectiveMap(activeCapture: ActiveCaptureParams? = nil) -> [String: Any] {
    [
      "batch_max": batchMax,
      "batch_gap_ms": batchGapMs,
      "read_timeout_s": readTimeoutS,
      "retry_min_s": retryMinS,
      "retry_max_s": retryMaxS,
      "refused_cooldown_s": refusedCooldownS,
      "phone_gain_db": activeCapture?.phoneGainDb ?? phoneGainDb,
      "opus_bitrate_bps": activeCapture?.opusBitrateBps ?? opusBitrateBps,
      "bean_join_timeout_s": beanJoinTimeoutS,
      "bean_join_late_s": beanJoinLateS,
      "bean_join_reopens": beanJoinReopens,
      "bean_reopens": beanReopens,
      "bean_file_retries": beanFileRetries,
      "bean_day_tries": beanDayTries,
      "bean_packet_gap_ms": beanPacketGapMs,
      "bean_file_gap_ms": beanFileGapMs,
      "low_battery_pct": lowBatteryPct,
      "pending_age_s": pendingAgeS,
      "widget_pending_age_s": widgetPendingAgeS,
      "recorder_backlog_s": recorderBacklogS,
      "pause_s": pauseS,
    ]
  }

  /// Canonical signature for fallback deduplication and persistence across restarts.
  func signature() -> String {
    let m = toEffectiveMap(activeCapture: nil)
    return m.keys.sorted().map { "\($0)=\(m[$0]!)" }.joined(separator: "|")
  }

  /// Strict JSON integer parser: rejects booleans, floats, strings, null, and clamps before Int conversion.
  static func clampStrictInt(_ raw: Any?, min lo: Int, max hi: Int) -> Int? {
    guard let raw else { return nil }
    // Exact type check for native Swift Bool (avoid `is Bool`, which bridges NSNumber(0)/NSNumber(1) on Linux).
    if type(of: raw) == Bool.self { return nil }
    if let dec = raw as? NSDecimalNumber {
      if dec == NSDecimalNumber.notANumber { return nil }
      let d = dec.decimalValue
      // Reject JSON floats like 1.00000000000000000000 (which Darwin decodes as NSDecimalNumber within 64-bit range).
      // Pure JSON integers in [Int64.min, UInt64.max] decode as __NSCFNumber, never NSDecimalNumber.
      guard d < Decimal(Int64.min) || d > Decimal(UInt64.max) else { return nil }
      var copy = d
      var rounded = Decimal()
      NSDecimalRound(&rounded, &copy, 0, .plain)
      guard rounded == d else { return nil }
      return d < Decimal(lo) ? lo : hi
    }
    if let num = raw as? NSNumber {
      #if canImport(Darwin)
      if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
      #else
      if num === NSNumber(value: true) || num === NSNumber(value: false) { return nil }
      #endif
      let t = String(cString: num.objCType)
      if ["C", "S", "I", "L", "Q"].contains(t) {
        let u = num.uint64Value
        if u > UInt64(hi) { return hi }
        return max(lo, Int(u))
      }
      if ["c", "s", "i", "l", "q"].contains(t) {
        let v = num.int64Value
        if v < Int64(lo) { return lo }
        if v > Int64(hi) { return hi }
        return Int(v)
      }
      return nil
    }
    if let v = raw as? Int { return max(lo, min(v, hi)) }
    if let v = raw as? Int64 { return v < Int64(lo) ? lo : (v > Int64(hi) ? hi : Int(v)) }
    if let v = raw as? UInt64 { return v > UInt64(hi) ? hi : max(lo, Int(v)) }
    if let d = raw as? Decimal {
      if d.isNaN { return nil }
      guard d < Decimal(Int64.min) || d > Decimal(UInt64.max) else { return nil }
      var copy = d
      var rounded = Decimal()
      NSDecimalRound(&rounded, &copy, 0, .plain)
      guard rounded == d else { return nil }
      return d < Decimal(lo) ? lo : hi
    }
    return nil
  }

  static func parse(_ raw: [String: Any]?) -> CaptureUploadConfig {
    guard let raw else { return defaultConfig }
    let d = defaultConfig
    let retryMinS = clampStrictInt(raw["retry_min_s"], min: 1, max: 30) ?? d.retryMinS
    let retryMaxRaw = clampStrictInt(raw["retry_max_s"], min: 5, max: 300) ?? d.retryMaxS
    let beanJoinTimeoutS = clampStrictInt(raw["bean_join_timeout_s"], min: 15, max: 240) ?? d.beanJoinTimeoutS
    let beanJoinLateRaw = clampStrictInt(raw["bean_join_late_s"], min: 5, max: 120) ?? d.beanJoinLateS
    return CaptureUploadConfig(
      batchMax: clampStrictInt(raw["batch_max"], min: 1, max: 60) ?? d.batchMax,
      batchGapMs: clampStrictInt(raw["batch_gap_ms"], min: 1, max: 3000) ?? d.batchGapMs,
      readTimeoutS: clampStrictInt(raw["read_timeout_s"], min: 5, max: 180) ?? d.readTimeoutS,
      retryMinS: retryMinS,
      retryMaxS: max(retryMaxRaw, retryMinS),
      refusedCooldownS: clampStrictInt(raw["refused_cooldown_s"], min: 30, max: 86400) ?? d.refusedCooldownS,
      phoneGainDb: clampStrictInt(raw["phone_gain_db"], min: -12, max: 12) ?? d.phoneGainDb,
      opusBitrateBps: clampStrictInt(raw["opus_bitrate_bps"], min: 12000, max: 64000) ?? d.opusBitrateBps,
      beanJoinTimeoutS: beanJoinTimeoutS,
      beanJoinLateS: min(beanJoinLateRaw, beanJoinTimeoutS),
      beanJoinReopens: clampStrictInt(raw["bean_join_reopens"], min: 0, max: 8) ?? d.beanJoinReopens,
      beanReopens: clampStrictInt(raw["bean_reopens"], min: 0, max: 16) ?? d.beanReopens,
      beanFileRetries: clampStrictInt(raw["bean_file_retries"], min: 0, max: 10) ?? d.beanFileRetries,
      beanDayTries: clampStrictInt(raw["bean_day_tries"], min: 1, max: 30) ?? d.beanDayTries,
      beanPacketGapMs: clampStrictInt(raw["bean_packet_gap_ms"], min: 0, max: 200) ?? d.beanPacketGapMs,
      beanFileGapMs: clampStrictInt(raw["bean_file_gap_ms"], min: 0, max: 2000) ?? d.beanFileGapMs,
      lowBatteryPct: clampStrictInt(raw["low_battery_pct"], min: 1, max: 100) ?? d.lowBatteryPct,
      pendingAgeS: clampStrictInt(raw["pending_age_s"], min: 30, max: 86400) ?? d.pendingAgeS,
      recorderBacklogS: clampStrictInt(raw["recorder_backlog_s"], min: 60, max: 86400) ?? d.recorderBacklogS,
      pauseS: clampStrictInt(raw["pause_s"], min: 1, max: 86400) ?? d.pauseS
    )
  }
}

/// Per-account persistence, stale-response gating, and 3-failure auto-fallback state machine for `capture_upload`.
enum CaptureUploadStore {
  static let fallbackThreshold = 3
  private static let keyServerJson = "cu_server_json"
  private static let keyServerSig = "cu_server_sig"
  private static let keyDisabledSig = "cu_disabled_sig"
  private static let keyFallback = "cu_fallback"
  private static let keyFails = "cu_consecutive_fails"

  struct Snapshot: Equatable {
    let config: CaptureUploadConfig
    let signature: String
    let sessionGen: Int64
  }

  struct RequestToken: Equatable {
    let sessionGen: Int64
    let startedAtMs: Int64
    let seq: Int64
  }

  private static let lock = NSLock()
  private static var sessionGen: Int64 = 0
  private static var requestSeq: Int64 = 0
  private static var lastAdoptedRequestMs: Int64 = 0
  private static var lastAdoptedRequestSeq: Int64 = 0

  static func resetSession() {
    lock.lock()
    defer { lock.unlock() }
    sessionGen += 1
    lastAdoptedRequestMs = 0
    lastAdoptedRequestSeq = 0
  }

  static func clear(_ prefs: UserDefaults) {
    lock.lock()
    defer { lock.unlock() }
    sessionGen += 1
    lastAdoptedRequestMs = 0
    lastAdoptedRequestSeq = 0
    for k in [keyServerJson, keyServerSig, keyDisabledSig, keyFallback, keyFails] {
      prefs.removeObject(forKey: k)
    }
  }

  static func beginRequest(startedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> RequestToken {
    lock.lock()
    defer { lock.unlock() }
    requestSeq += 1
    return RequestToken(sessionGen: sessionGen, startedAtMs: startedAtMs, seq: requestSeq)
  }

  static func snapshot(_ prefs: UserDefaults) -> Snapshot {
    lock.lock()
    defer { lock.unlock() }
    let cfg = effectiveLocked(prefs)
    let sig = cfg.isDefault ? cfg.signature() : (prefs.string(forKey: keyServerSig) ?? cfg.signature())
    return Snapshot(config: cfg, signature: sig, sessionGen: sessionGen)
  }

  static func effective(_ prefs: UserDefaults) -> CaptureUploadConfig {
    lock.lock()
    defer { lock.unlock() }
    return effectiveLocked(prefs)
  }

  static func isFallback(_ prefs: UserDefaults) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return isFallbackLocked(prefs)
  }

  private static func isFallbackLocked(_ prefs: UserDefaults) -> Bool {
    guard prefs.bool(forKey: keyFallback),
          let disabled = prefs.string(forKey: keyDisabledSig), !disabled.isEmpty else { return false }
    return true
  }

  private static func effectiveLocked(_ prefs: UserDefaults) -> CaptureUploadConfig {
    if isFallbackLocked(prefs) { return .defaultConfig }
    guard let sig = prefs.string(forKey: keyServerSig), !sig.isEmpty else { return .defaultConfig }
    if let disabled = prefs.string(forKey: keyDisabledSig), disabled == sig { return .defaultConfig }
    guard let raw = prefs.string(forKey: keyServerJson),
          let data = raw.data(using: .utf8),
          let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
      return .defaultConfig
    }
    return CaptureUploadConfig.parse(dict)
  }

  @discardableResult
  static func applySnapshot(_ prefs: UserDefaults, raw: [String: Any]?, requestStartedAtMs: Int64 = 0,
                            token: RequestToken? = nil) -> CaptureUploadConfig {
    applySnapshotResult(prefs, raw: raw, requestStartedAtMs: requestStartedAtMs, token: token).0
  }

  @discardableResult
  static func applySnapshotResult(_ prefs: UserDefaults, raw: [String: Any]?, requestStartedAtMs: Int64 = 0,
                                  token: RequestToken? = nil) -> (CaptureUploadConfig, Bool) {
    lock.lock()
    defer { lock.unlock() }
    if let token, token.sessionGen != sessionGen {
      return (effectiveLocked(prefs), false)
    }
    let reqMs = token?.startedAtMs ?? requestStartedAtMs
    if reqMs > 0 {
      let staleSameMs = reqMs == lastAdoptedRequestMs && (
        (token != nil && token!.seq < lastAdoptedRequestSeq) ||
        (token == nil && lastAdoptedRequestSeq > 0)
      )
      if reqMs < lastAdoptedRequestMs || staleSameMs {
        return (effectiveLocked(prefs), false)
      }
      if reqMs > lastAdoptedRequestMs {
        lastAdoptedRequestMs = reqMs
        lastAdoptedRequestSeq = token?.seq ?? 0
      } else if let token, token.seq > lastAdoptedRequestSeq {
        lastAdoptedRequestSeq = token.seq
      }
    }
    let beforeEffective = effectiveLocked(prefs)
    let beforeFallback = isFallbackLocked(prefs)
    let candidate = CaptureUploadConfig.parse(raw)
    let sig = candidate.signature()
    let prevSig = prefs.string(forKey: keyServerSig)
    let disabledSig = prefs.string(forKey: keyDisabledSig)

    if candidate.isDefault {
      let hadState = prevSig != nil || disabledSig != nil || beforeFallback || prefs.integer(forKey: keyFails) != 0
      if hadState {
        prefs.removeObject(forKey: keyServerJson)
        prefs.removeObject(forKey: keyServerSig)
        prefs.removeObject(forKey: keyDisabledSig)
        prefs.removeObject(forKey: keyFallback)
        prefs.removeObject(forKey: keyFails)
      }
      return (.defaultConfig, beforeEffective != .defaultConfig || beforeFallback)
    }

    if let disabledSig, sig == disabledSig {
      if let data = try? JSONSerialization.data(withJSONObject: candidate.toEffectiveMap(activeCapture: nil)),
         let json = String(data: data, encoding: .utf8) {
        prefs.set(json, forKey: keyServerJson)
      }
      prefs.set(sig, forKey: keyServerSig)
      prefs.set(true, forKey: keyFallback)
      prefs.set(0, forKey: keyFails)
      return (.defaultConfig, !beforeFallback || beforeEffective != .defaultConfig)
    }

    if sig == prevSig && !beforeFallback {
      return (candidate, false)
    }

    if let data = try? JSONSerialization.data(withJSONObject: candidate.toEffectiveMap(activeCapture: nil)),
       let json = String(data: data, encoding: .utf8) {
      prefs.set(json, forKey: keyServerJson)
    }
    prefs.set(sig, forKey: keyServerSig)
    prefs.removeObject(forKey: keyDisabledSig)
    prefs.set(false, forKey: keyFallback)
    prefs.set(0, forKey: keyFails)
    return (candidate, beforeEffective != candidate || beforeFallback)
  }

  @discardableResult
  static func onUploadRetryableFailure(_ prefs: UserDefaults, reason: String,
                                       expectedSessionGen: Int64? = nil,
                                       expectedSignature: String? = nil,
                                       onFallback: ((Int, String) -> Void)? = nil) -> Bool {
    var triggered = false
    lock.lock()
    if !isFallbackLocked(prefs), (expectedSessionGen == nil || expectedSessionGen == sessionGen) {
      let active = effectiveLocked(prefs)
      if !active.isDefault {
        let activeSig = prefs.string(forKey: keyServerSig) ?? active.signature()
        if expectedSignature == nil || activeSig == expectedSignature {
          let nextFails = prefs.integer(forKey: keyFails) + 1
          if nextFails >= fallbackThreshold {
            prefs.set(activeSig, forKey: keyDisabledSig)
            prefs.set(true, forKey: keyFallback)
            prefs.set(0, forKey: keyFails)
            triggered = true
          } else {
            prefs.set(nextFails, forKey: keyFails)
          }
        }
      }
    }
    lock.unlock()
    if triggered { onFallback?(fallbackThreshold, reason) }
    return triggered
  }

  static func onUploadNonRetryableOutcome(_ prefs: UserDefaults,
                                          expectedSessionGen: Int64? = nil,
                                          expectedSignature: String? = nil) {
    lock.lock()
    defer { lock.unlock() }
    if let expectedSessionGen, expectedSessionGen != sessionGen { return }
    if let expectedSignature, prefs.string(forKey: keyServerSig) != expectedSignature { return }
    if prefs.integer(forKey: keyFails) != 0 {
      prefs.set(0, forKey: keyFails)
    }
  }

  static func statusReport(_ prefs: UserDefaults, activeCapture: ActiveCaptureParams? = nil) -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    return [
      "effective": effectiveLocked(prefs).toEffectiveMap(activeCapture: activeCapture),
      "fallback": isFallbackLocked(prefs),
    ]
  }
}

/// The phone's own microphone gain, added before its encoder (Recorder.swift Slicer): with the server's calibration offset
/// on top, the wearer's speech at -26 dBov (P.56). Each microphone piece goes up with it (capture_gain_db); a change
/// here needs a new calibration.
enum Capture {
  static let gainDb = 6.0
  /// As the server's gain.apply: under the knee every sample is x times the gain exactly; past it a tanh soft limit keeps
  /// it at most full scale, no hard clip.
  static let knee: Float = 0.9

  static func louder(_ x: UnsafeMutableBufferPointer<Float>, db: Double = gainDb) {
    let g = Float(pow(10, db / 20))
    for i in x.indices {
      let y = x[i] * g, a = abs(y)
      x[i] = a <= knee ? y : a.isNaN ? 0 : (y < 0 ? -1 : 1) * (knee + (1 - knee) * tanh((a - knee) / (1 - knee)))
    }
  }
}

/// Bounded short-interval foreground retry scheduler for iOS phone-microphone recovery (Recorder.swift Slicer and
/// post-kill cold-start recovery): retries after transient AVAudioSession route teardown errors (0.5 s, 1.5 s, 3.0 s),
/// deduplicates back-to-back foreground signals, and invalidates in-flight callbacks via a generation counter so manual
/// stop, backgrounding, or a new interruption can never accidentally restart recording.
struct MicResumeRetry: Equatable {
  static let delays: [TimeInterval] = [0.5, 1.5, 3.0]
  static let dedupWindow: TimeInterval = 0.25

  private(set) var attempt = 0
  private(set) var generation: UInt64 = 0
  private(set) var active = false
  private var lastAttemptAt: TimeInterval?

  /// Starts a fresh retry cycle and returns its generation token, or nil when an identical non-forced cycle already
  /// attempted within `dedupWindow` (e.g. `didBecomeActive` followed immediately by Flutter's `foreground(true)`).
  mutating func beginCycle(now: TimeInterval, force: Bool = false) -> UInt64? {
    if !force, active, let last = lastAttemptAt, now - last < Self.dedupWindow { return nil }
    generation &+= 1
    attempt = 0
    active = false
    lastAttemptAt = now
    return generation
  }

  /// Schedules the next delayed retry when still in foreground and eligible, or ends the cycle once attempts are spent.
  mutating func nextDelay(foreground: Bool, canRetry: Bool, now: TimeInterval) -> (delay: TimeInterval, generation: UInt64)? {
    lastAttemptAt = now
    guard foreground, canRetry, attempt < Self.delays.count else {
      active = false
      return nil
    }
    let delay = Self.delays[attempt]
    attempt += 1
    active = true
    return (delay, generation)
  }

  func isValid(_ gen: UInt64, foreground: Bool, canRetry: Bool) -> Bool {
    gen == generation && foreground && canRetry
  }

  mutating func cancel() {
    generation &+= 1
    attempt = 0
    active = false
    lastAttemptAt = nil
  }
}

/// Policy for the local interruption reminder notification on iOS phone-microphone recording: debounces brief
/// interruptions via a system-scheduled 30 s trigger (survives background suspension/kill during a call), upgrades to
/// immediate delivery when background auto-resume fails after the interruption ends, deduplicates on a single fixed
/// identifier, suppresses the OS banner while already in foreground, and clears on recovery or manual stop.
struct MicInterruptNotice: Equatable {
  static let identifier = "alldayrec.mic.interrupted"
  static let debounceSeconds: TimeInterval = 30

  enum Action: Equatable {
    case none
    case schedule(delay: TimeInterval)
    case deliverNow
    case clear
  }

  private(set) var episodeAt: Int64?
  private(set) var immediateSentForEpisode: Int64?

  static func copy(zh: Bool) -> (title: String, body: String) {
    zh
      ? ("录音已暂停", "录音已被打断暂停，点击回到 App 续录")
      : ("Recording paused", "Recording was interrupted and paused. Tap to return to the app and resume.")
  }

  static func shouldPresentInForeground(identifier: String) -> Bool {
    identifier != Self.identifier
  }

  mutating func onInterruptionBegan(at: Int64) -> Action {
    guard episodeAt != at else { return .none }
    episodeAt = at
    return .schedule(delay: Self.debounceSeconds)
  }

  mutating func onResumeFailed(at: Int64, foreground: Bool) -> Action {
    guard !foreground else { return .none }
    guard immediateSentForEpisode != at else { return .none }
    episodeAt = at
    immediateSentForEpisode = at
    return .deliverNow
  }

  mutating func onRecoveredOrStopped() -> Action {
    episodeAt = nil
    immediateSentForEpisode = nil
    return .clear
  }
}

/// Process-wide mutual exclusion for D3200 Wi-Fi hotspot fast transfer: an iPhone can only join one bean hotspot at a
/// time. A second D3200 requesting Wi-Fi fast transfer while another holds this lock is refused cleanly without
/// interrupting the active transfer, phone mic recording, or other BLE links.
enum BeanWifiMutex {
  private static let lock = NSLock()
  private static var owner: String?
  private static var ownerLease: String?

  /// Acquires the hotspot mutex for `device` and returns a unique lease id (or nil if held by another device).
  /// Passing the current `lease` for `device` reuses the lease idempotently (click-to-lock -> join).
  static func acquire(_ device: String, lease: String? = nil) -> String? {
    guard !device.isEmpty else { return nil }
    lock.lock()
    defer { lock.unlock() }
    if owner == nil {
      let id = UUID().uuidString
      owner = device
      ownerLease = id
      return id
    }
    if owner == device, let lease, lease == ownerLease {
      return ownerLease
    }
    return nil
  }

  static func tryAcquire(_ device: String) -> Bool {
    guard !device.isEmpty else { return false }
    lock.lock()
    defer { lock.unlock() }
    if owner == nil {
      owner = device
      ownerLease = UUID().uuidString
      return true
    }
    return owner == device
  }

  static func release(_ device: String, lease: String? = nil) {
    lock.lock()
    defer { lock.unlock() }
    guard owner == device else { return }
    if let lease, ownerLease != lease { return }
    owner = nil
    ownerLease = nil
  }

  static func holder() -> String? {
    lock.lock()
    defer { lock.unlock() }
    return owner
  }

  static func isBusyFor(_ device: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return owner != nil && owner != device
  }

  static func reset() {
    lock.lock()
    defer { lock.unlock() }
    owner = nil
    ownerLease = nil
  }
}

/// Persisted recording recovery decision at launch (after iOS reclaims the app in the background).
enum MicKillRecovery {
  enum LaunchAction: Equatable {
    case none
    case clearStale
    case restoreBLE
    case autoRecoverNow
    case deferUntilForeground
  }

  enum MicAction: Equatable {
    case none
    case clearStale
    case autoRecoverNow
    case deferUntilForeground
  }

  /// Decoupled multi-source launch recovery plan: BLE hardware links always restore independently
  /// (including background state restoration) while phone-mic recovery runs in foreground or defers until foreground.
  struct LaunchPlan: Equatable {
    let restoreBleDevices: [String]
    let micAction: MicAction
  }

  static func launchPlan(micEnabled: Bool, enabledBleDevices: [String], hasCredentials: Bool, foreground: Bool) -> LaunchPlan {
    guard hasCredentials else {
      return LaunchPlan(restoreBleDevices: [], micAction: micEnabled ? .clearStale : .none)
    }
    let mic: MicAction = !micEnabled ? .none : (foreground ? .autoRecoverNow : .deferUntilForeground)
    return LaunchPlan(restoreBleDevices: enabledBleDevices, micAction: mic)
  }

  static func launchAction(wasActive: Bool, source: String?, hasCredentials: Bool, foreground: Bool) -> LaunchAction {
    guard wasActive else { return .none }
    guard hasCredentials else { return .clearStale }
    if source == "ble" { return .restoreBLE }
    return foreground ? .autoRecoverNow : .deferUntilForeground
  }

  static func recoveryNote(code: String, at: Int64, detail: String? = nil) -> [String: Any] {
    var out: [String: Any] = ["code": code, "at": at]
    if let detail, !detail.isEmpty { out["detail"] = detail }
    return out
  }
}

extension Store {
  /// A queued file's start (unix ms), sample count, BLE recorder and capture gain: <start>_g<dB>_<n>.ogg for the
  /// microphone's, the gain it was recorded with (nil in a name from an app before: sent without one), or
  /// <start>_g<dB>.ogg for a piece a kill cut short; the BLE recorder's carry its name instead: <start>@LR-P1-XXXX.ogg,
  /// uploaded as that device. Anything else (<start>_g6.part.ogg, still being written) is no piece.
  static func piece(_ f: URL) -> (start: Int64, n: Int64?, device: String?, gainDb: Double?)? {
    let at = f.deletingPathExtension().lastPathComponent.split(separator: "@", maxSplits: 1)
    var p = at[0].split(separator: "_", omittingEmptySubsequences: false)
    guard ["ogg", "aac"].contains(f.pathExtension), (1...3).contains(p.count), let start = Int64(p.removeFirst()) else { return nil }
    var gain: Double?, n: Int64?
    if p.first?.first == "g" { guard let g = Double(p.removeFirst().dropFirst()), g.isFinite else { return nil }; gain = g }
    if let s = p.first { guard p.count == 1, let v = Int64(s) else { return nil }; n = v }
    return (start, n, at.count == 2 ? String(at[1]) : nil, gain)
  }

  /// The first pieces of the queue `q` that go up as one request, at most 30: one device's 1 s pieces that follow each
  /// other (a stop or a kill leaves a gap). Following means later: with what is said now first, the backlog after it is
  /// older and goes on its own. The microphone's also join sample to sample, all Ogg at one gain: their one start, n
  /// and gain then hold for every one of them (a piece a kill cut short has no n and goes alone, as do old .aac ones).
  static func batch(_ q: [URL], maxBatch: Int = 30, batchGapMs: Int64 = 1500) -> [URL] {
    guard let f = q.first, var last = piece(f) else { return Array(q.prefix(1)) }
    var out = [f]
    for f in q.dropFirst() {
      guard out.count < maxBatch, let p = piece(f), p.device == last.device, (1...batchGapMs).contains(p.start - last.start) else { break }
      if p.device == nil {
        guard let n = last.n, p.n != nil, p.gainDb == last.gainDb, f.pathExtension == "ogg", out[0].pathExtension == "ogg",
              abs(last.start + n / 16 - p.start) <= 1 else { break }  // 16 samples a ms; starts are rounded down
      }
      out.append(f)
      last = p
    }
    return out
  }

  static let liveRecencyMs: Int64 = 300_000

  /// Cross-device live-first queue prioritization: ANY device's live pieces (phone mic or any connected hardware)
  /// always go ahead of ANY device's historical offline backlog (e.g. a bean's SD-card or Wi-Fi fast-transfer backlog).
  /// Within each tier, chronological start order is preserved.
  static func prioritizeQueue(
    _ q: [URL],
    holdOf: (String) -> Int64?,
    liveFromOf: (String) -> Int64?,
    nowMs: Int64
  ) -> [URL] {
    guard q.count > 1 else { return q }
    let latestInQueue = q.compactMap { piece($0)?.start }.max() ?? nowMs
    let refMs = latestInQueue < 1_000_000_000_000 ? latestInQueue : max(nowMs, latestInQueue)
    func isLive(_ f: URL) -> Bool {
      guard let p = piece(f) else { return false }
      // Always enforce recency window: BeanSync never clears live:<dev>, so hours-old offline
      // or Wi-Fi fast-transfer backlog must NEVER pre-empt another device's live pieces.
      let recent = p.start >= refMs - liveRecencyMs && p.start <= refMs + 60_000
      guard recent else { return false }
      if let d = p.device {
        if let marker = holdOf(d) ?? liveFromOf(d) {
          return p.start >= marker
        }
        return true
      }
      return true
    }
    return q.filter(isLive) + q.filter { !isLive($0) }
  }

  static let maxPieceSeconds: Double = 3600

  /// The audio length of one queued/archived piece: the microphone's sample count when its name has one, else the
  /// last Ogg page's granule position (Opus at 48 kHz). Nil for a format we cannot read (old AAC pieces without n)
  /// or a duration beyond one hour (a corrupt page header must not produce an astronomical total).
  static func pieceSeconds(_ f: URL) -> Double? {
    guard let p = piece(f) else { return nil }
    let seconds: Double?
    if let n = p.n, n > 0 {
      seconds = Double(n) / 16000
    } else if f.pathExtension == "ogg" {
      seconds = oggSeconds(f)
    } else {
      seconds = nil
    }
    guard let seconds, seconds > 0, seconds <= maxPieceSeconds else { return nil }
    return seconds
  }

  /// Seconds covered by an Ogg Opus file: its final EOS page's granule position at 48 kHz. The last 32 KB are
  /// searched for a page whose version is 0, header has the EOS flag, and whose lacing values add up to the exact
  /// end of the file, so random bytes inside audio cannot pass as a page header.
  static func oggSeconds(_ f: URL) -> Double? {
    guard let h = try? FileHandle(forReadingFrom: f) else { return nil }
    defer { try? h.close() }
    guard let end = try? h.seekToEnd(), end > 27 else { return nil }
    let tail = min(Int(end), 32768)
    guard let _ = try? h.seek(toOffset: end - UInt64(tail)), let data = try? h.readToEnd() else { return nil }
    let b = [UInt8](data)
    var i = b.count - 27
    while i >= 0 {
      if b[i] == 0x4f, b[i + 1] == 0x67, b[i + 2] == 0x67, b[i + 3] == 0x53,  // "OggS"
         b[i + 4] == 0, (b[i + 5] & 0x04) != 0 {  // version 0, EOS page
        let segments = Int(b[i + 26])
        if i + 27 + segments <= b.count {
          var payload = 0
          for j in 0..<segments { payload += Int(b[i + 27 + j]) }
          if i + 27 + segments + payload == b.count {
            let g = le(b, i + 6, 8)
            guard g > 0, g < UInt64(Int64.max) else { return nil }
            let seconds = Double(g) / 48000
            return seconds > 0 && seconds <= maxPieceSeconds ? seconds : nil
          }
        }
      }
      i -= 1
    }
    return nil
  }
}

/// The queue reads one immutable snapshot so a server change cannot mix two accounts.
struct UploadTarget: Equatable {
  let server: String
  let token: String

  init?(_ server: String?, _ token: String?) {
    guard let server, let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          server.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
          let u = URLComponents(string: server), ["https", "http"].contains(u.scheme?.lowercased() ?? ""),
          let host = u.host, !host.isEmpty, u.user == nil, u.password == nil,
          u.fragment == nil, u.query == nil, (1...65535).contains(u.port ?? 443), u.url != nil else { return nil }
    self.server = server
    self.token = token
  }
}

/// Continuous time below -85 dBFS, independent of slice duration and UI polling.
struct MicInput {
  private var quietSamples = 0
  var quietMs: Int { quietSamples / 16 } // resampled 16 kHz mono

  mutating func observe(_ pcm: UnsafeBufferPointer<Float>) {
    guard !pcm.isEmpty else { return }
    let energy = pcm.reduce(Float.zero) { $0 + $1 * $1 }
    quietSamples = energy < Float(pcm.count) * 3.16228e-9 ? min(80000, quietSamples + pcm.count) : 0
  }
}

/// Foreground away probe candidate: same full LR name, unbound (`LR_BOUND == 0`), and a new peripheral UUID.
struct BleRepairCandidate: Equatable {
  let name: String
  let id: String
  let rssi: Int
  let discoveredAt: TimeInterval
}

/// Pure state machine for bounded foreground short-scans while a bound LR recorder stays `away` on an old `bleId`.
/// Never scans in background, when connected, when unbound/kicked, or without a stored `bleId`; cools down between
/// scans and only emits a candidate for an exact same-name, unbound (`state >= 0 && state & 1 == 0`), connectable
/// peripheral whose identifier differs from the stored `bleId`.
struct BleRepairProbe {
  static let defaultAwayDelay: TimeInterval = 6
  static let defaultScanDuration: TimeInterval = 5
  static let defaultCooldown: TimeInterval = 30
  static let defaultCandidateTtl: TimeInterval = 90

  enum Action: Equatable {
    case none
    case scheduleStart(after: TimeInterval)
    case startScan(duration: TimeInterval)
    case stopScan
  }

  enum Discovery: Equatable {
    case ignore
    case reconnectOriginal(id: String)
    case candidate(BleRepairCandidate)
  }

  let awayDelay: TimeInterval
  let scanDuration: TimeInterval
  let cooldown: TimeInterval
  let candidateTtl: TimeInterval

  private(set) var foreground = false
  private(set) var away = false
  private(set) var missingPeripheral = false
  private(set) var eligibleSince: TimeInterval?
  private(set) var scanning = false
  private(set) var scanStartedAt: TimeInterval?
  private(set) var lastScanEndedAt: TimeInterval?
  private(set) var candidate: BleRepairCandidate?

  init(awayDelay: TimeInterval = defaultAwayDelay,
       scanDuration: TimeInterval = defaultScanDuration,
       cooldown: TimeInterval = defaultCooldown,
       candidateTtl: TimeInterval = defaultCandidateTtl) {
    self.awayDelay = awayDelay
    self.scanDuration = scanDuration
    self.cooldown = cooldown
    self.candidateTtl = candidateTtl
  }

  /// Strict candidate filter: exact same full LR name, scan-response manufacturer state present with `LR_BOUND == 0`
  /// (bit 0 clear) and not busy (bit 1 clear, connectable != false), and a different identifier from `currentId`.
  static func match(boundName: String?, currentId: String?, discoveredId: String, advertisedName: String?,
                    state: Int, connectable: Bool?) -> Bool {
    guard let bound = boundName, Store.fullName(bound) else { return false }
    guard let cur = currentId?.trimmingCharacters(in: .whitespacesAndNewlines), !cur.isEmpty else { return false }
    let disc = discoveredId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !disc.isEmpty, disc.caseInsensitiveCompare(cur) != .orderedSame else { return false }
    guard advertisedName == bound, Store.fullNameConfirmed(advertisedName, state: state) else { return false }
    guard (state & 1) == 0, (state & 2) == 0, connectable != false else { return false }
    return true
  }

  /// Validates an explicit user tap to switch `bleId` to `targetId` for `expectedName` (requires foreground + away).
  static func validSwitch(boundName: String?, expectedName: String, currentId: String?, targetId: String,
                          candidate: BleRepairCandidate?, foreground: Bool, away: Bool) -> String? {
    guard foreground, away else { return nil }
    guard let bound = boundName, Store.fullName(bound), bound == expectedName else { return nil }
    guard let cur = currentId?.trimmingCharacters(in: .whitespacesAndNewlines), !cur.isEmpty else { return nil }
    let next = targetId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !next.isEmpty, next.caseInsensitiveCompare(cur) != .orderedSame else { return nil }
    guard let cand = candidate, cand.name == bound,
          cand.id.caseInsensitiveCompare(next) == .orderedSame else { return nil }
    return next
  }

  /// Starts bounded recovery when a stored `bleId` is absent from iOS's CoreBluetooth peripheral cache.
  /// Runs a bounded short-scan immediately in foreground (respecting cooldown), or stays in `away` without scanning
  /// in background. Discovered peripherals matching the original `bleId` reconnect directly; same-name unbound new
  /// identifiers emit a one-tap candidate without silently overwriting `bleId`.
  mutating func beginMissingPeripheralLookup(foreground: Bool, hasBoundDevice: Bool, now: TimeInterval) -> Action {
    self.foreground = foreground
    if !hasBoundDevice {
      let wasScanning = scanning
      scanning = false
      scanStartedAt = nil
      eligibleSince = nil
      candidate = nil
      missingPeripheral = false
      away = false
      return wasScanning ? .stopScan : .none
    }
    away = true
    missingPeripheral = true
    candidate = nil
    if !foreground {
      let wasScanning = scanning
      if wasScanning {
        scanning = false
        scanStartedAt = nil
        lastScanEndedAt = now
      }
      eligibleSince = nil
      return wasScanning ? .stopScan : .none
    }
    if scanning { return .none }
    eligibleSince = now
    let readyByCooldown = lastScanEndedAt.map { $0 + cooldown } ?? -.infinity
    if now >= readyByCooldown {
      scanning = true
      scanStartedAt = now
      return .startScan(duration: scanDuration)
    }
    return .scheduleStart(after: readyByCooldown - now)
  }

  mutating func update(foreground: Bool, away: Bool, hasBoundDevice: Bool, now: TimeInterval) -> Action {
    self.foreground = foreground
    self.away = away
    if !hasBoundDevice {
      let wasScanning = scanning
      scanning = false
      scanStartedAt = nil
      eligibleSince = nil
      candidate = nil
      missingPeripheral = false
      if !away { lastScanEndedAt = nil }
      return wasScanning ? .stopScan : .none
    }
    if let cand = candidate, now - cand.discoveredAt >= candidateTtl {
      candidate = nil
    }
    let eligible = foreground && away
    if !eligible {
      let wasScanning = scanning
      if wasScanning {
        scanning = false
        scanStartedAt = nil
        lastScanEndedAt = now
      }
      eligibleSince = nil
      candidate = nil
      return wasScanning ? .stopScan : .none
    }
    if candidate != nil {
      if scanning {
        scanning = false
        scanStartedAt = nil
        lastScanEndedAt = now
        return .stopScan
      }
      return .none
    }
    if eligibleSince == nil { eligibleSince = now }
    if scanning {
      if now - (scanStartedAt ?? now) >= scanDuration {
        scanning = false
        scanStartedAt = nil
        lastScanEndedAt = now
        return .stopScan
      }
      return .none
    }
    let readyByAway = (eligibleSince ?? now) + awayDelay
    let readyByCooldown = lastScanEndedAt.map { $0 + cooldown } ?? -.infinity
    let nextStart = max(readyByAway, readyByCooldown)
    if now >= nextStart {
      scanning = true
      scanStartedAt = now
      return .startScan(duration: scanDuration)
    }
    return .scheduleStart(after: nextStart - now)
  }

  mutating func finishScan(now: TimeInterval) -> Action {
    guard scanning else { return .none }
    scanning = false
    scanStartedAt = nil
    lastScanEndedAt = now
    return .stopScan
  }

  mutating func handleDiscover(boundName: String?, currentId: String?, discoveredId: String, advertisedName: String?,
                               state: Int, connectable: Bool?, rssi: Int, allowOriginalReconnect: Bool,
                               now: TimeInterval) -> Discovery {
    guard scanning, foreground, away else { return .ignore }
    if allowOriginalReconnect,
       let cur = currentId?.trimmingCharacters(in: .whitespacesAndNewlines), !cur.isEmpty {
      let disc = discoveredId.trimmingCharacters(in: .whitespacesAndNewlines)
      if !disc.isEmpty, disc.caseInsensitiveCompare(cur) == .orderedSame,
         connectable != false, (state < 0 || (state & 2) == 0) {
        scanning = false
        scanStartedAt = nil
        eligibleSince = nil
        missingPeripheral = false
        candidate = nil
        return .reconnectOriginal(id: disc)
      }
    }
    guard Self.match(boundName: boundName, currentId: currentId, discoveredId: discoveredId,
                     advertisedName: advertisedName, state: state, connectable: connectable) else { return .ignore }
    let cand = BleRepairCandidate(name: boundName!, id: discoveredId, rssi: rssi, discoveredAt: now)
    candidate = cand
    scanning = false
    scanStartedAt = nil
    lastScanEndedAt = now
    return .candidate(cand)
  }

  mutating func onDiscover(boundName: String?, currentId: String?, discoveredId: String, advertisedName: String?,
                           state: Int, connectable: Bool?, rssi: Int, now: TimeInterval) -> BleRepairCandidate? {
    if case .candidate(let cand) = handleDiscover(boundName: boundName, currentId: currentId,
                                                  discoveredId: discoveredId, advertisedName: advertisedName,
                                                  state: state, connectable: connectable, rssi: rssi,
                                                  allowOriginalReconnect: false, now: now) {
      return cand
    }
    return nil
  }

  mutating func onConnected() {
    away = false
    missingPeripheral = false
    eligibleSince = nil
    scanning = false
    scanStartedAt = nil
    lastScanEndedAt = nil
    candidate = nil
  }

  mutating func consumeCandidate() -> BleRepairCandidate? {
    let cand = candidate
    candidate = nil
    missingPeripheral = false
    scanning = false
    scanStartedAt = nil
    eligibleSince = nil
    lastScanEndedAt = nil
    return cand
  }
}
