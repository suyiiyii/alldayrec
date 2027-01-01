// Firmware updates of the recorders with MCUboot's two slots, over SMP (MCUmgr): docs/PROTOCOLS.md §10, as SmpDfu.kt does
// it on Android. Here the bytes (CBOR, frames, the image and its package) and the order of the steps; the Bluetooth side
// is SmpRun.swift. Foundation only, so app/ios/StoreCheck runs all of it against docs/test-vectors/mcumgr_smp_v1.json.
import Foundation

/// `code`: as the test vectors name it, or one the recorder page words (DfuRun.said).
struct SmpError: Error, Equatable, CustomStringConvertible {
  let code: String
  var detail = ""
  var rc: Int?
  var description: String { detail.isEmpty ? code : "\(code): \(detail)" }

  static func cbor(_ why: String) -> SmpError { SmpError(code: "bad_cbor", detail: why) }
  static func frame(_ why: String) -> SmpError { SmpError(code: "bad_frame", detail: why) }
  static func package(_ why: String) -> SmpError { SmpError(code: "bad_package", detail: why) }
  static let transport = SmpError(code: "transportMismatch")
  static let dropped = SmpError(code: "dfuDropped")
  static let timeout = SmpError(code: "timeout", detail: "no answer from the recorder")
}

// MARK: - CBOR (§10.2.4)

enum Cbor: Hashable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
  case uint(UInt64)
  case nint(UInt64)  // -1 - n
  case bytes([UInt8])
  case text(String)
  case array([Cbor])
  case map([Cbor: Cbor])
  case bool(Bool)
  case null

  init(_ n: Int) { self = n < 0 ? .nint(UInt64(-1 - n)) : .uint(UInt64(n)) }
  init(stringLiteral s: String) { self = .text(s) }
  init(integerLiteral n: Int) { self.init(n) }
  init(booleanLiteral b: Bool) { self = .bool(b) }

  var int: Int? {
    switch self {
    case .uint(let n): return Int(exactly: n)
    case .nint(let n): return Int(exactly: n).map { -1 - $0 }
    default: return nil
    }
  }

  private static func head(_ major: UInt8, _ n: UInt64) -> [UInt8] {
    let m = major << 5
    if n < 24 { return [m | UInt8(n)] }
    let (info, size): (UInt8, Int) = n <= 0xFF ? (24, 1) : n <= 0xFFFF ? (25, 2) : n <= 0xFFFF_FFFF ? (26, 4) : (27, 8)
    return [m | info] + (0..<size).reversed().map { UInt8(truncatingIfNeeded: n >> (8 * UInt64($0))) }
  }

  /// Deterministic (RFC 8949 §4.2.1): shortest lengths, a map's keys in the order of their encoded bytes.
  var encoded: [UInt8] {
    switch self {
    case .uint(let n): return Cbor.head(0, n)
    case .nint(let n): return Cbor.head(1, n)
    case .bytes(let b): return Cbor.head(2, UInt64(b.count)) + b
    case .text(let s): return Cbor.head(3, UInt64(s.utf8.count)) + s.utf8
    case .array(let a): return Cbor.head(4, UInt64(a.count)) + a.flatMap(\.encoded)
    case .map(let m):
      let items = m.map { ($0.key.encoded, $0.value.encoded) }.sorted { $0.0.lexicographicallyPrecedes($1.0) }
      return Cbor.head(5, UInt64(items.count)) + items.flatMap { $0.0 + $0.1 }
    case .bool(let b): return [b ? 0xF5 : 0xF4]
    case .null: return [0xF6]
    }
  }

  /// The one value `b` holds. Zephyr's zcbor sends its arrays and maps without a length, closed by 0xFF.
  static func decode(_ b: [UInt8]) throws -> Cbor {
    var at = 0
    guard let v = try item(b, &at, 0) else { throw SmpError.cbor("break outside a container") }
    guard at == b.count else { throw SmpError.cbor("\(b.count - at) B after the value") }
    return v
  }

  private static func take(_ b: [UInt8], _ at: inout Int, _ n: UInt64) throws -> ArraySlice<UInt8> {
    guard n <= UInt64(b.count - at) else { throw SmpError.cbor("cut short") }
    defer { at += Int(n) }
    return b[at..<(at + Int(n))]
  }

  /// nil: the break that ends a container without a length.
  private static func item(_ b: [UInt8], _ at: inout Int, _ depth: Int) throws -> Cbor? {
    guard depth < 16 else { throw SmpError.cbor("nested too deep") }  // the recorder's bytes must not run the stack out
    let first = try take(b, &at, 1).first!, major = first >> 5, info = first & 31
    if major == 7 {
      switch info {
      case 20: return .bool(false)
      case 21: return .bool(true)
      case 22, 23: return .null  // null, undefined
      case 31: return nil
      default: throw SmpError.cbor("simple value \(info)")
      }
    }
    let open = info == 31 && (major == 4 || major == 5)
    guard info < 28 || open else { throw SmpError.cbor("length \(info)") }
    let n = info < 24 || open ? UInt64(info) : try take(b, &at, 1 << UInt64(info - 24)).reduce(0) { $0 << 8 | UInt64($1) }
    switch major {
    case 0: return .uint(n)
    case 1: return .nint(n)
    case 2: return .bytes([UInt8](try take(b, &at, n)))
    case 3:
      guard let s = String(bytes: try take(b, &at, n), encoding: .utf8) else { throw SmpError.cbor("text not UTF-8") }
      return .text(s)
    case 4:
      var out: [Cbor] = []
      while open || UInt64(out.count) < n {
        guard let v = try item(b, &at, depth + 1) else { if open { break }; throw SmpError.cbor("break in an array") }
        out.append(v)
      }
      return .array(out)
    case 5:
      var out: [Cbor: Cbor] = [:]
      while open || UInt64(out.count) < n {
        guard let k = try item(b, &at, depth + 1) else { if open { break }; throw SmpError.cbor("break in a map") }
        guard let v = try item(b, &at, depth + 1) else { throw SmpError.cbor("key without a value") }
        guard out.updateValue(v, forKey: k) == nil else { throw SmpError.cbor("key twice") }
      }
      return .map(out)
    default: throw SmpError.cbor("type \(major)")
    }
  }
}

// MARK: - SMP frames (§10.2.2, §10.2.3)

struct SmpFrame: Equatable {
  static let header = 8, maxFrame = 4096
  static let read: UInt8 = 0, write: UInt8 = 2  // requests; the answer's op is one more
  var ver: UInt8 = 1  // SMP v2 out, either in
  var op: UInt8, group: UInt16, seq: UInt8, id: UInt8
  var body: [Cbor: Cbor] = [:]

  var encoded: [UInt8] {
    let b = Cbor.map(body).encoded
    return [ver << 3 | op, 0, UInt8(b.count >> 8), UInt8(b.count & 0xFF), UInt8(group >> 8), UInt8(group & 0xFF), seq, id] + b
  }

  static func decode(_ b: [UInt8]) throws -> SmpFrame {
    guard b.count >= header, b.count == header + (Int(b[2]) << 8 | Int(b[3])) else { throw SmpError.frame("length") }
    guard case .map(let body) = try Cbor.decode([UInt8](b[header...])) else { throw SmpError.frame("not a map") }
    return SmpFrame(ver: b[0] >> 3 & 3, op: b[0] & 7, group: UInt16(b[4]) << 8 | UInt16(b[5]), seq: b[6], id: b[7], body: body)
  }

  /// A frame in the pieces one Write Without Response each takes.
  static func pieces(_ frame: [UInt8], _ payload: Int) -> [[UInt8]] {
    stride(from: 0, to: frame.count, by: payload).map { [UInt8](frame[$0..<min($0 + payload, frame.count)]) }
  }
}

/// Puts an answer together from its notifications.
struct SmpReassembly {
  private var buf: [UInt8] = []

  mutating func feed(_ b: [UInt8]) throws -> [UInt8]? {
    buf += b
    guard buf.count >= SmpFrame.header else { return nil }
    let want = SmpFrame.header + (Int(buf[2]) << 8 | Int(buf[3]))
    guard want <= SmpFrame.maxFrame, buf.count <= want else { buf = []; throw SmpError.frame("\(want) B announced") }
    guard buf.count == want else { return nil }
    defer { buf = [] }
    return buf
  }
}

// MARK: - The image and its package (§10.4)

struct SmpImage: Equatable {
  typealias Sha256 = ([UInt8]) -> [UInt8]
  static let maxBytes = 16 << 20, maxManifest = 256 << 10
  private static let magic: [UInt8] = [0x3D, 0xB8, 0xF3, 0x96]
  let bin: [UInt8]
  let hash: [UInt8]     // TLV 0x10: what the recorder names the image by
  let fileSha: [UInt8]  // the whole file's: the upload's id, by which the recorder goes on with a cut one

  /// A signed .bin, its header, TLVs and hash checked.
  init(_ bin: [UInt8], sha256: Sha256) throws {
    func le(_ at: Int, _ n: Int) -> Int { (0..<n).reduce(0) { $0 | Int(bin[at + $1]) << (8 * $1) } }
    func cut(_ ok: Bool) throws { if !ok { throw SmpError(code: "truncated") } }
    /// The TLVs of the area at `at`, and where it ends.
    func tlvs(_ at: Int, _ magic: Int) throws -> (list: [(type: Int, value: ArraySlice<UInt8>)], end: Int) {
      try cut(at + 4 <= bin.count)
      guard le(at, 2) == magic else { throw SmpError(code: "bad_tlv_magic") }
      let end = at + le(at + 2, 2)
      try cut(end >= at + 4 && end <= bin.count)
      var i = at + 4, list: [(type: Int, value: ArraySlice<UInt8>)] = []
      while i < end {
        try cut(i + 4 <= end)
        let type = le(i, 2), next = i + 4 + le(i + 2, 2)
        try cut(next <= end)
        list.append((type: type, value: bin[(i + 4)..<next]))
        i = next
      }
      return (list, end)
    }
    try cut(bin.count >= 32)
    guard bin.starts(with: SmpImage.magic) else { throw SmpError(code: "bad_magic") }
    let hdr = le(8, 2), prot = le(10, 2), size = le(12, 4)
    guard hdr >= 32, size > 0, prot == 0 || prot >= 4 else { throw SmpError(code: "bad_header") }
    let hashed = hdr + size + prot
    try cut(hashed <= bin.count)
    if prot > 0 {
      guard try tlvs(hdr + size, 0x6908).end == hashed else { throw SmpError(code: "bad_header", detail: "protected TLVs") }
    }
    let shas = try tlvs(hashed, 0x6907).list.filter { $0.type == 0x10 }
    guard shas.count == 1, shas[0].value.count == 32 else { throw SmpError(code: "no_sha256") }
    hash = [UInt8](shas[0].value)
    guard sha256([UInt8](bin[..<hashed])) == hash else { throw SmpError(code: "sha256_mismatch") }
    self.bin = bin
    fileSha = sha256(bin)
  }

  private struct Manifest: Decodable {
    struct File: Decodable { let file: String?, image_index: Int?, size: Int?, sha256: String?, mcuboot_hash: String? }
    let transport: String?, format: String?, model: String?, version: String?, files: [File]?
  }

  /// One file of the package by name, nil: not in it; throws over `max` bytes.
  typealias Member = (_ name: String, _ max: Int) throws -> [UInt8]?

  /// Whether the package is one for SMP by its content, whatever the server said of it.
  static func isSmp(_ data: [UInt8], member: Member) -> Bool {
    if data.starts(with: magic) { return true }
    guard let m = try? member("manifest.json", maxManifest) else { return false }
    return (try? JSONDecoder().decode(Manifest.self, from: Data(m)))?.transport == Dfu.smp
  }

  /// The image of what the server sent: a signed .bin, or a .zip (read through `member`) that says what is in it.
  /// `hash`: the mcuboot_hash the server listed, if it did.
  static func package(_ data: [UInt8], model: String?, version: String?, hash: String?, sha256: Sha256, member: Member) throws -> SmpImage {
    let image: SmpImage
    if data.starts(with: magic) {
      image = try SmpImage(data, sha256: sha256)
    } else {
      guard let json = try member("manifest.json", maxManifest) else { throw SmpError.package("no manifest.json") }
      guard let m = try? JSONDecoder().decode(Manifest.self, from: Data(json)) else { throw SmpError.package("manifest.json") }
      guard m.transport == Dfu.smp else { throw SmpError.transport }
      guard m.format ?? "mcuboot_zip" == "mcuboot_zip" else { throw SmpError.package("format") }
      guard m.model == nil || m.model == model, m.version == nil || m.version == version else { throw SmpError.package("model or version") }
      let main = (m.files ?? []).filter { $0.image_index ?? 0 == 0 }
      guard main.count == 1, let name = main[0].file, safe(name) else { throw SmpError.package("files") }
      guard let bin = try member(name, maxBytes) else { throw SmpError.package("\(name) missing") }
      image = try SmpImage(bin, sha256: sha256)
      guard main[0].size == bin.count, main[0].sha256?.lowercased() == hex(image.fileSha),
            main[0].mcuboot_hash?.lowercased() == hex(image.hash) else { throw SmpError.package("size, sha256 or mcuboot_hash") }
    }
    guard hash == nil || hash?.lowercased() == hex(image.hash) else { throw SmpError.package("not the listed mcuboot_hash") }
    return image
  }

  static func safe(_ name: String) -> Bool {
    !name.contains("\\") && !name.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == ".." }
  }

  static func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
}

// MARK: - The update (§10.3)

/// The connection to the recorder's SMP characteristic, or the check's fake recorder.
protocol SmpLink: AnyObject {
  /// What one Write Without Response takes: the ATT MTU - 3.
  var payload: Int { get }
  func write(_ piece: [UInt8]) throws
  /// The next notification; throws SmpError.timeout after `seconds`, SmpError.dropped once the link is down.
  func notification(_ seconds: TimeInterval) throws -> [UInt8]
}

/// One update over `link`, each call waiting for the recorder: not for the main thread.
final class SmpDfu {
  /// Zephyr's default buffer for a request (CONFIG_MCUMGR_TRANSPORT_NETBUF_SIZE): no frame is longer, whatever the MTU.
  static let maxRequest = 384
  private let link: SmpLink
  private let log: (String) -> Void
  private var seq: UInt8 = 0

  init(_ link: SmpLink, log: @escaping (String) -> Void = { _ in }) {
    self.link = link
    self.log = log
  }

  /// Into the second slot, checked there, marked for one trial start, restarted. Never confirmed from here: the new
  /// firmware does so itself once it runs well, and MCUboot goes back to the old one if it does not.
  func upgrade(_ image: SmpImage, progress: (_ sent: Int, _ total: Int) -> Void) throws {
    let before = try slots()
    guard let running = before[0], running["active"] == true, running["confirmed"] == true else {
      throw SmpError(code: "not_confirmed", detail: "the running firmware is itself on trial")
    }
    if !holds(before[1], image) {
      try upload(image, progress)
      guard holds(try slots()[1], image) else { throw SmpError(code: "slot_mismatch", detail: "the second slot does not hold the image") }
    }
    try mark(image.hash)
    try reset()
  }

  private func holds(_ slot: [Cbor: Cbor]?, _ image: SmpImage) -> Bool {
    slot?["bootable"] == true && slot?["hash"] == .bytes(image.hash)
  }

  func slots() throws -> [Int: [Cbor: Cbor]] { try slots(ask(SmpFrame.read, 1, 0)) }

  private func slots(_ answer: [Cbor: Cbor]) throws -> [Int: [Cbor: Cbor]] {
    guard case .array(let images)? = answer["images"] else { throw SmpError.frame("no images") }
    var out: [Int: [Cbor: Cbor]] = [:]
    for case .map(let m) in images where m["image"]?.int ?? 0 == 0 {
      if let slot = m["slot"]?.int { out[slot] = m }
    }
    return out
  }

  /// The bytes of the image in one request: with all around them in one write, in eights for the flash, at least the
  /// image's header in the first (the recorder reads it there), and in several writes where the MTU is too small for that.
  private func room(_ body: [Cbor: Cbor], first: Bool) -> Int {
    let around = SmpFrame.header + Cbor.map(body).encoded.count + 8  // "data" and the longest length
    return max(first ? 32 : 8, (min(max(20, link.payload), SmpDfu.maxRequest) - around) / 8 * 8)
  }

  private func upload(_ image: SmpImage, _ progress: (Int, Int) -> Void) throws {
    let total = image.bin.count
    var off = 0, back = 0
    while off < total {
      var body: [Cbor: Cbor] = off == 0 ? ["image": 0, "len": Cbor(total), "off": 0, "sha": .bytes(image.fileSha)] : ["off": Cbor(off)]
      body["data"] = .bytes([UInt8](image.bin[off..<min(total, off + room(body, first: off == 0))]))
      let answer = try ask(SmpFrame.write, 1, 1, body, timeout: off == 0 ? 20 : 10)  // the first may erase the slot
      if answer["match"] == false { throw SmpError(code: "match_false", detail: "the recorder found the image damaged") }
      guard let next = answer["off"]?.int, (0...total).contains(next) else { throw SmpError(code: "bad_offset") }
      // the recorder's word: ahead where it kept a cut upload, back where it lost a piece, but not for ever
      if next <= off { back += 1 }
      guard back <= 5 else { throw SmpError(code: "bad_offset", detail: "stuck at \(off) of \(total) B") }
      off = next
      progress(off, total)
    }
  }

  /// `confirm`: for good, without a trial and so without a way back; no update does that.
  func mark(_ hash: [UInt8], confirm: Bool = false) throws {
    let slot = try slots(ask(SmpFrame.write, 1, 0, ["hash": .bytes(hash), "confirm": .bool(confirm)]))[1]
    guard slot?["pending"] == true, confirm || slot?["permanent"] != true else {
      throw SmpError(code: "not_pending", detail: "the recorder did not take the image for a trial")
    }
  }

  /// Back once the link is down: the recorder answers first and restarts seconds later, and a link made in between would
  /// be one to the old firmware.
  func reset() throws {
    do {
      _ = try ask(SmpFrame.write, 0, 5)
      let end = DispatchTime.now() + 15
      while true { _ = try link.notification(SmpDfu.left(end)) }
    } catch let e as SmpError where e == .dropped {
    } catch let e as SmpError where e == .timeout { throw SmpError(code: "dfuNoReboot") }
  }

  private static func left(_ end: DispatchTime) throws -> TimeInterval {
    let now = DispatchTime.now()
    guard now < end else { throw SmpError.timeout }
    return Double(end.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9
  }

  private func ask(_ op: UInt8, _ group: UInt16, _ id: UInt8, _ body: [Cbor: Cbor] = [:], timeout: TimeInterval = 10) throws -> [Cbor: Cbor] {
    seq &+= 1
    for piece in SmpFrame.pieces(SmpFrame(op: op, group: group, seq: seq, id: id, body: body).encoded, max(20, link.payload)) { try link.write(piece) }
    let end = DispatchTime.now() + timeout
    var rx = SmpReassembly()
    while true {
      guard let b = try rx.feed(link.notification(SmpDfu.left(end))) else { continue }
      let f = try SmpFrame.decode(b)
      guard f.op == op + 1, f.group == group, f.id == id, f.seq == seq else {
        log("late answer dropped: op \(f.op) group \(f.group) id \(f.id) seq \(f.seq), waiting for seq \(seq)")
        continue
      }
      if let rc = f.body["rc"]?.int, rc != 0 { throw SmpError(code: "rejected", detail: "rc \(rc)", rc: rc) }
      if case .map(let e)? = f.body["err"], let rc = e["rc"]?.int, rc != 0 {
        throw SmpError(code: "rejected", detail: "group \(e["group"]?.int ?? -1) rc \(rc)", rc: rc)
      }
      return f.body
    }
  }
}
