"""Integration coverage for the opt-in conversation → evidence → recall path."""
import copy

import anyio
import pytest
from fastapi.testclient import TestClient

from alldayrec import model_client
from alldayrec import conversations, core, db, late_merge, memory, memory_search, server, summary, tenant
from test_late_audio import row as late_row, span
from test_memory import at, A, B


@pytest.fixture
def store(tmp_path):
    t = db.open_db(tmp_path / "live.db")
    t.memory_capture = True
    return t


def record(cid=A, offset=0):
    lines = [
        ("我", "星桥项目在北区工作室进行"),
        ("我", "我一直喜欢上午开会"),
        ("S1", "我周五把图纸发给你"),
        ("我", "样机先用蓝色，因为库存充足，也考虑过灰色"),
        ("我", "演示约在2026-01-09"),
        ("S1", "听说测试室搬到楼上了"),
    ]
    rows = [dict(start=at(offset+n), end=at(offset+n+1), text=text, speaker=who, source="desk", state="final")
            for n, (who, text) in enumerate(lines)]
    db.identify_finals("desk", rows)
    group, = conversations.split(rows, capture=True)
    conv = {**group, "id": cid, "sentences": len(rows), "device": "desk"}
    with db.tx() as c:
        db.insert_sentences(c, rows)
        db.insert_conversation(c, conv)
    return conv, rows


def output(rows):
    def quote(n):
        return dict(at=rows[n]["start"][11:19], quote=rows[n]["text"])
    return dict(title="设计讨论",
                todos=[dict(owner="S1", to="我", text="周五交图纸", **quote(2))],
                decisions=[dict(text="选蓝色", reason="库存充足", alternatives=["灰色"],
                                reason_source=quote(3), alternative_sources=[quote(3)], **quote(3))],
                memories=[
                    dict(kind="project", text="星桥", basis="explicit", subject="我", object="北区工作室", sources=[quote(0)]),
                    dict(kind="event", text="样机演示", effective_at="2026-01-09", basis="explicit", sources=[quote(4)]),
                    dict(kind="preference", text="喜欢上午开会", subject="我", basis="explicit", sources=[quote(1)]),
                    dict(kind="fact", text="工作室在北区", basis="explicit", sources=[quote(0)]),
                    dict(kind="fact", text="测试室搬迁", basis="reported", sources=[quote(5)]),
                    dict(kind="fact", text="图纸可能与星桥有关", basis="inferred", rationale="同场提到项目和图纸",
                         sources=[quote(0), quote(2)]),
                ])


def interpreted(cid=A, offset=0):
    c, rows = record(cid, offset)
    return summary.result(c, rows, output(rows), {"model": "fixture"})


def test_all_six_from_short_speech_lifecycle_and_query(store, monkeypatch):
    conv, rows = record()
    assert not conversations.split(rows)  # normal threshold stays intact
    assert conv["speech_s"] == 6

    async def complete(*a, **kw):
        return output(rows), {"model": "fixture"}

    monkeypatch.setattr(model_client, "complete", complete)
    item = anyio.run(summary.summarize, conv, rows)
    db.put_summary(item)
    assert not ({"memories", "memories_partial"} & db.summary(A).keys())
    assert db.summary(A)["important_short"] is True
    all_items = memory.lookup(conversation=A)
    assert len(all_items) == 8
    assert all(x["sources"] and all(s["sentence_id"] for s in x["sources"]) for x in all_items)
    assert {x["details"]["basis"] for x in memory.lookup(kind="plain_fact")} == {"explicit", "reported", "inferred"}
    assert memory.lookup(kind="preference")[0]["details"]["subject"] == "我"
    assert memory.lookup(kind="event")[0]["effective_at"] == "2026-01-09"
    assert len(memory.lookup(kind="fact")) == 5
    todo, = memory.lookup(kind="todo")
    assert todo["details"]["owner"] == "S1" and todo["details"]["to"] == "我"
    decision, = memory.lookup(kind="decision")
    assert decision["details"]["reason"] == "库存充足" and decision["details"]["alternatives"] == ["灰色"]
    assert decision["details"]["primary_source"]["sentence_id"] == rows[3]["id"]
    event, = memory_search.search("演示", kind="event")
    assert event["text"] == "样机演示" and event["category"] == "event" and event["sources"]
    assert "id" not in event and "history" not in event
    db.mark_todos([todo["todo_id"]], "done")
    db.put_summary(item)
    assert memory.lookup(kind="todo")[0]["state"] == "done"
    assert all(x["revision"] == 1 for x in memory.lookup(conversation=A) if x["kind"] != "todo")


def test_project_groups_only_verified_speaker_and_object_and_survives_removal(store):
    first, second = interpreted(), interpreted(B, 120)
    db.put_summary(first)
    db.put_summary(second)
    project, = memory.lookup(kind="project")
    assert project["details"]["link_basis"] == "scoped"
    assert set(project["members"]) == {A, B}
    assert len(project["sources"]) == 2
    assert len(memory.lookup(project=project["id"])) == 15
    db.put_summary(dict(first, memories=[]))
    assert memory.lookup(kind="project")[0]["members"] == [B]
    db.put_summary(second)
    assert memory.lookup(kind="project")[0]["revision"] == 3
    db.put_summary(dict(second, status="pending"))
    assert memory.lookup(kind="project")[0]["members"] == [B]
    db.put_summary(dict(second, memories=[], memories_partial=True))
    assert memory.lookup(kind="project")[0]["members"] == [B]
    db.put_summary(dict(second, memories=[]))
    assert not memory.lookup(kind="project")
    db.put_summary(first)
    assert memory.lookup(kind="project")[0]["id"] == project["id"]


def test_missing_extraction_and_rephrasing_cannot_undo_corrections(store):
    s = interpreted()
    db.put_summary(s)
    ev, = memory.lookup(kind="event")
    memory.edit(dict(id=ev["id"], revision=1, text="改为远程演示"))
    revised = copy.deepcopy(s)
    next(x for x in revised["memories"] if x["kind"] == "event")["text"] = "安排演示"
    db.put_summary(revised)
    got, = memory.lookup(kind="event")
    assert got["manual"] and got["active"] and got["text"] == "改为远程演示"
    assert got["id"] == ev["id"]
    db.put_summary(db.summary(A))
    assert len(memory.lookup(kind="plain_fact")) == 3
    db.put_summary(dict(s, memories=[]))
    kept, = memory.lookup(kind="event")
    assert kept["manual"] and not kept["active"]
    assert not memory.lookup(kind="plain_fact")


def test_opt_in_is_tenant_local_and_filters_pull_no_other_store(store, tmp_path, monkeypatch):
    item = interpreted()
    db.put_summary(item)
    store.id, store.token = "trial", "trial"
    other = tenant.Tenant("off", "off", tmp_path/"other", tmp_path/"other")
    other.data.mkdir()
    tenant.call(other, db.init)
    tenant.call(other, record)
    tenant.call(other, db.put_summary, item)
    monkeypatch.setattr(core, "TENANTS", [store, other])
    api = TestClient(server.app)
    for account, enabled in (("trial", True), ("off", False)):
        headers = {"Authorization": "Bearer " + account}
        status = api.get("/api/status", headers=headers)
        assert status.status_code == 200 and status.json().get("memory_capture", False) is enabled
        for kind in ("plain_fact", "event", "preference", "project"):
            response = api.get("/api/memory", params={"kind": kind}, headers=headers)
            assert response.status_code == 200 and bool(response.json()["items"]) is enabled
    assert api.get("/api/memory?kind=event").status_code == 401


def test_unknown_speaker_survives_ordinary_and_late_capture(store):
    rows = [late_row(0, 4, "S?", "展览改到周一")]
    group, = conversations.split(rows, capture=True)
    assert group["speech_s"] == 4 and group["participants"] == []
    assert not conversations.split(rows)
    assert conversations.split([dict(rows[0], music=1)], capture=True)
    assert not conversations.split([dict(rows[0], text="[音乐]", music=1)], capture=True)
    created, _ = late_merge.attach(span(0, 10), rows, {}, {})
    assert len(created) == 1 and created[0]["end"] == rows[0]["end"]


def test_failure_rolls_back_every_kind(store):
    s = interpreted()
    with pytest.raises(RuntimeError), db.tx() as c:
        db.put_summary(s, c)
        raise RuntimeError()
    assert not memory.lookup(conversation=A)
    assert not db.summary(A)


def test_relabel_does_not_expose_old_preference_while_summary_waits(store):
    db.put_summary(interpreted())
    item, = memory.lookup(kind="preference")
    assert memory_search.search("上午", kind="preference")
    with db.tx() as c:
        c.execute("UPDATE sentences SET speaker='S1' WHERE id=?", (item["sources"][0]["sentence_id"],))
    assert not memory.lookup(kind="preference")
    assert not memory_search.search("上午", kind="preference")
    assert not memory.lookup(id=item["id"])[0]["active"]


def test_corrected_decision_keeps_its_primary_quote_when_reason_changes(store):
    conv, rows = record()
    main = dict(text="第一版用木壳", at=rows[0]["start"], sentence_id=rows[0]["id"], quote="星桥项目")
    other = dict(at=rows[1]["start"], sentence_id=rows[1]["id"], quote="我一直喜欢上午开会")
    s = dict(conversation=A, title="星桥", status="done", prompt_version=1,
             decisions=[dict(main, reason=other["quote"], reason_source=other)])
    db.put_summary(s)
    decision, = memory.lookup(kind="decision")
    memory.edit(dict(id=decision["id"], revision=1, text="未决定"))
    db.put_summary(dict(s, decisions=[dict(main, text="选木壳")]))
    kept, = memory.lookup(kind="decision")
    assert kept["text"] == "未决定" and kept["active"] and kept["manual"]
    # Another clause from the same utterance is independent.
    db.put_summary(dict(s, decisions=[dict(main, text="北区", quote="北区工作室")]))
    assert {x["text"] for x in memory.lookup(kind="decision")} == {"未决定", "北区"}


def test_inference_needs_two_standing_sources_after_split_or_cleanup(store):
    db.put_summary(interpreted())
    inferred, = [x for x in memory.lookup(kind="plain_fact") if x["details"]["basis"] == "inferred"]
    with db.tx() as c:
        c.execute("UPDATE memory_sources SET conversation=? WHERE item_id=? AND at=?", (B, inferred["id"], at(2)))
        assert not memory.lookup(id=inferred["id"])[0]["active"]
        memory.purge_sources(c, [B])
    assert not memory.lookup(id=inferred["id"])[0]["active"]
    assert not memory_search.search("可能与星桥")


def test_late_valid_speech_can_bridge_but_noise_cannot(store):
    from test_late_audio import iso, D
    left = dict(id=A, device=D, start=iso(0), end=iso(10))
    right = dict(id=B, device=D, start=iso(480), end=iso(490))
    speech = [late_row(240, 244, "S?", "我们继续")]
    assert len(late_merge.components(speech, [left, right])) == 1
    assert len(late_merge.components([dict(speech[0], text="[音乐]")], [left, right])) == 2


def test_repeated_enrichment_of_legacy_decision_never_forks_the_correction(store):
    _, rows = record()
    main = dict(text="第一版选木壳", at=rows[3]["start"], quote="样机先用蓝色")
    s = dict(conversation=A, title="初版", status="done", prompt_version=1, decisions=[main])
    db.put_summary(s)
    original, = memory.lookup(kind="decision")
    memory.edit(dict(id=original["id"], revision=1, text="只确定了颜色"))
    reason = dict(at=rows[0]["start"], sentence_id=rows[0]["id"], quote="星桥项目")
    enriched = dict(main, text="第一版选择蓝色", reason="星桥项目", reason_source=reason)
    for _ in range(2):
        db.put_summary(dict(s, decisions=[enriched]))
        item, = memory.lookup(kind="decision")
        assert item["id"] == original["id"] and item["text"] == "只确定了颜色" and item["manual"]
