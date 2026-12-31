"""Persistent evidence, corrections, tenant ownership and original todo semantics with real SQLite."""
import datetime as dt
import json
import sqlite3

import pytest
from fastapi.testclient import TestClient

from alldayrec import auth, core, db, mcp_links, mcp_server, memory, memory_writes, profiles, server, split, tenant

A, B, EP = "c20260101100000", "c20260101100200", "ep_one"


def at(seconds):
    return core.iso(dt.datetime(2026, 1, 1, 10) + dt.timedelta(seconds=seconds))


def seed(c, cid, offset=0, device="mic"):
    rows = [dict(start=at(offset + t), end=at(offset + t + 20), text=line, speaker="S1", state="final", source=device)
            for t, line in ((0, "launch Friday"), (20, "call Lee"))]
    db.identify_finals(device, rows)
    db.insert_sentences(c, rows)
    db.insert_conversation(c, dict(id=cid, start=at(offset), end=at(offset + 40), device=device, sentences=2,
                                   speech_s=40, participants=["S1"]))
    return rows


def summary(cid=A, offset=0):
    return dict(conversation=cid, status="done", title="Release",
                decisions=[dict(text="launch Friday", at=at(offset), quote="launch Friday")],
                todos=[dict(text="call Lee", at=at(offset + 20), quote="call Lee", owner="我")])


@pytest.fixture
def store(tmp_path):
    db.open_db(tmp_path / "live.db")
    with db.tx() as c:
        rows = seed(c, A)
        seed(c, B, 120)
        db.put_summary(summary(), c)
    return rows


def one(kind, cid=A):
    item, = [r for r in memory.lookup(conversation=cid) if r["kind"] == kind]
    return item


def test_source_transaction_idempotency_and_no_merge_by_text(store):
    old = one("decision")
    assert old["sources"] == [dict(conversation=A, at=at(0), quote="launch Friday", sentence_id=store[0]["id"])]
    db.put_summary(summary())
    assert one("decision") == old
    with pytest.raises(RuntimeError), db.tx() as c:
        db.put_summary(summary(B, 120), c)
        raise RuntimeError()
    assert memory.lookup(conversation=B) == [] and not db.summary(B)
    db.put_summary(summary(B, 120))
    later = one("decision", B)
    assert old["id"] != later["id"] and not later["same"]
    memory.edit(dict(id=later["id"], revision=1, same=[old["id"]]))
    assert one("decision")["same"] == [later["id"]]
    db.put_summary(dict(summary(), status="pending"))
    assert one("decision")["id"] == old["id"]
    db.put_summary(dict(summary(), decisions=[]))
    assert not memory.lookup(id=old["id"])[0]["active"]
    db.put_summary(summary())
    assert one("decision")["id"] == old["id"]


def test_transaction_failure_keeps_old_summary_and_evidence(store):
    before = one("decision")
    db.conn().execute("CREATE TRIGGER fail BEFORE INSERT ON memory_revisions BEGIN SELECT RAISE(ABORT,'disk error'); END")
    with pytest.raises(sqlite3.IntegrityError):
        db.put_summary(dict(summary(), decisions=[dict(text="postpone")]))
    assert one("decision") == before and db.summary(A) == summary()


def test_todos_citations_and_mark_history_survive_rewrite(store):
    db.put_summary(summary(B, 120))
    original, repeat = one("todo"), one("todo", B)
    i, = db.todo_ids(A, summary()["todos"])
    assert original["id"] == original["todo_id"] == i
    db.merge_same([i, repeat["id"]])
    assert one("todo")["same"] == [repeat["id"]]
    edited = memory.edit(dict(id=i, revision=1, text="call Lee tomorrow", sources=[dict(conversation=B, at=at(140))]))
    assert len(edited["sources"]) == 2 and edited["sources"][1]["sentence_id"]
    assert edited["details"]["owner"] == "我"
    with db.tx() as c:
        assert db.preserve_todos(A, summary()["todos"], [], c)[0]["id"] == i
    db.mark_todos([i], "done")
    assert one("todo", A)["mark"] == "done"
    assert memory.lookup(id=repeat["id"])[0]["state"] == "done"
    db.put_summary(dict(summary(), todos=[dict(text="AI changed", id=i, at=at(20))]))
    db.mark_todos([i], None)
    restored, = memory.lookup(id=i)
    assert restored["text"] == "call Lee tomorrow" and restored["state"] is None
    assert [h["mark"] for h in restored["history"] if "mark" in h] == ["done", None]
    assert restored["history"][0]["text"] == "call Lee" and len(restored["sources"]) == 2
    with pytest.raises(memory.Conflict):
        memory.edit(dict(id=i, revision=edited["revision"], text="stale"))


def test_decision_predecessors_and_rollback(store):
    old = one("decision")
    newer = memory.edit(dict(kind="decision", text="postpone to Monday", supersedes=old["id"],
                             sources=[dict(conversation=B, at=at(120))]))
    assert newer["supersedes"] == old["id"]
    assert one("decision")["superseded_by"] == [newer["id"]]
    with pytest.raises(ValueError, match="cycle"):
        memory.edit(dict(id=old["id"], revision=1, supersedes=newer["id"]))
    assert one("decision")["revision"] == 1
    with pytest.raises(ValueError):
        memory.edit(dict(kind="decision", text="incorrect", supersedes=one("todo")["id"]))
    assert len(memory.lookup(kind="decision")) == 2


def test_facts_effective_time_citations_and_manual_survival(store):
    p = dict(name="Lee", facts=[dict(text="switched teams", src=[dict(conv=A, at=at(0)), dict(conv=B, at=at(140))]),
                               dict(kind="trait", text="chatty", src=[dict(conv=A)]),
                               dict(text="rumor", by="others", src=[dict(conv=A)]), dict(text="empty", src=[])])
    db.put_profile(p)
    person = db.ensure_contact(db.conn(), "Lee")
    fact, = memory.lookup(person=person)
    assert not fact["effective_at"] and len(fact["sources"]) == 2 and fact["sources"][0]["sentence_id"] == store[0]["id"]
    with pytest.raises(ValueError):
        memory.edit(dict(id=fact["id"], revision=1, effective_at="not a date"))
    result = memory.edit(dict(id=fact["id"], revision=1, effective_at="2025-11-01"))
    db.put_profile(dict(p, facts=[]))
    db.put_profile(p)
    current, = memory.lookup(person=person)
    assert current["id"] == fact["id"] and current["effective_at"] == "2025-11-01"
    assert current["sources"] == result["sources"] and current["revision"] == 2


def test_profile_inference_stops_standing_after_relabel(store):
    digest = profiles.sha(core.conversation_rows(db.conversation(A)), db.summary(A))
    db.put_profile(dict(name="Lee", prompt_version=profiles.PROMPT_VERSION_V2,
                        used=[dict(conv=A, sha=digest)], facts=[dict(text="release", src=[dict(conv=A, at=at(0))])]))
    old = one("fact")
    db.conn().execute("UPDATE sentences SET speaker='S2' WHERE id=?", (store[0]["id"],))
    assert memory.lookup(person=old["person_id"]) == []
    assert not memory.lookup(id=old["id"])[0]["active"]


def test_short_utterance_without_summary_can_supply_evidence(store):
    with db.tx() as c:
        db.insert_conversation(c, dict(id="short", start=at(180), end=at(182), device="mic", sentences=1,
                                       speech_s=2, participants=["S1"]))
        db.insert_sentences(c, [dict(id="short-sid", start=at(180), end=at(182), source="mic", text="yes")])
    item = memory.edit(dict(kind="decision", text="approved", sources=[dict(conversation="short", sentence_id="short-sid")]))
    assert item["sources"][0]["at"] == at(180) and not db.summary("short")


def test_project_spans_conversations_and_episodes(store):
    db.put_summary(summary(B, 120))
    primary = one("todo")
    ep = dict(id=EP, device="mic", start=at(0), end=at(160),
              summary=dict(todos=[dict(text="follow up", source_conv=A, at=at(20), source_todo_ids=[primary["id"]])]))
    db.put_episode(ep, [A, B])
    merged = one("todo", EP)
    assert merged["same"] == [primary["id"]] and merged["sources"][0]["sentence_id"] == store[1]["id"]
    project = memory.edit(dict(kind="project", text="Release", members=[EP, B, A, EP]))
    assert set(project["members"]) == {A, B, EP}
    assert {r["kind"] for r in memory.lookup(project=project["id"])} == {"project", "todo", "decision"}
    with pytest.raises(ValueError):
        memory.edit(dict(id=project["id"], revision=1, members=[B, "unknown"]))
    db.mark_episode_unmerged(EP)
    assert not memory.lookup(id=merged["id"])[0]["active"]
    assert merged["id"] not in {r["id"] for r in memory.lookup(project=project["id"])}
    assert merged["id"] not in one("todo")["same"]
    assert EP in memory.lookup(id=project["id"])[0]["members"]


@pytest.mark.parametrize("mark", ["wrong", "dismiss"])
def test_split_then_merge_follows_todo_and_manual_anchors(store, mark):
    todo = one("todo")
    db.mark_todos([todo["id"]], mark)
    manual = memory.edit(dict(kind="fact", text="called Lee", sources=[dict(conversation=A, sentence_id=store[1]["id"])]))
    parts = split.apply(db.conversation(A), [at(20)], None)
    later = parts[1]["id"]
    moved = one("todo", later)
    assert moved["id"] == todo["id"] and moved["todo_id"].startswith(later + ":") and moved["mark"] == mark
    assert one("fact", later)["id"] == manual["id"]
    project = memory.edit(dict(kind="project", text="Launch", members=[later]))
    revisions = [db.kv("conversation_revision:" + p["id"]) for p in parts]
    split.unsplit(parts, [at(20)], [at(20)], revisions)
    joined, = memory.lookup(id=todo["id"])
    assert joined["todo_id"].startswith(A + ":") and joined["mark"] == mark
    assert joined["sources"][0]["conversation"] == A
    assert memory.lookup(id=project["id"])[0]["members"] == [A]
    assert one("fact", A)["sources"][0]["sentence_id"] == store[1]["id"]


@pytest.mark.parametrize("first_write", ["edit", "mark", "replace", "project"])
def test_legacy_projection_is_read_only_and_first_write_is_atomic(store, first_write):
    c = db.conn()
    s = summary(B, 120)
    c.execute("INSERT INTO summaries VALUES (?, 'done', 1, ?)", (B, json.dumps(s)))
    changes = c.total_changes
    t = one("todo", B)
    assert c.total_changes == changes and t["revision"] == 0
    if first_write == "edit":
        edited = memory.edit(dict(id=t["id"], revision=0, origin=t["origin"], text="edited"))
        assert edited["revision"] == 2 and edited["history"][0]["text"] == t["text"]
    elif first_write == "mark":
        db.mark_todos([t["id"]], "done")
        assert one("todo", B)["mark"] == "done"
    elif first_write == "replace":
        db.put_summary(dict(s, todos=[]))
        historical, = memory.lookup(id=t["id"])
        assert not historical["active"] and historical["text"] == t["text"]
    else:
        project = memory.edit(dict(kind="project", text="old", members=[B]))
        assert t["id"] in {r["id"] for r in memory.lookup(project=project["id"])}
    with pytest.raises(memory.Conflict):
        memory.edit(dict(id=t["id"], revision=0, origin=t["origin"], text="stale"))


def test_explicit_anchor_must_be_unique_and_owned_by_the_conversation(store):
    with pytest.raises(ValueError):
        memory.edit(dict(kind="fact", text="bad", sources=[dict(conversation=B, sentence_id=store[0]["id"])]))
    with db.tx() as c:
        db.insert_sentences(c, [dict(store[0], id="fother")])
    db.put_summary(summary())
    assert not one("decision")["sources"][0]["sentence_id"]
    with pytest.raises(ValueError):
        memory.edit(dict(kind="fact", text="bad", sources=[dict(conversation=A, at=at(0))]))
    assert memory.lookup(kind="fact") == []


def test_internal_purge_keeps_unrelated_data(store):
    db.put_summary(summary(B, 120))
    project = memory.edit(dict(kind="project", text="Release", members=[A, B]))
    first = one("decision")
    db.delete_conversation(A)
    assert memory.lookup(id=first["id"]) == []
    assert memory.lookup(id=project["id"])[0]["members"] == [B]
    assert one("decision", B)
    assert not db.conn().execute("SELECT 1 FROM memory_revisions WHERE item_id=?", (first["id"],)).fetchone()


def test_full_token_isolation_and_read_only_provider(tmp_path, monkeypatch):
    a, b = [tenant.Tenant(x, "token-" + x, tmp_path / x, tmp_path / x) for x in ("a", "b")]
    monkeypatch.setattr(core, "TENANTS", [a, b])
    for team in (a, b):
        tenant.call(team, db.init)
    client = TestClient(server.app)
    url, headers = "/api/memory", {"Authorization": "Bearer token-a"}
    data = dict(kind="project", text="Private")
    assert client.post(url, json=data).status_code == 401
    link = tenant.call(a, mcp_links.create, "reader")
    bearer = {"Authorization": "Bearer " + link["path"].rsplit("/", 1)[1]}
    assert client.post(url, json=data, headers=bearer).status_code == 401
    response = client.post(url, json=data, headers=headers)
    assert response.status_code == 200 and response.headers["Cache-Control"] == "no-store"
    i = response.json()["id"]
    assert client.get(url, params={"id": i}, headers=headers).json()["items"][0]["text"] == "Private"
    other = {"Authorization": "Bearer token-b"}
    assert client.get(url, params={"id": i}, headers=other).json()["items"] == []
    assert client.post(url, json=dict(id=i, revision=1, text="replace"), headers=other).status_code == 404
    assert client.post(url, json=dict(id=i, revision=0, text="replace"), headers=headers).status_code == 409

    class ReadOnly(auth.BaseAuthProvider):
        scope = "read"

        async def authenticate(self, conn, scope):
            return auth.AuthResult(tenant=a, scopes=frozenset({self.scope}))

        def authorize(self, result, scope):
            return True

    monkeypatch.setattr(auth, "_provider", ReadOnly())
    assert client.get(url, params={"id": i}).status_code == 200
    assert client.post(url, json=data).status_code == 403
    monkeypatch.setattr(ReadOnly, "scope", "upload")
    assert client.get(url, params={"kind": "project"}).status_code == 403
    monkeypatch.setattr(ReadOnly, "is_public_path", lambda self, scope: True)
    assert client.get(url, params={"kind": "project"}).status_code == 403
    assert client.post(url, json=data).status_code == 403


def test_legacy_pending_preserves_both_previous_claims(store):
    c = db.conn()
    s = summary(B, 120)
    c.execute("INSERT INTO summaries VALUES (?, 'done', 1, ?)", (B, json.dumps(s)))
    before = memory.lookup(conversation=B)
    assert {item["kind"] for item in before} == {"decision", "todo"}
    for item in before:
        legacy, = memory.lookup(id=item["id"], origin=item["origin"])
        assert legacy["revision"] == 0 and legacy["text"] == item["text"]
    db.put_summary(dict(conversation=B, status="pending"))
    db.put_summary(dict(conversation=B, status="done"))
    assert not memory.lookup(conversation=B)
    for item in before:
        historical, = memory.lookup(id=item["id"])
        assert not historical["active"] and historical["text"] == item["text"]


def test_profile_producer_owns_fact_and_citation_changes_require_fresh_revision(store):
    c = db.conn()
    profile = dict(name="Jamie", facts=[dict(text="design", src=[dict(conv=A, at=at(20))])])
    a, b = (db.ensure_contact(c, name) for name in ("Jamie", "Taylor"))
    c.execute("INSERT INTO profiles VALUES (?,?)", (profile["name"], json.dumps(profile)))
    legacy, = memory.lookup(person=a)
    projected, = memory.lookup(id=legacy["id"], origin=legacy["origin"])
    assert projected["revision"] == 0
    db.put_profile(profile)
    original, = memory.lookup(person=a)
    with pytest.raises(ValueError, match="source person"):
        memory.edit(dict(id=original["id"], revision=1, person_id=b))
    profile["facts"][0]["src"] = [dict(conv=B, at=at(140))]
    db.put_profile(profile)
    db.put_profile(profile)
    changed, = memory.lookup(id=original["id"])
    assert changed["revision"] == 2 and changed["person_id"] == a and not memory.lookup(person=b)
    assert [event["citations"][0]["conversation"] for event in changed["history"]] == [A, B]
    with pytest.raises(memory.Conflict):
        memory.edit(dict(id=original["id"], revision=1, text="stale"))


def test_group_edit_guards_both_ends(store):
    db.put_summary(summary(B, 120))
    left, right = one("decision"), one("decision", B)
    memory.edit(dict(id=left["id"], revision=1, same=[right["id"]]))
    with pytest.raises(memory.Conflict):
        memory.edit(dict(id=right["id"], revision=1, same=[]))
    memory.edit(dict(id=right["id"], revision=2, same=[]))
    assert one("decision")["revision"] == 3 and not one("decision")["same"]


def test_agent_and_propagated_marks_are_not_direct_user_decisions(store, monkeypatch):
    monkeypatch.setattr(db, "episodes_enabled", lambda: True)
    primary = one("todo")
    ep = dict(id=EP, device="mic", start=at(0), end=at(160),
              summary=dict(todos=[dict(text="follow up", source_conv=A, at=at(20), source_todo_ids=[primary["id"]])]))
    db.put_episode(ep, [A, B])
    merged = one("todo", EP)
    mcp_server.mark_todo(A, primary["text"], "done")
    first, = memory.lookup(id=primary["id"])
    other, = memory.lookup(id=merged["id"])
    assert first["history"][-1]["by"] == "mcp"
    assert other["history"][-1]["by"] == "mirror" and other["history"][-1]["via"] == "mcp"
    db.mark_todos([merged["id"]], None)
    other, = memory.lookup(id=merged["id"])
    first, = memory.lookup(id=primary["id"])
    assert other["history"][-1]["by"] == "user"
    assert first["history"][-1]["by"] == "mirror" and first["mark"] is None


def test_person_link_exposes_both_profiles_without_reassigning_evidence(store):
    from alldayrec import person_identity

    a, b = [person_identity.create(display_name="Lee") for _ in range(2)]
    for person, conv in ((a, A), (b, B)):
        db.put_profile(dict(name=person["name"], facts=[dict(text="design", src=[dict(conv=conv)])]))
    first, = memory.lookup(person=a["id"])
    second, = memory.lookup(person=b["id"])
    assert first["id"] != second["id"]
    edge = person_identity.merge(a["id"], b["id"])
    for pid in (a["id"], b["id"]):
        assert sorted(memory.lookup(person=pid), key=lambda x: x["person_id"]) == sorted(
            [first, second], key=lambda x: x["person_id"])
    person_identity.split(b["id"], edge["feedback_id"])
    assert memory.lookup(person=a["id"]) == [first]
    assert memory.lookup(person=b["id"]) == [second]
    assert memory.lookup(person="missing") == []


def test_decision_context_chains_and_source_limits(store):
    a = one("decision")
    b = memory.edit(dict(kind="decision", text="interim", supersedes=a["id"], sources=[dict(conversation=B, at=at(120))]))
    end = memory.edit(dict(kind="decision", text="on hold", supersedes=b["id"], sources=[dict(conversation=B, at=at(140))]))
    memory.edit(dict(id=end["id"], revision=end["revision"], text="pending review"))
    secret = memory.edit(dict(kind="decision", text="unrelated private note"))
    changes = db.conn().total_changes
    found = memory.decision_context([A])
    assert list(found) == [A] and len(found[A]) == 1
    old = found[A][0]
    assert old["superseded"] and old["text"] == "launch Friday"
    assert old["successors"] == [dict(text="pending review", manual=True, sources=[dict(conversation=B, at=at(140))])]
    assert not any(s in str(found) for s in (secret["text"], "interim", "on hold", "quote", "history"))
    assert not memory.decision_context(["missing"])
    assert not memory.decision_context([A], limit=0)
    assert sum(map(len, memory.decision_context([A, B], limit=1).values())) <= 1
    assert db.conn().total_changes == changes


def test_decision_context_checks_current_owner_and_tenant(store, tmp_path):
    item = one("decision")
    memory.edit(dict(id=item["id"], revision=1, text="paused"))
    assert memory.decision_context([A])[A][0]["text"] == "paused"
    other = tenant.Tenant("other", "", tmp_path / "other", tmp_path / "other")
    tenant.call(other, db.init)
    assert tenant.call(other, memory.decision_context, [A]) == {}
    # A competing conversation now owns the cited utterance.
    with db.tx() as c:
        db.insert_conversation(c, dict(id="other-owner", start=at(0), end=at(20), sentences=1, device="mic", participants=["S1"]))
    assert memory.decision_context([A]) == {}


def test_inactive_episode_is_not_a_decision_source(store, monkeypatch):
    monkeypatch.setattr(db, "episodes_enabled", lambda: True)
    db.put_episode(dict(id=EP, device="mic", start=at(0), end=at(160), summary=dict(
        decisions=[dict(text="release", source_conv=A, at=at(0), quote="launch Friday")])), [A, B])
    old, = [r for r in memory.lookup(conversation=A) if r["origin"] == "episode:" + EP]
    memory.edit(dict(id=old["id"], revision=1, text="moved"))
    assert memory.decision_context([EP])[EP][0]["text"] == "moved"
    with db.tx() as c:
        db.mark_episode_unmerged(EP, c)
    assert not memory.decision_context([EP, A])


def test_private_replacement_only_retires_the_old_conclusion(store):
    old = one("decision")
    memory.edit(dict(kind="decision", text="private context", supersedes=old["id"]))
    updates = memory.decision_context([A])
    assert updates[A][0]["superseded"] is True and updates[A][0]["successors"] == []
    assert "private context" not in str(updates)


def test_rewording_cannot_hide_a_superseding_decision(store):
    old = one("decision")
    memory.edit(dict(kind="decision", text="on hold", supersedes=old["id"],
                     sources=[dict(conversation=B, at=at(120))]))
    refreshed = summary()
    refreshed["decisions"][0]["text"] = "Launch on Friday"
    db.put_summary(refreshed)
    assert memory.lookup(id=old["id"])[0]["active"] is False
    note, = memory.decision_context([A])[A]
    assert note["superseded"] and note["text"] == old["text"]
    assert note["successors"] == [dict(text="on hold", manual=True, sources=[dict(conversation=B, at=at(120))])]
    # Neither another conversation using the same text nor a missing anchor inherits this relationship.
    db.put_summary(summary(B, 120))
    assert all(not x["superseded"] for x in memory.decision_context([B]).get(B, []))
    db.conn().execute("UPDATE sentences SET text='unrelated' WHERE id=?", (store[0]["id"],))
    assert not memory.decision_context([A])


@pytest.mark.parametrize("main_idx", [0, 1])
def test_split_decision_follows_primary_utterance_not_reason(store, main_idx):
    first, reason = store[main_idx], store[1 - main_idx]
    def citation(row):
        return dict(at=row["start"], sentence_id=row["id"], quote=row["text"])
    statement = dict(text="proposal", **citation(first))
    body = dict(conversation=A, title="Review", status="done", decisions=[
        dict(statement, reason=reason["text"], reason_source=citation(reason))])
    db.put_summary(body)
    old = one("decision")
    memory.edit(dict(id=old["id"], revision=old["revision"], text="still undecided"))
    parts = split.apply(db.conversation(A), [at(20)], None)
    main, other = parts[main_idx]["id"], parts[1 - main_idx]["id"]
    assert memory.lookup(id=old["id"])[0]["origin"] == "summary:" + main
    db.put_summary(dict(body, conversation=main, decisions=[dict(statement, text="restated")]))
    db.put_summary(dict(body, conversation=other, decisions=[]))
    current, = memory.lookup(kind="decision")
    assert current["id"] == old["id"] and current["text"] == "still undecided"
    with db.tx() as conn:
        memory.purge_sources(conn, [other])
    surviving, = memory.lookup(id=old["id"])
    assert surviving["text"] == "still undecided"
    assert {s["conversation"] for s in surviving["sources"]} == {main}


def test_metadata_patches_do_not_reextract_or_replace_evidence(store, monkeypatch):
    before = memory.lookup(conversation=A)
    old = db.summary(A)

    def unexpected(*args, **kwargs):
        pytest.fail("metadata writes must not materialize or synchronize evidence")

    monkeypatch.setattr(memory, "sync_summary", unexpected)
    monkeypatch.setattr(memory, "materialize", unexpected)
    with db.tx() as t:
        db.patch_summary(t, A, place={"label": "car"})
        db.patch_summary(t, A, error="previous attempt")
        db.patch_summary(t, A, error=None)
        with pytest.raises(ValueError):
            db.patch_summary(t, A, todos=[])
    assert db.summary(A) == {**old, "place": {"label": "car"}, "error": None}
    assert memory.lookup(conversation=A) == before
    assert db.kv("summary_commit_seq") is None


@pytest.mark.parametrize("source", ["summary", "profile", "episode"])
def test_source_and_memory_fail_as_one_write(store, monkeypatch, source):
    before = memory.lookup(conversation=A)
    original = memory.sync_profile if source == "profile" else memory.sync_summary

    def fail_after_sync(tx, *args, **kwargs):
        assert tx is db.conn() and tx.in_transaction
        original(tx, *args, **kwargs)
        if source == "episode":
            assert [r[0] for r in tx.execute(
                "SELECT conv_id FROM episode_members WHERE episode_id=? ORDER BY ord", (EP,)
            )] == [A, B]
        raise RuntimeError("synthetic write failure")

    monkeypatch.setattr(memory, original.__name__, fail_after_sync)
    with pytest.raises(RuntimeError, match="synthetic write failure"):
        if source == "summary":
            memory_writes.put_summary(dict(summary(), title="Updated", decisions=[]))
        elif source == "profile":
            memory_writes.put_profile(dict(name="Lee", facts=[dict(text="release", src=[dict(conv=A)])]))
        else:
            ep = dict(id=EP, device="mic", start=at(0), end=at(160), summary=summary())
            memory_writes.put_episode(ep, [A, B])
    assert not db.profile("Lee") and not db.contact("Lee")
    assert not db.episode(EP) and not db.conn().execute("SELECT * FROM episode_members").fetchall()
    assert db.summary(A) == summary()
    assert memory.lookup(conversation=A) == before
