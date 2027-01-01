import Foundation
import UIKit

/// Uploads the .ogg files (.aac from the app before) in start order; a file is archived or deleted once the server has it,
/// so the directory is the offline queue. What an answer means is UploadAnswer (Store.swift): a 5xx or no answer is tried
/// again, forever; a piece the server says it cannot decode leaves the queue; any other 4xx stops the uploads with the
/// queue kept (haltedAt). Back-to-back pieces waiting together go as one request
/// (Store.batch), as on Android (each is a whole Ogg stream, so their bytes in a row decode as one): with 1 s pieces
/// one request per piece cannot keep up when a request takes over a second.
final class Uploader: Thread {
  private let owner: UploadQueue
  private let extraQueuesProvider: () -> [(scope: String, chunks: URL, prefs: UserDefaults)]
  private let onExtraDrained: (String) -> Void
  private var target: UploadTarget? { owner.target }
  @Shared var device = "phone"
  @Shared private(set) var sent = 0
  @Shared var note: [String: Any]? = nil  // a code the app words (recorder_status.dart)
  private let dir: URL
  @Shared private var fails = 0      // in a row, and since when (unix ms)
  var uploadFails: Int { fails }     // the status' uploadFails: for the lock screen's upload warning
  private var failedAt: Int64 = 0
  private var alone = 0  // pieces still to go one at a time: a batch had one the server cannot decode (this thread only)
  @Shared private var okAt: Int64 = 0  // the last upload the server took (unix ms; 0: none since the launch)
  /// When an answer no retry fixes came (UploadAnswer .auth, .forbidden, .refused; unix ms, 0: none): nothing goes up,
  /// the queue stays, until settings saved in the app or a start clear it (Recorder "account", Recorder.upload), or
  /// UploadAnswer.haltMs on, when it tries once more.
  @Shared var haltedAt: Int64 = 0
  @Shared var haltedReason: String? = nil
  @Shared private var pausedForSwitch = false
  var isPausedForSwitch: Bool { pausedForSwitch }
  private static let haltNoteCodes: Set<String> = [
    "uploadUnauthorized", "uploadForbidden", "uploadRefused", "uploadIdentityChanged",
  ]
  private static let permanentHaltReasons: Set<String> = ["auth", "forbidden", "identityChanged"]

  init(owner: UploadQueue,
       extraQueues: @escaping () -> [(scope: String, chunks: URL, prefs: UserDefaults)] = { [] },
       onExtraDrained: @escaping (String) -> Void = { _ in }) {
    self.owner = owner
    self.dir = owner.chunks
    self.extraQueuesProvider = extraQueues
    self.onExtraDrained = onExtraDrained
    super.init()
    let persistedAt = (owner.prefs.object(forKey: "haltedAt") as? NSNumber)?.int64Value ?? 0
    let persistedReason = owner.prefs.string(forKey: "haltedReason")
    if persistedAt > 0 {
      self.haltedAt = persistedAt
      self.haltedReason = persistedReason
      self.note = Self.noteForHaltedReason(persistedReason, pending: totalPendingCount())
    }
  }

  private static func noteForHaltedReason(_ reason: String?, pending: Int, detail: String? = nil) -> [String: Any]? {
    switch reason {
    case "auth": return ["code": "uploadUnauthorized", "pending": pending]
    case "forbidden": return ["code": "uploadForbidden", "pending": pending]
    case "identityChanged": return ["code": "uploadIdentityChanged", "pending": pending]
    case "refused": return ["code": "uploadRefused", "detail": detail ?? "HTTP 400"]
    default: return nil
    }
  }

  private let wake = DispatchSemaphore(value: 0)
  func wakeRetry() { wake.signal() }

  func pauseForSwitch() { pausedForSwitch = true }
  func resumeAfterSwitch() { pausedForSwitch = false; wake.signal() }

  func pauseForReason(_ reason: String, at nowMs: Int64 = Recorder.now()) {
    // Compute pending count outside sessionLock to avoid lock-order inversion with UploadQueues.selectionLock.
    let pendingCount = totalPendingCount()
    owner.bumpGeneration {
      if haltedAt > 0 && UploadQueue.haltRank(reason) < UploadQueue.haltRank(haltedReason) { return }
      haltedAt = nowMs
      haltedReason = reason
      owner.prefs.set(nowMs, forKey: "haltedAt")
      owner.prefs.set(reason, forKey: "haltedReason")
      note = Self.noteForHaltedReason(reason, pending: pendingCount)
    }
    wake.signal()
    if #available(iOS 17.0, *) { Glance.requestTick() }
  }

  func retry() {
    owner.bumpGeneration {
      haltedAt = 0
      haltedReason = nil
      pausedForSwitch = false
      owner.prefs.removeObject(forKey: "haltedAt")
      owner.prefs.removeObject(forKey: "haltedReason")
      if let c = note?["code"] as? String, Self.haltNoteCodes.contains(c) { note = nil }
    }
    wake.signal()
  }

  @discardableResult
  private func applyHalt(account: UploadTarget, generation gen: UInt64?, answer: UploadAnswer, code: Int, reportDevice: String) -> Bool {
    let reason = answer == .auth ? "auth" : (answer == .forbidden ? "forbidden" : "refused")
    // Compute pending count outside sessionLock to avoid lock-order inversion with UploadQueues.selectionLock.
    let pendingCount = totalPendingCount()
    let applied = owner.advanceIfCurrent(account, generation: gen) {
      if haltedAt > 0 && UploadQueue.haltRank(reason) < UploadQueue.haltRank(haltedReason) { return false }
      let nowMs = Recorder.now()
      haltedAt = nowMs
      haltedReason = reason
      owner.prefs.set(nowMs, forKey: "haltedAt")
      owner.prefs.set(reason, forKey: "haltedReason")
      note = Self.noteForHaltedReason(reason, pending: pendingCount, detail: "HTTP \(code)")
      return true
    }
    guard applied else { return false }
    DeviceLog.app(reportDevice, "upload_refused", "上传被拒绝（HTTP \(code)），暂停上传，\(pendingCount) 块留在手机上；重新登录或保存设置后马上再试",
                  level: "error", fields: ["code": code, "pieces": pendingCount], owner: owner.prefs)
    if #available(iOS 17.0, *) { Glance.requestTick() }
    return true
  }

  private func totalPendingCount() -> Int {
    Uploader.pending(dir) + extraQueuesProvider().reduce(0) { $0 + Uploader.pending($1.chunks) }
  }

  /// The latest upload's answer said the live page is open (slice.watched): until a minute after it, for BeanSync
  /// (BeanLink.watched()); monotonic ms that go on while the phone sleeps (systemUptime does not).
  @Shared var watchedUntil: Int64 = 0
  static func monoMs() -> Int64 { Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000) }

  static func files(_ dir: URL) -> [URL] {
    filesOrNil(dir) ?? []
  }

  /// Distinguishes an empty or absent queue directory (`[]`) from an I/O listing error (`nil`).
  static func filesOrNil(_ dir: URL) -> [URL]? {
    let fm = FileManager.default
    if !fm.fileExists(atPath: dir.path) { return [] }
    guard let listed = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return nil }
    return listed.compactMap { f in Store.piece(f).map { (f, $0.start) } }
      .sorted { $0.1 < $1.1 }.map { $0.0 }
  }

  static func pending(_ dir: URL) -> Int { files(dir).count }

  /// Since when (ms) the longest-waiting piece is in the queue: a piece is closed as it is queued. Its name is its start.
  static func oldestQueued(_ dir: URL) -> Int64? {
    files(dir).compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
      .min().map { Int64($0.timeIntervalSince1970 * 1000) }
  }

  /// A pool per pass: this thread lives until an account switch, and what Foundation autoreleases on it (the directory listed every second,
  /// each batch read) would otherwise stay for good.
  override func main() { while !isCancelled && target != nil { autoreleasepool(invoking: pass) } }

  private func pass() {
    if pausedForSwitch {
      _ = wake.wait(timeout: .now() + 0.2)
      return
    }
    guard let snapSession = owner.snapshot() else {
      if note?["code"] as? String != "connectionRequired" { note = ["code": "connectionRequired"] }
      Thread.sleep(forTimeInterval: 1)
      return
    }
    let account = snapSession.target
    let gen = snapSession.generation
    owner.runIfCurrent(account, generation: gen) {
      if note?["code"] as? String == "connectionRequired" { note = nil }
    }
    owner.maintainCopies()
    let snap = CaptureUploadStore.snapshot(owner.prefs)
    let cfg = snap.config
    if haltedAt > 0 {
      let permanent = haltedReason.map { Self.permanentHaltReasons.contains($0) } ?? false
      if permanent || UploadAnswer.waits(haltedAt: haltedAt, now: Recorder.now(), beanWifi: UploadPath.device != nil, haltMs: cfg.refusedCooldownMs) {
        _ = wake.wait(timeout: .now() + 2)
        return
      }
      owner.runIfCurrent(account, generation: gen) {
        if !(haltedReason.map { Self.permanentHaltReasons.contains($0) } ?? false) {
          haltedAt = 0
          haltedReason = nil
        }
      }
    } else if UploadPath.device != nil {
      _ = wake.wait(timeout: .now() + 2)
      return
    }
    // Cross-device live-first: any device's live pieces go ahead of any device's historical offline backlog.
    let all = Uploader.files(dir)
    let primaryQ = Store.prioritizeQueue(all, holdOf: owner.hold, liveFromOf: owner.liveFrom, nowMs: Recorder.now())
    ends(primaryQ, scopePrefs: owner.prefs, account: account, generation: gen, isPrimary: true)
    if haltedAt > 0 { return }

    var activeDir = dir
    var activePrefs = owner.prefs
    var isPrimary = true
    var q = primaryQ
    if q.isEmpty {
      for extra in extraQueuesProvider() {
        guard owner.matches(account, generation: gen), haltedAt == 0 else { return }
        // Distinguish directory listing I/O error (nil) from genuinely empty so we never drop an unreadable queue.
        guard let eq = Uploader.filesOrNil(extra.chunks) else { continue }
        ends(eq, scopePrefs: extra.prefs, account: account, generation: gen, isPrimary: false)
        if haltedAt > 0 { return }
        let stillEnds = extra.prefs.dictionaryRepresentation().keys.contains { $0.hasPrefix("end:") || $0 == "endAt" }
        if eq.isEmpty && !stillEnds {
          if owner.matches(account, generation: gen) { onExtraDrained(extra.scope) }
          continue
        }
        if !eq.isEmpty {
          activeDir = extra.chunks
          activePrefs = extra.prefs
          isPrimary = false
          q = eq
          break
        }
      }
    }
    if haltedAt > 0 { return }
    guard let f = q.first, let p = Store.piece(f) else { Thread.sleep(forTimeInterval: 1); return }
    let b = alone > 0 ? [f] : Store.batch(q, maxBatch: cfg.batchMax, batchGapMs: Int64(cfg.batchGapMs))
    // the hold with every upload while there is one: the server lets go when an upload comes without it
    let hold = isPrimary ? (p.device.flatMap(owner.hold).map { "&hold=\($0)" } ?? "") : ""
    // Read local queue files outside network failure accounting so local I/O errors never trigger capture_upload fallback.
    let body: Data
    do {
      body = try b.reduce(Data()) { $0 + (try Data(contentsOf: $1)) }
    } catch {
      guard owner.runIfCurrent(account, generation: gen, {
        note = ["code": "uploadFailed", "detail": error.localizedDescription]
      }) else { return }
      fails += 1
      if fails == 1 {
        failedAt = Recorder.now()
        DeviceLog.app(p.device ?? device, "upload_fail", "上传失败：\(error.localizedDescription)", level: "error", owner: owner.prefs)
      }
      if #available(iOS 17.0, *) { Glance.requestTick() }
      _ = wake.wait(timeout: .now() + cfg.retryDelayS(fails: fails))
      return
    }
    guard owner.matches(account, generation: gen) else { return }  // signed out or switched during queue or file I/O
    var uploadDoneOk = false
    do {
      var got: Data?
      let reqToken = CaptureUploadStore.beginRequest(startedAtMs: Recorder.now())
      let code = try post(account, generation: gen, "/api/chunks?device=\(enc(p.device ?? device))&start=\(p.start)" + (p.n == nil ? "" : "&n=\(b.reduce(0) { $0 + (Store.piece($1)?.n ?? 0) })") + hold
                          + (p.gainDb.map { String(format: "&capture_gain_db=%g", $0) } ?? "")
                          + owner.glanceQuery,
                          body, f.pathExtension == "ogg" ? "audio/ogg" : "audio/aac",
                          timeoutS: cfg.readTimeoutS,
                          reply: { got = $0 })
      guard owner.matches(account, generation: gen) else { return }
      let answer = UploadAnswer.of(code, got)
      if answer == .ok, let got {
        CaptureUploadStore.onUploadNonRetryableOutcome(owner.prefs, expectedSessionGen: snap.sessionGen, expectedSignature: snap.signature)
        captureUpload(got, token: reqToken)
        DispatchQueue.main.async { [self] in
          guard Recorder.uploader === self, owner.matches(account, generation: gen) else { return }
          slices(got)
          Recorder.talk = (try? JSONSerialization.jsonObject(with: got) as? [String: Any])?["talk"] as? [String: Any]
          Recorder.talkAt = Recorder.now()
        }
      }
      switch answer {
      case .ok:
        guard owner.runIfCurrent(account, generation: gen, {
          note = nil  // first: an archive failure in keep() below must stay visible
          haltedAt = 0
          haltedReason = nil
          owner.prefs.removeObject(forKey: "haltedAt")
          owner.prefs.removeObject(forKey: "haltedReason")
        }) else { return }
        uploadDoneOk = true
        okAt = Recorder.now()
        if fails > 0 {
          let s = (okAt - failedAt) / 1000
          DeviceLog.app(p.device ?? device, "upload_ok", "上传恢复（之前连续失败 \(fails) 次，\(s < 120 ? "\(s) 秒" : "\(s / 60) 分钟")）",
                        fields: ["fails": fails, "ms": okAt - failedAt], owner: owner.prefs)
        }
        fails = 0
        alone = max(0, alone - 1)
        if #available(iOS 17.0, *) { Glance.requestTick() }
      case .badAudio where b.count > 1:
        CaptureUploadStore.onUploadNonRetryableOutcome(owner.prefs, expectedSessionGen: snap.sessionGen, expectedSignature: snap.signature)
        alone = b.count  // one bad piece must not take the others along
      case .badAudio:  // quarantine the bytes without blocking later pieces
        var curFails = fails, curFailedAt = failedAt, curAlone = alone, curNote = note
        var backoffS: TimeInterval? = nil
        UploadQueue.handleBadAudioQuarantine(
          batch: b, device: p.device, queueDir: activeDir, prefs: activePrefs, snapshot: snap, nowMs: Recorder.now(),
          fails: &curFails, failedAt: &curFailedAt, alone: &curAlone, note: &curNote,
          onQuarantined: { bytes in
            DeviceLog.app(p.device ?? self.device, "upload_rejected", "服务端无法解码 \(b.count) 块（起于 \(Recorder.clock(p.start))，\(bytes / 1024) KB），留在手机上",
                          level: "error", fields: ["start": p.start, "pieces": b.count, "bytes": bytes], owner: self.owner.prefs)
          },
          onQuarantineError: { error, first in
            if first {
              DeviceLog.app(p.device ?? self.device, "upload_fail", "隔离无法解码分片失败：\(error.localizedDescription)",
                            level: "error", owner: self.owner.prefs)
            }
          },
          onBackoff: { backoffS = $0 }
        )
        owner.runIfCurrent(account, generation: gen) {
          fails = curFails; failedAt = curFailedAt; alone = curAlone; note = curNote
        }
        if #available(iOS 17.0, *) { Glance.requestTick() }
        if let backoffS { _ = wake.wait(timeout: .now() + backoffS) }
      case .auth, .forbidden, .refused:  // 401 credential expired, 403 forbidden, other 4xx refused: pieces stay
        CaptureUploadStore.onUploadNonRetryableOutcome(owner.prefs, expectedSessionGen: snap.sessionGen, expectedSignature: snap.signature)
        applyHalt(account: account, generation: gen, answer: answer, code: code, reportDevice: p.device ?? device)
      case .retry: throw RetryableHttpError(code: code)
      }
    } catch {
      guard owner.runIfCurrent(account, generation: gen, {
        note = ["code": "uploadFailed", "detail": error.localizedDescription]
      }) else { return }
      let why = DeviceLog.why(error, server: account.server)
      let reportDev = p.device ?? self.device
      let countsForFallback = (error as? RetryableHttpError)?.countsForConfigFallback
        ?? UploadAnswer.countsForConfigFallback(error)
      if countsForFallback {
        CaptureUploadStore.onUploadRetryableFailure(owner.prefs, reason: why,
                                                    expectedSessionGen: snap.sessionGen,
                                                    expectedSignature: snap.signature) { count, reason in
          DeviceLog.app(reportDev, "capture_upload_fallback",
                        "下发参数连续上传失败 \(count) 次，已自动退回内置默认值（\(reason)）",
                        level: "warn", fields: ["failures": count, "reason": reason], owner: self.owner.prefs)
          self.report(reportDev, [:])
        }
      }
      fails += 1
      if fails == 1 {
        failedAt = Recorder.now()
        DeviceLog.app(reportDev, "upload_fail", "上传失败：\(why)", level: "error", owner: owner.prefs)
      }
      if #available(iOS 17.0, *) { Glance.requestTick() }
      let retryCfg = CaptureUploadStore.effective(owner.prefs)
      _ = wake.wait(timeout: .now() + retryCfg.retryDelayS(fails: fails))
    }
    if uploadDoneOk {
      guard owner.matches(account, generation: gen) else { return }
      // Local archive/cleanup runs outside network retryable-failure accounting.
      do {
        try b.forEach(keep); sent += b.count
      } catch {
        guard owner.runIfCurrent(account, generation: gen, {
          note = ["code": "uploadFailed", "detail": error.localizedDescription]
        }) else { return }
        fails += 1
        if fails == 1 { failedAt = Recorder.now() }
        _ = wake.wait(timeout: .now() + CaptureUploadStore.effective(owner.prefs).retryDelayS(fails: fails))
      }
    }
  }

  /// Independently parses `capture_upload` from the upload's HTTP 200 JSON (works in background/lock-screen
  /// without Dart or `slice` succeeding). Missing/null/empty restores built-in defaults.
  private struct RetryableHttpError: LocalizedError {
    let code: Int
    var errorDescription: String? { "HTTP \(code)" }
    var countsForConfigFallback: Bool { UploadAnswer.countsForConfigFallback(code) }
  }

  private func captureUpload(_ reply: Data, token: CaptureUploadStore.RequestToken) {
    guard let root = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any] else { return }
    let cu = root["capture_upload"] as? [String: Any]
    let (_, changed) = CaptureUploadStore.applySnapshotResult(owner.prefs, raw: cu, token: token)
    if changed && Recorder.activeCaptureParams != nil {
      report(device, [:])
    }
  }

  /// The piece lengths in the server's answer to an upload (`slice`, shorter while the live page is open; iOS cuts only
  /// by foreground and background): from here because Dart, which asks /api/client-config, does not run in the
  /// background.
  private func slices(_ reply: Data) {
    let d = owner.prefs
    guard let s = (try? JSONSerialization.jsonObject(with: reply) as? [String: Any])?["slice"] as? [String: Any] else { return }
    watchedUntil = Store.watchedUntil(s, now: Uploader.monoMs())
    guard let fg = s["foreground"] as? Int, let bg = s["background"] as? Int, min(fg, bg) >= 1,
          fg != d.integer(forKey: "foreground") || bg != d.integer(forKey: "background") else { return }  // on a change only: an answer a second
    NSLog("live-record slices from the server: fg=%d bg=%d", fg, bg)
    Recorder.slices(s)
  }

  /// True: the server took it.
  /// Shares 401/403/4xx halt classification with chunk uploads so auth/forbidden/refused never spin in a 5s retry loop.
  @discardableResult func end(_ atMs: Int64, device ble: String?, account: UploadTarget, generation gen: UInt64? = nil) -> Bool {
    do {
      let ok = gen.map { owner.matches(account, generation: $0) } ?? owner.matches(account)
      guard ok else { return false }
      var got: Data?
      let code = try post(account, generation: gen, "/api/chunks/end?device=\(enc(ble ?? device))&t=\(atMs)", Data(), nil, reply: { got = $0 })
      let answer = UploadAnswer.of(code, got)
      switch answer {
      case .ok:
        let accepted = owner.runIfCurrent(account, generation: gen) {
          if note?["code"] as? String == "endFailed" { note = nil }
        }
        if accepted, #available(iOS 17.0, *) { Glance.requestTick() }
        return accepted
      case .auth, .forbidden, .refused:
        applyHalt(account: account, generation: gen, answer: answer, code: code, reportDevice: ble ?? device)
        return false
      default:
        let updated = owner.runIfCurrent(account, generation: gen) {
          note = ["code": "endFailed", "detail": "HTTP \(code)"]
        }
        if updated, #available(iOS 17.0, *) { Glance.requestTick() }
        return false
      }
    } catch {
      let updated = owner.runIfCurrent(account, generation: gen) {
        note = ["code": "endFailed", "detail": error.localizedDescription]
      }
      if updated, #available(iOS 17.0, *) { Glance.requestTick() }
      return false
    }
  }

  /// GET /api/coverage (BeanSync.cover()): the device's first bind and the spans [from, to) of it the server has; nil
  /// unless the server answered it (offline, an older server's 404).
  func coverage(_ device: String, _ since: Int64, _ until: Int64) -> (bind: Int64, spans: [(Int64, Int64)])? {
    guard let snapSession = owner.snapshot(),
          let u = URL(string: "\(snapSession.target.server)/api/coverage?device=\(enc(device))&since=\(since)&until=\(until)") else { return nil }
    let target = snapSession.target, gen = snapSession.generation
    var r = URLRequest(url: u, timeoutInterval: 10)
    r.setValue("Bearer \(target.token)", forHTTPHeaderField: "Authorization")
    var code = 0, got: Data?
    let done = DispatchSemaphore(value: 0)
    Uploader.session.dataTask(with: r) { data, resp, _ in code = (resp as? HTTPURLResponse)?.statusCode ?? 0; got = data; done.signal() }.resume()
    done.wait()
    guard owner.matches(target, generation: gen), code == 200, let o = got.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
          let bind = (o["first_bind"] as? NSNumber)?.int64Value, let spans = o["spans"] as? [[NSNumber]] else { return nil }
    return (bind, spans.compactMap { $0.count == 2 ? ($0[0].int64Value, $0[1].int64Value) : nil })
  }

  /// Per-device recording ends (`end:` for phone mic, `end:<device>` for each hardware recorder): told once none of
  /// that device's pieces is left, again until the server takes it. Also drains legacy `endAt`/`endDevice` if present.
  private func ends(_ q: [URL], scopePrefs d: UserDefaults, account: UploadTarget, generation gen: UInt64, isPrimary: Bool) {
    // Migrate legacy single-slot endAt/endDevice into per-device end:<device> key once.
    if let legacyAt = (d.object(forKey: "endAt") as? NSNumber)?.int64Value {
      let legacyDev = d.string(forKey: "endDevice") ?? ""
      let key = "end:\(legacyDev)"
      if (d.object(forKey: key) as? NSNumber)?.int64Value == nil { d.set(legacyAt, forKey: key) }
      d.removeObject(forKey: "endAt")
      d.removeObject(forKey: "endDevice")
    }
    for k in d.dictionaryRepresentation().keys where k.hasPrefix("end:") {
      guard owner.matches(account, generation: gen), haltedAt == 0 else { return }
      let raw = String(k.dropFirst(4))
      let devOpt: String? = raw.isEmpty ? nil : raw
      let at = (d.object(forKey: k) as? NSNumber)?.int64Value ?? 0
      let left = q.compactMap { Store.piece($0) }.filter { $0.device == devOpt }.map(\.start)
      if left.contains(where: { $0 >= at }) { endDue[k] = nil; d.removeObject(forKey: k); continue }  // recording again: no end
      if !left.isEmpty || Recorder.now() < endDue[k] ?? 0 { continue }
      if end(at, device: devOpt, account: account, generation: gen) {
        endDue[k] = nil
        if isPrimary {
          owner.acknowledgeEnd(k, at: at, target: account, generation: gen)
        } else if owner.matches(account, generation: gen), (d.object(forKey: k) as? NSNumber)?.int64Value == at {
          d.removeObject(forKey: k)
        }
      } else if haltedAt > 0 {
        return  // 401/403/4xx halted uploads; stop retrying immediately
      } else { endDue[k] = Recorder.now() + 5000 }  // the pieces meanwhile go on
    }
  }
  private var endDue: [String: Int64] = [:]  // an end that failed: not tried again before (this thread only)

  /// What the phone last read from its BLE recorder, for the server's progress page, with the phone's own state and this
  /// recorder's upload queue; best effort, off this thread.
  func report(_ device: String, _ hw: [String: Any]) {
    let gen = owner.generation
    guard let account = target else { return }
    Thread.detachNewThread { [self] in
      var body = hw.merging(Recorder.phone()) { a, _ in a }.merging(queued(device)) { a, _ in a }
      body["capture_upload"] = CaptureUploadStore.statusReport(owner.prefs, activeCapture: Recorder.activeCaptureParams)
      guard owner.matches(account, generation: gen) else { return }
      _ = try? post(account, generation: gen, "/api/device-status?device=\(enc(device))", (try? JSONSerialization.data(withJSONObject: body)) ?? Data(), "application/json")
    }
  }

  /// `device`'s pieces waiting (how many, KB, the oldest's age in s) and how uploads go: failures in a row, s since the
  /// last one the server took (nil: none since the launch).
  func queued(_ device: String) -> [String: Any] {
    let wantBle: String? = (device == self.device) ? nil : device
    let q = Uploader.files(dir).filter { Store.piece($0)?.device == wantBle }, now = Recorder.now()
    let bytes = q.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    return ["queue_n": q.count, "queue_kb": bytes / 1024, "queue_age_s": q.first.flatMap { Store.piece($0).map { (now - $0.start) / 1000 } } ?? NSNull(),
            "upload_fails": fails, "upload_ok_s": okAt > 0 ? (now - okAt) / 1000 : NSNull()]
  }

  private func keep(_ f: URL) throws {
    let fm = FileManager.default
    let days = owner.copyDays
    let ack = Date(timeIntervalSince1970: Double(okAt) / 1000)
    do {
      if days == -2 {
        guard let data = owner.prefs.dictionary(forKey: "copies")?["bookmark"] as? Data else {
          throw CocoaError(.fileWriteNoPermission)
        }
        try owner.exportCopy(f, bookmark: data)
      } else if days != 0 {
        let dest = try UploadQueue.archive(f, in: owner.copies, ack: ack)
        RecordingToday.pieceFinished(dest, queue: dir)
        return
      }
    } catch {
      note = ["code": "archiveFailed", "detail": error.localizedDescription]
      try? fm.setAttributes([.modificationDate: ack], ofItemAtPath: f.path)
      RecordingToday.addDeleted(f, queue: dir)
      try UploadQueue.isolate(f, in: owner.unsaved)
      return
    }
    RecordingToday.addDeleted(f, queue: dir)
    try fm.removeItem(at: f)
  }

  /// No URL cache: the shared session's kept ~25 KB for every new URL, and each upload's has its piece's start in it
  /// (memory grew with the audio sent, 10-28).
  private static let session: URLSession = {
    let c = URLSessionConfiguration.default
    c.urlCache = nil
    return URLSession(configuration: c)
  }()

  /// `reply` gets the body of a 2xx answer.
  private func post(_ account: UploadTarget, generation gen: UInt64? = nil, _ url: String, _ body: Data, _ type: String?, timeoutS: Int? = nil, reply: (Data) -> Void = { _ in }) throws -> Int {
    guard let u = URL(string: account.server + url) else { throw URLError(.badURL) }
    let effectiveTimeout = timeoutS ?? CaptureUploadStore.effective(owner.prefs).readTimeoutS
    var r = URLRequest(url: u, timeoutInterval: TimeInterval(effectiveTimeout))
    r.httpMethod = "POST"
    r.setValue("Bearer \(account.token)", forHTTPHeaderField: "Authorization")
    if let type { r.setValue(type, forHTTPHeaderField: "Content-Type") }
    // the request finishes even if iOS would suspend the app meanwhile (the BLE link keeps it awake only while the
    // recorder sends): up to the ~30 s iOS gives
    var task = UIBackgroundTaskIdentifier.invalid
    let release = { DispatchQueue.main.async { if task != .invalid { UIApplication.shared.endBackgroundTask(task); task = .invalid } } }
    task = UIApplication.shared.beginBackgroundTask(withName: "upload", expirationHandler: release)  // not ended on expiry = killed
    defer { release() }
    var code = 0, err: Error?, got: Data?
    let done = DispatchSemaphore(value: 0)
    let ok = gen.map { owner.matches(account, generation: $0) } ?? owner.matches(account)
    guard ok else { throw URLError(.cancelled) }
    Uploader.session.uploadTask(with: r, from: body) { data, resp, e in
      code = (resp as? HTTPURLResponse)?.statusCode ?? 0; got = data; err = e; done.signal()
    }.resume()
    done.wait()
    if let err { throw err }
    if let got { reply(got) }  // whatever the code: the upload reads a 400's detail (UploadAnswer)
    return code
  }

  private func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s }
}

extension UploadQueue {
  func exportCopy(_ source: URL, bookmark: Data) throws {
    var stale = false
    let folder = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
    guard !stale, folder.startAccessingSecurityScopedResource() else { throw CocoaError(.fileWriteNoPermission) }
    defer { folder.stopAccessingSecurityScopedResource() }
    var coordination: NSError?, failure: Error?
    NSFileCoordinator().coordinate(writingItemAt: folder, options: [], error: &coordination) { target in
      do {
        // Do not overwrite a previous recording, even across accounts.
        let name = "AllDayRec-" + source.deletingPathExtension().lastPathComponent + "-" + UUID().uuidString
        try FileManager.default.copyItem(at: source, to: target.appendingPathComponent(name).appendingPathExtension(source.pathExtension))
      } catch { failure = error }
    }
    if let coordination { throw coordination }
    if let failure { throw failure }
  }
}
