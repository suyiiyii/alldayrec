import Foundation
import CryptoKit

enum OwnershipError: Error { case denied, uncertain }
func requireOwnership(_ condition: Bool) throws {
  if !condition { throw OwnershipError.denied }
}

// Strict JSON fields of the ownership and certificate answers; binary is canonical unpadded Base64url.
extension Data {
  var encoded: String {
    base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}
extension Dictionary where Key == String, Value == Any {
  func id(_ key: String) throws -> String {
    guard let s = self[key] as? String, (1...64).contains(s.utf8.count),
          s.range(of: "[^A-Za-z0-9_-]", options: .regularExpression) == nil else { throw OwnershipError.denied }
    return s
  }
  func number(_ k: String) throws -> Int {
    guard let n = self[k] as? NSNumber, ["q", "i", "s"].contains(String(cString: n.objCType)),
          let value = self[k] as? Int else { throw OwnershipError.denied }
    return value
  }
  func binary(_ k: String, _ size: Int) throws -> Data {
    guard let s = self[k] as? String,
          let b = Data(base64Encoded: s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                        + String(repeating: "=", count: (3 - size % 3) % 3)), b.count == size, b.encoded == s
    else { throw OwnershipError.denied }
    return b
  }
}

enum RecorderAccess {
  static func canUse(_ state: String, use: Bool, shared: Bool) -> Bool {
    use && (state == "owned_by_me" || state == "shared_with_me" && shared)
  }
  static func canClear(bean: Bool, owner: Bool, manage: Bool) -> Bool {
    !bean && owner && manage
  }
}

enum RecorderAuth {
  static let actions = ["", "connect", "repair", "renew", "claim", "board_clear", "release"]
  private static let sizes = [0, 49, 133, 151, 64, 64, 117, 2]
  static func hash(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
  private static func le(_ n: Int, _ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) })
  }
  private static func header(_ type: Int, _ offset: Int) -> Data {
    Data([1, UInt8(type)]) + le(offset, 2) + le(sizes[type], 2)
  }
  static func frames(_ type: Int, _ value: Data) throws -> [Data] {
    try requireOwnership((1...7).contains(type) && value.count == sizes[type])
    return stride(from: 0, to: value.count, by: 14).map { header(type, $0) + value.dropFirst($0).prefix(14) }
  }

  // Runs only on the link worker. A failed exchange drops the entire partial buffer and ephemeral key.
  static func exchange(action: String, request: Data, device: Data, epoch: Int, issuer: Data,
                       left: () -> TimeInterval, send: (Int, Data, TimeInterval) throws -> Void,
                       receive: (TimeInterval) throws -> Data, grant: (Data, Data) throws -> (Data, Data),
                       phone: Curve25519.Signing.PrivateKey = .init()) throws -> Data {
    guard let code = actions.firstIndex(of: action), code > 0, request.count == 16, device.count == 32,
          (0...0xffffffff).contains(epoch) else { throw OwnershipError.denied }
    let start = left()
    func budget() throws -> TimeInterval {
      let t = min(5, left(), left() - start + 60)
      try requireOwnership(t > 0)
      return t
    }
    func write(_ type: Int, _ body: Data) throws {
      for frame in try frames(type, body) {
        let before = left(), limit = try budget()
        try send(type, frame, limit)
        try requireOwnership(before - left() < limit)
      }
    }
    func read(_ type: Int) throws -> Data {
      var value = Data()
      while value.count < sizes[type] {
        let before = left(), limit = try budget(), f = try receive(limit)
        try requireOwnership(before - left() < limit && f.count == 6 + min(14, sizes[type] - value.count)
                             && f.prefix(6) == header(type, value.count))
        value.append(f.dropFirst(6))
      }
      return value
    }
    let prefix = Data([UInt8(code)]) + request, hello = prefix + phone.publicKey.rawRepresentation
    try write(1, hello)
    let challenge = try read(2), target = device + le(epoch, 4)
    try requireOwnership(challenge[0] == (code == 4 ? 1 : 3) && challenge[1..<37] == target)
    let (ticket, board) = try grant(hello, challenge)
    _ = try budget()
    try requireOwnership(hash(board) == device && ticket.count == 151)
    let verifier = try Curve25519.Signing.PublicKey(rawRepresentation: board)
    let signer = try Curve25519.Signing.PublicKey(rawRepresentation: issuer)
    try requireOwnership(verifier.isValidSignature(challenge.suffix(64), for: Data("LR1/C".utf8) + hello + challenge.prefix(69)))
    try requireOwnership(ticket.prefix(85) == prefix + target + hash(hello + challenge))
    try requireOwnership((1...299).contains(Int(ticket[85]) + 256 * Int(ticket[86])))
    try requireOwnership(signer.isValidSignature(ticket.suffix(64), for: Data("LR1/G".utf8) + ticket.prefix(87)))
    try write(3, ticket)
    let ready = try read(4), digest = hash(ticket)
    try requireOwnership(ready.prefix(32) == digest)
    try write(5, phone.signature(for: Data("LR1/P".utf8) + ready))
    if code == 5 { try send(0, Data([5, 1]), budget()) }
    let result = try read(6), after = epoch + ([4, 6].contains(code) ? 1 : 0)
    let expected = Data([0]) + request + le(after, 4) + digest
    try requireOwnership(after <= 0xffffffff && result.prefix(53) == expected)
    try requireOwnership(verifier.isValidSignature(result.suffix(64), for: Data("LR1/R".utf8) + expected))
    _ = try budget()
    return result
  }
}
