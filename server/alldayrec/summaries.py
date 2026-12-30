"""Each tenant's summaries (a queue and its workers), the names its labels were called, and the daily recap."""
import datetime as dt
import json
import logging
import os

import anyio

from alldayrec import account_time
from alldayrec import curator
from alldayrec import db
from alldayrec import live
from alldayrec import late_store
from alldayrec import place
from alldayrec import push_dispatch
from alldayrec import recap
from alldayrec import simultaneous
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
            with summary.while_current(lambda: summary_versions.current(c)):
                res = await summarize(c, list(tag_counts())[:60])
            break
        except summary.Superseded:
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
            db.put_summary({**old, "status": "done", "error": f"[resummarize_failed] {res['error']}"[:300]}, t)
        else:
            db.put_summary(res, t)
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


RECAP_AT = os.environ.get("RECAP_AT", "07:00")  # account wall clock. An explicit empty string disables automatic recaps.
RECAP_RETRY_DELAYS = (60, 300, 1800)
RECAP_PENDING_DAYS = 7  # revisit only dates that actually reached the scheduler


def _recap_lock():
    t = T()
    if t.recap_lock is None:
        t.recap_lock = anyio.Lock()
    return t.recap_lock


async def write_recap(day: str, *, automatic=False, now_s=None) -> dict | None:
    """Serialize retries, manual requests and the morning job. Never commit yesterday's old input over new data."""
    clock = account_time.clock()
    lock = _recap_lock()
    waiting = lock.locked()
    async with lock:
        if account_time.clock() != clock:
            return None
        old = recap.cached(day, clock)
        pending_key = f"recap_pending:{day}"
        pending_day = db.kv(pending_key)
        recovering = bool(pending_day and recap.in_zone(pending_day, clock))
        partial = False
        if automatic:
            if old and not old.get("stale") and not recovering:
                return old
            if now_s is None:
                now_s = clock.now().timestamp()
            _, members = simultaneous.daily(*clock.bounds(day))
            raw = members.values()
            partial = any(map(recap.waiting, raw))
            today = dt.datetime.fromtimestamp(now_s, clock.account or clock.storage).date()
            recent = 0 < (today - dt.date.fromisoformat(day)).days <= RECAP_PENDING_DAYS
            if partial and recent and not recovering:
                db.put_kv(pending_key, {"timezone": clock.name})
            if partial and not any(not recap.waiting(c) and c["summary"].get("title") for c in raw):
                return old
        version = recap.version(day)
        if (automatic or waiting) and old and old.get("input_version") == version and not old.get("stale"):
            if recovering and not partial:
                with db.tx() as c:
                    c.execute("DELETE FROM kv WHERE key=?", (pending_key,))
                    if old.pop("partial", None):
                        db.put_kv(f"recap:{day}", old, c)
            return old
        retry_key = f"recap_retry:{day}"
        if automatic:
            if (db.kv(f"recap_empty:{day}") or {}).get("input_version") == version:
                if recovering and not partial:
                    db.conn().execute("DELETE FROM kv WHERE key=?", (pending_key,))
                return None
            retry = db.kv(retry_key) or {}
            if retry.get("input_version") != version:
                retry = {"tries": 0, "next": 0}
            if retry["tries"] >= len(RECAP_RETRY_DELAYS):
                if not retry.get("logged"):
                    db.put_kv(retry_key, {**retry, "logged": True})
                    log.warning("recap %s: stopped after %d attempts (interrupted)", day, retry["tries"])
                return old
            if now_s < retry["next"]:
                return old
            # Charge before sending, including a process restart after provider acceptance.
            tries = retry["tries"] + 1
            attempt = {"input_version": version, "revision": db.kv(f"recap_revision:{day}") or 0,
                       "tries": tries, "next": now_s + RECAP_RETRY_DELAYS[tries - 1]}
            with db.tx() as c:
                db.put_kv(retry_key, attempt, c)
                if recent and not old and not recovering:
                    db.put_kv(pending_key, {"timezone": clock.name}, c)
        try:
            result = await recap.make(day)
        except Exception as exc:
            if not automatic:
                raise
            exhausted = tries == len(RECAP_RETRY_DELAYS)
            db.put_kv(retry_key, {**attempt, "error": type(exc).__name__, "logged": exhausted})
            if exhausted:
                log.warning("recap %s: stopped after %d attempts (%s)", day, tries, type(exc).__name__)
            return old
        with db.tx() as c:
            if recap.version(day) != version:
                return recap.cached(day, account_time.clock())
            if result:
                result = {**result, "timezone": clock.name, "input_version": version}
                if partial:
                    result["partial"] = True
                db.put_kv(f"recap:{day}", result, c)
                c.execute("DELETE FROM kv WHERE key=?", (f"recap_empty:{day}",))
            else:
                if old:
                    c.execute("DELETE FROM kv WHERE key=?", (f"recap:{day}",))
                db.put_kv(f"recap_empty:{day}", {"input_version": version, "timezone": clock.name}, c)
            db.put_kv(retry_key, None, c)
            if automatic and not partial:
                c.execute("DELETE FROM kv WHERE key=?", (pending_key,))
        return result


async def refresh_stale_recaps(now: dt.datetime | None = None):
    """Regenerate only affected cached days. Changing zones never initiates a historical backfill."""
    clock = account_time.clock()
    local = clock.now(now)
    now_s = local.timestamp()
    first = (local.date() - dt.timedelta(days=RECAP_PENDING_DAYS)).isoformat()
    db.conn().execute("DELETE FROM kv WHERE key GLOB 'recap_pending:*' AND key < ?", ("recap_pending:" + first,))
    stale = db.conn().execute("SELECT key,value FROM kv WHERE (key GLOB 'recap:*' OR key GLOB 'recap_empty:*') "
                              "AND json_extract(value,'$.stale')=1 OR key GLOB 'recap_pending:*'").fetchall()
    days = {key.split(":", 1)[1] for key, body in stale if recap.in_zone(json.loads(body), clock)}
    for day in sorted(days, reverse=True):
        if account_time.clock() != clock:
            return
        await write_recap(day, automatic=True, now_s=now_s)


async def recap_tick(now: dt.datetime | None = None):
    if not RECAP_AT or not await tenant.processing_allowed():
        return
    local = account_time.clock().now(now)
    if local.time() >= dt.time.fromisoformat(RECAP_AT):
        yesterday = (local.date() - dt.timedelta(days=1)).isoformat()
        await write_recap(yesterday, automatic=True, now_s=local.timestamp())
    await refresh_stale_recaps(local)


async def recap_loop():
    """Poll the account wall clock, including travel, skipped hours and repeated hours."""
    while True:
        await recap_tick()
        await anyio.sleep(60)
