import assert from "node:assert/strict";
import type { Conversation } from "./src/lib/api.ts";
import { foldRecordings, invalidateRecording } from "./src/lib/recordings.ts";
const card = (id: string, ...peers: string[]): Conversation =>
  ({ id, start: "", end: "", device: id, participants: [], sentences: 20,
    other_recordings: peers.map((device) => ({ id: device, device })) });
const [a, b, c, d] = [card("a", "b"), card("b", "a", "c"), card("c", "b"), card("d")];
const first = [a, d];
assert.deepEqual(foldRecordings(first), first);
const joined = [...first, b, c];
assert.deepEqual(foldRecordings(joined), [a, d, c]); // no transitive collapse
assert.equal(joined.length, 4);
assert.deepEqual(foldRecordings([b, a, c]), [b]);
assert.deepEqual(a.other_recordings, [{ id: "b", device: "b" }]);
invalidateRecording(joined, "b");
assert.deepEqual(foldRecordings(joined), joined);
assert.deepEqual(a.other_recordings, []);
assert.equal(b.other_recordings, undefined);
