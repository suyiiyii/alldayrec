"""The storage interface (store.py): what audio.py relies on of every implementation."""
import io

import numpy as np

from alldayrec import audio, db, seal, store


def test_local(tmp_path):
    db.open_db(tmp_path / "t.db")
    s = store.local()
    assert s.append("chunks/d/2026-10-02/10.ogg", b"abc") == 0
    assert s.append("chunks/d/2026-10-02/10.ogg", io.BytesIO(b"defg")) == 3, "a file's bytes go on where the last ended"
    assert s.read("chunks/d/2026-10-02/10.ogg", 3, 4) == b"defg" and s.read("chunks/d/2026-10-02/10.ogg", 5, 99) == b"fg"
    s.write("rejected/d/1.bin", io.BytesIO(b"xyz"))
    assert (tmp_path / "rejected/d/1.bin").read_bytes() == b"xyz" and s.exists("rejected/d/1.bin")
    s.delete("rejected/d/1.bin")
    s.delete("rejected/d/1.bin")
    assert not s.exists("rejected/d/1.bin"), "deleting what is not there is no error"


def test_local_seals_nothing(tmp_path):
    """STORAGE=local: no store_objects rows, nothing sealed, the hour file stays."""
    db.open_db(tmp_path / "t.db")
    audio.save("phone", 1759370400000, audio.wav(np.zeros(audio.SR, np.int16)), "audio/wav")
    seal.step()
    assert db.conn().execute("SELECT path FROM pieces").fetchone()[0].startswith("chunks/phone/")
    assert db.conn().execute("SELECT count(*) FROM store_objects").fetchone()[0] == 0


def test_s3_signs_the_host_it_sends(tmp_path):
    """An endpoint with its default port written out and a path: the request is signed for the Host header it goes
    with and the path it asks for (a signature over :443 is refused)."""
    import httpx2

    from alldayrec import sigv4
    db.open_db(tmp_path / "t.db")
    seen = []
    s = store.S3("https://s3.example.com:443/base/", "b", "AK", "SK", "", "p/",
                 transport=httpx2.MockTransport(lambda r: seen.append(r) or httpx2.Response(404)))
    assert s.head("s3:chunks/x.ogg") is None
    r = seen[0]
    assert r.headers["host"] == "s3.example.com" and r.url.raw_path == b"/base/b/p/local/chunks/x.ogg"
    want = sigv4.sign("HEAD", "s3.example.com", "/base/b/p/local/chunks/x.ogg", {}, {}, sigv4.EMPTY, "AK", "SK", "us-east-1",
                      r.headers["x-amz-date"])["authorization"]
    assert r.headers["authorization"] == want


def test_store_impl_switch_and_missing_extra(tmp_path, monkeypatch):
    """STORE_IMPL defaults to legacy, rejects unknown values, and fails clearly when opendal is selected without [storage]
    (never silently falling back to legacy)."""
    import importlib.util
    import sys
    import pytest

    assert store.STORE_IMPL == "legacy"
    store.check()

    monkeypatch.setattr(store, "STORE_IMPL", "bogus")
    monkeypatch.setattr(store, "_s3", None)
    with pytest.raises(SystemExit, match="STORE_IMPL"):
        store.check()
    with pytest.raises(ValueError, match="STORE_IMPL"):
        store.s3()

    # STORAGE=local does not require opendal even if STORE_IMPL=opendal is left in .env (server.py gates on seal.on())
    monkeypatch.setattr(store, "STORAGE", "local")
    assert not seal.on()
    monkeypatch.setattr(store, "STORAGE", "s3")
    assert seal.on()

    # Simulate missing opendal package regardless of whether [storage] is installed in this venv
    monkeypatch.setattr(store, "STORE_IMPL", "opendal")
    monkeypatch.setattr(store, "_s3", None)
    real_find_spec = importlib.util.find_spec
    monkeypatch.setattr(importlib.util, "find_spec", lambda name, *a, **k: None if name == "opendal" else real_find_spec(name, *a, **k))
    with pytest.raises(SystemExit, match=r"\[storage\]"):
        store.check()

    for k, v in {"S3_ENDPOINT": "http://127.0.0.1:9000", "S3_BUCKET": "b", "S3_ACCESS_KEY": "ak", "S3_SECRET_KEY": "sk"}.items():
        monkeypatch.setenv(k, v)
    monkeypatch.setitem(sys.modules, "opendal", None)
    monkeypatch.delitem(sys.modules, "alldayrec.store_opendal", raising=False)
    with pytest.raises(RuntimeError, match=r"\[storage\]"):
        store.s3()
    assert store._s3 is None, "must not silently fall back to legacy S3"


def test_opendal_exception_mapping_complete(tmp_path, monkeypatch):
    """Every opendal 0.48 exception class inherits directly from Exception; all must map to store.Conflict or
    store.Unreachable (never leaking as unhandled Exception -> HTTP 500)."""
    import importlib.util
    import os
    import pytest

    if importlib.util.find_spec("opendal") is None:
        if os.environ.get("LR_OPENDAL_TEST") == "1":
            raise RuntimeError("LR_OPENDAL_TEST=1 but opendal is not installed")
        pytest.skip("opendal not installed (install [storage] extra)")

    from opendal import exceptions as oex
    from alldayrec import store_opendal

    db.open_db(tmp_path / "t.db")
    all_oex = {v for v in vars(oex).values() if isinstance(v, type) and issubclass(v, Exception)}
    unmapped = {cls for cls in all_oex if not issubclass(cls, store_opendal.OPENDAL_ERRORS)}
    assert not unmapped, f"unmapped opendal exceptions: {unmapped}"

    s = store_opendal.OpenDALStore("http://127.0.0.1:9", "b", "ak", "sk")
    with pytest.raises(NotImplementedError):
        s.append("s3:x", b"1")

    class FakeOp:
        def __init__(self, exc):
            self.exc = exc

        def read(self, *a, **k):
            raise self.exc

        def write(self, *a, **k):
            raise self.exc

        def stat(self, *a, **k):
            raise self.exc

        def delete(self, *a, **k):
            raise self.exc

        def open(self, *a, **k):
            raise self.exc

    monkeypatch.setattr(store_opendal, "_WRITE_RETRY_DELAY_S", 0.0)
    # Verify every opendal exception class is translated on write, read, head, delete, download
    # and preserves the first line of the OpenDAL error (truncated to 200 chars).
    long_detail = "boom-detail-" + "x" * 260 + "\nsecond-line-hidden"
    for cls in sorted(all_oex, key=lambda c: c.__name__):
        fake = FakeOp(cls(long_detail))
        s._op = fake
        s._write_op = fake
        expected = store.Conflict if issubclass(cls, store_opendal.CONFLICT_ERRORS) else store.Unreachable
        with pytest.raises(expected) as exc_info:
            s.write("s3:k", b"data")
        msg = str(exc_info.value)
        detail_part = msg.split("local/k: ", 1)[1].removeprefix("HTTP 412 ").removeprefix("HTTP 404 ")
        assert "boom-detail-" in detail_part and "second-line-hidden" not in msg and len(detail_part) <= 200
        if cls is oex.RangeNotSatisfied:
            assert s.read("s3:k", 0, 4) == b""
        else:
            with pytest.raises(expected, match="boom-detail-"):
                s.read("s3:k", 0, 4)
        if cls is oex.NotFound:
            assert s.head("s3:k") is None
            assert s.delete("s3:k") is None
        else:
            with pytest.raises(expected, match="boom-detail-"):
                s.head("s3:k")
            with pytest.raises(expected, match="boom-detail-"):
                s.delete("s3:k")
        with pytest.raises(expected, match="boom-detail-"):
            s.download("s3:k", io.BytesIO())

    # Verify File OSError wrapping in download() and streaming write(), and that a failed streaming
    # write does NOT call close() (so a partial object is never committed).
    class FakeFile:
        def __init__(self, exc):
            self.exc = exc
            self.closed = False

        def read(self, n=-1):
            raise self.exc

        def write(self, b):
            raise self.exc

        def close(self):
            self.closed = True

    class FakeOpenOp:
        def __init__(self, exc):
            self.exc = exc
            self.files = []

        def open(self, *a, **k):
            f = FakeFile(self.exc)
            self.files.append(f)
            return f

    open_nf = FakeOpenOp(OSError("NotFound (permanent) at read => NoSuchKey"))
    s._op = open_nf
    with pytest.raises(store.Unreachable, match="HTTP 404.*NoSuchKey"):
        s.download("s3:k", io.BytesIO())
    open_cnm = FakeOpenOp(OSError("ConditionNotMatch (permanent) at write => PreconditionFailed"))
    s._write_op = open_cnm
    with pytest.raises(store.Conflict, match="PreconditionFailed"):
        s.write("s3:k", io.BytesIO(b"abc"))
    assert len(open_cnm.files) == 1 and not open_cnm.files[0].closed, "direct 412: no retry, no close on failed write"
    open_unexp = FakeOpenOp(OSError("Unexpected (temporary) at read => connection reset"))
    s._op = open_unexp
    with pytest.raises(store.Unreachable, match="connection reset"):
        s.download("s3:k", io.BytesIO())

    # Verify write() retries once on transient Unexpected (stale pooled socket) and turns an
    # ambiguous 412 after a prior transport error into store.Unreachable (never false Conflict).
    class SeqWriteOp:
        def __init__(self, outcomes):
            self.outcomes = list(outcomes)
            self.calls = 0

        def write(self, *a, **k):
            self.calls += 1
            out = self.outcomes.pop(0)
            if isinstance(out, Exception):
                raise out

    class DummyStatOp:
        def __init__(self, size=2, sha=None, etag='"e1"'):
            self.size = size
            self.sha = sha
            self.etag = etag

        def stat(self, k):
            meta = {"sha256": self.sha} if self.sha is not None else None
            return type("M", (), {"content_length": self.size, "user_metadata": meta, "etag": self.etag})()

    import hashlib
    ok_sha = hashlib.sha256(b"ok").hexdigest()
    s._op = DummyStatOp(size=2, sha=ok_sha)
    s._write_op = SeqWriteOp([oex.Unexpected("Connection reset by peer"), None])
    assert s.write("s3:k", b"ok") == '"e1"' and s._write_op.calls == 2

    # Attempt 1 landed (HEAD matches size/sha256) -> retry gets 412 -> Unreachable (ambiguous 412)
    s._write_op = SeqWriteOp([oex.Unexpected("Connection reset by peer"), oex.ConditionNotMatch("PreconditionFailed")])
    with pytest.raises(store.Unreachable, match="ambiguous 412"):
        s.write("s3:k", b"ok")
    assert s._write_op.calls == 2

    # Attempt 1 hit stale socket (HEAD shows a different object) -> retry gets 412 -> genuine Conflict
    s._op = DummyStatOp(size=99, sha="other-sha")
    s._write_op = SeqWriteOp([oex.Unexpected("Connection reset by peer"), oex.ConditionNotMatch("PreconditionFailed")])
    with pytest.raises(store.Conflict):
        s.write("s3:k", b"ok")
    assert s._write_op.calls == 2

    s._write_op = SeqWriteOp([oex.ConditionNotMatch("PreconditionFailed")])
    with pytest.raises(store.Conflict):
        s.write("s3:k", b"ok")
    assert s._write_op.calls == 1

    assert store_opendal._no_proxy_hosts("http://127.0.0.1:9000") == ["127.0.0.1"]
    assert store_opendal._no_proxy_hosts("http://[::1]:9000") == ["::1"]
    assert store_opendal._no_proxy_hosts("https://s3.example.com:443/base") == ["s3.example.com", ".s3.example.com"]
    assert store_opendal._no_proxy_hosts("s3.example.com") == ["s3.example.com", ".s3.example.com"]


def test_opendal_retry_layer_and_conditional_write_isolation(tmp_path, monkeypatch):
    """Deterministic stub-HTTP verification that RetryLayer heals transient TCP RST / 500 errors on every
    idempotent operation (head, read, download, delete, post-write stat), while conditional write() runs on the
    unlayered base operator (no RetryLayer automatic retries: direct 412 = 1 attempt, transient error = at most
    1 explicit retry, and RST->412 raises store.Unreachable rather than false store.Conflict)."""
    import collections
    import hashlib
    import http.server
    import importlib.util
    import os
    import socket
    import struct
    import threading
    import pytest

    if importlib.util.find_spec("opendal") is None:
        if os.environ.get("LR_OPENDAL_TEST") == "1":
            raise RuntimeError("LR_OPENDAL_TEST=1 but opendal is not installed")
        pytest.skip("opendal not installed (install [storage] extra)")

    from alldayrec import store_opendal

    db.open_db(tmp_path / "t.db")
    monkeypatch.setattr(store_opendal, "_WRITE_RETRY_DELAY_S", 0.0)

    # Queue of scripted outcomes per (method, path): "rst" sends an immediate TCP RST (ECONNRESET),
    # otherwise (status_code, headers_dict, body_bytes).
    scripts: dict[tuple[str, str], collections.deque] = {}
    counts: collections.Counter = collections.Counter()
    lock = threading.Lock()

    precond_xml = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<Error><Code>PreconditionFailed</Code><Message>Precondition failed</Message></Error>'
    )
    err500_xml = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<Error><Code>InternalError</Code><Message>Injected 500</Message></Error>'
    )

    class StubHandler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def _handle(self):
            cl = int(self.headers.get("Content-Length", "0"))
            if cl:
                self.rfile.read(cl)
            key = (self.command, self.path)
            with lock:
                counts[key] += 1
                q = scripts.get(key)
                action = q.popleft() if q else (500, {}, err500_xml)
            if action == "rst":
                self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                self.close_connection = True
                return
            status, hdrs, body = action
            self.send_response(status)
            for k, v in hdrs.items():
                self.send_header(k, v)
            if self.command != "HEAD" and "Content-Length" not in hdrs:
                self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            if self.command != "HEAD" and body:
                self.wfile.write(body)
            self.close_connection = True

        do_HEAD = do_GET = do_PUT = do_DELETE = _handle

        def log_message(self, *a):
            pass

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), StubHandler)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    try:
        s = store_opendal.OpenDALStore(f"http://127.0.0.1:{port}", "b", "ak", "sk")

        # 1. head(): first attempt TCP RST -> RetryLayer retries -> succeeds
        scripts[("HEAD", "/b/local/h.ogg")] = collections.deque([
            "rst",
            (200, {"Content-Length": "10", "ETag": '"e-head"', "x-amz-meta-sha256": "sha-h"}, b""),
        ])
        assert s.head("s3:h.ogg") == (10, "sha-h", '"e-head"')
        assert counts[("HEAD", "/b/local/h.ogg")] == 2

        # 2. head(): HTTP 500 -> RetryLayer retries -> succeeds
        scripts[("HEAD", "/b/local/h500.ogg")] = collections.deque([
            (500, {}, err500_xml),
            (200, {"Content-Length": "5", "ETag": '"e-500"', "x-amz-meta-sha256": "sha-500"}, b""),
        ])
        assert s.head("s3:h500.ogg") == (5, "sha-500", '"e-500"')
        assert counts[("HEAD", "/b/local/h500.ogg")] == 2

        # 3. read(): first attempt TCP RST -> RetryLayer retries -> succeeds
        scripts[("GET", "/b/local/r.ogg")] = collections.deque([
            "rst",
            (206, {"Content-Range": "bytes 2-4/10", "Content-Length": "3"}, b"234"),
        ])
        assert s.read("s3:r.ogg", 2, 3) == b"234"
        assert counts[("GET", "/b/local/r.ogg")] == 2

        # 4. download(): first attempt TCP RST -> RetryLayer retries -> succeeds
        scripts[("GET", "/b/local/dl.ogg")] = collections.deque([
            "rst",
            (200, {"Content-Length": "10"}, b"downloaded"),
        ])
        buf = io.BytesIO()
        s.download("s3:dl.ogg", buf)
        assert buf.getvalue() == b"downloaded"
        assert counts[("GET", "/b/local/dl.ogg")] == 2

        # 5. delete(): first attempt TCP RST -> RetryLayer retries -> succeeds
        scripts[("DELETE", "/b/local/d.ogg")] = collections.deque([
            "rst",
            (204, {}, b""),
        ])
        s.delete("s3:d.ogg")
        assert counts[("DELETE", "/b/local/d.ogg")] == 2

        # 6. write() succeeds on PUT #1, then post-write stat() hits TCP RST -> RetryLayer retries stat() only
        w_sha = hashlib.sha256(b"data").hexdigest()
        scripts[("PUT", "/b/local/w.ogg")] = collections.deque([
            (200, {"ETag": '"e-put"'}, b""),
        ])
        scripts[("HEAD", "/b/local/w.ogg")] = collections.deque([
            "rst",
            (200, {"Content-Length": "4", "ETag": '"e-put"', "x-amz-meta-sha256": w_sha}, b""),
        ])
        assert s.write("s3:w.ogg", b"data") == '"e-put"'
        assert counts[("PUT", "/b/local/w.ogg")] == 1, "PUT must not be retried when only post-write stat resets"
        assert counts[("HEAD", "/b/local/w.ogg")] == 2, "post-write stat must retry via RetryLayer"

        # 7. Conditional write isolation (NOT wrapped in RetryLayer):
        # 7a. Direct 412 -> 1 attempt only, raises store.Conflict
        scripts[("PUT", "/b/local/c1.ogg")] = collections.deque([
            (412, {}, precond_xml),
            (200, {"ETag": '"never"'}, b""),
        ])
        with pytest.raises(store.Conflict):
            s.write("s3:c1.ogg", b"x")
        assert counts[("PUT", "/b/local/c1.ogg")] == 1

        # 7b. PUT #1 RST (lost response: object landed with matching size+sha) -> retry hits 412 -> store.Unreachable
        x_sha = hashlib.sha256(b"x").hexdigest()
        scripts[("PUT", "/b/local/c2.ogg")] = collections.deque([
            "rst",
            (412, {}, precond_xml),
        ])
        scripts[("HEAD", "/b/local/c2.ogg")] = collections.deque([
            (200, {"Content-Length": "1", "ETag": '"e-landed"', "x-amz-meta-sha256": x_sha}, b""),
        ])
        with pytest.raises(store.Unreachable, match="ambiguous 412"):
            s.write("s3:c2.ogg", b"x")
        assert counts[("PUT", "/b/local/c2.ogg")] == 2

        # 7b2. PUT #1 RST (stale socket: server holds a different object) -> retry hits 412 -> genuine store.Conflict
        scripts[("PUT", "/b/local/c2b.ogg")] = collections.deque([
            "rst",
            (412, {}, precond_xml),
        ])
        scripts[("HEAD", "/b/local/c2b.ogg")] = collections.deque([
            (200, {"Content-Length": "9", "ETag": '"e-other"', "x-amz-meta-sha256": "other-sha"}, b""),
        ])
        with pytest.raises(store.Conflict):
            s.write("s3:c2b.ogg", b"x")
        assert counts[("PUT", "/b/local/c2b.ogg")] == 2

        # 7c. Two consecutive RSTs on PUT -> fails after exactly 2 attempts (1 initial + 1 explicit retry);
        # if RetryLayer(max_times=3) were attached to _write_op, attempt 3 would hit the queued 200 and succeed.
        scripts[("PUT", "/b/local/c3.ogg")] = collections.deque([
            "rst",
            "rst",
            (200, {"ETag": '"would-only-run-with-retry-layer"'}, b""),
        ])
        with pytest.raises(store.Unreachable):
            s.write("s3:c3.ogg", b"x")
        assert counts[("PUT", "/b/local/c3.ogg")] == 2, "conditional write must not use RetryLayer's multi-retry loop"
    finally:
        srv.shutdown()
        srv.server_close()
