"""Synthetic final rows only. A proposed close is a claim about one actor, recipient and step."""
import pytest

from alldayrec import todo_auto


def row(text, speaker="我", **kw):
    return dict(id="answer", start="2026-11-04T09:00:05.000", source="mic", text=text,
                speaker=speaker, state="final") | kw


def evaluate(task, text, *, kind="done", speaker="我", owner="我", to=None, before=None, proof=None, **kw):
    conv = dict(id="after", start="2026-11-04T09:00:00.000", end="2026-11-04T09:01:00.000", device="mic")
    candidates = [({"id": "before"}, "old", {"text": task, "owner": owner, "to": to, "at": "2026-11-03T10:00:00.000"})]
    rows = [*before, row(text, speaker, **kw)] if before else [row(text, speaker, **kw)]
    reply = {"todos": [{"kind": kind, "n": 1, "s": f"s{len(rows)}", "reason": "model claims a result"}]}
    if proof:
        reply["todos"][0].update(proof)
    out, _ = todo_auto.judged(conv, rows, candidates, [], reply, "example")
    return out[0]["kind"] if out else None


@pytest.mark.parametrize("text,speaker", [
    ("我已经把定稿发给客户了", "同事"),
    ("我已经把初稿发给同事了", "我"),
    ("我已经把初稿发给客户了", "我"),
    ("定稿在等审核，刚才我把初稿发给客户了", "我"),
    ("我已经答应明天会把定稿发给客户", "我"),
    ("我已经把定稿发给同事了", "我"),
    ("定稿已发给客户", "S1"),
    ("我只是把定稿写完了", "我"),
    ("要不把定稿发给客户？", "我"),
    ("等经理同意后再把定稿发给客户", "我"),
    ("我没把定稿发给客户", "我"),
    ("假如我已经把定稿发给客户了，接下来呢？", "我"),
    ("台词是「我已经把定稿发给客户了」", "我"),
    ("对方说定稿已经发给客户了", "我"),
    ("客户的定稿发了没有？", "我"),
])
def test_no_completion_from_the_wrong_delivery_or_tone(text, speaker):
    assert evaluate("把定稿发给客户", text, speaker=speaker, to="客户") not in {"done", "dropped"}


def test_done_for_one_step_is_not_acceptance():
    quote = "我已经把这份定稿发给客户了"
    assert evaluate("将定稿发送给客户", quote, to="客户") == "done"
    assert evaluate("确认客户验收这份定稿", quote) != "done"
    assert evaluate("发定稿给客户", "客户已经验收定稿了", to="客户") != "done"
    assert evaluate("给客户发送最终版合同", "初版合同我已发给客户", to="客户") != "done"
    assert evaluate("发送发票", "我已经发送邮件了") != "done"


@pytest.mark.parametrize("text", [
    "I haven't sent the final proposal to Alex.",
    "If I sent the final proposal to Alex, would that help?",
    "I will send the final proposal to Alex.",
    "I sent the draft proposal to Alex.",
    "I sent the final proposal to Blake.",
    "They sent the final proposal to Alex.",
    "I may have sent the final proposal to Alex.",
    "I reviewed the final proposal for Alex.",
    "Did I send the final proposal to Alex?",
])
def test_english_scope_and_tone(text):
    assert evaluate("Send the final proposal to Alex", text, to="Alex") != "done"


def test_preserve_explicit_results_without_upgrading_hints():
    assert evaluate("Send the final proposal to Alex", "I sent Alex the final proposal.", to="Alex") == "done"
    assert evaluate("Write the report", "The report is finished.") == "done"
    assert evaluate("发报告", "报告已经发了，没有问题") == "done"
    assert evaluate("给店里回电话", "我昨天给店里回过电话了", to="店里") == "done"
    assert evaluate("订机票", "机票我订好了", speaker="陈", owner="陈") == "done"
    assert evaluate("订机票", "机票我订好了", speaker="S1", owner="S1") != "done"
    assert evaluate("签合同", "合同已经签了", kind="hint") == "hint"
    assert evaluate("给店里回电话", "我给店里回过电话了，背景音乐很响", to="店里", music=1) == "done"
    assert evaluate("订机票", "机票不用订了", kind="dropped") == "dropped"
    assert evaluate("订机票", "机票不用订了", kind="done") != "done"
    assert evaluate("订机票", "机票还没有取消", kind="dropped") != "dropped"
    assert evaluate("订机票", "要不把机票取消了吧", kind="dropped") != "dropped"
    assert evaluate("给店里回电话", "微信聊过了") != "done"


def test_no_unrelated_context_or_mismatched_step_in_a_short_answer():
    question = row("定稿发给客户了吗？", "S1", id="q", start="2026-11-04T09:00:03.000")
    check = lambda s, *context: evaluate("发定稿给客户", s, to="客户", before=context)
    assert check("发了", question) == "done"
    assert check("发了", question, row("照片呢？", "S1", id="other")) != "done"
    assert check("发了", dict(question, text="初稿发给同事了吗？")) != "done"
    assert check("照片已经发了", question) != "done"
    assert check("发了", dict(question, media="media")) != "done"
    assert check("发了", dict(question, text="排练时定稿发给客户了吗？")) != "done"


@pytest.mark.parametrize("flags", [
    {"state": "draft"}, {"media": "broadcast"}, {"dictation": True},
    {"source": "another"}, {"start": "2026-11-01T10:00:00.000"}, {"id": ""},
    {"start": "2026-11-04T09:10:00.000"},
])
def test_only_a_real_later_final_of_this_source_can_resolve(flags):
    assert evaluate("签合同", "合同我已经签了", **flags) not in {"done", "dropped"}


@pytest.mark.parametrize("field", ["ai_spans", "media_spans", "broadcast_spans", "ai_requests"])
def test_do_not_derive_results_from_off_scene_sources(field):
    r = row("合同已经签了")
    interval = {"at": r["start"]} if field == "ai_requests" else {"from": r["start"], "to": r["start"]}
    conv = {"id": "after", "summary": {field: [interval]}}
    cands = [({"id": "before"}, "old", {"owner": "我", "text": "签合同"})]
    found, _ = todo_auto.judged(conv, [r], cands, [], {"todos": [{"n": 1, "kind": "done", "s": 1}]}, "stub")
    assert not found

@pytest.mark.parametrize("task, text, to", [
    ("把定稿发给客户", "同事已经把定稿发给客户了", "客户"),
    ("把定稿发给客户", "定稿已经准备好了，明天发给客户", "客户"),
    ("把定稿发给客户", "客户让我把定稿发给同事了", "客户"),
    ("把定稿发给客户", "客户让我把定稿发给同事了", None),
    ("把定稿发给客户", "我把定稿发给同事了", None),
    ("Send the report to Alex", "I sent the report to Alexander.", None),
    ("把甲项目定稿发给客户", "我已经把乙项目定稿发给客户了", "客户"),
    ("发甲项目的最终版", "乙项目的最终版已经发了", None),
    ("Send the report to Alex", "I sent the report to Alexander.", "Alex"),
    ("Send the report to Alex", "Alex asked me to send the report to Blake.", "Alex"),
    ("Send Project Blue to Alex", "I sent Project Green to Alex.", "Alex"),
])
def test_distinguish_actor_recipient_and_project(task, text, to):
    assert evaluate(task, text, to=to) not in {"done", "dropped"}


def test_only_the_cited_clause_can_support_the_action():
    question = row("报告发了吗？", "同事", id="q", start="2026-11-04T09:00:03.000")
    assert evaluate("发报告", "签了", before=[question]) != "done"
    assert evaluate("发报告", "发了", before=[question]) == "done"
    text = "定稿已发给客户，客户还没有验收"
    assert evaluate("把定稿发给客户", text, to="客户") == "done"
    assert evaluate("客户验收定稿", text) != "done"
    assert evaluate("发报告", "报告已发，等等，其实没发") != "done"
    assert evaluate("把甲项目定稿发给客户", "我已把甲项目定稿发给客户了", to="客户") == "done"


def test_explicit_proof_must_name_the_same_task_and_quote_one_entire_clause():
    text = "定稿已发给客户，客户还没有验收"
    valid = dict(actor="我", recipient="客户", action="发", quote="定稿已发给客户")
    task = "把定稿发给客户"
    assert evaluate(task, text, to="客户", proof=valid) == "done"
    for bad in [dict(actor="别人"), dict(recipient="同事"), dict(action="验收"), dict(quote="已发给客户"),
                dict(quote="定稿已发给客户了"), dict(quote="客户还没有验收"), dict(action=[]), dict(quote=None)]:
        assert evaluate(task, text, to="客户", proof=valid | bad) != "done"

def test_elliptical_reply_cannot_choose_between_two_recipients():
    rows = [row("报告呢？", "同事", id="q", start="2026-11-04T09:00:03.000"), row("发了")]
    cands = [({"id": "before"}, who, {"owner": "我", "text": "发报告", "to": who}) for who in ("甲", "乙")]
    reply = {"todos": [{"n": 1, "kind": "done", "s": 2}]}
    result, _ = todo_auto.judged({"id": "current"}, rows, cands, [], reply, "stub")
    assert result[0]["kind"] == "seen"
