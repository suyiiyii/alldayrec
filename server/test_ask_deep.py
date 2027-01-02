"""Comprehensive tests for SU-1782 / SU-1927 multi-day deep ask (Route B), P0 tool fixes,
end-to-end cancellation propagation, VOICE isolation, 4-level verified citations, 35s timeout
partial Reduce, memory_capture dual-mode fusion, multi-tenant catalog cache isolation,
POST /api/ask/stream SSE contract, and ask_eval Q16-Q20."""
import datetime as dt
import json
import re
import time
import urllib.error

import anyio
import httpx2
import pytest
from fastapi.testclient import TestClient

from alldayrec import ask
from alldayrec import ask_deep
from alldayrec import ask_eval
from alldayrec import core
from alldayrec import db
from alldayrec import memory
from alldayrec import model_client
from alldayrec import net
from alldayrec import routes_api
from alldayrec import server
from alldayrec import tenant


def _seed_conv(cid: str, start: str, end: str, rows: list[tuple[str, str, str]], *,
               device: str = "phone", summ: dict | None = None, participants: list[str] | None = None):
    parts = participants or sorted({spk for _, spk, _ in rows} | {"我"})
    with db.tx() as c:
        db.insert_conversation(c, dict(
            id=cid, start=start, end=end, participants=parts,
            speech_s=max(60, len(rows) * 10), sentences=len(rows), device=device,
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


def _parse_sse(text: str) -> list[tuple[str, dict]]:
    out = []
    for block in re.split(r"\r?\n\r?\n", text.strip()):
        if not block.strip():
            continue
        ev, data_lines = "message", []
        for line in block.splitlines():
            if line.startswith("event:"):
                ev = line[6:].strip()
            elif line.startswith("data:"):
                data_lines.append(line[5:].strip())
        if data_lines:
            out.append((ev, json.loads("\n".join(data_lines))))
    return out


# ---------------------------------------------------------------------------
# P0: t_todos 20k truncation fix, t_person pagination, cross-month t_decisions
# ---------------------------------------------------------------------------

def test_p0_t_todos_no_20k_json_truncation_and_full_pagination(tmp_path):
    db.open_db(tmp_path / "todos.db")
    t0 = dt.datetime(2026, 9, 1, 9, 0, 0)
    # Seed 110 todos with long quotes so raw JSON exceeds TOOL_CHARS (20,000)
    todos = [
        {
            "owner": "我",
            "to": "同事A",
            "text": f"完成第 {i:03d} 项硬件测试与文档归档任务",
            "due": "下周",
            "quote": f"第 {i:03d} 句很长的原话内容，" + "详细说明测试步骤和验收条件" * 8,
            "at": (t0 + dt.timedelta(seconds=i)).isoformat(timespec="milliseconds"),
        }
        for i in range(110)
    ]
    _seed_conv(
        "c20260901090000", t0.isoformat(timespec="milliseconds"),
        (t0 + dt.timedelta(minutes=30)).isoformat(timespec="milliseconds"),
        [(t0.isoformat(timespec="milliseconds"), "我", "梳理所有待办")],
        summ={"title": "待办盘点", "summary": "梳理 110 条待办", "todos": todos},
    )

    # 1) Backward-compatible default list return still works
    raw_list = ask.t_todos("2026-09-01", "2026-09-02")
    assert isinstance(raw_list, list) and len(raw_list) == 80

    # 2) run_tool("todos", ...) never returns waist-chopped invalid JSON when > TOOL_CHARS
    out, res = ask.run_tool("todos", json.dumps({"after": "2026-09-01", "before": "2026-09-02", "limit": 110}))
    assert len(out) <= ask.TOOL_CHARS
    parsed = json.loads(out)  # MUST be valid, non-truncated JSON!
    assert isinstance(parsed, dict) and parsed["total"] == 110 and parsed["returned"] == len(parsed["items"])

    # 3) Compact pagination recovers all 110 items cleanly
    collected = []
    offset = 0
    while True:
        page = ask.t_todos("2026-09-01", "2026-09-02", limit=60, offset=offset, compact=True)
        assert len(json.dumps(page, ensure_ascii=False)) <= ask.TOOL_CHARS
        collected.extend(page["items"])
        if not page["has_more"]:
            break
        offset += page["returned"]
    assert len(collected) == 110
    assert len({x["todo_id"] for x in collected}) == 110


def test_p0_t_person_pagination_and_date_filter(tmp_path):
    db.open_db(tmp_path / "person.db")
    base = dt.datetime(2026, 7, 1, 10, 0, 0)
    for i in range(25):
        day = base + dt.timedelta(days=i * 4)
        cid = "c" + day.strftime("%Y%m%d%H%M%S")
        _seed_conv(
            cid,
            day.isoformat(timespec="milliseconds"),
            (day + dt.timedelta(minutes=10)).isoformat(timespec="milliseconds"),
            [(day.isoformat(timespec="milliseconds"), "老王", f"第 {i} 次讨论项目")],
            participants=["我", "老王"],
            summ={"title": f"讨论 #{i}", "summary": f"和老王第 {i} 次聊", "people": [{"who": "老王", "points": [f"观点 {i}"]}]},
        )

    p0 = ask.t_person("老王")
    assert p0["count"] == 25 and len(p0["recent"]) == 12 and p0["has_more"] is True and p0["offset"] == 0
    p1 = ask.t_person("老王", limit=12, offset=12)
    assert len(p1["recent"]) == 12 and p1["has_more"] is True
    p2 = ask.t_person("老王", limit=12, offset=24)
    assert len(p2["recent"]) == 1 and p2["has_more"] is False
    all_ids = [x["id"] for x in p0["recent"] + p1["recent"] + p2["recent"]]
    assert len(set(all_ids)) == 25

    # Date filter covers early month without hitting recent[:12] wall
    july = ask.t_person("老王", after="2026-07-01", before="2026-08-01", limit=20)
    assert july["count"] == 25 and july["filtered_count"] == 8
    assert all(x["start"].startswith("2026-07") for x in july["recent"])

    # P2-2: large limit with verbose points packs under TOOL_CHARS without chopping JSON
    long_base = dt.datetime(2026, 6, 1, 9, 0, 0)
    for i in range(25):
        day = long_base + dt.timedelta(days=i)
        cid = "c" + day.strftime("%Y%m%d%H%M%S")
        _seed_conv(
            cid,
            day.isoformat(timespec="milliseconds"),
            (day + dt.timedelta(minutes=5)).isoformat(timespec="milliseconds"),
            [(day.isoformat(timespec="milliseconds"), "大话王", "长篇大论")],
            participants=["我", "大话王"],
            summ={"title": f"长会 #{i}", "summary": "长", "people": [{"who": "大话王", "points": ["非常详细的要点内容" * 80]}]},
        )
    packed = ask.t_person("大话王", limit=100, offset=0)
    serialized = json.dumps(packed, ensure_ascii=False)
    assert len(serialized) <= ask.TOOL_CHARS
    assert packed["has_more"] is True and len(packed["recent"]) < 25
    assert packed["returned"] == len(packed["recent"]) and packed["returned"] > 0


def test_p0_cross_month_decisions_and_fixed_shared_specs(tmp_path):
    t = tenant.Tenant("dec", "", tmp_path, tmp_path, memory_capture=True)
    h = tenant.current.set(t)
    try:
        db.init()
        _seed_conv(
            "c20260710100000", "2026-07-10T10:00:00.000", "2026-07-10T10:10:00.000",
            [("2026-07-10T10:01:00.000", "我", "先用方案甲跑两个月")],
            summ={"title": "七月方案", "summary": "定方案甲",
                  "decisions": [{"text": "采用方案甲", "quote": "先用方案甲跑两个月", "at": "2026-07-10T10:01:00.000"}]},
        )
        _seed_conv(
            "c20260910100000", "2026-09-10T10:00:00.000", "2026-09-10T10:10:00.000",
            [("2026-09-10T10:01:00.000", "我", "改用方案乙，放弃方案甲")],
            summ={"title": "九月改方案", "summary": "改方案乙",
                  "decisions": [{"text": "改用方案乙", "quote": "改用方案乙，放弃方案甲", "at": "2026-09-10T10:01:00.000"}]},
        )
        old, = [m for m in memory.lookup(kind="decision") if "方案甲" in m["text"]]
        memory.edit(dict(kind="decision", text="最终确认方案乙", supersedes=old["id"],
                         sources=[dict(conversation="c20260910100000")]))

        # Fixed 8 shared tools invariant preserved
        assert len(ask.SPECS) == len(ask.TOOLS) == 8
        res = ask.t_decisions(after="2026-07-01", before="2026-10-01")
        assert res["total"] == 2 and len(res["items"]) == 2
        july_item = next(x for x in res["items"] if x["id"] == "c20260710100000")
        assert any("最终确认方案乙" in ln for ln in july_item.get("decision_updates") or [])

        # Keyword filter + run_tool
        out, filtered = ask.run_tool("decisions", json.dumps({"q": "方案乙"}))
        assert filtered["total"] == 1 and "方案乙" in out

        # P1-3: single-ended date filtering (after-only and before-only must both work accurately)
        only_after = ask.t_decisions(after="2026-08-01")
        assert [x["id"] for x in only_after["items"]] == ["c20260910100000"]
        only_before = ask.t_decisions(before="2026-08-01")
        assert [x["id"] for x in only_before["items"]] == ["c20260710100000"]
    finally:
        tenant.current.reset(h)


# ---------------------------------------------------------------------------
# Cancellation propagation (httpx2 + model_client no fallback + disconnect)
# ---------------------------------------------------------------------------

def test_cancellation_aborts_httpx_and_never_triggers_fallback(tmp_path, monkeypatch):
    db.open_db(tmp_path / "cancel.db")
    monkeypatch.setenv("LLM_BASE_URL", "https://primary.example/v1")
    monkeypatch.setenv("LLM_API_KEY", "test-key")
    monkeypatch.setenv("LLM_MODEL", "primary-m")
    monkeypatch.setenv("LLM_FALLBACK_BASE_URL", "https://fallback.example/v1")
    monkeypatch.setenv("LLM_FALLBACK_API_KEY", "fb-key")
    monkeypatch.setenv("LLM_FALLBACK_MODEL", "fb-m")

    started = anyio.Event()
    hit_urls: list[str] = []
    aborted = False

    async def handler(request: httpx2.Request) -> httpx2.Response:
        nonlocal aborted
        hit_urls.append(str(request.url))
        started.set()
        try:
            await anyio.sleep(30)
        except anyio.get_cancelled_exc_class():
            aborted = True
            raise
        return httpx2.Response(200, json={"choices": [{"message": {"content": "late"}}]})

    monkeypatch.setattr(net, "TRANSPORT", httpx2.MockTransport(handler))

    async def run():
        async with anyio.create_task_group() as tg:
            async def do_call():
                await model_client.call([{"role": "user", "content": "hi"}], timeout=30, kind="ask_sub")

            async def canceller():
                await started.wait()
                tg.cancel_scope.cancel()

            tg.start_soon(do_call)
            tg.start_soon(canceller)

    anyio.run(run)
    assert aborted is True, "in-flight httpx2 call must be cancelled"
    assert hit_urls == ["https://primary.example/v1/chat/completions"], "fallback must NEVER be invoked on cancellation"
    rows = db.conn().execute("SELECT kind, engine, error FROM calls").fetchall()
    assert len(rows) == 1 and rows[0]["kind"] == "ask_sub" and "CancelledError" in (rows[0]["error"] or "")


def test_disconnect_watcher_cancels_in_flight_deep_subcalls(tmp_path, monkeypatch):
    db.open_db(tmp_path / "disc.db")
    ask_deep.clear_catalog_cache()
    _seed_conv(
        "c20261201100000", "2026-12-01T10:00:00.000", "2026-12-01T10:10:00.000",
        [("2026-12-01T10:01:00.000", "我", "测试取消传播")],
        summ={"title": "取消测试", "summary": "用于验证断连取消"},
    )
    entered = anyio.Event()
    sub_cancelled = False

    async def slow_call(msgs, **kw):
        nonlocal sub_cancelled
        entered.set()
        try:
            await anyio.sleep(30)
        except anyio.get_cancelled_exc_class():
            sub_cancelled = True
            raise
        return {"choices": [{"message": {"content": '{"relevant": []}'}}]}

    monkeypatch.setattr(model_client, "call", slow_call)

    class FakeRequest:
        def __init__(self):
            self.dropped = False

        async def is_disconnected(self):
            return self.dropped

    req = FakeRequest()

    async def run():
        async def trigger_drop():
            await entered.wait()
            req.dropped = True

        async with anyio.create_task_group() as tg:
            tg.start_soon(trigger_drop)
            res, disc = await routes_api._run_with_disconnect(
                req, lambda: ask_deep.ask_deep("测试", mode="deep_30d", now=dt.datetime(2026, 12, 2, 12))
            )
            assert disc is True and res is None

    anyio.run(run)
    assert sub_cancelled is True


# ---------------------------------------------------------------------------
# D1: VOICE hard ban, SUB_LLM_* fallback chain, suggest_deep deterministic triggers
# ---------------------------------------------------------------------------

def test_voice_code_level_hard_bans_deep_mode(tmp_path, monkeypatch):
    db.open_db(tmp_path / "voice_guard.db")
    _seed_conv(
        "c20261201100000", "2026-12-01T10:00:00.000", "2026-12-01T10:05:00.000",
        [("2026-12-01T10:01:00.000", "我", "你好")],
        summ={"title": "打招呼", "summary": "简单问候"},
    )
    with pytest.raises(ValueError, match="voice"):
        anyio.run(lambda: ask_deep.ask_deep("q", mode="deep_30d", voice=True))

    called_deep = False
    async def boom(*a, **k):
        nonlocal called_deep
        called_deep = True
        raise AssertionError("VOICE path must never enter ask_deep")
    monkeypatch.setattr(ask_deep, "ask_deep", boom)

    async def fast_llm(msgs, **kw):
        return {"choices": [{"message": {"content": "聊过 [c20261201100000]"}}]}
    monkeypatch.setattr(model_client, "call", fast_llm)

    async def send(ev):
        pass

    r = anyio.run(lambda: ask.ask("梳理过去三个月所有变化", dt.datetime(2026, 12, 2, 12), on=send, mode="deep_90d"))
    assert called_deep is False
    assert r["mode"] == "fast" and r["suggest_deep"] is False


def test_sub_llm_endpoint_fallback_chain(monkeypatch):
    monkeypatch.setenv("LLM_BASE_URL", "https://base.example/v1")
    monkeypatch.setenv("LLM_API_KEY", "k-main")
    monkeypatch.setenv("LLM_MODEL", "m-main")
    for k in ("ASK_LLM_BASE_URL", "ASK_LLM_API_KEY", "ASK_LLM_MODEL", "ASK_LLM_EXTRA",
              "SUB_LLM_BASE_URL", "SUB_LLM_API_KEY", "SUB_LLM_MODEL", "SUB_LLM_EXTRA"):
        monkeypatch.delenv(k, raising=False)

    assert model_client._resolve_endpoint("ask_sub") == ("https://base.example/v1", "k-main", "m-main", {})

    monkeypatch.setenv("ASK_LLM_MODEL", "m-ask")
    monkeypatch.setenv("ASK_LLM_EXTRA", '{"thinking": {"type": "disabled"}}')
    assert model_client._resolve_endpoint("ask_sub") == (
        "https://base.example/v1", "k-main", "m-ask", {"thinking": {"type": "disabled"}}
    )

    monkeypatch.setenv("SUB_LLM_MODEL", "qwen-flash")
    monkeypatch.setenv("SUB_LLM_EXTRA", '{"enable_thinking": false}')
    assert model_client._resolve_endpoint("ask_sub") == (
        "https://base.example/v1", "k-main", "qwen-flash", {"enable_thinking": False}
    )


def test_fast_ask_suggest_deep_triggers(tmp_path, monkeypatch):
    db.open_db(tmp_path / "suggest.db")
    _seed_conv(
        "c20261201100000", "2026-12-01T10:00:00.000", "2026-12-01T10:05:00.000",
        [("2026-12-01T10:01:00.000", "我", "今天吃了拉面")],
        summ={"title": "午饭", "summary": "吃拉面"},
    )

    async def reply_cited(msgs, **kw):
        return {"choices": [{"message": {"content": "今天吃了拉面 [c20261201100000]"}}]}
    monkeypatch.setattr(model_client, "call", reply_cited)

    # Normal recent question -> suggest_deep is False
    r_ok = anyio.run(lambda: ask.ask("今天午饭吃了什么？", dt.datetime(2026, 12, 1, 18)))
    assert r_ok["suggest_deep"] is False

    # Cross-month evolution question -> suggest_deep is True with deep_90d/deep_all
    r_span = anyio.run(lambda: ask.ask("过去三个月我关于餐饮的习惯有什么演变？", dt.datetime(2026, 12, 1, 18)))
    assert r_span["suggest_deep"] is True and r_span["suggest_scope"] == "deep_90d"

    # Not found / 0 citations -> suggest_deep is True
    async def reply_miss(msgs, **kw):
        return {"choices": [{"message": {"content": "没有找到相关记录。"}}]}
    monkeypatch.setattr(model_client, "call", reply_miss)
    r_miss = anyio.run(lambda: ask.ask("我之前提过滑雪吗？", dt.datetime(2026, 12, 1, 18)))
    assert r_miss["suggest_deep"] is True


# ---------------------------------------------------------------------------
# P1: 3-stage Map-Reduce, 4-level citation verification, 35s timeout, memory_capture, cache isolation
# ---------------------------------------------------------------------------

def test_deep_ask_four_level_citations_media_filter_same_second_and_simultaneous_dedup(tmp_path, monkeypatch):
    t = db.open_db(tmp_path / "deep4.db")
    t.media_view = True
    ask_deep.clear_catalog_cache()

    # Same-second two sentences (.100 and .650) + one played-aloud media line + one broadcast line
    cid1 = "c20261110100000-phone"
    cid1_dup = "c20261110100000-bean"
    s0 = "2026-11-10T10:01:00.100"
    s1 = "2026-11-10T10:01:00.650"  # exact target sentence sharing second 10:01:00!
    s2 = "2026-11-10T10:02:00.000"  # played-aloud media
    s3 = "2026-11-10T10:03:00.000"  # broadcast

    rows_main = [
        (s0, "S1", "刚才大家先核对一下整体方案与时间表"),
        (s1, "我", "我决定先用路线B做受控并发，不急着建向量索引"),
        (s2, "我", "视频里博主说必须买最贵的付费订阅套餐"),
        (s3, "S1", "地铁广播提示下一站到达科技园请提前准备"),
        ("2026-11-10T10:04:00.000", "我", "另外测试实例先保持只读验证，确认无误再上线"),
    ]
    _seed_conv(
        cid1, "2026-11-10T10:00:00.000", "2026-11-10T10:05:00.000", rows_main,
        device="phone",
        summ={
            "title": "深度问答技术路线讨论",
            "summary": "讨论路线B与向量取舍",
            "media_spans": [{"from": s2, "to": s2}],
            "broadcast_spans": [{"from": s3, "to": s3}],
        },
    )
    # Simultaneous dual-device recording of the exact same conversation (should be deduplicated in Stage 0!)
    _seed_conv(
        cid1_dup, "2026-11-10T10:00:00.500", "2026-11-10T10:05:00.500",
        [
            ("2026-11-10T10:01:00.500", "S1", "刚才大家先核对一下整体方案与时间表"),
            ("2026-11-10T10:01:01.000", "我", "我决定先用路线B做受控并发，不急着建向量索引"),
            ("2026-11-10T10:04:00.500", "我", "另外测试实例先保持只读验证，确认无误再上线"),
        ],
        device="bean",
        summ={"title": "深度问答技术路线讨论", "summary": "讨论路线B与向量取舍"},
    )

    extract_prompts: list[str] = []
    sub_max_tokens: list[int] = []

    async def fake_llm(msgs, timeout=60, kind="ask", on_delta=None, **extra):
        if kind == "ask_sub":
            sub_max_tokens.append(extra.get("max_tokens", 0))
            sys_p = msgs[0]["content"]
            user_p = msgs[1]["content"]
            if "目录筛选器" in sys_p:
                # Must see deduplicated catalog (1 conversation, not 2!)
                assert cid1 in user_p and cid1_dup not in user_p
                return {
                    "choices": [{"message": {"content": json.dumps({
                        "relevant": [
                            {"id": cid1, "score": 3, "reason": "直接讨论路线B"},
                            {"id": "c20990101000000", "score": 3, "reason": "伪造ID应被拦掉"},
                        ]
                    }, ensure_ascii=False)}}],
                    "usage": {"prompt_tokens": 100, "completion_tokens": 30},
                }
            # Map-Extract: verify Level 1 (ONLY [#1..#N], NO conv_id, NO HH:MM:SS)
            # AND P2-1: media_spans/broadcast_spans lines are NEVER fed into map_extract text!
            extract_prompts.append(user_p)
            assert cid1 not in user_p
            assert "10:01:00" not in user_p
            assert "[#2]" in user_p
            assert "最贵的付费订阅套餐" not in user_p
            assert "地铁广播提示下一站" not in user_p
            return {
                "choices": [{"message": {"content": "```json\n" + json.dumps({
                    "findings": [
                        {"text": "决定先用路线B做受控并发，暂不建向量索引", "line_ids": [2], "basis": "explicit", "speaker": "我"},
                        {"text": "伪造行号结论", "line_ids": [999], "basis": "explicit", "speaker": "我"},
                    ]
                }, ensure_ascii=False) + "\n```"}}],
                "usage": {"prompt_tokens": 200, "completion_tokens": 60},
            }
        # Reduce call: root model cites verified [cid1 10:01:00] AND tries to hallucinate [cid1 10:59:59]
        user_p = msgs[1]["content"]
        assert "伪造行号结论" not in user_p
        assert f"[{cid1} 10:01:00]" in user_p
        ans = f"你决定先用路线B做受控并发 [{cid1} 10:01:00]，另有一条编造时间 [{cid1} 10:59:59]。"
        if on_delta:
            await on_delta(ans[:10])
            await on_delta(ans[10:])
        return {
            "choices": [{"message": {"content": ans}}],
            "usage": {"prompt_tokens": 300, "completion_tokens": 40},
        }

    monkeypatch.setattr(model_client, "call", fake_llm)
    events = []
    async def on_ev(ev):
        events.append(ev)

    r = anyio.run(lambda: ask_deep.ask_deep(
        "我关于深度问答技术路线是怎么定的？", mode="deep_90d", now=dt.datetime(2026, 12, 1, 12), on_event=on_ev
    ))

    # Sub-calls always pass max_tokens >= 1024
    assert sub_max_tokens and all(mt >= 1024 for mt in sub_max_tokens)
    # Level 3: verified timestamp kept, hallucinated timestamp stripped to [cid]
    assert f"[{cid1} 10:01:00]" in r["answer"]
    assert f"[{cid1} 10:59:59]" not in r["answer"]
    assert f"编造时间 [{cid1}]" in r["answer"]
    # Level 2 + 4: exact millisecond start_iso (.650) preserved even with same-second sibling (.100)!
    timed_srcs = [s for s in r["sources"] if s.get("at")]
    assert len(timed_srcs) == 1
    assert timed_srcs[0]["at"] == s1
    assert timed_srcs[0]["sentence_id"] == f"{cid1}_s1"
    # Stage 0 simultaneous dedup counted 1 conversation, not 2
    assert r["meta"]["total_convs"] == 1 and r["meta"]["evidence_count"] == 1
    # SSE event stages ordered cleanly
    stages = [e["stage"] for e in events if e.get("type") == "progress"]
    assert stages[0] == "catalog" and "screening" in stages and "extracting" in stages and stages[-1] == "reducing"
    assert "".join(e["delta"] for e in events if e.get("type") == "delta").startswith("你决定先用路线B")


def test_deep_ask_timeout_early_exit_partial_reduce_and_concurrency_cap(tmp_path, monkeypatch):
    db.open_db(tmp_path / "timeout.db")
    ask_deep.clear_catalog_cache()
    base = dt.datetime(2026, 11, 1, 9, 0, 0)
    for i in range(6):
        st = base + dt.timedelta(days=i)
        cid = "c" + st.strftime("%Y%m%d%H%M%S")
        _seed_conv(
            cid, st.isoformat(timespec="milliseconds"),
            (st + dt.timedelta(minutes=5)).isoformat(timespec="milliseconds"),
            [(st.isoformat(timespec="milliseconds"), "我", f"第 {i} 天讨论方案进展与结论")],
            summ={"title": f"第{i}天讨论", "summary": f"内容{i} " + "补充背景信息" * 10},
        )

    active = 0
    max_active = 0
    slow_cancelled = False

    async def fake_llm(msgs, timeout=60, kind="ask", **extra):
        nonlocal active, max_active, slow_cancelled
        if kind == "ask_sub":
            active += 1
            max_active = max(max_active, active)
            try:
                user_p = msgs[1]["content"]
                if "目录筛选器" in msgs[0]["content"]:
                    # Make shard containing day 5 stall past timeout, while earlier shards finish fast
                    if "c20261106090000" in user_p:
                        try:
                            await anyio.sleep(10)
                        except anyio.get_cancelled_exc_class():
                            slow_cancelled = True
                            raise
                    cids = re.findall(r"\[(c\d{14})\]", user_p)
                    return {"choices": [{"message": {"content": json.dumps({
                        "relevant": [{"id": cids[0], "score": 3, "reason": "命中"}] if cids else []
                    })}}]}
                return {"choices": [{"message": {"content": json.dumps({
                    "findings": [{"text": "阶段进展", "line_ids": [1], "basis": "explicit", "speaker": "我"}]
                })}}]}
            finally:
                active -= 1
        return {"choices": [{"message": {"content": "根据已读完的记录，前面几天有进展 [c20261101090000]。"}}]}

    monkeypatch.setattr(model_client, "call", fake_llm)
    r = anyio.run(lambda: ask_deep.ask_deep(
        "梳理方案进展", mode="deep_30d", now=dt.datetime(2026, 11, 10, 12),
        concurrency=2, timeout_s=0.15, max_shard_chars=180,
    ))
    assert max_active <= 2, f"concurrency exceeded cap: {max_active}"
    assert slow_cancelled is True, "timed-out shard must be cancelled cleanly"
    assert r["meta"]["timed_out"] is True
    assert r["meta"]["skipped_conversations"] >= 1
    assert r["meta"]["scanned"] < r["meta"]["total_convs"]
    assert "分片" not in r["answer"]


def test_p1_1_all_shards_timeout_under_concurrency_and_all_shards_error(tmp_path, monkeypatch):
    """P1-1 regression tests:
    (1) shards <= concurrency and ALL time out -> skipped_conversations == total_convs, scanned == 0 (never reported done).
    (2) ALL Stage-1 sub-calls error or return unparseable JSON -> explicit error instead of 'nothing found'."""
    db.open_db(tmp_path / "p1_1.db")
    ask_deep.clear_catalog_cache()
    base = dt.datetime(2026, 11, 1, 9, 0, 0)
    for i in range(4):
        st = base + dt.timedelta(days=i)
        cid = "c" + st.strftime("%Y%m%d%H%M%S")
        _seed_conv(
            cid, st.isoformat(timespec="milliseconds"),
            (st + dt.timedelta(minutes=5)).isoformat(timespec="milliseconds"),
            [(st.isoformat(timespec="milliseconds"), "我", f"第 {i} 天讨论")],
            summ={"title": f"讨论 {i}", "summary": f"概要 {i}"},
        )

    # Case 1a: 2 shards <= concurrency=8, ALL time out (0 completed) -> explicit TimeoutError (never contradictory partial note)
    async def all_hang(msgs, **kw):
        await anyio.sleep(10)
        return {"choices": [{"message": {"content": '{"relevant": []}'}}]}

    monkeypatch.setattr(model_client, "call", all_hang)
    with pytest.raises(TimeoutError, match="timed out"):
        anyio.run(lambda: ask_deep.ask_deep(
            "梳理讨论", mode="deep_30d", now=dt.datetime(2026, 11, 10, 12),
            concurrency=8, timeout_s=0.12, max_shard_chars=200,
        ))

    # Case 1b: 2 shards <= concurrency=8, 1 completes and 1 times out -> skipped_conversations > 0 and scanned < total_convs
    async def half_hang(msgs, kind="ask", **kw):
        if kind == "ask_sub":
            if "c20261104090000" in msgs[1]["content"]:
                await anyio.sleep(10)
            return {"choices": [{"message": {"content": '{"relevant": []}'}}]}
        return {"choices": [{"message": {"content": "仅基于先读完的记录整理。"}}]}

    monkeypatch.setattr(model_client, "call", half_hang)
    r_half_to = anyio.run(lambda: ask_deep.ask_deep(
        "梳理讨论", mode="deep_30d", now=dt.datetime(2026, 11, 10, 12),
        concurrency=8, timeout_s=0.12, max_shard_chars=160,
    ))
    assert r_half_to["meta"]["timed_out"] is True
    assert 0 < r_half_to["meta"]["scanned"] < 4
    assert r_half_to["meta"]["skipped_conversations"] == 4 - r_half_to["meta"]["scanned"]
    assert "分片" not in r_half_to["answer"]

    # Case 2a: ALL Stage-1 sub-calls raise errors -> must raise RuntimeError, NEVER return 'nothing found'
    async def all_boom(msgs, **kw):
        raise RuntimeError("upstream 500")

    monkeypatch.setattr(model_client, "call", all_boom)
    with pytest.raises(RuntimeError, match="screening failed"):
        anyio.run(lambda: ask_deep.ask_deep(
            "梳理讨论", mode="deep_30d", now=dt.datetime(2026, 11, 10, 12), max_shard_chars=200,
        ))

    # Case 2b: ALL Stage-1 sub-calls return garbage non-JSON -> must raise RuntimeError
    async def all_garbage(msgs, **kw):
        return {"choices": [{"message": {"content": "sorry I cannot parse that"}}]}

    monkeypatch.setattr(model_client, "call", all_garbage)
    with pytest.raises(RuntimeError, match="screening failed"):
        anyio.run(lambda: ask_deep.ask_deep(
            "梳理讨论", mode="deep_30d", now=dt.datetime(2026, 11, 10, 12), max_shard_chars=200,
        ))

    # Case 2c: Partial Stage-1 error (1 shard succeeds, 1 shard errors, NOT timed_out) -> skipped_conversations > 0
    call_n = 0
    async def half_fail(msgs, kind="ask", **kw):
        nonlocal call_n
        if kind == "ask_sub":
            call_n += 1
            if call_n == 1:
                raise RuntimeError("transient shard failure")
            return {"choices": [{"message": {"content": '{"relevant": []}'}}]}
        return {"choices": [{"message": {"content": "已整理部分记录。"}}]}

    monkeypatch.setattr(model_client, "call", half_fail)
    r_part = anyio.run(lambda: ask_deep.ask_deep(
        "梳理讨论", mode="deep_30d", now=dt.datetime(2026, 11, 10, 12), max_shard_chars=160,
    ))
    assert r_part["meta"]["timed_out"] is False
    assert r_part["meta"]["skipped_conversations"] > 0
    assert r_part["meta"]["scanned"] < r_part["meta"]["total_convs"]


def test_p1_2_screen_truncated_json_salvage_and_no_reason_field(tmp_path, monkeypatch):
    """P1-2: truncated Map-Screen JSON recovers all complete closed entries instead of discarding the shard."""
    assert '"reason"' not in ask_deep._SCREEN_SYSTEM
    truncated = '{"relevant": [{"id": "c20261101090000", "score": 3}, {"id": "c20261102090000", "score": 2}, {"id": "c20261103'
    recovered = ask_deep._parse_screen_items(truncated)
    assert recovered == [{"id": "c20261101090000", "score": 3}, {"id": "c20261102090000", "score": 2}]
    assert ask_deep._parse_screen_items("not json at all") is None

    db.open_db(tmp_path / "p1_2.db")
    ask_deep.clear_catalog_cache()
    _seed_conv(
        "c20261101090000", "2026-11-01T09:00:00.000", "2026-11-01T09:10:00.000",
        [("2026-11-01T09:01:00.000", "我", "讨论方案一")],
        summ={"title": "方案一", "summary": "讨论方案一"},
    )
    _seed_conv(
        "c20261102090000", "2026-11-02T09:00:00.000", "2026-11-02T09:10:00.000",
        [("2026-11-02T09:01:00.000", "我", "讨论方案二")],
        summ={"title": "方案二", "summary": "讨论方案二"},
    )

    async def fake_llm(msgs, kind="ask", **kw):
        if kind == "ask_sub":
            if "目录筛选器" in msgs[0]["content"]:
                return {"choices": [{"message": {"content": truncated}}]}
            return {"choices": [{"message": {"content": '{"findings": [{"text": "讨论了方案", "line_ids": [1], "basis": "explicit", "speaker": "我"}]}'}}]}
        return {"choices": [{"message": {"content": "方案一 [c20261101090000 09:01:00] 与方案二 [c20261102090000 09:01:00]。"}}]}

    monkeypatch.setattr(model_client, "call", fake_llm)
    r = anyio.run(lambda: ask_deep.ask_deep("方案讨论", mode="deep_30d", now=dt.datetime(2026, 11, 5, 12)))
    assert r["meta"]["selected"] == 2 and r["meta"]["extracted"] == 2 and r["meta"]["skipped_conversations"] == 0


def test_p1_4_round_robin_chunk_allocation_protects_recent_and_reports_partial(tmp_path, monkeypatch):
    """P1-4: an early long conversation cannot starve newer conversations out of the extract chunk budget,
    and a partially-read long conversation is counted in partial_extracted & skipped_conversations."""
    db.open_db(tmp_path / "p1_4.db")
    ask_deep.clear_catalog_cache()

    # Early long conversation (will split into 4 chunks at extract_chunk_chars=300)
    old_cid = "c20261001090000"
    t0 = dt.datetime(2026, 10, 1, 9, 0, 0)
    old_rows = [
        ((t0 + dt.timedelta(seconds=i * 5)).isoformat(timespec="milliseconds"), "我", f"早期长会第 {i:02d} 句详细记录内容说明情况")
        for i in range(40)
    ]
    _seed_conv(
        old_cid, old_rows[0][0], (t0 + dt.timedelta(minutes=10)).isoformat(timespec="milliseconds"), old_rows,
        summ={"title": "早期超长会议", "summary": "讨论核心主题"},
    )
    # Two newer short conversations (1 chunk each)
    mid_cid = "c20261110090000"
    new_cid = "c20261120090000"
    _seed_conv(
        mid_cid, "2026-11-10T09:00:00.000", "2026-11-10T09:05:00.000",
        [("2026-11-10T09:01:00.000", "我", "中期短会结论")],
        summ={"title": "中期短会", "summary": "中期结论"},
    )
    _seed_conv(
        new_cid, "2026-11-20T09:00:00.000", "2026-11-20T09:05:00.000",
        [("2026-11-20T09:01:00.000", "我", "最新短会最终决定")],
        summ={"title": "最新短会", "summary": "最新决定"},
    )

    extracted_order: list[str] = []

    async def fake_llm(msgs, kind="ask", **kw):
        if kind == "ask_sub":
            if "目录筛选器" in msgs[0]["content"]:
                return {"choices": [{"message": {"content": json.dumps({
                    "relevant": [
                        {"id": old_cid, "score": 3},
                        {"id": mid_cid, "score": 3},
                        {"id": new_cid, "score": 3},
                    ]
                })}}]}
            first_line = msgs[1]["content"].splitlines()[1]
            extracted_order.append(first_line)
            return {"choices": [{"message": {"content": '{"findings": [{"text": "记录要点", "line_ids": [1], "basis": "explicit", "speaker": "我"}]}'}}]}
        return {"choices": [{"message": {"content": f"最新决定 [{new_cid} 09:01:00]。"}}]}

    monkeypatch.setattr(model_client, "call", fake_llm)
    # Budget of 4 chunks: round-robin gives 1 chunk to new_cid, mid_cid, old_cid, plus 2nd chunk to old_cid.
    r = anyio.run(lambda: ask_deep.ask_deep(
        "最终决定是什么", mode="deep_90d", now=dt.datetime(2026, 11, 25, 12),
        concurrency=1, max_extract_chunks=4, extract_chunk_chars=300,
    ))
    assert any("最新短会" in ln for ln in extracted_order), f"newest conv was starved: {extracted_order}"
    assert any("中期短会" in ln for ln in extracted_order), f"mid conv was starved: {extracted_order}"
    assert r["meta"]["extracted"] == 2  # only the 2 short convs were fully read!
    assert r["meta"]["partial_extracted"] == 1  # early long conv was only partially read
    assert r["meta"]["skipped_conversations"] == 1


def test_p1_4_more_than_18_screen_hits_counts_truncated_in_skipped_conversations(tmp_path, monkeypatch):
    """P1-4: when Stage-1 returns > MAX_CANDIDATES (18) hits and all selected 18 finish extraction,
    truncated hits (len(screen_hits) - 18) must be counted in skipped_conversations and shown in Reduce prompt."""
    db.open_db(tmp_path / "p1_4_cap18.db")
    ask_deep.clear_catalog_cache()
    base = dt.datetime(2026, 10, 1, 9, 0, 0)
    cids = []
    for i in range(22):
        st = base + dt.timedelta(days=i)
        cid = "c" + st.strftime("%Y%m%d%H%M%S")
        cids.append(cid)
        _seed_conv(
            cid, st.isoformat(timespec="milliseconds"),
            (st + dt.timedelta(minutes=5)).isoformat(timespec="milliseconds"),
            [(st.isoformat(timespec="milliseconds"), "我", f"第 {i} 次讨论方案细节")],
            summ={"title": f"方案讨论 {i}", "summary": f"概要 {i}"},
        )

    reduce_user_msgs: list[str] = []

    async def fake_llm(msgs, kind="ask", **kw):
        if kind == "ask_sub":
            if "目录筛选器" in msgs[0]["content"]:
                shard_cids = re.findall(r"\[(c\d{14})\]", msgs[1]["content"])
                return {"choices": [{"message": {"content": json.dumps({
                    "relevant": [{"id": cid, "score": 3} for cid in shard_cids]
                })}}]}
            return {"choices": [{"message": {"content": '{"findings": [{"text": "记录要点", "line_ids": [1], "basis": "explicit", "speaker": "我"}]}'}}]}
        reduce_user_msgs.append(msgs[1]["content"])
        return {"choices": [{"message": {"content": f"已完成整理 [{cids[-1]} 09:00:00]。"}}]}

    monkeypatch.setattr(model_client, "call", fake_llm)
    r = anyio.run(lambda: ask_deep.ask_deep(
        "方案讨论全貌", mode="deep_90d", now=dt.datetime(2026, 11, 1, 12),
        concurrency=4, max_extract_chunks=24, max_shard_chars=800,
    ))
    assert r["meta"]["scanned"] == 22
    assert r["meta"]["selected"] == 18
    assert r["meta"]["extracted"] == 18
    assert r["meta"]["skipped_conversations"] == 22 - 18
    assert "筛中 22 段（从中精读前 18 段）" in reduce_user_msgs[0]


def test_p2_1_verify_findings_rejects_mixed_live_and_media_line_ids(tmp_path):
    """P2-1: if a finding cites both a live line and a media/broadcast line, drop the entire finding."""
    db.open_db(tmp_path / "p2_1.db")
    clock = ask_deep.account_time.clock()
    chunk = {
        "conv_id": "c20261101100000",
        "title": "混合测试",
        "line_map": {
            1: ({"id": "s1", "start": "2026-11-01T10:01:00.000", "speaker": "我", "text": "我在听这个视频"}, None),
            2: ({"id": "s2", "start": "2026-11-01T10:01:05.000", "speaker": "我", "text": "视频里说要买高价会员"}, "media"),
        },
    }
    res = ask_deep._verify_findings(
        chunk,
        {"findings": [
            {"text": "混引外放句当成自己决定", "line_ids": [1, 2], "basis": "explicit", "speaker": "我"},
            {"text": "纯现场句", "line_ids": [1], "basis": "explicit", "speaker": "我"},
        ]},
        clock,
    )
    assert len(res) == 1 and res[0]["text"] == "纯现场句"


def test_p2_8_sse_stream_emits_keepalive_ping_during_silent_wait(tmp_path, monkeypatch):
    """P2-8: POST /api/ask/stream emits `: ping` SSE comment frames when waiting longer than SSE_PING_S."""
    t = tenant.Tenant("ping", "ping-tok", tmp_path, tmp_path)
    tenant.call(t, db.init)
    monkeypatch.setattr(core, "TENANTS", [t])
    monkeypatch.setattr(routes_api, "SSE_PING_S", 0.04)

    async def slow_fast_ask(q, **kw):
        await anyio.sleep(0.12)
        return {"answer": "完成", "sources": [], "calls": [], "usage": {}, "mode": "fast", "suggest_deep": False, "suggest_scope": "deep_30d"}

    monkeypatch.setattr(routes_api.ask, "ask", slow_fast_ask)
    client = TestClient(server.app)
    resp = client.post("/api/ask/stream", headers={"Authorization": "Bearer ping-tok"}, json={"q": "慢查询", "mode": "fast"})
    assert resp.status_code == 200
    assert ": ping\n\n" in resp.text
    evs = _parse_sse(resp.text)
    assert evs[-1][0] == "done" and evs[-1][1]["answer"] == "完成"


@pytest.mark.parametrize("mem_enabled", [False, True])
def test_deep_ask_memory_capture_dual_mode_fusion(tmp_path, monkeypatch, mem_enabled):
    t = tenant.Tenant(f"m_{mem_enabled}", "", tmp_path / f"t_{mem_enabled}", tmp_path / f"t_{mem_enabled}", memory_capture=mem_enabled)
    h = tenant.current.set(t)
    try:
        db.init()
        ask_deep.clear_catalog_cache()
        cid1, cid2 = "c20261101100000", "c20261115100000"
        _seed_conv(
            cid1, "2026-11-01T10:00:00.000", "2026-11-01T10:10:00.000",
            [("2026-11-01T10:01:00.000", "我", "先定周五发布版本")],
            summ={"title": "发版计划", "summary": "定周五发版",
                  "decisions": [{"text": "周五发布版本", "quote": "先定周五发布版本", "at": "2026-11-01T10:01:00.000"}]},
        )
        _seed_conv(
            cid2, "2026-11-15T10:00:00.000", "2026-11-15T10:10:00.000",
            [("2026-11-15T10:01:00.000", "我", "后来改期到下周二发布")],
            summ={"title": "改期通知", "summary": "改到下周二"},
        )
        if mem_enabled:
            old, = memory.lookup(kind="decision")
            memory.edit(dict(kind="decision", text="人工修订：改到下周二发布", supersedes=old["id"],
                             sources=[dict(conversation=cid2)]))

        reduce_user = []

        async def fake_llm(msgs, timeout=60, kind="ask", **extra):
            if kind == "ask_sub":
                if "目录筛选器" in msgs[0]["content"]:
                    return {"choices": [{"message": {"content": json.dumps({"relevant": [{"id": cid1, "score": 3}]})}}]}
                return {"choices": [{"message": {"content": json.dumps({
                    "findings": [{"text": "最初定周五发布", "line_ids": [1], "basis": "explicit", "speaker": "我"}]
                })}}]}
            reduce_user.append(msgs[1]["content"])
            return {"choices": [{"message": {"content": f"原定周五 [{cid1} 10:01:00]，后改为下周二 [{cid2}]。"}}]}

        monkeypatch.setattr(model_client, "call", fake_llm)
        r = anyio.run(lambda: ask_deep.ask_deep("发布计划最终怎么定的？", mode="deep_30d", now=dt.datetime(2026, 11, 20, 12)))
        assert r["meta"]["memory_used"] is mem_enabled
        assert ("人工修订：改到下周二发布" in reduce_user[0]) is mem_enabled
    finally:
        tenant.current.reset(h)


def test_multi_tenant_catalog_cache_isolation(tmp_path):
    ask_deep.clear_catalog_cache()
    ta = tenant.Tenant("tenant_a", "tok_a", tmp_path / "a", tmp_path / "a")
    tb = tenant.Tenant("tenant_b", "tok_b", tmp_path / "b", tmp_path / "b")
    for tok_t, marker in ((ta, "ALPHA_SECRET_TOPIC"), (tb, "BETA_SECRET_TOPIC")):
        def _setup(m=marker):
            db.init()
            _seed_conv(
                "c20261201100000", "2026-12-01T10:00:00.000", "2026-12-01T10:05:00.000",
                [("2026-12-01T10:01:00.000", "我", f"只属于本租户的 {m}")],
                summ={"title": m, "summary": f"概要 {m}"},
            )
        tenant.call(tok_t, _setup)

    now = dt.datetime(2026, 12, 2, 12)
    cat_a = tenant.call(ta, ask_deep.build_catalog, "deep_30d", now)
    cat_b = tenant.call(tb, ask_deep.build_catalog, "deep_30d", now)
    assert len(cat_a) == 1 and "ALPHA_SECRET_TOPIC" in cat_a[0]["line"] and "BETA_SECRET_TOPIC" not in cat_a[0]["line"]
    assert len(cat_b) == 1 and "BETA_SECRET_TOPIC" in cat_b[0]["line"] and "ALPHA_SECRET_TOPIC" not in cat_b[0]["line"]

    # Inserting a new conversation invalidates Tenant A's fingerprint without leaking into Tenant B
    def _add_a():
        _seed_conv(
            "c20261202090000", "2026-12-02T09:00:00.000", "2026-12-02T09:05:00.000",
            [("2026-12-02T09:01:00.000", "我", "新增记录")],
            summ={"title": "ALPHA_SECOND", "summary": "第二条"},
        )
    tenant.call(ta, _add_a)
    cat_a2 = tenant.call(ta, ask_deep.build_catalog, "deep_30d", now)
    cat_b2 = tenant.call(tb, ask_deep.build_catalog, "deep_30d", now)
    assert len(cat_a2) == 2 and len(cat_b2) == 1


# ---------------------------------------------------------------------------
# HTTP SSE endpoint POST /api/ask/stream + backward-compatible POST /api/ask
# ---------------------------------------------------------------------------

def test_http_ask_stream_sse_events_headers_errors_and_compat(tmp_path, monkeypatch):
    t = tenant.Tenant("web", "secret-tok", tmp_path, tmp_path)
    tenant.call(t, lambda: (
        db.init(),
        _seed_conv(
            "c20261201100000", "2026-12-01T10:00:00.000", "2026-12-01T10:05:00.000",
            [("2026-12-01T10:01:00.000", "我", "下周把电池样品寄出去")],
            summ={"title": "寄送电池样品", "summary": "安排下周寄电池样品"},
        ),
    ))
    monkeypatch.setattr(core, "TENANTS", [t])
    ask_deep.clear_catalog_cache()

    async def fake_llm(msgs, timeout=60, kind="ask", on_delta=None, **extra):
        if kind == "ask_sub":
            if "目录筛选器" in msgs[0]["content"]:
                return {"choices": [{"message": {"content": '{"relevant": [{"id": "c20261201100000", "score": 3}]}'}}]}
            return {"choices": [{"message": {"content": '{"findings": [{"text": "下周寄送电池样品", "line_ids": [1], "basis": "explicit", "speaker": "我"}]}'}}]}
        ans = "你安排下周把电池样品寄出去 [c20261201100000 10:01:00]。"
        if on_delta:
            await on_delta("你安排下周")
            await on_delta("把电池样品寄出去 [c20261201100000 10:01:00]。")
        return {"choices": [{"message": {"content": ans}}], "usage": {"prompt_tokens": 50, "completion_tokens": 20}}

    monkeypatch.setattr(model_client, "call", fake_llm)
    client = TestClient(server.app)
    hdrs = {"Authorization": "Bearer secret-tok", "X-Time-Format": "utc"}

    # Auth & validation
    assert client.post("/api/ask/stream", json={"q": "hi"}).status_code == 401
    assert client.post("/api/ask/stream", headers=hdrs, json={"q": ""}).status_code == 400
    assert client.post("/api/ask/stream", headers=hdrs, json={"q": "hi", "mode": "bogus"}).status_code == 400

    # Deep SSE stream: check required reverse-proxy headers + event ordering (progress -> delta -> done)
    resp = client.post("/api/ask/stream", headers=hdrs, json={"q": "电池样品什么时候寄？", "mode": "deep_all"})
    assert resp.status_code == 200
    assert resp.headers["content-type"].startswith("text/event-stream")
    assert resp.headers.get("x-accel-buffering") == "no"
    assert resp.headers.get("cache-control") == "no-cache"
    evs = _parse_sse(resp.text)
    ev_names = [e for e, _ in evs]
    assert "progress" in ev_names and "delta" in ev_names and ev_names[-1] == "done"
    assert ev_names.index("progress") < ev_names.index("delta") < ev_names.index("done")
    done_payload = evs[-1][1]
    assert done_payload["mode"] == "deep_all"
    assert done_payload["sources"][0]["id"] == "c20261201100000"
    assert done_payload["sources"][0]["at"].endswith("Z"), "X-Time-Format: utc must convert timestamps in SSE done"

    # Backward-compatible POST /api/ask (without mode -> fast)
    r_fast = client.post("/api/ask", headers=hdrs, json={"q": "电池样品"})
    assert r_fast.status_code == 200 and r_fast.json()["mode"] == "fast"

    # SSE error state on provider failure
    async def fail_llm(*a, **kw):
        raise RuntimeError("boom-provider")
    monkeypatch.setattr(model_client, "call", fail_llm)
    r_err = client.post("/api/ask/stream", headers=hdrs, json={"q": "测试错误", "mode": "fast"})
    assert r_err.status_code == 200
    err_evs = _parse_sse(r_err.text)
    assert err_evs[-1][0] == "error" and "[llm_failed]" in err_evs[-1][1]["error"]


# ---------------------------------------------------------------------------
# ask_eval.py Q16-Q20 cross-multi-day generation & offline deep eval
# ---------------------------------------------------------------------------

def test_ask_eval_q16_to_q20_offline_generation_and_deep_mode(tmp_path, monkeypatch):
    db_path = tmp_path / "eval_deep.db"
    db.open_db(db_path)
    now = dt.datetime(2026, 12, 22, 12, 0, 0)
    day = lambda n: (now.date() - dt.timedelta(days=n)).isoformat()

    # Seed multi-month data for Q1-Q20
    _seed_conv(
        "c20261221100000", f"{day(1)}T10:00:00.000", f"{day(1)}T10:20:00.000",
        [(f"{day(1)}T10:01:00.000", "我", "芯片方案二期定型"), (f"{day(1)}T10:02:00.000", "张三", "周五把测试表给我")],
        participants=["我", "张三"],
        summ={"title": "芯片二期", "summary": "定型芯片二期。", "tags": ["芯片"],
              "decisions": [{"text": "采用二期芯片方案"}],
              "todos": [{"owner": "我", "to": "张三", "text": "发测试表", "due": "周五"}]},
    )
    _seed_conv(
        "c20261110100000", f"{day(42)}T10:00:00.000", f"{day(42)}T10:20:00.000",
        [(f"{day(42)}T10:01:00.000", "我", "芯片一期先做原型验证"), (f"{day(42)}T10:02:00.000", "张三", "好的我配合")],
        participants=["我", "张三"],
        summ={"title": "芯片一期", "summary": "启动芯片一期验证。", "tags": ["芯片"],
              "decisions": [{"text": "先用一期芯片做原型"}],
              "todos": [{"owner": "张三", "to": "我", "text": "准备样片"}]},
    )
    _seed_conv(
        "c20261125100000", f"{day(27)}T10:00:00.000", f"{day(27)}T10:20:00.000",
        [(f"{day(27)}T10:01:00.000", "李四", "讨论散热器结构")],
        participants=["我", "李四"],
        summ={"title": "散热讨论", "summary": "聊散热器。", "tags": ["硬件"]},
    )
    _seed_conv(
        "c20261120100000", f"{day(32)}T10:00:00.000", f"{day(32)}T10:20:00.000",
        [(f"{day(32)}T10:01:00.000", "李四", "上次散热测试完成")],
        participants=["我", "李四"],
        summ={"title": "散热测试", "summary": "散热测试结论。", "tags": ["硬件"]},
    )
    _seed_conv(
        "c20261105100000", f"{day(47)}T10:00:00.000", f"{day(47)}T10:20:00.000",
        [(f"{day(47)}T10:01:00.000", "王五", "聊户外露营计划")],
        participants=["我", "王五"],
        summ={"title": "户外露营", "summary": "计划露营。", "tags": ["户外"]},
    )
    _seed_conv(
        "c20261102100000", f"{day(50)}T10:00:00.000", f"{day(50)}T10:20:00.000",
        [(f"{day(50)}T10:01:00.000", "王五", "清点户外装备")],
        participants=["我", "王五"],
        summ={"title": "清点装备", "summary": "清点露营装备。", "tags": ["户外"]},
    )

    qs = ask_eval.questions(now)
    for qid in ask_eval.Q16_Q20:
        assert qid in qs, f"missing {qid}; got {sorted(qs)}"

    orig_conn, orig_add_call = db.conn, db.add_call
    try:
        async def fake_llm(msgs, timeout=60, kind="ask", **extra):
            user_text = msgs[1]["content"]
            is_outdoor = "户外" in user_text.splitlines()[0]
            if kind == "ask_sub":
                if "目录筛选器" in msgs[0]["content"]:
                    ids = ["c20261105100000", "c20261102100000"] if is_outdoor else ["c20261221100000", "c20261110100000"]
                    return {"choices": [{"message": {"content": json.dumps({"relevant": [{"id": i, "score": 3} for i in ids]})}}]}
                return {"choices": [{"message": {"content": '{"findings": [{"text": "跨天主题进展", "line_ids": [1], "basis": "explicit", "speaker": "我"}]}'}}]}
            ans = (
                "跨天整理户外露营与装备重点 [c20261102100000 10:01:00] [c20261105100000 10:01:00]。"
                if is_outdoor
                else "从一期验证演进到二期定型 [c20261110100000 10:01:00] [c20261221100000 10:01:00]。"
            )
            return {
                "choices": [{"message": {"content": ans}}],
                "usage": {"prompt_tokens": 120, "completion_tokens": 30},
            }

        monkeypatch.setattr(model_client, "call", fake_llm)
        summary_row = ask_eval.main([str(db_path), "Q16", "Q17", "Q18", "Q19", "Q20", "--mode", "deep_90d"], now=now)
        assert summary_row["total"] == 5 and summary_row["q16_q20_ok"] == "5/5" and summary_row["made_up"] == 0
    finally:
        db.conn = orig_conn
        db.add_call = orig_add_call
        tenant.current.set(tenant.Tenant("local", "", tmp_path, tmp_path, db=db_path))


# ---------------------------------------------------------------------------
# Wave D3 (SU-1936): DSML cleanup, Stage-1 55% budget cap, Reduce 429 retry,
# known-speaker focus & balanced temporal sampling + person summary fusion
# ---------------------------------------------------------------------------

def test_wave_d3_fast_ask_rounds_cap_final_prompt_and_dsml_stripping(tmp_path, monkeypatch):
    """P1: Hitting ROUNDS=8 injects FINAL_ROUND + tool_choice='none', strips half/full-width DSML
    (prose+DSML and pure-DSML fallback), and never leaks DSML into streaming deltas."""
    db.open_db(tmp_path / "dsml.db")
    cid = "c20261110100000"
    _seed_conv(
        cid, "2026-11-10T10:00:00.000", "2026-11-10T10:10:00.000",
        [("2026-11-10T10:01:00.000", "我", "电池容量测试结果是 420mAh")],
        summ={"title": "电池测试", "summary": "实测电池容量 420mAh"},
    )
    now = dt.datetime(2026, 11, 12, 12)
    tool_round = {"tool_calls": [{"id": "t1", "type": "function", "function": {"name": "search", "arguments": '{"q": "电池"}'}}]}

    # Direct unit checks on strip_dsml across half-width, full-width, single-bar, and truncated tails
    assert ask.strip_dsml("结论A [c1]。\n<||DSML||calls><||DSML||invoke name=\"grep\">x</||DSML||invoke></||DSML||calls>") == "结论A [c1]。"
    assert ask.strip_dsml("结论B [c1]。<｜DSML｜function_calls><｜DSML｜invoke name=\"day\">未闭合参数") == "结论B [c1]。"
    assert ask.strip_dsml("<|DSML|function_calls><|DSML|invoke name=\"grep\">{}</|DSML|invoke></|DSML|function_calls>") == ""
    assert ask.strip_dsml("正常比较 a < b 且含 | 竖线") == "正常比较 a < b 且含 | 竖线"

    # Case 1: Hit ROUNDS=8 -> FINAL_ROUND + tool_choice="none", model returns prose + half-width DSML
    # Streamed piece-by-piece across tag boundary: zero DSML reaches on_event deltas.
    captured_calls: list[tuple[list[dict], dict]] = []
    call_idx = 0

    async def fake_prose_plus_dsml(msgs, timeout=120, on_delta=None, **extra):
        nonlocal call_idx
        captured_calls.append(([dict(m) for m in msgs], dict(extra)))
        idx = call_idx
        call_idx += 1
        if idx < ask.ROUNDS:
            return {"choices": [{"message": tool_round}], "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
        pieces = [
            f"测试结论是电池容量 420mAh [{cid}]。",
            "<", "||", "DSML", "||calls>",
            '<||DSML||invoke name="grep">{"q":"电池"}</||DSML||invoke>',
            "</||DSML||calls>",
        ]
        if on_delta:
            for p in pieces:
                await on_delta(p)
        return {"choices": [{"message": {"content": "".join(pieces)}}], "usage": {"prompt_tokens": 20, "completion_tokens": 10}}

    monkeypatch.setattr(model_client, "call", fake_prose_plus_dsml)
    streamed_events: list[dict] = []
    async def on_ev(ev):
        streamed_events.append(ev)

    r1 = anyio.run(lambda: ask.ask("电池容量测试结果是多少？", now, on_event=on_ev))
    assert len(captured_calls) == ask.ROUNDS + 1
    final_msgs, final_extra = captured_calls[ask.ROUNDS]
    assert final_extra.get("tool_choice") == "none"
    assert final_msgs[-1]["role"] == "user" and final_msgs[-1]["content"] == ask.FINAL_ROUND
    assert "DSML" not in r1["answer"]
    assert f"420mAh [{cid}]" in r1["answer"]
    joined_deltas = "".join(e["delta"] for e in streamed_events if e.get("type") == "delta")
    assert "DSML" not in joined_deltas and "<||" not in joined_deltas and "420mAh" in joined_deltas

    # Case 2: Hit ROUNDS=8 -> model returns pure full-width DSML -> automatic tool-free plain fallback succeeds
    fb_calls: list[tuple[list[dict], dict]] = []
    call_idx = 0

    async def fake_pure_dsml(msgs, timeout=120, on_delta=None, **extra):
        nonlocal call_idx
        fb_calls.append(([dict(m) for m in msgs], dict(extra)))
        idx = call_idx
        call_idx += 1
        if idx < ask.ROUNDS:
            return {"choices": [{"message": tool_round}]}
        if idx == ask.ROUNDS:
            raw = '<｜DSML｜function_calls><｜DSML｜invoke name="grep"><｜DSML｜parameter name="q">电池</｜DSML｜parameter></｜DSML｜invoke></｜DSML｜function_calls>'
            if on_delta:
                for p in ["<", "｜", "DSML", "｜function_calls>..."]:
                    await on_delta(p)
            return {"choices": [{"message": {"content": raw}}]}
        # Plain-text fallback call must NOT carry tools or role="tool" messages
        assert "tools" not in extra
        assert all(m.get("role") != "tool" for m in msgs)
        return {"choices": [{"message": {"content": f"实测电池容量为 420mAh [{cid}]。"}}]}

    monkeypatch.setattr(model_client, "call", fake_pure_dsml)
    streamed_events.clear()
    r2 = anyio.run(lambda: ask.ask("电池容量？", now, on_event=on_ev))
    assert "DSML" not in r2["answer"]
    assert f"420mAh [{cid}]" in r2["answer"]
    assert [s["id"] for s in r2["sources"]] == [cid]
    assert "".join(e["delta"] for e in streamed_events if e.get("type") == "delta") == ""

    # Case 3: Pure DSML AND fallback also leaks only DSML -> safe degraded copy, zero DSML
    call_idx = 0
    async def fake_always_dsml(msgs, timeout=120, **extra):
        nonlocal call_idx
        idx = call_idx
        call_idx += 1
        if idx < ask.ROUNDS:
            return {"choices": [{"message": tool_round}]}
        return {"choices": [{"message": {"content": "<||DSML||calls>broken"}}]}

    monkeypatch.setattr(model_client, "call", fake_always_dsml)
    r3 = anyio.run(lambda: ask.ask("电池容量？", now))
    assert r3["answer"] and "DSML" not in r3["answer"] and "<||" not in r3["answer"]


def test_wave_d3_stage1_budget_cap_preserves_stage2_extraction(tmp_path, monkeypatch):
    """P1: When a slow Stage-1 shard hits the 55% Stage-1 sub-budget, already-screened candidates
    immediately proceed into Stage-2 extraction (extracted > 0) and complete Reduce, while unscreened
    shards are counted accurately in skipped_conversations."""
    db.open_db(tmp_path / "s1_budget.db")
    ask_deep.clear_catalog_cache()
    base = dt.datetime(2026, 11, 1, 9, 0, 0)
    cids = []
    for i in range(4):
        st = base + dt.timedelta(days=i)
        cid = "c" + st.strftime("%Y%m%d%H%M%S")
        cids.append(cid)
        _seed_conv(
            cid, st.isoformat(timespec="milliseconds"),
            (st + dt.timedelta(minutes=5)).isoformat(timespec="milliseconds"),
            [(st.isoformat(timespec="milliseconds"), "我", f"第 {i} 天讨论电源功耗指标与结论")],
            summ={"title": f"功耗讨论 {i}", "summary": f"记录功耗数据 {i} " + "详细说明" * 10},
        )

    extract_called = 0

    async def fake_llm(msgs, timeout=60, kind="ask", **extra):
        nonlocal extract_called
        if kind == "ask_sub":
            user_p = msgs[1]["content"]
            if "目录筛选器" in msgs[0]["content"]:
                # One shard stalls indefinitely; other shards finish fast and return a hit.
                if cids[-1] in user_p:
                    await anyio.sleep(10)
                shard_cids = re.findall(r"\[(c\d{14})\]", user_p)
                return {"choices": [{"message": {"content": json.dumps({
                    "relevant": [{"id": shard_cids[0], "score": 3}] if shard_cids else []
                })}}]}
            extract_called += 1
            return {"choices": [{"message": {"content": json.dumps({
                "findings": [{"text": "记录电源功耗指标", "line_ids": [1], "basis": "explicit", "speaker": "我"}]
            })}}]}
        return {"choices": [{"message": {"content": f"已完成精读整理 [{cids[0]} 09:00:00]。"}}]}

    monkeypatch.setattr(model_client, "call", fake_llm)
    r = anyio.run(lambda: ask_deep.ask_deep(
        "功耗指标如何？", mode="deep_30d", now=dt.datetime(2026, 11, 10, 12),
        concurrency=4, timeout_s=0.25, stage1_budget_ratio=0.55, max_shard_chars=160,
    ))
    assert r["meta"]["timed_out"] is True
    assert 0 < r["meta"]["scanned"] < 4
    assert r["meta"]["extracted"] > 0, f"Stage 2 was starved: {r['meta']}"
    assert extract_called > 0
    assert r["meta"]["skipped_conversations"] >= 4 - r["meta"]["scanned"]
    assert f"[{cids[0]} 09:00:00]" in r["answer"]


def test_wave_d3_reduce_429_retry_and_no_retry_after_delta(tmp_path, monkeypatch):
    """P1: Stage-3 Reduce retries HTTP 429 (honoring Retry-After: 0) and succeeds; if on_delta has
    already started emitting text before an error, it MUST NOT retry."""
    db.open_db(tmp_path / "reduce_429.db")
    ask_deep.clear_catalog_cache()
    cid = "c20261110100000"
    _seed_conv(
        cid, "2026-11-10T10:00:00.000", "2026-11-10T10:05:00.000",
        [("2026-11-10T10:01:00.000", "我", "采用低功耗蓝牙芯片")],
        summ={"title": "芯片选型", "summary": "定蓝牙芯片"},
    )

    # Case 1: First Reduce call hits 429 with Retry-After: 0 -> retries and returns full answer
    reduce_attempts = 0

    async def fake_retry_ok(msgs, timeout=60, kind="ask", on_delta=None, **extra):
        nonlocal reduce_attempts
        if kind == "ask_sub":
            if "目录筛选器" in msgs[0]["content"]:
                return {"choices": [{"message": {"content": json.dumps({"relevant": [{"id": cid, "score": 3}]})}}]}
            return {"choices": [{"message": {"content": json.dumps({
                "findings": [{"text": "采用低功耗蓝牙芯片", "line_ids": [1], "basis": "explicit", "speaker": "我"}]
            })}}]}
        reduce_attempts += 1
        if reduce_attempts == 1:
            raise urllib.error.HTTPError("u", 429, "rate limit", {"Retry-After": "0"}, None)
        ans = f"选用了低功耗蓝牙芯片 [{cid} 10:01:00]。"
        if on_delta:
            await on_delta(ans)
        return {"choices": [{"message": {"content": ans}}], "usage": {"prompt_tokens": 50, "completion_tokens": 20}}

    monkeypatch.setattr(model_client, "call", fake_retry_ok)
    deltas: list[str] = []
    async def on_ev(ev):
        if ev.get("type") == "delta":
            deltas.append(ev["delta"])

    r = anyio.run(lambda: ask_deep.ask_deep(
        "芯片怎么选的？", mode="deep_30d", now=dt.datetime(2026, 11, 15, 12), on_event=on_ev
    ))
    assert reduce_attempts == 2
    assert f"低功耗蓝牙芯片 [{cid} 10:01:00]" in r["answer"]
    assert "".join(deltas) == f"选用了低功耗蓝牙芯片 [{cid} 10:01:00]。"

    # Case 2: Reduce emits partial delta then fails with 429 -> MUST NOT retry (no duplicate text)
    reduce_attempts = 0
    deltas.clear()

    async def fake_mid_stream_429(msgs, timeout=60, kind="ask", on_delta=None, **extra):
        nonlocal reduce_attempts
        if kind == "ask_sub":
            if "目录筛选器" in msgs[0]["content"]:
                return {"choices": [{"message": {"content": json.dumps({"relevant": [{"id": cid, "score": 3}]})}}]}
            return {"choices": [{"message": {"content": json.dumps({
                "findings": [{"text": "采用低功耗蓝牙芯片", "line_ids": [1], "basis": "explicit", "speaker": "我"}]
            })}}]}
        reduce_attempts += 1
        if on_delta:
            await on_delta("前半句已吐出")
        raise urllib.error.HTTPError("u", 429, "mid-stream rate limit", {"Retry-After": "0"}, None)

    monkeypatch.setattr(model_client, "call", fake_mid_stream_429)
    with pytest.raises(urllib.error.HTTPError) as exc_info:
        anyio.run(lambda: ask_deep.ask_deep(
            "芯片怎么选的？", mode="deep_30d", now=dt.datetime(2026, 11, 15, 12), on_event=on_ev
        ))
    assert exc_info.value.code == 429
    assert reduce_attempts == 1, "must NOT retry Reduce after on_delta has started streaming"
    assert deltas == ["前半句已吐出"]


def test_wave_d3_deep_known_speaker_focus_balanced_sampling_and_reduce_fusion(tmp_path, monkeypatch):
    """P2: Asking about a known non-self named speaker (via canonical name or alias) with >25 cross-month
    talks + heavy unrelated noise focuses Stage 1/2 on that speaker with balanced early/recent coverage
    and fuses person summary points into Reduce without weakening Level-3 checked() timestamp guard;
    ordinary queries without named speakers skip the person path completely."""
    db.open_db(tmp_path / "person_deep.db")
    ask_deep.clear_catalog_cache()

    # Seed alias "林工" -> canonical "林明"
    with db.tx() as c:
        c.execute("INSERT INTO aliases (alias, name) VALUES (?, ?)", ("林工", "林明"))

    # 28 conversations with "林明" spanning 4 months (early Aug -> late Nov)
    person_cids: list[str] = []
    start_day = dt.datetime(2026, 8, 1, 10, 0, 0)
    for i in range(28):
        st = start_day + dt.timedelta(days=i * 4)
        cid = "c" + st.strftime("%Y%m%d%H%M%S")
        person_cids.append(cid)
        _seed_conv(
            cid, st.isoformat(timespec="milliseconds"),
            (st + dt.timedelta(minutes=10)).isoformat(timespec="milliseconds"),
            [(st.isoformat(timespec="milliseconds"), "林明", f"第 {i:02d} 次和林明讨论结构件与固件方案")],
            participants=["我", "林明"],
            summ={
                "title": f"林明进度会 #{i:02d}",
                "summary": f"与林明讨论第 {i:02d} 阶段进度",
                "people": [{"who": "林明", "points": [f"林明第 {i:02d} 阶段关键观点"]}],
                "todos": [{"owner": "林明", "text": f"交付第 {i:02d} 版图纸"}] if i == 27 else [],
            },
        )

    # 30 recent unrelated conversations (would crowd out 林明 without speaker focus!)
    noise_cids: list[str] = []
    noise_start = dt.datetime(2026, 11, 20, 8, 0, 0)
    for j in range(30):
        st = noise_start + dt.timedelta(hours=j * 2)
        cid = "c" + st.strftime("%Y%m%d%H%M%S")
        noise_cids.append(cid)
        _seed_conv(
            cid, st.isoformat(timespec="milliseconds"),
            (st + dt.timedelta(minutes=5)).isoformat(timespec="milliseconds"),
            [(st.isoformat(timespec="milliseconds"), "S1", f"无关杂谈主题 {j}")],
            participants=["我", "S1"],
            summ={"title": f"日常杂谈 {j}", "summary": f"日常无关聊天 {j}"},
        )

    extracted_cids: list[str] = []
    reduce_prompts: list[str] = []

    async def fake_llm(msgs, timeout=60, kind="ask", **extra):
        if kind == "ask_sub":
            user_p = msgs[1]["content"]
            if "目录筛选器" in msgs[0]["content"]:
                # Return ALL conversations in each shard with score=3 to simulate noisy screening
                shard_cids = re.findall(r"\[(c\d{14})\]", user_p)
                return {"choices": [{"message": {"content": json.dumps({
                    "relevant": [{"id": cid, "score": 3} for cid in shard_cids[:ask_deep.MAX_SCREEN_PER_SHARD]]
                })}}]}
            # Track which conversations reached Stage-2 extraction
            title_line = msgs[1]["content"].splitlines()[1]
            extracted_cids.append(title_line)
            return {"choices": [{"message": {"content": json.dumps({
                "findings": [{"text": f"精读要点：{title_line}", "line_ids": [1], "basis": "explicit", "speaker": "林明"}]
            })}}]}
        reduce_prompts.append(msgs[1]["content"])
        # Intentionally cite one unextracted person conversation with a hallucinated timestamp to test Level-3 guard!
        unextracted_cid = person_cids[1]
        extracted_first = person_cids[0]
        return {"choices": [{"message": {"content": (
            f"早期讨论 [{extracted_first} 10:00:00]，未精读记录编造时间 [{unextracted_cid} 10:59:59]，近期进度 [{person_cids[-1]} 10:00:00]。"
        )}}]}

    monkeypatch.setattr(model_client, "call", fake_llm)
    now = dt.datetime(2026, 11, 28, 12)

    # 1) Query mentioning alias "林工" -> resolves to "林明", focuses Stage 2 on 林明 across early/recent months
    r_person = anyio.run(lambda: ask_deep.ask_deep(
        "过去四个月我和林工聊过哪些关键进展？", mode="deep_all", now=now, max_shard_chars=2500
    ))
    assert r_person["meta"]["matched_speakers"] == ["林明"]
    assert r_person["meta"]["selected"] == ask_deep.MAX_CANDIDATES
    assert all("林明进度会" in ln for ln in extracted_cids), f"noise crowded out speaker: {extracted_cids}"
    assert any("林明进度会 #00" in ln for ln in extracted_cids), f"missing earliest history: {extracted_cids}"
    assert any("林明进度会 #27" in ln for ln in extracted_cids), f"missing latest history: {extracted_cids}"
    # Reduce received fused person summary block covering early & late without sentence-level HH:MM:SS
    assert "已知说话人「林明」跨时间摘要要点" in reduce_prompts[0]
    assert "不可编造句级时间" in reduce_prompts[0]
    assert "林明第 00 阶段关键观点" in reduce_prompts[0]
    assert "林明第 27 阶段关键观点" in reduce_prompts[0]
    # Level-3 checked(): verified timestamps survive, hallucinated timestamp on summary-only conv stripped to [cid]
    assert f"[{person_cids[0]} 10:00:00]" in r_person["answer"]
    assert f"[{person_cids[-1]} 10:00:00]" in r_person["answer"]
    assert f"[{person_cids[1]} 10:59:59]" not in r_person["answer"]
    assert f"编造时间 [{person_cids[1]}]" in r_person["answer"]

    # 2) Ordinary query mentioning only generic "我" and "S1" -> does NOT trigger person path
    extracted_cids.clear()
    reduce_prompts.clear()
    r_plain = anyio.run(lambda: ask_deep.ask_deep(
        "我和 S1 最近聊过什么日常杂谈？", mode="deep_all", now=now, max_shard_chars=2500
    ))
    assert r_plain["meta"]["matched_speakers"] == []
    assert "已知说话人" not in reduce_prompts[0]


def test_wave_d3_r2_person_seed_skipped_conversations_dedup_and_interleave(tmp_path, monkeypatch):
    """R2 P1-1: When person screening shard fails while another shard succeeds, seed person conversations
    must be deduplicated by conv ID when computing skipped_conversations (0 if all extracted, 1 per
    actually unread conv, never double-counted). Also verifies newest/earliest/middle shard interleaving."""
    assert ask_deep._interleave_shards([[0], [1], [2], [3], [4]]) == [[0], [4], [2], [1], [3]]

    db.open_db(tmp_path / "p1_1_seed_dedup.db")
    ask_deep.clear_catalog_cache()
    base = dt.datetime(2026, 10, 1, 10, 0, 0)
    person_cids = []
    for i in range(3):
        st = base + dt.timedelta(days=i * 15)
        cid = "c" + st.strftime("%Y%m%d%H%M%S")
        person_cids.append(cid)
        _seed_conv(
            cid, st.isoformat(timespec="milliseconds"),
            (st + dt.timedelta(minutes=5)).isoformat(timespec="milliseconds"),
            [(st.isoformat(timespec="milliseconds"), "陈工", f"和陈工第 {i} 次评审电路")],
            participants=["我", "陈工"],
            summ={"title": f"陈工评审 {i}", "summary": f"电路评审 {i}"},
        )
    # Two unrelated conversations in a separate shard that succeeds
    for j in range(2):
        st = base + dt.timedelta(days=40 + j)
        cid = "c" + st.strftime("%Y%m%d%H%M%S")
        _seed_conv(
            cid, st.isoformat(timespec="milliseconds"),
            (st + dt.timedelta(minutes=5)).isoformat(timespec="milliseconds"),
            [(st.isoformat(timespec="milliseconds"), "S1", f"日常记录 {j}")],
            participants=["我", "S1"],
            summ={"title": f"日常 {j}", "summary": f"无关内容 {j}"},
        )

    now = dt.datetime(2026, 11, 20, 12)

    # Case A: Person shard fails, other shard succeeds; all 3 person seeds extract cleanly -> skipped_conversations == 0
    async def fail_person_shard_all_extract(msgs, kind="ask", **extra):
        if kind == "ask_sub":
            user_p = msgs[1]["content"]
            if "目录筛选器" in msgs[0]["content"]:
                if any(cid in user_p for cid in person_cids):
                    raise RuntimeError("person shard transient failure")
                return {"choices": [{"message": {"content": '{"relevant": []}'}}]}
            return {"choices": [{"message": {"content": '{"findings": [{"text": "电路评审结论", "line_ids": [1], "basis": "explicit", "speaker": "陈工"}]}'}}]}
        return {"choices": [{"message": {"content": f"三次评审均已完成 [{person_cids[0]} 10:00:00]。"}}]}

    monkeypatch.setattr(model_client, "call", fail_person_shard_all_extract)
    r_all = anyio.run(lambda: ask_deep.ask_deep("我和陈工评审过哪些电路？", mode="deep_all", now=now))
    assert r_all["meta"]["extracted"] == 3
    assert r_all["meta"]["skipped_conversations"] == 0, f"expected 0 unread when all seeds extracted, got {r_all['meta']}"

    # Case B: Same setup, but 1 of the 3 person seeds fails extraction -> skipped_conversations == 1 (never 2 or 3!)
    async def fail_person_shard_one_extract_fails(msgs, kind="ask", **extra):
        if kind == "ask_sub":
            user_p = msgs[1]["content"]
            if "目录筛选器" in msgs[0]["content"]:
                if any(cid in user_p for cid in person_cids):
                    raise RuntimeError("person shard transient failure")
                return {"choices": [{"message": {"content": '{"relevant": []}'}}]}
            if "陈工评审 1" in user_p:
                raise RuntimeError("extract failure on seed 1")
            return {"choices": [{"message": {"content": '{"findings": [{"text": "电路评审结论", "line_ids": [1], "basis": "explicit", "speaker": "陈工"}]}'}}]}
        return {"choices": [{"message": {"content": f"部分评审结果 [{person_cids[0]} 10:00:00]。"}}]}

    monkeypatch.setattr(model_client, "call", fail_person_shard_one_extract_fails)
    r_part = anyio.run(lambda: ask_deep.ask_deep("我和陈工评审过哪些电路？", mode="deep_all", now=now))
    assert r_part["meta"]["extracted"] == 2
    assert r_part["meta"]["skipped_conversations"] == 1, f"expected exact 1 unread seed, got {r_part['meta']}"


def test_wave_d3_r2_dsml_filler_triggers_fallback_reverse_pack_and_voice_degrade(tmp_path, monkeypatch):
    """R2 P1-2: Pre-DSML filler without citations triggers plain-text fallback; fallback packs newest
    tool results first under 24k budget; if fallback fails, cleaned prose is kept; voice degraded copy
    never mentions deep search."""
    db.open_db(tmp_path / "dsml_r2.db")
    cid = "c20261110100000"
    _seed_conv(
        cid, "2026-11-10T10:00:00.000", "2026-11-10T10:10:00.000",
        [("2026-11-10T10:01:00.000", "我", "最终决定把采样率定为 16kHz")],
        summ={"title": "采样率讨论", "summary": "确定采样率 16kHz"},
    )
    now = dt.datetime(2026, 11, 12, 12)
    tool_round = {"tool_calls": [{"id": "t1", "type": "function", "function": {"name": "search", "arguments": '{"q": "采样率"}'}}]}

    # Reverse-pack check: newer precise tool outputs survive 24k budget even when early rounds are huge
    huge_old = "旧结果噪声" * 6000
    newest_hit = "最新精准命中：采样率 16kHz"
    fb_msgs = ask._plain_fallback_msgs("sys", "采样率", [("search", '{"q":"a"}', huge_old), ("grep", '{"q":"16k"}', newest_hit)])
    assert newest_hit in fb_msgs[1]["content"]

    # Case 1: Filler text before DSML (no citations) -> triggers tool-free fallback and returns real answer
    call_idx = 0
    fallback_triggered = False

    async def fake_filler_dsml(msgs, timeout=120, on_delta=None, **extra):
        nonlocal call_idx, fallback_triggered
        idx = call_idx
        call_idx += 1
        if idx < ask.ROUNDS:
            return {"choices": [{"message": tool_round}]}
        if idx == ask.ROUNDS:
            return {"choices": [{"message": {"content": '让我再查一下具体内容。<||DSML||calls><||DSML||invoke name="grep">{"q":"采样率"}</||DSML||invoke></||DSML||calls>'}}]}
        fallback_triggered = True
        assert "tools" not in extra and all(m.get("role") != "tool" for m in msgs)
        return {"choices": [{"message": {"content": f"最终决定采用 16kHz 采样率 [{cid}]。"}}]}

    monkeypatch.setattr(model_client, "call", fake_filler_dsml)
    r = anyio.run(lambda: ask.ask("采样率最终定多少？", now))
    assert fallback_triggered is True
    assert "DSML" not in r["answer"] and "让我再查一下" not in r["answer"]
    assert f"16kHz 采样率 [{cid}]" in r["answer"]

    # Case 2: Filler + DSML where fallback fails -> keeps cleaned non-empty answer with zero DSML
    call_idx = 0
    async def fake_filler_fallback_fail(msgs, timeout=120, **extra):
        nonlocal call_idx
        idx = call_idx
        call_idx += 1
        if idx < ask.ROUNDS:
            return {"choices": [{"message": tool_round}]}
        if idx == ask.ROUNDS:
            return {"choices": [{"message": {"content": "当时讨论过采样率方案。<||DSML||calls>broken"}}]}
        raise RuntimeError("fallback transient error")

    monkeypatch.setattr(model_client, "call", fake_filler_fallback_fail)
    r_keep = anyio.run(lambda: ask.ask("采样率？", now))
    assert r_keep["answer"] == "当时讨论过采样率方案。"

    # Case 3: Voice path (on is not None) pure DSML degradation omits "切换深度查询"
    call_idx = 0
    async def fake_voice_always_dsml(msgs, timeout=120, **extra):
        nonlocal call_idx
        idx = call_idx
        call_idx += 1
        if idx < ask.ROUNDS:
            return {"choices": [{"message": tool_round}]}
        return {"choices": [{"message": {"content": "<||DSML||calls>only_dsml"}}]}

    monkeypatch.setattr(model_client, "call", fake_voice_always_dsml)
    async def voice_cb(ev):
        pass
    r_voice = anyio.run(lambda: ask.ask("采样率？", now, on=voice_cb))
    assert r_voice["answer"] == "这次没整理好，请再问一次。"
    assert "深度" not in r_voice["answer"] and "DSML" not in r_voice["answer"]
