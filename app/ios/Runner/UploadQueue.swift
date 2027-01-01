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
  @Shared private(set) var target: UploadTarget?
  @Shared private(set) var accountId: String?
  private var owner: String

  fileprivate init(key: String, owner: String, accountId: String?, target: UploadTarget?,
                   root: URL, legacy: Bool, prefs: UserDefaults) {
    self.key = key
    self.owner = owner
    self.legacy = legacy
    self.support = root
    self.prefs = prefs
    self.chunks = root.appendingPathComponent("chunks", isDirectory: true)
    self.target = target
    self.accountId = accountId
    if target != nil {
      try? FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true)
      // Resolve the policy before a background resume or an upload can create the first archive.
      initializeCopies(global: legacy ? UserDefaults.standard.object(forKey: "flutter.archive") as? Bool : nil)
    }
  }

  /// The same managed principal can renew credentials without interrupting capture.
  /// An existing legacy queue may acquire its first managed id only on an exact credential match.
  func refresh(from next: UploadQueue) -> Bool {
    guard key == next.key, let nextTarget = next.target, let previous = target,
          owner == next.owner || (legacy && previous == nextTarget) else { return false }
    owner = next.owner
    accountId = next.accountId
    target = nextTarget
    return true
  }

  func revoke() { target = nil }
  func matches(_ snapshot: UploadTarget) -> Bool { target == snapshot }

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
  func acknowledgeEnd(_ key: String, at: Int64, target sent: UploadTarget) {
    guard matches(sent), timestamp(key) == at else { return }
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

  // Distinguish a token that happens to equal a user id. Server paths are significant.
  static func identity(_ target: UploadTarget, accountId: String?) -> String {
    let kind = accountId == nil ? "token" : "account"
    let data = Data((target.server + "\0" + kind + "\0" + (accountId ?? target.token)).utf8)
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  func restore() -> UploadQueue {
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

  // After proof, associate the destination digest with the existing directory.
  // Keep the old selection live until Flutter commits its address and rebinds.
  func rememberMove(from: String?, to: String?) -> Bool {
    guard var state = settings.dictionary(forKey: Self.selection) as? [String: String],
          state["accountId"] == nil, state["server"] == from,
          let old = UploadTarget(from, state["token"]), let next = UploadTarget(to, state["token"]) else { return false }
    let owner = Self.identity(old, accountId: nil)
    state["move:" + Self.identity(next, accountId: nil)] = state["move:" + owner] ?? owner
    settings.set(state, forKey: Self.selection)
    return true
  }

  func select(_ target: UploadTarget?, accountId: String?) -> UploadQueue {
    var state = settings.dictionary(forKey: Self.selection) as? [String: String] ?? [:]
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
    settings.set(state, forKey: Self.selection)
    return open(state)
  }

  private func folder(_ key: String) -> URL {
    support.appendingPathComponent("upload-queues", isDirectory: true).appendingPathComponent(key, isDirectory: true)
  }

  private func open(_ saved: [String: String]) -> UploadQueue {
    let target = UploadTarget(saved["server"], saved["token"]), id = saved["accountId"]
    let digest = target.map { Self.identity($0, accountId: id) } ?? "signed-out"
    let owner = id == nil ? (saved["move:" + digest] ?? digest) : digest
    let legacy = target != nil && owner == saved["legacyOwner"]
    let key = legacy ? "legacy" : owner
    return UploadQueue(key: key, owner: owner, accountId: id, target: target, root: legacy ? support : folder(key),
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
