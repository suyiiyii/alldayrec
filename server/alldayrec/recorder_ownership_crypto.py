"""Offline LR tenant certificates, proofs and ATT framing (docs/PROTOCOLS.md §9)."""
from __future__ import annotations

import base64
from collections.abc import Iterable
from dataclasses import dataclass
import hashlib
from pathlib import Path
import re
import struct
import sys
from types import MappingProxyType

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.serialization import Encoding, NoEncryption, PrivateFormat, PublicFormat

from alldayrec import setup, tenant

FRAME_HEADER_LEN = 6
FRAME_CHUNK_LEN = 14

MSG_HELLO = 0x01
MSG_CHALLENGE = 0x02
MSG_READY = 0x04
MSG_RESULT = 0x06
MSG_ERROR = 0x07

STATUS_OK = 0

ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$", re.ASCII)
B64URL_RE = re.compile(r"^[A-Za-z0-9_-]+$", re.ASCII)


class WireError(ValueError):
    """Invalid binary framing, message layout, or cryptographic proof."""


def is_valid_id(value: object) -> bool:
    return isinstance(value, str) and bool(ID_RE.fullmatch(value))


def b64url_encode(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def b64url_decode(value: object, *, expected_len: int | None = None) -> bytes:
    """Decode strict canonical unpadded Base64url (RFC 4648 §5)."""
    if not isinstance(value, str) or not value or not B64URL_RE.fullmatch(value):
        raise WireError("invalid base64url")
    if len(value) % 4 == 1:
        raise WireError("invalid base64url length")
    padded = value + "=" * ((4 - len(value) % 4) % 4)
    try:
        raw = base64.urlsafe_b64decode(padded.encode("ascii"))
    except ValueError as exc:
        raise WireError("invalid base64url") from exc
    if b64url_encode(raw) != value:
        raise WireError("non-canonical base64url")
    if expected_len is not None and len(raw) != expected_len:
        raise WireError(f"expected {expected_len} bytes, got {len(raw)}")
    return raw


def sha256(data: bytes) -> bytes:
    return hashlib.sha256(data).digest()


def validate_ed25519_public(public_bytes: bytes) -> Ed25519PublicKey:
    if not isinstance(public_bytes, (bytes, bytearray)) or len(public_bytes) != 32:
        raise WireError("Ed25519 public key must be 32 bytes")
    try:
        return Ed25519PublicKey.from_public_bytes(bytes(public_bytes))
    except ValueError as exc:
        raise WireError("invalid Ed25519 public key") from exc


def validate_ed25519_private(private_bytes: bytes) -> Ed25519PrivateKey:
    if not isinstance(private_bytes, (bytes, bytearray)) or len(private_bytes) != 32:
        raise WireError("Ed25519 private key must be 32 bytes")
    try:
        return Ed25519PrivateKey.from_private_bytes(bytes(private_bytes))
    except ValueError as exc:
        raise WireError("invalid Ed25519 private key") from exc


def generate_ed25519_keypair() -> tuple[bytes, bytes]:
    priv = Ed25519PrivateKey.generate()
    priv_bytes = priv.private_bytes(Encoding.Raw, PrivateFormat.Raw, NoEncryption())
    pub_bytes = priv.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
    return priv_bytes, pub_bytes


def public_from_private(private_bytes: bytes) -> bytes:
    priv = validate_ed25519_private(private_bytes)
    return priv.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)


def ed25519_sign(private_bytes: bytes, message: bytes) -> bytes:
    priv = validate_ed25519_private(private_bytes)
    return priv.sign(message)


def ed25519_verify(public_bytes: bytes, signature: bytes, message: bytes) -> bool:
    if not isinstance(signature, (bytes, bytearray)) or len(signature) != 64:
        return False
    try:
        pub = validate_ed25519_public(public_bytes)
        pub.verify(bytes(signature), message)
        return True
    except (WireError, InvalidSignature, ValueError):
        return False


def save_private_key_file(path: Path, private_bytes: bytes) -> None:
    validate_ed25519_private(private_bytes)
    setup.private_write(path, b64url_encode(bytes(private_bytes)) + "\n")


def load_private_key_file(path: Path) -> bytes:
    if not path.is_file():
        raise FileNotFoundError(str(path))
    if sys.platform == "win32":
        if not tenant._private_windows_file(path):
            raise PermissionError(f"{path}: restrict tenant root key file to the current Windows user")
    elif path.stat().st_mode & 0o077:
        raise PermissionError(f"{path}: tenant root key file must be mode 0600")
    raw = b64url_decode(path.read_text(encoding="utf-8").strip(), expected_len=32)
    validate_ed25519_private(raw)
    return raw


# --- §9 offline tenant certificates (v2). All signatures cover unframed bytes. ---

V2 = 2
CERT_VERSION = 1
CERT_LIFETIME = 100 * 365 * 86400
_CERT_HEADER = struct.Struct("<B32s32s32sQQ")
CERT_LEN = _CERT_HEADER.size + 64
MSG_CERT_PROOF = 3
MSG_PROVE_SECURE = 5
STATUS_WIPE_FAILED = 12


@dataclass(frozen=True)
class TenantCertificate:
    tenant_id_hash: bytes
    tenant_root_pub: bytes
    phone_pub: bytes
    issued_at: int
    expires_at: int
    cert_hash: bytes

    @property
    def anchor(self) -> tuple[bytes, bytes]:
        return self.tenant_id_hash, self.tenant_root_pub


def validate_v2_public(key: bytes) -> None:
    validate_ed25519_public(key)
    # Import alone checks length on some backends. Check public point encoding
    # (RFC 8032 §5.1.3) before issuing a long-lived credential. No secret inputs.
    p = (1 << 255) - 19
    y = int.from_bytes(key, "little") & ((1 << 255) - 1)
    if y <= 1 or y >= p - 1:
        raise WireError("invalid Ed25519 public key")
    d = -121665 * pow(121666, -1, p) % p
    yy = y * y % p
    xx = (yy - 1) * pow(1 + d * yy, -1, p) % p
    # A square x must exist. Exclude order eight as well (doubling gives y=0).
    if pow(xx, (p - 1) // 2, p) != 1 or (xx + yy) % p == 0:
        raise WireError("invalid Ed25519 public key")


def issue_certificate(root_private: bytes, tenant_uid: str, phone_pub: bytes, issued_at: int) -> bytes:
    validate_v2_public(phone_pub)
    if type(issued_at) is not int or not 0 <= issued_at < (1 << 64) - CERT_LIFETIME:
        raise WireError("invalid issue time")
    header = _CERT_HEADER.pack(
        CERT_VERSION, sha256(tenant_uid.encode("utf-8")), public_from_private(root_private),
        phone_pub, issued_at, issued_at + CERT_LIFETIME,
    )
    return header + ed25519_sign(root_private, b"LR2/CERT" + header)


def _certificate_hash(cert: bytes) -> bytes:
    if len(cert) != CERT_LEN:
        raise WireError("invalid certificate length")
    return sha256(cert)


def verify_certificate(cert: bytes, *, now: int | None) -> TenantCertificate:
    """Check internal validity. Callers must compare BOTH anchor fields before authorizing.
    Only a verifier without a trusted clock may pass now=None.
    """
    cert_hash = _certificate_hash(cert)
    version, *fields = _CERT_HEADER.unpack_from(cert)
    parsed = TenantCertificate(*fields, cert_hash=cert_hash)
    if version != CERT_VERSION or parsed.expires_at - parsed.issued_at != CERT_LIFETIME:
        raise WireError("invalid certificate header")
    validate_v2_public(parsed.tenant_root_pub)
    validate_v2_public(parsed.phone_pub)
    if not ed25519_verify(parsed.tenant_root_pub, cert[-64:], b"LR2/CERT" + cert[:-64]):
        raise WireError("invalid certificate signature")
    if now is not None and not parsed.issued_at <= now < parsed.expires_at:
        raise WireError("certificate outside validity period")
    return parsed


_V2_LAYOUTS = MappingProxyType({
    MSG_HELLO: struct.Struct("<B"),
    MSG_CHALLENGE: struct.Struct("<BB32s"),
    MSG_CERT_PROOF: struct.Struct("<177s64s"),
    MSG_READY: struct.Struct("<B32s"),
    MSG_PROVE_SECURE: struct.Struct("<64s"),
    MSG_RESULT: struct.Struct("<BB"),
    MSG_ERROR: struct.Struct("<BB"),
})


def decode_v2_message(kind: int, body: bytes) -> tuple:
    """Structural checks only. Verify CERT_PROOF and PROVE_SECURE separately."""
    if (type(kind) is not int or kind not in _V2_LAYOUTS
            or not isinstance(body, (bytes, bytearray)) or len(body) != _V2_LAYOUTS[kind].size):
        raise WireError("invalid v2 message type or length")
    fields = _V2_LAYOUTS[kind].unpack(body)
    if (
        (kind == MSG_HELLO and fields[0] != 0)
        or (kind == MSG_CHALLENGE and (fields[0] != 1 or fields[1] > 2))
        or (kind == MSG_READY and fields[0] > 1)
        or (kind == MSG_RESULT and (fields[0] != STATUS_OK or fields[1] > 3))
        or (kind == MSG_ERROR and not 1 <= fields[0] <= STATUS_WIPE_FAILED)
    ):
        raise WireError("invalid v2 message fields")
    return fields


def encode_v2_message(kind: int, *fields: int | bytes) -> bytes:
    try:
        body = _V2_LAYOUTS[kind].pack(*fields)
    except (KeyError, struct.error, TypeError) as exc:
        raise WireError("invalid v2 message") from exc
    # 'Ns' would silently pad or truncate an incorrectly sized nonce or signature.
    if decode_v2_message(kind, body) != fields:
        raise WireError("invalid v2 field size")
    return body


def encode_v2_frames(kind: int, body: bytes) -> list[bytes]:
    decode_v2_message(kind, body)
    return [
        struct.pack("<BBHH", V2, kind, offset, len(body)) + body[offset:offset + FRAME_CHUNK_LEN]
        for offset in range(0, len(body), FRAME_CHUNK_LEN)
    ]


def decode_v2_frames(frames: Iterable[bytes], *, expected_type: int) -> bytes:
    if type(expected_type) is not int or expected_type not in _V2_LAYOUTS:
        raise WireError("unknown v2 type")
    total = _V2_LAYOUTS[expected_type].size
    body = bytearray()
    for frame in frames:
        offset = len(body)
        header = struct.pack("<BBHH", V2, expected_type, offset, total)
        if (not isinstance(frame, (bytes, bytearray)) or offset >= total
                or len(frame) != FRAME_HEADER_LEN + min(FRAME_CHUNK_LEN, total - offset)
                or not frame.startswith(header)):
            raise WireError("invalid v2 fragment")
        body.extend(frame[FRAME_HEADER_LEN:])
    decode_v2_message(expected_type, body)
    return bytes(body)


def _proof_input(challenge: bytes, cert_hash: bytes) -> bytes:
    decode_v2_message(MSG_CHALLENGE, challenge)
    return b"LR2/PROOF" + challenge + cert_hash


def _secure_input(challenge: bytes, ready: bytes, cert_hash: bytes) -> bytes:
    decode_v2_message(MSG_CHALLENGE, challenge)
    decode_v2_message(MSG_READY, ready)
    return b"LR2/SEC" + challenge + ready + cert_hash


def make_cert_proof(phone_private: bytes, cert: bytes, challenge: bytes) -> bytes:
    signature = ed25519_sign(phone_private, _proof_input(challenge, _certificate_hash(cert)))
    return encode_v2_message(MSG_CERT_PROOF, cert, signature)


def verify_cert_proof(body: bytes, challenge: bytes, *, now: int | None) -> TenantCertificate:
    cert, signature = decode_v2_message(MSG_CERT_PROOF, body)
    parsed = verify_certificate(cert, now=now)
    if not ed25519_verify(parsed.phone_pub, signature, _proof_input(challenge, parsed.cert_hash)):
        raise WireError("invalid phone proof")
    return parsed


def make_prove_secure(phone_private: bytes, cert: bytes, challenge: bytes, ready: bytes) -> bytes:
    return ed25519_sign(phone_private, _secure_input(challenge, ready, _certificate_hash(cert)))


def verify_prove_secure(body: bytes, verified: TenantCertificate, challenge: bytes, ready: bytes) -> None:
    """Use the key and digest from this connection's verified CERT_PROOF."""
    decode_v2_message(MSG_PROVE_SECURE, body)
    if not ed25519_verify(verified.phone_pub, body, _secure_input(challenge, ready, verified.cert_hash)):
        raise WireError("invalid secure proof")
