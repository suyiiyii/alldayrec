// node --experimental-strip-types web/api.check.ts: a failed call says its HTTP status, 0 when nothing answered. The
// conversation page shows 找不到这段对话 on a 404 only; any other failure is a load to try again.
import assert from "node:assert/strict";
import {
  ApiError,
  beanBehind,
  card,
  caseText,
  chargeText,
  clearVoiceprints,
  configureAuthHooks,
  fold,
  get,
  getAudioRetention,
  getVoiceprintState,
  hitSegments,
  holdLeft,
  lateBehind,
  requeueLate,
  logoutSession,
  micGap,
  setAudioRetention,
  type DeviceStatus,
  type Row,
  storageText,
} from "./src/lib/api.ts";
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
assert.equal(card({ at: "", store: 0, free_kb: 15872, total_kb: 16282 }), "剩 15.5 / 15.9 MB"); // was 0.0 / 0.0 GB
assert.equal(card({ at: "", store: 0, free_kb: 31160000, total_kb: 31162368 }), "剩 29.7 / 29.7 GB");
assert.equal(storageText(15872, 16282), "15.5 MB"); // LR-R2C's flash: was 0.0 GB
assert.equal(storageText(0, 16282), "0.0 MB");
assert.equal(storageText(500000, 31162368), "0.5 GB"); // a big card nearly full stays in GB
assert.equal(storageText(-20, 16282), "0.0 MB"); // not -0.0
assert.equal(storageText(99999, 16282), "15.9 MB"); // never more than there is
for (const [free, total] of [[0, 0], [5, undefined], [undefined, 16282], [null, 16282], [NaN, 16282], [5, NaN], [5, -1]] as const) {
  assert.equal(storageText(free, total), "—");
  assert.equal(card({ at: "", store: 0, free_kb: free as number, total_kb: total }), "—");
}
assert.equal(card({ at: "", store: 0, free_kb: 99999, total_kb: 16282 }), "剩 15.9 / 15.9 MB");
assert.equal(card({ at: "", store: 0, free_kb: -20, total_kb: 16282 }), "剩 0.0 / 15.9 MB");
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
// Sum audio, not gaps or elapsed processing time. Round only after combining devices.
const span = (start: string, end: string): [string, string] => [`2026-12-02T${start}`, `2026-12-02T${end}`];
const pending = { spans: [span("09:00:00", "09:30:00"), span("19:08:36", "20:06:30")], eta_s: 20, deferred: false };
i18n.global.locale.value = "zh";
assert.equal(lateBehind([{ late_pending: pending }]), "收到约 88 分钟离线补传录音，正在整理。");
const piece = (minutes: number) => ({ spans: 1, minutes });
const late = [
  { late: { waiting: piece(3.4), failed: piece(90), done: piece(20) }, late_pending: pending },
  { late: { deferred: piece(2.4), processing: piece(0.4) } },
];
assert.equal(lateBehind(late), "收到约 6 分钟离线补传录音，正在整理。");
assert.equal(lateBehind([{ late_pending: null }, {}, { late: { failed: piece(1) } }]), "");
assert.equal(lateBehind([{ late: { waiting: piece(0.1) } }]), "收到约 1 分钟离线补传录音，正在整理。");
i18n.global.locale.value = "en";
assert.equal(lateBehind(late), "Processing about 6 min of recordings uploaded after reconnecting.");
const retries: string[] = [];
globalThis.fetch = async (url, init) => {
  retries.push(`${init?.method} ${url}`);
  return Response.json({ requeued: 1 });
};
assert.equal((await requeueLate("phone & mic")).requeued, 1);
await requeueLate();
assert.deepEqual(retries, ["POST /api/late-requeue?device=phone%20%26%20mic", "POST /api/late-requeue"]);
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

// Audio retention, voiceprint clear, and single-flight 401 refresh/logout hooks
{
  let token = "expired-access";
  let refreshCount = 0;
  let unauthorizedCount = 0;
  let logoutCalls = 0;
  let deleteVpCalls = 0;
  let savedDays: number | null | undefined = undefined;

  configureAuthHooks({
    getAccessToken: () => token,
    onUnauthorized: () => {
      unauthorizedCount++;
    },
  });

  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input);
    const method = init?.method ?? "GET";
    const auth = new Headers(init?.headers).get("Authorization");
    if (url === "/api/auth/refresh" && method === "POST") {
      refreshCount++;
      await new Promise((r) => setTimeout(r, 10));
      token = "fresh-access";
      return Response.json({ access_token: token }, { status: 200 });
    }
    if (url === "/api/auth/logout" && method === "POST") {
      logoutCalls++;
      return Response.json({ ok: true }, { status: 200 });
    }
    if (auth !== "Bearer fresh-access") {
      return Response.json({ detail: "expired" }, { status: 401 });
    }
    if (url === "/api/audio-retention" && method === "GET") {
      return Response.json({ audio_retention_days: null, mode: "forever", allowed: [null, 0, 30, 90] });
    }
    if (url === "/api/audio-retention" && method === "PUT") {
      const parsed = JSON.parse(String(init?.body ?? "{}")) as { audio_retention_days: number | null };
      savedDays = parsed.audio_retention_days;
      return Response.json({ audio_retention_days: savedDays, mode: savedDays === null ? "forever" : `${savedDays}d`, allowed: [null, 0, 30, 90] });
    }
    if (url === "/api/voiceprints/state" && method === "GET") {
      return Response.json({ voice_learning_state: "active", allowed: true });
    }
    if (url === "/api/voiceprints" && method === "DELETE") {
      deleteVpCalls++;
      return Response.json({ ok: true });
    }
    return Response.json({ detail: "not found" }, { status: 404 });
  }) as typeof fetch;

  // Concurrent 401 calls share a single POST /api/auth/refresh and both replay cleanly.
  const [ret, vp] = await Promise.all([getAudioRetention(), getVoiceprintState()]);
  assert.equal(refreshCount, 1);
  assert.equal(ret.audio_retention_days, null);
  assert.equal(vp.voice_learning_state, "active");

  const updated = await setAudioRetention(30);
  assert.equal(savedDays, 30);
  assert.equal(updated.audio_retention_days, 30);

  const cleared = await clearVoiceprints();
  assert.equal(deleteVpCalls, 1);
  assert.equal(cleared.ok, true);

  await logoutSession("ref-1");
  assert.equal(logoutCalls, 1);

  // When refresh fails, onUnauthorized fires and 401 ApiError is thrown without looping.
  token = "revoked";
  globalThis.fetch = (async () => Response.json({ detail: "unauthorized" }, { status: 401 })) as typeof fetch;
  await assert.rejects(() => getAudioRetention(), (e: unknown) => e instanceof ApiError && e.status === 401);
  assert.equal(unauthorizedCount, 1);

  // Self-hosted default (authHooks == null): 401 must NOT probe /api/auth/refresh.
  configureAuthHooks(null);
  const selfHostedUrls: string[] = [];
  globalThis.fetch = (async (input: RequestInfo | URL) => {
    selfHostedUrls.push(String(input));
    return Response.json({ detail: "unauthorized" }, { status: 401 });
  }) as typeof fetch;
  await assert.rejects(() => getAudioRetention(), (e: unknown) => e instanceof ApiError && e.status === 401);
  assert.deepEqual(selfHostedUrls, ["/api/audio-retention"]);
}
