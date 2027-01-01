"""Comprehensive tests for docs/PROTOCOLS.md §7 & §9 recorder ownership, 300s leases, admin CLI, and vectors."""
from __future__ import annotations

from collections.abc import Mapping
from concurrent.futures import ThreadPoolExecutor
import json
import os
import runpy
from pathlib import Path
import sqlite3
import stat
import subprocess
import sys
import threading
import time
from typing import Any

import pytest
from starlette.requests import HTTPConnection
from starlette.testclient import TestClient

from alldayrec import auth, core, db, recorder_ownership as ro, recorder_ownership_crypto as crypto, server, setup, tenant
from test_isolation import make, snapshot

VECTORS_PATH = Path(__file__).resolve().parent.parent / "docs" / "test-vectors" / "recorder_ownership_v1.json"
BOARD_LR = "LR-R2C-A1B2"
BOARD_LR2 = "LR-N6-2022-C3D4"
BOARD_BEAN = "D3200-5678"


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
    monkeypatch.setattr(server.app.state, "recorder_ownership_issuer_key", None, raising=False)
    monkeypatch.setattr(server.app.state, "recorder_ownership_issuer_key_path", tmp_path / "issuer.key", raising=False)
    monkeypatch.delenv("RECORDER_OWNERSHIP_ISSUER_KEY", raising=False)
    monkeypatch.delenv("RECORDER_OWNERSHIP_ISSUER_KEY_PATH", raising=False)
    monkeypatch.delenv("RECORDER_OWNERSHIP_INSTANCE_ID", raising=False)
    store = ro.OwnershipStore(db_path, app_state=server.app.state, clock=clock)
    client_a = TestClient(server.app, headers={"Authorization": "Bearer ta"})
    client_b = TestClient(server.app, headers={"Authorization": "Bearer tb"})
    return {
        "tmp": tmp_path,
        "clock": clock,
        "a": a,
        "b": b,
        "db_path": db_path,
        "store": store,
        "client_a": client_a,
        "client_b": client_b,
    }


def _cfg(client: TestClient) -> dict[str, Any]:
    r = client.get("/api/client-config")
    assert r.status_code == 200, r.text
    return r.json()["recorder_ownership"]


def _common(cfg: dict[str, Any], install_id: str, session_id: str, request_id: str | None = None) -> dict[str, Any]:
    return {
        "ownership_version": 1,
        "instance_id": cfg["instance_id"],
        "tenant_uid": cfg["tenant_uid"],
        "subject_id": cfg["subject_id"],
        "install_id": install_id,
        "session_id": session_id,
        "request_id": request_id or crypto.random_id16(),
    }


def _claim_legacy(client: TestClient, store: ro.OwnershipStore, cfg: dict[str, Any], *, family: str, name: str, install_id: str, session_id: str) -> dict[str, Any]:
    info = store.admin_init_legacy(
        family=family,
        device_name=name,
        authorize_tenant_uid=cfg["tenant_uid"],
        authorize_subject_id=cfg["subject_id"],
    )
    req_id = crypto.random_id16()
    r1 = client.post("/api/recorder-ownership/claim", json={
        **_common(cfg, install_id, session_id, req_id),
        "family": family, "device_name": name, "device_ref": info["device_ref"],
        "hardware_id": None, "owner_epoch": 0, "confirmed": True,
    })
    assert r1.status_code == 200, r1.text
    lease_id = r1.json()["lease_id"]
    r2 = client.post("/api/recorder-ownership/commit", json={
        **_common(cfg, install_id, session_id, req_id),
        "family": family, "device_name": name, "device_ref": info["device_ref"],
        "hardware_id": None, "owner_epoch": 0, "lease_id": lease_id, "action": "claim", "outcome": "ok",
    })
    assert r2.status_code == 200, r2.text
    assert r2.json()["decision"] == "committed"
    return r2.json()["record"]


# --- 1. GET /api/client-config capability block, identity persistence, shared tenant, and auth provider ---

def test_client_config_capability_and_non_override(env, monkeypatch):
    client_a, a = env["client_a"], env["a"]
    # Tenant client-config.json MUST NOT be able to forge or override recorder_ownership.
    (a.data / "client-config.json").write_text(json.dumps({
        "recorder_ownership": {
            "ownership_version": 99,
            "instance_id": "forged_inst",
            "tenant_uid": "forged_ten",
            "subject_id": "forged_sub",
            "permissions": ["use", "manage"],
            "protocol_versions": [1],
            "issuer_key": "forged",
        }
    }))
    block = _cfg(client_a)
    assert block["ownership_version"] == 1
    assert block["instance_id"] != "forged_inst" and crypto.is_valid_id(block["instance_id"])
    assert block["tenant_uid"] != "forged_ten" and crypto.is_valid_id(block["tenant_uid"])
    assert block["subject_id"] != "forged_sub" and crypto.is_valid_id(block["subject_id"])
    assert block["credential_id"] is None
    assert block["permissions"] == ["use", "manage"]
    assert block["protocol_versions"] == [2]
    assert block["certificate_endpoint"] == "/api/recorder-ownership/certificate"
    assert "issuer_key" not in block

    # Enabling issuer exposes protocol_versions=[1, 2] and unpadded base64url 32 B issuer_key.
    priv, pub = crypto.generate_ed25519_keypair()
    server.app.state.recorder_ownership_issuer_key = priv
    block2 = _cfg(client_a)
    assert block2["protocol_versions"] == [1, 2]
    assert block2["issuer_key"] == crypto.b64url_encode(pub)
    assert "=" not in block2["issuer_key"]
    assert crypto.b64url_encode(priv) not in json.dumps(block2)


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


def test_shared_tenant_and_disabled_subject_modes(tmp_path, monkeypatch):
    db_path = tmp_path / "recorder_ownership.db"
    monkeypatch.setattr(server.app.state, "recorder_ownership_db", db_path, raising=False)

    shared_t = tenant.from_config({
        "id": "family", "token": "tsh", "data": tmp_path / "fam", "recordings": tmp_path / "fam",
        "ownership_mode": "shared",
    })
    shared_t.data.mkdir(parents=True)
    tenant.call(shared_t, db.init)

    disabled_t = tenant.from_config({
        "id": "unmapped", "token": "tdis", "data": tmp_path / "dis", "recordings": tmp_path / "dis",
        "ownership_mode": "disabled",
    })
    disabled_t.data.mkdir(parents=True)
    tenant.call(disabled_t, db.init)

    monkeypatch.setattr(core, "TENANTS", [shared_t, disabled_t])

    # Shared tenant token MUST NOT default to manage permission.
    shared_client = TestClient(server.app, headers={"Authorization": "Bearer tsh"})
    shared_cfg = _cfg(shared_client)
    assert shared_cfg["permissions"] == ["use"]
    assert shared_cfg["subject_id"].startswith("shared_")

    # Disabled / unresolvable subject omits recorder_ownership on client-config and rejects ownership ops.
    dis_client = TestClient(server.app, headers={"Authorization": "Bearer tdis"})
    assert "recorder_ownership" not in dis_client.get("/api/client-config").json()
    r = dis_client.post("/api/recorder-ownership/query", json={})
    assert r.status_code == 403 and r.json() == {"decision": "deny", "reason": "forbidden", "request_id": None}
    assert r.headers.get("cache-control") == "no-store"


# --- 2. Strict auth, transport, JSON types, and headers ---

def test_auth_transport_and_strict_json_validation(env, monkeypatch):
    client_a, a = env["client_a"], env["a"]
    cfg = _cfg(client_a)
    inst, sess = crypto.random_id16(), crypto.random_id16()
    req_id = crypto.random_id16()
    valid_query = {
        **_common(cfg, inst, sess, req_id),
        "family": "lr", "device_name": BOARD_LR, "device_ref": None, "hardware_id": None,
    }

    # Unauthenticated -> 401 JSON deny with no-store
    anon = TestClient(server.app)
    r = anon.post("/api/recorder-ownership/query", json=valid_query)
    assert r.status_code == 401 and r.json()["reason"] == "unauthenticated"
    assert r.headers.get("cache-control") == "no-store"

    # Cookie-only auth -> rejected (401)
    r = anon.post("/api/recorder-ownership/query", json=valid_query, headers={"Cookie": "token=ta"})
    assert r.status_code == 401 and r.json()["reason"] == "unauthenticated"

    # ?token= MUST NOT 303 redirect -> rejected (401)
    r = anon.post("/api/recorder-ownership/query?token=ta", json=valid_query, follow_redirects=False)
    assert r.status_code == 401 and r.json()["reason"] == "unauthenticated"

    # Upload-only AuthProvider credential -> rejected (403) and omits recorder_ownership on client-config
    prov = MultiUserProvider()
    prov.register("up-tok", tenant=a, subject="u1", scopes=frozenset({auth.SCOPE_UPLOAD}), token_kind="upload")
    prov.register("no-sub-tok", tenant=a, subject=None, scopes=frozenset({auth.SCOPE_FULL}))
    prov.register("cookie-only", tenant=a, subject="u1", scopes=frozenset({auth.SCOPE_FULL}))
    old_prov = auth.set_provider(prov)
    try:
        up_client = TestClient(server.app, headers={"Authorization": "Bearer up-tok"})
        assert "recorder_ownership" not in up_client.get("/api/client-config").json()
        r = up_client.post("/api/recorder-ownership/query", json=valid_query)
        assert r.status_code == 403 and r.json()["reason"] == "forbidden"

        nosub_client = TestClient(server.app, headers={"Authorization": "Bearer no-sub-tok"})
        assert "recorder_ownership" not in nosub_client.get("/api/client-config").json()
        r = nosub_client.post("/api/recorder-ownership/query", json=valid_query)
        assert r.status_code == 403 and r.json()["reason"] == "forbidden"

        r = anon.post("/api/recorder-ownership/query", json=valid_query, headers={"Cookie": "session=cookie-only"})
        assert r.status_code == 401 and r.json()["reason"] == "unauthenticated"
    finally:
        auth.set_provider(old_prov)

    # Strict JSON validation: bool, float, string ints rejected; unsupported version -> 501
    for bad_ver in (True, False, 1.0, "1", None):
        r = client_a.post("/api/recorder-ownership/query", json={**valid_query, "ownership_version": bad_ver})
        assert r.status_code == 400 and r.json() == {"decision": "deny", "reason": "invalid_request", "request_id": req_id}
        assert r.headers.get("cache-control") == "no-store"

    r = client_a.post("/api/recorder-ownership/query", json={**valid_query, "ownership_version": 2})
    assert r.status_code == 501 and r.json() == {"decision": "deny", "reason": "unsupported_version", "request_id": req_id}

    # Padded or non-canonical Base64url IDs rejected; unparseable request_id echoes null
    r = client_a.post("/api/recorder-ownership/query", json={**valid_query, "request_id": "AAAAAAAAAAAAAAAAAAAAAA=="})
    assert r.status_code == 400 and r.json() == {"decision": "deny", "reason": "invalid_request", "request_id": None}

    r = client_a.post("/api/recorder-ownership/query", json={**valid_query, "install_id": "AAAAAAAAAAAAAAAAAAAAAB"})
    assert r.status_code == 400 and r.json()["reason"] == "invalid_request"

    # Spoofed tenant_uid / subject_id / instance_id -> 403 forbidden
    for field in ("instance_id", "tenant_uid", "subject_id"):
        r = client_a.post("/api/recorder-ownership/query", json={**valid_query, field: "other_valid_id"})
        assert r.status_code == 403 and r.json() == {"decision": "deny", "reason": "forbidden", "request_id": req_id}

    # Strict bool/int checks on owner_epoch
    for bad_epoch in (True, False, 0.0, "0", -1, 1 << 32):
        r = client_a.post("/api/recorder-ownership/claim", json={
            **_common(cfg, inst, sess), "family": "lr", "device_name": BOARD_LR,
            "device_ref": "dev_x", "hardware_id": None, "owner_epoch": bad_epoch, "confirmed": True,
        })
        assert r.status_code == 400 and r.json()["reason"] == "invalid_request"


# --- 3. 5 query states, unknown != claimable, shared_with_me omits owner_subject, zero cross-tenant leak ---

def test_five_query_states_permissions_and_isolation(env):
    client_a, client_b, store, a, b = env["client_a"], env["client_b"], env["store"], env["a"], env["b"]
    cfg_a = _cfg(client_a)
    cfg_b = _cfg(client_b)
    inst_a, sess_a = crypto.random_id16(), crypto.random_id16()
    inst_b, sess_b = crypto.random_id16(), crypto.random_id16()

    # 1) Unrecorded board -> unknown (NOT unowned / NOT claimable!)
    r = client_a.post("/api/recorder-ownership/query", json={
        **_common(cfg_a, inst_a, sess_a),
        "family": "lr", "device_name": BOARD_LR, "device_ref": None, "hardware_id": None,
    })
    assert r.status_code == 200 and r.json()["state"] == "unknown" and r.json()["record"] is None
    assert r.headers.get("cache-control") == "no-store"

    # 2) Admin initializes unowned legacy board WITHOUT claim auth -> unowned, claim denied
    info = store.admin_init_legacy(family="lr", device_name=BOARD_LR)
    ref = info["device_ref"]
    q_unowned = client_a.post("/api/recorder-ownership/query", json={
        **_common(cfg_a, inst_a, sess_a),
        "family": "lr", "device_name": BOARD_LR, "device_ref": None, "hardware_id": None,
    }).json()
    assert q_unowned["state"] == "unowned"
    assert q_unowned["record"]["owner_subject"] is None
    assert q_unowned["record"]["device_ref"] == ref

    r_no_auth = client_a.post("/api/recorder-ownership/claim", json={
        **_common(cfg_a, inst_a, sess_a),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 0, "confirmed": True,
    })
    assert r_no_auth.status_code == 403 and r_no_auth.json()["reason"] == "forbidden"

    # 3) Admin authorizes A, A claims -> owned_by_me; B sees owned_by_other with record=null (zero leak)
    b_before = snapshot(b)
    store.admin_authorize_claim(device_ref=ref, owner_epoch=0, target_tenant_uid=cfg_a["tenant_uid"], target_subject_id=cfg_a["subject_id"])
    req_claim = crypto.random_id16()
    lease_id = client_a.post("/api/recorder-ownership/claim", json={
        **_common(cfg_a, inst_a, sess_a, req_claim),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 0, "confirmed": True,
    }).json()["lease_id"]
    commit_res = client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst_a, sess_a, req_claim),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 0, "lease_id": lease_id, "action": "claim", "outcome": "ok",
    }).json()
    assert commit_res["state"] == "owned_by_me"
    assert commit_res["record"]["owner_epoch"] == 1
    assert commit_res["record"]["owner_subject"] == {
        "instance_id": cfg_a["instance_id"], "tenant_uid": cfg_a["tenant_uid"], "subject_id": cfg_a["subject_id"],
    }
    assert snapshot(b) == b_before  # B's store completely untouched

    q_b = client_b.post("/api/recorder-ownership/query", json={
        **_common(cfg_b, inst_b, sess_b),
        "family": "lr", "device_name": BOARD_LR, "device_ref": None, "hardware_id": None,
    }).json()
    assert q_b["state"] == "owned_by_other" and q_b["record"] is None
    assert cfg_a["tenant_uid"] not in json.dumps(q_b) and cfg_a["subject_id"] not in json.dumps(q_b)

    # 4) Same-tenant sharing: use and manage do NOT imply each other; shared_with_me omits owner_subject
    prov = MultiUserProvider()
    prov.register("owner-manage-only", tenant=a, subject=cfg_a["subject_id"], extras={"permissions": ["manage"], "credential_id": "cred_m"})
    prov.register("owner-use-only", tenant=a, subject=cfg_a["subject_id"], extras={"permissions": ["use"], "credential_id": "cred_u"})
    prov.register("peer-use", tenant=a, subject="peer_sub_1", extras={"permissions": ["use"], "credential_id": "cred_p1"})
    prov.register("peer-manage-no-use", tenant=a, subject="peer_sub_2", extras={"permissions": ["manage"], "credential_id": "cred_p2"})
    prov.register("peer-both", tenant=a, subject="peer_sub_3", extras={"permissions": ["use", "manage"], "credential_id": "cred_p3"})
    old_prov = auth.set_provider(prov)
    try:
        c_owner_m = TestClient(server.app, headers={"Authorization": "Bearer owner-manage-only"})
        c_owner_u = TestClient(server.app, headers={"Authorization": "Bearer owner-use-only"})
        c_peer_u = TestClient(server.app, headers={"Authorization": "Bearer peer-use"})
        c_peer_m = TestClient(server.app, headers={"Authorization": "Bearer peer-manage-no-use"})
        c_peer_b = TestClient(server.app, headers={"Authorization": "Bearer peer-both"})

        # Owner with manage-only CAN share, CANNOT connect
        cfg_om = _cfg(c_owner_m)
        assert cfg_om["credential_id"] == "cred_m" and cfg_om["permissions"] == ["manage"]
        r_conn_fail = c_owner_m.post("/api/recorder-ownership/lease", json={
            **_common(cfg_om, inst_a, sess_a),
            "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
            "hardware_id": None, "owner_epoch": 1, "action": "connect",
        })
        assert r_conn_fail.status_code == 403 and r_conn_fail.json()["reason"] == "forbidden"

        # Owner with use-only CANNOT share
        cfg_ou = _cfg(c_owner_u)
        r_share_fail = c_owner_u.post("/api/recorder-ownership/share", json={
            **_common(cfg_ou, inst_a, sess_a),
            "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
            "hardware_id": None, "owner_epoch": 1, "shared_scope": "tenant",
        })
        assert r_share_fail.status_code == 403 and r_share_fail.json()["reason"] == "forbidden"

        # Owner with manage enables tenant sharing (epoch stays 1)
        r_share = c_owner_m.post("/api/recorder-ownership/share", json={
            **_common(cfg_om, inst_a, sess_a),
            "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
            "hardware_id": None, "owner_epoch": 1, "shared_scope": "tenant",
        })
        assert r_share.status_code == 200 and r_share.json()["record"]["shared_scope"] == "tenant"
        assert r_share.json()["record"]["owner_epoch"] == 1

        # Peer with use sees shared_with_me and owner_subject is OMITTED
        cfg_pu = _cfg(c_peer_u)
        q_pu = c_peer_u.post("/api/recorder-ownership/query", json={
            **_common(cfg_pu, crypto.random_id16(), crypto.random_id16()),
            "family": "lr", "device_name": BOARD_LR, "device_ref": ref, "hardware_id": None,
        }).json()
        assert q_pu["state"] == "shared_with_me"
        assert "owner_subject" not in q_pu["record"]

        # Peer with manage ONLY (no use) sees owned_by_other with record=null
        cfg_pm = _cfg(c_peer_m)
        q_pm = c_peer_m.post("/api/recorder-ownership/query", json={
            **_common(cfg_pm, crypto.random_id16(), crypto.random_id16()),
            "family": "lr", "device_name": BOARD_LR, "device_ref": ref, "hardware_id": None,
        }).json()
        assert q_pm["state"] == "owned_by_other" and q_pm["record"] is None

        # Peer with use+manage STILL cannot share or release (not the owner!)
        cfg_pb = _cfg(c_peer_b)
        r_peer_share = c_peer_b.post("/api/recorder-ownership/share", json={
            **_common(cfg_pb, crypto.random_id16(), crypto.random_id16()),
            "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
            "hardware_id": None, "owner_epoch": 1, "shared_scope": "private",
        })
        assert r_peer_share.status_code == 403 and r_peer_share.json()["reason"] == "forbidden"
    finally:
        auth.set_provider(old_prov)


# --- 4. Concurrent lease race, renew, close, board_clear, result, revocation, D3200 ---

def test_concurrency_handoff_renew_board_clear_and_result(env):
    client_a, store, clock = env["client_a"], env["store"], env["clock"]
    cfg_a = _cfg(client_a)
    inst1, sess1 = crypto.random_id16(), crypto.random_id16()
    inst2, sess2 = crypto.random_id16(), crypto.random_id16()
    rec = _claim_legacy(client_a, store, cfg_a, family="lr", name=BOARD_LR, install_id=inst1, session_id=sess1)
    ref = rec["device_ref"]

    # Concurrent race: 8 parallel connect attempts across different sessions -> strictly 1 permitted, 7 busy
    def try_connect(i: int):
        c = TestClient(server.app, headers={"Authorization": "Bearer ta"})
        return c.post("/api/recorder-ownership/lease", json={
            **_common(cfg_a, crypto.random_id16(), crypto.random_id16()),
            "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
            "hardware_id": None, "owner_epoch": 1, "action": "connect",
        })

    with ThreadPoolExecutor(max_workers=8) as pool:
        results = list(pool.map(try_connect, range(8)))
    wins = [r for r in results if r.status_code == 200]
    busies = [r for r in results if r.status_code == 409 and r.json()["reason"] == "busy"]
    assert len(wins) == 1 and len(busies) == 7

    # Advance 300s so the winning uncommitted connect lease expires cleanly
    clock.advance(300)

    # Phone 1 connects and commits
    req_c1 = crypto.random_id16()
    l1_resp = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst1, sess1, req_c1),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "connect",
    }).json()
    l1 = l1_resp["lease_id"]
    assert l1_resp["expires_at"] == l1_resp["server_time"] + 300

    assert client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst1, sess1, req_c1),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l1, "action": "connect", "outcome": "ok",
    }).status_code == 200

    # Phone 2 blocked while Phone 1 holds active committed lease
    assert client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst2, sess2),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "connect",
    }).status_code == 409

    # Phone 1 renews at t+180s (120s remaining), then cancels renew -> original lease still active
    clock.advance(180)
    req_ren_cancel = crypto.random_id16()
    ren_cancel = client_a.post("/api/recorder-ownership/renew", json={
        **_common(cfg_a, inst1, sess1, req_ren_cancel),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l1,
    }).json()
    assert ren_cancel["action"] == "renew" and ren_cancel["expires_at"] == clock.t + 300
    assert client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst1, sess1, req_ren_cancel),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": ren_cancel["lease_id"],
        "action": "renew", "outcome": "cancelled",
    }).json()["decision"] == "cancelled"

    # Phone 1 renews again and commits -> replaces l1
    req_ren = crypto.random_id16()
    l2 = client_a.post("/api/recorder-ownership/renew", json={
        **_common(cfg_a, inst1, sess1, req_ren),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l1,
    }).json()["lease_id"]
    assert client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst1, sess1, req_ren),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l2, "action": "renew", "outcome": "ok",
    }).json()["decision"] == "committed"

    # Same principal + same install with a NEW session_id can call result without transferring lease
    new_sess1 = crypto.random_id16()
    res_check = client_a.post("/api/recorder-ownership/result", json=_common(cfg_a, inst1, new_sess1, req_ren))
    assert res_check.status_code == 200 and res_check.json()["decision"] == "committed"
    assert "lease_id" not in res_check.json() and "grant" not in res_check.json()

    # Attempting close from new_sess1 MUST fail (lease NOT transferred!)
    assert client_a.post("/api/recorder-ownership/close", json={
        **_common(cfg_a, inst1, new_sess1, req_ren),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l2, "action": "renew",
    }).status_code == 409

    # Cross-install or cross-principal result -> 404 request_not_found
    assert client_a.post("/api/recorder-ownership/result", json=_common(cfg_a, inst2, sess2, req_ren)).status_code == 404
    cfg_b = _cfg(env["client_b"])
    assert env["client_b"].post("/api/recorder-ownership/result", json=_common(cfg_b, inst1, sess1, req_ren)).status_code == 404

    # board_clear within active renew session -> closes l2 on commit, preserves ownership & epoch=1
    req_bc = crypto.random_id16()
    l_bc = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst1, sess1, req_bc),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "board_clear",
        "confirmed": True, "previous_lease_id": l2,
    }).json()["lease_id"]
    # Legacy board_clear MUST reject unilateral client cancelled -> 409 verify_required
    r_bc_cancel = client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst1, sess1, req_bc),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l_bc, "action": "board_clear", "outcome": "cancelled",
    })
    assert r_bc_cancel.status_code == 409 and r_bc_cancel.json()["reason"] == "verify_required"

    r_bc_ok = client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst1, sess1, req_bc),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l_bc, "action": "board_clear", "outcome": "ok",
    })
    assert r_bc_ok.status_code == 200 and r_bc_ok.json()["record"]["owner_epoch"] == 1
    assert r_bc_ok.json()["state"] == "owned_by_me"

    # Now l2 is closed -> Phone 2 can immediately connect and close
    req_c2 = crypto.random_id16()
    l3 = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst2, sess2, req_c2),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "connect",
    }).json()["lease_id"]
    assert client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst2, sess2, req_c2),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l3, "action": "connect", "outcome": "ok",
    }).status_code == 200
    assert client_a.post("/api/recorder-ownership/close", json={
        **_common(cfg_a, inst2, sess2, req_c2),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l3, "action": "connect",
    }).json()["decision"] == "ok"
    assert client_a.post("/api/recorder-ownership/result", json=_common(cfg_a, inst2, sess2, req_c2)).json()["decision"] == "ok"

    # D3200 (bean) rejects board_clear
    bean_rec = _claim_legacy(client_a, store, cfg_a, family="bean", name=BOARD_BEAN, install_id=inst1, session_id=sess1)
    bean_req = crypto.random_id16()
    bean_l = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst1, sess1, bean_req),
        "family": "bean", "device_name": BOARD_BEAN, "device_ref": bean_rec["device_ref"],
        "hardware_id": None, "owner_epoch": 1, "action": "connect",
    }).json()["lease_id"]
    client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst1, sess1, bean_req),
        "family": "bean", "device_name": BOARD_BEAN, "device_ref": bean_rec["device_ref"],
        "hardware_id": None, "owner_epoch": 1, "lease_id": bean_l, "action": "connect", "outcome": "ok",
    })
    assert client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst1, sess1),
        "family": "bean", "device_name": BOARD_BEAN, "device_ref": bean_rec["device_ref"],
        "hardware_id": None, "owner_epoch": 1, "action": "board_clear", "confirmed": True, "previous_lease_id": bean_l,
    }).status_code == 400


def test_revocation_blocks_renew_but_preserves_exclusion_until_expiry(env):
    a, store, clock = env["a"], env["store"], env["clock"]
    cfg_a = _cfg(env["client_a"])
    inst1, sess1 = crypto.random_id16(), crypto.random_id16()
    rec = _claim_legacy(env["client_a"], store, cfg_a, family="lr", name=BOARD_LR, install_id=inst1, session_id=sess1)
    ref = rec["device_ref"]

    prov = MultiUserProvider()
    prov.register("u-tok", tenant=a, subject=cfg_a["subject_id"], extras={"permissions": ["use", "manage"]})
    old_prov = auth.set_provider(prov)
    try:
        c = TestClient(server.app, headers={"Authorization": "Bearer u-tok"})
        cfg_u = _cfg(c)
        req1 = crypto.random_id16()
        l1 = c.post("/api/recorder-ownership/lease", json={
            **_common(cfg_u, inst1, sess1, req1),
            "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
            "hardware_id": None, "owner_epoch": 1, "action": "connect",
        }).json()["lease_id"]
        c.post("/api/recorder-ownership/commit", json={
            **_common(cfg_u, inst1, sess1, req1),
            "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
            "hardware_id": None, "owner_epoch": 1, "lease_id": l1, "action": "connect", "outcome": "ok",
        })

        # Revoke 'use' permission mid-session -> renew is forbidden, yet exclusion holds until expiry
        prov.register("u-tok", tenant=a, subject=cfg_a["subject_id"], extras={"permissions": ["manage"]})
        r_ren = c.post("/api/recorder-ownership/renew", json={
            **_common(cfg_u, inst1, sess1),
            "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
            "hardware_id": None, "owner_epoch": 1, "lease_id": l1,
        })
        assert r_ren.status_code == 403 and r_ren.json()["reason"] == "forbidden"

        # Another call (e.g. share) still sees busy until l1 expires
        r_share = c.post("/api/recorder-ownership/share", json={
            **_common(cfg_u, inst1, sess1),
            "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
            "hardware_id": None, "owner_epoch": 1, "shared_scope": "tenant",
        })
        assert r_share.status_code == 409 and r_share.json()["reason"] == "busy"

        # After 300s expiry, exclusion releases cleanly
        clock.advance(300)
        r_share2 = c.post("/api/recorder-ownership/share", json={
            **_common(cfg_u, inst1, sess1),
            "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
            "hardware_id": None, "owner_epoch": 1, "shared_scope": "tenant",
        })
        assert r_share2.status_code == 200
    finally:
        auth.set_provider(old_prov)


# --- 5. Idempotency, conflicts, terminal immutability, restart persistence ---

def test_idempotency_conflicts_and_restart_persistence(env):
    client_a, store, clock = env["client_a"], env["store"], env["clock"]
    cfg_a = _cfg(client_a)
    inst, sess = crypto.random_id16(), crypto.random_id16()
    info = store.admin_init_legacy(
        family="lr", device_name=BOARD_LR,
        authorize_tenant_uid=cfg_a["tenant_uid"], authorize_subject_id=cfg_a["subject_id"],
    )
    ref = info["device_ref"]

    req_id = crypto.random_id16()
    claim_body = {
        **_common(cfg_a, inst, sess, req_id),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 0, "confirmed": True,
    }
    first = client_a.post("/api/recorder-ownership/claim", json=claim_body).json()
    clock.advance(45)
    # Same-content retry returns exact same lease_id and original expires_at (no extension!)
    retry = client_a.post("/api/recorder-ownership/claim", json=claim_body).json()
    assert retry == first

    # Reusing request_id with different session or different op -> 409 request_conflict
    assert client_a.post("/api/recorder-ownership/claim", json={**claim_body, "session_id": crypto.random_id16()}).status_code == 409
    assert client_a.post("/api/recorder-ownership/share", json={
        **_common(cfg_a, inst, sess, req_id),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 0, "shared_scope": "tenant",
    }).status_code == 409

    # Commit ok, then retry same ok -> idempotent without bumping epoch twice; different outcome -> 409
    commit_body = {
        **_common(cfg_a, inst, sess, req_id),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 0, "lease_id": first["lease_id"],
        "action": "claim", "outcome": "ok",
    }
    c1 = client_a.post("/api/recorder-ownership/commit", json=commit_body).json()
    assert c1["record"]["owner_epoch"] == 1
    c2 = client_a.post("/api/recorder-ownership/commit", json=commit_body).json()
    assert c2 == c1
    c_conflict = client_a.post("/api/recorder-ownership/commit", json={**commit_body, "outcome": "cancelled"})
    assert c_conflict.status_code == 409 and c_conflict.json()["reason"] == "request_conflict"

    # Simulate restart: fresh OwnershipStore pointing to same SQLite file preserves all records and idempotency
    fresh_store = ro.OwnershipStore(env["db_path"], app_state=server.app.state, clock=clock)
    assert fresh_store.instance_id() == cfg_a["instance_id"]
    devices = fresh_store.admin_list_devices()
    assert len(devices) == 1 and devices[0]["owner_epoch"] == 1 and devices[0]["owner_tenant_uid"] == cfg_a["tenant_uid"]


# --- 6. uncertain freeze, index mismatch freeze, and admin resolution ---

def test_uncertain_freeze_persists_past_expiry_and_admin_resolves(env):
    client_a, client_b, store, clock = env["client_a"], env["client_b"], env["store"], env["clock"]
    cfg_a, cfg_b = _cfg(client_a), _cfg(client_b)
    inst, sess = crypto.random_id16(), crypto.random_id16()
    rec = _claim_legacy(client_a, store, cfg_a, family="lr", name=BOARD_LR, install_id=inst, session_id=sess)
    ref = rec["device_ref"]

    # Connect + commit, then start board_clear and let it expire without commit -> freezes as uncertain!
    req_c = crypto.random_id16()
    l_c = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst, sess, req_c),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "connect",
    }).json()["lease_id"]
    client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst, sess, req_c),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l_c, "action": "connect", "outcome": "ok",
    })
    req_bc = crypto.random_id16()
    client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst, sess, req_bc),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "board_clear",
        "confirmed": True, "previous_lease_id": l_c,
    })

    # Advance well past expiry -> MUST stay frozen uncertain, NEVER open to next tenant!
    clock.advance(10000)
    q = client_a.post("/api/recorder-ownership/query", json={
        **_common(cfg_a, inst, sess),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref, "hardware_id": None,
    }).json()
    assert q["state"] == "unknown" and q["record"] is None
    res = client_a.post("/api/recorder-ownership/result", json=_common(cfg_a, inst, sess, req_bc)).json()
    assert res["decision"] == "uncertain" and res["reason"] == "verify_required" and res["state"] == "unknown"

    # Both owner and other tenant are blocked by verify_required
    r_blocked = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst, sess),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "connect",
    })
    assert r_blocked.status_code == 409 and r_blocked.json()["reason"] == "verify_required"
    assert client_b.post("/api/recorder-ownership/claim", json={
        **_common(cfg_b, crypto.random_id16(), crypto.random_id16()),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "confirmed": True,
    }).status_code == 409

    # Admin resolves uncertain as complete -> device unfreezes, result reflects committed
    resolved = store.admin_resolve_uncertain(device_ref=ref, resolution="complete")
    assert resolved["lease_status"] == "committed" and resolved["frozen_reason"] is None
    res_after = client_a.post("/api/recorder-ownership/result", json=_common(cfg_a, inst, sess, req_bc)).json()
    assert res_after["decision"] == "committed" and res_after["state"] == "owned_by_me"


def test_index_vs_tenant_record_mismatch_freezes_flow(env):
    client_a, a, store = env["client_a"], env["a"], env["store"]
    cfg_a = _cfg(client_a)
    inst, sess = crypto.random_id16(), crypto.random_id16()
    rec = _claim_legacy(client_a, store, cfg_a, family="lr", name=BOARD_LR, install_id=inst, session_id=sess)
    ref = rec["device_ref"]

    # Corrupt tenant's local recorder_ownership_records row to simulate drift
    def tamper():
        with db.tx() as c:
            c.execute("UPDATE recorder_ownership_records SET owner_epoch = 999 WHERE device_ref = ?", (ref,))
    tenant.call(a, tamper)

    q = client_a.post("/api/recorder-ownership/query", json={
        **_common(cfg_a, inst, sess),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref, "hardware_id": None,
    }).json()
    assert q["state"] == "unknown" and q["record"] is None

    r = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst, sess),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "connect",
    })
    assert r.status_code == 409 and r.json()["reason"] == "verify_required"

    # Admin reconciles index -> tenant DB synced and flow restored
    store.admin_reconcile_index(device_ref=ref, owner_tenant_db=a.db)
    q2 = client_a.post("/api/recorder-ownership/query", json={
        **_common(cfg_a, inst, sess),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref, "hardware_id": None,
    }).json()
    assert q2["state"] == "owned_by_me" and q2["record"]["owner_epoch"] == 1


# --- 7. Transfer review invalidation and A -> B -> A lifecycle ---

def test_transfer_review_invalidation_and_a_to_b_to_a(env):
    client_a, client_b, store, a, b = env["client_a"], env["client_b"], env["store"], env["a"], env["b"]
    cfg_a, cfg_b = _cfg(client_a), _cfg(client_b)
    inst_a, sess_a = crypto.random_id16(), crypto.random_id16()
    inst_b, sess_b = crypto.random_id16(), crypto.random_id16()

    # A claims (epoch 0 -> 1)
    rec = _claim_legacy(client_a, store, cfg_a, family="lr", name=BOARD_LR, install_id=inst_a, session_id=sess_a)
    ref = rec["device_ref"]

    # Release without admin transfer review -> 409 verify_required
    r_norev = client_a.post("/api/recorder-ownership/release", json={
        **_common(cfg_a, inst_a, sess_a),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "confirmed": True, "media": "cleared",
    })
    assert r_norev.status_code == 409 and r_norev.json()["reason"] == "verify_required"

    # Admin records transfer review, then a new usage lease happens -> review is AUTOMATICALLY invalidated!
    store.admin_record_transfer_review(device_ref=ref, owner_epoch=1, media="cleared")
    req_use = crypto.random_id16()
    l_use = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst_a, sess_a, req_use),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "connect",
    }).json()["lease_id"]
    client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst_a, sess_a, req_use),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l_use, "action": "connect", "outcome": "ok",
    })
    client_a.post("/api/recorder-ownership/close", json={
        **_common(cfg_a, inst_a, sess_a, req_use),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l_use, "action": "connect",
    })
    r_invalidated = client_a.post("/api/recorder-ownership/release", json={
        **_common(cfg_a, inst_a, sess_a),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "confirmed": True, "media": "cleared",
    })
    assert r_invalidated.status_code == 409 and r_invalidated.json()["reason"] == "verify_required"

    # Re-record transfer review (replaced), release A (epoch 1 -> 2)
    store.admin_record_transfer_review(device_ref=ref, owner_epoch=1, media="replaced")
    req_rel_a = crypto.random_id16()
    l_rel_a = client_a.post("/api/recorder-ownership/release", json={
        **_common(cfg_a, inst_a, sess_a, req_rel_a),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "confirmed": True, "media": "replaced",
    }).json()["lease_id"]
    rel_a = client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst_a, sess_a, req_rel_a),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l_rel_a, "action": "release", "outcome": "ok",
    }).json()
    assert rel_a["state"] == "unowned" and rel_a["record"]["owner_epoch"] == 2

    # B claims (epoch 2 -> 3); A's store stays untouched while B operates!
    a_snap = snapshot(a)
    store.admin_authorize_claim(device_ref=ref, owner_epoch=2, target_tenant_uid=cfg_b["tenant_uid"], target_subject_id=cfg_b["subject_id"])
    req_cb = crypto.random_id16()
    l_cb = client_b.post("/api/recorder-ownership/claim", json={
        **_common(cfg_b, inst_b, sess_b, req_cb),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 2, "confirmed": True,
    }).json()["lease_id"]
    cb = client_b.post("/api/recorder-ownership/commit", json={
        **_common(cfg_b, inst_b, sess_b, req_cb),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 2, "lease_id": l_cb, "action": "claim", "outcome": "ok",
    }).json()
    assert cb["state"] == "owned_by_me" and cb["record"]["owner_epoch"] == 3
    assert snapshot(a) == a_snap

    # During B's ownership, A sees owned_by_other and stale epoch=1 fails
    qa_mid = client_a.post("/api/recorder-ownership/query", json={
        **_common(cfg_a, inst_a, sess_a),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref, "hardware_id": None,
    }).json()
    assert qa_mid["state"] == "owned_by_other" and qa_mid["record"] is None

    # B releases (epoch 3 -> 4), A re-claims (epoch 4 -> 5)
    store.admin_record_transfer_review(device_ref=ref, owner_epoch=3, media="cleared")
    req_rel_b = crypto.random_id16()
    l_rel_b = client_b.post("/api/recorder-ownership/release", json={
        **_common(cfg_b, inst_b, sess_b, req_rel_b),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 3, "confirmed": True, "media": "cleared",
    }).json()["lease_id"]
    client_b.post("/api/recorder-ownership/commit", json={
        **_common(cfg_b, inst_b, sess_b, req_rel_b),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 3, "lease_id": l_rel_b, "action": "release", "outcome": "ok",
    })

    store.admin_authorize_claim(device_ref=ref, owner_epoch=4, target_tenant_uid=cfg_a["tenant_uid"], target_subject_id=cfg_a["subject_id"])
    req_ca2 = crypto.random_id16()
    l_ca2 = client_a.post("/api/recorder-ownership/claim", json={
        **_common(cfg_a, inst_a, sess_a, req_ca2),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 4, "confirmed": True,
    }).json()["lease_id"]
    ca2 = client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst_a, sess_a, req_ca2),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 4, "lease_id": l_ca2, "action": "claim", "outcome": "ok",
    }).json()
    assert ca2["state"] == "owned_by_me" and ca2["record"]["owner_epoch"] == 5

    # Stale A epoch=1 request is strictly rejected with 409 stale_epoch
    r_stale = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst_a, sess_a),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "connect",
    })
    assert r_stale.status_code == 409 and r_stale.json()["reason"] == "stale_epoch"


# --- 8. §9 Managed LR full lifecycle, deterministic test vectors, negative fault injections, in-place upgrade ---

def test_deterministic_vectors_framing_and_http_e2e(env, monkeypatch):
    vec = json.loads(VECTORS_PATH.read_text(encoding="utf-8"))
    issuer_priv = bytes.fromhex(vec["keys"]["issuer"]["seed_hex"])
    issuer_pub = bytes.fromhex(vec["keys"]["issuer"]["public_key_hex"])
    board_pub = bytes.fromhex(vec["keys"]["board"]["public_key_hex"])
    phone_pub = bytes.fromhex(vec["keys"]["phone"]["public_key_hex"])
    dev_key_id = bytes.fromhex(vec["keys"]["board"]["device_key_id_hex"])
    hardware_id = vec["keys"]["board"]["hardware_id"]
    board_key_b64 = vec["keys"]["board"]["board_key"]

    assert crypto.public_from_private(issuer_priv) == issuer_pub
    assert crypto.device_key_id(board_pub) == dev_key_id
    assert crypto.b64url_encode(issuer_pub) == vec["keys"]["issuer"]["issuer_key"]

    # Verify ERROR frame vector
    err_vec = vec["error_frame_vector"]
    err_frames = [bytes.fromhex(h) for h in err_vec["frames_hex"]]
    assert len(err_frames) == 1
    assert crypto.decode_frames(err_frames, expected_type=crypto.MSG_ERROR) == (crypto.MSG_ERROR, bytes.fromhex(err_vec["body_hex"]))

    # Verify all 10 negative framing error vectors fail cleanly
    for bad in vec["negative_vectors"]["framing_errors"]:
        frames = [bytes.fromhex(h) for h in bad["frames_hex"]]
        with pytest.raises(crypto.WireError):
            crypto.decode_frames(frames)

    # Set up managed board on real server with issuer disabled first -> 503 unavailable
    client_a, store, clock = env["client_a"], env["store"], env["clock"]
    cfg_a_off = _cfg(client_a)
    assert cfg_a_off["protocol_versions"] == [2] and "issuer_key" not in cfg_a_off
    info = store.admin_init_managed(
        device_name=BOARD_LR2,
        board_key_b64=board_key_b64,
        owner_epoch=0,
        authorize_tenant_uid=cfg_a_off["tenant_uid"],
        authorize_subject_id=cfg_a_off["subject_id"],
    )
    ref = info["device_ref"]
    inst, sess = crypto.random_id16(), crypto.random_id16()

    r_unavail = client_a.post("/api/recorder-ownership/claim", json={
        **_common(cfg_a_off, inst, sess),
        "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
        "hardware_id": hardware_id, "owner_epoch": 0, "confirmed": True,
    })
    assert r_unavail.status_code == 503 and r_unavail.json()["reason"] == "unavailable"

    # Enable deterministic issuer key -> client-config advertises protocol_versions=[1, 2] + exact issuer_key
    server.app.state.recorder_ownership_issuer_key = issuer_priv
    cfg_a = _cfg(client_a)
    assert cfg_a["protocol_versions"] == [1, 2] and cfg_a["issuer_key"] == vec["keys"]["issuer"]["issuer_key"]

    # Replay ALL 7 deterministic positive handshakes (including release 1->2 + re-claim 2->3) through real HTTP!
    assert len(vec["positive_handshakes"]) == 7
    active_usage_lease_id: str | None = None
    active_usage_req_id: str | None = None
    active_usage_action: str | None = None

    for idx, hs in enumerate(vec["positive_handshakes"]):
        # Verify 20 B ATT framing for every message in the handshake
        for msg_type, body_key, frames_key in (
            (crypto.MSG_HELLO, "hello_hex", "hello_frames_hex"),
            (crypto.MSG_CHALLENGE, "challenge_hex", "challenge_frames_hex"),
            (crypto.MSG_GRANT, "grant_hex", "grant_frames_hex"),
            (crypto.MSG_READY, "ready_hex", "ready_frames_hex"),
            (crypto.MSG_PROVE, "prove_hex", "prove_frames_hex"),
            (crypto.MSG_RESULT, "result_hex", "result_frames_hex"),
        ):
            raw_body = bytes.fromhex(hs[body_key])
            frames = [bytes.fromhex(x) for x in hs[frames_key]]
            assert all(len(f) <= 20 for f in frames)
            assert [f.hex() for f in crypto.encode_frames(msg_type, raw_body)] == hs[frames_key]
            assert crypto.decode_frames(frames, expected_type=msg_type) == (msg_type, raw_body)

        # Verify phone PROVE signature locally
        crypto.verify_prove(bytes.fromhex(hs["prove_hex"]), bytes.fromhex(hs["ready_hex"]), phone_pub)

        action = hs["action"]
        req_id = hs["request_id_b64url"]
        epoch = hs["owner_epoch"]

        # Close previous usage lease before repair or release
        if action in ("repair", "release") and active_usage_lease_id is not None:
            r_close = client_a.post("/api/recorder-ownership/close", json={
                **_common(cfg_a, inst, sess, active_usage_req_id),
                "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
                "hardware_id": hardware_id, "owner_epoch": epoch,
                "lease_id": active_usage_lease_id, "action": active_usage_action,
            })
            assert r_close.status_code == 200, r_close.text
            active_usage_lease_id = None

        clock.t = hs["server_time"]

        if action == "claim":
            if epoch > 0:
                # Re-claim after release requires fresh on-site admin claim authorization for the new epoch (§9.1).
                store.admin_authorize_claim(
                    device_ref=ref, owner_epoch=epoch,
                    target_tenant_uid=cfg_a["tenant_uid"], target_subject_id=cfg_a["subject_id"],
                )
            r_res = client_a.post("/api/recorder-ownership/claim", json={
                **_common(cfg_a, inst, sess, req_id),
                "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
                "hardware_id": hardware_id, "owner_epoch": epoch, "confirmed": True,
            })
        elif action in ("connect", "repair"):
            r_res = client_a.post("/api/recorder-ownership/lease", json={
                **_common(cfg_a, inst, sess, req_id),
                "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
                "hardware_id": hardware_id, "owner_epoch": epoch, "action": action,
            })
        elif action == "renew":
            assert active_usage_lease_id is not None
            r_res = client_a.post("/api/recorder-ownership/renew", json={
                **_common(cfg_a, inst, sess, req_id),
                "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
                "hardware_id": hardware_id, "owner_epoch": epoch, "lease_id": active_usage_lease_id,
            })
        elif action == "board_clear":
            assert active_usage_lease_id is not None
            r_res = client_a.post("/api/recorder-ownership/lease", json={
                **_common(cfg_a, inst, sess, req_id),
                "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
                "hardware_id": hardware_id, "owner_epoch": epoch, "action": "board_clear",
                "confirmed": True, "previous_lease_id": active_usage_lease_id,
            })
        elif action == "release":
            store.admin_record_transfer_review(device_ref=ref, owner_epoch=epoch, media="cleared")
            r_res = client_a.post("/api/recorder-ownership/release", json={
                **_common(cfg_a, inst, sess, req_id),
                "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
                "hardware_id": hardware_id, "owner_epoch": epoch, "confirmed": True, "media": "cleared",
            })
        else:
            raise AssertionError(action)

        assert r_res.status_code == 200, (action, r_res.text)
        lease_id = r_res.json()["lease_id"]
        assert r_res.json()["expires_at"] == hs["expires_at"]

        # Advance to grant_at and call POST /api/recorder-ownership/grant
        clock.t = hs["grant_at"]
        r_grant = client_a.post("/api/recorder-ownership/grant", json={
            **_common(cfg_a, inst, sess, req_id),
            "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
            "hardware_id": hardware_id, "owner_epoch": epoch,
            "lease_id": lease_id, "action": action,
            "hello": hs["hello_b64url"], "challenge": hs["challenge_b64url"],
        })
        assert r_grant.status_code == 200, (action, r_grant.text)
        gbody = r_grant.json()
        # Deterministic Ed25519 signature MUST match vector byte-for-byte, and board_key MUST be returned!
        assert gbody["grant"] == hs["grant_b64url"]
        assert gbody["board_key"] == board_key_b64
        assert gbody["min_protocol"] == 1

        # Idempotent grant retry returns exact same grant + board_key
        assert client_a.post("/api/recorder-ownership/grant", json={
            **_common(cfg_a, inst, sess, req_id),
            "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
            "hardware_id": hardware_id, "owner_epoch": epoch,
            "lease_id": lease_id, "action": action,
            "hello": hs["hello_b64url"], "challenge": hs["challenge_b64url"],
        }).json() == gbody

        # Granted managed claim/release/board_clear MUST reject unilateral client cancelled -> 409 verify_required
        if action in ("claim", "release", "board_clear"):
            r_no_cancel = client_a.post("/api/recorder-ownership/commit", json={
                **_common(cfg_a, inst, sess, req_id),
                "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
                "hardware_id": hardware_id, "owner_epoch": epoch,
                "lease_id": lease_id, "action": action, "outcome": "cancelled",
            })
            assert r_no_cancel.status_code == 409 and r_no_cancel.json()["reason"] == "verify_required"

        # Commit with signed RESULT from vector
        r_commit = client_a.post("/api/recorder-ownership/commit", json={
            **_common(cfg_a, inst, sess, req_id),
            "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
            "hardware_id": hardware_id, "owner_epoch": epoch,
            "lease_id": lease_id, "action": action, "outcome": "ok",
            "result": hs["result_b64url"],
        })
        assert r_commit.status_code == 200, (action, r_commit.text)
        cbody = r_commit.json()
        assert cbody["decision"] == "committed"
        assert cbody["record"]["owner_epoch"] == hs["expected_epoch_after"]

        if action in ("connect", "repair", "renew"):
            active_usage_lease_id = lease_id
            active_usage_req_id = req_id
            active_usage_action = action
        elif action == "board_clear":
            active_usage_lease_id = None

    # After release (1->2) and re-claim (2->3), device is owned_by_me at epoch 3 with min_protocol=1
    q_final = client_a.post("/api/recorder-ownership/query", json={
        **_common(cfg_a, inst, sess),
        "family": "lr", "device_name": BOARD_LR2, "device_ref": ref, "hardware_id": hardware_id,
    }).json()
    assert q_final["state"] == "owned_by_me" and q_final["record"]["owner_epoch"] == 3 and q_final["record"]["min_protocol"] == 1


def test_negative_managed_handshake_vectors_and_one_grant_per_lease(env, monkeypatch):
    vec = json.loads(VECTORS_PATH.read_text(encoding="utf-8"))
    issuer_priv = bytes.fromhex(vec["keys"]["issuer"]["seed_hex"])
    issuer_pub = bytes.fromhex(vec["keys"]["issuer"]["public_key_hex"])
    board_priv = bytes.fromhex(vec["keys"]["board"]["seed_hex"])
    board_pub = bytes.fromhex(vec["keys"]["board"]["public_key_hex"])
    phone_pub = bytes.fromhex(vec["keys"]["phone"]["public_key_hex"])
    dev_key_id = bytes.fromhex(vec["keys"]["board"]["device_key_id_hex"])
    hardware_id = vec["keys"]["board"]["hardware_id"]
    board_key_b64 = vec["keys"]["board"]["board_key"]

    server.app.state.recorder_ownership_issuer_key = issuer_priv
    client_a, store, clock = env["client_a"], env["store"], env["clock"]
    cfg_a = _cfg(client_a)
    inst, sess = crypto.random_id16(), crypto.random_id16()

    # Board-side negative checks from vector (bad_issuer_sig, bad_phone_sig)
    connect_hs = vec["positive_handshakes"][1]
    for err in vec["negative_vectors"]["handshake_errors"]:
        if err["case"] == "bad_issuer_sig":
            with pytest.raises(crypto.WireError):
                crypto.verify_grant(
                    bytes.fromhex(err["grant_hex"]), issuer_pub,
                    expected_action="connect", expected_request_id=bytes.fromhex(connect_hs["request_id_hex"]),
                    expected_device_key_id=dev_key_id, expected_epoch=1,
                    expected_transcript=bytes.fromhex(connect_hs["transcript_hex"]),
                )
        elif err["case"] == "bad_phone_sig":
            with pytest.raises(crypto.WireError):
                crypto.verify_prove(bytes.fromhex(err["prove_hex"]), bytes.fromhex(connect_hs["ready_hex"]), phone_pub)

    # Register board at epoch 1 as owned by A (via legacy claim + in-place upgrade!)
    rec = _claim_legacy(client_a, store, cfg_a, family="lr", name=BOARD_LR2, install_id=inst, session_id=sess)
    ref = rec["device_ref"]
    upgraded = store.admin_init_managed(
        device_name=BOARD_LR2, board_key_b64=board_key_b64,
        upgrade_device_ref=ref, owner_tenant_db=env["a"].db,
    )
    assert upgraded["identity_level"] == "verified" and upgraded["min_protocol"] == 1 and upgraded["owner_epoch"] == 1

    # Test challenge validation failures on /grant (bad_board_sig, wrong_device, stale_epoch, wrong caps, reserved bits)
    clock.t = connect_hs["server_time"]
    req_id = connect_hs["request_id_b64url"]
    lease_id = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst, sess, req_id),
        "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
        "hardware_id": hardware_id, "owner_epoch": 1, "action": "connect",
    }).json()["lease_id"]

    clock.t = connect_hs["grant_at"]
    for case_name in (
        "bad_board_sig", "wrong_device_key_id", "stale_owner_epoch",
        "wrong_capabilities_connect_on_unowned", "reserved_capability_bits",
    ):
        err = next(e for e in vec["negative_vectors"]["handshake_errors"] if e["case"] == case_name)
        r = client_a.post("/api/recorder-ownership/grant", json={
            **_common(cfg_a, inst, sess, req_id),
            "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
            "hardware_id": hardware_id, "owner_epoch": 1, "lease_id": lease_id, "action": "connect",
            "hello": connect_hs["hello_b64url"], "challenge": err["challenge_b64url"],
        })
        assert r.status_code == 422 and r.json()["reason"] == "invalid_proof", case_name

    # Issue the ONE valid grant on this lease
    r_ok = client_a.post("/api/recorder-ownership/grant", json={
        **_common(cfg_a, inst, sess, req_id),
        "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
        "hardware_id": hardware_id, "owner_epoch": 1, "lease_id": lease_id, "action": "connect",
        "hello": connect_hs["hello_b64url"], "challenge": connect_hs["challenge_b64url"],
    })
    assert r_ok.status_code == 200

    # Second DIFFERENT challenge on the same lease -> 409 request_conflict (1 grant per lease!)
    other_chal = crypto.make_challenge(board_priv, bytes.fromhex(connect_hs["hello_hex"]), owned=True, owner_epoch=1, nonce=bytes.fromhex("99" * 32))
    r_second = client_a.post("/api/recorder-ownership/grant", json={
        **_common(cfg_a, inst, sess, req_id),
        "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
        "hardware_id": hardware_id, "owner_epoch": 1, "lease_id": lease_id, "action": "connect",
        "hello": connect_hs["hello_b64url"], "challenge": crypto.b64url_encode(other_chal),
    })
    assert r_second.status_code == 409 and r_second.json()["reason"] == "request_conflict"

    # Negative commit RESULT checks (bad_result_sig, nonzero status, wrong epoch_after, wrong grant_hash, missing result)
    for case_name in ("bad_result_sig", "result_nonzero_status", "result_wrong_epoch_after", "result_wrong_grant_hash"):
        err = next(e for e in vec["negative_vectors"]["handshake_errors"] if e["case"] == case_name)
        r = client_a.post("/api/recorder-ownership/commit", json={
            **_common(cfg_a, inst, sess, req_id),
            "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
            "hardware_id": hardware_id, "owner_epoch": 1, "lease_id": lease_id, "action": "connect",
            "outcome": "ok", "result": err["result_b64url"],
        })
        assert r.status_code == 422 and r.json()["reason"] == "invalid_proof", case_name

    # Missing result on managed ok -> 422 invalid_proof
    assert client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst, sess, req_id),
        "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
        "hardware_id": hardware_id, "owner_epoch": 1, "lease_id": lease_id, "action": "connect", "outcome": "ok",
    }).status_code == 422

    # Cancel connect lease cleanly, then verify challenge nonce replay on a NEW lease -> 422 invalid_proof
    assert client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst, sess, req_id),
        "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
        "hardware_id": hardware_id, "owner_epoch": 1, "lease_id": lease_id, "action": "connect", "outcome": "cancelled",
    }).status_code == 200

    req_replay = crypto.random_id16()
    lease_replay_resp = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst, sess, req_replay),
        "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
        "hardware_id": hardware_id, "owner_epoch": 1, "action": "connect",
    }).json()
    lease_replay = lease_replay_resp["lease_id"]
    hello_replay = crypto.HelloMessage(1, crypto.b64url_decode(req_replay, expected_len=16), phone_pub).encode()
    replayed_nonce = bytes.fromhex(connect_hs["nonce_hex"])
    chal_replay = crypto.make_challenge(board_priv, hello_replay, owned=True, owner_epoch=1, nonce=replayed_nonce)
    r_replay = client_a.post("/api/recorder-ownership/grant", json={
        **_common(cfg_a, inst, sess, req_replay),
        "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
        "hardware_id": hardware_id, "owner_epoch": 1, "lease_id": lease_replay, "action": "connect",
        "hello": crypto.b64url_encode(hello_replay), "challenge": crypto.b64url_encode(chal_replay),
    })
    assert r_replay.status_code == 422 and r_replay.json()["reason"] == "invalid_proof"

    # ttl_s == 0 (grant_at == expires_at - 1) -> 410 lease_expired
    clock.t = lease_replay_resp["expires_at"] - 1
    fresh_chal = crypto.make_challenge(board_priv, hello_replay, owned=True, owner_epoch=1, nonce=bytes.fromhex("77" * 32))
    r_ttl0 = client_a.post("/api/recorder-ownership/grant", json={
        **_common(cfg_a, inst, sess, req_replay),
        "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
        "hardware_id": hardware_id, "owner_epoch": 1, "lease_id": lease_replay, "action": "connect",
        "hello": crypto.b64url_encode(hello_replay), "challenge": crypto.b64url_encode(fresh_chal),
    })
    assert r_ttl0.status_code == 410 and r_ttl0.json()["reason"] == "lease_expired"


def test_same_name_managed_collision_returns_unknown_without_ref(env):
    client_a, store = env["client_a"], env["store"]
    cfg_a = _cfg(client_a)
    _, pub1 = crypto.generate_ed25519_keypair()
    _, pub2 = crypto.generate_ed25519_keypair()
    d1 = store.admin_init_managed(device_name=BOARD_LR, board_key_b64=crypto.b64url_encode(pub1))
    d2 = store.admin_init_managed(device_name=BOARD_LR, board_key_b64=crypto.b64url_encode(pub2))

    # Ambiguous query by name only -> unknown
    q_ambig = client_a.post("/api/recorder-ownership/query", json={
        **_common(cfg_a, crypto.random_id16(), crypto.random_id16()),
        "family": "lr", "device_name": BOARD_LR, "device_ref": None, "hardware_id": None,
    }).json()
    assert q_ambig["state"] == "unknown" and q_ambig["record"] is None

    # Disambiguated by hardware_id -> exact record
    q1 = client_a.post("/api/recorder-ownership/query", json={
        **_common(cfg_a, crypto.random_id16(), crypto.random_id16()),
        "family": "lr", "device_name": BOARD_LR, "device_ref": None, "hardware_id": d1["hardware_id"],
    }).json()
    assert q1["state"] == "unowned" and q1["record"]["device_ref"] == d1["device_ref"]
    assert d1["device_ref"] != d2["device_ref"]


# --- 9. Trusted Local Admin CLI ---

def test_local_admin_cli_end_to_end(tmp_path, capsys, monkeypatch):
    db_path = tmp_path / "ownership.db"
    key_path = tmp_path / "recorder_ownership_issuer.key"
    monkeypatch.setenv("RECORDER_OWNERSHIP_ISSUER_KEY_PATH", str(key_path))

    # init-issuer creates 0600 file and prints public key only
    assert ro.cli(["--db", str(db_path), "init-issuer"]) == 0
    out_issuer = json.loads(capsys.readouterr().out)
    assert crypto.b64url_decode(out_issuer["issuer_key"], expected_len=32)
    assert key_path.is_file()
    if sys.platform != "win32":
        assert stat.S_IMODE(key_path.stat().st_mode) == 0o600
    assert key_path.read_text().strip() not in json.dumps(out_issuer)

    # init-legacy + authorize-claim + list + inspect
    assert ro.cli([
        "--db", str(db_path), "init-legacy",
        "--family", "lr", "--device-name", BOARD_LR, "--device-ref", "dev_cli_1",
        "--authorize-tenant-uid", "ten_cli_1", "--authorize-subject-id", "sub_cli_1",
    ]) == 0
    out_leg = json.loads(capsys.readouterr().out)
    assert out_leg["device_ref"] == "dev_cli_1" and out_leg["identity_level"] == "legacy"

    _, board_pub = crypto.generate_ed25519_keypair()
    assert ro.cli([
        "--db", str(db_path), "init-managed",
        "--device-name", BOARD_LR2, "--board-key", crypto.b64url_encode(board_pub),
        "--device-ref", "dev_cli_2",
    ]) == 0
    out_mgr = json.loads(capsys.readouterr().out)
    assert out_mgr["identity_level"] == "verified" and out_mgr["min_protocol"] == 1

    assert ro.cli(["--db", str(db_path), "list"]) == 0
    listed = json.loads(capsys.readouterr().out)
    assert {d["device_ref"] for d in listed["devices"]} == {"dev_cli_1", "dev_cli_2"}

    assert ro.cli(["--db", str(db_path), "inspect", "--device-ref", "dev_cli_1"]) == 0
    inspected = json.loads(capsys.readouterr().out)
    assert inspected["claim_authorization"]["target_tenant_uid"] == "ten_cli_1"


# --- 10. Rework regression tests (P1-1, P1-2, P1-3, P2-1) ---

def test_two_phase_projection_crash_recovery_and_block(env, monkeypatch):
    """P1-1: Crash between authoritative index commit and tenant live.db projection leaves a durable intent
    that blocks cross-tenant leakage, blocks half-completed reads if sync still fails, and auto-reconciles on recovery."""
    client_a, client_b, store, a = env["client_a"], env["client_b"], env["store"], env["a"]
    cfg_a, cfg_b = _cfg(client_a), _cfg(client_b)
    inst_a, sess_a = crypto.random_id16(), crypto.random_id16()
    info = store.admin_init_legacy(
        family="lr", device_name=BOARD_LR,
        authorize_tenant_uid=cfg_a["tenant_uid"], authorize_subject_id=cfg_a["subject_id"],
    )
    ref = info["device_ref"]

    req_claim = crypto.random_id16()
    lease_id = client_a.post("/api/recorder-ownership/claim", json={
        **_common(cfg_a, inst_a, sess_a, req_claim),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 0, "confirmed": True,
    }).json()["lease_id"]

    # Simulate crash right after Phase 1 commits to recorder_ownership.db, before Phase 2 writes tenant live.db.
    real_write = ro.OwnershipStore._write_tenant_record_db

    def fail_projection(self, tenant_db_path, rec):
        raise sqlite3.OperationalError("simulated crash during tenant projection")

    monkeypatch.setattr(ro.OwnershipStore, "_write_tenant_record_db", fail_projection)
    r_crash = client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst_a, sess_a, req_claim),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 0, "lease_id": lease_id, "action": "claim", "outcome": "ok",
    })
    assert r_crash.status_code == 503 and r_crash.json()["reason"] == "unavailable"
    assert r_crash.headers.get("cache-control") == "no-store"

    # Pending projection intent is durably stored in recorder_ownership.db, and tenant A's live.db is not updated yet.
    inspected = store.admin_inspect_device(ref)
    assert inspected["pending_projection"] is not None
    assert store._read_tenant_record_db(a.db, ref) is None

    # While projection cannot be synced, tenant A's query is blocked (503) rather than exposing half-completed state.
    r_blocked_a = client_a.post("/api/recorder-ownership/query", json={
        **_common(cfg_a, inst_a, sess_a),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref, "hardware_id": None,
    })
    assert r_blocked_a.status_code == 503 and r_blocked_a.json()["reason"] == "unavailable"

    # Tenant B NEVER opens tenant A's DB and sees state="unknown", record=None (zero half-completed leak).
    r_b = client_b.post("/api/recorder-ownership/query", json={
        **_common(cfg_b, crypto.random_id16(), crypto.random_id16()),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref, "hardware_id": None,
    })
    assert r_b.status_code == 200 and r_b.json()["state"] == "unknown" and r_b.json()["record"] is None

    # Restore storage (simulating restart) -> pre-read reconciliation gate automatically finishes Phase 2!
    monkeypatch.setattr(ro.OwnershipStore, "_write_tenant_record_db", real_write)
    r_recovered = client_a.post("/api/recorder-ownership/query", json={
        **_common(cfg_a, inst_a, sess_a),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref, "hardware_id": None,
    })
    assert r_recovered.status_code == 200
    assert r_recovered.json()["state"] == "owned_by_me" and r_recovered.json()["record"]["owner_epoch"] == 1
    assert store.admin_inspect_device(ref)["pending_projection"] is None
    tenant_row = store._read_tenant_record_db(a.db, ref)
    assert tenant_row is not None and tenant_row["owner_epoch"] == 1 and tenant_row["owner_tenant_uid"] == cfg_a["tenant_uid"]


def test_freeze_persists_on_write_denial_without_prior_query(env, capsys):
    """P1-2: First detection of expiry->uncertain or index_mismatch on a write request MUST durably persist the
    freeze marker before returning 409 verify_required, so admin CLI can immediately inspect and resolve it."""
    client_a, store, clock, a, db_path = env["client_a"], env["store"], env["clock"], env["a"], env["db_path"]
    cfg_a = _cfg(client_a)
    inst, sess = crypto.random_id16(), crypto.random_id16()
    rec = _claim_legacy(client_a, store, cfg_a, family="lr", name=BOARD_LR, install_id=inst, session_id=sess)
    ref = rec["device_ref"]

    # Case A: expiry->uncertain first hit by a write request (NO prior query!)
    req_c = crypto.random_id16()
    l_c = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst, sess, req_c),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "connect",
    }).json()["lease_id"]
    client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst, sess, req_c),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l_c, "action": "connect", "outcome": "ok",
    })
    req_bc = crypto.random_id16()
    client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst, sess, req_bc),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "board_clear",
        "confirmed": True, "previous_lease_id": l_c,
    })
    clock.advance(500)

    # Directly send a write request without calling query first -> MUST deny AND persist uncertain freeze!
    r_write_deny = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst, sess),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "connect",
    })
    assert r_write_deny.status_code == 409 and r_write_deny.json()["reason"] == "verify_required"

    # Immediately run admin CLI inspect + resolve-uncertain without calling query!
    assert ro.cli(["--db", str(db_path), "inspect", "--device-ref", ref]) == 0
    inspected = json.loads(capsys.readouterr().out)
    assert inspected["device"]["frozen_reason"] == "uncertain"
    assert ro.cli(["--db", str(db_path), "resolve-uncertain", "--device-ref", ref, "--resolution", "complete"]) == 0
    resolved = json.loads(capsys.readouterr().out)
    assert resolved["frozen_reason"] is None and resolved["lease_status"] == "committed"

    # Case B: index_mismatch first hit by a write request (NO prior query!)
    def tamper():
        with db.tx() as c:
            c.execute("UPDATE recorder_ownership_records SET owner_epoch = 777 WHERE device_ref = ?", (ref,))
    tenant.call(a, tamper)

    r_share_deny = client_a.post("/api/recorder-ownership/share", json={
        **_common(cfg_a, inst, sess),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "shared_scope": "tenant",
    })
    assert r_share_deny.status_code == 409 and r_share_deny.json()["reason"] == "verify_required"

    # Immediately run admin CLI inspect + reconcile-index without calling query!
    assert ro.cli(["--db", str(db_path), "inspect", "--device-ref", ref]) == 0
    inspected2 = json.loads(capsys.readouterr().out)
    assert inspected2["device"]["frozen_reason"] == "index_mismatch"
    assert ro.cli(["--db", str(db_path), "reconcile-index", "--device-ref", ref, "--owner-tenant-db", str(a.db)]) == 0
    reconciled = json.loads(capsys.readouterr().out)
    assert reconciled["reconciled"] is True


def test_clock_read_after_lock_acquisition_on_grant_and_commit(env):
    """P1-3: Clock must be sampled AFTER acquiring lock & BEGIN IMMEDIATE so lock wait crossing a second
    computes accurate GRANT ttl_s and rejects expired grant/commit requests."""
    vec = json.loads(VECTORS_PATH.read_text(encoding="utf-8"))
    issuer_priv = bytes.fromhex(vec["keys"]["issuer"]["seed_hex"])
    board_priv = bytes.fromhex(vec["keys"]["board"]["seed_hex"])
    phone_pub = bytes.fromhex(vec["keys"]["phone"]["public_key_hex"])
    hardware_id = vec["keys"]["board"]["hardware_id"]
    board_key_b64 = vec["keys"]["board"]["board_key"]

    server.app.state.recorder_ownership_issuer_key = issuer_priv
    client_a, store, clock = env["client_a"], env["store"], env["clock"]
    cfg_a = _cfg(client_a)
    inst, sess = crypto.random_id16(), crypto.random_id16()
    rec = _claim_legacy(client_a, store, cfg_a, family="lr", name=BOARD_LR2, install_id=inst, session_id=sess)
    ref = rec["device_ref"]
    store.admin_init_managed(device_name=BOARD_LR2, board_key_b64=board_key_b64, upgrade_device_ref=ref, owner_tenant_db=env["a"].db)

    # Case 1: Lock wait crosses second boundary during grant -> post-lock clock sets exact ttl_s
    clock.t = 1800000100
    req1 = crypto.random_id16()
    l1_resp = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst, sess, req1),
        "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
        "hardware_id": hardware_id, "owner_epoch": 1, "action": "connect",
    }).json()
    l1, exp1 = l1_resp["lease_id"], l1_resp["expires_at"]
    hello1 = crypto.HelloMessage(1, crypto.b64url_decode(req1, expected_len=16), phone_pub).encode()
    chal1 = crypto.make_challenge(board_priv, hello1, owned=True, owner_epoch=1, nonce=bytes.fromhex("51" * 32))

    clock.t = exp1 - 20
    grant_out: list[Any] = []
    started = threading.Event()

    def do_grant():
        c = TestClient(server.app, headers={"Authorization": "Bearer ta"})
        started.set()
        grant_out.append(c.post("/api/recorder-ownership/grant", json={
            **_common(cfg_a, inst, sess, req1),
            "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
            "hardware_id": hardware_id, "owner_epoch": 1, "lease_id": l1, "action": "connect",
            "hello": crypto.b64url_encode(hello1), "challenge": crypto.b64url_encode(chal1),
        }))

    with ro._STORE_LOCK:
        th = threading.Thread(target=do_grant)
        th.start()
        started.wait(timeout=5)
        time.sleep(0.05)
        # Advance clock while Thread 2 is waiting on _STORE_LOCK
        clock.t = exp1 - 15
    th.join(timeout=10)
    assert grant_out[0].status_code == 200
    gbody = grant_out[0].json()
    assert gbody["server_time"] == exp1 - 15
    decoded_grant = crypto.GrantMessage.decode(crypto.b64url_decode(gbody["grant"]))
    assert decoded_grant.ttl_s == (exp1 - (exp1 - 15) - 1) == 14

    # Case 2: Lock wait crosses expires_at during commit -> rejected with 410 lease_expired!
    res1 = crypto.make_result(
        board_priv, status=0, request_id=crypto.b64url_decode(req1, expected_len=16),
        epoch_after=1, grant_hash=crypto.sha256(crypto.b64url_decode(gbody["grant"])),
    )
    clock.t = exp1 - 1
    commit_out: list[Any] = []
    started2 = threading.Event()

    def do_commit():
        c = TestClient(server.app, headers={"Authorization": "Bearer ta"})
        started2.set()
        commit_out.append(c.post("/api/recorder-ownership/commit", json={
            **_common(cfg_a, inst, sess, req1),
            "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
            "hardware_id": hardware_id, "owner_epoch": 1, "lease_id": l1, "action": "connect",
            "outcome": "ok", "result": crypto.b64url_encode(res1),
        }))

    with ro._STORE_LOCK:
        th2 = threading.Thread(target=do_commit)
        th2.start()
        started2.wait(timeout=5)
        time.sleep(0.05)
        # Clock crosses expires_at while commit waits on lock
        clock.t = exp1
    th2.join(timeout=10)
    assert commit_out[0].status_code == 410 and commit_out[0].json()["reason"] == "lease_expired"

    # Case 3: Lock wait crosses exp - 1 during grant (making ttl_s == 0) -> rejected with 410 lease_expired!
    clock.t = exp1 + 10
    req2 = crypto.random_id16()
    l2_resp = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst, sess, req2),
        "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
        "hardware_id": hardware_id, "owner_epoch": 1, "action": "connect",
    }).json()
    l2, exp2 = l2_resp["lease_id"], l2_resp["expires_at"]
    hello2 = crypto.HelloMessage(1, crypto.b64url_decode(req2, expected_len=16), phone_pub).encode()
    chal2 = crypto.make_challenge(board_priv, hello2, owned=True, owner_epoch=1, nonce=bytes.fromhex("52" * 32))

    clock.t = exp2 - 2
    grant_out2: list[Any] = []
    started3 = threading.Event()

    def do_grant2():
        c = TestClient(server.app, headers={"Authorization": "Bearer ta"})
        started3.set()
        grant_out2.append(c.post("/api/recorder-ownership/grant", json={
            **_common(cfg_a, inst, sess, req2),
            "family": "lr", "device_name": BOARD_LR2, "device_ref": ref,
            "hardware_id": hardware_id, "owner_epoch": 1, "lease_id": l2, "action": "connect",
            "hello": crypto.b64url_encode(hello2), "challenge": crypto.b64url_encode(chal2),
        }))

    with ro._STORE_LOCK:
        th3 = threading.Thread(target=do_grant2)
        th3.start()
        started3.wait(timeout=5)
        time.sleep(0.05)
        clock.t = exp2 - 1  # ttl_s becomes 0
    th3.join(timeout=10)
    assert grant_out2[0].status_code == 410 and grant_out2[0].json()["reason"] == "lease_expired"


def test_storage_unavailable_returns_json_503_and_offloads_principal(env, monkeypatch):
    """P2-1: SQLite OperationalError/DatabaseError maps to standard JSON 503 unavailable with Cache-Control: no-store,
    and resolve_principal executes off the ASGI event loop thread."""
    client_a, tmp = env["client_a"], env["tmp"]
    cfg_a = _cfg(client_a)
    req_id = crypto.random_id16()
    query_body = {
        **_common(cfg_a, crypto.random_id16(), crypto.random_id16(), req_id),
        "family": "lr", "device_name": BOARD_LR, "device_ref": None, "hardware_id": None,
    }

    # Verify resolve_principal executes in a worker thread rather than the ASGI event loop thread.
    observed_threads: list[int] = []
    orig_resolve = ro.resolve_principal

    def spy_resolve(request, store, *, require_bearer):
        observed_threads.append(threading.get_ident())
        return orig_resolve(request, store, require_bearer=require_bearer)

    monkeypatch.setattr(ro, "resolve_principal", spy_resolve)
    r_ok = client_a.post("/api/recorder-ownership/query", json=query_body)
    assert r_ok.status_code == 200 and len(observed_threads) == 1
    monkeypatch.setattr(ro, "resolve_principal", orig_resolve)

    # Storage failure during handler -> 503 JSON deny echoing valid request_id + Cache-Control: no-store
    def boom_query(self, *args, **kwargs):
        raise sqlite3.OperationalError("database is locked")

    monkeypatch.setattr(ro.OwnershipStore, "op_query", boom_query)
    r_503_op = client_a.post("/api/recorder-ownership/query", json=query_body)
    assert r_503_op.status_code == 503
    assert r_503_op.headers.get("cache-control") == "no-store"
    assert r_503_op.json() == {"decision": "deny", "reason": "unavailable", "request_id": req_id}

    # Storage unopenable during principal resolution (pointing DB path to a directory) -> JSON 503, not text 500
    bad_dir = tmp / "not_a_db_file"
    bad_dir.mkdir()
    server.app.state.recorder_ownership_db = bad_dir
    r_503_auth = client_a.post("/api/recorder-ownership/query", json=query_body)
    assert r_503_auth.status_code == 503
    assert r_503_auth.headers.get("cache-control") == "no-store"
    assert r_503_auth.json() == {"decision": "deny", "reason": "unavailable", "request_id": None}

    # GET /api/client-config MUST return 503 (never 200 omitting recorder_ownership) on storage failure
    # so newly upgraded clients never mistake a broken v1 server for a legacy server (docs/PROTOCOLS.md:938-939).
    r_cfg_503 = client_a.get("/api/client-config")
    assert r_cfg_503.status_code == 503
    assert r_cfg_503.headers.get("cache-control") == "no-store"
    assert r_cfg_503.json() == {"detail": "recorder ownership unavailable"}

    # Restoring the DB path cleanly restores 200 with recorder_ownership.
    server.app.state.recorder_ownership_db = env["db_path"]
    r_cfg_ok = client_a.get("/api/client-config")
    assert r_cfg_ok.status_code == 200 and r_cfg_ok.json()["recorder_ownership"]["ownership_version"] == 1


def test_cross_process_lock_and_interleaved_phase1_query_consistency(env):
    """P1-1 + P1-3: Cross-process OS file lock serializes HTTP server and independent CLI processes across
    Phase 1 -> Phase 2; same-transaction projection_intents check and post-lock clock read protect op_query."""
    client_a, client_b, store, clock, a, db_path = (
        env["client_a"], env["client_b"], env["store"], env["clock"], env["a"], env["db_path"],
    )
    cfg_a, cfg_b = _cfg(client_a), _cfg(client_b)
    inst_a, sess_a = crypto.random_id16(), crypto.random_id16()
    rec = _claim_legacy(client_a, store, cfg_a, family="lr", name=BOARD_LR, install_id=inst_a, session_id=sess_a)
    ref = rec["device_ref"]

    # Subtest A: Real child subprocess holds the OS file lock, writes Phase 1 (unowned epoch 2 + pending intent),
    # pauses, then writes Phase 2 (tenant live.db + clear intent). Concurrent HTTP query MUST block on the OS
    # lock and observe only the fully synchronized state (never half-completed Phase 1).
    ready_file = env["tmp"] / "child_locked"
    child_code = """
import json, sqlite3, sys, time
from pathlib import Path
from alldayrec import filelock

db_path, lock_path, tenant_db, ref, inst_id, tenant_uid, ready_path = sys.argv[1:]
with open(lock_path, "a+b") as fh:
    filelock.acquire(fh, shared=False, blocking=True)
    # Phase 1: commit unowned epoch=2 + pending projection_intents in recorder_ownership.db
    c = sqlite3.connect(db_path, timeout=30.0, isolation_level=None)
    c.execute("BEGIN IMMEDIATE")
    c.execute(
        "UPDATE devices SET owner_tenant_uid=NULL, owner_subject_id=NULL, shared_scope='private', "
        " owner_epoch=2, projection_rev=projection_rev+1, updated_at=1800000050 WHERE device_ref=?",
        (ref,),
    )
    rev = c.execute("SELECT projection_rev FROM devices WHERE device_ref=?", (ref,)).fetchone()[0]
    proj = {
        "device_ref": ref, "family": "lr", "device_name": "LR-R2C-A1B2", "hardware_id": None,
        "identity_level": "legacy", "owner_instance_id": None, "owner_tenant_uid": None,
        "owner_subject_id": None, "shared_scope": "private", "owner_epoch": 2, "min_protocol": 0,
        "updated_at": 1800000050,
    }
    c.execute(
        "INSERT OR REPLACE INTO projection_intents "
        "(device_ref, target_tenant_uid, target_tenant_db, projection_rev, record_json, created_at) "
        "VALUES (?, ?, ?, ?, ?, 1800000050)",
        (ref, tenant_uid, tenant_db, rev, json.dumps(proj)),
    )
    c.execute("COMMIT")
    c.close()

    # Signal parent while still holding the OS lock between Phase 1 and Phase 2
    Path(ready_path).write_text("1", encoding="utf-8")
    time.sleep(0.2)

    # Phase 2: sync tenant live.db and clear pending intent
    tc = sqlite3.connect(tenant_db, timeout=30.0, isolation_level=None)
    tc.execute("BEGIN IMMEDIATE")
    tc.execute(
        "INSERT OR REPLACE INTO recorder_ownership_records "
        "(device_ref, family, device_name, hardware_id, identity_level, owner_instance_id, "
        " owner_tenant_uid, owner_subject_id, shared_scope, owner_epoch, min_protocol, updated_at) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        (ref, "lr", "LR-R2C-A1B2", None, "legacy", None, None, None, "private", 2, 0, 1800000050),
    )
    tc.execute("COMMIT")
    tc.close()

    c2 = sqlite3.connect(db_path, timeout=30.0, isolation_level=None)
    c2.execute("BEGIN IMMEDIATE")
    c2.execute("DELETE FROM projection_intents WHERE device_ref=? AND projection_rev=?", (ref, rev))
    c2.execute("COMMIT")
    c2.close()
"""
    proc = subprocess.Popen(
        [
            sys.executable, "-c", child_code,
            str(db_path), str(store.lock_path()), str(a.db),
            ref, cfg_a["instance_id"], cfg_a["tenant_uid"], str(ready_file),
        ],
    )
    try:
        deadline = time.monotonic() + 10.0
        while not ready_file.exists() and time.monotonic() < deadline:
            assert proc.poll() is None
            time.sleep(0.01)
        assert ready_file.exists()

        t0 = time.monotonic()
        q_resp = client_a.post("/api/recorder-ownership/query", json={
            **_common(cfg_a, inst_a, sess_a),
            "family": "lr", "device_name": BOARD_LR, "device_ref": ref, "hardware_id": None,
        })
        elapsed = time.monotonic() - t0
        proc.wait(timeout=10)
        assert proc.returncode == 0
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()

    # Query waited for the child's OS lock and saw the complete post-Phase-2 unowned epoch=2 state
    assert elapsed >= 0.1
    assert q_resp.status_code == 200
    assert q_resp.json()["state"] == "unowned" and q_resp.json()["record"]["owner_epoch"] == 2
    assert store.admin_inspect_device(ref)["pending_projection"] is None
    assert store._read_tenant_record_db(a.db, ref)["owner_epoch"] == 2

    # Subtest B: Even if an uncoordinated raw SQLite connection leaves a pending intent, same-tx check
    # hides half-completed state from tenant B (unknown) and auto-reconciles for tenant A.
    raw_c = sqlite3.connect(db_path, timeout=30.0, isolation_level=None)
    try:
        raw_c.execute("BEGIN IMMEDIATE")
        raw_c.execute(
            "UPDATE devices SET owner_tenant_uid=?, owner_subject_id=?, owner_epoch=3, "
            " projection_rev=projection_rev+1, updated_at=1800000060 WHERE device_ref=?",
            (cfg_a["tenant_uid"], cfg_a["subject_id"], ref),
        )
        rev = raw_c.execute("SELECT projection_rev FROM devices WHERE device_ref=?", (ref,)).fetchone()[0]
        proj = {
            "device_ref": ref, "family": "lr", "device_name": BOARD_LR, "hardware_id": None,
            "identity_level": "legacy", "owner_instance_id": cfg_a["instance_id"],
            "owner_tenant_uid": cfg_a["tenant_uid"], "owner_subject_id": cfg_a["subject_id"],
            "shared_scope": "private", "owner_epoch": 3, "min_protocol": 0, "updated_at": 1800000060,
        }
        raw_c.execute(
            "INSERT OR REPLACE INTO projection_intents "
            "(device_ref, target_tenant_uid, target_tenant_db, projection_rev, record_json, created_at) "
            "VALUES (?, ?, ?, ?, ?, 1800000060)",
            (ref, cfg_a["tenant_uid"], str(a.db), rev, json.dumps(proj)),
        )
        raw_c.execute("COMMIT")
    finally:
        raw_c.close()

    q_b = client_b.post("/api/recorder-ownership/query", json={
        **_common(cfg_b, crypto.random_id16(), crypto.random_id16()),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref, "hardware_id": None,
    })
    assert q_b.status_code == 200 and q_b.json()["state"] == "unknown" and q_b.json()["record"] is None

    q_a = client_a.post("/api/recorder-ownership/query", json={
        **_common(cfg_a, inst_a, sess_a),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref, "hardware_id": None,
    })
    assert q_a.status_code == 200 and q_a.json()["state"] == "owned_by_me" and q_a.json()["record"]["owner_epoch"] == 3
    assert store._read_tenant_record_db(a.db, ref)["owner_epoch"] == 3

    # Subtest C: op_query reads clock inside BEGIN IMMEDIATE after waiting on lock -> observes expiry->uncertain!
    clock.t = 1800000100
    req_u = crypto.random_id16()
    l_u = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst_a, sess_a, req_u),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 3, "action": "connect",
    }).json()["lease_id"]
    client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst_a, sess_a, req_u),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 3, "lease_id": l_u, "action": "connect", "outcome": "ok",
    })
    req_bc = crypto.random_id16()
    bc_exp = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst_a, sess_a, req_bc),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 3, "action": "board_clear",
        "confirmed": True, "previous_lease_id": l_u,
    }).json()["expires_at"]

    clock.t = bc_exp - 1
    q_out: list[Any] = []
    started = threading.Event()

    def do_query():
        c = TestClient(server.app, headers={"Authorization": "Bearer ta"})
        started.set()
        q_out.append(c.post("/api/recorder-ownership/query", json={
            **_common(cfg_a, inst_a, sess_a),
            "family": "lr", "device_name": BOARD_LR, "device_ref": ref, "hardware_id": None,
        }))

    with ro._STORE_LOCK:
        th = threading.Thread(target=do_query)
        th.start()
        started.wait(timeout=5)
        time.sleep(0.05)
        clock.t = bc_exp  # Cross expiry while query waits on lock
    th.join(timeout=10)
    assert q_out[0].status_code == 200 and q_out[0].json()["state"] == "unknown" and q_out[0].json()["record"] is None
    assert store.admin_inspect_device(ref)["device"]["frozen_reason"] == "uncertain"


def test_result_sweeps_expiry_inside_final_tx_when_clock_crosses_deadline(env, monkeypatch):
    """If the clock crosses expires_at between _prepare_device_in_lock and op_result's final BEGIN IMMEDIATE tx,
    op_result MUST sweep expiry inside that final tx and never return stale 'permitted'."""
    client_a, store, clock = env["client_a"], env["store"], env["clock"]
    cfg_a = _cfg(client_a)
    inst, sess = crypto.random_id16(), crypto.random_id16()
    rec = _claim_legacy(client_a, store, cfg_a, family="lr", name=BOARD_LR, install_id=inst, session_id=sess)
    ref = rec["device_ref"]

    # Case 1: connect lease crosses expires_at right after _prepare_device_in_lock -> 'expired', never 'permitted'
    req_c = crypto.random_id16()
    c_resp = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst, sess, req_c),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "connect",
    }).json()
    exp_c = c_resp["expires_at"]
    clock.t = exp_c - 1

    orig_prepare = ro.OwnershipStore._prepare_device_in_lock

    def prepare_then_advance_to(target_ts: int):
        def _wrapped(self, device_ref, **kwargs):
            out = orig_prepare(self, device_ref, **kwargs)
            clock.t = target_ts
            return out
        return _wrapped

    monkeypatch.setattr(ro.OwnershipStore, "_prepare_device_in_lock", prepare_then_advance_to(exp_c))
    r_res = client_a.post("/api/recorder-ownership/result", json=_common(cfg_a, inst, sess, req_c))
    assert r_res.status_code == 200
    assert r_res.json()["decision"] == "expired" and r_res.json()["reason"] == "lease_expired"

    # Case 2: risky board_clear crosses expires_at right after _prepare_device_in_lock -> 'uncertain' + persisted freeze
    monkeypatch.setattr(ro.OwnershipStore, "_prepare_device_in_lock", orig_prepare)
    req_u = crypto.random_id16()
    l_u = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst, sess, req_u),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "connect",
    }).json()["lease_id"]
    client_a.post("/api/recorder-ownership/commit", json={
        **_common(cfg_a, inst, sess, req_u),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "lease_id": l_u, "action": "connect", "outcome": "ok",
    })
    req_bc = crypto.random_id16()
    bc_exp = client_a.post("/api/recorder-ownership/lease", json={
        **_common(cfg_a, inst, sess, req_bc),
        "family": "lr", "device_name": BOARD_LR, "device_ref": ref,
        "hardware_id": None, "owner_epoch": 1, "action": "board_clear",
        "confirmed": True, "previous_lease_id": l_u,
    }).json()["expires_at"]
    clock.t = bc_exp - 1

    monkeypatch.setattr(ro.OwnershipStore, "_prepare_device_in_lock", prepare_then_advance_to(bc_exp))
    r_bc_res = client_a.post("/api/recorder-ownership/result", json=_common(cfg_a, inst, sess, req_bc))
    assert r_bc_res.status_code == 200
    assert r_bc_res.json()["decision"] == "uncertain" and r_bc_res.json()["reason"] == "verify_required"
    assert r_bc_res.json()["state"] == "unknown" and r_bc_res.json()["record"] is None
    assert store.admin_inspect_device(ref)["device"]["frozen_reason"] == "uncertain"


CERT_PATH = "/api/recorder-ownership/certificate"
V2_PATH = VECTORS_PATH.with_name("tenant_cert_auth_v2.json")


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
        assert path.exists() == (replacement is not None)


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
    uid = _cfg(client)["tenant_uid"]
    provider.register("collision", tenant=env["b"], subject="peer", extras={"tenant_uid": uid})
    old = auth.set_provider(provider)
    try:
        for credential in ("manager", "upload", "collision"):
            response = anon.post(CERT_PATH, json=data, headers={"Authorization": "Bearer " + credential})
            assert response.status_code == 403
    finally:
        auth.set_provider(old)
    assert not (env["tmp"] / "recorder_ownership.db.roots").exists()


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
        crypto.decode_frames(frames)
    for kind, fields in [(1, (1,)), (2, (1, 3, bytes(32))), (4, (0, bytes(31))),
                         (4, (2, bytes(32))), (6, (1, 0)), (7, (0, 3))]:
        with pytest.raises(crypto.WireError):
            crypto.encode_v2_message(kind, *fields)
    assert crypto.encode_v2_message(7, 12, 5) == b"\x0c\x05"
