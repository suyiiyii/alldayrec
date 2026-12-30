import { onMounted, onUnmounted, ref, watch, type Ref } from "vue";
import { recordWsPerf } from "./webPerf.ts";

// The server pushes status every 2 s. After a long screen-off Android freezes the WebView and the socket
// dies without onclose, so silence longer than STALE_MS counts as a drop. onResync runs after every
// reconnect: what was pushed while away has to be fetched again.
const STALE_MS = 15000;

export function useSocket(onMessage: (m: any) => void, onResync: () => void) {
  const connected = ref(false);
  const disconnected = ref(false); // initial connection is still pending until open or a drop
  let ws: WebSocket | null = null,
    last = 0,
    openedAt = 0,
    droppedAt = 0,
    opened = false,
    stopped = false,
    timer = 0,
    retry = 0;

  function connect() {
    if (stopped || ws) return;
    clearTimeout(retry);
    retry = 0;
    ws = new WebSocket(`${location.protocol === "https:" ? "wss" : "ws"}://${location.host}/ws?time=utc`);
    last = Date.now();
    ws.onopen = () => {
      const now = Date.now();
      connected.value = true;
      disconnected.value = false;
      openedAt = now;
      recordWsPerf(opened ? "reconnect" : "open", {
        downtimeMs: opened && droppedAt ? Math.max(0, now - droppedAt) : undefined,
      });
      droppedAt = 0;
      if (opened) onResync();
      opened = true;
    };
    ws.onmessage = (e) => {
      last = Date.now();
      onMessage(JSON.parse(e.data));
    };
    ws.onerror = () => {
      recordWsPerf("error");
    };
    const current = ws;
    ws.onclose = (ev?: CloseEvent) => {
      if (stopped || ws !== current) return;
      const now = Date.now();
      droppedAt = now;
      disconnected.value = true;
      recordWsPerf("close", {
        code: ev?.code,
        wasClean: ev?.wasClean,
        uptimeMs: openedAt ? Math.max(0, now - openedAt) : undefined,
      });
      ws = null;
      connected.value = false;
      retry = window.setTimeout(connect, 2000);
    };
  }
  function watchdog() {
    if (stopped || !ws || document.hidden || Date.now() - last < STALE_MS) return;
    const now = Date.now();
    droppedAt = now;
    recordWsPerf("stale_drop", { uptimeMs: openedAt ? Math.max(0, now - openedAt) : undefined });
    disconnected.value = true;
    ws.onopen = ws.onmessage = ws.onerror = ws.onclose = null;
    ws.close();
    ws = null;
    connected.value = false;
    connect();
  }
  onMounted(() => {
    connect();
    timer = window.setInterval(watchdog, 5000);
    document.addEventListener("visibilitychange", watchdog);
  });
  onUnmounted(() => {
    stopped = true;
    clearInterval(timer);
    clearTimeout(retry);
    connected.value = false;
    document.removeEventListener("visibilitychange", watchdog);
    if (ws) {
      ws.onopen = ws.onmessage = ws.onerror = ws.onclose = null;
      ws.close();
      ws = null;
    }
  });
  // false when not connected: nothing is queued
  function send(m: unknown): boolean {
    if (ws?.readyState !== WebSocket.OPEN) return false;
    ws.send(JSON.stringify(m));
    return true;
  }
  return { connected, disconnected, send };
}

// The live analysis and drafts run only while a page shows today in front (server watch_until): a heartbeat every
// 20 s while on() holds, and a wake when the page comes back to the front so a stale analysis is redone at once.
// live: the live page itself; while it is open the phones upload short pieces (server live_until).
export function useWatch(
  send: (m: unknown) => boolean,
  connected: Ref<boolean>,
  on: () => boolean = () => true,
  live = false,
) {
  let wake = true,
    timer = 0;
  const beat = () => {
    if (on() && !document.hidden && send({ type: "watch", wake, live })) wake = false;
  };
  const onVisible = () => {
    if (document.hidden) return;
    wake = true;
    beat();
  };
  onMounted(() => {
    timer = window.setInterval(beat, 20000);
    document.addEventListener("visibilitychange", onVisible);
  });
  onUnmounted(() => {
    clearInterval(timer);
    document.removeEventListener("visibilitychange", onVisible);
  });
  watch([connected, on], ([c, o]) => c && o && ((wake = true), beat()));
}
