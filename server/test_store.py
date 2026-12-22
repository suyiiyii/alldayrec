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

    # Verify every opendal exception class is translated on write, read, head, delete, download
    for cls in sorted(all_oex, key=lambda c: c.__name__):
        s._op = FakeOp(cls("boom"))
        expected = store.Conflict if issubclass(cls, store_opendal.CONFLICT_ERRORS) else store.Unreachable
        with pytest.raises(expected):
            s.write("s3:k", b"data")
        if cls is oex.RangeNotSatisfied:
            assert s.read("s3:k", 0, 4) == b""
        else:
            with pytest.raises(expected):
                s.read("s3:k", 0, 4)
        if cls is oex.NotFound:
            assert s.head("s3:k") is None
            assert s.delete("s3:k") is None
        else:
            with pytest.raises(expected):
                s.head("s3:k")
            with pytest.raises(expected):
                s.delete("s3:k")
        with pytest.raises(expected):
            s.download("s3:k", io.BytesIO())

    # Verify File OSError wrapping in download() and streaming write()
    class FakeFile:
        def __init__(self, exc):
            self.exc = exc

        def read(self, n=-1):
            raise self.exc

        def write(self, b):
            raise self.exc

        def close(self):
            pass

    class FakeOpenOp:
        def __init__(self, exc):
            self.exc = exc

        def open(self, *a, **k):
            return FakeFile(self.exc)

    s._op = FakeOpenOp(OSError("NotFound (permanent) at read => NoSuchKey"))
    with pytest.raises(store.Unreachable, match="HTTP 404"):
        s.download("s3:k", io.BytesIO())
    s._op = FakeOpenOp(OSError("ConditionNotMatch (permanent) at write => PreconditionFailed"))
    with pytest.raises(store.Conflict):
        s.write("s3:k", io.BytesIO(b"abc"))
    s._op = FakeOpenOp(OSError("Unexpected (temporary) at read => connection reset"))
    with pytest.raises(store.Unreachable, match="unreachable"):
        s.download("s3:k", io.BytesIO())

    assert store_opendal._no_proxy_hosts("http://127.0.0.1:9000") == ["127.0.0.1"]
    assert store_opendal._no_proxy_hosts("http://[::1]:9000") == ["::1"]
    assert store_opendal._no_proxy_hosts("https://s3.example.com:443/base") == ["s3.example.com", ".s3.example.com"]
