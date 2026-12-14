// The recording on the lock screen and in the Dynamic Island (SU-776): what the Live Activity carries, and its two
// buttons. Compiled into the app (Recorder.swift's Glance starts, updates and ends it; the buttons' intents run in the
// app's process) and into the LiveActivity widget extension (LiveActivityWidget.swift draws it).
import ActivityKit
import AppIntents
import Foundation

@available(iOS 16.1, *)
struct RecordingAttributes: ActivityAttributes {
  struct ContentState: Codable, Hashable {
    var mode: String  // recording, paused, away (the recorder not connected), idle (connected, not recording)
    var since: Date?  // recording since: the elapsed time counts by itself
    var pausedUntil: Date?
    var battery: Int?  // the recorder's, while connected
    var behindS = 0  // audio still only on the recorder
    var pausable = false  // a recorder that pauses (an LR board, a bean), connected: the buttons
    var markedAt: Date?  // 标记这一刻 pressed then: said for a minute
    var talk: Talk?  // only with 设置 › 锁屏显示对话内容 on
  }

  /// The device's conversation from the latest upload's answer (the server's `talk`): going on, or closed a while ago.
  struct Talk: Codable, Hashable {
    var going: Bool
    var people = 0
    var minutes = 0
    var topic: String?
    var summarized = false
    var todos = 0
  }
}

/// The app's side of the buttons, set by Recorder at launch: a LiveActivityIntent runs in the app's process. In the
/// widget extension these stay nil and are never called.
enum RecordingActions {
  static var pause: ((Int) -> Void)?
  static var mark: (() -> Void)?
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
    let s = seconds
    await MainActor.run { RecordingActions.pause?(s) }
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
    await MainActor.run { RecordingActions.mark?() }
    return .result()
  }
}
