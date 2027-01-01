"""Where recordings are kept: the one interface every read and write of audio bytes goes through (audio.py).

A path is relative to the tenant's recordings dir (a pieces row's path: chunks/<device>/<date>/<HH>.<ext>). STORAGE=local
(the default when no cold store is configured) keeps every file there, as always. STORAGE=s3 or STORAGE=dir (with
COLD_DIR): the hour being recorded stays a local file and is then sealed into an S3-compatible object store or a mounted
cold directory (seal.py); a pieces row whose path starts with s3: or cold: is read from that cold store by range.
"""
import contextlib
import datetime as dt
import errno
import hashlib
import importlib.util
import logging
import os
import shutil
import sys
import time
from pathlib import Path
from typing import Any, BinaryIO, Protocol
from urllib.parse import quote, urlsplit

import httpx2

from alldayrec import filelock
from alldayrec import db
from alldayrec import sigv4
from alldayrec.tenant import T

log = logging.getLogger("live")
COPY_BYTES = 1024 * 1024


def _default_storage(env=None) -> str:
    e = os.environ if env is None else env
    raw = e.get("STORAGE", "").strip()
    if raw:
        return raw
    return "dir" if e.get("COLD_DIR", "").strip() else "local"


STORAGE = _default_storage()  # local | s3 | dir
STORAGES = ("local", "s3", "dir")
STORE_IMPL = os.environ.get("STORE_IMPL", "opendal")  # opendal | legacy
STORE_IMPLS = ("legacy", "opendal")
COLD_MARKER = ".alldayrec-cold"
COLD_DIR_UNSUPPORTED = (
    "STORAGE=dir requires POSIX dir_fd support (Linux/macOS) to guarantee mount-handle safety "
    "and atomic no-overwrite writes; on Windows, use STORAGE=s3 (OpenDAL) or STORAGE=local"
)
REMOTE_PREFIXES = ("s3:", "cold:")
OPENDAL_NEEDS = ("STORE_IMPL=opendal and STORAGE=dir need opendal==0.48.0: "
                 "pip install alldayrec, or in a checkout uv sync --locked")
PUT_MAX = 5 * 1024 ** 3  # one PUT's limit (S3, and so most of its kind): no multipart, so no larger object


def supports_cold_dir() -> bool:
    return (
        sys.platform != "win32"
        and os.open in os.supports_dir_fd
        and os.stat in os.supports_dir_fd
        and os.mkdir in os.supports_dir_fd
        and os.unlink in os.supports_dir_fd
    )


def is_remote(path: str) -> bool:
    return path.startswith(REMOTE_PREFIXES)


def strip_remote(path: str) -> str:
    for p in REMOTE_PREFIXES:
        if path.startswith(p):
            return path[len(p):]
    return path


def remote_prefix() -> str:
    return "cold:" if STORAGE == "dir" else "s3:"


class Storage(Protocol):
    def append(self, path: str, data: bytes | BinaryIO) -> int:
        """data at the end of path; where it starts. On disk (fsync) when this returns."""

    def read(self, path: str, pos: int, size: int) -> bytes:
        """size bytes of path from pos (fewer at its end)."""

    def write(self, path: str, data: bytes | BinaryIO):
        """path made of data, whole."""

    def exists(self, path: str) -> bool: ...

    def delete(self, path: str): ...


@contextlib.contextmanager
def media_lock(*, offline=False):
    """One lock beside the tenant DB. Live workers and writers share it; an offline cleanup needs exclusivity."""
    path = T().db.resolve()
    with open(path.with_name(path.name + ".media.lock"), "a") as f:
        filelock.acquire(f, shared=not offline)
        yield


@contextlib.contextmanager
def appending(f: Path):
    """Lock before opening on Windows, where an open file prevents purge from deleting it."""
    if sys.platform == "win32":
        with (f.parent / ".append.lock").open("a") as guard:
            filelock.acquire(guard, blocking=True)
            with f.open("ab") as h:
                yield h
        return
    while True:
        with open(f, "ab") as h:
            filelock.acquire(h, blocking=True)
            try:
                if not os.path.samestat(os.stat(f), os.fstat(h.fileno())):
                    continue  # a purge replaced the file while we waited
            except FileNotFoundError:
                continue
            yield h
            return


@contextlib.contextmanager
def deletion_lock(f: Path):
    """Exclude appends across the final check and unlink. Never remove the Windows guard."""
    windows = sys.platform == "win32"
    while True:
        try:
            guard = (f.parent / ".append.lock").open("a") if windows else f.open("rb")
        except FileNotFoundError:
            yield False
            return
        with guard:
            filelock.acquire(guard, blocking=True)
            try:
                current = f.stat()
            except FileNotFoundError:
                yield False
                return
            if not windows and not os.path.samestat(current, os.fstat(guard.fileno())):
                continue
            yield True
            return


def sync_dirs(dirs: set[Path]):
    if sys.platform == "win32":  # the CRT cannot open directories; append still fsyncs the file
        return
    for parent in dirs:
        d = os.open(parent, os.O_RDONLY)
        try:
            os.fsync(d)
        finally:
            os.close(d)


class Local:
    """Files under root (the tenant's recordings dir)."""

    def __init__(self, root: Path):
        self.root = root

    def make_parents(self, f: Path) -> set[Path]:
        """Makes the directories f goes in; the directories that f, new, and those made add a name to: fsync them once
        f is written, for its name to be on disk too (a new device's or day's first piece). f's own directory always:
        a retry after a failed first write finds f there already, its name maybe not on disk yet."""
        new = [d for d in (f, *f.parents) if self.root in d.parents and not d.exists()]
        f.parent.mkdir(parents=True, exist_ok=True)
        return {d.parent for d in new} | {f.parent}

    def append(self, path, data):
        f = self.root / path
        dirs = self.make_parents(f)
        with appending(f) as h:
            pos = h.seek(0, os.SEEK_END)  # a failed write before leaves bytes no row points at: harmless
            if isinstance(data, bytes):
                h.write(data)
            else:
                data.seek(0)
                shutil.copyfileobj(data, h, COPY_BYTES)
            h.flush()
            os.fsync(h.fileno())
        sync_dirs(dirs)
        return pos

    def read(self, path, pos, size):
        with open(self.root / path, "rb") as f:
            f.seek(pos)
            return f.read(size)

    def write(self, path, data):
        f = self.root / path
        f.parent.mkdir(parents=True, exist_ok=True)
        with f.open("wb") as out:
            if isinstance(data, bytes):
                out.write(data)
            else:
                data.seek(0)
                shutil.copyfileobj(data, out, COPY_BYTES)

    def exists(self, path):
        return (self.root / path).exists()

    def delete(self, path):
        (self.root / path).unlink(missing_ok=True)




@contextlib.contextmanager
def timed(op: str):
    """op's time and failures by kind, for the metrics (monitor.metrics): the tenant's store_calls."""
    c, t0 = T().store_calls.setdefault(op, [0, {}, 0.0]), time.monotonic()
    try:
        yield
    except BaseException as e:
        c[1][kind(e)] = c[1].get(kind(e), 0) + 1
        raise
    finally:
        c[0], c[2] = c[0] + 1, c[2] + time.monotonic() - t0


class Unreachable(OSError):
    """The object store did not answer as it should (down, refused, a wrong key): sealed audio cannot be read now."""


class Conflict(OSError):
    """A conditional PUT refused (412): the key holds an object this one was not to replace (another instance's)."""


class MissingObject(Unreachable):
    """Object store definitively returned 404 (object does not exist)."""


class NoETag(OSError):
    """The object store's HEAD gives no ETag: without it a merge cannot replace only the version it read."""


def kind(e: BaseException) -> str:
    """A failure's kind, for lr_store_errors_total: the store down (unreachable, retried till it is back), a write
    refused (conflict) or a store without ETags (no_etag), neither mended by retrying, or anything else."""
    return {Conflict: "conflict", NoETag: "no_etag", Unreachable: "unreachable", MissingObject: "unreachable"}.get(type(e), "other")


def _object_key(prefix: str, path: str, *, kv_key: str = "s3_prefix") -> str:
    """The tenant's key of path: under the prefix its store took at its first use (kv s3_prefix / cold_prefix), so a
    tenant moved into another process (tenants.sh merge) keeps reading its own objects."""
    attr = "store_prefix" if kv_key == "s3_prefix" else "cold_prefix"
    cached = getattr(T(), attr, None)
    if cached is None:
        v = db.kv(kv_key)
        if v is None:
            v = f"{prefix}{T().id}/"
            db.put_kv(kv_key, v)
        elif v != f"{prefix}{T().id}/":
            log.warning("store: tenant %s keeps its objects under %s (its first %s), not %s", T().id, v, kv_key, f"{prefix}{T().id}/")
        setattr(T(), attr, v)
        cached = v
    return cached + strip_remote(path)


class S3:
    """An S3-compatible object store (MinIO, R2, OSS, TOS...): path-style URLs, SigV4 (sigv4.py) over httpx2. The
    tenant's objects are keys S3_PREFIX<tenant id>/<path>, the s3: of a row's path dropped."""

    supports_etag = True

    def check_ready(self):
        return None

    def __init__(self, endpoint: str, bucket: str, access_key: str, secret_key: str, region: str = "us-east-1", prefix: str = "",
                 transport=None):
        u = urlsplit(endpoint)
        self.base, self.root, self.bucket, self.region = f"{u.scheme}://{u.netloc}", u.path.rstrip("/"), bucket, region or "us-east-1"
        self.access_key, self.secret_key = access_key, secret_key
        self.prefix = prefix.strip("/") + "/" if prefix.strip("/") else ""
        self.http = httpx2.Client(timeout=httpx2.Timeout(60, connect=5), trust_env=False, transport=transport)

    def key(self, path: str) -> str:
        return _object_key(self.prefix, path)

    def request(self, method: str, key: str, ok: tuple, headers: dict | None = None, body=b"", sha: str = sigv4.EMPTY, stream=False):
        uri = f"{self.root}/{self.bucket}/{key}"
        request = self.http.build_request(method, self.base + quote(uri, safe="/~"), headers=headers, content=body)
        # signed for the Host header the request goes with (an endpoint's explicit default port is left out of it)
        signed = sigv4.sign(method, request.headers["host"], uri, {}, headers or {}, sha, self.access_key, self.secret_key,
                            self.region, dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ"))
        request.headers.update(signed)
        if method == "PUT":  # a store may drop it after refusing a PUT, unannounced (MinIO: every 412): never reused
            request.headers["Connection"] = "close"  # unsigned: a hop-by-hop header a proxy may strip
        with timed({"GET": "read", "PUT": "write", "HEAD": "head", "DELETE": "delete"}[method]):
            try:
                r = self.http.send(request, stream=stream)
            except httpx2.HTTPError as e:
                raise Unreachable(f"object store unreachable: {method} {key}: {type(e).__name__}") from None
            if r.status_code not in ok:
                text = r.read()[:200].decode(errors="replace")
                r.close()
                exc_cls = Conflict if r.status_code == 412 else MissingObject if r.status_code == 404 else Unreachable
                raise exc_cls(f"object store: {method} {key}: HTTP {r.status_code} {text}")
        return r

    def append(self, path, data):
        raise NotImplementedError("objects are written whole: an hour is appended to on local disk, then sealed")

    def read(self, path, pos, size):
        if size <= 0:
            return b""
        r = self.request("GET", self.key(path), (200, 206, 416), {"Range": f"bytes={pos}-{pos + size - 1}"})
        if r.status_code == 416:  # from past its end: as a file read there
            return b""
        return r.content if r.status_code == 206 else r.content[pos:pos + size]

    def download(self, path: str, out: BinaryIO):
        """The whole object into out, in bounded reads."""
        r = self.request("GET", self.key(path), (200,), stream=True)
        try:
            for data in r.iter_bytes(COPY_BYTES):
                out.write(data)
        finally:
            r.close()
        out.flush()

    def write(self, path, data, sha: str | None = None, replaces: str | None = None) -> str:
        """path made of data (bytes, or a file from 0 to its end); its ETag. Its SHA-256 (sha, or computed) is signed,
        so the store refuses a body that arrives otherwise, and kept with it as x-amz-meta-sha256 (head). Never over
        another's object: a new key only if there is none (If-None-Match: *), else only over the version whose ETag
        is `replaces` (If-Match); refused, it raises Conflict."""
        if isinstance(data, bytes):
            size, sha = len(data), sha or hashlib.sha256(data).hexdigest()
            body = data
        else:
            size = data.seek(0, os.SEEK_END)
            sha = sha or file_sha(data, size)
            body = chunks(data, size)
        if size > PUT_MAX:
            raise OSError(errno.EFBIG, f"{path}: {size} bytes is over one PUT's {PUT_MAX} (no multipart upload)")
        cond = {"If-Match": replaces} if replaces else {"If-None-Match": "*"}
        r = self.request("PUT", self.key(path), (200,), {"Content-Length": str(size), "x-amz-meta-sha256": sha, **cond}, body, sha)
        r.close()
        return r.headers.get("etag")

    def head(self, path: str) -> tuple[int, str | None, str | None] | None:
        """(size, x-amz-meta-sha256, ETag) of the object, None when there is none."""
        r = self.request("HEAD", self.key(path), (200, 404))
        return None if r.status_code == 404 else (int(r.headers["content-length"]), r.headers.get("x-amz-meta-sha256"), r.headers.get("etag"))

    def exists(self, path):
        return self.head(path) is not None

    def delete(self, path):
        self.request("DELETE", self.key(path), (200, 204, 404)).close()


def chunks(f: BinaryIO, size: int):
    """f's first size bytes, a COPY_BYTES read at a time."""
    f.seek(0)
    while size > 0:
        data = f.read(min(size, COPY_BYTES))
        if not data:
            raise OSError("file ended early")
        size -= len(data)
        yield data


def file_sha(f: BinaryIO, size: int) -> str:
    h = hashlib.sha256()
    for data in chunks(f, size):
        h.update(data)
    return h.hexdigest()


_s3: Any = None
_cold: Any = None


def check():
    """Startup check for STORAGE / STORE_IMPL / COLD_DIR: fail fast on invalid config, conflicting S3 + COLD_DIR,
    missing opendal, or an unmounted cold directory (missing .alldayrec-cold marker)."""
    if STORAGE not in STORAGES:
        raise SystemExit(f"STORAGE must be one of {', '.join(STORAGES)}, not {STORAGE!r}")
    if STORE_IMPL not in STORE_IMPLS:
        raise SystemExit(f"STORE_IMPL must be one of {', '.join(STORE_IMPLS)}, not {STORE_IMPL!r}")
    cold_dir = os.environ.get("COLD_DIR", "").strip()
    if STORAGE == "s3":
        if cold_dir:
            raise SystemExit("STORAGE=s3 and COLD_DIR are mutually exclusive: choose either S3 or a cold directory")
        if STORE_IMPL == "opendal" and not importlib.util.find_spec("opendal"):
            raise SystemExit(OPENDAL_NEEDS)
    elif STORAGE == "dir":
        if not supports_cold_dir():
            raise SystemExit(COLD_DIR_UNSUPPORTED)
        if STORE_IMPL == "legacy":
            raise SystemExit("STORAGE=dir requires STORE_IMPL=opendal (STORE_IMPL=legacy only supports S3)")
        if not importlib.util.find_spec("opendal"):
            raise SystemExit(OPENDAL_NEEDS)
        if not cold_dir:
            raise SystemExit("STORAGE=dir requires COLD_DIR")
        root = Path(cold_dir)
        if not root.is_dir():
            raise SystemExit(f"COLD_DIR does not exist or is not a directory: {cold_dir}")
        marker = root / COLD_MARKER
        if not marker.is_file():
            raise SystemExit(f"COLD_DIR {cold_dir} is missing mount marker {COLD_MARKER}; mount the drive and create it before starting")


def s3():
    """The object store of STORAGE=s3, from S3_ENDPOINT, S3_BUCKET, S3_ACCESS_KEY, S3_SECRET_KEY, S3_REGION, S3_PREFIX.
    Selected by STORE_IMPL: opendal (OpenDALStore, default) or legacy (S3)."""
    global _s3
    if _s3 is None:
        if STORE_IMPL not in STORE_IMPLS:
            raise ValueError(f"STORE_IMPL must be one of {', '.join(STORE_IMPLS)}, not {STORE_IMPL!r}")
        e = os.environ
        args = (e["S3_ENDPOINT"], e["S3_BUCKET"], e["S3_ACCESS_KEY"], e["S3_SECRET_KEY"], e.get("S3_REGION", ""), e.get("S3_PREFIX", ""))
        if STORE_IMPL == "opendal":
            try:
                from alldayrec.store_opendal import OpenDALStore
            except ModuleNotFoundError as exc:
                if exc.name == "opendal":
                    raise RuntimeError(OPENDAL_NEEDS) from None
                raise
            _s3 = OpenDALStore(*args)
        else:
            _s3 = S3(*args)
    return _s3


def cold():
    """The cold directory store of STORAGE=dir, from COLD_DIR (POSIX dir_fd only: Linux/macOS)."""
    global _cold
    if _cold is None:
        if not supports_cold_dir():
            raise RuntimeError(COLD_DIR_UNSUPPORTED)
        if STORE_IMPL == "legacy":
            raise ValueError("STORAGE=dir requires STORE_IMPL=opendal (STORE_IMPL=legacy only supports S3)")
        cold_dir = os.environ.get("COLD_DIR", "").strip()
        if not cold_dir:
            raise ValueError("STORAGE=dir requires COLD_DIR")
        try:
            from alldayrec.store_opendal import OpenDALDirStore
        except ModuleNotFoundError as exc:
            if exc.name == "opendal":
                raise RuntimeError(OPENDAL_NEEDS) from None
            raise
        _cold = OpenDALDirStore(cold_dir)
    return _cold


def remote():
    """Active cold storage backend for the current STORAGE mode (dir -> cold(), s3 -> s3())."""
    return cold() if STORAGE == "dir" else s3()


def local() -> Local:
    """The tenant's recordings dir."""
    return Local(T().recordings)


def of(path: str) -> Storage:
    """The storage a pieces row's path is in."""
    if path.startswith("s3:"):
        return s3()
    if path.startswith("cold:"):
        return cold()
    return local()
