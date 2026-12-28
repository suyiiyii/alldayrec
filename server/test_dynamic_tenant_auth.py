"""Runtime dynamic tenant registration/unregistration and pluggable AuthProvider hooks."""
from collections.abc import Mapping
import datetime as dt
import subprocess
import threading
from pathlib import Path
from typing import Any

import anyio
from fastapi import APIRouter, Request
from fastapi.responses import JSONResponse, Response
import httpx2
import pytest
from starlette.requests import HTTPConnection
from starlette.testclient import TestClient

from alldayrec import auth
from alldayrec import core
from alldayrec import db
from alldayrec import mcp_links
from alldayrec import monitor
from alldayrec import perf
from alldayrec import server
from alldayrec import tenant

OGG = subprocess.run(
    ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=f=440:d=1:r=16000", "-c:a", "libopus", "-f", "ogg", "pipe:1"],
    capture_output=True,
    check=True,
).stdout


def _cfg(root: Path, tid: str, token: str | None = None) -> dict[str, Any]:
    cfg: dict[str, Any] = {
        "id": tid,
        "data": str(root / tid / "data"),
        "recordings": str(root / tid / "recordings"),
    }
    if token is not None:
        cfg["token"] = token
    return cfg


def _stub_loops(monkeypatch, ticks: dict[str, int]):
    async def tick_loop():
        while True:
            tid = tenant.T().id
            ticks[tid] = ticks.get(tid, 0) + 1
            await anyio.sleep(0.01)

    async def idle_loop():
        await anyio.sleep_forever()

    monkeypatch.setattr(server, "pipelines", tick_loop)
    for name in ("status_loop", "summary_worker", "voices_loop", "late_processor", "recap_loop", "metrics_loop", "balance_loop", "loop_stalls"):
        monkeypatch.setattr(server, name, idle_loop)
    monkeypatch.setattr(server.search_index, "backfill_loop", idle_loop)


def test_dynamic_register_and_unregister_without_restart(tmp_path, monkeypatch):
    """Hot-mount and hot-unmount tenants while lifespan is active without restarting the server."""
    ticks: dict[str, int] = {}
    _stub_loops(monkeypatch, ticks)
    a = tenant.Tenant("alpha", "tok-alpha", tmp_path / "alpha/data", tmp_path / "alpha/rec")
    a.data.mkdir(parents=True)
    tenant.call(a, db.init)
    monkeypatch.setattr(core, "TENANTS", [a])

    async def run():
        async with server.lifespan(server.app):
            async with httpx2.AsyncClient(transport=httpx2.ASGITransport(app=server.app), base_url="http://live.test") as client:
                assert (await client.get("/api/status", headers={"Authorization": "Bearer tok-alpha"})).status_code == 200
                assert (await client.get("/api/status", headers={"Authorization": "Bearer tok-beta"})).status_code == 401

                b = await server.register_tenant(_cfg(tmp_path, "beta", "tok-beta"))
                assert b.id == "beta"
                assert b.db.is_file()
                assert b.scope is not None and b.tg is not None
                await anyio.sleep(0.08)
                assert ticks.get("alpha", 0) > 1 and ticks.get("beta", 0) > 1

                # New tenant immediately serves requests with full isolation from alpha
                assert (await client.put("/api/lang", headers={"Authorization": "Bearer tok-beta"}, json={"lang": "en"})).status_code == 200
                assert (await client.get("/api/lang", headers={"Authorization": "Bearer tok-beta"})).json()["lang"] == "en"
                assert (await client.get("/api/lang", headers={"Authorization": "Bearer tok-alpha"})).json()["lang"] == "zh"

                # Hot-unmount beta: tasks stop, requests immediately 401, alpha unaffected
                removed = await server.unregister_tenant("beta")
                assert removed is b
                assert b.stopped is not None and b.stopped.is_set()
                assert b.scope is None and b.tg is None
                assert tenant.by_id(core.TENANTS, "beta") is None
                assert await server.unregister_tenant("beta") is None  # idempotent

                frozen_beta = ticks["beta"]
                alpha_before = ticks["alpha"]
                await anyio.sleep(0.08)
                assert ticks["beta"] == frozen_beta
                assert ticks["alpha"] > alpha_before

                assert (await client.get("/api/status", headers={"Authorization": "Bearer tok-beta"})).status_code == 401
                assert (await client.get("/api/status", headers={"Authorization": "Bearer tok-alpha"})).status_code == 200

                # Re-registering the same tenant id after unmount works cleanly
                b2 = await server.register_tenant(_cfg(tmp_path, "beta", "tok-beta-2"))
                assert b2 is not b
                assert (await client.get("/api/status", headers={"Authorization": "Bearer tok-beta-2"})).status_code == 200
                assert (await client.get("/api/status", headers={"Authorization": "Bearer tok-beta"})).status_code == 401

    anyio.run(run)


def test_unregister_closes_active_websocket(tmp_path, monkeypatch):
    """Unregistering a live tenant immediately terminates its active WebSocket clients with code 4401."""
    ticks: dict[str, int] = {}
    _stub_loops(monkeypatch, ticks)
    monkeypatch.setattr(core, "TENANTS", [])

    with TestClient(server.app) as client:
        server.register_tenant_sync(_cfg(tmp_path, "ws-user", "tok-ws"))
        with client.websocket_connect("/ws", headers={"Authorization": "Bearer tok-ws"}) as ws:
            ws.send_json({"type": "ping"})
            removed = server.unregister_tenant_sync("ws-user")
            assert removed is not None
            msg = ws.receive()
            assert msg["type"] == "websocket.close" and msg["code"] == 4401

        assert client.get("/api/status", headers={"Authorization": "Bearer tok-ws"}).status_code == 401


def test_dynamic_tenant_thread_and_coroutine_safety(tmp_path, monkeypatch):
    """Concurrent coroutine and cross-thread registrations/unregistrations stay consistent and reject conflicts."""
    ticks: dict[str, int] = {}
    _stub_loops(monkeypatch, ticks)
    monkeypatch.setattr(core, "TENANTS", [])

    async def run():
        async with server.lifespan(server.app):
            # Concurrent coroutine registrations for distinct tenants
            async def reg(i: int):
                await server.register_tenant(_cfg(tmp_path, f"coro-{i}"))

            async with anyio.create_task_group() as tg:
                for i in range(6):
                    tg.start_soon(reg, i)

            assert {t.id for t in tenant.snapshot(core.TENANTS)} == {f"coro-{i}" for i in range(6)}
            # Auto-generated tokens are non-empty and distinct
            tokens = [t.token for t in tenant.snapshot(core.TENANTS)]
            assert all(tokens) and len(set(tokens)) == 6

            # Duplicate id / token / directory rejected without corrupting registry
            existing = tenant.by_id(core.TENANTS, "coro-0")
            assert existing is not None
            with pytest.raises(ValueError, match="already registered"):
                await server.register_tenant(_cfg(tmp_path, "coro-0", "tok-other"))
            with pytest.raises(ValueError, match="token collides"):
                await server.register_tenant(_cfg(tmp_path, "coro-dup-tok", existing.token))
            with pytest.raises(ValueError, match="data directory already in use"):
                await server.register_tenant({"id": "coro-dup-dir", "data": str(existing.data), "recordings": str(tmp_path / "r-new")})
            assert len(core.TENANTS) == 6

            # Cross-thread sync calls via BlockingPortal
            errors: list[Exception] = []

            def worker(idx: int):
                try:
                    t = server.register_tenant_sync(_cfg(tmp_path, f"thr-{idx}", f"tok-thr-{idx}"))
                    assert t.scope is not None
                except Exception as exc:
                    errors.append(exc)

            threads_list = [threading.Thread(target=worker, args=(i,)) for i in range(4)]
            for th in threads_list:
                th.start()
            await anyio.to_thread.run_sync(lambda: [th.join() for th in threads_list])
            assert not errors
            assert len(core.TENANTS) == 10

            # Unregister all cross-thread tenants concurrently
            async def unreg(i: int):
                assert await server.unregister_tenant(f"thr-{i}") is not None

            async with anyio.create_task_group() as tg:
                for i in range(4):
                    tg.start_soon(unreg, i)
            assert len(core.TENANTS) == 6

    anyio.run(run)


def test_from_config_validation_and_empty_token_guard(tmp_path, monkeypatch):
    """from_config enforces schema and security invariants without echoing credentials."""
    sentinel = "synthetic-credential-value"
    monkeypatch.setenv("HOST", "lan.invalid")
    t_empty = tenant.from_config({"id": "solo", "token": "", "data": tmp_path / "d", "recordings": tmp_path / "r"})
    with pytest.raises(ValueError, match="non-loopback"):
        tenant.validate_addition([], t_empty)

    monkeypatch.setenv("HOST", "127.0.0.1")
    tenant.validate_addition([], t_empty)
    with pytest.raises(ValueError, match="unauthenticated single tenant"):
        tenant.validate_addition([t_empty], tenant.from_config(_cfg(tmp_path, "second", sentinel)))

    for bad in ("not-a-dict", {"id": "", "data": "d", "recordings": "r"}, {"id": "x", "token": 123, "data": "d", "recordings": "r"},
                {"id": "x", "data": "d", "recordings": "r", "lang": "fr"}, {"id": "x", "data": "d", "recordings": "r", "sound": "yes"},
                {"id": "x", "data": "d", "recordings": "r", "todo_gate": "invalid"}):
        with pytest.raises(ValueError) as exc_info:
            tenant.from_config(bad)
        assert sentinel not in str(exc_info.value)


class _SampleAuthProvider(auth.BaseAuthProvider):
    """Test AuthProvider with public login/logout routes, full sessions, and upload-only device tokens."""

    def __init__(self, target: tenant.Tenant, *, fallback_to_static: bool = False):
        self.target = target
        self.fallback_to_static = fallback_to_static
        self.sessions: dict[str, tenant.Tenant] = {"sess-full": target}
        self.upload_creds: dict[str, tenant.Tenant] = {"up-only": target}
        self.throttled_cred = "throttled"

    def is_public_path(self, scope: Mapping[str, Any]) -> bool:
        return scope.get("type") == "http" and scope.get("path") in {"/api/custom-auth/login", "/api/custom-auth/logout"}

    async def authenticate(self, conn: HTTPConnection, scope: Mapping[str, Any]) -> auth.AuthResult | Response | None:
        raw = conn.headers.get("authorization", "")
        bearer = raw[7:] if raw.startswith("Bearer ") else ""
        cookie_tok = conn.cookies.get("session")
        tok = bearer or cookie_tok or ""
        if tok == self.throttled_cred:
            return JSONResponse({"detail": "too many requests"}, status_code=429)
        if tok in self.sessions:
            return auth.AuthResult(
                tenant=self.sessions[tok],
                scopes=frozenset({auth.SCOPE_FULL}),
                subject="user-1",
                token_kind="session",
                set_scope_cookie=bool(cookie_tok),
                extras={"via": "cookie" if cookie_tok else "bearer"},
            )
        if tok in self.upload_creds:
            return auth.AuthResult(
                tenant=self.upload_creds[tok],
                scopes=frozenset({auth.SCOPE_UPLOAD}),
                subject="user-1",
                token_kind="upload",
            )
        return None

    def router(self) -> APIRouter:
        r = APIRouter()

        @r.post("/api/custom-auth/login")
        async def custom_login():
            return {"session": "sess-full", "upload": "up-only"}

        @r.post("/api/custom-auth/logout")
        async def custom_logout():
            return {"ok": True}

        @r.get("/api/custom-auth/whoami")
        async def custom_whoami(request: Request):
            res: auth.AuthResult = request.scope["auth"]
            return {"tenant": tenant.T().id, "subject": res.subject, "kind": res.token_kind, "extras": dict(res.extras)}

        return r


def test_auth_provider_hooks_upload_scope_and_routes(tmp_path, monkeypatch):
    """AuthProvider supports custom login/logout routes, least-privilege upload scope enforcement, and MCP isolation."""
    t = tenant.Tenant("u1", "static-tok-u1", tmp_path / "u1/data", tmp_path / "u1/rec")
    t.data.mkdir(parents=True)
    t.recordings.mkdir(parents=True)
    tenant.call(t, db.init)
    monkeypatch.setattr(core, "TENANTS", [t])

    # Create a real MCP link to verify /mcp/k isolation remains intact under a custom AuthProvider
    link_record = tenant.call(t, mcp_links.create, "agent")
    mcp_path = link_record["path"]

    provider = _SampleAuthProvider(t, fallback_to_static=False)
    assert isinstance(provider, auth.AuthProvider)
    routes_before = list(server.app.router.routes)
    handle = auth.install_provider(server.app, provider)
    try:
        client = TestClient(server.app)

        # Public login/logout routes bypass tenant auth
        assert client.post("/api/custom-auth/login").json()["session"] == "sess-full"
        assert client.post("/api/custom-auth/logout").json() == {"ok": True}
        assert client.get("/api/health").json() == {"ok": True}

        # Static token is rejected when fallback_to_static=False
        assert client.get("/api/status", headers={"Authorization": "Bearer static-tok-u1"}).status_code == 401
        assert client.get("/api/status").status_code == 401

        # Provider can short-circuit with a custom Response (e.g. 429)
        assert client.get("/api/status", headers={"Authorization": "Bearer throttled"}).status_code == 429

        # Full session token works across routes and populates scope["auth"]
        who = client.get("/api/custom-auth/whoami", headers={"Authorization": "Bearer sess-full"})
        assert who.status_code == 200
        assert who.json() == {"tenant": "u1", "subject": "user-1", "kind": "session", "extras": {"via": "bearer"}}
        assert client.get("/api/conversations", headers={"Authorization": "Bearer sess-full"}).status_code == 200

        # Cookie session syncs lr_scope cookie
        cookie_resp = client.get("/api/status", headers={"Cookie": "session=sess-full"})
        assert cookie_resp.status_code == 200
        assert f"{auth.SCOPE_COOKIE}={auth.scope_id(t)}" in cookie_resp.headers.get("set-cookie", "")

        # Upload-only device token: allowed on audio upload & client-config routes ONLY
        up_hdr = {"Authorization": "Bearer up-only"}
        now_ms = int(dt.datetime.now().timestamp() * 1000)
        assert client.get("/api/client-config", headers=up_hdr).status_code == 200
        assert client.post("/api/chunks", params={"device": "Phone", "start": now_ms}, content=OGG,
                           headers={**up_hdr, "content-type": "audio/ogg"}).status_code == 200
        assert client.post("/api/chunks/end", params={"device": "Phone", "t": now_ms + 1000}, headers=up_hdr).status_code == 200
        assert client.post("/api/hold/release", params={"device": "Phone"}, headers=up_hdr).status_code == 200

        # Upload-only credential is strictly forbidden (403) on history, status, account, ask, logs, glance, and WebSocket
        assert client.post("/api/chunks", params={"device": "Phone", "start": now_ms + 2000, "glance": "true"}, content=OGG,
                           headers={**up_hdr, "content-type": "audio/ogg"}).status_code == 403
        for method, path in (
            ("GET", "/api/conversations"),
            ("GET", "/api/status"),
            ("GET", "/api/sentences"),
            ("GET", "/api/device-log"),
            ("GET", "/api/app-setup"),
            ("GET", "/api/custom-auth/whoami"),
            ("POST", "/api/ask"),
        ):
            resp = client.request(method, path, headers=up_hdr)
            assert resp.status_code == 403, (method, path, resp.status_code)
            assert resp.headers.get("cache-control") == "no-store"

        # Upload-only token cannot open WebSocket (closed with 4403)
        with pytest.raises(Exception):
            with client.websocket_connect("/ws", headers=up_hdr):
                pass

        # Encoded raw_path trick cannot bypass scope check
        assert not auth.is_scope_allowed(
            frozenset({auth.SCOPE_UPLOAD}),
            {"type": "http", "method": "POST", "path": "/api/chunks", "raw_path": b"/api/%63hunks"},
        )

        # /mcp/k/<secret> stays isolated and functional alongside custom AuthProvider
        mcp_resp = client.post(
            mcp_path,
            json={"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
        )
        assert mcp_resp.status_code == 200
        assert mcp_resp.headers.get("cache-control") == "no-store"
        # Invalid /mcp/k returns 404 even with a valid session header (never falls through)
        bad_mcp = client.post(
            f"/mcp/k/{'A' * 43}",
            headers={"Authorization": "Bearer sess-full"},
            json={"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
        )
        assert bad_mcp.status_code == 404

        # fallback_to_static=True allows static token when provider returns None
        provider.fallback_to_static = True
        assert client.get("/api/status", headers={"Authorization": "Bearer static-tok-u1"}).status_code == 200
    finally:
        auth.uninstall_provider(server.app, handle)

    # Uninstalling restores exact original routes and default static token auth
    assert auth.get_provider() is None
    assert server.app.router.routes == routes_before
    client = TestClient(server.app)
    assert client.get("/api/status", headers={"Authorization": "Bearer static-tok-u1"}).status_code == 200
    assert client.get("/api/status", headers={"Authorization": "Bearer sess-full"}).status_code == 401


def test_register_tenant_rollback_on_init_error(tmp_path, monkeypatch):
    """If store initialization fails during register_tenant, core.TENANTS stays clean."""
    monkeypatch.setattr(core, "TENANTS", [])

    def boom(_t):
        raise RuntimeError("disk full")

    monkeypatch.setattr(server, "_init_tenant_store", boom)

    async def run():
        with pytest.raises(RuntimeError, match="disk full"):
            await server.register_tenant(_cfg(tmp_path, "broken", "tok-broken"))

    anyio.run(run)
    assert core.TENANTS == []


def test_custom_authorize_override(tmp_path, monkeypatch):
    """Providers can override authorize() for custom fine-grained scope policies."""
    t = tenant.Tenant("u2", "static-u2", tmp_path / "u2/data", tmp_path / "u2/rec")
    t.data.mkdir(parents=True)
    tenant.call(t, db.init)
    monkeypatch.setattr(core, "TENANTS", [t])

    class StatusOnlyProvider(auth.BaseAuthProvider):
        async def authenticate(self, conn: HTTPConnection, scope: Mapping[str, Any]):
            if conn.headers.get("authorization") == "Bearer status-tok":
                return auth.AuthResult(tenant=t, scopes=frozenset({"status_read"}), token_kind="custom")
            return None

        def authorize(self, result: auth.AuthResult, scope: Mapping[str, Any]) -> bool:
            return result.scopes == frozenset({"status_read"}) and scope.get("path") == "/api/status"

    prev = auth.set_provider(StatusOnlyProvider())
    try:
        client = TestClient(server.app)
        assert client.get("/api/status", headers={"Authorization": "Bearer status-tok"}).status_code == 200
        assert client.get("/api/conversations", headers={"Authorization": "Bearer status-tok"}).status_code == 403
    finally:
        auth.set_provider(prev)


def test_register_tenant_startup_failure_isolated_from_lifespan(tmp_path, monkeypatch):
    """A single tenant failing inside run_tenant must roll back cleanly without crashing lifespan or sibling tenants."""
    ticks: dict[str, int] = {}
    _stub_loops(monkeypatch, ticks)
    a = tenant.Tenant("healthy", "tok-healthy", tmp_path / "healthy/data", tmp_path / "healthy/rec")
    a.data.mkdir(parents=True)
    tenant.call(a, db.init)
    monkeypatch.setattr(core, "TENANTS", [a])

    orig_mkdir = Path.mkdir

    def fail_bad_rec(self, *args, **kwargs):
        if self.name == "failrec":
            raise PermissionError("cannot create recordings dir")
        return orig_mkdir(self, *args, **kwargs)

    async def run():
        async with server.lifespan(server.app):
            await anyio.sleep(0.05)
            before = ticks.get("healthy", 0)
            assert before >= 1

            # Let _init_tenant_store succeed, then fail recordings.mkdir inside run_tenant
            monkeypatch.setattr(server, "_init_tenant_store", lambda t: (t.data.mkdir(parents=True, exist_ok=True), tenant.call(t, db.init)))
            monkeypatch.setattr(Path, "mkdir", fail_bad_rec)
            with pytest.raises(PermissionError, match="cannot create recordings dir"):
                await server.register_tenant({"id": "broken", "data": str(tmp_path / "broken/data"), "recordings": str(tmp_path / "broken/failrec")})
            monkeypatch.setattr(Path, "mkdir", orig_mkdir)

            # Rolled back completely and healthy sibling still ticks inside the same lifespan
            assert tenant.by_id(core.TENANTS, "broken") is None
            await anyio.sleep(0.05)
            assert ticks.get("healthy", 0) > before

    anyio.run(run)


def test_register_tenant_cancellation_rolls_back_cleanly(tmp_path, monkeypatch):
    """Cancelling register_tenant mid-startup shields rollback and leaves core.TENANTS clean."""
    ticks: dict[str, int] = {}
    _stub_loops(monkeypatch, ticks)
    monkeypatch.setattr(core, "TENANTS", [])
    entered = anyio.Event()

    async def hanging_run(t: tenant.Tenant):
        t.stopped = anyio.Event()
        try:
            with anyio.CancelScope() as t.scope:
                entered.set()
                await anyio.sleep_forever()
        finally:
            t.scope = None
            t.stopped.set()

    monkeypatch.setattr(server, "run_tenant", hanging_run)

    async def run():
        async with server.lifespan(server.app):
            with anyio.CancelScope() as cancel_reg:
                async def do_reg():
                    await server.register_tenant(_cfg(tmp_path, "cancelled-t", "tok-cancel"))

                async def trigger_cancel():
                    await entered.wait()
                    cancel_reg.cancel()

                async with anyio.create_task_group() as tg:
                    tg.start_soon(do_reg)
                    tg.start_soon(trigger_cancel)
            assert tenant.by_id(core.TENANTS, "cancelled-t") is None

    anyio.run(run)


def test_register_tenant_early_cancel_before_run_tenant_leaves_no_orphan_tasks(tmp_path, monkeypatch):
    """Cancelling register_tenant after start_soon(run_tenant) while run_tenant has not yet entered its body leaves zero orphan tasks."""
    ticks: dict[str, int] = {}
    _stub_loops(monkeypatch, ticks)
    monkeypatch.setattr(core, "TENANTS", [])
    orig_run_tenant = server.run_tenant
    release_run_tenant = anyio.Event()
    observed_t: list[tenant.Tenant] = []

    async def delayed_run_tenant(t: tenant.Tenant):
        observed_t.append(t)
        await release_run_tenant.wait()
        await orig_run_tenant(t)

    monkeypatch.setattr(server, "run_tenant", delayed_run_tenant)

    async def run():
        async with server.lifespan(server.app):
            reg_scope: anyio.CancelScope | None = None

            async def cancel_before_run_tenant_starts():
                # Wait until register_tenant has scheduled delayed_run_tenant, then cancel register_tenant
                # while t.scope is still None, and only afterward let run_tenant enter its body.
                while not observed_t:
                    await anyio.sleep(0)
                assert observed_t[0].scope is None
                assert reg_scope is not None
                reg_scope.cancel()
                await anyio.sleep(0)
                release_run_tenant.set()

            async with anyio.create_task_group() as test_tg:
                test_tg.start_soon(cancel_before_run_tenant_starts)
                with anyio.CancelScope() as reg_scope:
                    await server.register_tenant(_cfg(tmp_path, "early-cancel", "tok-early"))

            assert reg_scope.cancelled_caught
            assert observed_t and observed_t[0].closed and observed_t[0].stopped is not None and observed_t[0].stopped.is_set()
            assert tenant.by_id(core.TENANTS, "early-cancel") is None
            await anyio.sleep(0.1)
            assert ticks.get("early-cancel", 0) == 0, f"orphan ticks detected: {ticks}"

    anyio.run(run)


def test_non_lifespan_concurrent_register_and_db_collision(tmp_path, monkeypatch):
    """Outside lifespan, concurrent register_tenant calls are serialized and duplicate db paths are rejected."""
    monkeypatch.setattr(core, "TENANTS", [])

    async def run():
        async def reg(i: int):
            await server.register_tenant(_cfg(tmp_path, f"nolife-{i}"))

        async with anyio.create_task_group() as tg:
            for i in range(4):
                tg.start_soon(reg, i)
        assert len(core.TENANTS) == 4

        first = core.TENANTS[0]
        with pytest.raises(ValueError, match="db path already in use"):
            await server.register_tenant({
                "id": "dup-db",
                "data": str(tmp_path / "other-d"),
                "recordings": str(tmp_path / "other-r"),
                "db": str(first.db),
            })

    anyio.run(run)


def test_zero_tenants_perf_monitor_and_ws_closed_race(tmp_path, monkeypatch, caplog):
    """0-tenant perf/monitor paths never IndexError; closed tenant rejects racing WS accept with 4401; _close_tenant_db logs busy and calls invalidate_path."""
    monkeypatch.setattr(core, "TENANTS", [])
    perf.first(lambda: None)
    sample = perf.sample(0, 0)
    assert monitor.process_metrics(sample) == ""

    # Closed tenant rejects racing WS accept cleanly with 4401
    t = tenant.Tenant("race", "tok-race", tmp_path / "race/data", tmp_path / "race/rec")
    t.data.mkdir(parents=True)
    tenant.call(t, db.init)
    t.closed = True
    monkeypatch.setattr(core, "TENANTS", [t])
    client = TestClient(server.app)
    with client.websocket_connect("/ws", headers={"Authorization": "Bearer tok-race"}) as w:
        msg = w.receive()
        assert msg["type"] == "websocket.close" and msg["code"] == 4401

    # _close_tenant_db invokes optional db.invalidate_path and logs warning if wal_checkpoint reports busy
    invalidated: list[Path] = []
    monkeypatch.setattr(db, "invalidate_path", lambda p: invalidated.append(p), raising=False)
    # Open a second connection holding a read transaction so wal_checkpoint(TRUNCATE) reports busy=1
    import sqlite3
    tenant.call(t, lambda: db.conn().execute("INSERT INTO kv VALUES ('k', 'v')"))
    reader = sqlite3.connect(t.db, isolation_level=None)
    reader.execute("BEGIN")
    reader.execute("SELECT * FROM kv").fetchall()
    try:
        with caplog.at_level("WARNING", logger="live"):
            server._close_tenant_db(t)
    finally:
        reader.execute("ROLLBACK")
        reader.close()
    assert invalidated == [t.db]
    assert any("wal_checkpoint(TRUNCATE) busy=" in r.message for r in caplog.records)


def test_spoofed_auth_public_scope_stripped(tmp_path, monkeypatch):
    """A pre-populated scope['auth_public']=True cannot bypass perf/auth invariants on protected paths."""
    t = tenant.Tenant("u3", "tok-u3", tmp_path / "u3/data", tmp_path / "u3/rec")
    t.data.mkdir(parents=True)
    tenant.call(t, db.init)
    monkeypatch.setattr(core, "TENANTS", [t])
    seen_public: list[bool] = []

    async def inner(scope, receive, send):
        seen_public.append(bool(scope.get("auth_public")))
        await send({"type": "http.response.start", "status": 200, "headers": []})
        await send({"type": "http.response.body", "body": b"ok"})

    mw = auth.Tenants(inner)
    sent_msgs: list[dict] = []

    async def run():
        scope = {
            "type": "http",
            "method": "GET",
            "path": "/api/status",
            "raw_path": b"/api/status",
            "query_string": b"",
            "headers": [(b"authorization", b"Bearer tok-u3")],
            "auth_public": True,
        }
        await mw(scope, lambda: None, lambda m: sent_msgs.append(m) or anyio.sleep(0))

    anyio.run(run)
    assert seen_public == [False]
