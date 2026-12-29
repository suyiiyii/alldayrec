import assert from "node:assert/strict";
import { timelineDays } from "./src/lib/timelineDays.ts";
import type { Conversation } from "./src/lib/api.ts";

const night: Conversation = {
  id: "c-night", start: "2026-12-31T23:40:00.000", end: "2027-01-01T00:05:00.000",
  sentences: 12, speech_s: 75, participants: [],
};
const [next, prev] = timelineDays([night], true);
assert.equal(next.day, "2027-01-01");
assert.equal(next.convs.length, 0);
assert.equal(next.continuing[0], night);
assert.equal(prev.convs[0], night);
assert.equal(timelineDays([night], false).length, 1);
assert.equal(timelineDays([night], true, "2026-12-31").length, 1);
assert.equal(timelineDays([{ ...night, end: "2027-01-01T00:00:00.000" }], true).length, 1);
const ep = { ...night, id: "e-test", kind: "episode" as const };
const other = { ...night, id: "new", start: "2027-01-01T00:05:00.000" };
const days = timelineDays([other, ep], true);
assert.deepEqual(days[0].convs, [other]);
assert.deepEqual(days[0].continuing, [ep]);
assert.equal(timelineDays([{ ...night, end: "2027-01-01T00:00:00.000+08:00" }], true).length, 1);
const duplicate = { ...other, other_recordings: [{ id: night.id, device: "phone" }] };
assert.deepEqual(timelineDays([duplicate, night], true)[0].continuing, []);

const local = { ...night, start_local: "2027-01-01T08:40:00+09:00", end_local: "2027-01-01T09:05:00+09:00" };
const [localDay, extra] = timelineDays([local], true);
assert.equal(localDay.day, "2027-01-01");
assert.equal(localDay.convs[0]?.start, night.start, "pagination and playback retain the source clock");
assert.equal(localDay.convs[0]?.id, night.id);
assert.equal(extra, undefined);
const midnight = { ...local, end_local: "2027-01-02T00:00:00.000+09:00" };
assert.equal(timelineDays([midnight], true).length, 1);
const ongoing = { ...midnight, end_local: "2027-01-02T00:00:01.000+09:00" };
assert.equal(timelineDays([ongoing], true)[0]?.continuing[0], ongoing);
