"""Tests for legacy per-conversation Opus playback, internal cascade consistency (18+ tables & FTS),
and 4-tier original audio retention (forever/0/30/90)."""
import datetime as dt
import hashlib
import io
import json
import subprocess
import wave

import numpy as np
import pytest
from starlette.testclient import TestClient

from alldayrec import audio, core, db, retention, seal, server, store, tenant, trim


def _tone_ogg(seconds: float, freq: int = 440) -> bytes:
    return subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"sine=f={freq}:d={seconds}", "-c:a", "libopus", "-f", "ogg", "pipe:1"],
        capture_output=True,
        check=True,
    ).stdout


def _iso(ms: int) -> str:
    return dt.datetime.fromtimestamp(ms / 1000).isoformat(timespec="milliseconds")


class MemoryS3:
    """Offline in-memory S3 backend matching store.S3 contract for unit tests."""

    def __init__(self):
        self.objects: dict[str, tuple[bytes, str, str]] = {}  # key -> (data, sha256, etag)
        self.puts: list[str] = []
        self.deletes: list[str] = []

    def _k(self, path: str) -> str:
        return path.removeprefix("s3:")

    def write(self, path: str, data, sha: str | None = None, replaces: str | None = None) -> str:
        k = self._k(path)
        if not isinstance(data, bytes):
            data.seek(0)  # same file contract as store.S3.write(), including after file_sha()
        raw = data if isinstance(data, bytes) else data.read()
        digest = sha or hashlib.sha256(raw).hexdigest()
        if k in self.objects and replaces is None:
            raise store.Conflict(f"key exists: {k}")
        if replaces is not None and (k not in self.objects or self.objects[k][2] != replaces):
            raise store.Conflict(f"etag mismatch: {k}")
        etag = f'"{digest[:16]}"'
        self.objects[k] = (raw, digest, etag)
        self.puts.append(k)
        return etag

    def head(self, path: str):
        item = self.objects.get(self._k(path))
        return None if item is None else (len(item[0]), item[1], item[2])

    def exists(self, path: str) -> bool:
        return self._k(path) in self.objects

    def read(self, path: str, pos: int, size: int) -> bytes:
        item = self.objects.get(self._k(path))
        if item is None:
            raise store.Unreachable(f"missing object: {path}")
        return item[0][pos:pos + size]

    def download(self, path, f):
        f.write(self.objects[self._k(path)][0])

    def delete(self, path: str):
        k = self._k(path)
        self.deletes.append(k)
        self.objects.pop(k, None)


def _setup_app_tenant(tmp_path, monkeypatch, tid: str = "t1", token: str = "tok-unit-test"):
    t_dir = tmp_path / tid
    t = tenant.Tenant(tid, token, t_dir, t_dir / "rec", episodes=True, todo_gate="on")
    monkeypatch.setattr(core, "TENANTS", [t])
    tenant.enter(t)
    db.init()
    return t


def _legacy_archive(cid, *, slice_s=600, drop_pieces=False):
    """Seed a pre-hourly-format test fixture directly. No production code writes these objects."""
    conv = db.conversation(cid)
    a, b = db.ms(conv["start"]), db.ms(conv["end"])
    rows = []
    for i, start in enumerate(range(a, b, slice_s * 1000)):
        end = min(start + slice_s * 1000, b)
        path = f"audio/conv/{cid}" + (f"_p{i+1:02d}" if b-a > slice_s * 1000 else "") + ".opus"
        if seal.on():
            path = "s3:" + path
        body = _tone_ogg((end-start)/1000)
        store.of(path).write(path, body)
        rows.append(dict(conv_id=cid, part=i, device=conv["device"], start_ms=start, end_ms=end, path=path,
                         size=len(body), sha256=hashlib.sha256(body).hexdigest()))
    db.put_conversation_audio(rows)
    if drop_pieces:
        with db.tx() as c:
            c.execute("DELETE FROM pieces WHERE device=? AND start_ms>=? AND start_ms+seconds*1000<=?",
                      (conv["device"], a, b))
    return {"parts": len(rows), "objects": [r["path"] for r in rows]}


def test_seal_conversation_local_single_sliced_and_legacy_compat(tmp_path, monkeypatch):
    """Per-conversation Opus sealing supports single object (audio/conv/<id>.opus), 10-min sliced long
    conversations (_p01/_p02...), and keeps legacy hourly chunk playback 100% backward compatible."""
    t = _setup_app_tenant(tmp_path, monkeypatch)

    base_ms = int(dt.datetime(2026, 10, 2, 10, 0, 0).timestamp() * 1000)
    # Short conversation (4 s -> single audio/conv/<id>.opus)
    assert audio.save("phone", base_ms, _tone_ogg(4, 440), "audio/ogg") > 3.5
    c_short = {
        "id": "c_short",
        "start": _iso(base_ms),
        "end": _iso(base_ms + 4000),
        "participants": ["我"],
        "speech_s": 4.0,
        "sentences": 1,
        "source": "phone",
        "device": "phone",
    }
    # Long conversation (7 s, sliced with slice_s=3 -> _p01, _p02, _p03)
    long_ms = base_ms + 300_000  # 10:05
    assert audio.save("phone", long_ms, _tone_ogg(7, 660), "audio/ogg") > 6.5
    c_long = {
        "id": "c_long",
        "start": _iso(long_ms),
        "end": _iso(long_ms + 7000),
        "participants": ["我"],
        "speech_s": 7.0,
        "sentences": 1,
        "source": "phone",
        "device": "phone",
    }
    # Legacy hourly conversation (never sealed to conversation_audio)
    legacy_ms = base_ms + 600_000  # 10:10
    assert audio.save("phone", legacy_ms, _tone_ogg(3, 520), "audio/ogg") > 2.5
    c_legacy = {
        "id": "c_legacy",
        "start": _iso(legacy_ms),
        "end": _iso(legacy_ms + 3000),
        "participants": ["我"],
        "speech_s": 3.0,
        "sentences": 1,
        "source": "phone",
        "device": "phone",
    }
    with db.tx() as c:
        for conv in (c_short, c_long, c_legacy):
            db.insert_conversation(c, conv)
    db.put_kv("finalized_to:phone", _iso(legacy_ms + 10_000))

    res_short = _legacy_archive("c_short", drop_pieces=True)
    assert res_short["parts"] == 1
    assert res_short["objects"] == ["audio/conv/c_short.opus"]
    assert (t.recordings / "audio/conv/c_short.opus").read_bytes()[:4] == b"OggS"

    res_long = _legacy_archive("c_long", slice_s=3, drop_pieces=True)
    assert res_long["parts"] == 3
    assert res_long["objects"] == [
        "audio/conv/c_long_p01.opus",
        "audio/conv/c_long_p02.opus",
        "audio/conv/c_long_p03.opus",
    ]
    for rel in res_long["objects"]:
        assert (t.recordings / rel).read_bytes()[:4] == b"OggS"

    # c_short & c_long pieces were dropped, while legacy hour file still exists for c_legacy!
    assert db.conn().execute("SELECT count(*) FROM pieces WHERE start_ms = ?", (base_ms,)).fetchone()[0] == 0
    assert db.conn().execute("SELECT count(*) FROM pieces WHERE start_ms = ?", (long_ms,)).fetchone()[0] == 0
    assert db.conn().execute("SELECT count(*) FROM pieces WHERE start_ms = ?", (legacy_ms,)).fetchone()[0] == 1

    # Playback works identically for single sealed Opus, sliced sealed Opus, AND legacy hourly chunk!
    for conv in (c_short, c_long, c_legacy):
        a = dt.datetime.fromisoformat(conv["start"])
        b = dt.datetime.fromisoformat(conv["end"])
        wav_bytes = audio.cut(a, b, "wav", device="phone")
        assert wav_bytes is not None
        with wave.open(io.BytesIO(wav_bytes), "rb") as w:
            assert w.getframerate() == audio.SR
            pcm = np.frombuffer(w.readframes(w.getnframes()), np.int16)
            assert np.abs(pcm).max() > 500

    # HTTP /api/audio and /api/conversation/{id}/audio also play back cleanly from sealed Opus & legacy
    client = TestClient(server.app)
    hdr = {"Authorization": f"Bearer {t.token}"}
    r1 = client.get("/api/audio", params={"start": c_short["start"], "end": c_short["end"], "device": "phone"}, headers=hdr)
    assert r1.status_code == 200 and r1.content[:4] == b"RIFF"
    r2 = client.get("/api/conversation/c_long/audio", params={"fmt": "wav"}, headers=hdr)
    assert r2.status_code == 200 and r2.content[:4] == b"RIFF"
    r3 = client.get("/api/conversation/c_legacy/audio", params={"fmt": "wav"}, headers=hdr)
    assert r3.status_code == 200 and r3.content[:4] == b"RIFF"


def test_seal_conversation_s3_and_o1_delete(tmp_path, monkeypatch):
    """Read historical S3 Opus objects. The retired public DELETE cannot change them."""
    t = _setup_app_tenant(tmp_path, monkeypatch)
    mem = MemoryS3()
    monkeypatch.setattr(store, "STORAGE", "s3")
    monkeypatch.setattr(store, "_s3", mem)

    base_ms = int(dt.datetime(2026, 10, 3, 9, 0, 0).timestamp() * 1000)
    assert audio.save("phone", base_ms, _tone_ogg(3, 440), "audio/ogg") > 2.5
    assert audio.save("phone", base_ms + 120_000, _tone_ogg(3, 550), "audio/ogg") > 2.5
    c1 = {"id": "c_s3_a", "start": _iso(base_ms), "end": _iso(base_ms + 3000), "participants": ["我"], "speech_s": 3.0, "sentences": 1, "source": "phone", "device": "phone"}
    c2 = {"id": "c_s3_b", "start": _iso(base_ms + 120_000), "end": _iso(base_ms + 123_000), "participants": ["我"], "speech_s": 3.0, "sentences": 1, "source": "phone", "device": "phone"}
    with db.tx() as c:
        db.insert_conversation(c, c1)
        db.insert_conversation(c, c2)
    db.put_kv("finalized_to:phone", _iso(base_ms + 130_000))

    r_a = _legacy_archive("c_s3_a", drop_pieces=True)
    r_b = _legacy_archive("c_s3_b", drop_pieces=True)
    assert r_a["objects"] == ["s3:audio/conv/c_s3_a.opus"]
    assert r_b["objects"] == ["s3:audio/conv/c_s3_b.opus"]
    assert mem.exists("audio/conv/c_s3_a.opus") and mem.exists("audio/conv/c_s3_b.opus")

    # Playback from S3 works
    assert audio.cut(dt.datetime.fromisoformat(c1["start"]), dt.datetime.fromisoformat(c1["end"]), "wav", "phone") is not None

    # Delete c_s3_a -> O(1) delete of its object; c_s3_b unaffected & still playable
    client = TestClient(server.app)
    resp = client.delete("/api/conversation/c_s3_a", headers={"Authorization": f"Bearer {t.token}"})
    assert resp.status_code in (404, 405)
    assert db.conversation("c_s3_a") is not None
    assert "s3:audio/conv/c_s3_a.opus" in db.delete_conversation("c_s3_a")["deleted_audio"]
    assert not mem.exists("audio/conv/c_s3_a.opus")
    assert mem.exists("audio/conv/c_s3_b.opus")
    assert audio.cut(dt.datetime.fromisoformat(c1["start"]), dt.datetime.fromisoformat(c1["end"]), "wav", "phone") is None
    assert audio.cut(dt.datetime.fromisoformat(c2["start"]), dt.datetime.fromisoformat(c2["end"]), "wav", "phone") is not None


def test_delete_conversation_full_cascade_zero_residual_and_hook(tmp_path, monkeypatch):
    """The internal delete helper atomically clears ALL 18+ live tables, FTS5 tables
    (sentences_fts, sentences_fts_meta, summaries_fts), episode links, voice clips, audio files,
    recomputes people bank, and invokes on_conversation_deleted(conv_id) without harming sibling conversations."""
    t = _setup_app_tenant(tmp_path, monkeypatch)

    a_ms = int(dt.datetime(2026, 10, 5, 14, 0, 0).timestamp() * 1000)
    b_ms = int(dt.datetime(2026, 10, 5, 14, 15, 0).timestamp() * 1000)
    assert audio.save("phone", a_ms, _tone_ogg(4, 440), "audio/ogg") > 3.5
    assert audio.save("phone", b_ms, _tone_ogg(4, 660), "audio/ogg") > 3.5

    c_del = {
        "id": "c_del_target",
        "start": _iso(a_ms),
        "end": _iso(a_ms + 4000),
        "participants": ["我", "Alice", "Bob"],
        "speech_s": 4.0,
        "sentences": 2,
        "source": "phone",
        "device": "phone",
    }
    c_keep = {
        "id": "c_keep_sibling",
        "start": _iso(b_ms),
        "end": _iso(b_ms + 4000),
        "participants": ["我", "Alice"],
        "speech_s": 4.0,
        "sentences": 1,
        "source": "phone",
        "device": "phone",
    }

    vec_a = np.ones(192, dtype=np.float32)
    vec_a /= np.linalg.norm(vec_a)
    vec_b = np.zeros(192, dtype=np.float32)
    vec_b[0] = 1.0

    # Create voice clip files on disk
    clips_dir = t.data / "voices" / "clips"
    clips_dir.mkdir(parents=True, exist_ok=True)
    del_clip = clips_dir / "del_bob_clip.wav"
    keep_clip = clips_dir / "keep_alice_clip.wav"
    del_clip.write_bytes(b"RIFFdel")
    keep_clip.write_bytes(b"RIFFkeep")

    with db.tx() as c:
        db.insert_conversation(c, c_del)
        db.insert_conversation(c, c_keep)

        rids_del = db.insert_sentences(c, [
            {"id": "s_del_1", "start": _iso(a_ms), "end": _iso(a_ms + 2000), "speaker": "Alice", "text": "ZephyrDeleteTokenOne alpha", "source": "phone", "engine": "volc"},
            {"id": "s_del_2", "start": _iso(a_ms + 2000), "end": _iso(a_ms + 4000), "speaker": "Bob", "text": "ZephyrDeleteTokenTwo beta", "source": "phone", "engine": "volc"},
        ])
        rids_keep = db.insert_sentences(c, [
            {"id": "s_keep_1", "start": _iso(b_ms), "end": _iso(b_ms + 4000), "speaker": "Alice", "text": "SurvivorKeepToken gamma", "source": "phone", "engine": "volc"},
        ])
        db.insert_drafts(c, [
            {"id": "d_del_1", "start": _iso(a_ms + 500), "end": _iso(a_ms + 1500), "speaker": "我", "text": "draft del", "source": "phone", "engine": "volc"},
        ])

        sum_del = {
            "conversation": "c_del_target",
            "status": "done",
            "title": "UniqueDeletedSummaryTitle",
            "summary": "UniqueDeletedSummaryBody",
            "tags": ["deleted_tag"],
            "todos": [{"id": "c_del_target:t1", "text": "delete todo item", "owner": "我"}],
            "decisions": [{"text": "delete decision"}],
        }
        sum_keep = {
            "conversation": "c_keep_sibling",
            "status": "done",
            "title": "SurvivorSummaryTitle",
            "summary": "SurvivorSummaryBody",
            "tags": ["kept_tag"],
            "todos": [{"id": "c_keep_sibling:t1", "text": "keep todo item", "owner": "我"}],
        }
        db.put_summary(sum_del, c)
        db.put_summary(sum_keep, c)

        # seg_emb
        c.execute(
            "INSERT INTO seg_emb VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            ("phone", a_ms, a_ms + 2000, 0, "S1", "redimnet2", vec_a.astype(np.float16).tobytes(), 0.0, rids_del[0], 0, _iso(a_ms)),
        )
        c.execute(
            "INSERT INTO seg_emb VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            ("phone", b_ms, b_ms + 4000, 0, "S1", "redimnet2", vec_a.astype(np.float16).tobytes(), 0.0, rids_keep[0], 0, _iso(b_ms)),
        )

        # voices, apart, enrolled, people
        db.insert_voices(c, [
            {"conv": "c_del_target", "label": "Bob", "device": "phone", "n": 1, "speech_s": 2.0, "k": 1, "e": vec_b, "clip": "del_bob_clip.wav"},
            {"conv": "c_keep_sibling", "label": "Alice", "device": "phone", "n": 1, "speech_s": 4.0, "k": 1, "e": vec_a, "clip": "keep_alice_clip.wav"},
        ])
        c.execute("INSERT INTO apart VALUES (?, ?)", ("c_del_target|Bob", "grp-1"))
        c.execute("INSERT INTO apart VALUES (?, ?)", ("c_keep_sibling|Alice", "grp-2"))
        c.execute("INSERT INTO enrolled VALUES (?, ?, ?, ?, ?)", ("Bob", "c_del_target", rids_del[1], 1, db.blob(vec_b)))
        c.execute("INSERT INTO enrolled VALUES (?, ?, ?, ?, ?)", ("Alice", "c_del_target", rids_del[0], 1, db.blob(vec_a)))
        c.execute("INSERT INTO enrolled VALUES (?, ?, ?, ?, ?)", ("Alice", "c_keep_sibling", rids_keep[0], 1, db.blob(vec_a)))
        c.execute("INSERT INTO people VALUES (?, ?, ?)", ("Bob", 1, db.blob(vec_b)))
        c.execute("INSERT INTO people VALUES (?, ?, ?)", ("Alice", 2, db.blob(vec_a)))

        # name_hints, timelines, stars, feedback, curations, reports, sound_wrong
        db.put_name_hints({"conv": "c_del_target", "hints": {"S1": "Bob"}}, c)
        db.put_name_hints({"conv": "c_keep_sibling", "hints": {"S1": "Alice"}}, c)
        db.put_timeline("c_del_target", {"topic": "del"}, c)
        db.put_timeline("c_keep_sibling", {"topic": "keep"}, c)
        c.execute("INSERT INTO stars VALUES (?, ?, ?, ?, ?)", ("s_del_1", "c_del_target", _iso(a_ms), "phone", _iso(a_ms)))
        c.execute("INSERT INTO stars VALUES (?, ?, ?, ?, ?)", ("s_del_2", None, _iso(a_ms + 2000), "phone", _iso(a_ms + 2000)))
        c.execute("INSERT INTO stars VALUES (?, ?, ?, ?, ?)", ("s_keep_1", None, _iso(b_ms), "phone", _iso(b_ms)))
        c.execute("INSERT INTO reports (at, note, page, sentence, device, start, row) VALUES (?, ?, ?, ?, ?, ?, ?)",
                  (_iso(a_ms), "bad", "conversation", "s_del_1", "phone", _iso(a_ms), "{}"))
        c.execute("INSERT INTO feedback VALUES (?, ?, ?)", ("c_del_target", _iso(a_ms), "wrong speaker"))
        c.execute("INSERT INTO feedback VALUES (?, ?, ?)", ("c_keep_sibling", _iso(b_ms), "good"))
        db.add_curation("c_del_target", "phone", "s1", 0, "dismiss", [], [], [], [], "none", c=c)
        c.execute("INSERT INTO sound_wrong (at, device, start_ms, end_ms, event, model, conv) VALUES (?, ?, ?, ?, ?, ?, ?)",
                  (_iso(a_ms), "phone", a_ms, a_ms + 1000, "music", "yamnet", "c_del_target"))

        # todo_marks, todo_auto, todo_same, todo_gate
        c.execute("INSERT INTO todo_marks VALUES (?, ?, ?, ?)", ("c_del_target:t1", "c_del_target", "done", _iso(a_ms)))
        c.execute("INSERT INTO todo_marks VALUES (?, ?, ?, ?)", ("c_keep_sibling:t1", "c_keep_sibling", "done", _iso(b_ms)))
        c.execute("INSERT INTO todo_auto VALUES (?, ?, 'done', 'said', ?, ?, ?, ?, ?, ?, ?, NULL)",
                  ("c_del_target:t1", "c_del_target", "c_del_target", "s_del_1", _iso(a_ms), "我", "ok", "m", _iso(a_ms)))
        c.execute("INSERT INTO todo_auto VALUES (?, ?, 'hint', 'ref', ?, ?, ?, ?, ?, ?, ?, NULL)",
                  ("c_keep_sibling:t1", "c_keep_sibling", "c_del_target", "s_del_2", _iso(a_ms + 2000), "我", "ref", "m", _iso(a_ms)))
        c.execute("INSERT INTO todo_same VALUES (?, ?, ?, ?)", ("c_del_target:t1", "c_keep_sibling:t1", "m", _iso(a_ms)))
        c.execute("INSERT INTO todo_gate VALUES (?, ?, 'keep', NULL, 'now', 'open', 'me', 'self', 'high', '', 'm', 1, 0, ?, NULL)",
                  ("c_del_target:t1", "c_del_target", _iso(a_ms)))
        c.execute("INSERT INTO todo_gate VALUES (?, ?, 'keep', NULL, 'now', 'open', 'me', 'self', 'high', '', 'm', 1, 0, ?, NULL)",
                  ("c_keep_sibling:t1", "c_keep_sibling", _iso(b_ms)))

        # conversation_aliases
        c.execute("INSERT INTO conversation_aliases VALUES (?, ?, ?)", ("c_del_old_alias", "c_del_target", "{}"))

        # L2 episode grouping [c_del_target, c_keep_sibling]
        db.put_episode(
            {
                "id": "ep_shared_1",
                "device": "phone",
                "start": c_del["start"],
                "end": c_keep["end"],
                "participants": ["我", "Alice", "Bob"],
                "speech_s": 8.0,
                "sentences": 3,
                "status": "active",
                "summary": {
                    "title": "Shared Episode",
                    "todos": [{"id": "ep_shared_1:t1", "text": "shared", "source_todo_ids": ["c_keep_sibling:t1"]}],
                },
            },
            ["c_del_target", "c_keep_sibling"],
            c=c,
        )

    # Seal c_del_target to standalone Opus (keeping c_keep_sibling on legacy piece)
    seal_res = _legacy_archive("c_del_target", drop_pieces=False)
    assert seal_res["objects"] == ["audio/conv/c_del_target.opus"]
    assert (t.recordings / "audio/conv/c_del_target.opus").is_file()

    # Register on_conversation_deleted hook (slot for PR-4 / SU-1411 retract_conversation)
    hook_calls: list[str] = []
    db.register_on_conversation_deleted(hook_calls.append)
    try:
        client = TestClient(server.app)
        hdr = {"Authorization": f"Bearer {t.token}"}
        resp = client.delete("/api/conversation/c_del_old_alias", headers=hdr)
        assert resp.status_code in (404, 405)
        assert db.conversation("c_del_target") is not None
        body = db.delete_conversation("c_del_old_alias")
        assert body["deleted"] is True and body["id"] == "c_del_target"
        assert "audio/conv/c_del_target.opus" in body["deleted_audio"]
        assert body["invalidated_episodes"][0]["id"] == "ep_shared_1"

        assert db.delete_conversation("c_del_target") is None
        assert client.delete("/api/conversation/c_del_target", headers=hdr).status_code in (404, 405)
    finally:
        db.unregister_on_conversation_deleted(hook_calls.append)

    # Hook called exactly once with canonical conv_id
    assert hook_calls == ["c_del_target"]

    # Assert 0 residual rows across EVERY single target table + FTS5 tables
    c = db.conn()
    zero_checks = {
        "conversations": c.execute("SELECT count(*) FROM conversations WHERE id IN ('c_del_target', 'c_del_old_alias')").fetchone()[0],
        "sentences": c.execute("SELECT count(*) FROM sentences WHERE id IN ('s_del_1', 's_del_2')").fetchone()[0],
        "drafts": c.execute("SELECT count(*) FROM drafts WHERE id = 'd_del_1'").fetchone()[0],
        "summaries": c.execute("SELECT count(*) FROM summaries WHERE conversation IN ('c_del_target', 'c_del_old_alias')").fetchone()[0],
        "seg_emb": c.execute("SELECT count(*) FROM seg_emb WHERE sentence IN (?, ?)", tuple(rids_del)).fetchone()[0],
        "name_hints": c.execute("SELECT count(*) FROM name_hints WHERE conv IN ('c_del_target', 'c_del_old_alias')").fetchone()[0],
        "timelines": c.execute("SELECT count(*) FROM timelines WHERE conversation IN ('c_del_target', 'c_del_old_alias')").fetchone()[0],
        "stars": c.execute("SELECT count(*) FROM stars WHERE id IN ('s_del_1', 's_del_2') OR conv = 'c_del_target'").fetchone()[0],
        "reports": c.execute("SELECT count(*) FROM reports WHERE sentence = 's_del_1'").fetchone()[0],
        "feedback": c.execute("SELECT count(*) FROM feedback WHERE conv = 'c_del_target'").fetchone()[0],
        "curations": c.execute("SELECT count(*) FROM curations WHERE conv = 'c_del_target'").fetchone()[0],
        "sound_wrong": c.execute("SELECT count(*) FROM sound_wrong WHERE conv = 'c_del_target'").fetchone()[0],
        "todo_marks": c.execute("SELECT count(*) FROM todo_marks WHERE conv = 'c_del_target' OR id LIKE 'c_del_target:%'").fetchone()[0],
        "todo_auto": c.execute("SELECT count(*) FROM todo_auto WHERE conv = 'c_del_target' OR src = 'c_del_target'").fetchone()[0],
        "todo_same": c.execute("SELECT count(*) FROM todo_same WHERE id LIKE 'c_del_target:%' OR head LIKE 'c_del_target:%'").fetchone()[0],
        "todo_gate": c.execute("SELECT count(*) FROM todo_gate WHERE conv = 'c_del_target'").fetchone()[0],
        "conversation_aliases": c.execute("SELECT count(*) FROM conversation_aliases WHERE old = 'c_del_old_alias' OR new = 'c_del_target'").fetchone()[0],
        "pieces": c.execute("SELECT count(*) FROM pieces WHERE start_ms = ?", (a_ms,)).fetchone()[0],
        "conversation_audio": c.execute("SELECT count(*) FROM conversation_audio WHERE conv_id = 'c_del_target'").fetchone()[0],
        "episode_members": c.execute("SELECT count(*) FROM episode_members WHERE conv_id = 'c_del_target'").fetchone()[0],
        "voices": c.execute("SELECT count(*) FROM voices WHERE conv = 'c_del_target'").fetchone()[0],
        "apart": c.execute("SELECT count(*) FROM apart WHERE voice LIKE 'c_del_target|%'").fetchone()[0],
        "enrolled": c.execute("SELECT count(*) FROM enrolled WHERE conv = 'c_del_target'").fetchone()[0],
        "sentences_fts": c.execute("SELECT count(*) FROM sentences_fts WHERE sentences_fts MATCH 'zephyrdeletetokenone OR zephyrdeletetokentwo'").fetchone()[0],
        "sentences_fts_meta": c.execute("SELECT count(*) FROM sentences_fts_meta WHERE rowid IN (?, ?)", tuple(rids_del)).fetchone()[0],
        "summaries_fts": c.execute("SELECT count(*) FROM summaries_fts WHERE summaries_fts MATCH 'uniquedeletedsummarytitle OR uniquedeletedsummarybody'").fetchone()[0],
    }
    assert all(v == 0 for v in zero_checks.values()), zero_checks

    # Files deleted on disk
    assert not (t.recordings / "audio/conv/c_del_target.opus").exists()
    assert not del_clip.exists()

    # Episode hard-deleted (0 summary residual), people bank recomputed, and sibling conversation 100% preserved
    assert db.episode("ep_shared_1") is None
    assert c.execute("SELECT count(*) FROM episodes WHERE id = 'ep_shared_1'").fetchone()[0] == 0
    assert c.execute("SELECT count(*) FROM people WHERE name = 'Bob'").fetchone()[0] == 0
    assert c.execute("SELECT n FROM people WHERE name = 'Alice'").fetchone()[0] == 1
    assert keep_clip.exists()
    assert db.conversation("c_keep_sibling") is not None
    assert c.execute("SELECT count(*) FROM sentences_fts WHERE sentences_fts MATCH 'survivorkeeptoken'").fetchone()[0] == 1
    assert c.execute("SELECT count(*) FROM summaries_fts WHERE summaries_fts MATCH 'survivorsummarytitle'").fetchone()[0] == 1
    assert audio.cut(dt.datetime.fromisoformat(c_keep["start"]), dt.datetime.fromisoformat(c_keep["end"]), "wav", "phone") is not None


def test_audio_retention_api_and_4_tiers(tmp_path, monkeypatch):
    """GET/PUT /api/audio-retention defaults to forever (None) and accepts only null/'forever', 0, 30, 90."""
    t = _setup_app_tenant(tmp_path, monkeypatch)
    client = TestClient(server.app)
    hdr = {"Authorization": f"Bearer {t.token}"}

    # Default is forever (None)
    r = client.get("/api/audio-retention", headers=hdr)
    assert r.status_code == 200
    assert r.json() == {"audio_retention_days": None, "mode": "forever", "allowed": [None, 0, 30, 90]}

    # Valid updates across all 4 tiers
    for inp, expected_days, expected_mode in [
        (0, 0, "0d"),
        (30, 30, "30d"),
        (90, 90, "90d"),
        ("forever", None, "forever"),
        (None, None, "forever"),
    ]:
        resp = client.put("/api/audio-retention", json={"audio_retention_days": inp}, headers=hdr)
        assert resp.status_code == 200, (inp, resp.text)
        assert resp.json()["audio_retention_days"] == expected_days
        assert resp.json()["mode"] == expected_mode
        assert client.get("/api/audio-retention", headers=hdr).json()["audio_retention_days"] == expected_days

    # Invalid values rejected with 400
    for bad in (-1, 7, 15, 60, 365, True, "week", {}):
        resp = client.put("/api/audio-retention", json={"audio_retention_days": bad}, headers=hdr)
        assert resp.status_code == 400, (bad, resp.status_code)
    assert client.put("/api/audio-retention", json={}, headers=hdr).status_code == 400


def test_audio_retention_cleanup_idempotent_and_preserves_text_profiles(tmp_path, monkeypatch):
    """enforce_audio_retention honors forever/90/30/0, skips unfinalized audio in 0d mode,
    prevents sealing writes in 0d mode, is idempotent, and preserves text/summary/todos/profiles."""
    t = _setup_app_tenant(tmp_path, monkeypatch)

    now_dt = dt.datetime(2026, 12, 28, 12, 0, 0)
    now_ms = int(now_dt.timestamp() * 1000)
    day_ms = 86400_000

    # Create 3 finalized conversations at 100d, 45d, 1d old + 1 unfinalized live piece
    specs = [
        ("c_100d", now_ms - 100 * day_ms, "Old100Text"),
        ("c_45d", now_ms - 45 * day_ms, "Mid45Text"),
        ("c_1d", now_ms - 1 * day_ms, "New1Text"),
    ]
    for cid, st_ms, token_txt in specs:
        assert audio.save("phone", st_ms, _tone_ogg(3, 440), "audio/ogg") > 2.5
        conv = {
            "id": cid,
            "start": _iso(st_ms),
            "end": _iso(st_ms + 3000),
            "participants": ["我", "Alice"],
            "speech_s": 3.0,
            "sentences": 1,
            "source": "phone",
            "device": "phone",
        }
        with db.tx() as c:
            db.insert_conversation(c, conv)
            db.insert_sentences(c, [{"id": f"s_{cid}", "start": _iso(st_ms), "end": _iso(st_ms + 3000), "speaker": "Alice", "text": token_txt, "source": "phone", "engine": "volc"}])
            db.put_summary({"conversation": cid, "status": "done", "title": f"Title {cid}", "summary": f"Body {cid}", "todos": [{"id": f"{cid}:t1", "text": "follow up", "owner": "我"}]}, c)
            c.execute("INSERT INTO todo_marks VALUES (?, ?, ?, ?)", (f"{cid}:t1", cid, "done", _iso(st_ms)))
    # Set finalized_to past c_1d before sealing with drop_pieces=True, then add an unfinalized piece after finalized_to
    db.put_kv("finalized_to:phone", _iso(now_ms - 1 * day_ms + 10_000))
    for cid, _, _ in specs:
        _legacy_archive(cid, drop_pieces=True)

    live_ms = now_ms - 60_000  # 1 minute ago, NOT finalized yet
    assert audio.save("phone", live_ms, _tone_ogg(2, 500), "audio/ogg") > 1.5

    # Also add a profile and person entry that must NEVER be touched by audio retention
    with db.tx() as c:
        c.execute("INSERT OR REPLACE INTO profiles VALUES (?, ?)", ("Alice", json.dumps({"bio": "colleague"})))
        v = np.ones(192, dtype=np.float32)
        c.execute("INSERT OR REPLACE INTO people VALUES (?, ?, ?)", ("Alice", 1, db.blob(v)))

    # 1. Default forever: nothing deleted
    assert db.audio_retention_days() is None
    r_forever = trim.enforce_audio_retention(now_ms)
    assert r_forever["deleted_objects"] == 0 and r_forever["deleted_conv_audio"] == 0 and r_forever["deleted_pieces"] == 0
    assert (t.recordings / "audio/conv/c_100d.opus").is_file()

    # 2. 90-day retention: deletes ONLY c_100d audio; idempotent on repeat
    db.set_audio_retention_days(90)
    r_90 = trim.enforce_audio_retention(now_ms)
    assert r_90["deleted_conv_audio"] == 1
    assert not (t.recordings / "audio/conv/c_100d.opus").exists()
    assert (t.recordings / "audio/conv/c_45d.opus").is_file()
    assert (t.recordings / "audio/conv/c_1d.opus").is_file()
    r_90_again = trim.enforce_audio_retention(now_ms)
    assert r_90_again["deleted_objects"] == 0 and r_90_again["deleted_conv_audio"] == 0

    # 3. 30-day retention: deletes c_45d audio, keeps c_1d
    db.set_audio_retention_days(30)
    r_30 = trim.enforce_audio_retention(now_ms)
    assert r_30["deleted_conv_audio"] == 1
    assert not (t.recordings / "audio/conv/c_45d.opus").exists()
    assert (t.recordings / "audio/conv/c_1d.opus").is_file()

    # 4. 0-day retention: deletes finalized c_1d audio, SKIPS unfinalized live piece!
    db.set_audio_retention_days(0)
    r_0 = trim.enforce_audio_retention(now_ms)
    assert r_0["deleted_conv_audio"] == 1
    assert r_0["skipped_unfinalized"] >= 1
    assert not (t.recordings / "audio/conv/c_1d.opus").exists()
    assert db.conn().execute("SELECT count(*) FROM pieces WHERE start_ms = ?", (live_ms,)).fetchone()[0] == 1

    # No new per-conversation Opus objects in 0-day mode
    c_zero = {"id": "c_zero_new", "start": _iso(live_ms), "end": _iso(live_ms + 2000), "participants": ["我"], "speech_s": 2.0, "sentences": 1, "source": "phone", "device": "phone"}
    with db.tx() as c:
        db.insert_conversation(c, c_zero)
    seal.step()
    assert db.conversation_audio_rows("c_zero_new") == []
    assert not (t.recordings / "audio/conv/c_zero_new.opus").exists()

    # Once live_ms is finalized, 0-day cleanup removes it cleanly and idempotently
    db.put_kv("finalized_to:phone", _iso(now_ms))
    r_0_fin = trim.enforce_audio_retention(now_ms)
    assert r_0_fin["deleted_pieces"] == 1
    assert trim.enforce_audio_retention(now_ms)["deleted_objects"] == 0

    # Verify ALL transcripts, FTS, summaries, todos, and people profiles survived 100% intact
    c = db.conn()
    for cid, _, token_txt in specs:
        assert db.conversation(cid) is not None
        assert db.summary(cid)["title"] == f"Title {cid}"
        assert c.execute("SELECT count(*) FROM sentences_fts WHERE sentences_fts MATCH ?", (token_txt.lower(),)).fetchone()[0] == 1
        assert c.execute("SELECT count(*) FROM todo_marks WHERE conv = ?", (cid,)).fetchone()[0] == 1
    assert c.execute("SELECT count(*) FROM profiles WHERE name = 'Alice'").fetchone()[0] == 1
    assert c.execute("SELECT count(*) FROM people WHERE name = 'Alice'").fetchone()[0] == 1


def test_cross_tenant_delete_and_retention_isolation(tmp_path, monkeypatch):
    """Tenant A cannot delete Tenant B's conversation or affect Tenant B's retention policy."""
    ta = tenant.Tenant("ta", "tok-a", tmp_path / "ta", tmp_path / "ta/rec")
    tb = tenant.Tenant("tb", "tok-b", tmp_path / "tb", tmp_path / "tb/rec")
    monkeypatch.setattr(core, "TENANTS", [ta, tb])

    base_ms = int(dt.datetime(2026, 10, 6, 11, 0, 0).timestamp() * 1000)
    tenant.enter(ta)
    db.init()
    tenant.enter(tb)
    db.init()
    assert audio.save("phone", base_ms, _tone_ogg(2, 440), "audio/ogg") > 1.5
    with db.tx() as c:
        db.insert_conversation(c, {
            "id": "c_only_in_b",
            "start": _iso(base_ms),
            "end": _iso(base_ms + 2000),
            "participants": ["我"],
            "speech_s": 2.0,
            "sentences": 1,
            "source": "phone",
            "device": "phone",
        })
    _legacy_archive("c_only_in_b", drop_pieces=True)

    client = TestClient(server.app)
    assert client.put("/api/audio-retention", json={"audio_retention_days": 30}, headers={"Authorization": "Bearer tok-a"}).status_code == 200
    assert client.get("/api/audio-retention", headers={"Authorization": "Bearer tok-b"}).json()["audio_retention_days"] is None
    assert client.delete("/api/conversation/c_only_in_b", headers={"Authorization": "Bearer tok-a"}).status_code in (404, 405)

    tenant.enter(tb)
    assert db.conversation("c_only_in_b") is not None
    assert (tb.recordings / "audio/conv/c_only_in_b.opus").is_file()


def test_shared_long_piece_preserved_across_non_overlapping_convs(tmp_path, monkeypatch):
    """[P0-1] A single long piece spanning non-overlapping conversations A and B MUST NOT be deleted when A is
    removed internally or its legacy audio expires. B's audio remains intact and playable."""
    _setup_app_tenant(tmp_path, monkeypatch)
    base_ms = int(dt.datetime(2026, 10, 7, 10, 0, 0).timestamp() * 1000)
    # Single 12-second piece covering [10:00:00, 10:00:12]
    assert audio.save("phone", base_ms, _tone_ogg(12, 440), "audio/ogg") > 11.5

    # Non-overlapping conversations A [0..4s] and B [8..12s] inside the SAME piece!
    conv_a = {"id": "c_shared_a", "start": _iso(base_ms), "end": _iso(base_ms + 4000), "participants": ["我"], "speech_s": 4.0, "sentences": 1, "source": "phone", "device": "phone"}
    conv_b = {"id": "c_shared_b", "start": _iso(base_ms + 8000), "end": _iso(base_ms + 12000), "participants": ["我"], "speech_s": 4.0, "sentences": 1, "source": "phone", "device": "phone"}
    with db.tx() as c:
        db.insert_conversation(c, conv_a)
        db.insert_conversation(c, conv_b)
    db.put_kv("finalized_to:phone", _iso(base_ms + 20_000))

    # A's old archive and B's shared source can coexist.
    _legacy_archive("c_shared_a")
    assert db.conn().execute("SELECT count(*) FROM pieces WHERE start_ms = ?", (base_ms,)).fetchone()[0] == 1

    # Only A's archive expires. The piece spans the cutoff and still belongs to B.
    db.set_audio_retention_days(30)
    res = trim.enforce_audio_retention(base_ms + 5000 + 30 * 86400_000)
    assert res["deleted_conv_audio"] == 1 and res["deleted_pieces"] == 0
    assert db.conn().execute("SELECT count(*) FROM pieces WHERE start_ms = ?", (base_ms,)).fetchone()[0] == 1

    # 3. Hard-deleting A must STILL keep the shared piece so B's audio plays cleanly!
    res = db.delete_conversation("c_shared_a")
    assert res is not None and res["counts"]["pieces"] == 0
    assert db.conn().execute("SELECT count(*) FROM pieces WHERE start_ms = ?", (base_ms,)).fetchone()[0] == 1
    wav_b = audio.cut(dt.datetime.fromisoformat(conv_b["start"]), dt.datetime.fromisoformat(conv_b["end"]), "wav", "phone")
    assert wav_b is not None and len(wav_b) > 44


def test_delete_conversation_scrubs_episodes_profiles_recaps_kv_and_underscore_ids(tmp_path, monkeypatch):
    """[P0-2 + P2] Hard deletion removes active & unmerged episodes (+ their todo_marks/gate/auto/same),
    scrubs deleted-conv references from profiles.body, clears cached kv['recap:{day}'], cleans curations.parts
    & split/curated kv keys, and never wildcard-collides on '_' in conversation IDs."""
    t = _setup_app_tenant(tmp_path, monkeypatch)
    day = "2026-10-08"
    a_ms = int(dt.datetime(2026, 10, 8, 10, 0, 0).timestamp() * 1000)
    b_ms = int(dt.datetime(2026, 10, 8, 10, 20, 0).timestamp() * 1000)
    c_ms = int(dt.datetime(2026, 10, 8, 11, 0, 0).timestamp() * 1000)

    c_del = {"id": "c_1", "start": _iso(a_ms), "end": _iso(a_ms + 3000), "participants": ["我", "Alice", "Bob"], "speech_s": 3.0, "sentences": 1, "source": "phone", "device": "phone"}
    # ID 'cX1' would match SQL LIKE 'c_1:%' if '_' were not handled with exact substr()!
    c_wild = {"id": "cX1", "start": _iso(c_ms), "end": _iso(c_ms + 3000), "participants": ["我"], "speech_s": 3.0, "sentences": 1, "source": "phone", "device": "phone"}
    c_sib = {"id": "c_sib", "start": _iso(b_ms), "end": _iso(b_ms + 3000), "participants": ["我", "Alice"], "speech_s": 3.0, "sentences": 1, "source": "phone", "device": "phone"}

    with db.tx() as c:
        for conv in (c_del, c_sib, c_wild):
            db.insert_conversation(c, conv)
        db.put_summary({"conversation": "c_1", "status": "done", "title": "SecretTitleDel", "summary": "SecretBodyDel", "todos": []}, c)
        db.put_summary({"conversation": "c_sib", "status": "done", "title": "KeepTitleSib", "summary": "KeepBodySib", "todos": [{"id": "c_sib:t1", "text": "sib todo", "owner": "我"}]}, c)

        # Active episode + already-unmerged episode both referencing c_1, plus episode-scoped todo_marks/gate/auto/same
        db.put_episode(
            {"id": "ep_act", "device": "phone", "start": c_del["start"], "end": c_sib["end"], "participants": ["我", "Alice"], "speech_s": 6.0, "sentences": 2, "status": "active",
             "summary": {"title": "ActiveEpWithSecret", "todos": [{"id": "ep_act:t1", "text": "ep todo", "source_todo_ids": ["c_sib:t1"]}]}},
            ["c_1", "c_sib"],
            c=c,
        )
        db.put_episode(
            {"id": "ep_unm", "device": "phone", "start": c_del["start"], "end": c_sib["end"], "participants": ["我", "Alice"], "speech_s": 6.0, "sentences": 2, "status": "unmerged",
             "summary": {"title": "OldUnmergedEpSecret"}},
            ["c_1", "c_sib"],
            c=c,
        )
        c.execute("INSERT INTO todo_marks VALUES (?, ?, 'done', ?)", ("ep_act:t1", "ep_act", _iso(a_ms)))
        c.execute("INSERT INTO todo_gate VALUES (?, ?, 'keep', NULL, 'now', 'open', 'me', 'self', 'high', '', 'm', 1, 0, ?, NULL)", ("ep_act:t1", "ep_act", _iso(a_ms)))
        c.execute("INSERT INTO todo_auto VALUES (?, ?, 'done', 'r', ?, 's1', ?, '我', 'q', 'm', ?, NULL)", ("ep_act:t1", "ep_act", "ep_act", _iso(a_ms), _iso(a_ms)))
        c.execute("INSERT INTO todo_same VALUES (?, ?, 'm', ?)", ("ep_act:t1", "c_sib:t1", _iso(a_ms)))

        # Wildcard decoy rows on cX1 that MUST NOT be deleted when c_1 is deleted!
        c.execute("INSERT INTO apart VALUES (?, ?)", ("cX1|S1", "grp-wild"))
        c.execute("INSERT INTO todo_marks VALUES (?, ?, 'done', ?)", ("cX1:t1", "cX1", _iso(c_ms)))
        c.execute("INSERT INTO todo_gate VALUES (?, ?, 'keep', NULL, 'now', 'open', 'me', 'self', 'high', '', 'm', 1, 0, ?, NULL)", ("cX1:t1", "cX1", _iso(c_ms)))

        # Profiles: Alice has 1 deleted-conv fact + 1 surviving-conv fact; Bob has ONLY deleted-conv fact
        alice_prof = {
            "name": "Alice",
            "who": "Colleague",
            "who_src": [{"id": "E1", "conv": "c_sib"}],
            "facts": [
                {"text": "SecretDeletedFact", "src": [{"id": "E2", "conv": "c_1"}]},
                {"text": "SurvivingFact", "src": [{"id": "E3", "conv": "c_sib"}]},
            ],
            "recent": [],
            "mentions": [],
            "open": [],
        }
        bob_prof = {
            "name": "Bob",
            "who": "OnlyFromDeletedConv",
            "who_src": [{"id": "E1", "conv": "c_1"}],
            "facts": [{"text": "BobSecret", "src": [{"id": "E1", "conv": "c_1"}]}],
            "recent": [],
            "mentions": [],
            "open": [],
        }
        c.execute("INSERT INTO profiles VALUES (?, ?)", ("Alice", json.dumps(alice_prof)))
        c.execute("INSERT INTO profiles VALUES (?, ?)", ("Bob", json.dumps(bob_prof)))

        # Cached recap holding deleted conversation headline/highlight
        db.put_kv(f"recap:{day}", {
            "date": day,
            "conversations": 2,
            "headline": "Headline containing SecretTitleDel",
            "highlights": [{"text": "SecretHighlight", "conv": "c_1"}],
            "todos": [],
            "people": [{"who": "Bob", "note": "SecretNote"}],
        }, c)

        # Extra kv keys + curation.parts referencing c_1
        db.put_kv("split_checked:c_1", 1, c)
        db.put_kv("curated_depth:c_1", 1, c)
        db.put_kv("curated_checked:c_1", 1, c)
        db.add_curation("c_parent", "phone", "s1", 0, "extract", [], [], ["c_1", "c_sib"], [], "split", c=c)

    client = TestClient(server.app)
    hdr = {"Authorization": f"Bearer {t.token}"}
    assert client.delete("/api/conversation/c_1", headers=hdr).status_code in (404, 405)
    assert db.delete_conversation("c_1") is not None

    # 1. Both active & unmerged episodes + their todo tables are 0 residual
    assert client.get("/api/episode/ep_act", headers=hdr).status_code == 404
    assert client.get("/api/episode/ep_unm", headers=hdr).status_code == 404
    c = db.conn()
    assert c.execute("SELECT count(*) FROM episodes WHERE id IN ('ep_act', 'ep_unm')").fetchone()[0] == 0
    assert c.execute("SELECT count(*) FROM todo_marks WHERE conv = 'ep_act'").fetchone()[0] == 0
    assert c.execute("SELECT count(*) FROM todo_gate WHERE conv = 'ep_act'").fetchone()[0] == 0
    assert c.execute("SELECT count(*) FROM todo_auto WHERE conv = 'ep_act'").fetchone()[0] == 0
    assert c.execute("SELECT count(*) FROM todo_same WHERE id = 'ep_act:t1'").fetchone()[0] == 0
    # Surviving sibling inherited ep_act:t1's done mark
    assert c.execute("SELECT mark FROM todo_marks WHERE id = 'c_sib:t1'").fetchone()[0] == "done"

    # 2. Profiles: Bob removed completely; Alice scrubbed of SecretDeletedFact while keeping SurvivingFact
    bob_resp = client.get("/api/person/Bob", headers=hdr).json()
    assert bob_resp.get("profile") is None
    alice_resp = client.get("/api/person/Alice", headers=hdr).json()
    assert alice_resp["profile"]["facts"] == [{"text": "SurvivingFact", "src": [{"id": "E3", "conv": "c_sib"}]}]
    assert "SecretDeletedFact" not in json.dumps(alice_resp)

    # 3. Cached recap cleared -> GET /api/recap?date=... has 0 deleted text
    assert db.kv(f"recap:{day}") is None
    recap_resp = client.get(f"/api/recap?date={day}", headers=hdr).json()
    assert "SecretTitleDel" not in json.dumps(recap_resp)
    assert "SecretHighlight" not in json.dumps(recap_resp)

    # 4. Extra kv keys & curations.parts cleaned; wildcard decoy cX1 untouched!
    assert db.kv("split_checked:c_1") is None
    assert db.kv("curated_depth:c_1") is None
    assert db.kv("curated_checked:c_1") is None
    parts_after = json.loads(c.execute("SELECT parts FROM curations WHERE conv = 'c_parent'").fetchone()[0])
    assert parts_after == ["c_sib"]
    assert c.execute("SELECT count(*) FROM apart WHERE voice = 'cX1|S1'").fetchone()[0] == 1
    assert c.execute("SELECT count(*) FROM todo_marks WHERE id = 'cX1:t1'").fetchone()[0] == 1
    assert c.execute("SELECT count(*) FROM todo_gate WHERE todo = 'cX1:t1'").fetchone()[0] == 1


def test_zero_day_defers_until_finalized_and_does_not_upload(tmp_path, monkeypatch):
    _setup_app_tenant(tmp_path, monkeypatch)
    mem = MemoryS3()
    monkeypatch.setattr(store, "STORAGE", "s3")
    monkeypatch.setattr(store, "_s3", mem)
    base_ms = int(dt.datetime(2026, 10, 9, 10).timestamp() * 1000)
    db.set_audio_retention_days(0)
    assert audio.save("phone", base_ms, _tone_ogg(2), "audio/ogg") > 1.5
    db.conn().execute("UPDATE store_objects SET seal_at=0")
    seal.step()
    assert not mem.puts
    assert trim.enforce_audio_retention(base_ms + 5000)["deleted_pieces"] == 0
    db.put_kv("finalized_to:phone", _iso(base_ms + 5000))
    assert trim.enforce_audio_retention(base_ms + 5000)["deleted_pieces"] == 1
    assert trim.enforce_audio_retention(base_ms + 5000)["deleted_objects"] == 0
    assert not seal.due()
    assert not mem.puts


def test_hourly_backoff_independent_and_no_per_conversation_writes(tmp_path, monkeypatch):
    t = _setup_app_tenant(tmp_path, monkeypatch)
    mem = MemoryS3()
    monkeypatch.setattr(store, "STORAGE", "s3")
    monkeypatch.setattr(store, "_s3", mem)
    monkeypatch.setenv("SEAL_MODE", "conv")  # retired setting cannot turn the legacy writer back on
    base = int(dt.datetime(2026, 10, 9, 10).timestamp() * 1000)
    for i in range(3):
        assert audio.save("phone", base + 3600000 * i, _tone_ogg(2), "audio/ogg") > 1.5
    paths = [r[0] for r in db.conn().execute("SELECT path FROM pieces ORDER BY start_ms")]
    db.conn().execute("UPDATE store_objects SET seal_at=0")
    write, attempted = mem.write, []

    def flaky(path, *args, **kw):
        attempted.append(path)
        if path in paths[:2]:
            raise store.Unreachable("test outage")
        return write(path, *args, **kw)

    monkeypatch.setattr(mem, "write", flaky)
    seal.step()
    assert sorted(attempted) == sorted(paths)
    assert set(t.store_retry) == set(paths[:2])
    assert mem.exists(paths[2])
    assert db.conn().execute("SELECT count(*) FROM conversation_audio").fetchone()[0] == 0
    attempted.clear()
    seal.step()
    assert not attempted
    monkeypatch.setattr(mem, "write", write)
    t.store_retry.clear()
    seal.step()
    assert all(mem.exists(path) for path in paths)


def test_seal_drop_pieces_preserves_piece_extending_past_finalized_to(tmp_path, monkeypatch):
    """[P1-2] When conv_A closes and is sealed with drop_pieces=True, a piece whose tail extends past
    finalized_to (untranscribed audio for a future conversation B) MUST be preserved."""
    t = _setup_app_tenant(tmp_path, monkeypatch)
    base_ms = int(dt.datetime(2026, 10, 9, 12, 0, 0).timestamp() * 1000)
    # 12-second piece [12:00:00, 12:00:12]; conv_A is [12:00:00, 12:00:04]; finalized_to is 12:00:05
    assert audio.save("phone", base_ms, _tone_ogg(12, 440), "audio/ogg") > 11.5
    with db.tx() as c:
        db.insert_conversation(c, {"id": "c_head", "start": _iso(base_ms), "end": _iso(base_ms + 4000), "participants": ["我"], "speech_s": 4.0, "sentences": 1, "source": "phone", "device": "phone"})
    db.put_kv("finalized_to:phone", _iso(base_ms + 5000))

    res = _legacy_archive("c_head")
    assert res["parts"] == 1 and (t.recordings / "audio/conv/c_head.opus").is_file()
    db.set_audio_retention_days(0)
    assert trim.enforce_audio_retention(base_ms + 20000)["deleted_pieces"] == 0
    # Piece tail [12:00:05, 12:00:12] is NOT finalized -> piece MUST NOT be deleted!
    assert db.conn().execute("SELECT count(*) FROM pieces WHERE start_ms = ?", (base_ms,)).fetchone()[0] == 1

    # Once finalized_to advances past 12:00:12 (and no open late_spans), exclusive piece can be dropped cleanly.
    db.put_kv("finalized_to:phone", _iso(base_ms + 15_000))
    assert trim.enforce_audio_retention(base_ms + 20000)["deleted_pieces"] == 1
    assert db.conn().execute("SELECT count(*) FROM pieces WHERE start_ms = ?", (base_ms,)).fetchone()[0] == 0


def test_audio_samples_single_arg_monkeypatch_compat(tmp_path, monkeypatch):
    """[P0] Default apply_gain=True paths in audio.cut/fresh/piece_window invoke audio.samples(p) with a single
    positional argument, preserving compatibility with tests that monkeypatch audio.samples with `lambda p: ...`."""
    _setup_app_tenant(tmp_path, monkeypatch)
    base_ms = int(dt.datetime(2026, 10, 9, 14, 0, 0).timestamp() * 1000)
    assert audio.save("phone", base_ms, _tone_ogg(2, 440), "audio/ogg") > 1.5
    p = db.conn().execute("SELECT * FROM pieces WHERE start_ms = ?", (base_ms,)).fetchone()
    synth = np.full(2 * audio.SR, 1000, dtype=np.int16)
    monkeypatch.setattr(audio, "samples", lambda piece: synth)

    got = audio.fresh(p, 0.0)
    assert got is not None and len(got[1]) == len(synth)
    win = audio.piece_window(p, 0, audio.SR)
    assert win is not None and len(win) == audio.SR
    pcm = audio.cut(dt.datetime.fromtimestamp(base_ms / 1000), dt.datetime.fromtimestamp((base_ms + 2000) / 1000), "pcm", "phone")
    assert pcm is not None and np.abs(pcm).max() == 1000


def test_conv_audio_cut_pad_boundary_across_slices(tmp_path, monkeypatch):
    """[P1-2] audio.cut() includes the preceding slice's 200 ms pad audio when cut starts right on a slice boundary."""
    _setup_app_tenant(tmp_path, monkeypatch)
    base_ms = int(dt.datetime(2026, 10, 10, 10, 0, 0).timestamp() * 1000)
    assert audio.save("phone", base_ms, _tone_ogg(6, 440), "audio/ogg") > 5.5
    with db.tx() as c:
        db.insert_conversation(c, {"id": "c_pad", "start": _iso(base_ms), "end": _iso(base_ms + 6000), "participants": ["我"], "speech_s": 6.0, "sentences": 1, "source": "phone", "device": "phone"})
    db.put_kv("finalized_to:phone", _iso(base_ms + 10_000))
    res = _legacy_archive("c_pad", slice_s=3, drop_pieces=True)
    assert res["parts"] == 2

    # Cut starting EXACTLY at slice-2 start (base_ms + 3000) with default pad_ms=200 -> first 200ms (3200 samples)
    # come from slice 1 and MUST be non-silent!
    pcm = audio.cut(
        dt.datetime.fromtimestamp((base_ms + 3000) / 1000),
        dt.datetime.fromtimestamp((base_ms + 5000) / 1000),
        "pcm",
        device="phone",
        pad_ms=200,
    )
    assert pcm is not None
    pre_pad = pcm[: int(0.18 * audio.SR)]  # inside the 200 ms pre-pad from slice 1
    assert np.abs(pre_pad).max() > 500


def test_retention_strict_containment_for_partial_long_piece(tmp_path, monkeypatch):
    """[P1-3] A 10-second piece that only contains a 3-second closed conversation (with no finalized_to)
    is NOT considered fully finalized and is skipped by enforce_audio_retention."""
    _setup_app_tenant(tmp_path, monkeypatch)
    now_ms = int(dt.datetime(2026, 12, 28, 12, 0, 0).timestamp() * 1000)
    old_ms = now_ms - 45 * 86400_000
    assert audio.save("phone", old_ms, _tone_ogg(10, 440), "audio/ogg") > 9.5
    with db.tx() as c:
        db.insert_conversation(c, {"id": "c_partial", "start": _iso(old_ms), "end": _iso(old_ms + 3000), "participants": ["我"], "speech_s": 3.0, "sentences": 1, "source": "phone", "device": "phone"})

    db.set_audio_retention_days(30)
    res = trim.enforce_audio_retention(now_ms)
    assert res["deleted_pieces"] == 0 and res["skipped_unfinalized"] == 1
    assert db.conn().execute("SELECT count(*) FROM pieces WHERE start_ms = ?", (old_ms,)).fetchone()[0] == 1


def test_db_invalidate_path_cross_thread(tmp_path, monkeypatch):
    """db.invalidate_path(path) closes the cached connection on the calling thread AND evicts stale handles
    in worker threads on their next conn() call (both same-path access and piggyback sweep on another tenant)."""
    import threading

    t1 = tenant.Tenant("inv1", "tok1", tmp_path / "inv1", tmp_path / "inv1/rec")
    t2 = tenant.Tenant("inv2", "tok2", tmp_path / "inv2", tmp_path / "inv2/rec")
    monkeypatch.setattr(core, "TENANTS", [t1, t2])
    tenant.enter(t1)
    db.init()
    tenant.enter(t2)
    db.init()

    seen: dict[str, int] = {}
    ready = threading.Event()
    proceed = threading.Event()
    done = threading.Event()

    def worker():
        tenant.enter(t1)
        c1 = db.conn()
        seen["before_id"] = id(c1)
        ready.set()
        proceed.wait(timeout=5)
        # Switch to t2 first -> piggyback sweep closes invalidated t1 handle!
        tenant.enter(t2)
        db.conn()
        seen["t1_still_cached_after_sweep"] = int(t1.db in getattr(db._local, "c", {}))
        # Re-entering t1 opens a brand-new connection object
        tenant.enter(t1)
        c2 = db.conn()
        seen["after_id"] = id(c2)
        db.close_thread()
        done.set()

    th = threading.Thread(target=worker)
    th.start()
    assert ready.wait(timeout=5)
    # Invalidate t1.db from main thread
    db.invalidate_path(t1.db)
    assert t1.db not in getattr(db._local, "c", {})
    proceed.set()
    assert done.wait(timeout=5)
    th.join(timeout=5)

    assert seen["t1_still_cached_after_sweep"] == 0
    assert seen["after_id"] != seen["before_id"]


