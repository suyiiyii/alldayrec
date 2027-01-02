import AVFoundation
import Flutter
import SwiftUI
import UIKit
import XCTest
@testable import Runner

class RunnerTests: XCTestCase {

  func testAudioCategoryOptionsDefaultToSpeakerWithoutHfp() {
    let opts = Slicer.audioCategoryOptions
    XCTAssertEqual(opts, [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker],
                   "must stay mixable, allow A2DP headphones, default to speaker (#547), and omit HFP call mic")
  }

  func testMicResumeRetryBackoffAndStopCancellation() {
    var retry = MicResumeRetry()
    guard let firstGen = retry.beginCycle(now: 10.0) else {
      return XCTFail("expected initial retry cycle")
    }
    XCTAssertEqual(retry.nextDelay(foreground: true, canRetry: true, now: 10.01)?.delay, 0.5)
    XCTAssertEqual(retry.nextDelay(foreground: true, canRetry: true, now: 10.51)?.delay, 1.5)
    XCTAssertEqual(retry.nextDelay(foreground: true, canRetry: true, now: 12.01)?.delay, 3.0)
    XCTAssertNil(retry.nextDelay(foreground: true, canRetry: true, now: 15.01))
    XCTAssertFalse(retry.active)

    // Cancel on manual stop invalidates prior generation.
    let nextGen = retry.beginCycle(now: 20.0, force: true)!
    XCTAssertNotEqual(firstGen, nextGen)
    _ = retry.nextDelay(foreground: true, canRetry: true, now: 20.01)
    retry.cancel()
    XCTAssertFalse(retry.isValid(nextGen, foreground: true, canRetry: true))
  }

  func testMicInterruptNoticePolicyAndLocalization() {
    var notice = MicInterruptNotice()
    XCTAssertEqual(notice.onInterruptionBegan(at: 100), .schedule(delay: 30))
    XCTAssertEqual(notice.onResumeFailed(at: 100, foreground: true), .none)
    XCTAssertEqual(notice.onResumeFailed(at: 100, foreground: false), .deliverNow)
    XCTAssertEqual(notice.onResumeFailed(at: 100, foreground: false), .none)
    XCTAssertEqual(notice.onRecoveredOrStopped(), .clear)
    XCTAssertFalse(MicInterruptNotice.shouldPresentInForeground(identifier: MicInterruptNotice.identifier))
    XCTAssertEqual(MicInterruptNotice.copy(zh: true).body, "录音已被打断暂停，点击回到 App 续录")
    XCTAssertFalse(MicInterruptNotice.copy(zh: false).body.isEmpty)
  }

  func testMicKillRecoveryLaunchActions() {
    XCTAssertEqual(MicKillRecovery.launchAction(wasActive: false, source: "mic", hasCredentials: true, foreground: true), .none)
    XCTAssertEqual(MicKillRecovery.launchAction(wasActive: true, source: "ble", hasCredentials: true, foreground: true), .restoreBLE)
    XCTAssertEqual(MicKillRecovery.launchAction(wasActive: true, source: "ble", hasCredentials: false, foreground: true), .clearStale)
    XCTAssertEqual(MicKillRecovery.launchAction(wasActive: true, source: "mic", hasCredentials: false, foreground: true), .clearStale)
    XCTAssertEqual(MicKillRecovery.launchAction(wasActive: true, source: "mic", hasCredentials: true, foreground: true), .autoRecoverNow)
    XCTAssertEqual(MicKillRecovery.launchAction(wasActive: true, source: "mic", hasCredentials: true, foreground: false), .deferUntilForeground)
  }

  func testRecordingAttributesDecodesApnsUnixTimestamp() throws {
    if #available(iOS 16.1, *) {
      let apnsAttrs = Data(#"{"startedAt":1767034800}"#.utf8)
      let decoded = try JSONDecoder().decode(RecordingAttributes.self, from: apnsAttrs)
      XCTAssertEqual(decoded.startedAt, Date(timeIntervalSince1970: 1_767_034_800))

      let local = RecordingAttributes(startedAt: Date(timeIntervalSince1970: 1_767_034_800))
      let roundTripped = try JSONDecoder().decode(RecordingAttributes.self, from: try JSONEncoder().encode(local))
      XCTAssertEqual(roundTripped.startedAt?.timeIntervalSince1970 ?? 0, 1_767_034_800, accuracy: 0.001)
    }
  }

  func testGlanceStateSuppressesPlainRecordingAndHonorsSilentLiveSummary() {
    if #available(iOS 17.0, *) {
      let nowMs: Int64 = 1_767_034_800_000
      let runningStatus: [String: Any] = ["running": true, "source": "mic", "pending": 0]
      let plain = Glance.state(runningStatus, talk: nil, talkAt: 0, glance: true, markedAt: 0, todayS: 300, now: nowMs)
      XCTAssertFalse(GlanceModel.shouldShowLiveActivity(state: plain, glanceEnabled: true, nowSec: nowMs / 1000))

      let liveTalk: [String: Any] = [
        "state": "done",
        "summarized": true,
        "conversation_id": "c2026123001",
        "title": "晚间同步",
        "summary": "确认双端推送与隐私红线。",
        "speakers": ["Alice", "Bob"],
        "speaker_count": 2,
        "updated_at": 1_767_034_800,
        "stale_after": 1_767_036_600,
      ]
      let withSummary = Glance.state(runningStatus, talk: liveTalk, talkAt: nowMs, glance: true, markedAt: 0, todayS: 300, now: nowMs)
      XCTAssertTrue(GlanceModel.shouldShowLiveActivity(state: withSummary, glanceEnabled: true, nowSec: nowMs / 1000))
      XCTAssertFalse(GlanceModel.shouldShowLiveActivity(state: withSummary, glanceEnabled: false, nowSec: nowMs / 1000))
      XCTAssertEqual(withSummary?.talk?.conversationId, "c2026123001")
      XCTAssertEqual(withSummary?.talk?.speakers, ["Alice", "Bob"])

      // P1-7: Title-only without non-empty summary must never activate live summary.
      let titleOnlyTalk: [String: Any] = [
        "state": "done",
        "summarized": true,
        "conversation_id": "c2026123002",
        "title": "仅有标题",
        "summary": "   ",
        "updated_at": 1_767_034_800,
        "stale_after": 1_767_036_600,
      ]
      let titleOnlyState = Glance.state(runningStatus, talk: titleOnlyTalk, talkAt: nowMs, glance: true, markedAt: 0, todayS: 300, now: nowMs)
      XCTAssertFalse(GlanceModel.shouldShowLiveActivity(state: titleOnlyState, glanceEnabled: true, nowSec: nowMs / 1000))

      // P1-4: Stale or expired live summary hides title/body/deep-link and dismisses on resume.
      let activeState = withSummary!
      XCTAssertNotNil(GlanceModel.activeDisplayTalk(activeState, stale: false, nowSec: nowMs / 1000))
      XCTAssertNil(GlanceModel.activeDisplayTalk(activeState, stale: true, nowSec: nowMs / 1000))
      XCTAssertTrue(GlanceModel.isHiddenStaleSummary(activeState, stale: true, nowSec: nowMs / 1000))
      XCTAssertNil(GlanceLink.url(for: activeState, stale: true, nowSec: nowMs / 1000))
      XCTAssertEqual(GlanceModel.islandSpec(activeState, stale: true, nowSec: nowMs / 1000).trailing, .hiddenSummary)
      XCTAssertNil(GlanceModel.resolveLiveSummaryState(
        localState: plain,
        existingRemoteState: activeState,
        existingRemoteStale: true,
        glanceEnabled: true,
        nowSec: nowMs / 1000))

      // P1-6: Hardware OTA activities never observe or report apns_live_update tokens,
      // and transitioning between summary and OTA requires replacing the activity (never reusing in-place).
      XCTAssertFalse(GlanceModel.shouldObserveUpdateToken(mode: .updating))
      XCTAssertTrue(GlanceModel.shouldObserveUpdateToken(mode: .recording))
      XCTAssertTrue(GlanceModel.needsActivityReplacement(existingMode: .recording, targetMode: .updating))
      XCTAssertTrue(GlanceModel.needsActivityReplacement(existingMode: .updating, targetMode: .recording))
      XCTAssertFalse(GlanceModel.needsActivityReplacement(existingMode: .recording, targetMode: .recording))
      XCTAssertFalse(GlanceModel.needsActivityReplacement(existingMode: .updating, targetMode: .updating))
      XCTAssertFalse(GlanceModel.needsActivityReplacement(existingMode: nil, targetMode: .updating))

      // P1-7: Placeholder empty summaries are filtered identically to Server and Android.
      for shell in ["无摘要", "暂无", "无内容", "无", "...", "…", "-", "--", "none", "N/A", "null"] {
        let shellTalk = GlanceTalk(going: false, people: 1, minutes: 0, topic: nil, summarized: true, todos: 0,
                                   conversationId: "c_shell", title: "周会", summary: shell,
                                   speakers: ["Alice"], updatedAt: nowMs / 1000, staleAfter: nowMs / 1000 + 1800)
        XCTAssertFalse(shellTalk.hasLiveSummary, "placeholder summary '\(shell)' must be skipped")
      }

      // P1-6: clearLiveSummary invokes completion only after its async teardown completes.
      let cleared = expectation(description: "clearLiveSummary completion")
      Glance.clearLiveSummary {
        XCTAssertTrue(Thread.isMainThread)
        cleared.fulfill()
      }
      wait(for: [cleared], timeout: 3.0)
    }
  }

  func testLiveActivityNoAppGroupFallbackAndNonEmptyExpiredViews() {
    if #available(iOS 17.0, *) {
      let nowSec: Int64 = 1_767_034_800
      let privateTitle = "私密会议标题"
      let privateSummary = "绝不能在过期态出现的私密正文内容"
      let localTalk = GlanceTalk(
        going: true,
        people: 2,
        minutes: 3,
        summarized: false,
        conversationId: "c_runner_nogroup",
        title: privateTitle,
        summary: privateSummary,
        speakers: ["Alice", "Bob"],
        updatedAt: nowSec,
        staleAfter: nowSec + 1800,
        ownerKey: "owner-local"
      )
      let localState = GlanceState(
        mode: .recording,
        source: "mic",
        talk: localTalk,
        ownerKey: "owner-local",
        sessionGen: 5
      )
      let remoteState = GlanceState(
        mode: .recording,
        source: "mic",
        talk: GlanceTalk(
          going: false,
          people: 1,
          summarized: true,
          conversationId: "c_remote_only",
          title: privateTitle,
          summary: privateSummary,
          updatedAt: nowSec,
          staleAfter: nowSec + 1800
        ),
        ownerKey: nil,
        sessionGen: nil
      )

      // No App Group: local Runner activity displays; remote push stays fail-closed.
      XCTAssertFalse(GlanceSessionStore.hasSharedContainer(appGroupId: nil, containerURL: { _ in nil }))
      XCTAssertFalse(GlanceSessionStore.hasSharedContainer(appGroupId: "group.example.missing", containerURL: { _ in nil }))
      XCTAssertTrue(GlanceSessionStore.hasSharedContainer(appGroupId: "group.example.ok", containerURL: { _ in URL(fileURLWithPath: "/tmp") }))

      XCTAssertEqual(
        GlanceModel.activeDisplayTalk(localState, stale: false, nowSec: nowSec, session: nil,
                                      requireSession: true, hasSharedContainer: false)?.conversationId,
        "c_runner_nogroup"
      )
      XCTAssertEqual(
        GlanceLink.url(for: localState, stale: false, nowSec: nowSec, session: nil,
                       requireSession: true, hasSharedContainer: false)?.absoluteString,
        "alldayrec://conversation/c_runner_nogroup"
      )
      XCTAssertNil(
        GlanceModel.activeDisplayTalk(remoteState, stale: false, nowSec: nowSec, session: nil,
                                      requireSession: true, hasSharedContainer: false)
      )
      XCTAssertNil(
        GlanceLink.url(for: remoteState, stale: false, nowSec: nowSec, session: nil,
                       requireSession: true, hasSharedContainer: false)
      )

      // With App Group: missing or mismatched session fails closed even for local activity.
      XCTAssertNil(
        GlanceModel.activeDisplayTalk(localState, stale: false, nowSec: nowSec, session: nil,
                                      requireSession: true, hasSharedContainer: true)
      )
      let wrongScope = GlanceModel.SessionScope(ownerKey: "owner-other", server: nil, accountId: nil, generation: 5, floorSec: 0)
      XCTAssertNil(
        GlanceModel.activeDisplayTalk(localState, stale: false, nowSec: nowSec, session: wrongScope,
                                      requireSession: true, hasSharedContainer: true)
      )

      // Expired / stale state: neutral copy with zero engineering jargon and zero private conversation text.
      let expiredCopy = [
        Words.expiredSummaryTitle,
        Words.expiredSummarySubtitle,
        Words.expiredSummaryExpandedSubtitle,
        Words.compactTrailing(.hiddenSummary, limited: false),
        Words.compactTrailing(.hiddenSummary, limited: true),
      ]
      for text in expiredCopy {
        XCTAssertFalse(text.isEmpty, "expired Live Activity copy must never be empty")
        XCTAssertFalse(text.contains(privateTitle))
        XCTAssertFalse(text.contains(privateSummary))
        for jargon in ["App Group", "Session", "stale", "ActivityKit", "Token"] {
          XCTAssertFalse(text.localizedCaseInsensitiveContains(jargon), "copy must not contain jargon '\(jargon)': \(text)")
        }
      }

      // Expired Lock Screen and Dynamic Island views must render non-empty geometry (never 1pt Color.clear or EmptyView).
      let lockHost = UIHostingController(rootView: LockScreenView(s: localState, stale: true))
      let lockSize = lockHost.sizeThatFits(in: CGSize(width: 360, height: 200))
      XCTAssertGreaterThan(lockSize.height, 30, "expired LockScreenView must not collapse to a 1pt blank bar")

      let compactLeadSize = UIHostingController(rootView: CompactLeadingView(s: localState, stale: true))
        .sizeThatFits(in: CGSize(width: 60, height: 40))
      XCTAssertGreaterThanOrEqual(compactLeadSize.width, 20)
      XCTAssertGreaterThanOrEqual(compactLeadSize.height, 20)

      let compactTrailSize = UIHostingController(rootView: CompactTrailingView(s: localState, stale: true))
        .sizeThatFits(in: CGSize(width: 80, height: 40))
      XCTAssertGreaterThan(compactTrailSize.width, 10)
      XCTAssertGreaterThan(compactTrailSize.height, 10)

      let minimalSize = UIHostingController(rootView: MinimalView(s: localState, stale: true))
        .sizeThatFits(in: CGSize(width: 60, height: 40))
      XCTAssertGreaterThanOrEqual(minimalSize.width, 20)
      XCTAssertGreaterThanOrEqual(minimalSize.height, 20)

      let expandedSize = UIHostingController(rootView: ExpandedGallery(s: localState, stale: true))
        .sizeThatFits(in: CGSize(width: 360, height: 200))
      XCTAssertGreaterThan(expandedSize.height, 50)

      // Lifecycle expiry schedules cleanup at staleAfter and ends expired/stale activities.
      XCTAssertEqual(GlanceModel.expiryCleanupDelay(state: localState, nowSec: nowSec), 1800)
      XCTAssertEqual(GlanceModel.expiryCleanupDelay(state: localState, nowSec: nowSec + 1800), 0)
      let plan = GlanceModel.plan(
        recording: false,
        activities: [GlanceActivity(startedAt: Date(timeIntervalSince1970: Double(nowSec)), state: .stale)],
        pendingTarget: nil,
        appActive: false,
        supportsScheduled: false,
        now: Date(timeIntervalSince1970: Double(nowSec + 1800))
      )
      XCTAssertTrue(plan.endAll)
    }
  }

}
