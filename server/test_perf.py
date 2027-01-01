"""perf.py keeps what the server spends: each HTTP request in its minute's row per route (a slow one in its own row
too), the pipelines' pieces, a day of it read back by GET /api/perf and `python -m alldayrec.perf export`, and the stall
lines of an old log imported once. (The stall rows and the minute's sample: test_metrics.py.)"""
import datetime as dt
import json
import subprocess
import sys
import time

from starlette.testclient import TestClient

from alldayrec import core
from alldayrec import db
from alldayrec import monitor
from alldayrec import perf
from alldayrec import routes_api
from alldayrec import server
from alldayrec import tenant
from alldayrec.tenant import T


def test_requests(tmp_path, monkeypatch):
    t = db.open_db(tmp_path / "live.db")  # one tenant without a token: no auth
    monkeypatch.setattr(core, "TENANTS", [t])
    monkeypatch.setattr(perf, "SLOW_MS", 300)  # far from what a fast route takes on a slow runner
    monkeypatch.setattr(routes_api, "status", lambda: (time.sleep(0.35), {"x": 1})[1])
    c = TestClient(server.app)  # no `with`: the lifespan does not start
    for _ in range(3):
        assert c.get("/api/lang").status_code == 200
    assert c.get("/api/status").json() == {"x": 1}
    assert c.get("/api/conversation/c20261024120000").status_code == 404
    assert c.get("/api/health").status_code == 200
    rows = lambda: [dict(r) for r in db.conn().execute("SELECT * FROM perf_requests ORDER BY rowid")]
    (slow,) = rows()
    assert (slow["method"], slow["route"], slow["status"], slow["n"], slow["bytes"]) == ("GET", "/api/status", 200, None, len('{"x":1}'))
    assert slow["ms"] >= perf.SLOW_MS, slow

    perf.flush()
    assert T().requests == {}
    got = {(r["method"], r["route"], r["status"]): r for r in rows()[1:]}
    assert set(got) == {("GET", "/api/lang", 200), ("GET", "/api/status", 200), ("GET", "/api/conversation/{conv_id}", 404)}, \
        "by the route's template, never the path; no /api/health"
    lang = got[("GET", "/api/lang", 200)]
    assert lang["n"] == 3 and lang["p50"] <= lang["p95"] <= lang["ms"] < perf.SLOW_MS and lang["bytes"] == 3 * len('{"lang":"zh"}'), lang
    assert got[("GET", "/api/status", 200)]["n"] == 1


def test_pieces_and_read_out(tmp_path, monkeypatch):
    t = db.open_db(tmp_path / "live.db")
    monkeypatch.setattr(core, "TENANTS", [t])
    acc = {}
    with perf.timed(acc, "vad_ms"):
        time.sleep(0.01)
    perf.add(acc, fed_s=20.0, decode_ms=30.0)
    perf.piece("LR-P3-TEST", "final", 15.0, 2, acc)
    assert acc == {}, "emptied for the layer's next piece"
    old = (dt.date.today() - dt.timedelta(days=perf.KEEP_DAYS + 1)).isoformat()
    db.conn().execute("INSERT INTO perf_pieces (at, device, layer) VALUES (?, 'LR-P3-TEST', 'final')", (old + "T12:00:00.000",))
    # A previous lifespan test may have recorded beats in its own tenant's minute.
    monkeypatch.setattr(perf, "_minute", {"lag": [], "busy": dict.fromkeys(perf.POOLS, 0),
                                        "waiting": dict.fromkeys(perf.POOLS, 0)})
    monkeypatch.setitem(perf._last, "pruned", "")
    perf.sample(0, 0)  # the minute: its row, and once a day the rows of KEEP_DAYS ago dropped

    c = TestClient(server.app)
    assert c.get("/api/perf", params={"day": "24.10."}).status_code == 400
    got = c.get("/api/perf", params={"day": dt.date.today().isoformat()}).json()
    assert set(got) == {"stalls", "samples", "requests", "pieces", "client"}
    (p,) = got["pieces"]
    assert (p["device"], p["layer"], p["piece_s"], p["sentences"], p["fed_s"], p["decode_ms"], p["asr_ms"]) == ("LR-P3-TEST", "final", 15.0, 2, 20.0, 30.0, None)
    assert 10 <= p["vad_ms"] < 100
    (s,) = got["samples"]
    assert s["cpu_s"] > 0 and s["threads"] is None, "no beats: no lag, no pools"
    assert c.get("/api/perf", params={"day": old}).json()["pieces"] == [], f"older than {perf.KEEP_DAYS} days: dropped"


LOG = """2026-10-24 22:22:33,315 live WARNING event loop held up 348 ms: server.py:203 <module> > socket.py:232 __init__
2026-10-24 22:22:34,379 live WARNING [main] event loop held up 217 ms (+2 more since the last line): device_pipeline.py:72 feed > infer.py:150 detect_chunk
Oct 24 22:23:01 box python[1]: 2026-10-24 22:23:01,002 live WARNING event loop held up 120 ms: selectors.py:566 select
2026-10-24 22:23:02,000 live INFO final LR-P3-TEST: {'ms': 3000}
2026-10-25 00:00:01,000 live WARNING event loop held up 101 ms: audio.py:1 f
"""


def test_import_and_export(tmp_path):
    db.open_db(tmp_path / "live.db")
    db.conn().execute(perf.STALL, ("2026-10-24T22:22:34.380", 217, "device_pipeline.py:72 feed > infer.py:150 detect_chunk", 2))  # the server's row of a line
    (tmp_path / "server.log").write_text(LOG)
    run = lambda *a: subprocess.run([sys.executable, "-m", "alldayrec.perf", *map(str, a)], capture_output=True, text=True, check=True).stdout
    assert run("import-stalls", tmp_path / "live.db", tmp_path / "server.log") == "3 rows added to perf_stalls\n"
    assert run("import-stalls", tmp_path / "live.db", tmp_path / "server.log") == "0 rows added to perf_stalls\n", "once"
    out = json.loads(run("export", tmp_path / "live.db", "2026-10-24"))
    assert {k: len(v) for k, v in out.items()} == {"stalls": 3, "samples": 0, "requests": 0, "pieces": 0, "client": 0}
    assert [(r["at"], r["ms"], r["suppressed"]) for r in out["stalls"]] == [
        ("2026-10-24T22:22:33.315", 348, 0), ("2026-10-24T22:22:34.380", 217, 2), ("2026-10-24T22:23:01.002", 120, 0)]
    assert out["stalls"][1]["frames"] == "device_pipeline.py:72 feed > infer.py:150 detect_chunk"


def test_client_perf_gate_and_auth(tmp_path, monkeypatch):
    """client_perf defaults to off: POST /api/perf/client is rejected with 403 and stores nothing; unauthenticated gets 401."""
    ta = tenant.Tenant("a", "tok-a", tmp_path / "a", tmp_path / "a/rec")
    tb = tenant.Tenant("b", "tok-b", tmp_path / "b", tmp_path / "b/rec", client_perf=True)
    for t in (ta, tb):
        tenant.call(t, db.init)
    monkeypatch.setattr(core, "TENANTS", [ta, tb])
    c = TestClient(server.app)
    payload = {"events": [{"kind": "avail", "source": "web", "platform": "ios", "app_ver": "1.7.0", "route": "/", "name": "complete", "ok": 1, "ms": 200}]}

    assert c.post("/api/perf/client", json=payload).status_code == 401
    assert c.get("/api/client-config", headers={"Authorization": "Bearer tok-a"}).json()["client_perf"] is False
    assert c.get("/api/client-config", headers={"Authorization": "Bearer tok-b"}).json()["client_perf"] is True
    assert "client_perf" not in c.get("/api/status", headers={"Authorization": "Bearer tok-a"}).json()
    assert c.get("/api/status", headers={"Authorization": "Bearer tok-b"}).json()["client_perf"] is True

    # Off tenant rejected with 403 and zero rows persisted
    assert c.post("/api/perf/client", headers={"Authorization": "Bearer tok-a"}, json=payload).status_code == 403
    assert tenant.call(ta, lambda: db.conn().execute("SELECT count(*) FROM perf_client").fetchone()[0]) == 0
    assert "lr_client_" not in tenant.call(ta, monitor.metrics)

    # Enabled tenant accepts both JSON and text/plain (sendBeacon), isolated from tenant a
    r = c.post("/api/perf/client", headers={"Authorization": "Bearer tok-b", "Content-Type": "text/plain"}, content=json.dumps(payload))
    assert r.status_code == 200 and r.json() == {"accepted": 1}
    assert tenant.call(ta, lambda: db.conn().execute("SELECT count(*) FROM perf_client").fetchone()[0]) == 0
    assert tenant.call(tb, lambda: db.conn().execute("SELECT count(*) FROM perf_client").fetchone()[0]) == 1


def test_client_perf_sanitize_aggregate_and_metrics(tmp_path, monkeypatch):
    """Sanitizes routes, URLs, tokens, emails, IPs and stacks; aggregates load/cache/api/avail/ws/webview/error; exports lr_client_*."""
    t = db.open_db(tmp_path / "live.db")
    t.id = "main"
    t.client_perf = True
    monkeypatch.setattr(core, "TENANTS", [t])
    c = TestClient(server.app)
    today = dt.date.today().isoformat()

    tok_q = "syn" + "123456789012345678901234"
    tok_m = "SynthVal" + "9" * 20
    mail = "alice" + "@example.test"
    ip = ".".join(["10", "20", "30", "40"])
    home_path = "/" + "Users/alice"

    events = [
        {"kind": "load", "source": "web", "platform": "ios", "app_ver": "1.7.2+90", "route": f"/c/c20261227120000?tok" + f"en={tok_q}",
         "name": "cold_start", "ok": 1, "ms": 820,
         "data": {"trigger": "cold_start", "ttfb_ms": 110, "fcp_ms": 280, "lcp_ms": 540, "dcl_ms": 340, "load_ms": 620,
                  "skeleton_ms": 480, "data_ready_ms": 790, "click_to_start_ms": 45, "click_to_finish_ms": 665, "click_to_ready_ms": 835,
                  "ignored_extra": "must-be-dropped"}},
        {"kind": "cache", "source": "web", "platform": "ios", "app_ver": "1.7.2+90", "route": "/", "name": "assets", "ok": 1,
         "data": {"total": 10, "strong": 7, "revalidated": 2, "miss": 1, "unknown": 0, "transfer_bytes": 12400}},
        {"kind": "api", "source": "web", "platform": "ios", "app_ver": "1.7.2+90",
         "route": "/api/person/Alice%20Smith/profile?k=abc", "name": "api_ok", "ok": 1, "ms": 240,
         "data": {"method": "GET", "status": 200}},
        {"kind": "api", "source": "web", "platform": "ios", "app_ver": "1.7.2+90",
         "route": "/api/conversations?q=private+transcript", "name": "http_5xx", "ok": 0, "ms": 1520,
         "data": {"method": "GET", "status": 502}},
        {"kind": "longtask", "source": "web", "platform": "ios", "app_ver": "1.7.2+90", "route": "/", "name": "longtask",
         "ms": 180, "data": {"count": 2, "total_ms": 240, "max_ms": 180}},
        {"kind": "avail", "source": "web", "platform": "ios", "app_ver": "1.7.2+90", "route": "/", "name": "complete", "ok": 1, "ms": 790,
         "data": {"outcome": "complete", "trigger": "cold_start"}},
        {"kind": "avail", "source": "app", "platform": "ios", "app_ver": "1.7.2+90", "route": "/live", "name": "timeout", "ok": 0, "ms": 12000,
         "data": {"outcome": "timeout", "trigger": "tab_switch"}},
        {"kind": "webview", "source": "app", "platform": "ios", "app_ver": "1.7.2+90", "route": "/speakers", "name": "process_terminated", "ok": 0,
         "data": {"event": "process_terminated", "tab": 2, "in_foreground": True}},
        {"kind": "ws", "source": "web", "platform": "ios", "app_ver": "1.7.2+90", "route": "/live", "name": "stale_drop", "ok": 0, "ms": 15000,
         "data": {"event": "stale_drop", "uptime_ms": 42000}},
        {"kind": "error", "source": "web", "platform": "ios", "app_ver": "1.7.2+90", "route": "/p/Bob?k=xyz", "name": "onerror", "ok": 0,
         "data": {"error_type": "TypeError",
                  "message": f"Failed at https://private.example.test/p/Bob?tok" + f"en={tok_m} for {mail} {ip}",
                  "stack": f"at foo (https://private.example.test/assets/app.js?k=abc:10:2)\nat {home_path}/code/x.ts:5:1",
                  "ua_family": "ios-webview", "fingerprint": "fp01"}},
    ]

    r = c.post("/api/perf/client", json={"events": events})
    assert r.status_code == 200 and r.json() == {"accepted": len(events)}

    got = c.get("/api/perf/client", params={"day": today}).json()
    assert got["day"] == today and len(got["events"]) == len(events)
    raw_dump = json.dumps(got, ensure_ascii=False)
    for forbidden in (tok_q, tok_m, "Alice", "Bob", mail, ip, "private.example.test", home_path, "ignored_extra", "private+transcript"):
        assert forbidden not in raw_dump, f"privacy leak: {forbidden}"

    routes = {e["kind"]: e["route"] for e in got["events"]}
    assert routes["load"] == "/c/:id"
    assert routes["error"] == "/p/:name"
    api_routes = {e["route"] for e in got["events"] if e["kind"] == "api"}
    assert api_routes == {"/api/person/:name/profile", "/api/conversations"}

    summary = got["summary"]
    assert summary["cache"] == [{"platform": "ios", "strong": 7, "revalidated": 2, "miss": 1, "unknown": 0, "hit_rate": 0.9, "strong_rate": 0.7}]
    assert {a["route"]: a["complete_rate"] for a in summary["avail"]} == {"/": 1.0, "/live": 0.0}
    assert any(q["stage"] == "data_ready" and q["p50"] == 790.0 for q in summary["load_quantiles"])
    assert summary["errors"] == [{"platform": "ios", "route": "/p/:name", "kind": "onerror", "count": 1}]

    # Prometheus metrics exported for VictoriaMetrics / Grafana
    prom = monitor.metrics()
    for needle in (
        'lr_client_load_samples_total{instance="main",platform="ios",route="/c/:id",trigger="cold_start"} 1.0',
        'lr_client_load_seconds{instance="main",platform="ios",route="/c/:id",stage="data_ready",quantile="0.5"} 0.79',
        'lr_client_cache_resources_total{instance="main",platform="ios",tier="strong"} 7.0',
        'lr_client_cache_resources_total{instance="main",platform="ios",tier="revalidated"} 2.0',
        'lr_client_api_requests_total{instance="main",platform="ios",route="/api/conversations",status_class="5xx",bucket="le_3000ms"} 1.0',
        'lr_client_longtasks_total{instance="main",platform="ios",route="/"} 2.0',
        'lr_client_page_avail_total{instance="main",platform="ios",route="/",outcome="complete"} 1.0',
        'lr_client_page_avail_total{instance="main",platform="ios",route="/live",outcome="timeout"} 1.0',
        'lr_client_webview_events_total{instance="main",platform="ios",route="/speakers",event="process_terminated"} 1.0',
        'lr_client_ws_events_total{instance="main",platform="ios",event="stale_drop"} 1.0',
        'lr_client_errors_total{instance="main",platform="ios",route="/p/:name",kind="onerror"} 1.0',
    ):
        assert needle in prom, f"missing metric: {needle}\n{prom}"

    # Retention pruning covers perf_client too
    old = (dt.date.today() - dt.timedelta(days=perf.KEEP_DAYS + 1)).isoformat()
    db.conn().execute("INSERT INTO perf_client VALUES (?, 'avail', 'web', 'ios', '1.0', '/', 'complete', 1, 100, NULL)", (old + "T12:00:00.000",))
    perf.prune()
    assert c.get("/api/perf/client", params={"day": old}).json()["events"] == []


def test_client_perf_strict_route_cardinality_scrub_and_dedup(tmp_path, monkeypatch):
    """P0-1/P0-3/P1-2/P2-1/P2-2 regressions: strict route allowlist, colon query scrub, CJK/path scrub, label allowlist,
    no double-counting between web load and app webview page_load, hot-disable metrics, Content-Length & CSRF checks."""
    t = db.open_db(tmp_path / "live.db")
    t.id = "main"
    t.token = "t-main"
    t.client_perf = True
    monkeypatch.setattr(core, "TENANTS", [t])
    c = TestClient(server.app)
    hdr = {"Authorization": "Bearer t-main"}

    # P0-1: unknown /api/* dynamic subpaths must collapse to /api/other, never pass through names/IDs
    for bad_route in (
        "/api/aliases/张三",
        "/api/names/李四",
        "/api/voiceprint/王五",
        "/api/device-gain/LR-P3-116C",
        "/api/audio/c20261227120000",
        "/api/stars/c20261227120000",
        "/api/person/Alice/alias/李四",
        "/api/status/arbitrary-injected-label",
    ):
        assert perf.normalize_route(bad_route) == "/api/other", bad_route
    assert perf.normalize_route("/api/person/Alice/profile") == "/api/person/:name/profile"
    assert perf.normalize_route("/api/todos/due") == "/api/todos/due"
    assert perf.normalize_route("/api/todos/t1/mark") == "/api/todos/:id/mark"

    # P0-3: colon inside query (?at=12:00&q=张三&k=shorttok) must not truncate scrubbing; CJK & mobile/root/Win paths scrubbed
    root_path = "/" + "root/work/secret.py"
    ios_path = "/" + "var/mobile/Containers/Data/app.log"
    and_path = "/" + "data/user/0/pkg/files/a.db"
    win_path = "C:\\" + "Users\\alice\\doc.txt"
    msg = (
        f"Err https://ex.test/p/Bob?at=12:00&q=张三&k=shorttok&cookie=sess123 "
        f"/api/aliases/张三 {root_path} {ios_path} {and_path} {win_path} 说了一句话"
    )
    cleaned = perf.sanitize_text(msg, 200)
    for leaked in ("12:00", "张三", "shorttok", "sess123", "Bob", root_path, ios_path, and_path, win_path, "说了一句话"):
        assert leaked not in cleaned, f"leaked {leaked} in {cleaned}"
    stk = perf.sanitize_text("at fn (https://ex.test/assets/a.js?at=12:00&k=abc:42:7)", 200)
    assert ":42:7" in stk and "12:00" not in stk and "abc" not in stk, stk

    # P0-1 label allowlists + P1-2 single-source counting (web load + app webview page_load)
    events = [
        {"kind": "api", "source": "web", "platform": "ios", "app_ver": "1.7", "route": "/api/aliases/张三",
         "name": "api_ok", "ok": 1, "ms": 250,
         "data": {"method": "GET", "status": 200, "status_class": "evil_class", "bucket": "evil_bucket"}},
        {"kind": "load", "source": "web", "platform": "ios", "app_ver": "1.7", "route": "/",
         "name": "cold_start", "ok": 1, "ms": 600,
         "data": {"trigger": "evil_trigger", "fcp_ms": 200, "data_ready_ms": 600, "click_to_ready_ms": 9999}},
        {"kind": "webview", "source": "app", "platform": "ios", "app_ver": "1.7", "route": "/",
         "name": "page_load", "ok": 1, "ms": 650,
         "data": {"event": "page_load", "trigger": "cold_start", "click_to_start_ms": 40, "click_to_finish_ms": 420, "click_to_ready_ms": 650}},
        {"kind": "error", "source": "web", "platform": "ios", "app_ver": "1.7", "route": "/",
         "name": "arbitrary_unlisted_err_kind", "ok": 0, "data": {"message": "boom"}},
    ]
    assert c.post("/api/perf/client", headers=hdr, json={"events": events}).status_code == 200
    prom = monitor.metrics()
    for bad_label in ("张三", "evil_class", "evil_bucket", "evil_trigger", "arbitrary_unlisted_err_kind"):
        assert bad_label not in prom, f"unbounded label {bad_label} in prom:\n{prom}"
    assert 'lr_client_api_requests_total{instance="main",platform="ios",route="/api/other",status_class="2xx",bucket="le_300ms"} 1.0' in prom
    # Single authoritative count: load_samples_total == 1 (Web only), webview page_load under webview_events_total == 1
    assert 'lr_client_load_samples_total{instance="main",platform="ios",route="/",trigger="other"} 1.0' in prom
    assert 'lr_client_webview_events_total{instance="main",platform="ios",route="/",event="page_load"} 1.0' in prom
    assert 'lr_client_load_seconds{instance="main",platform="ios",route="/",stage="click_to_ready",quantile="0.5"} 0.65' in prom
    assert 'lr_client_errors_total{instance="main",platform="ios",route="/",kind="other"} 1.0' in prom

    # P2-1: hot-disabling client_perf immediately stops emitting lr_client_* metrics
    t.client_perf = False
    assert "lr_client_" not in monitor.metrics()
    t.client_perf = True

    # P2-2: Content-Length pre-check (413) and cross-site cookie CSRF guard (403)
    assert c.post("/api/perf/client", headers={**hdr, "Content-Length": str(100_000)}, content=b"{}").status_code == 413
    assert c.post(
        "/api/perf/client",
        headers={"Cookie": "token=t-main", "Sec-Fetch-Site": "cross-site", "Content-Type": "text/plain"},
        content=b'{"events":[]}',
    ).status_code == 403
    assert c.post(
        "/api/perf/client",
        headers={"Cookie": "token=t-main", "Origin": "https://evil.test", "Host": "good.test", "Content-Type": "text/plain"},
        content=b'{"events":[]}',
    ).status_code == 403


def test_client_perf_quoted_kv_scrub_and_malformed_numbers(tmp_path, monkeypatch):
    """R2 P1-1 & P2-1 regressions: quoted short sensitive KV/JSON values scrubbed; non-numeric/NaN/Infinity never 500."""
    t = db.open_db(tmp_path / "live.db")
    t.id = "main"
    t.client_perf = True
    monkeypatch.setattr(core, "TENANTS", [t])
    c = TestClient(server.app)

    # P1-1: quoted short KV & JSON values scrubbed while normal non-sensitive text stays intact
    tok_key = "tok" + "en"
    sample = f'{tok_key}="myshorttok" {{"{tok_key}": "myshorttok", "cookie": "sess123", "k": "abc"}} auth: "secretval" TypeError: Cannot read ok'
    cleaned = perf.sanitize_text(sample, 200)
    for bad in ("myshorttok", "sess123", "abc", "secretval"):
        assert bad not in cleaned, f"leaked {bad} in {cleaned}"
    assert "TypeError: Cannot read ok" in cleaned, cleaned

    # P2-1: string/bool/NaN/Infinity in numeric fields never cause 500 on ingest or summary
    bad_http = {
        "events": [
            {"kind": "api", "source": "web", "platform": "ios", "app_ver": "1.7", "route": "/api/status",
             "name": "api_ok", "ok": 1, "ms": "not-a-num",
             "data": {"method": "GET", "status": "not-a-code", "count": "abc", "p50_ms": "bad"}},
            {"kind": "longtask", "source": "web", "platform": "ios", "app_ver": "1.7", "route": "/",
             "name": "longtask", "ms": 80, "data": {"count": "abc", "total_ms": "nope", "max_ms": True}},
            {"kind": "load", "source": "web", "platform": "ios", "app_ver": "1.7", "route": "/",
             "name": "cold_start", "ok": 1, "ms": 200, "data": {"fcp_ms": "nan", "ttfb_ms": True, "transfer_bytes": "big"}},
            {"kind": "error", "source": "web", "platform": "ios", "app_ver": "1.7", "route": "/",
             "name": "onerror", "ok": 0, "data": {"count": "many", "line": "ten", "message": "ok"}},
        ]
    }
    r = c.post("/api/perf/client", json=bad_http)
    assert r.status_code == 200 and r.json() == {"accepted": 4}
    # Direct NaN / Infinity values via ingest_client must also be dropped without raising
    accepted = perf.ingest_client([
        {"kind": "webview", "source": "app", "platform": "ios", "app_ver": "1.7", "route": "/",
         "name": "resource_error", "ok": 0, "ms": float("nan"),
         "data": {"event": "resource_error", "code": float("nan"), "tab": float("inf"), "elapsed_ms": float("inf")}},
        {"kind": "longtask", "source": "web", "platform": "ios", "app_ver": "1.7", "route": "/",
         "name": "longtask", "ms": float("inf"), "data": {"count": float("nan"), "total_ms": float("inf")}},
    ])
    assert accepted == 2
    today = dt.date.today().isoformat()
    got = c.get("/api/perf/client", params={"day": today}).json()
    assert len(got["events"]) == 6
    assert "lr_client_" in monitor.metrics()


def test_certificate_route():
    path = "/api/recorder-ownership/certificate"
    assert perf.normalize_route(path + "?ignored") == path
