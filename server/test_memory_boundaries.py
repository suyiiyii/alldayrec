"""Synthetic conversation summaries exercise the normal opt-in write and read paths."""
import pytest

from alldayrec import db, memory, memory_search, summary
from test_memory import at


@pytest.fixture
def store(tmp_path):
    t = db.open_db(tmp_path / "test.db")
    t.memory_capture = True
    return t


def capture(cid, day, text, *, kind="decision", obj="星桥发布", change=None, speaker="我", subject="我",
            device="desk", quote=None, description=None, extra=None):
    offset = day * 86400
    rows = [dict(start=at(offset+n*4), end=at(offset+n*4+4), state="final", text=line,
                 speaker=speaker, source=device) for n, line in enumerate([text, extra]) if line]
    db.identify_finals(device, rows)
    conv = dict(id=cid, start=rows[0]["start"], end=rows[-1]["end"], sentences=len(rows),
                device=device, participants=[speaker], speech_s=len(rows)*4)
    with db.tx() as c:
        db.insert_sentences(c, rows)
        db.insert_conversation(c, conv)
    refs = [dict(at=r["start"][11:19], quote=quote or r["text"]) for r in rows]
    item = dict(text=description or text, subject=subject, object=obj, change=change)
    reply = {"title": "排期"}
    if kind == "decision":
        reply["decisions"] = [{**item, **refs[0]}]
    else:
        claim = dict(item, kind=kind, basis="explicit", sources=refs)
        if extra:
            claim.update(basis="inferred", rationale="同场的两次选择")
        reply["memories"] = [claim]
    result = summary.result(conv, rows, reply, {"model": "fixture"})
    db.put_summary(result)
    return result


@pytest.mark.parametrize("category", ["event", "decision"])
def test_late_original_and_change_ignore_proposals_and_verify_source(store, category):
    capture("thu", 3, "星桥发布先暂停，等验收后再定", change="paused", kind=category)
    capture("mon", 0, "星桥发布确定周五", kind=category)
    capture("wed", 2, "要不星桥发布改到周二？", quote="星桥发布改到周二", change="rescheduled", kind=category)
    thu, mon = memory.lookup(kind=category)
    assert thu["supersedes"] == mon["id"] and mon["superseded_by"] == [thu["id"]]
    assert thu["sources"][0]["quote"] == "星桥发布先暂停，等验收后再定"
    capture("tue", 1, "星桥发布改到周一", change="rescheduled", kind=category)
    thu, tue, mon = memory.lookup(kind=category)
    assert thu["supersedes"] == tue["id"] and tue["supersedes"] == mon["id"]
    now, then, old = memory_search.search("周五", kind=category)
    assert now["change"] == "paused" and then["change"] == "rescheduled"
    assert then["superseded"] and old["superseded"] and not now.get("superseded")
    assert memory_search.search("周五", kind=category, limit=1) == [now]
    historical, = memory_search.search("周五", kind=category, conversation="mon")
    assert historical["superseded"] and "暂停" not in str(historical)
    if category == "decision":
        hit, = memory.decision_context(["mon"])["mon"]
        assert hit["successors"] == [dict(text=thu["text"], manual=False, sources=[
            dict(conversation="thu", at=at(3*86400))])]
        store.memory_capture = False
        assert memory.decision_context(["mon"]) == {}
        store.memory_capture = True
    db.conn().execute("UPDATE sentences SET speaker='S1' WHERE start=?", (at(3*86400),))
    assert memory_search.search("周五", kind=category, limit=1)[0]["change"] == "rescheduled"
    assert not memory_search.search("先暂停")
    assert not memory.lookup(conversation="thu")
    assert not memory.lookup(id=thu["id"])[0]["active"]
    memory.edit(dict(id=thu["id"], revision=thu["revision"], sources=[dict(conversation="thu")]))
    assert not memory_search.search("先暂停")


@pytest.mark.parametrize("line,subject,speaker", [
    ("星桥发布先暂停", "我", "S2"), ("星桥发布先暂停", "乔", "乔"),
    ("星桥发布没有暂停", "我", "我"), ("星桥发布照常，其他活动暂停", "我", "我"),
    ("另一个活动暂停", "我", "我"), ("如果星桥发布暂停", "我", "我"),
])
def test_no_unverified_replacement(store, line, subject, speaker):
    capture("old", 0, "星桥发布确定周五")
    capture("new", 1, line, change="paused", subject=subject, speaker=speaker)
    assert not memory.lookup(conversation="old")[0]["superseded_by"]
    assert not memory.decision_context(["old"])


def test_project_name_needs_same_actor_and_specific_evidence(store):
    for day, (who, site, obj) in enumerate([("我", "西区", "西区"), ("我", "东区", "东区"), ("乔", "东区", "东区"),
                                            ("我", "西区", "伪造"), ("我", "西区", "西区")]):
        capture(str(day), day, "星桥项目在" + site, description="星桥", kind="project", speaker=who, subject=who, obj=obj)
    projects = memory.lookup(kind="project")
    assert sorted(p["members"] for p in projects) == [["0", "4"], ["1"], ["2"], ["3"]]
    assert projects[0]["details"]["link_basis"] == "scoped"
    assert projects[1]["details"]["link_basis"] == "mention"
    db.conn().execute("UPDATE sentences SET speaker='S2' WHERE start=?", (at(4*86400),))
    assert not memory.lookup(project=projects[0]["id"])


@pytest.mark.parametrize("obj", ["今天", "明天下午", "2026-01-02", "项目", "工作室", "next Monday"])
def test_generic_object_cannot_qualify_a_project(store, obj):
    for day in range(2):
        capture(str(day), day, "星桥项目在" + obj, kind="project", obj=obj, description="星桥")
    projects = memory.lookup(kind="project")
    assert len(projects) == 2 and all(p["details"]["link_basis"] == "mention" for p in projects)


def test_cannot_crop_qualifiers_from_the_object_or_the_quote(store):
    capture("north", 0, "北区星桥发布确定周五", quote="星桥发布确定周五")
    capture("south", 1, "南区星桥发布先暂停", quote="星桥发布先暂停", change="paused")
    assert not memory.decision_context(["north"])
    assert not memory.lookup(conversation="north")[0]["superseded_by"]


def test_inference_needs_independent_days_and_countercheck(store):
    def infer(cid, day, device="desk", text="当天选择红茶"):
        capture(cid, day, "我要红茶", kind="preference", obj="红茶", device=device,
                description=text, extra="再来一杯红茶")
    infer("desk", 0)
    infer("pocket", 0, "pocket")
    assert {i["scope"] for i in memory_search.search("红茶")} == {"single_session"}
    infer("later", 1)
    assert {i["scope"] for i in memory_search.search("红茶")} == {"multiple_sessions"}
    assert memory_search.search("红茶", conversation="desk")[0]["scope"] == "single_session"
    capture("other", 3, "我不喜欢红茶", kind="preference", obj="红茶")
    hits = memory_search.search("选择")
    assert hits[0]["text"] == "我不喜欢红茶" and hits[0]["basis"] == "explicit"
    assert all(i["scope"] == "single_session" and i["caution"] for i in hits[1:])


def test_source_only_edit_does_not_rewrite_a_decision(store):
    capture("one", 0, "星桥发布确定周五")
    first, = memory.lookup(kind="decision")
    added = memory.edit(dict(id=first["id"], revision=1, sources=[dict(conversation="one")]))
    assert added["manual"] and not added["revised"]
    assert not memory.decision_context(["one"])
    updated = memory.edit(dict(id=first["id"], revision=2, text="请等待"))
    assert updated["revised"] and memory_search.search("请等待")[0]["revised"]
    capture("later", 1, "星桥发布先暂停", change="paused")
    assert not memory.lookup(id=first["id"])[0]["superseded_by"]


@pytest.mark.parametrize("category", ["event", "fact"])
def test_hard_cleanup_owns_capture_even_after_manual_reference(store, category):
    capture("first", 0, "星桥发布确定周五", kind=category, subject="我" if category == "event" else None)
    capture("second", 1, "周末安排", obj=None)
    original, = memory.lookup(kind=category)
    if category == "event":
        assert "周五" in original["details"]["primary_source"]["quote"]
    memory.edit(dict(id=original["id"], revision=1, sources=[dict(conversation="second")]))
    assert memory_search.search("周五", kind=category)
    db.delete_conversation("first")
    assert not memory.lookup(id=original["id"])
    assert not memory_search.search("周五", kind=category)
    assert not db.conn().execute("SELECT 1 FROM memory_revisions WHERE item_id=?", (original["id"],)).fetchone()
    assert memory.lookup(conversation="second")[0]["text"] == "周末安排"


def test_hard_cleanup_scrubs_shared_history_without_losing_other_project_sources(store):
    for day, cid in enumerate(("first", "second")):
        capture(cid, day, "星桥项目在西区", description="星桥", kind="project", obj="西区")
    project, = memory.lookup(kind="project")
    first, second = project["sources"]
    manual = memory.edit(dict(kind="project", text="手动补充", members=["first", "second"], sources=[first, second]))
    db.delete_conversation("first")
    for item in (project, manual):
        kept, = memory.lookup(id=item["id"])
        assert kept["members"] == ["second"] and kept["sources"] == [second]
        assert "first" not in str(kept["history"]) and first["sentence_id"] not in str(kept["history"])
        assert second["sentence_id"] in str(kept["history"])


@pytest.mark.parametrize("offset", [0, 1])
def test_pause_supersedes_both_recordings_of_the_same_decision(store, offset):
    from test_simultaneous import add_capture
    words = ["星桥发布确定周五上线", "发送当天全部负责人通知", "不要遗漏设计稿审核", "上架后请观察数据统计"]
    ids = []
    for device, delay in (("mic1", 0), ("mic2", offset)):
        cid = add_capture(device, delay, words)
        ids.append(cid)
        db.conn().execute("UPDATE sentences SET speaker='我' WHERE source=?", (device,))
        conv = db.conversation(cid)
        rows = db.conversation_sentences(conv)
        decision = dict(text="星桥发布周五", subject="我", object="星桥发布",
                        at=rows[0]["start"][11:19], quote=words[0])
        db.put_summary(summary.result(conv, rows, dict(title="发布", decisions=[decision]), {}))
    capture("thu", 40, "星桥发布先暂停，等验收后再定", change="paused")
    updated = memory.decision_context(ids)
    assert set(updated) == set(ids)
    assert all(updated[cid][0]["successors"][0]["sources"][0]["conversation"] == "thu" for cid in ids)
    current, *historical = memory_search.search("周五", kind="decision")
    assert current["change"] == "paused"
    assert len(historical) == 2 and all(r["superseded"] for r in historical)
