// node --experimental-strip-types track.check.ts: the conversation player's windows and lookups (src/lib/track.ts)
import assert from "node:assert/strict";
import {
  clock,
  foldShare,
  isoLocal,
  OTHER_SHARE,
  rowAt,
  talkShare,
  WINDOW,
  windowAsk,
  windowLen,
  windowStart,
} from "./src/lib/track.ts";

const from = Date.parse("2026-10-24T09:30:00");
assert.equal(isoLocal(from), "2026-10-24T09:30:00.000");
assert.equal(isoLocal(Date.parse("2026-10-24T23:59:59.250")), "2026-10-24T23:59:59.250");

// windows from the anchor: 10 s, 30 s, then 110 s each, back to back
assert.deepEqual([0, 1, 2, 3].map(windowStart), [0, 10_000, 40_000, 150_000]);
assert.deepEqual([0, 1, 2, 3].map(windowLen), [10_000, 30_000, WINDOW, WINDOW]);
// 180 s: 10 + 30 + 110 and a 30 s tail, each asked 0.2 s inside its ends, none over the server's 120 s
const to = from + 180_000;
assert.deepEqual(windowAsk(from, to, 0), ["2026-10-24T09:30:00.200", "2026-10-24T09:30:09.800"].map((s) => new Date(s).toISOString()));
assert.deepEqual(windowAsk(from, to, 1), ["2026-10-24T09:30:10.200", "2026-10-24T09:30:39.800"].map((s) => new Date(s).toISOString()));
assert.deepEqual(windowAsk(from, to, 2), ["2026-10-24T09:30:40.200", "2026-10-24T09:32:29.800"].map((s) => new Date(s).toISOString()));
assert.deepEqual(windowAsk(from, to, 3), ["2026-10-24T09:32:30.200", "2026-10-24T09:32:59.800"].map((s) => new Date(s).toISOString()));
assert.equal(windowAsk(from, to, 4), null);
assert.equal(windowAsk(from, from + 40_000 + 300, 2), null); // a 0.3 s tail is not asked for
assert.ok(WINDOW - 400 <= 120_000);

const starts = [10, 20, 30];
assert.deepEqual([5, 10, 15, 30, 99].map((ms) => rowAt(starts, ms)), [-1, 0, 0, 2, 2]);
assert.equal(rowAt([], 5), -1);

const T = (s: number) => `2026-10-24T09:30:${String(s).padStart(2, "0")}`;
assert.deepEqual(
  talkShare([
    { speaker: "我", start: T(0), end: T(1) },
    { speaker: "同事A", start: T(1), end: T(4) },
    { start: T(4), end: T(9) }, // no speaker: not counted
  ]),
  [
    { who: "同事A", share: 0.75 },
    { who: "我", share: 0.25 },
  ],
);
assert.deepEqual(talkShare([]), []);

// the share card: anonymous labels under 3% fold into one trailing 其他; named speakers stay at every share,
// and so do anonymous labels at 3% or more
assert.equal(OTHER_SHARE, 0.03);
const before = [
  { who: "我", share: 0.5 },
  { who: "同事A", share: 0.3 },
  { who: "S12", share: 0.12 },
  { who: "S2", share: 0.03 },
  { who: "同事B", share: 0.02 },
  { who: "S3", share: 0.02 },
  { who: "S?", share: 0.01 },
];
const after = foldShare(before);
assert.deepEqual(after.slice(0, 5), before.slice(0, 5));
assert.equal(after.length, 6);
assert.ok("other" in after[5] && after[5].other === 2 && after[5].share > 0.029 && after[5].share < 0.031);
assert.ok(Math.abs(after.reduce((a, b) => a + b.share, 0) - before.reduce((a, b) => a + b.share, 0)) < 1e-12);
// one hidden speaker still folds, and the threshold itself stays
assert.deepEqual(
  foldShare([
    { who: "S2", share: 0.971 },
    { who: "S1", share: 0.029 },
  ]),
  [
    { who: "S2", share: 0.971 },
    { other: 1, share: 0.029 },
  ],
);
assert.deepEqual(
  foldShare([
    { who: "我", share: 0.97 },
    { who: "S2", share: 0.03 },
  ]),
  [
    { who: "我", share: 0.97 },
    { who: "S2", share: 0.03 },
  ],
);
// nothing to hide: no 其他 row
assert.deepEqual(
  foldShare([
    { who: "我", share: 0.98 },
    { who: "同事A", share: 0.01 },
  ]),
  [
    { who: "我", share: 0.98 },
    { who: "同事A", share: 0.01 },
  ],
);
assert.deepEqual(foldShare([]), []);

assert.deepEqual([0, 83_400, 600_000, 3_723_000].map(clock), ["0:00", "1:23", "10:00", "1:02:03"]);
console.log("track ok");
