"""LR v2 offline tenant-certificate client (docs/PROTOCOLS.md §9) and shared BLE transport (Bleak + optional Bumble HCI).

Handles v2 tenant-certificate authentication transparently for all devkit host tools (lr_sync.py, lr_smp.py,
lr_listen.py, lr_power.py, lr_dfu.py): if the connected recorder exposes the AUTH characteristic (7c3e0006), runs
HELLO -> CHALLENGE -> CERT_PROOF -> READY -> LESC encrypt/pair -> PROVE_SECURE -> RESULT before returning the link;
legacy boards without AUTH skip authentication untouched.

Quick commands:
    uv run --no-project --with cryptography python lr_auth.py --selftest
    uv run --no-project --with cryptography python lr_auth.py fetch --server URL --token TOKEN
    uv run --no-project --with bleak python lr_auth.py scan [--seconds 6] [--hci PORT]
    uv run --no-project --with bleak --with cryptography python lr_auth.py auth --name LR-R2C-XXXX [--hci PORT]

Environment fallbacks (overridden by CLI flags):
    LR_SERVER       Base URL of the AllDayRec server for fetching a v2 tenant certificate
    LR_TOKEN        Bearer token with 'use' permission for POST /api/recorder-ownership/certificate
    LR_AUTH_CACHE   Local JSON cache path (default: ~/.config/alldayrec/lr_auth_v2.json, mode 0600)
    LR_HCI          Optional serial HCI port for Bumble (e.g. /dev/cu.usbmodem... or 'auto' for ESP32-S3 VHCI)
    LR_HCI_KEYS     Bumble bond store JSON path (default: ~/.config/alldayrec/bumble_keys.json, mode 0600)
"""
from __future__ import annotations

import argparse
import asyncio
import base64
import hashlib
import json
import os
import struct
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Optional

U = lambda n: f"7c3e{n:04x}-1a2b-4c5d-8e9f-6c6976657265"
LR_SVC = U(0)
LR_TIME = U(1)
LR_CTRL = U(2)
LR_DATA = U(3)
LR_LIVE = U(4)
LR_FIND = U(5)
LR_AUTH = U(6)
LR_AUTH_SECURE = U(7)

_SIG = lambda n: f"0000{n:04x}-0000-1000-8000-00805f9b34fb"
FW_REV_UUID = _SIG(0x2A26)
BATT_UUID = _SIG(0x2A19)

PROTO_V2 = 2
CERT_VERSION = 1
CERT_LEN = 177
CERT_LIFETIME_S = 100 * 365 * 86400
CHUNK_DATA = 14
FRAME_HDR = 6

MSG_HELLO = 1
MSG_CHALLENGE = 2
MSG_CERT_PROOF = 3
MSG_READY = 4
MSG_PROVE_SECURE = 5
MSG_RESULT = 6
MSG_ERROR = 7

MSG_SIZES = {
    MSG_HELLO: 1,
    MSG_CHALLENGE: 34,
    MSG_CERT_PROOF: 241,
    MSG_READY: 33,
    MSG_PROVE_SECURE: 64,
    MSG_RESULT: 2,
    MSG_ERROR: 2,
}

BEAN_STATES = {0: "UNBOUND", 1: "BOUND", 2: "REBIND_PENDING"}
OUTCOMES = {
    0: "authorized",
    1: "claimed",
    2: "rebound_same_tenant_preserved",
    3: "rebound_new_tenant_wiped",
}
ERROR_STATUS = {
    1: "unsupported_version",
    2: "bad_frame",
    5: "invalid_signature_or_cert",
    7: "encryption_required",
    8: "denied_other_tenant",
    9: "busy",
    10: "timeout",
    11: "persist_failed",
    12: "erase_or_verify_failed",
}
CHARGE_NAMES = {0: "battery", 1: "charging", 2: "full", 3: "usb_idle"}

DEFAULT_CACHE = Path("~/.config/alldayrec/lr_auth_v2.json").expanduser()
DEFAULT_HCI_KEYS = Path("~/.config/alldayrec/bumble_keys.json").expanduser()
DEFAULT_LOCAL_ADDR = "F0:F1:F2:F3:F4:F7"


class AuthError(RuntimeError):
    """Protocol, certificate, or authorization error during v2 tenant-cert handshake."""

    def __init__(self, message: str, *, status: int | None = None, failed_type: int | None = None):
        super().__init__(message)
        self.status = status
        self.failed_type = failed_type


@dataclass
class AuthMaterial:
    phone_priv: bytes
    phone_pub: bytes
    cert: bytes
    tenant_id: str = ""
    tenant_id_hash: bytes = b""
    tenant_root_pub: bytes = b""
    issued_at: int = 0
    expires_at: int = 0
    server: str = ""


@dataclass
class AuthResult:
    bean_state: int
    erase_required: bool
    outcome: int

    @property
    def bean_state_name(self) -> str:
        return BEAN_STATES.get(self.bean_state, str(self.bean_state))

    @property
    def outcome_name(self) -> str:
        return OUTCOMES.get(self.outcome, str(self.outcome))


@dataclass
class AuthOptions:
    server: str | None = None
    token: str | None = None
    auth_cache: Path | None = None
    allow_erase: bool = False
    hci: str | None = None
    hci_keys: Path | None = None


# ---- Ed25519 helpers (lazy import so non-auth selftests need no extra packages) ----------------------------------

def _ed25519():
    try:
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
        return Ed25519PrivateKey, Ed25519PublicKey
    except ImportError as e:
        raise AuthError(
            "missing 'cryptography' package for LR v2 tenant-certificate auth; "
            "run with: uv run --no-project --with bleak --with cryptography python ..."
        ) from e


def b64url_encode(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def b64url_decode(s: str, expected_len: int | None = None) -> bytes:
    if not isinstance(s, str) or "=" in s:
        raise AuthError("invalid unpadded base64url string")
    pad = "=" * (-len(s) % 4)
    try:
        raw = base64.urlsafe_b64decode(s + pad)
    except Exception as e:
        raise AuthError(f"invalid base64url encoding: {e}") from e
    if b64url_encode(raw) != s:
        raise AuthError("non-canonical base64url encoding")
    if expected_len is not None and len(raw) != expected_len:
        raise AuthError(f"expected {expected_len} bytes, got {len(raw)}")
    return raw


def parse_cert(cert: bytes, *, verify_sig: bool = True, now: int | None = None) -> dict[str, Any]:
    """Parse and validate a 177-byte LR v2 tenant certificate (docs/PROTOCOLS.md §9.B)."""
    if len(cert) != CERT_LEN:
        raise AuthError(f"certificate must be {CERT_LEN} B, got {len(cert)} B")
    version = cert[0]
    if version != CERT_VERSION:
        raise AuthError(f"unsupported cert_version {version}")
    tenant_id_hash = cert[1:33]
    tenant_root_pub = cert[33:65]
    phone_pub = cert[65:97]
    issued_at, expires_at = struct.unpack_from("<QQ", cert, 97)
    cert_sig = cert[113:177]
    if expires_at != issued_at + CERT_LIFETIME_S:
        raise AuthError("certificate expires_at does not match fixed 100-year lifetime")
    if now is not None and not (issued_at <= now < expires_at):
        raise AuthError(f"certificate not valid at {now} (valid [{issued_at}, {expires_at}))")
    if verify_sig:
        _, Ed25519PublicKey = _ed25519()
        try:
            Ed25519PublicKey.from_public_bytes(phone_pub)
            root_pk = Ed25519PublicKey.from_public_bytes(tenant_root_pub)
            root_pk.verify(cert_sig, b"LR2/CERT" + cert[:113])
        except Exception as e:
            raise AuthError(f"invalid certificate signature or key: {e}") from e
    return {
        "cert_version": version,
        "tenant_id_hash": tenant_id_hash,
        "tenant_root_pub": tenant_root_pub,
        "phone_pub": phone_pub,
        "issued_at": issued_at,
        "expires_at": expires_at,
        "cert_sig": cert_sig,
        "cert_hash": hashlib.sha256(cert).digest(),
    }


def sign_proof(phone_priv: bytes, challenge: bytes, cert: bytes) -> bytes:
    """Compute proof_sig = Sign(phone_priv, 'LR2/PROOF' || CHALLENGE || SHA256(cert))."""
    if len(challenge) != MSG_SIZES[MSG_CHALLENGE]:
        raise AuthError(f"bad CHALLENGE size {len(challenge)}")
    Ed25519PrivateKey, _ = _ed25519()
    cert_hash = hashlib.sha256(cert).digest()
    return Ed25519PrivateKey.from_private_bytes(phone_priv).sign(b"LR2/PROOF" + challenge + cert_hash)


def sign_secure(phone_priv: bytes, challenge: bytes, ready: bytes, cert: bytes) -> bytes:
    """Compute secure_sig = Sign(phone_priv, 'LR2/SEC' || CHALLENGE || READY || SHA256(cert))."""
    if len(challenge) != MSG_SIZES[MSG_CHALLENGE] or len(ready) != MSG_SIZES[MSG_READY]:
        raise AuthError("bad CHALLENGE or READY size")
    Ed25519PrivateKey, _ = _ed25519()
    cert_hash = hashlib.sha256(cert).digest()
    return Ed25519PrivateKey.from_private_bytes(phone_priv).sign(b"LR2/SEC" + challenge + ready + cert_hash)


# ---- Wire framing & reassembly (docs/PROTOCOLS.md §9.B) ----------------------------------------------------------

def encode_frames(msg_type: int, body: bytes) -> list[bytes]:
    want = MSG_SIZES.get(msg_type)
    if want is not None and len(body) != want:
        raise AuthError(f"msg type {msg_type} body must be {want} B, got {len(body)} B")
    total = len(body)
    return [
        struct.pack("<BBHH", PROTO_V2, msg_type, off, total) + body[off:off + CHUNK_DATA]
        for off in range(0, total, CHUNK_DATA)
    ]


class Reassembler:
    """Single-message-in-flight ATT frame reassembler for AUTH indications."""

    def __init__(self):
        self.reset()

    def reset(self):
        self.kind: int | None = None
        self.total: int = 0
        self.buf = bytearray()

    def feed(self, frame: bytes) -> tuple[int, bytes] | None:
        if len(frame) <= FRAME_HDR:
            self.reset()
            raise AuthError(f"AUTH frame too short ({len(frame)} B)")
        ver, kind, off, total = struct.unpack_from("<BBHH", frame, 0)
        chunk = frame[FRAME_HDR:]
        if ver != PROTO_V2:
            self.reset()
            raise AuthError(f"unexpected AUTH protocol version {ver}")
        expected = MSG_SIZES.get(kind)
        if expected is None or total != expected:
            self.reset()
            raise AuthError(f"unexpected AUTH message type {kind} total {total}")
        if self.kind is None:
            if off != 0:
                self.reset()
                raise AuthError(f"first AUTH frame offset {off} != 0")
            self.kind = kind
            self.total = total
            self.buf = bytearray()
        elif kind != self.kind or total != self.total or off != len(self.buf):
            self.reset()
            raise AuthError(f"out-of-order AUTH frame (type={kind}, off={off}, expected={len(self.buf)})")
        if len(chunk) != min(CHUNK_DATA, total - off):
            self.reset()
            raise AuthError(f"bad AUTH chunk length {len(chunk)} at off {off}/{total}")
        self.buf.extend(chunk)
        if len(self.buf) == self.total:
            res = (self.kind, bytes(self.buf))
            self.reset()
            return res
        return None


def parse_status(payload: bytes) -> dict[str, Any] | None:
    """Decode manufacturer 0xFFFF lr_status payload (transport.c: flags, mv/20, -store_err[, exact_mv])."""
    if not payload or len(payload) < 3:
        return None
    flags, mv20, store_err = payload[0], payload[1], payload[2]
    chg = (flags >> 3) & 3
    res: dict[str, Any] = {
        "flags": flags,
        "bound": bool(flags & (1 << 0)),
        "connected": bool(flags & (1 << 1)),
        "paused": bool(flags & (1 << 2)),
        "charge": chg,
        "charge_name": CHARGE_NAMES.get(chg, str(chg)),
        "auths": bool(flags & (1 << 5)),
        "claimed": bool(flags & (1 << 6)),
        "debug": bool(flags & (1 << 7)),
        "mv20_mv": mv20 * 20,
        "store_err": -store_err,
        "raw_hex": payload.hex(),
    }
    if len(payload) >= 5:
        res["exact_mv"] = struct.unpack_from("<H", payload, 3)[0]
    return res


def format_status(st: dict[str, Any] | None) -> str:
    if not st:
        return "no-status"
    mv = f"{st['exact_mv']}mV" if st.get("exact_mv") else f"~{st['mv20_mv']}mV"
    bits = []
    if st["bound"]:
        bits.append("bound")
    if st["connected"]:
        bits.append("conn")
    if st["paused"]:
        bits.append("paused")
    if st["auths"]:
        bits.append("v2")
    if st["claimed"]:
        bits.append("claimed")
    if st["debug"]:
        bits.append("DEBUG!")
    return f"st=0x{st['flags']:02x} [{' '.join(bits) or 'unbound'}] {st['charge_name']} {mv} err={st['store_err']}"


# ---- Certificate fetch & local cache -----------------------------------------------------------------------------

def _write_private_json(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2)
            f.write("\n")
    except BaseException:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    os.replace(tmp, path)
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass


def _token_fingerprint(server: str, token: str) -> str:
    """One-way domain-separated fingerprint scoping cached certs to (server, bearer token); never stores raw tokens."""
    return hashlib.sha256(b"LR2/cache-token\0" + server.rstrip("/").encode("utf-8") + b"\0" + token.encode("utf-8")).hexdigest()


def _parse_cached_entry(raw: dict[str, Any], *, expected_server: str | None = None, now: int | None = None) -> AuthMaterial | None:
    cached_server = str(raw.get("server") or "").rstrip("/")
    if expected_server and cached_server and cached_server != expected_server.rstrip("/"):
        return None
    priv = bytes.fromhex(raw["phone_priv"])
    cert = bytes.fromhex(raw["cert"])
    Ed25519PrivateKey, _ = _ed25519()
    pub = Ed25519PrivateKey.from_private_bytes(priv).public_key().public_bytes_raw()
    info = parse_cert(cert, verify_sig=True, now=int(time.time()) if now is None else now)
    if info["phone_pub"] != pub:
        raise AuthError("cached private key does not match cached certificate phone_pub")
    return AuthMaterial(
        phone_priv=priv,
        phone_pub=pub,
        cert=cert,
        tenant_id=str(raw.get("tenant_id") or ""),
        tenant_id_hash=info["tenant_id_hash"],
        tenant_root_pub=info["tenant_root_pub"],
        issued_at=info["issued_at"],
        expires_at=info["expires_at"],
        server=cached_server,
    )


def _read_cache_doc(cache_path: Path) -> dict[str, Any] | None:
    if not cache_path.is_file():
        return None
    raw = json.loads(cache_path.read_text(encoding="utf-8"))
    if not isinstance(raw, dict):
        raise AuthError(f"auth cache {cache_path} is not a JSON object")
    return raw


def load_cached_auth(
    cache_path: Path,
    *,
    expected_server: str | None = None,
    token: str | None = None,
    now: int | None = None,
) -> AuthMaterial | None:
    """Load a cached v2 cert. When `token` is supplied, only an entry bound to that exact (server, token) matches."""
    try:
        doc = _read_cache_doc(cache_path)
        if doc is None:
            return None
        entries = doc.get("entries") if isinstance(doc.get("entries"), dict) else {}
        if token:
            if expected_server:
                fp = _token_fingerprint(expected_server, token)
                entry = entries.get(fp)
                if entry is None and doc.get("token_fp") == fp:
                    entry = doc
                return _parse_cached_entry(entry, expected_server=expected_server, now=now) if entry else None
            # Token supplied without --server: match only an entry whose (entry.server, token) fingerprint matches
            candidates = list(entries.values()) or ([doc] if "cert" in doc else [])
            for entry in candidates:
                srv = str(entry.get("server") or "").rstrip("/")
                if srv and entry.get("token_fp") == _token_fingerprint(srv, token):
                    return _parse_cached_entry(entry, now=now)
            return None

        # Offline mode (no token supplied): use the active entry (or top-level legacy single-entry format)
        active_fp = doc.get("active")
        if active_fp and active_fp in entries:
            mat = _parse_cached_entry(entries[active_fp], expected_server=expected_server, now=now)
            if mat is not None:
                return mat
        if expected_server and entries:
            matches = [
                e for e in entries.values()
                if str(e.get("server") or "").rstrip("/") == expected_server.rstrip("/")
            ]
            if len(matches) == 1:
                return _parse_cached_entry(matches[0], expected_server=expected_server, now=now)
            return None
        if "cert" in doc:
            return _parse_cached_entry(doc, expected_server=expected_server, now=now)
        return None
    except AuthError:
        raise
    except Exception as e:
        raise AuthError(f"failed to load auth cache {cache_path}: {e}") from e


def fetch_cert(server: str, token: str, cache_path: Path | None = None, *, timeout: float = 15.0) -> AuthMaterial:
    """Generate/reuse a per-tenant Ed25519 keypair, request a 100-year v2 tenant cert, verify it, and cache it (0600)."""
    Ed25519PrivateKey, _ = _ed25519()
    base = server.rstrip("/")
    tok_fp = _token_fingerprint(base, token)
    priv_bytes: bytes | None = None
    existing_doc: dict[str, Any] = {}
    if cache_path and cache_path.is_file():
        try:
            existing_doc = _read_cache_doc(cache_path) or {}
            entries = existing_doc.get("entries") if isinstance(existing_doc.get("entries"), dict) else {}
            prev = entries.get(tok_fp)
            if prev is None and existing_doc.get("token_fp") == tok_fp:
                prev = existing_doc
            if prev and prev.get("phone_priv"):
                priv_bytes = bytes.fromhex(prev["phone_priv"])
        except Exception:
            priv_bytes = None
            existing_doc = {}
    if priv_bytes is None:
        key = Ed25519PrivateKey.generate()
        priv_bytes = key.private_bytes_raw()
    else:
        key = Ed25519PrivateKey.from_private_bytes(priv_bytes)
    pub_bytes = key.public_key().public_bytes_raw()

    url = f"{base}/api/recorder-ownership/certificate"
    body = json.dumps({"phone_pub": b64url_encode(pub_bytes)}).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=body,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "Authorization": f"Bearer {token}",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        detail = e.read().decode("utf-8", "replace")[:200]
        raise AuthError(f"certificate request failed (HTTP {e.code}): {detail}") from None
    except Exception as e:
        raise AuthError(f"certificate request to {url} failed: {e}") from None

    if not payload.get("ok") or payload.get("protocol_version") != PROTO_V2 or payload.get("cert_version") != CERT_VERSION:
        raise AuthError(f"unexpected certificate response metadata: {payload}")
    cert = b64url_decode(payload["cert"], expected_len=CERT_LEN)
    now_s = int(time.time())
    info = parse_cert(cert, verify_sig=True, now=now_s)
    if info["phone_pub"] != pub_bytes:
        raise AuthError("server returned certificate for a different phone_pub")
    tenant_id = str(payload.get("tenant_id") or "")
    if tenant_id and hashlib.sha256(tenant_id.encode("utf-8")).digest() != info["tenant_id_hash"]:
        raise AuthError("tenant_id does not match certificate tenant_id_hash")
    if b64url_decode(payload["tenant_id_hash"], expected_len=32) != info["tenant_id_hash"]:
        raise AuthError("response tenant_id_hash mismatch")
    if b64url_decode(payload["tenant_root_pub"], expected_len=32) != info["tenant_root_pub"]:
        raise AuthError("response tenant_root_pub mismatch")
    if b64url_decode(payload["phone_pub"], expected_len=32) != pub_bytes:
        raise AuthError("response phone_pub mismatch")
    if int(payload["issued_at"]) != info["issued_at"] or int(payload["expires_at"]) != info["expires_at"]:
        raise AuthError("response timestamp fields mismatch certificate")

    mat = AuthMaterial(
        phone_priv=priv_bytes,
        phone_pub=pub_bytes,
        cert=cert,
        tenant_id=tenant_id,
        tenant_id_hash=info["tenant_id_hash"],
        tenant_root_pub=info["tenant_root_pub"],
        issued_at=info["issued_at"],
        expires_at=info["expires_at"],
        server=base,
    )
    if cache_path:
        entry = {
            "protocol_version": PROTO_V2,
            "cert_version": CERT_VERSION,
            "server": base,
            "token_fp": tok_fp,
            "tenant_id": tenant_id,
            "tenant_id_hash": info["tenant_id_hash"].hex(),
            "tenant_root_pub": info["tenant_root_pub"].hex(),
            "phone_pub": pub_bytes.hex(),
            "phone_priv": priv_bytes.hex(),
            "cert": cert.hex(),
            "issued_at": info["issued_at"],
            "expires_at": info["expires_at"],
        }
        entries = dict(existing_doc.get("entries")) if isinstance(existing_doc.get("entries"), dict) else {}
        entries[tok_fp] = entry
        _write_private_json(cache_path, {**entry, "active": tok_fp, "entries": entries})
    return mat


def resolve_auth(opts: AuthOptions | None = None) -> AuthMaterial:
    o = opts or AuthOptions()
    server = o.server or os.environ.get("LR_SERVER") or None
    token = o.token or os.environ.get("LR_TOKEN") or None
    cache = o.auth_cache or (Path(os.environ["LR_AUTH_CACHE"]).expanduser() if os.environ.get("LR_AUTH_CACHE") else DEFAULT_CACHE)

    cached = load_cached_auth(cache, expected_server=server, token=token)
    if cached is not None:
        return cached
    if server and token:
        return fetch_cert(server, token, cache)
    if token and not server:
        raise AuthError(
            f"no cached v2 cert in {cache} matches the supplied --token; "
            f"also pass --server URL to fetch a certificate for this tenant"
        )
    raise AuthError(
        f"board requires LR v2 tenant-certificate auth, but no valid cert was found at {cache}. "
        f"Fetch one once with: python3 lr_auth.py fetch --server URL --token TOKEN "
        f"(or pass --server URL --token TOKEN / set LR_SERVER & LR_TOKEN)"
    )


# ---- v2 Handshake state machine ----------------------------------------------------------------------------------

def _check_outcome(bean_state: int, erase_required: bool, outcome: int) -> None:
    expected = {
        (0, False): {1},
        (1, False): {0},
        (2, False): {2},
        (2, True): {3},
    }.get((bean_state, erase_required), set())
    if outcome not in expected:
        raise AuthError(
            f"unexpected RESULT outcome={outcome} for bean_state={bean_state}, erase_required={int(erase_required)}"
        )


def _raise_board_error(body: bytes) -> None:
    status, failed = body[0], body[1]
    label = ERROR_STATUS.get(status, f"status_{status}")
    raise AuthError(f"board rejected v2 auth: ERROR(status={status} {label}, failed_type={failed})", status=status, failed_type=failed)


async def authenticate_link(
    link: Any,
    opts: AuthOptions | None = None,
    *,
    auth_material: AuthMaterial | None = None,
    log: Callable[[str], None] | None = None,
) -> AuthResult | None:
    """Run the v2 tenant-cert handshake on `link` if AUTH (7c3e0006) is present; return None on legacy boards."""
    if not link.has_characteristic(LR_AUTH):
        return None
    if not link.has_characteristic(LR_AUTH_SECURE):
        raise AuthError("board exposes AUTH (7c3e0006) without AUTH_SECURE (7c3e0007)")

    o = opts or AuthOptions()
    mat = auth_material or resolve_auth(o)
    reasm = Reassembler()
    messages: asyncio.Queue[tuple[int, bytes] | Exception] = asyncio.Queue()

    def on_ind(_, data: bytes):
        try:
            done = reasm.feed(bytes(data))
            if done is not None:
                messages.put_nowait(done)
        except Exception as e:
            messages.put_nowait(e)

    async def recv_msg(want_type: int, timeout: float) -> bytes:
        item = await asyncio.wait_for(messages.get(), timeout)
        if isinstance(item, Exception):
            raise item
        kind, body = item
        if kind == MSG_ERROR:
            _raise_board_error(body)
        if kind != want_type:
            raise AuthError(f"expected AUTH msg type {want_type}, got {kind}")
        return body

    async def send_frames(char_uuid: str, msg_type: int, body: bytes) -> None:
        for fr in encode_frames(msg_type, body):
            await asyncio.wait_for(link.write_gatt_char(char_uuid, fr, response=True), 5.0)

    await link.start_notify(LR_AUTH, on_ind)
    try:
        # 1) HELLO -> CHALLENGE
        await send_frames(LR_AUTH, MSG_HELLO, b"\x00")
        challenge = await recv_msg(MSG_CHALLENGE, 10.0)
        caps, bean_state = challenge[0], challenge[1]
        if (caps & 1) == 0 or (caps & ~1) != 0:
            raise AuthError(f"unsupported board capabilities 0x{caps:02x}")
        if bean_state not in BEAN_STATES:
            raise AuthError(f"invalid bean_state {bean_state}")

        # 2) CERT_PROOF -> READY
        proof = mat.cert + sign_proof(mat.phone_priv, challenge, mat.cert)
        await send_frames(LR_AUTH, MSG_CERT_PROOF, proof)
        ready = await recv_msg(MSG_READY, 10.0)
        ready_flags = ready[0]
        if (ready_flags & ~1) != 0:
            raise AuthError(f"reserved ready_flags bits set: 0x{ready_flags:02x}")
        erase_required = bool(ready_flags & 1)
        if erase_required and not o.allow_erase:
            raise AuthError(
                "board is in REBIND_PENDING for another tenant (erase_required=1); "
                "re-run with --allow-erase to confirm wiping all recordings on the board"
            )

        # 3) Enable LESC encryption (explicit on Bumble; OS-triggered on Bleak upon AUTH_SECURE write)
        if log:
            log(f"v2 auth: state={BEAN_STATES[bean_state]} erase_required={int(erase_required)}, encrypting link...")
        await link.ensure_encrypted()

        # 4) PROVE_SECURE (over encrypted link) -> RESULT
        sec = sign_secure(mat.phone_priv, challenge, ready, mat.cert)
        await send_frames(LR_AUTH_SECURE, MSG_PROVE_SECURE, sec)
        result_timeout = 120.0 if erase_required else 15.0
        result = await recv_msg(MSG_RESULT, result_timeout)
        status, outcome = result[0], result[1]
        if status != 0:
            raise AuthError(f"non-zero RESULT status {status}", status=status)
        _check_outcome(bean_state, erase_required, outcome)
        res = AuthResult(bean_state=bean_state, erase_required=erase_required, outcome=outcome)
        if log:
            log(f"v2 auth ok: {res.bean_state_name} -> {res.outcome_name}")
        return res
    finally:
        try:
            await link.stop_notify(LR_AUTH)
        except Exception:
            pass


# ---- Unified BLE transport: Bleak (OS Bluetooth) & Bumble (ESP32-S3 / USB-HCI) -----------------------------------

def resolve_hci_port(hci: str | None) -> str | None:
    val = hci if hci is not None else os.environ.get("LR_HCI")
    if not val:
        return None
    if val != "auto":
        return val
    try:
        import serial.tools.list_ports
    except ImportError as e:
        raise AuthError("pyserial is required for --hci auto; run with --with pyserial --with bumble") from e
    for p in serial.tools.list_ports.comports():
        dev = p.device or ""
        desc = p.description or ""
        mfg = p.manufacturer or ""
        if p.vid == 0x303A or "Espressif" in mfg or "JTAG/serial" in desc:
            return dev
    raise AuthError("no ESP32-S3 USB JTAG/serial HCI port detected (pass --hci /dev/... explicitly)")


class BleakLink:
    """Unified link wrapper around BleakClient."""

    def __init__(self, client: Any, name: str, address: str, disconnected: asyncio.Event):
        self.client = client
        self.name = name
        self.address = address
        self.disconnected = disconnected
        self.auth_result: AuthResult | None = None

    @property
    def is_connected(self) -> bool:
        return bool(self.client and self.client.is_connected)

    def has_characteristic(self, char_uuid: str) -> bool:
        return self.client.services.get_characteristic(char_uuid) is not None

    def max_write_without_response_size(self, char_uuid: str) -> int:
        c = self.client.services.get_characteristic(char_uuid)
        return c.max_write_without_response_size if c else 20

    async def ensure_encrypted(self) -> None:
        # CoreBluetooth / WinRT / BlueZ trigger LESC encryption on the first encrypted-attribute write (AUTH_SECURE).
        return None

    async def read_gatt_char(self, char_uuid: str) -> bytes:
        return bytes(await self.client.read_gatt_char(char_uuid))

    async def write_gatt_char(self, char_uuid: str, data: bytes, response: bool = True) -> None:
        await self.client.write_gatt_char(char_uuid, data, response=response)

    async def start_notify(self, char_uuid: str, callback: Callable[[Any, bytes], Any]) -> None:
        await self.client.start_notify(char_uuid, callback)

    async def stop_notify(self, char_uuid: str) -> None:
        await self.client.stop_notify(char_uuid)

    async def disconnect(self) -> None:
        if self.client and self.client.is_connected:
            await self.client.disconnect()


class BumbleLink:
    """Unified link wrapper around Bumble over a serial HCI bridge (e.g. ESP32-S3 VHCI)."""

    def __init__(self, transport: Any, dev: Any, conn: Any, peer: Any, chars: list[Any], name: str, address: str,
                 disconnected: asyncio.Event):
        self._transport = transport
        self._dev = dev
        self._conn = conn
        self._peer = peer
        self._chars = chars
        self.name = name
        self.address = address
        self.disconnected = disconnected
        self.auth_result: AuthResult | None = None

    @property
    def is_connected(self) -> bool:
        return bool(self._conn and self._conn.handle in self._dev.connections)

    def _find_char(self, char_uuid: str):
        from bumble.core import UUID
        target = UUID(char_uuid)
        for ch in self._chars:
            if ch.uuid == target:
                return ch
        return None

    def _char(self, char_uuid: str):
        ch = self._find_char(char_uuid)
        if ch is None:
            raise KeyError(f"GATT characteristic {char_uuid} not found")
        return ch

    def has_characteristic(self, char_uuid: str) -> bool:
        return self._find_char(char_uuid) is not None

    def max_write_without_response_size(self, char_uuid: str) -> int:
        mtu = getattr(self._conn, "att_mtu", 23) or 23
        return max(20, int(mtu) - 3)

    async def ensure_encrypted(self) -> None:
        from bumble.core import InvalidOperationError
        if getattr(self._conn, "is_encrypted", False):
            return
        try:
            await asyncio.wait_for(self._conn.encrypt(), timeout=12.0)
        except InvalidOperationError:
            await asyncio.wait_for(self._conn.pair(), timeout=20.0)
        except BaseException as e:
            if not isinstance(e, asyncio.TimeoutError):
                try:
                    await self._dev.keystore.delete(str(self._conn.peer_address))
                except Exception:
                    pass
            if not self.is_connected:
                raise
            await asyncio.wait_for(self._conn.pair(), timeout=20.0)

    async def read_gatt_char(self, char_uuid: str) -> bytes:
        return bytes(await asyncio.wait_for(self._peer.read_value(self._char(char_uuid)), 15.0))

    async def write_gatt_char(self, char_uuid: str, data: bytes, response: bool = True) -> None:
        await asyncio.wait_for(self._peer.write_value(self._char(char_uuid), data, with_response=response), 15.0)

    async def start_notify(self, char_uuid: str, callback: Callable[[Any, bytes], Any]) -> None:
        ch = self._char(char_uuid)
        await asyncio.wait_for(self._peer.subscribe(ch, lambda val: callback(ch, bytes(val))), 15.0)

    async def stop_notify(self, char_uuid: str) -> None:
        ch = self._char(char_uuid)
        await asyncio.wait_for(self._peer.unsubscribe(ch), 10.0)

    async def disconnect(self) -> None:
        try:
            if self.is_connected:
                await asyncio.wait_for(self._conn.disconnect(), timeout=4.0)
        except BaseException:
            pass
        try:
            await asyncio.wait_for(self._transport.close(), timeout=3.0)
        except BaseException:
            pass


async def _open_bumble_device(hci_port: str, key_file: Path):
    try:
        import serial
        from bumble.device import Device
        from bumble.hci import HCI_LE_Set_Default_PHY_Command
        from bumble.keys import JsonKeyStore
        from bumble.pairing import PairingConfig, PairingDelegate
        from bumble.transport import open_transport
    except ImportError as e:
        raise AuthError(
            "missing 'bumble' or 'pyserial' for --hci; "
            "run with: uv run --no-project --with bumble --with pyserial --with cryptography python ..."
        ) from e

    class _JustWorks(PairingDelegate):
        def __init__(self):
            super().__init__(io_capability=PairingDelegate.NO_OUTPUT_NO_INPUT)

        async def accept(self):
            return True

        async def confirm(self, auto=False):
            return True

    # Flush any residual bytes in the USB-Serial/JTAG buffer before opening H4 transport
    try:
        s = serial.Serial(hci_port, 115200, timeout=0.05)
        s.read(4096)
        s.reset_input_buffer()
        s.close()
    except Exception:
        pass
    await asyncio.sleep(0.05)

    key_file.parent.mkdir(parents=True, exist_ok=True)
    transport = await open_transport("serial" + f":{hci_port},1000000")
    dev = Device.with_hci("LRHost", DEFAULT_LOCAL_ADDR, transport.source, transport.sink)
    dev.keystore = JsonKeyStore(namespace="lr_v2", filename=str(key_file))
    # LESC (sc=True) is mandatory for LR v2 tenant-certificate auth (16-byte encryption key)
    dev.pairing_config_factory = lambda _conn: PairingConfig(
        sc=True, mitm=False, bonding=True, delegate=_JustWorks()
    )
    try:
        await asyncio.wait_for(dev.power_on(), timeout=5.0)
        try:
            await asyncio.wait_for(
                dev.send_command(HCI_LE_Set_Default_PHY_Command(all_phys=0, tx_phys=1, rx_phys=1)),
                timeout=3.0,
            )
        except Exception:
            pass
        return transport, dev
    except BaseException:
        try:
            await asyncio.wait_for(transport.close(), timeout=2.0)
        except BaseException:
            pass
        raise


class BoardConnection:
    """Async context manager connecting to an LR board over Bleak or Bumble HCI and running v2 auth if supported."""

    def __init__(
        self,
        name: str = "",
        *,
        exact: bool = False,
        exclude_prefix: str | None = None,
        service_uuid: str | None = None,
        authenticate: bool = True,
        auth: AuthOptions | None = None,
        timeout: float = 20.0,
        connectable_only: bool = False,
        log: Callable[[str], None] | None = None,
    ):
        self.name = name
        self.exact = exact
        self.exclude_prefix = exclude_prefix
        self.service_uuid = service_uuid.lower() if service_uuid else None
        self.authenticate = authenticate
        self.auth = auth or AuthOptions()
        self.timeout = timeout
        self.connectable_only = connectable_only
        self.log = log
        self.link: BleakLink | BumbleLink | None = None
        self.seen_non_connectable = False

    def _name_ok(self, found: str | None) -> bool:
        s = found or ""
        if self.exclude_prefix and s.startswith(self.exclude_prefix):
            return False
        if not self.name:
            return True
        if not s:
            return False
        return s == self.name if self.exact else s.startswith(self.name)

    async def __aenter__(self) -> BleakLink | BumbleLink:
        hci = resolve_hci_port(self.auth.hci)
        if hci:
            self.link = await self._connect_bumble(hci)
        else:
            self.link = await self._connect_bleak()
        try:
            if self.authenticate:
                self.link.auth_result = await authenticate_link(self.link, self.auth, log=self.log)
                # Legacy boards over Bumble still need encryption for protected LR characteristics
                if self.link.auth_result is None and isinstance(self.link, BumbleLink):
                    await self.link.ensure_encrypted()
            return self.link
        except BaseException:
            await self.link.disconnect()
            raise

    async def __aexit__(self, *_):
        if self.link:
            await self.link.disconnect()

    async def _connect_bleak(self) -> BleakLink:
        from bleak import BleakClient, BleakScanner

        def match(d, a):
            if not self._name_ok(a.local_name or d.name):
                return False
            if self.service_uuid and self.service_uuid not in [u.lower() for u in (a.service_uuids or [])]:
                return False
            if self.connectable_only and not a.platform_data[1].get("kCBAdvDataIsConnectable", True):
                self.seen_non_connectable = True
                return False
            return True

        dev = await BleakScanner.find_device_by_filter(match, self.timeout)
        if not dev:
            raise TimeoutError(f"{self.name} not found")
        gone = asyncio.Event()
        client = BleakClient(dev, disconnected_callback=lambda _: gone.set())
        await client.connect()
        return BleakLink(client, dev.name or self.name, dev.address, gone)

    async def _connect_bumble(self, hci_port: str) -> BumbleLink:
        from bumble.core import AdvertisingData, UUID
        from bumble.device import Peer

        key_file = self.auth.hci_keys or (
            Path(os.environ["LR_HCI_KEYS"]).expanduser() if os.environ.get("LR_HCI_KEYS") else DEFAULT_HCI_KEYS
        )
        want_svc = UUID(self.service_uuid) if self.service_uuid else None
        transport, dev = await _open_bumble_device(hci_port, key_file)
        try:
            target_addr = None
            target_name = None
            seen_names: dict[str, str] = {}
            seen_svcs: dict[str, list[Any]] = {}

            def on_adv(adv):
                nonlocal target_addr, target_name
                if target_addr is not None:
                    return
                addr_s = str(adv.address)
                n = (
                    adv.data.get(AdvertisingData.COMPLETE_LOCAL_NAME)
                    or adv.data.get(AdvertisingData.SHORTENED_LOCAL_NAME)
                    or ""
                )
                if isinstance(n, bytes):
                    n = n.decode("utf-8", "ignore")
                if n:
                    seen_names[addr_s] = n
                else:
                    n = seen_names.get(addr_s, "")
                if want_svc is not None:
                    svcs = seen_svcs.setdefault(addr_s, [])
                    for key_id in (
                        AdvertisingData.COMPLETE_LIST_OF_128_BIT_SERVICE_CLASS_UUIDS,
                        AdvertisingData.INCOMPLETE_LIST_OF_128_BIT_SERVICE_CLASS_UUIDS,
                        AdvertisingData.COMPLETE_LIST_OF_16_BIT_SERVICE_CLASS_UUIDS,
                        AdvertisingData.INCOMPLETE_LIST_OF_16_BIT_SERVICE_CLASS_UUIDS,
                    ):
                        vals = adv.data.get(key_id)
                        if vals:
                            svcs.extend(vals)
                    if not any(u == want_svc for u in svcs):
                        return
                if not self._name_ok(n):
                    return
                if self.connectable_only and not adv.is_connectable:
                    self.seen_non_connectable = True
                    return
                target_addr = adv.address
                target_name = n

            dev.on("advertisement", on_adv)
            await dev.start_scanning(active=True)
            try:
                t0 = time.monotonic()
                while target_addr is None and time.monotonic() - t0 < self.timeout:
                    await asyncio.sleep(0.1)
            finally:
                dev.remove_listener("advertisement", on_adv)
                await dev.stop_scanning()

            if target_addr is None:
                raise TimeoutError(f"{self.name} not found via HCI {hci_port}")

            gone = asyncio.Event()
            conn = await asyncio.wait_for(dev.connect(target_addr, timeout=18.0), timeout=21.0)
            conn.on("disconnection", lambda _reason: gone.set())
            peer = Peer(conn)
            await asyncio.wait_for(peer.discover_services(), timeout=15.0)
            try:
                await asyncio.wait_for(peer.request_mtu(498), timeout=5.0)
            except Exception:
                pass
            chars: list[Any] = []
            for svc in peer.services:
                await asyncio.wait_for(svc.discover_characteristics(), timeout=10.0)
                for ch in svc.characteristics:
                    await asyncio.wait_for(ch.discover_descriptors(), timeout=5.0)
                    chars.append(ch)
            return BumbleLink(transport, dev, conn, peer, chars, target_name or self.name, str(target_addr), gone)
        except BaseException:
            try:
                await asyncio.wait_for(transport.close(), timeout=2.0)
            except BaseException:
                pass
            raise


def open_board(name: str, **kwargs) -> BoardConnection:
    return BoardConnection(name, **kwargs)


def add_auth_args(parser: argparse.ArgumentParser, *, include_server_token: bool = True) -> None:
    """Attach standard v2 auth + optional Bumble HCI flags to any devkit CLI parser."""
    if include_server_token:
        parser.add_argument("--server", default=None, help="AllDayRec server URL for v2 cert fetch (env: LR_SERVER)")
        parser.add_argument("--token", default=None, help="Tenant Bearer token for v2 cert fetch (env: LR_TOKEN)")
    parser.add_argument("--auth-cache", type=Path, default=None, help=f"v2 cert cache JSON (default: {DEFAULT_CACHE})")
    parser.add_argument("--allow-erase", action="store_true", help="Confirm full flash wipe when rebinding to a new tenant")
    parser.add_argument("--hci", default=None, help="Serial HCI port for Bumble (e.g. /dev/cu.usbmodem... or 'auto'; env: LR_HCI)")
    parser.add_argument("--hci-keys", type=Path, default=None, help=f"Bumble bond keystore JSON (default: {DEFAULT_HCI_KEYS})")


def auth_options_from_args(args: Any) -> AuthOptions:
    return AuthOptions(
        server=getattr(args, "server", None),
        token=getattr(args, "token", None),
        auth_cache=getattr(args, "auth_cache", None),
        allow_erase=bool(getattr(args, "allow_erase", False)),
        hci=getattr(args, "hci", None),
        hci_keys=getattr(args, "hci_keys", None),
    )


def auth_options_from_argv(argv: list[str]) -> AuthOptions:
    def get(flag: str) -> str | None:
        return argv[argv.index(flag) + 1] if flag in argv and argv.index(flag) + 1 < len(argv) else None

    cache = get("--auth-cache")
    keys = get("--hci-keys")
    return AuthOptions(
        server=get("--server"),
        token=get("--token"),
        auth_cache=Path(cache).expanduser() if cache else None,
        allow_erase="--allow-erase" in argv,
        hci=get("--hci"),
        hci_keys=Path(keys).expanduser() if keys else None,
    )


# ---- Passive BLE scan (Bleak or Bumble HCI) ----------------------------------------------------------------------

async def scan_boards(seconds: float = 6.0, prefix: str = "LR-", hci: str | None = None,
                      hci_keys: Path | None = None) -> dict[str, dict[str, Any]]:
    port = resolve_hci_port(hci)
    seen: dict[str, dict[str, Any]] = {}

    if port:
        from bumble.core import AdvertisingData
        transport, dev = await _open_bumble_device(port, hci_keys or DEFAULT_HCI_KEYS)
        by_addr: dict[str, dict[str, Any]] = {}
        try:
            def on_adv(adv):
                addr = str(adv.address)
                full = adv.data.get(AdvertisingData.COMPLETE_LOCAL_NAME)
                short = adv.data.get(AdvertisingData.SHORTENED_LOCAL_NAME)
                if isinstance(full, bytes):
                    full = full.decode("utf-8", "ignore")
                if isinstance(short, bytes):
                    short = short.decode("utf-8", "ignore")
                md = adv.data.get(AdvertisingData.MANUFACTURER_SPECIFIC_DATA)
                st = None
                if isinstance(md, tuple) and len(md) == 2 and md[0] == 0xFFFF:
                    st = parse_status(bytes(md[1]))
                elif isinstance(md, (bytes, bytearray)) and len(md) >= 5 and md[:2] == b"\xff\xff":
                    st = parse_status(bytes(md[2:]))
                prev = by_addr.get(addr)
                prev_name = prev["name"] if prev else ""
                name = full or (prev_name if (prev and prev.get("full_name")) else (short or prev_name))
                by_addr[addr] = {
                    "name": name,
                    "full_name": bool(full) or bool(prev and prev.get("full_name")),
                    "address": addr,
                    "rssi": adv.rssi,
                    "connectable": bool(adv.is_connectable) if prev is None else (prev["connectable"] or bool(adv.is_connectable)),
                    "status": st or (prev["status"] if prev else None),
                    "count": (prev["count"] + 1) if prev else 1,
                }

            dev.on("advertisement", on_adv)
            await dev.start_scanning(active=True)
            try:
                await asyncio.sleep(seconds)
            finally:
                dev.remove_listener("advertisement", on_adv)
                await dev.stop_scanning()
        finally:
            await transport.close()
        for entry in by_addr.values():
            n = entry["name"]
            if n and n.startswith(prefix):
                seen[n] = {k: v for k, v in entry.items() if k != "full_name"}
        return seen

    from bleak import BleakScanner

    def cb(dev, adv):
        n = (adv.local_name or dev.name or "").strip()
        if not n or not n.startswith(prefix):
            return
        st = parse_status(adv.manufacturer_data.get(0xFFFF, b""))
        prev = seen.get(n)
        seen[n] = {
            "name": n,
            "address": dev.address,
            "rssi": adv.rssi,
            "connectable": bool(adv.platform_data[1].get("kCBAdvDataIsConnectable", True))
            if hasattr(adv, "platform_data") and isinstance(adv.platform_data, tuple) and len(adv.platform_data) > 1
            and isinstance(adv.platform_data[1], dict) else True,
            "status": st or (prev["status"] if prev else None),
            "count": (prev["count"] + 1) if prev else 1,
        }

    sc = BleakScanner(cb)
    await sc.start()
    try:
        await asyncio.sleep(seconds)
    finally:
        await sc.stop()
    return seen


# ---- Self-test against shared docs/test-vectors/tenant_cert_auth_v2.json -----------------------------------------

class _FakeV2Link:
    """In-memory mock board speaking docs/PROTOCOLS.md §9 for deterministic selftests."""

    def __init__(self, *, bean_state: int, anchor: tuple[bytes, bytes] | None = None, legacy: bool = False,
                 board_nonce: bytes | None = None, link_nonce: bytes | None = None,
                 tamper_ready: bool = False, force_error: tuple[int, int] | None = None):
        self.bean_state = bean_state
        self.anchor = anchor
        self.legacy = legacy
        self.board_nonce = board_nonce or (b"\x11" * 32)
        self.link_nonce = link_nonce or (b"\x22" * 32)
        self.tamper_ready = tamper_ready
        self.force_error = force_error
        self.encrypted = False
        self.cb: Callable[[Any, bytes], Any] | None = None
        self.rx = Reassembler()
        self.challenge: bytes | None = None
        self.ready: bytes | None = None
        self.cert: bytes | None = None
        self.phone_pub: bytes | None = None
        self.erase_required = False
        self.open = legacy

    def has_characteristic(self, u: str) -> bool:
        return (not self.legacy) and u.lower() in (LR_AUTH, LR_AUTH_SECURE)

    async def start_notify(self, u: str, cb):
        assert u.lower() == LR_AUTH
        self.cb = cb

    async def stop_notify(self, u: str):
        self.cb = None

    async def ensure_encrypted(self):
        self.encrypted = True

    def _emit(self, msg_type: int, body: bytes):
        assert self.cb is not None
        for fr in encode_frames(msg_type, body):
            self.cb(LR_AUTH, fr)

    async def write_gatt_char(self, u: str, data: bytes, response: bool = True):
        assert response is True
        done = self.rx.feed(data)
        if done is None:
            return
        kind, body = done
        if self.force_error and self.force_error[1] == kind:
            self._emit(MSG_ERROR, bytes(self.force_error))
            return
        if kind == MSG_HELLO:
            assert u.lower() == LR_AUTH and body == b"\x00"
            self.challenge = bytes([1, self.bean_state]) + self.board_nonce
            self._emit(MSG_CHALLENGE, self.challenge)
        elif kind == MSG_CERT_PROOF:
            assert u.lower() == LR_AUTH
            cert, sig = body[:CERT_LEN], body[CERT_LEN:]
            try:
                info = parse_cert(cert, verify_sig=True)
                _, Ed25519PublicKey = _ed25519()
                Ed25519PublicKey.from_public_bytes(info["phone_pub"]).verify(
                    sig, b"LR2/PROOF" + self.challenge + info["cert_hash"]
                )
            except Exception:
                self._emit(MSG_ERROR, bytes([5, MSG_CERT_PROOF]))
                return
            cand = (info["tenant_id_hash"], info["tenant_root_pub"])
            if self.bean_state == 1 and self.anchor != cand:
                self._emit(MSG_ERROR, bytes([8, MSG_CERT_PROOF]))
                return
            self.erase_required = self.bean_state == 2 and self.anchor != cand
            self.cert = cert
            self.phone_pub = info["phone_pub"]
            self.ready = bytes([int(self.erase_required)]) + self.link_nonce
            self._emit(MSG_READY, self.ready)
        elif kind == MSG_PROVE_SECURE:
            assert u.lower() == LR_AUTH_SECURE
            if not self.encrypted:
                self._emit(MSG_ERROR, bytes([7, MSG_PROVE_SECURE]))
                return
            _, Ed25519PublicKey = _ed25519()
            used_ready = self.ready[:-1] + bytes([self.ready[-1] ^ 1]) if self.tamper_ready else self.ready
            try:
                Ed25519PublicKey.from_public_bytes(self.phone_pub).verify(
                    body, b"LR2/SEC" + self.challenge + used_ready + hashlib.sha256(self.cert).digest()
                )
            except Exception:
                self._emit(MSG_ERROR, bytes([5, MSG_PROVE_SECURE]))
                return
            outcome = {0: 1, 1: 0, 2: 3 if self.erase_required else 2}[self.bean_state]
            self.open = True
            self._emit(MSG_RESULT, bytes([0, outcome]))


def selftest() -> None:
    Ed25519PrivateKey, _ = _ed25519()
    vec_path = Path(__file__).resolve().parents[2] / "docs/test-vectors/tenant_cert_auth_v2.json"
    vec = json.loads(vec_path.read_text(encoding="utf-8"))

    # 1) Verify every valid certificate and reject every tampered certificate in shared vectors
    for name, ph in vec["phones"].items():
        cert = bytes.fromhex(ph["cert"])
        info = parse_cert(cert, verify_sig=True, now=vec["issued_at"])
        assert info["phone_pub"].hex() == ph["phone_pub"], name
        t = vec["tenants"][ph["tenant"]]
        assert info["tenant_id_hash"].hex() == t["tenant_id_hash"], name
        assert info["tenant_root_pub"].hex() == t["tenant_root_pub"], name

    for bad_name, bad_hex in vec["invalid_certificates"].items():
        try:
            parse_cert(bytes.fromhex(bad_hex), verify_sig=True, now=vec["issued_at"])
            raise AssertionError(f"accepted invalid certificate {bad_name}")
        except AuthError:
            pass

    # 2) Verify exact byte-for-byte framing, reassembly, and Ed25519 signatures for all 7 vector groups
    def test_priv(device: str) -> bytes:
        return hashlib.sha256(f"LR2/test/phone/{device}".encode("utf-8")).digest()

    case_count = 0
    for group, cases in vec["cases"].items():
        for c in cases:
            case_count += 1
            ph = vec["phones"][c["phone"]]
            priv = test_priv(ph["device"])
            msgs = {m["type"]: m for m in c["messages"]}
            for m in c["messages"]:
                body = bytes.fromhex(m["body"])
                frames = encode_frames(m["type"], body)
                assert [f.hex() for f in frames] == m["frames"], (group, c["name"], m["type"])
                r = Reassembler()
                out = None
                for fr in frames:
                    out = r.feed(fr)
                assert out == (m["type"], body), (group, c["name"], m["type"])
            # Cross-check PROOF and SEC signatures on every positive case
            challenge = bytes.fromhex(c.get("signed_challenge") or msgs[MSG_CHALLENGE]["body"])
            cert = bytes.fromhex(c.get("signed_cert") or ph["cert"])
            want_proof = bytes.fromhex(msgs[MSG_CERT_PROOF]["body"])[CERT_LEN:]
            assert sign_proof(priv, challenge, cert) == want_proof, (group, c["name"])
            if MSG_PROVE_SECURE in msgs:
                ready = bytes.fromhex(c.get("signed_ready") or msgs[MSG_READY]["body"])
                want_sec = bytes.fromhex(msgs[MSG_PROVE_SECURE]["body"])
                assert sign_secure(priv, bytes.fromhex(msgs[MSG_CHALLENGE]["body"]), ready, cert) == want_sec, (group, c["name"])

    # 3) End-to-end async handshake checks against _FakeV2Link
    def mat_for(phone_name: str) -> AuthMaterial:
        ph = vec["phones"][phone_name]
        priv = test_priv(ph["device"])
        cert = bytes.fromhex(ph["cert"])
        info = parse_cert(cert, verify_sig=True)
        return AuthMaterial(
            phone_priv=priv,
            phone_pub=Ed25519PrivateKey.from_private_bytes(priv).public_key().public_bytes_raw(),
            cert=cert,
            tenant_id_hash=info["tenant_id_hash"],
            tenant_root_pub=info["tenant_root_pub"],
        )

    mat_a1, mat_a2, mat_b1 = mat_for("A1"), mat_for("A2"), mat_for("B1")
    anchor_a = (mat_a1.tenant_id_hash, mat_a1.tenant_root_pub)

    async def run_async():
        # Legacy board without AUTH -> returns None without requiring credentials
        legacy = _FakeV2Link(bean_state=0, legacy=True)
        assert await authenticate_link(legacy) is None

        # Claim UNBOUND -> outcome 1
        lk = _FakeV2Link(bean_state=0)
        res = await authenticate_link(lk, auth_material=mat_a1)
        assert res and res.outcome == 1 and res.outcome_name == "claimed" and lk.open and lk.encrypted

        # Authorize BOUND same tenant -> outcome 0
        lk = _FakeV2Link(bean_state=1, anchor=anchor_a)
        res = await authenticate_link(lk, auth_material=mat_a2)
        assert res and res.outcome == 0 and res.outcome_name == "authorized" and lk.open

        # Deny BOUND other tenant -> ERROR(8, 3) before encryption
        lk = _FakeV2Link(bean_state=1, anchor=anchor_a)
        try:
            await authenticate_link(lk, auth_material=mat_b1)
            raise AssertionError("other tenant should be denied")
        except AuthError as e:
            assert (e.status, e.failed_type) == (8, 3) and not lk.encrypted and not lk.open

        # REBIND_PENDING same tenant -> preserve (outcome 2)
        lk = _FakeV2Link(bean_state=2, anchor=anchor_a)
        res = await authenticate_link(lk, auth_material=mat_a2)
        assert res and res.outcome == 2 and not res.erase_required

        # REBIND_PENDING other tenant -> refused unless allow_erase=True
        lk = _FakeV2Link(bean_state=2, anchor=anchor_a)
        try:
            await authenticate_link(lk, AuthOptions(allow_erase=False), auth_material=mat_b1)
            raise AssertionError("wipe must require allow_erase=True")
        except AuthError as e:
            assert "allow-erase" in str(e) and not lk.open

        # REBIND_PENDING other tenant with allow_erase=True -> outcome 3
        lk = _FakeV2Link(bean_state=2, anchor=anchor_a)
        res = await authenticate_link(lk, AuthOptions(allow_erase=True), auth_material=mat_b1)
        assert res and res.outcome == 3 and res.erase_required and lk.open

        # Tampered READY on board side -> ERROR(5, 5)
        lk = _FakeV2Link(bean_state=1, anchor=anchor_a, tamper_ready=True)
        try:
            await authenticate_link(lk, auth_material=mat_a2)
            raise AssertionError("tampered READY should fail")
        except AuthError as e:
            assert (e.status, e.failed_type) == (5, 5) and not lk.open

    asyncio.run(run_async())

    # 4) Verify cache isolation by (server, token) so tenant B never reuses tenant A's cached cert
    import tempfile
    with tempfile.TemporaryDirectory() as td:
        cp = Path(td) / "auth.json"
        srv = "http://127.0.0.1:8770"
        fp_a, fp_b = _token_fingerprint(srv, "tok-a"), _token_fingerprint(srv, "tok-b")
        entry_a = {
            "server": srv, "token_fp": fp_a, "tenant_id": "tenant_a",
            "phone_priv": mat_a1.phone_priv.hex(), "cert": mat_a1.cert.hex(),
        }
        entry_b = {
            "server": srv, "token_fp": fp_b, "tenant_id": "tenant_b",
            "phone_priv": mat_b1.phone_priv.hex(), "cert": mat_b1.cert.hex(),
        }
        _write_private_json(cp, {**entry_a, "active": fp_a, "entries": {fp_a: entry_a}})
        now_t = vec["issued_at"]
        # Same server + tenant A token -> hits tenant A cache
        hit_a = load_cached_auth(cp, expected_server=srv, token="tok-a", now=now_t)
        assert hit_a and hit_a.tenant_id_hash == mat_a1.tenant_id_hash
        # Same server + tenant B token -> MUST NOT return tenant A's cert
        assert load_cached_auth(cp, expected_server=srv, token="tok-b", now=now_t) is None
        # Tenant B token without server -> MUST NOT fall back to tenant A
        assert load_cached_auth(cp, token="tok-b", now=now_t) is None
        # Both tenants cached under the same server -> each token selects its own cert; offline uses active
        _write_private_json(cp, {**entry_b, "active": fp_b, "entries": {fp_a: entry_a, fp_b: entry_b}})
        got_a = load_cached_auth(cp, expected_server=srv, token="tok-a", now=now_t)
        got_b = load_cached_auth(cp, expected_server=srv, token="tok-b", now=now_t)
        got_off = load_cached_auth(cp, now=now_t)
        assert got_a and got_a.tenant_id_hash == mat_a1.tenant_id_hash
        assert got_b and got_b.tenant_id_hash == mat_b1.tenant_id_hash
        assert got_off and got_off.tenant_id_hash == mat_b1.tenant_id_hash

    # 5) Verify lr_status decoding including BIT(5..7) (LR_AUTHS, LR_CLAIMED, LR_DEBUG)
    st_dbg = parse_status(bytes([0xE3, 189, 0]))
    assert st_dbg and st_dbg["bound"] and st_dbg["connected"] and st_dbg["auths"] and st_dbg["claimed"] and st_dbg["debug"]
    assert st_dbg["mv20_mv"] == 3780 and st_dbg["store_err"] == 0 and "DEBUG!" in format_status(st_dbg)
    st_ok = parse_status(bytes([0x63, 189, 0]))
    assert st_ok and not st_ok["debug"] and "DEBUG!" not in format_status(st_ok)

    print(f"lr_auth.py selftest ok ({case_count} shared vectors + 8 link checks + tenant cache isolation)")


def main() -> int:
    if "--selftest" in sys.argv:
        selftest()
        return 0
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)

    sf = sub.add_parser("fetch", help="Fetch and locally cache a v2 tenant certificate from the server")
    sf.add_argument("--server", required=True, help="Server base URL")
    sf.add_argument("--token", required=True, help="Tenant Bearer token")
    sf.add_argument("--auth-cache", type=Path, default=None, help=f"Cache path (default: {DEFAULT_CACHE})")

    ss = sub.add_parser("scan", help="Passive BLE scan for LR-* boards with decoded lr_status flags (incl. BIT7 debug)")
    ss.add_argument("--seconds", type=float, default=6.0)
    ss.add_argument("--prefix", default="LR-")
    ss.add_argument("--hci", default=None, help="Serial HCI port or 'auto' (env: LR_HCI)")
    ss.add_argument("--hci-keys", type=Path, default=None)

    sa = sub.add_parser("auth", help="Connect to a board, run v2 tenant-cert handshake, and print basic telemetry")
    sa.add_argument("--name", required=True, help="Full Bluetooth name (e.g. LR-R2C-XXXX)")
    add_auth_args(sa)

    a = p.parse_args()
    try:
        if a.cmd == "fetch":
            cache = a.auth_cache or (Path(os.environ["LR_AUTH_CACHE"]).expanduser() if os.environ.get("LR_AUTH_CACHE") else DEFAULT_CACHE)
            mat = fetch_cert(a.server, a.token, cache)
            print(f"cached v2 cert -> {cache}")
            print(f"  tenant_id       {mat.tenant_id or '(empty)'}")
            print(f"  tenant_id_hash  {mat.tenant_id_hash.hex()[:16]}...")
            print(f"  tenant_root_pub {mat.tenant_root_pub.hex()[:16]}...")
            print(f"  phone_pub       {mat.phone_pub.hex()[:16]}...")
            print(f"  valid           {mat.issued_at} .. {mat.expires_at}")
            return 0
        if a.cmd == "scan":
            found = asyncio.run(scan_boards(a.seconds, a.prefix, a.hci, a.hci_keys))
            if not found:
                print(f"no {a.prefix}* boards seen in {a.seconds:.1f}s")
                return 0
            for n in sorted(found):
                r = found[n]
                conn_s = "conn-adv" if r["connectable"] else "non-conn"
                print(f"{n:14s} rssi={r['rssi']:4d} {conn_s:8s} n={r['count']:<3d} {format_status(r['status'])}")
            return 0
        if a.cmd == "auth":
            opts = auth_options_from_args(a)

            async def _run():
                async with open_board(a.name, exact=True, auth=opts, log=print) as lk:
                    fw = (await lk.read_gatt_char(FW_REV_UUID)).decode("utf-8", "ignore") if lk.has_characteristic(FW_REV_UUID) else "?"
                    batt = (await lk.read_gatt_char(BATT_UUID))[0] if lk.has_characteristic(BATT_UUID) else -1
                    t_raw = await lk.read_gatt_char(LR_TIME)
                    boot, frame, store, free_kb, total_kb = struct.unpack_from("<HIhII", t_raw, 0)
                    print(
                        f"{lk.name} ({lk.address}): auth={lk.auth_result.outcome_name if lk.auth_result else 'legacy'} "
                        f"fw={fw} batt={batt}% boot={boot} frame={frame} store={store} free={free_kb}/{total_kb}KB"
                    )

            asyncio.run(_run())
            return 0
    except (AuthError, TimeoutError, KeyError, OSError) as e:
        print(f"{type(e).__name__}: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
