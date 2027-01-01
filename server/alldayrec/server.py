"""Live transcript of the phone's recording.

    alldayrec [--port 8770]            installed (pip install alldayrec, uvx alldayrec)
    alldayrec --infer [--port 8771]    the inference service instead (infer_server.py, for INFER_URL)
    set -a; . ../.env; set +a; uv run alldayrec [--port 8770]       in server/ of a checkout
(variables: .env.example; tenants: DATA_DIR/tenants.json, tenant.py, one made at the first start)

Takes the audio pieces the app and the /record page upload, keeps them on disk as a queue and feeds them in time
order (only as fast as finalization keeps up), finds speech with FireRed Stream-VAD and transcribes in two layers:
final pieces of up to CHUNK_S cut in pauses (sentences, conversations, summaries), and while a page watches, drafts at
each pause for the minutes not final yet; all state is in data/live.db.
"""
import argparse
import contextlib
import functools
import logging
import importlib.util
import os
import shutil
import subprocess
import threading
from pathlib import Path

# numpy's OpenBLAS starts a thread per CPU when it loads (31 on the test box): audio.health() on every upload
# woke them to spin in sched_yield, 63 % of the server's CPU over 74.7 h; with 1 its 60 pieces took 0.15 s sys, not
# ~150 s, and less wall time. Set before the first import that loads numpy (all below); .env still overrides it.
os.environ.setdefault("OPENBLAS_NUM_THREADS", "1")

import anyio
import anyio.from_thread
import anyio.lowlevel
import anyio.to_thread
from fastapi import FastAPI
from alldayrec import time_protocol
from fastapi.responses import JSONResponse, PlainTextResponse, Response
from starlette.requests import ClientDisconnect

from alldayrec import addresses
from alldayrec import asr
from alldayrec import audio
from alldayrec import auth
from alldayrec import compute
from alldayrec import core
from alldayrec import db
from alldayrec import discovery
from alldayrec import firmware
from alldayrec import infer
from alldayrec import local_asr
from alldayrec import nemotron
from alldayrec import monitor
from alldayrec import music
from alldayrec import pairing
from alldayrec import perf
from alldayrec import place_jobs
from alldayrec import quality
from alldayrec import recorder_ownership
from alldayrec import retention
from alldayrec import routes_api
from alldayrec import routes_audio
from alldayrec import routes_memory
from alldayrec import routes_pages
from alldayrec import routes_people
from alldayrec import routes_sentences
from alldayrec import routes_speakers
from alldayrec import routes_upload
from alldayrec import routes_voices
from alldayrec import seal
from alldayrec import search_index
from alldayrec import setup
from alldayrec import sound_events
from alldayrec import sounds
from alldayrec import store
from alldayrec import tenant
from alldayrec import threads
from alldayrec import transcript
from alldayrec import voiceprint_backfill
from alldayrec import voiceprints
from alldayrec import ws
from alldayrec.core import state
from alldayrec.device_pipeline import pipeline
from alldayrec.monitor import balance_loop, loop_stalls, metrics_loop, status_loop
from alldayrec.routes_voices import voices_loop
from alldayrec.recap_schedule import RECAP_AT, recap_loop
from alldayrec.summaries import summary_worker
from alldayrec.todo_analysis import age_out_loop
from alldayrec.late import processor as late_processor
from alldayrec.tenant import T

HERE = Path(__file__).resolve().parent

log = logging.getLogger("live")


class _TenantRuntime:
    """Process-wide handles for hot-mounting/unmounting tenants while lifespan is active."""

    def __init__(self):
        self._lock = threading.RLock()
        self.tg: anyio.abc.TaskGroup | None = None
        self.portal: anyio.from_thread.BlockingPortal | None = None
        self.async_lock: anyio.Lock | None = None
        self._fallback_token: object | None = None
        self._fallback_lock: anyio.Lock | None = None

    def start(self, tg: anyio.abc.TaskGroup, portal: anyio.from_thread.BlockingPortal) -> None:
        with self._lock:
            self.tg = tg
            self.portal = portal
            self.async_lock = anyio.Lock()

    def stop(self) -> None:
        with self._lock:
            self.tg = None
            self.portal = None
            self.async_lock = None

    def snapshot(self) -> tuple[anyio.abc.TaskGroup | None, anyio.from_thread.BlockingPortal | None, anyio.Lock | None]:
        with self._lock:
            return self.tg, self.portal, self.async_lock

    def get_async_lock(self) -> anyio.Lock:
        """Return an anyio.Lock bound to the active lifespan or current event loop."""
        with self._lock:
            if self.async_lock is not None:
                return self.async_lock
            token = anyio.lowlevel.current_token()
            if self._fallback_token is not token or self._fallback_lock is None:
                self._fallback_token = token
                self._fallback_lock = anyio.Lock()
            return self._fallback_lock


_runtime = _TenantRuntime()


def _close_tenant_db(t: tenant.Tenant) -> None:
    """Close this thread's cached SQLite connection for ``t.db``, checkpointing WAL and invalidating cross-thread caches."""
    db.checkpoint_and_close(t)
    try:
        db.invalidate_path(t.db)
    except Exception:
        log.warning("db.invalidate_path failed for tenant %s", t.id, exc_info=True)


def _init_tenant_store(t: tenant.Tenant) -> None:
    t.data.mkdir(parents=True, exist_ok=True)
    t.recordings.mkdir(parents=True, exist_ok=True)
    tenant.call(t, db.init)


def _clear_tenant_memory(t: tenant.Tenant) -> None:
    if t.summaries:
        for stream in t.summaries:
            try:
                stream.close()
            except Exception:
                pass
        t.summaries = None
    t.clients.clear()
    t.events.clear()
    t.undo.clear()
    t.devices.clear()
    t.pipelines.clear()
    t.dias.clear()
    t.voiceprint_cache.clear()


async def register_tenant(tenant_cfg: dict | tenant.Tenant, *, start_tasks: bool = True) -> tenant.Tenant:
    """Thread- and coroutine-safely hot-mount a tenant at runtime without restarting the server.

    Validates uniqueness, creates data/recordings directories, initializes the tenant's SQLite store,
    publishes it into ``core.TENANTS``, and (when the server lifespan is running) starts its background
    task group before returning. Rolls back cleanly on startup failure or task cancellation.
    """
    t = tenant.from_config(tenant_cfg)
    async with _runtime.get_async_lock():
        with tenant.LOCK:
            tenant.validate_addition(core.TENANTS, t)
        await anyio.to_thread.run_sync(_init_tenant_store, t, limiter=threads.DB)
        with tenant.LOCK:
            tenant.validate_addition(core.TENANTS, t)
            core.TENANTS.append(t)
        tg, _, _ = _runtime.snapshot()
        if start_tasks and tg is not None:
            t.started = anyio.Event()
            t.stopped = anyio.Event()
            t._start_error = None
            try:
                await anyio.lowlevel.checkpoint_if_cancelled()
                tg.start_soon(run_tenant, t, name=f"tenant:{t.id}")
                await t.started.wait()
                await anyio.lowlevel.checkpoint_if_cancelled()
                if t._start_error is not None:
                    raise t._start_error
            except BaseException:
                with anyio.CancelScope(shield=True):
                    with tenant.LOCK:
                        t.closed = True
                        t.stop_event.set()
                        tenant.unregister(core.TENANTS, t.id)
                    if t.scope is not None:
                        t.scope.cancel()
                    if t.stopped is not None:
                        with anyio.move_on_after(5.0):
                            await t.stopped.wait()
                    await anyio.to_thread.run_sync(_close_tenant_db, t, limiter=threads.DB)
                    _close_tenant_db(t)
                    _clear_tenant_memory(t)
                raise
    log.info("registered tenant dynamically: %s", t.id)
    return t


async def unregister_tenant(tenant_id: str, *, timeout: float = 5.0) -> tenant.Tenant | None:
    """Thread- and coroutine-safely hot-unmount a tenant at runtime without restarting the server.

    Marks the tenant closed and removes it from ``core.TENANTS`` under ``tenant.LOCK`` so no new
    requests or racing WebSockets can attach, cancels its task group, closes active WebSockets, waits
    for background tasks to finish, closes SQLite handles and streams, and clears in-memory state.
    Idempotent: returns None if ``tenant_id`` is not registered.
    """
    async with _runtime.get_async_lock():
        with tenant.LOCK:
            t = tenant.unregister(core.TENANTS, tenant_id)
            if t is None:
                return None
            t.closed = True
            t.stop_event.set()
            active_clients = list(t.clients)
            t.clients.clear()
        if t.scope is not None:
            t.scope.cancel()
        for client_ws in active_clients:
            try:
                await client_ws.close(code=4401)
            except Exception:
                pass
        stopped_cleanly = True
        if t.stopped is not None:
            with anyio.move_on_after(timeout) as cs:
                await t.stopped.wait()
            if cs.cancelled_caught and not t.stopped.is_set():
                stopped_cleanly = False
                log.warning(
                    "unregister_tenant(%s): timed out waiting %.1fs for tenant tasks to stop; deferring teardown",
                    tenant_id, timeout,
                )
        if not stopped_cleanly:
            raise TimeoutError(
                f"unregister_tenant({tenant_id}): timed out waiting {timeout:.1f}s for tenant tasks to stop"
            )
        await anyio.to_thread.run_sync(_close_tenant_db, t, limiter=threads.DB)
        _close_tenant_db(t)
        _clear_tenant_memory(t)
    log.info("unregistered tenant dynamically: %s", tenant_id)
    return t


def register_tenant_sync(tenant_cfg: dict | tenant.Tenant, *, start_tasks: bool = True) -> tenant.Tenant:
    """Synchronous / cross-thread wrapper for ``register_tenant``."""
    _, portal, _ = _runtime.snapshot()
    if portal is not None:
        return portal.call(functools.partial(register_tenant, tenant_cfg, start_tasks=start_tasks))
    t = tenant.from_config(tenant_cfg)
    with tenant.LOCK:
        tenant.validate_addition(core.TENANTS, t)
        _init_tenant_store(t)
        core.TENANTS.append(t)
    log.info("registered tenant synchronously: %s", t.id)
    return t


def unregister_tenant_sync(tenant_id: str, *, timeout: float = 5.0) -> tenant.Tenant | None:
    """Synchronous / cross-thread wrapper for ``unregister_tenant``."""
    _, portal, _ = _runtime.snapshot()
    if portal is not None:
        return portal.call(functools.partial(unregister_tenant, tenant_id, timeout=timeout))
    with tenant.LOCK:
        t = tenant.unregister(core.TENANTS, tenant_id)
        if t is None:
            return None
        t.closed = True
        t.stop_event.set()
        if t.scope is not None:
            t.scope.cancel()
        _close_tenant_db(t)
        _clear_tenant_memory(t)
    log.info("unregistered tenant synchronously: %s", tenant_id)
    return t


@contextlib.asynccontextmanager
async def lifespan(app):
    """The process's tasks (the metrics, the balance) and each tenant's (run_tenant), until the server stops: then all
    of them are cancelled."""
    try:
        async with anyio.from_thread.BlockingPortal() as portal:
            async with anyio.create_task_group() as tg:
                _runtime.start(tg, portal)
                try:
                    tg.start_soon(supervised, "metrics", metrics_loop, name="metrics")
                    if os.environ.get("STEPFUN_API_KEY") and not auth.hide_operator_diagnostics():
                        tg.start_soon(supervised, "balance", balance_loop, name="balance")
                    if monitor.LOOP_STALL_MS > 0:
                        tg.start_soon(supervised, "stalls", loop_stalls, name="stalls")
                    if pair := getattr(app.state, "pairing", None):
                        tg.start_soon(discovery.advertise, pair.server_id, pair.host, pair.port)
                    initial = tenant.snapshot(core.TENANTS)
                    for t in initial:
                        t.started, t.stopped = anyio.Event(), anyio.Event()
                        tg.start_soon(run_tenant, t, name=f"tenant:{t.id}")
                    # Offline maintenance may already own the media lock. Never
                    # advertise readiness for a tenant whose workers failed to start.
                    for t in initial:
                        await t.started.wait()
                        if t._start_error is not None:
                            raise t._start_error
                        if t.stopped.is_set():
                            raise RuntimeError(f"tenant {t.id} stopped during startup")
                    yield
                finally:
                    _runtime.stop()
                    compute.STOP.set()  # the calls waiting for the infer service (in threads, which a cancel waits for) end
                    tg.cancel_scope.cancel()
    except* compute.Stopping:
        pass
    finally:
        _runtime.stop()
        compute.STOP.clear()


app = FastAPI(lifespan=lifespan)
app.include_router(firmware.router)  # the recorders' firmware packages (firmware.DIR: the first tenant's, set by main)
app.include_router(addresses.router)  # GET /api/addresses: where phones reach this server (the 连接手机 page)


async def run_tenant(t: tenant.Tenant):
    """A tenant's loops, each started again after a failure; the tenant's pipelines and live analyses run in its task
    group too, so cancelling t.scope stops all of it."""
    tenant.enter(t)
    if t.stopped is None:
        t.stopped = anyio.Event()
    t._start_error = None
    started_ok = False
    try:
        try:
            with tenant.LOCK:
                if t.closed:
                    return
            t.recordings.mkdir(parents=True, exist_ok=True)
            with store.media_lock(), anyio.CancelScope() as t.scope, place_jobs.subscribe() as run_place:
                with tenant.LOCK:
                    if t.closed:
                        return
                async with anyio.create_task_group() as t.tg:
                    for name, fn in (("pipeline", pipelines), ("voiceprint_backfill", voiceprint_backfill.loop),
                                     ("status", status_loop), ("summary", summary_worker), ("voices", voices_loop), ("late", late_processor),
                                     ("retention", retention.loop), ("todo_age_out", age_out_loop),
                                     *((("recap", recap_loop),) if RECAP_AT else ()), *((("store", seal.loop),) if seal.on() else ()),
                                     *((("sound", sounds.loop),) if sounds.on() else ()), *((("quality", quality.loop),) if quality.ON else ())):
                        t.tg.start_soon(supervised, name, fn, name=f"{name}:{t.id}")
                    if run_place is not None:
                        t.tg.start_soon(supervised, "place", run_place, name=f"place:{t.id}")
                    t.tg.start_soon(search_index.backfill_loop, name=f"fts:{t.id}")
                    started_ok = True
                    if t.started is not None:
                        t.started.set()
        except* compute.TenantStopping:
            pass
        except* compute.Stopping:
            if not (t.closed or t.stop_event.is_set()) or compute.STOP.is_set():
                raise
    except Exception as exc:
        if not started_ok:
            t._start_error = exc
        log.exception("tenant %s runtime ended with error", t.id)
    finally:
        t.tg = None
        t.scope = None
        if t.started is not None:
            t.started.set()
        if t.closed:
            _close_tenant_db(t)
            _clear_tenant_memory(t)
        t.stopped.set()


async def supervised(name: str, fn):
    """fn for good: one that ends (a bug, a returned loop) is logged and started again RESTART_S later, without the
    tasks beside it (a TaskGroup would otherwise cancel them all)."""
    while True:
        try:
            await fn()
            log.error("task %s ended: returned", name)
        except compute.TenantStopping:
            return
        except compute.Stopping:
            cur = tenant.current.get(None)
            if cur is not None and (cur.closed or cur.stop_event.is_set()) and not compute.STOP.is_set():
                return
            raise
        except Exception as e:
            log.exception("task %s ended: %r", name, threads.first(e))
        await anyio.sleep(RESTART_S)


async def pipelines():
    """One pipeline per device with audio after its finalized time: a phone sending last night's backlog while an
    iPhone records today is transcribed on its own timeline. A device's pipeline lives on once started, in the
    tenant's task group."""
    while True:
        for d in await anyio.to_thread.run_sync(audio.pending, set(T().pipelines), limiter=threads.DB):
            T().pipelines.add(d)
            T().tg.start_soon(lasting, d, name=f"pipeline:{d}")
        await anyio.sleep(5)


RESTART_S = 60  # a device's pipeline that failed starts again this much later


async def lasting(device: str):
    """The device's pipeline for good: one that fails (a bug, a missing file) starts again RESTART_S later from the
    finalized time, as after a server restart (10-09: a new instance's first device stayed untranscribed until one)."""
    while True:
        log.info("pipeline for %s from %s", device, db.kv(f"finalized_to:{device}"))
        try:
            await pipeline(device)
        except Exception as e:
            log.exception("pipeline %s ended", device)
            ws.note(f"{device} 的处理任务退出：{threads.first(e)!r}"[:140] + f"，{RESTART_S} s 后重来", "error")
        await anyio.sleep(RESTART_S)


@app.exception_handler(Exception)
async def server_error(request, exc):
    # ServerErrorMiddleware is outside auth.Tenants, including its send wrapper.
    return PlainTextResponse("Internal Server Error", status_code=500, headers={"Cache-Control": "no-store"})


@app.exception_handler(ClientDisconnect)
async def client_gone(request, exc):
    # a body cut short (/api/chunks, /api/firmware, /api/ask/voice...): nothing reaches the client, which sends it again
    log.info("%s %s: the client went away before its request was in", request.method, request.url.path)
    return Response(status_code=499)


@app.exception_handler(audio.DecoderTerminated)
async def decoder_stopped(request, exc):
    # the decoder got a signal (a service stop): an upload kept nothing and its client sends it again
    device = request.query_params.get("device")
    log.warning("%s %s%s: %s; answered 503", request.method, request.url.path, f" ({device})" if device else "", exc)
    return JSONResponse({"detail": "Audio decoding was stopped; try again"}, status_code=503)


app.add_middleware(perf.Requests)  # inside Tenants (added after it): each request's tenant is known
app.add_middleware(auth.Tenants)
# the routers in this order: the routes match as they did when they were all in this file (test_routes_snapshot.py)
app.include_router(routes_pages.router)
app.include_router(routes_upload.router, **time_protocol.options())
app.include_router(routes_api.router, **time_protocol.options())
app.include_router(routes_people.router, **time_protocol.options())
app.include_router(routes_memory.router, **time_protocol.options())
app.include_router(routes_speakers.router, **time_protocol.options())
app.include_router(routes_voices.router, **time_protocol.options())
app.include_router(routes_audio.router, **time_protocol.options())
app.include_router(routes_sentences.router, **time_protocol.options())
app.include_router(ws.router)
app.include_router(pairing.router)
app.include_router(recorder_ownership.router)


class TenantTag(logging.Filter):
    """%(tenant)s: "[<id>] " of the tenant a line is about when the process has several, else nothing (one tenant's
    log reads as before)."""

    def filter(self, record):
        t = tenant.current.get(None)
        record.tenant = f"[{t.id}] " if t and len(core.TENANTS) > 1 else ""
        return True


def main():
    ap = argparse.ArgumentParser(prog="alldayrec")
    ap.add_argument("--port", type=int, default=int(os.environ.get("PORT", "8770")))
    ap.add_argument("--infer", action="store_true", help="start the inference service instead (for INFER_URL: "
                    "INFER_TOKEN, INFER_HOST, INFER_PORT; --port is then its own)")  # never set here: __main__ takes it
    args = ap.parse_args()
    missing = []
    engines = {e for e in (asr.ENGINE, asr.DRAFT_ENGINE, asr.ENGINE_FALLBACK) if e}
    if engines - asr.PROVIDERS.keys() - {"qwen-stream"} or "qwen-stream" in (asr.ENGINE, asr.ENGINE_FALLBACK):
        raise SystemExit(f"ENGINE, DRAFT_ENGINE, ENGINE_FALLBACK must be one of {', '.join(asr.PROVIDERS)} (DRAFT_ENGINE also qwen-stream), "
                         f"not {', '.join(engines - asr.PROVIDERS.keys())}")
    desktop = setup.configure(args.port, engines)
    if "volc" in engines and not os.environ.get("VOLC_ASR_KEY"):
        missing.append("VOLC_ASR_KEY")
    if engines & {"stepfun", "stepfun-sse"} and not os.environ.get("STEPFUN_API_KEY"):
        missing.append("STEPFUN_API_KEY")
    if engines & {"qwen", "qwen-stream"} and not os.environ.get("DASHSCOPE_API_KEY"):
        missing.append("DASHSCOPE_API_KEY")
    if "assemblyai" in engines and not os.environ.get("ASSEMBLYAI_API_KEY", "").strip():
        missing.append("ASSEMBLYAI_API_KEY")
    if file := engines & {"stepfun", "stepfun-file"}:  # diarize(): your own upload bridge and file-mode ASR service
        missing += [f"{k} (for {', '.join(sorted(file))})" for k in
                    ("ASR_UPLOAD_BRIDGE_URL", "ASR_UPLOAD_BRIDGE_TOKEN", "ASR_SERVICE_URL", "ASR_SERVICE_BASIC_AUTH") if not os.environ.get(k)]
    missing += [k for k in ("LLM_BASE_URL", "LLM_API_KEY", "LLM_MODEL") if not os.environ.get(k)]
    if missing:
        raise SystemExit(f"not set: {', '.join(missing)} (see .env.example)")
    if "local" in engines and not importlib.util.find_spec("sherpa_onnx"):
        raise SystemExit(local_asr.NEEDS)
    store.check()
    if not shutil.which("ffmpeg"):  # every upload is decoded with it (audio.py)
        raise SystemExit("ffmpeg is not on PATH: brew install ffmpeg (macOS), sudo apt install ffmpeg (Debian, Ubuntu), or add ffmpeg.exe to PATH (Windows)")
    h = logging.StreamHandler()
    h.addFilter(TenantTag())
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(tenant)s%(message)s", handlers=[h])
    sounds.check()  # SOUND_MODEL's names, and its SOUND_SINCE
    sound_events.check()  # SOUND_EVENTS_MODEL one of them
    skip = compute.served()  # INFER_URL: the voiceprint, music, speaker-change and scene models are the service's, never here
    infer.fetch(skip=skip)  # a first start: the missing model files, downloaded
    infer.check(skip=skip)  # every model file there and the pinned one, before anything starts
    log.info("models ok: %d files in %s", len(set(infer.MODELS) - skip - infer.unused()), infer.DIR)
    # before the event loop: building the session keeps the GIL ~0.3 s, which in a thread held up the loop at each start
    c = compute.load()  # in this process, or the inference service (alldayrec --infer) at INFER_URL
    state["embed"] = c.embed
    state["music"] = c.music if music.ON else None
    state["turns"] = functools.partial(transcript.turns, segment=c.segment) if transcript.SPLIT_TURNS else None
    state["diarize"] = nemotron.load(c.segment)
    if not tenant.FILE.exists():
        token = tenant.create()
        log.info("first start: %s made, one tenant; on this machine open http://127.0.0.1:%d/connect?token=%s",
                 tenant.FILE, args.port, token)
    core.TENANTS[:] = tenant.load()
    core.log_diarization()
    for t in core.TENANTS:
        tenant.call(t, db.init)
    firmware.DIR = core.TENANTS[0].data / "firmware"  # every tenant's: the first one's
    commit = HERE / "COMMIT"  # written by deploy.sh, the Docker build and the PyPI release: no git checkout there
    state["commit"] = commit.read_text().strip() if commit.exists() else ""
    if not state["commit"] and (git := shutil.which("git")):
        state["commit"] = subprocess.run([git, "-C", str(HERE), "rev-parse", "--short", "HEAD"], capture_output=True,
                                         text=True, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0)).stdout.strip()
    log.info("tenants: %s", ", ".join(t.id for t in core.TENANTS))
    host = os.getenv("HOST", setup.LOCAL)
    pair = os.getenv("PAIRING_ENABLED", "1" if desktop else "0") == "1"
    app.state.recorder_ownership_db = (
        Path(os.environ["RECORDER_OWNERSHIP_DB"])
        if os.environ.get("RECORDER_OWNERSHIP_DB")
        else tenant.DATA_DIR / "recorder_ownership.db"
    )
    app.state.pairing = None
    if pair and host not in tenant.LOOPBACK_HOSTS and auth.get_provider() is None:
        try:
            app.state.pairing = pairing.Pairing(discovery.identity(), host, args.port)
        except (OSError, ValueError):
            log.warning("Cannot read or create server_id; discovery and direct pairing disabled")
    log.info("ready on %s:%d", host, args.port)

    import uvicorn
    # a page's WebSocket would hold a stop for good: 5 s, then the lifespan cancels every task (pipelines resume from
    # their finalized time on the next start)
    uvicorn.run(app, host=host, port=args.port, log_level="warning", access_log=False,
                proxy_headers=app.state.pairing is None,
                timeout_graceful_shutdown=5)


if __name__ == "__main__":
    main()
