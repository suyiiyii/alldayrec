"""STORAGE=s3 on a real S3 protocol (MinIO at TEST_S3_ENDPOINT): the storage interface on objects, an
hour sealed, late pieces staged and merged, reads during a merge, a crash at every step, a longer resend into a sealed
hour, the store down, imports, and tenants kept apart. Skipped (saying why) without a MinIO; failed with LR_S3_TEST=1 (CI)."""
import datetime as dt
import hashlib
import http.server
import importlib.util
import io
import json
import os
import subprocess
import sys
import threading
import uuid

import anyio
import httpx2
import numpy as np
import pytest

from alldayrec import audio, db, monitor, routes_audio, seal, sigv4, store, tenant
from alldayrec.tenant import T

ENDPOINT = os.environ.get("TEST_S3_ENDPOINT")
REQUIRED = os.environ.get("LR_S3_TEST") == "1"  # CI: a MinIO missing or down fails these, never skips them
if not ENDPOINT:
    if REQUIRED:
        raise RuntimeError("LR_S3_TEST=1 but no TEST_S3_ENDPOINT (the MinIO these run on)")
    print("test_store_s3.py skipped: no TEST_S3_ENDPOINT (a MinIO to test on)", file=sys.stderr)
    pytest.skip("no TEST_S3_ENDPOINT (a MinIO to test on)", allow_module_level=True)
KEY, SECRET = os.environ.get("TEST_S3_ACCESS_KEY", "minioadmin"), os.environ.get("TEST_S3_SECRET_KEY", "minioadmin")
BUCKET = os.environ.get("TEST_S3_BUCKET", "alldayrec-test")
H10 = int(dt.datetime(2026, 10, 2, 10, 0).timestamp() * 1000)  # an hour long over: sealed once idle
HAS_OPENDAL = importlib.util.find_spec("opendal") is not None
OPENDAL_REQUIRED = os.environ.get("LR_OPENDAL_TEST") == "1"  # CI: opendal tests fail, never skip, if [storage] is missing


def call(method: str, uri: str, query: dict | None = None) -> httpx2.Response:
    """A signed request outside store.S3 (the bucket, a listing)."""
    host = httpx2.URL(ENDPOINT).netloc.decode()
    h = sigv4.sign(method, host, uri, query or {}, {}, sigv4.EMPTY, KEY, SECRET, "us-east-1",
                   dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ"))
    return httpx2.request(method, ENDPOINT.rstrip("/") + uri, params=query, headers=h, trust_env=False)


def keys(prefix: str) -> list[str]:
    import re
    return re.findall(r"<Key>([^<]+)</Key>", call("GET", f"/{BUCKET}", {"list-type": "2", "prefix": prefix}).text)


def _require_opendal():
    if not HAS_OPENDAL:
        if OPENDAL_REQUIRED:
            raise RuntimeError("LR_OPENDAL_TEST=1 but opendal is not installed (install [storage] extra)")
        pytest.skip("opendal not installed (install [storage] extra to run opendal S3 tests)")


def _setup_s3_env(tmp_path, monkeypatch, impl: str) -> str:
    try:
        made = call("PUT", f"/{BUCKET}").status_code
    except httpx2.HTTPError as e:
        if REQUIRED:
            raise
        pytest.skip(f"MinIO at TEST_S3_ENDPOINT unreachable: {type(e).__name__}")
    assert made in (200, 409), made  # made, or there already
    prefix = f"t-{uuid.uuid4().hex[:8]}/"
    for k, v in {"S3_ENDPOINT": ENDPOINT, "S3_BUCKET": BUCKET, "S3_ACCESS_KEY": KEY, "S3_SECRET_KEY": SECRET, "S3_PREFIX": prefix}.items():
        monkeypatch.setenv(k, v)
    monkeypatch.setattr(store, "STORAGE", "s3")
    monkeypatch.setattr(store, "STORE_IMPL", impl)
    monkeypatch.setattr(store, "_s3", None)
    monkeypatch.setattr(seal, "SEAL_IDLE_S", 0)
    monkeypatch.setattr(seal, "MERGE_IDLE_S", 0)
    db.open_db(tmp_path / "t.db", tmp_path / "rec")
    return prefix


@pytest.fixture(params=["legacy", "opendal"])
def s3(request, tmp_path, monkeypatch):
    """STORAGE=s3 on MinIO under a prefix of this test's own; seal and merge as soon as they may.
    Parametrized across STORE_IMPL=legacy and STORE_IMPL=opendal."""
    impl = request.param
    if impl == "opendal":
        _require_opendal()
    return _setup_s3_env(tmp_path, monkeypatch, impl)


@pytest.fixture
def s3_both(tmp_path, monkeypatch):
    """MinIO fixture for cross-implementation interop tests (requires [storage] extra)."""
    _require_opendal()
    return _setup_s3_env(tmp_path, monkeypatch, "legacy")


def tone(s: float, f: int = 440) -> bytes:
    return subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"sine=f={f}:d={s}", "-c:a", "libopus", "-f", "ogg", "pipe:1"],
                          capture_output=True, check=True).stdout


def rows(device="phone"):
    return db.conn().execute("SELECT * FROM pieces WHERE device = ? ORDER BY start_ms", (device,)).fetchall()


def same(kept: dict):
    """Every row reads back the bytes uploaded for it (kept: start_ms -> bytes)."""
    got = {p["start_ms"]: audio.read(p) for p in rows()}
    assert got == kept, {k: (len(got.get(k, b"")), len(v)) for k, v in kept.items()}


def obj(path: str) -> dict:
    return dict(seal.row(path))


HOUR = "chunks/phone/2026-10-02/10.ogg"
STAGED0, STAGED1 = "staging/chunks/phone/2026-10-02/10.0.ogg", "staging/chunks/phone/2026-10-02/10.1.ogg"


def sealed_hour() -> dict:
    """Two pieces of 10:00 uploaded and the hour sealed."""
    kept = {H10 + i * 2000: tone(2, 300 + 100 * i) for i in range(2)}
    for ms, body in kept.items():
        assert audio.save("phone", ms, body, "audio/ogg") > 1.9
    assert {p["path"] for p in rows()} == {HOUR}, "open: the hour's local file"
    seal.step()
    return kept


def test_interface(s3):
    """store.S3 is a Storage: whole writes, ranged reads (past the end: what there is), head, delete; keys under the
    tenant's prefix, any name."""
    s = store.s3()
    path = "s3:chunks/电话 1/x.ogg"
    s.write(path, b"0123456789")
    assert s.read(path, 2, 3) == b"234" and s.read(path, 8, 10) == b"89" and s.read(path, 10, 5) == b""
    with pytest.raises(store.Conflict):
        s.write(path, io.BytesIO(b"abc"))  # a key there already: never overwritten without its ETag
    etag = s.write(path, io.BytesIO(b"abc"), replaces=s.head(path)[2])
    assert s.head(path) == (3, hashlib.sha256(b"abc").hexdigest(), etag) and s.exists(path)
    with pytest.raises(store.Conflict):
        s.write(path, b"x", replaces=f'"{"0" * 32}"')  # over another version than the one there
    assert keys(s3) == [f"{s3}local/chunks/电话 1/x.ogg"], "S3_PREFIX, the tenant's id, the path"
    s.delete(path)
    assert s.head(path) is None and not s.exists(path)
    with pytest.raises(store.Unreachable, match="HTTP 404"):
        s.read(path, 0, 1)


def test_refused_put_connection_not_reused(s3):
    """MinIO closes the connection of every refused PUT (412), saying nothing: no PUT's connection is kept for the next
    request, or that request goes out on it when the close lands late (a ReadError, store.Unreachable)."""
    s = store.s3()
    etag = s.write("s3:x", b"1")
    if isinstance(s, store.S3):
        pool = s.http._transport._pool  # httpx2's connections kept for reuse
        assert not pool.connections, "a PUT's connection is not kept, refused or not"
    with pytest.raises(store.Conflict):
        s.write("s3:x", b"2")
    if isinstance(s, store.S3):
        assert not s.http._transport._pool.connections
        assert s.head("s3:x")[0] == 1 and s.read("s3:x", 0, 1) == b"1"
    else:
        # Back-to-back 412 -> conditional PUT -> HEAD cycles to pin post-412 ECONNRESET handling
        for i in range(20):
            with pytest.raises(store.Conflict):
                s.write("s3:x", b"conflict")
            payload = f"v{i}".encode()
            etag = s.write("s3:x", payload, replaces=etag)
            assert s.head("s3:x")[0] == len(payload) and s.read("s3:x", 0, len(payload)) == payload


def test_seal(s3):
    kept = sealed_hour()
    assert {p["path"] for p in rows()} == {"s3:" + HOUR} and [p["pos"] for p in rows()] == [0, len(kept[H10])], "pos unchanged"
    assert not (T().recordings / HOUR).exists(), "the local file gone once its rows point at the object"
    o = obj(HOUR)
    assert o["state"] == "sealed" and o["intent"] is None and store.s3().head(HOUR) == (o["size"], o["sha256"], o["etag"])
    assert o["size"] == sum(map(len, kept.values()))
    same(kept)
    x = audio.cut(dt.datetime.fromtimestamp(H10 / 1000 + 0.5), dt.datetime.fromtimestamp(H10 / 1000 + 3), "s16le", "phone")
    assert len(x) > 2 * audio.SR * 2, "played from the object"


def test_not_sealed_early(s3, monkeypatch):
    """The hour now is open till it is over; an over one waits SEAL_IDLE_S after its last piece."""
    now = int(dt.datetime.now().timestamp() * 1000)
    assert audio.save("phone", now, tone(1), "audio/ogg") > 0.9
    monkeypatch.setattr(seal, "SEAL_IDLE_S", 600)
    assert audio.save("phone", H10, tone(1), "audio/ogg") > 0.9
    seal.step()
    assert {p["path"] for p in rows()} == {HOUR, str(audio.hour_file("phone", now, "ogg"))}, "neither is sealed"
    assert obj(HOUR)["seal_at"] >= now + 599_000


def test_late_merge(s3):
    """A piece for a sealed hour: staged locally, read from there, then merged at the object's end; every row reads
    the same bytes before, during and after."""
    kept = sealed_hour()
    size = obj(HOUR)["size"]
    late = H10 + 60_000
    kept[late] = tone(2, 700)
    report = {}
    assert audio.save("phone", late, kept[late], "audio/ogg", report=report) > 1.9
    assert rows()[-1]["path"] == STAGED0 and obj(HOUR)["late_bytes"] == len(kept[late])
    same(kept)
    heard = [audio.samples(p) for p in rows()]
    seal.step()
    assert [p["path"] for p in rows()] == ["s3:" + HOUR] * 3 and rows()[-1]["pos"] == size, "after the bytes there were"
    assert all(np.array_equal(a, audio.samples(p)) for a, p in zip(heard, rows())), "decoded the same from staging (its codec by extension)"
    o = obj(HOUR)
    assert (o["size"], o["late_bytes"], o["gen"], o["intent"]) == (size + len(kept[late]), 0, 1, None)
    assert not (T().recordings / STAGED0).exists()
    same(kept)


def test_read_during_merge(s3, monkeypatch):
    """While the merged object is uploaded and after, a reader with the rows as they were (staging) and one with
    the old object's rows read what was uploaded; once the staging file is gone the old row finds the moved bytes."""
    kept = sealed_hour()
    late = H10 + 60_000
    kept[late] = tone(2, 700)
    audio.save("phone", late, kept[late], "audio/ogg")
    before = {p["start_ms"]: p for p in rows()}
    s3_cls = type(store.s3())
    write, seen = s3_cls.write, []

    def during(self, path, data, sha=None, replaces=None):
        seen.append({ms: audio.read(p) for ms, p in before.items()})  # old object, staging file
        write(self, path, data, sha, replaces)
        seen.append({ms: audio.read(p) for ms, p in before.items()})  # new object, staging file
    monkeypatch.setattr(s3_cls, "write", during)
    seal.step()
    assert seen == [kept, kept]
    assert {ms: audio.read(p) for ms, p in before.items()} == kept, "the staged row as read before: moved"
    assert len(audio.samples(before[late])) > 1.9 * audio.SR


class Crash(Exception):
    pass


def crash_once(monkeypatch, obj_, name):
    """obj_.name raises Crash the first time it is called (a process killed there), then is itself again."""
    real = getattr(obj_, name)
    calls = []

    def f(*a, **k):
        if not calls:
            calls.append(1)
            raise Crash(name)
        return real(*a, **k)
    monkeypatch.setattr(obj_, name, f)
    return calls


@pytest.mark.parametrize("where", ["file_sha", "write", "matches", "commit", "release"])
def test_seal_crash(s3, monkeypatch, where):
    """A crash at each step of a seal: the rows stay readable all along; the next run (after a restart: sweep) ends
    sealed, every row on the object, nothing local. One that crashed after its upload only commits."""
    kept = {H10: tone(2)}
    audio.save("phone", H10, kept[H10], "audio/ogg")
    puts = []
    s3_cls = type(store.s3())
    write = s3_cls.write
    monkeypatch.setattr(s3_cls, "write", lambda self, *a, **k: puts.append(1) or write(self, *a, **k))
    if where == "file_sha":
        crash_once(monkeypatch, store, "file_sha")
    elif where == "write":
        crash_once(monkeypatch, s3_cls, "write")
    elif where == "matches":  # uploaded, crashed before its check: the next run's check finds it done
        crash_once(monkeypatch, seal, "matches")
    elif where == "commit":
        tx = db.tx
        def failing(durable=False):
            import contextlib

            @contextlib.contextmanager
            def cm():
                with tx(durable) as t:
                    yield t
                    if t.execute("SELECT 1 FROM pieces WHERE path LIKE 's3:%'").fetchone():
                        raise Crash()  # rolled back: the rows moved and the row sealed in one transaction, or neither
            return cm()
        monkeypatch.setattr(db, "tx", failing)
    elif where == "release":
        crash_once(monkeypatch, seal, "release")
    seal.step()
    assert rows()[0]["path"] == ("s3:" + HOUR if where == "release" else HOUR)
    assert (T().recordings / HOUR).exists(), "the local file stays till the commit and after it till released"
    same(kept)
    if where == "commit":
        monkeypatch.setattr(db, "tx", tx)
    n = len(puts)
    T().store_retry.clear()
    seal.sweep()  # a restart
    seal.step()
    assert rows()[0]["path"] == "s3:" + HOUR and obj(HOUR)["state"] == "sealed" and not (T().recordings / HOUR).exists()
    same(kept)
    if where in ("matches", "commit"):
        assert len(puts) == n, "the object matched its intent: not uploaded again"


@pytest.mark.parametrize("where", ["download", "write", "matches", "commit", "release"])
def test_merge_crash(s3, monkeypatch, where):
    """A crash at each step of a merge, then another late piece and a restart: every row reads its bytes all along,
    the next run ends with all of them on the object and no staging file left."""
    kept = sealed_hour()
    late = H10 + 60_000
    kept[late] = tone(2, 700)
    audio.save("phone", late, kept[late], "audio/ogg")
    puts = []
    s3_cls = type(store.s3())
    write = s3_cls.write
    monkeypatch.setattr(s3_cls, "write", lambda self, *a, **k: puts.append(1) or write(self, *a, **k))
    if where in ("download", "write"):
        crash_once(monkeypatch, s3_cls, where)
    elif where == "matches":
        crash_once(monkeypatch, seal, "matches")
    elif where == "commit":
        crash_once(monkeypatch, seal, "finish")
    elif where == "release":
        crash_once(monkeypatch, seal, "release")
    seal.step()
    same(kept)
    n = len(puts)
    later = H10 + 120_000
    kept[later] = tone(1, 800)
    audio.save("phone", later, kept[later], "audio/ogg")
    same(kept)
    T().store_retry.clear()
    seal.sweep()
    seal.step()  # the merge left over (or, after release, the later piece)
    T().store_retry.clear()
    seal.step()
    assert {p["path"] for p in rows()} == {"s3:" + HOUR}
    assert not list((T().recordings / "staging").rglob("*.ogg*")), "no staging file left"
    o = obj(HOUR)
    assert store.s3().head(HOUR) == (o["size"], o["sha256"], o["etag"]) and o["late_bytes"] == 0 and o["intent"] is None
    same(kept)
    if where in ("matches", "commit"):
        assert len(puts) == n + 1, "the crashed merge only committed; the later piece one upload more"


def test_longer_resend_into_sealed(s3):
    """The longer copy of a piece of a sealed hour: staged, the row replaced, then merged; the longer is kept."""
    kept = sealed_hour()
    kept[H10] = tone(3, 300)
    assert audio.save("phone", H10, kept[H10], "audio/ogg") > 2.9
    assert rows()[0]["path"] == STAGED0 and rows()[0]["size"] == len(kept[H10])
    same(kept)
    seal.step()
    assert {p["path"] for p in rows()} == {"s3:" + HOUR}
    same(kept)
    assert audio.save("phone", H10, tone(1), "audio/ogg") > 2.9, "a shorter one again: the kept copy's seconds"


def test_store_down(s3, monkeypatch):
    """The object store unreachable: uploads go on (local); seals fail, back off and are counted; sealed audio
    fails to read with a clear error (503 for playback, the stream waits); all of it goes once it is back."""
    kept = sealed_hour()
    monkeypatch.setenv("S3_ENDPOINT", "http://127.0.0.1:9")  # nothing listens
    monkeypatch.setattr(store, "_s3", None)
    later = H10 + 3600_000
    assert audio.save("phone", later, tone(1), "audio/ogg") > 0.9, "an upload does not need the object store"
    seal.step()
    assert rows()[-1]["path"] == "chunks/phone/2026-10-02/11.ogg" and (T().recordings / rows()[-1]["path"]).exists()
    assert T().store_retry[rows()[-1]["path"]][0] == 1, "backed off"
    seal.step()
    assert T().store_retry[rows()[-1]["path"]][0] == 1, "not tried again before its time"
    m = monitor.metrics()
    assert 'lr_store_pending_seal{instance="local"} 1.0' in m and 'lr_store_errors_total{instance="local",op="seal",kind="unreachable"} 1.0' in m
    with pytest.raises(store.Unreachable, match="unreachable"):
        audio.read(rows()[0])
    with pytest.raises(Exception) as e:
        anyio.run(routes_audio.cut, dt.datetime.fromtimestamp(H10 / 1000).isoformat(),
                  dt.datetime.fromtimestamp(H10 / 1000 + 2).isoformat(), "wav", "phone")
    assert getattr(e.value, "status_code", None) == 503 and "chunks" not in e.value.detail and s3 not in e.value.detail, \
        "the key and the store's answer go to the log, not to the client"

    async def first_piece():
        s = audio.stream("phone", None)
        with anyio.move_on_after(1.5):
            async for t, x in s:
                return t
        await s.aclose()
    assert anyio.run(first_piece) is None, "the stream waits on it, not reading it as silence"
    monkeypatch.setenv("S3_ENDPOINT", ENDPOINT)
    monkeypatch.setattr(store, "_s3", None)
    T().store_retry.clear()
    seal.step()
    assert {p["path"] for p in rows()} == {"s3:" + HOUR, "s3:chunks/phone/2026-10-02/11.ogg"}
    same(kept | {later: audio.read(rows()[-1])})


def test_import(s3, monkeypatch):
    """A file longer than WHOLE_S: a file of its own, sealed at once (no idle wait), read by window from the object."""
    monkeypatch.setattr(seal, "SEAL_IDLE_S", 600)
    monkeypatch.setattr(audio, "WHOLE_S", 3)
    body = tone(5)
    with open(T().data / "up.ogg", "w+b") as f:
        f.write(body)
        f.flush()
        assert audio.save_file("phone", H10, f, "audio/ogg") > 4.9
    path = f"chunks/phone/2026-10-02/10.{H10}.{len(body)}.ogg"
    assert rows()[0]["path"] == path
    seal.step()
    p = rows()[0]
    assert p["path"] == "s3:" + path and audio.read(p) == body and not (T().recordings / path).exists()
    x = audio.piece_window(p, audio.SR, audio.SR)
    assert len(x) == audio.SR


def test_too_large(s3, monkeypatch):
    """A file over one PUT stays on local disk, said so, never half-uploaded; its rows read from there."""
    monkeypatch.setattr(store, "PUT_MAX", 10)
    kept = {H10: tone(1)}
    audio.save("phone", H10, kept[H10], "audio/ogg")
    seal.step()
    assert obj(HOUR)["state"] == "local" and rows()[0]["path"] == HOUR and keys(s3) == []
    seal.step()
    audio.save("phone", H10 + 5000, tone(1), "audio/ogg")
    assert rows()[-1]["path"] == HOUR, "it goes on taking pieces"
    with pytest.raises(OSError, match="over one PUT"):
        store.s3().write("s3:x", b"x" * 11)


def test_tenants_apart(s3, tmp_path):
    """Two tenants on one bucket: each one's objects under S3_PREFIX<its id>/, read only as itself."""
    a = T()
    kept = sealed_hour()
    tenant.enter(tenant.Tenant("other", "", tmp_path / "b", tmp_path / "b/rec"))
    (tmp_path / "b").mkdir()
    db.init()
    other = {H10: tone(2, 900)}
    audio.save("phone", H10, other[H10], "audio/ogg")
    seal.step()
    same(other)
    assert sorted(keys(s3)) == [f"{s3}local/{HOUR}", f"{s3}other/{HOUR}"]
    p = rows()[0]
    tenant.enter(a)
    same(kept)
    assert audio.read(p) != other[H10], "the other's row read as this tenant: this tenant's key, never the other's object"


def test_name_collision(s3):
    """Two devices whose names make one file name ("a b", "a_b"): the seal moves the rows of both before the file goes."""
    kept = {H10: tone(1, 300), H10 + 2000: tone(1, 500)}
    audio.save("a b", H10, kept[H10], "audio/ogg")
    audio.save("a_b", H10 + 2000, kept[H10 + 2000], "audio/ogg")
    seal.step()
    got = db.conn().execute("SELECT * FROM pieces ORDER BY start_ms").fetchall()
    assert {p["path"] for p in got} == {"s3:chunks/a_b/2026-10-02/10.ogg"}
    assert {p["start_ms"]: audio.read(p) for p in got} == kept


def test_seal_verified(s3, monkeypatch):
    """An object that is not what was uploaded (a store that kept other bytes) is never committed: the rows stay on
    the local file; nor is it overwritten (it may be another's): the hour stays local, refused (store.Conflict) each
    try, until the key is cleared."""
    kept = {H10: tone(2)}
    audio.save("phone", H10, kept[H10], "audio/ogg")
    s3_cls = type(store.s3())
    write = s3_cls.write
    monkeypatch.setattr(s3_cls, "write", lambda self, path, data, sha=None, replaces=None: write(self, path, b"other bytes"))
    seal.step()
    assert rows()[0]["path"] == HOUR and (T().recordings / HOUR).exists() and obj(HOUR)["state"] == "sealing"
    same(kept)
    monkeypatch.setattr(s3_cls, "write", write)
    T().store_retry.clear()
    seal.step()
    assert rows()[0]["path"] == HOUR and T().store_calls["seal"][1] == {"unreachable": 1, "conflict": 1}, "not overwritten: refused"
    assert 'lr_store_errors_total{instance="local",op="seal",kind="conflict"} 1.0' in monitor.metrics(), "refused, told apart from the store down"
    same(kept)
    store.s3().delete(HOUR)
    T().store_retry.clear()
    seal.step()
    assert rows()[0]["path"] == "s3:" + HOUR
    same(kept)


def test_merge_refuses_changed_object(s3):
    """The object changed since its seal (another writer on the key): no merge onto it; the late piece stays staged."""
    kept = sealed_hour()
    late = H10 + 60_000
    kept[late] = tone(2, 700)
    audio.save("phone", late, kept[late], "audio/ogg")
    store.s3().write(HOUR, b"not the sealed bytes", replaces=obj(HOUR)["etag"])
    writes = T().store_calls["write"][0]
    seal.step()
    assert T().store_calls["write"][0] == writes, "found before any upload (the download is checked)"
    assert rows()[-1]["path"].startswith("staging/chunks/phone/2026-10-02/10.") and audio.read(rows()[-1]) == kept[late]
    assert store.s3().read(HOUR, 0, 100) == b"not the sealed bytes", "not overwritten"


def test_resend_during_merge(s3, monkeypatch):
    """A longer copy of a staged piece arriving while that piece is merged: the merge leaves the new row alone (it
    goes to the next staging file and the next merge)."""
    kept = sealed_hour()
    late = H10 + 60_000
    audio.save("phone", late, tone(2, 700), "audio/ogg")
    kept[late] = tone(3, 700)
    s3_cls = type(store.s3())
    write = s3_cls.write

    def during(self, path, data, sha=None, replaces=None):
        audio.save("phone", late, kept[late], "audio/ogg")
        write(self, path, data, sha, replaces)
    monkeypatch.setattr(s3_cls, "write", during)
    seal.step()
    assert rows()[-1]["path"] == STAGED1 and audio.read(rows()[-1]) == kept[late]
    monkeypatch.setattr(s3_cls, "write", write)
    seal.step()
    assert {p["path"] for p in rows()} == {"s3:" + HOUR}
    same(kept)


def test_staged_codec(s3):
    """A staging file keeps its extension last: a staged iPhone AAC piece is cut to the samples its client wrote, as
    from its hour file and from the object."""
    aac = lambda s: subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"sine=f=440:r=16000:d={s}", "-c:a", "aac",
                                    "-f", "adts", "pipe:1"], capture_output=True, check=True).stdout
    n = 16000
    audio.save("iphone", H10, aac(1.2), "audio/aac", n=n)
    seal.step()
    audio.save("iphone", H10 + 60_000, aac(1.2), "audio/aac", n=n)
    got = rows("iphone")
    assert [p["path"] for p in got] == ["s3:chunks/iphone/2026-10-02/10.aac", "staging/chunks/iphone/2026-10-02/10.0.aac"]
    assert [len(audio.samples(p)) for p in got] == [n, n]
    seal.step()
    assert [len(audio.samples(p)) for p in rows("iphone")] == [n, n]


def test_two_codecs_one_hour(s3):
    """A device that changed codec within an hour has two hour files (10.ogg, 10.aac): each merge takes only its own
    file's staged pieces."""
    aac = subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=f=440:r=16000:d=1.2", "-c:a", "aac", "-f", "adts", "pipe:1"],
                         capture_output=True, check=True).stdout
    kept = {H10: tone(1), H10 + 5000: aac}
    audio.save("phone", H10, kept[H10], "audio/ogg")
    audio.save("phone", H10 + 5000, aac, "audio/aac", n=16000)
    seal.step()
    kept |= {H10 + 60_000: tone(1, 600), H10 + 65_000: aac}
    audio.save("phone", H10 + 60_000, kept[H10 + 60_000], "audio/ogg")
    audio.save("phone", H10 + 65_000, aac, "audio/aac", n=16000)
    seal.step()
    assert [p["path"] for p in rows()] == ["s3:" + HOUR, "s3:chunks/phone/2026-10-02/10.aac"] * 2
    same(kept)


def test_rollback_to_local_then_s3(s3, monkeypatch):
    """STORAGE=s3, then local for a while (a rollback: a late piece goes to a new hour file, from 0), then s3 again:
    the restart's sweep keeps that file and its row (it is not the sealed object's bytes); nothing reads another's."""
    kept = sealed_hour()
    monkeypatch.setattr(store, "STORAGE", "local")
    late = H10 + 60_000
    kept[late] = tone(2, 700)
    audio.save("phone", late, kept[late], "audio/ogg")
    assert rows()[-1]["path"] == HOUR and rows()[-1]["pos"] == 0
    monkeypatch.setattr(store, "STORAGE", "s3")
    seal.sweep()
    seal.step()
    assert rows()[-1]["path"] == HOUR and (T().recordings / HOUR).exists()
    same(kept)


def test_two_instances_same_prefix(s3, tmp_path):
    """Two server instances on one bucket, the same S3_PREFIX, tenant and device: the second's seal is refused (the
    key is taken), never over the first's object; its rows stay on its local file."""
    a = T()
    kept = sealed_hour()
    (tmp_path / "b").mkdir()
    b = db.open_db(tmp_path / "b/t.db", tmp_path / "b/rec")  # another instance: tenant "local" again
    other = {H10: tone(2, 900)}
    audio.save("phone", H10, other[H10], "audio/ogg")
    seal.step()
    assert rows()[0]["path"] == HOUR and T().store_calls["seal"][1] == {"conflict": 1}, "refused (store.Conflict)"
    same(other)
    tenant.enter(a)
    same(kept)
    assert b is not a


def test_prefix_kept(s3, monkeypatch):
    """A tenant's objects stay under the prefix its store took first (kv s3_prefix), whatever S3_PREFIX the process
    it runs in has later (tenants.sh merge into another instance)."""
    kept = sealed_hour()
    assert db.kv("s3_prefix") == f"{s3}local/"
    monkeypatch.setenv("S3_PREFIX", "another/")
    monkeypatch.setattr(store, "_s3", None)
    T().store_prefix = None  # a new process
    same(kept)


def test_name_collision_late(s3):
    """Two devices whose names make one file name, both with a late piece in the sealed hour: both merged, the
    staging file gone."""
    kept = {H10: tone(1, 300), H10 + 2000: tone(1, 500)}
    audio.save("a b", H10, kept[H10], "audio/ogg")
    audio.save("a_b", H10 + 2000, kept[H10 + 2000], "audio/ogg")
    seal.step()
    kept |= {H10 + 60_000: tone(1, 600), H10 + 62_000: tone(1, 800)}
    audio.save("a b", H10 + 60_000, kept[H10 + 60_000], "audio/ogg")
    audio.save("a_b", H10 + 62_000, kept[H10 + 62_000], "audio/ogg")
    seal.step()
    got = db.conn().execute("SELECT * FROM pieces ORDER BY start_ms").fetchall()
    assert {p["path"] for p in got} == {"s3:chunks/a_b/2026-10-02/10.ogg"}
    assert {p["start_ms"]: audio.read(p) for p in got} == kept
    assert seal.pending()["local_bytes"] == 0


def test_piece_file_deleted_mid_copy(s3, monkeypatch):
    """A long import copied out in bounded reads while its seal deletes the local file between two of them: the copy
    starts again from the object."""
    monkeypatch.setattr(seal, "SEAL_IDLE_S", 600)
    monkeypatch.setattr(audio, "WHOLE_S", 3)
    monkeypatch.setattr(audio, "COPY_BYTES", 1000)
    body = tone(5)
    with open(T().data / "up.ogg", "w+b") as f:
        f.write(body)
        f.flush()
        audio.save_file("phone", H10, f, "audio/ogg")
    p = rows()[0]
    read, calls = store.Local.read, []

    def sealing(self, path, pos, size):
        calls.append(1)
        if len(calls) == 2:
            seal.step()
        return read(self, path, pos, size)
    monkeypatch.setattr(store.Local, "read", sealing)
    with audio.piece_file(p) as src:
        src.seek(0)
        assert src.read() == body
    assert rows()[0]["path"].startswith("s3:")


def test_piece_during_seal_upload(s3, monkeypatch):
    """A piece for the hour arriving after its seal's upload, before its check and transaction: staged, not
    appended to the file being sealed (whose bytes past the upload the object never gets)."""
    kept = {H10: tone(2, 300)}
    audio.save("phone", H10, kept[H10], "audio/ogg")
    s3_cls = type(store.s3())
    write, late = s3_cls.write, H10 + 4000
    kept[late] = tone(2, 500)

    def during(self, *a, **k):
        r = write(self, *a, **k)
        if late not in {p["start_ms"] for p in rows()}:
            audio.save("phone", late, kept[late], "audio/ogg")
        return r
    monkeypatch.setattr(s3_cls, "write", during)
    seal.step()
    assert rows()[-1]["path"] == STAGED0
    seal.step()
    same(kept)
    assert {p["path"] for p in rows()} == {"s3:" + HOUR}


def test_local_bytes_counts_what_waits(s3):
    """lr_store_local_bytes: the hour files not yet sealed and the staging files, not the recordings from before
    STORAGE=s3 (a file no store_objects row has)."""
    old = T().recordings / "chunks/phone/2026-10-01/09.ogg"
    old.parent.mkdir(parents=True)
    old.write_bytes(b"x" * 1000)
    body = tone(1)
    audio.save("phone", H10, body, "audio/ogg")
    assert seal.pending()["local_bytes"] == len(body)
    seal.step()
    assert seal.pending()["local_bytes"] == 0


def test_late_span_waits_out_the_store(s3, monkeypatch):
    """A late span whose audio cannot be read (store.Unreachable) gives its try back and waits; it never ends
    failed for an outage."""
    from alldayrec import late, late_store
    span = {"id": 1, "tries": 1}
    db.conn().execute("INSERT INTO late_spans (id, device, start_ms, end_ms, first_ms, last_ms, status, tries, ranges) "
                      "VALUES (1, 'phone', 0, 1000, 0, 0, 'processing', 3, '[[0, 1000]]')")
    claims = [dict(span, tries=3)]
    monkeypatch.setattr(late_store, "recover", lambda: None)
    monkeypatch.setattr(late_store, "claim", lambda: claims.pop() if claims else None)
    monkeypatch.setattr(late_store, "queue_summaries", lambda: None)

    async def down(span):
        raise store.Unreachable("object store unreachable")
    monkeypatch.setattr(late, "process", down)

    async def run():
        with anyio.move_on_after(0.5):
            await late.processor()
    anyio.run(run)
    r = db.conn().execute("SELECT status, tries, note FROM late_spans WHERE id = 1").fetchone()
    assert tuple(r) == ("waiting", 2, "Unreachable"), tuple(r)


def test_snapshot_reads_objects(s3, monkeypatch):
    """final_parity.py snapshot: a sealed hour's rows come with their object, as the hour file they were."""
    import final_parity
    import tarfile
    kept = sealed_hour()
    out = io.BytesIO()
    monkeypatch.setattr(sys, "stdout", io.TextIOWrapper(out))
    final_parity.snapshot(str(T().db), str(T().recordings), "phone", "2026-10-02T09:00", "2026-10-02T11:00")
    sys.stdout.flush()
    with tarfile.open(fileobj=io.BytesIO(out.getvalue())) as t:
        hour = t.extractfile(f"recordings/{HOUR}").read()
        pieces = json.loads(t.extractfile("pieces.json").read())["pieces"]
    assert {p["start_ms"]: hour[p["pos"]:p["pos"] + p["size"]] for p in pieces} == kept and {p["path"] for p in pieces} == {HOUR}


def test_sealing_then_rollback(s3, monkeypatch):
    """Killed after a seal's upload (before its check), then STORAGE=local for a while (a piece appended to the hour
    file past the uploaded bytes), then s3 again: the seal moves only the rows the object holds; the later one stays
    on the file, and the file with it."""
    kept = {H10: tone(2, 300)}
    audio.save("phone", H10, kept[H10], "audio/ogg")
    crash_once(monkeypatch, seal, "matches")
    seal.step()
    monkeypatch.setattr(store, "STORAGE", "local")
    kept[H10 + 60_000] = tone(2, 700)
    audio.save("phone", H10 + 60_000, kept[H10 + 60_000], "audio/ogg")
    monkeypatch.setattr(store, "STORAGE", "s3")
    T().store_retry.clear()
    seal.sweep()
    seal.step()
    assert [p["path"] for p in rows()] == ["s3:" + HOUR, HOUR] and (T().recordings / HOUR).exists()
    same(kept)


def test_merge_put_landing_late(s3, monkeypatch):
    """A merge PUT answered too late (a timeout) that lands only as the next attempt starts, a late piece between:
    the next attempt is refused (the object changed), and the one after finds the first upload there, commits it,
    then merges the rest."""
    kept = sealed_hour()
    kept[H10 + 60_000] = tone(2, 600)
    audio.save("phone", H10 + 60_000, kept[H10 + 60_000], "audio/ogg")
    s3_cls = type(store.s3())
    write, held = s3_cls.write, []

    def timed_out(self, path, data, sha=None, replaces=None):
        if not held:  # the store keeps it, the answer comes too late
            data.seek(0)
            held.append((path, data.read(), sha, replaces))
            raise store.Unreachable("object store unreachable: PUT: ReadTimeout")
        if len(held) == 1:  # it lands just before the retry's PUT
            p, body, s, r = held[0]
            write(self, p, body, s, r)
            held.append(1)
        return write(self, path, data, sha, replaces)
    monkeypatch.setattr(s3_cls, "write", timed_out)
    seal.step()
    kept[H10 + 62_000] = tone(2, 700)
    audio.save("phone", H10 + 62_000, kept[H10 + 62_000], "audio/ogg")
    for _ in range(3):
        T().store_retry.clear()
        seal.step()
        same(kept)
    assert {p["path"] for p in rows()} == {"s3:" + HOUR} and seal.row(HOUR)["late_bytes"] == 0
    assert not list((T().recordings / "staging").rglob("*.ogg"))


def test_no_etag(s3, monkeypatch):
    """A store whose HEAD gives no ETag: the seal stops with a clear error of its own kind (lr_store_errors_total
    kind="no_etag"), the hour stays local and readable."""
    kept = {H10: tone(1)}
    audio.save("phone", H10, kept[H10], "audio/ogg")
    s3_cls = type(store.s3())
    head = s3_cls.head
    monkeypatch.setattr(s3_cls, "head", lambda self, path: (h := head(self, path)) and (*h[:2], None))
    seal.step()
    assert rows()[0]["path"] == HOUR and T().store_calls["seal"][1] == {"no_etag": 1}
    same(kept)


def test_proxy_env_ignored(s3, monkeypatch):
    """Ambient HTTP_PROXY/HTTPS_PROXY/ALL_PROXY (e.g. for overseas LLM/ASR in .env) must never hijack object store
    requests: both a listening trap proxy and an unreachable proxy are bypassed."""
    proxy_hits = []

    class TrapProxy(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            proxy_hits.append((self.command, self.path))
            self.send_response(502)
            self.end_headers()
        do_HEAD = do_PUT = do_DELETE = do_POST = do_CONNECT = do_GET

        def log_message(self, *a):
            pass

    srv = http.server.HTTPServer(("127.0.0.1", 0), TrapProxy)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    try:
        for proxy_url in (f"http://127.0.0.1:{port}", "http://127.0.0.1:9"):
            for var in ("HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"):
                monkeypatch.setenv(var, proxy_url)
            monkeypatch.delenv("NO_PROXY", raising=False)
            monkeypatch.delenv("no_proxy", raising=False)
            monkeypatch.setattr(store, "_s3", None)
            s = store.s3()
            path = f"s3:chunks/proxy-check/{port}-{proxy_url[-1]}.ogg"
            etag = s.write(path, b"proxy-bypass-ok")
            assert s.head(path) == (15, hashlib.sha256(b"proxy-bypass-ok").hexdigest(), etag)
            assert s.read(path, 0, 15) == b"proxy-bypass-ok"
            buf = io.BytesIO()
            s.download(path, buf)
            assert buf.getvalue() == b"proxy-bypass-ok"
            s.delete(path)
            assert s.head(path) is None
        assert proxy_hits == [], f"object store traffic leaked to HTTP_PROXY: {proxy_hits}"
    finally:
        srv.shutdown()
        srv.server_close()


def test_out_of_bounds_reads_and_no_append(s3):
    """Short reads across EOF return remaining bytes (limit, not strict size); reads at or past EOF and on empty
    objects return b''; append() is refused with NotImplementedError."""
    s = store.s3()
    p = "s3:chunks/oob/ten.ogg"
    empty = "s3:chunks/oob/empty.ogg"
    s.write(p, b"0123456789")
    s.write(empty, io.BytesIO(b""))
    assert s.read(p, 7, 10) == b"789"
    assert s.read(p, 10, 5) == b""
    assert s.read(p, 100, 5) == b""
    assert s.read(p, 0, 0) == b""
    assert s.read(p, 0, -5) == b""
    assert s.read(empty, 0, 5) == b""
    assert s.head(empty)[:2] == (0, hashlib.sha256(b"").hexdigest())
    buf = io.BytesIO()
    s.download(empty, buf)
    assert buf.getvalue() == b""
    with pytest.raises(NotImplementedError):
        s.append(p, b"more")


def test_store_down_merge_backoff_and_metrics(s3, monkeypatch):
    """MinIO unreachable during merge backs off and records lr_store_errors_total{op="merge",kind="unreachable"};
    all object store operations map outages to store.Unreachable and record lr_store_* metrics."""
    kept = sealed_hour()
    late = H10 + 60_000
    kept[late] = tone(2, 700)
    audio.save("phone", late, kept[late], "audio/ogg")
    monkeypatch.setenv("S3_ENDPOINT", "http://127.0.0.1:9")
    monkeypatch.setattr(store, "_s3", None)
    s = store.s3()
    for call_fn in (
        lambda: s.head(HOUR),
        lambda: s.read(HOUR, 0, 4),
        lambda: s.download(HOUR, io.BytesIO()),
        lambda: s.write("s3:chunks/down.ogg", b"1"),
        lambda: s.write("s3:chunks/down-io.ogg", io.BytesIO(b"1")),
        lambda: s.delete(HOUR),
    ):
        with pytest.raises(store.Unreachable, match="unreachable"):
            call_fn()
    seal.step()
    assert T().store_retry[HOUR][0] == 1, "merge backed off"
    seal.step()
    assert T().store_retry[HOUR][0] == 1, "not retried before backoff elapses"
    m = monitor.metrics()
    assert 'lr_store_errors_total{instance="local",op="merge",kind="unreachable"} 1.0' in m
    assert 'lr_store_seconds_count{instance="local",op="write"}' in m
    assert 'lr_store_seconds_count{instance="local",op="read"}' in m
    assert 'lr_store_seconds_count{instance="local",op="head"}' in m
    assert 'lr_store_seconds_count{instance="local",op="delete"}' in m
    monkeypatch.setenv("S3_ENDPOINT", ENDPOINT)
    monkeypatch.setattr(store, "_s3", None)
    T().store_retry.clear()
    seal.step()
    assert {p["path"] for p in rows()} == {"s3:" + HOUR}
    same(kept)


def test_metrics_write_does_not_inflate_head(s3):
    """OpenDALStore.write() retrieves ETag via stat() inside timed('write'), not head(), so lr_store_* counts match."""
    s = store.s3()
    T().store_calls.clear()
    s.write("s3:chunks/metrics/a.ogg", b"hello")
    assert T().store_calls["write"][0] == 1
    assert "head" not in T().store_calls
    s.head("s3:chunks/metrics/a.ogg")
    assert T().store_calls["head"][0] == 1
    s.read("s3:chunks/metrics/a.ogg", 0, 5)
    assert T().store_calls["read"][0] == 1
    s.delete("s3:chunks/metrics/a.ogg")
    assert T().store_calls["delete"][0] == 1


def test_interop_legacy_and_opendal_objects(s3_both, monkeypatch):
    """Objects written by legacy S3 and OpenDALStore are mutually readable, conditionally replaceable, and carry
    identical x-amz-meta-sha256 and ETag metadata (including unicode keys and streaming BinaryIO writes)."""
    from alldayrec.store_opendal import OpenDALStore

    legacy = store.S3(ENDPOINT, BUCKET, KEY, SECRET, "", s3_both)
    od = OpenDALStore(ENDPOINT, BUCKET, KEY, SECRET, "", s3_both)
    assert isinstance(legacy, store.S3) and isinstance(od, OpenDALStore)

    # 1. Legacy writes -> OpenDAL reads & conditionally overwrites
    p1 = "s3:chunks/互操作 1/from-legacy.ogg"
    b1 = b"legacy-payload-0123456789"
    sha1 = hashlib.sha256(b1).hexdigest()
    e1 = legacy.write(p1, b1)
    assert od.exists(p1)
    assert od.head(p1) == (len(b1), sha1, e1)
    assert od.read(p1, 0, len(b1)) == b1 and od.read(p1, 7, 7) == b"payload"
    out = io.BytesIO()
    od.download(p1, out)
    assert out.getvalue() == b1
    with pytest.raises(store.Conflict):
        od.write(p1, b"nope")
    with pytest.raises(store.Conflict):
        od.write(p1, b"nope", replaces='"' + "0" * 32 + '"')
    b1_new = b"overwritten-by-opendal"
    sha1_new = hashlib.sha256(b1_new).hexdigest()
    e1_new = od.write(p1, io.BytesIO(b1_new), replaces=e1)
    assert legacy.head(p1) == (len(b1_new), sha1_new, e1_new)
    assert legacy.read(p1, 0, len(b1_new)) == b1_new

    # 2. OpenDAL writes -> Legacy reads & conditionally overwrites
    p2 = "s3:chunks/互操作 2/from-opendal.ogg"
    b2 = b"opendal-payload-abcdefghij"
    sha2 = hashlib.sha256(b2).hexdigest()
    e2 = od.write(p2, io.BytesIO(b2))
    assert legacy.exists(p2)
    assert legacy.head(p2) == (len(b2), sha2, e2)
    assert legacy.read(p2, 0, len(b2)) == b2 and legacy.read(p2, 8, 7) == b"payload"
    out2 = io.BytesIO()
    legacy.download(p2, out2)
    assert out2.getvalue() == b2
    with pytest.raises(store.Conflict):
        legacy.write(p2, b"nope")
    with pytest.raises(store.Conflict):
        legacy.write(p2, b"nope", replaces='"' + "0" * 32 + '"')
    b2_new = b"overwritten-by-legacy"
    sha2_new = hashlib.sha256(b2_new).hexdigest()
    e2_new = legacy.write(p2, b2_new, replaces=e2)
    assert od.head(p2) == (len(b2_new), sha2_new, e2_new)
    assert od.read(p2, 0, len(b2_new)) == b2_new


def test_interop_seal_merge_switch_and_rollback(s3_both, monkeypatch):
    """Switching STORE_IMPL between legacy and opendal (and rolling back) preserves full seal/read/merge compatibility
    without data migration."""
    # Seal with legacy
    monkeypatch.setattr(store, "STORE_IMPL", "legacy")
    monkeypatch.setattr(store, "_s3", None)
    kept = sealed_hour()
    assert isinstance(store.s3(), store.S3)

    # Switch to opendal: read legacy-sealed hour, stage late piece, merge via opendal
    monkeypatch.setattr(store, "STORE_IMPL", "opendal")
    monkeypatch.setattr(store, "_s3", None)
    from alldayrec.store_opendal import OpenDALStore
    assert isinstance(store.s3(), OpenDALStore)
    same(kept)
    late1 = H10 + 60_000
    kept[late1] = tone(2, 650)
    audio.save("phone", late1, kept[late1], "audio/ogg")
    seal.step()
    assert {p["path"] for p in rows()} == {"s3:" + HOUR}
    same(kept)

    # Roll back to legacy: read opendal-merged hour, stage another late piece, merge via legacy
    monkeypatch.setattr(store, "STORE_IMPL", "legacy")
    monkeypatch.setattr(store, "_s3", None)
    assert isinstance(store.s3(), store.S3)
    same(kept)
    late2 = H10 + 120_000
    kept[late2] = tone(2, 850)
    audio.save("phone", late2, kept[late2], "audio/ogg")
    seal.step()
    assert {p["path"] for p in rows()} == {"s3:" + HOUR}
    same(kept)


def test_interop_large_multipart_and_conditional_writes(s3_both):
    """Streaming BinaryIO writes > 5 MiB use S3 Multipart Upload in OpenDALStore (ETag '*-N') and single PUT in
    legacy S3: verify mutual read/download/metadata and conditional If-None-Match / If-Match in both directions."""
    from alldayrec.store_opendal import OpenDALStore

    legacy = store.S3(ENDPOINT, BUCKET, KEY, SECRET, "", s3_both)
    od = OpenDALStore(ENDPOINT, BUCKET, KEY, SECRET, "", s3_both)
    five_mib = 5 * 1024 * 1024
    big1 = (b"A1B2C3D4" * (five_mib // 8)) + b"tail-one-1234567890" + b"Z" * (1024 * 1024)
    big2 = (b"W9X8Y7Z6" * (five_mib // 8)) + b"tail-two-0987654321" + b"Q" * (1024 * 1024)
    assert len(big1) > five_mib and len(big2) > five_mib
    sha1, sha2 = hashlib.sha256(big1).hexdigest(), hashlib.sha256(big2).hexdigest()

    # 1. OpenDAL streams > 5 MiB (multipart) -> Legacy reads & conditionally overwrites using multipart ETag
    p1 = "s3:chunks/large/opendal-first.ogg"
    e1 = od.write(p1, io.BytesIO(big1))
    assert e1 and "-" in e1, f"expected multipart ETag for >5 MiB OpenDAL stream write, got {e1!r}"
    assert legacy.head(p1) == (len(big1), sha1, e1)
    assert legacy.read(p1, five_mib - 16, 48) == big1[five_mib - 16:five_mib + 32]
    buf1 = io.BytesIO()
    legacy.download(p1, buf1)
    assert buf1.getvalue() == big1
    with pytest.raises(store.Conflict):
        od.write(p1, io.BytesIO(big2))  # If-None-Match: * on CompleteMultipartUpload
    with pytest.raises(store.Conflict):
        od.write(p1, io.BytesIO(big2), replaces='"' + "0" * 32 + '"')  # If-Match mismatch on CompleteMultipartUpload
    with pytest.raises(store.Conflict):
        legacy.write(p1, io.BytesIO(big2))
    e1_new = legacy.write(p1, io.BytesIO(big2), replaces=e1)
    assert od.head(p1) == (len(big2), sha2, e1_new)
    buf1_new = io.BytesIO()
    od.download(p1, buf1_new)
    assert buf1_new.getvalue() == big2

    # 2. Legacy writes > 5 MiB (single PUT) -> OpenDAL reads & conditionally overwrites with > 5 MiB multipart
    p2 = "s3:chunks/large/legacy-first.ogg"
    e2 = legacy.write(p2, io.BytesIO(big1))
    assert e2 and "-" not in e2, f"expected single-PUT ETag for legacy write, got {e2!r}"
    assert od.head(p2) == (len(big1), sha1, e2)
    assert od.read(p2, five_mib - 16, 48) == big1[five_mib - 16:five_mib + 32]
    buf2 = io.BytesIO()
    od.download(p2, buf2)
    assert buf2.getvalue() == big1
    with pytest.raises(store.Conflict):
        od.write(p2, io.BytesIO(big2))
    with pytest.raises(store.Conflict):
        od.write(p2, io.BytesIO(big2), replaces='"' + "0" * 32 + '"')
    e2_new = od.write(p2, io.BytesIO(big2), replaces=e2)
    assert e2_new and "-" in e2_new
    assert legacy.head(p2) == (len(big2), sha2, e2_new)
    buf2_new = io.BytesIO()
    legacy.download(p2, buf2_new)
    assert buf2_new.getvalue() == big2


def test_opendal_lost_response_conditional_write_recovery(s3_both, monkeypatch):
    """If attempt 1 of a conditional PUT actually lands on S3 but its HTTP response is lost (ECONNRESET),
    OpenDALStore's retry sees 412 and raises store.Unreachable (not a false store.Conflict). On the next step,
    seal.landed() -> seal.matches() commits without re-uploading — for both seal (If-None-Match) and merge
    (If-Match). A genuine first-attempt conflict still raises store.Conflict immediately."""
    from opendal import exceptions as oex
    from alldayrec import store_opendal

    monkeypatch.setattr(store, "STORE_IMPL", "opendal")
    monkeypatch.setattr(store, "_s3", None)
    monkeypatch.setattr(store_opendal, "_WRITE_RETRY_DELAY_S", 0.0)
    real_put_once = store_opendal.OpenDALStore._put_once

    # 1. Seal (If-None-Match: *): attempt 1 lands, then simulates ECONNRESET -> retry gets real 412 from MinIO
    kept = {H10: tone(2, 300)}
    audio.save("phone", H10, kept[H10], "audio/ogg")
    calls = []

    def lost_once(self, k, data, size, meta, cond):
        calls.append(1)
        real_put_once(self, k, data, size, meta, cond)
        if len(calls) == 1:
            raise oex.Unexpected("Unexpected (temporary) at write => connection error: Connection reset by peer (os error 104)")

    monkeypatch.setattr(store_opendal.OpenDALStore, "_put_once", lost_once)
    seal.step()
    assert len(calls) == 2, "attempt 1 landed + dropped response; attempt 2 retried and saw 412"
    assert T().store_calls["seal"][1] == {"unreachable": 1}, "must report unreachable, not false conflict"
    assert rows()[0]["path"] == HOUR, "not committed yet; waiting for next step's landed() check"

    # Next step commits via landed() -> seal.matches() without a 3rd PUT
    T().store_retry.clear()
    seal.step()
    assert len(calls) == 2, "committed via seal.matches() without re-uploading"
    assert rows()[0]["path"] == "s3:" + HOUR and obj(HOUR)["state"] == "sealed"
    same(kept)

    # 2. Merge (If-Match: <etag>): attempt 1 lands (ETag changes), drops response -> retry gets real 412 from MinIO
    late = H10 + 60_000
    kept[late] = tone(2, 650)
    audio.save("phone", late, kept[late], "audio/ogg")
    calls.clear()
    seal.step()
    assert len(calls) == 2
    assert T().store_calls["merge"][1] == {"unreachable": 1}, "merge lost-response must report unreachable, not conflict"
    T().store_retry.clear()
    seal.step()
    assert len(calls) == 2, "merge committed via seal.matches() without re-uploading"
    assert {p["path"] for p in rows()} == {"s3:" + HOUR} and obj(HOUR)["late_bytes"] == 0
    same(kept)

    # 3. Genuine conflict (another writer owns the key, no transport error): direct 412 -> store.Conflict
    monkeypatch.setattr(store_opendal.OpenDALStore, "_put_once", real_put_once)
    h11 = "chunks/phone/2026-10-02/11.ogg"
    store.s3().write(h11, b"other-instance-bytes")
    audio.save("phone", H10 + 3600_000, tone(1, 500), "audio/ogg")
    seal.step()
    assert T().store_calls["seal"][1].get("conflict") == 1, "genuine 412 still raises store.Conflict"


def test_hourly_retention_shared_object_on_minio(s3):
    """Read a surviving piece with both object stores, then expire the final physical reference."""
    from alldayrec import retention

    kept = sealed_hour()
    db.put_kv("finalized_to:phone", dt.datetime.fromtimestamp(H10 / 1000 + 4).isoformat())
    db.set_audio_retention_days(30)
    at = H10 + 30 * 86400_000
    first = retention.enforce_audio_retention(at + 2000)
    assert first["deleted_pieces"] == 1 and first["deleted_objects"] == 0
    same({H10 + 2000: kept[H10 + 2000]})
    assert store.s3().exists(HOUR)
    second = retention.enforce_audio_retention(at + 4000)
    assert second["paths"] == ["s3:" + HOUR] and second["failed_paths"] == []
    assert not rows() and not store.s3().exists(HOUR)
    assert keys(s3) == [] and seal.row(HOUR) is None
    assert retention.enforce_audio_retention(at + 4000)["deleted_objects"] == 0
