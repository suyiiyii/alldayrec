"""Atomic application writes for sources that own evidence.

Materialize any legacy evidence before replacing its source. Resolve the new evidence
after the source, search index and membership have been written. No asynchronous work.
"""
import json
import sqlite3


def put_summary(s: dict, c: sqlite3.Connection | None = None):
    from alldayrec import db, memory, tenant

    with db.transaction(c or db.conn()) as t:
        cid = s["conversation"]
        if t.execute("SELECT 1 FROM summaries WHERE conversation=? AND status='done'", (cid,)).fetchone():
            memory.materialize(t, "summary:" + cid)
        # Private extractions belong only to this tenant's memory store.
        public = {k: v for k, v in s.items() if k not in ("memories", "memories_partial")}
        db.store_summary(t, public)
        if s["status"] == "done":
            memory.sync_summary(t, cid, s if tenant.T().memory_capture else public)


def delete_summary(conv_id: str, c: sqlite3.Connection | None = None):
    from alldayrec import db, memory

    with db.transaction(c or db.conn()) as t:
        db.remove_summary(t, conv_id)
        memory.retire_summary(t, conv_id)


def put_profile(p: dict, c: sqlite3.Connection | None = None):
    from alldayrec import db, memory

    with db.transaction(c or db.conn()) as t:
        p = db.resolve_references(p)
        body = json.dumps(p, ensure_ascii=False)
        person = db.ensure_contact(t, p["name"], profile_body=body)
        if person:
            memory.materialize(t, "profile:" + person)
        db.store_profile(t, p["name"], body)
        if person:
            memory.sync_profile(t, person, p)


def put_episode(ep: dict, member_ids: list[str], c: sqlite3.Connection | None = None):
    from alldayrec import db, memory

    if len(member_ids) < 2:
        raise ValueError("L2 episode must contain at least 2 member conversations (lazy creation)")
    with db.transaction(c or db.conn()) as t:
        origin = "episode:" + ep["id"]
        memory.materialize(t, origin)
        db.store_episode(t, ep, member_ids)
        if (ep.get("status") or "active") == "active":
            memory.sync_summary(t, ep["id"], ep.get("summary") or {}, episode=True)
        else:
            memory.retire(t, origin)


def mark_episode_unmerged(ep_id: str, c: sqlite3.Connection | None = None, *, reason: str | None = None) -> str:
    from alldayrec import db, memory

    with db.transaction(c or db.conn()) as t:
        now = db.store_unmerge(t, ep_id, reason)
        memory.retire(t, "episode:" + ep_id)
        return now
