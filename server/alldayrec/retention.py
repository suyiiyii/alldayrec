"""Expire a tenant's audio by acquisition time, independently of summaries and transcription.

First remove eligible index rows and record unreferenced paths in one durable transaction.
Object I/O follows outside the write transaction. An interrupted or failed DELETE is retried
on the next pass (including after restart), never reported as a successful deletion.
"""
import datetime as dt
import logging
import math
import time
from contextlib import nullcontext

import anyio

from alldayrec import audio, db, seal, store
from alldayrec.tenant import T

log = logging.getLogger("live")
_UNSET = object()
DAY_MS = 86400_000
# At 16 kHz an integer sample boundary is exactly representable in fractional ms.
# Earlier uploads do not have a samples count, so keep their stored ms precision.
_SAMPLES_PER_MS = audio.SR // 1000
_PIECE_END = (f"start_ms + CASE WHEN samples > 0 THEN samples / {_SAMPLES_PER_MS}.0 "
              "ELSE round(seconds * 1000) END")


def _key(path: str) -> str:
    return seal.logical_path(path)


def _eligibility(c, device, cutoff, *, zero, voices_since, protect_pending_voiceprints=False):
    """Read each cursor once per path, not once per second of an hour-long recording."""
    if not device:
        return lambda _a, _b: False
    fin = db.kv(f"finalized_to:{device}", c)
    if fin:
        # Segmenter.time_at stores a microsecond timestamp. Recover the originating
        # sample as Segmenter.sample_at does, without rounding either end to whole ms.
        last_sample = round(dt.datetime.fromisoformat(fin).timestamp() * audio.SR)
        cutoff = min(cutoff, last_sample / _SAMPLES_PER_MS)
    elif zero:
        return lambda _a, _b: False  # never guess progress for zero-day retention
    opened = db.kv(f"open_conversation:{device}", c)
    if opened:
        cutoff = min(cutoff, db.ms(opened["start"]))
    hold = db.kv(f"hold:{device}", c)
    if hold and not hold.get("released"):
        cutoff = min(cutoff, hold["at"])
    # Failed late spans can still be requeued. A partial overlap blocks the entire upload.
    blocked = c.execute("SELECT start_ms, end_ms FROM late_spans WHERE device=? AND status!='done' AND start_ms<?",
                        (device, cutoff)).fetchall()
    if voices_since:
        blocked.extend((db.ms(a), db.ms(b)) for a, b in c.execute(
            "SELECT c.start,c.end FROM conversations c WHERE c.device=? AND c.start>=? "
            "AND NOT EXISTS (SELECT 1 FROM voices v WHERE v.conv=c.id)", (device, voices_since)))
    if protect_pending_voiceprints:
        # Pending async voiceprint jobs are protected regardless of age until they reach a terminal state.
        blocked.extend((db.ms(a), db.ms(b)) for a, b in c.execute(
            "SELECT sentence_start, sentence_end FROM voiceprint_jobs WHERE device=? AND status='pending'",
            (device,)))

    def ready(start, end):
        if end > cutoff or any(a < end and b > start for a, b in blocked):
            return False
        if fin:
            return True
        # Historical archives may predate the cursor. Require full containment.
        lo = dt.datetime.fromtimestamp(start / 1000).isoformat(timespec="milliseconds")
        hi = dt.datetime.fromtimestamp(math.ceil(end) / 1000).isoformat(timespec="milliseconds")
        return c.execute("SELECT 1 FROM conversations WHERE device=? AND start<=? AND end>=? LIMIT 1",
                         (device, lo, hi)).fetchone() is not None

    return ready


def _expire(path, cutoff, days, *, voices_since, protect_pending_voiceprints=False, check_policy, dry, reader):
    """Recheck both indexes and the policy under the write lock before detaching a path."""
    key = _key(path)
    with audio._append, (nullcontext(reader or db.conn()) if dry else db.tx(durable=True)) as c:
        if check_policy and db.audio_retention_days(c) != days:
            return None
        r = c.execute("SELECT * FROM store_objects WHERE path=?", (key,)).fetchone()
        if r is not None and (r["state"] == "sealing" or r["intent"] or
                              (store.is_remote(path) and r["late_bytes"])):
            return None  # the merge needs the previous object, including until its intent is resolved

        checks = {}

        def expired(device, start, end):
            if device not in checks:
                checks[device] = _eligibility(
                    c, device, cutoff, zero=days == 0, voices_since=voices_since,
                    protect_pending_voiceprints=protect_pending_voiceprints,
                )
            return checks[device](start, end)

        legacy = c.execute("SELECT a.conv_id, a.part, COALESCE(a.device, c.device), a.start_ms, a.end_ms "
                           "FROM conversation_audio a LEFT JOIN conversations c ON c.id = a.conv_id WHERE a.path=?",
                           (path,)).fetchall()
        pieces = c.execute(f"SELECT device, start_ms, {_PIECE_END} FROM pieces WHERE path=?",
                           (path,)).fetchall()
        ca = [(cid, part) for cid, part, dev, a, b in legacy if expired(dev, a, b)]
        gone = [(dev, a) for dev, a, b in pieces if expired(dev, a, b)]
        skipped = sum(row[-1] <= cutoff for row in legacy + pieces) - len(ca) - len(gone)
        unreferenced = bool(ca or gone) and len(ca) == len(legacy) and len(gone) == len(pieces)
        if not dry:
            c.executemany("DELETE FROM conversation_audio WHERE conv_id=? AND part=?", ca)
            c.executemany("DELETE FROM pieces WHERE device=? AND start_ms=?", gone)
            c.executemany("DELETE FROM cold_starts WHERE device=? AND start_ms=?", gone)
            if r is not None and path.startswith("staging/") and gone:
                # Recount after retiring staged audio, including when zero-day policy disables merges.
                later = seal.staged(r)
                times = [x["received_ms"] for x in later]
                c.execute("UPDATE store_objects SET late_first=?, late_last=?, late_bytes=? WHERE path=?",
                          (min(times, default=None), max(times, default=None), sum(x["size"] for x in later), key))
            if unreferenced:
                c.execute("INSERT OR IGNORE INTO audio_retention_pending(path) VALUES (?)", (path,))
                if r is not None and ((path == key and r["state"] in ("open", "local"))
                                      or (store.is_remote(path) and r["state"] == "sealed"
                                          and store.strip_remote(path) == (r["obj_path"] or r["path"]))):
                    c.execute("DELETE FROM store_objects WHERE path=?", (key,))
        return len(ca), len(gone), skipped, unreferenced, sum(not x[2] and x[4] <= cutoff for x in legacy)


def _drain(out):
    paths = db.conn().execute("SELECT path FROM audio_retention_pending ORDER BY path").fetchall()
    if not paths:
        return
    # A trim's copy is the checksum witness until the backup-gated original purge succeeds.
    protected = {p for row in db.conn().execute("SELECT path,copy FROM trims WHERE state IN ('trimmed','purging')") for p in row}
    for (path,) in paths:
        if T().closed:
            break
        if path in protected:
            out["deferred_paths"].append(path)
            log.warning("retention: waiting for trim purge before releasing %s", path)
            continue
        try:
            with seal.lock(_key(path)):
                # A new local upload may already use the same name. The previous store_objects
                # row was retired with the index. Do not delete the replacement's metadata.
                deleted = audio.delete_unreferenced_audio(path, forget_store_row=False)
                with db.tx(durable=True) as t:
                    t.execute("DELETE FROM audio_retention_pending WHERE path=?", (path,))
                if deleted:
                    out["paths"].append(path)
        except Exception as exc:
            log.warning("retention: will retry %s: %s", path, exc)
            out["failed_paths"].append(path)


def enforce_audio_retention(now_ms=None, *, retention_days=_UNSET, require_voiced=False, dry=False, reader=None):
    """Enforce the selected retention period. No setting means forever. CLI and worker share this path."""
    if reader is not None and not dry:
        raise ValueError("A read-only connection is valid only for previews")
    if not dry and db.conn().in_transaction:
        raise RuntimeError("Audio retention cannot run inside another transaction")
    days = db.audio_retention_days(reader) if retention_days is _UNSET else db.normalize_audio_retention(retention_days)
    out = {"retention_days": days, "mode": "forever" if days is None else f"{days}d",
           "deleted_conv_audio": 0, "deleted_pieces": 0, "skipped_unfinalized": 0, "skipped_no_device": 0,
           "paths": [], "failed_paths": [], "deferred_paths": []}
    if days is not None:
        now = int(time.time() * 1000) if now_ms is None else int(now_ms)
        cutoff = now - days * DAY_MS
        voices_since = None
        if require_voiced:
            # Same horizon as voices_loop: older imports will never get new voice samples.
            voices_since = (dt.datetime.fromtimestamp(now / 1000).date() - dt.timedelta(days=3)).isoformat()
        paths = (reader or db.conn()).execute(
            f"SELECT path FROM pieces WHERE start_ms<? AND {_PIECE_END}<=? "
            "UNION SELECT path FROM conversation_audio WHERE end_ms<=? ORDER BY path DESC",
            (cutoff, cutoff, cutoff),
        ).fetchall()  # staging/ before s3: so a final stage can unblock its object in the same pass
        for (path,) in paths:
            if T().closed:
                break
            with seal.lock(_key(path)):
                if not dry and store.is_remote(path):
                    try:
                        seal.release_leftovers(_key(path))
                    except OSError as exc:
                        log.warning("retention: will retry local cleanup for %s: %s", path, exc)
                        out["failed_paths"].append(path)
                        continue
                result = _expire(path, cutoff, days, voices_since=voices_since,
                                 protect_pending_voiceprints=bool(require_voiced),
                                 check_policy=retention_days is _UNSET, dry=dry, reader=reader)
            if result:
                ca, pieces, skipped, last, no_device = result
                out["skipped_no_device"] += no_device
                out["deleted_conv_audio"] += ca
                out["deleted_pieces"] += pieces
                out["skipped_unfinalized"] += skipped
                if dry and last:
                    out["paths"].append(path)
    if out["skipped_no_device"]:
        log.warning("retention: %d legacy archives without a source device, cannot verify finalization",
                    out["skipped_no_device"])
    if not dry:
        _drain(out)
    out["deleted_objects"] = len(out["paths"])
    return out


def step():
    from alldayrec import core, trim, voiceprints

    days = db.audio_retention_days()
    if days is None and not db.conn().execute("SELECT 1 FROM audio_retention_pending LIMIT 1").fetchone():
        return None
    need_voices = days == 0 and bool(core.state.get("embed")) and voiceprints.policy_allows_or_transient()
    try:
        with trim.lock():
            return enforce_audio_retention(require_voiced=need_voices)
    except SystemExit as exc:  # trim.lock: another cleanup/adoption holds this tenant's file lock
        log.info("retention deferred: %s", exc)
        return None


async def loop():
    """Lifetime follows run_tenant. Blocking storage operations execute off the event loop."""
    previous, due = None, 0.0
    while True:
        # Check for policy changes each minute. Avoid an hourly scan every minute for 30/90 days.
        if time.monotonic() >= due or db.audio_retention_days() != previous:
            result = await anyio.to_thread.run_sync(step)
            previous = result and result["retention_days"]
            due = time.monotonic() + (3600 if previous in (30, 90) and not result["failed_paths"] else 60)
        await anyio.sleep(60)
