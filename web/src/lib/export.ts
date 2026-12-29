import { localYmd } from "./time.ts";
// 导出 (the conversation page's ⋯): one conversation's sentences as TXT or SRT, made here from what the page loaded
// (/api/conversation/{id}: its final rows only), then copied, downloaded or shared. export.check.ts runs toTxt, toSrt
// and fileName under plain node
import { t } from "../i18n.ts";
import { hhmm, hhmmss, mediaKind, type Conversation, type Row } from "./api.ts";
import { foreignWebView, hasNative, inApp, platformOf } from "./app.ts";
import { copyText } from "./clipboard.ts";
import { speakerLabel } from "./speakers.ts";
import { toast } from "./toast.ts";

export type Conv = Pick<Conversation, "start" | "end" | "summary" | "media_view"> & { rows: Row[] };

// a row's words with what the page shows by them: （外放）/（广播） (the page's fold, mediaKind), （音乐）, （口述→X）.
// One line: a line break inside a sentence would end an SRT cue early and leave a TXT line with no time
const words = (c: Conv, r: Row) =>
  (mediaKind(c, r) ? t(`export.${mediaKind(c, r)}`) : "") +
  (r.music ? t("export.music") : "") +
  (r.dictation ? t("export.dictation", { to: r.dictation }) : "") +
  r.text!.trim().replace(/\s*\n\s*/g, " ");

// whether any sentence has words: with none the panel's buttons are off
export const hasWords = (c: Pick<Conv, "rows">) => c.rows.some((r) => r.text?.trim());

// the rows with words, each with its device's number: a conversation from before per-device pipelines (no device) has
// every device's rows, the same talk heard twice; they are told apart by source, 设备 1, 2 in the order they first speak
function rowsOf(c: Conv) {
  const devs: (string | undefined)[] = [];
  const rows = c.rows
    .filter((r) => r.text?.trim())
    .map((r) => {
      if (!devs.includes(r.source)) devs.push(r.source);
      return { r, dev: devs.indexOf(r.source) + 1 };
    });
  return { rows, many: devs.length > 1 };
}

// 2026-12-01 14:05–14:40, then a sentence a line: 「14:05:03 说话人 2：……」. Two devices: each one's under [设备 n]
export function toTxt(c: Conv) {
  const day = localYmd(c.start),
    endDay = localYmd(c.end);
  const out = [`${day} ${hhmm(c.start)}–${endDay === day ? "" : endDay + " "}${hhmm(c.end)}`];
  const { rows, many } = rowsOf(c);
  const devs = many ? [...new Set(rows.map((x) => x.dev))] : [0];
  for (const d of devs) {
    out.push("");
    if (many) out.push(`[${t("export.device", { n: d })}]`);
    for (const { r } of rows.filter((x) => !many || x.dev === d))
      out.push(t("rowMenu.line", { at: hhmmss(r.start), who: speakerLabel(r.speaker), text: words(c, r) }));
  }
  return out.join("\n") + "\n";
}

// ms from the zoneless local time's own fields: Date.parse would read it in the browser's zone, an hour off across a
// DST change
const ms = (iso: string) => {
  if (/(?:Z|[+-]\d\d:\d\d)$/.test(iso)) return Date.parse(iso);
  const [y, mo, d, h, mi, s, frac = "0"] = iso.split(/[^\d]/);
  return Date.UTC(+y, +mo - 1, +d, +h, +mi, +s, +frac.padEnd(3, "0").slice(0, 3));
};
const p = (n: number, w = 2) => String(n).padStart(w, "0");
const stamp = (n: number) =>
  `${p(Math.floor(n / 3_600_000))}:${p(Math.floor(n / 60_000) % 60)}:${p(Math.floor(n / 1000) % 60)},${p(n % 1000, 3)}`;

// subtitles from 00:00:00,000 at the conversation's start; overlapping sentences (two speaking at once) stay as they
// are, one that ends before it starts lasts 1 s. Two devices: in time order, each cue with its [设备 n]
export function toSrt(c: Conv) {
  const t0 = ms(c.start);
  const { rows, many } = rowsOf(c);
  return rows
    .sort((a, b) => ms(a.r.start) - ms(b.r.start))
    .map(({ r, dev }, i) => {
      const a = Math.max(0, ms(r.start) - t0),
        e = ms(r.end) - t0,
        b = e > a ? e : a + 1000;
      const who = (many ? `[${t("export.device", { n: dev })}] ` : "") + speakerLabel(r.speaker);
      return `${i + 1}\n${stamp(a)} --> ${stamp(b)}\n${t("export.cue", { who, text: words(c, r) })}\n`;
    })
    .join("\n");
}

// AllDayRec-2026-12-01-1405.txt: the date and time it started, no title or names (they go wherever the file is sent);
// the server names the audio so too (routes_audio.py conversation_audio)
export const fileName = (c: Pick<Conv, "start">, ext: "txt" | "srt" | AudioFmt) =>
  `AllDayRec-${localYmd(c.start)}-${hhmm(c.start).replace(":", "")}.${ext}`;

// 复制全文, inside the tap
export async function copyAll(text: string) {
  try {
    await copyText(text);
    toast(t("export.copied"));
  } catch {
    toast(t("export.copyFailed"));
  }
}

// 导出 TXT / SRT, inside the tap (nothing awaited before it: the share sheet needs the tap). A browser downloads the
// file (octet-stream: iOS Safari opens a text/plain blob as a page). The app's WebViews download nothing
// (webview_flutter handles no downloads): there the system share sheet takes the file (iOS over https; navigator.share
// is https only, Android's WebView has none), else the text is copied, said so (an SRT's toast says it is the
// subtitles that were copied). Cancelling the sheet does nothing
export async function save(name: string, text: string) {
  if (foreignWebView(navigator.userAgent, hasNative())) {
    // another app's WebView saves nothing: keep the copy, and say where a file can be had
    try {
      await copyText(text);
      return toast(t("export.copiedOpenInBrowser"), { ms: 6000 });
    } catch {
      return toast(t("export.openInBrowser"), { ms: 6000 });
    }
  }
  if (!inApp) {
    const url = URL.createObjectURL(new Blob([text], { type: "application/octet-stream" }));
    download(url, name);
    setTimeout(() => URL.revokeObjectURL(url), 10_000);
    return;
  }
  const file = new File([text], name, { type: "text/plain" });
  if (navigator.canShare?.({ files: [file] })) {
    try {
      return await navigator.share({ files: [file] });
    } catch (e) {
      if ((e as Error).name === "AbortError") return;
    }
  }
  try {
    await copyText(text);
    toast(t(name.endsWith(".srt") ? "export.copiedSrtInstead" : "export.copiedInstead"), { ms: 6000 });
  } catch {
    toast(t("export.copyFailed"));
  }
}

export function download(url: string, name: string) {
  const a = document.createElement("a");
  a.href = url;
  a.download = name;
  a.click();
}

// 导出音频 (the ⋯ menu): the conversation's recording as a file the server makes (routes_audio.py), m4a or wav, at
// most 3 hours. How it reaches the person (ua: the user agent, channel: the app's AllDayRec channel is there):
// - download: a browser (the token's cookie goes along);
// - app: an app from NATIVE_AUDIO on downloads it to a file and shares it itself (app.ts shareAudio, home.dart);
// - share: an older iOS app over https fetches it into the page, then a second tap shares it (navigator.share needs a
//   tap, which a fetch of megabytes outlives); m4a only: a WAV of hours in the WebView's memory can bring the page down;
// - update: any other older app (Android's WebView has no share, iOS's none over http), which ignores share-audio;
// - browser: another app's WebView (foreignWebView)
export type AudioFmt = "m4a" | "wav";
export const AUDIO_MAX_MS = 3 * 3600_000; // the server's EXPORT_MAX_S
export const audioUrl = (id: string, fmt: AudioFmt) => `/api/conversation/${encodeURIComponent(id)}/audio?fmt=${fmt}`;
const NATIVE_AUDIO = 1_006_041; // 1.6.41: the first app with share-audio
export function audioWay(ua: string, https: boolean, channel: boolean) {
  const app = platformOf(ua);
  if (!app) return "download";
  if (foreignWebView(ua, channel)) return "browser";
  const [a = 0, b = 0, c = 0] = (/AllDayRecApp\/(\d+)\.(\d+)\.(\d+)/.exec(ua) ?? []).slice(1).map(Number);
  if (a * 1_000_000 + b * 1000 + c >= NATIVE_AUDIO) return "app";
  return app === "ios" && https ? "share" : "update";
}
export const AUDIO_TIMEOUT_MS = 15 * 60_000; // the page's fetch (way share), and the app's download: then it failed

// 导出音频 while the file is fetched (way share): the server encodes the whole m4a before it sends the response
// headers (routes_audio.py Encoded), then the bytes come with a Content-Length when it sends one.
export type AudioProgress =
  | { phase: "generating"; seconds: number }
  | { phase: "downloading"; bytes: number; total: number | null };

export const audioProgressText = (p: AudioProgress) => {
  if (p.phase === "generating") return t("exportAudio.generating", { seconds: p.seconds });
  const mb = (p.bytes / 1e6).toFixed(1);
  if (p.total == null || !Number.isFinite(p.total) || p.total <= 0) return t("exportAudio.downloadingOnly", { mb });
  const pct = Math.min(100, Math.max(0, Math.round((p.bytes * 100) / p.total)));
  return t("exportAudio.downloadingTotal", { mb, total: (p.total / 1e6).toFixed(1), pct });
};

// The response's bytes, one reported step at a time: the Content-Length's total (null without a usable one) with
// each count; no stream to read, the whole blob at once.
export async function readAudio(r: Response, onBytes: (bytes: number, total: number | null) => void): Promise<Blob> {
  const length = Number(r.headers.get("content-length"));
  const total = Number.isFinite(length) && length > 0 ? length : null;
  if (!r.body) {
    const blob = await r.blob();
    onBytes(blob.size, total);
    return blob;
  }
  const reader = r.body.getReader();
  const chunks: Uint8Array[] = [];
  let bytes = 0;
  onBytes(0, total);
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    chunks.push(value);
    bytes += value.byteLength;
    onBytes(bytes, total);
  }
  return new Blob(chunks as BlobPart[]);
}

// The fetch's signal: this export's own abort, plus the old timeout when AbortSignal.timeout exists; without it,
// no timeout, as before.
export function audioSignal(ctl: AbortController): AbortSignal {
  const timeout = AbortSignal.timeout?.(AUDIO_TIMEOUT_MS);
  if (!timeout) return ctl.signal;
  if (AbortSignal.any) return AbortSignal.any([ctl.signal, timeout]);
  timeout.addEventListener("abort", () => ctl.abort(timeout.reason));
  return ctl.signal;
}
