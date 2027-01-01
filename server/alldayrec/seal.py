"""STORAGE=s3|dir: an hour file's life, from local disk into cold storage (store.py; docs: explanation/architecture).

1. Open: the hour being recorded is a local file, appended to and fsynced as with STORAGE=local (audio.save).
2. Sealed: once its hour is over and no piece has come for LOCAL_KEEP_MIN (default 10 min; legacy SEAL_IDLE_S), it is
   written whole to S3 or the mounted cold directory, verified (size and SHA-256), its rows pointed at the cold copy in
   one transaction, and only then deleted locally. An import (longer than audio.WHOLE_S) is a file of its own, sealed at
   once.
3. Late: a piece for an hour already sealed is appended to a local staging file (staging/.../<HH>.<gen>.<ext>) and
   answered at once; merge() later puts the cold copy's bytes and the staged pieces after them into a new version (S3:
   conditional If-Match overwrite of the same key; cold dir: new generation-tagged file <HH>.g<gen>.<ext> written with
   if_not_exists, verified by size and SHA-256, switched in SQLite, then old file deleted).

Crash-safe: before a write, its row in store_objects says what the cold copy is to be (intent: size, SHA-256, target,
the rows to move); after a crash a copy that matches it only needs the transaction, one that does not is written again.
Local, staging, and superseded generation files are deleted only after that transaction and only once no row points at
them. One seal or merge per hour at a time (lock()). Cold storage down or unmounted: uploads go on as ever (local only),
sealing and merging back off and retry, local disk grows (lr_store_local_bytes, lr_store_pending_seal).

Recordings from before STORAGE=s3|dir (local hour files no store_objects row knows) stay local till adopted:

    cd server && uv run python -m alldayrec.seal adopt --tenant ID --dry-run    # what it would hand over, and the bytes
    cd server && uv run python -m alldayrec.seal adopt --tenant ID [--limit N]

Run it with the instance's environment (STORAGE=s3|dir, S3_* or COLD_DIR) and time zone (hour file names are its wall
clock). It only gives each file a row due now, as placed() would have made it; the running instance's seal() then
moves, checks, points the rows at the cold copy and deletes the local file (within EVERY_S; a stopped one once
started). It holds trim.lock(): never beside a trim apply or purge of the tenant.
"""
import argparse
import contextlib
import datetime as dt
import json
import logging
import math
import os
import re
import sys
import tempfile
import threading
import time
from pathlib import PurePosixPath

import anyio
import anyio.to_thread

from alldayrec import audio
from alldayrec import db
from alldayrec import store
from alldayrec import tenant
from alldayrec.tenant import T

log = logging.getLogger("live")


def _resolve_seal_idle_s(env: dict[str, str] | None = None) -> int:
    """Resolve local retention wait before sealing (seconds). LOCAL_KEEP_MIN (minutes, default 10) wins over legacy
    SEAL_IDLE_S when both are set."""
    e = os.environ if env is None else env
    raw_min = e.get("LOCAL_KEEP_MIN", "").strip()
    if raw_min:
        val = float(raw_min)
        if not math.isfinite(val) or val < 0:
            raise ValueError(f"LOCAL_KEEP_MIN must be a non-negative number, not {raw_min!r}")
        return round(val * 60)
    raw_s = e.get("SEAL_IDLE_S", "").strip()
    if raw_s:
        val = int(raw_s)
        if val < 0:
            raise ValueError(f"SEAL_IDLE_S must be a non-negative integer, not {raw_s!r}")
        return val
    return 600


SEAL_IDLE_S = _resolve_seal_idle_s()  # an hour file is sealed this long after its last piece (and its hour's end)
MERGE_IDLE_S = int(os.environ.get("MERGE_IDLE_S", "90"))  # an hour's late pieces are merged once none has come for this long,
MERGE_MAX_BYTES = int(os.environ.get("MERGE_MAX_BYTES", str(32 * 1024 * 1024)))  # or they add up to this,
MERGE_MAX_S = int(os.environ.get("MERGE_MAX_S", "1800"))  # or the first of them came this long ago
EVERY_S = 30  # loop(): how often it looks
RETRY_MAX_S = 600  # a failed seal or merge is tried again 30 s, 60 s, ... up to this later

_locks = threading.Lock()  # T().store_locks
_GEN_SUFFIX = re.compile(r"\.g\d+$")


def on() -> bool:
    return store.STORAGE in ("s3", "dir")


def gen_path(path: str, gen: int) -> str:
    """Generation-tagged cold path for a non-ETag merge: chunks/.../10.ogg + gen 1 -> chunks/.../10.g1.ogg."""
    p = PurePosixPath(path)
    return str(p.with_name(f"{p.stem}.g{gen}{p.suffix}"))


def logical_path(path: str) -> str:
    """Map any piece path (s3:, cold:, staging/, or .g<N> generation cold file) back to its store_objects key."""
    if path.startswith("staging/"):
        return unstaged(path)[0]
    raw = store.strip_remote(path)
    p = PurePosixPath(raw)
    if _GEN_SUFFIX.search(p.stem):
        return str(p.with_name(_GEN_SUFFIX.sub("", p.stem) + p.suffix))
    return raw


def lock(path: str) -> threading.Lock:
    """The one seal or merge of path at a time, in this process."""
    with _locks:
        return T().store_locks.setdefault(path, threading.Lock())


def row(path: str):
    return db.conn().execute("SELECT * FROM store_objects WHERE path = ?", (path,)).fetchone()


def hour_start(ms: int) -> int:
    return int(dt.datetime.fromtimestamp(ms / 1000).replace(minute=0, second=0, microsecond=0).timestamp() * 1000)


def staging(path: str, gen: int) -> str:
    """The staging file of gen for the hour file path: staging/chunks/<device>/<date>/<HH>.<gen>.<ext>, its extension
    last (readers tell the codec by it)."""
    p = PurePosixPath(path)
    return f"staging/{p.with_suffix('')}.{gen}{p.suffix}"


def unstaged(path: str) -> tuple[str, int | None]:
    """(the hour file, the gen) of a staging file."""
    p = PurePosixPath(path.removeprefix("staging/"))
    stem, _, gen = p.stem.rpartition(".")
    return str(p.with_name(stem + p.suffix)), int(gen) if gen.isdigit() else None


def place(path: str, start_ms: int, size: int, whole: bool) -> str:
    """Where a piece of `path` (its hour file) goes; under audio._append. STORAGE=local: there. s3: an import (whole)
    to a file of its own; a piece of an hour sealed (or being sealed) to its staging file; else its hour file."""
    if not on():
        return path
    if whole:
        p = PurePosixPath(path)
        return str(p.with_name(f"{p.stem}.{start_ms}.{size}{p.suffix}"))  # a longer resend: another file, not a merge
    r = row(path)
    return path if r is None or r["state"] in ("open", "local") else staging(path, r["gen"])


def placed(t, path: str, start_ms: int, size: int, received: int, whole: bool):
    """The bookkeeping of a piece put at path (place), in the save's transaction t."""
    if not on():
        return
    if path.startswith("staging/"):
        t.execute("UPDATE store_objects SET late_first = coalesce(late_first, ?), late_last = ?, late_bytes = late_bytes + ? "
                  "WHERE path = ?", (received, received, size, unstaged(path)[0]))
        return
    h = hour_start(start_ms)
    seal_at = received if whole else max(h + 3600_000, received + SEAL_IDLE_S * 1000)
    # lo..hi: where the start of every row in it is (an hour either side: a clock set back, a DST hour twice)
    t.execute("INSERT INTO store_objects (path, lo_ms, hi_ms, state, seal_at) VALUES (?, ?, ?, 'open', ?) "
              "ON CONFLICT (path) DO UPDATE SET seal_at = max(seal_at, excluded.seal_at) WHERE state = 'open'",
              (path, h - 3600_000, h + 7200_000, seal_at))


INTENTS = 5  # the uploads under way kept: one may land after the next began (a PUT answered too late)


_MAX_SEAL_CONFLICTS = 16  # bounded fresh-generation attempts on cold-dir initial seal key collision


def matches(path: str, it: dict, h=False) -> str | bool | None:
    """Verify the remote copy at `path` matches the intent (size and SHA-256). On ETag-backed stores (S3), returns
    its non-empty ETag (raising store.NoETag when missing); on non-ETag stores (cold directory), verifies actual size
    and SHA-256 content (no xattr) AND re-syncs the full parent directory chain before returning True. Returns None
    when absent or mismatched."""
    remote = store.of(path) if store.is_remote(path) else store.remote()
    if not getattr(remote, "supports_etag", True):
        return True if remote.verify(path, it["size"], it["sha256"], ensure_durable=True) else None
    h = remote.head(path) if h is False else h
    if h is None or h[:2] != (it["size"], it["sha256"]):
        return None
    if not h[2]:
        raise store.NoETag(f"{path}: the object store gives no ETag (HEAD): merges could not be kept off others' objects")
    return h[2]


def landed(r) -> tuple[dict, str | None] | None:
    """The upload under way (r's intents, the newest first) the remote copy turned out to be, and its ETag (None for
    non-ETag stores); None when none of them landed."""
    intents = json.loads(r["intent"]) if r["intent"] else []
    if not intents:
        return None
    remote = store.remote()
    if getattr(remote, "supports_etag", True):
        h = remote.head(r["path"])
        for it in reversed(intents):
            if (m := matches(r["path"], it, h)) is not None:
                return it, m if isinstance(m, str) else None
        return None
    for it in reversed(intents):
        target = it.get("target") or r["path"]
        if (m := matches(target, it)) is not None:
            return it, m if isinstance(m, str) else None
    return None


def add_intent(path: str, it: dict):
    """What the upload about to start makes the object, kept beside those still under way (INTENTS of them)."""
    with db.tx(durable=True) as t:
        v = t.execute("SELECT intent FROM store_objects WHERE path = ?", (path,)).fetchone()[0]
        t.execute("UPDATE store_objects SET intent = ? WHERE path = ?", (json.dumps(((json.loads(v) if v else []) + [it])[-INTENTS:]), path))


def release(path: str, sealed: tuple | None = None):
    """Deletes the local file path once no row points at it. sealed: (size, sha256) of the object it was sealed into:
    only a file that is exactly those bytes goes, its rows left on it (one outside lo..hi) pointed at the object
    first; a file made again since (STORAGE=local for a while: late pieces appended to a new hour file from 0) is
    kept, rows and all."""
    if sealed is not None:
        with open(T().recordings / path, "rb") as h:
            size = h.seek(0, os.SEEK_END)
            if (size, store.file_sha(h, size)) != tuple(sealed):
                log.error("store: %s is not the object it was sealed into (written again since): kept on local disk", path)
                return
    if db.conn().execute("SELECT 1 FROM pieces WHERE path = ? LIMIT 1", (path,)).fetchone():  # a scan: once per file
        if sealed is None:
            log.warning("store: %s kept: rows still point at it", path)
            return
        r = row(path)
        target = (r["obj_path"] if r is not None else None) or path
        with db.tx(durable=True) as t:
            t.execute("UPDATE pieces SET path = ? WHERE path = ?", (store.remote_prefix() + target, path))
    store.local().delete(path)


def _protected_by_trim(remote_path: str) -> bool:
    """True when remote_path is still referenced by a pending-purge trim row (24h / backup guard)."""
    return db.conn().execute(
        "SELECT 1 FROM trims WHERE state IN ('trimmed', 'purging') AND (path = ? OR copy = ?) LIMIT 1",
        (remote_path, remote_path),
    ).fetchone() is not None


def _release_stale(path: str):
    """Delete superseded cold-dir generation files after SQLite has switched every piece away from them and no
    pending-purge trim row still requires the original."""
    r = row(path)
    if r is None or not r["stale_objs"]:
        return
    stale = json.loads(r["stale_objs"])
    if not stale:
        return
    prefix = store.remote_prefix()
    remaining = list(stale)
    try:
        for old_obj in list(stale):
            old_remote = prefix + old_obj
            if audio._audio_path_still_used(old_remote):
                log.warning("store: %s kept: rows still point at superseded object", old_remote)
                continue
            if _protected_by_trim(old_remote):
                log.info("store: %s kept: protected by pending trim purge", old_remote)
                continue
            store.remote().delete(old_remote)
            remaining.remove(old_obj)
    finally:
        if remaining != stale:
            with db.tx(durable=True) as t:
                t.execute("UPDATE store_objects SET stale_objs = ? WHERE path = ?",
                          (json.dumps(remaining) if remaining else None, path))


def seal(path: str):
    """Seals the open hour file `path` once due (placed's seal_at), or finishes one a crash left sealing."""
    with lock(path):
        r = row(path)
        if r is None or r["state"] not in ("open", "sealing") or r["state"] == "open" and r["seal_at"] > time.time() * 1000:
            return
        remote = store.remote()
        getattr(remote, "check_ready", lambda: None)()
        prefix = store.remote_prefix()
        with audio._append:  # from here no piece goes into it (place: its staging file)
            r = row(path)
            if r is None or r["state"] not in ("open", "sealing") or r["state"] == "open" and r["seal_at"] > time.time() * 1000:
                return
            if r["state"] == "open":
                with db.tx(durable=True) as t:
                    # An old DELETE may still be retrying for this key. Let new uploads stay local meanwhile.
                    if t.execute("SELECT 1 FROM audio_retention_pending WHERE path IN (?, ?)", (path, prefix + path)).fetchone():
                        return
                    if not t.execute("UPDATE store_objects SET state = 'sealing' WHERE path = ? AND state = 'open'", (path,)).rowcount:
                        return
            r = row(path)
        got = landed(r)
        if got:
            it, etag = got
            target = it.get("target") or path
        else:
            f = T().recordings / path
            size = f.stat().st_size
            if size > store.PUT_MAX:
                with db.tx(durable=True) as t:
                    t.execute("UPDATE store_objects SET state = 'local', intent = NULL WHERE path = ?", (path,))
                log.error("store: %s is %d bytes, over one PUT's %d: kept on local disk", path, size, store.PUT_MAX)
                return
            supports_etag = getattr(remote, "supports_etag", True)
            with open(f, "rb") as h:
                sha = store.file_sha(h, size)
                gen = r["gen"]
                for attempt in range(1 if supports_etag else _MAX_SEAL_CONFLICTS):
                    target = path if (supports_etag or gen == 0) else gen_path(path, gen)
                    it = {"size": size, "sha256": sha, "target": target}
                    add_intent(path, it)
                    try:
                        remote.write(target, h, sha)  # only a new key: never over another instance's object
                        break
                    except store.Conflict:
                        if supports_etag or attempt + 1 >= _MAX_SEAL_CONFLICTS:
                            raise
                        # Cold directory has an unknown pre-existing file at target: preserve it and pick a fresh gen.
                        with audio._append:
                            with db.tx(durable=True) as t:
                                t.execute("UPDATE store_objects SET gen = gen + 1 WHERE path = ?", (path,))
                        gen = row(path)["gen"]
                        log.warning("store: %s already exists with unknown bytes in cold dir; retrying as %s",
                                    target, gen_path(path, gen))
            m = matches(target, it)
            if m is None:
                raise store.Unreachable(f"{path}: the object does not match what was uploaded")
            etag = m if isinstance(m, str) else None
        with db.tx(durable=True) as t:
            # only rows the object holds: one appended after the upload (STORAGE=local meanwhile) stays on the file,
            # and the file with it (release: not the object's bytes)
            t.execute("UPDATE pieces SET path = ? WHERE start_ms BETWEEN ? AND ? AND path = ? AND pos + size <= ?",
                      (prefix + target, r["lo_ms"], r["hi_ms"], path, it["size"]))
            t.execute("UPDATE store_objects SET state = 'sealed', obj_path = ?, size = ?, sha256 = ?, etag = ?, intent = NULL, seal_at = NULL WHERE path = ?",
                      (target, it["size"], it["sha256"], etag, path))
        release(path, (it["size"], it["sha256"]))


def sweep():
    """At start: local files a crash left after their transaction (sealed hour files, merged staging files) and
    superseded cold-dir generation files deleted."""
    root = T().recordings
    for top in ("chunks", "staging"):
        for f in (root / top).rglob("*") if (root / top).is_dir() else ():
            if not f.is_file():
                continue
            path = f.relative_to(root).as_posix()
            hour, gen = (path, None) if top == "chunks" else unstaged(path)
            with lock(hour):
                r = row(hour)
                if r is None or not f.is_file():
                    continue
                if top == "chunks" and r["state"] == "sealed":
                    release(path, (r["size"], r["sha256"]))
                elif gen is not None and gen < r["gen"]:
                    release(path)
    for (path,) in db.conn().execute("SELECT path FROM store_objects WHERE state = 'sealed' AND stale_objs IS NOT NULL").fetchall():
        try:
            with lock(path):
                _release_stale(path)
        except store.Unreachable as e:
            log.warning("store: sweep cleanup %s deferred: %s", path, e)


def due() -> list[tuple[str, str]]:
    """(what, path) to do now: seals due, merges due, and any superseded cold-dir files awaiting deletion."""
    now, c = int(time.time() * 1000), db.conn()
    return [("seal", r[0]) for r in c.execute(
        "SELECT path FROM store_objects WHERE state = 'sealing' OR state = 'open' AND seal_at <= ? ORDER BY seal_at", (now,))] + [
        ("merge", r[0]) for r in c.execute(
            "SELECT path FROM store_objects WHERE state = 'sealed' AND (intent IS NOT NULL OR late_bytes > 0 AND "
            "(late_last <= ? OR late_bytes >= ? OR late_first <= ?)) ORDER BY late_first",
            (now - MERGE_IDLE_S * 1000, MERGE_MAX_BYTES, now - MERGE_MAX_S * 1000))] + [
        ("cleanup", r[0]) for r in c.execute(
            "SELECT path FROM store_objects WHERE state = 'sealed' AND stale_objs IS NOT NULL ORDER BY path")]


def step():
    """Seal or merge due hours. Finish in-flight operations, but do not archive new zero-day audio."""
    zero = db.audio_retention_days() == 0
    retry = T().store_retry
    for what, path in due():
        if zero and what != "cleanup":
            r = row(path)
            if r is None or (r["state"] != "sealing" and not r["intent"]):
                continue
        if retry.get(path, (0, 0))[1] > time.monotonic():
            continue
        try:
            if what == "cleanup":
                with lock(path):
                    _release_stale(path)
            else:
                with store.timed(what):
                    seal(path) if what == "seal" else merge(path)
            retry.pop(path, None)
        except Exception as e:
            n = retry.get(path, (0, 0))[0] + 1
            retry[path] = (n, time.monotonic() + min(RETRY_MAX_S, 30 * 2 ** (n - 1)))
            # refused or unusable (the key taken, no ETag): no retry mends it, unlike the store down
            log.log(logging.ERROR if store.kind(e) in ("conflict", "no_etag") else logging.WARNING,
                    "store: %s %s failed (%d): %s", what, path, n, e)


def staged(r, below: int | None = None) -> list:
    """The rows of r's hour in its staging files (of a gen below `below`), in the order they were staged."""
    prefix = f"staging/{PurePosixPath(r['path']).with_suffix('')}."
    rows = db.conn().execute("SELECT device, start_ms, path, pos, size, received_ms FROM pieces WHERE "
                             "start_ms BETWEEN ? AND ? AND substr(path, 1, ?) = ?",  # any device's (two names, one file)
                             (r["lo_ms"], r["hi_ms"], len(prefix), prefix)).fetchall()
    rows = [(unstaged(x["path"]), x) for x in rows]  # 10.ogg's, not 10.aac's (a device that changed codec)
    return [x for (hour, gen), x in sorted(rows, key=lambda y: (y[0][1], y[1]["pos"])) if hour == r["path"] and (below is None or gen < below)]


def merge(path: str):
    """Puts the staged late pieces of the sealed `path` at the end of its cold copy (S3: conditional overwrite of the
    same key; cold dir: new generation-tagged file verified by size + SHA-256), or finishes a merge a crash left."""
    with lock(path):
        r = row(path)
        if r is None or r["state"] != "sealed":
            return
        remote = store.remote()
        getattr(remote, "check_ready", lambda: None)()
        got = landed(r)
        if got:  # one under way got there (perhaps not the newest): only its transaction is left
            it, etag = got
        else:  # no upload got there (the object is as before): from the start
            with audio._append:  # the pieces still to come go to the next staging file
                with db.tx(durable=True) as t:
                    t.execute("UPDATE store_objects SET gen = gen + 1 WHERE path = ?", (path,))
            r = row(path)
            rows = staged(r, r["gen"])
            if not rows:
                return finish(r, [])
            cur_obj = r["obj_path"] or r["path"]
            prefix = store.remote_prefix()
            with tempfile.TemporaryFile() as f:
                remote.download(prefix + cur_obj, f)
                if (f.tell(), store.file_sha(f, f.tell())) != (r["size"], r["sha256"]):
                    raise store.Unreachable(f"{path}: the object is not the one sealed ({r['size']} bytes, {r['sha256']})")
                f.seek(0, os.SEEK_END)
                moves = []
                for x in rows:
                    moves.append([x["device"], x["start_ms"], x["path"], x["pos"], f.tell()])
                    data = store.local().read(x["path"], x["pos"], x["size"])
                    if len(data) != x["size"]:
                        raise OSError(f"{x['path']}: staged audio ended early")
                    f.write(data)
                size = f.tell()
                if getattr(remote, "supports_etag", True):
                    target, replaces = cur_obj, r["etag"]
                else:
                    target, replaces = gen_path(path, r["gen"]), None
                it = {"size": size, "sha256": store.file_sha(f, size), "moves": moves, "target": target}
                add_intent(path, it)
                remote.write(target, f, it["sha256"], replaces=replaces)
            m = matches(target, it)
            if m is None:
                raise store.Unreachable(f"{path}: the object does not match what was uploaded")
            etag = m if isinstance(m, str) else None
        finish(row(path), it["moves"], it | {"etag": etag})


def finish(r, moves: list, it: dict | None = None):
    """A merge's transaction: existing pieces switched if a new generation file was written, staged rows moved in
    (those a longer resend replaced meanwhile left alone), size/SHA-256/obj_path updated, superseded key queued in
    stale_objs; then staging files and superseded old-generation files deleted."""
    path = r["path"]
    prefix = store.remote_prefix()
    old_obj = r["obj_path"] or path
    new_obj = (it.get("target") or old_obj) if it else old_obj
    stale = json.loads(r["stale_objs"]) if r["stale_objs"] else []
    if it and new_obj != old_obj and old_obj not in stale:
        stale.append(old_obj)
    with db.tx(durable=True) as t:
        if it and new_obj != old_obj:
            t.execute("UPDATE pieces SET path = ? WHERE path = ?", (prefix + new_obj, prefix + old_obj))
        for device, start_ms, old, pos, new in moves:
            t.execute("UPDATE pieces SET path = ?, pos = ? WHERE device = ? AND start_ms = ? AND path = ? AND pos = ?",
                      (prefix + new_obj, new, device, start_ms, old, pos))
        later = staged(r)
        t.execute(
            "UPDATE store_objects SET obj_path = ?, size = ?, sha256 = ?, etag = ?, intent = NULL, stale_objs = ?, "
            "late_first = ?, late_last = ?, late_bytes = ? WHERE path = ?",
            (new_obj, *((it["size"], it["sha256"], it["etag"]) if it else (r["size"], r["sha256"], r["etag"])),
             json.dumps(stale) if stale else None,
             min((x["received_ms"] for x in later), default=None),
             max((x["received_ms"] for x in later), default=None),
             sum(x["size"] for x in later), path),
        )
    _release_staged(r)
    _release_stale(path)


def _release_staged(r):
    path, root = r["path"], T().recordings
    for f in sorted((root / "staging" / path).parent.glob(f"{PurePosixPath(path).stem}.*")):
        hour, gen = unstaged(f.relative_to(root).as_posix())
        if hour == path and gen is not None and gen < r["gen"]:
            release(f.relative_to(root).as_posix())


def release_leftovers(path: str):
    """Finish crash recovery under lock(path) before retention forgets the sealed object's checksum and generation."""
    r = row(path)
    if r is None or r["state"] != "sealed" or r["intent"]:
        return
    local = T().recordings / path
    if local.is_file() and not audio._audio_path_still_used(path):
        release(path, (r["size"], r["sha256"]))
        if local.exists():
            raise store.Conflict("local copy no longer matches the sealed object")
    _release_staged(r)
    _release_stale(path)


def pending() -> dict:
    """The store's state for the metrics: bytes on local disk waiting for the object store (hour files open, being
    sealed or too large for one PUT, and staging files; recordings from before STORAGE=s3 not counted), seals due,
    merges waiting."""
    now, c = int(time.time() * 1000), db.conn()
    root, local = T().recordings, 0
    for (path,) in c.execute("SELECT path FROM store_objects WHERE state IN ('open', 'sealing', 'local')"):
        with contextlib.suppress(FileNotFoundError):
            local += (root / path).stat().st_size
    for f in (root / "staging").rglob("*") if (root / "staging").is_dir() else ():
        local += f.stat().st_size if f.is_file() else 0
    return {"local_bytes": local,
            "pending_seal": c.execute("SELECT count(*) FROM store_objects WHERE state = 'sealing' OR state = 'open' AND seal_at <= ?", (now,)).fetchone()[0],
            "pending_merge": c.execute("SELECT count(*) FROM store_objects WHERE state = 'sealed' AND late_bytes > 0").fetchone()[0]}


async def loop():
    """The tenant's sealing and merging, every EVERY_S (STORAGE=s3 only: server.run_tenant)."""
    await anyio.to_thread.run_sync(sweep)
    while True:
        await anyio.to_thread.run_sync(step)
        await anyio.sleep(EVERY_S)


def adopt(limit: int | None = None, dry: bool = False) -> dict:
    """Local files of rows that no store_objects row knows (from before STORAGE=s3), up to limit of them, given an
    open row due now, lo..hi their hour an hour either side (dry: only counted). Left alone: one of the hour now or
    that a piece came to within SEAL_IDLE_S (still being written), one missing on disk (nothing to upload), a trim's
    copy its purge has still to check on local disk, one whose first piece's hour file in this process's time zone
    is not its name (run in another zone than the instance's: its lo..hi hours off, late pieces never merged)."""
    now, c = int(time.time() * 1000), db.conn()
    copies = {r[0] for r in c.execute("SELECT copy FROM trims WHERE state IN ('trimmed', 'purging')")}
    n, todo = {"to adopt" if dry else "adopted": 0, "bytes": 0, "recent": 0, "missing": 0, "trim copy": 0, "not its hour": 0}, []
    local = "FROM pieces WHERE path NOT LIKE 's3:%' AND path NOT LIKE 'cold:%' AND path NOT LIKE 'staging/%' AND path NOT IN (SELECT path FROM store_objects) GROUP BY path"
    last = dict(c.execute(f"SELECT path, max(coalesce(received_ms, start_ms + seconds * 1000)) {local}").fetchall())
    # the lone min(): SQLite gives device and start_ms of that row, the file's first piece
    for path, device, start, _ in c.execute(f"SELECT path, device, start_ms, min(pos) {local} ORDER BY path").fetchall():
        if limit is not None and len(todo) >= limit:
            break
        try:
            size = (T().recordings / path).stat().st_size
        except FileNotFoundError:
            n["missing"] += 1
            continue
        p, h = PurePosixPath(path), hour_start(start)
        if path in copies:
            n["trim copy"] += 1
        elif str(audio.hour_file(device, start, p.suffix[1:])) != str(p.with_name(p.name.split(".")[0] + p.suffix)):  # <HH>[.<...>].<ext>
            n["not its hour"] += 1
        elif h + 3600_000 > now or last[path] > now - SEAL_IDLE_S * 1000:
            n["recent"] += 1
        else:
            todo.append((path, h - 3600_000, h + 7200_000, now))
            n["bytes"] += size
            log.info("store: %s: %d bytes, %s", path, size, "would be adopted" if dry else "adopted")
    n["to adopt" if dry else "adopted"] = len(todo)
    if not dry:
        with db.tx(durable=True) as t:  # a piece placed meanwhile made its row first: that one stays
            t.executemany("INSERT INTO store_objects (path, lo_ms, hi_ms, state, seal_at) VALUES (?, ?, ?, 'open', ?) "
                          "ON CONFLICT (path) DO NOTHING", todo)
    return n


def main():
    a = argparse.ArgumentParser(description="Recordings from before STORAGE=s3 handed to the running instance's sealing")
    a.add_argument("cmd", choices=("adopt",))
    a.add_argument("--tenant", required=True, help="a tenant of DATA_DIR/tenants.json")
    a.add_argument("--limit", type=int, help="at most this many files")
    a.add_argument("--dry-run", action="store_true", help="only say what would be adopted")
    o = a.parse_args()
    if not on():
        a.error("STORAGE is not s3 or dir: nothing would seal them")
    store.check()
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s", stream=sys.stderr)
    t = next((t for t in tenant.load() if t.id == o.tenant), None)
    if t is None:
        a.error(f"no tenant {o.tenant!r} in {tenant.FILE}")
    tenant.enter(t)
    db.init()
    from alldayrec import trim  # trim imports this module
    with trim.lock():
        print(json.dumps(adopt(o.limit, o.dry_run)))


if __name__ == "__main__":
    main()
