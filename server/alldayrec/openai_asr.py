"""Synchronous multipart transcription services. Only capability and health are process-wide."""
import json
import math
import os
import random
import re
import time
from contextlib import asynccontextmanager
from dataclasses import dataclass
from email.utils import parsedate_to_datetime
from urllib.parse import urlsplit

import anyio
import httpx2
import numpy as np

from alldayrec import alignment, asr, audio, db, local_asr, net, tenant
from alldayrec.asr import ASRError
from alldayrec.segmenter import SR


@dataclass(frozen=True, repr=False)
class Config:
    endpoint: str
    model: str
    key: str
    timestamps: str
    language: str
    extra: dict
    hotwords: str
    concurrency: int
    timeout: float
    max_bytes: int

    @classmethod
    def read(cls):
        def get(name, default=""):
            return os.getenv("OPENAI_ASR_" + name, "").strip() or default

        def require(valid, name):
            if not valid:
                raise ASRError("config", user_hint=f"Check OPENAI_ASR_{name}")

        base, url = get("BASE_URL").rstrip("/"), get("ENDPOINT")
        require(bool(base) != bool(url), "BASE_URL or OPENAI_ASR_ENDPOINT (choose one)")
        url = url or base + "/audio/transcriptions"
        try:
            parsed = urlsplit(url)
            require(parsed.scheme in ("http", "https") and parsed.hostname and parsed.port != 0
                    and parsed.username is None and not parsed.fragment and not parsed.query
                    and not re.search(r"[\s\\]", url), "BASE_URL / OPENAI_ASR_ENDPOINT")
            httpx2.URL(url)
        except (ValueError, httpx2.InvalidURL):
            raise ASRError("config", user_hint="Check the ASR URL") from None
        require(get("MODEL"), "MODEL")
        require(all(32 < ord(c) < 127 for c in get("API_KEY")), "API_KEY")
        mode, words = get("TIMESTAMPS", "auto"), get("HOTWORDS", "off")
        require(mode in ("auto", "none", "segment", "word"), "TIMESTAMPS")
        require(words in ("off", "terms", "all"), "HOTWORDS")
        try:
            extra = json.loads(get("EXTRA_FIELDS", "{}"))
        except ValueError:
            extra = None
        require(isinstance(extra, dict) and all(
            re.fullmatch(r"[\w.-]+", k) and k.lower() not in
            ("file", "model", "response_format", "timestamp_granularities", "language", "prompt", "hotwords", "stream")
            and isinstance(v, (str, int, float, bool)) and (not isinstance(v, float) or math.isfinite(v))
            for k, v in extra.items()), "EXTRA_FIELDS")

        def number(name, default, cast=int):
            try:
                val = cast(get(name, default))
                require(math.isfinite(val) and val > 0, name)
                return val
            except (ValueError, OverflowError):
                raise ASRError("config", user_hint=f"Check OPENAI_ASR_{name}") from None

        return cls(url, get("MODEL"), get("API_KEY"), mode, get("LANGUAGE"), extra, words,
                   number("CONCURRENCY", 1), number("TIMEOUT_S", 120, float), number("MAX_BYTES", 25000000))


def blocks(x, speech, anchors=(), start=0):
    """Pairs of sample offsets. Pad only into silence, and never across a recording boundary."""
    stops = [start, *(i for i in anchors if start < i < len(x)), len(x)]
    # speech_in also reports islands outside this window. Only an unsegmented
    # request (a spoken question, for example) should default to the whole clip.
    islands = [(round(a * SR), round(b * SR)) for a, b in speech] or [(0, len(x))]
    for lo, hi in zip(stops, stops[1:]):
        groups = []
        for a, b in islands:
            a, b = max(lo, a), min(hi, b)
            if b <= a:
                continue
            for i, j in local_asr.pieces(x[a:b], 15, 8):
                left, right = a + i, a + j
                if groups and left - groups[-1][1] < 1.2 * SR and right - groups[-1][0] <= 15 * SR:
                    groups[-1] = (groups[-1][0], right)
                else:
                    groups.append((left, right))
        for i, (a, b) in enumerate(groups):
            pad = min(round(.3 * SR), (15 * SR - (b - a)) // 2)
            lower = (groups[i-1][1] + a) // 2 if i else lo
            upper = (b + groups[i+1][0]) // 2 if i+1 < len(groups) else hi
            yield max(lower, a - pad), min(upper, b + pad)


def _error(kind, status=None, retry=None):
    hints = {
        "auth": "Check the transcription key and access permissions.",
        "path": "Check the transcription path and model name.",
        "size": "Increase the upload limit on the transcription service and proxy.",
        "format": "Check the model and optional form fields.",
        "html": "The service returned a web page. Check the proxy path and login settings.",
        "json": "Expected a JSON transcription. Check the service address and response format.",
        "network": "Check that the service is running and reachable.",
        "busy": "The service is busy. Will retry automatically.",
        "redirect": "Use the final transcription address directly.",
        "timing": "No usable timestamps. Choose auto or none.",
    }
    return ASRError(kind, status, kind in ("busy", "network"), hints[kind], retry)


def _retry(value):
    if value:
        try:
            seconds = float(value) if value.isdecimal() else parsedate_to_datetime(value).timestamp() - time.time()
            if math.isfinite(seconds):
                return max(0, seconds)
        except (ValueError, TypeError, OverflowError, OSError):
            pass


def response(r):
    code = r.status_code
    if not 200 <= code < 300:
        kind = {401: "auth", 403: "auth", 404: "path", 413: "size"}.get(code, "format")
        if code >= 500 or code in (408, 429):
            kind = "busy"
        elif 300 <= code < 400:
            kind = "redirect"
        raise _error(kind, code, _retry(r.headers.get("Retry-After")))
    if r.content.lstrip().startswith(b"<"):
        raise _error("html", code)
    try:
        data = r.json()
    except ValueError:
        raise _error("json", code) from None
    if not isinstance(data, dict):
        raise _error("json", code)
    return data


def _timed(items, offset, duration, key):
    if not isinstance(items, list):
        raise _error("json")
    for item in items:
        if not isinstance(item, dict) or not isinstance(item.get(key), str):
            raise _error("json")
        a, b = item.get("start"), item.get("end")
        if not all(type(v) in (float, int) and 0 <= v < 1e8 for v in (a, b)) or not a < b or a >= duration:
            raise _error("timing")
        if item[key].strip():
            yield dict(text=item[key], start_ms=offset + round(a * 1000),
                       end_ms=offset + min(round(b * 1000), duration * 1000))


def parse(data, start, end, mode):
    """No inferred word positions. Missing timestamps in auto bind the text to this block only."""
    offset, duration = start * 1000 / SR, (end - start) / SR
    text = data.get("text")
    if text is not None and not isinstance(text, str):
        raise _error("json")
    segments = list(_timed(data.get("segments") or [], offset, duration, "text")) if mode != "none" else []
    raw_words = data.get("words") or []
    if mode != "none" and not raw_words:
        raw_words = [w for g in data.get("segments") or [] if isinstance(g.get("words"), list) for w in g["words"]]
    try:
        words = list(_timed(raw_words, offset, duration, "word")) if mode != "none" else []
    except ASRError:
        if not segments and not text:
            raise
        words = []  # malformed optional words must not discard a usable transcript
    if words and not segments:
        segments = [dict(start_ms=words[0]["start_ms"], end_ms=words[-1]["end_ms"],
                         text=text or "".join(w["text"] for w in words))]
    for g in segments:
        g["_timing"] = "segment"
        group = [w for w in words if g["start_ms"] <= w["start_ms"] < g["end_ms"]]
        if group:
            g["words"] = alignment.provider_words(group, g["text"], "start_ms", "end_ms")
    if segments:
        return segments
    if text is None:
        raise _error("json")
    if not text.strip():
        return []
    if mode not in ("auto", "none"):
        raise _error("timing")
    return [dict(text=text, start_ms=offset, end_ms=end * 1000 / SR, _timing="vad")]


class Adapter:
    def __init__(self, config):
        self.config = config
        self.timing = "vad" if config.timestamps == "none" else None
        self.failures = self.hard = self.until = 0
        self.issue = None
        self.slots = anyio.Condition()
        self.active = self.finals = 0

    @asynccontextmanager
    async def slot(self, draft):
        async with self.slots:
            if not draft:
                self.finals += 1
            try:
                while self.active >= self.config.concurrency or (draft and self.finals):
                    await self.slots.wait()
                self.active += 1
            finally:
                if not draft:
                    self.finals -= 1
                    self.slots.notify_all()
        try:
            yield
        finally:
            with anyio.CancelScope(shield=True):
                async with self.slots:
                    self.active -= 1
                    self.slots.notify_all()

    def status(self):
        return dict(timing=self.timing, error=self.issue, paused=self.hard >= 3,
                    retry_s=max(0, math.ceil(self.until - time.monotonic())))

    def failed(self, error):
        self.issue = error.kind
        self.hard = 0 if error.retryable else self.hard + 1
        self.failures += 1
        step = (10, 20, 40, 60, 120, 240, 300)[min(6, self.failures - 1)]
        delay = max(error.retry_after_s or 0, min(300, step * random.uniform(.9, 1.1)))
        self.until = max(self.until, time.monotonic() + delay)
        error.retry_after_s = delay

    def healthy(self):
        self.issue = None
        self.until = self.failures = self.hard = 0

    async def request(self, method, url, **kwargs):
        c = self.config
        headers = {"Authorization": "Bearer " + c.key} if c.key else {}
        try:
            with anyio.fail_after(c.timeout):
                async with httpx2.AsyncClient(timeout=c.timeout, follow_redirects=False, trust_env=False,
                                              transport=net.TRANSPORT) as client:
                    return response(await client.request(method, url, headers=headers, **kwargs))
        except (httpx2.HTTPError, TimeoutError, OSError):
            raise _error("network") from None

    async def recognize(self, x, a, b, test, *, voice=False):
        c = self.config
        body = audio.wav(x[a:b])
        if len(body) > c.max_bytes:
            raise _error("size", 413)
        fields = {"model": c.model}
        if not test:
            fields.update(c.extra)
        elif isinstance(c.extra.get("without_timestamps"), bool):
            # Test the timestamp option, never free-form prompts or vocabulary.
            fields["without_timestamps"] = c.extra["without_timestamps"]
        if c.language:
            fields["language"] = c.language
        if not test and c.hotwords != "off" and asr.HOTWORDS and tenant.current.get(None):
            terms = db.terms() if c.hotwords == "terms" else db.hotwords()
            if terms:
                fields["prompt"] = ", ".join(terms[:100])
        mode = "none" if self.timing == "vad" and not test else c.timestamps
        while True:
            data = dict(fields, response_format="json" if mode == "none" else "verbose_json")
            if mode in ("word", "segment"):
                data["timestamp_granularities[]"] = mode
            if not test:
                if voice:
                    await tenant.require_processing()
                else:
                    await tenant.wait_processing()
                asr._submitted(asr.OPENAI)
                asr._sent_pcm(2 * (b - a))
            try:
                result = await self.request("POST", c.endpoint, data=data, files={"file": ("audio.wav", body, "audio/wav")})
                break
            except ASRError as e:
                if e.status_code != 400 or mode != "auto":
                    raise
                mode = "none"
        rows = parse(result, a, b, mode)
        if mode == "none" or (rows and rows[0]["_timing"] == "vad"):
            self.timing = "vad"
        elif rows:
            self.timing = "word" if all(g.get("words") for g in rows) else "segment"
        return rows

    async def transcribe(self, x, *, speech=(), anchors=(), kind="final", cache=None, draft_range=None):
        # Owned by the pipeline job, never by the adapter. Completed pieces survive a later failure.
        cache = {} if cache is None else cache
        start, limit = draft_range or (0, len(x))
        rows = []
        complete = [(a, b) for a, b in blocks(x, speech, anchors, start) if b <= limit]
        if draft_range is not None:
            # A pause can close a different window during a retry. Only the
            # blocks actually included in this pass may advance its cursor.
            for old in cache.keys() - set(complete):
                del cache[old]
        for a, b in complete:
            if (a, b) not in cache:
                async with self.slot(kind == "draft"):
                    wait = self.until - time.monotonic()
                    if self.hard >= 3 or wait > 0:
                        raise _error(self.issue, retry=60 if self.hard >= 3 else wait)
                    try:
                        cache[a, b] = await self.recognize(x, a, b, False, voice=kind == "voice")
                    except ASRError as error:
                        self.failed(error)
                        raise
                    self.healthy()
            rows.extend(cache[a, b])
        return rows

    async def probe(self):
        """A tone, no tenant data, hotwords or fallback. Never use a request-supplied URL."""
        tone = (800 * np.sin(2 * np.pi * 440 * np.arange(SR * 3 // 2) / SR)).astype(np.int16)
        async with self.slot(True):
            try:
                await self.recognize(tone, 0, len(tone), True)
                self.healthy()
                return dict(ok=True, timing=self.timing)
            except ASRError as error:
                result = dict(ok=False, error=error.kind, hint=error.user_hint, status=error.status_code)
                url = self.config.endpoint
                if error.kind == "network" and urlsplit(url).hostname in tenant.LOOPBACK_HOSTS:
                    result.update(error="docker", hint="In Docker, localhost points to the container. Check the host address.")
                if error.status_code == 404:
                    try:
                        models = await self.request("GET", url.rstrip("/").removesuffix("/audio/transcriptions").removesuffix("/inference") + "/models")
                        ids = models.get("data")
                        if isinstance(ids, list):
                            result["models"] = [m["id"] for m in ids if isinstance(m, dict)
                                                and isinstance(m.get("id"), str) and len(m["id"]) <= 128
                                                and re.fullmatch(r"[\w.-]+(?:/[\w.-]+)?", m["id"])
                                                and (not self.config.key or self.config.key not in m["id"])][:20]
                    except ASRError:
                        pass
                return result
