"""Todo admission, later evidence, deduplication and expiry for accepted summaries."""
import datetime as dt
import logging
import os

import anyio

from alldayrec import model_client
from alldayrec import account_time, db, tenant, todo_auto, todo_gate, ws
from alldayrec.core import conversation_rows
from alldayrec.tenant import T

log = logging.getLogger("live")
TODO_GATE_CONCURRENCY = max(1, int(os.environ.get("TODO_GATE_CONCURRENCY", "2")))  # caps concurrent background todo_gate calls per tenant


async def on_summary(c, body, revision):
    # Even a conversation with no new todos may contain evidence about older commitments.
    if todo_gate.active() and todo_gate.has_ungated(c["id"], body.get("todos")):
        await _gate_background(c, revision, True)
    else:
        await resolve_todos(c)


async def observe(c, body, revision):
    """Shadow decisions must never hold up this or a later conversation's evidence checks."""
    if T().todo_gate == "shadow" and todo_gate.has_ungated(c["id"], body.get("todos")):
        await _gate_background(c, revision, False)


async def gate_todos(c: dict, expected_revision=todo_gate._UNSET) -> bool:
    """Run L0-final + 5-dim admission gate on a conversation's un-gated todos (todo_gate.py).
    Only runs when tenant todo_gate is shadow or on; checks revision/alias inside DB tx before writing."""
    if not todo_gate.on():
        return False
    try:
        rows = await todo_gate.evaluate(c, expected_revision=expected_revision)
    except tenant.TenantDraining:
        raise
    except Exception as e:
        log.warning("todo_gate %s failed: %r", c["id"], e)
        return False
    return bool(rows)


def _gate_sem() -> anyio.Semaphore:
    t = T()
    if t.todo_gate_sem is None:
        t.todo_gate_sem = anyio.Semaphore(TODO_GATE_CONCURRENCY)
    return t.todo_gate_sem


async def _gate_background(c: dict, revision, run_resolve: bool):
    """Independent background task for todo_gate so it never blocks summary workers.
    Bounded per tenant by TODO_GATE_CONCURRENCY so simultaneous summary completions do not pile up LLM calls.
    In 'on' mode, runs resolve_todos(c) after Gate finishes so folded items stay out of #347 todo_auto."""
    try:
        async with _gate_sem():
            wrote = await gate_todos(c, expected_revision=revision)
        if wrote and todo_gate.active() and model_client.input_current():
            s = db.summary(c["id"])
            if s and db.resolve_conversation(c["id"]) == c["id"] and db.kv(f"conversation_revision:{c['id']}") == revision:
                await ws.broadcast({"type": "summary", **s})
    except tenant.TenantDraining:
        raise
    except Exception as e:
        log.warning("todo_gate background %s failed: %r", c["id"], e)
    if run_resolve and model_client.input_current():
        await resolve_todos(c)


async def resolve_todos(c: dict):
    """The todos this conversation shows done, dropped or the same as another (todo_auto.py); a failure is logged, the
    summary worker goes on."""
    revision = db.kv(f"conversation_revision:{c['id']}")
    try:
        rows, (cands, own) = [r for r in conversation_rows(c) if r.get("text")], todo_auto.candidates(c)
        if not rows or not cands:
            return
        res, raw = await todo_auto.call(c, rows, cands, own)
        if db.resolve_conversation(c["id"]) != c["id"] or db.kv(f"conversation_revision:{c['id']}") != revision:
            return  # merged or grown meanwhile: its rows are not the ones the reply cites
        await tenant.wait_processing()
        took = todo_auto.keep(c, rows, cands, own, res, raw)
    except tenant.TenantDraining:
        raise
    except Exception as e:  # HTTP errors, timeouts, a reply that is not JSON or not in the format
        log.warning("resolve todos %s failed: %r", c["id"], e)
        return
    if closed := [r for r in took if r["kind"] in db.CLOSE]:
        ws.note(f"对话 {c['start'][11:19]}：自动整理了 {len(closed)} 条待办，可在待办页撤销", "state")


def age_out_tick(now: dt.datetime | None = None):
    today = account_time.clock().now(now).date().isoformat()
    if db.kv("todo_age_out") != today:
        db.put_kv("todo_age_out", today)
        todo_auto.age_out(today)


async def age_out_loop():
    while True:
        age_out_tick()
        await anyio.sleep(60)
