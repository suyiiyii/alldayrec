"""A source on an import is display metadata, never the stream's synchronization identity."""
import io
import wave

import pytest
from starlette.testclient import TestClient

from alldayrec import auth, core, db, device_registry, server, tenant


@pytest.fixture
def tenants(tmp_path, monkeypatch):
    a, b = (tenant.Tenant(k, k, tmp_path / k, tmp_path / k) for k in ("a", "b"))
    for t in (a, b):
        tenant.call(t, db.init)
    monkeypatch.setattr(core, "TENANTS", [a, b])
    tenant.enter(a)
    return a, b


def sample():
    out = io.BytesIO()
    with wave.open(out, "wb") as f:
        f.setparams((1, 2, 16000, 0, "NONE", ""))
        f.writeframes(b"\x01\x02" * 16000)
    return out.getvalue()


def test_devices_upgrade_stable_ids_no_binding_side_effects(tenants):
    c = db.conn()
    # Rows written by a client/server predating the registry, including an import and a retired recorder.
    c.executemany("INSERT INTO pieces(device, start_ms, seconds, path) VALUES (?, ?, 1, 'x')",
                  [("mic", 1000 + i * 1000) for i in range(5000)] + [("import-archive", 1), ("import", 1)])
    c.execute("INSERT INTO device_status VALUES ('ble', '2026-01-01', '{}')")
    db.put_kv("first_bind:retired", 1000)
    db.init()
    before = c.total_changes
    listing = device_registry.listing(c)
    names = {d["raw_device"]: d for d in listing["devices"]}
    assert set(names) == {"mic", "ble", "retired"}
    assert names["retired"]["first_bind"] == 1000
    assert names["mic"]["first_bind"] is None and db.kv("first_bind:mic") is None
    assert listing["import_sources"] == {"import": None, "import-archive": None}
    assert c.total_changes == before
    # One index seek per distinct recorder, rather than a DISTINCT walk over the 5000 pieces.
    c.set_progress_handler(lambda: 1, 5000)
    try:
        device_registry.discover(c)
    finally:
        c.set_progress_handler(None, 0)
    db.close_thread()
    db.init()
    assert device_registry.listing(db.conn()) == listing


def test_recorder_alias_archive_and_source_import_are_tenant_local(tenants):
    a, b = tenants
    first = 1700000000000
    client = TestClient(server.app, headers={"Authorization": "Bearer a"})
    other = TestClient(server.app, headers={"Authorization": "Bearer b"})
    audio = sample()

    def upload(device, start):
        r = client.post("/api/chunks", params={"device": device, "start": start}, content=audio,
                        headers={"Content-Type": "audio/wav"})
        assert r.status_code == 200, r.text

    def coverage():
        return client.get("/api/coverage", params={"device": "mic", "since": first, "until": first + 5000}).json()

    upload("mic", first)
    assert coverage() == {"first_bind": first, "spans": [[first, first + 1000]]}
    [rec] = client.get("/api/devices").json()["devices"]
    assert rec["first_bind"] == first and rec["raw_device"] == "mic" and rec["archived"] is False
    path = "/api/devices/" + rec["id"]
    assert client.patch(path, json={"raw_device": "other"}).status_code == 422
    assert client.patch(path, json={"alias": "  Desk  ", "archived": True}).json() == {
        **rec, "alias": "Desk", "archived": True,
    }
    upload("mic", first + 1000)
    old_coverage = coverage()
    assert old_coverage["spans"] == [[first, first + 2000]]
    db.put_kv("finalized_to:mic", "2026-01-01T01:02:03")
    db.put_kv("hold:mic", {"at": first})
    desired = {"batch": "import-old", "source_device_id": rec["id"], "request_id": "r1"}
    assert other.patch(path, json={"archived": False}).status_code == 404
    assert other.post("/api/import-batches", json=desired).status_code == 404
    assert other.get("/api/devices").json() == {"devices": [], "import_sources": {}}
    assert client.post("/api/import-batches", json=desired).status_code == 200
    upload("import-old", first - 100000)
    upload("import-old", first)
    assert client.post("/api/chunks/end", params={"device": "import-old", "t": first + 1000}).is_success
    assert coverage() == old_coverage
    assert db.kv("finalized_to:mic") == "2026-01-01T01:02:03"
    assert db.kv("hold:mic") == {"at": first} and db.kv("end_at:mic") is None
    assert db.kv("first_bind:mic") == first
    assert db.conn().execute("SELECT count(*) FROM pieces WHERE device='mic'").fetchone()[0] == 2
    assert client.get("/api/devices").json() == {
        "devices": [{**rec, "alias": "Desk", "archived": True}], "import_sources": {"import-old": rec["id"]},
    }
    assert client.patch(path, json={"archived": False, "alias": ""}).json() == rec
    assert tenant.call(b, device_registry.listing, tenant.call(b, db.conn))["devices"] == []


def test_import_source_selection_and_idempotence(tenants):
    client = TestClient(server.app, headers={"Authorization": "Bearer a"})
    api = "/api/import-batches"
    body = {"batch": "import-trip", "request_id": "first", "new_device_name": "Old recorder"}
    assert client.post(api, json={**body, "batch": "physical"}).status_code == 422
    assert client.post(api, json={**body, "source_device_id": "other"}).status_code == 422
    created = client.post(api, json=body).json()
    assert created["source_device_id"]
    assert client.post(api, json=body).json() == created
    assert client.post(api, json={**body, "new_device_name": "Another recorder"}).status_code == 409
    assert client.post(api, json={"batch": body["batch"], "request_id": "first"}).status_code == 409
    assert client.post(api, json={**body, "request_id": "second"}).status_code == 409
    assert client.post(api, json={**body, "batch": "import-second"}).status_code == 409
    unknown = client.post(api, json={"batch": "import-archive", "request_id": "third"}).json()
    assert unknown == {"batch": "import-archive", "source_device_id": None}
    [historic] = client.get("/api/devices").json()["devices"]
    assert historic["id"] == created["source_device_id"] and historic["raw_device"] is None
    assert historic["alias"] == "Old recorder" and historic["first_bind"] is None
    for method, path in (("POST", api), ("GET", "/api/devices"), ("PATCH", "/api/devices/" + historic["id"])):
        assert not auth.is_scope_allowed(frozenset({auth.SCOPE_UPLOAD}), {"type": "http", "method": method, "path": path})
