"""Todo admission gate (todo_gate.py): L0-final (R1/R2/R3 + explicit reminder exemption, no third-party hard drop),
5-dim Gate parsing & fail-open, three-mode tenant switch (off/shadow/on) across all views and #347 todo_auto,
restore/undo persistence, raw todo preservation, and no history backfill."""
import datetime as dt
import re

import anyio
import pytest
from fastapi import HTTPException

from alldayrec import model_client
from alldayrec import todo_analysis
from alldayrec import ask
from alldayrec import core
from alldayrec import db
from alldayrec import late_merge
from alldayrec import mcp_server
from alldayrec import recap
from alldayrec import summaries
from alldayrec import tenant
from alldayrec import todo_auto
from alldayrec import todo_gate
from alldayrec.routes_api import conversation, recap_get, resummarize, todo_restore, todo_unrestore, todos_auto, todos_due
from alldayrec.routes_speakers import person

C1 = "c20261101100000"
C2 = "c20261103100000"
C3 = "c20261112100000"  # > 7 days after C1


def _conv(cid: str, start: str, participants=("我", "老王", "S1", "S2")) -> dict:
    end = start[:11] + "10:30:00.000"
    return {
        "id": cid,
        "start": start,
        "end": end,
        "participants": list(participants),
        "sentences": 4,
        "speech_s": 300.0,
        "device": "mic",
    }


def _rows(cid: str, day: str, lines: list[tuple[str, str, str]]) -> list[dict]:
    return [
        dict(id=f"{cid}-{n}", start=f"{day}T{hms}.000", end=f"{day}T{hms}.900", speaker=spk, text=txt, source="mic")
        for n, (hms, spk, txt) in enumerate(lines)
    ]


def _setup(tmp_path, mode: str = "on", todos1=(), todos2=(), lines1=(), lines2=()):
    t = db.open_db(tmp_path / "t.db")
    t.todo_gate = mode
    with db.tx() as c:
        db.insert_conversation(c, _conv(C1, "2026-11-01T10:00:00.000"))
        if lines1:
            db.insert_sentences(c, _rows(C1, "2026-11-01", list(lines1)))
        db.put_summary(
            {"conversation": C1, "status": "done", "prompt_version": 20, "title": "项目同步", "todos": list(todos1)},
            c,
        )
        if todos2 or lines2:
            db.insert_conversation(c, _conv(C2, "2026-11-03T10:00:00.000"))
            if lines2:
                db.insert_sentences(c, _rows(C2, "2026-11-03", list(lines2)))
            db.put_summary(
                {"conversation": C2, "status": "done", "prompt_version": 20, "title": "复盘会", "todos": list(todos2)},
                c,
            )
    return t


def test_l0_final_rules_and_explicit_reminder_exempt():
    """R1 pure-now drops unless explicit reminder word; R2 same-conv dup drops; R3 cross-conv <=7d drops (>7d keeps);
    third-party items are NEVER hard-dropped by L0-final."""
    items = [
        ("c2:1", {"owner": "我", "text": "拿快递", "due": "现在", "quote": "我现在去拿个快递", "at": "2026-11-03T10:01:00.000"}),
        ("c2:2", {"owner": "我", "text": "交表格", "due": "马上", "quote": "提醒我马上把表格交了", "at": "2026-11-03T10:02:00.000"}),
        ("c2:3", {"owner": "我", "text": "带门禁卡", "due": "立刻", "quote": "帮我记一下出门带门禁卡", "at": "2026-11-03T10:03:00.000"}),
        ("c2:4", {"owner": "我", "text": "发邮件", "due": "现在", "quote": "记一下今晚把邮件发出去", "at": "2026-11-03T10:04:00.000"}),
        ("c2:5", {"owner": "我", "text": "关窗户", "due": "睡觉了", "quote": "别忘了临睡前把窗户关上", "at": "2026-11-03T10:05:00.000"}),
        ("c2:6", {"owner": "我", "text": "整理测试报告并发送", "due": "明天", "quote": "明天把报告发了", "at": "2026-11-03T10:06:00.000"}),
        ("c2:7", {"owner": "我", "text": "整理测试报告并发送给对方", "due": "明天", "quote": "明天发给他们", "at": "2026-11-03T10:06:00.000"}),
        ("c2:8", {"owner": "我", "text": "准备另一份独立清单", "due": "明天", "quote": "顺便也准备清单", "at": "2026-11-03T10:06:00.000"}),
        ("c2:9", {"owner": "我", "text": "测试录音识别准确度", "due": None, "quote": "这是一段用于测试语音识别准确度的标准样句内容", "at": "2026-11-03T10:07:00.000"}),
        ("c2:10", {"owner": "S1", "to": "S2", "text": "把合同发给财务审批", "due": "明天", "quote": "你明天把合同发给财务", "at": "2026-11-03T10:08:00.000"}),
    ]
    prior = [
        (C1, "2026-11-01T10:00:00.000", "这是一段用于测试语音识别准确度的标准样句内容"),
    ]
    res = todo_gate.run_l0_final(C2, "2026-11-03T10:00:00.000", items, prior_quotes=prior)
    assert res["c2:1"] == (False, "l0_due_now")
    # All four explicit reminder triggers must pass R1
    for tid in ("c2:2", "c2:3", "c2:4", "c2:5"):
        assert res[tid] == (True, None), f"explicit reminder {tid} must bypass R1"
    # R2: first kept, near-duplicate at same (at, owner) folded, distinct task at same (at, owner) kept
    assert res["c2:6"] == (True, None)
    assert res["c2:7"] == (False, "l0_same_conv_dup")
    assert res["c2:8"] == (True, None)
    # R3: repeated long quote within 7 days folded
    assert res["c2:9"] == (False, "l0_cross_conv_repeat")
    # No third-party hard drop in L0-final
    assert res["c2:10"] == (True, None)

    # Beyond 7 days, R3 must NOT drop
    res_old = todo_gate.run_l0_final(
        C3,
        "2026-11-12T10:00:00.000",
        [("c3:1", items[8][1])],
        prior_quotes=prior,
    )
    assert res_old["c3:1"] == (True, None)


def test_parse_results_5dim_conjunction_q3a_and_fail_open():
    """Strict 5-dim conjunction folds immediate/third_party/vague/ai/closed; Q3a explicit_reminder whitelists horizon;
    missing or invalid items fail open (decision=keep, fail_open=1)."""
    cands = [
        {"idx": 1, "todo_id": f"{C1}:1", "conv_id": C1, "todo": {"text": "明天发方案", "quote": "明天把方案发给你"}},
        {"idx": 2, "todo_id": f"{C1}:2", "conv_id": C1, "todo": {"text": "今晚十点交表", "quote": "提醒我今晚十点交表"}},
        {"idx": 3, "todo_id": f"{C1}:3", "conv_id": C1, "todo": {"text": "后天去邻市玩", "quote": "后天去邻市玩一趟"}},
        {"idx": 4, "todo_id": f"{C1}:4", "conv_id": C1, "todo": {"text": "帮同事改PPT", "quote": "你帮小李改一下PPT"}},
        {"idx": 5, "todo_id": f"{C1}:5", "conv_id": C1, "todo": {"text": "缺返回项", "quote": "回头再核对"}},
        {"idx": 6, "todo_id": f"{C1}:6", "conv_id": C1, "todo": {"text": "枚举非法项", "quote": "晚点确认"}},
    ]
    raw_res = {
        "results": [
            {"idx": 1, "horizon": "deferred", "status": "open", "audience": "human", "relation": "me", "specificity": "concrete", "decision": "drop", "reason": "即使decision写drop也按5维合取保留"},
            {"idx": 2, "horizon": "immediate", "status": "open", "audience": "explicit_reminder", "relation": "me", "specificity": "concrete", "reason": "显式提醒白名单"},
            {"idx": 3, "horizon": "deferred", "status": "open", "audience": "human", "relation": "me", "specificity": "vague", "reason": "纯行程无准备动作"},
            {"idx": 4, "horizon": "deferred", "status": "open", "audience": "human", "relation": "third_party", "specificity": "concrete", "reason": "第三人任务"},
            # idx 5 missing -> fail-open
            {"idx": 6, "horizon": "later", "status": "open", "audience": "human", "relation": "me", "specificity": "concrete", "reason": "非法枚举"},
        ]
    }
    parsed = todo_gate.parse_results(raw_res, cands, model="test-model", judged_at="2026-11-01T10:31:00")
    assert parsed[f"{C1}:1"]["decision"] == "keep" and parsed[f"{C1}:1"]["fail_open"] == 0
    assert parsed[f"{C1}:2"]["decision"] == "keep" and parsed[f"{C1}:2"]["horizon"] == "deferred" and parsed[f"{C1}:2"]["fail_open"] == 0
    assert parsed[f"{C1}:3"]["decision"] == "fold" and parsed[f"{C1}:3"]["specificity"] == "vague"
    assert parsed[f"{C1}:4"]["decision"] == "fold" and parsed[f"{C1}:4"]["relation"] == "third_party"
    assert parsed[f"{C1}:5"]["decision"] == "keep" and parsed[f"{C1}:5"]["fail_open"] == 1
    assert parsed[f"{C1}:6"]["decision"] == "keep" and parsed[f"{C1}:6"]["fail_open"] == 1


def test_evaluate_fail_open_on_llm_error_and_preserves_raw(tmp_path, monkeypatch):
    """HTTP error or timeout during Gate LLM call fails open (keeps all LLM candidates with fail_open=1) while still
    recording L0 folds and leaving raw summary todos untouched."""
    todos = [
        {"owner": "我", "text": "递一下水杯", "due": "现在", "quote": "现在递一下水杯", "at": "2026-11-01T10:01:00.000"},
        {"owner": "我", "text": "明天交周报", "due": "明天", "due_date": "2026-11-02", "quote": "明天把周报交上去", "at": "2026-11-01T10:02:00.000"},
    ]
    _setup(tmp_path, mode="on", todos1=todos, lines1=[("10:01:00", "我", "现在递一下水杯"), ("10:02:00", "我", "明天把周报交上去")])
    raw_before = list(db.summary(C1)["todos"])

    async def boom(*args, **kwargs):
        raise TimeoutError("simulated timeout")

    monkeypatch.setattr(model_client, "complete", boom)
    out = anyio.run(todo_gate.evaluate, db.conversation(C1))
    assert len(out) == 2
    gates = db.todo_gates(C1)
    tids = db.todo_ids(C1, todos)
    assert gates[tids[0]]["decision"] == "fold" and gates[tids[0]]["l0_rule"] == "l0_due_now" and gates[tids[0]]["fail_open"] == 0
    assert gates[tids[1]]["decision"] == "keep" and gates[tids[1]]["fail_open"] == 1
    # Raw summary todos must remain untouched
    assert db.summary(C1)["todos"] == raw_before


def test_three_modes_off_shadow_on_and_restore_persistence(tmp_path, monkeypatch):
    """Verify off / shadow / on semantics across due_todos, person, recap, todo_auto, conversation, ask, mcp,
    and restore/undo persistence."""
    today = dt.date.today().isoformat()
    todos = [
        {"owner": "我", "to": "老王", "text": "发正式方案", "due": "今天", "due_date": today, "quote": "今天把正式方案发给老王", "at": "2026-11-01T10:01:00.000"},
        {"owner": "我", "to": "老王", "text": "递一下桌角文件", "due": "今天", "due_date": today, "quote": "把桌角文件递我一下", "at": "2026-11-01T10:02:00.000"},
        {"owner": "S1", "to": "S2", "text": "整理会议纪要", "due": None, "quote": "你把纪要整理发S2", "at": "2026-11-01T10:03:00.000"},
    ]
    t = _setup(
        tmp_path,
        mode="off",
        todos1=todos,
        todos2=[{"owner": "我", "text": "下周复查", "at": "2026-11-03T10:01:00.000"}],
        lines1=[
            ("10:01:00", "我", "今天把正式方案发给老王"),
            ("10:02:00", "老王", "把桌角文件递我一下"),
            ("10:03:00", "S1", "你把纪要整理发S2"),
        ],
    )
    tids = db.todo_ids(C1, todos)
    calls = []

    async def fake_complete(msgs, **kw):
        calls.append(kw.get("kind"))
        return {
            "results": [
                {"idx": 1, "horizon": "deferred", "status": "open", "audience": "human", "relation": "me", "specificity": "concrete", "reason": "明确交付"},
                {"idx": 2, "horizon": "immediate", "status": "open", "audience": "human", "relation": "me", "specificity": "concrete", "reason": "当场递物"},
                {"idx": 3, "horizon": "deferred", "status": "open", "audience": "human", "relation": "third_party", "specificity": "concrete", "reason": "他人任务"},
            ]
        }, {"model": "gpt-6-luna"}

    monkeypatch.setattr(model_client, "complete", fake_complete)

    # 1. Mode OFF: evaluate does nothing, no LLM call, restore API returns 404
    assert anyio.run(todo_gate.evaluate, db.conversation(C1)) == []
    assert calls == []
    assert db.todo_gates(C1) == {}
    with pytest.raises(HTTPException) as e:
        anyio.run(todo_restore, tids[1])
    assert e.value.status_code == 404

    # 2. Mode SHADOW: runs Gate and writes metadata, but UI, lists, and #347 todo_auto are completely unchanged
    t.todo_gate = "shadow"
    rows = anyio.run(todo_gate.evaluate, db.conversation(C1))
    assert len(rows) == 3 and calls == ["todo_gate"]
    assert db.todo_gates(C1)[tids[1]]["decision"] == "fold"
    assert len(anyio.run(todos_due)) == 2
    assert len(anyio.run(person, "老王")["mine"]) == 2
    cands_shadow, _ = todo_auto.candidates(db.conversation(C2))
    assert {i for _, i, _ in cands_shadow} >= {tids[0], tids[1], tids[2]}
    conv_shadow = anyio.run(conversation, C1)
    assert "todo_gate" not in conv_shadow and all("gate" not in td for td in conv_shadow["summary"]["todos"])
    with pytest.raises(HTTPException) as e:
        anyio.run(todo_restore, tids[1])
    assert e.value.status_code == 404

    # 3. Mode ON: folded items are excluded from /todos, person, recap, todo_auto, ask, mcp; conversation exposes gate
    t.todo_gate = "on"
    assert [x["id"] for x in anyio.run(todos_due)] == [tids[0]]
    assert [x["id"] for x in anyio.run(person, "老王")["mine"]] == [tids[0]]
    cands_on, _ = todo_auto.candidates(db.conversation(C2))
    assert [i for _, i, _ in cands_on] == [tids[0]]
    assert [x["todo_id"] for x in ask.t_todos("2026-11-01", "2026-11-02")] == [tids[0]]
    mcp_text, _ = mcp_server.conversation(C1)
    assert "发正式方案" in mcp_text and "递一下桌角文件" not in mcp_text and "整理会议纪要" not in mcp_text

    # Recap generation & recap_get both exclude folded items
    recap_seen = []

    async def fake_recap(msgs, **kw):
        recap_seen.append(msgs[1]["content"])
        return {"headline": "同步", "highlights": [], "todos": [{"n": 1, "text": "发正式方案"}], "people": []}, {"model": "m"}

    monkeypatch.setattr(model_client, "complete", fake_recap)
    r = anyio.run(recap.make, "2026-11-01")
    assert "递一下桌角文件" not in recap_seen[0] and [x["id"] for x in r["todos"]] == [tids[0]]
    db.put_kv("recap:2026-11-01", {"date": "2026-11-01", "todos": [
        {"id": tids[0], "conv": C1, "text": "发正式方案"},
        {"id": tids[1], "conv": C1, "text": "递一下桌角文件"},
    ]})
    assert [x["id"] for x in anyio.run(recap_get, "2026-11-01")["todos"]] == [tids[0]]

    # Conversation API exposes todo_gate="on" and gate metadata while preserving all 3 raw todos
    conv_on = anyio.run(conversation, C1)
    assert conv_on["todo_gate"] == "on"
    assert len(conv_on["summary"]["todos"]) == 3
    by_id = {td["id"]: td for td in conv_on["summary"]["todos"]}
    assert by_id[tids[0]]["gate"]["decision"] == "keep"
    assert by_id[tids[1]]["gate"]["decision"] == "fold" and by_id[tids[1]]["gate"]["restored"] is False

    # 4. Restore folded todo -> returns to all lists and persists across reload; cannot restore already-kept todo
    with pytest.raises(HTTPException) as e:
        anyio.run(todo_restore, tids[0])
    assert e.value.status_code == 404
    restored_res = anyio.run(todo_restore, tids[1])
    assert restored_res["restored"] is True and restored_res["restored_at"]
    assert {x["id"] for x in anyio.run(todos_due)} == {tids[0], tids[1]}
    assert {x["id"] for x in anyio.run(person, "老王")["mine"]} == {tids[0], tids[1]}
    assert {x["id"] for x in anyio.run(recap_get, "2026-11-01")["todos"]} == {tids[0], tids[1]}
    assert anyio.run(conversation, C1)["summary"]["todos"][1]["gate"]["restored"] is True

    # Re-evaluating gate preserves existing restored_at
    db.put_todo_gates([{
        "todo": tids[1], "conv": C1, "decision": "fold", "horizon": "immediate", "status": "open",
        "audience": "human", "relation": "me", "specificity": "concrete", "reason": "重跑",
        "model": "gpt-6-luna", "prompt_version": 1, "fail_open": 0, "judged_at": "2026-11-01T11:00:00",
    }])
    assert db.todo_gate_row(tids[1])["restored_at"] == restored_res["restored_at"]

    # Undo restore -> folds back cleanly
    unres = anyio.run(todo_unrestore, tids[1])
    assert unres == {"id": tids[1], "restored": False, "restored_at": None}
    assert [x["id"] for x in anyio.run(todos_due)] == [tids[0]]


def test_no_history_backfill_on_init_or_startup(tmp_path, monkeypatch):
    """Existing done summaries without todo_gate rows are NEVER backfilled on db.init() or summary_worker startup,
    and remain visible in all lists even when todo_gate='on'."""
    today = dt.date.today().isoformat()
    todos = [{"owner": "我", "text": "历史遗留待办", "due": "今天", "due_date": today, "at": "2026-11-01T10:01:00.000"}]
    _setup(tmp_path, mode="on", todos1=todos)
    called = []

    async def should_not_run(*args, **kwargs):
        called.append(True)
        return {}, {}

    monkeypatch.setattr(model_client, "complete", should_not_run)
    # Re-run db.init() (simulating upgrade/restart)
    db.init()
    assert db.todo_gates() == {}
    assert called == []
    # Check summary_worker queueing logic does not queue already-done conversations
    queued = []
    for c in reversed(db.conversations()):
        s = c["summary"]
        if (not s or s["status"] == "pending") and not db.kv(f"late_summary:{c['id']}"):
            queued.append(c["id"])
    assert queued == []
    # Historical un-gated todo stays visible under todo_gate='on'
    assert [x["text"] for x in anyio.run(todos_due)] == ["历史遗留待办"]


def test_preserve_todos_and_late_merge_keep_restored_gate(tmp_path):
    """Restored todo IDs survive summary regeneration (preserve_todos) and late_merge rewrites todo_gate IDs."""
    todos1 = [{"owner": "我", "text": "旧待办", "at": "2026-11-01T10:01:00.000"}]
    todos2 = [{"owner": "我", "text": "后段待办", "at": "2026-11-03T10:01:00.000"}]
    _setup(tmp_path, mode="on", todos1=todos1, todos2=todos2)
    tid1 = db.todo_ids(C1, todos1)[0]
    tid2 = db.todo_ids(C2, todos2)[0]
    db.put_todo_gates([
        {"todo": tid1, "conv": C1, "decision": "fold", "reason": "即时", "prompt_version": 1, "fail_open": 0, "judged_at": "2026-11-01T10:31:00"},
        {"todo": tid2, "conv": C2, "decision": "fold", "reason": "即时", "prompt_version": 1, "fail_open": 0, "judged_at": "2026-11-03T10:31:00"},
    ])
    db.set_todo_restored(tid1, True)
    db.set_todo_restored(tid2, True)

    # preserve_todos keeps a restored todo even if regenerated summary drops it
    with db.tx() as c:
        kept = db.preserve_todos(C1, db.summary(C1)["todos"], [], c)
    assert len(kept) == 1 and kept[0]["id"] == tid1

    # late_merge moves todo_gate rows to the merged conversation's new todo id
    with db.tx() as c:
        early, later = db.conversation(C1), db.conversation(C2)
        late_merge.merge(c, early, later, {})
    new_tid2 = db.resolve_todo(tid2)
    assert new_tid2.startswith(C1 + ":merged-")
    row = db.todo_gate_row(new_tid2)
    assert row is not None and row["conv"] == C1 and row["restored_at"] is not None


def test_ask_t_conversation_and_visible_todos_exclude_folded(tmp_path):
    """ask.t_conversation and db.visible_todos exclude folded todos when todo_gate='on' while keeping exact IDs."""
    at = "2026-11-01T10:05:00.000"
    todos = [
        {"owner": "我", "text": "折叠第一条", "at": at, "quote": "递一下水杯"},
        {"owner": "我", "text": "保留第二条", "at": at, "quote": "明天交方案"},
    ]
    t = _setup(tmp_path, mode="on", todos1=todos)
    tids = db.todo_ids(C1, todos)
    assert tids[1].endswith("#2")
    db.put_todo_gates([
        {"todo": tids[0], "conv": C1, "decision": "fold", "horizon": "immediate", "reason": "即时", "prompt_version": 1, "fail_open": 0, "judged_at": "2026-11-01T10:31:00"},
        {"todo": tids[1], "conv": C1, "decision": "keep", "horizon": "deferred", "reason": "跨天", "prompt_version": 1, "fail_open": 0, "judged_at": "2026-11-01T10:31:00"},
    ])
    # on: t_conversation excludes folded item; visible_todos preserves exact #2 ID
    conv_res = ask.t_conversation(C1, with_transcript=False)
    assert [x["text"] for x in conv_res["summary"]["todos"]] == ["保留第二条"]
    assert db.visible_todos(C1) == [(tids[1], todos[1])]

    # shadow / off: t_conversation returns both raw todos
    t.todo_gate = "shadow"
    assert [x["text"] for x in ask.t_conversation(C1, with_transcript=False)["summary"]["todos"]] == ["折叠第一条", "保留第二条"]

    # restored in on: t_conversation returns both
    t.todo_gate = "on"
    db.set_todo_restored(tids[0], True)
    assert [x["text"] for x in ask.t_conversation(C1, with_transcript=False)["summary"]["todos"]] == ["折叠第一条", "保留第二条"]


def test_auto_todos_and_auto_closed_on_exclude_folded_when_on(tmp_path):
    """Auto-closed marks written during shadow are excluded from /api/todos/auto and auto_closed_on once switched to 'on'."""
    today = dt.date.today().isoformat()
    todos = [
        {"owner": "我", "text": "正式方案", "due": "今天", "due_date": today, "at": "2026-11-01T10:01:00.000"},
        {"owner": "我", "text": "顺手递杯子", "due": "今天", "due_date": today, "at": "2026-11-01T10:02:00.000"},
    ]
    t = _setup(tmp_path, mode="shadow", todos1=todos)
    tids = db.todo_ids(C1, todos)
    db.put_todo_gates([
        {"todo": tids[0], "conv": C1, "decision": "keep", "reason": "ok", "prompt_version": 1, "fail_open": 0, "judged_at": f"{today}T10:00:00"},
        {"todo": tids[1], "conv": C1, "decision": "fold", "reason": "即时", "prompt_version": 1, "fail_open": 0, "judged_at": f"{today}T10:00:00"},
    ])
    db.add_auto([
        {"todo": tids[0], "kind": "done", "reason": "已发", "src": C1, "sentence": "s1", "at_said": f"{today}T10:05:00.000", "at": f"{today}T10:06:00"},
        {"todo": tids[1], "kind": "done", "reason": "已递", "src": C1, "sentence": "s2", "at_said": f"{today}T10:05:10.000", "at": f"{today}T10:06:00"},
    ])
    # shadow: both appear in /api/todos/auto and auto_closed_on
    assert len(anyio.run(todos_auto, 14)) == 2
    assert db.auto_closed_on(today) == 2

    # switch to on: folded todo is excluded from /api/todos/auto, auto_closed_on, and recap auto.closed
    t.todo_gate = "on"
    assert [x["id"] for x in anyio.run(todos_auto, 14)] == [tids[0]]
    assert db.auto_closed_on(today) == 1
    db.put_kv(f"recap:{today}", {"date": today, "todos": [], "highlights": [], "people": []})
    assert anyio.run(recap_get, today)["auto"]["closed"] == 1

    # restoring folded todo brings it back to auto_todos and auto_closed_on
    db.set_todo_restored(tids[1], True)
    assert len(anyio.run(todos_auto, 14)) == 2
    assert db.auto_closed_on(today) == 2


@pytest.mark.parametrize("mode", ["on", "shadow"])
def test_resummarize_gates_only_ungated_ids_and_preserves_existing_and_restored(tmp_path, monkeypatch, mode):
    """Regenerating a summary (manual resummarize or non-first queue_summary) gates ONLY newly introduced
    un-gated todo IDs in both 'on' and 'shadow' modes, keeps already-gated and restored IDs untouched,
    skips Gate when all IDs are already gated, and keeps newly folded items out of #347 todo_auto when 'on'."""
    t_kept = {"owner": "我", "text": "已有保留待办", "at": "2026-11-01T10:01:00.000", "quote": "明天交周报"}
    t_restored = {"owner": "我", "text": "已恢复折叠待办", "at": "2026-11-01T10:02:00.000", "quote": "顺手拿一下快递"}
    t_new_fold = {"owner": "我", "text": "顺手递一下铅笔", "at": "2026-11-01T10:03:00.000", "quote": "顺手把铅笔递过来"}
    t_c2_old = {"owner": "我", "text": "已有门控待办", "at": "2026-11-03T10:01:00.000", "quote": "明天交方案"}
    _setup(
        tmp_path,
        mode=mode,
        todos1=[t_kept, t_restored],
        todos2=[t_c2_old],
        lines1=[
            ("10:01:00", "我", "明天交周报"),
            ("10:02:00", "我", "顺手拿一下快递"),
            ("10:03:00", "我", "顺手把铅笔递过来"),
        ],
        lines2=[("10:01:00", "我", "明天交方案")],
    )
    tid_kept, tid_restored = db.todo_ids(C1, [t_kept, t_restored])
    tid_c2 = db.todo_ids(C2, [t_c2_old])[0]
    db.put_todo_gates([
        {"todo": tid_kept, "conv": C1, "decision": "keep", "reason": "原保留理由", "model": "old-m", "prompt_version": 1, "fail_open": 0, "judged_at": "2026-11-01T10:31:00"},
        {"todo": tid_restored, "conv": C1, "decision": "fold", "reason": "原折叠理由", "model": "old-m", "prompt_version": 1, "fail_open": 0, "judged_at": "2026-11-01T10:31:00"},
        {"todo": tid_c2, "conv": C2, "decision": "fold", "reason": "C2原判定", "model": "old-m", "prompt_version": 1, "fail_open": 0, "judged_at": "2026-11-03T10:31:00"},
    ])
    restored_row = db.set_todo_restored(tid_restored, True)
    assert restored_row is not None and restored_row["restored_at"]

    eval_calls: list[str] = []
    l0_inputs: list[list[str]] = []
    llm_prompts: list[str] = []
    resolve_own_seen: dict[str, list[str]] = {}

    orig_eval = todo_gate.evaluate
    orig_l0 = todo_gate.run_l0_final

    async def spy_eval(c, *args, **kwargs):
        eval_calls.append(c["id"])
        return await orig_eval(c, *args, **kwargs)

    def spy_l0(conv_id, conv_start, items, prior_quotes=()):
        l0_inputs.append([tid for tid, _ in items])
        return orig_l0(conv_id, conv_start, items, prior_quotes=prior_quotes)

    async def fake_summarize(c, tags):
        if c["id"] == C1:
            # Drops t_restored (preserve_todos must keep it because restored_at IS NOT NULL),
            # retains t_kept (same ID via preserve_todos), and adds brand-new t_new_fold.
            return {
                "conversation": C1,
                "status": "done",
                "prompt_version": 20,
                "title": "重生成C1",
                "summary": "s1",
                "todos": [dict(t_kept), dict(t_new_fold)],
            }
        # C2 regenerates the exact same already-gated todo -> zero ungated IDs -> Gate must not run.
        return {
            "conversation": C2,
            "status": "done",
            "prompt_version": 20,
            "title": "重生成C2",
            "summary": "s2",
            "todos": [dict(t_c2_old)],
        }

    async def fake_complete(msgs, **kw):
        assert kw.get("kind") == "todo_gate"
        llm_prompts.append(msgs[1]["content"])
        return {
            "results": [
                {"idx": 1, "horizon": "immediate", "status": "open", "audience": "human", "relation": "me", "specificity": "concrete", "reason": "当场顺手递物"}
            ]
        }, {"model": "gpt-6-luna"}

    async def spy_resolve(c):
        _, own = todo_auto.candidates(c)
        resolve_own_seen[c["id"]] = [td["text"] for _, _, td in own]

    monkeypatch.setattr(summaries.split, "due", lambda c: False)
    monkeypatch.setattr(summaries, "summarize", fake_summarize)
    monkeypatch.setattr(todo_gate, "evaluate", spy_eval)
    monkeypatch.setattr(todo_gate, "run_l0_final", spy_l0)
    monkeypatch.setattr(model_client, "complete", fake_complete)
    monkeypatch.setattr(todo_analysis, "resolve_todos", spy_resolve)

    async def run():
        await resummarize(C1)
        await resummarize(C2)
        async with anyio.create_task_group() as tg:
            tenant.T().tg = tg
            tg.start_soon(summaries.summarize_loop, tg)
            for _ in range(200):
                if len(db.todo_gates(C1)) == 3 and C1 in resolve_own_seen and C2 in resolve_own_seen:
                    break
                await anyio.sleep(0.01)
            tg.cancel_scope.cancel()

    anyio.run(run)

    # C1 now has 3 todos: preserved t_kept, preserved restored t_restored, and new t_new_fold
    c1_todos = db.summary(C1)["todos"]
    by_text = {td["text"]: td["id"] for td in c1_todos}
    assert by_text["已有保留待办"] == tid_kept
    assert by_text["已恢复折叠待办"] == tid_restored
    new_tid = by_text["顺手递一下铅笔"]
    assert new_tid not in (tid_kept, tid_restored)

    # C2 had no ungated IDs so todo_gate.evaluate was never invoked for it;
    # C1 seeded L0 with already-gated IDs first (for R2 dedup) and sent ONLY the new ID to LLM.
    assert eval_calls == [C1]
    assert l0_inputs == [[tid_kept, tid_restored, new_tid]]
    assert len(llm_prompts) == 1
    assert "顺手递一下铅笔" in llm_prompts[0]
    assert "已有保留待办" not in llm_prompts[0]
    assert "已恢复折叠待办" not in llm_prompts[0]

    # Existing gate rows (including restored_at) are completely untouched; new ID got folded
    gates_c1 = db.todo_gates(C1)
    assert set(gates_c1) == {tid_kept, tid_restored, new_tid}
    assert gates_c1[tid_kept]["reason"] == "原保留理由" and gates_c1[tid_kept]["model"] == "old-m"
    assert gates_c1[tid_restored]["reason"] == "原折叠理由" and gates_c1[tid_restored]["restored_at"] == restored_row["restored_at"]
    assert gates_c1[new_tid]["decision"] == "fold" and gates_c1[new_tid]["reason"] == "当场顺手递物"
    assert db.todo_gates(C2)[tid_c2]["reason"] == "C2原判定"

    # In 'on' mode, resolve_todos waited for Gate so the newly folded todo is excluded from #347 todo_auto
    if mode == "on":
        assert "顺手递一下铅笔" not in resolve_own_seen[C1]
        assert set(resolve_own_seen[C1]) == {"已有保留待办", "已恢复折叠待办"}
    else:
        assert "顺手递一下铅笔" in resolve_own_seen[C1]


def test_off_mode_never_gates_first_summary_or_resummarize(tmp_path, monkeypatch):
    """When todo_gate='off', neither first-time summary nor resummarize with new todos invokes Gate."""
    t = db.open_db(tmp_path / "off-mode.db")
    t.todo_gate = "off"
    with db.tx() as c:
        db.insert_conversation(c, _conv(C1, "2026-11-01T10:00:00.000"))
        db.insert_sentences(c, _rows(C1, "2026-11-01", [("10:01:00", "我", "明天交周报"), ("10:02:00", "我", "顺手递杯子")]))

    step = 0
    gate_calls = []

    async def fake_summarize(c, tags):
        nonlocal step
        step += 1
        todos = [{"owner": "我", "text": "明天交周报", "at": "2026-11-01T10:01:00.000", "quote": "明天交周报"}]
        if step >= 2:
            todos.append({"owner": "我", "text": "顺手递杯子", "at": "2026-11-01T10:02:00.000", "quote": "顺手递杯子"})
        return {"conversation": C1, "status": "done", "prompt_version": 20, "title": f"v{step}", "summary": "s", "todos": todos}

    async def spy_gate(*args, **kwargs):
        gate_calls.append(args[0]["id"])
        return []

    async def noop_resolve(c):
        return None

    monkeypatch.setattr(summaries.split, "due", lambda c: False)
    monkeypatch.setattr(summaries, "summarize", fake_summarize)
    monkeypatch.setattr(todo_gate, "evaluate", spy_gate)
    monkeypatch.setattr(todo_analysis, "resolve_todos", noop_resolve)

    async def run():
        core.queue_summary(db.conversation(C1))
        async with anyio.create_task_group() as tg:
            t.tg = tg
            tg.start_soon(summaries.summarize_loop, tg)
            for _ in range(100):
                if (db.summary(C1) or {}).get("title") == "v1":
                    break
                await anyio.sleep(0.01)
            await resummarize(C1)
            for _ in range(100):
                if (db.summary(C1) or {}).get("title") == "v2":
                    break
                await anyio.sleep(0.01)
            tg.cancel_scope.cancel()

    anyio.run(run)
    assert len(db.summary(C1)["todos"]) == 2
    assert gate_calls == []
    assert db.todo_gates(C1) == {}


def test_non_first_keep_resummarize_and_evaluate_tx_guard(tmp_path, monkeypatch):
    """Non-first-done queue_summary(keep=True) (e.g. late audio / speaker edit) gates only new IDs,
    and evaluate()'s write tx never overwrites existing gate rows or writes dropped todo IDs."""
    t1 = {"owner": "我", "text": "第一条待办", "at": "2026-11-01T10:01:00.000", "quote": "明天发邮件"}
    t2 = {"owner": "我", "text": "迟到新待办", "at": "2026-11-01T10:02:00.000", "quote": "明天寄快递"}
    _setup(tmp_path, mode="on", todos1=[t1], lines1=[("10:01:00", "我", "明天发邮件"), ("10:02:00", "我", "明天寄快递")])
    tid1 = db.todo_ids(C1, [t1])[0]
    db.put_todo_gates([
        {"todo": tid1, "conv": C1, "decision": "keep", "reason": "已有", "model": "m0", "prompt_version": 1, "fail_open": 0, "judged_at": "2026-11-01T10:31:00"},
    ])

    # Direct evaluate() when all todos are already gated returns [] without calling LLM
    llm_calls = []

    async def fail_if_called(*args, **kwargs):
        llm_calls.append(True)
        return {}, {}

    monkeypatch.setattr(model_client, "complete", fail_if_called)
    assert anyio.run(todo_gate.evaluate, db.conversation(C1)) == []
    assert llm_calls == []

    # Non-first queue_summary(keep=True) adds t2 -> only t2 is sent to LLM and persisted
    async def fake_summarize(c, tags):
        return {
            "conversation": C1,
            "status": "done",
            "prompt_version": 20,
            "title": "迟到重算",
            "summary": "s",
            "todos": [dict(t1), dict(t2)],
        }

    seen_prompts = []

    async def fake_complete(msgs, **kw):
        seen_prompts.append(msgs[1]["content"])
        return {
            "results": [
                {"idx": 1, "horizon": "deferred", "status": "open", "audience": "human", "relation": "me", "specificity": "concrete", "reason": "补判保留"}
            ]
        }, {"model": "m1"}

    async def noop_resolve(c):
        return None

    monkeypatch.setattr(summaries.split, "due", lambda c: False)
    monkeypatch.setattr(summaries, "summarize", fake_summarize)
    monkeypatch.setattr(model_client, "complete", fake_complete)
    monkeypatch.setattr(todo_analysis, "resolve_todos", noop_resolve)

    async def run():
        core.queue_summary(db.conversation(C1), keep=True)
        async with anyio.create_task_group() as tg:
            tenant.T().tg = tg
            tg.start_soon(summaries.summarize_loop, tg)
            for _ in range(100):
                if len(db.todo_gates(C1)) == 2:
                    break
                await anyio.sleep(0.01)
            tg.cancel_scope.cancel()

    anyio.run(run)
    assert len(seen_prompts) == 1 and "迟到新待办" in seen_prompts[0] and "第一条待办" not in seen_prompts[0]
    gates = db.todo_gates(C1)
    assert gates[tid1]["reason"] == "已有" and gates[tid1]["model"] == "m0"
    new_tid = next(i for i in gates if i != tid1)
    assert gates[new_tid]["reason"] == "补判保留"

    # Concurrent tx guard 1: if another writer gates the todo mid-LLM, evaluate() does not overwrite it
    t3 = {"owner": "我", "text": "并发测试待办", "at": "2026-11-01T10:03:00.000", "quote": "明天寄合同"}
    with db.tx() as c:
        cur_s = db.summary(C1)
        cur_s["todos"].append({**t3, "id": f"{C1}:concurrent3"})
        db.put_summary(cur_s, c)

    async def race_complete(msgs, **kw):
        db.put_todo_gates([
            {"todo": f"{C1}:concurrent3", "conv": C1, "decision": "fold", "reason": "先到先得", "model": "m-race", "prompt_version": 1, "fail_open": 0, "judged_at": "2026-11-01T10:35:00"},
        ])
        return {
            "results": [
                {"idx": 1, "horizon": "deferred", "status": "open", "audience": "human", "relation": "me", "specificity": "concrete", "reason": "后到不应覆盖"}
            ]
        }, {"model": "m-late"}

    monkeypatch.setattr(model_client, "complete", race_complete)
    assert anyio.run(todo_gate.evaluate, db.conversation(C1)) == []
    assert db.todo_gate_row(f"{C1}:concurrent3")["reason"] == "先到先得"

    # Concurrent tx guard 2: if a newer summary drops the candidate todo ID mid-LLM, no orphan gate row is written
    t4 = {"owner": "我", "text": "会被新摘要删掉的待办", "at": "2026-11-01T10:04:00.000", "quote": "明天核对清单"}
    with db.tx() as c:
        cur_s = db.summary(C1)
        cur_s["todos"].append({**t4, "id": f"{C1}:dropped4"})
        db.put_summary(cur_s, c)

    async def drop_mid_llm(msgs, **kw):
        with db.tx() as c:
            s_now = db.summary(C1)
            s_now["todos"] = [td for td in s_now["todos"] if td.get("id") != f"{C1}:dropped4"]
            db.put_summary(s_now, c)
        return {
            "results": [
                {"idx": 1, "horizon": "deferred", "status": "open", "audience": "human", "relation": "me", "specificity": "concrete", "reason": "应被丢弃"}
            ]
        }, {"model": "m-drop"}

    monkeypatch.setattr(model_client, "complete", drop_mid_llm)
    assert anyio.run(todo_gate.evaluate, db.conversation(C1)) == []
    assert db.todo_gate_row(f"{C1}:dropped4") is None

    # Concurrent tx guard 3: if summary status leaves 'done' mid-LLM (e.g. pending), nothing is written
    t5 = {"owner": "我", "text": "状态变pending的待办", "at": "2026-11-01T10:05:00.000", "quote": "明天整理台账"}
    with db.tx() as c:
        cur_s = db.summary(C1)
        cur_s["todos"].append({**t5, "id": f"{C1}:pending5"})
        db.put_summary(cur_s, c)

    async def pending_mid_llm(msgs, **kw):
        with db.tx() as c:
            s_now = db.summary(C1)
            s_now["status"] = "pending"
            db.put_summary(s_now, c)
        return {
            "results": [
                {"idx": 1, "horizon": "deferred", "status": "open", "audience": "human", "relation": "me", "specificity": "concrete", "reason": "非done不写"}
            ]
        }, {"model": "m-pending"}

    monkeypatch.setattr(model_client, "complete", pending_mid_llm)
    assert anyio.run(todo_gate.evaluate, db.conversation(C1)) == []
    assert db.todo_gate_row(f"{C1}:pending5") is None


def test_resummarize_l0_r2_dedups_new_id_against_existing_and_restored_gate(tmp_path, monkeypatch):
    """When regeneration produces a new todo ID at the same (at, owner) as an already-gated explicit reminder
    or a restored old todo (which preserve_todos appends at the end), L0 R2 still sees the gated item first,
    folds the new duplicate as l0_same_conv_dup without calling LLM, and leaves existing rows and restored_at intact."""
    t_rem_old = {
        "owner": "我",
        "text": "周一下午提交报销清单",
        "due": "下周一",
        "quote": "提醒我周一提交报销",
        "at": "2026-11-01T10:01:00.000",
    }
    t_rem_dup = {
        "owner": "我",
        "text": "周一下午提交报销清单给财务",
        "due": "下周一",
        "quote": "提醒我周一交报销单",
        "at": "2026-11-01T10:01:00.000",
    }
    t_restored_old = {
        "owner": "我",
        "text": "整理测试报告并发送给客户",
        "due": "明天",
        "quote": "明天把测试报告发给客户",
        "at": "2026-11-01T10:02:00.000",
    }
    t_restored_reworded = {
        "owner": "我",
        "text": "整理测试报告并发送给客户确认",
        "due": "明天",
        "quote": "明天把测试报告发给客户确认",
        "at": "2026-11-01T10:02:00.000",
    }
    _setup(
        tmp_path,
        mode="on",
        todos1=[t_rem_old, t_restored_old],
        lines1=[
            ("10:01:00", "我", "提醒我周一提交报销"),
            ("10:02:00", "我", "明天把测试报告发给客户"),
        ],
    )
    tid_rem, tid_restored = db.todo_ids(C1, [t_rem_old, t_restored_old])
    db.put_todo_gates([
        {
            "todo": tid_rem,
            "conv": C1,
            "decision": "keep",
            "audience": "explicit_reminder",
            "reason": "显式提醒白名单",
            "model": None,
            "prompt_version": 1,
            "fail_open": 0,
            "judged_at": "2026-11-01T10:31:00",
        },
        {
            "todo": tid_restored,
            "conv": C1,
            "decision": "fold",
            "reason": "旧折叠理由",
            "model": "old-m",
            "prompt_version": 1,
            "fail_open": 0,
            "judged_at": "2026-11-01T10:31:00",
        },
    ])
    restored_row = db.set_todo_restored(tid_restored, True)
    assert restored_row is not None and restored_row["restored_at"]

    llm_called = []

    async def fake_summarize(c, tags):
        # Keeps t_rem_old, adds duplicate explicit reminder t_rem_dup at the same (at, owner),
        # and rewords t_restored_old into t_restored_reworded (so preserve_todos puts the new ID
        # ahead of the restored old ID appended at the end).
        return {
            "conversation": C1,
            "status": "done",
            "prompt_version": 20,
            "title": "重算R2去重",
            "summary": "s",
            "todos": [dict(t_rem_old), dict(t_rem_dup), dict(t_restored_reworded)],
        }

    async def should_not_call_llm(*args, **kwargs):
        llm_called.append(True)
        return {}, {}

    async def noop_resolve(c):
        return None

    monkeypatch.setattr(summaries.split, "due", lambda c: False)
    monkeypatch.setattr(summaries, "summarize", fake_summarize)
    monkeypatch.setattr(model_client, "complete", should_not_call_llm)
    monkeypatch.setattr(todo_analysis, "resolve_todos", noop_resolve)

    async def run():
        await resummarize(C1)
        async with anyio.create_task_group() as tg:
            tenant.T().tg = tg
            tg.start_soon(summaries.summarize_loop, tg)
            for _ in range(200):
                if len(db.todo_gates(C1)) == 4:
                    break
                await anyio.sleep(0.01)
            tg.cancel_scope.cancel()

    anyio.run(run)

    # Verify preserve_todos actually placed t_restored_reworded BEFORE appended tid_restored
    cur_todos = db.summary(C1)["todos"]
    by_text = {td["text"]: td["id"] for td in cur_todos}
    tid_rem_dup = by_text["周一下午提交报销清单给财务"]
    tid_restored_dup = by_text["整理测试报告并发送给客户确认"]
    ordered_ids = [td["id"] for td in cur_todos]
    assert ordered_ids.index(tid_restored_dup) < ordered_ids.index(tid_restored)

    # Both new duplicates were folded by L0 R2 with zero LLM calls; existing & restored rows untouched
    assert llm_called == []
    gates = db.todo_gates(C1)
    assert set(gates) == {tid_rem, tid_restored, tid_rem_dup, tid_restored_dup}
    assert gates[tid_rem]["decision"] == "keep" and gates[tid_rem]["judged_at"] == "2026-11-01T10:31:00"
    assert gates[tid_restored]["decision"] == "fold" and gates[tid_restored]["reason"] == "旧折叠理由"
    assert gates[tid_restored]["restored_at"] == restored_row["restored_at"]
    assert gates[tid_rem_dup]["decision"] == "fold" and gates[tid_rem_dup]["l0_rule"] == "l0_same_conv_dup"
    assert gates[tid_restored_dup]["decision"] == "fold" and gates[tid_restored_dup]["l0_rule"] == "l0_same_conv_dup"


def test_evaluate_skips_write_when_revision_or_alias_changes_mid_llm(tmp_path, monkeypatch):
    """If conversation_revision advances or the conversation is aliased/merged during Gate LLM call,
    nothing is written to todo_gate."""
    todos = [{"owner": "我", "text": "明天交周报", "due": "明天", "quote": "明天把周报交了", "at": "2026-11-01T10:01:00.000"}]
    _setup(tmp_path, mode="on", todos1=todos, lines1=[("10:01:00", "我", "明天把周报交了")])
    db.put_kv(f"conversation_revision:{C1}", 1)

    async def bump_rev(*args, **kwargs):
        db.put_kv(f"conversation_revision:{C1}", 2)
        return {
            "results": [
                {"idx": 1, "horizon": "deferred", "status": "open", "audience": "human", "relation": "me", "specificity": "concrete", "reason": "ok"}
            ]
        }, {"model": "m1"}

    monkeypatch.setattr(model_client, "complete", bump_rev)
    assert anyio.run(todo_gate.evaluate, db.conversation(C1)) == []
    assert db.todo_gates(C1) == {}, "stale revision must write zero gate rows"

    # Also verify alias/merge during LLM call aborts the write
    async def alias_conv(*args, **kwargs):
        with db.tx() as c:
            c.execute("INSERT INTO conversation_aliases VALUES (?, ?, '{}')", (C1, C2))
        return {
            "results": [
                {"idx": 1, "horizon": "deferred", "status": "open", "audience": "human", "relation": "me", "specificity": "concrete", "reason": "ok"}
            ]
        }, {"model": "m1"}

    monkeypatch.setattr(model_client, "complete", alias_conv)
    assert anyio.run(todo_gate.evaluate, db.conversation(C1)) == []
    assert db.conn().execute("SELECT count(*) FROM todo_gate").fetchone()[0] == 0


def test_explicit_reminder_force_kept_regardless_of_other_dims(tmp_path, monkeypatch):
    """Explicit reminder triggers (提醒我/帮我记/记一下/别忘了) are unconditionally kept regardless of all other 4 dims."""
    rem_todo = {"owner": "S1", "text": "把门窗关好", "due": "现在", "quote": "提醒我关一下门窗", "at": "2026-11-01T10:01:00.000"}
    rem_in_text = {"owner": "我", "text": "别忘了带充电器", "due": "今晚", "quote": "带充电器", "at": "2026-11-01T10:02:00.000"}
    # Even if every other dimension is negative, decide_5dim forces keep
    all_bad = {"horizon": "immediate", "status": "closed_or_state", "audience": "ai_command", "relation": "third_party", "specificity": "vague"}
    assert todo_gate.decide_5dim(all_bad, rem_todo) is True
    assert todo_gate.decide_5dim(all_bad, rem_in_text) is True
    assert todo_gate.decide_5dim({**all_bad, "audience": "explicit_reminder"}, {"text": "普通文本", "quote": "加到提醒事项"}) is True

    # parse_results forces keep without fail_open even when LLM returns negative dims or omits the item
    parsed = todo_gate.parse_results(
        {"results": [{"idx": 1, **all_bad, "reason": "模型误判"}]},
        [
            {"idx": 1, "todo_id": f"{C1}:1", "conv_id": C1, "todo": rem_todo},
            {"idx": 2, "todo_id": f"{C1}:2", "conv_id": C1, "todo": rem_in_text},
        ],
        model="m1",
        judged_at="2026-11-01T10:31:00",
    )
    assert parsed[f"{C1}:1"]["decision"] == "keep" and parsed[f"{C1}:1"]["fail_open"] == 0
    assert parsed[f"{C1}:2"]["decision"] == "keep" and parsed[f"{C1}:2"]["fail_open"] == 0

    # evaluate() whitelists explicit reminders directly without calling the LLM
    _setup(tmp_path, mode="on", todos1=[rem_todo, rem_in_text], lines1=[("10:01:00", "我", "提醒我关一下门窗")])
    llm_called = []

    async def should_not_call(*args, **kwargs):
        llm_called.append(True)
        return {}, {}

    monkeypatch.setattr(model_client, "complete", should_not_call)
    out = anyio.run(todo_gate.evaluate, db.conversation(C1))
    assert llm_called == [], "explicit reminders must be whitelisted without LLM call"
    assert len(out) == 2 and all(r["decision"] == "keep" and r["audience"] == "explicit_reminder" for r in out)


@pytest.mark.parametrize("mode", ["on", "shadow"])
def test_gate_runs_in_independent_background_task_and_orders_resolve(tmp_path, monkeypatch, mode):
    """Gate runs in an independent background task so slow Gate calls never block summarize_loop workers;
    in 'on' mode resolve_todos runs after Gate finishes; in 'shadow' mode resolve_todos keeps its original timing."""
    t = db.open_db(tmp_path / f"bg-{mode}.db")
    t.todo_gate = mode
    with db.tx() as c:
        db.insert_conversation(c, _conv(C1, "2026-11-01T10:00:00.000"))
        db.insert_sentences(c, _rows(C1, "2026-11-01", [("10:01:00", "我", "明天发方案"), ("10:02:00", "老王", "把水杯递一下")]))
        db.insert_conversation(c, _conv(C2, "2026-11-03T10:00:00.000"))
        db.insert_sentences(c, _rows(C2, "2026-11-03", [("10:01:00", "我", "讨论结束")]))

    gate_started = anyio.Event()
    gate_release = anyio.Event()
    c2_summarized = anyio.Event()
    resolve_order: list[tuple[str, bool, list[str]]] = []

    async def fake_summarize(c, tags):
        if c["id"] == C1:
            return {
                "conversation": C1,
                "status": "done",
                "prompt_version": 20,
                "title": "新对话一",
                "summary": "s1",
                "todos": [
                    {"owner": "我", "text": "明天发方案", "at": "2026-11-01T10:01:00.000", "quote": "明天发方案"},
                    {"owner": "我", "text": "递水杯", "at": "2026-11-01T10:02:00.000", "quote": "把水杯递一下"},
                ],
            }
        c2_summarized.set()
        return {"conversation": C2, "status": "done", "prompt_version": 20, "title": "新对话二", "summary": "s2", "todos": []}

    async def slow_gate_complete(msgs, **kw):
        assert kw.get("kind") == "todo_gate"
        gate_started.set()
        await gate_release.wait()
        return {
            "results": [
                {"idx": 1, "horizon": "deferred", "status": "open", "audience": "human", "relation": "me", "specificity": "concrete", "reason": "ok"},
                {"idx": 2, "horizon": "immediate", "status": "open", "audience": "human", "relation": "me", "specificity": "concrete", "reason": "即时"},
            ]
        }, {"model": "gpt-6-luna"}

    async def spy_resolve(c):
        if c["id"] == C1:
            _, own = todo_auto.candidates(c)
            resolve_order.append((c["id"], gate_release.is_set(), [td["text"] for _, _, td in own]))

    monkeypatch.setattr(summaries.split, "due", lambda c: False)
    monkeypatch.setattr(summaries, "summarize", fake_summarize)
    monkeypatch.setattr(model_client, "complete", slow_gate_complete)
    monkeypatch.setattr(todo_analysis, "resolve_todos", spy_resolve)

    async def run():
        core.queue_summary(db.conversation(C1))
        core.queue_summary(db.conversation(C2))
        async with anyio.create_task_group() as tg:
            t.tg = tg
            tg.start_soon(summaries.summarize_loop, tg)  # single summary worker!
            await gate_started.wait()
            # Even with ONLY ONE summarize_loop worker and C1's Gate blocked, C2's summary must finish!
            with anyio.fail_after(3):
                await c2_summarized.wait()
            for _ in range(50):
                if (db.summary(C2) or {}).get("status") == "done":
                    break
                await anyio.sleep(0.01)
            assert (db.summary(C2) or {}).get("status") == "done", "blocked Gate must not block next summary"
            if mode == "on":
                assert resolve_order == [], "in 'on' mode resolve_todos waits until Gate finishes"
            else:
                assert len(resolve_order) == 1 and resolve_order[0][1] is False, "in 'shadow' mode resolve_todos does not wait for Gate"
            gate_release.set()
            for _ in range(100):
                if db.todo_gates(C1) and len(resolve_order) == 1:
                    break
                await anyio.sleep(0.01)
            tg.cancel_scope.cancel()

    anyio.run(run)
    assert len(db.todo_gates(C1)) == 2
    assert len(resolve_order) == 1
    if mode == "on":
        assert resolve_order[0][1] is True, "in 'on' mode resolve_todos ran after Gate completed"
        assert resolve_order[0][2] == ["明天发方案"], "folded todo must be excluded from #347 own candidates"
    else:
        assert resolve_order[0][2] == ["明天发方案", "递水杯"], "shadow keeps #347 candidates unchanged"


def test_explicit_reminder_skips_r3_and_gate_but_keeps_r2_dedup(tmp_path, monkeypatch):
    """Explicit reminders skip R1, R3 (7-day cross-conv repeat), and 5-dim Gate, while R2 same-conv
    duplicate folding still collapses duplicate extractions at the same (at, owner)."""
    long_rem = "提醒我下周一开会之前一定要把月度报销单和发票整理交上去"
    long_add = "加到提醒事项里明天上午把设备固件和日志全部备份一下"
    long_non_rem = "这是一段用于测试语音识别准确度的跨对话重复标准样句内容"
    todos1 = [
        {"owner": "我", "text": "下周一交报销单", "due": "下周一", "quote": long_rem, "at": "2026-11-01T10:01:00.000"},
        {"owner": "我", "text": "备份固件日志", "due": "明天", "quote": long_add, "at": "2026-11-01T10:02:00.000"},
        {"owner": "我", "text": "测试识别准确度", "due": None, "quote": long_non_rem, "at": "2026-11-01T10:03:00.000"},
    ]
    todos2 = [
        {"owner": "我", "text": "下周一交报销单", "due": "现在", "quote": long_rem, "at": "2026-11-03T10:01:00.000"},
        {"owner": "我", "text": "下周一交报销单", "due": "下周一", "quote": long_rem, "at": "2026-11-03T10:01:00.000"},
        {"owner": "我", "text": "备份固件日志", "due": "马上", "quote": long_add, "at": "2026-11-03T10:02:00.000"},
        {"owner": "我", "text": "测试识别准确度", "due": None, "quote": long_non_rem, "at": "2026-11-03T10:03:00.000"},
    ]
    _setup(
        tmp_path,
        mode="on",
        todos1=todos1,
        todos2=todos2,
        lines2=[
            ("10:01:00", "我", long_rem),
            ("10:02:00", "我", long_add),
            ("10:03:00", "我", long_non_rem),
        ],
    )
    tids2 = db.todo_ids(C2, todos2)
    prior = [(C1, "2026-11-01T10:00:00.000", td["quote"]) for td in todos1]
    l0 = todo_gate.run_l0_final(C2, "2026-11-03T10:00:00.000", list(zip(tids2, todos2)), prior_quotes=prior)
    assert l0[tids2[0]] == (True, None), "explicit reminder must bypass both R1 and R3"
    assert l0[tids2[1]] == (False, "l0_same_conv_dup"), "R2 same-conv dup still folds duplicate extraction"
    assert l0[tids2[2]] == (True, None), "'加到提醒事项' must bypass R1 and R3"
    assert l0[tids2[3]] == (False, "l0_cross_conv_repeat"), "non-reminder still folded by R3"

    llm_called = []

    async def should_not_call(*args, **kwargs):
        llm_called.append(True)
        return {}, {}

    monkeypatch.setattr(model_client, "complete", should_not_call)
    out = anyio.run(todo_gate.evaluate, db.conversation(C2))
    assert llm_called == [], "whitelisted explicit reminders + L0 folds must not invoke LLM Gate"
    assert len(out) == 4
    gates = db.todo_gates(C2)
    assert gates[tids2[0]]["decision"] == "keep" and gates[tids2[0]]["audience"] == "explicit_reminder" and gates[tids2[0]]["l0_rule"] is None
    assert gates[tids2[1]]["decision"] == "fold" and gates[tids2[1]]["l0_rule"] == "l0_same_conv_dup"
    assert gates[tids2[2]]["decision"] == "keep" and gates[tids2[2]]["audience"] == "explicit_reminder" and gates[tids2[2]]["l0_rule"] is None
    assert gates[tids2[3]]["decision"] == "fold" and gates[tids2[3]]["l0_rule"] == "l0_cross_conv_repeat"


def test_explicit_reminder_vocab_matches_system_prompt():
    """EXPLICIT_REM and every explicit-reminder phrase list in SYSTEM must stay strictly aligned."""
    assert "加到提醒事项" in todo_gate.EXPLICIT_REM
    assert todo_gate.is_explicit_reminder({"quote": "把这个加到提醒事项里", "text": "提交材料"}) is True

    m_horizon = re.search(r"显式提醒一律保留.*?「([^」]+)」", todo_gate.SYSTEM)
    m_audience = re.search(r'"explicit_reminder"：.*?「([^」]+)」', todo_gate.SYSTEM)
    assert m_horizon and m_audience, "SYSTEM prompt must list explicit reminder triggers in both horizon and audience"

    horizon_terms = tuple(x.strip() for x in m_horizon.group(1).split("/") if x.strip())
    audience_terms = tuple(x.strip() for x in m_audience.group(1).split("/") if x.strip())
    assert horizon_terms == todo_gate.EXPLICIT_REM, f"horizon terms {horizon_terms} != EXPLICIT_REM {todo_gate.EXPLICIT_REM}"
    assert audience_terms == todo_gate.EXPLICIT_REM, f"audience terms {audience_terms} != EXPLICIT_REM {todo_gate.EXPLICIT_REM}"


def test_failed_summary_manual_redo_and_auto_retry_both_trigger_gate(tmp_path, monkeypatch):
    """After a failed summary, both manual redo (POST /api/conversation/{id}/summarize) and automatic retry
    evaluate any un-gated todos once status reaches done."""
    t = db.open_db(tmp_path / "redo-fail.db")
    t.todo_gate = "on"
    with db.tx() as c:
        db.insert_conversation(c, _conv(C1, "2026-11-01T10:00:00.000"))
        db.insert_sentences(c, _rows(C1, "2026-11-01", [("10:01:00", "我", "明天交周报")]))
        db.put_summary({"conversation": C1, "status": "failed", "error": "previous timeout"}, c)
        db.insert_conversation(c, _conv(C2, "2026-11-03T10:00:00.000"))
        db.insert_sentences(c, _rows(C2, "2026-11-03", [("10:01:00", "我", "后天发报告")]))

    c2_attempts = 0
    gate_calls: list[str] = []

    async def fake_summarize(c, tags):
        nonlocal c2_attempts
        if c["id"] == C1:
            return {
                "conversation": C1,
                "status": "done",
                "prompt_version": 20,
                "title": "手动重做成功",
                "summary": "s1",
                "todos": [{"owner": "我", "text": "明天交周报", "at": "2026-11-01T10:01:00.000", "quote": "明天交周报"}],
            }
        c2_attempts += 1
        if c2_attempts == 1:
            raise RuntimeError("transient llm outage")
        return {
            "conversation": C2,
            "status": "done",
            "prompt_version": 20,
            "title": "自动重试成功",
            "summary": "s2",
            "todos": [{"owner": "我", "text": "后天发报告", "at": "2026-11-03T10:01:00.000", "quote": "后天发报告"}],
        }

    async def fake_complete(msgs, **kw):
        assert kw.get("kind") == "todo_gate"
        return {
            "results": [
                {"idx": 1, "horizon": "deferred", "status": "open", "audience": "human", "relation": "me", "specificity": "concrete", "reason": "ok"}
            ]
        }, {"model": "gpt-6-luna"}

    orig_evaluate = todo_gate.evaluate

    async def spy_evaluate(c, *args, **kwargs):
        gate_calls.append(c["id"])
        return await orig_evaluate(c, *args, **kwargs)

    orig_sleep = anyio.sleep

    async def fast_sleep(delay):
        await orig_sleep(0 if delay >= 1 else delay)

    async def noop_resolve(c):
        return None

    monkeypatch.setattr(summaries.split, "due", lambda c: False)
    monkeypatch.setattr(summaries, "summarize", fake_summarize)
    monkeypatch.setattr(model_client, "complete", fake_complete)
    monkeypatch.setattr(todo_gate, "evaluate", spy_evaluate)
    monkeypatch.setattr(todo_analysis, "resolve_todos", noop_resolve)
    monkeypatch.setattr(anyio, "sleep", fast_sleep)

    async def run():
        await resummarize(C1)  # failed -> manual redo
        core.queue_summary(db.conversation(C2))  # normal new conversation -> fails once, auto-retries
        async with anyio.create_task_group() as tg:
            t.tg = tg
            tg.start_soon(summaries.summarize_loop, tg)
            for _ in range(200):
                if db.todo_gates(C1) and db.todo_gates(C2):
                    break
                await orig_sleep(0.01)
            tg.cancel_scope.cancel()

    anyio.run(run)
    assert (db.summary(C1) or {}).get("status") == "done"
    assert (db.summary(C2) or {}).get("status") == "done"
    assert c2_attempts == 2, "C2 must fail once and succeed on automatic retry"
    assert set(gate_calls) == {C1, C2}, f"both manual redo and auto-retry should run Gate, got {gate_calls}"
    assert len(db.todo_gates(C1)) == 1, "failed -> manual redo must persist gate verdict"
    assert len(db.todo_gates(C2)) == 1, "auto-retry first done must persist gate verdict"


def test_background_gate_respects_concurrency_semaphore(tmp_path, monkeypatch):
    """Background Gate tasks per tenant are bounded by TODO_GATE_CONCURRENCY semaphore."""
    t = _setup(tmp_path, mode="shadow")
    monkeypatch.setattr(todo_analysis, "TODO_GATE_CONCURRENCY", 2)
    t.todo_gate_sem = None

    active = 0
    peak = 0
    finished = 0
    two_running = anyio.Event()
    release = anyio.Event()

    async def fake_eval(c, expected_revision=None):
        nonlocal active, peak, finished
        active += 1
        peak = max(peak, active)
        if active == 2:
            two_running.set()
        await release.wait()
        active -= 1
        finished += 1
        return []

    monkeypatch.setattr(todo_gate, "evaluate", fake_eval)

    async def run():
        async with anyio.create_task_group() as tg:
            for i in range(4):
                tg.start_soon(todo_analysis._gate_background, {"id": f"c{i}"}, None, False)
            with anyio.fail_after(2):
                await two_running.wait()
            # Give any uncapped tasks a chance to enter if the semaphore were missing
            await anyio.sleep(0.05)
            assert peak == 2, f"concurrency must be capped at 2, saw {peak}"
            release.set()

    anyio.run(run)
    assert peak == 2
    assert finished == 4


