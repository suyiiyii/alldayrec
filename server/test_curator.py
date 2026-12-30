"""Tests for S1 semantic sentinel + Curator Agent (4 DB-only read-only tools) + on-demand curate CLI.

All fixtures use purely synthetic data (invented timestamps, device names, speakers and generic dialogue).
"""
import datetime as dt
import json
import sqlite3
import sys

import anyio
import numpy as np
import pytest

from alldayrec import model_client
from alldayrec import people_analysis
from alldayrec import todo_analysis
from alldayrec import __main__ as cli_main
from alldayrec import core, curator, db, late_merge, recap, resummarize, routes_api, split, summaries, summary, tenant
from alldayrec.tenant import T

DEV = "rec-synth"
BASE = dt.datetime(2026, 1, 15, 10, 0, 0)
OK_TRACE = [{"step": 1, "tool": "check_speaker_isolation", "args": {}, "result": {"speakers": []}}]


def iso(sec: float) -> str:
    return (BASE + dt.timedelta(seconds=sec)).isoformat(timespec="milliseconds")


def make_rows(spec: list[tuple[float, float, str, str]], device: str = DEV) -> list[dict]:
    return [
        {
            "id": f"r{idx}",
            "start": iso(s),
            "end": iso(e),
            "speaker": spk,
            "text": txt,
            "source": device,
        }
        for idx, (s, e, spk, txt) in enumerate(spec)
    ]


def seed_conv(
    cid: str,
    rows: list[dict],
    *,
    device: str = DEV,
    summ: dict | None = None,
    voices: list[dict] | None = None,
    pieces: list[dict] | None = None,
) -> dict:
    speech_s = round(sum(db.seconds(r) for r in rows), 1)
    participants = sorted({r["speaker"] for r in rows if r.get("speaker")})
    conv = {
        "id": cid,
        "start": rows[0]["start"],
        "end": max(r["end"] for r in rows),
        "participants": participants,
        "sentences": len(rows),
        "speech_s": speech_s,
        "device": device,
    }
    with db.tx() as t:
        db.insert_sentences(t, rows)
        db.insert_conversation(t, conv)
        if summ is not None:
            db.put_summary({"conversation": cid, **summ}, t)
        if voices:
            db.insert_voices(t, voices)
        for p in pieces or []:
            t.execute(
                "INSERT OR REPLACE INTO pieces (device, start_ms, seconds, path, rms) VALUES (?, ?, ?, ?, ?)",
                (device, p["start_ms"], p["seconds"], p.get("path", "hour.opus"), p["rms"]),
            )
    return db.conversation(cid)


def snapshot_tables(tables=("conversations", "sentences", "summaries", "walls", "kv", "curations", "calls")) -> dict:
    return {
        tbl: sorted((tuple(r) for r in db.conn().execute(f"SELECT * FROM {tbl}").fetchall()), key=repr)
        for tbl in tables
    }


@pytest.fixture
def store(tmp_path, monkeypatch):
    monkeypatch.delenv("CURATOR_ENABLED", raising=False)
    t = db.open_db(tmp_path / "t.db")
    t.curator = True
    yield t
    db.close_thread()


# ==================== 1. SENTINEL PROMPT, BLIND-SPOT & ANCHOR (P1-3) ====================


@pytest.mark.parametrize("media_view", [False, True])
@pytest.mark.parametrize("lang", ["zh", "en"])
def test_sentinel_prompt_and_blindspots(store, media_view, lang):
    store.media_view = media_view
    store.lang = lang
    prompt = summary.instructions(["工作"], "2026-01-15T10:00:00")
    assert '"detached_spans"' in prompt
    assert "纯单边听筒通话" in prompt and "严禁归入 ai_spans 或 ai_requests" in prompt
    assert "个人业务自动语音/IVR" in prompt
    if media_view:
        assert "严禁归入 broadcast_spans 或 media_spans" in prompt
    if lang == "en":
        assert "Never put one-sided phone calls" in prompt
        assert "never put personal business IVR" in prompt


def test_summary_result_anchors_detached_spans(store):
    rows = make_rows([
        (0, 5, "我", "我们继续讨论文档结构"),
        (10, 15, "S1", "好的先把接口列出来"),
        (30, 35, "我", "喂你好请问哪位"),
        (40, 46, "S2", "您好这里是客服回访"),
        (60, 65, "我", "好的明白了谢谢"),
        (80, 86, "S1", "我们接着刚才的话题"),
    ])
    c = seed_conv("c20260115100000", rows)
    reply = {
        "title": "讨论文档结构",
        "summary": "讨论文档接口结构。",
        "detached_spans": [
            {"from": "10:00:31", "to": "10:01:01", "kind": "personal_ivr", "reason": "客服回访语音"},
            {"from": "10:00:30", "to": "10:00:40", "kind": "unknown_kind", "reason": "测试回落类型"},
            {"from": "bad", "to": "10:01:00", "kind": "handsfree_call", "reason": "非法时间"},
        ],
    }
    s = summary.result(c, rows, reply, {"model": "m"})
    assert len(s["detached_spans"]) == 2
    assert s["detached_spans"][0] == {
        "from": rows[2]["start"],
        "to": rows[3]["start"],
        "kind": "ambiguous",
        "reason": "测试回落类型",
    }
    assert s["detached_spans"][1] == {
        "from": rows[3]["start"],
        "to": rows[4]["start"],
        "kind": "personal_ivr",
        "reason": "客服回访语音",
    }
    clean = summary.result(c, rows, {"title": "讨论", "summary": "正常讨论。"}, {"model": "m"})
    assert clean["detached_spans"] == []
    assert not curator.due(c, clean, None)


def test_summary_anchor_midnight_and_rejects_hallucinated_timestamps(store):
    """P1-3 regression: cross-midnight spans anchor cleanly via datetime deltas, and >30s out-of-range hallucinations drop."""
    mid_rows = [
        {"id": "m0", "start": "2026-01-15T23:55:00.200", "end": "2026-01-15T23:56:00.000", "speaker": "我", "text": "继续整理", "source": DEV},
        {"id": "m1", "start": "2026-01-15T23:58:00.300", "end": "2026-01-15T23:59:30.000", "speaker": "我", "text": "喂你好", "source": DEV},
        {"id": "m2", "start": "2026-01-16T00:02:00.400", "end": "2026-01-16T00:03:00.000", "speaker": "S2", "text": "已核实信息", "source": DEV},
        {"id": "m3", "start": "2026-01-16T00:10:00.000", "end": "2026-01-16T00:11:00.000", "speaker": "我", "text": "继续看报告", "source": DEV},
    ]
    anchored = summary.anchor(
        {
            "detached_spans": [
                {"from": "23:58:00", "to": "00:02:00", "kind": "handsfree_call", "reason": "跨午夜通话"},
                {"from": "15:00:00", "to": "15:01:00", "kind": "handsfree_call", "reason": "远距幻觉时间"},
                {"from": "23:50:00", "to": "23:55:00", "kind": "handsfree_call", "reason": "超30秒前越界"},
            ]
        },
        mid_rows,
    )["detached_spans"]
    assert anchored == [
        {
            "from": "2026-01-15T23:58:00.300",
            "to": "2026-01-16T00:02:00.400",
            "kind": "handsfree_call",
            "reason": "跨午夜通话",
        }
    ]


# ==================== 2. 4 DB-ONLY READ-ONLY TOOLS (P1-2, P1-7) ====================


def test_only_four_db_tools_exposed():
    names = [t["function"]["name"] for t in curator.TOOL_SCHEMAS]
    assert names == [
        "search_history",
        "get_neighbor_context",
        "check_speaker_isolation",
        "inspect_turn_rhythm",
    ]


def test_tool_search_history_zero_future_leakage(store):
    past_rows = make_rows([(-7200, -7140, "我", "昨天预约了宽带安装")])
    cur_rows = make_rows([(0, 60, "我", "今天讨论方案")])
    future_rows = make_rows([(7200, 7260, "我", "下午宽带装好了")])
    seed_conv(
        "c20260115080000",
        past_rows,
        summ={"status": "done", "title": "预约宽带安装", "summary": "预约师傅上门安装宽带。", "topics": [], "tags": ["生活"]},
    )
    cur = seed_conv("c20260115100000", cur_rows)
    seed_conv(
        "c20260115120000",
        future_rows,
        summ={"status": "done", "title": "宽带安装完成", "summary": "下午宽带已经安装完成。", "topics": [], "tags": ["生活"]},
    )
    res = curator.tool_search_history(cur, "宽带 安装", days_before=30)
    assert res["count"] == 1
    assert [h["conv_id"] for h in res["hits"]] == ["c20260115080000"]


def test_tool_get_neighbor_context(store):
    before_rows = make_rows([(-1800, -1700, "我", "早会同步")])
    cur_rows = make_rows([(0, 120, "我", "写代码")])
    after_rows = make_rows([(1800, 1900, "我", "午饭安排")])
    other_dev_rows = make_rows([(600, 660, "我", "其他设备记录")], device="rec-other")
    seed_conv("c20260115093000", before_rows, summ={"status": "done", "title": "早会", "summary": "同步进度。"})
    cur = seed_conv("c20260115100000", cur_rows)
    seed_conv("c20260115103000", after_rows, summ={"status": "done", "title": "午饭", "summary": "决定吃面。"})
    seed_conv("c20260115101000", other_dev_rows, device="rec-other", summ={"status": "done", "title": "其他设备", "summary": "不该混入。"})

    res = curator.tool_get_neighbor_context(cur)
    assert [x["conv_id"] for x in res["before_same_day"]] == ["c20260115093000"]
    assert [x["conv_id"] for x in res["after_same_day"]] == ["c20260115103000"]


def test_tool_check_speaker_isolation_multi_window_and_ms_match(store):
    """P1-2 + multi-window regression:
      1. Millisecond-anchored candidate_windows (.250/.850) match integer-second tool args (.000) when excluding current window.
      2. Adjacent mainline sentences 1 s before/after the call are NOT swallowed (no +/-2 s padding).
      3. Two back-to-back calls with S9 exclude each other from outside_window_sents.
    """
    rows = make_rows([
        (0.0, 10.0, "我", "我们在看测试报告"),
        (59.1, 59.8, "S1", "紧邻前1秒主线句"),
        # Window 1: 10:01:00.250 .. 10:01:35.850
        (60.25, 65.0, "我", "喂你好"),
        (66.0, 72.0, "S9", "请问包裹放在门卫可以吗"),
        (74.0, 80.0, "S9", "我待会发短信给你"),
        (95.85, 96.5, "我", "可以的谢谢"),
        # Adjacent mainline sentence 1.1s after window 1 end second
        (97.1, 98.5, "S1", "紧邻后1秒主线句"),
        # Window 2: callback with same S9 (10:03:00.400 .. 10:03:35.600)
        (180.4, 185.0, "S9", "不好意思刚才没信号"),
        (186.0, 192.0, "S9", "取件码已经发过去了"),
        (194.0, 200.0, "S9", "收到的话确认一下"),
        (215.6, 218.0, "我", "收到好的拜拜"),
        (240.0, 250.0, "S1", "那我们继续改代码"),
    ])
    c = seed_conv(
        "c20260115100000",
        rows,
        voices=[{"conv": "c20260115100000", "label": "S9", "device": DEV, "n": 5, "speech_s": 30.0, "level": -24.5}],
    )
    cand_windows = [
        (curator.parse_ts(c, rows[2]["start"]), curator.parse_ts(c, rows[5]["start"])),
        (curator.parse_ts(c, rows[7]["start"]), curator.parse_ts(c, rows[10]["start"])),
    ]
    res = curator.tool_check_speaker_isolation(c, rows, "10:01:00", "10:01:35", candidate_windows=cand_windows)
    # Current window (.250/.850) must NOT appear in excluded_candidate_windows when queried with .000!
    assert len(res["excluded_candidate_windows"]) == 1
    assert res["excluded_candidate_windows"][0][0].endswith("10:03:00")
    by_spk = {x["speaker"]: x for x in res["speakers"]}
    assert "S1" not in by_spk, "mainline lines 1 s before/after must not be swallowed into window 1"
    assert by_spk["S9"]["in_window_sents"] == 2
    assert by_spk["S9"]["in_other_candidate_windows_sents"] == 3
    assert by_spk["S9"]["outside_window_sents"] == 0
    assert by_spk["S9"]["isolation_ratio"] == 1.0
    assert by_spk["S9"]["is_strictly_isolated_non_me"] is True
    assert by_spk["S9"]["voice_level_dbfs"] == -24.5

    # Exact cuts also do not swallow rows[1] (59.1s) or rows[6] (97.1s)
    dec = curator.validate_decision(c, rows, {
        "spans": [{
            "start_ts": "10:01:00", "end_ts": "10:01:35", "action": "extract",
            "kind": "handsfree_call", "owner_involved": True, "summary": "快递确认", "confidence": 0.95,
            "independent_evidences": ["语义: 快递包裹", "隔离度: S9 孤立"],
        }],
    }, tool_trace=OK_TRACE)
    assert dec["cuts"] == [rows[2]["start"], rows[6]["start"]]


def test_tool_inspect_turn_rhythm_negative_dbfs_and_bounded_query(store):
    """Negative dBFS energy-weighted averaging + index-bounded pieces query (ignores ancient pieces)."""
    rows = make_rows([
        (0, 10, "S1", "我们在讨论架构"),
        (70, 74, "我", "喂你好"),
        (80, 84, "我", "对我是本人"),       # 6s one-sided listening pause
        (92, 96, "我", "地址没问题"),       # 8s one-sided listening pause
        (103, 107, "我", "好的谢谢拜拜"),   # 7s one-sided listening pause
        (130, 140, "S1", "继续刚才的话题"),
    ])
    t0_ms = int(BASE.timestamp() * 1000)
    pieces = [
        {"start_ms": t0_ms - 10 * 86400_000, "seconds": 60.0, "rms": -5.0},  # ancient piece outside 24h lower bound
        {"start_ms": t0_ms + 10_000, "seconds": 60.0, "rms": -32.0},         # before_60s of 70s
        {"start_ms": t0_ms + 70_000, "seconds": 37.0, "rms": -13.7},         # during 70s..107s
        {"start_ms": t0_ms + 107_000, "seconds": 60.0, "rms": -30.0},        # after_60s of 107s
    ]
    c = seed_conv("c20260115100000", rows, pieces=pieces)
    res = curator.tool_inspect_turn_rhythm(c, rows, "10:01:10", "10:01:47")
    assert res["pre_boundary_gap_s"] == 60.0
    assert res["post_boundary_gap_s"] == 23.0
    assert res["onesided_listening_pauses_2p5_to_20s_count"] == 3
    rms = res["audio_rms_dbfs"]
    assert rms["before_60s"] == -32.0
    assert rms["during"] == -13.7
    assert rms["after_60s"] == -30.0
    assert rms["delta_vs_before_db"] == 18.3
    assert rms["delta_vs_after_db"] == 16.3


# ==================== 3. DETERMINISTIC GUARDRAILS (P1-4, P2-1, P2-2, P2-3) ====================


def test_validate_decision_fail_closed_owner_zero_me_ivr_and_tool_gate(store):
    """P1-4 regressions:
      1. 0-sentence-'我' personal_ivr with explicit owner_involved=True + valid tool trace -> extract allowed.
      2. Missing or non-bool owner_involved -> fail-closed dismiss (not_owner_involved).
      3. Zero successful tool calls (empty or error-only trace) -> extract blocked (no_tool_verification).
    """
    rows = make_rows([
        (0, 15, "我", "讨论接口"),
        (30, 42, "S2", "您好这里是运营商账单语音提醒"),
        (44, 58, "S2", "您的本期话费余额不足请及时充值"),
        (80, 95, "S1", "好的继续看文档"),
    ])
    c = seed_conv("c20260115100000", rows)
    base_span = {
        "start_ts": "10:00:30", "end_ts": "10:00:58", "action": "extract",
        "kind": "personal_ivr", "summary": "运营商欠费提醒语音", "confidence": 0.94,
        "independent_evidences": ["语义: 账单余额提醒", "隔离度: S2 主线外 0 句"],
    }

    # 1) 0-'我' personal_ivr + owner_involved=True + valid tool trace -> extract allowed
    ok = curator.validate_decision(c, rows, {"spans": [{**base_span, "owner_involved": True}]}, tool_trace=OK_TRACE)
    assert ok["action"] == "extract" and ok["cuts"] == [rows[1]["start"], rows[3]["start"]]

    # 2) Missing or non-bool owner_involved -> fail-closed dismiss
    for bad_owner in ({}, {"owner_involved": None}, {"owner_involved": "true"}):
        denied = curator.validate_decision(c, rows, {"spans": [{**base_span, **bad_owner}]}, tool_trace=OK_TRACE)
        assert denied["action"] == "dismiss" and denied["cuts"] == []
        assert "not_owner_involved" in denied["spans"][0]["downgrades"]

    # 3) Zero successful tool calls (empty or error-only) -> extract blocked
    err_trace = [{"step": 1, "tool": "inspect_turn_rhythm", "args": {}, "result": {"error": "bad ts"}}]
    for trace in ([], err_trace):
        no_tool = curator.validate_decision(c, rows, {"spans": [{**base_span, "owner_involved": True}]}, tool_trace=trace)
        assert no_tool["cuts"] == [] and no_tool["action"] != "extract"
        assert "no_tool_verification" in no_tool["spans"][0]["downgrades"]


def test_p2_redial_before_short_and_distinct_speakers_not_merged(store):
    """P2-1 regressions:
      1. 12 s + 45 s same-speaker redial separated by 40 s merges BEFORE ultra-short downgrade -> 1 extract span.
      2. Two handsfree_calls with distinct speakers (S2 vs S3) separated by 40 s (same_matter=False) stay separate.
    """
    rows = make_rows([
        (0, 15, "我", "讨论方案"),
        # 12 s short attempt with S2 (30..42s)
        (30, 35, "我", "喂信号不好"),
        (36, 42, "S2", "喂听得见吗"),
        # 40 s gap -> 45 s callback with same S2 (82..127s)
        (82, 95, "我", "我重打过来了"),
        (96, 112, "S2", "好的核对一下您的订单号"),
        (114, 127, "我", "确认无误谢谢"),
        # 40 s gap -> different speaker S3 call (167..205s)
        (167, 180, "我", "喂另一位你好"),
        (182, 195, "S3", "您好这里是物业预约维修"),
        (196, 205, "我", "好的明天上午"),
        # Mainline end
        (240, 260, "S1", "接着刚才讨论"),
    ])
    c = seed_conv("c20260115100000", rows)
    dec = curator.validate_decision(
        c,
        rows,
        {
            "spans": [
                {
                    "start_ts": "10:00:30", "end_ts": "10:00:42", "action": "extract",
                    "kind": "handsfree_call", "owner_involved": True, "same_matter": False,
                    "summary": "首通短断线", "confidence": 0.9,
                    "independent_evidences": ["语义: 信号不好", "隔离度: S2 孤立"],
                },
                {
                    "start_ts": "10:01:22", "end_ts": "10:02:07", "action": "extract",
                    "kind": "handsfree_call", "owner_involved": True, "same_matter": False,
                    "summary": "回拨确认订单", "confidence": 0.95,
                    "independent_evidences": ["语义: 重打核对订单", "隔离度: S2 孤立"],
                },
                {
                    "start_ts": "10:02:47", "end_ts": "10:03:25", "action": "extract",
                    "kind": "handsfree_call", "owner_involved": True, "same_matter": False,
                    "summary": "物业维修预约", "confidence": 0.93,
                    "independent_evidences": ["语义: 物业维修", "隔离度: S3 孤立"],
                },
            ]
        },
        tool_trace=OK_TRACE,
    )
    extracts = [s for s in dec["spans"] if s["action"] == "extract"]
    assert len(extracts) == 2
    # S2's 12 s + 45 s merged into one span [1..5] without short downgrade
    assert (extracts[0]["first_idx"], extracts[0]["last_idx"], extracts[0]["merged_redial_count"]) == (1, 5, 2)
    # S3's call stays separate [6..8] because S2 != S3
    assert (extracts[1]["first_idx"], extracts[1]["last_idx"]) == (6, 8)
    assert dec["cuts"] == [rows[1]["start"], rows[6]["start"], rows[9]["start"]]


def test_p2_tool_error_returns_json_for_self_correction(store, monkeypatch):
    """P2-2: malformed tool args (e.g. non-int days_before) return {"error": ...} instead of crashing analyze()."""
    rows = make_rows([
        (0, 15, "我", "开会"),
        (30, 45, "我", "喂你好"),
        (46, 62, "S2", "您好客服回访"),
        (80, 95, "S1", "继续开会"),
    ])
    c = seed_conv("c20260115100000", rows)
    step = 0

    async def fake_call(messages, timeout=180, kind="curate", **extra):
        nonlocal step
        step += 1
        if step == 1:
            return {
                "model": "m",
                "choices": [{
                    "message": {
                        "content": "",
                        "tool_calls": [{
                            "id": "bad1", "type": "function",
                            "function": {"name": "search_history", "arguments": json.dumps({"query": "客服", "days_before": "abc"})},
                        }],
                    }
                }],
            }
        if step == 2:
            # Verify error was returned cleanly to the model; model self-corrects with valid tool call
            err_msg = json.loads([m for m in messages if m["role"] == "tool"][-1]["content"])
            assert "error" in err_msg
            return {
                "model": "m",
                "choices": [{
                    "message": {
                        "content": "",
                        "tool_calls": [{
                            "id": "ok1", "type": "function",
                            "function": {"name": "get_neighbor_context", "arguments": "{}"},
                        }],
                    }
                }],
            }
        return {
            "model": "m",
            "choices": [{
                "message": {
                    "content": json.dumps({
                        "spans": [{
                            "start_ts": "10:00:30", "end_ts": "10:01:02", "action": "extract",
                            "kind": "personal_ivr", "owner_involved": True, "summary": "客服回访",
                            "confidence": 0.9, "independent_evidences": ["语义: 客服回访", "邻居上下文: 独立"],
                        }]
                    }, ensure_ascii=False)
                }
            }],
        }

    monkeypatch.setattr(model_client, "call", fake_call)
    dec, trace, _ = anyio.run(
        lambda: curator.analyze(c, rows, [{"from": rows[1]["start"], "to": rows[2]["start"], "kind": "personal_ivr", "reason": "客服"}])
    )
    assert "error" in trace[0]["result"] and "error" not in trace[1]["result"]
    assert dec["action"] == "extract"


# ==================== 4. P0-1 REAL SUMMARY ON <60s EXTRACTED PART & P2-3 MIXED HIGHLIGHTS ====================


def test_short_curated_part_under_60s_uses_real_summarize_and_no_resummarize_race(store, monkeypatch):
    """P0-1 + P1-6 + P2-3 end-to-end regression:
      1. Drives REAL `summaries.summarize()` -> `summary.summarize()` (mocking only `model_client.call`).
      2. Embedded 28 s call (< MIN_SPEECH_S=60) extracted into its own part gets a REAL LLM summary (not empty) and
         preserves unmarked todos; `resummarize.due()` does NOT mark it "short".
      3. Mixed extract + keep_and_highlight routes the short highlight into the owning part and keeps it across redo.
      4. `db.put_summary` on the parent NEVER flashes status="done" before Curator splits (eliminating resummarize race).
    """
    rows = make_rows([
        (0, 20, "我", "开始核对发布清单"),
        (25, 45, "S1", "先检查接口改动"),
        (50, 65, "我", "把核心字段记录下来"),
        # 28 s embedded personal call (speech_s = 26 s < 60 s!)
        (90, 98, "我", "喂你好我是本人"),
        (99, 108, "S2", "您好提醒您明天提交审核材料"),
        (110, 118, "S2", "请确认电子回执已签收"),
        # Mainline resumes with a 10 s short delivery call inside part 2
        (150, 170, "S1", "继续核对下一项"),
        (190, 194, "S3", "外卖放前台了"),
        (196, 200, "我", "好的谢谢"),
        (210, 235, "我", "明天把发布说明发给大家"),
        (240, 265, "S1", "好的没问题"),
    ])
    cid = "c20260115100000"
    c = seed_conv(cid, rows)
    db.put_kv(f"split_checked:{cid}", 0)

    # Track every status written to summaries table for parent `cid` before split completes
    parent_statuses_before_split: list[str] = []
    from alldayrec import memory_writes
    orig_put_summary = memory_writes.put_summary

    def spy_put_summary(s, conn_arg=None):
        if s.get("conversation") == cid and len(db.conversations()) == 1:
            parent_statuses_before_split.append(s.get("status"))
        return orig_put_summary(s, conn_arg)

    monkeypatch.setattr(memory_writes, "put_summary", spy_put_summary)

    llm_calls: list[str] = []
    curate_step = 0

    async def fake_llm_call(messages, timeout=300, kind="summary", **extra):
        nonlocal curate_step
        llm_calls.append(kind)
        if kind == "summary":
            user_txt = messages[-1]["content"]
            if "喂你好我是本人" in user_txt and "开始核对发布清单" in user_txt:
                # Initial whole-conversation summary with sentinel + unmarked todo inside the 28 s call
                reply = {
                    "title": "核对发布清单",
                    "summary": "核对发布清单并接听材料审核通知。",
                    "detached_spans": [
                        {"from": "10:01:30", "to": "10:01:50", "kind": "personal_ivr", "reason": "审核材料提醒通话"},
                        {"from": "10:03:10", "to": "10:03:16", "kind": "short_call", "reason": "外卖送达"},
                    ],
                    "todos": [
                        {"owner": "我", "to": "S2", "text": "提交审核材料", "due": "明天", "due_date": "2026-01-16",
                         "due_certainty": "confirmed", "quote": "您好提醒您明天提交审核材料", "at": "10:01:39"},
                    ],
                }
            elif "喂你好我是本人" in user_txt:
                # Re-summary of the extracted 28 s short call part!
                reply = {
                    "title": "审核材料提交通知",
                    "summary": "S2 来电提醒我明天提交审核材料并确认回执。",
                    "detached_spans": [{"from": "10:01:30", "to": "10:01:50", "kind": "personal_ivr", "reason": "递归诱饵"}],
                    "todos": [
                        {"owner": "我", "to": "S2", "text": "提交审核材料", "due": "明天", "due_date": "2026-01-16",
                         "due_certainty": "confirmed", "quote": "您好提醒您明天提交审核材料", "at": "10:01:39"},
                    ],
                }
            else:
                reply = {"title": "核对发布清单分段", "summary": "继续核对发布清单与接口说明。", "detached_spans": []}
            return {"model": "fake-llm", "choices": [{"message": {"content": json.dumps(reply, ensure_ascii=False)}}]}

        assert kind == "curate"
        curate_step += 1
        if curate_step == 1:
            return {
                "model": "fake-curator",
                "choices": [{
                    "message": {
                        "content": "",
                        "tool_calls": [{
                            "id": "tc1", "type": "function",
                            "function": {
                                "name": "check_speaker_isolation",
                                "arguments": json.dumps({"start_ts": "10:01:30", "end_ts": "10:01:50"}),
                            },
                        }],
                    }
                }],
            }
        return {
            "model": "fake-curator",
            "choices": [{
                "message": {
                    "content": json.dumps({
                        "main_topic": "核对发布清单",
                        "spans": [
                            {
                                "start_ts": "10:01:30", "end_ts": "10:01:50", "action": "extract",
                                "kind": "personal_ivr", "owner_involved": True, "summary": "审核材料通知",
                                "confidence": 0.96, "independent_evidences": ["语义: 审核材料通知", "隔离度: S2 主线外 0 句"],
                            },
                            {
                                "start_ts": "10:03:10", "end_ts": "10:03:16", "action": "keep_and_highlight",
                                "kind": "short_delivery_call", "owner_involved": True, "summary": "外卖放前台",
                                "confidence": 0.91, "independent_evidences": ["语义: 外卖送达", "隔离度: S3 孤立"],
                            },
                        ],
                        "reason": "拆出审核材料通话，外卖短确认保留高亮",
                    }, ensure_ascii=False)
                }
            }],
        }

    monkeypatch.setattr(model_client, "call", fake_llm_call)
    monkeypatch.setattr(summaries.ws, "broadcast", lambda msg: anyio.sleep(0))
    monkeypatch.setattr(curator.ws, "broadcast", lambda msg: anyio.sleep(0))
    monkeypatch.setattr(people_analysis, "name_hints", lambda c, media: anyio.sleep(0))
    monkeypatch.setattr(todo_analysis, "resolve_todos", lambda c: anyio.sleep(0))
    monkeypatch.setattr(split, "SPLIT_MIN_S", 0)

    async def run():
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tg:
                tg.start_soon(summaries.summarize_loop)
                core.queue_summary(c)
                while True:
                    convs = db.conversations()
                    if len(convs) == 3 and all((x["summary"] or {}).get("status") == "done" for x in convs):
                        break
                    await anyio.sleep(0.01)
                await anyio.sleep(0.05)
                tg.cancel_scope.cancel()

    anyio.run(run)

    # P1-6 race check: parent never flashed status="done" before Curator split!
    assert "done" not in parent_statuses_before_split

    convs = sorted(db.conversations(), key=lambda x: x["start"])
    assert len(convs) == 3
    call_part = convs[1]
    tail_part = convs[2]
    assert call_part["speech_s"] < summary.MIN_SPEECH_S  # 26 s < 60 s
    # P0-1 check: 26 s extracted call part got a REAL LLM summary + kept its unmarked todo!
    assert call_part["summary"]["model"] == "fake-llm"
    assert "提交审核材料" in call_part["summary"]["summary"]
    assert [t["text"] for t in call_part["summary"]["todos"]] == ["提交审核材料"]
    assert call_part["summary"]["curated_depth"] == 1
    assert resummarize.due({**call_part, "summary": {**call_part["summary"], "prompt_version": 20}}) is None

    # P2-3 check: keep_and_highlight routed into tail_part and survived tail_part's re-summary!
    assert len(tail_part["summary"].get("curated_highlights") or []) == 1
    assert tail_part["summary"]["curated_highlights"][0]["summary"] == "外卖放前台"

    # Anti-recursion: Curator ran strictly once (2 steps), never on any curated_depth=1 child
    assert llm_calls.count("curate") == 2
    assert llm_calls.count("summary") == 4


# ==================== 5. P0-2 IDEMPOTENT UNSPLIT & P1-1 LATE_MERGE 3-PART WALL TEST ====================


def test_unsplit_curation_idempotent_second_call_and_locks_resplit(store):
    """P0-2 regression: calling unsplit_curation() twice must be a safe no-op on the 2nd call (no self-merge,
    no doubled todos, no deleted voices/stars/timelines, no self-loop alias) and lock curated_checked."""
    e1 = np.array([1.0, 0.0, 0.0], np.float32)
    e2 = np.array([0.0, 1.0, 0.0], np.float32)
    e3 = np.array([0.0, 0.0, 1.0], np.float32)
    rows = make_rows([
        (0, 20, "我", "讨论计划"),
        (25, 45, "S1", "先准备演示"),
        (60, 75, "我", "喂你好"),
        (76, 95, "S2", "您的快递明天送达"),
        (96, 110, "我", "好的谢谢"),
        (130, 150, "S1", "演示下周三发"),
    ])
    cid = "c20260115100000"
    c = seed_conv(
        cid,
        rows,
        summ={
            "status": "done",
            "title": "讨论计划",
            "prompt_version": summary.PROMPT_VERSION,
            "todos": [
                {"owner": "我", "to": "S1", "text": "准备演示", "at": rows[1]["start"]},
                {"owner": "我", "to": "S2", "text": "收快递", "at": rows[3]["start"]},
            ],
        },
        voices=[
            {"conv": cid, "label": "我", "device": DEV, "e": e1, "k": 1},
            {"conv": cid, "label": "S1", "device": DEV, "e": e2, "k": 1},
            {"conv": cid, "label": "S2", "device": DEV, "e": e3, "k": 1},
        ],
    )
    tids = db.todo_ids(cid, db.summary(cid)["todos"])
    db.mark_todos(tids, "done")
    with db.tx() as t:
        t.executemany("INSERT INTO stars (id, conv, at) VALUES (?, ?, ?)", [("r1", cid, "now"), ("r3", cid, "now")])
        db.put_timeline(cid, {"conversation": cid, "messages": []}, t)

    dec = curator.validate_decision(c, rows, {
        "spans": [{
            "start_ts": "10:01:00", "end_ts": "10:01:50", "action": "extract",
            "kind": "handsfree_call", "owner_involved": True, "summary": "快递确认电话", "confidence": 0.95,
            "independent_evidences": ["语义: 快递电话", "隔离度: S2 孤立"],
        }],
    }, tool_trace=OK_TRACE)
    applied = curator.apply_decision(c, dec, None, OK_TRACE)
    assert applied["applied"] is True and len(applied["parts"]) == 3
    p_ids = [p["id"] for p in applied["parts"]]

    # First unsplit succeeds cleanly
    merged, gone = curator.unsplit_curation(cid)
    assert len(merged) == 1 and merged[0]["id"] == cid and set(gone) == set(p_ids[1:])
    assert db.curations(cid)[0]["unsplit_at"] is not None
    # Rolled-back revision is locked in curated_checked so auto-resummarize will not immediately re-split it
    rev_after = db.kv(f"conversation_revision:{cid}")
    assert not curator.due(db.conversation(cid), {"status": "done", "detached_spans": [{"from": rows[2]["start"], "to": rows[4]["start"]}]}, rev_after)

    snap_after_first = snapshot_tables(
        ("conversations", "sentences", "summaries", "walls", "kv", "curations", "voices", "stars", "timelines", "conversation_aliases", "todo_marks")
    )

    # Second unsplit MUST be an idempotent no-op with zero corruption or self-loop alias!
    merged2, gone2 = curator.unsplit_curation(cid)
    assert (merged2, gone2) == ([], [])
    assert snapshot_tables(
        ("conversations", "sentences", "summaries", "walls", "kv", "curations", "voices", "stars", "timelines", "conversation_aliases", "todo_marks")
    ) == snap_after_first
    assert db.resolve_conversation(cid) == cid
    assert len(db.summary(cid)["todos"]) == 2
    assert db.timeline(cid) is not None
    assert db.conn().execute("SELECT count(*) FROM voices WHERE conv = ?", (cid,)).fetchone()[0] == 3


def test_late_merge_three_parts_p1_grew_before_w1_allows_p1_p2_blocks_p0_p1(store):
    """P1-1 regression: P0 | W1 | P1(grew before W1) ... P2(no wall) still allows P1+P2 merge while blocking P0+P1."""
    e1 = np.array([1.0, 0.0, 0.0], np.float32)
    r_p0 = make_rows([(0, 100, "S1", "第一段"), (200, 300, "S1", "第一段尾")])
    r_p1 = [
        {"id": "p1a", "start": iso(360), "end": iso(450), "speaker": "S1", "text": "第二段首", "source": DEV},
        {"id": "p1b", "start": iso(500), "end": iso(600), "speaker": "S1", "text": "第二段尾", "source": DEV},
    ]
    r_p2 = [
        {"id": "p2a", "start": iso(680), "end": iso(780), "speaker": "S1", "text": "第三段首", "source": DEV},
        {"id": "p2b", "start": iso(800), "end": iso(900), "speaker": "S1", "text": "第三段尾", "source": DEV},
    ]
    p0 = seed_conv("c20260115100000", r_p0, voices=[{"conv": "c20260115100000", "label": "S1", "device": DEV, "e": e1, "k": 1}])
    p1 = seed_conv("c20260115100600", r_p1, voices=[{"conv": "c20260115100600", "label": "S1", "device": DEV, "e": e1, "k": 1}])
    p2 = seed_conv("c20260115101120", r_p2, voices=[{"conv": "c20260115101120", "label": "S1", "device": DEV, "e": e1, "k": 1}])
    with db.tx() as t:
        t.execute("INSERT INTO walls VALUES (?, ?)", (DEV, iso(360)))  # W1 between P0 and P1 ONLY; NO wall between P1 and P2

    # Step 1: late row in [340, 355] attaches to P1 (nearer), growing P1.start to 340 (< W1=360) without bridging P0
    def make_span(sid, lo_s, hi_s):
        lo_ms = int((BASE + dt.timedelta(seconds=lo_s)).timestamp() * 1000)
        hi_ms = int((BASE + dt.timedelta(seconds=hi_s)).timestamp() * 1000)
        with db.tx() as t:
            t.execute(
                "INSERT INTO late_spans (id, device, start_ms, end_ms, first_ms, last_ms, status, ranges) VALUES (?, ?, ?, ?, ?, ?, 'processing', ?)",
                (sid, DEV, lo_ms, hi_ms, lo_ms, hi_ms, json.dumps([[lo_ms, hi_ms]])),
            )
        return dict(db.conn().execute("SELECT * FROM late_spans WHERE id = ?", (sid,)).fetchone())

    vecs = {p0["id"]: {"S1": e1}, p1["id"]: {"S1": e1}, p2["id"]: {"S1": e1}}
    ch1, rm1 = late_merge.attach(
        make_span(1, 338, 358),
        [{"id": "late1", "start": iso(340), "end": iso(355), "speaker": "S1", "text": "晚到前延", "source": DEV}],
        {"S1": e1},
        vecs,
    )
    assert rm1 == [] and [x["id"] for x in ch1] == [p1["id"]]
    assert db.conversation(p1["id"])["start"] == iso(340)  # P1 now straddles W1 (340 < 360 < 600)

    # Step 2: late row in [620, 660] bridges P1 (end 600) and P2 (start 680) -> P1+P2 MUST merge, P0 MUST stay separate!
    ch2, rm2 = late_merge.attach(
        make_span(2, 615, 665),
        [{"id": "late2", "start": iso(620), "end": iso(660), "speaker": "S1", "text": "桥接无墙两段", "source": DEV}],
        {"S1": e1},
        vecs,
    )
    assert rm2 == [p2["id"]]
    assert {c["id"] for c in db.conversations()} == {p0["id"], p1["id"]}
    assert db.resolve_conversation(p2["id"]) == p1["id"]


# ==================== 6. P1-6 TENANT ISOLATION & CURATED_HIGHLIGHTS REDO PRESERVATION ====================


def test_tenant_curator_isolation_and_single_tenant_env(tmp_path, monkeypatch):
    """P1-6: multi-tenant defaults off per tenant (protecting other tenants even if CURATOR_ENABLED=1)."""
    t_on = tenant.Tenant("owner", "tok1", tmp_path / "a", tmp_path / "a", curator=True)
    t_off = tenant.Tenant("friend", "tok2", tmp_path / "b", tmp_path / "b", curator=False)
    monkeypatch.setattr(core, "TENANTS", [t_on, t_off])
    monkeypatch.setenv("CURATOR_ENABLED", "1")
    assert tenant.call(t_on, curator.enabled) is True
    assert tenant.call(t_off, curator.enabled) is False, "multi-tenant must never enable curator for opted-out tenants"

    # Global emergency kill switch CURATOR_ENABLED=0 disables even opted-in tenant
    monkeypatch.setenv("CURATOR_ENABLED", "0")
    assert tenant.call(t_on, curator.enabled) is False

    # Single-tenant setup may opt in via CURATOR_ENABLED=1
    monkeypatch.setattr(core, "TENANTS", [t_off])
    monkeypatch.setenv("CURATOR_ENABLED", "1")
    assert tenant.call(t_off, curator.enabled) is True


def test_curated_highlights_preserved_across_resummarize(store, monkeypatch):
    """P1-6: redoing a conversation's summary retains existing curated_highlights."""
    rows = make_rows([(0, 35, "我", "讨论接口"), (40, 75, "S1", "好的确认")])
    cid = "c20260115100000"
    hl = [{"from": rows[0]["start"], "to": rows[0]["start"], "kind": "short_delivery_call", "summary": "外卖到达", "confidence": 0.9, "source": "curator"}]
    c = seed_conv(cid, rows, summ={"status": "done", "title": "旧标题", "curated_highlights": hl})
    db.put_kv(f"curated_checked:{cid}", 0)

    async def fake_summarize(conv_arg, tags):
        return summary.result(conv_arg, rows, {"title": "新标题", "summary": "新摘要。"}, {"model": "m"})

    monkeypatch.setattr(summaries, "summarize", fake_summarize)
    monkeypatch.setattr(summaries.ws, "broadcast", lambda msg: anyio.sleep(0))
    monkeypatch.setattr(people_analysis, "name_hints", lambda c, media: anyio.sleep(0))
    monkeypatch.setattr(todo_analysis, "resolve_todos", lambda c: anyio.sleep(0))
    monkeypatch.setattr(split, "SPLIT_MIN_S", 0)

    async def run():
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tg:
                tg.start_soon(summaries.summarize_loop)
                core.queue_summary(c, keep=True)
                while (db.summary(cid) or {}).get("title") != "新标题":
                    await anyio.sleep(0.01)
                tg.cancel_scope.cancel()

    anyio.run(run)
    assert db.summary(cid)["curated_highlights"] == hl


# ==================== 7. P1-5 & P2-4 OFFLINE / ON-DEMAND CLI ====================


def test_direct_python_backfill_dry_run_is_zero_write(store, monkeypatch):
    """P1-5: calling curator.backfill(..., apply=False) directly from Python performs zero DB writes (incl. calls)."""
    rows = make_rows([
        (0, 20, "我", "看文档"),
        (25, 45, "S1", "继续看"),
        (70, 85, "我", "喂您好"),
        (88, 105, "S2", "您好提醒您核对账单"),
        (108, 120, "我", "好的谢谢"),
        (150, 170, "S1", "继续下一节"),
    ])
    cid = "c20260115100000"
    seed_conv(cid, rows, summ={"status": "done", "title": "看文档", "prompt_version": 20})
    before = snapshot_tables()

    async def fake_complete(messages, timeout=120, kind="summary", **extra):
        db.add_call(kind, "m", None, 10)  # must be suppressed during dry-run!
        return {"detached_spans": [{"from": "10:01:10", "to": "10:02:00", "kind": "personal_ivr", "reason": "账单"}]}, {"model": "m"}

    step = 0

    async def fake_call(messages, timeout=180, kind="curate", **extra):
        nonlocal step
        db.add_call(kind, "m", None, 10)  # must be suppressed during dry-run!
        step += 1
        if step == 1:
            return {"model": "m", "choices": [{"message": {"content": "", "tool_calls": [
                {"id": "t1", "type": "function", "function": {"name": "get_neighbor_context", "arguments": "{}"}}
            ]}}]}
        return {"model": "m", "choices": [{"message": {"content": json.dumps({
            "spans": [{
                "start_ts": "10:01:10", "end_ts": "10:02:00", "action": "extract",
                "kind": "personal_ivr", "owner_involved": True, "summary": "账单核对",
                "confidence": 0.95, "independent_evidences": ["语义: 账单", "邻居: 独立"],
            }]
        }, ensure_ascii=False)}}]}

    monkeypatch.setattr(model_client, "complete", fake_complete)
    monkeypatch.setattr(model_client, "call", fake_call)

    res = anyio.run(lambda: curator.backfill(conv_ids=[cid], apply=False))
    assert res[0]["status"] == "dry_run" and res[0]["cuts"] == [rows[2]["start"], rows[5]["start"]]
    assert snapshot_tables() == before


def test_cli_fail_fast_missing_llm_env_dry_run_and_apply_inline_summarize(tmp_path, monkeypatch, capsys):
    """P1-5 + P2-4: CLI fails fast when LLM_* env missing; dry-run writes 0 bytes; --apply --summarize-inline finishes parts."""
    db_path = tmp_path / "hist.db"
    db.open_db(db_path)
    rows = make_rows([
        (0, 20, "我", "看需求文档"),
        (25, 45, "S1", "这里需要补说明"),
        (70, 85, "我", "喂您好"),
        (88, 105, "S2", "您好提醒您核对账单信息"),
        (108, 120, "我", "好的收到谢谢"),
        (150, 170, "S1", "我们继续看下一节"),
    ])
    cid = "c20260115100000"
    seed_conv(cid, rows, summ={"status": "done", "title": "看需求文档", "summary": "讨论需求。", "prompt_version": 20})
    before = snapshot_tables()
    db.close_thread()

    # Missing LLM_* fails fast before opening DB or doing work
    for k in ("LLM_BASE_URL", "LLM_API_KEY", "LLM_MODEL"):
        monkeypatch.delenv(k, raising=False)
    with pytest.raises(SystemExit, match="LLM_BASE_URL"):
        curator.main(["--conv", cid, "--db", str(db_path)])

    monkeypatch.setenv("LLM_BASE_URL", "http://127.0.0.1:9/v1")
    monkeypatch.setenv("LLM_API_KEY", "dummy")
    monkeypatch.setenv("LLM_MODEL", "dummy")

    async def fake_complete(messages, timeout=120, kind="summary", **extra):
        if kind == "curate_sentinel":
            return {
                "main_topic": "看需求文档",
                "detached_spans": [{"from": "10:01:10", "to": "10:02:00", "kind": "personal_ivr", "reason": "账单提醒语音"}],
            }, {"model": "fake-sentinel"}
        # Real inline summary.summarize() calls model_client.complete(..., kind="summary")!
        return {"title": "离线补拆摘要", "summary": "离线补拆完成。", "detached_spans": []}, {"model": "fake-sum"}

    curate_step = 0

    async def fake_call(messages, timeout=180, kind="curate", **extra):
        nonlocal curate_step
        curate_step += 1
        if curate_step % 2 == 1:
            return {"model": "fake-curator", "choices": [{"message": {"content": "", "tool_calls": [
                {"id": f"t{curate_step}", "type": "function", "function": {"name": "get_neighbor_context", "arguments": "{}"}}
            ]}}]}
        return {
            "model": "fake-curator",
            "choices": [{
                "message": {
                    "content": json.dumps({
                        "main_topic": "看需求文档",
                        "spans": [{
                            "start_ts": "10:01:10", "end_ts": "10:02:00", "action": "extract",
                            "kind": "personal_ivr", "owner_involved": True, "summary": "账单提醒语音", "confidence": 0.95,
                            "independent_evidences": ["语义: 账单提醒", "隔离度: S2 仅在窗内"],
                        }],
                        "reason": "确认拆出",
                    }, ensure_ascii=False)
                }
            }],
        }

    monkeypatch.setattr(model_client, "complete", fake_complete)
    monkeypatch.setattr(model_client, "call", fake_call)
    monkeypatch.setattr(curator.ws, "broadcast", lambda msg: anyio.sleep(0))

    # 1) Default dry-run through `alldayrec curate` entrypoint: zero DB writes
    monkeypatch.setattr(
        sys, "argv",
        ["alldayrec", "curate", "--since", "2026-01-15", "--until", "2026-01-15", "--db", str(db_path), "--json"],
    )
    cli_main.main()
    dry_out = json.loads(capsys.readouterr().out)
    assert len(dry_out) == 1 and dry_out[0]["status"] == "dry_run" and dry_out[0]["cuts"] == [rows[2]["start"], rows[5]["start"]]
    db.open_db(db_path)
    assert snapshot_tables() == before
    db.close_thread()

    # 2) Explicit --apply --summarize-inline: splits AND finishes all 3 parts' summaries (not stuck pending!)
    res = curator.main(["--conv", cid, "--db", str(db_path), "--apply", "--summarize-inline", "--json"])
    capsys.readouterr()
    assert len(res) == 1 and res[0]["status"] == "applied" and len(res[0]["parts"]) == 3
    assert len(res[0]["resummarized"]) == 3 and all(x["status"] == "done" for x in res[0]["resummarized"])

    db.open_db(db_path)
    convs = db.conversations()
    assert len(convs) == 3
    assert all(c["summary"]["status"] == "done" and c["summary"]["title"] == "离线补拆摘要" for c in convs)
    assert [curator.depth(p) for p in res[0]["parts"]] == [1, 1, 1]
    db.close_thread()

    # 3) Running again skips because curated_depth=1
    res_again = curator.main(["--conv", cid, "--db", str(db_path), "--json"])
    capsys.readouterr()
    assert res_again[0]["status"] == "skipped" and res_again[0]["reason"] == "curated_depth_nonzero"
    db.close_thread()


def test_curator_fail_closed_on_llm_error_and_stale_revision(store, monkeypatch):
    rows = make_rows([
        (0, 20, "我", "讨论接口"),
        (30, 50, "我", "喂你好确认订单"),
        (55, 75, "S2", "您好订单已确认"),
        (90, 110, "S1", "继续看下个问题"),
    ])
    cid = "c20260115100000"
    c = seed_conv(
        cid,
        rows,
        summ={"status": "done", "title": "讨论接口", "detached_spans": [{"from": rows[1]["start"], "to": rows[2]["start"], "kind": "handsfree_call", "reason": "订单"}]},
    )

    async def boom(*args, **kwargs):
        raise RuntimeError("synthetic network error")

    monkeypatch.setattr(model_client, "call", boom)
    res = anyio.run(lambda: curator.curate(c, db.summary(cid), None))
    assert res["applied"] is False and res["action"] == "error"
    assert len(db.conversations()) == 1 and db.conn().execute("SELECT count(*) FROM walls").fetchone()[0] == 0

    dec = curator.validate_decision(c, rows, {
        "spans": [{
            "start_ts": "10:00:30", "end_ts": "10:01:15", "action": "extract",
            "kind": "handsfree_call", "owner_involved": True, "summary": "订单确认", "confidence": 0.9,
            "independent_evidences": ["证据1", "证据2"],
        }],
    }, tool_trace=OK_TRACE)
    db.put_kv(f"conversation_revision:{cid}", 5)
    stale = curator.apply_decision(c, dec, revision=4, tool_trace=OK_TRACE)
    assert stale["applied"] is False and stale["action"] == "stale"
    assert len(db.conversations()) == 1


def test_midnight_crossing_timestamp_parsing():
    conv = {"id": "c_mid", "start": "2026-01-15T23:55:00.000", "end": "2026-01-16T00:15:00.000"}
    assert curator.parse_ts(conv, "23:57:10") == dt.datetime(2026, 1, 15, 23, 57, 10)
    assert curator.parse_ts(conv, "00:05:20") == dt.datetime(2026, 1, 16, 0, 5, 20)


def test_cli_dry_run_non_wal_file_byte_identical_and_worker_thread_readonly(tmp_path, monkeypatch, capsys):
    """R3 P1 regression: CLI dry-run on a clean DELETE-journal SQLite copy must keep the file byte-identical
    with zero -wal/-shm sidecars created, and any write from an anyio.to_thread worker thread must fail readonly."""
    db_path = tmp_path / "nonwal.db"
    db.open_db(db_path)
    rows = make_rows([
        (0, 20, "我", "讨论文档"),
        (25, 45, "S1", "继续核对"),
        (70, 85, "我", "喂您好"),
        (88, 105, "S2", "您好核对账单"),
        (108, 120, "我", "好的谢谢"),
        (150, 170, "S1", "继续下一节"),
    ])
    cid = "c20260115100000"
    seed_conv(cid, rows, summ={"status": "done", "title": "讨论文档", "prompt_version": 20})
    # Switch cleanly to DELETE journal mode and chmod 0o444 so file is strictly read-only with no -wal/-shm
    db.conn().execute("PRAGMA wal_checkpoint(TRUNCATE)")
    db.conn().execute("PRAGMA journal_mode=DELETE")
    db.close_thread()
    db_path.chmod(0o444)

    before_files = sorted(p.name for p in tmp_path.iterdir())
    assert before_files == ["nonwal.db"]
    before_bytes = db_path.read_bytes()

    monkeypatch.setenv("LLM_BASE_URL", "http://127.0.0.1:9/v1")
    monkeypatch.setenv("LLM_API_KEY", "dummy")
    monkeypatch.setenv("LLM_MODEL", "dummy")

    worker_readonly_verified = False
    orig_dispatch = curator._dispatch_tool

    def spy_dispatch(fn, args, conv, rows_arg, cand_windows):
        nonlocal worker_readonly_verified
        # Runs inside the anyio.to_thread worker thread: attempting any write on db.conn() must fail readonly!
        with pytest.raises(sqlite3.OperationalError, match="readonly"):
            db.conn().execute("CREATE TABLE should_fail (x INT)")
        worker_readonly_verified = True
        return orig_dispatch(fn, args, conv, rows_arg, cand_windows)

    async def fake_complete(messages, timeout=120, kind="summary", **extra):
        return {"detached_spans": [{"from": "10:01:10", "to": "10:02:00", "kind": "personal_ivr", "reason": "账单"}]}, {"model": "m"}

    step = 0

    async def fake_call(messages, timeout=180, kind="curate", **extra):
        nonlocal step
        step += 1
        if step == 1:
            return {"model": "m", "choices": [{"message": {"content": "", "tool_calls": [
                {"id": "t1", "type": "function", "function": {"name": "get_neighbor_context", "arguments": "{}"}}
            ]}}]}
        return {"model": "m", "choices": [{"message": {"content": json.dumps({
            "spans": [{
                "start_ts": "10:01:10", "end_ts": "10:02:00", "action": "extract",
                "kind": "personal_ivr", "owner_involved": True, "summary": "账单核对",
                "confidence": 0.95, "independent_evidences": ["语义: 账单", "邻居: 独立"],
            }]
        }, ensure_ascii=False)}}]}

    monkeypatch.setattr(curator, "_dispatch_tool", spy_dispatch)
    monkeypatch.setattr(model_client, "complete", fake_complete)
    monkeypatch.setattr(model_client, "call", fake_call)

    res = curator.main(["--conv", cid, "--db", str(db_path), "--json"])
    capsys.readouterr()
    assert worker_readonly_verified is True
    assert res[0]["status"] == "dry_run" and res[0]["cuts"] == [rows[2]["start"], rows[5]["start"]]
    assert sorted(p.name for p in tmp_path.iterdir()) == before_files, "dry-run must not create -wal/-shm sidecars"
    assert db_path.read_bytes() == before_bytes, "dry-run must keep the SQLite file byte-identical on disk"


def test_recap_day_index_includes_short_curated_part(store):
    """R3 P2: recap light directory uses summary.min_speech_s(c) so extracted 20-59 s calls appear while plain fragments stay hidden."""
    short_curated = make_rows([(0, 12, "我", "喂你好"), (14, 28, "S2", "核对账单完成")])
    short_plain = make_rows([(200, 212, "我", "嗯好的"), (214, 226, "S1", "行")])
    seed_conv("c20260115100000", short_curated, summ={"status": "done", "title": "账单确认通话", "topics": []})
    seed_conv("c20260115100320", short_plain, summ={"status": "done", "title": "零碎片段", "topics": []})
    db.put_kv("curated_depth:c20260115100000", 1)

    directory = recap.day_index("2026-01-15")
    assert [d["id"] for d in directory] == ["c20260115100000"]
    assert directory[0]["title"] == "账单确认通话"


def test_live_spans_marked_during_curator_not_overwritten(store, monkeypatch):
    """R3 P2: if the user marks 改回现场 (live_spans) while Curator is running and Curator does not split, the mark survives."""
    rows = make_rows([(0, 35, "我", "看一段视频"), (40, 75, "S1", "讨论一下")])
    cid = "c20260115100000"
    c = seed_conv(cid, rows, summ={"status": "done", "title": "旧标题", "media_spans": [{"from": rows[0]["start"], "to": rows[0]["start"]}]})

    async def fake_summarize(conv_arg, tags):
        return summary.result(
            conv_arg,
            rows,
            {
                "title": "新标题",
                "summary": "讨论视频内容。",
                "media_spans": [{"from": rows[0]["start"][11:19], "to": rows[0]["start"][11:19]}],
                "detached_spans": [{"from": rows[1]["start"][11:19], "to": rows[1]["start"][11:19], "kind": "ambiguous", "reason": "疑似"}],
            },
            {"model": "m"},
        )

    async def fake_curate(conv_arg, summ, revision, **kwargs):
        # User clicks 改回现场 while Curator is running
        cur_s = db.summary(cid)
        db.put_summary({**cur_s, "live_spans": [{"from": rows[0]["start"], "to": rows[0]["start"], "kind": "media"}]})
        return {"applied": True, "action": "dismiss", "parts": [], "cuts": [], "highlights": []}

    monkeypatch.setattr(summaries, "summarize", fake_summarize)
    monkeypatch.setattr(curator, "curate", fake_curate)
    monkeypatch.setattr(summaries.ws, "broadcast", lambda msg: anyio.sleep(0))
    monkeypatch.setattr(people_analysis, "name_hints", lambda c, media: anyio.sleep(0))
    monkeypatch.setattr(todo_analysis, "resolve_todos", lambda c: anyio.sleep(0))
    monkeypatch.setattr(split, "SPLIT_MIN_S", 0)

    async def run():
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tg:
                tg.start_soon(summaries.summarize_loop)
                core.queue_summary(c, keep=True)
                while (db.summary(cid) or {}).get("title") != "新标题":
                    await anyio.sleep(0.01)
                tg.cancel_scope.cancel()

    anyio.run(run)
    s = db.summary(cid)
    assert s["live_spans"] == [{"from": rows[0]["start"], "to": rows[0]["start"], "kind": "media"}]
    assert s["media_spans"] == []


def test_pending_split_part_preserves_todos_and_highlights_across_resummarize_and_restart(store, monkeypatch):
    """P1-2 regression: pending split parts keep migrated todos, curated_highlights, prompt_version and curated_depth
    both when POST /api/conversation/{id}/summarize runs and when summary_worker() restarts."""
    rows = make_rows([
        (0, 20, "我", "讨论计划"),
        (30, 50, "我", "喂你好核对账单"),
        (52, 70, "S2", "您好请明天缴纳账单"),
        (100, 115, "S1", "继续看下个模块"),
        (130, 134, "S3", "外卖放前台了"),
        (136, 140, "我", "好的谢谢"),
        (160, 180, "S1", "今天先到这里"),
    ])
    cid = "c20260115100000"
    c = seed_conv(
        cid,
        rows,
        summ={
            "status": "done",
            "title": "讨论计划",
            "prompt_version": summary.PROMPT_VERSION,
            "todos": [{"owner": "我", "to": "S2", "text": "缴纳账单", "at": rows[2]["start"]}],
        },
    )
    dec = curator.validate_decision(
        c,
        rows,
        {
            "spans": [
                {
                    "start_ts": "10:00:30", "end_ts": "10:01:10", "action": "extract",
                    "kind": "personal_ivr", "owner_involved": True, "summary": "账单提醒", "confidence": 0.95,
                    "independent_evidences": ["语义: 账单提醒", "隔离度: S2 孤立"],
                },
                {
                    "start_ts": "10:02:10", "end_ts": "10:02:20", "action": "keep_and_highlight",
                    "kind": "short_delivery_call", "owner_involved": True, "summary": "外卖放前台", "confidence": 0.91,
                    "independent_evidences": ["语义: 外卖送达", "隔离度: S3 孤立"],
                },
            ]
        },
        tool_trace=OK_TRACE,
    )
    applied = curator.apply_decision(c, dec, None, OK_TRACE)
    assert applied["applied"] is True and len(applied["parts"]) == 3
    call_pid = applied["parts"][1]["id"]
    tail_pid = applied["parts"][2]["id"]
    assert db.summary(call_pid)["status"] == "pending" and len(db.summary(call_pid)["todos"]) == 1
    assert db.summary(tail_pid)["status"] == "pending" and len(db.summary(tail_pid)["curated_highlights"]) == 1

    # 1) POST /api/conversation/{id}/summarize (keep=True) must NOT wipe highlight-only pending stub
    anyio.run(routes_api.resummarize, tail_pid)
    s_tail = db.summary(tail_pid)
    assert s_tail["status"] == "pending"
    assert len(s_tail["curated_highlights"]) == 1 and s_tail["curated_highlights"][0]["summary"] == "外卖放前台"
    assert s_tail["curated_depth"] == 1 and s_tail["prompt_version"] == summary.PROMPT_VERSION

    # 2) summary_worker() restart scan must NOT wipe migrated todos or curated_highlights on pending parts
    async def noop_loop(gate_tg=None):
        return

    monkeypatch.setattr(summaries, "summarize_loop", noop_loop)
    anyio.run(summaries.summary_worker)
    assert [t["text"] for t in db.summary(call_pid)["todos"]] == ["缴纳账单"]
    assert db.summary(tail_pid)["curated_highlights"][0]["summary"] == "外卖放前台"
    assert db.summary(call_pid)["curated_depth"] == 1 and db.summary(tail_pid)["curated_depth"] == 1


def test_cli_tenant_preserves_media_view_and_db_flag_ignores_env_server_url(tmp_path, monkeypatch, capsys):
    """P1-3 + P2-3 regressions:
      1. --tenant with tenants.json `media_view: true` preserves Tenant config and writes MEDIA_VERSION (23).
      2. Explicit --db ignores LIVE_RECORD_URL env var so offline copies never poke the live server.
    """
    t_dir = tmp_path / "owner"
    t_dir.mkdir()
    db_path = t_dir / "live.db"
    db.open_db(db_path)
    rows = make_rows([
        (0, 20, "我", "讨论方案"),
        (25, 45, "S1", "继续"),
        (70, 85, "我", "喂你好"),
        (88, 105, "S2", "您好提醒您核对账单"),
        (108, 120, "我", "好的谢谢"),
        (150, 170, "S1", "继续下节"),
    ])
    cid = "c20260115100000"
    seed_conv(cid, rows, summ={"status": "done", "title": "讨论方案", "prompt_version": 20})
    db.close_thread()

    tenants_file = tmp_path / "tenants.json"
    tenants_file.write_text(json.dumps([{
        "id": "owner", "token": "tok", "data": str(t_dir), "recordings": str(t_dir),
        "media_view": True, "lang": "zh", "curator": True,
    }]))
    tenants_file.chmod(0o600)
    real_tenant_load = tenant.load
    monkeypatch.setattr(tenant, "FILE", tenants_file)
    monkeypatch.setattr(tenant, "load", lambda path=tenants_file: real_tenant_load(tenants_file))

    monkeypatch.setenv("LLM_BASE_URL", "http://127.0.0.1:9/v1")
    monkeypatch.setenv("LLM_API_KEY", "dummy")
    monkeypatch.setenv("LLM_MODEL", "dummy")

    async def fake_complete(messages, timeout=120, kind="summary", **extra):
        if kind == "curate_sentinel":
            return {"detached_spans": [{"from": "10:01:10", "to": "10:02:00", "kind": "personal_ivr", "reason": "账单"}]}, {"model": "m"}
        return {"title": "媒体视图摘要", "summary": "测试。", "broadcast_spans": [], "detached_spans": []}, {"model": "m"}

    step = 0

    async def fake_call(messages, timeout=180, kind="curate", **extra):
        nonlocal step
        step += 1
        if step % 2 == 1:
            return {"model": "m", "choices": [{"message": {"content": "", "tool_calls": [
                {"id": f"t{step}", "type": "function", "function": {"name": "get_neighbor_context", "arguments": "{}"}}
            ]}}]}
        return {"model": "m", "choices": [{"message": {"content": json.dumps({
            "spans": [{
                "start_ts": "10:01:10", "end_ts": "10:02:00", "action": "extract",
                "kind": "personal_ivr", "owner_involved": True, "summary": "账单提醒",
                "confidence": 0.95, "independent_evidences": ["语义: 账单", "邻居: 独立"],
            }]
        }, ensure_ascii=False)}}]}

    monkeypatch.setattr(model_client, "complete", fake_complete)
    monkeypatch.setattr(model_client, "call", fake_call)
    monkeypatch.setattr(curator.ws, "broadcast", lambda msg: anyio.sleep(0))

    # 1) --tenant owner --apply --summarize-inline must keep media_view=True and write MEDIA_VERSION (23)
    res = curator.main(["--tenant", "owner", "--conv", cid, "--apply", "--summarize-inline", "--json"])
    capsys.readouterr()
    assert len(res) == 1 and res[0]["status"] == "applied"
    db.open_db(db_path)
    convs = db.conversations()
    assert len(convs) == 3
    assert all(c["summary"]["prompt_version"] == summary.MEDIA_VERSION and "broadcast_spans" in c["summary"] for c in convs)
    db.close_thread()

    # 2) Explicit --db with LIVE_RECORD_URL set must NOT trigger remote HTTP notifications
    copy_db = tmp_path / "offline_copy.db"
    db.open_db(copy_db)
    seed_conv(cid, rows, summ={"status": "done", "title": "副本", "prompt_version": 20})
    db.close_thread()
    remote_calls = []
    monkeypatch.setenv("LIVE_RECORD_URL", "http://127.0.0.1:8770")
    monkeypatch.setattr(curator, "_trigger_remote_resummarize", lambda *a: remote_calls.append(a) or [])
    res2 = curator.main(["--db", str(copy_db), "--conv", cid, "--apply", "--json"])
    capsys.readouterr()
    assert res2[0]["status"] == "applied" and remote_calls == []
    db.close_thread()


def test_p2_same_matter_no_chain_merge_and_part0_drops_stale_highlights(store):
    """P2-2 + P2-5 regressions:
      1. Merging Span1+Span2 (same_matter=True, S2) must NOT chain-merge Span3 (same_matter=False, distinct S3).
      2. Re-splitting a conversation carrying old curated_highlights drops stale highlights from parts[0].
    """
    rows = make_rows([
        (0, 15, "我", "讨论方案"),
        (30, 42, "我", "喂断线了"),
        (43, 52, "S2", "我再打给你"),
        (80, 95, "我", "接通了继续"),
        (96, 110, "S2", "订单号已确认"),
        (140, 155, "我", "喂物业你好"),
        (156, 175, "S3", "明天上午来维修"),
        (210, 230, "S1", "继续讨论"),
    ])
    cid = "c20260115100000"
    c = seed_conv(
        cid,
        rows,
        summ={
            "status": "done",
            "title": "讨论方案",
            "curated_highlights": [{"from": rows[0]["start"], "to": rows[0]["start"], "kind": "short_call", "summary": "旧高亮", "confidence": 0.9, "source": "curator"}],
        },
    )
    dec = curator.validate_decision(
        c,
        rows,
        {
            "spans": [
                {
                    "start_ts": "10:00:30", "end_ts": "10:00:52", "action": "extract",
                    "kind": "handsfree_call", "owner_involved": True, "same_matter": True,
                    "summary": "订单通话1", "confidence": 0.9, "independent_evidences": ["语义: 断线", "隔离度: S2"],
                },
                {
                    "start_ts": "10:01:20", "end_ts": "10:01:50", "action": "extract",
                    "kind": "handsfree_call", "owner_involved": True, "same_matter": True,
                    "summary": "订单通话2", "confidence": 0.95, "independent_evidences": ["语义: 订单确认", "隔离度: S2"],
                },
                {
                    "start_ts": "10:02:20", "end_ts": "10:02:55", "action": "extract",
                    "kind": "handsfree_call", "owner_involved": True, "same_matter": False,
                    "summary": "物业维修电话", "confidence": 0.94, "independent_evidences": ["语义: 维修", "隔离度: S3"],
                },
            ]
        },
        tool_trace=OK_TRACE,
    )
    extracts = [s for s in dec["spans"] if s["action"] == "extract"]
    assert len(extracts) == 2
    assert (extracts[0]["first_idx"], extracts[0]["last_idx"]) == (1, 4)
    assert (extracts[1]["first_idx"], extracts[1]["last_idx"]) == (5, 6)

    applied = curator.apply_decision(c, dec, None, OK_TRACE)
    assert applied["applied"] is True
    assert "curated_highlights" not in (db.summary(cid) or {}), "stale highlights must not linger on parts[0]"


def test_keep_highlights_before_first_summary_does_not_publish(store):
    rows = make_rows([(0, 35, "S1", "Test question"), (40, 75, "S2", "Test reply")])
    c = seed_conv("c20260115100000", rows)
    highlight = dict(kind="short_delivery_call", summary="Delivery", confidence=0.9, to=rows[1]["start"])
    highlight["from"] = rows[0]["start"]
    result = curator.apply_decision(c, {"action": "keep_and_highlight", "highlights": [highlight]}, None, [])
    assert result["applied"]
    assert db.summary(c["id"])["curated_highlights"] == [{**highlight, "source": "curator"}]
    assert db.kv("summary_commit_seq") is None
