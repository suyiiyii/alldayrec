// The Live Activity's look and links: the recording's state on the lock screen and in the Dynamic Island, the
// conversation only when the app put it in (设置 › 锁屏显示对话内容), and 暂停 5 分钟 / 标记这一刻. Neutral words: others
// may see the screen. The app updates it (Recorder.swift Glance); the buttons' intents run in the app.
import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct LiveActivityBundle: WidgetBundle {
  var body: some Widget {
    RecordingLiveActivity()
    if #available(iOS 18.0, *) { RecordingControl() }
  }
}

@available(iOS 18.0, *)
struct RecordingControl: ControlWidget {
  var body: some ControlWidgetConfiguration {
    StaticControlConfiguration(kind: "AllDayRec.RecordingControl") {
      ControlWidgetButton(action: ToggleRecordingIntent()) {
        Label("Start or stop recording", systemImage: "record.circle")
      }
    }
    .displayName("AllDayRec")
    .description("Start or stop recording with the selected audio source.")
  }
}

struct RecordingLiveActivity: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: RecordingAttributes.self) { ctx in
      LockScreenView(s: ctx.state, stale: ctx.isStale)
        .widgetURL(GlanceLink.url(for: ctx.state, stale: ctx.isStale))
    } dynamicIsland: { ctx in
      let s = ctx.state
      let isStale = ctx.isStale
      return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) { ExpandedLeading(s: s, stale: isStale) }
        DynamicIslandExpandedRegion(.trailing) { ExpandedTrailing(s: s, stale: isStale) }
        DynamicIslandExpandedRegion(.bottom) { ExpandedBottom(s: s, stale: isStale) }
      } compactLeading: {
        CompactLeadingView(s: s, stale: isStale)
      } compactTrailing: {
        CompactTrailingView(s: s, stale: isStale)
      } minimal: {
        MinimalView(s: s, stale: isStale)
      }
      .widgetURL(GlanceLink.url(for: s, stale: isStale))
    }
  }
}
