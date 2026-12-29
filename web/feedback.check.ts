import assert from "node:assert/strict";
import { approvedCopy, checkPolicy, previewCopy } from "./src/lib/feedback.ts";

const recipient = checkPolicy({ mode: "text", purpose: "recognition_review_v1", retention_days: 7, grant: "once" });
const local = checkPolicy({ mode: "local" });
const row = { id: "row", speaker: "S1", text: "Example line", source: "recorder", start: "09:00" };
const textOnly = previewCopy("  Cut off  ", row.text, false);
const withLine = previewCopy("Wrong word", row.text, true);
assert.deepEqual(textOnly, { note: "Cut off" });
assert.deepEqual(withLine, { note: "Wrong word", sentence: "Example line" });
assert.equal(previewCopy("  ", row.text, true), null);
assert.equal(previewCopy("Wrong word", undefined, true), null);
assert.equal(previewCopy("Wrong word", "x".repeat(4001), true), null);
assert.equal(approvedCopy(recipient, withLine, false), null);
assert.equal(approvedCopy(local, withLine, true), null);
assert.deepEqual(approvedCopy(recipient, textOnly, true), { grant: "once", consent: true, note: "Cut off" });
assert.deepEqual(approvedCopy(recipient, { ...row, ...withLine! }, true),
  { grant: "once", consent: true, note: "Wrong word", sentence: "Example line" });
for (const bad of [{ mode: "unknown" }, { ...recipient, purpose: "other" }, { ...recipient, retention_days: 0 }])
  assert.throws(() => checkPolicy(bad as typeof recipient));
console.log("recognition feedback preview and disclosure checks passed");
