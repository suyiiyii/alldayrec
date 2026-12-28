"""Cross-day suggestions never change labels without an explicit, up-to-date decision."""
import anyio
import numpy as np
import pytest
from fastapi import HTTPException

from alldayrec import db, hints, routes_speakers as routes


def seed(path):
    db.open_db(path)
    for i in (1, 2, 3):
        cid = f"c2026100{i}100000"
        at = f"2026-10-0{i}T10:00:0"
        rows = [{"id": cid + str(j), "start": at + str(j), "end": at + str(j+1), "speaker": label, "text": text}
                for j, (label, text) in enumerate([("我", "小林，图纸看过了吗？"), ("S1", "看过了，明天一起核对。")])]
        with db.tx() as t:
            db.insert_conversation(t, {"id": cid, "start": at + "0", "end": at + "2", "participants": ["我", "S1"],
                                       "sentences": 2, "speech_s": 2.0})
            db.insert_sentences(t, rows)
            db.insert_voices(t, [{"conv": cid, "label": "S1", "device": "mic", "n": 1, "speech_s": 1, "e": np.array([1., .1*i, .1*i*i, 1.])}])
            info = hints.check({"names": [{"who": "S1", "name": "小林", "kind": "addressed", "at": "10:00:00"}]}, rows)
            db.put_name_hints({"conv": cid, "names": info + [{"who": "S2", "name": "old"}]}, t)


def test_confirm_and_undo(tmp_path, monkeypatch):
    seed(tmp_path / "t.db")
    monkeypatch.setenv("PERSON_EVIDENCE_TENANTS", "other")
    assert "evidence" not in anyio.run(routes.speaker_list)
    with pytest.raises(HTTPException) as error:
        anyio.run(routes.decide_evidence, {"action": "confirm"})
    assert error.value.status_code == 404
    monkeypatch.setenv("PERSON_EVIDENCE_TENANTS", "other, local")
    item, = anyio.run(routes.speaker_list)["evidence"]
    assert item["name"] == "小林" and "小林" not in db.names()
    r = anyio.run(routes.decide_evidence, {"id": item["id"], "action": "confirm"})
    assert r["renamed"] == 2 and db.names()["小林"] == 2
    assert not routes.name_evidence()
    speech = anyio.run(routes.person, "小林")["speech"]
    assert [s["at"][:10] for s in speech] == ["2026-10-03", "2026-10-02"]
    assert anyio.run(routes.person_speech, "小林", "2026-10-02") == speech[1:]
    assert all("明天" in s["quote"] for s in speech)
    anyio.run(routes.speaker_undo, {"undo": r["undo"]})
    assert routes.name_evidence() == [item]
    anyio.run(routes.decide_evidence, {"id": item["id"], "action": "dismiss"})
    assert not routes.name_evidence() and "小林" not in db.names()


def test_stale_answer(tmp_path, monkeypatch):
    seed(tmp_path / "t.db")
    monkeypatch.setenv("PERSON_EVIDENCE_TENANTS", "local")
    item, = routes.name_evidence()
    db.conn().execute("UPDATE sentences SET speaker = 'S2' WHERE speaker = 'S1'")
    with pytest.raises(HTTPException) as error:
        anyio.run(routes.decide_evidence, {"id": item["id"], "action": "confirm"})
    assert error.value.status_code == 409 and "小林" not in db.names()


def test_cross_midnight(tmp_path):
    seed(tmp_path / "t.db")
    # The first conversation starts a day earlier, but the actual call is made after midnight.
    db.conn().execute("DELETE FROM name_hints WHERE conv = 'c20261003100000'")
    db.conn().execute("UPDATE conversations SET start = '2026-09-30T23:55:00' WHERE id = 'c20261001100000'")
    assert len(routes.name_evidence()) == 1
    db.conn().execute("UPDATE sentences SET start = replace(start, '10-01T10', '10-02T00'), end = replace(end, '10-01T10', '10-02T00')")
    db.conn().execute("UPDATE conversations SET end = '2026-10-02T00:00:02' WHERE id = 'c20261001100000'")
    db.conn().execute("UPDATE name_hints SET body = replace(body, '10-01T10', '10-02T00')")
    assert not routes.name_evidence()
