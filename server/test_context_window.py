"""Tests for shared db.context_window / db.context_windows primitives and GET /api/transcript/window.

Covers all required boundary conditions (cross-conversation, cross-day, same-start rowid tie-break,
NULL device imported recordings, at normalization & timezone rejection, equidistant prev/next tie-break,
around_s nearest-sentence selection, around_s vs before_n/after_n precedence, media_view across multiple
conversations, summary.transcript(rows, False), grep batch SQL count, HTTP validation) plus a 20-seed
randomized property test against a completely independent naive reference oracle.
"""
from __future__ import annotations

import datetime as dt
import json
import random
import sqlite3

import anyio
import pytest
from fastapi import HTTPException

from alldayrec import core, db, mcp_server, routes_api, server, summary


def _seed_conv(cid: str, start: str, end: str, device: str | None, participants: list[str] | None = None, summ: dict | None = None):
    with db.tx() as c:
        db.insert_conversation(c, {
            "id": cid, "start": start, "end": end,
            "participants": participants or ["我"], "sentences": 1, "speech_s": 10.0, "device": device,
        })
        if summ is not None:
            db.put_summary({"conversation": cid, "status": "done", **summ}, c)


def test_window_cross_conversation_and_cross_day(tmp_path):
    """Window anchored near midnight crosses both conversation and day boundaries without crossing devices."""
    db.open_db(tmp_path / "cross.db")
    _seed_conv("c_day1", "2026-10-01T23:59:00.000", "2026-10-01T23:59:59.000", "mic1")
    _seed_conv("c_day2", "2026-10-02T00:00:00.000", "2026-10-02T00:01:00.000", "mic1")
    with db.tx() as c:
        rids = db.insert_sentences(c, [
            {"id": "d1_1", "start": "2026-10-01T23:59:40.000", "end": "2026-10-01T23:59:42.000", "speaker": "我", "text": "夜里第一句", "source": "mic1"},
            {"id": "d1_2", "start": "2026-10-01T23:59:55.000", "end": "2026-10-01T23:59:58.000", "speaker": "我", "text": "午夜锚点句 声纹", "source": "mic1"},
            {"id": "other", "start": "2026-10-01T23:59:56.000", "end": "2026-10-01T23:59:57.000", "speaker": "我", "text": "另一台设备干扰", "source": "mic2"},
            {"id": "d2_1", "start": "2026-10-02T00:00:05.000", "end": "2026-10-02T00:00:08.000", "speaker": "老王", "text": "次日第一句", "source": "mic1"},
            {"id": "d2_2", "start": "2026-10-02T00:00:20.000", "end": "2026-10-02T00:00:22.000", "speaker": "我", "text": "次日第二句", "source": "mic1"},
        ])

    hits = db.search_sentences("午夜锚点句")
    assert len(hits) == 1 and hits[0]["rowid"] == rids[1] and hits[0]["id"] == "d1_2"

    win = db.context_window(rowid=hits[0]["rowid"], before_n=2, after_n=2)
    assert [r["id"] for r in win] == ["d1_1", "d1_2", "d2_1", "d2_2"]
    assert [r["rowid"] for r in win] == [rids[0], rids[1], rids[3], rids[4]]
    assert [r["conv_id"] for r in win] == ["c_day1", "c_day1", "c_day2", "c_day2"]
    assert [r["hit"] for r in win] == [False, True, False, False]
    assert all(r["source"] == "mic1" for r in win)


def test_window_same_start_tiebreak_by_rowid(tmp_path):
    """Sentences with identical start timestamps are strictly ordered by rowid."""
    db.open_db(tmp_path / "tie.db")
    ts = "2026-10-01T10:00:00.000"
    with db.tx() as c:
        rids = db.insert_sentences(c, [
            {"id": f"s{i}", "start": ts, "end": ts, "speaker": "我", "text": f"同刻第{i}句", "source": "phone"}
            for i in range(5)
        ])

    win = db.context_window(rowid=rids[2], before_n=1, after_n=1)
    assert [r["rowid"] for r in win] == [rids[1], rids[2], rids[3]]
    assert [r["id"] for r in win] == ["s1", "s2", "s3"]
    assert [r["hit"] for r in win] == [False, True, False]

    win_at = db.context_window(at=ts, device="phone", before_n=2, after_n=2)
    assert [r["rowid"] for r in win_at] == [rids[0], rids[1], rids[2]]
    assert [r["hit"] for r in win_at] == [True, False, False]


def test_window_null_device_imported_recordings(tmp_path):
    """Imported recordings with source IS NULL stay strictly isolated from named devices."""
    db.open_db(tmp_path / "null_dev.db")
    _seed_conv("c_null", "2026-10-01T10:00:00.000", "2026-10-01T10:05:00.000", None)
    _seed_conv("c_phone", "2026-10-01T10:00:00.000", "2026-10-01T10:05:00.000", "phone")
    with db.tx() as c:
        rids = db.insert_sentences(c, [
            {"id": "n0", "start": "2026-10-01T10:00:00.000", "end": "2026-10-01T10:00:02.000", "speaker": "我", "text": "导入空值0", "source": None},
            {"id": "n1", "start": "2026-10-01T10:00:10.000", "end": "2026-10-01T10:00:12.000", "speaker": "我", "text": "导入空值1", "source": None},
            {"id": "n2", "start": "2026-10-01T10:00:20.000", "end": "2026-10-01T10:00:22.000", "speaker": "我", "text": "导入空值2", "source": None},
            {"id": "p0", "start": "2026-10-01T10:00:05.000", "end": "2026-10-01T10:00:07.000", "speaker": "我", "text": "手机录音0", "source": "phone"},
            {"id": "p1", "start": "2026-10-01T10:00:15.000", "end": "2026-10-01T10:00:17.000", "speaker": "我", "text": "手机录音1", "source": "phone"},
        ])

    # By rowid on NULL source
    w_null = db.context_window(rowid=rids[1], before_n=5, after_n=5)
    assert [r["id"] for r in w_null] == ["n0", "n1", "n2"] and all(r["source"] is None for r in w_null)
    assert all(r["conv_id"] == "c_null" for r in w_null)

    # By conv_id (device=None) + at -> infers source from first sentence owned by c_null (NULL), never mixes phone
    w_conv = db.context_window(conv_id="c_null", at="2026-10-01T10:00:10.000", before_n=5, after_n=5)
    assert [r["id"] for r in w_conv] == ["n0", "n1", "n2"] and all(r["source"] is None for r in w_conv)

    # device="" behaves identically to device=None (infers source from anchor)
    w_infer = db.context_window(at="2026-10-01T10:00:10.000", device="", before_n=5, after_n=5)
    assert [r["id"] for r in w_infer] == ["n0", "n1", "n2"]

    # Named device never mixes NULL
    w_phone = db.context_window(at="2026-10-01T10:00:05.000", device="phone", before_n=5, after_n=5)
    assert [r["id"] for r in w_phone] == ["p0", "p1"] and all(r["source"] == "phone" for r in w_phone)


def test_window_equidistant_prev_next_picks_next(tmp_path):
    """When prev and next sentences are equidistant from `at` (and neither covers `at`), the later sentence wins."""
    db.open_db(tmp_path / "equidist.db")
    with db.tx() as c:
        db.insert_sentences(c, [
            {"id": "prev", "start": "2026-10-01T10:00:10.000", "end": "2026-10-01T10:00:12.000", "speaker": "我", "text": "前句", "source": "mic"},
            {"id": "next", "start": "2026-10-01T10:00:20.000", "end": "2026-10-01T10:00:22.000", "speaker": "我", "text": "后句", "source": "mic"},
        ])

    # Count mode: at=10:00:15 is exactly 5.0s from both prev (10:00:10) and next (10:00:20)
    w_cnt = db.context_window(at="2026-10-01T10:00:15", device="mic", before_n=5, after_n=5)
    assert [(r["id"], r["hit"]) for r in w_cnt] == [("prev", False), ("next", True)]

    # Time mode (around_s): same equidistant tie-break
    w_sec = db.context_window(at="2026-10-01T10:00:15", device="mic", around_s=30)
    assert [(r["id"], r["hit"]) for r in w_sec] == [("prev", False), ("next", True)]


def test_window_around_s_no_exact_match_picks_nearest(tmp_path):
    """When `around_s` window has no exact match and no covering sentence, `hit` marks the nearest sentence."""
    db.open_db(tmp_path / "nearest.db")
    with db.tx() as c:
        db.insert_sentences(c, [
            {"id": "far_early", "start": "2026-10-01T10:00:00.000", "end": "2026-10-01T10:00:02.000", "speaker": "我", "text": "早远句", "source": "mic"},
            {"id": "closest", "start": "2026-10-01T10:00:12.000", "end": "2026-10-01T10:00:13.000", "speaker": "我", "text": "最近句", "source": "mic"},
            {"id": "far_late", "start": "2026-10-01T10:00:25.000", "end": "2026-10-01T10:00:27.000", "speaker": "我", "text": "晚远句", "source": "mic"},
        ])

    win = db.context_window(at="2026-10-01T10:00:15", device="mic", around_s=30)
    assert [(r["id"], r["hit"]) for r in win] == [("far_early", False), ("closest", True), ("far_late", False)]


def test_window_at_normalization_and_timezone_rejection(tmp_path):
    """`at` is normalized once before SQL comparison: rejects Z/+08:00, normalizes space->T and date-only->00:00:00."""
    db.open_db(tmp_path / "at_norm.db")
    with db.tx() as c:
        db.insert_sentences(c, [
            {"id": "midnight", "start": "2026-10-01T00:00:05.000", "end": "2026-10-01T00:00:07.000", "speaker": "我", "text": "零点句", "source": "mic"},
            {"id": "s0", "start": "2026-10-01T10:00:05.000", "end": "2026-10-01T10:00:07.000", "speaker": "我", "text": "早句", "source": "mic"},
            {"id": "s1", "start": "2026-10-01T10:00:15.000", "end": "2026-10-01T10:00:17.000", "speaker": "我", "text": "目标句", "source": "mic"},
            {"id": "s2", "start": "2026-10-01T10:00:25.000", "end": "2026-10-01T10:00:27.000", "speaker": "我", "text": "晚句", "source": "mic"},
        ])

    # The DB still rejects aware values. HTTP normalizes them at the boundary.
    for tz_at in ("2026-10-01T02:00:15Z", "2026-10-01T10:00:15+08:00", "2026-10-01T10:00:15-05:00"):
        with pytest.raises(ValueError, match="timezone"):
            db.context_window(at=tz_at, device="mic")
        expected = dt.datetime.fromisoformat(tz_at).astimezone().replace(tzinfo=None)
        assert anyio.run(lambda a=tz_at: routes_api.transcript_window(at=a, device="mic")) == db.context_window(
            at=expected.isoformat(), device="mic")

    # Space-separated timestamp works identically to 'T' in both count and around_s modes
    w_space_cnt = db.context_window(at="2026-10-01 10:00:15", device="mic", before_n=1, after_n=1)
    assert [(r["id"], r["hit"]) for r in w_space_cnt] == [("s0", False), ("s1", True), ("s2", False)]
    w_space_sec = db.context_window(at="2026-10-01 10:00:15", device="mic", around_s=5)
    assert [(r["id"], r["hit"]) for r in w_space_sec] == [("s1", True)]

    # Date-only treated as 00:00:00
    w_date = db.context_window(at="2026-10-01", device="mic", before_n=0, after_n=1)
    assert [(r["id"], r["hit"]) for r in w_date] == [("midnight", True), ("s0", False)]
    w_date_sec = db.context_window(at="2026-10-01", device="mic", around_s=10)
    assert [(r["id"], r["hit"]) for r in w_date_sec] == [("midnight", True)]


def test_around_s_precedence_and_clamping(tmp_path):
    """When both around_s and before_n/after_n are given, around_s takes precedence (pinned to docstring)."""
    db.open_db(tmp_path / "prec.db")
    base = dt.datetime(2026, 10, 1, 10, 0, 0)
    with db.tx() as c:
        rids = db.insert_sentences(c, [
            {
                "id": f"r{i}",
                "start": (base + dt.timedelta(seconds=i * 5)).isoformat(timespec="milliseconds"),
                "end": (base + dt.timedelta(seconds=i * 5 + 2)).isoformat(timespec="milliseconds"),
                "speaker": "我",
                "text": f"句{i}",
                "source": "mic",
            }
            for i in range(140)
        ])

    w1 = db.context_window(rowid=rids[70], before_n=1, after_n=1, around_s=15)
    assert [r["id"] for r in w1] == [f"r{i}" for i in range(67, 74)]
    assert [r["hit"] for r in w1] == [i == 70 for i in range(67, 74)]

    w2 = db.context_window(rowid=rids[70], before_n=20, after_n=20, around_s=5)
    assert [r["id"] for r in w2] == ["r69", "r70", "r71"]

    w_cap_n = db.context_window(rowid=rids[70], before_n=200, after_n=200)
    assert len(w_cap_n) == 101 and w_cap_n[0]["id"] == "r20" and w_cap_n[-1]["id"] == "r120"

    w_cap_s = db.context_window(rowid=rids[70], around_s=999)
    assert w_cap_s[0]["id"] == "r10" and w_cap_s[-1]["id"] == "r130" and len(w_cap_s) == 121

    w_zero = db.context_window(rowid=rids[70], around_s=0)
    assert [r["id"] for r in w_zero] == ["r70"] and w_zero[0]["hit"] is True

    w_zero_n = db.context_window(rowid=rids[70], before_n=0, after_n=0)
    assert [r["id"] for r in w_zero_n] == ["r70"] and w_zero_n[0]["hit"] is True


def test_window_media_view_and_transcript_false_suppression(tmp_path):
    """Under media_view, rows spanning multiple conversations use each row's own summary; s=False suppresses marks."""
    t = db.open_db(tmp_path / "media.db")
    t.media_view = True
    _seed_conv("c1", "2026-10-01T10:00:00.000", "2026-10-01T10:00:20.000", "mic", summ={
        "media_spans": [{"from": "2026-10-01T10:00:05.000", "to": "2026-10-01T10:00:10.000"}],
        "broadcast_spans": [],
    })
    _seed_conv("c2", "2026-10-01T10:00:30.000", "2026-10-01T10:00:50.000", "mic", summ={
        "media_spans": [],
        "broadcast_spans": [{"from": "2026-10-01T10:00:35.000", "to": "2026-10-01T10:00:40.000"}],
    })
    with db.tx() as c:
        rids = db.insert_sentences(c, [
            {"id": "s0", "start": "2026-10-01T10:00:05.000", "end": "2026-10-01T10:00:08.000", "speaker": "S1", "text": "视频外放", "source": "mic"},
            {"id": "s1", "start": "2026-10-01T10:00:15.000", "end": "2026-10-01T10:00:18.000", "speaker": "我", "text": "现场话1", "source": "mic"},
            {"id": "s2", "start": "2026-10-01T10:00:25.000", "end": "2026-10-01T10:00:27.000", "speaker": "我", "text": "孤儿句", "source": "mic"},
            {"id": "s3", "start": "2026-10-01T10:00:35.000", "end": "2026-10-01T10:00:38.000", "speaker": "S1", "text": "站台广播", "source": "mic"},
            {"id": "s4", "start": "2026-10-01T10:00:45.000", "end": "2026-10-01T10:00:48.000", "speaker": "我", "text": "现场话2", "source": "mic"},
        ])

    win = db.context_window(rowid=rids[2], before_n=2, after_n=2)
    assert [(r["id"], r["conv_id"], r["media"]) for r in win] == [
        ("s0", "c1", "media"), ("s1", "c1", None), ("s2", None, None), ("s3", "c2", "broadcast"), ("s4", "c2", None),
    ]
    rendered = summary.transcript(win)
    assert "S1（外放）: 视频外放" in rendered and "S1（广播）: 站台广播" in rendered and "我: 现场话1" in rendered
    # Explicit s=False suppresses media marks even when rows already carry r["media"]
    suppressed = summary.transcript(win, False)
    assert "（外放）" not in suppressed and "（广播）" not in suppressed and "S1: 视频外放" in suppressed and "S1: 站台广播" in suppressed

    t.media_view = False
    win_off = db.context_window(rowid=rids[2], before_n=2, after_n=2)
    assert all(r["media"] is None for r in win_off)


def test_grep_batch_windows_eliminates_n_plus_1(tmp_path):
    """30-hit MCP grep resolves conversations and summaries in batch (not per-row / per-hit N+1)."""
    t = db.open_db(tmp_path / "batch_grep.db")
    t.media_view = True
    base = dt.datetime(2026, 10, 1, 9, 0, 0)
    with db.tx() as c:
        rows = []
        for ci in range(30):
            cs = base + dt.timedelta(minutes=ci * 10)
            ce = cs + dt.timedelta(minutes=5)
            cid = f"c{ci:02d}"
            db.insert_conversation(c, {
                "id": cid, "start": cs.isoformat(timespec="milliseconds"),
                "end": ce.isoformat(timespec="milliseconds"),
                "participants": ["我"], "sentences": 5, "speech_s": 20.0, "device": "phone",
            })
            db.put_summary({"conversation": cid, "status": "done", "media_spans": [], "broadcast_spans": []}, c)
            for j in range(5):
                st = (cs + dt.timedelta(seconds=j * 10)).isoformat(timespec="milliseconds")
                en = (cs + dt.timedelta(seconds=j * 10 + 4)).isoformat(timespec="milliseconds")
                txt = f"批量验证关键词 第{ci}段" if j == 2 else f"上下文填充{ci}_{j}"
                rows.append({"id": f"r{ci}_{j}", "start": st, "end": en, "speaker": "我", "text": txt, "source": "phone"})
        db.insert_sentences(c, rows)

    sqls_cold: list[str] = []
    conn = db.conn()
    conn.set_trace_callback(lambda s: sqls_cold.append(s) if not s.startswith("--") else None)
    try:
        text, sc = mcp_server.grep("批量验证关键词", limit=30, around=2)
    finally:
        conn.set_trace_callback(None)

    assert len(sc["evidence"]) == 30 and len(sc["windows"]) == 30
    assert all(len(w) == 5 for w in sc["windows"])
    summ_cold = [s for s in sqls_cold if "FROM summaries" in s]
    assert len(summ_cold) == 1, f"expected 1 batched summary query, got {len(summ_cold)}"
    assert len(sqls_cold) < 105, f"expected cold SQL count < 105 (was 356), got {len(sqls_cold)}"

    # Warm conv_cache: 0 conversation queries, 1 batched summary query, < 70 total SQL
    sqls_warm: list[str] = []
    conn.set_trace_callback(lambda s: sqls_warm.append(s) if not s.startswith("--") else None)
    try:
        mcp_server.grep("批量验证关键词", limit=30, around=2)
    finally:
        conn.set_trace_callback(None)
    assert len([s for s in sqls_warm if "FROM summaries" in s]) == 1
    assert len([s for s in sqls_warm if "FROM conversations" in s]) == 0
    assert len(sqls_warm) < 70, f"expected warm SQL count < 70 (was 356), got {len(sqls_warm)}"


def test_http_transcript_window_endpoint(tmp_path, monkeypatch):
    """GET /api/transcript/window maps 1-to-1 to db.context_window and validates bad query params."""
    t = db.open_db(tmp_path / "http_win.db")
    t.media_view = True
    t.token = "tok123"
    monkeypatch.setattr(core, "TENANTS", [t])
    _seed_conv("c1", "2026-10-01T10:00:00.000", "2026-10-01T10:01:00.000", "phone", summ={
        "media_spans": [{"from": "2026-10-01T10:00:00.000", "to": "2026-10-01T10:00:00.000"}],
        "broadcast_spans": [],
    })
    with db.tx() as c:
        rids = db.insert_sentences(c, [
            {"id": "h0", "start": "2026-10-01T10:00:00.000", "end": "2026-10-01T10:00:02.000", "speaker": "S1", "text": "外放句", "source": "phone"},
            {"id": "h1", "start": "2026-10-01T10:00:10.000", "end": "2026-10-01T10:00:12.000", "speaker": "我", "text": "命中句", "source": "phone"},
            {"id": "h2", "start": "2026-10-01T10:00:20.000", "end": "2026-10-01T10:00:22.000", "speaker": "我", "text": "后一句", "source": "phone"},
        ])

    for kwargs in (
        {},
        {"rowid": rids[1], "before_n": -1},
        {"rowid": rids[1], "after_n": -1},
        {"rowid": rids[1], "around_s": -5},
        {"rowid": rids[1], "around_s": float("nan")},
        {"rowid": rids[1], "around_s": float("inf")},
        {"at": "not-a-timestamp"},
        {"at": "2026-10-01T10:00:10ZZ"},
        {"at": "2026-10-01T10:00:10+28:00"},
    ):
        with pytest.raises(HTTPException) as exc:
            anyio.run(lambda kw=kwargs: routes_api.transcript_window(**kw))
        assert exc.value.status_code == 400, kwargs

    async def get(qs: str):
        out = []

        async def receive():
            return {"type": "http.request", "body": b"", "more_body": False}

        async def send(x):
            out.append(x)

        await server.app({
            "type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "method": "GET",
            "scheme": "http", "path": "/api/transcript/window", "raw_path": b"/api/transcript/window",
            "query_string": qs.encode(), "root_path": "",
            "headers": [(b"host", b"live.test"), (b"authorization", b"Bearer tok123")],
            "client": ("127.0.0.1", 1), "server": ("test", 80),
        }, receive, send)
        status = next(x for x in out if x["type"] == "http.response.start")["status"]
        body = b"".join(x.get("body", b"") for x in out)
        return status, json.loads(body)

    status, data = anyio.run(get, f"rowid={rids[1]}&before_n=1&after_n=1")
    assert status == 200 and [r["id"] for r in data] == ["h0", "h1", "h2"]
    assert [r["hit"] for r in data] == [False, True, False]
    assert [r["media"] for r in data] == ["media", None, None]

    status2, data2 = anyio.run(get, "conv_id=c1&at=2026-10-01%2010:00:10&around_s=10")
    assert status2 == 200 and [r["id"] for r in data2] == ["h0", "h1", "h2"]


def test_window_query_plan_uses_source_start_index(tmp_path):
    """Context window queries use the existing sentences_source_start(source, start) index."""
    db.open_db(tmp_path / "plan.db")
    c = db.conn()
    for sql, args in (
        ("SELECT rowid, id, start, end, speaker, text, source FROM sentences"
         " WHERE source = ? AND (start, rowid) < (?, ?) ORDER BY start DESC, rowid DESC LIMIT ?",
         ("mic", "2026-10-01T10:00:00.000", 5, 5)),
        ("SELECT rowid, id, start, end, speaker, text, source FROM sentences"
         " WHERE source IS NULL AND (start, rowid) > (?, ?) ORDER BY start ASC, rowid ASC LIMIT ?",
         ("2026-10-01T10:00:00.000", 5, 5)),
        ("SELECT rowid, id, start, end, speaker, text, source FROM sentences"
         " WHERE source = ? AND start >= ? AND start <= ? ORDER BY start ASC, rowid ASC",
         ("mic", "2026-10-01T10:00:00", "2026-10-01T10:05:00.999999")),
    ):
        plan = " ".join(str(r[3]) for r in c.execute("EXPLAIN QUERY PLAN " + sql, args).fetchall())
        assert "sentences_source_start" in plan, (sql, plan)
        assert "TEMP B-TREE" not in plan.upper(), (sql, plan)


def _oracle_normalize_at(s: str) -> tuple[str, dt.datetime]:
    """Independent local ISO parser for the oracle (never calls db._normalize_at)."""
    d = dt.datetime.fromisoformat(s.strip())
    if d.tzinfo is not None:
        raise ValueError("timezone not allowed")
    if d.microsecond == 0:
        return d.isoformat(timespec="seconds"), d
    return d.isoformat(timespec="milliseconds" if d.microsecond % 1000 == 0 else "microseconds"), d


def _oracle_pick(rows_list: list[tuple], at_dt: dt.datetime) -> tuple | None:
    """Completely independent anchor selector (never calls db._pick_anchor):
    exact start == at_dt > covering sentence (start <= at_dt <= end) > nearest start (tie -> start >= at_dt, then rowid)."""
    cands = sorted((r for r in rows_list if r is not None), key=lambda r: (r[2], r[0]))
    if not cands:
        return None
    for r in cands:
        if dt.datetime.fromisoformat(r[2]) == at_dt:
            return r
    for r in cands:
        st = dt.datetime.fromisoformat(r[2])
        en = dt.datetime.fromisoformat(r[3]) if r[3] else st
        if st <= at_dt <= en:
            return r
    best_row = None
    best_key = None
    for r in cands:
        diff = (dt.datetime.fromisoformat(r[2]) - at_dt).total_seconds()
        # Equidistant tie-break: later/at sentence (diff >= 0) beats earlier sentence (diff < 0)
        key = (abs(diff), 0 if diff >= 0 else 1, r[2], r[0])
        if best_key is None or key < best_key:
            best_key = key
            best_row = r
    return best_row


def _oracle_context_window(
    c: sqlite3.Connection,
    *,
    media_view: bool,
    conv_id: str | None = None,
    at: str | None = None,
    device: str | None = None,
    before_n: int = 5,
    after_n: int = 5,
    around_s: float | None = None,
    rowid: int | None = None,
    sentence_id: str | None = None,
) -> list[dict]:
    """Completely independent naive reference implementation (calls zero db._* helpers)."""
    all_rows = [
        tuple(r)
        for r in c.execute(
            "SELECT rowid, id, start, end, speaker, text, source FROM sentences ORDER BY start ASC, rowid ASC"
        ).fetchall()
    ]

    def resolve_conv_sql(src: str | None, st: str) -> str | None:
        r = c.execute(
            "SELECT k.id FROM conversations k WHERE k.start <= ? AND k.end >= ?"
            " AND (k.device IS NULL OR k.device = ?) ORDER BY k.start DESC, k.rowid DESC LIMIT 1",
            (st, st, src),
        ).fetchone()
        return r[0] if r else None

    conv = db.conversation(conv_id) if conv_id else None
    if conv_id and conv is None:
        return []
    dev = device or None
    use_time = around_s is not None
    sec = max(0.0, min(float(around_s), 300.0)) if use_time else 0.0

    def pick_prev_next(rows_list: list[tuple], at_iso: str, at_dt: dt.datetime) -> tuple | None:
        prev_r = next((r for r in reversed(rows_list) if r[2] < at_iso), None)
        next_r = next((r for r in rows_list if r[2] >= at_iso), None)
        return _oracle_pick([prev_r, next_r], at_dt)

    anchor_row: tuple | None = None
    anchor_rowid: int | None = None
    anchor_source: str | None = None
    center_dt: dt.datetime | None = None

    if rowid is not None:
        anchor_row = next((r for r in all_rows if r[0] == int(rowid)), None)
        if anchor_row is None or (dev is not None and anchor_row[6] != dev):
            return []
        anchor_rowid, anchor_source = anchor_row[0], anchor_row[6]
        center_dt = dt.datetime.fromisoformat(anchor_row[2])
    elif sentence_id:
        src_filter = dev if dev is not None else (conv.get("device") if conv else None)
        cands = [r for r in all_rows if r[1] == sentence_id and (src_filter is None or r[6] == src_filter)]
        if not cands:
            return []
        anchor_row = cands[0]
        anchor_rowid, anchor_source = anchor_row[0], anchor_row[6]
        center_dt = dt.datetime.fromisoformat(anchor_row[2])
    else:
        raw_at = at if at else (conv["start"] if conv else None)
        if not raw_at:
            return []
        center_iso, center_dt = _oracle_normalize_at(raw_at)
        lo_dt = center_dt - dt.timedelta(seconds=sec) if use_time else None
        hi_dt = center_dt + dt.timedelta(seconds=sec) if use_time else None

        if dev is not None:
            anchor_source = dev
        elif conv is not None and conv.get("device") is not None:
            anchor_source = conv["device"]
        elif conv is not None:
            first_owned = next(
                (r for r in all_rows if conv["start"] <= r[2] <= conv["end"] and resolve_conv_sql(r[6], r[2]) == conv["id"]),
                None,
            )
            if first_owned is None:
                return []
            anchor_source = first_owned[6]
        else:
            pool = [r for r in all_rows if lo_dt <= dt.datetime.fromisoformat(r[2]) <= hi_dt] if use_time else all_rows
            ref = pick_prev_next(pool, center_iso, center_dt)
            if ref is None:
                return []
            anchor_source = ref[6]
            if not use_time:
                anchor_row = ref
                anchor_rowid = ref[0]

        if not use_time and anchor_row is None:
            src_rows = [r for r in all_rows if r[6] == anchor_source]
            anchor_row = pick_prev_next(src_rows, center_iso, center_dt)
            if anchor_row is None:
                return []
            anchor_rowid = anchor_row[0]

    src_rows = [r for r in all_rows if r[6] == anchor_source]
    if use_time:
        assert center_dt is not None
        lo_dt, hi_dt = center_dt - dt.timedelta(seconds=sec), center_dt + dt.timedelta(seconds=sec)
        win_rows = [r for r in src_rows if lo_dt <= dt.datetime.fromisoformat(r[2]) <= hi_dt]
        if not win_rows:
            return []
        if anchor_rowid is None:
            picked = _oracle_pick(win_rows, center_dt)
            anchor_rowid = picked[0] if picked else None
    else:
        bn = max(0, min(int(before_n), 50))
        an = max(0, min(int(after_n), 50))
        idx = next(i for i, r in enumerate(src_rows) if r[0] == anchor_rowid)
        win_rows = src_rows[max(0, idx - bn) : idx + an + 1]

    out = []
    for r in win_rows:
        cid = resolve_conv_sql(r[6], r[2])
        med = None
        if media_view and cid:
            s_row = c.execute("SELECT body FROM summaries WHERE conversation = ?", (cid,)).fetchone()
            s_dict = json.loads(s_row[0]) if s_row and s_row[0] else None
            if s_dict:
                if summary.in_media({"start": r[2]}, s_dict.get("media_spans") or []):
                    med = "media"
                elif summary.in_media({"start": r[2]}, s_dict.get("broadcast_spans") or []):
                    med = "broadcast"
        out.append({
            "rowid": r[0], "id": r[1], "start": r[2], "end": r[3],
            "speaker": r[4], "text": r[5], "source": r[6],
            "conv_id": cid, "hit": r[0] == anchor_rowid, "media": med,
        })
    return out


def test_context_window_randomized_property_oracle_20_seeds(tmp_path):
    """Property-based differential test (20 fixed seeds) comparing db.context_window & db.context_windows to
    the completely independent naive oracle."""
    base = dt.datetime(2026, 10, 1, 23, 55, 0)
    devices = ["mic1", "mic2", None]
    speakers = ["我", "Alice", "Bob", "S1"]

    for seed in range(20):
        rng = random.Random(seed)
        db_path = tmp_path / f"cw_prop_{seed}.db"
        t = db.open_db(db_path)
        t.media_view = bool(seed % 2 == 0)
        n_convs = rng.randint(5, 12)
        convs_meta = []
        sent_rows = []
        with db.tx() as c:
            for ci in range(n_convs):
                if ci > 0 and rng.random() < 0.35:
                    prev_s = convs_meta[rng.randrange(len(convs_meta))][1]
                    c_start = prev_s + dt.timedelta(seconds=rng.choice([0, 15, 30, -15]))
                else:
                    c_start = base + dt.timedelta(seconds=rng.randint(0, 700))
                c_end = c_start + dt.timedelta(seconds=rng.randint(40, 240))
                dev = rng.choice(devices)
                cid = f"c{ci:02d}"
                convs_meta.append((cid, c_start, c_end, dev))
                db.insert_conversation(c, {
                    "id": cid, "start": c_start.isoformat(timespec="milliseconds"),
                    "end": c_end.isoformat(timespec="milliseconds"),
                    "participants": ["我", "Alice"], "sentences": 1, "speech_s": 10.0, "device": dev,
                })
            sid = 0
            for ci, (cid, c_start, c_end, dev) in enumerate(convs_meta):
                dur = max(1, int((c_end - c_start).total_seconds()))
                c_sent_starts = []
                for _ in range(rng.randint(4, 14)):
                    if c_sent_starts and rng.random() < 0.25:
                        st = rng.choice(c_sent_starts)
                    else:
                        st = c_start + dt.timedelta(seconds=rng.randint(0, dur))
                        c_sent_starts.append(st)
                    en = st + dt.timedelta(seconds=rng.randint(1, 5))
                    src = dev if dev is not None else rng.choice([None, "mic1"])
                    sent_rows.append({
                        "id": f"s{sid}",
                        "start": st.isoformat(timespec="milliseconds"),
                        "end": en.isoformat(timespec="milliseconds"),
                        "speaker": rng.choice(speakers),
                        "text": f"种子{seed}句{sid}",
                        "source": src,
                    })
                    sid += 1
                if rng.random() < 0.8 and c_sent_starts:
                    ss = sorted({x.isoformat(timespec="milliseconds") for x in c_sent_starts})
                    ms = [{"from": ss[0], "to": ss[min(1, len(ss) - 1)]}] if rng.random() < 0.6 else []
                    bs = [{"from": ss[-1], "to": ss[-1]}] if len(ss) > 2 and rng.random() < 0.6 else []
                    db.put_summary({"conversation": cid, "status": "done", "media_spans": ms, "broadcast_spans": bs}, c)
            for oi in range(4):
                st = base + dt.timedelta(seconds=rng.randint(-120, 1200))
                sent_rows.append({
                    "id": f"orph{oi}",
                    "start": st.isoformat(timespec="milliseconds"),
                    "end": (st + dt.timedelta(seconds=2)).isoformat(timespec="milliseconds"),
                    "speaker": "我", "text": f"孤儿{oi}", "source": rng.choice(devices),
                })
            rids = db.insert_sentences(c, sent_rows)

        c = db.conn()
        try:
            for _ in range(30):
                mode = rng.choice(["rowid", "sentence_id", "at", "conv_at", "conv_only"])
                kw: dict = {
                    "before_n": rng.choice([0, 1, 3, 5, 60]),
                    "after_n": rng.choice([0, 1, 3, 5, 60]),
                    "around_s": rng.choice([None, None, 0, 10, 45, 350]),
                }
                if mode == "rowid":
                    kw["rowid"] = rng.choice(rids)
                    kw["device"] = rng.choice([None, None, "", "mic1", "mic2"])
                elif mode == "sentence_id":
                    kw["sentence_id"] = rng.choice(sent_rows)["id"]
                    kw["device"] = rng.choice([None, None, "", "mic1"])
                    if rng.random() < 0.4:
                        kw["conv_id"] = rng.choice(convs_meta)[0]
                elif mode == "at":
                    pick_st = rng.choice(sent_rows)["start"]
                    if rng.random() < 0.5:
                        dt_p = dt.datetime.fromisoformat(pick_st) + dt.timedelta(seconds=rng.choice([-5, -3, 0, 2, 5]))
                        fmt = rng.choice(["iso", "space", "date"])
                        pick_st = dt_p.strftime("%Y-%m-%d") if fmt == "date" else dt_p.isoformat(sep=" " if fmt == "space" else "T", timespec="seconds")
                    kw["at"] = pick_st
                    kw["device"] = rng.choice([None, None, "", "mic1", "mic2"])
                elif mode == "conv_at":
                    cm = rng.choice(convs_meta)
                    kw["conv_id"] = cm[0]
                    kw["at"] = (cm[1] + dt.timedelta(seconds=rng.randint(0, 60))).isoformat(timespec="milliseconds")
                    kw["device"] = rng.choice([None, None, "mic1"])
                else:
                    kw["conv_id"] = rng.choice(convs_meta)[0]

                got = db.context_window(**kw)
                exp = _oracle_context_window(c, media_view=t.media_view, **kw)
                assert got == exp, f"seed={seed} mode={mode} kw={kw}\ngot={got}\nexp={exp}"

            # Also verify batched db.context_windows against naive oracle
            batch_rids = rng.sample(rids, k=min(8, len(rids)))
            bn, an = rng.choice([0, 2, 5]), rng.choice([0, 2, 5])
            got_batch = db.context_windows(batch_rids, before_n=bn, after_n=an)
            exp_batch = [_oracle_context_window(c, media_view=t.media_view, rowid=rid, before_n=bn, after_n=an) for rid in batch_rids]
            assert got_batch == exp_batch, f"seed={seed} context_windows mismatch"
        finally:
            old_c = db._local.c.pop(db_path, None)
            if old_c is not None:
                old_c.close()
