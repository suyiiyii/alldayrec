"""Final speech identity and ownership for touching intervals and simultaneous recordings."""
import datetime as dt

import anyio
import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient

from alldayrec import ask, core, db, late_merge, mcp_server, people, routes_api, routes_sentences, server, split, tenant, voice_tools


def row(a, b, text, device="mic", speaker="S1"):
    return dict(start=a, end=b, text=text, source=device, speaker=speaker, state="final")


def at(offset):
    return core.iso(dt.datetime(2026, 1, 1, 10, 10) + dt.timedelta(seconds=offset))


def conversation(cid, start, end, device="mic", n=1):
    return dict(id=cid, start=start, end=end, participants=["S1"], sentences=n, speech_s=10, device=device)


@pytest.mark.parametrize("ms", [0, 125, 878])
def test_cut_has_one_owner_everywhere(tmp_path, ms):
    db.open_db(tmp_path / "live.db")
    cut = at(ms / 1000)
    left, right = "c20260101100950", "c20260101101000"
    rows = [row(at(-10), cut, "earlier"), row(cut, at(10), "bridge")]
    db.identify_finals("mic", rows)
    sid = rows[1]["id"]
    with db.tx() as t:
        db.insert_sentences(t, rows)
        db.insert_conversation(t, conversation(left, at(-10), cut))
        db.insert_conversation(t, conversation(right, cut, at(10)))
        db.insert_drafts(t, [dict(rows[1], id="d1")])
    for cid, expected in ((left, "earlier"), (right, "bridge")):
        assert [r["text"] for r in anyio.run(routes_api.conversation, cid)["rows"]] == [expected]
        assert ("bridge" in ask.t_conversation(cid)["transcript"]) == (cid == right)
        assert ("bridge" in mcp_server.transcript(cid)) == (cid == right)
    with pytest.raises(HTTPException) as exc:
        routes_sentences.sentence(sid, left)
    assert exc.value.status_code == 404
    with pytest.raises(voice_tools.Refused):
        voice_tools.sentence(left + "@10:10:00")
    assert voice_tools.sentence(right + "@10:10:00")["id"] == sid
    for query in [db._legacy_search, db.search]:
        assert [c["id"] for c in query("bridge")] == [right]
    assert db.context_window(sentence_id=sid, before_n=0, after_n=0)[0]["conv_id"] == right
    assert db.search_sentences("bridge")[0]["conv_id"] == right
    anyio.run(routes_sentences.star, sid, {"device": "mic"})
    anyio.run(routes_sentences.report, sid, {"row": rows[1], "page": "conversation", "note": "boundary"})
    assert anyio.run(routes_sentences.stars)[0]["conv"] == db.reports()[0]["conv"] == right
    people.apply_rename(left, "S1", "S2")
    assert routes_sentences.sentence(sid, right)[1]["speaker"] == "S1"
    db.delete_conversation(left)
    assert routes_sentences.sentence(sid, right)[1]["text"] == "bridge"
    assert anyio.run(routes_sentences.stars)[0]["conv"] == db.reports()[0]["conv"] == right
    assert db.drafts("", None, "mic")[0]["id"] == "d1"


def test_same_millisecond_turns_and_legacy_time_refs(tmp_path):
    db.open_db(tmp_path / "live.db")
    cid = "c20260101101000"
    legacy = "f20260101101000000"
    rows = [row(at(0), at(2), "one"), row(at(0), at(1), "two", speaker="S2"),
            row(at(0), at(2), "one", speaker="S3"), row(at(3), at(5), "last")]
    db.identify_finals("mic", rows)
    ids = [r["id"] for r in rows]
    assert len(set(ids)) == len(rows)
    assert all(sid.startswith(legacy + "-") for sid in ids[:3])
    renamed = [dict(r, speaker="S4") for r in rows]
    db.identify_finals("mic", renamed)
    assert [r["id"] for r in renamed] == ids
    with db.tx() as t:
        db.insert_sentences(t, rows)
        db.insert_conversation(t, conversation(cid, at(0), at(6), n=4))
    assert [r["id"] for r in core.conversation_rows(db.conversation(cid))] == ids
    with pytest.raises(HTTPException) as exc:
        anyio.run(routes_sentences.star, legacy, {"device": "mic"})
    assert exc.value.status_code == 409
    with pytest.raises(voice_tools.Refused):
        voice_tools.sentence(legacy)
    with pytest.raises(HTTPException) as exc:
        anyio.run(lambda: routes_api.transcript_window(sentence_id=legacy))
    assert exc.value.status_code == 409
    for sid in ids[:3]:
        anyio.run(routes_sentences.star, sid, {"device": "mic"})
    assert {s["id"] for s in anyio.run(routes_sentences.stars)} == set(ids[:3])
    only = ids[3].split("-")[0]
    assert voice_tools.sentence(only)["id"] == ids[3]
    assert db.context_window(sentence_id=only, before_n=0, after_n=0)[0]["id"] == ids[3]
    anyio.run(routes_sentences.star, only, {"device": "mic"})
    anyio.run(routes_sentences.unstar, only)
    assert {s["id"] for s in anyio.run(routes_sentences.stars)} == set(ids[:3])
    action = anyio.run(routes_sentences.sentence_speaker, ids[1], {"conv": cid, "to": "S4"})
    assert [(r["id"], r["speaker"]) for r in core.conversation_rows(db.conversation(cid))] == list(zip(ids, ["S1", "S4", "S3", "S1"]))
    people.undo_changes(action["undo"])
    assert [r["speaker"] for r in core.conversation_rows(db.conversation(cid))] == ["S1", "S2", "S3", "S1"]


def test_same_second_devices_and_aliases_never_collide(tmp_path):
    db.open_db(tmp_path / "live.db")
    captures = {}
    devices = ["source", "mic-a", "mic_a"]
    with db.tx() as t:
        for d in devices:
            rows = [row(at(0), at(12), "same words", d)]
            db.identify_finals(d, rows)
            db.insert_sentences(t, rows)
            c = late_merge.record(dict(start=at(0), end=at(12), participants=["S1"], sentences=rows, speech_s=12), d)
            db.insert_conversation(t, c)
            captures[c["id"]] = rows[0]["id"]
    assert len(captures) == len(set(captures.values())) == 3
    assert len(db.conversations()) == 3
    for c in db.conversations():
        assert ask.ID.fullmatch(c["id"])
        s, = core.conversation_rows(c)
        assert s["source"] == c["device"] and s["id"] == captures[c["id"]]
    base = "c20260101101000"
    db.conn().execute("INSERT INTO conversation_aliases (old, new) VALUES (?,?)", ("c20260101101001", base))
    assert db.new_conversation_id("mic", at(1)) != "c20260101101001"
    assert db.conversation("c20260101101001")["id"] == base


def test_split_and_merge_preserve_sentence_links_and_marks(tmp_path):
    db.open_db(tmp_path / "live.db")
    rows = [row(at(0), at(20), "first"), row(at(20), at(40), "second")]
    db.identify_finals("mic", rows)
    sid = rows[1]["id"]
    cid = "c20260101101000"
    with db.tx() as t:
        ids = db.insert_sentences(t, rows)
        db.insert_conversation(t, conversation(cid, at(0), at(40), n=2))
        t.execute("INSERT INTO enrolled VALUES (?, ?, ?, ?, ?)", ("S1", cid, ids[1], 1, b""))
        t.execute("INSERT INTO enrolled VALUES (?, ?, ?, ?, ?)", ("S1", cid, None, 1, b""))
    anyio.run(routes_sentences.star, sid, {"device": "mic"})
    anyio.run(routes_sentences.report, sid, {"row": rows[1], "page": "conversation", "note": "split"})
    parts = split.apply(db.conversation(cid), [at(20)], None)
    second = parts[1]["id"]
    assert dict(db.conn().execute("SELECT row, conv FROM enrolled")) == {ids[1]: second, None: cid}
    assert [r["id"] for r in core.conversation_rows(db.conversation(cid))] == [rows[0]["id"]]
    assert anyio.run(routes_sentences.stars)[0]["conv"] == db.reports()[0]["conv"] == second
    revisions = [db.kv("conversation_revision:" + p["id"]) for p in parts]
    merged, removed = split.unsplit(parts, [at(20)], [at(20)], revisions)
    assert removed == [second]
    assert dict(db.conn().execute("SELECT row, conv FROM enrolled")) == {ids[1]: cid, None: cid}
    assert [r["id"] for r in core.conversation_rows(merged[0])] == [r["id"] for r in rows]
    assert routes_sentences.sentence(sid, second)[0]["id"] == cid
    assert anyio.run(routes_sentences.stars)[0]["conv"] == db.reports()[0]["conv"] == cid


def test_legacy_reference_and_orphan_stay_in_their_tenant(tmp_path, monkeypatch):
    a, b = [tenant.Tenant(x, "token-" + x, tmp_path / x, tmp_path / x) for x in ("a", "b")]
    monkeypatch.setattr(core, "TENANTS", [a, b])
    for team in (a, b):
        tenant.call(team, db.init)
    def seed():
        with db.tx() as t:
            db.insert_sentences(t, [dict(row(at(1), at(2), "orphan"), id="f20260101101001000")])
    tenant.call(a, seed)
    client = TestClient(server.app)
    url = "/api/sentences/f20260101101001000/star"
    for who, status in (("a", 200), ("b", 404)):
        assert client.put(url, headers={"Authorization": "Bearer token-" + who}, json={"device": "mic"}).status_code == status
    assert tenant.call(a, db.search_sentences, "orphan")[0]["conv_id"] is None
    assert tenant.call(b, db.search_sentences, "orphan") == []
    db.close_thread()



def test_three_live_pipelines_same_second(tmp_path, monkeypatch):
    """Device spelling, not the filename-safe version, distinguishes simultaneous conversations."""
    import numpy as np
    from alldayrec import audio, device_pipeline
    from test_backlog import hear, rig, tone, wav

    rig(tmp_path, monkeypatch, hear)
    devices = ("source", "mic-a", "mic_a")
    start = dt.datetime.fromisoformat(at(0))
    pcm = np.concatenate([np.r_[tone(i, 3), np.zeros(6 * audio.SR, np.int16)] for i in range(8)])
    for d in devices:
        audio.save(d, round(start.timestamp() * 1000), wav(pcm), "audio/wav")
        db.put_kv("end_at:" + d, at(72))

    async def run():
        with anyio.fail_after(15):
            async with anyio.create_task_group() as tg:
                for d in devices:
                    tg.start_soon(device_pipeline.pipeline, d)
                while any(db.kv("end_at:" + d) for d in devices):
                    await anyio.sleep(0.05)
                tg.cancel_scope.cancel()

    anyio.run(run)
    convs = db.conversations()
    assert {c["device"] for c in convs} == set(devices), [(r["start"], r["end"], r.get("speaker"), r["source"]) for r in db.sentences("", "z")]
    assert len(set(c["id"] for c in convs)) == 3
    assert len({core.conversation_rows(c)[0]["id"] for c in convs}) == 3


def test_same_start_decision_evidence_resolves_by_quote(tmp_path):
    db.open_db(tmp_path / "memory.db")
    cid = "c20260101101000"
    rows = [row(at(0), at(2), "the tagged decision"), row(at(0), at(3), "unrelated")]
    db.identify_finals("mic", rows)
    with db.tx() as t:
        db.insert_sentences(t, rows)
        db.insert_conversation(t, conversation(cid, at(0), at(3), n=2))
        db.put_summary({"conversation": cid, "status": "done", "summary": "test", "title": "title",
                        "tags": [], "people": [], "topics": [], "todos": [], "ai_requests": [],
                        "decisions": [{"text": "choose", "quote": rows[0]["text"], "at": at(0)}]}, t)
    _, result = mcp_server.conversation(cid)
    assert result["evidence"][0]["sentence"] == rows[0]["id"]


def test_legacy_star_with_two_same_ms_rows_only_shows_one(tmp_path):
    db.open_db(tmp_path / "stars.db")
    sid = "f20260101101000000"
    with db.tx() as t:
        db.insert_sentences(t, [dict(row(at(0), at(1), s), id=sid) for s in ("first", "second")])
        t.execute("INSERT INTO stars(id,at,device,start) VALUES(?,?,?,?)", (sid, at(2), "mic", at(0)))
    assert [s["text"] for s in anyio.run(routes_sentences.stars)] == ["first"]


def test_legacy_conv_same_start_respects_existing_search_order(tmp_path):
    db.open_db(tmp_path / "legacy.db")
    with db.tx() as t:
        db.insert_sentences(t, [dict(row(at(0), at(1), "evidence"), id="f0")])
        db.insert_conversation(t, conversation("specific", at(0), at(3)))
        db.insert_conversation(t, conversation("older", at(0), at(3), device=None))
    for n in (1, 40):
        ids, _ = db._resolve_conv_for_rows(db.conn(), [("mic", at(0))] * n)
        assert ids == ["older"] * n  # same start, later rowid, as in legacy search
    assert len(core.conversation_rows(db.conversation("older"))) == 1
    assert not core.conversation_rows(db.conversation("specific"))
