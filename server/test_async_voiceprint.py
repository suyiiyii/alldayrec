"""Regression tests for text-first finalization + asynchronous voiceprint backfill decoupling (Plan B).

Covers:
1. Slow (10 s) or failing remote `/embed` does not block primary finalization (< 1 s after ASR),
   cursor advancement (`done_to`), conversation closing, LLM summary, or silent push dispatch.
2. Async voiceprint backfill idempotently updates speaker, speaker_confidence, `seg_emb`, `music`,
   and conversation participants after remote recovery, and broadcasts existing WS `final` /
   `conversation` refresh events.
3. Manual speaker edits (`apply_rename`, `rename_sentence`, and in-flight TOCTOU race during slow
   `/embed`) are never overwritten; deleted conversations/rows are safely skipped.
4. Async backfill triggers 0 duplicate silent pushes and 0 duplicate LLM summary calls.
5. Persistent `voiceprint_jobs` queue resumes cleanly across full pipeline/worker/DB restarts
   without re-calling ASR or blocking new recordings.
6. `voiceprints.policy_allows_embed() == False`, mid-flight `clear_voiceprints()` (`matching_stamp`
   change), and `retention=0` missing audio gracefully skip without infinite retry loops.
7. Multi-tenant concurrent execution and clean cancellation on `server.unregister_tenant` without
   leaked tasks or cross-tenant leakage.
8. `draft_pass` never blocks on slow `/embed`.
9. Seamless schema upgrade on legacy `live.db` lacking `sentences.speaker_manual` and
   `voiceprint_jobs`.
"""
from __future__ import annotations

import datetime as dt
import json
import sqlite3
import threading
import time

import anyio
import anyio.to_thread
import numpy as np
import pytest

from alldayrec import (
    asr,
    audio,
    core,
    db,
    device_pipeline,
    infer,
    monitor,
    people,
    push_dispatch,
    retention,
    server,
    summaries,
    summary,
    tenant,
    threads,
    voiceprint_backfill,
    voiceprints,
    ws,
)
from alldayrec.tenant import T
from test_backlog import DEVICE, PIECE_S, SR, hear, heard, rig, save, tone, wav


@pytest.fixture(autouse=True)
def _isolate_loop_stall_monitor(monkeypatch):
    """P2-13: Disable `monitor.LOOP_STALL_MS` in tests that start `server.lifespan` so the
    background `loop_stalls` task never pollutes process-global `perf._minute` for later tests."""
    monkeypatch.setattr(monitor, "LOOP_STALL_MS", 0)


OWNER_VEC = np.array([1.0, 0.0, 0.0, 0.0], dtype=np.float32)
OTHER_VEC = np.array([0.0, 1.0, 0.0, 0.0], dtype=np.float32)


def _tone_idx(y: np.ndarray) -> int:
    return round((float(np.median(np.abs(y.astype(np.int32)))) - 1000) / 50)


def _seed_conversation(t0: dt.datetime, count: int = 4, *, gap_s: int = 2, dur_s: int = 3, device: str = DEVICE) -> dt.datetime:
    """Write `count` utterances of `dur_s` seconds separated by `gap_s` seconds into `device`, plus `end_at`."""
    parts = [np.zeros(2 * SR, np.int16)]
    for i in range(count):
        parts.append(tone(i, dur_s))
        parts.append(np.zeros(gap_s * SR, np.int16))
    pcm = np.concatenate(parts)
    end = t0 + dt.timedelta(seconds=len(pcm) / SR)
    audio.save(device, int(t0.timestamp() * 1000), wav(pcm), "audio/wav")
    db.put_kv(f"end_at:{device}", core.iso(end))
    return end


def _fake_summary_factory(calls: list[str]):
    async def fake_summarize(c: dict, rows: list[dict], tags: list[str]):
        calls.append(c["id"])
        return {
            "conversation": c["id"],
            "status": "done",
            "title": "Quick Sync",
            "summary": "Discussed timeline and finalized deliverables.",
            "people": [{"who": r.get("speaker") or "S?", "points": ["spoke"]} for r in rows[:1]],
            "todos": [],
            "decisions": [],
            "tags": [],
            "created_at": dt.datetime.now().isoformat(timespec="seconds"),
            "model": "fake-llm",
        }
    return fake_summarize


class _RecordingPushDispatcher:
    def __init__(self):
        self.events: list[push_dispatch.LiveSummaryEvent] = []

    async def dispatch_live_summary(self, event: push_dispatch.LiveSummaryEvent) -> None:
        self.events.append(event)


class _TogglePolicy:
    def __init__(self, allowed: bool = True):
        self.allowed = allowed

    def evaluate(self, tenant_id, headers=None, *, client_ip=None):
        return voiceprints.VoiceprintPolicyDecision(
            allowed=self.allowed,
            enabled=self.allowed,
            geo_blocked=False,
            allow_other=self.allowed,
            reason="ok" if self.allowed else "disabled",
        )

    def on_voiceprints_cleared(self, tenant_id):
        return None

    def is_public_path(self, scope):
        return False

    def router(self):
        return None


def test_slow_embed_does_not_block_finalization_summary_or_push(tmp_path, monkeypatch):
    """When remote /embed stalls for 10 s (or errors), the primary path still finishes finalization,
    advances done_to, closes the conversation, generates the LLM summary, and dispatches the silent
    live-summary push in < 1.0 s."""
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    monkeypatch.setattr(summary, "MIN_SPEECH_S", 3)
    monkeypatch.setattr(voiceprint_backfill, "POLL_INTERVAL_S", 0.05)

    embed_started = threading.Event()
    release_embed = threading.Event()

    def slow_embed(x):
        embed_started.set()
        release_embed.wait(timeout=10.0)
        return OWNER_VEC

    monkeypatch.setitem(core.state, "embed", slow_embed)
    llm_calls: list[str] = []
    monkeypatch.setattr(summary, "summarize", _fake_summary_factory(llm_calls))
    dispatcher = _RecordingPushDispatcher()
    push_dispatch.register_push_dispatcher(dispatcher)

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 30)
    end = _seed_conversation(t0, count=4)

    try:
        async def run():
            t_start = time.perf_counter()
            async with anyio.create_task_group() as tg:
                tg.start_soon(device_pipeline.pipeline, DEVICE)
                tg.start_soon(summaries.summary_worker)
                tg.start_soon(voiceprint_backfill.loop)
                with anyio.fail_after(3.0):
                    while not dispatcher.events or db.kv(f"end_at:{DEVICE}") is not None:
                        await anyio.sleep(0.02)
                elapsed = time.perf_counter() - t_start
                # Primary path must finish well under 1 s while /embed is still stalled.
                assert elapsed < 1.0, f"primary path took {elapsed:.2f}s"
                assert T().devices[DEVICE].done_to is not None
                assert T().devices[DEVICE].done_to >= end - dt.timedelta(milliseconds=50)
                rows = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=5)), source=DEVICE)
                assert [r["text"] for r in rows] == ["0", "1", "2", "3"]
                assert all(r["speaker"] == "S1" for r in rows), rows
                assert len(llm_calls) == 1
                assert len(dispatcher.events) == 1
                assert dispatcher.events[0].payload.event == "active"
                assert db.has_pending_voiceprints(DEVICE, "", "~")
                release_embed.set()
                with anyio.fail_after(5.0):
                    while db.has_pending_voiceprints(DEVICE, "", "~"):
                        await anyio.sleep(0.02)
                tg.cancel_scope.cancel()

        anyio.run(run)
    finally:
        release_embed.set()
        push_dispatch.register_push_dispatcher(None)

    rows = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=5)), source=DEVICE)
    assert [r["speaker"] for r in rows] == ["我", "我", "我", "我"], rows
    assert all(r["speaker_confidence"] >= 0.99 for r in rows), rows
    assert len(llm_calls) == 1, "backfill must not re-trigger LLM summary"
    assert len(dispatcher.events) == 1, "backfill must not re-trigger silent push"


def test_backfill_idempotent_fields_seg_emb_music_ws_and_zero_repush(tmp_path, monkeypatch):
    """After remote inference recovers from transient errors, async backfill idempotently writes
    speaker, speaker_confidence, seg_emb, music=1, refreshes conversation participants, broadcasts
    existing WS `final` and `conversation` messages, and triggers 0 duplicate push or LLM calls."""
    async def engine(x, partial=None):
        return [{**g, "speaker": None} for g in heard(x)]

    rig(tmp_path, monkeypatch, engine)
    T().watch_until = 0.0
    T().seg_emb = True
    monkeypatch.setattr(summary, "MIN_SPEECH_S", 3)
    monkeypatch.setattr(voiceprint_backfill, "POLL_INTERVAL_S", 0.05)
    monkeypatch.setattr(voiceprint_backfill, "RETRY_BACKOFF_S", (0.05, 0.1))

    llm_calls: list[str] = []
    monkeypatch.setattr(summary, "summarize", _fake_summary_factory(llm_calls))
    dispatcher = _RecordingPushDispatcher()
    push_dispatch.register_push_dispatcher(dispatcher)

    ws_msgs: list[dict] = []
    real_broadcast = ws.broadcast

    async def capture_ws(msg: dict):
        ws_msgs.append(msg)
        await real_broadcast(msg)

    monkeypatch.setattr(ws, "broadcast", capture_ws)

    fail_first = {"left": 2}

    def flaky_embed(y):
        if fail_first["left"] > 0:
            fail_first["left"] -= 1
            raise RuntimeError("temporary 503 outage")
        idx = _tone_idx(y)
        return OWNER_VEC if idx in (0, 1, 2) else OTHER_VEC

    def music_fn(y):
        return _tone_idx(y) == 3

    monkeypatch.setitem(core.state, "embed", flaky_embed)
    monkeypatch.setitem(core.state, "music", music_fn)

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 30)
    end = _seed_conversation(t0, count=4)

    try:
        async def run():
            async with anyio.create_task_group() as tg:
                tg.start_soon(device_pipeline.pipeline, DEVICE)
                tg.start_soon(summaries.summary_worker)
                with anyio.fail_after(5.0):
                    while not dispatcher.events or db.kv(f"end_at:{DEVICE}") is not None:
                        await anyio.sleep(0.02)
                tg.cancel_scope.cancel()

            # Before backfill: all speakers are anonymous S? (ASR had no engine_speaker).
            before_rows = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=5)), source=DEVICE)
            assert [r["speaker"] for r in before_rows] == ["S?", "S?", "S?", "S?"]
            assert len(llm_calls) == 1 and len(dispatcher.events) == 1
            ws_msgs.clear()

            # Now run backfill until all pending jobs settle (retried past transient outage).
            async with anyio.create_task_group() as tg:
                tg.start_soon(voiceprint_backfill.loop)
                with anyio.fail_after(5.0):
                    while db.has_pending_voiceprints(DEVICE, "", "~"):
                        await anyio.sleep(0.02)
                tg.cancel_scope.cancel()

            # Re-running backfill is a pure no-op (strictly idempotent).
            assert await voiceprint_backfill.process_pending_once(device=DEVICE) == 0

        anyio.run(run)
    finally:
        push_dispatch.register_push_dispatcher(None)

    rows = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=5)), source=DEVICE)
    assert [r["speaker"] for r in rows] == ["我", "我", "我", "S1"], rows
    assert all(r["speaker_confidence"] > 0.9 for r in rows), rows
    assert rows[3].get("music") == 1 and all(not r.get("music") for r in rows[:3]), rows

    convs = db.conversations()
    assert len(convs) == 1 and set(convs[0]["participants"]) == {"我", "S1"}, convs

    seg_count = db.conn().execute("SELECT COUNT(*) FROM seg_emb").fetchone()[0]
    assert seg_count == 4, seg_count

    assert any(m.get("type") == "final" for m in ws_msgs), ws_msgs
    assert any(m.get("type") == "conversation" and m.get("id") == convs[0]["id"] for m in ws_msgs), ws_msgs

    # Zero duplicate summary / push calls after backfill.
    assert len(llm_calls) == 1, llm_calls
    assert len(dispatcher.events) == 1, dispatcher.events


def test_manual_speaker_edits_and_deleted_rows_are_never_overwritten(tmp_path, monkeypatch):
    """Covers:
    - Manual label rename (`apply_rename`) before backfill;
    - Manual single-sentence speaker fix (`rename_sentence`) arriving WHILE slow `/embed` is in flight;
    - Deleted conversation/rows skipped cleanly without errors."""
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    monkeypatch.setattr(summary, "MIN_SPEECH_S", 3)

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 120)
    end1 = _seed_conversation(t0, count=4)

    async def finalize_only():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(finalize_only)
    convs = db.conversations()
    assert len(convs) == 1
    conv_id = convs[0]["id"]
    rows = db.sentences(core.iso(t0), core.iso(end1 + dt.timedelta(seconds=5)), source=DEVICE)
    assert len(rows) == 4

    # 1. Manually fix row 0 BEFORE backfill runs.
    r0_rec = db.sentence_refs(rows[0]["id"], DEVICE)[0]
    anyio.run(people.rename_sentence, db.conversation(conv_id), dict(r0_rec), conv_id, "Alice")

    # 2. Manually fix row 1 WHILE /embed is in flight (TOCTOU race).
    in_embed = threading.Event()
    proceed_embed = threading.Event()

    def raced_embed(y):
        if _tone_idx(y) == 1:
            in_embed.set()
            proceed_embed.wait(timeout=5.0)
        return OWNER_VEC

    monkeypatch.setitem(core.state, "embed", raced_embed)

    async def run_race():
        async def mutate_mid_flight():
            await anyio.to_thread.run_sync(in_embed.wait, 5.0)
            r1_rec = db.sentence_refs(rows[1]["id"], DEVICE)[0]
            await people.rename_sentence(db.conversation(conv_id), dict(r1_rec), conv_id, "Bob")
            proceed_embed.set()

        async with anyio.create_task_group() as tg:
            tg.start_soon(voiceprint_backfill.process_pending_once, )
            tg.start_soon(mutate_mid_flight)

    anyio.run(run_race)

    after = db.sentences(core.iso(t0), core.iso(end1 + dt.timedelta(seconds=5)), source=DEVICE)
    assert after[0]["speaker"] == "Alice", "pre-backfill manual edit must never be overwritten"
    assert after[1]["speaker"] == "Bob", "in-flight manual edit must never be overwritten"
    assert after[2]["speaker"] in ("我", "S1") and after[3]["speaker"] in ("我", "S1"), after

    # 3. Deleted row / conversation is safely skipped even if job still exists.
    t2 = dt.datetime.fromtimestamp(round(time.time()) - 30)
    _seed_conversation(t2, count=2, device="LR-DEL")
    with db.tx() as t:
        rids = db.insert_sentences(t, [{
            "id": "f-deleted-1",
            "start": core.iso(t2),
            "end": core.iso(t2 + dt.timedelta(seconds=3)),
            "speaker": "S1",
            "speaker_confidence": 0.0,
            "text": "gone",
            "source": "LR-DEL",
            "engine": "test",
            "shown_at": core.iso(t2),
        }])
        db.enqueue_voiceprint_jobs(t, "LR-DEL", [{
            "id": "f-deleted-1",
            "start": core.iso(t2),
            "end": core.iso(t2 + dt.timedelta(seconds=3)),
            "speaker": "S1",
        }], rids, ["SPEAKER_0"])
        t.execute("DELETE FROM sentences WHERE id = 'f-deleted-1'")

    monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)
    processed = anyio.run(voiceprint_backfill.process_pending_once)
    assert processed >= 1
    job = db.conn().execute("SELECT status, reason FROM voiceprint_jobs WHERE sentence_id = 'f-deleted-1'").fetchone()
    assert tuple(job) == ("skipped", "deleted")


def test_restart_resumes_pending_voiceprints_without_repeating_asr(tmp_path, monkeypatch):
    """Pending voiceprint jobs persisted in live.db resume cleanly after a full pipeline/worker/DB
    restart without re-running ASR or blocking new recordings."""
    asr_calls: list[list[str]] = []

    async def engine(x, partial=None):
        segs = heard(x)
        asr_calls.append([g["text"] for g in segs])
        return segs

    rig(tmp_path, monkeypatch, engine)
    T().watch_until = 0.0
    monkeypatch.setitem(core.state, "embed", lambda y: (_ for _ in ()).throw(RuntimeError("down during run 1")))

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 120)
    end = _seed_conversation(t0, count=4)

    async def run_phase1():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(run_phase1)
    assert len(asr_calls) == 1
    assert db.has_pending_voiceprints(DEVICE, "", "~")

    # Simulate full service restart: clear in-memory caches, close DB connection, re-open DB.
    db_path = T().db
    T().voiceprint_cache.clear()
    db.close_thread()
    restarted_tenant = db.open_db(db_path)
    restarted_tenant.watch_until = 0.0
    monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)

    async def run_phase2():
        async with anyio.create_task_group() as tg:
            tg.start_soon(voiceprint_backfill.loop)
            with anyio.fail_after(5.0):
                while db.has_pending_voiceprints(DEVICE, "", "~"):
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(run_phase2)
    assert len(asr_calls) == 1, "restart resume must never re-call paid ASR"
    rows = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=5)), source=DEVICE)
    assert [r["speaker"] for r in rows] == ["我", "我", "我", "我"], rows


def test_policy_disabled_wipe_stamp_and_zero_retention_skip_gracefully(tmp_path, monkeypatch):
    """Covers:
    - `policy_allows_embed() == False` marks pending jobs `skipped (policy_disabled)` with 0 embed calls;
    - `retention=0` missing audio marks pending jobs `skipped (audio_missing)` without infinite retry;
    - `clear_voiceprints()` mid-flight discards stale embeddings via `matching_stamp()` guard."""
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0

    # Case A: policy_allows_embed() == False
    embed_calls = []
    monkeypatch.setitem(core.state, "embed", lambda y: embed_calls.append(1) or OWNER_VEC)
    policy = _TogglePolicy(allowed=False)
    prev_policy = voiceprints.set_policy_provider(policy)
    try:
        t0 = dt.datetime.fromtimestamp(round(time.time()) - 180)
        _seed_conversation(t0, count=3)

        async def fin_only():
            async with anyio.create_task_group() as tg:
                tg.start_soon(device_pipeline.pipeline, DEVICE)
                with anyio.fail_after(5.0):
                    while db.kv(f"end_at:{DEVICE}") is not None:
                        await anyio.sleep(0.02)
                tg.cancel_scope.cancel()

        anyio.run(fin_only)
        n = anyio.run(voiceprint_backfill.process_pending_once)
        assert n == 3
        assert embed_calls == []
        statuses = {tuple(r) for r in db.conn().execute("SELECT status, reason FROM voiceprint_jobs")}
        assert statuses == {("skipped", "policy_disabled")}, statuses
        assert anyio.run(voiceprint_backfill.process_pending_once) == 0

        # Case B: retention=0 already purged audio -> audio_missing skip (no infinite retry)
        policy.allowed = True
        t1 = dt.datetime.fromtimestamp(round(time.time()) - 90)
        end1 = _seed_conversation(t1, count=2)
        anyio.run(fin_only)
        db.set_audio_retention_days(0)
        retention.enforce_audio_retention(int((end1 + dt.timedelta(seconds=5)).timestamp() * 1000), require_voiced=False)
        assert db.conn().execute("SELECT COUNT(*) FROM pieces WHERE device = ?", (DEVICE,)).fetchone()[0] == 0

        n2 = anyio.run(voiceprint_backfill.process_pending_once)
        assert n2 == 2
        assert embed_calls == []
        reasons = [r[0] for r in db.conn().execute(
            "SELECT reason FROM voiceprint_jobs WHERE sentence_start >= ?", (core.iso(t1),)
        )]
        assert reasons == ["audio_missing", "audio_missing"], reasons
        assert anyio.run(voiceprint_backfill.process_pending_once) == 0

        # Case C: clear_voiceprints() mid-flight -> matching_stamp changed -> zero dirty write
        db.set_audio_retention_days(None)
        T().seg_emb = True
        t2 = dt.datetime.fromtimestamp(round(time.time()) - 30)
        end2 = _seed_conversation(t2, count=3)
        anyio.run(fin_only)

        entered = threading.Event()
        cont = threading.Event()

        def wipe_during_embed(y):
            entered.set()
            cont.wait(timeout=5.0)
            return OWNER_VEC

        monkeypatch.setitem(core.state, "embed", wipe_during_embed)

        async def run_wipe_race():
            async def trigger_wipe():
                await anyio.to_thread.run_sync(entered.wait, 5.0)
                await anyio.to_thread.run_sync(voiceprints.clear_voiceprints)
                cont.set()

            async with anyio.create_task_group() as tg:
                tg.start_soon(voiceprint_backfill.process_pending_once)
                tg.start_soon(trigger_wipe)

        anyio.run(run_wipe_race)
        # Stale OWNER_VEC must NEVER be written back after biometric wipe!
        rows2 = db.sentences(core.iso(t2), core.iso(end2 + dt.timedelta(seconds=5)), source=DEVICE)
        assert all(r["speaker"] != "我" for r in rows2), rows2
        assert db.conn().execute("SELECT COUNT(*) FROM seg_emb").fetchone()[0] == 0
    finally:
        voiceprints.set_policy_provider(prev_policy)


def test_multitenant_concurrent_and_clean_unregister_cancellation(tmp_path, monkeypatch):
    """Two dynamically registered tenants run `voiceprint_backfill.loop` concurrently inside
    `server.lifespan`; unregistering tenant A while its `/embed` is stalled cancels cleanly without
    leaking tasks or disrupting tenant B."""
    seed_dir = tmp_path / "seed"
    seed_dir.mkdir()
    rig(seed_dir, monkeypatch, hear)
    monkeypatch.setattr(core, "TENANTS", [])
    monkeypatch.setattr(voiceprint_backfill, "POLL_INTERVAL_S", 0.05)

    a_in_embed = threading.Event()
    a_release = threading.Event()
    b_done = threading.Event()

    def tenant_embed(y):
        cur = tenant.T().id
        if cur == "ta":
            a_in_embed.set()
            a_release.wait(timeout=3.0)
            return OWNER_VEC
        b_done.set()
        return OWNER_VEC

    monkeypatch.setitem(core.state, "embed", tenant_embed)

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 40)

    def seed_tenant(t: tenant.Tenant):
        tenant.enter(t)
        np.savez(t.data / "owner-redimnet2.npz", owner=OWNER_VEC)
        _seed_conversation(t0, count=3, device="mic")

    try:
        async def run():
            async with server.lifespan(server.app):
                ta = await server.register_tenant({
                    "id": "ta",
                    "token": "tok-a",
                    "data": tmp_path / "ta",
                    "recordings": tmp_path / "ta/rec",
                })
                tb = await server.register_tenant({
                    "id": "tb",
                    "token": "tok-b",
                    "data": tmp_path / "tb",
                    "recordings": tmp_path / "tb/rec",
                })
                tenant.call(ta, seed_tenant, ta)
                tenant.call(tb, seed_tenant, tb)

                # Wait until tenant A is mid-embed and tenant B completes backfill.
                with anyio.fail_after(10.0):
                    while not a_in_embed.is_set() or tenant.call(tb, lambda: db.has_pending_voiceprints("mic", "", "~") or not db.sentences("", "~", source="mic")):
                        await anyio.sleep(0.05)

                # Unregister tenant A while its /embed is in flight (release shortly so thread exits cleanly).
                async def release_soon():
                    await anyio.sleep(0.1)
                    a_release.set()

                async with anyio.create_task_group() as tg:
                    tg.start_soon(release_soon)
                    removed = await server.unregister_tenant("ta", timeout=5.0)
                assert removed is ta and ta.closed and ta.stopped.is_set()
                assert not ta.voiceprint_cache

                # Tenant B remains healthy and unaffected.
                b_rows = tenant.call(tb, db.sentences, core.iso(t0), "~", False, "mic")
                assert [r["speaker"] for r in b_rows] == ["我", "我", "我"], b_rows

                removed_b = await server.unregister_tenant("tb", timeout=5.0)
                assert removed_b is tb and tb.stopped.is_set()

        anyio.run(run)
    finally:
        a_release.set()


def test_draft_pass_does_not_block_on_slow_embed(tmp_path, monkeypatch):
    """`draft_pass` publishes live drafts immediately without calling `/embed`, so a slow or hung
    inference backend never stalls live drafts or starves `threads.INFER`."""
    rig(tmp_path, monkeypatch, hear)
    embed_called = []
    monkeypatch.setitem(core.state, "embed", lambda y: embed_called.append(1) or (time.sleep(5) or OWNER_VEC))

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 5)
    pcm = np.concatenate([tone(0, 2), np.zeros(3 * SR, np.int16)])
    for k in range(5):
        save(t0 + dt.timedelta(seconds=k), wav(pcm[k * SR:(k + 1) * SR]))

    async def run():
        t_start = time.perf_counter()
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(3.0):
                while not db.drafts("", None, DEVICE):
                    await anyio.sleep(0.05)
            elapsed = time.perf_counter() - t_start
            assert elapsed < 2.0, f"draft_pass took {elapsed:.2f}s"
            assert embed_called == [], "draft_pass must never call /embed"
            tg.cancel_scope.cancel()

    anyio.run(run)


def test_legacy_db_migration_adds_speaker_manual_and_voiceprint_jobs(tmp_path):
    """Upgrading a pre-Plan-B SQLite database adds `sentences.speaker_manual` (default 0) and
    `voiceprint_jobs` cleanly without touching existing rows."""
    db_path = tmp_path / "legacy.db"
    with sqlite3.connect(db_path) as c:
        c.execute(
            "CREATE TABLE sentences (id TEXT NOT NULL, start TEXT NOT NULL, end TEXT NOT NULL, "
            "speaker TEXT, speaker_confidence REAL, text TEXT, source TEXT, engine TEXT, "
            "shown_at TEXT, dictation TEXT)"
        )
        c.execute(
            "INSERT INTO sentences (id, start, end, speaker, text, source) "
            "VALUES ('f1', '2026-10-24T10:00:00', '2026-10-24T10:00:02', '我', '历史句子', 'mic')"
        )
    db.open_db(db_path)
    db.init()
    cols = [r[1] for r in db.conn().execute("PRAGMA table_info(sentences)")]
    assert "speaker_manual" in cols
    row = db.conn().execute("SELECT id, speaker, speaker_manual FROM sentences WHERE id = 'f1'").fetchone()
    assert tuple(row) == ("f1", "我", 0)
    tables = {r[0] for r in db.conn().execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    assert "voiceprint_jobs" in tables


# ---------------------------------------------------------------------------
# SU-1586 Independent Review Regression Tests (P0-1/P0-2, P1-3..P1-10, P2-1/P2-2)
# ---------------------------------------------------------------------------


def test_p0_1_unregister_during_sustained_remote_outage_stops_outbound_audio(tmp_path, monkeypatch):
    """P0-1: With circuit breaker OFF and remote infer permanently returning 503, `unregister_tenant`
    stops `voiceprint_backfill.loop` cleanly within timeout and sends zero outbound requests after close."""
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    from alldayrec import compute
    from test_compute import TOKEN

    seed_dir = tmp_path / "seed"
    seed_dir.mkdir()
    rig(seed_dir, monkeypatch, hear)
    monkeypatch.setattr(core, "TENANTS", [])
    monkeypatch.setattr(compute, "BACKOFF_S", (0.2, 0.5))
    monkeypatch.setattr(voiceprint_backfill, "POLL_INTERVAL_S", 0.05)
    monkeypatch.setattr(voiceprint_backfill, "RETRY_BACKOFF_S", (0.05, 0.2))

    req_lock = threading.Lock()
    post_count = 0
    post_after_unreg = 0
    unregistered = threading.Event()

    class OutageHandler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            self.send_response(503)
            self.end_headers()

        def do_POST(self):
            nonlocal post_count, post_after_unreg
            n = int(self.headers.get("Content-Length") or 0)
            if n:
                self.rfile.read(n)
            with req_lock:
                post_count += 1
                if unregistered.is_set():
                    post_after_unreg += 1
            self.send_response(503)
            self.end_headers()

    httpd = ThreadingHTTPServer(("127.0.0.1", 0), OutageHandler)
    srv_thread = threading.Thread(target=httpd.serve_forever, daemon=True)
    srv_thread.start()
    try:
        url = f"http://127.0.0.1:{httpd.server_port}"
        remote = compute.Remote(url, TOKEN, 1.0, fail_fast=False)
        remote.ok = True  # hit POST /embed and /music directly
        monkeypatch.setitem(core.state, "embed", remote.embed)
        monkeypatch.setitem(core.state, "music", remote.music)

        t0 = dt.datetime.fromtimestamp(round(time.time()) - 40)

        async def run():
            async with server.lifespan(server.app):
                ta = await server.register_tenant({
                    "id": "unreg-outage",
                    "token": "tok-u",
                    "data": tmp_path / "ta",
                    "recordings": tmp_path / "ta/rec",
                })
                tenant.call(ta, lambda: _seed_conversation(t0, count=3, device="mic"))

                with anyio.fail_after(10.0):
                    while post_count == 0 or not tenant.call(ta, lambda: db.has_pending_voiceprints("mic", "", "~")):
                        await anyio.sleep(0.05)

                t_unreg = time.perf_counter()
                removed = await server.unregister_tenant("unreg-outage", timeout=3.0)
                elapsed = time.perf_counter() - t_unreg
                unregistered.set()
                assert removed is ta and ta.closed and ta.stop_event.is_set()
                assert ta.stopped is not None and ta.stopped.is_set(), "tenant must stop cleanly during outage"
                assert elapsed < 3.0, f"unregister took too long: {elapsed:.2f}s"

                # Wait past backoff window to prove no orphaned task sends another request.
                await anyio.sleep(0.6)
                assert post_after_unreg == 0, f"sent {post_after_unreg} requests after unregister!"

        anyio.run(run)
    finally:
        httpd.shutdown()
        httpd.server_close()


def test_p0_2_clear_voiceprints_aborts_in_flight_batch_and_never_reverts_skipped(tmp_path, monkeypatch):
    """P0-2: Calling `clear_voiceprints()` while sentence 0 of a 3-sentence batch is in `/embed`
    immediately aborts sentences 1 and 2 (0 embed calls for them), and even if sentence 0 fails
    with a timeout/503, its `skipped (voiceprints_cleared)` status is never overwritten back to `pending`."""
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    t0 = dt.datetime.fromtimestamp(round(time.time()) - 60)
    _seed_conversation(t0, count=3)

    async def fin_only():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(fin_only)

    entered = threading.Event()
    release = threading.Event()
    embedded_indices: list[int] = []

    def failing_first_embed(y):
        idx = _tone_idx(y)
        embedded_indices.append(idx)
        if idx == 0:
            entered.set()
            release.wait(timeout=5.0)
            raise TimeoutError("simulated timeout after wipe")
        return OWNER_VEC

    monkeypatch.setitem(core.state, "embed", failing_first_embed)

    async def run_wipe():
        async def trigger_wipe():
            await anyio.to_thread.run_sync(entered.wait, 5.0)
            await anyio.to_thread.run_sync(voiceprints.clear_voiceprints)
            release.set()

        async with anyio.create_task_group() as tg:
            tg.start_soon(voiceprint_backfill.process_pending_once)
            tg.start_soon(trigger_wipe)

    anyio.run(run_wipe)

    # Sentences 1 and 2 must NEVER reach /embed after clear_voiceprints().
    assert embedded_indices == [0], f"stale batch continued calling /embed: {embedded_indices}"
    # Every job must remain skipped/voiceprints_cleared — NEVER reverted to pending!
    rows = [
        tuple(r) for r in db.conn().execute(
            "SELECT status, reason FROM voiceprint_jobs ORDER BY sentence_start"
        )
    ]
    assert rows == [("skipped", "voiceprints_cleared")] * 3, rows


def test_p1_3_replayed_same_sentence_id_not_overwritten_by_stale_batch(tmp_path, monkeypatch):
    """P1-3: If `replace_sentences` re-inserts the same `sentence_id` (and rowid) with `allow_owner=0`
    while an older `allow_owner=1` batch is in flight, the stale batch's `job_version` mismatch
    prevents it from overwriting the replayed row or marking the new job `done`."""
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    t0 = dt.datetime.fromtimestamp(round(time.time()) - 60)
    end = _seed_conversation(t0, count=3)

    async def fin_only():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(fin_only)
    orig_rows = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=5)), source=DEVICE)
    assert len(orig_rows) == 3

    in_embed = threading.Event()
    release = threading.Event()

    def slow_embed(y):
        if _tone_idx(y) == 0:
            in_embed.set()
            release.wait(timeout=5.0)
        return OWNER_VEC

    monkeypatch.setitem(core.state, "embed", slow_embed)

    async def run_replay_race():
        async def replay_mid_flight():
            await anyio.to_thread.run_sync(in_embed.wait, 5.0)
            # Re-insert exact same sentence IDs with allow_owner=0 (fresh job_version).
            lo = orig_rows[0]["start"]
            hi = core.iso(dt.datetime.fromisoformat(orig_rows[-1]["end"]) + dt.timedelta(milliseconds=1))
            with db.tx() as t:
                rids = db.replace_sentences(t, lo, hi, [{**r, "speaker": "S?"} for r in orig_rows], DEVICE)
                db.enqueue_voiceprint_jobs(
                    t, DEVICE, [{**r, "speaker": "S?"} for r in orig_rows], rids,
                    ["SPEAKER_0"] * len(orig_rows), allow_owner=False, piece_key=lo,
                )
            release.set()

        async with anyio.create_task_group() as tg:
            tg.start_soon(voiceprint_backfill.process_pending_once)
            tg.start_soon(replay_mid_flight)

    anyio.run(run_replay_race)

    # Stale batch must NOT have overwritten the replayed allow_owner=0 rows with "我" or marked them done!
    after_stale = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=5)), source=DEVICE)
    assert [r["speaker"] for r in after_stale] == ["S?", "S?", "S?"], after_stale
    statuses = [r[0] for r in db.conn().execute("SELECT status FROM voiceprint_jobs ORDER BY sentence_start")]
    assert statuses == ["pending", "pending", "pending"], statuses

    # Now run the fresh allow_owner=0 jobs: they must label S1 (never "我")!
    monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)
    anyio.run(voiceprint_backfill.process_pending_once)
    final_rows = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=5)), source=DEVICE)
    assert all(r["speaker"] != "我" for r in final_rows), final_rows
    assert [r["speaker"] for r in final_rows] == ["S1", "S1", "S1"], final_rows


def test_p1_4_allow_owner_per_row_isolation_cache_boundary_and_piece_scoped_engine(tmp_path, monkeypatch):
    """P1-4:
    (a) Mixed `allow_owner = [0, 1, 1]` on the same voice never labels the `allow_owner=0` row '我'
        (and never lends its vote to promote the 2 `allow_owner=1` rows past MIN_ME=3);
    (b) Closing conversation A and starting conversation B 3 s later never leaks A's cached vectors;
    (c) Same `engine_speaker='SPEAKER_0'` in two different pieces does not chain different voices."""
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)

    # (a) Mixed allow_owner = [0, 1, 1]
    t0 = dt.datetime.fromtimestamp(round(time.time()) - 300)
    end = _seed_conversation(t0, count=3, dur_s=4)

    async def fin_only():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(fin_only)
    rows_a = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=2)), source=DEVICE)
    with db.tx() as t:
        t.execute("UPDATE voiceprint_jobs SET allow_owner = 0 WHERE sentence_id = ?", (rows_a[0]["id"],))
        t.execute("UPDATE voiceprint_jobs SET allow_owner = 1 WHERE sentence_id IN (?, ?)", (rows_a[1]["id"], rows_a[2]["id"]))
    anyio.run(voiceprint_backfill.process_pending_once)
    after_a = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=2)), source=DEVICE)
    assert all(r["speaker"] != "我" for r in after_a), f"allow_owner=0 leaked into owner cluster: {after_a}"

    # (b) Conv B starts 3 s after Conv A closed (< GAP_S=300 s): must NOT inherit Conv A's cache!
    # Seed Conv A cache artificially to prove _compatible_cached drops it across closed boundary.
    T().voiceprint_cache[DEVICE] = {
        "stamp": voiceprints.matching_stamp(),
        "at": time.monotonic(),
        "items": [
            {
                "id": r["id"], "rowid": 999, "start": r["start"], "end": r["end"], "dur": 3.0,
                "emb": OWNER_VEC, "seg_embs": [], "music": False, "engine_speaker": "SPEAKER_0",
                "piece_key": r["start"], "allow_owner": 1, "job_version": 1, "expected_speaker": "S1",
            }
            for r in after_a[:2]
        ],
    }
    t_b = end + dt.timedelta(seconds=3)
    end_b = _seed_conversation(t_b, count=2, dur_s=6)  # 12s closed conv, only 2 sentences (< MIN_ME=3): must stay S1, NOT "我"!
    anyio.run(fin_only)
    anyio.run(voiceprint_backfill.process_pending_once)
    after_b = db.sentences(core.iso(t_b), core.iso(end_b + dt.timedelta(seconds=2)), source=DEVICE)
    assert len(after_b) == 2
    assert all(r["speaker"] != "我" for r in after_b), f"Conv B leaked Conv A cache: {after_b}"

    # (c) Piece-scoped engine_speaker: same engine_speaker="SPEAKER_0" across two pieces produces distinct group keys.
    items = [
        {"id": "r1", "start": "2026-10-01T10:00:00.000", "end": "2026-10-01T10:00:03.000", "dur": 3.0,
         "emb": OWNER_VEC, "engine_speaker": "SPEAKER_0", "piece_key": "p1", "allow_owner": 0},
        {"id": "r2", "start": "2026-10-01T10:00:05.000", "end": "2026-10-01T10:00:05.500", "dur": 0.5,
         "emb": None, "engine_speaker": "SPEAKER_0", "piece_key": "p1", "allow_owner": 0},
        {"id": "r3", "start": "2026-10-01T10:01:00.000", "end": "2026-10-01T10:01:03.000", "dur": 3.0,
         "emb": OTHER_VEC, "engine_speaker": "SPEAKER_0", "piece_key": "p2", "allow_owner": 0},
        {"id": "r4", "start": "2026-10-01T10:01:05.000", "end": "2026-10-01T10:01:05.500", "dur": 0.5,
         "emb": None, "engine_speaker": "SPEAKER_0", "piece_key": "p2", "allow_owner": 0},
    ]
    labels, _ = voiceprint_backfill._relabel_with_confidence(items, {}, {})
    assert labels[0] == labels[1] and labels[2] == labels[3] and labels[0] != labels[2], labels


def test_p1_5_partial_completion_restart_converges_identical_to_continuous_run(tmp_path, monkeypatch):
    """P1-5: In a 3-sentence owner conversation, sentence 0 defers transiently while sentences 1 & 2
    finish as `done` (S1). After a full restart (clearing in-memory cache and reopening DB), sentence 0
    retries, reconstructs peer vectors from completed siblings (0 extra ASR calls), and converges all
    3 rows to `['我', '我', '我']` — identical to a continuous run."""
    asr_calls = []

    async def engine(x, partial=None):
        segs = heard(x)
        asr_calls.append([g["text"] for g in segs])
        return segs

    rig(tmp_path, monkeypatch, engine)
    T().watch_until = 0.0
    monkeypatch.setattr(voiceprint_backfill, "RETRY_BACKOFF_S", (0.05, 0.1))

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
    end = _seed_conversation(t0, count=3, dur_s=4)

    async def fin_only():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(fin_only)
    assert len(asr_calls) == 1 and len(db.conversations()) == 1

    # Pass 1: tone 0 fails transiently; tones 1 & 2 succeed (only 2 < MIN_ME=3 -> labeled S1).
    failed_once = {"done": False}

    def fail_tone0_once(y):
        if _tone_idx(y) == 0 and not failed_once["done"]:
            failed_once["done"] = True
            raise RuntimeError("transient 503 on sentence 0")
        return OWNER_VEC

    monkeypatch.setitem(core.state, "embed", fail_tone0_once)
    anyio.run(voiceprint_backfill.process_pending_once)

    mid_rows = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=2)), source=DEVICE)
    assert [r["speaker"] for r in mid_rows[1:]] == ["S1", "S1"], mid_rows
    statuses = [r[0] for r in db.conn().execute("SELECT status FROM voiceprint_jobs ORDER BY sentence_start")]
    assert statuses == ["pending", "done", "done"], statuses

    # Simulate full process restart: drop all in-memory cache and reopen DB.
    db_path = T().db
    T().voiceprint_cache.clear()
    db.close_thread()
    restarted = db.open_db(db_path)
    restarted.watch_until = 0.0

    # Advance past retry window and run sentence 0 after restart.
    anyio.run(lambda: voiceprint_backfill.process_pending_once(now=time.time() + 10.0))

    final_rows = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=2)), source=DEVICE)
    assert [r["speaker"] for r in final_rows] == ["我", "我", "我"], final_rows
    assert len(asr_calls) == 1, "restart reconstruction must never re-call ASR"
    convs = db.conversations()
    assert convs[0]["participants"] == ["我"], convs


def test_p1_6_clamped_backoff_no_overflow_and_r2_404_missing_object_skipped(tmp_path, monkeypatch):
    """P1-6:
    (a) `tries=1024` never raises OverflowError;
    (b) Permanent R2/S3 404 (`store.MissingObject`) immediately marks the affected row `skipped (audio_missing)`
        without stalling subsequent rows in the batch;
    (c) Transient `store.Unreachable` (503) stays `pending` with clamped backoff."""
    from alldayrec import store

    # (a) Clamped exponential backoff at extreme try counts.
    assert voiceprint_backfill._backoff_delay(2.0, 60.0, 1024) == 60.0
    assert voiceprint_backfill._backoff_delay(10.0, 60.0, 10_000) == 60.0
    assert voiceprint_backfill._backoff_delay(2.0, 60.0, 1) == 2.0
    assert voiceprint_backfill._backoff_delay(2.0, 60.0, 2) == 4.0

    # (b) + (c): row 0 raises MissingObject (404), row 1 raises transient Unreachable (503), row 2 succeeds.
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
    end = _seed_conversation(t0, count=3)

    async def fin_only():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(fin_only)
    rows = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=2)), source=DEVICE)
    assert len(rows) == 3
    # Push row 1's tries to 1024 to prove OverflowError cannot stall the batch.
    with db.tx() as t:
        t.execute("UPDATE voiceprint_jobs SET tries = 1024 WHERE sentence_id = ?", (rows[1]["id"],))

    real_cut = voiceprint_backfill._cut_pcm

    def flaky_cut(a, b, dev, cache):
        a_iso = core.iso(a)
        if a_iso == rows[0]["start"]:
            raise store.MissingObject("object store: GET s3:missing: HTTP 404 NoSuchKey")
        if a_iso == rows[1]["start"]:
            raise store.Unreachable("object store: GET s3:tmp: HTTP 503 SlowDown")
        return real_cut(a, b, dev, cache)

    monkeypatch.setattr(voiceprint_backfill, "_cut_pcm", flaky_cut)
    anyio.run(voiceprint_backfill.process_pending_once)

    jobs = {
        r["sentence_id"]: (r["status"], r["reason"], r["tries"])
        for r in db.conn().execute("SELECT sentence_id, status, reason, tries FROM voiceprint_jobs")
    }
    assert jobs[rows[0]["id"]][:2] == ("skipped", "audio_missing"), jobs
    assert jobs[rows[1]["id"]][0] == "pending" and jobs[rows[1]["id"]][2] == 1025, jobs
    assert jobs[rows[2]["id"]][0] == "done", jobs


def test_p1_7_transient_policy_outage_keeps_jobs_pending_and_resumes(tmp_path, monkeypatch):
    """P1-7: A transient exception in `VoiceprintPolicyProvider.evaluate` (`policy_unavailable`)
    does NOT mark pending jobs `skipped/policy_disabled`; once policy recovers, jobs complete normally."""
    class _FlakyPolicy:
        def __init__(self):
            self.fail = True

        def evaluate(self, tenant_id, headers=None, *, client_ip=None):
            if self.fail:
                raise RuntimeError("control db momentarily locked")
            return voiceprints.VoiceprintPolicyDecision(
                allowed=True, enabled=True, geo_blocked=False, allow_other=True, reason="ok"
            )

        def on_voiceprints_cleared(self, tenant_id):
            return None

        def is_public_path(self, scope):
            return False

        def router(self):
            return None

    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)
    policy = _FlakyPolicy()
    prev = voiceprints.set_policy_provider(policy)
    try:
        t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
        end = _seed_conversation(t0, count=3, dur_s=4)

        async def fin_only():
            async with anyio.create_task_group() as tg:
                tg.start_soon(device_pipeline.pipeline, DEVICE)
                with anyio.fail_after(5.0):
                    while db.kv(f"end_at:{DEVICE}") is not None:
                        await anyio.sleep(0.02)
                tg.cancel_scope.cancel()

        anyio.run(fin_only)
        # During transient outage: 0 jobs skipped, all remain pending!
        assert anyio.run(voiceprint_backfill.process_pending_once) == 0
        statuses = [r[0] for r in db.conn().execute("SELECT status FROM voiceprint_jobs")]
        assert statuses == ["pending", "pending", "pending"], statuses

        # Policy recovers -> jobs complete normally as "我".
        policy.fail = False
        assert anyio.run(voiceprint_backfill.process_pending_once) == 3
        rows = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=2)), source=DEVICE)
        assert [r["speaker"] for r in rows] == ["我", "我", "我"], rows
    finally:
        voiceprints.set_policy_provider(prev)


def test_p1_8_backfill_ws_conversation_preserves_summary_and_refreshes_confidence_only(tmp_path, monkeypatch):
    """P1-8:
    (a) When a conversation's summary is already `done` before voiceprint backfill finishes,
        the `conversation` WS broadcast includes the full `summary` object (so Live page keeps its title);
    (b) Even when speaker label stays unchanged (`S1` -> `S1`) and only `speaker_confidence` updates
        (`0.0` -> `1.0`), WS `final` and `conversation` refresh events are still emitted."""
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    monkeypatch.setattr(summary, "MIN_SPEECH_S", 3)
    llm_calls: list[str] = []
    monkeypatch.setattr(summary, "summarize", _fake_summary_factory(llm_calls))

    ws_msgs: list[dict] = []
    real_broadcast = ws.broadcast

    async def capture_ws(msg: dict):
        ws_msgs.append(msg)
        await real_broadcast(msg)

    monkeypatch.setattr(ws, "broadcast", capture_ws)
    # OTHER_VEC yields speaker="S1" (same as initial engine_speaker mapping "S1") with confidence 1.0 (was 0.0).
    monkeypatch.setitem(core.state, "embed", lambda y: OTHER_VEC)

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
    end = _seed_conversation(t0, count=3, dur_s=4)

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            tg.start_soon(summaries.summary_worker)
            with anyio.fail_after(5.0):
                while not llm_calls or db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
                cid = db.conversations()[0]["id"]
                while (db.summary(cid) or {}).get("status") != "done":
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

        ws_msgs.clear()
        await voiceprint_backfill.process_pending_once(device=DEVICE)

    anyio.run(run)

    # Speaker remained "S1" but confidence changed 0.0 -> 1.0: BOTH final and conversation WS must fire!
    final_events = [m for m in ws_msgs if m.get("type") == "final"]
    conv_events = [m for m in ws_msgs if m.get("type") == "conversation"]
    assert final_events, f"expected WS final on confidence-only update: {ws_msgs}"
    assert conv_events, f"expected WS conversation on confidence-only update: {ws_msgs}"
    assert conv_events[0].get("summary", {}).get("status") == "done", conv_events[0]
    assert conv_events[0].get("summary", {}).get("title") == "Quick Sync", conv_events[0]


def test_p1_9_merged_long_row_preserves_subsegments_and_detects_music_after_15s(tmp_path, monkeypatch):
    """P1-9: A merged 20 s row composed of four 5 s ASR segments (`0..5`, `5..10`, `10..15`, `15..20`)
    with music only in segment 4 (15–20 s) detects `music=1` and persists all 4 `seg_emb` entries."""
    async def engine_four_segs(x, partial=None):
        return [
            {"start_ms": 0, "end_ms": 5000, "speaker": "SPEAKER_0", "text": "第一句"},
            {"start_ms": 5200, "end_ms": 10200, "speaker": "SPEAKER_0", "text": "第二句"},
            {"start_ms": 10400, "end_ms": 15400, "speaker": "SPEAKER_0", "text": "第三句"},
            {"start_ms": 15600, "end_ms": 20600, "speaker": "SPEAKER_0", "text": "第四句音乐"},
        ]

    rig(tmp_path, monkeypatch, engine_four_segs)
    T().watch_until = 0.0
    T().seg_emb = True

    music_seen_tones: list[int] = []

    def music_on_tone3(y):
        idx = _tone_idx(y)
        music_seen_tones.append(idx)
        return idx == 3

    monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)
    monkeypatch.setitem(core.state, "music", music_on_tone3)

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
    # 4 consecutive 5 s tones separated by 0.2 s (< TURN_GAP_S=1.0 s -> merged into ONE ~20.6 s row).
    gap = np.zeros(int(0.2 * SR), np.int16)
    pcm = np.concatenate([tone(0, 5), gap, tone(1, 5), gap, tone(2, 5), gap, tone(3, 5), np.zeros(3 * SR, np.int16)])
    end = t0 + dt.timedelta(seconds=len(pcm) / SR)
    audio.save(DEVICE, int(t0.timestamp() * 1000), wav(pcm), "audio/wav")
    db.put_kv(f"end_at:{DEVICE}", core.iso(end))

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()
        await voiceprint_backfill.process_pending_once(device=DEVICE)

    anyio.run(run)

    rows = db.sentences(core.iso(t0), core.iso(end + dt.timedelta(seconds=2)), source=DEVICE)
    assert len(rows) == 1, f"expected 1 merged ~20.6s row, got {rows}"
    assert rows[0].get("music") == 1, f"music in 4th segment (>15s) was missed! seen={music_seen_tones}"
    assert 3 in music_seen_tones, music_seen_tones
    seg_rows = db.conn().execute("SELECT seg, start_ms, end_ms FROM seg_emb ORDER BY seg").fetchall()
    assert len(seg_rows) == 4, f"expected 4 per-segment seg_emb rows, got {len(seg_rows)}"


def test_p1_10_open_conversation_grouper_does_not_overwrite_backfilled_speakers(tmp_path, monkeypatch):
    """P1-10: After async voiceprint backfill updates sentences of an open conversation to '我',
    subsequent `device_pipeline` commits and `open_view()` preserve '我' in both memory and KV."""
    async def engine(x, partial=None):
        return [{**g, "speaker": None} for g in heard(x)]

    rig(tmp_path, monkeypatch, engine)
    T().watch_until = 0.0
    monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 180)
    # Piece 0: 3 tones + 40 s trailing silence (> QUIET_S so piece 0 cuts, < GAP_S=300 s so conversation stays open).
    p0 = np.concatenate([
        np.zeros(2 * SR, np.int16),
        tone(0, 3), np.zeros(2 * SR, np.int16),
        tone(1, 3), np.zeros(2 * SR, np.int16),
        tone(2, 3), np.zeros(40 * SR, np.int16),
    ])
    audio.save(DEVICE, int(t0.timestamp() * 1000), wav(p0), "audio/wav")

    # Piece 1 (arrives after backfill of piece 0): 1 more tone + 40 s silence in same open conversation.
    t1 = t0 + dt.timedelta(seconds=len(p0) / SR)
    p1 = np.concatenate([tone(3, 3), np.zeros(40 * SR, np.int16)])

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while len(db.sentences(core.iso(t0), "~", source=DEVICE)) < 3:
                    await anyio.sleep(0.05)

            # Backfill piece 0 while conversation is STILL OPEN -> all 3 rows become "我".
            await voiceprint_backfill.process_pending_once(device=DEVICE)
            rows_mid = db.sentences(core.iso(t0), "~", source=DEVICE)
            assert [r["speaker"] for r in rows_mid] == ["我", "我", "我"], rows_mid

            # Now feed piece 1 so device_pipeline.commit() writes open_conversation:{DEVICE} again.
            audio.save(DEVICE, int(t1.timestamp() * 1000), wav(p1), "audio/wav")
            with anyio.fail_after(5.0):
                while len(db.sentences(core.iso(t0), "~", source=DEVICE)) < 4:
                    await anyio.sleep(0.05)

            open_kv = db.kv(f"open_conversation:{DEVICE}")
            assert open_kv is not None
            first_three = [s["speaker"] for s in open_kv["sentences"][:3]]
            assert first_three == ["我", "我", "我"], f"open_conversation KV reverted to stale labels: {first_three}"
            tg.cancel_scope.cancel()

    anyio.run(run)


def test_p2_1_terminal_job_pruning_and_tenant_cache_budget_eviction(tmp_path, monkeypatch):
    """P2-1: `prune_terminal_jobs` removes old done/skipped jobs while keeping pending/fresh rows,
    and `evict_tenant_cache` enforces both idle TTL and tenant-wide item count budget."""
    rig(tmp_path, monkeypatch, hear)
    old_ts = (dt.datetime.now() - dt.timedelta(days=10)).isoformat(timespec="seconds")
    new_ts = dt.datetime.now().isoformat(timespec="seconds")
    with db.tx() as t:
        for sid, status, ts in (
            ("old-done", "done", old_ts),
            ("old-skip", "skipped", old_ts),
            ("old-pend", "pending", old_ts),
            ("new-done", "done", new_ts),
        ):
            t.execute(
                "INSERT INTO voiceprint_jobs "
                "(device, sentence_id, sentence_start, sentence_end, status, created_at, updated_at) "
                "VALUES ('mic', ?, '2026-10-01T10:00:00.000', '2026-10-01T10:00:02.000', ?, ?, ?)",
                (sid, status, ts, ts),
            )
    pruned = voiceprint_backfill.prune_terminal_jobs(keep_days=7)
    assert pruned == 2
    left = {r[0] for r in db.conn().execute("SELECT sentence_id FROM voiceprint_jobs")}
    assert left == {"old-pend", "new-done"}, left

    # Cache idle TTL + budget eviction across devices.
    now_m = 10_000.0
    mk_item = lambda i: {"id": f"s{i}", "start": "2026-10-01T10:00:00.000", "end": "2026-10-01T10:00:02.000"}
    T().voiceprint_cache.clear()
    T().voiceprint_cache["idle-dev"] = {"stamp": (0, True, True, None), "at": now_m - 2000.0, "items": [mk_item(0)]}
    T().voiceprint_cache["dev-a"] = {"stamp": (0, True, True, None), "at": now_m - 10.0, "items": [mk_item(i) for i in range(6)]}
    T().voiceprint_cache["dev-b"] = {"stamp": (0, True, True, None), "at": now_m - 5.0, "items": [mk_item(i) for i in range(6)]}
    voiceprint_backfill.evict_tenant_cache(now_mono=now_m, max_items=8, idle_ttl_s=1800.0)
    assert "idle-dev" not in T().voiceprint_cache
    total_items = sum(len(e["items"]) for e in T().voiceprint_cache.values())
    assert total_items == 8 and len(T().voiceprint_cache["dev-b"]["items"]) == 6 and len(T().voiceprint_cache["dev-a"]["items"]) == 2


def test_p2_2_retention_zero_require_voiced_waits_for_backfill_then_deletes(tmp_path, monkeypatch):
    """P2-2: Under `retention=0` with `require_voiced=True`, audio pieces stay protected while
    `voiceprint_jobs` is pending and are actually deleted once backfill + `voices` complete."""
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
    end = _seed_conversation(t0, count=3, dur_s=4)

    async def fin_only():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(fin_only)
    db.set_audio_retention_days(0)
    conv = db.conversations()[0]
    with db.tx() as t:
        db.insert_voices(t, [{"conv": conv["id"]}])
    now_ms = int((end + dt.timedelta(seconds=5)).timestamp() * 1000)

    # While voiceprint_jobs is still pending, require_voiced=True must keep audio intact.
    res_before = retention.enforce_audio_retention(now_ms, require_voiced=True)
    assert res_before["deleted_pieces"] == 0
    assert db.conn().execute("SELECT COUNT(*) FROM pieces WHERE device = ?", (DEVICE,)).fetchone()[0] > 0

    # Once voiceprint backfill finishes, require_voiced=True actually deletes the audio!
    anyio.run(voiceprint_backfill.process_pending_once)
    assert not db.has_pending_voiceprints(DEVICE, "", "~")
    res_after = retention.enforce_audio_retention(now_ms, require_voiced=True)
    assert res_after["deleted_pieces"] >= 1
    assert db.conn().execute("SELECT COUNT(*) FROM pieces WHERE device = ?", (DEVICE,)).fetchone()[0] == 0


# ---------------------------------------------------------------------------
# SU-1588 Adversarial Incremental Review Regression Tests
# ---------------------------------------------------------------------------


def test_su1588_p0_1_single_tenant_unregister_slow_post_does_not_kill_siblings_and_frees_infer_slots(tmp_path, monkeypatch):
    """SU-1588 P0-1:
    1. Unregistering one tenant while its remote `/embed` POST is hung does NOT leak
       `BaseExceptionGroup[Stopping]` out of `run_tenant` or cancel sibling tenants / `lifespan`.
    2. Cancellable async HTTP immediately aborts in-flight sockets and releases all `threads.INFER`
       slots (0 borrowed after unregister), with 0 post-unregister outbound requests even if paused
       right after body serialization before `client.post(...)`.
    3. If a non-cancellable task genuinely fails to stop within `timeout`, `unregister_tenant`
       explicitly raises `TimeoutError` instead of silently returning.
    """
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    from alldayrec import compute
    from test_compute import TOKEN

    seed_dir = tmp_path / "seed"
    seed_dir.mkdir()
    rig(seed_dir, monkeypatch, hear)
    monkeypatch.setattr(core, "TENANTS", [])
    monkeypatch.setattr(compute, "DIM", 4)
    monkeypatch.setattr(voiceprint_backfill, "POLL_INTERVAL_S", 0.05)

    stall_gate = threading.Event()
    stalled_hits = threading.Event()
    hits_lock = threading.Lock()
    in_flight_stalled = 0
    post_after_unreg = 0
    unreg_done = threading.Event()
    stall_mode = {"stall": True}

    class SlowInferHandler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            nonlocal in_flight_stalled, post_after_unreg
            n = int(self.headers.get("Content-Length") or 0)
            if n:
                self.rfile.read(n)
            with hits_lock:
                if unreg_done.is_set() and stall_mode["stall"]:
                    post_after_unreg += 1
            if stall_mode["stall"]:
                with hits_lock:
                    in_flight_stalled += 1
                    stalled_hits.set()
                stall_gate.wait(timeout=10.0)
            if self.path.endswith("/music"):
                body = json.dumps({"music": False}).encode()
            else:
                body = json.dumps({"embedding": OWNER_VEC.tolist()}).encode()
            try:
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

    httpd = ThreadingHTTPServer(("127.0.0.1", 0), SlowInferHandler)
    srv_thread = threading.Thread(target=httpd.serve_forever, daemon=True)
    srv_thread.start()
    try:
        url = f"http://127.0.0.1:{httpd.server_port}"
        remote = compute.Remote(url, TOKEN, 15.0, fail_fast=False)
        remote.ok = True
        monkeypatch.setitem(core.state, "embed", remote.embed)
        monkeypatch.setitem(core.state, "music", remote.music)

        t0 = dt.datetime.fromtimestamp(round(time.time()) - 50)

        async def run():
            async with server.lifespan(server.app):
                t1 = await server.register_tenant({"id": "t1", "token": "tok-1", "data": tmp_path / "t1", "recordings": tmp_path / "t1/rec"})
                t2 = await server.register_tenant({"id": "t2", "token": "tok-2", "data": tmp_path / "t2", "recordings": tmp_path / "t2/rec"})
                t3 = await server.register_tenant({"id": "t3", "token": "tok-3", "data": tmp_path / "t3", "recordings": tmp_path / "t3/rec"})

                for t_obj in (t1, t2, t3):
                    tenant.call(t_obj, lambda _t=t_obj: np.savez(_t.data / "owner-redimnet2.npz", owner=OWNER_VEC))

                # Trigger t1's hung remote POST while t2 and t3 sit alive inside the same lifespan.
                tenant.call(t1, lambda: _seed_conversation(t0, count=3, dur_s=4, device="mic"))
                with anyio.fail_after(10.0):
                    while not stalled_hits.is_set():
                        await anyio.sleep(0.05)

                # Unregister t1 BEFORE releasing stall_gate: cancellable async HTTP must abort immediately!
                t_start = time.perf_counter()
                removed = await server.unregister_tenant("t1", timeout=2.0)
                elapsed = time.perf_counter() - t_start
                unreg_done.set()
                assert removed is t1 and t1.closed and t1.stopped.is_set()
                assert elapsed < 1.5, f"cancellable unregister should not wait for 15s HTTP timeout, took {elapsed:.2f}s"
                assert threads.INFER.borrowed_tokens == 0, f"INFER slots leaked: {threads.INFER.borrowed_tokens}"

                # Release the server handler after t1 is gone and verify t2 & t3 are STILL alive and working!
                stall_mode["stall"] = False
                stall_gate.set()
                assert not t2.closed and not t2.stopped.is_set()
                assert not t3.closed and not t3.stopped.is_set()

                tenant.call(t2, lambda: _seed_conversation(t0, count=3, dur_s=4, device="mic"))
                tenant.call(t3, lambda: _seed_conversation(t0, count=3, dur_s=4, device="mic"))
                with anyio.fail_after(10.0):
                    while (
                        tenant.call(t2, lambda: db.has_pending_voiceprints("mic", "", "~") or not db.sentences("", "~", source="mic"))
                        or tenant.call(t3, lambda: db.has_pending_voiceprints("mic", "", "~") or not db.sentences("", "~", source="mic"))
                    ):
                        await anyio.sleep(0.05)
                assert [r["speaker"] for r in tenant.call(t2, db.sentences, "", "~", False, "mic")] == ["我", "我", "我"]
                assert [r["speaker"] for r in tenant.call(t3, db.sentences, "", "~", False, "mic")] == ["我", "我", "我"]
                assert post_after_unreg == 0

                # Part 3: Unstoppable blocking sync task must cause unregister_tenant to raise TimeoutError explicitly.
                block_ev = threading.Event()
                entered_block = threading.Event()

                def stuck_embed(y):
                    entered_block.set()
                    block_ev.wait(timeout=5.0)
                    return OWNER_VEC

                monkeypatch.setitem(core.state, "embed", stuck_embed)
                t4 = await server.register_tenant({"id": "t4", "token": "tok-4", "data": tmp_path / "t4", "recordings": tmp_path / "t4/rec"})
                tenant.call(t4, lambda: _seed_conversation(t0, count=2, dur_s=4, device="mic"))
                with anyio.fail_after(5.0):
                    while not entered_block.is_set():
                        await anyio.sleep(0.02)
                try:
                    with pytest.raises(TimeoutError, match="unregister_tenant"):
                        await server.unregister_tenant("t4", timeout=0.2)
                finally:
                    block_ev.set()
                    with anyio.fail_after(5.0):
                        await t4.stopped.wait()

                await server.unregister_tenant("t2", timeout=3.0)
                await server.unregister_tenant("t3", timeout=3.0)

        anyio.run(run)
    finally:
        stall_gate.set()
        httpd.shutdown()
        httpd.server_close()


def test_su1588_p0_2_clear_voiceprints_during_infer_queue_and_cut_sends_zero_embed_or_music(tmp_path, monkeypatch):
    """SU-1588 P0-2:
    1. While backfill is queued waiting for `threads.INFER`, calling `clear_voiceprints()` and then
       releasing the INFER slots sends 0 `/embed` and 0 `/music` calls.
    2. Calling `clear_voiceprints()` while `_cut_pcm()` is reading audio sends 0 `/music` and 0 `/embed`.
    3. `_reconstruct_done_peers` uses the same guarded path and sends 0 `/embed` if wiped while queued.
    """
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
    _seed_conversation(t0, count=3, dur_s=4)

    async def fin_only():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(fin_only)

    # Part A: clear_voiceprints() while waiting on full threads.INFER queue -> 0 /music, 0 /embed.
    embed_calls: list[int] = []
    music_calls: list[int] = []
    monkeypatch.setitem(core.state, "embed", lambda y: (embed_calls.append(len(y)), OWNER_VEC)[1])
    monkeypatch.setitem(core.state, "music", lambda y: (music_calls.append(len(y)), False)[1])

    async def run_infer_queue_race():
        cap = int(threads.INFER.total_tokens)
        holders = [f"p0-2-holder-{i}" for i in range(cap)]
        for h in holders:
            await threads.INFER.acquire_on_behalf_of(h)
        try:
            async with anyio.create_task_group() as tg:
                tg.start_soon(voiceprint_backfill.process_pending_once)
                # Let process_pending_once read audio and block waiting for threads.INFER.
                await anyio.sleep(0.15)
                voiceprints.clear_voiceprints()
                for h in holders:
                    threads.INFER.release_on_behalf_of(h)
        except Exception:
            for h in holders:
                try:
                    threads.INFER.release_on_behalf_of(h)
                except RuntimeError:
                    pass
            raise

    anyio.run(run_infer_queue_race)
    assert embed_calls == [], f"leaked /embed after INFER-queue wipe: {embed_calls}"
    assert music_calls == [], f"leaked /music after INFER-queue wipe: {music_calls}"

    # Part B: clear_voiceprints() right before _cut_pcm returns -> 0 /music, 0 /embed.
    db.put_kv("voiceprints_cleared_at", None)
    t1 = dt.datetime.fromtimestamp(round(time.time()) - 30)
    _seed_conversation(t1, count=2, dur_s=6)
    anyio.run(fin_only)

    real_cut = voiceprint_backfill._cut_pcm
    wiped_in_cut = {"done": False}

    def cut_then_wipe(*args, **kwargs):
        pcm = real_cut(*args, **kwargs)
        if not wiped_in_cut["done"]:
            wiped_in_cut["done"] = True
            voiceprints.clear_voiceprints()
        return pcm

    monkeypatch.setattr(voiceprint_backfill, "_cut_pcm", cut_then_wipe)
    anyio.run(voiceprint_backfill.process_pending_once)
    assert wiped_in_cut["done"]
    assert music_calls == [], f"leaked /music after cut()-time wipe: {music_calls}"
    assert embed_calls == [], f"leaked /embed after cut()-time wipe: {embed_calls}"

    # Part C: _reconstruct_done_peers queued on threads.INFER when clear_voiceprints() fires -> 0 /embed.
    monkeypatch.setattr(voiceprint_backfill, "_cut_pcm", real_cut)
    db.put_kv("voiceprints_cleared_at", None)
    t2 = dt.datetime.fromtimestamp(round(time.time()) + 5)
    _seed_conversation(t2, count=2, dur_s=6)
    anyio.run(fin_only)
    c_rows = [r for r in db.sentences(core.iso(t2 - dt.timedelta(seconds=2)), "~", source=DEVICE)]
    assert len(c_rows) == 2
    with db.tx() as t:
        t.execute("UPDATE voiceprint_jobs SET status = 'done' WHERE device = ? AND sentence_id = ?", (DEVICE, c_rows[1]["id"]))
        t.execute("DELETE FROM seg_emb")
    T().voiceprint_cache.clear()
    conv2 = max(db.conversations(), key=lambda c: c["start"])
    batch2 = [dict(r) for r in db.conn().execute(
        "SELECT * FROM voiceprint_jobs WHERE device = ? AND sentence_id = ?", (DEVICE, c_rows[0]["id"])
    ).fetchall()]
    _, dec2, stamp2 = voiceprint_backfill._snapshot_policy()

    async def run_peer_queue_race():
        cap = int(threads.INFER.total_tokens)
        holders = [f"p0-2-peer-{i}" for i in range(cap)]
        for h in holders:
            await threads.INFER.acquire_on_behalf_of(h)
        aborted = {"hit": False}

        async def do_reconstruct():
            try:
                await voiceprint_backfill._reconstruct_done_peers(
                    DEVICE, conv2, batch2, {c_rows[0]["id"]}, stamp2, dec2,
                    core.state["embed"], {}, T().stop_event,
                )
            except (voiceprint_backfill._BatchAborted, voiceprint_backfill._JobStale):
                aborted["hit"] = True

        try:
            async with anyio.create_task_group() as tg:
                tg.start_soon(do_reconstruct)
                await anyio.sleep(0.15)
                voiceprints.clear_voiceprints()
                for h in holders:
                    threads.INFER.release_on_behalf_of(h)
        finally:
            for h in holders:
                try:
                    threads.INFER.release_on_behalf_of(h)
                except RuntimeError:
                    pass
        assert aborted["hit"], "peer reconstruction must abort on wipe while queued in threads.INFER"

    anyio.run(run_peer_queue_race)
    assert embed_calls == [], f"leaked /embed from _reconstruct_done_peers after INFER-queue wipe: {embed_calls}"


def test_su1588_p1_3_replay_first_sentence_evicts_stale_cache_and_blocks_peer_vote_pollution(tmp_path, monkeypatch):
    """SU-1588 P1-3: Replaying only sentence 0 (same sentence_id, new job_version, allow_owner=0)
    neither lets stale cached sentence 0 vote on sentences 1..2 nor lets a concurrent mid-relabel
    replay pollute sentences 1..2 with stale labels."""
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    np.savez(T().data / "owner-redimnet2.npz", owner=OWNER_VEC)

    # Weak owner vector (cos ~0.48 < single-utterance owner threshold, but joins owner if strong s0 votes with it).
    WEAK_VEC = np.array([0.48, 0.8772685, 0.0, 0.0], dtype=np.float32)
    WEAK_VEC = WEAK_VEC / np.linalg.norm(WEAK_VEC)

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
    _seed_conversation(t0, count=3, dur_s=4)

    async def fin_only():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(fin_only)
    rows = db.sentences("", "~", source=DEVICE)
    assert len(rows) == 3
    s0, s1, s2 = rows

    # Seed stale cache with s0 (job_version=1, strong OWNER_VEC) while s0 has ALREADY been replayed to job_version=2 (allow_owner=0)!
    with db.tx() as t:
        t.execute("UPDATE voiceprint_jobs SET status = 'done' WHERE device = ? AND sentence_id = ?", (DEVICE, s0["id"]))
        old_jver = t.execute(
            "SELECT job_version FROM voiceprint_jobs WHERE device = ? AND sentence_id = ?", (DEVICE, s0["id"])
        ).fetchone()[0]
    stamp = voiceprints.matching_stamp()
    T().voiceprint_cache[DEVICE] = {
        "stamp": stamp,
        "at": time.monotonic(),
        "items": [{
            "id": s0["id"],
            "rowid": db.conn().execute("SELECT rowid FROM sentences WHERE id = ?", (s0["id"],)).fetchone()[0],
            "start": s0["start"],
            "end": s0["end"],
            "dur": 4.0,
            "emb": OWNER_VEC,
            "seg_embs": [],
            "music": False,
            "engine_speaker": None,
            "piece_key": None,
            "session_id": None,
            "allow_owner": 1,
            "job_version": old_jver,
            "expected_speaker": "我",
        }],
    }
    # Now replay ONLY s0 with new job_version and allow_owner=0 (keep s1, s2 pending).
    with db.tx() as t:
        new_row = {**s0, "speaker": "S?", "speaker_confidence": 0.0}
        new_ids = db.replace_sentences(t, s0["start"], s0["end"], [new_row], DEVICE)
        db.enqueue_voiceprint_jobs(t, DEVICE, [new_row], new_ids, [None], allow_owner=False)
        # Keep s0 deferred so [s1, s2] runs alone against the cache first!
        t.execute("UPDATE voiceprint_jobs SET next_at = ? WHERE device = ? AND sentence_id = ?", (time.time() + 300, DEVICE, s0["id"]))

    # _compatible_cached must reject stale cached s0 because its job_version diverged!
    monkeypatch.setitem(core.state, "embed", lambda y: WEAK_VEC)
    anyio.run(voiceprint_backfill.process_pending_once)

    after = {r["id"]: r["speaker"] for r in db.sentences("", "~", source=DEVICE)}
    assert after[s1["id"]] != "我" and after[s2["id"]] != "我", f"stale cached s0 polluted s1/s2: {after}"

    # Part B: Mid-relabel concurrent replay of s0 during clustering of [s0, s1, s2] must trigger recompute!
    with db.tx() as t:
        t.execute("UPDATE sentences SET speaker = 'S?', speaker_confidence = 0.0 WHERE source = ?", (DEVICE,))
        t.execute(
            "UPDATE voiceprint_jobs SET status = 'pending', next_at = 0, allow_owner = 1, initial_speaker = 'S?' "
            "WHERE device = ?",
            (DEVICE,),
        )
    T().voiceprint_cache.clear()

    # Give s0 OWNER_VEC and s1/s2 WEAK_VEC; inside _relabel_with_confidence on attempt 1, replay s0 to allow_owner=0!
    call_idx = {"n": 0}

    def vec_by_tone(y):
        return OWNER_VEC if _tone_idx(y) == 0 else WEAK_VEC

    monkeypatch.setitem(core.state, "embed", vec_by_tone)
    real_relabel = voiceprint_backfill._relabel_with_confidence
    relabel_calls = {"n": 0}

    def race_relabel(items, owner_bank, people_bank):
        relabel_calls["n"] += 1
        out = real_relabel(items, owner_bank, people_bank)
        if relabel_calls["n"] == 1:
            # Replay s0 concurrently right after clustering ran with s0's OWNER_VEC!
            with db.tx() as t:
                r0 = {**s0, "speaker": "S?", "speaker_confidence": 0.0}
                rids = db.replace_sentences(t, s0["start"], s0["end"], [r0], DEVICE)
                db.enqueue_voiceprint_jobs(t, DEVICE, [r0], rids, [None], allow_owner=False)
        return out

    monkeypatch.setattr(voiceprint_backfill, "_relabel_with_confidence", race_relabel)
    anyio.run(voiceprint_backfill.process_pending_once)

    assert relabel_calls["n"] >= 2, "must discard polluted clustering and recompute after mid-relabel replay"
    final_rows = {r["id"]: r["speaker"] for r in db.sentences("", "~", source=DEVICE)}
    assert final_rows[s0["id"]] != "我" and final_rows[s1["id"]] != "我" and final_rows[s2["id"]] != "我", final_rows


def test_su1588_p1_4_two_short_under_10s_recordings_with_explicit_stop_never_share_cache_or_batch(tmp_path, monkeypatch):
    """SU-1588 P1-4: Two <10s recordings on the same device separated by 3s with explicit `end_at`
    stops produce 0 rows in `conversations`, yet MUST have distinct `session_id` boundaries so they
    never merge into one batch or inherit embeddings from each other's cache."""
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    np.savez(T().data / "owner-redimnet2.npz", owner=OWNER_VEC)

    # Recording 1: 6s speech (< Grouper.MIN_S = 10s), explicit stop.
    t0 = dt.datetime.fromtimestamp(round(time.time()) - 120)
    end1 = _seed_conversation(t0, count=2, gap_s=1, dur_s=3)

    async def fin_only():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(fin_only)
    assert db.conversations() == [], "6s recording must not create a conversation row"

    # Run backfill for Recording 1 (OWNER_VEC) -> fills cache for session 1.
    monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)
    anyio.run(voiceprint_backfill.process_pending_once)

    # Recording 2: starts only 3s after Recording 1 ended (< GAP_S=300s), also 6s (<10s), explicit stop.
    t1 = end1 + dt.timedelta(seconds=3)
    _seed_conversation(t1, count=2, gap_s=1, dur_s=3)
    anyio.run(fin_only)
    assert db.conversations() == [], "both <10s recordings must still produce 0 conversations"

    jobs = [
        dict(r) for r in db.conn().execute(
            "SELECT sentence_id, session_id, status FROM voiceprint_jobs WHERE device = ? ORDER BY sentence_start",
            (DEVICE,),
        ).fetchall()
    ]
    assert len(jobs) == 4
    sid1 = jobs[0]["session_id"]
    sid2 = jobs[2]["session_id"]
    assert sid1 is not None and sid2 is not None and sid1 != sid2, f"expected distinct session_ids: {jobs}"
    assert jobs[0]["session_id"] == jobs[1]["session_id"] == sid1
    assert jobs[2]["session_id"] == jobs[3]["session_id"] == sid2

    # Even if session 1's item were manually left in voiceprint_cache, _compatible_cached MUST reject it for session 2!
    batch_dev, batch_conv, batch_jobs = voiceprint_backfill._select_batch(time.time(), device=DEVICE)
    assert batch_conv is None and len(batch_jobs) == 2 and all(j["session_id"] == sid2 for j in batch_jobs)
    rec1_rows = db.sentences("", "~", source=DEVICE)[:2]
    T().voiceprint_cache[DEVICE] = {
        "stamp": voiceprints.matching_stamp(),
        "at": time.monotonic(),
        "items": [{
            "id": rec1_rows[0]["id"],
            "rowid": db.conn().execute("SELECT rowid FROM sentences WHERE id = ?", (rec1_rows[0]["id"],)).fetchone()[0],
            "start": rec1_rows[0]["start"],
            "end": rec1_rows[0]["end"],
            "dur": 3.0,
            "emb": OWNER_VEC,
            "seg_embs": [],
            "music": False,
            "engine_speaker": None,
            "piece_key": None,
            "session_id": sid1,
            "allow_owner": 1,
            "job_version": db.conn().execute(
                "SELECT job_version FROM voiceprint_jobs WHERE sentence_id = ?", (rec1_rows[0]["id"],)
            ).fetchone()[0],
            "expected_speaker": rec1_rows[0]["speaker"],
        }],
    }
    assert voiceprint_backfill._compatible_cached(DEVICE, None, batch_jobs, voiceprints.matching_stamp()) == []


def test_su1588_p1_5_open_conversation_restart_reconstructs_later_done_peers_and_retries_on_peer_outage(tmp_path, monkeypatch):
    """SU-1588 P1-5: In an OPEN conversation (no `conversations` row yet), when s0 is pending and
    LATER rows s1, s2 are already `done` (with `seg_emb` absent), after restart:
    1. A transient remote outage while reconstructing s1/s2 MUST keep s0 `pending` (never swallow
       the error and finalize s0 with crippled context).
    2. Once remote recovers, reconstruction MUST find s1 and s2 beyond s0's `sentence_end` and
       converge all 3 rows identically to a continuous run (`我`, `我`, `我`) with 0 extra ASR calls.
    """
    asr_calls = []

    async def counting_engine(x, partial=None):
        segs = await hear(x)
        asr_calls.append([g["text"] for g in segs])
        return segs

    rig(tmp_path, monkeypatch, counting_engine)
    T().watch_until = 0.0
    np.savez(T().data / "owner-redimnet2.npz", owner=OWNER_VEC)

    # Open conversation: 3 utterances + 40s trailing silence (cuts piece without end_at, stays open).
    t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
    pcm = np.concatenate([
        np.zeros(2 * SR, np.int16),
        tone(0, 4), np.zeros(1 * SR, np.int16),
        tone(1, 4), np.zeros(1 * SR, np.int16),
        tone(2, 4), np.zeros(40 * SR, np.int16),
    ])
    audio.save(DEVICE, int(t0.timestamp() * 1000), wav(pcm), "audio/wav")

    async def fin_open():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while len(db.sentences("", "~", source=DEVICE)) < 3:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(fin_open)
    assert db.conversations() == [], "conversation must remain open"
    rows = db.sentences("", "~", source=DEVICE)
    assert len(rows) == 3
    asr_before = len(asr_calls)

    # Defer s0; let s1 & s2 complete first, then wipe seg_emb & cache (simulating restart without seg_emb).
    with db.tx() as t:
        t.execute("UPDATE voiceprint_jobs SET next_at = ? WHERE device = ? AND sentence_id = ?", (time.time() + 600, DEVICE, rows[0]["id"]))

    # Borderline vector for s0 (needs s1 & s2's strong OWNER_VEC peers to cluster as 我!).
    BORDERLINE = np.array([0.62, 0.7846018, 0.0, 0.0], dtype=np.float32)
    BORDERLINE = BORDERLINE / np.linalg.norm(BORDERLINE)

    monkeypatch.setitem(core.state, "embed", lambda y: BORDERLINE if _tone_idx(y) == 0 else OWNER_VEC)
    anyio.run(voiceprint_backfill.process_pending_once)

    # Wipe cache and seg_emb so restart must reconstruct later peers s1 & s2 from audio!
    T().voiceprint_cache.clear()
    with db.tx() as t:
        t.execute("DELETE FROM seg_emb")
        t.execute("UPDATE voiceprint_jobs SET next_at = 0 WHERE device = ? AND sentence_id = ?", (DEVICE, rows[0]["id"]))

    # Step 1: Transient outage on peer reconstruction (tone 1/2) -> s0 MUST stay pending, NOT done!
    def fail_on_peers(y):
        if _tone_idx(y) != 0:
            raise ConnectionError("remote infer transiently down")
        return BORDERLINE

    monkeypatch.setitem(core.state, "embed", fail_on_peers)
    anyio.run(voiceprint_backfill.process_pending_once)
    j0 = db.conn().execute(
        "SELECT status FROM voiceprint_jobs WHERE device = ? AND sentence_id = ?", (DEVICE, rows[0]["id"])
    ).fetchone()
    assert j0["status"] == "pending", f"transient peer outage must keep s0 pending, got {dict(j0)}"

    # Step 2: Remote recovers -> s0 now reconstructs LATER peers s1 & s2 and converges all 3 to 我!
    with db.tx() as t:
        t.execute("UPDATE voiceprint_jobs SET next_at = 0 WHERE device = ? AND sentence_id = ?", (DEVICE, rows[0]["id"]))
    monkeypatch.setitem(core.state, "embed", lambda y: BORDERLINE if _tone_idx(y) == 0 else OWNER_VEC)
    anyio.run(voiceprint_backfill.process_pending_once)

    final = db.sentences("", "~", source=DEVICE)
    assert [r["speaker"] for r in final] == ["我", "我", "我"], final
    assert len(asr_calls) == asr_before, "restart peer reconstruction must never repeat ASR"


def test_su1588_p1_7_single_transient_policy_hiccup_and_retention_zero_protection(tmp_path, monkeypatch):
    """SU-1588 P1-7:
    1. A single transient policy failure between checkpoint checks must never be folded into
       `policy_disabled` or `cutoff_restricted` (each checkpoint evaluates policy once).
    2. Under `retention=0`, `retention.step()` MUST protect audio with pending `voiceprint_jobs`
       while policy is transiently unavailable, and delete it once policy recovers and backfill completes.
    """
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    np.savez(T().data / "owner-redimnet2.npz", owner=OWNER_VEC)

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
    _seed_conversation(t0, count=3, dur_s=4)

    async def fin_only():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(fin_only)
    db.set_audio_retention_days(0)
    conv = db.conversations()[0]
    with db.tx() as t:
        db.insert_voices(t, [{"conv": conv["id"]}])

    # Flaky policy provider: call 1 allows, call 2 raises transient error (simulates mid-checkpoint flap!).
    flaky_calls = {"n": 0, "mode": "flaky"}

    class FlakyPolicy:
        def evaluate(self, _tenant_id, _headers):
            flaky_calls["n"] += 1
            if flaky_calls["mode"] == "down":
                raise RuntimeError("policy backend unreachable")
            if flaky_calls["mode"] == "flaky" and flaky_calls["n"] % 2 == 0:
                raise RuntimeError("single transient hiccup")
            return voiceprints.VoiceprintPolicyDecision(allowed=True, enabled=True, allow_other=True, reason="ok")

    voiceprints.set_policy_provider(FlakyPolicy())
    try:
        monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)

        # Part A: Mid-checkpoint single transient error must NEVER flip any job to policy_disabled or cutoff_restricted.
        anyio.run(voiceprint_backfill.process_pending_once)
        bad_skipped = db.conn().execute(
            "SELECT sentence_id, status, reason FROM voiceprint_jobs WHERE status = 'skipped'"
        ).fetchall()
        assert bad_skipped == [], f"transient policy flap must never skip jobs: {[dict(r) for r in bad_skipped]}"

        # Part B: While policy is transiently down, retention.step() MUST NOT delete retention=0 audio!
        flaky_calls["mode"] = "down"
        # Ensure still pending jobs exist.
        with db.tx() as t:
            t.execute("UPDATE voiceprint_jobs SET status = 'pending', next_at = 0 WHERE device = ?", (DEVICE,))
        res_down = retention.step()
        assert res_down is not None and res_down["deleted_pieces"] == 0, res_down
        assert db.conn().execute("SELECT COUNT(*) FROM pieces WHERE device = ?", (DEVICE,)).fetchone()[0] > 0

        # Policy recovers -> backfill completes -> retention.step() now cleans up audio cleanly!
        flaky_calls["mode"] = "ok"
        anyio.run(voiceprint_backfill.process_pending_once)
        assert not db.has_pending_voiceprints(DEVICE, "", "~")
        assert [r["speaker"] for r in db.sentences("", "~", source=DEVICE)] == ["我", "我", "我"]
        res_after = retention.step()
        assert res_after is not None and res_after["deleted_pieces"] >= 1
    finally:
        voiceprints.set_policy_provider(None)


def test_su1588_p1_9_single_subsegment_over_15s_inside_merged_row_detects_tail_music(tmp_path, monkeypatch):
    """SU-1588 P1-9: A merged row whose `segments` contains a single >15s sub-segment (18s + 3s = 21s)
    with music ONLY in 15–18s must chunk the 18s sub-segment into [0–15s, 15–18s], detect `music=1`,
    and persist `seg_emb` windows covering all 3 chunks."""
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    T().seg_emb = True
    np.savez(T().data / "owner-redimnet2.npz", owner=OWNER_VEC)

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
    # 0..15s: tone(0); 15..18s: tone(5) (music ONLY here!); 18..21s: tone(0)
    pcm = np.concatenate([tone(0, 15), tone(5, 3), tone(0, 3)])
    audio.save(DEVICE, int(t0.timestamp() * 1000), wav(pcm), "audio/wav")

    row = {
        "id": "f_long18_3",
        "start": core.iso(t0),
        "end": core.iso(t0 + dt.timedelta(seconds=21)),
        "speaker": "S?",
        "speaker_confidence": 0.0,
        "text": "超长单段合并句",
        "source": DEVICE,
        "engine": "stub",
        "shown_at": core.iso(t0 + dt.timedelta(seconds=21)),
    }
    raw_segs = [
        {"start": core.iso(t0), "end": core.iso(t0 + dt.timedelta(seconds=18)), "engine_speaker": "E0"},
        {"start": core.iso(t0 + dt.timedelta(seconds=18)), "end": core.iso(t0 + dt.timedelta(seconds=21)), "engine_speaker": "E0"},
    ]
    with db.tx() as t:
        rids = db.insert_sentences(t, [row])
        db.enqueue_voiceprint_jobs(
            t, DEVICE, [row], rids, ["E0"],
            allow_owner=True, piece_key=core.iso(t0), segments_by_row=[raw_segs],
        )

    music_windows: list[tuple[int, float]] = []
    monkeypatch.setitem(core.state, "music", lambda y: (music_windows.append((_tone_idx(y), len(y) / SR)), _tone_idx(y) == 5)[1])
    monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)

    anyio.run(voiceprint_backfill.process_pending_once)

    saved = db.sentences("", "~", source=DEVICE)[0]
    assert saved["music"] == 1, f"music in 15..18s tail of 18s subsegment was missed! windows={music_windows}"
    assert saved["speaker"] != "S?"
    assert len(music_windows) == 3, f"expected 3 chunked windows (15s, 3s, 3s), got {music_windows}"
    seg_rows = db.conn().execute(
        "SELECT start_ms, end_ms FROM seg_emb WHERE device = ? ORDER BY start_ms", (DEVICE,)
    ).fetchall()
    assert len(seg_rows) == 3, f"expected 3 seg_emb windows for [0-15, 15-18, 18-21], got {[tuple(r) for r in seg_rows]}"
    base_ms = db.ms(row["start"])
    spans = [(r["start_ms"] - base_ms, r["end_ms"] - base_ms) for r in seg_rows]
    assert spans == [(0, 15000), (15000, 18000), (18000, 21000)], spans


# ---------------------------------------------------------------------------
# SU-1592 Final Incremental Review Regression Tests (5 boundary fixes)
# ---------------------------------------------------------------------------


def test_su1592_1_clear_voiceprints_cancels_inflight_tcp_connect_zero_bytes_sent(tmp_path, monkeypatch):
    """SU-1592 #1 (P0): When `routes_voices.voiceprints_clear()` runs while an async backfill
    `/music`, `/embed`, or peer-reconstruction `/embed` request has passed pre-send guards and is
    paused inside `anyio.connect_tcp`, `clear_voiceprints()` cancels the pre-wipe request outside
    SQL locks and waits for exit so 0 bytes ever reach the remote server after resume."""
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    from alldayrec import compute, routes_voices

    wire: list[tuple[str, int]] = []

    class Sink(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            n = int(self.headers.get("Content-Length") or 0)
            body_in = self.rfile.read(n) if n else b""
            wire.append((self.path, len(body_in)))
            resp = b'{"embedding":[1,0,0,0],"music":false}'
            self.send_response(200)
            self.send_header("Content-Length", str(len(resp)))
            self.end_headers()
            self.wfile.write(resp)

    srv = ThreadingHTTPServer(("127.0.0.1", 0), Sink)
    th = threading.Thread(target=lambda: srv.serve_forever(0.01), daemon=True)
    th.start()
    try:
        for path in ("music", "embed", "peer"):
            wire.clear()
            sub = tmp_path / path
            sub.mkdir()
            rig(sub, monkeypatch, hear)
            T().watch_until = 0.0
            monkeypatch.setattr(compute, "DIM", 4)
            remote = compute.Remote(f"http://127.0.0.1:{srv.server_port}", "synthetic", 10.0, fail_fast=False)
            remote.ok = True
            monkeypatch.setitem(core.state, "embed", remote.embed)
            monkeypatch.setitem(core.state, "music", remote.music if path == "music" else None)

            t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
            rows = [
                dict(
                    id=f"s{i}", source=DEVICE, text=str(i),
                    start=core.iso(t0 + dt.timedelta(seconds=4 * i)),
                    end=core.iso(t0 + dt.timedelta(seconds=4 * (i + 1))),
                    shown_at=core.iso(t0 + dt.timedelta(seconds=4 * (i + 1))),
                    speaker="S?", speaker_confidence=0.0, engine="stub",
                )
                for i in range(3)
            ]
            with db.tx() as t:
                rids = db.insert_sentences(t, rows)
                db.enqueue_voiceprint_jobs(t, DEVICE, rows, rids, [None] * 3, allow_owner=True, session_ids=[1] * 3)
                if path == "peer":
                    t.execute("UPDATE voiceprint_jobs SET status = 'done' WHERE sentence_id != 's0'")
            audio.save(DEVICE, int(t0.timestamp() * 1000), wav(np.concatenate([tone(i, 4) for i in range(3)])), "audio/wav")

            _, dec0, stamp0 = voiceprint_backfill._snapshot_policy()
            entered = anyio.Event()
            resume = anyio.Event()
            orig_connect = anyio.connect_tcp

            async def paused_connect(*args, **kwargs):
                entered.set()
                await resume.wait()
                return await orig_connect(*args, **kwargs)

            monkeypatch.setattr(anyio, "connect_tcp", paused_connect)

            async def run_case():
                async def work():
                    if path != "peer":
                        await voiceprint_backfill.process_pending_once()
                        return
                    first_job = [dict(r) for r in db.conn().execute(
                        "SELECT * FROM voiceprint_jobs WHERE sentence_id = 's0'"
                    ).fetchall()]
                    try:
                        await voiceprint_backfill._reconstruct_done_peers(
                            DEVICE, None, first_job, {"s0"}, stamp0, dec0,
                            remote.embed, {}, T().stop_event,
                        )
                    except voiceprint_backfill._AbortBase:
                        pass

                async with anyio.create_task_group() as tg:
                    tg.start_soon(work)
                    with anyio.fail_after(5.0):
                        await entered.wait()
                    res = await routes_voices.voiceprints_clear()
                    assert res["cleared"] is True
                    resume.set()

            anyio.run(run_case)
            remote.http.close()
            assert wire == [], f"{path} leaked outbound bytes after clear_voiceprints(): {wire}"
            j0 = db.conn().execute(
                "SELECT status, reason FROM voiceprint_jobs WHERE sentence_id = 's0'"
            ).fetchone()
            assert tuple(j0) == ("skipped", "voiceprints_cleared")
            db.close_thread()
    finally:
        srv.shutdown()
        srv.server_close()
        th.join(timeout=2.0)


def test_su1592_2_no_nested_policy_eval_or_tx_policy_callback_and_seg_emb_atomic(tmp_path, monkeypatch):
    """SU-1592 #2 (P1):
    1. External policy provider is NEVER invoked while `db.conn().in_transaction` is True.
    2. Single transient policy error at pipeline finalization (calls #2/#3) never permanently stamps
       `allow_owner = 0`.
    3. Single transient policy error at any call index during backfill never produces `done` with
       mislabeled `S1` or partial `seg_emb` (always 3/3 `seg_emb` when 3/3 `done`).
    """
    class FlapPolicy:
        def __init__(self, fail_at: int):
            self.fail_at = fail_at
            self.in_tx: list[bool] = []

        def evaluate(self, _tenant_id, _headers):
            self.in_tx.append(db.conn().in_transaction)
            if len(self.in_tx) == self.fail_at:
                raise RuntimeError("injected transient policy failure")
            return voiceprints.VoiceprintPolicyDecision(allowed=True, enabled=True, allow_other=True, reason="ok")

    # Part A: Pipeline startup/finalization with transient failure at call 2 or 3 keeps allow_owner=1.
    for fail_at in (0, 2, 3):
        sub = tmp_path / f"pipe_{fail_at}"
        sub.mkdir()
        rig(sub, monkeypatch, hear)
        T().watch_until = 0.0
        np.savez(T().data / "owner-redimnet2.npz", owner=OWNER_VEC)
        t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
        _seed_conversation(t0, count=3, dur_s=4)

        pol = FlapPolicy(fail_at)
        voiceprints.set_policy_provider(pol)
        try:
            async def fin_only():
                async with anyio.create_task_group() as tg:
                    tg.start_soon(device_pipeline.pipeline, DEVICE)
                    with anyio.fail_after(5.0):
                        while db.kv(f"end_at:{DEVICE}") is not None:
                            await anyio.sleep(0.02)
                    tg.cancel_scope.cancel()

            anyio.run(fin_only)
            assert not any(pol.in_tx), f"policy callback ran inside SQLite tx during pipeline: {pol.in_tx}"
            allow_flags = [
                r["allow_owner"] for r in db.conn().execute(
                    "SELECT allow_owner FROM voiceprint_jobs ORDER BY sentence_start"
                ).fetchall()
            ]
            assert allow_flags == [1, 1, 1], f"fail_at={fail_at} wrongly stamped allow_owner={allow_flags}"

            # Recover policy -> backfill converges to all 我.
            voiceprints.set_policy_provider(FlapPolicy(0))
            monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)
            anyio.run(voiceprint_backfill.process_pending_once)
            assert [r["speaker"] for r in db.sentences("", "~", source=DEVICE)] == ["我", "我", "我"]
        finally:
            voiceprints.set_policy_provider(None)
            db.close_thread()

    # Part B: Backfill with seg_emb=True and transient failure at every call index 0..20.
    for fail_at in range(0, 21):
        sub = tmp_path / f"bf_{fail_at}"
        sub.mkdir()
        rig(sub, monkeypatch, hear)
        T().watch_until = 0.0
        T().seg_emb = True
        np.savez(T().data / "owner-redimnet2.npz", owner=OWNER_VEC)
        t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
        rows = [
            dict(
                id=f"s{i}", source=DEVICE, text=str(i),
                start=core.iso(t0 + dt.timedelta(seconds=4 * i)),
                end=core.iso(t0 + dt.timedelta(seconds=4 * (i + 1))),
                shown_at=core.iso(t0 + dt.timedelta(seconds=4 * (i + 1))),
                speaker="S?", speaker_confidence=0.0, engine="stub",
            )
            for i in range(3)
        ]
        with db.tx() as t:
            rids = db.insert_sentences(t, rows)
            db.enqueue_voiceprint_jobs(t, DEVICE, rows, rids, [None] * 3, allow_owner=True, session_ids=[1] * 3)
        audio.save(DEVICE, int(t0.timestamp() * 1000), wav(np.concatenate([tone(i, 4) for i in range(3)])), "audio/wav")

        pol = FlapPolicy(fail_at)
        voiceprints.set_policy_provider(pol)
        monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)
        monkeypatch.setitem(core.state, "music", None)
        try:
            anyio.run(voiceprint_backfill.process_pending_once)
            assert not any(pol.in_tx), f"fail_at={fail_at}: policy callback ran inside SQLite tx!"
            job_rows = [
                (r["status"], r["reason"]) for r in db.conn().execute(
                    "SELECT status, reason FROM voiceprint_jobs ORDER BY sentence_start"
                ).fetchall()
            ]
            assert not any(s == "skipped" for s, _ in job_rows), f"fail_at={fail_at}: {job_rows}"
            if all(s == "done" for s, _ in job_rows):
                assert [r["speaker"] for r in db.sentences("", "~", source=DEVICE)] == ["我", "我", "我"]
                seg_count = db.conn().execute("SELECT COUNT(*) FROM seg_emb").fetchone()[0]
                assert seg_count == 3, f"fail_at={fail_at}: expected 3/3 seg_emb when done, got {seg_count}"
        finally:
            voiceprints.set_policy_provider(None)
            db.close_thread()


def test_su1592_3_retention_zero_protects_4_day_old_pending_voiceprints_until_done(tmp_path, monkeypatch):
    """SU-1592 #3 (P1): `retention=0` protects pending `voiceprint_jobs` audio regardless of age
    (decoupled from the 3-day `voices_since` sampling horizon), including 4-day-old recordings during
    a transient policy outage, and deletes them once backfill reaches terminal state."""
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    np.savez(T().data / "owner-redimnet2.npz", owner=OWNER_VEC)

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 150) - dt.timedelta(days=4)
    _seed_conversation(t0, count=3, dur_s=4)

    async def fin_only():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            with anyio.fail_after(5.0):
                while db.kv(f"end_at:{DEVICE}") is not None:
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()

    anyio.run(fin_only)
    db.set_audio_retention_days(0)
    with db.tx() as t:
        db.insert_voices(t, [{"conv": db.conversations()[0]["id"]}])

    class OutagePolicy:
        def __init__(self, down: bool):
            self.down = down

        def evaluate(self, _tenant_id, _headers):
            if self.down:
                raise RuntimeError("policy transiently down")
            return voiceprints.VoiceprintPolicyDecision(allowed=True, enabled=True, allow_other=True, reason="ok")

    pol = OutagePolicy(down=True)
    voiceprints.set_policy_provider(pol)
    monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)
    try:
        # 4-day-old recording stays protected while policy is down and voiceprint_jobs is pending.
        anyio.run(voiceprint_backfill.process_pending_once)
        assert db.has_pending_voiceprints(DEVICE, "", "~")
        res_down = retention.step()
        assert res_down is not None and res_down["deleted_pieces"] == 0
        assert db.conn().execute("SELECT COUNT(*) FROM pieces").fetchone()[0] == 1

        # Policy recovers -> backfill succeeds -> retention deletes the 4-day-old piece cleanly.
        pol.down = False
        anyio.run(voiceprint_backfill.process_pending_once)
        assert not db.has_pending_voiceprints(DEVICE, "", "~")
        assert [r["speaker"] for r in db.sentences("", "~", source=DEVICE)] == ["我", "我", "我"]
        res_up = retention.step()
        assert res_up is not None and res_up["deleted_pieces"] == 1
        assert db.conn().execute("SELECT COUNT(*) FROM pieces").fetchone()[0] == 0
    finally:
        voiceprints.set_policy_provider(None)


def test_su1592_4_open_session_reconstruct_paginates_all_501_done_peers(tmp_path, monkeypatch):
    """SU-1592 #4 (P1): Open-session peer reconstruction paginates past `MAX_CONV_BATCH=500` so a
    502-sentence session (`s0` pending + `s1..s501` done, with `s500` and `s501` carrying OWNER_VEC)
    collects all 502 items including `s501` and labels `s0` as `我`."""
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    T().seg_emb = True
    np.savez(T().data / "owner-redimnet2.npz", owner=OWNER_VEC)
    monkeypatch.setattr(voiceprint_backfill, "MAX_CONV_BATCH", 500)
    monkeypatch.setitem(core.state, "embed", lambda y: OWNER_VEC)
    monkeypatch.setitem(core.state, "music", None)

    n = 502
    origin = dt.datetime.fromtimestamp(round(time.time()) - 2400)
    st = lambda i: core.iso(origin + dt.timedelta(seconds=4 * i))
    rows = [
        dict(id=f"s{i}", source=DEVICE, text=str(i), start=st(i), end=st(i + 1), shown_at=st(i + 1),
             speaker="S?", speaker_confidence=0.0, engine="stub")
        for i in range(n)
    ]
    with db.tx() as t:
        ids = db.insert_sentences(t, rows)
        for j in range(0, n, 50):
            sl = slice(j, j + 50)
            engs = ["E0" if k in (0, 500, 501) else "E1" for k in range(j, min(n, j + 50))]
            db.enqueue_voiceprint_jobs(t, DEVICE, rows[sl], ids[sl], engs, allow_owner=True, session_ids=[1] * len(rows[sl]), piece_key=st(j))
        db.put_kv(f"open_conversation:{DEVICE}", dict(start=st(0), end=st(n), session_id=1, sentences=rows), t)
        t.execute("UPDATE voiceprint_jobs SET status = 'done' WHERE sentence_id != 's0'")
        for k in range(1, n):
            voiceprint_backfill._write_seg_embs(t, DEVICE, rows[k], ids[k], [(rows[k], OWNER_VEC if k in (500, 501) else OTHER_VEC)])
    audio.save(DEVICE, int(origin.timestamp() * 1000), wav(tone(0, 4)), "audio/wav")

    seen_groups: list[tuple[int, str]] = []
    real_relabel = voiceprint_backfill._relabel_with_confidence

    def track_relabel(items, *args):
        seen_groups.append((len(items), items[-1]["id"]))
        return real_relabel(items, *args)

    monkeypatch.setattr(voiceprint_backfill, "_relabel_with_confidence", track_relabel)
    anyio.run(voiceprint_backfill.process_pending_once)

    assert seen_groups == [(502, "s501")], f"expected full paginated 502 peers through s501, got {seen_groups}"
    final_labels = [r["speaker"] for r in db.sentences("", "~", source=DEVICE)]
    assert final_labels[0] == "我" and final_labels[-2:] == ["我", "我"]


def test_su1592_5_split_max_embed_short_tail_under_0_3s_preserves_music_and_seg_emb(tmp_path, monkeypatch):
    """SU-1592 #5 (Boundary): A >15s sub-segment whose trailing tail would fall below `MIN_EMBED_S`
    (e.g. `15.2s + 3s`, with music ONLY in `15.0..15.2s`) borrows from the penultimate window so
    every window is >= 0.3s and <= 15s, preserving tail music detection and `seg_emb` coverage."""
    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    T().seg_emb = True

    t0 = dt.datetime.fromtimestamp(round(time.time()) - 90)
    pcm = np.concatenate([tone(0, 15), tone(5, 0.2), tone(2, 3)])
    audio.save(DEVICE, int(t0.timestamp() * 1000), wav(pcm), "audio/wav")

    row = {
        "id": "f_long15_2",
        "start": core.iso(t0),
        "end": core.iso(t0 + dt.timedelta(seconds=18.2)),
        "speaker": "S?",
        "speaker_confidence": 0.0,
        "text": "短尾超长合并句",
        "source": DEVICE,
        "engine": "stub",
        "shown_at": core.iso(t0 + dt.timedelta(seconds=18.2)),
    }
    raw_segs = [
        {"start": core.iso(t0), "end": core.iso(t0 + dt.timedelta(seconds=15.2)), "engine_speaker": "E0"},
        {"start": core.iso(t0 + dt.timedelta(seconds=15.2)), "end": core.iso(t0 + dt.timedelta(seconds=18.2)), "engine_speaker": "E0"},
    ]
    with db.tx() as t:
        rids = db.insert_sentences(t, [row])
        db.enqueue_voiceprint_jobs(
            t, DEVICE, [row], rids, ["E0"],
            allow_owner=True, piece_key=core.iso(t0), segments_by_row=[raw_segs],
        )

    windows: list[tuple[int, float]] = []
    monkeypatch.setitem(core.state, "music", lambda y: (windows.append((_tone_idx(y), len(y) / SR)), _tone_idx(y) == 5)[1])
    monkeypatch.setitem(core.state, "embed", lambda y: np.eye(4, dtype=np.float32)[{0: 0, 5: 1, 2: 2}[_tone_idx(y)]])

    anyio.run(voiceprint_backfill.process_pending_once)

    saved = db.sentences("", "~", source=DEVICE)[0]
    assert saved["music"] == 1, f"tail music in 15.0..15.2s was dropped! windows={windows}"
    assert windows == [(0, 14.9), (5, 0.3), (2, 3.0)], windows
    base_ms = db.ms(row["start"])
    spans = [
        (r["start_ms"] - base_ms, r["end_ms"] - base_ms)
        for r in db.conn().execute("SELECT start_ms, end_ms FROM seg_emb WHERE device = ? ORDER BY start_ms", (DEVICE,)).fetchall()
    ]
    assert spans == [(0, 14900), (14900, 15200), (15200, 18200)], spans


# ---------------------------------------------------------------------------
# SU-1596 Final OOM Guard Regression Test (6,000 sentences, engine_speaker=None)
# ---------------------------------------------------------------------------


def test_su1596_6000_sentences_none_engine_speaker_bounded_memory_and_cross_page_votes(tmp_path, monkeypatch):
    """SU-1596 P1: Reconstructing a 6,000-sentence (2.5h, 1.5s/utterance) open session with
    `engine_speaker=None` (where naive N×N float64 `_pairwise_distance` would allocate ~550 MiB)
    must keep `tracemalloc` peak strictly < 32 MiB while preserving full cross-page owner voting
    (`s0` + `s5998` + `s5999` -> `我`, `s1..s5997` -> `S1`)."""
    import tracemalloc
    from alldayrec import cluster

    rig(tmp_path, monkeypatch, hear)
    T().watch_until = 0.0
    T().seg_emb = True

    # Realistic 192-dim ReDimNet2 unit vectors to exercise production vector memory footprint.
    owner_192 = np.zeros(192, dtype=np.float32)
    owner_192[0] = 1.0
    other_192 = np.zeros(192, dtype=np.float32)
    other_192[1] = 1.0
    np.savez(T().data / "owner-redimnet2.npz", owner=owner_192)
    monkeypatch.setattr(voiceprint_backfill, "MAX_CONV_BATCH", 500)
    monkeypatch.setitem(core.state, "embed", lambda y: owner_192)
    monkeypatch.setitem(core.state, "music", None)

    n = 6000
    origin = dt.datetime.fromtimestamp(round(time.time()) - 9600)
    st = lambda i: core.iso(origin + dt.timedelta(milliseconds=1500 * i))
    rows = [
        dict(id=f"s{i}", source=DEVICE, text=str(i), start=st(i), end=st(i + 1), shown_at=st(i + 1),
             speaker="S?", speaker_confidence=0.0, engine="stub")
        for i in range(n)
    ]
    with db.tx() as t:
        ids = db.insert_sentences(t, rows)
        # All engine_speaker=None (worst case: every sentence is an independent ("alone", i) unit).
        db.enqueue_voiceprint_jobs(
            t, DEVICE, rows, ids, [None] * n, allow_owner=True, session_ids=[1] * n, piece_key=None
        )
        t.execute("UPDATE voiceprint_jobs SET status = 'done' WHERE sentence_id != 's0'")
        owner_blob = db.blob_f16(owner_192)
        other_blob = db.blob_f16(other_192)
        seg_rows = [
            (
                DEVICE,
                db.ms(rows[k]["start"]),
                db.ms(rows[k]["end"]),
                0,
                None,
                "stub-model",
                owner_blob if k in (n - 2, n - 1) else other_blob,
                0.0,
                ids[k],
                0,
                rows[k]["start"],
            )
            for k in range(1, n)
        ]
        t.executemany(
            "INSERT INTO seg_emb (device, start_ms, end_ms, part, engine_speaker, model, e, gain_db, sentence, seg, sentence_start) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            seg_rows,
        )
    audio.save(DEVICE, int(origin.timestamp() * 1000), wav(tone(0, 2)), "audio/wav")
    db.close_thread()
    db.open_db(tmp_path / "live.db")
    T().seg_emb = True

    max_matrix_n = {"n": 0}
    real_pw = cluster._pairwise_distance

    def spy_pw(X, metric):
        max_matrix_n["n"] = max(max_matrix_n["n"], int(X.shape[0]))
        return real_pw(X, metric)

    monkeypatch.setattr(cluster, "_pairwise_distance", spy_pw)

    tracemalloc.start()
    try:
        tracemalloc.reset_peak()
        anyio.run(voiceprint_backfill.process_pending_once)
        _, peak_bytes = tracemalloc.get_traced_memory()
    finally:
        tracemalloc.stop()

    peak_mib = peak_bytes / (1024 * 1024)
    assert max_matrix_n["n"] <= voiceprint_backfill.MAX_CLUSTER_UNITS, (
        f"distance matrix exceeded cap: {max_matrix_n['n']} > {voiceprint_backfill.MAX_CLUSTER_UNITS}"
    )
    assert peak_mib < 32.0, f"6,000-sentence backfill tracemalloc peak too high: {peak_mib:.2f} MiB (limit 32 MiB)"

    final_by_id = {
        r["id"]: r["speaker"]
        for r in db.conn().execute(
            "SELECT id, speaker FROM sentences WHERE source = ? AND id IN ('s0', 's1', 's3000', 's5997', 's5998', 's5999')",
            (DEVICE,),
        ).fetchall()
    }
    assert final_by_id["s0"] == "我", final_by_id
    assert final_by_id["s5998"] == "我" and final_by_id["s5999"] == "我", final_by_id
    assert final_by_id["s1"] == "S1" and final_by_id["s3000"] == "S1" and final_by_id["s5997"] == "S1", final_by_id
    j0 = db.conn().execute("SELECT status FROM voiceprint_jobs WHERE sentence_id = 's0'").fetchone()
    assert j0["status"] == "done"
