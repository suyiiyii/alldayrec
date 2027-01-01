"""Cold directory hybrid storage (STORAGE=dir + COLD_DIR via OpenDAL fs): mount marker protection, no-xattr
SHA-256 verification, generation-based late merges, crash recovery at every step, fsync ordering, trim, retention,
adopt, and final_parity snapshot."""
import contextlib
import datetime as dt
import errno
import hashlib
import io
import json
import subprocess
import sys
import tarfile
import time
from pathlib import Path

import anyio
import pytest

from alldayrec import audio, db, infer, monitor, retention, routes_audio, seal, store, store_opendal, tenant, trim
from alldayrec.tenant import T
from test_backlog import EnergyVad
from test_trim import purge

H10 = int(dt.datetime(2026, 10, 2, 10, 0).timestamp() * 1000)
HOUR = "chunks/phone/2026-10-02/10.ogg"
HOUR_G1 = "chunks/phone/2026-10-02/10.g1.ogg"
HOUR_G2 = "chunks/phone/2026-10-02/10.g2.ogg"
STAGED0 = "staging/chunks/phone/2026-10-02/10.0.ogg"
STAGED1 = "staging/chunks/phone/2026-10-02/10.1.ogg"


def tone(s: float, f: int = 440) -> bytes:
    return subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"sine=f={f}:d={s}", "-c:a", "libopus", "-f", "ogg", "pipe:1"],
        capture_output=True, check=True,
    ).stdout


def silence(s: float) -> bytes:
    return subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"anullsrc=r=48000:cl=mono:d={s}", "-c:a", "libopus", "-f", "ogg", "pipe:1"],
        capture_output=True, check=True,
    ).stdout


def rows(device="phone"):
    return db.conn().execute("SELECT * FROM pieces WHERE device = ? ORDER BY start_ms", (device,)).fetchall()


def same(kept: dict):
    got = {p["start_ms"]: audio.read(p) for p in rows()}
    assert got == kept, {k: (len(got.get(k, b"")), len(v)) for k, v in kept.items()}


def obj(path: str) -> dict:
    return dict(seal.row(path))


@pytest.fixture
def cold(tmp_path, monkeypatch) -> Path:
    if not store.supports_cold_dir():
        pytest.skip("STORAGE=dir requires POSIX dir_fd support (Linux/macOS)")
    cold_dir = tmp_path / "cold-hdd"
    cold_dir.mkdir()
    (cold_dir / store.COLD_MARKER).write_text("mounted\n")
    monkeypatch.setenv("COLD_DIR", str(cold_dir))
    monkeypatch.setattr(store, "STORAGE", "dir")
    monkeypatch.setattr(store, "STORE_IMPL", "opendal")
    monkeypatch.setattr(store, "_cold", None)
    monkeypatch.setattr(seal, "SEAL_IDLE_S", 0)
    monkeypatch.setattr(seal, "MERGE_IDLE_S", 0)
    db.open_db(tmp_path / "t.db", tmp_path / "rec")
    return cold_dir


def sealed_hour() -> dict:
    kept = {H10 + i * 2000: tone(2, 300 + 100 * i) for i in range(2)}
    for ms, body in kept.items():
        assert audio.save("phone", ms, body, "audio/ogg") > 1.9
    assert {p["path"] for p in rows()} == {HOUR}
    seal.step()
    return kept


class Crash(Exception):
    pass


def crash_once(monkeypatch, target, name):
    real = getattr(target, name)
    calls = []

    def f(*a, **k):
        if not calls:
            calls.append(1)
            raise Crash(name)
        return real(*a, **k)

    monkeypatch.setattr(target, name, f)
    return calls


def test_dir_interface_no_xattr_and_no_overwrite(cold):
    """OpenDALDirStore enforces if_not_exists, rejects if_match/replaces, uses no xattrs (head returns None sha/etag),
    and verifies actual file bytes against SHA-256."""
    s = store.cold()
    assert isinstance(s, store_opendal.OpenDALDirStore) and not s.supports_etag
    p = "cold:chunks/电话 1/x.ogg"
    payload = b"0123456789abcdef"
    sha = hashlib.sha256(payload).hexdigest()
    assert s.write(p, payload, sha) is None
    assert s.head(p) == (len(payload), None, None) and s.exists(p)
    assert s.verify(p, len(payload), sha)
    assert not s.verify(p, len(payload) + 1, sha)
    assert not s.verify(p, len(payload), "0" * 64)
    assert s.read(p, 2, 4) == b"2345" and s.read(p, 12, 10) == b"cdef"
    assert s.read(p, 16, 5) == b"" and s.read(p, 100, 5) == b"" and s.read(p, 0, 0) == b""
    buf = io.BytesIO()
    s.download(p, buf)
    assert buf.getvalue() == payload

    # if_not_exists refusal and replaces rejection
    with pytest.raises(store.Conflict):
        s.write(p, b"overwrite")
    with pytest.raises(store.Conflict):
        s.write(p, io.BytesIO(b"overwrite"))
    with pytest.raises(store.Unreachable, match="if_match"):
        s.write(p, b"overwrite", replaces='"etag"')
    with pytest.raises(NotImplementedError):
        s.append(p, b"more")

    # Tampering a byte on disk fails verify()
    disk_file = cold / "local" / "chunks/电话 1/x.ogg"
    assert disk_file.read_bytes() == payload
    disk_file.write_bytes(b"X" + payload[1:])
    assert not s.verify(p, len(payload), sha)

    s.delete(p)
    s.delete(p)
    assert not s.exists(p) and s.head(p) is None and not s.verify(p, len(payload), sha)
    with pytest.raises(store.MissingObject):
        s.read(p, 0, 1)


def test_mount_marker_blocks_unmounted_writes_and_recovers(cold):
    """Removing .alldayrec-cold simulates an unmounted HDD/NAS: uploads stay local, seal refuses to write into the
    unmounted directory, playback returns 503 without leaking paths, and remounting recovers automatically."""
    kept = sealed_hour()
    assert {p["path"] for p in rows()} == {"cold:" + HOUR}
    assert (cold / "local" / HOUR).is_file() and not (T().recordings / HOUR).exists()

    # Simulate drive unmount: remove marker and cold files (empty mountpoint directory on root SSD)
    (cold / store.COLD_MARKER).unlink()
    unmounted_snapshot = sorted(p.relative_to(cold).as_posix() for p in cold.rglob("*") if p.is_file())

    # New uploads succeed locally without needing the cold drive
    h11_ms = H10 + 3600_000
    h11 = "chunks/phone/2026-10-02/11.ogg"
    h11_body = tone(1, 550)
    assert audio.save("phone", h11_ms, h11_body, "audio/ogg") > 0.9

    # Sealing refuses to write while marker is missing
    seal.step()
    assert (T().recordings / h11).is_file(), "hot file must stay on SSD when cold drive is unmounted"
    assert not (cold / "local" / h11).exists(), "must never write through to unmounted mountpoint"
    assert sorted(p.relative_to(cold).as_posix() for p in cold.rglob("*") if p.is_file()) == unmounted_snapshot
    assert T().store_retry[h11][0] == 1
    m = monitor.metrics()
    assert 'lr_store_errors_total{instance="local",op="seal",kind="unreachable"} 1.0' in m

    # Reading sealed cold audio raises Unreachable -> 503 on playback
    with pytest.raises(store.Unreachable, match="marker missing"):
        audio.read(rows()[0])
    with pytest.raises(Exception) as e:
        anyio.run(routes_audio.cut, dt.datetime.fromtimestamp(H10 / 1000).isoformat(),
                  dt.datetime.fromtimestamp(H10 / 1000 + 2).isoformat(), "wav", "phone")
    assert getattr(e.value, "status_code", None) == 503 and str(cold) not in e.value.detail

    # Remount drive (restore marker): sealing and playback recover cleanly
    (cold / store.COLD_MARKER).write_text("mounted\n")
    T().store_retry.clear()
    seal.step()
    assert {p["path"] for p in rows()} == {"cold:" + HOUR, "cold:" + h11}
    assert not (T().recordings / h11).exists() and (cold / "local" / h11).is_file()
    same(kept | {h11_ms: h11_body})


def test_fsync_before_local_delete_and_nas_dir_fsync_tolerance(cold, monkeypatch):
    """P0: Cold directory writes fsync the full parent directory chain strictly before deleting the hot local file;
    EINVAL/EOPNOTSUPP on dir fsync (e.g. SMB/CIFS NAS) is tolerated, while persistent EIO/EROFS across multiple
    retries NEVER commits or deletes local copies (neither on seal nor on merge), and recovers once EIO clears."""
    import os

    events = []
    real_sync = store_opendal._sync_dir_fds
    real_delete = store.Local.delete

    def spy_sync(dir_fds):
        events.append(("dir_fsync", [str(p) for p, _ in dir_fds]))
        return real_sync(dir_fds)

    def spy_delete(self, path):
        events.append(("local_delete", path))
        return real_delete(self, path)

    monkeypatch.setattr(store_opendal, "_sync_dir_fds", spy_sync)
    monkeypatch.setattr(store.Local, "delete", spy_delete)
    kept = sealed_hour()
    same(kept)
    kinds = [e[0] for e in events]
    assert "dir_fsync" in kinds and "local_delete" in kinds
    assert kinds.index("dir_fsync") < kinds.index("local_delete"), "directory fsync must precede hot file deletion"
    # Verify full parent chain up to cold root was synced
    assert str(cold) in events[kinds.index("dir_fsync")][1]

    # Simulate NAS mount returning EOPNOTSUPP on directory fsync: write still succeeds
    monkeypatch.setattr(store_opendal, "_sync_dir_fds", real_sync)
    monkeypatch.setattr(store_opendal, "_dir_sync_warned", False)
    h11_ms = H10 + 3600_000
    body11 = tone(1, 600)
    audio.save("phone", h11_ms, body11, "audio/ogg")

    real_fsync = os.fsync

    def eopnotsupp(fd):
        if os.fstat(fd).st_mode & 0o040000:  # directory fd
            raise OSError(errno.EOPNOTSUPP, "Operation not supported")
        return real_fsync(fd)

    monkeypatch.setattr(os, "fsync", eopnotsupp)
    seal.step()
    assert rows()[-1]["path"] == "cold:chunks/phone/2026-10-02/11.ogg"
    assert store_opendal._dir_sync_warned

    # P0 regression: persistent EIO/EROFS on dir fsync across multiple retries must NEVER commit or delete hot file,
    # even though the target file already landed on disk with matching size and SHA-256!
    monkeypatch.setattr(os, "fsync", real_fsync)
    h12_ms = H10 + 7200_000
    h12 = "chunks/phone/2026-10-02/12.ogg"
    body12 = tone(1, 700)
    audio.save("phone", h12_ms, body12, "audio/ogg")

    def dir_eio(fd):
        if os.fstat(fd).st_mode & 0o040000:
            raise OSError(errno.EIO, "Input/output error")
        return real_fsync(fd)

    monkeypatch.setattr(os, "fsync", dir_eio)
    for _ in range(3):
        T().store_retry.clear()
        seal.step()
        assert (cold / "local" / h12).is_file(), "file landed before dir fsync failed"
        assert rows()[-1]["path"] == h12 and (T().recordings / h12).is_file(), \
            "must NEVER switch DB or delete hot file while parent dir fsync fails"
        assert obj(h12)["state"] == "sealing" and obj(h12)["intent"] is not None

    # Once EIO clears, retry re-syncs parent chain, commits via landed(), and deletes hot file
    monkeypatch.setattr(os, "fsync", real_fsync)
    T().store_retry.clear()
    seal.step()
    assert rows()[-1]["path"] == "cold:" + h12 and not (T().recordings / h12).exists()
    assert obj(h12)["state"] == "sealed" and audio.read(rows()[-1]) == body12

    # Same P0 protection on late-piece merge: persistent EROFS keeps staging and old generation intact until recovered
    late12 = h12_ms + 60_000
    body_late = tone(1, 750)
    audio.save("phone", late12, body_late, "audio/ogg")
    staged12 = "staging/chunks/phone/2026-10-02/12.0.ogg"
    h12_g1 = "chunks/phone/2026-10-02/12.g1.ogg"

    def dir_erofs(fd):
        if os.fstat(fd).st_mode & 0o040000:
            raise OSError(errno.EROFS, "Read-only file system")
        return real_fsync(fd)

    monkeypatch.setattr(os, "fsync", dir_erofs)
    for _ in range(3):
        T().store_retry.clear()
        seal.step()
        assert (cold / "local" / h12_g1).is_file()
        assert (T().recordings / staged12).is_file(), "staging must NOT be deleted while dir fsync fails"
        assert (cold / "local" / h12).is_file(), "old generation must NOT be deleted while dir fsync fails"
        assert rows()[-1]["path"] == staged12

    monkeypatch.setattr(os, "fsync", real_fsync)
    T().store_retry.clear()
    seal.step()
    assert {p["path"] for p in rows() if p["start_ms"] >= h12_ms} == {"cold:" + h12_g1}
    assert not (T().recordings / staged12).exists() and not (cold / "local" / h12).exists()

    # _sync_cold_dirs must never silently skip a missing required directory
    with pytest.raises(store.Unreachable):
        store_opendal._sync_cold_dirs([cold / "nonexistent-required-dir"])


def test_generation_merge_multiple_rounds_and_concurrent_reader(cold):
    """Late merges on cold dir write generation-tagged files (10.ogg -> 10.g1.ogg -> 10.g2.ogg), verify size + SHA-256,
    switch SQLite atomically, delete old generation files, and stale piece rows transparently follow audio.moved()."""
    kept = sealed_hour()
    assert (cold / "local" / HOUR).is_file()
    stale_before_merge = {p["start_ms"]: p for p in rows()}

    # First late piece -> merges into 10.g1.ogg, deletes 10.ogg
    late1 = H10 + 60_000
    kept[late1] = tone(2, 700)
    audio.save("phone", late1, kept[late1], "audio/ogg")
    assert rows()[-1]["path"] == STAGED0
    seal.step()

    assert [p["path"] for p in rows()] == ["cold:" + HOUR_G1] * 3
    o = obj(HOUR)
    assert o["obj_path"] == HOUR_G1 and o["gen"] == 1 and o["etag"] is None and o["stale_objs"] is None
    assert (cold / "local" / HOUR_G1).is_file()
    assert not (cold / "local" / HOUR).exists(), "old generation file must be deleted after DB switch"
    assert not (T().recordings / STAGED0).exists()
    same(kept)

    # Concurrent reader holding pre-merge row pointing to deleted 10.ogg transparently follows moved(p) to 10.g1.ogg
    assert {ms: audio.read(p) for ms, p in stale_before_merge.items()} == {ms: kept[ms] for ms in stale_before_merge}
    with audio.piece_file(stale_before_merge[H10]) as f:
        f.seek(0)
        assert f.read() == kept[H10]

    # Second late piece -> merges into 10.g2.ogg, deletes 10.g1.ogg
    late2 = H10 + 120_000
    kept[late2] = tone(2, 850)
    audio.save("phone", late2, kept[late2], "audio/ogg")
    assert rows()[-1]["path"] == STAGED1
    seal.step()

    assert [p["path"] for p in rows()] == ["cold:" + HOUR_G2] * 4
    o = obj(HOUR)
    assert o["obj_path"] == HOUR_G2 and o["gen"] == 2 and o["stale_objs"] is None
    assert (cold / "local" / HOUR_G2).is_file()
    assert not (cold / "local" / HOUR_G1).exists()
    assert not (T().recordings / STAGED1).exists()
    same(kept)


def test_merge_refuses_tampered_cold_file(cold):
    """If the sealed cold file was altered on disk (SHA-256 mismatch), merge refuses and preserves staged audio."""
    kept = sealed_hour()
    late = H10 + 60_000
    kept[late] = tone(2, 700)
    audio.save("phone", late, kept[late], "audio/ogg")
    cold_file = cold / "local" / HOUR
    orig = cold_file.read_bytes()
    cold_file.write_bytes(b"\x00" + orig[1:])
    seal.step()
    assert rows()[-1]["path"] == STAGED0 and audio.read(rows()[-1]) == kept[late]
    assert not (cold / "local" / HOUR_G1).exists()


@pytest.mark.parametrize("where", ["file_sha", "write", "matches", "commit", "release"])
def test_cold_dir_seal_crash(cold, monkeypatch, where):
    kept = {H10: tone(2, 300)}
    audio.save("phone", H10, kept[H10], "audio/ogg")
    writes = []
    real_write = store_opendal.OpenDALDirStore.write
    monkeypatch.setattr(store_opendal.OpenDALDirStore, "write", lambda self, *a, **k: writes.append(1) or real_write(self, *a, **k))

    if where == "file_sha":
        crash_once(monkeypatch, store, "file_sha")
    elif where == "write":
        crash_once(monkeypatch, store_opendal.OpenDALDirStore, "write")
    elif where == "matches":
        crash_once(monkeypatch, seal, "matches")
    elif where == "commit":
        tx = db.tx

        def failing(durable=False):
            @contextlib.contextmanager
            def cm():
                with tx(durable) as t:
                    yield t
                    if t.execute("SELECT 1 FROM pieces WHERE path LIKE 'cold:%'").fetchone():
                        raise Crash()
            return cm()

        monkeypatch.setattr(db, "tx", failing)
    elif where == "release":
        crash_once(monkeypatch, seal, "release")

    seal.step()
    assert (T().recordings / HOUR).exists()
    same(kept)
    if where == "commit":
        monkeypatch.setattr(db, "tx", tx)
    n = len(writes)
    T().store_retry.clear()
    seal.sweep()
    seal.step()
    assert rows()[0]["path"] == "cold:" + HOUR and obj(HOUR)["state"] == "sealed"
    assert not (T().recordings / HOUR).exists() and (cold / "local" / HOUR).is_file()
    same(kept)
    if where in ("matches", "commit"):
        assert len(writes) == n, "landed cold file must commit via SHA-256 verification without rewriting"


@pytest.mark.parametrize("where", ["download", "write", "matches", "commit", "release", "stale_delete"])
def test_cold_dir_merge_crash(cold, monkeypatch, where):
    kept = sealed_hour()
    late = H10 + 60_000
    kept[late] = tone(2, 700)
    audio.save("phone", late, kept[late], "audio/ogg")
    writes = []
    real_write = store_opendal.OpenDALDirStore.write
    monkeypatch.setattr(store_opendal.OpenDALDirStore, "write", lambda self, *a, **k: writes.append(1) or real_write(self, *a, **k))

    if where in ("download", "write"):
        crash_once(monkeypatch, store_opendal.OpenDALDirStore, where)
    elif where == "matches":
        crash_once(monkeypatch, seal, "matches")
    elif where == "commit":
        crash_once(monkeypatch, seal, "finish")
    elif where == "release":
        crash_once(monkeypatch, seal, "release")
    elif where == "stale_delete":
        crash_once(monkeypatch, store_opendal.OpenDALDirStore, "delete")

    seal.step()
    same(kept)
    if where == "stale_delete":
        assert obj(HOUR)["stale_objs"] is not None and (cold / "local" / HOUR).is_file()
        assert (cold / "local" / HOUR_G1).is_file()
    n = len(writes)

    later = H10 + 120_000
    kept[later] = tone(1, 800)
    audio.save("phone", later, kept[later], "audio/ogg")
    same(kept)
    T().store_retry.clear()
    seal.sweep()
    seal.step()
    T().store_retry.clear()
    seal.step()

    o = obj(HOUR)
    final_obj = o["obj_path"]
    assert {p["path"] for p in rows()} == {"cold:" + final_obj}
    assert o["late_bytes"] == 0 and o["intent"] is None and o["stale_objs"] is None
    assert not list((T().recordings / "staging").rglob("*.ogg*"))
    assert [p.name for p in (cold / "local" / "chunks/phone/2026-10-02").glob("*.ogg")] == [Path(final_obj).name]
    same(kept)
    if where in ("matches", "commit"):
        assert len(writes) == n + 1, "crashed merge commits landed file; only the subsequent late piece writes once more"


def test_local_keep_min_timing_behavior(cold, monkeypatch):
    """Default LOCAL_KEEP_MIN=10 (600 s) holds finished past hours for 10 min after last piece; custom value applies."""
    monkeypatch.setattr(seal, "SEAL_IDLE_S", seal._resolve_seal_idle_s({}))
    assert seal.SEAL_IDLE_S == 600
    now = int(time.time() * 1000)
    audio.save("phone", H10, tone(1), "audio/ogg")
    seal.step()
    assert rows()[0]["path"] == HOUR
    assert obj(HOUR)["seal_at"] >= now + 599_000

    # Custom LOCAL_KEEP_MIN=30 (1800 s)
    monkeypatch.setattr(seal, "SEAL_IDLE_S", seal._resolve_seal_idle_s({"LOCAL_KEEP_MIN": "30"}))
    h11_ms = H10 + 3600_000
    audio.save("phone", h11_ms, tone(1, 500), "audio/ogg")
    seal.step()
    assert obj("chunks/phone/2026-10-02/11.ogg")["seal_at"] >= now + 1799_000


def test_cold_dir_trim_after_generation_merge(cold, monkeypatch):
    """trim.py works end-to-end on a generation-merged cold-dir file (10.g1.ogg -> 10.g1.trim.ogg -> purge)."""
    monkeypatch.setattr(infer, "StreamVad", EnergyVad)
    for i in range(5):
        assert audio.save("phone", H10 + i * 10_000, tone(10) if i == 0 else silence(10), "audio/ogg") > 9.9
    db.conn().execute("UPDATE pieces SET received_ms = start_ms")
    seal.step()
    assert {p["path"] for p in rows()} == {"cold:" + HOUR}

    # Add a late silence piece and merge -> 10.g1.ogg
    assert audio.save("phone", H10 + 50_000, silence(10), "audio/ogg") > 9.9
    db.conn().execute("UPDATE pieces SET received_ms = start_ms")
    seal.step()
    assert {p["path"] for p in rows()} == {"cold:" + HOUR_G1}
    assert not (cold / "local" / HOUR).exists()

    db.put_kv("finalized_to:phone", dt.datetime.fromtimestamp(H10 / 1000 + 3600).isoformat())
    out = io.StringIO()
    trim.vad((0, 1), int(time.time() * 1000), out)
    vads = {v["path"]: v for v in map(json.loads, out.getvalue().splitlines())}
    (h,) = [x for x in trim.plan(vads, int(time.time() * 1000)) if x["path"] == "cold:" + HOUR_G1]
    assert h["reason"] is None

    before = audio.cut(dt.datetime.fromtimestamp(H10 / 1000), dt.datetime.fromtimestamp(H10 / 1000 + 15), "s16le", "phone")
    assert trim.apply_one(h)
    copy_path = trim.copy_of("cold:" + HOUR_G1)
    assert {p["path"] for p in rows()} == {copy_path}
    assert audio.cut(dt.datetime.fromtimestamp(H10 / 1000), dt.datetime.fromtimestamp(H10 / 1000 + 15), "s16le", "phone") == before
    assert (cold / "local" / HOUR_G1).is_file(), "original stays until purge"
    assert purge() == {"purged": 1, "kept": 0, "waiting": 0}
    assert not (cold / "local" / HOUR_G1).exists() and seal.row(HOUR) is None

    # A late piece after purge starts a new hour file and seals cleanly
    assert audio.save("phone", H10 + 70_000, tone(2), "audio/ogg") > 1.9
    seal.step()
    assert {p["path"] for p in rows()} == {copy_path, "cold:" + HOUR}


def test_cold_dir_retention_and_adopt_and_snapshot(cold, monkeypatch):
    """Historical local files are not moved until seal.adopt(); retention expires generation-merged cold files;
    final_parity.snapshot reads cold: files."""
    import final_parity

    # 1. Historical local file before STORAGE=dir stays local until adopted
    monkeypatch.setattr(store, "STORAGE", "local")
    old_body = tone(2, 350)
    audio.save("phone", H10, old_body, "audio/ogg")
    db.conn().execute("UPDATE pieces SET received_ms = start_ms")
    monkeypatch.setattr(store, "STORAGE", "dir")
    seal.step()
    assert rows()[0]["path"] == HOUR and seal.row(HOUR) is None
    assert seal.adopt()["adopted"] == 1
    seal.step()
    assert rows()[0]["path"] == "cold:" + HOUR and not (T().recordings / HOUR).exists()

    # 2. Merge a late piece -> 10.g1.ogg, then verify final_parity.snapshot reads cold:
    late = H10 + 4000
    late_body = tone(2, 650)
    audio.save("phone", late, late_body, "audio/ogg")
    seal.step()
    assert {p["path"] for p in rows()} == {"cold:" + HOUR_G1}
    buf = io.BytesIO()
    monkeypatch.setattr(sys, "stdout", io.TextIOWrapper(buf))
    final_parity.snapshot(str(T().db), str(T().recordings), "phone", "2026-10-02T09:00", "2026-10-02T11:00")
    sys.stdout.flush()
    with tarfile.open(fileobj=io.BytesIO(buf.getvalue())) as tf:
        raw = tf.extractfile(f"recordings/{HOUR_G1}").read()
        pcs = json.loads(tf.extractfile("pieces.json").read())["pieces"]
    assert {p["start_ms"]: raw[p["pos"]:p["pos"] + p["size"]] for p in pcs} == {H10: old_body, late: late_body}

    # 3. Retention expires cold:10.g1.ogg and cleans up store_objects
    db.put_kv("finalized_to:phone", dt.datetime.fromtimestamp(H10 / 1000 + 10).isoformat())
    db.set_audio_retention_days(30)
    res = retention.enforce_audio_retention(H10 + 30 * 86400_000 + 10_000)
    assert res["paths"] == ["cold:" + HOUR_G1] and res["failed_paths"] == []
    assert not rows() and not (cold / "local" / HOUR_G1).exists() and seal.row(HOUR) is None


def test_cold_dir_tenants_apart(cold, tmp_path):
    """Two tenants sharing COLD_DIR stay isolated under <COLD_DIR>/<tenant_id>/."""
    a = T()
    kept = sealed_hour()
    tenant.enter(tenant.Tenant("other", "", tmp_path / "b", tmp_path / "b/rec"))
    (tmp_path / "b").mkdir()
    db.init()
    other = {H10: tone(2, 900)}
    audio.save("phone", H10, other[H10], "audio/ogg")
    seal.step()
    same(other)
    assert (cold / "local" / HOUR).is_file() and (cold / "other" / HOUR).is_file()
    p = rows()[0]
    tenant.enter(a)
    same(kept)
    assert audio.read(p) != other[H10]


def test_mid_operation_unmount_no_write_through_and_early_return_checks(cold, tmp_path, monkeypatch):
    """P1-1: Construction validates marker; read ops never create .alldayrec-tmp; mid-operation unmount / directory
    swap during write never writes through to empty SSD mountpoint; mid-op unmount on read/head/verify/delete
    (including missing-key early returns) raises store.Unreachable; remounting rebuilds handle cleanly."""
    # 1. Construction rejects missing marker immediately
    unmounted = tmp_path / "unmounted-dir"
    unmounted.mkdir()
    with pytest.raises(store.Unreachable, match="marker missing"):
        store_opendal.OpenDALDirStore(unmounted)
    assert not (unmounted / ".alldayrec-tmp").exists()

    # 2. Read / head / verify / delete on a clean cold dir NEVER create .alldayrec-tmp
    s = store.cold()
    assert not (cold / ".alldayrec-tmp").exists()
    assert s.head("cold:chunks/none.ogg") is None
    assert not s.verify("cold:chunks/none.ogg", 1, "0" * 64)
    assert s.read("cold:chunks/none.ogg", 0, 0) == b""
    s.delete("cold:chunks/none.ogg")
    assert not (cold / ".alldayrec-tmp").exists(), "read/head/verify/delete must never create .alldayrec-tmp"

    # 3. Write succeeds, then simulate mid-write mountpoint swap (drive unmounted -> empty SSD dir at same path)
    s.write("cold:chunks/a.ogg", b"alpha")
    assert (cold / "local/chunks/a.ogg").is_file()

    moved_hdd = tmp_path / "detached-hdd"
    real_open_chain = s._open_dir_chain
    swapped = []

    def swap_mid_write(op_fd, dir_parts, *, create):
        if create and not swapped:
            swapped.append(True)
            cold.rename(moved_hdd)
            cold.mkdir()  # empty SSD mountpoint at original path!
        return real_open_chain(op_fd, dir_parts, create=create)

    monkeypatch.setattr(s, "_open_dir_chain", swap_mid_write)
    with pytest.raises(store.Unreachable):
        s.write("cold:chunks/b.ogg", b"beta-never-on-ssd")
    assert list(cold.rglob("*")) == [], "ZERO files or dirs may ever be written into the empty SSD mountpoint!"

    # Restore HDD mount: handle rebuilds automatically on remount
    cold.rmdir()
    moved_hdd.rename(cold)
    monkeypatch.setattr(s, "_open_dir_chain", real_open_chain)
    s.write("cold:chunks/c.ogg", b"gamma-after-remount")
    assert s.read("cold:chunks/c.ogg", 0, 19) == b"gamma-after-remount"

    # 4. Mid-operation unmount during read / head / verify / delete (including missing-key early returns!)
    for op_name, fn in (
        ("read-zero", lambda: s.read("cold:chunks/c.ogg", 0, 0)),
        ("read-missing", lambda: s.read("cold:chunks/missing.ogg", 0, 5)),
        ("head-missing", lambda: s.head("cold:chunks/missing.ogg")),
        ("verify-missing", lambda: s.verify("cold:chunks/missing.ogg", 5, "0" * 64)),
        ("delete-missing", lambda: s.delete("cold:chunks/missing.ogg")),
        ("read-hit", lambda: s.read("cold:chunks/c.ogg", 0, 5)),
        ("head-hit", lambda: s.head("cold:chunks/c.ogg")),
        ("delete-hit", lambda: s.delete("cold:chunks/c.ogg")),
    ):
        if not (cold / store.COLD_MARKER).exists():
            (cold / store.COLD_MARKER).write_text("mounted\n")
        if op_name == "delete-hit" and not (cold / "local/chunks/c.ogg").exists():
            s.write("cold:chunks/c.ogg", b"gamma-after-remount")
        real_acq = s._acquire_mount

        def drop_marker_after_acquire():
            op_fd, mid = real_acq()
            (cold / store.COLD_MARKER).unlink()
            return op_fd, mid

        monkeypatch.setattr(s, "_acquire_mount", drop_marker_after_acquire)
        with pytest.raises(store.Unreachable, match="unmounted|marker|mount"):
            fn()
        monkeypatch.setattr(s, "_acquire_mount", real_acq)
        (cold / store.COLD_MARKER).write_text("mounted\n")


def test_trim_pending_purge_protected_across_late_merge(cold, monkeypatch):
    """P1-2: After trim.apply_one marks 10.ogg as 'trimmed' (pending 24h / backup purge), a late piece merging
    into 10.g1.ogg must NOT delete 10.ogg prematurely; later trim.purge() retires only 10.ogg while keeping
    10.g1.ogg and its store_objects metadata intact."""
    monkeypatch.setattr(infer, "StreamVad", EnergyVad)
    for i in range(6):
        assert audio.save("phone", H10 + i * 10_000, tone(10) if i == 0 else silence(10), "audio/ogg") > 9.9
    db.conn().execute("UPDATE pieces SET received_ms = start_ms")
    seal.step()
    assert {p["path"] for p in rows()} == {"cold:" + HOUR}

    db.put_kv("finalized_to:phone", dt.datetime.fromtimestamp(H10 / 1000 + 3600).isoformat())
    out = io.StringIO()
    trim.vad((0, 1), int(time.time() * 1000), out)
    vads = {v["path"]: v for v in map(json.loads, out.getvalue().splitlines())}
    (h,) = [x for x in trim.plan(vads, int(time.time() * 1000)) if x["path"] == "cold:" + HOUR]
    assert trim.apply_one(h)
    copy_path = trim.copy_of("cold:" + HOUR)
    assert (cold / "local" / HOUR).is_file(), "original must remain until backup-gated purge"

    # Before 24h/backup purge, a late piece arrives and merges into 10.g1.ogg
    late_ms = H10 + 90_000
    late_body = tone(2, 820)
    audio.save("phone", late_ms, late_body, "audio/ogg")
    seal.step()

    assert (cold / "local" / HOUR_G1).is_file(), "late merge created new generation 10.g1.ogg"
    assert (cold / "local" / HOUR).is_file(), "trimmed original 10.ogg MUST stay protected before 24h/backup purge"
    assert obj(HOUR)["obj_path"] == HOUR_G1
    assert rows()[-1]["path"] == "cold:" + HOUR_G1 and audio.read(rows()[-1]) == late_body

    # Repeated seal.step() / sweep() still must NOT delete protected 10.ogg
    seal.sweep()
    seal.step()
    assert (cold / "local" / HOUR).is_file()

    # Now 24h + backup confirmation passes: trim.purge() retires ONLY 10.ogg and preserves 10.g1.ogg + store_objects!
    assert purge() == {"purged": 1, "kept": 0, "waiting": 0}
    assert not (cold / "local" / HOUR).exists(), "purged trimmed original deleted"
    assert (cold / "local" / HOUR_G1).is_file(), "active generation 10.g1.ogg preserved"
    o = obj(HOUR)
    assert o["state"] == "sealed" and o["obj_path"] == HOUR_G1 and o["stale_objs"] is None
    assert {p["path"] for p in rows()} == {copy_path, "cold:" + HOUR_G1}
    assert audio.read(rows()[-1]) == late_body

    # Subsequent late piece still merges cleanly onto preserved 10.g1.ogg -> 10.g2.ogg
    late2_ms = H10 + 120_000
    late2_body = tone(2, 920)
    audio.save("phone", late2_ms, late2_body, "audio/ogg")
    seal.step()
    assert obj(HOUR)["obj_path"] == HOUR_G2 and (cold / "local" / HOUR_G2).is_file()
    assert not (cold / "local" / HOUR_G1).exists()
    assert audio.read(rows()[-1]) == late2_body


def test_initial_seal_conflict_preserves_unknown_file_and_uses_fresh_gen(cold):
    """P1-3: If an unknown file with the exact same byte length (different content) already exists at 10.ogg,
    initial seal preserves the unknown file, seals to fresh 10.g1.ogg without looping forever, and cleans hot file."""
    body = tone(2, 440)
    audio.save("phone", H10, body, "audio/ogg")
    unknown = b"U" * len(body)
    assert len(unknown) == len(body) and unknown != body
    existing = cold / "local" / HOUR
    existing.parent.mkdir(parents=True, exist_ok=True)
    existing.write_bytes(unknown)

    seal.step()
    assert existing.read_bytes() == unknown, "unknown pre-existing file must be preserved untouched"
    assert rows()[0]["path"] == "cold:" + HOUR_G1
    assert obj(HOUR)["state"] == "sealed" and obj(HOUR)["obj_path"] == HOUR_G1
    assert not (T().recordings / HOUR).exists()
    assert audio.read(rows()[0]) == body


def test_consecutive_generation_moves_read_and_snapshot_retry(cold, monkeypatch):
    """P2-1: Consecutive double generation switches (10.ogg -> 10.g1.ogg -> 10.g2.ogg) succeed in audio.read() and
    audio.piece_file() (resetting output between retries), and final_parity.snapshot() retries consistently when a
    concurrent merge deletes an old generation between index query and file download."""
    import final_parity

    kept = sealed_hour()
    stale = rows()[0]  # points to cold:...10.ogg
    assert stale["path"] == "cold:" + HOUR

    # Simulate two consecutive generation switches during audio.read() and audio.piece_file()
    late1 = H10 + 60_000
    kept[late1] = tone(2, 620)
    audio.save("phone", late1, kept[late1], "audio/ogg")
    seal.step()  # 10.ogg -> 10.g1.ogg

    late2 = H10 + 120_000
    kept[late2] = tone(2, 740)
    audio.save("phone", late2, kept[late2], "audio/ogg")

    # Hook read() so reading 10.g1.ogg triggers merge to 10.g2.ogg (forcing a 2nd hop!)
    real_read = store_opendal.OpenDALDirStore.read
    triggered = []

    def move_again_on_g1(self, path, pos, size):
        if path == "cold:" + HOUR_G1 and not triggered:
            triggered.append(True)
            seal.step()  # deletes 10.g1.ogg, creates 10.g2.ogg
        return real_read(self, path, pos, size)

    monkeypatch.setattr(store_opendal.OpenDALDirStore, "read", move_again_on_g1)
    assert audio.read(stale) == kept[H10]
    assert (cold / "local" / HOUR_G2).is_file() and not (cold / "local" / HOUR_G1).exists()

    # Also test audio.piece_file() resetting output across 2 mid-copy chunk moves
    monkeypatch.setattr(audio, "COPY_BYTES", 500)
    late3 = H10 + 180_000
    kept[late3] = tone(2, 860)
    audio.save("phone", late3, kept[late3], "audio/ogg")
    stale_g2 = rows()[0]
    assert stale_g2["path"] == "cold:" + HOUR_G2
    hops = []

    def move_mid_piece_file(self, path, pos, size):
        if pos > 0 and len(hops) == 0:
            hops.append(1)
            seal.step()  # 10.g2 -> 10.g3 mid-copy!
            late4 = H10 + 240_000
            kept[late4] = tone(2, 960)
            audio.save("phone", late4, kept[late4], "audio/ogg")
        elif pos > 0 and len(hops) == 1:
            hops.append(2)
            seal.step()  # 10.g3 -> 10.g4 mid-copy!
        return real_read(self, path, pos, size)

    monkeypatch.setattr(store_opendal.OpenDALDirStore, "read", move_mid_piece_file)
    with audio.piece_file(stale_g2) as src:
        src.seek(0)
        assert src.read() == kept[H10]
    assert len(hops) == 2

    # final_parity.snapshot() retries consistently when a concurrent merge deletes the old generation mid-export
    monkeypatch.setattr(store_opendal.OpenDALDirStore, "read", real_read)
    late5 = H10 + 300_000
    kept[late5] = tone(2, 1060)
    audio.save("phone", late5, kept[late5], "audio/ogg")
    real_sealed = final_parity.sealed
    snap_race = []

    def race_once(c, store_path, recordings, path, out=None):
        if not snap_race:
            snap_race.append(True)
            seal.step()  # switches generation and deletes old path right before download!
        return real_sealed(c, store_path, recordings, path, out)

    monkeypatch.setattr(final_parity, "sealed", race_once)
    buf = io.BytesIO()
    monkeypatch.setattr(sys, "stdout", io.TextIOWrapper(buf))
    final_parity.snapshot(str(T().db), str(T().recordings), "phone", "2026-10-02T09:00", "2026-10-02T11:00")
    sys.stdout.flush()
    assert snap_race == [True]
    with tarfile.open(fileobj=io.BytesIO(buf.getvalue())) as tf:
        pcs = json.loads(tf.extractfile("pieces.json").read())["pieces"]
        for p in pcs:
            raw = tf.extractfile(f"recordings/{p['path']}").read()
            assert raw[p["pos"]:p["pos"] + p["size"]] == kept[p["start_ms"]]


def test_hardlink_unsupported_dual_writer_never_overwrites(cold, monkeypatch):
    """R3 Blocking 1: When os.link raises EOPNOTSUPP, write() never falls back to plain os.rename.
    Both atomic renameat2/renameatx_np(NOREPLACE/EXCL) and O_CREAT|O_EXCL copy+fsync preserve a concurrent
    first writer's bytes intact and raise store.Conflict; if even O_CREAT|O_EXCL is unsupported, write()
    refuses cleanly with store.Unreachable and leaves hot local files untouched."""
    import os

    s = store.cold()

    def no_link(*a, **k):
        raise OSError(errno.EOPNOTSUPP, "Operation not supported")

    def forbid_rename(*a, **k):
        raise AssertionError("plain os.rename must never be called for cold-dir publish")

    monkeypatch.setattr(os, "link", no_link)
    monkeypatch.setattr(os, "rename", forbid_rename)

    # 1. Atomic noreplace rename path: normal write succeeds, and dual-writer race preserves first writer's bytes
    if store_opendal._RENAMEAT_NOREPLACE_FN is not None:
        s.write("cold:chunks/noreplace-ok.ogg", b"noreplace-clean")
        assert s.read("cold:chunks/noreplace-ok.ogg", 0, 32) == b"noreplace-clean"

        real_noreplace = store_opendal._renameat_noreplace
        target_path = cold / "local" / "chunks" / "race-noreplace.ogg"
        raced = []

        def inject_first_writer(src_dir_fd, src_name, dst_dir_fd, dst_name):
            if dst_name == "race-noreplace.ogg" and not raced:
                raced.append(True)
                # Concurrent Writer A wins the slot right after Writer B's initial stat check!
                target_path.write_bytes(b"first-writer-noreplace")
            return real_noreplace(src_dir_fd, src_name, dst_dir_fd, dst_name)

        monkeypatch.setattr(store_opendal, "_renameat_noreplace", inject_first_writer)
        with pytest.raises(store.Conflict):
            s.write("cold:chunks/race-noreplace.ogg", b"second-writer-must-lose")
        assert raced == [True]
        assert target_path.read_bytes() == b"first-writer-noreplace"

    # 2. Neither hardlink nor renameat_noreplace supported -> O_CREAT|O_EXCL copy+fsync path
    monkeypatch.setattr(store_opendal, "_renameat_noreplace", lambda *a, **k: False)
    s.write("cold:chunks/excl-ok.ogg", b"excl-clean-bytes")
    assert s.read("cold:chunks/excl-ok.ogg", 0, 32) == b"excl-clean-bytes"

    real_excl = store_opendal._publish_excl_copy
    target_excl = cold / "local" / "chunks" / "race-excl.ogg"
    raced_excl = []

    def inject_first_writer_excl(src_dir_fd, src_name, dst_dir_fd, dst_name):
        if dst_name == "race-excl.ogg" and not raced_excl:
            raced_excl.append(True)
            target_excl.write_bytes(b"first-writer-excl")
        return real_excl(src_dir_fd, src_name, dst_dir_fd, dst_name)

    monkeypatch.setattr(store_opendal, "_publish_excl_copy", inject_first_writer_excl)
    with pytest.raises(store.Conflict):
        s.write("cold:chunks/race-excl.ogg", b"second-writer-must-not-overwrite")
    assert raced_excl == [True]
    assert target_excl.read_bytes() == b"first-writer-excl"

    # 3. If all atomic no-overwrite publish methods are unsupported -> refuse with Unreachable, keep hot file
    def unsupported_excl(*a, **k):
        raise OSError(errno.EOPNOTSUPP, "O_EXCL not supported")

    monkeypatch.setattr(store_opendal, "_publish_excl_copy", unsupported_excl)
    body = tone(1, 500)
    audio.save("phone", H10, body, "audio/ogg")
    seal.step()
    assert rows()[0]["path"] == HOUR and (T().recordings / HOUR).is_file()
    assert not (cold / "local" / HOUR).exists()


def test_acquire_mount_marker_vanishes_after_open_maps_to_unreachable_503(cold, monkeypatch):
    """R3 Blocking 2: If .alldayrec-cold vanishes (or errors with OSError) right after os.open(self.root)
    inside _acquire_mount(), the newly opened fd is closed and store.Unreachable is raised (never raw
    FileNotFoundError, which audio.py would misclassify as missing audio instead of HTTP 503)."""
    import os

    sealed_hour()
    s = store.cold()
    s.close()  # force _acquire_mount() to reopen self.root

    real_open = os.open
    real_close = os.close
    opened_roots: list[int] = []
    closed_fds: list[int] = []
    dropped = []

    def open_then_drop_marker(path, flags, *a, **k):
        fd = real_open(path, flags, *a, **k)
        if not dropped and Path(path) == cold and not k.get("dir_fd"):
            dropped.append(True)
            opened_roots.append(fd)
            (cold / store.COLD_MARKER).unlink()
        return fd

    def spy_close(fd):
        closed_fds.append(fd)
        return real_close(fd)

    monkeypatch.setattr(os, "open", open_then_drop_marker)
    monkeypatch.setattr(os, "close", spy_close)

    # Direct read must raise store.Unreachable (NOT FileNotFoundError, NOT store.MissingObject)
    with pytest.raises(store.Unreachable) as exc_info:
        s.read("cold:" + HOUR, 0, 16)
    assert type(exc_info.value) is store.Unreachable
    assert dropped == [True] and opened_roots and opened_roots[0] in closed_fds
    assert s._root_fd is None

    # Playback route must surface HTTP 503 (never 404 / empty cut)
    (cold / store.COLD_MARKER).write_text("mounted\n")
    dropped.clear()
    opened_roots.clear()
    closed_fds.clear()
    with pytest.raises(Exception) as http_exc:
        anyio.run(
            routes_audio.cut,
            dt.datetime.fromtimestamp(H10 / 1000).isoformat(),
            dt.datetime.fromtimestamp(H10 / 1000 + 2).isoformat(),
            "wav",
            "phone",
        )
    assert getattr(http_exc.value, "status_code", None) == 503
    assert dropped == [True] and opened_roots and opened_roots[0] in closed_fds

    # Also verify non-ENOENT OSError (e.g. EIO) on marker stat after open closes fd and maps to Unreachable
    monkeypatch.setattr(os, "open", real_open)
    (cold / store.COLD_MARKER).write_text("mounted\n")
    real_stat = os.stat
    injected_eio = []

    def eio_on_dir_fd_marker(path, *a, **k):
        if path == store.COLD_MARKER and k.get("dir_fd") is not None and not injected_eio:
            injected_eio.append(k["dir_fd"])
            raise OSError(errno.EIO, "Input/output error")
        return real_stat(path, *a, **k)

    monkeypatch.setattr(os, "stat", eio_on_dir_fd_marker)
    closed_fds.clear()
    with pytest.raises(store.Unreachable) as eio_exc:
        s.check_ready()
    assert type(eio_exc.value) is store.Unreachable
    assert injected_eio and injected_eio[0] in closed_fds
    assert s._root_fd is None


def test_cold_dir_rejected_without_posix_dir_fd(tmp_path, monkeypatch):
    """R3 Blocking 3: STORAGE=dir is cleanly rejected on platforms without POSIX dir_fd (such as Windows),
    never falling back to unsafe path-based writes or creating any files."""
    cold_dir = tmp_path / "cold-win"
    cold_dir.mkdir()
    (cold_dir / store.COLD_MARKER).write_text("mounted\n")
    monkeypatch.setenv("COLD_DIR", str(cold_dir))
    monkeypatch.setattr(store, "STORAGE", "dir")
    monkeypatch.setattr(store, "STORE_IMPL", "opendal")
    monkeypatch.setattr(store, "_cold", None)

    if sys.platform == "win32":
        assert not store.supports_cold_dir()
    else:
        monkeypatch.setattr(store, "supports_cold_dir", lambda: False)

    with pytest.raises(SystemExit, match=r"POSIX dir_fd.*STORAGE=s3"):
        store.check()
    with pytest.raises(RuntimeError, match=r"POSIX dir_fd.*STORAGE=s3"):
        store.cold()
    with pytest.raises(RuntimeError, match=r"POSIX dir_fd.*STORAGE=s3"):
        store_opendal.OpenDALDirStore(cold_dir)
    assert sorted(p.name for p in cold_dir.iterdir()) == [store.COLD_MARKER]


def test_verify_ensure_durable_fsyncs_file_before_claiming(cold, monkeypatch):
    """R4: When claiming an already-landed cold file (e.g. crash after _publish_excl_copy final write before
    file fsync), verify(ensure_durable=True) must fsync the opened target file before syncing the parent
    directory chain; file fsync EIO keeps DB and hot file untouched across retries, and recovery commits cleanly."""
    import os
    import stat

    body = tone(2, 480)
    audio.save("phone", H10, body, "audio/ogg")

    # Simulate crash right after target bytes landed on cold disk, before file fsync / DB commit
    real_fsync = os.fsync

    def crash_on_verify_or_after_write():
        crash_once(monkeypatch, seal, "matches")
        seal.step()

    crash_on_verify_or_after_write()
    assert (cold / "local" / HOUR).is_file()
    assert rows()[0]["path"] == HOUR and (T().recordings / HOUR).is_file()
    assert obj(HOUR)["state"] == "sealing" and obj(HOUR)["intent"] is not None

    # Now fail os.fsync with EIO on regular files during recovery verify(ensure_durable=True)
    file_fsync_attempts = []

    def file_eio(fd):
        if stat.S_ISREG(os.fstat(fd).st_mode):
            file_fsync_attempts.append(fd)
            raise OSError(errno.EIO, "Input/output error")
        return real_fsync(fd)

    monkeypatch.setattr(os, "fsync", file_eio)
    for _ in range(2):
        T().store_retry.clear()
        seal.step()
        assert rows()[0]["path"] == HOUR and (T().recordings / HOUR).is_file(), \
            "must NOT commit DB or delete hot file while verify(ensure_durable=True) file fsync fails"
        assert obj(HOUR)["state"] == "sealing"
    assert len(file_fsync_attempts) >= 2

    # Once EIO clears, recovery fsyncs the regular file strictly before parent dir chain, then commits & deletes hot
    order = []

    def record_fsync(fd):
        mode = os.fstat(fd).st_mode
        if stat.S_ISREG(mode):
            order.append("file")
        elif stat.S_ISDIR(mode):
            order.append("dir")
        return real_fsync(fd)

    monkeypatch.setattr(os, "fsync", record_fsync)
    T().store_retry.clear()
    seal.step()
    assert "file" in order and "dir" in order
    assert order.index("file") < order.index("dir"), "file fsync must precede parent directory fsync"
    assert rows()[0]["path"] == "cold:" + HOUR and not (T().recordings / HOUR).exists()
    assert obj(HOUR)["state"] == "sealed" and audio.read(rows()[0]) == body
