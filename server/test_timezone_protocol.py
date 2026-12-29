"""The same stored recording over legacy, UTC HTTP and WS connections."""
import datetime as dt
import time
from contextvars import ContextVar

import pytest
from fastapi.testclient import TestClient

from alldayrec import account_time, ask, audio, core, db, server, tenant, ws


@pytest.fixture
def client(tmp_path, monkeypatch, request):
    request.addfinalizer(time.tzset)
    with monkeypatch.context() as m:
        m.setenv("TZ", getattr(request, "param", "UTC"))
        time.tzset()
        m.setattr(account_time, "INSTANCE", account_time.instance())
        t = tenant.Tenant("test", "sample", tmp_path, tmp_path)
        m.setattr(core, "TENANTS", [t])
        m.setattr(tenant, "current", ContextVar("test_tenant"))
        tenant.enter(t)
        db.init()
        yield TestClient(server.app, headers={"Authorization": "Bearer sample"})
        db.close_thread()


def add(at, device="mic", seconds=90):
    end = (dt.datetime.fromisoformat(at) + dt.timedelta(seconds=seconds)).isoformat(timespec="milliseconds")
    row = dict(start=at, end=end, source=device, id="s" + device, text=at, speaker="S1")
    with db.tx() as c:
        db.insert_sentences(c, [row])
        db.insert_conversation(c, dict(id="c" + device, start=at, end=end, device=device,
                                      speech_s=90, participants=["S1"], sentences=1))
    return row


@pytest.mark.parametrize("stamp,zone,date,lo,hi", [
    ("2026-12-29T18:25:00", "Asia/Shanghai", "2026-12-30", "2026-12-29T16:00", "2026-12-30T16:00"),
    ("2026-12-30T04:00:00", "America/Los_Angeles", "2026-12-29", "2026-12-29T08:00", "2026-12-30T08:00"),
    ("2026-12-29T18:25:00", "Asia/Kathmandu", "2026-12-30", "2026-12-29T18:15", "2026-12-30T18:15"),
])
def test_local_day_and_socket(client, stamp, zone, date, lo, hi):
    at = stamp + ".000"
    row = add(at)
    p = dict(time="utc", tz=zone, tz_offset_min=0)
    for path in ("sentences", "conversations"):
        for bounds in ({"from": lo + ":00.000Z", "to": hi + ":00Z"}, {"date": date}):
            result, = client.get("/api/" + path, params={**p, **bounds}).json()
            assert result["start"] == at + "Z"
    assert client.get("/api/days", params=p).json() == [date]
    assert client.get("/api/calendar", params=p).json() == {
        date: dict(conversations=1, sentences=1, speech_min=1.5)}
    legacy, = client.get("/api/sentences", params={"date": at[:10]}).json()
    assert legacy["start"] == at
    for url, suffix in [("/ws?time=utc", "Z"), ("/ws", "")]:
        with client.websocket_connect(url) as w:
            for kind in ("draft", "final", "partial", "event"):
                msg = dict(type=kind, rows=[row], row=row, at=at, to=row["end"], shown_at=at)
                msg["from"] = at
                w.portal.call(ws.broadcast, msg)
                out = w.receive_json()
                assert out["row"]["start"] == out["rows"][0]["start"] == at + suffix
                assert out["from"] == out["shown_at"] == out["at"] == at + suffix
                assert out["to"] == row["end"] + suffix and out["row"]["text"] == at


@pytest.mark.parametrize("date,lo,hi,hours", [
    ("2026-03-08", "2026-03-08T05:00:00", "2026-03-09T04:00:00", 23),
    ("2026-11-01", "2026-11-01T04:00:00", "2026-11-02T05:00:00", 25),
])
def test_dst_and_midnight(client, date, lo, hi, hours):
    add(lo + ".000", "left", 26 * 3600)
    add(hi + ".000", "right")
    if hours == 25:
        add(date + "T05:30:00.000", "first")
        add(date + "T06:30:00.000", "second")
    p = dict(time="utc", date=date, tz="America/New_York")
    rows = client.get("/api/conversations", params=p).json()
    assert [r["device"] for r in rows] == (["left", "first", "second"] if hours == 25 else ["left"])
    assert client.get("/api/calendar", params=p).json()[date]["sentences"] == len(rows)
    assert rows[0]["end"] > hi


def test_invalid_range(client):
    for path in ("sentences", "conversations", "sounds/day", "recap"):
        for params in ({"from": "2026-01-01T00:00Z"}, {"to": "2026-01-01T00:00Z"},
                       {"from": "2026-01-01T03:00Z", "to": "2026-01-01T00:00Z"}):
            assert client.get("/api/" + path, params=params).status_code == 400


def test_roundtrip(client, monkeypatch):
    stamp = "2026-12-29T18:25:00.000"
    add(stamp, "a")
    add(stamp, "b")
    p = dict(time="utc", tz_offset_min=480, date="2026-12-30")
    rows = client.get("/api/sentences", params=p).json()
    assert len(rows) == 2
    a, = client.get("/api/search", params={**p, "sources": True, "limit": 1}).json()
    b, = client.get("/api/search", params={**p, "before": a["start"], "before_id": a["id"]}).json()
    assert [a["id"], b["id"]] == ["cb", "ca"]
    query = dict(time="utc", q="2026", sort="time", limit=1, after="2026-12-30T02:25:00+08:00")
    first, = client.get("/api/search", params=query).json()
    second, = client.get("/api/search", params={**query, "before": first["start"], "before_id": first["id"]}).json()
    assert [first["id"], second["id"]] == ["cb", "ca"]
    row = rows[0]
    window, = client.get("/api/transcript/window", params={**p, "at": row["start"], "device": row["source"]}).json()
    assert window["hit"] and window["start"] == stamp + "Z"
    url = "/api/sentences/" + row["id"]
    assert client.post(url + "/report", json=dict(note="sample", page="live", row=row)).is_success
    report, = client.get("/api/reports", params=p).json()
    assert report["row"]["start"] == stamp + "Z"
    assert client.put(url + "/star", json={"device": row["source"]}).is_success
    assert client.get("/api/stars", params=p).json()[0]["conv_start"] == stamp + "Z"

    def cut(a, b, *_):
        assert a == dt.datetime.fromisoformat(stamp) and b - a == dt.timedelta(seconds=2)
        return b"RIFF"
    monkeypatch.setattr(audio, "cut", cut)
    assert client.get("/api/audio", params=dict(start=row["start"], end="2026-12-30T02:25:02+08:00")).content == b"RIFF"
    db.put_kv("recap:2026-12-30", {"date": "2026-12-30", "headline": "old"})
    recap = client.get("/api/recap", params=p).json()
    assert not recap["headline"] and len(recap["index"]) == 2
    assert client.get("/api/recap?date=2026-12-30&tz=UTC").json()["headline"] == "old"


@pytest.mark.parametrize("client", ["Asia/Shanghai"], indirect=True)
def test_non_utc_reopen(client):
    stamp = "2026-12-30T02:25:00.000"
    add(stamp)
    db.put_kv("finalized_to:mic", stamp)
    db.close_thread()
    db.init()
    assert db.kv("finalized_to:mic") == stamp
    add("2026-12-30T02:27:00.000", "more")
    result = client.get("/api/sentences?date=2026-12-29&time=utc&tz=UTC").json()
    assert [x["start"] for x in result] == ["2026-12-29T18:25:00.000Z", "2026-12-29T18:27:00.000Z"]
    assert db.sentences(stamp, "2026-12-31")[0]["start"] == stamp


def test_ask_mcp(client, monkeypatch):
    add("2026-12-29T18:25:00.000")

    async def fake(q):
        return ask.t_day(q)
    monkeypatch.setattr(ask, "ask", fake)
    assert client.post("/api/ask?tz=Asia/Shanghai", json={"q": "2026-12-30"}).json()["conversations"][0]["start"] == "2026-12-30T02:25"
    res = client.post("/mcp?tz_offset_min=480", json=dict(jsonrpc="2.0", id=1, method="tools/call",
                      params=dict(name="day", arguments=dict(date="2026-12-30"))))
    assert "02:25" in res.json()["result"]["content"][0]["text"]


def test_viewer_override_is_temporary(client):
    add("2026-12-29T18:25:00.000")
    account_time.set_zone("America/Los_Angeles")
    date = "2026-12-30"
    assert client.get("/api/days?tz=Asia/Shanghai").json() == [date]
    assert client.get("/api/days").json() == ["2026-12-29"]
    assert client.get("/api/timezone?tz=Asia/Shanghai").json()["timezone"] == "America/Los_Angeles"
    assert client.get("/api/days?tz=Invalid&tz_offset_min=345").json() == [date]
    assert client.get("/api/days?tz_offset_min=9999").status_code == 400
    db.put_kv("recap:" + date, dict(timezone="Asia/Shanghai", date=date, headline="matching day"))
    bounds = {"from": "2026-12-29T16:00:00.000Z", "to": "2026-12-30T16:00:00.000Z"}
    p = dict(date=date, tz="Asia/Shanghai", time="utc", **bounds)
    assert client.get("/api/recap", params=p).json()["headline"] == "matching day"
    assert not client.get("/api/recap", params={**p, "to": "2026-12-30T15:59:00Z"}).json()["headline"]


def test_status_events_and_protocol_fields(client, monkeypatch):
    from alldayrec import routes_api
    at = "2026-12-29T18:25:00"
    fields = dict.fromkeys(("audio_start", "audio_end", "hold", "done_to", "received_to", "last_speech"), at)
    payload = dict(devices=[fields], arrival={"at": 123}, reference={"at": at}, text=at,
                   todo={"owner": "S1", "to": at, "id": at, "due_date": "2026-12-30"}, late_pending={"spans": [[at, at]]})
    monkeypatch.setattr(routes_api, "status", lambda: payload)
    out = client.get("/api/status", headers={"X-Time-Format": "utc"}).json()
    assert set(out["devices"][0].values()) == {at + "Z"}
    assert out["arrival"]["at"] == 123 and out["reference"]["at"] == at + "Z"
    assert out["text"] == at and out["todo"] == payload["todo"]
    assert out["late_pending"]["spans"] == [[at + "Z", at + "Z"]]
    assert client.get("/api/status").json() == payload
    from alldayrec.pipeline_state import PipelineState
    tenant.T().devices["mic"] = PipelineState(live={"start": at, "upto": at, "topics": [{"start": at}]})
    live, = client.get("/api/live?time=utc").json()
    assert live["upto"] == live["topics"][0]["start"] == at + "Z"
    ws.note(at)
    event, = client.get("/api/events?time=utc").json()
    assert event["at"].endswith("Z") and event["text"] == at


def test_sound_cursor_with_ties(client, monkeypatch):
    from alldayrec import sound_events, sound
    stamp = "2026-12-29T18:25:00.000"
    add(stamp, "a")
    add(stamp, "b")
    monkeypatch.setattr(sound_events, "model", lambda: "example")
    monkeypatch.setattr(sound, "model_id", lambda _: "example")
    monkeypatch.setattr(sound_events, "SCAN", 1)
    monkeypatch.setattr(sound_events, "tags", lambda c: {"events": [{"event": "music"}]} if c["id"] == "ca" else None)
    db.conn().execute("INSERT INTO sounds VALUES ('a', 'example', 0, 1000, 1000, 1000, 1, ?, NULL, ?, '[]', 0, 0)",
                      (b"\x00", b""))
    p = dict(time="utc", sound="music")
    first = client.get("/api/search", params=p)
    assert first.json() == [] and first.headers["X-Searched-To"] == stamp + "Z"
    second = client.get("/api/search", params={**p, "before": first.headers["X-Searched-To"],
                                               "before_id": first.headers["X-Searched-Id"]})
    assert [c["id"] for c in second.json()] == ["ca"]


def test_real_wav_after_reopen(client):
    from test_backlog import tone, wav
    start = "2026-12-29T18:25:00.000"
    audio.save("mic", db.ms(start), wav(tone(2, 3)), "audio/wav")
    db.close_thread()
    db.init()
    params = dict(device="mic", start="2026-12-29T18:25:00.200Z", end="2026-12-30T02:25:02.800+08:00")
    response = client.get("/api/audio", params=params)
    assert response.status_code == 200 and response.content.startswith(b"RIFF")
    assert response.content == client.get("/api/audio", params=dict(device="mic", start=start[:-3] + "200",
                                           end="2026-12-29T18:25:02.800")).content


def test_sound_day_boundaries(client, monkeypatch):
    from alldayrec import sound_events
    calls = []
    monkeypatch.setattr(sound_events, "devices", lambda lo, hi: calls.append((lo, hi)) or [])
    for date, hours in (("2026-03-08", 23), ("2026-11-01", 25)):
        assert client.get("/api/sounds/day", params=dict(date=date, tz="America/New_York")).json() == []
        lo, hi = calls.pop()
        assert hi - lo == hours * 3600_000
    p = {"from": "2026-12-29T18:15:00Z", "to": "2026-12-30T18:15:00Z"}
    client.get("/api/sounds/day", params=p)
    assert calls == [(db.ms(p["from"]), db.ms(p["to"]))]
