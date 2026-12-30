"""Final-piece sample errors (HTTP 400 / 413 / 422, onnxruntime InvalidArgument) in device_pipeline:
- paid ASR is never re-called once its segments exist;
- sample errors back off up to FINAL_SAMPLE_ERROR_TRIES and then degrade to S? (preserving ASR text), so later
  pieces never stall; a piece with no ASR segments yet keeps retrying without a cap (no text to keep);
- transient sample errors that clear before the limit recover normally with full speaker labels;
- transient network/5xx errors keep retrying past FINAL_SAMPLE_ERROR_TRIES without degrading or dropping the piece.
"""
import datetime as dt
import logging
import time
import types

import anyio
import httpx2
import numpy as np
import pytest
from onnxruntime.capi.onnxruntime_pybind11_state import InvalidArgument

from alldayrec import compute
from alldayrec import core
from alldayrec import db
from alldayrec import device_pipeline
from alldayrec import infer_server
from alldayrec import threads
from alldayrec import voiceprint_backfill
from test_backlog import DEVICE, PIECE_S, SR, heard, rig, save, tone, wav
from test_compute import TOKEN, bound, serve

VOICE = np.array([0.0, 1.0, 0.0, 0.0], np.float32)


def http_error(status: int, path: str = "/embed") -> httpx2.HTTPStatusError:
    req = httpx2.Request("POST", f"http://infer.test{path}")
    resp = httpx2.Response(status, request=req, json={"error": f"bad sample {status}"})
    return httpx2.HTTPStatusError(f"HTTP {status}", request=req, response=resp)


def seed_two_pieces(t0: dt.datetime):
    """Two 60 s pieces, each with two 3 s tones separated by 3 s of silence (tones 0,1 in piece 0; tones 2,3 in piece 1)
    so a healthy piece clusters its second sentence into S1 immediately while a degraded piece leaves both as S?."""
    silence = np.zeros(PIECE_S * SR, np.int16)
    for i in range(2):
        a, b = 2 * i, 2 * i + 1
        pcm = np.concatenate([silence[:10 * SR], tone(a, 3), silence[:3 * SR], tone(b, 3), silence[19 * SR:]])
        save(t0 + dt.timedelta(seconds=PIECE_S * i), wav(pcm))
    db.put_kv(f"end_at:{DEVICE}", core.iso(t0 + dt.timedelta(seconds=2 * PIECE_S)))


def tone_idx(y: np.ndarray) -> int:
    return round((float(np.median(np.abs(y.astype(np.int32)))) - 1000) / 50)


def fast_retries(monkeypatch, tries: int = 3):
    monkeypatch.setattr(device_pipeline, "FINAL_RETRY_S", 0.05)
    monkeypatch.setattr(device_pipeline, "FINAL_SAMPLE_ERROR_TRIES", tries)
    monkeypatch.setattr(device_pipeline, "FINAL_SAMPLE_ERROR_BACKOFF_S", (0.05, 0.2))
    monkeypatch.setattr(voiceprint_backfill, "POLL_INTERVAL_S", 0.05)
    monkeypatch.setattr(voiceprint_backfill, "RETRY_BACKOFF_S", (0.05, 0.2))
    monkeypatch.setattr(voiceprint_backfill, "SAMPLE_ERROR_TRIES", tries)
    monkeypatch.setattr(voiceprint_backfill, "SAMPLE_ERROR_BACKOFF_S", (0.05, 0.2))


async def run_until_done(timeout_s: float = 30.0):
    async with anyio.create_task_group() as tg:
        tg.start_soon(device_pipeline.pipeline, DEVICE)
        tg.start_soon(voiceprint_backfill.loop)
        with anyio.fail_after(timeout_s):
            while db.kv(f"end_at:{DEVICE}") or db.has_pending_voiceprints(DEVICE, "", "~"):
                await anyio.sleep(0.05)
        tg.cancel_scope.cancel()


@pytest.mark.parametrize("status", [400, 413, 422])
def test_sample_error_in_embed_degrades_without_repeating_asr(tmp_path, monkeypatch, caplog, status):
    """Piece 0 hits HTTP 400/413/422 in async voiceprint embed: ASR runs once and commits text immediately,
    backfill retries piece 0 up to SAMPLE_ERROR_TRIES with exact 10 -> 20 s exponential backoff on next_at,
    then skips piece 0 without blocking piece 1 (which labels as S1)."""
    asr_calls, embed_calls, recorded_delays = [], [], []

    async def engine(x, partial=None):
        segs = [{**g, "speaker": None} for g in heard(x)]
        asr_calls.append([g["text"] for g in segs])
        return segs

    rig(tmp_path, monkeypatch, engine)
    monkeypatch.setattr(voiceprint_backfill, "POLL_INTERVAL_S", 0.05)
    monkeypatch.setattr(voiceprint_backfill, "SAMPLE_ERROR_TRIES", 3)
    monkeypatch.setattr(voiceprint_backfill, "SAMPLE_ERROR_BACKOFF_S", (10.0, 60.0))

    real_schedule = voiceprint_backfill._schedule_retry

    def capture_schedule(t, device, sentence_id, job_version, tries, delay_s, reason):
        recorded_delays.append((sentence_id, tries, delay_s, reason))
        # Record real 10/20s delay above, then persist tiny wait so test completes quickly.
        ok = real_schedule(t, device, sentence_id, job_version, tries, delay_s, reason)
        t.execute(
            "UPDATE voiceprint_jobs SET next_at = ? WHERE device = ? AND sentence_id = ? AND job_version = ?",
            (time.time() + 0.02, device, sentence_id, int(job_version)),
        )
        return ok

    monkeypatch.setattr(voiceprint_backfill, "_schedule_retry", capture_schedule)

    def bad_on_piece0(y):
        idx = tone_idx(y)
        embed_calls.append(idx)
        if idx in (0, 1):
            raise http_error(status, "/embed")
        return VOICE

    monkeypatch.setitem(core.state, "embed", bad_on_piece0)
    t0 = dt.datetime.fromtimestamp(round(time.time()) - 600)
    seed_two_pieces(t0)

    with caplog.at_level(logging.WARNING, logger="live"):
        anyio.run(run_until_done)

    rows = db.sentences(core.iso(t0), core.iso(t0 + dt.timedelta(seconds=3 * PIECE_S)), source=DEVICE)
    assert [r["text"] for r in rows] == ["0", "1", "2", "3"], rows
    assert [r["speaker"] for r in rows[:2]] == ["S?", "S?"], "piece 0 skipped on sample error, keeping ASR text"
    assert rows[3]["speaker"] == "S1", f"piece 1 must label normally: {rows}"
    assert asr_calls.count(["0", "1"]) == 1 and asr_calls.count(["2", "3"]) == 1, f"paid ASR must not repeat: {asr_calls}"
    assert embed_calls.count(0) == 3 and embed_calls.count(1) == 3 and embed_calls.count(2) == 1 and embed_calls.count(3) == 1, embed_calls
    row0_delays = [d for sid, _, d, _ in recorded_delays if sid == rows[0]["id"]]
    row1_delays = [d for sid, _, d, _ in recorded_delays if sid == rows[1]["id"]]
    assert row0_delays == [10.0, 20.0], f"expected doubling backoff 10 -> 20 for row 0, got {row0_delays}"
    assert row1_delays == [10.0, 20.0], f"expected doubling backoff 10 -> 20 for row 1, got {row1_delays}"
    jobs = {r["sentence_id"]: (r["status"], r["reason"], r["tries"]) for r in db.conn().execute("SELECT sentence_id, status, reason, tries FROM voiceprint_jobs")}
    assert jobs[rows[0]["id"]] == ("skipped", f"sample_error:HTTP {status}", 2)
    assert jobs[rows[1]["id"]] == ("skipped", f"sample_error:HTTP {status}", 2)
    assert jobs[rows[2]["id"]] == ("done", None, 0)
    assert jobs[rows[3]["id"]] == ("done", None, 0)
    assert any(f"HTTP {status}" in m for m in caplog.messages), caplog.messages


def test_sample_error_end_to_end_via_infer_server_422(tmp_path, monkeypatch):
    """Full HTTP path (infer_server -> compute.Remote -> voiceprint_backfill): infer_server returns 422
    (InvalidArgument) for piece 0's samples and 200 for piece 1; paid ASR runs once per piece, infer_server is not
    marked down, piece 0 is skipped after 3 tries keeping ASR text, and piece 1 labels as S1."""
    asr_calls, server_calls = [], []
    unit = np.eye(192, dtype=np.float32)[1]

    def embed_fn(x):
        idx = tone_idx(x)
        server_calls.append(idx)
        if idx in (0, 1):
            raise InvalidArgument("bad tensor shape for sample 0")
        return unit

    model = types.SimpleNamespace(embed=embed_fn, music=lambda x: False)
    monkeypatch.setitem(infer_server.state, "compute", model)
    monkeypatch.setitem(infer_server.state, "token", TOKEN)
    monkeypatch.setattr(compute, "CALLS", type(compute.CALLS)())
    # In-process test shares threads.INFER between pipeline and infer_server; avoid self-starvation.
    monkeypatch.setattr(threads, "INFER", anyio.CapacityLimiter(8))
    sock = bound()
    srv = serve(sock)
    try:
        r = compute.Remote(f"http://127.0.0.1:{sock.getsockname()[1]}", TOKEN, 5.0)

        async def engine(x, partial=None):
            segs = [{**g, "speaker": None} for g in heard(x)]
            asr_calls.append([g["text"] for g in segs])
            return segs

        rig(tmp_path, monkeypatch, engine)
        np.savez(tmp_path / "owner-redimnet2.npz", owner=np.eye(192, dtype=np.float32)[0])
        fast_retries(monkeypatch, tries=3)
        monkeypatch.setitem(core.state, "embed", r.embed)
        monkeypatch.setitem(core.state, "music", r.music)
        t0 = dt.datetime.fromtimestamp(round(time.time()) - 600)
        seed_two_pieces(t0)
        anyio.run(run_until_done)
    finally:
        srv.should_exit = True

    rows = db.sentences(core.iso(t0), core.iso(t0 + dt.timedelta(seconds=3 * PIECE_S)), source=DEVICE)
    assert [row["text"] for row in rows] == ["0", "1", "2", "3"], rows
    assert [row["speaker"] for row in rows[:2]] == ["S?", "S?"] and rows[3]["speaker"] == "S1", rows
    assert asr_calls.count(["0", "1"]) == 1 and asr_calls.count(["2", "3"]) == 1, asr_calls
    assert server_calls.count(0) == 3 and server_calls.count(1) == 3 and server_calls.count(2) == 1 and server_calls.count(3) == 1, server_calls
    assert r.down_seconds() == 0 and compute.CALLS["embed", "error"] == 6


def test_sample_error_in_segment_degrades_without_repeating_asr(tmp_path, monkeypatch):
    """Decoupled 1:1 async voiceprint backfill never calls /segment on the fast primary path or 1:1 backfill,
    so a broken /segment endpoint neither stalls finalization nor repeats paid ASR."""
    asr_calls, seg_calls = [], []

    async def engine(x, partial=None):
        segs = [{**g, "speaker": None} for g in heard(x)]
        asr_calls.append([g["text"] for g in segs])
        for g in segs:
            mid = (g["start_ms"] + g["end_ms"]) // 2
            g["words"] = [
                {"start_ms": g["start_ms"], "end_ms": mid, "text": g["text"]},
                {"start_ms": mid, "end_ms": g["end_ms"], "text": "!"},
            ]
            g["text"] = g["text"] + "!"
        return segs

    rig(tmp_path, monkeypatch, engine)
    fast_retries(monkeypatch, tries=3)
    monkeypatch.setitem(core.state, "embed", lambda y: VOICE)

    def bad_turns(x, a, b):
        idx = tone_idx(x[int(a * SR):int(b * SR)])
        seg_calls.append(idx)
        raise http_error(413, "/segment")

    monkeypatch.setitem(core.state, "turns", bad_turns)
    t0 = dt.datetime.fromtimestamp(round(time.time()) - 600)
    seed_two_pieces(t0)
    anyio.run(run_until_done)

    rows = db.sentences(core.iso(t0), core.iso(t0 + dt.timedelta(seconds=3 * PIECE_S)), source=DEVICE)
    assert [r["text"] for r in rows] == ["0!", "1!", "2!", "3!"], rows
    assert all(r["speaker"] == "S1" for r in rows), rows
    assert asr_calls.count(["0", "1"]) == 1 and asr_calls.count(["2", "3"]) == 1, asr_calls
    assert seg_calls == [], seg_calls


def test_local_onnx_invalid_argument_degrades(tmp_path, monkeypatch):
    """Local onnxruntime InvalidArgument (in-process equivalent of 422) is treated as a sample error."""
    asr_calls, embed_calls = [], []

    async def engine(x, partial=None):
        segs = [{**g, "speaker": None} for g in heard(x)]
        asr_calls.append([g["text"] for g in segs])
        return segs

    rig(tmp_path, monkeypatch, engine)
    fast_retries(monkeypatch, tries=2)

    def bad_onnx(y):
        idx = tone_idx(y)
        embed_calls.append(idx)
        if idx in (0, 1):
            raise InvalidArgument("Got invalid dimensions for input")
        return VOICE

    monkeypatch.setitem(core.state, "embed", bad_onnx)
    t0 = dt.datetime.fromtimestamp(round(time.time()) - 600)
    seed_two_pieces(t0)
    anyio.run(run_until_done)

    rows = db.sentences(core.iso(t0), core.iso(t0 + dt.timedelta(seconds=3 * PIECE_S)), source=DEVICE)
    assert [r["text"] for r in rows] == ["0", "1", "2", "3"], rows
    assert [r["speaker"] for r in rows[:2]] == ["S?", "S?"] and rows[3]["speaker"] == "S1", rows
    assert asr_calls.count(["0", "1"]) == 1 and embed_calls.count(0) == 2 and embed_calls.count(1) == 2


def test_sample_error_before_asr_segs_keeps_retrying(tmp_path, monkeypatch):
    """A 400 before any ASR segments exist is not capped: with no text to keep, the piece retries past
    FINAL_SAMPLE_ERROR_TRIES (as before this change) and is finalized in full once ASR answers."""
    asr_calls = []

    async def engine_segs(x, speech, device=None):
        segs = [{**g, "engine": "qwen"} for g in heard(x)]
        k = segs[0]["text"] if segs else ""
        asr_calls.append(k)
        if k == "0" and asr_calls.count("0") <= 4:
            raise http_error(400, "/asr")
        return segs

    rig(tmp_path, monkeypatch, heard)
    fast_retries(monkeypatch, tries=3)
    monkeypatch.setitem(core.state, "embed", lambda y: VOICE)
    from alldayrec import asr
    monkeypatch.setattr(asr, "engine_segs", engine_segs)
    t0 = dt.datetime.fromtimestamp(round(time.time()) - 600)
    seed_two_pieces(t0)
    anyio.run(run_until_done)

    rows = db.sentences(core.iso(t0), core.iso(t0 + dt.timedelta(seconds=3 * PIECE_S)), source=DEVICE)
    assert [r["text"] for r in rows] == ["0", "1", "2", "3"] and rows[1]["speaker"] == "S1", rows
    assert asr_calls.count("0") == 5 and asr_calls.count("2") == 1, asr_calls


def test_transient_sample_error_recovers_before_limit(tmp_path, monkeypatch):
    """A sample error (e.g. spurious proxy 400) that clears on try 2 recovers cleanly with full speaker labels and
    still calls paid ASR only once."""
    asr_calls, embed_tries = [], 0

    async def engine(x, partial=None):
        segs = heard(x)
        asr_calls.append([g["text"] for g in segs])
        return segs

    rig(tmp_path, monkeypatch, engine)
    fast_retries(monkeypatch, tries=3)

    def flaky_400(y):
        nonlocal embed_tries
        idx = tone_idx(y)
        if idx == 0:
            embed_tries += 1
            if embed_tries == 1:
                raise http_error(400, "/embed")
        return VOICE

    monkeypatch.setitem(core.state, "embed", flaky_400)
    t0 = dt.datetime.fromtimestamp(round(time.time()) - 600)
    seed_two_pieces(t0)
    anyio.run(run_until_done)

    rows = db.sentences(core.iso(t0), core.iso(t0 + dt.timedelta(seconds=3 * PIECE_S)), source=DEVICE)
    assert [r["text"] for r in rows] == ["0", "1", "2", "3"], rows
    assert rows[1]["speaker"] == "S1" and rows[3]["speaker"] == "S1", f"piece 0 recovered without degrading: {rows}"
    assert asr_calls.count(["0", "1"]) == 1 and embed_tries == 2


def test_transient_network_and_5xx_keep_retrying_past_sample_limit(tmp_path, monkeypatch):
    """Transient ASR failures and HTTP 503 errors are NOT sample errors: even after 5 consecutive failures (> cap of 2),
    the pipeline keeps retrying without degrading or skipping and recovers full speaker labels once healthy."""
    asr_tries, embed_tries = 0, 0

    async def engine(x, partial=None):
        nonlocal asr_tries
        segs = heard(x)
        if any(g["text"] == "0" for g in segs):
            asr_tries += 1
            if asr_tries <= 3:
                raise RuntimeError("transient network blip")
        return segs

    rig(tmp_path, monkeypatch, engine)
    fast_retries(monkeypatch, tries=2)  # strict cap of 2 for sample errors; transient errors must exceed this safely

    def flaky_503(y):
        nonlocal embed_tries
        idx = tone_idx(y)
        if idx == 0:
            embed_tries += 1
            if embed_tries <= 2:
                raise http_error(503, "/embed")
        return VOICE

    monkeypatch.setitem(core.state, "embed", flaky_503)
    t0 = dt.datetime.fromtimestamp(round(time.time()) - 600)
    seed_two_pieces(t0)
    anyio.run(run_until_done)

    rows = db.sentences(core.iso(t0), core.iso(t0 + dt.timedelta(seconds=3 * PIECE_S)), source=DEVICE)
    assert [r["text"] for r in rows] == ["0", "1", "2", "3"], rows
    assert rows[1]["speaker"] == "S1" and rows[3]["speaker"] == "S1", rows
    assert asr_tries == 4, "3 transient ASR failures + 1 success (never skipped, never re-called during embed 503s)"
    assert embed_tries == 3, "2 transient 503 embed failures + 1 success (never degraded)"


def test_sample_error_reason_classification():
    for code in (400, 413, 422):
        assert compute.sample_error_reason(http_error(code)) == f"HTTP {code}"
    for code in (401, 403, 404, 429, 500, 502, 503, 504):
        assert compute.sample_error_reason(http_error(code)) is None
    assert compute.sample_error_reason(InvalidArgument("bad shape")) == "InvalidArgument"
    assert compute.sample_error_reason(httpx2.ConnectError("refused")) is None
    assert compute.sample_error_reason(RuntimeError("engine down")) is None
