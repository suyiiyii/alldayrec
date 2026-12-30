"""Background asynchronous voiceprint backfill for fast-finalized sentences.

Finalization in `device_pipeline.py` commits ASR text immediately with session-local anonymous
speakers so live captions, conversation closing, automatic LLM summaries, and silent push
notifications never block on `/embed`, `/segment`, or `/music`. Each finalized row is persisted
in `voiceprint_jobs` (with monotonic `job_version`, piece-scoped `piece_key`, pre-merge `segments`,
and `allow_owner`), and this tenant-scoped worker consumes pending rows asynchronously:

- Never enables circuit-breaker abandonment: transient inference/storage/policy outages retry
  patiently with clamped exponential backoff until services recover.
- Respects tenant close (`T().closed` / `T().stop_event`) before every remote call and uses
  single-attempt bounded calls (`Remote.try_embed` / `Remote.try_music_evidence`) so tenant
  unregister/deletion stops outbound audio transmission promptly without leaking worker threads.
- Checks `voiceprints.matching_stamp()`, `may_extract_at()`, and `job_version` + `status='pending'`
  before every remote call and inside every SQL `WHERE` clause so biometric wipes (`clear_voiceprints`)
  or sentence replays immediately abort stale batches and never overwrite newer rows.
- Isolates clustering and caches across conversation boundaries, `allow_owner` permissions, and
  per-piece `engine_speaker` scopes; reconstructs completed peer vectors across restarts so
  partial-completion restarts match continuous runs without re-calling ASR.
- Protects manually edited speakers (`speaker_manual = 1` + SQL CAS), never re-triggers LLM
  summaries or silent pushes, preserves completed `summary` on WS `conversation` broadcasts, and
  bounds memory via tenant-wide cache budgets, idle TTL eviction, and periodic terminal-job pruning.

Compatibility boundary with `SPLIT_TURNS` / `SPLIT_COS`:
Current async backfill operates 1:1 on persisted sentence row IDs (matching `SPLIT_TURNS=0,
SPLIT_COS=0`), keeping sentence IDs, stars, reports, and manual edits stable. Future 1->N in-row
speaker splitting must either run before row-ID assignment or introduce explicit child-row
supersession rather than mutating existing row IDs in place.
"""
from __future__ import annotations

import datetime as dt
import json
import logging
import math
import os
import threading
import time
from collections import deque
from dataclasses import dataclass, field

import anyio
import anyio.from_thread
import anyio.lowlevel
import anyio.to_thread
import numpy as np

from alldayrec import audio
from alldayrec import cluster
from alldayrec import compute
from alldayrec import db
from alldayrec import diarist
from alldayrec import store
from alldayrec import tenant
from alldayrec import threads
from alldayrec import transcript
from alldayrec import voiceprints
from alldayrec import ws
from alldayrec.conversations import GAP_S, IGNORE
from alldayrec.core import iso, state
from alldayrec.segmenter import SR
from alldayrec.tenant import T

log = logging.getLogger("live")

POLL_INTERVAL_S = float(os.environ.get("VOICEPRINT_BACKFILL_POLL_S", "2.0"))
BATCH_LIMIT = max(1, int(os.environ.get("VOICEPRINT_BACKFILL_BATCH", "64")))
MAX_CONV_BATCH = max(BATCH_LIMIT, int(os.environ.get("VOICEPRINT_BACKFILL_CONV_BATCH", "500")))
MAX_CLUSTER_UNITS = max(32, min(500, int(os.environ.get("VOICEPRINT_MAX_CLUSTER_UNITS", "256"))))
RETRY_BACKOFF_S = (2.0, 60.0)
SAMPLE_ERROR_TRIES = int(os.environ.get("VOICEPRINT_SAMPLE_ERROR_TRIES", "3"))
SAMPLE_ERROR_BACKOFF_S = (10.0, 60.0)
MIN_EMBED_S = 0.3
MAX_EMBED_S = 15.0
TERMINAL_KEEP_DAYS = max(1, int(os.environ.get("VOICEPRINT_JOB_KEEP_DAYS", "7")))
PRUNE_EVERY_S = float(os.environ.get("VOICEPRINT_JOB_PRUNE_EVERY_S", "3600"))
MAX_TENANT_CACHE_ITEMS = max(16, int(os.environ.get("VOICEPRINT_CACHE_MAX_ITEMS", "512")))
CACHE_IDLE_TTL_S = float(os.environ.get("VOICEPRINT_CACHE_IDLE_TTL_S", "1800"))


def notify() -> None:
    """Wake the current tenant's async voiceprint backfill loop immediately."""
    t = tenant.current.get(None)
    if t is not None and t.voiceprint_wake is not None:
        t.voiceprint_wake.set()


def on_conversation_closed(device: str, start: str, end: str) -> None:
    """Evict cached embeddings belonging to a newly closed conversation so subsequent recordings
    never inherit vectors across conversation boundaries."""
    t = tenant.current.get(None)
    if t is None:
        return
    entry = t.voiceprint_cache.get(device)
    if not entry:
        return
    kept = [it for it in entry.get("items") or [] if not (start <= it["start"] <= end)]
    if kept:
        entry["items"] = kept
        entry["at"] = time.monotonic()
    else:
        t.voiceprint_cache.pop(device, None)


def on_session_closed(device: str, session_id: int | None = None) -> None:
    """Evict cached embeddings belonging to a closed or dropped (<10s) recording session."""
    t = tenant.current.get(None)
    if t is None:
        return
    entry = t.voiceprint_cache.get(device)
    if not entry:
        return
    if session_id is None:
        t.voiceprint_cache.pop(device, None)
        return
    kept = [it for it in entry.get("items") or [] if it.get("session_id") != session_id]
    if kept:
        entry["items"] = kept
        entry["at"] = time.monotonic()
    else:
        t.voiceprint_cache.pop(device, None)


class _AbortBase(Exception):
    """Internal control-flow signal raised by pre-send guards; never counted as a remote failure."""
    _voiceprint_abort = True


class _BatchAborted(_AbortBase):
    pass


class _PolicyTransient(_AbortBase):
    def __init__(self, reason: str | None = None):
        super().__init__(reason or "policy_unavailable")
        self.reason = reason or "policy_unavailable"


class _PolicyDenied(_AbortBase):
    pass


class _CutoffRestricted(_AbortBase):
    pass


class _JobStale(_AbortBase):
    pass


class _PeerRetryNeeded(_AbortBase):
    def __init__(self, delay_s: float, reason: str):
        super().__init__(reason)
        self.delay_s = max(0.05, float(delay_s))
        self.reason = reason


def _now_iso() -> str:
    return dt.datetime.now().isoformat(timespec="seconds")


def _backoff_delay(base_s: float, max_s: float, tries: int) -> float:
    """Overflow-safe exponential backoff (exponent clamped before powering)."""
    exp = min(max(0, int(tries) - 1), 20)
    return min(float(base_s) * (2 ** exp), float(max_s))


def _check_tenant_alive() -> None:
    """Abort immediately when either the process or the current tenant is stopping/closed."""
    compute._raise_if_stopping()


def _snapshot_policy() -> tuple[str, voiceprints.VoiceprintPolicyDecision, tuple | None]:
    """Evaluate voiceprint policy ONCE per checkpoint and compute matching_stamp from that decision."""
    pstate, decision = voiceprints.policy_state()
    if pstate != "allow":
        return pstate, decision, None
    return "allow", decision, voiceprints.matching_stamp(decision)


def _is_missing_object(exc: BaseException) -> bool:
    if isinstance(exc, store.MissingObject):
        return True
    if isinstance(exc, store.Unreachable) and "HTTP 404" in str(exc):
        return True
    return False


def _mark_job(
    t,
    device: str,
    sentence_id: str,
    job_version: int,
    status: str,
    reason: str | None = None,
) -> bool:
    """Conditionally transition a still-pending job of exact `job_version` to `status`."""
    cur = t.execute(
        "UPDATE voiceprint_jobs SET status = ?, reason = ?, updated_at = ? "
        "WHERE device = ? AND sentence_id = ? AND job_version = ? AND status = 'pending'",
        (status, reason, _now_iso(), device, sentence_id, int(job_version)),
    )
    return cur.rowcount > 0


def _schedule_retry(
    t,
    device: str,
    sentence_id: str,
    job_version: int,
    tries: int,
    delay_s: float,
    reason: str | None,
) -> bool:
    """Conditionally defer a still-pending job of exact `job_version` (never reverts skipped/done)."""
    cur = t.execute(
        "UPDATE voiceprint_jobs SET status = 'pending', tries = ?, next_at = ?, reason = ?, updated_at = ? "
        "WHERE device = ? AND sentence_id = ? AND job_version = ? AND status = 'pending'",
        (int(tries), time.time() + max(0.0, float(delay_s)), reason, _now_iso(), device, sentence_id, int(job_version)),
    )
    return cur.rowcount > 0


def _job_matches(device: str, sentence_id: str, job_version: int, expected_status: str = "pending", con=None) -> bool:
    c = con or db.conn()
    return c.execute(
        "SELECT 1 FROM voiceprint_jobs WHERE device = ? AND sentence_id = ? AND job_version = ? AND status = ? LIMIT 1",
        (device, sentence_id, int(job_version), expected_status),
    ).fetchone() is not None


def _job_still_pending(device: str, sentence_id: str, job_version: int, con=None) -> bool:
    return _job_matches(device, sentence_id, job_version, "pending", con=con)


def _skip_all_pending(reason: str) -> int:
    with db.tx() as t:
        n = t.execute(
            "UPDATE voiceprint_jobs SET status = 'skipped', reason = ?, updated_at = ? WHERE status = 'pending'",
            (reason, _now_iso()),
        ).rowcount
    T().voiceprint_cache.clear()
    return n


def prune_terminal_jobs(*, keep_days: int | None = None, now: dt.datetime | None = None) -> int:
    """Remove old terminal (`done`/`skipped`) rows from `voiceprint_jobs` to bound table growth."""
    days = TERMINAL_KEEP_DAYS if keep_days is None else max(0, int(keep_days))
    ref = dt.datetime.now() if now is None else now
    cutoff = (ref - dt.timedelta(days=days)).isoformat(timespec="seconds")
    with db.tx() as t:
        return t.execute(
            "DELETE FROM voiceprint_jobs WHERE status IN ('done', 'skipped') AND updated_at < ?",
            (cutoff,),
        ).rowcount


def _maybe_prune_terminal_jobs() -> None:
    t = T()
    now_mono = time.monotonic()
    if t.voiceprint_prune_at and (now_mono - t.voiceprint_prune_at) < PRUNE_EVERY_S:
        return
    t.voiceprint_prune_at = now_mono
    try:
        prune_terminal_jobs()
    except Exception:
        log.warning("voiceprint_jobs terminal prune failed", exc_info=True)


def evict_tenant_cache(*, now_mono: float | None = None, max_items: int | None = None, idle_ttl_s: float | None = None) -> int:
    """Enforce per-tenant cache idle TTL and total item budget across all devices."""
    cache = T().voiceprint_cache
    if not cache:
        return 0
    now_m = time.monotonic() if now_mono is None else float(now_mono)
    ttl = CACHE_IDLE_TTL_S if idle_ttl_s is None else float(idle_ttl_s)
    budget = MAX_TENANT_CACHE_ITEMS if max_items is None else max(0, int(max_items))
    removed = 0
    for dev in list(cache):
        entry = cache[dev]
        items = entry.get("items") or []
        if not items or (ttl >= 0 and (now_m - float(entry.get("at", 0.0))) > ttl):
            removed += len(items)
            cache.pop(dev, None)
    total = sum(len(entry.get("items") or []) for entry in cache.values())
    if total <= budget:
        return removed
    # Evict oldest-touched devices / oldest items first until within budget.
    for dev in sorted(cache, key=lambda d: float(cache[d].get("at", 0.0))):
        if total <= budget:
            break
        items = cache[dev].get("items") or []
        excess = total - budget
        if len(items) <= excess:
            removed += len(items)
            total -= len(items)
            cache.pop(dev, None)
        else:
            cache[dev]["items"] = items[excess:]
            removed += excess
            total -= excess
    return removed


def _conv_for(device: str, start: str, con=None) -> dict | None:
    c = con or db.conn()
    row = c.execute(
        "SELECT * FROM conversations WHERE device = ? AND start <= ? AND end >= ? ORDER BY start DESC LIMIT 1",
        (device, start, start),
    ).fetchone()
    return db._conversation(row) if row is not None else None


def _last_closed_end(device: str, before_start: str, con=None) -> str | None:
    c = con or db.conn()
    row = c.execute(
        "SELECT MAX(end) FROM conversations WHERE device = ? AND end <= ?",
        (device, before_start),
    ).fetchone()
    return row[0] if row and row[0] is not None else None


def _select_batch(now: float, device: str | None = None) -> tuple[str | None, dict | None, list[dict]]:
    """Select the next coherent batch of pending jobs (either one closed conversation or one contiguous open stretch)."""
    con = db.conn()
    if device is None:
        first = con.execute(
            "SELECT * FROM voiceprint_jobs WHERE status = 'pending' AND next_at <= ? "
            "ORDER BY sentence_start, device LIMIT 1",
            (now,),
        ).fetchone()
    else:
        first = con.execute(
            "SELECT * FROM voiceprint_jobs WHERE device = ? AND status = 'pending' AND next_at <= ? "
            "ORDER BY sentence_start LIMIT 1",
            (device, now),
        ).fetchone()
    if first is None:
        return None, None, []
    dev = first["device"]
    conv = _conv_for(dev, first["sentence_start"], con)
    if conv is not None:
        owned_ids = {r["id"] for r in db.conversation_records(conv)}
        rows = con.execute(
            "SELECT * FROM voiceprint_jobs WHERE device = ? AND status = 'pending' AND next_at <= ? "
            "AND sentence_start >= ? AND sentence_start <= ? ORDER BY sentence_start LIMIT ?",
            (dev, now, conv["start"], conv["end"], MAX_CONV_BATCH),
        ).fetchall()
        selected = [dict(r) for r in rows if (not owned_ids or r["sentence_id"] in owned_ids)]
        return dev, conv, selected or [dict(first)]

    rows = con.execute(
        "SELECT * FROM voiceprint_jobs WHERE device = ? AND status = 'pending' AND next_at <= ? "
        "AND sentence_start >= ? ORDER BY sentence_start LIMIT ?",
        (dev, now, first["sentence_start"], BATCH_LIMIT),
    ).fetchall()
    first_sid = first["session_id"]
    batch: list[dict] = []
    prev_end: dt.datetime | None = None
    for raw in rows:
        item = dict(raw)
        if _conv_for(dev, item["sentence_start"], con) is not None:
            break
        if item.get("session_id") != first_sid:
            break
        cur_start = dt.datetime.fromisoformat(item["sentence_start"])
        if prev_end is not None and (cur_start - prev_end).total_seconds() >= GAP_S:
            break
        batch.append(item)
        prev_end = dt.datetime.fromisoformat(item["sentence_end"])
    return dev, None, batch


def _cut_pcm(a: dt.datetime, b: dt.datetime, device: str, piece_cache: dict) -> np.ndarray | None:
    return audio.cut(a, b, "pcm", device, cache=piece_cache, pad_ms=0)


def _pre_infer_guard(
    dev: str,
    voice_stamp: tuple,
    *,
    sid: str | None = None,
    jver: int | None = None,
    expected_status: str = "pending",
    start_iso: str | None = None,
) -> None:
    """Authoritative last-moment check run AFTER acquiring `threads.INFER` and immediately BEFORE
    transmitting audio to `/embed` or `/music`. Holds no DB write lock across network."""
    _check_tenant_alive()
    pstate, decision, stamp = _snapshot_policy()
    if pstate == "transient":
        raise _PolicyTransient(decision.reason)
    if pstate == "deny":
        raise _PolicyDenied()
    if stamp != voice_stamp:
        raise _BatchAborted()
    if start_iso is not None and not voiceprints.may_extract_at(start_iso, decision=decision):
        raise _CutoffRestricted()
    if sid is not None and jver is not None and not _job_matches(dev, sid, jver, expected_status):
        raise _JobStale()


@dataclass
class _InflightInfer:
    generation: int
    scope: anyio.CancelScope
    thread_id: int
    cancel_fn: object
    done_ev: threading.Event = field(default_factory=threading.Event)


def _make_cancel_fn(scope: anyio.CancelScope):
    """Capture a pure-AnyIO thread-safe cancellation callback for the running event loop."""
    tok = anyio.lowlevel.current_token()

    def _cancel_from_thread() -> None:
        try:
            anyio.from_thread.run_sync(scope.cancel, token=tok)
        except Exception:
            scope.cancel()

    return _cancel_from_thread


def cancel_inflight(team: tenant.Tenant | None = None, *, before_generation: int | None = None, timeout: float = 5.0) -> int:
    """Cancel all in-flight async voiceprint HTTP requests for `team` older than `before_generation`
    (outside any SQLite transaction) and wait for them to exit when called from another thread."""
    t = team if team is not None else tenant.current.get(None)
    if t is None:
        return 0
    with t.voiceprint_inflight_lock:
        targets = [
            entry for entry in t.voiceprint_inflight
            if before_generation is None or entry.generation < before_generation
        ]
    if not targets:
        return 0
    cur_tid = threading.get_ident()
    for entry in targets:
        try:
            if entry.thread_id == cur_tid:
                entry.scope.cancel()
            else:
                entry.cancel_fn()
        except Exception:
            pass
    deadline = time.monotonic() + max(0.0, float(timeout))
    for entry in targets:
        if entry.thread_id == cur_tid:
            # Never block the event-loop thread waiting on its own coroutines; scope.cancel() takes effect on next yield.
            continue
        rem = deadline - time.monotonic()
        if rem > 0:
            entry.done_ev.wait(timeout=rem)
    return len(targets)


async def _invoke_infer(
    kind: str,
    fn,
    x: np.ndarray,
    *,
    dev: str,
    voice_stamp: tuple,
    stop_event,
    sid: str | None = None,
    jver: int | None = None,
    expected_status: str = "pending",
    start_iso: str | None = None,
):
    """Acquire `threads.INFER`, register a generation-scoped CancelScope so `clear_voiceprints()`
    can abort in-flight TCP connects/POSTs outside SQL locks, re-validate policy/stamp/job right
    before sending, and run cancellable async HTTP for `compute.Remote`."""
    def pre_send() -> None:
        _pre_infer_guard(
            dev,
            voice_stamp,
            sid=sid,
            jver=jver,
            expected_status=expected_status,
            start_iso=start_iso,
        )

    team = T()
    async with threads.INFER:
        req_scope = anyio.CancelScope()
        entry = _InflightInfer(
            generation=int(voice_stamp[0]),
            scope=req_scope,
            thread_id=threading.get_ident(),
            cancel_fn=_make_cancel_fn(req_scope),
        )
        with team.voiceprint_inflight_lock:
            team.voiceprint_inflight.append(entry)
        try:
            with req_scope:
                pre_send()
                if kind == "embed":
                    if (
                        getattr(fn, "__func__", None) is compute.Remote.embed
                        and isinstance(getattr(fn, "__self__", None), compute.Remote)
                    ):
                        return await fn.__self__.async_try_embed(x, stop_event=stop_event, pre_send=pre_send)

                    def _run_embed_sync():
                        pre_send()
                        return fn(x)

                    return await anyio.to_thread.run_sync(_run_embed_sync)
                if kind == "music":
                    if (
                        getattr(fn, "__func__", None) is compute.Remote.music
                        and isinstance(getattr(fn, "__self__", None), compute.Remote)
                    ):
                        try:
                            return (await fn.__self__.async_try_music_evidence(x, stop_event=stop_event, pre_send=pre_send))[0]
                        except (compute.Stopping, _AbortBase):
                            raise
                        except anyio.get_cancelled_exc_class():
                            raise
                        except Exception as exc:
                            log.warning("voiceprint music check on %.3f s failed, taken as not music: %r", len(x) / SR, exc)
                            return False

                    def _run_music_sync():
                        pre_send()
                        return transcript.is_music(fn, x)

                    return await anyio.to_thread.run_sync(_run_music_sync)
                raise ValueError(f"unknown infer kind: {kind}")
        finally:
            with team.voiceprint_inflight_lock:
                try:
                    team.voiceprint_inflight.remove(entry)
                except ValueError:
                    pass
            entry.done_ev.set()
        if req_scope.cancelled_caught:
            _check_tenant_alive()
            raise _BatchAborted()


def _unit(v: np.ndarray) -> np.ndarray:
    arr = np.asarray(v, np.float64)
    norm = float(np.linalg.norm(arr))
    return (arr / norm) if norm > 0 else arr


def _split_max_embed(sdef: dict) -> list[dict]:
    """Split any segment longer than MAX_EMBED_S into contiguous <=MAX_EMBED_S windows, borrowing
    from the penultimate window if the trailing tail would fall below MIN_EMBED_S (never dropping tail music)."""
    sa = dt.datetime.fromisoformat(sdef["start"])
    sb = dt.datetime.fromisoformat(sdef["end"])
    if (sb - sa).total_seconds() <= MAX_EMBED_S:
        return [sdef]
    chunks: list[dict] = []
    cur = sa
    while cur < sb:
        nxt = min(sb, cur + dt.timedelta(seconds=MAX_EMBED_S))
        chunks.append({
            "start": iso(cur),
            "end": iso(nxt),
            "engine_speaker": sdef.get("engine_speaker"),
        })
        cur = nxt
    if len(chunks) >= 2:
        last_a = dt.datetime.fromisoformat(chunks[-1]["start"])
        last_b = dt.datetime.fromisoformat(chunks[-1]["end"])
        if (last_b - last_a).total_seconds() < MIN_EMBED_S:
            min_delta = dt.timedelta(milliseconds=math.ceil(MIN_EMBED_S * 1000))
            prev_a = dt.datetime.fromisoformat(chunks[-2]["start"])
            split_dt = max(prev_a + min_delta, last_b - min_delta)
            chunks[-2]["end"] = iso(split_dt)
            chunks[-1]["start"] = iso(split_dt)
    return chunks


def _job_segments(job: dict, rdict: dict) -> list[dict]:
    """Return pre-merge constituent sub-segments, chunking any >15s sub-segment cleanly."""
    raw = job.get("segments")
    base_segs: list[dict] | None = None
    if raw:
        try:
            parsed = json.loads(raw) if isinstance(raw, str) else raw
            if isinstance(parsed, list) and parsed:
                valid = [
                    s for s in parsed
                    if isinstance(s, dict) and isinstance(s.get("start"), str) and isinstance(s.get("end"), str)
                ]
                if valid:
                    base_segs = valid
        except (TypeError, ValueError):
            pass
    if not base_segs:
        base_segs = [{"start": rdict["start"], "end": rdict["end"], "engine_speaker": job.get("engine_speaker")}]
    out: list[dict] = []
    for sdef in base_segs:
        out.extend(_split_max_embed(sdef))
    return out


def _relabel_bounded(
    es: list,
    durs: list[float],
    groups: list,
    owner_bank: dict[str, np.ndarray],
    people_bank: dict[str, np.ndarray],
) -> list[str]:
    """Bounded-memory conversation clustering matching `diarist.relabel` semantics without ever
    building an N×N distance matrix larger than `MAX_CLUSTER_UNITS × MAX_CLUSTER_UNITS`."""
    bank_v = [_unit(v) for v in owner_bank.values()]
    people_rows = {k: diarist._rows(v) for k, v in (people_bank or {}).items()}

    units: dict = {}
    for i, k in enumerate(groups):
        if es[i] is not None:
            units.setdefault(k, []).append(i)
    long_of = lambda m: [i for i in m if durs[i] >= diarist.MIN_DUR]
    units = {k: m for k, m in units.items() if long_of(m)}
    split_groups: set = set()
    if diarist.GUARD is not None:
        for k in list(units):
            long_idx = long_of(units[k])
            m = _unit(np.mean([es[i] for i in long_idx], 0))
            if any(float(es[i] @ m) < diarist.GUARD for i in long_idx):
                split_groups.add(k)
                members = units.pop(k)
                for i in members:
                    units[("alone", i)] = [i]
        units = {k: m for k, m in units.items() if long_of(m)}

    if len(units) <= MAX_CLUSTER_UNITS:
        return diarist.relabel(es, durs, owner_bank, groups=groups, people=people_bank)

    def _make_cluster(members: list[int]) -> dict:
        long_idx = long_of(members)
        long_sum = np.zeros_like(es[long_idx[0]], dtype=np.float64)
        for idx in long_idx:
            long_sum += es[idx]
        return {
            "members": list(members),
            "long_sum": long_sum,
            "long_count": len(long_idx),
            "first_idx": min(members),
            "vec": _unit(long_sum),
        }

    def _merge_group(group: list[dict]) -> dict:
        if len(group) == 1:
            return group[0]
        members: list[int] = []
        long_sum = np.zeros_like(group[0]["long_sum"])
        long_count = 0
        first_idx = group[0]["first_idx"]
        for c in group:
            members.extend(c["members"])
            long_sum += c["long_sum"]
            long_count += c["long_count"]
            if c["first_idx"] < first_idx:
                first_idx = c["first_idx"]
        return {
            "members": members,
            "long_sum": long_sum,
            "long_count": long_count,
            "first_idx": first_idx,
            "vec": _unit(long_sum),
        }

    # Stream first reduction pass directly from `units` in chunks of MAX_CLUSTER_UNITS so we never
    # materialize N full float64 cluster summaries simultaneously (keeps 6,000-row peak well < 32 MiB).
    unit_lists = list(units.values())
    del units
    clusters: list[dict] = []
    for off in range(0, len(unit_lists), MAX_CLUSTER_UNITS):
        chunk = [_make_cluster(m) for m in unit_lists[off:off + MAX_CLUSTER_UNITS]]
        if len(chunk) == 1:
            clusters.append(chunk[0])
            continue
        V_ch = np.asarray([c["vec"] for c in chunk], dtype=np.float64)
        lab = cluster.agglomerative_clustering(
            V_ch, n_clusters=None, distance_threshold=diarist.TH, metric="cosine", linkage="average"
        )
        by_lab: dict[int, list[dict]] = {}
        for c, l in zip(chunk, lab):
            by_lab.setdefault(int(l), []).append(c)
        for grp in by_lab.values():
            clusters.append(_merge_group(grp))
    del unit_lists

    # Additional bounded reduction passes if > MAX_CLUSTER_UNITS clusters survive the first pass.
    while len(clusters) > MAX_CLUSTER_UNITS:
        reduced: list[dict] = []
        for off in range(0, len(clusters), MAX_CLUSTER_UNITS):
            chunk = clusters[off:off + MAX_CLUSTER_UNITS]
            if len(chunk) == 1:
                reduced.append(chunk[0])
                continue
            V_ch = np.asarray([c["vec"] for c in chunk], dtype=np.float64)
            lab = cluster.agglomerative_clustering(
                V_ch, n_clusters=None, distance_threshold=diarist.TH, metric="cosine", linkage="average"
            )
            by_lab = {}
            for c, l in zip(chunk, lab):
                by_lab.setdefault(int(l), []).append(c)
            for grp in by_lab.values():
                reduced.append(_merge_group(grp))
        if len(reduced) >= len(clusters):
            # Pathological case (> MAX_CLUSTER_UNITS mutually orthogonal speakers): keep largest/earliest
            # anchors bounded to MAX_CLUSTER_UNITS and greedily attach any remaining within threshold.
            reduced.sort(key=lambda c: (-len(c["members"]), c["first_idx"]))
            anchors = reduced[:MAX_CLUSTER_UNITS]
            anchor_mat = np.asarray([c["vec"] for c in anchors], dtype=np.float64)
            extras: list[dict] = []
            for c in reduced[MAX_CLUSTER_UNITS:]:
                sims = anchor_mat @ c["vec"]
                best_i = int(np.argmax(sims))
                if (1.0 - float(sims[best_i])) < diarist.TH:
                    anchors[best_i] = _merge_group([anchors[best_i], c])
                    anchor_mat[best_i] = anchors[best_i]["vec"]
                else:
                    extras.append(c)
            clusters = anchors + extras
            break
        clusters = reduced

    # Final cross-chunk merge on <= MAX_CLUSTER_UNITS representative clusters.
    if 1 < len(clusters) <= MAX_CLUSTER_UNITS:
        V_fin = np.asarray([c["vec"] for c in clusters], dtype=np.float64)
        lab = cluster.agglomerative_clustering(
            V_fin, n_clusters=None, distance_threshold=diarist.TH, metric="cosine", linkage="average"
        )
        by_lab: dict[int, list[dict]] = {}
        for c, l in zip(clusters, lab):
            by_lab.setdefault(int(l), []).append(c)
        clusters = [_merge_group(grp) for grp in by_lab.values()]

    clusters.sort(key=lambda c: c["first_idx"])
    out: list[str | None] = [None] * len(es)
    n_s = 0
    for c in clusters:
        members = c["members"]
        m = c["vec"]
        owner_score = max((float(m @ o) for o in bank_v), default=0.0)
        if len(members) >= diarist.MIN_ME and diarist._me(owner_score, diarist._closest(m, people_rows)):
            name = "我"
        elif len(members) >= diarist.MIN_ME and (who := diarist._name(m, owner_score, people_rows)):
            name = who
        else:
            n_s += 1
            name = f"S{n_s}"
        for i in members:
            out[i] = name

    # Assign short / unclustered sentences using exact diarist.relabel mate + JOIN rules.
    cents_sum: dict[str, np.ndarray] = {}
    for i, lab_name in enumerate(out):
        if lab_name and durs[i] >= diarist.MIN_DUR and es[i] is not None:
            v = np.asarray(es[i], np.float64)
            cents_sum[lab_name] = cents_sum[lab_name] + v if lab_name in cents_sum else v.copy()
    cents = {k: _unit(v) for k, v in cents_sum.items()}

    mates_by_group: dict = {}
    for j, kk in enumerate(groups):
        if out[j] and kk not in split_groups:
            mates_by_group.setdefault(kk, []).append(out[j])

    for i, k in enumerate(groups):
        if out[i] is None:
            mates = mates_by_group.get(k, [])
            if mates:
                out[i] = max(set(mates), key=mates.count)
            elif es[i] is not None and cents:
                score, best = max((float(es[i] @ v), k2) for k2, v in cents.items())
                out[i] = best if score >= diarist.JOIN else "S?"
            else:
                out[i] = "S?"
    return [lab or "S?" for lab in out]


def _relabel_group(
    items: list[dict],
    owner_bank: dict[str, np.ndarray],
    people_bank: dict[str, np.ndarray],
) -> tuple[list[str], list[float]]:
    """Run conversation-level clustering over a permission-uniform group with piece-scoped engine keys,
    using bounded-memory hierarchical reduction when unit count exceeds `MAX_CLUSTER_UNITS`."""
    es = [it["emb"] for it in items]
    durs = [it["dur"] for it in items]
    if not any(e is not None for e in es):
        return ["S?"] * len(items), [0.0] * len(items)
    groups = [
        (it["piece_key"], it["engine_speaker"])
        if it.get("engine_speaker") and it.get("piece_key")
        else ("alone", i)
        for i, it in enumerate(items)
    ]
    labels = _relabel_bounded(es, durs, groups, owner_bank, people_bank)
    owner_vecs = [_unit(v) for v in owner_bank.values()]
    people_rows = {k: diarist._rows(v) for k, v in people_bank.items()}
    cluster_sums: dict[str, np.ndarray] = {}
    for e, lab in zip(es, labels):
        if e is not None and lab not in ("S?", "我") and lab not in people_rows:
            v = np.asarray(e, np.float64)
            cluster_sums[lab] = cluster_sums[lab] + v if lab in cluster_sums else v.copy()
    cluster_means = {k: _unit(v) for k, v in cluster_sums.items()}
    confs: list[float] = []
    for e, lab in zip(es, labels):
        if e is None or lab == "S?":
            confs.append(0.0)
            continue
        vec = _unit(e)
        if lab == "我":
            score = max((float(vec @ o) for o in owner_vecs), default=0.0)
        elif lab in people_rows:
            score = float(np.max(people_rows[lab] @ vec))
        elif lab in cluster_means:
            score = float(vec @ cluster_means[lab])
        else:
            score = 0.0
        confs.append(round(max(0.0, min(1.0, score)), 3))
    return labels, confs


def _relabel_with_confidence(
    items: list[dict],
    owner_bank: dict[str, np.ndarray],
    people_bank: dict[str, np.ndarray],
) -> tuple[list[str], list[float]]:
    """Cluster items while strictly enforcing per-row `allow_owner` isolation."""
    idx_owner = [i for i, it in enumerate(items) if int(it.get("allow_owner", 1)) != 0]
    idx_no_owner = [i for i, it in enumerate(items) if int(it.get("allow_owner", 1)) == 0]
    labels = ["S?"] * len(items)
    confs = [0.0] * len(items)
    if idx_owner:
        sub_labels, sub_confs = _relabel_group([items[i] for i in idx_owner], owner_bank, people_bank)
        for i, lab, cf in zip(idx_owner, sub_labels, sub_confs):
            labels[i], confs[i] = lab, cf
    if idx_no_owner:
        sub_labels, sub_confs = _relabel_group([items[i] for i in idx_no_owner], {}, people_bank)
        used = {lab for lab in labels if lab not in ("S?", "我")}
        remap: dict[str, str] = {}
        next_n = 1
        for i, lab, cf in zip(idx_no_owner, sub_labels, sub_confs):
            if lab == "我":
                lab, cf = "S?", 0.0
            elif lab.startswith("S") and lab[1:].isdigit() and lab in used and lab not in remap:
                while f"S{next_n}" in used or f"S{next_n}" in remap.values():
                    next_n += 1
                remap[lab] = f"S{next_n}"
                used.add(remap[lab])
            labels[i] = remap.get(lab, lab)
            confs[i] = cf
    return labels, confs


def _item_still_valid(con, dev: str, item: dict) -> dict | None:
    """Verify an item's `voiceprint_jobs` version/status/allow_owner and `sentences` rowid/span
    still match the live DB; return the current sentence row dict if valid, else None."""
    jver = int(item.get("job_version", 1))
    expected_status = "pending" if item.get("pending") else "done"
    job_row = con.execute(
        "SELECT status, job_version, sentence_rowid, allow_owner FROM voiceprint_jobs "
        "WHERE device = ? AND sentence_id = ?",
        (dev, item["id"]),
    ).fetchone()
    if (
        job_row is None
        or int(job_row["job_version"]) != jver
        or job_row["status"] != expected_status
        or int(job_row["allow_owner"]) != int(item.get("allow_owner", 1))
    ):
        return None
    row = con.execute(
        "SELECT rowid, id, start, end, speaker, speaker_confidence, speaker_manual, music, source "
        "FROM sentences WHERE id = ? AND source = ?",
        (item["id"], dev),
    ).fetchone()
    if row is None:
        return None
    if job_row["sentence_rowid"] is not None and int(row["rowid"]) != int(job_row["sentence_rowid"]):
        return None
    if item.get("rowid") is not None and int(row["rowid"]) != int(item["rowid"]):
        return None
    if row["start"] != item["start"] or row["end"] != item["end"]:
        return None
    return dict(row)


def _compatible_cached(device: str, conv: dict | None, batch: list[dict], voice_stamp: tuple) -> list[dict]:
    """Return cached embeddings strictly within the same conversation/session boundary, matching
    `voice_stamp`, AND verified against current live `job_version`/`rowid` (never leaking replayed rows)."""
    evict_tenant_cache()
    entry = T().voiceprint_cache.get(device)
    if not entry or entry.get("stamp") != voice_stamp:
        return []
    cached = entry.get("items") or []
    if not cached:
        return []
    batch_ids = {j["sentence_id"] for j in batch}
    con = db.conn()

    # Drop any cached items whose sentence/job_version was replaced or replayed.
    live_cached: list[dict] = []
    stale_found = False
    for it in cached:
        check = {**it, "pending": False}
        if _item_still_valid(con, device, check) is not None:
            live_cached.append(it)
        else:
            stale_found = True
    if stale_found:
        if live_cached:
            entry["items"] = live_cached
        else:
            T().voiceprint_cache.pop(device, None)
    if not live_cached:
        return []

    if conv is not None:
        owned_ids = {r["id"] for r in db.conversation_records(conv)}
        return [
            it for it in live_cached
            if it["id"] not in batch_ids
            and conv["start"] <= it["start"] <= conv["end"]
            and (not owned_ids or it["id"] in owned_ids)
        ]

    batch_sid = batch[0].get("session_id")
    first_start = batch[0]["sentence_start"]
    last_closed = _last_closed_end(device, first_start, con)
    first_dt = dt.datetime.fromisoformat(first_start)
    eligible = [
        it for it in live_cached
        if it["id"] not in batch_ids
        and _conv_for(device, it["start"], con) is None
        and (last_closed is None or it["start"] > last_closed)
        and (batch_sid is None or it.get("session_id") == batch_sid)
    ]
    if not eligible:
        return []
    last_end = max(dt.datetime.fromisoformat(it["end"]) for it in eligible)
    if (first_dt - last_end).total_seconds() >= GAP_S:
        return []
    return eligible


def _iter_done_peer_pages(con, device: str, conv: dict | None, batch: list[dict], existing_ids: set[str]):
    """Yield pages of ALL `done` peer jobs in stable `(sentence_start, sentence_id)` order without
    truncating at `MAX_CONV_BATCH`, keeping memory bounded per page."""
    page_size = max(1, int(MAX_CONV_BATCH))
    last_start = ""
    last_id = ""
    if conv is not None:
        owned_ids = {r["id"] for r in db.conversation_records(conv)}
        while True:
            rows = con.execute(
                "SELECT * FROM voiceprint_jobs WHERE device = ? AND status = 'done' "
                "AND sentence_start >= ? AND sentence_start <= ? "
                "AND (sentence_start > ? OR (sentence_start = ? AND sentence_id > ?)) "
                "ORDER BY sentence_start, sentence_id LIMIT ?",
                (device, conv["start"], conv["end"], last_start, last_start, last_id, page_size),
            ).fetchall()
            if not rows:
                break
            last_start, last_id = rows[-1]["sentence_start"], rows[-1]["sentence_id"]
            page = [
                dict(r) for r in rows
                if r["sentence_id"] not in existing_ids and (not owned_ids or r["sentence_id"] in owned_ids)
            ]
            if page:
                yield page
            if len(rows) < page_size:
                break
        return

    batch_sid = batch[0].get("session_id")
    if batch_sid is not None:
        while True:
            rows = con.execute(
                "SELECT * FROM voiceprint_jobs WHERE device = ? AND status = 'done' "
                "AND session_id = ? "
                "AND (sentence_start > ? OR (sentence_start = ? AND sentence_id > ?)) "
                "ORDER BY sentence_start, sentence_id LIMIT ?",
                (device, batch_sid, last_start, last_start, last_id, page_size),
            ).fetchall()
            if not rows:
                break
            last_start, last_id = rows[-1]["sentence_start"], rows[-1]["sentence_id"]
            page = [
                dict(r) for r in rows
                if r["sentence_id"] not in existing_ids and _conv_for(device, r["sentence_start"], con) is None
            ]
            if page:
                yield page
            if len(rows) < page_size:
                break
        return

    open_conv = db.kv(f"open_conversation:{device}", con)
    if not open_conv or not open_conv.get("start"):
        return
    open_ids = {s["id"] for s in (open_conv.get("sentences") or []) if s.get("id")}
    last_closed = _last_closed_end(device, batch[0]["sentence_start"], con)
    lo = max(open_conv["start"], last_closed) if last_closed else open_conv["start"]
    hi = max(open_conv.get("end") or batch[-1]["sentence_end"], batch[-1]["sentence_end"])
    while True:
        rows = con.execute(
            "SELECT * FROM voiceprint_jobs WHERE device = ? AND status = 'done' "
            "AND sentence_start >= ? AND sentence_start <= ? "
            "AND (sentence_start > ? OR (sentence_start = ? AND sentence_id > ?)) "
            "ORDER BY sentence_start, sentence_id LIMIT ?",
            (device, lo, hi, last_start, last_start, last_id, page_size),
        ).fetchall()
        if not rows:
            break
        last_start, last_id = rows[-1]["sentence_start"], rows[-1]["sentence_id"]
        page = [
            dict(r) for r in rows
            if r["sentence_id"] not in existing_ids
            and _conv_for(device, r["sentence_start"], con) is None
            and (not open_ids or r["sentence_id"] in open_ids)
        ]
        if page:
            yield page
        if len(rows) < page_size:
            break


async def _reconstruct_done_peers(
    device: str,
    conv: dict | None,
    batch: list[dict],
    existing_ids: set[str],
    voice_stamp: tuple,
    decision: voiceprints.VoiceprintPolicyDecision,
    embed_fn,
    piece_cache: dict,
    stop_event,
) -> list[dict]:
    """Rebuild clustering context for ALL already-completed peer sentences of the same conversation
    or open session across paginated scans (first from `seg_emb`, else from stored audio — never
    re-calling ASR). Transient audio/inference errors raise `_PeerRetryNeeded` instead of silently
    dropping peer vectors."""
    con = db.conn()
    reconstructed: list[dict] = []
    for peer_page in _iter_done_peer_pages(con, device, conv, batch, existing_ids):
        for pjob in peer_page:
            _check_tenant_alive()
            if voiceprints.clear_generation() != voice_stamp[0]:
                raise _BatchAborted()
            row = con.execute(
                "SELECT rowid, id, start, end, speaker, speaker_confidence, speaker_manual, music, source "
                "FROM sentences WHERE id = ? AND source = ?",
                (pjob["sentence_id"], device),
            ).fetchone()
            if row is None:
                continue
            rdict = dict(row)
            if pjob.get("sentence_rowid") is not None and int(rdict["rowid"]) != int(pjob["sentence_rowid"]):
                continue
            if not voiceprints.may_extract_at(rdict["start"], decision=decision):
                continue
            a_dt = dt.datetime.fromisoformat(rdict["start"])
            b_dt = dt.datetime.fromisoformat(rdict["end"])
            dur = max(0.0, (b_dt - a_dt).total_seconds())
            emb = None

            # 1. Reuse persisted seg_emb if available (zero inference, zero extra policy RPC).
            seg_rows = con.execute(
                "SELECT e, start_ms, end_ms FROM seg_emb WHERE sentence = ? AND device = ? AND sentence_start = ? "
                "ORDER BY seg, part",
                (rdict["rowid"], device, rdict["start"]),
            ).fetchall()
            vecs = []
            weights = []
            for sr in seg_rows:
                v = db.vec_f16(sr["e"])
                if v is not None and len(v):
                    vecs.append(v.astype(np.float64))
                    weights.append(max(0.1, (sr["end_ms"] - sr["start_ms"]) / 1000.0))
            if vecs:
                emb = _unit(np.average(vecs, axis=0, weights=weights)).astype(np.float32)
            elif dur >= MIN_EMBED_S:
                # 2. Recompute embedding from stored audio without re-calling ASR.
                seg_defs = _job_segments(pjob, rdict)
                seg_vecs = []
                seg_weights = []
                for sdef in seg_defs:
                    _check_tenant_alive()
                    sa = dt.datetime.fromisoformat(sdef["start"])
                    sb = dt.datetime.fromisoformat(sdef["end"])
                    sdur = (sb - sa).total_seconds()
                    if sdur < MIN_EMBED_S:
                        continue
                    try:
                        x = await anyio.to_thread.run_sync(_cut_pcm, sa, sb, device, piece_cache, limiter=threads.MEDIA)
                    except Exception as exc:
                        if _is_missing_object(exc):
                            break  # permanently missing audio: proceed without this peer's vector
                        if isinstance(exc, (store.Unreachable, audio.DecoderTerminated)):
                            raise _PeerRetryNeeded(RETRY_BACKOFF_S[0], f"peer_audio_{type(exc).__name__}")
                        raise
                    if x is None or len(x) < SR // 10:
                        continue
                    try:
                        e = await _invoke_infer(
                            "embed",
                            embed_fn,
                            x,
                            dev=device,
                            voice_stamp=voice_stamp,
                            stop_event=stop_event,
                            sid=pjob["sentence_id"],
                            jver=int(pjob.get("job_version", 1)),
                            expected_status="done",
                            start_iso=rdict["start"],
                        )
                    except (compute.Stopping, _BatchAborted, _PolicyDenied):
                        raise
                    except _PolicyTransient as exc:
                        raise _PeerRetryNeeded(RETRY_BACKOFF_S[0], exc.reason)
                    except (_JobStale, _CutoffRestricted):
                        seg_vecs.clear()
                        break
                    except compute.InferRetryLater as exc:
                        raise _PeerRetryNeeded(max(0.05, exc.wait_s), "peer_infer_backoff")
                    except Exception as exc:
                        root = threads.first(exc)
                        if compute.sample_error_reason(root) is not None:
                            continue  # permanent sample rejection on this peer segment
                        raise _PeerRetryNeeded(RETRY_BACKOFF_S[0], f"peer_{type(root).__name__}")
                    seg_vecs.append(np.asarray(e, np.float64))
                    seg_weights.append(max(0.1, sdur))
                if seg_vecs:
                    emb = _unit(np.average(seg_vecs, axis=0, weights=seg_weights)).astype(np.float32)

            reconstructed.append({
                "id": rdict["id"],
                "rowid": rdict["rowid"],
                "start": rdict["start"],
                "end": rdict["end"],
                "dur": dur,
                "emb": emb,
                "seg_embs": [],
                "music": bool(rdict.get("music")),
                "engine_speaker": pjob.get("engine_speaker"),
                "piece_key": pjob.get("piece_key"),
                "session_id": pjob.get("session_id"),
                "allow_owner": int(pjob.get("allow_owner", 1)),
                "job_version": int(pjob.get("job_version", 1)),
                "expected_speaker": rdict.get("speaker"),
                "pending": False,
            })
    return reconstructed


def _write_seg_embs(t, device: str, row: dict, rid: int, seg_entries: list[tuple[dict, np.ndarray]], *, decision=None) -> None:
    """Persist per-segment embeddings via `device_pipeline.seg_embs` + `db.put_seg_embs`, never failing the row."""
    from alldayrec import device_pipeline

    if not seg_entries:
        return
    a0 = dt.datetime.fromisoformat(row["start"])
    segs = []
    vs = []
    for sdef, emb in seg_entries:
        sa = dt.datetime.fromisoformat(sdef["start"])
        sb = dt.datetime.fromisoformat(sdef["end"])
        start_ms = max(0, round((sa - a0).total_seconds() * 1000))
        end_ms = max(start_ms, round((sb - a0).total_seconds() * 1000))
        seg = {
            "start_ms": start_ms,
            "end_ms": end_ms,
            "engine_speaker": sdef.get("engine_speaker"),
            "row": 0,
        }
        segs.append(seg)
        vs.append([(seg, emb)])
    try:
        embs = device_pipeline.seg_embs(device, segs, vs, lambda s, _a=a0: _a + dt.timedelta(seconds=s))
    except Exception as exc:
        log.warning("%s: segment voiceprints not kept: %r", device, exc)
        if (st := T().devices.get(device)) is not None:
            st.seg_emb_failed += 1
        return
    if embs:
        t.execute("DELETE FROM seg_emb WHERE sentence = ? AND device = ? AND sentence_start = ?", (rid, device, row["start"]))
        if not db.put_seg_embs(t, device, [row], [rid], embs, decision=decision):
            if (st := T().devices.get(device)) is not None:
                st.seg_emb_failed += 1


async def _process_single_job(
    dev: str,
    job: dict,
    rdict: dict,
    voice_stamp: tuple,
    embed_fn,
    music_fn,
    piece_cache: dict,
    stop_event,
) -> tuple[dict | None, bool]:
    """Process audio + /music + /embed for one eligible job across all its constituent sub-segments.

    Returns `(computed_item, abort_batch)`:
    - `computed_item` is a dict when ready for clustering/writeback, else `None` (already skipped or retried).
    - `abort_batch` is True when a policy change / biometric wipe invalidated the whole in-flight batch.
    """
    _check_tenant_alive()
    jver = int(job.get("job_version", 1))
    sid = job["sentence_id"]

    # Single-evaluation pre-check (P0-2 & P1-7): never folds transient policy errors into deny/cutoff.
    pstate, decision, cur_stamp = _snapshot_policy()
    if pstate == "transient":
        log.warning("%s voiceprint policy transiently unavailable (%s); deferring batch", dev, decision.reason)
        return None, True
    if pstate == "deny":
        _skip_all_pending("policy_disabled")
        return None, True
    if cur_stamp != voice_stamp:
        T().voiceprint_cache.pop(dev, None)
        return None, True
    if not voiceprints.may_extract_at(rdict["start"], decision=decision):
        with db.tx() as t:
            _mark_job(t, dev, sid, jver, "skipped", "cutoff_restricted")
        return None, False
    if not _job_still_pending(dev, sid, jver):
        return None, False

    a_dt = dt.datetime.fromisoformat(rdict["start"])
    b_dt = dt.datetime.fromisoformat(rdict["end"])
    dur = max(0.0, (b_dt - a_dt).total_seconds())
    seg_defs = _job_segments(job, rdict)

    if dur < MIN_EMBED_S:
        return {
            "id": sid,
            "rowid": rdict["rowid"],
            "start": rdict["start"],
            "end": rdict["end"],
            "dur": dur,
            "emb": None,
            "seg_embs": [],
            "music": False,
            "engine_speaker": job.get("engine_speaker"),
            "piece_key": job.get("piece_key"),
            "session_id": job.get("session_id"),
            "allow_owner": int(job.get("allow_owner", 1)),
            "job_version": jver,
            "expected_speaker": job.get("initial_speaker"),
            "pending": True,
        }, False

    seg_entries: list[tuple[dict, np.ndarray]] = []
    seg_weights: list[float] = []
    heard_music = False
    had_any_audio = False

    for sdef in seg_defs:
        _check_tenant_alive()
        pstate, decision, cur_stamp = _snapshot_policy()
        if pstate == "transient":
            log.warning("%s voiceprint policy transiently unavailable (%s); deferring batch", dev, decision.reason)
            return None, True
        if pstate == "deny":
            _skip_all_pending("policy_disabled")
            return None, True
        if cur_stamp != voice_stamp:
            T().voiceprint_cache.pop(dev, None)
            return None, True
        if not _job_still_pending(dev, sid, jver):
            return None, False

        sa = dt.datetime.fromisoformat(sdef["start"])
        sb = dt.datetime.fromisoformat(sdef["end"])
        sdur = max(0.0, (sb - sa).total_seconds())
        if sdur < MIN_EMBED_S:
            continue
        try:
            x = await anyio.to_thread.run_sync(_cut_pcm, sa, sb, dev, piece_cache, limiter=threads.MEDIA)
        except Exception as exc:
            if _is_missing_object(exc):
                with db.tx() as t:
                    _mark_job(t, dev, sid, jver, "skipped", "audio_missing")
                return None, False
            if isinstance(exc, (store.Unreachable, audio.DecoderTerminated)):
                tries = int(job["tries"]) + 1
                delay = _backoff_delay(RETRY_BACKOFF_S[0], RETRY_BACKOFF_S[1], tries)
                log.warning("%s voiceprint audio read deferred (%s, try %d): %r", dev, sid, tries, exc)
                with db.tx() as t:
                    _schedule_retry(t, dev, sid, jver, tries, delay, type(exc).__name__)
                return None, False
            raise
        if x is None or not len(x):
            continue
        had_any_audio = True
        if len(x) >= SR // 40 and music_fn is not None:
            try:
                if await _invoke_infer(
                    "music",
                    music_fn,
                    x,
                    dev=dev,
                    voice_stamp=voice_stamp,
                    stop_event=stop_event,
                    sid=sid,
                    jver=jver,
                    expected_status="pending",
                    start_iso=rdict["start"],
                ):
                    heard_music = True
            except compute.Stopping:
                raise
            except _PolicyTransient as exc:
                log.warning("%s voiceprint policy transiently unavailable (%s); deferring batch", dev, exc.reason)
                return None, True
            except _PolicyDenied:
                _skip_all_pending("policy_disabled")
                return None, True
            except _BatchAborted:
                T().voiceprint_cache.pop(dev, None)
                return None, True
            except _CutoffRestricted:
                with db.tx() as t:
                    _mark_job(t, dev, sid, jver, "skipped", "cutoff_restricted")
                return None, False
            except _JobStale:
                return None, False
        if len(x) < SR // 10:
            continue

        try:
            emb = await _invoke_infer(
                "embed",
                embed_fn,
                x,
                dev=dev,
                voice_stamp=voice_stamp,
                stop_event=stop_event,
                sid=sid,
                jver=jver,
                expected_status="pending",
                start_iso=rdict["start"],
            )
        except compute.Stopping:
            raise
        except _PolicyTransient as exc:
            log.warning("%s voiceprint policy transiently unavailable (%s); deferring batch", dev, exc.reason)
            return None, True
        except _PolicyDenied:
            _skip_all_pending("policy_disabled")
            return None, True
        except _BatchAborted:
            T().voiceprint_cache.pop(dev, None)
            return None, True
        except _CutoffRestricted:
            with db.tx() as t:
                _mark_job(t, dev, sid, jver, "skipped", "cutoff_restricted")
            return None, False
        except _JobStale:
            return None, False
        except compute.InferRetryLater as exc:
            with db.tx() as t:
                _schedule_retry(t, dev, sid, jver, int(job["tries"]), max(0.05, exc.wait_s), "infer_backoff")
            return None, False
        except Exception as exc:
            root = threads.first(exc)
            # Re-check policy/stamp once so a wipe or transient policy outage during failure never corrupts status.
            pstate_after, _, stamp_after = _snapshot_policy()
            if pstate_after == "transient":
                return None, True
            if pstate_after == "deny":
                _skip_all_pending("policy_disabled")
                return None, True
            if stamp_after != voice_stamp:
                T().voiceprint_cache.pop(dev, None)
                return None, True
            reason = compute.sample_error_reason(root)
            tries = int(job["tries"]) + 1
            if reason is not None:
                limit = max(1, SAMPLE_ERROR_TRIES)
                if tries < limit:
                    delay = _backoff_delay(SAMPLE_ERROR_BACKOFF_S[0], SAMPLE_ERROR_BACKOFF_S[1], tries)
                    log.warning(
                        "%s voiceprint sample error (%s, try %d/%d) on %s, retrying in %.0f s: %r",
                        dev, reason, tries, limit, sid, delay, root,
                    )
                    with db.tx() as t:
                        _schedule_retry(t, dev, sid, jver, tries, delay, f"sample_error:{reason}")
                else:
                    log.error(
                        "%s voiceprint sample error (%s) after %d tries on %s; keeping ASR text without voiceprint: %r",
                        dev, reason, tries, sid, root,
                    )
                    with db.tx() as t:
                        _mark_job(t, dev, sid, jver, "skipped", f"sample_error:{reason}")
                return None, False
            # Transient inference error (5xx / network / timeout): never give up, keep retrying with clamped backoff.
            delay = _backoff_delay(RETRY_BACKOFF_S[0], RETRY_BACKOFF_S[1], tries)
            log.warning("%s voiceprint embed failed on %s (try %d), retrying in %.0f s: %r",
                        dev, sid, tries, delay, root)
            with db.tx() as t:
                _schedule_retry(t, dev, sid, jver, tries, delay, type(root).__name__)
            return None, False

        seg_entries.append((sdef, np.asarray(emb, np.float32)))
        seg_weights.append(max(0.1, sdur))

    if not had_any_audio:
        with db.tx() as t:
            _mark_job(t, dev, sid, jver, "skipped", "audio_missing")
        return None, False

    row_emb = None
    if seg_entries:
        if len(seg_entries) == 1:
            row_emb = seg_entries[0][1]
        else:
            row_emb = _unit(
                np.average([np.asarray(e, np.float64) for _, e in seg_entries], axis=0, weights=seg_weights)
            ).astype(np.float32)

    return {
        "id": sid,
        "rowid": rdict["rowid"],
        "start": rdict["start"],
        "end": rdict["end"],
        "dur": dur,
        "emb": row_emb,
        "seg_embs": seg_entries,
        "music": heard_music,
        "engine_speaker": job.get("engine_speaker"),
        "piece_key": job.get("piece_key"),
        "session_id": job.get("session_id"),
        "allow_owner": int(job.get("allow_owner", 1)),
        "job_version": jver,
        "expected_speaker": job.get("initial_speaker"),
        "pending": True,
    }, False


async def process_pending_once(*, device: str | None = None, now: float | None = None) -> int:
    """Process one ready batch from `voiceprint_jobs`. Returns number of jobs resolved or retried."""
    _check_tenant_alive()
    _maybe_prune_terminal_jobs()
    evict_tenant_cache()

    now_s = time.time() if now is None else float(now)
    pstate, decision, voice_stamp = _snapshot_policy()
    if pstate == "transient":
        log.warning("voiceprint policy transiently unavailable (%s); keeping jobs pending", decision.reason)
        return 0
    if pstate == "deny" or voice_stamp is None:
        return _skip_all_pending("policy_disabled")

    embed_fn = state.get("embed")
    if embed_fn is None:
        return 0

    dev, conv, batch = _select_batch(now_s, device=device)
    if not batch or dev is None:
        return 0

    eligible: list[tuple[dict, dict]] = []
    pre_resolved = 0
    with db.tx() as t:
        for job in batch:
            jver = int(job.get("job_version", 1))
            sid = job["sentence_id"]
            if not _job_still_pending(dev, sid, jver, t):
                continue
            row = t.execute(
                "SELECT rowid, id, start, end, speaker, speaker_confidence, speaker_manual, music, source, text "
                "FROM sentences WHERE id = ? AND source = ?",
                (sid, dev),
            ).fetchone()
            if row is None:
                if _mark_job(t, dev, sid, jver, "skipped", "deleted"):
                    pre_resolved += 1
                continue
            rdict = dict(row)
            if not voiceprints.may_extract_at(rdict["start"], decision=decision):
                if _mark_job(t, dev, sid, jver, "skipped", "cutoff_restricted"):
                    pre_resolved += 1
                continue
            if int(rdict.get("speaker_manual") or 0) != 0 or rdict.get("speaker") != job.get("initial_speaker"):
                if _mark_job(t, dev, sid, jver, "done", "manual_preserved"):
                    pre_resolved += 1
                continue
            eligible.append((job, rdict))

    if not eligible:
        return pre_resolved

    music_fn = state.get("music")
    stop_event = T().stop_event
    piece_cache: dict = {}
    computed: list[dict] = []
    handled = pre_resolved

    for job, rdict in eligible:
        try:
            item, abort_batch = await _process_single_job(
                dev, job, rdict, voice_stamp, embed_fn, music_fn, piece_cache, stop_event
            )
        except compute.Stopping:
            raise
        except Exception as exc:
            # Isolate unexpected per-row error so it never stalls other rows in this batch.
            jver = int(job.get("job_version", 1))
            tries = int(job["tries"]) + 1
            delay = _backoff_delay(RETRY_BACKOFF_S[0], RETRY_BACKOFF_S[1], tries)
            log.exception("%s unexpected error backfilling %s (try %d); deferring", dev, job["sentence_id"], tries)
            with db.tx() as t:
                _schedule_retry(t, dev, job["sentence_id"], jver, tries, delay, type(exc).__name__)
            handled += 1
            continue
        if abort_batch:
            return handled
        if item is None:
            handled += 1
            continue
        computed.append(item)

    if not computed:
        return handled

    _check_tenant_alive()
    pstate, decision, cur_stamp = _snapshot_policy()
    if pstate == "transient":
        return handled
    if pstate == "deny":
        return handled + _skip_all_pending("policy_disabled")
    if cur_stamp != voice_stamp:
        T().voiceprint_cache.pop(dev, None)
        return handled

    cached_prev = _compatible_cached(dev, conv, batch, voice_stamp)
    seen_ids = {it["id"] for it in computed} | {it["id"] for it in cached_prev}
    try:
        reconstructed = await _reconstruct_done_peers(
            dev, conv, batch, seen_ids, voice_stamp, decision, embed_fn, piece_cache, stop_event
        )
    except compute.Stopping:
        raise
    except _PolicyDenied:
        return handled + _skip_all_pending("policy_disabled")
    except _BatchAborted:
        T().voiceprint_cache.pop(dev, None)
        return handled
    except _PeerRetryNeeded as exc:
        log.warning("%s peer reconstruction deferred (%s); keeping batch pending", dev, exc.reason)
        with db.tx() as t:
            for item in computed:
                job_meta = next((j for j in batch if j["sentence_id"] == item["id"]), None)
                tries = int(job_meta["tries"]) + 1 if job_meta else 1
                delay = max(exc.delay_s, _backoff_delay(RETRY_BACKOFF_S[0], RETRY_BACKOFF_S[1], tries))
                _schedule_retry(t, dev, item["id"], int(item["job_version"]), tries, delay, exc.reason)
        return handled

    combined = sorted(
        [
            *reconstructed,
            *({**it, "pending": False} for it in cached_prev),
            *computed,
        ],
        key=lambda it: (it["start"], int(it.get("rowid") or 0)),
    )
    del reconstructed

    updated_rows: list[dict] = []
    affected_convs: set[str] = set()
    refreshed_cache_items: list[dict] = []
    committed = False

    # Re-verify participating items before clustering and inside writeback tx; if any item was
    # concurrently replayed/mutated while clustering ran, discard polluted labels and recompute cleanly.
    for _attempt in range(2):
        _check_tenant_alive()
        con_now = db.conn()
        valid_combined = [it for it in combined if _item_still_valid(con_now, dev, it) is not None]
        if not any(it.get("pending") for it in valid_combined):
            return handled
        combined = valid_combined

        pstate, decision, cur_stamp = _snapshot_policy()
        if pstate == "transient":
            return handled
        if pstate == "deny":
            return handled + _skip_all_pending("policy_disabled")
        if cur_stamp != voice_stamp:
            T().voiceprint_cache.pop(dev, None)
            return handled

        owner_bank, people_bank = voiceprints.matching_banks(decision)
        eff_people = people_bank if voice_stamp[2] else {}
        labels, confs = await anyio.to_thread.run_sync(
            _relabel_with_confidence, combined, owner_bank, eff_people, limiter=threads.INFER
        )
        candidates = [
            {"speaker": lab, "speaker_confidence": conf}
            for lab, conf in zip(labels, confs)
        ]
        voiceprints.filter_labels(candidates, voice_stamp, decision=decision)

        attempt_updated: list[dict] = []
        attempt_convs: set[str] = set()
        attempt_cache: deque[dict] = deque(maxlen=diarist.KEEP)
        attempt_handled = 0
        group_diverged = False

        # Evaluate policy ONCE outside the write transaction before committing.
        pstate_pre, decision_pre, stamp_pre = _snapshot_policy()
        if pstate_pre == "transient":
            return handled
        if pstate_pre == "deny":
            return handled + _skip_all_pending("policy_disabled")
        if stamp_pre != voice_stamp:
            T().voiceprint_cache.pop(dev, None)
            return handled

        with db.tx() as t:
            _check_tenant_alive()
            # Inside the SQLite write transaction, verify ONLY local DB generation & pending cleanup
            # (never invoke external policy callbacks while holding a write lock).
            if voiceprints.clear_generation() != voice_stamp[0] or voiceprints.cleanup_pending():
                T().voiceprint_cache.pop(dev, None)
                return handled

            # Group-wide consistency gate: verify EVERY item that voted in `combined` is still intact
            # before mutating ANY row in the group (prevents a concurrently replayed row from polluting peers).
            live_rows: list[dict] = []
            for item in combined:
                r_live = _item_still_valid(t, dev, item)
                if r_live is None:
                    group_diverged = True
                    break
                live_rows.append(r_live)
            if group_diverged:
                continue

            open_conv = db.kv(f"open_conversation:{dev}", t)
            open_dirty = False
            open_by_id = {s["id"]: s for s in (open_conv or {}).get("sentences") or [] if s.get("id")}

            for item, cand, row in zip(combined, candidates, live_rows):
                jver = int(item.get("job_version", 1))
                cur_speaker = row["speaker"]
                cur_conf = row["speaker_confidence"]
                cur_manual = int(row["speaker_manual"] or 0)
                expected = item["expected_speaker"]
                if cur_manual != 0 or cur_speaker != expected:
                    if item["pending"] and _mark_job(t, dev, item["id"], jver, "done", "manual_preserved"):
                        attempt_handled += 1
                    continue

                new_speaker = cand["speaker"]
                new_conf = cand["speaker_confidence"]
                if int(item.get("allow_owner", 1)) == 0 and new_speaker == "我":
                    new_speaker, new_conf = "S?", 0.0
                new_music = 1 if item["music"] else row["music"]
                row_changed = (
                    (new_speaker != cur_speaker)
                    or (new_music != row["music"])
                    or (new_conf != cur_conf)
                )

                if item["pending"] or row_changed:
                    res = t.execute(
                        "UPDATE sentences SET speaker = ?, speaker_confidence = ?, "
                        "music = CASE WHEN ? THEN 1 ELSE music END "
                        "WHERE rowid = ? AND id = ? AND source = ? AND speaker_manual = 0 AND speaker IS ?",
                        (new_speaker, new_conf, 1 if item["music"] else 0, row["rowid"], item["id"], dev, expected),
                    )
                    if res.rowcount and row_changed:
                        attempt_updated.append({
                            "id": item["id"],
                            "start": row["start"],
                            "end": row["end"],
                            "speaker": new_speaker,
                            "speaker_confidence": new_conf,
                            "music": new_music,
                        })
                        if item["id"] in open_by_id:
                            open_by_id[item["id"]]["speaker"] = new_speaker
                            open_by_id[item["id"]]["speaker_confidence"] = new_conf
                            if new_music:
                                open_by_id[item["id"]]["music"] = 1
                            open_dirty = True
                        owner_conv = _conv_for(dev, row["start"], t)
                        if owner_conv is not None:
                            attempt_convs.add(owner_conv["id"])

                if item["pending"]:
                    if T().seg_emb and voice_stamp[2] and item.get("seg_embs"):
                        _write_seg_embs(t, dev, row, row["rowid"], item["seg_embs"], decision=decision_pre)
                    if _mark_job(t, dev, item["id"], jver, "done", None):
                        attempt_handled += 1

                attempt_cache.append({
                    "id": item["id"],
                    "rowid": row["rowid"],
                    "start": item["start"],
                    "end": item["end"],
                    "dur": item["dur"],
                    "emb": item["emb"],
                    "seg_embs": [],
                    "music": bool(new_music),
                    "engine_speaker": item["engine_speaker"],
                    "piece_key": item.get("piece_key"),
                    "session_id": item.get("session_id"),
                    "allow_owner": int(item.get("allow_owner", 1)),
                    "job_version": jver,
                    "expected_speaker": new_speaker,
                })

            if open_dirty and open_conv is not None:
                db.put_kv(f"open_conversation:{dev}", open_conv, t)

            # Lightweight conversation participant refresh (no summary re-queue, no push dispatch).
            for cid in attempt_convs:
                c = db.conversation(cid)
                if not c:
                    continue
                recs = db.conversation_records(c)
                participants = sorted(
                    {r["speaker"] for r in recs if r["speaker"] and r["speaker"] not in IGNORE},
                    key=str,
                )
                if participants != c["participants"]:
                    t.execute(
                        "UPDATE conversations SET participants = ? WHERE id = ?",
                        (json.dumps(participants, ensure_ascii=False), cid),
                    )
            committed = True

        if committed:
            handled += attempt_handled
            updated_rows = attempt_updated
            affected_convs = attempt_convs
            refreshed_cache_items = list(attempt_cache)
            break

    if not committed:
        return handled

    # Keep cache strictly scoped to open/unfinished conversations and bounded within tenant memory budget.
    if conv is not None and not db.has_pending_voiceprints(dev, conv["start"], conv["end"]):
        remaining = [
            it for it in refreshed_cache_items
            if not (conv["start"] <= it["start"] <= conv["end"])
        ]
        if remaining:
            T().voiceprint_cache[dev] = {"stamp": voice_stamp, "items": remaining[-diarist.KEEP:], "at": time.monotonic()}
        else:
            T().voiceprint_cache.pop(dev, None)
    elif refreshed_cache_items:
        T().voiceprint_cache[dev] = {
            "stamp": voice_stamp,
            "items": refreshed_cache_items[-diarist.KEEP:],
            "at": time.monotonic(),
        }
    evict_tenant_cache()

    if updated_rows:
        T().speakers["at"] = 0.0
        lo = min(r["start"] for r in updated_rows)
        hi = iso(dt.datetime.fromisoformat(max(r["start"] for r in updated_rows)) + dt.timedelta(milliseconds=1))
        fresh_rows = db.sentences(lo, hi, source=dev)
        await ws.broadcast({"type": "final", "device": dev, "from": lo, "to": hi, "rows": fresh_rows})
    for cid in affected_convs:
        if fresh_conv := db.conversation(cid):
            # Include existing summary so Live.vue's full-object replacement never reverts a finished title to pending.
            await ws.broadcast({"type": "conversation", **fresh_conv, "summary": db.summary(cid)})

    return handled


def _next_wait_s(default_s: float) -> float:
    row = db.conn().execute(
        "SELECT MIN(next_at) FROM voiceprint_jobs WHERE status = 'pending'"
    ).fetchone()
    if row is None or row[0] is None:
        return default_s
    return max(0.05, min(default_s, float(row[0]) - time.time()))


async def loop() -> None:
    """Tenant-scoped background worker consuming `voiceprint_jobs` across restarts."""
    while True:
        try:
            _check_tenant_alive()
            await tenant.wait_processing(park_on_drain=True)
            processed = await process_pending_once()
        except compute.TenantStopping:
            return
        except compute.Stopping:
            cur = tenant.current.get(None)
            if cur is not None and (cur.closed or cur.stop_event.is_set()) and not compute.STOP.is_set():
                return
            raise
        except Exception:
            log.exception("voiceprint_backfill batch failed")
            await anyio.sleep(POLL_INTERVAL_S)
            continue
        if processed > 0:
            await anyio.lowlevel.checkpoint()
            continue
        wait_s = _next_wait_s(POLL_INTERVAL_S)
        t = T()
        if t.voiceprint_wake.is_set():
            t.voiceprint_wake = anyio.Event()
        with anyio.move_on_after(wait_s):
            await t.voiceprint_wake.wait()
        if t.voiceprint_wake.is_set():
            t.voiceprint_wake = anyio.Event()
