import assert from "node:assert/strict";
import { configureAuthHooks } from "./src/lib/api.ts";
import { installBridge, nativeBridge } from "./src/lib/nativeBridge.ts";

assert.equal(nativeBridge, undefined);
assert.deepEqual(await installBridge({}).capabilities(), []);
const calls: string[] = [];
const host: Parameters<typeof installBridge>[0] = {
  AllDayRecBridge: {
    postMessage(raw) {
      const { id, method, params } = JSON.parse(raw);
      calls.push(method);
      assert.match(id, /^[A-Za-z0-9_-]{1,64}$/);
      assert.equal(host.__alldayrecBridgeClaim?.(id, raw + " "), false);
      assert.equal(host.__alldayrecBridgeClaim?.(id, raw), true);
      assert.equal(host.__alldayrecBridgeClaim?.(id, raw), false);
      const result = method === "capabilities" ? { methods: ["share", "device_command"] } : params;
      host.__alldayrecBridgeReply?.(id, { ok: true, result });
    },
  },
};
const bridge = installBridge(host);
assert.equal((await bridge.call("scan_qr")).ok, false);
assert.deepEqual(await bridge.call("share", { text: "hello" }), { ok: true, result: { text: "hello" } });
assert.equal((await bridge.call("device_command", { op: 64 })).ok, true);
assert.deepEqual(calls, ["capabilities", "share", "device_command"]);
const original = globalThis.fetch;
try {
  const command = { command_id: "example-1", op: 64 };
  let refreshed = 0;
  configureAuthHooks({ refreshSession: async () => { refreshed++; return true; } });
  globalThis.fetch = async (path, options) => {
    assert.equal(path, "/api/client-config");
    assert.equal(options?.mode, "same-origin");
    assert.equal(options?.redirect, "error");
    if (!refreshed) return Response.json({}, { status: 401 });
    return Response.json({ device_commands: [command] });
  };
  assert.equal((await bridge.command("unknown")).ok, false);
  assert.deepEqual(await bridge.command("example-1"), { ok: true, result: command });
  assert.equal(calls.length, 4);
  assert.equal(refreshed, 1);
  globalThis.fetch = async () => Response.json({});
  assert.equal((await bridge.command("example-1")).ok, false);
} finally {
  configureAuthHooks(null);
  globalThis.fetch = original;
}

assert.deepEqual(bridge.details?.raw_op_ranges, [[64, 95]]);
assert.deepEqual(bridge.details?.device_actions, []);
const order: string[] = [];
host.__alldayrecGesture = () => order.push("gesture");
host.AllDayRecBridge = {
  postMessage(raw) {
    const { id, method } = JSON.parse(raw);
    order.push(method);
    const result = { methods: ["recording_control", "device_command"], raw_op_ranges: [[0, 255], [48, 127]] };
    host.__alldayrecBridgeReply?.(id, { ok: true, result });
  },
};
await bridge.capabilities(true);
assert.deepEqual(bridge.details?.raw_op_ranges, [[48, 127]]);
const bean = bridge.call("recording_control", { source: "bean", action: "start", command_id: "example-2" });
assert.deepEqual(order, ["capabilities", "gesture", "recording_control"]);
assert.ok((await bean).ok);
