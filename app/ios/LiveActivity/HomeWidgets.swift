// Home Screen (Small, Medium, Large) and Lock Screen (Circular, Rectangular, Inline) WidgetKit views
// hosted inside the existing LiveActivity WidgetBundle. Home widgets always show conversation content
// by default (no privacy toggle); Lock Screen widgets strictly show recording status and today's duration only.
import AppIntents
import SwiftUI
import WidgetKit

/// App-side hook invoked by `ToggleRecordingWidgetIntent` on iOS 17+.
/// Registered by `Recorder.launch()` in the main app process; stays nil in the widget extension.
enum WidgetActions {
  static var toggleRecording: (() async -> Void)?
}

/// Interactive Start/Stop intent for iOS 17+ Home Screen widgets.
/// Uses `AudioPlaybackIntent` so iOS executes `perform()` in the host app process without forcing
/// the UI to the foreground when possible; never switches a disconnected bean to phone mic.
@available(iOS 17.0, *)
struct ToggleRecordingWidgetIntent: AudioPlaybackIntent {
  static var title: LocalizedStringResource = "Toggle Recording"
  static var isDiscoverable = false

  init() {}

  func perform() async throws -> some IntentResult {
    await WidgetActions.toggleRecording?()
    WidgetCenter.shared.reloadAllTimelines()
    return .result()
  }
}

/// Localized copy for Home Screen and Lock Screen widgets (iOS 15+ compatible).
enum WidgetWords {
  static var zh: Bool { Locale.preferredLanguages.first?.hasPrefix("zh") ?? false }
  static func t(_ zhText: String, _ enText: String) -> String { zh ? zhText : enText }

  static func statusLabel(_ s: WidgetSnapshot) -> String {
    switch s.recordingState {
    case .recording: return t("录音中", "Recording")
    case .paused: return t("已暂停", "Paused")
    case .idle: return s.deviceKind == "bean" ? t("录音豆未录", "Bean idle") : t("未在录音", "Idle")
    case .disconnected: return s.deviceKind == "bean" ? t("录音豆未连", "Bean away") : t("设备未连", "Away")
    case .stopped: return t("未在录音", "Not recording")
    case .signedOut: return t("未登录", "Signed out")
    }
  }

  static func statusSymbol(_ s: WidgetSnapshot) -> String {
    switch s.recordingState {
    case .recording: return s.source == "ble" ? "waveform" : "mic.fill"
    case .paused: return "pause.fill"
    case .idle: return "mic.slash.fill"
    case .disconnected: return "antenna.radiowaves.left.and.right.slash"
    case .stopped: return "mic.slash"
    case .signedOut: return "person.crop.circle.badge.exclamationmark"
    }
  }

  static func buttonLabel(_ s: WidgetSnapshot) -> String {
    if !s.signedIn { return t("去登录", "Sign in") }
    switch s.recordingState {
    case .recording:
      return s.deviceKind == "lr" ? t("暂停", "Pause") : t("停止", "Stop")
    case .paused:
      return t("继续", "Resume")
    case .idle, .disconnected, .stopped, .signedOut:
      return t("开始", "Start")
    }
  }

  static func buttonSymbol(_ s: WidgetSnapshot) -> String {
    if !s.signedIn { return "arrow.up.right" }
    switch s.recordingState {
    case .recording:
      return s.deviceKind == "lr" ? "pause.fill" : "stop.fill"
    case .paused:
      return "play.fill"
    case .idle, .disconnected, .stopped, .signedOut:
      return "mic.fill"
    }
  }

  static func todayDuration(_ seconds: Int) -> String {
    let m = max(0, seconds) / 60
    let h = m / 60
    let rem = m % 60
    if h > 0 { return t("\(h)时\(rem)分", "\(h)h \(rem)m") }
    if m > 0 { return t("\(m)分钟", "\(m)m") }
    return t("0分钟", "0m")
  }

  static func todayCompact(_ seconds: Int) -> String {
    let m = max(0, seconds) / 60
    let h = m / 60
    let rem = m % 60
    if h > 0 { return rem > 0 ? t("\(h)时\(rem)分", "\(h)h\(rem)m") : t("\(h)时", "\(h)h") }
    return t("\(m)分", "\(m)m")
  }

  static func clock(_ ms: Int64) -> String? {
    guard ms > 0 else { return nil }
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000.0))
  }

  static func updatedLabel(_ ms: Int64) -> String {
    if let c = clock(ms) { return t("更新 \(c)", "Upd \(c)") }
    return t("未更新", "Not updated")
  }

  static func anomalyText(_ anomaly: WidgetAnomaly) -> (symbol: String, text: String, severe: Bool) {
    switch anomaly {
    case .lowBattery(let pct):
      return ("battery.25", t("低电量 \(pct)%", "Low \(pct)%"), false)
    case .chargeAnomaly:
      return ("bolt.trianglebadge.exclamationmark", t("充电异常", "Charge issue"), false)
    case .uploadBlocked:
      return ("exclamationmark.triangle.fill", t("上传受阻", "Upload blocked"), true)
    case .uploadFailing:
      return ("exclamationmark.triangle.fill", t("上传失败", "Upload failing"), true)
    case .recorderBacklog(let min):
      return ("arrow.triangle.2.circlepath", min > 0 ? t("积压 \(min)分", "Backlog \(min)m") : t("积压严重", "Backlog"), false)
    case .phoneBacklog(let pieces, let min):
      if pieces > 0 {
        return ("arrow.up.circle", t("待传 \(pieces)块", "\(pieces) queued"), false)
      }
      return ("arrow.up.circle", min > 0 ? t("待传 \(min)分", "Queue \(min)m") : t("积压严重", "Backlog"), false)
    }
  }

  static func speakersLine(_ item: WidgetConversationItem) -> String? {
    let names = item.effectiveSpeakers
    let count = item.effectiveSpeakerCount
    if !names.isEmpty {
      let head = names.prefix(3).joined(separator: " · ")
      let extra = max(0, count - min(3, names.count))
      return extra > 0 ? "\(head) +\(extra)" : head
    }
    if count > 0 {
      return t("\(count) 位说话人", count == 1 ? "1 speaker" : "\(count) speakers")
    }
    return nil
  }

  static func feedbackText(for code: String) -> String {
    switch code {
    case "beanNotConnected": return t("录音豆未连接，未切回手机麦", "Bean disconnected; stayed on bean")
    case "recorderNotConnected": return t("录音设备未连接", "Recorder not connected")
    case "noRecorderBound": return t("未绑定录音设备", "No recorder bound")
    case "sourceUnknown": return t("请打开 App 确认录音来源", "Open app to confirm recording source")
    case "notSignedIn": return t("请先打开 App 登录", "Open app to sign in")
    case "noMicPermission": return t("没有麦克风权限", "No microphone permission")
    case "openAppToStart": return t("请打开 App 开始录音", "Open app to start recording")
    default: return code
    }
  }
}

private struct WidgetTheme {
  let scheme: ColorScheme
  var dark: Bool { scheme == .dark }
  var primary: Color { dark ? Color(red: 0.95, green: 0.97, blue: 0.98) : Color(red: 0.08, green: 0.12, blue: 0.13) }
  var secondary: Color { primary.opacity(0.62) }
  var cardBg: Color { dark ? Color(red: 0.09, green: 0.11, blue: 0.14) : Color(red: 0.97, green: 0.99, blue: 0.98) }
  var cardBgBottom: Color { dark ? Color(red: 0.07, green: 0.13, blue: 0.14) : Color(red: 0.90, green: 0.95, blue: 0.94) }
  var rowFill: Color { dark ? Color.white.opacity(0.07) : Color.black.opacity(0.04) }
  var pillFill: Color { dark ? Color.white.opacity(0.11) : Color.black.opacity(0.06) }
  var accent: Color { dark ? Color(red: 0.28, green: 0.80, blue: 0.72) : Color(red: 0.06, green: 0.40, blue: 0.41) }
  var recording: Color { dark ? Color(red: 1.0, green: 0.43, blue: 0.40) : Color(red: 0.78, green: 0.16, blue: 0.16) }
  var warn: Color { dark ? Color(red: 1.0, green: 0.73, blue: 0.28) : Color(red: 0.76, green: 0.42, blue: 0.02) }
  var idle: Color { primary.opacity(0.55) }

  func statusColor(_ s: WidgetSnapshot) -> Color {
    switch s.recordingState {
    case .recording: return recording
    case .paused, .disconnected: return warn
    case .idle, .stopped, .signedOut: return idle
    }
  }
}

struct AllDayRecWidgetEntry: TimelineEntry {
  let date: Date
  let snapshot: WidgetSnapshot
}

struct AllDayRecTimelineProvider: TimelineProvider {
  func placeholder(in context: Context) -> AllDayRecWidgetEntry {
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    return AllDayRecWidgetEntry(
      date: Date(),
      snapshot: WidgetSnapshot(
        signedIn: true,
        updatedAtMs: nowMs,
        recordingState: .recording,
        source: "mic",
        deviceKind: "mic",
        todaySeconds: 3900,
        current: WidgetConversationItem(
          id: "sample-1",
          title: WidgetWords.t("今日对话概览", "Today's conversation"),
          summary: WidgetWords.t("开始录音后，这里会展示最近对话的 AI 摘要与说话人。", "Recent AI summaries and speakers appear here once you record."),
          speakers: [WidgetWords.t("我", "Me")],
          speakerCount: 1,
          updatedAtMs: nowMs
        ),
        recent: [
          WidgetConversationItem(
            id: "sample-1",
            title: WidgetWords.t("今日对话概览", "Today's conversation"),
            summary: WidgetWords.t("点击任意对话可直达详情页。", "Tap any conversation to open its detail view."),
            updatedAtMs: nowMs
          ),
        ]
      )
    )
  }

  func getSnapshot(in context: Context, completion: @escaping (AllDayRecWidgetEntry) -> Void) {
    completion(AllDayRecWidgetEntry(date: Date(), snapshot: WidgetSharedStore.load()))
  }

  func getTimeline(in context: Context, completion: @escaping (Timeline<AllDayRecWidgetEntry>) -> Void) {
    let now = Date()
    let entry = AllDayRecWidgetEntry(date: now, snapshot: WidgetSharedStore.load())
    let next = Calendar.current.date(byAdding: .minute, value: 15, to: now) ?? now.addingTimeInterval(900)
    completion(Timeline(entries: [entry], policy: .after(next)))
  }
}

/// Applies `.containerBackground(for: .widget)` on iOS 17+ and falls back to `.background(...)` on iOS 15–16.
private struct AdaptiveWidgetBackground: ViewModifier {
  let theme: WidgetTheme

  func body(content: Content) -> some View {
    let bg = LinearGradient(
      colors: [theme.cardBg, theme.cardBgBottom],
      startPoint: .topLeading,
      endPoint: .bottomTrailing
    )
    if #available(iOS 17.0, *) {
      content.containerBackground(for: .widget) { bg }
    } else {
      content
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(bg)
    }
  }
}

/// Start/Stop button: interactive `Button(intent:)` on iOS 17+, graceful tap-to-open-app on iOS < 17.
/// On iOS < 17 Small widgets (where nested `Link` is unsupported), clearly displays an "Open App" hint
/// instead of a misleading non-interactive toggle label.
private struct WidgetToggleControl: View {
  let snapshot: WidgetSnapshot
  let theme: WidgetTheme
  let compact: Bool
  let allowLinkOnLegacy: Bool

  var body: some View {
    let active = snapshot.isActivelyRecording
    let fill = active ? theme.recording : theme.accent
    let label = HStack(spacing: 4) {
      Image(systemName: WidgetWords.buttonSymbol(snapshot))
        .font(.system(size: compact ? 10 : 11, weight: .bold))
      Text(WidgetWords.buttonLabel(snapshot))
        .font(.system(size: compact ? 11 : 12, weight: .semibold, design: .rounded))
        .lineLimit(1)
    }
    .foregroundColor(.white)
    .padding(.horizontal, compact ? 8 : 10)
    .padding(.vertical, compact ? 4 : 5)
    .background(Capsule().fill(fill))

    if #available(iOS 17.0, *) {
      if snapshot.signedIn {
        Button(intent: ToggleRecordingWidgetIntent()) { label }
          .buttonStyle(.plain)
      } else {
        Link(destination: WidgetLink.liveURL) { label }
      }
    } else if allowLinkOnLegacy {
      Link(destination: snapshot.signedIn ? WidgetLink.toggleURL : WidgetLink.liveURL) { label }
    } else {
      HStack(spacing: 3) {
        Image(systemName: "arrow.up.right")
          .font(.system(size: 9, weight: .bold))
        Text(WidgetWords.t("打开 App", "Open"))
          .font(.system(size: 10, weight: .semibold, design: .rounded))
          .lineLimit(1)
      }
      .foregroundColor(theme.accent)
      .padding(.horizontal, 7)
      .padding(.vertical, 3)
      .background(Capsule().fill(theme.pillFill))
    }
  }
}

private struct WidgetAnomalyBadge: View {
  let anomaly: WidgetAnomaly
  let theme: WidgetTheme

  var body: some View {
    let info = WidgetWords.anomalyText(anomaly)
    let tone = info.severe ? theme.recording : theme.warn
    HStack(spacing: 3) {
      Image(systemName: info.symbol)
        .font(.system(size: 9, weight: .bold))
      Text(info.text)
        .font(.system(size: 10, weight: .semibold, design: .rounded))
        .lineLimit(1)
    }
    .foregroundColor(tone)
    .padding(.horizontal, 6)
    .padding(.vertical, 2)
    .background(Capsule().fill(tone.opacity(theme.dark ? 0.22 : 0.14)))
  }
}

private struct WidgetStatusPill: View {
  let snapshot: WidgetSnapshot
  let theme: WidgetTheme

  var body: some View {
    let tone = theme.statusColor(snapshot)
    HStack(spacing: 4) {
      Image(systemName: WidgetWords.statusSymbol(snapshot))
        .font(.system(size: 10, weight: .bold))
        .foregroundColor(tone)
      Text(WidgetWords.statusLabel(snapshot))
        .font(.system(size: 11, weight: .semibold, design: .rounded))
        .foregroundColor(theme.primary)
        .lineLimit(1)
    }
    .padding(.horizontal, 7)
    .padding(.vertical, 3)
    .background(Capsule().fill(theme.pillFill))
  }
}

private struct SignedOutWidgetBody: View {
  let theme: WidgetTheme

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Image(systemName: "waveform.circle.fill")
          .font(.system(size: 18, weight: .semibold))
          .foregroundColor(theme.accent)
        Text("AllDayRec")
          .font(.system(size: 13, weight: .bold, design: .rounded))
          .foregroundColor(theme.primary)
      }
      Spacer(minLength: 2)
      Text(WidgetWords.t("未登录", "Signed out"))
        .font(.system(size: 14, weight: .semibold, design: .rounded))
        .foregroundColor(theme.primary)
      Text(WidgetWords.t("打开 App 登录或连接服务器后查看录音与今日对话。", "Open AllDayRec to sign in and see today's recordings."))
        .font(.system(size: 11, design: .rounded))
        .foregroundColor(theme.secondary)
        .lineLimit(2)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
  }
}

private struct SmallHomeWidgetView: View {
  let snapshot: WidgetSnapshot
  let nowMs: Int64
  let theme: WidgetTheme

  var body: some View {
    if !snapshot.signedIn {
      SignedOutWidgetBody(theme: theme)
        .widgetURL(WidgetLink.liveURL)
    } else {
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 4) {
          WidgetStatusPill(snapshot: snapshot, theme: theme)
          Spacer(minLength: 2)
          Text(WidgetWords.todayCompact(snapshot.todaySeconds))
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundColor(theme.secondary)
            .lineLimit(1)
        }

        if let anomaly = snapshot.anomaly {
          WidgetAnomalyBadge(anomaly: anomaly, theme: theme)
        }

        if let title = snapshot.current?.effectiveTitle {
          Text(title)
            .font(.system(size: 13, weight: .semibold, design: .rounded))
            .foregroundColor(theme.primary)
            .lineLimit(2)
        } else {
          Text(WidgetWords.t("今日暂无对话", "No conversations today"))
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .foregroundColor(theme.secondary)
            .lineLimit(2)
        }

        if let feedback = snapshot.activeFeedback(nowMs: nowMs) {
          Text(feedback)
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .foregroundColor(theme.warn)
            .lineLimit(1)
        }

        Spacer(minLength: 2)

        HStack(alignment: .center, spacing: 4) {
          if let clock = WidgetWords.clock(snapshot.updatedAtMs) {
            Text(clock)
              .font(.system(size: 10, weight: .medium, design: .rounded))
              .monospacedDigit()
              .foregroundColor(theme.secondary)
          }
          Spacer(minLength: 2)
          WidgetToggleControl(snapshot: snapshot, theme: theme, compact: true, allowLinkOnLegacy: false)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
      .widgetURL(WidgetLink.primaryURL(for: snapshot))
    }
  }
}

private struct MediumHomeWidgetView: View {
  let snapshot: WidgetSnapshot
  let nowMs: Int64
  let theme: WidgetTheme

  var body: some View {
    if !snapshot.signedIn {
      SignedOutWidgetBody(theme: theme)
        .widgetURL(WidgetLink.liveURL)
    } else {
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 6) {
          WidgetStatusPill(snapshot: snapshot, theme: theme)
          Text(WidgetWords.todayDuration(snapshot.todaySeconds))
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundColor(theme.secondary)
            .lineLimit(1)
          if let anomaly = snapshot.anomaly {
            WidgetAnomalyBadge(anomaly: anomaly, theme: theme)
          }
          Spacer(minLength: 4)
          WidgetToggleControl(snapshot: snapshot, theme: theme, compact: true, allowLinkOnLegacy: true)
        }

        Link(destination: snapshot.current?.deepLinkURL ?? WidgetLink.liveURL) {
          VStack(alignment: .leading, spacing: 4) {
            if let cur = snapshot.current {
              if let title = cur.effectiveTitle {
                Text(title)
                  .font(.system(size: 14, weight: .semibold, design: .rounded))
                  .foregroundColor(theme.primary)
                  .lineLimit(1)
              }
              if let summary = cur.effectiveSummary {
                Text(summary)
                  .font(.system(size: 12, design: .rounded))
                  .foregroundColor(theme.primary.opacity(0.84))
                  .lineLimit(3)
                  .fixedSize(horizontal: false, vertical: true)
              } else {
                Text(cur.ongoing
                     ? WidgetWords.t("正在记录当前对话…", "Recording current conversation…")
                     : WidgetWords.t("摘要整理中…", "Summary on the way…"))
                  .font(.system(size: 12, design: .rounded))
                  .foregroundColor(theme.secondary)
                  .lineLimit(2)
              }
            } else {
              Text(WidgetWords.t("今日暂无对话", "No conversations today"))
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundColor(theme.secondary)
              Text(WidgetWords.t("点击开始录音后，最新对话摘要会显示在这里。", "Start recording to see your latest conversation summary here."))
                .font(.system(size: 11, design: .rounded))
                .foregroundColor(theme.secondary)
                .lineLimit(2)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }

        Spacer(minLength: 0)

        HStack(spacing: 6) {
          if let feedback = snapshot.activeFeedback(nowMs: nowMs) {
            Text(feedback)
              .font(.system(size: 10, weight: .semibold, design: .rounded))
              .foregroundColor(theme.warn)
              .lineLimit(1)
          } else if let cur = snapshot.current, let speakers = WidgetWords.speakersLine(cur) {
            HStack(spacing: 3) {
              Image(systemName: "person.2.fill")
                .font(.system(size: 9, weight: .semibold))
              Text(speakers)
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .lineLimit(1)
            }
            .foregroundColor(theme.secondary)
          }
          Spacer(minLength: 4)
          Text(WidgetWords.updatedLabel(snapshot.updatedAtMs))
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .monospacedDigit()
            .foregroundColor(theme.secondary)
            .lineLimit(1)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
      .widgetURL(WidgetLink.primaryURL(for: snapshot))
    }
  }
}

private struct LargeHomeWidgetView: View {
  let snapshot: WidgetSnapshot
  let nowMs: Int64
  let theme: WidgetTheme

  var body: some View {
    if !snapshot.signedIn {
      SignedOutWidgetBody(theme: theme)
        .widgetURL(WidgetLink.liveURL)
    } else {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 6) {
          WidgetStatusPill(snapshot: snapshot, theme: theme)
          Text(WidgetWords.todayDuration(snapshot.todaySeconds))
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundColor(theme.secondary)
            .lineLimit(1)
          Spacer(minLength: 4)
          WidgetToggleControl(snapshot: snapshot, theme: theme, compact: false, allowLinkOnLegacy: true)
        }

        if let anomaly = snapshot.anomaly {
          WidgetAnomalyBadge(anomaly: anomaly, theme: theme)
        } else if let feedback = snapshot.activeFeedback(nowMs: nowMs) {
          Text(feedback)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundColor(theme.warn)
            .lineLimit(1)
        }

        if snapshot.recent.isEmpty {
          Spacer(minLength: 8)
          VStack(alignment: .leading, spacing: 4) {
            Text(WidgetWords.t("今日暂无对话", "No conversations today"))
              .font(.system(size: 14, weight: .semibold, design: .rounded))
              .foregroundColor(theme.secondary)
            Text(WidgetWords.t("录下的对话整理后会按最新顺序显示在这里，点击直达详情。", "Today's recent conversations will appear here. Tap any item to open it."))
              .font(.system(size: 12, design: .rounded))
              .foregroundColor(theme.secondary)
              .lineLimit(3)
          }
          Spacer(minLength: 8)
        } else {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(snapshot.recent.prefix(4).enumerated()), id: \.offset) { _, item in
              Link(destination: item.deepLinkURL ?? WidgetLink.liveURL) {
                VStack(alignment: .leading, spacing: 2) {
                  HStack(spacing: 6) {
                    Text(item.effectiveTitle ?? WidgetWords.t("未命名对话", "Untitled conversation"))
                      .font(.system(size: 13, weight: .semibold, design: .rounded))
                      .foregroundColor(theme.primary)
                      .lineLimit(1)
                    Spacer(minLength: 4)
                    if let clock = WidgetWords.clock(item.updatedAtMs) {
                      Text(clock)
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(theme.secondary)
                    }
                  }
                  if let summary = item.effectiveSummary {
                    Text(summary)
                      .font(.system(size: 11, design: .rounded))
                      .foregroundColor(theme.secondary)
                      .lineLimit(1)
                  }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(theme.rowFill))
              }
            }
          }
          Spacer(minLength: 0)
        }

        HStack {
          Text(WidgetWords.t("今日最近对话", "Today's conversations"))
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .foregroundColor(theme.secondary)
          Spacer()
          Text(WidgetWords.updatedLabel(snapshot.updatedAtMs))
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .monospacedDigit()
            .foregroundColor(theme.secondary)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
      .widgetURL(WidgetLink.liveURL)
    }
  }
}

struct AllDayRecHomeWidgetView: View {
  let entry: AllDayRecWidgetEntry
  @Environment(\.widgetFamily) private var family
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    let theme = WidgetTheme(scheme: scheme)
    let nowMs = Int64(entry.date.timeIntervalSince1970 * 1000)
    Group {
      switch family {
      case .systemSmall:
        SmallHomeWidgetView(snapshot: entry.snapshot, nowMs: nowMs, theme: theme)
      case .systemMedium:
        MediumHomeWidgetView(snapshot: entry.snapshot, nowMs: nowMs, theme: theme)
      default:
        LargeHomeWidgetView(snapshot: entry.snapshot, nowMs: nowMs, theme: theme)
      }
    }
    .modifier(AdaptiveWidgetBackground(theme: theme))
  }
}

/// Home Screen widget: Small, Medium, and Large sizes. Always displays conversation content by default.
struct AllDayRecHomeWidget: Widget {
  static let kind = "AllDayRecHomeWidget"

  var body: some WidgetConfiguration {
    StaticConfiguration(kind: Self.kind, provider: AllDayRecTimelineProvider()) { entry in
      AllDayRecHomeWidgetView(entry: entry)
    }
    .configurationDisplayName(WidgetWords.t("AllDayRec 对话与录音", "AllDayRec Recorder"))
    .description(WidgetWords.t("查看录音状态、今日时长、最近对话摘要并快速开始或停止录音。", "See recording status, today's duration, recent summaries, and control recording."))
    .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
  }
}

/// Lock Screen widget (iOS 16+): strictly shows recording status and today's duration only — NEVER conversation text.
@available(iOS 16.0, *)
struct AllDayRecLockWidgetView: View {
  let entry: AllDayRecWidgetEntry
  @Environment(\.widgetFamily) private var family

  var body: some View {
    let s = entry.snapshot
    Group {
      switch family {
      case .accessoryCircular:
        ZStack {
          AccessoryWidgetBackground()
          VStack(spacing: 1) {
            Image(systemName: WidgetWords.statusSymbol(s))
              .font(.system(size: 14, weight: .bold))
            Text(s.signedIn ? WidgetWords.todayCompact(s.todaySeconds) : "--")
              .font(.system(size: 10, weight: .semibold, design: .rounded))
              .monospacedDigit()
              .lineLimit(1)
              .minimumScaleFactor(0.7)
          }
        }
      case .accessoryInline:
        Label {
          if s.signedIn {
            Text("\(WidgetWords.statusLabel(s)) · \(WidgetWords.todayCompact(s.todaySeconds))")
          } else {
            Text("AllDayRec · \(WidgetWords.statusLabel(s))")
          }
        } icon: {
          Image(systemName: WidgetWords.statusSymbol(s))
        }
      default: // .accessoryRectangular — strictly recording status and today's duration only
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 4) {
            Image(systemName: WidgetWords.statusSymbol(s))
              .font(.system(size: 12, weight: .bold))
            Text(WidgetWords.statusLabel(s))
              .font(.system(size: 13, weight: .semibold, design: .rounded))
              .lineLimit(1)
          }
          if s.signedIn {
            Text(WidgetWords.t("今日 \(WidgetWords.todayDuration(s.todaySeconds))", "Today \(WidgetWords.todayDuration(s.todaySeconds))"))
              .font(.system(size: 12, design: .rounded))
              .monospacedDigit()
              .lineLimit(1)
          } else {
            Text(WidgetWords.t("打开 App 登录", "Open app to sign in"))
              .font(.system(size: 11, design: .rounded))
              .lineLimit(1)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .widgetURL(s.source == "ble" ? WidgetLink.deviceURL : WidgetLink.liveURL)
    .modifier(LockScreenContainerBackground())
  }
}

@available(iOS 16.0, *)
private struct LockScreenContainerBackground: ViewModifier {
  func body(content: Content) -> some View {
    if #available(iOS 17.0, *) {
      content.containerBackground(.fill.tertiary, for: .widget)
    } else {
      content
    }
  }
}

@available(iOS 16.0, *)
struct AllDayRecLockWidget: Widget {
  static let kind = "AllDayRecLockWidget"

  var body: some WidgetConfiguration {
    StaticConfiguration(kind: Self.kind, provider: AllDayRecTimelineProvider()) { entry in
      AllDayRecLockWidgetView(entry: entry)
    }
    .configurationDisplayName(WidgetWords.t("AllDayRec 录音状态", "AllDayRec Status"))
    .description(WidgetWords.t("在锁屏仅显示录音状态与今日已录时长，不展示对话内容。", "Shows recording status and today's duration on the Lock Screen without conversation text."))
    .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
  }
}
