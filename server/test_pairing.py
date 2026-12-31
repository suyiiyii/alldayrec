"""Direct LAN pairing through the full auth middleware, without broadcasting on the test machine."""
import hashlib
import hmac
import ipaddress
import secrets
import sys

import anyio
import pytest
from starlette.testclient import TestClient

from alldayrec import addresses, core, discovery, pairing, server, setup, tenant

LAN = str(addresses.LAN[0][7])
TAIL = str(addresses.TAILSCALE[9])
PUBLIC = str(ipaddress.IPv4Address(0x08080808))
API = "/api/pair/"


@pytest.fixture
def state(tmp_path, monkeypatch):
    monkeypatch.setattr(tenant, "DATA_DIR", tmp_path)
    accounts = [tenant.Tenant(x, secrets.token_urlsafe(), tmp_path / x, tmp_path / x) for x in "ab"]
    monkeypatch.setattr(core, "TENANTS", accounts)
    service = pairing.Pairing(discovery.identity(), setup.ANY, 8770)
    monkeypatch.setattr(server.app.state, "pairing", service, raising=False)
    return service


def client(ip=LAN, account=None):
    headers = {} if account is None else {"Authorization": "Bearer " + account.token}
    return TestClient(server.app, base_url="http://127.0.0.1:8770", client=(ip, 1234), headers=headers)


def start(phone):
    r = phone.post(API + "request", json={})
    assert r.status_code == 201 and r.headers["cache-control"] == "no-store"
    data = r.json()
    assert data["expires_in"] == 120 and len(data["code"]) == 6 and data["code"].isdigit()
    return data


def poll(phone, data, credential=True):
    headers = {"X-Pair-Secret": data["poll_secret"]} if credential else {}
    return phone.get(API + "status/" + data["request_id"], headers=headers)


def test_approval_binds_to_one_account_and_one_phone(state):
    a, b = core.TENANTS
    phone, web = client(), client(setup.LOCAL, b)
    data = start(phone)
    path = API + "requests/" + data["request_id"] + "/approve"
    req = {"code": data["code"]}
    inbox = web.get(API + "requests")
    assert data["poll_secret"] not in inbox.text and inbox.json()["requests"][0]["code"] == data["code"]
    assert phone.get(API + "requests").status_code == 401
    assert phone.post(path, json=req).status_code == 401
    assert poll(phone, data).json()["status"] == "pending"
    assert web.post(path, json=req, headers={"Origin": "https://example.org"}).status_code == 403
    assert web.post(path, json=req).status_code == 200
    assert client(LAN, a).post(path, json=req).status_code == 409
    assert poll(client(TAIL), data).status_code == 403
    assert poll(phone, data, False).status_code == 403
    result = poll(phone, data)
    assert result.json()["token"] == b.token and a.token not in result.text
    assert poll(phone, data).json() == {"status": "consumed"}
    assert web.get("/api/app-setup").json() == {"token": b.token}
    assert web.get("/api/client-config").json()["server_id"] == state.server_id
    legacy = phone.get("/?token=" + b.token, follow_redirects=False)
    assert legacy.status_code == 303 and legacy.cookies["token"] == b.token


@pytest.mark.parametrize("action", ["reject", "mismatch", "expire", "unmount"])
def test_never_release_after(state, action):
    phone, web = client(), client(setup.LOCAL, core.TENANTS[0])
    data = start(phone)
    path = API + "requests/" + data["request_id"]
    if action == "expire":
        state.pending[data["request_id"]].deadline -= 120
        assert web.post(path + "/approve").status_code == 409
    elif action == "mismatch":
        assert web.post(path + "/approve", json={"code": "wrong"}).status_code == 409
        assert web.post(path + "/approve").status_code == 409
    elif action == "unmount":
        assert web.post(path + "/approve").status_code == 200
        core.TENANTS.pop(0)
    else:
        assert web.post(path + "/reject").status_code == 200
    expected = "expired" if action in ("unmount", "expire") else "rejected"
    assert poll(phone, data).json() == {"status": expected}


def test_network_and_limits(state):
    for ip in (PUBLIC, "localhost", "testclient"):
        assert client(ip).post(API + "request", json={}).status_code == 403
    phone = client(TAIL)
    for header in ("Forwarded", "Via", "CF-Connecting-IP", "X-Real-IP", "X-Forwarded-For", "X-Forwarded-Proto"):
        for route in ("request", "verify"):
            assert phone.post(API + route, json={}, headers={header: LAN}).status_code == 403
        assert phone.get(API + "status/random", headers={header: LAN}).status_code == 403
    assert phone.post(API + "request", json={}, headers={"Host": "example.org"}).status_code == 403
    for _ in range(5):
        start(phone)
    assert phone.post(API + "request", json={}).status_code == 429
    for ip in (str(discovery.TAIL_V6[7]), "::1", setup.LOCAL, "::ffff:" + LAN, LAN):
        start(client(ip))
    assert client().post(API + "request", json={}).status_code == 429
    server.app.state.pairing = None
    assert client().post(API + "request", json={}).status_code == 403


def test_proof(state):
    a, b = core.TENANTS
    phone = client()
    nonce = secrets.token_hex(24)
    tag = hmac.new(b.token.encode(), f"alldayrec-key-v1\n{state.server_id}".encode(), hashlib.sha256).hexdigest()[:16]
    body = {"key_id": tag, "nonce": nonce}
    result = phone.post(API + "verify", json=body)
    message = f"alldayrec-verify-v1\n{state.server_id}\n{nonce}".encode()
    assert result.json()["nonce"] == nonce and result.json()["v"] == 1
    assert phone.post(API + "verify", json={**body, "server_id": "other"}).status_code == 404
    assert phone.post(API + "verify", json={"nonce": nonce}).status_code == 400
    nullable = {"nonce": nonce, "server_id": None, "key_id": None}
    assert phone.post(API + "verify", json=nullable).status_code == 400
    assert phone.post(API + "verify", json={**body, "server_id": None}).json() == result.json()
    for field, status in (("server_id", 404), ("key_id", 403)):
        for invalid in (False, 42, [], {}):
            assert phone.post(API + "verify", json={**body, field: invalid}).status_code == status
    core.TENANTS.remove(a)
    assert phone.post(API + "verify", json=nullable).json() == result.json()
    proof = result.json()["proof"]
    assert phone.post(API + "verify", json={"nonce": nonce}).json()["proof"] == proof
    assert proof == hmac.new(b.token.encode(), message, hashlib.sha256).hexdigest()
    assert proof != hmac.new(a.token.encode(), message, hashlib.sha256).hexdigest()
    assert a.token not in result.text and b.token not in result.text
    assert phone.post(API + "verify", json={**body, "key_id": "missing"}).status_code == 403
    assert phone.post(API + "verify", json={**body, "nonce": "short"}).status_code == 400


def test_advertisement(state, monkeypatch):
    import zeroconf

    assert discovery.identity() == state.server_id
    seen = []

    class Done(BaseException):
        pass

    async def sleep(seconds):
        assert seconds == 30
        if len(seen) == 3:
            raise Done
        assert len(seen) == 2

    class DNS:
        def __init__(self, interfaces):
            assert interfaces == [LAN]

        def register_service(self, info):
            seen.append(info)
            if len(seen) == 1:
                raise OSError

        def close(self):
            seen.append("closed")

    monkeypatch.setattr(addresses, "interfaces", lambda: [("utun0", TAIL), ("en0", LAN), ("en1", PUBLIC)])
    monkeypatch.setattr(zeroconf, "Zeroconf", DNS)
    monkeypatch.setattr(anyio, "sleep", sleep)
    with pytest.raises(Done):
        anyio.run(discovery.advertise, state.server_id, state.host, state.port)
    first, closed, info, last = seen
    assert first.parsed_addresses() == info.parsed_addresses() == [LAN]
    assert last == "closed"
    assert closed == "closed" and info.type == "_alldayrec._tcp.local."
    assert set(info.properties) == {b"v", b"server_id", b"name"}
    assert info.properties[b"server_id"] == state.server_id.encode()
    assert info.properties[b"v"] == b"1" and info.port == state.port
    monkeypatch.setitem(sys.modules, "zeroconf", None)
    anyio.run(discovery.advertise, state.server_id, state.host, state.port)


@pytest.mark.parametrize("code", [None, 123456, False, "１２３４５６"])
def test_optional_code(state, code):
    phone = client()
    web = client(setup.LOCAL, core.TENANTS[0])
    data = start(phone)
    path = API + "requests/" + data["request_id"] + "/approve"
    response = web.post(path, json={"code": code})
    assert response.status_code == (200 if code is None else 409)
    assert poll(phone, data).json()["status"] == ("approved" if code is None else "rejected")


def test_missing_host_on_default_port(state):
    from fastapi import HTTPException, Request

    state.port = 80
    request = Request({"type": "http", "app": server.app, "client": (LAN, 1234),
                       "headers": [(b"origin", b"http://example.org")]})
    with pytest.raises(HTTPException) as e:
        pairing.decide(request, "unused", True)
    assert e.value.status_code == 403
