// The WidgetKit Extension bundle: Home Screen widgets (Small/Medium/Large), iOS 16+ Lock Screen
// status widgets (Circular/Rectangular/Inline), and the iOS 17+ Live Activity.
import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct LiveActivityBundle: WidgetBundle {
  @WidgetBundleBuilder
  var body: some Widget {
    AllDayRecHomeWidget()
    if #available(iOS 16.1, *) {
      AllDayRecLockWidget()
    }
    if #available(iOS 17.0, *) {
      RecordingLiveActivity()
    }
    if #available(iOS 18.0, *) {
      RecordingControl()
    }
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

@available(iOS 17.0, *)
struct RecordingLiveActivity: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: RecordingAttributes.self) { ctx in
      let hasShared = GlanceSessionStore.hasSharedContainer()
      let session = hasShared ? GlanceSessionStore.load() : nil
      LockScreenView(s: ctx.state, stale: ctx.isStale)
        .widgetURL(GlanceLink.url(for: ctx.state, stale: ctx.isStale, session: session,
                                  requireSession: true, hasSharedContainer: hasShared))
    } dynamicIsland: { ctx in
      let s = ctx.state
      let isStale = ctx.isStale
      let hasShared = GlanceSessionStore.hasSharedContainer()
      let session = hasShared ? GlanceSessionStore.load() : nil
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
      .widgetURL(GlanceLink.url(for: s, stale: isStale, session: session,
                                requireSession: true, hasSharedContainer: hasShared))
    }
  }
}
