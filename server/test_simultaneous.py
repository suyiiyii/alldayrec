"""Same-room display associations must never suppress another device's own recording."""
import datetime as dt

from fastapi.testclient import TestClient

from alldayrec import model_client
from alldayrec import core, db, server, tenant
from alldayrec.simultaneous import _same

WORDS = ["Monday review in the studio", "Share the completed recording", "Send the notes by noon",
         "Review the second draft tomorrow"]


def add_capture(device, offset=0, words=WORDS):
    base = dt.datetime(2026, 2, 3, 10, 10, 0) + dt.timedelta(seconds=offset)
    stamp = lambda s: (base + dt.timedelta(seconds=s)).isoformat(timespec="milliseconds")
    rows = [dict(id="f" + stamp(i * 20), start=stamp(i * 20), end=stamp(i * 20 + 18),
                 source=device, speaker="S1", text=word) for i, word in enumerate(words)]
    cid = "c" + device
    with db.tx() as c:
        db.insert_sentences(c, rows)
        db.insert_conversation(c, dict(id=cid, device=device, start=stamp(0), end=stamp(len(words) * 20),
                                       speech_s=len(words) * 18, participants=["S1"], sentences=len(rows)))
        db.put_summary(dict(conversation=cid, prompt_version=1, status="done", title="Studio review",
                            summary="Prepare for next week", todos=[], tags=["work"]), c)
    return cid


def test_timeline_keeps_both_sources_across_pages_and_tenants(tmp_path, monkeypatch):
    a, b = (tenant.Tenant(x, "token-" + x, tmp_path / x, tmp_path / x) for x in ("one", "two"))
    monkeypatch.setattr(core, "TENANTS", [a, b])
    for t in (a, b):
        tenant.call(t, db.init)
        tenant.call(t, add_capture, "recorder")
    tenant.call(a, add_capture, "phone", 1, [s.upper() + "!" for s in WORDS])
    client = TestClient(server.app)
    def get(path="/api/search", user="one", **params):
        r = client.get(path, headers={"Authorization": f"Bearer token-{user}"}, params=params)
        assert r.status_code == 200, r.text
        return r.json()

    first, = get(sources=True, limit=1)
    second, = get(sources=True, limit=1, before=first["start"])
    assert first["other_recordings"] == [{"id": "crecorder", "device": "recorder"}]
    assert second["other_recordings"] == [{"id": "cphone", "device": "phone"}]
    assert not any("other_recordings" in c for c in get())
    assert not any("other_recordings" in c for c in get(sources=True, tag="work"))
    assert not any("other_recordings" in c for c in get(sources=True, user="two"))
    for card in (first, second):
        detail = get("/api/conversation/" + card["id"])
        assert len(detail["rows"]) == 4
        assert all(row["source"] == card["device"] for row in detail["rows"])
    tenant.call(a, add_capture, "unrelated", 0, ["This is an unrelated sentence"] * 4)
    assert "other_recordings" not in next(c for c in get(sources=True) if c["id"] == "cunrelated")
    db.close_thread()


def test_weak_evidence_does_not_fold():
    lines = [(i * 20000, x) for i, x in enumerate(WORDS)]
    assert _same(lines, lines)
    assert not _same(lines, [(t + 4000, text) for t, text in lines])
    repeated = [(t, "repeatingannouncement") for t, _ in lines]
    assert not _same(repeated, repeated)
    assert not _same(lines, lines[:2])
    assert not _same(lines, lines + [(0, "x" * 250)])
    assert not _same([], [])


def test_tied_cursor_and_old_null_text(tmp_path, monkeypatch):
    t = tenant.Tenant("timeline", "token-one", tmp_path, tmp_path)
    monkeypatch.setattr(core, "TENANTS", [t])
    tenant.call(t, db.init)
    for device in ["one", "two"]:
        tenant.call(t, add_capture, device)
    tenant.call(t, lambda: db.conn().execute("UPDATE sentences SET text=NULL WHERE source='one'"))
    client = TestClient(server.app)
    params = {"sources": "true", "limit": 1}
    headers = {"Authorization": "Bearer token-one"}
    a, = client.get("/api/search", headers=headers, params=params).json()
    b, = client.get("/api/search", headers=headers, params={**params, "before": a["start"], "before_id": a["id"]}).json()
    assert a["start"] == b["start"] and {a["id"], b["id"]} == {"cone", "ctwo"}
    assert "other_recordings" not in a and "other_recordings" not in b
    db.close_thread()


def test_shared_intro_with_distinct_continuations():
    intro = [(i * 1000, w) for i, w in enumerate(WORDS)]
    assert not _same(intro + [(80000, 'different')], intro + [(80000, 'content')])


def test_match_coverage_is_symmetric_at_threshold():
    a = list(zip((0, 24000, 48000), WORDS[:3])) + [(100000, "x")]
    b = list(zip((0, 24000, 51000), WORDS[:3])) + [(100000, "y")]
    assert not _same(a, b)
    assert not _same(b, a)


def test_two_devices_one_observation_for_answers_and_recap(tmp_path, monkeypatch):
    import anyio
    from alldayrec import ask, mcp_server, recap, summary
    db.open_db(tmp_path / "observations.db")
    originals = [add_capture("recorder"), add_capture("phone", 1, [s.upper()+"!" for s in WORDS])]
    add_capture("separate", 2, ["A separate event in another room"] * 4)
    day = "2026-02-03"
    day_view = ask.t_day(day)
    assert day_view["count"] == len(recap.day_index(day)) == 2
    linked, = [r for r in day_view["conversations"] if r.get("other_recordings")]
    assert {linked["id"], linked["other_recordings"][0]["id"]} == set(originals)
    assert all(cid in mcp_server.day(day) for cid in originals)
    assert all(ask.t_conversation(cid)["transcript"] for cid in originals)

    async def complete(messages, **kwargs):
        prompt = messages[-1]["content"]
        assert prompt.count("## [") == 2 and all(cid in prompt for cid in originals)
        return {"headline": ""}, {}
    async def faithful(messages, res, raw, *args):
        return res, raw
    monkeypatch.setattr(model_client, "complete", complete)
    monkeypatch.setattr(summary, "faithful", faithful)
    assert anyio.run(recap.make, day)["conversations"] == 2
    assert len(db.conversations()) == 3
