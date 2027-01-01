"""Comprehensive tests for docs/PROTOCOLS.md §7 & §9 recorder ownership, 300s leases, admin CLI, and vectors."""
from __future__ import annotations

from collections.abc import Mapping
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import stat
import sys
from typing import Any

import pytest
from starlette.requests import HTTPConnection
from starlette.testclient import TestClient

from alldayrec import auth, core, db, recorder_ownership as ro, recorder_ownership_crypto as crypto, server, tenant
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
    assert block["protocol_versions"] == []
    assert "issuer_key" not in block

    # Enabling issuer exposes protocol_versions=[1] and unpadded base64url 32 B issuer_key.
    priv, pub = crypto.generate_ed25519_keypair()
    server.app.state.recorder_ownership_issuer_key = priv
    block2 = _cfg(client_a)
    assert block2["protocol_versions"] == [1]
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
    assert cfg_a_off["protocol_versions"] == [] and "issuer_key" not in cfg_a_off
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

    # Enable deterministic issuer key -> client-config advertises protocol_versions=[1] + exact issuer_key
    server.app.state.recorder_ownership_issuer_key = issuer_priv
    cfg_a = _cfg(client_a)
    assert cfg_a["protocol_versions"] == [1] and cfg_a["issuer_key"] == vec["keys"]["issuer"]["issuer_key"]

    # Replay ALL 6 deterministic positive handshakes through real HTTP endpoints!
    active_usage_lease_id: str | None = None
    active_usage_req_id: str | None = None
    active_usage_action: str | None = None

    for hs in vec["positive_handshakes"]:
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

    # After release, device is unowned at epoch 2
    q_final = client_a.post("/api/recorder-ownership/query", json={
        **_common(cfg_a, inst, sess),
        "family": "lr", "device_name": BOARD_LR2, "device_ref": ref, "hardware_id": hardware_id,
    }).json()
    assert q_final["state"] == "unowned" and q_final["record"]["owner_epoch"] == 2 and q_final["record"]["min_protocol"] == 1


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
