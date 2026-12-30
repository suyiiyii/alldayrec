"""What the server's modules share: the process's tenants and state, and the current tenant's conversations as the
pages, the summaries and the speakers read them. A name a test replaces (TENANTS) is read as core.TENANTS."""
import datetime as dt
import logging
import os
import time
from pathlib import Path

from alldayrec import memory_writes
from alldayrec import db, db_connection
from alldayrec import tenant
from alldayrec.tenant import T


TENANTS: list[tenant.Tenant] = []  # every tenant of this process (tenant.load at the start); the first one's data has the
                                   # firmware, the APK and the StepFun balance, shared by all


state = {"commit": "", "embed": None, "music": None, "turns": None, "diarize": None}  # the process's: what runs, the voiceprint model
# every tenant uses, music.heard, transcript.turns and optionally Nemotron for word-timed finals.


def _diar_tenants():
    ids = os.environ.get("DIAR_TENANTS")
    return {k.strip() for k in ids.split(",") if k.strip()} if ids else None


def diarizer():
    """The optional final-layer engine, restricted to the configured tenants."""
    engine = state["diarize"]
    if engine is not None and (ids := _diar_tenants()) is not None and T().id not in ids:
        return None
    return engine


def log_diarization():
    """Report the same selection that gates live and late pieces, after loading tenants."""
    log = logging.getLogger("live")
    known = {t.id for t in TENANTS}
    ids = _diar_tenants()
    if ids is not None and (unknown := ids - known):
        log.warning("DIAR_TENANTS: unknown tenant IDs: %s", ", ".join(sorted(unknown)))
    if state["diarize"] is not None:
        enabled = known if ids is None else known & ids
        log.info("Nemotron diarization enabled for tenants: %s", ", ".join(sorted(enabled)) or "(none)")


NO_CACHE = {"Cache-Control": "no-cache"}  # pages change with deploys; revalidate by etag instead of heuristic caching


def iso(t: dt.datetime) -> str:
    return t.isoformat(timespec="milliseconds")


def owner_npz() -> Path:
    return T().data / "owner-redimnet2.npz"


def find_conversation(conv_id: str) -> dict | None:
    return db.conversation(conv_id)


def conversation_rows(c: dict) -> list[dict]:
    """Owned rows of this conversation. Pre-device records can own rows from different sources."""
    return db.conversation_sentences(c)


def conversation_source(c: dict, rows: list[dict] | None = None) -> str | None:
    """Playback and export use the same source. An overlapping conversation cannot lend us its device."""
    if c.get("device"):
        return c["device"]
    owned = rows if rows is not None else conversation_rows(c)
    return next((r["source"] for r in owned if r.get("source")), None)


def queue_summary(c: dict, keep: bool = False, *, reason="manual"):
    """Durable intent even when keeping an existing done summary visible during a redo."""
    from alldayrec import summary_versions
    cid = c["id"]
    with db.tx() as t:
        old = db.summary(cid) if keep else None
        if not old or old["status"] != "done" and not (old.get("title") or old.get("todos") or old.get("curated_highlights")):
            memory_writes.put_summary({"conversation": cid, "status": "pending", "error": None}, t)
        elif old.get("error"):
            db.patch_summary(t, cid, error=None)
        request = summary_versions.request(t, cid, "live" if c.get("via_live") else reason)
        db_connection.after_commit(t, lambda: enqueue_summary(c, request))


def enqueue_summary(c: dict, request=None, *, prepared_by=None):
    """Wake a previously reserved request. Legacy pending rows acquire a version on first use."""
    cid = c["id"]
    from alldayrec import summary_versions
    pending = summary_versions.pending(cid)
    if prepared_by and (not pending or pending["reason"] != prepared_by):
        return  # a delayed split wake-up must not take over an intervening user redo
    if request is not None and (not pending or pending["requested"] != request):
        return
    if not pending:
        with db.tx() as t:
            request = summary_versions.request(t, cid, "late" if c.get("_late") else "recovery")
    else:
        request = pending["requested"]
    generations = T().summary_generations
    generation = generations[cid] = generations.get(cid, 0) + 1
    T().summaries[0].send_nowait({**c, "_summary_generation": generation, "_summary_request": request})


def all_conversations() -> list[dict]:
    """Every closed conversation with its summary, newest first."""
    return db.conversations()


def tag_counts() -> dict[str, int]:
    """Recounted at most once a minute: a backfill summarizes thousands in a row."""
    _tags = T().tags
    if time.time() - _tags["at"] < 60:
        return _tags["counts"]
    n = {}
    for c in all_conversations():
        for t in (c["summary"] or {}).get("tags") or []:
            n[t] = n.get(t, 0) + 1
    _tags.update(at=time.time(), counts=dict(sorted(n.items(), key=lambda kv: -kv[1])))
    return _tags["counts"]
