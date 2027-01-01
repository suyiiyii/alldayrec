// Shared home & lock-screen widget snapshot model, App Group store, deep links, and toggle evaluator.
// Foundation-only so Runner, LiveActivity extension, and host LiveCheck all compile the exact same logic.
import Foundation

/// Recording state rendered by Small / Medium / Large and iOS Lock Screen widgets.
enum WidgetRecordingState: String, Codable, Equatable {
  case recording
  case paused
  case idle
  case disconnected
  case stopped
  case signedOut
}

/// Abnormal-only alert rendered only when battery is low/anomalous or upload/sync backlog is severe.
enum WidgetAnomaly: Equatable {
  case lowBattery(Int)
  case chargeAnomaly
  case uploadBlocked
  case uploadFailing
  case recorderBacklog(minutes: Int)
  case phoneBacklog(pieces: Int, minutes: Int)
}

/// One conversation row stored in the shared widget snapshot.
struct WidgetConversationItem: Codable, Hashable, Identifiable {
  var id: String
  var title: String
  var summary: String
  var speakers: [String]
  var speakerCount: Int
  var updatedAtMs: Int64
  var ongoing: Bool

  init(
    id: String,
    title: String,
    summary: String = "",
    speakers: [String] = [],
    speakerCount: Int = 0,
    updatedAtMs: Int64 = 0,
    ongoing: Bool = false
  ) {
    self.id = id
    self.title = title
    self.summary = summary
    self.speakers = speakers
    self.speakerCount = max(speakerCount, speakers.count)
    self.updatedAtMs = updatedAtMs
    self.ongoing = ongoing
  }

  enum CodingKeys: String, CodingKey {
    case id, title, summary, speakers, speakerCount, updatedAtMs, ongoing
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
    title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
    summary = (try? c.decodeIfPresent(String.self, forKey: .summary)) ?? ""
    speakers = (try? c.decodeIfPresent([String].self, forKey: .speakers)) ?? []
    let decodedCount = (try? c.decodeIfPresent(Int.self, forKey: .speakerCount)) ?? 0
    speakerCount = max(decodedCount, speakers.count)
    updatedAtMs = (try? c.decodeIfPresent(Int64.self, forKey: .updatedAtMs)) ?? 0
    ongoing = (try? c.decodeIfPresent(Bool.self, forKey: .ongoing)) ?? false
  }

  var effectiveTitle: String? { WidgetSnapshot.cleanText(title) }
  var effectiveSummary: String? { WidgetSnapshot.cleanText(summary) }

  var effectiveSpeakers: [String] {
    var seen = Set<String>()
    var out: [String] = []
    for raw in speakers {
      let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleaned.isEmpty, cleaned != "S?", !seen.contains(cleaned) else { continue }
      seen.insert(cleaned)
      out.append(cleaned)
    }
    return out
  }

  var effectiveSpeakerCount: Int {
    max(speakerCount, effectiveSpeakers.count)
  }

  var deepLinkURL: URL? {
    if let u = WidgetLink.conversationURL(id: id) { return u }
    return WidgetLink.liveURL
  }
}

/// Canonical `v: 1` snapshot shared across Dart, iOS WidgetKit, and Android AppWidget.
struct WidgetSnapshot: Codable, Hashable {
  static let schemaVersion = 1
  static let feedbackTtlMs: Int64 = 30_000

  var v: Int
  var signedIn: Bool
  var updatedAtMs: Int64
  var recordingState: WidgetRecordingState
  var source: String
  var deviceKind: String
  var deviceName: String?
  var connected: Bool
  var todaySeconds: Int
  var lowBattery: Bool
  var batteryPercent: Int?
  var chargeAnomaly: Bool
  var backlogSevere: Bool
  var backlogCode: String?
  var backlogMinutes: Int
  var backlogPieces: Int
  var actionFeedback: String?
  var actionFeedbackAtMs: Int64
  var current: WidgetConversationItem?
  var recent: [WidgetConversationItem]

  init(
    v: Int = schemaVersion,
    signedIn: Bool,
    updatedAtMs: Int64 = 0,
    recordingState: WidgetRecordingState,
    source: String = "mic",
    deviceKind: String = "mic",
    deviceName: String? = nil,
    connected: Bool = false,
    todaySeconds: Int = 0,
    lowBattery: Bool = false,
    batteryPercent: Int? = nil,
    chargeAnomaly: Bool = false,
    backlogSevere: Bool = false,
    backlogCode: String? = nil,
    backlogMinutes: Int = 0,
    backlogPieces: Int = 0,
    actionFeedback: String? = nil,
    actionFeedbackAtMs: Int64 = 0,
    current: WidgetConversationItem? = nil,
    recent: [WidgetConversationItem] = []
  ) {
    self.v = v
    self.signedIn = signedIn
    self.updatedAtMs = updatedAtMs
    self.recordingState = recordingState
    self.source = source
    self.deviceKind = deviceKind
    self.deviceName = deviceName
    self.connected = connected
    self.todaySeconds = max(0, todaySeconds)
    self.lowBattery = lowBattery
    self.batteryPercent = batteryPercent
    self.chargeAnomaly = chargeAnomaly
    self.backlogSevere = backlogSevere
    self.backlogCode = backlogCode
    self.backlogMinutes = max(0, backlogMinutes)
    self.backlogPieces = max(0, backlogPieces)
    self.actionFeedback = actionFeedback
    self.actionFeedbackAtMs = actionFeedbackAtMs
    self.current = current
    self.recent = recent
  }

  /// Empty signed-out snapshot guaranteeing zero residual titles, summaries, or account metadata.
  static func signedOut(updatedAtMs: Int64 = 0) -> WidgetSnapshot {
    WidgetSnapshot(
      signedIn: false,
      updatedAtMs: updatedAtMs,
      recordingState: .signedOut,
      source: "mic",
      deviceKind: "mic",
      deviceName: nil,
      connected: false,
      todaySeconds: 0,
      lowBattery: false,
      batteryPercent: nil,
      chargeAnomaly: false,
      backlogSevere: false,
      backlogCode: nil,
      backlogMinutes: 0,
      backlogPieces: 0,
      actionFeedback: nil,
      actionFeedbackAtMs: 0,
      current: nil,
      recent: []
    )
  }

  enum CodingKeys: String, CodingKey {
    case v, signedIn, updatedAtMs, recordingState, source, deviceKind, deviceName, connected
    case todaySeconds, lowBattery, batteryPercent, chargeAnomaly
    case backlogSevere, backlogCode, backlogMinutes, backlogPieces
    case actionFeedback, actionFeedbackAtMs, current, recent
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = (try? c.decodeIfPresent(Int.self, forKey: .v)) ?? Self.schemaVersion
    let decodedSignedIn = (try? c.decodeIfPresent(Bool.self, forKey: .signedIn)) ?? false
    updatedAtMs = (try? c.decodeIfPresent(Int64.self, forKey: .updatedAtMs)) ?? 0
    if !decodedSignedIn {
      self = .signedOut(updatedAtMs: updatedAtMs)
      return
    }
    signedIn = true
    let rawState = (try? c.decodeIfPresent(String.self, forKey: .recordingState)) ?? WidgetRecordingState.stopped.rawValue
    recordingState = WidgetRecordingState(rawValue: rawState) ?? .stopped
    let rawSource = (try? c.decodeIfPresent(String.self, forKey: .source)) ?? "mic"
    source = rawSource == "ble" ? "ble" : "mic"
    let rawKind = (try? c.decodeIfPresent(String.self, forKey: .deviceKind)) ?? (source == "ble" ? "lr" : "mic")
    deviceKind = ["mic", "lr", "bean"].contains(rawKind) ? rawKind : (source == "ble" ? "lr" : "mic")
    deviceName = (try? c.decodeIfPresent(String.self, forKey: .deviceName)).flatMap {
      let s = $0.trimmingCharacters(in: .whitespacesAndNewlines)
      return s.isEmpty ? nil : s
    }
    connected = (try? c.decodeIfPresent(Bool.self, forKey: .connected)) ?? false
    todaySeconds = max(0, (try? c.decodeIfPresent(Int.self, forKey: .todaySeconds)) ?? 0)
    lowBattery = (try? c.decodeIfPresent(Bool.self, forKey: .lowBattery)) ?? false
    batteryPercent = try? c.decodeIfPresent(Int.self, forKey: .batteryPercent)
    chargeAnomaly = (try? c.decodeIfPresent(Bool.self, forKey: .chargeAnomaly)) ?? false
    backlogSevere = (try? c.decodeIfPresent(Bool.self, forKey: .backlogSevere)) ?? false
    backlogCode = try? c.decodeIfPresent(String.self, forKey: .backlogCode)
    backlogMinutes = max(0, (try? c.decodeIfPresent(Int.self, forKey: .backlogMinutes)) ?? 0)
    backlogPieces = max(0, (try? c.decodeIfPresent(Int.self, forKey: .backlogPieces)) ?? 0)
    actionFeedback = Self.cleanText(try? c.decodeIfPresent(String.self, forKey: .actionFeedback))
    actionFeedbackAtMs = (try? c.decodeIfPresent(Int64.self, forKey: .actionFeedbackAtMs)) ?? 0
    recent = Array(((try? c.decodeIfPresent([WidgetConversationItem].self, forKey: .recent)) ?? []).prefix(5))
    current = (try? c.decodeIfPresent(WidgetConversationItem.self, forKey: .current)) ?? recent.first
  }

  /// Highest-priority anomaly to surface, or `nil` when everything is normal (hidden when normal).
  var anomaly: WidgetAnomaly? {
    guard signedIn else { return nil }
    if backlogSevere {
      switch backlogCode {
      case "uploadBlocked": return .uploadBlocked
      case "uploadFailing": return .uploadFailing
      case "phoneBacklog": return .phoneBacklog(pieces: backlogPieces, minutes: backlogMinutes)
      case "recorderBacklog": return .recorderBacklog(minutes: backlogMinutes)
      default: return .recorderBacklog(minutes: backlogMinutes)
      }
    }
    if lowBattery, let pct = batteryPercent {
      return .lowBattery(pct)
    }
    if chargeAnomaly {
      return .chargeAnomaly
    }
    return nil
  }

  var hasAnomaly: Bool { anomaly != nil }

  var isActivelyRecording: Bool { recordingState == .recording }

  func activeFeedback(nowMs: Int64) -> String? {
    guard let msg = Self.cleanText(actionFeedback) else { return nil }
    if actionFeedbackAtMs > 0 && nowMs - actionFeedbackAtMs > Self.feedbackTtlMs { return nil }
    return msg
  }

  func encode() -> String? {
    guard let data = try? JSONEncoder().encode(self) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func decode(_ raw: String?) -> WidgetSnapshot? {
    guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          let data = raw.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(WidgetSnapshot.self, from: data)
  }

  private static let shellTexts: Set<String> = [
    "无", "暂无", "无内容", "无摘要", "none", "n/a", "null", "empty",
  ]

  static func cleanText(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let collapsed = raw
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
    guard !collapsed.isEmpty else { return nil }
    if shellTexts.contains(collapsed.lowercased()) { return nil }
    let hasContent = collapsed.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    return hasContent ? collapsed : nil
  }
}

/// Deep links emitted by Home Screen and Lock Screen widgets.
enum WidgetLink {
  static let scheme = "alldayrec"
  static let liveURL = URL(string: "\(scheme)://live")!
  static let deviceURL = URL(string: "\(scheme)://device")!
  static let uploadURL = URL(string: "\(scheme)://upload")!
  static let toggleURL = URL(string: "\(scheme)://widget/toggle")!

  static func isValidConversationId(_ id: String) -> Bool {
    guard !id.isEmpty, id != ".", id != ".." else { return false }
    return id.unicodeScalars.allSatisfy { s in
      (s.value >= 48 && s.value <= 57)
        || (s.value >= 65 && s.value <= 90)
        || (s.value >= 97 && s.value <= 122)
        || s.value == 45 || s.value == 46 || s.value == 95
    }
  }

  static func conversationURL(id: String) -> URL? {
    let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
    guard isValidConversationId(trimmed) else { return nil }
    return URL(string: "\(scheme)://conversation/\(trimmed)")
  }

  static func isWidgetToggle(_ url: URL) -> Bool {
    guard url.scheme?.lowercased() == scheme, url.host?.lowercased() == "widget" else { return false }
    let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map { $0.lowercased() }
    return parts == ["toggle"]
  }

  static func primaryURL(for snapshot: WidgetSnapshot) -> URL {
    guard snapshot.signedIn else { return liveURL }
    if let cur = snapshot.current, let u = conversationURL(id: cur.id) { return u }
    if let anomaly = snapshot.anomaly {
      switch anomaly {
      case .uploadBlocked, .uploadFailing, .phoneBacklog: return uploadURL
      case .lowBattery, .chargeAnomaly, .recorderBacklog: return deviceURL
      }
    }
    return snapshot.source == "ble" ? deviceURL : liveURL
  }
}

/// Configurable App Group store shared between Runner and the LiveActivity WidgetKit extension.
/// Reads `LRAppGroupID` from `Info.plist` (wired to `LR_APP_GROUP` in xcconfig) so transferring the
/// Apple Developer account only requires updating one build setting.
/// All reads/writes/clears are serialized with an internal lock and monotonic epoch so stale async
/// callbacks after logout or account switch cannot overwrite a cleared snapshot.
enum WidgetSharedStore {
  static let snapshotKey = "alldayrec.widget.snapshot.v1"
  static let infoPlistKey = "LRAppGroupID"
  private static let lock = NSLock()
  private static var _epoch: UInt64 = 0
  private static var _frozen: Bool = false

  static func currentEpoch() -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    return _epoch
  }

  static func isFrozen() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return _frozen
  }

  static func unfreeze() {
    lock.lock()
    defer { lock.unlock() }
    _frozen = false
    _epoch &+= 1
  }

  static func configuredAppGroupId(bundle: Bundle = .main) -> String? {
    guard let raw = bundle.object(forInfoDictionaryKey: infoPlistKey) as? String else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("$(") else { return nil }
    return trimmed
  }

  static func userDefaults(appGroupId: String? = configuredAppGroupId()) -> UserDefaults {
    if let group = appGroupId, !group.isEmpty, let shared = UserDefaults(suiteName: group) {
      return shared
    }
    return .standard
  }

  @discardableResult
  static func save(
    json: String,
    defaults: UserDefaults? = nil,
    expectedEpoch: UInt64? = nil,
    unfreezeIfSignedIn: Bool = false
  ) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if let expected = expectedEpoch, expected != _epoch { return false }
    let store = defaults ?? userDefaults()
    guard let parsed = WidgetSnapshot.decode(json), parsed.signedIn else {
      _epoch &+= 1
      store.removeObject(forKey: snapshotKey)
      store.synchronize()
      return false
    }
    if _frozen {
      guard unfreezeIfSignedIn else { return false }
      _frozen = false
      _epoch &+= 1
    }
    store.set(json, forKey: snapshotKey)
    store.synchronize()
    return true
  }

  @discardableResult
  static func save(snapshot: WidgetSnapshot, defaults: UserDefaults? = nil, expectedEpoch: UInt64? = nil) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if _frozen { return false }
    if let expected = expectedEpoch, expected != _epoch { return false }
    let store = defaults ?? userDefaults()
    guard snapshot.signedIn, let encoded = snapshot.encode() else {
      _epoch &+= 1
      store.removeObject(forKey: snapshotKey)
      store.synchronize()
      return false
    }
    store.set(encoded, forKey: snapshotKey)
    store.synchronize()
    return true
  }

  static func load(defaults: UserDefaults? = nil) -> WidgetSnapshot {
    lock.lock()
    defer { lock.unlock() }
    let store = defaults ?? userDefaults()
    guard let raw = store.string(forKey: snapshotKey),
          let parsed = WidgetSnapshot.decode(raw),
          parsed.signedIn else {
      return .signedOut()
    }
    return parsed
  }

  static func clear(defaults: UserDefaults? = nil, freeze: Bool = false) {
    lock.lock()
    defer { lock.unlock() }
    _epoch &+= 1
    if freeze { _frozen = true }
    let store = defaults ?? userDefaults()
    store.removeObject(forKey: snapshotKey)
    store.synchronize()
  }
}

/// Pure toggle evaluation shared with Recorder and host tests: a disconnected bean, LR
/// recorder, or unknown/conflicting source NEVER falls back to the phone microphone.
enum WidgetTogglePlan: Equatable {
  case startMic
  case stopMic
  case beanStart
  case beanStop
  case beanResume
  case bleStartLink
  case blePause
  case bleResume
  case needSignIn
  case reject(String)
}

enum WidgetToggleEvaluator {
  /// Fail-closed source resolver: never defaults nil/unknown to `"mic"`, and rejects any explicit
  /// conflict among persisted, snapshot, and active sources (never sending `beanStart` or `startMic`
  /// when sources disagree).
  static func resolveSource(
    prefsSource: String?,
    snapshotSource: String?,
    activeSource: String?
  ) -> String? {
    func norm(_ raw: String?) -> String? {
      let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return (s == "mic" || s == "ble" || s == "both") ? s : nil
    }
    let p = norm(prefsSource)
    let snap = norm(snapshotSource)
    let act = norm(activeSource)
    // Multi-source active ("both": phone mic + hardware running together) is compatible with either target;
    // prefer the persisted/snapshot target (defaulting to "mic" when toggling phone mic).
    let effAct = act == "both" ? (p ?? snap ?? "mic") : act
    let effSnap = snap == "both" ? (p ?? effAct ?? "mic") : snap
    let effP = p == "both" ? (effSnap ?? effAct ?? "mic") : p
    var present = Set<String>()
    if let effP { present.insert(effP) }
    if let effSnap { present.insert(effSnap) }
    if let effAct { present.insert(effAct) }
    guard present.count == 1, let only = present.first else { return nil }
    if only == "mic" && effP != "mic" { return nil }
    return only
  }

  static func evaluate(
    signedIn: Bool,
    source: String?,
    boundName: String?,
    connected: Bool,
    running: Bool,
    hwRecording: Bool,
    paused: Bool,
    snapshotSource: String? = nil,
    activeSource: String? = nil
  ) -> WidgetTogglePlan {
    guard signedIn else { return .needSignIn }
    guard let effectiveSource = resolveSource(
      prefsSource: source,
      snapshotSource: snapshotSource,
      activeSource: activeSource
    ) else {
      return .reject("sourceUnknown")
    }
    if effectiveSource != "ble" {
      return running ? .stopMic : .startMic
    }
    let name = boundName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !name.isEmpty else { return .reject("noRecorderBound") }
    if name.hasPrefix("D3200-") {
      guard connected else { return .reject("beanNotConnected") }
      if paused { return .beanResume }
      return hwRecording ? .beanStop : .beanStart
    }
    if !running { return .bleStartLink }
    guard connected else { return .reject("recorderNotConnected") }
    return paused ? .bleResume : .blePause
  }
}
