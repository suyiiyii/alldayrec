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
    """Cold directory writes fsync parent directories strictly before deleting the hot local file; EINVAL/EOPNOTSUPP
    on dir fsync (e.g. SMB/CIFS NAS) is tolerated, while EIO aborts and preserves the hot local file."""
    events = []
    real_sync = store_opendal._sync_cold_dirs
    real_delete = store.Local.delete

    def spy_sync(dirs):
        events.append(("dir_fsync", {str(d) for d in dirs}))
        return real_sync(dirs)

    def spy_delete(self, path):
        events.append(("local_delete", path))
        return real_delete(self, path)

    monkeypatch.setattr(store_opendal, "_sync_cold_dirs", spy_sync)
    monkeypatch.setattr(store.Local, "delete", spy_delete)
    kept = sealed_hour()
    same(kept)
    kinds = [e[0] for e in events]
    assert "dir_fsync" in kinds and "local_delete" in kinds
    assert kinds.index("dir_fsync") < kinds.index("local_delete"), "directory fsync must precede hot file deletion"

    # Simulate NAS mount returning EOPNOTSUPP on directory fsync: write still succeeds
    monkeypatch.setattr(store_opendal, "_sync_cold_dirs", real_sync)
    monkeypatch.setattr(store_opendal, "_dir_sync_warned", False)
    h11_ms = H10 + 3600_000
    body11 = tone(1, 600)
    audio.save("phone", h11_ms, body11, "audio/ogg")

    real_store_sync = store.sync_dirs

    def eopnotsupp(dirs):
        if any(cold in (d, *d.parents) for d in dirs):
            raise OSError(errno.EOPNOTSUPP, "Operation not supported")
        return real_store_sync(dirs)

    monkeypatch.setattr(store, "sync_dirs", eopnotsupp)
    seal.step()
    assert rows()[-1]["path"] == "cold:chunks/phone/2026-10-02/11.ogg"
    assert store_opendal._dir_sync_warned

    # Simulate real EIO on directory fsync: write fails as Unreachable and hot file is NOT deleted
    def eio(dirs):
        if any(cold in (d, *d.parents) for d in dirs):
            raise OSError(errno.EIO, "Input/output error")
        return real_store_sync(dirs)

    monkeypatch.setattr(store, "sync_dirs", eio)
    h12_ms = H10 + 7200_000
    h12 = "chunks/phone/2026-10-02/12.ogg"
    audio.save("phone", h12_ms, tone(1, 700), "audio/ogg")
    seal.step()
    assert rows()[-1]["path"] == h12 and (T().recordings / h12).is_file()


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
