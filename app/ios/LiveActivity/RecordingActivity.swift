// The recording on the lock screen and in the Dynamic Island: what the Live Activity carries, and its buttons.
// Compiled into the app (Recorder.swift's Glance starts, updates, renews and ends it; the buttons' intents run in the
// app's process) and into the LiveActivity widget extension (LiveActivityWidget.swift draws it).
import ActivityKit
import AppIntents
import Foundation

@available(iOS 16.1, *)
struct RecordingAttributes: ActivityAttributes {
  struct ContentState: Codable, Hashable {
    var mode: GlanceMode  // recording, paused, away (the recorder not connected), idle (connected, not recording)
    var source: String  // "mic" (this phone's microphone) or "ble" (a recorder)
    var deviceName: String?  // the recorder's name, when it is the source
    var pausedUntil: Date?
    var battery: Int?  // the recorder's, while connected
    var behindS: Int  // audio still only on the recorder
    var pendingPieces: Int  // audio waiting on this phone
    var pendingAgeS: Int  // the oldest waiting piece's age
    var uploadIssue: GlanceIssue?  // blocked, failing, backlog, or nil
    var pausable: Bool  // a recorder that pauses, connected: the pause/resume button
    var markedAt: Date?  // 标记这一刻 pressed then: said for a minute
    var talk: Talk?  // only with 设置 › 锁屏显示对话内容 on
    var todayS: Int  // today's recorded seconds (from today's audio, not this process)

    init(mode: GlanceMode, source: String = "mic", deviceName: String? = nil, pausedUntil: Date? = nil, battery: Int? = nil,
         behindS: Int = 0, pendingPieces: Int = 0, pendingAgeS: Int = 0, uploadIssue: GlanceIssue? = nil,
         pausable: Bool = false, markedAt: Date? = nil, talk: Talk? = nil, todayS: Int = 0) {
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
      talk = try c.decodeIfPresent(Talk.self, forKey: .talk)
      todayS = try c.decodeIfPresent(Int.self, forKey: .todayS) ?? 0
    }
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

  /// When this activity began: the 8-hour limit counts from here. Kept in the static attributes so the app can renew
  /// the card at the right time even after a restart; never shown as a timer.
  let startedAt: Date?

  init(startedAt: Date? = nil) { self.startedAt = startedAt }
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
