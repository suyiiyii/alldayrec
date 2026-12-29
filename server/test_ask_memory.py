"""Synthetic recordings, a local HTTP tenant and a scripted tool client. Never call a provider."""
import datetime as dt
import json

import anyio
import pytest
from fastapi.testclient import TestClient

from alldayrec import ask, core, db, mcp_server, memory, memory_search, server, tenant

A, B = "c20260101100000", "c20260102100000"
AT = "2026-01-01T10:00:00.000"


def seed():
    with db.tx() as c:
        for day, cid in enumerate((A, B), 1):
            start = f"2026-01-0{day}T10:00:00.000"
            end = start.replace("10:00:", "10:01:")
            db.insert_conversation(c, dict(id=cid, start=start, end=end, speech_s=60, device="desk",
                                           participants=["S1"], sentences=1))
            db.insert_sentences(c, [dict(id="line-" + cid, source="desk", start=start, end=end, speaker="S1",
                                         text="发版 Launch Friday. Do not include the rest.")])
        db.put_summary(dict(conversation=A, status="done", prompt_version=1, title="Planning",
                            decisions=[dict(text="发版 Launch Friday", quote="发版 Launch Friday", at=AT)],
                            todos=[dict(text="call back", owner="S1", to="我", quote="Launch Friday", at=AT)]), c)


@pytest.fixture
def ready(tmp_path):
    current = tenant.Tenant("sample", "", tmp_path, tmp_path, memory_capture=True)
    handle = tenant.current.set(current)
    try:
        db.init()
        seed()
        yield current
    finally:
        tenant.current.reset(handle)


def test_disabled_memory_cannot_be_called_and_never_reaches_mcp(ready, tmp_path):
    assert len(ask.SPECS) == len(ask.TOOLS) == 8
    assert "memory" not in ask.TOOLS and "memory" not in mcp_server.TOOLS
    other = tenant.Tenant("other", "", tmp_path / "other", tmp_path / "other")
    tenant.call(other, db.init)
    for t in (other, ready):
        t.memory_capture = False
        with pytest.raises(PermissionError):
            tenant.call(t, memory_search.search, "发版")
        assert "error" in tenant.call(t, ask.run_tool, "memory", '{"q":"launch"}')[1]
        t.memory_capture = True
    assert tenant.call(other, memory_search.search, "发版") == []
    assert tenant.call(ready, memory_search.search, "launch")[0]["kind"] == "decision"


def test_scoped_tool_is_read_only_and_checks_shown_sentence(ready):
    c = db.conn()
    changes = c.total_changes
    reads = []
    c.set_trace_callback(reads.append)
    out, items = ask.run_tool("memory", '{"q":"发版","kind":"decision"}')
    c.set_trace_callback(None)
    assert not any("memory_revisions" in q for q in reads)
    assert c.total_changes == changes
    assert "Do not include" not in out
    assert items[0]["sources"] == [{"ref": f"[{A} 10:00:00]", "speaker": "S1", "quote": "发版 Launch Friday"}]
    assert ask.shown("memory", items, out) == {(A, "10:00:00")}
    assert ask.shown("memory", items, out[:30]) == set()
    assert ask.checked(f"[{A} 10:00:00]", set()) == f"[{A}]"
    # A second utterance at the same second cannot be linked using a second-resolution reference.
    db.insert_sentences(c, [dict(id="duplicate-time", source="desk", start=AT, end=AT, speaker="S2", text="other")])
    assert memory_search.search("launch")[0]["sources"] == [{"ref": f"[{A}]"}]


def test_correction_and_supersession_use_current_claims_with_evidence(ready):
    old, = memory.lookup(kind="decision")
    new = memory.edit(dict(kind="decision", text="previous wording", supersedes=old["id"], sources=[dict(conversation=B)]))
    memory.edit(dict(id=new["id"], revision=new["revision"], text="延期到周二"))
    memory.edit(dict(kind="decision", text="launch private note without a source"))
    out, items = ask.run_tool("memory", '{"q":"launch","kind":"decision"}')
    assert "previous wording" not in out and "private note" not in out
    assert all("history" not in item and "revision" not in item for item in items)
    assert items[0] == dict(kind="decision", text="延期到周二", sources=[dict(ref=f"[{B}]")], basis="unspecified", manual=True, revised=True)
    assert items[1]["superseded"] is True
    assert memory_search.search("launch", limit=1) == items[:1]
    assert memory_search.search("延期")[0]["sources"] == [{"ref": f"[{B}]"}]


def test_memory_todo_scope_and_marks(ready):
    row, = memory.lookup(kind="todo")
    assert memory_search.search("call", owner="我") == []
    hit, = memory_search.search(owner="S1")
    assert hit["owner"] == "S1" and hit["to"] == "我" and hit["state"] == "unknown" and hit["outcome"] == "unknown"
    db.mark_todos([row["todo_id"]], "done")
    assert memory_search.search("call")[0]["state"] == "done"
    db.mark_todos([row["todo_id"]], "wrong")
    assert memory_search.search("call") == []


@pytest.mark.parametrize("basis", ["inferred", "reported", "explicit"])
def test_basis_and_narrow_evidence(ready, basis):
    c = db.conn()
    body = json.dumps(dict(basis=basis, category="preference", rationale="from observations", hidden="hidden data"))
    for n in range(20):
        key = f"pref_{n}"
        c.execute("INSERT INTO memory_items VALUES (?, 'fact', ?, NULL, NULL, NULL, 1, 0, ?, 1, ?)",
                  (key, "preference " + "a" * 1200, "summary:" + A, body))
        c.execute("INSERT INTO memory_sources VALUES (?,?,?,?,?,?)",
                  (key, "summary:" + A, A, AT, "line-" + A, "Launch Friday"))
    items = memory_search.search("preference", kind="preference", limit=500)
    assert len(items) == 8
    assert all(r["basis"] == basis and r["category"] == "preference" for r in items)
    assert all(("rationale" in r) == (basis == "inferred") for r in items)
    assert len(json.dumps(items)) < ask.TOOL_CHARS and "hidden data" not in str(items)
    assert not memory_search.search("preference", kind="event")
    assert "error" in ask.run_tool("memory", "{}")[1]
    assert "error" in ask.run_tool("memory", '{"q":"x","other":"secret note"}')[1]


@pytest.mark.parametrize("enabled", [False, True])
@pytest.mark.parametrize("voice", [False, True])
def test_answer_tool_registration_and_citations(ready, monkeypatch, enabled, voice):
    ready.memory_capture = enabled
    seen = []

    async def scripted(msgs, tools, **kwargs):
        seen.append([s["function"]["name"] for s in tools])
        if len(seen) == 1:
            assert ("memory" in seen[-1]) is enabled
            assert (ask.MEMORY_GUIDE in msgs[0]["content"]) is enabled
            assert (ask.VOICE_STYLE in msgs[0]["content"]) is voice
            assert (ask.VOICE in msgs[0]["content"]) is (voice and not enabled)
            msg = {"tool_calls": [{"id": "x", "function": {"name": "memory", "arguments": '{"q":"launch"}'}}]}
        else:
            assert msgs[-1]["role"] == "tool"
            assert ("Friday" in msgs[-1]["content"]) is enabled
            msg = {"content": f"发版 [{A} 10:00:00]"}
        return {"choices": [{"message": msg}]}

    monkeypatch.setattr(ask, "call", scripted)
    async def streaming(event):
        assert event == {"stage": "searching"}

    answer = anyio.run(ask.ask, "发版安排", dt.datetime(2026, 3, 1), streaming if voice else None)
    assert len(seen) == 2 and len(ask.SPECS) == 8
    assert answer["sources"][0].get("at") == (AT if enabled else None)


def test_no_anonymous_ask_or_memory_read(ready, monkeypatch):
    ready.token = "demo"
    monkeypatch.setattr(core, "TENANTS", [ready])
    client = TestClient(server.app)
    assert client.post("/api/ask", json={"q": "launch"}).status_code == 401


def test_edited_capture_can_be_found_by_source_but_not_quoted_as_original(ready):
    synth = dict(kind="event", basis="explicit", text="New release Friday",
                 sources=[dict(at=AT, quote="Launch Friday", sentence_id="line-" + A)])
    db.put_summary({**db.summary(A), "memories": [synth]})
    claim, = memory.lookup(kind="event")
    memory.edit(dict(id=claim["id"], revision=claim["revision"], text="延期，尚未确定日期"))
    db.put_summary({**db.summary(A), "memories": [{**synth, "text": "Next release Friday"}]})
    hit, = memory_search.search("Friday", kind="event")
    assert hit["basis"] == "explicit" and hit["manual"] and hit["text"] == "延期，尚未确定日期"
    assert hit["sources"] == [{"ref": f"[{A}]"}]
    assert "Friday" not in json.dumps(hit)


def test_projects_return_only_evidence_for_the_requested_conversation(ready):
    for cid, day in ((A, "01"), (B, "02")):
        source = dict(at=AT.replace("01T", day + "T"), quote="Launch", sentence_id="line-" + cid)
        entry = dict(kind="project", basis="explicit", text="Launch", sources=[source])
        db.put_summary(dict(conversation=cid, status="done", title="Plan", memories=[entry]))
    mentions = memory_search.search("launch", kind="project")
    assert len(mentions) == 2 and all(len(item["sources"]) == 1 for item in mentions)
    assert all(item["link_basis"] == "mention" for item in mentions)
    scoped, = memory_search.search(kind="project", conversation=A)
    assert [s["ref"] for s in scoped["sources"]] == [f"[{A} 10:00:00]"]


def test_unavailable_decision_source_is_not_disclosed(ready):
    with db.tx() as c:
        c.execute("UPDATE memory_sources SET conversation='missing'")
    assert memory_search.search("launch") == []


@pytest.mark.parametrize("basis", ["reported", "inferred"])
def test_linking_extra_evidence_cannot_turn_hearsay_into_confirmation(ready, basis):
    old = db.conn()
    details = json.dumps(dict(category="fact", basis=basis))
    old.execute("INSERT INTO memory_items VALUES ('note','fact','Lunch',NULL,NULL,NULL,1,0,?,1,?)",
                ("capture:" + A, details))
    old.execute("INSERT INTO memory_sources VALUES ('note',?,?,?,?,?)",
                ("capture:" + A, A, AT, "line-" + A, "Launch Friday"))
    memory.edit(dict(id="note", revision=1, sources=[dict(conversation=B)]))
    hit, = memory_search.search("lunch")
    assert hit["basis"] == basis and hit["manual"] is True and "quote" not in str(hit)


def test_hidden_todos_and_manual_override_of_automatic_completion(ready):
    row, = memory.lookup(kind="todo")
    live = row["todo_id"]
    c = db.conn()
    db.put_todo_gates([dict(todo=live, conv=A, decision="fold")])
    ready.todo_gate = "on"
    assert memory_search.search("call") == []
    assert memory.lookup(kind="todo") == []
    assert memory.lookup(id=row["id"])[0]["todo_id"] == live
    db.set_todo_restored(live, True)
    assert memory.lookup(kind="todo")[0]["todo_id"] == live
    c.execute("INSERT INTO todo_auto(todo, conv, kind, at, reason) VALUES (?, ?, 'dropped', ?, 'reason')", (live, A, AT))
    assert memory_search.search("call")[0]["state"] == "auto_dropped"
    db.mark_todos([live], "done")
    assert memory_search.search("call")[0]["state"] == "done"


@pytest.mark.parametrize("parallel", [False, True])
def test_change_of_speaker_invalidates_preference_while_resummary_is_pending(ready, parallel):
    c = db.conn()
    c.execute("UPDATE sentences SET speaker='我' WHERE id=?", ("line-" + A,))
    if parallel:
        # Pre-upgrade IDs can collide across microphones. Only the cited device owns this preference.
        end = AT.replace("10:00:", "10:01:")
        db.insert_conversation(c, dict(id=A + "-other", start=AT, end=end, speech_s=60,
                                       device="other", participants=["我"], sentences=1))
        db.insert_sentences(c, [dict(id="line-" + A, source="other", start=AT, end=end,
                                     speaker="我", text="unrelated")])
    src = dict(at=AT, quote="Launch Friday", sentence_id="line-" + A)
    candidate = dict(kind="preference", text="周五发布", basis="explicit", subject="我", sources=[src])
    db.put_summary({**db.summary(A), "memories": [candidate]})
    assert memory_search.search("周五")[0]["person"] == "我"
    c.execute("UPDATE sentences SET speaker='S1' WHERE id=? AND source='desk'", ("line-" + A,))
    assert not memory.lookup(kind="preference")
    assert not memory_search.search("周五")


@pytest.mark.parametrize("alternatives", [1, 5])
def test_decision_keeps_earliest_main_quote_and_only_visible_arguments(ready, alternatives):
    main = dict(at=AT, sentence_id="line-" + A, quote="Launch Friday")
    reason = "Need two review days"
    options = [f"Alternative {i}" for i in range(alternatives)]
    refs, rows = [], []
    for sec, text in enumerate([reason, *options], 1):
        at = AT.replace("00.000", f"{sec:02d}.000")
        sid = f"argument-{sec}"
        refs.append(dict(at=at, sentence_id=sid, quote=text))
        rows.append(dict(id=sid, source="desk", speaker="S1", text=text, start=at, end=at))
    db.insert_sentences(db.conn(), rows)
    decision = dict(**main, text="Release date", reason=reason, reason_source=refs[0],
                    alternatives=options, alternative_sources=refs[1:])
    db.put_summary({**db.summary(A), "decisions": [decision]})
    out, hits = ask.run_tool("memory", '{"q":"release","kind":"decision"}')
    hit, = hits
    shown = [r["quote"] for r in hit["sources"]]
    assert shown == ["Launch Friday", reason, options[-1]]
    assert hit["reason"] == reason and hit["alternatives"] == [options[-1]]
    assert (A, "10:00:00") in ask.shown("memory", hits, out)
    db.conn().execute("UPDATE sentences SET text='changed' WHERE id IN ('argument-1','argument-2')")
    updated, = memory_search.search("release")
    assert "reason" not in updated
    if alternatives == 1:
        assert "alternatives" not in updated
    item, = memory.lookup(kind="decision")
    memory.edit(dict(id=item["id"], revision=item["revision"], text="Release moved"))
    revised, = memory_search.search("release")
    assert revised["sources"] == [{"ref": f"[{A}]"}]
    assert "reason" not in revised and "alternatives" not in revised


def test_decision_reasons_beyond_the_excerpt_are_not_sent(ready):
    line = "Launch Friday " + "filler " * 20 + "extra review time, Monday instead"
    db.conn().execute("UPDATE sentences SET text=? WHERE id=?", (line, "line-" + A))
    src = dict(at=AT, sentence_id="line-" + A, quote=line)
    decision = dict(**src, text="Release", reason="extra review time", reason_source=src,
                    alternatives=["Monday"], alternative_sources=[src])
    db.put_summary({**db.summary(A), "decisions": [decision]})
    hit, = memory_search.search("release")
    assert hit["sources"][0]["quote"].endswith("…")
    assert "extra review time" not in str(hit) and "Monday" not in str(hit)
    assert "reason" not in hit and "alternatives" not in hit


def test_disabled_or_unmerged_episode_has_no_current_claim(ready):
    ready.episodes = True
    ep = "e20260101100000"
    row = dict(text="Release agreement", source_conv=A, at=AT, quote="Launch Friday")
    db.put_episode(dict(id=ep, device="desk", start=AT, end=AT.replace("01T", "02T"),
                        summary=dict(decisions=[row])), [A, B])
    item, = [m for m in memory.lookup(conversation=A) if m["origin"] == "episode:" + ep]
    assert memory_search.search("agreement")
    ready.episodes = False
    assert not memory_search.search("agreement")
    ready.episodes = True
    memory.edit(dict(id=item["id"], revision=item["revision"], text="Updated agreement"))
    assert memory_search.search("Updated")
    with db.tx() as c:
        db.mark_episode_unmerged(ep, c)
    assert not memory_search.search("Updated")
    assert not any(m["id"] == item["id"] for m in memory.lookup(conversation=A))
    history, = memory.lookup(id=item["id"])
    assert not history["active"] and history["text"] == "Updated agreement"
