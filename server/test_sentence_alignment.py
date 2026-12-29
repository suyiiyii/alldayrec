"""Capture-clock evidence with synthetic audio and deterministic recognizers only."""
import datetime as dt
import json
import sqlite3
from contextlib import closing

import anyio
import numpy as np
import pytest

from alldayrec import alignment, asr, audio, core, db, device_pipeline, diarist, late, local_asr, qwen_asr, routes_api, tenant, transcript, volc_asr
from test_backlog import DEVICE, SR, rig, save, tone, wav
from test_late_audio import BASE, D, ms, span
from test_local_asr import Rec


def clock(seconds):
    return BASE + dt.timedelta(seconds=seconds)


def segment(text, a, b, who="S1", **extra):
    return dict(start_ms=a, end_ms=b, text=text, speaker=who, confidence=0.9, **extra)


def word(text, a, b):
    return dict(text=text, start_ms=a, end_ms=b)


def finalize(segs, at=clock):
    rows = transcript.final_rows(segs, {g["speaker"]: g["speaker"] for g in segs}, BASE, 60, since=0, edge=0, at=at)[2]
    alignment.attach(rows, segs, at, layer="final", commit="123abcd")
    db.identify_finals("desk", rows)
    return rows


def test_gaps_joined_rows_and_same_clock_different_speakers():
    # A ten-minute recording gap between samples. At the boundary an end stays on the left.
    def jump(t):
        return clock(t if t < 1 else t + 600)

    parts = [segment(" 一", 0, 1000, words=[word(" 一", 0, 1000)]),
             segment(" two", 1000, 1300, words=[word(" two", 1000, 1300)])]
    first, second = finalize(parts, jump)
    assert [r["text"] for r in (first, second)] == ["一", "two"]
    assert first["words"] == [dict(word("一", ms(0), ms(1)), char_start=0, char_end=1)]
    assert second["words"] == [dict(word("two", ms(601), ms(601.3)), char_start=0, char_end=3)]
    assert first["end"] == core.iso(clock(1))
    assert second["start"] == core.iso(clock(601))
    assert db.seconds(first) == 1
    joined, = finalize(parts)
    assert joined["text"] == "一 two" and joined["words"][1]["char_start"] == 1
    left, right = finalize([segment("Yes", 0, 500, words=[word("Yes", 0, 500)]),
                            segment("No", 0, 300, who="S2", words=[word("No", 0, 300)])])
    assert left["id"] != right["id"]
    assert [r["words"][0]["text"] for r in (left, right)] == ["Yes", "No"]
    crossed, = finalize([segment("line", 0, 1200, words=[word("line", 0, 1200)])], jump)
    assert "words" not in crossed and crossed["processing"]["timing"] == "invalid"
    assert db.seconds(crossed) == pytest.approx(1.2)
    from alldayrec.conversations import split
    assert split([crossed]) == [], "a gap is not minutes of speech"


def test_clock_rehydrates_both_sides_of_squeezed_silence(tmp_path, monkeypatch):
    db.open_db(tmp_path / "clock.db")
    monkeypatch.setattr(asr, "SQUEEZE_KEEP_S", 3.0)

    async def provider(x, partial=None):
        assert len(x) == 9500 * 16
        return [segment("Hello world", 1000, 6000, words=[word("Hello", 1000, 5000), word(" world", 5000, 6000)])]

    monkeypatch.setitem(asr.PROVIDERS, "qwen", provider)
    pieces = anyio.run(asr.engine_segs, np.zeros(60 * SR, np.int16), [(10, 12), (30, 31.5)], None, "qwen")
    row, = finalize(pieces)
    assert [(w["start_ms"], w["end_ms"]) for w in row["words"]] == [(ms(9.5), ms(13.5)), (ms(28.5), ms(29.5))]
    assert row["processing"]["version"] == alignment.VERSION


@pytest.mark.parametrize("bad", [None, "no", [None], [dict(text="a", start_ms="0", end_ms=3)],
                                 [word("a", -1, 42)], [word("x", 0, 1)], [word("a", 100, 99)],
                                 [word("a", 10, float("nan"))], [word("a", 0, 900), word("b", 500, 950)]])
def test_invalid_alignment_does_not_fail_or_repeat_paid_asr(tmp_path, monkeypatch, bad):
    db.open_db(tmp_path / "malformed.db")
    called = []

    async def provider(x, partial=None):
        called.append(True)
        return [segment("ab", 0, 1000, words=bad)]

    monkeypatch.setitem(asr.PROVIDERS, "qwen", provider)
    result = anyio.run(asr.engine_segs, np.ones(SR, np.int16), [], None, "qwen")
    row, = finalize(result)
    assert row["text"] == "ab" and "words" not in row and len(called) == 1


def test_adapters_preserve_punctuation_without_guessing():
    q, = qwen_asr.sentences([{"sentences": [dict(text="好。", begin_time=200, end_time=900,
                                                 words=[dict(text="好", begin_time=200, end_time=600, punctuation="。")])]}])
    assert q["words"] == [word("好。", 200, 600)] and q["end_ms"] == 600
    v, = volc_asr.utterances({"result": {"utterances": [dict(text="Yes! OK", start_time=0, end_time=1000,
        words=[dict(text="Yes", start_time=0, end_time=300), dict(text="OK", start_time=500, end_time=900)])]}})
    assert "".join(w["text"] for w in v["words"]) == v["text"]
    assert not alignment.provider_words([{"text": "Blue", "a": 0, "b": 1}], "Red", "a", "b")


@pytest.mark.parametrize("given", [True, False])
def test_real_token_starts_only_no_generated_end(tmp_path, monkeypatch, given):
    db.open_db(tmp_path / "local.db")
    rec = Rec({2: ([" 测", " 试", " G", "it"], [.2, .4, .6, .8] if given else [])})
    monkeypatch.setattr(local_asr, "recognizer", lambda: rec)
    segs = anyio.run(asr.engine_segs, np.ones(2 * SR, np.int16), [], None, "local")
    row, = finalize([dict(g, speaker="S1") for g in segs])
    assert row["text"] == "测试 Git"
    if not given:
        assert "words" not in row and row["processing"]["timing"] == "unavailable"
        return
    assert row["processing"]["timing"] == "token" and row["processing"]["partial"]
    assert "".join(w["text"] for w in row["words"]) == row["text"]
    assert [w["start_ms"] for w in row["words"]] == [ms(.2), ms(.4), ms(.6), ms(.8)]
    assert all("end_ms" not in w for w in row["words"])


def test_old_reader_upgrade_rollback_and_relabel(tmp_path, monkeypatch):
    path = tmp_path / "old.db"
    with closing(sqlite3.connect(path)) as c:
        c.execute("CREATE TABLE sentences (id TEXT NOT NULL, start TEXT NOT NULL, end TEXT NOT NULL, speaker TEXT,"
                  " speaker_confidence REAL, text TEXT, source TEXT, engine TEXT, shown_at TEXT, dictation TEXT,"
                  " music INTEGER, late INTEGER NOT NULL DEFAULT 0, late_job INTEGER)")
        c.execute("INSERT INTO sentences (id,start,end,speaker,text) VALUES ('old','2023-10-01T10:00:00','2023-10-01T10:00:02','S1','old')")
        c.commit()
    with closing(db.read_only(path)) as ro, monkeypatch.context() as m:
        m.setattr(db, "conn", lambda: ro)
        old, = db.sentences("", "z")
        assert "processing" not in old and "words" not in old
    db.open_db(path)
    row, = finalize([segment("one", 10, 300, words=[word("one", 10, 300)])])
    row["source"] = "desk"
    with pytest.raises(RuntimeError), db.tx() as c:
        db.insert_sentences(c, [row])
        raise RuntimeError()
    assert db.sentences("", "z") == [old]
    with db.tx() as c:
        db.insert_sentences(c, [row])
        c.execute("UPDATE sentences SET speaker='S2' WHERE id=?", (row["id"],))
    db.close_thread()
    db.open_db(path)
    assert db.sentences("", "z") == [old, dict(row, speaker="S2")]


@pytest.mark.parametrize("backfill", [False, True])
def test_capture_clock_round_trip_through_final_and_late(tmp_path, monkeypatch, backfill):
    async def provider(x, partial=None):
        return [dict(text="red blue", start_ms=500, end_ms=12000,
                     words=[dict(word("red", 500, 5500), other="not for storage"), word(" blue", 5600, 12000)])]

    rig(tmp_path, monkeypatch, provider)
    monkeypatch.setitem(core.state, "commit", "abcd012")
    monkeypatch.setitem(core.state, "diarize", None)
    body = wav(tone(1, 13))
    device = D if backfill else DEVICE
    if backfill:
        audio.save(device, ms(0), body, "audio/wav")
        job = span(0, 13)
        anyio.run(late.process, job)
        anyio.run(late.process, job)
    else:
        tenant.T().watch_until = 0
        save(BASE, body)
        db.put_kv(f"end_at:{device}", core.iso(clock(13)))

        async def run():
            async with anyio.create_task_group() as tg:
                tg.start_soon(device_pipeline.pipeline, device)
                with anyio.fail_after(10):
                    while db.kv(f"end_at:{device}") or not db.sentences("", "z"):
                        await anyio.sleep(.05)
                tg.cancel_scope.cancel()
        anyio.run(run)
    row, = db.sentences("", "z")
    assert row["source"] == device and row["text"] == "red blue"
    assert [w["start_ms"] for w in row["words"]] == [ms(.5), ms(5.6)]
    assert row["processing"]["layer"] == ("late" if backfill else "final")
    assert row["processing"]["commit"] == "abcd012"
    assert "not for storage" not in json.dumps(row)
    record, = db.conversations()
    assert db.conversation_sentences(record) == [row]
    assert anyio.run(routes_api.conversation, record["id"])["rows"] == [row]
    with db.tx() as c:  # simulate expired media without touching the transcript
        c.execute("DELETE FROM pieces WHERE device=?", (device,))
    reply = anyio.run(routes_api.conversation, record["id"])
    assert not reply["audio_available"] and reply["rows"] == [row]


def test_split_keeps_words_on_their_own_rows(tmp_path):
    from test_nemotron import aba, example

    db.open_db(tmp_path / "tracks.db")
    segs = [example()]
    transcript.label_sentences(diarist.Diarist({}), lambda y: np.array([1., 0.]), segs, np.ones(13 * SR, np.int16), diarize=aba)
    rows = finalize(segs)
    assert [r["text"] for r in rows] == ["Red", "!", "Blue"]
    assert [r["words"][0]["text"] for r in rows] == ["Red", "!", "Blue"]
    assert [r["words"][0]["start_ms"] for r in rows] == [ms(.5), ms(5.7), ms(5.98)]
    assert all(r["processing"]["diarization"] == "nemotron" for r in rows)


def test_partial_word_starts_never_imply_a_spoken_end(tmp_path, monkeypatch):
    db.open_db(tmp_path / "partial.db")

    async def provider(x, partial=None):
        return [segment("one two", 0, 1000, words=[word("one", 0, 100), dict(text=" two", start_ms=500)])]

    monkeypatch.setitem(asr.PROVIDERS, "qwen", provider)
    segs = anyio.run(asr.engine_segs, np.ones(SR, np.int16), [], None, "qwen")
    assert "words" not in segs[0]  # no complete alignment for the speaker splitter
    row, = finalize(segs)
    assert row["processing"]["partial"]
    assert row["words"][0]["end_ms"] == ms(.1)
    assert row["words"][1]["start_ms"] == ms(.5) and "end_ms" not in row["words"][1]


def test_fallback_records_selected_model_not_provider_error_or_private_config(tmp_path, monkeypatch):
    db.open_db(tmp_path / "fallback.db")

    async def failed(x, partial=None):
        raise RuntimeError("synthetic error payload")

    async def backup(x, partial=None):
        return [segment("ok", 0, 1000, words=[dict(word("ok", 0, 900), track_top2="raw scores")])]

    monkeypatch.setitem(asr.PROVIDERS, "fake", failed)
    monkeypatch.setitem(asr.PROVIDERS, "qwen", backup)
    monkeypatch.setattr(asr, "ENGINE_FALLBACK", "qwen")
    monkeypatch.setattr(qwen_asr, "MODEL", "custom/fixture")
    segs = anyio.run(asr.engine_segs, np.ones(SR, np.int16), [], None, "fake")
    row, = finalize(segs)
    assert row["processing"]["fallback"] and row["processing"]["model"].startswith("custom@")
    assert not any(t in json.dumps(row) for t in ("custom/fixture", "synthetic error payload", "raw scores"))


@pytest.mark.parametrize("engine", ["stepfun-sse", "stepfun"])
def test_stepfun_only_native_deltas_reach_final_evidence(tmp_path, monkeypatch, engine):
    from alldayrec import stepfun_asr

    db.open_db(tmp_path / "delta.db")
    # Repeated collapsed deltas are spread between their neighbours to place the text.
    # Only those neighbours carry native timestamps. A second sentence is outside the file turn.
    deltas = [dict(delta=t, start_time=a, end_time=b, other="not for storage")
              for t, a, b in (("甲", 100, 300), ("乙", 500, 500), ("丙", 500, 500),
                              ("丁。", 800, 1000), ("尾", 2800, 3000))]
    spread = stepfun_asr.spread(deltas, 3200)
    assert spread[1]["start_time"] == 300 and deltas[1]["start_time"] == 500

    async def fake_deltas(x, partial, engine):
        return spread

    async def file_turns(x):
        return [dict(text="different", speaker="first", start_ms=0, end_ms=1200,
                     words=[word("different", 10, 1100)])]

    monkeypatch.setattr(asr, "sse", fake_deltas)
    monkeypatch.setattr(asr, "diarize", file_turns)
    segs = anyio.run(asr.engine_segs, np.ones(4 * SR, np.int16), [], None, engine)
    first, last = finalize([dict(g, speaker=g.get("speaker") or "S?") for g in segs])
    assert first["text"] == "甲乙丙丁。" and first["processing"]["timing"] == "token"
    assert first["processing"]["partial"] and first["words"] == [
        dict(word("甲", ms(.1), ms(.3)), char_start=0, char_end=1),
        dict(word("丁。", ms(.8), ms(1)), char_start=3, char_end=5)]
    assert last["words"] == [dict(word("尾", ms(2.8), ms(3)), char_start=0, char_end=1)]
    assert "not for storage" not in json.dumps(first)


def test_stepfun_missing_end_and_interpolated_only(tmp_path):
    from alldayrec import stepfun_asr

    def final(deltas):
        g, = stepfun_asr.sentences(stepfun_asr.spread(deltas, 1000))
        normalized = alignment.prepare(g, 1000, [(0, 1000)])
        return finalize([dict(normalized, speaker="S?")])[0]

    a = final([dict(delta="one", start_time=100), dict(delta=" two", start_time=400, end_time=800)])
    assert a["words"][0] == dict(text="one", start_ms=ms(.1), char_start=0, char_end=3)
    tail = final([dict(delta="first", start_time=50, end_time=200), dict(delta=" last", start_time=300)])
    assert tail["text"] == "first last" and tail["words"][-1] == dict(
        text=" last", char_start=5, char_end=10, start_ms=ms(.3))
    lone = final([dict(delta="alone", start_time=400)])
    assert lone["text"] == "alone" and "end_ms" not in lone["words"][0]
    from alldayrec import late_merge
    db.open_db(tmp_path / "point.db")
    job = span(0, 2)
    lone.update(source=D, engine="stepfun-sse")
    for _ in range(2):
        late_merge.attach(job, [dict(lone)], {}, {})
    kept, = db.sentences("", "z")
    assert kept["text"] == "alone" and kept["words"] == lone["words"] and db.seconds(kept) == 0
    b = final([dict(delta=x, start_time=500, end_time=500) for x in ("一", "二")])
    assert b["text"] == "一二" and "words" not in b and b["processing"]["timing"] == "unavailable"
