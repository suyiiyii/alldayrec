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

  /// When this activity began: the 8-hour limit counts from here. Kept in the static attributes so the app can renew
  /// the card at the right time even after a restart; never shown as a timer.
  let startedAt: Date?

  init(startedAt: Date? = nil) { self.startedAt = startedAt }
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
