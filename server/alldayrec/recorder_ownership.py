"""Issue offline LR phone certificates for authenticated tenants (docs/PROTOCOLS.md §9)."""
from __future__ import annotations

from contextlib import contextmanager
import logging
import os
from pathlib import Path
import secrets
import sqlite3
import sys
import threading
import time
from typing import Any

import anyio.to_thread
from fastapi import APIRouter, Request
from fastapi.responses import JSONResponse

from alldayrec import auth, core, db, filelock, tenant, threads
from alldayrec import recorder_ownership_crypto as crypto

log = logging.getLogger("live")

CERTIFICATE_ENDPOINT = "/api/recorder-ownership/certificate"

router = APIRouter()
_STORE_LOCK = threading.Lock()

# These are the only tables used for certificate issuance. Leave unrelated tables untouched.
INDEX_SCHEMA = """
CREATE TABLE IF NOT EXISTS instance_meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS tenant_registry (
    tenant_uid TEXT PRIMARY KEY,
    tenant_id TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
"""


class OwnershipDeny(Exception):
    def __init__(self, status_code: int, reason: str) -> None:
        super().__init__(reason)
        self.status_code = status_code
        self.reason = reason


def resolve_db_path(app_state: Any = None) -> Path:
    explicit = getattr(app_state, "recorder_ownership_db", None) if app_state is not None else None
    if explicit is not None:
        return Path(explicit)
    if env_db := os.environ.get("RECORDER_OWNERSHIP_DB"):
        return Path(env_db)
    if env_dir := os.environ.get("DATA_DIR"):
        return Path(env_dir) / "recorder_ownership.db"
    snap = tenant.snapshot(core.TENANTS)
    if snap:
        data_root = tenant.DATA_DIR.resolve()
        parents = [t.data.resolve().parent for t in snap]
        try:
            common = Path(os.path.commonpath([str(p) for p in parents]))
        except ValueError:
            return tenant.DATA_DIR / "recorder_ownership.db"
        if common == data_root or data_root in common.parents:
            return tenant.DATA_DIR / "recorder_ownership.db"
        return common / "recorder_ownership.db"
    return tenant.DATA_DIR / "recorder_ownership.db"


def _certificate_uid(request: Request, *, issuing: bool) -> str:
    """Only the authenticated tenant or its trusted provider selects the signing identity."""
    t = tenant.current.get(None)
    if t is None:
        raise OwnershipDeny(401, "unauthenticated")
    if request.scope.get("mcp_link_id") or t.ownership_mode == "disabled":
        raise OwnershipDeny(403, "forbidden")

    result: auth.AuthResult | None = request.scope.get("auth")
    uid = t.ownership_tenant_uid
    permissions = t.ownership_permissions if t.ownership_permissions is not None else ("use",)
    if result is not None:
        if result.token_kind in ("upload", "mcp") or (
            result.scopes is not None and auth.SCOPE_FULL not in result.scopes
        ):
            raise OwnershipDeny(403, "forbidden")
        extra = result.extras
        if issuing and (result.token_kind == "cookie" or extra.get("via") == "cookie"):
            raise OwnershipDeny(401, "unauthenticated")
        # Keep provider credential checks without storing any per-user identity mappings.
        subject = extra.get("ownership_subject_id")
        if subject is None:
            subject = extra.get("subject_id")
        provider = extra.get("provider")
        if subject is None and isinstance(provider, str) and provider.strip():
            if not isinstance(result.subject, str) or not result.subject.strip():
                raise OwnershipDeny(403, "forbidden")
        elif not crypto.is_valid_id(result.subject if subject is None else subject):
            raise OwnershipDeny(403, "forbidden")
        if extra.get("credential_id") is not None and not crypto.is_valid_id(extra["credential_id"]):
            raise OwnershipDeny(403, "forbidden")
        if extra.get("tenant_uid") is not None:
            uid = extra["tenant_uid"]
        permissions = extra.get("ownership_permissions", extra.get("permissions", permissions))
    elif issuing and (not t.token or request.scope.get("auth_via") != "bearer"):
        raise OwnershipDeny(401, "unauthenticated")

    if issuing:
        header = request.headers.get("authorization", "")
        if header[:7].lower() != "bearer " or not header[7:].strip():
            raise OwnershipDeny(401, "unauthenticated")
    if (not isinstance(permissions, (list, tuple, set, frozenset)) or "use" not in permissions
            or any(p not in tenant.OWNERSHIP_PERMS for p in permissions)):
        raise OwnershipDeny(403, "forbidden")
    if uid is None:
        # Direct pairing may request client-config before the tenant's first full db.init().
        t.db.parent.mkdir(parents=True, exist_ok=True)
        with db.tx() as c:
            c.execute("CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT)")
            db.ensure_recorder_uid(c)
            uid = db.kv("recorder_ownership:tenant_uid", c)
        if not crypto.is_valid_id(uid):
            raise ValueError("invalid persisted tenant UID")
    if not crypto.is_valid_id(uid):
        raise OwnershipDeny(403, "forbidden")
    return uid


@contextmanager
def _index(path: Path):
    path.parent.mkdir(parents=True, exist_ok=True)
    with _STORE_LOCK, path.with_name(path.name + ".lock").open("a+b") as lock:
        filelock.acquire(lock, shared=False, blocking=True)
        c = sqlite3.connect(path, timeout=30.0)
        try:
            c.row_factory = sqlite3.Row
            c.execute("PRAGMA journal_mode=WAL")
            c.executescript(INDEX_SCHEMA)
            with c:
                c.execute("BEGIN IMMEDIATE")
                yield c
        finally:
            c.close()


def _instance_id(c: sqlite3.Connection) -> str:
    env_id = os.environ.get("RECORDER_OWNERSHIP_INSTANCE_ID")
    if env_id is not None and not crypto.is_valid_id(env_id):
        raise ValueError("invalid RECORDER_OWNERSHIP_INSTANCE_ID")
    row = c.execute("SELECT value FROM instance_meta WHERE key = 'instance_id'").fetchone()
    if row is not None:
        persisted = row["value"]
        if not crypto.is_valid_id(persisted):
            raise ValueError("corrupted persisted instance_id")
        if env_id is not None and env_id != persisted:
            raise ValueError("RECORDER_OWNERSHIP_INSTANCE_ID conflicts with persisted instance_id")
        return persisted
    value = env_id or f"inst_{secrets.token_hex(12)}"
    c.execute("INSERT INTO instance_meta(key, value) VALUES ('instance_id', ?)", (value,))
    return value


def _register(c: sqlite3.Connection, uid: str, now: int) -> None:
    tenant_id = tenant.T().id
    c.execute(
        "INSERT OR IGNORE INTO tenant_registry(tenant_uid, tenant_id, created_at) VALUES (?, ?, ?)",
        (uid, tenant_id, now),
    )
    row = c.execute("SELECT tenant_id FROM tenant_registry WHERE tenant_uid = ?", (uid,)).fetchone()
    if row is None or row["tenant_id"] != tenant_id:
        raise OwnershipDeny(403, "forbidden")


def client_config_block(request: Request) -> dict[str, Any] | None:
    try:
        uid = _certificate_uid(request, issuing=False)
        with _index(resolve_db_path(request.app.state)) as c:
            instance = _instance_id(c)
            _register(c, uid, int(time.time()))
    except OwnershipDeny:
        return None
    return {
        # Android checks the config schema and use right before requesting a v2 certificate.
        "ownership_version": 1,
        "permissions": ["use"],
        "instance_id": instance,
        "tenant_uid": uid,
        "protocol_versions": [crypto.V2],
        "certificate_endpoint": CERTIFICATE_ENDPOINT,
    }


def _issue(state: Any, uid: str, phone_pub: bytes) -> dict[str, Any]:
    db_path = resolve_db_path(state)
    digest = crypto.sha256(uid.encode("utf-8"))
    path = db_path.with_name(db_path.name + ".roots") / (digest.hex() + ".key")
    pin = "tenant_root:" + uid
    with _index(db_path) as c:
        _instance_id(c)
        issued_at = int(getattr(state, "recorder_ownership_clock", time.time)())
        _register(c, uid, issued_at)
        if sys.platform != "win32":
            path.parent.mkdir(mode=0o700, exist_ok=True)
            # Tighten existing directories too, without following a symlink.
            fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                os.fchmod(fd, 0o700)
            finally:
                os.close(fd)
        # Only the public key goes in the index. Never silently rotate a lost or replaced root.
        row = c.execute("SELECT value FROM instance_meta WHERE key = ?", (pin,)).fetchone()
        if row is None and not path.exists():
            crypto.save_private_key_file(path, crypto.generate_ed25519_keypair()[0])
        private = crypto.load_private_key_file(path)
        public = crypto.b64url_encode(crypto.public_from_private(private))
        if row is None:
            c.execute("INSERT INTO instance_meta(key, value) VALUES (?, ?)", (pin, public))
        elif row["value"] != public:
            raise OwnershipDeny(503, "unavailable")
        cert = crypto.issue_certificate(private, uid, phone_pub, issued_at)
    return {
        "ok": True,
        "protocol_version": crypto.V2,
        "cert_version": crypto.CERT_VERSION,
        "tenant_id": uid,
        "tenant_id_hash": crypto.b64url_encode(digest),
        "tenant_root_pub": public,
        "phone_pub": crypto.b64url_encode(phone_pub),
        "issued_at": issued_at,
        "expires_at": issued_at + crypto.CERT_LIFETIME,
        "cert": crypto.b64url_encode(cert),
    }


@router.post(CERTIFICATE_ENDPOINT)
async def ownership_certificate(request: Request):
    """Issue a 100-year offline LR certificate for the authenticated tenant's phone."""
    try:
        uid = await anyio.to_thread.run_sync(lambda: _certificate_uid(request, issuing=True), limiter=threads.DB)
        try:
            body = await request.json()
        except ValueError:
            raise OwnershipDeny(400, "invalid_request") from None
        if not isinstance(body, dict) or body.keys() != {"phone_pub"}:
            raise OwnershipDeny(400, "invalid_request")
        if not isinstance(body["phone_pub"], str) or len(body["phone_pub"]) != 43:
            raise OwnershipDeny(400, "invalid_request")
        try:
            phone_pub = crypto.b64url_decode(body["phone_pub"], expected_len=32)
            crypto.validate_v2_public(phone_pub)
        except crypto.WireError:
            raise OwnershipDeny(400, "invalid_request") from None
        payload = await anyio.to_thread.run_sync(_issue, request.app.state, uid, phone_pub, limiter=threads.DB)
        return JSONResponse(payload, headers={"Cache-Control": "no-store"})
    except OwnershipDeny as exc:
        return auth.certificate_denied(exc.status_code, exc.reason)
    except (sqlite3.DatabaseError, OSError, ValueError):
        log.warning("recorder_ownership certificate storage unavailable")
        return auth.certificate_denied(503, "unavailable")
