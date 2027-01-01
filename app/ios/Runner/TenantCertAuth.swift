// Long-term offline tenant certificates: docs/PROTOCOLS.md section 9 (protocol_version 2). A phone keeps one Ed25519
// key and one 177-byte certificate per server, instance and tenant in the Keychain; with them it proves itself to a
// recorder without the server. CryptoKit and Security only. Nothing here may be logged: errors carry status codes only.
import CryptoKit
import Foundation
import Security

enum OwnershipError: Error { case denied }
func requireOwnership(_ condition: Bool) throws {
  if !condition { throw OwnershipError.denied }
}

// Strict JSON fields of the certificate config and answer; binary is canonical unpadded Base64url.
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

enum TenantAuthError: Error, Equatable {
  case noCertificate                       // none cached for this login, and none to be had now
  case rejected(status: Int, failed: Int)  // the recorder's ERROR
  case notConfirmed                        // taking over or erasing a recorder was not asked for, or was declined
}

/// Why a bind or a link was refused, as the code recorder_status.dart words. Only a recorder that another account
/// holds (status 8) needs its button held for 10 s; a missing certificate needs the network or a new sign-in.
func deniedCode(_ error: Error) -> String {
  switch error as? TenantAuthError {
  case .noCertificate?: return "accountUnverified"
  case .rejected(8, _)?: return "otherOwner"
  default: return "permission_denied"
  }
}

struct TenantCert {
  static let size = 177, life: UInt64 = 100 * 365 * 86400
  static func sha256(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
  let bytes: Data
  var tenantHash: Data { Data(bytes[1..<33]) }
  var root: Data { Data(bytes[33..<65]) }
  var phone: Data { Data(bytes[65..<97]) }
  var issued: UInt64 { Self.u64(bytes[97..<105]) }
  var expires: UInt64 { Self.u64(bytes[105..<113]) }
  private static func u64(_ b: Data) -> UInt64 { b.reversed().reduce(0) { $0 << 8 | UInt64($1) } }

  init(_ raw: Data, now: Int64) throws {
    bytes = Data(raw)
    try requireOwnership(bytes.count == Self.size && bytes[0] == 1)
    // A phone a little behind the server must still take a certificate issued this second.
    let now = UInt64(max(0, now)), early = now + 300
    try requireOwnership(expires > issued && expires - issued == Self.life && issued <= early && now < expires)
    try requireOwnership(Self.sound(root) && Self.sound(phone))
    try requireOwnership(Curve25519.Signing.PublicKey(rawRepresentation: root)
      .isValidSignature(Data(bytes[113...]), for: Data("LR2/CERT".utf8) + bytes[..<113]))
  }

  /// CryptoKit takes any 32 bytes as a key: refuse non-canonical encodings and the points of small order (RFC 8032
  /// section 5.1.3). A point off the curve verifies nothing.
  static func sound(_ key: Data) -> Bool {
    var y = [UInt8](key)
    guard y.count == 32 else { return false }
    y[31] &= 0x7f
    if y[31] == 0x7f && y[1..<31].allSatisfy({ $0 == 0xff }) && y[0] >= 0xec { return false }  // p - 1 and everything from p up
    if y[0] <= 1 && y[1...].allSatisfy({ $0 == 0 }) { return false }
    return !orderEight.contains(y)
  }
  private static let orderEight: [[UInt8]] = [
    [0x26, 0xe8, 0x95, 0x8f, 0xc2, 0xb2, 0x27, 0xb0, 0x45, 0xc3, 0xf4, 0x89, 0xf2, 0xef, 0x98, 0xf0,
     0xd5, 0xdf, 0xac, 0x05, 0xd3, 0xc6, 0x33, 0x39, 0xb1, 0x38, 0x02, 0x88, 0x6d, 0x53, 0xfc, 0x05],
    [0xc7, 0x17, 0x6a, 0x70, 0x3d, 0x4d, 0xd8, 0x4f, 0xba, 0x3c, 0x0b, 0x76, 0x0d, 0x10, 0x67, 0x0f,
     0x2a, 0x20, 0x53, 0xfa, 0x2c, 0x39, 0xcc, 0xc6, 0x4e, 0xc7, 0xfd, 0x77, 0x92, 0xac, 0x03, 0x7a],
  ]
}

struct TenantIdentity {
  let key: Curve25519.Signing.PrivateKey, cert: TenantCert
  /// What a recorder is bound to: the same for every phone of the tenant.
  var anchor: String {
    TenantCert.sha256(cert.tenantHash + cert.root).prefix(8).map { String(format: "%02x", $0) }.joined()
  }
}

/// One Keychain item per account (server, instance and tenant): the private key's 32 bytes, then the certificate once issued.
enum TenantVault {
  static var read: (String) throws -> Data? = keychainRead
  static var write: (String, Data) throws -> Void = keychainWrite
  private static let lock = NSLock()

  /// nil: no valid certificate yet. Throws when the Keychain cannot say, as before the first unlock after a restart.
  static func cached(_ account: String, tenant: String, now: Int64) throws -> TenantIdentity? {
    guard let item = try read(account), item.count == 32 + TenantCert.size,
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: item.prefix(32)),
          let cert = try? TenantCert(item.dropFirst(32), now: now), cert.phone == key.publicKey.rawRepresentation,
          cert.tenantHash == TenantCert.sha256(Data(tenant.utf8)) else { return nil }
    return TenantIdentity(key: key, cert: cert)
  }

  /// The cached identity, else one issued now: `post` sends the certificate request and returns its JSON.
  static func identity(_ account: String, tenant: String, now: Int64,
                       post: ([String: Any]) throws -> [String: Any]) throws -> TenantIdentity {
    lock.lock(); defer { lock.unlock() }
    if let have = try cached(account, tenant: tenant, now: now) { return have }
    let key: Curve25519.Signing.PrivateKey
    if let item = try read(account), let old = try? Curve25519.Signing.PrivateKey(rawRepresentation: item.prefix(32)) { key = old }
    else {
      key = .init()
      try write(account, key.rawRepresentation)
    }
    let phone = key.publicKey.rawRepresentation, r = try post(["phone_pub": phone.encoded])
    let cert = try TenantCert(r.binary("cert", TenantCert.size), now: now)
    try requireOwnership(r["ok"] as? Bool == true && r.number("protocol_version") == 2 && r.number("cert_version") == 1
      && r["tenant_id"] as? String == tenant && cert.tenantHash == TenantCert.sha256(Data(tenant.utf8)))
    try requireOwnership(r.binary("tenant_id_hash", 32) == cert.tenantHash && r.binary("tenant_root_pub", 32) == cert.root
      && r.binary("phone_pub", 32) == phone && cert.phone == phone)
    try requireOwnership(UInt64(exactly: r.number("issued_at")) == cert.issued && UInt64(exactly: r.number("expires_at")) == cert.expires)
    try write(account, key.rawRepresentation + cert.bytes)
    return TenantIdentity(key: key, cert: cert)
  }

  private static func query(_ account: String) -> [CFString: Any] {
    [kSecClass: kSecClassGenericPassword, kSecAttrService: "alldayrec.tenant-certificate", kSecAttrAccount: account]
  }
  private static func keychainRead(_ account: String) throws -> Data? {
    var found: CFTypeRef?
    let status = SecItemCopyMatching(query(account).merging([kSecReturnData: true]) { a, _ in a } as CFDictionary, &found)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = found as? Data else { throw OwnershipError.denied }
    return data
  }
  private static func keychainWrite(_ account: String, _ data: Data) throws {
    // Readable in the background once the phone was unlocked after a restart; never in a backup or on another phone.
    let value: [CFString: Any] = [kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    var status = SecItemUpdate(query(account) as CFDictionary, value as CFDictionary)
    if status == errSecItemNotFound { status = SecItemAdd(query(account).merging(value) { a, _ in a } as CFDictionary, nil) }
    try requireOwnership(status == errSecSuccess)
  }
}

enum TenantCertAuth {
  static let unbound = 0, bound = 1, rebindPending = 2
  static let round = 60.0, piece = 5.0
  static let eraseWait = 120.0  // RESULT comes after the whole storage is erased; a lost one shows as outcome 0 on the next connection
  private static let sizes = [0, 1, 34, 241, 33, 64, 2, 2]

  private static func header(_ type: Int, _ offset: Int) -> Data {
    Data([2, UInt8(type), UInt8(offset & 255), UInt8(offset >> 8), UInt8(sizes[type] & 255), UInt8(sizes[type] >> 8)])
  }
  static func frames(_ type: Int, _ body: Data) throws -> [Data] {
    try requireOwnership((1...7).contains(type) && body.count == sizes[type])
    return stride(from: 0, to: body.count, by: 14).map { header(type, $0) + body.dropFirst($0).prefix(14) }
  }
  static func proofInput(_ challenge: Data, _ cert: Data) -> Data {
    Data("LR2/PROOF".utf8) + challenge + TenantCert.sha256(cert)
  }
  static func secureInput(_ challenge: Data, _ ready: Data, _ cert: Data) -> Data {
    Data("LR2/SEC".utf8) + challenge + ready + TenantCert.sha256(cert)
  }

  /// One whole round on the link worker; the outcome (section 9.D). Any throw ends the connection: nothing is retried,
  /// no older protocol tried. `send` gets the message type: 5 goes to AUTH_SECURE, the others to AUTH. `enter` is told
  /// the recorder's state before the certificate goes out, `erase` asks the person (within the seconds given).
  static func exchange(_ me: TenantIdentity, clock: () -> Double, enter: (Int) throws -> Void,
                       erase: (Double) throws -> Void, send: (Int, Data, Double) throws -> Void,
                       receive: (Double) throws -> Data) throws -> Int {
    let end = clock() + round
    func timed<T>(_ limit: Double, _ step: (Double) throws -> T) throws -> T {
      let t0 = clock()
      try requireOwnership(limit > 0)
      let value = try step(limit)
      try requireOwnership(clock() - t0 < limit)
      return value
    }
    func write(_ type: Int, _ body: Data) throws {
      for (i, frame) in try frames(type, body).enumerated() {
        // The first secure piece waits for iOS's pairing dialog, which a person answers: the whole round's time.
        let limit = type == 5 && i == 0 ? end - clock() : min(piece, end - clock())
        try timed(limit) { try send(type, frame, $0) }
      }
    }
    func read(_ type: Int, _ wait: Double? = nil) throws -> Data {
      var value = Data()
      while value.count < sizes[type] {
        let f = Data(try timed(wait ?? min(piece, end - clock()), receive))
        if f.count == 8 && f.prefix(6) == header(7, 0) && (1...12).contains(f[6]) && Int(f[7]) == type - 1 {
          throw TenantAuthError.rejected(status: Int(f[6]), failed: Int(f[7]))
        }
        try requireOwnership(f.count == 6 + min(14, sizes[type] - value.count) && f.prefix(6) == header(type, value.count))
        value.append(f.dropFirst(6))
      }
      return value
    }
    let cert = me.cert.bytes
    try write(1, Data([0]))
    let challenge = try read(2), state = Int(challenge[1])
    try requireOwnership(challenge[0] == 1 && state <= rebindPending)
    try enter(state)
    try write(3, cert + me.key.signature(for: proofInput(challenge, cert)))
    let ready = try read(4), wipes = ready[0] == 1
    try requireOwnership(ready[0] <= 1 && (!wipes || state == rebindPending))
    if wipes { try erase(end - clock() - 15) }  // 15 s left for pairing
    try write(5, me.key.signature(for: secureInput(challenge, ready, cert)))
    let result = try read(6, wipes ? eraseWait : piece)
    try requireOwnership(result[0] == 0 && Int(result[1]) == (state == unbound ? 1 : state == bound ? 0 : wipes ? 3 : 2))
    return Int(result[1])
  }
}
