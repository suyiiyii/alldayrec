"""Read surfaces keep reported facts, interpretations, and presentation choices separate."""
import datetime as dt

import anyio
import pytest

from alldayrec import model_client
from alldayrec import ask, db, live, mcp_server, memory, recap, summary
from test_memory import A, B, at, one, store  # noqa: F401 (real tenant DB fixture)

DAY = "2026-01-01"


def surfaces():
    conv = db.conversation(A)
    conv["summary"] = db.summary(A)
    return [ask.digest([conv]), str(ask.t_day(DAY)), str(ask.t_conversation(A)), mcp_server.day(DAY),
            mcp_server.conversation(A)[0], ask.system(dt.datetime.fromisoformat(at(600)))]


def test_decision_update_follows_historical_hit(store):
    old = one("decision")
    memory.edit(dict(kind="decision", text="on hold, date unknown", supersedes=old["id"],
                     sources=[dict(conversation=B, at=at(120))]))
    for text in surfaces() + [str(ask.t_search("launch")), mcp_server.search("launch")]:
        assert "launch Friday" in text and "已被取代" in text and "on hold, date unknown" in text
        assert B in text
    assert db.summary(A)["decisions"][0]["text"] == "launch Friday"
    assert "后续原话" in mcp_server.instructions(False)


def test_dismiss_is_not_a_result_on_any_read_surface(store):
    todo = one("todo")["todo_id"]

    def readings():
        return surfaces() + [str(ask.t_todos(DAY, "2026-01-02")), mcp_server.todos(DAY, "2026-01-02")]

    assert all("结果未知" in text for text in readings())
    db.mark_todos([todo], "dismiss")
    for text in readings():
        assert "call Lee" in text and "已收起，结果未知" in text
    db.mark_todos([todo], None, if_mark="dismiss")
    db.mark_todos([todo], "done")
    for text in readings():
        assert "曾标记为完成" in text and "已收起" not in text


def test_no_unverified_actions_or_decisions_in_model_context(store):
    body = db.summary(A)
    body["decisions"][0]["unsupported"] = True
    body["todos"][0]["unsupported"] = True
    db.put_summary(body)
    assert not ask.t_todos(DAY, "2026-01-02")
    assert all("已被取代" not in text and "call Lee" not in text for text in (
        mcp_server.day(DAY), mcp_server.conversation(A)[0], ask.digest([{**db.conversation(A), "summary": body}])))
    assert ask.t_conversation(A, with_transcript=False)["summary"]["decisions"] == []
    assert "call Lee" in ask.t_conversation(A)["transcript"]


@pytest.mark.parametrize("drafted", [True, False])
def test_live_no_news_can_be_empty_without_losing_progress(store, monkeypatch, drafted):
    sent = [{**store[0], "state": "draft" if drafted else "final", "text": "你好"}]
    async def quiet(messages, **kwargs):
        assert "没有新增信息" in messages[0]["content"]
        return {"ops": []}, {"choices": [{"message": {"content": '{"ops":[]}'}}]}
    monkeypatch.setattr(live, "complete", quiet)
    state = live.new(at(0), "mic", [])
    next_state = anyio.run(live.analyze, state, sent)
    assert not next_state["topics"] and next_state["fed_to"] == at(0)
    assert anyio.run(live.analyze, next_state, sent) == next_state
    if drafted:
        assert "launch Friday" in live.final_turn(next_state, store)
    result = summary.result({"id": A}, sent, {"title": "寒暄", "summary": "", "tags": []}, {})
    assert result["status"] == "done" and not any(result[k] for k in ("summary", "todos", "topics", "tags"))


def test_recap_cannot_reintroduce_dismissed_or_invent_an_item(store, monkeypatch):
    db.mark_todos([one("todo")["todo_id"]], "dismiss")
    async def empty(messages, **kw):
        assert "结果未知" in messages[0]["content"]
        assert messages[1]["content"].endswith("待办清单：\n（没有）")
        return {"headline": "", "todos": [{"n": 1}], "highlights": [{"text": "unrelated", "conv": B}],
                "people": [{"who": "Alex", "note": "not present"}]}, {}
    async def passthrough(messages, result, raw, *args):
        return result, raw
    monkeypatch.setattr(model_client, "complete", empty)
    monkeypatch.setattr(summary, "faithful", passthrough)
    result = anyio.run(recap.make, DAY)
    assert not any(result[key] for key in ("headline", "todos", "highlights", "people"))


def test_correction_does_not_change_quote_or_allow_old_mcp_mark(store):
    item = one("todo")
    memory.edit(dict(id=item["id"], revision=item["revision"], text="approve invoice"))
    for text in surfaces() + [str(ask.t_todos(DAY, "2026-01-02")), mcp_server.todos(DAY, "2026-01-02")]:
        assert "approve invoice" in text and "人工修订" in text
    assert db.summary(A)["todos"][0]["text"] == "call Lee"
    assert ask.t_conversation(A)["summary"]["todos"][0]["quote"] == "call Lee"
    with pytest.raises(mcp_server.Bad):
        mcp_server.mark_todo(A, "call Lee", "done")
    assert not db.closed_todos()
    mcp_server.mark_todo(A, "approve invoice", "done")
    assert db.closed_todos()[item["todo_id"]] == "done"


def test_rewording_keeps_later_evidence_on_person_and_search(store):
    old = one("decision")
    memory.edit(dict(kind="decision", text="pause for review", supersedes=old["id"],
                     sources=[dict(conversation=B, at=at(120))]))
    body = db.summary(A)
    body["decisions"][0]["text"] = "release on Friday"
    db.put_summary(body)
    for value in (ask.t_person("S1"), mcp_server.person("S1"), ask.t_search("launch"),
                  ask.t_conversation(A), mcp_server.conversation(A)[0]):
        assert "pause for review" in str(value) and "已被取代" in str(value)


def test_filtered_same_time_action_cannot_lend_its_mark_to_a_sibling(store):
    body = db.summary(A)
    original = body["todos"][0]
    body["todos"] = [dict(original, text="unverified", unsupported=True), original]
    db.put_summary(body)
    hidden, kept = db.todo_ids(A, body["todos"])
    db.mark_todos([hidden], "done")
    shown, = ask.t_conversation(A, False)["summary"]["todos"]
    assert shown["id"] == kept and shown["status_note"] == "结果未知"
    reply, _ = mcp_server.conversation(A)
    assert "call Lee" in reply and "结果未知" in reply
    assert "曾标记为完成" not in reply and "unverified" not in reply
