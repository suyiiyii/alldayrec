"""OpenDAL-backed remote object store (STORE_IMPL=opendal, optional [storage] extra).

Drop-in replacement for store.S3 with identical key layout (S3_PREFIX<tenant id>/<path>), metadata
(x-amz-meta-sha256), conditional writes (If-None-Match: * / If-Match: <etag>), metrics (store.timed),
and error types (store.Conflict / store.Unreachable). Runs synchronously on the caller's thread
(threads.MEDIA, seal.loop, trim).

Known differences vs legacy store.S3:
- Payload signing: OpenDAL's S3 backend sends ``x-amz-content-sha256: UNSIGNED-PAYLOAD`` instead of
  signing the full payload SHA-256. Integrity is preserved by storing ``x-amz-meta-sha256`` on every
  write and keeping full-download SHA-256 verification in seal.merge() and trim.source().
- ETag retrieval: OpenDAL 0.48 ``write()`` / ``open(..., "wb")`` returns ``None``, so ``write()``
  follows up with a ``stat()`` inside the same ``timed("write")`` block to return the ETag.
  Conditional write safety is unaffected: the write itself is guarded by ``If-None-Match`` /
  ``If-Match``, and callers (seal.py / trim.py) verify ``(size, x-amz-meta-sha256, etag)`` via
  ``seal.matches()`` before committing to SQLite.
"""
import datetime as dt
import errno
import hashlib
import ipaddress
import os
from typing import BinaryIO
from urllib.parse import urlsplit

import opendal
from opendal import exceptions as oex

from alldayrec import store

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


def _raise_mapped(method: str, key: str, exc: Exception):
    if isinstance(exc, CONFLICT_ERRORS):
        raise store.Conflict(f"object store: {method} {key}: HTTP 412 {type(exc).__name__}") from None
    if isinstance(exc, oex.NotFound):
        raise store.Unreachable(f"object store unreachable: {method} {key}: HTTP 404 {type(exc).__name__}") from None
    raise store.Unreachable(f"object store unreachable: {method} {key}: {type(exc).__name__}") from None


def _raise_file_oserror(method: str, key: str, exc: OSError):
    """opendal.file.File wraps OpenDAL errors in plain OSError with '<Kind> (...) at ...' messages."""
    first = str(exc).splitlines()[0] if str(exc) else type(exc).__name__
    if first.startswith(_CONFLICT_PREFIXES):
        raise store.Conflict(f"object store: {method} {key}: HTTP 412 {first}") from None
    if first.startswith("NotFound"):
        raise store.Unreachable(f"object store unreachable: {method} {key}: HTTP 404 {first}") from None
    raise store.Unreachable(f"object store unreachable: {method} {key}: {type(exc).__name__}") from None


class OpenDALStore:
    """S3-compatible object store backed by Apache OpenDAL (opendal==0.48.0)."""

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
        self._op = opendal.Operator.from_config(cfg, context=context)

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
            raise OSError(errno.EFBIG, f"{path}: {size} bytes is over one PUT's {store.PUT_MAX} (no multipart upload)")
        k = self.key(path)
        cond: dict[str, object] = {"if_match": replaces} if replaces else {"if_not_exists": True}
        meta = {"sha256": sha}
        with store.timed("write"):
            if isinstance(data, bytes):
                try:
                    self._op.write(k, data, user_metadata=meta, **cond)
                except OPENDAL_ERRORS as e:
                    _raise_mapped("PUT", k, e)
            else:
                try:
                    wf = self._op.open(k, "wb", user_metadata=meta, **cond)
                except OPENDAL_ERRORS as e:
                    _raise_mapped("PUT", k, e)
                except OSError as e:
                    _raise_file_oserror("PUT", k, e)
                failed = False
                try:
                    for chunk in store.chunks(data, size):
                        try:
                            wf.write(chunk)
                        except OPENDAL_ERRORS as e:
                            _raise_mapped("PUT", k, e)
                        except OSError as e:
                            _raise_file_oserror("PUT", k, e)
                except BaseException:
                    failed = True
                    raise
                finally:
                    try:
                        wf.close()
                    except OPENDAL_ERRORS as e:
                        if not failed:
                            _raise_mapped("PUT", k, e)
                    except OSError as e:
                        if not failed:
                            _raise_file_oserror("PUT", k, e)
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
