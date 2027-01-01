// node --experimental-strip-types progress.check.ts: historical imports have audio progress, live recorders lag.
import assert from "node:assert/strict";
import { createServer } from "vite-plus";
import { h, nextTick, ref } from "vue";
import { compilePage, node, renderer, text, type Node } from "./checkPage.ts";
import { i18n } from "./src/i18n.ts";
import { caughtUp, delayed, type DeviceStatus, type Row } from "./src/lib/api.ts";
import { importLine, catchingUp, showLiveLag } from "./src/lib/progress.ts";

const imported = {
  device: "import-synthetic",
  recording: false,
  import_progress: { done_s: 120, total_s: 600 },
  arrival: { at: Date.now(), lag_s: 86400 * 100 },
} as DeviceStatus;
i18n.global.locale.value = "zh";
assert.equal(importLine(imported), "已转写 2 / 10 分钟音频");
assert.equal(showLiveLag(imported), false);
assert.equal(showLiveLag({ ...imported, recording: true }), false);
assert.equal(showLiveLag({ device: "recorder-demo", recording: true } as DeviceStatus), true);
assert.equal(showLiveLag({ device: "recorder-demo", recording: false } as DeviceStatus), false);
const at = (seconds: number) => new Date(seconds * 1000).toISOString();
const recorder = { device: "test", recording: true, received_to: at(301), latency_s: 45 } as DeviceStatus;
const draft = (seconds: number, source = "test") => ({ state: "draft", source, start: at(seconds) }) as Row;
assert.equal(catchingUp(recorder, "", []), false);
assert.equal(catchingUp({ ...recorder, left_s: 30 }, at(0), []), false);
assert.equal(catchingUp(recorder, at(0), [draft(200), draft(179)]), false);
assert.equal(catchingUp(recorder, at(0), [draft(180), draft(30, "other")]), true);
assert.equal(catchingUp(recorder, at(122), []), false);
assert.equal(catchingUp(recorder, at(121), []), true);
assert.equal(catchingUp({ ...recorder, standby: "other" }, at(0), []), false);
assert.equal(catchingUp({ ...recorder, import_progress: imported.import_progress }, at(0), []), false);
assert.equal(caughtUp({ left_s: 60 }), true);
assert.equal(delayed(301.5), false);
assert.equal(delayed(599), false);
assert.equal(delayed(600), true);
i18n.global.locale.value = "en";
assert.equal(importLine(imported), "Transcribed 2 / 10 min of audio");
assert.equal(
  importLine({ ...imported, import_progress: { done_s: 600, total_s: 600 } }),
  "Transcribed 10 / 10 min of audio",
);
assert.equal(
  importLine({ ...imported, import_progress: { done_s: 30, total_s: 90 } }),
  "Transcribed 0.5 / 1.5 min of audio",
);
assert.equal(importLine({ device: "recorder-demo" } as DeviceStatus), "");

const sections = (n: Node): Node[] => (n.tag === "section" ? [n] : n.children.flatMap(sections));
const live = {
  ...imported,
  device: "recorder-demo",
  import_progress: null,
  recording: true,
  left_s: 60,
  queued: 1,
  rate: 2,
  eta_s: 30,
  arrival: { at: Date.now(), lag_s: 8 },
};
let status = { recording: true, devices: [imported, live] };
const sockets: Socket[] = [];
class Socket {
  onmessage?: (e: { data: string }) => void;
  onopen?: () => void;
  onclose?: () => void;
  constructor() {
    sockets.push(this);
  }
  send() {}
  close() {}
}
Object.assign(globalThis, {
  window: { setInterval: () => 0, setTimeout: () => 0, addEventListener() {}, removeEventListener() {} },
  document: { cookie: "", hidden: false, addEventListener() {}, removeEventListener() {} },
  location: { protocol: "https:", host: "example.test", origin: "https://example.test" },
  cancelAnimationFrame() {},
  WebSocket: Socket,
});
let memoryRequests = 0;
globalThis.fetch = async (input) => {
  if (String(input).startsWith("/api/memory")) memoryRequests++;
  return Response.json(
    String(input).startsWith("/api/status")
      ? status
      : String(input).startsWith("/api/calls")
        ? { calls: [] }
        : String(input).startsWith("/api/devices")
          ? {
              devices: [{ id: "history", raw_device: null, alias: "Tape recorder", archived: false }],
              import_sources: { "import-synthetic": "history" },
            }
          : [],
  );
};
const server = await createServer({
  configFile: false,
  server: { middlewareMode: true },
  plugins: [
    {
      name: "check-client-vue",
      transform(source, id) {
        if (id.endsWith("/lib/importStart.ts"))
          return "export const duration = async () => 1, guess = async f => ({ at: f.lastModified, from: 'modified' });";
        if (!id.endsWith(".vue")) return;
        // a device card as a section with its name, for the order on 我的
        if (id.endsWith("/components/DeviceCard.vue"))
          return 'import { h } from "vue"; export default { props: ["d"], render() { return h("section", this.d.device) } }';
        if (!/\/(pages\/(Progress|Import|Me)|components\/MeRow)\.vue$/.test(id))
          return "export default { render: () => null }";
        return compilePage(source, id);
      },
    },
  ],
});
try {
  const { default: Page } = await server.ssrLoadModule("/src/pages/Progress.vue");
  const { default: ImportPage } = await server.ssrLoadModule("/src/pages/Import.vue");
  // A slow or failed registry lookup must never race a direct /api/chunks upload. Only the old
  // server's explicit 404 permits this. A retry of a failed file reuses its successful reservation.
  const realFetch = globalThis.fetch;
  const findAll = (n: Node, tag: string): Node[] => n.tag === tag ? [n] : n.children.flatMap((c) => findAll(c, tag));
  const tick = async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
    await nextTick();
  };
  for (const legacy of [false, true]) {
    const calls: string[] = [];
    let answer!: (response: Response) => void;
    globalThis.fetch = async (input, options) => {
      const path = String(input);
      if (path === "/api/devices") return new Promise<Response>((resolve) => (answer = resolve));
      if (path === "/api/import-batches") {
        calls.push("reserve");
        return Response.json({ batch: JSON.parse(String(options?.body)).batch });
      }
      if (path.startsWith("/api/chunks/end")) {
        calls.push("end");
        return Response.json({ ok: true });
      }
      return realFetch(input, options);
    };
    Object.assign(globalThis, { XMLHttpRequest: class {
      upload = {};
      status = 200;
      responseText = '{"seconds":1}';
      onload!: () => void;
      open() {}
      setRequestHeader() {}
      send() {
        calls.push("file");
        if (calls.filter((c) => c === "file").length === 2) this.status = 503;
        this.onload();
      }
    } });
    const dom = node("root");
    const batchApp = renderer.createApp(ImportPage);
    batchApp.component("RouterLink", { render: () => null });
    batchApp.mount(dom);
    const files = [1, 2].map((n) => ({ name: `clip-${n}.wav`, lastModified: 1700000000000 + n * 2000 }));
    await findAll(dom, "input")[0].props.onChange({ target: { files } });
    await tick();
    const send = () => findAll(dom, "button").find((b) => b.props.class?.includes("go"))!;
    const retry = () => findAll(dom, "button").find((b) => b.props.class === "btn")!;
    assert.ok(send().props.disabled);
    await send().props.onClick();
    assert.deepEqual(calls, []);
    if (!legacy) {
      answer(Response.json({}, { status: 500 }));
      await tick();
      assert.ok(send().props.disabled);
      await send().props.onClick();
      assert.deepEqual(calls, []);
      void retry().props.onClick();
      await tick();
      assert.ok(send().props.disabled);
    }
    answer(legacy ? Response.json({}, { status: 404 }) : Response.json({ devices: [], import_sources: {} }));
    await tick();
    assert.ok(!send().props.disabled);
    await send().props.onClick();
    await tick();
    await retry().props.onClick();
    await tick();
    assert.deepEqual(calls, [...(legacy ? [] : ["reserve"]), "file", "file", "file", "end"]);
    batchApp.unmount();
  }
  globalThis.fetch = realFetch;
  const { i18n: pageI18n } = await server.ssrLoadModule("/src/i18n.ts");
  for (const [locale, estimate] of [
    ["zh", null],
    ["en", null],
    ["zh", 120],
    ["en", 120],
  ] as const) {
    status = {
      recording: true,
      devices: [
        { ...imported, left_s: 480, eta_s: estimate },
        live,
        { ...live, device: "recorder-spare", standby: "recorder-demo" },
      ],
    };
    Object.assign(status, { device: live.device, final_latency_s: 2.5, behind_s: 0 });
    pageI18n.global.locale.value = locale;
    const root = node("root");
    const app = renderer.createApp(Page);
    app.component("RouterLink", { template: "", render: () => null });
    app.mount(root);
    await new Promise((resolve) => setTimeout(resolve, 0));
    await nextTick();
    const cards = sections(root);
    const batch = cards.find((c) => text(c).includes("import-synthetic"))!;
    const recorder = cards.find((c) => text(c).startsWith("recorder-demo"))!;
    assert.ok(batch && recorder, "the real progress page renders both sources");
    assert.match(
      text(batch),
      locale === "zh" ? /已转写 2 \/ 10 分钟音频/ : /Transcribed 2 \/ 10 min of audio/,
    );
    assert.doesNotMatch(text(batch), /实时延迟|Live lag|待处理|Left/);
    if (estimate) assert.match(text(batch), locale === "zh" ? /预计完成.*约 2 分钟/ : /ETA.*2 min/);
    else assert.doesNotMatch(text(batch), /预计完成|ETA/);
    assert.match(text(recorder), locale === "zh" ? /实时延迟/ : /Live lag/);
    assert.match(text(recorder), /8/);
    // The details still identify the recorder that this standby belongs to.
    const spare = cards.find((c) => text(c).includes("recorder-spare"))!;
    assert.match(text(spare), locale === "zh" ? /和 recorder-demo 在同一处/ : /With recorder-demo/);
    assert.doesNotMatch(text(recorder), /在同一处|With recorder/);
    // New audio is still arriving, but a minute of this recorder's audio awaits finalization.
    const checkFinal = (seconds: number, bad: boolean) => {
      const sec = (n: number) => pageI18n.global.t("common.sec", { n });
      const expected = pageI18n.global.t("progress.finalVal", { v: sec(2.5), b: sec(seconds) });
      const find = (n: Node): Node[] => (n.text === expected ? [n] : n.children.flatMap(find));
      const [line] = find(sections(root)[0]);
      assert.ok(line, expected);
      assert.equal(String(line.props.class ?? "").split(" ").includes("bad"), bad);
    };
    checkFinal(60, false);
    sockets.at(-1)!.onmessage!({
      data: JSON.stringify({ ...status, type: "status",
        devices: status.devices.map((d) => d.device === live.device ? { ...d, left_s: 600 } : d) }),
    });
    await nextTick();
    checkFinal(600, true);
    // A pause still counts as recording for two minutes. No audio is left on this recorder.
    sockets.at(-1)!.onmessage!({
      data: JSON.stringify({
        ...status,
        type: "status",
        behind_s: 88.3,
        devices: status.devices.map((d) =>
          d.device === live.device ? { ...d, left_s: 0, queued: 0 } : d,
        ),
      }),
    });
    await nextTick();
    checkFinal(0, false);
    app.unmount();
    const history = node("root");
    Object.assign(status, {
      imports: [
        {
          device: imported.device,
          audio_start: "2026-01-01T10:00:00",
          audio_end: "2026-01-01T10:10:00",
        },
      ],
    });
    const historyApp = renderer.createApp(ImportPage);
    historyApp.component("RouterLink", {
      setup:
        (_, { slots }) =>
        () =>
          h("a", slots.default?.()),
    });
    historyApp.mount(history);
    await new Promise((resolve) => setTimeout(resolve, 0));
    await nextTick();
    assert.match(
      text(history),
      locale === "zh" ? /已转写 2 \/ 10 分钟音频/ : /Transcribed 2 \/ 10 min of audio/,
    );
    assert.doesNotMatch(text(history), /还剩|Transcribing, about/);
    assert.match(text(history), /Tape recorder/);
    historyApp.unmount();
  }
  // the cards keep their places while the status every 2 s says another device's audio came last: a tap meant for
  // one card's 日志 lands on it (11-13: the cards swapped under the finger, 日志 went nowhere or to the other device)
  pageI18n.global.locale.value = "zh";
  const card = (device: string, received_to: string) => ({ ...live, device, received_to });
  status = {
    recording: true,
    devices: [card("LR-P3-0002", "2026-01-01T10:00:02"), card("LR-N4-0001", "2026-01-01T10:00:00")],
  };
  const root = node("root");
  const app = renderer.createApp(Page);
  app.component("RouterLink", { template: "", render: () => null });
  app.mount(root);
  await new Promise((resolve) => setTimeout(resolve, 0));
  await nextTick();
  const order = () => sections(root).flatMap((c) => text(c).match(/LR-\w+-\d+/) ?? []);
  const before = order();
  assert.deepEqual(before, ["LR-N4-0001", "LR-P3-0002"]);
  sockets.at(-1)!.onmessage!({
    data: JSON.stringify({
      type: "status",
      recording: true,
      devices: [
        card("LR-P3-0002", "2026-01-01T10:00:02"),
        card("LR-N4-0001", "2026-01-01T10:00:04"),
      ],
    }),
  });
  await nextTick();
  assert.deepEqual(order(), before);
  assert.ok(!text(root).includes("测试连接"));
  sockets.at(-1)!.onmessage!({
    data: JSON.stringify({ ...status, type: "status", asr: { paused: true, error: "auth" } }),
  });
  await tick();
  const testButtons = () => findAll(root, "button").filter((b) => text(b) === "测试连接");
  assert.equal(testButtons().length, 1);
  assert.match(text(root), /已暂停.*密钥/);
  globalThis.fetch = async (input, options) => {
    assert.equal(String(input), "/api/asr/test");
    assert.equal(options?.method, "POST");
    assert.equal(options.body, undefined);
    return Response.json({ ok: true, timing: "vad" });
  };
  await testButtons()[0].props.onClick();
  await tick();
  assert.match(text(root), /8 到 15 秒.*连接成功/);
  globalThis.fetch = realFetch;
  app.unmount();
  // 我的: its device cards, recent and folded, keep their places the same way
  const { default: MePage } = await server.ssrLoadModule("/src/pages/Me.vue");
  const { t } = await server.ssrLoadModule("/src/i18n.ts");
  const rec = (device: string, audio_end: string) => ({
    device,
    audio_start: audio_end,
    audio_end,
    hw: null,
  });
  const old = "2020-01-01T10:00:00";
  Object.assign(status, {
    recorders: [
      rec("LR-P3-0002", "2026-01-01T10:00:02"),
      rec("LR-N4-0001", "2026-01-01T10:00:00"),
      rec("LR-X1-0004", old),
      rec("LR-X1-0003", old),
    ],
  });
  const me = node("root");
  const meApp = renderer.createApp(MePage);
  const link = { render(this: any) { return h("a", this.$slots.default?.()); } };
  meApp.component("RouterLink", link);
  meApp.mount(me);
  await new Promise((resolve) => setTimeout(resolve, 0));
  await nextTick();
  const meOrder = () => sections(me).flatMap((c) => text(c).match(/LR-\w+-\d+/) ?? []);
  assert.deepEqual(meOrder(), ["LR-N4-0001", "LR-P3-0002", "LR-X1-0003", "LR-X1-0004"]);
  sockets.at(-1)!.onmessage!({
    data: JSON.stringify({
      ...status,
      type: "status",
      recorders: [
        rec("LR-N4-0001", "2026-01-01T10:00:04"),
        rec("LR-P3-0002", "2026-01-01T10:00:02"),
        rec("LR-X1-0003", old),
        rec("LR-X1-0004", old),
      ],
    }),
  });
  await nextTick();
  assert.deepEqual(meOrder(), ["LR-N4-0001", "LR-P3-0002", "LR-X1-0003", "LR-X1-0004"]);
  assert.equal(memoryRequests, 0, "no memory queries when disabled");
  // a browser: the server it is connected to, a phone to connect, and what the server keeps set here
  const has = (root: Node, key: string, id: string) => findAll(root, key).some((n) => n.props["data-testid"] === id);
  assert.match(text(me), /example\.test/);
  assert.ok(has(me, "section", "me-server"));
  assert.ok(text(me).includes(t("me.connect")));
  // the server gone after a status: the card says so and offers a retry once the socket stayed down, the devices stay
  const realTimeout = globalThis.setTimeout;
  let late: (() => void) | undefined;
  const socket = sockets.at(-1)!;
  socket.onopen!();
  await nextTick();
  globalThis.setTimeout = ((f: () => void) => ((late = f), 0)) as any;
  socket.onclose!();
  await nextTick();
  globalThis.setTimeout = realTimeout;
  assert.ok(!text(me).includes(t("me.unreachable")), "no word on a short drop");
  late!();
  await nextTick();
  assert.ok(text(me).includes(t("me.unreachable")));
  assert.equal(meOrder().length, 4);
  await findAll(me, "button").find((n) => text(n) === t("common.retry"))!.props.onClick();
  await tick();
  assert.ok(!text(me).includes(t("me.unreachable")));
  meApp.unmount();
  // a first load the server refused, then a retry: what was missing comes too, what was there is not asked for again
  const okFetch = globalThis.fetch;
  let up = false;
  const asked: string[] = [];
  globalThis.fetch = async (input) => {
    const path = String(input);
    asked.push(path);
    if (path.startsWith("/api/reports")) return Response.json([]);
    if (!up) return new Response("", { status: 503 });
    if (path.startsWith("/api/audio-retention"))
      return Response.json({ audio_retention_days: 30, allowed: [null, 90, 30, 0] });
    if (path.startsWith("/api/voiceprints/state")) return Response.json({ voice_learning_state: "active" });
    return okFetch(input);
  };
  const open = async (view?: string) => {
    const root = node("root");
    const app = renderer.createApp(MePage, { view });
    app.component("RouterLink", link);
    app.mount(root);
    await tick();
    return { root, app };
  };
  const parts = [t("me.retention"), t("me.clearVoiceprints")];
  const back = async (how: (root: Node) => unknown) => {
    up = false;
    const { root, app } = await open();
    for (const part of parts) assert.ok(!text(root).includes(part), part);
    up = true;
    asked.length = 0;
    await how(root);
    for (let i = 0; i < 5; i++) await tick();
    for (const part of parts) assert.ok(text(root).includes(part), part);
    assert.ok(asked.includes("/api/devices"));
    assert.ok(!asked.some((path) => path.startsWith("/api/reports")), "a part that came is not asked for again");
    app.unmount();
  };
  await back((root) => findAll(root, "button").find((n) => text(n) === t("common.retry"))!.props.onClick());
  await back(() => sockets.at(-1)!.onopen!());
  globalThis.fetch = okFetch;
  // the app opens it without what it has on pages of its own, and the language alone
  const at = async (search: string) => {
    const { root, app } = await open(new URLSearchParams(search).get("view") ?? undefined);
    const words = text(root);
    app.unmount();
    return { words, rows: ["me.stars", "me.ai", "me.about", "me.lang", "me.retention", "me.groupGeneral", "me.advanced", "me.records", "me.todos", "me.reports", "me.noDevices"].filter((k) => words.includes(t(k))) };
  };
  const some = (r: string[]) => r.filter((k) => k !== "me.noDevices");
  assert.deepEqual(some((await at("?view=records")).rows), ["me.stars", "me.ai", "me.about", "me.groupGeneral", "me.records", "me.todos", "me.reports"]);
  assert.deepEqual((await at("?view=language")).rows, ["me.lang"]);
  assert.deepEqual((await at("?view=saved")).rows, ["me.stars", "me.reports"]);
  assert.deepEqual(some((await at("?view=devices")).rows), []);  // the device cards only
  assert.ok((await at("")).rows.includes("me.advanced"));
  // each view asks for its own parts only: the devices' refusal is no toast over the starred sentences
  const { toasted } = await server.ssrLoadModule("/src/lib/toast.ts");
  const calm = toasted.n;
  globalThis.fetch = async (input) => {
    asked.push(String(input));
    return String(input).startsWith("/api/devices") ? new Response("", { status: 503 }) : okFetch(input);
  };
  const all = ["/api/devices", "/api/todos/due", "/api/reports", "/api/stars", "/api/audio-retention", "/api/voiceprints/state"];
  const came = () => all.filter((p) => asked.some((path) => path.startsWith(p)));
  const viewed = ref("saved");
  asked.length = 0;
  const switching = renderer.createApp({ render: () => h(MePage, { view: viewed.value }) });
  switching.component("RouterLink", link);
  switching.mount(node("root"));
  await tick();
  assert.deepEqual(came(), ["/api/reports", "/api/stars"]);
  sockets.at(-1)!.onopen!(); // a reconnect: nothing of another view either
  await tick();
  assert.ok(!came().includes("/api/devices"));
  assert.equal(toasted.n, calm);
  for (const [view, parts] of [["language", []], ["devices", ["/api/devices"]], ["records", ["/api/devices", "/api/todos/due"]]] as const) {
    asked.length = 0;
    viewed.value = view; // what it lacks is asked for now, what came is not again
    await tick();
    assert.deepEqual(came(), parts, view);
  }
  assert.ok(toasted.n > calm);
  switching.unmount();
  // a refusal that comes after the view was left is not said there; back on the devices they are asked for again
  let refuse: (() => void) | undefined;
  globalThis.fetch = async (input) => {
    asked.push(String(input));
    if (!String(input).startsWith("/api/devices")) return okFetch(input);
    await new Promise<void>((resolve) => (refuse = resolve));
    return new Response("", { status: 503 });
  };
  const leaving = renderer.createApp({ render: () => h(MePage, { view: viewed.value }) });
  leaving.component("RouterLink", link);
  viewed.value = "devices";
  leaving.mount(node("root"));
  await tick();
  const said = toasted.n;
  viewed.value = "saved";
  await tick();
  refuse!();
  await tick();
  assert.equal(toasted.n, said, "a late refusal of another view");
  asked.length = 0;
  viewed.value = "devices";
  await tick();
  assert.deepEqual(came(), ["/api/devices"]);
  refuse!();
  await tick();
  assert.equal(toasted.n, said + 1, "one of this view");
  sockets.at(-1)!.onopen!(); // asked once more, and the page closed before the answer
  await tick();
  leaving.unmount();
  refuse!();
  await tick();
  assert.equal(toasted.n, said + 1, "a closed page");
} finally {
  await server.close();
}
console.log("progress check ok: import audio progress and live delay, zh/en page rendering");
