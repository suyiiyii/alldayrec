// node --experimental-strip-types episodes.check.ts: Episode path routing, fragment guard, and webPerf normalization.
import assert from "node:assert/strict";
import { episodeTrackAt, episodeTracks } from "./src/lib/episodePlayback.ts";
import { convPath, isFragment, type EpisodeDetail, type Conversation } from "./src/lib/api.ts";
import { normalizeRoute } from "./src/lib/webPerf.ts";

// 1. Episode vs L1 conversation path routing
assert.equal(convPath("c20261020100000"), "/c/c20261020100000");
assert.equal(convPath("e20261020100000"), "/episode/e20261020100000");
assert.equal(convPath("custom-id", "episode"), "/episode/custom-id");

// 2. An L2 Episode is never folded as a timeline fragment even with short speech_s
const ep: Conversation = {
  id: "e20261020100000",
  kind: "episode",
  episode_id: "e20261020100000",
  start: "2026-10-20T10:00:00.000",
  end: "2026-10-20T10:40:00.000",
  participants: ["我", "Alex"],
  sentences: 10,
  speech_s: 30,
  member_count: 2,
  interruption_count: 1,
};
assert.equal(isFragment(ep), false, "L2 episode must never be folded as a fragment");

const shortL1: Conversation = {
  id: "c20261020100000",
  start: "2026-10-20T10:00:00.000",
  end: "2026-10-20T10:01:00.000",
  participants: ["我"],
  sentences: 2,
  speech_s: 30,
};
assert.equal(isFragment(shortL1), true, "short standalone L1 stays a fragment");
assert.equal(isFragment({ ...shortL1, summary: { ...shortL1.summary!, important_short: true } }), false,
  "a short exchange with evidence stays visible");

// 3. webPerf route templates & privacy redaction cover /episode/:id and /api/episode/:id(/unmerge)
assert.equal(normalizeRoute("/episode/e20261020100000"), "/episode/:id");
assert.equal(normalizeRoute("/api/episode/e20261020100000"), "/api/episode/:id");
assert.equal(normalizeRoute("/api/episode/e20261020100000/unmerge"), "/api/episode/:id/unmerge");

// The second part starts after midnight on another recorder. Never play a window across that switch.
const part = (id: string, source: string, start: string, end: string) => ({
  conv_id: id, device: source, start, end, rows: [{ id: "r", source, start, end, conv_id: id }],
});
const before = part("a", "mic-a", "2026-10-20T23:48:00", "2026-10-20T23:58:00");
const after = part("b", "mic-b", "2026-10-21T00:02:00", "2026-10-21T00:15:00");
function detail(segments: typeof before[], device: string | null): EpisodeDetail {
  return {
    ...ep, kind: "episode", episode_id: ep.id, status: "active", device,
    start: before.start, end: after.end, segments, rows: segments.flatMap((s) => s.rows),
    members: segments.map((s) => ({ id: s.conv_id, device: s.device, start: s.start, end: s.end, participants: [] })),
    cut_markers: [],
  };
}
for (const root of [null, "mic-a"]) {
  const plan = episodeTracks(detail([before, after], root));
  assert.equal(plan.whole, null);
  assert.equal(episodeTrackAt(plan, Date.parse(before.end)), undefined);
  assert.equal(episodeTrackAt(plan, Date.parse(before.start))?.to, Date.parse(before.end));
  assert.deepEqual(episodeTrackAt(plan, Date.parse(after.start), "b"), {
    device: "mic-b", from: Date.parse(after.start), to: Date.parse(after.end), member: "b",
  });
  assert.equal(episodeTrackAt(plan, Date.parse(after.start))?.device, "mic-b");
}
const conflict = episodeTracks(detail([before, { ...after, device: "mic-a" }], null));
assert.equal(episodeTrackAt(conflict, Date.parse(after.start), "b"), undefined);
const overlap = episodeTracks(detail([before, { ...after, start: before.start }], null));
assert.equal(episodeTrackAt(overlap, Date.parse(before.start)), undefined);
assert.equal(episodeTrackAt(overlap, Date.parse(before.start), "b")?.device, "mic-b");
const same = episodeTracks(detail([before, part("b", "mic-a", after.start, after.end)], "mic-a"));
assert.deepEqual(same.whole, { device: "mic-a", from: Date.parse(before.start), to: Date.parse(after.end) });
console.log("episodes check ok: routing, privacy, fragments and per-recorder playback");
