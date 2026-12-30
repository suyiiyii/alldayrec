"""Each tenant's summaries (a queue and its workers), the names its labels were called, and the daily recap."""
import datetime as dt
import json
import logging
import os

import anyio

from alldayrec import account_time
from alldayrec import curator
from alldayrec import db
from alldayrec import episodes
from alldayrec import hints
from alldayrec import live
from alldayrec import late_store
from alldayrec import place
from alldayrec import push_dispatch
from alldayrec import recap
from alldayrec import simultaneous
from alldayrec import split
from alldayrec import speakers
from alldayrec import summary
from alldayrec import tenant
from alldayrec import todo_auto
from alldayrec import todo_gate
from alldayrec import ws
from alldayrec.core import all_conversations, conversation_rows, queue_summary, tag_counts
from alldayrec.person_profiles import make_profile
from alldayrec.tenant import T

log = logging.getLogger("live")


SUMMARY_WORKERS = int(os.environ.get("SUMMARY_WORKERS", "4"))  # 6 drew ~100 429s in a full re-run (09-30); 10 got 429s at once
TODO_GATE_CONCURRENCY = max(1, int(os.environ.get("TODO_GATE_CONCURRENCY", "2")))  # caps concurrent background todo_gate calls per tenant


async def summary_worker():
    """Queued first: conversations closed while the service was down and summaries that never finished. A newer
    prompt does not redo old summaries: the owner redoes one from its page (POST /api/conversation/{id}/summarize)."""
    for c in reversed(all_conversations()):
        s = c["summary"]
        if (not s or s["status"] == "pending") and not db.kv(f"late_summary:{c['id']}"):
            queue_summary(c, keep=bool(s))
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
    while True:
        c = await T().summaries[1].receive()
        # A queued summary remains pending in the database during handoff.
        await tenant.wait_processing(park_on_drain=True)
        owner = T()
        owner.active_batches += 1
        generation = c.get("_summary_generation")
        try:
            # A late merge may remove a queued conversation or grow one during a model call.
            if db.resolve_conversation(c["id"]) != c["id"]:
                continue
            c = {**c, **(db.conversation(c["id"]) or {})}
            revision = db.kv(f"conversation_revision:{c['id']}")
            if c.get("_late") and c.get("_revision") != revision:
                continue
            if db.kv(f"late_summary:{c['id']}") and (not c.get("_late") or late_store.ready_work(c.get("device"))):
                continue
            if split.due(c) and not split.checked(c, revision) and await split.check(c, revision):
                continue  # split where an independent conversation began: each part is queued for its own summary
            for delay in (10, 60, 300, None):
                if generation is not None and generation != T().summary_generations.get(c["id"]):
                    break
                try:
                    res = await summarize(c, list(tag_counts())[:60])
                    break
                except tenant.TenantDraining:
                    raise
                except Exception as e:  # HTTP errors, timeouts, a reply that is not JSON
                    if owner.draining:
                        raise tenant.TenantDraining from e
                    if generation is not None and generation != T().summary_generations.get(c["id"]):
                        break
                    log.warning("summary %s failed: %r", c["id"], e)
                    if delay == 300:
                        c.pop("via_live", None)  # the last try takes the plain summary
                    res = {"conversation": c["id"], "status": "failed", "error": repr(e)[:300]}
                    if delay and not await tenant.retry_when_active(delay):
                        raise tenant.TenantDraining
            # No await between these guards and the write, including fallback/cleanup side effects.
            if generation is not None and generation != T().summary_generations.get(c["id"]):
                continue
            if owner.draining and res["status"] == "failed":
                raise tenant.TenantDraining
            if db.resolve_conversation(c["id"]) != c["id"] or db.kv(f"conversation_revision:{c['id']}") != revision:
                continue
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
                if generation is not None and generation != T().summary_generations.get(c["id"]):
                    continue
                if curated.get("applied") and curated.get("parts"):
                    continue  # split into independent parts (curated_depth=1); each part is queued for its own summary
                if db.resolve_conversation(c["id"]) != c["id"] or db.kv(f"conversation_revision:{c['id']}") != revision:
                    continue
                old = db.summary(c["id"])
                if old and old.get("live_spans"):  # re-apply 改回现场 marked while Curator ran
                    res = summary.keep_live(res, old["live_spans"], rows)
                if curated.get("applied") and curated.get("highlights"):
                    res = {**res, "curated_highlights": curated["highlights"]}
                elif old and old.get("curated_highlights"):
                    res = {**res, "curated_highlights": old["curated_highlights"]}
            media = summary.media_labels(rows, summary.not_live(res))
            if res["status"] == "failed" and old and (old["status"] == "done" or old.get("title") or old.get("todos")):
                with db.tx() as t:
                    db.put_summary({**old, "status": "done", "error": f"[resummarize_failed] {res['error']}"[:300]}, t)
                    late_store.summary_done(c["id"], t)
                ws.note(f"对话 {c['start'][11:19]} 的摘要重新生成失败，保留原来的：{res['error']}", "error")
                continue
            with db.tx() as t:
                if res["status"] == "done":
                    res["todos"] = db.preserve_todos(c["id"], (old or {}).get("todos") or [], res.get("todos") or [], t)
                db.put_summary(res, t)
                res.pop("memories", None)
                res.pop("memories_partial", None)
                late_store.summary_done(c["id"], t)
            if media != summary.media_labels(rows, summary.not_live(old)):
                T().speakers["at"] = 0.0  # media eligibility changed; voiceprints and the pending self card stay intact
            ws.note(f"对话 {c['start'][11:19]} 的摘要" + (f"：{res['title']}" if res["status"] == "done" else f"生成失败：{res['error']}"),
                 "state" if res["status"] == "done" else "error")
            await ws.broadcast({"type": "summary", **res})
            if res["status"] == "done":
                await push_dispatch.emit_for_summary(c, res)
            if res["status"] == "done" and episodes.enabled():
                try:
                    await episodes.evaluate_settled_after_summary(c)
                except Exception as e:
                    log.warning("episodes %s failed: %r", c["id"], e)
            if res["status"] == "done" and res.get("model") and not db.name_hints(c["id"]):
                await name_hints(c, media)
            if res["status"] == "done":
                should_gate = todo_gate.on() and todo_gate.has_ungated(c["id"], res.get("todos"))
                if should_gate:
                    run_resolve_after = todo_gate.active()
                    bg_tg = owner.tg or gate_tg
                    if bg_tg is not None:
                        # Reserve before scheduling so the parent cannot drop the count to zero.
                        owner.active_batches += 1
                        try:
                            bg_tg.start_soon(_gate_background, dict(c), revision, run_resolve_after, owner)
                        except BaseException:
                            owner.active_batches -= 1
                            raise
                    else:
                        await _gate_background(dict(c), revision, run_resolve_after)
                    if not run_resolve_after:
                        await resolve_todos(c)
                else:
                    await resolve_todos(c)
                if await place.place(c):  # tenant "place" only: one more call, only summary.place written
                    await ws.broadcast({"type": "summary", **db.summary(c["id"])})  # the open page shows it
            if res["status"] == "done":  # a profile kept up to date once it exists
                for p in c.get("participants") or []:
                    if p != "我" and not speakers.ANON.fullmatch(p) and db.profile(p):
                        try:
                            await make_profile(p, auto=True)
                        except Exception as e:
                            log.warning("profile %s failed: %r", p, e)

        except tenant.TenantDraining:
            pass  # keep the pending record for recovery
        finally:
            owner.active_batches -= 1
            if c.get("_late"):
                owner.late_queued.discard(c["id"])
        if owner.draining:
            await anyio.sleep_forever()


async def name_hints(c: dict, media: set[str]):
    """What each label was called (hints.py), once per conversation with a summary call (a rename carries them over in
    apply_rename). A failure is logged."""
    if not set(c.get("participants") or []) - {"我", "S?"} - media:
        return
    revision = db.kv(f"conversation_revision:{c['id']}")
    try:
        h = await hints.hints(c, conversation_rows(c), media)
    except Exception as e:
        log.warning("name hints %s failed: %r", c["id"], e)
        return
    if db.resolve_conversation(c["id"]) != c["id"] or db.kv(f"conversation_revision:{c['id']}") != revision:
        return
    db.put_name_hints(h)
    if h["names"]:
        T().speakers["at"] = 0.0
        ws.note(f"对话 {c['start'][11:19]}：听出 {len(h['names'])} 个称呼，可在对话页确认", "state")


async def gate_todos(c: dict, expected_revision=todo_gate._UNSET) -> bool:
    """Run L0-final + 5-dim admission gate on a conversation's un-gated todos (todo_gate.py).
    Only runs when tenant todo_gate is shadow or on; checks revision/alias inside DB tx before writing."""
    if not todo_gate.on():
        return False
    try:
        rows = await todo_gate.evaluate(c, expected_revision=expected_revision)
    except Exception as e:
        log.warning("todo_gate %s failed: %r", c["id"], e)
        return False
    return bool(rows)


def _gate_sem() -> anyio.Semaphore:
    t = T()
    if t.todo_gate_sem is None:
        t.todo_gate_sem = anyio.Semaphore(TODO_GATE_CONCURRENCY)
    return t.todo_gate_sem


async def _gate_background(c: dict, revision, run_resolve: bool, owner: tenant.Tenant | None = None):
    try:
        await _run_gate(c, revision, run_resolve)
    finally:
        if owner is not None:
            owner.active_batches -= 1


async def _run_gate(c: dict, revision, run_resolve: bool):
    """Independent background task for todo_gate so it never blocks summary workers.
    Bounded per tenant by TODO_GATE_CONCURRENCY so simultaneous summary completions do not pile up LLM calls.
    In 'on' mode, runs resolve_todos(c) after Gate finishes so folded items stay out of #347 todo_auto."""
    try:
        async with _gate_sem():
            wrote = await gate_todos(c, expected_revision=revision)
        if wrote and todo_gate.active():
            s = db.summary(c["id"])
            if s and db.resolve_conversation(c["id"]) == c["id"] and db.kv(f"conversation_revision:{c['id']}") == revision:
                await ws.broadcast({"type": "summary", **s})
    except Exception as e:
        log.warning("todo_gate background %s failed: %r", c["id"], e)
    if run_resolve:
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
        took = todo_auto.keep(c, rows, cands, own, res, raw)
    except Exception as e:  # HTTP errors, timeouts, a reply that is not JSON or not in the format
        log.warning("resolve todos %s failed: %r", c["id"], e)
        return
    if closed := [r for r in took if r["kind"] in db.CLOSE]:
        ws.note(f"对话 {c['start'][11:19]}：自动整理了 {len(closed)} 条待办，可在待办页撤销", "state")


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


def age_out_tick(now: dt.datetime | None = None):
    today = account_time.clock().now(now).date().isoformat()
    if db.kv("todo_age_out") != today:
        db.put_kv("todo_age_out", today)
        todo_auto.age_out(today)


async def age_out_loop():
    while True:
        age_out_tick()
        await anyio.sleep(60)
