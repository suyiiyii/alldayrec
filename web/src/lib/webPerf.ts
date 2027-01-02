// Opt-in, privacy-sanitized frontend profiling & observability (load speed, cache hit rate,
// page completeness, API/WS health, JS long tasks, and runtime/JSBridge errors).
// Strictly OFF by default: registers zero observers, listeners, timers, or extra HTTP requests
// unless enabled via existing /api/status (`client_perf: true`) or App bridge (`enabled: true`).
// Never records conversation text, transcripts, todos, person names, query strings, or tokens.
import type { App } from "vue";
import type { Router } from "vue-router";

const detectPlatform = (ua: string): "android" | "ios" | null =>
  (/AllDayRecApp\/\S+ \((android|ios)\)/.exec(ua)?.[1] as "android" | "ios" | undefined) ??
  (/; wv\)/.test(ua) ? "android" : null);

export type PerfKind =
  | "load"
  | "nav"
  | "cache"
  | "api"
  | "longtask"
  | "avail"
  | "ws"
  | "webview"
  | "error";

export type CacheTier = "strong" | "revalidated" | "miss" | "unknown";

export interface PerfEvent {
  kind: PerfKind;
  source: "web";
  platform: "ios" | "android" | "web";
  app_ver: string;
  route: string;
  name: string;
  ok?: 0 | 1 | null;
  ms?: number | null;
  data?: Record<string, unknown>;
}

export interface BridgePerfContext {
  seq?: number;
  trigger?: string;
  clickMs?: number;
  pageStartMs?: number;
  pageFinishMs?: number;
  platform?: "ios" | "android";
  appVer?: string;
  enabled?: boolean;
}

type PerfWindow = typeof globalThis & {
  __ADR_PERF_CTX__?: BridgePerfContext;
  __ADR_PERF_SET_CTX__?: (ctx: BridgePerfContext) => void;
  AllDayRecPerf?: { postMessage(msg: string): void };
};

const STORAGE_KEY = "adr_client_perf";
const MAX_QUEUE = 50;
const FLUSH_SIZE = 10;
const FLUSH_MS = 5000;
const RATE_WINDOW_MS = 60_000;
const RATE_MAX_EVENTS = 30;
const ERR_DEDUP_MS = 30_000;
const BLANK_CHECK_MS = 5000;
const TIMEOUT_MS = 12_000;
const DOM_THROTTLE_MS = 200;

const PAGE_ROUTES = new Set([
  "/",
  "/conversations",
  "/live",
  "/me",
  "/todos",
  "/c/:id",
  "/episode/:id",
  "/calendar",
  "/progress",
  "/speakers",
  "/p/:name",
  "/device/:name",
  "/import",
  "/record",
  "/connect",
  "/terms",
]);

const API_ROUTES = new Set([
  "/api/addresses",
  "/api/aliases",
  "/api/app-setup",
  "/api/app/latest",
  "/api/ask",
  "/api/ask/stream",
  "/api/ask/live/:device",
  "/api/ask/voice",
  "/api/audio",
  "/api/calendar",
  "/api/calls",
  "/api/chunks",
  "/api/chunks/end",
  "/api/client-config",
  "/api/conversation/:id",
  "/api/conversation/:id/audio",
  "/api/conversation/:id/feedback",
  "/api/conversation/:id/live",
  "/api/conversation/:id/rename",
  "/api/conversation/:id/speakers",
  "/api/conversation/:id/summarize",
  "/api/conversations",
  "/api/coverage",
  "/api/days",
  "/api/device-gain",
  "/api/device-log",
  "/api/device-status",
  "/api/episode/:id",
  "/api/episode/:id/unmerge",
  "/api/events",
  "/api/feedback",
  "/api/firmware",
  "/api/firmware/latest",
  "/api/firmware/:model/:version",
  "/api/health",
  "/api/hold/release",
  "/api/lang",
  "/api/late-backfill",
  "/api/late-requeue",
  "/api/listen",
  "/api/live",
  "/api/live/:device",
  "/api/mcp-links",
  "/api/mcp-links/:id",
  "/api/names",
  "/api/perf",
  "/api/perf/client",
  "/api/people",
  "/api/people/:id",
  "/api/people/:id/merge",
  "/api/people/:id/split",
  "/api/person/:name",
  "/api/person/:name/profile",
  "/api/person/:name/speech",
  "/api/phone-spans",
  "/api/quality",
  "/api/recap",
  "/api/recap/:date",
  "/api/reports",
  "/api/search",
  "/api/self",
  "/api/sentences",
  "/api/sentences/:sid/report",
  "/api/sentences/:sid/speaker",
  "/api/sentences/:sid/star",
  "/api/sounds/day",
  "/api/sounds/wrong",
  "/api/sounds/wrong/:id",
  "/api/speakers",
  "/api/speakers/detach",
  "/api/speakers/evidence",
  "/api/speakers/name",
  "/api/speakers/undo",
  "/api/speakers/:gid",
  "/api/speakers/:gid/halves",
  "/api/speakers/:gid/split",
  "/api/split",
  "/api/split/recheck",
  "/api/stars",
  "/api/status",
  "/api/tags",
  "/api/terms",
  "/api/terms/local",
  "/api/todos/auto",
  "/api/todos/due",
  "/api/todos/marks",
  "/api/todos/:id/auto",
  "/api/todos/:id/mark",
  "/api/todos/:id/restore",
  "/api/transcript/window",
  "/api/upgrades",
  "/api/voice-check",
  "/api/voice-clip/:name",
  "/api/voiceprint",
  "/api/voiceprint/compare",
  "/api/voiceprint/nearest",
]);

const ROUTE_RULES: [RegExp, string][] = [
  [/^\/c\/[^/]+$/, "/c/:id"],
  [/^\/episode\/[^/]+$/, "/episode/:id"],
  [/^\/p\/[^/]+$/, "/p/:name"],
  [/^\/device\/[^/]+$/, "/device/:name"],
  [/^\/api\/conversation\/[^/]+$/, "/api/conversation/:id"],
  [/^\/api\/conversation\/[^/]+\/(audio|feedback|live|rename|speakers|summarize)$/, "/api/conversation/:id/$1"],
  [/^\/api\/episode\/[^/]+$/, "/api/episode/:id"],
  [/^\/api\/episode\/[^/]+\/unmerge$/, "/api/episode/:id/unmerge"],
  [/^\/api\/people\/[^/]+$/, "/api/people/:id"],
  [/^\/api\/people\/[^/]+\/(merge|split)$/, "/api/people/:id/$1"],
  [/^\/api\/person\/[^/]+$/, "/api/person/:name"],
  [/^\/api\/person\/[^/]+\/(profile|speech)$/, "/api/person/:name/$1"],
  [/^\/api\/speakers\/(?!detach$|evidence$|name$|undo$)[^/]+$/, "/api/speakers/:gid"],
  [/^\/api\/speakers\/(?!detach\/|evidence\/|name\/|undo\/)[^/]+\/(halves|split)$/, "/api/speakers/:gid/$1"],
  [/^\/api\/sentences\/[^/]+\/(report|speaker|star)$/, "/api/sentences/:sid/$1"],
  [/^\/api\/todos\/(?!due$|auto$|marks$)[^/]+\/(auto|mark|restore)$/, "/api/todos/:id/$1"],
  [/^\/api\/recap\/[^/]+$/, "/api/recap/:date"],
  [/^\/api\/voice-clip\/[^/]+$/, "/api/voice-clip/:name"],
  [/^\/api\/live\/[^/]+$/, "/api/live/:device"],
  [/^\/api\/ask\/live\/[^/]+$/, "/api/ask/live/:device"],
  [/^\/api\/mcp-links\/[^/]+$/, "/api/mcp-links/:id"],
  [/^\/api\/sounds\/wrong\/[^/]+$/, "/api/sounds/wrong/:id"],
  [/^\/api\/firmware\/(?!latest$)[^/]+\/[^/]+$/, "/api/firmware/:model/:version"],
  [/^\/mcp\/k\/.*$/, "/mcp/k/:secret"],
];

// Primary data API per route (never includes /api/status on list/caption pages so fast status doesn't spoof data_ready)
const PRIMARY_APIS: Record<string, string[]> = {
  "/": ["/api/search", "/api/conversations"],
  "/conversations": ["/api/search", "/api/conversations"],
  "/live": ["/api/sentences"],
  "/speakers": ["/api/speakers"],
  "/p/:name": ["/api/speakers", "/api/person/:name"],
  "/c/:id": ["/api/conversation/:id"],
  "/episode/:id": ["/api/episode/:id"],
  "/todos": ["/api/todos/due"],
  "/calendar": ["/api/calendar"],
  "/progress": ["/api/status"],
  "/device/:name": ["/api/device-log"],
};

const SCRUB_RULES: [RegExp, string][] = [
  [/https?:\/\/[^/\s)"']+/g, "<origin>"],
  // Preserve stack frame :line:col while stripping full query string (including colons like ?at=12:00&q=...)
  [/\?[^\s)"']*?(:\d+:\d+)(?=[\s)"']|$)/g, "$1"],
  [/\?[^\s)"']*/g, ""],
  [/#[^\s)"']*/g, ""],
  [/\/(p|c|episode|device)\/[^/\s?#,"')]+/g, "/$1/:redacted"],
  [
    /\/api\/(people|person|conversation|episode|voice-clip|speakers|sentences|todos|live|ask\/live|mcp-links|aliases|names|voiceprint|device-gain|device-log|audio|listen|stars|recap|tags|terms)\/[^\s?#,"')]+/g,
    "/api/$1/:redacted",
  ],
  [/\/mcp\/k\/[^\s?#,"')]+/g, "/mcp/k/:secret"],
  [/\bBearer\s+[A-Za-z0-9._~+/=-]+/gi, "Bearer <redacted>"],
  [
    /["']?\b(token|secret|password|passwd|api[_-]?key|cookie|auth|authorization|session|k)\b["']?\s*[:=]\s*(?:"[^"\n]*"|'[^'\n]*'|[^\s,;"'&)}\]]+)/gi,
    "$1=<redacted>",
  ],
  [/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g, "<email>"],
  [/\b(?:\d{1,3}\.){3}\d{1,3}\b/g, "<ip>"],
  [/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/gi, "<uuid>"],
  [/\/(?:Users|home|opt|root|var\/mobile|private\/var|data\/user|data\/data|storage\/emulated)\/[^\s:)"']+/g, "/<path>"],
  [/[A-Za-z]:\\[^\s:)"']+/g, "<path>"],
  [/\b[A-Za-z0-9_-]{24,}\b/g, "<token>"],
  [/[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]+/g, "<text>"],
];

export function normalizeRoute(raw: string): string {
  if (!raw) return "/";
  let s = raw.trim().replace(/^https?:\/\/[^/?#]+/, "");
  s = s.split("?", 1)[0]!.split("#", 1)[0]!;
  if (!s.startsWith("/")) s = "/" + s;
  if (s.length > 1 && s.endsWith("/")) s = s.replace(/\/+$/, "");
  for (const [pat, repl] of ROUTE_RULES) {
    if (pat.test(s)) {
      s = s.replace(pat, repl);
      break;
    }
  }
  if (PAGE_ROUTES.has(s)) return s;
  if (API_ROUTES.has(s)) return s;
  if (s.startsWith("/api/")) return "/api/other";
  if (s === "/mcp" || s === "/mcp/k/:secret") return s;
  return "/other";
}

export function sanitizeText(raw: unknown, limit = 200): string {
  if (raw == null) return "";
  let s = String(raw).replace(/\r/g, " ").trim();
  for (const [pat, repl] of SCRUB_RULES) s = s.replace(pat, repl);
  return s.replace(/[ \t]{2,}/g, " ").slice(0, limit);
}

export function sanitizeStack(raw: unknown): string {
  if (typeof raw !== "string" || !raw) return "";
  return raw
    .split("\n")
    .slice(0, 8)
    .map((line) => sanitizeText(line, 120))
    .filter(Boolean)
    .join("\n")
    .slice(0, 800);
}

export function uaFamily(ua: string): string {
  const appPlat = detectPlatform(ua);
  if (appPlat === "ios") return "ios-webview";
  if (appPlat === "android") return "android-webview";
  if (/iPhone|iPad|iPod/i.test(ua)) return "ios-safari";
  if (/Android/i.test(ua)) return "android-browser";
  if (/Firefox\//i.test(ua)) return "desktop-firefox";
  if (/Edg\//i.test(ua)) return "desktop-edge";
  if (/Chrome\//i.test(ua)) return "desktop-chrome";
  if (/Safari\//i.test(ua)) return "desktop-safari";
  return "other";
}

export function appVersionOf(ua: string): string {
  const m = /AllDayRecApp\/([A-Za-z0-9._+-]{1,32})/.exec(ua);
  return m?.[1] ?? "web";
}

export function apiBucket(ms: number): string {
  if (ms <= 100) return "le_100ms";
  if (ms <= 300) return "le_300ms";
  if (ms <= 1000) return "le_1000ms";
  if (ms <= 3000) return "le_3000ms";
  return "gt_3000ms";
}

export function statusClass(status: number): string {
  if (status === 0) return "network";
  if (status >= 200 && status < 300) return "2xx";
  if (status >= 300 && status < 400) return "3xx";
  if (status >= 400 && status < 500) return "4xx";
  if (status >= 500 && status < 600) return "5xx";
  return "other";
}

export interface ResourceLike {
  name: string;
  initiatorType?: string;
  transferSize?: number;
  encodedBodySize?: number;
  decodedBodySize?: number;
  responseStatus?: number;
  deliveryType?: string;
  duration?: number;
}

export function classifyResourceCache(r: ResourceLike): CacheTier {
  const status = r.responseStatus ?? 0;
  const xfer = r.transferSize ?? -1;
  const enc = r.encodedBodySize ?? 0;
  const dec = r.decodedBodySize ?? 0;
  const dur = r.duration ?? 0;
  if (status === 304) return "revalidated";
  if (xfer === 0) {
    if (dec > 0 || enc > 0 || r.deliveryType === "cache" || dur < 15) return "strong";
    return "unknown";
  }
  if (xfer > 0) {
    if (enc > 0 && xfer < enc && xfer < 1024) return "revalidated";
    return "miss";
  }
  return "unknown";
}

export function summarizeResourceCache(entries: ResourceLike[], origin = ""): Record<string, number> {
  const out = {
    total: 0,
    strong: 0,
    revalidated: 0,
    miss: 0,
    unknown: 0,
    transfer_bytes: 0,
    js_strong: 0,
    js_revalidated: 0,
    js_miss: 0,
    css_strong: 0,
    css_revalidated: 0,
    css_miss: 0,
    hit_ratio: 0,
    strong_ratio: 0,
  };
  for (const r of entries) {
    if (!r.name) continue;
    if (origin && !r.name.startsWith(origin)) continue;
    const path = r.name.replace(/^https?:\/\/[^/?#]+/, "").split("?", 1)[0]!;
    const isAsset =
      path.startsWith("/assets/") || /\.(?:js|mjs|css|woff2?|svg|png|webp|ico)$/i.test(path);
    if (!isAsset) continue;
    const tier = classifyResourceCache(r);
    out.total++;
    out[tier]++;
    if (typeof r.transferSize === "number" && r.transferSize > 0) out.transfer_bytes += r.transferSize;
    const isJs = /\.(?:m?js)$/i.test(path);
    const isCss = /\.css$/i.test(path);
    if (isJs && tier !== "unknown") out[`js_${tier}` as "js_strong" | "js_revalidated" | "js_miss"]++;
    if (isCss && tier !== "unknown")
      out[`css_${tier}` as "css_strong" | "css_revalidated" | "css_miss"]++;
  }
  const known = out.strong + out.revalidated + out.miss;
  out.hit_ratio = known ? Math.round(((out.strong + out.revalidated) / known) * 10000) / 10000 : 0;
  out.strong_ratio = known ? Math.round((out.strong / known) * 10000) / 10000 : 0;
  return out;
}

function shortHash(s: string): string {
  let h = 2166136261;
  for (let i = 0; i < s.length; i++) {
    h ^= s.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  return (h >>> 0).toString(16).padStart(8, "0");
}

function round1(n: number): number {
  return Math.round(n * 10) / 10;
}

export interface Transport {
  send(json: string, beacon: boolean): Promise<number | void> | void;
}

export interface StorageLike {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem?(key: string): void;
}

export interface WebPerfOptions {
  ua?: string;
  initialRoute?: string;
  mode?: string;
  now?: () => number;
  perfNow?: () => number;
  transport?: Transport;
  storage?: StorageLike | null;
}

interface RouteSession {
  route: string;
  fromRoute?: string;
  trigger: string;
  startPerf: number;
  startEpoch: number;
  settled: boolean;
  hadSkeleton: boolean;
  skeletonMs: number | null;
  dataReadyMs: number | null;
  apiOk: number;
  apiFail: number;
  isInitial: boolean;
  blankTimer: ReturnType<typeof setTimeout> | null;
  timeoutTimer: ReturnType<typeof setTimeout> | null;
}

interface ApiAgg {
  route: string;
  method: string;
  statusClass: string;
  bucket: string;
  count: number;
  samples: number[];
}

export class WebPerfClient {
  state: "on" | "off" = "off";
  queue: PerfEvent[] = [];
  private readonly ua: string;
  private readonly platform: "ios" | "android" | "web";
  private readonly isDemo: boolean;
  private appVer: string;
  private readonly now: () => number;
  private readonly perfNow: () => number;
  private readonly transport: Transport;
  private readonly storage: StorageLike | null;
  private route: string;
  private bridgeCtx: BridgePerfContext = {};
  private fcpMs: number | null = null;
  private lcpMs: number | null = null;
  private navEmitted = false;
  private cacheEmitted = false;
  private rateTimestamps: number[] = [];
  private errSeen = new Map<string, number>();
  private apiAggs = new Map<string, ApiAgg>();
  private longTaskCount = 0;
  private longTaskTotalMs = 0;
  private longTaskMaxMs = 0;
  private longTaskSamples: number[] = [];
  private flushTimer: ReturnType<typeof setInterval> | null = null;
  private domThrottleTimer: ReturnType<typeof setTimeout> | null = null;
  private observers: { disconnect(): void }[] = [];
  private domObserver: MutationObserver | null = null;
  private session: RouteSession | null = null;
  private flushing = false;
  private active = false;
  private appRef: App | undefined;
  private routerRef: Router | undefined;
  private prevVueErrHandler: App["config"]["errorHandler"] | undefined;
  private unsubRouterAfter: (() => void) | null = null;
  private unsubRouterError: (() => void) | null = null;
  private onWinError: ((ev: Event) => void) | null = null;
  private onUnhandledRej: ((ev: PromiseRejectionEvent) => void) | null = null;
  private onVisChange: (() => void) | null = null;
  private onPageHide: (() => void) | null = null;

  constructor(opts: WebPerfOptions = {}) {
    this.ua = opts.ua ?? (typeof navigator !== "undefined" ? navigator.userAgent : "");
    this.platform = detectPlatform(this.ua) ?? "web";
    this.appVer = appVersionOf(this.ua);
    this.now = opts.now ?? (() => Date.now());
    this.perfNow = opts.perfNow ?? (() => (typeof performance !== "undefined" ? performance.now() : 0));
    this.route = normalizeRoute(
      opts.initialRoute ?? (typeof location !== "undefined" ? location.pathname : "/"),
    );
    this.storage = opts.storage === undefined ? safeSessionStorage() : opts.storage;
    this.transport = opts.transport ?? defaultTransport();

    const mode = opts.mode ?? (typeof import.meta !== "undefined" ? import.meta.env?.MODE : undefined);
    this.isDemo = mode === "demo";
    if (this.isDemo) {
      this.state = "off";
      return;
    }
    const win = globalThis as PerfWindow;
    if (win.__ADR_PERF_CTX__) {
      this.bridgeCtx = { ...win.__ADR_PERF_CTX__ };
      if (win.__ADR_PERF_CTX__.appVer) this.appVer = win.__ADR_PERF_CTX__.appVer.slice(0, 32);
      if (win.__ADR_PERF_CTX__.enabled === true) {
        this.state = "on";
        return;
      }
      if (win.__ADR_PERF_CTX__.enabled === false) {
        this.state = "off";
        return;
      }
    }
    if (this.storage?.getItem(STORAGE_KEY) === "1") {
      this.state = "on";
    }
  }

  get enabled(): boolean {
    return this.state === "on";
  }

  get observerCount(): number {
    return this.observers.length + (this.domObserver ? 1 : 0);
  }

  get hasFlushTimer(): boolean {
    return this.flushTimer !== null;
  }

  applyBridgeContext(ctx: BridgePerfContext) {
    if (!ctx || typeof ctx !== "object" || this.isDemo) return;
    this.bridgeCtx = { ...this.bridgeCtx, ...ctx };
    if (ctx.appVer) this.appVer = ctx.appVer.slice(0, 32);
    if (typeof ctx.enabled === "boolean") {
      this.setEnabled(ctx.enabled);
    }
  }

  setEnabled(on: boolean) {
    if (this.isDemo) return;
    const next = on ? "on" : "off";
    try {
      if (on) this.storage?.setItem(STORAGE_KEY, "1");
      else if (this.storage?.removeItem) this.storage.removeItem(STORAGE_KEY);
      else this.storage?.setItem(STORAGE_KEY, "0");
    } catch {}
    if (this.state === next) {
      if (on && !this.active) this.activate();
      return;
    }
    this.state = next;
    if (!on) {
      this.teardown();
      return;
    }
    this.activate();
  }

  notifyStatus(clientPerf?: boolean) {
    if (clientPerf === true) this.setEnabled(true);
    else if (clientPerf === false) this.setEnabled(false);
  }

  private teardown() {
    this.active = false;
    this.queue.length = 0;
    this.apiAggs.clear();
    this.longTaskCount = 0;
    this.longTaskTotalMs = 0;
    this.longTaskMaxMs = 0;
    this.longTaskSamples = [];
    if (this.flushTimer) {
      clearInterval(this.flushTimer);
      this.flushTimer = null;
    }
    if (this.domThrottleTimer) {
      clearTimeout(this.domThrottleTimer);
      this.domThrottleTimer = null;
    }
    this.stopSessionTimers();
    this.session = null;
    this.domObserver?.disconnect();
    this.domObserver = null;
    for (const o of this.observers) {
      try {
        o.disconnect();
      } catch {}
    }
    this.observers = [];
    if (typeof window !== "undefined") {
      if (this.onWinError) window.removeEventListener("error", this.onWinError, true);
      if (this.onUnhandledRej) window.removeEventListener("unhandledrejection", this.onUnhandledRej);
      if (this.onPageHide) window.removeEventListener("pagehide", this.onPageHide);
    }
    if (typeof document !== "undefined" && this.onVisChange) {
      document.removeEventListener("visibilitychange", this.onVisChange);
    }
    this.onWinError = null;
    this.onUnhandledRej = null;
    this.onVisChange = null;
    this.onPageHide = null;
    if (this.appRef) {
      this.appRef.config.errorHandler = this.prevVueErrHandler;
    }
    this.unsubRouterAfter?.();
    this.unsubRouterAfter = null;
    this.unsubRouterError?.();
    this.unsubRouterError = null;
  }

  private ensureFlushTimer() {
    if (this.flushTimer || this.state !== "on") return;
    this.flushTimer = setInterval(() => {
      void this.flush(false);
    }, FLUSH_MS);
    (this.flushTimer as { unref?: () => void }).unref?.();
  }

  private allowRate(): boolean {
    const t = this.now();
    const cutoff = t - RATE_WINDOW_MS;
    while (this.rateTimestamps.length && this.rateTimestamps[0]! < cutoff) {
      this.rateTimestamps.shift();
    }
    if (this.rateTimestamps.length >= RATE_MAX_EVENTS) return false;
    this.rateTimestamps.push(t);
    return true;
  }

  enqueue(
    ev: Omit<PerfEvent, "source" | "platform" | "app_ver" | "route"> & { route?: string },
    autoFlush = true,
    bypassRateLimit = false,
  ) {
    if (this.state !== "on") return;
    if (!bypassRateLimit && !this.allowRate()) return;
    const item: PerfEvent = {
      kind: ev.kind,
      source: "web",
      platform: this.bridgeCtx.platform ?? this.platform,
      app_ver: this.appVer,
      route: normalizeRoute(ev.route ?? this.route),
      name: ev.name,
      ok: ev.ok ?? null,
      ms: ev.ms != null && Number.isFinite(ev.ms) ? round1(Math.max(0, ev.ms)) : null,
      data: ev.data,
    };
    if (this.queue.length >= MAX_QUEUE) this.queue.shift();
    this.queue.push(item);
    if (autoFlush && !this.flushing && this.queue.length >= FLUSH_SIZE) {
      void this.flush(false);
    }
  }

  private hasBridge(): boolean {
    return Boolean((globalThis as PerfWindow).AllDayRecPerf);
  }

  private postBridgeMilestone(stage: string, ms?: number | null, extra?: Record<string, unknown>) {
    if (this.state !== "on") return;
    const ch = (globalThis as PerfWindow).AllDayRecPerf;
    if (!ch) return;
    try {
      ch.postMessage(
        JSON.stringify({
          type: "milestone",
          seq: this.bridgeCtx.seq ?? 0,
          stage,
          route: this.route,
          ms: ms != null ? round1(ms) : null,
          ...extra,
        }),
      );
    } catch (e) {
      this.recordError("jsbridge", "BridgeError", sanitizeText(e), "", { tag: "AllDayRecPerf" });
    }
  }

  recordApi(path: string, method: string, status: number, ms: number, errCode = "") {
    if (this.state !== "on") return;
    const route = normalizeRoute(path);
    if (route === "/api/perf/client") return;
    const sc = statusClass(status);
    const b = apiBucket(ms);
    const m = (method || "GET").toUpperCase().slice(0, 8);
    if (this.session && !this.session.settled) {
      if (status >= 200 && status < 400) {
        this.session.apiOk++;
        const primaries = PRIMARY_APIS[this.session.route] ?? [];
        if (primaries.some((p) => route === p || route.startsWith(p + "/"))) {
          if (this.session.dataReadyMs == null) {
            this.session.dataReadyMs = round1(Math.max(0, this.perfNow() - this.session.startPerf));
            this.postBridgeMilestone("data_ready", this.session.dataReadyMs);
          }
          this.checkSettled();
        }
      } else {
        this.session.apiFail++;
      }
    }
    if (status === 0 || status >= 400 || ms >= 300) {
      const name =
        status === 0
          ? "network_err"
          : status >= 500
            ? "http_5xx"
            : status >= 400
              ? "http_4xx"
              : "api_slow";
      this.enqueue({
        kind: "api",
        route,
        name,
        ok: status >= 200 && status < 400 ? 1 : 0,
        ms,
        data: {
          method: m,
          status,
          status_class: sc,
          bucket: b,
          ...(errCode ? { err_code: errCode.slice(0, 32) } : {}),
        },
      });
      return;
    }
    const key = `${route}|${m}|${sc}|${b}`;
    let agg = this.apiAggs.get(key);
    if (!agg) {
      agg = { route, method: m, statusClass: sc, bucket: b, count: 0, samples: [] };
      this.apiAggs.set(key, agg);
    }
    agg.count++;
    if (agg.samples.length < 20) agg.samples.push(round1(ms));
  }

  recordWs(
    event: "open" | "reconnect" | "close" | "stale_drop" | "error",
    detail: { code?: number; wasClean?: boolean; uptimeMs?: number; downtimeMs?: number } = {},
  ) {
    if (this.state !== "on") return;
    const ok = event === "open" || event === "reconnect" ? 1 : 0;
    this.enqueue({
      kind: "ws",
      name: event,
      ok,
      ms: detail.downtimeMs ?? detail.uptimeMs ?? null,
      data: {
        event,
        ...(detail.code != null ? { code: detail.code } : {}),
        ...(detail.wasClean != null ? { was_clean: detail.wasClean } : {}),
        ...(detail.uptimeMs != null ? { uptime_ms: round1(detail.uptimeMs) } : {}),
        ...(detail.downtimeMs != null ? { downtime_ms: round1(detail.downtimeMs) } : {}),
        ...(event === "reconnect" ? { reconnect: true } : {}),
      },
    });
  }

  recordError(
    kindName: "onerror" | "unhandledrejection" | "vue_error" | "router_error" | "jsbridge" | "resource",
    errorType: string,
    message: string,
    stack = "",
    extra: Record<string, unknown> = {},
  ) {
    if (this.state !== "on") return;
    const msg = sanitizeText(message, 200);
    const stk = sanitizeStack(stack);
    const topFrame = stk.split("\n", 1)[0] ?? "";
    const fp = shortHash(`${kindName}|${errorType}|${this.route}|${topFrame || msg.slice(0, 80)}`);
    const t = this.now();
    const prev = this.errSeen.get(fp);
    if (prev != null && t - prev < ERR_DEDUP_MS) return;
    this.errSeen.set(fp, t);
    if (this.errSeen.size > 64) {
      const oldest = this.errSeen.keys().next().value;
      if (oldest) this.errSeen.delete(oldest);
    }
    this.enqueue({
      kind: "error",
      name: kindName,
      ok: 0,
      data: {
        error_type: sanitizeText(errorType, 40) || "Error",
        message: msg,
        ...(stk ? { stack: stk } : {}),
        fingerprint: fp,
        ua_family: uaFamily(this.ua),
        ...extra,
      },
    });
  }

  recordLongTask(durationMs: number) {
    if (this.state !== "on" || !Number.isFinite(durationMs) || durationMs <= 0) return;
    this.longTaskCount++;
    this.longTaskTotalMs += durationMs;
    if (durationMs > this.longTaskMaxMs) this.longTaskMaxMs = durationMs;
    if (this.longTaskSamples.length < 30) this.longTaskSamples.push(round1(durationMs));
  }

  private flushAggregates() {
    const aggs = [...this.apiAggs.values()];
    this.apiAggs.clear();
    for (const agg of aggs) {
      const sorted = agg.samples.slice().sort((a, b) => a - b);
      const n = sorted.length;
      const p50 = n ? sorted[Math.floor(n / 2)]! : 0;
      const p95 = n ? sorted[Math.min(n - 1, Math.floor(n * 0.95))]! : 0;
      const max = n ? sorted[n - 1]! : 0;
      this.enqueue(
        {
          kind: "api",
          route: agg.route,
          name: "api_ok",
          ok: 1,
          ms: p50,
          data: {
            method: agg.method,
            status_class: agg.statusClass,
            bucket: agg.bucket,
            count: agg.count,
            p50_ms: p50,
            p95_ms: p95,
            max_ms: max,
          },
        },
        false,
        true,
      );
    }

    if (this.longTaskCount > 0) {
      const count = this.longTaskCount;
      const totalMs = this.longTaskTotalMs;
      const maxMs = this.longTaskMaxMs;
      const sorted = this.longTaskSamples.slice().sort((a, b) => a - b);
      this.longTaskCount = 0;
      this.longTaskTotalMs = 0;
      this.longTaskMaxMs = 0;
      this.longTaskSamples = [];
      const p95 = sorted.length ? sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * 0.95))]! : 0;
      this.enqueue(
        {
          kind: "longtask",
          name: "longtask",
          ms: round1(maxMs),
          data: {
            count,
            total_ms: round1(totalMs),
            max_ms: round1(maxMs),
            p95_ms: p95,
          },
        },
        false,
        true,
      );
    }
  }

  async flush(beacon = false) {
    if (this.state !== "on" || this.flushing) return;
    this.flushing = true;
    try {
      this.flushAggregates();
      if (!this.queue.length) return;
      const batch = this.queue.splice(0, MAX_QUEUE);
      const payload = JSON.stringify({ events: batch });
      const status = await this.transport.send(payload, beacon);
      if (status === 403) {
        this.setEnabled(false);
      }
    } catch {
      // Never block or throw from profiling transport
    } finally {
      this.flushing = false;
    }
  }

  startRoute(nextRoute: string, isInitial = false, trigger = "spa_nav") {
    if (this.state !== "on") return;
    const normalized = normalizeRoute(nextRoute);
    if (this.session && !this.session.settled) {
      this.finishSession("aborted", "route_change");
    }
    const fromRoute = isInitial ? undefined : this.route;
    this.route = normalized;
    const startPerf = isInitial ? 0 : this.perfNow();
    const startEpoch = isInitial ? this.now() - this.perfNow() : this.now();
    this.session = {
      route: normalized,
      fromRoute,
      trigger: isInitial ? this.bridgeCtx.trigger || "navigate" : trigger,
      startPerf,
      startEpoch,
      settled: false,
      hadSkeleton: false,
      skeletonMs: null,
      dataReadyMs: null,
      apiOk: 0,
      apiFail: 0,
      isInitial,
      blankTimer: null,
      timeoutTimer: null,
    };
    this.session.blankTimer = setTimeout(() => this.checkBlank(), BLANK_CHECK_MS);
    (this.session.blankTimer as { unref?: () => void }).unref?.();
    // For initial WebView loads, App owns the single authoritative 12s foreground timeout (no double avail:timeout);
    // SPA transitions inside the WebView (!isInitial) still keep Web's 12s timeout guard.
    if (!isInitial || !this.hasBridge()) {
      this.session.timeoutTimer = setTimeout(() => {
        if (this.session && !this.session.settled) {
          this.finishSession("timeout", "load_timeout");
        }
      }, TIMEOUT_MS);
      (this.session.timeoutTimer as { unref?: () => void }).unref?.();
    }
    // If dynamically activated mid-load (e.g. after /api/status returned client_perf: true),
    // recover primary API completion time retroactively from PerformanceResourceTiming.
    if (isInitial && typeof performance !== "undefined" && typeof performance.getEntriesByType === "function") {
      const primaries = PRIMARY_APIS[normalized] ?? [];
      if (primaries.length > 0) {
        const res = performance.getEntriesByType("resource") as (PerformanceResourceTiming & { responseEnd?: number })[];
        for (const r of res) {
          const rRoute = normalizeRoute(r.name);
          if (primaries.some((p) => rRoute === p || rRoute.startsWith(p + "/")) && (r.responseEnd ?? 0) > 0) {
            this.session.dataReadyMs = round1(r.responseEnd);
            this.session.apiOk++;
            break;
          }
        }
      }
    }
    this.watchDomForSettlement();
  }

  markStage(stage: "skeleton_hide" | "data_ready" | "complete") {
    if (this.state !== "on" || !this.session || this.session.settled) return;
    const elapsed = round1(Math.max(0, this.perfNow() - this.session.startPerf));
    if (stage === "skeleton_hide" && this.session.skeletonMs == null) {
      this.session.skeletonMs = elapsed;
      this.postBridgeMilestone("skeleton_hide", elapsed);
    } else if (stage === "data_ready" && this.session.dataReadyMs == null) {
      this.session.dataReadyMs = elapsed;
      this.postBridgeMilestone("data_ready", elapsed);
    }
    if (stage === "complete") {
      this.finishSession("complete", "explicit");
    } else {
      this.checkSettled();
    }
  }

  private stopSessionTimers() {
    if (!this.session) return;
    if (this.session.blankTimer) clearTimeout(this.session.blankTimer);
    if (this.session.timeoutTimer) clearTimeout(this.session.timeoutTimer);
    this.session.blankTimer = null;
    this.session.timeoutTimer = null;
  }

  private inspectDom(): { hasSkeleton: boolean; hasContent: boolean; textLen: number } {
    if (typeof document === "undefined") return { hasSkeleton: false, hasContent: true, textLen: 1 };
    const root = document.getElementById("app") ?? document.body;
    if (!root) return { hasSkeleton: false, hasContent: false, textLen: 0 };
    const hasSkeleton = !!root.querySelector(".skel, [data-skeleton], [aria-busy='true']");
    const textLen = (root.textContent ?? "").trim().length;
    const hasContent = textLen > 0 && !hasSkeleton;
    return { hasSkeleton, hasContent, textLen };
  }

  private watchDomForSettlement() {
    this.domObserver?.disconnect();
    this.domObserver = null;
    if (this.domThrottleTimer) {
      clearTimeout(this.domThrottleTimer);
      this.domThrottleTimer = null;
    }
    if (typeof MutationObserver === "undefined" || typeof document === "undefined") return;
    const root = document.getElementById("app");
    if (!root) return;
    const runCheck = () => {
      if (!this.session || this.session.settled) return;
      const { hasSkeleton, hasContent } = this.inspectDom();
      if (hasSkeleton) this.session.hadSkeleton = true;
      if (this.session.hadSkeleton && !hasSkeleton && this.session.skeletonMs == null) {
        this.session.skeletonMs = round1(Math.max(0, this.perfNow() - this.session.startPerf));
        this.postBridgeMilestone("skeleton_hide", this.session.skeletonMs);
      }
      if (hasContent) this.checkSettled();
    };
    const throttled = () => {
      if (this.domThrottleTimer || !this.session || this.session.settled) return;
      this.domThrottleTimer = setTimeout(() => {
        this.domThrottleTimer = null;
        runCheck();
      }, DOM_THROTTLE_MS);
      (this.domThrottleTimer as { unref?: () => void }).unref?.();
    };
    this.domObserver = new MutationObserver(throttled);
    this.domObserver.observe(root, { childList: true, subtree: true });
    queueMicrotask(runCheck);
  }

  private checkSettled() {
    if (!this.session || this.session.settled) return;
    const { hasSkeleton, hasContent } = this.inspectDom();
    if (!hasContent || hasSkeleton) return;
    const primaries = PRIMARY_APIS[this.session.route] ?? [];
    if (primaries.length > 0 && this.session.dataReadyMs == null) {
      return;
    }
    this.finishSession("complete", "dom_and_data");
  }

  private checkBlank() {
    if (!this.session || this.session.settled) return;
    const { hasContent, hasSkeleton, textLen } = this.inspectDom();
    if (hasContent) {
      const primaries = PRIMARY_APIS[this.session.route] ?? [];
      if (primaries.length === 0 || this.session.dataReadyMs != null) {
        this.finishSession("complete", "settled_at_check");
      }
      return;
    }
    if (!hasSkeleton && textLen === 0) {
      this.finishSession("blank", "empty_root");
    }
  }

  private finishSession(outcome: "complete" | "blank" | "timeout" | "aborted", reason: string) {
    const s = this.session;
    if (!s || s.settled) return;
    s.settled = true;
    this.stopSessionTimers();
    if (this.domThrottleTimer) {
      clearTimeout(this.domThrottleTimer);
      this.domThrottleTimer = null;
    }
    this.domObserver?.disconnect();
    this.domObserver = null;
    const elapsed = round1(Math.max(0, this.perfNow() - s.startPerf));
    const { textLen } = this.inspectDom();
    this.enqueue({
      kind: "avail",
      route: s.route,
      name: outcome,
      ok: outcome === "complete" ? 1 : 0,
      ms: elapsed,
      data: {
        outcome,
        trigger: s.trigger,
        reason,
        elapsed_ms: elapsed,
        had_skeleton: s.hadSkeleton,
        text_len: Math.min(textLen, 10000),
        api_ok: s.apiOk,
        api_fail: s.apiFail,
      },
    });
    // Only emit load/nav timing metrics on genuine completion; aborted/blank/timeout never pollute load quantiles.
    if (outcome === "complete") {
      if (s.isInitial) {
        this.emitNavigationAndCache(s, elapsed);
      } else {
        this.enqueue({
          kind: "nav",
          route: s.route,
          name: "spa_nav",
          ok: 1,
          ms: elapsed,
          data: {
            trigger: s.trigger,
            from_route: s.fromRoute,
            skeleton_ms: s.skeletonMs,
            data_ready_ms: s.dataReadyMs,
            load_ms: elapsed,
          },
        });
      }
    }
    this.postBridgeMilestone(outcome, elapsed, {
      skeleton_ms: s.skeletonMs,
      data_ready_ms: s.dataReadyMs,
      fcp_ms: this.fcpMs,
      lcp_ms: this.lcpMs,
    });
  }

  private emitNavigationAndCache(s: RouteSession, readyMs: number) {
    if (!this.navEmitted && typeof performance !== "undefined") {
      this.navEmitted = true;
      const nav = performance.getEntriesByType?.("navigation")?.[0] as
        | (PerformanceNavigationTiming & { responseStatus?: number })
        | undefined;
      const data: Record<string, unknown> = {
        trigger: this.bridgeCtx.trigger || (nav?.type ?? "navigate"),
        nav_type: nav?.type ?? "navigate",
        fcp_ms: this.fcpMs,
        lcp_ms: this.lcpMs,
        skeleton_ms: s.skeletonMs,
        data_ready_ms: s.dataReadyMs ?? readyMs,
      };
      if (nav) {
        data.dns_ms = round1(Math.max(0, nav.domainLookupEnd - nav.domainLookupStart));
        data.tcp_ms = round1(Math.max(0, nav.connectEnd - nav.connectStart));
        if (nav.secureConnectionStart > 0) {
          data.tls_ms = round1(Math.max(0, nav.connectEnd - nav.secureConnectionStart));
        }
        data.ttfb_ms = round1(Math.max(0, nav.responseStart - nav.requestStart));
        data.dcl_ms = round1(Math.max(0, nav.domContentLoadedEventEnd));
        if (nav.loadEventEnd > 0) data.load_ms = round1(nav.loadEventEnd);
        if (nav.transferSize > 0) data.transfer_bytes = nav.transferSize;
        if (typeof nav.responseStatus === "number" && nav.responseStatus > 0) {
          data.doc_status = nav.responseStatus;
        }
      }
      this.enqueue({
        kind: "load",
        route: s.route,
        name: String(data.trigger || "navigate"),
        ok: 1,
        ms: (data.data_ready_ms as number | undefined) ?? readyMs,
        data,
      });
    }
    if (!this.cacheEmitted && typeof performance !== "undefined") {
      this.cacheEmitted = true;
      const resources = (performance.getEntriesByType?.("resource") ?? []) as ResourceLike[];
      const origin = typeof location !== "undefined" ? location.origin : "";
      const summary = summarizeResourceCache(resources, origin);
      if (summary.total > 0) {
        this.enqueue({
          kind: "cache",
          route: s.route,
          name: "assets",
          ok: 1,
          data: summary,
        });
      }
    }
  }

  install(app?: App, router?: Router) {
    this.appRef = app;
    this.routerRef = router;
    if (this.isDemo) return;
    const win = globalThis as PerfWindow;
    win.__ADR_PERF_SET_CTX__ = (ctx: BridgePerfContext) => this.applyBridgeContext(ctx);
    // Strictly zero observers, listeners, timers, or network requests while state === "off".
    if (this.state === "on") {
      this.activate();
    }
  }

  private activate() {
    if (this.active || this.state !== "on" || this.isDemo) return;
    this.active = true;

    if (typeof PerformanceObserver !== "undefined") {
      this.observe("paint", (entries) => {
        for (const e of entries) {
          if (e.name === "first-contentful-paint" && this.fcpMs == null) {
            this.fcpMs = round1(e.startTime);
            this.postBridgeMilestone("fcp", this.fcpMs);
          }
        }
      });
      this.observe("largest-contentful-paint", (entries) => {
        const last = entries[entries.length - 1];
        if (last) this.lcpMs = round1(last.startTime);
      });
      this.observe("longtask", (entries) => {
        for (const e of entries) this.recordLongTask(e.duration);
      });
    }

    if (typeof window !== "undefined") {
      this.onWinError = (ev: Event) => {
        if (typeof ErrorEvent !== "undefined" && ev instanceof ErrorEvent) {
          this.recordError(
            "onerror",
            ev.error?.name || "Error",
            ev.message || String(ev.error || "script error"),
            ev.error?.stack || `${ev.filename || ""}:${ev.lineno || 0}:${ev.colno || 0}`,
            { line: ev.lineno || 0, col: ev.colno || 0 },
          );
        } else {
          const target = ev.target as HTMLElement | null;
          const tag = target?.tagName?.toLowerCase();
          if (tag === "script" || tag === "link" || tag === "img") {
            const src = (target as HTMLScriptElement).src || (target as HTMLLinkElement).href || "";
            this.recordError("resource", "ResourceLoadError", `${tag} failed: ${src}`, "", { tag });
          }
        }
      };
      this.onUnhandledRej = (ev: PromiseRejectionEvent) => {
        const reason = ev.reason;
        this.recordError(
          "unhandledrejection",
          reason?.name || "UnhandledRejection",
          reason?.message || String(reason || "promise rejected"),
          reason?.stack || "",
        );
      };
      const onHide = () => {
        if (this.session && !this.session.settled) {
          this.finishSession("aborted", "page_hidden");
        }
        void this.flush(true);
      };
      this.onVisChange = () => {
        if (document.visibilityState === "hidden") onHide();
      };
      this.onPageHide = onHide;
      window.addEventListener("error", this.onWinError, true);
      window.addEventListener("unhandledrejection", this.onUnhandledRej);
      document.addEventListener("visibilitychange", this.onVisChange);
      window.addEventListener("pagehide", this.onPageHide);
    }

    if (this.appRef) {
      this.prevVueErrHandler = this.appRef.config.errorHandler;
      const prev = this.prevVueErrHandler;
      this.appRef.config.errorHandler = (err, instance, info) => {
        const e = err as Error | undefined;
        this.recordError("vue_error", e?.name || "VueError", e?.message || String(err), e?.stack || "", {
          tag: sanitizeText(info, 32),
        });
        prev?.(err, instance, info);
      };
    }

    if (this.routerRef) {
      let firstAfter = !(this.routerRef.currentRoute?.value?.matched?.length);
      const curPath = this.routerRef.currentRoute?.value?.path;
      if (curPath) this.route = normalizeRoute(curPath);
      this.unsubRouterAfter = this.routerRef.afterEach((to, _from, failure) => {
        if (failure) return;
        const norm = normalizeRoute(to.path);
        if (firstAfter) {
          firstAfter = false;
          this.route = norm;
          if (!this.session) this.startRoute(norm, true);
          else this.session.route = norm;
          return;
        }
        this.startRoute(norm, false, "spa_nav");
      });
      this.unsubRouterError = this.routerRef.onError((err, to) => {
        const e = err as Error | undefined;
        this.recordError("router_error", e?.name || "RouterError", e?.message || String(err), e?.stack || "", {
          tag: normalizeRoute(to?.path ?? this.route),
        });
      });
    }

    this.startRoute(this.route, true);
    this.ensureFlushTimer();
  }

  private observe(type: string, cb: (entries: PerformanceEntry[]) => void) {
    try {
      const obs = new PerformanceObserver((list) => cb(list.getEntries()));
      obs.observe({ type, buffered: true } as PerformanceObserverInit);
      this.observers.push(obs);
    } catch {
      // Unsupported PerformanceObserver entry type in this engine (e.g. longtask in WKWebView)
    }
  }
}

function safeSessionStorage(): StorageLike | null {
  try {
    return typeof sessionStorage !== "undefined" ? sessionStorage : null;
  } catch {
    return null;
  }
}

function defaultTransport(): Transport {
  return {
    async send(json: string, beacon: boolean): Promise<number | void> {
      if (beacon && typeof navigator !== "undefined" && typeof navigator.sendBeacon === "function") {
        const ok = navigator.sendBeacon(
          "/api/perf/client",
          new Blob([json], { type: "application/json" }),
        );
        if (ok) return;
      }
      if (typeof fetch !== "function") return;
      const r = await fetch("/api/perf/client", {
        method: "POST",
        credentials: "same-origin",
        keepalive: true,
        headers: { "Content-Type": "application/json" },
        body: json,
      });
      return r.status;
    },
  };
}

let singleton: WebPerfClient | null = null;
const instance = () => (singleton ??= new WebPerfClient());

export function installWebPerf(app: App, router: Router) {
  instance().install(app, router);
}

export function notifyClientPerf(enabled?: boolean) {
  if (singleton) singleton.notifyStatus(enabled);
}

export function recordApiPerf(path: string, method: string, status: number, ms: number, errCode = "") {
  if (singleton) singleton.recordApi(path, method, status, ms, errCode);
}

export function recordWsPerf(
  event: "open" | "reconnect" | "close" | "stale_drop" | "error",
  detail?: { code?: number; wasClean?: boolean; uptimeMs?: number; downtimeMs?: number },
) {
  if (singleton) singleton.recordWs(event, detail);
}

export function recordBridgeError(channel: string, err: unknown) {
  if (singleton) {
    const e = err as Error | undefined;
    singleton.recordError("jsbridge", e?.name || "BridgeError", e?.message || String(err), e?.stack || "", {
      tag: channel,
    });
  }
}

export function markWebPerfStage(stage: "skeleton_hide" | "data_ready" | "complete") {
  if (singleton) singleton.markStage(stage);
}
