// A recorder with tenant certificates as docs/PROTOCOLS.md section 9 has it, in memory: what the phone writes, what
// comes back, and what pairing, erasing and recordings come to.
import CryptoKit
import Foundation

final class FakeBoard {
  var state: Int, anchor: Data?, recordings = ["old"]
  var challengeNonce: Data?, linkNonce: Data?  // given: a shared vector's
  var paired = false, business = false, wiped = false
  private(set) var writes = [Int]()  // the type of every piece written; 5 went to AUTH_SECURE
  private(set) var wire = [Data]()
  private(set) var erases: Bool?
  private var out = [Data](), buffer = Data(), expecting = 1, challenge = Data(), ready = Data()
  private var cert: Data?
  private static let sizes = [0, 1, 34, 241, 33, 64, 2, 2]

  init(_ state: Int = 0, anchor: Data? = nil) { self.state = state; self.anchor = anchor }
  static func anchor(_ cert: Data) -> Data { Data(cert[1..<65]) }

  func connect() { writes = []; wire = []; out = []; buffer = Data(); expecting = 1; cert = nil; erases = nil; paired = false; business = false }
  func longPress() { connect(); if anchor != nil { state = 2 } }
  func indication() -> Data? { out.isEmpty ? nil : out.removeFirst() }

  private func say(_ type: Int, _ body: Data) {
    for at in stride(from: 0, to: body.count, by: 14) {
      let f = Data([2, UInt8(type), UInt8(at), 0, UInt8(body.count), 0]) + body.dropFirst(at).prefix(14)
      out.append(f); wire.append(f)
    }
  }
  private func refuse(_ status: Int, _ type: Int) { expecting = 0; buffer = Data(); paired = false; say(7, Data([UInt8(status), UInt8(type)])) }
  private func signed(_ key: Data, _ signature: Data, _ message: Data) -> Bool {
    (try? Curve25519.Signing.PublicKey(rawRepresentation: key))?.isValidSignature(signature, for: message) == true
  }
  private static func nonce() -> Data { Data((0..<32).map { _ in UInt8.random(in: 0...255) }) }

  func write(_ type: Int, _ frame: Data) {
    writes.append(type)
    guard expecting != 0 else { return }
    let size = Self.sizes[expecting], f = [UInt8](frame)
    guard type == expecting, f.count == 6 + min(14, size - buffer.count), f[0] == 2, Int(f[1]) == type,
          Int(f[2]) + 256 * Int(f[3]) == buffer.count, Int(f[4]) + 256 * Int(f[5]) == size else { return refuse(2, max(1, expecting)) }
    if type == 5 { paired = true }  // the encrypted write makes the phone pair
    buffer.append(Data(f[6...]))
    guard buffer.count == size else { return }
    let body = buffer
    buffer = Data()
    switch type {
    case 1:
      challenge = Data([1, UInt8(state)]) + (challengeNonce ?? Self.nonce())
      expecting = 3
      say(2, challenge)
    case 3:
      let c = Data(body.prefix(177)), proof = Data(body.suffix(64))
      guard c[0] == 1, signed(Data(c[33..<65]), Data(c.suffix(64)), Data("LR2/CERT".utf8) + c.prefix(113)),
            signed(Data(c[65..<97]), proof, Data("LR2/PROOF".utf8) + challenge + Data(SHA256.hash(data: c))) else { return refuse(5, 3) }
      let same = anchor == Self.anchor(c)
      if state == 1 && !same { return refuse(8, 3) }
      cert = c; erases = state == 2 && !same
      ready = Data([erases! ? 1 : 0]) + (linkNonce ?? Self.nonce())
      expecting = 5
      say(4, ready)
    default:
      let c = cert!
      guard signed(Data(c[65..<97]), body, Data("LR2/SEC".utf8) + challenge + ready + Data(SHA256.hash(data: c))) else { return refuse(5, 5) }
      let outcome = state == 0 ? 1 : state == 1 ? 0 : erases! ? 3 : 2
      if erases! { recordings = []; wiped = true }
      anchor = Self.anchor(c); state = 1; expecting = 0; business = true
      say(6, Data([0, UInt8(outcome)]))
    }
  }
}

extension String {
  var bytes: Data {
    let c = Array(utf8)
    return Data(stride(from: 0, to: c.count, by: 2).map { UInt8(String(decoding: c[$0..<$0 + 2], as: UTF8.self), radix: 16)! })
  }
}
/// The shared vectors' test keys (section 9.E); never real ones.
func testKey(_ kind: String, _ name: String) -> Curve25519.Signing.PrivateKey {
  try! .init(rawRepresentation: Data(SHA256.hash(data: Data("LR2/test/\(kind)/\(name)".utf8))))
}
/// A server's certificate for this phone key.
func issue(_ root: Curve25519.Signing.PrivateKey, _ tenant: String, _ phone: Data, at: UInt64) -> Data {
  func le(_ n: UInt64) -> Data { withUnsafeBytes(of: n.littleEndian) { Data($0) } }
  let head = Data([1]) + Data(SHA256.hash(data: Data(tenant.utf8))) + root.publicKey.rawRepresentation + phone + le(at) + le(at + 3_153_600_000)
  return try! head + root.signature(for: Data("LR2/CERT".utf8) + head)
}
