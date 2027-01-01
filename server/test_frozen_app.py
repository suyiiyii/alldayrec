"""Wire requests from installed phones. Keep the literals independent of server defaults."""
import base64
import datetime as dt
import json

import pytest
from starlette.testclient import TestClient

from alldayrec import core, db, pairing, pipeline_state, server, setup, tenant
from test_isolation import OGG, make

BOARD = "LR-N6-2022-ABCD"


@pytest.fixture
def phone(tmp_path, monkeypatch):
    account = make(tmp_path, "a", "ta")
    monkeypatch.setattr(core, "TENANTS", [account, make(tmp_path, "b", "tb")])
    return TestClient(server.app, headers={"Authorization": "Bearer ta"}), account


def check_slice(body):
    for name in ("foreground", "background", "screenOff"):
        assert type(body["slice"][name]) is int and body["slice"][name] > 0
    assert type(body["slice"]["watched"]) is bool


def test_connect_qr_and_defaults(phone):
    client, _ = phone
    assert client.get("/api/app-setup", headers={"Authorization": "Bearer bad"}).status_code == 401
    assert client.get("/api/app-setup").json() == {"token": "ta"}
    browser = TestClient(server.app)
    assert browser.get("/api/client-config").status_code == 401
    login = browser.get("/?token=ta", follow_redirects=False)
    assert login.status_code == 303 and login.headers["location"] == "/"
    assert browser.get("/api/app-setup").json() == {"token": "ta"}
    assert "devices" in client.get("/api/status?time=utc").json()
    cfg = client.get("/api/client-config").json()
    check_slice(cfg)
    assert {"devices", "saved", "records", "language"} <= set(cfg["web_views"])
    assert isinstance(cfg["client_perf"], bool)
    assert not any(cfg.get(k) for k in ("me_entries", "settings_entries", "app_update_notice"))


def test_upload_backfill_resend_and_lock_screen(phone):
    client, account = phone
    now = dt.datetime.now()
    ms = int(now.timestamp() * 1000)
    st = account.devices[BOARD] = pipeline_state.PipelineState()
    st.edge_end = now
    st.conversation = {"device": BOARD, "start": (now - dt.timedelta(minutes=1)).isoformat(),
                       "end": now.isoformat(), "speech_s": 30, "sentences": 3, "people": 2}

    def upload(start, **extra):
        r = client.post("/api/chunks", params={"device": BOARD, "start": start, **extra},
                        content=OGG, headers={"Content-Type": "audio/ogg"})
        assert r.status_code == 200, r.text
        body = r.json()
        check_slice(body)
        assert body["seconds"] == pytest.approx(2, abs=.05)
        return body

    older = ms - 60_000
    talk = upload(ms, hold=older, glance="true")["talk"]
    assert talk["state"] == "going" and talk["start"] == st.conversation["start"]
    assert talk["speech_s"] == 30 and talk["people"] == 2 and "topic" in talk
    assert tenant.call(account, db.kv, f"hold:{BOARD}") is not None
    assert "talk" not in upload(older)
    upload(older)
    assert tenant.call(account, db.kv, f"hold:{BOARD}") is None
    assert tenant.call(account, lambda: [r[0] for r in db.conn().execute(
        "SELECT start_ms FROM pieces WHERE device=? ORDER BY start_ms", (BOARD,))]) == [older, ms]


def test_opaque_status(phone):
    client, account = phone
    hw = {"battery": 70, "raw_extra": {"unknown": [0, 255]}, "raw_time_b64": "AP8=", "time_extra_b64": "/w==",
          "raw_adv_b64": "AQIDBA==", "adv_extra_b64": "BA=="}
    assert client.post("/api/device-status", params={"device": BOARD}, json=hw).json() == {"ok": True}
    saved = tenant.call(account, db.device_status, BOARD)
    assert hw.items() <= saved.items()
    assert tenant.call(core.TENANTS[1], db.device_status, BOARD) is None


def test_device_command_log(phone):
    client, _ = phone
    now = dt.datetime.now()
    data = {"kind": "device_command", "command_kind": "confirm", "command_id": "example-1",
            "op": "0x40", "payload_len": 4, "reply_len": 0, "duration_ms": 10000, "outcome": "timeout"}
    batch = [{"src": "app:example", "seq": 1, "at": int(now.timestamp() * 1000), "data": data}]
    for _ in range(2):  # replay after a lost upload acknowledgement
        result = client.post("/api/device-log", params={"device": BOARD}, json=batch)
        assert result.status_code == 200 and result.json() == {"ok": True}
    query = {"device": BOARD, "since": (now - dt.timedelta(minutes=1)).isoformat(timespec="seconds")}
    events = client.get("/api/device-log", params=query).json()["events"]
    assert len(events) == 1 and events[0]["data"] == data
    assert events[0]["src"] == batch[0]["src"] and events[0]["seq"] == 1
    assert not client.get("/api/device-log", params=query, headers={"Authorization": "Bearer tb"}).json()["events"]


def test_pairing_identity_and_extensions_coexist(phone, monkeypatch):
    client, account = phone
    pair = pairing.Pairing("example-server", setup.LOCAL, 8770)
    monkeypatch.setattr(server.app.state, "pairing", pair, raising=False)
    entry = {"title": "History", "icon": "history", "path": "/me?view=records"}
    (account.data / "client-config.json").write_text(json.dumps({
        "server_id": "ignored", "server_name": "ignored", "web_views": [], "me_entries": [entry],
    }))
    cfg = client.get("/api/client-config").json()
    check_slice(cfg)
    assert (cfg["server_id"], cfg["server_name"]) == (pair.server_id, pair.name)
    assert "records" in cfg["web_views"] and cfg["me_entries"] == [entry]


def test_optional_entries_are_same_origin_and_tenant_local(phone):
    client, account = phone
    entry = {"title": "History", "icon": "star", "path": "/me?view=records"}
    bad = [None, "//outside.invalid", "/\\outside.invalid", "/%2foutside.invalid", "/a/../b",
           "/https://outside.invalid", "https://outside.invalid", "data:text/html,hello", "javascript:void(0)"]
    update = {"title": "Update", "body": "New features", "url": "https://example.invalid/update", "min_version": "1.10.0"}
    path = account.data / "client-config.json"
    path.write_text(json.dumps({"me_entries": [entry, *[dict(entry, path=p) for p in bad]],
                                "settings_entries": [entry], "app_update_notice": update,
                                "future": 1, "slice": {}}))
    cfg = client.get("/api/client-config").json()
    check_slice(cfg)
    assert cfg["me_entries"] == cfg["settings_entries"] == [entry]
    assert cfg["app_update_notice"] == update
    assert "me_entries" not in client.get("/api/client-config", headers={"Authorization": "Bearer tb"}).json()
    for data in ('{', '[]', '{"settings_entries":true}', json.dumps({"app_update_notice": dict(update, min_version="unknown")})):
        path.write_text(data)
        cfg = client.get("/api/client-config").json()
        check_slice(cfg)
        assert "me_entries" not in cfg and "app_update_notice" not in cfg


def test_layout_accepts_encoded_spaces_but_rejects_unsafe_paths(phone):
    client, account = phone
    valid = ["/p/John%20Doe", "/device/iPhone%2015"]
    invalid = ["/a b", "/a\tb", "/a/../b", "/%2e%2e/b", "//other", "/a\\b", "/%68ttps:x",
               "/a%2fb", "/a%5Cb", "/a%25b", "/%0a", "/%0D", "/%00", "/%09", "/%7F",
               "/%C2%85", "/%E2%80%A8", "/%E2%80%A9"]
    tabs = [{"id": str(i), "path": path, "title": {"en": "Page"}} for i, path in enumerate(invalid + valid)]
    (account.data / "client-config.json").write_text(json.dumps({"tabs": tabs}))
    assert [row["path"] for row in client.get("/api/client-config").json()["tabs"]] == valid


def test_layout_and_retention_are_tenant_local(phone):
    client, account = phone
    path = account.data / "client-config.json"
    tab = {"id": "today", "title": {"en": "Today"}, "path": "/?mode=a#now"}
    config = {
        "tabs": [dict(tab, path="/a/%2e%2e/b"), dict(tab, id="me"), dict(tab, title={"en": 2}),
                 dict(tab, path="/%68ttps:x"), tab, dict(tab, path="/ignored"),
                 *[dict(tab, id=str(i)) for i in range(5)]],
        "me_items": [{"id": x, "hidden": True} for x in ("settings", "account", "recorder", "terms", "todos")],
        "settings_items": [{"id": "privacy", "hidden": True}, {"id": "terms", "hidden": 1},
                           {"id": "terms", "path": "/terms"}],
        "settings_entries": [{"id": "connect", "title": "Connect", "path": "/"}],
        "audio_retention_options": [None, 180, True, 180, 90, 30, 0, 0.1, -1, 36501],
        "fullscreen_web": {"path": "/app"}, "ui_mode": "web",
    }
    path.write_text(json.dumps(config))
    cfg = client.get("/api/client-config").json()
    assert cfg["tabs"] == [tab, *[dict(tab, id=str(i)) for i in range(3)]]
    assert cfg["me_items"] == [{"id": "todos", "hidden": True}]
    assert cfg["settings_items"] == [{"id": "terms", "path": "/terms"}]
    assert "settings_entries" not in cfg
    assert cfg["ui_mode"] == "web" and cfg["fullscreen_web"] == {"path": "/app"}
    endpoint = "/api/audio-retention"
    assert cfg["audio_retention_options"] == client.get(endpoint).json()["allowed"] == [None, 180, 90, 30, 0]
    for value in [None, 0, 30, 90, 180]:
        assert client.put(endpoint, json={"audio_retention_days": value}).json()["audio_retention_days"] == value
    other = {"Authorization": "Bearer tb"}
    assert "tabs" not in client.get("/api/client-config", headers=other).json()
    assert client.put(endpoint, json={"audio_retention_days": 180}, headers=other).status_code == 400
    path.write_text('{"fullscreen_web":{"path":"//elsewhere"},"tabs":[null]}')
    assert "fullscreen_web" not in client.get("/api/client-config").json()
    assert client.get(endpoint).json()["audio_retention_days"] == 180
    assert client.put(endpoint, json={"audio_retention_days": 180}).status_code == 400


def test_reserved_command_offers(phone):
    client, account = phone
    payload = base64.b64encode(bytes(240)).decode()
    base = {"command_id": "example-1", "device": BOARD, "op": 64, "payload_b64": payload}
    offers = [dict(base, command_id=f"test-{op:04d}", op=op) for op in range(256)]
    offers += [dict(base, op=v) for v in [64.0, "64", None, True, 320, -1]]
    offers += [dict(base, device="D3200-ABCD"), dict(base, payload_b64=payload + "AA=="),
               dict(base, payload_b64="bad!"), dict(base, command_id=""), dict(base, kind="unknown"),
               dict(base, kind="silent", timeout_ms=50), dict(base, kind=None, timeout_ms=100000)]
    (account.data / "client-config.json").write_text(json.dumps({"device_commands": offers}))
    got = client.get("/api/client-config").json()["device_commands"]
    assert [c["op"] for c in got] == [*range(48, 128), 64, 64, 64]
    assert all(c["kind"] == "confirm" and c["timeout_ms"] == 10000 for c in got[:-3])
    assert [c["kind"] for c in got[-3:]] == ["confirm", "silent", "confirm"]
    assert [c["timeout_ms"] for c in got[-3:]] == [10000, 1000, 30000]
    assert "device_commands" not in client.get("/api/client-config", headers={"Authorization": "Bearer tb"}).json()


def test_action_prompts_are_live_and_tenant_local(phone):
    client, account = phone
    path = account.data / "client-config.json"
    for title in ("First", "Second"):
        path.write_text(json.dumps({"action_prompts": {
            "delete": {"confirm": False, "with_pending": {"title": title},
                       "without_pending": {"cancel_label": "Back"}},
            "gain": {"confirm": False}, "unbind": False}}))
        prompts = client.get("/api/client-config").json()["action_prompts"]
        assert all(prompts[k]["confirm"] is True for k in ("delete", "unbind", "format"))
        pending = prompts["delete"]["with_pending"]
        assert pending["title"] == title and pending["cancel_label"] == "取消"
        assert "{pending_count}" in pending["body"] and "{pending_bytes}" in pending["body"]
        clean = prompts["delete"]["without_pending"]
        assert clean["cancel_label"] == "Back" and "{device_name}" in clean["title"]
        assert all(p["confirm_label"] == "删除录音" and "永久丢失" in p["body"] for p in (pending, clean))
        assert prompts["gain"]["confirm"] is False
    other = client.get("/api/client-config", headers={"Authorization": "Bearer tb"}).json()["action_prompts"]
    assert "gain" not in other and other["delete"]["with_pending"]["title"] != title
    path.write_text("{")
    assert client.get("/api/client-config").json()["action_prompts"] == other
