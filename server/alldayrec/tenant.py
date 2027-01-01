"""Tenants: each person's own store, recordings and in-memory state, side by side in one process.

The tenant of whatever runs now is in a context variable with no default: a request takes its token's (auth.py's
middleware), a background task its own (run_tenant), a thread the caller's (anyio.to_thread copies the context). Code
running outside any tenant gets a LookupError instead of someone else's data. Everything a tenant has lives on its
Tenant; nothing per person stays in a module.

The tenants are in DATA_DIR/tenants.json, mode 600: it holds every token, and nothing else does (a first start makes one
tenant, create(); server/tenants.sh adds tenants):
    [{"id": "main", "token": "...", "data": "/opt/alldayrec/data", "recordings": "/opt/alldayrec/recordings"}, ...]
A process with one tenant whose token is empty runs without auth, and only on loopback (HOST 127.0.0.1): elsewhere it
won't start. "lang" (optional): the language the models write that tenant's summaries, recaps and answers in, zh or
en; without it UI_LANG, else zh. One set by PUT /api/lang (the 我的 page's switch) is kept in the store and wins.
"sound" (optional, false): true gives its audio scene scores when SOUND_MODEL is set (sounds.py). Its trims wait for
them with SOUND_MODEL set either way (trim.py).
"seg_emb" (optional, false): true keeps the voiceprint the final layer takes of each segment (db seg_emb): of everyone
near the recorder, so off unless the tenant asks for it.
"persona_v2" (optional, false): true makes a person's profile from their own sentences (profiles.evidence_v2), not
from summary points; off, profiles are made as before.
"place" (optional, false): true adds where the recorder probably was to each summary a model call writes, with its
evidence (place.py: one more model call a conversation); off, summaries are as before.
"place_async" (optional, false): run new place analyses after commit in a separate worker. Requires "place".
"place_sensitive" (optional, false): with "place" on, true lets the place be a medical, religious, political, police or
court, rehab or LGBTQ one too (place.py SENSITIVE); off, such a place is never written.
"voice_tools" (optional, false): true lets an agent (MCP, the HTTP API) read any sentence's voiceprint and compare it
with other sentences and the known people's (voice_tools.py): from seg_emb when kept, else from the audio. Off, those
tools are not there. Each its own choice: one keeps everyone's voiceprints, the other lets agents read them.
"memory_capture" (optional, false): extract durable records from summaries, including short conversations, and recall in Ask.
"media_view" (optional, false): true asks the summary for three kinds (summary.MEDIA_SYSTEM, prompt_version 23): media
played aloud, broadcasts (announcements, navigation, prompts, music: broadcast_spans) and live speech (a call on speaker
is live); the conversation page folds each run with its kind and 改回现场, voiceprints learn no line of either, and the
transcripts an agent reads (MCP, 问 AI) mark them. Off, all as before.
"client_perf" (optional, false): true accepts sanitized frontend and WebView profiling events (POST /api/perf/client)
into this tenant's perf_client table and exports aggregated lr_client_* Prometheus metrics. Off, zero client profiling
is collected or accepted.
"curator" (optional, false): true enables the S1 post-summary Curator Agent (curator.py) when summary.py's semantic
sentinel flags detached_spans (4 DB-only read-only tools, atomic wall splits, curated_depth=1 anti-recursion). Off by
default in multi-tenant setups so other tenants remain untouched; a single-tenant setup may also opt in via CURATOR_ENABLED=1.
"episodes" (optional, false): true enables L2 Episode same-session aggregation (episodes.py): lazily groups
same-day, short-gap interrupted/resumed L1 segments after L1 Curator settles, generates a unified summary and
deduplicated todos/decisions, folds member cards on the timeline, and supports lossless reversible unmerge. Off by
default in multi-tenant setups so other tenants remain untouched; a single-tenant setup may also opt in via EPISODES_ENABLED=1.
"todo_gate" (optional, "off"): "off", "shadow", or "on". "shadow" runs L0-final and the 5-dim todo gate on any
un-gated todo IDs after a conversation's summary finishes or regenerates and writes verdicts to todo_gate (keeping
prior verdicts and restored_at intact) without changing the UI or todo_auto; "on" folds gated-out todos on the
conversation page (with restore) and excludes them from /todos, person pages, recaps, todo_auto and agent queries.
Untouched historical conversations are never automatically backfilled on startup.
"""
import contextvars
import hmac
import json
import math
import os
import secrets
import sys
import threading
from collections import Counter
from collections.abc import Callable
from dataclasses import dataclass, field
from functools import cached_property
from pathlib import Path
from typing import TYPE_CHECKING

import anyio

if TYPE_CHECKING:
    from alldayrec.pipeline_state import PipelineState

current: contextvars.ContextVar["Tenant"] = contextvars.ContextVar("tenant")
# tenants.json, the model files (infer.DIR) and a first start's tenant: DATA_DIR, else the user's data dir as platformdirs
# names it (~/.local/share/alldayrec, ~/Library/Application Support/alldayrec). The stdlib: deploy.sh runs this file
# alone, in the instance's venv before it takes the release's packages.
DATA_DIR = Path(os.environ.get("DATA_DIR") or (Path.home() / "Library/Application Support" if sys.platform == "darwin" else
                                               Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share")) / "alldayrec")
FILE = DATA_DIR / "tenants.json"
LANGS = ("zh", "en")
TODO_GATES = ("off", "shadow", "on")
OWNERSHIP_MODES = ("single", "shared", "disabled")
OWNERSHIP_PERMS = ("use", "manage")
BOOL_FLAGS = ("person_evidence", "memory_capture", "sound", "seg_emb", "persona_v2", "place", "place_async", "place_sensitive", "voice_tools", "media_view", "client_perf", "curator", "episodes")
LOOPBACK_HOSTS = ("127.0.0.1", "localhost", "::1")
LOCK = threading.RLock()


@dataclass(frozen=True)
class ChatOptions:
    """Optional transport settings injected by a host for this tenant's configured chat endpoints."""
    endpoints: tuple[str, ...]
    headers: tuple[tuple[str, str], ...] = field(default=(), repr=False)
    attempts: int = 1


@dataclass(eq=False)
class Tenant:
    id: str     # the metrics' instance label, the logs' tag
    token: str  # what its apps and pages send (Bearer or cookie); empty: no auth, loopback only, the only tenant
    data: Path  # live.db, the passes trace, owner-redimnet2.npz, voice clips
    recordings: Path
    lang: str = "zh"  # what the models write in (summary.lang_line); PUT /api/lang's, kept in the store, wins (db.init)
    db: Path = None  # data / live.db unless given (a test's own file)
    sound: bool = False  # tenants.json's "sound": scene scores (sounds.on)
    seg_emb: bool = False  # tenants.json's "seg_emb": each final segment's voiceprint kept (device_pipeline.seg_embs)
    persona_v2: bool = False  # tenants.json's "persona_v2": profiles from the person's own sentences (profiles.evidence_v2)
    place: bool = False  # tenants.json's "place": where the recorder probably was, in each summary (place.py)
    place_sensitive: bool = False  # tenants.json's "place_sensitive": sensitive places written too (place.py)
    voice_tools: bool = False  # tenants.json's "voice_tools": agents may read and compare voiceprints (voice_tools.py)
    media_view: bool = False  # tenants.json's "media_view": media, broadcasts and live speech told apart (summary.MEDIA_SYSTEM)
    client_perf: bool = False  # tenants.json's "client_perf": sanitized web/WebView profiling (perf.ingest_client)
    curator: bool = False  # tenants.json's "curator": S1 post-summary Curator Agent (curator.py)
    episodes: bool = False  # tenants.json's "episodes": L2 Episode same-session aggregation (episodes.py)
    person_evidence: bool = False
    memory_capture: bool = False  # opt-in extraction from closed conversations and recall in built-in Ask
    todo_gate: str = "off"  # tenants.json's "todo_gate": off | shadow | on (todo_gate.py)
    ownership_mode: str = "single"  # single | shared | disabled (recorder_ownership.py)
    ownership_tenant_uid: str | None = None
    ownership_subject_id: str | None = None
    ownership_permissions: tuple[str, ...] | None = None
    # its state in memory: what its pages see and what its pipelines run on
    clients: set = field(default_factory=set)       # its WebSockets
    events: list = field(default_factory=list)      # its system log, the last 300
    devices: dict[str, "PipelineState"] = field(default_factory=dict)
    pipelines: set = field(default_factory=set)     # the devices whose pipeline runs (server.lasting)
    dias: list = field(default_factory=list)        # its pipelines' diarists: a rename teaches them a name
    watch_until: float = 0.0                        # a page of its watches until then: drafts, the live analysis
    wake_at: float = 0.0                            # ... and came to the front then
    live_until: float = 0.0                         # its live page (/live) watches until then: short upload pieces
    glance_until: float = 0.0                       # a phone's lock screen shows its conversations until then: live analysis, sparser
    chunks: dict | None = None                      # its newest upload
    owner: dict | None = None                       # 我's voiceprint picked on its card (selfvoice), for the next conversations
    read_to: dict = field(default_factory=dict)     # audio.stream: per device, the last piece its reader has finished with
    read_done: dict = field(default_factory=dict)   # ... and where all it has finished with ends (unix ms; kv read_end: the piece it is at too)
    gone: set = field(default_factory=set)          # audio.gone: its recordings found missing, each warned of once
    gain_limited: dict = field(default_factory=dict)  # gain.to16: per device, samples into its soft limiter on the way to int16
    gain_untimed: dict = field(default_factory=dict)  # voice_clip: per device, clips of no time served as stored (offset not one value)
    store_calls: dict = field(default_factory=dict)  # store.timed: op -> [calls, {failure kind: n}, seconds] (lr_store_* metrics)
    store_locks: dict = field(default_factory=dict)  # seal.lock: path -> the lock of its one seal or merge at a time
    store_retry: dict = field(default_factory=dict)  # seal.step: path -> (failures, when to try again) of a failed one
    store_prefix: str | None = None                  # store.S3.key: its objects' key prefix (kv s3_prefix), once read
    cold_prefix: str | None = None                   # store_opendal.OpenDALDirStore.key: cold dir prefix (kv cold_prefix)
    tags: dict = field(default_factory=lambda: {"at": 0.0, "counts": {}})
    speakers: dict = field(default_factory=lambda: {"at": 0.0, "groups": None, "vec": {}})
    # Acquire after the SQLite write transaction when both are needed.
    owner_lock: threading.Lock = field(default_factory=threading.Lock)
    voice_cleanup_lock: threading.Lock = field(default_factory=threading.Lock)
    cleanup_generation: int | None = None
    speaker_groups_lock: threading.Lock = field(default_factory=threading.Lock)
    local_terms_lock: threading.Lock = field(default_factory=threading.Lock)
    local_terms: dict = field(default_factory=dict)
    local_terms_until: float = 0.0
    hotwords: dict = field(default_factory=lambda: {"at": 0.0, "words": []})  # db.hotwords, a few seconds old at most
    undo: dict = field(default_factory=dict)        # renames that can be taken back, by undo id (people.keep_undo)
    requests: dict = field(default_factory=dict)    # its HTTP requests this minute by (method, route, status): (ms, bytes) each (perf)
    mcp_gate: threading.Condition = field(default_factory=threading.Condition)  # atomic liveness check + execution leases, in workers
    mcp_active: dict = field(default_factory=dict)  # active calls by link id; concurrent readers share the gate
    summaries: tuple = None                         # (send, receive): its conversations waiting for a summary
    todo_gate_sem: anyio.Semaphore | None = None    # todo_analysis._gate_background: caps concurrent background todo_gate calls
    recap_lock: anyio.Lock | None = None  # serializes scheduled and manual writes within this account
    episode_lock: anyio.Lock | None = None          # episodes.py: serializes L2 Episode evaluation per tenant
    invalidated_episodes: list = field(default_factory=list)  # db.invalidate_episodes_for_convs: pending WS episode_unmerged broadcasts
    late_queued: set[str] = field(default_factory=set)  # dirty late summaries already queued/in flight
    late_pace: list = field(default_factory=list)  # late.processor: (audio ms, wall s) of its last 10 spans done (late_store.pending)
    late_claim: tuple | None = None                # late.processor: (span id, time.time()) of the span it took last
    summary_generations: dict[str, int] = field(default_factory=dict)  # newest queued request per conversation
    voiceprint_wake: anyio.Event = field(default_factory=anyio.Event)  # set when new finalized rows await async voiceprints
    voiceprint_cache: dict = field(default_factory=dict)  # per-device in-memory embeddings for active conversation relabeling
    voiceprint_prune_at: float = 0.0  # monotonic timestamp of last terminal voiceprint_jobs cleanup
    voiceprint_inflight_lock: threading.Lock = field(default_factory=threading.Lock)  # guards voiceprint_inflight across threads
    voiceprint_inflight: list = field(default_factory=list)  # active cancellable async backfill infer scopes by clear generation
    stop_event: threading.Event = field(default_factory=threading.Event)  # set on tenant close/unregister to abort worker threads
    scene_retry: dict = field(default_factory=dict)  # sounds.failed: (device, model) -> [a, b, until ms, tries] of parts that failed
    scene_stats: Counter = field(default_factory=Counter)  # sounds.py: (audio | decode | compute | failed | backlog, model) -> s or n
    client_perf_stats: Counter = field(default_factory=Counter)  # perf.ingest_client: sanitized client profiling counters for metrics()
    tg: "anyio.abc.TaskGroup | None" = None         # its tasks (run_tenant): pipelines, live analyses, loops
    scope: anyio.CancelScope | None = None          # cancelled: the tenant stops, every task of it with it
    started: anyio.Event | None = None              # set once run_tenant enters its task group
    stopped: anyio.Event | None = None              # set once run_tenant exits and releases its tasks
    closed: bool = False                            # set under LOCK when unregistering to reject racing WS accepts
    _start_error: BaseException | None = None       # captured startup failure from run_tenant without crashing lifespan

    chat_options: ChatOptions | None = field(default=None, repr=False)
    processing_policy: Callable[[str], bool] | None = field(default=None, repr=False)
    initial_audio_retention_days: int | None = None
    # Event-loop-only admission and completion counters for a graceful tenant handoff.
    draining: bool = False
    drain_requested: anyio.Event = field(default_factory=anyio.Event, repr=False)
    active_batches: int = 0
    place_async: bool = False
    place_epoch: int | None = field(default=None, init=False)
    profiles_through: dict[str, int] = field(default_factory=dict, init=False, repr=False)
    summary_readers: bool = field(default=False, init=False)
    summary_sends: dict = field(default_factory=dict, init=False, repr=False)

    @cached_property
    def summary_committed(self):
        # deploy.sh executes tenant.py with the previous virtualenv before installing dependencies.
        from blinker import Signal
        return Signal()

    def __post_init__(self):
        self.data, self.recordings = Path(self.data), Path(self.recordings)
        self.db = Path(self.db) if self.db else self.data / "live.db"
        self.summaries = anyio.create_memory_object_stream(math.inf)

    def __repr__(self):
        return f"Tenant({self.id})"  # never the token

    def __del__(self):  # a test's or a script's tenant, gone: its queue with it (an unclosed stream warns)
        for x in self.summaries or ():
            x.close()


_interactive = contextvars.ContextVar("processing_request", default=False)


def processing_allowed_now() -> bool:
    """Synchronous check for a worker already outside the event loop."""
    t = current.get(None)
    check = getattr(t, "processing_policy", None)
    if check is None:
        return True
    try:
        return check(t.id) is True
    except Exception:
        # A temporary policy outage must not submit work or discard queued input.
        return False


async def processing_allowed() -> bool:
    """Optional host admission for new work. Never consulted for historical reads."""
    if getattr(current.get(None), "processing_policy", None) is None:
        return True
    return await anyio.to_thread.run_sync(processing_allowed_now)


def require_processing_now():
    if not processing_allowed_now():
        from fastapi import HTTPException
        raise HTTPException(402, "processing_paused", headers={"Cache-Control": "no-store"})


async def require_processing():
    if getattr(current.get(None), "processing_policy", None) is not None:
        await anyio.to_thread.run_sync(require_processing_now)


async def processing_request():
    """HTTP admission before a handler can enqueue or store input. Recheck at submission."""
    await require_processing()
    previous = _interactive.set(True)
    try:
        yield
    finally:
        _interactive.reset(previous)


class TenantDraining(Exception):
    """A paused submission must give its batch back for handoff."""


async def wait_processing(*, park_on_drain: bool = False):
    """Park idle workers without cancelling siblings. Counted batches must unwind instead."""
    if _interactive.get():
        await require_processing()
        return
    while not await processing_allowed():
        owner = T()
        if not owner.draining:
            with anyio.move_on_after(2):
                await owner.drain_requested.wait()
        if owner.draining:
            if not park_on_drain:
                raise TenantDraining
            break
    if park_on_drain and T().draining:
        await anyio.sleep_forever()


async def retry_when_active(delay: float) -> bool:
    """A voluntary retry must not keep a draining worker or its lock alive."""
    owner = T()
    if owner.draining:
        return False
    if owner.processing_policy is None:
        await anyio.sleep(delay)
        return not owner.draining
    with anyio.move_on_after(delay):
        await owner.drain_requested.wait()
    return not owner.draining


def T() -> Tenant:
    """The tenant of what runs now; LookupError outside any."""
    return current.get()


def enter(t: Tenant) -> Tenant:
    """t is the tenant of the code that runs from here on in this context (and of the tasks and threads it starts)."""
    current.set(t)
    return t


def call(t: Tenant, f, *args):
    """f(*args) as t, here: a global loop's turn for each tenant (metrics)."""
    return contextvars.copy_context().run(lambda: (current.set(t), f(*args))[1])


def load(path: Path = FILE) -> list[Tenant]:
    """The tenants file's tenants: one id and one token each (a token may be empty only for the only tenant)."""
    if not path.is_file():
        raise SystemExit(f"{path}: no tenants file (DATA_DIR; see tenant.py)")
    if sys.platform == "win32":
        if not _private_windows_file(path):
            raise SystemExit(
                f'{path}: restrict the tenants file to the current Windows user. In cmd.exe run '
                f'icacls "{path}" /inheritance:r /grant:r "%USERDOMAIN%\\%USERNAME%:F" '
                'and check the owner and any remaining explicit entries with Windows Security properties.'
            )
    elif path.stat().st_mode & 0o077:
        raise SystemExit(f"{path}: others can read it, and it holds every token: chmod 600")
    expected = 'expected a JSON array of objects with string fields id, token, data, recordings, optional lang (zh or en), memory_capture, sound, seg_emb, persona_v2, place, place_async, place_sensitive, voice_tools, media_view, client_perf, curator, episodes (true or false) and todo_gate (off, shadow or on)'

    def invalid(reason):
        # Never include configuration values or decoder excerpts: they may contain tokens.
        raise SystemExit(f"{path}: {reason}; {expected}") from None

    try:
        text = path.read_text(encoding="utf-8-sig")
    except UnicodeDecodeError:
        invalid("invalid text encoding")
    try:
        config = json.loads(text)
    except json.JSONDecodeError as e:
        invalid(f"invalid JSON at line {e.lineno}, column {e.colno}")
    except (RecursionError, ValueError):
        invalid("JSON exceeds parser limits")
    if not isinstance(config, list):
        invalid("top level must be an array")
    for i, x in enumerate(config, 1):
        if not isinstance(x, dict):
            invalid(f"entry {i} must be an object")
        for key in ("id", "token", "data", "recordings"):
            if key not in x or not isinstance(x[key], str):
                invalid(f"entry {i}: {key} is required and must be a string")
        if x.get("lang") is not None and not isinstance(x["lang"], str):
            invalid(f"entry {i}: lang must be a string or null")
        if (x.get("lang") or os.environ.get("UI_LANG") or "zh") not in LANGS:
            invalid(f"entry {i}: lang (or UI_LANG) must be one of {', '.join(LANGS)}")
        if not isinstance(x.get("sound", False), bool):
            invalid(f"entry {i}: sound must be true or false")
        for key in BOOL_FLAGS:
            if not isinstance(x.get(key, False), bool):
                invalid(f"entry {i}: {key} must be true or false")
        if "todo_gate" in x and (not isinstance(x["todo_gate"], str) or x["todo_gate"] not in TODO_GATES):
            invalid(f"entry {i}: todo_gate must be one of {', '.join(TODO_GATES)}")
        if "ownership_mode" in x and (not isinstance(x["ownership_mode"], str) or x["ownership_mode"] not in OWNERSHIP_MODES):
            invalid(f"entry {i}: ownership_mode must be one of {', '.join(OWNERSHIP_MODES)}")
        for key in ("ownership_tenant_uid", "ownership_subject_id"):
            if x.get(key) is not None and not isinstance(x[key], str):
                invalid(f"entry {i}: {key} must be a string or null")
        if x.get("ownership_permissions") is not None:
            perms = x["ownership_permissions"]
            if not isinstance(perms, list) or not all(isinstance(p, str) and p in OWNERSHIP_PERMS for p in perms):
                invalid(f"entry {i}: ownership_permissions must be an array of {', '.join(OWNERSHIP_PERMS)}")
    ts = [Tenant(x["id"], x["token"], x["data"], x["recordings"], x.get("lang") or os.environ.get("UI_LANG") or "zh",
                 **{k: x.get(k, False) for k in BOOL_FLAGS},
                 todo_gate=x.get("todo_gate", "off"),
                 ownership_mode=x.get("ownership_mode", "single"),
                 ownership_tenant_uid=x.get("ownership_tenant_uid"),
                 ownership_subject_id=x.get("ownership_subject_id"),
                 ownership_permissions=tuple(x["ownership_permissions"]) if x.get("ownership_permissions") is not None else None)
          for x in config]
    each = [[getattr(t, k) for t in ts] for k in ("id", "token", "data", "recordings")]  # two sharing a store would see each other's
    if not ts or any(len(set(x)) < len(x) for x in each) or (len(ts) > 1 and not all(each[1])):
        raise SystemExit(f"{path}: at least one tenant, ids, tokens and dirs one each, and every tenant a token when there are several")
    if not ts[0].token and (host := os.environ.get("HOST", "127.0.0.1")) not in ("127.0.0.1", "localhost", "::1"):
        raise SystemExit(f"{path}: no token, and HOST={host} lets other machines in: give the tenant a token (openssl rand -hex 16)")
    return ts


def _windows_user():
    import win32api
    import win32con
    import win32security as security

    process = security.OpenProcessToken(win32api.GetCurrentProcess(), win32con.TOKEN_QUERY)
    try:
        return security.GetTokenInformation(process, security.TokenUser)[0]
    finally:
        process.Close()


def _private_windows_file(path, handle=None):
    import win32security as security

    user = _windows_user()
    flags = security.OWNER_SECURITY_INFORMATION | security.DACL_SECURITY_INFORMATION
    info = (security.GetFileSecurity(str(path), flags) if handle is None else
            security.GetSecurityInfo(handle, security.SE_FILE_OBJECT, flags))
    acl = info.GetSecurityDescriptorDacl()
    if info.GetSecurityDescriptorOwner() != user or acl is None or not acl.GetAceCount():
        return False
    # Fail closed for unknown ACE types, including grants to groups.
    for i in range(acl.GetAceCount()):
        ace = acl.GetAce(i)
        if ace[0][0] != security.ACCESS_ALLOWED_ACE_TYPE or ace[-1] != user:
            return False
    return True


def _create_windows_file(path, data):
    import pywintypes
    import win32con
    import win32file
    import win32security as security

    # Set an owner-only, protected DACL at creation, before writing any credentials.
    sid = security.ConvertSidToStringSid(_windows_user())
    attrs = pywintypes.SECURITY_ATTRIBUTES()
    attrs.bInheritHandle = False
    attrs.SECURITY_DESCRIPTOR = security.ConvertStringSecurityDescriptorToSecurityDescriptor(
        f"O:{sid}D:P(A;;FA;;;{sid})", security.SDDL_REVISION_1)
    handle = win32file.CreateFile(str(path), win32con.GENERIC_WRITE, 0, attrs, win32con.CREATE_NEW,
                                  win32con.FILE_ATTRIBUTE_NORMAL, None)
    try:
        if not _private_windows_file(path, handle):
            raise PermissionError("Cannot protect tenants file on this volume")
        win32file.WriteFile(handle, data.encode("utf-8"))
    finally:
        handle.Close()


def create(path: Path = FILE) -> str:
    """A first start's tenants file: one tenant, main, with a random token and its store beside the file (as
    tenants.sh add makes one). Returns the token."""
    t = {"id": "main", "token": secrets.token_urlsafe(24), "data": str(path.parent / "main"), "recordings": str(path.parent / "main/recordings")}
    path.parent.mkdir(parents=True, exist_ok=True)
    data = json.dumps([t], indent=1) + "\n"
    if sys.platform == "win32":
        _create_windows_file(path, data)
    else:
        with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w", encoding="utf-8") as f:
            f.write(data)
    return t["token"]


def snapshot(ts: list[Tenant]) -> tuple[Tenant, ...]:
    """Thread-safe immutable snapshot of the registered tenants."""
    with LOCK:
        return tuple(ts)


def by_id(ts: list[Tenant], tenant_id: str | None) -> Tenant | None:
    """The tenant with this id, or None."""
    if not tenant_id:
        return None
    return next((t for t in snapshot(ts) if t.id == tenant_id), None)


def by_token(ts: list[Tenant], token: str | None) -> Tenant | None:
    """The tenant this token is; the only one when it has none (no auth)."""
    snap = snapshot(ts)
    if len(snap) == 1 and not snap[0].token:
        return snap[0]
    return next((t for t in snap if token and hmac.compare_digest(token, t.token)), None)


def from_config(cfg: dict | Tenant, *, default_lang: str | None = None) -> Tenant:
    """Validate and build a Tenant from a config mapping or return an existing Tenant.

    When a mapping omits ``token`` (or sets it to None), a random high-entropy token is generated so
    dynamically provisioned tenants never accidentally trigger single-tenant no-auth mode.
    """
    if isinstance(cfg, Tenant):
        return cfg
    if not isinstance(cfg, dict):
        raise ValueError("tenant configuration must be a mapping or Tenant")
    tid = cfg.get("id")
    if not isinstance(tid, str) or not tid.strip():
        raise ValueError("tenant id is required and must be a non-empty string")
    if "token" not in cfg or cfg["token"] is None:
        tok = secrets.token_urlsafe(24)
    elif isinstance(cfg["token"], str):
        tok = cfg["token"]
    else:
        raise ValueError("tenant token must be a string")
    data = cfg.get("data")
    recordings = cfg.get("recordings")
    if not isinstance(data, (str, Path)) or not str(data):
        raise ValueError("tenant data path is required")
    if not isinstance(recordings, (str, Path)) or not str(recordings):
        raise ValueError("tenant recordings path is required")
    raw_lang = cfg.get("lang")
    if raw_lang is not None and not isinstance(raw_lang, str):
        raise ValueError("tenant lang must be a string or null")
    lang = raw_lang or default_lang or os.environ.get("UI_LANG") or "zh"
    if lang not in LANGS:
        raise ValueError(f"tenant lang must be one of {', '.join(LANGS)}")
    flags = {}
    for key in BOOL_FLAGS:
        val = cfg.get(key, False)
        if not isinstance(val, bool):
            raise ValueError(f"tenant {key} must be a boolean")
        flags[key] = val
    todo_gate = cfg.get("todo_gate", "off")
    if not isinstance(todo_gate, str) or todo_gate not in TODO_GATES:
        raise ValueError(f"tenant todo_gate must be one of {', '.join(TODO_GATES)}")
    ownership_mode = cfg.get("ownership_mode", "single")
    if not isinstance(ownership_mode, str) or ownership_mode not in OWNERSHIP_MODES:
        raise ValueError(f"tenant ownership_mode must be one of {', '.join(OWNERSHIP_MODES)}")
    ownership_tenant_uid = cfg.get("ownership_tenant_uid")
    if ownership_tenant_uid is not None and not isinstance(ownership_tenant_uid, str):
        raise ValueError("tenant ownership_tenant_uid must be a string or null")
    ownership_subject_id = cfg.get("ownership_subject_id")
    if ownership_subject_id is not None and not isinstance(ownership_subject_id, str):
        raise ValueError("tenant ownership_subject_id must be a string or null")
    raw_perms = cfg.get("ownership_permissions")
    if raw_perms is not None:
        if not isinstance(raw_perms, (list, tuple)) or not all(isinstance(p, str) and p in OWNERSHIP_PERMS for p in raw_perms):
            raise ValueError(f"tenant ownership_permissions must be a sequence of {', '.join(OWNERSHIP_PERMS)}")
        ownership_permissions = tuple(raw_perms)
    else:
        ownership_permissions = None
    db_path = cfg.get("db")
    if db_path is not None and not isinstance(db_path, (str, Path)):
        raise ValueError("tenant db path must be a path or null")
    policy = cfg.get("processing_policy")
    if policy is not None and not callable(policy):
        raise ValueError("tenant processing_policy must be callable")
    return Tenant(
        id=tid,
        processing_policy=policy,
        initial_audio_retention_days=cfg.get("initial_audio_retention_days"),
        token=tok,
        data=Path(data),
        recordings=Path(recordings),
        lang=lang,
        db=Path(db_path) if db_path is not None else None,
        todo_gate=todo_gate,
        ownership_mode=ownership_mode,
        ownership_tenant_uid=ownership_tenant_uid,
        ownership_subject_id=ownership_subject_id,
        ownership_permissions=ownership_permissions,
        chat_options=cfg.get("chat_options") if isinstance(cfg.get("chat_options"), ChatOptions) else None,
        **flags,
    )


def validate_addition(existing: list[Tenant], candidate: Tenant) -> None:
    """Validate that candidate can safely coexist with existing tenants without leaking tokens."""
    if not candidate.id or not candidate.id.strip():
        raise ValueError("tenant id must be non-empty")
    with LOCK:
        snap = tuple(existing)
    if not candidate.token:
        if snap:
            raise ValueError("empty token is only allowed when it is the sole tenant")
        host = os.environ.get("HOST", "127.0.0.1")
        if host not in LOOPBACK_HOSTS:
            raise ValueError(f"empty token is forbidden on non-loopback HOST={host}")
    cand_data = candidate.data.resolve()
    cand_rec = candidate.recordings.resolve()
    cand_db = candidate.db.resolve()
    for t in snap:
        if t.id == candidate.id:
            raise ValueError(f"tenant id already registered: {candidate.id}")
        if not t.token:
            raise ValueError("cannot add another tenant beside an unauthenticated single tenant")
        if candidate.token and t.token and hmac.compare_digest(candidate.token, t.token):
            raise ValueError("tenant token collides with an existing tenant")
        if t.data.resolve() == cand_data:
            raise ValueError(f"tenant data directory already in use: {candidate.id}")
        if t.recordings.resolve() == cand_rec:
            raise ValueError(f"tenant recordings directory already in use: {candidate.id}")
        if t.db.resolve() == cand_db:
            raise ValueError(f"tenant db path already in use: {candidate.id}")


def register(ts: list[Tenant], tenant_cfg: dict | Tenant) -> Tenant:
    """Thread-safely validate and append a tenant to ``ts``."""
    t = from_config(tenant_cfg)
    with LOCK:
        validate_addition(ts, t)
        ts.append(t)
    return t


def unregister(ts: list[Tenant], tenant_id: str) -> Tenant | None:
    """Thread-safely remove and return the tenant with ``tenant_id`` from ``ts``, or None if absent."""
    with LOCK:
        for i, t in enumerate(ts):
            if t.id == tenant_id:
                return ts.pop(i)
    return None
