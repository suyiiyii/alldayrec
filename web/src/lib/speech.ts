import {
  call,
  inSpans,
  type Conversation,
  type NameEvidence,
  type Row,
  type SpeechQuote,
} from "./api.ts";

export type SpeechSource = Pick<Conversation, "id" | "device" | "summary"> & { rows: Row[] };
export type NameQuote = NameEvidence["pair"][number];
export type SpeechReview = { count: number; revision: string };

export async function loadSpeech(
  entry: SpeechQuote | NameQuote,
  name: string,
  signal: AbortSignal,
) {
  const path = `/api/conversation/${encodeURIComponent(entry.conv)}`;
  const c = await call<SpeechSource>(path, { signal, cache: "no-store" });
  if (!signal.aborted) return matchSpeech(c, entry, name);
}

// Old transcripts can be reviewed without audio. /api/audio without a device
// could return a different recording, and accepts at most two minutes.
export function speechClip(r: Row) {
  const duration = Date.parse(r.end) - Date.parse(r.start);
  if (r.id && r.source && duration > 0 && duration <= 120_000) {
    // Only the copy for the player needs a device-specific id.
    return { ...r, id: JSON.stringify(["speech", r.source, r.id, r.start, r.end]) };
  }
}

// A hint quotes the person saying the name, who may be someone else. A person's
// history always quotes that person. Never substitute a nearby line for a lost quote.
export function matchSpeech(c: SpeechSource, ref: SpeechQuote | NameQuote, name: string) {
  if (c.id !== ref.conv || !ref.quote) return;
  const hint = "label" in ref ? ref : undefined;
  if (hint && !/^S\d+$/.test(hint.label)) return;
  const deviceRows = c.rows.filter((r) => !c.device || !r.source || r.source === c.device);
  const rows = deviceRows.filter((r) => r.text);
  const live = (r: Row) =>
    !r.music && !inSpans(r, c.summary?.media_spans) && !inSpans(r, c.summary?.broadcast_spans);
  // hints.check and latest_speech keep the first 80 and 100 Unicode characters respectively.
  const matches = rows.filter(
    (r) =>
      r.start === ref.at &&
      (hint ? (hint.kind === "self") === (r.speaker === hint.label) : r.speaker === name) &&
      Array.from(r.text!)
        .slice(0, hint ? 80 : 100)
        .join("") === ref.quote,
  );
  if (matches.length !== 1) return;
  const quote = matches[0];
  if (!live(quote) || (hint && !quote.text!.includes(name))) return;
  const i = rows.indexOf(quote);
  let candidate: Row | undefined;
  if (hint?.kind === "self") candidate = quote;
  else if (hint?.kind === "addressed") {
    // Same window as hints.check: the next identified speaker must be the one answering.
    const reply = rows.slice(i + 1, i + 4).find((r) => r.speaker !== "S?");
    if (reply?.speaker === hint.label && live(reply)) candidate = reply;
  } else if (hint) {
    for (let d = 1; d <= 5 && !candidate; d++) {
      candidate = [rows[i + d], rows[i - d]].find((r) => r?.speaker === hint.label && live(r));
    }
  }
  // Include each intervening line and one neighbor at either end, in transcript order.
  const j = candidate ? rows.indexOf(candidate) : i;
  const start = Math.max(0, Math.min(i, j) - 1);
  const context = rows.slice(start, Math.max(i, j) + 2).map((r) => ({
    ...r,
    source: r.source || c.device || undefined,
  }));
  // The server's evidence id omits the full set of lines that apply_rename
  // changes. Compare that set (including empty text) again before confirming.
  let review: SpeechReview | undefined;
  if (candidate && hint) {
    const affected = deviceRows.filter((r) => r.speaker === hint.label);
    const key = (r: Row) => [r.id, r.source, r.start, r.end, r.speaker, r.text];
    review = {
      count: affected.length,
      revision: JSON.stringify([c.device, key(quote), key(candidate), affected.map(key)]),
    };
  }
  return {
    quote: context[i - start],
    candidate: candidate && context[j - start],
    context,
    review,
  };
}
