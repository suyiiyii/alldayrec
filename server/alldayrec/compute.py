"""The heavy pure computations behind one interface (Compute): int16 16 kHz samples in (float32 at int16's scale where
a device has a calibration offset, gain.py), a voiceprint, a yes/no or a
chunk's speaker-change frames out, nothing of a tenant's (no database, no files, no names). Every caller reaches them as
core.state's "embed", "music" and "turns" (transcript.turns over segment) from a thread under threads.INFER, so a
backend is only a blocking function.

- local (the default, INFER_URL unset): in this process on onnxruntime, exactly as before (infer.embedder, music.heard,
  transcript.segment).
- remote (INFER_URL=https://infer.example.com): POSTs the samples to alldayrec --infer (infer_server.py) with
  INFER_TOKEN, 2 s to connect and INFER_TIMEOUT s to answer. This process then never loads those models (nor downloads
  them, served()). A call that fails (refused, a timeout, any 4xx or 5xx, an answer that is no unit DIM-float
  voiceprint, no SEG_FRAMES x 7 finite frames) waits for the service: it tries again after BACKOFF_S, doubling to its
  last, until one is answered; no sentence is lost or skipped, its device's pipeline waits (uploads are still taken and
  stored). Calls meanwhile sleep to the next try instead of each waiting out a timeout. An error is logged at most every LOG_EVERY_S; lr_infer_down_seconds says how long the
  service has been failing, lr_infer_calls_total{op,result} counts calls (remote, retried) and failed tries (error).
  float32 samples go as float32 (application/x-f32le) to a service whose /health lists f32le among its formats; to an
  older one (it would read them as int16) as int16 (gain.to16), with a warning once: deploy the service first.
  At start load() asks the service's /health (with the token) for its model files and DIM: other than this server's,
  every call fails as above until the service is fixed (each try asks again: no restart needed). The server stopping
  (STOP) ends a call waiting for the service with Stopping instead of waiting on to a SIGKILL. A 400 (no samples, or
  float32 ones not all finite), a 413 (samples over the service's limit) or a 422 (samples the model will not take): no
  try can help, no failure of the service: an error logged, the call raises (a scene part then waits out its own
  backoff, sounds.py; transcript.voices takes a sentence's music as not heard; the calls after it go on).
"""
import logging
import os
import threading
import time
from collections import Counter
from typing import Protocol

import numpy as np

from alldayrec import tenant
from alldayrec.music import heard as _music_heard

log = logging.getLogger(__name__)

DIM = 192  # ReDimNet2 B6's voiceprint
BACKOFF_S = (2.0, 60.0)  # the wait after a first failure, doubling up to the last
DEFAULT_CIRCUIT_TIMEOUT_S = 15.0  # non-blocking circuit-breaker mode: single request timeout
DEFAULT_CIRCUIT_OPEN_S = 60.0     # non-blocking circuit-breaker mode: skip remote calls for this long after outage
LOG_EVERY_S = 60
BAD_SAMPLE_STATUSES = (400, 413, 422)  # this call's samples: no try helps, not a service outage
CALLS: Counter = Counter()  # (op, result) -> calls; result: remote, retried (after failed tries), error (a failed try)
REMOTE = None  # the process's Remote when INFER_URL is set (load()): its down time for monitor
STOP = threading.Event()  # set by the server's lifespan as it stops: a call waiting for the service raises Stopping


def sample_error_reason(e: BaseException) -> str | None:
    """Short label when e rejects this call's samples (HTTP 400/413/422 from the infer service, or local onnxruntime
    InvalidArgument), else None (network/5xx/other failures that should keep retrying)."""
    if (status := getattr(getattr(e, "response", None), "status_code", 0)) in BAD_SAMPLE_STATUSES:
        return f"HTTP {status}"
    if type(e).__name__ == "InvalidArgument" and type(e).__module__.startswith("onnxruntime"):
        return "InvalidArgument"
    return None


class Stopping(BaseException):
    """The server or tenant stops while a call waits for the service. No Exception: no caller takes it for a failure of its
    own (late.processor's except would spend the span's tries)."""


class TenantStopping(Stopping):
    """Single-tenant unmount/close stop signal. Caught at the tenant boundary (`run_tenant` / `supervised`)
    so stopping one tenant never tears down sibling tenants or the process `lifespan`."""


class InferRetryLater(RuntimeError):
    """Raised by single-attempt remote calls when the service is currently in its backoff window, so
    an async cancellable caller can wait without holding a worker thread."""

    def __init__(self, wait_s: float):
        super().__init__(f"infer service backing off for {wait_s:.1f} s")
        self.wait_s = max(0.0, float(wait_s))


def _tenant_stop_event(stop_event: threading.Event | None = None) -> threading.Event | None:
    if stop_event is not None:
        return stop_event
    cur = tenant.current.get(None)
    return getattr(cur, "stop_event", None) if cur is not None else None


def _is_stopping(stop_event: threading.Event | None = None) -> bool:
    if STOP.is_set():
        return True
    if stop_event is not None and stop_event.is_set():
        return True
    cur = tenant.current.get(None)
    if cur is not None and (cur.closed or cur.stop_event.is_set()):
        return True
    return False


def _raise_if_stopping(stop_event: threading.Event | None = None) -> None:
    """Raise `Stopping` on process shutdown, or `TenantStopping` when only the active tenant is closing."""
    if STOP.is_set():
        raise Stopping
    if stop_event is not None and stop_event.is_set():
        raise TenantStopping
    cur = tenant.current.get(None)
    if cur is not None and (cur.closed or cur.stop_event.is_set()):
        raise TenantStopping


def _wait_stop(seconds: float, stop_event: threading.Event | None = None) -> bool:
    """Wait up to `seconds`, returning True immediately when either process STOP or tenant stop_event fires."""
    ev = _tenant_stop_event(stop_event)
    if ev is None:
        return STOP.wait(seconds)
    deadline = time.monotonic() + max(0.0, seconds)
    while True:
        if _is_stopping(ev):
            return True
        rem = deadline - time.monotonic()
        if rem <= 0:
            return _is_stopping(ev)
        if ev.wait(min(rem, 0.1)):
            return True


class InferDegraded(RuntimeError):
    """Raised in non-blocking circuit-breaker mode when remote inference times out, fails (5xx/network),
    or is short-circuited while the breaker is open. Callers degrade gracefully without blocking ASR or summaries."""

    def __init__(self, op: str, reason: str, *, circuit_open: bool = False):
        super().__init__(f"infer {op} degraded ({reason})")
        self.op = op
        self.reason = reason
        self.circuit_open = circuit_open


class Compute(Protocol):
    def embed(self, x: np.ndarray) -> np.ndarray:
        """int16 samples -> unit voiceprint (DIM float32), ReDimNet2 B6."""

    def music(self, x: np.ndarray) -> bool:
        """int16 samples -> whether they are music (music.heard)."""

    def segment(self, x: np.ndarray) -> np.ndarray:
        """int16 samples, at most 10 s -> pyannote's frames (transcript.segment)."""

    def scene(self, name: str, x: np.ndarray) -> np.ndarray:
        """int16 samples -> a scene model's (sound.MODELS) scores, frames x classes (sound.scores)."""


class Local:
    def __init__(self):
        from alldayrec import infer, sound, transcript
        self.embed = infer.embedder()  # the session built here, before the event loop starts
        self.segment = transcript.segment  # its session at the first call, as before
        self.scene = sound.scores  # its sessions at the first call

    def music_evidence(self, x: np.ndarray) -> tuple[bool, dict]:
        from alldayrec import music
        return music.evidence(x)

    def music(self, x: np.ndarray) -> bool:
        return self.music_evidence(x)[0]


def music_evidence(detector, x: np.ndarray) -> tuple[bool, dict | None]:
    """Run exactly the configured detector. A custom bool callback or override has no implicit scores."""
    if detector is _music_heard:
        from alldayrec import music
        return music.evidence(x)
    method = getattr(detector, "__func__", None)
    if any(method is f for f in _MUSIC_METHODS):
        return detector.__self__.music_evidence(x)
    return bool(detector(x)), None


def _music_reply(reply: dict) -> tuple[bool, dict | None]:
    """Optional metadata cannot break a valid legacy annotation or cause a second request."""
    from alldayrec.infer import YAMNET
    detected = bool(reply["music"])
    scores = reply.get("scores")
    if not isinstance(scores, dict) or scores.get("model") != YAMNET:
        return detected, None
    fields = ("music", "speech", "score", "threshold")
    for key in fields:
        value = scores.get(key)
        lo = 0 if key in ("music", "speech") else -1
        if type(value) not in (float, int) or not lo <= value <= 1:
            return detected, None
    if (abs(scores["music"] - scores["speech"] - scores["score"]) > 1e-5
            or (scores["score"] >= scores["threshold"]) != detected):
        return detected, None
    return detected, {"model": YAMNET, **{k: float(scores[k]) for k in fields}}


def models() -> dict:
    """The model files behind Compute and their sha256: the service's must be this server's."""
    from alldayrec import infer
    return {n: infer.MODELS[n] for n in (infer.EMB, infer.YAMNET, infer.SEG)}


def served() -> set:
    """The model files this process does without: those behind Compute when INFER_URL is set."""
    from alldayrec import sound
    return set(models()) | set(sound.files()) if os.environ.get("INFER_URL") else set()


def voiceprint(r: dict) -> np.ndarray:
    v = np.asarray(r["embedding"], np.float32)
    if v.shape != (DIM,) or not np.isfinite(v).all() or abs(float(np.linalg.norm(v)) - 1) > 1e-3:
        raise ValueError(f"not a unit {DIM}-float voiceprint: shape {v.shape}")
    return v


def frames(r: dict) -> np.ndarray:
    from alldayrec.transcript import SEG_FRAMES
    f = np.asarray(r["frames"], np.float32)
    if f.shape != (SEG_FRAMES, 7) or not np.isfinite(f).all():
        raise ValueError(f"not {SEG_FRAMES} x 7 frames: shape {f.shape}")
    return f


class Remote:
    def __init__(
        self,
        url: str,
        token: str,
        timeout: float,
        scene: dict | None = None,
        *,
        fail_fast: bool = False,
        circuit_open_s: float = DEFAULT_CIRCUIT_OPEN_S,
    ):
        """scene: a Remote for sound.py's calls only, its backoff its own (a service without /scene holds up no
        voiceprint): the scene model files (and sha256) it needs in /health's "scene" instead of models().
        fail_fast: non-blocking circuit-breaker mode (single attempt up to `timeout`, then open breaker for
        `circuit_open_s` raising InferDegraded so pipelines never stall on remote inference outages)."""
        import httpx2
        # ok: the models checked (same_models); a scene Remote's before its first call, no score taken unchecked
        self.url, self._lock, self.ok, self.need = url.rstrip("/"), threading.Lock(), scene is None, scene
        self._token = token
        self.timeout = float(timeout)
        self.fail_fast = bool(fail_fast)
        self.circuit_open_s = max(0.0, float(circuit_open_s))
        self.circuit_until = 0.0
        self._probing = False
        self.down_since, self.next_try, self.wait, self.logged = None, 0.0, 0.0, -LOG_EVERY_S
        self.f32, self.warned = False, False  # f32: the service takes float32 bodies (its /health's formats)
        # trust_env=False: the service is on a private network, never through a proxy from the environment
        self.http = httpx2.Client(timeout=httpx2.Timeout(timeout, connect=2), trust_env=False,
                                  headers={"Authorization": f"Bearer {token}"})  # thread-safe, keeps connections

    def circuit_open(self) -> bool:
        return self.fail_fast and time.monotonic() < self.circuit_until

    def circuit_remaining_s(self) -> float:
        return max(0.0, self.circuit_until - time.monotonic()) if self.fail_fast else 0.0

    def down_seconds(self) -> float:
        return 0.0 if self.down_since is None else time.monotonic() - self.down_since

    def failed(self, op: str, e: Exception):
        """A failed try: the next one after the backoff (one doubling per round of tries), an error log a minute."""
        status = getattr(getattr(e, "response", None), "status_code", 0)
        err = f"{type(e).__name__} {status or ''}".strip() if not isinstance(e, ValueError) else str(e)  # never the token
        with self._lock:
            now = time.monotonic()
            if self.down_since is None:
                self.down_since, self.wait = now, BACKOFF_S[0]
            elif now >= self.next_try:  # not another of the same round's calls
                self.wait = min(self.wait * 2, BACKOFF_S[1])
            self.next_try = max(self.next_try, now + self.wait)
            CALLS[op, "error"] += 1
            if now - self.logged >= LOG_EVERY_S:
                self.logged = now
                log.error("infer service %s: %s%s; failing for %.0f s, calls wait (next try in %.0f s)", op, err,
                          ", INFER_TOKEN is not the service's" if status == 401 else ", check INFER_URL" if status == 404
                          else "", now - self.down_since, self.wait)

    def _trip_circuit(self, op: str, e: Exception) -> str:
        status = getattr(getattr(e, "response", None), "status_code", 0)
        err = f"{type(e).__name__} {status or ''}".strip() if not isinstance(e, ValueError) else str(e)
        with self._lock:
            now = time.monotonic()
            if self.down_since is None:
                self.down_since = now
            self.wait = self.circuit_open_s
            self.circuit_until = max(self.circuit_until, now + self.circuit_open_s)
            self.next_try = max(self.next_try, self.circuit_until)
            CALLS[op, "error"] += 1
            CALLS[op, "degraded"] += 1
            if now - self.logged >= LOG_EVERY_S:
                self.logged = now
                log.error(
                    "infer service %s degraded: %s; circuit open for %.0f s (skipping remote voiceprint)",
                    op, err, self.circuit_open_s,
                )
        return err

    def _post(self, op: str, x: np.ndarray, parse):
        """parse(the service's answer). In default self-hosted mode retries with exponential backoff;
        in non-blocking circuit-breaker mode (`fail_fast=True`) makes one attempt up to `self.timeout`
        and opens the breaker for `self.circuit_open_s`, raising `InferDegraded` without stalling callers."""
        if self.fail_fast:
            if STOP.is_set():
                raise Stopping
            is_probe = False
            with self._lock:
                now = time.monotonic()
                if now < self.circuit_until:
                    CALLS[op, "circuit_open"] += 1
                    raise InferDegraded(op, "circuit_open", circuit_open=True)
                if self.circuit_until > 0.0:
                    if self._probing:
                        CALLS[op, "circuit_open"] += 1
                        raise InferDegraded(op, "circuit_open", circuit_open=True)
                    self._probing = True
                    is_probe = True
            try:
                if not self.ok:
                    self.ok = self.same_models()
                body, kind = self._body(x)
                r = self.http.post(
                    f"{self.url}/{op}",
                    content=body,
                    headers={"Content-Type": kind},
                    timeout=self.timeout,
                )
                r.raise_for_status()
                out = parse(r.json())
            except Exception as e:
                if is_probe:
                    with self._lock:
                        self._probing = False
                if (status := getattr(getattr(e, "response", None), "status_code", 0)) in BAD_SAMPLE_STATUSES:
                    with self._lock:
                        CALLS[op, "error"] += 1
                    log.error("infer service %s: %d, %.3f s of samples %s; not tried again", op, status, len(x) / 16000,
                              {400: "it does not take (none, or not finite)", 413: "over its limit"}.get(status, "its model will not take"))
                    raise
                reason = self._trip_circuit(op, e)
                raise InferDegraded(op, reason, circuit_open=False) from e
            self._back()
            with self._lock:
                self._probing = False
                CALLS[op, "remote"] += 1
            return out

        tries = 0
        while True:
            _raise_if_stopping()
            while (w := self.next_try - time.monotonic()) > 0:  # the service failing: no try before the backoff's
                if _wait_stop(w):
                    _raise_if_stopping()
            _raise_if_stopping()
            try:
                if not self.ok:
                    self.ok = self.same_models()
                body, kind = self._body(x)
                r = self.http.post(f"{self.url}/{op}", content=body, headers={"Content-Type": kind})
                r.raise_for_status()
                out = parse(r.json())
            except Stopping:
                raise
            except Exception as e:  # refused, a timeout, a 4xx / 5xx, another model, a wrong answer
                if _is_stopping():
                    _raise_if_stopping()
                if (status := getattr(getattr(e, "response", None), "status_code", 0)) in BAD_SAMPLE_STATUSES:  # this call's samples: no try helps
                    CALLS[op, "error"] += 1
                    log.error("infer service %s: %d, %.3f s of samples %s; not tried again", op, status, len(x) / 16000,
                              {400: "it does not take (none, or not finite)", 413: "over its limit"}.get(status, "its model will not take"))
                    raise
                self.failed(op, e)
                tries += 1
                continue
            self._back()
            with self._lock:
                CALLS[op, "retried" if tries else "remote"] += 1
            return out

    def try_once(self, op: str, x: np.ndarray, parse, *, stop_event: threading.Event | None = None, pre_send=None):
        """Single bounded remote attempt that respects both process STOP and per-tenant stop_event/closed.

        Used by cancellable async workers (voiceprint_backfill) so retries live in the async queue layer
        instead of blocking a worker thread forever after tenant unregister/deletion."""
        _raise_if_stopping(stop_event)
        if self.fail_fast:
            if pre_send is not None:
                pre_send()
            return self._post(op, x, parse)
        w = self.next_try - time.monotonic()
        if w > 0:
            raise InferRetryLater(w)
        was_down = self.down_since is not None
        try:
            if not self.ok:
                self.ok = self.same_models()
            body, kind = self._body(x)
            _raise_if_stopping(stop_event)
            if pre_send is not None:
                pre_send()
            r = self.http.post(f"{self.url}/{op}", content=body, headers={"Content-Type": kind}, timeout=self.timeout)
            _raise_if_stopping(stop_event)
            r.raise_for_status()
            out = parse(r.json())
        except Stopping:
            raise
        except Exception as e:
            if _is_stopping(stop_event):
                _raise_if_stopping(stop_event)
            if getattr(e, "_voiceprint_abort", False):
                raise
            if (status := getattr(getattr(e, "response", None), "status_code", 0)) in BAD_SAMPLE_STATUSES:
                CALLS[op, "error"] += 1
                log.error("infer service %s: %d, %.3f s of samples %s; not tried again", op, status, len(x) / 16000,
                          {400: "it does not take (none, or not finite)", 413: "over its limit"}.get(status, "its model will not take"))
                raise
            self.failed(op, e)
            raise
        self._back()
        with self._lock:
            CALLS[op, "retried" if was_down else "remote"] += 1
        return out

    def try_embed(self, x: np.ndarray, *, stop_event: threading.Event | None = None, pre_send=None) -> np.ndarray:
        return self.try_once("embed", x, voiceprint, stop_event=stop_event, pre_send=pre_send)

    def try_music_evidence(self, x: np.ndarray, *, stop_event: threading.Event | None = None, pre_send=None) -> tuple[bool, dict | None]:
        return self.try_once("music", x, _music_reply, stop_event=stop_event, pre_send=pre_send)

    def _new_async_client(self):
        import httpx2
        return httpx2.AsyncClient(
            timeout=httpx2.Timeout(self.timeout, connect=2),
            trust_env=False,
            headers={"Authorization": f"Bearer {self._token}"},
        )

    async def _async_same_models(self, client, *, stop_event: threading.Event | None = None) -> bool:
        _raise_if_stopping(stop_event)
        r = await client.get(f"{self.url}/health")
        _raise_if_stopping(stop_event)
        r.raise_for_status()
        return self._check_health_payload(r.json())

    async def async_try_once(
        self,
        op: str,
        x: np.ndarray,
        parse,
        *,
        stop_event: threading.Event | None = None,
        pre_send=None,
    ):
        """Truly cancellable async single-attempt remote call for `voiceprint_backfill`.

        Cancelling the owning tenant's AnyIO CancelScope aborts the in-flight HTTP request and
        closes its socket immediately without leaking worker threads or `threads.INFER` slots.
        `pre_send` runs after `/health` and body serialization, immediately before `client.post(...)`.
        """
        import anyio

        _raise_if_stopping(stop_event)
        if self.fail_fast:
            is_probe = False
            with self._lock:
                now = time.monotonic()
                if now < self.circuit_until:
                    CALLS[op, "circuit_open"] += 1
                    raise InferDegraded(op, "circuit_open", circuit_open=True)
                if self.circuit_until > 0.0:
                    if self._probing:
                        CALLS[op, "circuit_open"] += 1
                        raise InferDegraded(op, "circuit_open", circuit_open=True)
                    self._probing = True
                    is_probe = True
            try:
                async with self._new_async_client() as client:
                    if not self.ok:
                        self.ok = await self._async_same_models(client, stop_event=stop_event)
                    body, kind = self._body(x)
                    _raise_if_stopping(stop_event)
                    if pre_send is not None:
                        pre_send()
                    r = await client.post(
                        f"{self.url}/{op}",
                        content=body,
                        headers={"Content-Type": kind},
                        timeout=self.timeout,
                    )
                    _raise_if_stopping(stop_event)
                    r.raise_for_status()
                    out = parse(r.json())
            except anyio.get_cancelled_exc_class():
                if is_probe:
                    with self._lock:
                        self._probing = False
                raise
            except Stopping:
                if is_probe:
                    with self._lock:
                        self._probing = False
                raise
            except Exception as e:
                if is_probe:
                    with self._lock:
                        self._probing = False
                if _is_stopping(stop_event):
                    _raise_if_stopping(stop_event)
                if getattr(e, "_voiceprint_abort", False):
                    raise
                if (status := getattr(getattr(e, "response", None), "status_code", 0)) in BAD_SAMPLE_STATUSES:
                    with self._lock:
                        CALLS[op, "error"] += 1
                    log.error("infer service %s: %d, %.3f s of samples %s; not tried again", op, status, len(x) / 16000,
                              {400: "it does not take (none, or not finite)", 413: "over its limit"}.get(status, "its model will not take"))
                    raise
                reason = self._trip_circuit(op, e)
                raise InferDegraded(op, reason, circuit_open=False) from e
            self._back()
            with self._lock:
                self._probing = False
                CALLS[op, "remote"] += 1
            return out

        w = self.next_try - time.monotonic()
        if w > 0:
            raise InferRetryLater(w)
        was_down = self.down_since is not None
        try:
            async with self._new_async_client() as client:
                if not self.ok:
                    self.ok = await self._async_same_models(client, stop_event=stop_event)
                body, kind = self._body(x)
                _raise_if_stopping(stop_event)
                if pre_send is not None:
                    pre_send()
                r = await client.post(
                    f"{self.url}/{op}",
                    content=body,
                    headers={"Content-Type": kind},
                    timeout=self.timeout,
                )
                _raise_if_stopping(stop_event)
                r.raise_for_status()
                out = parse(r.json())
        except anyio.get_cancelled_exc_class():
            raise
        except Stopping:
            raise
        except Exception as e:
            if _is_stopping(stop_event):
                _raise_if_stopping(stop_event)
            if getattr(e, "_voiceprint_abort", False):
                raise
            if (status := getattr(getattr(e, "response", None), "status_code", 0)) in BAD_SAMPLE_STATUSES:
                CALLS[op, "error"] += 1
                log.error("infer service %s: %d, %.3f s of samples %s; not tried again", op, status, len(x) / 16000,
                          {400: "it does not take (none, or not finite)", 413: "over its limit"}.get(status, "its model will not take"))
                raise
            self.failed(op, e)
            raise
        self._back()
        with self._lock:
            CALLS[op, "retried" if was_down else "remote"] += 1
        return out

    async def async_try_embed(self, x: np.ndarray, *, stop_event: threading.Event | None = None, pre_send=None) -> np.ndarray:
        return await self.async_try_once("embed", x, voiceprint, stop_event=stop_event, pre_send=pre_send)

    async def async_try_music_evidence(
        self, x: np.ndarray, *, stop_event: threading.Event | None = None, pre_send=None
    ) -> tuple[bool, dict | None]:
        return await self.async_try_once("music", x, _music_reply, stop_event=stop_event, pre_send=pre_send)

    def once(self, op: str, x: np.ndarray, parse, timeout: float):
        """One try of at most timeout s, none while the service fails or is unchecked (TimeoutError): for a call that
        must not wait for the service (voice_tools, an agent's). Its failure raises and is no failure of the service
        (failed(): the pipelines' calls would wait out a backoff for it)."""
        if not self.ok or self.down_since is not None:
            raise TimeoutError("infer service down")
        body, kind = self._body(x)
        r = self.http.post(f"{self.url}/{op}", content=body, headers={"Content-Type": kind}, timeout=timeout)
        r.raise_for_status()
        with self._lock:
            CALLS[op, "remote"] += 1
        return parse(r.json())

    def _body(self, x: np.ndarray) -> tuple[bytes, str]:
        """x as the service takes it: int16 as before; float32 as f32le when its /health says it takes that, else
        rounded to int16 (gain.to16; an older service reads any body as int16), warned of once."""
        if x.dtype == np.int16:
            return np.ascontiguousarray(x, "<i2").tobytes(), "application/octet-stream"
        if self.f32:
            return np.ascontiguousarray(x, "<f4").tobytes(), "application/x-f32le"
        if not self.warned:
            self.warned = True
            log.warning("infer service takes no float32 samples (no f32le in its /health): calibrated audio sent as int16")
        from alldayrec import gain
        return gain.to16(x).tobytes(), "application/octet-stream"

    def _back(self):
        with self._lock:
            if self.down_since is not None:
                log.warning("infer service back after %.0f s", time.monotonic() - self.down_since)
            self.down_since, self.next_try, self.wait, self.circuit_until, self._probing = None, 0.0, 0.0, 0.0, False

    def up(self) -> bool:
        """For a caller waiting for the service with no call of its own (the late processor, before it claims a span):
        True unless it is failing or unchecked since start (ok). In fail-fast circuit-breaker mode always returns True
        so late ASR processing never stalls on remote inference outages."""
        if self.fail_fast:
            return True
        if self.ok and self.down_since is None:
            return True
        if time.monotonic() < self.next_try:
            return False
        try:
            self.ok = self.same_models()
        except Exception as e:
            self.failed("health", e)
            return False
        self._back()
        return True

    def embed(self, x: np.ndarray) -> np.ndarray:
        return self._post("embed", x, voiceprint)

    def music_evidence(self, x: np.ndarray) -> tuple[bool, dict | None]:
        return self._post("music", x, _music_reply)

    def music(self, x: np.ndarray) -> bool:
        return self.music_evidence(x)[0]

    def segment(self, x: np.ndarray) -> np.ndarray:
        return self._post("segment", x, frames)

    def scene(self, name: str, x: np.ndarray) -> np.ndarray:
        from alldayrec import sound
        if sound.MODELS[name]["file"] not in (self.need or {}):
            raise ValueError(f"scene model {name} not checked against the service: not in this Remote's (SOUND_MODEL)")
        return self._post(f"scene/{name}", x, sound.parse(name, len(x)))

    def _check_health_payload(self, h: dict) -> bool:
        self.f32 = "f32le" in (h.get("formats") or [])
        if self.need is not None:
            if any((h.get("scene") or {}).get(k) != v for k, v in self.need.items()):
                raise ValueError(f"the service has other scene models ({h.get('scene')}) than this server ({self.need})")
            return True
        if h.get("models") != models() or h.get("dim") != DIM:
            raise ValueError(f"the service has other models ({h.get('models')}, dim {h.get('dim')}) than this server "
                             f"({models()}, dim {DIM})")
        return True

    def same_models(self) -> bool:
        """GET /health with the token; ValueError when its model files or DIM are not this server's."""
        r = self.http.get(f"{self.url}/health")
        r.raise_for_status()
        return self._check_health_payload(r.json())


# Only these original bound methods delegate to the scored path. A bool-only
# replacement, including an override on a subclass, must be used as supplied.
_MUSIC_METHODS = (Local.music, Remote.music)


def load() -> Compute:
    """INFER_URL set: Remote (its models checked once here: a failure is logged, and the calls wait), else Local.
    SystemExit on a setting that cannot work."""
    global REMOTE
    url = os.environ.get("INFER_URL", "")
    if not url:
        return Local()
    if not os.environ.get("INFER_TOKEN"):
        raise SystemExit("INFER_URL needs INFER_TOKEN")
    fail_fast = os.environ.get("INFER_CIRCUIT_BREAKER", "0").strip().lower() in ("1", "true", "yes", "on")
    default_timeout = str(DEFAULT_CIRCUIT_TIMEOUT_S) if fail_fast else "30"
    timeout_s = float(os.environ.get("INFER_TIMEOUT", default_timeout))
    circuit_open_s = float(os.environ.get("INFER_CIRCUIT_OPEN_S", str(DEFAULT_CIRCUIT_OPEN_S)))
    REMOTE = r = Remote(url, os.environ["INFER_TOKEN"], timeout_s, fail_fast=fail_fast, circuit_open_s=circuit_open_s)
    try:
        r.same_models()
    except Exception as e:
        r.ok = False
        r.failed("health", e)
        r.down_since = None  # down once a call fails: a service started after this server, no call yet, is not down
    return r
