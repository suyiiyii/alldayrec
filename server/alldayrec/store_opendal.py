"""OpenDAL-backed cold storage (STORE_IMPL=opendal for S3, and STORAGE=dir for mounted HDD/NAS directories).

S3 (OpenDALStore): drop-in replacement for store.S3 with identical key layout (S3_PREFIX<tenant id>/<path>), metadata
(x-amz-meta-sha256), conditional writes (If-None-Match: * / If-Match: <etag>), metrics (store.timed), and error types
(store.Conflict / store.Unreachable).

Cold directory (OpenDALDirStore, STORAGE=dir + COLD_DIR): Apache OpenDAL ``fs`` backend over a mounted HDD or NAS
directory. Enforces a mount marker file (``.alldayrec-cold``) checked at startup and before every operation so an
unmounted drive is never written through onto the root SSD. Writes without xattrs (checksums live in SQLite), uses
``atomic_write_dir`` inside ``COLD_DIR`` (OpenDAL 0.48 fsyncs the temp file before atomic ``RENAME_NOREPLACE``), and
explicitly fsyncs parent directories before returning. Late merges write new generation-tagged files instead of
relying on ETag/``if_match``. Runs synchronously on the caller's thread (threads.MEDIA, seal.loop, trim).

Known differences vs legacy store.S3:
- Payload signing: OpenDAL's S3 backend sends ``x-amz-content-sha256: UNSIGNED-PAYLOAD`` instead of
  signing the full payload SHA-256. Integrity is preserved by storing ``x-amz-meta-sha256`` on every
  write and keeping full-download SHA-256 verification in seal.merge() and trim.source().
- Streaming writes > 5 MiB use S3 Multipart Upload: ``opendal==0.48.0`` has no bounded-memory
  streaming single-PUT API (``op.write`` requires the full ``bytes`` in RAM). ``write(BinaryIO)``
  therefore streams via ``op.open(..., "wb")`` in 5 MiB parts, keeping RAM bounded (~5 MiB) while
  still capping total size at ``store.PUT_MAX`` (5 GiB) for P1 rollback parity. Objects <= 5 MiB
  use single PutObject; objects > 5 MiB use Multipart Upload (ETag ``"...-N"``), which requires the
  backend to enforce ``If-None-Match`` / ``If-Match`` on ``CompleteMultipartUpload`` (verified on
  MinIO). ``opendal.file.File`` does not expose ``abort()`` and dropping a failed writer leaves an
  incomplete multipart upload on the store (never committing a partial object); configure a bucket
  lifecycle rule (``AbortIncompleteMultipartUpload``) to clean up orphaned parts.
- ETag retrieval: OpenDAL 0.48 ``write()`` / ``open(..., "wb")`` returns ``None``, so ``write()``
  follows up with a ``stat()`` inside the same ``timed("write")`` block to return the ETag.
  Conditional write safety is unaffected: the write itself is guarded by ``If-None-Match`` /
  ``If-Match``, and callers (seal.py / trim.py) verify ``(size, x-amz-meta-sha256, etag)`` via
  ``seal.matches()`` before committing to SQLite.
- Pooled connection resets & conditional-write retry: unlike legacy ``store.S3`` (which sends
  ``Connection: close`` on every PUT to avoid MinIO's unannounced post-412 socket close), OpenDAL
  0.48's ``HttpContextConfig`` exposes no connection-close or pool-idle-timeout option. Idempotent
  operations (``read``, ``download``, ``head``, ``delete``, post-write ``stat``) run through
  ``RetryLayer`` to heal stale pooled sockets (``ECONNRESET`` / ``Unexpected (temporary)``).
  Conditional ``write()`` runs on the unlayered base operator with one explicit retry on transient
  transport error: if attempt 1 fails with a transport error and attempt 2 receives 412
  (``ConditionNotMatch``), the outcome is ambiguous (attempt 1 may have landed and lost its
  response), so ``write()`` raises ``store.Unreachable`` rather than a false ``store.Conflict``.
  Callers (``seal.py``) then recover cleanly on the next step via ``landed()`` -> ``seal.matches()``.
"""
import datetime as dt
import errno
import hashlib
import ipaddress
import logging
import os
import secrets
import stat
import sys
import threading
import time
from pathlib import Path, PurePosixPath
from typing import BinaryIO
from urllib.parse import urlsplit

import opendal
from opendal import exceptions as oex

from alldayrec import store

log = logging.getLogger("live")
_dir_sync_warned = False
_POSIX_DIR_FD = sys.platform != "win32" and os.open in os.supports_dir_fd and os.stat in os.supports_dir_fd

# opendal 0.48 exception classes all inherit directly from Exception (not Error, not OSError).
# Map every one explicitly so none escape uncaught as HTTP 500.
CONFLICT_ERRORS: tuple[type[Exception], ...] = (
    oex.ConditionNotMatch,
    oex.AlreadyExists,
    oex.Conflict,
)
UNREACHABLE_ERRORS: tuple[type[Exception], ...] = (
    oex.Error,
    oex.Unexpected,
    oex.Unsupported,
    oex.ConfigInvalid,
    oex.NotFound,
    oex.PermissionDenied,
    oex.IsADirectory,
    oex.NotADirectory,
    oex.IsSameFile,
    oex.RateLimited,
    oex.RangeNotSatisfied,
    oex.ChecksumMismatch,
)
OPENDAL_ERRORS: tuple[type[Exception], ...] = CONFLICT_ERRORS + UNREACHABLE_ERRORS
_CONFLICT_PREFIXES = ("ConditionNotMatch", "AlreadyExists", "Conflict")
_WRITE_RETRY_DELAY_S = 0.05


def _no_proxy_hosts(endpoint: str) -> list[str]:
    """Host patterns to bypass any ambient HTTP_PROXY / HTTPS_PROXY / ALL_PROXY in .env."""
    host = urlsplit(endpoint if "://" in endpoint else f"https://{endpoint}").hostname
    if not host:
        return ["127.0.0.1", "localhost"]
    try:
        ipaddress.ip_address(host)
    except ValueError:
        return [host, f".{host}"]
    return [host]


def _brief(exc: BaseException) -> str:
    """First line of an OpenDAL error, truncated to 200 chars (matching store.S3's error detail cap)."""
    text = str(exc)
    first = text.splitlines()[0].strip() if text else ""
    if not first:
        return type(exc).__name__
    prefix = f"{type(exc).__name__}: "
    detail = first if first.startswith(type(exc).__name__) else prefix + first
    return detail[:200]


def _raise_mapped(method: str, key: str, exc: Exception):
    detail = _brief(exc)
    if isinstance(exc, CONFLICT_ERRORS):
        raise store.Conflict(f"object store: {method} {key}: HTTP 412 {detail}") from None
    if isinstance(exc, oex.NotFound):
        raise store.MissingObject(f"object store unreachable: {method} {key}: HTTP 404 {detail}") from None
    raise store.Unreachable(f"object store unreachable: {method} {key}: {detail}") from None


def _raise_file_oserror(method: str, key: str, exc: OSError):
    """opendal.file.File wraps OpenDAL errors in plain OSError with '<Kind> (...) at ...' messages."""
    first = str(exc).splitlines()[0].strip() if str(exc) else ""
    detail = _brief(exc)
    if first.startswith(_CONFLICT_PREFIXES):
        raise store.Conflict(f"object store: {method} {key}: HTTP 412 {detail}") from None
    if first.startswith("NotFound"):
        raise store.MissingObject(f"object store unreachable: {method} {key}: HTTP 404 {detail}") from None
    raise store.Unreachable(f"object store unreachable: {method} {key}: {detail}") from None


def _is_transient_write_error(exc: Exception) -> bool:
    """True when a write failed with a transient transport error (e.g. stale pooled socket ECONNRESET)."""
    if isinstance(exc, oex.Unexpected):
        return True
    if isinstance(exc, OSError) and not isinstance(exc, (store.Conflict, store.Unreachable)):
        first = str(exc).splitlines()[0].strip() if str(exc) else ""
        return not first.startswith((*_CONFLICT_PREFIXES, "NotFound", "PermissionDenied"))
    return False


class OpenDALStore:
    """S3-compatible object store backed by Apache OpenDAL (opendal==0.48.0)."""

    supports_etag = True

    def check_ready(self):
        return None

    def __init__(self, endpoint: str, bucket: str, access_key: str, secret_key: str,
                 region: str = "us-east-1", prefix: str = ""):
        u = urlsplit(endpoint)
        self.endpoint = endpoint
        self.base, self.root = f"{u.scheme}://{u.netloc}", u.path.rstrip("/")
        self.bucket = bucket
        self.region = region or "us-east-1"
        self.access_key, self.secret_key = access_key, secret_key
        self.prefix = prefix.strip("/") + "/" if prefix.strip("/") else ""
        cfg: dict[str, object] = {
            "scheme": "s3",
            "endpoint": endpoint,
            "bucket": self.bucket,
            "region": self.region,
            "access_key_id": self.access_key,
            "secret_access_key": self.secret_key,
            "disable_config_load": True,
            "disable_ec2_metadata": True,
        }
        # OpenDAL 0.48's reqwest client reads HTTP_PROXY/HTTPS_PROXY/ALL_PROXY by default, and
        # HttpContextConfig.no_proxy requires a proxy URL. Setting a per-operator discard proxy
        # with the endpoint host in no_proxy overrides ambient proxy env vars without mutating
        # os.environ (matching store.S3's trust_env=False).
        context = {
            "http": {
                "proxy": "http://127.0.0.1:9",
                "no_proxy": _no_proxy_hosts(endpoint),
                "connect_timeout": dt.timedelta(seconds=5),
                "read_timeout": dt.timedelta(seconds=60),
            }
        }
        # One underlying accessor/pool: unlayered for conditional writes (so a 412 after a
        # transient transport error is handled explicitly instead of raising a false Conflict),
        # and RetryLayer-wrapped for idempotent reads/heads/deletes to heal stale keep-alive
        # connections (e.g. MinIO closing sockets unannounced after 412 or idle timeout).
        self._write_op = opendal.Operator.from_config(cfg, context=context)
        self._op = self._write_op.layer(
            opendal.layers.RetryLayer(max_times=3, min_delay=0.05, max_delay=0.2)
        )

    def key(self, path: str) -> str:
        return store._object_key(self.prefix, path)

    def append(self, path, data):
        # Standard S3, MinIO, and R2 do not support S3 Express append; never use OpenDAL append=True.
        raise NotImplementedError("objects are written whole: an hour is appended to on local disk, then sealed")

    def read(self, path: str, pos: int, size: int) -> bytes:
        if size <= 0:
            return b""
        k = self.key(path)
        with store.timed("read"):
            try:
                return self._op.read(k, offset=pos, limit=size)
            except oex.RangeNotSatisfied:
                return b""
            except OPENDAL_ERRORS as e:
                _raise_mapped("GET", k, e)

    def download(self, path: str, out: BinaryIO):
        """The whole object into out, in bounded reads."""
        k = self.key(path)
        with store.timed("read"):
            try:
                rf = self._op.open(k, "rb")
            except OPENDAL_ERRORS as e:
                _raise_mapped("GET", k, e)
            except OSError as e:
                _raise_file_oserror("GET", k, e)
            failed = False
            try:
                while True:
                    try:
                        data = rf.read(store.COPY_BYTES)
                    except OPENDAL_ERRORS as e:
                        _raise_mapped("GET", k, e)
                    except OSError as e:
                        _raise_file_oserror("GET", k, e)
                    if not data:
                        break
                    out.write(data)
            except BaseException:
                failed = True
                raise
            finally:
                try:
                    rf.close()
                except OPENDAL_ERRORS as e:
                    if not failed:
                        _raise_mapped("GET", k, e)
                except OSError as e:
                    if not failed:
                        _raise_file_oserror("GET", k, e)
        out.flush()

    def _put_once(self, k: str, data: bytes | BinaryIO, size: int, meta: dict[str, str], cond: dict[str, object]):
        """Execute one conditional write attempt on the unlayered operator (raises raw OpenDAL / File errors).
        On mid-stream failure, does NOT call wf.close() so a truncated object is never committed."""
        if isinstance(data, bytes):
            self._write_op.write(k, data, user_metadata=meta, **cond)
            return
        wf = self._write_op.open(k, "wb", user_metadata=meta, **cond)
        failed = False
        try:
            for chunk in store.chunks(data, size):
                wf.write(chunk)
        except BaseException:
            failed = True
            raise
        finally:
            if not failed:
                wf.close()

    def _handle_retry_conflict(self, k: str, size: int, sha: str, e1: Exception, e2: Exception):
        """Disambiguate a 412 on retry after a transport error on attempt 1:
        - If HEAD shows another object (different size/sha256), attempt 1 hit a stale socket and
          never landed -> genuine store.Conflict.
        - If HEAD matches (size, sha256) (attempt 1 actually landed and lost its response) or HEAD
          itself fails -> store.Unreachable so seal/merge recover via landed() -> seal.matches()
          without alerting a false Conflict."""
        try:
            st = self._op.stat(k)
        except OPENDAL_ERRORS:
            st = None
        if st is not None and (st.content_length, (st.user_metadata or {}).get("sha256")) != (size, sha):
            raise store.Conflict(f"object store: PUT {k}: HTTP 412 {_brief(e2)}") from None
        raise store.Unreachable(
            f"object store unreachable: PUT {k}: ambiguous 412 after transport error ({_brief(e1)}; retry: {_brief(e2)})"
        ) from None

    def write(self, path: str, data: bytes | BinaryIO, sha: str | None = None, replaces: str | None = None) -> str | None:
        """Write path whole (bytes or file from 0 to its end) and return its ETag. Stores x-amz-meta-sha256,
        and enforces If-None-Match: * (new key) or If-Match: replaces (conditional overwrite), raising store.Conflict
        on precondition failure."""
        if isinstance(data, bytes):
            size, sha = len(data), sha or hashlib.sha256(data).hexdigest()
        else:
            size = data.seek(0, os.SEEK_END)
            sha = sha or store.file_sha(data, size)
        if size > store.PUT_MAX:
            raise OSError(errno.EFBIG, f"{path}: {size} bytes is over one PUT's {store.PUT_MAX} limit")
        k = self.key(path)
        cond: dict[str, object] = {"if_match": replaces} if replaces else {"if_not_exists": True}
        meta = {"sha256": sha}
        with store.timed("write"):
            try:
                self._put_once(k, data, size, meta, cond)
            except OPENDAL_ERRORS as e1:
                if not _is_transient_write_error(e1):
                    _raise_mapped("PUT", k, e1)
                time.sleep(_WRITE_RETRY_DELAY_S)
                try:
                    self._put_once(k, data, size, meta, cond)
                except CONFLICT_ERRORS as e2:
                    self._handle_retry_conflict(k, size, sha, e1, e2)
                except OPENDAL_ERRORS as e2:
                    _raise_mapped("PUT", k, e2)
                except OSError as e2:
                    if str(e2).splitlines()[0].strip().startswith(_CONFLICT_PREFIXES):
                        self._handle_retry_conflict(k, size, sha, e1, e2)
                    if str(e2) == "file ended early":
                        raise
                    _raise_file_oserror("PUT", k, e2)
            except OSError as e1:
                if str(e1) == "file ended early":
                    raise
                if not _is_transient_write_error(e1):
                    _raise_file_oserror("PUT", k, e1)
                time.sleep(_WRITE_RETRY_DELAY_S)
                try:
                    self._put_once(k, data, size, meta, cond)
                except CONFLICT_ERRORS as e2:
                    self._handle_retry_conflict(k, size, sha, e1, e2)
                except OPENDAL_ERRORS as e2:
                    _raise_mapped("PUT", k, e2)
                except OSError as e2:
                    if str(e2).splitlines()[0].strip().startswith(_CONFLICT_PREFIXES):
                        self._handle_retry_conflict(k, size, sha, e1, e2)
                    if str(e2) == "file ended early":
                        raise
                    _raise_file_oserror("PUT", k, e2)
            try:
                st = self._op.stat(k)
            except OPENDAL_ERRORS as e:
                _raise_mapped("HEAD", k, e)
        return st.etag

    def head(self, path: str) -> tuple[int, str | None, str | None] | None:
        """(size, x-amz-meta-sha256, ETag) of the object, None when there is none."""
        k = self.key(path)
        with store.timed("head"):
            try:
                m = self._op.stat(k)
            except oex.NotFound:
                return None
            except OPENDAL_ERRORS as e:
                _raise_mapped("HEAD", k, e)
        return (m.content_length, (m.user_metadata or {}).get("sha256"), m.etag)

    def exists(self, path: str) -> bool:
        return self.head(path) is not None

    def delete(self, path: str):
        k = self.key(path)
        with store.timed("delete"):
            try:
                self._op.delete(k)
            except oex.NotFound:
                return
            except OPENDAL_ERRORS as e:
                _raise_mapped("DELETE", k, e)


_UNSUPPORTED_DIR_FSYNC = frozenset(
    e for e in (errno.EINVAL, getattr(errno, "EOPNOTSUPP", None), getattr(errno, "ENOTSUP", None))
    if e is not None
)
_UNSUPPORTED_HARDLINK = frozenset(
    e for e in (
        errno.EPERM,
        errno.EXDEV,
        getattr(errno, "EOPNOTSUPP", None),
        getattr(errno, "ENOTSUP", None),
        getattr(errno, "EACCES", None),
    )
    if e is not None
)


def _fsync_dir_fd(parent: Path, fd: int):
    """fsync one opened directory fd. Tolerates only EINVAL/EOPNOTSUPP/ENOTSUP (NAS mounts without dir fsync);
    all other errors (EIO, EROFS, ESTALE, etc.) raise store.Unreachable."""
    global _dir_sync_warned
    try:
        os.fsync(fd)
    except OSError as e:
        if e.errno in _UNSUPPORTED_DIR_FSYNC:
            if not _dir_sync_warned:
                _dir_sync_warned = True
                log.warning("store: cold directory filesystem does not support directory fsync (%s): %s", parent, e)
            return
        raise store.Unreachable(f"cold storage directory fsync failed: {parent}: {e}") from None


def _sync_dir_fds(dir_fds: list[tuple[Path, int]]):
    """fsync an entire opened directory chain from deepest parent up to root."""
    if sys.platform == "win32":
        return
    for parent, fd in dir_fds:
        _fsync_dir_fd(parent, fd)


def _sync_cold_dirs(dirs: list[Path] | set[Path]):
    """fsync required parent directories by path (never silently skips missing directories)."""
    global _dir_sync_warned
    if sys.platform == "win32":
        return
    for parent in dirs:
        try:
            store.sync_dirs({parent})
        except OSError as e:
            if e.errno in _UNSUPPORTED_DIR_FSYNC:
                if not _dir_sync_warned:
                    _dir_sync_warned = True
                    log.warning("store: cold directory filesystem does not support directory fsync (%s): %s", parent, e)
                continue
            raise store.Unreachable(f"cold storage directory fsync failed: {parent}: {e}") from None


def _rel_parts(key: str) -> tuple[str, ...]:
    parts = PurePosixPath(key).parts
    if not parts or any(p in ("", ".", "..", "/") for p in parts):
        raise store.Unreachable(f"cold storage invalid key: {key!r}")
    return parts


class OpenDALDirStore:
    """Mounted HDD / NAS cold directory store.

    Verifies the mount marker (.alldayrec-cold) at construction and on every operation (never auto-creates it).
    On POSIX, binds verification and all directory/file I/O to an opened mount directory fd (dir_fd with O_NOFOLLOW)
    so an unmount/remount race cannot write through onto the underlying SSD mountpoint; on Windows, uses OpenDAL fs
    with separate read/write operators and pre/post mount checks on every exit path. Stores no xattrs (checksums live
    in SQLite), refuses overwrites (if_not_exists semantics), and fsyncs both file and full parent directory chain
    before returning or claiming landed files.
    """

    supports_etag = False

    def __init__(self, root: str | Path, prefix: str = ""):
        self.root = Path(root)
        self.marker = self.root / store.COLD_MARKER
        self.prefix = prefix.strip("/") + "/" if prefix.strip("/") else ""
        self._tmp_name = ".alldayrec-tmp"
        self._tmp_dir = self.root / self._tmp_name
        self._lock = threading.RLock()
        self._root_fd: int | None = None
        self._mount_id: tuple[int, int] | None = None
        self._read_op: opendal.Operator | None = None
        self._write_op: opendal.Operator | None = None
        self.check_ready()

    def _reset_mount_locked(self):
        if self._root_fd is not None:
            try:
                os.close(self._root_fd)
            except OSError:
                pass
            self._root_fd = None
        self._mount_id = None
        self._read_op = None
        self._write_op = None

    def close(self):
        with self._lock:
            self._reset_mount_locked()

    def __del__(self):
        try:
            self.close()
        except Exception:
            pass

    def _check_ready_win32(self):
        try:
            ok = self.root.is_dir() and self.marker.is_file()
        except OSError as e:
            with self._lock:
                self._reset_mount_locked()
            raise store.Unreachable(f"cold storage unreachable: {self.marker}: {type(e).__name__}: {e}") from None
        if not ok:
            with self._lock:
                self._reset_mount_locked()
            raise store.Unreachable(f"cold storage marker missing (drive not mounted?): {self.marker}")

    def _acquire_mount(self) -> tuple[int, tuple[int, int]]:
        """Verify mount & marker and return a private dup'd root dir_fd + (st_dev, st_ino). Never creates files/dirs."""
        with self._lock:
            try:
                root_st = os.stat(self.root)
                marker_st = os.stat(self.marker)
            except FileNotFoundError:
                self._reset_mount_locked()
                raise store.Unreachable(f"cold storage marker missing (drive not mounted?): {self.marker}") from None
            except OSError as e:
                self._reset_mount_locked()
                raise store.Unreachable(f"cold storage unreachable: {self.marker}: {type(e).__name__}: {e}") from None
            if not (stat.S_ISDIR(root_st.st_mode) and stat.S_ISREG(marker_st.st_mode) and marker_st.st_dev == root_st.st_dev):
                self._reset_mount_locked()
                raise store.Unreachable(f"cold storage marker missing (drive not mounted?): {self.marker}")
            want_id = (root_st.st_dev, root_st.st_ino)
            if self._root_fd is not None:
                try:
                    fd_st = os.fstat(self._root_fd)
                    m_st = os.stat(store.COLD_MARKER, dir_fd=self._root_fd)
                    if (fd_st.st_dev, fd_st.st_ino) != want_id or not stat.S_ISREG(m_st.st_mode) or m_st.st_dev != fd_st.st_dev:
                        self._reset_mount_locked()
                except OSError:
                    self._reset_mount_locked()
            if self._root_fd is None:
                flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_CLOEXEC", 0)
                try:
                    fd = os.open(self.root, flags)
                except OSError as e:
                    raise store.Unreachable(f"cold storage unreachable: {self.root}: {type(e).__name__}: {e}") from None
                try:
                    fd_st = os.fstat(fd)
                    m_st = os.stat(store.COLD_MARKER, dir_fd=fd)
                    if not (stat.S_ISDIR(fd_st.st_mode) and stat.S_ISREG(m_st.st_mode) and m_st.st_dev == fd_st.st_dev):
                        raise store.Unreachable(f"cold storage marker missing (drive not mounted?): {self.marker}")
                    cur_st = os.stat(self.root)
                    if (fd_st.st_dev, fd_st.st_ino) != (cur_st.st_dev, cur_st.st_ino):
                        raise store.Unreachable(f"cold storage mount changed during open: {self.root}")
                except BaseException:
                    os.close(fd)
                    raise
                self._root_fd = fd
                self._mount_id = (fd_st.st_dev, fd_st.st_ino)
            return os.dup(self._root_fd), self._mount_id

    def _verify_mount_after(self, op_fd: int, mount_id: tuple[int, int]):
        """Verify mount identity and marker remained intact through the operation; invalidate handle on failure."""
        try:
            path_st = os.stat(self.root)
            fd_st = os.fstat(op_fd)
            m_st = os.stat(store.COLD_MARKER, dir_fd=op_fd)
            ok = (
                (fd_st.st_dev, fd_st.st_ino) == mount_id
                and (path_st.st_dev, path_st.st_ino) == mount_id
                and stat.S_ISREG(m_st.st_mode)
                and m_st.st_dev == fd_st.st_dev
            )
        except OSError as e:
            with self._lock:
                if self._mount_id == mount_id:
                    self._reset_mount_locked()
            raise store.Unreachable(f"cold storage unmounted during operation: {self.marker}: {type(e).__name__}: {e}") from None
        if not ok:
            with self._lock:
                if self._mount_id == mount_id:
                    self._reset_mount_locked()
            raise store.Unreachable(f"cold storage mount changed or marker missing: {self.marker}")

    def check_ready(self):
        if not _POSIX_DIR_FD:
            self._check_ready_win32()
            return
        op_fd, mount_id = self._acquire_mount()
        try:
            self._verify_mount_after(op_fd, mount_id)
        finally:
            os.close(op_fd)

    def _open_dir_chain(self, op_fd: int, dir_parts: tuple[str, ...], *, create: bool) -> list[tuple[Path, int]]:
        """Open each directory component anchored to op_fd (O_NOFOLLOW). Returns [(path, fd), ...] deepest-first,
        ending with (self.root, op_fd) (caller closes only entries whose fd != op_fd)."""
        flags = (
            os.O_RDONLY
            | getattr(os, "O_DIRECTORY", 0)
            | getattr(os, "O_NOFOLLOW", 0)
            | getattr(os, "O_CLOEXEC", 0)
        )
        chain: list[tuple[Path, int]] = [(self.root, op_fd)]
        cur_path, cur_fd = self.root, op_fd
        try:
            for part in dir_parts:
                next_path = cur_path / part
                if create:
                    try:
                        os.mkdir(part, dir_fd=cur_fd)
                    except FileExistsError:
                        pass
                next_fd = os.open(part, flags, dir_fd=cur_fd)
                chain.append((next_path, next_fd))
                cur_path, cur_fd = next_path, next_fd
        except BaseException:
            for _, fd in reversed(chain[1:]):
                os.close(fd)
            raise
        chain.reverse()
        return chain

    def _close_chain(self, chain: list[tuple[Path, int]], op_fd: int):
        for _, fd in chain:
            if fd != op_fd:
                try:
                    os.close(fd)
                except OSError:
                    pass

    def _win_read_op(self) -> opendal.Operator:
        self._check_ready_win32()
        with self._lock:
            if self._read_op is None:
                try:
                    self._read_op = opendal.Operator.from_config({"scheme": "fs", "root": str(self.root)})
                except OPENDAL_ERRORS as e:
                    _raise_mapped("INIT", str(self.root), e)
            return self._read_op

    def _win_write_op(self) -> opendal.Operator:
        self._check_ready_win32()
        try:
            self._tmp_dir.mkdir(exist_ok=True)
        except OSError as e:
            raise store.Unreachable(f"cold storage temp dir unreachable: {self._tmp_dir}: {e}") from None
        with self._lock:
            if self._write_op is None:
                try:
                    self._write_op = opendal.Operator.from_config({
                        "scheme": "fs",
                        "root": str(self.root),
                        "atomic_write_dir": str(self._tmp_dir),
                    })
                except OPENDAL_ERRORS as e:
                    _raise_mapped("INIT", str(self.root), e)
            return self._write_op

    def key(self, path: str) -> str:
        return store._object_key(self.prefix, path, kv_key="cold_prefix")

    def append(self, path, data):
        raise NotImplementedError("cold files are written whole: an hour is appended to on local disk, then sealed")

    def read(self, path: str, pos: int, size: int) -> bytes:
        k = self.key(path)
        if not _POSIX_DIR_FD:
            with store.timed("read"):
                op = self._win_read_op()
                if size <= 0:
                    self._check_ready_win32()
                    return b""
                try:
                    data = op.read(k, offset=pos, limit=size)
                except oex.RangeNotSatisfied:
                    self._check_ready_win32()
                    return b""
                except oex.NotFound as e:
                    self._check_ready_win32()
                    _raise_mapped("GET", k, e)
                except OPENDAL_ERRORS as e:
                    _raise_mapped("GET", k, e)
                except OSError as e:
                    _raise_file_oserror("GET", k, e)
                self._check_ready_win32()
                return data
        parts = _rel_parts(k)
        with store.timed("read"):
            op_fd, mount_id = self._acquire_mount()
            chain: list[tuple[Path, int]] = []
            fd: int | None = None
            try:
                if size <= 0:
                    self._verify_mount_after(op_fd, mount_id)
                    return b""
                try:
                    chain = self._open_dir_chain(op_fd, parts[:-1], create=False)
                    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0)
                    fd = os.open(parts[-1], flags, dir_fd=chain[0][1])
                except FileNotFoundError:
                    self._verify_mount_after(op_fd, mount_id)
                    raise store.MissingObject(f"object store unreachable: GET {k}: HTTP 404 NotFound") from None
                except OSError as e:
                    self._verify_mount_after(op_fd, mount_id)
                    raise store.Unreachable(f"object store unreachable: GET {k}: {_brief(e)}") from None
                try:
                    chunks = []
                    remaining = size
                    offset = pos
                    while remaining > 0:
                        if hasattr(os, "pread"):
                            part = os.pread(fd, min(remaining, store.COPY_BYTES), offset)
                        else:
                            os.lseek(fd, offset, os.SEEK_SET)
                            part = os.read(fd, min(remaining, store.COPY_BYTES))
                        if not part:
                            break
                        chunks.append(part)
                        offset += len(part)
                        remaining -= len(part)
                    data = b"".join(chunks)
                except OSError as e:
                    raise store.Unreachable(f"object store unreachable: GET {k}: {_brief(e)}") from None
                self._verify_mount_after(op_fd, mount_id)
                return data
            finally:
                if fd is not None:
                    os.close(fd)
                self._close_chain(chain, op_fd)
                os.close(op_fd)

    def download(self, path: str, out: BinaryIO):
        """The whole cold file into out, in bounded reads."""
        k = self.key(path)
        if not _POSIX_DIR_FD:
            with store.timed("read"):
                op = self._win_read_op()
                try:
                    rf = op.open(k, "rb")
                except oex.NotFound as e:
                    self._check_ready_win32()
                    _raise_mapped("GET", k, e)
                except OPENDAL_ERRORS as e:
                    _raise_mapped("GET", k, e)
                except OSError as e:
                    _raise_file_oserror("GET", k, e)
                failed = False
                try:
                    while True:
                        try:
                            data = rf.read(store.COPY_BYTES)
                        except OPENDAL_ERRORS as e:
                            _raise_mapped("GET", k, e)
                        except OSError as e:
                            _raise_file_oserror("GET", k, e)
                        if not data:
                            break
                        out.write(data)
                except BaseException:
                    failed = True
                    raise
                finally:
                    try:
                        rf.close()
                    except OPENDAL_ERRORS as e:
                        if not failed:
                            _raise_mapped("GET", k, e)
                    except OSError as e:
                        if not failed:
                            _raise_file_oserror("GET", k, e)
                out.flush()
                self._check_ready_win32()
            return
        parts = _rel_parts(k)
        with store.timed("read"):
            op_fd, mount_id = self._acquire_mount()
            chain: list[tuple[Path, int]] = []
            fd: int | None = None
            try:
                try:
                    chain = self._open_dir_chain(op_fd, parts[:-1], create=False)
                    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0)
                    fd = os.open(parts[-1], flags, dir_fd=chain[0][1])
                except FileNotFoundError:
                    self._verify_mount_after(op_fd, mount_id)
                    raise store.MissingObject(f"object store unreachable: GET {k}: HTTP 404 NotFound") from None
                except OSError as e:
                    self._verify_mount_after(op_fd, mount_id)
                    raise store.Unreachable(f"object store unreachable: GET {k}: {_brief(e)}") from None
                try:
                    while True:
                        data = os.read(fd, store.COPY_BYTES)
                        if not data:
                            break
                        out.write(data)
                except OSError as e:
                    raise store.Unreachable(f"object store unreachable: GET {k}: {_brief(e)}") from None
                out.flush()
                self._verify_mount_after(op_fd, mount_id)
            finally:
                if fd is not None:
                    os.close(fd)
                self._close_chain(chain, op_fd)
                os.close(op_fd)

    def write(self, path: str, data: bytes | BinaryIO, sha: str | None = None, replaces: str | None = None) -> None:
        """Write path whole to the mounted cold directory without xattrs. Refuses overwrites (if_not_exists),
        fsyncs the file and full parent directory chain, and binds all I/O to the opened mount directory fd."""
        if replaces is not None:
            raise store.Unreachable("cold directory storage does not support if_match/ETag overwrites")
        if isinstance(data, bytes):
            size = len(data)
        else:
            size = data.seek(0, os.SEEK_END)
        if size > store.PUT_MAX:
            raise OSError(errno.EFBIG, f"{path}: {size} bytes is over one PUT's {store.PUT_MAX} limit")
        k = self.key(path)
        if not _POSIX_DIR_FD:
            with store.timed("write"):
                op = self._win_write_op()
                try:
                    if isinstance(data, bytes):
                        op.write(k, data, if_not_exists=True)
                    else:
                        wf = op.open(k, "wb", if_not_exists=True)
                        failed = False
                        try:
                            for chunk in store.chunks(data, size):
                                wf.write(chunk)
                        except BaseException:
                            failed = True
                            raise
                        finally:
                            if not failed:
                                wf.close()
                except OPENDAL_ERRORS as e:
                    _raise_mapped("PUT", k, e)
                except OSError as e:
                    if str(e) == "file ended early":
                        raise
                    _raise_file_oserror("PUT", k, e)
                self._check_ready_win32()
            return None
        parts = _rel_parts(k)
        with store.timed("write"):
            op_fd, mount_id = self._acquire_mount()
            chain: list[tuple[Path, int]] = []
            tmp_fd: int | None = None
            tmp_name: str | None = None
            wf_fd: int | None = None
            try:
                try:
                    try:
                        os.mkdir(self._tmp_name, dir_fd=op_fd)
                    except FileExistsError:
                        pass
                    dflags = (
                        os.O_RDONLY
                        | getattr(os, "O_DIRECTORY", 0)
                        | getattr(os, "O_NOFOLLOW", 0)
                        | getattr(os, "O_CLOEXEC", 0)
                    )
                    tmp_fd = os.open(self._tmp_name, dflags, dir_fd=op_fd)
                    chain = self._open_dir_chain(op_fd, parts[:-1], create=True)
                except OSError as e:
                    self._verify_mount_after(op_fd, mount_id)
                    raise store.Unreachable(f"object store unreachable: PUT {k}: {_brief(e)}") from None
                parent_fd = chain[0][1]
                # Reject existing target early before streaming bytes
                try:
                    os.stat(parts[-1], dir_fd=parent_fd, follow_symlinks=False)
                except FileNotFoundError:
                    pass
                except OSError as e:
                    self._verify_mount_after(op_fd, mount_id)
                    raise store.Unreachable(f"object store unreachable: PUT {k}: {_brief(e)}") from None
                else:
                    self._verify_mount_after(op_fd, mount_id)
                    raise store.Conflict(f"object store: PUT {k}: HTTP 412 AlreadyExists")
                # Write to a temp file anchored to tmp_fd (inside the mounted drive), fsync it, then atomically link
                wflags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0)
                tmp_name = f"{parts[-1]}.{secrets.token_hex(8)}.tmp"
                try:
                    wf_fd = os.open(tmp_name, wflags, 0o666, dir_fd=tmp_fd)
                    if isinstance(data, bytes):
                        mv = memoryview(data)
                        written = 0
                        while written < size:
                            written += os.write(wf_fd, mv[written:])
                    else:
                        for chunk in store.chunks(data, size):
                            mv = memoryview(chunk)
                            written = 0
                            while written < len(chunk):
                                written += os.write(wf_fd, mv[written:])
                    os.fsync(wf_fd)
                    os.close(wf_fd)
                    wf_fd = None
                    try:
                        os.link(tmp_name, parts[-1], src_dir_fd=tmp_fd, dst_dir_fd=parent_fd)
                        os.unlink(tmp_name, dir_fd=tmp_fd)
                        tmp_name = None
                    except FileExistsError:
                        self._verify_mount_after(op_fd, mount_id)
                        raise store.Conflict(f"object store: PUT {k}: HTTP 412 AlreadyExists") from None
                    except OSError as e:
                        if e.errno not in _UNSUPPORTED_HARDLINK:
                            raise
                        # Filesystems without hard links (e.g. exFAT/some SMB): check absence and rename via dir_fd
                        try:
                            os.stat(parts[-1], dir_fd=parent_fd, follow_symlinks=False)
                        except FileNotFoundError:
                            os.rename(tmp_name, parts[-1], src_dir_fd=tmp_fd, dst_dir_fd=parent_fd)
                            tmp_name = None
                        else:
                            raise store.Conflict(f"object store: PUT {k}: HTTP 412 AlreadyExists") from None
                except (store.Conflict, store.Unreachable):
                    raise
                except OSError as e:
                    if str(e) == "file ended early":
                        raise
                    raise store.Unreachable(f"object store unreachable: PUT {k}: {_brief(e)}") from None
                _sync_dir_fds(chain)
                self._verify_mount_after(op_fd, mount_id)
            finally:
                if wf_fd is not None:
                    try:
                        os.close(wf_fd)
                    except OSError:
                        pass
                if tmp_name is not None and tmp_fd is not None:
                    try:
                        os.unlink(tmp_name, dir_fd=tmp_fd)
                    except OSError:
                        pass
                if tmp_fd is not None:
                    try:
                        os.close(tmp_fd)
                    except OSError:
                        pass
                self._close_chain(chain, op_fd)
                os.close(op_fd)
        return None

    def head(self, path: str) -> tuple[int, None, None] | None:
        """(size, None, None) of the cold file, or None when absent (no xattrs, no ETag)."""
        k = self.key(path)
        if not _POSIX_DIR_FD:
            with store.timed("head"):
                op = self._win_read_op()
                try:
                    m = op.stat(k)
                except oex.NotFound:
                    self._check_ready_win32()
                    return None
                except OPENDAL_ERRORS as e:
                    _raise_mapped("HEAD", k, e)
                except OSError as e:
                    _raise_file_oserror("HEAD", k, e)
                self._check_ready_win32()
                return (m.content_length, None, None)
        parts = _rel_parts(k)
        with store.timed("head"):
            op_fd, mount_id = self._acquire_mount()
            chain: list[tuple[Path, int]] = []
            try:
                try:
                    chain = self._open_dir_chain(op_fd, parts[:-1], create=False)
                    st = os.stat(parts[-1], dir_fd=chain[0][1], follow_symlinks=False)
                except FileNotFoundError:
                    self._verify_mount_after(op_fd, mount_id)
                    return None
                except OSError as e:
                    self._verify_mount_after(op_fd, mount_id)
                    raise store.Unreachable(f"object store unreachable: HEAD {k}: {_brief(e)}") from None
                self._verify_mount_after(op_fd, mount_id)
                return (st.st_size, None, None)
            finally:
                self._close_chain(chain, op_fd)
                os.close(op_fd)

    def verify(self, path: str, size: int, sha256: str, *, ensure_durable: bool = False) -> bool:
        """Verify that path exists in the mounted cold directory with exact byte length and SHA-256 content.
        When ensure_durable=True (used before committing SQLite / deleting hot copies), also re-syncs the entire
        parent directory chain so a prior dir-fsync failure or crash cannot leave an unsynced directory entry."""
        k = self.key(path)
        if not _POSIX_DIR_FD:
            with store.timed("head"):
                op = self._win_read_op()
                try:
                    m = op.stat(k)
                except oex.NotFound:
                    self._check_ready_win32()
                    return False
                except OPENDAL_ERRORS as e:
                    _raise_mapped("HEAD", k, e)
                except OSError as e:
                    _raise_file_oserror("HEAD", k, e)
                if m.content_length != size:
                    self._check_ready_win32()
                    return False
                try:
                    rf = op.open(k, "rb")
                except oex.NotFound:
                    self._check_ready_win32()
                    return False
                except OPENDAL_ERRORS as e:
                    _raise_mapped("GET", k, e)
                except OSError as e:
                    _raise_file_oserror("GET", k, e)
                h, total, failed = hashlib.sha256(), 0, False
                try:
                    while True:
                        try:
                            chunk = rf.read(store.COPY_BYTES)
                        except OPENDAL_ERRORS as e:
                            _raise_mapped("GET", k, e)
                        except OSError as e:
                            _raise_file_oserror("GET", k, e)
                        if not chunk:
                            break
                        h.update(chunk)
                        total += len(chunk)
                except BaseException:
                    failed = True
                    raise
                finally:
                    try:
                        rf.close()
                    except OPENDAL_ERRORS as e:
                        if not failed:
                            _raise_mapped("GET", k, e)
                    except OSError as e:
                        if not failed:
                            _raise_file_oserror("GET", k, e)
                self._check_ready_win32()
                return total == size and h.hexdigest() == sha256
        parts = _rel_parts(k)
        with store.timed("head"):
            op_fd, mount_id = self._acquire_mount()
            chain: list[tuple[Path, int]] = []
            fd: int | None = None
            try:
                try:
                    chain = self._open_dir_chain(op_fd, parts[:-1], create=False)
                    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0)
                    fd = os.open(parts[-1], flags, dir_fd=chain[0][1])
                    st = os.fstat(fd)
                except FileNotFoundError:
                    self._verify_mount_after(op_fd, mount_id)
                    return False
                except OSError as e:
                    self._verify_mount_after(op_fd, mount_id)
                    raise store.Unreachable(f"object store unreachable: HEAD {k}: {_brief(e)}") from None
                if st.st_size != size:
                    self._verify_mount_after(op_fd, mount_id)
                    return False
                h, total = hashlib.sha256(), 0
                try:
                    while True:
                        chunk = os.read(fd, store.COPY_BYTES)
                        if not chunk:
                            break
                        h.update(chunk)
                        total += len(chunk)
                except OSError as e:
                    raise store.Unreachable(f"object store unreachable: GET {k}: {_brief(e)}") from None
                matched = total == size and h.hexdigest() == sha256
                if matched and ensure_durable:
                    _sync_dir_fds(chain)
                self._verify_mount_after(op_fd, mount_id)
                return matched
            finally:
                if fd is not None:
                    os.close(fd)
                self._close_chain(chain, op_fd)
                os.close(op_fd)

    def exists(self, path: str) -> bool:
        return self.head(path) is not None

    def delete(self, path: str):
        k = self.key(path)
        if not _POSIX_DIR_FD:
            with store.timed("delete"):
                op = self._win_read_op()
                try:
                    op.delete(k)
                except oex.NotFound:
                    self._check_ready_win32()
                    return
                except OPENDAL_ERRORS as e:
                    _raise_mapped("DELETE", k, e)
                except OSError as e:
                    _raise_file_oserror("DELETE", k, e)
                self._check_ready_win32()
            return
        parts = _rel_parts(k)
        with store.timed("delete"):
            op_fd, mount_id = self._acquire_mount()
            chain: list[tuple[Path, int]] = []
            try:
                try:
                    chain = self._open_dir_chain(op_fd, parts[:-1], create=False)
                    os.unlink(parts[-1], dir_fd=chain[0][1])
                except FileNotFoundError:
                    self._verify_mount_after(op_fd, mount_id)
                    return
                except OSError as e:
                    self._verify_mount_after(op_fd, mount_id)
                    raise store.Unreachable(f"object store unreachable: DELETE {k}: {_brief(e)}") from None
                _sync_dir_fds([chain[0]])
                self._verify_mount_after(op_fd, mount_id)
            finally:
                self._close_chain(chain, op_fd)
                os.close(op_fd)
