// node --experimental-strip-types router.check.ts: People links and recovery from stale chunks (#327).
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createServer } from "vite-plus";

const assigned: string[] = [];
// what the page logs: vue-router logs no navigation error itself once an onError handler is there
const logged: unknown[] = [];
console.error = (e: unknown) => void logged.push(e);
const stored = new Map<string, string>();
const history = {
  state: null as unknown,
  pushState(state: unknown) {
    this.state = state;
  },
  replaceState(state: unknown) {
    this.state = state;
  },
};
const loc = {
  protocol: "https:",
  host: "example.test",
  pathname: "/progress",
  search: "",
  hash: "",
  assign: (href: string) => assigned.push(href),
};
Object.assign(globalThis, {
  window: {
    history,
    location: loc,
    addEventListener() {},
    removeEventListener() {},
    scrollTo() {},
  },
  location: loc,
  history,
  document: {
    title: "",
    documentElement: {},
    createElement: () => ({ style: {} }),
    querySelector: () => null,
    addEventListener() {},
    removeEventListener() {},
  },
  sessionStorage: {
    getItem: (k: string) => stored.get(k) ?? null,
    setItem: (k: string, v: string) => void stored.set(k, v),
    removeItem: (k: string) => void stored.delete(k),
  },
});
const server = await createServer({
  configFile: false,
  server: { middlewareMode: true },
  plugins: [
    {
      name: "stale-chunk",
      transform(_source, id) {
        if (!id.endsWith(".vue")) return;
        // as a browser says it when the chunk is a 404 (Chrome; WebKit: "Importing a module script failed.")
        if (id.endsWith("/pages/Device.vue"))
          return 'throw new TypeError("Failed to fetch dynamically imported module: https://example.test/assets/Device-old.js")';
        return "export default { render: () => null }";
      },
    },
  ],
});
try {
  const { router } = await server.ssrLoadModule("/src/router.ts");
  const { personLink } = await server.ssrLoadModule("/src/lib/people.ts");
  // Bookmarks with punctuation must select exactly that person in the same People view.
  const name = "Example #2 + / 范例";
  const bookmark = "/p/" + encodeURIComponent(name);
  assert.deepEqual(personLink(name), { path: "/speakers", query: { person: name } });
  await router.push(bookmark);
  const people = router.currentRoute.value;
  assert.equal(people.path, "/speakers");
  assert.equal(people.query.person, name);
  assert.equal(people.matched[0], router.resolve("/speakers").matched[0]);
  assert.equal(router.resolve(people.fullPath).query.person, name);
  for (const [path, title] of [
    ["/me?view=records", "设备与记录"], ["/me?view=language", "网页与 AI 摘要语言"],
    ["/me?view=saved", "收藏与记忆"], ["/me?view=devices", "其他设备与日志"], ["/me?view=later", "我的"],
    ["/me", "我的"], ["/connect#ai", "接入 AI"], ["/connect", "连接手机"],
    ["/record", "网页录音"], ["/progress", "处理进度"],
  ]) {
    await router.push(path);
    assert.equal(document.title, title);
  }
  // the app opens a view alone only where the server names it
  const { ME_VIEWS } = await server.ssrLoadModule("/src/lib/app.ts");
  const named = /^WEB_VIEWS = \((.*)\)$/m.exec(readFileSync("../server/alldayrec/routes_upload.py", "utf8"))![1]!;
  assert.deepEqual(JSON.parse(`[${named}]`), [...ME_VIEWS.keys()]);
  await router.push("/device/LR-N4-0001").catch(() => {});
  assert.deepEqual(assigned, ["/device/LR-N4-0001"], "the page is loaded anew at the log's URL");
  // loaded anew and the chunk still fails: no second reload, no loop
  await router.push("/device/LR-N4-0001").catch(() => {});
  assert.deepEqual(assigned, ["/device/LR-N4-0001"]);
  // a page that loads clears the mark: the next deploy's stale chunk reloads again
  await router.push("/me");
  await router.push("/device/LR-N4-0001").catch(() => {});
  assert.deepEqual(assigned, ["/device/LR-N4-0001", "/device/LR-N4-0001"]);
  // its styles, which Vite loads first, gone the same way
  await router.push("/me");
  router.addRoute({
    path: "/styled",
    component: () => Promise.reject(new Error("Unable to preload CSS for /assets/Device-old.css")),
  });
  await router.push("/styled").catch(() => {});
  assert.deepEqual(assigned.at(-1), "/styled");
  // any other error is not a reason to reload
  router.addRoute({
    path: "/broken",
    component: () => Promise.reject(new Error("render failed")),
  });
  await router.push("/broken").catch(() => {});
  assert.equal(assigned.length, 3);
  // it is logged, as without the handler; the chunks loaded anew above are not
  assert.deepEqual(
    logged.map((e) => (e as Error).message),
    ["render failed"],
  );
  // The app passes just the path to another tab. Keep the name in it until the receiving
  // WebView opens the link as its first navigation and selects the person.
  Object.defineProperty(globalThis, "navigator", { value: { userAgent: "AllDayRecApp/1 (ios)" } });
  server.environments.ssr.moduleGraph.invalidateAll();
  const { router: app } = await server.ssrLoadModule("/src/router.ts");
  const { personLink: appLink } = await server.ssrLoadModule("/src/lib/people.ts");
  await app.push(bookmark);
  assert.equal(app.currentRoute.value.fullPath, people.fullPath);
  await app.push("/c/one");
  await app.push(appLink(name));
  assert.equal(app.currentRoute.value.path, bookmark);
} finally {
  await server.close();
}
console.log("router check ok: person bookmarks and stale chunk recovery");
