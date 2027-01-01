// Run against a temporary support directory and disposable defaults domains. No network or device.
import CryptoKit
import Foundation

let fm = FileManager.default
let suite = "upload-check-" + UUID().uuidString
let root = fm.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
let settings = UserDefaults(suiteName: suite)!
let sessions = UploadQueues(support: root, settings: settings, suite: suite)
let server = "https://audio.example.invalid"
let original = UploadTarget(server, "first")!
let refreshed = UploadTarget(server, "second")!
let alternate = UploadTarget(server + "/alternate", "first")!
let targetB = UploadTarget(server, "third")!
let tempSuites = [original, refreshed, alternate, targetB].flatMap { target in
  [nil, "person-a", "person-b", "first"].map { UploadQueues.identity(target, accountId: $0) }
}
defer {
  for suffix in Set(tempSuites + ["signed-out"]) { settings.removePersistentDomain(forName: suite + "." + suffix) }
  settings.removePersistentDomain(forName: suite)
  try? fm.removeItem(at: root)
}

do {
  let docs = root.appendingPathComponent("Documents")
  let inbox = docs.appendingPathComponent("Inbox")
  let other = docs.appendingPathComponent("Inbox-other")
  for dir in [inbox, other] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
  let copy = inbox.appendingPathComponent("clip.wav"), source = other.appendingPathComponent("clip.wav")
  for file in [copy, source] { try Data([1]).write(to: file) }
  let alias = inbox.appendingPathComponent("alias.wav")
  try fm.createSymbolicLink(at: alias, withDestinationURL: source)
  for file in [copy, source, alias] { AudioInbox.removeHandoff(file, documents: docs) }
  precondition(!fm.fileExists(atPath: copy.path))
  precondition(fm.fileExists(atPath: source.path) && fm.fileExists(atPath: alias.path))
  try fm.removeItem(at: inbox)
  try fm.createSymbolicLink(at: inbox, withDestinationURL: other)
  AudioInbox.removeHandoff(copy, documents: docs)
  precondition(fm.fileExists(atPath: source.path))
}

let oldDir = root.appendingPathComponent("chunks", isDirectory: true)
try fm.createDirectory(at: oldDir, withIntermediateDirectories: true)
let unknown = oldDir.appendingPathComponent("1700000000000.part.ogg")
try Data([1]).write(to: unknown)
let signedOut = sessions.restore()
precondition(signedOut.target == nil && signedOut.recoverPieces() == 0)
let personal = sessions.select(original, accountId: nil)
personal.prefs.set(true, forKey: "glance")
precondition(sessions.restore().glanceQuery.isEmpty)
personal.prefs.set(true, forKey: "glancePollTalk")
// Upgrade fail-closed: legacy prefs with glancePollTalk=true but missing managedAuth key stay disabled until rebound.
precondition(sessions.restore().glanceQuery.isEmpty)
personal.prefs.set(false, forKey: "managedAuth")
precondition(sessions.restore().glanceQuery == "&glance=1")
// P1-2: managedAuth=true prevents &glance=1 even when accountId is nil and glancePollTalk is stale true.
personal.prefs.set(true, forKey: "managedAuth")
precondition(sessions.restore().glanceQuery.isEmpty)
personal.prefs.set(false, forKey: "managedAuth")
precondition(sessions.restore().glanceQuery == "&glance=1")
personal.prefs.set(false, forKey: "glance")
precondition(personal.glanceQuery.isEmpty)
let moved = UploadTarget("https://new.example.invalid", original.token)!
precondition(!sessions.rememberMove(from: moved.server, to: original.server))
precondition(sessions.rememberMove(from: original.server, to: moved.server))
precondition(sessions.restore().target == original)
precondition(personal.refresh(from: sessions.select(moved, accountId: nil)))
precondition(sessions.restore().chunks == personal.chunks && personal.matches(moved))
precondition(sessions.select(refreshed, accountId: nil).chunks != personal.chunks)
let a = sessions.select(original, accountId: "person-a")
precondition(!sessions.rememberMove(from: original.server, to: moved.server))
a.prefs.set(true, forKey: "glance")
a.prefs.set(true, forKey: "glancePollTalk") // stale preference must not grant read access
precondition(sessions.restore().glanceQuery.isEmpty)
precondition(!a.legacy && a.chunks != oldDir)
precondition(a.key.count == 64 && !a.key.contains("first") && !a.key.contains("person-a"))
// New users may record before Flutter asks for settings. Another account cannot inherit the switch.
precondition(a.copyDays == 3 && a.prefs.object(forKey: "archive") == nil)
for old in [true, false] {
  a.prefs.removeObject(forKey: "copies")
  a.initializeCopies(global: old)
  precondition(a.copyDays == 3)
}
a.chooseCopies(0)
let pieceA = a.chunks.appendingPathComponent("1700000000000@mic").appendingPathExtension("ogg")
try Data([2]).write(to: pieceA)
a.prefs.set(10, forKey: "hold:mic")
a.prefs.set(11, forKey: "live:mic")
a.prefs.set(20, forKey: "end:mic")
a.prefs.set(21, forKey: "endAt")
a.prefs.set("mic", forKey: "endDevice")
a.prefs.set(["123"], forKey: "refused:mic")
precondition(a.hasBacklog && a.matches(original))
precondition(a.refresh(from: sessions.select(refreshed, accountId: "person-a")))
precondition(!a.matches(original) && a.matches(refreshed))
a.acknowledgeEnd("end:mic", at: 20, target: original)
precondition(a.timestamp("end:mic") == 20)
let restarted = sessions.restore()
precondition(restarted.chunks == a.chunks && restarted.target == refreshed && restarted.hold("mic") == 10)
precondition(restarted.verifiesManaged(server: server, accountId: "person-a"))
precondition(!restarted.verifiesManaged(server: alternate.server, accountId: "person-a"))
precondition(!restarted.verifiesManaged(server: server, accountId: "person-b"))
precondition(!restarted.verifiesManaged(server: server, accountId: nil))
precondition(!restarted.verifiesManaged(server: server, accountId: "  "))
precondition(restarted.matches(refreshed))
let b = sessions.select(targetB, accountId: "person-b")
precondition(a.copyDays == 0 && b.copyDays == 3)
precondition(!a.refresh(from: b))
a.revoke()
precondition(!a.verifiesManaged(server: server, accountId: "person-a"))
precondition(!a.matches(refreshed) && !a.refresh(from: restarted))
precondition(!b.hasBacklog && b.chunks != a.chunks && b.liveFrom("mic") == nil && b.hold("mic") == nil)
precondition(b.timestamp("end:mic") == nil && b.prefs.stringArray(forKey: "refused:mic") == nil)
precondition(a.documentFolder(root, "recordings") != b.documentFolder(root, "recordings"))
let pieceB = b.chunks.appendingPathComponent(pieceA.lastPathComponent)
try Data([3]).write(to: pieceB)
a.acknowledgeEnd("endAt", at: 21, target: refreshed)
precondition(a.timestamp("endAt") == 21 && a.prefs.string(forKey: "endDevice") == "mic")
let restored = sessions.select(original, accountId: "person-a")
precondition(restored.chunks == pieceA.deletingLastPathComponent() && restored.hasBacklog)
restored.acknowledgeEnd("endAt", at: 22, target: original)
precondition(restored.timestamp("endAt") == 21)
restored.acknowledgeEnd("endAt", at: 21, target: original)
precondition(restored.timestamp("endAt") == nil && restored.prefs.string(forKey: "endDevice") == nil)
let otherServer = sessions.select(alternate, accountId: "person-a")
precondition(!otherServer.hasBacklog && !a.refresh(from: otherServer))
let selfHosted = sessions.select(original, accountId: nil)
precondition(!selfHosted.verifiesManaged(server: server, accountId: nil))
precondition(selfHosted.chunks != a.chunks && !selfHosted.hasBacklog)
// e2e/run.sh uses this same path derivation to check only its own queue.
precondition(selfHosted.key == "518ccdca49c0da9420e13d1f1b69471d42825be32fe301baa5f4d2e43a7fefd5")
precondition(sessions.select(refreshed, accountId: "").chunks != selfHosted.chunks)
precondition(sessions.select(original, accountId: "first").chunks != selfHosted.chunks)
_ = sessions.select(nil, accountId: nil)
precondition(sessions.restore().target == nil)
precondition(fm.fileExists(atPath: unknown.path))
let bytesA = try Data(contentsOf: pieceA), bytesB = try Data(contentsOf: pieceB)
precondition(bytesA == Data([2]) && bytesB == Data([3]))

// A real upgrade can retain the queue in place and promote it to one managed id. Other
// accounts, same server or same token alone, must not be able to adopt it again.
let legacy = root.appendingPathComponent("upgrade", isDirectory: true)
let legacyDir = legacy.appendingPathComponent("chunks", isDirectory: true)
try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
try Data([4]).write(to: legacyDir.appendingPathComponent(unknown.lastPathComponent))
settings.removePersistentDomain(forName: suite)
settings.set(server, forKey: "server")
settings.set(original.token, forKey: "token")
settings.set(456, forKey: "hold:mic")
let upgrade = UploadQueues(support: legacy, settings: settings, suite: suite)
let first = upgrade.restore()
precondition(!first.verifiesManaged(server: server, accountId: "person-a"))
precondition(first.target == original && first.legacy && first.chunks == legacyDir)
precondition(first.recoverPieces() > 0 && first.hasBacklog)
precondition(!upgrade.select(alternate, accountId: "person-a").legacy)
precondition(!upgrade.select(refreshed, accountId: "person-b").legacy)
let promoted = upgrade.select(original, accountId: "person-a")
precondition(first.refresh(from: promoted) && promoted.legacy && promoted.hold("mic") == 456)
precondition(first.refresh(from: upgrade.select(refreshed, accountId: "person-a")))
precondition(upgrade.restore().legacy && upgrade.restore().target == refreshed)
precondition(!upgrade.select(original, accountId: "person-b").legacy)
precondition(!upgrade.select(original, accountId: nil).legacy)
precondition(upgrade.select(targetB, accountId: "person-a").hasBacklog)
// Only acknowledged files expire. Legacy mtimes and capture dates are not proof of an ACK.
let copies = root.appendingPathComponent("recordings")
let dateDir = copies.appendingPathComponent("2001-01-01")
try FileManager.default.createDirectory(at: dateDir, withIntermediateDirectories: true)
let acknowledged = dateDir.appendingPathComponent("1000_g0_320.ogg")
let ack = Date(timeIntervalSince1970: 1700000000)
try Data([42]).write(to: acknowledged)
try FileManager.default.setAttributes([.modificationDate: ack], ofItemAtPath: acknowledged.path)
UploadQueue.sweep(copies, days: 3, now: ack.addingTimeInterval(259199)) { true }
UploadQueue.sweep(copies, days: 3, now: ack.addingTimeInterval(259200)) { false }
precondition(FileManager.default.fileExists(atPath: acknowledged.path))
UploadQueue.sweep(copies, days: 3, now: ack.addingTimeInterval(259200)) { true }
precondition(!FileManager.default.fileExists(atPath: acknowledged.path))
precondition(FileManager.default.fileExists(atPath: pieceA.path))
settings.removeObject(forKey: "copies")
first.initializeCopies(global: true)
precondition(first.copyDays == -1 && settings.dictionary(forKey: "copies") == nil)
first.initializeCopies(global: false)
precondition(first.copyDays == 0)
first.chooseCopies(30)
precondition(first.copyDays == 30 && b.copyDays != 30)
// A crash after publishing or staging the same name cannot trap the head of the upload queue.
let source = first.chunks.appendingPathComponent("1000_g0_320.ogg")
let rejected = first.chunks.appendingPathComponent("rejected")
for byte in [UInt8(1), 2] {
  try Data([byte]).write(to: source)
  let dest = try UploadQueue.archive(source, in: copies, ack: ack)
  let content = try Data(contentsOf: dest)
  precondition(content == Data([byte]) && !fm.fileExists(atPath: source.path))
  for folder in [first.unsaved, rejected] {
    try Data([byte]).write(to: source)
    try fm.setAttributes([.modificationDate: ack], ofItemAtPath: source.path)
    try UploadQueue.isolate(source, in: folder)
    precondition(!fm.fileExists(atPath: source.path))
  }
}
for folder in [first.unsaved, rejected] {
  let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
  let contents = try files.map { try Data(contentsOf: $0) }
  precondition(Set(contents) == [Data([1]), Data([2])])
}
first.chooseCopies(-2, bookmark: Data([9]))
do {
  try first.retryCopies(days: -2, root: copies) { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
  preconditionFailure("a failed export should stay staged")
} catch CocoaError.fileWriteOutOfSpace {}
let staged = try fm.contentsOfDirectory(at: first.unsaved, includingPropertiesForKeys: nil)
precondition(staged.count == 2)
for days in [3, 30, -1, -2, 0] {
  first.chooseCopies(days, bookmark: days == -2 ? Data([9]) : nil)
  let destination = root.appendingPathComponent("retry-\(days)")
  if days != 3 { try Data([8]).write(to: first.unsaved.appendingPathComponent(source.lastPathComponent)) }
  var exported = false
  try first.retryCopies(days: days, root: destination) { _, bookmark in
    precondition(bookmark == Data([9]))
    exported = true
  }
  let remaining = try fm.contentsOfDirectory(atPath: first.unsaved.path)
  precondition(remaining.isEmpty && exported == (days == -2))
  if days == 0 || days == -2 { precondition(!fm.fileExists(atPath: destination.path)); continue }
  let dates = try fm.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
  let files = try fm.contentsOfDirectory(at: dates[0], includingPropertiesForKeys: nil)
  precondition(files.count == (days == 3 ? 2 : 1))
  if days == 3 {
    for file in files {
      let stamp = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
      precondition(stamp == ack)
    }
  }
}
precondition(fm.fileExists(atPath: pieceA.path) && fm.fileExists(atPath: pieceB.path))

// P1-2: Uploader 400 bad-audio quarantine failure branch backs off, sets archiveFailed, keeps alone and piece intact, and never triggers fallback.
do {
  let qRoot = root.appendingPathComponent("quarantine-fail", isDirectory: true)
  try fm.createDirectory(at: qRoot, withIntermediateDirectories: true)
  let badPiece = qRoot.appendingPathComponent("1700000000000.ogg")
  try Data([1, 2, 3]).write(to: badPiece)
  // Regular file at "rejected" blocks directory creation and forces UploadQueue.isolate() to throw.
  let blockedRejected = qRoot.appendingPathComponent("rejected")
  try Data("blocker".utf8).write(to: blockedRejected)
  let cuSuite = "su-uploadcheck-cu-\(UUID().uuidString)"
  let cuPrefs = UserDefaults(suiteName: cuSuite)!
  defer { cuPrefs.removePersistentDomain(forName: cuSuite) }
  CaptureUploadStore.resetSession()
  _ = CaptureUploadStore.applySnapshot(cuPrefs, raw: ["batch_max": 11, "retry_min_s": 2, "retry_max_s": 10], requestStartedAtMs: 1000)
  let snap = CaptureUploadStore.snapshot(cuPrefs)

  var fails = 0
  var failedAt: Int64 = 0
  var alone = 2
  var note: [String: Any]? = nil
  var backoffs: [TimeInterval] = []
  var firstErrorFlags: [Bool] = []
  for i in 0..<3 {
    let ok = UploadQueue.handleBadAudioQuarantine(
      batch: [badPiece],
      device: nil,
      queueDir: qRoot,
      prefs: cuPrefs,
      snapshot: snap,
      nowMs: 1000 + Int64(i * 1000),
      fails: &fails,
      failedAt: &failedAt,
      alone: &alone,
      note: &note,
      onQuarantineError: { _, first in firstErrorFlags.append(first) },
      onBackoff: { backoffs.append($0) }
    )
    precondition(!ok, "quarantine failure must return false")
  }
  precondition(fails == 3, "fails must increment across quarantine retries")
  precondition(failedAt == 1000, "failedAt must record first quarantine failure timestamp")
  precondition(firstErrorFlags == [true, false, false], "error callback marks only first failure")
  precondition(backoffs == [2, 4, 6], "backoff must run on quarantine failure, got \(backoffs)")
  precondition(note?["code"] as? String == "archiveFailed", "note must report archiveFailed rather than rejected")
  precondition(alone == 2, "alone count must remain unchanged when quarantine fails")
  precondition(fm.fileExists(atPath: badPiece.path), "piece must remain in queue after quarantine failure")
  precondition(!CaptureUploadStore.isFallback(cuPrefs), "3x quarantine I/O failures must not trigger capture_upload fallback")
  precondition(CaptureUploadStore.effective(cuPrefs).batchMax == 11, "non-default capture_upload stays active")

  // Once the blocker is gone, the exact same handler isolates the piece, sets rejected, decrements alone, and skips backoff.
  try fm.removeItem(at: blockedRejected)
  var quarantinedBytes: Int? = nil
  let recovered = UploadQueue.handleBadAudioQuarantine(
    batch: [badPiece],
    device: nil,
    queueDir: qRoot,
    prefs: cuPrefs,
    snapshot: snap,
    nowMs: 5000,
    fails: &fails,
    failedAt: &failedAt,
    alone: &alone,
    note: &note,
    onQuarantined: { quarantinedBytes = $0 },
    onBackoff: { backoffs.append($0) }
  )
  precondition(recovered, "quarantine succeeds once rejected folder can be created")
  precondition(quarantinedBytes == 3, "onQuarantined reports piece size")
  precondition(note?["code"] as? String == "rejected", "note reports rejected after successful quarantine")
  precondition(alone == 1, "alone decrements once piece is quarantined")
  precondition(backoffs.count == 3, "no extra backoff on quarantine success")
  precondition(!fm.fileExists(atPath: badPiece.path), "piece leaves queue after quarantine")
  precondition(fm.fileExists(atPath: blockedRejected.appendingPathComponent("1700000000000.ogg").path), "piece moved into rejected/")
}

// SU-1783: 401 vs 403 separation, self-hosted queueOwner in-place adoption, re-login with new token,
// cross-account isolation, secondary historical queue drain registration, stale generation rejection,
// and CryptoKit Ed25519 challenge signature verification.
do {
  precondition(UploadAnswer.of(401, nil) == .auth)
  precondition(UploadAnswer.of(403, nil) == .forbidden)
  precondition(UploadAnswer.of(404, nil) == .refused)
  precondition(UploadAnswer.of(400, Data("{\"detail\":\"could not decode\"}".utf8)) == .badAudio)

  let qoSuite = "upload-check-qo-" + UUID().uuidString
  let qoRoot = fm.temporaryDirectory.appendingPathComponent(qoSuite, isDirectory: true)
  let qoSettings = UserDefaults(suiteName: qoSuite)!
  let qoQueues = UploadQueues(support: qoRoot, settings: qoSettings, suite: qoSuite)
  defer {
    qoSettings.removePersistentDomain(forName: qoSuite)
    try? fm.removeItem(at: qoRoot)
  }

  // 1. Flat legacy queue adopted in-place with queueOwner (without touching accountId or managedAuth).
  let flatChunks = qoRoot.appendingPathComponent("chunks", isDirectory: true)
  try fm.createDirectory(at: flatChunks, withIntermediateDirectories: true)
  let flatFile = flatChunks.appendingPathComponent("1700000010000.ogg")
  try Data([9, 8, 7]).write(to: flatFile)
  let lan1 = UploadTarget("http://lan-a.example.invalid:8770", "tok-1")!
  qoSettings.set(lan1.server, forKey: "server")
  qoSettings.set(lan1.token, forKey: "token")
  let restoredFlat = qoQueues.restore()
  precondition(restoredFlat.legacy && restoredFlat.chunks == flatChunks)

  let adopted = qoQueues.select(lan1, accountId: nil, queueOwner: "qo_alice", instanceId: "inst_home", serverId: "srv_home")
  let genBefore = restoredFlat.generation
  precondition(restoredFlat.refresh(from: adopted))
  precondition(restoredFlat.generation == genBefore + 1)
  precondition(restoredFlat.legacy && restoredFlat.accountId == nil && restoredFlat.queueOwnerKey != nil)
  precondition(fm.fileExists(atPath: flatFile.path))

  // Stale generation check: previous generation MUST fail matches(_:generation:).
  precondition(!restoredFlat.matches(lan1, generation: genBefore))
  precondition(restoredFlat.matches(lan1, generation: restoredFlat.generation))

  // 2. Re-login with NEW token for SAME (instanceId, path, queueOwner) keeps flat queue in-place & bumps generation.
  let lan1NewTok = UploadTarget("http://lan-a.example.invalid:8770", "tok-2")!
  let genBeforeRot = restoredFlat.generation
  let rotated = qoQueues.select(lan1NewTok, accountId: nil, queueOwner: "qo_alice", instanceId: "inst_home", serverId: "srv_home")
  precondition(restoredFlat.refresh(from: rotated))
  precondition(restoredFlat.generation == genBeforeRot + 1)
  precondition(restoredFlat.legacy && restoredFlat.matches(lan1NewTok, generation: restoredFlat.generation))
  precondition(!restoredFlat.matches(lan1, generation: genBeforeRot))

  // 3. Trusted address change (new LAN IP, same instanceId & queueOwner) keeps exact same queue.
  let lan2 = UploadTarget("http://lan-b.example.invalid:8770", "tok-2")!
  precondition(qoQueues.rememberMove(from: lan1NewTok.server, to: lan2.server))
  let movedQueue = qoQueues.select(lan2, accountId: nil, queueOwner: "qo_alice", instanceId: "inst_home", serverId: "srv_home")
  precondition(restoredFlat.refresh(from: movedQueue) && restoredFlat.legacy && restoredFlat.target == lan2)

  // 4. Different queueOwner (Bob) strictly isolates into separate queue; Alice's file stays untouched.
  let bobTok = UploadTarget(lan2.server, "tok-bob")!
  let bob = qoQueues.select(bobTok, accountId: nil, queueOwner: "qo_bob", instanceId: "inst_home", serverId: "srv_home")
  precondition(!bob.legacy && bob.chunks != flatChunks && !bob.hasBacklog)
  precondition(!restoredFlat.refresh(from: bob))
  precondition(fm.fileExists(atPath: flatFile.path))

  // 5. Re-login back to Alice (3rd token) reopens Alice's original flat queue with file intact.
  let aliceBack = qoQueues.select(UploadTarget(lan2.server, "tok-3")!, accountId: nil, queueOwner: "qo_alice", instanceId: "inst_home", serverId: "srv_home")
  precondition(aliceBack.legacy && aliceBack.chunks == flatChunks && aliceBack.hasBacklog)
  defer {
    qoSettings.removePersistentDomain(forName: qoSuite + "." + bob.key)
  }

  // 6. Second historical queue for same queueOwner is registered in drainQueues without overwriting primary.
  let histTok = UploadTarget(lan2.server, "tok-hist")!
  let histQueue = qoQueues.select(histTok, accountId: nil)
  precondition(!histQueue.legacy)
  let histFile = histQueue.chunks.appendingPathComponent("1700000020000.ogg")
  try Data([5, 6]).write(to: histFile)
  let merged = qoQueues.select(histTok, accountId: nil, queueOwner: "qo_alice", instanceId: "inst_home", serverId: "srv_home")
  precondition(merged.legacy)
  let drains = qoQueues.drainQueues(for: merged)
  precondition(drains.map(\.scope) == [histQueue.key])
  precondition(fm.fileExists(atPath: flatFile.path) && fm.fileExists(atPath: histFile.path))
  qoQueues.markDrainScopeFinished(histQueue.key, ownerKey: merged.queueOwnerKey)
  precondition(qoQueues.drainQueues(for: merged).isEmpty)
  defer {
    qoSettings.removePersistentDomain(forName: qoSuite + "." + histQueue.key)
  }

  // 7. Ed25519 challenge signature verification via CryptoKit.
  let priv = Curve25519.Signing.PrivateKey()
  let pubB64 = priv.publicKey.rawRepresentation.base64EncodedString()
    .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  let msg = "alldayrec-verify-ed25519-v1\nsrv-1\ninst-1\nnonce-12345678901234567890123456789012\n1798848000"
  let sig = try priv.signature(for: Data(msg.utf8))
  let sigB64 = sig.base64EncodedString()
    .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  precondition(UploadQueue.verifyServerEd25519(pubB64: pubB64, sigB64: sigB64, message: msg))
  precondition(!UploadQueue.verifyServerEd25519(pubB64: pubB64, sigB64: sigB64, message: msg + "x"))
  let otherPubB64 = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
    .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  precondition(!UploadQueue.verifyServerEd25519(pubB64: otherPubB64, sigB64: sigB64, message: msg))
  precondition(!UploadQueue.verifyServerEd25519(pubB64: pubB64, sigB64: sigB64 + "=", message: msg))

  // 8. P1-1: Same token on different server OR different queue_owner (e.g. recreated DB) MUST strictly isolate.
  let sharedTokA = UploadTarget("http://lan-b.example.invalid:8770", "tok-shared")!
  let aliceShared = qoQueues.select(sharedTokA, accountId: nil, queueOwner: "qo_alice", instanceId: "inst_home", serverId: "srv_home")
  precondition(aliceShared.legacy)

  let sharedTokOtherSrv = UploadTarget("http://lan-other.example.invalid:8770", "tok-shared")!
  let otherSrvQueue = qoQueues.select(sharedTokOtherSrv, accountId: nil, queueOwner: "qo_other_srv", instanceId: "inst_other", serverId: "srv_other")
  precondition(!otherSrvQueue.legacy && otherSrvQueue.chunks != flatChunks)
  precondition(!aliceShared.refresh(from: otherSrvQueue))
  precondition(qoQueues.drainQueues(for: otherSrvQueue).isEmpty)
  precondition(fm.fileExists(atPath: flatFile.path))

  let aliceAgain = qoQueues.select(sharedTokA, accountId: nil, queueOwner: "qo_alice", instanceId: "inst_home", serverId: "srv_home")
  precondition(aliceAgain.legacy)
  let recreatedDb = qoQueues.select(sharedTokA, accountId: nil, queueOwner: "qo_recreated", instanceId: "inst_home", serverId: "srv_home")
  precondition(!recreatedDb.legacy && recreatedDb.chunks != flatChunks)
  precondition(!aliceAgain.refresh(from: recreatedDb))
  precondition(qoQueues.drainQueues(for: recreatedDb).isEmpty)
  precondition(fm.fileExists(atPath: flatFile.path))

  // 9. P1-6: Stale markDrainScopeFinished from an inactive ownerKey MUST NOT mutate another owner's selection.
  if let aliceKey = aliceAgain.queueOwnerKey {
    var rawState = qoSettings.dictionary(forKey: UploadQueues.selection) as? [String: String] ?? [:]
    rawState["qoDrain:" + aliceKey] = "stale-hist"
    qoSettings.set(rawState, forKey: UploadQueues.selection)
    qoQueues.markDrainScopeFinished("stale-hist", ownerKey: aliceKey)  // recreatedDb is active, not aliceKey
    precondition(qoQueues.drainScopes(ownerKey: aliceKey, activeScope: "legacy") == ["stale-hist"])
  }

  // 10. R3: pauseForReason advances generation under sessionLock so in-flight 200/400 cannot clear or downgrade halt.
  precondition(UploadQueue.haltRank("identityChanged") > UploadQueue.haltRank("auth"))
  precondition(UploadQueue.haltRank("auth") == UploadQueue.haltRank("forbidden"))
  precondition(UploadQueue.haltRank("auth") > UploadQueue.haltRank("refused"))
  let inFlightSnap = recreatedDb.snapshot()!
  var haltedReason: String? = nil
  var haltedAt: Int64 = 0
  recreatedDb.bumpGeneration {
    haltedReason = "identityChanged"
    haltedAt = 99999
  }
  // Late 200 OK from earlier generation fails runIfCurrent and leaves identityChanged intact.
  let late200Applied = recreatedDb.runIfCurrent(inFlightSnap.target, generation: inFlightSnap.generation) {
    haltedReason = nil
    haltedAt = 0
  }
  precondition(!late200Applied && haltedReason == "identityChanged" && haltedAt == 99999)
  // Late 400 refused from earlier generation fails advanceIfCurrent and cannot downgrade identityChanged.
  let lateRefusedApplied = recreatedDb.advanceIfCurrent(inFlightSnap.target, generation: inFlightSnap.generation) {
    haltedReason = "refused"
    return true
  }
  precondition(!lateRefusedApplied && haltedReason == "identityChanged" && haltedAt == 99999)

  qoSettings.removePersistentDomain(forName: qoSuite + "." + otherSrvQueue.key)
  qoSettings.removePersistentDomain(forName: qoSuite + "." + recreatedDb.key)
}

print("uploadcheck ok")
