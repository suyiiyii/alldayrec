import { onSessionEnd } from "./api.ts";

export type AskMode = "fast" | "deep_30d" | "deep_90d" | "deep_all";
export const ASK_MODES: readonly AskMode[] = ["fast", "deep_30d", "deep_90d", "deep_all"];

interface Source {
  id: string;
  kind?: string;
  start: string;
  title?: string | null;
  at?: string;
  ref?: string;
  sentence_id?: string;
}

export interface AskMeta {
  scanned?: number;
  total_convs?: number;
  selected?: number;
  extracted?: number;
  partial_extracted?: number;
  evidence_count?: number;
  skipped_conversations?: number;
  skipped_shards?: number;
  timed_out?: boolean;
  memory_used?: boolean;
}

export interface AskProgress {
  stage?: string;
  mode?: AskMode;
  scanned?: number;
  total?: number;
  selected?: number;
  extracted?: number;
  round?: number;
}

export interface AskResult {
  answer: string;
  sources: Source[];
  calls: { tool?: string }[];
  mode?: AskMode;
  suggest_deep?: boolean;
  suggest_scope?: AskMode;
  meta?: AskMeta;
}

export function answerView(result: AskResult, q: string, secs: number) {
  // Keep only fields shown in the answer. A tool's arguments can contain private search terms.
  const { answer, sources, calls, mode, suggest_deep, suggest_scope, meta } = result;
  return {
    answer,
    sources,
    q,
    secs,
    count: calls.length,
    memory: calls.some((call) => call.tool === "memory") || !!meta?.memory_used,
    mode: (mode ?? "fast") as AskMode,
    suggestDeep: !!suggest_deep,
    suggestScope: (suggest_scope ?? "deep_90d") as AskMode,
    meta,
  };
}
export type Reply = ReturnType<typeof answerView>;

export function formatAskProgress(
  p: AskProgress | null,
  mode: AskMode,
  tr: (key: string, params?: Record<string, unknown>) => string,
): string {
  if (mode === "fast") return tr("timeline.asking");
  const stage = p?.stage ?? "";
  if (stage === "screening") {
    const total = p?.total ?? 0;
    const scanned = p?.scanned ?? 0;
    if (total > 0) {
      const key =
        mode === "deep_30d"
          ? "timeline.askProgressScan30d"
          : mode === "deep_90d"
            ? "timeline.askProgressScan90d"
            : "timeline.askProgressScanAll";
      return tr(key, { scanned, total });
    }
    return tr("timeline.askProgressPrepare");
  }
  if (stage === "extracting") {
    const selected = p?.selected ?? 0;
    const extracted = p?.extracted ?? 0;
    return tr("timeline.askProgressExtract", { extracted, selected });
  }
  if (stage === "reducing") {
    return tr("timeline.askProgressReduce");
  }
  return tr("timeline.askProgressPrepare");
}

export function shouldShowAskFab(state: {
  asking: boolean;
  hasReply: boolean;
  hasErr: boolean;
  stopped: boolean;
}): boolean {
  return !(state.asking || state.hasReply || state.hasErr || state.stopped);
}

// Hide raw internal [c2026... HH:MM:SS] citation tokens and trailing incomplete '[' buffers during live delta streaming.
const INTERNAL_REF_RE = /\s*\[[ce]\d{14}(?:-[A-Za-z0-9_]+)?(?:\s+\d\d:\d\d:\d\d)?\]/g;
const TRAILING_OPEN_REF_RE = /\s*\[(?:[ce][0-9A-Za-z_:\-\s]*)?$/;
const DSML_STREAM_RE = /<\/?[|｜│]{1,2}\s*DSML[\s\S]*$/i;

export function sanitizeStreamingPreview(text: string): string {
  if (!text) return "";
  return text.replace(DSML_STREAM_RE, "").replace(INTERNAL_REF_RE, "").replace(TRAILING_OPEN_REF_RE, "");
}

export function answerParts(reply: Reply | null) {
  const by = new Map((reply?.sources ?? []).map((s) => [s.ref ?? s.id, s]));
  return (reply?.answer ?? "")
    .split(/([ce]\d{14}(?:-[A-Za-z0-9_]+)?(?: \d\d:\d\d:\d\d)?)/)
    // Two devices can have identical start times. A different recorder suffix must never match.
    .map((x) => ({ t: x, s: by.get(x) ?? by.get(x.split(" ")[0]) }));
}

// Preserve navigation back from a citation. Keep answers based on long-term memory in RAM only.
let current: { account: string; reply: Reply } | null = null;
export function rememberAnswer(account: string, reply: Reply | null) {
  current = reply && { account, reply };
  try {
    if (!reply || reply.memory || !account) sessionStorage.removeItem("ask");
    else sessionStorage.setItem("ask", JSON.stringify(current));
  } catch {}
}
onSessionEnd(() => rememberAnswer("", null));
export function recallAnswer(account: string): Reply | null {
  if (!current && account) {
    try {
      const entry = JSON.parse(sessionStorage.getItem("ask") ?? "null");
      if (entry?.account === account && entry.reply && !entry.reply.memory) current = entry;
      else if (entry) sessionStorage.removeItem("ask");
    } catch {}
  }
  if (current && current.account !== account) rememberAnswer("", null);
  return current?.reply ?? null;
}
