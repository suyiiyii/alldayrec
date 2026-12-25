// node --experimental-strip-types web/todos.check.ts: an automatic mark undone on a page stays hidden there; a later
// one on the same todo (a newer sentence closed it again) shows, it is another mark; so does another todo's on the
// same sentence.
import assert from "node:assert/strict";
import type { AutoMark, TodoGate } from "./src/lib/api.ts";
import { autoUndone, gateReasonKey, isFolded, restoredOf, setRestored, showGateReason, undoAuto } from "./src/lib/todos.ts";

const calls: string[] = [];
globalThis.fetch = async (url, init) => {
  calls.push(`${init?.method} ${String(url)}`);
  return new Response(null, { status: 200 });
};
const mark = (at: string, judged: string): AutoMark => ({
  kind: "done",
  reason: "r",
  conv: "c1",
  at,
  sentence: `s-${at}`,
  judged_at: judged,
});
const first = mark("2026-11-03T10:00:01.000", "2026-11-03T11:00:00");
await undoAuto("c0:t1", first);
assert.deepEqual(calls, ["DELETE /api/todos/c0%3At1/auto"]);
assert.ok(autoUndone("c0:t1", first), "undone: hidden at once");
assert.ok(
  !autoUndone("c0:t1", mark("2026-11-05T10:00:01.000", "2026-11-05T11:00:00")),
  "closed again later: shown",
);
assert.ok(!autoUndone("c0:t2", { ...first }), "another todo closed by the same sentence: shown");
assert.ok(!autoUndone("c0:t1", null));

// Folded todo & restore / undo flow (todo_gate = "on" only)
const foldedGate: TodoGate = {
  decision: "fold",
  horizon: "immediate",
  status: "open",
  audience: "human",
  relation: "me",
  specificity: "concrete",
  reason: "当场顺手动作",
  restored: false,
};
const keptGate: TodoGate = { decision: "keep", horizon: "deferred", status: "open", audience: "human", relation: "me", specificity: "concrete" };
const itemFolded = { id: "c0:f1", gate: foldedGate };
const itemKept = { id: "c0:k1", gate: keptGate };
const itemLegacy = { id: "c0:old" };

assert.equal(isFolded(itemFolded, false), false, "gate off/shadow never folds");
assert.equal(isFolded(itemFolded, true), true, "gate on folds decision=fold");
assert.equal(isFolded(itemKept, true), false, "decision=keep stays visible");
assert.equal(isFolded(itemLegacy, true), false, "un-gated historical todo stays visible");
assert.equal(restoredOf(itemFolded), false);

await setRestored("c0:f1", true);
assert.equal(calls.at(-1), "PUT /api/todos/c0%3Af1/restore");
assert.equal(restoredOf(itemFolded), true);
assert.equal(isFolded(itemFolded, true), false, "restored todo moves back to main list");

await setRestored("c0:f1", false);
assert.equal(calls.at(-1), "DELETE /api/todos/c0%3Af1/restore");
assert.equal(restoredOf(itemFolded), false);
assert.equal(isFolded(itemFolded, true), true, "undone restore folds it again");

// Reason keys cover L0 rules and 5-dim categories
assert.equal(gateReasonKey({ decision: "fold", l0_rule: "l0_due_now" }), "conv.gate.l0DueNow");
assert.equal(gateReasonKey({ decision: "fold", l0_rule: "l0_same_conv_dup" }), "conv.gate.l0SameConvDup");
assert.equal(gateReasonKey({ decision: "fold", l0_rule: "l0_cross_conv_repeat" }), "conv.gate.l0CrossConvRepeat");
assert.equal(gateReasonKey({ decision: "fold", audience: "ai_command" }), "conv.gate.aiOrMedia");
assert.equal(gateReasonKey({ decision: "fold", status: "closed_or_state" }), "conv.gate.closed");
assert.equal(gateReasonKey({ decision: "fold", relation: "third_party" }), "conv.gate.thirdParty");
assert.equal(gateReasonKey({ decision: "fold", horizon: "immediate" }), "conv.gate.immediate");
assert.equal(gateReasonKey({ decision: "fold", specificity: "vague" }), "conv.gate.vague");

// L0 rules never show duplicate stored reason prose (even after switching UI language zh <-> en)
assert.equal(showGateReason({ decision: "fold", l0_rule: "l0_due_now", reason: "即时动作" }, "Immediate"), false);
assert.equal(showGateReason({ decision: "fold", horizon: "immediate", reason: "当场顺手动作" }, "即时动作"), true);
assert.equal(showGateReason({ decision: "fold", horizon: "immediate", reason: "即时动作" }, "即时动作"), false);

console.log("todos ok");
