// The Live Activity model (GlanceModel.swift): status mode, upload/backlog warnings, urgency and the 8-hour renewal
// plan. Foundation only:
//   cd app/ios && swiftc -o /tmp/livecheck LiveActivity/GlanceModel.swift "$PWD/LiveCheck/main.swift" && /tmp/livecheck
import Foundation

func check<T: Equatable>(_ got: T, _ want: T, _ what: String = "", line: Int = #line) {
  if got != want { print("FAIL line \(line) \(what): got \(got), want \(want)"); exit(1) }
}

// MARK: deep links

check(GlanceLink.host(URL(string: "alldayrec://live")!), "live", "live host")
check(GlanceLink.host(URL(string: "alldayrec://device")!), "device", "device host")
check(GlanceLink.host(URL(string: "alldayrec://upload")!), "upload", "upload host")
check(GlanceLink.host(URL(string: "https://live")!), nil, "other scheme")
check(GlanceLink.host(URL(string: "alldayrec://other")!), nil, "other host")
check(GlanceLink.url(source: "ble", uploadIssue: nil)?.absoluteString, "alldayrec://device", "ble link")
check(GlanceLink.url(source: "mic", uploadIssue: nil)?.absoluteString, "alldayrec://live", "mic link")
check(GlanceLink.url(source: "ble", uploadIssue: "failing")?.absoluteString, "alldayrec://upload", "upload link")

// MARK: mode

let now: Int64 = 1_800_000_000_000
check(GlanceModel.mode(running: false, source: "mic", connected: true, hwRecording: nil, pausedUntil: 0, now: now), nil, "not running")
check(GlanceModel.mode(running: true, source: "mic", connected: false, hwRecording: nil, pausedUntil: now + 1000, now: now), .recording, "mic")
check(GlanceModel.mode(running: true, source: "ble", connected: false, hwRecording: true, pausedUntil: now + 1000, now: now), .away,
      "disconnected wins over pause")
check(GlanceModel.mode(running: true, source: "ble", connected: true, hwRecording: true, pausedUntil: now + 1000, now: now), .paused, "paused")
check(GlanceModel.mode(running: true, source: "ble", connected: true, hwRecording: false, pausedUntil: now - 1000, now: now), .idle, "idle")
check(GlanceModel.mode(running: true, source: "ble", connected: true, hwRecording: true, pausedUntil: now - 1000, now: now), .recording, "ble recording")

// MARK: upload issues and urgency

check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 0), nil, "calm")
check(GlanceModel.uploadIssue(noteCode: "uploadFailed", fails: 1, haltedAt: 0, pending: 1, pendingAgeS: 5, behindS: 0), nil,
      "one transient failure is not shown")
check(GlanceModel.uploadIssue(noteCode: "uploadFailed", fails: 2, haltedAt: 0, pending: 1, pendingAgeS: 5, behindS: 0), .failing,
      "two failures in a row")
check(GlanceModel.uploadIssue(noteCode: "uploadFailed", fails: 2, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 0), .failing,
      "failing without a queue")
check(GlanceModel.uploadIssue(noteCode: "uploadUnauthorized", fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 0), .blocked, "auth")
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 1, pending: 0, pendingAgeS: 0, behindS: 0), .blocked, "halted")
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 1, pendingAgeS: 0, behindS: 60), .backlog, "recorder backlog at 60 s")
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 1, pendingAgeS: 0, behindS: 59), nil, "recorder backlog under 60 s")
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 1, pendingAgeS: 120, behindS: 0), .backlog, "phone backlog at 120 s")
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 1, pendingAgeS: 119, behindS: 0), nil, "phone backlog under 120 s")
check(GlanceModel.uploadIssue(noteCode: "uploadRefused", fails: 5, haltedAt: 1, pending: 3, pendingAgeS: 300, behindS: 300), .blocked,
      "blocked outranks failing and backlog")
check(GlanceModel.uploadIssue(noteCode: "uploadFailed", fails: 3, haltedAt: 0, pending: 3, pendingAgeS: 300, behindS: 300), .failing,
      "failing outranks backlog")

check(GlanceModel.severity(mode: .recording, battery: 80, uploadIssue: nil, behindS: 0), .normal, "normal green")
check(GlanceModel.severity(mode: .recording, battery: 20, uploadIssue: nil, behindS: 0), .attention, "low battery at 20")
check(GlanceModel.severity(mode: .recording, battery: 21, uploadIssue: nil, behindS: 0), .normal, "battery at 21")
check(GlanceModel.severity(mode: .away, battery: 90, uploadIssue: nil, behindS: 0), .alert, "away is red")
check(GlanceModel.severity(mode: .idle, battery: 90, uploadIssue: nil, behindS: 0), .alert, "idle is red")
check(GlanceModel.severity(mode: .paused, battery: 90, uploadIssue: nil, behindS: 0), .attention, "paused is amber")
check(GlanceModel.severity(mode: .recording, battery: 90, uploadIssue: .failing, behindS: 0), .alert, "upload failure is not green")
check(GlanceModel.severity(mode: .recording, battery: 90, uploadIssue: .backlog, behindS: 0), .attention, "backlog is amber")
check(GlanceModel.needsAttention(mode: .recording, battery: 80, uploadIssue: nil, behindS: 0), false, "calm compact")
check(GlanceModel.needsAttention(mode: .recording, battery: 15, uploadIssue: nil, behindS: 0), true, "low battery compact")

// MARK: renewal plan

let t0 = Date(timeIntervalSince1970: 1_800_000_000)
let hour: TimeInterval = 3600
let gap = GlanceModel.scheduleGapS

// not recording ends everything, pending included
var p = GlanceModel.plan(recording: false, activities: [.init(startedAt: t0, state: .active)], pendingTarget: nil,
                         appActive: true, supportsScheduled: true, now: t0.addingTimeInterval(hour))
check(p.endAll, true, "stop ends active")
check(p.wait, false, "stop is not wait")
p = GlanceModel.plan(recording: false, activities: [.init(startedAt: t0.addingTimeInterval(8 * hour), state: .pending)],
                     pendingTarget: t0.addingTimeInterval(8 * hour), appActive: false, supportsScheduled: true, now: t0.addingTimeInterval(hour))
check(p.endAll, true, "stop ends pending")
p = GlanceModel.plan(recording: false, activities: [], pendingTarget: nil, appActive: true, supportsScheduled: true, now: t0)
check(p.endAll, false, "nothing to end")

// active early: update and schedule the next one on iOS 26+
let active = GlanceActivity(startedAt: t0, state: .active)
p = GlanceModel.plan(recording: true, activities: [active], pendingTarget: nil, appActive: true, supportsScheduled: true,
                     now: t0.addingTimeInterval(hour))
check(p.update, true, "early update")
check(p.startNow, false, "early no start")
check(p.endPending, false, "early no endPending")
check(p.scheduleAt, t0.addingTimeInterval(8 * hour + gap), "schedule at the 8-hour limit + 2 s")
p = GlanceModel.plan(recording: true, activities: [active], pendingTarget: nil, appActive: true, supportsScheduled: false,
                     now: t0.addingTimeInterval(hour))
check(p.scheduleAt, nil, "no scheduled start on older iOS")
check(p.update, true, "older iOS still updates")

// duplicate active activities: keep the newest, end extras
let newer = GlanceActivity(startedAt: t0.addingTimeInterval(60), state: .active)
p = GlanceModel.plan(recording: true, activities: [active, newer], pendingTarget: nil, appActive: true, supportsScheduled: true,
                     now: t0.addingTimeInterval(hour))
check(p.endExtraActive, true, "duplicate active is ended")
check(p.update, true, "newest stays updated")

// near the limit in the foreground: replace now with a fresh 8 hours
p = GlanceModel.plan(recording: true, activities: [active], pendingTarget: nil, appActive: true, supportsScheduled: true,
                     now: t0.addingTimeInterval(8 * hour - 120))
check(p.startNow, true, "foreground replaces near the limit")
check(p.update, false, "no update of the replaced activity")
check(p.scheduleAt, t0.addingTimeInterval(8 * hour - 120 + 8 * hour + gap), "new activity schedules its renewal")

// near the limit in the background: schedule the replacement (iOS 26+), or wait (older)
p = GlanceModel.plan(recording: true, activities: [active], pendingTarget: nil, appActive: false, supportsScheduled: true,
                     now: t0.addingTimeInterval(8 * hour - 120))
check(p.startNow, false, "no background start")
check(p.scheduleAt, t0.addingTimeInterval(8 * hour + gap), "background schedules at expiry")
check(p.wait, false, "scheduled, not wait")
p = GlanceModel.plan(recording: true, activities: [active], pendingTarget: nil, appActive: false, supportsScheduled: false,
                     now: t0.addingTimeInterval(8 * hour - 120))
check(p.wait, true, "older iOS waits in the background")
check(p.startNow, false, "older iOS cannot start in the background")

// an existing scheduled renewal for this activity: update only, no duplicate
let target = t0.addingTimeInterval(8 * hour + gap)
let pending = GlanceActivity(startedAt: target, state: .pending)
p = GlanceModel.plan(recording: true, activities: [active, pending], pendingTarget: target, appActive: true, supportsScheduled: true,
                     now: t0.addingTimeInterval(hour))
check(p.update, true, "update while pending exists")
check(p.scheduleAt, nil, "no second scheduled activity")
check(p.startNow, false, "no early start while pending exists")
check(p.endPending, false, "valid pending kept")
p = GlanceModel.plan(recording: true, activities: [active, pending], pendingTarget: target, appActive: false, supportsScheduled: true,
                     now: t0.addingTimeInterval(8 * hour - 120))
check(p.startNow, false, "background lets pending take over")
check(p.scheduleAt, nil, "no second schedule near the limit")
check(p.endPending, false, "valid pending kept near the limit")

// a pending activity for a different cycle is cancelled and replaced
let staleTarget = t0.addingTimeInterval(-hour)
p = GlanceModel.plan(recording: true, activities: [active, .init(startedAt: staleTarget, state: .pending)], pendingTarget: staleTarget,
                     appActive: true, supportsScheduled: true, now: t0.addingTimeInterval(hour))
check(p.endPending, true, "stale pending cancelled")
check(p.scheduleAt, t0.addingTimeInterval(8 * hour + gap), "stale pending replaced")

// no active: foreground starts one and schedules; background waits
p = GlanceModel.plan(recording: true, activities: [], pendingTarget: nil, appActive: true, supportsScheduled: true, now: t0)
check(p.startNow, true, "foreground starts when none is active")
check(p.scheduleAt, t0.addingTimeInterval(8 * hour + gap), "first activity schedules its renewal")
p = GlanceModel.plan(recording: true, activities: [], pendingTarget: nil, appActive: false, supportsScheduled: true, now: t0)
check(p.startNow, false, "background cannot start from scratch")
check(p.wait, true, "background waits for the front")

// a valid pending activity with no active one: wait for it to start
p = GlanceModel.plan(recording: true, activities: [pending], pendingTarget: target, appActive: true, supportsScheduled: true,
                     now: t0.addingTimeInterval(8 * hour - 5))
check(p.wait, true, "pending about to start")
check(p.startNow, false, "no duplicate before pending starts")
check(p.endPending, false, "pending kept")

// a pending activity whose time passed without starting: foreground replaces it
p = GlanceModel.plan(recording: true, activities: [.init(startedAt: t0.addingTimeInterval(hour), state: .pending)],
                     pendingTarget: t0.addingTimeInterval(hour), appActive: true, supportsScheduled: true, now: t0.addingTimeInterval(2 * hour))
check(p.endPending, true, "expired pending cancelled")
check(p.startNow, true, "foreground starts after expired pending")

// MARK: local day

var cal = Calendar(identifier: .gregorian)
cal.timeZone = TimeZone(identifier: "UTC")!
let day = GlanceDay(calendar: cal)
let noon = Int64(Date(timeIntervalSince1970: 1_800_000_000).timeIntervalSince1970 * 1000)
let b = day.bounds(noon)
check(b.end - b.start, 86_400_000, "a UTC day is 24 h")
check(day.key(noon), "2027-01-15", "day key")
check(day.key(b.start), "2027-01-15", "day start key")
check(day.key(b.end), "2027-01-16", "next day key")

print("livecheck ok")
