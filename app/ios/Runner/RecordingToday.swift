// 今日已录: the duration of today's audio pieces. Kept Foundation-only so LiveCheck can exercise the deletion path.
import Foundation

/// 今日已录: the duration of today's audio pieces. A cold start scans the queue and today's archive once on a
/// background queue and caches every file's duration; afterwards pieces are added when they finish, when they are
/// archived and before they are deleted, so a tick only reads an O(1) in-memory per-day ledger. Deleted pieces keep
/// their seconds in persisted per-day totals (saving off); a backlog piece from yesterday never touches today's total.
enum RecordingToday {
  private static let day = GlanceDay()
  private static let lock = NSLock()
  private static let q = DispatchQueue(label: "alldayrec.today", qos: .utility)
  private static var ledger = TodayLedger()
  private static var activeQueue: URL?
  private static var userDefaults: UserDefaults?

  static func bootstrap(queue: URL, archive: URL?, prefs: UserDefaults, now: Int64) {
    ensureStarted(queue: queue, archive: archive, prefs: prefs, now: now)
  }

  static func seconds(now: Int64, queue: URL, archive: URL?, prefs: UserDefaults) -> Int {
    ensureStarted(queue: queue, archive: archive, prefs: prefs, now: now)
    let key = day.key(now)
    lock.lock()
    let s = ledger.seconds(day: key)
    lock.unlock()
    return Int(s.rounded())
  }

  /// Wait for pending ledger writes (self-checks).
  static func flush() {
    q.sync {}
  }

  private static func ensureStarted(queue: URL, archive: URL?, prefs: UserDefaults, now: Int64) {
    lock.lock()
    if activeQueue == queue { lock.unlock(); return }
    activeQueue = queue
    ledger = TodayLedger()
    userDefaults = prefs
    lock.unlock()
    let todayKey = day.key(now)
    q.async { coldStart(queue: queue, archive: archive, prefs: prefs, todayKey: todayKey) }
  }

  private static func coldStart(queue: URL, archive: URL?, prefs: UserDefaults, todayKey: String) {
    var persistedIntervals: [String: [[Int64]]] = [:]
    if let rawInt = prefs.dictionary(forKey: "glanceDeletedIntervals") {
      for (k, v) in rawInt {
        if let arr = v as? [[NSNumber]] {
          persistedIntervals[k] = arr.compactMap { $0.count >= 2 ? [$0[0].int64Value, $0[1].int64Value] : nil }
        }
      }
    }
    let hasLegacyBase = prefs.object(forKey: "glanceLegacyBase") != nil
    var persisted: [String: Double] = [:]
    if let d = prefs.dictionary(forKey: hasLegacyBase ? "glanceLegacyBase" : "glanceDeleted") {
      for (k, v) in d { if let n = v as? NSNumber { persisted[k] = n.doubleValue } }
    }
    // One-time migration from the old single-day base (glanceDayBase / glanceDayBaseS).
    if let old = prefs.string(forKey: "glanceDayBase"), old.count == 10 {
      let v = prefs.double(forKey: "glanceDayBaseS")
      if v > 0 { persisted[old, default: 0] += v }
      prefs.removeObject(forKey: "glanceDayBase")
      prefs.removeObject(forKey: "glanceDayBaseS")
    }
    if !hasLegacyBase {
      // Freeze pre-upgrade same-day seconds into glanceLegacyBase so new intervals never wipe or double-count them.
      prefs.set(persisted, forKey: "glanceLegacyBase")
    }
    lock.lock()
    guard activeQueue == queue else { lock.unlock(); return }
    ledger.restore(deletedIntervals: persistedIntervals)
    ledger.restore(deleted: persisted)
    lock.unlock()
    scan(queue, owner: queue)
    if let archive { scan(archive.appendingPathComponent(todayKey), owner: queue) }
  }

  private static func scan(_ dir: URL, owner: URL) {
    guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
    for f in files {
      // A restored temporary copy has already been counted by addDeleted when it left the queue.
      if dir != owner && f.deletingPathExtension().lastPathComponent.hasSuffix("@recovered") { continue }
      guard let p = Store.piece(f) else { continue }
      let name = f.lastPathComponent
      lock.lock()
      guard activeQueue == owner else { lock.unlock(); return }
      let known = ledger.seenLive.contains(name) || ledger.deletedSeen.contains(name)
      let cached = ledger.durations[name]
      lock.unlock()
      if known { continue }
      guard let sec = cached ?? Store.pieceSeconds(f), sec > 0 else { continue }
      lock.lock()
      guard activeQueue == owner else { lock.unlock(); return }
      ledger.addLiveSpan(name: name, startMs: p.start, seconds: sec, calendar: day)
      lock.unlock()
    }
  }

  /// A piece finished writing in the queue (or was archived): add its seconds once, keyed by the piece's start day.
  static func pieceFinished(_ f: URL, queue: URL? = nil) {
    let name = f.lastPathComponent
    let owner = queue ?? f.deletingLastPathComponent()
    lock.lock()
    guard activeQueue == owner else { lock.unlock(); return }
    let known = ledger.seenLive.contains(name) || ledger.deletedSeen.contains(name)
    let cached = ledger.durations[name]
    lock.unlock()
    if known { return }
    q.async {
      guard let p = Store.piece(f) else { return }
      guard let sec = cached ?? Store.pieceSeconds(f), sec > 0 else { return }
      lock.lock()
      guard activeQueue == owner else { lock.unlock(); return }
      ledger.addLiveSpan(name: name, startMs: p.start, seconds: sec, calendar: day)
      lock.unlock()
    }
  }

  /// A piece about to be deleted after upload (saving off): move its seconds to that day's persisted total.
  /// The uploader removes the file right after this returns and a recorder piece's duration comes from its final
  /// Ogg page, so the piece and its seconds are read here, on the calling thread, before the async ledger update.
  static func addDeleted(_ f: URL, queue: URL? = nil) {
    let name = f.lastPathComponent
    guard let p = Store.piece(f) else { return }
    lock.lock()
    guard let owner = activeQueue, queue == nil || queue == owner else { lock.unlock(); return }
    if ledger.deletedSeen.contains(name) { lock.unlock(); return }
    let cached = ledger.durations[name]
    lock.unlock()
    guard let sec = cached ?? Store.pieceSeconds(f), sec > 0 else { return }
    q.async {
      lock.lock()
      if activeQueue != owner || ledger.deletedSeen.contains(name) { lock.unlock(); return }
      ledger.deleteSpan(name: name, startMs: p.start, seconds: sec, calendar: day)
      ledger.pruneDeleted()
      let snapshot = ledger.persistedDeletedTotals()
      let intervalSnap = ledger.persistedDeletedIntervals()
      let legacySnap = ledger.persistedLegacyDeleted()
      let prefs = userDefaults
      lock.unlock()
      prefs?.set(snapshot, forKey: "glanceDeleted")
      prefs?.set(intervalSnap, forKey: "glanceDeletedIntervals")
      prefs?.set(legacySnap, forKey: "glanceLegacyBase")
    }
  }
}
