// Device changes publish a zone. Another device's later choice survives refresh, resume and a new tab.
import assert from "node:assert/strict";
import { accountZone, createTimeSync, installAccountTime, type AccountTime } from "./src/lib/accountTime.ts";
import { today } from "./src/lib/calendar.ts";

const seen = new Map<string, string>();
const storage = {
  getItem: (key: string) => seen.get(key) ?? null,
  setItem: (key: string, value: string) => seen.set(key, value),
  removeItem: (key: string) => seen.delete(key),
};
let scope: string | undefined = "first";
let device = "Asia/Tokyo";
let server: AccountTime = { source: "instance", timezone: "UTC" };
const writes: string[] = [];
let reads = 0;
let fail = false;
const applied: string[] = [];
const env = {
  scope: () => scope,
  system: () => device,
  storage,
  apply: (zone: string) => applied.push(zone),
  request: async (zone?: string) => {
    if (zone) {
      if (fail) throw new Error("offline");
      writes.push(zone);
      server = { source: "account", timezone: zone };
    } else reads++;
    return server;
  },
};
const clock = createTimeSync(env);
await Promise.all([clock.sync(), clock.sync()]);
assert.equal(reads, 1);
assert.deepEqual(writes, ["Asia/Tokyo"]);
server = { source: "account", timezone: "Europe/London" };
await clock.sync();
await createTimeSync(env).sync();
assert.deepEqual(writes, ["Asia/Tokyo"]);
assert.equal(applied.at(-1), "Europe/London");

device = "America/New_York";
fail = true;
await clock.sync();
assert.equal(applied.at(-1), "Europe/London");
fail = false;
await clock.sync();
assert.deepEqual(writes, ["Asia/Tokyo", "America/New_York"]);
device = "UTC+25";
await clock.sync();
assert.equal(writes.length, 2);
device = "Europe/Rome";
const pending = clock.sync();
scope = "second";
await pending;
assert.equal(writes.length, 2, "never PUT into the replacement account after a slow GET");
await clock.sync();
assert.equal(writes.length, 2);
const next = createTimeSync(env);
await next.sync();
assert.deepEqual(writes, ["Asia/Tokyo", "America/New_York", "Europe/Rome"]);
clock.stop();
server = { source: "account", timezone: "UTC" };
await next.sync();
assert.equal(applied.at(-1), "UTC", "a stale tab cannot clear the new device's marker");
const closing = createTimeSync(env);
device = "Asia/Seoul";
const stale = closing.sync();
closing.stop();
await stale;
assert.equal(writes.length, 3);
scope = undefined;
await createTimeSync(env).sync();
assert.equal(writes.length, 3);
for (const zone of ["Pacific/Kiritimati", "Pacific/Honolulu"]) {
  accountZone.value = zone;
  assert.equal(today(), new Date().toLocaleDateString("sv"), "a second device cannot change this viewer’s day");
}

// Exercise the installed SPA lifecycle and HTTP payload without a service or a platform clock change.
const doc = Object.assign(new EventTarget(), { hidden: false, cookie: "lr_scope=fixture" });
let tick!: () => void;
const win = Object.assign(new EventTarget(), {
  setInterval(callback: () => void) { tick = callback; return 0; },
});
Object.assign(globalThis, { window: win, document: doc, location: { origin: "https://example.test" } });
Object.defineProperty(globalThis, "localStorage", { configurable: true, value: storage });
const requests: Array<[string, string, string]> = [];
const flush = () => new Promise(setImmediate);
let zone = "Asia/Shanghai";
const resolved = Intl.DateTimeFormat.prototype.resolvedOptions;
Intl.DateTimeFormat.prototype.resolvedOptions = function() {
  return { ...resolved.call(this), timeZone: zone };
};
server = { source: "instance", timezone: "UTC" };
globalThis.fetch = async (path, init) => {
  requests.push([String(path), init?.method ?? "GET", String(init?.body ?? "")]);
  if (init?.method === "PUT") server = { source: "account", ...JSON.parse(String(init?.body)) };
  return Response.json(server);
};
installAccountTime();
await flush();
assert.deepEqual(requests, [
  ["/api/timezone", "GET", ""],
  ["/api/timezone", "PUT", '{"timezone":"Asia/Shanghai"}'],
]);
assert.equal(accountZone.value, zone);
tick();
tick();
assert.equal(requests.length, 2);
doc.hidden = true;
doc.dispatchEvent(new Event("visibilitychange"));
assert.equal(requests.length, 2);
server = { source: "account", timezone: "Europe/Paris" };
doc.hidden = false;
doc.dispatchEvent(new Event("visibilitychange"));
win.dispatchEvent(new Event("focus"));
await flush();
assert.equal(requests.length, 3, "one read on resume, no stale write");
assert.equal(accountZone.value, "Europe/Paris");
zone = "America/Chicago";
tick();
await flush();
assert.deepEqual(requests.slice(3), [
  ["/api/timezone", "GET", ""],
  ["/api/timezone", "PUT", '{"timezone":"America/Chicago"}'],
]);
assert.equal(accountZone.value, zone);
console.log("accountTime.check ok");
