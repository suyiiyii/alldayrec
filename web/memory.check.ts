// Synthetic data only. No application, browser storage or model service is required.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  basisKeys, category, evidenceTime, kinds, memoryAccess, memoryPage, memoryParams, pageSize, statusKey,
  type MemoryItem, type MemoryQuery,
} from "./src/lib/memory.ts";
import { answerParts, answerView, recallAnswer, rememberAnswer } from "./src/lib/ask.ts";
import { configureAuthHooks } from "./src/lib/api.ts";
import { normalizeRoute } from "./src/lib/webPerf.ts";

const items: MemoryItem[] = kinds.map((kind) => ({
  id: `item-${kind}`,
  kind: kind === "event" || kind === "preference" ? "fact" : kind,
  details: kind === "event" || kind === "preference" ? { category: kind } : {},
  active: true,
  manual: false,
  text: "<b>Example</b>",
  sources: [],
}));
for (const [i, kind] of kinds.entries()) {
  const query = { kind, offset: 0 };
  assert.equal(category(items[i]), kind);
  assert.deepEqual(memoryPage(items, query).items, [items[i]]);
  assert.deepEqual(memoryParams(query), {
    kind: kind === "fact" ? "plain_fact" : kind,
    limit: String(pageSize + 1),
    offset: "0",
  });
}
const project = { id: "item-project", text: "Project example", returnOffset: pageSize };
const query: MemoryQuery = { kind: "project", offset: pageSize, project };
const params = memoryParams(query);
assert.deepEqual(params, { project: project.id, limit: String(pageSize + 1), offset: String(pageSize) });
assert.equal(normalizeRoute("/api/memory?" + new URLSearchParams(params)), "/api/other");
const page = memoryPage([...items, ...items, ...items], query);
assert.equal(page.more, true);
assert.equal(page.items.length, pageSize - 2);
assert(!page.items.some((item) => item.id === project.id));
assert.equal(memoryPage(items, query).more, false);
const todo = items.find((item) => item.kind === "todo")!;
for (const [state, key] of [
  ["done", "done"], ["wrong", "wrong"], ["auto_done", "autoDone"],
  ["auto_dropped", "autoDropped"], ["auto_stale", "autoStale"], ["dismiss", "dismissed"], ["open", "unknown"],
]) assert.equal(statusKey({ ...todo, state }), "memory." + key);
assert.equal(statusKey(todo), "memory.unknown");
assert.equal(statusKey({ ...todo, state: "done", outcome: "unknown" }), "memory.unknown");
assert.equal(statusKey({ ...todo, outcome: "user_marked_done" }), "memory.done");
assert.equal(statusKey({ ...todo, outcome: "auto_done" }), "memory.autoDone");
assert.equal(statusKey({ ...todo, outcome: "auto_dropped" }), "memory.autoDropped");
assert.equal(statusKey({ ...todo, state: "dismiss", outcome: "unknown" }), "memory.dismissed");
assert.equal(statusKey({ ...todo, state: "auto_stale", outcome: "unknown" }), "memory.autoStale");
const linked = { ...query, linked: { id: "item-decision", back: query } };
assert.deepEqual(memoryParams(linked), { id: "item-decision" });
assert.deepEqual(memoryPage(items, linked).items.map((x) => x.id), ["item-decision"]);
assert.deepEqual(basisKeys({ ...todo, manual: true, details: { basis: "inferred", scope: "single_session" } }),
  ["memory.manual", "memory.inferred", "memory.single_session"]);
assert.deepEqual(basisKeys({ ...todo, manual: true, revised: true, details: { basis: "reported" } }),
  ["memory.revised", "memory.reported"]);
assert.deepEqual(basisKeys({ ...todo, manual: true, revised: true, details: { basis: "explicit", change: "paused" } }),
  ["memory.revised"]);
assert.deepEqual(basisKeys({ ...todo, details: { link_basis: "mention" } }), ["memory.mention"]);
assert.deepEqual(basisKeys({ ...todo, details: { link_basis: "scoped" } }), ["memory.scoped"]);
assert.deepEqual(basisKeys({ ...todo, superseded_by: ["d2"], details: { change: "rescheduled" } }),
  ["memory.rescheduled", "memory.superseded"]);
assert.equal(statusKey({ ...todo, mark: "wrong" }), "memory.wrong");
const source = { conversation: "c-example", at: "2026-01-01T09:30:00.123", quote: "Example" };
assert.equal(evidenceTime(source), source.at);
assert.equal(evidenceTime({ ...source, at: "invalid?text=example" }), "");
assert.equal(evidenceTime({ conversation: "c-example" }), "");
for (const lang of ["en", "zh"]) {
  const { memory } = JSON.parse(readFileSync(new URL(`./src/locales/${lang}.json`, import.meta.url), "utf8"));
  assert.deepEqual(Object.keys(memory.kind), [...kinds]);
  for (const key of ["single_session", "multiple_sessions", "mention", "scoped", "paused", "rescheduled",
    "cancelled", "replaced", "superseded", "revised", "manual", "reported", "inferred", "originalSource",
    "done", "unknown", "wrong", "autoStale", "dismissed", "autoDone", "autoDropped"]) assert(memory[key], key);
}
let cookie = "accountA";
let visible: string | null = null;
const access = memoryAccess(() => cookie, (scope) => { visible = scope; });
const enabled = async () => ({ memory_capture: true });
await access.refresh(enabled);
assert.equal(visible, "accountA");
cookie = "accountB";
access.check(); // The old socket may send any number of status events, including memory_capture=true.
access.check();
assert.equal(visible, null);
await access.refresh(async () => ({ memory_capture: false }));
access.check();
assert.equal(visible, null);

// Ignore any response that straddles an account change, a more recent status or a sign-out.
let resolve!: (response: { memory_capture: boolean }) => void;
const later = () => access.refresh(() => new Promise<{ memory_capture: boolean }>((done) => { resolve = done; }));
let late = later();
cookie = "accountA";
resolve({ memory_capture: true });
await late;
assert.equal(visible, null);
late = later();
await access.refresh(async () => ({ memory_capture: false }));
resolve({ memory_capture: true });
await late;
assert.equal(visible, null);
late = later();
access.clear();
resolve({ memory_capture: true });
await late;
assert.equal(visible, null);
await access.refresh(enabled);
cookie = "";
access.check();
assert.equal(visible, null);
await access.refresh(enabled); // independent cookie-less server
assert.equal(visible, "");
let reads = 0;
await access.refresh(async () => {
  cookie = "accountB";
  return { memory_capture: ++reads === 1 };
});
assert.equal(reads, 2);
assert.equal(visible, null);
// Preserve the source device and full timestamp when a memory answer cites a revised conversation.
const base = "c20261020235500";
const ref = base + "-micB 00:01:12";
const cited = { id: base + "-micB", ref, start: "2026-10-20T23:55:00", at: "2026-10-21T00:01:12" };
const calls = [{ tool: "memory", args: "discard query" }];
const view = answerView({
  answer: "Updated [" + ref + "] [" + base + "-micC] [" + base + "]",
  sources: [cited, { id: base, start: cited.start }], calls,
}, "When?", 1);
assert(view.memory && view.count === 1 && !JSON.stringify(view).includes("discard query"));
assert.deepEqual(answerParts(view).filter((part) => part.s).map((part) => part.s?.id), [cited.id, base]);
assert.equal(answerParts(view).find((part) => part.t === ref)?.s?.at, cited.at);
const store = new Map();
Object.assign(globalThis, {
  sessionStorage: {
    getItem: (k: string) => store.get(k), setItem: (k: string, v: string) => store.set(k, v),
    removeItem: (k: string) => store.delete(k),
  },
});
rememberAnswer("a", { ...view, memory: false });
assert(store.has("ask"));
rememberAnswer("a", view);
assert(!store.has("ask"));
assert.equal(recallAnswer("a"), view);
assert.equal(recallAnswer("b"), null);
assert.equal(recallAnswer("a"), null);
rememberAnswer("", view);
configureAuthHooks({});
assert.equal(recallAnswer(""), null);
configureAuthHooks(null);
console.log("memory coverage ok");
