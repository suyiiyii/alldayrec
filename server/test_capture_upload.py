"""Server delivery and validation for PROTOCOLS.md §2.7 capture_upload parameters."""
import datetime as dt
import json

import pytest
from starlette.testclient import TestClient

from alldayrec import client_extensions, core, db, server, tenant
from test_isolation import OGG, make

BOARD = "LR-N6-2022-ABCD"


@pytest.fixture
def phone(tmp_path, monkeypatch):
    account = make(tmp_path, "a", "ta")
    monkeypatch.setattr(core, "TENANTS", [account, make(tmp_path, "b", "tb")])
    return TestClient(server.app, headers={"Authorization": "Bearer ta"}), account


def test_capture_upload_all_22_fields_and_strict_validation():
    raw = {
        "batch_max": 12,
        "batch_gap_ms": 2000,
        "connect_timeout_s": 10,
        "read_timeout_s": 90,
        "retry_min_s": 4,
        "retry_max_s": 40,
        "refused_cooldown_s": 600,
        "phone_gain_db": -6,
        "android_audio_source": "VOICE_RECOGNITION",
        "opus_bitrate_bps": 32000,
        "bean_join_timeout_s": 90,
        "bean_join_late_s": 25,
        "bean_join_reopens": 2,
        "bean_reopens": 6,
        "bean_file_retries": 4,
        "bean_day_tries": 12,
        "bean_packet_gap_ms": 50,
        "bean_file_gap_ms": 400,
        "low_battery_pct": 15,
        "pending_age_s": 300,
        "recorder_backlog_s": 900,
        "pause_s": 600,
        # Protocol-fixed and unknown keys must be ignored
        "frame_ms": 10,
        "sample_rate": 48000,
        "clock_units": 999,
        "unknown_key": 123,
    }
    got = client_extensions.capture_upload(raw)
    assert len(got) == 22
    assert got["batch_max"] == 12
    assert got["android_audio_source"] == "VOICE_RECOGNITION"
    assert "frame_ms" not in got and "sample_rate" not in got and "clock_units" not in got and "unknown_key" not in got


def test_capture_upload_rejects_bad_types_and_clamps_ranges():
    got = client_extensions.capture_upload({
        "batch_max": 0,
        "batch_gap_ms": 99999999999999999999,
        "connect_timeout_s": True,       # bool rejected
        "read_timeout_s": False,         # bool rejected
        "retry_min_s": 12.0,             # float rejected
        "retry_max_s": "30",             # string rejected
        "refused_cooldown_s": None,      # null rejected
        "phone_gain_db": -999,           # clamped to -12
        "android_audio_source": "CAMCORDER",  # invalid enum rejected
        "opus_bitrate_bps": 100000,      # clamped to 64000
        "bean_join_timeout_s": 20,
        "bean_join_late_s": 50,          # clamped down to bean_join_timeout_s=20
        "bean_file_retries": -5,         # clamped to 0
        "bean_day_tries": 0,             # clamped to 1
        "low_battery_pct": 150,          # clamped to 100
        "pause_s": 999999,               # clamped to 86400
    })
    assert got == {
        "batch_max": 1,
        "batch_gap_ms": 3000,
        "phone_gain_db": -12,
        "opus_bitrate_bps": 64000,
        "bean_join_timeout_s": 20,
        "bean_join_late_s": 20,
        "bean_file_retries": 0,
        "bean_day_tries": 1,
        "low_battery_pct": 100,
        "pause_s": 86400,
    }

    # retry_min_s > retry_max_s raises retry_max_s to retry_min_s
    inverted = client_extensions.capture_upload({"retry_min_s": 20, "retry_max_s": 10})
    assert inverted == {"retry_min_s": 20, "retry_max_s": 20}


def test_dual_delivery_client_config_and_chunks_tenant_isolated(phone, monkeypatch):
    client, account = phone
    now_ms = int(dt.datetime.now().timestamp() * 1000)

    # Unconfigured: omitted from both endpoints (100% old-server compatible)
    assert "capture_upload" not in client.get("/api/client-config").json()
    r0 = client.post("/api/chunks", params={"device": BOARD, "start": now_ms - 10_000},
                     content=OGG, headers={"Content-Type": "audio/ogg"})
    assert r0.status_code == 200
    assert "capture_upload" not in r0.json()

    # Tenant-specific client-config.json overrides env defaults
    monkeypatch.setenv("CAPTURE_UPLOAD_JSON", json.dumps({"batch_max": 10, "phone_gain_db": 3}))
    monkeypatch.setenv("CAPTURE_UPLOAD_PAUSE_S", "420")
    (account.data / "client-config.json").write_text(json.dumps({
        "capture_upload": {
            "batch_max": 15,
            "bean_join_timeout_s": 90,
            "android_audio_source": "UNPROCESSED",
            "bad_bool": True,
        }
    }))

    cfg_a = client.get("/api/client-config").json()
    expected_a = {
        "batch_max": 15,
        "phone_gain_db": 3,
        "pause_s": 420,
        "bean_join_timeout_s": 90,
        "android_audio_source": "UNPROCESSED",
    }
    assert cfg_a["capture_upload"] == expected_a
    assert "slice" in cfg_a

    # POST /api/chunks returns the exact same capture_upload alongside slice
    r1 = client.post("/api/chunks", params={"device": BOARD, "start": now_ms},
                     content=OGG, headers={"Content-Type": "audio/ogg"})
    assert r1.status_code == 200
    body1 = r1.json()
    assert body1["capture_upload"] == expected_a
    assert "slice" in body1 and body1["seconds"] == pytest.approx(2, abs=0.05)

    # Tenant B only sees env values, never Tenant A's client-config.json
    cfg_b = client.get("/api/client-config", headers={"Authorization": "Bearer tb"}).json()
    assert cfg_b["capture_upload"] == {"batch_max": 10, "phone_gain_db": 3, "pause_s": 420}


def test_device_status_persists_capture_upload_report(phone):
    client, account = phone
    hw = {
        "battery": 85,
        "capture_upload": {
            "effective": {
                "batch_max": 30,
                "phone_gain_db": 6,
                "pending_age_s": 120,
                "widget_pending_age_s": 600,
            },
            "fallback": True,
        },
    }
    res = client.post("/api/device-status", params={"device": BOARD}, json=hw)
    assert res.status_code == 200 and res.json() == {"ok": True}
    saved = tenant.call(account, db.device_status, BOARD)
    assert saved["capture_upload"] == hw["capture_upload"]
    assert tenant.call(core.TENANTS[1], db.device_status, BOARD) is None


def test_oversized_env_integer_never_causes_500(phone, monkeypatch):
    client, _ = phone
    now_ms = int(dt.datetime.now().timestamp() * 1000)
    # Exceeds Python's 4300-digit int string conversion limit: must be skipped, never 500.
    monkeypatch.setenv("CAPTURE_UPLOAD_BATCH_MAX", "9" * 5000)
    monkeypatch.setenv("CAPTURE_UPLOAD_PAUSE_S", "450")

    cfg = client.get("/api/client-config")
    assert cfg.status_code == 200
    assert cfg.json()["capture_upload"] == {"pause_s": 450}

    up = client.post("/api/chunks", params={"device": BOARD, "start": now_ms},
                     content=OGG, headers={"Content-Type": "audio/ogg"})
    assert up.status_code == 200
    assert up.json()["capture_upload"] == {"pause_s": 450}
