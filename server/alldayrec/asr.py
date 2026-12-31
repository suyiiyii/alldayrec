"""The ASR providers (PROVIDERS) and the one way the pipelines call them (engine_segs): the audio squeezed and lifted,
sentences with times and speakers back, ENGINE_FALLBACK on a failure, every try in the calls table."""
import base64
import contextvars
import hashlib
import json
import logging
import math
import os
import re
import secrets
import subprocess
import time
import urllib.error

import anyio
import numpy as np

from alldayrec import alignment, assemblyai_asr
from alldayrec import db
from alldayrec import gain
from alldayrec import local_asr
from alldayrec import net
from alldayrec import qwen_asr
from alldayrec import squeeze
from alldayrec import stepfun_asr
from alldayrec import tenant
from alldayrec import threads
from alldayrec.segmenter import SR

log = logging.getLogger("live")


ENGINE = os.environ.get("ENGINE") or "qwen"  # final layer's ASR provider (PROVIDERS): volc | qwen | stepfun | stepfun-sse | stepfun-file | local | assemblyai
DRAFT_ENGINE = os.environ.get("DRAFT_ENGINE") or ENGINE  # draft layer's (stepfun-sse: fast, no speakers, drafts are replaced anyway;
                                                         # qwen-stream: one streaming session while a page watches, stream_loop)
ENGINE_FALLBACK = os.environ.get("ENGINE_FALLBACK", "")  # a window the provider fails on (402, 451, 5xx, timeout) goes here; empty: none
SQUEEZE_KEEP_S = float(os.environ.get("SQUEEZE_KEEP_S", "3"))  # VAD silences longer than this go to the engine cut to this; 0: whole
HOTWORDS = os.environ.get("HOTWORDS", "1") != "0"  # 0: no engine gets the hotwords (the prompts still do)


async def _http(url, data=None, headers=None, method=None) -> bytes:
    """urllib.request's way: POST when there is data, else GET; raises urllib's errors (net)."""
    r = await net.request(method or ("GET" if data is None else "POST"), url, 60, content=data,
                          headers={"User-Agent": "curl/8", **(headers or {})})
    return r.content


FILE_MODELS = tuple(os.environ.get("FILE_MODELS", "stepaudio-2.5-asr-8006,doubao-seedasr-2.0").split(","))  # file-mode engines, in order of preference


def hotwords(limit: int, fits=lambda w: True) -> list[str]:
    """The tenant's hotwords (db.hotwords) as an engine takes them: those it accepts (fits), the most recently used
    first, at most `limit`; none outside a tenant (replay_case's runs) or with HOTWORDS=0."""
    return [w for w in db.hotwords() if fits(w)][:limit] if HOTWORDS and tenant.current.get(None) else []


REFUSED_S = 3600  # an engine that refused the hotwords gets none for this long
refused_at: dict[tuple[str, str], float] = {}  # (engine, endpoint) -> when it last refused them (monotonic), this process
REJECTED: dict[str, int] = {}  # engine -> requests it refused with hotwords and took without: lr_hotwords_rejected_total
BAD_PARAMS = re.compile(r"param|invalid|45000001", re.I)  # a failed task's codes for a bad request (Bailian, Volcengine)


def refused(e: Exception) -> bool:
    """An answer that may be to the hotwords: a 4xx (urllib's, or stepfun_asr's "HTTP 4xx") but auth, balance, rate
    and content refusals, or a failed task saying a parameter is bad."""
    m = isinstance(e, RuntimeError) and re.search(r"HTTP (\d{3})", str(e))
    code = e.code if isinstance(e, urllib.error.HTTPError) else int(m[1]) if m else None
    if code:
        return 400 <= code < 500 and code not in (401, 402, 403, 429, 451)
    return isinstance(e, RuntimeError) and bool(BAD_PARAMS.search(str(e)))


class _Attempts(list[str]):
    """A window is submitted whole over HTTP. A WebSocket can reject it before any PCM arrives."""
    pcm_bytes = 0

    def sent_seconds(self, engine, samples):
        return self.pcm_bytes / (2 * SR) if engine == "volc" else samples / SR


# Child tasks for a combined job inherit this operation's list, never another request's.
_submissions: contextvars.ContextVar[_Attempts | None] = contextvars.ContextVar("asr_submissions", default=None)


def _submitted(name: str):
    """Call immediately before a recognition request, after preparation and upload, once per dispatch."""
    if (attempts := _submissions.get()) is not None:
        attempts.append(name)


def _sent_pcm(size: int):
    if (attempts := _submissions.get()) is not None:
        attempts.pcm_bytes += size


async def hinted(engine: str, endpoint: str, call, limit: int, fits=lambda w: True):
    """call(words) with the hotwords (hotwords(limit, fits)); one the engine refuses with them (refused) is tried once
    more at once without, and that engine at that endpoint gets none for REFUSED_S: a refusal must not fail every window."""
    key = (engine, endpoint)
    words = hotwords(limit, fits) if time.monotonic() - refused_at.get(key, -math.inf) >= REFUSED_S else []
    if not words:
        return await call([])
    try:
        return await call(words)
    except Exception as e:
        if not refused(e):
            raise
        await tenant.wait_processing()
        out = await call([])
        refused_at[key] = time.monotonic()
        REJECTED[engine] = REJECTED.get(engine, 0) + 1
        log.warning("asr %s refused %d hotwords (%s), took the request without; none for %d s", engine, len(words), failure(e), REFUSED_S)
        return out


def sent_audio(x: np.ndarray, speech: list[tuple[float, float]], device: str | None = None) -> tuple[np.ndarray, list[tuple[float, float]]]:
    """What a provider gets of a window and the spans unsqueeze maps its times back by: x with the VAD silences squeezed
    out, lifted where it is quiet (squeeze.py), as int16: a float32 x (gain.apply's offset) stays float32 through both
    and is rounded once, here (gain.to16, soft-limited past its knee), the one int16 the engine is sent."""
    xs, spans = squeeze.squeeze(x, speech, SQUEEZE_KEEP_S)
    return gain.to16(squeeze.lift(xs), device), spans


def _model(engine: str, seg: dict) -> str | None:
    """Record the selected recognizer, not its endpoint, request, credentials or any provider error."""
    if engine == "local":
        return local_asr.NAME
    if engine == "volc":
        return "doubao-seed-asr-2.0"
    if engine in ("stepfun", "stepfun-sse"):
        return "stepaudio-2.5-asr"
    if engine == "stepfun-file":
        name = seg.get("_file_model")
        if not name or name not in FILE_MODELS:
            return None
    elif engine == "qwen":
        name = qwen_asr.MODEL
    elif engine == "assemblyai":
        models = assemblyai_asr.speech_models()
        if len(models) != 1:
            return None  # the provider chose from multiple requested models
        name = models[0]
    else:
        return None
    if re.fullmatch(r"(?:qwen-audio-|stepaudio-|doubao-seedasr-|universal-)[0-9][a-z0-9.-]*", name):
        return name
    return "custom@" + hashlib.sha256(name.encode()).hexdigest()[:12]


async def engine_segs(x: np.ndarray, speech: list[tuple[float, float]], partial=None, engine: str = ENGINE, kind: str = "final",
                      device: str | None = None, *, operation: str | None = None) -> list[dict]:
    """Sentences with times and speaker ids for a window of audio, from `engine` (PROVIDERS), or ENGINE_FALLBACK when
    it fails; each carries `engine`, and `fallback` (why) when it came from ENGINE_FALLBACK. speech: the VAD speech in
    x, (start, end) seconds; the provider gets sent_audio (silences squeezed, quiet audio lifted), the times come back in x.
    partial(segs): the sentences so far, whenever an answer adds some during the call (volc, stepfun*). Each try goes
    in the calls table as `kind` (final, draft) of `device`, one cut off (the task cancelled) too, as CancelledError."""
    xs, spans = sent_audio(x, speech, device)
    why = None
    operation = operation or secrets.token_hex(16)
    for name in dict.fromkeys(filter(None, (engine, ENGINE_FALLBACK))):
        if kind == "voice":
            await tenant.require_processing()
        else:
            await tenant.wait_processing()
        def mark(gs, name=name):
            sent_ms = len(xs) / squeeze.MS
            marked = []
            for g in gs:
                seg = alignment.prepare(g, sent_ms, spans)
                if float(g.get("start_ms", 0)) >= sent_ms:
                    seg["_past_end"] = True
                seg["engine"] = name
                seg["_asr_model"] = _model(name, g)
                seg.pop("_file_model", None)
                if why:
                    seg["fallback"] = why
                marked.append(seg)
            return squeeze.unsqueeze(marked, spans, len(x) / squeeze.MS)
        t = time.perf_counter()
        attempts = _Attempts()
        context_handle = _submissions.set(attempts)
        try:
            segs = await PROVIDERS[name](xs, partial and (lambda gs: partial(mark(gs))))
        except BaseException as e:
            e = threads.first(e)  # stepfun and volc run parts of a call side by side: their error as before
            db.add_call(kind, name, device, round((time.perf_counter() - t) * 1000), failure(e), len(x) / SR, attempts.sent_seconds(name, len(xs)),
                        operation=operation, attempts=attempts)
            if isinstance(e, tenant.TenantDraining):
                raise e  # preserve the handoff signal even inside a provider task group
            if not isinstance(e, Exception):  # cancelled: no fallback
                raise
            log.warning("asr %s: %.0f of %.0f s sent, failed after %.1f s: %r", name, len(xs) / SR, len(x) / SR, time.perf_counter() - t, e)
            why = (f"{why}; " if why else "") + f"{name}: {e!r}"[:200]
            continue
        finally:
            _submissions.reset(context_handle)
        db.add_call(kind, name, device, round((time.perf_counter() - t) * 1000), None, len(x) / SR, attempts.sent_seconds(name, len(xs)),
                    operation=operation, attempts=attempts)
        log.info("asr %s: %.0f of %.0f s sent, %.1f s, %d sentences%s", name, len(xs) / SR, len(x) / SR, time.perf_counter() - t,
                 len(segs), f" (fallback; {why})" if why else "")
        return mark(segs)
    raise RuntimeError(why)


def failure(e: Exception) -> str:
    """An error as the calls table keeps it: its class and first words (an HTTP code says itself), no response body."""
    return f"{type(e).__name__}: {e}"[:120]


async def volc(x: np.ndarray, partial=None) -> list[dict]:
    from alldayrec import volc_asr
    mark = lambda us: [{"speaker": "SPEAKER_0", **u} for u in us]
    return mark((await hinted("volc", volc_asr.URL, lambda w: volc_asr.transcribe(x, partial=partial and (lambda us: partial(mark(us))), words=w),
                              volc_asr.HOTWORDS, volc_asr.fits))[0])


async def stepfun_sse(x: np.ndarray, partial=None) -> list[dict]:
    """StepFun's SSE alone: text and character times, sentences cut by punctuation and pauses, no speakers."""
    return stepfun_asr.sentences(await sse(x, partial, "stepfun-sse"))


def sse(x: np.ndarray, partial, engine: str):
    """stepfun_asr.sse with the hotwords (hinted), partial(sentences) as they come."""
    return hinted(engine, stepfun_asr.URL, lambda w: stepfun_asr.sse(x, partial and (lambda ds: partial(stepfun_asr.sentences(ds))), w),
                  stepfun_asr.HOTWORDS)


async def stepfun(x: np.ndarray, partial=None) -> list[dict]:
    """StepFun's SSE text on the sentences and speakers of a file job on the same audio, both at once: either
    failing cancels the other (an SSE failure goes to the fallback at once), raised in an ExceptionGroup."""
    file = []

    async def job():
        file.append(await diarize(x))
    async with anyio.create_task_group() as tg:
        tg.start_soon(job)
        deltas = await sse(x, partial, "stepfun")
    return stepfun_asr.merge(deltas, file[0])


async def stepfun_file(x: np.ndarray, partial=None) -> list[dict]:
    return await diarize(x)


async def qwen(x: np.ndarray, partial=None) -> list[dict]:
    """Bailian's Qwen-Audio 3.1 file job (qwen_asr): text, sentences and speakers at once, no partial answers."""
    return await hinted("qwen", qwen_asr.BASE, lambda w: qwen_asr.transcribe(x, w), qwen_asr.HOTWORDS, qwen_asr.fits)


async def local(x: np.ndarray, partial=None) -> list[dict]:
    """sherpa-onnx X-ASR in this process (local_asr): text and token times, sentences as stepfun-sse's, no speakers
    (the diarist's), no network, no partial answers."""
    return await local_asr.transcribe(x)


async def assemblyai(x: np.ndarray, partial=None) -> list[dict]:
    """AssemblyAI Universal-2 batch job (assemblyai_asr): text, utterances, word times and speakers at once, no partial answers."""
    return await hinted("assemblyai", assemblyai_asr.base_url(), lambda w: assemblyai_asr.transcribe(x, w),
                        assemblyai_asr.HOTWORDS, assemblyai_asr.fits)


# provider(x: 16 kHz int16 PCM, partial=None) -> [{start_ms, end_ms, text, speaker?, words?}], times in x; async
PROVIDERS = {"volc": volc, "qwen": qwen, "stepfun": stepfun, "stepfun-sse": stepfun_sse, "stepfun-file": stepfun_file,
             "local": local, "assemblyai": assemblyai}


def window_engine() -> str:
    """Who hears a whole window for the draft layer (draft passes, a spoken question): DRAFT_ENGINE when it takes one,
    else (qwen-stream is a session) the final layer's; ENGINE_FALLBACK after it as ever (engine_segs)."""
    return DRAFT_ENGINE if DRAFT_ENGINE in PROVIDERS else ENGINE


async def upload(data: bytes, content_type: str) -> str:
    """A file up through the upload bridge (ASR_UPLOAD_BRIDGE_URL: POST {filename, content_type} -> {upload_url,
    download_url}, then a presigned PUT); its download URL, for a provider to fetch."""
    up = json.loads(await _http(os.environ["ASR_UPLOAD_BRIDGE_URL"], json.dumps({"filename": "live." + content_type.split("/")[1], "content_type": content_type}).encode(),
                                {"Authorization": f"Bearer {os.environ['ASR_UPLOAD_BRIDGE_TOKEN']}", "Content-Type": "application/json"}))
    await tenant.wait_processing()
    await _http(up["upload_url"], data, {"Content-Type": content_type}, "PUT")
    return up["download_url"]


async def diarize(x: np.ndarray, model: str = FILE_MODELS[0]) -> list[dict]:
    """File-mode ASR with speakers and word times on a window of audio (via the file-mode ASR service, ASR_SERVICE_URL:
    POST /audio/transcriptions, GET /jobs/{id}; stepfun and stepfun-file only, main() checks its settings).
    StepFun's risk control refuses some content outright; that window is then sent to Doubao and every
    segment carries `engine` so the rows say which engine wrote them."""
    t_enc = time.perf_counter()
    async with threads.MEDIA:
        ogg = (await anyio.run_process(["ffmpeg", "-v", "error", "-f", "s16le", "-ar", str(SR), "-ac", "1", "-i", "pipe:0",
                                        "-c:a", "libopus", "-b:a", "16k", "-f", "ogg", "pipe:1"], input=gain.to16(x).tobytes(),
                                       creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))).stdout
    t_up = time.perf_counter()
    url = await upload(ogg, "audio/ogg")
    auth = {"Authorization": "Basic " + base64.b64encode(os.environ["ASR_SERVICE_BASIC_AUTH"].encode()).decode()}
    service = os.environ["ASR_SERVICE_URL"]
    payload = json.dumps({"audio_url": url, "model": model}).encode()
    provider = model.partition("-")[0]
    await tenant.wait_processing()
    _submitted(provider + "-file" if provider in ("stepaudio", "doubao") else "stepfun-file")
    job = json.loads(await _http(f"{service}/audio/transcriptions", payload,
                                 {**auth, "Content-Type": "application/json"}))["job_id"]
    t_job = time.perf_counter()
    for _ in range(120):
        r = json.loads(await _http(f"{service}/jobs/{job}", headers=auth))
        if r["status"] == "COMPLETED":
            log.info("diarize %s: %.0f s audio, encode %.1f s, upload %.1f s, job %.1f s", model, len(x) / SR,
                     t_up - t_enc, t_job - t_up, time.perf_counter() - t_job)
            for g in r["segments"]:
                g["engine"] = model.split("-")[0]
                g["_file_model"] = model
            return r["segments"]
        if r["status"] == "FAILED":
            err = str(r.get("error"))
            if "risk" in err and model == FILE_MODELS[0]:
                log.warning("StepFun refused the window (%s); sending it to Doubao", err[:80])
                return await diarize(x, FILE_MODELS[1])
            raise RuntimeError(err)
        await anyio.sleep(1)
    raise RuntimeError(f"diarization job {job} still running after 120 s")
