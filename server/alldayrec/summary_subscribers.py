"""Tenant-local readers of accepted summaries. No task payloads, replay log or extra model requests."""
import fcntl
import logging
from contextlib import contextmanager

import anyio

from alldayrec import model_client
from alldayrec import db, episodes, people_analysis, tenant, todo_analysis
from alldayrec.tenant import T

log = logging.getLogger("live")


def consumers():
    return {
        "todos": todo_analysis.on_summary,
        "todo_shadow": todo_analysis.observe,
        "names": people_analysis.on_names,
        "profiles": people_analysis.on_profiles,
        "episodes": episodes.on_summary,
    }


def current(cid, seq):
    return not T().closed and not T().stop_event.is_set() and db.resolve_conversation(cid) == cid and bool(
        db.conn().execute("""SELECT 1 FROM summary_versions WHERE conversation=? AND sequence=?
                             AND accepted IS NOT NULL AND status IN ('done','failed')""", (cid, seq)).fetchone())


def _redo_pending(cid, seq):
    # Older summaries have no accepted sequence until their first successful rewrite.
    return db.conn().execute("""SELECT 1 FROM summary_versions WHERE conversation=? AND sequence IS ?
                               AND reason='manual' AND status='pending'""", (cid, seq)).fetchone() is not None


async def drain(key, handle):
    """Keep temporarily hidden versions across a manual redo, without delaying other conversations."""
    owner = T()
    if owner.draining:
        return False
    cursor = db.kv(key)
    waiting_key = key + ":redo"
    waiting = db.kv(waiting_key) or {}
    rows = db.conn().execute("""SELECT conversation, sequence, revision FROM summary_versions
                                WHERE sequence>? ORDER BY sequence LIMIT 64""", (cursor,)).fetchall()
    ready = [(cid, seq, rev) for cid, (seq, rev, blockers) in waiting.items()
             if not any(_redo_pending(other, version) for other, version in blockers)]
    for cid, seq, revision in [*ready, *rows]:
        await tenant.wait_processing(park_on_drain=True)
        if owner.closed or owner.stop_event.is_set() or owner.draining:
            return False
        blockers = []
        owner.active_batches += 1
        try:
            if current(cid, seq) and db.kv(f"conversation_revision:{cid}") == revision:
                c, body = db.conversation(cid), db.summary(cid)
                if c and body and body.get("status") == "done":
                    try:
                        with model_client.while_current(lambda: current(cid, seq)):
                            blockers = await handle({**c, "_analysis_sequence": seq}, body, revision) or []
                    except model_client.Superseded:
                        pass
                    except tenant.TenantDraining:
                        return False
                    except Exception:
                        log.exception("%s subscriber failed at %d", key, seq)
            with db.tx() as t:
                if _redo_pending(cid, seq):
                    blockers.append((cid, seq))
                if blockers:
                    waiting[cid] = [seq, revision, blockers]
                    db.put_kv(waiting_key, waiting, t)
                elif waiting.pop(cid, None) is not None:
                    db.put_kv(waiting_key, waiting, t)
                if seq > cursor:
                    db.put_kv(key, seq, t)
        finally:
            owner.active_batches -= 1
        if owner.draining:
            return False
        await anyio.lowlevel.checkpoint()
    return len(rows) == 64


async def follow(name, handle, key, signals):
    owner = T()
    path = owner.db.resolve()
    with path.with_name(f"{path.name}.{name}.lock").open("a") as lock:
        while not owner.closed:
            if owner.draining:
                await anyio.sleep_forever()
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                with anyio.move_on_after(1):
                    await owner.drain_requested.wait()
        while not owner.closed:
            if owner.draining:
                await anyio.sleep_forever()
            signals[name] = wake = anyio.Event()
            try:
                if await drain(key, handle):
                    continue
            except Exception:
                log.exception("cannot read %s progress", name)
            if owner.draining:
                await anyio.sleep_forever()
            with anyio.move_on_after(5 if db.kv(key + ":redo") else 60):
                await wake.wait()


@contextmanager
def bind(tg):
    """The first summary worker binds the readers for the lifetime of the worker group."""
    team = T()
    if team.summary_readers:
        yield
        return
    team.summary_readers = True
    signals = {}

    def notify(event):
        if event.tenant_id == team.id:
            for wake in signals.values():
                wake.set()

    team.summary_committed.connect(notify)
    try:
        for name, handle in consumers().items():
            key = f"summary_cursor:{name}"
            # First mount processes new bodies only. Never spend calls on the historical archive.
            if db.kv(key) is None:
                with db.tx() as t:
                    if db.kv(key, t) is None:
                        db.put_kv(key, db.kv("summary_commit_seq", t) or 0, t)
            tg.start_soon(follow, name, handle, key, signals, name=f"{name}:{team.id}")
        yield
    finally:
        team.summary_committed.disconnect(notify)
        team.summary_readers = False
