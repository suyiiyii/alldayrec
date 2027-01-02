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
check(GlanceLink.url(source: "ble", uploadIssue: "backlog")?.absoluteString, "alldayrec://upload", "backlog link")
check(GlanceLink.url(source: "ble", uploadIssue: "stalled")?.absoluteString, "alldayrec://device", "ble stalled opens device page")
check(GlanceLink.url(source: "mic", uploadIssue: "stalled")?.absoluteString, "alldayrec://upload", "mic stalled opens upload page")

// MARK: mode

let now: Int64 = 1_800_000_000_000
check(GlanceModel.mode(running: false, source: "mic", connected: true, hwRecording: nil, pausedUntil: 0, now: now), nil, "not running")
check(GlanceModel.mode(running: true, source: "mic", connected: false, hwRecording: nil, pausedUntil: now + 1000, now: now), .recording, "mic")
check(GlanceModel.mode(running: true, source: "ble", connected: false, hwRecording: true, pausedUntil: now + 1000, now: now), .away,
      "disconnected wins over pause")
check(GlanceModel.mode(running: true, source: "ble", connected: true, hwRecording: true, pausedUntil: now + 1000, now: now), .paused, "paused")
check(GlanceModel.mode(running: true, source: "ble", connected: true, hwRecording: false, pausedUntil: now - 1000, now: now), .idle, "idle")
check(GlanceModel.mode(running: true, source: "ble", connected: true, hwRecording: true, pausedUntil: now - 1000, now: now), .recording, "ble recording")

// MARK: behindSeconds and upload issues

check(GlanceModel.behindSeconds(owedS: 0, stuckS: 0, leftKb: 0, etaS: 0), 0, "caught up")
check(GlanceModel.behindSeconds(owedS: 240, stuckS: 0, leftKb: 0, etaS: 0), 240, "bean 4 min routine sync")
check(GlanceModel.behindSeconds(owedS: 0, stuckS: 180, leftKb: 0, etaS: 0), 180, "bean stuck files")
check(GlanceModel.behindSeconds(owedS: 0, stuckS: 0, leftKb: 20, etaS: 0), 8, "LR small sync without ETA does not trip backlog")
check(GlanceModel.behindSeconds(owedS: 0, stuckS: 0, leftKb: 600, etaS: 240), 240, "LR uses ETA when measured")
check(GlanceModel.behindSeconds(owedS: 0, stuckS: 0, leftKb: 6000, etaS: 0), 2400, "LR large backlog without ETA estimates audio duration")

check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 0), nil, "calm")
check(GlanceModel.uploadIssue(noteCode: "uploadFailed", fails: 1, haltedAt: 0, pending: 1, pendingAgeS: 5, behindS: 0), nil,
      "one transient failure is not shown")
check(GlanceModel.uploadIssue(noteCode: "uploadFailed", fails: 2, haltedAt: 0, pending: 1, pendingAgeS: 5, behindS: 0), .failing,
      "two failures in a row")
check(GlanceModel.uploadIssue(noteCode: "uploadFailed", fails: 2, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 0), .failing,
      "failing without a queue")
check(GlanceModel.uploadIssue(noteCode: "uploadUnauthorized", fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 0), .blocked, "auth")
check(GlanceModel.uploadIssue(noteCode: "uploadForbidden", fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 0), .blocked, "forbidden")
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 1, pending: 0, pendingAgeS: 0, behindS: 0), .blocked, "halted")
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 240), nil, "4 min routine sync is calm")
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 1799), nil, "recorder backlog under 30 min is calm")
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 1800), .backlog, "recorder backlog at 30 min")
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 2, pendingAgeS: 599, behindS: 0), nil, "phone backlog under 10 min is calm")
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 2, pendingAgeS: 600, behindS: 0), .backlog, "phone backlog at 10 min")
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 240, syncStalled: true), .stalled,
      "stalled sync warns even under 30 min")
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 2400, syncStalled: true), .stalled,
      "stalled outranks backlog")
check(GlanceModel.uploadIssue(noteCode: "uploadRefused", fails: 5, haltedAt: 1, pending: 3, pendingAgeS: 900, behindS: 2400, syncStalled: true), .blocked,
      "blocked outranks failing, stalled and backlog")
check(GlanceModel.uploadIssue(noteCode: "uploadFailed", fails: 3, haltedAt: 0, pending: 3, pendingAgeS: 900, behindS: 2400, syncStalled: true), .failing,
      "failing outranks stalled and backlog")
check(GlanceModel.uploadIssue(noteCode: "rejected", fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 0), .blocked,
      "discarded undecodable audio is an alert")
// After Uploader's .ok clears haltedAt and note, the card returns to normal.
check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0, behindS: 0), nil,
      "upload success clears a previous halt")

// MARK: sync stall tracker (GlanceSyncWatch)

do {
  let s0 = Date(timeIntervalSince1970: 1_800_000_000)
  var w = GlanceSyncWatch()
  // Actively draining over 15 min: never stalls.
  for step in 0...15 {
    let t = s0.addingTimeInterval(Double(step) * 60)
    let rem = max(60, 600 - step * 30)
    check(w.observe(connected: true, phase: "catching", held: nil,
                    behindS: rem, stuckS: 0, leftKb: 0, doneKb: 0, now: t), false, "draining step \(step)")
  }
  // LR board: doneKb increasing resets stall clock; a fresh catch-up resetting doneKb -> 0 still tracks progress.
  w.reset()
  check(w.observe(connected: true, phase: "catching", held: nil,
                  behindS: 300, stuckS: 0, leftKb: 600, doneKb: 100, now: s0), false, "LR start")
  check(w.observe(connected: true, phase: "catching", held: nil,
                  behindS: 300, stuckS: 0, leftKb: 550, doneKb: 150, now: s0.addingTimeInterval(500)), false, "LR bytes moved")
  check(w.observe(connected: true, phase: "catching", held: nil,
                  behindS: 300, stuckS: 0, leftKb: 550, doneKb: 0, now: s0.addingTimeInterval(700)), false, "LR session reset")
  check(w.observe(connected: true, phase: "catching", held: nil,
                  behindS: 300, stuckS: 0, leftKb: 540, doneKb: 10, now: s0.addingTimeInterval(1000)), false, "LR new session progresses")

  // Intentionally held (bean closed file while recording, or live page open): never treated as stalled.
  w.reset()
  check(w.observe(connected: true, phase: "catching", held: "recording",
                  behindS: 240, stuckS: 0, leftKb: 0, doneKb: 0, now: s0), false, "held recording t=0")
  check(w.observe(connected: true, phase: "catching", held: "recording",
                  behindS: 240, stuckS: 0, leftKb: 0, doneKb: 0, now: s0.addingTimeInterval(3600)), false, "held recording 1h")
  check(w.observe(connected: true, phase: "catching", held: "live",
                  behindS: 240, stuckS: 0, leftKb: 0, doneKb: 0, now: s0.addingTimeInterval(7200)), false, "held live 2h")

  // Active catch-up stuck at 4 min (including +-5 s jitter): warns at 10 min.
  w.reset()
  check(w.observe(connected: true, phase: "catching", held: nil,
                  behindS: 240, stuckS: 0, leftKb: 0, doneKb: 0, now: s0), false, "stall t=0")
  check(w.observe(connected: true, phase: "catching", held: nil,
                  behindS: 245, stuckS: 0, leftKb: 0, doneKb: 0, now: s0.addingTimeInterval(300)), false, "stall jitter up")
  check(w.observe(connected: true, phase: "catching", held: nil,
                  behindS: 240, stuckS: 0, leftKb: 0, doneKb: 0, now: s0.addingTimeInterval(599)), false, "stall at 599 s")
  check(w.observe(connected: true, phase: "catching", held: nil,
                  behindS: 240, stuckS: 0, leftKb: 0, doneKb: 0, now: s0.addingTimeInterval(600)), true, "stalled at 600 s")

  // Growing backlog while stuck recovers immediately once behindS drops by >= 15 s from its peak.
  w.reset()
  check(w.observe(connected: true, phase: "catching", held: nil,
                  behindS: 240, stuckS: 0, leftKb: 0, doneKb: 0, now: s0), false, "grow t=0")
  check(w.observe(connected: true, phase: "catching", held: nil,
                  behindS: 840, stuckS: 0, leftKb: 0, doneKb: 0, now: s0.addingTimeInterval(600)), true, "growing stall at 600 s")
  check(w.observe(connected: true, phase: "catching", held: nil,
                  behindS: 820, stuckS: 0, leftKb: 0, doneKb: 0, now: s0.addingTimeInterval(630)), false, "recovers on 20 s drop from peak")

  // A file the bean parked for a next-day retry (phase stuck) is deferred, not stalled: the phone cannot hurry it.
  w.reset()
  check(w.observe(connected: true, phase: "stuck", held: nil,
                  behindS: 180, stuckS: 180, leftKb: 0, doneKb: 0, now: s0), false, "parked bean file t=0")
  check(w.observe(connected: true, phase: "stuck", held: nil,
                  behindS: 180, stuckS: 180, leftKb: 0, doneKb: 0, now: s0.addingTimeInterval(3600)), false, "parked bean file 1h")
  check(w.observe(connected: false, phase: "stuck", held: nil,
                  behindS: 180, stuckS: 180, leftKb: 0, doneKb: 0, now: s0), false, "disconnected stays calm")

  // Parked old files (stuck 10 min) beside an active catch-up that is progressing: not stalled.
  w.reset()
  check(w.observe(connected: true, phase: "catching", held: nil,
                  behindS: 240, stuckS: 600, leftKb: 0, doneKb: 0, now: s0), false, "stuck beside catch-up t=0")
  check(w.observe(connected: true, phase: "catching", held: nil,
                  behindS: 200, stuckS: 600, leftKb: 0, doneKb: 0, now: s0.addingTimeInterval(300)), false, "stuck beside catch-up progressing")
}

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
check(GlanceModel.severity(mode: .recording, battery: 100, uploadIssue: nil, behindS: 240), .normal, "4 min routine sync stays green")
check(GlanceModel.severity(mode: .recording, battery: 100, uploadIssue: nil, behindS: 1799), .normal, "29 min sync stays green")
check(GlanceModel.severity(mode: .recording, battery: 100, uploadIssue: nil, behindS: 1800), .attention, "30 min backlog is amber")
check(GlanceModel.severity(mode: .recording, battery: 20, uploadIssue: nil, behindS: 0), .attention, "low battery at 20")
check(GlanceModel.severity(mode: .recording, battery: 21, uploadIssue: nil, behindS: 0), .normal, "battery at 21")
check(GlanceModel.severity(mode: .away, battery: 90, uploadIssue: nil, behindS: 0), .alert, "away is red")
check(GlanceModel.severity(mode: .idle, battery: 90, uploadIssue: nil, behindS: 0), .alert, "idle is red")
check(GlanceModel.severity(mode: .paused, battery: 90, uploadIssue: nil, behindS: 0), .attention, "paused is amber")
check(GlanceModel.severity(mode: .recording, battery: 90, uploadIssue: .failing, behindS: 0), .alert, "upload failure is not green")
check(GlanceModel.severity(mode: .recording, battery: 90, uploadIssue: .stalled, behindS: 240), .attention, "stalled sync is amber")
check(GlanceModel.severity(mode: .recording, battery: 90, uploadIssue: .backlog, behindS: 0), .attention, "backlog is amber")
check(GlanceModel.needsAttention(mode: .recording, battery: 80, uploadIssue: nil, behindS: 240), false, "4 min routine sync calm compact")
check(GlanceModel.needsAttention(mode: .recording, battery: 15, uploadIssue: nil, behindS: 0), true, "low battery compact")

// MARK: decision table (Dynamic Island compact/minimal + shared Lock Screen / Expanded chips)

// 1. Calm BLE recording (caught up, todayS = 5h 5m)
do {
  let st = GlanceState(mode: .recording, source: "ble", battery: 100, behindS: 0, todayS: 18_300)
  check(GlanceModel.islandSpec(st),
        GlanceIslandSpec(severity: .normal, leadingSymbol: "waveform", minimalSymbol: "waveform", trailing: .today(18_300)),
        "calm BLE recording shows todayS")
  check(GlanceModel.chipKinds(st, stale: false), [.battery(100, low: false)], "calm BLE chips")
}

// 1b. Calm BLE recording just started (todayS = 0, battery available) -> battery fallback
do {
  let st = GlanceState(mode: .recording, source: "ble", battery: 95, behindS: 0, todayS: 0)
  check(GlanceModel.islandSpec(st),
        GlanceIslandSpec(severity: .normal, leadingSymbol: "waveform", minimalSymbol: "waveform", trailing: .battery(95)),
        "calm BLE just started shows battery")
}

// 1c. Calm phone mic just started (todayS = 0, no battery) -> recording fallback (never blank)
do {
  let st = GlanceState(mode: .recording, source: "mic", battery: nil, behindS: 0, todayS: 0)
  check(GlanceModel.islandSpec(st),
        GlanceIslandSpec(severity: .normal, leadingSymbol: "mic.fill", minimalSymbol: "mic.fill", trailing: .recording),
        "calm phone mic just started shows recording label")
}

// 2. Routine sync / small backlog (4 min on device, or 20 min on device, or phone queue < 10 min) -> calm green!
do {
  let st = GlanceState(mode: .recording, source: "ble", battery: 100, behindS: 240,
                       pendingPieces: 1, pendingAgeS: 120, uploadIssue: nil, todayS: 18_300)
  check(GlanceModel.islandSpec(st),
        GlanceIslandSpec(severity: .normal, leadingSymbol: "waveform", minimalSymbol: "waveform", trailing: .today(18_300)),
        "4 min routine sync keeps todayS in compact and waveform in minimal")
  check(GlanceModel.chipKinds(st, stale: false),
        [.battery(100, low: false), .recorderSync(behindS: 240, warn: false)],
        "4 min routine sync shows neutral device progress chip only, no backlog warning")

  let small20 = GlanceState(mode: .recording, source: "ble", battery: 88, behindS: 1200, uploadIssue: nil, todayS: 18_300)
  check(GlanceModel.islandSpec(small20),
        GlanceIslandSpec(severity: .normal, leadingSymbol: "waveform", minimalSymbol: "waveform", trailing: .today(18_300)),
        "20 min small backlog stays calm in compact")
  check(GlanceModel.chipKinds(small20, stale: false),
        [.battery(88, low: false), .recorderSync(behindS: 1200, warn: false)],
        "20 min small backlog chip is neutral")
}

// 2b. A high backlog the recorder holds on purpose (until recording stops, or parked) never warns
do {
  check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0,
                                behindS: 7200, behindDeferred: true), nil, "deferred 2 h is no issue")
  check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 3, pendingAgeS: 900,
                                behindS: 7200, behindDeferred: true), .backlog, "deferred device, old phone queue still warns")
  let st = GlanceState(mode: .recording, source: "ble", battery: 90, behindS: 7200, todayS: 18_300, behindDeferred: true)
  check(GlanceModel.islandSpec(st),
        GlanceIslandSpec(severity: .normal, leadingSymbol: "waveform", minimalSymbol: "waveform", trailing: .today(18_300)),
        "deferred 2 h backlog keeps the island calm")
  check(GlanceModel.chipKinds(st, stale: false),
        [.battery(90, low: false), .recorderSync(behindS: 7200, warn: false)], "deferred backlog chip is neutral")
  let data = try! JSONEncoder().encode(st)
  check(try! JSONDecoder().decode(GlanceState.self, from: data), st, "behindDeferred round-trips")
  let old = try! JSONDecoder().decode(GlanceState.self, from: Data(#"{"mode":"recording","behindS":2100}"#.utf8))
  check(old.behindDeferred, false, "old content state decodes as not deferred")
  check(GlanceModel.severity(mode: .recording, battery: 90, uploadIssue: nil, behindS: 2100), .attention,
        "undeferred 35 min still warns")
}

// 3. High recorder backlog (>= 30 min) -> amber alert, no redundant generic backlog chip
do {
  let st = GlanceState(mode: .recording, source: "ble", battery: 82, behindS: 2100,
                       pendingPieces: 0, pendingAgeS: 0, uploadIssue: .backlog, todayS: 18_300)
  check(GlanceModel.islandSpec(st),
        GlanceIslandSpec(severity: .attention, leadingSymbol: "exclamationmark",
                         minimalSymbol: "exclamationmark.triangle.fill", trailing: .alert(.backlog)),
        "35 min high recorder backlog triggers amber compact alert")
  check(GlanceModel.chipKinds(st, stale: false),
        [.battery(82, low: false), .recorderSync(behindS: 2100, warn: true)],
        "35 min high recorder backlog warns on device chip without duplicate pending chip")
}

// 3b. High phone upload queue backlog (>= 10 min) -> amber alert + phone queue chip
do {
  let st = GlanceState(mode: .recording, source: "ble", battery: 82, behindS: 0,
                       pendingPieces: 6, pendingAgeS: 720, uploadIssue: .backlog, todayS: 18_300)
  check(GlanceModel.islandSpec(st),
        GlanceIslandSpec(severity: .attention, leadingSymbol: "exclamationmark",
                         minimalSymbol: "exclamationmark.triangle.fill", trailing: .alert(.backlog)),
        "12 min phone upload backlog triggers amber compact alert")
  check(GlanceModel.chipKinds(st, stale: false),
        [.battery(82, low: false), .phoneQueue(pieces: 6, ageS: 720)],
        "12 min phone upload backlog shows phone queue chip")
}

// 4. Sync stalled -> amber alert with stalled label & chip
do {
  let st = GlanceState(mode: .recording, source: "ble", battery: 90, behindS: 240,
                       uploadIssue: .stalled, todayS: 18_300)
  check(GlanceModel.islandSpec(st),
        GlanceIslandSpec(severity: .attention, leadingSymbol: "exclamationmark",
                         minimalSymbol: "exclamationmark.triangle.fill", trailing: .alert(.stalled)),
        "sync stalled triggers amber stalled alert")
  check(GlanceModel.chipKinds(st, stale: false),
        [.battery(90, low: false), .syncStalled(behindS: 240)],
        "sync stalled shows combined stalled chip without duplicate recorderSync chip")
}

// 5. Low battery (<= 20%) while recording normally -> amber battery icon + percentage
do {
  let st = GlanceState(mode: .recording, source: "ble", battery: 15, behindS: 240, uploadIssue: nil, todayS: 18_300)
  check(GlanceModel.islandSpec(st),
        GlanceIslandSpec(severity: .attention, leadingSymbol: "battery.25",
                         minimalSymbol: "battery.25", trailing: .lowBattery(15)),
        "low battery shows battery glyph and percentage")
  check(GlanceModel.chipKinds(st, stale: false),
        [.battery(15, low: true), .recorderSync(behindS: 240, warn: false)],
        "low battery warns battery while keeping 4 min sync chip neutral")
}

// 6. Disconnected (.away) -> red disconnect icon even when backlog also exists
do {
  let st = GlanceState(mode: .away, source: "ble", battery: nil, behindS: 2100, uploadIssue: .backlog, todayS: 18_300)
  check(GlanceModel.islandSpec(st),
        GlanceIslandSpec(severity: .alert, leadingSymbol: "antenna.radiowaves.left.and.right.slash",
                         minimalSymbol: "antenna.radiowaves.left.and.right.slash", trailing: .alert(.away)),
        "disconnected keeps matching disconnect glyph across compact and minimal")
}

// 7. Paused (.paused) -> amber pause glyph across compact and minimal (not warning triangle)
do {
  let st = GlanceState(mode: .paused, source: "ble", pausedUntil: t0.addingTimeInterval(300), battery: 85, todayS: 18_300)
  check(GlanceModel.islandSpec(st),
        GlanceIslandSpec(severity: .attention, leadingSymbol: "pause.fill",
                         minimalSymbol: "pause.fill", trailing: .alert(.paused)),
        "paused uses pause glyph in both compact and minimal")

  // Red upload error outranks amber pause so colour, icon and text always match.
  let pausedErr = GlanceState(mode: .paused, source: "ble", pausedUntil: t0.addingTimeInterval(300),
                              battery: 85, uploadIssue: .failing, todayS: 18_300)
  check(GlanceModel.islandSpec(pausedErr),
        GlanceIslandSpec(severity: .alert, leadingSymbol: "exclamationmark",
                         minimalSymbol: "exclamationmark.triangle.fill", trailing: .alert(.failing)),
        "upload failure outranks paused so red icon and text match")
}

// 8. Connected but not recording (.idle) -> red mic.slash.fill across compact and minimal; red upload alerts outrank idle
do {
  let st = GlanceState(mode: .idle, source: "ble", battery: 92, todayS: 18_300)
  check(GlanceModel.islandSpec(st),
        GlanceIslandSpec(severity: .alert, leadingSymbol: "mic.slash.fill",
                         minimalSymbol: "mic.slash.fill", trailing: .alert(.idle)),
        "idle uses mic.slash.fill across compact and minimal")

  let idleFail = GlanceState(mode: .idle, source: "ble", battery: 92, uploadIssue: .failing, todayS: 18_300)
  check(GlanceModel.islandSpec(idleFail),
        GlanceIslandSpec(severity: .alert, leadingSymbol: "exclamationmark",
                         minimalSymbol: "exclamationmark.triangle.fill", trailing: .alert(.failing)),
        "upload failing outranks idle so the compact island explains why it stayed up")
  check(GlanceModel.chipKinds(idleFail, stale: false), [.uploadFailing, .battery(92, low: false)], "idle failing chip")

  let idleBlock = GlanceState(mode: .idle, source: "ble", battery: 92, uploadIssue: .blocked, todayS: 18_300)
  check(GlanceModel.islandSpec(idleBlock),
        GlanceIslandSpec(severity: .alert, leadingSymbol: "exclamationmark",
                         minimalSymbol: "exclamationmark.triangle.fill", trailing: .alert(.blocked)),
        "upload blocked outranks idle")
  check(GlanceLink.url(source: "ble", uploadIssue: idleBlock.uploadIssue?.rawValue)?.absoluteString,
        "alldayrec://upload", "idle upload blocked opens upload page")
}

// 9. Upload failing / blocked while recording -> red alert
do {
  let failSt = GlanceState(mode: .recording, source: "ble", battery: 95, uploadIssue: .failing, todayS: 18_300)
  check(GlanceModel.islandSpec(failSt),
        GlanceIslandSpec(severity: .alert, leadingSymbol: "exclamationmark",
                         minimalSymbol: "exclamationmark.triangle.fill", trailing: .alert(.failing)),
        "upload failing red alert")
  check(GlanceModel.chipKinds(failSt, stale: false), [.uploadFailing, .battery(95, low: false)], "upload failing chip")

  let blockSt = GlanceState(mode: .recording, source: "ble", battery: 95, uploadIssue: .blocked, todayS: 18_300)
  check(GlanceModel.islandSpec(blockSt),
        GlanceIslandSpec(severity: .alert, leadingSymbol: "exclamationmark",
                         minimalSymbol: "exclamationmark.triangle.fill", trailing: .alert(.blocked)),
        "upload blocked red alert")
  check(GlanceModel.chipKinds(blockSt, stale: false), [.uploadBlocked, .battery(95, low: false)], "upload blocked chip")
}

// 10. Codable compatibility: legacy payloads without new cases still decode; new .stalled round-trips
do {
  let legacyJson = #"{"mode":"recording","source":"ble","behindS":240,"pendingPieces":0,"pendingAgeS":0,"uploadIssue":"backlog","pausable":true,"todayS":18300}"#
  let decoded = try! JSONDecoder().decode(GlanceState.self, from: Data(legacyJson.utf8))
  check(decoded.uploadIssue, .backlog, "legacy backlog decodes")
  let stalled = GlanceState(mode: .recording, source: "ble", behindS: 240, uploadIssue: .stalled, todayS: 18_300)
  let roundTripped = try! JSONDecoder().decode(GlanceState.self, from: try! JSONEncoder().encode(stalled))
  check(roundTripped, stalled, "stalled GlanceState round-trips")
}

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

// MARK: idle auto-dismiss (GlanceIdleWatch)

do {
  let d = GlanceModel.idleDismissS
  check(d, 60, "idle dismiss constant is 60 s")
  let i0 = Date(timeIntervalSince1970: 1_800_000_000)
  let act = GlanceActivity(startedAt: i0, state: .active)
  let pendAt = i0.addingTimeInterval(8 * hour + gap)
  let pend = GlanceActivity(startedAt: pendAt, state: .pending)

  // 1. Recording (including normal sync, stalled, backlog, low battery): always kept alive and idle timer stays nil
  var w = GlanceIdleWatch()
  check(w.shouldShow(mode: .recording, uploadIssue: nil, hasActivity: true, now: i0), true, "recording shown")
  check(w.idleSince, nil, "recording has no idle start")
  check(w.shouldShow(mode: .recording, uploadIssue: .stalled, hasActivity: true, now: i0.addingTimeInterval(d * 2)), true,
        "recording with stalled sync shown")
  check(w.shouldShow(mode: .recording, uploadIssue: .backlog, hasActivity: true, now: i0.addingTimeInterval(d * 3)), true,
        "recording with backlog shown")

  // 2. Brief stop (< 60 s) then resume: no endAll, no startNow, no flicker; next stop gets a fresh 60 s window
  w.reset()
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0), true, "idle t=0 kept")
  check(w.idleSince, i0, "idle start recorded")
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(d - 1)), true,
        "idle at 59 s still kept")
  let briefPlan = GlanceModel.plan(recording: true, activities: [act], pendingTarget: nil,
                                   appActive: false, supportsScheduled: true, now: i0.addingTimeInterval(d - 1))
  check(briefPlan.endAll, false, "brief stop does not end card")
  check(briefPlan.startNow, false, "brief stop does not recreate card")
  check(briefPlan.update, true, "brief stop updates existing card in place")
  check(w.shouldShow(mode: .recording, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(d - 0.5)), true,
        "resume before 60 s keeps card")
  check(w.idleSince, nil, "resume resets idle timer")
  let tSecond = i0.addingTimeInterval(100)
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: tSecond), true, "second stop starts fresh")
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: tSecond.addingTimeInterval(d - 1)), true,
        "second stop 59 s kept")
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: tSecond.addingTimeInterval(d)), false,
        "second stop 60 s dismissed")

  // 3. Idle >= 60 s (no red upload alert): ends both active and pending cards; foreground revisit while still idle
  //    or cold launch while idle never starts a new card
  w.reset()
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0), true, "idle starts")
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(d - 0.1)), true,
        "idle just under 60 s still kept")
  let keepAt60 = w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(d))
  check(keepAt60, false, "idle at 60 s dismisses")
  let endPlan = GlanceModel.plan(recording: keepAt60, activities: [act, pend], pendingTarget: pendAt,
                                 appActive: false, supportsScheduled: true, now: i0.addingTimeInterval(d))
  check(endPlan.endAll, true, "idle >= 60 s ends active and pending activities")
  check(endPlan.startNow, false, "idle >= 60 s does not start")

  // Reopening the app in foreground while still idle does not recreate the card
  let fgWhileIdle = w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: false, now: i0.addingTimeInterval(d + 30))
  check(fgWhileIdle, false, "still idle with no card stays hidden")
  let fgIdlePlan = GlanceModel.plan(recording: fgWhileIdle, activities: [], pendingTarget: nil,
                                    appActive: true, supportsScheduled: true, now: i0.addingTimeInterval(d + 30))
  check(fgIdlePlan.startNow, false, "foreground while idle does not start a card")

  // Cold launch while already idle (fresh watch, no existing activity) does not start a 60 s idle card
  var cold = GlanceIdleWatch()
  check(cold.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: false, now: i0), false,
        "cold launch while idle starts no card")

  // Non-red anomalies during idle (routine sync, post-recording backlog, stalled) do not block 60 s auto-dismiss
  w.reset()
  check(w.shouldShow(mode: .idle, uploadIssue: .backlog, hasActivity: true, now: i0), true, "idle backlog t=0")
  check(w.shouldShow(mode: .idle, uploadIssue: .backlog, hasActivity: true, now: i0.addingTimeInterval(d)), false,
        "idle post-recording backlog still dismisses at 60 s")
  w.reset()
  check(w.shouldShow(mode: .idle, uploadIssue: .stalled, hasActivity: true, now: i0), true, "idle stalled t=0")
  check(w.shouldShow(mode: .idle, uploadIssue: .stalled, hasActivity: true, now: i0.addingTimeInterval(d)), false,
        "idle non-red stalled still dismisses at 60 s")

  // Backward clock jump clamps idleSince so dismissal cannot stall indefinitely
  w.reset()
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(100)), true, "clock t=100")
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0), true, "clock jumped back to t=0")
  check(w.idleSince, i0, "backward clock jump re-anchors idleSince")
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(d)), false,
        "dismisses 60 s after re-anchored clock")

  // 4. Idle with red upload alert (.failing / .blocked): stays visible past 60 s; closes immediately once cleared
  w.reset()
  check(w.shouldShow(mode: .idle, uploadIssue: .failing, hasActivity: true, now: i0), true, "idle failing t=0")
  check(w.shouldShow(mode: .idle, uploadIssue: .failing, hasActivity: true, now: i0.addingTimeInterval(d)), true,
        "idle failing kept at 60 s")
  check(w.shouldShow(mode: .idle, uploadIssue: .blocked, hasActivity: true, now: i0.addingTimeInterval(300)), true,
        "idle blocked kept at 5 min")
  let keepAfterClear = w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(305))
  check(keepAfterClear, false, "clearing red upload alert after >= 60 s idle dismisses immediately")
  let clearPlan = GlanceModel.plan(recording: keepAfterClear, activities: [act], pendingTarget: nil,
                                   appActive: false, supportsScheduled: true, now: i0.addingTimeInterval(305))
  check(clearPlan.endAll, true, "clearing upload alert ends card immediately")

  // Transient upload error that clears inside the 60 s window still respects the original 60 s grace window
  w.reset()
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0), true, "idle t=0")
  check(w.shouldShow(mode: .idle, uploadIssue: .failing, hasActivity: true, now: i0.addingTimeInterval(20)), true, "failing at 20 s")
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(35)), true, "cleared at 35 s kept")
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(d)), false, "dismisses at 60 s")

  // Red upload alert while idle with no existing card can still surface when foregrounded
  w.reset()
  check(w.shouldShow(mode: .idle, uploadIssue: .blocked, hasActivity: false, now: i0), true,
        "idle blocked without existing card still allowed to show")

  // 5. Disconnected (.away): always preserved past 60 s and resets idle timer
  w.reset()
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0), true, "idle before away")
  check(w.shouldShow(mode: .away, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(20)), true, "away kept")
  check(w.idleSince, nil, "away resets idle timer")
  check(w.shouldShow(mode: .away, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(600)), true, "away kept 10 min")

  // 6. Paused (.paused): always preserved (even while hwRecording == false); idle timer starts only after pause ends
  let pauseNowMs: Int64 = 1_800_000_000_000
  check(GlanceModel.mode(running: true, source: "ble", connected: true, hwRecording: false,
                         pausedUntil: pauseNowMs + 300_000, now: pauseNowMs), .paused,
        "paused wins over hwRecording == false")
  w.reset()
  check(w.shouldShow(mode: .paused, uploadIssue: nil, hasActivity: true, now: i0), true, "paused t=0")
  check(w.shouldShow(mode: .paused, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(300)), true,
        "paused kept for 5 min")
  check(w.idleSince, nil, "paused has no idle start")
  let afterPause = i0.addingTimeInterval(301)
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: afterPause), true, "post-pause idle starts fresh")
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: afterPause.addingTimeInterval(d)), false,
        "post-pause idle dismisses after 60 s")

  // 7. Phone microphone recording: never enters .idle; stopping service (mode == nil) ends immediately
  check(GlanceModel.mode(running: true, source: "mic", connected: false, hwRecording: false,
                         pausedUntil: 0, now: pauseNowMs), .recording, "mic ignores hwRecording == false")
  w.reset()
  check(w.shouldShow(mode: .recording, uploadIssue: nil, hasActivity: true, now: i0), true, "mic t=0")
  check(w.shouldShow(mode: .recording, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(600)), true, "mic 10 min")
  check(w.shouldShow(mode: nil, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(601)), false, "mic stopped ends")

  // 8. Background stop >= 60 s -> background bean resumes recording (no bg request) -> foreground reopens Live Activity
  w.reset()
  check(w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0), true, "bg stop t=0")
  let bgStop60 = w.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: i0.addingTimeInterval(d))
  check(bgStop60, false, "bg stop 60 s dismisses")
  let bgEnd = GlanceModel.plan(recording: bgStop60, activities: [act], pendingTarget: nil,
                               appActive: false, supportsScheduled: true, now: i0.addingTimeInterval(d))
  check(bgEnd.endAll, true, "bg stop 60 s ends activity")

  let bgResumeAt = i0.addingTimeInterval(120)
  let bgResumeShow = w.shouldShow(mode: .recording, uploadIssue: nil, hasActivity: false, now: bgResumeAt)
  check(bgResumeShow, true, "bg resume wants activity")
  check(w.idleSince, nil, "bg resume resets idle timer")
  let bgResumePlan = GlanceModel.plan(recording: bgResumeShow, activities: [], pendingTarget: nil,
                                      appActive: false, supportsScheduled: true, now: bgResumeAt)
  check(bgResumePlan.startNow, false, "bg resume never calls Activity.request in background")
  check(bgResumePlan.scheduleAt, nil, "bg resume never schedules pending card in background")
  check(bgResumePlan.wait, true, "bg resume waits for next foreground")

  let fgReturnAt = i0.addingTimeInterval(180)
  let fgReturnShow = w.shouldShow(mode: .recording, uploadIssue: nil, hasActivity: false, now: fgReturnAt)
  check(fgReturnShow, true, "fg return wants activity")
  let fgReturnPlan = GlanceModel.plan(recording: fgReturnShow, activities: [], pendingTarget: nil,
                                      appActive: true, supportsScheduled: true, now: fgReturnAt)
  check(fgReturnPlan.startNow, true, "fg return starts Live Activity via startNow")
  check(fgReturnPlan.scheduleAt, fgReturnAt.addingTimeInterval(8 * hour + gap), "fg return also schedules 8 h renewal")
  check(fgReturnPlan.wait, false, "fg return does not wait")
}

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
  let otherSuite = suite + "-other"
  let other = UserDefaults(suiteName: otherSuite)!
  defer { other.removePersistentDomain(forName: otherSuite) }
  let otherDir = root.appendingPathComponent("other", isDirectory: true)
  RecordingToday.bootstrap(queue: otherDir, archive: nil, prefs: other, now: start)
  try! Data(oggPage(granule: 96_000)).write(to: piece)
  RecordingToday.pieceFinished(piece, queue: queueDir)
  RecordingToday.addDeleted(piece, queue: queueDir)
  RecordingToday.flush()
  check(RecordingToday.seconds(now: start, queue: otherDir, archive: nil, prefs: other), 0, "late accounting cannot cross accounts")
  let copies = root.appendingPathComponent("recordings")
  let day = copies.appendingPathComponent(dayKey)
  try! fm.createDirectory(at: day, withIntermediateDirectories: true)
  try! fm.moveItem(at: piece, to: day.appendingPathComponent(piece.deletingPathExtension().lastPathComponent + "@recovered.ogg"))
  RecordingToday.bootstrap(queue: queueDir, archive: copies, prefs: prefs, now: start)
  RecordingToday.flush()
  check(RecordingToday.seconds(now: start, queue: queueDir, archive: copies, prefs: prefs), 2, "restored copy counted only once")
}

// MARK: OTA / DFU updating mode, throttling, idle preservation, decision table and Codable compatibility

do {
  let tDfu: Int64 = 1_800_000_000_000
  let holdMs = Int64(GlanceModel.dfuResultHoldS * 1000)

  // 1. dfuStage mapping across active phases and terminal result hold
  check(GlanceModel.dfuStage(busy: true, code: "dfuPreparing", endedAtMs: nil, connected: false, nowMs: tDfu), .preparing, "busy preparing")
  check(GlanceModel.dfuStage(busy: true, code: "connecting", endedAtMs: nil, connected: false, nowMs: tDfu), .connecting, "busy connecting")
  check(GlanceModel.dfuStage(busy: true, code: "dfuRebooting", endedAtMs: nil, connected: false, nowMs: tDfu), .rebooting, "busy rebooting")
  check(GlanceModel.dfuStage(busy: true, code: "dfuStarting", endedAtMs: nil, connected: false, nowMs: tDfu), .starting, "busy starting")
  check(GlanceModel.dfuStage(busy: true, code: "dfuProgress", endedAtMs: nil, connected: false, nowMs: tDfu), .uploading, "busy uploading")
  check(GlanceModel.dfuStage(busy: true, code: nil, endedAtMs: nil, connected: false, nowMs: tDfu), .preparing, "busy nil code defaults to preparing")

  check(GlanceModel.dfuStage(busy: false, code: "dfuDone", endedAtMs: tDfu, connected: false, nowMs: tDfu + holdMs - 1), .done, "dfuDone held while reconnecting")
  check(GlanceModel.dfuStage(busy: false, code: "dfuDone", endedAtMs: tDfu, connected: true, nowMs: tDfu + 1000), nil, "dfuDone clears immediately once reconnected")
  check(GlanceModel.dfuStage(busy: false, code: "dfuDone", endedAtMs: tDfu, connected: false, nowMs: tDfu + holdMs), nil, "dfuDone expires after hold window")

  check(GlanceModel.dfuStage(busy: false, code: "dfuFailed", endedAtMs: tDfu, connected: false, nowMs: tDfu + holdMs - 1), .failed, "dfuFailed held while disconnected")
  check(GlanceModel.dfuStage(busy: false, code: "dfuFailed", endedAtMs: tDfu, connected: true, nowMs: tDfu + 2000), .failed, "dfuFailed stays briefly visible even if link returns")
  check(GlanceModel.dfuStage(busy: false, code: "dfuFailed", endedAtMs: tDfu, connected: false, nowMs: tDfu + holdMs), nil, "dfuFailed expires after hold window")
  check(GlanceModel.dfuStage(busy: false, code: "dfuAborted", endedAtMs: tDfu, connected: false, nowMs: tDfu + 1000), .failed, "dfuAborted maps to failed")
  check(GlanceModel.dfuStage(busy: false, code: "dfuDone", endedAtMs: nil, connected: false, nowMs: tDfu), nil, "nil endedAt shows nothing")
  check(GlanceModel.dfuStage(busy: false, code: "dfuDone", endedAtMs: tDfu + 5000, connected: false, nowMs: tDfu), nil, "backward clock jump does not stick")

  // 2. mode & GlanceIdleWatch: updating wins over stopped/disconnected/idle and is never auto-dismissed
  check(GlanceModel.mode(running: false, source: "ble", connected: false, hwRecording: false, pausedUntil: tDfu + 10_000, now: tDfu, dfuStage: .uploading),
        .updating, "updating wins even while recording link is stopped")
  var idleW = GlanceIdleWatch()
  let d0 = Date(timeIntervalSince1970: 1_800_000_000)
  check(idleW.shouldShow(mode: .idle, uploadIssue: nil, hasActivity: true, now: d0), true, "idle starts")
  check(idleW.shouldShow(mode: .updating, uploadIssue: nil, hasActivity: true, now: d0.addingTimeInterval(30)), true, "updating stays shown")
  check(idleW.idleSince, nil, "updating resets idle timer")
  check(idleW.shouldShow(mode: .updating, uploadIssue: nil, hasActivity: false, now: d0.addingTimeInterval(300)), true, "updating allowed to start fresh")

  // 3. Decision table (islandSpec, severity, chipKinds, progress fraction, deep link)
  let connecting = GlanceState(mode: .updating, source: "ble", deviceName: "LR-R2C-8C83", dfuStage: .connecting)
  check(GlanceModel.islandSpec(connecting),
        GlanceIslandSpec(severity: .attention, leadingSymbol: "arrow.down.circle.fill",
                         minimalSymbol: "arrow.down.circle.fill", trailing: .updating(nil)),
        "pre-upload OTA shows amber icon and OTA label")
  check(GlanceModel.dfuProgressFraction(stage: connecting.dfuStage, pct: connecting.dfuPct), 0.0, "pre-upload progress fraction is 0")
  check(GlanceModel.chipKinds(connecting, stale: false), [], "updating hides recording/sync chips")
  check(GlanceModel.chipKinds(connecting, stale: true), [.stale], "updating still shows stale chip if stale")
  check(GlanceLink.url(source: connecting.source, uploadIssue: connecting.uploadIssue?.rawValue)?.absoluteString,
        "alldayrec://device", "updating tap opens device page")

  let uploading = GlanceState(mode: .updating, source: "ble", deviceName: "LR-R2C-8C83",
                              battery: 10, uploadIssue: .failing, dfuStage: .uploading, dfuPct: 42, dfuKbps: 2.3)
  check(GlanceModel.islandSpec(uploading),
        GlanceIslandSpec(severity: .attention, leadingSymbol: "arrow.down.circle.fill",
                         minimalSymbol: "arrow.down.circle.fill", trailing: .updating(42)),
        "uploading shows amber icon and percentage even if unrelated uploadIssue/lowBattery exists")
  check(GlanceModel.dfuProgressFraction(stage: uploading.dfuStage, pct: uploading.dfuPct), 0.42, "uploading fraction 0.42")

  let clamped = GlanceState(mode: .updating, source: "ble", dfuStage: .uploading, dfuPct: 140)
  check(GlanceModel.islandSpec(clamped).trailing, .updating(100), "uploading pct clamped to 100")
  check(GlanceModel.dfuProgressFraction(stage: .uploading, pct: -5), 0.0, "negative pct clamped to 0")

  let doneSt = GlanceState(mode: .updating, source: "ble", dfuStage: .done, dfuPct: 100)
  check(GlanceModel.islandSpec(doneSt),
        GlanceIslandSpec(severity: .normal, leadingSymbol: "checkmark.circle.fill",
                         minimalSymbol: "checkmark.circle.fill", trailing: .updateDone),
        "done shows calm green check and Done")
  check(GlanceModel.dfuProgressFraction(stage: doneSt.dfuStage, pct: doneSt.dfuPct), 1.0, "done progress fraction is 1.0")

  let failSt = GlanceState(mode: .updating, source: "ble", dfuStage: .failed)
  check(GlanceModel.islandSpec(failSt),
        GlanceIslandSpec(severity: .alert, leadingSymbol: "exclamationmark.triangle.fill",
                         minimalSymbol: "exclamationmark.triangle.fill", trailing: .updateFailed),
        "failed shows red triangle and Failed")
  check(GlanceModel.dfuProgressFraction(stage: failSt.dfuStage, pct: failSt.dfuPct), nil, "failed hides progress bar")

  // 4. Progress refresh throttling
  check(GlanceModel.shouldPushDfuProgress(pct: 1, lastPct: nil, now: d0, lastPush: .distantPast), true, "first sample pushes")
  check(GlanceModel.shouldPushDfuProgress(pct: 1, lastPct: 1, now: d0.addingTimeInterval(5), lastPush: d0), false, "same pct skipped")
  check(GlanceModel.shouldPushDfuProgress(pct: 10, lastPct: 1, now: d0.addingTimeInterval(1.5), lastPush: d0), false, "under 2 s gap throttled")
  check(GlanceModel.shouldPushDfuProgress(pct: 5, lastPct: 1, now: d0.addingTimeInterval(3), lastPush: d0), false, "under 5% step and under 10 s throttled")
  check(GlanceModel.shouldPushDfuProgress(pct: 6, lastPct: 1, now: d0.addingTimeInterval(2), lastPush: d0), true, ">= 5% after >= 2 s pushes")
  check(GlanceModel.shouldPushDfuProgress(pct: 2, lastPct: 1, now: d0.addingTimeInterval(10), lastPush: d0), true, "slow link pushes after 10 s")
  check(GlanceModel.shouldPushDfuProgress(pct: 100, lastPct: 98, now: d0.addingTimeInterval(0.5), lastPush: d0), true, "100% pushes immediately")

  // 5. neutralForPending strips all DFU fields
  let neutralDfu = uploading.neutralForPending
  check(neutralDfu.mode, .recording, "neutralForPending resets updating mode")
  check(neutralDfu.dfuStage, nil, "neutralForPending clears dfuStage")
  check(neutralDfu.dfuPct, nil, "neutralForPending clears dfuPct")
  check(neutralDfu.dfuKbps, nil, "neutralForPending clears dfuKbps")

  // 6. Codable backward and forward compatibility
  let legacy = try! JSONDecoder().decode(GlanceState.self, from: Data(#"{"mode":"recording","source":"ble","behindS":120}"#.utf8))
  check(legacy.mode, .recording, "legacy mode decodes")
  check(legacy.dfuStage, nil, "legacy payload has nil dfuStage")
  check(legacy.dfuPct, nil, "legacy payload has nil dfuPct")
  check(legacy.dfuKbps, nil, "legacy payload has nil dfuKbps")

  let futureStage = try! JSONDecoder().decode(GlanceState.self, from: Data(#"{"mode":"updating","source":"ble","dfuStage":"verifying","dfuPct":55}"#.utf8))
  check(futureStage.mode, .updating, "updating mode decodes")
  check(futureStage.dfuStage, nil, "unknown future dfuStage decodes safely as nil")
  check(futureStage.dfuPct, 55, "known dfuPct preserved alongside unknown dfuStage")

  let unknownMode = try! JSONDecoder().decode(GlanceState.self, from: Data(#"{"mode":"futureMode","source":"ble"}"#.utf8))
  check(unknownMode.mode, .recording, "unknown mode still falls back to recording")

  let roundTrip = try! JSONDecoder().decode(GlanceState.self, from: try! JSONEncoder().encode(uploading))
  check(roundTrip, uploading, "updating GlanceState round-trips")
}

// MARK: silent on-demand live summary (Push-to-Start / Push-to-Update contract + visibility gate)

do {
  let nowSec: Int64 = 1_767_034_800

  // 1. APNs Push-to-Start/Update JSON contract decodes cleanly even when legacy keys are omitted
  let apnsJson = #"{"mode":"recording","talk":{"going":true,"title":"产品评审","summary":"确定双端静默灵动岛方案。","speakers":["Alice","Bob"],"people":2,"conversationId":"c2026123001","summarized":true,"updatedAt":1767034800,"staleAfter":1767036600}}"#
  let decoded = try! JSONDecoder().decode(GlanceState.self, from: Data(apnsJson.utf8))
  check(decoded.mode, .recording, "apns mode decodes")
  check(decoded.talk?.conversationId, "c2026123001", "apns conversationId decodes")
  check(decoded.talk?.title, "产品评审", "apns title decodes")
  check(decoded.talk?.summary, "确定双端静默灵动岛方案。", "apns summary decodes")
  check(decoded.talk?.speakers, ["Alice", "Bob"], "apns speakers decode")
  check(decoded.talk?.people, 2, "apns people decodes")
  check(decoded.talk?.summarized, true, "apns summarized decodes")
  check(decoded.talk?.updatedAt, 1_767_034_800, "apns updatedAt decodes")
  check(decoded.talk?.staleAfter, 1_767_036_600, "apns staleAfter decodes")
  check(decoded.talk?.hasLiveSummary, true, "apns payload has live summary")
  check(GlanceLink.url(for: decoded, stale: false, nowSec: nowSec)?.absoluteString, "alldayrec://conversation/c2026123001", "tap opens conversation detail")
  check(GlanceLink.host(URL(string: "alldayrec://conversation/c2026123001")!), "conversation", "conversation host accepted")
  check(GlanceLink.host(URL(string: "alldayrec://conversation/..")!), nil, "traversal conversation link rejected")
  check(GlanceLink.host(URL(string: "alldayrec://conversation/")!), nil, "empty conversation link rejected")

  // 2. Ongoing conversations (including old servers with topic only) and generating-summary states are displayable,
  //    while finalized title-only or placeholder shells remain strictly silent (P1-7).
  let legacyTalkJson = #"{"going":true,"people":2,"minutes":5,"topic":"周会","summarized":false,"todos":0,"stale_after":1767035000}"#
  let legacyTalk = try! JSONDecoder().decode(GlanceTalk.self, from: Data(legacyTalkJson.utf8))
  check(legacyTalk.going, true, "legacy talk going")
  check(legacyTalk.topic, "周会", "legacy talk topic")
  check(legacyTalk.hasLiveSummary, true, "ongoing conversation displays on lock screen and Dynamic Island")
  check(legacyTalk.effectiveTitle, "周会", "old server falls back to topic title")
  let legacyGoingState = GlanceState(mode: .recording, source: "mic", talk: legacyTalk)
  check(GlanceModel.shouldShowLiveActivity(state: legacyGoingState, glanceEnabled: true, nowSec: nowSec), true,
        "ongoing conversation shows Live Activity")
  check(GlanceLink.url(for: legacyGoingState, stale: false, nowSec: nowSec)?.absoluteString, "alldayrec://live",
        "ongoing conversation opens live page")
  check(GlanceModel.shouldShowLiveActivity(state: legacyGoingState, glanceEnabled: true, nowSec: 1_767_035_000), false,
        "expired ongoing conversation past staleAfter is dismissed")

  // Server-rendered display_title + display_body on ongoing conversation (with length cap).
  let serverOngoingJson = #"{"going":true,"people":3,"minutes":11,"display_title":"发版节奏","display_body":"确认今晚合入\n决定：明天内测\n3 人 · 已说 11 分钟 · 更新 10:11","updated_at":1767034800,"stale_after":1767034980,"deep_link":"alldayrec://live"}"#
  let serverOngoing = try! JSONDecoder().decode(GlanceTalk.self, from: Data(serverOngoingJson.utf8))
  check(serverOngoing.effectiveDisplayTitle, "发版节奏", "server display_title decoded")
  check(serverOngoing.effectiveDisplayBody, "确认今晚合入\n决定：明天内测\n3 人 · 已说 11 分钟 · 更新 10:11", "server display_body keeps newlines")
  check(serverOngoing.effectiveTitle, "发版节奏", "effectiveTitle prefers display_title")

  let hugeDisplay = GlanceTalk(going: true, displayTitle: String(repeating: "标", count: 100), displayBody: String(repeating: "正", count: 400))
  check((hugeDisplay.effectiveDisplayTitle?.count ?? 0) <= GlanceModel.maxDisplayTitleChars, true, "displayTitle capped")
  check((hugeDisplay.effectiveDisplayBody?.count ?? 0) <= GlanceModel.maxDisplayBodyChars, true, "displayBody capped")

  // Just ended (summarized=false) shows generating summary and opens conversation detail.
  let pendingDone = GlanceTalk(going: false, summarized: false, conversationId: "c_pending",
                               updatedAt: nowSec, staleAfter: nowSec + 1800, displayTitle: "纪要生成中")
  check(pendingDone.isPendingSummary, true, "pending summary detected")
  check(pendingDone.hasLiveSummary, true, "pending summary displays")
  let pendingState = GlanceState(mode: .recording, source: "mic", talk: pendingDone)
  check(GlanceModel.shouldShowLiveActivity(state: pendingState, glanceEnabled: true, nowSec: nowSec), true,
        "pending summary shows Live Activity")
  check(GlanceLink.url(for: pendingState, stale: false, nowSec: nowSec)?.absoluteString, "alldayrec://conversation/c_pending",
        "pending summary tap opens conversation detail")

  let titleOnlyTalk = GlanceTalk(going: false, people: 2, minutes: 0, topic: nil, summarized: true, todos: 0,
                                 conversationId: "c_title_only", title: "仅有标题没有正文", summary: "   ",
                                 speakers: ["Alice"], updatedAt: nowSec, staleAfter: nowSec + 1800)
  check(titleOnlyTalk.hasLiveSummary, false, "title-only with blank summary never activates live summary")
  let titleOnlyState = GlanceState(mode: .recording, source: "mic", talk: titleOnlyTalk)
  check(GlanceModel.shouldShowLiveActivity(state: titleOnlyState, glanceEnabled: true, nowSec: nowSec), false,
        "title-only state does not show Live Activity")
  for shell in ["无摘要", "暂无", "无内容", "无", "...", "…", "-", "--", "none", "N/A", "null"] {
    let shellTalk = GlanceTalk(going: false, people: 1, minutes: 0, topic: nil, summarized: true, todos: 0,
                               conversationId: "c_shell", title: "周会", summary: shell,
                               speakers: ["Alice"], updatedAt: nowSec, staleAfter: nowSec + 1800)
    check(shellTalk.hasLiveSummary, false, "placeholder summary '\(shell)' must be treated as empty")
  }

  // 3. Strict on-demand gate: recording without valid summary NEVER shows; OTA always allowed; glance off hides summary
  let plainRecording = GlanceState(mode: .recording, source: "mic", todayS: 600)
  check(GlanceModel.shouldShowLiveActivity(state: plainRecording, glanceEnabled: true, nowSec: nowSec), false,
        "plain recording suppresses self-drawn Live Activity")
  let otaUpdating = GlanceState(mode: .updating, source: "ble", dfuStage: .uploading, dfuPct: 40)
  check(GlanceModel.shouldShowLiveActivity(state: otaUpdating, glanceEnabled: false, nowSec: nowSec), true,
        "hardware OTA still allowed even when glance is off")
  check(GlanceModel.shouldShowLiveActivity(state: decoded, glanceEnabled: false, nowSec: nowSec), false,
        "glance off hides live summary immediately")
  check(GlanceModel.shouldShowLiveActivity(state: decoded, glanceEnabled: true, nowSec: nowSec), true,
        "glance on + valid non-expired summary shows")
  check(GlanceModel.shouldShowLiveActivity(state: decoded, glanceEnabled: true, nowSec: 1_767_036_600), false,
        "expired summary past staleAfter is dismissed")

  // 4. Stale / expired hiding across all views and deep links (P1-4)
  check(decoded.talk?.isDisplayableLiveSummary(stale: false, nowSec: nowSec), true, "fresh summary is displayable")
  check(decoded.talk?.isDisplayableLiveSummary(stale: true, nowSec: nowSec), false, "isStale hides summary")
  check(decoded.talk?.isDisplayableLiveSummary(stale: false, nowSec: 1_767_036_600), false, "staleAfter hides summary")
  check(GlanceModel.activeDisplayTalk(decoded, stale: false, nowSec: nowSec) != nil, true, "fresh activeDisplayTalk present")
  check(GlanceModel.activeDisplayTalk(decoded, stale: true, nowSec: nowSec), nil, "stale activeDisplayTalk is nil")
  check(GlanceModel.activeDisplayTalk(decoded, stale: false, nowSec: 1_767_036_600), nil, "expired activeDisplayTalk is nil")
  check(GlanceModel.isHiddenStaleSummary(decoded, stale: true, nowSec: nowSec), true, "isStale marks hidden summary")
  check(GlanceModel.isHiddenStaleSummary(decoded, stale: false, nowSec: 1_767_036_600), true, "expired marks hidden summary")
  check(GlanceLink.url(for: decoded, stale: false, nowSec: nowSec)?.absoluteString, "alldayrec://conversation/c2026123001", "fresh deep link")
  check(GlanceLink.url(for: decoded, stale: true, nowSec: nowSec), nil, "stale hides deep link")
  check(GlanceLink.url(for: decoded, stale: false, nowSec: 1_767_036_600), nil, "expired hides deep link")
  check(GlanceModel.islandSpec(decoded, stale: true, nowSec: nowSec).trailing, .hiddenSummary, "stale island hides title/summary")
  check(GlanceModel.islandSpec(decoded, stale: false, nowSec: 1_767_036_600).trailing, .hiddenSummary, "expired island hides title/summary")

  // 5. Preserves remote APNs Push-to-Start summary when local recording has no talk, dismisses on glance off, stale, or expiry
  check(GlanceModel.resolveLiveSummaryState(localState: plainRecording, existingRemoteState: decoded,
                                            existingRemoteStale: false, glanceEnabled: true, nowSec: nowSec),
        decoded, "preserves active remote APNs live summary")
  check(GlanceModel.resolveLiveSummaryState(localState: plainRecording, existingRemoteState: decoded,
                                            existingRemoteStale: true, glanceEnabled: true, nowSec: nowSec),
        nil, "stale remote APNs live summary is dismissed on resume")
  check(GlanceModel.resolveLiveSummaryState(localState: plainRecording, existingRemoteState: decoded,
                                            existingRemoteStale: false, glanceEnabled: false, nowSec: nowSec),
        nil, "glance off dismisses remote APNs live summary")
  check(GlanceModel.resolveLiveSummaryState(localState: plainRecording, existingRemoteState: decoded,
                                            existingRemoteStale: false, glanceEnabled: true, nowSec: 1_767_036_601),
        nil, "expired remote APNs live summary is dismissed")
  check(GlanceModel.resolveLiveSummaryState(localState: otaUpdating, existingRemoteState: decoded,
                                            existingRemoteStale: false, glanceEnabled: true, nowSec: nowSec),
        otaUpdating, "OTA takes priority over live summary")

  // 6. OTA activities must never observe/report apns_live_update tokens (P1-6),
  //    and switching between live summary and OTA must replace the activity (never reuse in-place)
  check(GlanceModel.shouldObserveUpdateToken(mode: .updating), false, "OTA never observes apns_live_update token")
  check(GlanceModel.shouldObserveUpdateToken(mode: .recording), true, "live summary observes apns_live_update token")
  check(GlanceModel.needsActivityReplacement(existingMode: .recording, targetMode: .updating), true, "summary -> OTA replaces activity")
  check(GlanceModel.needsActivityReplacement(existingMode: .updating, targetMode: .recording), true, "OTA -> summary replaces activity")
  check(GlanceModel.needsActivityReplacement(existingMode: .recording, targetMode: .recording), false, "summary -> summary updates in place")
  check(GlanceModel.needsActivityReplacement(existingMode: .updating, targetMode: .updating), false, "OTA -> OTA updates in place")

  // 7. Compact Dynamic Island spec for live summary and APNs hex token encoding
  check(GlanceModel.islandSpec(decoded, stale: false, nowSec: nowSec),
        GlanceIslandSpec(severity: .normal, leadingSymbol: "text.bubble.fill", minimalSymbol: "text.bubble.fill",
                         trailing: .liveSummary(title: "产品评审", people: 2)),
        "live summary compact island spec")
  check(GlanceModel.hexToken(Data([0x0a, 0xbc, 0x00, 0xff])), "0abc00ff", "hex token lowercase encoding")
}

// MARK: Home & Lock Screen widget model

do {
  check(GlanceLink.host(URL(string: "alldayrec://widget/toggle")!), "widget", "widget toggle deep link host")
  check(GlanceLink.host(URL(string: "alldayrec://widget/other")!), nil, "invalid widget link rejected")
  check(WidgetLink.isWidgetToggle(URL(string: "alldayrec://widget/toggle")!), true, "widget toggle helper")
  check(WidgetLink.conversationURL(id: "conv_01")?.absoluteString, "alldayrec://conversation/conv_01", "widget conv link")
  check(WidgetLink.conversationURL(id: "../bad"), nil, "widget conv link rejects traversal")

  // Round-trip serialization & normal state hides anomalies
  let item = WidgetConversationItem(
    id: "conv_20270101_1",
    title: "需求对齐",
    summary: "确认小组件支持小中大三种尺寸与 iOS 锁屏。",
    speakers: ["Alice", "Bob", "S?"],
    speakerCount: 2,
    updatedAtMs: 1_798_739_700_000,
    ongoing: false
  )
  let snap = WidgetSnapshot(
    signedIn: true,
    updatedAtMs: 1_798_740_000_000,
    recordingState: .recording,
    source: "ble",
    deviceKind: "bean",
    deviceName: "D3200-A1B2",
    connected: true,
    todaySeconds: 3600,
    lowBattery: false,
    batteryPercent: nil,
    chargeAnomaly: false,
    backlogSevere: false,
    current: item,
    recent: [item]
  )
  let encoded = snap.encode()
  check(encoded != nil, true, "widget snapshot encodes")
  let decoded = WidgetSnapshot.decode(encoded)
  check(decoded?.signedIn, true, "widget snapshot decodes signedIn")
  check(decoded?.todaySeconds, 3600, "widget snapshot decodes todaySeconds")
  check(decoded?.current?.effectiveTitle, "需求对齐", "widget snapshot decodes title")
  check(decoded?.current?.effectiveSpeakers, ["Alice", "Bob"], "widget snapshot strips S?")
  check(decoded?.anomaly, nil, "normal widget snapshot has no anomaly")

  // Anomaly-only visibility
  var lowBatt = snap
  lowBatt.lowBattery = true
  lowBatt.batteryPercent = 14
  check(lowBatt.anomaly, .lowBattery(14), "low battery surfaces anomaly")

  var severeBacklog = snap
  severeBacklog.backlogSevere = true
  severeBacklog.backlogCode = "recorderBacklog"
  severeBacklog.backlogMinutes = 45
  check(severeBacklog.anomaly, .recorderBacklog(minutes: 45), "severe recorder backlog surfaces anomaly")

  // Signed-out JSON drops residual conversations
  let staleSignedOut = #"{"v":1,"signedIn":false,"current":{"id":"c1","title":"Leaked","summary":"Leaked"}}"#
  let parsedSignedOut = WidgetSnapshot.decode(staleSignedOut)
  check(parsedSignedOut?.signedIn, false, "signed out flag")
  check(parsedSignedOut?.current, nil, "signed out clears current")
  check(parsedSignedOut?.recent.isEmpty, true, "signed out clears recent")

  // Shared store save / load / clear (instant clear on logout/server switch)
  let suiteName = "alldayrec.widget.test.\(UUID().uuidString)"
  let testDefaults = UserDefaults(suiteName: suiteName)!
  defer { testDefaults.removePersistentDomain(forName: suiteName) }
  WidgetSharedStore.save(snapshot: snap, defaults: testDefaults)
  check(WidgetSharedStore.load(defaults: testDefaults).current?.id, "conv_20270101_1", "store saves and loads snapshot")
  WidgetSharedStore.clear(defaults: testDefaults)
  let afterClear = WidgetSharedStore.load(defaults: testDefaults)
  check(afterClear.signedIn, false, "clear resets to signedOut")
  check(afterClear.current, nil, "clear removes current conversation")
  check(afterClear.recent.isEmpty, true, "clear removes recent list")

  // Saving signed-out JSON also clears existing cached snapshot and bumps epoch
  WidgetSharedStore.save(snapshot: snap, defaults: testDefaults)
  let epochBeforeClear = WidgetSharedStore.currentEpoch()
  WidgetSharedStore.save(json: staleSignedOut, defaults: testDefaults)
  check(WidgetSharedStore.load(defaults: testDefaults).signedIn, false, "saving signedOut json clears store")
  // P1-1: stale async callback carrying pre-clear epoch must NOT overwrite cleared store
  check(WidgetSharedStore.save(snapshot: snap, defaults: testDefaults, expectedEpoch: epochBeforeClear), false,
        "stale epoch write after clear is rejected")
  check(WidgetSharedStore.load(defaults: testDefaults).signedIn, false, "store stays cleared after stale write")

  // P1-1: logout clear with freeze=true blocks stop() callbacks before credentials revoke until explicit unfreeze/save
  WidgetSharedStore.save(snapshot: snap, defaults: testDefaults)
  WidgetSharedStore.clear(defaults: testDefaults, freeze: true)
  check(WidgetSharedStore.isFrozen(), true, "store frozen on logout clear")
  check(WidgetSharedStore.save(snapshot: snap, defaults: testDefaults), false,
        "frozen store rejects rebuild from stop() callback during logout")
  check(WidgetSharedStore.save(json: encoded!, defaults: testDefaults), false,
        "frozen store rejects plain save(json) without explicit unfreezeIfSignedIn")
  check(WidgetSharedStore.load(defaults: testDefaults).signedIn, false, "frozen store stays signedOut")
  check(WidgetSharedStore.save(json: encoded!, defaults: testDefaults, unfreezeIfSignedIn: true), true,
        "explicit signed-in widgetSnapshot unfreezes for new session")
  check(WidgetSharedStore.isFrozen(), false, "unfreezeIfSignedIn clears freeze flag")
  WidgetSharedStore.clear(defaults: testDefaults, freeze: true)
  WidgetSharedStore.unfreeze()
  check(WidgetSharedStore.isFrozen(), false, "explicit unfreeze restores writes for new session")
  check(WidgetSharedStore.save(snapshot: snap, defaults: testDefaults), true, "new session can save after unfreeze")

  // Toggle rules: explicit conflict rejects (even when connected) + unknown source fail-closed + paused bean Resume
  check(
    WidgetToggleEvaluator.evaluate(
      signedIn: true, source: "mic", boundName: "D3200-A1B2",
      connected: false, running: false, hwRecording: false, paused: false,
      snapshotSource: "ble", activeSource: nil
    ),
    .reject("sourceUnknown"),
    "P0: disconnected conflict between mic prefs and ble snapshot rejects without starting mic"
  )
  check(
    WidgetToggleEvaluator.evaluate(
      signedIn: true, source: "mic", boundName: "D3200-A1B2",
      connected: true, running: true, hwRecording: false, paused: false,
      snapshotSource: "ble", activeSource: nil
    ),
    .reject("sourceUnknown"),
    "P0: connected conflict (prefs=mic, snapshot=ble) rejects without beanStart"
  )
  check(
    WidgetToggleEvaluator.evaluate(
      signedIn: true, source: "ble", boundName: "D3200-A1B2",
      connected: true, running: true, hwRecording: false, paused: false,
      snapshotSource: "mic", activeSource: nil
    ),
    .reject("sourceUnknown"),
    "P0: connected conflict (prefs=ble, snapshot=mic) rejects without beanStart"
  )
  check(
    WidgetToggleEvaluator.evaluate(
      signedIn: true, source: nil, boundName: nil,
      connected: false, running: false, hwRecording: false, paused: false,
      snapshotSource: nil, activeSource: nil
    ),
    .reject("sourceUnknown"),
    "P0: unknown/missing source fails closed without starting phone mic"
  )
  check(
    WidgetToggleEvaluator.evaluate(
      signedIn: true, source: "ble", boundName: "D3200-A1B2",
      connected: false, running: true, hwRecording: false, paused: false
    ),
    .reject("beanNotConnected"),
    "disconnected bean rejected without phone mic fallback"
  )
  check(
    WidgetToggleEvaluator.evaluate(
      signedIn: true, source: "ble", boundName: "D3200-A1B2",
      connected: true, running: true, hwRecording: false, paused: true
    ),
    .beanResume,
    "P1-2: connected paused bean sends Resume (not Stop)"
  )
  check(
    WidgetToggleEvaluator.evaluate(
      signedIn: true, source: "ble", boundName: "D3200-A1B2",
      connected: true, running: true, hwRecording: false, paused: false
    ),
    .beanStart,
    "connected idle bean starts"
  )
  check(
    WidgetToggleEvaluator.evaluate(
      signedIn: true, source: "ble", boundName: "D3200-A1B2",
      connected: true, running: true, hwRecording: true, paused: false
    ),
    .beanStop,
    "connected recording bean stops"
  )
  check(
    WidgetToggleEvaluator.evaluate(
      signedIn: true, source: "ble", boundName: "LR-N6-2022-A1B2",
      connected: false, running: true, hwRecording: false, paused: false
    ),
    .reject("recorderNotConnected"),
    "disconnected LR recorder rejected without phone mic fallback"
  )
  check(
    WidgetToggleEvaluator.evaluate(
      signedIn: true, source: "mic", boundName: nil,
      connected: false, running: false, hwRecording: false, paused: false
    ),
    .startMic,
    "phone mic starts when selected"
  )
}

// MARK: P1-1 session ownership / floor rejection & P1-5 failed/empty/legacy decoding

do {
  let nowSec: Int64 = 1_767_034_800
  let decoder = JSONDecoder()

  // P1-5: empty `{}` and bare `{"state":"done"}` or `{"summarized":false}` without anchor must NEVER enter pending.
  for rawShell in ["{}", #"{"state":"done"}"#, #"{"summarized":false}"#] {
    let shellTalk = try! decoder.decode(GlanceTalk.self, from: Data(rawShell.utf8))
    check(shellTalk.isPendingSummary, false, "P1-5: shell \(rawShell) must not be pending")
    check(shellTalk.hasLiveSummary, false, "P1-5: shell \(rawShell) must not activate")
  }

  // P1-5: legacy summarized=false WITH a real conversation anchor still enters pending.
  let anchoredPending = try! decoder.decode(
    GlanceTalk.self,
    from: Data(#"{"summarized":false,"conversation_id":"c-legacy-pend","stale_after":1767036600}"#.utf8)
  )
  check(anchoredPending.isPendingSummary, true, "P1-5: anchored summarized=false enters pending")
  check(anchoredPending.hasLiveSummary, true, "P1-5: anchored summarized=false activates")

  // P1-5: failed summary is NEVER treated as pending ("纪要生成中") and never activates.
  let failedJson = #"{"going":false,"summarized":false,"summary_status":"failed","updated_at":1767034800,"stale_after":1767036600}"#
  let failedTalk = try! decoder.decode(GlanceTalk.self, from: Data(failedJson.utf8))
  check(failedTalk.isFailedSummary, true, "P1-5: failed status detected")
  check(failedTalk.isPendingSummary, false, "P1-5: failed is not pending")
  check(failedTalk.hasLiveSummary, false, "P1-5: failed has no live summary")

  // P1-5: empty done shell stays silent.
  let emptyDoneJson = #"{"going":false,"summarized":true,"summary_status":"done","summary":"","updated_at":1767034800,"stale_after":1767036600}"#
  let emptyDoneTalk = try! decoder.decode(GlanceTalk.self, from: Data(emptyDoneJson.utf8))
  check(emptyDoneTalk.isPendingSummary, false, "P1-5: empty done is not pending")
  check(emptyDoneTalk.hasLiveSummary, false, "P1-5: empty done has no live summary")

  // P1-5: explicit pending summary shows pending.
  let pendingJson = #"{"going":false,"summarized":false,"summary_status":"pending","conversation_id":"c-pend","updated_at":1767034800,"stale_after":1767036600}"#
  let pendingTalk = try! decoder.decode(GlanceTalk.self, from: Data(pendingJson.utf8))
  check(pendingTalk.isPendingSummary, true, "P1-5: pending status is pending")
  check(pendingTalk.hasLiveSummary, true, "P1-5: pending has live summary")

  // P1-5: legacy payload omitting `summarized` & `summary_status` but carrying `summary` renders summary (NOT pending).
  let legacyJson = #"{"going":false,"conversation_id":"c-old","title":"旧服纪要","summary":"旧服没有 summarized 字段，但摘要正文完整。","updated_at":1767034800,"stale_after":1767036600}"#
  let legacyTalk = try! decoder.decode(GlanceTalk.self, from: Data(legacyJson.utf8))
  check(legacyTalk.isPendingSummary, false, "P1-5: legacy summary with text is not pending")
  check(legacyTalk.hasLiveSummary, true, "P1-5: legacy summary with text activates")
  check(legacyTalk.effectiveSummary, "旧服没有 summarized 字段，但摘要正文完整。", "P1-5: legacy summary text preserved")

  // P1-1: Account A -> B switch rejects delayed remote card from Account A (both by accountId/server and by floorSec).
  let sessionB = GlanceModel.SessionScope(
    ownerKey: "owner-b",
    server: "https://cloud-b.example.invalid",
    accountId: "user-b",
    generation: 2,
    floorSec: nowSec
  )
  let remoteFromA = GlanceState(
    mode: .recording,
    talk: GlanceTalk(
      going: false,
      summarized: true,
      conversationId: "c-a-late",
      title: "账号 A 的迟到推送",
      summary: "绝不能出现在账号 B 锁屏上。",
      updatedAt: nowSec + 10,
      staleAfter: nowSec + 1810,
      accountId: "user-a",
      server: "https://cloud-a.example.invalid"
    )
  )
  check(
    GlanceModel.resolveLiveSummaryState(
      localState: nil,
      existingRemoteState: remoteFromA,
      glanceEnabled: true,
      nowSec: nowSec + 10,
      session: sessionB
    ),
    nil,
    "P1-1: mismatched accountId/server remote card rejected on account B"
  )

  let unscopedPreSwitch = GlanceState(
    mode: .recording,
    talk: GlanceTalk(
      going: false,
      summarized: true,
      conversationId: "c-pre-switch",
      title: "换号前旧卡",
      summary: "换号前的旧远端卡不得重新显示。",
      updatedAt: nowSec - 1,
      staleAfter: nowSec + 1799
    )
  )
  check(
    GlanceModel.resolveLiveSummaryState(
      localState: nil,
      existingRemoteState: unscopedPreSwitch,
      glanceEnabled: true,
      nowSec: nowSec + 10,
      session: sessionB
    ),
    nil,
    "P1-1: pre-switch/pre-logout remote card with updatedAt <= floorSec rejected"
  )

  // P1-1: Logout -> re-login same account B rejects pre-logout card (updatedAt <= floorSec), accepts post-login card.
  let preLogoutB = GlanceState(
    mode: .recording,
    talk: GlanceTalk(
      going: false,
      summarized: true,
      conversationId: "c-b-old",
      title: "退登前卡片",
      summary: "退登再登录后旧卡不得复活。",
      updatedAt: nowSec,
      staleAfter: nowSec + 1800,
      accountId: "user-b",
      server: "https://cloud-b.example.invalid"
    )
  )
  check(
    GlanceModel.resolveLiveSummaryState(
      localState: nil,
      existingRemoteState: preLogoutB,
      glanceEnabled: true,
      nowSec: nowSec + 10,
      session: sessionB
    ),
    nil,
    "P1-1: pre-logout card for same account rejected when updatedAt <= floorSec"
  )

  let postLoginB = GlanceState(
    mode: .recording,
    talk: GlanceTalk(
      going: false,
      summarized: true,
      conversationId: "c-b-new",
      title: "重新登录后新卡",
      summary: "属于当前会话的新摘要正常显示。",
      updatedAt: nowSec + 5,
      staleAfter: nowSec + 1805,
      accountId: "user-b",
      server: "https://cloud-b.example.invalid"
    )
  )
  check(
    GlanceModel.resolveLiveSummaryState(
      localState: nil,
      existingRemoteState: postLoginB,
      glanceEnabled: true,
      nowSec: nowSec + 10,
      session: sessionB
    )?.talk?.conversationId,
    "c-b-new",
    "P1-1: post-login card for current account accepted"
  )

  // P1-1: Stale local snapshot carrying old generation during clear is rejected.
  let staleLocalGen = GlanceState(
    mode: .recording,
    talk: GlanceTalk(
      going: true,
      conversationId: "going-1",
      title: "清理前本地卡",
      updatedAt: nowSec + 5,
      staleAfter: nowSec + 185
    ),
    ownerKey: "owner-b",
    sessionGen: 1
  )
  check(
    GlanceModel.resolveLiveSummaryState(
      localState: staleLocalGen,
      existingRemoteState: nil,
      glanceEnabled: true,
      nowSec: nowSec + 10,
      session: sessionB
    ),
    nil,
    "P1-1: local state with stale generation rejected after clear"
  )

  // P1-1b: View-level display helpers (activeDisplayTalk / isHiddenStaleSummary / islandSpec / GlanceLink.url)
  // and GlanceSessionStore hide wrong-owner or pre-logout cards even while Runner is suspended.
  let storeSuite = "glance-session-check-\(UUID().uuidString)"
  let storeDefaults = UserDefaults(suiteName: storeSuite)!
  defer { storeDefaults.removePersistentDomain(forName: storeSuite) }
  GlanceSessionStore.save(sessionB, defaults: storeDefaults)
  let loadedScope = GlanceSessionStore.load(defaults: storeDefaults)
  check(loadedScope, sessionB, "P1-1b: GlanceSessionStore round-trips SessionScope")

  check(
    GlanceModel.activeDisplayTalk(remoteFromA, stale: false, nowSec: nowSec + 10, session: loadedScope),
    nil,
    "P1-1b: LockScreenView/activeDisplayTalk hides account A card when account B is active"
  )
  check(
    GlanceModel.isHiddenStaleSummary(remoteFromA, stale: false, nowSec: nowSec + 10, session: loadedScope),
    true,
    "P1-1b: wrong-owner card is hidden as stale summary at display entry"
  )
  check(
    GlanceModel.islandSpec(remoteFromA, stale: false, nowSec: nowSec + 10, session: loadedScope).trailing,
    .hiddenSummary,
    "P1-1b: Dynamic Island compact view hides wrong-owner summary"
  )
  check(
    GlanceLink.url(for: remoteFromA, stale: false, nowSec: nowSec + 10, session: loadedScope),
    nil,
    "P1-1b: wrong-owner card exposes no deep link"
  )
  check(
    GlanceModel.activeDisplayTalk(postLoginB, stale: false, nowSec: nowSec + 10, session: loadedScope, requireSession: true)?.conversationId,
    "c-b-new",
    "P1-1b: current-owner post-login card renders normally in views"
  )

  // P1-1b fail-closed: missing or corrupt shared session MUST hide summary and disable deep link.
  GlanceSessionStore.clear(defaults: storeDefaults)
  let missingScope = GlanceSessionStore.load(defaults: storeDefaults)
  check(missingScope, nil, "P1-1b: cleared GlanceSessionStore returns nil")
  check(
    GlanceModel.activeDisplayTalk(postLoginB, stale: false, nowSec: nowSec + 10, session: missingScope, requireSession: true),
    nil,
    "P1-1b: missing shared session hides activeDisplayTalk fail-closed"
  )
  check(
    GlanceModel.isHiddenStaleSummary(postLoginB, stale: false, nowSec: nowSec + 10, session: missingScope, requireSession: true),
    true,
    "P1-1b: missing shared session marks card hidden"
  )
  check(
    GlanceModel.islandSpec(postLoginB, stale: false, nowSec: nowSec + 10, session: missingScope, requireSession: true).trailing,
    .hiddenSummary,
    "P1-1b: missing shared session hides Dynamic Island summary"
  )
  check(
    GlanceLink.url(for: postLoginB, stale: false, nowSec: nowSec + 10, session: missingScope, requireSession: true),
    nil,
    "P1-1b: missing shared session disables deep link"
  )

  storeDefaults.set(Data("{corrupt-json".utf8), forKey: GlanceSessionStore.key)
  let corruptScope = GlanceSessionStore.load(defaults: storeDefaults)
  check(corruptScope, nil, "P1-1b: corrupt GlanceSessionStore data decodes as nil")
  check(
    GlanceModel.activeDisplayTalk(postLoginB, stale: false, nowSec: nowSec + 10, session: corruptScope, requireSession: true),
    nil,
    "P1-1b: corrupt shared session hides activeDisplayTalk fail-closed"
  )
  check(
    GlanceLink.url(for: postLoginB, stale: false, nowSec: nowSec + 10, session: corruptScope, requireSession: true),
    nil,
    "P1-1b: corrupt shared session disables deep link"
  )
}

// MARK: capture_upload dynamic thresholds & pause_s in GlanceModel / GlanceState
do {
  check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 2, pendingAgeS: 180,
                                behindS: 0, backlogBehindS: 1800, pendingBacklogAgeS: 180), .backlog,
        "custom pendingBacklogAgeS triggers at 180 s")
  check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 2, pendingAgeS: 179,
                                behindS: 0, backlogBehindS: 1800, pendingBacklogAgeS: 180), nil,
        "custom pendingBacklogAgeS calm at 179 s")
  check(GlanceModel.uploadIssue(noteCode: nil, fails: 0, haltedAt: 0, pending: 0, pendingAgeS: 0,
                                behindS: 600, backlogBehindS: 600, pendingBacklogAgeS: 600), .backlog,
        "custom backlogBehindS triggers at 600 s")
  check(GlanceModel.severity(mode: .recording, battery: 28, uploadIssue: nil, behindS: 0, lowBatteryPct: 30), .attention,
        "custom lowBatteryPct=30 flags 28%")
  let custom = GlanceState(mode: .recording, source: "ble", battery: 28, behindS: 600, pendingPieces: 3, pendingAgeS: 200,
                           uploadIssue: .backlog, lowBatteryPct: 30, backlogBehindS: 600, pendingBacklogAgeS: 180, pauseS: 600)
  let rt = try! JSONDecoder().decode(GlanceState.self, from: try! JSONEncoder().encode(custom))
  check(rt, custom, "custom GlanceState thresholds and pauseS round-trip")
  let chips = GlanceModel.chipKinds(custom, stale: false)
  check(chips.contains(.battery(28, low: true)), true, "chip uses custom lowBatteryPct")
  check(chips.contains(.recorderSync(behindS: 600, warn: true)), true, "chip uses custom backlogBehindS")
  let legacy = try! JSONDecoder().decode(GlanceState.self, from: Data(#"{"mode":"recording","source":"ble"}"#.utf8))
  check(legacy.lowBatteryPct, 20, "legacy decodes default lowBatteryPct")
  check(legacy.backlogBehindS, 1800, "legacy decodes default backlogBehindS")
  check(legacy.pendingBacklogAgeS, 600, "legacy decodes default pendingBacklogAgeS")
  check(legacy.pauseS, 300, "legacy decodes default pauseS")
  check(legacy.behindWarn, nil, "legacy decodes nil behindWarn")
  check(legacy.pendingWarn, nil, "legacy decodes nil pendingWarn")

  // Sub-minute threshold preservation: 95 s behind (> 90 s threshold) rounds display to 60 s but keeps warn=true
  let subMin = GlanceState(mode: .recording, source: "ble", battery: 90, behindS: 60, pendingPieces: 0, pendingAgeS: 0,
                           uploadIssue: .backlog, backlogBehindS: 90, pendingBacklogAgeS: 90, behindWarn: true, pendingWarn: false)
  check(GlanceModel.chipKinds(subMin, stale: false).contains(.recorderSync(behindS: 60, warn: true)), true,
        "95s rounded to 60s preserves warn=true for 90s threshold")
  check(GlanceModel.islandSpec(subMin).trailing, .alert(.backlog), "sub-minute backlog alert preserved on island")
  let subMinRt = try! JSONDecoder().decode(GlanceState.self, from: try! JSONEncoder().encode(subMin))
  check(subMinRt.behindWarn, true, "behindWarn round-trips")
  check(subMinRt.pendingWarn, false, "pendingWarn round-trips")
  check(subMin.neutralForPending.behindWarn, nil, "neutralForPending clears behindWarn")
}

// Multi-device TodayLedger time-interval union deduplication
do {
  let cal = GlanceDay()
  let base: Int64 = 1_767_312_000_000
  let dayKey = cal.key(base)
  var ledger = TodayLedger()
  // Phone mic [0, 10s), D3200 [5, 15s), LR [8, 12s) -> union is [0, 15s) = 15s (not 24s)
  let beanSpan = "bean1" + "@" + "D3200-1.ogg"
  let lrSpan = "lr1" + "@" + "LR-P1-2.ogg"
  ledger.addLiveSpan(name: "mic1.ogg", startMs: base, seconds: 10.0, calendar: cal)
  ledger.addLiveSpan(name: beanSpan, startMs: base + 5_000, seconds: 10.0, calendar: cal)
  ledger.addLiveSpan(name: lrSpan, startMs: base + 8_000, seconds: 4.0, calendar: cal)
  check(Int(ledger.seconds(day: dayKey).rounded()), 15, "concurrent overlapping pieces deduplicated by union")

  // Deleting mic1 moves it to deletedIntervals while union with live bean1 stays 15s
  ledger.deleteSpan(name: "mic1.ogg", startMs: base, seconds: 10.0, calendar: cal)
  check(Int(ledger.seconds(day: dayKey).rounded()), 15, "union preserved across live + deleted intervals")

  ledger.deleteSpan(name: beanSpan, startMs: base + 5_000, seconds: 10.0, calendar: cal)
  ledger.deleteSpan(name: lrSpan, startMs: base + 8_000, seconds: 4.0, calendar: cal)
  let persisted = ledger.persistedDeletedIntervals()
  check(persisted[dayKey]?.count, 1, "overlapping deleted intervals merge to one")
  check(persisted[dayKey]?.first, [base, base + 15_000], "merged deleted interval spans [0, 15s)")

  var restored = TodayLedger()
  restored.restore(deletedIntervals: persisted)
  check(Int(restored.seconds(day: dayKey).rounded()), 15, "restored deleted intervals preserve union total")

  // P2: Upgrade-day preservation — pre-upgrade legacy seconds survive alongside new intervals
  var upgraded = TodayLedger()
  upgraded.restore(deleted: [dayKey: 1800.0])
  upgraded.restore(deletedIntervals: [dayKey: [[base, base + 60_000]]])
  check(Int(upgraded.seconds(day: dayKey).rounded()), 1860, "upgrade-day preserves legacy base + new interval")
  check(upgraded.persistedLegacyDeleted()[dayKey], 1800.0, "legacy base kept distinct for restarts")

  // P1-3: WidgetToggleEvaluator.resolveSource always resolves activeSource="both" to "mic" for desktop widgets
  check(WidgetToggleEvaluator.resolveSource(prefsSource: "mic", snapshotSource: "mic", activeSource: "both"), "mic", "both resolves to mic")
  check(WidgetToggleEvaluator.resolveSource(prefsSource: "ble", snapshotSource: "mic", activeSource: "both"), "mic", "ble prefs + mic snapshot + both resolves to mic")
  check(WidgetToggleEvaluator.resolveSource(prefsSource: "ble", snapshotSource: "ble", activeSource: "both"), "mic", "ble prefs + ble snapshot + both resolves to mic")
}

// MARK: No-App-Group local Live Activity display, remote fail-closed, neutral expired spec & expiry cleanup

do {
  let nowSec: Int64 = 1_767_034_800

  // 1. GlanceSessionStore.hasSharedContainer verifies BOTH non-empty ID and non-nil containerURL.
  check(GlanceSessionStore.hasSharedContainer(appGroupId: nil, containerURL: { _ in URL(fileURLWithPath: "/tmp") }), false,
        "nil App Group ID means no shared container")
  check(GlanceSessionStore.hasSharedContainer(appGroupId: "", containerURL: { _ in URL(fileURLWithPath: "/tmp") }), false,
        "empty App Group ID means no shared container")
  check(GlanceSessionStore.hasSharedContainer(appGroupId: "$(LR_APP_GROUP)", containerURL: { _ in URL(fileURLWithPath: "/tmp") }), false,
        "unresolved xcconfig variable means no shared container")
  check(GlanceSessionStore.hasSharedContainer(appGroupId: "group.example.app", containerURL: { _ in nil }), false,
        "configured ID without entitlement containerURL returns false")
  check(GlanceSessionStore.hasSharedContainer(appGroupId: "group.example.app", containerURL: { _ in URL(fileURLWithPath: "/tmp") }), true,
        "configured ID with real containerURL returns true")

  let localTalk = GlanceTalk(
    going: true,
    people: 2,
    minutes: 4,
    topic: nil,
    summarized: false,
    todos: 0,
    conversationId: "c_local_nogroup",
    title: "产品需求评审",
    summary: "确认锁屏实时摘要在无共享容器环境下正常展示。",
    speakers: ["Alice", "Bob"],
    updatedAt: nowSec,
    staleAfter: nowSec + 1800,
    ownerKey: "owner-local"
  )
  let localStamped = GlanceState(
    mode: .recording,
    source: "mic",
    talk: localTalk,
    ownerKey: "owner-local",
    sessionGen: 3
  )
  let remoteUnstamped = GlanceState(
    mode: .recording,
    source: "mic",
    talk: GlanceTalk(
      going: false,
      people: 2,
      minutes: 0,
      summarized: true,
      conversationId: "c_remote_apns",
      title: "远端推送摘要",
      summary: "无共享容器且无本机身份戳时必须保持关闭。",
      speakers: ["Alice"],
      updatedAt: nowSec,
      staleAfter: nowSec + 1800
    ),
    ownerKey: nil,
    sessionGen: nil
  )
  let partialStampNoGen = GlanceState(mode: .recording, source: "mic", talk: localTalk, ownerKey: "owner-local", sessionGen: nil)
  let partialStampEmptyOwner = GlanceState(mode: .recording, source: "mic", talk: localTalk, ownerKey: "  ", sessionGen: 3)
  let mismatchedTalkOwner = GlanceState(
    mode: .recording,
    source: "mic",
    talk: GlanceTalk(going: true, conversationId: "c_bad", title: "冲突", summary: "冲突摘要", updatedAt: nowSec, staleAfter: nowSec + 1800, ownerKey: "owner-other"),
    ownerKey: "owner-local",
    sessionGen: 3
  )

  // 2. Without App Group (hasSharedContainer: false, session: nil): local Runner-stamped activity displays normally.
  check(GlanceModel.hasLocalSessionStamp(localStamped), true, "local stamped state recognized")
  check(GlanceModel.hasLocalSessionStamp(remoteUnstamped), false, "remote unstamped state is not local")
  check(GlanceModel.hasLocalSessionStamp(partialStampNoGen), false, "missing sessionGen is not local")
  check(GlanceModel.hasLocalSessionStamp(partialStampEmptyOwner), false, "blank ownerKey is not local")

  check(
    GlanceModel.activeDisplayTalk(localStamped, stale: false, nowSec: nowSec, session: nil,
                                  requireSession: true, hasSharedContainer: false)?.conversationId,
    "c_local_nogroup",
    "no-App-Group local Runner activity displays summary"
  )
  check(
    GlanceModel.isHiddenStaleSummary(localStamped, stale: false, nowSec: nowSec, session: nil,
                                     requireSession: true, hasSharedContainer: false),
    false,
    "no-App-Group local Runner activity is not hidden"
  )
  check(
    GlanceLink.url(for: localStamped, stale: false, nowSec: nowSec, session: nil,
                   requireSession: true, hasSharedContainer: false)?.absoluteString,
    "alldayrec://conversation/c_local_nogroup",
    "no-App-Group local Runner activity preserves conversation deep link"
  )
  check(
    GlanceModel.islandSpec(localStamped, stale: false, nowSec: nowSec, session: nil,
                           requireSession: true, hasSharedContainer: false),
    GlanceIslandSpec(severity: .normal, leadingSymbol: "text.bubble.fill", minimalSymbol: "text.bubble.fill",
                     trailing: .liveSummary(title: "产品需求评审", people: 2)),
    "no-App-Group local Runner activity renders live summary on Dynamic Island"
  )

  // 3. Without App Group (hasSharedContainer: false, session: nil): remote / partial / mismatched stays fail-closed.
  for (label, badState) in [
    ("remote unstamped", remoteUnstamped),
    ("missing sessionGen", partialStampNoGen),
    ("empty ownerKey", partialStampEmptyOwner),
    ("mismatched talk.ownerKey", mismatchedTalkOwner),
  ] {
    check(
      GlanceModel.activeDisplayTalk(badState, stale: false, nowSec: nowSec, session: nil,
                                    requireSession: true, hasSharedContainer: false),
      nil,
      "no-App-Group \(label) stays fail-closed"
    )
    check(
      GlanceModel.isHiddenStaleSummary(badState, stale: false, nowSec: nowSec, session: nil,
                                       requireSession: true, hasSharedContainer: false),
      true,
      "no-App-Group \(label) routes to neutral hidden summary state"
    )
    check(
      GlanceLink.url(for: badState, stale: false, nowSec: nowSec, session: nil,
                     requireSession: true, hasSharedContainer: false),
      nil,
      "no-App-Group \(label) exposes no conversation deep link"
    )
  }

  // 4. With App Group (hasSharedContainer: true): missing or mismatched session still fails closed even for local activity.
  check(
    GlanceModel.activeDisplayTalk(localStamped, stale: false, nowSec: nowSec, session: nil,
                                  requireSession: true, hasSharedContainer: true),
    nil,
    "with App Group, missing session still fails closed for local activity"
  )
  let wrongSession = GlanceModel.SessionScope(ownerKey: "owner-other", server: nil, accountId: nil, generation: 3, floorSec: 0)
  check(
    GlanceModel.activeDisplayTalk(localStamped, stale: false, nowSec: nowSec, session: wrongSession,
                                  requireSession: true, hasSharedContainer: true),
    nil,
    "with App Group, wrong session fails closed for local activity"
  )
  let matchingSession = GlanceModel.SessionScope(ownerKey: "owner-local", server: nil, accountId: nil, generation: 3, floorSec: 0)
  check(
    GlanceModel.activeDisplayTalk(localStamped, stale: false, nowSec: nowSec, session: matchingSession,
                                  requireSession: true, hasSharedContainer: true)?.conversationId,
    "c_local_nogroup",
    "with App Group, matching session displays local activity"
  )

  // 5. Expired / stale local activity hides all private content, exposes nil deep link, and uses neutral waveform spec.
  let staleSpec = GlanceModel.islandSpec(localStamped, stale: true, nowSec: nowSec, session: nil,
                                         requireSession: true, hasSharedContainer: false)
  check(staleSpec, GlanceIslandSpec(severity: .normal, leadingSymbol: "waveform", minimalSymbol: "waveform",
                                    trailing: .hiddenSummary),
        "stale summary renders neutral waveform icon instead of empty/circle")
  check(GlanceLink.url(for: localStamped, stale: true, nowSec: nowSec, session: nil,
                       requireSession: true, hasSharedContainer: false),
        nil, "stale local activity exposes no private deep link")
  check(GlanceModel.activeDisplayTalk(localStamped, stale: false, nowSec: nowSec + 1800, session: nil,
                                      requireSession: true, hasSharedContainer: false),
        nil, "expired local activity past staleAfter hides summary")
  check(GlanceModel.isHiddenStaleSummary(localStamped, stale: false, nowSec: nowSec + 1800, session: nil,
                                         requireSession: true, hasSharedContainer: false),
        true, "expired local activity marks hiddenStale")

  // 6. Lifecycle expiry cleanup delay and endAll plan when staleAfter elapses or activity becomes .stale.
  check(GlanceModel.expiryCleanupDelay(state: localStamped, nowSec: nowSec), 1800, "fresh activity schedules cleanup at staleAfter")
  check(GlanceModel.expiryCleanupDelay(state: localStamped, nowSec: nowSec + 1800), 0, "expired activity schedules immediate cleanup")
  check(GlanceModel.expiryCleanupDelay(state: GlanceState(mode: .updating, source: "ble", dfuStage: .uploading, dfuPct: 50), nowSec: nowSec),
        nil, "OTA activity has no summary expiry cleanup delay")

  let expiredResolved = GlanceModel.resolveLiveSummaryState(
    localState: nil,
    existingRemoteState: localStamped,
    existingRemoteStale: false,
    glanceEnabled: true,
    nowSec: nowSec + 1800,
    session: matchingSession
  )
  check(expiredResolved, nil, "resolveLiveSummaryState drops expired activity at staleAfter")
  let cleanupPlan = GlanceModel.plan(
    recording: expiredResolved != nil,
    activities: [GlanceActivity(startedAt: Date(timeIntervalSince1970: Double(nowSec)), state: .stale)],
    pendingTarget: nil,
    appActive: false,
    supportsScheduled: false,
    now: Date(timeIntervalSince1970: Double(nowSec + 1800))
  )
  check(cleanupPlan.endAll, true, "expired/stale activity triggers endAll even in background")
}

print("livecheck ok")
