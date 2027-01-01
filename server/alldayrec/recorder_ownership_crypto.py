"""Managed LR native authorization v1/v2 binary framing, message codecs, and pure Ed25519 helpers.

Implements docs/PROTOCOLS.md §9:
- Unpadded Base64url encoding/decoding and strict ID/name validation
- 20-byte ATT chunk framing (6-byte LE header + up to 14-byte data chunks)
- Exact binary layouts for HELLO, CHALLENGE, GRANT, READY, PROVE, RESULT, ERROR
- Domain-separated pure Ed25519 signatures (LR1/C, LR1/G, LR1/P, LR1/R) and SHA-256 hashes
"""
from __future__ import annotations

import base64
from collections.abc import Iterable
from dataclasses import dataclass
import hashlib
from pathlib import Path
import re
import secrets
import struct
import sys
from types import MappingProxyType

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.serialization import Encoding, NoEncryption, PrivateFormat, PublicFormat

from alldayrec import setup, tenant

PROTOCOL_VERSION = 1

FRAME_HEADER_LEN = 6
FRAME_CHUNK_LEN = 14
FRAME_MAX_LEN = FRAME_HEADER_LEN + FRAME_CHUNK_LEN  # 20 bytes
FRAME_MAX_TOTAL = 512

MSG_HELLO = 0x01
MSG_CHALLENGE = 0x02
MSG_GRANT = 0x03
MSG_READY = 0x04
MSG_PROVE = 0x05
MSG_RESULT = 0x06
MSG_ERROR = 0x07

HELLO_LEN = 49
CHALLENGE_LEN = 133
CHALLENGE_SIGNED_LEN = 69
GRANT_LEN = 151
GRANT_SIGNED_LEN = 87
READY_LEN = 64
PROVE_LEN = 64
RESULT_LEN = 117
RESULT_SIGNED_LEN = 53
ERROR_LEN = 2

DOMAIN_CHALLENGE = b"LR1/C"
DOMAIN_GRANT = b"LR1/G"
DOMAIN_PROVE = b"LR1/P"
DOMAIN_RESULT = b"LR1/R"

CAP_V1 = 0x01
CAP_OWNED = 0x02
CAP_RESERVED_MASK = 0xFC

STATUS_OK = 0
STATUS_UNSUPPORTED_VERSION = 1
STATUS_BAD_FRAME = 2
STATUS_WRONG_DEVICE = 3
STATUS_STALE_EPOCH = 4
STATUS_BAD_SIGNATURE = 5
STATUS_CHALLENGE_INVALID = 6
STATUS_ENCRYPTION_REQUIRED = 7
STATUS_DENIED = 8
STATUS_BUSY = 9
STATUS_TIMEOUT = 10
STATUS_STORAGE_FAILURE = 11

# Index 1..6 maps directly to wire action u8 codes (docs/PROTOCOLS.md §9.2).
ACTION_ORDER = ("", "connect", "repair", "renew", "claim", "board_clear", "release")
VALID_ACTIONS = frozenset(ACTION_ORDER[1:])
USAGE_ACTIONS = frozenset(("connect", "repair", "renew"))
LEASE_REQUEST_ACTIONS = frozenset(("connect", "repair", "board_clear"))

ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$", re.ASCII)
B64URL_RE = re.compile(r"^[A-Za-z0-9_-]+$", re.ASCII)
LR_NAME_RE = re.compile(r"^LR-[A-Z0-9]+(?:-[A-Z0-9]+)*-[0-9A-F]{4}$", re.ASCII)
BEAN_NAME_RE = re.compile(r"^D3200-[0-9A-F]{4}$", re.ASCII)


class WireError(ValueError):
    """Invalid binary framing, message layout, or cryptographic proof."""


def action_to_code(action: str) -> int:
    if not isinstance(action, str) or action not in VALID_ACTIONS:
        raise WireError(f"unknown action: {action!r}")
    return ACTION_ORDER.index(action)


def code_to_action(code: int) -> str:
    if type(code) is not int or not 1 <= code < len(ACTION_ORDER):
        raise WireError(f"unknown action code: {code!r}")
    return ACTION_ORDER[code]


def is_valid_id(value: object) -> bool:
    return isinstance(value, str) and bool(ID_RE.fullmatch(value))


def is_valid_device_name(family: str, device_name: object) -> bool:
    if not isinstance(device_name, str):
        return False
    if family == "lr":
        return bool(LR_NAME_RE.fullmatch(device_name))
    if family == "bean":
        return bool(BEAN_NAME_RE.fullmatch(device_name))
    return False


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


def random_id16() -> str:
    return b64url_encode(secrets.token_bytes(16))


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


def device_key_id(board_public_key: bytes) -> bytes:
    validate_ed25519_public(board_public_key)
    return sha256(bytes(board_public_key))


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
            raise PermissionError(f"{path}: restrict issuer key file to the current Windows user")
    elif path.stat().st_mode & 0o077:
        raise PermissionError(f"{path}: issuer key file must be mode 0600")
    raw = b64url_decode(path.read_text(encoding="utf-8").strip(), expected_len=32)
    validate_ed25519_private(raw)
    return raw


# --- §9.2 20-byte ATT Framing ---

def encode_frames(msg_type: int, body: bytes, *, version: int = PROTOCOL_VERSION) -> list[bytes]:
    if type(version) is not int or not 0 <= version <= 255:
        raise WireError("invalid protocol version")
    if type(msg_type) is not int or not 0 <= msg_type <= 255:
        raise WireError("invalid message type")
    if not isinstance(body, (bytes, bytearray)):
        raise WireError("body must be bytes")
    total = len(body)
    if not 1 <= total <= FRAME_MAX_TOTAL:
        raise WireError(f"message length {total} outside 1..{FRAME_MAX_TOTAL}")
    frames: list[bytes] = []
    offset = 0
    while offset < total:
        chunk = bytes(body[offset : offset + FRAME_CHUNK_LEN])
        frames.append(struct.pack("<BBHH", version, msg_type, offset, total) + chunk)
        offset += len(chunk)
    return frames


class FrameAssembler:
    """Strict sequential reassembler for §9.2 20-byte ATT frames. Clears state on any error."""

    def __init__(self) -> None:
        self._msg_type: int | None = None
        self._total: int = 0
        self._buf = bytearray()

    def reset(self) -> None:
        self._msg_type = None
        self._total = 0
        self._buf.clear()

    def feed(self, frame: bytes) -> tuple[int, bytes] | None:
        try:
            if not isinstance(frame, (bytes, bytearray)):
                raise WireError("frame must be bytes")
            if len(frame) <= FRAME_HEADER_LEN or len(frame) > FRAME_MAX_LEN:
                raise WireError(f"frame length {len(frame)} invalid")
            version, msg_type, offset, total = struct.unpack_from("<BBHH", frame, 0)
            data = bytes(frame[FRAME_HEADER_LEN:])
            if version != PROTOCOL_VERSION:
                raise WireError(f"unsupported frame version {version}")
            if not 1 <= total <= FRAME_MAX_TOTAL:
                raise WireError(f"invalid total length {total}")
            if self._msg_type is None:
                if offset != 0:
                    raise WireError(f"first frame offset must be 0, got {offset}")
                self._msg_type = msg_type
                self._total = total
            else:
                if msg_type != self._msg_type:
                    raise WireError("frame type changed mid-message")
                if total != self._total:
                    raise WireError("frame total length changed mid-message")
                if offset != len(self._buf):
                    raise WireError(f"expected offset {len(self._buf)}, got {offset}")
            remaining = self._total - len(self._buf)
            expected_chunk = min(FRAME_CHUNK_LEN, remaining)
            if len(data) != expected_chunk:
                raise WireError(f"expected chunk length {expected_chunk}, got {len(data)}")
            self._buf.extend(data)
            if len(self._buf) == self._total:
                done = (self._msg_type, bytes(self._buf))
                self.reset()
                return done
            return None
        except Exception:
            self.reset()
            raise


def decode_frames(frames: Iterable[bytes], *, expected_type: int | None = None) -> tuple[int, bytes]:
    assembler = FrameAssembler()
    result: tuple[int, bytes] | None = None
    for frame in frames:
        if result is not None:
            raise WireError("trailing frame after complete message")
        result = assembler.feed(frame)
    if result is None:
        raise WireError("incomplete message frames")
    msg_type, body = result
    if expected_type is not None and msg_type != expected_type:
        raise WireError(f"expected message type 0x{expected_type:02x}, got 0x{msg_type:02x}")
    return msg_type, body


# --- §9.2 Binary Message Codecs ---

@dataclass(frozen=True)
class HelloMessage:
    action: int
    request_id: bytes
    phone_key: bytes

    def encode(self) -> bytes:
        code_to_action(self.action)
        if len(self.request_id) != 16:
            raise WireError("HELLO request_id must be 16 bytes")
        validate_ed25519_public(self.phone_key)
        return struct.pack("<B", self.action) + bytes(self.request_id) + bytes(self.phone_key)

    @classmethod
    def decode(cls, raw: bytes) -> HelloMessage:
        if not isinstance(raw, (bytes, bytearray)) or len(raw) != HELLO_LEN:
            raise WireError(f"HELLO must be {HELLO_LEN} bytes")
        action = raw[0]
        code_to_action(action)
        req_id = bytes(raw[1:17])
        phone_key = bytes(raw[17:49])
        validate_ed25519_public(phone_key)
        return cls(action=action, request_id=req_id, phone_key=phone_key)


@dataclass(frozen=True)
class ChallengeMessage:
    capabilities: int
    device_key_id: bytes
    owner_epoch: int
    nonce: bytes
    board_sig: bytes

    def unsigned_bytes(self) -> bytes:
        if not 0 <= self.capabilities <= 0xFF:
            raise WireError("invalid capabilities")
        if len(self.device_key_id) != 32:
            raise WireError("CHALLENGE device_key_id must be 32 bytes")
        if type(self.owner_epoch) is not int or not 0 <= self.owner_epoch <= 0xFFFFFFFF:
            raise WireError("invalid owner_epoch")
        if len(self.nonce) != 32:
            raise WireError("CHALLENGE nonce must be 32 bytes")
        return (
            struct.pack("<B", self.capabilities)
            + bytes(self.device_key_id)
            + struct.pack("<I", self.owner_epoch)
            + bytes(self.nonce)
        )

    def encode(self) -> bytes:
        if len(self.board_sig) != 64:
            raise WireError("CHALLENGE board_sig must be 64 bytes")
        return self.unsigned_bytes() + bytes(self.board_sig)

    @classmethod
    def decode(cls, raw: bytes) -> ChallengeMessage:
        if not isinstance(raw, (bytes, bytearray)) or len(raw) != CHALLENGE_LEN:
            raise WireError(f"CHALLENGE must be {CHALLENGE_LEN} bytes")
        caps = raw[0]
        dev_key_id = bytes(raw[1:33])
        (epoch,) = struct.unpack_from("<I", raw, 33)
        nonce = bytes(raw[37:69])
        sig = bytes(raw[69:133])
        return cls(capabilities=caps, device_key_id=dev_key_id, owner_epoch=epoch, nonce=nonce, board_sig=sig)


@dataclass(frozen=True)
class GrantMessage:
    action: int
    request_id: bytes
    device_key_id: bytes
    owner_epoch: int
    transcript: bytes
    ttl_s: int
    issuer_sig: bytes

    def unsigned_bytes(self) -> bytes:
        code_to_action(self.action)
        if len(self.request_id) != 16:
            raise WireError("GRANT request_id must be 16 bytes")
        if len(self.device_key_id) != 32:
            raise WireError("GRANT device_key_id must be 32 bytes")
        if type(self.owner_epoch) is not int or not 0 <= self.owner_epoch <= 0xFFFFFFFF:
            raise WireError("invalid owner_epoch")
        if len(self.transcript) != 32:
            raise WireError("GRANT transcript must be 32 bytes")
        if type(self.ttl_s) is not int or not 1 <= self.ttl_s <= 299:
            raise WireError("GRANT ttl_s must be in 1..299")
        return (
            struct.pack("<B", self.action)
            + bytes(self.request_id)
            + bytes(self.device_key_id)
            + struct.pack("<I", self.owner_epoch)
            + bytes(self.transcript)
            + struct.pack("<H", self.ttl_s)
        )

    def encode(self) -> bytes:
        if len(self.issuer_sig) != 64:
            raise WireError("GRANT issuer_sig must be 64 bytes")
        return self.unsigned_bytes() + bytes(self.issuer_sig)

    @classmethod
    def decode(cls, raw: bytes) -> GrantMessage:
        if not isinstance(raw, (bytes, bytearray)) or len(raw) != GRANT_LEN:
            raise WireError(f"GRANT must be {GRANT_LEN} bytes")
        action = raw[0]
        code_to_action(action)
        req_id = bytes(raw[1:17])
        dev_key_id = bytes(raw[17:49])
        (epoch,) = struct.unpack_from("<I", raw, 49)
        transcript = bytes(raw[53:85])
        (ttl_s,) = struct.unpack_from("<H", raw, 85)
        sig = bytes(raw[87:151])
        return cls(
            action=action,
            request_id=req_id,
            device_key_id=dev_key_id,
            owner_epoch=epoch,
            transcript=transcript,
            ttl_s=ttl_s,
            issuer_sig=sig,
        )


@dataclass(frozen=True)
class ReadyMessage:
    grant_hash: bytes
    link_nonce: bytes

    def encode(self) -> bytes:
        if len(self.grant_hash) != 32 or len(self.link_nonce) != 32:
            raise WireError("READY fields must be 32 bytes each")
        return bytes(self.grant_hash) + bytes(self.link_nonce)

    @classmethod
    def decode(cls, raw: bytes) -> ReadyMessage:
        if not isinstance(raw, (bytes, bytearray)) or len(raw) != READY_LEN:
            raise WireError(f"READY must be {READY_LEN} bytes")
        return cls(grant_hash=bytes(raw[0:32]), link_nonce=bytes(raw[32:64]))


@dataclass(frozen=True)
class ProveMessage:
    phone_sig: bytes

    def encode(self) -> bytes:
        if len(self.phone_sig) != 64:
            raise WireError("PROVE phone_sig must be 64 bytes")
        return bytes(self.phone_sig)

    @classmethod
    def decode(cls, raw: bytes) -> ProveMessage:
        if not isinstance(raw, (bytes, bytearray)) or len(raw) != PROVE_LEN:
            raise WireError(f"PROVE must be {PROVE_LEN} bytes")
        return cls(phone_sig=bytes(raw))


@dataclass(frozen=True)
class ResultMessage:
    status: int
    request_id: bytes
    epoch_after: int
    grant_hash: bytes
    result_sig: bytes

    def unsigned_bytes(self) -> bytes:
        if type(self.status) is not int or not 0 <= self.status <= 0xFF:
            raise WireError("invalid RESULT status")
        if len(self.request_id) != 16:
            raise WireError("RESULT request_id must be 16 bytes")
        if type(self.epoch_after) is not int or not 0 <= self.epoch_after <= 0xFFFFFFFF:
            raise WireError("invalid epoch_after")
        if len(self.grant_hash) != 32:
            raise WireError("RESULT grant_hash must be 32 bytes")
        return (
            struct.pack("<B", self.status)
            + bytes(self.request_id)
            + struct.pack("<I", self.epoch_after)
            + bytes(self.grant_hash)
        )

    def encode(self) -> bytes:
        if len(self.result_sig) != 64:
            raise WireError("RESULT result_sig must be 64 bytes")
        return self.unsigned_bytes() + bytes(self.result_sig)

    @classmethod
    def decode(cls, raw: bytes) -> ResultMessage:
        if not isinstance(raw, (bytes, bytearray)) or len(raw) != RESULT_LEN:
            raise WireError(f"RESULT must be {RESULT_LEN} bytes")
        status = raw[0]
        req_id = bytes(raw[1:17])
        (epoch_after,) = struct.unpack_from("<I", raw, 17)
        grant_hash = bytes(raw[21:53])
        sig = bytes(raw[53:117])
        return cls(status=status, request_id=req_id, epoch_after=epoch_after, grant_hash=grant_hash, result_sig=sig)


@dataclass(frozen=True)
class ErrorMessage:
    status: int
    failed_type: int

    def encode(self) -> bytes:
        if not (0 <= self.status <= 0xFF and 0 <= self.failed_type <= 0xFF):
            raise WireError("invalid ERROR bytes")
        return struct.pack("<BB", self.status, self.failed_type)

    @classmethod
    def decode(cls, raw: bytes) -> ErrorMessage:
        if not isinstance(raw, (bytes, bytearray)) or len(raw) != ERROR_LEN:
            raise WireError(f"ERROR must be {ERROR_LEN} bytes")
        return cls(status=raw[0], failed_type=raw[1])


# --- High-level Signing & Verification Helpers ---

def make_challenge(
    board_private_key: bytes,
    hello_bytes: bytes,
    *,
    owned: bool,
    owner_epoch: int,
    nonce: bytes,
) -> bytes:
    HelloMessage.decode(hello_bytes)
    board_pub = public_from_private(board_private_key)
    dev_key_id = device_key_id(board_pub)
    caps = CAP_V1 | (CAP_OWNED if owned else 0)
    unsigned = ChallengeMessage(caps, dev_key_id, owner_epoch, nonce, b"\x00" * 64).unsigned_bytes()
    sig = ed25519_sign(board_private_key, DOMAIN_CHALLENGE + hello_bytes + unsigned)
    return unsigned + sig


def verify_challenge(
    hello_bytes: bytes,
    challenge_bytes: bytes,
    board_public_key: bytes,
    *,
    expected_action: str,
    expected_request_id: bytes,
    expected_epoch: int,
) -> tuple[HelloMessage, ChallengeMessage]:
    hello = HelloMessage.decode(hello_bytes)
    chal = ChallengeMessage.decode(challenge_bytes)
    expected_action_code = action_to_code(expected_action)
    if hello.action != expected_action_code:
        raise WireError("HELLO action mismatch")
    if hello.request_id != expected_request_id:
        raise WireError("HELLO request_id mismatch")
    if (chal.capabilities & CAP_V1) == 0 or (chal.capabilities & CAP_RESERVED_MASK) != 0:
        raise WireError("invalid CHALLENGE capabilities")
    is_owned = bool(chal.capabilities & CAP_OWNED)
    if expected_action == "claim" and is_owned:
        raise WireError("claim requires unowned board capabilities")
    if expected_action != "claim" and not is_owned:
        raise WireError(f"{expected_action} requires owned board capabilities")
    expected_key_id = device_key_id(board_public_key)
    if chal.device_key_id != expected_key_id:
        raise WireError("CHALLENGE device_key_id mismatch")
    if chal.owner_epoch != expected_epoch:
        raise WireError("CHALLENGE owner_epoch mismatch")
    if not ed25519_verify(board_public_key, chal.board_sig, DOMAIN_CHALLENGE + hello_bytes + challenge_bytes[:CHALLENGE_SIGNED_LEN]):
        raise WireError("invalid CHALLENGE board_sig")
    return hello, chal


def make_grant(
    issuer_private_key: bytes,
    hello_bytes: bytes,
    challenge_bytes: bytes,
    *,
    action: str,
    request_id: bytes,
    device_key_id_bytes: bytes,
    owner_epoch: int,
    ttl_s: int,
) -> tuple[bytes, bytes, bytes]:
    transcript = sha256(hello_bytes + challenge_bytes)
    action_code = action_to_code(action)
    unsigned = GrantMessage(
        action=action_code,
        request_id=request_id,
        device_key_id=device_key_id_bytes,
        owner_epoch=owner_epoch,
        transcript=transcript,
        ttl_s=ttl_s,
        issuer_sig=b"\x00" * 64,
    ).unsigned_bytes()
    sig = ed25519_sign(issuer_private_key, DOMAIN_GRANT + unsigned)
    grant_bytes = unsigned + sig
    return grant_bytes, transcript, sha256(grant_bytes)


def verify_grant(
    grant_bytes: bytes,
    issuer_public_key: bytes,
    *,
    expected_action: str,
    expected_request_id: bytes,
    expected_device_key_id: bytes,
    expected_epoch: int,
    expected_transcript: bytes,
) -> GrantMessage:
    grant = GrantMessage.decode(grant_bytes)
    if grant.action != action_to_code(expected_action):
        raise WireError("GRANT action mismatch")
    if grant.request_id != expected_request_id:
        raise WireError("GRANT request_id mismatch")
    if grant.device_key_id != expected_device_key_id:
        raise WireError("GRANT device_key_id mismatch")
    if grant.owner_epoch != expected_epoch:
        raise WireError("GRANT owner_epoch mismatch")
    if grant.transcript != expected_transcript:
        raise WireError("GRANT transcript mismatch")
    if not 1 <= grant.ttl_s <= 299:
        raise WireError("GRANT ttl_s out of range")
    if not ed25519_verify(issuer_public_key, grant.issuer_sig, DOMAIN_GRANT + grant_bytes[:GRANT_SIGNED_LEN]):
        raise WireError("invalid GRANT issuer_sig")
    return grant


def make_prove(phone_private_key: bytes, ready_bytes: bytes) -> bytes:
    ReadyMessage.decode(ready_bytes)
    return ed25519_sign(phone_private_key, DOMAIN_PROVE + ready_bytes)


def verify_prove(prove_bytes: bytes, ready_bytes: bytes, phone_public_key: bytes) -> ProveMessage:
    ReadyMessage.decode(ready_bytes)
    prove = ProveMessage.decode(prove_bytes)
    if not ed25519_verify(phone_public_key, prove.phone_sig, DOMAIN_PROVE + ready_bytes):
        raise WireError("invalid PROVE phone_sig")
    return prove


def make_result(
    board_private_key: bytes,
    *,
    status: int,
    request_id: bytes,
    epoch_after: int,
    grant_hash: bytes,
) -> bytes:
    unsigned = ResultMessage(
        status=status,
        request_id=request_id,
        epoch_after=epoch_after,
        grant_hash=grant_hash,
        result_sig=b"\x00" * 64,
    ).unsigned_bytes()
    sig = ed25519_sign(board_private_key, DOMAIN_RESULT + unsigned)
    return unsigned + sig


def verify_result(
    result_bytes: bytes,
    board_public_key: bytes,
    *,
    expected_request_id: bytes,
    expected_epoch_after: int,
    expected_grant_hash: bytes,
    require_ok: bool = True,
) -> ResultMessage:
    result = ResultMessage.decode(result_bytes)
    if require_ok and result.status != STATUS_OK:
        raise WireError(f"RESULT status is non-zero: {result.status}")
    if result.request_id != expected_request_id:
        raise WireError("RESULT request_id mismatch")
    if result.epoch_after != expected_epoch_after:
        raise WireError("RESULT epoch_after mismatch")
    if result.grant_hash != expected_grant_hash:
        raise WireError("RESULT grant_hash mismatch")
    if not ed25519_verify(board_public_key, result.result_sig, DOMAIN_RESULT + result_bytes[:RESULT_SIGNED_LEN]):
        raise WireError("invalid RESULT result_sig")
    return result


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
    return encode_frames(kind, body, version=V2)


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
