// node --experimental-strip-types web/api.check.ts: a failed call says its HTTP status, 0 when nothing answered. The
// conversation page shows 找不到这段对话 on a 404 only; any other failure is a load to try again.
import assert from "node:assert/strict";
import { ApiError, beanBehind, card, caseText, chargeText, fold, get, hitSegments, holdLeft, lateBehind, micGap, type DeviceStatus, type Row } from "./src/lib/api.ts";
import { i18n } from "./src/i18n.ts";

async function failure(answer: () => Promise<Response>) {
  globalThis.fetch = answer;
  try {
    await get("/api/conversation/c1");
  } catch (e) {
    if (!(e instanceof ApiError)) throw e;
    return e.status;
  }
  assert.fail("no failure");
}
const reply = (status: number) => async () => Response.json({ detail: "no such conversation" }, { status });

assert.equal(await failure(reply(404)), 404);
assert.equal(await failure(reply(502)), 502);
assert.equal(await failure(async () => Promise.reject(new TypeError("Failed to fetch"))), 0);
// a Feishu bean's charging case, only when its status has one
i18n.global.locale.value = "zh";
assert.equal(caseText({ at: "", battery: 50, case_battery: 80 }), "充电仓 80%");
assert.equal(caseText({ at: "", battery: 50 }), "");
assert.equal(caseText(null), "");
assert.equal(chargeText("usb_idle"), "已插电 · 充电异常");
i18n.global.locale.value = "en";
assert.equal(chargeText("usb_idle"), "plugged in · charging issue");
i18n.global.locale.value = "zh";
// the recorder's card: blank (the app formats it), foreign (a GPT card, a damaged volume: a computer's job, never formatted)
assert.equal(card({ at: "", store: -19, total_kb: 0, card: "blank" }), "未格式化，可以在 App 的录音设备页格式化；在那之前只能实时上传");
assert.match(card({ at: "", store: -19, total_kb: 0, card: "foreign" }), /^无法识别/);
assert.equal(card({ at: "", store: -19, total_kb: 0, card: "none" }), "没插卡或没插好，只能实时上传");
const expired = { hold: null, hold_expired: { reason: "stale", seconds: 1200 } } as DeviceStatus;
assert.equal(holdLeft(expired), "补传等了 20 分钟没有进展，先定稿；之后到的更早录音会补转写");
i18n.global.locale.value = "en";
assert.equal(holdLeft(expired), "No backfill progress for 20 min, so finals went on; older audio arriving later will be transcribed afterwards.");
assert.equal(holdLeft({ hold: null } as DeviceStatus), "");
// a bean's recording not on its phone yet: held by the live page, until the bean stops, being read; none when stale
const now = Date.parse("2026-11-07T13:25:00");
const bean = (hw: object, at = "2026-11-07T13:24:30") => ({
  device: "D3200-0000",
  hw: { at, ...hw },
});
i18n.global.locale.value = "zh";
assert.equal(
  beanBehind(bean({ backlog_s: 2529, backlog_held: "live", backlog_eta_s: 1264 }), now),
  "D3200-0000 上还有 42 分钟录音没传到手机：此页开着时只传实时，关掉此页后开始补，约 21 分钟",
);
assert.equal(
  beanBehind(bean({ backlog_s: 120, backlog_held: "recording" }), now),
  "D3200-0000 上还有 2 分钟录音没传到手机，录音豆停录后补",
);
assert.equal(
  beanBehind(bean({ backlog_s: 2160, backlog_eta_s: 1080 }), now),
  "D3200-0000 上还有 36 分钟录音没传到手机，正在补，约 18 分钟",
);
assert.equal(beanBehind(bean({ backlog_s: 2160 }, "2026-11-07T13:20:00"), now), "");
assert.equal(beanBehind(bean({ battery: 50 }), now), "");
assert.equal(beanBehind({ device: "LR-P3-0000", hw: null }, now), "");
i18n.global.locale.value = "en";
assert.equal(
  beanBehind(bean({ backlog_s: 2160, backlog_eta_s: 1080 }), now),
  "36 min of D3200-0000's audio is still only on the bean; fetching it, about 18 min",
);
console.log("api check ok");
// a silent stretch of a phone recording with its microphone: why, in words; an unknown reason is the system's
i18n.global.locale.value = "zh";
const gap = { device: "p", kind: "mic", reason: "call", from: "2026-10-24T14:05:03.000", to: "2026-10-24T14:32:51.000" } as const;
assert.equal(micGap(gap), "14:05–14:32 手机没录到声音：通话中");
assert.equal(micGap({ ...gap, reason: "other_app", to: null }, true), "14:05 起麦克风被其他 App 占用");
assert.equal(micGap({ ...gap, reason: "new_one" }, true), "14:05–14:32 系统暂停了录音");
assert.equal(micGap({ ...gap, reason: "interrupted" }, true), "14:05–14:32 通话中，或麦克风被其他 App 占用");
// rows folded: media as before (a run of 3), or by kind (media_view: every run, a media run and a broadcast run apart)
const rs = ["m", "m", "m", "", "b", "m"].map((k, i) => ({ id: i, start: String(i), end: String(i), text: k }) as unknown as Row);
const media = (r: Row) => !!r.text;
assert.deepEqual(fold(rs, media).map((g) => (g.k === "fold" ? `F${g.rows.length}` : g.media ? "g" : "r")), ["F3", "r", "g", "g"]);
const kind = (r: Row) => (r.text === "m" ? "media" : r.text === "b" ? "broadcast" : false);
assert.deepEqual(fold(rs, kind, 1).map((g) => (g.k === "fold" ? `${g.kind}${g.rows.length}` : "r")), ["media3", "r", "broadcast1", "media1"]);
// late audio on the server not transcribed yet: its stretches, and about how long; no number when unknown
const late = (p: DeviceStatus["late_pending"]) => lateBehind({ device: "D3200-0000", late_pending: p });
i18n.global.locale.value = "zh";
assert.equal(
  late({ spans: [["2026-12-02T19:08:36", "2026-12-02T20:06:30"]], eta_s: 250, deferred: false }),
  "补传音频转写中：D3200-0000 19:08–20:06，约还要 4 分钟",
);
assert.equal(
  late({ spans: [["2026-12-02T09:00:00", "2026-12-02T09:30:00"], ["2026-12-02T19:08:36", "2026-12-02T20:06:30"]], eta_s: 20, deferred: false }),
  "补传音频转写中：D3200-0000 09:00–09:30、19:08–20:06，约还要 1 分钟",
);
assert.equal(
  late({ spans: [["2026-12-02T19:08:36", "2026-12-02T20:06:30"]], eta_s: null, deferred: false }),
  "补传音频转写中：D3200-0000 19:08–20:06",
);
assert.equal(
  late({ spans: [["2026-12-02T19:08:36", "2026-12-02T20:06:30"]], eta_s: null, deferred: true }),
  "补传音频已收到：D3200-0000 19:08–20:06，等当前对话结束后转写",
);
assert.equal(late(null), "");
assert.equal(late(undefined), "");
i18n.global.locale.value = "en";
assert.equal(
  late({ spans: [["2026-12-02T19:08:36", "2026-12-02T20:06:30"]], eta_s: 250, deferred: false }),
  "Transcribing late audio: D3200-0000 19:08–20:06, about 4 min left",
);
// search hit highlight segments: short sentences keep full text, long sentences window around the first match
assert.deepEqual(hitSegments("讨论了 Docker 部署和蓝牙断连", [[4, 10], [14, 16]]), [
  { text: "讨论了 ", hit: false },
  { text: "Docker", hit: true },
  { text: " 部署和", hit: false },
  { text: "蓝牙", hit: true },
  { text: "断连", hit: false },
]);
const longText = "前情提要".repeat(25) + "声纹识别效果不错" + "后续内容".repeat(10);
const longSegs = hitSegments(longText, [[100, 102]], 50);
assert.equal(longSegs[0].text, "…");
assert.equal(longSegs.some((s) => s.hit && s.text === "声纹"), true);
assert.equal(longSegs.at(-1)?.text, "…");
