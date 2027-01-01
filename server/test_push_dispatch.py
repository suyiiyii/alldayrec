"""Tests for pluggable silent live-summary push dispatch and summary finalization hooks."""
import datetime as dt
import time

import anyio
import pytest
from starlette.testclient import TestClient

from alldayrec import model_client
from alldayrec import people_analysis
from alldayrec import todo_analysis
from alldayrec import audio
from alldayrec import core
from alldayrec import db
from alldayrec import push_dispatch
from alldayrec import server
from alldayrec import summaries
from alldayrec.tenant import T


@pytest.fixture(autouse=True)
def _reset_dispatcher():
    push_dispatch.register_push_dispatcher(None)
    yield
    push_dispatch.register_push_dispatcher(None)


def test_default_dispatcher_is_noop_and_register_switches():
    assert isinstance(push_dispatch.get_push_dispatcher(), push_dispatch.NoopPushDispatcher)

    events = []

    class CaptureDispatcher:
        async def dispatch_live_summary(self, event: push_dispatch.LiveSummaryEvent) -> None:
            events.append(event)

    custom = CaptureDispatcher()
    assert isinstance(custom, push_dispatch.PushDispatcher)
    push_dispatch.register_push_dispatcher(custom)
    assert push_dispatch.get_push_dispatcher() is custom

    payload = push_dispatch.build_dismiss_payload("c20261230010000", now=1767034800)
    assert payload.to_dict() == {
        "schema_version": 1,
        "event": "dismiss",
        "conversation_id": "c20261230010000",
        "title": "",
        "summary": "",
        "speakers": [],
        "speaker_count": 0,
        "updated_at": 1767034800,
        "stale_after": 1767034800,
        "deep_link": "alldayrec://conversation/c20261230010000",
    }
    event = push_dispatch.LiveSummaryEvent(tenant_id="main", device="phone", payload=payload)
    anyio.run(push_dispatch.emit_live_summary, event)
    assert events == [event]

    push_dispatch.register_push_dispatcher(None)
    assert isinstance(push_dispatch.get_push_dispatcher(), push_dispatch.NoopPushDispatcher)


def test_payload_contract_truncation_and_strict_silent_gates():
    now_dt = dt.datetime.now()
    now_ts = now_dt.timestamp()
    end_iso = (now_dt - dt.timedelta(minutes=2)).isoformat(timespec="milliseconds")
    conv = {
        "id": "c20261230020000",
        "start": (now_dt - dt.timedelta(minutes=10)).isoformat(timespec="milliseconds"),
        "end": end_iso,
        "participants": ["Alice", "Bob", "S?"],
        "speech_s": 180.0,
        "sentences": 12,
        "device": "phone",
    }
    res = {
        "conversation": conv["id"],
        "status": "done",
        "model": "test-model",
        "created_at": now_dt.isoformat(timespec="seconds"),
        "title": "A" * 80,
        "summary": "B" * 200,
        "people": [{"who": "Alice", "points": ["x"]}, {"who": "Charlie", "points": ["y"]}],
    }

    payload = push_dispatch.build_live_summary_payload(conv, res, now=now_ts, stale_after_s=1800)
    assert payload is not None
    data = payload.to_dict()
    assert data["schema_version"] == 1
    assert data["event"] == "active"
    assert data["conversation_id"] == "c20261230020000"
    assert len(data["title"]) == 60 and data["title"].endswith("…")
    assert len(data["summary"]) == 160 and data["summary"].endswith("…")
    assert data["speakers"] == ["Alice", "Charlie", "Bob"]
    assert data["speaker_count"] == 3
    assert data["updated_at"] == int(dt.datetime.fromisoformat(res["created_at"]).timestamp())
    assert data["stale_after"] == int(dt.datetime.fromisoformat(end_iso).timestamp()) + 1800
    assert data["deep_link"] == "alldayrec://conversation/c20261230020000"

    # Strict gates: skip on title-only without summary (P1-7), short-circuit, no speech, empty shell, failed, or stale.
    assert push_dispatch.build_live_summary_payload(
        conv, {**res, "title": "仅有标题", "summary": ""}, now=now_ts
    ) is None
    assert push_dispatch.build_live_summary_payload(
        conv, {**res, "title": "仅有标题", "summary": "   "}, now=now_ts
    ) is None
    assert push_dispatch.build_live_summary_payload(
        conv, {"conversation": conv["id"], "status": "done", "model": None, "title": "嗯好", "summary": ""}, now=now_ts
    ) is None
    assert push_dispatch.build_live_summary_payload(
        {**conv, "speech_s": 0.0}, res, now=now_ts
    ) is None
    assert push_dispatch.build_live_summary_payload(
        {**conv, "sentences": 0}, res, now=now_ts
    ) is None
    assert push_dispatch.build_live_summary_payload(
        conv, {**res, "title": "   ", "summary": "..."}, now=now_ts
    ) is None
    assert push_dispatch.build_live_summary_payload(
        conv, {**res, "status": "failed"}, now=now_ts
    ) is None
    stale_conv = {**conv, "end": (now_dt - dt.timedelta(minutes=31)).isoformat(timespec="milliseconds")}
    assert push_dispatch.build_live_summary_payload(stale_conv, res, now=now_ts, stale_after_s=1800) is None


def test_repeated_reads_do_not_renew_stale_after_and_expire_cleanly():
    created_dt = dt.datetime(2026, 12, 30, 10, 0, 0)
    created_ts = created_dt.timestamp()
    end_dt = created_dt - dt.timedelta(minutes=5)
    end_ts = end_dt.timestamp()
    conv = {
        "id": "c_no_renew",
        "start": (created_dt - dt.timedelta(minutes=10)).isoformat(timespec="milliseconds"),
        "end": end_dt.isoformat(timespec="milliseconds"),
        "participants": ["Alice"],
        "speech_s": 120.0,
        "sentences": 8,
        "device": "phone",
    }
    res = {
        "conversation": conv["id"],
        "status": "done",
        "model": "test-llm",
        "created_at": created_dt.isoformat(timespec="seconds"),
        "title": "定稿复核",
        "summary": "定稿后重复读取不得延长过期时间。",
    }

    first = push_dispatch.build_live_summary_payload(conv, res, now=created_ts + 1, stale_after_s=1800)
    late = push_dispatch.build_live_summary_payload(conv, res, now=end_ts + 1799, stale_after_s=1800)
    assert first is not None and late is not None
    assert first.updated_at == late.updated_at == int(created_ts)
    # P2-1: stale_after is anchored to conv["end"] + 1800 (matching routes_upload and pending display),
    # NOT created_at + 1800 even when the summary finished 5 minutes after conversation end.
    assert first.stale_after == late.stale_after == int(end_ts) + 1800

    # Once 1800s passes from conv["end"], repeated reads return None instead of drifting to created_at + 1800.
    assert push_dispatch.build_live_summary_payload(conv, res, now=end_ts + 1800, stale_after_s=1800) is None


def test_emit_for_summary_isolates_malformed_input_and_times_out_hanging_dispatcher():
    # Malformed fields (e.g. non-numeric speech_s) must never raise out of emit_for_summary.
    bad = anyio.run(
        push_dispatch.emit_for_summary,
        {"id": "c_bad", "speech_s": "not-a-number"},
        {"conversation": "c_bad", "status": "done", "title": "x", "summary": "y"},
    )
    assert bad is None

    # Hanging dispatcher times out cleanly without stalling summary persistence.
    class HangingDispatcher:
        async def dispatch_live_summary(self, event: push_dispatch.LiveSummaryEvent) -> None:
            await anyio.sleep(10)

    push_dispatch.register_push_dispatcher(HangingDispatcher())
    now_dt = dt.datetime.now()
    conv = {"id": "c_hang", "end": now_dt.isoformat(timespec="milliseconds"), "speech_s": 120.0, "sentences": 5}
    res = {
        "conversation": "c_hang",
        "status": "done",
        "model": "test-llm",
        "created_at": now_dt.isoformat(timespec="seconds"),
        "title": "超时保护",
        "summary": "挂起插件在超时后释放控制权。",
    }
    t0 = time.monotonic()
    emitted = anyio.run(lambda: push_dispatch.emit_for_summary(conv, res, timeout=0.05))
    elapsed = time.monotonic() - t0
    assert emitted is not None
    assert elapsed < 1.0

    # External cancellation must propagate rather than being swallowed.
    async def check_cancel():
        with anyio.CancelScope() as scope:
            scope.cancel()
            await push_dispatch.emit_live_summary(emitted, timeout=5.0)
        return scope.cancelled_caught

    assert anyio.run(check_cancel) is True


def test_summaries_hook_emits_on_valid_summary_skips_short_and_isolates_errors(tmp_path, monkeypatch):
    t = db.open_db(tmp_path / "live.db")
    now = dt.datetime.now()
    iso = lambda d: d.isoformat(timespec="milliseconds")

    def seed(cid: str, speech_s: float, text: str, start_min_ago: int, end_min_ago: int) -> dict:
        c = {
            "id": cid,
            "start": iso(now - dt.timedelta(minutes=start_min_ago)),
            "end": iso(now - dt.timedelta(minutes=end_min_ago)),
            "participants": ["我", "Alice"],
            "speech_s": speech_s,
            "sentences": 2 if text else 0,
            "device": "phone",
        }
        rows = (
            [
                {"id": f"{cid}-1", "start": iso(now - dt.timedelta(minutes=start_min_ago)),
                 "end": iso(now - dt.timedelta(minutes=start_min_ago) + dt.timedelta(seconds=30)),
                 "speaker": "我", "text": text, "source": "phone"},
                {"id": f"{cid}-2", "start": iso(now - dt.timedelta(minutes=end_min_ago) - dt.timedelta(seconds=30)),
                 "end": iso(now - dt.timedelta(minutes=end_min_ago)),
                 "speaker": "Alice", "text": "同意这个方案", "source": "phone"},
            ]
            if text
            else []
        )
        with db.tx() as conn:
            if rows:
                db.insert_sentences(conn, rows)
            db.insert_conversation(conn, c)
        return c

    c_valid = seed("c_valid", 120.0, "我们先定下今晚发布计划", 12, 9)
    c_short = seed("c_short", 10.0, "嗯", 8, 7)
    c_err = seed("c_err", 120.0, "即使推送报错摘要也必须落库", 5, 1)

    async def fake_complete(messages, **kwargs):
        return {
            "title": "今晚发布计划",
            "summary": "敲定双端静默灵动岛方案并安排测试。",
            "people": [{"who": "我", "points": [{"text": "确认发布节奏", "at": messages[-1]["content"][1:9]}]},
                       {"who": "Alice", "points": [{"text": "同意方案", "at": None}]}],
            "topics": [],
            "todos": [],
            "decisions": [],
            "ai_requests": [],
            "ai_spans": [],
            "media_spans": [],
            "detached_spans": [],
            "tags": [],
        }, {"model": "fake-llm", "usage": {}}

    monkeypatch.setattr(model_client, "complete", fake_complete)
    monkeypatch.setattr(people_analysis, "name_hints", lambda *a, **kw: _noop_async())
    monkeypatch.setattr(todo_analysis, "resolve_todos", lambda *a, **kw: _noop_async())
    monkeypatch.setattr(summaries.place, "place", lambda *a, **kw: _false_async())

    emitted: list[push_dispatch.LiveSummaryEvent] = []

    class RecordingDispatcher:
        async def dispatch_live_summary(self, event: push_dispatch.LiveSummaryEvent) -> None:
            emitted.append(event)

    push_dispatch.register_push_dispatcher(RecordingDispatcher())

    async def run_one(conv: dict) -> None:
        T().summaries[0].send_nowait(conv)
        async with anyio.create_task_group() as tg:
            tg.start_soon(summaries.summarize_loop, tg)
            for _ in range(100):
                s = db.summary(conv["id"])
                if s and s.get("status") == "done":
                    await anyio.sleep(0.02)
                    break
                await anyio.sleep(0.01)
            tg.cancel_scope.cancel()

    # 1. Valid finalized summary emits active LiveSummaryEvent.
    anyio.run(run_one, c_valid)
    assert len(emitted) == 1
    ev = emitted[0]
    assert ev.tenant_id == t.id
    assert ev.device == "phone"
    assert ev.payload.event == "active"
    assert ev.payload.conversation_id == "c_valid"
    assert ev.payload.title == "今晚发布计划"
    assert ev.payload.summary == "敲定双端静默灵动岛方案并安排测试。"
    assert ev.payload.speakers == ["我", "Alice"]
    assert ev.payload.speaker_count == 2
    assert ev.payload.deep_link == "alldayrec://conversation/c_valid"

    # 2. Short speech short-circuit (model=None, empty summary) does NOT emit.
    anyio.run(run_one, c_short)
    assert db.summary("c_short")["status"] == "done"
    assert len(emitted) == 1

    # 3. Dispatcher failure is logged and never interrupts summary persistence.
    class FailingDispatcher:
        async def dispatch_live_summary(self, event: push_dispatch.LiveSummaryEvent) -> None:
            raise RuntimeError("push provider down")

    push_dispatch.register_push_dispatcher(FailingDispatcher())
    anyio.run(run_one, c_err)
    saved = db.summary("c_err")
    assert saved is not None and saved["status"] == "done" and saved["title"] == "今晚发布计划"


def test_upload_talk_includes_live_summary_fields_when_analysis_is_valid(tmp_path, monkeypatch):
    t = db.open_db(tmp_path / "live.db")
    monkeypatch.setattr(core, "TENANTS", [t])
    monkeypatch.setattr(audio, "save_file", lambda *a: 2.0)
    c = TestClient(server.app)

    now = dt.datetime.now()
    iso = lambda d: d.isoformat(timespec="milliseconds")
    conn = db.conn()
    db.insert_conversation(
        conn,
        {
            "id": "c_summary",
            "start": iso(now - dt.timedelta(minutes=12)),
            "end": iso(now - dt.timedelta(minutes=2)),
            "participants": ["我", "Bob"],
            "speech_s": 240.0,
            "sentences": 15,
            "device": "phone",
        },
    )
    db.put_summary(
        {
            "conversation": "c_summary",
            "status": "done",
            "model": "test-llm",
            "title": "项目同步",
            "summary": "确认了双端推送字段对齐。",
            "people": [{"who": "我", "points": ["同步字段"]}, {"who": "Bob", "points": ["确认"]}],
            "todos": [],
        },
        conn,
    )
    conn.commit()

    resp = c.post(
        "/api/chunks",
        params={"device": "phone", "start": int(time.time() * 1000), "glance": "true"},
        content=b"x",
        headers={"content-type": "audio/ogg"},
    ).json()
    talk = resp["talk"]
    assert talk["state"] == "done"
    assert talk["summarized"] is True
    assert talk["summary_status"] == "done"
    assert talk["conversation_id"] == "c_summary"
    assert talk["title"] == "项目同步"
    assert talk["summary"] == "确认了双端推送字段对齐。"
    assert talk["speakers"] == ["我", "Bob"]
    assert talk["speaker_count"] == 2
    assert talk["deep_link"] == "alldayrec://conversation/c_summary"
    assert talk["stale_after"] > talk["updated_at"]


def test_ongoing_push_to_start_dispatch_gates_drafts_empty_and_emits_finalized():
    """P1-4: Ongoing finalized live analysis dispatches a going=True push-to-start event;
    draft-based analysis, empty topics, and zero-speech conversations stay strictly silent."""
    now_dt = dt.datetime.now()
    now_ts = now_dt.timestamp()
    conv = {
        "start": (now_dt - dt.timedelta(minutes=6)).isoformat(timespec="milliseconds"),
        "end": now_dt.isoformat(timespec="milliseconds"),
        "speech_s": 180.0,
        "people": 2,
        "device": "phone",
    }
    final_live = {
        "start": conv["start"],
        "upto": conv["end"],
        "wall": int(now_ts),
        "drafted": False,
        "participants": ["我", "Alice"],
        "topics": [
            {
                "id": 1,
                "title": "锁屏起卡方案",
                "points": ["确认补齐进行中推送通道"],
                "decisions": ["复用 PushDispatcher"],
                "todos": [],
            }
        ],
    }

    # Draft live state must NEVER emit ongoing push.
    assert push_dispatch.build_going_live_summary_payload(conv, {**final_live, "drafted": True}, device="phone", now=now_ts) is None
    # Empty topics or zero speech must NEVER emit ongoing push.
    assert push_dispatch.build_going_live_summary_payload(conv, {**final_live, "topics": []}, device="phone", now=now_ts) is None
    assert push_dispatch.build_going_live_summary_payload({**conv, "speech_s": 0.0}, final_live, device="phone", now=now_ts) is None

    events: list[push_dispatch.LiveSummaryEvent] = []

    class CaptureDispatcher:
        async def dispatch_live_summary(self, event: push_dispatch.LiveSummaryEvent) -> None:
            events.append(event)

    push_dispatch.register_push_dispatcher(CaptureDispatcher())
    emitted = anyio.run(
        lambda: push_dispatch.emit_for_ongoing(conv, final_live, device="phone", lang="zh", tenant_id="main", now=now_ts)
    )
    assert emitted is not None
    assert len(events) == 1
    data = emitted.payload.to_dict()
    assert data["event"] == "active"
    assert data["going"] is True
    assert data["deep_link"] == "alldayrec://live"
    assert data["display_title"] == "锁屏起卡方案"
    assert "确认补齐进行中推送通道" in data["display_body"]
    assert data["conversation_id"] == f"going:phone:{conv['start']}"
    assert data["stale_after"] == int(now_ts) + push_dispatch.TALK_GOING_STALE_S
    # P1-1b: Inner payload also carries tenant_id when built via event helper, while preserving dismiss compatibility.
    assert data["tenant_id"] == "main"
    assert emitted.payload.tenant_id == "main"
    final_ev = push_dispatch.build_live_summary_event(
        {**conv, "id": "c_tenant_inner"},
        {"status": "done", "title": "归属检查", "summary": "内层载荷附带 tenant_id。", "created_at": now_dt.isoformat(timespec="seconds")},
        tenant_id="tenant-alpha",
        now=now_ts,
    )
    assert final_ev is not None
    assert final_ev.payload.tenant_id == "tenant-alpha"
    assert final_ev.payload.to_dict()["tenant_id"] == "tenant-alpha"


def test_placeholder_summary_strings_are_skipped_consistently():
    now = 1_767_034_800.0
    iso = lambda ts: dt.datetime.fromtimestamp(ts).isoformat(timespec="milliseconds")
    conv = {
        "id": "c_placeholder",
        "speech_s": 40,
        "sentences": 3,
        "end": iso(now - 10),
    }
    for shell in ("无摘要", "暂无", "无内容", "无", "...", "…", "-", "--", "none", "N/A", "null"):
        payload = push_dispatch.build_live_summary_payload(
            conv,
            {"status": "done", "title": "周会", "summary": shell, "created_at": iso(now - 5)},
            now=now,
        )
        assert payload is None, f"expected placeholder {shell!r} to be skipped"


async def _noop_async():
    return None


async def _false_async():
    return False
