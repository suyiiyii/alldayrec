// An upload session owns both the audio directory and the state that can produce more
// pieces or finish a stream. A late callback keeps its original session after logout.
import CryptoKit
import Foundation

/// After a successful copy, remove only the system handoff in our own
/// Documents/Inbox. Neither a sibling with the same prefix nor a link qualifies.
enum AudioInbox {
  static func removeHandoff(_ url: URL, documents: URL) {
    let inbox = documents.resolvingSymlinksInPath().appendingPathComponent("Inbox", isDirectory: true)
    guard url.isFileURL,
          url.deletingLastPathComponent().resolvingSymlinksInPath().path == inbox.path,
          url.resolvingSymlinksInPath().path == inbox.appendingPathComponent(url.lastPathComponent).path,
          (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return }
    try? FileManager.default.removeItem(at: url)
  }
}

final class UploadQueue {
  let key: String
  let support: URL
  let prefs: UserDefaults
  let chunks: URL
  let legacy: Bool
  private let sessionLock = NSRecursiveLock()
  private var _target: UploadTarget?
  private var _accountId: String?
  private var _queueOwnerKey: String?
  private var _generation: UInt64 = 0
  private var owner: String

  var target: UploadTarget? { sessionLock.withLock { _target } }
  var accountId: String? { sessionLock.withLock { _accountId } }
  var queueOwnerKey: String? { sessionLock.withLock { _queueOwnerKey } }
  var generation: UInt64 { sessionLock.withLock { _generation } }

  fileprivate init(key: String, owner: String, accountId: String?, queueOwnerKey: String?, target: UploadTarget?,
                   root: URL, legacy: Bool, prefs: UserDefaults) {
    self.key = key
    self.owner = owner
    self.legacy = legacy
    self.support = root
    self.prefs = prefs
    self.chunks = root.appendingPathComponent("chunks", isDirectory: true)
    self._target = target
    self._accountId = accountId
    self._queueOwnerKey = queueOwnerKey
    if target != nil {
      try? FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true)
      // Resolve the policy before a background resume or an upload can create the first archive.
      initializeCopies(global: legacy ? UserDefaults.standard.object(forKey: "flutter.archive") as? Bool : nil)
    }
  }

  /// Atomically reads the active target and session generation so a concurrent switch cannot tear them.
  func snapshot() -> (target: UploadTarget, generation: UInt64)? {
    sessionLock.withLock {
      guard let t = _target else { return nil }
      return (t, _generation)
    }
  }

  /// Executes `body` only while `expected` and `expectedGen` remain the live session under `sessionLock`.
  /// Prevents late responses from an older session from overwriting state in a newer session.
  @discardableResult
  func withSessionLock<T>(_ expected: UploadTarget, generation expectedGen: UInt64?, _ body: () -> T) -> T? {
    sessionLock.withLock {
      guard _target == expected else { return nil }
      if let expectedGen, _generation != expectedGen { return nil }
      return body()
    }
  }

  /// Void specialization returning `Bool` to avoid generic inference ambiguity with multi-statement closures.
  @discardableResult
  func runIfCurrent(_ expected: UploadTarget, generation expectedGen: UInt64?, _ body: () -> Void) -> Bool {
    sessionLock.withLock {
      guard _target == expected else { return false }
      if let expectedGen, _generation != expectedGen { return false }
      body()
      return true
    }
  }

  /// Priority ranking for upload halt reasons so a weaker late refusal never downgrades a stronger pause.
  static func haltRank(_ reason: String?) -> Int {
    switch reason {
    case "identityChanged": return 3
    case "auth", "forbidden": return 2
    case "refused": return 1
    default: return 0
    }
  }

  /// Atomically advances `_generation` under `sessionLock` and executes `body` so any in-flight request
  /// started earlier immediately fails `matches` / `runIfCurrent` and cannot overwrite halt state.
  func bumpGeneration(_ body: () -> Void = {}) {
    sessionLock.withLock {
      _generation &+= 1
      body()
    }
  }

  /// Runs `body` only while `(expected, expectedGen)` is still live, and advances `_generation` if `body` commits.
  @discardableResult
  func advanceIfCurrent(_ expected: UploadTarget, generation expectedGen: UInt64?, _ body: () -> Bool) -> Bool {
    sessionLock.withLock {
      guard _target == expected else { return false }
      if let expectedGen, _generation != expectedGen { return false }
      guard body() else { return false }
      _generation &+= 1
      return true
    }
  }

  /// The same principal (managed accountId or self-hosted queueOwner) can renew credentials without interrupting capture.
  /// An existing legacy/token queue may acquire its first stable owner only on an exact server+token match.
  func refresh(from next: UploadQueue) -> Bool {
    sessionLock.withLock {
      guard key == next.key, let nextTarget = next.target, let previous = _target else { return false }
      let sameOwner = owner == next.owner
      let legacyAdopt = legacy && previous == nextTarget
      let selfAdopt = _accountId == nil && next.accountId == nil && (
        (_queueOwnerKey != nil && _queueOwnerKey == next.queueOwnerKey) ||
        (_queueOwnerKey == nil && previous.server == nextTarget.server && previous.token == nextTarget.token)
      )
      guard sameOwner || legacyAdopt || selfAdopt else { return false }
      owner = next.owner
      _accountId = next.accountId
      _queueOwnerKey = next.queueOwnerKey
      _target = nextTarget
      _generation &+= 1
      return true
    }
  }

  func revoke() {
    sessionLock.withLock {
      _target = nil
      _generation &+= 1
    }
  }
  func matches(_ snapshot: UploadTarget) -> Bool {
    sessionLock.withLock { _target == snapshot }
  }
  func matches(_ snapshot: UploadTarget, generation expected: UInt64) -> Bool {
    sessionLock.withLock { _target == snapshot && _generation == expected }
  }

  /// Verify an unpadded base64url Ed25519 signature over `message` using `pubB64` (CryptoKit + RFC 8032 point checks).
  static func verifyServerEd25519(pubB64: String?, sigB64: String?, message: String?) -> Bool {
    guard let pubB64, !pubB64.isEmpty, let sigB64, !sigB64.isEmpty, let message,
          let pub = decodeCanonicalBase64Url(pubB64, expectedLength: 32),
          let sig = decodeCanonicalBase64Url(sigB64, expectedLength: 64),
          isSoundEd25519PublicKey(pub) else { return false }
    guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pub) else { return false }
    return key.isValidSignature(sig, for: Data(message.utf8))
  }

  private static func decodeCanonicalBase64Url(_ text: String, expectedLength: Int) -> Data? {
    guard text.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else { return nil }
    let rem = text.count % 4
    if rem == 1 { return nil }
    let padded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
      + (rem == 0 ? "" : String(repeating: "=", count: 4 - rem))
    guard let data = Data(base64Encoded: padded), data.count == expectedLength else { return nil }
    let reencoded = data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
    return reencoded == text ? data : nil
  }

  private static func isSoundEd25519PublicKey(_ key: Data) -> Bool {
    var y = [UInt8](key)
    guard y.count == 32 else { return false }
    y[31] &= 0x7f
    if y[31] == 0x7f && y[1..<31].allSatisfy({ $0 == 0xff }) && y[0] >= 0xec { return false }
    if y[0] <= 1 && y[1...].allSatisfy({ $0 == 0 }) { return false }
    let orderEight: [[UInt8]] = [
      [0x26, 0xe8, 0x95, 0x8f, 0xc2, 0xb2, 0x27, 0xb0, 0x45, 0xc3, 0xf4, 0x89, 0xf2, 0xef, 0x98, 0xf0,
       0xd5, 0xdf, 0xac, 0x05, 0xd3, 0xc6, 0x33, 0x39, 0xb1, 0x38, 0x02, 0x88, 0x6d, 0x53, 0xfc, 0x05],
      [0xc7, 0x17, 0x6a, 0x70, 0x3d, 0x4d, 0xd8, 0x4f, 0xba, 0x3c, 0x0b, 0x76, 0x0d, 0x10, 0x67, 0x0f,
       0x2a, 0x20, 0x53, 0xfa, 0x2c, 0x39, 0xcc, 0xc6, 0x4e, 0xc7, 0xfd, 0x77, 0x92, 0xac, 0x03, 0x7a],
    ]
    return !orderEight.contains(y)
  }

  /// Offline restore has no upload credential. It can retain an existing managed
  /// session only, never create one, promote a legacy queue, or replace its token.
  func verifiesManaged(server: String?, accountId requested: String?) -> Bool {
    guard let active = target, let requested, !requested.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          let accountId, requested == accountId else { return false }
    return server == active.server
  }

  /// An upload-only managed session cannot read a topic, even before Flutter syncs or when accountId is absent.
  /// Upgrade fail-closed: legacy prefs with `glancePollTalk=true` but no `managedAuth` key stay disabled until rebound.
  var glanceQuery: String {
    accountId == nil
      && prefs.object(forKey: "managedAuth") != nil
      && !prefs.bool(forKey: "managedAuth")
      && prefs.bool(forKey: "glance")
      && prefs.bool(forKey: "glancePollTalk") ? "&glance=1" : ""
  }

  var hasBacklog: Bool {
    if timestamp("endAt") != nil || prefs.dictionaryRepresentation().keys.contains(where: { $0.hasPrefix("end:") }) {
      return true
    }
    return ((try? FileManager.default.contentsOfDirectory(at: chunks, includingPropertiesForKeys: nil)) ?? [])
      .contains { Store.piece($0) != nil }
  }

  func hold(_ tag: String) -> Int64? { timestamp("hold:\(tag)") }
  func liveFrom(_ tag: String) -> Int64? { timestamp("live:\(tag)") }
  func timestamp(_ key: String) -> Int64? { (prefs.object(forKey: key) as? NSNumber)?.int64Value }

  /// Never clear a newer stop, or another queue's stop, on a delayed reply.
  func acknowledgeEnd(_ key: String, at: Int64, target sent: UploadTarget, generation expectedGen: UInt64? = nil) {
    let ok = expectedGen.map { matches(sent, generation: $0) } ?? matches(sent)
    guard ok, timestamp(key) == at else { return }
    prefs.removeObject(forKey: key)
    if key == "endAt" { prefs.removeObject(forKey: "endDevice") }
  }

  func documentFolder(_ root: URL, _ folder: String) -> URL {
    let base = root.appendingPathComponent(folder, isDirectory: true)
    return legacy ? base : base.appendingPathComponent(key, isDirectory: true)
  }

  /// Only after selecting an owner. Old unowned files, even partials, must not be touched.
  /// Returns the latest modification timestamp of phone-mic pieces only (excluding `@<device>` hardware files)
  /// so hardware catch-up/live pieces never distort phone-mic kill-recovery end timestamps.
  @discardableResult func recoverPieces() -> Int64 {
    guard target != nil else { return 0 }
    let fm = FileManager.default
    var last: Int64 = 0
    for f in (try? fm.contentsOfDirectory(at: chunks, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
      let fileName = f.lastPathComponent
      if fileName.contains(".part.") {
        let final = fileName.replacingOccurrences(of: ".part.", with: ".")
        try? fm.moveItem(at: f, to: chunks.appendingPathComponent(final))
      }
      if !fileName.contains("@") {
        let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
        last = max(last, m)
      }
    }
    return last
  }
}

/// One dictionary is the durable selection. Separate server/token writes could restore a
/// mixed target after a kill. Only digests of historical credentials survive a switch.
struct UploadQueues {
  let support: URL
  let settings: UserDefaults
  let suite: String
  static let selection = "uploadSelectionV1"
  private static let selectionLock = NSRecursiveLock()

  private static func claimedByOtherOwner(_ state: [String: String], scope: String, qoKey: String) -> Bool {
    guard !scope.isEmpty, scope != "signed-out" else { return false }
    for (k, v) in state {
      if k.hasPrefix("qo:") && k != "qo:" + qoKey && v == scope { return true }
      if k.hasPrefix("qoDrain:") && k != "qoDrain:" + qoKey {
        if v.split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == scope }) {
          return true
        }
      }
    }
    return false
  }

  // Distinguish a token that happens to equal a user id. Server paths are significant.
  static func identity(_ target: UploadTarget, accountId: String?) -> String {
    let kind = accountId == nil ? "token" : "account"
    let data = Data((target.server + "\0" + kind + "\0" + (accountId ?? target.token)).utf8)
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  static func serverPath(_ server: String) -> String {
    var raw = server.trimmingCharacters(in: .whitespacesAndNewlines)
    while raw.hasSuffix("/") { raw.removeLast() }
    guard let scheme = raw.range(of: "://") else { return "" }
    guard let slash = raw[scheme.upperBound...].firstIndex(of: "/") else { return "" }
    return String(raw[slash...])
  }

  static func serverOrigin(_ server: String) -> String {
    var raw = server.trimmingCharacters(in: .whitespacesAndNewlines)
    while raw.hasSuffix("/") { raw.removeLast() }
    guard let scheme = raw.range(of: "://") else { return raw }
    guard let slash = raw[scheme.upperBound...].firstIndex(of: "/") else { return raw }
    return String(raw[..<slash])
  }

  /// Stable self-hosted queue owner key derived from (instanceId/serverId/origin, path, queueOwner).
  /// Strictly separate from managed accountId.
  static func selfOwnerKey(server: String, queueOwner: String?, instanceId: String?, serverId: String?) -> String? {
    guard let qo = queueOwner?.trimmingCharacters(in: .whitespacesAndNewlines), !qo.isEmpty else { return nil }
    let inst = instanceId?.trimmingCharacters(in: .whitespacesAndNewlines)
    let srv = serverId?.trimmingCharacters(in: .whitespacesAndNewlines)
    let hostId: String
    if let inst, !inst.isEmpty { hostId = "inst:" + inst }
    else if let srv, !srv.isEmpty { hostId = "srv:" + srv }
    else { hostId = "origin:" + serverOrigin(server) }
    let data = Data((hostId + "\0" + serverPath(server) + "\0queueOwner:" + qo).utf8)
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  func drainScopes(ownerKey: String?, activeScope: String) -> [String] {
    Self.selectionLock.withLock {
      guard let ownerKey, !ownerKey.isEmpty,
            let state = settings.dictionary(forKey: Self.selection) as? [String: String],
            let raw = state["qoDrain:" + ownerKey] else { return [] }
      var seen = Set<String>()
      return raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty && $0 != "signed-out" && $0 != activeScope && seen.insert($0).inserted }
    }
  }

  func drainQueues(for active: UploadQueue) -> [(scope: String, chunks: URL, prefs: UserDefaults)] {
    return drainScopes(ownerKey: active.queueOwnerKey, activeScope: active.key).map { sc in
      let isLegacy = sc == "legacy"
      let root = isLegacy ? support : folder(sc)
      let p = isLegacy ? settings : UserDefaults(suiteName: suite + "." + sc)!
      return (sc, root.appendingPathComponent("chunks", isDirectory: true), p)
    }
  }

  func markDrainScopeFinished(_ finishedScope: String, ownerKey: String?) {
    Self.selectionLock.withLock {
      guard let ownerKey, !ownerKey.isEmpty,
            var state = settings.dictionary(forKey: Self.selection) as? [String: String],
            state["qoActiveKey"] == ownerKey,
            let raw = state["qoDrain:" + ownerKey] else { return }
      let remaining = raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty && $0 != finishedScope }
      if remaining.isEmpty { state.removeValue(forKey: "qoDrain:" + ownerKey) }
      else { state["qoDrain:" + ownerKey] = remaining.joined(separator: ",") }
      settings.set(state, forKey: Self.selection)
    }
  }

  func restore() -> UploadQueue {
    Self.selectionLock.withLock {
      if let saved = settings.dictionary(forKey: Self.selection) as? [String: String] {
        return open(saved)
      }
      // Upgrades only. Never infer ownership from the *next* login when there were no
      // usable old credentials. No rename, deletion or scan of the original directory.
      var first: [String: String] = [:]
      if settings.object(forKey: Self.selection) == nil,
         let prior = UploadTarget(settings.string(forKey: "server"), settings.string(forKey: "token")) {
        let proof = Self.identity(prior, accountId: nil)
        first = ["server": prior.server, "token": prior.token, "legacyOwner": proof, "legacyProof": proof]
      }
      settings.set(first, forKey: Self.selection)
      settings.removeObject(forKey: "server")
      settings.removeObject(forKey: "token")
      return open(first)
    }
  }

  // After proof, associate the destination digest with the existing directory.
  // Keep the old selection live until Flutter commits its address and rebinds.
  func rememberMove(from: String?, to: String?) -> Bool {
    Self.selectionLock.withLock {
      guard var state = settings.dictionary(forKey: Self.selection) as? [String: String],
            state["accountId"] == nil, state["server"] == from,
            let old = UploadTarget(from, state["token"]), let next = UploadTarget(to, state["token"]) else { return false }
      let owner = Self.identity(old, accountId: nil)
      let resolved = state["qoActiveScope"] ?? state["move:" + owner] ?? owner
      state["move:" + Self.identity(next, accountId: nil)] = resolved == "legacy" ? (state["legacyOwner"] ?? owner) : resolved
      settings.set(state, forKey: Self.selection)
      return true
    }
  }

  func select(_ target: UploadTarget?, accountId: String?,
              queueOwner: String? = nil, instanceId: String? = nil, serverId: String? = nil) -> UploadQueue {
    Self.selectionLock.withLock {
      var state = settings.dictionary(forKey: Self.selection) as? [String: String] ?? [:]
      let previousTarget = UploadTarget(state["server"], state["token"])
      let previousScope = previousTarget != nil ? open(state).key : "signed-out"

      state["server"] = target?.server
      state["token"] = target?.token
      let id = accountId.flatMap { $0.isEmpty ? nil : $0 }
      state["accountId"] = target == nil ? nil : id
      if let target, let id, state["legacyProof"] == Self.identity(target, accountId: nil) {
        let owner = Self.identity(target, accountId: id)
        // If this account already has a separate queue it must never be shadowed.
        if !FileManager.default.fileExists(atPath: folder(owner).path) {
          state["legacyOwner"] = owner
          state["legacyProof"] = nil
        }
      }

      if let target, id == nil,
         let qoKey = Self.selfOwnerKey(server: target.server, queueOwner: queueOwner, instanceId: instanceId, serverId: serverId) {
        let tokenDigest = Self.identity(target, accountId: nil)
        let moveAlias = state["move:" + tokenDigest]
        let baseOwner = moveAlias ?? tokenDigest
        let baseScope = baseOwner == state["legacyOwner"] ? "legacy" : baseOwner
        // Only treat the previous scope as the same credential when BOTH server and token match
        // AND the scope has not already been claimed by another queueOwner.
        let sameValidCredential = previousTarget != nil &&
          previousTarget!.server == target.server &&
          previousTarget!.token == target.token
        let prevAdoptable = sameValidCredential && !Self.claimedByOtherOwner(state, scope: previousScope, qoKey: qoKey)
        let baseClaimedByOther = Self.claimedByOtherOwner(state, scope: baseScope, qoKey: qoKey)
        let baseExists = baseScope == "legacy" || FileManager.default.fileExists(atPath: folder(baseScope).path)

        func appendDrain(_ candidate: String, primary: String) {
          guard !candidate.isEmpty, candidate != "signed-out", candidate != primary,
                !Self.claimedByOtherOwner(state, scope: candidate, qoKey: qoKey) else { return }
          var items = (state["qoDrain:" + qoKey] ?? "")
            .split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != primary }
          if !items.contains(candidate) { items.append(candidate) }
          state["qoDrain:" + qoKey] = items.joined(separator: ",")
        }

        if let existingPrimary = state["qo:" + qoKey] {
          if prevAdoptable && previousScope != existingPrimary {
            appendDrain(previousScope, primary: existingPrimary)
          }
          if (sameValidCredential || moveAlias != nil) && !baseClaimedByOther &&
              baseScope != existingPrimary && baseExists {
            appendDrain(baseScope, primary: existingPrimary)
          }
          state["qoActiveKey"] = qoKey
          state["qoActiveScope"] = existingPrimary
        } else {
          let adopted: String
          if prevAdoptable && previousScope != "signed-out" {
            adopted = previousScope
          } else if moveAlias != nil && !baseClaimedByOther {
            adopted = baseScope
          } else if baseExists && !baseClaimedByOther {
            adopted = baseScope
          } else {
            adopted = qoKey
          }
          state["qo:" + qoKey] = adopted
          state["qoActiveKey"] = qoKey
          state["qoActiveScope"] = adopted
        }
      } else {
        state.removeValue(forKey: "qoActiveKey")
        state.removeValue(forKey: "qoActiveScope")
      }

      settings.set(state, forKey: Self.selection)
      return open(state)
    }
  }

  private func folder(_ key: String) -> URL {
    support.appendingPathComponent("upload-queues", isDirectory: true).appendingPathComponent(key, isDirectory: true)
  }

  private func open(_ saved: [String: String]) -> UploadQueue {
    let target = UploadTarget(saved["server"], saved["token"]), id = saved["accountId"]
    let digest = target.map { Self.identity($0, accountId: id) } ?? "signed-out"
    let qoKey = (target != nil && id == nil) ? saved["qoActiveKey"] : nil
    let qoScope = (target != nil && id == nil) ? saved["qoActiveScope"] : nil
    let owner: String
    let key: String
    let legacy: Bool
    if let qoKey, let qoScope, !qoKey.isEmpty, !qoScope.isEmpty {
      owner = qoKey
      key = qoScope
      legacy = qoScope == "legacy"
    } else {
      owner = id == nil ? (saved["move:" + digest] ?? digest) : digest
      legacy = target != nil && owner == saved["legacyOwner"]
      key = legacy ? "legacy" : owner
    }
    return UploadQueue(key: key, owner: owner, accountId: id, queueOwnerKey: qoKey, target: target,
                       root: legacy ? support : folder(key),
                       legacy: legacy, prefs: legacy ? settings : UserDefaults(suiteName: suite + "." + key)!)
  }
}

extension UploadQueue {
  var copies: URL {
    documentFolder(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0], "recordings")
  }
  var unsaved: URL { support.appendingPathComponent("unsaved-recordings", isDirectory: true) }

  // Only the original flat queue may inherit the old global preference.
  func initializeCopies(global: Bool?) {
    guard prefs.dictionary(forKey: "copies") == nil else { return }
    let old = (legacy ? global : nil) ?? (prefs.object(forKey: "archive") as? Bool)
    if old ?? FileManager.default.fileExists(atPath: copies.path) { return }
    chooseCopies(old == false ? 0 : 3)
  }

  // Missing means an existing owner has not chosen yet. Never expire these files.
  var copyDays: Int { prefs.dictionary(forKey: "copies")?["days"] as? Int ?? -1 }

  static func isolate(_ file: URL, in folder: URL) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    var dest = folder.appendingPathComponent(file.lastPathComponent)
    if fm.fileExists(atPath: dest.path) {
      let name = file.deletingPathExtension().lastPathComponent + "@" + UUID().uuidString
      dest = folder.appendingPathComponent(name).appendingPathExtension(file.pathExtension)
    }
    try fm.moveItem(at: file, to: dest)
  }

  /// Runs the HTTP 400 `could not decode` quarantine transition shared by `Uploader` and host checks.
  /// On local I/O failure, pieces stay queued, `alone` is untouched, `note` becomes `archiveFailed`,
  /// `fails` increments with backoff, and `capture_upload` automatic fallback is never incremented.
  @discardableResult
  static func handleBadAudioQuarantine(
    batch: [URL],
    device: String?,
    queueDir: URL,
    prefs: UserDefaults,
    snapshot: CaptureUploadStore.Snapshot,
    nowMs: Int64,
    fails: inout Int,
    failedAt: inout Int64,
    alone: inout Int,
    note: inout [String: Any]?,
    onQuarantined: ((Int) -> Void)? = nil,
    onQuarantineError: ((Error, Bool) -> Void)? = nil,
    onBackoff: ((TimeInterval) -> Void)? = nil
  ) -> Bool {
    CaptureUploadStore.onUploadNonRetryableOutcome(prefs, expectedSessionGen: snapshot.sessionGen, expectedSignature: snapshot.signature)
    let bytes = batch.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    // a bean's file with these in it stays on the bean (BeanSync.confirmed): said before they leave the queue
    if let d = device {
      let k = "refused:\(d)"
      prefs.set(Array(Set((prefs.stringArray(forKey: k) ?? []) + batch.compactMap { Store.piece($0).map { "\($0.start)" } })), forKey: k)
    }
    let rejected = queueDir.appendingPathComponent("rejected")
    do {
      for f in batch { try UploadQueue.isolate(f, in: rejected) }
      onQuarantined?(bytes)
      note = ["code": "rejected"]
      alone = max(0, alone - 1)
      return true
    } catch {
      // Local quarantine I/O error: keep piece queued, back off, never mark removed, never trigger capture_upload fallback.
      fails += 1
      let firstFailure = fails == 1
      if firstFailure { failedAt = nowMs }
      onQuarantineError?(error, firstFailure)
      note = ["code": "archiveFailed", "detail": error.localizedDescription]
      onBackoff?(CaptureUploadStore.effective(prefs).retryDelayS(fails: fails))
      return false
    }
  }

  @discardableResult static func archive(_ file: URL, in root: URL, ack: Date?) throws -> URL {
    guard let piece = Store.piece(file) else { throw CocoaError(.fileReadCorruptFile) }
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX"); fmt.dateFormat = "yyyy-MM-dd"
    let day = root.appendingPathComponent(fmt.string(from: Date(timeIntervalSince1970: Double(piece.start) / 1000)))
    let fm = FileManager.default
    try fm.createDirectory(at: day, withIntermediateDirectories: true)
    var dest = day.appendingPathComponent(file.lastPathComponent)
    if let ack {
      try fm.setAttributes([.modificationDate: ack], ofItemAtPath: file.path)
    } else {
      // Retried copies already count toward the persisted daily total. Preserve their ACK mtime.
      dest = day.appendingPathComponent(file.deletingPathExtension().lastPathComponent + "@recovered")
        .appendingPathExtension(file.pathExtension)
    }
    // Both paths are in this app's container. Replace atomically, without unlinking the prior copy first.
    if rename(file.path, dest.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return dest
  }

  func retryCopies(days: Int, root: URL, export: (URL, Data) throws -> Void) throws {
    let fm = FileManager.default
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
    for f in try fm.contentsOfDirectory(at: unsaved, includingPropertiesForKeys: Array(keys)) {
      let values = try f.resourceValues(forKeys: keys)
      guard days == copyDays, values.isRegularFile == true, values.isSymbolicLink == false,
            f.lastPathComponent.first?.isNumber == true, Store.piece(f) != nil else { throw CocoaError(.fileWriteNoPermission) }
      switch days {
      case -2:
        guard let data = prefs.dictionary(forKey: "copies")?["bookmark"] as? Data else {
          throw CocoaError(.fileWriteNoPermission)
        }
        try export(f, data)
        try fm.removeItem(at: f)
      case 0: try fm.removeItem(at: f) // explicit confirmation in Settings
      default: try Self.archive(f, in: root, ack: nil)
      }
    }
  }

  func chooseCopies(_ days: Int, bookmark: Data? = nil) {
    let since = prefs.dictionary(forKey: "copies")?["since"] as? Date ?? Date()
    var choice: [String: Any] = ["days": days, "since": since]
    if let bookmark { choice["bookmark"] = bookmark }
    prefs.set(choice, forKey: "copies")
    prefs.removeObject(forKey: "copySweep")
  }

  func maintainCopies(now: Date = Date()) {
    let days = copyDays
    guard [3, 30].contains(days),
          let since = prefs.dictionary(forKey: "copies")?["since"] as? Date,
          now.timeIntervalSince(since) >= Double(days * 86400),
          now.timeIntervalSince(prefs.object(forKey: "copySweep") as? Date ?? .distantPast) >= 3600 else { return }
    prefs.set(now, forKey: "copySweep")
    DispatchQueue.global(qos: .utility).async { [self] in
      Self.sweep(copies, days: days, now: now) { copyDays == days }
    }
  }

  static func sweep(_ root: URL, days: Int, now: Date, active: () -> Bool) {
    let fm = FileManager.default
    guard [3, 30].contains(days),
          (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
          let dates = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return }
    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
    for day in dates where day.lastPathComponent.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
      guard (try? day.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
            let files = try? fm.contentsOfDirectory(at: day, includingPropertiesForKeys: Array(keys)) else { continue }
      for f in files {
        guard active() else { return }
        guard f.lastPathComponent.first?.isNumber == true, Store.piece(f) != nil,
              let v = try? f.resourceValues(forKeys: keys), v.isRegularFile == true, v.isSymbolicLink == false,
              let ack = v.contentModificationDate, now.timeIntervalSince(ack) >= Double(days * 86400) else { continue }
        try? fm.removeItem(at: f)
      }
    }
  }
}
