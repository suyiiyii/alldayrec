import assert from "node:assert/strict";
import type { Conversation, Due, Speaker } from "./src/lib/api.ts";
import {
  MAX_ENTRY_BYTES,
  SNAPSHOT_PREFIX,
  clearAllSnapshots,
  clearTimelineSnapshot,
  readCookie,
  readSpeakersSnapshot,
  readTimelineSnapshot,
  slimConversation,
  slimSpeaker,
  snapshotKey,
  writeSpeakersSnapshot,
  writeTimelineSnapshot,
  type StorageLike,
} from "./src/lib/snapshot.ts";

function memoryStorage(quotaBytes = Infinity): StorageLike & { map: Map<string, string> } {
  const map = new Map<string, string>();
  return {
    map,
    get length() {
      return map.size;
    },
    key(i: number) {
      return [...map.keys()][i] ?? null;
    },
    getItem(k: string) {
      return map.get(k) ?? null;
    },
    setItem(k: string, v: string) {
      let total = v.length;
      for (const [ek, ev] of map) if (ek !== k) total += ev.length;
      if (total > quotaBytes) throw new Error("QuotaExceededError");
      map.set(k, v);
    },
    removeItem(k: string) {
      map.delete(k);
    },
  };
}

function sampleConv(i: number, extraSummary = "short gist"): Conversation {
  return {
    id: `c202612271000${String(i).padStart(2, "0")}`,
    start: `2026-12-27T10:${String(i % 60).padStart(2, "0")}:00`,
    end: `2026-12-27T10:${String((i + 1) % 60).padStart(2, "0")}:00`,
    participants: ["我", "Alice"],
    sentences: 12,
    speech_s: 95,
    device: "Rec-01",
    standby: ["Rec-02"],
    hits: [
      { id: "s1", start: "2026-12-27T10:00:01", end: "2026-12-27T10:00:05", text: "huge transcript hit", spans: [[0, 4]] },
    ],
    summary: {
      conversation: `c202612271000${String(i).padStart(2, "0")}`,
      status: "done",
      title: `Meeting ${i}`,
      summary: extraSummary,
      media_share: 0.1,
      people: [{ who: "Alice", points: ["long detailed point that must be stripped"] }],
      topics: [{ at: null, title: "Topic A", points: ["detail"] }],
      todos: [{ at: null, text: "todo detail", quote: "verbatim transcript quote" }],
      decisions: [{ at: null, text: "decision detail", quote: "quote" }],
      media_spans: [{ from: "2026-12-27T10:00:00", to: "2026-12-27T10:01:00" }],
      place: { label: "office", detail: "Room 101" },
    },
  };
}

function sampleDue(i: number): Due {
  return {
    id: `t${i}`,
    conv: `c${i}`,
    text: `Follow up task ${i}`,
    short: "stale summary",
    revised: true,
    due: "今天",
    due_date: "2026-12-27",
    age_days: 0,
    stale: false,
    title: `Meeting ${i}`,
    quote: "must not be stored in snapshot",
    sources: [{ id: `t${i}`, conv: `c${i}`, start: "2026-12-27T10:00:00", quote: "also stripped" }],
  };
}

function sampleSpeaker(i: number): Speaker {
  return {
    id: `g${i}`,
    name: `Person ${i}`,
    count: 5,
    speech_s: 300,
    last: "2026-12-27T10:00:00",
    samples: [
      {
        conv: `c${i}`,
        label: "S1",
        start: "2026-12-27T10:00:00",
        title: `Chat ${i}`,
        clip: `/api/voice-clip/g${i}`,
        clip_start: "2026-12-27T10:00:01",
        clip_end: "2026-12-27T10:00:09",
        clip_text: "sensitive voice clip transcript must not be cached",
        points: ["detailed point must not be cached"],
      },
    ],
    co: ["Bob"],
    called: [{ name: "P", n: 2 }],
    suggested: [
      { id: "g99", score: 0.9, count: 1, speech_s: 20, last: null, samples: [], co: [], called: [] },
    ],
  };
}

// 1. Cookie parsing
assert.equal(readCookie("foo=1; lr_scope=abcd1234ef567890; bar=2", "lr_scope"), "abcd1234ef567890");
assert.equal(readCookie("foo=1", "lr_scope"), "");

// 2. Round-trip timeline snapshot & strict field stripping (no audio / transcripts / detail fields)
const storage = memoryStorage();
const envA = { origin: "https://server-a.example", cookie: "lr_scope=acctA111122223333", storage };
const ok = writeTimelineSnapshot(
  { items: [sampleConv(1, "x".repeat(400))], tags: [["work", 3]], due: [sampleDue(1)] },
  envA,
);
assert.equal(ok, true);
const gotA = readTimelineSnapshot(envA);
assert.ok(gotA);
assert.equal(gotA.items.length, 1);
assert.equal(gotA.items[0].summary?.title, "Meeting 1");
assert.equal(gotA.items[0].summary?.summary?.length, 240, "long summary gist is bounded");
assert.equal(gotA.items[0].hits, undefined, "search hits / transcript excerpts stripped");
assert.equal(gotA.items[0].summary?.people, undefined, "summary detail people stripped");
assert.equal(gotA.items[0].summary?.topics, undefined, "summary detail topics stripped");
assert.equal(gotA.items[0].summary?.todos, undefined, "summary detail todos stripped");
assert.equal(gotA.items[0].summary?.place, undefined, "summary detail place stripped");
assert.equal(gotA.due[0].revised, true, "a manual edit must keep its provenance in the preview");
assert.equal(gotA.due[0].short, undefined, "a manual edit supersedes stale recap wording");
assert.equal(gotA.due[0].quote, undefined, "todo verbatim quote stripped");
assert.equal(gotA.due[0].sources, undefined, "todo sources stripped");

// 3. Speakers snapshot strips audio clips, clip_text, points, suggested
const okSp = writeSpeakersSnapshot({ cards: [sampleSpeaker(1)], names: ["Person 1"], others: 2 }, envA);
assert.equal(okSp, true);
const spA = readSpeakersSnapshot(envA);
assert.ok(spA);
assert.equal(spA.cards[0].samples[0].title, "Chat 1");
assert.equal(spA.cards[0].samples[0].clip, undefined, "audio clip url stripped");
assert.equal(spA.cards[0].samples[0].clip_text, undefined, "clip transcript stripped");
assert.deepEqual(spA.cards[0].samples[0].points, [], "sample points stripped");
assert.deepEqual(spA.cards[0].suggested, [], "suggested groups stripped");
assert.equal(slimConversation(sampleConv(2)).device, undefined);
assert.equal(slimSpeaker(sampleSpeaker(2)).co.length, 0);

// 4. Account isolation on the SAME server: switching lr_scope returns null AND purges Account A's snapshots
const envB = { origin: "https://server-a.example", cookie: "lr_scope=acctB999988887777", storage };
assert.equal(readTimelineSnapshot(envB), null, "account B must never read account A timeline");
assert.equal(readSpeakersSnapshot(envB), null, "account B must never read account A speakers");
assert.equal(
  storage.getItem(snapshotKey("https://server-a.example", "acctA111122223333", "timeline")),
  null,
  "switching account automatically purges old account snapshot",
);
assert.equal(
  storage.getItem(snapshotKey("https://server-a.example", "acctA111122223333", "speakers")),
  null,
  "switching account automatically purges old speakers snapshot",
);

// 5. Server isolation: same account cookie on a different server origin is isolated
writeTimelineSnapshot({ items: [sampleConv(3)], tags: [], due: [] }, envB);
const envOtherServer = { origin: "https://server-b.example", cookie: "lr_scope=acctB999988887777", storage };
assert.equal(readTimelineSnapshot(envOtherServer), null, "different server origin must not read server A snapshot");

// 6. Missing lr_scope (unverified session) neither reads nor writes snapshots
const envNoCookie = { origin: "https://server-a.example", cookie: "", storage };
assert.equal(writeTimelineSnapshot({ items: [sampleConv(4)], tags: [], due: [] }, envNoCookie), false);
assert.equal(readTimelineSnapshot(envNoCookie), null);

// 7. clearAllSnapshots wipes all snapshots but preserves unrelated localStorage keys (e.g. lang)
const storage2 = memoryStorage();
storage2.setItem("lang", "zh");
const envC = { origin: "https://server-a.example", cookie: "lr_scope=acctC123456789012", storage: storage2 };
writeTimelineSnapshot({ items: [sampleConv(5)], tags: [], due: [] }, envC);
writeSpeakersSnapshot({ cards: [sampleSpeaker(5)], names: ["Person 5"], others: 0 }, envC);
clearAllSnapshots({ storage: storage2 });
assert.equal(storage2.getItem("lang"), "zh", "non-snapshot preferences are preserved");
assert.equal(
  [...storage2.map.keys()].filter((k) => k.startsWith(SNAPSHOT_PREFIX)).length,
  0,
  "all snapshot entries removed",
);

// 8. clearTimelineSnapshot clears only timeline
writeTimelineSnapshot({ items: [sampleConv(6)], tags: [], due: [] }, envC);
writeSpeakersSnapshot({ cards: [sampleSpeaker(6)], names: ["Person 6"], others: 0 }, envC);
clearTimelineSnapshot(envC);
assert.equal(readTimelineSnapshot(envC), null);
assert.ok(readSpeakersSnapshot(envC), "speakers snapshot intact");

// 9. Size cap enforcement trims tail items so serialized snapshot stays within maxBytes
const bigList = Array.from({ length: 30 }, (_, i) => sampleConv(i, "A".repeat(220)));
const storage3 = memoryStorage();
const envCap = { origin: "https://server-a.example", cookie: "lr_scope=acctD123456789012", storage: storage3 };
assert.equal(writeTimelineSnapshot({ items: bigList, tags: [], due: [] }, envCap, 2048), true);
const rawCapped = storage3.getItem(snapshotKey("https://server-a.example", "acctD123456789012", "timeline"))!;
assert.ok(rawCapped.length <= 2048, `capped snapshot must fit within budget (got ${rawCapped.length})`);
const parsedCapped = readTimelineSnapshot(envCap)!;
assert.ok(parsedCapped.items.length >= 1 && parsedCapped.items.length < 30, "trimmed tail items to fit cap");
assert.equal(parsedCapped.items[0].id, bigList[0].id, "kept newest items first");

// 10. QuotaExceededError and corrupt JSON fail safely without throwing
const fullStorage = memoryStorage(10);
assert.equal(
  writeTimelineSnapshot({ items: [sampleConv(7)], tags: [], due: [] }, { ...envC, storage: fullStorage }),
  false,
);
storage3.setItem(snapshotKey("https://server-a.example", "acctD123456789012", "timeline"), "{corrupt");
assert.equal(readTimelineSnapshot(envCap), null);
assert.equal(
  storage3.getItem(snapshotKey("https://server-a.example", "acctD123456789012", "timeline")),
  null,
  "corrupt snapshot entry cleaned up on read",
);
assert.ok(MAX_ENTRY_BYTES >= 32 * 1024);

// 11. Episode SWR snapshot preserves folded-card identity & Episode due metadata while stripping detail fields
const epConv: Conversation = {
  ...sampleConv(8, "Unified episode summary"),
  id: "e20261227100000-01",
  kind: "episode",
  episode_id: "e20261227100000-01",
  member_count: 2,
  interruption_count: 1,
  member_ids: ["c20261227100000", "c20261227101500"],
  cut_markers: [
    {
      kind: "interruption",
      after_conv: "c20261227100000",
      before_conv: "c20261227101500",
      from: "2026-12-27T10:10:00",
      to: "2026-12-27T10:13:00",
      duration_s: 180,
      conv_id: "c20261227101000",
      title: "Delivery call",
    },
  ],
};
const epDue: Due = {
  ...sampleDue(8),
  conv: "e20261227100000-01",
  episode_id: "e20261227100000-01",
  source_conv: "c20261227100000",
};
const storageEp = memoryStorage();
const envEp = { origin: "https://server-a.example", cookie: "lr_scope=acctE123456789012", storage: storageEp };
assert.equal(writeTimelineSnapshot({ items: [epConv], tags: [], due: [epDue] }, envEp), true);
const gotEp = readTimelineSnapshot(envEp);
assert.ok(gotEp);
assert.equal(gotEp.items[0].id, "e20261227100000-01");
assert.equal(gotEp.items[0].kind, "episode");
assert.equal(gotEp.items[0].episode_id, "e20261227100000-01");
assert.equal(gotEp.items[0].member_count, 2);
assert.equal(gotEp.items[0].interruption_count, 1);
assert.deepEqual(gotEp.items[0].member_ids, ["c20261227100000", "c20261227101500"]);
assert.equal(gotEp.items[0].cut_markers, undefined, "episode detail cut_markers stripped from snapshot");
assert.equal(gotEp.due[0].episode_id, "e20261227100000-01");
assert.equal(gotEp.due[0].source_conv, "c20261227100000");


const raw = sampleConv(3);
const local = { start_local: "2026-12-28T00:03:00+14:00", end_local: "2026-12-28T00:04:00+14:00" };
const saved = slimConversation({ ...raw, ...local });
assert.equal(saved.start, raw.start);
assert.equal(saved.start_local, local.start_local);
assert.equal(saved.end_local, local.end_local);
console.log("snapshot.check.ts: all assertions passed");
