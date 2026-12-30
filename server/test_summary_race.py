"""Summary model calls finish in a chosen order; no network or timing sleeps."""
import anyio
import pytest

from alldayrec import core, db, live, routes_api, routes_sentences, routes_speakers, summaries, summary, tenant


CID = "c20261020100000"
START = "2026-10-20T10:00:00.000"


class Model:
    def __init__(self):
        self.calls = []
        self.pushes = []

    async def chat(self, text, *args):
        call = {"text": text, "gate": anyio.Event(), "owner": core.conversation_rows(db.conversation(CID))[0]["speaker"]}
        self.calls.append(call)
        await call["gate"].wait()
        if call.get("error"):
            raise ValueError("synthetic model error")
        return {"title": "Meeting", "summary": text,
                "todos": [{"text": "Send draft", "owner": call["owner"], "to": None, "at": "10:00:00"}]}, {}

    async def broadcast(self, msg):
        if msg["type"] == "summary":
            self.pushes.append(msg)

    async def started(self, n):
        await anyio.wait_all_tasks_blocked()
        assert len(self.calls) == n

    async def finish(self, i):
        self.calls[i]["gate"].set()
        await anyio.wait_all_tasks_blocked()


@pytest.fixture
def model(tmp_path, monkeypatch):
    db.open_db(tmp_path / "test.db")
    rows = [dict(id=f"r{i}", start=f"2026-10-20T10:00:{i:02}.000", end=f"2026-10-20T10:00:{i:02}.900",
                 speaker=label, text=f"Statement {i}", source="mic")
            for i, label in enumerate(("S1", "S2", "S3", "S1"))]
    with db.tx() as t:
        db.insert_sentences(t, rows)
        db.insert_conversation(t, dict(id=CID, start=START, end=rows[-1]["end"], participants=["S1", "S2", "S3"],
                                       sentences=len(rows), speech_s=120, device="mic"))
        db.put_summary(dict(conversation=CID, status="done", title="Before", summary="Before", todos=[
            dict(text="Send draft", owner="S1", to=None, at=START)]), t)
        t.execute("INSERT INTO aliases VALUES (?, ?)", ("Teammate", "Ada"))
    db.mark_todos(db.todo_ids(CID, db.summary(CID)["todos"]), "done")
    monkeypatch.setitem(core.state, "embed", None)
    m = Model()
    monkeypatch.setattr(summary, "chat", m.chat)
    monkeypatch.setattr(summaries.ws, "broadcast", m.broadcast)
    return m


def run_workers(scenario):
    async def run():
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tg:
                for _ in range(4):
                    tg.start_soon(summaries.summarize_loop)
                await scenario()
                tg.cancel_scope.cancel()
    anyio.run(run)


def test_three_renames_out_of_order_keep_latest_names(model):
    marks = db.closed_todos()

    async def scenario():
        for i, name in enumerate(("Ada", "Ben", "Cleo")):
            await routes_speakers.rename(CID, {"from": f"S{i + 1}", "to": name})
            await model.started(i + 1)
        # Rename 3 finishes first, then rename 1, then rename 2 (the reported race).
        for i in (2, 0, 1):
            await model.finish(i)
        stored = db.summary(CID)
        assert all(name in stored["summary"] for name in ("Ada", "Ben", "Cleo"))
        assert not any(label in stored["summary"] for label in ("S1", "S2", "S3"))
        assert [p["summary"] for p in model.pushes] == [model.calls[2]["text"]]
        assert stored["todos"][0]["owner"] == "Ada" and len(stored["todos"]) == 1
        assert db.closed_todos() == marks
        assert [tuple(r) for r in db.conn().execute("SELECT * FROM aliases")] == [("Teammate", "Ada")]
    run_workers(scenario)


def test_single_rename_runs_exactly_one_rewrite(model):
    async def scenario():
        await routes_speakers.rename(CID, {"from": "S1", "to": "Ada"})
        await model.started(1)
        await model.finish(0)
        assert len(model.calls) == len(model.pushes) == 1
        assert "Ada" in db.summary(CID)["summary"] and "S1" not in db.summary(CID)["summary"]
        assert tenant.T().summaries[1].statistics().current_buffer_used == 0
    run_workers(scenario)


@pytest.mark.parametrize("existing_generation", [None, 7])
def test_request_without_generation_runs_normally(model, existing_generation):
    async def scenario():
        if existing_generation is not None:
            tenant.T().summary_generations[CID] = existing_generation
        tenant.T().summaries[0].send_nowait(db.conversation(CID))
        await model.started(1)
        await model.finish(0)
        assert db.summary(CID)["summary"] == model.calls[0]["text"]
        assert [p["summary"] for p in model.pushes] == [model.calls[0]["text"]]
        # The worker survives and can process the next generation-aware request.
        await routes_api.resummarize(CID)
        await model.started(2)
        await model.finish(1)
        assert len(model.pushes) == 2
    run_workers(scenario)


@pytest.mark.parametrize("keep", [False, True])
def test_failed_queue_write_keeps_inflight_summary_current(model, monkeypatch, keep):
    def fail_write(*args, **kwargs):
        raise RuntimeError("synthetic database write failure")

    async def scenario():
        await routes_api.resummarize(CID)
        await model.started(1)
        generation = tenant.T().summary_generations[CID]
        if keep:
            db.put_summary({**db.summary(CID), "error": "previous attempt failed"})
        with monkeypatch.context() as patch:
            patch.setattr(db, "store_summary", fail_write)
            with pytest.raises(RuntimeError, match="synthetic database write failure"):
                core.queue_summary(db.conversation(CID), keep=keep)
        assert tenant.T().summary_generations[CID] == generation
        assert tenant.T().summaries[1].statistics().current_buffer_used == 0
        await model.finish(0)
        assert db.summary(CID)["summary"] == model.calls[0]["text"]
        assert db.summary(CID)["error"] is None
        assert [p["summary"] for p in model.pushes] == [model.calls[0]["text"]]
    run_workers(scenario)


def test_superseded_queued_requests_skip_model_calls(model):
    async def scenario():
        # These endpoints don't yield between queuing: only the last request should need a model call.
        for name in ("Ada", "Ben", "Cleo"):
            await routes_speakers.rename(CID, {"from": db.conversation(CID)["participants"][0], "to": name})
        await routes_api.resummarize(CID)
        await model.started(1)
        await model.finish(0)
        assert "Cleo" in db.summary(CID)["summary"] and len(model.pushes) == 1
    run_workers(scenario)


def test_superseded_failure_does_not_retry_or_change_new_summary(model, monkeypatch):
    async def no_retry(delay):
        pytest.fail("a superseded failure must not retry or back off")
    monkeypatch.setattr(summaries.anyio, "sleep", no_retry)

    async def scenario():
        await routes_api.resummarize(CID)
        await model.started(1)
        await routes_speakers.rename(CID, {"from": "S1", "to": "Ada"})
        await model.started(2)
        await model.finish(1)
        model.calls[0]["error"] = True
        await model.finish(0)
        assert len(model.calls) == 2 and len(model.pushes) == 1
        assert db.summary(CID)["summary"] == model.calls[1]["text"]
        assert db.summary(CID)["error"] is None
    run_workers(scenario)


def test_sentence_correction_to_existing_participant_rewrites(model):
    async def scenario():
        await routes_api.resummarize(CID)
        await model.started(1)
        # S1 has two rows; correcting just one to existing S2 must invalidate the old input.
        await routes_sentences.sentence_speaker("r0", {"conv": CID, "to": "S2"})
        await model.started(2)
        await model.finish(1)
        await model.finish(0)
        assert db.summary(CID)["summary"] == model.calls[1]["text"]
        assert [p["summary"] for p in model.pushes] == [model.calls[1]["text"]]
    run_workers(scenario)


@pytest.mark.parametrize("first", ["manual", "final", "live"])
def test_all_summary_sources_share_latest_request_guard(model, monkeypatch, first):
    async def final(tl, rows, tags, start, todos=""):
        return await model.chat(summary.transcript(rows))
    monkeypatch.setattr(live, "final", final)

    async def scenario():
        if first == "manual":  # also the resummarize CLI's POST endpoint
            await routes_api.resummarize(CID)
        else:
            c = db.conversation(CID)
            if first == "live":
                c["via_live"] = True
                db.put_timeline(CID, {"messages": [{"role": "user", "content": "Synthetic meeting"}]})
            core.queue_summary(c)
        await model.started(1)
        await routes_speakers.rename(CID, {"from": "S1", "to": "Ada"})
        await model.started(2)
        await model.finish(1)
        await model.finish(0)
        assert db.summary(CID)["summary"] == model.calls[1]["text"]
        assert [p["summary"] for p in model.pushes] == [model.calls[1]["text"]]
        # A later manual/CLI request must still run after an edit.
        await routes_api.resummarize(CID)
        await model.started(3)
        await model.finish(2)
        assert len(model.pushes) == 2
    run_workers(scenario)


def test_handoff_waits_until_summary_and_notification_complete(model, monkeypatch):
    dispatched = []
    async def notify(c, res):
        assert tenant.T().active_batches == 1
        assert db.summary(c["id"])["status"] == "done"
        dispatched.append(c["id"])
    monkeypatch.setattr(summaries.push_dispatch, "emit_for_summary", notify)
    async def scenario():
        await routes_api.resummarize(CID)
        await model.started(1)
        owner = tenant.T()
        owner.draining = True
        assert owner.active_batches == 1
        await model.finish(0)
        assert owner.active_batches == 0
        assert dispatched == [CID]
        assert len(model.calls) == 1
    run_workers(scenario)


def test_drain_wakes_a_worker_in_retry_backoff(model, monkeypatch):
    async def scenario():
        owner = tenant.T()
        monkeypatch.setattr(owner, "processing_policy", lambda _: True)
        results = []

        async def retry():
            results.append(await tenant.retry_when_active(300))

        with anyio.fail_after(5):
            async with anyio.create_task_group() as tg:
                tg.start_soon(retry)
                await anyio.wait_all_tasks_blocked()
                assert results == []
                owner.draining = True
                owner.drain_requested.set()
        assert results == [False]
    anyio.run(scenario)


def test_paused_worker_can_exit_on_drain(model, monkeypatch):
    async def scenario():
        owner = tenant.T()
        monkeypatch.setattr(owner, "processing_policy", lambda _: False)
        owner.draining = True
        with anyio.fail_after(5), pytest.raises(tenant.TenantDraining):
            await tenant.wait_processing()
    anyio.run(scenario)


def test_paused_sibling_does_not_cancel_summary_worker(model, monkeypatch):
    owner = tenant.T()
    notified = []

    async def notify(c, res):
        assert owner.active_batches == 1
        notified.append(c["id"])

    monkeypatch.setattr(summaries.push_dispatch, "emit_for_summary", notify)

    async def run():
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tg:
                tg.start_soon(summaries.summary_worker)
                await anyio.wait_all_tasks_blocked()
                core.queue_summary(db.conversation(CID))
                await model.started(1)
                owner.processing_policy = lambda _: False
                owner.summaries[0].send_nowait(db.conversation(CID))
                while not owner.drain_requested.statistics().tasks_waiting:
                    await anyio.sleep(0.01)
                owner.draining = True
                owner.drain_requested.set()
                await anyio.wait_all_tasks_blocked()
                assert owner.active_batches == 1
                await model.finish(0)
                assert notified == [CID] and owner.active_batches == 0
                assert not any(e["kind"] == "error" for e in owner.events)
                tg.cancel_scope.cancel()
    anyio.run(run)


@pytest.mark.parametrize("paused", [True, False])
def test_drain_on_last_summary_attempt_keeps_pending(model, monkeypatch, paused):
    owner = tenant.T()
    attempts = []

    async def retry(delay):
        return True

    async def attempt(c, tags):
        attempts.append(c["id"])
        if len(attempts) == 4:
            owner.draining = True
            owner.drain_requested.set()
            if paused:
                owner.processing_policy = lambda _: False
                await tenant.wait_processing()
        raise ValueError("synthetic model error")

    monkeypatch.setattr(tenant, "retry_when_active", retry)
    monkeypatch.setattr(summaries, "summarize", attempt)

    async def run():
        core.queue_summary(db.conversation(CID))
        async with anyio.create_task_group() as tg:
            tg.start_soon(summaries.summarize_loop)
            with anyio.fail_after(3):
                while len(attempts) < 4 or owner.active_batches:
                    await anyio.sleep(0.01)
            assert db.summary(CID)["status"] == "pending"
            assert not model.pushes and owner.active_batches == 0
            tg.cancel_scope.cancel()
    anyio.run(run)


@pytest.mark.parametrize("when", ["before", "during", "cancel", "error"])
def test_drain_counts_background_gate_through_resolution(model, monkeypatch, when):
    from alldayrec import todo_analysis
    owner = tenant.T()
    owner.todo_gate = "on"
    evaluating, release, resolving, finish = (anyio.Event() for _ in range(4))

    async def evaluate(c, expected_revision):
        evaluating.set()
        await release.wait()
        if when == "error":
            raise ValueError("synthetic gate failure")
        return []

    async def resolve(c):
        resolving.set()
        await finish.wait()

    monkeypatch.setattr(todo_analysis.todo_gate, "evaluate", evaluate)
    monkeypatch.setattr(todo_analysis, "resolve_todos", resolve)

    async def run():
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tg:
                tg.start_soon(summaries.summary_worker)
                await anyio.wait_all_tasks_blocked()
                core.queue_summary(db.conversation(CID))
                await model.started(1)
                if when == "before":
                    owner.draining = True
                    owner.drain_requested.set()
                await model.finish(0)
                if when == "before":
                    assert db.summary(CID)["status"] == "done"
                    assert owner.active_batches == 0
                    assert not evaluating.is_set()
                    assert db.kv("summary_cursor:todos") < db.kv("summary_commit_seq")
                    tg.cancel_scope.cancel()
                    return
                await evaluating.wait()
                assert db.summary(CID)["status"] == "done"
                assert owner.active_batches == 1
                owner.draining = True
                owner.drain_requested.set()
                if when != "cancel":
                    release.set()
                    await resolving.wait()
                    assert owner.active_batches == 1
                    finish.set()
                    await anyio.wait_all_tasks_blocked()
                    assert owner.active_batches == 0
                    assert db.kv("summary_cursor:todos") == db.kv("summary_commit_seq")
                tg.cancel_scope.cancel()
            assert owner.active_batches == 0
            if when == "cancel":
                assert db.kv("summary_cursor:todos") < db.kv("summary_commit_seq")
    anyio.run(run)
    if when == "before":
        # Replacement mount resumes the durable todos cursor without losing gate or resolution.
        db.open_db(owner.db)
        tenant.T().todo_gate = "on"
        async def resume():
            with anyio.fail_after(5):
                async with anyio.create_task_group() as tg:
                    tg.start_soon(summaries.summary_worker)
                    await evaluating.wait()
                    release.set()
                    await resolving.wait()
                    finish.set()
                    await anyio.wait_all_tasks_blocked()
                    assert db.kv("summary_cursor:todos") == db.kv("summary_commit_seq")
                    tg.cancel_scope.cancel()
        anyio.run(resume)


def test_gate_start_failure_releases_both_batches(model, monkeypatch):
    owner = tenant.T()
    owner.todo_gate = "shadow"

    class ClosedGroup:
        def start_soon(self, *args, **kwargs):
            raise RuntimeError("group closed")

    async def run():
        owner.summaries[0].send_nowait(db.conversation(CID))
        with pytest.raises(RuntimeError, match="group closed"):
            await summaries.summarize_loop(ClosedGroup())
        assert owner.active_batches == 0
        assert not owner.summary_readers
        assert not owner.summary_committed.receivers
    anyio.run(run)


def test_summary_backoff_parks_after_releasing_batch(model, monkeypatch):
    owner = tenant.T()
    owner.processing_policy = lambda _: True
    exited = anyio.Event()

    async def attempt(c, tags):
        raise ValueError("synthetic model error")

    async def worker():
        try:
            await summaries.summarize_loop()
        finally:
            exited.set()

    monkeypatch.setattr(summaries, "summarize", attempt)

    async def run():
        core.queue_summary(db.conversation(CID))
        with anyio.fail_after(3):
            async with anyio.create_task_group() as tg:
                tg.start_soon(worker)
                while not owner.drain_requested.statistics().tasks_waiting:
                    await anyio.sleep(0.01)
                assert owner.active_batches == 1
                owner.draining = True
                owner.drain_requested.set()
                await anyio.wait_all_tasks_blocked()
                assert owner.active_batches == 0 and not exited.is_set()
                assert db.summary(CID)["status"] == "pending"
                tg.cancel_scope.cancel()
    anyio.run(run)


@pytest.mark.parametrize("via_live", [False, True])
def test_accepted_summary_baseline(model, monkeypatch, via_live):
    """Both closing paths preserve identity and marks and publish one public result."""
    sent = []
    async def final(tl, rows, *args):
        return await model.chat(summary.transcript(rows))
    async def push(c, body):
        sent.append(body.copy())
    monkeypatch.setattr(live, "final", final)
    monkeypatch.setattr(summaries.push_dispatch, "emit_for_summary", push)
    before = db.closed_todos()

    async def scenario():
        c = db.conversation(CID)
        if via_live:
            c["via_live"] = True
            db.put_timeline(CID, {"messages": [{"role": "user", "content": "Meeting"}]})
        core.queue_summary(c, keep=True)
        await model.started(1)
        await model.finish(0)
        body = db.summary(CID)
        assert body["status"] == "done" and (body.get("via") == "live") == via_live
        assert sent == [body] and model.pushes == [{"type": "summary", **body}]
        assert before and db.closed_todos() == before
        assert db.todo_ids(CID, body["todos"]) == list(before)
    run_workers(scenario)


def test_nested_rename_rollback_has_no_wakeup_or_intent(model):
    from alldayrec import people
    before = db.summary(CID)
    with pytest.raises(RuntimeError, match="rollback"):
        with db.tx():
            people.apply_rename(CID, "S1", "Ada")
            assert tenant.T().summaries[1].statistics().current_buffer_used == 0
            raise RuntimeError("rollback")
    assert db.summary(CID) == before
    assert not db.conn().execute("SELECT * FROM summary_versions").fetchall()
    assert not tenant.T().summary_generations
    assert tenant.T().summaries[1].statistics().current_buffer_used == 0


@pytest.mark.parametrize("action", ["redo", "rename", "undo"])
def test_restart_recovers_request_with_old_summary_visible(model, action):
    from alldayrec import people
    if action == "redo":
        anyio.run(routes_api.resummarize, CID)
    else:
        _, _, before = people.apply_rename(CID, "S1", "Ada")
        if action == "undo":
            people.undo_changes(people.keep_undo([before]))
    assert db.summary(CID)["status"] == "done"
    db.open_db(tenant.T().db)  # empty process-local queue, same durable store
    accepted = []
    tenant.T().summary_committed.connect(accepted.append, weak=False)

    async def run():
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tg:
                tg.start_soon(summaries.summary_worker)
                await model.started(1)
                await model.finish(0)
                tg.cancel_scope.cancel()
    anyio.run(run)
    assert len(accepted) == 1 and len(model.pushes) == 1
    assert accepted[0].reason == ("manual" if action == "redo" else action)
    assert model.calls[0]["owner"] == ("Ada" if action == "rename" else "S1")
    assert db.summary(CID)["summary"] == model.calls[0]["text"]


def test_failed_rewrite_is_terminal_without_acceptance(model, monkeypatch):
    async def fail(*args):
        raise ValueError("synthetic")
    async def no_wait(delay):
        pass
    monkeypatch.setattr(summaries, "summarize", fail)
    monkeypatch.setattr(anyio, "sleep", no_wait)
    events = []
    tenant.T().summary_committed.connect(events.append, weak=False)

    async def scenario():
        await routes_api.resummarize(CID)
        await anyio.wait_all_tasks_blocked()
        assert db.summary(CID)["title"] == "Before"
        assert db.conn().execute("SELECT status FROM summary_versions").fetchone()[0] == "failed"
        assert not events and not model.pushes
    run_workers(scenario)


@pytest.mark.parametrize("module", ["split", "curator"])
def test_analysis_paused_before_boundary_change(model, monkeypatch, module):
    from alldayrec import curator, split
    entered = anyio.Event()

    async def decision(*args):
        tenant.T().processing_policy = lambda _: False
        entered.set()
        if module == "split":
            return [{"i": 2, "scene": "call"}]
        return {"action": "extract", "cuts": [START]}, [], "demo"

    def reject(*args, **kwargs):
        pytest.fail("must not write an analysis decision while processing is paused")

    monkeypatch.setattr(split, "ask", decision)
    monkeypatch.setattr(split, "apply", reject)
    monkeypatch.setattr(curator, "analyze", decision)
    monkeypatch.setattr(curator, "apply_decision", reject)

    async def run():
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tg:
                c = db.conversation(CID)
                if module == "split":
                    tg.start_soon(split.check, c, None)
                else:
                    tg.start_soon(curator.curate, c, {"detached_spans": [START]}, None)
                await entered.wait()
                await anyio.wait_all_tasks_blocked()
                tg.cancel_scope.cancel()
    anyio.run(run)
    assert not db.conn().execute("SELECT * FROM summary_versions").fetchall()


def test_delayed_split_wakeup_cannot_requeue_user_request(model):
    c = db.conversation(CID)
    core.queue_summary(c, keep=True)
    core.enqueue_summary(c, prepared_by="split")
    assert tenant.T().summaries[1].statistics().current_buffer_used == 1
    assert db.kv("summary_request_seq") == 1


def test_same_request_across_two_tenant_mounts_calls_model_once(model):
    team = tenant.T()
    core.queue_summary(db.conversation(CID), keep=True)
    second = tenant.Tenant("local", "", team.data, team.recordings, db=team.db)

    async def run():
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tg:
                tg.start_soon(summaries.summarize_loop)
                await model.started(1)
                tenant.call(second, tg.start_soon, summaries.summary_worker)
                await model.started(1)
                await model.finish(0)
                await anyio.sleep(0.3)
                tg.cancel_scope.cancel()
    anyio.run(run)
    assert len(model.calls) == len(model.pushes) == 1


def test_restart_scan_never_reserves_a_second_request_after_peer_commits(model, monkeypatch):
    from alldayrec import summary_versions
    c = db.conversation(CID)
    core.queue_summary(c, keep=True)
    peer = tenant.T()
    team = db.open_db(peer.db)
    original = summaries.all_conversations

    def finish_during_scan():
        snapshot = original()
        def finish():
            with db.tx() as tx:
                summary_versions.finish(tx, c, None, success=True)
        tenant.call(peer, finish)
        return snapshot
    monkeypatch.setattr(summaries, "all_conversations", finish_during_scan)

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(summaries.summary_worker)
            await anyio.wait_all_tasks_blocked()
            assert not model.calls and db.kv("summary_request_seq") == 1
            assert team.summaries[1].statistics().current_buffer_used == 0
            tg.cancel_scope.cancel()
    anyio.run(run)
