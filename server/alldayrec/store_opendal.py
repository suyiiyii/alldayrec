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
import sys
import time
from pathlib import Path
from typing import BinaryIO
from urllib.parse import urlsplit

import opendal
from opendal import exceptions as oex

from alldayrec import store

log = logging.getLogger("live")
_dir_sync_warned = False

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


def _sync_cold_dirs(dirs: set[Path]):
    """fsync parent directories after OpenDAL fs writes (OpenDAL 0.48 fsyncs the file fd, not parent dirs).
    Tolerates filesystems (e.g. SMB/CIFS) that reject fsync on directory fds while surfacing real I/O errors."""
    global _dir_sync_warned
    if sys.platform == "win32":
        return
    for parent in dirs:
        if not parent.is_dir():
            continue
        try:
            store.sync_dirs({parent})
        except OSError as e:
            if e.errno in _UNSUPPORTED_DIR_FSYNC:
                if not _dir_sync_warned:
                    _dir_sync_warned = True
                    log.warning("store: cold directory filesystem does not support directory fsync (%s): %s", parent, e)
                continue
            raise store.Unreachable(f"cold storage directory fsync failed: {parent}: {e}") from None


class OpenDALDirStore:
    """Mounted HDD / NAS cold directory store backed by Apache OpenDAL fs (opendal==0.48.0).

    Never auto-creates the mount marker (.alldayrec-cold) and checks it before every operation so an
    unmounted drive never falls through to an empty directory on the root SSD. Stores no xattrs
    (checksums are persisted in SQLite) and refuses overwrites (if_not_exists=True); late merges write
    new generation-tagged files and delete the old file only after SQLite switches over.
    """

    supports_etag = False

    def __init__(self, root: str | Path, prefix: str = ""):
        self.root = Path(root)
        self.marker = self.root / store.COLD_MARKER
        self.prefix = prefix.strip("/") + "/" if prefix.strip("/") else ""
        self._tmp_dir = self.root / ".alldayrec-tmp"
        self._op: opendal.Operator | None = None

    def check_ready(self):
        try:
            ok = self.root.is_dir() and self.marker.is_file()
        except OSError as e:
            raise store.Unreachable(f"cold storage unreachable: {self.marker}: {type(e).__name__}: {e}") from None
        if not ok:
            raise store.Unreachable(f"cold storage marker missing (drive not mounted?): {self.marker}")

    def _operator(self) -> opendal.Operator:
        self.check_ready()
        try:
            self._tmp_dir.mkdir(exist_ok=True)
        except OSError as e:
            raise store.Unreachable(f"cold storage temp dir unreachable: {self._tmp_dir}: {e}") from None
        if self._op is None:
            try:
                self._op = opendal.Operator.from_config({
                    "scheme": "fs",
                    "root": str(self.root),
                    "atomic_write_dir": str(self._tmp_dir),
                })
            except OPENDAL_ERRORS as e:
                _raise_mapped("INIT", str(self.root), e)
        return self._op

    def key(self, path: str) -> str:
        return store._object_key(self.prefix, path, kv_key="cold_prefix")

    def append(self, path, data):
        raise NotImplementedError("cold files are written whole: an hour is appended to on local disk, then sealed")

    def read(self, path: str, pos: int, size: int) -> bytes:
        if size <= 0:
            return b""
        k = self.key(path)
        with store.timed("read"):
            op = self._operator()
            try:
                return op.read(k, offset=pos, limit=size)
            except oex.RangeNotSatisfied:
                return b""
            except OPENDAL_ERRORS as e:
                _raise_mapped("GET", k, e)
            except OSError as e:
                _raise_file_oserror("GET", k, e)

    def download(self, path: str, out: BinaryIO):
        """The whole cold file into out, in bounded reads."""
        k = self.key(path)
        with store.timed("read"):
            op = self._operator()
            try:
                rf = op.open(k, "rb")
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

    def write(self, path: str, data: bytes | BinaryIO, sha: str | None = None, replaces: str | None = None) -> None:
        """Write path whole to the mounted cold directory without xattrs. Refuses overwrites (if_not_exists=True),
        fsyncs file (via OpenDAL 0.48 atomic temp-file write) and parent directories, and verifies the mount marker
        before and after writing."""
        if replaces is not None:
            raise store.Unreachable("cold directory storage does not support if_match/ETag overwrites")
        if isinstance(data, bytes):
            size = len(data)
        else:
            size = data.seek(0, os.SEEK_END)
        if size > store.PUT_MAX:
            raise OSError(errno.EFBIG, f"{path}: {size} bytes is over one PUT's {store.PUT_MAX} limit")
        k = self.key(path)
        with store.timed("write"):
            op = self._operator()
            target_fs = self.root / k
            new_dirs = [d for d in (target_fs, *target_fs.parents) if self.root in d.parents and not d.exists()]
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
            _sync_cold_dirs({d.parent for d in new_dirs} | {target_fs.parent})
            self.check_ready()
        return None

    def head(self, path: str) -> tuple[int, None, None] | None:
        """(size, None, None) of the cold file, or None when absent (no xattrs, no ETag)."""
        k = self.key(path)
        with store.timed("head"):
            op = self._operator()
            try:
                m = op.stat(k)
            except oex.NotFound:
                return None
            except OPENDAL_ERRORS as e:
                _raise_mapped("HEAD", k, e)
            except OSError as e:
                _raise_file_oserror("HEAD", k, e)
        return (m.content_length, None, None)

    def verify(self, path: str, size: int, sha256: str) -> bool:
        """Verify that path exists in the mounted cold directory with exact byte length and SHA-256 content."""
        k = self.key(path)
        with store.timed("head"):
            op = self._operator()
            try:
                m = op.stat(k)
            except oex.NotFound:
                return False
            except OPENDAL_ERRORS as e:
                _raise_mapped("HEAD", k, e)
            except OSError as e:
                _raise_file_oserror("HEAD", k, e)
            if m.content_length != size:
                return False
            try:
                rf = op.open(k, "rb")
            except oex.NotFound:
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
            self.check_ready()
        return total == size and h.hexdigest() == sha256

    def exists(self, path: str) -> bool:
        return self.head(path) is not None

    def delete(self, path: str):
        k = self.key(path)
        with store.timed("delete"):
            op = self._operator()
            try:
                op.delete(k)
            except oex.NotFound:
                return
            except OPENDAL_ERRORS as e:
                _raise_mapped("DELETE", k, e)
            except OSError as e:
                _raise_file_oserror("DELETE", k, e)
            _sync_cold_dirs({(self.root / k).parent})
