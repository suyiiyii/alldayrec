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
  private static var started = false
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
    if started { lock.unlock(); return }
    started = true
    userDefaults = prefs
    lock.unlock()
    let todayKey = day.key(now)
    q.async { coldStart(queue: queue, archive: archive, prefs: prefs, todayKey: todayKey) }
  }

  private static func coldStart(queue: URL, archive: URL?, prefs: UserDefaults, todayKey: String) {
    var persisted: [String: Double] = [:]
    if let d = prefs.dictionary(forKey: "glanceDeleted") {
      for (k, v) in d { if let n = v as? NSNumber { persisted[k] = n.doubleValue } }
    }
    // One-time migration from the old single-day base (glanceDayBase / glanceDayBaseS).
    if let old = prefs.string(forKey: "glanceDayBase"), old.count == 10 {
      let v = prefs.double(forKey: "glanceDayBaseS")
      if v > 0 { persisted[old, default: 0] += v }
      prefs.removeObject(forKey: "glanceDayBase")
      prefs.removeObject(forKey: "glanceDayBaseS")
    }
    lock.lock()
    ledger.restore(deleted: persisted)
    lock.unlock()
    scan(queue)
    if let archive { scan(archive.appendingPathComponent(todayKey)) }
  }

  private static func scan(_ dir: URL) {
    guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
    for f in files {
      guard let p = Store.piece(f) else { continue }
      let name = f.lastPathComponent
      lock.lock()
      let known = ledger.seenLive.contains(name) || ledger.deletedSeen.contains(name)
      let cached = ledger.durations[name]
      lock.unlock()
      if known { continue }
      guard let sec = cached ?? Store.pieceSeconds(f), sec > 0 else { continue }
      let key = day.key(p.start)
      lock.lock()
      ledger.addLive(name: name, day: key, seconds: sec)
      lock.unlock()
    }
  }

  /// A piece finished writing in the queue (or was archived): add its seconds once, keyed by the piece's start day.
  static func pieceFinished(_ f: URL) {
    let name = f.lastPathComponent
    lock.lock()
    let known = ledger.seenLive.contains(name) || ledger.deletedSeen.contains(name)
    let cached = ledger.durations[name]
    lock.unlock()
    if known { return }
    q.async {
      guard let p = Store.piece(f) else { return }
      guard let sec = cached ?? Store.pieceSeconds(f), sec > 0 else { return }
      let key = day.key(p.start)
      lock.lock()
      ledger.addLive(name: name, day: key, seconds: sec)
      lock.unlock()
    }
  }

  /// A piece about to be deleted after upload (saving off): move its seconds to that day's persisted total.
  /// The uploader removes the file right after this returns and a recorder piece's duration comes from its final
  /// Ogg page, so the piece and its seconds are read here, on the calling thread, before the async ledger update.
  static func addDeleted(_ f: URL) {
    let name = f.lastPathComponent
    guard let p = Store.piece(f) else { return }
    lock.lock()
    if ledger.deletedSeen.contains(name) { lock.unlock(); return }
    let cached = ledger.durations[name]
    lock.unlock()
    guard let sec = cached ?? Store.pieceSeconds(f), sec > 0 else { return }
    let key = day.key(p.start)
    q.async {
      lock.lock()
      if ledger.deletedSeen.contains(name) { lock.unlock(); return }
      ledger.delete(name: name, day: key, seconds: sec)
      ledger.pruneDeleted()
      let snapshot = ledger.deleted
      lock.unlock()
      userDefaults?.set(snapshot, forKey: "glanceDeleted")
    }
  }
}
