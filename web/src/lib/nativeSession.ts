import { configureAuthHooks } from "./api.ts";

interface SessionHost {
  AllDayRecSession?: { postMessage(requestId: string): void };
  __alldayrecDisconnectSession?: () => void;
  __alldayrecPendingRefresh?: string;
  __alldayrecSessionResult?: (requestId: string, ok: boolean) => void;
}

// Only the managed app injects this channel. The app owns refresh-token rotation and
// updates the access cookie before resolving. No tokens travel on this channel.
export function installNativeSession(host: SessionHost = globalThis as SessionHost) {
  const channel = host.AllDayRecSession;
  if (!channel || typeof channel.postMessage !== "function") return;
  const lifetime = new AbortController();
  host.__alldayrecDisconnectSession = () => {
    lifetime.abort();
    const id = host.__alldayrecPendingRefresh;
    if (id) host.__alldayrecSessionResult?.(id, false);
  };
  configureAuthHooks({
    signal: lifetime.signal,
    refreshSession: () =>
      new Promise<boolean>((resolve) => {
        const id = crypto.getRandomValues(new Uint32Array(4)).join("-");
        const finish = (ok: boolean) => {
          clearTimeout(timer);
          if (host.__alldayrecSessionResult === receive) {
            delete host.__alldayrecSessionResult;
            delete host.__alldayrecPendingRefresh;
          }
          resolve(ok);
        };
        const receive = (requestId: string, ok: boolean) => {
          if (requestId === id) finish(ok === true);
        };
        const timer = setTimeout(() => finish(false), 20000);
        host.__alldayrecPendingRefresh = id;
        host.__alldayrecSessionResult = receive;
        try {
          channel.postMessage(id);
        } catch {
          finish(false);
        }
      }),
  });
}
