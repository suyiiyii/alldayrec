"""Exercise the same operator commands and first-run listener used by the desktop launcher."""
import hmac
import io
import json
import os
import secrets
import stat
import sys
from types import SimpleNamespace

import anyio
import httpx2
import pytest
import uvicorn
from starlette.testclient import TestClient

from alldayrec import __main__, setup, tenant


@pytest.fixture
def empty(tmp_path, monkeypatch):
    monkeypatch.setattr(os, "environ", os.environ.copy())
    monkeypatch.setattr(tenant, "DATA_DIR", tmp_path)
    monkeypatch.setattr(tenant, "FILE", tmp_path / "tenants.json")
    for name in ("LLM_MODEL", "LLM_BASE_URL", "LLM_API_KEY", "DASHSCOPE_API_KEY", "HOST"):
        monkeypatch.delenv(name, raising=False)
    return tmp_path


def assert_private(path):
    if sys.platform == "win32":
        assert tenant._private_windows_file(path)
    else:
        assert stat.S_IMODE(path.stat().st_mode) == 0o600


def test_first_start(empty, monkeypatch, capsys, caplog):
    value = secrets.token_hex(24)
    monkeypatch.setenv("HOST", setup.ANY)

    async def check(key):
        return "ok" if key == value else "invalid"

    def run(server):
        assert server.config.host == setup.LOCAL
        assert not server.config.proxy_headers
        link = capsys.readouterr().out.strip().split()[-1]
        origin, session = link.split("/setup#")
        app = server.config.app
        client = TestClient(app, base_url=origin, client=(setup.LOCAL, 50000))
        assert client.get("/api/health").json()["setup"]
        assert client.get("/api/setup/status").status_code == 401
        client.headers["Authorization"] = "Bearer " + session
        assert client.get("/api/setup/status", headers={"Host": "example.org"}).status_code == 403
        assert client.post("/api/setup/lan", content="allow").status_code == 409
        bad = client.post("/api/setup/key", content="wrong")
        assert bad.status_code == 400 and "wrong" not in bad.text
        assert client.post("/api/setup/key", content=value).json() == {"ok": True}
        assert client.post("/api/setup/lan", content="false").status_code == 409
        assert not server.should_exit and not tenant.FILE.exists()
        result = client.post("/api/setup/lan", content="allow")
        assert result.json() == {"ok": True, "login_required": False}
        assert result.cookies.get("token") == tenant.load(tenant.FILE)[0].token
        assert server.should_exit
        assert client.post("/api/setup/lan", content="allow").status_code == 401

    monkeypatch.setattr(setup, "probe", check)
    monkeypatch.setattr(uvicorn.Server, "run", run)
    assert setup.configure(8770, {"qwen"})
    assert os.getenv("HOST") == setup.ANY
    assert os.getenv("LLM_API_KEY") == os.getenv("DASHSCOPE_API_KEY") == setup.saved() == value
    assert_private(empty / "dashscope.key")
    assert value not in caplog.text + str(capsys.readouterr())
    for name in ("LLM_API_KEY", "DASHSCOPE_API_KEY", "HOST"):
        monkeypatch.delenv(name)
    assert setup.configure(8770, {"qwen"})
    assert os.getenv("HOST") == setup.ANY


def test_configured_env_wins(empty, monkeypatch):
    setup.private_write(empty / "dashscope.key", "unused")
    for name in ("LLM_API_KEY", "DASHSCOPE_API_KEY", "LLM_BASE_URL", "LLM_MODEL", "HOST"):
        monkeypatch.setenv(name, "existing")
    before = os.environ.copy()
    assert not setup.configure(8770, {"qwen"})
    assert os.environ == before
    monkeypatch.delenv("LLM_API_KEY")
    assert not setup.configure(8770, {"qwen"})
    assert "LLM_API_KEY" not in os.environ


@pytest.mark.parametrize("status,expected", [(200, "ok"), (403, "invalid"), (429, "limited"), (503, "unavailable")])
def test_probe(monkeypatch, status, expected):
    value = secrets.token_hex(24)

    def handle(request):
        assert str(request.url) == setup.BASE + "/models"
        assert request.headers["Authorization"] == "Bearer " + value
        return httpx2.Response(status, json={"data": [], "detail": value})

    client = httpx2.AsyncClient
    monkeypatch.setattr(httpx2, "AsyncClient", lambda **kw: client(transport=httpx2.MockTransport(handle), **kw))
    assert anyio.run(setup.probe, value) == expected


def test_commands(empty, monkeypatch, capsys):
    value = secrets.token_hex(24)
    monkeypatch.setattr(sys, "stdin", io.StringIO(value + "\n"))

    def run(name):
        monkeypatch.setattr(sys, "argv", ["alldayrec", name])
        __main__.main()
        out, err = capsys.readouterr()
        assert value not in out + err
        return json.loads(out)

    assert run("set-key")["saved"] and setup.saved() == value
    path = empty / "dashscope.key"
    assert_private(path)
    assert not (empty / "lan.enabled").exists()

    def handle(request):
        if request.url.path == "/api/health":
            return httpx2.Response(200, json={"ok": True})
        raise httpx2.ReadTimeout(value)

    client = httpx2.AsyncClient
    monkeypatch.setattr(httpx2, "AsyncClient", lambda **kw: client(transport=httpx2.MockTransport(handle), **kw))
    assert run("status")["status"] == "running"
    data = run("diagnose")
    assert data["key_check"] == "unavailable" and data["disk_free_bytes"] > 0
    assert data["bind"] == setup.LOCAL and data["key_configured"]
    if sys.platform != "win32":
        path.chmod(0o644)
        with pytest.raises(SystemExit, match="chmod"):
            setup.saved()


def test_operator_pair_commands(empty, monkeypatch, capsys):
    value = tenant.create(tenant.FILE)
    from alldayrec import discovery
    server_id = discovery.identity()
    seen = []

    def handle(request):
        if request.url.path.endswith("/verify"):
            assert "authorization" not in request.headers and value.encode() not in request.content
            nonce = json.loads(request.content)["nonce"]
            message = f"alldayrec-verify-v1\n{server_id}\n{nonce}".encode()
            return httpx2.Response(200, json={"proof": hmac.digest(value.encode(), message, "sha256").hex()})
        assert request.headers["authorization"] == "Bearer " + value
        seen.append((request.method, request.url.path))
        return httpx2.Response(200, json={"ok": True})

    client = httpx2.Client
    monkeypatch.setattr(httpx2, "Client", lambda **kw: client(transport=httpx2.MockTransport(handle), **kw))
    setup.pair_cli(["list"])
    setup.pair_cli(["approve", "id", "--tenant", "main"])
    setup.pair_cli(["reject", "id"])
    assert seen == [("GET", "/api/pair/requests"), ("POST", "/api/pair/requests/id/approve"),
                    ("POST", "/api/pair/requests/id/reject")]
    assert value not in str(capsys.readouterr())


def test_windows_owner_only_and_cleanup(empty, monkeypatch):
    path = empty / "dashscope.key"
    monkeypatch.setattr(setup, "sys", SimpleNamespace(platform="win32"))
    value = secrets.token_hex(24)
    created = []

    def create(tmp, data):
        assert tmp.parent == empty and tmp != path and not tmp.exists()
        created.append(tmp)
        tmp.write_text(data, encoding="utf-8")
        if len(created) > 1:
            raise PermissionError

    monkeypatch.setattr(tenant, "_create_windows_file", create)
    monkeypatch.setattr(tenant, "_private_windows_file", lambda p: p == path)
    setup.private_write(path, value)
    assert setup.saved() == value and created and not created[0].exists()
    with pytest.raises(PermissionError):
        setup.private_write(path, "other")
    assert list(empty.iterdir()) == [path] and setup.saved() == value
    monkeypatch.setattr(tenant, "_private_windows_file", lambda p: False)
    with pytest.raises(SystemExit, match="Windows user"):
        setup.saved()


def test_failed_replace_preserves_file(empty, monkeypatch):
    path = empty / "dashscope.key"
    setup.private_write(path, "old")

    def fail(*args):
        raise PermissionError

    monkeypatch.setattr(os, "replace", fail)
    with pytest.raises(PermissionError):
        setup.private_write(path, "new")
    assert list(empty.iterdir()) == [path] and setup.saved() == "old"


def test_explicit_host(empty, monkeypatch):
    setup.private_write(empty / "dashscope.key", "saved")
    setup.private_write(empty / "lan.enabled", "yes")
    monkeypatch.setenv("HOST", setup.LOCAL)
    assert anyio.run(setup.report, 9, False)["bind"] == setup.LOCAL
    assert setup.configure(8770, {"qwen"})
    assert os.environ["HOST"] == setup.LOCAL


@pytest.mark.parametrize("port", [80, 8770])
def test_wizard_origin(empty, port):
    origin = f"http://{setup.LOCAL}:{port}"
    web = TestClient(setup.wizard(port, "test"), base_url=origin, client=(setup.LOCAL, 5000),
                     headers={"Authorization": "Bearer test"})
    status = "/api/setup/status"
    assert web.get(status, headers={"Origin": origin}).status_code == 200
    response = web.get(status, headers={"Host": setup.LOCAL, "Origin": "http://" + setup.LOCAL})
    assert response.status_code == (200 if port == 80 else 403)
    for other in ("null", "https://example.org", "http://127.0.0.1:81"):
        assert web.post("/api/setup/key", headers={"Origin": other}).status_code == 403
        assert web.post("/api/setup/lan", headers={"Origin": other}).status_code == 403
