import assert from "node:assert/strict";
import { ApiError, configureAuthHooks, get, onSessionEnd } from "./src/lib/api.ts";
import { installNativeSession } from "./src/lib/nativeSession.ts";

const original = globalThis.fetch;
const response = (status: number) => Response.json({ ok: status === 200 }, { status });
try {
  let calls = 0;
  globalThis.fetch = async () => {
    calls++;
    return response(401);
  };
  installNativeSession({});
  await assert.rejects(() => get("/api/test"), ApiError);
  assert.equal(calls, 1);

  const requests: string[] = [];
  let refreshed = false;
  let ok = true;
  const host: Parameters<typeof installNativeSession>[0] = {
    AllDayRecSession: {
      postMessage(id) {
        requests.push(id);
        assert.match(id, /^\d{1,10}(-\d{1,10}){3}$/);
        setTimeout(() => {
          host.__alldayrecSessionResult?.("unrelated", true);
          refreshed = ok;
          host.__alldayrecSessionResult?.(id, ok);
        }, 2);
      },
    },
  };
  installNativeSession(host);
  let late!: () => void;
  const delayed = new Promise<void>((resolve) => { late = resolve; });
  const counts = new Map<string, number>();
  globalThis.fetch = async (input, init) => {
    const path = String(input);
    counts.set(path, (counts.get(path) ?? 0) + 1);
    assert.equal(new Headers(init?.headers).has("Authorization"), false);
    const result = response(refreshed && path !== "/api/denied" ? 200 : 401);
    if (path === "/api/slow") await delayed;
    return result;
  };
  const slow = get("/api/slow");
  await Promise.all([get("/api/a"), get("/api/b")]);
  late();
  await slow;
  assert.equal(requests.length, 1);
  assert.deepEqual([...counts.values()], [2, 2, 2]);
  assert.equal(host.__alldayrecSessionResult, undefined);
  assert(!counts.has("/api/auth/refresh"));

  await assert.rejects(() => get("/api/denied"), ApiError);
  assert.equal(counts.get("/api/denied"), 2);
  assert.equal(requests.length, 2);
  refreshed = false;
  ok = false;
  await assert.rejects(() => get("/api/denied"), ApiError);
  assert.equal(counts.get("/api/denied"), 3);
  await assert.rejects(() => get("/api/auth/me"), ApiError);
  await assert.rejects(() => get("https://example.invalid/api/a"), ApiError);
  assert.equal(requests.length, 3);

  const sent = new Promise<string>((resolve) => { host.AllDayRecSession!.postMessage = resolve; });
  const stale = get("/api/stale");
  const staleId = await sent;
  assert.equal(host.__alldayrecPendingRefresh, staleId);
  configureAuthHooks(null);
  const complete = (current: typeof host) => current.__alldayrecSessionResult?.(staleId, true);
  complete(host);
  assert.equal(host.__alldayrecPendingRefresh, undefined);
  await assert.rejects(() => stale, ApiError);
  assert.equal(counts.get("/api/stale"), 1);

  installNativeSession(host);
  let finish!: (response: Response) => void;
  let requestsAfterLogin = 0;
  globalThis.fetch = async () => {
    requestsAfterLogin++;
    return new Promise<Response>((resolve) => { finish = resolve; });
  };
  let privateViewCleared = 0;
  const unsubscribe = onSessionEnd(() => { privateViewCleared++; });
  const staleSuccess = get("/api/old-profile");
  host.__alldayrecDisconnectSession?.();
  assert.equal(privateViewCleared, 1);
  unsubscribe();
  finish(response(200));
  const changed = (e: unknown) => e instanceof ApiError && e.code === "session_changed";
  await assert.rejects(() => staleSuccess, changed);
  await assert.rejects(() => get("/api/old-profile"), changed);
  assert.equal(requestsAfterLogin, 1);
} finally {
  configureAuthHooks(null);
  globalThis.fetch = original;
}
