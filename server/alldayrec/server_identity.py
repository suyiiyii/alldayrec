"""Persistent server instance identity, Ed25519 address-verify keypair, and per-tenant queue_owner."""
from __future__ import annotations

from contextlib import contextmanager
import os
from pathlib import Path
import secrets
import threading
from typing import Any

from fastapi import Request

from alldayrec import core, db, filelock, tenant
from alldayrec import recorder_ownership_crypto as crypto

_LOCK = threading.Lock()
IDENTITY_VERSION = 1
IDENTITY_CAPABILITIES = ("queue_owner", "verify_ed25519")
RESERVED_CONFIG_KEYS = (
    "identity_version",
    "instance_id",
    "queue_owner",
    "account_uid",
    "server_verify_pub",
    "identity_capabilities",
)


def resolve_dir(app_state: Any = None) -> Path:
    explicit = getattr(app_state, "server_identity_dir", None) if app_state is not None else None
    if explicit is not None:
        return Path(explicit)
    if env_dir := os.environ.get("DATA_DIR"):
        return Path(env_dir)
    snap = tenant.snapshot(core.TENANTS)
    if snap:
        data_root = tenant.DATA_DIR.resolve()
        parents = [t.data.resolve().parent for t in snap]
        try:
            common = Path(os.path.commonpath([str(p) for p in parents]))
        except ValueError:
            return tenant.DATA_DIR
        if common == data_root or data_root in common.parents:
            return tenant.DATA_DIR
        return common
    return tenant.DATA_DIR


@contextmanager
def _locked(root: Path):
    root.mkdir(parents=True, exist_ok=True)
    with _LOCK, (root / "server_identity.lock").open("a+b") as lock:
        filelock.acquire(lock, shared=False, blocking=True)
        yield root


def instance_id(app_state: Any = None) -> str:
    root = resolve_dir(app_state)
    with _locked(root):
        path = root / "instance_id"
        if not path.exists():
            tmp = root / f".instance_id.{os.getpid()}.{secrets.token_hex(6)}.tmp"
            try:
                with tmp.open("w", encoding="utf-8") as f:
                    f.write(f"inst_{secrets.token_hex(12)}\n")
                    f.flush()
                    os.fsync(f.fileno())
                os.replace(tmp, path)
            except BaseException:
                tmp.unlink(missing_ok=True)
                raise
        value = path.read_text(encoding="utf-8").strip()
        if not crypto.is_valid_id(value):
            raise ValueError("invalid persisted instance_id")
        return value


def verify_keypair(app_state: Any = None) -> tuple[bytes, str]:
    root = resolve_dir(app_state)
    with _locked(root):
        path = root / "server_verify.key"
        if not path.exists():
            priv, _ = crypto.generate_ed25519_keypair()
            crypto.save_private_key_file(path, priv)
        priv = crypto.load_private_key_file(path)
        pub = crypto.b64url_encode(crypto.public_from_private(priv))
        return priv, pub


def verify_public_key(app_state: Any = None) -> str:
    return verify_keypair(app_state)[1]


def verify_challenge_message(server_id: str, inst_id: str, nonce: str, ts: int) -> bytes:
    return f"alldayrec-verify-ed25519-v1\n{server_id}\n{inst_id}\n{nonce}\n{ts}".encode("utf-8")


def sign_verify_challenge(app_state: Any, server_id: str, nonce: str, ts: int) -> tuple[str, str]:
    inst = instance_id(app_state)
    priv, _ = verify_keypair(app_state)
    sig = crypto.ed25519_sign(priv, verify_challenge_message(server_id, inst, nonce, ts))
    return inst, crypto.b64url_encode(sig)


def tenant_queue_owner() -> str:
    t = tenant.T()
    t.db.parent.mkdir(parents=True, exist_ok=True)
    try:
        uid = db.kv("queue_owner")
    except Exception:
        uid = None
    if uid is None:
        with db.tx() as c:
            c.execute("CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT)")
            db.ensure_queue_owner(c)
            uid = db.kv("queue_owner", c)
    if not crypto.is_valid_id(uid):
        raise ValueError("invalid persisted queue_owner")
    return uid


def client_config_identity(request: Request) -> dict[str, Any]:
    inst = instance_id(request.app.state)
    pub = verify_public_key(request.app.state)
    owner = tenant_queue_owner()
    return {
        "identity_version": IDENTITY_VERSION,
        "instance_id": inst,
        "queue_owner": owner,
        "account_uid": owner,
        "server_verify_pub": pub,
        "identity_capabilities": list(IDENTITY_CAPABILITIES),
    }
