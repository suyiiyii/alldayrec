// The Live Activity model (GlanceModel.swift): status mode, upload/backlog warnings, urgency and the 8-hour renewal
// plan. Foundation only:
//   cd app/ios && swiftc -o /tmp/livecheck LiveActivity/GlanceModel.swift "$PWD/LiveCheck/main.swift" && /tmp/livecheck
import Dispatch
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
check(GlanceModel.uploadIssue(noteCode: "rejected", fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 0), .blocked,
      "discarded undecodable audio is an alert")
// After Uploader's .ok clears haltedAt and note, the card returns to normal.
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 0), nil,
      "upload success clears a previous halt")

// MARK: pending snapshot + privacy

let t0 = Date(timeIntervalSince1970: 1_800_000_000)
let full = GlanceState(
  mode: .paused, source: "ble", deviceName: "D3200-A1B2", pausedUntil: t0, battery: 12, behindS: 300,
  pendingPieces: 4, pendingAgeS: 180, uploadIssue: .failing, pausable: true, markedAt: Date(timeIntervalSince1970: 1))
let neutral = full.neutralForPending
check(neutral.mode, .recording, "pending snapshot is neutral mode")
check(neutral.source, "ble", "pending snapshot keeps source")
check(neutral.deviceName, nil, "pending snapshot drops Bluetooth name")
check(neutral.pausedUntil, nil, "pending snapshot drops pause date")
check(neutral.battery, nil, "pending snapshot drops battery")
check(neutral.behindS, 0, "pending snapshot drops recorder backlog")
check(neutral.pendingPieces, 0, "pending snapshot drops pending count")
check(neutral.pendingAgeS, 0, "pending snapshot drops pending age")
check(neutral.uploadIssue, nil, "pending snapshot drops upload issue")
check(neutral.pausable, false, "pending snapshot drops pausable")
check(neutral.markedAt, nil, "pending snapshot drops mark")
check(neutral.talk, nil, "pending snapshot drops conversation")
check(neutral.todayS, 0, "pending snapshot drops today's duration")
var armed = GlanceState(mode: .recording, source: "ble", talk: GlanceTalk(going: true, people: 2, minutes: 3, topic: "x"))
check(armed.neutralForPending.talk, nil, "armed conversation stripped")

// MARK: cadence

let base = Date(timeIntervalSince1970: 1_800_000_000)
check(GlanceModel.shouldPush(now: base, last: base, contentChanged: true, severityChanged: false, urgent: true), true, "mark urgent")
check(GlanceModel.shouldPush(now: base.addingTimeInterval(1), last: base, contentChanged: false, severityChanged: true, urgent: false), true,
      "severity change immediate")
check(GlanceModel.shouldPush(now: base.addingTimeInterval(9), last: base, contentChanged: true, severityChanged: false, urgent: false), false,
      "content change throttled under 10 s")
check(GlanceModel.shouldPush(now: base.addingTimeInterval(10), last: base, contentChanged: true, severityChanged: false, urgent: false), true,
      "content change after 10 s")
check(GlanceModel.shouldPush(now: base.addingTimeInterval(299), last: base, contentChanged: false, severityChanged: false, urgent: false), false,
      "unchanged before heartbeat")
check(GlanceModel.shouldPush(now: base.addingTimeInterval(300), last: base, contentChanged: false, severityChanged: false, urgent: false), true,
      "unchanged heartbeat")

// Normal recording: ticks every 2 s for an hour, content changes once a minute. A tick's push count stays ~60/hour.
var normalPushes = 0
var lastPush = Date.distantPast
for s in stride(from: 0.0, through: 3600.0, by: 2.0) {
  let now = base.addingTimeInterval(s)
  let changed = s > 0 && Int(s) % 60 == 0
  if GlanceModel.shouldPush(now: now, last: lastPush, contentChanged: changed, severityChanged: false, urgent: false) {
    normalPushes += 1; lastPush = now
  }
}
check(normalPushes >= 60 && normalPushes <= 65, true, "normal recording ~1 push/min (got \(normalPushes)/hour)")

// Concentrated catch-up: content changes every second for a minute, requests arrive every 0.1 s. At most one/10 s.
var burstPushes = 0
lastPush = Date.distantPast
for s in stride(from: 0.0, through: 60.0, by: 0.1) {
  let now = base.addingTimeInterval(s)
  if GlanceModel.shouldPush(now: now, last: lastPush, contentChanged: s > 0, severityChanged: false, urgent: false) {
    burstPushes += 1; lastPush = now
  }
}
check(burstPushes >= 6 && burstPushes <= 8, true, "catch-up throttled to <=1/10 s (got \(burstPushes)/min)")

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

// near the limit in the background: request(start:) is foreground-only, so wait for the next foreground
p = GlanceModel.plan(recording: true, activities: [active], pendingTarget: nil, appActive: false, supportsScheduled: true,
                     now: t0.addingTimeInterval(8 * hour - 120))
check(p.startNow, false, "no background start")
check(p.scheduleAt, nil, "no scheduled start from the background")
check(p.wait, true, "older iOS waits in the background")
p = GlanceModel.plan(recording: true, activities: [active], pendingTarget: nil, appActive: false, supportsScheduled: false,
                     now: t0.addingTimeInterval(8 * hour - 120))
check(p.wait, true, "older iOS waits in the background")
check(p.startNow, false, "older iOS cannot start in the background")

// early in the background also cannot schedule a pending card
p = GlanceModel.plan(recording: true, activities: [active], pendingTarget: nil, appActive: false, supportsScheduled: true,
                     now: t0.addingTimeInterval(hour))
check(p.scheduleAt, nil, "background never schedules a pending card")

// an activity from an older build without startedAt is treated as old and replaced in the foreground
p = GlanceModel.plan(recording: true, activities: [.init(startedAt: nil, state: .active)], pendingTarget: nil, appActive: true,
                     supportsScheduled: true, now: t0.addingTimeInterval(hour))
check(p.startNow, true, "old card without startedAt is replaced in foreground")
check(p.scheduleAt, t0.addingTimeInterval(hour + 8 * hour + gap), "replacement schedules its renewal")
p = GlanceModel.plan(recording: true, activities: [.init(startedAt: nil, state: .active)], pendingTarget: nil, appActive: false,
                     supportsScheduled: true, now: t0.addingTimeInterval(hour))
check(p.startNow, false, "old card waits in background")
check(p.scheduleAt, nil, "old card does not loop scheduling")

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

// a pending activity whose time is still hours away (for example the card was dismissed) must not block recovery
p = GlanceModel.plan(recording: true, activities: [pending], pendingTarget: target, appActive: true, supportsScheduled: true,
                     now: t0.addingTimeInterval(hour))
check(p.wait, false, "far-off pending does not wait")
check(p.endPending, true, "far-off pending is cancelled")
check(p.startNow, true, "foreground starts a usable card now")
check(p.scheduleAt, t0.addingTimeInterval(hour + 8 * hour + gap), "new card schedules renewal")

// pending just outside the ±60 s window is cancelled too
p = GlanceModel.plan(recording: true, activities: [.init(startedAt: target, state: .pending)], pendingTarget: target,
                     appActive: true, supportsScheduled: true, now: target.addingTimeInterval(-61))
check(p.wait, false, "pending 61 s early is not waited for")
check(p.endPending, true, "pending 61 s early cancelled")
check(p.startNow, true, "foreground starts card")
p = GlanceModel.plan(recording: true, activities: [.init(startedAt: target, state: .pending)], pendingTarget: target,
                     appActive: true, supportsScheduled: true, now: target.addingTimeInterval(61))
check(p.endPending, true, "pending 61 s late cancelled")
check(p.startNow, true, "foreground starts after late pending")

// privacy off: pending snapshot is reset even if its target matches the current cycle
p = GlanceModel.plan(recording: true, activities: [active, pending], pendingTarget: nil, appActive: true, supportsScheduled: true,
                     now: t0.addingTimeInterval(hour))
check(p.endPending, true, "privacy reset cancels pending")
check(p.scheduleAt, t0.addingTimeInterval(8 * hour + gap), "privacy reset reschedules neutral pending")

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

// MARK: today ledger (P1 #5) + 5000-piece lookup performance (P1 #4/#6)

var ledger = TodayLedger()
ledger.addLive(name: "a.ogg", day: "2027-01-15", seconds: 30)
ledger.addLive(name: "b.ogg", day: "2027-01-16", seconds: 20)
ledger.addLive(name: "a.ogg", day: "2027-01-15", seconds: 30)  // duplicate name ignored
check(ledger.seconds(day: "2027-01-15"), 30.0, "today live")
check(ledger.seconds(day: "2027-01-16"), 20.0, "tomorrow live")
// Deleting yesterday's backlog piece must not clear today's total.
ledger.delete(name: "b.ogg", day: "2027-01-16", seconds: 20)
check(ledger.seconds(day: "2027-01-15"), 30.0, "yesterday delete leaves today")
check(ledger.seconds(day: "2027-01-16"), 20.0, "yesterday delete keeps yesterday")
ledger.delete(name: "a.ogg", day: "2027-01-15", seconds: 30)
check(ledger.seconds(day: "2027-01-15"), 30.0, "today deleted still counted")
ledger.delete(name: "a.ogg", day: "2027-01-15", seconds: 30)  // duplicate delete ignored
check(ledger.seconds(day: "2027-01-15"), 30.0, "duplicate delete ignored")
var restored = TodayLedger()
restored.restore(deleted: ledger.deleted)
restored.addLive(name: "c.ogg", day: "2027-01-16", seconds: 5)
check(restored.seconds(day: "2027-01-15"), 30.0, "persisted deleted restored per day")
check(restored.seconds(day: "2027-01-16"), 25.0, "restored plus live per day")

var perf = TodayLedger()
for i in 0..<5000 {
  perf.addLive(name: "1800000\(i)_g6_32000.ogg", day: "2027-01-15", seconds: 1)
}
let perfStart = DispatchTime.now().uptimeNanoseconds
var perfSum = 0.0
for _ in 0..<10_000 {
  perfSum += perf.seconds(day: "2027-01-15")
}
let perfMs = Double(DispatchTime.now().uptimeNanoseconds - perfStart) / 1_000_000
check(perfSum, 50_000_000.0, "5000-piece ledger sum")
check(perfMs < 200, true, "5000-piece tick lookup took \(perfMs) ms")
print(String(format: "today perf: 5000 pieces, 10000 tick lookups in %.2f ms", perfMs))

// MARK: deleted piece snapshot (RecordingToday.addDeleted reads the piece before Uploader.keep removes it)

do {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent("livecheck-\(UUID().uuidString)")
  let queueDir = root.appendingPathComponent("queue")
  let pieceDir = root.appendingPathComponent("pieces")
  try! fm.createDirectory(at: queueDir, withIntermediateDirectories: true)
  try! fm.createDirectory(at: pieceDir, withIntermediateDirectories: true)
  let suite = "livecheck-\(UUID().uuidString)"
  let prefs = UserDefaults(suiteName: suite)!
  defer {
    try? fm.removeItem(at: root)
    prefs.removePersistentDomain(forName: suite)
  }
  let start: Int64 = 1_800_000_000_000
  func oggPage(granule: UInt64) -> [UInt8] {
    var p = Array("OggS".utf8)
    p += [0, 0x04]  // version 0, EOS
    for i in 0..<8 { p.append(UInt8((granule >> (8 * UInt64(i))) & 0xff)) }
    p += [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]  // serial, sequence, crc
    p += [1, 2, 0xAB, 0xCD]  // one segment of two bytes
    return p
  }
  // A recorder piece's duration is its final Ogg page: once the file is gone the seconds cannot be recovered.
  let piece = pieceDir.appendingPathComponent("\(start)@LR-P1-0001.ogg")
  try! Data(oggPage(granule: 96_000)).write(to: piece)
  RecordingToday.bootstrap(queue: queueDir, archive: nil, prefs: prefs, now: start)
  RecordingToday.flush()
  check(RecordingToday.seconds(now: start, queue: queueDir, archive: nil, prefs: prefs), 0, "today starts empty")
  RecordingToday.addDeleted(piece)
  try! fm.removeItem(at: piece)  // Uploader.keep deletes the file right after addDeleted returns
  RecordingToday.flush()
  let dayKey = GlanceDay().key(start)
  check(RecordingToday.seconds(now: start, queue: queueDir, archive: nil, prefs: prefs), 2, "deleted piece keeps its seconds")
  check((prefs.dictionary(forKey: "glanceDeleted")?[dayKey] as? NSNumber)?.doubleValue, 2.0, "deleted seconds persisted")
}

print("livecheck ok")
