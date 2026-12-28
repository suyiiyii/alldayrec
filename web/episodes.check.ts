// node --experimental-strip-types episodes.check.ts: Episode path routing, fragment guard, and webPerf normalization.
import assert from "node:assert/strict";
import { convPath, isFragment, type Conversation } from "./src/lib/api.ts";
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

// 3. webPerf route templates & privacy redaction cover /episode/:id and /api/episode/:id(/unmerge)
assert.equal(normalizeRoute("/episode/e20261020100000"), "/episode/:id");
assert.equal(normalizeRoute("/api/episode/e20261020100000"), "/api/episode/:id");
assert.equal(normalizeRoute("/api/episode/e20261020100000/unmerge"), "/api/episode/:id/unmerge");

console.log("episodes check ok: path routing, fragment guard, and webPerf normalization");
