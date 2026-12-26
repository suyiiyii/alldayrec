// The Live Activity's decisions, with nothing from ActivityKit or SwiftUI: the recording's mode, what counts as an
// upload or backlog problem, how urgent it is, how the 8-hour limit is renewed without duplicate activities, and the
// deep link a tap opens. Recorder.swift (Glance) and the widget extension both use it; LiveCheck tests it on a Mac.
import Foundation

enum GlanceMode: String, Codable {
  case recording, paused, away, idle
}

/// The device's conversation from the latest upload's answer (the server's `talk`): going on, or closed a while ago.
struct GlanceTalk: Codable, Hashable {
  var going: Bool
  var people = 0
  var minutes = 0
  var topic: String?
  var summarized = false
  var todos = 0
}

/// What the Live Activity carries. Kept here so the widget, the app and LiveCheck share the same Codable shape.
struct GlanceState: Codable, Hashable {
  var mode: GlanceMode  // recording, paused, away (the recorder not connected), idle (connected, not recording)
  var source: String  // "mic" (this phone's microphone) or "ble" (a recorder)
  var deviceName: String?  // the recorder's name, when the source is a recorder and the privacy setting allows it
  var pausedUntil: Date?
  var battery: Int?  // the recorder's, while connected
  var behindS: Int  // audio still only on the recorder
  var pendingPieces: Int  // audio waiting on this phone
  var pendingAgeS: Int  // the oldest waiting piece's age, whole minutes (0 under a minute)
  var uploadIssue: GlanceIssue?  // blocked, failing, backlog, or nil
  var pausable: Bool  // a recorder that pauses, connected and not idle: the pause/resume button
  var markedAt: Date?  // 标记这一刻 pressed then: said for a minute
  var talk: GlanceTalk?  // only with 设置 › 锁屏显示对话内容 on
  var todayS: Int  // today's recorded seconds, whole minutes (0 under a minute)

  init(mode: GlanceMode, source: String = "mic", deviceName: String? = nil, pausedUntil: Date? = nil, battery: Int? = nil,
       behindS: Int = 0, pendingPieces: Int = 0, pendingAgeS: Int = 0, uploadIssue: GlanceIssue? = nil,
       pausable: Bool = false, markedAt: Date? = nil, talk: GlanceTalk? = nil, todayS: Int = 0) {
    self.mode = mode
    self.source = source
    self.deviceName = deviceName
    self.pausedUntil = pausedUntil
    self.battery = battery
    self.behindS = behindS
    self.pendingPieces = pendingPieces
    self.pendingAgeS = pendingAgeS
    self.uploadIssue = uploadIssue
    self.pausable = pausable
    self.markedAt = markedAt
    self.talk = talk
    self.todayS = todayS
  }

  enum CodingKeys: String, CodingKey {
    case mode, source, deviceName, pausedUntil, battery, behindS, pendingPieces, pendingAgeS, uploadIssue, pausable,
         markedAt, talk, todayS
  }

  /// Missing keys default to the calm recording state, so an activity from the first version still decodes after an
  /// app update.
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let rawMode = try c.decodeIfPresent(String.self, forKey: .mode) ?? GlanceMode.recording.rawValue
    mode = GlanceMode(rawValue: rawMode) ?? .recording
    source = try c.decodeIfPresent(String.self, forKey: .source) ?? "mic"
    deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName)
    pausedUntil = try c.decodeIfPresent(Date.self, forKey: .pausedUntil)
    battery = try c.decodeIfPresent(Int.self, forKey: .battery)
    behindS = try c.decodeIfPresent(Int.self, forKey: .behindS) ?? 0
    pendingPieces = try c.decodeIfPresent(Int.self, forKey: .pendingPieces) ?? 0
    pendingAgeS = try c.decodeIfPresent(Int.self, forKey: .pendingAgeS) ?? 0
    uploadIssue = try c.decodeIfPresent(String.self, forKey: .uploadIssue).flatMap(GlanceIssue.init(rawValue:))
    pausable = try c.decodeIfPresent(Bool.self, forKey: .pausable) ?? false
    markedAt = try c.decodeIfPresent(Date.self, forKey: .markedAt)
    talk = try c.decodeIfPresent(GlanceTalk.self, forKey: .talk)
    todayS = try c.decodeIfPresent(Int.self, forKey: .todayS) ?? 0
  }

  /// What a scheduled `.pending` activity may carry: no conversation, mark, battery, device name or queue state,
  /// because it activates hours later in the background. The first tick after activation refreshes the real state.
  var neutralForPending: GlanceState {
    var n = self
    n.mode = .recording
    n.deviceName = nil
    n.pausedUntil = nil
    n.battery = nil
    n.behindS = 0
    n.pendingPieces = 0
    n.pendingAgeS = 0
    n.uploadIssue = nil
    n.pausable = false
    n.markedAt = nil
    n.talk = nil
    n.todayS = 0
    return n
  }
}

/// Worst first: an upload the server refused hides a single failed try, which hides a slow backlog.
enum GlanceIssue: String, Codable, Comparable {
  case backlog, failing, blocked

  private var rank: Int {
    switch self {
    case .backlog: return 1
    case .failing: return 2
    case .blocked: return 3
    }
  }
  static func < (a: GlanceIssue, b: GlanceIssue) -> Bool { a.rank < b.rank }
}

/// What a card shows at a glance: normal (calm green), attention (amber: paused, low battery, backlog), alert (red:
/// disconnected, idle, upload failing or blocked).
enum GlanceSeverity: Int, Comparable {
  case normal, attention, alert

  static func < (a: GlanceSeverity, b: GlanceSeverity) -> Bool { a.rawValue < b.rawValue }
}

enum GlanceLink {
  static let scheme = "alldayrec"

  /// The place a tap should open: the upload page for a transfer in trouble, the device page for a recorder, else the
  /// live page.
  static func target(source: String, uploadIssue: String?) -> String {
    if uploadIssue != nil { return "upload" }
    return source == "ble" ? "device" : "live"
  }

  static func url(source: String, uploadIssue: String?) -> URL? {
    URL(string: "\(scheme)://\(target(source: source, uploadIssue: uploadIssue))")
  }

  /// The host of one of our links, or nil for anything else.
  static func host(_ url: URL) -> String? {
    guard url.scheme?.lowercased() == scheme else { return nil }
    let host = url.host?.lowercased() ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
    return ["live", "device", "upload"].contains(host) ? host : nil
  }
}

/// One Live Activity the app knows of, as the renewal planner needs it (ActivityKit's own enum stays outside).
struct GlanceActivity: Equatable {
  enum State: Equatable { case active, stale, pending }
  var startedAt: Date?
  var state: State
}

/// What `Glance.tick()` should do. `wait` means "recording, nothing to change now" (for example no scheduled start
/// available in the background).
struct GlancePlan: Equatable {
  var endAll = false        // nothing is recording: end every activity, pending included
  var endExtraActive = false  // keep the newest active one, end the rest
  var endPending = false    // a scheduled activity for a different cycle: cancel it
  var update = false        // refresh the active activity's content
  var startNow = false      // foreground, no usable activity: start one now
  var scheduleAt: Date?     // schedule the next activity for this date (iOS 26+)
  var wait = false
}

enum GlanceModel {
  static let maxActivityS: TimeInterval = 8 * 3600
  static let renewalLeadS: TimeInterval = 5 * 60
  static let scheduleGapS: TimeInterval = 2
  static let pendingMatchS: TimeInterval = 60

  static let lowBattery = 20
  static let backlogBehindS = 60
  static let pendingBacklogAgeS = 120
  static let uploadFailThreshold = 2
  static let staleAfterS: TimeInterval = 30 * 60
  static let heartbeatS: TimeInterval = 5 * 60
  static let minUpdateGapS: TimeInterval = 10
  static let maxBackgroundChainS: TimeInterval = 16 * 3600  // one foreground schedule covers at most two 8-hour cards

  static func mode(running: Bool, source: String, connected: Bool, hwRecording: Bool?, pausedUntil: Int64, now: Int64) -> GlanceMode? {
    guard running else { return nil }
    let ble = source == "ble"
    if !ble { return .recording }
    if !connected { return .away }
    if pausedUntil > now { return .paused }
    if hwRecording == false { return .idle }
    return .recording
  }

  /// The upload problem the card must show: a refusal or halt is blocked, repeated failures are failing, and a slow
  /// queue (a recorder's card or the phone's own queue) is a backlog. One transient failure is not shown yet.
  static func uploadIssue(noteCode: String?, fails: Int, haltedAt: Int64, pending: Int, pendingAgeS: Int,
                          behindS: Int) -> GlanceIssue? {
    if haltedAt > 0 { return .blocked }
    switch noteCode {
    case "uploadUnauthorized", "uploadRefused", "endFailed", "archiveFailed", "rejected": return .blocked
    default: break
    }
    if fails >= uploadFailThreshold { return .failing }
    if behindS >= backlogBehindS || (pending > 0 && pendingAgeS >= pendingBacklogAgeS) { return .backlog }
    if noteCode == "uploadFailed" && fails == 1 { return nil }
    return nil
  }

  static func severity(mode: GlanceMode, battery: Int?, uploadIssue: GlanceIssue?, behindS: Int) -> GlanceSeverity {
    var level = GlanceSeverity.normal
    switch mode {
    case .away, .idle: level = .alert
    case .paused: level = max(level, .attention)
    case .recording: break
    }
    if let battery, battery <= lowBattery { level = max(level, .attention) }
    if behindS >= backlogBehindS { level = max(level, .attention) }
    switch uploadIssue {
    case .blocked, .failing: level = max(level, .alert)
    case .backlog: level = max(level, .attention)
    case nil: break
    }
    return level
  }

  /// Whether the compact presentation needs to shout: any alert or attention state does.
  static func needsAttention(mode: GlanceMode, battery: Int?, uploadIssue: GlanceIssue?, behindS: Int) -> Bool {
    severity(mode: mode, battery: battery, uploadIssue: uploadIssue, behindS: behindS) != .normal
  }

  /// Whether one content refresh should go out now: urgency (mark/pause) and a severity change are immediate; regular
  /// content changes wait at least `minUpdateGapS`; an unchanged state refreshes on the heartbeat.
  static func shouldPush(now: Date, last: Date, contentChanged: Bool, severityChanged: Bool, urgent: Bool) -> Bool {
    if urgent || severityChanged { return true }
    let elapsed = now.timeIntervalSince(last)
    if elapsed >= heartbeatS { return true }
    return contentChanged && elapsed >= minUpdateGapS
  }

  /// The renewal plan for the 8-hour ActivityKit limit. `pendingTarget` is the start date of the scheduled activity the
  /// app remembers, if any; `activities` are `Activity.activities`. The app executes the plan on the main thread.
  /// `Activity.request(...start:)` is only called in the foreground, so one foreground visit schedules at most one
  /// pending activity: a background-only chain lasts at most two 8-hour cards (16 hours) before the next foreground.
  static func plan(recording: Bool, activities: [GlanceActivity], pendingTarget: Date?, appActive: Bool,
                   supportsScheduled: Bool, now: Date) -> GlancePlan {
    var p = GlancePlan()
    guard recording else {
      p.endAll = !activities.isEmpty || pendingTarget != nil
      return p
    }
    var active = activities.filter { $0.state == .active || $0.state == .stale }
    let pending = activities.filter { $0.state == .pending }
    active.sort { ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast) }
    if active.count > 1 { p.endExtraActive = true }
    let primary = active.first

    func pendingMatches(expiry: Date) -> Bool {
      guard !pending.isEmpty, let target = pendingTarget else { return false }
      return abs(target.timeIntervalSince(expiry.addingTimeInterval(scheduleGapS))) <= pendingMatchS
    }

    if let primary {
      p.update = true
      // An activity from an older build may lack startedAt: treat it as old and replace it in the foreground.
      let started = primary.startedAt ?? .distantPast
      let expiry = started.addingTimeInterval(maxActivityS)
      let remaining = expiry.timeIntervalSince(now)
      if pendingMatches(expiry: expiry) {
        return p  // the scheduled start takes over at the limit; no overlap, no extra activity
      }
      if !pending.isEmpty || pendingTarget != nil { p.endPending = true }
      if remaining <= renewalLeadS {
        if appActive {
          p.startNow = true  // foreground: replace now, with a fresh 8 hours
          p.update = false
          if supportsScheduled { p.scheduleAt = now.addingTimeInterval(maxActivityS + scheduleGapS) }
        } else {
          p.wait = true  // no Activity.request in the background; the next foreground renews
        }
      } else if supportsScheduled && appActive {
        let target = expiry.addingTimeInterval(scheduleGapS)
        if target.timeIntervalSince(now) > 1 { p.scheduleAt = target }
      }
      return p
    }

    if !pending.isEmpty {
      // Wait only when the scheduled card starts soon. A card the person dismissed or a stale one must not block
      // recovery for the rest of the 8-hour cycle.
      if let target = pendingTarget, (-pendingMatchS...pendingMatchS).contains(target.timeIntervalSince(now)) {
        p.wait = true  // scheduled to start soon: do not start a second one
        return p
      }
      p.endPending = true
    } else if pendingTarget != nil {
      p.endPending = true
    }
    if appActive {
      p.startNow = true
      if supportsScheduled { p.scheduleAt = now.addingTimeInterval(maxActivityS + scheduleGapS) }
    } else {
      p.wait = true
    }
    return p
  }
}

/// Local calendar days for 今日已录: the start/end of a day and the archive folder's yyyy-MM-dd name.
struct GlanceDay {
  var calendar = Calendar.current

  func bounds(_ ms: Int64) -> (start: Int64, end: Int64) {
    let date = Date(timeIntervalSince1970: Double(ms) / 1000)
    let start = calendar.startOfDay(for: date)
    let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86400)
    return (Int64(start.timeIntervalSince1970 * 1000), Int64(end.timeIntervalSince1970 * 1000))
  }

  func key(_ ms: Int64) -> String {
    let c = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(ms) / 1000))
    return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
  }
}

/// In-memory 今日已录 ledger. Files present in this process (`live`) are counted once by name; deleting a piece moves
/// its seconds from `live` to the per-day `deleted` totals that survive restarts. Every lookup is O(1): the app never
/// rescans today's archive on each tick.
struct TodayLedger: Equatable {
  var live: [String: Double] = [:]
  var deleted: [String: Double] = [:]
  var seenLive: Set<String> = []
  var deletedSeen: Set<String> = []
  var durations: [String: Double] = [:]

  mutating func addLive(name: String, day: String, seconds: Double) {
    guard seconds > 0, !seenLive.contains(name), !deletedSeen.contains(name) else { return }
    seenLive.insert(name)
    durations[name] = seconds
    live[day, default: 0] += seconds
  }

  /// A piece about to be deleted from the queue after upload (saving off): move its seconds to the persisted per-day
  /// totals. A piece from yesterday only changes yesterday's bucket.
  mutating func delete(name: String, day: String, seconds: Double) {
    guard seconds > 0, !deletedSeen.contains(name) else { return }
    if seenLive.remove(name) != nil {
      live[day] = max(0, (live[day] ?? 0) - seconds)
    }
    deletedSeen.insert(name)
    durations[name] = seconds
    deleted[day, default: 0] += seconds
  }

  mutating func restore(deleted values: [String: Double]) {
    deleted = values
  }

  mutating func pruneDeleted(keepLast days: Int = 7) {
    let keep = Set(deleted.keys.sorted().suffix(days))
    deleted = deleted.filter { keep.contains($0.key) }
  }

  func seconds(day: String) -> Double {
    (live[day] ?? 0) + (deleted[day] ?? 0)
  }
}
