"""Optional word-level diarization. Model-free tests, including the two real SQLite writers."""
import datetime as dt
import json
import time

import anyio
import numpy as np
import pytest

from alldayrec import audio, core, db, device_pipeline, diarist, infer, late, late_merge, nemotron, tenant, transcript
from test_backlog import DEVICE, SR, flac, rig, save, tone
from test_late_audio import D, ms, span


def sentence(start, words):
    tokens = []
    for text, duration in words:
        tokens.append(dict(start_ms=start, end_ms=start + duration, text=text))
        start += duration
    return dict(text="".join(w["text"] for w in tokens), words=tokens, speaker="same",
                start_ms=tokens[0]["start_ms"], end_ms=start)


def example(length=280):
    return sentence(500, [("Red", 5200), ("!", length), ("Blue", 5500)])


def aba(x, bounds):
    assert len(bounds) == 3
    return [0, 1, 0]


def test_disabled_by_default_and_pinned_when_enabled(tmp_path, monkeypatch):
    monkeypatch.delenv("DIAR_ENGINE", raising=False)
    monkeypatch.setattr(infer, "DIR", tmp_path)
    monkeypatch.setattr(infer, "download", lambda *a: pytest.fail("unexpected model download"))
    assert nemotron.load(None) is None
    monkeypatch.setenv("DIAR_ENGINE", "other")
    with pytest.raises(SystemExit, match="DIAR_ENGINE"):
        nemotron.load(None)
    monkeypatch.setenv("DIAR_ENGINE", "nemotron")
    (tmp_path / nemotron.FRONT).write_bytes(b"bad file")
    with pytest.raises(SystemExit, match="sha256"):
        nemotron.load(None)


def test_opt_in_can_be_limited_to_one_tenant(tmp_path, monkeypatch):
    monkeypatch.setitem(core.state, "diarize", aba)
    monkeypatch.setenv("DIAR_TENANTS", "sample, beta")
    for key in ("beta", "beta2"):
        t = tenant.Tenant(key, "", tmp_path, tmp_path)
        assert tenant.call(t, core.diarizer) is (aba if key == "beta" else None)


@pytest.mark.parametrize("duration", [60, 280, 1300])
def test_distinct_even_with_identical_voiceprints_and_no_bank(duration):
    dia = diarist.Diarist({})
    segs = [example(duration)]
    x = np.ones(13 * SR, np.int16)
    marks = transcript.label_sentences(dia, lambda y: np.array([1., 0.]), segs, x, diarize=aba)
    a, b, c = [g["speaker"] for g in segs]
    assert a == c != b and "S?" not in (a, b)
    assert [g["text"] for g in segs] == ["Red", "!", "Blue"]
    assert [g["engine_speaker"] for g in segs] == ["same"] * 3
    assert (marks[1] is None) == (duration < 100)
    assert not dia.people
    dia.rollback((0, 0))
    assert not dia.E and not dia.ids and dia.nid == 0


def test_close_can_share_a_name_across_pieces_but_not_across_tracks():
    voice = np.array([1., 0.])
    # Track numbers swap on the second piece. An unembeddable token belongs to the second track.
    tracks = [(1, 0), (1, 1), (1, 0), (2, 1), (2, 0), (2, 1)]
    vectors = [voice, voice, voice, voice, None, voice]
    out = diarist.relabel(vectors, [3., .28, 4., 3., .08, 4.], {"owner": voice}, tracks, tracks=tracks)
    assert out[0] == out[2] == out[3] == out[5] == "我"
    assert all(s.startswith("S") and s != "S?" for s in (out[1], out[4]))


def test_unusable_words_fallback_and_music(caplog):
    x = np.ones(3 * SR, np.int16)
    embed = lambda y: np.array([1., 0.])
    g = sentence(0, [("hello", 500), (" world", 500)])
    other = dict(g, text="no times")
    other.pop("words")
    d = diarist.Diarist({})
    # No model invocation without word timestamps. Inference failure keeps the old pipeline.
    transcript.label_sentences(d, embed, [other], x, diarize=lambda *_: pytest.fail("no words"))
    def fail(*args):
        raise RuntimeError("private input")
    transcript.label_sentences(d, embed, [g], x, diarize=fail)
    assert "track" not in g and "legacy splitting" in caplog.text and "private input" not in caplog.text
    s = [dict(g)]
    transcript.label_sentences(d, embed, s, x, music=lambda y: True, diarize=lambda *_: [0, 1])
    assert len(s) == 1 and s[0]["music"] and s[0]["speaker"] == "S?"


def test_space_and_original_timing():
    x = np.ones(3 * SR, np.int16)
    g = sentence(0, [("one", 900), (" ", 200), ("two", 900)])
    parts = transcript._tracked_parts([g], x, lambda *a: [1, 2, 3])[0]
    assert [p["text"] for p in parts] == ["one ", "two"]
    assert [p["start_ms"] for p in parts] == [0, 1100]
    assert [p["track"] for p in parts] == [1, 3]
    assert not transcript._tracked_parts([dict(g, text="corrected")], x, aba)


def test_weak_island_and_overlap_are_not_strong_interjections():
    q = np.zeros((300, 8))
    q[:, 0] = .97
    q[120:170, :2] = [.1, .65]
    assert nemotron._smooth(q).argmax(1).max() == 0
    q[120:170, 1] = .9
    assert nemotron._smooth(q).argmax(1)[140] == 1
    t = np.arange(300) * 10 + 5
    words = np.array([[0, 1200], [1200, 1700], [1700, 3000]])
    assert nemotron.assign(t, q, words) == [0, 1, 0]
    q[120:170, 0] = .75
    assert nemotron.assign(t, q, words) == [0, 0, 0]


def test_weak_piece_uses_local_channel_alignment(monkeypatch):
    # Same physical speaker changes the local index across two 10-second windows.
    order = iter([1, 2])
    def segment(x):
        logits = np.full((transcript.SEG_FRAMES, 7), -100., dtype=np.float32)
        logits[:, next(order)] = 0.
        return logits
    model = nemotron.Engine(None, None, None, segment)
    monkeypatch.setattr(model, "frames", lambda x: np.zeros((1500, 8)))
    assert model(np.ones(15 * SR, np.int16), np.array([[20, 920], [14000, 14600]])) == [0, 0]
    assert next(order, None) is None


def test_lookahead_appears_only_once_and_cache_is_per_call():
    calls = []
    class Front:
        def run(self, _, feed):
            n = (feed["audio"].shape[1] - 512) // 160
            return [np.zeros((1, n, 128), np.float32)]

    class Step:
        def run(self, _, feed):
            cache, n = feed["cache_embeds"].shape[1], feed["features"].shape[1] // 8
            calls.append((cache, n))
            p = np.zeros((1, (cache + n) * 8, 8), np.float32)
            p[:, cache * 8:, (len(calls) - 1) % 3] = 1.
            return np.zeros((1, n, 512), np.float32), p, p[:, ::8]
    m = nemotron.Engine(Front(), Step(), np.zeros(512), None)
    x = np.zeros(60 * SR, np.int16)
    for _ in range(2):
        p = m.frames(x)
        assert p.shape == (6000, 8)
        assert [int(p[i].argmax()) for i in (0, 2719, 2720, 5439, 5440)] == [0, 0, 1, 1, 2]
    assert calls == [(0, 380), (304, 380), (304, 70)] * 2


@pytest.mark.parametrize("backfill", [False, True])
def test_identical_voices_through_storage_close_and_replay(tmp_path, monkeypatch, backfill):
    async def provider(x, partial=None):
        return [example()]
    rig(tmp_path, monkeypatch, provider)
    tenant.T().watch_until = 0
    tenant.T().seg_emb = True
    monkeypatch.setitem(core.state, "diarize", aba)
    monkeypatch.delenv("DIAR_TENANTS", raising=False)
    body = flac(tone(1, 13))
    if backfill:
        audio.save(D, ms(0), body, "audio/flac")
        job = span(0, 13)
        anyio.run(late.process, job)
        anyio.run(late.process, job)
    else:
        base = dt.datetime.fromtimestamp(round(time.time()) - 60)
        save(base, body)
        db.put_kv(f"end_at:{DEVICE}", core.iso(base + dt.timedelta(seconds=13)))
        async def run():
            async with anyio.create_task_group() as tg:
                tg.start_soon(device_pipeline.pipeline, DEVICE)
                with anyio.fail_after(20):
                    while not db.conversations():
                        await anyio.sleep(.05)
                tg.cancel_scope.cancel()
        anyio.run(run)
        trace = json.loads(next(tmp_path.glob("*.passes.jsonl")).read_text().splitlines()[0])
        assert len(trace["segs"]) == db.conn().execute("SELECT count(*) FROM seg_emb").fetchone()[0] == 3
    rows = db.sentences("", "z")
    assert [r["text"] for r in rows] == ["Red", "!", "Blue"]
    a, b, c = [r["speaker"] for r in rows]
    assert a == c != b and "S?" not in (a, b)
    assert len(db.conversations()) == 1
    assert set(db.conversations()[0]["participants"]) == {a, b}


def test_attaching_late_tracks_reserves_each_target_once(monkeypatch):
    monkeypatch.setitem(core.state, "diarize", aba)
    monkeypatch.delenv("DIAR_TENANTS", raising=False)
    e = np.array([1., 0.])
    m = late_merge.label_map(["S1", "S2"], {"S1": e, "S2": e}, {"S1": e}, {"S1"})
    assert m["S1"] != m["S2"]
    m = late_merge.label_map(["S1", "我"], {"S1": e}, {"我": e}, {"我"})
    assert m["S1"] != "我"


def test_invalid_word_timestamp_preserves_text_and_bypasses_both_splitters():
    g = example()
    g["words"][0].pop("end_ms")
    g["text"] = "corrected text"
    ss = [g]
    def fail(*args):
        pytest.fail("must not split malformed words")
    transcript.label_sentences(diarist.Diarist({}), lambda x: np.ones(2), ss, np.ones(12 * SR), turns=fail, diarize=fail)
    assert [z["text"] for z in ss] == ["corrected text"]


def test_no_weak_merge_with_an_uncertain_neighbour_or_long_interruption():
    q = np.zeros((300, 8))
    q[:, 0] = .96
    q[110:200, :2] = [.1, .67]
    assert nemotron._smooth(q)[150].argmax() == 1
    q[180:, :2] = [.78, .04]
    assert nemotron._smooth(q)[150].argmax() == 1


def test_bad_frame_scores_do_not_reach_tracks():
    class Front:
        def run(self, _, feed):
            return [np.zeros((1, 100, 128), np.float32)]

    class Step:
        def run(self, _, feed):
            return None, np.full((1, 104, 8), np.nan), None

    m = nemotron.Engine(Front(), Step(), None, None)
    with pytest.raises(ValueError, match="invalid Nemotron"):
        m.frames(np.ones(SR, np.int16))


def test_model_fetch_is_opt_in_and_checked_on_reuse(tmp_path, monkeypatch):
    import hashlib
    monkeypatch.setenv("DIAR_ENGINE", "nemotron")
    monkeypatch.setattr(infer, "DIR", tmp_path)
    bodies = {k: k.encode() for k, _ in nemotron.FILES}
    bodies[nemotron.CONFIG] = json.dumps({"silence_embed": [0.] * 512}).encode()
    digests = {k: hashlib.sha256(v).hexdigest() for k, v in bodies.items()}
    monkeypatch.setattr(nemotron, "FILES", tuple(digests.items()))
    calls = []

    def download(url, path, sha):
        calls.append(path.name)
        assert sha == digests[path.name] and url == nemotron.BASE + path.name
        path.write_bytes(bodies[path.name])

    monkeypatch.setattr(infer, "download", download)
    monkeypatch.setattr(infer, "session", lambda name, threads: name)
    for _ in range(2):
        engine = nemotron.load(None)
        assert engine.step == nemotron.STEP and engine.silence.shape == (512,)
    assert sorted(calls) == sorted(bodies)
    (tmp_path / nemotron.STEP).write_bytes(b"truncated")
    with pytest.raises(SystemExit, match="sha256"):
        nemotron.load(None)
