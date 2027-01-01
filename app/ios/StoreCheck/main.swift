// The record stream as the phone takes it (Runner/Store.swift), the cases of the Android app's StoreTest.kt and the data
// of firmware/devkit/lr_sync.py's selftest: mirror (LIVE with holes READ again), pieces dated by the nearest 'T', frames
// held for a boot without one, closed files finished and deletable once their pieces are uploaded; the recorder's
// event log (Runner/DeviceLog.swift, DeviceLogTest.kt's case); what a firmware update checks first and leaves in the
// device log (Runner/Dfu.swift); the whole update of a recorder with MCUboot (Runner/SmpDfu.swift); and listening on the phone (Runner/Listen.swift). Foundation only, so CI runs it on Linux:
//   cd app/ios && swiftc -o /tmp/storecheck Runner/Store.swift Runner/DeviceLog.swift Runner/Dfu.swift Runner/Listen.swift Runner/SmpDfu.swift "$PWD/StoreCheck/main.swift" && /tmp/storecheck
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(AVFoundation)
import AVFoundation
#endif

func check<T: Equatable>(_ got: T, _ want: T, _ what: String, line: Int = #line) {
  if got != want { print("FAIL line \(line) \(what): got \(got), want \(want)"); exit(1) }
}

check(Store.fullNameConfirmed("LR-N6-2022", state: -1), false, "ambiguous short name")
check(Store.fullNameConfirmed("LR-N6-2022-ABCD", state: 0), true, "scan response")
check(Store.fullName("LR-N6-2022-ABCD"), true, "hyphenated board")
check(Store.fullName("LR-N6--ABCD"), false, "empty model segment")
check(Store.fullName("D3200-ABCD"), false, "bean")

check(Store.boardName(["LR-N6-2022", "LR-N6-2022-ABCD"]), "LR-N6-2022-ABCD", "prefer full name")
let futureStatus = Store.rawStatus([UInt8](repeating: 0, count: 59) + [1], Data([255,255,1,2,3,4]))
check(futureStatus["time_extra_b64"], "AQ==", "opaque TIME")
check(futureStatus["adv_extra_b64"], "BA==", "opaque manufacturer data")
check(Store.formatFrame(0x12345678, force: false), [9,120,86,52,18], "blank format")
check(Store.formatFrame(0x12345678, force: true), [9,120,86,52,18,1], "confirmed format")
for op in 0...255 { check(Store.allowedCommand(op, 240), (48...127).contains(op), "reserved range") }
check(Store.allowedCommand(64, 241), false, "oversize")

// Resolve relative to this source, not the process working directory. CI compiles using an absolute source path.
let fixtureURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("fixtures/record-stream.json")
let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as! [String: Any]
func hex(_ s: String) -> Data {
  let chars = Array(s)
  return Data(stride(from: 0, to: chars.count, by: 2).map { UInt8(String(chars[$0...($0 + 1)]), radix: 16)! })
}
let mirrorVector = fixture["mirror"] as! [String: Any]
let mirrorPieces = mirrorVector["pieces"] as! [[Int64]]
func sharedNames(_ count: Int) -> [String] { mirrorPieces.prefix(count).map { "\($0[0])@LR-P1-BDAE.ogg" } }
func frameCount(_ file: URL) throws -> Int64 {
  let b = [UInt8](try Data(contentsOf: file))
  let last = (0...(b.count - 4)).last { Array(b[$0..<($0 + 4)]) == [79, 103, 103, 83] }!
  return Int64(Store.le(b, last + 6, 8)) / 480
}

func a(_ first: Int, _ n: Int) -> Data {
  Data([0x41, UInt8(n)] + Store.le(UInt32(first)) + (0..<n).flatMap { [2, UInt8($0), UInt8($0)] })
}
func t(_ frame: Int, _ epoch: Int64) -> Data { Data([0x54] + Store.le(UInt32(frame)) + Store.le(UInt64(epoch))) }
let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("storecheck-\(UUID().uuidString)")
atexit { try? FileManager.default.removeItem(at: tmpRoot) }  // every tmp() of the run, also after a FAIL's exit(1)
func tmp() -> URL {
  let d = tmpRoot.appendingPathComponent(UUID().uuidString)
  try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
  return d
}
func names(_ out: URL) -> [String] {
  ((try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? []).filter { $0.hasSuffix(".ogg") }
    .sorted { Int64($0.split(separator: "@")[0])! < Int64($1.split(separator: "@")[0])! }
}
func clear(_ d: URL) { for n in (try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? [] { try? FileManager.default.removeItem(at: d.appendingPathComponent(n)) } }
func count(_ hay: Data, _ needle: String) -> Int {
  let h = [UInt8](hay), n = [UInt8](needle.utf8)
  return (0...(h.count - n.count)).filter { Array(h[$0..<($0 + n.count)]) == n }.count
}

// mirror
do {
  let dir = tmp(), out = tmp(), undated = tmp()
  let f = (mirrorVector["file"] as! NSNumber).int64Value
  let stream = hex(mirrorVector["hex"] as! String)
  let m = Mirror(dir)
  for d in mirrorVector["deliveries"] as! [[String: Any]] {
    let start = d["start"] as! Int, end = d["end"] as! Int
    check(try m.put(f, Int64(start), stream.subdata(in: start..<end)),
          (d["hole"] as? NSNumber)?.int64Value, "shared delivery")
  }
  check(m.have(f), Int64(stream.count), "mirrored")
  m.listed([f: 80], open: f)

  // the open file: pieces of >= 15 frames at record ends, a gap ends one, the last frames wait
  check(try m.pieces(out, undated, tag: "LR-P1-BDAE", liveFrames: 15, boot: 1), 2, "open file pieces")
  check(names(out), sharedNames(2), "open file names")

  // the stream moved on (the board rebooted: boot 2): this file is closed and whole, its last frames go too
  let g: Int64 = 2 << 16
  check(try m.put(g, 0, a(0, 5)), nil, "boot 2, no 'T' yet")
  m.listed([f: Int64(stream.count), g: 21], open: g)
  check(try m.pieces(out, undated, tag: "LR-P1-BDAE", liveFrames: 15, boot: 2), 1, "closed file's last piece")
  check(names(out).last, sharedNames(3).last, "last piece")
  check(m.done(out), [], "pieces not uploaded yet")
  let entries = [f: Int64(stream.count), g: 21]
  check(m.pending(entries, f, out, "LR-P1-BDAE")?.0, 3, "only the selected file")
  check(m.pending(entries, nil, out, "LR-P1-BDAE")?.0, 4, "uncut suffix and queued pieces")
  clear(out)  // the uploader took them
  check(m.done(out), [f], "deletable")

  // state survives a restart; boot 2 gets its 'T' later in the stream and its frames go then
  let m2 = Mirror(dir)
  check(m2.done(out), [f], "after a restart")
  check(try m2.put(g, 21, t(5, 2_000_000)), nil, "boot 2's 'T'")
  check(try m2.pieces(out, undated, tag: "LR-P1-BDAE", liveFrames: 15, boot: 2), 0, "5 frames of the open file: wait for more")
  check(try m2.put(g, 34, a(5, 10)), nil, "more frames")
  check(try m2.pieces(out, undated, tag: "LR-P1-BDAE", liveFrames: 15, boot: 2), 1, "boot 2 dated")
  check(names(out), ["1999950@LR-P1-BDAE.ogg"], "boot 2 piece")
  try m2.drop(f)
  check(m2.have(f), 0, "dropped")
}

// Explicit reread, delete and format must never remove already queued pieces.
do {
  let dir = tmp(), out = tmp(), undated = tmp()
  let f: Int64 = 1 << 16, open = f + 1
  let audio = t(0, 1000000) + a(0, 10), size = Int64(audio.count)
  let m = Mirror(dir)
  m.listed([f: size, open: size], open: open)
  _ = try m.put(f, 0, audio)
  check(try m.pieces(out, undated, tag: "LR", liveFrames: 15, boot: 1), 1, "initial cut")
  check(m.files[f]?.finished, true, "finished before reread")
  m.files[f]?.unsure = true
  check(try m.rewind(open), false, "open file busy")
  check(try m.rewind(f), true, "closed file rewound")
  check(m.have(f), 0, "discard old BIN")
  check(Mirror(dir).missing().contains { $0.0 == f && $0.1 == 0 }, true, "resumable from zero")
  let fresh = m.files[f]!
  check(!fresh.finished && !fresh.unsure && fresh.cut == 0 && fresh.pieces.isEmpty, true, "cut reset")
  check(names(out).count, 1, "rewind preserves queue")
  clear(out) // simulate upload
  _ = try m.put(f, 0, audio)
  check(try m.pieces(out, undated, tag: "LR", liveFrames: 15, boot: 1), 1, "reread cut again")
  let queued = out.appendingPathComponent(names(out).first!), bytes = try Data(contentsOf: queued)
  try m.drop(f)
  check(Mirror(dir).files[f] == nil && m.files[open] != nil, true, "drop just the target")
  _ = try m.put(open, 0, audio)
  try m.formatted()
  let next = Mirror(dir)
  check(next.files.isEmpty, true, "no stale progress")
  check(next.have(open), 0, "format removed the old BIN")
  check(try Data(contentsOf: queued), bytes, "phone copy preserved")
  next.listed([open: size], open: open + 1)
  _ = try next.put(open, 0, t(0, 2000000) + a(0, 10))
  check(try next.pieces(out, undated, tag: "LR", liveFrames: 15, boot: 1), 1, "reused number")
  check(names(out).map { String($0.prefix { $0 != "@" }) }, ["1000000", "2000000"], "new audio uses the new clock")
}

// the hold goes once the backlog is all up: the last READ's bytes cut into pieces first, and all of it up to where
// LIVE began, not to the hold a minute before (10-08: let go 1-3 s early, the backlog's last minute queued);
// StoreTest.backlogUp's case
do {
  let dir = tmp(), out = tmp(), undated = tmp()
  let f: Int64 = 1 << 16, g: Int64 = 1 << 16 | 1  // the backlog file, and the one LIVE goes on in
  let backlog = t(0, 1_000_000) + a(0, 10) + a(10, 10)  // 200 ms from 1_000_000
  let m = Mirror(dir)
  m.listed([f: Int64(backlog.count)], open: g)
  check(try m.put(f, 0, backlog), nil, "READ to its end")
  let live: Int64 = 1_000_200, hold = live - 60_000  // holdAhead
  check(m.up(out, before: live), true, "its bytes not cut yet: up, so cut first")
  check(try m.pieces(out, undated, tag: "LR-P3-BDAE", liveFrames: 15, boot: 1), 1, "the backlog's piece")
  check(m.up(out, before: live), false, "its piece is queued, after the hold, before LIVE began")
  check(m.up(out, before: hold), true, "up to the hold only: it would go now")
  clear(out)  // the uploader took it
  check(m.up(out, before: live), true, "all up")
}

// what is said now sent ahead of a backlog still on the card: where its first piece starts, before it is made
do {
  let dir = tmp(), out = tmp(), undated = tmp()
  let m = Mirror(dir)
  let old: Int64 = 1 << 16 | 1, open: Int64 = 1 << 16 | 2  // a closed file not read yet; the one the stream goes on in
  m.listed([old: 72, open: 85], open: open)
  check(m.nextStart(from: open), nil, "nothing of the open file yet")
  _ = try m.put(open, 0, t(100, 5_000_000) + a(100, 10) + a(110, 10))
  check(m.nextStart(from: open), 5_000_000, "its first frame, by its 'T'")
  check(try m.pieces(out, undated, tag: "X", liveFrames: 15, boot: 1), 1, "the piece")
  check(names(out), ["5000000@X.ogg"], "starts where nextStart said")
  check(m.nextStart(from: open), nil, "all of it in pieces")
  _ = try m.put(old, 0, a(80, 10) + a(90, 10))  // the backlog, read off the card afterwards
  check(m.nextStart(from: open), nil, "older files are not ahead")
  check(m.nextStart(from: old), 4_999_800, "dated by the same boot's 'T'")
  check(try m.pieces(out, undated, tag: "X", liveFrames: 15, boot: 1), 1, "the backlog's piece")
  check(names(out), ["4999800@X.ogg", "5000000@X.ogg"], "older than what went ahead")
}

// undated
do {
  let dir = tmp(), out = tmp(), undated = tmp()
  let m = Mirror(dir)
  let f: Int64 = 4 << 16  // boot 4 lost power before any phone came: no 'T', and boot 5 runs now
  _ = try m.put(f, 0, a(0, 10) + a(20, 3))  // two runs (frames 10..19 lost): one undated file
  m.listed([f: 51, 5 << 16: 0, 3 << 16: 0], open: 5 << 16)  // boot 3's file: listed, empty
  check(try m.pieces(out, undated, tag: "LR-X1-567E", liveFrames: 500, boot: 5), 0, "nothing dated")
  check(try FileManager.default.contentsOfDirectory(atPath: undated.path), ["LR-X1-567E-00040000.ogg"], "one undated file")
  check(m.done(out), [3 << 16, f], "the empty file too: nothing in it, nothing to wait for")
}

// a full LIST
do {
  let m = Mirror(tmp())
  let old: Int64 = 6 << 16, open: Int64 = 7 << 16 | 2
  _ = try m.put(old, 0, a(0, 10))
  // 64 other files: a full LIST, which may have left out `old` and the open file: neither is closed
  m.listed(Dictionary(uniqueKeysWithValues: (0..<64).map { (Int64(1 << 16 | $0), Int64(0)) }), open: open)
  check(m.files[old]!.closed, false, "full LIST: old not closed")
  check(m.files[open]!.closed, false, "full LIST: open not closed")
  m.listed([open: 0], open: open)  // a short LIST: `old` is gone from the card
  check(m.files[old]!.closed, true, "short LIST: old closed")
}

// READs of a closed file that send nothing (Ble's stalls): noMore() takes what the mirror has, but the card may still
// hold the rest: no DELETE until a LIST says its size again; that LIST sends the READ on to the end. StoreTest.noMore's case
do {
  let out = tmp(), undated = tmp()
  let m = Mirror(tmp())
  let f: Int64 = 1 << 16, g: Int64 = 1 << 16 | 1  // a closed file half read; the one the stream goes on in
  let head = t(0, 1_000_000) + a(0, 10), rest = a(10, 10), size = Int64(head.count + rest.count)
  _ = try m.put(f, 0, head)
  m.listed([f: size, g: 0], open: g)
  check(m.missing().map { [$0.0, $0.1] }, [[f, Int64(head.count)]], "the rest to READ")
  check(m.noMore(f), size, "the fourth empty READ: cut")
  check(m.missing().map { [$0.0, $0.1] }, [], "no more READs of it this session")
  check(try m.pieces(out, undated, tag: "X", liveFrames: 15, boot: 1), 1, "what the mirror has, in a piece")
  clear(out)  // the uploader took it
  check(m.done(out), [], "not deleted: no LIST since the cut")
  check(m.listed([f: size, g: 0], open: g).map { [$0.0, $0.1, $0.2] }, [[f, Int64(head.count), size]], "the next LIST: size back")
  check(m.done(out), [], "not deleted: the card has more")
  check(m.missing().map { [$0.0, $0.1] }, [[f, Int64(head.count)]], "READ again from where the mirror ends")
  check(try m.put(f, Int64(head.count), rest), nil, "the rest")
  check(try m.pieces(out, undated, tag: "X", liveFrames: 15, boot: 1), 1, "its piece")
  clear(out)
  check(m.done(out), [f], "whole and up: deletable")
}

// the cut kept over a reconnect (a new Mirror on the same dir, as each BLE session makes): that session's first LIST,
// cut at listMax without the file, says nothing of it. StoreTest.noMoreKept's case
do {
  let dir = tmp(), out = tmp(), undated = tmp()
  let m = Mirror(dir)
  let f: Int64 = 1 << 16, g: Int64 = 1 << 16 | 1
  let head = t(0, 1_000_000) + a(0, 10), size = Int64(head.count) + 32
  _ = try m.put(f, 0, head)
  m.listed([f: size, g: 0], open: g)
  check(m.noMore(f), size, "cut")
  check(try m.pieces(out, undated, tag: "X", liveFrames: 15, boot: 1), 1, "what the mirror has, in a piece")
  clear(out)
  let m2 = Mirror(dir)
  var full: [Int64: Int64] = [g: 0]
  for i in 2..<Int64(Mirror.listMax + 1) { full[1 << 16 | i] = 100 }
  m2.listed(full, open: g)
  check(m2.done(out), [], "not deleted: a full LIST without it")
  m2.listed([f: size, g: 0], open: g)
  check(m2.missing().first.map { [$0.0, $0.1] }, [f, Int64(head.count)], "listed again: READ the rest")
}

// a LIST the card failed (opendir: no files, an error) says nothing of the files it leaves out: a half-read file is
// still READ, not deleted. StoreTest.listFailed's case
do {
  let out = tmp(), undated = tmp()
  let m = Mirror(tmp())
  let f: Int64 = 1 << 16, g: Int64 = 1 << 16 | 1
  let head = t(0, 1_000_000) + a(0, 10), size = Int64(head.count) + 32
  _ = try m.put(f, 0, head)
  m.listed([f: size, g: 0], open: g)
  m.listed([:], open: g, failed: true)
  check(m.missing().map { [$0.0, $0.1] }, [[f, Int64(head.count)]], "the rest still to READ")
  _ = try m.pieces(out, undated, tag: "X", liveFrames: 15, boot: 1)
  clear(out)
  check(m.done(out), [], "not deleted")
}

// a boot number counted before. 10-10's boot 1 (StoreTest.bootReused's case): file 3 uploaded, file 4 cut but
// for its last frames; boot 1 again on 10-13 (the card's count read as 0), at frame 1000. The mirror's boot 1, read
// back from its state.txt, is that earlier boot's: file 4's last frames go up by 10-10's 'T', both files and the 'T'
// go, and today's file 3 (the same name) is taken from 0 and dated by today's 'T', not 10-10's
do {
  let dir = tmp(), out = tmp(), undated = tmp()
  let old: Int64 = 1_791_000_000_000, now = old + 3 * 86_400_000
  let f3: Int64 = 1 << 16 | 3, f4: Int64 = 1 << 16 | 4
  let m0 = Mirror(dir)
  _ = try m0.put(f3, 0, t(7_000_000, old) + a(7_000_000, 10))
  _ = try m0.put(f4, 0, a(7_000_010, 10) + a(7_000_020, 10) + a(7_000_030, 5))
  m0.listed([f3: 49, f4: 108], open: f4)
  check(try m0.pieces(out, undated, tag: "X", liveFrames: 15, boot: 1), 2, "10-10's pieces")
  clear(out)  // uploaded
  check(m0.done(out), [f3], "10-10's file 3 deletable")
  let m = Mirror(dir)  // the state as the app left it
  check(try m.reused(boot: 1, frame: 1000, at: now, out: out, undated: undated, tag: "X"), true, "boot 1 again: an earlier boot's")
  check(names(out), ["\(old + 300)@X.ogg"], "file 4's last frames, dated by 10-10's 'T'")
  check([m.files.count, Int(m.have(f3)), Int(m.have(f4))], [0, 0, 0], "boot 1's files gone")
  check(m.done(out), [], "nothing of the card's to delete")
  clear(out)
  let today = t(900, now - 1000) + a(1000, 10) + a(1010, 10)
  check(try m.put(f3, 0, today), nil, "today's file 3 from offset 0")
  check(m.have(f3), Int64(today.count), "taken, not passed over as bytes the mirror had")
  m.listed([f3: Int64(today.count)], open: f3)
  check(try m.pieces(out, undated, tag: "X", liveFrames: 15, boot: 1), 1, "today's piece")
  check(names(out), ["\(now)@X.ogg"], "dated by today's 'T'")
  // the same boot later: its start 30 s off the 'T' it wrote (lost frames, drift) is still it
  check(try Mirror(dir).reused(boot: 1, frame: 7000, at: now + 90_000, out: out, undated: undated, tag: "X"), false, "the same boot")
  check(Mirror(dir).have(f3), Int64(today.count), "kept")

  // a boot that began within the margin of the last one (10-13 11:18 and 11:24 were both boot 1): its frames are behind
  let n = Mirror(tmp()), g: Int64 = 7 << 16
  _ = try n.put(g, 0, t(5000, old + 50_000) + a(5000, 10))
  check(try n.reused(boot: 7, frame: 3000, at: old + 55_000 + 30_000, out: out, undated: undated, tag: "X"), true, "frames went back")
  // the same boot, the link gone before the READ reached its 'T' (older firmware: the 'T' at the end of a file
  // recorded for hours): the mirror has its frames and no 'T'. Reconnected, they stay, and are dated once it comes
  let u = Mirror(tmp()), offline = a(0, 10) + a(10, 10)
  _ = try u.put(g, 0, offline)
  check(try u.reused(boot: 7, frame: 360_000, at: now, out: out, undated: undated, tag: "X"), false, "no 'T' yet: this boot's")
  check(u.have(g), Int64(offline.count), "its frames kept")
  _ = try u.put(g, Int64(offline.count), t(359_000, now - 10_000))
  check(try u.reused(boot: 7, frame: 360_100, at: now + 1000, out: out, undated: undated, tag: "X"), false, "its 'T' agrees")
  check(try u.reused(boot: 0, frame: 100, at: now, out: out, undated: undated, tag: "X"), false, "boot 0: no count to reuse")
}

// Shared clock drift / frame rollback / distant boot-reuse boundaries; fresh state per case.
do {
  let v = fixture["reuse"] as! [String: Any], f = (fixture["reuse"] as! [String: Any])["file"] as! Int64
  for c in v["cases"] as! [[String: Any]] {
    let m = Mirror(tmp())
    _ = try m.put(f, 0, hex(v["hex"] as! String))
    check(try m.reused(boot: f >> 16, frame: c["frame"] as! Int64, at: c["at"] as! Int64,
                       out: tmp(), undated: tmp(), tag: "X"), c["reused"] as! Bool, "shared reuse boundary")
  }
}

// lr_sync.py's selftest data. boot 1: a gap at 5..8, a cut-short tail; its 'T' in the middle of the stream, after the
// frames it dates. boot 2: rebooted, never synced: time unknown. boot 3: the open file, its 'T' (this connection's) last
do {
  let dir = tmp(), out = tmp(), undated = tmp()
  let archive = fixture["archive"] as! [String: Any]
  let files = Dictionary(uniqueKeysWithValues: (archive["files"] as! [[String: Any]]).map {
    (($0["file"] as! NSNumber).int64Value, hex($0["hex"] as! String))
  })
  let m = Mirror(dir)
  for (f, b) in files { check(try m.put(f, 0, b), nil, "file \(f)") }
  m.listed(files.mapValues { Int64($0.count) }, open: 3 << 16)
  check(try m.pieces(out, undated, tag: "LR-P1-BDAE", liveFrames: 15, boot: 3), 2, "boot 1's runs")
  let runs = archive["runs"] as! [[Any]]
  check(names(out), runs.prefix(2).map { "\(($0[0] as! NSNumber).int64Value)@LR-P1-BDAE.ogg" }, "dated by a 'T' after them")
  check(try FileManager.default.contentsOfDirectory(atPath: undated.path), ["LR-P1-BDAE-00020000.ogg"], "boot 2 undated")
  m.listed(files.mapValues { Int64($0.count) }.merging([3 << 16 | 1: 0]) { $1 }, open: 3 << 16 | 1)  // the stream moved on
  check(try m.pieces(out, undated, tag: "LR-P1-BDAE", liveFrames: 15, boot: 3), 1, "boot 3's run once its file closed")
  check(names(out).last, "\((runs[3][0] as! NSNumber).int64Value)@LR-P1-BDAE.ogg", "boot 3 dated by the 'T' after it")
  for r in runs {
    let file: URL
    if let timestamp = r[0] as? NSNumber {
      file = out.appendingPathComponent("\(timestamp.int64Value)@LR-P1-BDAE.ogg")
    } else {
      file = undated.appendingPathComponent("LR-P1-BDAE-00020000.ogg")
    }
    check(try frameCount(file), (r[1] as! NSNumber).int64Value, "shared frame count")
  }
}

// a board's frame clock ~74 ppm fast: the boot's rate learned from its 'T' pairs (late, another boot's, too close
// ones left out), its closed file's run dated by it; too few pairs: 10 ms a frame
do {
  let v = fixture["rate"] as! [String: Any]
  for c in v["cases"] as! [[String: Any]] {
    let ts = (c["syncs"] as! [[NSNumber]]).map { (frame: $0[0].int64Value, epochMs: $0[1].int64Value) }
    check(abs(Store.bootRate(ts) - (c["rate"] as! NSNumber).doubleValue) < 1e-12, true, "\(c["what"]!): rate")
    for q in c["at"] as! [[NSNumber]] {
      check(Store.at(ts, q[0].int64Value), q[1].int64Value, "\(c["what"]!): at \(q[0])")
    }
  }
  let dir = tmp(), out = tmp(), undated = tmp(), f = (v["file"] as! NSNumber).int64Value, b = hex(v["hex"] as! String)
  let m = Mirror(dir)
  check(try m.put(f, 0, b), nil, "rate file")
  m.listed([f: Int64(b.count)], open: 6 << 16)
  check(m.nextStart(from: f), (v["runs"] as! [[NSNumber]])[0][0].int64Value, "nextStart at the boot's rate")
  check(try m.pieces(out, undated, tag: "X", liveFrames: 15, boot: 6), 1, "rate file's run")
  check(names(out), (v["runs"] as! [[NSNumber]]).map { "\($0[0].int64Value)@X.ogg" }, "dated at the boot's rate")
  // the event log's records dated as the pieces: the cases' 'T's as TIME records, then one record at each frame asked
  for c in v["cases"] as! [[String: Any]] {
    let syncs = c["syncs"] as! [[NSNumber]], at = c["at"] as! [[NSNumber]]
    let recs = (syncs.map { ($0[0].int64Value, 14, $0[1].int64Value) } + at.map { ($0[0].int64Value, 9, 0) })
      .enumerated().map { DeviceLog.Rec(seq: Int64($0.offset), boot: 1, t: $0.element.0, code: $0.element.1, x: 0,
                                        a: $0.element.2 & 0xffff_ffff, b: $0.element.2 >> 32) }
    check(Array(DeviceLog.dates(recs, known: [:]).suffix(at.count)), at.map { $0[1].int64Value }, "\(c["what"]!): log")
  }
  // a board 92 ppm fast, 8 days into one boot: still this boot at its rate (at 10 ms a frame 64 s off)
  let ru = v["reuse"] as! [String: Any], rf = (ru["file"] as! NSNumber).int64Value
  for c in ru["cases"] as! [[String: Any]] {
    let m = Mirror(tmp())
    _ = try m.put(rf, 0, hex(ru["hex"] as! String))
    let frame = (c["frame"] as! NSNumber).int64Value, at = (c["at"] as! NSNumber).int64Value
    check(try m.reused(boot: rf >> 16, frame: frame, at: at, out: tmp(), undated: tmp(), tag: "X"),
          c["reused"] as! Bool, "\(c["what"]!)")
  }
}

// a piece appends one line to the state instead of writing all of it again (at 1 s pieces that grew with every
// piece of the open file); a restart reads the lines back, finds the 'T' again and goes on where the last piece ended
do {
  let dir = tmp(), out = tmp(), undated = tmp()
  let f: Int64 = 1 << 16 | 1, state = dir.appendingPathComponent("state.txt").path
  func file() -> (ino: UInt64, size: UInt64) {
    let a = try! FileManager.default.attributesOfItem(atPath: state)
    return ((a[.systemFileNumber] as! NSNumber).uint64Value, (a[.size] as! NSNumber).uint64Value)
  }
  let m = Mirror(dir)
  var off = Int64(t(0, 1_000_000).count)
  _ = try m.put(f, 0, t(0, 1_000_000))
  m.listed([f: off], open: f)  // as LIST leaves it
  let before = file()
  for s in 0..<60 {  // a minute in 1 s pieces (the foreground slice), one pieces() a second
    for i in 0..<10 { let r = a(s * 100 + i * 10, 10); _ = try m.put(f, off, r); off += Int64(r.count) }
    check(try m.pieces(out, undated, tag: "LR-P1-BDAE", liveFrames: 100, boot: 1), 1, "second \(s): one piece")
  }
  check(file().ino, before.ino, "the state file appended to, never replaced")
  check((file().size - before.size) / 60 < 40, true, "a line a piece")
  let m2 = Mirror(dir)
  check(m2.files[f]!.cut, m.files[f]!.cut, "cut after a restart")
  check(m2.files[f]!.pieces, m.files[f]!.pieces, "pieces after a restart")
  check(try m2.pieces(out, undated, tag: "LR-P1-BDAE", liveFrames: 100, boot: 1), 0, "nothing made again")
  for i in 0..<10 { let r = a(6000 + i * 10, 10); _ = try m2.put(f, off, r); off += Int64(r.count) }
  check(try m2.pieces(out, undated, tag: "LR-P1-BDAE", liveFrames: 100, boot: 1), 1, "the next second")
  check(names(out).count, 61, "61 pieces, none twice")
  check(names(out).last, "1060000@LR-P1-BDAE.ogg", "dated by the 'T' scanned again")
  m2.listed([f: off], open: f)  // the next whole save folds the lines in
  check(try String(contentsOfFile: state, encoding: .utf8).contains("\nC "), false, "folded")
  check(Mirror(dir).files[f]!.pieces.count, 61, "and read back")
}

// ogg
do {
  let o = fixture["ogg"] as! [String: Any]
  let ogg = Store.oggOpus(Array(repeating: hex(o["packetHex"] as! String), count: o["count"] as! Int))
  check(count(ogg, "OggS"), o["pages"] as! Int, "pages: head, tags, audio")
}

// the recorder's event log (DeviceLog.swift), the case of DeviceLogTest.kt and lr_sync.py --selftest: boot 7's TIME fell
// out of the log, boot 8's frames are dated by its TIME at frame 1000; LOG packets out of order, one sent twice
do {
  let T: Int64 = 1_700_000_000_000
  func r(_ boot: Int, _ t: Int, _ code: Int, _ x: Int = 0, _ a: Int64 = 0, _ b: Int64 = 0) -> [UInt8] {
    Store.le(UInt16(boot)) + Store.le(UInt32(t)) + [UInt8(code), UInt8(x)] + Store.le(UInt32(truncatingIfNeeded: a)) + Store.le(UInt32(truncatingIfNeeded: b))
  }
  func pkt(_ seq: Int, _ recs: [UInt8]...) -> [UInt8] { Store.le(UInt32(seq)) + recs.flatMap { $0 } }
  let packets = [pkt(5003, r(8, 400, 9, 0, 24, 400), r(8, 1000, 14, 0, T & 0xffff_ffff, T >> 32)),
                 pkt(5000, r(7, 123456, 22, 200, 2048, 7), r(8, 1500, 1 | 0x80, 205, 0x4, 0x1abcdef | 1 << 28)),
                 pkt(5002, r(8, 3200, 3 | 0x80, 1, -5)),
                 pkt(5003, r(8, 400, 9, 0, 24, 400)),
                 pkt(5005, r(8, 2000, 10, 0x13), r(8, 2100, 0x63, 1, 2, 3))]
  let recs = DeviceLog.records(packets)
  check(recs.map(\.seq), Array(5000...5006), "records by seq")
  check(recs[4], DeviceLog.Rec(seq: 5004, boot: 8, t: 1000, code: 14, x: 0, a: T & 0xffff_ffff, b: T >> 32), "TIME record")
  check(recs[2], DeviceLog.Rec(seq: 5002, boot: 8, t: 3200, code: 0x83, x: 1, a: 0xffff_fffb, b: 0), "u32 fields stay unsigned")
  check(recs[1].b, 0x1abcdef | 1 << 28, "b")
  // boot 7 undated; boot 8's uptime records at its frame 0 (T - 10 s); frames 10 ms each from the TIME at 1000
  check(DeviceLog.dates(recs, known: [:]), [nil, T - 10_000, T - 10_000, T - 6_000, T, T + 10_000, T + 11_000], "dates")
  // a later read of the same boot, its TIME known from the read before
  let later = DeviceLog.records([pkt(5007, r(8, 61_000, 22, 190))])
  check(DeviceLog.dates(later, known: [8: (1000, T)]), [T + 600_000], "dated by an earlier read's TIME")
  check(DeviceLog.dates(later, known: [7: (1000, T)]), [nil], "another boot's TIME: no")
  check(DeviceLog.cursor(recs, next: 5007), 5007, "all there")
  check(DeviceLog.cursor(recs.filter { $0.seq != 5002 }, next: 5007), 5002, "a notify lost: read again from it")
  check(DeviceLog.cursor([], next: 5007), 5007, "nothing new")
}

// why an upload failed (DeviceLog.why): the iPhone's "bad URL" of 10-06 as CFNetwork reports one, and a server address
// that is no URL; the host and the codes, never the token or the query
do {
  let path = "satisfied (Path is satisfied), interface: en0[802.11], ipv4, dns, proxy, uses wifi"
  let under = NSError(domain: "kCFErrorDomainCFNetwork", code: -1000, userInfo: ["_NSURLErrorNWPathKey": path])
  let bad = NSError(domain: "NSURLErrorDomain", code: -1000, userInfo: [
    NSLocalizedDescriptionKey: "bad URL", NSUnderlyingErrorKey: under, "_kCFStreamErrorDomainKey": 1, "_kCFStreamErrorCodeKey": 22,
    "NSErrorFailingURLStringKey": "https://live.example.com/api/chunks?device=LR%2DP1%2DBDAE&start=1791246194000&token=secret"])
  check(DeviceLog.why(bad, server: "https://live.example.com"),
        "bad URL（live.example.com NSURLErrorDomain -1000，底层 kCFErrorDomainCFNetwork -1000，流 1/22，网络 \(path)）", "CFNetwork's bad URL")
  let own = NSError(domain: "NSURLErrorDomain", code: -1000, userInfo: [NSLocalizedDescriptionKey: "x"])
  check(DeviceLog.why(own, server: "https://live.example.com \n"), "x（\"https://live.example.com \\n\" NSURLErrorDomain -1000）",
        "an address with a space and a newline, as typed")
  check(DeviceLog.why(own, server: ""), "x（\"\" NSURLErrorDomain -1000）", "no address")
}

// the queue kept while sends fail loses its oldest files first, never the newest (DeviceLogTest.trim's case); a
// MetricKit crash as the crashed thread's first frames, binary+offset
do {
  let d = tmp()
  let q = (1...4).map { i -> URL in let u = d.appendingPathComponent("devlog-\(i).send"); try! Data(count: 400).write(to: u); return u }
  check(DeviceLog.trim(q, cap: 1600), 0, "under the cap: nothing goes")
  check(DeviceLog.trim(q, cap: 1000), 800, "the two oldest go")
  check(q.map { FileManager.default.fileExists(atPath: $0.path) }, [false, false, true, true], "oldest first")
  check(DeviceLog.trim(Array(q.dropFirst(2)), cap: 0), 400, "the newest stays, whatever the cap")
  let tree = """
    {"callStackPerThread": true, "callStacks": [
      {"threadAttributed": false, "callStackRootFrames": [{"binaryName": "libsystem_kernel.dylib", "offsetIntoBinaryTextSegment": 1}]},
      {"threadAttributed": true, "callStackRootFrames": [{"binaryName": "libswiftCore.dylib", "offsetIntoBinaryTextSegment": 4660, "subFrames": [
        {"binaryName": "Runner", "offsetIntoBinaryTextSegment": 74565, "subFrames": [{"binaryName": "Runner", "offsetIntoBinaryTextSegment": 9}]}]}]}]}
    """
  check(DeviceLog.frames(Data(tree.utf8)), ["libswiftCore.dylib+4660", "Runner+74565", "Runner+9"], "the crashed thread's frames")
  check(DeviceLog.frames(Data(tree.utf8), max: 2), ["libswiftCore.dylib+4660", "Runner+74565"], "at most n")
  check(DeviceLog.frames(Data("{}".utf8)), [], "no tree")
}

// listening on the phone (Listen.swift), lr_listen.py's selftest with a stand-in codec (a frame's "Opus" is its index:
// the decoder gives back those 160 samples exactly). 3 s: hum (50 Hz at -12 dBFS + 150 Hz at -24 dBFS), from 1.2 s
// 50 ms of nothing from the mic, from 2.3 s 20 ms clipped. Frames 1000.. in 'A' records of 10, a 'T' (frame 1030 was
// 10:00:00.300) after the third, sent in 20 B pieces; listening begins inside the second record (the first bytes it
// gets are mid-record); of frames 1240..1249 only the first piece goes (a notify that failed), from 1200 a new file.
func lsample(_ i: Int) -> Int16 {
  if 19200 <= i && i < 20000 { return 0 }
  if 36800 <= i && i < 37120 { return i % 64 < 32 ? Int16.max : -Int16.max }
  let w = 2 * Double.pi * Double(i) / 16000
  return Int16((0.25 * 32767 * sin(50 * w) + 0.0625 * 32767 * sin(150 * w)).rounded())
}
let lpcm = (0..<(3 * Listener.rate)).map(lsample)
func lframe(_ k: Int) -> [Int16] { Array(lpcm[(k * 160)..<((k + 1) * 160)]) }
func lrec(_ first: Int, pad: Int? = nil) -> [UInt8] {  // frames of 2..8 B (as Opus's vary), or 2 + pad
  var r: [UInt8] = [0x41, 10] + Store.le(UInt32(first))
  for k in first..<(first + 10) { r += [UInt8(2 + (pad ?? k % 7))] + Store.le(UInt16(k - 1000)) + [UInt8](repeating: 0xAA, count: pad ?? k % 7) }
  return r
}
func ldecode(_ d: Data) -> [Int16] { lframe(Int(Store.le([UInt8](d), 0, 2))) }
let lepoch: Int64 = 1_791_000_000_000  // a whole second
do {
  var recs: [(first: Int, bytes: [UInt8])] = (0..<30).map { (1000 + $0 * 10, lrec(1000 + $0 * 10)) }
  recs.insert((1030, [0x54] + Store.le(UInt32(1030)) + Store.le(UInt64(lepoch + 300))), at: 3)
  var sent: [(p: [UInt8], now: Int64)] = [], f: UInt32 = 7, off = 0
  for r in recs {
    if r.first == 1200 && r.bytes[0] == 0x41 { f = 8; off = 0 }
    let now: Int64 = lepoch + Int64(r.first - 1000 + 10) * 10 + 20  // as a record arrives: 20 ms after its last frame
    for i in stride(from: 0, to: r.first == 1240 ? 1 : r.bytes.count, by: 20) {
      let head: [UInt8] = Store.le(f) + Store.le(UInt32(off + i))
      sent.append((head + r.bytes[i..<min(i + 20, r.bytes.count)], now))
    }
    off += r.bytes.count
  }
  let begin = sent.firstIndex { Store.le($0.p, 4, 4) > UInt64(lrec(1000).count) }! + 1  // a piece inside record 1010
  var played: [Int16] = [], lines: [[String: Any]] = []
  let l = Listener(decode: ldecode, play: { played += $0; return 0.1 }, say: { lines.append($0) })  // 0.1 s queued ahead of each frame
  for s in sent[begin...] { l.feed(s.p, now: s.now) }
  l.flush()
  check(played, (23..<240).flatMap(lframe) + (250..<300).flatMap(lframe), "played from record 1020 on (its first 30 ms warm the decoder), but for the lost record")
  check(lines.map { $0["t"] as! Int64 }, [lepoch, lepoch + 1000, lepoch + 2000], "a line a second on the wall clock")
  let num = { (k: String) in lines.map { l in (l[k] as? Double) ?? (l[k] as? Int).map(Double.init) ?? Double(l[k] as! Int64) } }
  check(abs(num("hum")[0] + 14.8) < 0.3 && abs(num("rms")[0] - num("hum")[0]) < 0.2, true, "hum: 50+150 Hz at -14.8 dBFS RMS, \(num("hum"))")
  check(num("zero"), [0, 50, 0], "50 ms of nothing from the mic")
  check(num("full"), [0, 0, 320], "20 ms clipped")
  check(num("lost"), [0, 0, 100], "the record lost on the link")
  // 130..220 ms over a record's frames; after the gap, record 1250 waits for 1260 (two in a row say where records
  // begin): its frames 100 ms later
  check(num("delay"), [175, 175, 186], "delay")
  check(num("queued"), [100, 100, 100], "the queue's part")

  // a record type this app does not know (in a firmware after it): its bytes are dropped, listening goes on after it
  // (once more is waiting than a record can hold: 64 B frames here, 4 KB/s from a recorder)
  var b: [UInt8] = lrec(1000) + lrec(1010) + [0x4D] + [UInt8](repeating: 1, count: 100)
  for k in 2..<30 { b += lrec(1000 + k * 10, pad: 62) }
  played = []
  let u = Listener(decode: ldecode, play: { played += $0; return 0 }, say: { _ in })
  var at = 0
  while !b.isEmpty {
    let n = min(200, b.count), head: [UInt8] = Store.le(UInt32(9)) + Store.le(UInt32(at))
    u.feed(head + b.prefix(n), now: 0)
    b.removeFirst(n)
    at += n
  }
  check(played.prefix(17 * 160) == ArraySlice((3..<20).flatMap(lframe)), true, "before the unknown record")
  check(played.suffix(150 * 160) == ArraySlice((150..<300).flatMap(lframe)), true, "after it, \(played.count / 160) frames played")

  // the output's queue: silence until 0.15 s are in, the oldest go past 0.25 s, silence again once it ran dry
  let j = Jitter(), out = UnsafeMutablePointer<Float>.allocate(capacity: 4000)
  check(j.put(Array(repeating: 16384, count: 2000)), 0, "first in: heard at once (once playing)")
  j.take(out, 100)
  check(out[0], 0, "not 0.15 s in yet: silence")
  check(j.put(Array(repeating: 8192, count: 400)), 0.125, "queued ahead of it")
  j.take(out, 100)
  check(out[0], 0.5, "0.15 s in: playing")
  check(j.put(Array(repeating: 1, count: 2000)), Double(Jitter.max - 2000) / 16000, "past 0.25 s the oldest go")
  j.take(out, 4000)
  check([out[1599], out[1600], out[2000], out[3999]], [0.5, 0.25, Float(1) / 32768, Float(1) / 32768], "the oldest 300 went: 1600 + 400 + 2000 left")
  _ = j.put([7])
  j.take(out, 2)
  check([out[0], out[1]], [Float(7) / 32768, 0], "the last sample, then it ran dry")
  _ = j.put([7])
  j.take(out, 1)
  check(out[0], 0, "ran dry: waits for 0.15 s again")
  out.deallocate()
}

// heard louder (Louder): 12 dB up a frame later, held under -1 dBFS where it is loud, full scale left as it is
do {
  let sine = { (db: Double, k: Int) in (0..<160).map { i in Int16((sin(2 * .pi * 440 * Double(k * 160 + i) / 16000) * 32767 * pow(10, db / 20)).rounded()) } }
  let rms = { (x: [Int16]) in 10 * log10(x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count) / (32768.0 * 32768)) }
  let peak = { (x: [Int16]) in x.map { abs(Int($0)) }.max() ?? 0 }
  let run = { (frames: [[Int16]]) -> [Int16] in let l = Louder(); return (frames + [[]]).flatMap(l.put) }
  let quiet = (0..<100).map { sine(-40, $0) }
  let y = run(quiet)
  check(y.count, 100 * 160, "every frame out, a frame later")
  check(abs(rms(Array(y[160...])) - rms(Array(quiet.dropFirst().joined())) - 12) < 0.05, true, "-40 dBFS: 12 dB up (the first frame ramps up)")
  var shout = quiet
  shout[50] = sine(-3, 50)  // a shout in it: held under -1 dBFS, the rest 12 dB up
  let z = run(shout)
  check(Double(peak(z)) <= Louder.peak + 1, true, "under -1 dBFS: \(peak(z))")
  check(abs(rms(Array(z[(60 * 160)...])) - rms(Array(shout[60...].joined())) - 12) < 0.05, true, "after it: 12 dB up again")
  let full = (0..<20).map { sine(0, $0) }
  check(run(full) == Array(full.joined()), true, "full scale: as it came, not clipped further")
  check(run([[], [5, -5], []]), [20, -20], "short and empty frames: 12 dB up")
  let off = Louder(db: 0)
  check(off.put([100]) + off.put([]), [100], "0 dB: as it came")
}

#if canImport(AVFoundation)
// the decoder (Listen.swift's OpusDecoder, iOS's AudioToolbox; on a Mac the same): 1 kHz at -15 dBFS RMS in 10 ms
// Opus frames from AudioToolbox's encoder (SILK: it filters out the hum above), decoded a frame at a time, at the level
// it went in. Frames from the recorder itself (libopus, CELT) were checked by hand against libopus (PR).
do {
  var d = AudioStreamBasicDescription(mSampleRate: 16000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 160,
                                      mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
  let opus = AVAudioFormat(streamDescription: &d)!, f32 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
  let enc = AVAudioConverter(from: f32, to: opus)!
  enc.bitRate = 32000
  let b = AVAudioPCMBuffer(pcmFormat: f32, frameCapacity: 16000)!
  b.frameLength = 16000
  for i in 0..<16000 { b.floatChannelData![0][i] = 0.25 * sin(2 * .pi * 1000 * Float(i) / 16000) }
  var given = false, frames: [Data] = []
  while true {
    let o = AVAudioCompressedBuffer(format: opus, packetCapacity: 16, maximumPacketSize: 1500)
    let st = enc.convert(to: o, error: nil) { _, s in if given { s.pointee = .endOfStream; return nil }; given = true; s.pointee = .haveData; return b }
    for i in 0..<Int(o.packetCount) { let p = o.packetDescriptions![i]; frames.append(Data(bytes: o.data + Int(p.mStartOffset), count: Int(p.mDataByteSize))) }
    if st != .haveData { break }
  }
  let dec = try! OpusDecoder()
  let pcm = frames.map(dec.decode)
  check(pcm.dropFirst().allSatisfy { $0.count == 160 }, true, "160 samples a frame, \(Set(pcm.map(\.count)))")
  let s = Listener.stats(pcm.flatMap { $0 }, z: 0)
  check(abs(s.rms + 15) < 1, true, "decoded at the level it went in: \(s)")
}
#endif

#if canImport(ObjectiveC)
// the BLE session's loop (Ble.swift) on a thread that lives for hours: LIVE bytes into the mirror, then pieces().
// Foundation autoreleases what Mirror reads (FileHandle.readToEnd), so without a pool per pass the thread keeps all of
// it: 3.4 GB on the iPhone 10-06. Only on a Mac: Linux has no autorelease pools (CI runs the rest there).
do {
  func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) } }
    return Double(info.phys_footprint) / 1_048_576
  }
  func growth(pool: Bool) -> Double {
    let dir = tmp(), out = tmp(), m = Mirror(dir)
    let f: Int64 = 1 << 16 | 1
    var off = Int64(t(0, 1_000_000).count), frame = 0, mb = 0.0
    _ = try! m.put(f, 0, t(0, 1_000_000))
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
      let before = footprintMB()
      for i in 0..<3000 {  // 5 min of audio in 100 ms records of 40-byte frames, 20 s pieces (the background slice)
        let pass = {
          let rec = Data([0x41, 10] + Store.le(UInt32(frame)) + (0..<10).flatMap { _ in [40] + [UInt8](repeating: 0x55, count: 40) })
          _ = try! m.put(f, off, rec); off += Int64(rec.count); frame += 10
          _ = try! m.pieces(out, out, tag: "LR-P1-BDAE", liveFrames: 2000, boot: 1)
          if i % 200 == 0 { clear(out) }  // uploaded
        }
        if pool { autoreleasepool(invoking: pass) } else { pass() }
      }
      mb = footprintMB() - before
      done.signal()
    }
    done.wait()
    return mb
  }
  let with = growth(pool: true), without = growth(pool: false)  // this order: a finished thread drains its pool
  print(String(format: "session loop, 5 min of audio: %.0f MB kept without a pool per pass, %.1f MB with", without, with))
  check(with < 10, true, "a pool per pass keeps the session's memory flat")
  check(without > 5 * max(with, 2), true, "without one it grows (else this check proves nothing)")
}
#endif

// a firmware update: only the recorder's own model, only the bytes the server listed, only with the link down
do {
  let id = UUID().uuidString, sha = String(repeating: "ab", count: 32)
  func no(want: String? = "LR-P3", model: String? = "LR-P3", id: String? = id, linked: Bool = false, sha256: String = sha,
          running: String? = "20261009.183242-1749146", battery: Int? = nil, mv: Int? = nil, charge: String? = nil,
          allowLowBattery: Bool = false) -> String? {
    Dfu.refusal(want: want, model: model, id: id, linked: linked, sha256: sha256, expected: sha,
                version: "20261011.164128-098861b", running: running,
                battery: battery, mv: mv, charge: charge, allowLowBattery: allowLowBattery)?["code"] as? String
  }
  check(no(), nil, "the recorder's model, the listed bytes: go")
  check(no(want: "LR-X1"), "model", "another model's package")
  check(no(want: nil), "model", "a package without a model")
  check(no(sha256: String(repeating: "ab", count: 31) + "ac"), "sha256", "bytes other than the listed ones")
  check(no(model: nil), "noModel", "a recorder never read")
  check(no(id: nil), "noModel", "no recorder bound")
  check(no(id: "LR-P3-116C"), "noModel", "a name where the identifier goes")
  check(no(linked: true), "linked", "the link still up")
  check(no(running: "20261011.164128-098861b"), "same", "the version the recorder runs already")
  check(no(running: nil), nil, "a revision never read: go")
  check(no(battery: 19, mv: 3700, charge: "battery"), "lowBattery", "<20% on battery refused")
  check(no(battery: 20, mv: 3649, charge: "battery"), "lowBattery", "<3.65 V on battery refused")
  check(no(battery: 19, mv: 3649, charge: "battery"), "lowBattery", "both below floor on battery refused")
  check(no(battery: nil, mv: 3649, charge: "battery"), "lowBattery", "voltage-only <3.65 V refused")
  check(no(battery: 19, mv: nil, charge: nil), "lowBattery", "<20% with unknown charge refused")
  check(no(battery: 20, mv: 3650, charge: "battery"), nil, "exact 20% and 3.65 V on battery allowed")
  check(no(battery: 20, mv: nil, charge: "battery"), nil, "20% without mv on battery allowed")
  check(no(battery: nil, mv: 3650, charge: "battery"), nil, "3.65 V without pct on battery allowed")
  check(no(battery: 5, mv: 3400, charge: "charging"), nil, "charging bypasses low-battery floor")
  check(no(battery: 5, mv: 3400, charge: "full"), nil, "full on charger bypasses low-battery floor")
  check(no(battery: 0, mv: 1400, charge: "usb_idle"), nil, "usb_idle bypasses low-battery floor")
  check(no(battery: nil, mv: 600, charge: "usb_idle"), nil, "usb_idle with nil battery bypasses low-battery floor")
  check(no(want: "LR-X1", battery: 0, mv: 1400, charge: "usb_idle"), "model", "usb_idle never bypasses model mismatch")
  check(no(running: "20261011.164128-098861b", battery: 0, mv: 1400, charge: "usb_idle"), "same", "usb_idle never bypasses same version")
  check(no(sha256: String(repeating: "ab", count: 31) + "ac", battery: 0, mv: 1400, charge: "usb_idle"), "sha256", "usb_idle never bypasses sha256")
  check(no(linked: true, battery: 0, mv: 1400, charge: "usb_idle"), "linked", "usb_idle never bypasses linked")
  check(no(model: nil, battery: 0, mv: 1400, charge: "usb_idle"), "noModel", "usb_idle never bypasses noModel")
  let low = Dfu.refusal(want: "LR-P3", model: "LR-P3", id: id, linked: false, sha256: sha, expected: sha,
                        version: "20261011.164128-098861b", running: "20261009.183242-1749146", battery: 15, mv: 3610, charge: "battery")
  check(low?["code"] as? String, "lowBattery", "lowBattery code")
  check(low?["battery"] as? Int, 15, "lowBattery carries battery")
  check(low?["mv"] as? Int, 3610, "lowBattery carries mv")
  check(low?["min"] as? Int, 20, "lowBattery carries min pct")
  check(low?["minMv"] as? Int, 3650, "lowBattery carries min mv")
  check(no(battery: 19, mv: 3700, charge: "battery", allowLowBattery: true), nil, "explicit allowLowBattery bypasses <20%")
  check(no(battery: 20, mv: 3649, charge: "battery", allowLowBattery: true), nil, "explicit allowLowBattery bypasses <3.65 V")
  check(no(battery: 0, mv: 1300, charge: "battery", allowLowBattery: true), nil, "explicit allowLowBattery rescues bad ADC reading")
  check(no(want: "LR-X1", battery: 5, mv: 3400, charge: "battery", allowLowBattery: true), "model", "allowLowBattery never bypasses model mismatch")
  check(no(running: "20261011.164128-098861b", battery: 5, mv: 3400, charge: "battery", allowLowBattery: true), "same", "allowLowBattery never bypasses same version")
  check(no(sha256: String(repeating: "ab", count: 31) + "ac", battery: 5, mv: 3400, charge: "battery", allowLowBattery: true), "sha256", "allowLowBattery never bypasses sha256")
  check(no(linked: true, battery: 5, mv: 3400, charge: "battery", allowLowBattery: true), "linked", "allowLowBattery never bypasses linked")
  Dfu.busy = true
  check(no(), "updating", "an update under way")
  check(no(battery: 5, mv: 3400, charge: "battery", allowLowBattery: true), "updating", "allowLowBattery never bypasses busy")
  check(no(battery: 0, mv: 1400, charge: "usb_idle"), "updating", "usb_idle never bypasses busy")
  Dfu.busy = false
}

// what an update leaves in the device log (DfuLog, DfuLogTest.kt's case): its steps with the fields the server's
// upgrades() reads, a line every 25 %, the stage a failure got to, and the revision the recorder came back on
do {
  var got: [(text: String, level: String?, f: [String: Any])] = []
  let out: DfuLog.Out = { d, t, l, f in check(d, "LR-P3-116C", "filed under the recorder"); got.append((t, l, f)) }
  let old = "20261006.120000-1751f88", new = "20261007.023223-c95516b", sha = "858b5aaa" + String(repeating: "0", count: 56)
  let ok = DfuLog(device: "LR-P3-116C", from: old, to: new, bytes: 343133, sha256: sha, battery: 83, out: out)
  ok.t0 = Date(timeIntervalSinceNow: -8.5)
  ok.reached("boot")
  ok.t0 = Date(timeIntervalSinceNow: -21)
  ok.reached("send")
  for p in [0, 10, 24, 25, 26, 49, 51, 76, 99, 100] { ok.progress(p, kbps: 1.94) }
  ok.t0 = Date(timeIntervalSinceNow: -192.4)
  ok.done()
  ok.ended = Date(timeIntervalSinceNow: -28.2)
  ok.back(new)
  check(got.map { $0.f["step"] as! String }, ["start", "boot", "send", "progress", "progress", "progress", "done", "back"], "steps")
  check(got.map(\.text), ["开始升级 \(old) → \(new)，335 KB，sha 858b5aaa，电量 83%", "进入升级模式，开始后 8 秒", "开始传输，开始后 21 秒",
                          "传输 25%，平均 1.9 KB/s", "传输 51%，平均 1.9 KB/s", "传输 76%，平均 1.9 KB/s", "升级完成，用时 3 分 12 秒",
                          "升级后连回，用时 28 秒，固件 \(new)（目标版本）"], "texts")
  check(got.map(\.level), Array(repeating: nil, count: 8), "no warnings")
  let start = got[0].f
  check([start["from"], start["to"], start["sha"]].map { $0 as? String }, [old, new, "858b5aaa"], "start: from, to, sha")
  check([start["bytes"], start["battery"], start["ms"]].map { $0 as? Int }, [343133, 83, 0], "start: bytes, battery")
  check([got[3].f["pct"] as? Int, got[4].f["pct"] as? Int], [25, 51], "progress: pct")
  check(got[3].f["kbps"] as? Double, 1.9, "progress: KB/s")
  check((got[6].f["ms"] as! Int) / 100, 1924, "done: ms since the start")
  check((got[7].f["ms"] as! Int) / 100, 282, "back: ms since the end")
  check(got[7].f["ok"] as? Bool, true, "back: on the revision it was sent")

  got = []
  let bad = DfuLog(device: "LR-P3-116C", from: new, to: old, bytes: 343133, sha256: sha, battery: nil, out: out)
  bad.reached("boot")
  bad.reached("send")
  bad.progress(40, kbps: 2)
  bad.fail(202, "Device disconnected")
  bad.back(new)
  check(got[0].text, "开始升级 \(new) → \(old)，335 KB，sha 858b5aaa，电量 未知", "no battery read")
  check(got[0].f["battery"] is NSNull, true, "no battery: null")
  check(got[4].text, "升级失败（传输到 40%）：Device disconnected（错误 202）", "fail: where and why")
  check(got[4].level, "error", "fail: an error")
  check([got[4].f["stage"] as? String, got[4].f["error"] as? String], ["send", "Device disconnected"], "fail: stage, error")
  check([got[4].f["pct"] as? Int, got[4].f["code"] as? Int], [40, 202], "fail: pct, code")
  check(got[5].text, "升级失败后连回，用时 0 秒，固件 \(new)，不是目标版本", "back after a failure: the old revision")
  check([got[5].level, got[5].f["ok"] as? Bool == false ? "not ok" : nil], [nil, "not ok"], "back after a failure: expected")

  got = []
  DfuLog(device: "LR-P3-116C", from: nil, to: new, bytes: 0, sha256: sha, battery: 50, out: out).fail(nil, "连不上录音设备")
  check(got[1].text, "升级失败（进入升级模式前）：连不上录音设备", "fail before the bootloader, the app's own reason")
  check([got[0].f["from"] is NSNull, got[1].f["code"] is NSNull], [true, true], "no revision read, no library code: null")
  let done = DfuLog(device: "LR-P3-116C", from: old, to: new, bytes: 0, sha256: sha, battery: 50, out: out)
  done.done()
  done.back(old)
  check([got.last!.text, got.last!.level], ["升级后连回，用时 0 秒，固件 \(old)，不是目标版本", "warn"], "done, yet back on the old revision")

  got = []
  _ = DfuLog(device: "LR-P3-116C", from: old, to: new, bytes: 343133, sha256: sha, battery: 2, allowLowBattery: true, out: out)
  check(got[0].text, "开始升级 \(old) → \(new)，335 KB，sha 858b5aaa，电量 2%（强制忽略低电限制）", "allowLowBattery start log text")
  check(got[0].f["allow_low_battery"] as? Bool, true, "allowLowBattery start log field")

  // through the real queue: the fields sit in the event's data beside kind and text
  let dir = tmp()
  let originalSuite = "storecheck-\(UUID().uuidString)"
  let original = UserDefaults(suiteName: originalSuite)!
  defer { original.removePersistentDomain(forName: originalSuite) }
  DeviceLog.start(dir: dir, prefs: original)
  _ = DfuLog(device: "LR-P3-116C", from: old, to: new, bytes: 343133, sha256: sha, battery: 83)
  let line = try! String(contentsOf: dir.appendingPathComponent("devlog.jsonl"), encoding: .utf8)
  let e = try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any], data = e["data"] as! [String: Any]
  check([e["device"], data["kind"], data["step"], data["to"]].map { $0 as? String }, ["LR-P3-116C", "dfu", "start", new], "queued event")

  // the capture event (Slicer.swift logCapture): once per values, not per recording; the last ones in prefs, so a
  // relaunch with the same values adds none
  let capture = { (g: Double) in DeviceLog.appChanged("phone", "capture", "采集", fields: ["capture_gain_db": g, "input_gain": Float(0.501)]) }
  capture(6); capture(6)
  capture(0); capture(0)
  let kinds = try! String(contentsOf: dir.appendingPathComponent("devlog.jsonl"), encoding: .utf8).split(separator: "\n").map {
    ((try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any])["data"] as! [String: Any])["capture_gain_db"] as? Double
  }
  check(kinds, [nil, 6, 0], "capture: logged when a value changed")
  let other = tmp(), otherSuite = "storecheck-\(UUID().uuidString)"
  let active = UserDefaults(suiteName: otherSuite)!
  defer { active.removePersistentDomain(forName: otherSuite) }
  DeviceLog.start(dir: other, prefs: active)
  DeviceLog.app("old", "ended", "old", owner: original)
  DeviceLog.took("old", [], next: 13, owner: original)
  check(active.integer(forKey: "logNext:old"), 0, "late BLE replies do not advance another account's cursor")
  check(FileManager.default.fileExists(atPath: other.appendingPathComponent("devlog.jsonl").path), false, "stale log rejected")
  DeviceLog.app("new", "started", "new", owner: active)
  check(FileManager.default.fileExists(atPath: other.appendingPathComponent("devlog.jsonl").path), true, "new account log")
  let suite = "storecheck-\(UUID().uuidString)"
  check(DeviceLog.changed(UserDefaults(suiteName: suite)!, "logLast:capture:phone", "a"), true, "first value")
  check(DeviceLog.changed(UserDefaults(suiteName: suite)!, "logLast:capture:phone", "a"), false, "same value after a relaunch")
  check(DeviceLog.changed(UserDefaults(suiteName: suite)!, "logLast:capture:phone", "b"), true, "a new value")
  UserDefaults.standard.removePersistentDomain(forName: suite)

  // the debug interface's /events (SU-710): only while it is open, numbered, from a number on; closed, none kept
  DeviceLog.app("phone", "before", "开之前")
  DeviceLog.tap = true
  DeviceLog.app("phone", "debug_call", "调试接口：agent GET /state → 200", fields: ["caller": "agent", "status": 200])
  DeviceLog.app("D3200-0A0B", "bean_wifi_stall", "停了")
  var t = DeviceLog.tapped(after: 0)
  check(t.events.map { ($0["data"] as! [String: Any])["kind"] as! String }, ["debug_call", "bean_wifi_stall"], "tapped while open")
  check(t.events.map { $0["n"] as! Int }, [1, 2], "numbered"); check(t.next, 2, "next")
  check((t.events[0]["data"] as! [String: Any])["caller"] as? String, "agent", "the call's fields in the device log")
  check(DeviceLog.tapped(after: 1).events.count, 1, "from a number on")
  DeviceLog.tap = false
  DeviceLog.app("phone", "after", "关之后")
  t = DeviceLog.tapped(after: 0)
  check(t.events.isEmpty, true, "closed: none kept")
}

// ACK (StoreTest.kt BleStatusTest.ack's case): only to a board that says it takes one; the file and how much of it the
// mirror has
do {
  let old = [UInt8](repeating: 0, count: 48)  // older firmware: no features byte
  check([old, old + [0], old + [1], old + [3, 9]].map(Store.acks), [false, false, true, true], "acks")
  check(Store.ack(0x0003_0002, 0x54_3210), [8, 0x02, 0x00, 0x03, 0x00, 0x10, 0x32, 0x54, 0x00], "ack")
  check(Store.ack(0xFFFF_FFFF, 0xFFFF_FFFF), [8] + [UInt8](repeating: 0xFF, count: 8), "ack at the top")
}

// the board's mic gain in TIME (firmware #358 byte 53): none in 53 bytes, int8 half dB in 54
do {
  let old = [UInt8](repeating: 0, count: 53)
  check(Store.micGainDb(old), nil, "53 bytes: older firmware")
  check([0, 12, 0xF4, 40, 0xD8].map { Store.micGainDb(old + [$0]) }, [0, 6, -6, 20, -20], "54 bytes")
}

// TIME charge state (byte 47: 0..3) and optional battery voltage (bytes 55-56 avg_mv, 57-58 raw_mv, uint16 LE)
do {
  check(Store.charge([UInt8](repeating: 0, count: 47)), nil, "47 bytes: older firmware")
  func withCharge(_ v: UInt8) -> [UInt8] { var b = [UInt8](repeating: 0, count: 55); b[47] = v; return b }
  check([0, 1, 2, 3, 4, 7].map { Store.charge(withCharge(UInt8($0))) },
        ["battery", "charging", "full", "usb_idle", nil, nil], "byte 47 charge states 0..3 and unknown")
  let legacy55 = [UInt8](repeating: 0, count: 55)
  check(Store.batteryMv(legacy55), nil, "55 bytes: no avg_mv")
  check(Store.rawBatteryMv(legacy55), nil, "55 bytes: no raw_mv")
  check(Store.batteryMv(legacy55 + [0xec]), nil, "56 bytes: truncated avg_mv")
  check(Store.batteryMv(legacy55 + Store.le(UInt16(0))), nil, "avg_mv == 0 treated as absent")
  let withAvg = legacy55 + Store.le(UInt16(1400))
  check(Store.batteryMv(withAvg), 1400, "57 bytes: avg_mv 1400 mV")
  check(Store.rawBatteryMv(withAvg), nil, "57 bytes: no raw_mv")
  let withBoth = legacy55 + Store.le(UInt16(3820)) + Store.le(UInt16(3845))
  check(Store.batteryMv(withBoth), 3820, "59 bytes: avg_mv 3820 mV")
  check(Store.rawBatteryMv(withBoth), 3845, "59 bytes: raw_mv 3845 mV")
  check(Store.rawBatteryMv(legacy55 + Store.le(UInt16(3820)) + Store.le(UInt16(0))), nil, "raw_mv == 0 treated as absent")
}

// the phone's capture gain (Capture.louder): x times the gain under the knee, never past full scale
do {
  let g = Float(pow(10, Capture.gainDb / 20))
  var x = (0..<2001).map { Float($0 - 1000) / 1000 * 3 }  // -3 .. 3 full scale
  let before = x
  x.withUnsafeMutableBufferPointer { Capture.louder($0) }
  for (a, y) in zip(before, x) where abs(a * g) <= Capture.knee { check(y, a * g, "under the knee: \(a)") }
  check(x.allSatisfy { abs($0) <= 1 }, true, "at most full scale")
  check(zip(before, x).allSatisfy { a, y in (y > 0) == (a > 0) || a == 0 }, true, "sign kept")
  check(zip(x, x.dropFirst()).allSatisfy { $0 <= $1 }, true, "monotonic")
  check(abs(20 * log10(Double(x[1000 + 100] / before[1000 + 100])) - 6) < 0.001, true, "+6 dB")  // 0.3 in, 0.6 out
  var loud: [Float] = [1e6, -1e6, .greatestFiniteMagnitude]
  loud.withUnsafeMutableBufferPointer { Capture.louder($0) }
  check(loud.map(abs).allSatisfy { $0 <= 1 }, true, "far past full scale")
  var odd: [Float] = [.nan, -.nan, .infinity, -.infinity]
  odd.withUnsafeMutableBufferPointer { Capture.louder($0) }
  check(odd, [0, 0, 1, -1], "no NaN into the encoder")
}

// a queued file's name (Store.piece): the gain it was recorded with, none in a name from an app before
do {
  let p = { (name: String) in Store.piece(URL(fileURLWithPath: "/q/\(name)")).map { "\($0.start) \($0.n ?? -1) \($0.device ?? "-") \($0.gainDb ?? -99)" } }
  check(p("1000_g6_16000.ogg"), "1000 16000 - 6.0", "microphone piece")
  check(p("1000_g6.ogg"), "1000 -1 - 6.0", "cut short by a kill")
  check(p("1000_g-1.5_160.ogg"), "1000 160 - -1.5", "another gain")
  check(p("1000_16000.ogg"), "1000 16000 - -99.0", "from an app before: no gain")
  check(p("1000.ogg"), "1000 -1 - -99.0", "cut short, from an app before")
  check(p("1000.aac"), "1000 -1 - -99.0", "AAC from an app before")
  check(p("1000@LR-P1-0A0B.ogg"), "1000 -1 LR-P1-0A0B -99.0", "a BLE recorder's")
  check(["1000_g6.part.ogg", "1000.part.ogg", "1000_gx_5.ogg", "1000_g6_5_6.ogg", "1000_5_g6.ogg", "1000_g6.wav", "x.ogg"].map { p($0) },
        Array(repeating: nil, count: 7), "not a piece")
}

// the pieces that go up as one request (Store.batch)
do {
  let b = { (names: [String]) in Store.batch(names.map { URL(fileURLWithPath: "/q/\($0)") }).count }
  let mic = (0..<40).map { "\(1000 + $0 * 1000)_g6_16000.ogg" }
  check(b([]), 0, "nothing waiting")
  check(b(Array(mic.prefix(1))), 1, "one piece")
  check(b(Array(mic.prefix(7))), 7, "a short backlog")
  check(b(mic), 30, "at most 30")
  check(b(["1000_g6_16000.ogg", "1999_g6_16000.ogg", "3000_g6_16000.ogg"]), 3, "starts rounded to a ms")
  check(b(["1000_g6_16000.ogg", "2300_g6_16000.ogg"]), 1, "a gap: the microphone restarted")
  check(b(["1000_g6_16000.ogg", "2000_g3_16000.ogg"]), 1, "another gain")
  check(b(["1000_g6_16000.ogg", "2000_16000.ogg"]), 1, "no gain said")
  check(b(["1000_g6_16000.ogg", "2000_g6.ogg"]), 1, "cut short by a kill: alone")
  check(b(["1000_g6.ogg", "2000_g6_16000.ogg"]), 1, "nothing joins one cut short")
  check(b(["1000_16000.aac", "2000_16000.aac"]), 1, "old AAC")
  check(b(["1000_16000.ogg", "2000_16000.aac"]), 1, "Ogg, then AAC")
  check(b(["1000_g6_320000.ogg", "21000_g6_320000.ogg"]), 1, "20 s pieces go alone")
  check(b(["1000_g6_16000.ogg", "2000@LR-P1-0A0B.ogg"]), 1, "another device")
  check(b(["1000@LR-P1-0A0B.ogg", "2000@LR-P1-0A0B.ogg", "3400@LR-P1-0A0B.ogg"]), 3, "a BLE recorder's: as before")
  check(b(["2000@LR-P1-0A0B.ogg", "1000@LR-P1-0A0B.ogg"]), 1, "older after newer")
}

// an upload's answer (UploadAnswer, live-record#328): only the server's own "not audio" drops the pieces
do {
  let a = { (code: Int, body: String?) in UploadAnswer.of(code, body.map { Data($0.utf8) }) }
  check(a(200, #"{"seconds":1.0}"#), .ok, "taken")
  check(a(400, #"{"detail":"could not decode"}"#), .badAudio, "not audio")
  check(a(400, "<html>400 Bad Request</html>"), .refused, "a proxy's 400: kept")
  check(a(400, nil), .refused, "a 400 without a body")
  check(a(400, #"{"detail":"something else"}"#), .refused, "another 400")
  check(a(422, #"{"detail":[{"msg":"field required"}]}"#), .refused, "422")
  check(a(404, nil), .refused, "404")
  check(a(413, nil), .refused, "413")
  check(a(401, #"{"detail":"could not decode"}"#), .auth, "401")
  check(a(403, nil), .forbidden, "403")
  for c in [0, 204, 302, 408, 429, 500, 502, 503] { check(a(c, nil), .retry, "\(c)") }
  // stopped by one: waits, then tries once more half an hour on; 0 (settings saved, a start): goes now
  let t: Int64 = 1_800_000_000_000
  check(UploadAnswer.waits(haltedAt: 0, now: t), false, "not stopped")
  check(UploadAnswer.waits(haltedAt: t, now: t + 2_000), true, "stopped")
  check(UploadAnswer.waits(haltedAt: t, now: t + UploadAnswer.haltMs - 1), true, "still within the half hour")
  check(UploadAnswer.waits(haltedAt: t, now: t + UploadAnswer.haltMs), false, "half an hour on: once more")
  check(UploadAnswer.waits(haltedAt: 0, now: t, beanWifi: true), true, "a bean's Wi-Fi fast transfer on: every upload waits")
}

// the live page open, from an upload's answer (its slice, as the server sends it): a minute from now, else none
do {
  func slice(_ json: String) -> [String: Any] {
    (try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any])["slice"] as! [String: Any]
  }
  check(Store.watchedUntil(slice(#"{"slice":{"foreground":1,"background":2,"screenOff":2,"watched":true}}"#), now: 5000), 65_000, "watched")
  check(Store.watchedUntil(slice(#"{"slice":{"foreground":1,"background":20,"screenOff":60,"watched":false}}"#), now: 5000), 0, "not watched")
  check(Store.watchedUntil(slice(#"{"slice":{"foreground":1,"background":20,"screenOff":60}}"#), now: 5000), 0, "a server before #187")
}

// The server's coverage (GET /api/coverage; the owner, 11-23: from the first bind on, whichever phone sent it): of a
// closed file of three 60 s pieces, those the server has are not written (the first dated 2 s apart by another phone,
// inside a longer span), and the file goes off the card once the rest is up; one that ends before the first bind is not written and the file
// stays on the card, after a restart too; no coverage: all written, as before; a file noMore() cut stays though the
// server has it all (#409); `wait`: nothing of a closed file cut; another recorder's coverage (a re-bind) judges
// nothing; what the server lacks some of is sent (#414's review: these were taken as had). StoreTest.coverage's case
do {
  let e: Int64 = 1_000_000_000
  let f: Int64 = 1 << 16, g: Int64 = 1 << 16 | 1
  let body = t(0, e) + (0..<72).reduce(Data()) { $0 + a($1 * 250, 250) }  // 18,000 frames: 180 s
  func closed(_ dir: URL, size: Int? = nil) throws -> Mirror {
    let m = Mirror(dir)
    _ = try m.put(f, 0, body)
    m.listed([f: Int64(size ?? body.count), g: 0], open: g)
    return m
  }
  let other = Coverage(device: "X", bind: e - 1000, spans: [(e - 8000, e + 66_000), (e + 116_000, e + 190_000)])
  do {
    let out = tmp(), m = try closed(tmp())
    check(try m.pieces(out, tmp(), tag: "X", liveFrames: 15, boot: 1, cover: other, wait: true), 0, "waits for the coverage")
    check(m.files[f]!.cut, 0, "nothing cut meanwhile")
    check(try m.pieces(out, tmp(), tag: "X", liveFrames: 15, boot: 1, cover: other), 1, "the minute the server lacks")
    check(names(out), ["\(e + 60_000)@X.ogg"], "")
    check([m.had, m.before], [120_000, 0], "")
    clear(out)
    check(m.done(out), [f], "the rest up: off the card")
  }
  do {
    let dir = tmp(), out = tmp(), m = try closed(dir)
    check(try m.pieces(out, tmp(), tag: "X", liveFrames: 15, boot: 1, cover: Coverage(device: "X", bind: e + 60_000, spans: [])), 2, "after the first bind")
    check(names(out), ["\(e + 60_000)@X.ogg", "\(e + 120_000)@X.ogg"], "")
    check(m.before, 60_000, "")
    clear(out)
    check(m.done(out), [], "not this account's minute: kept on the card")
    check(Mirror(dir).done(out), [], "after a restart too")
  }
  do {
    let out = tmp(), m = try closed(tmp())
    check(try m.pieces(out, tmp(), tag: "X", liveFrames: 15, boot: 1), 3, "no coverage: all of it")
    clear(out)
    check(m.done(out), [f], "")
  }
  do {
    let out = tmp(), m = try closed(tmp(), size: body.count + 32)
    check(m.noMore(f), Int64(body.count + 32), "cut")
    check(try m.pieces(out, tmp(), tag: "X", liveFrames: 15, boot: 1, cover: Coverage(device: "X", bind: 0, spans: [(e - 4000, e + 184_000)])), 0, "all had")
    check(m.done(out), [], "cut, not listed again: kept although the server has it")
  }
  do {
    let out = tmp(), m = try closed(tmp())
    check(try m.pieces(out, tmp(), tag: "B", liveFrames: 15, boot: 1, cover: Coverage(device: "A", bind: e + 200_000, spans: [(e - 4000, e + 184_000)])), 3,
          "recorder A's coverage, recorder B's file of the same minutes: all of it")
    check(m.done(out), [], "not off B's card before its pieces are up")
  }
  do {
    let out = tmp(), m = try closed(tmp())
    let some = Coverage(device: "X", bind: 0, spans: (0..<Int64(36)).map { (e + $0 * 5000, e + $0 * 5000 + 1100) })
    check(try m.pieces(out, tmp(), tag: "X", liveFrames: 15, boot: 1, cover: some), 3, "1.1 s of every 5 s had (22 %): all of it")
    check(m.done(out), [], "not off the card before its pieces are up")
  }
  func has(_ spans: [(Int64, Int64)], _ ms: Int64 = 60_000) -> Bool { Coverage(device: "X", bind: 0, spans: spans).has(e, e + ms) }
  check(has([]), false, "nothing of it had")
  check(has([(e - 5000, e + 28_500), (e + 31_500, e + 65_000)]), false, "3 s missing mid-way")
  check(has([(e + 3500, e + 56_500)]), false, "3.5 s missing at each end")
  check(has([(e + 3400, e + 3600)], 7000), false, "0.2 s of 7 s had (3 %)")
  check(has((0..<Int64(6)).map { (e + $0 * 10_000, e + $0 * 10_000 + 6100) }), false, "6.1 s of every 10 s had (61 %)")
  check(has((0..<Int64(12)).map { (e + $0 * 5000, e + $0 * 5000 + 1100) }), false, "1.1 s of every 5 s had (22 %)")
  check(has([(e + 2000, e + 62_000)]), false, "dated 2 s apart at a span's end: sent again")
  check(has([(e - 4000, e + 64_000)]), true, "inside a span, 4 s in from both ends: had")
  check(has([(e - 8000, e + 72_000)]), true, "dated 2 s apart inside a longer span: had")
}

// pieceSeconds: the microphone's sample count or the BLE piece's final Ogg granule (48 kHz), never a guess.
do {
  let dir = tmp()
  func write(_ name: String, _ bytes: [UInt8]) -> URL {
    let u = dir.appendingPathComponent(name)
    FileManager.default.createFile(atPath: u.path, contents: Data(bytes))
    return u
  }
  func page(granule: UInt64, eos: Bool = true, payload: [UInt8] = [0xAB, 0xCD], version: UInt8 = 0, lacing: [UInt8]? = nil) -> [UInt8] {
    var p = Array("OggS".utf8)
    p += [version, eos ? 0x04 : 0]
    p += Store.le(granule)
    p += [0, 0, 0, 0]  // serial
    p += [0, 0, 0, 0]  // sequence
    p += [0, 0, 0, 0]  // crc
    let segs = lacing ?? [UInt8(payload.count)]
    p.append(UInt8(segs.count))
    p += segs
    p += payload
    return p
  }
  let mic = write("1800000000000_g6_32000.ogg", [])
  check(Store.pieceSeconds(mic), 2.0, "mic piece: n / 16000")
  let ble = write("1800000000000@LR-P1-0001.ogg", page(granule: 96_000))
  check(Store.pieceSeconds(ble), 2.0, "ble piece: last Ogg granule / 48000")
  check(Store.pieceSeconds(write("1800000000001@LR-P1-0001.ogg", page(granule: 96_000, eos: false))), nil,
        "a page without EOS is not the final page")
  check(Store.pieceSeconds(write("1800000000002@LR-P1-0001.ogg", page(granule: 96_000, version: 1))), nil,
        "Ogg version must be 0")
  check(Store.pieceSeconds(write("1800000000003@LR-P1-0001.ogg", page(granule: 96_000, lacing: [1]))), nil,
        "lacing values must add up to the exact end of the file")
  check(Store.pieceSeconds(write("1800000000004@LR-P1-0001.ogg", page(granule: 3601 * 48_000))), nil,
        "duration over one hour is rejected")
  check(Store.pieceSeconds(write("1800000000005@LR-P1-0001.ogg", page(granule: UInt64.max))), nil,
        "negative granule is rejected")
  var corrupt = page(granule: 96_000)
  corrupt[0] = 0x58
  check(Store.pieceSeconds(write("1800000000006@LR-P1-0001.ogg", corrupt)), nil, "unreadable Ogg is not a duration")
  check(Store.pieceSeconds(write("1800000000007.aac", [])), nil, "legacy AAC without n")
}

// MicResumeRetry: bounded foreground backoff [0.5, 1.5, 3.0], dedup, and cancellation on manual stop / background.
do {
  var r = MicResumeRetry()
  let t0 = r.beginCycle(now: 100.0)
  check(t0 != nil, true, "first cycle starts")
  let d1 = r.nextDelay(foreground: true, canRetry: true, now: 100.01)
  check(d1?.delay, 0.5, "retry 1 delay is 0.5 s")
  check(r.active, true, "retry active after scheduling")
  check(r.beginCycle(now: 100.10, force: false), nil, "duplicate foreground trigger within 0.25 s is deduped")
  check(r.isValid(d1!.generation, foreground: true, canRetry: true), true, "token valid in foreground")
  check(r.isValid(d1!.generation, foreground: false, canRetry: true), false, "token invalid once backgrounded")
  check(r.isValid(d1!.generation, foreground: true, canRetry: false), false, "token invalid once stopped or recovered")
  let d2 = r.nextDelay(foreground: true, canRetry: true, now: 100.51)
  check(d2?.delay, 1.5, "retry 2 delay is 1.5 s")
  let d3 = r.nextDelay(foreground: true, canRetry: true, now: 102.01)
  check(d3?.delay, 3.0, "retry 3 delay is 3.0 s")
  let d4 = r.nextDelay(foreground: true, canRetry: true, now: 105.01)
  check(d4 == nil, true, "bounded after 3 delayed retries")
  check(r.active, false, "inactive once exhausted")

  // Manual stop cancels in-flight generation so stale timer callbacks never restart recording.
  let t1 = r.beginCycle(now: 200.0, force: true)!
  let pending = r.nextDelay(foreground: true, canRetry: true, now: 200.01)!
  r.cancel()
  check(r.active, false, "cancel clears active")
  check(r.isValid(t1, foreground: true, canRetry: true), false, "cancelled generation is rejected")
  check(r.isValid(pending.generation, foreground: true, canRetry: true), false, "cancelled retry token is rejected")
  // Forced retry always starts a fresh cycle even within dedupWindow.
  let t2 = r.beginCycle(now: 200.05, force: true)!
  _ = r.nextDelay(foreground: true, canRetry: true, now: 200.06)
  let t3 = r.beginCycle(now: 200.10, force: true)
  check(t3 != nil && t3 != t2, true, "force starts fresh cycle")
}

// MicInterruptNotice: 30 s debounce on began, immediate on background resume failure, suppressed in foreground, cleared on recovery/stop.
do {
  var n = MicInterruptNotice()
  check(n.onInterruptionBegan(at: 1000), .schedule(delay: 30), "began schedules 30 s debounced notice")
  check(n.onInterruptionBegan(at: 1000), .none, "duplicate began for same episode is ignored")
  check(n.onResumeFailed(at: 1000, foreground: true), .none, "foreground resume failure does not pop return-to-app notice")
  check(n.onResumeFailed(at: 1000, foreground: false), .deliverNow, "background resume failure notifies immediately")
  check(n.onResumeFailed(at: 1000, foreground: false), .none, "immediate failure notice fires at most once per episode")
  check(n.onRecoveredOrStopped(), .clear, "recovery or stop withdraws pending and delivered notices")
  check(n.onInterruptionBegan(at: 2000), .schedule(delay: 30), "next interruption episode schedules again")
  check(MicInterruptNotice.shouldPresentInForeground(identifier: MicInterruptNotice.identifier), false, "suppressed in foreground")
  check(MicInterruptNotice.shouldPresentInForeground(identifier: "other.notice"), true, "other notices unaffected")
  check(MicInterruptNotice.copy(zh: true).body, "录音已被打断暂停，点击回到 App 续录", "Chinese notice body")
  check(MicInterruptNotice.copy(zh: false).body.contains("resume"), true, "English notice body")
}

// MicKillRecovery: persisted recording launch decisions.
do {
  check(MicKillRecovery.launchAction(wasActive: false, source: "mic", hasCredentials: true, foreground: true), .none, "inactive mic")
  for fg in [true, false] {
    check(MicKillRecovery.launchAction(wasActive: false, source: "ble", hasCredentials: true, foreground: fg), .none, "inactive BLE")
    check(MicKillRecovery.launchAction(wasActive: true, source: "ble", hasCredentials: true, foreground: fg), .restoreBLE, "restore configured BLE")
    for target in [UploadTarget("host", "test"), UploadTarget("https://example.com", ""), UploadTarget(nil, nil)] {
      check(MicKillRecovery.launchAction(wasActive: true, source: "ble", hasCredentials: target != nil, foreground: fg),
            .clearStale, "never start a BLE link without a valid account")
    }
  }
  check(MicKillRecovery.launchAction(wasActive: true, source: "mic", hasCredentials: false, foreground: true), .clearStale, "signed out clears stale active")
  check(MicKillRecovery.launchAction(wasActive: true, source: "mic", hasCredentials: true, foreground: true), .autoRecoverNow, "foreground relaunch auto-recovers")
  check(MicKillRecovery.launchAction(wasActive: true, source: "mic", hasCredentials: true, foreground: false), .deferUntilForeground, "background relaunch defers until foreground")
}

for raw in ["", "server", "://", "https://", "http:///path", "ftp://example.com"] {
  check(UploadTarget(raw, "test") == nil, true, "pause unconfigured upload")
}
check(UploadTarget("https://example.com", "") == nil, true, "missing credential")
check(UploadTarget("http://localhost:8770", "test")?.server, "http://localhost:8770", "valid upload target")
var micInput = MicInput()
let quietBuffer = [Float](repeating: 0.000001, count: 1600)
for _ in 0..<49 { quietBuffer.withUnsafeBufferPointer { micInput.observe($0) } }
check(micInput.quietMs, 4900, "short pause")
quietBuffer.withUnsafeBufferPointer { micInput.observe($0) }
check(micInput.quietMs, 5000, "silent input")
[Float](repeating: 0.0001, count: 100).withUnsafeBufferPointer { micInput.observe($0) }
check(micInput.quietMs, 0, "input recovered")

// BleRepairProbe: bounded foreground away short-scan, cooldown, candidate filtering, and one-tap bleId switch.
do {
  let bound = "LR-R2C-1A2B"
  let oldId = UUID().uuidString
  let newId = UUID().uuidString
  let otherId = UUID().uuidString

  // Candidate filter rules.
  check(BleRepairProbe.match(boundName: bound, currentId: oldId, discoveredId: newId, advertisedName: bound, state: 0, connectable: true),
        true, "exact same name + LR_BOUND=0 + new id matches")
  check(BleRepairProbe.match(boundName: bound, currentId: oldId, discoveredId: newId, advertisedName: bound, state: 8, connectable: nil),
        true, "charging with LR_BOUND=0 matches")
  check(BleRepairProbe.match(boundName: bound, currentId: oldId, discoveredId: newId, advertisedName: bound, state: 4, connectable: true),
        true, "paused with LR_BOUND=0 matches")
  check(BleRepairProbe.match(boundName: bound, currentId: oldId, discoveredId: newId, advertisedName: bound, state: 1, connectable: true),
        false, "LR_BOUND=1 must be ignored")
  check(BleRepairProbe.match(boundName: bound, currentId: oldId, discoveredId: newId, advertisedName: bound, state: 9, connectable: true),
        false, "charging + LR_BOUND=1 must be ignored")
  check(BleRepairProbe.match(boundName: bound, currentId: oldId, discoveredId: newId, advertisedName: bound, state: 2, connectable: true),
        false, "connected/busy bit must be ignored")
  check(BleRepairProbe.match(boundName: bound, currentId: oldId, discoveredId: newId, advertisedName: bound, state: 0, connectable: false),
        false, "non-connectable advertisement must be ignored")
  check(BleRepairProbe.match(boundName: bound, currentId: oldId, discoveredId: newId, advertisedName: bound, state: -1, connectable: true),
        false, "missing manufacturer state must be ignored")
  check(BleRepairProbe.match(boundName: bound, currentId: oldId, discoveredId: oldId, advertisedName: bound, state: 0, connectable: true),
        false, "same bleId must be ignored")
  check(BleRepairProbe.match(boundName: bound, currentId: oldId, discoveredId: oldId.lowercased(), advertisedName: bound, state: 0, connectable: true),
        false, "same bleId case-insensitive must be ignored")
  check(BleRepairProbe.match(boundName: bound, currentId: oldId, discoveredId: newId, advertisedName: "LR-R2C-9999", state: 0, connectable: true),
        false, "different device name must be ignored")
  check(BleRepairProbe.match(boundName: bound, currentId: oldId, discoveredId: newId, advertisedName: "LR-R2C", state: 0, connectable: true),
        false, "short advertised name must be ignored")
  check(BleRepairProbe.match(boundName: nil, currentId: oldId, discoveredId: newId, advertisedName: bound, state: 0, connectable: true),
        false, "unbound device must be ignored")
  check(BleRepairProbe.match(boundName: "D3200-1A2B", currentId: oldId, discoveredId: newId, advertisedName: "D3200-1A2B", state: 0, connectable: true),
        false, "bean must be ignored")
  check(BleRepairProbe.match(boundName: bound, currentId: nil, discoveredId: newId, advertisedName: bound, state: 0, connectable: true),
        false, "missing current bleId must be ignored")

  // Away delay threshold, bounded scan duration, cooldown, background stop, and reconnect reset.
  var probe = BleRepairProbe(awayDelay: 6, scanDuration: 5, cooldown: 30, candidateTtl: 90)
  // Background away never schedules or starts a scan.
  check(probe.update(foreground: false, away: true, hasBoundDevice: true, now: 100), .none, "background away does not scan")
  check(probe.scanning, false, "not scanning in background")

  // Entering foreground away schedules scan after awayDelay (6 s).
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 110), .scheduleStart(after: 6), "foreground away schedules after 6 s")
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 115.5), .scheduleStart(after: 0.5), "still waiting before 6 s")
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 116), .startScan(duration: 5), "starts 5 s short scan at threshold")
  check(probe.scanning, true, "scanning active")

  // Filtering during active scan ignores LR_BOUND=1 and wrong names without stopping scan.
  check(probe.onDiscover(boundName: bound, currentId: oldId, discoveredId: otherId, advertisedName: bound, state: 1, connectable: true, rssi: -55, now: 117),
        nil, "ignores LR_BOUND=1 while scanning")
  check(probe.onDiscover(boundName: bound, currentId: oldId, discoveredId: otherId, advertisedName: "LR-R2C-9999", state: 0, connectable: true, rssi: -55, now: 117.5),
        nil, "ignores other device while scanning")
  check(probe.scanning, true, "scan keeps going after ignored ads")

  // Going background mid-scan stops scan immediately and enters cooldown.
  check(probe.update(foreground: false, away: true, hasBoundDevice: true, now: 118), .stopScan, "background stops active scan immediately")
  check(probe.scanning, false, "scan stopped on background")
  check(probe.onDiscover(boundName: bound, currentId: oldId, discoveredId: newId, advertisedName: bound, state: 0, connectable: true, rssi: -55, now: 118.1),
        nil, "late discover after stop is ignored")

  // Returning to foreground respects cooldown (30 s from 118 -> 148).
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 125), .scheduleStart(after: 23), "cooldown throttles repeat scan")
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 147), .scheduleStart(after: 1), "still cooling down")
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 148), .startScan(duration: 5), "starts after cooldown")

  // Scan ends after duration if nothing found, then enters cooldown again.
  check(probe.finishScan(now: 153), .stopScan, "scan ends at timeout")
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 153), .scheduleStart(after: 30), "next scan waits full cooldown")

  // Reconnect clears cooldown and candidate so a fresh outage probes after normal awayDelay.
  probe.onConnected()
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 160), .scheduleStart(after: 6), "fresh outage after connect uses awayDelay")
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 166), .startScan(duration: 5), "second scan starts")

  // Matching same-name unbound peripheral with new identifier produces candidate and stops scan.
  let hit = probe.onDiscover(boundName: bound, currentId: oldId, discoveredId: newId, advertisedName: bound, state: 0, connectable: true, rssi: -62, now: 167)
  check(hit, BleRepairCandidate(name: bound, id: newId, rssi: -62, discoveredAt: 167), "valid candidate captured")
  check(probe.scanning, false, "scan stops immediately upon candidate hit")
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 200), .none, "does not rescan while candidate is active")

  // Explicit user switch validation (bleId switch requires foreground + away + matching active candidate).
  check(BleRepairProbe.validSwitch(boundName: bound, expectedName: bound, currentId: oldId, targetId: newId, candidate: hit, foreground: true, away: true),
        newId, "valid switch accepted")
  check(BleRepairProbe.validSwitch(boundName: bound, expectedName: bound, currentId: oldId, targetId: newId, candidate: hit, foreground: false, away: true),
        nil, "background late tap rejected")
  check(BleRepairProbe.validSwitch(boundName: bound, expectedName: bound, currentId: oldId, targetId: newId, candidate: hit, foreground: true, away: false),
        nil, "non-away late tap rejected")
  check(BleRepairProbe.validSwitch(boundName: bound, expectedName: "LR-R2C-9999", currentId: oldId, targetId: newId, candidate: hit, foreground: true, away: true),
        nil, "mismatched device name rejected")
  check(BleRepairProbe.validSwitch(boundName: bound, expectedName: bound, currentId: oldId, targetId: oldId, candidate: hit, foreground: true, away: true),
        nil, "switching to same old bleId rejected")
  check(BleRepairProbe.validSwitch(boundName: bound, expectedName: bound, currentId: oldId, targetId: otherId, candidate: hit, foreground: true, away: true),
        nil, "switching to non-candidate id rejected")
  check(BleRepairProbe.validSwitch(boundName: bound, expectedName: bound, currentId: oldId, targetId: newId, candidate: nil, foreground: true, away: true),
        nil, "switching without active candidate rejected")

  // Going background after candidate hit clears candidate immediately while preserving cooldown.
  check(probe.update(foreground: false, away: true, hasBoundDevice: true, now: 170), .none, "background after candidate hit")
  check(probe.candidate, nil, "candidate cleared on background")
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 180), .scheduleStart(after: 17), "cooldown preserved after background clear")

  // Consuming candidate clears it cleanly.
  probe.onConnected()
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 210), .scheduleStart(after: 6), "schedule fresh scan")
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 216), .startScan(duration: 5), "start fresh scan")
  let hit2 = probe.onDiscover(boundName: bound, currentId: oldId, discoveredId: newId, advertisedName: bound, state: 0, connectable: true, rssi: -61, now: 217)
  check(probe.consumeCandidate(), hit2, "consume returns active candidate")
  check(probe.candidate, nil, "candidate cleared after consume")

  // Candidate TTL expiration allows re-probing.
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 300), .scheduleStart(after: 6), "schedule after consume")
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 306), .startScan(duration: 5), "start scan for ttl test")
  _ = probe.onDiscover(boundName: bound, currentId: oldId, discoveredId: newId, advertisedName: bound, state: 0, connectable: true, rssi: -60, now: 307)
  check(probe.candidate != nil, true, "candidate present before ttl")
  check(probe.update(foreground: true, away: true, hasBoundDevice: true, now: 397), .startScan(duration: 5), "expired candidate clears and rescans")

  // Unbound / disconnected-without-device clears candidate and stops active scan.
  check(probe.update(foreground: true, away: true, hasBoundDevice: false, now: 398), .stopScan, "losing bound device stops scan")
  check(probe.candidate, nil, "losing bound device clears candidate")

  // P1 recovery case 1: stored bleId cache miss -> original bleId reappears and reconnects directly.
  var missOriginal = BleRepairProbe(awayDelay: 6, scanDuration: 5, cooldown: 30, candidateTtl: 90)
  check(missOriginal.beginMissingPeripheralLookup(foreground: true, hasBoundDevice: true, now: 500),
        .startScan(duration: 5), "cache miss starts bounded foreground recovery scan")
  check(missOriginal.missingPeripheral, true, "missingPeripheral flag set")
  check(missOriginal.handleDiscover(boundName: bound, currentId: oldId, discoveredId: oldId.lowercased(),
                                    advertisedName: nil, state: -1, connectable: true, rssi: -55,
                                    allowOriginalReconnect: true, now: 501),
        .reconnectOriginal(id: oldId.lowercased()), "original bleId reappearing reconnects directly")
  check(missOriginal.scanning, false, "recovery scan stops after original bleId hit")
  check(missOriginal.missingPeripheral, false, "missingPeripheral cleared on original reconnect")
  check(missOriginal.candidate, nil, "no repair candidate emitted for original bleId")

  // P1 recovery case 2: stored bleId cache miss -> same-name unbound new bleId surfaces candidate (never silent swap);
  // timeout falls back to away with cooldown.
  var missNew = BleRepairProbe(awayDelay: 6, scanDuration: 5, cooldown: 30, candidateTtl: 90)
  check(missNew.beginMissingPeripheralLookup(foreground: true, hasBoundDevice: true, now: 600),
        .startScan(duration: 5), "cache miss starts scan for new id")
  check(missNew.handleDiscover(boundName: bound, currentId: oldId, discoveredId: otherId,
                               advertisedName: bound, state: 1, connectable: true, rssi: -58,
                               allowOriginalReconnect: true, now: 601),
        .ignore, "cache miss still rejects LR_BOUND=1")
  let missHit = BleRepairCandidate(name: bound, id: newId, rssi: -57, discoveredAt: 602)
  check(missNew.handleDiscover(boundName: bound, currentId: oldId, discoveredId: newId,
                               advertisedName: bound, state: 0, connectable: true, rssi: -57,
                               allowOriginalReconnect: true, now: 602),
        .candidate(missHit), "cache miss surfaces same-name unbound new id as candidate")
  check(missNew.scanning, false, "scan stops on candidate hit during cache miss")
  check(missNew.candidate, missHit, "candidate stored for explicit user tap")

  // Timeout path: cache miss scan times out -> transitions to away + 30 s cooldown.
  var missTimeout = BleRepairProbe(awayDelay: 6, scanDuration: 5, cooldown: 30, candidateTtl: 90)
  check(missTimeout.beginMissingPeripheralLookup(foreground: true, hasBoundDevice: true, now: 700),
        .startScan(duration: 5), "cache miss starts bounded scan")
  check(missTimeout.finishScan(now: 705), .stopScan, "bounded recovery scan ends at 5 s timeout")
  check(missTimeout.update(foreground: true, away: true, hasBoundDevice: true, now: 705),
        .scheduleStart(after: 30), "after timeout enters away with cooldown")

  // P1 recovery case 3: backgrounding during cache-miss recovery stops scan immediately (and background cache-miss never starts).
  var missBg = BleRepairProbe(awayDelay: 6, scanDuration: 5, cooldown: 30, candidateTtl: 90)
  check(missBg.beginMissingPeripheralLookup(foreground: false, hasBoundDevice: true, now: 800),
        .none, "background cache miss does not scan")
  check(missBg.scanning, false, "not scanning on background cache miss")
  check(missBg.beginMissingPeripheralLookup(foreground: true, hasBoundDevice: true, now: 810),
        .startScan(duration: 5), "foreground cache miss starts scan")
  check(missBg.update(foreground: false, away: true, hasBoundDevice: true, now: 812),
        .stopScan, "backgrounding mid-recovery stops scan immediately")
  check(missBg.scanning, false, "scan stopped on background")
  check(missBg.handleDiscover(boundName: bound, currentId: oldId, discoveredId: oldId,
                              advertisedName: bound, state: 0, connectable: true, rssi: -55,
                              allowOriginalReconnect: true, now: 812.1),
        .ignore, "late discover after background stop is ignored")
}

// MARK: CaptureUploadConfig & CaptureUploadStore (PROTOCOLS.md §2.7)
do {
  let suite = "storecheck.capture_upload.\(UUID().uuidString)"
  let prefs = UserDefaults(suiteName: suite)!
  defer { prefs.removePersistentDomain(forName: suite) }
  CaptureUploadStore.resetSession()

  // 1. Default values match PROTOCOLS.md §2.7 iOS baseline
  let def = CaptureUploadConfig.defaultConfig
  check(def.batchMax, 30, "default batchMax")
  check(def.batchGapMs, 1500, "default batchGapMs")
  check(def.readTimeoutS, 60, "default readTimeoutS")
  check(def.retryMinS, 5, "default retryMinS")
  check(def.retryMaxS, 30, "default retryMaxS")
  check(def.refusedCooldownS, 1800, "default refusedCooldownS")
  check(def.phoneGainDb, 6, "default phoneGainDb iOS")
  check(def.opusBitrateBps, 24000, "default opusBitrateBps")
  check(def.beanHotspot.joinTimeoutS, 120, "default beanJoinTimeoutS")
  check(def.beanHotspot.joinLateS, 30, "default beanJoinLateS")
  check(def.beanHotspot.joinReopens, 3, "default beanJoinReopens")
  check(def.beanHotspot.reopens, 8, "default beanReopens")
  check(def.beanHotspot.fileRetries, 3, "default beanFileRetries")
  check(def.beanHotspot.dayTries, 10, "default beanDayTries")
  check(def.beanHotspot.packetGapMs, 0, "default beanPacketGapMs")
  check(def.beanHotspot.fileGapMs, 200, "default beanFileGapMs")
  check(def.lowBatteryPct, 20, "default lowBatteryPct")
  check(def.pendingAgeS, 600, "default pendingAgeS")
  check(def.recorderBacklogS, 1800, "default recorderBacklogS")
  check(def.pauseS, 300, "default pauseS")
  check(def.isDefault, true, "defaults isDefault")

  // 2. Strict JSON int validation & clamping before platform int conversion
  let rawJson = """
  {
    "batch_max": 0,
    "batch_gap_ms": 9223372036854775807,
    "connect_timeout_s": 10,
    "read_timeout_s": true,
    "retry_min_s": 25,
    "retry_max_s": 10,
    "refused_cooldown_s": 12.5,
    "phone_gain_db": -999,
    "android_audio_source": "UNPROCESSED",
    "opus_bitrate_bps": "32000",
    "bean_join_timeout_s": 20,
    "bean_join_late_s": 80,
    "bean_join_reopens": 99,
    "bean_reopens": -5,
    "bean_file_retries": false,
    "bean_day_tries": 12.0,
    "bean_packet_gap_ms": 50,
    "bean_file_gap_ms": 5000,
    "low_battery_pct": 150,
    "pending_age_s": 10,
    "recorder_backlog_s": 300,
    "pause_s": 999999,
    "frame_ms": 10,
    "sample_rate": 48000
  }
  """
  let parsedObj = try! JSONSerialization.jsonObject(with: Data(rawJson.utf8)) as! [String: Any]
  let cfg = CaptureUploadConfig.parse(parsedObj)
  check(cfg.batchMax, 1, "clamped batch_max min")
  check(cfg.batchGapMs, 3000, "clamped huge integer to max")
  check(cfg.readTimeoutS, 60, "bool true rejected -> default")
  check(cfg.retryMinS, 25, "retry_min_s accepted")
  check(cfg.retryMaxS, 25, "retry_max_s raised to retry_min_s")
  check(cfg.refusedCooldownS, 1800, "float rejected -> default")
  check(cfg.phoneGainDb, -12, "clamped negative gain")
  check(cfg.opusBitrateBps, 24000, "string rejected -> default")
  check(cfg.beanHotspot.joinTimeoutS, 20, "bean_join_timeout_s accepted")
  check(cfg.beanHotspot.joinLateS, 20, "bean_join_late_s clamped to joinTimeoutS")
  check(cfg.beanHotspot.joinReopens, 8, "bean_join_reopens clamped to 8")
  check(cfg.beanHotspot.reopens, 0, "bean_reopens clamped to 0")
  check(cfg.beanHotspot.fileRetries, 3, "bool false rejected -> default")
  check(cfg.beanHotspot.dayTries, 10, "float 12.0 rejected -> default")
  check(cfg.beanHotspot.packetGapMs, 50, "packetGapMs accepted")
  check(cfg.beanHotspot.fileGapMs, 2000, "fileGapMs clamped to 2000")
  check(cfg.lowBatteryPct, 100, "lowBatteryPct clamped to 100")
  check(cfg.pendingAgeS, 30, "pendingAgeS clamped to 30")
  check(cfg.recorderBacklogS, 300, "recorderBacklogS accepted")
  check(cfg.pauseS, 86400, "pauseS clamped to 86400")

  // Explicit 0 and 1 integer acceptance (never confused with false/true) and NSDecimalNumber float rejection
  let zeroOneObj = try! JSONSerialization.jsonObject(
    with: Data(#"{"batch_max":1,"bean_file_retries":0,"bean_reopens":1,"phone_gain_db":0,"bean_day_tries":null,"pause_s":1.00000000000000000000}"#.utf8)
  ) as! [String: Any]
  let zeroOneCfg = CaptureUploadConfig.parse(zeroOneObj)
  check(zeroOneCfg.batchMax, 1, "int 1 accepted")
  check(zeroOneCfg.beanHotspot.fileRetries, 0, "int 0 accepted")
  check(zeroOneCfg.beanHotspot.reopens, 1, "int 1 accepted for reopens")
  check(zeroOneCfg.phoneGainDb, 0, "int 0 accepted for gain")
  check(zeroOneCfg.beanHotspot.dayTries, 10, "null rejected -> default")
  check(zeroOneCfg.pauseS, 300, "high-precision decimal float 1.00000000000000000000 rejected -> default")

  // Same-ms monotonic request token ordering, cross-config failure isolation, and sessionGen clear guard
  let isoSuite = "storecheck.cu.iso.\(UUID().uuidString)"
  let isoPrefs = UserDefaults(suiteName: isoSuite)!
  defer { isoPrefs.removePersistentDomain(forName: isoSuite) }
  CaptureUploadStore.resetSession()
  let tok1 = CaptureUploadStore.beginRequest(startedAtMs: 5000)
  let tok2 = CaptureUploadStore.beginRequest(startedAtMs: 5000)
  _ = CaptureUploadStore.applySnapshot(isoPrefs, raw: ["batch_max": 20], token: tok2)
  check(CaptureUploadStore.effective(isoPrefs).batchMax, 20, "newer seq adopted at same ms")
  _ = CaptureUploadStore.applySnapshot(isoPrefs, raw: ["batch_max": 5], token: tok1)
  check(CaptureUploadStore.effective(isoPrefs).batchMax, 20, "older seq rejected at same ms")

  let snapA = CaptureUploadStore.snapshot(isoPrefs)
  _ = CaptureUploadStore.applySnapshot(isoPrefs, raw: ["batch_max": 14], requestStartedAtMs: 6000)
  let snapB = CaptureUploadStore.snapshot(isoPrefs)
  check(snapA.signature != snapB.signature, true, "distinct config signatures")
  for _ in 0..<3 {
    check(CaptureUploadStore.onUploadRetryableFailure(isoPrefs, reason: "stale A",
                                                      expectedSessionGen: snapA.sessionGen,
                                                      expectedSignature: snapA.signature), false, "stale A fail ignored")
  }
  check(CaptureUploadStore.isFallback(isoPrefs), false, "B not degraded by A failures")
  check(CaptureUploadStore.effective(isoPrefs).batchMax, 14, "B stays active")
  check(CaptureUploadStore.onUploadRetryableFailure(isoPrefs, reason: "B1", expectedSessionGen: snapB.sessionGen, expectedSignature: snapB.signature), false, "B fail 1")
  check(CaptureUploadStore.onUploadRetryableFailure(isoPrefs, reason: "B2", expectedSessionGen: snapB.sessionGen, expectedSignature: snapB.signature), false, "B fail 2")
  check(CaptureUploadStore.onUploadRetryableFailure(isoPrefs, reason: "B3", expectedSessionGen: snapB.sessionGen, expectedSignature: snapB.signature), true, "B fail 3 triggers fallback")
  check(CaptureUploadStore.isFallback(isoPrefs), true, "B fallback active")

  let oldSessionTok = CaptureUploadStore.beginRequest(startedAtMs: 7000)
  CaptureUploadStore.clear(isoPrefs)
  _ = CaptureUploadStore.applySnapshot(isoPrefs, raw: ["batch_max": 9], token: oldSessionTok)
  check(CaptureUploadStore.effective(isoPrefs), CaptureUploadConfig.defaultConfig, "stale session token cannot write after clear")

  // iOS effective omits connect_timeout_s and android_audio_source, includes widget_pending_age_s inside effective
  let eff = cfg.toEffectiveMap(activeCapture: nil)
  check(eff["connect_timeout_s"] == nil, true, "iOS omits connect_timeout_s")
  check(eff["android_audio_source"] == nil, true, "iOS omits android_audio_source")
  check(eff["widget_pending_age_s"] as? Int, 30, "widget_pending_age_s inside effective")
  check(eff.count, 21, "20 iOS fields + widget_pending_age_s")

  // activeCapture overrides capture fields while recording
  let effRec = cfg.toEffectiveMap(activeCapture: ActiveCaptureParams(phoneGainDb: 6, opusBitrateBps: 24000))
  check(effRec["phone_gain_db"] as? Int, 6, "activeCapture overrides phone_gain_db")
  check(effRec["opus_bitrate_bps"] as? Int, 24000, "activeCapture overrides opus_bitrate_bps")

  // 3. Stale response gating + 3-consecutive-failure auto-fallback state machine
  _ = CaptureUploadStore.applySnapshot(prefs, raw: ["batch_max": 12, "retry_min_s": 2], requestStartedAtMs: 2000)
  check(CaptureUploadStore.effective(prefs).batchMax, 12, "adopted t=2000")
  _ = CaptureUploadStore.applySnapshot(prefs, raw: ["batch_max": 5], requestStartedAtMs: 1000)
  check(CaptureUploadStore.effective(prefs).batchMax, 12, "stale t=1000 ignored")

  // Non-retryable resets consecutive failure counter before reaching 3
  var fallbackLog: (Int, String)? = nil
  check(CaptureUploadStore.onUploadRetryableFailure(prefs, reason: "HTTP 500") { fallbackLog = ($0, $1) }, false, "fail 1")
  check(CaptureUploadStore.onUploadRetryableFailure(prefs, reason: "HTTP 502") { fallbackLog = ($0, $1) }, false, "fail 2")
  CaptureUploadStore.onUploadNonRetryableOutcome(prefs)
  check(CaptureUploadStore.onUploadRetryableFailure(prefs, reason: "HTTP 503") { fallbackLog = ($0, $1) }, false, "reset -> fail 1")
  check(CaptureUploadStore.onUploadRetryableFailure(prefs, reason: "timeout") { fallbackLog = ($0, $1) }, false, "fail 2 again")
  check(CaptureUploadStore.onUploadRetryableFailure(prefs, reason: "HTTP 429") { fallbackLog = ($0, $1) }, true, "fail 3 triggers fallback")
  check(fallbackLog?.0, 3, "fallback logged 3 failures")
  check(fallbackLog?.1, "HTTP 429", "fallback logged reason")
  check(CaptureUploadStore.isFallback(prefs), true, "fallback active")
  check(CaptureUploadStore.effective(prefs), CaptureUploadConfig.defaultConfig, "reverted to defaults")
  let rep = CaptureUploadStore.statusReport(prefs)
  check(rep["fallback"] as? Bool, true, "statusReport fallback=true")

  // Persisted across restart & immune to repeated delivery of same bad combo from both endpoints
  CaptureUploadStore.resetSession()
  check(CaptureUploadStore.isFallback(prefs), true, "fallback survives restart")
  _ = CaptureUploadStore.applySnapshot(prefs, raw: ["batch_max": 12, "retry_min_s": 2], requestStartedAtMs: 3000)
  check(CaptureUploadStore.isFallback(prefs), true, "same bad combo stays disabled")
  check(CaptureUploadStore.effective(prefs).batchMax, 30, "still default after re-delivery")

  // Changing to a different valid combination lifts fallback
  _ = CaptureUploadStore.applySnapshot(prefs, raw: ["batch_max": 10, "retry_min_s": 2], requestStartedAtMs: 4000)
  check(CaptureUploadStore.isFallback(prefs), false, "new combo lifts fallback")
  check(CaptureUploadStore.effective(prefs).batchMax, 10, "new combo active")

  // Trigger fallback again, then server withdrawal (nil) lifts fallback
  for _ in 0..<3 { _ = CaptureUploadStore.onUploadRetryableFailure(prefs, reason: "HTTP 500") }
  check(CaptureUploadStore.isFallback(prefs), true, "second fallback active")
  _ = CaptureUploadStore.applySnapshot(prefs, raw: nil, requestStartedAtMs: 5000)
  check(CaptureUploadStore.isFallback(prefs), false, "withdrawal lifts fallback")
  check(CaptureUploadStore.effective(prefs), CaptureUploadConfig.defaultConfig, "defaults after withdrawal")

  // Parameterized Store.batch & UploadAnswer.waits
  let qDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cu-batch-\(UUID().uuidString)")
  let bleFiles = [1000, 3000, 5000, 7000].map { qDir.appendingPathComponent("\($0)@LR-N6-ABCD.ogg") }
  check(Store.batch(bleFiles, maxBatch: 2, batchGapMs: 2500).count, 2, "batch respects maxBatch=2 and batchGapMs=2500")
  check(Store.batch(bleFiles, maxBatch: 10, batchGapMs: 1500).count, 1, "batch respects tighter batchGapMs=1500")
  let micFiles = [
    qDir.appendingPathComponent("1000_g6_16000.ogg"),
    qDir.appendingPathComponent("2000_g6_16000.ogg"),
    qDir.appendingPathComponent("3000_g0_16000.ogg"),
  ]
  check(Store.batch(micFiles, maxBatch: 10, batchGapMs: 1500).count, 2, "mic batch does not cross capture gain")
  check(UploadAnswer.waits(haltedAt: 1000, now: 1000 + 59_000, haltMs: 60_000), true, "custom haltMs still waiting")
  check(UploadAnswer.waits(haltedAt: 1000, now: 1000 + 60_000, haltMs: 60_000), false, "custom haltMs elapsed")

  // P1-1: Only network/timeout/408/429/500..599 count toward capture_upload fallback; 202/204/304 retry queue without reverting config
  for code in [202, 204, 304] {
    check(UploadAnswer.of(code, nil), .retry, "HTTP \(code) retries queue")
    check(UploadAnswer.countsForConfigFallback(code), false, "HTTP \(code) excluded from config fallback")
  }
  for code in [400, 401, 403] {
    check(UploadAnswer.countsForConfigFallback(code), false, "HTTP \(code) excluded from config fallback")
  }
  for code in [408, 429, 500, 502, 503, 599] {
    check(UploadAnswer.countsForConfigFallback(code), true, "HTTP \(code) counts toward config fallback")
  }
  let s204 = "su-cu-204-\(UUID().uuidString)"
  let p204 = UserDefaults(suiteName: s204)!
  defer { p204.removePersistentDomain(forName: s204) }
  CaptureUploadStore.resetSession()
  _ = CaptureUploadStore.applySnapshot(p204, raw: ["batch_max": 11], requestStartedAtMs: 1000)
  let snap204 = CaptureUploadStore.snapshot(p204)
  for _ in 0..<3 {
    if UploadAnswer.countsForConfigFallback(204) {
      _ = CaptureUploadStore.onUploadRetryableFailure(p204, reason: "HTTP 204",
                                                      expectedSessionGen: snap204.sessionGen,
                                                      expectedSignature: snap204.signature)
    }
  }
  check(CaptureUploadStore.isFallback(p204), false, "3 consecutive HTTP 204 do not trigger fallback")
  check(CaptureUploadStore.effective(p204).batchMax, 11, "non-default config stays active after 3x 204")
  for _ in 0..<3 {
    if UploadAnswer.countsForConfigFallback(503) {
      _ = CaptureUploadStore.onUploadRetryableFailure(p204, reason: "HTTP 503",
                                                      expectedSessionGen: snap204.sessionGen,
                                                      expectedSignature: snap204.signature)
    }
  }
  check(CaptureUploadStore.isFallback(p204), true, "3 consecutive HTTP 503 trigger fallback")

  // P1-1: Non-HTTP exception whitelist: only genuine network transport/timeout URLErrors count toward fallback
  for err in [URLError(.timedOut), URLError(.cannotConnectToHost), URLError(.networkConnectionLost),
              URLError(.notConnectedToInternet), URLError(.dnsLookupFailed), URLError(.secureConnectionFailed)] {
    check(UploadAnswer.countsForConfigFallback(err), true, "transport URLError \(err.code.rawValue) counts toward fallback")
  }
  for err: Error in [URLError(.badURL), URLError(.unsupportedURL), URLError(.cancelled),
                     URLError(.httpTooManyRedirects), URLError(.redirectToNonExistentLocation),
                     CocoaError(.fileReadNoSuchFile), NSError(domain: "local.error", code: 42)] {
    check(UploadAnswer.countsForConfigFallback(err), false, "local error \((err as NSError).domain)/\((err as NSError).code) excluded from fallback")
  }
  CaptureUploadStore.resetSession()
  CaptureUploadStore.clear(p204)
  _ = CaptureUploadStore.applySnapshot(p204, raw: ["batch_max": 11], requestStartedAtMs: 1000)
  let snapLocal = CaptureUploadStore.snapshot(p204)
  for _ in 0..<3 {
    let err = URLError(.badURL)
    if UploadAnswer.countsForConfigFallback(err) {
      _ = CaptureUploadStore.onUploadRetryableFailure(p204, reason: "badURL",
                                                      expectedSessionGen: snapLocal.sessionGen,
                                                      expectedSignature: snapLocal.signature)
    }
  }
  check(CaptureUploadStore.isFallback(p204), false, "3 consecutive URLError.badURL do not trigger fallback")
  check(CaptureUploadStore.effective(p204).batchMax, 11, "non-default config stays active after 3x badURL")
  for _ in 0..<3 {
    let err = URLError(.httpTooManyRedirects)
    if UploadAnswer.countsForConfigFallback(err) {
      _ = CaptureUploadStore.onUploadRetryableFailure(p204, reason: "redirects",
                                                      expectedSessionGen: snapLocal.sessionGen,
                                                      expectedSignature: snapLocal.signature)
    }
  }
  check(CaptureUploadStore.isFallback(p204), false, "3 consecutive URLError.httpTooManyRedirects do not trigger fallback")
  check(CaptureUploadStore.effective(p204).batchMax, 11, "non-default config stays active after 3x redirects")
  for _ in 0..<3 {
    let err = URLError(.timedOut)
    if UploadAnswer.countsForConfigFallback(err) {
      _ = CaptureUploadStore.onUploadRetryableFailure(p204, reason: "timedOut",
                                                      expectedSessionGen: snapLocal.sessionGen,
                                                      expectedSignature: snapLocal.signature)
    }
  }
  check(CaptureUploadStore.isFallback(p204), true, "3 consecutive URLError.timedOut trigger fallback")

  // P2-3: Same-ms client-config (nil token) must not overwrite an already-adopted native RequestToken
  CaptureUploadStore.resetSession()
  CaptureUploadStore.clear(p204)
  let nativeTok = CaptureUploadStore.beginRequest(startedAtMs: 9000)
  _ = CaptureUploadStore.applySnapshot(p204, raw: ["batch_max": 11], token: nativeTok)
  check(CaptureUploadStore.effective(p204).batchMax, 11, "native token applied at t=9000")
  let (sameMsCfg, sameMsChanged) = CaptureUploadStore.applySnapshotResult(p204, raw: ["batch_max": 5], requestStartedAtMs: 9000, token: nil)
  check(sameMsChanged, false, "same-ms nil token ignored after native token")
  check(sameMsCfg.batchMax, 11, "same-ms nil token did not overwrite native token")
  let (newerCfg, newerChanged) = CaptureUploadStore.applySnapshotResult(p204, raw: ["batch_max": 5], requestStartedAtMs: 9001, token: nil)
  check(newerChanged, true, "strictly newer nil token at t=9001 applies")
  check(newerCfg.batchMax, 5, "newer nil token updated config")
}

// an update the recorder takes another way than its package is made for never starts
do {
  let id = UUID().uuidString, sha = String(repeating: "ab", count: 32)
  func no(_ transport: String?, _ takes: String?, want: String = "LR-R2C", battery: Int? = nil) -> [String: Any]? {
    Dfu.refusal(want: want, model: "LR-R2C", id: id, linked: false, sha256: sha, expected: sha, version: "b", running: "a",
                transport: transport, otaTransport: takes, battery: battery)
  }
  check(no("mcumgr_smp", "mcumgr_smp") == nil, true, "SMP onto SMP")
  check(no("legacy_dfu", "legacy_dfu") == nil, true, "legacy onto legacy")
  check(no(nil, nil) == nil, true, "an older server and a recorder never read anew: legacy")
  check(no(nil, "legacy_dfu") == nil && no("legacy_dfu", nil) == nil, true, "one of them unsaid: legacy")
  for (made, takes) in [("mcumgr_smp", "legacy_dfu"), ("mcumgr_smp", nil), ("legacy_dfu", "mcumgr_smp"), (nil, "mcumgr_smp"), ("other", "mcumgr_smp")] {
    check(no(made, takes)?["code"] as? String, "transportMismatch", "\(made ?? "-") onto \(takes ?? "-")")
  }
  check(no("mcumgr_smp", "legacy_dfu")?["transport"] as? String, "legacy_dfu", "says what the recorder takes")
  check(no("mcumgr_smp", "mcumgr_smp", want: "LR-P3")?["code"] as? String, "model", "the other checks hold for SMP too")
  check(no("mcumgr_smp", "mcumgr_smp", battery: 19)?["code"] as? String, "lowBattery", "the battery floor too")
}

/// A vector's value: through JSONDecoder, which tells true from 1 on Linux as on a Mac.
extension Cbor: Decodable {
  public init(from d: Decoder) throws {
    let c = try d.singleValueContainer()
    if c.decodeNil() { self = .null }
    else if let b = try? c.decode(Bool.self) { self = .bool(b) }
    else if let n = try? c.decode(Int.self) { self.init(n) }
    else if let s = try? c.decode(String.self) { self = .text(s) }
    else if let a = try? c.decode([Cbor].self) { self = .array(a) }
    else {
      let m = try c.decode([String: Cbor].self)
      if case .text(let h)? = m["$bytes_hex"] { self = .bytes([UInt8](hex(h))) }
      else { self = .map(Dictionary(uniqueKeysWithValues: m.map { (.text($0.key), $0.value) })) }
    }
  }
}

// the update of a recorder with MCUboot, byte by byte as docs/test-vectors/mcumgr_smp_v1.json has it for every end
do {
  let url = fixtureURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/test-vectors/mcumgr_smp_v1.json")
  let v = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
  func list(_ k: String, _ count: Int) -> [[String: Any]] {
    let l = v[k] as! [[String: Any]]
    check(l.count, count, "\(k): all of them")
    return l
  }
  func bytes(_ x: Any?) -> [UInt8] { [UInt8](hex(x as! String)) }
  func value(_ x: Any) -> Cbor { try! JSONDecoder().decode([Cbor].self, from: JSONSerialization.data(withJSONObject: [x]))[0] }
  func code(_ f: () throws -> Void) -> String? {
    do { try f(); return nil } catch { return (error as? SmpError)?.code ?? "\(error)" }
  }
  /// FIPS 180-4, for Linux, which has no CryptoKit; the vectors' digests check it.
  func sha256(_ m: [UInt8]) -> [UInt8] {
    func root(_ p: Int, _ e: Double) -> UInt32 { let r = pow(Double(p), e); return UInt32((r - r.rounded(.down)) * 4294967296) }
    let primes = (2...311).filter { n in !(2..<n).contains { n % $0 == 0 } }
    let k = primes.map { root($0, 1.0 / 3) }
    var h = primes.prefix(8).map { root($0, 0.5) }
    let bits = UInt64(m.count * 8)
    let b = m + [0x80] + [UInt8](repeating: 0, count: (119 - m.count % 64) % 64) + (0..<8).map { UInt8(truncatingIfNeeded: bits >> (56 - 8 * UInt64($0))) }
    func rot(_ x: UInt32, _ n: UInt32) -> UInt32 { x >> n | x << (32 - n) }
    for at in stride(from: 0, to: b.count, by: 64) {
      var w = (0..<16).map { i in (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(b[at + 4 * i + $1]) } }
      for i in 16..<64 {
        let x = w[i - 15], y = w[i - 2]
        w.append(w[i - 16] &+ (rot(x, 7) ^ rot(x, 18) ^ x >> 3) &+ w[i - 7] &+ (rot(y, 17) ^ rot(y, 19) ^ y >> 10))
      }
      var s = h
      for i in 0..<64 {
        let t1 = s[7] &+ (rot(s[4], 6) ^ rot(s[4], 11) ^ rot(s[4], 25)) &+ (s[4] & s[5] ^ ~s[4] & s[6]) &+ k[i] &+ w[i]
        let t2 = (rot(s[0], 2) ^ rot(s[0], 13) ^ rot(s[0], 22)) &+ (s[0] & s[1] ^ s[0] & s[2] ^ s[1] & s[2])
        s = [t1 &+ t2, s[0], s[1], s[2], s[3] &+ t1, s[4], s[5], s[6]]
      }
      h = zip(h, s).map { $0 &+ $1 }
    }
    return h.flatMap { x in (0..<4).map { UInt8(truncatingIfNeeded: x >> (24 - 8 * UInt32($0))) } }
  }

  // CBOR
  for c in list("cbor_vectors", 33) {
    let name = c["name"] as! String, want = value(c["value"]!)
    check(want.encoded, bytes(c["cbor_hex"]), "encode \(name)")
    check(try Cbor.decode(bytes(c["cbor_hex"])), want, "decode \(name)")
  }
  for c in list("cbor_decode_only_vectors", 2) { check(try Cbor.decode(bytes(c["cbor_hex"])), value(c["expected"]!), c["name"] as! String) }
  check(try Cbor.decode([0xF7]), .null, "undefined is null")
  check(try Cbor.decode([0x9F, 0x01, 0xBF, 0xFF, 0xFF]), .array([1, .map([:])]), "containers without a length, nested")
  check(Cbor.uint(.max).encoded, [0x1B] + [UInt8](repeating: 0xFF, count: 8), "u64 max")
  check(try Cbor.decode(Cbor.uint(.max).encoded).int, nil, "u64 max is no Int, and no crash")
  for (bad, why) in [("", "empty"), ("18", "length cut"), ("44dead", "bytes cut"), ("5bffffffffffffffff", "a huge length"), ("9bffffffffffffffff", "a huge array"),
                     ("9f01", "no break"), ("ff", "a lone break"), ("81ff", "a break in an array of one"), ("bf01ff", "a key alone"), ("a201010102", "a key twice"),
                     ("0000", "two values"), ("61ff", "not UTF-8"), ("c000", "a tag"), ("f90000", "a float"), ("1c", "a reserved length"), ("5fff", "bytes without a length"),
                     (String(repeating: "9f", count: 4000), "nested 4000 deep")] {
    check(code { _ = try Cbor.decode(bytes(bad)) }, "bad_cbor", why)
  }

  // frames, both versions
  var frames: [String: [UInt8]] = [:]
  for f in list("smp_frames", 21) {
    let name = f["name"] as! String
    guard case .map(let body) = value(f["body"]!) else { fatalError(name) }
    let want = SmpFrame(ver: UInt8(f["ver"] as! Int), op: UInt8(f["op"] as! Int), group: UInt16(f["group"] as! Int), seq: UInt8(f["seq"] as! Int),
                        id: UInt8(f["id"] as! Int), body: body)
    frames[name] = bytes(f["frame_hex"])
    check(want.encoded, frames[name], "encode \(name)")
    check(try SmpFrame.decode(frames[name]!), want, "decode \(name)")
    check(Cbor.map(body).encoded, bytes(f["body_cbor_hex"]), "body \(name)")
  }
  for r in list("reassembly_vectors", 4) {
    var rx = SmpReassembly(), got: [UInt8]?
    let err = code { for c in r["chunks_hex"] as! [String] { check(got, nil, "whole only with the last"); got = try rx.feed(bytes(c)) } }
    check(err, r["expected_error"] as? String, r["name"] as! String)
    check(got, (r["expected_frame_hex"] as? String).map { bytes($0) }, r["name"] as! String)
    if err != nil { check(try rx.feed(frames["os_reset_rsp_v2"]!), frames["os_reset_rsp_v2"], "a bad frame leaves nothing behind") }
  }
  let writes = list("write_fragmentation_vectors", 2)
  for w in writes { check(SmpFrame.pieces(bytes(w["frame_hex"]), w["att_payload"] as! Int), (w["write_chunks_hex"] as! [String]).map { bytes($0) }, w["name"] as! String) }

  // images
  var images: [String: SmpImage] = [:], raw: [String: [UInt8]] = [:]
  for i in list("mcuboot_images", 6) {
    let name = i["name"] as! String
    raw[name] = bytes(i["image_hex"])
    check(code { images[name] = try SmpImage(raw[name]!, sha256: sha256) }, i["expected_error"] as? String, name)
    check(images[name]?.hash, (i["mcuboot_hash_hex"] as? String).map { bytes($0) }, "\(name) hash")
    check(images[name]?.fileSha, (i["file_sha256_hex"] as? String).map { bytes($0) }, "\(name) file sha")
  }
  let image = images["valid_basic"]!, bin = image.bin
  for n in 0..<bin.count { check(code { _ = try SmpImage([UInt8](bin[..<n]), sha256: sha256) }, "truncated", "cut to \(n) B") }
  /// bin with its TLV area replaced
  func tlvs(_ t: [UInt8]) -> [UInt8] { bin[..<96] + [0x07, 0x69, UInt8(t.count + 4), 0] + t }
  let shaTlv = [0x10, 0, 32, 0] + image.hash
  check(code { _ = try SmpImage(tlvs(shaTlv), sha256: sha256) }, nil, "the hash alone")
  check(code { _ = try SmpImage(tlvs([1, 0, 1, 0, 9]), sha256: sha256) }, "no_sha256", "no hash")
  check(code { _ = try SmpImage(tlvs(shaTlv + shaTlv), sha256: sha256) }, "no_sha256", "two hashes")
  check(code { _ = try SmpImage(tlvs(shaTlv + [1, 0, 9, 0]), sha256: sha256) }, "truncated", "a TLV past its area")

  // packages
  let good: [String: Any] = ["file": "app_update.bin", "image_index": 0, "size": bin.count, "sha256": SmpImage.hex(image.fileSha), "mcuboot_hash": SmpImage.hex(image.hash)]
  func package(_ top: [String: Any] = [:], _ file: [String: Any] = [:], hash: String? = nil, files: [String: [UInt8]] = ["app_update.bin": bin]) -> String? {
    var m: [String: Any] = ["transport": "mcumgr_smp", "format": "mcuboot_zip", "model": "LR-R2C", "version": "v2",
                            "files": [good.merging(file) { $1 }.filter { !($0.value is NSNull) }]]
    m = m.merging(top) { $1 }.filter { !($0.value is NSNull) }
    var all = files
    all["manifest.json"] = [UInt8](try! JSONSerialization.data(withJSONObject: m))
    return code {
      let got = try SmpImage.package([0x50, 0x4B], model: "LR-R2C", version: "v2", hash: hash, sha256: sha256) { name, _ in all[name] }
      check(got, image, "the package's image")
    }
  }
  check(package(), nil, "a good package")
  check(package(hash: SmpImage.hex(image.hash).uppercased()), nil, "the listed hash")
  check(package(hash: String(repeating: "0", count: 64)), "bad_package", "another hash than the listed one")
  check(package(["model": NSNull(), "version": NSNull(), "format": NSNull()]), nil, "what may be left out")
  for (k, bad) in [("model", "LR-P3"), ("version", "v1"), ("format", "zip")] { check(package([k: bad]), "bad_package", "another \(k)") }
  for bad in [NSNull(), "legacy_dfu"] as [Any] { check(package(["transport": bad]), "transportMismatch", "transport \(bad)") }
  check(package(["files": [good, good]]), "bad_package", "two main images")
  check(package(["files": [Any]()]), "bad_package", "no image")
  check(package([:], ["image_index": 1]), "bad_package", "only a second core's image")
  for k in ["file", "size", "sha256", "mcuboot_hash"] { check(package([:], [k: NSNull()]), "bad_package", "no \(k)") }
  check(package([:], ["size": bin.count + 1]), "bad_package", "another size")
  for k in ["sha256", "mcuboot_hash"] { check(package([:], [k: String(repeating: "0", count: 64)]), "bad_package", "another \(k)") }
  for bad in ["../app_update.bin", "/app_update.bin", "a/../b", "a\\b", "a//b", ""] { check(package([:], ["file": bad], files: [bad: bin]), "bad_package", "path \(bad)") }
  check(package(files: [:]), "bad_package", "the image missing")
  check(package(files: ["app_update.bin": raw["invalid_tampered_sha256"]!]), "sha256_mismatch", "the image damaged")
  check(code { check(try SmpImage.package(bin, model: nil, version: nil, hash: nil, sha256: sha256) { _, _ in nil }, image, "a bare .bin") }, nil, "a bare .bin")
  check(code { _ = try SmpImage.package([1, 2], model: nil, version: nil, hash: nil, sha256: sha256) { _, _ in nil } }, "bad_package", "neither")
  let old = [UInt8](#"{"manifest":{"application":{"bin_file":"a.bin","dat_file":"a.dat"}}}"#.utf8)
  check(SmpImage.isSmp(bin) { _, _ in nil }, true, "a bare .bin is for SMP")
  check(SmpImage.isSmp([0x50]) { _, _ in old }, false, "a legacy package is not")
  check(SmpImage.isSmp([0x50]) { _, _ in [UInt8](#"{"transport":"mcumgr_smp"}"#.utf8) }, true, "a package that says SMP is")
  check(code { _ = try SmpImage.package([0x50], model: nil, version: nil, hash: nil, sha256: sha256) { _, _ in old } }, "transportMismatch", "a legacy package sent as SMP")

  /// A recorder: takes requests in pieces, answers in Zephyr's containers without a length and in small notifications.
  final class Board: SmpLink {
    var payload = 244
    var running: [Cbor: Cbor] = ["slot": 0, "version": "1.0.0", "hash": .bytes([UInt8](repeating: 0x10, count: 32)), "bootable": true,
                                 "pending": false, "confirmed": true, "active": true, "permanent": false]
    var second: [Cbor: Cbor]?
    var flash: [UInt8] = [], sha: [UInt8] = [], len = 0
    var asked: [SmpFrame] = [], raw: [[UInt8]] = [], pieces: [[UInt8]] = []  // what came: frames, their bytes, the writes
    var answer: (SmpFrame, [Cbor: Cbor]) -> [Cbor: Cbor]? = { $1 }  // changes an answer, nil: none
    var late = false, drops = true, silent = false  // an old answer first; the link goes down on a reset; no answer to the reset
    private var rx: [UInt8] = [], out: [[UInt8]] = [], down = false
    let parse: ([UInt8]) -> [UInt8]?  // the hash in a whole image
    init(_ parse: @escaping ([UInt8]) -> [UInt8]?) { self.parse = parse }

    static func open(_ c: Cbor) -> [UInt8] {
      switch c {
      case .array(let a): return [0x9F] + a.flatMap(open) + [0xFF]
      case .map(let m): return [0xBF] + m.flatMap { $0.key.encoded + open($0.value) } + [0xFF]
      default: return c.encoded
      }
    }
    var slots: [Cbor: Cbor] { ["images": .array([.map(running)] + (second.map { [.map($0)] } ?? [])), "splitStatus": 0] }

    func write(_ p: [UInt8]) throws {
      if down { throw SmpError.dropped }
      check(p.count <= max(20, payload), true, "a write no longer than the link takes")
      pieces.append(p)
      rx += p
      guard rx.count >= 8, rx.count == 8 + Int(rx[2]) << 8 + Int(rx[3]) else { return }
      let f = try SmpFrame.decode(rx)
      raw.append(rx); asked.append(f); rx = []
      check(raw.last!.count <= 384, true, "a request no longer than Zephyr's buffer")
      var a: [Cbor: Cbor] = [:]
      switch (f.op, f.group, f.id) {
      case (0, 1, 0): a = slots
      case (2, 1, 1):
        guard case .bytes(let d)? = f.body["data"], let off = f.body["off"]?.int else { fatalError("upload without data") }
        if off == 0, case .bytes(let s)? = f.body["sha"] {
          check(d.count >= 32, true, "the image's header whole in the first request")
          if s != sha { sha = s; len = f.body["len"]!.int!; flash = [] }
        }
        if off == flash.count { flash += d }
        check(d.count % 8 == 0 || off + d.count == len, true, "whole words for the flash but for the last")
        a = ["off": Cbor(flash.count)]
        if flash.count == len, let h = parse(flash) {
          a["match"] = true
          second = ["slot": 1, "version": "1.2.3", "hash": .bytes(h), "bootable": true, "pending": false, "confirmed": false, "active": false, "permanent": false]
        }
      case (2, 1, 0):
        second?["pending"] = true
        second?["permanent"] = f.body["confirm"]
        a = slots
      case (2, 0, 5):
        down = drops
        if silent { return }
      default: fatalError("unknown request")
      }
      guard let b = answer(f, a).map({ Board.open(.map($0)) }) else { return }
      if late { out.append([0x08 | f.op + 1, 0, 0, 5, 0, UInt8(f.group), f.seq &- 1, f.id, 0xA1, 0x62, 0x72, 0x63, 3]) }  // refused: {"rc": 3}
      out += SmpFrame.pieces([(f.seq % 2) << 3 | f.op + 1, 0, UInt8(b.count >> 8), UInt8(b.count & 255), 0, UInt8(f.group), f.seq, f.id] + b, 20)
    }
    func notification(_ s: TimeInterval) throws -> [UInt8] {
      if !out.isEmpty { return out.removeFirst() }
      throw down ? SmpError.dropped : SmpError.timeout
    }
    var steps: String { asked.map { ($0.op, $0.group, $0.id) == (0, 1, 0) ? "r" : ($0.op, $0.group, $0.id) == (2, 1, 1) ? "u" : $0.group == 0 ? "R" : "t" }.joined() }
  }
  let parse: ([UInt8]) -> [UInt8]? = { b in b.count > 32 ? (try? SmpImage(b, sha256: sha256))?.hash : nil }
  func run(_ img: SmpImage = image, _ set: (Board) -> Void = { _ in }) -> (Board, String?, [Int]) {
    let b = Board(parse)
    set(b)
    var sent: [Int] = []
    let err = code { try SmpDfu(b).upgrade(img) { s, t in check(t, img.bin.count, "of the whole"); sent.append(s) } }
    return (b, err, sent)
  }

  // all of it
  var (b, err, sent) = run()
  check(err, nil, "an update")
  check(b.steps, "ruurtR", "state, upload, state again, trial, restart")
  check(b.flash, bin, "every byte of it")
  check(sent.last, bin.count, "progress to the end")
  check(b.raw[0], frames["image_state_read_req_v2"], "the first request, as the vector")
  check(b.asked[1].body["sha"], .bytes(image.fileSha), "the file's hash names the upload")
  check(b.asked[2].body.keys.sorted { $0.encoded.count < $1.encoded.count }, ["off", "data"], "later requests: only where and what")
  check(b.asked[4].body, ["hash": .bytes(image.hash), "confirm": false], "a trial, never for good")
  // an image of 100 KB, over the narrowest link and the widest
  var big = [UInt8](bin[..<32]) + (0..<100_003).map { UInt8(truncatingIfNeeded: $0 &* 31) }
  big.replaceSubrange(12..<16, with: Store.le(UInt32(100_003)))
  big += [0x07, 0x69, 40, 0, 0x10, 0, 32, 0] + sha256(big)
  let large = try SmpImage(big, sha256: sha256)
  let short = Board({ $0.count == big.count ? large.hash : nil })
  short.payload = 512
  try SmpDfu(short).upgrade(large) { _, _ in }
  check(short.flash == big, true, "100 KB arrived")
  check(short.pieces.count, short.asked.count, "one write a request where the link is wide")
  check(short.asked.count < 300, true, "near 350 B a request, not small ones")
  // MTU 23: the first request is the vector's, in the vector's writes
  (b, err, sent) = run { $0.payload = 20 }
  check(err, nil, "an update at MTU 23")
  check(b.raw[1], bytes(writes[0]["frame_hex"]), "the first upload at MTU 23, as the vector")
  check([[UInt8]](b.pieces[1...6]), (writes[0]["write_chunks_hex"] as! [String]).map { bytes($0) }, "and its writes")
  check(b.flash, bin, "every byte of it at MTU 23")
  // cut before, goes on
  (b, err, sent) = run { $0.sha = image.fileSha; $0.len = bin.count; $0.flash = [UInt8](bin[..<128]) }
  check(err, nil, "an update that was cut")
  check(sent.first, 128, "goes on where the recorder kept it")
  check(b.asked[2].body["off"], 128, "asked from there")
  check(b.flash, bin, "and is whole")
  // there already
  (b, err, _) = run { $0.second = ["slot": 1, "hash": .bytes(image.hash), "bootable": true] }
  check([err, b.steps], [nil, "rtR"], "in the second slot already: no upload")
  (b, err, _) = run { $0.second = ["slot": 1, "hash": .bytes(image.hash), "bootable": false] }
  check([err, b.steps], [nil, "ruurtR"], "there but not bootable: again")
  // on trial itself
  for flag in ["confirmed", "active"] as [Cbor] {
    (b, err, _) = run { $0.running[flag] = false }
    check([err, b.steps], ["not_confirmed", "r"], "the running firmware not \(flag): untouched")
  }
  // the last answer: match false ends it there; true or left out goes on
  for (name, want) in [("match_true", nil), ("match_false", "match_false"), ("match_omitted", nil)] as [(String, String?)] {
    let last = try SmpFrame.decode(frames["image_upload_final_rsp_v2_\(name)"]!).body
    (b, err, _) = run { $0.answer = { $1["off"]?.int == bin.count ? last : $1 } }
    check([err, b.steps], [want, want == nil ? "ruurtR" : "ruu"], "the last answer: \(name)")
  }
  // refused, in SMP's two ways
  for (name, rc) in [("image_upload_err_v1_rc", 3), ("image_upload_err_v2_group_err", 20), ("image_upload_err_v2_invalid_hash", 24)] {
    let no = try SmpFrame.decode(frames[name]!).body
    let board = Board(parse)
    board.answer = { $0.id == 1 ? no : $1 }
    do { try SmpDfu(board).upgrade(image) { _, _ in }; check(true, false, name) } catch let e as SmpError { check([e.rc, e.code == "rejected" ? 1 : 0], [rc, 1], name) }
    check(board.steps, "ru", "\(name): nothing after it")
  }
  for (at, steps) in [(0, "r"), (4, "ruurt"), (5, "ruurtR")] {
    (b, err, _) = run { x in x.answer = { x.asked.count == at + 1 ? ["rc": 10] : $1 } }
    check([err, b.steps], ["rejected", steps], "refused at request \(at)")
  }
  // not what was sent, in the second slot
  (b, err, _) = run { x in x.answer = { if $0.op == 0 { x.second?["hash"] = .bytes([1]) }; return $0.op == 0 ? x.slots : $1 } }
  check([err, b.steps], ["slot_mismatch", "ruur"], "another image in the second slot: no trial, no restart")
  (b, err, _) = run { x in x.answer = { $0.op == 0 ? ["images": .array([.map(x.running)])] : $1 } }
  check([err, b.steps], ["slot_mismatch", "ruur"], "nothing in the second slot")
  // the trial not taken, or taken for good
  for (k, bad) in [("pending", false), ("permanent", true)] as [(Cbor, Cbor)] {
    (b, err, _) = run { x in x.answer = { if ($0.op, $0.group, $0.id) == (2, 1, 0) { x.second?[k] = bad; return x.slots }; return $1 } }
    check([err, b.steps], ["not_pending", "ruurt"], "\(k) \(bad): no restart")
  }
  // offsets that lead nowhere
  (b, err, _) = run { $0.answer = { $0.id == 1 && $0.group == 1 ? ["off": 64] : $1 } }
  check(err, "bad_offset", "the same offset for ever")
  check(b.steps.count, 8, "given up after five")
  for off in [Cbor(bin.count + 1), -1, .null] {
    (b, err, _) = run { $0.answer = { $0.id == 1 && $0.group == 1 ? ["off": off] : $1 } }
    check([err, b.steps], ["bad_offset", "ru"], "offset \(off)")
  }
  // lost pieces: back to what the recorder has
  (b, err, _) = run { x in
    var lost = false
    x.payload = 20
    x.answer = { if $0.id == 1, $0.group == 1, x.flash.count == 64, !lost { lost = true; x.flash.removeLast(8); return ["off": 56] }; return $1 }
  }
  check([err, b.flash == bin ? "whole" : "not"], [nil, "whole"], "a piece lost is sent again")
  // late answers, silence, a link lost
  (b, err, _) = run { $0.late = true }
  check(err, nil, "answers to an earlier request are passed over")
  (b, err, _) = run { $0.answer = { $0.id == 1 ? nil : $1 } }
  check([err, b.steps], ["timeout", "ru"], "no answer")
  (b, err, _) = run { $0.silent = true }
  check(err, nil, "restarted before it answered")
  (b, err, _) = run { $0.drops = false }
  check(err, "dfuNoReboot", "answered but never restarted")
  // for good: only when asked outright
  let again = Board(parse)
  again.second = ["slot": 1, "hash": .bytes(image.hash), "bootable": true]
  try SmpDfu(again).mark(image.hash, confirm: true)
  check(again.asked[0].body, ["hash": .bytes(image.hash), "confirm": true], "confirm")
  print("smp vectors ok")
}

// Multi-device concurrency: cross-device live-first queue ordering, D3200 Wi-Fi hotspot mutex, and split MicKillRecovery launchPlan
do {
  let now: Int64 = 1_800_000_000_000
  let q = [
    URL(fileURLWithPath: "/q/\(now - 3_600_000)@D3200-AAAA.ogg"),
    URL(fileURLWithPath: "/q/\(now - 1_800_000)_g6_16000.ogg"),
    URL(fileURLWithPath: "/q/\(now - 10_000)_g6_16000.ogg"),
    URL(fileURLWithPath: "/q/\(now - 8_000)@LR-P1-BBBB.ogg"),
    URL(fileURLWithPath: "/q/\(now - 5_000)@D3200-AAAA.ogg"),
  ]
  let ordered = Store.prioritizeQueue(
    q,
    holdOf: { $0 == "D3200-AAAA" ? now - 15_000 : nil },
    liveFromOf: { $0 == "LR-P1-BBBB" ? now - 20_000 : nil },
    nowMs: now
  ).map(\.lastPathComponent)
  check(ordered, [
    "\(now - 10_000)_g6_16000.ogg",
    "\(now - 8_000)@LR-P1-BBBB.ogg",
    "\(now - 5_000)@D3200-AAAA.ogg",
    "\(now - 3_600_000)@D3200-AAAA.ogg",
    "\(now - 1_800_000)_g6_16000.ogg",
  ], "any device live pieces go ahead of any device backlog")

  // BeanWifiMutex: single hotspot lock across concurrent D3200 beans
  BeanWifiMutex.reset()
  check(BeanWifiMutex.holder(), nil, "wifi mutex initially free")
  check(BeanWifiMutex.tryAcquire("D3200-AAAA"), true, "first bean acquires wifi mutex")
  check(BeanWifiMutex.isBusyFor("D3200-BBBB"), true, "second bean sees mutex busy")
  check(BeanWifiMutex.tryAcquire("D3200-BBBB"), false, "second bean refused wifi mutex")
  BeanWifiMutex.release("D3200-BBBB")
  check(BeanWifiMutex.holder(), "D3200-AAAA", "non-owner cannot release wifi mutex")
  BeanWifiMutex.release("D3200-AAAA")
  check(BeanWifiMutex.tryAcquire("D3200-BBBB"), true, "second bean acquires after owner releases")
  BeanWifiMutex.reset()

  // Split MicKillRecovery.launchPlan: background BLE restoration decoupled from foreground mic recovery
  let bgBoth = MicKillRecovery.launchPlan(micEnabled: true, enabledBleDevices: ["D3200-AAAA", "LR-P1-BBBB"], hasCredentials: true, foreground: false)
  check(bgBoth.restoreBleDevices, ["D3200-AAAA", "LR-P1-BBBB"], "background launch restores all enabled BLE devices")
  check(bgBoth.micAction, .deferUntilForeground, "background launch defers mic recovery until foreground")

  let fgBoth = MicKillRecovery.launchPlan(micEnabled: true, enabledBleDevices: ["D3200-AAAA"], hasCredentials: true, foreground: true)
  check(fgBoth.restoreBleDevices, ["D3200-AAAA"], "foreground launch restores enabled BLE devices")
  check(fgBoth.micAction, .autoRecoverNow, "foreground launch auto-recovers mic concurrently")

  let noCred = MicKillRecovery.launchPlan(micEnabled: true, enabledBleDevices: ["D3200-AAAA"], hasCredentials: false, foreground: true)
  check(noCred.restoreBleDevices, [], "signed-out launch restores no BLE devices")
  check(noCred.micAction, .clearStale, "signed-out launch clears stale mic state")

  // P1-4: Stale 4h-old liveFrom marker + 4h-old D3200 offline backlog must NEVER preempt current phone mic live piece
  let fourHoursAgo = now - 4 * 3_600_000
  let beanBacklog = URL(fileURLWithPath: "/q/\(fourHoursAgo)" + "@" + "D3200-AAAA.ogg")
  let micNow = URL(fileURLWithPath: "/q/\(now - 5_000)_g6_16000.ogg")
  let p14 = Store.prioritizeQueue(
    [beanBacklog, micNow],
    holdOf: { _ in nil },
    liveFromOf: { $0 == "D3200-AAAA" ? fourHoursAgo - 60_000 : nil },
    nowMs: now
  ).map(\.lastPathComponent)
  check(p14, [micNow.lastPathComponent, beanBacklog.lastPathComponent], "stale 4h liveFrom never lets D3200 backlog preempt phone mic live")

  // P2: BeanWifiMutex lease prevents stale release
  BeanWifiMutex.reset()
  let lease = BeanWifiMutex.acquire("D3200-AAAA")
  check(lease != nil, true, "lease acquire succeeds")
  check(BeanWifiMutex.acquire("D3200-AAAA", lease: lease), lease, "same lease re-acquires idempotently")
  check(BeanWifiMutex.acquire("D3200-BBBB"), nil, "second bean blocked")
  BeanWifiMutex.release("D3200-AAAA", lease: "wrong-lease")
  check(BeanWifiMutex.holder(), "D3200-AAAA", "stale lease cannot release")
  BeanWifiMutex.release("D3200-AAAA", lease: lease)
  check(BeanWifiMutex.holder(), nil, "matching lease releases")
}

print("storecheck ok")
