// A device reports a *change*. Reopening an unchanged device must not undo a trip reported by another.
import { ref } from "vue";
import { call, onSessionEnd } from "./api.ts";
import { resolveScope } from "./snapshot.ts";

export interface AccountTime {
  timezone: string | null;
  source: "account" | "instance";
}

export const accountZone = ref<string>();
const key = "alldayrec:reported-timezone";

function systemZone(): string | undefined {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || undefined;
  } catch {
    return undefined; // An offset or a locale is not a substitute for an IANA zone.
  }
}

function supported(zone: unknown): zone is string {
  if (typeof zone !== "string" || !zone || /^[+-]/.test(zone)) return false;
  try {
    new Intl.DateTimeFormat("en", { timeZone: zone });
    return true;
  } catch {
    return false;
  }
}

export function createTimeSync(env: {
  scope: () => string | undefined;
  system: () => string | undefined;
  request: (zone?: string) => Promise<AccountTime>;
  apply: (zone: string) => void;
  storage: Pick<Storage, "getItem" | "setItem" | "removeItem">;
}) {
  let owner = env.scope();
  let last = "";
  let ended = false;
  let pending: Promise<void> | undefined;
  const current = () => !ended && owner === env.scope();

  async function update() {
    if (!current()) return;
    const system = env.system();
    let info = await env.request();
    // If the GET established lr_scope, confirm the new scope before considering a write.
    if (!owner && !ended) {
      owner = env.scope();
      if (!owner) return;
      info = await env.request();
    }
    if (!current() || !owner) return;
    if (info.source !== "account" && info.source !== "instance") return;
    if (supported(system)) {
      const marker = JSON.stringify([owner, system]);
      let prior = last;
      try {
        prior = env.storage.getItem(key) ?? last;
      } catch { /* use the in-memory copy when storage is unavailable */ }
      if (system !== env.system()) return;
      if (marker !== prior || info.source === "instance") {
        if (info.source !== "account" || info.timezone !== system) {
          info = await env.request(system);
          if (!current() || info.source !== "account" || info.timezone !== system) return;
        }
        try {
          env.storage.setItem(key, marker);
        } catch { /* optional */ }
      }
      last = marker;
    }
    if (current() && system === env.system() && supported(info.timezone)) env.apply(info.timezone);
  }

  function sync() {
    if (pending) return pending;
    const system = env.system();
    pending = update().catch(() => {
      // Offline and older servers: keep the last working view and retry on the next foreground event.
    }).finally(() => {
      pending = undefined;
      if (current() && system !== env.system()) void sync();
    });
    return pending;
  }

  function stop() {
    ended = true;
    try {
      if (last && env.storage.getItem(key) === last) env.storage.removeItem(key);
    } catch { /* optional */ }
  }
  return { sync, stop };
}

export function installAccountTime() {
  const clock = createTimeSync({
    scope: () => resolveScope()?.account,
    system: systemZone,
    request: (zone) => call<AccountTime>("/api/timezone", zone ? {
      method: "PUT",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ timezone: zone }),
    } : { cache: "no-store" }),
    apply: (zone) => { accountZone.value = zone; },
    storage: localStorage,
  });
  let observed = systemZone();
  const foreground = () => {
    if (document.hidden) return;
    observed = systemZone();
    void clock.sync();
  };
  const resume = (event: PageTransitionEvent) => { if (event.persisted) foreground(); };
  document.addEventListener("visibilitychange", foreground);
  window.addEventListener("pageshow", resume);
  window.addEventListener("focus", foreground);
  window.addEventListener("online", foreground);
  // System changes while a tab stays visible have no portable DOM event. Never poll the server.
  const timer = window.setInterval(() => {
    if (!document.hidden && observed !== systemZone()) foreground();
  }, 60_000);
  const off = onSessionEnd(() => {
    clock.stop();
    clearInterval(timer);
    document.removeEventListener("visibilitychange", foreground);
    window.removeEventListener("pageshow", resume);
    window.removeEventListener("focus", foreground);
    window.removeEventListener("online", foreground);
    off();
  });
  foreground();
}
