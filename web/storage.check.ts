// node --experimental-strip-types storage.check.ts: a recorder's free space on 我的's device card and on the web recorder.
import assert from "node:assert/strict";
import { createServer } from "vite-plus";
import { compilePage, node, renderer, text, type Node } from "./checkPage.ts";

const sent: string[] = [];
Object.assign(globalThis, {
  window: { setInterval: () => 0, addEventListener() {}, removeEventListener() {} },
  document: { cookie: "", documentElement: {}, addEventListener() {}, removeEventListener() {} },
  location: { protocol: "https:", host: "example.test", origin: "https://example.test" },
  addEventListener() {},
  removeEventListener() {},
  localStorage: { device: "web-test", source: "ble", lang: "zh" },
});
globalThis.fetch = async (input) => (sent.push(String(input)), Response.json({}));
// a recorder with an empty stream; TIME: store (int16) at 6, free and total KB at 8 and 12
let state: DataView;
const at = (uuid: string) => {
  const c = {
    oncharacteristicvaluechanged: (_: unknown) => {},
    startNotifications: async () => {},
    readValue: async () => (uuid === "battery_level" ? new DataView(new Uint8Array([64]).buffer) : state),
    writeValueWithResponse: async (b: Uint8Array) => {
      const answer = { 1: [0x80, 0, 1, 0, 0, 0], 2: [0x82] }[b[0]!];
      if (uuid.startsWith("7c3e0002") && answer)
        c.oncharacteristicvaluechanged({ target: { value: new DataView(new Uint8Array(answer).buffer) } });
    },
  };
  return c;
};
const gatt = { connect: async () => gatt, disconnect() {}, getPrimaryService: async () => ({ getCharacteristic: async (uuid: string) => at(uuid) }) };
Object.defineProperty(globalThis, "navigator", {
  value: { userAgent: "", language: "zh", bluetooth: { requestDevice: async () => ({ name: "LR-TEST", gatt, addEventListener() {} }) } },
});

const server = await createServer({
  configFile: false,
  server: { middlewareMode: true },
  plugins: [{ name: "check-client-vue", transform: (source, id) => (id.endsWith(".vue") ? compilePage(source, id) : undefined) }],
});
const find = (n: Node, tag: string): Node | undefined => (n.tag === tag ? n : n.children.map((c) => find(c, tag)).find(Boolean));
const mount = (page: object, props = {}) => {
  const root = node("root"), app = renderer.createApp(page, props);
  app.component("RouterLink", { render(this: any) { return this.$slots.default?.(); } });
  app.mount(root);
  return { root, app };
};
try {
  const { default: DeviceCard } = await server.ssrLoadModule("/src/components/DeviceCard.vue");
  const { default: Record } = await server.ssrLoadModule("/src/pages/Record.vue");
  const { setLang } = await server.ssrLoadModule("/src/i18n.ts");
  setLang("zh");
  for (const [free, total, says, label] of [
    [15872, 16282, "15.5 MB", "存储卡剩余"],
    [99999, 16282, "15.9 MB", "存储卡剩余"],
    [0, 16282, "0.0 MB", "存储卡剩余"],
    [0, 0, "—", "存储卡"],
  ] as const) {
    const { root, app } = mount(DeviceCard, { d: { device: "LR-TEST", audio_end: null, hw: { at: "", store: 0, free_kb: free, total_kb: total, battery: 64 } } });
    const tile = find(root, "root")!;
    assert.match(text(tile), new RegExp(`${says}\\s+${label}\\s`), `${free} / ${total}`);
    app.unmount();

    state = new DataView(new ArrayBuffer(16));
    state.setUint32(8, free, true);
    state.setUint32(12, total, true);
    const web = mount(Record);
    await find(web.root, "button")!.props.onClick();
    for (let i = 0; i < 100 && !text(web.root).includes("电量"); i++) await new Promise((r) => setTimeout(r, 10));
    assert.ok(text(web.root).includes(`电量 64% · 卡剩 ${says}`), text(web.root));
    web.app.unmount();
  }
  assert.ok(sent.some((path) => path.startsWith("/api/device-status")));
} finally {
  await server.close();
}
console.log("storage check ok: free space on the device card and the web recorder");
