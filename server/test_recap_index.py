"""The recap's light L1 directory and sentence anchors, and the narrow rules that mark a cached recap stale."""
import anyio
import pytest

from alldayrec import core, db, late_merge, summaries
from alldayrec.routes_api import recap_get
from test_late_audio import A, D, E1, conv, iso, row, span, store  # noqa: F401

DAY = "2026-10-20"


def cached_recap(day=DAY, **kw):
    r = {"date": day, "conversations": 1, "headline": "old", "highlights": [], "todos": [], "people": [], **kw}
    db.put_kv(f"recap:{day}", r)
    return r


def test_directory_only_and_index_from_conversations_and_summaries(store):
    with db.tx() as t:
        db.insert_conversation(t, dict(id=A, start=iso(0), end=iso(300), participants=["我", "S1"], sentences=1, speech_s=200, device=D))
        db.put_summary({"conversation": A, "status": "done", "title": "聊存储", "topics": [
            {"title": "存储方案", "at": iso(60)}, {"title": "预算", "at": None}], "todos": [], "decisions": []}, t)
        db.insert_conversation(t, dict(id="c20261020101000", start=iso(600), end=iso(620), participants=["S1"], sentences=1, speech_s=20, device=D))
        db.put_summary({"conversation": "c20261020101000", "status": "done", "title": "碎片", "topics": []}, t)
        db.insert_conversation(t, dict(id="c20261020102000", start=iso(1200), end=iso(1500), participants=["我"], sentences=1, speech_s=180, device=D))
    r = anyio.run(recap_get, DAY)
    assert r["date"] == DAY and r["headline"] == "" and r["highlights"] == [] and r["todos"] == [] and r["people"] == []
    assert r["conversations"] == 2, "fragments are left out, pending summaries are listed"
    assert [e["id"] for e in r["index"]] == [A, "c20261020102000"]
    assert r["index"][0] == {"id": A, "start": iso(0), "end": iso(300), "title": "聊存储", "participants": ["我", "S1"],
                             "topics": [{"title": "存储方案", "at": iso(60)}, {"title": "预算", "at": None}]}
    assert r["index"][1]["title"] == "" and r["index"][1]["topics"] == []
    assert anyio.run(recap_get, "2026-10-19") is None, "no conversations and no recap: nothing"


def test_old_recap_renders_and_highlights_get_derived_at(store):
    with db.tx() as t:
        db.insert_conversation(t, dict(id=A, start=iso(0), end=iso(300), participants=["我", "S1"], sentences=1, speech_s=200, device=D))
        db.put_summary({"conversation": A, "status": "done", "title": "聊存储",
                        "topics": [{"title": "存储方案", "points": ["买硬盘"], "at": iso(60)}],
                        "decisions": [{"text": "下周买硬盘", "at": iso(180)}]}, t)
        db.put_kv(f"recap:{DAY}", {"date": DAY, "created_at": "2026-10-21T10:00:00", "conversations": 1, "headline": "定存储",
                                   "highlights": [{"text": "定了存储方案", "conv": A}, {"text": "下周买硬盘", "conv": A},
                                                  {"text": "随便说的事", "conv": A}, {"text": "没有对话", "conv": None}],
                                   "todos": [], "people": []}, t)
    r = anyio.run(recap_get, DAY)
    assert r["headline"] == "定存储" and r["todos"] == []
    assert [h.get("at") for h in r["highlights"]] == [iso(60), iso(180), iso(0), None]
    assert r["highlights"][0]["participants"] == ["我", "S1"]
    assert [e["id"] for e in r["index"]] == [A]
    assert anyio.run(recap_get)["date"] == DAY, "no date: the newest recap, with its index"


def test_late_merge_fragment_only_leaves_recap_alone(store):
    cached_recap()
    s = span(0, 20)
    late_merge.attach(s, [row(0, 20)], {"S1": E1}, {})
    assert not db.kv(f"recap:{DAY}").get("stale")
    assert db.kv(f"recap_revision:{DAY}") is None
    b = "c20261020103000"
    with db.tx() as t:
        conv(t, b, 300, 320)
    changed, _ = late_merge.attach(span(330, 350), [row(330, 350)], {"S1": E1}, {})
    assert [c["id"] for c in changed] == [b] and changed[0]["speech_s"] == 40
    assert not db.kv(f"recap:{DAY}").get("stale"), "still a fragment (40 s of speech): no LLM re-run"


def test_late_merge_new_or_grown_non_fragment_marks_recap_stale(store):
    cached_recap()
    s = span(0, 70)
    late_merge.attach(s, [row(0, 70)], {"S1": E1}, {})
    assert db.kv(f"recap:{DAY}")["stale"] and db.kv(f"recap_revision:{DAY}") == 1


def test_late_merge_growing_fragment_past_threshold_marks_recap_stale(store):
    with db.tx() as t:
        conv(t, A, 0, 20)
    cached_recap()
    late_merge.attach(span(30, 50), [row(30, 50)], {"S1": E1}, {})
    assert not db.kv(f"recap:{DAY}").get("stale")
    late_merge.attach(span(60, 90), [row(60, 90)], {"S1": E1}, {})
    assert db.kv(f"recap:{DAY}")["stale"], "grew past 60 s: the recap is redone"


def run_summary(monkeypatch, cid, res):
    async def fake(c, tags):
        return res
    monkeypatch.setattr(summaries, "summarize", fake)
    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(summaries.summarize_loop)
            core.queue_summary(db.conversation(cid), keep=True)
            with anyio.fail_after(2):
                while db.summary(cid).get("summary") != res["summary"]:
                    await anyio.sleep(0.01)
            tg.cancel_scope.cancel()
    anyio.run(run)


def summary_store(store, old_title, old_todos, participants=("我", "S1"), speech_s=200):
    with db.tx() as t:
        db.insert_conversation(t, dict(id=A, start=iso(0), end=iso(300), participants=list(participants), sentences=1,
                                       speech_s=speech_s, device=D))
        db.put_summary({"conversation": A, "status": "done", "title": old_title, "summary": "old", "todos": old_todos}, t)
    cached_recap()


@pytest.mark.parametrize("old_name,new_name,alias", [("S1", "老王", None), ("王哥", "老王", ("王哥", "老王"))])
def test_speaker_rename_only_does_not_mark_recap_stale(store, monkeypatch, old_name, new_name, alias):
    if alias:
        db.conn().execute("INSERT INTO aliases VALUES (?, ?)", alias)
    summary_store(store, f"和{old_name}聊存储", [{"owner": "我", "to": old_name, "text": f"给{old_name}发文档", "due": "明天", "at": iso(10)}],
                  participants=("我", new_name))
    res = {"conversation": A, "status": "done", "title": f"和{new_name}聊存储", "summary": "new",
           "todos": [{"owner": "我", "to": new_name, "text": f"给{new_name}发文档", "due": "明天", "at": iso(10)}]}
    run_summary(monkeypatch, A, res)
    assert db.summary(A)["title"] == f"和{new_name}聊存储"
    assert not db.kv(f"recap:{DAY}").get("stale") and db.kv(f"recap_revision:{DAY}") is None


@pytest.mark.parametrize("res", [
    {"conversation": A, "status": "done", "title": "和S1聊旅行", "summary": "new",
     "todos": [{"owner": "我", "to": "S1", "text": "给S1发文档", "due": "明天", "at": iso(10)}]},
    {"conversation": A, "status": "done", "title": "和S1聊存储", "summary": "new",
     "todos": [{"owner": "我", "to": "S1", "text": "给S1发合同", "due": "明天", "at": iso(10)}]},
    {"conversation": A, "status": "done", "title": "和S1聊存储", "summary": "new",
     "todos": [{"owner": "我", "to": "S1", "text": "给S1发文档", "due": "后天", "at": iso(10)}]},
])
def test_done_summary_title_or_todo_change_marks_recap_stale(store, monkeypatch, res):
    summary_store(store, "和S1聊存储", [{"owner": "我", "to": "S1", "text": "给S1发文档", "due": "明天", "at": iso(10)}])
    run_summary(monkeypatch, A, res)
    assert db.kv(f"recap:{DAY}")["stale"] and db.kv(f"recap_revision:{DAY}") == 1


def test_fragment_summary_change_does_not_mark_recap_stale(store, monkeypatch):
    summary_store(store, "first", [], speech_s=20)
    run_summary(monkeypatch, A, {"conversation": A, "status": "done", "title": "second", "summary": "new", "todos": []})
    assert db.summary(A)["title"] == "second"
    assert not db.kv(f"recap:{DAY}").get("stale") and db.kv(f"recap_revision:{DAY}") is None
