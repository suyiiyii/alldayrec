"""Stable contact identity across old recordings, corrections, regrouping and profile refresh."""
import json
import sqlite3

import anyio
import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient

from alldayrec import core, db, people, person_identity as identity, person_profiles, routes_sentences, routes_speakers, server, tenant, voiceprints


def seed(c, cid, labels):
    at = "2026-01-01T09:00:0"
    rows = [dict(id=f"{cid}-{i}", start=at + str(i), end=at + str(i+1), source="mic",
                 speaker=label, text="Original words") for i, label in enumerate(labels)]
    db.insert_sentences(c, rows)
    db.insert_conversation(c, dict(id=cid, start=rows[0]["start"], end=rows[-1]["end"], device="mic",
                                   participants=list(dict.fromkeys(labels)), sentences=len(rows), speech_s=len(rows)))


def test_legacy_upgrade_preserves_key_samples_aliases_and_old_ids(tmp_path):
    path = tmp_path / "old.db"
    db.open_db(path)
    with db.tx() as c:
        seed(c, "old", ["Alex", "Pat", "S1", "我"])
        c.execute("DROP TABLE contacts")
        c.execute("CREATE TABLE contacts(id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, aliases TEXT, "
                  "profile_body TEXT, notes TEXT, created_at TEXT, updated_at TEXT)")
        c.execute("INSERT INTO contacts VALUES ('old-id','Alex','[\"A\"]','{}','keep','then','then')")
        c.execute("INSERT INTO aliases VALUES ('A','Alex')")
        c.execute("DELETE FROM kv WHERE key='contact_participants_v2'")
    prior = db.contact("Alex")
    before = db.sentences("", "z")
    db.init()
    assert db.contact("Alex") == prior
    assert identity.get_by_name("Alex")["id"] == "old-id"
    first = identity.directory()
    assert [p["name"] for p in first] == ["Alex", "Pat"]
    db.init()
    assert identity.directory() == first
    identity.edit("old-id", display_name="Pat", nickname="Al", role="friend")
    assert [p["display_name"] for p in identity.directory()] == ["Pat", "Pat"]
    assert db.aliases() == {"A": "Alex"} and db.contact("Alex")["notes"] == "keep"
    assert db.sentences("", "z") == before
    assert anyio.run(routes_speakers.person, "Alex")["identity"]["nickname"] == "Al"


def test_nested_merge_reversible_after_restart_and_profile_recompute(tmp_path):
    path = tmp_path / "people.db"
    db.open_db(path)
    a, b, c = [identity.create(display_name="Sam", role=role) for role in ("designer", "coach", "friend")]
    assert len({p["name"] for p in (a, b, c)}) == len({p["id"] for p in (a, b, c)}) == 3
    with db.tx() as tx:
        seed(tx, "first", [a["name"], b["name"]])
        tx.execute("INSERT INTO enrolled VALUES (?, ?, NULL, 1, ?)", (a["name"], "first", b"kept"))
    original = db.sentences("", "z")
    m1 = identity.merge(a["id"], b["id"], "same speaker in old recording")
    m2 = identity.merge(b["id"], c["id"])
    with pytest.raises(identity.Changed):
        identity.merge(c["id"], a["id"])
    db.put_profile({"name": a["name"], "who": "new model output"})
    db.close_thread()
    db.open_db(path)
    detail = identity.detail(a["id"])
    assert detail["root_id"] == c["id"] and detail["role"] == "designer"
    assert [conv["id"] for conv in detail["conversations"]] == ["first"]
    assert any(f["details"].get("reason") == "same speaker in old recording" for f in detail["feedback"])
    assert {a["id"], b["id"], c["id"]} == set(identity.member_ids(c["id"]))
    identity.split(c["id"], m2["feedback_id"])
    assert identity.member_ids(c["id"]) == [c["id"]]
    assert set(identity.member_ids(a["id"])) == {a["id"], b["id"]}
    with pytest.raises(identity.Changed):
        identity.split(c["id"], m1["feedback_id"])
    identity.split(a["id"], m1["feedback_id"])
    identity.merge(a["id"], b["id"])
    with pytest.raises(identity.Changed):
        identity.split(b["id"], m1["feedback_id"])
    assert db.sentences("", "z") == original
    assert tuple(db.conn().execute("SELECT * FROM enrolled").fetchone()) == (a["name"], "first", None, 1, b"kept")
    preserved = identity.detail(a["id"])
    voiceprints.clear_voiceprints()
    assert not db.conn().execute("SELECT 1 FROM enrolled").fetchone()
    assert db.sentences("", "z") == original
    assert identity.detail(a["id"]) == preserved


def test_assignment_by_id_keeps_evidence_and_rejects_mismatches(tmp_path):
    db.open_db(tmp_path / "people.db")
    a, b = [identity.create(display_name="Sam") for _ in range(2)]
    with db.tx() as tx:
        seed(tx, "call", ["S1", "S1"])
    body = {"conv": "call", "person_id": b["id"]}
    with pytest.raises(HTTPException) as exc:
        anyio.run(routes_sentences.sentence_speaker, "call-0", {**body, "to": a["name"]})
    assert exc.value.status_code == 409
    with pytest.raises(HTTPException) as exc:
        anyio.run(routes_sentences.sentence_speaker, "call-0", {"conv": "call", "to": "Sam", "check": True})
    assert exc.value.status_code == 409 and "person_ambiguous" in exc.value.detail
    result = anyio.run(routes_sentences.sentence_speaker, "call-0", body)
    assert result["speaker"] == b["name"]
    people.undo_changes(result["undo"])
    history = identity.detail(b["id"])["feedback"]
    assert [h["action"] for h in history] == ["undo", "assign", "create"]
    assert history[0]["details"]["reverses"] == history[1]["id"]
    assert history[1]["details"]["sentence"] == "call-0"
    assert "Original words" not in json.dumps(history)
    res = anyio.run(routes_speakers.rename, "call", {"person_id": b["id"], "from": "S1"})
    assert db.conversation("call")["participants"] == [b["name"]]
    people.undo_changes(res["undo"])
    assert db.conversation("call")["participants"] == ["S1"]
    assert identity.get_by_name(b["name"])["id"] == b["id"]


def test_link_rollback_and_validation(tmp_path):
    db.open_db(tmp_path / "people.db")
    x, y = [identity.create(display_name="a"*20) for _ in range(2)]
    assert x["name"] != y["name"] and len(y["name"]) <= 20
    db.conn().execute("CREATE TRIGGER fail BEFORE INSERT ON person_links BEGIN SELECT RAISE(ABORT,'example'); END")
    with pytest.raises(sqlite3.IntegrityError):
        identity.merge(x["id"], y["id"])
    assert identity.member_ids(x["id"]) == [x["id"]]
    assert [f["action"] for f in identity.detail(x["id"])["feedback"]] == ["create"]
    for invalid in ("", "S1", "我", "S?", "bad|key", "x"*21, "x\ny"):
        with pytest.raises(ValueError):
            identity.create(display_name=invalid)


def test_api_ids_cannot_cross_tenants(tmp_path, monkeypatch):
    tenants = [tenant.Tenant(x, "token-" + x, tmp_path / x, tmp_path / x) for x in ("a", "b")]
    monkeypatch.setattr(core, "TENANTS", tenants)
    for team in tenants:
        tenant.call(team, db.init)
    client = TestClient(server.app)
    a, b = ({"Authorization": "Bearer token-" + x} for x in ("a", "b"))
    url = "/api/people"
    x, y = [client.post(url, headers=a, json={"display_name": "Sam"}).json() for _ in range(2)]
    assert x["id"] != y["id"]
    assert client.get(url, headers=b).json() == []
    path = url + "/" + x["id"]
    assert client.get(path, headers=b).status_code == 404
    assert client.patch(path, headers=b, json={"role": "role"}).status_code == 404
    assert client.patch(path, headers=a, json={"name": "bad"}).status_code == 422
    assert client.patch(path, headers=a, json={"role": "guide"}).json()["role"] == "guide"
    link = client.post(path + "/merge", headers=a, json={"target_id": y["id"]}).json()
    assert client.get(path, headers=a).json()["root_id"] == y["id"]
    for headers, code in ((b, 404), (a, 200), (a, 409)):
        assert client.post(path + "/split", headers=headers, json={"feedback_id": link["feedback_id"]}).status_code == code


def test_legacy_profile_hidden_after_correction_and_stale_write_rejected(tmp_path, monkeypatch):
    db.open_db(tmp_path / "people.db")
    tenant.T().persona_v2 = False
    with db.tx() as c:
        seed(c, "talk", ["Sam", "S1"])
    db.put_profile({"name": "Sam", "who": "old"})
    assert anyio.run(person_profiles.person, "Sam")["profile"]["who"] == "old"
    people.apply_rename("talk", "S1", "S3")
    assert anyio.run(person_profiles.person, "Sam")["profile"] is None
    assert db.profile("Sam")["who"] == "old"  # historical evidence stays

    async def stale(*args):
        people.apply_rename("talk", "S3", "S4")
        return {"name": "Sam", "who": "stale"}

    monkeypatch.setattr(person_profiles.profiles, "profile", stale)
    with pytest.raises(person_profiles.ProfileChanged):
        anyio.run(person_profiles.make_profile, "Sam")
    assert db.profile("Sam")["who"] == "old"


def test_public_and_scoped_provider_cannot_write_people(tmp_path, monkeypatch):
    from alldayrec import auth

    team = db.open_db(tmp_path / "people.db")
    monkeypatch.setattr(core, "TENANTS", [team])
    sam = identity.create(display_name="Sam")

    class Scoped(auth.BaseAuthProvider):
        scope_name = "read"

        async def authenticate(self, conn, scope):
            return auth.AuthResult(tenant=team, scopes=frozenset({self.scope_name}))

        def authorize(self, result, scope):
            return True  # a broad provider cannot turn a scoped credential into full access

    provider = Scoped()
    monkeypatch.setattr(auth, "_provider", provider)
    client = TestClient(server.app)
    path = "/api/people/" + sam["id"]
    assert client.get(path).headers["cache-control"] == "no-store"
    assert client.patch(path, json={"role": "other"}).status_code == 403
    assert client.post(path + "/split", json={"feedback_id": 1}).status_code == 403
    provider.scope_name = auth.SCOPE_UPLOAD
    assert client.get(path).status_code == 403
    assert client.post("/api/people", json={"display_name": "Pat"}).status_code == 403
    monkeypatch.setattr(provider, "is_public_path", lambda scope: True)
    assert client.get(path).status_code == 403
    assert client.patch(path, json={"role": "other"}).status_code == 403
    assert identity.directory() == [sam]


def test_stale_sentence_undo_does_not_record_a_false_reversal(tmp_path):
    db.open_db(tmp_path / "people.db")
    with db.tx() as c:
        seed(c, "call", ["Sam", "Sam", "Pat", "Pat", "Jae"])
    def correct(name):
        return anyio.run(routes_sentences.sentence_speaker, "call-0",
                         {"conv": "call", "person_id": identity.get_by_name(name)["id"]})
    first, last = correct("Pat"), correct("Jae")
    count = db.conn().execute("SELECT count(*) FROM person_feedback").fetchone()[0]
    with pytest.raises(people.UndoUnavailable):
        people.undo_changes(first["undo"])
    assert db.conn().execute("SELECT count(*) FROM person_feedback").fetchone()[0] == count
    assert routes_sentences.sentence("call-0", "call")[1]["speaker"] == "Jae"
    people.undo_changes(last["undo"])
    assert routes_sentences.sentence("call-0", "call")[1]["speaker"] == "Pat"


def test_undo_after_rowid_reuse_cannot_relabel_the_replacement(tmp_path):
    db.open_db(tmp_path / "people.db")
    with db.tx() as c:
        seed(c, "call", ["S1", "S2"])
    _, _, before = people.apply_rename("call", "S2", "Sam")
    key = people.keep_undo([before])
    with db.tx() as c:
        row = dict(c.execute("SELECT rowid, * FROM sentences WHERE speaker='Sam'").fetchone())
        row.update(id="replacement", text="Another sentence")
        assert db.replace_sentences(c, row["start"], row["end"], [row], "mic") == [row["rowid"]]
    with pytest.raises(people.UndoUnavailable):
        people.undo_changes(key)
    assert routes_sentences.sentence("replacement", "call")[1]["speaker"] == "Sam"
    assert db.conversation("call")["participants"] == ["S1", "Sam"]
    assert not db.conn().execute("SELECT 1 FROM person_feedback WHERE action='undo'").fetchone()


def test_self_attribution_has_feedback_and_invalidates_v1_without_contact(tmp_path):
    db.open_db(tmp_path / "people.db")
    with db.tx() as c:
        seed(c, "call", ["S1", "S1", "我"])
    db.put_profile({"name": "我", "who": "old"})
    answer = anyio.run(routes_sentences.sentence_speaker, "call-0", {"conv": "call", "to": "我"})
    assert not person_profiles.legacy_profile_stands(db.profile("我"))
    people.undo_changes(answer["undo"])
    events = [dict(r) for r in db.conn().execute("SELECT * FROM person_feedback ORDER BY id")]
    assert [r["action"] for r in events] == ["assign", "undo"]
    assert json.loads(events[0]["details"])["to_label"] == "我"
    assert json.loads(events[1]["details"])["reverses"] == events[0]["id"]
    assert identity.directory() == []


def test_suggested_homonym_requires_explicit_choice(tmp_path):
    db.open_db(tmp_path / "people.db")
    for _ in range(2):
        identity.create(display_name="Sam")
    with db.tx() as c:
        seed(c, "call", ["S1"])
    for handler, args in ((routes_speakers.rename, ("call", {"from": "S1", "to": "Sam", "hint": True})),
                          (routes_speakers.speaker_name, ({"name": "Sam", "voices": ["call|S1"], "hint": True},))):
        with pytest.raises(HTTPException) as exc:
            anyio.run(handler, *args)
        assert exc.value.status_code == 409 and "person_ambiguous" in exc.value.detail
    assert db.conversation("call")["participants"] == ["S1"]
