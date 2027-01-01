"""Same-server recorder ownership adjudication, 300s exclusive leases, trusted local admin CLI, and §9 issuer.

Implements docs/PROTOCOLS.md §7 and §9 (server side) and docs/SECURITY.md:
- Auth-derived ``recorder_ownership`` block for GET /api/client-config (never overridable by tenant config)
- Persistent SQLite instance adjudication index + crash-safe two-phase projection intent log to per-tenant live.db
- Independent durable commit of expiry/uncertain/index_mismatch freeze markers before denying mutating requests
- Offline v2 certificate issuance and 10 v1 ownership endpoints with strict validation, idempotency, and Cache-Control: no-store
- Trusted local admin CLI (``alldayrec ownership ...``) for legacy/managed init, claim auth, transfer review, and resolve
"""
from __future__ import annotations

import argparse
from collections.abc import Callable
from contextlib import contextmanager
from dataclasses import dataclass
import hashlib
import json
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

OWNERSHIP_VERSION = 1
CERTIFICATE_ENDPOINT = "/api/recorder-ownership/certificate"
LEASE_TTL_S = 300
MAX_EPOCH = 0xFFFFFFFF

VALID_PERMISSIONS = ("use", "manage")
VALID_PERMISSIONS_SET = frozenset(VALID_PERMISSIONS)
VALID_FAMILIES = frozenset(("lr", "bean"))
VALID_SHARED_SCOPES = frozenset(("private", "tenant"))
VALID_MEDIA = frozenset(("cleared", "replaced"))
VALID_OUTCOMES = frozenset(("ok", "cancelled", "uncertain"))

# In-process re-entrant lock plus cross-process OS file lock (fcntl.flock / win32file.LockFileEx).
# Serializes HTTP server threads AND independent `alldayrec ownership` CLI processes across Phase 1 / Phase 2
# projection steps and reconciliation. Holds no per-tenant state.
_STORE_LOCK = threading.RLock()


class _CrossProcessLock:
    """Re-entrant in-process + cross-process exclusive lock backed by a lock file beside recorder_ownership.db."""

    def __init__(self) -> None:
        self._depth = 0
        self._path: Path | None = None
        self._fh: Any = None

    @contextmanager
    def acquire(self, lock_path: Path):
        resolved = lock_path.resolve()
        with _STORE_LOCK:
            if self._depth > 0 and self._path == resolved:
                self._depth += 1
                try:
                    yield
                finally:
                    self._depth -= 1
                return
            resolved.parent.mkdir(parents=True, exist_ok=True)
            fh = open(resolved, "a+b")
            try:
                filelock.acquire(fh, shared=False, blocking=True)
                prev_depth, prev_path, prev_fh = self._depth, self._path, self._fh
                self._depth, self._path, self._fh = 1, resolved, fh
                try:
                    yield
                finally:
                    self._depth, self._path, self._fh = prev_depth, prev_path, prev_fh
            finally:
                fh.close()


_PROCESS_LOCK = _CrossProcessLock()

router = APIRouter()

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
CREATE TABLE IF NOT EXISTS subject_mappings (
    tenant_uid TEXT NOT NULL,
    provider TEXT NOT NULL,
    external_subject TEXT NOT NULL,
    subject_id TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (tenant_uid, provider, external_subject),
    UNIQUE (tenant_uid, subject_id)
);
CREATE TABLE IF NOT EXISTS devices (
    device_ref TEXT PRIMARY KEY,
    family TEXT NOT NULL CHECK (family IN ('lr', 'bean')),
    device_name TEXT NOT NULL,
    hardware_id TEXT UNIQUE,
    board_key_b64 TEXT,
    identity_level TEXT NOT NULL CHECK (identity_level IN ('legacy', 'verified')),
    owner_tenant_uid TEXT,
    owner_subject_id TEXT,
    shared_scope TEXT NOT NULL DEFAULT 'private' CHECK (shared_scope IN ('private', 'tenant')),
    owner_epoch INTEGER NOT NULL DEFAULT 0 CHECK (owner_epoch >= 0),
    min_protocol INTEGER NOT NULL DEFAULT 0 CHECK (min_protocol IN (0, 1)),
    frozen_reason TEXT,
    uncertain_request_id TEXT,
    projection_rev INTEGER NOT NULL DEFAULT 0,
    updated_at INTEGER NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS devices_legacy_unique
    ON devices(family, device_name)
    WHERE identity_level = 'legacy';
CREATE INDEX IF NOT EXISTS devices_family_name ON devices(family, device_name);

CREATE TABLE IF NOT EXISTS projection_intents (
    device_ref TEXT PRIMARY KEY REFERENCES devices(device_ref) ON DELETE CASCADE,
    target_tenant_uid TEXT NOT NULL,
    target_tenant_db TEXT NOT NULL,
    projection_rev INTEGER NOT NULL,
    record_json TEXT NOT NULL,
    created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS claim_authorizations (
    device_ref TEXT PRIMARY KEY REFERENCES devices(device_ref) ON DELETE CASCADE,
    owner_epoch INTEGER NOT NULL,
    target_tenant_uid TEXT NOT NULL,
    target_subject_id TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    note TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS transfer_reviews (
    device_ref TEXT PRIMARY KEY REFERENCES devices(device_ref) ON DELETE CASCADE,
    owner_epoch INTEGER NOT NULL,
    owner_tenant_uid TEXT NOT NULL,
    owner_subject_id TEXT NOT NULL,
    media TEXT NOT NULL CHECK (media IN ('cleared', 'replaced')),
    verified_at INTEGER NOT NULL,
    valid INTEGER NOT NULL DEFAULT 1,
    note TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS leases (
    lease_id TEXT PRIMARY KEY,
    device_ref TEXT NOT NULL REFERENCES devices(device_ref) ON DELETE CASCADE,
    family TEXT NOT NULL,
    device_name TEXT NOT NULL,
    hardware_id TEXT,
    action TEXT NOT NULL CHECK (action IN ('claim', 'connect', 'repair', 'renew', 'board_clear', 'release')),
    request_id TEXT NOT NULL,
    tenant_uid TEXT NOT NULL,
    subject_id TEXT NOT NULL,
    credential_id TEXT,
    install_id TEXT NOT NULL,
    session_id TEXT NOT NULL,
    owner_epoch INTEGER NOT NULL,
    min_protocol INTEGER NOT NULL,
    previous_lease_id TEXT,
    media TEXT,
    server_time INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('permitted', 'committed', 'cancelled', 'uncertain', 'closed', 'expired', 'replaced')),
    grant_issued INTEGER NOT NULL DEFAULT 0,
    grant_b64 TEXT,
    grant_hash_b64 TEXT,
    hello_challenge_hash TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS leases_device_status ON leases(device_ref, status);
CREATE INDEX IF NOT EXISTS leases_request ON leases(tenant_uid, subject_id, install_id, request_id);

CREATE TABLE IF NOT EXISTS used_challenges (
    device_key_id_b64 TEXT NOT NULL,
    nonce_b64 TEXT NOT NULL,
    lease_id TEXT NOT NULL,
    request_id TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (device_key_id_b64, nonce_b64)
);

CREATE TABLE IF NOT EXISTS request_bindings (
    tenant_uid TEXT NOT NULL,
    subject_id TEXT NOT NULL,
    install_id TEXT NOT NULL,
    request_id TEXT NOT NULL,
    root_op TEXT NOT NULL,
    action TEXT NOT NULL,
    device_ref TEXT,
    lease_id TEXT,
    session_id TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (tenant_uid, subject_id, install_id, request_id)
);

CREATE TABLE IF NOT EXISTS idempotency (
    tenant_uid TEXT NOT NULL,
    subject_id TEXT NOT NULL,
    install_id TEXT NOT NULL,
    request_id TEXT NOT NULL,
    op TEXT NOT NULL,
    request_hash TEXT NOT NULL,
    status_code INTEGER NOT NULL,
    response_json TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (tenant_uid, subject_id, install_id, request_id, op)
);
"""

TENANT_TABLE_SQL = """
CREATE TABLE IF NOT EXISTS recorder_ownership_records (
    device_ref TEXT PRIMARY KEY,
    family TEXT NOT NULL,
    device_name TEXT NOT NULL,
    hardware_id TEXT,
    identity_level TEXT NOT NULL,
    owner_instance_id TEXT,
    owner_tenant_uid TEXT,
    owner_subject_id TEXT,
    shared_scope TEXT NOT NULL,
    owner_epoch INTEGER NOT NULL,
    min_protocol INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
"""


class OwnershipDeny(Exception):
    """Structured §7.2 denial mapped directly to HTTP status + reason."""

    def __init__(self, status_code: int, reason: str, request_id: str | None = None) -> None:
        super().__init__(reason)
        self.status_code = status_code
        self.reason = reason
        self.request_id = request_id


@dataclass(frozen=True)
class Principal:
    instance_id: str
    tenant_uid: str
    subject_id: str
    credential_id: str | None
    permissions: tuple[str, ...]
    tenant_obj: tenant.Tenant


def _strict_int(value: object) -> bool:
    return type(value) is int


def _strict_bool(value: object) -> bool:
    return type(value) is bool


def _canonical_hash(obj: Any) -> str:
    encoded = json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def _deny_response(status_code: int, reason: str, request_id: str | None = None) -> JSONResponse:
    return JSONResponse(
        {"decision": "deny", "reason": reason, "request_id": request_id},
        status_code=status_code,
        headers={"Cache-Control": "no-store"},
    )


def _ok_response(payload: dict[str, Any]) -> JSONResponse:
    return JSONResponse(payload, status_code=200, headers={"Cache-Control": "no-store"})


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


def resolve_issuer_key_path(app_state: Any = None, db_path: Path | None = None) -> Path:
    explicit = getattr(app_state, "recorder_ownership_issuer_key_path", None) if app_state is not None else None
    if explicit is not None:
        return Path(explicit)
    if env_path := os.environ.get("RECORDER_OWNERSHIP_ISSUER_KEY_PATH"):
        return Path(env_path)
    base = (db_path or resolve_db_path(app_state)).parent
    return base / "recorder_ownership_issuer.key"


def load_issuer_private_key(app_state: Any = None, db_path: Path | None = None) -> bytes | None:
    """Return 32-byte Ed25519 issuer private key if configured, else None. Never logs or exposes the key."""
    in_mem = getattr(app_state, "recorder_ownership_issuer_key", None) if app_state is not None else None
    if in_mem is not None:
        if isinstance(in_mem, str):
            raw = crypto.b64url_decode(in_mem.strip(), expected_len=32)
        else:
            raw = bytes(in_mem)
        crypto.validate_ed25519_private(raw)
        return raw
    if env_key := os.environ.get("RECORDER_OWNERSHIP_ISSUER_KEY"):
        raw = crypto.b64url_decode(env_key.strip(), expected_len=32)
        crypto.validate_ed25519_private(raw)
        return raw
    path = resolve_issuer_key_path(app_state, db_path)
    if path.is_file():
        return crypto.load_private_key_file(path)
    return None


def _now_unix(app_state: Any = None, clock: Callable[[], int | float] | None = None) -> int:
    fn = clock or (getattr(app_state, "recorder_ownership_clock", None) if app_state is not None else None)
    return int(fn() if callable(fn) else time.time())


def _normalize_permissions(raw: object) -> tuple[str, ...]:
    if not isinstance(raw, (list, tuple, set, frozenset)):
        raise OwnershipDeny(403, "forbidden")
    seen: set[str] = set()
    for item in raw:
        if not isinstance(item, str) or item not in VALID_PERMISSIONS_SET:
            raise OwnershipDeny(403, "forbidden")
        seen.add(item)
    return tuple(p for p in VALID_PERMISSIONS if p in seen)


def ensure_tenant_kv_id(t: tenant.Tenant, key: str, prefix: str) -> str:
    """Read or atomically mint a persistent, non-reusable ID inside this tenant's own live.db."""
    def _op() -> str:
        t.db.parent.mkdir(parents=True, exist_ok=True)
        with db.tx() as c:
            c.execute("CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT)")
            row = c.execute("SELECT value FROM kv WHERE key = ?", (key,)).fetchone()
            if row is not None:
                val = json.loads(row[0])
                if crypto.is_valid_id(val):
                    return val
            val = f"{prefix}_{secrets.token_hex(12)}"
            c.execute("INSERT OR REPLACE INTO kv(key, value) VALUES (?, ?)", (key, json.dumps(val)))
            return val

    if tenant.current.get(None) is t:
        return _op()
    return tenant.call(t, _op)


def tenant_uid_for(t: tenant.Tenant, store: OwnershipStore | None = None) -> str:
    """Return this tenant's persistent, non-reusable tenant_uid (minted inside its own store)."""
    if t.ownership_tenant_uid is not None:
        if not crypto.is_valid_id(t.ownership_tenant_uid):
            raise OwnershipDeny(403, "forbidden")
        uid = t.ownership_tenant_uid
    else:
        uid = ensure_tenant_kv_id(t, "recorder_ownership:tenant_uid", "ten")
    if store is not None:
        store.record_tenant_uid(uid, t.id)
    return uid


def _static_subject_id(t: tenant.Tenant) -> str:
    if t.ownership_subject_id is not None:
        if not crypto.is_valid_id(t.ownership_subject_id):
            raise OwnershipDeny(403, "forbidden")
        return t.ownership_subject_id
    if t.ownership_mode == "shared":
        return ensure_tenant_kv_id(t, "recorder_ownership:shared_subject_id", "shared")
    return ensure_tenant_kv_id(t, "recorder_ownership:subject_id", "sub")


def _extract_bearer_token(request: Request) -> str | None:
    hdr = request.headers.get("authorization", "")
    if len(hdr) > 7 and hdr[:7].lower() == "bearer ":
        return hdr[7:]
    return None


def resolve_principal(
    request: Request,
    store: OwnershipStore,
    *,
    require_bearer: bool,
) -> Principal | None:
    """Resolve authenticated principal + permissions on every request. Never trusts request body or tenant config.

    Always executed off the ASGI event loop (via ``anyio.to_thread.run_sync``) because it touches SQLite.
    """
    scope = request.scope
    if scope.get("mcp_link_id"):
        if require_bearer:
            raise OwnershipDeny(403, "forbidden")
        return None

    t = tenant.current.get(None)
    if t is None:
        if require_bearer:
            raise OwnershipDeny(401, "unauthenticated")
        return None

    instance_id = store.instance_id()
    auth_res: auth.AuthResult | None = scope.get("auth")

    if auth_res is not None:
        if auth_res.scopes is not None and auth.SCOPE_FULL not in auth_res.scopes:
            if require_bearer:
                raise OwnershipDeny(403, "forbidden")
            return None
        via = auth_res.extras.get("via")
        if require_bearer:
            if auth_res.token_kind in ("upload", "mcp"):
                raise OwnershipDeny(403, "forbidden")
            if auth_res.token_kind == "cookie" or via == "cookie" or _extract_bearer_token(request) is None:
                raise OwnershipDeny(401, "unauthenticated")

        raw_tuid = auth_res.extras.get("tenant_uid")
        if raw_tuid is not None:
            if not crypto.is_valid_id(raw_tuid):
                if require_bearer:
                    raise OwnershipDeny(403, "forbidden")
                return None
            tuid = raw_tuid
            store.record_tenant_uid(tuid, t.id)
        else:
            tuid = tenant_uid_for(t, store)

        raw_sub = auth_res.extras.get("ownership_subject_id")
        if raw_sub is None:
            raw_sub = auth_res.extras.get("subject_id")
        if raw_sub is not None:
            if not crypto.is_valid_id(raw_sub):
                if require_bearer:
                    raise OwnershipDeny(403, "forbidden")
                return None
            subject_id = raw_sub
        else:
            ext_sub = auth_res.subject
            if not isinstance(ext_sub, str) or not ext_sub.strip():
                if require_bearer:
                    raise OwnershipDeny(403, "forbidden")
                return None
            provider_name = auth_res.extras.get("provider")
            if isinstance(provider_name, str) and provider_name.strip():
                subject_id = store.resolve_external_subject(tuid, provider_name.strip(), ext_sub)
            elif crypto.is_valid_id(ext_sub):
                subject_id = ext_sub
            else:
                if require_bearer:
                    raise OwnershipDeny(403, "forbidden")
                return None

        cred_id = auth_res.extras.get("credential_id")
        if cred_id is not None and not crypto.is_valid_id(cred_id):
            if require_bearer:
                raise OwnershipDeny(403, "forbidden")
            return None

        if "ownership_permissions" in auth_res.extras:
            perms_raw = auth_res.extras["ownership_permissions"]
        elif "permissions" in auth_res.extras:
            perms_raw = auth_res.extras["permissions"]
        elif auth_res.extras.get("shared_tenant_subject") is True or t.ownership_mode == "shared":
            perms_raw = ("use",)
        else:
            perms_raw = ("use", "manage")
        try:
            perms = _normalize_permissions(perms_raw)
        except OwnershipDeny:
            if require_bearer:
                raise
            return None

        return Principal(
            instance_id=instance_id,
            tenant_uid=tuid,
            subject_id=subject_id,
            credential_id=cred_id,
            permissions=perms,
            tenant_obj=t,
        )

    # Static token or single-tenant loopback no-auth path.
    auth_via = scope.get("auth_via")
    if require_bearer:
        if t.token:
            if auth_via != "bearer" or _extract_bearer_token(request) is None:
                raise OwnershipDeny(401, "unauthenticated")
        else:
            if auth_via not in ("loopback", "bearer"):
                raise OwnershipDeny(401, "unauthenticated")

    if t.ownership_mode == "disabled":
        if require_bearer:
            raise OwnershipDeny(403, "forbidden")
        return None

    tuid = tenant_uid_for(t, store)
    try:
        subject_id = _static_subject_id(t)
    except OwnershipDeny:
        if require_bearer:
            raise
        return None

    if t.ownership_permissions is not None:
        try:
            perms = _normalize_permissions(t.ownership_permissions)
        except OwnershipDeny:
            if require_bearer:
                raise
            return None
    elif t.ownership_mode == "shared":
        # Shared tenant token used by multiple people must NEVER default to personal manage.
        perms = ("use",)
    else:
        perms = ("use", "manage")

    return Principal(
        instance_id=instance_id,
        tenant_uid=tuid,
        subject_id=subject_id,
        credential_id=None,
        permissions=perms,
        tenant_obj=t,
    )


def client_config_block(request: Request) -> dict[str, Any] | None:
    """Build the auth-layer ``recorder_ownership`` block for GET /api/client-config.

    Storage errors propagate so the endpoint returns 503 rather than silently omitting the block.
    """
    app_state = getattr(request.app, "state", None)
    db_path = resolve_db_path(app_state)
    store = OwnershipStore(db_path, app_state=app_state)
    principal = resolve_principal(request, store, require_bearer=False)
    if principal is None:
        return None
    block: dict[str, Any] = {
        "ownership_version": OWNERSHIP_VERSION,
        "instance_id": principal.instance_id,
        "tenant_uid": principal.tenant_uid,
        "subject_id": principal.subject_id,
        "credential_id": principal.credential_id,
        "permissions": list(principal.permissions),
        "protocol_versions": [crypto.V2],
        "certificate_endpoint": CERTIFICATE_ENDPOINT,
    }
    issuer_priv = load_issuer_private_key(app_state, db_path)
    if issuer_priv is not None:
        issuer_pub = crypto.public_from_private(issuer_priv)
        block["protocol_versions"] = [1, crypto.V2]
        block["issuer_key"] = crypto.b64url_encode(issuer_pub)
    return block


class OwnershipStore:
    """Persistent instance-level ownership adjudication store with crash-safe two-phase tenant projection."""

    def __init__(
        self,
        db_path: Path,
        *,
        app_state: Any = None,
        clock: Callable[[], int | float] | None = None,
    ) -> None:
        self.db_path = Path(db_path)
        self.app_state = app_state
        self._clock = clock

    def now(self) -> int:
        return _now_unix(self.app_state, self._clock)

    def _open_index_conn(self) -> sqlite3.Connection:
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        c = sqlite3.connect(self.db_path, timeout=30.0, isolation_level=None)
        c.row_factory = sqlite3.Row
        try:
            c.execute("PRAGMA journal_mode=WAL")
            c.execute("PRAGMA synchronous=NORMAL")
            c.execute("PRAGMA busy_timeout=30000")
            c.execute("PRAGMA foreign_keys=ON")
            c.executescript(INDEX_SCHEMA)
            cols = {row["name"] for row in c.execute("PRAGMA table_info(devices)").fetchall()}
            if "projection_rev" not in cols:
                c.execute("ALTER TABLE devices ADD COLUMN projection_rev INTEGER NOT NULL DEFAULT 0")
            return c
        except BaseException:
            c.close()
            raise

    def lock_path(self) -> Path:
        return self.db_path.with_name(self.db_path.name + ".lock")

    @contextmanager
    def _exclusive_lock(self):
        with _PROCESS_LOCK.acquire(self.lock_path()):
            yield

    @contextmanager
    def _connect(self, *, write: bool = False):
        """Open a single-DB SQLite connection to recorder_ownership.db under cross-process lock."""
        with self._exclusive_lock():
            c = self._open_index_conn()
            try:
                if write:
                    c.execute("BEGIN IMMEDIATE")
                try:
                    yield c
                    if write and c.in_transaction:
                        c.execute("COMMIT")
                except BaseException:
                    if write and c.in_transaction:
                        c.execute("ROLLBACK")
                    raise
            finally:
                c.close()

    # --- Crash-Safe Two-Phase Tenant Projection Helpers (P1-1) ---

    @staticmethod
    def _tenant_record_dict(instance_id: str, dev: sqlite3.Row) -> dict[str, Any]:
        owner_inst = instance_id if dev["owner_tenant_uid"] is not None else None
        return {
            "device_ref": dev["device_ref"],
            "family": dev["family"],
            "device_name": dev["device_name"],
            "hardware_id": dev["hardware_id"],
            "identity_level": dev["identity_level"],
            "owner_instance_id": owner_inst,
            "owner_tenant_uid": dev["owner_tenant_uid"],
            "owner_subject_id": dev["owner_subject_id"],
            "shared_scope": dev["shared_scope"],
            "owner_epoch": dev["owner_epoch"],
            "min_protocol": dev["min_protocol"],
            "updated_at": dev["updated_at"],
        }

    def _write_tenant_record_db(self, tenant_db_path: Path, rec: dict[str, Any]) -> None:
        """Phase 2: atomically write one tenant's recorder_ownership_records projection in its own single-DB tx."""
        tenant_db_path.parent.mkdir(parents=True, exist_ok=True)
        tc = sqlite3.connect(tenant_db_path, timeout=30.0, isolation_level=None)
        try:
            tc.execute("PRAGMA busy_timeout=30000")
            tc.execute(TENANT_TABLE_SQL)
            tc.execute("BEGIN IMMEDIATE")
            try:
                tc.execute(
                    "INSERT OR REPLACE INTO recorder_ownership_records "
                    "(device_ref, family, device_name, hardware_id, identity_level, "
                    " owner_instance_id, owner_tenant_uid, owner_subject_id, shared_scope, owner_epoch, min_protocol, updated_at) "
                    "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    (
                        rec["device_ref"],
                        rec["family"],
                        rec["device_name"],
                        rec["hardware_id"],
                        rec["identity_level"],
                        rec["owner_instance_id"],
                        rec["owner_tenant_uid"],
                        rec["owner_subject_id"],
                        rec["shared_scope"],
                        rec["owner_epoch"],
                        rec["min_protocol"],
                        rec["updated_at"],
                    ),
                )
                tc.execute("COMMIT")
            except BaseException:
                if tc.in_transaction:
                    tc.execute("ROLLBACK")
                raise
        finally:
            tc.close()

    def _read_tenant_record_db(self, tenant_db_path: Path, device_ref: str) -> dict[str, Any] | None:
        """Read the caller's own tenant recorder_ownership_records row without touching any other tenant DB."""
        if not tenant_db_path.is_file():
            return None
        tc = sqlite3.connect(tenant_db_path, timeout=30.0, isolation_level=None)
        tc.row_factory = sqlite3.Row
        try:
            tc.execute("PRAGMA busy_timeout=30000")
            has_table = tc.execute(
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name='recorder_ownership_records'"
            ).fetchone()
            if has_table is None:
                return None
            row = tc.execute(
                "SELECT * FROM recorder_ownership_records WHERE device_ref = ?",
                (device_ref,),
            ).fetchone()
            return dict(row) if row is not None else None
        finally:
            tc.close()

    def _stage_projection_intent_in_tx(
        self,
        c: sqlite3.Connection,
        instance_id: str,
        device_ref: str,
        target_tenant_uid: str,
        target_tenant_db: Path,
        now: int,
    ) -> tuple[int, dict[str, Any]]:
        """Phase 1 (inside authoritative index BEGIN IMMEDIATE): bump projection_rev and persist pending intent."""
        c.execute(
            "UPDATE devices SET projection_rev = projection_rev + 1, updated_at = ? WHERE device_ref = ?",
            (now, device_ref),
        )
        dev = c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone()
        rev = int(dev["projection_rev"])
        rec = self._tenant_record_dict(instance_id, dev)
        c.execute(
            "INSERT OR REPLACE INTO projection_intents "
            "(device_ref, target_tenant_uid, target_tenant_db, projection_rev, record_json, created_at) "
            "VALUES (?, ?, ?, ?, ?, ?)",
            (
                device_ref,
                target_tenant_uid,
                str(target_tenant_db),
                rev,
                json.dumps(rec, sort_keys=True, separators=(",", ":"), ensure_ascii=False),
                now,
            ),
        )
        return rev, rec

    def _complete_projection_intent(self, device_ref: str, projection_rev: int) -> None:
        with self._connect(write=True) as c:
            c.execute(
                "DELETE FROM projection_intents WHERE device_ref = ? AND projection_rev = ?",
                (device_ref, projection_rev),
            )

    def _finish_projection(self, device_ref: str, target_tenant_db: Path, projection_rev: int, rec: dict[str, Any]) -> None:
        """Execute Phase 2 sync to tenant DB and clear the pending intent in the index."""
        self._write_tenant_record_db(target_tenant_db, rec)
        self._complete_projection_intent(device_ref, projection_rev)

    def _reconcile_pending_projection_in_lock(
        self,
        device_ref: str,
        *,
        caller_tenant_uid: str | None,
        caller_tenant_db: Path | None,
        is_admin: bool = False,
    ) -> bool:
        """Pre-read/write reconciliation gate (must be called under _STORE_LOCK).

        Returns True if no intent is pending or the intent was successfully reconciled.
        Returns False if a pending intent belongs to another tenant (never opens another tenant's DB).
        Raises sqlite3.Error / OSError if replaying the projection to the target tenant DB fails.
        """
        with self._connect(write=False) as c:
            intent = c.execute(
                "SELECT * FROM projection_intents WHERE device_ref = ?",
                (device_ref,),
            ).fetchone()
        if intent is None:
            return True
        if not is_admin and caller_tenant_uid != intent["target_tenant_uid"]:
            return False
        target_db = caller_tenant_db if (not is_admin and caller_tenant_db is not None) else Path(intent["target_tenant_db"])
        rec = json.loads(intent["record_json"])
        self._write_tenant_record_db(target_db, rec)
        self._complete_projection_intent(device_ref, int(intent["projection_rev"]))
        return True

    def _verify_tenant_record(self, instance_id: str, dev: sqlite3.Row, tenant_db_path: Path) -> bool:
        trow = self._read_tenant_record_db(tenant_db_path, dev["device_ref"])
        if trow is None:
            return False
        expected = self._tenant_record_dict(instance_id, dev)
        return all(trow.get(k) == expected[k] for k in (
            "family", "device_name", "hardware_id", "identity_level",
            "owner_instance_id", "owner_tenant_uid", "owner_subject_id",
            "shared_scope", "owner_epoch", "min_protocol",
        ))

    # --- Durable Maintenance Step (P1-2 & P1-3) ---

    def _sweep_device_leases_in_tx(self, c: sqlite3.Connection, device_ref: str, now: int) -> tuple[sqlite3.Row, bool]:
        dev = c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone()
        if dev is None:
            raise OwnershipDeny(409, "unknown_device")
        rows = c.execute(
            "SELECT * FROM leases WHERE device_ref = ? AND ("
            "  status = 'permitted' OR (status = 'committed' AND action IN ('connect', 'repair', 'renew'))"
            ") AND expires_at <= ?",
            (device_ref, now),
        ).fetchall()
        changed = False
        for lease in rows:
            changed = True
            if lease["status"] == "committed":
                c.execute(
                    "UPDATE leases SET status = 'expired', updated_at = ? WHERE lease_id = ?",
                    (now, lease["lease_id"]),
                )
            else:
                # §7.3 #3: granted managed claim/release or potentially-executed board_clear freezes as uncertain on expiry.
                risky = (
                    (lease["action"] in ("claim", "release") and dev["identity_level"] == "verified" and lease["grant_issued"] == 1)
                    or (lease["action"] == "board_clear" and (dev["identity_level"] == "legacy" or lease["grant_issued"] == 1))
                )
                if risky:
                    c.execute(
                        "UPDATE leases SET status = 'uncertain', updated_at = ? WHERE lease_id = ?",
                        (now, lease["lease_id"]),
                    )
                    c.execute(
                        "UPDATE devices SET frozen_reason = 'uncertain', uncertain_request_id = ?, updated_at = ? "
                        "WHERE device_ref = ?",
                        (lease["request_id"], now, device_ref),
                    )
                else:
                    c.execute(
                        "UPDATE leases SET status = 'expired', updated_at = ? WHERE lease_id = ?",
                        (now, lease["lease_id"]),
                    )
        return c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone(), changed

    def _assert_no_pending_intent_in_tx(
        self,
        c: sqlite3.Connection,
        device_ref: str,
        request_id: str | None = None,
    ) -> None:
        """Same-transaction guard: refuse to proceed if any un-synced projection intent exists for device_ref."""
        if c.execute("SELECT 1 FROM projection_intents WHERE device_ref = ?", (device_ref,)).fetchone() is not None:
            raise OwnershipDeny(503, "unavailable", request_id)

    def _prepare_device_in_lock(
        self,
        device_ref: str,
        *,
        principal: Principal | None,
        is_admin: bool = False,
    ) -> tuple[sqlite3.Row | None, bool]:
        """Reconcile pending projections and durably commit any expiry/uncertain/index_mismatch markers.

        Runs entirely under ``_exclusive_lock`` (in-process + cross-process OS file lock) and verifies
        ``projection_intents`` is empty inside the SAME ``BEGIN IMMEDIATE`` transaction where it reads
        ``self.now()`` and the device row. Because this commits before the business transaction begins,
        subsequent ``OwnershipDeny`` exceptions NEVER roll back ``uncertain`` or ``index_mismatch`` freezes.
        """
        reconciled = self._reconcile_pending_projection_in_lock(
            device_ref,
            caller_tenant_uid=principal.tenant_uid if principal is not None else None,
            caller_tenant_db=principal.tenant_obj.db if principal is not None else None,
            is_admin=is_admin,
        )
        if not reconciled:
            with self._connect(write=False) as c:
                return c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone(), False

        # Durable maintenance transaction: check intent empty + read clock AFTER BEGIN IMMEDIATE (P1-1, P1-2, P1-3).
        with self._connect(write=True) as c:
            if c.execute("SELECT 1 FROM projection_intents WHERE device_ref = ?", (device_ref,)).fetchone() is not None:
                return c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone(), False
            dev = c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone()
            if dev is None:
                return None, True
            now = self.now()
            inst_id = self._instance_id_in_tx(c)
            dev, _ = self._sweep_device_leases_in_tx(c, device_ref, now)
            if (
                principal is not None
                and dev["owner_tenant_uid"] == principal.tenant_uid
                and dev["frozen_reason"] is None
                and not self._verify_tenant_record(inst_id, dev, principal.tenant_obj.db)
            ):
                c.execute(
                    "UPDATE devices SET frozen_reason = 'index_mismatch', updated_at = ? WHERE device_ref = ?",
                    (now, device_ref),
                )
                dev = c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone()
            return dev, True

    def instance_id(self) -> str:
        env_id = os.environ.get("RECORDER_OWNERSHIP_INSTANCE_ID")
        if env_id is not None and not crypto.is_valid_id(env_id):
            raise ValueError("invalid RECORDER_OWNERSHIP_INSTANCE_ID")
        with self._connect(write=True) as c:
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

    def record_tenant_uid(self, tenant_uid: str, tenant_id: str) -> None:
        with self._connect(write=True) as c:
            now = self.now()
            c.execute(
                "INSERT OR IGNORE INTO tenant_registry(tenant_uid, tenant_id, created_at) VALUES (?, ?, ?)",
                (tenant_uid, tenant_id, now),
            )

    def issue_phone_certificate(self, principal: Principal, phone_pub: bytes) -> dict[str, Any]:
        """Create at most one tenant root under the same OS lock as the ownership index."""
        uid = principal.tenant_uid
        digest = crypto.sha256(uid.encode("utf-8"))
        path = self.db_path.with_name(self.db_path.name + ".roots") / (digest.hex() + ".key")
        pin = "tenant_root:" + uid
        with self._connect(write=True) as c:
            registered = c.execute(
                "SELECT tenant_id FROM tenant_registry WHERE tenant_uid = ?", (uid,)
            ).fetchone()
            if registered is None or registered["tenant_id"] != principal.tenant_obj.id:
                raise OwnershipDeny(403, "forbidden")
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
            issued_at = self.now()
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

    def resolve_external_subject(self, tenant_uid: str, provider: str, external_subject: str) -> str:
        with self._connect(write=True) as c:
            row = c.execute(
                "SELECT subject_id FROM subject_mappings WHERE tenant_uid = ? AND provider = ? AND external_subject = ?",
                (tenant_uid, provider, external_subject),
            ).fetchone()
            if row is not None:
                return row["subject_id"]
            now = self.now()
            sub_id = f"sub_{secrets.token_hex(12)}"
            c.execute(
                "INSERT INTO subject_mappings(tenant_uid, provider, external_subject, subject_id, created_at) "
                "VALUES (?, ?, ?, ?, ?)",
                (tenant_uid, provider, external_subject, sub_id, now),
            )
            return sub_id

    # --- Internal Helpers (called inside an open transaction) ---

    def _instance_id_in_tx(self, c: sqlite3.Connection) -> str:
        row = c.execute("SELECT value FROM instance_meta WHERE key = 'instance_id'").fetchone()
        if row is not None:
            return row["value"]
        env_id = os.environ.get("RECORDER_OWNERSHIP_INSTANCE_ID")
        value = env_id if (env_id and crypto.is_valid_id(env_id)) else f"inst_{secrets.token_hex(12)}"
        c.execute("INSERT INTO instance_meta(key, value) VALUES ('instance_id', ?)", (value,))
        return value

    def _active_leases_in_tx(self, c: sqlite3.Connection, device_ref: str) -> list[sqlite3.Row]:
        return c.execute(
            "SELECT * FROM leases WHERE device_ref = ? AND ("
            "  status = 'permitted' OR (status = 'committed' AND action IN ('connect', 'repair', 'renew'))"
            ")",
            (device_ref,),
        ).fetchall()

    def _render_view(
        self,
        dev: sqlite3.Row | None,
        principal: Principal,
        *,
        force_unknown: bool = False,
    ) -> tuple[str, dict[str, Any] | None]:
        if dev is None or force_unknown or dev["frozen_reason"] is not None:
            return "unknown", None
        base = {
            "family": dev["family"],
            "device_ref": dev["device_ref"],
            "device_name": dev["device_name"],
            "hardware_id": dev["hardware_id"],
            "identity_level": dev["identity_level"],
            "shared_scope": dev["shared_scope"],
            "owner_epoch": dev["owner_epoch"],
            "min_protocol": dev["min_protocol"],
        }
        if dev["owner_tenant_uid"] is None:
            return "unowned", {**base, "owner_subject": None}
        if dev["owner_tenant_uid"] == principal.tenant_uid and dev["owner_subject_id"] == principal.subject_id:
            return "owned_by_me", {
                **base,
                "owner_subject": {
                    "instance_id": principal.instance_id,
                    "tenant_uid": dev["owner_tenant_uid"],
                    "subject_id": dev["owner_subject_id"],
                },
            }
        if (
            dev["owner_tenant_uid"] == principal.tenant_uid
            and dev["shared_scope"] == "tenant"
            and "use" in principal.permissions
        ):
            # §7.2: shared_with_me MUST omit owner_subject.
            return "shared_with_me", base
        # §7.2: owned_by_other returns record: null and zero other-tenant information.
        return "owned_by_other", None

    def _lookup_target_for_write(
        self,
        c: sqlite3.Connection,
        *,
        family: str,
        device_name: str,
        device_ref: str,
        hardware_id: str | None,
        request_id: str,
    ) -> sqlite3.Row:
        dev = c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone()
        if dev is None:
            raise OwnershipDeny(409, "unknown_device", request_id)
        if dev["family"] != family or dev["device_name"] != device_name or dev["hardware_id"] != hardware_id:
            raise OwnershipDeny(409, "unknown_device", request_id)
        return dev

    def _check_idempotency_root(
        self,
        c: sqlite3.Connection,
        principal: Principal,
        install_id: str,
        request_id: str,
        op: str,
        req_hash: str,
    ) -> dict[str, Any] | None:
        binding = c.execute(
            "SELECT * FROM request_bindings WHERE tenant_uid = ? AND subject_id = ? AND install_id = ? AND request_id = ?",
            (principal.tenant_uid, principal.subject_id, install_id, request_id),
        ).fetchone()
        if binding is None:
            return None
        if binding["root_op"] != op:
            raise OwnershipDeny(409, "request_conflict", request_id)
        idem = c.execute(
            "SELECT * FROM idempotency WHERE tenant_uid = ? AND subject_id = ? AND install_id = ? AND request_id = ? AND op = ?",
            (principal.tenant_uid, principal.subject_id, install_id, request_id, op),
        ).fetchone()
        if idem is None or idem["request_hash"] != req_hash:
            raise OwnershipDeny(409, "request_conflict", request_id)
        return json.loads(idem["response_json"])

    def _check_idempotency_followup(
        self,
        c: sqlite3.Connection,
        principal: Principal,
        install_id: str,
        request_id: str,
        op: str,
        req_hash: str,
    ) -> tuple[sqlite3.Row, dict[str, Any] | None]:
        binding = c.execute(
            "SELECT * FROM request_bindings WHERE tenant_uid = ? AND subject_id = ? AND install_id = ? AND request_id = ?",
            (principal.tenant_uid, principal.subject_id, install_id, request_id),
        ).fetchone()
        if binding is None or binding["lease_id"] is None:
            raise OwnershipDeny(404, "request_not_found", request_id)
        idem = c.execute(
            "SELECT * FROM idempotency WHERE tenant_uid = ? AND subject_id = ? AND install_id = ? AND request_id = ? AND op = ?",
            (principal.tenant_uid, principal.subject_id, install_id, request_id, op),
        ).fetchone()
        if idem is not None:
            if idem["request_hash"] != req_hash:
                raise OwnershipDeny(409, "request_conflict", request_id)
            return binding, json.loads(idem["response_json"])
        return binding, None

    def _save_idempotency(
        self,
        c: sqlite3.Connection,
        principal: Principal,
        install_id: str,
        request_id: str,
        op: str,
        req_hash: str,
        response_payload: dict[str, Any],
        now: int,
    ) -> None:
        c.execute(
            "INSERT INTO idempotency (tenant_uid, subject_id, install_id, request_id, op, request_hash, status_code, response_json, created_at) "
            "VALUES (?, ?, ?, ?, ?, ?, 200, ?, ?)",
            (
                principal.tenant_uid,
                principal.subject_id,
                install_id,
                request_id,
                op,
                req_hash,
                json.dumps(response_payload, separators=(",", ":"), ensure_ascii=False),
                now,
            ),
        )

    def _require_issuer_if_managed(self, dev: sqlite3.Row, request_id: str) -> bytes | None:
        issuer_priv = load_issuer_private_key(self.app_state, self.db_path)
        if dev["identity_level"] == "verified" or dev["min_protocol"] >= 1:
            if issuer_priv is None:
                raise OwnershipDeny(503, "unavailable", request_id)
        return issuer_priv

    def _invalidate_transfer_review_in_tx(self, c: sqlite3.Connection, device_ref: str) -> None:
        # §8.3: Any new usage lease invalidates a pending transfer review.
        c.execute("UPDATE transfer_reviews SET valid = 0 WHERE device_ref = ?", (device_ref,))

    def _find_device_for_query(
        self,
        c: sqlite3.Connection,
        *,
        family: str,
        device_name: str,
        device_ref: str | None,
        hardware_id: str | None,
    ) -> sqlite3.Row | None:
        if device_ref is not None:
            cand = c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone()
            if cand is not None:
                hw_ok = (
                    (hardware_id is None and cand["identity_level"] in ("legacy", "verified"))
                    or cand["hardware_id"] == hardware_id
                )
                if cand["family"] == family and cand["device_name"] == device_name and hw_ok:
                    return cand
            return None
        if hardware_id is not None:
            cand = c.execute("SELECT * FROM devices WHERE hardware_id = ?", (hardware_id,)).fetchone()
            if cand is not None and cand["family"] == family and cand["device_name"] == device_name:
                return cand
            return None
        cands = c.execute(
            "SELECT * FROM devices WHERE family = ? AND device_name = ?",
            (family, device_name),
        ).fetchall()
        return cands[0] if len(cands) == 1 else None

    # --- Public Operations (10 HTTP endpoints) ---

    def op_query(
        self,
        principal: Principal,
        *,
        request_id: str,
        family: str,
        device_name: str,
        device_ref: str | None,
        hardware_id: str | None,
    ) -> dict[str, Any]:
        with self._exclusive_lock():
            with self._connect(write=True) as c:
                cand = self._find_device_for_query(
                    c, family=family, device_name=device_name, device_ref=device_ref, hardware_id=hardware_id,
                )
                if cand is None:
                    return {
                        "ownership_version": OWNERSHIP_VERSION,
                        "request_id": request_id,
                        "action": "query",
                        "decision": "ok",
                        "reason": None,
                        "state": "unknown",
                        "record": None,
                    }
                cand_ref = cand["device_ref"]
                intent = c.execute(
                    "SELECT * FROM projection_intents WHERE device_ref = ?",
                    (cand_ref,),
                ).fetchone()
                if intent is None:
                    # Consistent single BEGIN IMMEDIATE snapshot: verified no pending intent + read clock inside tx.
                    now = self.now()
                    inst_id = self._instance_id_in_tx(c)
                    dev, _ = self._sweep_device_leases_in_tx(c, cand_ref, now)
                    if (
                        dev["owner_tenant_uid"] == principal.tenant_uid
                        and dev["frozen_reason"] is None
                        and not self._verify_tenant_record(inst_id, dev, principal.tenant_obj.db)
                    ):
                        c.execute(
                            "UPDATE devices SET frozen_reason = 'index_mismatch', updated_at = ? WHERE device_ref = ?",
                            (now, cand_ref),
                        )
                        dev = c.execute("SELECT * FROM devices WHERE device_ref = ?", (cand_ref,)).fetchone()
                    state, record = self._render_view(dev, principal)
                    return {
                        "ownership_version": OWNERSHIP_VERSION,
                        "request_id": request_id,
                        "action": "query",
                        "decision": "ok",
                        "reason": None,
                        "state": state,
                        "record": record,
                    }

            # Pending projection intent found: reconcile under the SAME cross-process lock, then re-read in BEGIN IMMEDIATE.
            dev, reconciled = self._prepare_device_in_lock(cand_ref, principal=principal)
            state, record = self._render_view(dev, principal, force_unknown=not reconciled)
            return {
                "ownership_version": OWNERSHIP_VERSION,
                "request_id": request_id,
                "action": "query",
                "decision": "ok",
                "reason": None,
                "state": state,
                "record": record,
            }

    def op_claim(
        self,
        principal: Principal,
        *,
        install_id: str,
        session_id: str,
        request_id: str,
        family: str,
        device_name: str,
        device_ref: str,
        hardware_id: str | None,
        owner_epoch: int,
        confirmed: bool,
        req_hash: str,
    ) -> dict[str, Any]:
        with self._exclusive_lock():
            _dev, reconciled = self._prepare_device_in_lock(device_ref, principal=principal)
            if not reconciled:
                raise OwnershipDeny(503, "unavailable", request_id)
            with self._connect(write=True) as c:
                self._assert_no_pending_intent_in_tx(c, device_ref, request_id)
                now = self.now()
                cached = self._check_idempotency_root(c, principal, install_id, request_id, "claim", req_hash)
                if cached is not None:
                    return cached
                if "manage" not in principal.permissions:
                    raise OwnershipDeny(403, "forbidden", request_id)
                dev = self._lookup_target_for_write(
                    c,
                    family=family,
                    device_name=device_name,
                    device_ref=device_ref,
                    hardware_id=hardware_id,
                    request_id=request_id,
                )
                if dev["frozen_reason"] is not None:
                    raise OwnershipDeny(409, "verify_required", request_id)
                if dev["owner_tenant_uid"] is not None:
                    raise OwnershipDeny(409, "owner_conflict", request_id)
                if dev["owner_epoch"] != owner_epoch:
                    raise OwnershipDeny(409, "stale_epoch", request_id)
                if dev["owner_epoch"] >= MAX_EPOCH:
                    raise OwnershipDeny(409, "verify_required", request_id)
                if self._active_leases_in_tx(c, dev["device_ref"]):
                    raise OwnershipDeny(409, "busy", request_id)
                authz = c.execute(
                    "SELECT * FROM claim_authorizations WHERE device_ref = ?",
                    (dev["device_ref"],),
                ).fetchone()
                if (
                    authz is None
                    or authz["owner_epoch"] != dev["owner_epoch"]
                    or authz["target_tenant_uid"] != principal.tenant_uid
                    or authz["target_subject_id"] != principal.subject_id
                ):
                    raise OwnershipDeny(403, "forbidden", request_id)
                self._require_issuer_if_managed(dev, request_id)

                lease_id = crypto.random_id16()
                expires_at = now + LEASE_TTL_S
                c.execute(
                    "INSERT INTO leases (lease_id, device_ref, family, device_name, hardware_id, action, request_id, "
                    " tenant_uid, subject_id, credential_id, install_id, session_id, owner_epoch, min_protocol, "
                    " previous_lease_id, media, server_time, expires_at, status, created_at, updated_at) "
                    "VALUES (?, ?, ?, ?, ?, 'claim', ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, ?, ?, 'permitted', ?, ?)",
                    (
                        lease_id,
                        dev["device_ref"],
                        dev["family"],
                        dev["device_name"],
                        dev["hardware_id"],
                        request_id,
                        principal.tenant_uid,
                        principal.subject_id,
                        principal.credential_id,
                        install_id,
                        session_id,
                        dev["owner_epoch"],
                        dev["min_protocol"],
                        now,
                        expires_at,
                        now,
                        now,
                    ),
                )
                c.execute(
                    "INSERT INTO request_bindings (tenant_uid, subject_id, install_id, request_id, root_op, action, "
                    " device_ref, lease_id, session_id, created_at) VALUES (?, ?, ?, ?, 'claim', 'claim', ?, ?, ?, ?)",
                    (principal.tenant_uid, principal.subject_id, install_id, request_id, dev["device_ref"], lease_id, session_id, now),
                )
                resp = {
                    "ownership_version": OWNERSHIP_VERSION,
                    "request_id": request_id,
                    "action": "claim",
                    "decision": "permitted",
                    "reason": None,
                    "family": dev["family"],
                    "device_name": dev["device_name"],
                    "device_ref": dev["device_ref"],
                    "hardware_id": dev["hardware_id"],
                    "owner_epoch": dev["owner_epoch"],
                    "min_protocol": dev["min_protocol"],
                    "lease_id": lease_id,
                    "server_time": now,
                    "expires_at": expires_at,
                }
                self._save_idempotency(c, principal, install_id, request_id, "claim", req_hash, resp, now)
                return resp

    def op_share(
        self,
        principal: Principal,
        *,
        install_id: str,
        session_id: str,
        request_id: str,
        family: str,
        device_name: str,
        device_ref: str,
        hardware_id: str | None,
        owner_epoch: int,
        shared_scope: str,
        req_hash: str,
    ) -> dict[str, Any]:
        with self._exclusive_lock():
            _dev, reconciled = self._prepare_device_in_lock(device_ref, principal=principal)
            if not reconciled:
                raise OwnershipDeny(503, "unavailable", request_id)
            projection_to_sync: tuple[int, dict[str, Any]] | None = None
            with self._connect(write=True) as c:
                self._assert_no_pending_intent_in_tx(c, device_ref, request_id)
                now = self.now()
                inst_id = self._instance_id_in_tx(c)
                cached = self._check_idempotency_root(c, principal, install_id, request_id, "share", req_hash)
                if cached is not None:
                    return cached
                dev = self._lookup_target_for_write(
                    c,
                    family=family,
                    device_name=device_name,
                    device_ref=device_ref,
                    hardware_id=hardware_id,
                    request_id=request_id,
                )
                if dev["frozen_reason"] is not None:
                    raise OwnershipDeny(409, "verify_required", request_id)
                if dev["owner_tenant_uid"] is None:
                    raise OwnershipDeny(409, "owner_conflict", request_id)
                is_owner = dev["owner_tenant_uid"] == principal.tenant_uid and dev["owner_subject_id"] == principal.subject_id
                if not is_owner:
                    if dev["owner_tenant_uid"] == principal.tenant_uid and dev["shared_scope"] == "tenant":
                        raise OwnershipDeny(403, "forbidden", request_id)
                    raise OwnershipDeny(409, "owner_conflict", request_id)
                if "manage" not in principal.permissions:
                    raise OwnershipDeny(403, "forbidden", request_id)
                if dev["owner_epoch"] != owner_epoch:
                    raise OwnershipDeny(409, "stale_epoch", request_id)
                if self._active_leases_in_tx(c, dev["device_ref"]):
                    raise OwnershipDeny(409, "busy", request_id)

                c.execute(
                    "UPDATE devices SET shared_scope = ?, updated_at = ? WHERE device_ref = ?",
                    (shared_scope, now, dev["device_ref"]),
                )
                projection_to_sync = self._stage_projection_intent_in_tx(
                    c, inst_id, dev["device_ref"], principal.tenant_uid, principal.tenant_obj.db, now,
                )
                updated = c.execute("SELECT * FROM devices WHERE device_ref = ?", (dev["device_ref"],)).fetchone()
                c.execute(
                    "INSERT INTO request_bindings (tenant_uid, subject_id, install_id, request_id, root_op, action, "
                    " device_ref, lease_id, session_id, created_at) VALUES (?, ?, ?, ?, 'share', 'share', ?, NULL, ?, ?)",
                    (principal.tenant_uid, principal.subject_id, install_id, request_id, dev["device_ref"], session_id, now),
                )
                state, record = self._render_view(updated, principal)
                resp = {
                    "ownership_version": OWNERSHIP_VERSION,
                    "request_id": request_id,
                    "action": "share",
                    "decision": "ok",
                    "reason": None,
                    "state": state,
                    "record": record,
                }
                self._save_idempotency(c, principal, install_id, request_id, "share", req_hash, resp, now)

            assert projection_to_sync is not None
            self._finish_projection(device_ref, principal.tenant_obj.db, projection_to_sync[0], projection_to_sync[1])
            return resp

    def op_lease(
        self,
        principal: Principal,
        *,
        install_id: str,
        session_id: str,
        request_id: str,
        family: str,
        device_name: str,
        device_ref: str,
        hardware_id: str | None,
        owner_epoch: int,
        action: str,
        confirmed: bool | None,
        previous_lease_id: str | None,
        req_hash: str,
    ) -> dict[str, Any]:
        with self._exclusive_lock():
            _dev, reconciled = self._prepare_device_in_lock(device_ref, principal=principal)
            if not reconciled:
                raise OwnershipDeny(503, "unavailable", request_id)
            with self._connect(write=True) as c:
                self._assert_no_pending_intent_in_tx(c, device_ref, request_id)
                now = self.now()
                cached = self._check_idempotency_root(c, principal, install_id, request_id, "lease", req_hash)
                if cached is not None:
                    return cached
                dev = self._lookup_target_for_write(
                    c,
                    family=family,
                    device_name=device_name,
                    device_ref=device_ref,
                    hardware_id=hardware_id,
                    request_id=request_id,
                )
                if dev["frozen_reason"] is not None:
                    raise OwnershipDeny(409, "verify_required", request_id)
                if dev["owner_tenant_uid"] is None:
                    raise OwnershipDeny(409, "owner_conflict", request_id)

                is_owner = dev["owner_tenant_uid"] == principal.tenant_uid and dev["owner_subject_id"] == principal.subject_id
                is_shared = (
                    not is_owner
                    and dev["owner_tenant_uid"] == principal.tenant_uid
                    and dev["shared_scope"] == "tenant"
                )

                if action in ("connect", "repair"):
                    if not is_owner and not is_shared:
                        raise OwnershipDeny(409, "owner_conflict", request_id)
                    if "use" not in principal.permissions:
                        raise OwnershipDeny(403, "forbidden", request_id)
                    if dev["owner_epoch"] != owner_epoch:
                        raise OwnershipDeny(409, "stale_epoch", request_id)
                    if self._active_leases_in_tx(c, dev["device_ref"]):
                        raise OwnershipDeny(409, "busy", request_id)
                    self._require_issuer_if_managed(dev, request_id)
                    self._invalidate_transfer_review_in_tx(c, dev["device_ref"])
                elif action == "board_clear":
                    if family != "lr":
                        raise OwnershipDeny(400, "invalid_request", request_id)
                    if not is_owner:
                        if is_shared:
                            raise OwnershipDeny(403, "forbidden", request_id)
                        raise OwnershipDeny(409, "owner_conflict", request_id)
                    if "manage" not in principal.permissions:
                        raise OwnershipDeny(403, "forbidden", request_id)
                    if dev["owner_epoch"] != owner_epoch:
                        raise OwnershipDeny(409, "stale_epoch", request_id)
                    prev = c.execute("SELECT * FROM leases WHERE lease_id = ?", (previous_lease_id,)).fetchone()
                    if prev is None or prev["device_ref"] != dev["device_ref"]:
                        raise OwnershipDeny(409, "busy", request_id)
                    if (
                        prev["tenant_uid"] != principal.tenant_uid
                        or prev["subject_id"] != principal.subject_id
                        or prev["credential_id"] != principal.credential_id
                        or prev["install_id"] != install_id
                        or prev["session_id"] != session_id
                    ):
                        raise OwnershipDeny(403, "forbidden", request_id)
                    if prev["action"] not in crypto.USAGE_ACTIONS:
                        raise OwnershipDeny(400, "invalid_request", request_id)
                    if prev["status"] == "expired" or now >= prev["expires_at"]:
                        raise OwnershipDeny(410, "lease_expired", request_id)
                    if prev["status"] != "committed" or prev["owner_epoch"] != dev["owner_epoch"]:
                        raise OwnershipDeny(409, "busy", request_id)
                    active = self._active_leases_in_tx(c, dev["device_ref"])
                    if any(a["lease_id"] != prev["lease_id"] for a in active):
                        raise OwnershipDeny(409, "busy", request_id)
                    self._require_issuer_if_managed(dev, request_id)
                else:
                    raise OwnershipDeny(400, "invalid_request", request_id)

                lease_id = crypto.random_id16()
                expires_at = now + LEASE_TTL_S
                c.execute(
                    "INSERT INTO leases (lease_id, device_ref, family, device_name, hardware_id, action, request_id, "
                    " tenant_uid, subject_id, credential_id, install_id, session_id, owner_epoch, min_protocol, "
                    " previous_lease_id, media, server_time, expires_at, status, created_at, updated_at) "
                    "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, 'permitted', ?, ?)",
                    (
                        lease_id,
                        dev["device_ref"],
                        dev["family"],
                        dev["device_name"],
                        dev["hardware_id"],
                        action,
                        request_id,
                        principal.tenant_uid,
                        principal.subject_id,
                        principal.credential_id,
                        install_id,
                        session_id,
                        dev["owner_epoch"],
                        dev["min_protocol"],
                        previous_lease_id if action == "board_clear" else None,
                        now,
                        expires_at,
                        now,
                        now,
                    ),
                )
                c.execute(
                    "INSERT INTO request_bindings (tenant_uid, subject_id, install_id, request_id, root_op, action, "
                    " device_ref, lease_id, session_id, created_at) VALUES (?, ?, ?, ?, 'lease', ?, ?, ?, ?, ?)",
                    (principal.tenant_uid, principal.subject_id, install_id, request_id, action, dev["device_ref"], lease_id, session_id, now),
                )
                resp = {
                    "ownership_version": OWNERSHIP_VERSION,
                    "request_id": request_id,
                    "action": action,
                    "decision": "permitted",
                    "reason": None,
                    "family": dev["family"],
                    "device_name": dev["device_name"],
                    "device_ref": dev["device_ref"],
                    "hardware_id": dev["hardware_id"],
                    "owner_epoch": dev["owner_epoch"],
                    "min_protocol": dev["min_protocol"],
                    "lease_id": lease_id,
                    "server_time": now,
                    "expires_at": expires_at,
                }
                self._save_idempotency(c, principal, install_id, request_id, "lease", req_hash, resp, now)
                return resp

    def op_renew(
        self,
        principal: Principal,
        *,
        install_id: str,
        session_id: str,
        request_id: str,
        family: str,
        device_name: str,
        device_ref: str,
        hardware_id: str | None,
        owner_epoch: int,
        previous_lease_id: str,
        req_hash: str,
    ) -> dict[str, Any]:
        with self._exclusive_lock():
            _dev, reconciled = self._prepare_device_in_lock(device_ref, principal=principal)
            if not reconciled:
                raise OwnershipDeny(503, "unavailable", request_id)
            with self._connect(write=True) as c:
                self._assert_no_pending_intent_in_tx(c, device_ref, request_id)
                now = self.now()
                cached = self._check_idempotency_root(c, principal, install_id, request_id, "renew", req_hash)
                if cached is not None:
                    return cached
                dev = self._lookup_target_for_write(
                    c,
                    family=family,
                    device_name=device_name,
                    device_ref=device_ref,
                    hardware_id=hardware_id,
                    request_id=request_id,
                )
                if dev["frozen_reason"] is not None:
                    raise OwnershipDeny(409, "verify_required", request_id)
                if dev["owner_tenant_uid"] is None:
                    raise OwnershipDeny(409, "owner_conflict", request_id)
                is_owner = dev["owner_tenant_uid"] == principal.tenant_uid and dev["owner_subject_id"] == principal.subject_id
                is_shared = (
                    not is_owner
                    and dev["owner_tenant_uid"] == principal.tenant_uid
                    and dev["shared_scope"] == "tenant"
                )
                if not is_owner and not is_shared:
                    raise OwnershipDeny(409, "owner_conflict", request_id)
                if "use" not in principal.permissions:
                    raise OwnershipDeny(403, "forbidden", request_id)
                if dev["owner_epoch"] != owner_epoch:
                    raise OwnershipDeny(409, "stale_epoch", request_id)

                prev = c.execute("SELECT * FROM leases WHERE lease_id = ?", (previous_lease_id,)).fetchone()
                if prev is None or prev["device_ref"] != dev["device_ref"]:
                    raise OwnershipDeny(409, "busy", request_id)
                if (
                    prev["tenant_uid"] != principal.tenant_uid
                    or prev["subject_id"] != principal.subject_id
                    or prev["credential_id"] != principal.credential_id
                    or prev["install_id"] != install_id
                    or prev["session_id"] != session_id
                ):
                    raise OwnershipDeny(403, "forbidden", request_id)
                if prev["action"] not in crypto.USAGE_ACTIONS:
                    raise OwnershipDeny(400, "invalid_request", request_id)
                if prev["status"] == "expired" or now >= prev["expires_at"]:
                    raise OwnershipDeny(410, "lease_expired", request_id)
                if prev["status"] != "committed" or prev["owner_epoch"] != dev["owner_epoch"]:
                    raise OwnershipDeny(409, "busy", request_id)
                active = self._active_leases_in_tx(c, dev["device_ref"])
                if any(a["lease_id"] != prev["lease_id"] for a in active):
                    raise OwnershipDeny(409, "busy", request_id)

                self._require_issuer_if_managed(dev, request_id)
                self._invalidate_transfer_review_in_tx(c, dev["device_ref"])

                lease_id = crypto.random_id16()
                expires_at = now + LEASE_TTL_S
                c.execute(
                    "INSERT INTO leases (lease_id, device_ref, family, device_name, hardware_id, action, request_id, "
                    " tenant_uid, subject_id, credential_id, install_id, session_id, owner_epoch, min_protocol, "
                    " previous_lease_id, media, server_time, expires_at, status, created_at, updated_at) "
                    "VALUES (?, ?, ?, ?, ?, 'renew', ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, 'permitted', ?, ?)",
                    (
                        lease_id,
                        dev["device_ref"],
                        dev["family"],
                        dev["device_name"],
                        dev["hardware_id"],
                        request_id,
                        principal.tenant_uid,
                        principal.subject_id,
                        principal.credential_id,
                        install_id,
                        session_id,
                        dev["owner_epoch"],
                        dev["min_protocol"],
                        previous_lease_id,
                        now,
                        expires_at,
                        now,
                        now,
                    ),
                )
                c.execute(
                    "INSERT INTO request_bindings (tenant_uid, subject_id, install_id, request_id, root_op, action, "
                    " device_ref, lease_id, session_id, created_at) VALUES (?, ?, ?, ?, 'renew', 'renew', ?, ?, ?, ?)",
                    (principal.tenant_uid, principal.subject_id, install_id, request_id, dev["device_ref"], lease_id, session_id, now),
                )
                resp = {
                    "ownership_version": OWNERSHIP_VERSION,
                    "request_id": request_id,
                    "action": "renew",
                    "decision": "permitted",
                    "reason": None,
                    "family": dev["family"],
                    "device_name": dev["device_name"],
                    "device_ref": dev["device_ref"],
                    "hardware_id": dev["hardware_id"],
                    "owner_epoch": dev["owner_epoch"],
                    "min_protocol": dev["min_protocol"],
                    "lease_id": lease_id,
                    "server_time": now,
                    "expires_at": expires_at,
                }
                self._save_idempotency(c, principal, install_id, request_id, "renew", req_hash, resp, now)
                return resp

    def op_release(
        self,
        principal: Principal,
        *,
        install_id: str,
        session_id: str,
        request_id: str,
        family: str,
        device_name: str,
        device_ref: str,
        hardware_id: str | None,
        owner_epoch: int,
        confirmed: bool,
        media: str,
        req_hash: str,
    ) -> dict[str, Any]:
        with self._exclusive_lock():
            _dev, reconciled = self._prepare_device_in_lock(device_ref, principal=principal)
            if not reconciled:
                raise OwnershipDeny(503, "unavailable", request_id)
            with self._connect(write=True) as c:
                self._assert_no_pending_intent_in_tx(c, device_ref, request_id)
                now = self.now()
                cached = self._check_idempotency_root(c, principal, install_id, request_id, "release", req_hash)
                if cached is not None:
                    return cached
                dev = self._lookup_target_for_write(
                    c,
                    family=family,
                    device_name=device_name,
                    device_ref=device_ref,
                    hardware_id=hardware_id,
                    request_id=request_id,
                )
                if dev["frozen_reason"] is not None:
                    raise OwnershipDeny(409, "verify_required", request_id)
                if dev["owner_tenant_uid"] is None:
                    raise OwnershipDeny(409, "owner_conflict", request_id)
                is_owner = dev["owner_tenant_uid"] == principal.tenant_uid and dev["owner_subject_id"] == principal.subject_id
                if not is_owner:
                    if dev["owner_tenant_uid"] == principal.tenant_uid and dev["shared_scope"] == "tenant":
                        raise OwnershipDeny(403, "forbidden", request_id)
                    raise OwnershipDeny(409, "owner_conflict", request_id)
                if "manage" not in principal.permissions:
                    raise OwnershipDeny(403, "forbidden", request_id)
                if dev["owner_epoch"] != owner_epoch:
                    raise OwnershipDeny(409, "stale_epoch", request_id)
                if dev["owner_epoch"] >= MAX_EPOCH:
                    raise OwnershipDeny(409, "verify_required", request_id)
                if self._active_leases_in_tx(c, dev["device_ref"]):
                    raise OwnershipDeny(409, "busy", request_id)

                review = c.execute(
                    "SELECT * FROM transfer_reviews WHERE device_ref = ?",
                    (dev["device_ref"],),
                ).fetchone()
                if (
                    review is None
                    or review["valid"] != 1
                    or review["owner_epoch"] != dev["owner_epoch"]
                    or review["owner_tenant_uid"] != principal.tenant_uid
                    or review["owner_subject_id"] != principal.subject_id
                    or review["media"] != media
                ):
                    raise OwnershipDeny(409, "verify_required", request_id)

                self._require_issuer_if_managed(dev, request_id)

                lease_id = crypto.random_id16()
                expires_at = now + LEASE_TTL_S
                c.execute(
                    "INSERT INTO leases (lease_id, device_ref, family, device_name, hardware_id, action, request_id, "
                    " tenant_uid, subject_id, credential_id, install_id, session_id, owner_epoch, min_protocol, "
                    " previous_lease_id, media, server_time, expires_at, status, created_at, updated_at) "
                    "VALUES (?, ?, ?, ?, ?, 'release', ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, 'permitted', ?, ?)",
                    (
                        lease_id,
                        dev["device_ref"],
                        dev["family"],
                        dev["device_name"],
                        dev["hardware_id"],
                        request_id,
                        principal.tenant_uid,
                        principal.subject_id,
                        principal.credential_id,
                        install_id,
                        session_id,
                        dev["owner_epoch"],
                        dev["min_protocol"],
                        media,
                        now,
                        expires_at,
                        now,
                        now,
                    ),
                )
                c.execute(
                    "INSERT INTO request_bindings (tenant_uid, subject_id, install_id, request_id, root_op, action, "
                    " device_ref, lease_id, session_id, created_at) VALUES (?, ?, ?, ?, 'release', 'release', ?, ?, ?, ?)",
                    (principal.tenant_uid, principal.subject_id, install_id, request_id, dev["device_ref"], lease_id, session_id, now),
                )
                resp = {
                    "ownership_version": OWNERSHIP_VERSION,
                    "request_id": request_id,
                    "action": "release",
                    "decision": "permitted",
                    "reason": None,
                    "family": dev["family"],
                    "device_name": dev["device_name"],
                    "device_ref": dev["device_ref"],
                    "hardware_id": dev["hardware_id"],
                    "owner_epoch": dev["owner_epoch"],
                    "min_protocol": dev["min_protocol"],
                    "lease_id": lease_id,
                    "server_time": now,
                    "expires_at": expires_at,
                }
                self._save_idempotency(c, principal, install_id, request_id, "release", req_hash, resp, now)
                return resp

    def _recheck_lease_authority_in_tx(
        self,
        c: sqlite3.Connection,
        dev: sqlite3.Row,
        lease: sqlite3.Row,
        principal: Principal,
        request_id: str,
    ) -> None:
        if dev["owner_epoch"] != lease["owner_epoch"]:
            raise OwnershipDeny(409, "stale_epoch", request_id)
        action = lease["action"]
        if action == "claim":
            if dev["owner_tenant_uid"] is not None:
                raise OwnershipDeny(409, "owner_conflict", request_id)
            if "manage" not in principal.permissions:
                raise OwnershipDeny(403, "forbidden", request_id)
            authz = c.execute(
                "SELECT * FROM claim_authorizations WHERE device_ref = ?",
                (dev["device_ref"],),
            ).fetchone()
            if (
                authz is None
                or authz["owner_epoch"] != dev["owner_epoch"]
                or authz["target_tenant_uid"] != principal.tenant_uid
                or authz["target_subject_id"] != principal.subject_id
            ):
                raise OwnershipDeny(403, "forbidden", request_id)
        elif action in ("connect", "repair", "renew"):
            is_owner = dev["owner_tenant_uid"] == principal.tenant_uid and dev["owner_subject_id"] == principal.subject_id
            is_shared = (
                not is_owner
                and dev["owner_tenant_uid"] == principal.tenant_uid
                and dev["shared_scope"] == "tenant"
            )
            if not is_owner and not is_shared:
                raise OwnershipDeny(403, "forbidden", request_id)
            if "use" not in principal.permissions:
                raise OwnershipDeny(403, "forbidden", request_id)
        elif action in ("board_clear", "release"):
            is_owner = dev["owner_tenant_uid"] == principal.tenant_uid and dev["owner_subject_id"] == principal.subject_id
            if not is_owner or "manage" not in principal.permissions:
                raise OwnershipDeny(403, "forbidden", request_id)
            if action == "release":
                review = c.execute(
                    "SELECT * FROM transfer_reviews WHERE device_ref = ?",
                    (dev["device_ref"],),
                ).fetchone()
                if (
                    review is None
                    or review["valid"] != 1
                    or review["owner_epoch"] != dev["owner_epoch"]
                    or review["owner_tenant_uid"] != principal.tenant_uid
                    or review["owner_subject_id"] != principal.subject_id
                    or review["media"] != lease["media"]
                ):
                    raise OwnershipDeny(409, "verify_required", request_id)

    def op_grant(
        self,
        principal: Principal,
        *,
        install_id: str,
        session_id: str,
        request_id: str,
        family: str,
        device_name: str,
        device_ref: str,
        hardware_id: str | None,
        owner_epoch: int,
        lease_id: str,
        action: str,
        hello_bytes: bytes,
        challenge_bytes: bytes,
        req_hash: str,
    ) -> dict[str, Any]:
        issuer_priv = load_issuer_private_key(self.app_state, self.db_path)
        if issuer_priv is None:
            raise OwnershipDeny(503, "unavailable", request_id)

        with self._exclusive_lock():
            _dev, reconciled = self._prepare_device_in_lock(device_ref, principal=principal)
            if not reconciled:
                raise OwnershipDeny(503, "unavailable", request_id)
            with self._connect(write=True) as c:
                self._assert_no_pending_intent_in_tx(c, device_ref, request_id)
                # Read clock strictly AFTER acquiring cross-process lock and entering BEGIN IMMEDIATE (P1-3).
                now = self.now()
                binding, cached = self._check_idempotency_followup(c, principal, install_id, request_id, "grant", req_hash)
                if cached is not None:
                    return cached
                if binding["lease_id"] != lease_id or binding["session_id"] != session_id:
                    raise OwnershipDeny(409, "request_conflict", request_id)

                dev = self._lookup_target_for_write(
                    c,
                    family=family,
                    device_name=device_name,
                    device_ref=device_ref,
                    hardware_id=hardware_id,
                    request_id=request_id,
                )
                if dev["family"] != "lr" or dev["identity_level"] != "verified" or not dev["board_key_b64"] or not dev["hardware_id"]:
                    raise OwnershipDeny(400, "invalid_request", request_id)
                if dev["frozen_reason"] is not None:
                    raise OwnershipDeny(409, "verify_required", request_id)

                lease = c.execute("SELECT * FROM leases WHERE lease_id = ?", (lease_id,)).fetchone()
                if lease is None:
                    raise OwnershipDeny(404, "request_not_found", request_id)
                if (
                    lease["device_ref"] != dev["device_ref"]
                    or lease["action"] != action
                    or lease["request_id"] != request_id
                    or lease["owner_epoch"] != owner_epoch
                ):
                    raise OwnershipDeny(409, "request_conflict", request_id)
                if (
                    lease["tenant_uid"] != principal.tenant_uid
                    or lease["subject_id"] != principal.subject_id
                    or lease["credential_id"] != principal.credential_id
                    or lease["install_id"] != install_id
                    or lease["session_id"] != session_id
                ):
                    raise OwnershipDeny(403, "forbidden", request_id)
                if lease["status"] == "expired" or now >= lease["expires_at"]:
                    raise OwnershipDeny(410, "lease_expired", request_id)
                if lease["status"] != "permitted":
                    raise OwnershipDeny(409, "request_conflict", request_id)
                if lease["grant_issued"] != 0:
                    raise OwnershipDeny(409, "request_conflict", request_id)

                self._recheck_lease_authority_in_tx(c, dev, lease, principal, request_id)

                board_pub = crypto.b64url_decode(dev["board_key_b64"], expected_len=32)
                req_id_bytes = crypto.b64url_decode(request_id, expected_len=16)
                try:
                    _hello, chal = crypto.verify_challenge(
                        hello_bytes,
                        challenge_bytes,
                        board_pub,
                        expected_action=lease["action"],
                        expected_request_id=req_id_bytes,
                        expected_epoch=lease["owner_epoch"],
                    )
                except crypto.WireError:
                    raise OwnershipDeny(422, "invalid_proof", request_id) from None

                dev_key_id_b64 = crypto.b64url_encode(chal.device_key_id)
                if dev_key_id_b64 != dev["hardware_id"]:
                    raise OwnershipDeny(422, "invalid_proof", request_id)
                nonce_b64 = crypto.b64url_encode(chal.nonce)
                existing_chal = c.execute(
                    "SELECT lease_id FROM used_challenges WHERE device_key_id_b64 = ? AND nonce_b64 = ?",
                    (dev_key_id_b64, nonce_b64),
                ).fetchone()
                if existing_chal is not None:
                    raise OwnershipDeny(422, "invalid_proof", request_id)

                # Re-check integer second right before signing GRANT (§9.3 #2, P1-3).
                sign_now = self.now()
                if sign_now >= lease["expires_at"]:
                    raise OwnershipDeny(410, "lease_expired", request_id)
                ttl_s = lease["expires_at"] - sign_now - 1
                if ttl_s < 1:
                    raise OwnershipDeny(410, "lease_expired", request_id)
                if ttl_s > LEASE_TTL_S - 1:
                    ttl_s = LEASE_TTL_S - 1

                grant_bytes, _transcript, grant_hash = crypto.make_grant(
                    issuer_priv,
                    hello_bytes,
                    challenge_bytes,
                    action=lease["action"],
                    request_id=req_id_bytes,
                    device_key_id_bytes=chal.device_key_id,
                    owner_epoch=lease["owner_epoch"],
                    ttl_s=ttl_s,
                )
                grant_b64 = crypto.b64url_encode(grant_bytes)
                grant_hash_b64 = crypto.b64url_encode(grant_hash)
                hc_hash = hashlib.sha256(hello_bytes + challenge_bytes).hexdigest()

                c.execute(
                    "INSERT INTO used_challenges (device_key_id_b64, nonce_b64, lease_id, request_id, created_at) "
                    "VALUES (?, ?, ?, ?, ?)",
                    (dev_key_id_b64, nonce_b64, lease_id, request_id, sign_now),
                )
                c.execute(
                    "UPDATE leases SET grant_issued = 1, grant_b64 = ?, grant_hash_b64 = ?, "
                    " hello_challenge_hash = ?, updated_at = ? WHERE lease_id = ?",
                    (grant_b64, grant_hash_b64, hc_hash, sign_now, lease_id),
                )
                resp = {
                    "ownership_version": OWNERSHIP_VERSION,
                    "request_id": request_id,
                    "action": lease["action"],
                    "decision": "permitted",
                    "reason": None,
                    "family": dev["family"],
                    "device_name": dev["device_name"],
                    "device_ref": dev["device_ref"],
                    "hardware_id": dev["hardware_id"],
                    "owner_epoch": dev["owner_epoch"],
                    "min_protocol": dev["min_protocol"],
                    "lease_id": lease_id,
                    "server_time": sign_now,
                    "expires_at": lease["expires_at"],
                    "grant": grant_b64,
                    "board_key": dev["board_key_b64"],
                }
                self._save_idempotency(c, principal, install_id, request_id, "grant", req_hash, resp, sign_now)
                return resp

    def op_commit(
        self,
        principal: Principal,
        *,
        install_id: str,
        session_id: str,
        request_id: str,
        family: str,
        device_name: str,
        device_ref: str,
        hardware_id: str | None,
        owner_epoch: int,
        lease_id: str,
        action: str,
        outcome: str,
        result_bytes: bytes | None,
        req_hash: str,
    ) -> dict[str, Any]:
        with self._exclusive_lock():
            _dev, reconciled = self._prepare_device_in_lock(device_ref, principal=principal)
            if not reconciled:
                raise OwnershipDeny(503, "unavailable", request_id)
            projection_to_sync: tuple[int, dict[str, Any]] | None = None
            with self._connect(write=True) as c:
                self._assert_no_pending_intent_in_tx(c, device_ref, request_id)
                # Read clock strictly AFTER acquiring cross-process lock and entering BEGIN IMMEDIATE (P1-3).
                now = self.now()
                inst_id = self._instance_id_in_tx(c)
                binding, cached = self._check_idempotency_followup(c, principal, install_id, request_id, "commit", req_hash)
                if cached is not None:
                    return cached
                if binding["lease_id"] != lease_id or binding["session_id"] != session_id:
                    raise OwnershipDeny(409, "request_conflict", request_id)

                dev = self._lookup_target_for_write(
                    c,
                    family=family,
                    device_name=device_name,
                    device_ref=device_ref,
                    hardware_id=hardware_id,
                    request_id=request_id,
                )
                lease = c.execute("SELECT * FROM leases WHERE lease_id = ?", (lease_id,)).fetchone()
                if lease is None:
                    raise OwnershipDeny(404, "request_not_found", request_id)
                if (
                    lease["device_ref"] != dev["device_ref"]
                    or lease["action"] != action
                    or lease["request_id"] != request_id
                    or lease["owner_epoch"] != owner_epoch
                ):
                    raise OwnershipDeny(409, "request_conflict", request_id)
                if (
                    lease["tenant_uid"] != principal.tenant_uid
                    or lease["subject_id"] != principal.subject_id
                    or lease["credential_id"] != principal.credential_id
                    or lease["install_id"] != install_id
                    or lease["session_id"] != session_id
                ):
                    raise OwnershipDeny(403, "forbidden", request_id)

                if lease["status"] == "expired":
                    raise OwnershipDeny(410, "lease_expired", request_id)
                if lease["status"] == "uncertain" or dev["frozen_reason"] is not None:
                    raise OwnershipDeny(409, "verify_required", request_id)
                if lease["status"] != "permitted":
                    raise OwnershipDeny(409, "request_conflict", request_id)
                if now >= lease["expires_at"]:
                    raise OwnershipDeny(410, "lease_expired", request_id)

                if outcome == "cancelled":
                    cannot_cancel = (
                        (lease["action"] in ("claim", "release") and dev["identity_level"] == "verified" and lease["grant_issued"] == 1)
                        or (lease["action"] == "board_clear" and (dev["identity_level"] == "legacy" or lease["grant_issued"] == 1))
                    )
                    if cannot_cancel:
                        raise OwnershipDeny(409, "verify_required", request_id)
                    c.execute("UPDATE leases SET status = 'cancelled', updated_at = ? WHERE lease_id = ?", (now, lease_id))
                    state, record = self._render_view(dev, principal)
                    resp = {
                        "ownership_version": OWNERSHIP_VERSION,
                        "request_id": request_id,
                        "action": lease["action"],
                        "decision": "cancelled",
                        "reason": None,
                        "state": state,
                        "record": record,
                    }
                    self._save_idempotency(c, principal, install_id, request_id, "commit", req_hash, resp, now)
                    return resp

                if outcome == "uncertain":
                    c.execute("UPDATE leases SET status = 'uncertain', updated_at = ? WHERE lease_id = ?", (now, lease_id))
                    c.execute(
                        "UPDATE devices SET frozen_reason = 'uncertain', uncertain_request_id = ?, updated_at = ? "
                        "WHERE device_ref = ?",
                        (request_id, now, dev["device_ref"]),
                    )
                    resp = {
                        "ownership_version": OWNERSHIP_VERSION,
                        "request_id": request_id,
                        "action": lease["action"],
                        "decision": "uncertain",
                        "reason": "verify_required",
                        "state": "unknown",
                        "record": None,
                    }
                    self._save_idempotency(c, principal, install_id, request_id, "commit", req_hash, resp, now)
                    return resp

                # outcome == "ok"
                self._recheck_lease_authority_in_tx(c, dev, lease, principal, request_id)

                expected_epoch_after = (
                    lease["owner_epoch"] + 1 if lease["action"] in ("claim", "release") else lease["owner_epoch"]
                )
                if expected_epoch_after > MAX_EPOCH:
                    raise OwnershipDeny(409, "verify_required", request_id)

                if dev["identity_level"] == "verified":
                    if lease["grant_issued"] != 1 or not lease["grant_hash_b64"] or result_bytes is None:
                        raise OwnershipDeny(422, "invalid_proof", request_id)
                    board_pub = crypto.b64url_decode(dev["board_key_b64"], expected_len=32)
                    req_id_bytes = crypto.b64url_decode(request_id, expected_len=16)
                    grant_hash = crypto.b64url_decode(lease["grant_hash_b64"], expected_len=32)
                    try:
                        crypto.verify_result(
                            result_bytes,
                            board_pub,
                            expected_request_id=req_id_bytes,
                            expected_epoch_after=expected_epoch_after,
                            expected_grant_hash=grant_hash,
                            require_ok=True,
                        )
                    except crypto.WireError:
                        raise OwnershipDeny(422, "invalid_proof", request_id) from None

                # Re-check deadline right before persisting commit (P1-3).
                commit_now = self.now()
                if commit_now >= lease["expires_at"]:
                    raise OwnershipDeny(410, "lease_expired", request_id)

                if lease["action"] == "claim":
                    c.execute(
                        "UPDATE devices SET owner_tenant_uid = ?, owner_subject_id = ?, shared_scope = 'private', "
                        " owner_epoch = ?, updated_at = ? WHERE device_ref = ?",
                        (principal.tenant_uid, principal.subject_id, expected_epoch_after, commit_now, dev["device_ref"]),
                    )
                    c.execute("DELETE FROM claim_authorizations WHERE device_ref = ?", (dev["device_ref"],))
                    projection_to_sync = self._stage_projection_intent_in_tx(
                        c, inst_id, dev["device_ref"], principal.tenant_uid, principal.tenant_obj.db, commit_now,
                    )
                    updated_dev = c.execute("SELECT * FROM devices WHERE device_ref = ?", (dev["device_ref"],)).fetchone()
                elif lease["action"] == "release":
                    c.execute(
                        "UPDATE devices SET owner_tenant_uid = NULL, owner_subject_id = NULL, shared_scope = 'private', "
                        " owner_epoch = ?, updated_at = ? WHERE device_ref = ?",
                        (expected_epoch_after, commit_now, dev["device_ref"]),
                    )
                    c.execute("DELETE FROM transfer_reviews WHERE device_ref = ?", (dev["device_ref"],))
                    projection_to_sync = self._stage_projection_intent_in_tx(
                        c, inst_id, dev["device_ref"], principal.tenant_uid, principal.tenant_obj.db, commit_now,
                    )
                    updated_dev = c.execute("SELECT * FROM devices WHERE device_ref = ?", (dev["device_ref"],)).fetchone()
                elif lease["action"] == "renew":
                    prev = c.execute("SELECT * FROM leases WHERE lease_id = ?", (lease["previous_lease_id"],)).fetchone()
                    if prev is None or prev["status"] != "committed" or commit_now >= prev["expires_at"]:
                        raise OwnershipDeny(410, "lease_expired", request_id)
                    c.execute(
                        "UPDATE leases SET status = 'replaced', updated_at = ? WHERE lease_id = ?",
                        (commit_now, prev["lease_id"]),
                    )
                    updated_dev = dev
                elif lease["action"] == "board_clear":
                    if lease["previous_lease_id"]:
                        c.execute(
                            "UPDATE leases SET status = 'closed', updated_at = ? WHERE lease_id = ? AND status = 'committed'",
                            (commit_now, lease["previous_lease_id"]),
                        )
                    updated_dev = dev
                else:
                    updated_dev = dev

                c.execute("UPDATE leases SET status = 'committed', updated_at = ? WHERE lease_id = ?", (commit_now, lease_id))
                state, record = self._render_view(updated_dev, principal)
                resp = {
                    "ownership_version": OWNERSHIP_VERSION,
                    "request_id": request_id,
                    "action": lease["action"],
                    "decision": "committed",
                    "reason": None,
                    "state": state,
                    "record": record,
                }
                self._save_idempotency(c, principal, install_id, request_id, "commit", req_hash, resp, commit_now)

            if projection_to_sync is not None:
                self._finish_projection(device_ref, principal.tenant_obj.db, projection_to_sync[0], projection_to_sync[1])
            return resp

    def op_result(
        self,
        principal: Principal,
        *,
        install_id: str,
        request_id: str,
    ) -> dict[str, Any]:
        with self._exclusive_lock():
            with self._connect(write=False) as c:
                binding = c.execute(
                    "SELECT * FROM request_bindings WHERE tenant_uid = ? AND subject_id = ? AND install_id = ? AND request_id = ?",
                    (principal.tenant_uid, principal.subject_id, install_id, request_id),
                ).fetchone()
                if binding is None or binding["lease_id"] is None:
                    raise OwnershipDeny(404, "request_not_found", request_id)
                lease = c.execute("SELECT * FROM leases WHERE lease_id = ?", (binding["lease_id"],)).fetchone()
                if lease is None:
                    raise OwnershipDeny(404, "request_not_found", request_id)
                dev_ref = lease["device_ref"]

            dev, reconciled = self._prepare_device_in_lock(dev_ref, principal=principal)
            with self._connect(write=True) as c:
                if reconciled:
                    self._assert_no_pending_intent_in_tx(c, dev_ref, request_id)
                now = self.now()
                dev, _ = self._sweep_device_leases_in_tx(c, dev_ref, now)
                lease = c.execute("SELECT * FROM leases WHERE lease_id = ?", (binding["lease_id"],)).fetchone()
            status = lease["status"]
            if status in ("closed", "replaced"):
                decision, reason = "ok", None
            elif status == "uncertain":
                decision, reason = "uncertain", "verify_required"
            elif status == "expired":
                decision, reason = "expired", "lease_expired"
            else:
                decision, reason = status, None

            state, record = self._render_view(dev, principal, force_unknown=not reconciled)
            return {
                "ownership_version": OWNERSHIP_VERSION,
                "request_id": request_id,
                "action": lease["action"],
                "decision": decision,
                "reason": reason,
                "state": state,
                "record": record,
            }

    def op_close(
        self,
        principal: Principal,
        *,
        install_id: str,
        session_id: str,
        request_id: str,
        family: str,
        device_name: str,
        device_ref: str,
        hardware_id: str | None,
        owner_epoch: int,
        lease_id: str,
        action: str,
        req_hash: str,
    ) -> dict[str, Any]:
        if action not in crypto.USAGE_ACTIONS:
            raise OwnershipDeny(400, "invalid_request", request_id)
        with self._exclusive_lock():
            _dev, reconciled = self._prepare_device_in_lock(device_ref, principal=principal)
            if not reconciled:
                raise OwnershipDeny(503, "unavailable", request_id)
            with self._connect(write=True) as c:
                self._assert_no_pending_intent_in_tx(c, device_ref, request_id)
                now = self.now()
                binding, cached = self._check_idempotency_followup(c, principal, install_id, request_id, "close", req_hash)
                if cached is not None:
                    return cached
                if binding["lease_id"] != lease_id or binding["session_id"] != session_id:
                    raise OwnershipDeny(409, "request_conflict", request_id)
                dev = self._lookup_target_for_write(
                    c,
                    family=family,
                    device_name=device_name,
                    device_ref=device_ref,
                    hardware_id=hardware_id,
                    request_id=request_id,
                )
                lease = c.execute("SELECT * FROM leases WHERE lease_id = ?", (lease_id,)).fetchone()
                if lease is None:
                    raise OwnershipDeny(404, "request_not_found", request_id)
                if (
                    lease["device_ref"] != dev["device_ref"]
                    or lease["action"] != action
                    or lease["request_id"] != request_id
                    or lease["owner_epoch"] != owner_epoch
                ):
                    raise OwnershipDeny(409, "request_conflict", request_id)
                if (
                    lease["tenant_uid"] != principal.tenant_uid
                    or lease["subject_id"] != principal.subject_id
                    or lease["install_id"] != install_id
                    or lease["session_id"] != session_id
                ):
                    raise OwnershipDeny(403, "forbidden", request_id)
                if lease["status"] == "expired" or now >= lease["expires_at"]:
                    raise OwnershipDeny(410, "lease_expired", request_id)
                if lease["status"] not in ("committed", "permitted", "closed"):
                    raise OwnershipDeny(409, "request_conflict", request_id)
                if lease["status"] != "closed":
                    c.execute("UPDATE leases SET status = 'closed', updated_at = ? WHERE lease_id = ?", (now, lease_id))
                state, record = self._render_view(dev, principal)
                resp = {
                    "ownership_version": OWNERSHIP_VERSION,
                    "request_id": request_id,
                    "action": lease["action"],
                    "decision": "ok",
                    "reason": None,
                    "state": state,
                    "record": record,
                }
                self._save_idempotency(c, principal, install_id, request_id, "close", req_hash, resp, now)
                return resp

    # --- Trusted Local Admin Operations (NEVER exposed as HTTP endpoints) ---

    def admin_init_issuer(self, *, overwrite: bool = False) -> dict[str, str]:
        """Generate and persist the instance Ed25519 issuer keypair (0600). Returns ONLY public issuer_key."""
        path = resolve_issuer_key_path(self.app_state, self.db_path)
        if path.exists() and not overwrite:
            priv = crypto.load_private_key_file(path)
        else:
            priv, _ = crypto.generate_ed25519_keypair()
            crypto.save_private_key_file(path, priv)
        pub = crypto.public_from_private(priv)
        return {
            "instance_id": self.instance_id(),
            "issuer_key": crypto.b64url_encode(pub),
            "key_path": str(path),
        }

    def admin_init_legacy(
        self,
        *,
        family: str,
        device_name: str,
        device_ref: str | None = None,
        authorize_tenant_uid: str | None = None,
        authorize_subject_id: str | None = None,
        note: str = "",
    ) -> dict[str, Any]:
        """Create an unowned legacy record after physical/trusted verification, optionally registering claim auth."""
        if family not in VALID_FAMILIES:
            raise ValueError(f"invalid family: {family!r}")
        if not crypto.is_valid_device_name(family, device_name):
            raise ValueError(f"invalid device_name for {family}: {device_name!r}")
        ref = device_ref or f"dev_{secrets.token_hex(10)}"
        if not crypto.is_valid_id(ref):
            raise ValueError(f"invalid device_ref: {ref!r}")
        if (authorize_tenant_uid is None) != (authorize_subject_id is None):
            raise ValueError("authorize_tenant_uid and authorize_subject_id must be provided together")
        if authorize_tenant_uid is not None:
            if not crypto.is_valid_id(authorize_tenant_uid) or not crypto.is_valid_id(authorize_subject_id):
                raise ValueError("invalid authorize_tenant_uid or authorize_subject_id")

        with self._connect(write=True) as c:
            now = self.now()
            inst_id = self._instance_id_in_tx(c)
            if c.execute("SELECT 1 FROM devices WHERE device_ref = ?", (ref,)).fetchone():
                raise ValueError(f"device_ref already exists: {ref}")
            if c.execute("SELECT 1 FROM devices WHERE family = ? AND device_name = ?", (family, device_name)).fetchone():
                raise ValueError(f"device already registered in index: {family}/{device_name}")
            c.execute(
                "INSERT INTO devices (device_ref, family, device_name, hardware_id, board_key_b64, identity_level, "
                " owner_tenant_uid, owner_subject_id, shared_scope, owner_epoch, min_protocol, frozen_reason, "
                " uncertain_request_id, projection_rev, updated_at) "
                "VALUES (?, ?, ?, NULL, NULL, 'legacy', NULL, NULL, 'private', 0, 0, NULL, NULL, 0, ?)",
                (ref, family, device_name, now),
            )
            if authorize_tenant_uid is not None:
                c.execute(
                    "INSERT INTO claim_authorizations (device_ref, owner_epoch, target_tenant_uid, target_subject_id, created_at, note) "
                    "VALUES (?, 0, ?, ?, ?, ?)",
                    (ref, authorize_tenant_uid, authorize_subject_id, now, note),
                )
        return {
            "instance_id": inst_id,
            "device_ref": ref,
            "family": family,
            "device_name": device_name,
            "hardware_id": None,
            "identity_level": "legacy",
            "owner_epoch": 0,
            "min_protocol": 0,
            "claim_authorized_for": (
                {"tenant_uid": authorize_tenant_uid, "subject_id": authorize_subject_id}
                if authorize_tenant_uid is not None else None
            ),
        }

    def admin_init_managed(
        self,
        *,
        device_name: str,
        board_key_b64: str,
        device_ref: str | None = None,
        owner_epoch: int = 0,
        upgrade_device_ref: str | None = None,
        owner_tenant_db: Path | None = None,
        authorize_tenant_uid: str | None = None,
        authorize_subject_id: str | None = None,
        note: str = "",
    ) -> dict[str, Any]:
        """Register a managed LR board (or upgrade an existing legacy LR record in place without dropping ownership)."""
        if not crypto.is_valid_device_name("lr", device_name):
            raise ValueError(f"invalid LR device_name: {device_name!r}")
        board_pub = crypto.b64url_decode(board_key_b64, expected_len=32)
        dev_key_id = crypto.device_key_id(board_pub)
        hardware_id = crypto.b64url_encode(dev_key_id)
        canonical_board_key = crypto.b64url_encode(board_pub)
        if not _strict_int(owner_epoch) or not 0 <= owner_epoch <= MAX_EPOCH:
            raise ValueError("invalid owner_epoch")
        if (authorize_tenant_uid is None) != (authorize_subject_id is None):
            raise ValueError("authorize_tenant_uid and authorize_subject_id must be provided together")
        if authorize_tenant_uid is not None:
            if not crypto.is_valid_id(authorize_tenant_uid) or not crypto.is_valid_id(authorize_subject_id):
                raise ValueError("invalid authorize_tenant_uid or authorize_subject_id")

        if upgrade_device_ref is not None:
            with self._exclusive_lock():
                self._prepare_device_in_lock(upgrade_device_ref, principal=None, is_admin=True)
                projection_to_sync: tuple[int, dict[str, Any]] | None = None
                with self._connect(write=True) as c:
                    self._assert_no_pending_intent_in_tx(c, upgrade_device_ref)
                    now = self.now()
                    inst_id = self._instance_id_in_tx(c)
                    existing = c.execute("SELECT * FROM devices WHERE device_ref = ?", (upgrade_device_ref,)).fetchone()
                    if existing is None:
                        raise ValueError(f"device_ref not found: {upgrade_device_ref}")
                    if existing["family"] != "lr" or existing["device_name"] != device_name:
                        raise ValueError("upgrade target family/device_name mismatch")
                    if existing["identity_level"] != "legacy" or existing["hardware_id"] is not None:
                        raise ValueError("device is already managed")
                    if existing["frozen_reason"] is not None:
                        raise ValueError(f"device is frozen ({existing['frozen_reason']}); resolve first")
                    if self._active_leases_in_tx(c, upgrade_device_ref):
                        raise ValueError("cannot upgrade device while leases are active")
                    if existing["owner_tenant_uid"] is not None and owner_tenant_db is None:
                        raise ValueError("owner_tenant_db is required when upgrading an owned device")
                    if c.execute("SELECT 1 FROM devices WHERE hardware_id = ?", (hardware_id,)).fetchone():
                        raise ValueError("hardware_id already registered")
                    c.execute(
                        "UPDATE devices SET identity_level = 'verified', hardware_id = ?, board_key_b64 = ?, "
                        " min_protocol = 1, updated_at = ? WHERE device_ref = ?",
                        (hardware_id, canonical_board_key, now, upgrade_device_ref),
                    )
                    if existing["owner_tenant_uid"] is not None:
                        assert owner_tenant_db is not None
                        projection_to_sync = self._stage_projection_intent_in_tx(
                            c, inst_id, upgrade_device_ref, existing["owner_tenant_uid"], owner_tenant_db, now,
                        )
                    elif authorize_tenant_uid is not None:
                        updated_epoch = c.execute(
                            "SELECT owner_epoch FROM devices WHERE device_ref = ?", (upgrade_device_ref,)
                        ).fetchone()["owner_epoch"]
                        c.execute(
                            "INSERT OR REPLACE INTO claim_authorizations "
                            "(device_ref, owner_epoch, target_tenant_uid, target_subject_id, created_at, note) "
                            "VALUES (?, ?, ?, ?, ?, ?)",
                            (upgrade_device_ref, updated_epoch, authorize_tenant_uid, authorize_subject_id, now, note),
                        )
                    updated = c.execute("SELECT * FROM devices WHERE device_ref = ?", (upgrade_device_ref,)).fetchone()
                    out = {
                        "instance_id": inst_id,
                        "device_ref": updated["device_ref"],
                        "family": "lr",
                        "device_name": updated["device_name"],
                        "hardware_id": updated["hardware_id"],
                        "board_key": updated["board_key_b64"],
                        "identity_level": "verified",
                        "owner_epoch": updated["owner_epoch"],
                        "min_protocol": 1,
                    }
                if projection_to_sync is not None:
                    assert owner_tenant_db is not None
                    self._finish_projection(upgrade_device_ref, owner_tenant_db, projection_to_sync[0], projection_to_sync[1])
                return out

        ref = device_ref or f"dev_{secrets.token_hex(10)}"
        if not crypto.is_valid_id(ref):
            raise ValueError(f"invalid device_ref: {ref!r}")
        with self._connect(write=True) as c:
            now = self.now()
            inst_id = self._instance_id_in_tx(c)
            if c.execute("SELECT 1 FROM devices WHERE device_ref = ?", (ref,)).fetchone():
                raise ValueError(f"device_ref already exists: {ref}")
            if c.execute("SELECT 1 FROM devices WHERE hardware_id = ?", (hardware_id,)).fetchone():
                raise ValueError("hardware_id already registered")
            c.execute(
                "INSERT INTO devices (device_ref, family, device_name, hardware_id, board_key_b64, identity_level, "
                " owner_tenant_uid, owner_subject_id, shared_scope, owner_epoch, min_protocol, frozen_reason, "
                " uncertain_request_id, projection_rev, updated_at) "
                "VALUES (?, 'lr', ?, ?, ?, 'verified', NULL, NULL, 'private', ?, 1, NULL, NULL, 0, ?)",
                (ref, device_name, hardware_id, canonical_board_key, owner_epoch, now),
            )
            if authorize_tenant_uid is not None:
                c.execute(
                    "INSERT INTO claim_authorizations "
                    "(device_ref, owner_epoch, target_tenant_uid, target_subject_id, created_at, note) "
                    "VALUES (?, ?, ?, ?, ?, ?)",
                    (ref, owner_epoch, authorize_tenant_uid, authorize_subject_id, now, note),
                )
        return {
            "instance_id": inst_id,
            "device_ref": ref,
            "family": "lr",
            "device_name": device_name,
            "hardware_id": hardware_id,
            "board_key": canonical_board_key,
            "identity_level": "verified",
            "owner_epoch": owner_epoch,
            "min_protocol": 1,
        }

    def admin_authorize_claim(
        self,
        *,
        device_ref: str,
        owner_epoch: int,
        target_tenant_uid: str,
        target_subject_id: str,
        note: str = "",
    ) -> dict[str, Any]:
        if not crypto.is_valid_id(target_tenant_uid) or not crypto.is_valid_id(target_subject_id):
            raise ValueError("invalid target_tenant_uid or target_subject_id")
        with self._exclusive_lock():
            self._prepare_device_in_lock(device_ref, principal=None, is_admin=True)
            with self._connect(write=True) as c:
                self._assert_no_pending_intent_in_tx(c, device_ref)
                now = self.now()
                dev = c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone()
                if dev is None:
                    raise ValueError(f"device_ref not found: {device_ref}")
                if dev["frozen_reason"] is not None:
                    raise ValueError(f"device is frozen ({dev['frozen_reason']})")
                if dev["owner_tenant_uid"] is not None:
                    raise ValueError("device is already owned")
                if dev["owner_epoch"] != owner_epoch:
                    raise ValueError(f"owner_epoch mismatch: expected {dev['owner_epoch']}, got {owner_epoch}")
                c.execute(
                    "INSERT OR REPLACE INTO claim_authorizations "
                    "(device_ref, owner_epoch, target_tenant_uid, target_subject_id, created_at, note) "
                    "VALUES (?, ?, ?, ?, ?, ?)",
                    (device_ref, owner_epoch, target_tenant_uid, target_subject_id, now, note),
                )
        return {
            "device_ref": device_ref,
            "owner_epoch": owner_epoch,
            "target_tenant_uid": target_tenant_uid,
            "target_subject_id": target_subject_id,
        }

    def admin_record_transfer_review(
        self,
        *,
        device_ref: str,
        owner_epoch: int,
        media: str,
        note: str = "",
    ) -> dict[str, Any]:
        if media not in VALID_MEDIA:
            raise ValueError(f"media must be one of {sorted(VALID_MEDIA)}")
        with self._exclusive_lock():
            self._prepare_device_in_lock(device_ref, principal=None, is_admin=True)
            with self._connect(write=True) as c:
                self._assert_no_pending_intent_in_tx(c, device_ref)
                now = self.now()
                dev = c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone()
                if dev is None:
                    raise ValueError(f"device_ref not found: {device_ref}")
                if dev["frozen_reason"] is not None:
                    raise ValueError(f"device is frozen ({dev['frozen_reason']})")
                if dev["owner_tenant_uid"] is None:
                    raise ValueError("device is unowned")
                if dev["owner_epoch"] != owner_epoch:
                    raise ValueError(f"owner_epoch mismatch: expected {dev['owner_epoch']}, got {owner_epoch}")
                if self._active_leases_in_tx(c, device_ref):
                    raise ValueError("cannot record transfer review while usage leases are active")
                c.execute(
                    "INSERT OR REPLACE INTO transfer_reviews "
                    "(device_ref, owner_epoch, owner_tenant_uid, owner_subject_id, media, verified_at, valid, note) "
                    "VALUES (?, ?, ?, ?, ?, ?, 1, ?)",
                    (device_ref, owner_epoch, dev["owner_tenant_uid"], dev["owner_subject_id"], media, now, note),
                )
                verified_at = now
        return {
            "device_ref": device_ref,
            "owner_epoch": owner_epoch,
            "media": media,
            "verified_at": verified_at,
            "valid": True,
        }

    def admin_resolve_uncertain(
        self,
        *,
        device_ref: str,
        resolution: str,
        tenant_db: Path | None = None,
    ) -> dict[str, Any]:
        """Resolve a frozen uncertain transaction after physical verification: 'complete' or 'revert'."""
        if resolution not in ("complete", "revert"):
            raise ValueError("resolution must be 'complete' or 'revert'")
        with self._exclusive_lock():
            self._prepare_device_in_lock(device_ref, principal=None, is_admin=True)
            projection_to_sync: tuple[int, dict[str, Any]] | None = None
            with self._connect(write=True) as c:
                self._assert_no_pending_intent_in_tx(c, device_ref)
                now = self.now()
                inst_id = self._instance_id_in_tx(c)
                dev = c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone()
                if dev is None:
                    raise ValueError(f"device_ref not found: {device_ref}")
                if dev["frozen_reason"] != "uncertain":
                    raise ValueError(f"device is not frozen in uncertain state (frozen_reason={dev['frozen_reason']!r})")
                lease = c.execute(
                    "SELECT * FROM leases WHERE device_ref = ? AND status = 'uncertain' ORDER BY updated_at DESC LIMIT 1",
                    (device_ref,),
                ).fetchone()
                if lease is None:
                    raise ValueError("no uncertain lease found for device")

                if resolution == "revert":
                    c.execute("UPDATE leases SET status = 'cancelled', updated_at = ? WHERE lease_id = ?", (now, lease["lease_id"]))
                    c.execute(
                        "UPDATE devices SET frozen_reason = NULL, uncertain_request_id = NULL, updated_at = ? "
                        "WHERE device_ref = ?",
                        (now, device_ref),
                    )
                    final_status = "cancelled"
                else:
                    action = lease["action"]
                    if action in ("claim", "release"):
                        if tenant_db is None:
                            raise ValueError(f"tenant_db is required to complete uncertain {action}")
                        next_epoch = dev["owner_epoch"] + 1
                        if next_epoch > MAX_EPOCH:
                            raise ValueError("owner_epoch overflow")
                        if action == "claim":
                            c.execute(
                                "UPDATE devices SET owner_tenant_uid = ?, owner_subject_id = ?, shared_scope = 'private', "
                                " owner_epoch = ?, frozen_reason = NULL, uncertain_request_id = NULL, updated_at = ? "
                                "WHERE device_ref = ?",
                                (lease["tenant_uid"], lease["subject_id"], next_epoch, now, device_ref),
                            )
                            c.execute("DELETE FROM claim_authorizations WHERE device_ref = ?", (device_ref,))
                        else:
                            c.execute(
                                "UPDATE devices SET owner_tenant_uid = NULL, owner_subject_id = NULL, shared_scope = 'private', "
                                " owner_epoch = ?, frozen_reason = NULL, uncertain_request_id = NULL, updated_at = ? "
                                "WHERE device_ref = ?",
                                (next_epoch, now, device_ref),
                            )
                            c.execute("DELETE FROM transfer_reviews WHERE device_ref = ?", (device_ref,))
                        projection_to_sync = self._stage_projection_intent_in_tx(
                            c, inst_id, device_ref, lease["tenant_uid"], tenant_db, now,
                        )
                        c.execute("UPDATE leases SET status = 'committed', updated_at = ? WHERE lease_id = ?", (now, lease["lease_id"]))
                        final_status = "committed"
                    elif action == "board_clear":
                        if lease["previous_lease_id"]:
                            c.execute(
                                "UPDATE leases SET status = 'closed', updated_at = ? WHERE lease_id = ? AND status = 'committed'",
                                (now, lease["previous_lease_id"]),
                            )
                        c.execute("UPDATE leases SET status = 'committed', updated_at = ? WHERE lease_id = ?", (now, lease["lease_id"]))
                        c.execute(
                            "UPDATE devices SET frozen_reason = NULL, uncertain_request_id = NULL, updated_at = ? "
                            "WHERE device_ref = ?",
                            (now, device_ref),
                        )
                        final_status = "committed"
                    else:
                        c.execute("UPDATE leases SET status = 'closed', updated_at = ? WHERE lease_id = ?", (now, lease["lease_id"]))
                        c.execute(
                            "UPDATE devices SET frozen_reason = NULL, uncertain_request_id = NULL, updated_at = ? "
                            "WHERE device_ref = ?",
                            (now, device_ref),
                        )
                        final_status = "closed"

                updated_dev = c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone()
                out = {
                    "device_ref": device_ref,
                    "lease_id": lease["lease_id"],
                    "action": lease["action"],
                    "resolution": resolution,
                    "lease_status": final_status,
                    "owner_epoch": updated_dev["owner_epoch"],
                    "owner_tenant_uid": updated_dev["owner_tenant_uid"],
                    "owner_subject_id": updated_dev["owner_subject_id"],
                    "frozen_reason": updated_dev["frozen_reason"],
                }

            if projection_to_sync is not None:
                assert tenant_db is not None
                self._finish_projection(device_ref, tenant_db, projection_to_sync[0], projection_to_sync[1])
            return out

    def admin_reconcile_index(self, *, device_ref: str, owner_tenant_db: Path) -> dict[str, Any]:
        """Re-sync the owner tenant's recorder_ownership_records row from the verified instance index and unfreeze."""
        with self._exclusive_lock():
            self._reconcile_pending_projection_in_lock(
                device_ref, caller_tenant_uid=None, caller_tenant_db=owner_tenant_db, is_admin=True,
            )
            with self._connect(write=True) as c:
                self._assert_no_pending_intent_in_tx(c, device_ref)
                now = self.now()
                inst_id = self._instance_id_in_tx(c)
                dev = c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone()
                if dev is None:
                    raise ValueError(f"device_ref not found: {device_ref}")
                if dev["frozen_reason"] != "index_mismatch":
                    raise ValueError(f"device is not frozen due to index_mismatch (frozen_reason={dev['frozen_reason']!r})")
                c.execute("UPDATE devices SET frozen_reason = NULL, updated_at = ? WHERE device_ref = ?", (now, device_ref))
                target_uid = dev["owner_tenant_uid"] or ""
                rev, rec = self._stage_projection_intent_in_tx(c, inst_id, device_ref, target_uid, owner_tenant_db, now)
                updated_epoch = c.execute("SELECT owner_epoch FROM devices WHERE device_ref = ?", (device_ref,)).fetchone()["owner_epoch"]

            self._finish_projection(device_ref, owner_tenant_db, rev, rec)
            return {"device_ref": device_ref, "reconciled": True, "owner_epoch": updated_epoch}

    def admin_list_devices(self) -> list[dict[str, Any]]:
        with self._connect(write=False) as c:
            rows = c.execute("SELECT * FROM devices ORDER BY device_ref").fetchall()
            intents = {r["device_ref"] for r in c.execute("SELECT device_ref FROM projection_intents").fetchall()}
            return [
                {
                    "device_ref": r["device_ref"],
                    "family": r["family"],
                    "device_name": r["device_name"],
                    "hardware_id": r["hardware_id"],
                    "identity_level": r["identity_level"],
                    "owner_tenant_uid": r["owner_tenant_uid"],
                    "owner_subject_id": r["owner_subject_id"],
                    "shared_scope": r["shared_scope"],
                    "owner_epoch": r["owner_epoch"],
                    "min_protocol": r["min_protocol"],
                    "frozen_reason": r["frozen_reason"],
                    "uncertain_request_id": r["uncertain_request_id"],
                    "pending_projection": r["device_ref"] in intents,
                }
                for r in rows
            ]

    def admin_inspect_device(self, device_ref: str) -> dict[str, Any] | None:
        with self._connect(write=False) as c:
            r = c.execute("SELECT * FROM devices WHERE device_ref = ?", (device_ref,)).fetchone()
            if r is None:
                return None
            authz = c.execute("SELECT * FROM claim_authorizations WHERE device_ref = ?", (device_ref,)).fetchone()
            review = c.execute("SELECT * FROM transfer_reviews WHERE device_ref = ?", (device_ref,)).fetchone()
            intent = c.execute(
                "SELECT device_ref, target_tenant_uid, projection_rev, created_at FROM projection_intents WHERE device_ref = ?",
                (device_ref,),
            ).fetchone()
            leases = c.execute(
                "SELECT lease_id, action, request_id, tenant_uid, subject_id, owner_epoch, status, "
                " grant_issued, server_time, expires_at FROM leases WHERE device_ref = ? ORDER BY created_at DESC LIMIT 20",
                (device_ref,),
            ).fetchall()
            return {
                "device": {
                    "device_ref": r["device_ref"],
                    "family": r["family"],
                    "device_name": r["device_name"],
                    "hardware_id": r["hardware_id"],
                    "board_key": r["board_key_b64"],
                    "identity_level": r["identity_level"],
                    "owner_tenant_uid": r["owner_tenant_uid"],
                    "owner_subject_id": r["owner_subject_id"],
                    "shared_scope": r["shared_scope"],
                    "owner_epoch": r["owner_epoch"],
                    "min_protocol": r["min_protocol"],
                    "frozen_reason": r["frozen_reason"],
                    "uncertain_request_id": r["uncertain_request_id"],
                    "projection_rev": r["projection_rev"],
                },
                "pending_projection": dict(intent) if intent is not None else None,
                "claim_authorization": dict(authz) if authz is not None else None,
                "transfer_review": dict(review) if review is not None else None,
                "recent_leases": [dict(x) for x in leases],
            }


# --- HTTP Request Parsing & Validation (§7.2) ---

async def _parse_json_object(request: Request) -> tuple[dict[str, Any], str | None]:
    raw = await request.body()
    try:
        body = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError, ValueError):
        raise OwnershipDeny(400, "invalid_request", None) from None
    if not isinstance(body, dict):
        raise OwnershipDeny(400, "invalid_request", None)
    req_id: str | None = None
    raw_req_id = body.get("request_id")
    if isinstance(raw_req_id, str):
        try:
            crypto.b64url_decode(raw_req_id, expected_len=16)
            req_id = raw_req_id
        except crypto.WireError:
            req_id = None
    return body, req_id


def _parse_common(
    body: dict[str, Any],
    principal: Principal,
    req_id: str | None,
) -> tuple[str, str, str]:
    version = body.get("ownership_version")
    if not _strict_int(version):
        raise OwnershipDeny(400, "invalid_request", req_id)
    if version != OWNERSHIP_VERSION:
        raise OwnershipDeny(501, "unsupported_version", req_id)
    if req_id is None:
        raise OwnershipDeny(400, "invalid_request", None)

    for key in ("instance_id", "tenant_uid", "subject_id"):
        if not crypto.is_valid_id(body.get(key)):
            raise OwnershipDeny(400, "invalid_request", req_id)

    try:
        install_id = body.get("install_id")
        session_id = body.get("session_id")
        crypto.b64url_decode(install_id, expected_len=16)
        crypto.b64url_decode(session_id, expected_len=16)
    except crypto.WireError:
        raise OwnershipDeny(400, "invalid_request", req_id) from None

    if (
        body["instance_id"] != principal.instance_id
        or body["tenant_uid"] != principal.tenant_uid
        or body["subject_id"] != principal.subject_id
    ):
        raise OwnershipDeny(403, "forbidden", req_id)

    return str(install_id), str(session_id), req_id


def _parse_target(
    body: dict[str, Any],
    req_id: str,
    *,
    allow_null_ref: bool = False,
) -> tuple[str, str, str | None, str | None]:
    family = body.get("family")
    if not isinstance(family, str) or family not in VALID_FAMILIES:
        raise OwnershipDeny(400, "invalid_request", req_id)
    device_name = body.get("device_name")
    if not crypto.is_valid_device_name(family, device_name):
        raise OwnershipDeny(400, "invalid_request", req_id)
    if "device_ref" not in body or "hardware_id" not in body:
        raise OwnershipDeny(400, "invalid_request", req_id)
    device_ref = body["device_ref"]
    if device_ref is None:
        if not allow_null_ref:
            raise OwnershipDeny(400, "invalid_request", req_id)
    elif not crypto.is_valid_id(device_ref):
        raise OwnershipDeny(400, "invalid_request", req_id)
    hardware_id = body["hardware_id"]
    if hardware_id is not None:
        try:
            crypto.b64url_decode(hardware_id, expected_len=32)
        except crypto.WireError:
            raise OwnershipDeny(400, "invalid_request", req_id) from None
    return family, device_name, device_ref, hardware_id


def _parse_precondition(body: dict[str, Any], req_id: str) -> tuple[str, str, str, str | None, int]:
    family, device_name, device_ref, hardware_id = _parse_target(body, req_id, allow_null_ref=False)
    epoch = body.get("owner_epoch")
    if not _strict_int(epoch) or not 0 <= epoch <= MAX_EPOCH:
        raise OwnershipDeny(400, "invalid_request", req_id)
    assert device_ref is not None
    return family, device_name, device_ref, hardware_id, epoch


def _parse_lease_ref(body: dict[str, Any], req_id: str) -> tuple[str, str, str, str | None, int, str, str]:
    family, device_name, device_ref, hardware_id, epoch = _parse_precondition(body, req_id)
    lease_id = body.get("lease_id")
    action = body.get("action")
    if not isinstance(action, str) or action not in crypto.VALID_ACTIONS:
        raise OwnershipDeny(400, "invalid_request", req_id)
    try:
        crypto.b64url_decode(lease_id, expected_len=16)
    except crypto.WireError:
        raise OwnershipDeny(400, "invalid_request", req_id) from None
    return family, device_name, device_ref, hardware_id, epoch, str(lease_id), action


async def _dispatch_op(request: Request, handler: Callable[[OwnershipStore, Principal, dict[str, Any], str, str, str], dict[str, Any]]) -> JSONResponse:
    app_state = getattr(request.app, "state", None)
    db_path = resolve_db_path(app_state)
    store = OwnershipStore(db_path, app_state=app_state)
    req_id: str | None = None
    try:
        # Run synchronous DB-backed principal resolution off the ASGI event loop (P2-1).
        principal = await anyio.to_thread.run_sync(
            lambda: resolve_principal(request, store, require_bearer=True),
            limiter=threads.DB,
        )
        assert principal is not None
        body, req_id = await _parse_json_object(request)
        install_id, session_id, valid_req_id = _parse_common(body, principal, req_id)
        req_id = valid_req_id
        payload = await anyio.to_thread.run_sync(
            lambda: handler(store, principal, body, install_id, session_id, valid_req_id),
            limiter=threads.DB,
        )
        return _ok_response(payload)
    except OwnershipDeny as exc:
        return _deny_response(exc.status_code, exc.reason, exc.request_id if exc.request_id is not None else req_id)
    except (sqlite3.OperationalError, sqlite3.DatabaseError, OSError):
        log.warning("recorder_ownership storage unavailable during %s", request.url.path)
        return _deny_response(503, "unavailable", req_id)


@router.post(CERTIFICATE_ENDPOINT)
async def ownership_certificate(request: Request):
    """Issue a 100-year offline LR certificate for the authenticated tenant's phone."""
    state = request.app.state
    store = OwnershipStore(resolve_db_path(state), app_state=state)
    try:
        principal = await anyio.to_thread.run_sync(
            lambda: resolve_principal(request, store, require_bearer=True), limiter=threads.DB
        )
        if principal is None or (request.scope.get("auth") is None and not principal.tenant_obj.token):
            raise OwnershipDeny(401, "unauthenticated")
        if "use" not in principal.permissions:
            raise OwnershipDeny(403, "forbidden")
        body, _ = await _parse_json_object(request)
        if body.keys() != {"phone_pub"} or not isinstance(body["phone_pub"], str) or len(body["phone_pub"]) != 43:
            raise OwnershipDeny(400, "invalid_request")
        try:
            phone_pub = crypto.b64url_decode(body["phone_pub"], expected_len=32)
            crypto.validate_v2_public(phone_pub)
        except crypto.WireError:
            raise OwnershipDeny(400, "invalid_request") from None
        payload = await anyio.to_thread.run_sync(
            store.issue_phone_certificate, principal, phone_pub, limiter=threads.DB
        )
        return _ok_response(payload)
    except OwnershipDeny as exc:
        return _deny_response(exc.status_code, exc.reason)
    except (sqlite3.DatabaseError, OSError, ValueError):
        log.warning("recorder_ownership certificate storage unavailable")
        return _deny_response(503, "unavailable")


# --- 10 HTTP Endpoints (§7.2) ---

@router.post("/api/recorder-ownership/query")
async def ownership_query(request: Request):
    """Query recorder ownership state on this instance without mutating state or issuing a lease."""
    def run(store: OwnershipStore, principal: Principal, body: dict[str, Any], install_id: str, session_id: str, req_id: str):
        family, device_name, device_ref, hardware_id = _parse_target(body, req_id, allow_null_ref=True)
        return store.op_query(
            principal,
            request_id=req_id,
            family=family,
            device_name=device_name,
            device_ref=device_ref,
            hardware_id=hardware_id,
        )
    return await _dispatch_op(request, run)


@router.post("/api/recorder-ownership/claim")
async def ownership_claim(request: Request):
    """Reserve a claim lease for an unowned recorder with matching trusted claim authorization."""
    def run(store: OwnershipStore, principal: Principal, body: dict[str, Any], install_id: str, session_id: str, req_id: str):
        family, device_name, device_ref, hardware_id, epoch = _parse_precondition(body, req_id)
        confirmed = body.get("confirmed")
        if not _strict_bool(confirmed) or confirmed is not True:
            raise OwnershipDeny(400, "invalid_request", req_id)
        req_hash = _canonical_hash({
            "op": "claim", "session_id": session_id, "family": family, "device_name": device_name,
            "device_ref": device_ref, "hardware_id": hardware_id, "owner_epoch": epoch, "confirmed": True,
        })
        return store.op_claim(
            principal,
            install_id=install_id,
            session_id=session_id,
            request_id=req_id,
            family=family,
            device_name=device_name,
            device_ref=device_ref,
            hardware_id=hardware_id,
            owner_epoch=epoch,
            confirmed=True,
            req_hash=req_hash,
        )
    return await _dispatch_op(request, run)


@router.post("/api/recorder-ownership/share")
async def ownership_share(request: Request):
    """Atomically replace a recorder's same-tenant sharing scope when owned and idle."""
    def run(store: OwnershipStore, principal: Principal, body: dict[str, Any], install_id: str, session_id: str, req_id: str):
        family, device_name, device_ref, hardware_id, epoch = _parse_precondition(body, req_id)
        shared_scope = body.get("shared_scope")
        if not isinstance(shared_scope, str) or shared_scope not in VALID_SHARED_SCOPES:
            raise OwnershipDeny(400, "invalid_request", req_id)
        req_hash = _canonical_hash({
            "op": "share", "session_id": session_id, "family": family, "device_name": device_name,
            "device_ref": device_ref, "hardware_id": hardware_id, "owner_epoch": epoch, "shared_scope": shared_scope,
        })
        return store.op_share(
            principal,
            install_id=install_id,
            session_id=session_id,
            request_id=req_id,
            family=family,
            device_name=device_name,
            device_ref=device_ref,
            hardware_id=hardware_id,
            owner_epoch=epoch,
            shared_scope=shared_scope,
            req_hash=req_hash,
        )
    return await _dispatch_op(request, run)


@router.post("/api/recorder-ownership/lease")
async def ownership_lease(request: Request):
    """Reserve a 300-second exclusive connect, repair, or board_clear lease."""
    def run(store: OwnershipStore, principal: Principal, body: dict[str, Any], install_id: str, session_id: str, req_id: str):
        family, device_name, device_ref, hardware_id, epoch = _parse_precondition(body, req_id)
        action = body.get("action")
        if not isinstance(action, str) or action not in crypto.LEASE_REQUEST_ACTIONS:
            raise OwnershipDeny(400, "invalid_request", req_id)
        confirmed: bool | None = None
        previous_lease_id: str | None = None
        if action == "board_clear":
            raw_confirmed = body.get("confirmed")
            if not _strict_bool(raw_confirmed) or raw_confirmed is not True:
                raise OwnershipDeny(400, "invalid_request", req_id)
            confirmed = True
            raw_prev = body.get("previous_lease_id")
            try:
                crypto.b64url_decode(raw_prev, expected_len=16)
            except crypto.WireError:
                raise OwnershipDeny(400, "invalid_request", req_id) from None
            previous_lease_id = str(raw_prev)
        req_hash = _canonical_hash({
            "op": "lease", "session_id": session_id, "family": family, "device_name": device_name,
            "device_ref": device_ref, "hardware_id": hardware_id, "owner_epoch": epoch,
            "action": action, "confirmed": confirmed, "previous_lease_id": previous_lease_id,
        })
        return store.op_lease(
            principal,
            install_id=install_id,
            session_id=session_id,
            request_id=req_id,
            family=family,
            device_name=device_name,
            device_ref=device_ref,
            hardware_id=hardware_id,
            owner_epoch=epoch,
            action=action,
            confirmed=confirmed,
            previous_lease_id=previous_lease_id,
            req_hash=req_hash,
        )
    return await _dispatch_op(request, run)


@router.post("/api/recorder-ownership/renew")
async def ownership_renew(request: Request):
    """Issue a replacement 300-second renew lease for an active committed usage session."""
    def run(store: OwnershipStore, principal: Principal, body: dict[str, Any], install_id: str, session_id: str, req_id: str):
        family, device_name, device_ref, hardware_id, epoch = _parse_precondition(body, req_id)
        prev_id = body.get("lease_id")
        try:
            crypto.b64url_decode(prev_id, expected_len=16)
        except crypto.WireError:
            raise OwnershipDeny(400, "invalid_request", req_id) from None
        req_hash = _canonical_hash({
            "op": "renew", "session_id": session_id, "family": family, "device_name": device_name,
            "device_ref": device_ref, "hardware_id": hardware_id, "owner_epoch": epoch, "lease_id": prev_id,
        })
        return store.op_renew(
            principal,
            install_id=install_id,
            session_id=session_id,
            request_id=req_id,
            family=family,
            device_name=device_name,
            device_ref=device_ref,
            hardware_id=hardware_id,
            owner_epoch=epoch,
            previous_lease_id=str(prev_id),
            req_hash=req_hash,
        )
    return await _dispatch_op(request, run)


@router.post("/api/recorder-ownership/release")
async def ownership_release(request: Request):
    """Reserve a release lease after trusted media cleanup verification and idle checks."""
    def run(store: OwnershipStore, principal: Principal, body: dict[str, Any], install_id: str, session_id: str, req_id: str):
        family, device_name, device_ref, hardware_id, epoch = _parse_precondition(body, req_id)
        confirmed = body.get("confirmed")
        if not _strict_bool(confirmed) or confirmed is not True:
            raise OwnershipDeny(400, "invalid_request", req_id)
        media = body.get("media")
        if not isinstance(media, str) or media not in VALID_MEDIA:
            raise OwnershipDeny(400, "invalid_request", req_id)
        req_hash = _canonical_hash({
            "op": "release", "session_id": session_id, "family": family, "device_name": device_name,
            "device_ref": device_ref, "hardware_id": hardware_id, "owner_epoch": epoch,
            "confirmed": True, "media": media,
        })
        return store.op_release(
            principal,
            install_id=install_id,
            session_id=session_id,
            request_id=req_id,
            family=family,
            device_name=device_name,
            device_ref=device_ref,
            hardware_id=hardware_id,
            owner_epoch=epoch,
            confirmed=True,
            media=media,
            req_hash=req_hash,
        )
    return await _dispatch_op(request, run)


@router.post("/api/recorder-ownership/grant")
async def ownership_grant(request: Request):
    """Verify managed LR HELLO + CHALLENGE and sign a single-use §9 GRANT with board_key."""
    def run(store: OwnershipStore, principal: Principal, body: dict[str, Any], install_id: str, session_id: str, req_id: str):
        family, device_name, device_ref, hardware_id, epoch, lease_id, action = _parse_lease_ref(body, req_id)
        raw_hello = body.get("hello")
        raw_challenge = body.get("challenge")
        try:
            hello_bytes = crypto.b64url_decode(raw_hello)
            challenge_bytes = crypto.b64url_decode(raw_challenge)
        except crypto.WireError:
            raise OwnershipDeny(400, "invalid_request", req_id) from None
        req_hash = _canonical_hash({
            "op": "grant", "session_id": session_id, "family": family, "device_name": device_name,
            "device_ref": device_ref, "hardware_id": hardware_id, "owner_epoch": epoch,
            "lease_id": lease_id, "action": action, "hello": raw_hello, "challenge": raw_challenge,
        })
        return store.op_grant(
            principal,
            install_id=install_id,
            session_id=session_id,
            request_id=req_id,
            family=family,
            device_name=device_name,
            device_ref=device_ref,
            hardware_id=hardware_id,
            owner_epoch=epoch,
            lease_id=lease_id,
            action=action,
            hello_bytes=hello_bytes,
            challenge_bytes=challenge_bytes,
            req_hash=req_hash,
        )
    return await _dispatch_op(request, run)


@router.post("/api/recorder-ownership/commit")
async def ownership_commit(request: Request):
    """Commit, cancel, or freeze as uncertain a previously permitted ownership lease."""
    def run(store: OwnershipStore, principal: Principal, body: dict[str, Any], install_id: str, session_id: str, req_id: str):
        family, device_name, device_ref, hardware_id, epoch, lease_id, action = _parse_lease_ref(body, req_id)
        outcome = body.get("outcome")
        if not isinstance(outcome, str) or outcome not in VALID_OUTCOMES:
            raise OwnershipDeny(400, "invalid_request", req_id)
        raw_result = body.get("result")
        result_bytes: bytes | None = None
        if raw_result is not None:
            try:
                result_bytes = crypto.b64url_decode(raw_result)
            except crypto.WireError:
                raise OwnershipDeny(400, "invalid_request", req_id) from None
        req_hash = _canonical_hash({
            "op": "commit", "session_id": session_id, "family": family, "device_name": device_name,
            "device_ref": device_ref, "hardware_id": hardware_id, "owner_epoch": epoch,
            "lease_id": lease_id, "action": action, "outcome": outcome, "result": raw_result,
        })
        return store.op_commit(
            principal,
            install_id=install_id,
            session_id=session_id,
            request_id=req_id,
            family=family,
            device_name=device_name,
            device_ref=device_ref,
            hardware_id=hardware_id,
            owner_epoch=epoch,
            lease_id=lease_id,
            action=action,
            outcome=outcome,
            result_bytes=result_bytes,
            req_hash=req_hash,
        )
    return await _dispatch_op(request, run)


@router.post("/api/recorder-ownership/result")
async def ownership_result(request: Request):
    """Inspect the current status and view of a prior lease request without transferring the lease."""
    def run(store: OwnershipStore, principal: Principal, body: dict[str, Any], install_id: str, session_id: str, req_id: str):
        return store.op_result(principal, install_id=install_id, request_id=req_id)
    return await _dispatch_op(request, run)


@router.post("/api/recorder-ownership/close")
async def ownership_close(request: Request):
    """Release an active usage lease cleanly while preserving pairing and ownership."""
    def run(store: OwnershipStore, principal: Principal, body: dict[str, Any], install_id: str, session_id: str, req_id: str):
        family, device_name, device_ref, hardware_id, epoch, lease_id, action = _parse_lease_ref(body, req_id)
        req_hash = _canonical_hash({
            "op": "close", "session_id": session_id, "family": family, "device_name": device_name,
            "device_ref": device_ref, "hardware_id": hardware_id, "owner_epoch": epoch,
            "lease_id": lease_id, "action": action,
        })
        return store.op_close(
            principal,
            install_id=install_id,
            session_id=session_id,
            request_id=req_id,
            family=family,
            device_name=device_name,
            device_ref=device_ref,
            hardware_id=hardware_id,
            owner_epoch=epoch,
            lease_id=lease_id,
            action=action,
            req_hash=req_hash,
        )
    return await _dispatch_op(request, run)


# --- Trusted Local Admin CLI (`alldayrec ownership <subcommand>`) ---

def _cli_store(args: argparse.Namespace) -> OwnershipStore:
    db_path = Path(args.db) if getattr(args, "db", None) else resolve_db_path()
    return OwnershipStore(db_path)


def cli(argv: list[str] | None = None) -> int:
    """Trusted local operator CLI for recorder ownership administration."""
    ap = argparse.ArgumentParser(prog="alldayrec ownership", description="Trusted local recorder ownership administration.")
    ap.add_argument("--db", help="Path to recorder_ownership.db (defaults to DATA_DIR/recorder_ownership.db)")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_issuer = sub.add_parser("init-issuer", help="Generate or show the instance Ed25519 issuer public key.")
    p_issuer.add_argument("--overwrite", action="store_true", help="Rotate/overwrite existing issuer key file.")

    p_legacy = sub.add_parser("init-legacy", help="Register an unowned legacy LR or D3200 recorder after physical verification.")
    p_legacy.add_argument("--family", required=True, choices=("lr", "bean"))
    p_legacy.add_argument("--device-name", required=True)
    p_legacy.add_argument("--device-ref")
    p_legacy.add_argument("--authorize-tenant-uid")
    p_legacy.add_argument("--authorize-subject-id")
    p_legacy.add_argument("--note", default="")

    p_managed = sub.add_parser("init-managed", help="Register a managed LR board or upgrade a legacy LR board in place.")
    p_managed.add_argument("--device-name", required=True)
    p_managed.add_argument("--board-key", required=True, help="32-byte Ed25519 public key (unpadded Base64url)")
    p_managed.add_argument("--device-ref")
    p_managed.add_argument("--owner-epoch", type=int, default=0)
    p_managed.add_argument("--upgrade-device-ref")
    p_managed.add_argument("--owner-tenant-db", help="Owner tenant live.db path when upgrading an owned device")
    p_managed.add_argument("--authorize-tenant-uid")
    p_managed.add_argument("--authorize-subject-id")
    p_managed.add_argument("--note", default="")

    p_auth = sub.add_parser("authorize-claim", help="Register a one-time claim authorization for an unowned device.")
    p_auth.add_argument("--device-ref", required=True)
    p_auth.add_argument("--owner-epoch", type=int, required=True)
    p_auth.add_argument("--tenant-uid", required=True)
    p_auth.add_argument("--subject-id", required=True)
    p_auth.add_argument("--note", default="")

    p_review = sub.add_parser("record-transfer-review", help="Record verified media cleanup/replacement before release.")
    p_review.add_argument("--device-ref", required=True)
    p_review.add_argument("--owner-epoch", type=int, required=True)
    p_review.add_argument("--media", required=True, choices=("cleared", "replaced"))
    p_review.add_argument("--note", default="")

    p_resolve = sub.add_parser("resolve-uncertain", help="Resolve a frozen uncertain transaction after physical verification.")
    p_resolve.add_argument("--device-ref", required=True)
    p_resolve.add_argument("--resolution", required=True, choices=("complete", "revert"))
    p_resolve.add_argument("--tenant-db", help="Tenant live.db path when completing an uncertain claim or release")

    p_reconcile = sub.add_parser("reconcile-index", help="Re-sync tenant record from verified instance index and unfreeze.")
    p_reconcile.add_argument("--device-ref", required=True)
    p_reconcile.add_argument("--owner-tenant-db", required=True)

    sub.add_parser("list", help="List all devices in the instance ownership index.")

    p_inspect = sub.add_parser("inspect", help="Inspect one device, authorizations, transfer review, and recent leases.")
    p_inspect.add_argument("--device-ref", required=True)

    args = ap.parse_args(argv)
    store = _cli_store(args)
    try:
        if args.cmd == "init-issuer":
            out = store.admin_init_issuer(overwrite=args.overwrite)
        elif args.cmd == "init-legacy":
            out = store.admin_init_legacy(
                family=args.family,
                device_name=args.device_name,
                device_ref=args.device_ref,
                authorize_tenant_uid=args.authorize_tenant_uid,
                authorize_subject_id=args.authorize_subject_id,
                note=args.note,
            )
        elif args.cmd == "init-managed":
            out = store.admin_init_managed(
                device_name=args.device_name,
                board_key_b64=args.board_key,
                device_ref=args.device_ref,
                owner_epoch=args.owner_epoch,
                upgrade_device_ref=args.upgrade_device_ref,
                owner_tenant_db=Path(args.owner_tenant_db) if args.owner_tenant_db else None,
                authorize_tenant_uid=args.authorize_tenant_uid,
                authorize_subject_id=args.authorize_subject_id,
                note=args.note,
            )
        elif args.cmd == "authorize-claim":
            out = store.admin_authorize_claim(
                device_ref=args.device_ref,
                owner_epoch=args.owner_epoch,
                target_tenant_uid=args.tenant_uid,
                target_subject_id=args.subject_id,
                note=args.note,
            )
        elif args.cmd == "record-transfer-review":
            out = store.admin_record_transfer_review(
                device_ref=args.device_ref,
                owner_epoch=args.owner_epoch,
                media=args.media,
                note=args.note,
            )
        elif args.cmd == "resolve-uncertain":
            out = store.admin_resolve_uncertain(
                device_ref=args.device_ref,
                resolution=args.resolution,
                tenant_db=Path(args.tenant_db) if args.tenant_db else None,
            )
        elif args.cmd == "reconcile-index":
            out = store.admin_reconcile_index(
                device_ref=args.device_ref,
                owner_tenant_db=Path(args.owner_tenant_db),
            )
        elif args.cmd == "list":
            out = {"instance_id": store.instance_id(), "devices": store.admin_list_devices()}
        elif args.cmd == "inspect":
            out = store.admin_inspect_device(args.device_ref)
            if out is None:
                print(json.dumps({"error": "device_not_found"}, ensure_ascii=False), file=sys.stderr)
                return 1
        else:
            return 2
    except (ValueError, PermissionError, FileNotFoundError, crypto.WireError, sqlite3.Error, OSError) as exc:
        print(json.dumps({"error": str(exc)}, ensure_ascii=False), file=sys.stderr)
        return 1

    print(json.dumps(out, indent=2, ensure_ascii=False))
    return 0
