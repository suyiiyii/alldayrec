"""Tests for L2 Episode same-session aggregation, Hard Guardrail 1 (L1->Curator->L2 strict serial barrier),
Hard Guardrail 2 (global todo/decision dedup + 100% lossless idempotent unmerge with lock), tenant isolation,
strictly read-only dry-run backfill CLI, and HTTP API folding/pagination."""
from __future__ import annotations

import datetime as dt
import hashlib
import json
import sqlite3
from pathlib import Path

import anyio
import httpx2
import pytest

from alldayrec import model_client
from alldayrec import people_analysis
from alldayrec import todo_analysis
from alldayrec import ask
from alldayrec import core
from alldayrec import curator
from alldayrec import db
from alldayrec import episodes
from alldayrec import recap
from alldayrec import server
from alldayrec import summaries
from alldayrec import summary
from alldayrec import tenant

DAY = "2026-10-20"
DEV = "rec-test"


def _seed_conv(
    cid: str,
    start_hms: str,
    end_hms: str,
    *,
    day: str = DAY,
    device: str = DEV,
    participants: list[str] | None = None,
    speech_s: float = 180.0,
    rows: list[tuple[str, str, str, str]] | None = None,
    summ: dict | None = None,
    curated_depth: int = 0,
):
    parts = participants or ["我", "Alex"]
    start = f"{day}T{start_hms}.000"
    end = f"{day}T{end_hms}.000"
    sent_rows = rows or [
        (f"{cid}-r1", start, f"{day}T{start_hms}.900", "我", f"Opening line for {cid}"),
        (f"{cid}-r2", end, f"{day}T{end_hms}.900", parts[-1], f"Closing line for {cid}"),
    ]
    with db.tx() as t:
        db.insert_sentences(
            t,
            [
                dict(id=sid, start=st, end=en, speaker=spk, text=txt, source=device)
                for sid, st, en, spk, txt in sent_rows
            ],
        )
        db.insert_conversation(
            t,
            dict(
                id=cid,
                start=start,
                end=end,
                participants=parts,
                speech_s=speech_s,
                sentences=len(sent_rows),
                device=device,
            ),
        )
        if summ is not None:
            db.put_summary({"conversation": cid, "prompt_version": summary.PROMPT_VERSION, **summ}, t)
        if curated_depth:
            db.put_kv(f"curated_depth:{cid}", curated_depth, t)
    return db.conversation(cid)


def _file_digest(p: Path) -> tuple[bool, int, str]:
    if not p.exists():
        return (False, 0, "")
    b = p.read_bytes()
    return (True, len(b), hashlib.sha256(b).hexdigest())


@pytest.fixture
def ep_tenant(tmp_path, monkeypatch):
    t = db.open_db(tmp_path / "live.db")
    t.episodes = True
    monkeypatch.setattr(core, "TENANTS", [t])
    monkeypatch.delenv("EPISODES_ENABLED", raising=False)
    yield t
    db.close_thread()


# ==================== 1. SCHEMA & TENANT ISOLATION ====================


def test_idempotent_schema_and_lazy_creation_guard(ep_tenant):
    db.init()
    db.init()
    tables = {r[0] for r in db.conn().execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()}
    assert {"episodes", "episode_members"} <= tables

    _seed_conv("c20261020100000", "10:00:00", "10:15:00", summ={"status": "done", "title": "Solo chat", "summary": "Solo"})
    with pytest.raises(ValueError, match="at least 2"):
        db.put_episode(
            {"id": "e20261020100000", "device": DEV, "start": f"{DAY}T10:00:00.000", "end": f"{DAY}T10:15:00.000",
             "participants": ["我"], "summary": {"title": "Bad"}},
            ["c20261020100000"],
        )


def test_multi_tenant_episodes_default_off_and_env_isolation(tmp_path, monkeypatch):
    ta = tenant.Tenant("main", "tok-a", tmp_path / "a", tmp_path / "a", episodes=True)
    tb = tenant.Tenant("friend", "tok-b", tmp_path / "b", tmp_path / "b")
    for t in (ta, tb):
        t.data.mkdir(parents=True)
        tenant.call(t, db.init)
    monkeypatch.setattr(core, "TENANTS", [ta, tb])
    monkeypatch.setenv("EPISODES_ENABLED", "1")  # single-tenant env must NOT bleed into multi-tenant friend

    assert tenant.call(ta, episodes.enabled) is True
    assert tenant.call(tb, episodes.enabled) is False
    assert tb.episodes is False

    # Seed an episode inside both tenants; friend (episodes=False) must still see raw L1 and 404 on episode routes
    for t in (ta, tb):
        def _seed():
            c1 = _seed_conv("c20261020100000", "10:00:00", "10:15:00", summ={
                "status": "done", "title": f"{t.id} part1", "summary": "p1",
                "todos": [{"owner": "我", "text": f"{t.id} send report", "due": "today", "due_date": DAY}],
            })
            c2 = _seed_conv("c20261020102500", "10:25:00", "10:40:00", summ={
                "status": "done", "title": f"{t.id} part2", "summary": "p2",
                "todos": [{"owner": "我", "text": f"{t.id} send report", "due": "today", "due_date": DAY}],
            })
            db.put_episode(
                {
                    "id": "e20261020100000", "device": DEV,
                    "start": c1["start"], "end": c2["end"],
                    "participants": ["我", "Alex"], "speech_s": 360.0, "sentences": 4,
                    "summary": {
                        "conversation": "e20261020100000", "status": "done",
                        "title": f"{t.id} unified", "summary": "unified",
                        "todos": [{"owner": "我", "text": f"{t.id} send report unified", "due": "today", "due_date": DAY}],
                    },
                    "cut_markers": [{"kind": "silence_gap", "after_conv": c1["id"], "before_conv": c2["id"],
                                     "from": c1["end"], "to": c2["start"], "duration_s": 600, "gap_min": 10}],
                },
                [c1["id"], c2["id"]],
            )
        tenant.call(t, _seed)

    async def run():
        async with httpx2.AsyncClient(transport=httpx2.ASGITransport(app=server.app), base_url="http://test") as client:
            # Tenant A (episodes=True): folded timeline + 200 on episode detail + deduped due todos
            ra_convs = await client.get("/api/conversations", params={"date": DAY}, headers={"Authorization": "Bearer tok-a"})
            assert ra_convs.status_code == 200
            items_a = ra_convs.json()
            assert [x["id"] for x in items_a] == ["e20261020100000"]
            assert items_a[0]["kind"] == "episode" and items_a[0]["member_count"] == 2

            ra_ep = await client.get("/api/episode/e20261020100000", headers={"Authorization": "Bearer tok-a"})
            assert ra_ep.status_code == 200
            assert ra_ep.json()["summary"]["title"] == "main unified"
            assert "friend" not in ra_ep.text

            ra_todos = await client.get("/api/todos/due", headers={"Authorization": "Bearer tok-a"})
            assert [x["text"] for x in ra_todos.json()] == ["main send report unified"]

            # Tenant B (episodes=False): 100% legacy L1 response, 404 on episode endpoints
            rb_convs = await client.get("/api/conversations", params={"date": DAY}, headers={"Authorization": "Bearer tok-b"})
            assert rb_convs.status_code == 200
            assert [x["id"] for x in rb_convs.json()] == ["c20261020100000", "c20261020102500"]
            assert all(x.get("kind") != "episode" for x in rb_convs.json())

            rb_ep = await client.get("/api/episode/e20261020100000", headers={"Authorization": "Bearer tok-b"})
            assert rb_ep.status_code == 404
            rb_un = await client.post("/api/episode/e20261020100000/unmerge", headers={"Authorization": "Bearer tok-b"})
            assert rb_un.status_code == 404

            rb_todos = await client.get("/api/todos/due", headers={"Authorization": "Bearer tok-b"})
            assert len(rb_todos.json()) == 2
            assert all("main" not in x["text"] for x in rb_todos.json())

    anyio.run(run)


# ==================== 2. HARD GUARDRAIL 1: L1 -> CURATOR -> L2 SERIAL BARRIER ====================


def test_hard_guardrail_1_blocks_episode_until_curator_split_siblings_settle(ep_tenant, monkeypatch):
    """Curator splits a long conversation into [P1 (main), P2 (interrupted call), P3 (resumed main)].
    Even if P3 finishes summarizing BEFORE P1 and P2, NO half-baked Episode may be created while any sibling
    is pending. Once the last sibling finishes, P1 + P3 aggregate cleanly with P2 recorded in cut_markers."""
    ep_tenant.curator = True
    p1 = _seed_conv("c20261020100000", "10:00:00", "10:15:00", curated_depth=1, summ={"status": "pending"})
    p2 = _seed_conv("c20261020101500", "10:15:00", "10:18:00", curated_depth=1, speech_s=40.0, summ={"status": "pending"})
    p3 = _seed_conv("c20261020101800", "10:18:00", "10:40:00", curated_depth=1, summ={
        "status": "done", "title": "Design review resumed", "summary": "Continued API review",
        "todos": [{"owner": "我", "text": "Update OpenAPI spec", "due": "today", "due_date": DAY, "at": f"{DAY}T10:30:00.000"}],
    })
    # Record the Curator split that produced [P1, P2, P3], where P2 is the extracted embedded call
    db.add_curation(
        "c20261020100000", DEV, "auto", 0, "extract",
        [{"from": f"{DAY}T10:15:00.000", "to": f"{DAY}T10:18:00.000", "action": "extract",
          "kind": "handsfree_call", "summary": "Courier call"}],
        [f"{DAY}T10:15:00.000", f"{DAY}T10:18:00.000"],
        [p1["id"], p2["id"], p3["id"]],
        [], "extracted courier call",
    )

    llm_calls: list[str] = []

    async def fake_complete(msgs, timeout=120, kind="episode_judge"):
        llm_calls.append(kind)
        if kind == "episode_judge":
            return {
                "same_session": True,
                "target_id": p1["id"],
                "interruption_kind": "interrupted_call",
                "confidence": 0.94,
                "reason": "Resumed same design review right after courier call",
            }, {"model": "mock-llm"}
        if kind == "episode_summary":
            return {
                "title": "API Design Review",
                "summary": "Completed API design review around a brief courier call",
                "tags": ["design", "api"],
                "topics": [{"title": "OpenAPI schema", "points": ["Agreed on v2 endpoints"], "at": "10:00:00"}],
                "people": [{"who": "Alex", "points": [{"text": "Proposed v2 pagination", "at": "10:15:00"}]}],
                "ai_requests": [],
                "todos": [{
                    "owner": "我", "to": "Alex", "text": "Update OpenAPI spec",
                    "due": "today", "due_date": DAY, "due_certainty": "confirmed",
                    "quote": "Opening line for c20261020100000", "at": "10:00:00",
                    "source_refs": ["#1", "#2"],
                }],
                "decisions": [{"text": "Adopt cursor pagination", "quote": "Closing line for c20261020101800", "at": "10:40:00"}],
            }, {"model": "mock-llm"}
        raise AssertionError(f"unexpected kind: {kind}")

    async def fake_faithful(msgs, res, raw, text, kind):
        return res, raw

    monkeypatch.setattr(model_client, "complete", fake_complete)
    monkeypatch.setattr(summary, "faithful", fake_faithful)

    # Step 1: P3 finishes while P1 and P2 are still pending -> MUST NOT run LLM or create Episode
    assert episodes.l1_settled(p3) is False
    out1 = anyio.run(lambda: episodes.evaluate_settled_after_summary(p3))
    assert out1 == []
    assert llm_calls == []
    assert db.episodes() == []

    # Step 2: P2 (interrupted call) finishes, P1 is STILL pending -> still blocked!
    db.put_summary({"conversation": p2["id"], "status": "done", "prompt_version": summary.PROMPT_VERSION,
                    "title": "Courier delivery call", "summary": "Left parcel at lobby"})
    assert episodes.is_interruption_part(p2) is True
    assert episodes.l1_settled(p3) is False
    out2 = anyio.run(lambda: episodes.evaluate_settled_after_summary(p2))
    assert out2 == []
    assert llm_calls == []
    assert db.episodes() == []

    # Step 3: P1 finishes last -> ALL siblings [P1, P2, P3] are now settled!
    db.put_summary({
        "conversation": p1["id"], "status": "done", "prompt_version": summary.PROMPT_VERSION,
        "title": "Design review part 1", "summary": "Started API review",
        "todos": [{"owner": "我", "text": "Update OpenAPI spec", "due": "today", "due_date": DAY, "at": f"{DAY}T10:00:00.000"}],
    })
    assert episodes.l1_settled(p1) is True
    assert episodes.l1_settled(p3) is True

    out3 = anyio.run(lambda: episodes.evaluate_settled_after_summary(p1))
    created = [o for o in out3 if o.get("action") == "created"]
    assert len(created) == 1
    assert llm_calls == ["episode_judge", "episode_summary"]

    eps = db.episodes()
    assert len(eps) == 1
    ep = eps[0]
    assert ep["member_ids"] == [p1["id"], p3["id"]]
    assert p2["id"] not in ep["member_ids"]  # interrupted call stays independent!
    assert len(ep["cut_markers"]) == 1
    mk = ep["cut_markers"][0]
    assert mk["kind"] == "interruption"
    assert mk["conv_id"] == p2["id"]
    assert mk["title"] == "Courier delivery call"
    assert ep["summary"]["title"] == "API Design Review"
    assert len(ep["summary"]["todos"]) == 1  # deduplicated from 2 L1 todos into 1


def test_hard_guardrail_1_blocks_when_curator_still_due(ep_tenant):
    """If an L1 summary has detached_spans and Curator is enabled + due, L2 MUST NOT evaluate it yet."""
    ep_tenant.curator = True
    c1 = _seed_conv("c20261020090000", "09:00:00", "09:15:00", summ={"status": "done", "title": "Standup", "summary": "s1"})
    c2 = _seed_conv("c20261020092500", "09:25:00", "09:40:00", summ={
        "status": "done", "title": "Standup 2", "summary": "s2",
        "detached_spans": [{"from": "09:30:00", "to": "09:32:00", "kind": "handsfree_call", "reason": "call"}],
    })
    assert curator.due(c2, db.summary(c2["id"]), db.kv(f"conversation_revision:{c2['id']}")) is True
    assert episodes.l1_settled(c2) is False
    assert episodes.l1_settled(c1) is True


# ==================== 3. SAME-SESSION BOUNDARY & SILENCE GAP ====================


def test_same_session_boundary_excludes_cross_half_day_and_tracks_silence_gap(ep_tenant, monkeypatch):
    """Morning (09:00-09:30) vs Afternoon (14:00-14:30) > 60 min gap: deterministically excluded with 0 LLM calls.
    Short absence (14:30 -> 14:40, 10 min > 5 min): eligible and produces a silence_gap cut marker."""
    c_am = _seed_conv("c20261020090000", "09:00:00", "09:30:00", summ={"status": "done", "title": "Morning install", "summary": "Fiber install AM"})
    c_pm1 = _seed_conv("c20261020140000", "14:00:00", "14:30:00", summ={"status": "done", "title": "Afternoon install", "summary": "Fiber install PM"})
    c_pm2 = _seed_conv("c20261020144000", "14:40:00", "15:00:00", summ={"status": "done", "title": "Router test", "summary": "Resumed after 10 min break"})

    # Cross-half-day candidate list MUST be empty (zero LLM calls!)
    assert episodes.find_candidates(c_pm1) == []

    # Same-session 10-min gap candidate list finds ONLY c_pm1 (not c_am!)
    cands = episodes.find_candidates(c_pm2)
    assert [u["unit_id"] for u in cands] == [c_pm1["id"]]

    calls = []

    async def fake_complete(msgs, timeout=120, kind="episode_judge"):
        calls.append(kind)
        if kind == "episode_judge":
            return {"same_session": True, "target_id": c_pm1["id"], "interruption_kind": "brief_absence",
                    "confidence": 0.91, "reason": "Same afternoon setup after 10 min pause"}, {"model": "m"}
        return {"title": "Afternoon Fiber Setup", "summary": "Installed and tested router", "tags": ["network"],
                "topics": [], "people": [], "ai_requests": [], "todos": [], "decisions": []}, {"model": "m"}

    async def fake_faithful(msgs, res, raw, text, kind):
        return res, raw

    monkeypatch.setattr(model_client, "complete", fake_complete)
    monkeypatch.setattr(summary, "faithful", fake_faithful)

    res_pm1 = anyio.run(lambda: episodes.evaluate_conversation(c_pm1))
    assert res_pm1["action"] == "standalone"
    assert calls == []  # zero LLM calls for cross-half-day!

    res_pm2 = anyio.run(lambda: episodes.evaluate_conversation(c_pm2))
    assert res_pm2["action"] == "created"
    ep = res_pm2["episode"]
    assert ep["member_ids"] == [c_pm1["id"], c_pm2["id"]]
    assert len(ep["cut_markers"]) == 1
    assert ep["cut_markers"][0]["kind"] == "silence_gap"
    assert ep["cut_markers"][0]["gap_min"] == 10


def test_lookback_caps_at_3_non_interruption_candidates(ep_tenant):
    """Lookback returns at most 3 preceding same-day non-interruption candidates within 60 min."""
    for i, (sh, eh) in enumerate([
        ("10:00:00", "10:05:00"),
        ("10:08:00", "10:12:00"),
        ("10:15:00", "10:20:00"),
        ("10:25:00", "10:30:00"),
    ], 1):
        _seed_conv(f"c2026102010{i:02d}00", sh, eh, summ={"status": "done", "title": f"Seg {i}", "summary": f"s{i}"})
    target = _seed_conv("c20261020103500", "10:35:00", "10:40:00", summ={"status": "done", "title": "Seg 5", "summary": "s5"})
    cands = episodes.find_candidates(target)
    assert [u["unit_id"] for u in cands] == ["c20261020100200", "c20261020100300", "c20261020100400"]


# ==================== 4. HARD GUARDRAIL 2: GLOBAL DEDUP & 100% LOSSLESS UNMERGE ====================


@pytest.mark.parametrize("capture", [False, True])
def test_hard_guardrail_2_global_dedup_and_lossless_idempotent_unmerge_with_lock(ep_tenant, monkeypatch, capture):
    """Verify:
    1) Active Episode hides member L1 raw todos/decisions in due_todos, todos_since, recap, person, ask, search;
    2) Pre-merge L1 marks AND during-merge Episode marks are BOTH preserved 100% losslessly on unmerge;
    3) Repeated unmerge is idempotent;
    4) Unmerge writes lock markers preventing immediate re-aggregation on the next summary cycle."""
    ep_tenant.memory_capture = capture
    c1 = _seed_conv("c20261020100000", "10:00:00", "10:15:00", summ={
        "status": "done", "title": "Sprint sync part 1", "summary": "Discussed launch checklist",
        "todos": [
            {"owner": "我", "to": "Alex", "text": "Ship release notes", "due": "today", "due_date": DAY, "at": f"{DAY}T10:05:00.000", "quote": "Opening line for c20261020100000"},
            {"owner": "我", "to": "Alex", "text": "Pre-checked task", "due": "today", "due_date": DAY, "at": f"{DAY}T10:10:00.000", "quote": "Closing line for c20261020100000"},
        ],
        "decisions": [{"text": "Freeze main Friday", "at": f"{DAY}T10:12:00.000"}],
    })
    c2 = _seed_conv("c20261020102500", "10:25:00", "10:40:00", summ={
        "status": "done", "title": "Sprint sync part 2", "summary": "Confirmed launch checklist",
        "todos": [
            {"owner": "我", "to": "Alex", "text": "Ship release notes", "due": "today", "due_date": DAY, "at": f"{DAY}T10:30:00.000", "quote": "Opening line for c20261020102500"},
            {"owner": "我", "to": "Alex", "text": "Notify QA team", "due": "today", "due_date": DAY, "at": f"{DAY}T10:35:00.000", "quote": "Closing line for c20261020102500"},
        ],
        "decisions": [{"text": "Freeze main Friday", "at": f"{DAY}T10:32:00.000"}],
    })
    # Independent call in between: MUST remain visible!
    c_call = _seed_conv("c20261020101600", "10:16:00", "10:19:00", participants=["我", "Courier"], summ={
        "status": "done", "title": "Package pickup call", "summary": "Pickup at gate",
        "todos": [{"owner": "我", "text": "Pick up package", "due": "today", "due_date": DAY, "at": f"{DAY}T10:17:00.000"}],
    })

    # User marks one L1 todo done BEFORE merge
    c1_tids = db.todo_ids(c1["id"], db.summary(c1["id"])["todos"])
    c2_tids = db.todo_ids(c2["id"], db.summary(c2["id"])["todos"])
    pre_checked_tid = c1_tids[1]
    db.mark_todos([pre_checked_tid], "done")

    async def fake_complete(msgs, timeout=120, kind="episode_judge"):
        if kind == "episode_judge":
            return {"same_session": True, "target_id": c1["id"], "interruption_kind": "interrupted_call",
                    "confidence": 0.95, "reason": "Same sprint sync resumed after package call"}, {"model": "m"}
        if kind == "episode_summary":
            return {
                "title": "Sprint Launch Sync",
                "summary": "Aligned release notes and QA notification",
                "tags": ["sprint"],
                "topics": [{"title": "Launch checklist", "points": ["Freeze main Friday"], "at": "10:00:00"}],
                "people": [],
                "ai_requests": [],
                "todos": [
                    {"owner": "我", "to": "Alex", "text": "Ship release notes", "due": "today", "due_date": DAY,
                     "due_certainty": "confirmed", "quote": "Opening line for c20261020100000", "at": "10:00:00",
                     "source_refs": ["#1", "#3"]},
                    {"owner": "我", "to": "Alex", "text": "Pre-checked task", "due": "today", "due_date": DAY,
                     "due_certainty": "confirmed", "quote": "Closing line for c20261020100000", "at": "10:15:00",
                     "source_refs": ["#2"]},
                    {"owner": "我", "to": "Alex", "text": "Notify QA team", "due": "today", "due_date": DAY,
                     "due_certainty": "confirmed", "quote": "Closing line for c20261020102500", "at": "10:40:00",
                     "source_refs": ["#4"]},
                ],
                "decisions": [{"text": "Freeze main Friday", "quote": "Closing line for c20261020102500", "at": "10:40:00"}],
            }, {"model": "m"}
        if kind == "recap":
            return {"headline": "Sprint day", "highlights": [], "todos": [{"n": 1, "text": "Ship release notes"}], "people": []}, {"model": "m"}
        raise AssertionError(kind)

    async def fake_faithful(msgs, res, raw, text, kind):
        return res, raw

    monkeypatch.setattr(model_client, "complete", fake_complete)
    monkeypatch.setattr(summary, "faithful", fake_faithful)

    out = anyio.run(lambda: episodes.evaluate_conversation(c2))
    assert out["action"] == "created"
    ep = out["episode"]
    ep_id = ep["id"]

    # 1) Global due_todos: ONLY deduplicated Episode todos (excluding inherited pre-checked) + independent call todo!
    due = db.due_todos(DAY)
    due_texts = sorted(x["text"] for x in due)
    assert due_texts == ["Notify QA team", "Pick up package", "Ship release notes"]
    ship_todo = next(x for x in due if x["text"] == "Ship release notes")
    assert ship_todo["episode_id"] == ep_id
    assert ep["summary"]["todos"][0]["source_todo_ids"] == [c1_tids[0], c2_tids[0]]
    # Member L1 todos must NOT appear
    assert all(x["conv"] not in (c1["id"], c2["id"]) for x in due)

    # 2) Global todos_since, ask.t_todos, ask.t_day, recap.day_data: zero duplication
    since_convs = {c["id"] for c, _, _ in db.todos_since(DAY, "2026-10-21")}
    assert ep_id in since_convs and c1["id"] not in since_convs and c2["id"] not in since_convs

    ask_todos = ask.t_todos(DAY, "2026-10-21")
    assert [x["text"] for x in ask_todos].count("Ship release notes") == 1
    assert all(x["id"] not in (c1["id"], c2["id"]) for x in ask_todos)

    ask_day = ask.t_day(DAY)
    assert sorted(x["id"] for x in ask_day["conversations"]) == sorted([ep_id, c_call["id"]])
    ep_day_entry = next(x for x in ask_day["conversations"] if x["id"] == ep_id)
    assert ep_day_entry["decisions"] == ["Freeze main Friday"]

    recap_idx, _ = recap.day_data(DAY)
    assert sorted(x["id"] for x in recap_idx) == sorted([ep_id, c_call["id"]])

    # 3) Search folds hits from C1 and C2 into 1 Episode card (never 2 member cards)
    found = episodes.search_with_episodes(q="Opening line", with_sound_tags=False)
    ep_cards = [x for x in found if x["id"] == ep_id]
    assert len(ep_cards) == 1
    assert all(x["id"] not in (c1["id"], c2["id"]) for x in found)
    # Unified title search also finds Episode
    found_title = episodes.search_with_episodes(q="Sprint Launch Sync", with_sound_tags=False)
    assert [x["id"] for x in found_title] == [ep_id]

    # 4) User marks "Notify QA team" as done WHILE Episode is active -> must survive unmerge!
    qa_todo = next(x for x in due if x["text"] == "Notify QA team")
    db.mark_todos([qa_todo["id"]], "done")
    assert all(x["text"] != "Notify QA team" for x in db.due_todos(DAY))

    # 5) Unmerge Episode: 100% lossless restoration + preserves BOTH pre-merge AND during-merge marks!
    u1 = episodes.unmerge_episode(ep_id)
    assert u1 is not None and u1["status"] == "unmerged" and u1["already_unmerged"] is False
    assert u1["member_ids"] == [c1["id"], c2["id"]]

    # Original L1 summaries untouched
    assert db.summary(c1["id"])["title"] == "Sprint sync part 1"
    assert db.summary(c2["id"])["title"] == "Sprint sync part 2"

    # Marks preserved: pre_checked_tid (pre-merge) AND c2_tids[1] ("Notify QA team", during-merge) are BOTH still done!
    closed_after = db.closed_todos()
    assert closed_after.get(pre_checked_tid) == "done"
    assert closed_after.get(c2_tids[1]) == "done"

    # Open due todos restored cleanly on original L1s (plus independent call)
    due_after = db.due_todos(DAY)
    assert sorted((x["conv"], x["text"]) for x in due_after) == sorted([
        (c1["id"], "Ship release notes"),
        (c2["id"], "Ship release notes"),
        (c_call["id"], "Pick up package"),
    ])

    # Timeline restores both L1s + independent call (no active Episode card)
    timeline_after = episodes.search_with_episodes(with_sound_tags=False)
    assert [x["id"] for x in timeline_after] == [c2["id"], c_call["id"], c1["id"]]

    # 6) Repeated unmerge is 100% idempotent
    u2 = episodes.unmerge_episode(ep_id)
    assert u2 is not None and u2["status"] == "unmerged" and u2["already_unmerged"] is True

    # 7) Next summary round (even with bumped conversation_revision!) MUST NOT re-merge unmerged segments
    db.bump_kv(f"conversation_revision:{c2['id']}")
    assert episodes.is_pair_locked(c2["id"], [c1["id"]]) is True
    assert c1["id"] not in [u["unit_id"] for u in episodes.find_candidates(c2)]
    re_out = anyio.run(lambda: episodes.evaluate_conversation(c2))
    assert re_out["action"] == "standalone"
    assert db.episodes(status="active") == []


# ==================== 5. OFFLINE BACKFILL CLI (STRICT ALL-THREAD READ-ONLY DRY-RUN) ====================


def test_cli_dry_run_is_strictly_read_only_across_threads_and_apply_persists(tmp_path, monkeypatch):
    """Default CLI dry-run (no --apply) MUST NOT write a single byte or alter WAL/SHM headers on disk,
    even when running across anyio.to_thread workers AND even on a legacy DB without episodes tables."""
    db_path = tmp_path / "legacy.db"
    t = db.open_db(db_path)
    c1 = _seed_conv("c20261020100000", "10:00:00", "10:15:00", summ={"status": "done", "title": "Part 1", "summary": "s1"})
    c2 = _seed_conv("c20261020102500", "10:25:00", "10:40:00", summ={"status": "done", "title": "Part 2", "summary": "s2"})
    c3 = _seed_conv("c20261020105000", "10:50:00", "11:05:00", summ={"status": "done", "title": "Part 3", "summary": "s3"})
    # Drop episodes tables to simulate a pre-migration production DB, switch cleanly to DELETE journal, and chmod 0o444
    with db.tx() as con:
        con.execute("DROP TABLE episode_members")
        con.execute("DROP TABLE episodes")
    db.conn().execute("PRAGMA wal_checkpoint(TRUNCATE)")
    db.conn().execute("PRAGMA journal_mode=DELETE")
    db.close_thread()
    db_path.chmod(0o444)

    before_files = sorted(p.name for p in tmp_path.iterdir())
    assert before_files == ["legacy.db"]
    before_bytes = db_path.read_bytes()

    monkeypatch.setenv("LLM_BASE_URL", "http://127.0.0.1:1")
    monkeypatch.setenv("LLM_API_KEY", "test-key")
    monkeypatch.setenv("LLM_MODEL", "mock-model")

    worker_readonly_verified = False
    orig_find = episodes.find_candidates

    def spy_find_candidates(conv, **kw):
        nonlocal worker_readonly_verified
        # Runs inside anyio.to_thread worker thread: any DB write MUST fail readonly!
        if not worker_readonly_verified:
            with pytest.raises(sqlite3.OperationalError, match="readonly"):
                db.conn().execute("CREATE TABLE should_fail (x INT)")
            worker_readonly_verified = True
        return orig_find(conv, **kw)

    async def fake_complete(msgs, timeout=120, kind="episode_judge"):
        if kind == "episode_judge":
            # Chain C2 onto C1, then C3 onto simulated Episode e20261020100000!
            user_txt = msgs[1]["content"]
            target = "e20261020100000" if "e20261020100000" in user_txt else c1["id"]
            return {"same_session": True, "target_id": target, "interruption_kind": "brief_absence",
                    "confidence": 0.92, "reason": "Continued session"}, {"model": "mock-model"}
        return {"title": "Three-part Session", "summary": "Stitched 3 segments", "tags": ["work"],
                "topics": [], "people": [], "ai_requests": [], "todos": [], "decisions": []}, {"model": "mock-model"}

    async def fake_faithful(msgs, res, raw, text, kind):
        return res, raw

    monkeypatch.setattr(episodes, "find_candidates", spy_find_candidates)
    monkeypatch.setattr(model_client, "complete", fake_complete)
    monkeypatch.setattr(summary, "faithful", fake_faithful)

    # Dry-run CLI (default: no --apply)
    dry_res = episodes.main(["--since", DAY, "--until", DAY, "--db", str(db_path), "--json"])
    assert worker_readonly_verified is True
    assert sorted(p.name for p in tmp_path.iterdir()) == before_files, "dry-run must not create -wal/-shm sidecars"
    assert db_path.read_bytes() == before_bytes, "dry-run CLI must keep SQLite file byte-identical on disk"

    actions = {r["id"]: r["action"] for r in dry_res}
    assert actions[c1["id"]] == "standalone"
    assert actions[c2["id"]] == "would_create"
    assert actions[c3["id"]] == "would_append"
    c3_item = next(r for r in dry_res if r["id"] == c3["id"])
    assert c3_item["member_ids"] == [c1["id"], c2["id"], c3["id"]]

    # Verify zero calls rows written during dry-run
    ro = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    assert ro.execute("SELECT count(*) FROM calls").fetchone()[0] == 0
    ro.close()

    # Restore write mode and verify explicit --apply persists the 3-member Episode cleanly
    monkeypatch.setattr(episodes, "find_candidates", orig_find)
    db_path.chmod(0o644)
    apply_res = episodes.main(["--since", DAY, "--until", DAY, "--db", str(db_path), "--apply", "--json"])
    assert any(r["action"] == "appended" for r in apply_res)
    db.open_db(db_path)
    tenant.T().episodes = True
    eps = db.episodes(status="active")
    assert len(eps) == 1
    assert eps[0]["member_ids"] == [c1["id"], c2["id"], c3["id"]]
    assert eps[0]["member_count"] == 3
    db.close_thread()


# ==================== 6. HTTP API CONTRACT, PAGINATION & PERSON PAGE ====================


def test_http_api_episode_detail_pagination_and_unmerge(ep_tenant):
    """Verify exact cursor pagination on /api/search with folded Episodes, GET /api/episode/{id},
    POST /api/episode/{id}/unmerge, and GET /api/person/{name} deduplication."""
    c1 = _seed_conv("c20261020090000", "09:00:00", "09:15:00", summ={
        "status": "done", "title": "Early talk", "summary": "e0",
        "todos": [{"owner": "我", "to": "Alex", "text": "Dup task", "due": "today", "due_date": DAY}],
    })
    c2 = _seed_conv("c20261020092500", "09:25:00", "09:40:00", summ={
        "status": "done", "title": "Early talk resumed", "summary": "e1",
        "todos": [{"owner": "我", "to": "Alex", "text": "Dup task", "due": "today", "due_date": DAY}],
    })
    c3 = _seed_conv("c20261020110000", "11:00:00", "11:15:00", summ={"status": "done", "title": "Lunch plan", "summary": "l1"})
    c4 = _seed_conv("c20261020130000", "13:00:00", "13:15:00", summ={"status": "done", "title": "Afternoon chat", "summary": "a1"})

    db.put_episode(
        {
            "id": "e20261020090000", "device": DEV,
            "start": c1["start"], "end": c2["end"],
            "participants": ["我", "Alex"], "speech_s": 360.0, "sentences": 4,
            "summary": {
                "conversation": "e20261020090000", "status": "done",
                "title": "Unified Early Talk", "summary": "Combined talk",
                "tags": ["planning"],
                "todos": [{"owner": "我", "to": "Alex", "text": "Dup task", "due": "today", "due_date": DAY,
                           "source_conv": c1["id"], "source_todo_ids": [db.todo_ids(c1["id"], db.summary(c1["id"])["todos"])[0]]}],
            },
            "cut_markers": [{"kind": "silence_gap", "after_conv": c1["id"], "before_conv": c2["id"],
                             "from": c1["end"], "to": c2["start"], "duration_s": 600, "gap_min": 10}],
        },
        [c1["id"], c2["id"]],
    )

    async def run():
        async with httpx2.AsyncClient(transport=httpx2.ASGITransport(app=server.app), base_url="http://test") as client:
            # Paginate with limit=2: page 1 returns [c4, c3], page 2 returns [e20261020090000] (no premature stop!)
            p1 = (await client.get("/api/search", params={"limit": 2})).json()
            assert [x["id"] for x in p1] == [c4["id"], c3["id"]]
            p2 = (await client.get("/api/search", params={"limit": 2, "before": p1[-1]["start"]})).json()
            assert [x["id"] for x in p2] == ["e20261020090000"]
            assert p2[0]["kind"] == "episode"

            # Person page deduplicates member L1 todos
            person_res = (await client.get("/api/person/Alex")).json()
            assert [x["text"] for x in person_res["mine"]] == ["Dup task"]
            assert person_res["mine"][0]["episode_id"] == "e20261020090000"

            # Episode detail payload
            det = (await client.get("/api/episode/e20261020090000")).json()
            assert det["id"] == "e20261020090000"
            assert det["member_ids"] == [c1["id"], c2["id"]]
            assert len(det["segments"]) == 2
            assert len(det["rows"]) == 4
            assert det["cut_markers"][0]["kind"] == "silence_gap"

            # Unmerge via HTTP API (and idempotent second POST)
            u1 = (await client.post("/api/episode/e20261020090000/unmerge")).json()
            assert u1["status"] == "unmerged" and u1["already_unmerged"] is False
            u2 = (await client.post("/api/episode/e20261020090000/unmerge")).json()
            assert u2["status"] == "unmerged" and u2["already_unmerged"] is True

            # After unmerge, /api/search returns all 4 standalone L1 conversations
            after_all = (await client.get("/api/search", params={"limit": 10})).json()
            assert [x["id"] for x in after_all] == [c4["id"], c3["id"], c2["id"], c1["id"]]

    anyio.run(run)


def test_summarize_loop_strict_serial_l1_curator_then_l2(ep_tenant, monkeypatch):
    """End-to-end concurrent summarize_loop test: 2 L1 segments finish summarizing out-of-order across 4 workers;
    L2 Episode is only created after BOTH reach status='done' and pass Curator."""
    c1 = _seed_conv("c20261020150000", "15:00:00", "15:15:00", summ={"status": "pending"})
    c2 = _seed_conv("c20261020152500", "15:25:00", "15:40:00", summ={"status": "pending"})

    gates = {c1["id"]: anyio.Event(), c2["id"]: anyio.Event()}
    started: list[str] = []
    episode_pushes: list[dict] = []

    async def fake_summarize(c, tags):
        started.append(c["id"])
        await gates[c["id"]].wait()
        return {
            "conversation": c["id"],
            "status": "done",
            "prompt_version": summary.PROMPT_VERSION,
            "title": f"Part {c['id'][-4:]}",
            "summary": f"Summary {c['id']}",
            "todos": [],
            "decisions": [],
            "topics": [],
            "people": [],
            "tags": ["sync"],
            "ai_requests": [],
        }

    async def fake_complete(msgs, timeout=120, kind="episode_judge"):
        if kind == "episode_judge":
            return {"same_session": True, "target_id": c1["id"], "interruption_kind": "brief_absence",
                    "confidence": 0.93, "reason": "Resumed after 10 min pause"}, {"model": "m"}
        return {"title": "Unified Afternoon Sync", "summary": "Stitched sync", "tags": ["sync"],
                "topics": [], "people": [], "ai_requests": [], "todos": [], "decisions": []}, {"model": "m"}

    async def fake_faithful(msgs, res, raw, text, kind):
        return res, raw

    async def fake_broadcast(msg):
        if msg.get("type") == "episode":
            episode_pushes.append(msg)

    monkeypatch.setattr(summaries, "summarize", fake_summarize)
    monkeypatch.setattr(people_analysis, "name_hints", lambda *a, **kw: anyio.sleep(0))
    monkeypatch.setattr(todo_analysis, "resolve_todos", lambda *a, **kw: anyio.sleep(0))
    monkeypatch.setattr(summaries.place, "place", lambda *a, **kw: anyio.sleep(0))
    monkeypatch.setattr(model_client, "complete", fake_complete)
    monkeypatch.setattr(summary, "faithful", fake_faithful)
    monkeypatch.setattr(summaries.ws, "broadcast", fake_broadcast)

    async def run():
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tg:
                for _ in range(4):
                    tg.start_soon(summaries.summarize_loop, tg)
                core.queue_summary(c1)
                core.queue_summary(c2)
                await anyio.wait_all_tasks_blocked()
                assert set(started) == {c1["id"], c2["id"]}
                # Release C2 FIRST while C1 is still pending -> MUST NOT create any Episode!
                gates[c2["id"]].set()
                await anyio.wait_all_tasks_blocked()
                assert db.episodes(status="active") == []
                assert episode_pushes == []
                # Now release C1 -> both settled -> Episode is created cleanly!
                gates[c1["id"]].set()
                await anyio.wait_all_tasks_blocked()
                tg.cancel_scope.cancel()

    anyio.run(run)
    eps = db.episodes(status="active")
    assert len(eps) == 1
    assert eps[0]["member_ids"] == [c1["id"], c2["id"]]
    assert eps[0]["summary"]["title"] == "Unified Afternoon Sync"
    assert len(episode_pushes) == 1 and episode_pushes[0]["id"] == eps[0]["id"]


# ==================== 8. ROUND-2 REWORK REGRESSION TESTS (P0-1, P1-1, P1-4, P2) ====================


def test_p0_1_curator_unsplit_and_split_apply_invalidate_episodes(ep_tenant, monkeypatch):
    """P0-1: curator.unsplit_curation(), split.unsplit(), and split.apply() atomically invalidate active Episodes,
    sync Episode todo marks back to L1, avoid writing permanent unmerge locks, and queue WS broadcasts."""
    from alldayrec import split
    from alldayrec import ws

    # --- Case A: curator.unsplit_curation() invalidates active Episode containing curated parts ---
    rows_all = [
        ("u1", f"{DAY}T10:00:00.000", f"{DAY}T10:00:05.000", "我", "Let us start the architecture review"),
        ("u2", f"{DAY}T10:05:00.000", f"{DAY}T10:05:05.000", "Alex", "Agree, we should send the spec"),
        ("u3", f"{DAY}T10:08:00.000", f"{DAY}T10:08:05.000", "我", "Hello courier, please leave the parcel at door"),
        ("u4", f"{DAY}T10:09:00.000", f"{DAY}T10:09:05.000", "S2", "Sure, putting it at the lobby"),
        ("u5", f"{DAY}T10:12:00.000", f"{DAY}T10:12:05.000", "我", "Back to the architecture review now"),
        ("u6", f"{DAY}T10:15:00.000", f"{DAY}T10:15:05.000", "Alex", "Let us finalize the spec checklist"),
    ]
    c_orig = _seed_conv(
        "c20261020100000", "10:00:00", "10:15:00",
        rows=rows_all,
        participants=["我", "Alex", "S2"],
        summ={"status": "done", "title": "Full morning", "summary": "Mixed"},
    )
    parts = split.apply(
        c_orig,
        [f"{DAY}T10:08:00.000", f"{DAY}T10:12:00.000"],
        db.kv(f"conversation_revision:{c_orig['id']}"),
        force=True,
    )
    assert len(parts) == 3
    p1, p_call, p2 = parts
    with db.tx() as t:
        db.put_summary(
            {"conversation": p1["id"], "status": "done", "title": "Arch part 1", "summary": "Start",
             "todos": [{"owner": "我", "text": "Send architecture spec"}]},
            t,
        )
        db.put_summary(
            {"conversation": p_call["id"], "status": "done", "title": "Courier call", "summary": "Parcel"},
            t,
        )
        db.put_summary(
            {"conversation": p2["id"], "status": "done", "title": "Arch part 2", "summary": "Finish",
             "todos": [{"owner": "我", "text": "Send architecture spec"}]},
            t,
        )
        db.add_curation(
            c_orig["id"], DEV, "apply", 1, "extract", [],
            [f"{DAY}T10:08:00.000", f"{DAY}T10:12:00.000"],
            [p["id"] for p in parts],
            [],
            reason="extract courier call",
            model="test",
            c=t,
        )

    p1_tid = db.todo_ids(p1["id"], db.summary(p1["id"])["todos"])[0]
    p2_tid = db.todo_ids(p2["id"], db.summary(p2["id"])["todos"])[0]
    ep_id = "e20261020100000"
    db.put_episode(
        {
            "id": ep_id, "device": DEV, "start": p1["start"], "end": p2["end"],
            "participants": ["我", "Alex"], "speech_s": 240.0, "sentences": 4,
            "summary": {
                "conversation": ep_id, "status": "done", "title": "Unified Arch Review",
                "summary": "Unified",
                "todos": [{"owner": "我", "text": "Send architecture spec", "source_todo_ids": [p1_tid, p2_tid]}],
            },
            "cut_markers": [], "reason": "same session",
        },
        [p1["id"], p2["id"]],
    )
    ep_tid = db.todo_ids(ep_id, db.episode(ep_id)["summary"]["todos"])[0]
    # Directly set an Episode-only mark so we verify invalidate_episodes_for_convs syncs it onto L1 before merge
    with db.tx() as t:
        t.execute("INSERT OR REPLACE INTO todo_marks VALUES (?, ?, ?, ?)", (ep_tid, ep_id, "done", f"{DAY}T10:20:00"))
    marks_now = lambda: {r[0]: r[1] for r in db.conn().execute("SELECT id, mark FROM todo_marks").fetchall()}
    assert marks_now().get(p1_tid) is None

    # Roll back the curation (invokes split.unsplit -> db.invalidate_episodes_for_convs + late_merge.merge)
    merged, gone = curator.unsplit_curation(c_orig["id"])
    assert len(merged) == 1 and len(gone) == 2

    ep_after = db.episode(ep_id)
    assert ep_after["status"] == "unmerged"
    assert ep_after["reason"] == "invalidated_by_l1_mutation"
    # No permanent unmerge lock written by structural invalidation
    assert db.kv(f"episode_unmerged_lock:{p1['id']}") is None
    assert db.kv(f"episode_unmerged_lock:{p2['id']}") is None
    # Episode mark was synced to L1 before merge, so merged conversation retains the mark
    assert marks_now().get(db.resolve_todo(p1_tid)) == "done"

    # WS broadcast drains queued episode_unmerged event
    pushed: list[dict] = []

    async def fake_broadcast(msg):
        pushed.append(msg)

    monkeypatch.setattr(ws, "broadcast", fake_broadcast)
    anyio.run(episodes.broadcast_invalidated)
    assert any(m.get("type") == "episode_unmerged" and m.get("id") == ep_id for m in pushed)

    # episode_detail on an unmerged episode whose members were merged into one alias must not duplicate rows
    detail = episodes.episode_detail(ep_id)
    assert detail is not None
    assert len(detail["segments"]) == 1
    assert len({r["id"] for r in detail["rows"]}) == len(detail["rows"])

    # --- Case B: split.apply() invalidates active Episode without writing permanent lock ---
    c_a = _seed_conv(
        "c20261020140000", "14:00:00", "14:10:00",
        summ={"status": "done", "title": "Afternoon A", "summary": "Part A"},
    )
    c_b = _seed_conv(
        "c20261020142000", "14:20:00", "14:35:00",
        rows=[
            ("sb1", f"{DAY}T14:20:00.000", f"{DAY}T14:20:05.000", "我", "Continue topic A"),
            ("sb2", f"{DAY}T14:25:00.000", f"{DAY}T14:25:05.000", "Alex", "Wrap topic A"),
            ("sb3", f"{DAY}T14:30:00.000", f"{DAY}T14:30:05.000", "我", "Switch to brand new topic B"),
            ("sb4", f"{DAY}T14:35:00.000", f"{DAY}T14:35:05.000", "Alex", "Agreed on topic B"),
        ],
        summ={"status": "done", "title": "Afternoon B", "summary": "Part B"},
    )
    ep2_id = "e20261020140000"
    db.put_episode(
        {
            "id": ep2_id, "device": DEV, "start": c_a["start"], "end": c_b["end"],
            "participants": ["我", "Alex"], "speech_s": 300.0, "sentences": 6,
            "summary": {"conversation": ep2_id, "status": "done", "title": "Afternoon Combined", "summary": "Combined"},
            "cut_markers": [], "reason": "same session",
        },
        [c_a["id"], c_b["id"]],
    )
    split_parts = split.apply(
        c_b,
        [f"{DAY}T14:30:00.000"],
        db.kv(f"conversation_revision:{c_b['id']}"),
        force=True,
    )
    assert len(split_parts) == 2
    assert db.episode(ep2_id)["status"] == "unmerged"
    assert db.episode(ep2_id)["reason"] == "invalidated_by_l1_mutation"
    assert not episodes.is_pair_locked(c_a["id"], [split_parts[0]["id"]])


def test_p0_1_late_merge_attach_invalidates_active_episode(ep_tenant):
    """P0-1: late_merge.attach() touching a member L1 atomically invalidates its active Episode."""
    from alldayrec import late_merge

    c1 = _seed_conv(
        "c20261020160000", "16:00:00", "16:10:00",
        rows=[
            ("lm1", f"{DAY}T16:00:00.000", f"{DAY}T16:00:05.000", "我", "Initial design talk"),
            ("lm2", f"{DAY}T16:10:00.000", f"{DAY}T16:10:05.000", "Alex", "Sounds good"),
        ],
        summ={"status": "done", "title": "Design part 1", "summary": "p1"},
    )
    c2 = _seed_conv(
        "c20261020162500", "16:25:00", "16:35:00",
        rows=[
            ("lm3", f"{DAY}T16:25:00.000", f"{DAY}T16:25:05.000", "我", "Back to design talk"),
            ("lm4", f"{DAY}T16:35:00.000", f"{DAY}T16:35:05.000", "Alex", "Finalized"),
        ],
        summ={"status": "done", "title": "Design part 2", "summary": "p2"},
    )
    ep_id = "e20261020160000"
    db.put_episode(
        {
            "id": ep_id, "device": DEV, "start": c1["start"], "end": c2["end"],
            "participants": ["我", "Alex"], "speech_s": 300.0, "sentences": 4,
            "summary": {"conversation": ep_id, "status": "done", "title": "Design Unified", "summary": "Unified"},
            "cut_markers": [], "reason": "same session",
        },
        [c1["id"], c2["id"]],
    )
    s_ms = round(dt.datetime.fromisoformat(f"{DAY}T16:05:00.000").timestamp() * 1000)
    e_ms = round(dt.datetime.fromisoformat(f"{DAY}T16:08:00.000").timestamp() * 1000)
    ranges_json = json.dumps([[s_ms, e_ms]])
    with db.tx() as t:
        t.execute(
            "INSERT INTO late_spans (device, start_ms, end_ms, first_ms, last_ms, status, tries, ranges)"
            " VALUES (?, ?, ?, ?, ?, 'processing', 1, ?)",
            (DEV, s_ms, e_ms, s_ms, e_ms, ranges_json),
        )
        span_row = dict(t.execute("SELECT * FROM late_spans WHERE id = last_insert_rowid()").fetchone())

    late_rows = [
        {"id": "lm-late-1", "start": f"{DAY}T16:06:00.000", "end": f"{DAY}T16:06:05.000",
         "speaker": "我", "text": "Late uploaded clarification inside c1", "source": DEV},
    ]
    changed, removed = late_merge.attach(span_row, late_rows, {}, {})
    assert any(c["id"] == c1["id"] for c in changed)
    assert db.episode(ep_id)["status"] == "unmerged"
    assert db.episode(ep_id)["reason"] == "invalidated_by_l1_mutation"
    assert any(item["id"] == ep_id for item in ep_tenant.invalidated_episodes)
    assert not episodes.is_pair_locked(c1["id"], [c2["id"]])


def test_p1_1_ask_episode_tools_sources_and_7day_dedup(ep_tenant):
    """P1-1: ask.py supports e... Episode IDs in t_conversation/t_window/sources and folds active Episodes in system()."""
    today = dt.date.today().isoformat()
    c1 = _seed_conv(
        f"c{today.replace('-', '')}100000", "10:00:00", "10:12:00",
        day=today,
        rows=[
            ("a1", f"{today}T10:00:00.000", f"{today}T10:00:05.000", "我", "We need to finalize the Q4 budget"),
            ("a2", f"{today}T10:12:00.000", f"{today}T10:12:05.000", "Alex", "Let me grab a quick phone call"),
        ],
        summ={
            "status": "done", "title": "Raw Part 1 Budget", "summary": "Raw p1",
            "todos": [{"owner": "我", "text": "Raw L1 duplicate budget todo"}],
        },
    )
    c2 = _seed_conv(
        f"c{today.replace('-', '')}102500", "10:25:00", "10:38:00",
        day=today,
        rows=[
            ("a3", f"{today}T10:25:00.000", f"{today}T10:25:05.000", "我", "Resuming Q4 budget now"),
            ("a4", f"{today}T10:38:00.000", f"{today}T10:38:05.000", "Alex", "Approved the budget numbers"),
        ],
        summ={
            "status": "done", "title": "Raw Part 2 Budget", "summary": "Raw p2",
            "todos": [{"owner": "我", "text": "Raw L1 duplicate budget todo"}],
        },
    )
    ep_id = f"e{today.replace('-', '')}100000"
    db.put_episode(
        {
            "id": ep_id, "device": DEV, "start": c1["start"], "end": c2["end"],
            "participants": ["我", "Alex"], "speech_s": 360.0, "sentences": 4,
            "summary": {
                "conversation": ep_id, "status": "done",
                "title": "Unified Q4 Budget Review",
                "summary": "Completed budget review after brief interruption",
                "todos": [{"owner": "我", "text": "Send final Q4 budget deck"}],
            },
            "cut_markers": [], "reason": "same session",
        },
        [c1["id"], c2["id"]],
    )

    # 7-day system digest folds member L1s into the Episode card (no duplicate raw L1 todos/titles)
    sys_prompt = ask.system(dt.datetime.now())
    assert ep_id in sys_prompt
    assert "Unified Q4 Budget Review" in sys_prompt
    assert "Send final Q4 budget deck" in sys_prompt
    assert "Raw L1 duplicate budget todo" not in sys_prompt
    assert "Raw Part 1 Budget" not in sys_prompt

    # t_conversation supports e... Episode ID and returns stitched member lines
    conv_res = ask.t_conversation(ep_id)
    assert conv_res["id"] == ep_id
    assert conv_res["title"] == "Unified Q4 Budget Review"
    transcript_txt = conv_res.get("transcript") or ""
    assert "We need to finalize the Q4 budget" in transcript_txt
    assert "Approved the budget numbers" in transcript_txt

    # t_window supports e... Episode ID
    win_res = ask.t_window(ep_id, at=f"{today}T10:25:00.000", before=4, after=4)
    assert isinstance(win_res, str) and "Resuming Q4 budget now" in win_res

    # sources() parses both [ep_id HH:MM:SS] and plain ep_id references
    srcs = ask.sources(f"我们在 [{ep_id} 10:25:00] 确认了预算，详见 {ep_id}。")
    assert len(srcs) == 2
    assert srcs[0]["id"] == ep_id and srcs[0]["kind"] == "episode"
    assert srcs[0]["at"] == f"{today}T10:25:00.000"
    assert srcs[0]["title"] == "Unified Q4 Budget Review"
    assert srcs[1]["id"] == ep_id and srcs[1]["kind"] == "episode"


def test_p1_4_bidirectional_todo_marks_and_unmerge_overwrite(ep_tenant):
    """P1-4: db.mark_todos syncs L1 -> active Episode when mapped sources agree, and unmerge_episode overwrites L1."""
    c1 = _seed_conv(
        "c20261020110000", "11:00:00", "11:10:00",
        summ={"status": "done", "title": "P1", "summary": "p1",
              "todos": [{"owner": "我", "text": "Prepare release notes"}]},
    )
    c2 = _seed_conv(
        "c20261020112000", "11:20:00", "11:30:00",
        summ={"status": "done", "title": "P2", "summary": "p2",
              "todos": [{"owner": "我", "text": "Prepare release notes"}]},
    )
    t1 = db.todo_ids(c1["id"], db.summary(c1["id"])["todos"])[0]
    t2 = db.todo_ids(c2["id"], db.summary(c2["id"])["todos"])[0]
    ep_id = "e20261020110000"
    db.put_episode(
        {
            "id": ep_id, "device": DEV, "start": c1["start"], "end": c2["end"],
            "participants": ["我", "Alex"], "speech_s": 240.0, "sentences": 4,
            "summary": {
                "conversation": ep_id, "status": "done", "title": "Release Sync", "summary": "Unified",
                "todos": [{"owner": "我", "text": "Prepare release notes", "source_todo_ids": [t1, t2]}],
            },
            "cut_markers": [], "reason": "same session",
        },
        [c1["id"], c2["id"]],
    )
    ep_tid = db.todo_ids(ep_id, db.episode(ep_id)["summary"]["todos"])[0]

    marks_now = lambda: {r[0]: r[1] for r in db.conn().execute("SELECT id, mark FROM todo_marks").fetchall()}

    # Marking only t1 does NOT yet mark ep_tid because t2 is unmarked
    db.mark_todos([t1], "done")
    assert marks_now().get(ep_tid) is None

    # Marking t2 too brings both sources to "done" -> ep_tid syncs to "done"
    db.mark_todos([t2], "done")
    assert marks_now().get(ep_tid) == "done"

    # Partial unmark on t1 alone immediately clears ep_tid (divergent states {None, "done"})
    db.mark_todos([t1], None)
    assert marks_now().get(ep_tid) is None
    assert marks_now().get(t1) is None
    assert marks_now().get(t2) == "done"

    # Subsequent unmerge_episode must NOT resurrect the cleared t1 mark
    res_partial = episodes.unmerge_episode(ep_id)
    assert res_partial and res_partial["status"] == "unmerged"
    assert marks_now().get(t1) is None
    assert marks_now().get(t2) == "done"

    # Verify conflicting L1 marks clear ep_tid and unmerge_episode fallback sync overwrites via INSERT OR REPLACE
    c3 = _seed_conv(
        "c20261020120000", "12:00:00", "12:10:00",
        summ={"status": "done", "title": "P3", "summary": "p3",
              "todos": [{"owner": "我", "text": "Ship changelog"}]},
    )
    c4 = _seed_conv(
        "c20261020122000", "12:20:00", "12:30:00",
        summ={"status": "done", "title": "P4", "summary": "p4",
              "todos": [{"owner": "我", "text": "Ship changelog"}]},
    )
    t3 = db.todo_ids(c3["id"], db.summary(c3["id"])["todos"])[0]
    t4 = db.todo_ids(c4["id"], db.summary(c4["id"])["todos"])[0]
    ep2_id = "e20261020120000"
    db.put_episode(
        {
            "id": ep2_id, "device": DEV, "start": c3["start"], "end": c4["end"],
            "participants": ["我", "Alex"], "speech_s": 240.0, "sentences": 4,
            "summary": {
                "conversation": ep2_id, "status": "done", "title": "Changelog Sync", "summary": "Unified",
                "todos": [{"owner": "我", "text": "Ship changelog", "source_todo_ids": [t3, t4]}],
            },
            "cut_markers": [], "reason": "same session",
        },
        [c3["id"], c4["id"]],
    )
    ep2_tid = db.todo_ids(ep2_id, db.episode(ep2_id)["summary"]["todos"])[0]
    db.mark_todos([t3, t4], "done")
    assert marks_now().get(ep2_tid) == "done"
    db.mark_todos([t3], "wrong")
    assert marks_now().get(ep2_tid) is None

    with db.tx() as t:
        t.execute("INSERT OR REPLACE INTO todo_marks VALUES (?, ?, ?, ?)", (t3, c3["id"], "done", f"{DAY}T12:35:00"))
        t.execute("INSERT OR REPLACE INTO todo_marks VALUES (?, ?, ?, ?)", (ep2_tid, ep2_id, "wrong", f"{DAY}T12:36:00"))
    res = episodes.unmerge_episode(ep2_id)
    assert res and res["status"] == "unmerged"
    assert marks_now().get(t3) == "wrong"
    assert marks_now().get(t4) == "wrong"


def test_p2_judge_non_dict_and_mixed_interruption_silence_gap(ep_tenant, monkeypatch):
    """P2: non-dict judge LLM output fails closed cleanly; mixed interruption + silence measures real silent stretch."""
    c1 = _seed_conv("c20261020090000", "09:00:00", "09:10:00", summ={"status": "done", "title": "Part 1", "summary": "s1"})
    c_call = _seed_conv("c20261020091200", "09:12:00", "09:14:00", summ={"status": "done", "title": "Short call", "summary": "call"})
    c2 = _seed_conv("c20261020093000", "09:30:00", "09:40:00", summ={"status": "done", "title": "Part 2", "summary": "s2"})

    # 1. Mixed interruption (09:12-09:14) + 16-min silence (09:14-09:30): silence_gap must measure 09:14->09:30 (960s)
    markers = episodes.build_cut_markers([c1, c2], [c1, c_call, c2])
    kinds = [m["kind"] for m in markers]
    assert kinds == ["interruption", "silence_gap"]
    assert markers[0]["conv_id"] == c_call["id"]
    assert markers[1]["from"] == c_call["end"]
    assert markers[1]["to"] == c2["start"]
    assert markers[1]["duration_s"] == 960
    assert markers[1]["gap_min"] == 16

    # 2. Non-dict LLM reply in judge_continuation fails closed without raising
    async def fake_complete(*args, **kwargs):
        return ["not", "a", "dict"], {"model": "test"}

    monkeypatch.setattr(model_client, "complete", fake_complete)
    cands = episodes.find_candidates(c2, day_convs=[c1, c_call, c2])
    assert len(cands) >= 1
    verdict, _raw = anyio.run(episodes.judge_continuation, c2, cands, [c1, c_call, c2])
    assert verdict["same_session"] is False
    assert verdict["target_id"] is None




def _handoff_pair(*, device="rec-next", day="2026-10-21", previous_status="done", resume="继续讨论展厅灯光的色温"):
    old = _seed_conv("c20261020233000", "23:30:00", "23:40:00",
                     rows=[("old-sid", DAY + "T23:39:00.000", DAY + "T23:39:09.000", "S1", "展厅灯光的色温还没定")],
                     summ={"status": previous_status, "title": "展厅"})
    clock = "00:01:00" if day != DAY else "23:41:00"
    new = _seed_conv("c-next", clock, "00:10:00" if day != DAY else "23:52:00", day=day, device=device,
                     rows=[("new-sid", day + "T" + clock + ".000", day + "T" + clock + ".900", "S1", resume)],
                     summ={"status": "done", "title": "展厅"})
    return old, new


def _handoff_judge(monkeypatch, old, **changes):
    calls = []

    async def complete(msgs, timeout=120, kind="episode_judge"):
        calls.append(kind)
        if kind == "episode_judge":
            reply = {"same_session": True, "target_id": old["id"], "interruption_kind": "brief_absence",
                     "confidence": 0.91, "reason": "接着讨论色温",
                     "previous_quote": "展厅灯光的色温还没定", "resumed_quote": "继续讨论展厅灯光的色温"}
            return {**reply, **changes}, {"model": "fake"}
        assert kind == "episode_summary"
        return {"title": "灯光", "summary": "讨论色温", "todos": [], "decisions": []}, {"model": "fake"}

    monkeypatch.setattr(model_client, "complete", complete)
    return calls


@pytest.mark.parametrize(("device", "day"), [(DEV, "2026-10-21"), ("rec-next", DAY), ("rec-next", "2026-10-21")])
def test_handoff_requires_grounded_links_and_keeps_each_source(ep_tenant, monkeypatch, device, day):
    old, new = _handoff_pair(device=device, day=day, previous_status="pending")
    calls = _handoff_judge(monkeypatch, old)
    assert anyio.run(episodes.evaluate_conversation, new)["action"] == "not_settled"
    assert not calls
    db.put_summary({"conversation": old["id"], "prompt_version": summary.PROMPT_VERSION, "status": "done"})
    # The earlier member finishes last, and must wake the next device/day.
    anyio.run(episodes.evaluate_settled_after_summary, old)
    assert calls == ["episode_judge", "episode_summary"]
    ep, = db.episodes()
    detail = episodes.episode_detail(ep["id"])
    assert detail["device"] == (DEV if device == DEV else None)
    for field in ("members", "segments"):
        assert [m["device"] for m in detail[field]] == [DEV, device]
    assert [(r["conv_id"], r["source"]) for r in detail["rows"]] == [(old["id"], DEV), (new["id"], device)]
    link, = detail["summary"]["continuations"]
    for key, conv, sid in (("previous", old, "old-sid"), ("resumed", new, "new-sid")):
        evidence = link[key]
        row, = core.conversation_rows(conv)
        assert evidence == {"conv_id": conv["id"], "sentence_id": sid, "at": row["start"], "quote": row["text"]}
    assert episodes.search_with_episodes(device=device)[0]["id"] == ep["id"]
    assert episodes.search_with_episodes(device=DEV)[0]["id"] == ep["id"]
    assert episodes.search_with_episodes(device="unrelated") == []
    if day != DAY:
        assert [c["id"] for c in ask.t_day(DAY)["conversations"]] == [ep["id"]]
        assert ask.t_day(day)["conversations"] == []
        hit, = episodes.search_with_episodes("继续讨论", after=day, device=device, exact=True)
        assert hit["id"] == ep["id"]
        assert hit["hits"][0]["id"] == "new-sid"
    ep_tenant.episodes = False
    assert [c["id"] for c in episodes.fold_day_conversations([old, new])] == [old["id"], new["id"]]
    ep_tenant.episodes = True
    episodes.unmerge_episode(ep["id"])
    assert not episodes.find_candidates(new)
    assert [c["id"] for c in episodes.fold_day_conversations([old, new])] == [old["id"], new["id"]]


@pytest.mark.parametrize("change", [{"previous_quote": None}, {"resumed_quote": "继续讨论编造的内容"},
                                    {"confidence": float("nan")}, {"confidence": True}, {"resumed_quote": "展厅灯光的色温"}])
def test_handoff_drops_unverified_or_topic_only_join(ep_tenant, monkeypatch, change):
    old, new = _handoff_pair()
    calls = _handoff_judge(monkeypatch, old, **change)
    assert anyio.run(episodes.evaluate_conversation, new)["action"] == "standalone"
    assert calls == ["episode_judge"] and db.episodes() == []


def test_simultaneous_recorders_are_not_episode_candidates(ep_tenant, monkeypatch):
    old = _seed_conv("c-first", "10:00:00", "10:10:01", summ={"status": "done"})
    new = _seed_conv("c-other", "10:10:00", "10:20:00", device="other", summ={"status": "done"})
    calls = _handoff_judge(monkeypatch, old)
    assert anyio.run(episodes.evaluate_conversation, new)["action"] == "standalone"
    assert not calls


def test_ask_todos_filters_cross_midnight_episode_by_evidence_clock(ep_tenant, monkeypatch):
    old, new = _handoff_pair()
    _handoff_judge(monkeypatch, old)
    ep = anyio.run(episodes.evaluate_conversation, new)["episode"]
    ep["summary"]["todos"] = [
        {"text": "查看样片", "owner": "我", "at": DAY + "T23:39:00.000"},
        {"text": "选个色温", "owner": "我", "at": "2026-10-21T00:01:00.000"},
    ]
    db.put_episode(ep, ep["member_ids"])
    one, = ask.t_todos(DAY, "2026-10-21")
    two, = ask.t_todos("2026-10-21", "2026-10-22")
    assert one["text"] == "查看样片" and one["date"] == DAY + "T23:39"
    assert two["text"] == "选个色温" and two["date"] == "2026-10-21T00:01"
    assert one["id"] == two["id"] == ep["id"]
    assert not ask.t_todos("2026-10-21", "2026-10-22", "S1")
    assert ask.t_todos(DAY, "2026-10-22") == [one, two]


def test_handoff_does_not_accept_revision_changed_during_judgement(ep_tenant, monkeypatch):
    old, new = _handoff_pair()
    _handoff_judge(monkeypatch, old)
    complete = model_client.complete

    async def changed(*args, **kwargs):
        if kwargs.get("kind") == "episode_judge":
            db.put_kv(f"conversation_revision:{old['id']}", 1)
        return await complete(*args, **kwargs)

    monkeypatch.setattr(model_client, "complete", changed)
    assert anyio.run(episodes.evaluate_conversation, new)["action"] == "stale"
    assert not db.episodes() and db.kv(f"episode_checked:{new['id']}") is None


def test_resume_cue_cannot_join_unrelated_discussions(ep_tenant, monkeypatch):
    old, new = _handoff_pair(resume="继续商量公园绿化方案")
    calls = _handoff_judge(monkeypatch, old, resumed_quote="继续商量公园绿化方案")
    assert anyio.run(episodes.evaluate_conversation, new)["action"] == "standalone"
    assert calls == ["episode_judge"] and not db.episodes()


@pytest.mark.parametrize("refs", [[], ["#1", "#2"], ["#2"]])
@pytest.mark.parametrize("different", [
    {"to": "甲", "quote": "稿件发给甲"},
    {"owner": "甲"},
    {"text": "发送稿件初稿"},
    {"text": "发送稿件并验收"},
    {"project": "黄桥"},
])
def test_episode_done_does_not_mark_another_delivery(ep_tenant, monkeypatch, refs, different):
    task = {"owner": "我", "to": "乙", "text": "发送稿件", "quote": "稿件发给乙"}
    first = {**task, **different}
    _, new, episode, ids = _commit_delivery(monkeypatch, [first], [task], {**task, "source_refs": refs})
    assert episode["source_conv"] == new["id"]
    assert episode["source_todo_ids"] == [ids[1]]
    db.mark_todos([episode["id"]], "done")
    assert db.closed_todos().get(ids[0]) is None
    assert db.closed_todos()[ids[1]] == "done"
    episodes.unmerge_episode("e-delivery")
    assert db.closed_todos().get(ids[0]) is None
    assert db.closed_todos()[ids[1]] == "done"


def _commit_delivery(monkeypatch, first, second, combined, *, mark=None):
    def seed(cid, device, clock, end, items):
        at = f"{DAY}T{clock}.000"
        return _seed_conv(cid, clock, end, device=device,
                          rows=[(cid + "-line", at, at[:-3] + "900", "我", items[0]["quote"])],
                          summ={"status": "done", "todos": [dict(item, at=at) for item in items]})

    old = seed("c-old", DEV, "10:00:00", "10:15:00", first)
    new = seed("c-new", "other", "10:40:00", "10:50:00", second)
    ids = [tid for c in (old, new) for tid in db.todo_ids(c["id"], db.summary(c["id"])["todos"])]
    if mark:
        db.mark_todos([ids[0]], mark)

    async def complete(msgs, timeout, kind):
        assert kind == "episode_summary"
        return {"title": "稿件", "todos": [{"at": "10:40:00", **combined}]}, {"model": "fake"}

    monkeypatch.setattr(model_client, "complete", complete)
    result, _ = anyio.run(episodes.resummarize_episode, "e-delivery", [old, new], [])
    ep = episodes.commit_episode("e-delivery", [old, new], {}, result, [], "续接", "fake")
    todo, = ep["summary"]["todos"]
    return old, new, todo, ids


@pytest.mark.parametrize("role", [{"owner": "S1"}, {"to": "S1"}, {"owner": "未知"}, {"to": "S?"}])
def test_episode_anon_roles_are_local_even_with_explicit_refs(ep_tenant, monkeypatch, role):
    task = {"owner": "我", "to": "乙", "text": "发送稿件", "quote": "交付稿件", **role}
    _, _, todo, ids = _commit_delivery(monkeypatch, [task], [task], dict(task, source_refs=["#1", "#2"]), mark="wrong")
    assert todo["source_todo_ids"] == [ids[1]]
    db.mark_todos([todo["id"]], "done")
    episodes.unmerge_episode("e-delivery")
    assert [db.closed_todos().get(t) for t in ids] == ["wrong", "done"]


@pytest.mark.parametrize("change", [
    {"source_refs": ["#1"]}, {"source_refs": ["#999"]}, {"source_refs": "#2"},
    {"quote": "稿件发给甲"}, {"text": "发送稿件并验收"}, {"owner": "甲"}, {"to": "甲"},
])
def test_bad_episode_reference_cannot_inject_a_direct_mark_target(ep_tenant, monkeypatch, change):
    task = {"owner": "我", "to": "乙", "text": "发送稿件", "quote": "稿件发给乙"}
    first = dict(task, to="甲", quote="稿件发给甲")
    reply = {**task, "source_refs": ["#2"], "source_todo_ids": [f"c-old:{DAY}T10:00:00.000"], **change}
    _, _, todo, ids = _commit_delivery(monkeypatch, [first], [task], reply, mark="dismiss")
    assert not todo.get("source_todo_ids")
    assert todo["id"] not in db.closed_todos()
    db.mark_todos([todo["id"]], "done")
    episodes.unmerge_episode("e-delivery")
    assert [db.closed_todos().get(t) for t in ids] == ["dismiss", None]


@pytest.mark.parametrize("refs", [[], ["#2"]])
def test_episode_does_not_guess_between_identical_member_actions(ep_tenant, monkeypatch, refs):
    task = {"owner": "我", "to": "乙", "text": "发送稿件", "quote": "稿件发给乙"}
    _, _, todo, ids = _commit_delivery(monkeypatch, [task], [task, task], dict(task, source_refs=refs))
    assert not todo.get("source_todo_ids")
    db.mark_todos([todo["id"]], "wrong")
    episodes.unmerge_episode("e-delivery")
    assert not set(ids).intersection(db.closed_todos())


@pytest.mark.parametrize("first_quote", ["稿件发给甲", "请发初稿给客户", "发定稿并跟进验收"])
def test_delivery_scope_in_quote_rejects_conflicting_explicit_ref(ep_tenant, monkeypatch, first_quote):
    quote = "稿件发给乙" if first_quote.endswith("甲") else "请发定稿给客户"
    task = {"owner": "我", "text": "发送稿件", "quote": quote}
    first = dict(task, quote=first_quote)
    _, _, todo, ids = _commit_delivery(monkeypatch, [first], [task], dict(task, source_refs=["#1", "#2"]))
    assert todo["source_todo_ids"] == [ids[1]]


def test_exact_named_repeat_preserves_both_verified_sources(ep_tenant, monkeypatch):
    task = {"owner": "我", "to": "乙", "text": "发送稿件", "quote": "稿件发给乙"}
    _, _, todo, ids = _commit_delivery(monkeypatch, [task], [task], dict(task, source_refs=["#1", "#2"]))
    assert todo["source_todo_ids"] == ids
    db.mark_todos([todo["id"]], "done")
    episodes.unmerge_episode("e-delivery")
    assert [db.closed_todos().get(t) for t in ids] == ["done", "done"]


def test_pending_redo_with_visible_old_body_holds_back_handoff(ep_tenant, monkeypatch):
    old, new = _handoff_pair()
    calls = _handoff_judge(monkeypatch, old)
    core.queue_summary(old, keep=True)
    assert db.summary(old["id"])["status"] == "done"
    assert anyio.run(episodes.evaluate_conversation, new)["action"] == "not_settled"
    assert not calls and not db.episodes() and db.kv(f"episode_checked:{new['id']}") is None


@pytest.mark.parametrize("kind", ["episode_judge", "episode_summary"])
@pytest.mark.parametrize("finish", [True, False])
def test_member_redone_during_handoff_does_not_join(ep_tenant, monkeypatch, kind, finish):
    from alldayrec import summary_versions
    old, new = _handoff_pair()
    _handoff_judge(monkeypatch, old)
    complete = model_client.complete

    async def change(*args, **kw):
        if kw.get("kind") == kind:
            with db.tx() as t:
                summary_versions.request(t, old["id"], "manual")
                if finish:
                    summary_versions.finish(t, old, None, success=True)
        return await complete(*args, **kw)

    monkeypatch.setattr(model_client, "complete", change)
    assert anyio.run(episodes.evaluate_conversation, new)["action"] == "stale"
    assert not db.episodes() and db.kv(f"episode_checked:{new['id']}") is None


@pytest.mark.parametrize("legacy", [True, False])
def test_resume_after_earlier_redo_fails_without_another_summary_event(ep_tenant, monkeypatch, legacy):
    from alldayrec import summary_subscribers, summary_versions
    old, new = _handoff_pair()
    calls = _handoff_judge(monkeypatch, old)
    key = "summary_cursor:episodes"
    with db.tx() as t:
        if not legacy:
            summary_versions.request(t, old["id"], "closed")
            summary_versions.finish(t, old, None, success=True)
        db.put_kv(key, 0 if legacy else 1, t)
        summary_versions.request(t, old["id"], "manual")
        summary_versions.request(t, new["id"], "closed")
        summary_versions.finish(t, new, None, success=True)
    anyio.run(summary_subscribers.drain, key, episodes.on_summary)
    assert not calls and db.kv(key + ":redo")
    with db.tx() as t:
        summary_versions.finish(t, old, None, success=False)
    anyio.run(summary_subscribers.drain, key, episodes.on_summary)
    assert calls == ["episode_judge", "episode_summary"]
    assert db.episodes()[0]["member_ids"] == [old["id"], new["id"]]
    assert not db.kv(key + ":redo") and db.kv("summary_commit_seq") == (1 if legacy else 2)
