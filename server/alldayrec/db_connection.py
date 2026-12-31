"""SQLite handle lifetime and transactions. One connection per tenant file per thread.

The tenant context selects the file. Invalidation is process-wide, while connection
handles, SQLite callbacks and per-connection caches are owned by the calling thread.
"""
import json
import logging
import os
import sqlite3
import threading
from contextlib import contextmanager
from pathlib import Path

from alldayrec import local_terms, search_index, tenant

log = logging.getLogger("live")
_local = threading.local()
_MAX_THREAD_CONNS = 8  # cap per-thread open SQLite connections (tests open one tmp DB per test)
_gen_lock = threading.Lock()
_path_generations: dict[str, int] = {}  # normalized abs path -> generation bumped by invalidate_path()


def _norm_path_key(path: Path | str) -> str:
    s = str(path)
    return s if s == ":memory:" else os.path.abspath(s)


def _file_inode(path: Path) -> tuple[int, int] | None:
    if str(path) == ":memory:":
        return None
    try:
        st = os.stat(path)
        return (st.st_dev, st.st_ino)
    except OSError:
        return None


def _close_cached_conn(path: Path) -> None:
    conns = getattr(_local, "c", None)
    meta = getattr(_local, "c_meta", None)
    if meta is not None:
        meta.pop(path, None)
    if conns and (old_conn := conns.pop(path, None)) is not None:
        cache = getattr(_local, "conv_cache", None)
        if cache:
            cache.pop(id(old_conn), None)
        try:
            old_conn.close()
        except sqlite3.Error:
            pass


def invalidate_path(path: Path | str) -> int:
    """Bump the generation for `path` and immediately close any cached handle on this thread.

    Worker threads holding stale connections to `path` detect the bumped generation (or changed inode)
    on their next `conn()` call (including when serving another tenant via piggyback sweep) and close them.
    """
    key = _norm_path_key(path)
    with _gen_lock:
        gen = _path_generations.get(key, 0) + 1
        _path_generations[key] = gen
    conns = getattr(_local, "c", None)
    if conns:
        for p in [p for p in list(conns) if _norm_path_key(p) == key]:
            _close_cached_conn(p)
    return gen


def checkpoint_and_close(t: tenant.Tenant) -> None:
    """Best-effort checkpoint on tenant unload. Always evict this thread's handle and metadata."""
    c = getattr(_local, "c", {}).get(t.db)
    if c is None:
        return
    try:
        if not c.in_transaction and t.db.exists():
            c.execute("PRAGMA busy_timeout=50")
            row = c.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()
            if row is not None and row[0]:
                log.warning(
                    "wal_checkpoint(TRUNCATE) busy=%s (log=%s, checkpointed=%s) for tenant %s",
                    row[0], row[1], row[2], t.id,
                )
    except sqlite3.Error:
        log.warning("wal_checkpoint(TRUNCATE) failed for tenant %s", t.id, exc_info=True)
    finally:
        _close_cached_conn(t.db)


def close_thread():
    """Close all SQLite connections cached on this thread (for test teardown)."""
    conns = getattr(_local, "c", None)
    if conns:
        for p in list(conns):
            _close_cached_conn(p)
        conns.clear()
    meta = getattr(_local, "c_meta", None)
    if meta:
        meta.clear()
    cache = getattr(_local, "conv_cache", None)
    if cache:
        cache.clear()


def conn() -> sqlite3.Connection:
    """The current tenant's store, on this thread's connection to it."""
    path = tenant.T().db
    if not hasattr(_local, "c"):
        _local.c = {}
    if not hasattr(_local, "c_meta"):
        _local.c_meta = {}

    # Piggyback-sweep any invalidated connections on this thread so unmounted tenants do not leak FDs.
    if _path_generations and _local.c:
        for p, oc in list(_local.c.items()):
            if p == path or oc.in_transaction:
                continue
            p_key = _norm_path_key(p)
            cur_g = _path_generations.get(p_key, 0)
            if _local.c_meta.get(p, (0, None))[0] != cur_g:
                _close_cached_conn(p)

    key = _norm_path_key(path)
    cur_gen = _path_generations.get(key, 0)
    c = _local.c.get(path)
    if c is not None:
        conn_gen, conn_ino = _local.c_meta.get(path, (0, None))
        cur_ino = _file_inode(path)
        if conn_gen != cur_gen or (conn_ino is not None and cur_ino is not None and cur_ino != conn_ino):
            if not c.in_transaction:
                _close_cached_conn(path)
                c = None
    if c is None:
        while len(_local.c) >= _MAX_THREAD_CONNS:
            victim = next(((p, oc) for p, oc in _local.c.items() if not oc.in_transaction), None)
            if victim is None:
                break
            _close_cached_conn(victim[0])
        c = sqlite3.connect(path, isolation_level=None, timeout=30)  # autocommit outside tx()
        try:
            _functions(c)
            c.execute("PRAGMA journal_mode=WAL")
            c.execute("PRAGMA synchronous=NORMAL")
        except BaseException:
            c.close()
            raise
        # Never reuse a partially initialized connection if WAL setup failed.
        _local.c[path] = c
        _local.c_meta[path] = (cur_gen, _file_inode(path))
    return c


def _metadata_contains(fields: str | None, q: str, rx: str | None = None) -> bool:
    # Keep Python's Unicode lower() and JSON spacing/escaping: queries may themselves
    # contain JSON punctuation. SQLite extracts only the searchable fields, not the body.
    meta = json.loads(fields) if fields else [None] * 5
    return q in json.dumps(meta, ensure_ascii=False).lower() or bool(rx and local_terms.metadata(meta, rx))


def _lower_contains(text: str | None, needle_lower: str) -> bool:
    return isinstance(text, str) and needle_lower in text.lower()


def _summary_contains(body: str | None, needle_lower: str) -> bool:
    if not body:
        return False
    try:
        summ = json.loads(body)
    except (TypeError, ValueError):
        return False
    return needle_lower in " ".join(search_index.summary_plain_parts(summ)).lower()


def _functions(c: sqlite3.Connection):
    """Row access and search()'s function, once per connection: redefining a function while a statement on the
    connection is still stepping fails."""
    c.row_factory = sqlite3.Row
    c.create_function("metadata_contains", 3, _metadata_contains, deterministic=True)
    c.create_function("local_match", 2, local_terms.matches, deterministic=True)
    c.create_function("metadata_contains", 2, _metadata_contains, deterministic=True)
    c.create_function("lower_contains", 2, _lower_contains, deterministic=True)
    c.create_function("summary_contains", 2, _summary_contains, deterministic=True)


def read_only(path) -> sqlite3.Connection:
    """A script's connection to a copy of a store that it only reads (never open_db: it writes the schema)."""
    c = sqlite3.connect(f"file:{path}?mode=ro", uri=True, check_same_thread=False)
    try:
        _functions(c)
    except BaseException:
        c.close()
        raise
    return c


def after_commit(c, callback):
    """Defer a wake-up until the outermost transaction succeeds, including nested edits."""
    if not c.in_transaction:
        callback()
    else:
        _local.commits[c].append(callback)


@contextmanager
def transaction(c: sqlite3.Connection, durable=False):
    """durable: the commit is on disk when this returns, for writes a client is told are kept (synchronous=FULL; under
    WAL, NORMAL's latest commits can be lost to an OS crash or power cut)."""
    if c.in_transaction:  # inside another tx(): a part of it, committed or rolled back with it
        yield c
        return
    if durable:
        c.execute("PRAGMA synchronous=FULL")
    try:
        callbacks = []
        if not hasattr(_local, "commits"):
            _local.commits = {}
        c.execute("BEGIN IMMEDIATE")
        _local.commits[c] = callbacks
        try:
            yield c
            c.execute("COMMIT")
        except BaseException:
            if c.in_transaction:  # a failed COMMIT may leave it open: the PRAGMA below would fail and hide why
                c.execute("ROLLBACK")
            raise
        finally:
            del _local.commits[c]
    finally:
        if durable:
            c.execute("PRAGMA synchronous=NORMAL")
    for callback in callbacks:
        try:
            callback()
        except Exception:
            # The write already committed. Recovery reads the durable intent on restart.
            log.exception("post-commit notification failed")
