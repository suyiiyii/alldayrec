"""Opt-in place consumer. One loop per mounted tenant; SQLite, not the wake-up, owns progress."""
import fcntl
import logging
import time
from contextlib import contextmanager

import anyio

from alldayrec import model_client
from alldayrec import db, place, tenant, ws
from alldayrec.core import conversation_rows
from alldayrec.tenant import T

log = logging.getLogger("live")
RETRIES = (10, 60, 300)
POLL = 60
BATCH = 64


def configured():
    team = T()
    return team.place and team.place_async and not team.closed and not team.stop_event.is_set()


def enabled():
    return configured() and T().place_epoch is not None and T().place_epoch == db.kv("place_epoch")


@contextmanager
def subscribe():
    """Install before starting summary workers. Never infer historical locations on first enable."""
    team = T()
    mode = [team.place, team.place_async, team.place_sensitive] if team.place else None
    with db.tx() as t:
        if db.kv("place_mode", t) != mode:
            db.bump_kv("place_epoch", t)
            db.put_kv("place_mode", mode, t)
            db.put_kv("place_cursor", db.kv("summary_commit_seq", t) or 0, t)
            t.execute("UPDATE place_progress SET status='disabled' WHERE status='pending'")
        team.place_epoch = db.kv("place_epoch", t) or 0
    if not configured():
        yield None
        return
    wake = anyio.Event()

    def notify(event):
        if event.tenant_id == team.id:
            wake.set()

    async def run():
        # A replacement process may have mounted this tenant before the previous one exits.
        path = team.db.resolve()
        with open(path.with_name(path.name + ".place.lock"), "a") as lock:
            while enabled():
                if team.draining:
                    await anyio.sleep_forever()
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    with anyio.move_on_after(1):
                        await team.drain_requested.wait()
                else:
                    await consume()
                    return

    async def consume():
        nonlocal wake
        while enabled():
            wake = anyio.Event()
            if team.draining:
                await anyio.sleep_forever()
            if not await tenant.processing_allowed():
                with anyio.move_on_after(2):
                    await team.drain_requested.wait()
                continue
            if not enabled():
                return
            if team.draining:
                await anyio.sleep_forever()
            more = collect()
            if await process_one() or more:
                await anyio.sleep(0)
                continue
            if team.draining:
                await anyio.sleep_forever()
            due = db.conn().execute("SELECT min(next_at) FROM place_progress WHERE status='pending'").fetchone()[0]
            with anyio.move_on_after(POLL if due is None else min(POLL, max(0, due - time.time()))):
                await wake.wait()

    team.summary_committed.connect(notify)
    try:
        yield run
    finally:
        team.summary_committed.disconnect(notify)


def collect():
    """Advance the cursor with the work. A newer accepted body replaces a pending older version."""
    cursor = db.kv("place_cursor") or 0
    if cursor >= (db.kv("summary_commit_seq") or 0):
        return False
    with db.tx() as t:
        if not enabled():
            return False
        rows = t.execute("""SELECT conversation, sequence FROM summary_versions
                            WHERE sequence>? ORDER BY sequence LIMIT ?""", (cursor, BATCH)).fetchall()
        for cid, seq in rows:
            t.execute("INSERT OR REPLACE INTO place_progress(conversation,sequence,status) VALUES(?,?,'pending')",
                      (cid, seq))
        # A merged or deleted conversation can leave a gap at the end of the sequence.
        db.put_kv("place_cursor", rows[-1][1] if len(rows) == BATCH else db.kv("summary_commit_seq", t), t)
    return len(rows) == BATCH


def _current(cid, seq):
    row = db.conn().execute("""SELECT v.revision FROM summary_versions v JOIN place_progress p
                               USING(conversation,sequence) WHERE conversation=? AND sequence=?
                               AND v.status IN ('done','failed') AND v.accepted IS NOT NULL AND p.status='pending'""",
                            (cid, seq)).fetchone()
    return (row is not None and db.resolve_conversation(cid) == cid
            and row[0] == db.kv(f"conversation_revision:{cid}") and place.due(db.summary(cid)))


def _finish(t, cid, seq, status, tries, *, delay=0, error=None):
    t.execute("""UPDATE place_progress SET status=?, tries=?, next_at=?, error=?
                 WHERE conversation=? AND sequence=? AND status='pending'""",
              (status, tries, time.time() + delay, error, cid, seq))


def _defer_redo(t, cid, seq, tries):
    # A manual redo keeps the previous body available. If it fails, that body still needs its place.
    if t.execute("""SELECT 1 FROM summary_versions WHERE conversation=? AND sequence=? AND status='pending'
                    AND accepted IS NOT NULL AND reason='manual'""", (cid, seq)).fetchone():
        _finish(t, cid, seq, "pending", tries, delay=5)
        return True
    return False


async def process_one():
    """Only the tenant's serial consumer calls this. No transaction crosses an await."""
    owner = T()
    if not enabled() or owner.draining or not await tenant.processing_allowed():
        return False
    job = db.conn().execute("""SELECT conversation,sequence,tries FROM place_progress
                              WHERE status='pending' AND next_at<=? ORDER BY next_at,sequence LIMIT 1""",
                            (time.time(),)).fetchone()
    if not job or not enabled() or owner.draining:
        return False
    cid, seq, tries = job
    c = db.conversation(cid)
    if not c or not _current(cid, seq):
        with db.tx() as t:
            if enabled() and not _defer_redo(t, cid, seq, tries):
                _finish(t, cid, seq, "obsolete", tries)
        return True
    body = db.summary(cid)
    sensitive = owner.place_sensitive
    owner.active_batches += 1
    try:
        try:
            with model_client.while_current(lambda: enabled() and owner.place_sensitive == sensitive and _current(cid, seq)):
                result = await place.infer(c, conversation_rows(c), body)
        except (model_client.Superseded, tenant.TenantDraining):
            return True
        except Exception as exc:
            if enabled() and not owner.draining and await tenant.processing_allowed():
                retry = model_client.failover(exc) and tries < len(RETRIES)
                with db.tx() as t:
                    if not enabled():
                        return True
                    _finish(t, cid, seq, "pending" if retry else "failed", tries + 1,
                            delay=RETRIES[tries] if retry else 0, error=type(exc).__name__)
                log.warning("place sequence %s attempt %s: %s", seq, tries + 1, type(exc).__name__)
            return True
        if not enabled() or not await tenant.processing_allowed():
            return True
        with db.tx() as t:
            if not enabled() or _defer_redo(t, cid, seq, tries):
                return True
            current = owner.place_sensitive == sensitive and _current(cid, seq)
            saved = current and place.keep(cid, body, result)
            _finish(t, cid, seq, "done" if saved else "obsolete", tries + 1)
        if saved:
            await ws.broadcast({"type": "summary", **db.summary(cid)})
        return True
    finally:
        owner.active_batches -= 1
