// The Live Activity's decisions, with nothing from ActivityKit or SwiftUI: the recording's mode, what counts as an
// upload or backlog problem, how urgent it is, how the 8-hour limit is renewed without duplicate activities, and the
// deep link a tap opens. Recorder.swift (Glance) and the widget extension both use it; LiveCheck tests it on a Mac.
import Foundation

enum GlanceMode: String, Codable {
  case recording, paused, away, idle, updating
}

/// OTA / DFU phase shown while `GlanceMode.updating` is active.
enum GlanceDfuStage: String, Codable, Hashable {
  case preparing, connecting, rebooting, starting, uploading, done, failed
}

/// The device's conversation from the latest upload's answer (`talk`) or a silent APNs live-summary push.
struct GlanceTalk: Codable, Hashable {
  var going: Bool
  var people: Int
  var minutes: Int
  var topic: String?
  var summarized: Bool
  var todos: Int
  var conversationId: String?
  var title: String?
  var summary: String?
  var speakers: [String]?
  var updatedAt: Int64?
  var staleAfter: Int64?
  var displayTitle: String?
  var displayBody: String?
  var deepLink: String?
  var summaryStatus: String?
  var accountId: String?
  var server: String?
  var ownerKey: String?
  /// True when `summarized` was explicitly provided (not synthesized from an empty `{}` shell, P1-5).
  var summarizedPresent: Bool

  init(going: Bool = false, people: Int = 0, minutes: Int = 0, topic: String? = nil,
       summarized: Bool = false, todos: Int = 0, conversationId: String? = nil,
       title: String? = nil, summary: String? = nil, speakers: [String]? = nil,
       updatedAt: Int64? = nil, staleAfter: Int64? = nil,
       displayTitle: String? = nil, displayBody: String? = nil, deepLink: String? = nil,
       summaryStatus: String? = nil, accountId: String? = nil, server: String? = nil, ownerKey: String? = nil,
       summarizedPresent: Bool = true) {
    self.going = going
    self.people = people
    self.minutes = minutes
    self.topic = topic
    self.summarized = summarized
    self.todos = todos
    self.conversationId = conversationId
    self.title = title
    self.summary = summary
    self.speakers = speakers
    self.updatedAt = updatedAt
    self.staleAfter = staleAfter
    self.displayTitle = displayTitle
    self.displayBody = displayBody
    self.deepLink = deepLink
    self.summaryStatus = summaryStatus
    self.accountId = accountId
    self.server = server
    self.ownerKey = ownerKey
    self.summarizedPresent = summarizedPresent
  }

  enum CodingKeys: String, CodingKey {
    case going, people, minutes, topic, summarized, todos
    case conversationId, title, summary, speakers, updatedAt, staleAfter
    case displayTitle, displayBody, deepLink, summaryStatus
    case accountId, server, ownerKey
    case conversation_id, speaker_count, updated_at, stale_after
    case display_title, display_body, deep_link, summary_status
    case account_id, tenant_id, server_url, owner_key
  }

  /// Accepts both camelCase APNs/local keys and snake_case server JSON keys without failing on omitted optional fields.
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    going = try c.decodeIfPresent(Bool.self, forKey: .going) ?? false
    let decodedPeople = try c.decodeIfPresent(Int.self, forKey: .people)
    let decodedCount = try c.decodeIfPresent(Int.self, forKey: .speaker_count)
    people = decodedPeople ?? decodedCount ?? 0
    minutes = try c.decodeIfPresent(Int.self, forKey: .minutes) ?? 0
    topic = try c.decodeIfPresent(String.self, forKey: .topic)
    let rawSummarized = try c.decodeIfPresent(Bool.self, forKey: .summarized)
    summarized = rawSummarized ?? false
    summarizedPresent = rawSummarized != nil
    todos = try c.decodeIfPresent(Int.self, forKey: .todos) ?? 0
    conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId)
      ?? c.decodeIfPresent(String.self, forKey: .conversation_id)
    title = try c.decodeIfPresent(String.self, forKey: .title)
    summary = try c.decodeIfPresent(String.self, forKey: .summary)
    speakers = try c.decodeIfPresent([String].self, forKey: .speakers)
    updatedAt = try c.decodeIfPresent(Int64.self, forKey: .updatedAt)
      ?? c.decodeIfPresent(Int64.self, forKey: .updated_at)
    staleAfter = try c.decodeIfPresent(Int64.self, forKey: .staleAfter)
      ?? c.decodeIfPresent(Int64.self, forKey: .stale_after)
    displayTitle = try c.decodeIfPresent(String.self, forKey: .displayTitle)
      ?? c.decodeIfPresent(String.self, forKey: .display_title)
    displayBody = try c.decodeIfPresent(String.self, forKey: .displayBody)
      ?? c.decodeIfPresent(String.self, forKey: .display_body)
    deepLink = try c.decodeIfPresent(String.self, forKey: .deepLink)
      ?? c.decodeIfPresent(String.self, forKey: .deep_link)
    summaryStatus = try c.decodeIfPresent(String.self, forKey: .summaryStatus)
      ?? c.decodeIfPresent(String.self, forKey: .summary_status)
    accountId = try c.decodeIfPresent(String.self, forKey: .accountId)
      ?? c.decodeIfPresent(String.self, forKey: .account_id)
      ?? c.decodeIfPresent(String.self, forKey: .tenant_id)
    server = try c.decodeIfPresent(String.self, forKey: .server)
      ?? c.decodeIfPresent(String.self, forKey: .server_url)
    ownerKey = try c.decodeIfPresent(String.self, forKey: .ownerKey)
      ?? c.decodeIfPresent(String.self, forKey: .owner_key)
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(going, forKey: .going)
    try c.encode(people, forKey: .people)
    try c.encode(minutes, forKey: .minutes)
    try c.encodeIfPresent(topic, forKey: .topic)
    try c.encode(summarized, forKey: .summarized)
    try c.encode(todos, forKey: .todos)
    try c.encodeIfPresent(conversationId, forKey: .conversationId)
    try c.encodeIfPresent(title, forKey: .title)
    try c.encodeIfPresent(summary, forKey: .summary)
    try c.encodeIfPresent(speakers, forKey: .speakers)
    try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
    try c.encodeIfPresent(staleAfter, forKey: .staleAfter)
    try c.encodeIfPresent(displayTitle, forKey: .displayTitle)
    try c.encodeIfPresent(displayBody, forKey: .displayBody)
    try c.encodeIfPresent(deepLink, forKey: .deepLink)
    try c.encodeIfPresent(summaryStatus, forKey: .summaryStatus)
    try c.encodeIfPresent(accountId, forKey: .accountId)
    try c.encodeIfPresent(server, forKey: .server)
    try c.encodeIfPresent(ownerKey, forKey: .ownerKey)
  }

  var effectiveDisplayTitle: String? {
    GlanceModel.cleanSummaryText(displayTitle, maxChars: GlanceModel.maxDisplayTitleChars)
  }

  var effectiveDisplayBody: String? {
    GlanceModel.cleanDisplayBody(displayBody, maxChars: GlanceModel.maxDisplayBodyChars)
  }

  var normalizedSummaryStatus: String? {
    guard let raw = summaryStatus?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
          !raw.isEmpty else { return nil }
    return raw
  }

  var isFailedSummary: Bool {
    normalizedSummaryStatus == "failed"
  }

  var hasConversationAnchor: Bool {
    let hasCid = !(conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    return hasCid || (staleAfter ?? 0) > 0 || (updatedAt ?? 0) > 0 || effectiveDisplayTitle != nil
  }

  /// P1-5: Explicitly distinguishes failed, ready/legacy summaries (non-empty summary text even when
  /// old servers omit `summarized`), empty `{}` / bare `{"state":"done"}` shells, and genuinely pending
  /// summaries (explicit `summary_status == "pending"`, or explicit `summarized == false` paired with a
  /// real conversation anchor).
  var isPendingSummary: Bool {
    guard !going, !isFailedSummary else { return false }
    if effectiveSummary != nil { return false }
    if let status = normalizedSummaryStatus {
      return status == "pending"
    }
    return summarizedPresent && !summarized && hasConversationAnchor
  }

  var effectiveTitle: String? {
    if let t = effectiveDisplayTitle { return t }
    if let t = GlanceModel.cleanSummaryText(title, maxChars: GlanceModel.maxDisplayTitleChars) { return t }
    if let t = GlanceModel.cleanSummaryText(topic, maxChars: GlanceModel.maxDisplayTitleChars) { return t }
    return nil
  }

  var effectiveSummary: String? {
    GlanceModel.cleanDisplayBody(summary, maxChars: GlanceModel.maxDisplayBodyChars)
  }

  var effectiveSpeakers: [String] {
    var seen = Set<String>()
    var out: [String] = []
    for raw in speakers ?? [] {
      let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleaned.isEmpty, cleaned != "S?", !seen.contains(cleaned) else { continue }
      seen.insert(cleaned)
      out.append(cleaned)
    }
    return out
  }

  var effectiveSpeakerCount: Int {
    max(people, effectiveSpeakers.count)
  }

  /// True for ongoing conversations, just-ended conversations generating a summary, or finalized
  /// conversations with a non-empty summary body (failed, title-only, or placeholder shells stay silent).
  var hasLiveSummary: Bool {
    if isFailedSummary { return false }
    if going || isPendingSummary { return true }
    return effectiveSummary != nil
  }

  func isExpired(at nowSec: Int64) -> Bool {
    guard let staleAfter, staleAfter > 0 else { return false }
    return nowSec >= staleAfter
  }

  /// True only when the live summary is actively displayable (neither ActivityKit-stale nor past staleAfter).
  func isDisplayableLiveSummary(stale: Bool, nowSec: Int64) -> Bool {
    guard !stale, hasLiveSummary else { return false }
    return !isExpired(at: nowSec)
  }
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
  var behindDeferred: Bool  // the recorder holds `behindS` on purpose (until recording stops, or a parked retry): never a warning
  var dfuStage: GlanceDfuStage?  // OTA/DFU phase while mode == .updating
  var dfuPct: Int?               // 0...100 while uploading (or 100 on done)
  var dfuKbps: Double?           // average transfer rate in KB/s while uploading
  var ownerKey: String?          // local session scope binding (P1-1)
  var sessionGen: UInt64?        // monotonic session generation (P1-1)
  var lowBatteryPct: Int         // server-configured low battery reminder threshold (default 20)
  var backlogBehindS: Int        // server-configured recorder backlog threshold (default 1800)
  var pendingBacklogAgeS: Int    // server-configured phone queue backlog threshold (default 600)
  var pauseS: Int                // server-configured default pause duration (default 300)
  var behindWarn: Bool?          // exact second-level recorder backlog alert flag (preserves sub-minute thresholds)
  var pendingWarn: Bool?         // exact second-level phone queue alert flag (preserves sub-minute thresholds)

  init(mode: GlanceMode, source: String = "mic", deviceName: String? = nil, pausedUntil: Date? = nil, battery: Int? = nil,
       behindS: Int = 0, pendingPieces: Int = 0, pendingAgeS: Int = 0, uploadIssue: GlanceIssue? = nil,
       pausable: Bool = false, markedAt: Date? = nil, talk: GlanceTalk? = nil, todayS: Int = 0,
       behindDeferred: Bool = false, dfuStage: GlanceDfuStage? = nil, dfuPct: Int? = nil, dfuKbps: Double? = nil,
       ownerKey: String? = nil, sessionGen: UInt64? = nil,
       lowBatteryPct: Int = GlanceModel.lowBattery, backlogBehindS: Int = GlanceModel.backlogBehindS,
       pendingBacklogAgeS: Int = GlanceModel.pendingBacklogAgeS, pauseS: Int = 300,
       behindWarn: Bool? = nil, pendingWarn: Bool? = nil) {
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
    self.behindDeferred = behindDeferred
    self.dfuStage = dfuStage
    self.dfuPct = dfuPct
    self.dfuKbps = dfuKbps
    self.ownerKey = ownerKey
    self.sessionGen = sessionGen
    self.lowBatteryPct = lowBatteryPct
    self.backlogBehindS = backlogBehindS
    self.pendingBacklogAgeS = pendingBacklogAgeS
    self.pauseS = pauseS
    self.behindWarn = behindWarn
    self.pendingWarn = pendingWarn
  }

  enum CodingKeys: String, CodingKey {
    case mode, source, deviceName, pausedUntil, battery, behindS, pendingPieces, pendingAgeS, uploadIssue, pausable,
         markedAt, talk, todayS, behindDeferred, dfuStage, dfuPct, dfuKbps, ownerKey, sessionGen,
         lowBatteryPct, backlogBehindS, pendingBacklogAgeS, pauseS, behindWarn, pendingWarn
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
    behindDeferred = try c.decodeIfPresent(Bool.self, forKey: .behindDeferred) ?? false
    dfuStage = try c.decodeIfPresent(String.self, forKey: .dfuStage).flatMap(GlanceDfuStage.init(rawValue:))
    dfuPct = try c.decodeIfPresent(Int.self, forKey: .dfuPct)
    dfuKbps = try c.decodeIfPresent(Double.self, forKey: .dfuKbps)
    ownerKey = try c.decodeIfPresent(String.self, forKey: .ownerKey)
    sessionGen = try c.decodeIfPresent(UInt64.self, forKey: .sessionGen)
    lowBatteryPct = try c.decodeIfPresent(Int.self, forKey: .lowBatteryPct) ?? GlanceModel.lowBattery
    backlogBehindS = try c.decodeIfPresent(Int.self, forKey: .backlogBehindS) ?? GlanceModel.backlogBehindS
    pendingBacklogAgeS = try c.decodeIfPresent(Int.self, forKey: .pendingBacklogAgeS) ?? GlanceModel.pendingBacklogAgeS
    pauseS = try c.decodeIfPresent(Int.self, forKey: .pauseS) ?? 300
    behindWarn = try c.decodeIfPresent(Bool.self, forKey: .behindWarn)
    pendingWarn = try c.decodeIfPresent(Bool.self, forKey: .pendingWarn)
  }

  /// Neutral snapshot stripping any conversation, device, queue or OTA fields.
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
    n.behindDeferred = false
    n.dfuStage = nil
    n.dfuPct = nil
    n.dfuKbps = nil
    n.ownerKey = nil
    n.sessionGen = nil
    n.behindWarn = nil
    n.pendingWarn = nil
    return n
  }
}

/// Worst first: an upload the server refused hides repeated failures, which hide a stalled sync, which hides a high
/// backlog.
enum GlanceIssue: String, Codable, Comparable {
  case backlog, stalled, failing, blocked

  private var rank: Int {
    switch self {
    case .backlog: return 1
    case .stalled: return 2
    case .failing: return 3
    case .blocked: return 4
    }
  }
  static func < (a: GlanceIssue, b: GlanceIssue) -> Bool { a.rank < b.rank }
}

/// What a card shows at a glance: normal (calm green), attention (amber: paused, low battery, stalled sync, high
/// backlog), alert (red: disconnected, idle, upload failing or blocked).
enum GlanceSeverity: Int, Comparable {
  case normal, attention, alert

  static func < (a: GlanceSeverity, b: GlanceSeverity) -> Bool { a.rawValue < b.rawValue }
}

/// Alert labels for Dynamic Island compact trailing, ordered by priority in `GlanceModel.islandSpec`.
enum GlanceAlertKind: String, Equatable {
  case away, idle, blocked, failing, paused, stalled, backlog
}

/// Dynamic Island compact trailing payload: an anomaly label, low battery, OTA status, or calm live metrics.
enum GlanceCompactTrailing: Equatable {
  case alert(GlanceAlertKind)
  case lowBattery(Int)
  case today(Int)     // todayS > 0
  case battery(Int)   // todayS == 0, battery available
  case recording      // todayS == 0, no battery (e.g. phone mic just started)
  case updating(Int?) // OTA in progress: percentage while uploading, nil before upload starts
  case updateDone     // OTA succeeded (brief hold until reconnect or dfuResultHoldS)
  case updateFailed   // OTA failed (brief hold for dfuResultHoldS)
  case liveSummary(title: String?, people: Int) // Silent on-demand finalized conversation summary
  case hiddenSummary  // Stale/expired live summary while app is suspended: hide all text/links
}

/// Unified Dynamic Island compact & minimal presentation so leading, trailing, minimal and severity colour never
/// disagree.
struct GlanceIslandSpec: Equatable {
  var severity: GlanceSeverity
  var leadingSymbol: String
  var minimalSymbol: String
  var trailing: GlanceCompactTrailing
}

/// Status chips shared by Lock Screen and Expanded Dynamic Island using the same thresholds as `GlanceModel`.
enum GlanceChipKind: Equatable {
  case uploadBlocked
  case uploadFailing
  case battery(Int, low: Bool)
  case stale
  case syncStalled(behindS: Int)
  case recorderSync(behindS: Int, warn: Bool)
  case phoneQueue(pieces: Int, ageS: Int)
}

/// Tracks whether an active recorder-to-phone catch-up has made zero forward progress for `GlanceModel.syncStallS`.
/// Intentionally deferred backlogs (`held != nil`, e.g. bean closed files waiting for recording to stop, or live page
/// open; `phase == "stuck"`, a file the bean parked for a next-day retry) are never stalled: the phone cannot speed
/// them up, so they stay calm (`GlanceState.behindDeferred`).
struct GlanceSyncWatch: Equatable {
  var startedAt: Date?
  var peakBehindS: Int = 0
  var peakLeftKb: Int64 = 0
  var maxDoneKb: Int64 = 0

  mutating func reset() {
    startedAt = nil
    peakBehindS = 0
    peakLeftKb = 0
    maxDoneKb = 0
  }

  /// Returns `true` when an active catch-up (`connected`, `held == nil`, not parked as stuck, work remaining) made no
  /// progress for at least `GlanceModel.syncStallS`.
  mutating func observe(connected: Bool, phase: String?, held: String?,
                        behindS: Int, stuckS: Int, leftKb: Int64, doneKb: Int64, now: Date) -> Bool {
    guard connected else {
      reset()
      return false
    }
    if phase == "stuck" {
      reset()
      return false
    }
    let hasWork = behindS >= GlanceModel.syncProgressMinS || leftKb > 0
    guard hasWork else {
      reset()
      return false
    }
    if held != nil {
      reset()
      return false
    }
    guard let since = startedAt else {
      startedAt = now
      peakBehindS = behindS
      peakLeftKb = leftKb
      maxDoneKb = doneKb
      return false
    }
    if doneKb < maxDoneKb { maxDoneKb = doneKb }
    if behindS > peakBehindS { peakBehindS = behindS }
    if leftKb > peakLeftKb { peakLeftKb = leftKb }
    let progressed = (doneKb > maxDoneKb)
      || (peakLeftKb > 0 && leftKb <= peakLeftKb - GlanceModel.syncProgressStepKb)
      || (peakBehindS > 0 && behindS <= peakBehindS - GlanceModel.syncProgressStepS)
    if progressed {
      startedAt = now
      peakBehindS = behindS
      peakLeftKb = leftKb
      maxDoneKb = doneKb
      return false
    }
    return now.timeIntervalSince(since) >= GlanceModel.syncStallS
  }
}

/// Tracks how long a connected recorder has been continuously `.idle` (not recording) so the Live Activity can be
/// dismissed after `GlanceModel.idleDismissS` without flickering on brief stops.
///
/// - Any non-idle mode (`.recording`, `.paused`, `.away`) or stopped (`nil`) resets the idle timer.
/// - During `.idle`, a red upload alert (`.blocked` or `.failing`) keeps the activity visible so failed uploads of
///   just-recorded audio are not hidden; once the alert clears, if idle duration already reached `idleDismissS`, the
///   activity ends immediately.
/// - Without a red upload alert, an already-active card stays for `idleDismissS` to prevent flicker on brief stops,
///   then ends; when no card is active (`hasActivity == false`), `.idle` does not start a fresh card.
struct GlanceIdleWatch: Equatable {
  var idleSince: Date?

  mutating func reset() {
    idleSince = nil
  }

  /// Whether a Live Activity should be shown for `mode` and `uploadIssue` at `now`.
  mutating func shouldShow(mode: GlanceMode?, uploadIssue: GlanceIssue?, hasActivity: Bool, now: Date) -> Bool {
    guard let mode else {
      reset()
      return false
    }
    guard mode == .idle else {
      reset()
      return true
    }
    if let since = idleSince {
      if now < since { idleSince = now }
    } else {
      idleSince = now
    }
    if uploadIssue == .blocked || uploadIssue == .failing {
      return true
    }
    guard hasActivity, let since = idleSince else { return false }
    return now.timeIntervalSince(since) < GlanceModel.idleDismissS
  }
}

enum GlanceLink {
  static let scheme = "alldayrec"

  /// The place a tap should open: the device page when BLE sync itself is stalled, the upload page for an upload
  /// trouble or backlog, the device page for a recorder, else the live page.
  static func target(source: String, uploadIssue: String?) -> String {
    if let issue = uploadIssue {
      if issue == GlanceIssue.stalled.rawValue && source == "ble" { return "device" }
      return "upload"
    }
    return source == "ble" ? "device" : "live"
  }

  static func url(source: String, uploadIssue: String?) -> URL? {
    URL(string: "\(scheme)://\(target(source: source, uploadIssue: uploadIssue))")
  }

  static func isValidConversationId(_ id: String) -> Bool {
    guard !id.isEmpty, id != ".", id != ".." else { return false }
    return id.unicodeScalars.allSatisfy { s in
      (s.value >= 48 && s.value <= 57)     // 0-9
        || (s.value >= 65 && s.value <= 90)  // A-Z
        || (s.value >= 97 && s.value <= 122) // a-z
        || s.value == 45 || s.value == 46 || s.value == 95 // - . _
    }
  }

  static func conversationURL(id: String) -> URL? {
    let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
    guard isValidConversationId(trimmed) else { return nil }
    return URL(string: "\(scheme)://conversation/\(trimmed)")
  }

  static func conversationId(_ url: URL) -> String? {
    guard url.scheme?.lowercased() == scheme, url.host?.lowercased() == "conversation" else { return nil }
    let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    guard parts.count == 1, isValidConversationId(parts[0]) else { return nil }
    return parts[0]
  }

  /// Best destination for a Live Activity tap: OTA opens device, active non-stale live summary opens that
  /// conversation (or live page for ongoing), stale/expired/wrong-owner/missing-session live summary exposes
  /// no deep link (`nil`), else legacy route.
  static func url(for state: GlanceState, stale: Bool = false,
                  nowSec: Int64 = Int64(Date().timeIntervalSince1970),
                  session: GlanceModel.SessionScope? = nil,
                  requireSession: Bool = false,
                  hasSharedContainer: Bool = true) -> URL? {
    if state.mode == .updating { return URL(string: "\(scheme)://device") }
    if let talk = GlanceModel.activeDisplayTalk(state, stale: stale, nowSec: nowSec,
                                                session: session, requireSession: requireSession,
                                                hasSharedContainer: hasSharedContainer) {
      if let raw = talk.deepLink, let u = URL(string: raw), host(u) != nil { return u }
      if let cid = talk.conversationId, let u = conversationURL(id: cid) { return u }
      return URL(string: "\(scheme)://live")
    }
    if state.talk != nil { return nil }
    return url(source: state.source, uploadIssue: state.uploadIssue?.rawValue)
  }

  /// The host of one of our links, or nil for anything else.
  static func host(_ url: URL) -> String? {
    guard url.scheme?.lowercased() == scheme else { return nil }
    let host = url.host?.lowercased() ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
    if host == "conversation" {
      return conversationId(url) != nil ? "conversation" : nil
    }
    if host == "widget" {
      let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map { $0.lowercased() }
      return parts == ["toggle"] ? "widget" : nil
    }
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
  static let syncProgressMinS = 60          // 1 min: below this, live jitter needs no sync chip
  static let backlogBehindS = 30 * 60       // 30 min: routine BLE buffering stays calm; >= 30 min warns as backlog
  static let pendingBacklogAgeS = 10 * 60   // 10 min: phone upload queue waiting >= 10 min warns as backlog
  static let syncStallS: TimeInterval = 10 * 60  // 10 min: active catch-up with zero progress warns as stalled
  static let syncProgressStepS = 15
  static let syncProgressStepKb: Int64 = 20
  static let idleDismissS: TimeInterval = 60  // 1 min: connected recorder not recording ends Live Activity after this
  static let uploadFailThreshold = 2
  static let staleAfterS: TimeInterval = 30 * 60
  static let heartbeatS: TimeInterval = 5 * 60
  static let minUpdateGapS: TimeInterval = 10
  static let maxBackgroundChainS: TimeInterval = 16 * 3600  // one foreground schedule covers at most two 8-hour cards
  static let dfuResultHoldS: TimeInterval = 15              // brief terminal state after dfuDone/dfuFailed
  static let dfuProgressMinStep = 5                         // minimum % step for throttled OTA refreshes
  static let dfuProgressMinGapS: TimeInterval = 2

  static let maxDisplayTitleChars = 60
  static let maxDisplayBodyChars = 280

  private static let shellTexts: Set<String> = [
    "无", "暂无", "无内容", "无摘要", "none", "n/a", "null", "empty",
  ]

  /// Normalizes single-line whitespace, rejects placeholder/punctuation-only shells, and enforces optional length caps.
  static func cleanSummaryText(_ raw: String?, maxChars: Int = Int.max) -> String? {
    guard let raw else { return nil }
    let collapsed = raw
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
    guard !collapsed.isEmpty else { return nil }
    if shellTexts.contains(collapsed.lowercased()) { return nil }
    let hasContentScalar = collapsed.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    guard hasContentScalar else { return nil }
    if collapsed.count <= maxChars { return collapsed }
    let cut = String(collapsed.prefix(max(1, maxChars - 1))).trimmingCharacters(in: .whitespaces)
    return cut + "…"
  }

  /// Preserves explicit newlines in server-rendered display bodies while enforcing strict length caps.
  static func cleanDisplayBody(_ raw: String?, maxChars: Int = maxDisplayBodyChars) -> String? {
    guard let raw else { return nil }
    let lines = raw
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map { line in
        line.components(separatedBy: CharacterSet.whitespaces.union(.controlCharacters))
          .filter { !$0.isEmpty }
          .joined(separator: " ")
      }
      .filter { !$0.isEmpty }
    guard !lines.isEmpty else { return nil }
    let joined = lines.joined(separator: "\n")
    if shellTexts.contains(joined.lowercased()) { return nil }
    let hasContentScalar = joined.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    guard hasContentScalar else { return nil }
    if joined.count <= maxChars { return joined }
    let cut = String(joined.prefix(max(1, maxChars - 1))).trimmingCharacters(in: .whitespacesAndNewlines)
    return cut + "…"
  }

  /// Lowercase hex encoding for ActivityKit APNs push tokens.
  static func hexToken(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
  }

  /// Hardware OTA activities (`mode == .updating`) must NEVER subscribe to or report `apns_live_update` tokens,
  /// preventing remote summary pushes from targeting or overwriting an active firmware transfer.
  static func shouldObserveUpdateToken(mode: GlanceMode) -> Bool {
    mode != .updating
  }

  /// True when switching between a push-capable live summary activity and a strictly local `.updating` (OTA/DFU)
  /// activity. Reusing the existing activity in-place would leak an `apns_live_update` token into OTA or lose push
  /// capability when returning to live summary.
  static func needsActivityReplacement(existingMode: GlanceMode?, targetMode: GlanceMode) -> Bool {
    guard let existingMode else { return false }
    return (existingMode == .updating) != (targetMode == .updating)
  }

  /// True when the activity state was issued locally by Runner with a non-empty owner key and a session
  /// generation (as opposed to an unauthenticated remote APNs push carrying neither stamp).
  static func hasLocalSessionStamp(_ state: GlanceState) -> Bool {
    guard let owner = state.ownerKey?.trimmingCharacters(in: .whitespacesAndNewlines),
          !owner.isEmpty,
          state.sessionGen != nil else { return false }
    return true
  }

  /// Seconds remaining until `state.talk.staleAfter` expires (`0` when already expired, `nil` when not applicable).
  static func expiryCleanupDelay(state: GlanceState?, nowSec: Int64) -> TimeInterval? {
    guard let state, state.mode != .updating, let talk = state.talk,
          let staleAfter = talk.staleAfter, staleAfter > 0 else { return nil }
    return max(0, TimeInterval(staleAfter - nowSec))
  }

  /// Returns the live summary to render only when the activity is not `.updating`, not stale, not expired,
  /// and authorized for the current session:
  /// - When `session` is present, strict `matchesSession` validation always applies.
  /// - When `requireSession` is true and `session == nil`:
  ///   - With a real shared App Group container (`hasSharedContainer == true`), missing/corrupt shared session
  ///     fails closed (`nil`, P1-1b).
  ///   - Without a shared App Group container (`hasSharedContainer == false`), the Widget Extension cannot read
  ///     Runner's sandboxed `UserDefaults.standard`: allow locally stamped Runner activities (`ownerKey` +
  ///     `sessionGen`, immediately torn down by Runner on logout/switch/toggle-off), while keeping remote
  ///     unstamped APNs pushes strictly fail-closed (`nil`).
  static func activeDisplayTalk(_ state: GlanceState, stale: Bool, nowSec: Int64,
                                session: SessionScope? = nil,
                                requireSession: Bool = false,
                                hasSharedContainer: Bool = true) -> GlanceTalk? {
    guard state.mode != .updating, let talk = state.talk,
          talk.isDisplayableLiveSummary(stale: stale, nowSec: nowSec) else { return nil }
    if let session {
      let isRemote = !hasLocalSessionStamp(state)
      guard matchesSession(state, scope: session, isRemote: isRemote) else { return nil }
      return talk
    }
    if requireSession {
      if hasSharedContainer { return nil }
      guard hasLocalSessionStamp(state) else { return nil }
      if let tOwner = talk.ownerKey?.trimmingCharacters(in: .whitespacesAndNewlines),
         !tOwner.isEmpty,
         let sOwner = state.ownerKey?.trimmingCharacters(in: .whitespacesAndNewlines),
         tOwner != sOwner {
        return nil
      }
    }
    return talk
  }

  /// True when a suspended Live Activity carries a stale/expired/wrong-owner/missing-session/invalid summary
  /// whose content must be hidden.
  static func isHiddenStaleSummary(_ state: GlanceState, stale: Bool, nowSec: Int64,
                                   session: SessionScope? = nil,
                                   requireSession: Bool = false,
                                   hasSharedContainer: Bool = true) -> Bool {
    state.mode != .updating && state.talk != nil &&
      activeDisplayTalk(state, stale: stale, nowSec: nowSec, session: session,
                        requireSession: requireSession, hasSharedContainer: hasSharedContainer) == nil
  }

  /// Strict on-demand Live Activity gate:
  /// - Hardware OTA (`mode == .updating`) stays enabled on the shared base.
  /// - Generic "recording/idle" Live Activities are suppressed; only a non-expired finalized conversation
  ///   summary (`talk.hasLiveSummary`) is shown, and only while `glanceEnabled` is true.
  static func shouldShowLiveActivity(state: GlanceState?, glanceEnabled: Bool, nowSec: Int64, stale: Bool = false) -> Bool {
    guard let state else { return false }
    if state.mode == .updating { return true }
    guard glanceEnabled, let talk = state.talk, talk.isDisplayableLiveSummary(stale: stale, nowSec: nowSec) else { return false }
    return true
  }

  /// Account, server, generation and monotonic clear floor binding for Live Activity ownership checks (P1-1).
  struct SessionScope: Codable, Equatable {
    var ownerKey: String
    var server: String?
    var accountId: String?
    var generation: UInt64
    var floorSec: Int64
  }

  static func normalizeServer(_ raw: String?) -> String? {
    guard let raw else { return nil }
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while s.hasSuffix("/") { s.removeLast() }
    return s.isEmpty ? nil : s
  }

  /// Verifies that a local or remote Live Activity state belongs to the active session and predates neither
  /// the latest account/server switch nor an explicit clear/logout (P1-1).
  static func matchesSession(_ state: GlanceState, scope: SessionScope, isRemote: Bool) -> Bool {
    if state.mode == .updating { return true }
    guard !scope.ownerKey.isEmpty else { return false }
    if let stOwner = state.ownerKey, !stOwner.isEmpty, stOwner != scope.ownerKey { return false }
    if let stGen = state.sessionGen, stGen != scope.generation { return false }
    if let talk = state.talk {
      if let tOwner = talk.ownerKey?.trimmingCharacters(in: .whitespacesAndNewlines),
         !tOwner.isEmpty, tOwner != scope.ownerKey {
        return false
      }
      if let tServer = normalizeServer(talk.server),
         let sServer = normalizeServer(scope.server),
         tServer != sServer {
        return false
      }
      if let tAcc = talk.accountId?.trimmingCharacters(in: .whitespacesAndNewlines), !tAcc.isEmpty {
        let sAcc = scope.accountId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if sAcc.isEmpty || tAcc != sAcc { return false }
      }
    }
    if isRemote && scope.floorSec > 0 {
      let ts = state.talk?.updatedAt ?? 0
      if ts <= scope.floorSec { return false }
    }
    return true
  }

  /// Resolve what Live Activity content should remain active, preserving a valid non-stale remote APNs Push-to-Start
  /// summary when local upload memory has no newer summary, while immediately dismissing on privacy off, stale,
  /// expiry, or mismatched account/server/generation/floor (P1-1).
  static func resolveLiveSummaryState(localState: GlanceState?, existingRemoteState: GlanceState?,
                                      existingRemoteStale: Bool = false,
                                      glanceEnabled: Bool, nowSec: Int64,
                                      session: SessionScope? = nil) -> GlanceState? {
    if let local = localState, local.mode == .updating { return local }
    guard glanceEnabled else { return nil }
    let localCandidate: GlanceState? = {
      guard let local = localState else { return nil }
      if let session, !matchesSession(local, scope: session, isRemote: false) { return nil }
      return local
    }()
    let localValid = shouldShowLiveActivity(state: localCandidate, glanceEnabled: true, nowSec: nowSec, stale: false)
    let remoteCandidate: GlanceState? = {
      guard let remote = existingRemoteState, remote.mode != .updating else { return nil }
      if let session, !matchesSession(remote, scope: session, isRemote: true) { return nil }
      return remote
    }()
    let remoteValid = shouldShowLiveActivity(state: remoteCandidate, glanceEnabled: true, nowSec: nowSec, stale: existingRemoteStale)
    if localValid && remoteValid {
      let localUpdated = localCandidate?.talk?.updatedAt ?? 0
      let remoteUpdated = remoteCandidate?.talk?.updatedAt ?? 0
      return remoteUpdated > localUpdated ? remoteCandidate : localCandidate
    }
    if localValid { return localCandidate }
    if remoteValid { return remoteCandidate }
    return nil
  }

  /// Active DFU stage to show in the Live Activity, or nil when no update is running or holding its terminal state.
  static func dfuStage(busy: Bool, code: String?, endedAtMs: Int64?, connected: Bool, nowMs: Int64) -> GlanceDfuStage? {
    if busy {
      switch code {
      case "connecting": return .connecting
      case "dfuRebooting": return .rebooting
      case "dfuStarting": return .starting
      case "dfuProgress": return .uploading
      case "dfuDone": return .done
      case "dfuFailed", "dfuAborted": return .failed
      default: return .preparing
      }
    }
    guard let code, let endedAtMs else { return nil }
    let elapsedMs = nowMs - endedAtMs
    guard elapsedMs >= 0 && Double(elapsedMs) < dfuResultHoldS * 1000 else { return nil }
    switch code {
    case "dfuDone": return connected ? nil : .done
    case "dfuFailed", "dfuAborted": return .failed
    default: return nil
    }
  }

  /// Whether a DFU percentage update should trigger an urgent Live Activity refresh.
  static func shouldPushDfuProgress(pct: Int, lastPct: Int?, now: Date, lastPush: Date) -> Bool {
    let p = max(0, min(100, pct))
    guard let rawPrev = lastPct else { return true }
    let prev = max(0, min(100, rawPrev))
    if p == prev { return false }
    if p >= 100 { return true }
    let elapsed = now.timeIntervalSince(lastPush)
    guard elapsed >= dfuProgressMinGapS else { return false }
    return abs(p - prev) >= dfuProgressMinStep || elapsed >= minUpdateGapS
  }

  /// Linear progress fraction (0...1) for Lock Screen / Expanded Dynamic Island during `.updating`; nil on `.failed`.
  static func dfuProgressFraction(stage: GlanceDfuStage?, pct: Int?) -> Double? {
    switch stage {
    case .preparing, .connecting, .rebooting, .starting, nil: return 0.0
    case .uploading: return Double(max(0, min(100, pct ?? 0))) / 100.0
    case .done: return 1.0
    case .failed: return nil
    }
  }

  static func mode(running: Bool, source: String, connected: Bool, hwRecording: Bool?, pausedUntil: Int64, now: Int64,
                   dfuStage: GlanceDfuStage? = nil) -> GlanceMode? {
    if dfuStage != nil { return .updating }
    guard running else { return nil }
    let ble = source == "ble"
    if !ble { return .recording }
    if !connected { return .away }
    if pausedUntil > now { return .paused }
    if hwRecording == false { return .idle }
    return .recording
  }

  /// Audio/sync seconds still on the recorder. A bean reports `owedS` directly (or `stuckS` when it gave up on closed
  /// files); an LR board reports remaining KB and transfer ETA (when ETA is not measured yet, estimate at ~2.5 KB/s
  /// ~= 20 kbps Opus so a tiny routine sync never trips the backlog threshold).
  static func behindSeconds(owedS: Int, stuckS: Int = 0, leftKb: Int64, etaS: Int) -> Int {
    if owedS > 0 { return owedS }
    if leftKb > 0 {
      if etaS > 0 { return etaS }
      return Int(leftKb * 2 / 5)
    }
    if stuckS > 0 { return stuckS }
    return 0
  }

  /// The upload or sync problem the card must show: a refusal or halt is blocked, repeated failures are failing, a
  /// stalled catch-up is stalled, and a genuinely high backlog (recorder >= backlogBehindS or phone queue waiting >=
  /// pendingBacklogAgeS) is backlog. Routine small sync buffers stay calm (nil).
  static func uploadIssue(noteCode: String?, fails: Int, haltedAt: Int64, pending: Int, pendingAgeS: Int,
                          behindS: Int, syncStalled: Bool = false, behindDeferred: Bool = false,
                          backlogBehindS: Int = GlanceModel.backlogBehindS,
                          pendingBacklogAgeS: Int = GlanceModel.pendingBacklogAgeS) -> GlanceIssue? {
    if haltedAt > 0 { return .blocked }
    switch noteCode {
    case "uploadUnauthorized", "uploadForbidden", "uploadIdentityChanged", "uploadRefused", "endFailed", "archiveFailed", "rejected": return .blocked
    default: break
    }
    if fails >= uploadFailThreshold { return .failing }
    if syncStalled { return .stalled }
    if warnsBehind(behindS, deferred: behindDeferred, thresholdS: backlogBehindS) || (pending > 0 && pendingAgeS >= pendingBacklogAgeS) { return .backlog }
    if noteCode == "uploadFailed" && fails == 1 { return nil }
    return nil
  }

  /// A recorder backlog is worth a warning only when it is high and the recorder is not holding it on purpose.
  static func warnsBehind(_ behindS: Int, deferred: Bool, thresholdS: Int = GlanceModel.backlogBehindS) -> Bool {
    !deferred && behindS >= thresholdS
  }

  static func severity(mode: GlanceMode, battery: Int?, uploadIssue: GlanceIssue?, behindS: Int,
                       behindDeferred: Bool = false, dfuStage: GlanceDfuStage? = nil,
                       lowBatteryPct: Int = GlanceModel.lowBattery,
                       backlogBehindS: Int = GlanceModel.backlogBehindS,
                       behindWarn: Bool? = nil) -> GlanceSeverity {
    if mode == .updating {
      switch dfuStage {
      case .done: return .normal
      case .failed: return .alert
      default: return .attention
      }
    }
    var level = GlanceSeverity.normal
    switch mode {
    case .away, .idle: level = .alert
    case .paused: level = max(level, .attention)
    case .recording, .updating: break
    }
    if let battery, battery <= lowBatteryPct { level = max(level, .attention) }
    if behindWarn ?? warnsBehind(behindS, deferred: behindDeferred, thresholdS: backlogBehindS) { level = max(level, .attention) }
    switch uploadIssue {
    case .blocked, .failing: level = max(level, .alert)
    case .stalled, .backlog: level = max(level, .attention)
    case nil: break
    }
    return level
  }

  /// Whether the compact presentation needs to shout: any alert or attention state does.
  static func needsAttention(mode: GlanceMode, battery: Int?, uploadIssue: GlanceIssue?, behindS: Int,
                             behindDeferred: Bool = false, dfuStage: GlanceDfuStage? = nil,
                             lowBatteryPct: Int = GlanceModel.lowBattery,
                             backlogBehindS: Int = GlanceModel.backlogBehindS) -> Bool {
    severity(mode: mode, battery: battery, uploadIssue: uploadIssue, behindS: behindS,
             behindDeferred: behindDeferred, dfuStage: dfuStage,
             lowBatteryPct: lowBatteryPct, backlogBehindS: backlogBehindS) != .normal
  }

  static func modeSymbol(mode: GlanceMode, source: String, dfuStage: GlanceDfuStage? = nil) -> String {
    switch mode {
    case .paused: return "pause.fill"
    case .away: return "antenna.radiowaves.left.and.right.slash"
    case .idle: return "mic.slash.fill"
    case .recording: return source == "ble" ? "waveform" : "mic.fill"
    case .updating:
      switch dfuStage {
      case .done: return "checkmark.circle.fill"
      case .failed: return "exclamationmark.triangle.fill"
      default: return "arrow.down.circle.fill"
      }
    }
  }

  static func batterySymbol(_ p: Int) -> String {
    if p >= 88 { return "battery.100" }
    if p >= 63 { return "battery.75" }
    if p >= 38 { return "battery.50" }
    if p >= 13 { return "battery.25" }
    return "battery.0"
  }

  /// Unified compact and minimal Dynamic Island presentation for `s`.
  static func islandSpec(_ s: GlanceState, stale: Bool = false,
                         nowSec: Int64 = Int64(Date().timeIntervalSince1970),
                         session: SessionScope? = nil,
                         requireSession: Bool = false,
                         hasSharedContainer: Bool = true) -> GlanceIslandSpec {
    let sev = severity(mode: s.mode, battery: s.battery, uploadIssue: s.uploadIssue, behindS: s.behindS,
                       behindDeferred: s.behindDeferred, dfuStage: s.dfuStage,
                       lowBatteryPct: s.lowBatteryPct, backlogBehindS: s.backlogBehindS,
                       behindWarn: s.behindWarn)
    if s.mode == .updating {
      let sym = modeSymbol(mode: .updating, source: s.source, dfuStage: s.dfuStage)
      let trailing: GlanceCompactTrailing
      switch s.dfuStage {
      case .done: trailing = .updateDone
      case .failed: trailing = .updateFailed
      case .uploading: trailing = .updating(s.dfuPct.map { max(0, min(100, $0)) })
      default: trailing = .updating(nil)
      }
      return GlanceIslandSpec(severity: sev, leadingSymbol: sym, minimalSymbol: sym, trailing: trailing)
    }
    if let talk = activeDisplayTalk(s, stale: stale, nowSec: nowSec, session: session,
                                    requireSession: requireSession, hasSharedContainer: hasSharedContainer) {
      return GlanceIslandSpec(
        severity: .normal,
        leadingSymbol: "text.bubble.fill",
        minimalSymbol: "text.bubble.fill",
        trailing: .liveSummary(title: talk.effectiveTitle, people: talk.effectiveSpeakerCount))
    }
    if isHiddenStaleSummary(s, stale: stale, nowSec: nowSec, session: session,
                            requireSession: requireSession, hasSharedContainer: hasSharedContainer) {
      return GlanceIslandSpec(
        severity: .normal,
        leadingSymbol: "waveform",
        minimalSymbol: "waveform",
        trailing: .hiddenSummary)
    }
    if s.mode == .away {
      let sym = modeSymbol(mode: .away, source: s.source)
      return GlanceIslandSpec(severity: sev, leadingSymbol: sym, minimalSymbol: sym, trailing: .alert(.away))
    }
    if let issue = s.uploadIssue, issue == .blocked || issue == .failing {
      return GlanceIslandSpec(severity: sev, leadingSymbol: "exclamationmark",
                              minimalSymbol: "exclamationmark.triangle.fill",
                              trailing: .alert(issue == .blocked ? .blocked : .failing))
    }
    if s.mode == .idle {
      let sym = modeSymbol(mode: .idle, source: s.source)
      return GlanceIslandSpec(severity: sev, leadingSymbol: sym, minimalSymbol: sym, trailing: .alert(.idle))
    }
    if s.mode == .paused {
      let sym = modeSymbol(mode: .paused, source: s.source)
      return GlanceIslandSpec(severity: sev, leadingSymbol: sym, minimalSymbol: sym, trailing: .alert(.paused))
    }
    if s.uploadIssue == .stalled {
      return GlanceIslandSpec(severity: sev, leadingSymbol: "exclamationmark",
                              minimalSymbol: "exclamationmark.triangle.fill",
                              trailing: .alert(.stalled))
    }
    if s.uploadIssue == .backlog || (s.behindWarn ?? warnsBehind(s.behindS, deferred: s.behindDeferred, thresholdS: s.backlogBehindS)) {
      return GlanceIslandSpec(severity: sev, leadingSymbol: "exclamationmark",
                              minimalSymbol: "exclamationmark.triangle.fill",
                              trailing: .alert(.backlog))
    }
    if let b = s.battery, b <= s.lowBatteryPct {
      let sym = batterySymbol(b)
      return GlanceIslandSpec(severity: sev, leadingSymbol: sym, minimalSymbol: sym, trailing: .lowBattery(b))
    }
    let sym = modeSymbol(mode: s.mode, source: s.source)
    let trailing: GlanceCompactTrailing
    if s.todayS > 0 {
      trailing = .today(s.todayS)
    } else if let b = s.battery {
      trailing = .battery(b)
    } else {
      trailing = .recording
    }
    return GlanceIslandSpec(severity: sev, leadingSymbol: sym, minimalSymbol: sym, trailing: trailing)
  }

  /// Status chips for Lock Screen and Expanded Dynamic Island, sharing thresholds with `uploadIssue` and `severity`.
  static func chipKinds(_ s: GlanceState, stale: Bool) -> [GlanceChipKind] {
    if s.mode == .updating {
      return stale ? [.stale] : []
    }
    var out: [GlanceChipKind] = []
    if let issue = s.uploadIssue, issue == .blocked || issue == .failing {
      out.append(issue == .blocked ? .uploadBlocked : .uploadFailing)
    }
    if let b = s.battery {
      out.append(.battery(b, low: b <= s.lowBatteryPct))
    }
    if stale {
      out.append(.stale)
    }
    let recWarn = s.behindWarn ?? warnsBehind(s.behindS, deferred: s.behindDeferred, thresholdS: s.backlogBehindS)
    let queueWarn = s.pendingWarn ?? (s.pendingPieces > 0 && s.pendingAgeS >= s.pendingBacklogAgeS)
    if s.uploadIssue == .stalled {
      out.append(.syncStalled(behindS: s.behindS))
    } else if s.behindS >= syncProgressMinS || recWarn {
      out.append(.recorderSync(behindS: s.behindS, warn: recWarn))
    }
    if queueWarn {
      out.append(.phoneQueue(pieces: s.pendingPieces, ageS: s.pendingAgeS))
    } else if s.uploadIssue == .backlog && !recWarn {
      out.append(.phoneQueue(pieces: s.pendingPieces, ageS: s.pendingAgeS))
    }
    return out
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

/// In-memory 今日已录 ledger. Supports both legacy duration-only entries and timestamped `[startMs, endMs)`
/// intervals deduplicated via time-interval union across concurrent recording devices so phone mic + multiple
/// hardware devices recording simultaneously never double-count today's duration.
struct TodayLedger: Equatable {
  struct Interval: Equatable {
    var startMs: Int64
    var endMs: Int64
  }

  var live: [String: Double] = [:]
  var deleted: [String: Double] = [:]
  var seenLive: Set<String> = []
  var deletedSeen: Set<String> = []
  var durations: [String: Double] = [:]
  var liveIntervalsByName: [String: [(day: String, interval: Interval)]] = [:]
  var deletedIntervals: [String: [Interval]] = [:]

  static func == (lhs: TodayLedger, rhs: TodayLedger) -> Bool {
    lhs.live == rhs.live && lhs.deleted == rhs.deleted && lhs.seenLive == rhs.seenLive
      && lhs.deletedSeen == rhs.deletedSeen && lhs.durations == rhs.durations
      && lhs.deletedIntervals == rhs.deletedIntervals
  }

  static func mergeIntervals(_ raw: [Interval]) -> [Interval] {
    let valid = raw.filter { $0.endMs > $0.startMs }.sorted {
      $0.startMs != $1.startMs ? $0.startMs < $1.startMs : $0.endMs < $1.endMs
    }
    guard var cur = valid.first else { return [] }
    var merged: [Interval] = []
    for next in valid.dropFirst() {
      if next.startMs <= cur.endMs {
        if next.endMs > cur.endMs { cur.endMs = next.endMs }
      } else {
        merged.append(cur)
        cur = next
      }
    }
    merged.append(cur)
    return merged
  }

  static func intervalSeconds(_ merged: [Interval]) -> Double {
    Double(merged.reduce(Int64(0)) { $0 + ($1.endMs - $1.startMs) }) / 1000.0
  }

  private static func splitByDay(startMs: Int64, seconds: Double, calendar: GlanceDay) -> [(day: String, interval: Interval)] {
    let durMs = Int64((seconds * 1000.0).rounded())
    guard startMs > 0, durMs > 0 else { return [] }
    let endMs = startMs + durMs
    var out: [(String, Interval)] = []
    var cursor = startMs
    while cursor < endMs {
      let key = calendar.key(cursor)
      let bounds = calendar.bounds(cursor)
      let segEnd = min(endMs, bounds.end)
      if segEnd > cursor { out.append((key, Interval(startMs: cursor, endMs: segEnd))) }
      if bounds.end <= cursor { break }
      cursor = segEnd
    }
    return out
  }

  mutating func addLive(name: String, day: String, seconds: Double) {
    guard seconds > 0, !seenLive.contains(name), !deletedSeen.contains(name) else { return }
    seenLive.insert(name)
    durations[name] = seconds
    live[day, default: 0] += seconds
  }

  mutating func addLiveSpan(name: String, startMs: Int64, seconds: Double, calendar: GlanceDay = GlanceDay()) {
    guard seconds > 0, !seenLive.contains(name), !deletedSeen.contains(name) else { return }
    let spans = Self.splitByDay(startMs: startMs, seconds: seconds, calendar: calendar)
    guard !spans.isEmpty else { return }
    seenLive.insert(name)
    durations[name] = seconds
    liveIntervalsByName[name] = spans
  }

  /// A piece about to be deleted from the queue after upload (saving off): move its seconds to the persisted per-day
  /// totals. A piece from yesterday only changes yesterday's bucket.
  mutating func delete(name: String, day: String, seconds: Double) {
    guard seconds > 0, !deletedSeen.contains(name) else { return }
    if let spans = liveIntervalsByName.removeValue(forKey: name) {
      seenLive.remove(name)
      deletedSeen.insert(name)
      durations[name] = seconds
      for (d, iv) in spans {
        var list = deletedIntervals[d] ?? []
        list.append(iv)
        deletedIntervals[d] = Self.mergeIntervals(list)
      }
      return
    }
    if seenLive.remove(name) != nil {
      live[day] = max(0, (live[day] ?? 0) - seconds)
    }
    deletedSeen.insert(name)
    durations[name] = seconds
    deleted[day, default: 0] += seconds
  }

  mutating func deleteSpan(name: String, startMs: Int64, seconds: Double, calendar: GlanceDay = GlanceDay()) {
    guard seconds > 0, !deletedSeen.contains(name) else { return }
    let spans = liveIntervalsByName.removeValue(forKey: name) ?? Self.splitByDay(startMs: startMs, seconds: seconds, calendar: calendar)
    seenLive.remove(name)
    deletedSeen.insert(name)
    durations[name] = seconds
    for (d, iv) in spans {
      var list = deletedIntervals[d] ?? []
      list.append(iv)
      deletedIntervals[d] = Self.mergeIntervals(list)
    }
  }

  mutating func restore(deleted values: [String: Double]) {
    var filtered: [String: Double] = [:]
    for (k, v) in values where v > 0 {
      filtered[k] = v
    }
    deleted = filtered
  }

  mutating func restore(deletedIntervals raw: [String: [[Int64]]]) {
    var restored: [String: [Interval]] = [:]
    for (k, pairs) in raw {
      let ivs = pairs.compactMap { $0.count >= 2 ? Interval(startMs: $0[0], endMs: $0[1]) : nil }
      let merged = Self.mergeIntervals(ivs)
      if !merged.isEmpty {
        restored[k] = merged
      }
    }
    deletedIntervals = restored
  }

  func persistedLegacyDeleted() -> [String: Double] {
    deleted.filter { $0.value > 0 }
  }

  func persistedDeletedIntervals() -> [String: [[Int64]]] {
    deletedIntervals.mapValues { $0.map { [$0.startMs, $0.endMs] } }
  }

  func persistedDeletedTotals() -> [String: Double] {
    var out = deleted
    for (k, list) in deletedIntervals {
      let sec = Self.intervalSeconds(list)
      if sec > 0 { out[k, default: 0] += sec }
    }
    return out
  }

  mutating func pruneDeleted(keepLast days: Int = 7) {
    let allDays = Set(deleted.keys).union(deletedIntervals.keys)
    let keep = Set(allDays.sorted().suffix(days))
    deleted = deleted.filter { keep.contains($0.key) }
    deletedIntervals = deletedIntervals.filter { keep.contains($0.key) }
  }

  func seconds(day: String) -> Double {
    var intervals = deletedIntervals[day] ?? []
    for spans in liveIntervalsByName.values {
      for (d, iv) in spans where d == day {
        intervals.append(iv)
      }
    }
    let unionSec = Self.intervalSeconds(Self.mergeIntervals(intervals))
    return unionSec + (live[day] ?? 0) + (deleted[day] ?? 0)
  }
}

/// App Group bridge persisting the active `GlanceModel.SessionScope` so the LiveActivity widget extension
/// verifies ownership directly in Lock Screen / Dynamic Island views even while Runner is suspended (P1-1b).
enum GlanceSessionStore {
  static let key = "alldayrec.glance.session.v1"
  static let infoPlistKey = "LRAppGroupID"

  static func configuredAppGroupId(bundle: Bundle = .main) -> String? {
    guard let raw = bundle.object(forInfoDictionaryKey: infoPlistKey) as? String else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("$(") else { return nil }
    return trimmed
  }

  private static func defaultContainerURL(for group: String) -> URL? {
    #if canImport(Darwin)
    return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    #else
    return nil
    #endif
  }

  /// True only when an App Group ID is configured AND the signed binary actually has access to its shared
  /// container (`containerURL != nil`), preventing false positives when Info.plist carries an ID without the
  /// `com.apple.security.application-groups` entitlement.
  static func hasSharedContainer(
    appGroupId: String? = configuredAppGroupId(),
    containerURL: (String) -> URL? = defaultContainerURL(for:)
  ) -> Bool {
    guard let group = appGroupId?.trimmingCharacters(in: .whitespacesAndNewlines),
          !group.isEmpty, !group.contains("$(") else { return false }
    return containerURL(group) != nil
  }

  static func sharedDefaults(
    appGroupId: String? = configuredAppGroupId(),
    containerURL: (String) -> URL? = defaultContainerURL(for:)
  ) -> UserDefaults {
    if let group = appGroupId?.trimmingCharacters(in: .whitespacesAndNewlines),
       !group.isEmpty, !group.contains("$("),
       containerURL(group) != nil,
       let shared = UserDefaults(suiteName: group) {
      return shared
    }
    return .standard
  }

  static func save(_ scope: GlanceModel.SessionScope, defaults: UserDefaults = sharedDefaults()) {
    guard let data = try? JSONEncoder().encode(scope) else { return }
    defaults.set(data, forKey: key)
  }

  static func load(defaults: UserDefaults = sharedDefaults()) -> GlanceModel.SessionScope? {
    guard let data = defaults.data(forKey: key) else { return nil }
    return try? JSONDecoder().decode(GlanceModel.SessionScope.self, from: data)
  }

  static func clear(defaults: UserDefaults = sharedDefaults()) {
    defaults.removeObject(forKey: key)
  }
}
