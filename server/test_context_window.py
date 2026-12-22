"""Tests for shared db.context_window primitive and GET /api/transcript/window endpoint.

Covers all required boundary conditions (cross-conversation, cross-day, same-start rowid tie-break,
empty/NULL device imported recordings, around_s vs before_n/after_n precedence, media_view across
multiple conversations, clamping, HTTP validation) plus a 20-seed randomized property test against
a pure naive reference oracle.
"""
from __future__ import annotations

import datetime as dt
import json
import random
import sqlite3
from pathlib import Path

import anyio
import pytest
from fastapi import HTTPException

from alldayrec import core, db, routes_api, server, summary, tenant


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

    # Verify stable id + rowid match search_sentences()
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

    # Timestamp anchor picks earliest rowid among exact start ties and orders all ties by rowid
    win_at = db.context_window(at=ts, device="phone", before_n=2, after_n=2)
    assert [r["rowid"] for r in win_at] == [rids[0], rids[1], rids[2]]
    assert [r["hit"] for r in win_at] == [True, False, False]


def test_window_empty_and_null_device_imported_recordings(tmp_path):
    """Imported recordings with source IS NULL or source='' stay isolated from named devices and each other."""
    db.open_db(tmp_path / "empty_dev.db")
    _seed_conv("c_null", "2026-10-01T10:00:00.000", "2026-10-01T10:05:00.000", None)
    _seed_conv("c_phone", "2026-10-01T10:00:00.000", "2026-10-01T10:05:00.000", "phone")
    with db.tx() as c:
        rids = db.insert_sentences(c, [
            {"id": "n0", "start": "2026-10-01T10:00:00.000", "end": "2026-10-01T10:00:02.000", "speaker": "我", "text": "导入空值0", "source": None},
            {"id": "n1", "start": "2026-10-01T10:00:10.000", "end": "2026-10-01T10:00:12.000", "speaker": "我", "text": "导入空值1", "source": None},
            {"id": "n2", "start": "2026-10-01T10:00:20.000", "end": "2026-10-01T10:00:22.000", "speaker": "我", "text": "导入空值2", "source": None},
            {"id": "p0", "start": "2026-10-01T10:00:05.000", "end": "2026-10-01T10:00:07.000", "speaker": "我", "text": "手机录音0", "source": "phone"},
            {"id": "p1", "start": "2026-10-01T10:00:15.000", "end": "2026-10-01T10:00:17.000", "speaker": "我", "text": "手机录音1", "source": "phone"},
            {"id": "e0", "start": "2026-10-01T11:00:00.000", "end": "2026-10-01T11:00:02.000", "speaker": "我", "text": "空串设备0", "source": ""},
            {"id": "e1", "start": "2026-10-01T11:00:10.000", "end": "2026-10-01T11:00:12.000", "speaker": "我", "text": "空串设备1", "source": ""},
        ])

    # By rowid on NULL source
    w_null = db.context_window(rowid=rids[1], before_n=5, after_n=5)
    assert [r["id"] for r in w_null] == ["n0", "n1", "n2"] and all(r["source"] is None for r in w_null)
    assert all(r["conv_id"] == "c_null" for r in w_null)

    # By conv_id (device=None) + at
    w_conv = db.context_window(conv_id="c_null", at="2026-10-01T10:00:10.000", before_n=5, after_n=5)
    assert [r["id"] for r in w_conv] == ["n0", "n1", "n2"] and all(r["source"] is None for r in w_conv)

    # Explicit device="" near 10:00:10 resolves NULL source, never mixes "phone"
    w_empty_at_null = db.context_window(at="2026-10-01T10:00:10.000", device="", before_n=5, after_n=5)
    assert [r["id"] for r in w_empty_at_null] == ["n0", "n1", "n2"]

    # Explicit device="" near 11:00:00 resolves "" source, never mixes NULL or "phone"
    w_empty_at_str = db.context_window(at="2026-10-01T11:00:00.000", device="", before_n=5, after_n=5)
    assert [r["id"] for r in w_empty_at_str] == ["e0", "e1"] and all(r["source"] == "" for r in w_empty_at_str)

    # Named device never mixes NULL or ""
    w_phone = db.context_window(at="2026-10-01T10:00:05.000", device="phone", before_n=5, after_n=5)
    assert [r["id"] for r in w_phone] == ["p0", "p1"] and all(r["source"] == "phone" for r in w_phone)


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
            for i in range(140)  # 0s .. 695s
        ])

    # Center at r70 (t=350s). Small before_n/after_n=1, but around_s=15 -> must return ±15s (7 rows: r67..r73)
    w1 = db.context_window(rowid=rids[70], before_n=1, after_n=1, around_s=15)
    assert [r["id"] for r in w1] == [f"r{i}" for i in range(67, 74)]
    assert [r["hit"] for r in w1] == [i == 70 for i in range(67, 74)]

    # Large before_n/after_n=20, but around_s=5 -> must return ±5s (3 rows: r69..r71)
    w2 = db.context_window(rowid=rids[70], before_n=20, after_n=20, around_s=5)
    assert [r["id"] for r in w2] == ["r69", "r70", "r71"]

    # Clamping: before_n/after_n capped at 50 each (101 total)
    w_cap_n = db.context_window(rowid=rids[70], before_n=200, after_n=200)
    assert len(w_cap_n) == 101 and w_cap_n[0]["id"] == "r20" and w_cap_n[-1]["id"] == "r120"

    # Clamping: around_s capped at 300s (r70=350s -> [50s, 650s] -> r10..r130 = 121 rows)
    w_cap_s = db.context_window(rowid=rids[70], around_s=999)
    assert w_cap_s[0]["id"] == "r10" and w_cap_s[-1]["id"] == "r130" and len(w_cap_s) == 121

    # around_s=0 returns only exact-timestamp sentence(s)
    w_zero = db.context_window(rowid=rids[70], around_s=0)
    assert [r["id"] for r in w_zero] == ["r70"] and w_zero[0]["hit"] is True

    # before_n=0, after_n=0 returns only anchor
    w_zero_n = db.context_window(rowid=rids[70], before_n=0, after_n=0)
    assert [r["id"] for r in w_zero_n] == ["r70"] and w_zero_n[0]["hit"] is True


def test_window_media_view_across_conversations(tmp_path):
    """Under media_view, rows spanning multiple conversations are tagged using each row's own conversation summary."""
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
        ("s0", "c1", "media"),
        ("s1", "c1", None),
        ("s2", None, None),
        ("s3", "c2", "broadcast"),
        ("s4", "c2", None),
    ]
    rendered = summary.transcript(win)
    assert "S1（外放）: 视频外放" in rendered and "S1（广播）: 站台广播" in rendered and "我: 现场话1" in rendered

    t.media_view = False
    win_off = db.context_window(rowid=rids[2], before_n=2, after_n=2)
    assert all(r["media"] is None for r in win_off)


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

    # Validation errors -> 400
    for kwargs in (
        {},
        {"rowid": rids[1], "before_n": -1},
        {"rowid": rids[1], "after_n": -1},
        {"rowid": rids[1], "around_s": -5},
        {"rowid": rids[1], "around_s": float("nan")},
        {"rowid": rids[1], "around_s": float("inf")},
        {"at": "not-a-timestamp"},
    ):
        with pytest.raises(HTTPException) as exc:
            anyio.run(lambda kw=kwargs: routes_api.transcript_window(**kw))
        assert exc.value.status_code == 400, kwargs

    # Direct ASGI request with auth token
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

    status2, data2 = anyio.run(get, "conv_id=c1&at=2026-10-01T10:00:10.000&around_s=10")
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
    """Pure naive reference implementation loading sentences in Python (no fast index tricks)."""
    all_rows = c.execute(
        "SELECT rowid, id, start, end, speaker, text, source FROM sentences ORDER BY start ASC, rowid ASC"
    ).fetchall()
    all_rows = [tuple(r) for r in all_rows]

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

    use_time = around_s is not None
    sec = max(0.0, min(float(around_s), 300.0)) if use_time else 0.0

    def parse_dt(s: str) -> dt.datetime:
        d = dt.datetime.fromisoformat(s)
        return d.replace(tzinfo=None) if d.tzinfo else d

    def pick_from_list(rows_list: list[tuple], at_str: str) -> tuple | None:
        if not rows_list:
            return None
        at_dt = parse_dt(at_str)
        prev_r = next((r for r in reversed(rows_list) if r[2] < at_str), None)
        next_r = next((r for r in rows_list if r[2] >= at_str), None)
        return db._pick_anchor_row(prev_r, next_r, at_str, at_dt)

    anchor_row: tuple | None = None
    anchor_rowid: int | None = None
    anchor_source: str | None = None
    center_iso: str | None = None

    if rowid is not None:
        anchor_row = next((r for r in all_rows if r[0] == int(rowid)), None)
        if anchor_row is None:
            return []
        if device is not None:
            if device == "":
                if anchor_row[6] not in (None, ""):
                    return []
            elif anchor_row[6] != device:
                return []
        anchor_rowid, center_iso, anchor_source = anchor_row[0], anchor_row[2], anchor_row[6]
    elif sentence_id:
        cands = [r for r in all_rows if r[1] == sentence_id]
        if device is not None:
            cands = [r for r in cands if (r[6] in (None, "") if device == "" else r[6] == device)]
        elif conv is not None and conv.get("device") is not None:
            cands = [r for r in cands if r[6] == conv["device"]]
        if not cands:
            return []
        if conv is not None:
            in_c = [r for r in cands if conv["start"] <= r[2] <= conv["end"]]
            if in_c:
                cands = in_c
        if at:
            at_dt = parse_dt(at)
            exact = [r for r in cands if r[2] == at or (len(at) == 19 and r[2][:19] == at)]
            anchor_row = exact[0] if exact else min(
                cands, key=lambda r: (abs((parse_dt(r[2]) - at_dt).total_seconds()), r[2], r[0])
            )
        else:
            anchor_row = cands[0]
        anchor_rowid, center_iso, anchor_source = anchor_row[0], anchor_row[2], anchor_row[6]
    else:
        center_iso = at if at else (conv["start"] if conv else None)
        if not center_iso:
            return []
        center_dt = parse_dt(center_iso)
        lo_dt = center_dt - dt.timedelta(seconds=sec) if use_time else None
        hi_dt = center_dt + dt.timedelta(seconds=sec) if use_time else None

        def in_time(rows_list: list[tuple]) -> list[tuple]:
            return [r for r in rows_list if lo_dt <= parse_dt(r[2]) <= hi_dt] if use_time else rows_list

        if device is not None and device != "":
            anchor_source = device
        elif device == "":
            c_e = pick_from_list(in_time([r for r in all_rows if r[6] == ""]), center_iso)
            c_n = pick_from_list(in_time([r for r in all_rows if r[6] is None]), center_iso)
            if c_e is None and c_n is None:
                return []
            if c_e is not None and c_n is not None:
                d_e = abs((parse_dt(c_e[2]) - center_dt).total_seconds())
                d_n = abs((parse_dt(c_n[2]) - center_dt).total_seconds())
                chosen = c_e if d_e <= d_n else c_n
            else:
                chosen = c_e or c_n
            anchor_source = chosen[6]
        elif conv is not None and conv.get("device") is not None:
            anchor_source = conv["device"]
        elif conv is not None:
            owned = [r for r in all_rows if conv["start"] <= r[2] <= conv["end"] and resolve_conv_sql(r[6], r[2]) == conv["id"]]
            ref = pick_from_list(owned, center_iso)
            if ref is None:
                return []
            anchor_source = ref[6]
        else:
            ref = pick_from_list(in_time(all_rows), center_iso)
            if ref is None:
                return []
            anchor_source = ref[6]

        if not use_time:
            src_rows = [r for r in all_rows if r[6] == anchor_source]
            anchor_row = pick_from_list(src_rows, center_iso)
            if anchor_row is None:
                return []
            anchor_rowid = anchor_row[0]

    src_rows = [r for r in all_rows if r[6] == anchor_source]
    if use_time:
        center_dt = parse_dt(center_iso)
        lo_dt = center_dt - dt.timedelta(seconds=sec)
        hi_dt = center_dt + dt.timedelta(seconds=sec)
        win_rows = [r for r in src_rows if lo_dt <= parse_dt(r[2]) <= hi_dt]
        if not win_rows:
            return []
        if anchor_rowid is None:
            anchor_rowid = db._pick_anchor_in_window(win_rows, center_iso, center_dt)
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
    """Property-based differential test (20 fixed seeds) comparing db.context_window to pure naive reference oracle."""
    base = dt.datetime(2026, 10, 1, 23, 55, 0)
    devices = ["mic1", "mic2", "", None]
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
                dev = rng.choice(["mic1", "mic2", None])
                cid = f"c{ci:02d}"
                convs_meta.append((cid, c_start, c_end, dev))
                db.insert_conversation(c, {
                    "id": cid, "start": c_start.isoformat(timespec="milliseconds"),
                    "end": c_end.isoformat(timespec="milliseconds"),
                    "participants": ["我", "Alice"], "sentences": 1, "speech_s": 10.0, "device": dev,
                })
            # Generate sentences including same-start ties, cross-midnight, orphans, and NULL/"" devices
            sid = 0
            for ci, (cid, c_start, c_end, dev) in enumerate(convs_meta):
                dur = max(1, int((c_end - c_start).total_seconds()))
                c_sent_starts = []
                for _ in range(rng.randint(4, 14)):
                    # Deliberately create same-start ties ~25% of the time
                    if c_sent_starts and rng.random() < 0.25:
                        st = rng.choice(c_sent_starts)
                    else:
                        st = c_start + dt.timedelta(seconds=rng.randint(0, dur))
                        c_sent_starts.append(st)
                    en = st + dt.timedelta(seconds=rng.randint(1, 5))
                    src = dev if dev is not None else rng.choice([None, "", "mic1"])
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
                    c_sent_starts_sorted = sorted({x.isoformat(timespec="milliseconds") for x in c_sent_starts})
                    m_span = [{"from": c_sent_starts_sorted[0], "to": c_sent_starts_sorted[min(1, len(c_sent_starts_sorted) - 1)]}] if rng.random() < 0.6 else []
                    b_span = [{"from": c_sent_starts_sorted[-1], "to": c_sent_starts_sorted[-1]}] if len(c_sent_starts_sorted) > 2 and rng.random() < 0.6 else []
                    db.put_summary({"conversation": cid, "status": "done", "media_spans": m_span, "broadcast_spans": b_span}, c)
            # Add orphan rows across devices (including NULL and "")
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
                    if rng.random() < 0.35:
                        # Offset by a few seconds or truncate to second precision
                        dt_p = dt.datetime.fromisoformat(pick_st) + dt.timedelta(seconds=rng.choice([-3, 0, 2]))
                        pick_st = dt_p.isoformat(timespec="seconds")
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
        finally:
            old_c = db._local.c.pop(db_path, None)
            if old_c is not None:
                old_c.close()
