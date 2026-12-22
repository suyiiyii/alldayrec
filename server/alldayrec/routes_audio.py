"""The recordings: a stretch of a device's audio as WAV, a conversation's as a file, and listening in on a device."""
import contextvars
import datetime as dt
import logging
import struct
import subprocess
import tempfile
from pathlib import Path

import anyio
import anyio.to_thread
from fastapi import APIRouter, HTTPException
from fastapi.responses import Response
from fastapi.responses import StreamingResponse

from alldayrec import audio
from alldayrec import gain
from alldayrec import store
from alldayrec import threads
from alldayrec.core import NO_CACHE
from alldayrec.core import conversation_rows
from alldayrec.core import find_conversation

router = APIRouter()
log = logging.getLogger("live")


@router.get("/api/audio")
async def audio_wav(start: str, end: str, device: str | None = None):
    """WAV of [start, end] (+0.2 s each side) cut from the uploaded pieces of `device` (any when not given) covering it;
    X-Gain-Db (with a device): the gain its first sample of audio has over the stored audio (audio.play_db); a later
    since_ms of the device's offset inside the WAV changes it from there on, which this one number does not say."""
    placed = {}
    wav = await cut(start, end, "wav", device, placed)
    return Response(wav, media_type="audio/wav", headers={"X-Gain-Db": f"{audio.play_db(device, placed['first_ms']):g}"} if device else None)


EXPORT_MAX_S = 3 * 3600  # 导出音频: a longer conversation is refused (its m4a about 32 MB, its WAV 345 MB)
WINDOW_MS = 110_000  # one audio.cut() at a time, as the conversation player's windows (web lib/track.ts)
# AAC in an M4A whose index (moov: the duration, the edit list that drops the encoder's 1024 samples of priming) is at
# the front (faststart), where a player reads it before anything else. A fragmented one, sent while it was encoded, had
# duration 0 there: read as it downloads (a pipe), 10 s, the first fragment; ExoPlayer trusts only that (no seeking)
M4A = ("ffmpeg", "-nostdin", "-v", "error", "-f", "s16le", "-ar", str(audio.SR), "-ac", "1", "-i", "pipe:0", "-c:a", "aac",
       "-b:a", "24k", "-movflags", "+faststart", "-f", "ipod")  # then the file it writes
_export_cache: contextvars.ContextVar[dict | None] = contextvars.ContextVar("_export_cache", default=None)


@router.get("/api/conversation/{conv_id}/audio")
async def conversation_audio(conv_id: str, fmt: str = "m4a"):
    """导出音频: a conversation's [start, end] of its device's audio as the conversation player plays it (its gain;
    a conversation without a device: its first row's device, as the page's player), silence where none was kept, as a
    file: m4a (AAC mono 24 kbps, sent once encoded) or wav (16 kHz mono 16 bit, sent as it is cut). Cut WINDOW_MS at a
    time: memory does not grow with its length. AllDayRec-<date>-<HHMM>.<fmt>, as 导出原文's names (web lib/export.ts fileName)."""
    if fmt not in ("m4a", "wav"):
        raise HTTPException(400, "fmt: m4a or wav")
    c = find_conversation(conv_id)
    if not c:
        raise HTTPException(404, "no such conversation")
    a_ms, b_ms = (round(dt.datetime.fromisoformat(c[k]).timestamp() * 1000) for k in ("start", "end"))
    if b_ms - a_ms > EXPORT_MAX_S * 1000:
        raise HTTPException(413, "Conversation too long to export: over 3 hours")
    device = c.get("device") or next((r["source"] for r in conversation_rows(c) if r.get("source")), None)

    async def pcm():
        tok = _export_cache.set({})
        try:
            for t in range(a_ms, b_ms, WINDOW_MS):
                yield await anyio.to_thread.run_sync(window, t, min(WINDOW_MS, b_ms - t), device, limiter=threads.MEDIA)
        finally:
            _export_cache.reset(tok)
    n = (b_ms - a_ms) * audio.SR // 1000
    name = f"AllDayRec-{c['start'][:10]}-{c['start'][11:13]}{c['start'][14:16]}.{fmt}"
    head = {"Content-Disposition": f'attachment; filename="{name}"', **NO_CACHE}
    if fmt == "wav":
        return StreamingResponse(wav_file(n, pcm()), media_type="audio/wav", headers={**head, "Content-Length": str(44 + 2 * n)})
    return Encoded(pcm(), head)


def window(at_ms: int, ms: int, device: str | None) -> bytes:
    """ms of the audio from at_ms as /api/audio plays it (its WAV without the 0.2 s it adds before), s16le; silence
    where there is none."""
    a = dt.datetime.fromtimestamp((at_ms + 200) / 1000)
    n = ms * audio.SR // 1000
    w = audio.cut(a, a + dt.timedelta(milliseconds=ms), "played_s16le", device, cache=_export_cache.get())
    return bytes(2 * n) if w is None else w[:2 * n]


async def wav_file(n: int, pcm):
    """n samples of pcm behind a WAV header that says so."""
    yield b"RIFF" + struct.pack("<I", 36 + 2 * n) + b"WAVEfmt " + struct.pack("<IHHIIHH", 16, 1, 1, audio.SR, 2 * audio.SR, 2, 16) + \
        b"data" + struct.pack("<I", 2 * n)
    async for x in pcm:
        yield x


class Encoded(StreamingResponse):
    """M4A of pcm (s16le windows, an async iterator): encoded into a temporary file first (faststart moves the index to
    the front once the audio is all there), then sent with its length. ffmpeg is fed a window at a time and writes to
    disk, so memory does not grow with the length; the disk holds the AAC (3 h: about 32 MB). The file goes whatever
    happens: sent, the client gone (Starlette cancels this), a window failing, ffmpeg failing."""

    def __init__(self, pcm, headers: dict):
        super().__init__((), media_type="audio/mp4", headers=headers)
        self.pcm = pcm

    async def stream_response(self, send):
        with tempfile.TemporaryDirectory(prefix="alldayrec-export-") as d:
            out = Path(d) / "audio.m4a"
            p = await anyio.open_process([*M4A, str(out)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                # Overlap decoding the next window with ffmpeg encoding the current one (bounded to 1 buffered window).
                send_ch, recv_ch = anyio.create_memory_object_stream[bytes](1)
                prod_err: Exception | None = None
                cons_err: Exception | None = None

                async def produce():
                    nonlocal prod_err
                    try:
                        async with send_ch:
                            async for x in self.pcm:
                                await send_ch.send(x)
                    except Exception as e:
                        prod_err = e

                async with anyio.create_task_group() as tg:
                    tg.start_soon(produce)
                    try:
                        async with recv_ch, p.stdin:
                            async for x in recv_ch:
                                await p.stdin.send(x)
                    except Exception as e:
                        cons_err = e
                        tg.cancel_scope.cancel()
                if cons_err is not None:
                    raise cons_err
                if prod_err is not None:
                    raise prod_err
                if await p.wait():
                    raise RuntimeError(f"m4a encoder exited with {p.returncode}")
            finally:  # ffmpeg stops with it
                with anyio.CancelScope(shield=True):
                    if p.returncode is None:
                        p.kill()
                    await p.aclose()
            await send({"type": "http.response.start", "status": self.status_code,
                        "headers": [*self.raw_headers, (b"content-length", str(out.stat().st_size).encode())]})
            async with await anyio.open_file(out, "rb") as f:
                while x := await f.read(1 << 16):
                    await send({"type": "http.response.body", "body": x, "more_body": True})
            await send({"type": "http.response.body", "body": b"", "more_body": False})


@router.get("/api/listen")
async def listen(device: str, after: int | None = None):
    """Listening in on a device (the live page polls it): its audio after `after` (unix ms, the X-After of the answer
    before; none: its newest piece) as WAV, X-Start the first piece's start (X-Gain-Db: its gain, as /api/audio's); 204 when there is nothing newer. Decoded
    here, as /api/audio is: pieces are Ogg Opus (Safari before 18.4 cannot decode it) or the iPhone's AAC (each with
    its encoder's delay, trimmed only by decode()); WAV plays in every browser."""
    got = await anyio.to_thread.run_sync(audio.newer, device, after, limiter=threads.MEDIA)
    if got is None:
        return Response(status_code=204)
    start, last, x = got
    return Response(audio.wav(x), media_type="audio/wav", headers={"X-Start": str(start), "X-After": str(last),
                                                                   "X-Gain-Db": f"{audio.play_db(device, start):g}", **NO_CACHE})


@router.get("/api/device-gain")
async def device_gain():
    """Each device's gain rows (gain.py: since_ms on, capture_db, offset_db, source, note) and the level they calibrate
    to (target_dbov); read-only, set with server/gain.sh."""
    return {"target_dbov": gain.TARGET_DBOV, "rows": await anyio.to_thread.run_sync(gain.rows, limiter=threads.DB)}


async def cut(start: str, end: str, fmt: str, device: str | None = None, placed: dict | None = None):
    """audio.cut in a thread: bytes, or the samples for fmt pcm; HTTPException when there is none."""
    a, b = dt.datetime.fromisoformat(start), dt.datetime.fromisoformat(end)
    try:
        out = await anyio.to_thread.run_sync(audio.cut, a, b, fmt, device, placed, limiter=threads.MEDIA) if 0 < (b - a).total_seconds() <= 120 else None
    except audio.DecoderTerminated:  # a service stop: the page asks again; the speaker loops skip it as they skip a 404
        raise HTTPException(503, "Audio decoding was stopped; try again")
    except store.Unreachable as e:  # STORAGE=s3, the object store down: sealed audio cannot be read now
        log.warning("audio %s..%s: %s", start, end, e)  # the key and the store's answer: in the log, not to the client
        raise HTTPException(503, "Object storage unreachable, try again later")
    if out is None:
        raise HTTPException(404, "no recording covers this time")
    return out
