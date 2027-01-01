// swiftc ios/Runner/RecorderAuth.swift ios/OwnershipCheck/main.swift -o <binary>; run from app/.
import Foundation
import CryptoKit

for state in ["unknown", "owned_by_other", "unowned", "future"] {
  precondition(!RecorderAccess.canUse(state, use: true, shared: true))
}
precondition(RecorderAccess.canUse("owned_by_me", use: true, shared: false))
precondition(!RecorderAccess.canUse("owned_by_me", use: false, shared: true))
precondition(!RecorderAccess.canUse("shared_with_me", use: true, shared: false))
precondition(RecorderAccess.canUse("shared_with_me", use: true, shared: true))
precondition(!RecorderAccess.canClear(bean: true, owner: true, manage: true))
precondition(!RecorderAccess.canClear(bean: false, owner: false, manage: true))
precondition(RecorderAccess.canClear(bean: false, owner: true, manage: true))

struct Samples: Decodable {
  let phone, issuer, board: String
  let rounds: [Round]
  struct Round: Decodable {
    let action: String, epoch: Int
    let hello, challenge, grant, ready, prove, result: String
  }
}
extension String {
  var bytes: Data {
    Data(stride(from: 0, to: count, by: 2).map { UInt8(dropFirst($0).prefix(2), radix: 16)! })
  }
}
let samples = try JSONDecoder().decode(Samples.self, from: Data(contentsOf:
    URL(fileURLWithPath: "android/app/src/test/resources/ownership.json")))
let phone = try Curve25519.Signing.PrivateKey(rawRepresentation: samples.phone.bytes)
let device = RecorderAuth.hash(samples.board.bytes)
for r in samples.rounds {
  for fault in ["none", "offset", "version", "length", "device", "epoch", "signature", "issuer", "expired",
                "pieceTimeout", "powerLoss", "lostReceipt", "badReceipt", "badGrant", "hash", "error"] {
    var proof = Data()
    var incoming = [Data](), expected = [Data](), left = 300.0, clears = 0
    for (type, hex) in [r.hello, r.challenge, r.grant, r.ready, r.prove, r.result].enumerated() {
      var bytes = hex.bytes
      if (type == 1 && fault == "signature") || (type == 5 && fault == "badReceipt") { bytes[bytes.count - 1] ^= 1 }
      if type == 3 && fault == "hash" { bytes[0] ^= 1 }
      if type == 5 && fault == "lostReceipt" { continue }
      let frames = try RecorderAuth.frames(type + 1, bytes)
      if type % 2 == 0 { expected += frames } else { incoming += frames }
    }
    if fault == "version" { incoming[0][0] = 2 }
    if fault == "offset" { incoming[1][2] = 0 }
    if fault == "length" { incoming[0].append(0) }
    if fault == "error" { incoming[0] = Data([1, 7, 0, 0, 2, 0, 8, 1]) }
    do {
      let result = try RecorderAuth.exchange(action: r.action, request: r.hello.bytes[1..<17],
        device: fault == "device" ? samples.board.bytes : device, epoch: r.epoch + (fault == "epoch" ? 1 : 0),
        issuer: fault == "issuer" ? samples.board.bytes : samples.issuer.bytes, left: { left },
        send: { type, frame, _ in
          if type == 0 { precondition(expected.isEmpty && frame == Data([5, 1])); clears += 1 }
          else {
            let reference = expected.removeFirst()
            precondition(frame.count <= 20 && frame.count == reference.count)
            if type == 5 {
              precondition(frame.prefix(6) == reference.prefix(6))
              proof.append(frame.dropFirst(6))
              if proof.count == 64 {
                let message = Data("LR1/P".utf8) + r.ready.bytes
                precondition(phone.publicKey.isValidSignature(proof, for: message))
                precondition(phone.publicKey.isValidSignature(r.prove.bytes, for: message))
              }
            } else { precondition(frame == reference) }
          }
          if fault == "pieceTimeout" { left -= 5 }
          if type == 5 && fault == "powerLoss" { throw OwnershipError.denied }
        }, receive: { _ in
          guard !incoming.isEmpty else { throw OwnershipError.denied }
          return incoming.removeFirst()
        }, grant: { _, _ in
          if fault == "expired" { left = 0 }
          var grant = r.grant.bytes
          if fault == "badGrant" { grant[150] ^= 1 }
          return (grant, samples.board.bytes)
        }, phone: phone)
      precondition(fault == "none" && result == r.result.bytes && expected.isEmpty && incoming.isEmpty)
      precondition(clears == (r.action == "board_clear" ? 1 : 0))
    } catch { precondition(fault != "none", r.action) }
    precondition(clears <= 1)
  }
}
print("OwnershipCheck: \(samples.rounds.count) rounds, 15 fault cases each passed")
