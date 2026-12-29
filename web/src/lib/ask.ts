import { onSessionEnd } from "./api.ts";

interface Source {
  id: string;
  kind?: string;
  start: string;
  title?: string | null;
  at?: string;
  ref?: string;
}
export interface AskResult {
  answer: string;
  sources: Source[];
  calls: { tool?: string }[];
}

export function answerView(result: AskResult, q: string, secs: number) {
  // Keep only fields shown in the answer. A tool's arguments can contain private search terms.
  const { answer, sources, calls } = result;
  return { answer, sources, q, secs, count: calls.length, memory: calls.some((call) => call.tool === "memory") };
}
type Reply = ReturnType<typeof answerView>;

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
