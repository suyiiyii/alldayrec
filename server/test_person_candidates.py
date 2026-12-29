"""Synthetic cross-day speaker review. No inference, recordings or real accounts."""
import json

import anyio
from fastapi import HTTPException
from fastapi.testclient import TestClient
import numpy as np
import pytest

from alldayrec import auth, core, db, hints, people, person_identity, routes_speakers as routes, server, tenant, voiceprints
from test_person_evidence import seed

CID = "c20261003100000"


@pytest.fixture
def contacts(tmp_path, monkeypatch):
    seed(tmp_path / "speakers.db")
    monkeypatch.setenv("PERSON_EVIDENCE_TENANTS", "local")
    first = person_identity.create(display_name="小林", role="设计师")
    second = person_identity.create(display_name="小林", role="教练")
    return first, second


def reference(person):
    sample = np.array([1., .1, .4, 1.])
    db.conn().execute("INSERT INTO people VALUES (?, 1, ?)", (person["name"], db.blob(sample / np.linalg.norm(sample))))


def decide(item, **kw):
    return anyio.run(routes.decide_evidence, {"id": item["id"], "action": "confirm", **kw})


def test_existing_people_require_explicit_current_id_and_confirm_only_pair(contacts):
    first, second = contacts
    reference(second)
    before = db.conn().total_changes
    item, = routes.name_evidence()
    assert db.conn().total_changes == before
    assert [x["person_id"] for x in item["candidates"]] == [second["id"], first["id"]]
    assert [x["voice_matches"] for x in item["candidates"]] == [2, None]
    assert all(x["name_match"] for x in item["candidates"])
    assert "embedding" not in json.dumps(item)
    for bad in ({}, {"person_id": "unrelated"}, {"name": first["name"]}):
        with pytest.raises(HTTPException) as error:
            decide(item, **bad)
        assert error.value.status_code == 409
    assert db.conn().total_changes == before
    result = decide(item, person_id=second["id"])
    assert result["renamed"] == 2
    for r in item["pair"]:
        assert db.conversation(r["conv"])["participants"] == ["我", second["name"]]
    assert db.conversation("c20261001100000")["participants"] == ["我", "S1"]
    assert {r["person_id"] for r in person_identity.detail(second["id"])["feedback"]} == {second["id"]}
    anyio.run(routes.speaker_undo, {"undo": result["undo"]})
    for r in item["pair"]:
        assert db.conversation(r["conv"])["participants"] == ["我", "S1"]


def test_human_correction_context_and_undo(contacts):
    first, second = contacts
    prior = "c20261001100000"
    _, _, record = people.apply_rename(prior, "S1", first["name"])
    undo = people.keep_undo([record])
    item, = routes.name_evidence()
    choices = {c["person_id"]: c for c in item["candidates"]}
    assert choices[first["id"]]["previous"] == prior
    assert not choices[second["id"]]["previous"]
    people.undo_changes(undo)
    fresh, = routes.name_evidence()
    assert all(not c["previous"] for c in fresh["candidates"])
    with pytest.raises(HTTPException) as e:
        decide(item, person_id=first["id"])
    assert e.value.status_code == 409


def test_alias_and_voice_cues_can_disagree_without_auto_selection(contacts):
    alias = person_identity.create(display_name="示例甲")
    other = person_identity.create(display_name="示例乙")
    db.conn().execute("INSERT INTO aliases VALUES (?,?)", ("小林", alias["name"]))
    reference(other)
    item, = routes.name_evidence()
    choices = {c["person_id"]: c for c in item["candidates"]}
    assert choices[alias["id"]]["name_match"]
    assert not choices[other["id"]]["name_match"] and choices[other["id"]]["voice_matches"] == 2
    r = item["pair"][0]
    db.conn().execute("INSERT INTO apart VALUES (?,?)", (r["conv"] + "|" + r["label"], other["name"]))
    fresh, = routes.name_evidence()
    assert all(x["person_id"] != other["id"] for x in fresh["candidates"])
    assert db.conversation(r["conv"])["participants"] == ["我", "S1"]


@pytest.mark.parametrize("change", ["person", "line", "generation", "same-person", "hint"])
def test_review_rechecks_changed_evidence_before_writing(contacts, change):
    first, second = contacts
    item, = routes.name_evidence()
    if change == "person":
        person_identity.edit(first["id"], role="经理")
    elif change == "line":
        db.conn().execute("UPDATE sentences SET text='new answer' WHERE id=?", (CID + "1",))
    elif change == "same-person":
        person_identity.merge(second["id"], first["id"])
    elif change == "hint":
        db.conn().execute("DELETE FROM name_hints WHERE conv=?", (CID,))
    else:
        with db.tx() as c:
            db.bump_kv("voiceprints_clear_generation", c)
    with pytest.raises(HTTPException) as e:
        decide(item, person_id=first["id"])
    assert e.value.status_code == 409
    assert all(db.conversation(r["conv"])["participants"] == ["我", "S1"] for r in item["pair"])


def test_revocation_blocks_cached_review_and_voice_reads(contacts, monkeypatch):
    item, = routes.name_evidence()
    monkeypatch.setattr(voiceprints, "policy_allows_others", lambda: False)
    monkeypatch.setattr(routes, "voice_of", lambda *a: pytest.fail("must not read voice evidence"))
    assert routes.name_evidence() == []
    with pytest.raises(HTTPException) as e:
        decide(item, person_id=contacts[0]["id"])
    assert e.value.status_code == 403
    assert db.conversation(CID)["participants"] == ["我", "S1"]


@pytest.mark.parametrize("kind,text", [
    ("self", "我昨天见过小林。"), ("self", "我是小林的同事。"),
    ("addressed", "小林今天没来。"), ("addressed", "你见过小林吗？"),
])
def test_a_mention_is_not_a_speaker(kind, text):
    who = "S1" if kind == "self" else "我"
    rows = [dict(start="2026-10-02T10:00:00", speaker=who, text=text),
            dict(start="2026-10-02T10:00:01", speaker="S1", text="好的")]
    clue = dict(at="10:00:00", who="S1", name="小林", kind=kind)
    assert not hints.check({"names": [clue]}, rows)


@pytest.mark.parametrize("tag", ["ai_spans", "media_spans", "broadcast_spans"])
def test_excluded_turn_does_not_attach_a_person(contacts, tag):
    db.conn().execute("DELETE FROM name_hints WHERE conv='c20261001100000'")
    db.put_summary(dict(conversation=CID, status="done", **{tag: [{"from": "2026-10-03T10:00:01", "to": "2026-10-03T10:00:01"}]}))
    assert not routes.name_evidence()


def test_scoped_provider_cannot_reassign_or_read_with_an_upload_token(contacts, monkeypatch):
    t = tenant.T()
    monkeypatch.setattr(core, "TENANTS", [t])

    class Scoped(auth.BaseAuthProvider):
        level = "read"

        async def authenticate(self, conn, scope):
            return auth.AuthResult(tenant=t, scopes=frozenset({self.level}))

        def authorize(self, result, scope):
            return True

    provider = Scoped()
    monkeypatch.setattr(auth, "_provider", provider)
    client = TestClient(server.app)
    response = client.get("/api/speakers")
    assert response.status_code == 200 and response.headers["cache-control"] == "no-store"
    evidence, = response.json()["evidence"]
    body = {"action": "confirm", "id": evidence["id"], "person_id": contacts[0]["id"]}
    assert client.post("/api/speakers/evidence", json=body).status_code == 403
    provider.level = "upload"
    assert client.get("/api/speakers").status_code == 403
    assert db.conversation(CID)["participants"] == ["我", "S1"]


def test_readonly_choice_does_not_override_a_separation(contacts):
    first, second = contacts
    person_identity.merge(second["id"], first["id"])
    item, = routes.name_evidence()
    assert [p["person_id"] for p in item["candidates"]] == [first["id"]]
    with pytest.raises(HTTPException):
        decide(item, person_id=second["id"])
    db.conn().execute("INSERT INTO apart VALUES (?,?)", (CID + "|S1", second["name"]))
    assert all(x["person_id"] != first["id"] for pair in routes.name_evidence()
               if any(r["conv"] == CID for r in pair["pair"]) for x in pair["candidates"])


def test_pair_commit_is_atomic_if_second_label_disappears(contacts, monkeypatch):
    item, = routes.name_evidence()
    saved = people.apply_rename

    def interrupted(conv, label, target):
        if conv == item["pair"][1]["conv"]:
            raise people.InvalidRename("changed")
        return saved(conv, label, target)

    monkeypatch.setattr(people, "apply_rename", interrupted)
    with pytest.raises(HTTPException) as error:
        decide(item, person_id=contacts[0]["id"])
    assert error.value.status_code == 409
    assert all(db.conversation(r["conv"])["participants"] == ["我", "S1"] for r in item["pair"])
    assert not db.conn().execute("SELECT 1 FROM person_feedback WHERE action='assign'").fetchone()
