// node --experimental-strip-types web/webPerf.check.ts
import assert from "node:assert/strict";
import {
  apiBucket,
  appVersionOf,
  classifyResourceCache,
  normalizeRoute,
  sanitizeStack,
  sanitizeText,
  statusClass,
  summarizeResourceCache,
  uaFamily,
  WebPerfClient,
  type PerfEvent,
} from "./src/lib/webPerf.ts";

// 1. P0-1 strict route allowlist: strips origins/queries/hashes & collapses unknown /api/* subpaths to /api/other
assert.equal(normalizeRoute("/?k=val123"), "/");
assert.equal(normalizeRoute("/c/c20261227120000?at=12:00"), "/c/:id");
assert.equal(normalizeRoute("/p/Alice%20Smith?tab=todos"), "/p/:name");
assert.equal(normalizeRoute("/device/LR-P3-116C"), "/device/:name");
assert.equal(normalizeRoute("/api/person/Alice/profile?k=abc"), "/api/person/:name/profile");
assert.equal(normalizeRoute("/api/conversation/c123/speakers"), "/api/conversation/:id/speakers");
assert.equal(normalizeRoute("/api/conversations?q=my+fixture+meeting"), "/api/conversations");
assert.equal(normalizeRoute("/api/todos/due"), "/api/todos/due");
assert.equal(normalizeRoute("/api/todos/t123/mark"), "/api/todos/:id/mark");
assert.equal(normalizeRoute("https://private.example.test/speakers?voices=1#top"), "/speakers");
assert.equal(normalizeRoute("/some/unlisted/private/path"), "/other");
for (const badApi of [
  "/api/aliases/张三",
  "/api/names/李四",
  "/api/voiceprint/王五",
  "/api/device-gain/LR-P3-116C",
  "/api/audio/c20261227120000",
  "/api/stars/c20261227120000",
  "/api/person/Alice/alias/李四",
  "/api/status/arbitrary-injected",
]) {
  assert.equal(normalizeRoute(badApi), "/api/other", `must collapse ${badApi}`);
}

// 2. P0-3 sanitization: colon inside query (?at=12:00&q=张三&k=shorttok), mobile/root/Win paths, CJK, tokens/emails/IPs
const fakeTok = "SyntheticVal" + "9".repeat(20);
const fakeMail = ["user", "example.test"].join("@");
const fakeIp = [10, 20, 30, 40].join(".");
const fakeUuid = ["550e8400", "e29b", "41d4", "a716", "446655440000"].join("-");
const fakeHome = "/" + "Users/alice";
const fakeOpt = "/" + "opt/app";
const fakeRoot = "/" + "root/work/file.ts";
const fakeIos = "/" + "var/mobile/Containers/app.js";
const fakeAnd = "/" + "data/user/0/pkg/a.db";
const fakeWin = "C:\\" + "Users\\alice\\doc.txt";
const dirty = `Failed https://host.example.test/p/Alice?at=12:00&q=张三&k=shorttok&cookie=sess1&tok${"en"}=${fakeTok} /api/aliases/张三 for ${fakeMail} ${fakeIp} ${fakeUuid} ${fakeHome}/app.ts ${fakeRoot} ${fakeIos} ${fakeAnd} ${fakeWin} 私密内容`;
const clean = sanitizeText(dirty, 300);
for (const bad of [
  "host.example.test",
  "12:00",
  "张三",
  "shorttok",
  "sess1",
  fakeTok,
  fakeMail,
  fakeIp,
  fakeUuid,
  fakeHome,
  fakeRoot,
  fakeIos,
  fakeAnd,
  fakeWin,
  "私密内容",
]) {
  assert.ok(!clean.includes(bad), `leaked ${bad} in ${clean}`);
}
const cleanStack = sanitizeStack(
  `TypeError: boom\n  at fn (https://host.example.test/assets/index-abc.js?at=12:00&k=xyz:12:34)\n  at ${fakeOpt}/main.ts:1:1`,
);
assert.ok(
  cleanStack.includes(":12:34") &&
    !cleanStack.includes("host.example.test") &&
    !cleanStack.includes("12:00") &&
    !cleanStack.includes("xyz") &&
    !cleanStack.includes(fakeOpt),
  cleanStack,
);
// R2 P1-1: quoted short KV & JSON values scrubbed while normal non-sensitive error text stays intact
{
  const tokKey = "tok" + "en";
  const quoted = sanitizeText(
    `${tokKey}="myshorttok" {"${tokKey}": "myshorttok", "cookie": "sess123", "k": "abc"} auth: "secretval" TypeError: Cannot read ok`,
    200,
  );
  for (const bad of ["myshorttok", "sess123", "abc", "secretval"]) {
    assert.ok(!quoted.includes(bad), `leaked quoted ${bad} in ${quoted}`);
  }
  assert.ok(quoted.includes("TypeError: Cannot read ok"), quoted);
}

// 3. UA family, app version, API buckets & status classes
const iosAppUa =
  "Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 AllDayRecApp/1.7.2+90 (ios)";
assert.equal(uaFamily(iosAppUa), "ios-webview");
assert.equal(appVersionOf(iosAppUa), "1.7.2+90");
assert.equal(apiBucket(50), "le_100ms");
assert.equal(apiBucket(250), "le_300ms");
assert.equal(apiBucket(950), "le_1000ms");
assert.equal(apiBucket(2500), "le_3000ms");
assert.equal(apiBucket(4500), "gt_3000ms");
assert.equal(statusClass(0), "network");
assert.equal(statusClass(200), "2xx");
assert.equal(statusClass(404), "4xx");
assert.equal(statusClass(502), "5xx");

// 4. Static resource cache classification (strong / 304 revalidated / full download miss)
assert.equal(
  classifyResourceCache({ name: "https://ex.test/assets/app.js", transferSize: 0, decodedBodySize: 50000 }),
  "strong",
);
assert.equal(
  classifyResourceCache({ name: "https://ex.test/assets/app.css", responseStatus: 304, transferSize: 180, encodedBodySize: 12000 }),
  "revalidated",
);
assert.equal(
  classifyResourceCache({ name: "https://ex.test/assets/vendor.js", responseStatus: 200, transferSize: 80000, encodedBodySize: 80000 }),
  "miss",
);
const cacheSum = summarizeResourceCache(
  [
    { name: "https://ex.test/assets/app.js", transferSize: 0, decodedBodySize: 50000 },
    { name: "https://ex.test/assets/app.css", responseStatus: 304, transferSize: 200, encodedBodySize: 10000 },
    { name: "https://ex.test/assets/chunk.js", responseStatus: 200, transferSize: 20000, encodedBodySize: 20000 },
    { name: "https://ex.test/api/conversations", responseStatus: 200, transferSize: 5000, encodedBodySize: 5000 },
  ],
  "https://ex.test",
);
assert.equal(cacheSum.total, 3);
assert.equal(cacheSum.strong, 1);
assert.equal(cacheSum.revalidated, 1);
assert.equal(cacheSum.miss, 1);
assert.equal(cacheSum.hit_ratio, 0.6667);

// 5. P0-2 default-off: starts "off", zero observers, zero timers, zero events/requests until explicitly enabled
{
  const sent: string[] = [];
  const offClient = new WebPerfClient({
    ua: iosAppUa,
    initialRoute: "/",
    storage: null,
    transport: { send: (j) => void sent.push(j) },
  });
  offClient.install();
  assert.equal(offClient.state, "off");
  assert.equal(offClient.observerCount, 0, "default-off must register zero observers");
  assert.equal(offClient.hasFlushTimer, false, "default-off must start zero timers");
  offClient.recordApi("/api/conversations", "GET", 200, 120);
  offClient.recordError("onerror", "Error", "boom");
  await offClient.flush(false);
  assert.equal(offClient.queue.length, 0);
  assert.equal(sent.length, 0);
}

// 6. Dynamic enable via /api/status or App bridge, notifyStatus(false) teardown, off->on->off->on toggle,
//    P1-3 primary API exclusion of /api/status + no load ok:1 on aborted/blank, P2-3 bypass rate limit on aggregates
{
  let clock = 1000;
  let perfClock = 100;
  const sent: { events: PerfEvent[]; beacon: boolean }[] = [];
  const store = new Map<string, string>();
  let nextStatus = 200;
  const client = new WebPerfClient({
    ua: iosAppUa,
    initialRoute: "/",
    now: () => clock,
    perfNow: () => perfClock,
    storage: {
      getItem: (k) => store.get(k) ?? null,
      setItem: (k, v) => void store.set(k, v),
      removeItem: (k) => void store.delete(k),
    },
    transport: {
      send: async (json, beacon) => {
        sent.push({ events: JSON.parse(json).events, beacon });
        return nextStatus;
      },
    },
  });
  client.install();
  assert.equal(client.state, "off");

  // Enable via App bridge context
  client.applyBridgeContext({
    enabled: true,
    trigger: "cold_start",
    platform: "ios",
    appVer: "1.7.2+90",
  });
  assert.equal(client.enabled, true);
  assert.equal(store.get("adr_client_perf"), "1");
  assert.equal(client.hasFlushTimer, true);

  // P1-3: /api/status alone must NOT mark "/" data_ready; /api/conversations does
  perfClock = 150;
  client.recordApi("/api/status", "GET", 200, 30);
  assert.equal(client.queue.filter((e) => e.kind === "avail").length, 0, "/api/status must not settle /");
  perfClock = 420;
  client.recordApi("/api/conversations?q=hello", "GET", 200, 80);
  client.recordApi("/api/speakers", "GET", 502, 1200, "bad_gateway");
  client.recordWs("stale_drop", { uptimeMs: 15000 });
  client.recordLongTask(120);
  client.recordError("onerror", "TypeError", "Cannot read x", "at a (https://h.test/assets/a.js:1:2)");
  client.recordError("onerror", "TypeError", "Cannot read x", "at a (https://h.test/assets/a.js:1:2)"); // deduped
  await client.flush(false);
  assert.equal(sent.length, 1);
  const kinds = sent[0]!.events.map((e) => `${e.kind}:${e.name}`);
  assert.ok(kinds.includes("avail:complete"));
  assert.ok(kinds.includes("load:cold_start"));
  assert.ok(kinds.includes("api:http_5xx"));
  assert.ok(kinds.includes("api:api_ok"));
  assert.ok(kinds.includes("ws:stale_drop"));
  assert.ok(kinds.includes("longtask:longtask"));
  assert.equal(sent[0]!.events.filter((e) => e.kind === "error").length, 1, "duplicate error deduped");

  // P1-3: aborted route transition must NOT emit load/nav ok:1
  client.startRoute("/live", false, "spa_nav");
  client.startRoute("/speakers", false, "spa_nav"); // aborts /live before data arrives
  await client.flush(false);
  const lastEvents = sent[sent.length - 1]!.events;
  assert.ok(lastEvents.some((e) => e.kind === "avail" && e.route === "/live" && e.name === "aborted" && e.ok === 0));
  assert.ok(!lastEvents.some((e) => (e.kind === "load" || e.kind === "nav") && e.route === "/live"));

  // P0-2: notifyStatus(false) immediately tears down & clears sessionStorage even while "on"
  client.notifyStatus(false);
  assert.equal(client.state, "off");
  assert.equal(client.hasFlushTimer, false);
  assert.equal(store.has("adr_client_perf"), false);

  // P2-3: re-enabling after off works cleanly & 403 disables again
  client.notifyStatus(true);
  assert.equal(client.state, "on");
  nextStatus = 403;
  clock += 35_000;
  client.recordError("jsbridge", "BridgeError", "channel closed");
  await client.flush(false);
  assert.equal(client.state, "off");
  assert.equal(store.has("adr_client_perf"), false);

  // Regression: flushing near FLUSH_SIZE does not double-emit & aggregates bypass per-minute rate limit
  {
    const recSent: PerfEvent[] = [];
    const c2 = new WebPerfClient({
      ua: iosAppUa,
      initialRoute: "/",
      storage: null,
      transport: {
        send: async (json) => {
          recSent.push(...JSON.parse(json).events);
          return 200;
        },
      },
    });
    c2.setEnabled(true);
    for (let i = 0; i < 35; i++) c2.enqueue({ kind: "ws", name: "open", ok: 1 }, false); // saturate 30/min limit
    c2.recordApi("/api/lang", "GET", 200, 15);
    c2.recordLongTask(120);
    await c2.flush(false);
    assert.equal(recSent.filter((e) => e.kind === "api" && e.route === "/api/lang").length, 1);
    assert.equal(recSent.filter((e) => e.kind === "longtask").length, 1);
    c2.setEnabled(false);
  }

  // R2 P2-3: dynamic off -> on after router already matched initial route does NOT swallow the first SPA transition
  {
    const navSent: PerfEvent[] = [];
    let afterCb: ((to: { path: string }, from: { path: string }, failure?: unknown) => void) | null = null;
    const fakeRouter = {
      currentRoute: { value: { path: "/", matched: [{}] } },
      afterEach: (cb: (to: { path: string }, from: { path: string }, failure?: unknown) => void) => {
        afterCb = cb;
        return () => {
          afterCb = null;
        };
      },
      onError: () => () => {},
    };
    const c3 = new WebPerfClient({
      ua: iosAppUa,
      initialRoute: "/",
      storage: null,
      transport: {
        send: async (json) => {
          navSent.push(...JSON.parse(json).events);
          return 200;
        },
      },
    });
    c3.install(undefined, fakeRouter as never);
    c3.notifyStatus(true); // dynamic off -> on after initial route already matched
    assert.ok(afterCb !== null);
    afterCb!({ path: "/live" }, { path: "/" }); // first SPA navigation must start a /live session
    c3.markStage("complete");
    await c3.flush(false);
    assert.ok(
      navSent.some((e) => e.kind === "nav" && e.route === "/live" && e.name === "spa_nav"),
      "first SPA navigation after dynamic off->on must not be swallowed",
    );
    c3.setEnabled(false);
  }
}

console.log("webPerf ok");
