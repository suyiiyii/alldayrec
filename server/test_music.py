"""Music detection (music.py): sentences it hears as music can retain speech and music 1 in the store; the model
itself on numpy-made audio, only where yamnet.onnx is (not in CI)."""
import datetime as dt
import sqlite3

import numpy as np
import pytest

from alldayrec import db, infer, music, squeeze
from alldayrec.transcript import final_rows, label_sentences

SR = 16000


class Dia:
    def __init__(self):
        self.n = 0

    def add(self, e, dur):
        self.n += 1
        return "S1", 0.9

    def mark(self):
        return (self.n,)


def test_music_annotation_does_not_veto_speech(monkeypatch):
    """A background event cannot decide who spoke or suppress a voice."""
    from alldayrec import transcript
    monkeypatch.setattr(transcript, "TURN_GAP_S", 1.0)  # same geometry with music detection on or off
    x = np.zeros(10 * SR, np.int16)
    x[3 * SR:6 * SR] = 1000  # "music" here
    new = lambda: [dict(start_ms=a, end_ms=b, speaker="0", text=t) for a, b, t in
                   [(0, 2000, "你好"), (3000, 5500, "周五发定稿"), (5600, 5800, "嗯"), (6500, 9000, "我们走吧")]]
    segs, embedded = new(), []
    marks = label_sentences(Dia(), lambda y: embedded.append(len(y)) or np.ones(3), segs, x, lambda y: bool(y.any()))
    assert [g["speaker"] for g in segs] == ["S1", "S1", "S?", "S1"] and [g.get("music") for g in segs] == [None, 1, None, None]
    assert marks == [(1,), (2,), None, (3,)] and len(embedded) == 3
    _, _, rows = final_rows(segs, {g["speaker"]: g["speaker"] for g in segs}, dt.datetime(2026, 10, 25, 9), 10.0, since=0.0, edge=0.0)
    assert [(r["text"], r.get("music")) for r in rows] == [("你好", None), ("周五发定稿", 1), ("嗯", None), ("我们走吧", None)], rows
    label_sentences(Dia(), lambda y: np.ones(3), segs := new(), x)  # no music callable (the drafts, MUSIC_DETECT=0): as before
    assert [g["speaker"] for g in segs] == ["S1", "S1", "S?", "S1"]


def test_sentence_past_the_sent_audio():
    """An engine's sentence starting past the end of the audio it was sent (12-15, a file job) mapped past the end of
    the piece: its samples sliced empty, music got none, the infer service answered 400 and the device's pipeline
    waited on that call for hours. It now maps to [n - 1, n] (strictly inside [0, n), too short for music/embed: S?,
    kept), while clamped tail words stay at (n, n) so _word_bounds skips them; a music call that fails is music not
    heard, the sentence still labelled (not the piece failed, its engine call made again)."""
    from alldayrec import transcript
    x = np.ones(10 * SR, np.int16)
    xs, spans = squeeze.squeeze(x, [(1.0, 3.0), (6.0, 10.0)], 0.5)  # kept 750-3250 and 5750-10000 ms
    sent = len(xs) * 1000 // SR
    new = lambda: squeeze.unsqueeze([
        dict(start_ms=-200, end_ms=1500, text="甲"),
        dict(start_ms=2000, end_ms=4000, text="乙"),
        dict(start_ms=sent + 100, end_ms=sent + 900, text="丙",
             words=[dict(start_ms=sent + 100, end_ms=sent + 900, text="丙")]),
    ], spans, 10000)
    segs = new()
    assert [(g["start_ms"], g["end_ms"]) for g in segs] == [(550, 2250), (2750, 7250), (9999, 10000)]
    assert [(w["start_ms"], w["end_ms"]) for w in segs[2]["words"]] == [(10000, 10000)]
    assert transcript._word_bounds(segs[2], 10000) is None, "clamped tail words do not pass Nemotron word bounds"
    assert squeeze.unsqueeze([dict(start_ms=50, end_ms=100, text="x")], [(0, 0)], 0)[0]["start_ms"] == 0

    def model(y):
        assert len(y), "called with no samples"
        return np.ones(3)
    segs.append(dict(start_ms=11000, end_ms=12000, text="丁"))  # past x however it came: no samples, too short
    label_sentences(Dia(), model, segs, x, lambda y: model(y) is None)
    assert [g["speaker"] for g in segs] == ["S1", "S1", "S?", "S?"] and [g["text"] for g in segs] == ["甲", "乙", "丙", "丁"]

    def refused(y):
        raise RuntimeError("400 Bad Request")  # what the service says of samples it does not take (compute.py)
    label_sentences(Dia(), model, segs := new(), x, refused)
    assert [g["speaker"] for g in segs] == ["S1", "S1", "S?"] and not any(g.get("music") for g in segs)


@pytest.mark.parametrize("micros", [0, 750], ids=["whole-ms", "sub-ms"])
def test_clamped_tail_sentence_survives_next_piece_and_audio_cut(tmp_path, micros):
    """A sentence past the sent audio clamps to [n - 1, n] so its row starts strictly before hi (even with sub-ms
    base timestamps truncated by core.iso): the next piece's replace_sentences on [hi, hi2) keeps it, replaying piece 1
    replaces it, /api/audio cut() accepts its >0 duration, and late_merge's lo <= a < b <= hi containment holds."""
    import anyio
    from alldayrec import audio, core, routes_audio
    from test_backlog import tone, wav
    db.open_db(tmp_path / "t.db")
    dev = "LR-CLAMP"
    base1 = dt.datetime(2026, 12, 15, 10, 0, 0, micros)
    x1 = np.ones(10 * SR, np.int16)
    xs, spans = squeeze.squeeze(x1, [(1.0, 3.0), (6.0, 10.0)], 0.5)
    sent = len(xs) * 1000 // SR
    segs1 = squeeze.unsqueeze([
        dict(start_ms=100, end_ms=1500, text="第一句"),
        dict(start_ms=sent + 150, end_ms=sent + 850, text="块尾句"),
    ], spans, len(x1) / squeeze.MS)
    label_sentences(Dia(), lambda y: np.ones(3), segs1, x1, lambda y: False)
    at1 = lambda s: base1 + dt.timedelta(seconds=round(s * SR) / SR)
    lo1, hi1, rows1 = final_rows(segs1, {g["speaker"]: g["speaker"] for g in segs1}, base1, 10.0, since=0.0, edge=0.0, at=at1)
    for r in rows1:
        r["source"] = dev
    assert [r["text"] for r in rows1] == ["第一句", "块尾句"]
    tail = rows1[1]
    assert tail["start"] < core.iso(hi1) and tail["start"] < tail["end"] == core.iso(hi1)
    # late_merge containment check: lo <= a < b <= hi
    lo_ms, hi_ms = round(lo1.timestamp() * 1000), round(hi1.timestamp() * 1000)
    a_ms = round(dt.datetime.fromisoformat(tail["start"]).timestamp() * 1000)
    b_ms = round(dt.datetime.fromisoformat(tail["end"]).timestamp() * 1000)
    assert lo_ms <= a_ms < b_ms <= hi_ms

    # Piece 1 commits [lo1, hi1), then piece 2 commits [hi1, hi2)
    hi2 = hi1 + dt.timedelta(seconds=10)
    segs2 = [dict(start_ms=0, end_ms=2000, text="下一块首句", speaker="S1")]
    _, _, rows2 = final_rows(segs2, {"S1": "S1"}, hi1, 10.0, since=0.0, edge=0.0)
    for r in rows2:
        r["source"] = dev
    with db.tx() as t:
        db.replace_sentences(t, core.iso(lo1), core.iso(hi1), rows1, dev)
        db.replace_sentences(t, core.iso(hi1), core.iso(hi2), rows2, dev)
    stored = db.sentences(core.iso(lo1), core.iso(hi2), source=dev)
    assert [(r["text"], r["speaker"]) for r in stored] == [("第一句", "S1"), ("块尾句", "S?"), ("下一块首句", "S1")]

    # Playable via routes_audio.cut (requires 0 < (b - a).total_seconds() <= 120)
    audio.save(dev, int(base1.timestamp() * 1000), wav(tone(1, 12)), "audio/wav")
    wav = anyio.run(routes_audio.cut, tail["start"], tail["end"], "wav", dev)
    assert wav[:4] == b"RIFF"

    # Replaying piece 1 owns and replaces the clamped row cleanly
    with db.tx() as t:
        db.replace_sentences(t, core.iso(lo1), core.iso(hi1), [], dev)
    assert [r["text"] for r in db.sentences(core.iso(lo1), core.iso(hi2), source=dev)] == ["下一块首句"]


def test_clamped_tail_sentence_survives_pipeline_across_pieces(tmp_path, monkeypatch):
    """End-to-end through device_pipeline.pipeline: piece 1's ASR emits a sentence past the sent audio; after piece 2
    commits its own replace_sentences on [hi1, hi2), the clamped tail sentence stays in the store."""
    import anyio
    import time
    from alldayrec import core, device_pipeline
    from test_backlog import DEVICE, PIECE_S, heard, rig, save, tone, wav

    injected = []

    async def engine(x, partial=None):
        segs = heard(x)
        if any(g["text"] == "0" for g in segs) and not injected:
            injected.append(1)
            sent_ms = len(x) * 1000 // SR
            segs.append({"start_ms": sent_ms + 120, "end_ms": sent_ms + 900, "speaker": "SPEAKER_0", "text": "块尾截断句"})
        return segs

    rig(tmp_path, monkeypatch, engine)
    t0 = dt.datetime.fromtimestamp(round(time.time()) - 600)
    silence = np.zeros(PIECE_S * SR, np.int16)
    # Piece 0 has speech right up to the end (59.5 s) so the last kept span reaches n and unsqueeze clamps past-end times
    p0 = np.concatenate([silence[:10 * SR], tone(0, 3), silence[13 * SR:57 * SR], tone(0, 3)])
    p1 = np.concatenate([silence[:10 * SR], tone(1, 3), silence[13 * SR:]])
    save(t0, wav(p0))
    save(t0 + dt.timedelta(seconds=PIECE_S), wav(p1))
    db.put_kv(f"end_at:{DEVICE}", core.iso(t0 + dt.timedelta(seconds=2 * PIECE_S)))
    finals = lambda: db.sentences(core.iso(t0), core.iso(t0 + dt.timedelta(seconds=2 * PIECE_S + 10)), source=DEVICE)

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            for _ in range(120):
                if not db.kv(f"end_at:{DEVICE}"):
                    break
                await anyio.sleep(0.25)
            tg.cancel_scope.cancel()

    anyio.run(run)
    rows = finals()
    texts = [r["text"] for r in rows]
    assert injected and "块尾截断句" in texts and "1" in texts, rows
    tail = next(r for r in rows if r["text"] == "块尾截断句")
    assert tail["speaker"] == "S?" and tail["start"] < tail["end"]


def test_is_music_failure_summarized_once_per_piece(caplog):
    """When music() fails repeatedly within one piece, voices() emits a single aggregated warning (with failed/checked
    counts, sample duration, and exception summary) instead of one warning per sentence, and still logs it if a later
    embed() raises."""
    import logging
    from alldayrec import transcript

    x = np.ones(20 * SR, np.int16)
    make_segs = lambda: [
        dict(start_ms=0, end_ms=200, text="短"),       # < 0.3 s: skipped before music()
        dict(start_ms=1000, end_ms=2500, text="一"),
        dict(start_ms=3000, end_ms=4500, text="二"),
        dict(start_ms=5000, end_ms=6500, text="三"),
        dict(start_ms=7000, end_ms=8500, text="四"),
        dict(start_ms=9000, end_ms=10500, text="五"),
    ]
    calls = 0

    def broken_music(y):
        nonlocal calls
        calls += 1
        if calls <= 3:
            raise RuntimeError("yamnet session broken")
        raise ValueError("unexpected sample layout")

    with caplog.at_level(logging.WARNING, logger="live"):
        segs = make_segs()
        label_sentences(Dia(), lambda y: np.ones(3), segs, x, broken_music)
    warns = [r.getMessage() for r in caplog.records if r.levelno == logging.WARNING and "music" in r.getMessage()]
    assert len(warns) == 1, warns
    assert "5/5 sentences" in warns[0] and "1.500 s" in warns[0]
    assert "RuntimeError: yamnet session broken" in warns[0] and "+1 other error type(s): ValueError: unexpected sample layout" in warns[0]
    assert [g["speaker"] for g in segs] == ["S?", "S1", "S1", "S1", "S1", "S1"] and not any(g.get("music") for g in segs)

    # Even if a later embed() raises mid-piece, the collected music failures are still summarised once in finally
    caplog.clear()
    seen_embed = 0

    def fail_third_embed(y):
        nonlocal seen_embed
        seen_embed += 1
        if seen_embed == 2:
            raise RuntimeError("embed blew up")
        return np.ones(3)

    with caplog.at_level(logging.WARNING, logger="live"):
        with pytest.raises(RuntimeError, match="embed blew up"):
            transcript.voices(fail_third_embed, make_segs(), x, lambda y: (_ for _ in ()).throw(RuntimeError("music down")))
    warns = [r.getMessage() for r in caplog.records if r.levelno == logging.WARNING and "music" in r.getMessage()]
    assert len(warns) == 1 and "2/2 sentences" in warns[0], warns

    # Healthy music() emits zero warnings; direct is_music() call keeps backward-compatible single warning
    caplog.clear()
    with caplog.at_level(logging.WARNING, logger="live"):
        label_sentences(Dia(), lambda y: np.ones(3), make_segs(), x, lambda y: False)
        assert not [r for r in caplog.records if "music" in r.getMessage()]
        assert transcript.is_music(lambda y: (_ for _ in ()).throw(RuntimeError("one-off")), x[:SR]) is False
    assert len([r for r in caplog.records if "music" in r.getMessage()]) == 1


def test_music_column(tmp_path):
    """A store from before 10-25 gains sentences.music at the start; a music row reads back with music 1, the others
    without the key; drafts have no such column."""
    with sqlite3.connect(tmp_path / "old.db") as c:
        c.execute("CREATE TABLE sentences (id TEXT NOT NULL, start TEXT NOT NULL, end TEXT NOT NULL, speaker TEXT, speaker_confidence REAL,"
                  " text TEXT, source TEXT, engine TEXT, shown_at TEXT, dictation TEXT)")
        c.execute("INSERT INTO sentences (id, start, end, speaker, text) VALUES ('f1', '2026-10-24T10:00:00', '2026-10-24T10:00:02', '我', '旧的')")
    db.open_db(tmp_path / "old.db")
    db.init()
    assert [r[1] for r in db.conn().execute("PRAGMA table_info(sentences)")] == [*db.S_COLS, "late", "late_job", "speaker_manual"]
    row = lambda i, s, **k: dict(id=i, start=f"2026-10-24T10:00:0{s}", end=f"2026-10-24T10:00:0{s + 1}", speaker="S?", text="啦", source="d", **k)
    with db.tx() as c:
        db.insert_sentences(c, [row("f2", 3, music=1), row("f3", 5)])
        db.insert_drafts(c, [row("d1", 7, music=1)])
    assert [r.get("music") for r in db.sentences("2026-10-24", "2026-10-25")] == [None, 1, None]
    assert "music" not in db.drafts("2026-10-24")[0]


def _lfilter(b, a, x: np.ndarray) -> np.ndarray:
    """Direct Form II transposed 1st/2nd-order IIR filter matching scipy.signal.lfilter."""
    a0 = float(a[0])
    bs = [float(v) / a0 for v in b]
    as_ = [float(v) / a0 for v in a]
    n = max(len(as_), len(bs))
    bs += [0.0] * (n - len(bs))
    as_ += [0.0] * (n - len(as_))
    y = np.empty(len(x), dtype=np.float64)
    if n == 2:
        b0, b1, a1 = bs[0], bs[1], as_[1]
        z0 = 0.0
        for i, xi in enumerate(x.tolist()):
            yi = b0 * xi + z0
            z0 = b1 * xi - a1 * yi
            y[i] = yi
    else:
        b0, b1, b2, a1, a2 = bs[0], bs[1], bs[2], as_[1], as_[2]
        z0 = z1 = 0.0
        for i, xi in enumerate(x.tolist()):
            yi = b0 * xi + z0
            z0 = b1 * xi - a1 * yi + z1
            z1 = b2 * xi - a2 * yi
            y[i] = yi
    return y


def voice(sec: float, rng) -> np.ndarray:
    """Vowel-like syllables: a pulse train at 110-180 Hz through three formants, with pauses."""
    out, V = [], [(730, 1090, 2440), (270, 2290, 3010), (300, 870, 2240), (530, 1840, 2480)]
    while sum(map(len, out)) < sec * SR:
        for _ in range(rng.integers(3, 8)):
            n = int(rng.uniform(0.12, 0.28) * SR)
            f0 = rng.uniform(110, 180) * (1 + 0.15 * np.sin(np.linspace(0, np.pi, n)))
            y = _lfilter([1], [1, -0.97], (np.diff(np.floor(np.cumsum(f0 / SR)), prepend=0) > 0) + 0.02 * rng.standard_normal(n))
            for f, bw in zip(V[rng.integers(len(V))], (80, 100, 120)):
                r = np.exp(-np.pi * bw / SR)
                y = _lfilter([1 - r], [1, -2 * r * np.cos(2 * np.pi * f / SR), r * r], y)
            out.append(y * np.hanning(n) ** 0.5)
        out.append(np.zeros(int(rng.uniform(0.15, 0.5) * SR)))
    return np.concatenate(out)[:int(sec * SR)]


def band(sec: float) -> np.ndarray:
    """Chords (I-V-vi-IV), a bass line and a kick on each beat at 100 bpm."""
    t, beat = np.arange(int(sec * SR)) / SR, 0.6
    x = np.zeros_like(t)
    for k, root in enumerate([261.6, 392.0, 440.0, 349.2] * 3):
        m = (t >= k * 4 * beat) & (t < (k + 1) * 4 * beat)
        x[m] += sum(a * np.sin(2 * np.pi * f * h * t[m]) for f in (root, root * 1.26, root * 1.5) for h, a in ((1, 1), (2, 0.4), (3, 0.2)))
        x[m] += 1.5 * np.sin(2 * np.pi * root / 4 * t[m])
    k = np.arange(int(0.15 * SR))
    for b in np.arange(0, sec, beat):
        i = int(b * SR)
        x[i:i + len(k)] += (4 * np.sin(2 * np.pi * 60 * k / SR) * np.exp(-k / (0.04 * SR)))[:len(x) - i]
    return x


@pytest.mark.skipif(not (infer.DIR / infer.YAMNET).is_file(), reason="needs yamnet.onnx in MODELS_DIR")
def test_score():
    """A band, and a voice over it at the same level, are music; the voice alone and noise are not. Quiet or loud, the
    same (score() levels the audio first)."""
    rng = np.random.default_rng(0)
    v, b = voice(6, rng), band(6)
    unit = lambda y: y / np.sqrt(np.mean(y ** 2))
    pcm = lambda y, db: np.clip(unit(y) * 32768 * 10 ** (db / 20), -32768, 32767).astype(np.int16)
    for db_ in (-20, -60):
        assert music.heard(pcm(b, db_)) and music.heard(pcm(unit(v) + unit(b), db_))
        assert not music.heard(pcm(v, db_)) and not music.heard(pcm(rng.standard_normal(6 * SR), db_))


def test_enroll_skips_music(tmp_path, monkeypatch):
    """A rename or a one-sentence fix teaches a name from its rows: never from one heard as music."""
    import anyio
    from alldayrec import audio_window, core, voice_learning
    db.open_db(tmp_path / "t.db")
    cut = []

    async def fake_cut(a, b, fmt, device=None):
        cut.append(a)
        return np.zeros(SR, np.int16)
    monkeypatch.setattr(audio_window, "cut", fake_cut)
    monkeypatch.setitem(core.state, "embed", lambda x: np.ones(4) / 2)
    row = lambda s, **k: dict(id=str(s), start=f"2026-10-25T10:00:0{s}", end=f"2026-10-25T10:00:0{s + 2}", speaker="甲", **k)
    with db.tx() as t:  # learnt only while the sentence bears the name (bank.learn)
        db.insert_sentences(t, [row(1), row(4)])
    anyio.run(voice_learning.enroll, "甲", [row(1, music=1), row(4)])
    assert cut == ["2026-10-25T10:00:04"] and db.people()["甲"][0] == 1


def test_music_never_decides_turn_boundaries_or_identity():
    from alldayrec.transcript import group_key
    base = dt.datetime(2026, 10, 1, 8)
    parts = [dict(start_ms=0, end_ms=1200, speaker="S1", text="明天"),
             dict(start_ms=1210, end_ms=2300, speaker="S1", text="我负责发送定稿", engine_speaker="A")]
    def rows():
        return final_rows(parts, {"S1": "S1"}, base, 3, since=0, edge=0)[2]
    before, = rows()
    key = group_key(parts[1], 1)
    parts[1]["music"] = 1
    after, = rows()
    assert after.pop("music") == 1
    assert after == before and key is not None and group_key(parts[1], 1) == key


def test_yamnet_annotation_uses_scene_model_with_distinct_input_levels(monkeypatch):
    from alldayrec import sound
    levels = []
    class Session:
        def run(self, _, inputs):
            levels.append(float(np.mean(inputs["wav"])))
            return [np.ones((1, 521), dtype=np.float32)]
    monkeypatch.setattr(sound, "_session", lambda name: Session() if name == "yamnet" else pytest.fail(name))
    x = np.full(SR // 2, 100, dtype=np.int16)
    assert music.score(x) == 0
    assert sound.scores("yamnet", x).shape == (1, 521)
    assert levels == pytest.approx([.1, 100 / 32768])


def test_recheck_permission_before_each_embedding(monkeypatch):
    from alldayrec import transcript, voiceprints
    calls = []
    monkeypatch.setattr(voiceprints, "policy_allows_embed", lambda: not calls)
    segs = [dict(start_ms=1000*i, end_ms=1000*i+900, speaker="A", text="ok") for i in range(3)]
    result = transcript.voices(lambda y: calls.append(len(y)) or np.ones(3), segs, np.ones(3*SR, np.int16))
    assert len(calls) == 1 and all(item[0][1] is None for item in result[1:])


def test_clear_boundary_does_not_reembed_old_audio_or_block_new_speech(monkeypatch):
    from alldayrec import transcript, voiceprints
    monkeypatch.setattr(voiceprints, "policy_allows_embed", lambda: True)
    x = np.repeat(np.array([1, 2], dtype=np.int16), SR)
    segs = [dict(start_ms=0, end_ms=1000, text="old", speaker="A", _no_voice=True),
            dict(start_ms=1000, end_ms=2000, text="new", speaker="B")]
    seen = []
    vs = transcript.voices(lambda y: seen.append(set(y)) or np.ones(4), segs, x,
                           diarize=lambda *a: pytest.fail("whole-window inference crosses the clear boundary"))
    assert seen == [{2}] and vs[0][0][1] is None


def test_music_scores_saved_with_exact_capture_times(tmp_path, monkeypatch):
    from alldayrec import alignment, sound, transcript, device_pipeline, voiceprints
    db.open_db(tmp_path / "scores.db")
    monkeypatch.setattr(voiceprints, "policy_allows_embed", lambda: True)
    start = dt.datetime(2026, 10, 25, 9)
    def clock(seconds):
        return start + dt.timedelta(seconds=seconds if seconds < 1 else seconds + 600)
    def detections(wav):
        scores = np.zeros((1, 521), dtype=np.float32)
        scores[0, 132], scores[0, 0] = .8, .25
        return scores
    monkeypatch.setattr(sound, "yamnet_scores", detections)
    x = np.zeros(16000, np.int16)
    parts = [dict(start_ms=0, end_ms=1000, speaker="S1", text="明天我来")]
    vs = transcript.voices(lambda y: np.ones(3), parts, x, music=music.heard)
    transcript.label(Dia(), parts, vs)
    _, _, rows = final_rows(parts, {"S1": "S1"}, start, 1, since=0, edge=0, at=clock)
    alignment.attach(rows, parts, clock, layer="final")
    row, = rows
    event, = row["processing"]["music_windows"]
    assert row["music"] == 1 and row["speaker"] == "S1"
    assert event["speech"] == pytest.approx(.25) and event["music"] == pytest.approx(.8)
    assert event["end_ms"] - event["start_ms"] == 1000
    emb, = device_pipeline.seg_embs("mic", parts, vs, clock)
    assert emb[2] - emb[1] == 1000
