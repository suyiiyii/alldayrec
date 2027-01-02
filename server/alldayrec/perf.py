"""What the server spends, kept in the tenant's store (db.SCHEMA's perf_* tables) for KEEP_DAYS: the event loop's
stalls (monitor.loop_stalls) and the process each minute (monitor.metrics_loop), both in the first tenant's store; every
HTTP request (Requests); each final piece and draft pass of a device's pipeline (device_pipeline). How long things take,
never what was said. GET /api/perf?day= reads a day of it, and from a copy of a store:

    python -m alldayrec.perf export <live.db> <YYYY-MM-DD> > perf.json
    python -m alldayrec.perf import-stalls <live.db> <server.log>    the stall lines a log has (before the table), once
"""
import contextlib
import datetime as dt
import json
import math
import os
import re
import sqlite3
import sys
import time
from pathlib import Path

from alldayrec import core
from alldayrec import db
from alldayrec import tenant
from alldayrec import threads
from alldayrec.tenant import T

KEEP_DAYS = 90
SLOW_MS = 50  # a request this slow is a row of its own; every one is in its minute's row
TABLES = ("perf_stalls", "perf_samples", "perf_requests", "perf_pieces", "perf_client")
POOLS = {"infer": threads.INFER, "asr": threads.ASR, "media": threads.MEDIA, "db": threads.DB, "vad": threads.VAD}

# Client profiling allowlists & privacy scrubbers (immutable module constants for tenant-isolation AST checks)
CLIENT_KINDS = frozenset(("load", "nav", "cache", "api", "longtask", "avail", "ws", "webview", "error"))
CLIENT_SOURCES = frozenset(("web", "app"))
CLIENT_PLATFORMS = frozenset(("ios", "android", "web"))
CLIENT_AVAIL_OUTCOMES = frozenset(("complete", "blank", "timeout", "aborted", "load_failed"))
CLIENT_STATUS_CLASSES = frozenset(("2xx", "3xx", "4xx", "5xx", "network", "other"))
CLIENT_API_BUCKETS = frozenset(("le_100ms", "le_300ms", "le_1000ms", "le_3000ms", "gt_3000ms", "unknown"))
CLIENT_LOAD_TRIGGERS = frozenset((
    "cold_start", "tab_switch", "retry", "reload", "resume_reload", "etag_reload",
    "prewarm", "navigate", "back_forward", "spa_nav", "other",
))
CLIENT_WEBVIEW_EVENTS = frozenset(("page_load", "resource_error", "process_terminated", "load_timeout", "other"))
CLIENT_WS_EVENTS = frozenset(("open", "reconnect", "close", "stale_drop", "error", "other"))
CLIENT_ERROR_KINDS = frozenset(("onerror", "unhandledrejection", "vue_error", "router_error", "jsbridge", "resource", "other"))
CLIENT_CACHE_TIERS = ("strong", "revalidated", "miss", "unknown")
# Web owns navigation/paint/data stages; App WebView owns click->start/finish/ready bridge stages (disjoint, no double count)
CLIENT_WEB_LOAD_STAGES = (
    ("ttfb", "ttfb_ms"),
    ("fcp", "fcp_ms"),
    ("lcp", "lcp_ms"),
    ("dcl", "dcl_ms"),
    ("load", "load_ms"),
    ("skeleton", "skeleton_ms"),
    ("data_ready", "data_ready_ms"),
)
CLIENT_APP_LOAD_STAGES = (
    ("click_to_start", "click_to_start_ms"),
    ("click_to_finish", "click_to_finish_ms"),
    ("click_to_ready", "click_to_ready_ms"),
)
CLIENT_MAX_BATCH = 100
CLIENT_MAX_DATA_BYTES = 2048
CLIENT_MAX_STAT_KEYS = 2048
CLIENT_PAGE_ROUTES = frozenset((
    "/", "/conversations", "/live", "/me", "/todos", "/c/:id", "/episode/:id", "/calendar", "/progress",
    "/speakers", "/p/:name", "/device/:name", "/import", "/record", "/connect", "/terms",
))
# Strict exact allowlist of known API route templates (mirrors test_routes_snapshot.py; unknown subpaths -> /api/other)
CLIENT_API_ROUTES = frozenset((
    "/api/addresses", "/api/aliases", "/api/app-setup", "/api/app/latest", "/api/asr/test", "/api/ask",
    "/api/ask/stream", "/api/ask/live/:device", "/api/ask/voice", "/api/audio", "/api/calendar", "/api/calls",
    "/api/chunks", "/api/chunks/end", "/api/client-config",
    "/api/conversation/:id", "/api/conversation/:id/audio", "/api/conversation/:id/feedback",
    "/api/conversation/:id/live", "/api/conversation/:id/rename", "/api/conversation/:id/speakers",
    "/api/conversation/:id/summarize", "/api/conversations", "/api/coverage", "/api/days",
    "/api/device-gain", "/api/device-log", "/api/device-status", "/api/episode/:id",
    "/api/episode/:id/unmerge", "/api/events", "/api/feedback",
    "/api/firmware", "/api/firmware/latest", "/api/firmware/:model/:version",
    "/api/firmware/:model/mcumgr_smp/:version",
    "/api/health", "/api/hold/release", "/api/lang", "/api/late-backfill", "/api/late-requeue",
    "/api/listen", "/api/live", "/api/live/:device",
    "/api/mcp-links", "/api/mcp-links/:id", "/api/names", "/api/perf", "/api/perf/client",
    "/api/people", "/api/people/:id", "/api/people/:id/merge", "/api/people/:id/split",
    "/api/person/:name", "/api/person/:name/profile", "/api/person/:name/speech",
    "/api/phone-spans", "/api/quality", "/api/recap", "/api/recap/:date", "/api/reports",
    "/api/recorder-ownership/certificate",
    "/api/search", "/api/self", "/api/sentences",
    "/api/sentences/:sid/report", "/api/sentences/:sid/speaker", "/api/sentences/:sid/star",
    "/api/sounds/day", "/api/sounds/wrong", "/api/sounds/wrong/:id",
    "/api/speakers", "/api/speakers/detach", "/api/speakers/evidence", "/api/speakers/name",
    "/api/speakers/undo", "/api/speakers/:gid", "/api/speakers/:gid/halves", "/api/speakers/:gid/split",
    "/api/split", "/api/split/recheck", "/api/stars", "/api/status", "/api/tags",
    "/api/terms", "/api/terms/local", "/api/todos/auto", "/api/todos/due", "/api/todos/marks",
    "/api/todos/:id/auto", "/api/todos/:id/mark", "/api/todos/:id/restore",
    "/api/transcript/window", "/api/upgrades", "/api/voice-check", "/api/voice-clip/:name",
    "/api/voiceprint", "/api/voiceprint/compare", "/api/voiceprint/nearest",
))
_ROUTE_RULES = (
    (re.compile(r"^/c/[^/]+$"), "/c/:id"),
    (re.compile(r"^/episode/[^/]+$"), "/episode/:id"),
    (re.compile(r"^/p/[^/]+$"), "/p/:name"),
    (re.compile(r"^/device/[^/]+$"), "/device/:name"),
    (re.compile(r"^/api/conversation/[^/]+$"), "/api/conversation/:id"),
    (re.compile(r"^/api/conversation/[^/]+/(audio|feedback|live|rename|speakers|summarize)$"), r"/api/conversation/:id/\1"),
    (re.compile(r"^/api/episode/[^/]+$"), "/api/episode/:id"),
    (re.compile(r"^/api/episode/[^/]+/unmerge$"), "/api/episode/:id/unmerge"),
    (re.compile(r"^/api/people/[^/]+$"), "/api/people/:id"),
    (re.compile(r"^/api/people/[^/]+/(merge|split)$"), r"/api/people/:id/\1"),
    (re.compile(r"^/api/person/[^/]+$"), "/api/person/:name"),
    (re.compile(r"^/api/person/[^/]+/(profile|speech)$"), r"/api/person/:name/\1"),
    (re.compile(r"^/api/speakers/(?!detach$|evidence$|name$|undo$)[^/]+$"), "/api/speakers/:gid"),
    (re.compile(r"^/api/speakers/(?!detach/|evidence/|name/|undo/)[^/]+/(halves|split)$"), r"/api/speakers/:gid/\1"),
    (re.compile(r"^/api/sentences/[^/]+/(report|speaker|star)$"), r"/api/sentences/:sid/\1"),
    (re.compile(r"^/api/todos/(?!due$|auto$|marks$)[^/]+/(auto|mark|restore)$"), r"/api/todos/:id/\1"),
    (re.compile(r"^/api/recap/[^/]+$"), "/api/recap/:date"),
    (re.compile(r"^/api/voice-clip/[^/]+$"), "/api/voice-clip/:name"),
    (re.compile(r"^/api/live/[^/]+$"), "/api/live/:device"),
    (re.compile(r"^/api/ask/live/[^/]+$"), "/api/ask/live/:device"),
    (re.compile(r"^/api/mcp-links/[^/]+$"), "/api/mcp-links/:id"),
    (re.compile(r"^/api/sounds/wrong/[^/]+$"), "/api/sounds/wrong/:id"),
    (re.compile(r"^/api/firmware/(?!latest$)[^/]+/mcumgr_smp/[^/]+$"), "/api/firmware/:model/mcumgr_smp/:version"),
    (re.compile(r"^/api/firmware/(?!latest$)[^/]+/[^/]+$"), "/api/firmware/:model/:version"),
    (re.compile(r"^/mcp/k/.*$"), "/mcp/k/:secret"),
)
_SCRUB_RULES = (
    (re.compile(r"https?://[^/\s)\"']+"), "<origin>"),
    # Preserve stack frame :line:col while stripping full query string (including colons like ?at=12:00&q=...)
    (re.compile(r"\?[^\s)\"']*?(:\d+:\d+)(?=[\s)\"']|$)"), r"\1"),
    (re.compile(r"\?[^\s)\"']*"), ""),
    (re.compile(r"#[^\s)\"']*"), ""),
    (re.compile(r"/(p|c|episode|device)/[^/\s?#,\"')]+"), r"/\1/:redacted"),
    (re.compile(r"/api/(people|person|conversation|episode|voice-clip|speakers|sentences|todos|live|ask/live|mcp-links|aliases|names|voiceprint|device-gain|device-log|audio|listen|stars|recap|tags|terms)/[^\s?#,\"')]+"), r"/api/\1/:redacted"),
    (re.compile(r"/mcp/k/[^\s?#,\"')]+"), "/mcp/k/:secret"),
    (re.compile(r"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]+"), "Bearer <redacted>"),
    (re.compile(r"(?i)[\"']?\b(token|secret|password|passwd|api[_-]?key|cookie|auth|authorization|session|k)\b[\"']?\s*[:=]\s*(?:\"[^\"\n]*\"|'[^'\n]*'|[^\s,;\"'&)}\]]+)"), r"\1=<redacted>"),
    (re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"), "<email>"),
    (re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b"), "<ip>"),
    (re.compile(r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"), "<uuid>"),
    (re.compile(r"/(?:Users|home|opt|root|var/mobile|private/var|data/user|data/data|storage/emulated)/[^\s:)\"']+"), "/<path>"),
    (re.compile(r"[A-Za-z]:\\[^\s:)\"']+"), "<path>"),
    (re.compile(r"\b[A-Za-z0-9_-]{24,}\b"), "<token>"),
    # Scrub CJK runs in free-text error messages/descriptions so names/transcripts/todos never leak
    (re.compile(r"[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]+"), "<text>"),
)
_SAFE_TOKEN = re.compile(r"[^A-Za-z0-9._:+/-]")
_DATA_KEYS = (
    ("load", frozenset((
        "trigger", "nav_type", "dns_ms", "tcp_ms", "tls_ms", "ttfb_ms", "dcl_ms", "load_ms",
        "fcp_ms", "lcp_ms", "skeleton_ms", "data_ready_ms", "click_to_start_ms",
        "click_to_finish_ms", "click_to_ready_ms", "click_to_fcp_ms", "click_to_data_ready_ms",
        "transfer_bytes", "doc_status", "from_route",
    ))),
    ("nav", frozenset((
        "trigger", "from_route", "skeleton_ms", "data_ready_ms", "load_ms",
    ))),
    ("cache", frozenset((
        "total", "strong", "revalidated", "miss", "unknown", "hit_ratio", "strong_ratio",
        "transfer_bytes", "js_strong", "js_revalidated", "js_miss",
        "css_strong", "css_revalidated", "css_miss", "doc_cache",
    ))),
    ("api", frozenset((
        "method", "status", "status_class", "bucket", "count", "err_code", "p50_ms", "p95_ms", "max_ms",
    ))),
    ("longtask", frozenset(("count", "total_ms", "max_ms", "p95_ms"))),
    ("avail", frozenset((
        "outcome", "trigger", "reason", "elapsed_ms", "had_skeleton", "text_len", "api_ok", "api_fail",
    ))),
    ("ws", frozenset(("event", "reason", "code", "was_clean", "uptime_ms", "downtime_ms", "reconnect"))),
    ("webview", frozenset((
        "event", "tab", "trigger", "code", "error_type", "main_frame", "in_foreground", "desc",
        "click_to_start_ms", "start_to_finish_ms", "click_to_finish_ms", "click_to_ready_ms", "elapsed_ms",
    ))),
    ("error", frozenset((
        "error_type", "message", "stack", "fingerprint", "ua_family", "count", "tag", "line", "col",
    ))),
)
CLIENT_SIGNED_INT_KEYS = frozenset(("code", "status", "tab", "line", "col"))
CLIENT_UINT_KEYS = frozenset((
    "count", "total", "strong", "revalidated", "miss", "unknown", "transfer_bytes", "doc_status",
    "js_strong", "js_revalidated", "js_miss", "css_strong", "css_revalidated", "css_miss",
    "text_len", "api_ok", "api_fail",
))
CLIENT_FLOAT_KEYS = frozenset((
    "dns_ms", "tcp_ms", "tls_ms", "ttfb_ms", "dcl_ms", "load_ms", "fcp_ms", "lcp_ms",
    "skeleton_ms", "data_ready_ms", "click_to_start_ms", "start_to_finish_ms",
    "click_to_finish_ms", "click_to_ready_ms", "click_to_fcp_ms", "click_to_data_ready_ms",
    "hit_ratio", "strong_ratio", "p50_ms", "p95_ms", "max_ms", "total_ms", "elapsed_ms",
    "uptime_ms", "downtime_ms",
))
CLIENT_BOOL_KEYS = frozenset(("had_skeleton", "was_clean", "reconnect", "main_frame", "in_foreground"))


def now() -> str:
    return dt.datetime.now().isoformat(timespec="milliseconds")


def first(f, *args):
    """f(*args) in the first tenant's store, where the process's own rows go (none: a test without tenants)."""
    snap = tenant.snapshot(core.TENANTS)
    if snap:
        tenant.call(snap[0], f, *args)


def add(acc: dict | None, **kv):
    if acc is not None:
        for k, v in kv.items():
            acc[k] = acc.get(k, 0.0) + v


@contextlib.contextmanager
def timed(acc: dict | None, key: str):
    """The block's ms added to acc[key] (none: not counted)."""
    t = time.perf_counter()
    try:
        yield
    finally:
        add(acc, **{key: (time.perf_counter() - t) * 1000})


# a device's pieces

def piece(device: str, layer: str, piece_s: float | None, sentences: int | None, acc: dict):
    """A perf_pieces row of what acc holds (timed's keys: decode_ms, vad_ms, fed_s, asr_ms, embed_ms, commit_ms),
    and acc emptied for the layer's next piece."""
    r = lambda k: round(acc[k], 1) if k in acc else None
    db.conn().execute("INSERT INTO perf_pieces VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                      (now(), device, layer, piece_s and round(piece_s, 2), sentences, r("decode_ms"), r("vad_ms"), r("fed_s"),
                       r("asr_ms"), r("embed_ms"), r("commit_ms")))
    acc.clear()


# the event loop

STALL = "INSERT INTO perf_stalls VALUES (?, ?, ?, ?)"
_minute = {"lag": [], "busy": dict.fromkeys(POOLS, 0), "waiting": dict.fromkeys(POOLS, 0)}


def stall(at: str, ms: int, frames: str, suppressed: int):
    first(lambda: db.conn().execute(STALL, (at, ms, frames, suppressed)))


def beat(lag_s: float):
    """One beat of loop_stalls' task, lag_s late: the minute's lag, and how busy each thread pool is right now."""
    _minute["lag"].append(lag_s * 1000)
    for k, lim in POOLS.items():
        s = lim.statistics()
        _minute["busy"][k] += s.borrowed_tokens
        _minute["waiting"][k] = max(_minute["waiting"][k], s.tasks_waiting)


# the process each minute

_last = {"cpu": sum(os.times()[:4]), "at": time.monotonic(), "pruned": ""}


def memory() -> tuple[float | None, float | None]:
    """RSS and its high-water mark in MB: both from /proc on Linux; on macOS the mark only (getrusage)."""
    if sys.platform == "linux":
        f = dict(line.split(":", 1) for line in Path("/proc/self/status").read_text().splitlines() if ":" in line)
        return int(f["VmRSS"].split()[0]) / 1024, int(f["VmHWM"].split()[0]) / 1024
    if sys.platform == "darwin":
        import resource
        return None, resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 2**20  # bytes there
    return None, None


def sample(queued: int, clients: int) -> dict:
    """The process since the last call, a perf_samples row in the first tenant's store; every tenant's requests of the
    minute (flush); once a day, rows older than KEEP_DAYS dropped. Returned for the metrics push."""
    cpu, at = sum(os.times()[:4]), time.monotonic()  # user, system, children's user and system
    lag, n = sorted(_minute["lag"]), len(_minute["lag"])
    rss, hwm = memory()
    s = {"at": now(), "s": round(at - _last["at"], 1), "cpu_s": round(cpu - _last["cpu"], 2),
         "rss_mb": rss and round(rss, 1), "hwm_mb": hwm and round(hwm, 1),
         "lag_p50_ms": round(lag[n // 2], 1) if n else None, "lag_p99_ms": round(lag[int(n * 0.99)], 1) if n else None,
         "lag_max_ms": round(lag[-1], 1) if n else None,
         # beats: none when LOOP_STALL_MS is 0 (no beat)
         "threads": {k: {"busy": round(_minute["busy"][k] / n, 2), "waiting": _minute["waiting"][k]} for k in POOLS} if n else None,
         "queued": queued, "clients": clients}
    _last.update(cpu=cpu, at=at)
    _minute.update(lag=[], busy=dict.fromkeys(POOLS, 0), waiting=dict.fromkeys(POOLS, 0))
    first(lambda: db.conn().execute("INSERT INTO perf_samples VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                                    (*[s[k] for k in ("at", "s", "cpu_s", "rss_mb", "hwm_mb", "lag_p50_ms", "lag_p99_ms", "lag_max_ms")],
                                     s["threads"] and json.dumps(s["threads"], separators=(",", ":")), queued, clients)))
    today = dt.date.today().isoformat()
    for t in tenant.snapshot(core.TENANTS):
        tenant.call(t, flush)
        if _last["pruned"] != today:
            tenant.call(t, prune)
    _last["pruned"] = today
    return s


def prune():
    lo = (dt.date.today() - dt.timedelta(days=KEEP_DAYS)).isoformat()
    for table in TABLES:
        db.conn().execute(f"DELETE FROM {table} WHERE at < ?", (lo,))


# HTTP requests

class Requests:
    """Times every HTTP request but /api/health (no tenant) to its last byte: one of SLOW_MS or more is a perf_requests
    row at once; all go into their tenant's minute (T().requests), a row per method, route and status (flush). Inside
    auth.Tenants: the tenant is known."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http" or scope["path"] == "/api/health" or scope.get("auth_public"):
            return await self.app(scope, receive, send)
        t0, out = time.perf_counter(), {"status": 500, "bytes": 0}  # no answer: the error the server sends for it

        async def sent(m):
            if m["type"] == "http.response.start":
                out["status"] = m["status"]
            elif m["type"] == "http.response.body":
                out["bytes"] += len(m.get("body", b""))
            await send(m)
        try:
            await self.app(scope, receive, sent)
        finally:
            ms = (time.perf_counter() - t0) * 1000
            route = scope.get("route")  # the template (/api/conversation/{conv_id}), set once routed: never a device or a name
            key = (scope["method"], getattr(route, "path", "?"), out["status"])
            T().requests.setdefault(key, []).append((ms, out["bytes"]))
            if ms >= SLOW_MS:
                db.conn().execute("INSERT INTO perf_requests VALUES (?, ?, ?, ?, NULL, ?, NULL, NULL, ?)", (now(), *key, round(ms, 1), out["bytes"]))


def flush():
    """The current tenant's requests since the last flush, a perf_requests row per method, route and status."""
    reqs, T().requests = T().requests, {}
    at, rows = now(), []
    for key, xs in reqs.items():
        ms = sorted(x[0] for x in xs)
        rows.append((at, *key, len(ms), round(ms[-1], 1), round(ms[len(ms) // 2], 1), round(ms[int(len(ms) * 0.95)], 1), sum(x[1] for x in xs)))
    db.conn().executemany("INSERT INTO perf_requests VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", rows)


# reading it

def day(c: sqlite3.Connection, d: str) -> dict:
    """A day's (YYYY-MM-DD) rows of each table in a store, oldest first: {stalls, samples, requests, pieces, client}."""
    hi = (dt.date.fromisoformat(d) + dt.timedelta(days=1)).isoformat()
    out = {t.removeprefix("perf_"): [dict(r) for r in c.execute(f"SELECT * FROM {t} WHERE at >= ? AND at < ? ORDER BY at", (d, hi))]
           for t in TABLES}
    for r in out["samples"]:
        r["threads"] = r["threads"] and json.loads(r["threads"])
    for r in out["client"]:
        r["data"] = r["data"] and json.loads(r["data"])
    return out


# client (web + WebView) profiling

def normalize_route(raw: object) -> str:
    """Normalize a page or API path to a bounded route template; strips scheme/host/query/hash and dynamic IDs/names."""
    if not isinstance(raw, str):
        return "/other"
    s = raw.strip()
    if not s:
        return "/"
    s = re.sub(r"^https?://[^/?#]+", "", s)
    s = s.split("?", 1)[0].split("#", 1)[0]
    if not s.startswith("/"):
        s = "/" + s
    if len(s) > 1 and s.endswith("/"):
        s = s.rstrip("/")
    for pat, repl in _ROUTE_RULES:
        if pat.match(s):
            s = pat.sub(repl, s, count=1)
            break
    if s in CLIENT_PAGE_ROUTES:
        return s
    if s in CLIENT_API_ROUTES:
        return s
    if s.startswith("/api/"):
        return "/api/other"
    if s == "/mcp" or s == "/mcp/k/:secret":
        return s
    return "/other"


def sanitize_text(raw: object, limit: int = 200) -> str:
    """Strip origins, query strings, tokens, emails, IPs, UUIDs and local paths from diagnostic text."""
    if not isinstance(raw, str):
        return ""
    s = raw.replace("\r", " ").strip()
    for pat, repl in _SCRUB_RULES:
        s = pat.sub(repl, s)
    s = re.sub(r"[ \t]{2,}", " ", s)
    return s[:limit]


def _safe_label(raw: object, default: str = "unknown", limit: int = 40) -> str:
    if not isinstance(raw, str):
        return default
    s = _SAFE_TOKEN.sub("_", raw.strip())[:limit].strip("_")
    return s or default


def _num(v: object, hi: float = 3_600_000.0) -> float | None:
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        return None
    f = float(v)
    if not math.isfinite(f) or f < 0 or f > hi:  # NaN, Infinity or out of plausible range
        return None
    return round(f, 1)


def _api_bucket(ms: float | None) -> str:
    if ms is None:
        return "unknown"
    if ms <= 100:
        return "le_100ms"
    if ms <= 300:
        return "le_300ms"
    if ms <= 1000:
        return "le_1000ms"
    if ms <= 3000:
        return "le_3000ms"
    return "gt_3000ms"


def _status_class(status: object) -> str:
    if isinstance(status, bool) or not isinstance(status, int):
        return "other"
    if status == 0:
        return "network"
    if 200 <= status < 300:
        return "2xx"
    if 300 <= status < 400:
        return "3xx"
    if 400 <= status < 500:
        return "4xx"
    if 500 <= status < 600:
        return "5xx"
    return "other"


def _allowed_data_keys(kind: str) -> frozenset[str]:
    for k, keys in _DATA_KEYS:
        if k == kind:
            return keys
    return frozenset()


def _sanitize_data(kind: str, raw: object) -> dict:
    if not isinstance(raw, dict):
        return {}
    allowed = _allowed_data_keys(kind)
    out: dict = {}
    for k, v in raw.items():
        if k not in allowed or v is None:
            continue
        if k == "from_route":
            out[k] = normalize_route(v)
        elif k in ("message", "desc"):
            out[k] = sanitize_text(v, 200)
        elif k == "stack":
            lines = [sanitize_text(line, 120) for line in str(v).splitlines()[:8] if line.strip()]
            out[k] = "\n".join(lines)[:800]
        elif k in CLIENT_SIGNED_INT_KEYS:
            if isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v):
                out[k] = max(-100000, min(100000, int(v)))
        elif k in CLIENT_UINT_KEYS:
            hi = 1e9 if k.endswith("bytes") else 3_600_000.0
            n = _num(v, hi=hi)
            if n is not None:
                out[k] = int(n)
        elif k in CLIENT_FLOAT_KEYS:
            hi = 1.0 if k.endswith("_ratio") else 3_600_000.0
            n = _num(v, hi=hi)
            if n is not None:
                out[k] = int(n) if isinstance(v, int) and n == int(n) else n
        elif k in CLIENT_BOOL_KEYS:
            if isinstance(v, bool):
                out[k] = v
        elif isinstance(v, str):
            out[k] = _safe_label(v, default="", limit=48)
    encoded = json.dumps(out, ensure_ascii=False, separators=(",", ":"))
    if len(encoded.encode()) > CLIENT_MAX_DATA_BYTES:
        if "stack" in out:
            out["stack"] = str(out["stack"])[:300]
        if "message" in out:
            out["message"] = str(out["message"])[:120]
    return out


def _bump_stat(stats, key: tuple, delta: int | float = 1):
    if key in stats or len(stats) < CLIENT_MAX_STAT_KEYS:
        stats[key] += delta


def sanitize_client_event(raw: object) -> tuple[str, str, str, str, str, str, int | None, float | None, dict] | None:
    """Validate and sanitize one client profiling event; returns None when invalid."""
    if not isinstance(raw, dict):
        return None
    kind = raw.get("kind")
    if kind not in CLIENT_KINDS:
        return None
    source = raw.get("source") if raw.get("source") in CLIENT_SOURCES else "web"
    platform = raw.get("platform") if raw.get("platform") in CLIENT_PLATFORMS else "web"
    app_ver = _safe_label(raw.get("app_ver"), default="unknown", limit=32)
    route = normalize_route(raw.get("route"))
    name = _safe_label(raw.get("name"), default=kind, limit=40)
    ok_raw = raw.get("ok")
    ok = (1 if ok_raw else 0) if isinstance(ok_raw, bool) else (ok_raw if ok_raw in (0, 1) else None)
    ms = _num(raw.get("ms"))
    data = _sanitize_data(kind, raw.get("data"))
    if kind == "api":
        # Always derive status_class/bucket from numeric status/ms when present; strictly allowlist otherwise
        if "status" in data:
            data["status_class"] = _status_class(data["status"])
        elif data.get("status_class") not in CLIENT_STATUS_CLASSES:
            data["status_class"] = "other"
        if ms is not None:
            data["bucket"] = _api_bucket(ms)
        elif data.get("bucket") not in CLIENT_API_BUCKETS:
            data["bucket"] = "unknown"
    elif kind == "avail":
        outcome = str(data.get("outcome") or name)
        if outcome not in CLIENT_AVAIL_OUTCOMES:
            outcome = "complete" if ok == 1 else "blank"
        data["outcome"] = outcome
        name = outcome
    elif kind == "load":
        trigger = str(data.get("trigger") or name)
        data["trigger"] = trigger if trigger in CLIENT_LOAD_TRIGGERS else "other"
    elif kind == "webview":
        ev = str(data.get("event") or name)
        data["event"] = ev if ev in CLIENT_WEBVIEW_EVENTS else "other"
        if "trigger" in data and data["trigger"] not in CLIENT_LOAD_TRIGGERS:
            data["trigger"] = "other"
    elif kind == "ws":
        ev = str(data.get("event") or name)
        data["event"] = ev if ev in CLIENT_WS_EVENTS else "other"
    elif kind == "error":
        if name not in CLIENT_ERROR_KINDS:
            name = "other"
    return kind, source, platform, app_ver, route, name, ok, ms, data


def ingest_client(events: list) -> int:
    """Validate, sanitize, persist (perf_client) and count a batch of client profiling events for the current tenant."""
    if not isinstance(events, list):
        return 0
    at = now()
    rows = []
    stats = T().client_perf_stats
    for raw in events[:CLIENT_MAX_BATCH]:
        item = sanitize_client_event(raw)
        if item is None:
            continue
        kind, source, platform, app_ver, route, name, ok, ms, data = item
        rows.append((at, kind, source, platform, app_ver, route, name, ok, ms,
                     json.dumps(data, ensure_ascii=False, separators=(",", ":")) if data else None))
        if kind == "load":
            trigger = data["trigger"]
            _bump_stat(stats, ("load", platform, route, trigger), 1)
        elif kind == "cache":
            for tier in CLIENT_CACHE_TIERS:
                n = data.get(tier)
                if isinstance(n, (int, float)) and n > 0:
                    _bump_stat(stats, ("cache", platform, tier), int(n))
        elif kind == "api":
            raw_cnt = data.get("count")
            cnt = max(1, min(int(raw_cnt), 1000)) if isinstance(raw_cnt, (int, float)) and not isinstance(raw_cnt, bool) and math.isfinite(raw_cnt) else 1
            _bump_stat(stats, ("api", platform, route, data["status_class"], data["bucket"]), cnt)
        elif kind == "longtask":
            raw_cnt = data.get("count")
            cnt = max(1, min(int(raw_cnt), 1000)) if isinstance(raw_cnt, (int, float)) and not isinstance(raw_cnt, bool) and math.isfinite(raw_cnt) else 1
            raw_tot = data.get("total_ms")
            total_ms = float(raw_tot) if isinstance(raw_tot, (int, float)) and not isinstance(raw_tot, bool) and math.isfinite(raw_tot) else float(ms or 0.0)
            _bump_stat(stats, ("longtask_n", platform, route), cnt)
            if total_ms > 0:
                _bump_stat(stats, ("longtask_ms", platform, route), total_ms)
        elif kind == "avail":
            _bump_stat(stats, ("avail", platform, route, data["outcome"]), 1)
        elif kind == "webview":
            # App WebView page_load counts under webview events only (never double-counted in load_samples_total)
            _bump_stat(stats, ("webview", platform, route, data["event"]), 1)
        elif kind == "ws":
            _bump_stat(stats, ("ws", platform, data["event"]), 1)
        elif kind == "error":
            raw_cnt = data.get("count")
            cnt = max(1, min(int(raw_cnt), 1000)) if isinstance(raw_cnt, (int, float)) and not isinstance(raw_cnt, bool) and math.isfinite(raw_cnt) else 1
            _bump_stat(stats, ("error", platform, route, name), cnt)
    if rows:
        with db.tx() as c:
            c.executemany("INSERT INTO perf_client VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", rows)
    return len(rows)


def _quantiles(xs: list[float]) -> dict:
    s = sorted(xs)
    n = len(s)
    return {"n": n, "p50": round(s[n // 2], 1), "p90": round(s[min(n - 1, int(n * 0.9))], 1)}


def client_summary(c: sqlite3.Connection, since: str, until: str | None = None,
                   kinds: tuple[str, ...] | None = None) -> dict:
    """Aggregated client profiling metrics in [since, until): load/API quantiles, cache hit rate, availability, errors."""
    where = ["at >= ?"]
    params: list[object] = [since]
    if until is not None:
        where.append("at < ?")
        params.append(until)
    if kinds:
        where.append(f"kind IN ({','.join('?' * len(kinds))})")
        params.extend(kinds)
    rows = c.execute(f"SELECT kind, platform, route, name, ok, ms, data FROM perf_client WHERE {' AND '.join(where)}", params).fetchall()
    load_vals: dict[tuple[str, str, str], list[float]] = {}
    api_vals: dict[tuple[str, str], list[float]] = {}
    avail: dict[tuple[str, str], dict[str, int]] = {}
    cache: dict[str, dict[str, int]] = {}
    errors: dict[tuple[str, str, str], int] = {}
    ws_counts: dict[tuple[str, str], int] = {}
    webview_counts: dict[tuple[str, str, str], int] = {}
    longtasks: dict[tuple[str, str], dict[str, float]] = {}

    for r in rows:
        kind, platform, route, name, ok, ms = r[0], r[1], r[2], r[3], r[4], r[5]
        data = json.loads(r[6]) if r[6] else {}
        if kind == "load":
            for stage, key in CLIENT_WEB_LOAD_STAGES:
                v = data.get(key)
                if isinstance(v, (int, float)) and not isinstance(v, bool) and v >= 0:
                    load_vals.setdefault((platform, route, stage), []).append(float(v))
        elif kind == "webview":
            ev = str(data.get("event") or name)
            webview_counts[(platform, route, ev)] = webview_counts.get((platform, route, ev), 0) + 1
            if ev == "page_load" and ok == 1:
                for stage, key in CLIENT_APP_LOAD_STAGES:
                    v = data.get(key)
                    if isinstance(v, (int, float)) and not isinstance(v, bool) and v >= 0:
                        load_vals.setdefault((platform, route, stage), []).append(float(v))
        elif kind == "api":
            if ms is not None:
                api_vals.setdefault((platform, route), []).append(float(ms))
        elif kind == "avail":
            outcome = str(data.get("outcome") or name)
            if outcome not in CLIENT_AVAIL_OUTCOMES:
                outcome = "complete" if ok == 1 else "blank"
            d = avail.setdefault((platform, route), {})
            d[outcome] = d.get(outcome, 0) + 1
        elif kind == "cache":
            d = cache.setdefault(platform, dict.fromkeys(CLIENT_CACHE_TIERS, 0))
            for tier in CLIENT_CACHE_TIERS:
                v = data.get(tier)
                if isinstance(v, (int, float)) and v > 0:
                    d[tier] += int(v)
        elif kind == "error":
            raw_cnt = data.get("count")
            cnt = int(raw_cnt) if isinstance(raw_cnt, (int, float)) and not isinstance(raw_cnt, bool) and math.isfinite(raw_cnt) and raw_cnt > 0 else 1
            errors[(platform, route, name)] = errors.get((platform, route, name), 0) + cnt
        elif kind == "ws":
            ev = str(data.get("event") or name)
            ws_counts[(platform, ev)] = ws_counts.get((platform, ev), 0) + 1
        elif kind == "longtask":
            d = longtasks.setdefault((platform, route), {"count": 0, "total_ms": 0.0, "max_ms": 0.0})
            raw_cnt = data.get("count")
            d["count"] += int(raw_cnt) if isinstance(raw_cnt, (int, float)) and not isinstance(raw_cnt, bool) and math.isfinite(raw_cnt) and raw_cnt > 0 else 1
            raw_tot = data.get("total_ms")
            tot = float(raw_tot) if isinstance(raw_tot, (int, float)) and not isinstance(raw_tot, bool) and math.isfinite(raw_tot) else float(ms or 0.0)
            raw_max = data.get("max_ms")
            mx = float(raw_max) if isinstance(raw_max, (int, float)) and not isinstance(raw_max, bool) and math.isfinite(raw_max) else float(ms or 0.0)
            d["total_ms"] = round(d["total_ms"] + tot, 1)
            d["max_ms"] = max(d["max_ms"], mx)

    avail_out = []
    for (platform, route), counts in sorted(avail.items()):
        total = sum(counts.values())
        complete = counts.get("complete", 0)
        avail_out.append({
            "platform": platform, "route": route, "total": total, "counts": counts,
            "complete_rate": round(complete / total, 4) if total else None,
            "abnormal_rate": round((total - complete) / total, 4) if total else None,
        })
    cache_out = []
    for platform, counts in sorted(cache.items()):
        known = counts["strong"] + counts["revalidated"] + counts["miss"]
        cache_out.append({
            "platform": platform, **counts,
            "hit_rate": round((counts["strong"] + counts["revalidated"]) / known, 4) if known else None,
            "strong_rate": round(counts["strong"] / known, 4) if known else None,
        })
    return {
        "load_quantiles": [{"platform": p, "route": rt, "stage": st, **_quantiles(vs)}
                           for (p, rt, st), vs in sorted(load_vals.items())],
        "api_quantiles": [{"platform": p, "route": rt, **_quantiles(vs)}
                          for (p, rt), vs in sorted(api_vals.items())],
        "avail": avail_out,
        "cache": cache_out,
        "longtasks": [{"platform": p, "route": rt, **d} for (p, rt), d in sorted(longtasks.items())],
        "ws": [{"platform": p, "event": ev, "count": n} for (p, ev), n in sorted(ws_counts.items())],
        "webview": [{"platform": p, "route": rt, "event": ev, "count": n}
                    for (p, rt, ev), n in sorted(webview_counts.items())],
        "errors": [{"platform": p, "route": rt, "kind": k, "count": n}
                   for (p, rt, k), n in sorted(errors.items(), key=lambda x: (-x[1], x[0]))],
    }


def client_day(c: sqlite3.Connection, d: str, kind: str | None = None, limit: int = 500) -> dict:
    """One day's (YYYY-MM-DD) client profiling summary and sanitized event rows (newest up to limit)."""
    hi = (dt.date.fromisoformat(d) + dt.timedelta(days=1)).isoformat()
    cap = max(1, min(int(limit), 2000))
    if kind:
        rows = c.execute(
            "SELECT * FROM perf_client WHERE at >= ? AND at < ? AND kind = ? ORDER BY at DESC LIMIT ?",
            (d, hi, kind, cap),
        ).fetchall()
    else:
        rows = c.execute(
            "SELECT * FROM perf_client WHERE at >= ? AND at < ? ORDER BY at DESC LIMIT ?",
            (d, hi, cap),
        ).fetchall()
    events = []
    for r in reversed(rows):
        item = dict(r)
        item["data"] = item["data"] and json.loads(item["data"])
        events.append(item)
    return {"day": d, "summary": client_summary(c, d, hi), "events": events}


LINE = re.compile(r"(\d{4}-\d\d-\d\d) (\d\d:\d\d:\d\d),(\d{3}) .*?event loop held up (\d+) ms(?: \(\+(\d+) more since the last line\))?: (.*)")


def import_stalls(lines) -> int:
    """monitor.watch's log lines (a server.log, journalctl's output) as perf_stalls rows of the current store; one
    already there is skipped: imported before, or written by the server beside its line (the same ms and frames within
    a second). Returns the rows added."""
    rows = [(f"{m[1]}T{m[2]}.{m[3]}", int(m[4]), m[6].rstrip(), int(m[5] or 0)) for line in lines if (m := LINE.search(line))]
    near = lambda at, s: (dt.datetime.fromisoformat(at) + dt.timedelta(seconds=s)).isoformat(timespec="milliseconds")
    with db.tx() as c:
        before = c.total_changes
        c.executemany(STALL.replace("VALUES (?, ?, ?, ?)", "SELECT ?, ?, ?, ? WHERE NOT EXISTS (SELECT 1 FROM perf_stalls "
                                    "WHERE ms = ? AND frames = ? AND at BETWEEN ? AND ?)"),
                      [(*r, r[1], r[2], near(r[0], -1), near(r[0], 1)) for r in rows])
        return c.total_changes - before


if __name__ == "__main__":
    match sys.argv[1:]:
        case ["export", store, d]:
            print(json.dumps(day(db.read_only(store), d), ensure_ascii=False))
        case ["import-stalls", store, log]:
            db.open_db(Path(store))
            with open(log, errors="replace") as f:
                print(f"{import_stalls(f)} rows added to perf_stalls")
        case _:
            raise SystemExit(__doc__)
