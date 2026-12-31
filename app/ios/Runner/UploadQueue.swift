// An upload session owns both the audio directory and the state that can produce more
// pieces or finish a stream. A late callback keeps its original session after logout.
import CryptoKit
import Foundation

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
    if target != nil { try? FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true) }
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

  /// An upload-only managed session cannot read a topic, even before Flutter syncs.
  var glanceQuery: String {
    accountId == nil && prefs.bool(forKey: "glance") && prefs.bool(forKey: "glancePollTalk") ? "&glance=1" : ""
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
  @discardableResult func recoverPieces() -> Int64 {
    guard target != nil else { return 0 }
    let fm = FileManager.default
    var last: Int64 = 0
    for f in (try? fm.contentsOfDirectory(at: chunks, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
      let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
      last = max(last, m)
      if f.lastPathComponent.contains(".part.") {
        let final = f.lastPathComponent.replacingOccurrences(of: ".part.", with: ".")
        try? fm.moveItem(at: f, to: chunks.appendingPathComponent(final))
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
    let owner = target.map { Self.identity($0, accountId: id) } ?? "signed-out"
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

  // One preference per queue. Missing on upgrade means no expiry until the user chooses.
  var copyDays: Int {
    if let saved = prefs.dictionary(forKey: "copies")?["days"] as? Int { return saved }
    return prefs.object(forKey: "archive") as? Bool == false ? 0 : -1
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
