"""AssemblyAI Universal-2 batch ASR with single-session speaker diarization for engine_segs.

Uploads 16 kHz mono WAV to POST /v2/upload, submits a batch job to POST /v2/transcript (using `speech_models`,
`speaker_labels`, `punctuate`, `format_text`, and either `language_detection` or `language_code`), then polls
GET /v2/transcript/{id} until `completed`, `error`, or WAIT_S timeout.

Data retention note (verified against AssemblyAI v2 docs): pre-recorded `/v2/transcript` has no per-request Zero Data
Retention field; retention/TTL and model-training opt-out are configured at the account level or via DELETE /v2/transcript/{id}.
"""
import io
import json
import os
import time
import urllib.error
import wave

import anyio
import numpy as np

from alldayrec import gain
from alldayrec import net, tenant
from alldayrec.segmenter import SR

DEFAULT_BASE_URL = "https://api.assemblyai.com"
DEFAULT_SPEECH_MODEL = "universal-2"
REQUEST_TIMEOUT_S = 60.0
UPLOAD_TIMEOUT_S = 120.0
POLL_S = 1.0
POLL_MAX_S = 5.0
WAIT_S = 900.0
MAX_RETRIES = 3  # transient retries (429 / 5xx / transport) per HTTP call
RETRY_BASE_S = 0.5
RETRY_MAX_S = 10.0
# Universal-2 keyterms_prompt limits: up to 200 phrases, each <= 50 chars and <= 6 words
HOTWORDS = 200
WORD_MAX_CHARS = 50
WORD_MAX_TOKENS = 6
GAP_MS = 1000  # sentence break when utterances are absent (e.g. speaker_labels=False)
END_PUNCT = "。？！?!."
_NO_SPACE_BEFORE = ".,!?;:)]}%。，、？！；：）》」』】…"
_NO_SPACE_AFTER = "([{（《「『【"


def api_key() -> str:
    """ASSEMBLYAI_API_KEY, required for all AssemblyAI calls."""
    key = os.environ.get("ASSEMBLYAI_API_KEY", "").strip()
    if not key:
        raise RuntimeError("ASSEMBLYAI_API_KEY is not set")
    return key


def base_url() -> str:
    """ASSEMBLYAI_BASE_URL (default https://api.assemblyai.com; EU: https://api.eu.assemblyai.com)."""
    return (os.environ.get("ASSEMBLYAI_BASE_URL") or DEFAULT_BASE_URL).strip().rstrip("/")


def speech_models() -> list[str]:
    """ASSEMBLYAI_SPEECH_MODEL as the `speech_models` array (default ['universal-2'])."""
    raw = os.environ.get("ASSEMBLYAI_SPEECH_MODEL", "")
    models = [m.strip() for m in raw.split(",") if m.strip()]
    return models or [DEFAULT_SPEECH_MODEL]


def language() -> str:
    """ASSEMBLYAI_LANGUAGE: empty enables language_detection; non-empty sends language_code."""
    return os.environ.get("ASSEMBLYAI_LANGUAGE", "").strip()


def speaker_labels() -> bool:
    """ASSEMBLYAI_SPEAKER_LABELS: enabled by default; 0/false/no/off disables diarization."""
    return os.environ.get("ASSEMBLYAI_SPEAKER_LABELS", "1").strip().lower() not in ("0", "false", "no", "off")


def fits(w: str) -> bool:
    """A hotword AssemblyAI Universal-2 keyterms_prompt accepts."""
    s = w.strip()
    return 0 < len(s) <= WORD_MAX_CHARS and len(s.split()) <= WORD_MAX_TOKENS


def wav(x: np.ndarray) -> bytes:
    """16 kHz int16 mono PCM as a WAV file."""
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(gain.to16(x).tobytes())
    return buf.getvalue()


def _redact(text: str, secret: str) -> str:
    return text.replace(secret, "[REDACTED]") if secret else text


def _sanitize_error(exc: Exception, secret: str) -> Exception:
    if not secret:
        return exc
    if isinstance(exc, urllib.error.HTTPError):
        url = _redact(str(exc.filename or ""), secret)
        msg = _redact(str(exc.msg or ""), secret)
        body = b""
        if exc.fp is not None:
            try:
                body = exc.fp.read()
            except Exception:
                body = b""
        redacted = _redact(body.decode("utf-8", errors="replace"), secret).encode("utf-8")
        return urllib.error.HTTPError(url, exc.code, msg, exc.headers, io.BytesIO(redacted))
    if isinstance(exc, urllib.error.URLError):
        return urllib.error.URLError(_redact(str(exc.reason), secret))
    if isinstance(exc, TimeoutError):
        return TimeoutError(_redact(str(exc), secret))
    if isinstance(exc, RuntimeError):
        return RuntimeError(_redact(str(exc), secret))
    return exc


def _retry_delay(attempt: int, exc: Exception) -> float:
    if isinstance(exc, urllib.error.HTTPError) and exc.headers:
        ra = exc.headers.get("Retry-After")
        if ra is not None:
            try:
                val = float(ra)
                if val >= 0:
                    return min(val, RETRY_MAX_S)
            except ValueError:
                pass
    return min(RETRY_BASE_S * (2 ** attempt), RETRY_MAX_S)


def _is_retryable(exc: Exception) -> bool:
    if isinstance(exc, urllib.error.HTTPError):
        return exc.code == 429 or 500 <= exc.code < 600
    return isinstance(exc, (TimeoutError, urllib.error.URLError))


async def _request(method: str, url: str, *, secret: str, timeout: float, deadline: float, submission=False, **kw):
    """Send one HTTP request via net.request with bounded retries on 429/5xx/transport failures.
    4xx auth/param errors (400/401/403/404/422) fail immediately without retry; API key is redacted from errors."""
    from alldayrec import asr

    for attempt in range(MAX_RETRIES + 1):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError(f"assemblyai request timed out after {WAIT_S:.0f} s")
        if method == "POST":
            await tenant.wait_processing()
        try:
            if submission:
                asr._submitted("assemblyai")
            return await net.request(method, url, min(timeout, remaining), **kw)
        except Exception as e:
            if not _is_retryable(e) or attempt >= MAX_RETRIES:
                raise _sanitize_error(e, secret) from None
            delay = _retry_delay(attempt, e)
            remaining = deadline - time.monotonic()
            if remaining <= 0 or delay >= remaining:
                raise _sanitize_error(e, secret) from None
            await anyio.sleep(delay)


def _speaker(raw) -> str | None:
    if raw is None:
        return None
    s = str(raw).strip()
    if not s:
        return None
    return s if s.startswith("SPEAKER_") else f"SPEAKER_{s}"


def _is_cjk(ch: str) -> bool:
    o = ord(ch)
    return (
        0x4E00 <= o <= 0x9FFF
        or 0x3400 <= o <= 0x4DBF
        or 0x3000 <= o <= 0x303F
        or 0xFF00 <= o <= 0xFFEF
        or 0x20000 <= o <= 0x2A6DF
    )


def _extract_words(raw_words: list[dict]) -> list[tuple[str, int, int, str | None]]:
    """Filter raw AssemblyAI word dicts to non-blank (text, start_ms, end_ms, speaker) tuples."""
    items: list[tuple[str, int, int, str | None]] = []
    for w in raw_words or ():
        wt = w.get("text")
        a, b = w.get("start"), w.get("end")
        if not isinstance(wt, str) or not wt.strip() or a is None or b is None:
            continue
        start_ms = max(0, int(a))
        end_ms = max(start_ms, int(b))
        items.append((wt, start_ms, end_ms, _speaker(w.get("speaker"))))
    return items


def _align_words(text: str, raw_words: list[dict]) -> list[dict]:
    """Align AssemblyAI word dicts onto `text` as [{start_ms, end_ms, text}].
    Returns [] if any word fails exact alignment against `text` (e.g. ITN rewriting), so callers never attach
    mismatched words that would corrupt `text` under transcript.split_speakers."""
    items = _extract_words(raw_words)
    if not items or not text:
        return []
    aligned = []
    pos = 0
    for wt, start_ms, end_ms, _ in items:
        idx = text.find(wt, pos)
        if idx < 0:
            return []
        aligned.append({"start_ms": start_ms, "end_ms": end_ms, "text": text[pos:idx] + wt})
        pos = idx + len(wt)
    if pos < len(text):
        aligned[-1]["text"] += text[pos:]
    return aligned if "".join(w["text"] for w in aligned) == text else []


def _spaced_words(items: list[tuple[str, int, int, str | None]]) -> list[dict]:
    """Fallback word list with natural inter-word spacing when exact alignment onto payload['text'] is unavailable."""
    out = []
    prev_clean = ""
    for wt, start_ms, end_ms, _ in items:
        clean = wt.strip()
        need_space = (
            bool(prev_clean)
            and clean[0] not in _NO_SPACE_BEFORE
            and prev_clean[-1] not in _NO_SPACE_AFTER
            and not (_is_cjk(prev_clean[-1]) and _is_cjk(clean[0]))
        )
        out.append({"start_ms": start_ms, "end_ms": end_ms, "text": (" " + clean) if need_space else clean})
        prev_clean = clean
    return out


def _segments_from_words(full_text: str, raw_words: list[dict]) -> list[dict]:
    """Fallback grouping when `utterances` is empty/null (e.g. speaker_labels=False) but `words` is populated."""
    items = _extract_words(raw_words)
    if not items:
        return []
    aligned = _align_words(full_text, raw_words)
    if len(aligned) != len(items):
        aligned = _spaced_words(items)
    speakers = [spk for _, _, _, spk in items]

    groups: list[tuple[str | None, list[dict]]] = []
    cur_spk: str | None = None
    cur_words: list[dict] = []

    def flush():
        nonlocal cur_words
        if not cur_words:
            return
        ws = [dict(w) for w in cur_words if w["text"].strip()]
        if ws:
            ws[0]["text"] = ws[0]["text"].lstrip()
            ws[-1]["text"] = ws[-1]["text"].rstrip()
            ws = [w for w in ws if w["text"]]
        if ws:
            groups.append((cur_spk, ws))
        cur_words = []

    for w, spk in zip(aligned, speakers):
        if cur_words and (spk != cur_spk or w["start_ms"] - cur_words[-1]["end_ms"] > GAP_MS):
            flush()
        if not cur_words:
            cur_spk = spk
        cur_words.append(w)
        tail = w["text"].rstrip()
        if tail and tail[-1] in END_PUNCT:
            flush()
    flush()

    out = []
    for spk, ws in groups:
        seg_text = "".join(w["text"] for w in ws)
        if not seg_text.strip():
            continue
        out.append({
            "start_ms": ws[0]["start_ms"],
            "end_ms": ws[-1]["end_ms"],
            "text": seg_text,
            "speaker": spk,
            "words": ws,
        })
    return out


def sentences(payload: dict, audio_ms: int = 0) -> list[dict]:
    """Map an AssemblyAI completed transcript payload to engine_segs segments:
    [{start_ms, end_ms, text, speaker, words?}]."""
    utterances = payload.get("utterances") or []
    if utterances:
        out = []
        for u in utterances:
            text = (u.get("text") or "").strip()
            if not text:
                continue
            raw_words = u.get("words") or []
            words = _align_words(text, raw_words)
            raw_start, raw_end = u.get("start"), u.get("end")
            start_ms = words[0]["start_ms"] if raw_start is None and words else max(0, int(raw_start or 0))
            if raw_end is None:
                end_ms = words[-1]["end_ms"] if words else max(start_ms, int(audio_ms))
            else:
                end_ms = max(start_ms, int(raw_end))
            if words:
                end_ms = max(start_ms, min(end_ms, words[-1]["end_ms"]))
            out.append({
                "start_ms": start_ms,
                "end_ms": end_ms,
                "text": text,
                "speaker": _speaker(u.get("speaker")),
                **({"words": words} if words else {}),
            })
        return out

    full_text = (payload.get("text") or "").strip()
    raw_words = payload.get("words") or []
    if raw_words:
        from_words = _segments_from_words(full_text, raw_words)
        if from_words:
            return from_words

    if full_text:
        dur = payload.get("audio_duration")
        end_ms = round(float(dur) * 1000) if isinstance(dur, (int, float)) and dur > 0 else max(0, int(audio_ms))
        return [{"start_ms": 0, "end_ms": end_ms, "text": full_text, "speaker": None}]

    return []


async def transcribe(x: np.ndarray, words=()) -> list[dict]:
    """x: 16 kHz int16 PCM; words: hotwords (fits, at most HOTWORDS) sent via keyterms_prompt.
    Raises on missing key, non-retryable HTTP error, exhausted transient retries, job error, or WAIT_S timeout."""
    key = api_key()
    if len(x) == 0:
        return []
    audio_ms = round(len(x) * 1000 / SR)
    base = base_url()
    deadline = time.monotonic() + WAIT_S
    auth = {"Authorization": key}

    up_resp = await _request(
        "POST",
        f"{base}/v2/upload",
        secret=key,
        timeout=UPLOAD_TIMEOUT_S,
        deadline=deadline,
        content=wav(x),
        headers={**auth, "Content-Type": "application/octet-stream"},
    )
    upload_url = json.loads(up_resp.content).get("upload_url")
    if not upload_url:
        raise RuntimeError("assemblyai upload response missing upload_url")

    body: dict = {
        "audio_url": upload_url,
        "speech_models": speech_models(),
        "speaker_labels": speaker_labels(),
        "punctuate": True,
        "format_text": True,
    }
    lang = language()
    if lang:
        body["language_code"] = lang
    else:
        body["language_detection"] = True
    if words:
        body["keyterms_prompt"] = list(words)

    sub_resp = await _request(
        "POST",
        f"{base}/v2/transcript",
        submission=True,
        secret=key,
        timeout=REQUEST_TIMEOUT_S,
        deadline=deadline,
        content=json.dumps(body, ensure_ascii=False).encode("utf-8"),
        headers={**auth, "Content-Type": "application/json"},
    )
    job = json.loads(sub_resp.content)
    transcript_id = job.get("id")
    if not transcript_id:
        raise RuntimeError("assemblyai transcript response missing id")

    poll_url = f"{base}/v2/transcript/{transcript_id}"
    status = job.get("status") or "queued"
    delay = POLL_S
    while True:
        if status == "completed":
            return sentences(job, audio_ms=audio_ms)
        if status == "error":
            err = _redact(str(job.get("error") or "unknown error"), key)
            raise RuntimeError(f"assemblyai transcript error: {err}"[:200])
        if status not in ("queued", "processing"):
            raise RuntimeError(f"assemblyai unexpected status: {_redact(repr(status), key)}"[:120])
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError(f"assemblyai transcript {transcript_id} still {status} after {WAIT_S:.0f} s")
        await anyio.sleep(min(delay, remaining))
        if deadline - time.monotonic() <= 0:
            raise TimeoutError(f"assemblyai transcript {transcript_id} still {status} after {WAIT_S:.0f} s")
        delay = min(delay * 1.5, POLL_MAX_S) if POLL_S > 0 else 0.0
        poll_resp = await _request(
            "GET",
            poll_url,
            secret=key,
            timeout=REQUEST_TIMEOUT_S,
            deadline=deadline,
            headers=auth,
        )
        job = json.loads(poll_resp.content)
        status = job.get("status") or ""
