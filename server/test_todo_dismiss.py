"""Dismissal is a reversible display decision, independent of the evidence of fulfilment."""
import sqlite3
import threading
from concurrent.futures import ThreadPoolExecutor

import anyio
import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient

from alldayrec import core, db, episodes, mcp_links, memory, routes_api, server, tenant
from test_todos import C1, C2, mine, store


DAY = "2026-10-20"
AT = "2026-10-01T10:00:01.000"


def prepare(folder):
    store(folder, [mine("send final", DAY, at=AT, quote="send final"),
                   mine("meet", DAY), mine("unsupported", DAY, unsupported=True)], [mine("another mention", DAY)])
    return db.todo_ids(C1, db.summary(C1)["todos"])[:2] + db.todo_ids(C2, db.summary(C2)["todos"])


def act(ids, mark="dismiss", **extra):
    return anyio.run(routes_api.todo_marks, dict(ids=ids, mark=mark, **extra))


def all_hidden():
    return anyio.run(routes_api.todos_auto, 14, True)


def test_bulk_is_reversible_across_reload_and_summary_rewrite(tmp_path):
    ids = prepare(tmp_path)
    assert {t["id"] for t in db.due_todos(DAY)} == set(ids)
    assert act(ids) == {"ids": ids, "mark": "dismiss"}
    assert not db.conn().execute("SELECT 1 FROM todo_marks").fetchone()
    assert not db.due_todos(DAY) and not db.fulfillment_todos()
    assert {t["id"] for t in all_hidden()} == set(ids)
    assert all(t["mark"] == "dismiss" and t["owner"] == "我" for t in all_hidden())
    assert not anyio.run(routes_api.todos_auto)
    detail = anyio.run(routes_api.conversation, C1)
    assert [t["mark"] for t in detail["summary"]["todos"]] == ["dismiss", "dismiss", None]
    with db.tx() as c:
        old = db.summary(C1)
        preserved = db.preserve_todos(C1, old["todos"], [mine("pay bill", DAY, at=AT)], c)
        db.put_summary(dict(old, todos=preserved), c)
    db.close_thread()
    db.open_db(tmp_path / "t.db")
    assert [t["text"] for t in db.due_todos(DAY)] == ["pay bill"]
    assert db.closed_todos() == dict.fromkeys(ids, "dismiss")
    assert memory.lookup(id=ids[0])[0]["outcome"] == "unknown"
    act(ids, None, if_mark="dismiss")
    assert db.closed_todos() == {} and not all_hidden()
    assert len(db.due_todos(DAY)) == 4
    record, = memory.lookup(id=ids[0])
    assert [e["mark"] for e in record["history"] if "mark" in e] == ["dismiss", None]
    assert record["outcome"] == "unknown"


@pytest.mark.parametrize("result", ["done", "wrong"])
def test_late_dismiss_or_undo_cannot_clear_new_result(tmp_path, result):
    a, b, _ = prepare(tmp_path)
    act([a, b])
    anyio.run(routes_api.todo_mark, b, {"mark": result})
    for mark, guard in ((None, "dismiss"), ("dismiss", None)):
        with pytest.raises(HTTPException) as e:
            act([a, b], mark, if_mark=guard)
        assert e.value.status_code == 409
        assert db.closed_todos() == {a: "dismiss", b: result}
    with pytest.raises(HTTPException) as e:
        anyio.run(routes_api.todo_mark, b, {"mark": "dismiss"})
    assert e.value.status_code == 409
    assert db.fulfillment_todos() == {b: result}
    assert memory.lookup(id=b)[0]["outcome"] == ("user_marked_done" if result == "done" else "unknown")
    anyio.run(routes_api.todo_unmark, b)
    assert b not in db.closed_todos()


@pytest.mark.parametrize("kind", ["done", "dropped"])
def test_later_evidence_retains_user_action_and_survives_dismissal_undo(tmp_path, kind):
    a, _, other = prepare(tmp_path)
    db.merge_same([a, other])
    act([a])
    assert {a, other} == set(db.closed_todos())
    assert len(all_hidden()) == 1 and len(all_hidden()[0]["sources"]) == 2
    assert not db.fulfillment_todos()
    assert db.add_auto([dict(todo=other, kind=kind, src=C2, sentence="fixture", quote="later", at_said=AT)])
    assert db.fulfillment_todos() == {a: "auto_" + kind, other: "auto_" + kind}
    row, = memory.lookup(id=a)
    assert row["mark"] == "dismiss" and row["outcome"] == "auto_" + kind
    act([other], None, if_mark="dismiss")
    assert db.closed_todos() == {} and a in db.shut_todos()
    assert db.undo_auto(other) == 1
    assert a not in db.shut_todos()
    db.mark_todos([a], "wrong")
    assert not db.add_auto([dict(todo=other, kind=kind, src=C2, sentence="another")])
    with pytest.raises(db.MarkConflict):
        db.mark_todos([other], "dismiss")


def test_age_is_not_an_outcome_and_cannot_erase_real_evidence(tmp_path):
    a, _, _ = prepare(tmp_path)
    db.add_auto([dict(todo=a, kind="stale", at=AT)])
    assert a not in db.fulfillment_todos() and db.shut_todos()[a] == "auto_stale"
    assert memory.lookup(id=a)[0]["outcome"] == "unknown"
    assert all(t["id"] != a for t in db.due_todos(DAY))
    assert db.add_auto([dict(todo=a, kind="done", at="2026-10-03", src=C2, sentence="later", at_said=AT)])
    assert db.shut_todos()[a] == "auto_done"
    # A delayed expiry pass for another action may finish after resolution.
    b = db.due_todos(DAY)[0]["id"]
    db.add_auto([dict(todo=b, kind="done", at=AT, src=C2, sentence="finished", at_said=AT)])
    db.add_auto([dict(todo=b, kind="stale", at="2026-10-06")])
    assert db.shut_todos()[b] == "auto_done"


def test_episode_dismissal_round_trip_and_unmerge(tmp_path):
    first, _, second = prepare(tmp_path)
    tenant.T().episodes = True
    eid = "e20261001100000"
    rows = [mine("send final", DAY, source_todo_ids=[first, second]),
            mine("unchecked", DAY, unsupported=True)]
    ep = dict(id=eid, device="desk", start=AT, end="2026-10-01T11:30:00.000",
              summary=dict(status="done", todos=rows))
    db.put_episode(ep, [C1, C2])
    tid = db.todo_ids(eid, rows)[0]
    assert [t["id"] for t in db.due_todos(DAY)] == [tid]
    act([first])
    assert tid not in db.closed_todos()
    act([second])
    assert db.closed_todos()[tid] == "dismiss"
    assert episodes.episode_detail(eid)["summary"]["todos"][0]["mark"] == "dismiss"
    assert [(x["episode_id"], x["mark"]) for x in all_hidden()] == [(eid, "dismiss")]
    act([tid], None, if_mark="dismiss")
    assert not db.closed_todos()
    act([tid])
    episodes.unmerge_episode(eid)
    with pytest.raises(HTTPException) as late:
        act([tid], None, if_mark="dismiss")
    assert late.value.status_code == 409
    assert {t["id"] for t in all_hidden()} == {first, second}
    assert not db.fulfillment_todos()
    assert {first, second} <= db.shut_todos().keys()


def test_http_auth_and_preexisting_marks(tmp_path, monkeypatch):
    a, b, _ = prepare(tmp_path)
    db.mark_todos([a], "done")
    active = tenant.T()
    active.token = "test"
    monkeypatch.setattr(core, "TENANTS", [active])
    cli = TestClient(server.app)
    link = mcp_links.create("read")
    api = "/api/todos/marks"
    body = {"mark": "dismiss", "ids": [b]}
    assert cli.post(api, json=body).status_code == 401
    denied = {"Authorization": "Bearer " + link["path"].split("/")[-1]}
    assert cli.post(api, headers=denied, json=body).status_code == 401
    headers = {"Authorization": "Bearer test"}
    assert cli.post(api, headers=headers, json=body).status_code == 200
    assert len(cli.get("/api/todos/auto?dismissed=true", headers=headers).json()) == 1
    assert cli.post(api, headers=headers, json={**body, "mark": None, "if_mark": "wrong"}).status_code == 409
    assert db.closed_todos() == {a: "done", b: "dismiss"}
    assert cli.delete(f"/api/todos/{b}/mark?if_mark=dismiss", headers=headers).status_code == 200
    assert db.closed_todos() == {a: "done"}


def test_read_only_legacy_store_and_in_place_upgrade_preserve_old_marks(tmp_path, monkeypatch):
    # This is the pre-dismissal schema. Its CHECK cannot store a visibility flag.
    path = tmp_path / "old.sqlite"
    old = sqlite3.connect(path)
    old.execute("CREATE TABLE todo_marks (id TEXT PRIMARY KEY, conv TEXT NOT NULL,"
                "mark TEXT NOT NULL CHECK(mark IN ('done','wrong')), at TEXT NOT NULL)")
    tid = C1 + ":legacy"
    old.execute("INSERT INTO todo_marks VALUES (?,?,?,?)", (tid, C1, "done", AT))
    old.commit()
    old.close()
    with monkeypatch.context() as mp:
        readonly = db.read_only(path)
        mp.setattr(db, "conn", lambda: readonly)
        assert db.closed_todos() == {tid: "done"}
        readonly.close()
    db.open_db(path)
    db.init()
    assert db.closed_todos() == {tid: "done"}
    assert db.todo_outcome("done") == "user_marked_done"
    assert db.dismissed_todos() == []
    assert db.conn().execute("PRAGMA integrity_check").fetchone()[0] == "ok"


def test_pending_undo_after_a_second_client_marks_done(tmp_path):
    first, second, _ = prepare(tmp_path)
    act([first, second])
    current = tenant.T()
    waiting = threading.Event()

    def undo():
        # Different SQLite connection, same tenant. It starts during the other writer's transaction.
        waiting.set()
        try:
            db.mark_todos([first, second], None, if_mark="dismiss")
        finally:
            db.close_thread()

    with ThreadPoolExecutor(max_workers=1) as pool:
        with db.tx():
            pending = pool.submit(tenant.call, current, undo)
            assert waiting.wait(5)
            db.mark_todos([first], "done")
        with pytest.raises(db.MarkConflict):
            pending.result(timeout=5)
    assert db.closed_todos() == {first: "done", second: "dismiss"}


def test_recap_does_not_resurface_dismissed_or_unsupported_actions(tmp_path):
    first, second, _ = prepare(tmp_path)
    ids = db.todo_ids(C1, db.summary(C1)["todos"])
    db.put_kv("recap:2026-10-01", dict(date="2026-10-01", highlights=[], todos=[
        dict(id=i, conv=C1, text=item["text"]) for i, item in zip(ids, db.summary(C1)["todos"])]))
    act([first])
    r = anyio.run(routes_api.recap_get, "2026-10-01")
    assert [it["id"] for it in r["todos"]] == [second]


@pytest.mark.parametrize("hide", ["dismiss", "done", "fold"])
def test_cached_recap_checks_id_before_ambiguous_legacy_text(tmp_path, hide):
    store(tmp_path, [mine("same name", DAY), mine("same name", DAY)])
    first, _ = db.todo_ids(C1, db.summary(C1)["todos"])
    db.put_kv("recap:2026-10-01", dict(date="2026-10-01", highlights=[], todos=[
        dict(id=first, conv=C1, text="same name")]))
    if hide == "fold":
        tenant.T().todo_gate = "on"
        db.put_todo_gates([dict(todo=first, conv=C1, decision="fold")])
    else:
        act([first], hide)
    assert not anyio.run(routes_api.recap_get, "2026-10-01")["todos"]


def test_current_text_replaces_display_only_while_keeping_original_quote(tmp_path):
    first, _, second = prepare(tmp_path)
    original, = memory.lookup(id=first)
    metadata = memory.edit(dict(id=original["id"], revision=original["revision"], sources=[dict(conversation=C2)]))
    assert not db.revised_todos()
    # In-flight and previously recorded evidence describes the old text.
    db.add_auto([dict(todo=first, kind="done", src=C2, sentence="before", at_said=AT)])
    assert db.fulfillment_todos()[first] == "auto_done"
    memory.edit(dict(id=first, revision=metadata["revision"], text="approve invoice"))
    assert db.revised_todos() == {first: "approve invoice"}
    assert db.todo_by_text(C1, "send final") is None
    assert db.todo_by_text(C1, "approve invoice")[0] == first
    assert not db.add_auto([dict(todo=first, kind="done", src=C2, sentence="after", at_said=AT)])
    db.merge_same([first, second])
    assert not db.same_todos()
    assert not db.fulfillment_todos() and not db.auto_todos("")
    assert db.summary(C1)["todos"][0]["text"] == "send final"
    db.put_kv("recap:2026-10-01", dict(date="2026-10-01", highlights=[], todos=[
        dict(id=first, conv=C1, text="send final", short="send")]))
    recap, = anyio.run(routes_api.recap_get, "2026-10-01")["todos"]
    assert recap["short"] == "approve invoice"
    detail = anyio.run(routes_api.conversation, C1)["summary"]["todos"][0]
    due, = [t for t in db.due_todos(DAY) if t["id"] == first]
    act([first])
    dismissed, = all_hidden()
    for row in (due, detail, recap, dismissed):
        assert row["text"] == "approve invoice" and row["revised"] is True
        assert row["at"] == AT and row["id"] == first and row["quote"] == "send final"


def test_changed_text_must_still_be_unambiguous_for_text_only_requests(tmp_path):
    a, b, _ = prepare(tmp_path)
    memory.edit(dict(id=b, revision=memory.lookup(id=b)[0]["revision"], text="send final"))
    assert db.todo_by_text(C1, "send final") is None
    assert a not in db.closed_todos() and b not in db.closed_todos()
