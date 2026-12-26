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
    switch s.mode {
    case .paused: return "pause.fill"
    case .away: return "antenna.radiowaves.left.and.right.slash"
    case .idle: return "mic.slash.fill"
    case .recording: return s.source == "ble" ? "waveform" : "mic.fill"
    }
  }

  static func batterySymbol(_ p: Int) -> String {
    if p >= 88 { return "battery.100" }
    if p >= 63 { return "battery.75" }
    if p >= 38 { return "battery.50" }
    if p >= 13 { return "battery.25" }
    return "battery.0"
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

  /// What is wrong right now, in 2-3 characters for the compact presentation; nil when everything is calm.
  static func compactAlert(_ s: S) -> String? {
    switch s.mode {
    case .away: return t("断连", "Away")
    case .idle: return t("未录", "Idle")
    case .paused: return t("暂停", "Paused")
    case .recording: break
    }
    if let issue = s.uploadIssue {
      switch issue {
      case .blocked: return t("受阻", "Blocked")
      case .failing: return t("失败", "Failed")
      case .backlog: return t("积压", "Waiting")
      }
    }
    if let b = s.battery, b <= GlanceModel.lowBattery { return "\(b)%" }
    if s.behindS >= GlanceModel.backlogBehindS { return t("积压", "Waiting") }
    return nil
  }

  static func issueText(_ issue: GlanceIssue) -> String {
    switch issue {
    case .blocked: return t("上传受阻", "Upload blocked")
    case .failing: return t("上传失败", "Upload failing")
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
    var out: [GlanceChip] = []
    if let issue = s.uploadIssue, issue == .blocked || issue == .failing {
      out.append(GlanceChip(id: "upload", symbol: "exclamationmark.triangle.fill", text: issueText(issue), tone: .bad))
    }
    // 标记这一刻 already turns the button green 已标记; no duplicate chip.
    if let b = s.battery {
      out.append(GlanceChip(id: "battery", symbol: batterySymbol(b), text: "\(b)%",
                            tone: b <= GlanceModel.lowBattery ? .warn : .neutral))
    }
    if stale { out.append(GlanceChip(id: "stale", symbol: "clock.badge.exclamationmark", text: t("状态未更新", "Not updated"), tone: .warn)) }
    if s.behindS >= GlanceModel.backlogBehindS {
      out.append(GlanceChip(id: "recorder", symbol: "arrow.triangle.2.circlepath", text: t("设备上还有 \(span(s.behindS))", "\(span(s.behindS)) on recorder"), tone: .warn))
    }
    if s.uploadIssue == .backlog || (s.pendingPieces > 0 && s.pendingAgeS >= 60) {
      let text = s.pendingPieces > 0 ? t("待上传 \(s.pendingPieces) 块 · 已等 \(span(s.pendingAgeS))", "\(s.pendingPieces) queued · waiting \(span(s.pendingAgeS))")
        : t("有积压", "Backlog")
      out.append(GlanceChip(id: "pending", symbol: "arrow.up.circle", text: text, tone: .warn))
    }
    return out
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
  GlanceModel.severity(mode: s.mode, battery: s.battery, uploadIssue: s.uploadIssue, behindS: s.behindS)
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
          Button(intent: PauseRecordingIntent(seconds: 300)) {
            Label(Words.t("暂停 5 分钟", "Pause 5 min"), systemImage: "pause.fill")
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
struct LockScreenView: View {
  let s: RecordingAttributes.ContentState
  let stale: Bool
  @Environment(\.colorScheme) private var scheme
  @Environment(\.showsWidgetContainerBackground) private var showsBackground

  var body: some View {
    let p = GlancePalette(scheme: scheme)
    let tone = p.severityColor(severity(s))
    let chips = Words.chips(s, stale: stale)
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 6) {
        SourcePill(s: s, palette: p)
        Spacer(minLength: 4)
        if s.mode == .paused, let u = s.pausedUntil, u > Date() {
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
      if !chips.isEmpty { GlanceChipRow(chips: chips, palette: p) }
      if let c = s.talk { TalkView(c: c, palette: p) }
      ActionButtons(s: s, palette: p)
    }
    .padding(.horizontal, 12).padding(.vertical, 8)
    .frame(maxWidth: .infinity, maxHeight: 160, alignment: .leading)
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

  var body: some View {
    CompactLeading(s: s)
  }
}

@available(iOS 17.0, *)
private struct CompactLeading: View {
  let s: RecordingAttributes.ContentState

  var body: some View {
    let p = GlancePalette(scheme: .dark)  // the Dynamic Island is always black
    let tone = p.severityColor(severity(s))
    ZStack {
      Circle().fill(tone.opacity(0.25))
      Image(systemName: severity(s) == .normal ? Words.symbol(s) : (s.uploadIssue != nil ? "exclamationmark" : Words.symbol(s)))
        .font(.system(.caption, design: .rounded, weight: .bold))
        .foregroundStyle(tone)
    }.frame(width: 24, height: 24)
  }
}

@available(iOS 17.0, *)
struct CompactTrailingView: View {
  let s: RecordingAttributes.ContentState

  var body: some View {
    if #available(iOS 27.0, *) {
      LimitedCompactTrailing(s: s)
    } else {
      CompactTrailingContent(s: s, limited: false)
    }
  }
}

@available(iOS 27.0, *)
private struct LimitedCompactTrailing: View {
  let s: RecordingAttributes.ContentState
  @Environment(\.isDynamicIslandLimitedInWidth) private var limited

  var body: some View {
    CompactTrailingContent(s: s, limited: limited)
  }
}

@available(iOS 17.0, *)
private struct CompactTrailingContent: View {
  let s: RecordingAttributes.ContentState
  let limited: Bool

  var body: some View {
    let p = GlancePalette(scheme: .dark)  // the Dynamic Island is always black
    let sev = severity(s)
    let tone = p.severityColor(sev)
    if let alert = Words.compactAlert(s) {
      // Compact trailing sits beside the camera cutout: 2-3 characters, no second icon (compact leading has it).
      Text(alert)
        .font(.system(.caption2, design: .rounded, weight: .bold))
        .foregroundStyle(tone).lineLimit(1).minimumScaleFactor(0.75)
        .frame(maxWidth: 44, alignment: .trailing)
    } else if s.todayS > 0 {
      Text(limited ? Words.todayTiny(s.todayS) : Words.todayShort(s.todayS))
        .font(.system(.caption2, design: .rounded, weight: .semibold)).monospacedDigit()
        .foregroundStyle(tone).lineLimit(1).minimumScaleFactor(0.75).frame(maxWidth: 44, alignment: .trailing)
    } else {
      Text(s.battery.map { "\($0)%" } ?? "").font(.system(.caption2, design: .rounded, weight: .semibold))
        .foregroundStyle(tone).lineLimit(1)
    }
  }
}

@available(iOS 17.0, *)
struct MinimalView: View {
  let s: RecordingAttributes.ContentState

  var body: some View {
    let p = GlancePalette(scheme: .dark)  // the Dynamic Island is always black
    let tone = p.severityColor(severity(s))
    ZStack {
      Circle().fill(tone.opacity(0.25))
      Image(systemName: severity(s) == .normal ? Words.symbol(s) : "exclamationmark.triangle.fill")
        .font(.system(.caption, design: .rounded, weight: .bold)).foregroundStyle(tone)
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

@available(iOS 17.0, *)
struct ExpandedTrailing: View {
  let s: RecordingAttributes.ContentState

  var body: some View {
    let p = GlancePalette(scheme: .dark)
    let tone = p.severityColor(severity(s))
    Group {
      if s.mode == .paused, let u = s.pausedUntil, u > Date() {
        Text(timerInterval: Date()...u, countsDown: true).monospacedDigit().font(.system(.subheadline, design: .rounded, weight: .semibold))
      } else if s.todayS > 0 {
        Text(Words.todayShort(s.todayS)).monospacedDigit().font(.system(.subheadline, design: .rounded, weight: .semibold))
      } else if let b = s.battery {
        Text("\(b)%").font(.system(.subheadline, design: .rounded, weight: .semibold))
      }
    }.foregroundStyle(tone).lineLimit(1).minimumScaleFactor(0.75)
  }
}

@available(iOS 17.0, *)
struct ExpandedBottom: View {
  let s: RecordingAttributes.ContentState
  let stale: Bool

  var body: some View {
    let p = GlancePalette(scheme: .dark)
    let chips = Words.chips(s, stale: stale)
    VStack(alignment: .leading, spacing: 6) {
      if !chips.isEmpty { GlanceChipRow(chips: chips, palette: p) }
      if let c = s.talk { TalkView(c: c, palette: p) }
      ActionButtons(s: s, palette: p)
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
        ExpandedTrailing(s: s)
      }
      ExpandedBottom(s: s, stale: stale)
    }
    .padding(14)
    .foregroundStyle(.white)
  }
}
