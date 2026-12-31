"""Durable summary requests and accepted bodies. Metadata writes never publish an acceptance."""
import logging
from contextlib import asynccontextmanager, suppress

import anyio
from dataclasses import dataclass

from alldayrec import filelock
from alldayrec import db, db_connection, tenant

log = logging.getLogger("live")


@dataclass(frozen=True)
class SummaryCommitted:
    tenant_id: str
    conversation: str
    revision: int | None
    request: int
    sequence: int
    reason: str


def request(t, cid, reason):
    # Only a manual redo can keep the previous body eligible if the new call fails.
    # In particular a speaker correction invalidates its evidence even with unchanged text.
    version = db.bump_kv("summary_request_seq", t)
    t.execute("""INSERT INTO summary_versions(conversation, requested, reason, status)
                 VALUES (?, ?, ?, 'pending') ON CONFLICT(conversation) DO UPDATE SET
                 requested=excluded.requested, reason=excluded.reason, status='pending',
                 accepted=CASE WHEN excluded.reason='manual' THEN accepted END""", (cid, version, reason))
    return version


def pending(cid):
    return db.conn().execute("SELECT requested, reason FROM summary_versions WHERE conversation=? AND status='pending'",
                             (cid,)).fetchone()


def current(c):
    version = c.get("_summary_request")
    if version is None:
        return True
    row = pending(c["id"])
    return row is not None and row["requested"] == version


@asynccontextmanager
async def claim(c):
    """Only one process may run a durable request. A crash releases the lock for its successor."""
    version = c.get("_summary_request")
    if version is None:
        yield True
        return
    if not current(c):
        yield False
        return
    owner = tenant.T()
    path = owner.db.resolve()
    lock = path.with_name(f"{path.name}.summary-{version}.lock")
    try:
        with lock.open("a") as handle:
            while current(c):
                if owner.draining:
                    yield False
                    return
                try:
                    filelock.acquire(handle)
                except BlockingIOError:
                    with anyio.move_on_after(0.25):
                        await owner.drain_requested.wait()
                    continue
                yield current(c) and not owner.draining
                return
            yield False
    finally:
        # A superseded request never becomes current again. On Windows the last waiter can unlink it.
        if not current(c):
            with suppress(PermissionError):
                lock.unlink(missing_ok=True)


def _publish(team, event):
    # The event carries no transcript or credentials. A receiver only wakes its own worker.
    for receiver in team.summary_committed.receivers_for(event):
        try:
            receiver(event)
        except Exception:
            log.exception("summary receiver failed at sequence %d", event.sequence)


def finish(t, c, revision, *, success):
    """In the same transaction as the accepted body or the terminal error, after the version guard."""
    cid = c["id"]
    if not success:
        t.execute("UPDATE summary_versions SET status='failed' WHERE conversation=?", (cid,))
        return
    row = pending(cid)
    if row is None:  # A caller submitted an unversioned conversation directly to the stream.
        request(t, cid, "direct")
        row = pending(cid)
    seq = db.bump_kv("summary_commit_seq", t)
    t.execute("""UPDATE summary_versions SET accepted=requested, status='done', sequence=?, revision=?
                 WHERE conversation=?""", (seq, revision, cid))
    team = tenant.T()
    event = SummaryCommitted(team.id, cid, revision, row["requested"], seq, row["reason"])
    db_connection.after_commit(t, lambda: _publish(team, event))
