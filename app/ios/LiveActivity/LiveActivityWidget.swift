// The Live Activity's look and links: the recording's state on the lock screen and in the Dynamic Island, the
// conversation only when the app put it in (设置 › 锁屏显示对话内容), and 暂停 5 分钟 / 标记这一刻. Neutral words: others
// may see the screen. The app updates it (Recorder.swift Glance); the buttons' intents run in the app.
import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct LiveActivityBundle: WidgetBundle {
  var body: some Widget { RecordingLiveActivity() }
}

struct RecordingLiveActivity: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: RecordingAttributes.self) { ctx in
      LockScreenView(s: ctx.state, stale: ctx.isStale)
        .widgetURL(GlanceLink.url(source: ctx.state.source, uploadIssue: ctx.state.uploadIssue?.rawValue))
    } dynamicIsland: { ctx in
      let s = ctx.state
      return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) { ExpandedLeading(s: s, stale: ctx.isStale) }
        DynamicIslandExpandedRegion(.trailing) { ExpandedTrailing(s: s) }
        DynamicIslandExpandedRegion(.bottom) { ExpandedBottom(s: s, stale: ctx.isStale) }
      } compactLeading: {
        CompactLeadingView(s: s)
      } compactTrailing: {
        CompactTrailingView(s: s)
      } minimal: {
        MinimalView(s: s)
      }
      .widgetURL(GlanceLink.url(source: s.source, uploadIssue: s.uploadIssue?.rawValue))
    }
  }
}
