"""Per-tenant summary production. Accepted bodies wake independent subscribers."""
import logging
import os

import anyio

from alldayrec import memory_writes
from alldayrec import model_client
from alldayrec import curator
from alldayrec import db
from alldayrec import live
from alldayrec import late_store
from alldayrec import place
from alldayrec import push_dispatch
from alldayrec import split
from alldayrec import summary, summary_versions, summary_subscribers
from alldayrec import tenant
from alldayrec import ws
from alldayrec.core import all_conversations, conversation_rows, enqueue_summary, queue_summary, tag_counts
from alldayrec.tenant import T

log = logging.getLogger("live")


SUMMARY_WORKERS = int(os.environ.get("SUMMARY_WORKERS", "4"))  # 6 drew ~100 429s in a full re-run (09-30); 10 got 429s at once


async def summary_worker():
    """Queued first: conversations closed while the service was down and summaries that never finished. A newer
    prompt does not redo old summaries: the owner redoes one from its page (POST /api/conversation/{id}/summarize)."""
    pending = {r["conversation"]: r for r in db.conn().execute(
        "SELECT conversation, reason, requested FROM summary_versions WHERE status='pending'")}
    for c in reversed(all_conversations()):
        s = c["summary"]
        cid = c["id"]
        if cid not in pending and s and s["status"] != "pending":
            continue
        if db.kv(f"late_summary:{cid}"):
            continue  # owned by late_store.queue_summaries after its device settles
        if cid in pending:
            row = pending[cid]
            enqueue_summary({**c, "via_live": row["reason"] == "live"}, request=row["requested"])
        else:
            with db.tx():
                # A second mount can finish or reserve legacy work between the scan and this lock.
                existing = db.summary(cid)
                if not summary_versions.pending(cid) and (not existing or existing["status"] == "pending"):
                    queue_summary(c, keep=bool(existing), reason="recovery")
    async with anyio.create_task_group() as tg:
        for _ in range(SUMMARY_WORKERS):
            tg.start_soon(summarize_loop, tg)


async def summarize(c: dict, tags: list[str]) -> dict:
    """A conversation that closed with a live agent gets its final summary from that agent (the whole conversation
    and the day in its context, the prefix cached); any other, and every redo, from a plain summary call."""
    rows = conversation_rows(c)
    tl = db.timeline(c["id"]) if c.get("via_live") else None
    if tl and tl.get("messages") and (c.get("speech_s", 0) >= summary.min_speech_s(c) or tl.get("asked")):  # asked: 立即总结 on a short one
        return {**summary.result(c, rows, *await live.final(tl, rows, tags, c["start"], summary.todo_context(c))), "via": "live"}
    return await summary.summarize(c, rows, tags)


async def summarize_loop(gate_tg=None):
    if gate_tg is None:
        try:
            async with anyio.create_task_group() as tg:
                await summarize_loop(tg)
        except BaseExceptionGroup as errors:
            if len(errors.exceptions) == 1:
                raise errors.exceptions[0] from None
            raise
        return
    with summary_subscribers.bind(gate_tg):
        await _read_queue()


async def _read_queue():
    while True:
        c = await T().summaries[1].receive()
        # A queued summary remains pending in the database during handoff.
        await tenant.wait_processing(park_on_drain=True)
        owner = T()
        generation = c.get("_summary_generation")
        async with summary_versions.claim(c) as claimed:
            if not claimed:
                if c.get("_late"):
                    owner.late_queued.discard(c["id"])
                if owner.draining:
                    await anyio.sleep_forever()
                continue
            if owner.draining:
                if c.get("_late"):
                    owner.late_queued.discard(c["id"])
                await anyio.sleep_forever()
            owner.active_batches += 1
            try:
                await _process(c, generation)
            except tenant.TenantDraining:
                pass  # keep the pending record for recovery
            finally:
                owner.active_batches -= 1
                if c.get("_late"):
                    owner.late_queued.discard(c["id"])
        if owner.draining:
            await anyio.sleep_forever()


async def _process(c, generation):
    owner = T()
    # A late merge may remove a queued conversation or grow one during a model call.
    if not summary_versions.current(c) or db.resolve_conversation(c["id"]) != c["id"]:
        return
    c = {**c, **(db.conversation(c["id"]) or {})}
    revision = db.kv(f"conversation_revision:{c['id']}")
    if c.get("_late") and c.get("_revision") != revision:
        return
    if db.kv(f"late_summary:{c['id']}") and (not c.get("_late") or late_store.ready_work(c.get("device"))):
        return
    if split.due(c) and not split.checked(c, revision) and await split.check(c, revision):
        return  # split where an independent conversation began: each part is queued for its own summary
    for delay in (10, 60, 300, None):
        if not summary_versions.current(c) or (generation is not None and generation != owner.summary_generations.get(c["id"])):
            return
        try:
            with model_client.while_current(lambda: summary_versions.current(c)):
                res = await summarize(c, list(tag_counts())[:60])
            break
        except model_client.Superseded:
            return
        except tenant.TenantDraining:
            raise
        except Exception as e:  # HTTP errors, timeouts, a reply that is not JSON
            if owner.draining:
                raise tenant.TenantDraining from e
            if generation is not None and generation != owner.summary_generations.get(c["id"]):
                break
            log.warning("summary %s failed: %r", c["id"], e)
            if delay == 300:
                c.pop("via_live", None)  # the last try takes the plain summary
            res = {"conversation": c["id"], "status": "failed", "error": repr(e)[:300]}
            if delay and not await tenant.retry_when_active(delay):
                raise tenant.TenantDraining
    if owner.draining and res["status"] == "failed":
        raise tenant.TenantDraining
    if not owner.draining:
        await tenant.wait_processing()
    # Curator may yield again. Check the version again inside the final transaction.
    if generation is not None and generation != owner.summary_generations.get(c["id"]):
        return
    if db.resolve_conversation(c["id"]) != c["id"] or db.kv(f"conversation_revision:{c['id']}") != revision:
        return
    old = db.summary(c["id"])
    rows = conversation_rows(c)
    if res["status"] == "done" and old and old.get("live_spans"):  # 改回现场 stands over a redo
        res = summary.keep_live(res, old["live_spans"], rows)
    if res["status"] == "done" and old and old.get("curated_highlights"):  # keep prior curator highlights across redo
        res = {**res, "curated_highlights": old["curated_highlights"]}
    if res["status"] == "done" and curator.due(c, res, revision):
        # Run Curator BEFORE writing status="done" so resummarize.py polling never observes a transient done
        # state before an atomic split moves todos to child parts.
        curated = await curator.curate(
            c,
            res,
            revision,
            pending_summary=res,
            write_summary_on_no_split=False,
            expected_generation=generation,
        )
        if not owner.draining:
            await tenant.wait_processing()
        if generation is not None and generation != owner.summary_generations.get(c["id"]):
            return
        if curated.get("applied") and curated.get("parts"):
            return  # split into independent parts (curated_depth=1); each part is queued for its own summary
        if db.resolve_conversation(c["id"]) != c["id"] or db.kv(f"conversation_revision:{c['id']}") != revision:
            return
        old = db.summary(c["id"])
        if old and old.get("live_spans"):  # re-apply 改回现场 marked while Curator ran
            res = summary.keep_live(res, old["live_spans"], rows)
        if curated.get("applied") and curated.get("highlights"):
            res = {**res, "curated_highlights": curated["highlights"]}
        elif old and old.get("curated_highlights"):
            res = {**res, "curated_highlights": old["curated_highlights"]}
    media = summary.media_labels(rows, summary.not_live(res))
    with db.tx() as t:
        if (not summary_versions.current(c) or db.resolve_conversation(c["id"]) != c["id"]
                or db.kv(f"conversation_revision:{c['id']}", t) != revision or owner.closed or owner.stop_event.is_set()):
            return
        keep_old = res["status"] == "failed" and old and (old["status"] == "done" or old.get("title") or old.get("todos"))
        if res["status"] == "done":
            res["todos"] = db.preserve_todos(c["id"], (old or {}).get("todos") or [], res.get("todos") or [], t)
        if keep_old:
            error = f"[resummarize_failed] {res['error']}"[:300]
            if old["status"] == "done":
                db.patch_summary(t, c["id"], error=error)
            else:
                memory_writes.put_summary({**old, "status": "done", "error": error}, t)
        else:
            memory_writes.put_summary(res, t)
        late_store.summary_done(c["id"], t)
        summary_versions.finish(t, c, revision, success=res["status"] == "done")
    if keep_old:
        ws.note(f"对话 {c['start'][11:19]} 的摘要重新生成失败，保留原来的：{res['error']}", "error")
        return
    res.pop("memories", None)
    res.pop("memories_partial", None)
    if media != summary.media_labels(rows, summary.not_live(old)):
        owner.speakers["at"] = 0.0  # media eligibility changed; voiceprints and the pending self card stay intact
    ws.note(f"对话 {c['start'][11:19]} 的摘要" + (f"：{res['title']}" if res["status"] == "done" else f"生成失败：{res['error']}"),
         "state" if res["status"] == "done" else "error")
    await ws.broadcast({"type": "summary", **res})
    if res["status"] == "done":
        await push_dispatch.emit_for_summary(c, res)
        if not owner.place_async and await place.place(c):
            await ws.broadcast({"type": "summary", **db.summary(c["id"])})
