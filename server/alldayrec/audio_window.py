"""Bounded, asynchronous access to a recording for both playback and voice sampling."""
import datetime as dt
import logging

import anyio.to_thread

from alldayrec import audio, store, threads

log = logging.getLogger("live")


class Unavailable(Exception):
    """The caller may skip this window or ask for it again."""


class NoRecording(Unavailable):
    """No recorded audio covers the requested interval."""


async def cut(start: str, end: str, fmt: str, device: str | None = None, placed: dict | None = None):
    """Read at most two minutes off the event loop, returning bytes or PCM samples."""
    a, b = dt.datetime.fromisoformat(start), dt.datetime.fromisoformat(end)
    try:
        out = await anyio.to_thread.run_sync(audio.cut, a, b, fmt, device, placed, limiter=threads.MEDIA) if 0 < (b - a).total_seconds() <= 120 else None
    except audio.DecoderTerminated as exc:
        raise Unavailable("Audio decoding was stopped; try again") from exc
    except store.Unreachable as exc:
        log.warning("audio %s..%s: %s", start, end, exc)
        raise Unavailable("Object storage unreachable, try again later") from exc
    if out is None:
        raise NoRecording("no recording covers this time")
    return out
