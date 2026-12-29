"""导出音频 (GET /api/conversation/{id}/audio): a conversation's audio as the player plays it, its gaps silence, across
hour files, only its own tenant's and device's, refused over 3 hours, cut and encoded window by window."""
import contextlib
import datetime as dt
import io
import subprocess
import tempfile
import wave

import anyio
import numpy as np
import pytest
from starlette.testclient import TestClient

from alldayrec import audio
from alldayrec import core
from alldayrec import db
from alldayrec import routes_audio
from alldayrec import server
from alldayrec import tenant
from test_backlog import SR, tone, wav

DEV, OTHER = "LR-T1", "LR-T2"  # made-up recorders: played PLAY_GAIN_DB louder, as the player plays them
DAY = dt.date.today().isoformat()
START, END = f"{DAY}T10:58:00.000", f"{DAY}T11:03:00.000"  # 5 min across the 11:00 hour file
LEN = 300 * SR
ms = lambda hms: int(dt.datetime.fromisoformat(f"{DAY}T{hms}").timestamp() * 1000)
A = {"Authorization": "Bearer ta"}


@pytest.fixture
def two(tmp_path, monkeypatch):
    """Tenant a: DEV's tone 10:58-10:59 and 11:00-11:02 (nothing 10:59-11:00 and 11:02-11:03), OTHER's at 10:59; its
    conversation c1 of DEV, c0 the same time without a device (before per-device pipelines), long over 3 hours.
    Tenant b: nothing."""
    ts = []
    for id in ("a", "b"):
        t = tenant.Tenant(id, "t" + id, tmp_path / id, tmp_path / id)
        t.data.mkdir(parents=True)
        tenant.call(t, db.init)
        ts.append(t)

    def seed():
        for at, d, x in (("10:58:00", DEV, tone(1, 60)), ("11:00:00", DEV, tone(2, 60)), ("11:01:00", DEV, tone(3, 60)),
                         ("10:59:00", OTHER, tone(9, 60))):
            assert audio.save(d, ms(at), wav(x), "audio/wav")
        with db.tx() as c:
            for cid, dev, start, end in (("c1", DEV, START, END), ("c0", None, START, END),
                                         ("long", DEV, f"{DAY}T00:00:00.000", f"{DAY}T03:00:01.000")):
                db.insert_conversation(c, dict(id=cid, start=start, end=end, participants=["我"], speech_s=60, sentences=1, device=dev))
            db.insert_sentences(c, [dict(id="s1", start=f"{DAY}T10:58:05.000", end=f"{DAY}T10:58:09.000", speaker="S1", text="嗯", source=DEV)])
    tenant.call(ts[0], seed)
    monkeypatch.setattr(core, "TENANTS", ts)
    return ts


def pcm(wav_bytes: bytes) -> np.ndarray:
    w = wave.open(io.BytesIO(wav_bytes))
    assert (w.getnchannels(), w.getsampwidth(), w.getframerate()) == (1, 2, SR)
    return np.frombuffer(w.readframes(w.getnframes()), np.int16)


def test_wav(two):
    """The WAV is the conversation to the sample: its first window what /api/audio gives the player (gain included),
    silence where DEV has nothing (OTHER's audio at 10:59 left out), the tone again after the hour."""
    c = TestClient(server.app)
    r = c.get("/api/conversation/c1/audio", params={"fmt": "wav"}, headers=A)
    assert r.status_code == 200 and r.headers["content-type"] == "audio/wav"
    assert r.headers["content-disposition"] == f'attachment; filename="AllDayRec-{DAY}-1058.wav"'
    assert int(r.headers["content-length"]) == len(r.content) == 44 + 2 * LEN
    x = pcm(r.content)
    assert len(x) == LEN
    played = c.get("/api/audio", params={"start": f"{DAY}T10:58:00.200", "end": f"{DAY}T10:59:49.800", "device": DEV}, headers=A)
    assert np.array_equal(x[:110 * SR], pcm(played.content)), "as the player hears it"
    s = lambda a, b: x[int(a * SR):int(b * SR)]
    level = lambda a, b: np.median(np.abs(s(a, b)))  # a square wave: its zero crossings are 0
    assert level(0, 59.9) > 1050 * 10 ** (12 / 20) * 0.9, "DEV's tone, louder by the recorder gain"
    assert not s(60.1, 119.9).any(), "DEV has nothing 10:59-11:00: silence, not OTHER's audio"
    assert level(120.1, 179.9) > 1100 and level(180.1, 239.9) > 1150, "after the hour file changes"
    assert not s(240.1, 300).any(), "silence to the end"
    old = c.get("/api/conversation/c0/audio", params={"fmt": "wav"}, headers=A)
    assert old.content == r.content, "no device: its first row's, as the page's player"


def test_m4a(two, tmp_path):
    """The default: AAC mono in an M4A whose index is at the front with the conversation's length: read as it downloads
    (a pipe, no seeking back), as a player reads it, it says 300 s; silent in DEV's gap."""
    r = TestClient(server.app).get("/api/conversation/c1/audio", headers=A)
    assert r.status_code == 200 and r.headers["content-type"] == "audio/mp4"
    assert r.headers["content-disposition"] == f'attachment; filename="AllDayRec-{DAY}-1058.m4a"'
    assert int(r.headers["content-length"]) == len(r.content)
    assert r.content[4:12] == b"ftypM4A " and r.content.index(b"moov") < r.content.index(b"mdat"), "M4A, index first"
    probe = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "stream=codec_name,channels,sample_rate:format=duration",
                            "-of", "default=nw=1", "-i", "pipe:0"], input=r.content, capture_output=True, check=True).stdout.decode().split()
    assert probe[:3] == ["codec_name=aac", "sample_rate=16000", "channels=1"], probe
    assert abs(float(probe[3].split("=")[1]) - 300) < 0.01, probe
    f = tmp_path / "x.m4a"
    f.write_bytes(r.content)
    x = np.frombuffer(subprocess.run(["ffmpeg", "-v", "error", "-i", str(f), "-f", "s16le", "pipe:1"], capture_output=True,
                                     check=True).stdout, np.int16)
    # the encoder's 1024 samples of priming dropped (edit list): on time with the transcript. Older ffmpeg (Debian's)
    # decodes up to half a frame of the last one's padding too
    assert abs(len(x) - LEN) < 1024, len(x) - LEN
    rms = lambda a, b: np.sqrt(np.mean(x[int(a * SR):int(b * SR)].astype(np.float64) ** 2))
    assert rms(1, 59) > 2000 and rms(61, 119) < 50 and rms(121, 179) > 2000


def test_refused(two):
    """Another tenant's conversation, a length over 3 hours, an unknown format, no token."""
    c = TestClient(server.app)
    assert c.get("/api/conversation/c1/audio", headers={"Authorization": "Bearer tb"}).status_code == 404, "b has no c1"
    r = c.get("/api/conversation/long/audio", headers=A)
    assert r.status_code == 413 and "3 hours" in r.json()["detail"]
    assert c.get("/api/conversation/c1/audio", params={"fmt": "opus"}, headers=A).status_code == 400
    assert c.get("/api/conversation/c1/audio").status_code == 401


def test_windows(two, monkeypatch):
    """Cut WINDOW_MS at a time: what is held is about a window, whatever the length."""
    cuts = []
    real = routes_audio.window
    monkeypatch.setattr(routes_audio, "window", lambda at, n, d: cuts.append((at, n, d)) or real(at, n, d))
    TestClient(server.app).get("/api/conversation/c1/audio", params={"fmt": "wav"}, headers=A)
    assert [(at - ms("10:58:00"), n, d) for at, n, d in cuts] == [(0, 110_000, DEV), (110_000, 110_000, DEV), (220_000, 80_000, DEV)]


def test_m4a_leaves_nothing(tmp_path, monkeypatch):
    """The temporary file and ffmpeg go however an M4A ends: sent, the client gone mid-send, the request cancelled
    (Starlette, on a disconnect while it encodes), a window failing, ffmpeg failing."""
    monkeypatch.setattr(tempfile, "tempdir", str(tmp_path))  # where its temporary directory goes
    procs = []
    real = anyio.open_process

    async def spy(*a, **kw):
        procs.append(await real(*a, **kw))
        return procs[-1]
    monkeypatch.setattr(anyio, "open_process", spy)

    async def windows(n=3, fail=False, slow=False):
        for k in range(n):
            if slow and k:
                await anyio.sleep(60)
            if fail and k:
                raise RuntimeError("cut failed")
            yield tone(k, 110).tobytes()

    async def send_ok(m):
        pass

    async def gone(m):
        if m["type"] == "http.response.body":
            raise OSError("client gone")

    async def run(pcm, send, error, limit=None):
        with pytest.raises(error) if error else contextlib.nullcontext():
            with anyio.move_on_after(limit):  # the slow case: cancelled while it encodes, as a disconnect is
                await routes_audio.Encoded(pcm, {}).stream_response(send)
    cases = [(windows(), send_ok, None), (windows(), gone, OSError), (windows(slow=True), send_ok, None, 2),
             (windows(fail=True), send_ok, RuntimeError)]
    for case in cases:
        anyio.run(run, *case)
    monkeypatch.setattr(routes_audio, "M4A", tuple(x if x != "aac" else "no-such-codec" for x in routes_audio.M4A))
    anyio.run(run, windows(), send_ok, (RuntimeError, anyio.BrokenResourceError))
    assert len(procs) == 5 and all(p.returncode is not None for p in procs), "no ffmpeg left"
    assert not list(tmp_path.iterdir()), "no temporary file left"


@pytest.mark.parametrize("fmt", ["wav", "m4a"])
def test_expired_audio_cannot_export_as_silence(two, fmt):
    # This test needs one owner. The fixture's second, identical legacy interval
    # is only for the separate legacy playback check, not a second transcript.
    def expire():
        with db.tx() as c:
            c.execute("DELETE FROM conversations WHERE id='c0'")
            # A different device still has audio in the same time window.
            c.execute("DELETE FROM pieces WHERE device=?", (DEV,))
    tenant.call(two[0], expire)
    client = TestClient(server.app)
    r = client.get("/api/conversation/c1/audio", params={"fmt": fmt}, headers=A)
    assert r.status_code == 410
    assert "Content-Disposition" not in r.headers
    detail = client.get("/api/conversation/c1", headers=A)
    assert detail.status_code == 200 and len(detail.json()["rows"]) == 1
    assert detail.json()["audio_available"] is False


def test_unknown_source_never_exports_unrelated_recorder(two):
    def orphan():
        with db.tx() as c:
            c.execute("DELETE FROM conversations WHERE id='c1'")
            c.execute("UPDATE sentences SET source=NULL")
            c.execute("DELETE FROM pieces WHERE device=?", (DEV,))
    tenant.call(two[0], orphan)
    client = TestClient(server.app)
    assert client.get("/api/conversation/c0", headers=A).json()["audio_available"] is False
    assert client.get("/api/conversation/c0/audio?fmt=wav", headers=A).status_code == 410


@pytest.mark.parametrize("has_own_row", [False, True])
def test_legacy_export_uses_only_the_first_owned_source(two, has_own_row):
    # The first sentence now belongs to a later device-specific conversation.
    # It cannot supply either the microphone or the availability of the older one.
    def seed():
        with db.tx() as c:
            c.execute("UPDATE conversations SET start=? WHERE id='c1'", (f"{DAY}T10:58:01.000",))
            if has_own_row:
                db.insert_sentences(c, [dict(id="s2", start=f"{DAY}T10:59:35.000", end=f"{DAY}T10:59:39.000",
                                             speaker="S2", text="other", source=OTHER)])

    tenant.call(two[0], seed)
    client = TestClient(server.app)
    detail = client.get("/api/conversation/c0", headers=A).json()
    assert [r["source"] for r in detail["rows"]] == ([OTHER] if has_own_row else [])
    assert detail["audio_available"] is has_own_row
    result = client.get("/api/conversation/c0/audio?fmt=wav", headers=A)
    if not has_own_row:
        assert result.status_code == 410
        return
    assert result.status_code == 200
    samples = pcm(result.content)
    assert not samples[:50 * SR].any()
    assert samples[70 * SR:100 * SR].any()
