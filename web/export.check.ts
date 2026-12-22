// node --experimental-strip-types export.check.ts: toTxt, toSrt and fileName (src/lib/export.ts), both languages
import assert from "node:assert/strict";
import { i18n } from "./src/i18n.ts";
import type { Row } from "./src/lib/api.ts";
import {
  audioProgressText,
  audioSignal,
  audioUrl,
  audioWay,
  fileName,
  hasWords,
  readAudio,
  toSrt,
  toTxt,
  type Conv,
} from "./src/lib/export.ts";

const row = (start: string, end: string, speaker: string, text: string, more: Partial<Row> = {}): Row => ({
  id: start,
  start: `2026-12-01T${start}`,
  end: `2026-12-01T${end}`,
  speaker,
  text,
  state: "final",
  source: "dev-a",
  ...more,
});
const conv: Conv = {
  start: "2026-12-01T14:05:00.000",
  end: "2026-12-01T15:10:02.000",
  media_view: true,
  summary: {
    media_spans: [{ from: "2026-12-01T14:05:09.000", to: "2026-12-01T14:05:09.000" }],
    broadcast_spans: [{ from: "2026-12-01T14:05:20.000", to: "2026-12-01T14:05:20.000" }],
  } as Conv["summary"],
  rows: [
    row("14:05:00.000", "14:05:04.500", "我", "今天先看排期"),
    row("14:05:03.120", "14:05:06.000", "S2", " 好的 "), // overlaps the one before
    row("14:05:09.000", "14:05:12.000", "S1", "视频里的台词"),
    row("14:05:15.000", "14:05:15.000", "S?", "一段旋律", { music: 1 }), // ends as it starts: 1 s
    row("14:05:20.000", "14:05:21.000", "S3", "前方路口右转"),
    row("14:05:30.000", "14:05:31.000", "我", "提醒我买牛奶", { dictation: "备忘录" }),
    row("14:05:40.000", "14:05:41.000", "同事A", "   "), // no words: left out
    row("15:10:00.250", "15:10:02.000", "同事A", "散会"), // past the hour
  ],
};

assert.equal(
  toTxt(conv),
  `2026-12-01 14:05–15:10

14:05:00 我：今天先看排期
14:05:03 说话人 2：好的
14:05:09 说话人 1：（外放）视频里的台词
14:05:15 未识别：（音乐）一段旋律
14:05:20 说话人 3：（广播）前方路口右转
14:05:30 我：（口述→备忘录）提醒我买牛奶
15:10:00 同事A：散会
`,
);
const srt = toSrt(conv);
assert.ok(srt.startsWith("1\n00:00:00,000 --> 00:00:04,500\n我：今天先看排期\n\n2\n00:00:03,120 --> 00:00:06,000\n说话人 2：好的\n"));
assert.ok(srt.includes("4\n00:00:15,000 --> 00:00:16,000\n未识别：（音乐）一段旋律\n"));
assert.ok(srt.endsWith("7\n01:05:00,250 --> 01:05:02,000\n同事A：散会\n"));
assert.equal(srt.split("\n\n").length, 7);
for (const cue of srt.split("\n\n"))
  assert.match(cue, /^\d+\n\d\d:\d\d:\d\d,\d{3} --> \d\d:\d\d:\d\d,\d{3}\n.+\n?$/);

// media_view off: only 外放 is told apart (the page's fold), a broadcast run reads as said
assert.ok(toTxt({ ...conv, media_view: false }).includes("14:05:20 说话人 3：前方路口右转"));

// a conversation over midnight: the SRT keeps counting, the TXT names both days
const late: Conv = {
  start: "2026-12-01T23:59:58.000",
  end: "2026-12-02T00:00:03.000",
  rows: [{ id: "x", start: "2026-12-02T00:00:01.5", end: "2026-12-02T00:00:03", speaker: "S1", text: "晚安" }],
};
assert.equal(toSrt(late), "1\n00:00:03,500 --> 00:00:05,000\n说话人 1：晚安\n");
assert.ok(toTxt(late).startsWith("2026-12-01 23:59–2026-12-02 00:00\n"));

// an old conversation (no device) with two devices' rows: each device apart in the TXT, each cue marked in the SRT
const two: Conv = {
  ...conv,
  summary: null,
  rows: [
    row("14:05:00.000", "14:05:02.000", "我", "早", { source: "dev-b" }),
    row("14:05:00.200", "14:05:02.000", "我", "早", { source: "dev-a" }),
    row("14:05:03.000", "14:05:04.000", "S1", "早上好", { source: "dev-b" }),
  ],
};
assert.equal(
  toTxt(two),
  "2026-12-01 14:05–15:10\n\n[设备 1]\n14:05:00 我：早\n14:05:03 说话人 1：早上好\n\n[设备 2]\n14:05:00 我：早\n",
);
assert.equal(
  toSrt(two),
  "1\n00:00:00,000 --> 00:00:02,000\n[设备 1] 我：早\n\n2\n00:00:00,200 --> 00:00:02,000\n[设备 2] 我：早\n\n3\n00:00:03,000 --> 00:00:04,000\n[设备 1] 说话人 1：早上好\n",
);

// line breaks inside a sentence: one line in the TXT, one text line in the cue
const broken: Conv = {
  ...conv,
  summary: null,
  rows: [row("14:05:00.000", "14:05:02.000", "S1", " 第一行 \r\n\n  第二行\n第三行 ")],
};
assert.equal(toTxt(broken), "2026-12-01 14:05–15:10\n\n14:05:00 说话人 1：第一行 第二行 第三行\n");
assert.equal(toSrt(broken), "1\n00:00:00,000 --> 00:00:02,000\n说话人 1：第一行 第二行 第三行\n");

// nothing said: the TXT is its time line, the SRT empty, the panel's buttons off
const empty: Conv = { ...conv, rows: [] };
assert.equal(hasWords(empty), false);
assert.equal(hasWords({ rows: [row("14:05:00.000", "14:05:01.000", "S1", " \n ")] }), false);
assert.equal(hasWords(conv), true);
assert.equal(toTxt(empty), "2026-12-01 14:05–15:10\n\n");
assert.equal(toSrt(empty), "");

// the file name: when it started, nothing else
assert.equal(fileName(conv, "txt"), "AllDayRec-2026-12-01-1405.txt");
assert.equal(fileName(late, "srt"), "AllDayRec-2026-12-01-2359.srt");

// English: the page's names for speakers and the marks; a name given stays
i18n.global.locale.value = "en";
assert.equal(
  toTxt(conv).split("\n").slice(2, 9).join("\n"),
  `14:05:00 Me: 今天先看排期
14:05:03 Speaker 2: 好的
14:05:09 Speaker 1: (played aloud) 视频里的台词
14:05:15 Unidentified: (music) 一段旋律
14:05:20 Speaker 3: (announcement) 前方路口右转
14:05:30 Me: (dictation → 备忘录) 提醒我买牛奶
15:10:00 同事A: 散会`,
);
assert.ok(toSrt(two).includes("\n[Device 2] Me: 早\n"));
assert.ok(toTxt(two).includes("\n[Device 2]\n"));
i18n.global.locale.value = "zh";
console.log("export ok");

// 导出音频: the server's file, named as the text's; which way it reaches the person (export.ts audioWay), by the
// user agent, http or https and whether the app's channel is there
assert.equal(fileName(conv, "m4a"), "AllDayRec-2026-12-01-1405.m4a");
assert.equal(audioUrl("c 1/2", "wav"), "/api/conversation/c%201%2F2/audio?fmt=wav");
const ua = (app: string) => `Mozilla/5.0 (Linux; Android 15; wv) AppleWebKit/537.36 Mobile Safari/537.36 ${app}`;
const ios = (v: string) => `Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 AllDayRecApp/${v} (ios)`;
const ways: [string, boolean, boolean, string][] = [
  ["Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Safari/605.1.15", true, false, "download"], // a browser
  [ua("AllDayRecApp/1.6.41+85 (android)"), false, true, "app"], // from 1.6.41: the app shares it, http or https
  [ios("1.6.41+85"), true, true, "app"],
  [ios("1.10.0+90"), false, true, "app"],
  [ios("1.6.40+84"), true, true, "share"], // older iOS over https: fetched by the page, m4a only
  [ios("1.6.40+84"), false, true, "update"], // older iOS over http, older Android: no share there
  [ua("AllDayRecApp/1.6.40+84 (android)"), true, true, "update"],
  [ua(""), true, true, "update"], // an Android app from before the mark
  [ua("MicroMessenger/8.0"), true, false, "browser"], // WeChat's browser: no channel
];
for (const [agent, https, channel, way] of ways) assert.equal(audioWay(agent, https, channel), way, agent);

// 导出音频 progress (way share): before the response headers the seconds, after them the bytes of the Content-Length
// or just the bytes when there is none, a decimal of a MB and the percentage
i18n.global.locale.value = "zh";
assert.equal(audioProgressText({ phase: "generating", seconds: 0 }), "服务器正在生成音频…（已等 0 秒）");
assert.equal(audioProgressText({ phase: "generating", seconds: 42 }), "服务器正在生成音频…（已等 42 秒）");
assert.equal(audioProgressText({ phase: "downloading", bytes: 0, total: 62914970 }), "下载中 0.0 / 62.9 MB（0%）");
assert.equal(audioProgressText({ phase: "downloading", bytes: 12345678, total: 62914970 }), "下载中 12.3 / 62.9 MB（20%）");
assert.equal(audioProgressText({ phase: "downloading", bytes: 62914970, total: 62914970 }), "下载中 62.9 / 62.9 MB（100%）");
assert.equal(audioProgressText({ phase: "downloading", bytes: 70000000, total: 62914970 }), "下载中 70.0 / 62.9 MB（100%）");
assert.equal(audioProgressText({ phase: "downloading", bytes: 12345678, total: null }), "下载中 12.3 MB");
assert.equal(audioProgressText({ phase: "downloading", bytes: 12345678, total: 0 }), "下载中 12.3 MB");
assert.equal(audioProgressText({ phase: "downloading", bytes: 12345678, total: -1 }), "下载中 12.3 MB");
i18n.global.locale.value = "en";
assert.equal(audioProgressText({ phase: "generating", seconds: 3 }), "The server is generating the audio… (3 s elapsed)");
assert.equal(audioProgressText({ phase: "downloading", bytes: 12345678, total: 62914970 }), "Downloading 12.3 / 62.9 MB (20%)");
assert.equal(audioProgressText({ phase: "downloading", bytes: 12345678, total: null }), "Downloading 12.3 MB");
i18n.global.locale.value = "zh";

// readAudio: the bytes counted up step by step from the stream, the whole as one Blob (way share)
const chunked = () =>
  new ReadableStream<Uint8Array>({
    start(ctl) {
      ctl.enqueue(new Uint8Array([1, 2, 3]));
      ctl.enqueue(new Uint8Array([4, 5, 6]));
      ctl.close();
    },
  });
const steps: [number, number | null][] = [];
const blob = await readAudio(new Response(chunked(), { headers: { "content-length": "6" } }), (bytes, total) =>
  steps.push([bytes, total]),
);
assert.deepEqual(steps, [
  [0, 6],
  [3, 6],
  [6, 6],
]);
assert.equal(blob.size, 6);
const noLenSteps: [number, number | null][] = [];
const noLenBlob = await readAudio(new Response(chunked(), { headers: {} }), (bytes, total) => noLenSteps.push([bytes, total]));
assert.deepEqual(noLenSteps, [
  [0, null],
  [3, null],
  [6, null],
]);
assert.equal(noLenBlob.size, 6);
// a zero Content-Length is no usable total either
const zeroSteps: [number, number | null][] = [];
await readAudio(new Response(chunked(), { headers: { "content-length": "0" } }), (bytes, total) =>
  zeroSteps.push([bytes, total]),
);
assert.deepEqual(zeroSteps, [
  [0, null],
  [3, null],
  [6, null],
]);
// no body to stream: the whole blob at once
const nothing: [number, number | null][] = [];
const nothingBlob = await readAudio(new Response(null), (bytes, total) => nothing.push([bytes, total]));
assert.equal(nothingBlob.size, 0);
assert.deepEqual(nothing, [[0, null]]);
// reading the stream fails half way: the bytes so far were reported and the error comes out
let first = true;
const brokenStream = new ReadableStream<Uint8Array>({
  pull(ctl) {
    if (first) {
      first = false;
      ctl.enqueue(new Uint8Array([1, 2, 3]));
    } else ctl.error(new Error("connection lost"));
  },
});
const seenBroken: number[] = [];
await assert.rejects(
  readAudio(new Response(brokenStream, { headers: { "content-length": "6" } }), (bytes) => seenBroken.push(bytes)),
  /connection lost/,
);
assert.deepEqual(seenBroken, [0, 3]);
// this export's abort stops its fetch (the timeout stays when AbortSignal.timeout exists)
const ctl = new AbortController();
const signal = audioSignal(ctl);
assert.equal(signal.aborted, false);
ctl.abort();
assert.equal(signal.aborted, true);
// AbortSignal.timeout missing: no timeout, the export's own abort still works, as before
const timeout = AbortSignal.timeout;
try {
  Object.defineProperty(AbortSignal, "timeout", { value: undefined, configurable: true, writable: true });
  const ctl2 = new AbortController();
  const signal2 = audioSignal(ctl2);
  assert.equal(signal2, ctl2.signal);
  ctl2.abort();
  assert.equal(signal2.aborted, true);
} finally {
  Object.defineProperty(AbortSignal, "timeout", { value: timeout, configurable: true, writable: true });
}
console.log("export audio progress ok");
