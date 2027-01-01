"""Stable per-tenant queue_owner, persistent instance_id, and Ed25519 challenge verification (SU-1783)."""
import json
import secrets
import shutil
import time

from starlette.testclient import TestClient

from alldayrec import addresses, core, db, discovery, pairing, server, server_identity, setup, tenant
from alldayrec import recorder_ownership_crypto as crypto
from test_isolation import make

LAN = str(addresses.LAN[0][7])


def test_client_config_returns_stable_queue_owner_and_instance_identity(tmp_path, monkeypatch):
    monkeypatch.setattr(tenant, "DATA_DIR", tmp_path)
    a = make(tmp_path, "alice", "tok-a")
    b = make(tmp_path, "bob", "tok-b")
    monkeypatch.setattr(core, "TENANTS", [a, b])

    ca = TestClient(server.app, headers={"Authorization": "Bearer tok-a"})
    cb = TestClient(server.app, headers={"Authorization": "Bearer tok-b"})

    cfg_a1 = ca.get("/api/client-config").json()
    cfg_b1 = cb.get("/api/client-config").json()

    assert cfg_a1["identity_version"] == 1
    assert cfg_a1["queue_owner"] == cfg_a1["account_uid"]
    assert cfg_a1["queue_owner"].startswith("qo_")
    assert cfg_b1["queue_owner"].startswith("qo_")
    assert cfg_a1["queue_owner"] != cfg_b1["queue_owner"]
    assert cfg_a1["instance_id"] == cfg_b1["instance_id"]
    assert cfg_a1["instance_id"].startswith("inst_")
    assert cfg_a1["server_verify_pub"] == cfg_b1["server_verify_pub"]
    assert len(crypto.b64url_decode(cfg_a1["server_verify_pub"], expected_len=32)) == 32
    assert set(cfg_a1["identity_capabilities"]) >= {"queue_owner", "verify_ed25519"}

    # Client-config.json can never spoof or override server-authoritative identity fields.
    (a.data / "client-config.json").write_text(json.dumps({
        "queue_owner": "qo_spoofed",
        "account_uid": "qo_spoofed",
        "instance_id": "inst_spoofed",
        "server_verify_pub": "spoofed",
        "identity_version": 999,
        "identity_capabilities": ["fake"],
    }))
    cfg_a2 = ca.get("/api/client-config").json()
    assert cfg_a2["queue_owner"] == cfg_a1["queue_owner"]
    assert cfg_a2["account_uid"] == cfg_a1["account_uid"]
    assert cfg_a2["instance_id"] == cfg_a1["instance_id"]
    assert cfg_a2["server_verify_pub"] == cfg_a1["server_verify_pub"]
    assert cfg_a2["identity_version"] == 1

    # Simulated restart / token rotation with the same tenant DB keeps the exact same queue_owner & instance_id.
    a_restarted = tenant.Tenant("alice", "tok-a-rotated", a.data, a.recordings)
    tenant.call(a_restarted, db.init)
    monkeypatch.setattr(core, "TENANTS", [a_restarted, b])
    ca_new = TestClient(server.app, headers={"Authorization": "Bearer tok-a-rotated"})
    cfg_a_after_restart = ca_new.get("/api/client-config").json()
    assert cfg_a_after_restart["queue_owner"] == cfg_a1["queue_owner"]
    assert cfg_a_after_restart["instance_id"] == cfg_a1["instance_id"]
    assert cfg_a_after_restart["server_verify_pub"] == cfg_a1["server_verify_pub"]

    # Deleting and recreating the same tenant ID with a fresh DB MUST generate a brand-new queue_owner.
    shutil.rmtree(a.data)
    a_recreated = make(tmp_path, "alice", "tok-a-recreated")
    monkeypatch.setattr(core, "TENANTS", [a_recreated, b])
    ca_recreated = TestClient(server.app, headers={"Authorization": "Bearer tok-a-recreated"})
    cfg_a_recreated = ca_recreated.get("/api/client-config").json()
    assert cfg_a_recreated["queue_owner"] != cfg_a1["queue_owner"]
    assert cfg_a_recreated["instance_id"] == cfg_a1["instance_id"]


def test_ed25519_address_change_verify_challenge(tmp_path, monkeypatch):
    monkeypatch.setattr(tenant, "DATA_DIR", tmp_path)
    a = make(tmp_path, "a", secrets.token_urlsafe())
    b = make(tmp_path, "b", secrets.token_urlsafe())
    monkeypatch.setattr(core, "TENANTS", [a, b])
    service = pairing.Pairing(discovery.identity(), setup.ANY, 8770)
    monkeypatch.setattr(server.app.state, "pairing", service, raising=False)

    authed = TestClient(server.app, base_url="http://127.0.0.1:8770", client=(LAN, 1234),
                        headers={"Authorization": "Bearer " + a.token})
    phone = TestClient(server.app, base_url="http://127.0.0.1:8770", client=(LAN, 1234))

    cfg = authed.get("/api/client-config").json()
    pub_bytes = crypto.b64url_decode(cfg["server_verify_pub"], expected_len=32)
    inst_id = cfg["instance_id"]

    nonce = secrets.token_urlsafe(24)
    before = int(time.time())
    r = phone.post("/api/pair/verify", json={
        "mode": "ed25519",
        "server_id": service.server_id,
        "instance_id": inst_id,
        "nonce": nonce,
    })
    after = int(time.time())
    assert r.status_code == 200
    assert r.headers["cache-control"] == "no-store"
    body = r.json()
    assert body["v"] == 2
    assert body["alg"] == "ed25519"
    assert body["server_id"] == service.server_id
    assert body["instance_id"] == inst_id
    assert body["nonce"] == nonce
    assert before - 1 <= body["ts"] <= after + 1
    assert a.token not in r.text and b.token not in r.text

    sig = crypto.b64url_decode(body["signature"], expected_len=64)
    msg = server_identity.verify_challenge_message(service.server_id, inst_id, nonce, body["ts"])
    assert crypto.ed25519_verify(pub_bytes, sig, msg)

    # Wrong nonce or tampered server_id/instance_id fails signature verification.
    wrong_msg = server_identity.verify_challenge_message(service.server_id, inst_id, nonce + "x", body["ts"])
    assert not crypto.ed25519_verify(pub_bytes, sig, wrong_msg)

    # Rejects mismatched server_id, mismatched instance_id, invalid nonce, invalid mode, and proxy headers.
    assert phone.post("/api/pair/verify", json={"mode": "ed25519", "server_id": "wrong", "nonce": nonce}).status_code == 404
    assert phone.post("/api/pair/verify", json={"mode": "ed25519", "server_id": service.server_id, "instance_id": "wrong", "nonce": nonce}).status_code == 404
    assert phone.post("/api/pair/verify", json={"mode": "ed25519", "server_id": service.server_id, "nonce": "short"}).status_code == 400
    assert phone.post("/api/pair/verify", json={"mode": "rsa", "server_id": service.server_id, "nonce": nonce}).status_code == 400
    assert phone.post("/api/pair/verify", json={"mode": "ed25519", "server_id": service.server_id, "nonce": nonce},
                      headers={"X-Forwarded-For": LAN}).status_code == 403

    # Pairing approval also returns instance_id, server_verify_pub, and queue_owner.
    req = phone.post("/api/pair/request", json={"device_name": "TestPhone"}).json()
    assert req["instance_id"] == inst_id
    assert req["server_verify_pub"] == cfg["server_verify_pub"]
    assert authed.post(f"/api/pair/requests/{req['request_id']}/approve", json={"code": req["code"]}).status_code == 200
    approved = phone.get(f"/api/pair/status/{req['request_id']}", headers={"X-Pair-Secret": req["poll_secret"]}).json()
    assert approved["status"] == "approved"
    assert approved["instance_id"] == inst_id
    assert approved["server_verify_pub"] == cfg["server_verify_pub"]
    assert approved["queue_owner"] == cfg["queue_owner"]

    # If reading identity fails transiently during poll, the approved pair code must NOT be consumed.
    req2 = phone.post("/api/pair/request", json={"device_name": "TestPhone2"}).json()
    assert authed.post(f"/api/pair/requests/{req2['request_id']}/approve", json={"code": req2["code"]}).status_code == 200
    orig_owner = server_identity.tenant_queue_owner
    monkeypatch.setattr(server_identity, "tenant_queue_owner", lambda: (_ for _ in ()).throw(RuntimeError("transient db error")))
    try:
        try:
            phone.get(f"/api/pair/status/{req2['request_id']}", headers={"X-Pair-Secret": req2["poll_secret"]})
        except RuntimeError:
            pass
    finally:
        monkeypatch.setattr(server_identity, "tenant_queue_owner", orig_owner)
    recovered = phone.get(f"/api/pair/status/{req2['request_id']}", headers={"X-Pair-Secret": req2["poll_secret"]}).json()
    assert recovered["status"] == "approved"
    assert recovered["queue_owner"] == cfg["queue_owner"]
