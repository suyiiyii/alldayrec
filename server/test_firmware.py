"""firmware.py: uploads need the firmware token, a clean version and notes for people; each model has its own newest
package and its own list of versions, whose notes can be replaced. Also verifies MCUboot/SMP dual-channel storage,
explicit SMP-default model allowlist isolation, positive ZIP manifest validation, size caps, ASGI route parsing,
and docs/test-vectors/mcumgr_smp_v1.json self-consistency."""
import hashlib
import io
import json
import struct
import zipfile
from pathlib import Path

import anyio
import pytest
from fastapi import FastAPI, HTTPException
from starlette.requests import Request
from starlette.testclient import TestClient

from alldayrec import firmware

C1, C2, C3 = "a" * 40, "b" * 40, "c" * 40
NOTES = "开关要拨稳 0.5 秒才算数"
VECTORS_PATH = Path(__file__).resolve().parent.parent / "docs" / "test-vectors" / "mcumgr_smp_v1.json"


def req(body: bytes, token: str) -> Request:
    sent = False

    async def receive():
        nonlocal sent
        if sent:
            return {"type": "http.request", "body": b"", "more_body": False}
        sent = True
        return {"type": "http.request", "body": body, "more_body": False}

    return Request(
        {
            "type": "http",
            "headers": [
                (b"x-firmware-token", token.encode()),
                (b"content-length", str(len(body)).encode()),
            ],
        },
        receive,
    )


def raw_zip(manifest: dict | str | None, extra_files: dict[str, bytes] | None = None) -> bytes:
    b = io.BytesIO()
    with zipfile.ZipFile(b, "w") as z:
        if manifest is not None:
            text = manifest if isinstance(manifest, str) else json.dumps(manifest)
            z.writestr("manifest.json", text)
        for name, content in (extra_files or {}).items():
            z.writestr(name, content)
    return b.getvalue()


def pkg(
    bin_file: str = "zephyr.bin",
    dat_file: str = "zephyr.dat",
    extra_manifest: dict | None = None,
) -> bytes:
    """Build a valid Adafruit/Nordic legacy DFU zip matching firmware/devkit/lr_dfu.py."""
    manifest: dict = {"manifest": {"application": {"bin_file": bin_file, "dat_file": dat_file}}}
    if extra_manifest:
        manifest.update(extra_manifest)
    return raw_zip(manifest, {bin_file: b"legacy-fw-bytes", dat_file: b"legacy-init-packet"})


def mcuboot_zip(
    bin_bytes: bytes,
    *,
    model: str = "LR-R2C",
    version: str = "20261004.010203-aaaaaaa",
    filename: str = "app_update.bin",
    manifest_overrides: dict | None = None,
    entry_overrides: dict | None = None,
    drop_entry_keys: tuple[str, ...] = (),
) -> bytes:
    parsed = firmware.parse_mcuboot_image(bin_bytes)
    entry: dict = {
        "file": filename,
        "image_index": 0,
        "size": len(bin_bytes),
        "sha256": hashlib.sha256(bin_bytes).hexdigest(),
        "mcuboot_hash": parsed["mcuboot_hash"],
    }
    if entry_overrides:
        entry.update(entry_overrides)
    for k in drop_entry_keys:
        entry.pop(k, None)
    manifest: dict = {
        "transport": "mcumgr_smp",
        "format": "mcuboot_zip",
        "model": model,
        "version": version,
        "files": [entry],
    }
    if manifest_overrides:
        manifest.update(manifest_overrides)
    return raw_zip(manifest, {filename: bin_bytes})


def up(model, version, commit, body=None, token="t", notes=NOTES, transport=None):
    return anyio.run(
        firmware.upload,
        req(pkg() if body is None else body, token),
        model,
        version,
        commit,
        "2026-10-04T00:00:00Z",
        notes,
        transport,
    )


def edit(model, version, notes, token="t", transport=None):
    return anyio.run(firmware.edit, req(b"", token), model, version, notes, transport)


def status(f) -> int:
    with pytest.raises(HTTPException) as e:
        f()
    return e.value.status_code


def _load_vectors() -> dict:
    return json.loads(VECTORS_PATH.read_text(encoding="utf-8"))


def _valid_mcuboot_bin(name: str = "valid_basic") -> bytes:
    vec = next(v for v in _load_vectors()["mcuboot_images"] if v["name"] == name)
    return bytes.fromhex(vec["image_hex"])


def test_firmware(tmp_path, monkeypatch):
    monkeypatch.setattr(firmware, "DIR", tmp_path)
    monkeypatch.setattr(firmware, "TOKEN", "t")

    assert status(lambda: up("LR-X1", "20261004.010203-aaaaaaa", C1, token="x")) == 403
    assert status(lambda: up("LR-X1", "20261004-aaaaaaa", C1)) == 400          # the old revision format
    assert status(lambda: up("LR-X1", "20261004.010203-aaaaaaa+", C1)) == 400  # a dirty tree
    assert status(lambda: up("../x", "20261004.010203-aaaaaaa", C1)) == 400
    assert status(lambda: up("LR-X1", "20261004.010203-aaaaaaa", C2)) == 400   # commit not the version's
    assert status(lambda: up("LR-X1", "20261004.010203-aaaaaaa", C1, b"not a zip")) == 400
    assert status(lambda: up("LR-X1", "20261004.010203-aaaaaaa", C1, notes=" ")) == 400
    assert status(lambda: up("LR-X1", "20261004.010203-aaaaaaa", C1, notes="开关防抖 (#160)")) == 400  # an issue number
    assert anyio.run(firmware.versions, "LR-X1") == []
    assert status(lambda: anyio.run(firmware.latest, "LR-X1")) == 404
    up("LR-X1", "20261004.120000-bbbbbbb", C2)
    up("LR-X1", "20261004.010203-aaaaaaa", C1)  # uploaded later, older commit: not the newest
    assert status(lambda: up("LR-X1", "20261004.010203-aaaaaaa", C1)) == 409
    up("LR-P1", "20261005.000000-aaaaaaa", C1)
    m = anyio.run(firmware.latest, "LR-X1")
    assert (m["model"], m["version"], m["size"]) == ("LR-X1", "20261004.120000-bbbbbbb", len(pkg()))
    assert m["transport"] == "legacy_dfu"
    assert m["format"] == "legacy_dfu_zip"
    assert m["download_path"] == "/api/firmware/LR-X1/20261004.120000-bbbbbbb.zip"
    assert anyio.run(firmware.latest, "LR-P1")["version"] == "20261005.000000-aaaaaaa"
    assert Path(anyio.run(firmware.download, "LR-X1", m["version"]).path).read_bytes() == pkg()
    assert status(lambda: anyio.run(firmware.download, "LR-P1", m["version"])) == 404  # not the other model's
    vs = anyio.run(firmware.versions, "LR-X1")  # newest first, each with its notes
    assert [(v["version"], v["notes"]) for v in vs] == [("20261004.120000-bbbbbbb", NOTES), ("20261004.010203-aaaaaaa", NOTES)]
    assert [v["version"] for v in anyio.run(firmware.versions, "LR-P1")] == ["20261005.000000-aaaaaaa"]
    assert edit("LR-X1", "20261004.010203-aaaaaaa", "灯的含义改了")["notes"] == "灯的含义改了"
    assert anyio.run(firmware.versions, "LR-X1")[1]["notes"] == "灯的含义改了"
    assert anyio.run(firmware.versions, "LR-X1")[1]["sha256"] == vs[1]["sha256"]  # the package itself unchanged
    assert status(lambda: edit("LR-X1", "20261004.010203-aaaaaaa", "x", token="x")) == 403
    assert status(lambda: edit("LR-X1", "20261004.010203-aaaaaaa", "见 #148")) == 400
    assert status(lambda: edit("LR-X1", "20261009.000000-aaaaaaa", "x")) == 404

    # Pre-existing legacy .json without transport/format/download_path is normalized on read
    old_meta = {
        "model": "LR-P2",
        "version": "20260901.000000-aaaaaaa",
        "commit": C1,
        "built": "2026-09-01T00:00:00Z",
        "notes": "旧版固件",
        "size": len(pkg()),
        "sha256": hashlib.sha256(pkg()).hexdigest(),
        "uploaded": "2026-09-01T00:00:00+00:00",
    }
    (tmp_path / "LR-P2").mkdir()
    (tmp_path / "LR-P2" / "20260901.000000-aaaaaaa.zip").write_bytes(pkg())
    (tmp_path / "LR-P2" / "20260901.000000-aaaaaaa.json").write_text(json.dumps(old_meta), encoding="utf-8")
    old_latest = anyio.run(firmware.latest, "LR-P2")
    assert old_latest["transport"] == "legacy_dfu"
    assert old_latest["format"] == "legacy_dfu_zip"
    assert old_latest["download_path"] == "/api/firmware/LR-P2/20260901.000000-aaaaaaa.zip"

    monkeypatch.setattr(firmware, "TOKEN", "")
    assert status(lambda: up("LR-X1", "20261006.000000-aaaaaaa", C1, token="")) == 403  # no token set: no uploads


def test_zip_positive_validation_and_size_limits(tmp_path, monkeypatch):
    monkeypatch.setattr(firmware, "DIR", tmp_path)
    monkeypatch.setattr(firmware, "TOKEN", "t")

    basic_bin = _valid_mcuboot_bin("valid_basic")
    v = "20261007.000000-ccccccc"

    # Empty manifest.json is rejected (no longer accepted as legacy DFU)
    assert status(lambda: up("LR-R2C", v, C3, body=raw_zip({}))) == 400
    # Native NCS zip with `files` but missing `transport` is rejected (never misrouted to legacy_dfu!)
    ncs_untagged = raw_zip(
        {"format-version": 0, "files": [{"file": "app_update.bin", "image_index": 0, "size": len(basic_bin)}]},
        {"app_update.bin": basic_bin},
    )
    assert status(lambda: up("LR-R2C", v, C3, body=ncs_untagged)) == 400
    # Mixed legacy + NCS files in one manifest is rejected
    assert status(lambda: up("LR-R2C", v, C3, body=pkg(extra_manifest={"files": []}))) == 400
    # Mixed transport=mcumgr_smp + legacy `manifest` key is rejected
    assert status(lambda: up("LR-R2C", v, C3, body=mcuboot_zip(basic_bin, version=v, manifest_overrides={"manifest": {}}))) == 400
    # Legacy manifest missing bin_file / dat_file or referencing missing zip members or path traversal
    assert status(lambda: up("LR-R2C", v, C3, body=raw_zip({"manifest": {"application": {"bin_file": "a.bin"}}}, {"a.bin": b"x"}))) == 400
    assert status(lambda: up("LR-R2C", v, C3, body=raw_zip({"manifest": {"application": {"bin_file": "a.bin", "dat_file": "a.dat"}}}, {"a.bin": b"x"}))) == 400
    assert status(lambda: up("LR-R2C", v, C3, body=raw_zip({"manifest": {"application": {"bin_file": "../a.bin", "dat_file": "a.dat"}}}, {"../a.bin": b"x", "a.dat": b"y"}))) == 400

    # SMP zip MUST include all three integrity fields: size, sha256, mcuboot_hash
    for missing_key in ("size", "sha256", "mcuboot_hash"):
        bad_zip = mcuboot_zip(basic_bin, version=v, drop_entry_keys=(missing_key,))
        assert status(lambda z=bad_zip: up("LR-R2C", v, C3, body=z)) == 400, f"missing {missing_key} must 400"

    # Oversized manifest.json rejected with 400
    monkeypatch.setattr(firmware, "MAX_MANIFEST_BYTES", 64)
    assert status(lambda: up("LR-R2C", v, C3, body=pkg())) == 400
    monkeypatch.setattr(firmware, "MAX_MANIFEST_BYTES", 256 * 1024)

    # Oversized upload body rejected with 413
    monkeypatch.setattr(firmware, "MAX_UPLOAD_BYTES", 64)
    assert status(lambda: up("LR-R2C", v, C3, body=pkg())) == 413


def test_mcumgr_upload_validation_and_rejection(tmp_path, monkeypatch):
    monkeypatch.setattr(firmware, "DIR", tmp_path)
    monkeypatch.setattr(firmware, "TOKEN", "t")

    basic_bin = _valid_mcuboot_bin("valid_basic")
    prot_bin = _valid_mcuboot_bin("valid_with_protected_tlv")
    basic_hash = firmware.parse_mcuboot_image(basic_bin)["mcuboot_hash"]
    prot_hash = firmware.parse_mcuboot_image(prot_bin)["mcuboot_hash"]

    # 1. Raw signed .bin upload (basic)
    m_bin = up("LR-R2C", "20261004.010203-aaaaaaa", C1, body=basic_bin)
    assert m_bin["transport"] == "mcumgr_smp"
    assert m_bin["format"] == "mcuboot_bin"
    assert m_bin["download_path"] == "/api/firmware/LR-R2C/mcumgr_smp/20261004.010203-aaaaaaa.bin"
    assert m_bin["mcuboot_hash"] == basic_hash
    assert (tmp_path / "LR-R2C" / "mcumgr_smp" / "20261004.010203-aaaaaaa.bin").read_bytes() == basic_bin
    assert not (tmp_path / "LR-R2C" / "20261004.010203-aaaaaaa.json").exists()
    assert status(lambda: up("LR-R2C", "20261004.010203-aaaaaaa", C1, body=basic_bin)) == 409

    # 2. MCUboot .zip upload (with protected TLV 0x6908)
    z_body = mcuboot_zip(prot_bin, model="LR-R2C", version="20261005.010203-bbbbbbb")
    m_zip = up("LR-R2C", "20261005.010203-bbbbbbb", C2, body=z_body, transport="mcumgr_smp")
    assert m_zip["transport"] == "mcumgr_smp"
    assert m_zip["format"] == "mcuboot_zip"
    assert m_zip["download_path"] == "/api/firmware/LR-R2C/mcumgr_smp/20261005.010203-bbbbbbb.zip"
    assert m_zip["mcuboot_hash"] == prot_hash
    assert Path(anyio.run(firmware.download_mcumgr, "LR-R2C", "20261005.010203-bbbbbbb", "zip").path).read_bytes() == z_body
    assert status(lambda: anyio.run(firmware.download_mcumgr, "LR-R2C", "20261005.010203-bbbbbbb", "bin")) == 404
    assert Path(anyio.run(firmware.download_mcumgr, "LR-R2C", "20261004.010203-aaaaaaa", "bin").path).read_bytes() == basic_bin
    assert status(lambda: anyio.run(firmware.download_mcumgr, "LR-R2C", "20261004.010203-aaaaaaa", "zip")) == 404
    assert status(lambda: anyio.run(firmware.download_mcumgr, "LR-R2C", "20261004.010203-aaaaaaa", "tar")) == 400

    # 3. Corrupted MCUboot images from shared vectors are rejected as raw .bin AND inside .zip
    for bad in _load_vectors()["mcuboot_images"]:
        if bad["expect_valid"]:
            continue
        bad_bytes = bytes.fromhex(bad["image_hex"])
        assert status(lambda b=bad_bytes: up("LR-R2C", "20261006.000000-ccccccc", C3, body=b)) == 400
        wrapped = raw_zip(
            {
                "transport": "mcumgr_smp",
                "format": "mcuboot_zip",
                "files": [
                    {
                        "file": "app_update.bin",
                        "image_index": 0,
                        "size": len(bad_bytes),
                        "sha256": hashlib.sha256(bad_bytes).hexdigest(),
                        "mcuboot_hash": "0" * 64,
                    }
                ],
            },
            {"app_update.bin": bad_bytes},
        )
        assert status(lambda w=wrapped: up("LR-R2C", "20261006.000000-ccccccc", C3, body=w)) == 400

    # 4. Manifest mismatches, path traversal, and transport mismatches rejected
    v = "20261007.000000-ccccccc"
    assert status(lambda: up("LR-R2C", v, C3, body=mcuboot_zip(basic_bin, version=v, entry_overrides={"size": 1}))) == 400
    assert status(lambda: up("LR-R2C", v, C3, body=mcuboot_zip(basic_bin, version=v, entry_overrides={"sha256": "0" * 64}))) == 400
    assert status(lambda: up("LR-R2C", v, C3, body=mcuboot_zip(basic_bin, version=v, entry_overrides={"mcuboot_hash": "0" * 64}))) == 400
    assert status(lambda: up("LR-R2C", v, C3, body=mcuboot_zip(basic_bin, model="LR-N6", version=v))) == 400
    assert status(lambda: up("LR-R2C", v, C3, body=mcuboot_zip(basic_bin, version="20261008.000000-ccccccc"))) == 400
    assert status(lambda: up("LR-R2C", v, C3, body=raw_zip({"transport": "mcumgr_smp", "files": [{"file": "../evil.bin", "image_index": 0, "size": len(basic_bin), "sha256": hashlib.sha256(basic_bin).hexdigest(), "mcuboot_hash": basic_hash}]}, {"../evil.bin": basic_bin}))) == 400
    assert status(lambda: up("LR-R2C", v, C3, body=raw_zip({"transport": "unknown_proto"}))) == 400
    assert status(lambda: up("LR-R2C", v, C3, body=basic_bin, transport="legacy_dfu")) == 400
    assert status(lambda: up("LR-R2C", v, C3, body=pkg(), transport="mcumgr_smp")) == 400
    assert status(lambda: up("LR-R2C", v, C3, body=basic_bin, transport="bogus")) == 400


def test_mixed_model_isolation_and_pure_mcuboot_fallback(tmp_path, monkeypatch):
    monkeypatch.setattr(firmware, "DIR", tmp_path)
    monkeypatch.setattr(firmware, "TOKEN", "t")

    basic_bin = _valid_mcuboot_bin("valid_basic")
    prot_bin = _valid_mcuboot_bin("valid_with_protected_tlv")

    v1 = "20261004.010203-aaaaaaa"
    v2 = "20261005.010203-bbbbbbb"

    # Stage 1: Upload SMP package FIRST on LR-R2C (no legacy package uploaded yet!).
    # Omitted transport MUST return [] / 404 so legacy 1.9.x App NEVER sees an SMP package on a legacy/mixed model.
    up("LR-R2C", v1, C1, body=mcuboot_zip(basic_bin, model="LR-R2C", version=v1), notes="新通道同提交版本一")
    assert anyio.run(firmware.versions, "LR-R2C") == []
    assert status(lambda: anyio.run(firmware.latest, "LR-R2C")) == 404
    assert status(lambda: edit("LR-R2C", v1, "无通道参数误改")) == 404
    # Explicit transport=mcumgr_smp works immediately
    assert [x["version"] for x in anyio.run(firmware.versions, "LR-R2C", "mcumgr_smp")] == [v1]
    assert anyio.run(firmware.latest, "LR-R2C", "mcumgr_smp")["version"] == v1

    # Stage 2: Now upload same-version Legacy package AND a newer SMP version on LR-R2C
    up("LR-R2C", v1, C1, body=pkg(), notes="旧通道版本一")
    up("LR-R2C", v2, C2, body=prot_bin, notes="新通道版本二")

    # Omitted transport (1.9.x App) returns ONLY legacy_dfu
    default_list = anyio.run(firmware.versions, "LR-R2C")
    assert [(x["version"], x["transport"]) for x in default_list] == [(v1, "legacy_dfu")]
    default_latest = anyio.run(firmware.latest, "LR-R2C")
    assert (default_latest["version"], default_latest["transport"]) == (v1, "legacy_dfu")

    # Explicit transport=legacy_dfu
    leg_list = anyio.run(firmware.versions, "LR-R2C", "legacy_dfu")
    assert [(x["version"], x["transport"]) for x in leg_list] == [(v1, "legacy_dfu")]
    assert anyio.run(firmware.latest, "LR-R2C", "legacy_dfu")["version"] == v1

    # Explicit transport=mcumgr_smp
    smp_list = anyio.run(firmware.versions, "LR-R2C", "mcumgr_smp")
    assert [(x["version"], x["transport"], x["format"]) for x in smp_list] == [
        (v2, "mcumgr_smp", "mcuboot_bin"),
        (v1, "mcumgr_smp", "mcuboot_zip"),
    ]
    assert anyio.run(firmware.latest, "LR-R2C", "mcumgr_smp")["version"] == v2

    # Invalid transport returns 400 everywhere
    assert status(lambda: anyio.run(firmware.versions, "LR-R2C", "invalid")) == 400
    assert status(lambda: anyio.run(firmware.latest, "LR-R2C", "invalid")) == 400
    assert status(lambda: edit("LR-R2C", v1, "新说明", transport="invalid")) == 400

    # Notes PATCH targets the requested channel without disturbing the other channel
    assert edit("LR-R2C", v1, "旧通道更新说明")["notes"] == "旧通道更新说明"
    assert anyio.run(firmware.versions, "LR-R2C", "legacy_dfu")[0]["notes"] == "旧通道更新说明"
    assert anyio.run(firmware.versions, "LR-R2C", "mcumgr_smp")[1]["notes"] == "新通道同提交版本一"

    assert edit("LR-R2C", v1, "新通道更新说明", transport="mcumgr_smp")["notes"] == "新通道更新说明"
    assert anyio.run(firmware.versions, "LR-R2C", "mcumgr_smp")[1]["notes"] == "新通道更新说明"
    assert anyio.run(firmware.versions, "LR-R2C", "legacy_dfu")[0]["notes"] == "旧通道更新说明"

    # Pure SMP allowlisted models (LR-N6 and LR-N6-2022): omitted transport falls back to mcumgr_smp
    up("LR-N6", v1, C1, body=basic_bin, notes="N6 首发")
    up("LR-N6-2022", v2, C2, body=mcuboot_zip(prot_bin, model="LR-N6-2022", version=v2), notes="N6-2022 首发")
    assert anyio.run(firmware.latest, "LR-N6")["transport"] == "mcumgr_smp"
    assert [x["version"] for x in anyio.run(firmware.versions, "LR-N6")] == [v1]
    assert anyio.run(firmware.versions, "LR-N6", "legacy_dfu") == []
    assert status(lambda: anyio.run(firmware.latest, "LR-N6", "legacy_dfu")) == 404
    assert anyio.run(firmware.latest, "LR-N6-2022")["format"] == "mcuboot_zip"
    assert edit("LR-N6", v1, "N6 修正说明")["notes"] == "N6 修正说明"
    assert anyio.run(firmware.latest, "LR-N6", "mcumgr_smp")["notes"] == "N6 修正说明"


def test_firmware_http_routes_with_dots_in_version(tmp_path, monkeypatch):
    """Exercise real FastAPI routing so `{version}.{ext}` with a dot inside `{version}` is verified end-to-end."""
    monkeypatch.setattr(firmware, "DIR", tmp_path)
    monkeypatch.setattr(firmware, "TOKEN", "t")
    app = FastAPI()
    app.include_router(firmware.router)
    client = TestClient(app)

    basic_bin = _valid_mcuboot_bin("valid_basic")
    v1 = "20261004.010203-aaaaaaa"
    v2 = "20261005.010203-bbbbbbb"
    z_body = mcuboot_zip(basic_bin, model="LR-R2C", version=v2)

    r1 = client.post(
        "/api/firmware",
        params={"model": "LR-R2C", "version": v1, "commit": C1, "built": "2026-10-04T00:00:00Z", "notes": "bin 包"},
        headers={"X-Firmware-Token": "t"},
        content=basic_bin,
    )
    assert r1.status_code == 200
    assert r1.json()["download_path"] == f"/api/firmware/LR-R2C/mcumgr_smp/{v1}.bin"

    r2 = client.post(
        "/api/firmware",
        params={"model": "LR-R2C", "version": v2, "commit": C2, "built": "2026-10-05T00:00:00Z", "notes": "zip 包"},
        headers={"X-Firmware-Token": "t"},
        content=z_body,
    )
    assert r2.status_code == 200
    assert r2.json()["download_path"] == f"/api/firmware/LR-R2C/mcumgr_smp/{v2}.zip"

    dl_bin = client.get(f"/api/firmware/LR-R2C/mcumgr_smp/{v1}.bin")
    assert dl_bin.status_code == 200
    assert dl_bin.content == basic_bin
    assert dl_bin.headers["content-type"] == "application/octet-stream"

    dl_zip = client.get(f"/api/firmware/LR-R2C/mcumgr_smp/{v2}.zip")
    assert dl_zip.status_code == 200
    assert dl_zip.content == z_body
    assert dl_zip.headers["content-type"] == "application/zip"

    assert client.get(f"/api/firmware/LR-R2C/mcumgr_smp/{v1}.tar").status_code == 400
    assert client.get(f"/api/firmware/LR-R2C/mcumgr_smp/{v1}.zip").status_code == 404
    assert client.get("/api/firmware", params={"model": "LR-R2C", "transport": "bad"}).status_code == 400
    assert client.get("/api/firmware", params={"model": "LR-R2C"}).json() == []
    assert client.get("/api/firmware/latest", params={"model": "LR-R2C"}).status_code == 404
    assert client.get("/api/firmware/latest", params={"model": "LR-R2C", "transport": "mcumgr_smp"}).json()["version"] == v2

    patch_r = client.patch(
        f"/api/firmware/LR-R2C/{v1}",
        params={"notes": "HTTP 更新说明", "transport": "mcumgr_smp"},
        headers={"X-Firmware-Token": "t"},
    )
    assert patch_r.status_code == 200
    assert patch_r.json()["notes"] == "HTTP 更新说明"


# ---------------------------------------------------------------------------
# Reference CBOR + SMP + BLE Notify reassembler for shared test vector checks
# ---------------------------------------------------------------------------

def _from_json_cbor(val):
    if isinstance(val, dict):
        if list(val.keys()) == ["$bytes_hex"]:
            return bytes.fromhex(val["$bytes_hex"])
        return {k: _from_json_cbor(v) for k, v in val.items()}
    if isinstance(val, list):
        return [_from_json_cbor(v) for v in val]
    return val


def _cbor_encode_head(major: int, n: int) -> bytes:
    p = major << 5
    if n < 24:
        return bytes([p | n])
    if n <= 0xFF:
        return bytes([p | 24, n])
    if n <= 0xFFFF:
        return bytes([p | 25]) + struct.pack(">H", n)
    if n <= 0xFFFFFFFF:
        return bytes([p | 26]) + struct.pack(">I", n)
    return bytes([p | 27]) + struct.pack(">Q", n)


def _cbor_encode(val) -> bytes:
    if val is False:
        return b"\xf4"
    if val is True:
        return b"\xf5"
    if val is None:
        return b"\xf6"
    if isinstance(val, int):
        return _cbor_encode_head(0, val) if val >= 0 else _cbor_encode_head(1, -1 - val)
    if isinstance(val, bytes):
        return _cbor_encode_head(2, len(val)) + val
    if isinstance(val, str):
        raw = val.encode("utf-8")
        return _cbor_encode_head(3, len(raw)) + raw
    if isinstance(val, list):
        return _cbor_encode_head(4, len(val)) + b"".join(_cbor_encode(x) for x in val)
    if isinstance(val, dict):
        pairs = sorted(((_cbor_encode(k), _cbor_encode(v)) for k, v in val.items()), key=lambda kv: kv[0])
        return _cbor_encode_head(5, len(pairs)) + b"".join(k + v for k, v in pairs)
    raise TypeError(type(val))


def _cbor_decode(data: bytes) -> object:
    def read_arg(ai: int, pos: int) -> tuple[int, int]:
        if ai < 24:
            return ai, pos
        if ai == 24:
            return data[pos], pos + 1
        if ai == 25:
            return struct.unpack_from(">H", data, pos)[0], pos + 2
        if ai == 26:
            return struct.unpack_from(">I", data, pos)[0], pos + 4
        if ai == 27:
            return struct.unpack_from(">Q", data, pos)[0], pos + 8
        raise ValueError(f"unsupported CBOR additional info: {ai}")

    def parse(pos: int) -> tuple[object, int]:
        ib = data[pos]
        pos += 1
        major, ai = ib >> 5, ib & 0x1F
        if major == 0:
            return read_arg(ai, pos)
        if major == 1:
            n, pos = read_arg(ai, pos)
            return -1 - n, pos
        if major == 2:
            n, pos = read_arg(ai, pos)
            return data[pos : pos + n], pos + n
        if major == 3:
            n, pos = read_arg(ai, pos)
            return data[pos : pos + n].decode("utf-8"), pos + n
        if major == 4:
            if ai == 31:
                arr = []
                while data[pos] != 0xFF:
                    item, pos = parse(pos)
                    arr.append(item)
                return arr, pos + 1
            n, pos = read_arg(ai, pos)
            arr = []
            for _ in range(n):
                item, pos = parse(pos)
                arr.append(item)
            return arr, pos
        if major == 5:
            if ai == 31:
                obj = {}
                while data[pos] != 0xFF:
                    k, pos = parse(pos)
                    v, pos = parse(pos)
                    obj[k] = v
                return obj, pos + 1
            n, pos = read_arg(ai, pos)
            obj = {}
            for _ in range(n):
                k, pos = parse(pos)
                v, pos = parse(pos)
                obj[k] = v
            return obj, pos
        if major == 7:
            if ai == 20:
                return False, pos
            if ai == 21:
                return True, pos
            if ai in (22, 23):
                return None, pos
        raise ValueError(f"unsupported CBOR byte 0x{ib:02x}")

    val, end = parse(0)
    assert end == len(data), "trailing bytes in CBOR payload"
    return val


def _reassemble_smp(chunks: list[bytes], max_frame: int = 4096) -> bytes:
    buf = bytearray()
    expected: int | None = None
    for chunk in chunks:
        buf.extend(chunk)
        if expected is None and len(buf) >= 8:
            payload_len = struct.unpack_from(">H", buf, 2)[0]
            expected = 8 + payload_len
            if expected > max_frame:
                raise ValueError("bad_frame")
        if expected is not None and len(buf) > expected:
            raise ValueError("bad_frame")
    if expected is None or len(buf) != expected:
        raise ValueError("bad_frame")
    return bytes(buf)


def test_mcumgr_smp_shared_vectors_self_consistent():
    doc = _load_vectors()
    assert doc["schema_version"] == 1
    assert doc["protocol_version"] == 1
    assert doc["uuids"]["smp_service"] == "8D53DC1D-1DB7-4CD3-868B-8A527460AA84"
    assert doc["uuids"]["smp_characteristic"] == "DA2E7828-FBCE-4E01-AE9E-261174997C48"
    assert doc["smp_constants"]["min_first_upload_data_bytes"] == 32
    assert doc["smp_constants"]["img_mgmt_error_codes"] == {
        "no_tlvs": 4,
        "hash_not_found": 8,
        "invalid_offset": 20,
        "invalid_hash": 24,
    }

    # 1. CBOR deterministic round-trip vectors
    assert len(doc["cbor_vectors"]) >= 25
    for vec in doc["cbor_vectors"]:
        native = _from_json_cbor(vec["value"])
        encoded = _cbor_encode(native)
        assert encoded.hex() == vec["cbor_hex"], vec["name"]
        decoded = _cbor_decode(encoded)
        assert decoded == native, vec["name"]

    # 2. Indefinite-length decode-only vectors (Zephyr zcbor)
    assert len(doc["cbor_decode_only_vectors"]) >= 2
    for vec in doc["cbor_decode_only_vectors"]:
        decoded = _cbor_decode(bytes.fromhex(vec["cbor_hex"]))
        assert decoded == _from_json_cbor(vec["expected"]), vec["name"]

    # 3. SMP v1 and v2 frames (including final upload match=true/false/omitted & NCS img_mgmt error codes)
    frames_by_name = {}
    for f in doc["smp_frames"]:
        frames_by_name[f["name"]] = f
        body = _from_json_cbor(f["body"])
        cbor = _cbor_encode(body)
        assert cbor.hex() == f["body_cbor_hex"], f["name"]
        assert len(cbor) == f["len"], f["name"]
        byte0 = ((f["ver"] & 0x03) << 3) | (f["op"] & 0x07)
        hdr = struct.pack(">BBHHBB", byte0, f["flags"], f["len"], f["group"], f["seq"], f["id"])
        raw = hdr + cbor
        assert raw.hex() == f["frame_hex"], f["name"]
        b0, flags, length, group, seq, cmd_id = struct.unpack_from(">BBHHBB", raw, 0)
        assert ((b0 >> 3) & 0x03) == f["ver"]
        assert (b0 & 0x07) == f["op"]
        assert (flags, length, group, seq, cmd_id) == (f["flags"], f["len"], f["group"], f["seq"], f["id"])
        assert _cbor_decode(raw[8:]) == body

    for required in (
        "image_state_read_req_v1",
        "image_state_read_req_v2",
        "image_upload_first_req_v1",
        "image_upload_first_req_v2",
        "image_upload_resume_req_v2",
        "image_upload_final_rsp_v2_match_true",
        "image_upload_final_rsp_v2_match_false",
        "image_upload_final_rsp_v2_match_omitted",
        "image_upload_err_v1_rc",
        "image_upload_err_v2_group_err",
        "image_upload_err_v2_invalid_hash",
        "image_state_write_test_req_v2",
        "image_state_write_confirm_req_v2",
        "os_reset_req_v1",
        "os_reset_req_v2",
    ):
        assert required in frames_by_name

    # Verify off=0 upload requests carry >= 32 B data (complete MCUboot fixed header)
    for first_name in ("image_upload_first_req_v1", "image_upload_first_req_v2"):
        body = _from_json_cbor(frames_by_name[first_name]["body"])
        assert body["off"] == 0 and len(body["data"]) >= 32

    # Verify final upload match semantics vectors
    assert _from_json_cbor(frames_by_name["image_upload_final_rsp_v2_match_true"]["body"])["match"] is True
    assert _from_json_cbor(frames_by_name["image_upload_final_rsp_v2_match_false"]["body"])["match"] is False
    assert "match" not in _from_json_cbor(frames_by_name["image_upload_final_rsp_v2_match_omitted"]["body"])

    # Verify NCS img_mgmt.h error code alignment (rc=20 INVALID_OFFSET, rc=24 INVALID_HASH)
    assert _from_json_cbor(frames_by_name["image_upload_err_v2_group_err"]["body"]) == {"err": {"group": 1, "rc": 20}}
    assert _from_json_cbor(frames_by_name["image_upload_err_v2_invalid_hash"]["body"]) == {"err": {"group": 1, "rc": 24}}

    # 4. BLE Notify (downlink) reassembly vectors
    for rv in doc["reassembly_vectors"]:
        chunks = [bytes.fromhex(h) for h in rv["chunks_hex"]]
        if rv["expect_ok"]:
            assert _reassemble_smp(chunks).hex() == rv["expected_frame_hex"], rv["name"]
        else:
            with pytest.raises(ValueError, match=rv["expected_error"]):
                _reassemble_smp(chunks)

    # 5. Uplink MTU=23 write fragmentation vectors (off=0 with data >= 32B sliced into <=20B write chunks)
    assert len(doc["write_fragmentation_vectors"]) >= 2
    for wv in doc["write_fragmentation_vectors"]:
        att_payload = wv["att_payload"]
        assert wv["mtu"] == 23 and att_payload == 20
        chunks = [bytes.fromhex(h) for h in wv["write_chunks_hex"]]
        assert len(chunks) >= 2
        assert all(len(c) == att_payload for c in chunks[:-1])
        assert 1 <= len(chunks[-1]) <= att_payload
        joined = b"".join(chunks)
        assert joined.hex() == wv["frame_hex"], wv["name"]
        assert _reassemble_smp(chunks) == joined
        decoded_body = _cbor_decode(joined[8:])
        assert decoded_body["off"] == 0
        assert len(decoded_body["data"]) >= 32

    # 6. MCUboot valid and invalid images
    valid_count = invalid_count = 0
    for img in doc["mcuboot_images"]:
        raw = bytes.fromhex(img["image_hex"])
        if img["expect_valid"]:
            valid_count += 1
            parsed = firmware.parse_mcuboot_image(raw)
            assert len(raw) == img["size"]
            assert parsed["hdr_size"] == img["hdr_size"]
            assert parsed["img_size"] == img["img_size"]
            assert parsed["protect_tlv_size"] == img["protect_tlv_size"]
            assert parsed["tlv_total_size"] == img["tlv_total_size"]
            assert parsed["image_version"] == img["version"]
            assert parsed["file_sha256"] == img["file_sha256_hex"]
            assert parsed["mcuboot_hash"] == img["mcuboot_hash_hex"]
        else:
            invalid_count += 1
            with pytest.raises(ValueError):
                firmware.parse_mcuboot_image(raw)
    assert valid_count >= 2 and invalid_count >= 3
