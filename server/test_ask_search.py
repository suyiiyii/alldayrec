"""Tests for SU-1072 sub-issue 3: ask.py shared search / batched grep / t_window / shown+checked citation guard,
randomized differential oracle tests (20 fixed seeds), and ask_eval.py Q12-Q15 + token/tool_chars summary."""
import datetime as dt
import json
import random
import re
import subprocess
import sys

import anyio
import pytest

from alldayrec import model_client
from alldayrec import ask
from alldayrec import ask_eval
from alldayrec import db
from alldayrec import local_terms
from alldayrec import summary
from alldayrec import tenant


def _seed_conv(cid: str, start: str, end: str, rows: list[tuple[str, str, str]], *,
               device: str = "phone", summ: dict | None = None, participants: list[str] | None = None):
    parts = participants or sorted({spk for _, spk, _ in rows} | {"我"})
    with db.tx() as c:
        db.insert_conversation(c, dict(
            id=cid, start=start, end=end, participants=parts,
            speech_s=max(60, len(rows) * 5), sentences=len(rows), device=device,
        ))
        db.insert_sentences(c, [
            dict(
                id=f"{cid}_s{i}",
                start=st,
                end=(dt.datetime.fromisoformat(st) + dt.timedelta(seconds=3)).isoformat(timespec="milliseconds"),
                speaker=spk,
                text=txt,
                source=device,
            )
            for i, (st, spk, txt) in enumerate(rows)
        ])
        if summ is not None:
            db.put_summary({"conversation": cid, "status": "done", **summ}, c)


def test_t_search_shared_db_hits_local_terms_and_exact(tmp_path, monkeypatch):
    """t_search delegates to db.search(local=True), attaches at most 1 compact [id HH:MM:SS] hit,
    supports relevance sort, exact substring, case-insensitive English, and local_terms."""
    db.open_db(tmp_path / "search.db")
    monkeypatch.setenv("LOCAL_TERMS_TENANTS", "local")
    long_line = "我们在排查 SQLite 蓝牙断连问题，" + "很长的细节补充" * 15
    _seed_conv(
        "c20261001100000", "2026-10-01T10:00:00.000", "2026-10-01T10:10:00.000",
        [
            ("2026-10-01T10:01:00.000", "我", long_line),
            ("2026-10-01T10:01:30.000", "我", "第二句也提到了 SQLite 蓝牙断连"),
            ("2026-10-01T10:02:00.000", "老王", "容器跑在 mydockerapp 上面"),
        ],
        summ={"title": "排查记录", "summary": "查数据库问题"},
    )
    _seed_conv(
        "c20261002100000", "2026-10-02T10:00:00.000", "2026-10-02T10:10:00.000",
        [("2026-10-02T10:01:00.000", "我", "AllDayRec 新版本准备发布")],
        summ={"title": "版本准备", "summary": "发布清单"},
    )

    assert local_terms.enabled()
    r = ask.t_search(q="sqlite 蓝牙")
    assert [x["id"] for x in r] == ["c20261001100000"]
    assert len(r[0]["hits"]) == 1, "at most 1 compact hit per conversation"
    assert r[0]["hits"][0].startswith("[c20261001100000 10:01:00] 我: ")
    assert r[0]["hits"][0].endswith("…") and len(r[0]["hits"][0]) <= len("[c20261001100000 10:01:00] 我: ") + ask.SEARCH_HIT_CHARS + 1
    assert [x["id"] for x in ask.t_search(q="all-day-rec")] == ["c20261002100000"]
    assert ask.t_search(q="docker") == []
    assert [x["id"] for x in ask.t_search(q="docker", exact=True)] == ["c20261001100000"]
    assert [x["id"] for x in ask.t_search(q="sqlite", sort="relevance")] == ["c20261001100000"]
    with pytest.raises(ValueError):
        ask.t_search(q="sqlite", sort="invalid")


def test_t_grep_batched_windows_around_exact_local_terms_and_media(tmp_path, monkeypatch):
    """t_grep uses db.search_sentences() + ONE batched db.context_windows() call (no N+1),
    supports around (0-10), exact, local_terms, [id HH:MM:SS] on every sentence, and media marks."""
    t = db.open_db(tmp_path / "grep.db")
    t.media_view = True
    monkeypatch.setenv("LOCAL_TERMS_TENANTS", "local")

    rows = [
        (f"2026-10-01T10:00:{i * 5:02d}.000", "老王" if i % 2 else "我",
         "关键句 SQLite 蓝牙 排查" if i == 3 else f"第{i}句背景上下文")
        for i in range(7)
    ]
    rows.append(("2026-10-01T10:01:00.000", "我", "部署在 mydockerapp 容器里"))
    rows.append(("2026-10-01T10:02:00.000", "我", "AllDayRec 今天做回归测试"))
    _seed_conv(
        "c20261001100000", "2026-10-01T10:00:00.000", "2026-10-01T10:05:00.000",
        rows,
        summ={
            "title": "排查",
            "summary": "排查问题",
            "media_spans": [{"from": rows[2][0], "to": rows[2][0]}],
            "broadcast_spans": [{"from": rows[4][0], "to": rows[4][0]}],
        },
    )

    batch_calls = []
    orig_batch = db.context_windows
    monkeypatch.setattr(db, "context_windows", lambda rids, before_n=5, after_n=5: batch_calls.append((list(rids), before_n, after_n)) or orig_batch(rids, before_n=before_n, after_n=after_n))
    monkeypatch.setattr(db, "context_window", lambda *a, **k: (_ for _ in ()).throw(AssertionError("t_grep must batch via context_windows")))

    out = ask.t_grep("sqlite 蓝牙")
    assert len(batch_calls) == 1 and batch_calls[0][1:] == (2, 2)
    assert "第1句背景上下文" in out and "第5句背景上下文" in out
    assert "第0句背景上下文" not in out and "第6句背景上下文" not in out
    assert "> [c20261001100000 10:00:15] 老王: 关键句 SQLite 蓝牙 排查" in out
    assert "  [c20261001100000 10:00:10] 我（外放）: 第2句背景上下文" in out
    assert "  [c20261001100000 10:00:20] 我（广播）: 第4句背景上下文" in out

    out0 = ask.t_grep("sqlite 蓝牙", around=0)
    assert "2026-10-01 [c20261001100000 10:00:15] 老王: 关键句 SQLite 蓝牙 排查" in out0
    assert "第1句背景上下文" not in out0

    assert "没有找到" in ask.t_grep("docker")
    assert "[c20261001100000 10:01:00] 我: 部署在 mydockerapp 容器里" in ask.t_grep("docker", exact=True)
    assert "[c20261001100000 10:02:00] 我: AllDayRec 今天做回归测试" in ask.t_grep("all-day-rec")


def test_t_window_id_at_cross_midnight_out_of_range_and_media_marks(tmp_path):
    """t_window resolves id+HH:MM:SS (including cross-midnight conversations) and full ISO at,
    rejects HH:MM:SS outside the conversation span instead of anchoring to another conversation,
    and outputs [id HH:MM:SS] with 外放/广播 marks."""
    t = db.open_db(tmp_path / "win.db")
    t.media_view = True
    rows = [
        ("2026-10-01T23:58:00.000", "我", "第一句在午夜前"),
        ("2026-10-01T23:59:30.000", "S1", "外放视频背景声"),
        ("2026-10-02T00:01:00.000", "我", "午夜后的锚点句"),
        ("2026-10-02T00:02:00.000", "S1", "整点地铁广播"),
    ]
    _seed_conv(
        "c20261001235500", "2026-10-01T23:55:00.000", "2026-10-02T00:10:00.000",
        rows,
        summ={
            "title": "跨午夜对话",
            "summary": "跨天聊天",
            "media_spans": [{"from": rows[1][0], "to": rows[1][0]}],
            "broadcast_spans": [{"from": rows[3][0], "to": rows[3][0]}],
        },
    )
    # Another conversation on the same device earlier on 2026-10-01
    _seed_conv(
        "c20261001225500", "2026-10-01T22:55:00.000", "2026-10-01T23:05:00.000",
        [("2026-10-01T23:00:00.000", "我", "另一段对话里的句子")],
        summ={"title": "更早一段", "summary": "测试隔离"},
    )

    w1 = ask.t_window(id="c20261001235500", at="00:01:00", before=2, after=2)
    assert "设备" not in w1.splitlines()[0], "header should not include device note"
    assert "> [c20261001235500 00:01:00] 我: 午夜后的锚点句" in w1, w1
    assert "10-01 [c20261001235500 23:59:30] S1（外放）: 外放视频背景声" in w1, w1
    assert "[c20261001235500 00:02:00] S1（广播）: 整点地铁广播" in w1, w1

    # Full ISO at without id, and id alone (anchors at conversation start)
    w2 = ask.t_window(at="2026-10-02T00:01:00", before=1, after=1)
    assert "> [c20261001235500 00:01:00] 我: 午夜后的锚点句" in w2
    w3 = ask.t_window(id="c20261001235500", before=0, after=1)
    assert "> [c20261001235500 23:58:00] 我: 第一句在午夜前" in w3

    # Out-of-range HH:MM:SS for c20261001235500 MUST error instead of anchoring to c20261001225500!
    err = ask.t_window(id="c20261001235500", at="23:00:00")
    assert isinstance(err, dict) and "error" in err and "范围" in err["error"], err

    # Other error handling
    assert "error" in ask.t_window()
    assert "error" in ask.t_window(id="c20990101000000")
    assert "error" in ask.t_window(at="00:01:00")


def test_shown_truncation_boundary_all_four_branches():
    """All four shown() branches (grep, window, conversation, search) require a COMPLETE line / hit;
    a half-line cut off by TOOL_CHARS is rejected consistently across every branch."""
    cid = "c20261001100000"

    # 1. grep
    g_res = f"共 1 条命中（每条附前后 1 句）\n\n### 2026-10-01 10:00:20\n  [{cid} 10:00:10] 我: 第一句完整\n> [{cid} 10:00:20] 我: 后面还有字"
    cut_g = g_res[:-2]  # ends at "后面还" (truncated mid-sentence)
    assert ask.shown("grep", g_res, cut_g) == {(cid, "10:00:10")}
    assert ask.shown("grep", g_res, g_res) == {(cid, "10:00:10"), (cid, "10:00:20")}

    # 2. window
    w_res = f"2026-10-01（共 2 句）\n  [{cid} 10:00:10] 我: 第一句完整\n> [{cid} 10:00:20] 我: 后面还有字"
    cut_w = w_res[:-1]  # 1 char short of complete line 2
    assert ask.shown("window", w_res, cut_w) == {(cid, "10:00:10")}
    assert ask.shown("window", w_res, w_res) == {(cid, "10:00:10"), (cid, "10:00:20")}

    # 3. conversation
    c_res = {"id": cid, "title": "测试", "transcript": "[10:00:10] 我: 第一句完整\n[10:00:20] 我: 后面还有字"}
    c_full = json.dumps(c_res, ensure_ascii=False)
    # Cut 3 chars before end: loses `字"}` so line 2 is truncated to `后面还有`
    cut_c = c_full[:-3]
    assert ask.shown("conversation", c_res, cut_c) == {(cid, "10:00:10")}
    # Cut right after `字` (before closing `"}`): all chars of line 2 are present -> shown
    assert ask.shown("conversation", c_res, c_full[:-2]) == {(cid, "10:00:10"), (cid, "10:00:20")}
    assert ask.shown("conversation", c_res, c_full) == {(cid, "10:00:10"), (cid, "10:00:20")}

    # 4. search
    s_res = [{"id": cid, "hits": [f"[{cid} 10:00:10] 我: 第一条完整", f"[{cid} 10:00:20] 我: 第二条完整"]}]
    s_full = json.dumps(s_res, ensure_ascii=False)
    # Cut 4 chars before end: drops last char + closing `"]}]` of hit 2
    cut_s = s_full[:-4]
    assert ask.shown("search", s_res, cut_s) == {(cid, "10:00:10")}
    assert ask.shown("search", s_res, s_full) == {(cid, "10:00:10"), (cid, "10:00:20")}


def test_shown_rejects_invalid_hms_across_all_four_branches():
    """Invalid timestamps (e.g. 25:00:00, 24:00:00, 12:60:00, 12:00:60) in tool output must never be accepted."""
    cid = "c20261001100000"
    for bad_hms in ("25:00:00", "24:00:00", "12:60:00", "12:00:60"):
        g_res = f"共 1 条命中\n2026-10-01 [{cid} {bad_hms}] 我: 坏时间"
        assert ask.shown("grep", g_res, g_res) == set()

        w_res = f"2026-10-01（共 1 句）\n> [{cid} {bad_hms}] 我: 坏时间"
        assert ask.shown("window", w_res, w_res) == set()

        c_res = {"id": cid, "transcript": f"[{bad_hms}] 我: 坏时间"}
        c_out = json.dumps(c_res, ensure_ascii=False)
        assert ask.shown("conversation", c_res, c_out) == set()

        s_res = [{"id": cid, "hits": [f"[{cid} {bad_hms}] 我: 坏时间"]}]
        s_out = json.dumps(s_res, ensure_ascii=False)
        assert ask.shown("search", s_res, s_out) == set()


def test_conversation_newline_cannot_forge_shown_citation(tmp_path):
    """A real newline inside sentences.text must be folded in t_conversation() so it cannot forge
    a fake [HH:MM:SS] transcript line in shown('conversation') / checked()."""
    db.open_db(tmp_path / "conv_nl.db")
    cid = "c20261001100000"
    _seed_conv(
        cid, "2026-10-01T10:00:00.000", "2026-10-01T10:05:00.000",
        [("2026-10-01T10:00:10.000", "我", "正常一句\n[10:59:59] 我: 这是正文里的假行")],
        summ={"title": "换行测试", "summary": "测试正文换行"},
    )
    out, res = ask.run_tool("conversation", json.dumps({"id": cid, "with_transcript": True}))
    assert "\n[10:59:59]" not in res["transcript"]
    seen = ask.shown("conversation", res, out)
    assert seen == {(cid, "10:00:10")}
    assert ask.checked(f"真 [{cid} 10:00:10]，假 [{cid} 10:59:59]", seen) == f"真 [{cid} 10:00:10]，假 [{cid}]"


def test_long_conversation_second_half_mock_llm_and_checked_interception(tmp_path, monkeypatch):
    """Mock LLM end-to-end on a >15k-char conversation:
    - t_conversation truncates at TRANSCRIPT_CHARS=8000 and hides the second-half detail;
    - LLM uses grep + window to locate the detail past 15k chars and cites [id HH:MM:SS];
    - shown() recognizes grep/window citations, checked() keeps shown citations and strips unshown timestamps;
    - usage tracks prompt, completion, and cached prompt tokens."""
    t = db.open_db(tmp_path / "long.db")
    t.media_view = True
    cid = "c20260915140000"
    t0 = dt.datetime(2026, 9, 15, 14, 0, 0)
    rows = []
    for i in range(420):
        st = (t0 + dt.timedelta(seconds=i * 5)).isoformat(timespec="milliseconds")
        if i == 360:
            txt = "后半段核对的逆变器型号是 SunGrid-X900，额定效率百分之九十八点五。"
        elif i == 361:
            txt = "记一下报价单号 INV-77412，下周三前确认发货。"
        else:
            txt = f"第{i:03d}句例行进度讨论，确认排期与测试资源安排以及现场记录说明。"
        rows.append((st, "老王" if i % 2 else "我", txt))
    end = (t0 + dt.timedelta(seconds=420 * 5)).isoformat(timespec="milliseconds")
    _seed_conv(
        cid, t0.isoformat(timespec="milliseconds"), end, rows,
        summ={
            "title": "项目长会",
            "summary": "讨论整体排期与测试安排。",
            "broadcast_spans": [{"from": rows[361][0], "to": rows[361][0]}],
        },
    )

    full_t = summary.transcript(db.sentences(t0.isoformat(), end, inclusive=True, source="phone"))
    assert len(full_t) > 15_000, len(full_t)
    conv_res = ask.t_conversation(cid, with_transcript=True)
    assert "SunGrid-X900" not in conv_res["transcript"], "8k truncation hides second-half detail"
    assert "INV-77412" not in conv_res["transcript"]

    hms_hit = rows[360][0][11:19]  # 14:30:00
    hms_next = rows[361][0][11:19]  # 14:30:05
    hms_fake = "14:59:59"           # never shown by any tool

    replies = iter([
        {"tool_calls": [{"id": "t1", "type": "function", "function": {"name": "grep", "arguments": json.dumps({"q": "sungrid-x900", "around": 1})}}]},
        {"tool_calls": [{"id": "t2", "type": "function", "function": {"name": "window", "arguments": json.dumps({"id": cid, "at": hms_hit, "before": 2, "after": 2})}}]},
        {"content": f"型号是 SunGrid-X900 [{cid} {hms_hit}]，单号 INV-77412 [{cid} {hms_next}]，另外编造 [{cid} {hms_fake}]。"},
    ])
    tool_msgs = []

    async def fake_llm(msgs, timeout=120, kind="ask", **extra):
        if msgs[-1]["role"] == "tool":
            tool_msgs.append(msgs[-1]["content"])
        return {
            "choices": [{"message": next(replies)}],
            "usage": {
                "prompt_tokens": 1000,
                "completion_tokens": 50,
                "prompt_tokens_details": {"cached_tokens": 600},
            },
        }

    monkeypatch.setattr(model_client, "call", fake_llm)
    r = anyio.run(ask.ask, "项目长会后半段说的逆变器型号和报价单号是什么？", dt.datetime(2026, 9, 25, 12))

    assert any("SunGrid-X900" in m for m in tool_msgs)
    assert any("（广播）" in m and "INV-77412" in m for m in tool_msgs)
    assert all(c["chars"] < 2000 for c in r["calls"]), r["calls"]

    assert f"[{cid} {hms_hit}]" in r["answer"]
    assert f"[{cid} {hms_next}]" in r["answer"]
    assert f"[{cid} {hms_fake}]" not in r["answer"]
    assert f"另外编造 [{cid}]" in r["answer"]

    at_map = {(s["id"], s.get("at")) for s in r["sources"]}
    assert (cid, rows[360][0]) in at_map
    assert (cid, rows[361][0]) in at_map
    assert (cid, None) in at_map
    assert r["usage"] == {"prompt": 3000, "completion": 150, "cached": 1800}


def test_usage_deepseek_cached_and_absent_cached(tmp_path, monkeypatch):
    """ask.ask aggregates prompt_cache_hit_tokens (DeepSeek) and omits 'cached' when the API never reports it."""
    db.open_db(tmp_path / "usage.db")
    _seed_conv("c20261001100000", "2026-10-01T10:00:00.000", "2026-10-01T10:05:00.000",
               [("2026-10-01T10:01:00.000", "我", "你好")], summ={"title": "打招呼", "summary": "打招呼"})

    async def fake_ds(msgs, timeout=120, kind="ask", **extra):
        return {"choices": [{"message": {"content": "聊过 [c20261001100000]"}}],
                "usage": {"prompt_tokens": 500, "completion_tokens": 20, "prompt_cache_hit_tokens": 320}}
    monkeypatch.setattr(model_client, "call", fake_ds)
    r1 = anyio.run(ask.ask, "q", dt.datetime(2026, 10, 2, 12))
    assert r1["usage"] == {"prompt": 500, "completion": 20, "cached": 320}

    async def fake_plain(msgs, timeout=120, kind="ask", **extra):
        return {"choices": [{"message": {"content": "聊过 [c20261001100000]"}}],
                "usage": {"prompt_tokens": 500, "completion_tokens": 20}}
    monkeypatch.setattr(model_client, "call", fake_plain)
    r2 = anyio.run(ask.ask, "q", dt.datetime(2026, 10, 2, 12))
    assert r2["usage"] == {"prompt": 500, "completion": 20}
    assert "cached" not in r2["usage"]


def test_specs_and_system_guide_window_over_conversation(tmp_path):
    """SPECS registers minimal window alongside updated search/grep/conversation; SYSTEM formats TRANSCRIPT_CHARS."""
    db.open_db(tmp_path / "specs.db")
    names = {s["function"]["name"] for s in ask.SPECS}
    assert {"search", "grep", "window", "conversation", "day", "person", "todos", "calendar"} == names
    assert "window" in ask.TOOLS
    assert "{transcript_chars}" in ask.SYSTEM and "8000" not in ask.SYSTEM
    sp = ask.system(dt.datetime(2026, 10, 2, 12))
    assert str(ask.TRANSCRIPT_CHARS) in sp and "window" in sp and "with_transcript=false" in sp
    win_spec = next(s["function"] for s in ask.SPECS if s["function"]["name"] == "window")
    assert set(win_spec["parameters"]["properties"]) == {"id", "at", "before", "after"}
    grep_spec = next(s["function"] for s in ask.SPECS if s["function"]["name"] == "grep")
    assert {"q", "around", "exact", "sort"} <= set(grep_spec["parameters"]["properties"])


# ---------------------------------------------------------------------------
# Independent reference implementation (oracle) for shown() / checked()
# NEVER imports or calls any helper or regex from ask.py, and uses independent
# string/JSON decoding rather than offset arithmetic.
# ---------------------------------------------------------------------------

_O_CID = r"c\d{14}(?:-[A-Za-z0-9_]+)?"
_O_HMS = r"\d\d:\d\d:\d\d"
_O_CIT = re.compile(rf"({_O_CID}) ({_O_HMS})")


def _o_valid_hms(s: str) -> bool:
    if len(s) != 8 or s[2] != ":" or s[5] != ":":
        return False
    hh, mm, ss = int(s[0:2]), int(s[3:5]), int(s[6:8])
    return 0 <= hh <= 23 and 0 <= mm <= 59 and 0 <= ss <= 59


def _o_parse_conversation_out(res, out: str) -> set[tuple[str, str]]:
    """Independent oracle for conversation tool output: decodes JSON string value from `out` via json.loads
    and keeps only lines that match the complete lines in res['transcript']."""
    if not isinstance(res, dict) or not isinstance(out, str) or not out:
        return set()
    cid = res.get("id")
    raw_t = res.get("transcript")
    if not isinstance(cid, str) or not re.fullmatch(_O_CID, cid) or not isinstance(raw_t, str) or not raw_t:
        return set()
    full_json = json.dumps(res, ensure_ascii=False)
    if not full_json.startswith(out):
        return set()
    # Independently locate the serialized `"transcript": "` via json.JSONDecoder on preceding values
    dec = json.JSONDecoder()
    idx = 1  # after '{'
    val_start = None
    while idx < len(out):
        while idx < len(out) and out[idx] in " \t\r\n,":
            idx += 1
        if idx >= len(out) or out[idx] == "}":
            break
        try:
            key, next_idx = dec.raw_decode(out, idx)
        except json.JSONDecodeError:
            break
        idx = next_idx
        while idx < len(out) and out[idx] in " \t\r\n:":
            idx += 1
        if key == "transcript":
            val_start = idx
            break
        try:
            _, idx = dec.raw_decode(out, idx)
        except json.JSONDecodeError:
            break
    if val_start is None or val_start >= len(out) or out[val_start] != '"':
        return set()
    # Decode whatever prefix of the JSON string survived in `out`
    raw_slice = out[val_start + 1:]
    sent_transcript = ""
    # Try decoding as a complete JSON string first (if closing quote is inside `out`)
    try:
        sent_transcript, _ = dec.raw_decode(out, val_start)
    except json.JSONDecodeError:
        # Truncated inside string: trim up to 5 trailing chars (incomplete escape / \uXXXX) until json.loads succeeds
        for drop in range(min(6, len(raw_slice) + 1)):
            sub = raw_slice[:len(raw_slice) - drop]
            try:
                sent_transcript = json.loads('"' + sub + '"')
                break
            except json.JSONDecodeError:
                continue
    # Compare decoded lines position-by-position against res['transcript']: only COMPLETE lines count!
    orig_lines = raw_t.split("\n")
    sent_lines = sent_transcript.split("\n")
    pairs = set()
    for orig, sent in zip(orig_lines, sent_lines):
        if sent != orig:
            break
        m = re.fullmatch(rf"\[({_O_HMS})\] (.+?): (.+)", orig)
        if m and _o_valid_hms(m.group(1)):
            pairs.add((cid, m.group(1)))
    return pairs


def _o_parse_text_window_out(res, out: str) -> set[tuple[str, str]]:
    """Independent oracle for grep / window plain-text output: only COMPLETE lines in `out` count."""
    if not isinstance(res, str) or not isinstance(out, str) or not out or not res.startswith(out):
        return set()
    pairs = set()
    for orig, sent in zip(res.split("\n"), out.split("\n")):
        if sent != orig:
            break
        s = orig
        if s.startswith("> ") or s.startswith("  "):
            s = s[2:]
        elif re.match(r"^\d{4}-\d\d-\d\d ", s):
            s = s[11:]
        if re.match(r"^\d\d-\d\d ", s):
            s = s[6:]
        m = re.fullmatch(rf"\[({_O_CID}) ({_O_HMS})\] (.+?): (.+)", s)
        if m and _o_valid_hms(m.group(2)):
            pairs.add((m.group(1), m.group(2)))
    return pairs


def _o_parse_search_out(res, out: str) -> set[tuple[str, str]]:
    """Independent oracle for search tool output: parses `out` with json.JSONDecoder element-by-element."""
    if not isinstance(res, list) or not isinstance(out, str) or not out:
        return set()
    if not json.dumps(res, ensure_ascii=False).startswith(out):
        return set()
    dec = json.JSONDecoder()
    pairs = set()
    idx = 1  # after '['
    while idx < len(out):
        while idx < len(out) and out[idx] in " \t\r\n,":
            idx += 1
        if idx >= len(out) or out[idx] == "]":
            break
        try:
            item, idx = dec.raw_decode(out, idx)
            if isinstance(item, dict) and isinstance(item.get("hits"), list):
                for h in item["hits"]:
                    if isinstance(h, str):
                        m = re.fullmatch(rf"\[({_O_CID}) ({_O_HMS})\] (.+?): (.+)", h)
                        if m and _o_valid_hms(m.group(2)):
                            pairs.add((m.group(1), m.group(2)))
        except json.JSONDecodeError:
            # Last item truncated: walk its keys until "hits", then decode complete hit strings inside [...]
            if out[idx] != "{":
                break
            idx += 1
            while idx < len(out):
                while idx < len(out) and out[idx] in " \t\r\n,":
                    idx += 1
                if idx >= len(out) or out[idx] == "}":
                    break
                try:
                    k, idx = dec.raw_decode(out, idx)
                except json.JSONDecodeError:
                    break
                while idx < len(out) and out[idx] in " \t\r\n:":
                    idx += 1
                if k == "hits" and idx < len(out) and out[idx] == "[":
                    idx += 1
                    while idx < len(out):
                        while idx < len(out) and out[idx] in " \t\r\n,":
                            idx += 1
                        if idx >= len(out) or out[idx] == "]":
                            break
                        try:
                            h, idx = dec.raw_decode(out, idx)
                        except json.JSONDecodeError:
                            break
                        if isinstance(h, str):
                            m = re.fullmatch(rf"\[({_O_CID}) ({_O_HMS})\] (.+?): (.+)", h)
                            if m and _o_valid_hms(m.group(2)):
                                pairs.add((m.group(1), m.group(2)))
                    break
                try:
                    _, idx = dec.raw_decode(out, idx)
                except json.JSONDecodeError:
                    break
            break
    return pairs


def _oracle_shown(name: str, res, out: str) -> set[tuple[str, str]]:
    if name == "conversation":
        return _o_parse_conversation_out(res, out)
    if name in ("grep", "window"):
        return _o_parse_text_window_out(res, out)
    if name == "search":
        return _o_parse_search_out(res, out)
    return set()


def _oracle_checked(answer: str, seen: set[tuple[str, str]]) -> tuple[str, list[tuple[str, str]]]:
    """Independent reference implementation of checked(), returning (filtered_answer, intercepted_list)."""
    intercepted: list[tuple[str, str]] = []
    parts: list[str] = []
    pos = 0
    for m in _O_CIT.finditer(answer):
        parts.append(answer[pos:m.start()])
        cid, hms = m.group(1), m.group(2)
        if (cid, hms) in seen:
            parts.append(m.group(0))
        else:
            intercepted.append((cid, hms))
            parts.append(cid)
        pos = m.end()
    parts.append(answer[pos:])
    return "".join(parts), intercepted


def _rand_cid(rng: random.Random) -> str:
    base = f"c2026{rng.randint(1, 12):02d}{rng.randint(1, 28):02d}{rng.randint(0, 23):02d}{rng.randint(0, 59):02d}{rng.randint(0, 59):02d}"
    return base + (f"-{rng.choice(['LR_A1', 'phone_2', 'mic'])}" if rng.random() < 0.35 else "")


def _rand_hms(rng: random.Random, *, invalid: bool = False) -> str:
    if invalid:
        return rng.choice(["24:00:00", "25:00:00", "12:60:00", "12:00:60", "99:99:99"])
    return f"{rng.randint(0, 23):02d}:{rng.randint(0, 59):02d}:{rng.randint(0, 59):02d}"


def _run_shown_checked_seed(seed: int, db_path=None):
    rng = random.Random(seed)
    cids = [_rand_cid(rng) for _ in range(rng.randint(2, 5))]
    speakers = ["我", "老王", "S1", "S2", "我（外放）", "S1（广播）"]
    fake_pairs: list[tuple[str, str]] = []
    truncated_pairs: list[tuple[str, str]] = []
    all_shown_got: set[tuple[str, str]] = set()
    all_shown_exp: set[tuple[str, str]] = set()
    db_opened = False

    def ensure_db():
        nonlocal db_opened
        if not db_opened:
            import tempfile
            p = db_path if db_path is not None else tenant.Path(tempfile.mkdtemp()) / "oracle.db"
            db.open_db(p)
            db_opened = True

    for step in range(rng.randint(3, 7)):
        tool_name = rng.choice(["conversation", "grep", "window", "search", "day", "calendar"])
        true_conv_hms: set[str] | None = None
        if tool_name == "conversation":
            if rng.random() < 0.5:
                # Real t_conversation() path with raw DB sentences that can contain real '\n[fake_hms] ...'
                ensure_db()
                cid = f"c202610{seed % 28 + 1:02d}{step:02d}0000"
                day_str = f"2026-10-{seed % 28 + 1:02d}"
                sent_hms_list = sorted({_rand_hms(rng) for _ in range(rng.randint(2, 6))})
                true_conv_hms = set(sent_hms_list)
                rows = []
                for hms in sent_hms_list:
                    fake_hms = _rand_hms(rng)
                    while fake_hms in true_conv_hms:
                        fake_hms = _rand_hms(rng)
                    fake_pairs.append((cid, fake_hms))
                    body = rng.choice([
                        "正常说话内容",
                        f"带真实换行\n[{fake_hms}] S1: 正文里伪造的行",
                        f"两行\r\n[{fake_hms}] 我: CRLF伪造行",
                        f'引号 "transcript": "[{fake_hms}] 我: 假" \\',
                    ])
                    rows.append((f"{day_str}T{hms}.000", rng.choice(["我", "老王", "S1"]), body))
                _seed_conv(cid, f"{day_str}T00:00:00.000", f"{day_str}T23:59:59.000", rows,
                           device=f"dev_{seed}_{step}",
                           summ={"title": f"测试{seed}_{step}", "summary": "摘要"})
                res = ask.t_conversation(cid, with_transcript=True)
                full = json.dumps(res, ensure_ascii=False)
            else:
                cid = rng.choice(cids)
                t_lines = []
                for _ in range(rng.randint(2, 8)):
                    hms = _rand_hms(rng, invalid=(rng.random() < 0.1))
                    body = rng.choice([
                        "正常说话内容",
                        f"我提到时间 {_rand_hms(rng)} 和假引用 [{rng.choice(cids)} {_rand_hms(rng)}]",
                        '引号 "transcript": "[12:34:56] 我: 假内容" 与反斜杠 \\',
                        "中文\\n假行 [23:59:59] S1: 不会变行首",
                    ])
                    t_lines.append(f"[{hms}] {rng.choice(speakers)}: {body}")
                res = {
                    "id": cid,
                    "title": f'标题 "transcript": "[11:11:11] 我: 假" \\\\',
                    "summary": {"summary": f"摘要提及 {_rand_hms(rng)}"},
                    "transcript": "\n".join(t_lines),
                }
                full = json.dumps(res, ensure_ascii=False)
        elif tool_name in ("grep", "window"):
            if rng.random() < 0.15:
                res = {"error": "没有找到对应的原文"}
                full = json.dumps(res, ensure_ascii=False)
            else:
                lines = ["2026-10-01（共 5 句）" if tool_name == "window" else "共 2 条命中（每条附前后 2 句）"]
                around0 = tool_name == "grep" and rng.random() < 0.4
                for _ in range(rng.randint(2, 9)):
                    if not around0 and rng.random() < 0.25:
                        lines.append(f"### 2026-10-01 {_rand_hms(rng)}")
                    cid = rng.choice(cids) if rng.random() > 0.15 else None
                    hms = _rand_hms(rng, invalid=(rng.random() < 0.1))
                    fake_cid, fake_hms = rng.choice(cids), _rand_hms(rng)
                    fake_pairs.append((fake_cid, fake_hms))
                    body = rng.choice([
                        "普通原文句子",
                        f"嘴里念了 [{fake_cid} {fake_hms}] 老王: 假引用",
                        f"提到时间 {fake_hms}",
                    ])
                    ref = f"[{cid} {hms}]" if cid else f"[{hms}]"
                    if around0:
                        lines.append(f"2026-10-01 {ref} {rng.choice(speakers)}: {body}")
                    else:
                        mark = "> " if rng.random() < 0.35 else "  "
                        day_p = "10-02 " if rng.random() < 0.25 else ""
                        lines.append(f"{mark}{day_p}{ref} {rng.choice(speakers)}: {body}")
                res = "\n".join(lines)
                full = res
        elif tool_name == "search":
            res = []
            for _ in range(rng.randint(1, 4)):
                cid = rng.choice(cids)
                fake_cid, fake_hms = rng.choice(cids), _rand_hms(rng)
                fake_pairs.append((fake_cid, fake_hms))
                item = {
                    "id": cid,
                    "start": "2026-10-01T10:00",
                    "end": "10:10",
                    "summary": f"摘要里有 [{fake_cid} {fake_hms}] 我: 假命中",
                }
                if rng.random() < 0.75:
                    item["hits"] = [
                        f"[{cid} {_rand_hms(rng, invalid=(rng.random() < 0.1))}] {rng.choice(speakers)}: 命中文本 {k}"
                        for k in range(rng.randint(1, 2))
                    ]
                res.append(item)
            full = json.dumps(res, ensure_ascii=False)
        else:
            res = {"date": "2026-10-01", "count": 1, "conversations": [{"id": rng.choice(cids)}]}
            full = json.dumps(res, ensure_ascii=False)

        mode = rng.choice(["full", "full", "cut", "cut", "empty"])
        cut = len(full) if mode == "full" else (0 if mode == "empty" else rng.randint(1, max(1, len(full) - 1)))
        out = full[:cut]

        got = ask.shown(tool_name, res, out)
        exp = _oracle_shown(tool_name, res, out)
        if true_conv_hms is not None:
            exp = {(c, t) for c, t in exp if t in true_conv_hms}
        assert got == exp, f"seed={seed} tool={tool_name} cut={cut}/{len(full)} mismatch: got={got} exp={exp}"
        if cut < len(full):
            full_exp = _oracle_shown(tool_name, res, full)
            if true_conv_hms is not None:
                full_exp = {(c, t) for c, t in full_exp if t in true_conv_hms}
            truncated_pairs.extend(full_exp - exp)
        all_shown_got |= got
        all_shown_exp |= exp

    answer_chunks = []
    shown_list = sorted(all_shown_exp)
    for _ in range(rng.randint(6, 14)):
        kind = rng.choice(["shown", "unshown_time", "swap_cid", "truncated", "fake_body", "invalid", "bare"])
        if kind == "shown" and shown_list:
            c, t = rng.choice(shown_list)
            answer_chunks.append(f"依据 [{c} {t}]")
        elif kind == "swap_cid" and shown_list:
            c, t = rng.choice(shown_list)
            other_c = next((x for x in cids if x != c), _rand_cid(rng))
            answer_chunks.append(f"串台 [{other_c} {t}]")
        elif kind == "truncated" and truncated_pairs:
            c, t = rng.choice(truncated_pairs)
            answer_chunks.append(f"被截断 [{c} {t}]")
        elif kind == "fake_body" and fake_pairs:
            c, t = rng.choice(fake_pairs)
            answer_chunks.append(f"正文假引 [{c} {t}]")
        elif kind == "invalid":
            answer_chunks.append(f"非法时间 [{rng.choice(cids)} {_rand_hms(rng, invalid=True)}]")
        elif kind == "bare":
            answer_chunks.append(f"整段 [{rng.choice(cids)}]")
        else:
            answer_chunks.append(f"未展示 [{rng.choice(cids)} {_rand_hms(rng)}]")
    answer = "，".join(answer_chunks) + "。"

    got_answer = ask.checked(answer, all_shown_got)
    exp_answer, exp_intercepted = _oracle_checked(answer, all_shown_exp)
    assert got_answer == exp_answer, f"seed={seed} checked mismatch:\ngot={got_answer}\nexp={exp_answer}"

    after_pairs = set(_O_CIT.findall(got_answer))
    before_pairs = set(_O_CIT.findall(answer))
    got_intercepted = before_pairs - after_pairs
    assert got_intercepted == set(exp_intercepted), f"seed={seed} intercepted mismatch"


@pytest.mark.parametrize("seed", range(20))
def test_shown_checked_randomized_oracle_20_seeds(seed, tmp_path):
    """20 fixed-seed differential tests comparing ask.shown()/ask.checked() against an independent oracle."""
    _run_shown_checked_seed(seed, db_path=tmp_path / "oracle.db")


# ---------------------------------------------------------------------------
# ask_eval.py: dynamic Q12-Q15 generation, people/ai_requests exclusion,
# strict Q12 scoring, --first N, token/missing/Q1-Q11 median summary,
# read-only DB end-to-end, and isolated 28-module tarball verification.
# ---------------------------------------------------------------------------

def _build_eval_db(db_path):
    """Build a synthetic multi-month live.db containing valid candidates for ALL of Q1-Q15."""
    db.open_db(db_path)
    now = dt.datetime(2026, 12, 22, 12, 0, 0)
    day = lambda n: (now.date() - dt.timedelta(days=n)).isoformat()

    _seed_conv(
        "c20261221100000", f"{day(1)}T10:00:00.000", f"{day(1)}T10:20:00.000",
        [
            (f"{day(1)}T10:01:00.000", "我", "今天讨论芯片选型方案"),
            (f"{day(1)}T10:02:00.000", "张三", "好的，周五前把接口文档发我"),
        ],
        participants=["我", "张三"],
        summ={
            "title": "芯片选型讨论", "summary": "和张三讨论了芯片选型。",
            "tags": ["芯片"], "decisions": [{"text": "采用低功耗主控"}],
            "todos": [{"owner": "我", "to": "张三", "text": "发接口文档", "due": "周五"}],
        },
    )
    _seed_conv(
        "c20261221150000", f"{day(1)}T15:00:00.000", f"{day(1)}T15:10:00.000",
        [(f"{day(1)}T15:01:00.000", "我", "下午整理会议纪要")],
        participants=["我", "张三"],
        summ={"title": "整理纪要", "summary": "整理了下午的会议纪要。", "tags": ["芯片"]},
    )

    _seed_conv(
        "c20261125100000", f"{day(27)}T10:00:00.000", f"{day(27)}T10:30:00.000",
        [
            (f"{day(27)}T10:01:00.000", "李四", "今天聊聊光伏逆变器和电池散热问题"),
            (f"{day(27)}T10:02:00.000", "我", "我在排查 PostgreSQL 索引碎片的问题"),
            (f"{day(27)}T10:03:00.000", "李四", "另外实验室的示波器探头需要校准"),
        ],
        participants=["我", "李四"],
        summ={"title": "硬件讨论", "summary": "聊了散热和数据库优化。", "tags": ["硬件"]},
    )
    _seed_conv(
        "c20261125140000", f"{day(27)}T14:00:00.000", f"{day(27)}T14:20:00.000",
        [
            (f"{day(27)}T14:01:00.000", "李四", "昨天提到的光伏系统还要补测试报告"),
            (f"{day(27)}T14:02:00.000", "我", "还有电池续航数据也整理一下"),
        ],
        participants=["我", "李四"],
        summ={"title": "补测安排", "summary": "安排补测报告。", "tags": ["硬件"]},
    )
    _seed_conv(
        "c20261115100000", f"{day(37)}T10:00:00.000", f"{day(37)}T10:30:00.000",
        [
            (f"{day(37)}T10:01:00.000", "王五", "上次说的露营装备清点完了"),
            (f"{day(37)}T10:02:00.000", "我", "帐篷和睡袋都放进储物间了"),
        ],
        participants=["我", "王五"],
        summ={"title": "露营准备", "summary": "清点露营装备。", "tags": ["户外"]},
    )
    _seed_conv(
        "c20261110100000", f"{day(42)}T10:00:00.000", f"{day(42)}T10:25:00.000",
        [(f"{day(42)}T10:01:00.000", "王五", "计划周末去露营看日出")],
        participants=["我", "王五"],
        summ={"title": "周末计划", "summary": "聊周末户外行程。", "tags": ["户外"]},
    )

    long_start = dt.datetime(2026, 11, 20, 9, 0, 0)
    long_rows = []
    for i in range(360):
        st = (long_start + dt.timedelta(seconds=i * 5)).isoformat(timespec="milliseconds")
        if i == 310:
            txt = "后半段专门记录一下：制冷剂选用丙烷冷媒，冷凝管压力维持在两兆帕。"
        else:
            txt = f"第{i:03d}句日常巡检记录，检查机房温湿度和电源负载情况没有异常。"
        long_rows.append((st, "我" if i % 2 == 0 else "S1", txt))
    long_end = (long_start + dt.timedelta(seconds=360 * 5)).isoformat(timespec="milliseconds")
    _seed_conv(
        "c20261120090000", long_start.isoformat(timespec="milliseconds"), long_end, long_rows,
        participants=["我", "S1"],
        summ={"title": "机房巡检长会", "summary": "例行检查机房温湿度与负载。", "tags": ["巡检"]},
    )
    return now, long_rows[310][0], long_rows[305][0]


def test_ask_eval_q12_q13_exclude_people_and_ai_requests(tmp_path):
    """Terms appearing ONLY in summary people.points or ai_requests (visible via digest/summary body)
    must NOT be picked by Q12 or Q13."""
    db.open_db(tmp_path / "people_excl.db")
    long_start = dt.datetime(2026, 11, 20, 9, 0, 0)
    long_rows = []
    for i in range(360):
        st = (long_start + dt.timedelta(seconds=i * 5)).isoformat(timespec="milliseconds")
        if i == 310:
            txt = "暗物质实验结果已经归档完成。"
        elif i == 320:
            txt = "超导线圈电流校准到三百安培。"
        else:
            txt = f"第{i:03d}句日常巡检记录，检查机房温湿度和电源负载情况没有异常。"
        long_rows.append((st, "我" if i % 2 == 0 else "S1", txt))
    long_end = (long_start + dt.timedelta(seconds=360 * 5)).isoformat(timespec="milliseconds")
    _seed_conv(
        "c20261120090000", long_start.isoformat(timespec="milliseconds"), long_end, long_rows,
        participants=["我", "S1"],
        summ={
            "title": "巡检长会",
            "summary": "例行巡检。",
            "people": [{"who": "S1", "points": ["暗物质实验结果已经归档完成"]}],
            "ai_requests": [{"text": "整理暗物质数据"}],
        },
    )
    _seed_conv(
        "c20261101100000", "2026-11-01T10:00:00.000", "2026-11-01T10:10:00.000",
        [("2026-11-01T10:01:00.000", "我", "量子隧穿效应测试通过")],
        participants=["我"],
        summ={
            "title": "物理笔记",
            "summary": "日常笔记。",
            "people": [{"who": "我", "points": ["量子隧穿效应测试通过"]}],
        },
    )

    convs = db.conversations()
    S = lambda c: c["summary"] or {}
    done = [c for c in convs if S(c).get("status") == "done" and S(c).get("summary")]

    q12 = ask_eval._pick_q12(done, S)
    assert q12 is not None
    assert "暗物质" not in q12["q"], f"Q12 must exclude people.points term: {q12['q']}"
    assert any(k in q12["q"] for k in ("超导", "线圈", "电流", "校准", "三百")), q12["q"]

    q13 = ask_eval._pick_q13(convs, done, S, "2026-12-15")
    assert q13 is not None
    assert "暗物质" not in q13["q"] and "量子" not in q13["q"] and "隧穿" not in q13["q"], q13["q"]


def test_ask_eval_q12_cross_midnight_full_start_and_same_second(tmp_path):
    """Q12 matches full start second (YYYY-MM-DDTHH:MM:SS): allows same-second sibling on the same date,
    rejects same HH:MM:SS on a different date in a cross-midnight long conversation."""
    db.open_db(tmp_path / "q12_midnight.db")
    t0 = dt.datetime(2026, 11, 19, 23, 50, 0)
    rows = []
    # First half: 260 lines (>8k chars) on 2026-11-19..20
    for i in range(260):
        st = (t0 + dt.timedelta(seconds=i * 2)).isoformat(timespec="milliseconds")
        rows.append((st, "我" if i % 2 == 0 else "S1", f"第{i:03d}句例行记录检查设备温湿度与供电状态没有异常。"))
    # Second half includes 2026-11-20T00:05:00.000 (wrong date, same HH:MM:SS)
    # and 2026-11-21T00:05:00.000 (target) + 2026-11-21T00:05:00.400 (same-second sibling)
    wrong_day_at = "2026-11-20T00:05:00.000"
    target_at = "2026-11-21T00:05:00.000"
    sibling_at = "2026-11-21T00:05:00.400"
    rows.append((wrong_day_at, "我", "例行记录检查设备温湿度与供电状态没有异常。"))
    rows.append((target_at, "S1", "液氦压力，核对超导磁体。"))
    rows.append((sibling_at, "我", "好的我记下了。"))
    cid = "c20261119235000"
    _seed_conv(
        cid, rows[0][0], "2026-11-21T00:10:00.000", rows,
        participants=["我", "S1"],
        summ={"title": "跨日巡检", "summary": "例行巡检设备状态。"},
    )
    convs = db.conversations()
    S = lambda c: c["summary"] or {}
    q12 = ask_eval._pick_q12([c for c in convs if S(c).get("status") == "done"], S)
    assert q12 is not None and any(k in q12["q"] for k in ("超导", "磁体", "液氦", "压力")), q12["q"]

    assert ask_eval.score(q12, {"answer": f"提到液氦 [{cid} 00:05:00]", "sources": [{"id": cid, "at": target_at}]})["ok"] is True
    assert ask_eval.score(q12, {"answer": f"提到液氦 [{cid} 00:05:00]", "sources": [{"id": cid, "at": sibling_at}]})["ok"] is True
    assert ask_eval.score(q12, {"answer": f"同刻错日 [{cid} 00:05:00]", "sources": [{"id": cid, "at": wrong_day_at}]})["ok"] is False


def test_ask_eval_q12_to_q15_generation_strict_scoring_and_summary(tmp_path):
    """ask_eval dynamically generates Q1-Q15, enforces exact target-sentence timestamp on Q12,
    and summarizes Q1-Q11 median_s, generated/missing questions (including with --first), tokens, and tool_chars."""
    db_path = tmp_path / "eval.db"
    now, q12_at, q12_nearby_at = _build_eval_db(db_path)

    qs = ask_eval.questions(now)
    for k in [f"Q{i}" for i in range(1, 16)]:
        assert k in qs, f"missing {k}; got {sorted(qs)}"

    # Q12 scoring: grounded target-sentence timestamp -> PASS; bare [cid] or nearby timestamp -> FAIL
    q12 = qs["Q12"]
    assert "c20261120090000" in q12["truth"]
    ok_res = {
        "answer": f"用不同措辞转述了冷媒压力要求 [c20261120090000 {q12_at[11:19]}]。",
        "sources": [{"id": "c20261120090000", "at": q12_at, "ref": f"c20261120090000 {q12_at[11:19]}"}],
    }
    assert ask_eval.score(q12, ok_res)["ok"] is True

    bare_res = {
        "answer": "对话里截断了没看到 [c20261120090000]。",
        "sources": [{"id": "c20261120090000"}],
    }
    assert ask_eval.score(q12, bare_res)["ok"] is False

    nearby_nonsense = {
        "answer": f"完全瞎说的内容 [c20261120090000 {q12_nearby_at[11:19]}]。",
        "sources": [{"id": "c20261120090000", "at": q12_nearby_at, "ref": f"c20261120090000 {q12_nearby_at[11:19]}"}],
    }
    assert ask_eval.score(q12, nearby_nonsense)["ok"] is False

    assert qs["Q13"]["expect"]
    assert "postgresql" in qs["Q14"]["q"] and "c20261125100000" in qs["Q14"]["expect"]
    assert "同时提到过" in qs["Q15"]["q"] and qs["Q15"]["expect"]

    assert [k for k, _ in ask_eval.select_questions(qs, None, first=3)] == ["Q1", "Q2", "Q3"]
    assert [k for k, _ in ask_eval.select_questions(qs, ["Q12", "Q13", "Q14", "Q15"], first=2)] == ["Q12", "Q13"]

    # Summary: Q1-Q11 median_s separated from Q12-Q15, missing Q12 keeps denominator at 4 both without and with first=15
    rows_cached = [
        {"id": "Q1", "ok": True, "made_up": 0, "secs": 4.0, "calls": 1, "tool_chars": 500, "usage": {"prompt": 1000, "completion": 50, "cached": 700}},
        {"id": "Q11", "ok": True, "made_up": 0, "secs": 6.0, "calls": 2, "tool_chars": 900, "usage": {"prompt": 2000, "completion": 80, "cached": 1400}},
        {"id": "Q13", "ok": True, "made_up": 0, "secs": 30.0, "calls": 2, "tool_chars": 600, "usage": {"prompt": 1500, "completion": 70, "cached": 1000}},
        {"id": "Q14", "ok": True, "made_up": 0, "secs": 25.0, "calls": 1, "tool_chars": 400, "usage": {"prompt": 1000, "completion": 40, "cached": 600}},
        {"id": "Q15", "ok": True, "made_up": 0, "secs": 22.0, "calls": 1, "tool_chars": 400, "usage": {"prompt": 1000, "completion": 40, "cached": 600}},
    ]
    avail_no_q12 = [f"Q{i}" for i in range(1, 12)] + ["Q13", "Q14", "Q15"]
    for first_arg in (None, 15):
        s1 = ask_eval.summarize(rows_cached, available_ids=avail_no_q12, first=first_arg)
        assert s1["q1_q11_median_s"] == 5.0 and s1["median_s"] == 22.0
        assert s1["missing"] == ["Q12"] and s1["q12_q15_missing"] == ["Q12"]
        assert s1["q12_q15_ok"] == "3/4", f"missing Q12 must not silently shrink denominator (first={first_arg})"
        assert s1["questions"] == ["Q1", "Q11", "Q13", "Q14", "Q15"]
        assert s1["prompt_tokens"] == 6500 and s1["completion_tokens"] == 280 and s1["cached_prompt_tokens"] == 4300
        assert s1["usage"] == {"prompt": 6500, "completion": 280, "cached": 4300}
        assert s1["tool_chars_total"] == 2800 and s1["tool_chars_mean"] == 560.0 and s1["tool_chars_per_call_mean"] == 400.0
        assert s1["q1_q10_ok"] == "1/1" and s1["q11_ok"] is True

    # first=3 does not reach Q12-Q15: omits q12_q15_ok / q12_q15_missing while still listing overall missing
    rows_nocache = [
        {"id": "Q1", "ok": True, "made_up": 0, "secs": 5.0, "calls": 1, "tool_chars": 400, "usage": {"prompt": 800, "completion": 30}},
    ]
    s2 = ask_eval.summarize(rows_nocache, available_ids=avail_no_q12, first=3)
    assert s2["prompt_tokens"] == 800 and s2["completion_tokens"] == 30
    assert "cached_prompt_tokens" not in s2 and "cached" not in s2["usage"]
    assert s2["missing"] == ["Q12"] and "q12_q15_ok" not in s2 and "q12_q15_missing" not in s2


def test_ask_eval_main_readonly_and_isolated_tarball(tmp_path, monkeypatch, capsys):
    """ask_eval.main() runs end-to-end on a read-only live.db (with tenant bound and add_call silenced),
    and the 28-module list in ask_eval.py's header tar command runs cleanly in an isolated temp dir."""
    db_path = tmp_path / "ro_eval.db"
    now, _, _ = _build_eval_db(db_path)

    orig_conn, orig_add_call = db.conn, db.add_call
    try:
        async def fake_llm(msgs, timeout=120, kind="ask", **extra):
            return {
                "choices": [{"message": {"content": "聊过芯片选型 [c20261221100000]。"}}],
                "usage": {"prompt_tokens": 300, "completion_tokens": 15, "prompt_tokens_details": {"cached_tokens": 200}},
            }
        monkeypatch.setattr(model_client, "call", fake_llm)
        tot = ask_eval.main([str(db_path), "--first", "2"], now=now)
        assert tot["total"] == 2 and tot["prompt_tokens"] == 600 and tot["completion_tokens"] == 30 and tot["cached_prompt_tokens"] == 400
        assert tot["missing"] == [] and tot["questions"] == ["Q1", "Q2"] and tot["q1_q11_median_s"] is not None
        lines = [json.loads(ln) for ln in capsys.readouterr().out.strip().splitlines()]
        assert len(lines) == 3 and [ln["id"] for ln in lines[:2]] == ["Q1", "Q2"]
    finally:
        db.conn = orig_conn
        db.add_call = orig_add_call
        tenant.current.set(tenant.Tenant("local", "", tmp_path, tmp_path, db=db_path))

    # Verify the exact 28-module tar list documented in ask_eval.py's docstring works in an isolated directory
    m = re.search(r"tar -cz alldayrec/\{([^}]+)\}\.py", ask_eval.__doc__ or "")
    assert m, "ask_eval.py docstring must document the tar module list"
    mods = [x.strip() for x in m.group(1).split(",")]
    assert len(mods) == 28 and {"memory_writes", "model_client", "todo_extraction", "todo_store", "time_protocol", "conversations", "account_time", "simultaneous", "memory", "db_connection", "db_schema", "device_registry"} <= set(mods) and "search_index" in mods and "local_terms" in mods and "tenant" in mods
    pkg_dir = tmp_path / "isolated" / "alldayrec"
    pkg_dir.mkdir(parents=True)
    src_dir = tenant.Path(ask_eval.__file__).parent
    for mod in mods:
        (pkg_dir / f"{mod}.py").write_text((src_dir / f"{mod}.py").read_text())

    code = (
        "import datetime as dt, json\n"
        "from alldayrec import ask_eval\n"
        f"ask_eval.open_ro({str(db_path)!r})\n"
        "qs = ask_eval.questions(dt.datetime(2026, 12, 22, 12, 0, 0))\n"
        "print(json.dumps(sorted(qs.keys())))\n"
    )
    proc = subprocess.run(
        [sys.executable, "-c", code],
        cwd=tmp_path / "isolated",
        env={"PATH": "", "PYTHONPATH": str(tmp_path / "isolated")},
        capture_output=True, text=True, check=True,
    )
    keys = json.loads(proc.stdout.strip())
    assert set(keys) >= {f"Q{i}" for i in range(1, 16)}, keys
