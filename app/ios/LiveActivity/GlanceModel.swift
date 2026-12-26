// The Live Activity's decisions, with nothing from ActivityKit or SwiftUI: the recording's mode, what counts as an
// upload or backlog problem, how urgent it is, how the 8-hour limit is renewed without duplicate activities, and the
// deep link a tap opens. Recorder.swift (Glance) and the widget extension both use it; LiveCheck tests it on a Mac.
import Foundation

enum GlanceMode: String, Codable {
  case recording, paused, away, idle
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
    case "uploadUnauthorized", "uploadRefused", "endFailed", "archiveFailed": return .blocked
    default: break
    }
    if fails >= uploadFailThreshold || noteCode == "uploadFailed" && fails >= uploadFailThreshold { return .failing }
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

  /// The renewal plan for the 8-hour ActivityKit limit. `pendingTarget` is the start date of the scheduled activity the
  /// app remembers, if any; `activities` are `Activity.activities`. The app executes the plan on the main thread.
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
      let started = primary.startedAt ?? now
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
        } else if supportsScheduled {
          let target = expiry.addingTimeInterval(scheduleGapS)
          if target.timeIntervalSince(now) > 1 { p.scheduleAt = target } else { p.wait = true }
        } else {
          p.wait = true  // the system ends it at 8 h; the next foreground starts a new one
        }
      } else if supportsScheduled {
        let target = expiry.addingTimeInterval(scheduleGapS)
        if target.timeIntervalSince(now) > 1 { p.scheduleAt = target }
      }
      return p
    }

    if !pending.isEmpty {
      if let target = pendingTarget, target.timeIntervalSince(now) > -pendingMatchS {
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
