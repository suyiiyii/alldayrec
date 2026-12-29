"""PR-4 tests: physical contacts/voiceprint_vault separation, lossless migration, one-click DELETE /api/voiceprints,
compute.py non-blocking 15s timeout & 60s circuit breaker, 4 Omi contract slots, and VoiceprintPolicyProvider hook."""
import datetime as dt
import json
import sqlite3
import time

import anyio
import httpx2
import numpy as np
import pytest
from fastapi.testclient import TestClient

from alldayrec import bank, compute, core, db, diarist, hints, routes_voices, server, tenant, transcript, voice_learning, voiceprints


def _unit(seed: int, dim: int = 192) -> np.ndarray:
    rng = np.random.default_rng(seed)
    v = rng.normal(size=dim).astype(np.float32)
    return v / np.linalg.norm(v)


def _make_tenant(tmp_path, tid: str = "t1", token: str = "tok1") -> tenant.Tenant:
    d = tmp_path / tid
    d.mkdir(parents=True, exist_ok=True)
    t = tenant.Tenant(tid, token, d, d / "rec", db=d / "live.db")
    tenant.enter(t)
    db.init()
    return t


def _seed_conv(
    cid: str,
    start: dt.datetime,
    rows: list[dict],
    *,
    participants: list[str] | None = None,
    device: str = "mic",
    summary_body: dict | None = None,
):
    conv_start = rows[0]["start"] if rows else start.isoformat(timespec="milliseconds")
    conv_end = rows[-1]["end"] if rows else (start + dt.timedelta(seconds=10)).isoformat(timespec="milliseconds")
    parts = participants if participants is not None else sorted({r["speaker"] for r in rows if r.get("speaker")})
    with db.tx() as c:
        db.insert_sentences(c, [{**r, "source": r.get("source", device)} for r in rows])
        c.execute(
            "INSERT OR REPLACE INTO conversations VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            (
                cid,
                conv_start,
                conv_end,
                json.dumps(parts, ensure_ascii=False),
                sum(db.seconds(r) for r in rows),
                len(rows),
                "live",
                device,
            ),
        )
        if summary_body is not None:
            db.put_summary({"conversation": cid, **summary_body}, c)


# ---------------------------------------------------------------------------
# 1. Physical table separation & lossless backward-compatible migration
# ---------------------------------------------------------------------------

def test_lossless_migration_contacts_and_voiceprint_vault(tmp_path):
    """Pre-PR4 database (without contacts or voiceprint_vault) migrates losslessly:
    - pure-text contacts populated from profiles, aliases, people, conversations (0 biometrics);
    - enrolled rows migrated 1-vote-per-(name, conv) into voiceprint_vault(model_version=redimnet2-b6) as float16;
    - owner-redimnet2.npz migrated into voiceprint_vault(role=owner);
    - re-running db.init() is strictly idempotent."""
    d = tmp_path / "legacy"
    d.mkdir()
    db_path = d / "live.db"
    v_alice_1 = _unit(1)
    v_alice_2 = _unit(2)
    v_owner = _unit(99)
    np.savez(d / "owner-redimnet2.npz", main=v_owner)

    # Create a legacy DB first, then drop contacts & voiceprint_vault to simulate an existing pre-PR4 store
    t = tenant.Tenant("legacy", "", d, d / "rec", db=db_path)
    tenant.enter(t)
    db.init()
    with db.tx() as c:
        c.execute("DROP TABLE voiceprint_vault")
        c.execute("DROP TABLE contacts")
        c.execute("INSERT INTO people VALUES (?, ?, ?)", ("Alice", 3, db.blob(v_alice_1)))
        # Two sentences from same conv c1 -> must collapse to 1 vote for (Alice, c1)
        c.execute("INSERT INTO enrolled VALUES (?, ?, ?, ?, ?)", ("Alice", "c1", 1, 1, db.blob(v_alice_1)))
        c.execute("INSERT INTO enrolled VALUES (?, ?, ?, ?, ?)", ("Alice", "c1", 2, 1, db.blob(v_alice_1)))
        # One sentence from conv c2 -> second vote
        c.execute("INSERT INTO enrolled VALUES (?, ?, ?, ?, ?)", ("Alice", "c2", 3, 1, db.blob(v_alice_2)))
        c.execute("INSERT INTO aliases VALUES (?, ?)", ("A姐", "Alice"))
        c.execute(
            "INSERT INTO profiles VALUES (?, ?)",
            ("Alice", json.dumps({"name": "Alice", "who": "Product lead"}, ensure_ascii=False)),
        )

    # Run migration
    db.init()

    # Check contacts table: pure text, has Alice with alias and profile, 0 biometric columns
    cols = {r[1] for r in db.conn().execute("PRAGMA table_info(contacts)")}
    assert {"id", "name", "aliases", "profile_body"}.issubset(cols)
    assert "embedding_f16" not in cols and "e" not in cols
    alice = db.contact("Alice")
    assert alice is not None
    assert alice["aliases"] == ["A姐"]
    assert alice["profile"]["who"] == "Product lead"

    # Check voiceprint_vault: 2 votes for Alice (c1 collapsed to 1 vote + c2) + 1 owner vote
    other_rows = voiceprints.list_vault("other")
    owner_rows = voiceprints.list_vault("owner")
    assert len(other_rows) == 2
    assert {r["source_conv_id"] for r in other_rows} == {"c1", "c2"}
    assert all(r["model_version"] == "redimnet2-b6" for r in other_rows)
    assert all(r["contact_id"] == alice["id"] for r in other_rows)
    assert len(owner_rows) == 1
    assert owner_rows[0]["name"] == "我"
    assert float(np.dot(owner_rows[0]["embedding"], v_owner)) > 0.999

    # Raw blob is float16 (192 * 2 = 384 bytes)
    raw_len = db.conn().execute("SELECT length(embedding_f16) FROM voiceprint_vault LIMIT 1").fetchone()[0]
    assert raw_len == 192 * 2

    # Idempotency: calling db.init() again creates no duplicate rows
    db.init()
    assert len(voiceprints.list_vault("other")) == 2
    assert len(voiceprints.list_vault("owner")) == 1


# ---------------------------------------------------------------------------
# 2. One-click DELETE /api/voiceprints
# ---------------------------------------------------------------------------

def test_delete_voiceprints_wipes_all_biometrics_preserves_contacts_and_history(tmp_path, monkeypatch):
    """DELETE /api/voiceprints atomically clears voiceprint_vault, voices, apart, seg_emb, enrolled, people,
    people_samples, owner-redimnet2.npz, and local voices.clip files (safely ignoring traversal paths)
    while preserving contacts, profiles, aliases, conversations, sentences, summaries, todos, and name_hints."""
    t = _make_tenant(tmp_path, "wipe", "tok-wipe")
    monkeypatch.setattr(core, "TENANTS", [t])

    now = dt.datetime.now(dt.timezone.utc).replace(microsecond=0)
    cid = "c20261228100000"
    _seed_conv(
        cid,
        now - dt.timedelta(hours=2),
        [
            {
                "id": "s1",
                "start": (now - dt.timedelta(hours=2)).isoformat(timespec="milliseconds"),
                "end": (now - dt.timedelta(hours=2) + dt.timedelta(seconds=5)).isoformat(timespec="milliseconds"),
                "speaker": "Alice",
                "text": "Let us ship PR-4 today.",
            }
        ],
        participants=["Alice", "我"],
        summary_body={"status": "done", "title": "PR-4 Sync", "summary": "Shipped", "todos": [{"who": "我", "task": "Run tests"}]},
    )

    v1 = _unit(10)
    v_me = _unit(20)

    # Seed all 7 biometric tables + files
    clips_dir = t.data / "voices" / "clips"
    clips_dir.mkdir(parents=True, exist_ok=True)
    clip1 = clips_dir / "clip_alice.ogg"
    clip1.write_bytes(b"OggS-test-clip")
    outside_file = t.data / "must_not_delete.txt"
    outside_file.write_text("keep me")

    np.savez(t.data / "owner-redimnet2.npz", main=v_me)
    (t.data / "owner-redimnet2.npz.prev").write_bytes(b"prev")

    dia = diarist.Diarist({"main": v_me}, people={"Alice": v1})
    t.dias.append(dia)
    t.owner = {"main": v_me}

    with db.tx() as c:
        db.ensure_contact(c, "Alice")
        c.execute("INSERT INTO aliases VALUES (?, ?)", ("阿丽", "Alice"))
        db.sync_contact_aliases(c, "Alice")
        c.execute("INSERT INTO profiles VALUES (?, ?)", ("Alice", json.dumps({"name": "Alice", "who": "Engineer"})))
        db.ensure_contact(c, "Alice", profile_body=json.dumps({"name": "Alice", "who": "Engineer"}))
        c.execute("INSERT INTO name_hints VALUES (?, ?)", (cid, json.dumps({"conv": cid, "names": [{"who": "Alice"}]})))
        c.execute("INSERT INTO todo_marks VALUES (?, ?, ?, ?)", (f"{cid}:0", cid, "done", now.isoformat()))
        c.execute(
            "INSERT INTO voices (conv, label, device, n, speech_s, k, e, clip) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            (cid, "Alice", "mic", 1, 5.0, 1, db.blob(v1), "clip_alice.ogg"),
        )
        # Path-traversal clip name must never delete files outside clips_dir
        c.execute(
            "INSERT INTO voices (conv, label, device, n, speech_s, k, e, clip) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            (cid, "S2", "mic", 1, 3.0, 1, db.blob(v1), "../../must_not_delete.txt"),
        )
        c.execute("INSERT INTO apart VALUES (?, ?)", (f"{cid}|S2", "Alice"))
        c.execute(
            "INSERT INTO seg_emb VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            ("mic", 1000, 4000, 1, now.isoformat(), "Alice", "Alice", 0.9, 1, "redimnet2-b6", db.blob_f16(v1)),
        )
        c.execute("INSERT INTO enrolled VALUES (?, ?, ?, ?, ?)", ("Alice", cid, 1, 1, db.blob(v1)))
        c.execute("INSERT INTO people VALUES (?, ?, ?)", ("Alice", 1, db.blob(v1)))
        c.execute("INSERT INTO people_samples VALUES (?, ?, ?)", ("Alice", 1, db.blob(v1)))
        voiceprints.upsert_vote(c, name="Alice", role="other", embedding=v1, source_conv_id=cid)
        voiceprints.upsert_vote(c, name="我", role="owner", embedding=v_me, source_conv_id=cid)
        db.put_kv("selfvoice", {"card": {"why": "test"}}, c)
        db.put_kv("voicecheck", {"card": {"conv": cid}}, c)
        db.put_kv("me_centroids", {"me-1": [f"{cid}|我"]}, c)

    cleared_tenants = []

    class TrackingPolicy(voiceprints.AllowAllVoiceprintPolicy):
        def on_voiceprints_cleared(self, tenant_id: str) -> None:
            cleared_tenants.append(tenant_id)

    prev = voiceprints.set_policy_provider(TrackingPolicy())
    try:
        client = TestClient(server.app)
        resp = client.delete("/api/voiceprints", headers={"Authorization": "Bearer tok-wipe"})
        assert resp.status_code == 200, resp.text
        data = resp.json()
    finally:
        voiceprints.set_policy_provider(prev)

    assert data["cleared"] is True
    assert data["deleted_files"]["owner_npz"] is True
    assert "clip_alice.ogg" in data["deleted_files"]["clips"]
    assert cleared_tenants == ["wipe"]

    # Every biometric table is empty
    for tbl in ("voiceprint_vault", "voices", "apart", "seg_emb", "enrolled", "people", "people_samples"):
        cnt = db.conn().execute(f"SELECT COUNT(*) FROM {tbl}").fetchone()[0]
        assert cnt == 0, f"table {tbl} must be empty, found {cnt}"
        assert data["counts"][tbl] >= 1

    # Files deleted safely; outside file untouched
    assert not (t.data / "owner-redimnet2.npz").exists()
    assert not (t.data / "owner-redimnet2.npz.prev").exists()
    assert not clip1.exists()
    assert outside_file.exists()

    # In-memory diarist and owner cache cleared
    assert t.owner == {}
    assert dia.people == {}
    assert not dia.bank

    # Pure-text contacts, profiles, aliases, conversations, sentences, summaries, todos, name_hints INTACT!
    assert db.contact("Alice") is not None
    assert db.contact("Alice")["aliases"] == ["阿丽"]
    assert db.profile("Alice")["who"] == "Engineer"
    assert db.aliases() == {"阿丽": "Alice"}
    assert db.conversation(cid) is not None
    assert len(db.conn().execute("SELECT * FROM sentences").fetchall()) == 1
    assert db.summary(cid)["title"] == "PR-4 Sync"
    assert db.conn().execute("SELECT COUNT(*) FROM todo_marks").fetchone()[0] == 1
    assert cid in db.name_hints(cid)


# ---------------------------------------------------------------------------
# 3. compute.py non-blocking 15s timeout & 60s circuit breaker
# ---------------------------------------------------------------------------

def test_compute_circuit_breaker_5xx_and_timeout_non_blocking(monkeypatch):
    """In fail_fast circuit-breaker mode:
    - default timeout from load() is 15s and circuit_open_s is 60s;
    - 5xx or timeout immediately raises InferDegraded without blocking retry loops;
    - breaker stays open for 60s, short-circuiting calls with circuit_open metric and 0 HTTP calls;
    - once 60s elapses, next probe succeeds and closes the breaker;
    - 400/413/422 bad sample errors do not trip the circuit."""
    monkeypatch.setattr(compute, "REMOTE", None)
    monkeypatch.setattr(compute, "CALLS", compute.Counter())
    fake_now = [1000.0]
    monkeypatch.setattr(compute.time, "monotonic", lambda: fake_now[0])

    # Verify load() defaults under INFER_CIRCUIT_BREAKER=1
    monkeypatch.setenv("INFER_URL", "http://infer.local")
    monkeypatch.setenv("INFER_TOKEN", "secret-tok")
    monkeypatch.setenv("INFER_CIRCUIT_BREAKER", "1")
    monkeypatch.delenv("INFER_TIMEOUT", raising=False)
    monkeypatch.delenv("INFER_CIRCUIT_OPEN_S", raising=False)
    monkeypatch.setattr(compute.Remote, "same_models", lambda self: True)
    r = compute.load()
    assert isinstance(r, compute.Remote)
    assert r.fail_fast is True
    assert r.timeout == 15.0
    assert r.circuit_open_s == 60.0

    calls = []
    mode = ["503"]
    good_vec = _unit(7).tolist()

    def fake_post(url, content=None, headers=None, timeout=None):
        calls.append((url, timeout))
        req = httpx2.Request("POST", url)
        if mode[0] == "503":
            return httpx2.Response(503, request=req, json={"error": "overloaded"})
        if mode[0] == "timeout":
            raise httpx2.ReadTimeout("timed out", request=req)
        if mode[0] == "422":
            return httpx2.Response(422, request=req, json={"error": "bad audio"})
        return httpx2.Response(200, request=req, json={"embedding": good_vec})

    monkeypatch.setattr(r.http, "post", fake_post)
    pcm = np.zeros(16000, dtype=np.int16)

    # First call hits 503 -> trips 60s circuit immediately (single attempt, timeout=15s)
    with pytest.raises(compute.InferDegraded) as ei:
        r.embed(pcm)
    assert not ei.value.circuit_open
    assert len(calls) == 1 and calls[0][1] == 15.0
    assert r.circuit_open() is True
    assert compute.CALLS[("embed", "error")] == 1
    assert compute.CALLS[("embed", "degraded")] == 1

    # Call 10s later -> short-circuited without HTTP call!
    fake_now[0] += 10.0
    with pytest.raises(compute.InferDegraded) as ei2:
        r.embed(pcm)
    assert ei2.value.circuit_open is True
    assert len(calls) == 1
    assert compute.CALLS[("embed", "circuit_open")] == 1

    # Advance past 60s -> half-open probe hits timeout -> re-opens circuit for another 60s
    fake_now[0] += 51.0
    mode[0] = "timeout"
    with pytest.raises(compute.InferDegraded) as ei3:
        r.embed(pcm)
    assert not ei3.value.circuit_open
    assert len(calls) == 2
    assert r.circuit_open() is True

    # Advance past 60s -> service recovered -> closes circuit and returns embedding
    fake_now[0] += 61.0
    mode[0] = "ok"
    out = r.embed(pcm)
    assert out.shape == (192,)
    assert r.circuit_open() is False
    assert r.down_since is None
    assert compute.CALLS[("embed", "remote")] == 1

    # 422 bad sample raises HTTPStatusError and does NOT open circuit
    mode[0] = "422"
    with pytest.raises(httpx2.HTTPStatusError):
        r.embed(pcm)
    assert r.circuit_open() is False


def test_transcript_degrades_gracefully_preserving_single_session_diarization(tmp_path):
    """When remote /embed raises InferDegraded, transcript.voices + label preserves ASR text and single-session
    anonymous speakers (S1, S2) without blocking ASR, summaries, or hints.py."""
    _make_tenant(tmp_path, "deg", "tok-deg")
    pcm = np.zeros(16000 * 10, dtype=np.int16)
    segs = [
        {"start_ms": 0, "end_ms": 3000, "speaker": "A", "text": "Hi Bob, ready for lunch?"},
        {"start_ms": 3500, "end_ms": 6500, "speaker": "B", "text": "Yes, let us go now."},
        {"start_ms": 7000, "end_ms": 9500, "speaker": "A", "text": "Great, see you downstairs."},
    ]
    embed_calls = 0

    def failing_embed(y):
        nonlocal embed_calls
        embed_calls += 1
        raise compute.InferDegraded("embed", "ReadTimeout", circuit_open=False)

    vs = transcript.voices(failing_embed, segs, pcm, music=None, turns=None)
    assert embed_calls == 1  # degraded on first failure; remaining segments skipped without extra calls
    dia = diarist.Diarist({})
    transcript.label(dia, segs, vs)

    assert [g["speaker"] for g in segs] == ["S1", "S2", "S1"]
    assert [g["text"] for g in segs] == [
        "Hi Bob, ready for lunch?",
        "Yes, let us go now.",
        "Great, see you downstairs.",
    ]


# ---------------------------------------------------------------------------
# 4. Omi Slot 1: VoiceprintClipSelector (48h, >=2s, no crosstalk, not music/media, cap <=4, 20h cooldown, backoff)
# ---------------------------------------------------------------------------

def test_clip_selector_filtering_rate_limit_cooldown_and_skip_backoff(tmp_path):
    _make_tenant(tmp_path, "omi1", "tok-omi1")
    now = dt.datetime(2026, 12, 28, 12, 0, 0, tzinfo=dt.timezone.utc)

    # Conv 1: >48h old -> excluded
    old_t = now - dt.timedelta(hours=50)
    _seed_conv(
        "c_old",
        old_t,
        [{"id": "o1", "start": old_t.isoformat(), "end": (old_t + dt.timedelta(seconds=5)).isoformat(), "speaker": "S1", "text": "Too old"}],
    )

    # Conv 2: within 48h, mixes short (<2s), music, media_span, crosstalk overlap, and clean >=2s clips
    t2 = now - dt.timedelta(hours=5)
    _seed_conv(
        "c_mix",
        t2,
        [
            {"id": "m_short", "start": (t2 + dt.timedelta(seconds=0)).isoformat(), "end": (t2 + dt.timedelta(seconds=1.5)).isoformat(), "speaker": "S1", "text": "short"},
            {"id": "m_music", "start": (t2 + dt.timedelta(seconds=2)).isoformat(), "end": (t2 + dt.timedelta(seconds=6)).isoformat(), "speaker": "S2", "text": "singing", "music": 1},
            # Cross-talk overlap between S3 and S4 at [10s..14s] and [12s..16s]
            {"id": "m_xt1", "start": (t2 + dt.timedelta(seconds=10)).isoformat(), "end": (t2 + dt.timedelta(seconds=14)).isoformat(), "speaker": "S3", "text": "overlap a"},
            {"id": "m_xt2", "start": (t2 + dt.timedelta(seconds=12)).isoformat(), "end": (t2 + dt.timedelta(seconds=16)).isoformat(), "speaker": "S4", "text": "overlap b"},
            # Media span at [20s..25s]
            {"id": "m_media", "start": (t2 + dt.timedelta(seconds=20)).isoformat(), "end": (t2 + dt.timedelta(seconds=25)).isoformat(), "speaker": "S5", "text": "podcast host"},
            # Clean segment >=2s
            {"id": "m_clean", "start": (t2 + dt.timedelta(seconds=30)).isoformat(), "end": (t2 + dt.timedelta(seconds=34)).isoformat(), "speaker": "S6", "text": "Clean single speaker"},
        ],
        summary_body={
            "status": "done",
            "title": "Mixed",
            "media_spans": [{"from": (t2 + dt.timedelta(seconds=19)).isoformat(), "to": (t2 + dt.timedelta(seconds=26)).isoformat(), "kind": "播客"}],
        },
    )

    # Add 5 more recent clean conversations so >4 eligible clips exist
    for idx in range(5):
        ti = now - dt.timedelta(hours=1, minutes=idx * 5)
        _seed_conv(
            f"c_clean_{idx}",
            ti,
            [{"id": f"cl_{idx}", "start": ti.isoformat(), "end": (ti + dt.timedelta(seconds=4)).isoformat(), "speaker": "S1", "text": f"Clean {idx}"}],
        )

    sel = voiceprints.VoiceprintClipSelector()
    clips = sel.select(now=now)
    # Daily cap strictly <= 4
    assert len(clips) == 4
    # Eligible set excludes old, short, music, crosstalk, media_spans
    elig = sel.eligible_clips(now=now)
    elig_ids = {(c["conv_id"], c["label"]) for c in elig}
    assert ("c_old", "S1") not in elig_ids
    assert ("c_mix", "S1") not in elig_ids  # <2s
    assert ("c_mix", "S2") not in elig_ids  # music
    assert ("c_mix", "S3") not in elig_ids  # crosstalk
    assert ("c_mix", "S4") not in elig_ids  # crosstalk
    assert ("c_mix", "S5") not in elig_ids  # media_spans
    assert ("c_mix", "S6") in elig_ids      # clean >=2s

    # Recording 4 shown clips hits daily cap and enters 20h cooldown
    st = sel.record_shown(4, now=now)
    assert st["in_cooldown"] is True
    assert sel.select(now=now + dt.timedelta(hours=19)) == []
    # After 20h cooldown (and next day), clips available again
    assert len(sel.select(now=now + dt.timedelta(hours=21))) == 4

    # Consecutive skips automatically back off cooldown (20h -> 40h -> 80h) and throttle daily cap (4 -> 2 -> 1)
    t_s1 = now + dt.timedelta(hours=25)
    # Seed fresh conversations near t_s1 + 40h so they fall within the 48h window at t_s1 + 41h
    for idx in range(4):
        tf = t_s1 + dt.timedelta(hours=40, minutes=-idx * 5)
        _seed_conv(
            f"c_fresh_{idx}",
            tf,
            [{"id": f"fr_{idx}", "start": tf.isoformat(), "end": (tf + dt.timedelta(seconds=4)).isoformat(), "speaker": "S1", "text": f"Fresh {idx}"}],
        )
    st1 = sel.record_skip(now=t_s1)
    assert st1["consecutive_skips"] == 1
    assert st1["effective_cooldown_hours"] == 40.0
    assert st1["effective_daily_cap"] == 2
    assert sel.select(now=t_s1 + dt.timedelta(hours=39)) == []
    assert len(sel.select(now=t_s1 + dt.timedelta(hours=41))) == 2

    t_s2 = t_s1 + dt.timedelta(hours=41)
    st2 = sel.record_skip(now=t_s2)
    assert st2["consecutive_skips"] == 2
    assert st2["effective_cooldown_hours"] == 80.0
    assert st2["effective_daily_cap"] == 1

    # Answering resets skip backoff back to normal 20h cooldown and cap=4
    t_ans = t_s2 + dt.timedelta(hours=81)
    st_ans = sel.record_answer(now=t_ans, start_cooldown=True)
    assert st_ans["consecutive_skips"] == 0
    assert st_ans["effective_cooldown_hours"] == 20.0
    assert st_ans["effective_daily_cap"] == 4


# ---------------------------------------------------------------------------
# 5. Omi Slot 2: One-vote-per-conversation & internal retraction
# ---------------------------------------------------------------------------

def test_one_vote_per_conv_and_delete_conversation_retracts_voiceprint(tmp_path, monkeypatch):
    """Multiple sentences from one conversation cast exactly ONE vote in voiceprint_vault;
    internal cleanup of that conversation fires db.on_conversation_deleted
    -> voiceprints.retract_conversation(conv_id), removing that conv's vote and recomputing affected speaker mean."""
    t = _make_tenant(tmp_path, "retract", "tok-ret")
    monkeypatch.setattr(core, "TENANTS", [t])
    now = dt.datetime.now(dt.timezone.utc).replace(microsecond=0)

    v1 = _unit(31)
    v2 = _unit(32)
    v_me_1 = _unit(41)
    v_me_2 = _unit(42)

    _seed_conv(
        "c_a",
        now - dt.timedelta(hours=3),
        [
            {"id": "a1", "start": (now - dt.timedelta(hours=3)).isoformat(), "end": (now - dt.timedelta(hours=3) + dt.timedelta(seconds=4)).isoformat(), "speaker": "Bob", "text": "Hello one"},
            {"id": "a2", "start": (now - dt.timedelta(hours=3) + dt.timedelta(seconds=5)).isoformat(), "end": (now - dt.timedelta(hours=3) + dt.timedelta(seconds=9)).isoformat(), "speaker": "Bob", "text": "Hello two"},
        ],
        participants=["Bob"],
    )
    _seed_conv(
        "c_b",
        now - dt.timedelta(hours=1),
        [
            {"id": "b1", "start": (now - dt.timedelta(hours=1)).isoformat(), "end": (now - dt.timedelta(hours=1) + dt.timedelta(seconds=4)).isoformat(), "speaker": "Bob", "text": "Second meeting"},
        ],
        participants=["Bob"],
    )

    with db.tx() as c:
        # Upsert multiple times for c_a -> still strictly 1 vote row for (Bob, c_a)
        voiceprints.upsert_vote(c, name="Bob", role="other", embedding=v1, source_conv_id="c_a", quality_score=0.6)
        voiceprints.upsert_vote(c, name="Bob", role="other", embedding=v1, source_conv_id="c_a", quality_score=0.9)
        voiceprints.upsert_vote(c, name="Bob", role="other", embedding=v2, source_conv_id="c_b", quality_score=0.8)
        voiceprints.upsert_vote(c, name="我", role="owner", embedding=v_me_1, source_conv_id="c_a")
        voiceprints.upsert_vote(c, name="我", role="owner", embedding=v_me_2, source_conv_id="c_b")
        c.execute("INSERT INTO enrolled VALUES (?, ?, ?, ?, ?)", ("Bob", "c_a", 1, 1, db.blob(v1)))
        c.execute("INSERT INTO enrolled VALUES (?, ?, ?, ?, ?)", ("Bob", "c_b", 3, 1, db.blob(v2)))
        bank.recompute(c, "Bob")

    # Verify 1-vote-per-conv invariant
    bob_rows = [r for r in voiceprints.list_vault("other") if r["name"] == "Bob"]
    assert len(bob_rows) == 2
    assert {r["source_conv_id"] for r in bob_rows} == {"c_a", "c_b"}

    # The retired HTTP method cannot trigger the internal cascade.
    client = TestClient(server.app)
    resp = client.delete("/api/conversation/c_a", headers={"Authorization": "Bearer tok-ret"})
    assert resp.status_code == 405, resp.text
    assert db.conversation("c_a") is not None
    assert len(voiceprints.list_vault("other")) == 2
    assert db.delete_conversation("c_a")["deleted"]

    # c_a votes gone for both Bob and owner; c_b vote remains and Bob's people bank recomputed to v2
    bob_after = [r for r in voiceprints.list_vault("other") if r["name"] == "Bob"]
    assert len(bob_after) == 1 and bob_after[0]["source_conv_id"] == "c_b"
    ppl = db.people()
    assert "Bob" in ppl
    assert float(np.dot(ppl["Bob"][1][0], v2)) > 0.999

    owner_after = voiceprints.list_vault("owner")
    assert len(owner_after) == 1 and owner_after[0]["source_conv_id"] == "c_b"
    assert (t.data / "owner-redimnet2.npz").exists()

    # Now delete c_b as well -> Bob removed from voiceprint_vault and people, yet contacts[Bob] survives!
    resp2 = client.delete("/api/conversation/c_b", headers={"Authorization": "Bearer tok-ret"})
    assert resp2.status_code == 405, resp2.text
    assert db.delete_conversation("c_b")["deleted"]
    assert voiceprints.list_vault("other") == []
    assert voiceprints.list_vault("owner") == []
    assert "Bob" not in db.people()
    assert not (t.data / "owner-redimnet2.npz").exists()
    assert db.contact("Bob") is not None


# ---------------------------------------------------------------------------
# 6. Omi Slot 3: not_a_person ignore list (`role=ignored`)
# ---------------------------------------------------------------------------

def test_not_a_person_ignore_suppresses_exact_and_similar_voices(tmp_path, monkeypatch):
    t = _make_tenant(tmp_path, "ign", "tok-ign")
    monkeypatch.setattr(core, "TENANTS", [t])
    now = dt.datetime.now(dt.timezone.utc).replace(microsecond=0)

    v_tv = _unit(55)
    v_tv_similar = (v_tv + 0.05 * _unit(56)).astype(np.float32)
    v_tv_similar /= np.linalg.norm(v_tv_similar)
    v_human = _unit(77)

    _seed_conv(
        "c_tv1",
        now - dt.timedelta(hours=2),
        [{"id": "t1", "start": (now - dt.timedelta(hours=2)).isoformat(), "end": (now - dt.timedelta(hours=2) + dt.timedelta(seconds=5)).isoformat(), "speaker": "S1", "text": "Breaking news tonight"}],
        participants=["S1"],
    )
    _seed_conv(
        "c_tv2",
        now - dt.timedelta(hours=1),
        [
            {"id": "t2", "start": (now - dt.timedelta(hours=1)).isoformat(), "end": (now - dt.timedelta(hours=1) + dt.timedelta(seconds=5)).isoformat(), "speaker": "S1", "text": "Breaking news again"},
            {"id": "t3", "start": (now - dt.timedelta(hours=1) + dt.timedelta(seconds=8)).isoformat(), "end": (now - dt.timedelta(hours=1) + dt.timedelta(seconds=13)).isoformat(), "speaker": "S2", "text": "Hi friend"},
        ],
        participants=["S1", "S2"],
    )
    with db.tx() as c:
        c.execute("INSERT INTO voices (conv, label, device, n, speech_s, k, e) VALUES (?, ?, ?, ?, ?, ?, ?)", ("c_tv1", "S1", "mic", 1, 5.0, 1, db.blob(v_tv)))
        c.execute("INSERT INTO voices (conv, label, device, n, speech_s, k, e) VALUES (?, ?, ?, ?, ?, ?, ?)", ("c_tv2", "S1", "mic", 1, 5.0, 1, db.blob(v_tv_similar)))
        c.execute("INSERT INTO voices (conv, label, device, n, speech_s, k, e) VALUES (?, ?, ?, ?, ?, ?, ?)", ("c_tv2", "S2", "mic", 1, 5.0, 1, db.blob(v_human)))
        db.put_kv("voicecheck", {"card": {"conv": "c_tv1", "label": "S1", "kind": "b", "name": "Bob", "score": 0.1}}, c)

    client = TestClient(server.app)
    r = client.post(
        "/api/voiceprints/ignore",
        headers={"Authorization": "Bearer tok-ign"},
        json={"conv_id": "c_tv1", "label": "S1", "reason": "TV anchor"},
    )
    assert r.status_code == 200, r.text
    assert r.json()["role"] == "ignored"
    # Pending card for that voice is cleared immediately
    assert (db.kv("voicecheck") or {}).get("card") is None

    # Both exact (c_tv1, S1) AND similar recurring voice (c_tv2, S1) are suppressed; real human (c_tv2, S2) stays!
    clips = client.get("/api/voiceprints/clips", headers={"Authorization": "Bearer tok-ign"}).json()["clips"]
    keys = {(c["conv_id"], c["label"]) for c in clips}
    assert ("c_tv1", "S1") not in keys
    assert ("c_tv2", "S1") not in keys
    assert ("c_tv2", "S2") in keys


# ---------------------------------------------------------------------------
# 7. Omi Slot 4: voice_learning_state & VoiceprintPolicyProvider hook
# ---------------------------------------------------------------------------

def test_voice_learning_state_all_five_states_and_policy_hook(tmp_path, monkeypatch):
    t = _make_tenant(tmp_path, "state", "tok-st")
    monkeypatch.setattr(core, "TENANTS", [t])
    client = TestClient(server.app)
    hdr = {"Authorization": "Bearer tok-st"}

    # 1. Default self-hosted, empty DB -> collecting
    r = client.get("/api/voiceprints/state", headers=hdr)
    assert r.status_code == 200
    assert r.json()["voice_learning_state"] == "collecting"

    # 2. Add a clean recent clip -> ready_to_confirm
    now = dt.datetime.now(dt.timezone.utc).replace(microsecond=0)
    _seed_conv(
        "c_ready",
        now - dt.timedelta(hours=1),
        [{"id": "r1", "start": (now - dt.timedelta(hours=1)).isoformat(), "end": (now - dt.timedelta(hours=1) + dt.timedelta(seconds=4)).isoformat(), "speaker": "S1", "text": "Hello world"}],
        participants=["S1"],
    )
    r = client.get("/api/voiceprints/state", headers=hdr)
    assert r.json()["voice_learning_state"] == "ready_to_confirm"
    assert r.json()["pending_clips_count"] == 1

    # 3. Enroll owner voice -> active
    with db.tx() as c:
        voiceprints.upsert_vote(c, name="我", role="owner", embedding=_unit(88), source_conv_id="c_ready")
    r = client.get("/api/voiceprints/state", headers=hdr)
    assert r.json()["voice_learning_state"] == "active"
    assert r.json()["owner_enrolled"] is True

    # 4 & 5. Pluggable VoiceprintPolicyProvider drives `disabled` and `geo_blocked` (and blocks /embed & cards)
    class CustomPolicy(voiceprints.AllowAllVoiceprintPolicy):
        def evaluate(self, tenant_id, headers=None):
            mode = (headers or {}).get("x-test-policy", "ok")
            if mode == "geo_blocked":
                return voiceprints.VoiceprintPolicyDecision(
                    allowed=False, enabled=True, geo_blocked=True, allow_other=False, reason="region_blocked"
                )
            if mode == "disabled":
                return voiceprints.VoiceprintPolicyDecision(
                    allowed=False, enabled=False, geo_blocked=False, allow_other=False, reason="opt_out"
                )
            return super().evaluate(tenant_id, headers)

    prev = voiceprints.set_policy_provider(CustomPolicy())
    try:
        r_dis = client.get("/api/voiceprints/state", headers={**hdr, "x-test-policy": "disabled"})
        assert r_dis.json()["voice_learning_state"] == "disabled"
        assert r_dis.json()["allowed"] is False

        r_geo = client.get("/api/voiceprints/state", headers={**hdr, "x-test-policy": "geo_blocked"})
        assert r_geo.json()["voice_learning_state"] == "geo_blocked"
        assert r_geo.json()["geo_blocked"] is True
        assert r_geo.json()["allowed"] is False

        # Clips and cards hidden under geo_blocked
        db.put_kv("voicecheck", {"card": {"conv": "c_ready", "label": "S1", "kind": "b", "name": "Alice", "clip": {}}})
        assert client.get("/api/voiceprints/clips", headers={**hdr, "x-test-policy": "geo_blocked"}).json()["clips"] == []
        assert client.get("/api/voice-check", headers={**hdr, "x-test-policy": "geo_blocked"}).json()["card"] is None

        # DELETE /api/voiceprints STILL allowed even under geo_blocked (right to delete!)
        r_del = client.delete("/api/voiceprints", headers={**hdr, "x-test-policy": "geo_blocked"})
        assert r_del.status_code == 200 and r_del.json()["cleared"] is True
    finally:
        voiceprints.set_policy_provider(prev)


# ---------------------------------------------------------------------------
# 8. R2 review regression tests (P0-1/2/3, P1-1/4/5/6, P2-1/2/3)
# ---------------------------------------------------------------------------

def test_self_and_voice_check_answer_blocked_by_policy_and_self_vault_sync(tmp_path, monkeypatch):
    """P0-1 + P1-1:
    - POST /api/self and POST /api/voice-check return 403 when policy blocks vault access (and middleware injects client_ip);
    - When allowed, POST /api/self syncs owner centroid into voiceprint_vault and forget_me removes owner rows."""
    t = _make_tenant(tmp_path, "p01", "tok-p01")
    monkeypatch.setattr(core, "TENANTS", [t])
    v_owner = _unit(61)
    db.put_kv("selfvoice", {"card": {"why": "clear", "convs": 3, "candidates": [{"p": 0.99, "convs": 3, "speech_s": 200, "bank": v_owner.tolist(), "clips": []}]}})
    db.put_kv("voicecheck", {"card": {"kind": "b", "conv": "c1", "label": "S1", "name": "Alice", "score": 0.1, "clip": {}}})

    seen_client_ips = []

    class CapturePolicy(voiceprints.AllowAllVoiceprintPolicy):
        def evaluate(self, tenant_id, headers=None, *, client_ip=None):
            seen_client_ips.append(client_ip)
            if (headers or {}).get("x-block") == "1":
                return voiceprints.VoiceprintPolicyDecision(allowed=False, enabled=True, geo_blocked=True, allow_other=False, reason="blocked")
            return super().evaluate(tenant_id, headers, client_ip=client_ip)

    prev = voiceprints.set_policy_provider(CapturePolicy())
    try:
        client = TestClient(server.app)
        hdr = {"Authorization": "Bearer tok-p01"}

        # Blocked POST /api/self and POST /api/voice-check -> 403 and nothing written
        assert client.post("/api/self", headers={**hdr, "x-block": "1"}, json={"answer": 0}).status_code == 403
        assert client.post("/api/voice-check", headers={**hdr, "x-block": "1"}, json={"answer": "yes"}).status_code == 403
        assert not (t.data / "owner-redimnet2.npz").exists()
        assert voiceprints.list_vault("owner", bypass_policy=True) == []
        assert any(ip is not None for ip in seen_client_ips), "middleware must pass peer client_ip"

        # Allowed POST /api/self writes owner-redimnet2.npz AND voiceprint_vault(role='owner')
        r_ok = client.post("/api/self", headers=hdr, json={"answer": 0})
        assert r_ok.status_code == 200, r_ok.text
        assert (t.data / "owner-redimnet2.npz").exists()
        owners = voiceprints.list_vault("owner")
        assert len(owners) == 1 and float(np.dot(owners[0]["embedding"], v_owner)) > 0.99

        # forget_me removes owner rows from both owner-redimnet2.npz and voiceprint_vault
        db.put_kv("me_centroids", {"self": ["c1|我"]})
        voice_learning.forget_me(key="self")
        assert not (t.data / "owner-redimnet2.npz").exists()
        assert voiceprints.list_vault("owner") == []
    finally:
        voiceprints.set_policy_provider(prev)


def test_late_and_remote_up_non_blocking_under_fail_fast_and_music_retained(tmp_path, monkeypatch):
    """P0-2 + P2-2 + P2-3:
    - compute.Remote.up() returns True in fail_fast mode even while circuit is open;
    - concurrent half-open probes are single-flight guarded;
    - transcript.voices keeps YAMNet music detection active even when embed_allowed=False;
    - late.transcribe preserves single-session labels without overwriting to S? when all embeddings are None."""
    t = _make_tenant(tmp_path, "p02", "tok-p02")

    # 1. Remote.up() always True under fail_fast even when circuit open / down_since set
    r = compute.Remote("http://infer.local", "tok", 15.0, fail_fast=True, circuit_open_s=60.0)
    r.ok = False
    r.down_since = time.monotonic()
    r.circuit_until = time.monotonic() + 60.0
    assert r.up() is True

    # 2. Single-flight half-open probe: while _probing is True, concurrent caller immediately gets circuit_open
    r.circuit_until = time.monotonic() - 1.0  # cooldown expired -> half-open
    r._probing = True
    with pytest.raises(compute.InferDegraded) as ei:
        r.embed(np.zeros(16000, dtype=np.int16))
    assert ei.value.circuit_open is True
    r._probing = False

    # 3. P2-2: music detection STILL runs when embed is policy-blocked (YAMNet is non-biometric)
    class BlockedPolicy(voiceprints.AllowAllVoiceprintPolicy):
        def evaluate(self, tenant_id, headers=None, *, client_ip=None):
            return voiceprints.VoiceprintPolicyDecision(allowed=False, enabled=True, geo_blocked=True, allow_other=False, reason="geo")

    music_calls = 0

    def fake_music(y):
        nonlocal music_calls
        music_calls += 1
        return True

    embed_calls = 0

    def fake_embed(y):
        nonlocal embed_calls
        embed_calls += 1
        return _unit(1)

    prev = voiceprints.set_policy_provider(BlockedPolicy())
    try:
        segs = [{"start_ms": 0, "end_ms": 3000, "speaker": "A", "text": "La la la"}]
        pcm = np.zeros(16000 * 4, dtype=np.int16)
        vs = transcript.voices(fake_embed, segs, pcm, music=fake_music, turns=None)
        assert music_calls == 1, "YAMNet music detection must stay active when voiceprints are blocked"
        assert embed_calls == 0, "biometric embed must NOT be called when policy blocks"
        assert segs[0].get("music") == 1
        assert vs[0][0][1] is None and vs[0][0][0]["_degraded_speaker"] == "S1"
        transcript.label(None, segs, vs)
        assert segs[0]["speaker"] == "S1" and segs[0]["music"] == 1
    finally:
        voiceprints.set_policy_provider(prev)


def test_p1_enrolled_exclusion_merged_alias_retract_one_time_backfill_and_symlink_safety(tmp_path, monkeypatch):
    """P1-4 + P1-5 + P1-6 + P2-1:
    - contacts_backfilled_v1 gates one-time historical scan;
    - VoiceprintClipSelector excludes already-enrolled speakers and '我' when owner enrolled;
    - deleting a merged conversation retracts voiceprint_vault rows stored under old conversation_aliases;
    - clear_voiceprints refuses to follow symlinks for clips or owner-redimnet2.npz."""
    t = _make_tenant(tmp_path, "p1all", "tok-p1all")
    monkeypatch.setattr(core, "TENANTS", [t])

    # P1-4: contacts_backfilled_v1 flag set after db.init()
    assert db.kv("contacts_backfilled_v1") is True

    now = dt.datetime(2026, 12, 28, 12, 0, 0, tzinfo=dt.timezone.utc)
    _seed_conv(
        "c_merged_new",
        now - dt.timedelta(hours=2),
        [
            {"id": "s1", "start": (now - dt.timedelta(hours=2)).isoformat(), "end": (now - dt.timedelta(hours=2) + dt.timedelta(seconds=4)).isoformat(), "speaker": "我", "text": "My speech"},
            {"id": "s2", "start": (now - dt.timedelta(hours=2) + dt.timedelta(seconds=5)).isoformat(), "end": (now - dt.timedelta(hours=2) + dt.timedelta(seconds=9)).isoformat(), "speaker": "EnrolledBob", "text": "Already known"},
            {"id": "s3", "start": (now - dt.timedelta(hours=2) + dt.timedelta(seconds=10)).isoformat(), "end": (now - dt.timedelta(hours=2) + dt.timedelta(seconds=14)).isoformat(), "speaker": "S1", "text": "Unknown newcomer"},
        ],
        participants=["我", "EnrolledBob", "S1"],
    )

    v_me = _unit(71)
    v_bob = _unit(72)
    with db.tx() as c:
        voiceprints.upsert_vote(c, name="我", role="owner", embedding=v_me, source_conv_id=None)
        # Seed voiceprint_vault under an OLD conversation alias pointing to c_merged_new
        c.execute("INSERT INTO conversation_aliases (old, new, labels) VALUES (?, ?, ?)", ("c_merged_old", "c_merged_new", "{}"))
        cid_bob = db.ensure_contact(c, "EnrolledBob")
        c.execute(
            "INSERT INTO voiceprint_vault (contact_id, name, role, model_version, embedding_f16, source_conv_id, quality_score, created_at, expires_at, last_matched_at) "
            "VALUES (?, ?, 'other', 'redimnet2-b6', ?, 'c_merged_old', 1.0, ?, NULL, ?)",
            (cid_bob, "EnrolledBob", db.blob_f16(v_bob), now.isoformat(), now.isoformat()),
        )
        c.execute("INSERT INTO people VALUES (?, 1, ?)", ("EnrolledBob", db.blob(v_bob)))

    # P1-5: VoiceprintClipSelector excludes '我' (owner enrolled) and 'EnrolledBob' (enrolled other), keeps 'S1'
    sel = voiceprints.VoiceprintClipSelector()
    elig = sel.eligible_clips(now=now)
    labels = {(c["conv_id"], c["label"]) for c in elig}
    assert ("c_merged_new", "我") not in labels
    assert ("c_merged_new", "EnrolledBob") not in labels
    assert ("c_merged_new", "S1") in labels

    # P1-6: deleting c_merged_new retracts EnrolledBob's vault row stored under c_merged_old alias!
    res = db.delete_conversation("c_merged_new")
    assert res is not None and res["deleted"] is True
    assert [r for r in voiceprints.list_vault("other") if r["name"] == "EnrolledBob"] == []
    assert "EnrolledBob" not in db.people()

    # P2-1: symlink safety in clear_voiceprints (outside file targeted by symlink must survive untouched)
    victim = tmp_path / "victim_outside.txt"
    victim.write_text("do not delete")
    clips_dir = t.data / "voices" / "clips"
    clips_dir.mkdir(parents=True, exist_ok=True)
    sym_clip = clips_dir / "sym_clip.ogg"
    sym_clip.symlink_to(victim)
    sym_npz = t.data / "owner-redimnet2.npz"
    sym_npz.symlink_to(victim)
    with db.tx() as c:
        c.execute("INSERT INTO voices (conv, label, device, n, speech_s, k, e, clip) VALUES ('cx', 'S1', 'mic', 1, 3.0, 1, ?, 'sym_clip.ogg')", (db.blob(v_bob),))

    wipe = voiceprints.clear_voiceprints()
    assert wipe["cleared"] is True
    assert wipe["deleted_files"]["owner_npz"] is False
    assert "sym_clip.ogg" not in wipe["deleted_files"]["clips"]
    assert victim.exists() and victim.read_text() == "do not delete"
