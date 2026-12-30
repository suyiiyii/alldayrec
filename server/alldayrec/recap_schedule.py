"""Account-local recap scheduling, cached results and bounded recovery of stale days."""
import datetime as dt
import json
import logging
import os

import anyio

from alldayrec import account_time, db, recap, simultaneous, tenant
from alldayrec.tenant import T

log = logging.getLogger("live")


RECAP_AT = os.environ.get("RECAP_AT", "07:00")  # account wall clock. An explicit empty string disables automatic recaps.
RECAP_RETRY_DELAYS = (60, 300, 1800)
RECAP_PENDING_DAYS = 7  # revisit only dates that actually reached the scheduler


def _recap_lock():
    t = T()
    if t.recap_lock is None:
        t.recap_lock = anyio.Lock()
    return t.recap_lock


async def write_recap(day: str, *, automatic=False, now_s=None) -> dict | None:
    """Serialize retries, manual requests and the morning job. Never commit yesterday's old input over new data."""
    clock = account_time.clock()
    lock = _recap_lock()
    waiting = lock.locked()
    async with lock:
        if account_time.clock() != clock:
            return None
        old = recap.cached(day, clock)
        pending_key = f"recap_pending:{day}"
        pending_day = db.kv(pending_key)
        recovering = bool(pending_day and recap.in_zone(pending_day, clock))
        partial = False
        if automatic:
            if old and not old.get("stale") and not recovering:
                return old
            if now_s is None:
                now_s = clock.now().timestamp()
            _, members = simultaneous.daily(*clock.bounds(day))
            raw = members.values()
            partial = any(map(recap.waiting, raw))
            today = dt.datetime.fromtimestamp(now_s, clock.account or clock.storage).date()
            recent = 0 < (today - dt.date.fromisoformat(day)).days <= RECAP_PENDING_DAYS
            if partial and recent and not recovering:
                db.put_kv(pending_key, {"timezone": clock.name})
            if partial and not any(not recap.waiting(c) and c["summary"].get("title") for c in raw):
                return old
        version = recap.version(day)
        if (automatic or waiting) and old and old.get("input_version") == version and not old.get("stale"):
            if recovering and not partial:
                with db.tx() as c:
                    c.execute("DELETE FROM kv WHERE key=?", (pending_key,))
                    if old.pop("partial", None):
                        db.put_kv(f"recap:{day}", old, c)
            return old
        retry_key = f"recap_retry:{day}"
        owner = T()
        prior_retry = None
        if automatic:
            if owner.draining:
                return old
            if (db.kv(f"recap_empty:{day}") or {}).get("input_version") == version:
                if recovering and not partial:
                    db.conn().execute("DELETE FROM kv WHERE key=?", (pending_key,))
                return None
            prior_retry = db.kv(retry_key)
            retry = prior_retry or {}
            if retry.get("input_version") != version:
                retry = {"tries": 0, "next": 0}
            if retry["tries"] >= len(RECAP_RETRY_DELAYS):
                if not retry.get("logged"):
                    db.put_kv(retry_key, {**retry, "logged": True})
                    log.warning("recap %s: stopped after %d attempts (interrupted)", day, retry["tries"])
                return old
            if now_s < retry["next"]:
                return old
            # Charge before sending, including a process restart after provider acceptance.
            tries = retry["tries"] + 1
            attempt = {"input_version": version, "revision": db.kv(f"recap_revision:{day}") or 0,
                       "tries": tries, "next": now_s + RECAP_RETRY_DELAYS[tries - 1]}
            with db.tx() as c:
                db.put_kv(retry_key, attempt, c)
                if recent and not old and not recovering:
                    db.put_kv(pending_key, {"timezone": clock.name}, c)
        if automatic:
            owner.active_batches += 1
        try:
            try:
                result = await recap.make(day)
            except tenant.TenantDraining:
                if not automatic:
                    raise
                db.put_kv(retry_key, prior_retry)
                return old
            except Exception as exc:
                if not automatic:
                    raise
                if owner.draining:
                    db.put_kv(retry_key, prior_retry)
                    return old
                exhausted = tries == len(RECAP_RETRY_DELAYS)
                db.put_kv(retry_key, {**attempt, "error": type(exc).__name__, "logged": exhausted})
                if exhausted:
                    log.warning("recap %s: stopped after %d attempts (%s)", day, tries, type(exc).__name__)
                return old
            with db.tx() as c:
                if recap.version(day) != version:
                    return recap.cached(day, account_time.clock())
                if result:
                    result = {**result, "timezone": clock.name, "input_version": version}
                    if partial:
                        result["partial"] = True
                    db.put_kv(f"recap:{day}", result, c)
                    c.execute("DELETE FROM kv WHERE key=?", (f"recap_empty:{day}",))
                else:
                    if old:
                        c.execute("DELETE FROM kv WHERE key=?", (f"recap:{day}",))
                    db.put_kv(f"recap_empty:{day}", {"input_version": version, "timezone": clock.name}, c)
                db.put_kv(retry_key, None, c)
                if automatic and not partial:
                    c.execute("DELETE FROM kv WHERE key=?", (pending_key,))
            return result
        finally:
            if automatic:
                owner.active_batches -= 1


async def refresh_stale_recaps(now: dt.datetime | None = None):
    """Regenerate only affected cached days. Changing zones never initiates a historical backfill."""
    clock = account_time.clock()
    local = clock.now(now)
    now_s = local.timestamp()
    first = (local.date() - dt.timedelta(days=RECAP_PENDING_DAYS)).isoformat()
    db.conn().execute("DELETE FROM kv WHERE key GLOB 'recap_pending:*' AND key < ?", ("recap_pending:" + first,))
    stale = db.conn().execute("SELECT key,value FROM kv WHERE (key GLOB 'recap:*' OR key GLOB 'recap_empty:*') "
                              "AND json_extract(value,'$.stale')=1 OR key GLOB 'recap_pending:*'").fetchall()
    days = {key.split(":", 1)[1] for key, body in stale if recap.in_zone(json.loads(body), clock)}
    for day in sorted(days, reverse=True):
        if account_time.clock() != clock or T().draining:
            return
        await write_recap(day, automatic=True, now_s=now_s)


async def recap_tick(now: dt.datetime | None = None):
    if not RECAP_AT or T().draining or not await tenant.processing_allowed():
        return
    local = account_time.clock().now(now)
    if local.time() >= dt.time.fromisoformat(RECAP_AT):
        yesterday = (local.date() - dt.timedelta(days=1)).isoformat()
        await write_recap(yesterday, automatic=True, now_s=local.timestamp())
    await refresh_stale_recaps(local)


async def recap_loop():
    """Poll the account wall clock, including travel, skipped hours and repeated hours."""
    while True:
        if T().draining:
            await anyio.sleep_forever()
        await recap_tick()
        if T().draining:
            await anyio.sleep_forever()
        await anyio.sleep(60)
