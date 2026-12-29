"""Each tenant's summaries (a queue and its workers), the names its labels were called, and the daily recap."""
import datetime as dt
import json
import logging
import os

import anyio

from alldayrec import curator
from alldayrec import db
from alldayrec import episodes
from alldayrec import hints
from alldayrec import live
from alldayrec import late_store
from alldayrec import place
from alldayrec import push_dispatch
from alldayrec import recap
from alldayrec import split
from alldayrec import speakers
from alldayrec import summary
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
                except Exception as e:  # HTTP errors, timeouts, a reply that is not JSON
                    if generation is not None and generation != T().summary_generations.get(c["id"]):
                        break
                    log.warning("summary %s failed: %r", c["id"], e)
                    if delay == 300:
                        c.pop("via_live", None)  # the last try takes the plain summary
                    res = {"conversation": c["id"], "status": "failed", "error": repr(e)[:300]}
                    if delay:
                        await anyio.sleep(delay)
            # No await between these guards and the write, including fallback/cleanup side effects.
            if generation is not None and generation != T().summary_generations.get(c["id"]):
                continue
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
                    bg_tg = T().tg or gate_tg
                    if bg_tg is not None:
                        bg_tg.start_soon(_gate_background, dict(c), revision, run_resolve_after)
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

        finally:
            if c.get("_late"):
                T().late_queued.discard(c["id"])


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


async def _gate_background(c: dict, revision, run_resolve: bool):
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


RECAP_AT = os.environ.get("RECAP_AT", "10:00")  # yesterday's recap (recap.py) is written then; empty: never


async def write_recap(day: str) -> dict | None:
    version = [(c["id"], db.kv(f"conversation_revision:{c['id']}"), c["summary"]) for c in db.conversations(day, recap._next(day))]
    r = await recap.make(day)
    after = [(c["id"], db.kv(f"conversation_revision:{c['id']}"), c["summary"]) for c in db.conversations(day, recap._next(day))]
    if after != version:
        return db.kv(f"recap:{day}")
    if r:
        db.put_kv(f"recap:{day}", r)
    return r


RECAP_RETRY_DELAYS = (60, 300, 1800)


async def refresh_stale_recaps(now: dt.datetime | None = None):
    """Three persisted attempts per changed input generation; keep the old recap after exhaustion."""
    now_s = (now or dt.datetime.now()).timestamp()
    for key, body in db.conn().execute("SELECT key,value FROM kv WHERE key LIKE 'recap:%'").fetchall():
        if not body or not json.loads(body).get("stale"):
            continue
        day = key.split(":", 1)[1]
        revision = db.kv(f"recap_revision:{day}") or 0
        retry = db.kv(f"recap_retry:{day}") or {}
        if retry.get("revision") != revision:
            retry = {"revision": revision, "tries": 0, "next": 0}
        if retry["tries"] >= len(RECAP_RETRY_DELAYS):
            if not retry.get("logged"):
                db.put_kv(f"recap_retry:{day}", {**retry, "logged": True})
                log.warning("stale recap %s: stopped after %d attempts (%s)", day, retry["tries"], retry.get("error") or "interrupted")
            continue
        if now_s < retry["next"]:
            continue
        if any((c["summary"] or {}).get("status") != "done" or (c["summary"] or {}).get("error")
               for c in db.conversations(day, recap._next(day))):
            continue
        # Charge before sending: cancellation/deploy after the provider accepted a request must not reset its budget.
        tries = retry["tries"] + 1
        attempt = {"revision": revision, "tries": tries, "next": now_s + RECAP_RETRY_DELAYS[tries - 1]}
        db.put_kv(f"recap_retry:{day}", attempt)
        try:
            result = await write_recap(day)
            if not result or result.get("stale"):
                raise RuntimeError("recap input changed")
        except Exception as e:
            db.put_kv(f"recap_retry:{day}", {**attempt, "error": type(e).__name__, "logged": tries == len(RECAP_RETRY_DELAYS)})
            if tries == len(RECAP_RETRY_DELAYS):
                log.warning("stale recap %s: stopped after %d attempts (%s)", day, tries, type(e).__name__)
        else:
            db.put_kv(f"recap_retry:{day}", None)


async def recap_loop():
    """Yesterday's recap at RECAP_AT, or at the start once that has passed and it is missing (a day without summaries
    gets none); a failed one is tried again in an hour."""
    at = dt.time.fromisoformat(RECAP_AT)
    while True:
        now = dt.datetime.now()
        if db.kv("todo_age_out") != (today := now.date().isoformat()):  # once a day, before the recap counts what closed
            db.put_kv("todo_age_out", today)  # first: one that fails is tried tomorrow, not every minute
            try:
                todo_auto.age_out(today)
            except Exception as e:  # a locked store: the recaps go on
                log.warning("todo age-out %s failed: %r", today, e)
        await refresh_stale_recaps(now)
        day = (now.date() - dt.timedelta(days=1)).isoformat()
        if now.time() >= at and db.kv(f"recap:{day}") is None:
            try:
                await write_recap(day)
            except Exception as e:  # HTTP errors, timeouts, a reply that is not JSON
                log.warning("recap %s failed: %r", day, e)
                await anyio.sleep(3600)
                continue
        nxt = dt.datetime.combine(now.date() + dt.timedelta(days=now.time() >= at), at)
        await anyio.sleep(min(60.0, max(1.0, (nxt - dt.datetime.now()).total_seconds())))
