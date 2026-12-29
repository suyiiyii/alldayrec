"""Physical voiceprint vault, pluggable policy gate, one-click biometric wipe, and Omi-style clip selector.

Design invariants:
- Pure-text contact metadata lives in `contacts` (zero biometrics); biometric vectors live exclusively in
  `voiceprint_vault` keyed by `model_version` (locked to ReDimNet2 B6: `redimnet2-b6`).
- `voiceprint_vault` enforces at most one active vote per `(name, role, model_version, source_conv_id)` so a
  long conversation never biases a person's mean voiceprint, and `retract_conversation(conv_id)` hooks into
  `db.on_conversation_deleted` to precisely retract votes and recompute affected speakers when a conversation
  is hard-deleted.
- `clear_voiceprints()` (`DELETE /api/voiceprints`) atomically purges all biometric tables (`voiceprint_vault`,
  `voices`, `apart`, `seg_emb`, `enrolled`, `people`, `people_samples`) plus `owner-redimnet2.npz` and all local
  `voices.clip` files while leaving `contacts`, conversations, summaries, todos, and text profiles intact.
- `VoiceprintPolicyProvider` is a generic, commercial-agnostic hook (default: allow all for self-hosted) that
  external deployments can install to gate cross-day voiceprint reads/writes, remote `/embed` calls, tiering,
  and retention policies without hardcoding commercial logic in the public repository.
"""
from collections.abc import Mapping
from contextlib import ExitStack
from contextvars import ContextVar
from dataclasses import dataclass
import datetime as dt
import json
import logging
from pathlib import Path
import re
import threading
from typing import Any, Protocol, runtime_checkable

from fastapi import APIRouter, FastAPI
import numpy as np

from alldayrec import db, tenant
from alldayrec.core import all_conversations, conversation_rows, owner_npz, state
from alldayrec.tenant import T

log = logging.getLogger("live")

MODEL_VERSION = "redimnet2-b6"
VALID_ROLES = ("owner", "other", "ignored")
VALID_LEARNING_STATES = ("disabled", "geo_blocked", "collecting", "ready_to_confirm", "active")
IGNORE_MATCH_TH = 0.70

_ANON_RE = re.compile(r"S(\d+|\?)")

# Per-request headers and peer client IP propagated from ASGI middleware so policy providers can verify edge headers.
request_headers: ContextVar[Mapping[str, str] | None] = ContextVar("voiceprint_request_headers", default=None)
request_client_ip: ContextVar[str | None] = ContextVar("voiceprint_request_client_ip", default=None)

_policy_lock = threading.RLock()
_policy_provider: "VoiceprintPolicyProvider | None" = None


@dataclass(frozen=True)
class VoiceprintPolicyDecision:
    """Result of evaluating a VoiceprintPolicyProvider for a tenant/request."""

    allowed: bool = True
    enabled: bool = True
    geo_blocked: bool = False
    allow_other: bool = True
    reason: str = "default"
    expires_at: str | None = None
    policy_url: str | None = None


@runtime_checkable
class VoiceprintPolicyProvider(Protocol):
    """Pluggable policy gate for cross-day voiceprint storage, remote `/embed`, and tiering."""

    def evaluate(
        self,
        tenant_id: str,
        headers: Mapping[str, str] | None = None,
        *,
        client_ip: str | None = None,
    ) -> VoiceprintPolicyDecision:
        ...

    def on_voiceprints_cleared(self, tenant_id: str) -> None:
        ...

    def is_public_path(self, scope: Mapping[str, Any]) -> bool:
        ...

    def router(self) -> APIRouter | None:
        ...


class AllowAllVoiceprintPolicy:
    """Default self-hosted policy: all voiceprint operations allowed with no regional restrictions."""

    def evaluate(
        self,
        tenant_id: str,
        headers: Mapping[str, str] | None = None,
        *,
        client_ip: str | None = None,
    ) -> VoiceprintPolicyDecision:
        return VoiceprintPolicyDecision(
            allowed=True,
            enabled=True,
            geo_blocked=False,
            allow_other=True,
            reason="default",
        )

    def on_voiceprints_cleared(self, tenant_id: str) -> None:
        return None

    def is_public_path(self, scope: Mapping[str, Any]) -> bool:
        return False

    def router(self) -> APIRouter | None:
        return None


_DEFAULT_POLICY = AllowAllVoiceprintPolicy()


def get_policy_provider() -> VoiceprintPolicyProvider:
    with _policy_lock:
        return _policy_provider if _policy_provider is not None else _DEFAULT_POLICY


def set_policy_provider(provider: VoiceprintPolicyProvider | None) -> VoiceprintPolicyProvider | None:
    global _policy_provider
    with _policy_lock:
        previous = _policy_provider
        _policy_provider = provider
        return previous


def install_policy_provider(
    app: FastAPI,
    provider: VoiceprintPolicyProvider,
) -> tuple[VoiceprintPolicyProvider | None, list]:
    """Register ``provider`` and mount its optional FastAPI router onto ``app``."""
    previous = set_policy_provider(provider)
    added: list = []
    router_fn = getattr(provider, "router", None)
    r = router_fn() if callable(router_fn) else None
    if r is not None:
        before = len(app.router.routes)
        try:
            app.include_router(r)
        except Exception:
            set_policy_provider(previous)
            raise
        added = list(app.router.routes[before:])
    return previous, added


def uninstall_policy_provider(app: FastAPI, handle: tuple[VoiceprintPolicyProvider | None, list]) -> None:
    """Reverse ``install_policy_provider``: unmount routes and restore the prior provider."""
    previous, added = handle
    if added:
        added_ids = {id(route) for route in added}
        app.router.routes[:] = [route for route in app.router.routes if id(route) not in added_ids]
    set_policy_provider(previous)


def evaluate_policy(
    headers: Mapping[str, str] | None = None,
    *,
    tenant_id: str | None = None,
    client_ip: str | None = None,
) -> VoiceprintPolicyDecision:
    """Evaluate the active VoiceprintPolicyProvider for the current (or given) tenant."""
    provider = get_policy_provider()
    if tenant_id is None:
        t = tenant.current.get(None)
        if t is None:
            return _DEFAULT_POLICY.evaluate("", headers)
        tenant_id = t.id
    eff_headers = headers if headers is not None else request_headers.get(None)
    eff_ip = client_ip if client_ip is not None else request_client_ip.get(None)
    try:
        return provider.evaluate(tenant_id, eff_headers, client_ip=eff_ip)
    except TypeError:
        return provider.evaluate(tenant_id, eff_headers)


def policy_allows_embed(headers: Mapping[str, str] | None = None) -> bool:
    """True when remote/local cross-day voiceprint embedding is permitted for the active tenant."""
    if tenant.current.get(None) is None:
        return True
    d = evaluate_policy(headers)
    return bool(d.allowed and d.enabled and not d.geo_blocked)


def policy_allows_vault(headers: Mapping[str, str] | None = None) -> bool:
    """True when reading/writing `voiceprint_vault` is permitted for the active tenant."""
    return policy_allows_embed(headers)


def _utc_now(now: dt.datetime | None = None) -> dt.datetime:
    if now is None:
        return dt.datetime.now(dt.timezone.utc)
    if now.tzinfo is None:
        return now.replace(tzinfo=dt.timezone.utc)
    return now.astimezone(dt.timezone.utc)


def _iso_utc(ts: dt.datetime) -> str:
    return _utc_now(ts).isoformat(timespec="seconds").replace("+00:00", "Z")


def _parse_iso(s: str | None) -> dt.datetime | None:
    if not s:
        return None
    try:
        raw = s[:-1] + "+00:00" if s.endswith("Z") else s
        parsed = dt.datetime.fromisoformat(raw)
        if parsed.tzinfo is None:
            return parsed.replace(tzinfo=dt.timezone.utc)
        return parsed.astimezone(dt.timezone.utc)
    except (TypeError, ValueError):
        return None


def _unit_f32(v) -> np.ndarray:
    arr = np.asarray(v, dtype=np.float64).reshape(-1)
    norm = float(np.linalg.norm(arr))
    if norm <= 0 or not np.isfinite(norm):
        raise ValueError("embedding must be a finite non-zero vector")
    return (arr / norm).astype(np.float32)


def pack_f16(v) -> bytes:
    """Unit-normalize a voiceprint and pack as float16 bytes."""
    return db.blob_f16(_unit_f32(v))


def unpack_f16(b: bytes | None) -> np.ndarray | None:
    """Unpack float16 bytes back into a float32 unit vector."""
    v = db.vec_f16(b)
    if v is None or not len(v):
        return None
    norm = float(np.linalg.norm(v))
    return (v / norm).astype(np.float32) if norm > 0 else v


def _is_expired(expires_at: str | None, now_dt: dt.datetime) -> bool:
    if not expires_at:
        return False
    exp = _parse_iso(expires_at)
    return exp is not None and exp <= now_dt


# ---------------------------------------------------------------------------
# Voiceprint vault CRUD (1-vote-per-conversation & policy-gated)
# ---------------------------------------------------------------------------

def upsert_vote(
    t,
    *,
    name: str | None,
    role: str,
    embedding,
    source_conv_id: str | None = None,
    model_version: str = MODEL_VERSION,
    quality_score: float = 1.0,
    contact_id: str | None = None,
    expires_at: str | None = None,
    now: dt.datetime | None = None,
    bypass_policy: bool = False,
) -> int | None:
    """Insert or update a single voiceprint vote in `voiceprint_vault`.

    Enforces:
    - Policy gate: skips write and returns None when voiceprint writes are blocked.
    - One vote per `(name, role, model_version, source_conv_id)` for `owner`/`other` roles so a single
      long conversation contributes exactly one vote to the pool.
    - Physical separation: ensures pure-text `contacts` entry exists for named speakers.
    """
    if role not in VALID_ROLES:
        raise ValueError(f"invalid voiceprint role: {role!r}")
    if not bypass_policy:
        decision = evaluate_policy()
        if not (decision.allowed and decision.enabled and not decision.geo_blocked):
            return None
        if role == "other" and not decision.allow_other:
            return None
        if expires_at is None and decision.expires_at is not None:
            expires_at = decision.expires_at

    now_dt = _utc_now(now)
    now_iso = _iso_utc(now_dt)
    vec_u = _unit_f32(embedding)
    emb_blob = db.blob_f16(vec_u)
    clean_name = (name or "").strip() or None
    conv_id = db.resolve_conversation(source_conv_id) if source_conv_id else None

    if role != "ignored" and clean_name and not _ANON_RE.fullmatch(clean_name):
        if contact_id is None:
            contact_id = db.ensure_contact(t, clean_name, now=now_iso)

    if role in ("owner", "other") and conv_id is not None:
        existing = t.execute(
            "SELECT id, embedding_f16, quality_score FROM voiceprint_vault "
            "WHERE COALESCE(name, '') = ? AND role = ? AND model_version = ? AND source_conv_id = ? LIMIT 1",
            (clean_name or "", role, model_version, conv_id),
        ).fetchone()
        if existing is not None:
            old_v = unpack_f16(existing[1])
            old_q = float(existing[2] or 1.0)
            new_q = max(0.01, float(quality_score))
            if old_v is not None and len(old_v) == len(vec_u):
                merged = _unit_f32(old_v * old_q + vec_u * new_q)
                emb_blob = db.blob_f16(merged)
                merged_q = round(max(old_q, new_q), 4)
            else:
                merged_q = round(new_q, 4)
            t.execute(
                "UPDATE voiceprint_vault SET contact_id = COALESCE(?, contact_id), embedding_f16 = ?, "
                "quality_score = ?, expires_at = COALESCE(?, expires_at), last_matched_at = ? WHERE id = ?",
                (contact_id, emb_blob, merged_q, expires_at, now_iso, existing[0]),
            )
            return int(existing[0])

    cur = t.execute(
        "INSERT INTO voiceprint_vault "
        "(contact_id, name, role, model_version, embedding_f16, source_conv_id, quality_score, created_at, expires_at, last_matched_at) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        (
            contact_id,
            clean_name,
            role,
            model_version,
            emb_blob,
            conv_id,
            round(float(quality_score), 4),
            now_iso,
            expires_at,
            now_iso,
        ),
    )
    return int(cur.lastrowid)


def record_ignored(
    t,
    *,
    embedding,
    source_conv_id: str | None = None,
    label: str | None = None,
    reason: str = "",
    model_version: str = MODEL_VERSION,
    expires_at: str | None = None,
    now: dt.datetime | None = None,
) -> int | None:
    """Record a `not_a_person` voiceprint (`role=ignored`) so recurring non-contact voices stop popping cards."""
    decision = evaluate_policy()
    if not (decision.allowed and decision.enabled and not decision.geo_blocked):
        return None
    if expires_at is None and decision.expires_at is not None:
        expires_at = decision.expires_at

    conv_id = db.resolve_conversation(source_conv_id) if source_conv_id else None
    tag = f"{conv_id}|{label}" if (conv_id and label) else (label or reason or "ignored")
    now_iso = _iso_utc(_utc_now(now))
    emb_blob = pack_f16(embedding)

    if conv_id and label:
        existing = t.execute(
            "SELECT id FROM voiceprint_vault WHERE role = 'ignored' AND model_version = ? "
            "AND source_conv_id = ? AND name = ? LIMIT 1",
            (model_version, conv_id, tag),
        ).fetchone()
        if existing is not None:
            t.execute(
                "UPDATE voiceprint_vault SET embedding_f16 = ?, last_matched_at = ?, "
                "expires_at = COALESCE(?, expires_at) WHERE id = ?",
                (emb_blob, now_iso, expires_at, existing[0]),
            )
            return int(existing[0])

    cur = t.execute(
        "INSERT INTO voiceprint_vault "
        "(contact_id, name, role, model_version, embedding_f16, source_conv_id, quality_score, created_at, expires_at, last_matched_at) "
        "VALUES (NULL, ?, 'ignored', ?, ?, ?, 1.0, ?, ?, ?)",
        (tag, model_version, emb_blob, conv_id, now_iso, expires_at, now_iso),
    )
    return int(cur.lastrowid)


def list_vault(
    role: str | None = None,
    *,
    model_version: str = MODEL_VERSION,
    include_expired: bool = False,
    now: dt.datetime | None = None,
    bypass_policy: bool = False,
) -> list[dict]:
    """Read voiceprint rows from `voiceprint_vault`. Returns empty list when policy blocks access."""
    if not bypass_policy and not policy_allows_vault():
        return []
    now_dt = _utc_now(now)
    q = "SELECT id, contact_id, name, role, model_version, embedding_f16, source_conv_id, quality_score, created_at, expires_at, last_matched_at FROM voiceprint_vault WHERE model_version = ?"
    args: list[Any] = [model_version]
    if role is not None:
        q += " AND role = ?"
        args.append(role)
    q += " ORDER BY id ASC"
    out = []
    for r in db.conn().execute(q, args).fetchall():
        if not include_expired and _is_expired(r[9], now_dt):
            continue
        out.append({
            "id": r[0],
            "contact_id": r[1],
            "name": r[2],
            "role": r[3],
            "model_version": r[4],
            "embedding": unpack_f16(r[5]),
            "source_conv_id": r[6],
            "quality_score": r[7],
            "created_at": r[8],
            "expires_at": r[9],
            "last_matched_at": r[10],
        })
    return out


def vault_pool_mean(
    name: str,
    *,
    role: str = "other",
    model_version: str = MODEL_VERSION,
    now: dt.datetime | None = None,
    conn=None,
) -> tuple[int, np.ndarray] | None:
    """Compute the equal-weighted (1-vote-per-conversation) unit mean for `name` in `voiceprint_vault`."""
    c = conn or db.conn()
    now_dt = _utc_now(now)
    rows = c.execute(
        "SELECT embedding_f16, source_conv_id, expires_at FROM voiceprint_vault "
        "WHERE name = ? AND role = ? AND model_version = ?",
        (name, role, model_version),
    ).fetchall()
    by_conv: dict[str, list[np.ndarray]] = {}
    legacy: list[np.ndarray] = []
    for emb_b, scid, exp in rows:
        if _is_expired(exp, now_dt):
            continue
        v = unpack_f16(emb_b)
        if v is None:
            continue
        if scid:
            by_conv.setdefault(scid, []).append(v)
        else:
            legacy.append(v)
    votes = [_unit_f32(np.mean(vs, axis=0)) for vs in by_conv.values()] + legacy
    if not votes:
        return None
    return len(votes), _unit_f32(np.mean(votes, axis=0))


def is_ignored_voice(
    conv_id: str | None = None,
    label: str | None = None,
    embedding=None,
    *,
    model_version: str = MODEL_VERSION,
    threshold: float = IGNORE_MATCH_TH,
    now: dt.datetime | None = None,
) -> bool:
    """Return True if `(conv_id, label)` or `embedding` matches an entry in the `not_a_person` ignore list."""
    ignored_rows = list_vault("ignored", model_version=model_version, now=now, bypass_policy=True)
    if not ignored_rows:
        return False
    key = f"{conv_id}|{label}" if (conv_id and label) else None
    vec_u = _unit_f32(embedding) if embedding is not None else None
    for row in ignored_rows:
        if key and row["name"] == key:
            return True
        if conv_id and label and row["source_conv_id"] == conv_id and row["name"] == label:
            return True
        if vec_u is not None and row["embedding"] is not None and len(row["embedding"]) == len(vec_u):
            if float(np.dot(vec_u, row["embedding"])) >= threshold:
                return True
    return False


def touch_matched(
    vault_ids: list[int],
    *,
    now: dt.datetime | None = None,
    inactivity_days: int | None = None,
    hard_cap_days: int | None = None,
) -> int:
    """Update `last_matched_at` (and optionally slide `expires_at` up to `created_at + hard_cap_days`)."""
    if not vault_ids:
        return 0
    now_dt = _utc_now(now)
    now_iso = _iso_utc(now_dt)
    updated = 0
    with db.tx() as t:
        for vid in vault_ids:
            row = t.execute("SELECT created_at, expires_at FROM voiceprint_vault WHERE id = ?", (vid,)).fetchone()
            if row is None:
                continue
            new_exp = row[1]
            if inactivity_days is not None:
                inact_exp = now_dt + dt.timedelta(days=inactivity_days)
                if hard_cap_days is not None:
                    created_dt = _parse_iso(row[0]) or now_dt
                    cap_exp = created_dt + dt.timedelta(days=hard_cap_days)
                    new_exp = _iso_utc(min(inact_exp, cap_exp))
                else:
                    new_exp = _iso_utc(inact_exp)
            t.execute(
                "UPDATE voiceprint_vault SET last_matched_at = ?, expires_at = ? WHERE id = ?",
                (now_iso, new_exp, vid),
            )
            updated += 1
    return updated


def _reconcile_affected_speakers(
    t,
    affected_other: set[str],
    affected_owner: bool,
    *,
    now: dt.datetime | None = None,
) -> tuple[set[str], bool]:
    """Recompute legacy `people`/`people_samples` and `owner` centroids after vault rows are removed."""
    from alldayrec import bank

    sync_names: set[str] = set()
    for name in sorted(affected_other):
        enrolled_rows = t.execute("SELECT n, e FROM enrolled WHERE name = ?", (name,)).fetchall()
        if enrolled_rows:
            bank.recompute(t, name)
            sync_names.add(name)
        else:
            pooled = vault_pool_mean(name, role="other", now=now, conn=t)
            t.execute("DELETE FROM people_samples WHERE name = ?", (name,))
            if pooled is not None:
                n_votes, mean_v = pooled
                t.execute("INSERT OR REPLACE INTO people VALUES (?, ?, ?)", (name, n_votes, db.blob(mean_v)))
            else:
                t.execute("DELETE FROM people WHERE name = ?", (name,))
            sync_names.add(name)

    owner_recomputed = False
    if affected_owner:
        owner_recomputed = True
    return sync_names, owner_recomputed


def _sync_owner_from_vault_or_clear(now: dt.datetime | None = None) -> None:
    """Rebuild `owner-redimnet2.npz` and in-memory `T().owner`/`T().dias` banks from remaining `owner` vault rows."""
    from alldayrec.bank import save_owner

    with db.tx():
        remaining = list_vault("owner", now=now, bypass_policy=True)
        if remaining:
            bank_dict = {
                "vault-" + str(r["id"]): r["embedding"].astype(np.float32)
                for r in remaining
                if r["embedding"] is not None
            }
            save_owner(bank_dict)
        else:
            save_owner({})
        for dia in T().dias:
            dia.set_bank(T().owner or {})


def retract_conversation(conv_id: str) -> dict:
    """Retract all voiceprint votes contributed by `conv_id` and recompute affected speaker means.

    Hooked into `db.on_conversation_deleted` so internal data cleanup
    keeps `voiceprint_vault`, `people`, `people_samples`, and owner centroids consistent.
    """
    from alldayrec import bank

    if tenant.current.get(None) is None:
        return {"conv_id": conv_id, "retracted_vault_rows": 0, "affected_names": [], "owner_recomputed": False}

    cid = db.resolve_conversation(conv_id)
    affected_other: set[str] = set()
    affected_owner = False
    retracted_vault = 0
    retracted_enrolled = 0

    with db.tx() as t:
        alias_ids = list(getattr(db._local, "deleted_conv_aliases", None) or ())
        live_aliases = db._all_alias_ids(t, cid)
        ids = list(dict.fromkeys([cid, conv_id, *live_aliases, *alias_ids]))
        ph = ",".join("?" * len(ids))
        rows = t.execute(
            f"SELECT id, name, role FROM voiceprint_vault WHERE source_conv_id IN ({ph})",
            ids,
        ).fetchall()
        for _vid, name, role in rows:
            if role == "owner":
                affected_owner = True
            elif role == "other" and name:
                affected_other.add(name)
        retracted_vault = t.execute(
            f"DELETE FROM voiceprint_vault WHERE source_conv_id IN ({ph})",
            ids,
        ).rowcount

        # If called directly outside db.delete_conversation, also retract matching enrolled ledger rows.
        for (name,) in t.execute(f"SELECT DISTINCT name FROM enrolled WHERE conv IN ({ph})", ids).fetchall():
            if name:
                affected_other.add(name)
        retracted_enrolled = t.execute(f"DELETE FROM enrolled WHERE conv IN ({ph})", ids).rowcount

        sync_names, owner_recomputed = _reconcile_affected_speakers(t, affected_other, affected_owner)

    if sync_names:
        bank.sync(*sorted(sync_names))
    if owner_recomputed:
        _sync_owner_from_vault_or_clear()
    if retracted_vault or retracted_enrolled:
        T().speakers["at"] = 0.0

    return {
        "conv_id": cid,
        "retracted_vault_rows": retracted_vault,
        "retracted_enrolled_rows": retracted_enrolled,
        "affected_names": sorted(affected_other),
        "owner_recomputed": affected_owner,
    }


def purge_expired(
    *,
    now: dt.datetime | None = None,
    inactivity_days: int | None = None,
    hard_cap_days: int | None = None,
) -> dict:
    """Purge expired voiceprints (`expires_at <= now`, inactivity window, or hard cap) and recompute affected speakers."""
    from alldayrec import bank

    now_dt = _utc_now(now)
    inact_cutoff = now_dt - dt.timedelta(days=inactivity_days) if inactivity_days is not None else None
    cap_cutoff = now_dt - dt.timedelta(days=hard_cap_days) if hard_cap_days is not None else None

    expired_ids: list[int] = []
    affected_other: set[str] = set()
    affected_owner = False
    reasons = {"expires_at": 0, "inactivity": 0, "hard_cap": 0}

    with db.tx() as t:
        rows = t.execute(
            "SELECT id, name, role, created_at, expires_at, last_matched_at FROM voiceprint_vault"
        ).fetchall()
        for vid, name, role, created_at, expires_at, last_matched_at in rows:
            reason = None
            created_dt = _parse_iso(created_at)
            matched_dt = _parse_iso(last_matched_at) or created_dt
            if _is_expired(expires_at, now_dt):
                reason = "expires_at"
            elif cap_cutoff is not None and created_dt is not None and created_dt <= cap_cutoff:
                reason = "hard_cap"
            elif inact_cutoff is not None and matched_dt is not None and matched_dt <= inact_cutoff:
                reason = "inactivity"
            if reason is not None:
                expired_ids.append(vid)
                reasons[reason] += 1
                if role == "owner":
                    affected_owner = True
                elif role == "other" and name:
                    affected_other.add(name)

        if expired_ids:
            ph = ",".join("?" * len(expired_ids))
            t.execute(f"DELETE FROM voiceprint_vault WHERE id IN ({ph})", expired_ids)
            # For contacts whose vault rows are now completely gone, also clear matching enrolled ledger rows
            # so expired biometrics do not survive in legacy bank tables.
            for name in sorted(affected_other):
                still = t.execute(
                    "SELECT 1 FROM voiceprint_vault WHERE name = ? AND role = 'other' LIMIT 1",
                    (name,),
                ).fetchone()
                if still is None:
                    t.execute("DELETE FROM enrolled WHERE name = ?", (name,))
            sync_names, owner_recomputed = _reconcile_affected_speakers(t, affected_other, affected_owner, now=now_dt)
        else:
            sync_names, owner_recomputed = set(), False

    if sync_names:
        bank.sync(*sorted(sync_names))
    if owner_recomputed:
        _sync_owner_from_vault_or_clear(now=now_dt)
    if expired_ids:
        T().speakers["at"] = 0.0

    return {
        "purged": len(expired_ids),
        "reasons": reasons,
        "affected_names": sorted(affected_other),
        "owner_recomputed": affected_owner,
    }


# ---------------------------------------------------------------------------
# One-click clear voiceprint library (`DELETE /api/voiceprints`)
# ---------------------------------------------------------------------------

def clear_generation(c=None) -> int:
    """Fence previously captured embeddings and undo snapshots after a tenant wipe."""
    return db.kv("voiceprints_clear_generation", c) or 0


def clear_voiceprints() -> dict:
    """Atomically wipe all biometric voiceprint data and local voice clips for the active tenant.

    Clears:
      - Tables: `voiceprint_vault`, `voices`, `apart`, `seg_emb`, `enrolled`, `people`, `people_samples`
      - Voiceprint-only kv keys: `selfvoice`, `voicecheck`, `me_centroids`, `voiceprint_selector`
      - Files: `owner-redimnet2.npz` (+ `.prev`, `.tmp.npz`) and every local file referenced by `voices.clip`
    Preserves intact:
      - `contacts`, `profiles`, `aliases`, `conversations`, `sentences`, `summaries`, `todo_*`,
        `stars`, `timelines`, `episodes`, `episode_members`, `name_hints`, and audio recordings.
    """
    counts: dict[str, int] = {}
    clip_names: list[str] = []

    cur_t = T()
    with ExitStack() as locks:
        with db.tx(durable=True) as t:
            # An undo may already have taken its snapshot out of memory, or be
            # waiting for background enrollment. Fence it in the same transaction.
            generation = db.bump_kv("voiceprints_clear_generation", t)
            # Preserve text contact names before clearing legacy people table
            for (pname,) in t.execute("SELECT name FROM people WHERE name != '我'").fetchall():
                if pname and not _ANON_RE.fullmatch(pname):
                    db.ensure_contact(t, pname)

            clip_names = [
                r[0]
                for r in t.execute("SELECT DISTINCT clip FROM voices WHERE clip IS NOT NULL AND clip != ''").fetchall()
                if r[0]
            ]

            for table in (
                "voiceprint_vault",
                "voices",
                "apart",
                "seg_emb",
                "enrolled",
                "people",
                "people_samples",
            ):
                counts[table] = t.execute(f"DELETE FROM {table}").rowcount

            for kv_key in ("selfvoice", "voicecheck", "me_centroids", "voiceprint_selector"):
                t.execute("DELETE FROM kv WHERE key = ?", (kv_key,))

            # The new generation becomes visible at commit. Block new file reads
            # and writes until the previous owner bank and its sidecars are gone.
            locks.enter_context(cur_t.owner_lock)

        # No SQL or external policy hooks while holding only the owner lock.
        # Reset in-memory tenant caches & diarists
        # Drop raw voice and enrollment vectors, preserving any new edits that
        # another request made after this wipe committed on the worker thread.
        for key, snapshots in list(cur_t.undo.items()):
            if any(b.get("generation", 0) < generation for b in snapshots):
                cur_t.undo.pop(key, None)
        cur_t.owner = {}
        for dia in list(cur_t.dias):
            dia.set_bank({})
            dia.people.clear()
        cur_t.speakers["at"] = 0.0
        cur_t.speakers["groups"] = None
        cur_t.speakers["vec"] = {}
        cur_t.hotwords["at"] = 0.0

        # Safely remove owner-redimnet2.npz (and sidecar .prev / .tmp.npz), refusing symlinks
        npz = owner_npz()
        owner_removed = False
        for p in (npz, npz.with_name(npz.name + ".prev"), cur_t.data / "owner-redimnet2.tmp.npz"):
            if p.is_symlink():
                log.warning("clear_voiceprints: refusing to unlink symlink %s", p)
                continue
            if p.is_file():
                try:
                    p.unlink(missing_ok=True)
                    if p == npz:
                        owner_removed = True
                except OSError as exc:
                    log.warning("clear_voiceprints: failed to delete %s: %s", p, exc)

    # Safely remove all local short clip files referenced by voices.clip (no traversal, no symlinks)
    raw_clips_dir = cur_t.data / "voices" / "clips"
    clips_dir = raw_clips_dir.resolve()
    deleted_clips: list[str] = []
    for clip in sorted(set(clip_names)):
        if Path(clip).name != clip:
            continue
        raw_target = raw_clips_dir / clip
        if raw_target.is_symlink():
            log.warning("clear_voiceprints: refusing to unlink symlink clip %s", raw_target)
            continue
        target = raw_target.resolve()
        try:
            target.relative_to(clips_dir)
        except ValueError:
            continue
        if target.is_file():
            try:
                target.unlink(missing_ok=True)
                deleted_clips.append(clip)
            except OSError as exc:
                log.warning("clear_voiceprints: failed to delete clip %s: %s", clip, exc)

    # Notify policy provider (e.g. cloud control DB can reset opt_in = 0)
    provider = get_policy_provider()
    hook = getattr(provider, "on_voiceprints_cleared", None)
    if callable(hook):
        try:
            hook(cur_t.id)
        except Exception:
            log.exception("VoiceprintPolicyProvider.on_voiceprints_cleared failed for %s", cur_t.id)

    return {
        "cleared": True,
        "counts": counts,
        "deleted_files": {
            "owner_npz": owner_removed,
            "clips": deleted_clips,
        },
    }


# ---------------------------------------------------------------------------
# Omi Slot 1: VoiceprintClipSelector (48h clean clips, daily cap <=4, 20h cooldown, skip backoff)
# ---------------------------------------------------------------------------

@dataclass(frozen=True)
class ClipSelectorPolicy:
    window_hours: float = 48.0
    min_duration_s: float = 2.0
    max_duration_s: float = 15.0
    daily_cap: int = 4
    cooldown_hours: float = 20.0
    max_backoff_hours: float = 168.0  # 7 days ceiling on repeated skips


class VoiceprintClipSelector:
    """Selects clean, non-overlapping, non-music, non-media single-speaker clips from closed conversations
    within the last 48 hours for Omi-style daily voiceprint confirmation cards.

    Enforces:
    - Closed conversations within `window_hours` (default 48h)
    - Single-speaker sentences >= 2.0s (`min_duration_s`), no cross-talk overlap with other speakers
    - Excludes `music=1` and `media_spans` (`summary.not_live`)
    - Excludes voices in the `not_a_person` ignore list (`voiceprint_vault.role=ignored`)
    - Daily cap <= 4 cards, 20h cooldown, automatic exponential backoff on consecutive skips
    """

    KV_KEY = "voiceprint_selector"

    def __init__(self, policy: ClipSelectorPolicy | None = None):
        self.policy = policy or ClipSelectorPolicy()

    def _load_state(self) -> dict:
        st = db.kv(self.KV_KEY)
        return dict(st) if isinstance(st, dict) else {}

    def _save_state(self, st: dict) -> None:
        db.put_kv(self.KV_KEY, st)

    def effective_cooldown_hours(self, consecutive_skips: int) -> float:
        skips = max(0, int(consecutive_skips))
        hours = self.policy.cooldown_hours * (2 ** min(skips, 4))
        return min(hours, self.policy.max_backoff_hours)

    def effective_daily_cap(self, consecutive_skips: int) -> int:
        skips = max(0, int(consecutive_skips))
        if skips <= 0:
            return self.policy.daily_cap
        return max(1, self.policy.daily_cap // (2 ** min(skips, 2)))

    def _normalized_state(self, now: dt.datetime) -> dict:
        st = self._load_state()
        today = _utc_now(now).date().isoformat()
        if st.get("day") != today:
            st["day"] = today
            st["daily_shown"] = 0
        st.setdefault("consecutive_skips", 0)
        st.setdefault("cooldown_until", None)
        return st

    def status(self, now: dt.datetime | None = None) -> dict:
        now_dt = _utc_now(now)
        st = self._normalized_state(now_dt)
        skips = int(st.get("consecutive_skips") or 0)
        eff_cap = self.effective_daily_cap(skips)
        eff_cd = self.effective_cooldown_hours(skips)
        cd_until = _parse_iso(st.get("cooldown_until"))
        in_cooldown = cd_until is not None and now_dt < cd_until
        daily_shown = int(st.get("daily_shown") or 0)
        remaining_today = max(0, eff_cap - daily_shown)
        return {
            "day": st["day"],
            "daily_shown": daily_shown,
            "daily_cap": self.policy.daily_cap,
            "effective_daily_cap": eff_cap,
            "remaining_today": 0 if in_cooldown else remaining_today,
            "cooldown_hours": self.policy.cooldown_hours,
            "effective_cooldown_hours": eff_cd,
            "cooldown_until": _iso_utc(cd_until) if cd_until else None,
            "in_cooldown": in_cooldown,
            "consecutive_skips": skips,
        }

    def record_shown(self, count: int = 1, *, now: dt.datetime | None = None, start_cooldown: bool = False) -> dict:
        now_dt = _utc_now(now)
        st = self._normalized_state(now_dt)
        skips = int(st.get("consecutive_skips") or 0)
        st["daily_shown"] = int(st.get("daily_shown") or 0) + max(0, int(count))
        st["last_shown_at"] = _iso_utc(now_dt)
        if start_cooldown or st["daily_shown"] >= self.effective_daily_cap(skips):
            cd_h = self.effective_cooldown_hours(skips)
            st["cooldown_until"] = _iso_utc(now_dt + dt.timedelta(hours=cd_h))
        self._save_state(st)
        return self.status(now_dt)

    def record_skip(self, *, now: dt.datetime | None = None) -> dict:
        """Record a user skip/dismissal: increases consecutive_skips and backs off cooldown + daily cap."""
        now_dt = _utc_now(now)
        st = self._normalized_state(now_dt)
        skips = int(st.get("consecutive_skips") or 0) + 1
        st["consecutive_skips"] = skips
        cd_h = self.effective_cooldown_hours(skips)
        st["cooldown_until"] = _iso_utc(now_dt + dt.timedelta(hours=cd_h))
        st["last_skip_at"] = _iso_utc(now_dt)
        self._save_state(st)
        return self.status(now_dt)

    def record_answer(self, *, now: dt.datetime | None = None, start_cooldown: bool = True) -> dict:
        """Record a user confirmation/answer: resets skip backoff and sets standard 20h cooldown if batch done."""
        now_dt = _utc_now(now)
        st = self._normalized_state(now_dt)
        st["consecutive_skips"] = 0
        st["last_answer_at"] = _iso_utc(now_dt)
        if start_cooldown:
            st["cooldown_until"] = _iso_utc(now_dt + dt.timedelta(hours=self.policy.cooldown_hours))
        self._save_state(st)
        return self.status(now_dt)

    @staticmethod
    def _has_crosstalk(idx: int, rows: list[dict], starts: list[float], ends: list[float]) -> bool:
        """True if any other speaker's row overlaps `[starts[idx], ends[idx]]`."""
        spk = rows[idx].get("speaker")
        a, b = starts[idx], ends[idx]
        for j, other in enumerate(rows):
            if j == idx or other.get("speaker") == spk:
                continue
            oa, ob = starts[j], ends[j]
            if oa < b and ob > a:
                return True
        return False

    def eligible_clips(
        self,
        *,
        now: dt.datetime | None = None,
        allow_other: bool = True,
        headers: Mapping[str, str] | None = None,
    ) -> list[dict]:
        """Collect all clean candidate clips from closed conversations within `window_hours` (ignoring rate cap)."""
        from alldayrec import sounds, summary
        decision = evaluate_policy(headers)
        if not (decision.allowed and decision.enabled and not decision.geo_blocked):
            return []
        allow_other = bool(allow_other and decision.allow_other)

        now_dt = _utc_now(now)
        cutoff = now_dt - dt.timedelta(hours=self.policy.window_hours)

        # Load voice embeddings indexed by (conv, label) for ignored-voice similarity check
        voice_embs: dict[tuple[str, str], np.ndarray] = {}
        for r in db.conn().execute("SELECT conv, label, e FROM voices WHERE label IS NOT NULL AND e IS NOT NULL"):
            v = db.vec(r[2])
            if v is not None:
                voice_embs[(r[0], r[1])] = v

        has_owner = owner_npz().exists() or bool(list_vault("owner", now=now_dt, bypass_policy=True))
        enrolled_others = {
            r["name"] for r in list_vault("other", now=now_dt, bypass_policy=True) if r.get("name")
        } | {
            r[0] for r in db.conn().execute("SELECT name FROM people WHERE name != '我'").fetchall()
        }
        clips: list[dict] = []

        for conv in all_conversations():
            end_dt = _parse_iso(conv.get("end"))
            if end_dt is None or end_dt < cutoff or end_dt > now_dt + dt.timedelta(minutes=5):
                continue
            cid = conv["id"]
            media_spans = summary.not_live(conv.get("summary"))
            rows = conversation_rows(conv)
            if not rows:
                continue
            media_labels = summary.media_labels(rows, media_spans) if media_spans else set()

            parsed_starts = []
            parsed_ends = []
            for r in rows:
                sa = _parse_iso(r.get("start"))
                sb = _parse_iso(r.get("end"))
                parsed_starts.append(sa.timestamp() if sa else 0.0)
                parsed_ends.append(sb.timestamp() if sb else 0.0)

            # Pick the best clean segment per (conv, speaker) so one conversation yields distinct speakers cleanly
            best_per_label: dict[str, dict] = {}
            for idx, r in enumerate(rows):
                spk = r.get("speaker")
                if not spk or spk == "S?":
                    continue
                if r.get("music"):
                    continue
                if spk in media_labels or summary.in_media(r, media_spans):
                    continue
                if sounds.under_music(r, "voices"):
                    continue
                dur = parsed_ends[idx] - parsed_starts[idx]
                if dur < self.policy.min_duration_s:
                    continue
                if self._has_crosstalk(idx, rows, parsed_starts, parsed_ends):
                    continue

                if spk == "我" and has_owner:
                    continue
                if spk in enrolled_others:
                    continue
                is_anon = bool(_ANON_RE.fullmatch(spk))
                if not allow_other and has_owner and spk != "我":
                    continue
                if not is_anon and spk != "我" and not allow_other:
                    continue

                emb = voice_embs.get((cid, spk))
                if is_ignored_voice(cid, spk, emb, now=now_dt):
                    continue

                capped_dur = min(dur, self.policy.max_duration_s)
                score = round(capped_dur, 3)
                cand = {
                    "conv_id": cid,
                    "label": spk,
                    "start": r["start"],
                    "end": r["end"],
                    "duration_s": round(dur, 2),
                    "text": r.get("text") or "",
                    "device": r.get("source") or conv.get("device"),
                    "conv_end": conv["end"],
                    "tier": "owner" if (spk == "我" or not has_owner) else "other",
                    "score": score,
                }
                prev = best_per_label.get(spk)
                if prev is None or cand["score"] > prev["score"]:
                    best_per_label[spk] = cand

            clips.extend(best_per_label.values())

        # Newest conversations first, then highest duration score
        clips.sort(key=lambda c: (c["conv_end"], c["score"]), reverse=True)
        return clips

    def select(
        self,
        *,
        now: dt.datetime | None = None,
        limit: int | None = None,
        allow_other: bool = True,
        headers: Mapping[str, str] | None = None,
    ) -> list[dict]:
        """Return up to `effective_daily_cap` (<=4) clean clips if not in cooldown."""
        now_dt = _utc_now(now)
        st = self.status(now_dt)
        if st["in_cooldown"] or st["remaining_today"] <= 0:
            return []
        cap = st["remaining_today"] if limit is None else min(int(limit), st["remaining_today"])
        if cap <= 0:
            return []
        return self.eligible_clips(now=now_dt, allow_other=allow_other, headers=headers)[:cap]


# ---------------------------------------------------------------------------
# Omi Slot 4: voice_learning_state
# ---------------------------------------------------------------------------

def voice_learning_state(
    headers: Mapping[str, str] | None = None,
    *,
    now: dt.datetime | None = None,
) -> dict:
    """Compute the tenant's current `voice_learning_state` enum and summary metadata.

    States: `disabled | geo_blocked | collecting | ready_to_confirm | active`.
    """
    now_dt = _utc_now(now)
    decision = evaluate_policy(headers)
    selector = VoiceprintClipSelector()
    sel_status = selector.status(now_dt)

    owner_rows = list_vault("owner", now=now_dt, bypass_policy=True)
    other_rows = list_vault("other", now=now_dt, bypass_policy=True)
    ignored_rows = list_vault("ignored", now=now_dt, bypass_policy=True)
    people_count = db.conn().execute("SELECT COUNT(*) FROM people").fetchone()[0]
    contacts_count = db.conn().execute("SELECT COUNT(*) FROM contacts").fetchone()[0]
    owner_enrolled = owner_npz().exists() or len(owner_rows) > 0
    other_enrolled_names = {r["name"] for r in other_rows if r["name"]} | {
        r[0] for r in db.conn().execute("SELECT name FROM people WHERE name != '我'").fetchall()
    }

    pending_self = bool((db.kv("selfvoice") or {}).get("card")) and not owner_npz().exists()
    pending_check = bool((db.kv("voicecheck") or {}).get("card"))

    if decision.geo_blocked:
        st_name = "geo_blocked"
        pending_clips = []
    elif not decision.enabled or not decision.allowed:
        st_name = "disabled"
        pending_clips = []
    else:
        pending_clips = selector.select(now=now_dt, allow_other=decision.allow_other, headers=headers)
        if owner_enrolled or len(other_rows) > 0 or people_count > 0:
            st_name = "active"
        elif pending_self or pending_check or len(pending_clips) > 0:
            st_name = "ready_to_confirm"
        else:
            st_name = "collecting"

    return {
        "state": st_name,
        "voice_learning_state": st_name,
        "allowed": bool(decision.allowed and decision.enabled and not decision.geo_blocked),
        "enabled": bool(decision.enabled),
        "geo_blocked": bool(decision.geo_blocked),
        "allow_other": bool(decision.allow_other),
        "reason": decision.reason,
        "model_version": MODEL_VERSION,
        "owner_enrolled": owner_enrolled,
        "other_enrolled_count": len(other_enrolled_names),
        "vault_count": len(owner_rows) + len(other_rows),
        "ignored_count": len(ignored_rows),
        "contacts_count": contacts_count,
        "pending_clips_count": len(pending_clips),
        "policy_url": decision.policy_url,
        "selector": sel_status,
    }


# Register conversation-delete retraction hook directly onto PR-3 db.on_conversation_deleted
db.register_on_conversation_deleted(retract_conversation)
