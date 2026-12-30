"""Summary subscribers read only committed versions. No real model or tenant data."""
import anyio
import pytest

from alldayrec import db, people_analysis, summary_subscribers as subs, summary_versions, tenant, todo_analysis


def commit(i=1):
    cid = f"c20260101{i:02}0000"
    c = dict(id=cid, start=f"2026-01-01T{i:02}:00:00.000", end=f"2026-01-01T{i:02}:03:00.000",
             participants=["Ada", "S1"], device="mic", sentences=1, speech_s=100)
    with db.tx() as tx:
        db.insert_conversation(tx, c)
        summary_versions.request(tx, cid, "closed")
        db.put_summary(dict(conversation=cid, status="done", title="Meeting", todos=[]), tx)
        summary_versions.finish(tx, c, None, success=True)
    return c


def test_subscribers_progress_independently_and_coalesce_profiles(tmp_path, monkeypatch):
    team = db.open_db(tmp_path / "test.db")
    ready, release = anyio.Event(), anyio.Event()
    seen, people, called = [], [], []
    async def slow(c):
        seen.append(c["id"])
        ready.set()
        await release.wait()
    async def refresh(name, auto):
        people.append((name, auto))
    async def count(c, body, revision):
        called.append(c["id"])
    async def broken(*args):
        raise RuntimeError("observer failed")
    original = subs.consumers
    monkeypatch.setattr(subs, "consumers", lambda: {**original(), "broken": broken, "count": count})
    monkeypatch.setattr(todo_analysis, "resolve_todos", slow)
    monkeypatch.setattr(db, "profile", lambda _: {"name": "Ada"})
    monkeypatch.setattr(people_analysis.person_profiles, "make_profile", refresh)

    async def run():
        with anyio.fail_after(6):
            async with anyio.create_task_group() as tg:
                with subs.bind(tg):
                    a, b = commit(), commit(2)
                    await ready.wait()
                    await anyio.wait_all_tasks_blocked()
                    assert seen == [a["id"]] and called == [a["id"], b["id"]]
                    assert people == [("Ada", True)]
                    release.set()
                    await anyio.wait_all_tasks_blocked()
                    assert seen == called
                    assert db.kv("summary_cursor:todos") == db.kv("summary_cursor:count") == 2
                    tg.cancel_scope.cancel()
    anyio.run(run)
    assert not team.summary_committed.receivers


@pytest.mark.parametrize("during", [False, True])
def test_failed_manual_redo_does_not_lose_subscriber_work(tmp_path, during):
    db.open_db(tmp_path / "test.db")
    key = "summary_cursor:test"
    db.put_kv(key, 0)
    a, b = commit(), commit(2)
    seen = []

    def redo():
        with db.tx() as tx:
            summary_versions.request(tx, a["id"], "manual")
    if not during:
        redo()

    async def handle(c, body, revision):
        if during and c["id"] == a["id"] and not seen:
            redo()
            return
        seen.append(c["id"])
    anyio.run(subs.drain, key, handle)
    assert seen == [b["id"]] and db.kv(key) == 2
    with db.tx() as tx:
        summary_versions.finish(tx, a, None, success=False)
    anyio.run(subs.drain, key, handle)
    anyio.run(subs.drain, key, handle)
    assert seen == [b["id"], a["id"]] and not db.kv(key + ":redo")


def test_cancelled_reader_resumes_only_its_own_work(tmp_path, monkeypatch):
    path = tmp_path / "test.db"
    db.open_db(path)
    seen, resumed = [], []
    async def done(c, *args):
        seen.append(c["id"])
    async def wait(c, *args):
        await anyio.sleep_forever()
    async def resume(c, *args):
        resumed.append(c["id"])

    async def run(first):
        monkeypatch.setattr(subs, "consumers", lambda: {"done": done, "wait": wait if first else resume})
        async with anyio.create_task_group() as tg:
            with subs.bind(tg):
                if first:
                    commit()
                await anyio.wait_all_tasks_blocked()
                tg.cancel_scope.cancel()
    anyio.run(run, True)
    db.open_db(path)
    anyio.run(run, False)
    assert seen == resumed == ["c20260101010000"]


def test_slow_shadow_gate_does_not_delay_other_evidence(tmp_path, monkeypatch):
    team = db.open_db(tmp_path / "test.db")
    team.todo_gate = "shadow"
    entered, release, seen = anyio.Event(), anyio.Event(), []
    async def gate(c, **kwargs):
        entered.set()
        await release.wait()
        return []
    async def resolve(c):
        seen.append(c["id"])
    monkeypatch.setattr(todo_analysis.todo_gate, "has_ungated", lambda *a: True)
    monkeypatch.setattr(todo_analysis.todo_gate, "evaluate", gate)
    monkeypatch.setattr(todo_analysis, "resolve_todos", resolve)

    async def run():
        with anyio.fail_after(4):
            async with anyio.create_task_group() as tg:
                with subs.bind(tg):
                    a = commit()
                    await entered.wait()
                    b = commit(2)
                    await anyio.wait_all_tasks_blocked()
                    assert seen == [a["id"], b["id"]]
                    release.set()
                    await anyio.wait_all_tasks_blocked()
                    assert db.kv("summary_cursor:todo_shadow") == 2
                    tg.cancel_scope.cancel()
    anyio.run(run)
