"""Optional word-level diarization. Model-free tests, including the two real SQLite writers."""
import datetime as dt
import http.client
import io
import json
import logging
import time

import anyio
import numpy as np
import pytest

from alldayrec import audio, core, db, device_pipeline, diarist, infer, late, late_merge, nemotron, tenant, transcript
from test_backlog import DEVICE, SR, rig, save, tone, wav
from test_late_audio import A, D, conv, ms, row, span


def sentence(start, words):
    tokens = []
    for text, duration in words:
        tokens.append(dict(start_ms=start, end_ms=start + duration, text=text))
        start += duration
    return dict(text="".join(w["text"] for w in tokens), words=tokens, speaker="same",
                start_ms=tokens[0]["start_ms"], end_ms=start)


def example(length=280):
    return sentence(500, [("Red", 5200), ("!", length), ("Blue", 5500)])


def aba(x, bounds, trace=None):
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
    assert len(s) == 2 and all(part["music"] for part in s)
    assert [part["track"] for part in s] == [0, 1]
    assert len({part["speaker"] for part in s}) == 2 and all(part["speaker"] != "S?" for part in s)
    assert "".join(part["text"] for part in s) == g["text"]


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
    calls.clear()
    assert m.frames(x[:35 * SR]).shape == (3500, 8)
    assert calls == [(0, 438)]  # no cache boundary on a piece under 40 seconds


@pytest.mark.parametrize("backfill", [False, True], ids=["live", "late"])
@pytest.mark.parametrize("enabled", [True, False], ids=["allowed", "excluded"])
def test_identical_voices_through_storage_close_and_replay(tmp_path, monkeypatch, backfill, enabled):
    async def provider(x, partial=None):
        return [example()]
    rig(tmp_path, monkeypatch, provider)
    tenant.T().watch_until = 0
    tenant.T().seg_emb = True
    def frames(x):
        if not enabled:
            pytest.fail("unlisted tenant reached Nemotron")
        q = np.zeros((len(x) // 160, 8))
        q[:, 3], q[:, 1] = .9326, .1432
        q[570:598, 3], q[570:598, 1] = .1234, .9567
        return q

    model = nemotron.Engine(None, None, None, None)
    monkeypatch.setattr(model, "frames", frames)
    monkeypatch.setitem(core.state, "diarize", model)
    monkeypatch.setenv("DIAR_TENANTS", tenant.T().id if enabled else "another")
    body = wav(tone(1, 13))
    if backfill:
        audio.save(D, ms(0), body, "audio/wav")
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
                    while db.kv(f"end_at:{DEVICE}") or not db.sentences("", "z"):
                        await anyio.sleep(.05)
                tg.cancel_scope.cancel()
        anyio.run(run)
    trace = json.loads(next(tmp_path.glob("*.passes.jsonl")).read_text().splitlines()[0])
    rows = db.sentences("", "z")
    words = [w for g in trace["segs"] for w in g["words"]]
    if not enabled:
        assert "diarization" not in trace and all("track_top2" not in w for w in words)
        assert [r["text"] for r in rows] == ["Red!Blue"]
        return
    assert trace["diarization"] == {"pyannote_reviewed": False, "adjusted": False}
    assert [w["track_top2"] for w in words] == [
        [[3, .933], [1, .143]], [[1, .957], [3, .123]], [[3, .933], [1, .143]]]
    if not backfill:
        assert len(trace["segs"]) == db.conn().execute("SELECT count(*) FROM seg_emb").fetchone()[0] == 3
    assert [r["text"] for r in rows] == ["Red", "!", "Blue"]
    a, b, c = [r["speaker"] for r in rows]
    assert a == c != b and "S?" not in (a, b)
    assert len(db.conversations()) == 1
    assert set(db.conversations()[0]["participants"]) == {a, b}


def test_attaching_late_tracks_reserves_each_target_once(monkeypatch):
    monkeypatch.setitem(core.state, "diarize", aba)
    monkeypatch.delenv("DIAR_TENANTS", raising=False)
    e = np.array([1., 0.])
    m = late_merge.label_map(["S1", "S2"], {"S1": e, "S2": e}, {"S1": e}, {"S1"}, tracked={"S1", "S2"})
    assert m["S1"] != m["S2"]
    m = late_merge.label_map(["S1", "我"], {"S1": e}, {"我": e}, {"我"}, tracked={"S1", "我"})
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


@pytest.mark.parametrize("owner", [False, True])
def test_short_replies_keep_their_match_across_pieces(owner):
    voice = np.array([1., 0.])
    other = np.array([0., 1.])
    bank = {"mic": voice} if owner else {}
    dia = diarist.Diarist(bank)
    # The first two sentences still carry the provisional name. Make the third
    # a closer match to the replies to avoid a tie between that name and the owner.
    for v in (np.array([.96, .28]), np.array([.96, .28]), voice):
        dia.add(v, 2.)
    expected = "我" if owner else "S1"
    assert dia.ids[-1] == expected
    tracks = [None] * 3
    for piece in range(3):
        segs = [sentence(0, [("question", 2000), ("yes", 600)])]
        transcript.label_sentences(dia, lambda x: other if len(x) > SR else voice, segs,
                                   np.ones(3 * SR, np.int16), diarize=lambda *_: [0, 1])
        assert segs[1]["speaker"] == expected and segs[0]["speaker"] != expected
        tracks.extend([(piece, 0), (piece, 1)])
    labels = diarist.relabel(dia.E, dia.dur, bank, groups=[("alone", i) if t is None else t for i, t in enumerate(tracks)],
                             tracks=tracks)
    assert labels[4::2] == [expected] * 3


def test_short_track_votes_use_each_individual_voiceprint():
    owner, other = np.eye(2)
    tracks = [None] * 4 + [(1, 0)] * 3
    groups = ["a", "b", "c", "d", "reply", "reply", "reply"]
    # Neither a missing voiceprint nor a brief wrong match should dictate the whole track.
    labels = diarist.relabel([owner] * 3 + [other, None, other, owner], [2.] * 4 + [.06, .2, .8],
                             {"mic": owner}, groups, tracks=tracks)
    assert labels[-3:] == ["我"] * 3


def test_long_votes_win_even_when_short_segments_add_up_to_more():
    labels = ["我", "我", "S?", "我", "S5", "S?"]
    tracks = [(1, 0), (1, 0), (1, 0), (1, 1), (1, 2), (1, 3)]
    diarist.distinct_tracks(labels, [.8, .8, .6, 1., .6, .5], tracks)
    assert labels[0] == labels[1] == labels[2]
    assert labels[3:5] == ["我", "S5"]
    assert len(set(labels)) == 4 and "S?" not in labels


def test_reassigned_track_keeps_its_original_confidence():
    voice = np.array([1., 0.])
    dia = diarist.Diarist({"mic": voice})
    for v in (np.array([.96, .28]), np.array([.96, .28]), voice):
        dia.add(v, 2.)
    segs = [example()]
    transcript.label_sentences(dia, lambda y: voice, segs, np.ones(13 * SR, np.int16), diarize=aba)
    assert [g["speaker"] for g in segs][::2] == ["我", "我"]
    assert segs[1]["speaker"] != "我" and segs[1]["confidence"] == 1.


def test_trace_is_before_smoothing_overlap_and_review(monkeypatch):
    q = np.zeros((300, 8))
    q[:, 0] = .98
    q[120:170, :2] = [.1, .65]
    model = nemotron.Engine(None, None, None, None)
    monkeypatch.setattr(model, "frames", lambda x: q)
    x = np.ones(3 * SR, np.int16)
    times = np.array([[0, 1200], [1200, 1700], [1700, 3000]])
    first = transcript.TrackTrace()
    assert model(x, times, first) == [0, 0, 0]
    assert first.top2[1] == [(1, .65), (0, .1)]
    assert first.adjusted and not first.pyannote_reviewed
    q[120:170, :2] = [.85, .96]
    second = transcript.TrackTrace()
    assert model(x, times, second) == [0, 0, 0]
    assert second.adjusted and second.top2[1] == [(1, .96), (0, .85)]
    # Exactly 80 ms of solo speech is enough to keep the interruption.
    q[120:128, 0] = .1
    third = transcript.TrackTrace()
    assert model(x, times, third) == [0, 1, 0]
    assert not third.adjusted and first.top2[1] == [(1, .65), (0, .1)]
    q[:] = 0.
    q[:, 4], q[:, 7] = .4078, .201
    monkeypatch.setattr(nemotron, "_review", lambda *_: (np.arange(5, 3000, 10), np.zeros((300, 3))))
    review = transcript.TrackTrace()
    g = sentence(0, [("a", 1200), ("b", 500), ("c", 1300)])
    assert not transcript._tracked_parts([g], x, model, review)
    assert review.pyannote_reviewed and not review.adjusted
    assert all(w["track_top2"] == [(4, .408), (7, .201)] for w in g["words"])


@pytest.mark.parametrize("enabled", [False, True])
def test_attach_only_protects_tracked_labels_of_opted_in_tenant(tmp_path, monkeypatch, enabled):
    db.open_db(tmp_path / "live.db")
    monkeypatch.setitem(core.state, "diarize", aba)
    monkeypatch.setenv("DIAR_TENANTS", tenant.T().id if enabled else "another")
    voice = np.array([1., 0.])
    with db.tx() as t:
        conv(t, A, 0, 20)
    rows = [row(25, 28, "S2"), row(29, 30, "S3"), row(31, 35, "S4")]
    rows[0]["_tracked"] = rows[1]["_tracked"] = True
    late_merge.attach(span(25, 35), rows, {l: voice for l in ("S2", "S3", "S4")}, {A: {"S1": voice}})
    original, first, second, old = db.sentences("", "z")
    assert original["speaker"] == first["speaker"] == old["speaker"] == "S1"
    assert (first["speaker"] != second["speaker"]) == enabled
    assert not any("_tracked" in r for r in (first, second, old))


def test_late_tracks_have_provenance_when_attached_to_existing_conversation(tmp_path, monkeypatch):
    async def provider(x, partial=None):
        return [example(1300)]

    rig(tmp_path, monkeypatch, provider)
    monkeypatch.setitem(core.state, "diarize", aba)
    monkeypatch.delenv("DIAR_TENANTS", raising=False)
    with db.tx() as t:
        conv(t, A, 0, 20)
    audio.save(D, ms(25), wav(tone(1, 13)), "audio/wav")
    job = span(25, 38)
    rows, vectors, bad = anyio.run(late.transcribe, job)
    assert len(rows) == 3 and len(vectors) == 2 and not bad
    late_merge.attach(job, rows, vectors, {A: {"S1": core.state["embed"](None)}})
    original, first, reply, last = db.sentences("", "z")
    assert original["speaker"] == first["speaker"] == last["speaker"] != reply["speaker"]


def test_historical_labels_have_no_track_reservation(monkeypatch):
    monkeypatch.setitem(core.state, "diarize", aba)
    monkeypatch.delenv("DIAR_TENANTS", raising=False)
    e = np.array([1., 0.])
    assert late_merge.label_map(["S2", "S3"], {"S2": e, "S3": e}, {"S1": e}, {"S1"}) == {"S2": "S1", "S3": "S1"}


@pytest.mark.parametrize("ids,expected", [("", "blue, red"), ("red, other, red", "red"), ("other", "(none)"), (" , ", "(none)")])
def test_startup_reports_effective_tenants(tmp_path, monkeypatch, caplog, ids, expected):
    monkeypatch.setattr(core, "TENANTS", [tenant.Tenant(k, "private", tmp_path, tmp_path) for k in ("red", "blue")])
    monkeypatch.setenv("DIAR_TENANTS", ids)
    monkeypatch.setitem(core.state, "diarize", aba)
    with caplog.at_level(logging.INFO, logger="live"):
        core.log_diarization()
    assert f"Nemotron diarization enabled for tenants: {expected}" in caplog.messages
    assert ("DIAR_TENANTS: unknown tenant IDs: other" in caplog.messages) == ("other" in ids)
    assert "private" not in caplog.text


def test_interrupted_download_is_a_startup_error(tmp_path, monkeypatch):
    monkeypatch.setattr(infer, "DIR", tmp_path)
    monkeypatch.setenv("DIAR_ENGINE", "nemotron")

    class Interrupted(io.BytesIO):
        def read(self, n=-1):
            if self.tell():
                raise http.client.IncompleteRead(b"", 4096)
            return super().read(n)

    monkeypatch.setattr(infer.urllib.request, "urlopen", lambda *a, **kw: Interrupted(b"partial"))
    with pytest.raises(SystemExit, match="IncompleteRead"):
        nemotron.load(None)
    assert not list(tmp_path.iterdir())  # no model or partial file remains


def test_relabel_preserves_guard_split_mixed_track():
    """A mixed track split by GUARD must not be re-merged by distinct_tracks at the end of relabel."""
    me = np.array([1.0, 0.0, 0.0])
    # cos(ext, me) = 0.30 < GUARD (0.60), like external speech mixed with a brief real owner interjection.
    ext = np.array([0.30, np.sqrt(1.0 - 0.30 ** 2), 0.0])
    # 3 prior owner utterances (for MIN_ME=3), 10x10s on track 0 (same ext voice -> claims S1),
    # then a mixed track 1: 10x5s (50s) external speech + 1.4s real owner + 0.5s short owner reply.
    E = [me] * 3 + [ext] * 10 + [ext] * 10 + [me, me]
    dur = [2.0] * 3 + [10.0] * 10 + [5.0] * 10 + [1.4, 0.5]
    tracks = [None] * 3 + [(1, 0)] * 10 + [(1, 1)] * 12
    groups = [("alone", i) if t is None else ("track", *t) for i, t in enumerate(tracks)]
    out = diarist.relabel(E, dur, {"mic": me}, groups=groups, tracks=tracks)
    assert out[:3] == ["我"] * 3
    ext_labels = out[13:23]
    assert "我" not in ext_labels and len(set(ext_labels)) == 1
    assert out[23] == "我" and out[24] == "我"


def test_distinct_tracks_rejects_minority_vote_hijack():
    """When a track's majority label is claimed by another track, a minority vote (<50%) cannot hijack it."""
    labels = ["S1", "S1", "我"]
    durations = [105.0, 53.0, 1.4]
    tracks = [(1, 0), (1, 1), (1, 1)]
    nid = diarist.distinct_tracks(labels, durations, tracks, nid=1)
    assert labels[0] == "S1"
    assert labels[1] == labels[2] and labels[1].startswith("S") and labels[1] not in ("S1", "S?", "我")
    assert nid == 2

    # Even a 49% minority vote cannot hijack a track after its 51% majority label is claimed.
    labels2 = ["S1", "S1", "我"]
    diarist.distinct_tracks(labels2, [100.0, 51.0, 49.0], [(1, 0), (1, 1), (1, 1)], nid=1)
    assert labels2[0] == "S1" and labels2[1] == labels2[2] == "S2"

    # Normal two-speaker conversation with a short reply keeps both labels intact.
    labels3 = ["S1", "我"]
    diarist.distinct_tracks(labels3, [10.0, 0.6], [(1, 0), (1, 1)], nid=1)
    assert labels3 == ["S1", "我"]

    # Zero-duration segments do not crash and fall back to a fresh speaker id.
    labels4 = ["S1", "我"]
    diarist.distinct_tracks(labels4, [0.0, 0.0], [(1, 0), (1, 1)], nid=1)
    assert len(set(labels4)) == 2 and all(l.startswith("S") and l != "S?" for l in labels4)


def test_final_rows_keeps_per_row_confidence_and_weights_merged_segs():
    """final_rows computes each row's confidence from its own segments instead of piece-wide speaker max."""
    t0 = dt.datetime(2026, 12, 28, 12, 20, 0)
    segs = [
        {"start_ms": 0, "end_ms": 3000, "speaker": "我", "confidence": 0.345, "text": "low"},
        {"start_ms": 10000, "end_ms": 11360, "speaker": "我", "confidence": 0.714, "text": "high"},
        {"start_ms": 20000, "end_ms": 23000, "speaker": "我", "confidence": 0.345, "text": "a"},
        {"start_ms": 23500, "end_ms": 24500, "speaker": "我", "confidence": 0.714, "text": "b"},
        {"start_ms": 35000, "end_ms": 35000, "speaker": "S2", "confidence": 0.2, "text": "z1"},
        {"start_ms": 35000, "end_ms": 35000, "speaker": "S2", "confidence": 0.6, "text": "z2"},
        {"start_ms": 45000, "end_ms": 47000, "speaker": "S3", "text": "legacy"},
    ]
    _, _, rows = transcript.final_rows(
        segs, {g["speaker"]: g["speaker"] for g in segs}, t0, 60.0,
        conf={"我": 0.999, "S3": 0.88}, since=0.0, edge=0.0,
    )
    assert [r["text"] for r in rows] == ["low", "high", "ab", "z1z2", "legacy"]
    assert rows[0]["speaker_confidence"] == 0.345
    assert rows[1]["speaker_confidence"] == 0.714
    assert rows[2]["speaker_confidence"] == round((0.345 * 3.0 + 0.714 * 1.0) / 4.0, 3)
    assert rows[3]["speaker_confidence"] == 0.4
    assert rows[4]["speaker_confidence"] == 0.88


def test_pyannote_reviewed_skips_piece_track_binding_and_keeps_normal_tracks(monkeypatch):
    """When Nemotron falls back to 3-channel pyannote review, piece-level 1-to-1 track binding is skipped;
    normal non-fallback pieces still preserve track separation for short replies."""
    me = np.array([1.0, 0.0, 0.0])
    other = np.array([0.0, 1.0, 0.0])
    x = np.ones(14 * SR, np.int16)

    def build_model(reviewed):
        model = nemotron.Engine(None, None, None, None)
        if reviewed:
            # Weak Nemotron frames (<0.5) trigger _review(), which merges all words onto track 0.
            q_weak = np.full((len(x) // 160, 8), 0.1, dtype=np.float32)
            monkeypatch.setattr(model, "frames", lambda _: q_weak)
            monkeypatch.setattr(
                nemotron, "_review",
                lambda *_: (np.arange(10, len(x) * 1000 / SR, 20), np.tile(np.array([[0.95, 0.02, 0.03]]), (len(x) // 320, 1))),
            )
        else:
            q_strong = np.zeros((len(x) // 160, 8), dtype=np.float32)
            q_strong[:, 0] = 0.95
            q_strong[550:610, 0], q_strong[550:610, 1] = 0.05, 0.95
            monkeypatch.setattr(model, "frames", lambda _: q_strong)
        return model

    # Case A: pyannote_reviewed=True -> track_key & group_key are None, distinct_tracks skipped even when
    # two distinct voices share pyannote track 0 across a pause.
    dia = diarist.Diarist({"mic": me})
    for _ in range(3):
        dia.add(me, 2.0)
    for _ in range(2):
        dia.add(other, 2.0)
    segs = [
        sentence(500, [("alpha", 3000)]),
        sentence(6000, [("beta", 3000)]),
    ]
    trace = transcript.TrackTrace()
    embed = lambda y: me if len(y) > 0 and embed_calls.pop(0) == "me" else other
    embed_calls = ["me", "other"]
    transcript.label_sentences(dia, embed, segs, x, diarize=build_model(True), trace=trace)
    assert trace.pyannote_reviewed is True
    assert all(g.get("pyannote_reviewed") is True for g in segs)
    assert all(transcript.track_key(g, "p1") is None for g in segs)
    assert all(transcript.group_key(g, "p1") is None for g in segs)
    assert segs[0]["speaker"] == "我" and segs[1]["speaker"] != "我"

    # Also works when caller omits trace on nemotron.Engine (trace=None).
    segs_no_trace = [sentence(500, [("alpha", 3000)]), sentence(6000, [("beta", 3000)])]
    embed_calls = ["me", "other"]
    transcript.label_sentences(dia, embed, segs_no_trace, x, diarize=build_model(True))
    assert all(g.get("pyannote_reviewed") is True for g in segs_no_trace)
    assert segs_no_trace[0]["speaker"] == "我" and segs_no_trace[1]["speaker"] != "我"

    # Case B: pyannote_reviewed=False -> normal two-speaker short reply keeps 1-to-1 track separation.
    dia2 = diarist.Diarist({"mic": me})
    for _ in range(3):
        dia2.add(me, 2.0)
    segs_ok = [sentence(500, [("long", 5000), ("uh", 500), ("more", 5000)])]
    trace_ok = transcript.TrackTrace()
    transcript.label_sentences(dia2, lambda _: me, segs_ok, x, diarize=build_model(False), trace=trace_ok)
    assert trace_ok.pyannote_reviewed is False
    assert all(not g.get("pyannote_reviewed") for g in segs_ok)
    assert all(transcript.track_key(g, "p2") is not None for g in segs_ok)
    assert segs_ok[0]["speaker"] == segs_ok[2]["speaker"] == "我" and segs_ok[1]["speaker"] != "我"


def test_relabel_pyannote_reviewed_skips_track_and_group_binding_and_is_backward_compatible():
    """relabel() skips group/track forcing for pyannote_reviewed=True pieces while keeping normal pieces
    and legacy callers (pyannote_reviewed=None) intact."""
    me = np.array([1.0, 0.0, 0.0])
    # Craft two voices in a mixed pyannote track whose individual cosines to the track mean are >= GUARD (0.60),
    # while the external voice is far from the owner bank (cos=0.30 < OWNER_MIN).
    # Mean of 4x me + 2x ext has cos(ext, mean) > 0.60, so GUARD alone does not split it.
    ext = np.array([0.30, np.sqrt(1.0 - 0.30 ** 2), 0.0])
    # Piece 1 (pyannote_reviewed=True): 4x real me + 2x external on the same pyannote track (1, 0)
    # Piece 2 (pyannote_reviewed=False): normal two-speaker piece with a short reply on track (2, 1)
    E = [me, me, me, me, ext, ext, me, me, me]
    dur = [4.0, 4.0, 4.0, 4.0, 2.5, 2.5, 4.0, 0.4, 4.0]
    tracks = [(1, 0)] * 6 + [(2, 0), (2, 1), (2, 0)]
    groups = [("track", *t) for t in tracks]

    # Legacy behavior (pyannote_reviewed omitted / None): GUARD does not split piece 1 (min_cos > 0.60),
    # so piece 1 merges into one unit.
    legacy = diarist.relabel(E, dur, {"mic": me}, groups=groups, tracks=tracks)
    assert legacy[4] == "我" and legacy[5] == "我"
    assert legacy[6] == legacy[8] == "我" and legacy[7] != "我"

    # With pyannote_reviewed=[True]*6 + [False]*3: piece 1 skips track/group binding so external voices
    # are separated from "我", while piece 2 still keeps its 1-to-1 track separation for the short reply.
    out = diarist.relabel(
        E, dur, {"mic": me}, groups=groups, tracks=tracks,
        pyannote_reviewed=[True] * 6 + [False] * 3,
    )
    assert out[:4] == ["我"] * 4
    assert out[4] != "我" and out[5] != "我" and out[4] == out[5]
    assert out[6] == out[8] == "我" and out[7] != "我"


@pytest.mark.parametrize("backfill", [False, True], ids=["live", "late"])
def test_pyannote_reviewed_propagates_through_live_and_late_pipelines(tmp_path, monkeypatch, backfill):
    """Both device_pipeline (live close relabel) and late.transcribe propagate pyannote_reviewed=True
    and keep distinct voices separated even when pyannote merges them onto track 0."""
    me = np.array([1.0, 0.0, 0.0])
    # cos(ext, me)=0.30, and with 3x me + 1x ext on one track, min_cos to mean > GUARD (0.60);
    # only skipping pyannote_reviewed track/group binding separates ext from "我".
    ext = np.array([0.30, np.sqrt(1.0 - 0.30 ** 2), 0.0])

    async def provider(x, partial=None):
        return [
            sentence(500, [("one", 3000)]),
            sentence(4000, [("two", 5500)]),
            sentence(10000, [("three", 5500)]),
            sentence(16000, [("four", 2200)]),
        ]

    rig(tmp_path, monkeypatch, provider)
    tenant.T().watch_until = 0
    np.savez(tmp_path / "owner-redimnet2.npz", mic=me)
    # Deterministic by segment length (2.2 s -> ext, >=3.0 s -> me), immune to draft passes.
    monkeypatch.setitem(core.state, "embed", lambda y: ext if len(y) < round(2.6 * SR) else me)

    model = nemotron.Engine(None, None, None, None)
    monkeypatch.setattr(model, "frames", lambda x: np.full((len(x) // 160, 8), 0.1, dtype=np.float32))
    monkeypatch.setattr(
        nemotron, "_review",
        lambda x, _: (np.arange(10, len(x) * 1000 / SR, 20), np.tile(np.array([[0.95, 0.02, 0.03]]), (len(x) // 320, 1))),
    )
    monkeypatch.setitem(core.state, "diarize", model)
    monkeypatch.delenv("DIAR_TENANTS", raising=False)

    body = wav(tone(1, 20))
    if backfill:
        audio.save(D, ms(0), body, "audio/wav")
        rows, vectors, bad = anyio.run(late.transcribe, span(0, 20))
        assert not bad
        assert all(not r.get("_tracked") for r in rows)
    else:
        base = dt.datetime.fromtimestamp(round(time.time()) - 60)
        save(base, body)
        db.put_kv(f"end_at:{DEVICE}", core.iso(base + dt.timedelta(seconds=20)))
        async def run():
            async with anyio.create_task_group() as tg:
                tg.start_soon(device_pipeline.pipeline, DEVICE)
                with anyio.fail_after(20):
                    while db.kv(f"end_at:{DEVICE}") or not db.sentences("", "z"):
                        await anyio.sleep(.05)
                tg.cancel_scope.cancel()
        anyio.run(run)
        rows = db.sentences("", "z")

    assert len(rows) >= 2
    assert all(r["speaker"] == "我" for r in rows[:-1])
    assert rows[-1]["speaker"] != "我"
    trace = json.loads(next(tmp_path.glob("*.passes.jsonl")).read_text().splitlines()[0])
    assert trace["diarization"]["pyannote_reviewed"] is True
