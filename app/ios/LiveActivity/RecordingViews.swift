// The Live Activity's SwiftUI views, shared by the widget extension and the DEBUG screenshot gallery. The recording's
// state on the lock screen and in the Dynamic Island; the conversation only when the app put it in (设置 › 锁屏显示对话
// 内容, off by default); 标记这一刻 always, 暂停/继续 only with a recorder that can pause. Neutral words: others may see
// the screen. No timer counts from the app process: the duration is today's recorded audio.
import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// The words, in Chinese when the phone's first language is, else English (the app's two languages).
// shortcut: a table here, not a String Catalog; move to one when the extension gets more text
@available(iOS 17.0, *)
enum Words {
  static let zh = Locale.preferredLanguages.first?.hasPrefix("zh") ?? false
  static func t(_ zh: String, _ en: String) -> String { Self.zh ? zh : en }

  typealias S = RecordingAttributes.ContentState

  static func status(_ s: S) -> String {
    switch s.mode {
    case .paused: return t("已暂停录音", "Recording paused")
    case .away: return t("录音设备未连接", "Recorder disconnected")
    case .idle: return t("录音设备没在录音", "Recorder not recording")
    case .recording: return t("录音中", "Recording")
    case .updating:
      switch s.dfuStage {
      case .done: return t("固件升级完成", "Firmware updated")
      case .failed: return t("固件升级失败", "Firmware update failed")
      default: return t("固件升级中", "Updating firmware")
      }
    }
  }

  static func subtitle(_ s: S, stale: Bool) -> String {
    let base: String
    switch s.mode {
    case .paused: base = t("到点自动继续", "Resumes automatically")
    case .away: base = t("蓝牙断开了，设备可能仍在录音", "Bluetooth is off; the recorder may still be recording")
    case .idle: base = t("设备已连接", "Recorder connected")
    case .recording: base = s.source == "ble" ? t("设备已连接，音频会同步到手机", "Recorder connected, audio syncs to the phone")
      : t("手机麦克风正在收音", "Using the phone microphone")
    case .updating:
      switch s.dfuStage {
      case .preparing, nil: base = t("准备固件包", "Preparing firmware")
      case .connecting: base = t("正在连接录音设备", "Connecting to recorder")
      case .rebooting: base = t("录音设备重启进入升级模式", "Restarting into update mode")
      case .starting: base = t("进入升级模式，准备传输", "Entering update mode")
      case .uploading:
        let clampedPct = s.dfuPct.map { max(0, min(100, $0)) }
        if let pct = clampedPct, let kbps = s.dfuKbps, kbps > 0 {
          base = String(format: t("传输中 %d%% · %.1f KB/s", "Transferring %d%% · %.1f KB/s"), pct, kbps)
        } else if let pct = clampedPct {
          base = t("传输中 \(pct)%", "Transferring \(pct)%")
        } else {
          base = t("正在传输固件", "Transferring firmware")
        }
      case .done: base = t("设备已重启，等待恢复连接", "Recorder restarted, reconnecting")
      case .failed: base = t("请回到 App 查看原因或重试", "Open the app to see details or retry")
      }
    }
    return stale ? base + " · " + t("状态未更新", "not updated") : base
  }

  static func source(_ s: S) -> String {
    if s.source == "ble" {
      if let name = s.deviceName, !name.isEmpty { return name }
      return t("录音设备", "Recorder")
    }
    return t("手机麦", "Phone mic")
  }

  /// The pause's minutes left, or today's recording time. Never a timer from this process.
  static func today(_ sec: Int) -> String {
    let m = max(0, sec) / 60
    let h = m / 60, minutes = m % 60
    if h > 0 { return t("今日已录 \(h) 小时 \(minutes) 分", "\(h) h \(minutes) min today") }
    if m > 0 { return t("今日已录 \(m) 分钟", "\(m) min today") }
    return t("今日刚开始录", "Recording today")
  }

  static func todayShort(_ sec: Int) -> String {
    let m = max(0, sec) / 60
    let h = m / 60, minutes = m % 60
    if h > 0 { return t("\(h)时\(minutes)分", "\(h)h\(minutes)m") }
    return t("\(m)分", "\(m)m")
  }

  static func todayTiny(_ sec: Int) -> String {
    let m = max(0, sec) / 60
    return m >= 60 ? t("\(m / 60)时", "\(m / 60)h") : t("\(m)分", "\(m)m")
  }

  static func span(_ sec: Int) -> String {
    let m = (max(0, sec) + 30) / 60
    return m >= 60 ? t("\(m / 60) 小时 \(m % 60) 分", "\(m / 60) h \(m % 60) min") : t("\(m) 分钟", "\(m) min")
  }

  static func spanShort(_ sec: Int) -> String {
    let m = (max(0, sec) + 30) / 60
    return m >= 60 ? t("\(m / 60)时\(m % 60)分", "\(m / 60)h\(m % 60)m") : t("\(m)分", "\(m)m")
  }

  static func symbol(_ s: S) -> String {
    GlanceModel.modeSymbol(mode: s.mode, source: s.source, dfuStage: s.dfuStage)
  }

  static func batterySymbol(_ p: Int) -> String {
    GlanceModel.batterySymbol(p)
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

  static func alertText(_ kind: GlanceAlertKind) -> String {
    switch kind {
    case .away: return t("断连", "Away")
    case .idle: return t("未录", "Idle")
    case .blocked: return t("受阻", "Blocked")
    case .failing: return t("失败", "Failed")
    case .paused: return t("暂停", "Paused")
    case .stalled: return t("停滞", "Stalled")
    case .backlog: return t("积压", "Backlog")
    }
  }

  static func compactTrailing(_ trailing: GlanceCompactTrailing, limited: Bool) -> String {
    switch trailing {
    case .alert(let kind): return alertText(kind)
    case .lowBattery(let p): return "\(p)%"
    case .today(let sec): return limited ? todayTiny(sec) : todayShort(sec)
    case .battery(let p): return "\(p)%"
    case .recording: return t("录音", "Rec")
    case .updating(let pct):
      if let pct { return "\(pct)%" }
      return limited ? t("升", "OTA") : t("升级", "OTA")
    case .updateDone: return t("完成", "Done")
    case .updateFailed: return t("失败", "Failed")
    case .liveSummary(let title, let people):
      if limited {
        return people > 0 ? t("\(people)人", "\(people)") : t("纪要", "Note")
      }
      if let title, !title.isEmpty { return title }
      return people > 0 ? t("\(people) 人", "\(people) ppl") : t("对话摘要", "Summary")
    case .hiddenSummary:
      return limited ? t("打开", "Open") : t("已过期", "Expired")
    }
  }

  static var expiredSummaryTitle: String {
    t("AllDayRec · 摘要已过期", "AllDayRec · Summary expired")
  }

  static var expiredSummarySubtitle: String {
    t("打开查看最新对话", "Open to view latest")
  }

  static var expiredSummaryExpandedSubtitle: String {
    t("打开 App 查看最新对话", "Open app to view latest")
  }

  static func talkBadge(_ talk: RecordingAttributes.Talk) -> String {
    if talk.going { return t("对话中", "In a conversation") }
    if talk.isPendingSummary { return t("对话已结束", "Conversation ended") }
    return t("最新对话总结", "Latest summary")
  }

  static func resolvedTitle(_ talk: RecordingAttributes.Talk) -> String {
    if let dt = talk.effectiveDisplayTitle { return dt }
    if talk.going {
      if let title = GlanceModel.cleanSummaryText(talk.title, maxChars: GlanceModel.maxDisplayTitleChars)
        ?? GlanceModel.cleanSummaryText(talk.topic, maxChars: GlanceModel.maxDisplayTitleChars) {
        return title
      }
      return Words.talk(talk)
    }
    if talk.isPendingSummary { return t("纪要生成中", "Generating summary") }
    return talk.effectiveTitle ?? t("最新对话总结", "Latest summary")
  }

  static func resolvedBody(_ talk: RecordingAttributes.Talk) -> String? {
    if let db = talk.effectiveDisplayBody { return db }
    if talk.going {
      if let sum = talk.effectiveSummary { return sum }
      if GlanceModel.cleanSummaryText(talk.title) != nil || GlanceModel.cleanSummaryText(talk.topic) != nil {
        return Words.talk(talk)
      }
      return nil
    }
    if talk.isPendingSummary { return nil }
    return talk.effectiveSummary
  }

  static func summaryClock(_ unixSec: Int64?) -> String? {
    guard let unixSec, unixSec > 0 else { return nil }
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return f.string(from: Date(timeIntervalSince1970: Double(unixSec)))
  }

  static func speakerCountLabel(_ count: Int) -> String {
    t("\(count) 位说话人", count == 1 ? "1 speaker" : "\(count) speakers")
  }

  static func issueText(_ issue: GlanceIssue) -> String {
    switch issue {
    case .blocked: return t("上传受阻", "Upload blocked")
    case .failing: return t("上传失败", "Upload failing")
    case .stalled: return t("同步停滞", "Sync stalled")
    case .backlog: return t("有积压", "Backlog")
    }
  }
}

@available(iOS 17.0, *)
enum ChipTone { case neutral, good, warn, bad }

@available(iOS 17.0, *)
struct GlanceChip: Identifiable {
  let id: String
  let symbol: String
  let text: String
  let tone: ChipTone
}

@available(iOS 17.0, *)
extension Words {
  static func chips(_ s: S, stale: Bool) -> [GlanceChip] {
    // 标记这一刻 already turns the button green 已标记; no duplicate chip.
    GlanceModel.chipKinds(s, stale: stale).map { kind in
      switch kind {
      case .uploadBlocked:
        return GlanceChip(id: "upload", symbol: "exclamationmark.triangle.fill", text: issueText(.blocked), tone: .bad)
      case .uploadFailing:
        return GlanceChip(id: "upload", symbol: "exclamationmark.triangle.fill", text: issueText(.failing), tone: .bad)
      case .battery(let b, let low):
        return GlanceChip(id: "battery", symbol: batterySymbol(b), text: "\(b)%", tone: low ? .warn : .neutral)
      case .stale:
        return GlanceChip(id: "stale", symbol: "clock.badge.exclamationmark", text: t("状态未更新", "Not updated"), tone: .warn)
      case .syncStalled(let behindS):
        let text = behindS >= GlanceModel.syncProgressMinS
          ? t("同步停滞 · \(span(behindS))", "Sync stalled · \(span(behindS))")
          : issueText(.stalled)
        return GlanceChip(id: "stalled", symbol: "exclamationmark.triangle.fill", text: text, tone: .warn)
      case .recorderSync(let behindS, let warn):
        return GlanceChip(id: "recorder", symbol: "arrow.triangle.2.circlepath",
                          text: t("设备上还有 \(span(behindS))", "\(span(behindS)) on recorder"),
                          tone: warn ? .warn : .neutral)
      case .phoneQueue(let pieces, let ageS):
        let text = pieces > 0
          ? t("待上传 \(pieces) 块 · 已等 \(span(ageS))", "\(pieces) queued · waiting \(span(ageS))")
          : issueText(.backlog)
        return GlanceChip(id: "pending", symbol: "arrow.up.circle", text: text, tone: .warn)
      }
    }
  }
}

@available(iOS 17.0, *)
struct GlancePalette {
  let scheme: ColorScheme

  var dark: Bool { scheme == .dark }
  var primary: Color { dark ? Color(red: 0.96, green: 0.98, blue: 0.98) : Color(red: 0.07, green: 0.11, blue: 0.12) }
  var secondary: Color { primary.opacity(0.62) }
  var surfaceTop: Color { dark ? Color(red: 0.06, green: 0.08, blue: 0.10) : Color(red: 0.98, green: 0.99, blue: 0.98) }
  var surfaceBottom: Color { dark ? Color(red: 0.08, green: 0.14, blue: 0.15) : Color(red: 0.87, green: 0.94, blue: 0.93) }
  var tint: Color { dark ? Color(red: 0.08, green: 0.11, blue: 0.13) : Color(red: 0.91, green: 0.95, blue: 0.94) }
  var chipFill: Color { dark ? Color.white.opacity(0.11) : Color.black.opacity(0.055) }
  var chipStroke: Color { dark ? Color.white.opacity(0.15) : Color.black.opacity(0.08) }
  var buttonFill: Color { dark ? Color.white.opacity(0.13) : Color.white.opacity(0.92) }
  var buttonStroke: Color { dark ? Color.white.opacity(0.22) : Color.black.opacity(0.12) }
  var normal: Color { dark ? Color(red: 0.36, green: 0.88, blue: 0.62) : Color(red: 0.06, green: 0.52, blue: 0.34) }
  var attention: Color { dark ? Color(red: 1.0, green: 0.72, blue: 0.27) : Color(red: 0.76, green: 0.42, blue: 0.02) }
  var alert: Color { dark ? Color(red: 1.0, green: 0.45, blue: 0.41) : Color(red: 0.80, green: 0.16, blue: 0.12) }

  func severityColor(_ severity: GlanceSeverity) -> Color {
    switch severity {
    case .normal: return normal
    case .attention: return attention
    case .alert: return alert
    }
  }
  func toneColor(_ tone: ChipTone) -> Color {
    switch tone {
    case .neutral: return secondary
    case .good: return normal
    case .warn: return attention
    case .bad: return alert
    }
  }
}

@available(iOS 17.0, *)
private func severity(_ s: RecordingAttributes.ContentState) -> GlanceSeverity {
  GlanceModel.severity(mode: s.mode, battery: s.battery, uploadIssue: s.uploadIssue, behindS: s.behindS,
                       behindDeferred: s.behindDeferred, dfuStage: s.dfuStage,
                       lowBatteryPct: s.lowBatteryPct, backlogBehindS: s.backlogBehindS,
                       behindWarn: s.behindWarn)
}

@available(iOS 17.0, *)
struct GlanceChipView: View {
  let chip: GlanceChip
  let palette: GlancePalette

  var body: some View {
    let tone = palette.toneColor(chip.tone)
    HStack(spacing: 3) {
      Image(systemName: chip.symbol).font(.system(.caption2, design: .rounded, weight: .bold))
      Text(chip.text).font(.system(.caption2, design: .rounded, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.75)
    }
    .foregroundStyle(chip.tone == .neutral ? palette.secondary : tone)
    .padding(.horizontal, 6).padding(.vertical, 2)
    .background(Capsule().fill(palette.chipFill))
    .overlay(Capsule().stroke(palette.chipStroke, lineWidth: 0.5))
  }
}

@available(iOS 17.0, *)
struct GlanceChipRow: View {
  let chips: [GlanceChip]
  let palette: GlancePalette

  var body: some View {
    HStack(spacing: 4) {
      ForEach(Array(chips.prefix(3))) { GlanceChipView(chip: $0, palette: palette) }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

@available(iOS 17.0, *)
struct SourcePill: View {
  let s: RecordingAttributes.ContentState
  let palette: GlancePalette

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: s.source == "ble" ? "waveform" : "mic.fill").font(.system(.caption2, design: .rounded, weight: .bold))
      Text(Words.source(s)).font(.system(.caption2, design: .rounded, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
    }
    .foregroundStyle(palette.primary.opacity(0.85))
    .padding(.horizontal, 7).padding(.vertical, 2)
    .background(Capsule().fill(palette.chipFill))
    .overlay(Capsule().stroke(palette.chipStroke, lineWidth: 0.5))
    .frame(maxWidth: 170, alignment: .leading)
  }
}

/// Soft capsule buttons: 标记这一刻 always; 暂停/继续 only with a pausable recorder.
@available(iOS 17.0, *)
struct GlanceButtonStyle: ButtonStyle {
  let fill: Color
  let stroke: Color
  let foreground: Color

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(.caption, design: .rounded, weight: .semibold))
      .lineLimit(1).minimumScaleFactor(0.8)
      .padding(.horizontal, 10).padding(.vertical, 5)
      .frame(maxWidth: .infinity)
      .foregroundStyle(foreground)
      .background(Capsule().fill(fill))
      .overlay(Capsule().stroke(stroke, lineWidth: 0.6))
      .opacity(configuration.isPressed ? 0.65 : 1)
  }
}

@available(iOS 17.0, *)
struct ActionButtons: View {
  let s: RecordingAttributes.ContentState
  let palette: GlancePalette

  var body: some View {
    HStack(spacing: 6) {
      if s.pausable {
        if s.mode == .paused {
          Button(intent: PauseRecordingIntent(seconds: 0)) {
            Label(Words.t("继续录音", "Resume"), systemImage: "play.fill")
          }
          .buttonStyle(GlanceButtonStyle(fill: palette.buttonFill, stroke: palette.buttonStroke, foreground: palette.primary))
        } else {
          let label: String = {
            if s.pauseS % 60 == 0 {
              let m = max(1, s.pauseS / 60)
              return Words.t("暂停 \(m) 分钟", "Pause \(m) min")
            }
            return Words.t("暂停 \(s.pauseS) 秒", "Pause \(s.pauseS) s")
          }()
          Button(intent: PauseRecordingIntent(seconds: s.pauseS)) {
            Label(label, systemImage: "pause.fill")
          }
          .buttonStyle(GlanceButtonStyle(fill: palette.buttonFill, stroke: palette.buttonStroke, foreground: palette.primary))
        }
      }
      Button(intent: MarkMomentIntent()) {
        Label(s.markedAt != nil ? Words.t("已标记", "Marked") : Words.t("标记这一刻", "Mark this moment"),
              systemImage: s.markedAt != nil ? "checkmark" : "bookmark.fill")
      }
      .buttonStyle(GlanceButtonStyle(fill: s.markedAt != nil ? palette.normal.opacity(palette.dark ? 0.22 : 0.16) : palette.buttonFill,
                                    stroke: s.markedAt != nil ? palette.normal.opacity(0.6) : palette.buttonStroke,
                                    foreground: s.markedAt != nil ? palette.normal : palette.primary))
    }
    .foregroundStyle(palette.primary)
  }
}

@available(iOS 17.0, *)
struct TalkView: View {
  let c: RecordingAttributes.Talk
  let palette: GlancePalette

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(Words.talk(c)).font(.system(.caption2, design: .rounded, weight: .medium)).foregroundStyle(palette.primary.opacity(0.88)).lineLimit(1)
      if let topic = c.topic, c.going, !topic.isEmpty {
        Text(topic).font(.system(.caption2, design: .rounded)).foregroundStyle(palette.secondary).lineLimit(1)
      }
    }
  }
}

@available(iOS 17.0, *)
struct SpeakerBadgeRow: View {
  let speakers: [String]
  let count: Int
  let palette: GlancePalette

  var body: some View {
    HStack(spacing: 4) {
      if speakers.isEmpty {
        if count > 0 {
          Text(Words.speakerCountLabel(count))
            .font(.system(.caption2, design: .rounded, weight: .semibold))
            .foregroundStyle(palette.secondary)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(palette.chipFill))
            .overlay(Capsule().stroke(palette.chipStroke, lineWidth: 0.5))
        }
      } else {
        ForEach(Array(speakers.prefix(3).enumerated()), id: \.offset) { _, name in
          Text(name)
            .font(.system(.caption2, design: .rounded, weight: .semibold))
            .foregroundStyle(palette.primary.opacity(0.86))
            .lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(palette.chipFill))
            .overlay(Capsule().stroke(palette.chipStroke, lineWidth: 0.5))
        }
        let extra = max(0, max(count, speakers.count) - min(3, speakers.count))
        if extra > 0 {
          Text("+\(extra)")
            .font(.system(.caption2, design: .rounded, weight: .semibold))
            .foregroundStyle(palette.secondary)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(Capsule().fill(palette.chipFill))
        }
      }
    }
  }
}

@available(iOS 17.0, *)
struct LiveSummaryLockScreenView: View {
  let talk: RecordingAttributes.Talk
  let stale: Bool
  let palette: GlancePalette

  var body: some View {
    let tone = palette.normal
    let speakers = talk.effectiveSpeakers
    let speakerCount = talk.effectiveSpeakerCount
    let title = Words.resolvedTitle(talk)
    let summaryBody = Words.resolvedBody(talk)
    let showSpeakerRow = talk.effectiveDisplayBody == nil && (!speakers.isEmpty || speakerCount > 0)
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 6) {
        HStack(spacing: 4) {
          Image(systemName: "text.bubble.fill")
            .font(.system(.caption2, design: .rounded, weight: .bold))
            .foregroundStyle(tone)
          Text(Words.talkBadge(talk))
            .font(.system(.caption2, design: .rounded, weight: .semibold))
            .foregroundStyle(palette.primary.opacity(0.85))
            .lineLimit(1)
        }
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Capsule().fill(palette.chipFill))
        .overlay(Capsule().stroke(palette.chipStroke, lineWidth: 0.5))

        Spacer(minLength: 4)

        if let clock = Words.summaryClock(talk.updatedAt) {
          Text(clock)
            .monospacedDigit()
            .font(.system(.caption2, design: .rounded, weight: .medium))
            .foregroundStyle(palette.secondary)
            .lineLimit(1)
        } else if stale {
          Text(Words.t("待更新", "Stale"))
            .font(.system(.caption2, design: .rounded, weight: .medium))
            .foregroundStyle(palette.secondary)
        }
      }

      Text(title)
        .font(.system(.subheadline, design: .rounded, weight: .semibold))
        .foregroundStyle(palette.primary)
        .lineLimit(1)

      if let summaryBody {
        Text(summaryBody)
          .font(.system(.caption, design: .rounded, weight: .regular))
          .foregroundStyle(palette.primary.opacity(0.84))
          .lineLimit(4)
          .fixedSize(horizontal: false, vertical: true)
      }

      if showSpeakerRow {
        SpeakerBadgeRow(speakers: speakers, count: speakerCount, palette: palette)
      }
    }
    .padding(.horizontal, 12).padding(.vertical, 10)
    .frame(maxWidth: .infinity, maxHeight: 160, alignment: .leading)
  }
}

@available(iOS 17.0, *)
struct ExpiredSummaryLockScreenView: View {
  let palette: GlancePalette

  var body: some View {
    HStack(alignment: .center, spacing: 10) {
      ZStack {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
          .fill(palette.chipFill)
        Image(systemName: "waveform")
          .font(.system(.subheadline, design: .rounded, weight: .semibold))
          .foregroundStyle(palette.secondary)
      }
      .frame(width: 28, height: 28)

      VStack(alignment: .leading, spacing: 2) {
        Text(Words.expiredSummaryTitle)
          .font(.system(.subheadline, design: .rounded, weight: .semibold))
          .foregroundStyle(palette.primary)
          .lineLimit(1)
          .minimumScaleFactor(0.85)
        Text(Words.expiredSummarySubtitle)
          .font(.system(.caption2, design: .rounded, weight: .medium))
          .foregroundStyle(palette.secondary)
          .lineLimit(1)
          .minimumScaleFactor(0.85)
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 12).padding(.vertical, 10)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

@available(iOS 17.0, *)
struct LockScreenView: View {
  let s: RecordingAttributes.ContentState
  let stale: Bool
  @Environment(\.colorScheme) private var scheme
  @Environment(\.showsWidgetContainerBackground) private var showsBackground

  var body: some View {
    let p = GlancePalette(scheme: scheme)
    let nowSec = Int64(Date().timeIntervalSince1970)
    let hasShared = GlanceSessionStore.hasSharedContainer()
    let session = hasShared ? GlanceSessionStore.load() : nil
    let activeTalk = GlanceModel.activeDisplayTalk(s, stale: stale, nowSec: nowSec, session: session,
                                                   requireSession: true, hasSharedContainer: hasShared)
    let hiddenStale = GlanceModel.isHiddenStaleSummary(s, stale: stale, nowSec: nowSec, session: session,
                                                       requireSession: true, hasSharedContainer: hasShared)
    let tone = activeTalk != nil ? p.normal : (hiddenStale ? p.secondary : p.severityColor(severity(s)))
    Group {
      if let talk = activeTalk {
        LiveSummaryLockScreenView(talk: talk, stale: stale, palette: p)
      } else if hiddenStale {
        // ActivityKit marked the card stale or staleAfter elapsed while the app is suspended:
        // hide all private conversation content while rendering a compact neutral status card.
        ExpiredSummaryLockScreenView(palette: p)
      } else {
        let chips = Words.chips(s, stale: stale)
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            SourcePill(s: s, palette: p)
            Spacer(minLength: 4)
            if s.mode == .updating {
              if let pct = s.dfuPct.map({ max(0, min(100, $0)) }) {
                Text("\(pct)%").monospacedDigit()
                  .font(.system(.caption, design: .rounded, weight: .bold))
                  .foregroundStyle(tone).lineLimit(1)
              } else if s.dfuStage != .failed {
                Text("OTA")
                  .font(.system(.caption2, design: .rounded, weight: .semibold))
                  .foregroundStyle(tone).lineLimit(1)
              }
            } else if s.mode == .paused, let u = s.pausedUntil, u > Date() {
              HStack(spacing: 3) {
                Image(systemName: "timer").font(.system(.caption2, design: .rounded, weight: .semibold))
                Text(timerInterval: Date()...u, countsDown: true).monospacedDigit()
                Text(Words.t("后继续", "left")).font(.system(.caption2, design: .rounded, weight: .medium))
              }.font(.system(.caption2, design: .rounded, weight: .semibold)).foregroundStyle(tone).lineLimit(1)
            } else if s.todayS > 0 {
              HStack(spacing: 3) {
                Image(systemName: "clock").font(.system(.caption2, design: .rounded, weight: .semibold))
                Text(Words.today(s.todayS)).font(.system(.caption2, design: .rounded, weight: .medium))
              }.foregroundStyle(p.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
          }
          HStack(alignment: .center, spacing: 8) {
            ZStack {
              RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tone.opacity(p.dark ? 0.22 : 0.15))
              Image(systemName: Words.symbol(s)).font(.system(.subheadline, design: .rounded, weight: .semibold)).foregroundStyle(tone)
            }.frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 0) {
              Text(Words.status(s)).font(.system(.subheadline, design: .rounded, weight: .semibold)).foregroundStyle(p.primary).lineLimit(1)
              Text(Words.subtitle(s, stale: stale)).font(.system(.caption2, design: .rounded)).foregroundStyle(p.secondary).lineLimit(1).minimumScaleFactor(0.75)
            }
            Spacer(minLength: 0)
          }
          if s.mode == .updating, let frac = GlanceModel.dfuProgressFraction(stage: s.dfuStage, pct: s.dfuPct) {
            ProgressView(value: frac, total: 1.0)
              .progressViewStyle(.linear)
              .tint(tone)
          }
          if !chips.isEmpty { GlanceChipRow(chips: chips, palette: p) }
          if let c = s.talk { TalkView(c: c, palette: p) }
          if s.mode != .updating {
            ActionButtons(s: s, palette: p)
          }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: 160, alignment: .leading)
      }
    }
    .background {
      if showsBackground {
        ZStack {
          LinearGradient(colors: [p.surfaceTop.opacity(p.dark ? 0.80 : 0.86), p.surfaceBottom.opacity(p.dark ? 0.76 : 0.82)],
                         startPoint: .topLeading, endPoint: .bottomTrailing)
          RadialGradient(colors: [tone.opacity(p.dark ? 0.16 : 0.10), .clear], center: .topTrailing, startRadius: 0, endRadius: 220)
        }
      }
    }
    .activityBackgroundTint(p.tint)
    .activitySystemActionForegroundColor(p.primary)
    .foregroundStyle(p.primary)
  }
}

@available(iOS 17.0, *)
struct CompactLeadingView: View {
  let s: RecordingAttributes.ContentState
  var stale: Bool = false

  var body: some View {
    CompactLeading(s: s, stale: stale)
  }
}

@available(iOS 17.0, *)
private struct CompactLeading: View {
  let s: RecordingAttributes.ContentState
  let stale: Bool

  var body: some View {
    let p = GlancePalette(scheme: .dark)  // the Dynamic Island is always black
    let hasShared = GlanceSessionStore.hasSharedContainer()
    let session = hasShared ? GlanceSessionStore.load() : nil
    let spec = GlanceModel.islandSpec(s, stale: stale, session: session,
                                      requireSession: true, hasSharedContainer: hasShared)
    let isHidden = spec.trailing == .hiddenSummary
    let tone = isHidden ? Color.white.opacity(0.78) : p.severityColor(spec.severity)
    ZStack {
      Circle().fill(isHidden ? Color.white.opacity(0.16) : tone.opacity(0.25))
      Image(systemName: spec.leadingSymbol)
        .font(.system(.caption, design: .rounded, weight: .bold))
        .foregroundStyle(tone)
    }.frame(width: 24, height: 24)
  }
}

@available(iOS 17.0, *)
struct CompactTrailingView: View {
  let s: RecordingAttributes.ContentState
  var stale: Bool = false

  var body: some View {
    if #available(iOS 27.0, *) {
      LimitedCompactTrailing(s: s, stale: stale)
    } else {
      CompactTrailingContent(s: s, stale: stale, limited: false)
    }
  }
}

@available(iOS 27.0, *)
private struct LimitedCompactTrailing: View {
  let s: RecordingAttributes.ContentState
  let stale: Bool
  @Environment(\.isDynamicIslandLimitedInWidth) private var limited

  var body: some View {
    CompactTrailingContent(s: s, stale: stale, limited: limited)
  }
}

@available(iOS 17.0, *)
private struct CompactTrailingContent: View {
  let s: RecordingAttributes.ContentState
  let stale: Bool
  let limited: Bool

  var body: some View {
    let p = GlancePalette(scheme: .dark)  // the Dynamic Island is always black
    let hasShared = GlanceSessionStore.hasSharedContainer()
    let session = hasShared ? GlanceSessionStore.load() : nil
    let spec = GlanceModel.islandSpec(s, stale: stale, session: session,
                                      requireSession: true, hasSharedContainer: hasShared)
    let tone = p.severityColor(spec.severity)
    let emphasized: Bool = {
      switch spec.trailing {
      case .alert, .lowBattery, .updating, .updateDone, .updateFailed: return true
      case .today, .battery, .recording, .liveSummary, .hiddenSummary: return false
      }
    }()
    let isSummary: Bool = {
      if case .liveSummary = spec.trailing { return true }
      return false
    }()
    let isHidden = spec.trailing == .hiddenSummary
    Text(Words.compactTrailing(spec.trailing, limited: limited))
      .font(.system(.caption2, design: .rounded, weight: emphasized ? .bold : .semibold))
      .monospacedDigit()
      .foregroundStyle(isSummary ? .white.opacity(0.92) : (isHidden ? .white.opacity(0.72) : tone))
      .lineLimit(1)
      .minimumScaleFactor(0.75)
      .frame(maxWidth: isSummary && !limited ? 92 : (isHidden && !limited ? 52 : 48), alignment: .trailing)
  }
}

@available(iOS 17.0, *)
struct MinimalView: View {
  let s: RecordingAttributes.ContentState
  var stale: Bool = false

  var body: some View {
    let p = GlancePalette(scheme: .dark)  // the Dynamic Island is always black
    let hasShared = GlanceSessionStore.hasSharedContainer()
    let session = hasShared ? GlanceSessionStore.load() : nil
    let spec = GlanceModel.islandSpec(s, stale: stale, session: session,
                                      requireSession: true, hasSharedContainer: hasShared)
    let isHidden = spec.trailing == .hiddenSummary
    let tone = isHidden ? Color.white.opacity(0.78) : p.severityColor(spec.severity)
    ZStack {
      Circle().fill(isHidden ? Color.white.opacity(0.16) : tone.opacity(0.25))
      Image(systemName: spec.minimalSymbol)
        .font(.system(.caption, design: .rounded, weight: .bold))
        .foregroundStyle(tone)
    }.frame(width: 24, height: 24)
  }
}

/// The expanded Dynamic Island content: leading/trailing/bottom regions as the widget asks; `ExpandedGallery` uses the
/// same pieces in one column for the simulator preview.
@available(iOS 17.0, *)
struct ExpandedLeading: View {
  let s: RecordingAttributes.ContentState
  let stale: Bool

  var body: some View {
    let p = GlancePalette(scheme: .dark)
    let nowSec = Int64(Date().timeIntervalSince1970)
    let hasShared = GlanceSessionStore.hasSharedContainer()
    let session = hasShared ? GlanceSessionStore.load() : nil
    if let talk = GlanceModel.activeDisplayTalk(s, stale: stale, nowSec: nowSec, session: session,
                                                requireSession: true, hasSharedContainer: hasShared) {
      HStack(spacing: 6) {
        Image(systemName: "text.bubble.fill")
          .font(.system(.subheadline, design: .rounded, weight: .semibold))
          .foregroundStyle(p.normal)
        Text(Words.resolvedTitle(talk))
          .font(.system(.subheadline, design: .rounded, weight: .semibold))
          .foregroundStyle(.white)
          .lineLimit(1)
      }
    } else if GlanceModel.isHiddenStaleSummary(s, stale: stale, nowSec: nowSec, session: session,
                                               requireSession: true, hasSharedContainer: hasShared) {
      ZStack {
        Circle().fill(Color.white.opacity(0.16))
        Image(systemName: "waveform")
          .font(.system(.caption, design: .rounded, weight: .bold))
          .foregroundStyle(.white.opacity(0.78))
      }.frame(width: 24, height: 24)
    } else {
      let tone = p.severityColor(severity(s))
      VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 6) {
          Image(systemName: Words.symbol(s)).font(.system(.subheadline, design: .rounded, weight: .semibold)).foregroundStyle(tone)
          Text(Words.status(s)).font(.system(.subheadline, design: .rounded, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
        }
        Text(Words.source(s)).font(.system(.caption2, design: .rounded, weight: .medium))
          .foregroundStyle(.white.opacity(0.62)).lineLimit(1)
      }
    }
  }
}

@available(iOS 17.0, *)
struct ExpandedTrailing: View {
  let s: RecordingAttributes.ContentState
  var stale: Bool = false

  var body: some View {
    let p = GlancePalette(scheme: .dark)
    let nowSec = Int64(Date().timeIntervalSince1970)
    let hasShared = GlanceSessionStore.hasSharedContainer()
    let session = hasShared ? GlanceSessionStore.load() : nil
    if let talk = GlanceModel.activeDisplayTalk(s, stale: stale, nowSec: nowSec, session: session,
                                                requireSession: true, hasSharedContainer: hasShared) {
      Group {
        if let clock = Words.summaryClock(talk.updatedAt) {
          Text(clock).monospacedDigit()
        } else if talk.effectiveSpeakerCount > 0 {
          Text(Words.t("\(talk.effectiveSpeakerCount) 人", "\(talk.effectiveSpeakerCount) ppl"))
        }
      }
      .font(.system(.caption, design: .rounded, weight: .semibold))
      .foregroundStyle(.white.opacity(0.72))
      .lineLimit(1)
    } else if GlanceModel.isHiddenStaleSummary(s, stale: stale, nowSec: nowSec, session: session,
                                               requireSession: true, hasSharedContainer: hasShared) {
      Text(Words.t("打开", "Open"))
        .font(.system(.caption, design: .rounded, weight: .semibold))
        .foregroundStyle(.white.opacity(0.68))
        .lineLimit(1)
    } else {
      let tone = p.severityColor(severity(s))
      Group {
        if s.mode == .updating {
          if let pct = s.dfuPct.map({ max(0, min(100, $0)) }) {
            Text("\(pct)%").monospacedDigit().font(.system(.subheadline, design: .rounded, weight: .semibold))
          } else if s.dfuStage == .failed {
            Text(Words.t("失败", "Failed")).font(.system(.subheadline, design: .rounded, weight: .semibold))
          } else {
            Text("OTA").font(.system(.caption, design: .rounded, weight: .semibold))
          }
        } else if s.mode == .paused, let u = s.pausedUntil, u > Date() {
          Text(timerInterval: Date()...u, countsDown: true).monospacedDigit().font(.system(.subheadline, design: .rounded, weight: .semibold))
        } else if s.todayS > 0 {
          Text(Words.todayShort(s.todayS)).monospacedDigit().font(.system(.subheadline, design: .rounded, weight: .semibold))
        } else if let b = s.battery {
          Text("\(b)%").font(.system(.subheadline, design: .rounded, weight: .semibold))
        }
      }.foregroundStyle(tone).lineLimit(1).minimumScaleFactor(0.75)
    }
  }
}

@available(iOS 17.0, *)
struct ExpandedBottom: View {
  let s: RecordingAttributes.ContentState
  let stale: Bool

  var body: some View {
    let p = GlancePalette(scheme: .dark)
    let nowSec = Int64(Date().timeIntervalSince1970)
    let hasShared = GlanceSessionStore.hasSharedContainer()
    let session = hasShared ? GlanceSessionStore.load() : nil
    if let talk = GlanceModel.activeDisplayTalk(s, stale: stale, nowSec: nowSec, session: session,
                                                requireSession: true, hasSharedContainer: hasShared) {
      let speakers = talk.effectiveSpeakers
      let count = talk.effectiveSpeakerCount
      let summaryBody = Words.resolvedBody(talk)
      VStack(alignment: .leading, spacing: 5) {
        if talk.effectiveDisplayBody == nil && (!speakers.isEmpty || count > 0) {
          SpeakerBadgeRow(speakers: speakers, count: count, palette: p)
        }
        if let summaryBody {
          Text(summaryBody)
            .font(.system(.caption, design: .rounded, weight: .regular))
            .foregroundStyle(.white.opacity(0.88))
            .lineLimit(4)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    } else if GlanceModel.isHiddenStaleSummary(s, stale: stale, nowSec: nowSec, session: session,
                                               requireSession: true, hasSharedContainer: hasShared) {
      VStack(alignment: .leading, spacing: 2) {
        Text(Words.expiredSummaryTitle)
          .font(.system(.subheadline, design: .rounded, weight: .semibold))
          .foregroundStyle(.white)
          .lineLimit(1)
          .minimumScaleFactor(0.85)
        Text(Words.expiredSummaryExpandedSubtitle)
          .font(.system(.caption, design: .rounded, weight: .regular))
          .foregroundStyle(.white.opacity(0.75))
          .lineLimit(2)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    } else {
      let tone = p.severityColor(severity(s))
      let chips = Words.chips(s, stale: stale)
      VStack(alignment: .leading, spacing: 6) {
        if s.mode == .updating {
          Text(Words.subtitle(s, stale: stale))
            .font(.system(.caption2, design: .rounded, weight: .medium))
            .foregroundStyle(.white.opacity(0.84))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
          if let frac = GlanceModel.dfuProgressFraction(stage: s.dfuStage, pct: s.dfuPct) {
            ProgressView(value: frac, total: 1.0)
              .progressViewStyle(.linear)
              .tint(tone)
          }
          if !chips.isEmpty { GlanceChipRow(chips: chips, palette: p) }
        } else {
          if !chips.isEmpty { GlanceChipRow(chips: chips, palette: p) }
          if let c = s.talk { TalkView(c: c, palette: p) }
          ActionButtons(s: s, palette: p)
        }
      }
    }
  }
}

/// The whole expanded content in one column; used by the DEBUG gallery to render the same pieces without the system.
@available(iOS 17.0, *)
struct ExpandedGallery: View {
  let s: RecordingAttributes.ContentState
  let stale: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        ExpandedLeading(s: s, stale: stale)
        Spacer(minLength: 6)
        ExpandedTrailing(s: s, stale: stale)
      }
      ExpandedBottom(s: s, stale: stale)
    }
    .padding(14)
    .foregroundStyle(.white)
  }
}
