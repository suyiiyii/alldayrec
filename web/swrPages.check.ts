// Exercise SWR error visibility and 401 in-memory snapshot eviction in Timeline.vue and Speakers.vue.
import assert from "node:assert/strict";
import { createServer } from "vite-plus";
import { createRenderer, markRaw } from "vue";
import { createMemoryHistory, createRouter } from "vue-router";
import { compilePage, text, type Node } from "./checkPage.ts";
import {
  SNAPSHOT_PREFIX,
  writeSpeakersSnapshot,
  writeTimelineSnapshot,
  type StorageLike,
} from "./src/lib/snapshot.ts";

// Extend checkPage's host node with `style` + `getBoundingClientRect` so `v-show` and `spy()` in Timeline.vue work cleanly.
const styledNode = (tag = "", txt = ""): Node & { style: Record<string, any>; getBoundingClientRect(): any } =>
  markRaw({
    tag,
    text: txt,
    children: [],
    props: {},
    style: { display: "", setProperty() {} },
    getBoundingClientRect: () => ({ top: 0, bottom: 0 }),
    addEventListener() {},
    getRootNode: () => document,
  });
const styledRenderer = createRenderer<Node, Node>({
  createElement: (tag) => styledNode(tag),
  createText: (txt) => styledNode("text", txt),
  createComment: () => styledNode(),
  setText: (n, txt) => {
    n.text = txt;
  },
  setElementText: (n, txt) => {
    n.text = txt;
    n.children = [];
  },
  patchProp(n, key, _, value) {
    n.props[key] = value;
  },
  insert(n, parent, anchor) {
    if (n.parent) n.parent.children.splice(n.parent.children.indexOf(n), 1);
    n.parent = parent;
    const index = anchor ? parent.children.indexOf(anchor) : -1;
    parent.children.splice(index < 0 ? parent.children.length : index, 0, n);
  },
  remove(n) {
    n.parent?.children.splice(n.parent.children.indexOf(n), 1);
  },
  parentNode: (n) => n.parent ?? null,
  nextSibling: (n) => n.parent?.children[n.parent.children.indexOf(n) + 1] ?? null,
});

function memoryStorage(): StorageLike & { map: Map<string, string> } {
  const map = new Map<string, string>();
  return {
    map,
    get length() {
      return map.size;
    },
    key(i: number) {
      return [...map.keys()][i] ?? null;
    },
    getItem(k: string) {
      return map.get(k) ?? null;
    },
    setItem(k: string, v: string) {
      map.set(k, v);
    },
    removeItem(k: string) {
      map.delete(k);
    },
  };
}

const storage = memoryStorage();
const ORIGIN = "http://127.0.0.1:8770";
const SCOPE_COOKIE = "lr_scope=acct1234567890ab";

Object.defineProperty(globalThis, "localStorage", { value: storage, configurable: true });
Object.defineProperty(globalThis, "sessionStorage", { value: memoryStorage(), configurable: true });
Object.defineProperty(globalThis, "location", {
  value: { origin: ORIGIN, protocol: "http:", host: "127.0.0.1:8770", pathname: "/", search: "" },
  configurable: true,
});
Object.defineProperty(globalThis, "document", {
  value: {
    cookie: SCOPE_COOKIE,
    hidden: false,
    title: "",
    documentElement: { classList: { contains: () => false } },
    addEventListener() {},
    removeEventListener() {},
    querySelectorAll: () => [],
    querySelector: () => null,
  },
  configurable: true,
});
Object.defineProperty(globalThis, "window", {
  value: {
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
    history: { state: {} },
    scrollTo() {},
    scrollY: 0,
    setTimeout,
    clearTimeout,
    setInterval: () => 0,
    clearInterval() {},
    requestAnimationFrame: () => 0,
    cancelAnimationFrame() {},
    addEventListener() {},
    removeEventListener() {},
  },
  configurable: true,
});
Object.defineProperty(globalThis, "matchMedia", {
  value: (globalThis.window as any).matchMedia,
  configurable: true,
});
Object.defineProperty(globalThis, "scrollY", { value: 0, configurable: true });
Object.defineProperty(globalThis, "getComputedStyle", {
  value: () => ({ position: "static" }),
  configurable: true,
});
Object.defineProperty(globalThis, "ResizeObserver", {
  value: class {
    observe() {}
    disconnect() {}
  },
  configurable: true,
});
Object.defineProperty(globalThis, "IntersectionObserver", {
  value: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  configurable: true,
});
Object.defineProperty(globalThis, "WebSocket", {
  value: class {
    readyState = 3;
    close() {}
    send() {}
  },
  configurable: true,
});
Object.defineProperty(globalThis, "navigator", {
  value: { userAgent: "Mozilla/5.0", language: "zh-CN" },
  configurable: true,
});

const server = await createServer({
  configFile: false,
  server: { middlewareMode: true },
  plugins: [
    {
      name: "swr-pages",
      transform(source, id) {
        if (!id.endsWith(".vue")) return;
        if (/\/(Timeline|Speakers|UpdatingBar|ConversationItem)\.vue$/.test(id)) return compilePage(source, id);
        return "export default { methods: { load() {} }, render: () => null }";
      },
    },
  ],
});

function ui(n: Node, selector: string): Node[] {
  const matches = selector.startsWith(".")
    ? n.props.class?.split(" ").includes(selector.slice(1))
    : n.tag === selector;
  return [...(matches ? [n] : []), ...n.children.flatMap((c) => ui(c, selector))];
}
const flush = async () => {
  for (let i = 0; i < 6; i++) await new Promise<void>((r) => setImmediate(r));
};

const env = { origin: ORIGIN, cookie: SCOPE_COOKIE, storage };
const seedSpeakers = () =>
  writeSpeakersSnapshot(
    {
      cards: [
        {
          id: "g1",
          name: "Cached Alice",
          count: 3,
          speech_s: 120,
          last: "2026-12-27T10:00:00",
          samples: [{ conv: "c1", label: "S1", start: "2026-12-27T10:00:00", title: "Standup", points: [] }],
          co: [],
          called: [],
          suggested: [],
        },
      ],
      names: ["Cached Alice"],
      others: 0,
    },
    env,
  );
const seedTimeline = () =>
  writeTimelineSnapshot(
    {
      items: [
        {
          id: "c20261227100000",
          start: "2026-12-27T10:00:00",
          end: "2026-12-27T10:10:00",
          participants: ["我", "Alice"],
          sentences: 8,
          speech_s: 90,
          summary: {
            conversation: "c20261227100000",
            status: "done",
            title: "Cached Standup Title",
            summary: "Cached summary body",
          },
        },
      ],
      tags: [["work", 2]],
      due: [],
    },
    env,
  );

let fetchStatus = 500;
globalThis.fetch = (async () =>
  new Response(JSON.stringify({ detail: fetchStatus === 401 ? "unauthorized" : "boom" }), {
    status: fetchStatus,
    headers: { "Content-Type": "application/json" },
  })) as typeof fetch;

try {
  const { default: Speakers } = await server.ssrLoadModule("/src/pages/Speakers.vue");
  const { default: Timeline } = await server.ssrLoadModule("/src/pages/Timeline.vue");

  // 1. Speakers.vue: SWR refresh 500 error MUST show alert + Retry even when cached contacts are visible
  seedSpeakers();
  fetchStatus = 500;
  {
    const router = createRouter({
      history: createMemoryHistory(),
      routes: [{ path: "/:pathMatch(.*)*", component: Speakers }],
    });
    await router.push("/speakers");
    const root = styledNode("root");
    const app = styledRenderer.createApp(Speakers).use(router);
    app.mount(root);
    await flush();
    const out = text(root);
    assert.ok(out.includes("Cached Alice"), `cached contact should stay visible on 500: ${out}`);
    const alert = ui(root, "div").find((n) => n.props.role === "alert");
    assert.ok(alert, "Speakers.vue must render role=alert banner when refresh fails with cached directory");
    assert.ok(ui(alert, "button").length > 0, "Speakers.vue error banner must include a Retry button");
    app.unmount();
  }

  // 2. Speakers.vue: HTTP 401 MUST clear BOTH localStorage snapshots AND hydrated contacts from memory
  seedSpeakers();
  fetchStatus = 401;
  {
    const router = createRouter({
      history: createMemoryHistory(),
      routes: [{ path: "/:pathMatch(.*)*", component: Speakers }],
    });
    await router.push("/speakers");
    const root = styledNode("root");
    const app = styledRenderer.createApp(Speakers).use(router);
    app.mount(root);
    await flush();
    const out = text(root);
    assert.ok(!out.includes("Cached Alice"), `401 must clear hydrated Speakers contacts from DOM: ${out}`);
    assert.equal(
      [...storage.map.keys()].filter((k) => k.startsWith(SNAPSHOT_PREFIX)).length,
      0,
      "401 must clear localStorage snapshots",
    );
    assert.ok(ui(root, "div").some((n) => n.props.role === "alert"), "401 error alert must be shown");
    app.unmount();
  }

  // 3. Timeline.vue: HTTP 401 MUST clear BOTH localStorage snapshots AND hydrated cards/tags from memory
  seedTimeline();
  fetchStatus = 401;
  {
    const router = createRouter({
      history: createMemoryHistory(),
      routes: [{ path: "/:pathMatch(.*)*", component: Timeline }],
    });
    await router.push("/");
    const root = styledNode("root");
    const app = styledRenderer.createApp(Timeline).use(router);
    app.mount(root);
    await flush();
    const out = text(root);
    assert.ok(!out.includes("Cached Standup Title"), `401 must clear hydrated Timeline cards from DOM: ${out}`);
    assert.ok(!out.includes("work"), `401 must clear hydrated Timeline tags from DOM: ${out}`);
    assert.equal(
      [...storage.map.keys()].filter((k) => k.startsWith(SNAPSHOT_PREFIX)).length,
      0,
      "401 must clear localStorage snapshots",
    );
    app.unmount();
  }

  console.log("swrPages.check.ts: all assertions passed");
} finally {
  await server.close();
}
