"""Co-recordings: independent live, final and delayed ASR; historical standby remains replayable.

Use the same synthetic room, gain and walk-out fixtures for all paths. Other devices' coverage,
loudness, clocks and obsolete handover state must never select the source of a new utterance.
"""
import datetime as dt
import json
import threading
import time

import anyio
import numpy as np
import pytest

from alldayrec import ask, asr, audio, colocate, core, db, device_pipeline, infer, late, late_store, qwen_stream, ws
from alldayrec.pipeline_state import PipelineState
from alldayrec.tenant import T
from test_backlog import EnergyVad, hear, rig, tone, wav
from test_stream import FakeSession

X, Y = "LR-TEST-A", "LR-TEST-B"
T0 = round(time.time() * 1000) // 1000 * 1000 - 3600_000  # an hour ago: no piece waits for audio to come
F = audio.ENV_MS


def walk(seed: int, n: int) -> np.ndarray:
    """A room's level (-dBFS) each ENV_MS: speech and pauses rising and falling between 30 and 70."""
    rng, lv = np.random.default_rng(seed), np.zeros(n)
    for i, e in enumerate(rng.normal(0, 3, n)):  # a level that wanders and comes back (AR(1)), and each frame's own
        lv[i] = 0.9 * lv[i - 1] + e
    return np.clip(50 + lv + rng.normal(0, 2, n), 30, 70)


def put(device: str, lv: np.ndarray, start_s: float = 0, piece_s: int = 2):
    """Pieces of piece_s carrying levels lv from T0 + start_s."""
    k = piece_s * 1000 // F
    rows = []
    for i in range(0, len(lv), k):
        env = bytes(np.round(lv[i:i + k] * 2).astype(np.uint8))
        rows.append((device, round(T0 + start_s * 1000 + i * F), len(env) * F / 1000, env))
    with db.tx() as t:
        t.executemany("INSERT INTO pieces (device, start_ms, seconds, path, env) VALUES (?, ?, ?, 'x', ?)", rows)


def squash(lv: np.ndarray, k: float) -> np.ndarray:
    """The same room heard with its rise and fall k times as deep (a worse microphone: k < 1)."""
    return 50 + (lv - 50) * k


def at(s: float) -> int:
    return round(T0 + s * 1000)


@pytest.fixture
def store(tmp_path):
    db.open_db(tmp_path / "live.db")
    return tmp_path


def test_envelope():
    x = (0.1 * 32767 * np.sin(np.arange(int(1.7 * audio.SR)) / 3)).astype(np.int16)  # -23 dBFS
    e = np.frombuffer(audio.envelope(x), np.uint8)
    assert len(e) == 3 and all(abs(v / 2 - 23) < 0.6 for v in e), e
    assert audio.envelope(np.zeros(audio.SR, np.int16)) == b"\xff\xff", "no signal is no level"


def test_correlation(store):
    room, other = walk(1, 1200), walk(2, 1200)
    put(X, room)
    put(Y, room + 8 + np.random.default_rng(3).normal(0, 2, 1200), start_s=3.5)  # louder, its clock 3.5 s off, its own noise
    put("LR-TEST-C", other)
    assert colocate.correlation(X, Y, at(100), at(400)) > 0.9
    assert abs(colocate.correlation(X, "LR-TEST-C", at(100), at(400))) < 0.3
    assert colocate.correlation(X, Y, at(700), at(1000)) is None, "no levels there"
    assert colocate.correlation(X, Y, at(500), at(800)) is None, "under MIN_FRAMES of the window"


@pytest.mark.parametrize("other", [Y, "import-example", "LR-TEST-C"])
@pytest.mark.parametrize("case", ["same", "apart", "no-levels", "stuck", "quiet", "clock", "newcomer", "gap", "walkout"])
@pytest.mark.parametrize("processed", ["final", "late"])
def test_late_range_is_never_delegated(store, monkeypatch, other, case, processed):
    """A time window covered on a different recorder still gets processed on X.

    The same device's processed prefix and suffix, including historical standby coverage,
    are left intact. The middle of the range is read once even after a retry.
    """
    room = walk(9, 1200)
    put(X, room)
    lv = {
        "same": room,
        "apart": walk(10, 1200),
        "no-levels": np.full_like(room, 127.5),
        "stuck": np.full_like(room, 50),
        "quiet": squash(room, 0.4),
        "walkout": np.r_[room[:600], walk(11, 600)],
    }.get(case, room)
    start = {"newcomer": 300, "clock": 3.5}.get(case, 0)
    put(other, lv, start_s=start)
    if case == "gap":
        db.conn().execute("DELETE FROM pieces WHERE device=? AND start_ms=?", (other, at(300)))
    db.put_kv(f"finalized_to:{X}", core.iso(dt.datetime.fromtimestamp(at(610) / 1000)))
    db.put_kv(f"standby:{X}", {"of": other, "since": at(100)})
    with db.tx() as t:
        db.record_processed(t, other, [[at(0), at(600)]], processed)
        db.record_processed(t, X, [[at(0), at(280)]], "standby")
        db.record_processed(t, X, [[at(320), at(600)]], "final")
        late_store.enqueue(t, X, at(0), at(600), round(time.time() * 1000), True)

    monkeypatch.setattr(infer, "StreamVad", EnergyVad)
    read = []

    def samples(d, a, b, bad=None):
        assert threading.current_thread() is not threading.main_thread()
        read.append((d, a, b))
        return np.zeros(round((b - a) * audio.SR / 1000), np.int16)

    monkeypatch.setattr(late, "read_exact", samples)
    span = late_store.claim()
    assert json.loads(span["ranges"]) == [[at(280), at(320)]]
    anyio.run(late.process, span)
    assert read == [(X, at(280), at(310)), (X, at(310), at(320))]
    assert db.processed(X, at(0), at(600), "standby") == [[at(0), at(280)]]
    assert db.processed(X, at(0), at(600), "late") == [[at(280), at(320)]]
    assert db.processed(other, at(0), at(600), processed) == [[at(0), at(600)]]
    assert db.conn().execute("SELECT status FROM late_spans").fetchone()[0] == "done"
    with db.tx() as t:
        late_store.enqueue(t, X, at(0), at(600), round(time.time() * 1000), True)
    assert late_store.claim() is None


def test_question_does_not_follow_legacy_standby(store):
    """A question recorded on one microphone must never use a peer's drafts or partials."""
    lo = dt.datetime.fromtimestamp(at(0) / 1000)
    hi = lo + dt.timedelta(seconds=5)
    for d in (X, Y):
        db.put_kv(f"standby:{d}", {"of": Y if d == X else X, "since": at(0)})
        row = {"start": core.iso(lo), "end": core.iso(hi), "source": d, "text": d}
        T().devices[d] = PipelineState(drafts=[row], partial={**row, "text": d + "?"})
    for d in (X, Y):
        assert [r["text"] for r in ask.said(d, lo, hi)] == [d, d + "?"]


# two pipelines over stored audio

PIECE_S, N = 10, 90  # 15 min in pieces of 10 s; a 2 s tone each 30 s (the fake engines read its number back)


def recording(room: int, noise: int, first: int = 0, at: int = 10, floor: float = 0) -> np.ndarray:
    """15 min in a room whose level walks (seed room; noise the VAD hears no speech in, its own seed), a tone each
    30 s from `at` s, numbered from first; floor: the device's own hiss (RMS) under the room (hears it worse)."""
    lv = 10 ** (-walk(room, N * PIECE_S * 1000 // F) / 20) * 32768 * 0.25  # under the energy VAD's 500
    x = (np.random.default_rng(noise).normal(0, 1, N * PIECE_S * audio.SR) * (np.repeat(lv, audio.SR * F // 1000) + floor)).astype(np.int16)
    for k in range(N * PIECE_S // 30):
        i = (k * 30 + at) * audio.SR
        x[i:i + 2 * audio.SR] = tone(first + k, 2)
    return x


def run_two(tmp_path, monkeypatch, xa, xb, b_upto=N * PIECE_S, b_after=False, holes=None, a_from=0):
    """X's and Y's pipelines over their stored audio of an hour ago, X's from a_from s, Y's only to b_upto; b_after:
    Y's starts once X's is done (its final layer behind); holes: {device: piece index} saved 1 s short. Their final
    rows' texts."""
    rig(tmp_path, monkeypatch, hear)
    t0 = dt.datetime.fromtimestamp(time.time() - 3600).replace(microsecond=0)
    for d, x, upto, start in ((X, xa, N * PIECE_S, a_from), (Y, xb, b_upto, 0)):
        for k in range(start // PIECE_S, upto // PIECE_S):
            short = audio.SR if (holes or {}).get(d) == k else 0
            audio.save(d, round((t0 + dt.timedelta(seconds=k * PIECE_S)).timestamp() * 1000),
                       wav(x[k * PIECE_S * audio.SR:(k + 1) * PIECE_S * audio.SR - short]), "audio/wav")
        db.put_kv(f"end_at:{d}", core.iso(t0 + dt.timedelta(seconds=upto)))  # the recorder stopped: its last piece is cut

    async def until_final(d, upto):
        for _ in range(240):
            if (st := T().devices.get(d)) and st.done_to and st.done_to >= t0 + dt.timedelta(seconds=upto - 1):
                return
            await anyio.sleep(0.5)
        raise AssertionError((d, T().devices.get(d) and T().devices[d].done_to))

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, X)
            if not b_after:
                tg.start_soon(device_pipeline.pipeline, Y)
            await until_final(X, N * PIECE_S)
            if b_after:
                tg.start_soon(device_pipeline.pipeline, Y)
            await until_final(Y, b_upto)
            tg.cancel_scope.cancel()
    anyio.run(run)
    return [r["text"] for r in db.sentences("", "z", source=X)], [r["text"] for r in db.sentences("", "z", source=Y)]


ALL = [str(k) for k in range(30)]


def test_two_pipelines_together(tmp_path, monkeypatch):
    a, b = run_two(tmp_path, monkeypatch, recording(11, 1), recording(11, 2))
    assert a == b == ALL
    assert db.conn().execute("SELECT count(*) FROM processed_audio WHERE layer='standby'").fetchone()[0] == 0
    assert not any(db.kv(f"standby:{d}") for d in (X, Y))
    members = db.conversations()
    assert {m["device"] for m in members} == {X, Y}
    assert len({m["id"] for m in members}) == len(members)
    for c in members:
        assert {r["source"] for r in core.conversation_rows(c)} == {c["device"]}


def test_two_pipelines_together_hole_in_the_others_audio(tmp_path, monkeypatch):
    """X and Y drop different seconds of silence. Neither inherits the other's holes or new late jobs."""
    a, b = run_two(tmp_path, monkeypatch, recording(11, 1), recording(11, 2), holes={X: 53, Y: 41})
    assert a == b == ALL
    assert not db.conn().execute("SELECT 1 FROM late_spans").fetchone()
    for d, hole in ((X, 539), (Y, 419)):
        heard = db.processed(d, 0, 2 ** 62, "final")
        lo = min(r[0] for r in heard)
        assert late_store.subtract([[lo, lo + 900_000]], heard) == [[lo + hole * 1000, lo + (hole + 1) * 1000]]


def test_two_pipelines_apart(tmp_path, monkeypatch):
    a, b = run_two(tmp_path, monkeypatch, recording(13, 1), recording(14, 2, 100, 25))
    assert a == ALL and b == [str(k) for k in range(100, 130)], (a, b)


def test_two_pipelines_first_one_gone(tmp_path, monkeypatch):
    """Y stops halfway and its final layer starts only after X has finished."""
    a, b = run_two(tmp_path, monkeypatch, recording(15, 1), recording(15, 2), b_upto=450, b_after=True)
    assert a == ALL and b == ALL[:15]


def test_two_pipelines_better_one_joins(tmp_path, monkeypatch):
    """X joins a noisier Y after 5 minutes. Both transcribe their entire coverage."""
    a, b = run_two(tmp_path, monkeypatch, recording(11, 1), recording(11, 2, floor=60), a_from=300)
    assert a == ALL[10:] and b == ALL
    assert not db.conn().execute("SELECT 1 FROM late_spans").fetchone()


def test_conversation_lists_who_stood_by_short(store):
    """A 20 s conversation whose 20 s alone do not correlate (each its own noise in a quiet moment): judged on the
    WINDOW_S around it, as older versions did."""
    from alldayrec import routes_api
    room = walk(23, 1200)
    put(X, room)
    put(Y, np.r_[room[:600], walk(24, 40) - 25, room[640:]])
    c = dict(id="c2", start=core.iso(dt.datetime.fromtimestamp(at(300) / 1000)), end=core.iso(dt.datetime.fromtimestamp(at(320) / 1000)),
             participants=[], sentences=0, speech_s=0, device=X)
    with db.tx() as t:
        db.insert_conversation(t, c)
        db.record_processed(t, Y, [[at(300), at(320)]], "standby")
    assert (colocate.correlation(X, Y, at(300), at(320)) or 0) < colocate.R_TOGETHER
    assert anyio.run(routes_api.conversation, "c2")["standby"] == [Y]


def test_conversation_lists_who_stood_by(store):
    from alldayrec import routes_api
    put(X, walk(17, 1200))
    put(Y, walk(17, 1200))
    c = dict(id="c1", start=core.iso(dt.datetime.fromtimestamp(at(100) / 1000)), end=core.iso(dt.datetime.fromtimestamp(at(400) / 1000)),
             participants=[], sentences=0, speech_s=0, device=X)
    with db.tx() as t:
        db.insert_conversation(t, c)
        db.record_processed(t, Y, [[at(300), at(500)]], "standby")
    assert anyio.run(routes_api.conversation, "c1")["standby"] == [Y]
    with db.tx() as t:
        db.record_processed(t, X, [[at(100), at(400)]], "standby")  # its own does not count
    assert anyio.run(routes_api.conversation, "c1")["standby"] == [Y]
    put("LR-TEST-C", walk(21, 1200))  # stood by for a fourth device elsewhere: not this conversation's
    with db.tx() as t:
        db.record_processed(t, "LR-TEST-C", [[at(100), at(400)]], "standby")
    assert anyio.run(routes_api.conversation, "c1")["standby"] == [Y]


def test_slow_engine_with_peer_joining_and_leaving(tmp_path, monkeypatch):
    """X starts alone, records alongside Y, then moves away. While X's first piece is in flight,
    another engine job can start, without waiting for Y to process anything."""
    concurrent = anyio.Event()
    calls = []

    async def slow(x, partial=None):
        calls.append(len(x))
        if len(calls) > 1:
            concurrent.set()
        with anyio.fail_after(10):
            await concurrent.wait()
        return await hear(x)
    monkeypatch.setattr(device_pipeline, "FINAL_ASR_CONCURRENCY", 2)
    rig(tmp_path, monkeypatch, slow)
    t0 = dt.datetime.fromtimestamp(time.time() - 3600).replace(microsecond=0)
    S = audio.SR
    xa = np.r_[recording(11, 1, floor=60)[:600 * S], recording(13, 1, 50, 25)[600 * S:]]  # with Y (hears worse), then elsewhere
    xb = recording(11, 2, 100)
    for d, x, first in ((X, xa, 0), (Y, xb, 27)):
        for k in range(first, N):
            audio.save(d, round((t0 + dt.timedelta(seconds=k * PIECE_S)).timestamp() * 1000),
                       wav(x[k * PIECE_S * S:(k + 1) * PIECE_S * S]), "audio/wav")
    db.put_kv(f"end_at:{X}", core.iso(t0 + dt.timedelta(seconds=N * PIECE_S)))

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, X)
            for _ in range(240):
                if (st := T().devices.get(X)) and st.done_to and st.done_to >= t0 + dt.timedelta(seconds=N * PIECE_S - 1):
                    break
                await anyio.sleep(0.5)
            tg.cancel_scope.cancel()
    anyio.run(run)
    assert concurrent.is_set()
    lo, hi = (round((t0 + dt.timedelta(seconds=s)).timestamp() * 1000) for s in (0, N * PIECE_S))
    assert late_store.union(db.processed(X, lo, hi, "final")) == [[lo, hi]]
    assert db.processed(X, lo, hi, "standby") == []
    assert not db.conn().execute("SELECT 1 FROM late_spans").fetchone()
    assert [r["text"] for r in db.sentences("", "z", source=X)] == ALL[:20] + [str(k) for k in range(70, 80)]


def test_blocked_device_does_not_hold_its_peers_commit(tmp_path, monkeypatch):
    """While X waits for its engine, Y commits the same audio. Releasing X must not skip its own speech."""
    blocked, release = anyio.Event(), anyio.Event()

    async def engine(x, partial=None):
        if not blocked.is_set():  # only X has started at this point
            blocked.set()
            await release.wait()
        return await hear(x)

    rig(tmp_path, monkeypatch, engine)
    # Even if the leading turn lacks a speaker label, the remaining turns clear MIN_S.
    data = wav(np.concatenate([np.r_[tone(i, 3), np.zeros(audio.SR, np.int16)] for i in range(5)]))
    for device in (X, Y):
        audio.save(device, at(0), data, "audio/wav")
        db.put_kv(f"end_at:{device}", core.iso(dt.datetime.fromtimestamp(at(20) / 1000)))

    async def wait_closed(d):
        while not db.last_conversation(d, ""):
            await anyio.sleep(0.05)
        assert [r["text"] for r in db.sentences("", "z", source=d)] == ["0", "1", "2", "3", "4"]
        assert db.processed(d, at(0), at(20), "final") == [[at(0), at(20)]]

    async def run():
        with anyio.fail_after(20):
            async with anyio.create_task_group() as tg:
                tg.start_soon(device_pipeline.pipeline, X)
                await blocked.wait()
                tg.start_soon(device_pipeline.pipeline, Y)
                await wait_closed(Y)
                assert not db.sentences("", "z", source=X)
                assert not db.processed(X, at(0), at(20))
                release.set()
                await wait_closed(X)
                tg.cancel_scope.cancel()

    anyio.run(run)
    assert {c["device"] for c in db.conversations()} == {X, Y}


def live_rig(tmp_path, monkeypatch):
    """Live captions must advance independently even when both final engines keep waiting."""
    async def never(x, partial=None):
        await anyio.sleep_forever()
    rig(tmp_path, monkeypatch, never)
    monkeypatch.setattr(asr, "DRAFT_ENGINE", "qwen-stream")
    monkeypatch.setattr(qwen_stream, "Session", FakeSession)
    monkeypatch.setattr(FakeSession, "ends_first", False)
    FakeSession.opened = []

    async def broadcast(msg):
        pass
    monkeypatch.setattr(ws, "broadcast", broadcast)


def test_two_live_devices_both_draft(tmp_path, monkeypatch):
    live_rig(tmp_path, monkeypatch)
    db.put_kv(f"standby:{Y}", {"of": X, "since": at(0)})
    S, n = audio.SR, 8  # a tone each 3 s; each device its own noise under the VAD's
    xs = {d: np.concatenate([np.r_[tone(7 + j, 1), (np.random.default_rng(seed * 10 + j).normal(0, 60, 2 * S)).astype(np.int16)]
                             for j in range(n)]) for d, seed in ((X, 1), (Y, 2))}
    live0 = dt.datetime.fromtimestamp(round(time.time()) + 2)

    async def run():
        async with anyio.create_task_group() as tg:
            for d in (X, Y):
                tg.start_soon(device_pipeline.pipeline, d)
            for k in range(3 * n):
                await anyio.sleep(live0.timestamp() + k + 1 - time.time())
                for d in (X, Y):
                    await anyio.to_thread.run_sync(audio.save, d, round((live0 + dt.timedelta(seconds=k)).timestamp() * 1000),
                                                   wav(xs[d][k * S:(k + 1) * S]), "audio/wav")
            await anyio.sleep(3)
            tg.cancel_scope.cancel()
    anyio.run(run)
    a, b = ({r["text"] for r in db.drafts("", None, d)} for d in (X, Y))
    every = {str(7 + j) for j in range(n)}
    assert a == b == every, (a, b)


def test_drafter_leaves_no_gap(tmp_path, monkeypatch):
    """When one device walks away or its BLE connection drops, the other keeps all of its drafts."""
    live_rig(tmp_path, monkeypatch)
    S, n, m = audio.SR, 8, 8
    sec = lambda j, seed: np.r_[tone(7 + j, 1), np.random.default_rng(seed * 100 + j).normal(0, 60, 2 * S).astype(np.int16)]
    live0 = dt.datetime.fromtimestamp(round(time.time()) + 2)

    async def run():
        async with anyio.create_task_group() as tg:
            for d in (X, Y):
                tg.start_soon(device_pipeline.pipeline, d)
            for k in range(3 * (n + m)):
                j = k // 3
                if j == n:
                    assert all(T().devices[d].drafting for d in (X, Y))
                await anyio.sleep(live0.timestamp() + k + 1 - time.time())
                for d, seed in ((X, 1), (Y, 2)):
                    if j < n or d != X:
                        await anyio.to_thread.run_sync(audio.save, d, round((live0 + dt.timedelta(seconds=k)).timestamp() * 1000),
                                                       wav(sec(j, seed)[(k % 3) * S:(k % 3 + 1) * S]), "audio/wav")
            await anyio.sleep(3)
            tg.cancel_scope.cancel()
    anyio.run(run)
    for d, upto in ((X, n), (Y, n + m)):
        assert {r["text"] for r in db.drafts("", None, d)} == {str(7 + j) for j in range(upto)}


@pytest.mark.parametrize("devices", [(X, Y), (Y, X), (X, Y, "import-sample")])
@pytest.mark.parametrize("lag_ms", [0, 3500])
@pytest.mark.parametrize("restart", [False, True])
def test_delayed_uploads_of_same_tones_remain_independent(tmp_path, monkeypatch, devices, lag_ms, restart):
    """Two microphones (optionally an import), original or shifted clocks, repeated uploads.
    A replay of the claim after restart must only pay for the not-yet-transcribed device.
    """
    calls = []

    async def count(x, partial=None):
        calls.append(len(x))
        return await hear(x)

    rig(tmp_path, monkeypatch, count)
    pcm = np.concatenate([np.r_[tone(i, 3), np.zeros(audio.SR, np.int16)] for i in range(4)])
    data = wav(pcm)
    for i, device in enumerate(devices):
        start = at(0) + i * lag_ms
        db.put_kv(f"finalized_to:{device}", core.iso(dt.datetime.fromtimestamp(at(300) / 1000)))
        audio.save(device, start, data, "audio/wav")
        audio.save(device, start, data, "audio/wav")
        late_store.release(device)
        span = late_store.claim()
        assert span["device"] == device
        if restart:
            late_store.recover()
            span = late_store.claim()
            assert span["device"] == device
        anyio.run(late.process, span)
        assert late_store.claim() is None
        assert len(calls) == i + 1
        rows = db.sentences("", "z", source=device)
        assert [r["text"] for r in rows] == ["0", "1", "2", "3"]
        assert db.processed(device, start, start + 16_000, "late") == [[start, start + 16_000]]
    assert {c["device"] for c in db.conversations()} == set(devices)
