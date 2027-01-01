"""Offline recorder certificate issuance and protocol interoperability (docs/PROTOCOLS.md §9)."""
from __future__ import annotations

from collections.abc import Mapping
from concurrent.futures import ThreadPoolExecutor
import json
import runpy
from pathlib import Path
import sqlite3
import stat
import sys
import threading
from typing import Any

import pytest
from starlette.requests import HTTPConnection
from starlette.testclient import TestClient

from alldayrec import auth, core, db, recorder_ownership_crypto as crypto, server, setup, tenant
from test_isolation import make

CERT_PATH = "/api/recorder-ownership/certificate"
V2_PATH = Path(__file__).resolve().parents[1] / "docs" / "test-vectors" / "tenant_cert_auth_v2.json"


class FakeClock:
    def __init__(self, start: int = 1800000000) -> None:
        self.t = start

    def __call__(self) -> int:
        return self.t

    def advance(self, seconds: int) -> int:
        self.t += seconds
        return self.t


class MultiUserProvider(auth.BaseAuthProvider):
    """Test AuthProvider modeling multiple subjects within one tenant, upload creds, cookie auth, and revocation."""

    def __init__(self) -> None:
        self.tokens: dict[str, dict[str, Any]] = {}

    def register(self, tok: str, **spec: Any) -> None:
        self.tokens[tok] = spec

    async def authenticate(self, conn: HTTPConnection, scope: Mapping[str, Any]):
        hdr = conn.headers.get("authorization", "")
        bearer = hdr[7:] if len(hdr) > 7 and hdr[:7].lower() == "bearer " else ""
        cookie = conn.cookies.get("session") or ""
        via = "bearer" if bearer else ("cookie" if cookie else "")
        tok = bearer or cookie
        spec = self.tokens.get(tok)
        if spec is None:
            return None
        extras = dict(spec.get("extras", {}))
        extras.setdefault("via", via)
        return auth.AuthResult(
            tenant=spec["tenant"],
            scopes=spec.get("scopes", frozenset({auth.SCOPE_FULL})),
            subject=spec.get("subject"),
            token_kind=spec.get("token_kind", "session"),
            extras=extras,
        )


@pytest.fixture
def env(tmp_path, monkeypatch):
    clock = FakeClock(1800000000)
    a = make(tmp_path, "a", "ta")
    b = make(tmp_path, "b", "tb")
    monkeypatch.setattr(core, "TENANTS", [a, b])
    db_path = tmp_path / "recorder_ownership.db"
    monkeypatch.setattr(server.app.state, "recorder_ownership_db", db_path, raising=False)
    monkeypatch.setattr(server.app.state, "recorder_ownership_clock", clock, raising=False)
    monkeypatch.delenv("RECORDER_OWNERSHIP_INSTANCE_ID", raising=False)
    client_a = TestClient(server.app, headers={"Authorization": "Bearer ta"})
    client_b = TestClient(server.app, headers={"Authorization": "Bearer tb"})
    return {
        "tmp": tmp_path,
        "clock": clock,
        "a": a,
        "b": b,
        "db_path": db_path,
        "client_a": client_a,
        "client_b": client_b,
    }


def _cfg(client: TestClient) -> dict[str, Any]:
    r = client.get("/api/client-config")
    assert r.status_code == 200, r.text
    return r.json()["recorder_ownership"]


def test_client_config_only_advertises_v2(env, monkeypatch):
    (env["a"].data / "client-config.json").write_text(json.dumps({
        "recorder_ownership": {"protocol_versions": [1], "tenant_uid": "forged", "issuer_key": "forged"},
    }))
    monkeypatch.setenv("RECORDER_OWNERSHIP_ISSUER_KEY", "obsolete")
    block = _cfg(env["client_a"])
    uid = tenant.call(env["a"], db.kv, "recorder_ownership:tenant_uid")
    assert crypto.is_valid_id(block["instance_id"])
    assert block == {
        "ownership_version": 1, "permissions": ["use"],
        "instance_id": _cfg(env["client_b"])["instance_id"], "tenant_uid": uid,
        "protocol_versions": [2], "certificate_endpoint": CERT_PATH,
    }
    with sqlite3.connect(env["db_path"]) as c:
        tables = {row[0] for row in c.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        assert tables == {"instance_meta", "tenant_registry"}


def test_pairing_before_database_init_keeps_the_same_identity(env, monkeypatch):
    t = tenant.Tenant("new", "ta", env["tmp"] / "new", env["tmp"] / "new")
    monkeypatch.setattr(core, "TENANTS", [t])
    assert not t.db.exists()
    config = _cfg(env["client_a"])
    tenant.call(t, db.init)
    assert _cfg(env["client_a"]) == config
    assert tenant.call(t, db.kv, "recorder_ownership:tenant_uid") == config["tenant_uid"]


def test_existing_tables_and_obsolete_key_are_untouched_on_startup(env):
    # Seed a pre-upgrade directory, including a device table without newer columns.
    old_key = env["tmp"] / "recorder_ownership_issuer.key"
    old_key.write_bytes(b"obsolete")
    with sqlite3.connect(env["db_path"]) as c:
        c.executescript("""
            CREATE TABLE instance_meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO instance_meta VALUES ('instance_id', 'existing');
            CREATE TABLE devices(device_ref TEXT PRIMARY KEY);
            INSERT INTO devices VALUES ('saved');
            CREATE TABLE leases(device_ref TEXT PRIMARY KEY);
            INSERT INTO leases VALUES ('saved');
        """)
    t = env["a"]
    with sqlite3.connect(t.db) as c:
        c.executescript("""
            CREATE TABLE recorder_ownership_records(device_ref TEXT PRIMARY KEY);
            INSERT INTO recorder_ownership_records VALUES ('saved');
        """)
    tenant.call(t, db.init)
    client = env["client_a"]
    config = _cfg(client)
    assert config["instance_id"] == "existing" and config["protocol_versions"] == [2]
    phone = crypto.generate_ed25519_keypair()[1]
    data = {"phone_pub": crypto.b64url_encode(phone)}
    response = client.post(CERT_PATH, json=data)
    assert response.status_code == 200
    cert = crypto.verify_certificate(crypto.b64url_decode(response.json()["cert"]), now=env["clock"]())
    assert cert.phone_pub == phone and cert.tenant_id_hash == crypto.sha256(config["tenant_uid"].encode())
    db.checkpoint_and_close(t)
    tenant.call(t, db.init)
    assert client.post(CERT_PATH, json=data).json() == response.json()
    with sqlite3.connect(env["db_path"]) as c:
        assert c.execute("SELECT * FROM devices").fetchall() == [("saved",)]
        assert c.execute("SELECT * FROM leases").fetchall() == [("saved",)]
    with sqlite3.connect(t.db) as c:
        assert c.execute("SELECT * FROM recorder_ownership_records").fetchall() == [("saved",)]
    assert old_key.read_bytes() == b"obsolete"


def test_disabled_and_loopback_cannot_issue(env, monkeypatch):
    data = {"phone_pub": crypto.b64url_encode(crypto.generate_ed25519_keypair()[1])}
    env["a"].ownership_mode = "disabled"
    assert "recorder_ownership" not in env["client_a"].get("/api/client-config").json()
    assert env["client_a"].post(CERT_PATH, json=data).status_code == 403
    monkeypatch.setattr(core, "TENANTS", [make(env["tmp"], "local", "")])
    assert TestClient(server.app).post(CERT_PATH, json=data).status_code == 401


def test_rebuilt_same_name_tenant_gets_new_tenant_uid(tmp_path, monkeypatch):
    db_path = tmp_path / "recorder_ownership.db"
    monkeypatch.setattr(server.app.state, "recorder_ownership_db", db_path, raising=False)

    t1 = make(tmp_path / "v1", "alice", "tok1")
    monkeypatch.setattr(core, "TENANTS", [t1])
    uid1 = _cfg(TestClient(server.app, headers={"Authorization": "Bearer tok1"}))["tenant_uid"]

    # Recreating a tenant with the same id="alice" in a fresh store MUST mint a new tenant_uid.
    t2 = make(tmp_path / "v2", "alice", "tok2")
    monkeypatch.setattr(core, "TENANTS", [t2])
    uid2 = _cfg(TestClient(server.app, headers={"Authorization": "Bearer tok2"}))["tenant_uid"]

    assert uid1 != uid2
    assert crypto.is_valid_id(uid1) and crypto.is_valid_id(uid2)


def test_certificate_concurrent_issuance_and_isolation(env, caplog):
    phones = [crypto.generate_ed25519_keypair()[1] for _ in range(4)]
    barrier = threading.Barrier(len(phones))

    def issue(phone):
        client = TestClient(server.app, headers={"Authorization": "Bearer ta"})
        barrier.wait(timeout=10)
        return client.post(CERT_PATH, json={"phone_pub": crypto.b64url_encode(phone)})

    with ThreadPoolExecutor(max_workers=len(phones)) as pool:
        responses = list(pool.map(issue, phones))
    uid = _cfg(env["client_a"])["tenant_uid"]
    digest = crypto.sha256(uid.encode())
    roots = env["tmp"] / "recorder_ownership.db.roots"
    path, = roots.glob("*.key")
    if sys.platform != "win32":
        assert stat.S_IMODE(roots.stat().st_mode) == 0o700
        assert stat.S_IMODE(path.stat().st_mode) == 0o600
    public = crypto.public_from_private(crypto.load_private_key_file(path))
    now = env["clock"]()
    for phone, response in zip(phones, responses):
        assert response.status_code == 200 and response.headers["cache-control"] == "no-store"
        body = response.json()
        raw = crypto.b64url_decode(body["cert"], expected_len=177)
        parsed = crypto.verify_certificate(raw, now=now)
        assert parsed.anchor == (digest, public) and parsed.phone_pub == phone
        assert body == {
            "ok": True, "protocol_version": 2, "cert_version": 1,
            "tenant_id": uid, "tenant_id_hash": crypto.b64url_encode(digest),
            "tenant_root_pub": crypto.b64url_encode(public), "phone_pub": crypto.b64url_encode(phone),
            "issued_at": now, "expires_at": now + 3153600000, "cert": crypto.b64url_encode(raw),
        }
        assert parsed.issued_at == now and parsed.expires_at == body["expires_at"]
    leaked = path.read_text().strip() in caplog.text
    assert not leaked

    data = {"phone_pub": crypto.b64url_encode(phones[0])}
    env["clock"].advance(1)
    if sys.platform != "win32":
        roots.chmod(0o755)
    again = env["client_a"].post(CERT_PATH, json=data).json()
    if sys.platform != "win32":
        assert stat.S_IMODE(roots.stat().st_mode) == 0o700
    assert again["tenant_root_pub"] == body["tenant_root_pub"] and again["issued_at"] == now + 1
    other = env["client_b"].post(CERT_PATH, json=data).json()
    assert other["tenant_id"] == _cfg(env["client_b"])["tenant_uid"] != uid
    assert other["tenant_root_pub"] != again["tenant_root_pub"]
    assert other["tenant_id_hash"] != again["tenant_id_hash"]
    assert len(list(roots.glob("*.key"))) == 2

    # Missing, corrupt or replaced key files cannot silently change a recorder's anchor.
    path.rename(path.with_suffix(".saved"))
    for replacement in (None, "invalid", crypto.b64url_encode(crypto.generate_ed25519_keypair()[0])):
        if replacement is not None:
            setup.private_write(path, replacement)
        response = env["client_a"].post(CERT_PATH, json=data)
        assert response.status_code == 503 and response.json()["reason"] == "unavailable"
        assert response.headers["cache-control"] == "no-store"
        assert path.exists() == (replacement is not None)
        assert env["client_b"].post(CERT_PATH, json=data).json() == other


def test_certificate_requires_use_and_canonical_phone_key(env):
    client = env["client_a"]
    phone = crypto.b64url_encode(crypto.generate_ed25519_keypair()[1])
    data = {"phone_pub": phone}
    anon = TestClient(server.app)
    assert anon.post(CERT_PATH, json=data).status_code == 401
    assert anon.post(CERT_PATH, json=data, headers={"Cookie": "token=ta"}).status_code == 401
    invalid = [None, 1, False, [], {}, "", " " + phone, phone + "=", "+" + phone[1:],
               phone[:-1] + "B", phone[:-1], phone + "A", "A" * 43, crypto.b64url_encode(b"\xff" * 32),
               crypto.b64url_encode((2).to_bytes(32, "little"))]
    for value in invalid:
        response = client.post(CERT_PATH, json={"phone_pub": value})
        assert response.status_code == 400 and response.json()["reason"] == "invalid_request"
    for body in ({}, {**data, "tenant_id": "other"}, {**data, "expires_at": 42}):
        assert client.post(CERT_PATH, json=body).status_code == 400
    provider = MultiUserProvider()
    provider.register("manager", tenant=env["a"], subject="admin", extras={"permissions": ["manage"]})
    provider.register("upload", tenant=env["a"], subject="upload", token_kind="upload")
    provider.register("link", tenant=env["a"], subject="link", token_kind="mcp")
    provider.register("missing", tenant=env["a"])
    provider.register("revoked", tenant=env["a"], subject="user", extras={"ownership_permissions": []})
    uid = _cfg(client)["tenant_uid"]
    provider.register("collision", tenant=env["b"], subject="peer", extras={"tenant_uid": uid})
    old = auth.set_provider(provider)
    try:
        for credential in ("manager", "upload", "link", "missing", "revoked", "collision"):
            response = anon.post(CERT_PATH, json=data, headers={"Authorization": "Bearer " + credential})
            assert response.status_code == 403
            assert response.headers["cache-control"] == "no-store"
    finally:
        auth.set_provider(old)
    assert not (env["tmp"] / "recorder_ownership.db.roots").exists()


def test_provider_issues_only_for_authenticated_tenant(env):
    provider = MultiUserProvider()
    provider.register("session", tenant=env["a"], subject="user", extras={"permissions": ["use"]})
    client = TestClient(server.app, headers={"Authorization": "Bearer session"})
    data = {"phone_pub": crypto.b64url_encode(crypto.generate_ed25519_keypair()[1])}
    expected = _cfg(env["client_a"])["tenant_uid"]
    old = auth.set_provider(provider)
    try:
        assert _cfg(client)["tenant_uid"] == expected
        response = client.post(CERT_PATH, json=data)
        assert response.status_code == 200 and response.json()["tenant_id"] == expected
        cookie = TestClient(server.app, cookies={"session": "session"})
        assert cookie.post(CERT_PATH, json=data).status_code == 401
    finally:
        auth.set_provider(old)


def test_v2_certificate_vectors_and_expiry():
    vec = json.loads(V2_PATH.read_text())
    generator = runpy.run_path(str(V2_PATH.with_name("generate_tenant_cert_auth_v2.py")))
    assert generator["generate"]() == vec
    assert vec["protocol_version"] == 2 and vec["cert_version"] == 1
    assert vec["expires_at"] == vec["issued_at"] + 3153600000
    now = vec["issued_at"]
    for device in vec["phones"].values():
        tenant_info = vec["tenants"][device["tenant"]]
        raw = bytes.fromhex(device["cert"])
        assert len(raw) == 177
        parsed = crypto.verify_certificate(raw, now=now)
        root = generator["fixture_key"]("root/" + device["tenant"]).private_bytes_raw()
        assert crypto.issue_certificate(root, tenant_info["tenant_id"], parsed.phone_pub, now) == raw
        assert parsed.phone_pub.hex() == device["phone_pub"]
        assert parsed.tenant_id_hash.hex() == tenant_info["tenant_id_hash"]
        assert parsed.tenant_root_pub.hex() == tenant_info["tenant_root_pub"]
        assert parsed == crypto.verify_certificate(raw, now=vec["expires_at"] - 1)
        for outside in (now - 1, vec["expires_at"]):
            with pytest.raises(crypto.WireError):
                crypto.verify_certificate(raw, now=outside)
    for cert in vec["invalid_certificates"].values():
        with pytest.raises(crypto.WireError):
            crypto.verify_certificate(bytes.fromhex(cert), now=now)


def test_v2_handshake_vectors():
    vec = json.loads(V2_PATH.read_text())
    generator = runpy.run_path(str(V2_PATH.with_name("generate_tenant_cert_auth_v2.py")))
    assert len(vec["cases"]) == 7
    for group in vec["cases"].values():
        for trace in group:
            _verify_v2_trace(vec, trace, generator["fixture_key"])


def test_v2_both_proofs_bind_the_same_certificate():
    vec = json.loads(V2_PATH.read_text())
    now = vec["issued_at"]
    trace = next(t for t in vec["cases"]["invalid_proof"] if t["name"] == "replace_cert")
    assert trace["state"] == 2 and trace["anchor"] == "A"
    assert trace["messages"][-1]["body"] == "0503"
    _, challenge, proof, _ = (bytes.fromhex(m["body"]) for m in trace["messages"])
    old_cert, signature = crypto.decode_v2_message(3, proof)
    new_cert = bytes.fromhex(trace["signed_cert"])
    assert old_cert.hex() == vec["phones"]["A1"]["cert"]
    assert new_cert.hex() == vec["phones"]["A1_prime"]["cert"]
    old = crypto.verify_certificate(old_cert, now=now)
    new = crypto.verify_cert_proof(new_cert + signature, challenge, now=now)
    assert old.phone_pub == new.phone_pub and old.tenant_id_hash == new.tenant_id_hash
    assert old.tenant_root_pub != new.tenant_root_pub
    with pytest.raises(crypto.WireError, match="invalid phone proof"):
        crypto.verify_cert_proof(proof, challenge, now=now)

    # Hold CHALLENGE, READY and phone key fixed. Only the certificate changes.
    valid = next(t for t in vec["cases"]["wipe"] if t["name"] == "new_root")
    _, challenge, proof, ready, secure, _ = (bytes.fromhex(m["body"]) for m in valid["messages"])
    verified = crypto.verify_cert_proof(proof, challenge, now=now)
    crypto.verify_prove_secure(secure, verified, challenge, ready)
    with pytest.raises(crypto.WireError, match="invalid secure proof"):
        crypto.verify_prove_secure(secure, old, challenge, ready)


def _verify_v2_trace(vec, trace, fixture_key):
    messages = trace["messages"]
    bodies = {}
    for message in messages:
        kind = message["type"]
        raw = bytes.fromhex(message["body"])
        fields = crypto.decode_v2_message(kind, raw)
        assert crypto.encode_v2_message(kind, *fields) == raw
        frames = [bytes.fromhex(frame) for frame in message["frames"]]
        assert all(len(frame) <= 20 for frame in frames)
        assert crypto.encode_v2_frames(kind, raw) == frames
        assert crypto.decode_v2_frames(frames, expected_type=kind) == raw
        bodies[kind] = raw
    assert bodies[1] == b"\0" and bodies[2][:2] == bytes([1, trace["state"]])
    phone = vec["phones"][trace["phone"]]
    signing_key = fixture_key("phone/" + phone["device"]).private_bytes_raw()
    cert = bytes.fromhex(phone["cert"])
    challenge = bodies[2]
    signed = bytes.fromhex(trace["signed_challenge"]) if "signed_challenge" in trace else challenge
    signed_cert = bytes.fromhex(trace.get("signed_cert", phone["cert"]))
    proof = crypto.make_cert_proof(signing_key, signed_cert, signed)
    if "signed_cert" in trace:
        proof = cert + proof[crypto.CERT_LEN:]
    assert proof == bodies[3]

    # Replay each transcript against the board's ORIGINAL challenge, ready and prior anchor.
    before = trace["anchor"]
    state = trace["state"]
    anchor = vec["tenants"][before] if before else None
    status, failed, erase, outcome = 0, None, None, None
    try:
        parsed = crypto.verify_cert_proof(bodies[3], challenge, now=vec["issued_at"])
    except crypto.WireError:
        status, failed = 5, 3
    else:
        same = anchor is not None and parsed.anchor == (
            bytes.fromhex(anchor["tenant_id_hash"]), bytes.fromhex(anchor["tenant_root_pub"])
        )
        if state == 1 and not same:
            status, failed = 8, 3
        else:
            erase = int(state == 2 and not same)
            assert bodies[4][0] == erase
            ready = bytes.fromhex(trace["signed_ready"]) if "signed_ready" in trace else bodies[4]
            assert crypto.make_prove_secure(signing_key, cert, challenge, ready) == bodies[5]
            try:
                crypto.verify_prove_secure(bodies[5], parsed, challenge, bodies[4])
            except crypto.WireError:
                status, failed = 5, 5
            else:
                outcome = {0: 1, 1: 0, 2: 2 + erase}[state]

    order = [1, 2, 3] if failed == 3 else [1, 2, 3, 4, 5]
    assert [m["type"] for m in messages] == order + [7 if failed else 6]
    assert messages[-1]["body"] == bytes([status, failed if failed else outcome]).hex()
    assert trace["expected"] == {
        "status": status, "failed_type": failed, "outcome": outcome,
        "state": state if failed else 1, "anchor": before if failed else phone["tenant"],
        "pairing_allowed": failed != 3, "business_allowed": failed is None,
        "erase_required": erase, "wipe_completed": outcome == 3,
    }


def test_v2_strict_frames_and_flags():
    frames = crypto.encode_v2_frames(3, bytes(241))
    assert len(frames) == 18
    for bad in (frames[:-1], frames[1:], frames + frames[:1], frames[:1] + frames,
                [b"\x01" + frames[0][1:], *frames[1:]], [frames[0][:-1], *frames[1:]]):
        with pytest.raises(crypto.WireError):
            crypto.decode_v2_frames(bad, expected_type=3)
    with pytest.raises(crypto.WireError):
        crypto.decode_v2_frames(frames, expected_type=2)
    for kind, fields in [(1, (1,)), (2, (1, 3, bytes(32))), (4, (0, bytes(31))),
                         (4, (2, bytes(32))), (6, (1, 0)), (7, (0, 3))]:
        with pytest.raises(crypto.WireError):
            crypto.encode_v2_message(kind, *fields)
    assert crypto.encode_v2_message(7, 12, 5) == b"\x0c\x05"
