// node --experimental-strip-types web/todos.check.ts: an automatic mark undone on a page stays hidden there; a later
// one on the same todo (a newer sentence closed it again) shows, it is another mark; so does another todo's on the
// same sentence.
import assert from "node:assert/strict";
import type { AutoMark, Due, TodoGate } from "./src/lib/api.ts";
import {
  autoUndone, bulkLimit, dismissEarlier, gateReasonKey, isFolded, listRevision, markOf,
  marks, recentDue, restoredOf, setMarks, setRestored, showGateReason, undoAuto,
} from "./src/lib/todos.ts";
import { toasted } from "./src/lib/toast.ts";
import { i18n, t } from "./src/i18n.ts";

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

// A reminder is a display choice. No batch may silently report that work was completed.
const earlier = (id: string, stale = true): Due => ({
  id, text: "Call", conv: "demo", age_days: stale ? 10 : 0, due_date: "2026-12-01", stale,
});
const old = earlier("a");
const second = earlier("b");
const today = earlier("today", false);
const marked = { ...earlier("closed"), mark: "done" as const };
assert.deepEqual(recentDue([old, today, second, marked]), [today]);
assert.deepEqual(recentDue([old]), []);
const changes: { method: string; path: string; body: unknown }[] = [];
let conflict = false;
Object.defineProperty(globalThis, "localStorage", { value: undefined });
Object.assign(globalThis, { window: { setTimeout() { return 0; } } });
globalThis.fetch = async (url, init) => {
  changes.push({
    method: init!.method!,
    path: String(url),
    body: init?.body ? JSON.parse(String(init.body)) : null,
  });
  return Response.json({}, { status: conflict ? 409 : 200 });
};
await dismissEarlier([old, marked, today, second]);
assert.deepEqual(changes.at(-1), {
  method: "POST", path: "/api/todos/marks", body: { ids: ["a", "b"], mark: "dismiss" },
});
assert.equal(markOf(old), "dismiss");
assert.equal(markOf(today), null);
assert.equal(markOf(marked), "done");
assert.equal(toasted.msg, t("todos.dismissedCount", 2));
assert.equal(typeof toasted.undo, "function");
toasted.undo!();
await new Promise((resolve) => setImmediate(resolve));
assert.deepEqual(changes.at(-1)?.body, { ids: ["a", "b"], mark: null, if_mark: "dismiss" });
assert.equal(markOf(old), null);
assert.equal(markOf(second), null);
await dismissEarlier([old]);
assert.deepEqual(changes.at(-1), {
  method: "PUT", path: "/api/todos/a/mark", body: { mark: "dismiss" },
});
await setMarks([old.id], null, "dismiss");
assert.deepEqual(changes.at(-1), {
  method: "POST", path: "/api/todos/marks", body: { ids: ["a"], mark: null, if_mark: "dismiss" },
});
await dismissEarlier([old, second]);
marks[second.id] = "done";
conflict = true;
const before = listRevision.value;
toasted.undo!();
await new Promise((resolve) => setImmediate(resolve));
assert.equal(markOf(second), "done", "late undo cannot erase an explicit result");
assert.equal(toasted.msg, t("todoMarks.changed"));
assert.ok(listRevision.value > before, "refresh after a conflict");
for (const previous of ["done", "wrong"] as const) {
  marks[old.id] = previous;
  const revision = listRevision.value;
  await assert.rejects(setMarks([old.id], null, previous), { message: t("todoMarks.changed") });
  assert.deepEqual(changes.at(-1), {
    method: "POST", path: "/api/todos/marks", body: { ids: [old.id], mark: null, if_mark: previous },
  });
  assert.ok(!(old.id in marks), "a rejected undo must invalidate the stale local mark");
  assert.ok(listRevision.value > revision);
}
conflict = false;
const many = Array.from({ length: bulkLimit + 1 }, (_, i) => earlier("batch" + i));
await dismissEarlier(many);
assert.equal((changes.at(-1)!.body as { ids: string[] }).ids.length, bulkLimit);
assert.equal(markOf(many.at(-1)!), null);
for (const language of ["zh", "en"] as const) {
  i18n.global.locale.value = language;
  for (const action of ["done", "wrong", "dismiss"]) {
    for (const key of [`conv.marked.${action}`, `todoMarks.${action}Toast`]) assert.notEqual(t(key), key);
  }
  assert.notEqual(t("conv.marked.done"), t("autoTodos.done"));
  assert.notEqual(t("conv.marked.dismiss"), t("conv.marked.done"));
  assert.doesNotMatch(t("me.todosDue", 2), /未处理|未完成|still open/i);
}
console.log("todos ok");
