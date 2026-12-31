// The recording on the lock screen and in the Dynamic Island: what the Live Activity carries, and its buttons.
// Compiled into the app (Recorder.swift's Glance starts, updates, renews and ends it; the buttons' intents run in the
// app's process) and into the LiveActivity widget extension (LiveActivityWidget.swift draws it).
import ActivityKit
import AppIntents
import Foundation

@available(iOS 16.1, *)
struct RecordingAttributes: ActivityAttributes {
  typealias ContentState = GlanceState
  typealias Talk = GlanceTalk

  /// When this activity began. Kept in static attributes so APNs Push-to-Start (`attributes: {"startedAt": <unix-sec>}`)
  /// and local ActivityKit encoding both decode accurately.
  let startedAt: Date?

  init(startedAt: Date? = nil) { self.startedAt = startedAt }

  enum CodingKeys: String, CodingKey {
    case startedAt
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    if let num = try? c.decodeIfPresent(Double.self, forKey: .startedAt) {
      // APNs Push-to-Start sends unix epoch seconds (>= 1.5e9); default Swift Date encoding uses reference date (2001).
      startedAt = num >= 1_500_000_000
        ? Date(timeIntervalSince1970: num)
        : Date(timeIntervalSinceReferenceDate: num)
    } else if let str = try? c.decodeIfPresent(String.self, forKey: .startedAt) {
      startedAt = ISO8601DateFormatter().date(from: str)
    } else {
      startedAt = nil
    }
  }
}

/// The app's side of the buttons, set by Recorder at launch: a LiveActivityIntent runs in the app's process. In the
/// widget extension these stay nil and are never called. Both await the card update so background intents finish
/// their refresh before iOS suspends the process again.
enum RecordingActions {
  static var pause: ((Int) async -> Void)?
  static var mark: (() async -> Void)?
}

/// 暂停 5 分钟 (seconds 0: 继续录音).
@available(iOS 17.0, *)
struct PauseRecordingIntent: LiveActivityIntent {
  static var title: LocalizedStringResource = "Pause recording"
  static var isDiscoverable = false
  @Parameter(title: "Seconds") var seconds: Int
  init() { seconds = 300 }
  init(seconds: Int) { self.seconds = seconds }
  func perform() async throws -> some IntentResult {
    await RecordingActions.pause?(seconds)
    return .result()
  }
}

/// 标记这一刻: a mark in the device log, as a bean's double tap.
@available(iOS 17.0, *)
struct MarkMomentIntent: LiveActivityIntent {
  static var title: LocalizedStringResource = "Mark this moment"
  static var isDiscoverable = false
  init() {}
  func perform() async throws -> some IntentResult {
    await RecordingActions.mark?()
    return .result()
  }
}

/// Commands stay in the app process. A cold launch drains them after Flutter
/// restores the session. No public URL can issue a recording command.
@MainActor
enum RecordingShortcut {
  static var ready: (() -> Void)?
  private static var pending: (String, TimeInterval)?

  static func request(_ action: String) {
    pending = (action, ProcessInfo.processInfo.systemUptime)
    ready?()
  }

  static func take() -> String? {
    defer { pending = nil }
    guard let (action, at) = pending else { return nil }
    return ProcessInfo.processInfo.systemUptime - at < 30 ? action : "expired"
  }
}

@available(iOS 18.0, *)
struct ToggleRecordingIntent: LiveActivityIntent {
  static var title: LocalizedStringResource = "Start or stop recording"
  static var isDiscoverable = false
  static var openAppWhenRun = true
  @MainActor func perform() async throws -> some IntentResult {
    RecordingShortcut.request("toggle")
    return .result()
  }
}
