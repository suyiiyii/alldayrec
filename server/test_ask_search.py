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
    """t_search delegates to db.search(local=True), attaches formatted [id HH:MM:SS] hits,
    supports relevance sort, exact substring, case-insensitive English, and local_terms."""
    db.open_db(tmp_path / "search.db")
    monkeypatch.setenv("LOCAL_TERMS_TENANTS", "local")
    _seed_conv(
        "c20261001100000", "2026-10-01T10:00:00.000", "2026-10-01T10:10:00.000",
        [
            ("2026-10-01T10:01:00.000", "我", "我们在排查 SQLite 蓝牙断连"),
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
    assert r[0]["hits"] == ["[c20261001100000 10:01:00] 我: 我们在排查 SQLite 蓝牙断连"]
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


def test_t_window_id_at_cross_midnight_and_media_marks(tmp_path):
    """t_window resolves id+HH:MM:SS (including cross-midnight conversations), full ISO at, citation ref,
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

    w1 = ask.t_window(id="c20261001235500", at="00:01:00", before=2, after=2)
    assert "> [c20261001235500 00:01:00] 我: 午夜后的锚点句" in w1, w1
    assert "10-01 [c20261001235500 23:59:30] S1（外放）: 外放视频背景声" in w1, w1
    assert "[c20261001235500 00:02:00] S1（广播）: 整点地铁广播" in w1, w1

    # Also accepts direct [id HH:MM:SS] citation string or full ISO at without id
    w2 = ask.t_window(at="[c20261001235500 00:01:00]", before=1, after=1)
    assert "> [c20261001235500 00:01:00] 我: 午夜后的锚点句" in w2
    w3 = ask.t_window(at="2026-10-02T00:01:00", before=1, after=1)
    assert "> [c20261001235500 00:01:00] 我: 午夜后的锚点句" in w3
    w4 = ask.t_window(id="c20261001235500", before=0, after=1)
    assert "> [c20261001235500 23:58:00] 我: 第一句在午夜前" in w4

    # Error handling
    assert "error" in ask.t_window()
    assert "error" in ask.t_window(id="c20990101000000")
    assert "error" in ask.t_window(at="00:01:00")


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

    monkeypatch.setattr(summary, "call", fake_llm)
    r = anyio.run(ask.ask, "项目长会后半段说的逆变器型号和报价单号是什么？", dt.datetime(2026, 9, 25, 12))

    # Tool outputs contain second-half detail & media mark, and are far smaller than 8k transcript
    assert any("SunGrid-X900" in m for m in tool_msgs)
    assert any("（广播）" in m and "INV-77412" in m for m in tool_msgs)
    assert all(c["chars"] < 2000 for c in r["calls"]), r["calls"]

    # Grounded second-half citations survive; fabricated timestamp is stripped back to [cid]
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
    monkeypatch.setattr(summary, "call", fake_ds)
    r1 = anyio.run(ask.ask, "q", dt.datetime(2026, 10, 2, 12))
    assert r1["usage"] == {"prompt": 500, "completion": 20, "cached": 320}

    async def fake_plain(msgs, timeout=120, kind="ask", **extra):
        return {"choices": [{"message": {"content": "聊过 [c20261001100000]"}}],
                "usage": {"prompt_tokens": 500, "completion_tokens": 20}}
    monkeypatch.setattr(summary, "call", fake_plain)
    r2 = anyio.run(ask.ask, "q", dt.datetime(2026, 10, 2, 12))
    assert r2["usage"] == {"prompt": 500, "completion": 20}
    assert "cached" not in r2["usage"]


def test_specs_and_system_guide_window_over_conversation():
    """SPECS registers window alongside updated search/grep/conversation; SYSTEM steers to window/grep first."""
    names = {s["function"]["name"] for s in ask.SPECS}
    assert {"search", "grep", "window", "conversation", "day", "person", "todos", "calendar"} == names
    assert "window" in ask.TOOLS
    assert "window" in ask.SYSTEM and "grep" in ask.SYSTEM and "with_transcript=false" in ask.SYSTEM
    win_spec = next(s["function"] for s in ask.SPECS if s["function"]["name"] == "window")
    assert {"id", "at", "before", "after"} <= set(win_spec["parameters"]["properties"])
    grep_spec = next(s["function"] for s in ask.SPECS if s["function"]["name"] == "grep")
    assert {"q", "around", "exact", "sort"} <= set(grep_spec["parameters"]["properties"])


# ---------------------------------------------------------------------------
# Independent reference implementation (oracle) for shown() / checked()
# NEVER imports or calls any helper or regex from ask.py.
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
    """Independent oracle for conversation tool output (JSON object possibly truncated at any char)."""
    if not isinstance(res, dict) or not isinstance(out, str) or not out:
        return set()
    cid = res.get("id")
    raw_t = res.get("transcript")
    if not isinstance(cid, str) or not re.fullmatch(_O_CID, cid) or not isinstance(raw_t, str) or not raw_t:
        return set()
    # Ground-truth transcript lines in res
    raw_ts = set()
    for line in raw_t.split("\n"):
        m = re.match(rf"^\[({_O_HMS})\] ([^:\n]+): (.+)$", line)
        if m and _o_valid_hms(m.group(1)):
            raw_ts.add(m.group(1))
    # Independently locate the serialized `"transcript": "..."` slice by reconstructing key-value prefixes
    # using standard json.dumps on each key in order (since res is a plain dict serialized by json.dumps).
    prefix = "{"
    sent_transcript = ""
    keys = list(res.keys())
    for idx, k in enumerate(keys):
        if idx > 0:
            prefix += ", "
        key_part = json.dumps(k, ensure_ascii=False) + ": "
        if k == "transcript":
            val_start = len(prefix) + len(key_part)
            if val_start >= len(out) or out[val_start] != '"':
                return set()
            # Slice raw JSON string contents up to unescaped closing quote (or end of out)
            raw_slice = out[val_start + 1:]
            # Decode safely by taking the longest valid JSON string prefix via json.loads
            for trim in range(len(raw_slice), -1, -1):
                candidate = raw_slice[:trim]
                # Find first unescaped closing quote if present
                try:
                    # Try parsing as complete JSON string if it ends with quote
                    if candidate.endswith('"'):
                        sent_transcript = json.loads('"' + candidate)
                        break
                    sent_transcript = json.loads('"' + candidate + '"')
                    break
                except json.JSONDecodeError:
                    continue
            # If the full JSON string ended earlier in out, json.loads('"' + candidate + '"') failed for trim past the
            # closing quote and succeeded at the exact closing quote; verify!
            break
        prefix += key_part + json.dumps(res[k], ensure_ascii=False)
    sent_ts = set()
    for line in sent_transcript.split("\n"):
        m = re.match(rf"^\[({_O_HMS})\] ([^:\n]+): (.+)$", line)
        if m and _o_valid_hms(m.group(1)):
            sent_ts.add(m.group(1))
    return {(cid, t) for t in raw_ts & sent_ts}


def _o_parse_text_window_out(res, out: str) -> set[tuple[str, str]]:
    """Independent oracle for grep / window plain-text output."""
    if not isinstance(res, str) or not isinstance(out, str) or not out:
        return set()
    out_pairs = set()
    for line in out.split("\n"):
        # Strip optional leading marker or date
        s = line
        if s.startswith("> ") or s.startswith("  "):
            s = s[2:]
        elif re.match(r"^\d{4}-\d\d-\d\d ", s):
            s = s[11:]
        if re.match(r"^\d\d-\d\d ", s):
            s = s[6:]
        m = re.match(rf"^\[({_O_CID}) ({_O_HMS})\] (.+?): (.+)$", s)
        if m and _o_valid_hms(m.group(2)):
            out_pairs.add((m.group(1), m.group(2)))
    return out_pairs


def _o_parse_search_out(res, out: str) -> set[tuple[str, str]]:
    """Independent oracle for search tool output (JSON list of dicts with optional 'hits')."""
    if not isinstance(res, list) or not isinstance(out, str) or not out:
        return set()
    # Independently mirror json.dumps(res, ensure_ascii=False) byte offsets for each item's hits
    pairs = set()
    prefix = "["
    for idx, item in enumerate(res):
        if idx > 0:
            prefix += ", "
        if not isinstance(item, dict):
            prefix += json.dumps(item, ensure_ascii=False)
            continue
        item_prefix = prefix + "{"
        keys = list(item.keys())
        for kidx, k in enumerate(keys):
            if kidx > 0:
                item_prefix += ", "
            item_prefix += json.dumps(k, ensure_ascii=False) + ": "
            if k == "hits" and isinstance(item[k], list):
                hp = item_prefix + "["
                for hidx, h in enumerate(item[k]):
                    if hidx > 0:
                        hp += ", "
                    h_enc = json.dumps(h, ensure_ascii=False)
                    if len(hp) + len(h_enc) <= len(out) and out[len(hp):len(hp) + len(h_enc)] == h_enc:
                        if isinstance(h, str):
                            m = re.match(rf"^\[({_O_CID}) ({_O_HMS})\] (.+?): (.+)$", h)
                            if m and _o_valid_hms(m.group(2)):
                                pairs.add((m.group(1), m.group(2)))
                    hp += h_enc
                item_prefix = hp + "]"
            else:
                item_prefix += json.dumps(item[k], ensure_ascii=False)
        prefix = item_prefix + "}"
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
        return rng.choice(["24:00:00", "12:60:00", "12:00:60", "99:99:99"])
    return f"{rng.randint(0, 23):02d}:{rng.randint(0, 59):02d}:{rng.randint(0, 59):02d}"


def _run_shown_checked_seed(seed: int):
    rng = random.Random(seed)
    cids = [_rand_cid(rng) for _ in range(rng.randint(2, 5))]
    speakers = ["我", "老王", "S1", "S2", "我（外放）", "S1（广播）"]
    fake_pairs: list[tuple[str, str]] = []
    truncated_pairs: list[tuple[str, str]] = []
    all_shown_got: set[tuple[str, str]] = set()
    all_shown_exp: set[tuple[str, str]] = set()

    for _ in range(rng.randint(3, 7)):
        tool_name = rng.choice(["conversation", "grep", "window", "search", "day", "calendar"])
        if tool_name == "conversation":
            cid = rng.choice(cids)
            t_lines = []
            for _ in range(rng.randint(2, 8)):
                hms = _rand_hms(rng)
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
                    hms = _rand_hms(rng)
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
                        f"[{cid} {_rand_hms(rng)}] {rng.choice(speakers)}: 命中文本 {k}"
                        for k in range(rng.randint(1, 2))
                    ]
                res.append(item)
            full = json.dumps(res, ensure_ascii=False)
        else:
            res = {"date": "2026-10-01", "count": 1, "conversations": [{"id": rng.choice(cids)}]}
            full = json.dumps(res, ensure_ascii=False)

        # Random truncation: full, empty, or random mid-string cut
        mode = rng.choice(["full", "full", "cut", "cut", "empty"])
        cut = len(full) if mode == "full" else (0 if mode == "empty" else rng.randint(1, max(1, len(full) - 1)))
        out = full[:cut]

        got = ask.shown(tool_name, res, out)
        exp = _oracle_shown(tool_name, res, out)
        assert got == exp, f"seed={seed} tool={tool_name} cut={cut}/{len(full)} mismatch: got={got} exp={exp}"
        if cut < len(full):
            full_exp = _oracle_shown(tool_name, res, full)
            truncated_pairs.extend(full_exp - exp)
        all_shown_got |= got
        all_shown_exp |= exp

    # Build a randomized answer containing shown, unshown, cross-conv swapped, truncated, fake-body, invalid, and bare citations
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

    # Verify intercepted citations match exactly
    after_pairs = set(_O_CIT.findall(got_answer))
    before_pairs = set(_O_CIT.findall(answer))
    got_intercepted = before_pairs - after_pairs
    assert got_intercepted == set(exp_intercepted), f"seed={seed} intercepted mismatch"


@pytest.mark.parametrize("seed", range(20))
def test_shown_checked_randomized_oracle_20_seeds(seed):
    """20 fixed-seed differential tests comparing ask.shown()/ask.checked() against an independent oracle."""
    _run_shown_checked_seed(seed)


# ---------------------------------------------------------------------------
# ask_eval.py: dynamic Q12-Q15 generation, scoring, --first N, token summary,
# read-only DB end-to-end, and isolated tarball packaging verification.
# ---------------------------------------------------------------------------

def _build_eval_db(db_path):
    """Build a synthetic multi-month live.db containing valid candidates for ALL of Q1-Q15."""
    db.open_db(db_path)
    now = dt.datetime(2026, 12, 22, 12, 0, 0)
    day = lambda n: (now.date() - dt.timedelta(days=n)).isoformat()

    # Recent days (within 7 days): Q1, Q2, Q3, Q8, Q10, Q11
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

    # Older conversations (15-40 days ago): Q4, Q5, Q6, Q9, Q13, Q14, Q15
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

    # Long conversation (>10k chars) for Q12, with unique detail in second half (past 8k chars)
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
    return now, long_rows[310][0]


def test_ask_eval_q12_to_q15_generation_scoring_and_summary(tmp_path):
    """ask_eval dynamically generates Q1-Q15, enforces grounded second-half timestamp on Q12,
    and summarizes prompt/completion/cached tokens and tool_chars."""
    db_path = tmp_path / "eval.db"
    now, q12_at = _build_eval_db(db_path)

    qs = ask_eval.questions(now)
    for k in [f"Q{i}" for i in range(1, 16)]:
        assert k in qs, f"missing {k}; got {sorted(qs)}"

    # Q12 scoring: requires grounded second-half sentence citation, rejects bare [cid] or fabricated time
    q12 = qs["Q12"]
    assert "c20261120090000" in q12["truth"]
    ok_res = {
        "answer": f"提到了丙烷冷媒 [c20261120090000 {q12_at[11:19]}]。",
        "sources": [{"id": "c20261120090000", "at": q12_at, "ref": f"c20261120090000 {q12_at[11:19]}"}],
    }
    bare_res = {
        "answer": "对话里截断了没看到 [c20261120090000]。",
        "sources": [{"id": "c20261120090000"}],
    }
    assert ask_eval.score(q12, ok_res)["ok"] is True
    assert ask_eval.score(q12, bare_res)["ok"] is False

    # Q13 picks a transcript-only word absent from all summaries
    assert qs["Q13"]["expect"]

    # Q14 uses lowercase English + Chinese
    assert "postgresql" in qs["Q14"]["q"]
    assert "c20261125100000" in qs["Q14"]["expect"]

    # Q15 combines two non-adjacent words
    assert "同时提到过" in qs["Q15"]["q"] and qs["Q15"]["expect"]

    # CLI selection with --first N
    assert [k for k, _ in ask_eval.select_questions(qs, None, first=3)] == ["Q1", "Q2", "Q3"]
    assert [k for k, _ in ask_eval.select_questions(qs, ["Q12", "Q13", "Q14", "Q15"], first=2)] == ["Q12", "Q13"]

    # Summary aggregation with cached tokens vs without cached tokens
    rows_cached = [
        {"id": "Q1", "ok": True, "made_up": 0, "secs": 4.0, "calls": 1, "tool_chars": 500, "usage": {"prompt": 1000, "completion": 50, "cached": 700}},
        {"id": "Q11", "ok": True, "made_up": 0, "secs": 6.0, "calls": 2, "tool_chars": 900, "usage": {"prompt": 2000, "completion": 80, "cached": 1400}},
        {"id": "Q12", "ok": True, "made_up": 0, "secs": 8.0, "calls": 2, "tool_chars": 600, "usage": {"prompt": 1500, "completion": 70, "cached": 1000}},
    ]
    s1 = ask_eval.summarize(rows_cached)
    assert s1["prompt_tokens"] == 4500 and s1["completion_tokens"] == 200 and s1["cached_prompt_tokens"] == 3100
    assert s1["usage"] == {"prompt": 4500, "completion": 200, "cached": 3100}
    assert s1["tool_chars_total"] == 2000 and s1["tool_chars_mean"] == round(2000 / 3, 1)
    assert s1["tool_chars_per_call_mean"] == 400.0
    assert s1["q1_q10_ok"] == "1/1" and s1["q11_ok"] is True and s1["q12_q15_ok"] == "1/1"

    rows_nocache = [
        {"id": "Q1", "ok": True, "made_up": 0, "secs": 5.0, "calls": 1, "tool_chars": 400, "usage": {"prompt": 800, "completion": 30}},
    ]
    s2 = ask_eval.summarize(rows_nocache)
    assert s2["prompt_tokens"] == 800 and s2["completion_tokens"] == 30
    assert "cached_prompt_tokens" not in s2 and "cached" not in s2["usage"]


def test_ask_eval_main_readonly_and_isolated_tarball(tmp_path, monkeypatch, capsys):
    """ask_eval.main() runs end-to-end on a read-only live.db (with tenant bound and add_call silenced),
    and the module list in ask_eval.py's header tar command runs cleanly in an isolated temp dir."""
    db_path = tmp_path / "ro_eval.db"
    now, _ = _build_eval_db(db_path)

    # End-to-end main() with --first 2 and mocked LLM (never calls real API)
    orig_conn, orig_add_call = db.conn, db.add_call
    try:
        async def fake_llm(msgs, timeout=120, kind="ask", **extra):
            return {
                "choices": [{"message": {"content": "聊过芯片选型 [c20261221100000]。"}}],
                "usage": {"prompt_tokens": 300, "completion_tokens": 15, "prompt_tokens_details": {"cached_tokens": 200}},
            }
        monkeypatch.setattr(summary, "call", fake_llm)
        tot = ask_eval.main([str(db_path), "--first", "2"], now=now)
        assert tot["total"] == 2 and tot["prompt_tokens"] == 600 and tot["completion_tokens"] == 30 and tot["cached_prompt_tokens"] == 400
        lines = [json.loads(ln) for ln in capsys.readouterr().out.strip().splitlines()]
        assert len(lines) == 3 and [ln["id"] for ln in lines[:2]] == ["Q1", "Q2"]
    finally:
        db.conn = orig_conn
        db.add_call = orig_add_call
        tenant.current.set(tenant.Tenant("local", "", tmp_path, tmp_path, db=db_path))

    # Verify the exact tar module list documented in ask_eval.py's docstring works in an isolated directory
    m = re.search(r"tar -cz alldayrec/\{([^}]+)\}\.py", ask_eval.__doc__ or "")
    assert m, "ask_eval.py docstring must document the tar module list"
    mods = [x.strip() for x in m.group(1).split(",")]
    assert "search_index" in mods and "local_terms" in mods and "tenant" in mods
    pkg_dir = tmp_path / "isolated" / "alldayrec"
    pkg_dir.mkdir(parents=True)
    src_dir = tenant.Path(ask_eval.__file__).parent
    for mod in mods:
        (pkg_dir / f"{mod}.py").write_text((src_dir / f"{mod}.py").read_text())

    # Run inside the isolated directory (no access to the repo's server/ directory)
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
