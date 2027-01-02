// node --experimental-strip-types web/ask.check.ts: SSE streaming, AbortController true cancel,
// progress copy (zh/en, zero engineering jargon), answerView metadata, and deep re-check fields.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { ApiError, askStream } from "./src/lib/api.ts";
import {
  ASK_MODES,
  answerParts,
  answerView,
  formatAskProgress,
  sanitizeStreamingPreview,
  shouldShowAskFab,
  type AskResult,
} from "./src/lib/ask.ts";
import { normalizeRoute } from "./src/lib/webPerf.ts";
import { i18n, t } from "./src/i18n.ts";

assert.deepEqual([...ASK_MODES], ["fast", "deep_30d", "deep_90d", "deep_all"]);
assert.equal(normalizeRoute("/api/ask/stream"), "/api/ask/stream");

// 1) Progress & partial-result copy in zh and en: clean human copy, zero engineering jargon (EN + ZH)
const JARGON = /\b(?:map-?reduce|sse|token|shard|superseded|llm|json|rag)\b|分片|切片|令牌|流式事件|取代链/i;
for (const lang of ["zh", "en"] as const) {
  i18n.global.locale.value = lang;
  const samples = [
    formatAskProgress(null, "fast", (k, p) => t(k, p ?? {})),
    formatAskProgress(null, "deep_30d", (k, p) => t(k, p ?? {})),
    formatAskProgress({ stage: "screening", scanned: 12, total: 40 }, "deep_30d", (k, p) => t(k, p ?? {})),
    formatAskProgress({ stage: "screening", scanned: 30, total: 90 }, "deep_90d", (k, p) => t(k, p ?? {})),
    formatAskProgress({ stage: "screening", scanned: 50, total: 200 }, "deep_all", (k, p) => t(k, p ?? {})),
    formatAskProgress({ stage: "extracting", extracted: 4, selected: 10 }, "deep_30d", (k, p) => t(k, p ?? {})),
    formatAskProgress({ stage: "reducing" }, "deep_30d", (k, p) => t(k, p ?? {})),
    t("timeline.askScopeFast"),
    t("timeline.askScopeDeep30d"),
    t("timeline.askScopeDeep90d"),
    t("timeline.askScopeDeepAll"),
    t("timeline.askStop"),
    t("timeline.askStopped"),
    t("timeline.askAgain"),
    t("timeline.deepReask"),
    t("timeline.askPartialNote", { n: 2 }),
    t("timeline.askPartialIncomplete", { n: 2 }),
  ];
  for (const s of samples) {
    assert.ok(s.length > 0, `empty copy in ${lang}`);
    assert.equal(JARGON.test(s), false, `engineering jargon leaked in ${lang}: ${s}`);
  }
}

i18n.global.locale.value = "en";
assert.equal(formatAskProgress({ stage: "reducing" }, "deep_30d", (k, p) => t(k, p ?? {})), "Writing the answer…");
assert.equal(t("timeline.askPartialNote", { n: 3 }), "Timed out early; answered from what finished (3 talks unread)");
assert.equal(t("timeline.askAgain"), "Ask another question");

i18n.global.locale.value = "zh";
assert.equal(
  formatAskProgress({ stage: "screening", scanned: 12, total: 40 }, "deep_30d", (k, p) => t(k, p ?? {})),
  "正在梳理近 30 天记录（已读 12/40 段）…",
);
assert.equal(t("timeline.askPartialNote", { n: 3 }), "时间已到，已基于先读完的记录整理（另有 3 段未读完）");
assert.equal(t("timeline.askAgain"), "再问一个");

// UX-P2-1: streaming delta preview hides raw [c2026... HH:MM:SS] internal tokens and incomplete trailing '['
assert.equal(
  sanitizeStreamingPreview("你决定用方案B [c20261201100000 10:01:00]，后续再验证 [c2026120"),
  "你决定用方案B，后续再验证",
);
assert.equal(sanitizeStreamingPreview("普通括号 [保留说明] 正常显示"), "普通括号 [保留说明] 正常显示");
assert.equal(
  sanitizeStreamingPreview("前半句正文。<||DSML||calls><||DSML||invoke name=\"grep\">"),
  "前半句正文。",
);

// P3: narrow-screen FAB hides whenever the ask card is open/loading so it never overlaps answer text or citation chips,
// restores immediately after closing the card, and Timeline.vue provides inline "ask again" entry on narrow screens.
assert.equal(shouldShowAskFab({ asking: false, hasReply: false, hasErr: false, stopped: false }), true);
assert.equal(shouldShowAskFab({ asking: true, hasReply: false, hasErr: false, stopped: false }), false);
assert.equal(shouldShowAskFab({ asking: false, hasReply: true, hasErr: false, stopped: false }), false);
assert.equal(shouldShowAskFab({ asking: false, hasReply: false, hasErr: true, stopped: false }), false);
assert.equal(shouldShowAskFab({ asking: false, hasReply: false, hasErr: false, stopped: true }), false);
const timelineSrc = readFileSync(new URL("./src/pages/Timeline.vue", import.meta.url), "utf8");
assert.match(timelineSrc, /v-show="showAskFab"[\s\S]*class="fab btn-primary"/);
assert.match(timelineSrc, /class="btn ask-again-narrow"[\s\S]*openSheet/);
assert.match(timelineSrc, /@close="showAskFab && fab\?\.focus\(\)"/);

// 2) askStream SSE parsing: progress -> delta -> done
function sseResponse(frames: string[]): Response {
  const enc = new TextEncoder();
  const stream = new ReadableStream<Uint8Array>({
    start(ctrl) {
      for (const f of frames) ctrl.enqueue(enc.encode(f));
      ctrl.close();
    },
  });
  return new Response(stream, {
    status: 200,
    headers: { "Content-Type": "text/event-stream; charset=utf-8" },
  });
}

let seenUrl = "";
let seenBody = "";
globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
  seenUrl = String(input);
  seenBody = String(init?.body ?? "");
  return sseResponse([
    'event: progress\ndata: {"stage":"screening","scanned":12,"total":40}\n\n',
    'event: delta\ndata: {"delta":"结论一："}\n\n',
    'event: delta\ndata: {"delta":"路线B [c20261201100000 10:01:00]"}\n\n',
    'event: done\ndata: {"answer":"结论一：路线B [c20261201100000 10:01:00]","sources":[{"id":"c20261201100000","start":"2026-12-01T10:00:00.000Z","at":"2026-12-01T10:01:00.420Z","ref":"c20261201100000 10:01:00"}],"calls":[{"tool":"reduce"}],"mode":"deep_30d","suggest_deep":false,"meta":{"scanned":40,"extracted":5,"skipped_shards":0,"timed_out":false}}\n\n',
  ]);
}) as typeof fetch;

const progs: Record<string, unknown>[] = [];
let streamed = "";
const res = await askStream<AskResult>(
  { q: "技术路线", mode: "deep_30d" },
  {
    onProgress: (p) => progs.push(p),
    onDelta: (d) => (streamed += d),
  },
);
assert.match(seenUrl, /^\/api\/ask\/stream\?/);
assert.equal(JSON.parse(seenBody).mode, "deep_30d");
assert.equal(progs.length, 1);
assert.equal(progs[0].scanned, 12);
assert.equal(streamed, "结论一：路线B [c20261201100000 10:01:00]");
const view = answerView(res, "技术路线", 6);
assert.equal(view.mode, "deep_30d");
assert.equal(view.suggestDeep, false);
const parts = answerParts(view);
assert.equal(parts.find((p) => p.s)?.s?.at, "2026-12-01T10:01:00.420Z");

// 3) askStream SSE error event throws ApiError
globalThis.fetch = (async () =>
  sseResponse(['event: error\ndata: {"error":"[llm_failed] 模型调用失败"}\n\n'])) as typeof fetch;
await assert.rejects(
  () => askStream<AskResult>({ q: "fail", mode: "fast" }),
  (e: unknown) => e instanceof ApiError && e.code === "llm_failed" && e.status === 502,
);

// 4) True cancellation via AbortController propagates AbortError cleanly
const ac = new AbortController();
let signalReceived: AbortSignal | undefined;
globalThis.fetch = (async (_input: RequestInfo | URL, init?: RequestInit) => {
  signalReceived = init?.signal ?? undefined;
  return new Promise<Response>((_resolve, reject) => {
    init?.signal?.addEventListener("abort", () => {
      const err = new Error("Aborted");
      err.name = "AbortError";
      reject(err);
    });
  });
}) as typeof fetch;
const pending = askStream<AskResult>({ q: "cancel me", mode: "deep_90d" }, { signal: ac.signal });
ac.abort();
await assert.rejects(
  () => pending,
  (e: unknown) => !!e && typeof e === "object" && (e as { name?: string }).name === "AbortError",
);
assert.equal(signalReceived?.aborted, true);

console.log("ask check ok: SSE stream, true cancel, zh/en progress copy, zero jargon");
