"""What the server's modules share: the process's tenants and state, and the current tenant's conversations as the
pages, the summaries and the speakers read them. A name a test replaces (TENANTS) is read as core.TENANTS."""
import datetime as dt
import logging
import os
import time
from pathlib import Path

from alldayrec import db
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


def queue_summary(c: dict, keep: bool = False):
    """keep: the current summary stays until the new one is written. Only the newest request may replace it.
    Generations live with the tenant's queue/workers; a restart drops all of them together."""
    old = db.summary(c["id"]) if keep else None
    if not old or old["status"] != "done" and not (old.get("title") or old.get("todos") or old.get("curated_highlights")):
        db.put_summary({"conversation": c["id"], "status": "pending", "error": None})
    elif old.get("error"):
        db.put_summary({**old, "error": None})
    enqueue_summary(c)


def enqueue_summary(c: dict):
    """Advance the request generation without replacing already-persisted summary content."""
    generations = T().summary_generations
    generation = generations[c["id"]] = generations.get(c["id"], 0) + 1
    T().summaries[0].send_nowait({**c, "_summary_generation": generation})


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
