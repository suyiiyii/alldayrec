"""Synthetic clocks only. Do not mutate the process TZ, even between tests."""
import datetime as dt
from zoneinfo import ZoneInfo

import anyio
import pytest
from fastapi import HTTPException, Response

from alldayrec import recap_schedule
from alldayrec import model_client
from alldayrec import todo_analysis
from alldayrec import account_time, ask, db, late_merge, mcp_server, recap, routes_api, routes_upload, tenant, ws
from test_late_audio import A, D, E1, conv, iso, row, span, store  # noqa: F401

DAY = "2026-10-20"
TOMORROW = "2026-10-21"
AFTER = "2026-10-22"


@pytest.fixture(autouse=True)
def instance_utc(monkeypatch):
    monkeypatch.setattr(account_time, "INSTANCE", ZoneInfo("UTC"))
    monkeypatch.setattr(recap_schedule, "RECAP_AT", "07:00")


def seed(at=0, duration=120, text="展厅灯光"):
    with db.tx() as c:
        conv(c, A, at, at + duration)
        db.put_summary({"conversation": A, "status": "done", "title": text, "summary": text,
                        "todos": [{"text": "试灯", "owner": "我", "at": iso(at)}]}, c)


def put(name):
    return anyio.run(routes_api.timezone_put, {"timezone": name})


def test_initial_travel_isolation_and_bad_zone_keep_immutable_stamps(store):
    assert anyio.run(routes_api.timezone_get) == {"timezone": "UTC", "instance_timezone": "UTC", "source": "instance"}
    seed()
    a = tenant.T()
    assert put("Asia/Tokyo")["source"] == "account"
    for invalid in (None, 8, "", "GMT+99", "../bad", "localtime"):
        with pytest.raises(HTTPException) as e:
            put(invalid)
        assert e.value.status_code == 400 and account_time.clock().name == "Asia/Tokyo"
    assert put("Pacific/Kiritimati")["timezone"] == "Pacific/Kiritimati"
    assert db.conversation(A)["start"] == iso(0)
    assert db.sentences(DAY, TOMORROW)[0]["start"] == iso(0)
    b = db.open_db(store / "second.db")
    assert account_time.clock().name == "UTC"
    put("America/New_York")
    assert tenant.call(a, account_time.clock).name == "Pacific/Kiritimati"
    assert tenant.call(b, account_time.clock).name == "America/New_York"
    db.open_db(store / "live.db")
    assert account_time.clock().name == "Pacific/Kiritimati"


@pytest.mark.parametrize(("day", "lo", "hi", "hours"), [
    ("2026-03-08", "2026-03-08T05:00:00", "2026-03-09T04:00:00", 23),
    ("2026-11-01", "2026-11-01T04:00:00", "2026-11-02T05:00:00", 25),
])
def test_dst_boundaries_are_two_calendar_midnights(store, day, lo, hi, hours):
    put("America/New_York")
    clock = account_time.clock()
    assert clock.bounds(day) == (lo, hi)
    assert dt.datetime.fromisoformat(hi) - dt.datetime.fromisoformat(lo) == dt.timedelta(hours=hours)
    assert clock.boundary(lo) == lo  # a pagination cursor is never re-localized
    assert clock.day(lo) == day and clock.day(hi) != day


def test_legacy_offset_free_time_explains_ambiguity():
    clock = account_time.Clock(ZoneInfo("America/New_York"), ZoneInfo("UTC"))
    assert clock.annotate({"start": "2026-11-01T01:30:00"})["timezone_warning"] == "ambiguous_instance_time"
    assert clock.annotate({"start": "2026-03-08T02:30:00"})["timezone_warning"] == "nonexistent_instance_time"
    assert account_time.Clock(None, ZoneInfo("UTC")).info()["timezone_warning"] == "unknown_instance_zone"


def test_day_range_shared_by_recap_calendar_ask_mcp_and_web(store, monkeypatch):
    seed(20 * 60)
    put("Pacific/Kiritimati")  # 10:20 on the server -> 00:20 on the next account day
    item, = anyio.run(routes_api.conversations, TOMORROW)
    assert item["start"] == iso(1200) and item["start_local"] == TOMORROW + "T00:20:00.000+14:00"
    assert not anyio.run(routes_api.conversations, DAY)
    assert anyio.run(routes_api.days) == [TOMORROW]
    assert anyio.run(routes_api.calendar) == {TOMORROW: {"conversations": 1, "speech_min": 2, "sentences": 1}}
    assert anyio.run(routes_api.sentences, TOMORROW)[0]["start_local"] == item["start_local"]
    assert not anyio.run(routes_api.sentences, DAY)
    assert ask.t_calendar("2026-10")[TOMORROW]["conversations"] == 1
    assert ask.t_day(TOMORROW)["conversations"][0]["start"] == TOMORROW + "T00:20"
    assert not ask.t_day(DAY)["conversations"]
    assert ask.t_todos(TOMORROW, AFTER)[0]["date"] == TOMORROW + "T00:20"
    assert ask.t_search(after=TOMORROW, before=AFTER)[0]["id"] == A
    assert A in mcp_server.day(TOMORROW) and A not in mcp_server.day(DAY)
    assert A in mcp_server.search(after=TOMORROW, before=AFTER)
    assert "00:20:00" in mcp_server.transcript_at(TOMORROW, "00:20", "00:21")
    assert "00:20:00" in ask.t_window(A, "00:20")
    assert "00:20:00" in ask.t_grep("1200", after=TOMORROW, before=AFTER, exact=True)
    text, evidence = mcp_server.grep("1200", after=TOMORROW, before=AFTER, exact=True)
    assert "00:20:00" in text and evidence["evidence"][0]["at"] == iso(1200)[:19]
    assert anyio.run(lambda: routes_api.search(Response(), after=TOMORROW, before=AFTER))[0]["id"] == A
    assert not anyio.run(lambda: routes_api.search(Response(), before=TOMORROW))
    assert recap.day_index(TOMORROW)[0]["start_local"] == item["start_local"]
    assert not recap.day_index(DAY)
    db.put_device_log(D, [{"at": iso(1200), "src": "phone", "seq": 1, "data": {"kind": "mic_lost"}}])
    assert anyio.run(routes_upload.phone_spans, TOMORROW, AFTER)[0]["from_local"] == item["start_local"]
    seen = []

    async def fake(messages, **kw):
        seen.append(messages[-1]["content"])
        return {"headline": "", "highlights": []}, {}

    monkeypatch.setattr(model_client, "complete", fake)
    assert anyio.run(recap.make, DAY) is None
    assert anyio.run(recap.make, TOMORROW)["conversations"] == 1
    assert TOMORROW + " 00:20" in seen[0]


def test_websocket_adds_local_fields_without_mutating_original(store):
    put("Pacific/Kiritimati")
    seen = []

    class Client:
        async def send_json(self, payload):
            seen.append(payload)

    tenant.T().clients.add(Client())
    msg = {"type": "partial", "row": row(0)}
    anyio.run(ws.broadcast, msg)
    assert seen[0]["row"]["start_local"].startswith(TOMORROW)
    assert "start_local" not in msg["row"]


def test_cross_midnight_is_one_conversation_and_late_invalidates_local_days(store):
    seed(-60)
    put("Pacific/Kiritimati")
    item, = recap.day_index(DAY)
    assert item["start_local"].startswith(DAY) and item["end_local"].startswith(TOMORROW)
    assert not recap.day_index(TOMORROW)
    for day in (DAY, TOMORROW):
        db.put_kv("recap:" + day, {"date": day, "timezone": account_time.clock().name, "headline": "old"})
    late_merge.attach(span(1800, 1900), [row(1800, 1900)], {"S1": E1}, {})
    assert db.kv("recap:" + TOMORROW)["stale"] and not db.kv("recap:" + DAY).get("stale")


def test_recap_runs_once_after_local_seven_retries_only_changed_inputs(store, monkeypatch):
    put("Asia/Tokyo")
    seed()
    calls = []

    async def generate(day):
        calls.append(day)
        await anyio.sleep(0)
        return {"date": day, "headline": "灯光"}

    monkeypatch.setattr(recap, "make", generate)
    before = dt.datetime.fromisoformat(DAY + "T21:59:59+00:00")
    after = before + dt.timedelta(seconds=1)
    anyio.run(recap_schedule.recap_tick, before)
    assert not calls

    async def concurrent():
        async with anyio.create_task_group() as tg:
            tg.start_soon(recap_schedule.recap_tick, after)
            tg.start_soon(recap_schedule.write_recap, DAY)

    anyio.run(concurrent)
    anyio.run(recap_schedule.recap_tick, after)
    assert calls == [DAY]
    db.stale_recaps([iso(0)])
    anyio.run(recap_schedule.recap_tick, after)
    assert calls == [DAY, DAY]
    assert not db.kv("recap:" + DAY).get("stale")
    put("Pacific/Kiritimati")
    assert anyio.run(routes_api.recap_get, DAY) is None
    assert anyio.run(routes_api.recap_get) is None  # old zone's headline never mixed with a new directory


def test_disable_automatic_recap_does_not_disable_reminder_expiry(store, monkeypatch):
    put("Asia/Tokyo")
    seed()
    monkeypatch.setattr(recap_schedule, "RECAP_AT", "")
    expired = []
    monkeypatch.setattr(todo_analysis.todo_auto, "age_out", expired.append)
    monkeypatch.setattr(recap, "make", lambda day: pytest.fail("disabled"))
    now = dt.datetime.fromisoformat(DAY + "T22:00:00+00:00")
    for _ in range(2):
        anyio.run(recap_schedule.recap_tick, now)
        todo_analysis.age_out_tick(now)
    assert expired == [TOMORROW]


def test_inflight_changes_and_failed_first_write_cannot_overwrite_new_day(store, monkeypatch):
    seed()
    calls = []

    async def change(day):
        db.bump_kv("conversation_revision:" + A)
        return {"date": day, "headline": "old input"}

    async def fail(day):
        calls.append(day)
        raise ValueError("bad response")

    monkeypatch.setattr(recap, "make", change)
    assert not anyio.run(recap_schedule.write_recap, DAY)
    assert not db.kv("recap:" + DAY)
    monkeypatch.setattr(recap, "make", fail)
    now = dt.datetime.fromisoformat(TOMORROW + "T07:00:00+00:00")
    for hour in range(5):
        anyio.run(recap_schedule.recap_tick, now + dt.timedelta(hours=hour))
    assert calls == [DAY] * 3
    db.bump_kv("conversation_revision:" + A)
    anyio.run(recap_schedule.recap_tick, now + dt.timedelta(hours=6))
    assert calls == [DAY] * 4


def test_initially_empty_day_accepts_late_input_after_schedule_moved_on(store, monkeypatch):
    put("Asia/Tokyo")
    calls = []

    async def fake(messages, **options):
        calls.append(messages)
        return {"headline": "灯光"}, {}

    monkeypatch.setattr(model_client, "complete", fake)
    now = dt.datetime.fromisoformat(DAY + "T22:00:00+00:00")
    anyio.run(recap_schedule.recap_tick, now)
    assert not calls and not anyio.run(routes_api.recap_get)
    seed()
    db.stale_recaps([iso(0)])
    anyio.run(recap_schedule.recap_tick, now + dt.timedelta(days=2))
    assert len(calls) == 1 and anyio.run(routes_api.recap_get, DAY)["headline"] == "灯光"
    assert not db.kv("recap_empty:" + DAY)


def test_timezone_change_during_provider_call_drops_response(store, monkeypatch):
    seed()
    put("Asia/Tokyo")

    async def changed(day):
        account_time.set_zone("Pacific/Kiritimati")
        return {"date": day, "headline": "wrong day"}

    monkeypatch.setattr(recap, "make", changed)
    assert not anyio.run(recap_schedule.write_recap, DAY)
    assert not db.kv("recap:" + DAY)


def test_late_audio_during_travel_invalidates_only_the_matching_cached_day(store):
    put("Pacific/Kiritimati")
    for day in (DAY, TOMORROW):
        db.put_kv("recap:" + day, {"date": day, "timezone": account_time.clock().name, "headline": day})
    put("Asia/Tokyo")
    db.stale_recaps([iso(0)])
    assert not db.kv("recap:" + DAY).get("stale")
    assert db.kv("recap:" + TOMORROW)["stale"]
    assert not anyio.run(routes_api.recap_get)


def test_pending_only_survives_restart_without_enumerating_history(store, monkeypatch):
    seed()
    db.put_summary({"conversation": A, "status": "pending"})
    calls = []

    async def generate(day):
        calls.append(day)
        return {"date": day, "headline": "灯光"}

    monkeypatch.setattr(recap, "make", generate)
    now = dt.datetime.fromisoformat(TOMORROW + "T07:00:00+00:00")
    anyio.run(recap_schedule.recap_tick, now)
    assert db.kv("recap_pending:" + DAY) and not calls
    db.open_db(store / "live.db")
    db.put_summary({"conversation": A, "status": "done", "title": "灯光"})
    later = now + dt.timedelta(hours=22)
    anyio.run(recap_schedule.recap_tick, later)
    anyio.run(recap_schedule.recap_tick, later)
    assert calls == [DAY]
    assert not db.kv("recap_pending:" + DAY)


def test_partial_recap_uses_clean_inputs_until_last_failure_recovers(store, monkeypatch):
    seed()
    with db.tx() as c:
        conv(c, "c-later", 300, 400)
        db.put_summary({"conversation": "c-later", "status": "done", "title": "坏摘要", "error": "failed"}, c)
    calls = []

    async def complete(msgs, **kw):
        calls.append(msgs[-1]["content"])
        return {"headline": "灯光"}, {}

    monkeypatch.setattr(model_client, "complete", complete)
    now = dt.datetime.fromisoformat(TOMORROW + "T07:00:00+00:00")
    anyio.run(recap_schedule.recap_tick, now)
    assert len(calls) == 1 and "展厅灯光" in calls[0] and "坏摘要" not in calls[0]
    assert db.kv("recap:" + DAY)["partial"]
    db.put_summary({"conversation": "c-later", "status": "pending"})
    anyio.run(recap_schedule.recap_tick, now + dt.timedelta(hours=20))
    assert len(calls) == 1
    db.put_summary({"conversation": "c-later", "status": "done", "title": "有效新摘要"})
    anyio.run(recap_schedule.recap_tick, now + dt.timedelta(hours=21))
    assert len(calls) == 2 and "有效新摘要" in calls[1]
    assert not db.kv("recap:" + DAY).get("partial") and not db.kv("recap_pending:" + DAY)


def test_pending_days_expire_without_retrospective_calls(store, monkeypatch):
    seed()
    db.put_summary({"conversation": A, "status": "failed"})
    now = dt.datetime.fromisoformat(TOMORROW + "T07:00:00+00:00")
    anyio.run(recap_schedule.recap_tick, now)
    assert db.kv("recap_pending:" + DAY)
    db.put_summary({"conversation": A, "status": "done", "title": "very old"})
    monkeypatch.setattr(recap, "make", lambda day: pytest.fail("outside bounded recovery"))
    anyio.run(recap_schedule.refresh_stale_recaps, now + dt.timedelta(days=recap_schedule.RECAP_PENDING_DAYS))
    assert not db.kv("recap_pending:" + DAY)


def test_local_citations_map_to_unique_original_and_reject_ties(store):
    put("Pacific/Kiritimati")
    seed(600)
    token = f"{A} 00:10:00"
    assert token in ask.t_grep("600")
    assert "[00:10:00]" in ask.t_conversation(A)["transcript"]
    assert "[00:10:00]" in mcp_server.transcript(A)
    source, = ask.sources(f"[{token}]")
    assert source["at"] == iso(600) and source["ref"] == token
    with db.tx() as c:
        db.insert_sentences(c, [row(600.4)])
    ambiguous, = ask.sources(f"[{token}]")
    assert "at" not in ambiguous and "ref" not in ambiguous


def test_local_day_relative_date_keeps_original_citation_in_live_and_summary(store, monkeypatch):
    from alldayrec import live, summary
    put("Pacific/Kiritimati")
    rows = [row(-60, -1, "我", "先看看"), row(0, 50, "我", "明天我交稿")]
    c = dict(id=A, start=iso(-60), end=iso(50), speech_s=105, device=D)
    captured = []

    async def fake(messages, **kwargs):
        prompt = "\n".join(m["content"] for m in messages)
        captured.append(prompt)
        assert "[10:00:00] 我: 明天我交稿" in prompt
        assert "当地 2026-10-21T00:00:00+14:00" in prompt
        return {"title": "交稿", "todos": [{"owner": "我", "text": "交稿", "at": "10:00:00", "quote": "明天我交稿",
                                             "due": "明天", "due_date": TOMORROW}]}, {}

    monkeypatch.setattr(model_client, "complete", fake)
    monkeypatch.setattr(live, "complete", fake)
    assert "2026-10-21 周三 本周（今天）" in summary.instructions([], iso(0))
    normal = anyio.run(summary.summarize, c, rows)
    state = live.new(c["start"], D, [])
    final = summary.result(c, rows, *anyio.run(live.final, state, rows, [], c["start"]))
    for result in (normal, final):
        todo, = result["todos"]
        assert todo["due_date"] == AFTER and todo["at"] == iso(0)
    assert len(captured) == 2


def test_day_deduplicates_midnight_peers_without_losing_raw_access(store):
    from test_simultaneous import add_capture
    put("Pacific/Kiritimati")
    left, right = "2026-02-03", "2026-02-04"
    second = add_capture("20260203100001", -599)
    assert [ask.t_day(d)["count"] for d in (left, right)] == [0, 1]
    db.put_kv("recap_empty:" + left, {"timezone": "Pacific/Kiritimati"})
    db.put_kv("recap:" + right, {"timezone": "Pacific/Kiritimati", "conversations": 1})
    first = add_capture("20260203095959", -601)
    source = db.conversation(first)
    db.stale_recaps({source["start"], source["end"]})
    assert db.kv("recap_empty:" + left)["stale"] and db.kv("recap:" + right)["stale"]
    assert [ask.t_day(d)["count"] for d in (left, right)] == [1, 0]
    assert [len(recap.day_index(d)) for d in (left, right)] == [1, 0]
    assert [len(recap.inputs(d)[0]) for d in (left, right)] == [1, 0]
    assert recap.day_index(left)[0]["other_recordings"][0]["id"] == second
    assert all(ask.t_conversation(cid)["transcript"] for cid in [first, second])
    assert [ask.t_calendar("2026-02")[d]["conversations"] for d in (left, right)] == [1, 1]
    db.put_summary({"conversation": first, "status": "failed"})
    assert recap.inputs(left)[0][0]["id"] == second
    assert not recap.inputs(right)[0]


def test_first_offline_upload_normally_committed_invalidates_prior_empty_day(tmp_path, monkeypatch):
    import numpy as np
    from alldayrec import core, device_pipeline
    from test_backlog import DEVICE, SR, hear, rig, save, tone, wav
    rig(tmp_path, monkeypatch, hear)
    start = dt.datetime.now().replace(hour=12, minute=0, second=0, microsecond=0) - dt.timedelta(days=3)
    day = start.date().isoformat()
    db.put_kv("recap_empty:" + day, {"timezone": "UTC", "input_version": "empty"})
    assert not db.kv("read_to:" + DEVICE) and not db.kv("finalized_to:" + DEVICE)
    save(start, wav(np.concatenate([tone(0, 12), np.zeros(2 * SR, np.int16)])))
    db.put_kv(f"end_at:{DEVICE}", core.iso(start + dt.timedelta(seconds=14)))

    async def close():
        with anyio.fail_after(8):
            async with anyio.create_task_group() as tg:
                tg.start_soon(device_pipeline.pipeline, DEVICE)
                while not db.conversations():
                    await anyio.sleep(0.05)
                tg.cancel_scope.cancel()

    anyio.run(close)
    assert db.kv("recap_empty:" + day)["stale"]
    assert not db.conn().execute("SELECT 1 FROM late_spans").fetchone()
