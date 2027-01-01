"""Firmware packages for the BLE recorders, one shelf per model (LR-X1 = XIAO, LR-P1, LR-P2 and LR-P3 = ProMicro,
LR-R2C, LR-N6): lr_release.py uploads a build, the app asks for the newest one of its recorder's model and sends it
over Bluetooth. Legacy Adafruit DFU packages live at DATA/firmware/<model>/<version>.zip + .json; MCUboot SMP
packages (.zip or raw signed .bin) live in the isolated subdirectory DATA/firmware/<model>/mcumgr_smp/<version>.{zip|bin}
+ .json so both channels coexist cleanly for the same model and commit without older apps seeing MCUboot packages.
A version is lr.sh's firmware revision, YYYYMMDD.HHMMSS-<commit>: a later one sorts later as text."""
import datetime as dt
import hashlib
import hmac
import io
import json
import os
import re
import struct
import zipfile
from pathlib import Path, PurePosixPath

from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import FileResponse

router = APIRouter()
DIR = Path()  # DATA/firmware, set by server.py
TOKEN = os.environ.get("FIRMWARE_TOKEN", "")  # uploads need it on top of a tenant's token, which every phone holds; empty: no uploads
MODEL = re.compile(r"LR-[A-Z0-9]{1,8}(?:-[A-Z0-9]{1,8}){0,3}")
VERSION = re.compile(r"\d{8}\.\d{6}-[0-9a-f]{7,40}")  # no "+": a dirty tree's build is not one commit
HEX64 = re.compile(r"[0-9a-f]{64}")

TRANSPORT_LEGACY = "legacy_dfu"
TRANSPORT_MCUMGR = "mcumgr_smp"
VALID_TRANSPORTS = (TRANSPORT_LEGACY, TRANSPORT_MCUMGR)
MCUBOOT_DIR_NAME = "mcumgr_smp"

# Explicit allowlist of pure-SMP model families allowed to fall back to mcumgr_smp when `transport` is omitted.
# Legacy and dual-channel models (e.g. LR-R2C, LR-P1..P3, LR-N4, LR-X1) NEVER fall back to mcumgr_smp when
# `transport` is omitted, even if no legacy package has been uploaded yet.
SMP_DEFAULT_MODELS = frozenset({"LR-N6"})

MAX_UPLOAD_BYTES = 16 * 1024 * 1024
MAX_MANIFEST_BYTES = 256 * 1024
MCUBOOT_MAX_IMAGE_BYTES = 16 * 1024 * 1024

MCUBOOT_MAGIC = 0x96F3B83D
MCUBOOT_MAGIC_BYTES = struct.pack("<I", MCUBOOT_MAGIC)
MCUBOOT_HEADER_MIN_SIZE = 32
MCUBOOT_TLV_INFO_MAGIC = 0x6907
MCUBOOT_TLV_PROT_INFO_MAGIC = 0x6908
MCUBOOT_TLV_SHA256 = 0x0010


def check(model: str, version: str | None = None):
    if not MODEL.fullmatch(model) or version is not None and not VERSION.fullmatch(version):
        raise HTTPException(400, "model LR-<letters/digits>, version YYYYMMDD.HHMMSS-<commit> from a clean tree")


def check_transport(transport: str | None) -> str | None:
    if transport is not None and transport not in VALID_TRANSPORTS:
        raise HTTPException(400, f"transport must be one of: {', '.join(VALID_TRANSPORTS)}")
    return transport


def _is_smp_default_model(model: str) -> bool:
    return model in SMP_DEFAULT_MODELS or any(model.startswith(f"{prefix}-") for prefix in SMP_DEFAULT_MODELS)


def allowed(request: Request, notes: str):
    """Writes need the firmware token, and notes the people with the recorder can read: no issue numbers
    (lr_release.py's docstring says how to write them)."""
    if not TOKEN or not hmac.compare_digest(request.headers.get("x-firmware-token", ""), TOKEN):
        raise HTTPException(403, "X-Firmware-Token required")
    if not notes.strip() or re.search(r"#\d", notes):
        raise HTTPException(400, "notes: what the people with the recorder notice, without issue numbers")


async def _read_body_limited(request: Request) -> bytes:
    cl = request.headers.get("content-length")
    if cl is not None:
        try:
            if int(cl) > MAX_UPLOAD_BYTES:
                raise HTTPException(413, "firmware package exceeds size limit")
        except ValueError:
            pass
    buf = bytearray()
    async for chunk in request.stream():
        buf.extend(chunk)
        if len(buf) > MAX_UPLOAD_BYTES:
            raise HTTPException(413, "firmware package exceeds size limit")
    return bytes(buf)


def _walk_tlv_entries(data: bytes, start: int, end: int) -> list[tuple[int, bytes]]:
    entries: list[tuple[int, bytes]] = []
    pos = start
    while pos < end:
        if pos + 4 > end:
            raise ValueError("truncated MCUboot TLV entry header")
        tlv_type, tlv_len = struct.unpack_from("<HH", data, pos)
        pos += 4
        if pos + tlv_len > end:
            raise ValueError("truncated MCUboot TLV entry payload")
        entries.append((tlv_type, data[pos : pos + tlv_len]))
        pos += tlv_len
    return entries


def parse_mcuboot_image(data: bytes) -> dict:
    """Validate an MCUboot signed image binary (header magic 0x96f3b83d, optional 0x6908 protected TLV,
    0x6907 unprotected TLV, and IMAGE_TLV_SHA256 0x10 matching SHA256(bin[0:hdr_size+img_size+protect_tlv_size]))."""
    if len(data) < MCUBOOT_HEADER_MIN_SIZE:
        raise ValueError("MCUboot image too short for header")
    (
        magic,
        _load_addr,
        hdr_size,
        protect_tlv_size,
        img_size,
        _flags,
        ver_major,
        ver_minor,
        ver_rev,
        ver_build,
        _pad,
    ) = struct.unpack_from("<IIHHIIBBHII", data, 0)
    if magic != MCUBOOT_MAGIC:
        raise ValueError("bad MCUboot image magic")
    if hdr_size < MCUBOOT_HEADER_MIN_SIZE or img_size <= 0:
        raise ValueError("invalid MCUboot header sizes")
    prot_start = hdr_size + img_size
    if prot_start > len(data):
        raise ValueError("truncated MCUboot image payload")
    if protect_tlv_size > 0:
        if protect_tlv_size < 4 or prot_start + protect_tlv_size > len(data):
            raise ValueError("truncated MCUboot protected TLV area")
        prot_magic, prot_tot = struct.unpack_from("<HH", data, prot_start)
        if prot_magic != MCUBOOT_TLV_PROT_INFO_MAGIC:
            raise ValueError("bad MCUboot protected TLV magic")
        if prot_tot != protect_tlv_size:
            raise ValueError("MCUboot protected TLV size mismatch")
        _walk_tlv_entries(data, prot_start + 4, prot_start + prot_tot)

    tlv_start = prot_start + protect_tlv_size
    if tlv_start + 4 > len(data):
        raise ValueError("truncated MCUboot TLV info header")
    tlv_magic, tlv_tot = struct.unpack_from("<HH", data, tlv_start)
    if tlv_magic != MCUBOOT_TLV_INFO_MAGIC:
        raise ValueError("bad MCUboot TLV info magic")
    if tlv_tot < 4 or tlv_start + tlv_tot > len(data):
        raise ValueError("truncated MCUboot TLV area")

    entries = _walk_tlv_entries(data, tlv_start + 4, tlv_start + tlv_tot)
    sha_entries = [val for t, val in entries if t == MCUBOOT_TLV_SHA256]
    if len(sha_entries) != 1 or len(sha_entries[0]) != 32:
        raise ValueError("missing or invalid MCUboot IMAGE_TLV_SHA256")
    tlv_sha256 = sha_entries[0]
    computed = hashlib.sha256(data[:tlv_start]).digest()
    if not hmac.compare_digest(computed, tlv_sha256):
        raise ValueError("MCUboot IMAGE_TLV_SHA256 mismatch")

    return {
        "hdr_size": hdr_size,
        "img_size": img_size,
        "protect_tlv_size": protect_tlv_size,
        "tlv_total_size": tlv_tot,
        "image_version": f"{ver_major}.{ver_minor}.{ver_rev}+{ver_build}",
        "mcuboot_hash": tlv_sha256.hex(),
        "file_sha256": hashlib.sha256(data).hexdigest(),
    }


def _safe_zip_member(name: object, label: str = "manifest file path") -> str:
    if not isinstance(name, str) or not name or "\\" in name or name.startswith("/"):
        raise HTTPException(400, f"invalid {label}")
    parts = PurePosixPath(name).parts
    if not parts or any(p in ("..", "", "/") for p in parts):
        raise HTTPException(400, f"invalid {label}")
    return name


def _validate_legacy_zip(zf: zipfile.ZipFile, names: set[str], manifest: dict) -> tuple[str, str, str, str | None]:
    """Positive validation for Adafruit/Nordic legacy DFU zip (matches firmware/devkit/lr_dfu.py)."""
    if "files" in manifest:
        raise HTTPException(400, "ambiguous manifest: NCS files list requires transport=mcumgr_smp")
    inner = manifest.get("manifest")
    if not isinstance(inner, dict):
        raise HTTPException(400, "legacy DFU manifest.json requires manifest.application")
    app = inner.get("application")
    if not isinstance(app, dict):
        raise HTTPException(400, "legacy DFU manifest.json requires manifest.application")
    bin_file = _safe_zip_member(app.get("bin_file"), "legacy DFU bin_file")
    dat_file = _safe_zip_member(app.get("dat_file"), "legacy DFU dat_file")
    if bin_file not in names or dat_file not in names:
        raise HTTPException(400, "legacy DFU manifest bin_file or dat_file missing from zip")
    bin_info = zf.getinfo(bin_file)
    dat_info = zf.getinfo(dat_file)
    if bin_info.file_size <= 0 or bin_info.file_size > MCUBOOT_MAX_IMAGE_BYTES:
        raise HTTPException(400, "legacy DFU bin_file size invalid")
    if dat_info.file_size <= 0 or dat_info.file_size > MAX_MANIFEST_BYTES:
        raise HTTPException(400, "legacy DFU dat_file size invalid")
    return TRANSPORT_LEGACY, "legacy_dfu_zip", "zip", None


def _validate_mcuboot_zip(
    zf: zipfile.ZipFile, names: set[str], manifest: dict, model: str, version: str
) -> tuple[str, str, str, str]:
    if "manifest" in manifest:
        raise HTTPException(400, "ambiguous manifest: cannot combine legacy manifest with transport=mcumgr_smp")
    if "format" in manifest and manifest["format"] != "mcuboot_zip":
        raise HTTPException(400, "MCUboot zip manifest format must be mcuboot_zip")
    if "model" in manifest and manifest["model"] != model:
        raise HTTPException(400, "manifest model does not match query model")
    if "version" in manifest and manifest["version"] != version:
        raise HTTPException(400, "manifest version does not match query version")

    files = manifest.get("files")
    if not isinstance(files, list) or not files:
        raise HTTPException(400, "MCUboot manifest requires non-empty files list")
    primary = [
        f
        for f in files
        if isinstance(f, dict)
        and not isinstance(f.get("image_index", 0), bool)
        and f.get("image_index", 0) == 0
    ]
    if len(primary) != 1:
        raise HTTPException(400, "MCUboot manifest requires exactly one image_index=0 entry")
    entry = primary[0]
    member = _safe_zip_member(entry.get("file"), "MCUboot manifest file path")
    if member not in names:
        raise HTTPException(400, f"MCUboot image {member} missing from zip")
    info = zf.getinfo(member)
    if info.file_size <= 0 or info.file_size > MCUBOOT_MAX_IMAGE_BYTES:
        raise HTTPException(400, "MCUboot image size invalid")

    # All three integrity fields are required on the primary MCUboot zip entry
    if "size" not in entry or "sha256" not in entry or "mcuboot_hash" not in entry:
        raise HTTPException(400, "MCUboot manifest primary entry requires size, sha256, and mcuboot_hash")

    bin_bytes = zf.read(member)

    size_val = entry["size"]
    if isinstance(size_val, bool) or not isinstance(size_val, int) or size_val != len(bin_bytes):
        raise HTTPException(400, "MCUboot manifest size mismatch")

    sha_val = entry["sha256"]
    if not isinstance(sha_val, str) or not HEX64.fullmatch(sha_val.lower()):
        raise HTTPException(400, "MCUboot manifest sha256 invalid")
    if not hmac.compare_digest(sha_val.lower(), hashlib.sha256(bin_bytes).hexdigest()):
        raise HTTPException(400, "MCUboot manifest sha256 mismatch")

    try:
        parsed = parse_mcuboot_image(bin_bytes)
    except ValueError as exc:
        raise HTTPException(400, f"invalid MCUboot image: {exc}")

    mh_val = entry["mcuboot_hash"]
    if not isinstance(mh_val, str) or not HEX64.fullmatch(mh_val.lower()):
        raise HTTPException(400, "MCUboot manifest mcuboot_hash invalid")
    if not hmac.compare_digest(mh_val.lower(), parsed["mcuboot_hash"]):
        raise HTTPException(400, "MCUboot manifest mcuboot_hash mismatch")

    return TRANSPORT_MCUMGR, "mcuboot_zip", "zip", parsed["mcuboot_hash"]


def _inspect_upload(body: bytes, model: str, version: str) -> tuple[str, str, str, str | None]:
    """Identify upload package channel/format with positive validation for both legacy DFU and MCUboot SMP."""
    if len(body) > MAX_UPLOAD_BYTES:
        raise HTTPException(413, "firmware package exceeds size limit")

    try:
        zf = zipfile.ZipFile(io.BytesIO(body))
    except zipfile.BadZipFile:
        zf = None

    if zf is not None:
        with zf:
            names = set(zf.namelist())
            if "manifest.json" not in names:
                raise HTTPException(400, "not a DFU package (lr.sh pkg)")
            manifest_info = zf.getinfo("manifest.json")
            if manifest_info.file_size <= 0 or manifest_info.file_size > MAX_MANIFEST_BYTES:
                raise HTTPException(400, "manifest.json exceeds size limit or is empty")
            try:
                manifest = json.loads(zf.read("manifest.json").decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                raise HTTPException(400, "invalid manifest.json")
            if not isinstance(manifest, dict):
                raise HTTPException(400, "manifest.json must be a JSON object")

            m_transport = manifest.get("transport")
            if m_transport is None or m_transport == TRANSPORT_LEGACY:
                return _validate_legacy_zip(zf, names, manifest)
            if m_transport == TRANSPORT_MCUMGR:
                return _validate_mcuboot_zip(zf, names, manifest, model, version)
            raise HTTPException(400, f"unsupported manifest transport: {m_transport}")

    if body.startswith(MCUBOOT_MAGIC_BYTES):
        if len(body) > MCUBOOT_MAX_IMAGE_BYTES:
            raise HTTPException(400, "MCUboot image exceeds size limit")
        try:
            parsed = parse_mcuboot_image(body)
        except ValueError as exc:
            raise HTTPException(400, f"invalid MCUboot image: {exc}")
        return TRANSPORT_MCUMGR, "mcuboot_bin", "bin", parsed["mcuboot_hash"]

    raise HTTPException(400, "not a DFU package (lr.sh pkg) or signed MCUboot .bin")


def _channel_dir(model: str, transport: str) -> Path:
    return DIR / model if transport == TRANSPORT_LEGACY else DIR / model / MCUBOOT_DIR_NAME


def _normalize_meta(raw: dict, transport: str, channel_dir: Path) -> dict:
    meta = dict(raw)
    meta.setdefault("transport", transport)
    if transport == TRANSPORT_LEGACY:
        meta.setdefault("format", "legacy_dfu_zip")
        meta.setdefault("download_path", f"/api/firmware/{meta['model']}/{meta['version']}.zip")
    else:
        fmt = meta.get("format")
        if fmt == "mcuboot_bin":
            ext = "bin"
        elif fmt == "mcuboot_zip":
            ext = "zip"
        else:
            ext = "bin" if (channel_dir / f"{meta['version']}.bin").exists() else "zip"
            meta["format"] = "mcuboot_bin" if ext == "bin" else "mcuboot_zip"
        meta.setdefault("download_path", f"/api/firmware/{meta['model']}/{MCUBOOT_DIR_NAME}/{meta['version']}.{ext}")
    return meta


def _list_channel(model: str, transport: str) -> list[dict]:
    d = _channel_dir(model, transport)
    if not d.exists():
        return []
    return [_normalize_meta(json.loads(p.read_text(encoding="utf-8")), transport, d)
            for p in sorted(d.glob("*.json"), reverse=True)]


def _select_versions(model: str, transport: str | None) -> list[dict]:
    if transport is not None:
        return _list_channel(model, transport)
    legacy = _list_channel(model, TRANSPORT_LEGACY)
    if legacy:
        return legacy
    if _is_smp_default_model(model):
        return _list_channel(model, TRANSPORT_MCUMGR)
    return []


@router.post("/api/firmware")
async def upload(request: Request, model: str, version: str, commit: str, built: str, notes: str,
                 transport: str | None = None):
    """One DFU (.zip) or MCUboot SMP (.zip/.bin) firmware package as the body; a version is published once per channel."""
    allowed(request, notes)
    check(model, version)
    check_transport(transport)
    if not re.fullmatch(r"[0-9a-f]{40}", commit) or not commit.startswith(version.split("-")[1]):
        raise HTTPException(400, "commit: the full hash of the version's commit")
    body = await _read_body_limited(request)
    detected_transport, fmt, ext, mcuboot_hash = _inspect_upload(body, model, version)
    if transport is not None and transport != detected_transport:
        raise HTTPException(400, f"package is {detected_transport}, not {transport}")

    d = _channel_dir(model, detected_transport)
    if (d / f"{version}.json").exists():
        raise HTTPException(409, f"{model} {version} ({detected_transport}) is uploaded already")

    download_path = (
        f"/api/firmware/{model}/{version}.zip"
        if detected_transport == TRANSPORT_LEGACY
        else f"/api/firmware/{model}/{MCUBOOT_DIR_NAME}/{version}.{ext}"
    )
    meta = {
        "model": model,
        "version": version,
        "commit": commit,
        "built": built,
        "notes": notes,
        "size": len(body),
        "sha256": hashlib.sha256(body).hexdigest(),
        "uploaded": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
        "transport": detected_transport,
        "format": fmt,
        "download_path": download_path,
    }
    if mcuboot_hash is not None:
        meta["mcuboot_hash"] = mcuboot_hash

    d.mkdir(parents=True, exist_ok=True)
    (d / f"{version}.{ext}").write_bytes(body)
    (d / f"{version}.json").write_text(json.dumps(meta, ensure_ascii=False, indent=1), encoding="utf-8")
    return meta


@router.get("/api/firmware")
async def versions(model: str, transport: str | None = None):
    """A model's packages, newest first: the app's firmware page lists them with their notes."""
    check(model)
    check_transport(transport)
    return _select_versions(model, transport)


@router.patch("/api/firmware/{model}/{version}")
async def edit(request: Request, model: str, version: str, notes: str, transport: str | None = None):
    """New notes for a published version (lr_release.py --version); the package stays as it is."""
    allowed(request, notes)
    check(model, version)
    check_transport(transport)
    if transport is not None:
        candidates = [transport]
    elif _is_smp_default_model(model):
        candidates = [TRANSPORT_LEGACY, TRANSPORT_MCUMGR]
    else:
        candidates = [TRANSPORT_LEGACY]
    for ch in candidates:
        d = _channel_dir(model, ch)
        p = d / f"{version}.json"
        if p.exists():
            meta = _normalize_meta(json.loads(p.read_text(encoding="utf-8")), ch, d) | {"notes": notes}
            p.write_text(json.dumps(meta, ensure_ascii=False, indent=1), encoding="utf-8")
            return meta
    raise HTTPException(404, "no such firmware")


@router.get("/api/firmware/latest")
async def latest(model: str, transport: str | None = None):
    """The newest package of a model (what the app compares with its recorder's revision), or 404."""
    check(model)
    check_transport(transport)
    items = _select_versions(model, transport)
    if not items:
        raise HTTPException(404, f"no firmware for {model}")
    return items[0]


@router.get("/api/firmware/{model}/{version}.zip")
async def download(model: str, version: str):
    """Download a legacy DFU firmware zip package."""
    check(model, version)
    p = DIR / model / f"{version}.zip"
    if not (DIR / model / f"{version}.json").exists():
        raise HTTPException(404, "no such firmware")
    return FileResponse(p, media_type="application/zip", filename=f"{model}-{version}.zip")


@router.get("/api/firmware/{model}/mcumgr_smp/{version}.{ext}")
async def download_mcumgr(model: str, version: str, ext: str):
    """Download an MCUboot SMP firmware package (.zip or signed .bin)."""
    check(model, version)
    if ext not in ("zip", "bin"):
        raise HTTPException(400, "extension must be zip or bin")
    d = _channel_dir(model, TRANSPORT_MCUMGR)
    p = d / f"{version}.{ext}"
    if not (d / f"{version}.json").exists() or not p.exists():
        raise HTTPException(404, "no such firmware")
    media_type = "application/zip" if ext == "zip" else "application/octet-stream"
    return FileResponse(p, media_type=media_type, filename=f"{model}-{version}.{ext}")
