// 导出 (the conversation page's ⋯): one conversation's sentences as TXT or SRT, made here from what the page loaded
// (/api/conversation/{id}: its final rows only), then copied, downloaded or shared. export.check.ts runs toTxt, toSrt
// and fileName under plain node
import { t } from "../i18n.ts";
import { hhmm, hhmmss, mediaKind, type Conversation, type Row } from "./api.ts";
import { inApp } from "./app.ts";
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
  const day = c.start.slice(0, 10),
    endDay = c.end.slice(0, 10);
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
    .sort((a, b) => (a.r.start < b.r.start ? -1 : a.r.start > b.r.start ? 1 : 0))
    .map(({ r, dev }, i) => {
      const a = Math.max(0, ms(r.start) - t0),
        e = ms(r.end) - t0,
        b = e > a ? e : a + 1000;
      const who = (many ? `[${t("export.device", { n: dev })}] ` : "") + speakerLabel(r.speaker);
      return `${i + 1}\n${stamp(a)} --> ${stamp(b)}\n${t("export.cue", { who, text: words(c, r) })}\n`;
    })
    .join("\n");
}

// AllDayRec-2026-12-01-1405.txt: the date and time it started, no title or names (they go wherever the file is sent)
export const fileName = (c: Pick<Conv, "start">, ext: "txt" | "srt") =>
  `AllDayRec-${c.start.slice(0, 10)}-${c.start.slice(11, 13)}${c.start.slice(14, 16)}.${ext}`;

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
  if (!inApp) {
    const url = URL.createObjectURL(new Blob([text], { type: "application/octet-stream" }));
    const a = document.createElement("a");
    a.href = url;
    a.download = name;
    a.click();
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
