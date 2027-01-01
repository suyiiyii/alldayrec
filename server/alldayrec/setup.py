"""First-run setup and operator CLI. No models, tenant workers or public listener in setup mode."""
import argparse
import getpass
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import sys

import anyio
import httpx2
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse

from alldayrec import tenant

BASE = "https://dashscope.aliyuncs.com/compatible-mode/v1"
LOCAL = "127.0.0.1"
ANY = socket.inet_ntoa(bytes(4))


def private_write(path: Path, value: str):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{secrets.token_hex(16)}.tmp")
    try:
        if sys.platform == "win32":
            tenant._create_windows_file(tmp, value)
        else:
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(value)
    except FileExistsError:
        raise  # An exclusive create failed. Leave the other file alone.
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise
    try:
        os.replace(tmp, path)
    except OSError:
        tmp.unlink(missing_ok=True)
        raise


def valid(value: str) -> bool:
    return bool(value and value.isascii() and value.isprintable() and " " not in value)


def saved() -> str:
    path = tenant.DATA_DIR / "dashscope.key"
    if not path.exists():
        return ""
    if sys.platform == "win32":
        if not tenant._private_windows_file(path):
            raise SystemExit("dashscope.key: restrict access to the current Windows user")
    elif path.stat().st_mode & 0o077:
        raise SystemExit("dashscope.key: chmod 600 required")
    value = path.read_text(encoding="utf-8").strip()
    if not valid(value):
        raise SystemExit("Invalid dashscope.key. Run alldayrec set-key.")
    return value


async def probe(value: str, base: str = BASE) -> str:
    """An authenticated catalog read, without submitting audio or buying a generation."""
    if not valid(value):
        return "invalid"
    try:
        with anyio.fail_after(10):
            async with httpx2.AsyncClient(timeout=8, follow_redirects=False) as client:
                result = await client.get(base.rstrip("/") + "/models", headers={"Authorization": "Bearer " + value})
                if result.status_code in (401, 403):
                    return "invalid"
                if result.status_code == 429:
                    return "limited"
                if result.status_code == 200 and isinstance(result.json().get("data"), list):
                    return "ok"
    except (httpx2.HTTPError, TimeoutError, ValueError, AttributeError, OSError):
        pass
    return "unavailable"


def wizard(port: int, session: str) -> FastAPI:
    from alldayrec import routes_pages

    app = FastAPI(openapi_url=None)
    app.get("/setup")(routes_pages.page)
    app.get("/assets/{name}")(routes_pages.asset)
    app.state.complete = False
    checked = ""
    hosts = {f"{LOCAL}:{port}"}
    if port == 80:
        hosts.add(LOCAL)
    origins = {f"http://{host}" for host in hosts}

    @app.middleware("http")
    async def local(request, call_next):
        if request.headers.get("host") not in hosts or not request.client or request.client.host != LOCAL:
            return JSONResponse({}, 403)
        if request.url.path.startswith("/api/setup/"):
            origin = request.headers.get("origin")
            if origin is not None and origin not in origins:
                return JSONResponse({}, 403)
            if app.state.complete or not hmac.compare_digest(
                request.headers.get("authorization", "").encode(), f"Bearer {session}".encode()
            ):
                return JSONResponse({}, 401)
        response = await call_next(request)
        response.headers.update({"Cache-Control": "no-store", "X-Frame-Options": "DENY",
                                 "Referrer-Policy": "no-referrer"})
        return response

    @app.get("/api/health")
    async def health():
        return {"ok": True, "setup": True}

    @app.get("/api/setup/status")
    async def status():
        return {"configured": bool(saved())}

    @app.post("/api/setup/key")
    async def check(request: Request):
        nonlocal checked
        # Read directly: validation errors must never reflect request data.
        checked = ""
        raw = await request.body()
        value = raw.decode("utf-8", errors="replace").strip() if raw else saved()
        result = await probe(value)
        if result != "ok":
            raise HTTPException(400, result)
        checked = value
        return {"ok": True}

    @app.post("/api/setup/lan")
    async def finish(request: Request):
        if await request.body() != b"allow" or not checked or app.state.complete:
            raise HTTPException(409, "confirmation_required")
        if not tenant.FILE.exists():
            tenant.create(tenant.FILE)
        try:
            accounts = tenant.load(tenant.FILE)
        except SystemExit:
            raise HTTPException(409, "auth_required") from None
        if any(not t.token for t in accounts):
            raise HTTPException(409, "auth_required")
        private_write(tenant.DATA_DIR / "dashscope.key", checked)
        private_write(tenant.DATA_DIR / "lan.enabled", "yes")
        response = JSONResponse({"ok": True, "login_required": len(accounts) != 1})
        if len(accounts) == 1:
            response.set_cookie("token", accounts[0].token, httponly=True, samesite="lax", max_age=365 * 86400)
        app.state.complete = True
        app.state.server.should_exit = True
        return response

    return app


def configure(port: int, engines: set[str]) -> bool:
    """Existing operator settings take precedence. Return whether desktop pairing is enabled."""
    if not engines <= {"qwen", "qwen-stream"} or (
        os.getenv("LLM_API_KEY") and os.getenv("DASHSCOPE_API_KEY")
    ):
        return False
    if os.getenv("LLM_BASE_URL", "").rstrip("/") not in ("", BASE) and not os.getenv("LLM_API_KEY"):
        # Never forward a saved Bailian key to a different provider.
        return False
    key = saved()
    if not key and (os.getenv("LLM_API_KEY") or os.getenv("DASHSCOPE_API_KEY")):
        return False
    if not key or not (tenant.DATA_DIR / "lan.enabled").is_file():
        import uvicorn

        session = secrets.token_urlsafe(32)
        app = wizard(port, session)
        app.state.server = uvicorn.Server(uvicorn.Config(
            app, host=LOCAL, port=port, proxy_headers=False, access_log=False, log_level="warning"))
        print(f"AllDayRec  http://{LOCAL}:{port}/setup#{session}", flush=True)
        app.state.server.run()
        if not app.state.complete:
            raise SystemExit(0)
        key = saved()
    for name, value in (("DASHSCOPE_API_KEY", key), ("LLM_API_KEY", key),
                        ("LLM_BASE_URL", BASE), ("LLM_MODEL", "qwen-plus")):
        if not os.getenv(name):
            os.environ[name] = value
    os.environ.setdefault("HOST", ANY)
    return True


async def report(port: int, diagnose: bool) -> dict:
    env = os.getenv("DASHSCOPE_API_KEY") or os.getenv("LLM_API_KEY")
    key = env or saved()
    host = os.getenv("HOST", LOCAL)
    if not env and "HOST" not in os.environ:
        host = ANY if key and (tenant.DATA_DIR / "lan.enabled").is_file() else LOCAL
    target = LOCAL if host in (ANY, "", "localhost") else host
    if ":" in target:
        target = "[" + ("::1" if target == "::" else target) + "]"
    status = "stopped"
    try:
        async with httpx2.AsyncClient(timeout=2, trust_env=False) as client:
            r = await client.get(f"http://{target}:{port}/api/health")
            status = "occupied"
            data = r.json()
            if r.status_code == 200 and data.get("ok") is True:
                status = "setup" if data.get("setup") else "running"
    except httpx2.ConnectError:
        pass
    except (httpx2.HTTPError, ValueError, AttributeError, OSError):
        status = "occupied"
    result = {"status": status, "port": port, "bind": LOCAL if status == "setup" else host,
              "key_configured": bool(key)}
    if diagnose:
        from alldayrec import addresses, asr
        if asr.OPENAI in asr.engines():
            try:
                result["asr"] = await asr.compatible().probe()
            except asr.ASRError as error:
                result["asr"] = dict(ok=False, error=error.kind, hint=error.user_hint)
            if not result["asr"]["ok"]:
                result["asr"]["hint"] += " If you changed settings, restart the AllDayRec server before testing again."
        bind = result["bind"]
        result["network"] = "loopback" if bind in tenant.LOOPBACK_HOSTS else "network"
        result["interfaces"] = sorted({a["kind"] for a in addresses.pick(addresses.interfaces(), bind)})
        root = next(p for p in (tenant.DATA_DIR, *tenant.DATA_DIR.parents) if p.exists())
        base = BASE if not env or os.getenv("DASHSCOPE_API_KEY") else os.getenv("LLM_BASE_URL")
        result.update(disk_free_bytes=shutil.disk_usage(root).free, ffmpeg=bool(shutil.which("ffmpeg")),
                      key_check=await probe(key, base) if key and base else "not_configured")
    return result


def cli(args):
    parser = argparse.ArgumentParser(prog="alldayrec")
    parser.add_argument("command", choices=("status", "diagnose", "set-key"))
    parser.add_argument("--port", type=int, default=int(os.getenv("PORT", "8770")))
    options = parser.parse_args(args)
    if options.command == "set-key":
        value = (getpass.getpass("DashScope API Key: ") if sys.stdin.isatty() else sys.stdin.read()).strip()
        if not valid(value):
            parser.error("Expected a single key on stdin")
        private_write(tenant.DATA_DIR / "dashscope.key", value)
        print(json.dumps({"saved": True, "restart_required": True}))
    else:
        print(json.dumps(anyio.run(report, options.port, options.command == "diagnose")))


def pair_cli(args):
    """Use the local account file only with the operator's loopback server."""
    parser = argparse.ArgumentParser(prog="alldayrec pair")
    parser.add_argument("action", choices=("list", "approve", "reject"))
    parser.add_argument("request_id", nargs="?")
    parser.add_argument("--tenant")
    parser.add_argument("--port", type=int, default=int(os.getenv("PORT", "8770")))
    options = parser.parse_args(args)
    accounts = tenant.load(tenant.FILE)
    if not options.tenant and len(accounts) != 1:
        parser.error("Choose an account with --tenant")
    t = tenant.by_id(accounts, options.tenant) if options.tenant else accounts[0]
    if not t or not t.token:
        parser.error("A valid tenant with a nonempty token is required")
    base = f"http://{LOCAL}:{options.port}/api/pair"
    path = base + "/requests"
    if options.action != "list":
        if not re.fullmatch(r"[A-Za-z0-9_-]+", options.request_id or ""):
            parser.error("Expected request_id from alldayrec pair list")
        path += f"/{options.request_id}/{options.action}"
    try:
        with httpx2.Client(timeout=5, trust_env=False, follow_redirects=False) as client:
            # A different process may have taken the configured port.
            server_id = (tenant.DATA_DIR / "server_id").read_text().strip()
            nonce = secrets.token_urlsafe(32)
            key = t.token.encode()
            label = f"alldayrec-key-v1\n{server_id}".encode()
            tag = hmac.digest(key, label, "sha256").hex()[:16]
            proof = client.post(base + "/verify", json={"server_id": server_id, "nonce": nonce, "key_id": tag})
            message = f"alldayrec-verify-v1\n{server_id}\n{nonce}".encode()
            expected = hmac.digest(key, message, "sha256").hex()
            if proof.status_code != 200 or not hmac.compare_digest(proof.json().get("proof", "").encode(), expected.encode()):
                raise SystemExit("Local server identity check failed")
            r = client.request("GET" if options.action == "list" else "POST", path,
                               headers={"Authorization": "Bearer " + t.token})
            if r.status_code != 200:
                raise SystemExit(f"Pairing failed (HTTP {r.status_code})")
            print(json.dumps(r.json()))
    except (httpx2.HTTPError, ValueError, OSError, AttributeError):
        raise SystemExit("Could not reach local pairing service") from None
