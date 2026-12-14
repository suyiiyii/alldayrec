// The Live Activity's look (SU-776): the recording's state on the lock screen and in the Dynamic Island, the
// conversation only when the app put it in (设置 › 锁屏显示对话内容), and 暂停 5 分钟 / 标记这一刻. Neutral words: others
// may see the screen. The app updates it (Recorder.swift Glance); the times count by themselves.
import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct LiveActivityBundle: WidgetBundle {
  var body: some Widget { RecordingLiveActivity() }
}

/// The words, in Chinese when the phone's first language is, else English (the app's two languages).
// shortcut: a table here, not a String Catalog; move to one when the extension gets more text
enum Words {
  static let zh = Locale.preferredLanguages.first?.hasPrefix("zh") ?? false
  static func t(_ zh: String, _ en: String) -> String { Self.zh ? zh : en }

  typealias S = RecordingAttributes.ContentState
  static func status(_ s: S) -> String {
    switch s.mode {
    case "paused": return t("已暂停录音", "Recording paused")
    case "away": return t("录音设备未连接", "Recorder not connected")
    case "idle": return t("录音设备没在录音", "Recorder not recording")
    default: return t("录音中", "Recording")
    }
  }
  /// The recorder's battery, its backlog, a mark just made: the recording's own state.
  static func details(_ s: S, stale: Bool) -> String? {
    var out: [String] = []
    if let b = s.battery { out.append(b <= 20 ? t("电量低 \(b)%", "Battery low \(b)%") : t("电量 \(b)%", "Battery \(b)%")) }
    if s.behindS >= 60 { out.append(t("设备上还有 \(span(s.behindS))没传到手机", "\(span(s.behindS)) still on the recorder")) }
    if let m = s.markedAt, Date().timeIntervalSince(m) < 60 { out.append(t("已标记", "Marked")) }
    if stale { out.append(t("状态未更新", "Not updated")) }
    return out.isEmpty ? nil : out.joined(separator: " · ")
  }
  static func span(_ sec: Int) -> String {
    let m = (sec + 30) / 60
    return m >= 60 ? t("\(m / 60) 小时 \(m % 60) 分", "\(m / 60) h \(m % 60) min") : t("\(m) 分钟", "\(m) min")
  }
  /// 对话中 · 2 人 · 已说 3 分钟, or 已生成纪要 · 2 条待办 after it.
  static func talk(_ c: RecordingAttributes.Talk) -> String {
    if c.going {
      return ([t("对话中", "In a conversation")] + (c.people > 0 ? [t("\(c.people) 人", "\(c.people) people")] : [])
              + [t("已说 \(max(1, c.minutes)) 分钟", "\(max(1, c.minutes)) min of speech")]).joined(separator: " · ")
    }
    if !c.summarized { return t("对话已结束 · 纪要生成中", "Conversation over · notes on the way") }
    return t("已生成纪要", "Notes ready") + (c.todos > 0 ? t(" · \(c.todos) 条待办", " · \(c.todos) to-dos") : "")
  }
}

private func symbol(_ s: RecordingAttributes.ContentState) -> String {
  switch s.mode { case "paused": return "pause.circle.fill"; case "away", "idle": return "mic.slash.fill"; default: return "mic.fill" }
}
private func hue(_ s: RecordingAttributes.ContentState) -> Color {
  switch s.mode {
  case "paused": return .orange
  case "away", "idle": return .red
  default: return (s.battery ?? 100) <= 20 ? .yellow : .green
  }
}

/// The recording's time so far, or what is left of a pause; nothing when neither is known.
struct Elapsed: View {
  let s: RecordingAttributes.ContentState
  var body: some View {
    if s.mode == "paused", let u = s.pausedUntil, u > Date() {
      Text(timerInterval: Date()...u, countsDown: true).monospacedDigit()
    } else if s.mode == "recording", let since = s.since {
      Text(since, style: .timer).monospacedDigit()
    }
  }
}

struct Buttons: View {
  let s: RecordingAttributes.ContentState
  var body: some View {
    if s.pausable {
      HStack(spacing: 8) {
        if s.mode == "paused" {
          Button(intent: PauseRecordingIntent(seconds: 0)) { Label(Words.t("继续录音", "Resume"), systemImage: "play.fill") }
        } else {
          Button(intent: PauseRecordingIntent(seconds: 300)) { Label(Words.t("暂停 5 分钟", "Pause 5 min"), systemImage: "pause.fill") }
        }
        Button(intent: MarkMomentIntent()) { Label(Words.t("标记这一刻", "Mark this moment"), systemImage: "bookmark.fill") }
      }
      .font(.footnote.weight(.semibold)).buttonStyle(.bordered).tint(.white)
    }
  }
}

struct LockScreenView: View {
  let s: RecordingAttributes.ContentState
  let stale: Bool
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Image(systemName: symbol(s)).foregroundStyle(hue(s))
        Text(Words.status(s)).font(.headline)
        Spacer()
        Elapsed(s: s).font(.headline).frame(maxWidth: 110, alignment: .trailing)
      }
      if let d = Words.details(s, stale: stale) {
        Text(d).font(.subheadline).foregroundStyle((s.battery ?? 100) <= 20 ? .yellow : .secondary).lineLimit(1)
      }
      if let c = s.talk {
        Text(Words.talk(c)).font(.subheadline).lineLimit(1)
        if let topic = c.topic, c.going { Text(topic).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
      }
      Buttons(s: s)
    }
  }
}

struct RecordingLiveActivity: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: RecordingAttributes.self) { ctx in
      LockScreenView(s: ctx.state, stale: ctx.isStale).padding(14)
        .activityBackgroundTint(Color.black.opacity(0.75)).activitySystemActionForegroundColor(.white).foregroundStyle(.white)
    } dynamicIsland: { ctx in
      let s = ctx.state
      return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          Label(Words.status(s), systemImage: symbol(s)).foregroundStyle(hue(s)).font(.subheadline.weight(.semibold))
        }
        DynamicIslandExpandedRegion(.trailing) { Elapsed(s: s).font(.subheadline).frame(maxWidth: 90, alignment: .trailing) }
        DynamicIslandExpandedRegion(.bottom) {
          VStack(alignment: .leading, spacing: 4) {
            if let d = Words.details(s, stale: ctx.isStale) { Text(d).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            if let c = s.talk {
              Text(Words.talk(c)).font(.caption).lineLimit(1)
              if let topic = c.topic, c.going { Text(topic).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Buttons(s: s)
          }
        }
      } compactLeading: {
        Image(systemName: symbol(s)).foregroundStyle(hue(s))
      } compactTrailing: {
        Elapsed(s: s).font(.caption2).multilineTextAlignment(.trailing).minimumScaleFactor(0.7).frame(width: 60)  // a timer text sizes for its widest
      } minimal: {
        Image(systemName: symbol(s)).foregroundStyle(hue(s))
      }
    }
  }
}
