// From app/, on macOS: swiftc ios/Runner/RecorderAuth.swift ios/Runner/TenantCertAuth.swift ios/CertCheck/FakeBoard.swift
// "$PWD/ios/CertCheck/main.swift" -o <binary>. The shared vectors of docs/PROTOCOLS.md section 9, then whole rounds
// against a fake recorder with the server out of reach. CryptoKit's Ed25519 signatures differ from run to run: the
// phone's are verified, every other byte is compared.
import CryptoKit
import Foundation

struct Vectors: Decodable {
  struct Tenant: Decodable { let tenant_id, tenant_id_hash, tenant_root_pub: String }
  struct Phone: Decodable { let tenant, device, phone_pub, cert: String }
  struct Message: Decodable { let type: Int; let body: String; let frames: [String] }
  struct Expected: Decodable {
    let status: Int, failed_type: Int?, outcome: Int?, state: Int, anchor: String
    let pairing_allowed, business_allowed: Bool, erase_required: Int?, wipe_completed: Bool
  }
  struct Track: Decodable {
    let name: String, state: Int, anchor: String?, phone: String, messages: [Message], expected: Expected
    let signed_challenge, signed_ready, signed_cert: String?
  }
  let issued_at, expires_at: Int64
  let tenants: [String: Tenant], phones: [String: Phone], invalid_certificates: [String: String], cases: [String: [Track]]
}
func refused(_ what: String, _ body: () throws -> Void) {
  do { try body() } catch { return }
  preconditionFailure("accepted: \(what)")
}
func sha(_ b: Data) -> Data { Data(SHA256.hash(data: b)) }

let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().deletingLastPathComponent()
let v = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: repo.appendingPathComponent("docs/test-vectors/tenant_cert_auth_v2.json")))
let now = v.issued_at + 1

// certificates
precondition(v.phones.count == 4 && v.invalid_certificates.count == 4)
for p in v.phones.values {
  let t = v.tenants[p.tenant]!, c = try TenantCert(p.cert.bytes, now: now)
  precondition(c.tenantHash == t.tenant_id_hash.bytes && c.tenantHash == sha(Data(t.tenant_id.utf8)) && c.root == t.tenant_root_pub.bytes)
  precondition(c.phone == p.phone_pub.bytes && c.issued == v.issued_at && c.expires == v.expires_at)
  precondition(testKey("phone", p.device).publicKey.rawRepresentation == c.phone && testKey("root", p.tenant).publicKey.rawRepresentation == c.root)
  _ = try TenantCert(p.cert.bytes, now: v.expires_at - 1)
  refused("expired") { _ = try TenantCert(p.cert.bytes, now: v.expires_at) }
  refused("not yet valid") { _ = try TenantCert(p.cert.bytes, now: v.issued_at - 301) }
  refused("short") { _ = try TenantCert(p.cert.bytes.dropLast(), now: now) }
  refused("long") { _ = try TenantCert(p.cert.bytes + [0], now: now) }
}
for (what, c) in v.invalid_certificates { refused(what) { _ = try TenantCert(c.bytes, now: now) } }
for y in ["00", "01", "ec", "ed", "ee"] {
  let high = y > "01"
  for sign in [UInt8(0), 0x80] {
    precondition(!TenantCert.sound(y.bytes + Data(repeating: high ? 0xff : 0, count: 30) + [(high ? 0x7f : 0) | sign]))
  }
}
for y in ["26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05", "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a"] {
  precondition(!TenantCert.sound(y.bytes))
}

func identity(_ phone: String) throws -> TenantIdentity {
  let p = v.phones[phone]!
  return TenantIdentity(key: testKey("phone", p.device), cert: try TenantCert(p.cert.bytes, now: now))
}
func anchor(_ tenant: String) -> Data { v.tenants[tenant]!.tenant_id_hash.bytes + v.tenants[tenant]!.tenant_root_pub.bytes }

// every vector: its bytes, the fake recorder's verdict on it, and the app's own round against its recorder's side
var tracks = 0, messages = 0, pieces = 0
precondition(v.cases.count == 7)
for track in v.cases.values.joined() {
  tracks += 1
  let e = track.expected, board = FakeBoard(track.state, anchor: track.anchor.map(anchor))
  func body(_ type: Int) -> Data? { track.messages.first { $0.type == type }?.body.bytes }
  board.challengeNonce = body(2)!.dropFirst(2); board.linkNonce = body(4)?.dropFirst(1)
  for m in track.messages {
    messages += 1; pieces += m.frames.count
    precondition(try! TenantCertAuth.frames(m.type, m.body.bytes) == m.frames.map(\.bytes), track.name)
    precondition(m.frames.allSatisfy { $0.count <= 40 })
    if [1, 3, 5].contains(m.type) { m.frames.forEach { board.write(m.type, $0.bytes) } }
  }
  precondition(board.wire == track.messages.filter { ![1, 3, 5].contains($0.type) }.flatMap { $0.frames.map(\.bytes) }, track.name)
  precondition(board.state == e.state && board.anchor == anchor(e.anchor) && board.business == e.business_allowed && board.wiped == e.wipe_completed)
  precondition(board.erases.map { $0 ? 1 : 0 } == e.erase_required && board.writes.contains(5) == e.pairing_allowed)

  // what was signed, with H(cert); a vector naming other signed bytes must fail on those sent
  let proof = body(3)!, cert = proof.prefix(177), phone = testKey("phone", v.phones[track.phone]!.device).publicKey
  precondition(phone.isValidSignature(proof.suffix(64), for: TenantCertAuth.proofInput(track.signed_challenge?.bytes ?? body(2)!, track.signed_cert?.bytes ?? cert)))
  precondition(phone.isValidSignature(proof.suffix(64), for: TenantCertAuth.proofInput(body(2)!, cert))
    == (track.signed_challenge == nil && track.signed_cert == nil))
  if let secure = body(5) {
    precondition(phone.isValidSignature(secure, for: TenantCertAuth.secureInput(body(2)!, track.signed_ready?.bytes ?? body(4)!, cert)))
    precondition(phone.isValidSignature(secure, for: TenantCertAuth.secureInput(body(2)!, body(4)!, cert)) == (track.signed_ready == nil))
    let other = track.phone == "B1" ? v.phones["A1"]! : v.phones["B1"]!  // the same signature under another certificate
    precondition(!phone.isValidSignature(secure, for: TenantCertAuth.secureInput(body(2)!, body(4)!, other.cert.bytes)))
  }

  var incoming = track.messages.filter { ![1, 3, 5].contains($0.type) }.flatMap { $0.frames.map(\.bytes) }, sent = [Int: Data](), asked = 0
  let me = try identity(track.phone)
  do {
    let outcome = try TenantCertAuth.exchange(me, clock: { 0 }, enter: { precondition($0 == track.state) }, erase: { _ in asked += 1 },
      send: { type, frame, _ in
        let at = sent[type]?.count ?? 0
        precondition(frame.count <= 20 && frame.prefix(6) == track.messages.first { $0.type == type }!.frames[at / 14].bytes.prefix(6))
        sent[type, default: Data()].append(frame.dropFirst(6))
      }, receive: { _ in incoming.removeFirst() })
    precondition(e.status == 0 && outcome == e.outcome && incoming.isEmpty)
  } catch let error as TenantAuthError {
    precondition(error == .rejected(status: e.status, failed: e.failed_type!), track.name)
  }
  precondition((sent[5] != nil) == e.pairing_allowed && asked == (e.erase_required ?? 0))
  precondition(sent[1] == Data([0]) && sent[3]!.prefix(177) == me.cert.bytes)
  precondition(phone.isValidSignature(sent[3]!.suffix(64), for: TenantCertAuth.proofInput(body(2)!, me.cert.bytes)))
  if let secure = sent[5] { precondition(phone.isValidSignature(secure, for: TenantCertAuth.secureInput(body(2)!, body(4)!, me.cert.bytes))) }
}
precondition(tracks == 10 && messages == 52 && pieces == 278)

// the Keychain's place: one item per server, instance and tenant; issued once, then never asked for again
var items = [String: Data](), locked = false, posts = 0
TenantVault.read = { if locked { throw OwnershipError.denied }; return items[$0] }
TenantVault.write = { if locked { throw OwnershipError.denied }; items[$0] = $1 }
let clock: Int64 = 1_900_000_000
func server(_ root: String, _ tenant: String, _ change: [String: Any] = [:]) -> ([String: Any]) throws -> [String: Any] {
  { body in
    posts += 1
    precondition(body.count == 1)
    let phone = try body.binary("phone_pub", 32), key = testKey("root", root), cert = issue(key, tenant, phone, at: UInt64(clock))
    return ["ok": true, "protocol_version": 2, "cert_version": 1, "tenant_id": tenant, "tenant_id_hash": sha(Data(tenant.utf8)).encoded,
            "tenant_root_pub": key.publicKey.rawRepresentation.encoded, "phone_pub": phone.encoded, "issued_at": Int(clock),
            "expires_at": Int(clock) + 3_153_600_000, "cert": cert.encoded].merging(change) { $1 }
  }
}
let offline: ([String: Any]) throws -> [String: Any] = { _ in posts += 1; throw URLError(.notConnectedToInternet) }
func have(_ account: String, _ tenant: String, _ post: @escaping ([String: Any]) throws -> [String: Any]) throws -> TenantIdentity {
  try TenantVault.identity(account, tenant: tenant, now: clock, post: post)
}
refused("no certificate, no server") { _ = try have("a1", "tenant_a", offline) }
precondition(items["a1"]?.count == 32)
let firstKey = items["a1"]!
let wrongKey = testKey("phone", "other").publicKey.rawRepresentation
for change in [["ok": false], ["protocol_version": 1], ["cert_version": 2], ["tenant_id": "tenant_b"], ["tenant_id_hash": sha(Data()).encoded],
               ["tenant_root_pub": wrongKey.encoded], ["phone_pub": wrongKey.encoded], ["issued_at": Int(clock) + 1], ["expires_at": Int(clock)],
               ["cert": issue(testKey("root", "A"), "tenant_a", wrongKey, at: UInt64(clock)).encoded],
               ["cert": issue(testKey("root", "B"), "tenant_a", Data(try Curve25519.Signing.PrivateKey(rawRepresentation: firstKey).publicKey.rawRepresentation), at: UInt64(clock)).encoded],
               ["cert": "AA=="], ["cert": NSNull()]] as [[String: Any]] {
  refused("answer with \(change.keys)") { _ = try have("a1", "tenant_a", server("A", "tenant_a", change)) }
  precondition(items["a1"] == firstKey)
}
let a1 = try have("a1", "tenant_a", server("A", "tenant_a")), a2 = try have("a2", "tenant_a", server("A", "tenant_a"))
let b1 = try have("b1", "tenant_b", server("B", "tenant_b"))
precondition(a1.key.rawRepresentation == firstKey && a1.anchor == a2.anchor && a1.anchor != b1.anchor)
precondition(Set([a1, a2, b1].map { $0.cert.phone }).count == 3)
posts = 0
precondition(try! have("a1", "tenant_a", offline).cert.bytes == a1.cert.bytes)
precondition(try! TenantVault.cached("a1", tenant: "tenant_b", now: clock) == nil)
precondition(try! TenantVault.cached("a1", tenant: "tenant_a", now: clock + 3_153_600_000) == nil)
locked = true  // before the first unlock: no new key in place of the one that cannot be read
let before = items
refused("locked Keychain") { _ = try have("a1", "tenant_a", server("A", "tenant_a")) }
locked = false
precondition(items == before && posts == 0)

// whole rounds with the server out of reach, in the order of BleLink.session: nothing but AUTH before the proof holds
var subscriptions = 0
func connect(_ account: String, _ tenant: String, _ board: FakeBoard, explicit: Bool = false, erase: Bool = false,
             change: @escaping (Int, Data) -> Data = { $1 }, delay: @escaping (Int) -> Double = { _ in 0 }) throws -> Int {
  board.connect()
  let me = try have(account, tenant, offline)
  var t = 0.0, n = 0
  let outcome = try TenantCertAuth.exchange(me, clock: { t }, enter: { state in
    if state != TenantCertAuth.bound && !explicit { throw TenantAuthError.notConfirmed }
  }, erase: { _ in if !erase { throw TenantAuthError.notConfirmed } }, send: { type, frame, _ in
    t += delay(type); board.write(type, frame)
  }, receive: { limit in
    t += delay(0)
    guard let f = board.indication() else { t += limit; throw OwnershipError.denied }
    defer { n += 1 }
    return change(n, f)
  })
  subscriptions += 1
  return outcome
}
func denied(_ error: TenantAuthError, _ body: () throws -> Int) {
  do { _ = try body() } catch let e as TenantAuthError { precondition(e == error, "\(e)"); return } catch { preconditionFailure("\(error)") }
  preconditionFailure("let in")
}
posts = 0
let board = FakeBoard()
denied(.notConfirmed) { try connect("a1", "tenant_a", board) }  // a reconnection never claims
precondition(board.state == 0 && board.writes == [1])
precondition(try! connect("a1", "tenant_a", board, explicit: true) == 1)
precondition(try! connect("a1", "tenant_a", board) == 0 && connect("a2", "tenant_a", board) == 0)  // the account's second phone, straight away
precondition(board.writes == [1] + Array(repeating: 3, count: 18) + Array(repeating: 5, count: 5) && board.paired && subscriptions == 3)
for explicit in [false, true] {
  denied(.rejected(status: 8, failed: 3)) { try connect("b1", "tenant_b", board, explicit: explicit, erase: true) }
  precondition(!board.writes.contains(5) && !board.paired && !board.business && subscriptions == 3 && board.recordings == ["old"])
}
board.longPress()
precondition(try! connect("a2", "tenant_a", board, explicit: true) == 2 && board.recordings == ["old"])  // pressed by mistake: nothing lost
board.longPress()
denied(.notConfirmed) { try connect("b1", "tenant_b", board, explicit: true) }
precondition(!board.writes.contains(5) && !board.paired && board.recordings == ["old"] && board.state == 2)
precondition(try! connect("b1", "tenant_b", board, explicit: true, erase: true) == 3 && board.recordings.isEmpty)
denied(.rejected(status: 8, failed: 3)) { try connect("a1", "tenant_a", board) }
precondition(subscriptions == 5 && posts == 0)

// broken, hostile and slow recorders: pieces 0-2 are CHALLENGE, 3-5 READY, 6 RESULT
func piece(_ n: Int, _ edit: @escaping (inout Data) -> Void) -> (Int, Data) -> Data {
  { i, f in var f = f; if i == n { edit(&f) }; return f }
}
var faults = 0
for (n, edit) in [(0, { $0[0] = 1 }), (0, { $0[1] = 4 }), (0, { $0[4] = 35 }), (0, { $0[6] = 3 }), (0, { $0[6] = 0 }), (0, { $0[7] = 3 }),
                  (0, { $0.append(0) }), (1, { $0[2] = 0 }), (1, { $0[2] = 28 }), (1, { $0 = Data($0.prefix(6)) }), (1, { $0 = Data() }), (1, { $0.removeLast() }),
                  (1, { $0[5] = 1 }), (2, { $0[1] = 7 }), (3, { $0[6] = 2 }), (3, { $0[6] = 1 }), (4, { $0[0] = 1 }), (5, { $0.append(1) }),
                  (5, { $0[7] ^= 1 }), (6, { $0[6] = 1 }), (6, { $0[7] = 1 }), (6, { $0[7] = 3 })] as [(Int, (inout Data) -> Void)] {
  let owned = FakeBoard(1, anchor: FakeBoard.anchor(a1.cert.bytes))
  refused("fault in piece \(n)") { _ = try connect("a1", "tenant_a", owned, change: piece(n, edit)) }
  precondition(n > 2 || !owned.writes.contains(3))
  precondition(n > 5 || n == 5 && owned.writes.contains(5) || !owned.writes.contains(5))
  faults += 1
}
func owned() -> FakeBoard { FakeBoard(1, anchor: FakeBoard.anchor(a1.cert.bytes)) }
refused("a piece in 5 s") { _ = try connect("a1", "tenant_a", owned(), delay: { $0 == 3 ? 5 : 0 }) }
refused("a round in 60 s") { _ = try connect("a1", "tenant_a", owned(), delay: { $0 == 3 ? 3.4 : 0 }) }
refused("60 s for pairing") { var first = true; _ = try connect("a1", "tenant_a", owned(), delay: { if $0 == 5 && first { first = false; return 60 }; return 0 }) }
var dialog = true  // the pairing dialog answered after 25 s
precondition(try! connect("a1", "tenant_a", owned(), delay: { if $0 == 5 && dialog { dialog = false; return 25 }; return 0 }) == 0)
precondition(subscriptions == 6 && posts == 0)
print("CertCheck: 4 + 4 certificates, \(tracks) rounds, \(messages) messages, \(pieces) pieces; offline rounds and \(faults + 3) faults passed")
