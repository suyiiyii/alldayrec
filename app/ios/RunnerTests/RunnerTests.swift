import AVFoundation
import Flutter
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

}
