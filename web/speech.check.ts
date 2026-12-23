/// <reference types="node" />
// A name clue is not necessarily the candidate's voice. Keep the audio, name
// and affected line count tied to the conversation that supplied the quote.
import assert from "node:assert/strict";
import { matchSpeech, speechClip, type NameQuote, type SpeechSource } from "./src/lib/speech.ts";

const row = (n: number, speaker: string, text: string) => ({
  id: `row-${n}`,
  start: `2026-01-01T10:00:0${n}`,
  end: `2026-01-01T10:00:0${n + 1}`,
  speaker,
  text,
});
const call = row(1, "我", "Alex, ready?");
const reply = row(3, "S1", "Let's go.");
const hint: NameQuote = {
  conv: "c1",
  at: call.start,
  label: "S1",
  quote: call.text,
  kind: "addressed",
};
const c: SpeechSource = {
  id: "c1",
  device: "mic",
  rows: [
    call,
    row(2, "S?", "..."),
    { ...reply, source: "other" },
    reply,
    row(4, "S1", ""),
    row(5, "S2", "OK."),
  ],
};
const match = matchSpeech(c, hint, "Alex")!;
assert.equal(match.quote.speaker, "我");
assert.equal(match.candidate?.start, reply.start);
assert.equal(match.candidate?.end, reply.end);
assert.equal(match.candidate?.source, "mic");
assert.equal(match.review?.count, 2, "rename also covers empty text, only on the right device");
assert.deepEqual(
  match.context.map((r) => r.id),
  ["row-1", "row-2", "row-3", "row-5"],
);
assert.equal(match.candidate, match.context[2]);
const clip = speechClip(match.candidate!)!;
assert.notEqual(clip.id, speechClip({ ...match.candidate!, source: "other" })?.id);
assert.equal(match.candidate?.id, reply.id, "playback does not change the transcript id");
assert.equal(matchSpeech(c, { ...hint, kind: "self" }, "Alex"), undefined);
assert.equal(matchSpeech(c, { ...hint, label: "S2" }, "Alex")?.candidate, undefined);
assert.equal(matchSpeech({ ...c, rows: [call, call, reply] }, hint, "Alex"), undefined);
assert.equal(matchSpeech({ ...c, id: "changed" }, hint, "Alex"), undefined);
const legacy = matchSpeech({ ...c, device: null, rows: [call, reply] }, hint, "Alex")!;
assert.equal(legacy.review?.count, 1);
assert.equal(legacy.candidate?.text, reply.text);
assert.equal(speechClip(legacy.quote), undefined);
assert.equal(speechClip(legacy.candidate!), undefined);
for (const end of [reply.start, "bad", "2026-01-01T10:02:04"]) {
  const badTime = matchSpeech({ ...c, rows: [call, { ...reply, end }] }, hint, "Alex")!;
  assert.equal(badTime.review?.count, 1);
  assert.equal(speechClip(badTime.candidate!), undefined);
}
assert.equal(
  matchSpeech({ ...c, rows: [call, { ...reply, source: "other" }] }, hint, "Alex")?.candidate,
  undefined,
);
assert.equal(matchSpeech(c, { ...hint, quote: "Alex" }, "Alex"), undefined);
assert.equal(matchSpeech(c, { ...hint, at: reply.start }, "Alex"), undefined);
assert.equal(matchSpeech(c, { ...hint, label: "" }, "Alex"), undefined);
const self = { ...call, speaker: "S1", text: "I'm Alex." };
const previous = row(0, "S1", "Hello!");
const intro = matchSpeech(
  { ...c, rows: [previous, self, reply] },
  { ...hint, kind: "self", quote: self.text },
  "Alex",
)!;
assert.equal(intro.candidate, intro.quote);
assert.deepEqual(
  intro.context.map((r) => r.id),
  [previous.id, self.id, reply.id],
);
const mention = row(4, "我", "This is Alex.");
const referred = matchSpeech(
  { ...c, rows: [previous, row(2, "S2", "Hi!"), mention] },
  { ...hint, kind: "referred", at: mention.start, quote: mention.text },
  "Alex",
)!;
assert.equal(referred.candidate, referred.context[0]);
assert.equal(referred.quote, referred.context[2]);
assert.deepEqual(
  referred.context.map((r) => r.id),
  [previous.id, "row-2", mention.id],
);
// Even with the same evidence id and the same number of lines, a change in
// the candidate or another affected row must invalidate the prior review.
const revision = (rows: SpeechSource["rows"]) =>
  matchSpeech({ ...c, rows }, hint, "Alex")?.review?.revision;
assert.equal(revision(c.rows.slice()), match.review?.revision);
assert.notEqual(
  revision(c.rows.map((r) => (r === reply ? { ...r, text: "Changed" } : r))),
  match.review?.revision,
);
assert.notEqual(
  revision(c.rows.map((r) => (r.id === "row-4" ? { ...r, id: "replacement" } : r))),
  match.review?.revision,
);
assert.notEqual(revision([...c.rows, row(6, "S1", "")]), match.review?.revision);
const media = {
  conversation: c.id,
  status: "done" as const,
  media_spans: [{ from: reply.start, to: reply.end }],
};
assert.equal(matchSpeech({ ...c, summary: media }, hint, "Alex")?.candidate, undefined);

// History uses the speaker's exact label, device and the stored 100-character prefix.
const line = { ...reply, speaker: "Alex", source: "mic", text: "⭐".repeat(99) + "🟢 end" };
const next = row(5, "S2", "OK.");
const history = { id: c.id, rows: [call, line, next] };
const entry = { conv: c.id, at: line.start, quote: Array.from(line.text).slice(0, 100).join("") };
const direct = matchSpeech(history, entry, "Alex")!;
assert.equal(direct.quote.text, line.text);
assert.equal(direct.quote.source, "mic");
assert.deepEqual(
  direct.context.map((r) => r.id),
  [call.id, line.id, next.id],
);
const oldDirect = matchSpeech(
  { ...history, rows: [call, { ...line, source: undefined }, next] },
  entry,
  "Alex",
)!;
assert.equal(oldDirect.context.length, 3);
assert.equal(speechClip(oldDirect.quote), undefined);
assert.equal(matchSpeech(history, entry, "S1"), undefined);
assert.equal(matchSpeech({ ...history, device: "other" }, entry, "Alex"), undefined);
assert.equal(matchSpeech({ ...history, summary: media }, entry, "Alex"), undefined);
console.log("speech ok");
