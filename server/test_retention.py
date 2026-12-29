"""Acquisition-time expiry and restart safety, using generated audio and isolated tenants."""
import datetime as dt
import io
import json
import os
import subprocess
import sys
import wave

import anyio
import pytest

from alldayrec import audio, core, db, retention, seal, server, store, tenant, trim
from test_conversation_delete_retention import MemoryS3, _iso, _legacy_archive, _setup_app_tenant, _tone_ogg

START = int(dt.datetime(2026, 10, 2, 10, 59, 59).timestamp() * 1000)
DAY = 86400_000


def files():
    return [r[0] for r in db.conn().execute("SELECT path FROM pieces ORDER BY start_ms")]


def pending():
    return [r[0] for r in db.conn().execute("SELECT path FROM audio_retention_pending ORDER BY path")]


def remote(monkeypatch):
    mem = MemoryS3()
    monkeypatch.setattr(store, "STORAGE", "s3")
    monkeypatch.setattr(store, "_s3", mem)
    return mem


def finalize(when=START + 60000):
    db.put_kv("finalized_to:phone", _iso(when))


@pytest.mark.parametrize("days", [30, 90])
@pytest.mark.parametrize("backend", ["local", "s3"])
def test_cross_hour_deadline_and_last_reference(tmp_path, monkeypatch, backend, days):
    _setup_app_tenant(tmp_path, monkeypatch)
    if backend == "s3":
        remote(monkeypatch)
    data = _tone_ogg(2)
    for delta in (-30000, 0, 2000):
        assert audio.save("phone", START + delta, data, "audio/ogg") > 1.99
    if backend == "s3":
        db.conn().execute("UPDATE store_objects SET seal_at=0")
        seal.step()
    first, boundary, after = files()
    assert first == boundary and boundary != after
    assert first.startswith("s3:") == (backend == "s3")
    finalize()
    db.set_audio_retention_days(days)

    # A block starting 1 second before the hour ends 1 second into the next hour.
    now = START + days * DAY + 1000
    dry = retention.enforce_audio_retention(now, dry=True)
    assert dry["deleted_pieces"] == 1 and not dry["paths"]
    assert len(files()) == 3 and pending() == []
    result = retention.enforce_audio_retention(now)
    assert result["deleted_pieces"] == 1 and not result["paths"]
    assert files() == [boundary, after]
    assert store.of(first).exists(first)
    assert retention.enforce_audio_retention(now + 1000)["paths"] == [first]
    assert files() == [after] and not store.of(first).exists(first)
    assert audio.read(db.conn().execute("SELECT * FROM pieces").fetchone()) == data


@pytest.mark.parametrize("status", ["waiting", "processing", "deferred", "failed"])
def test_zero_waits_for_late_hold_open_and_voice_completion(tmp_path, monkeypatch, status):
    _setup_app_tenant(tmp_path, monkeypatch)
    c = db.conn()
    assert audio.save("phone", START, _tone_ogg(2), "audio/ogg") > 1.99
    db.set_audio_retention_days(0)
    finalize()
    c.execute("INSERT INTO late_spans(device,start_ms,end_ms,first_ms,last_ms,status,ranges) VALUES(?,?,?,?,?,?,?)",
              ("phone", START + 1000, START + 3000, START, START, status, "[]"))
    run = lambda: retention.enforce_audio_retention(START + 3000, require_voiced=True)
    assert run()["deleted_pieces"] == 0
    c.execute("UPDATE late_spans SET status='done'")
    audio.hold("phone", START + 500)
    assert run()["deleted_pieces"] == 0
    audio.hold("phone", None)
    db.put_kv("open_conversation:phone", {"start": _iso(START), "end": _iso(START + 2000)})
    assert run()["deleted_pieces"] == 0
    db.put_kv("open_conversation:phone", None)
    db.insert_conversation(c, dict(id="c1", device="phone", start=_iso(START), end=_iso(START + 2000),
                                   participants=["S1"], speech_s=2, sentences=1))
    assert run()["deleted_pieces"] == 0
    db.insert_voices(c, [{"conv": "c1"}])
    assert run()["deleted_pieces"] == 1
    assert db.conversation("c1") is not None


@pytest.mark.parametrize("backend", ["local", "s3"])
def test_retry_persists_across_restart_and_settings_change(tmp_path, monkeypatch, backend):
    _setup_app_tenant(tmp_path, monkeypatch)
    if backend == "s3":
        remote(monkeypatch)
    data = _tone_ogg(2)
    for start in (START, START + 3000):
        audio.save("phone", start, data, "audio/ogg")
    if backend == "s3":
        db.conn().execute("UPDATE store_objects SET seal_at=0")
        seal.step()
    target, other = files()
    finalize()
    db.set_audio_retention_days(0)
    cls = type(store.of(target))
    delete = cls.delete

    def flaky(self, path):
        if path == target:
            raise OSError("simulated outage")
        delete(self, path)

    with monkeypatch.context() as patch:
        patch.setattr(cls, "delete", flaky)
        r = retention.enforce_audio_retention(START + 9000)
        assert r["paths"] == [other] and r["failed_paths"] == [target]
        assert r["deleted_objects"] == 1 and not files()
        assert pending() == [target]
        assert store.of(target).exists(target)
    db.close_thread()
    db.init()
    db.set_audio_retention_days(None)
    assert retention.enforce_audio_retention(dry=True)["deleted_objects"] == 0
    assert pending() == [target]
    assert retention.step()["paths"] == [target]
    assert not store.of(target).exists(target) and not pending()
    assert retention.step() is None


def test_retry_never_removes_reused_object_key(tmp_path, monkeypatch):
    _setup_app_tenant(tmp_path, monkeypatch)
    mem = remote(monkeypatch)
    audio.save("phone", START, _tone_ogg(2), "audio/ogg")
    db.conn().execute("UPDATE store_objects SET seal_at=0")
    seal.step()
    path, = files()
    finalize()
    db.set_audio_retention_days(0)
    with monkeypatch.context() as patch:
        def fail(path):
            raise store.Unreachable("retry later")
        patch.setattr(mem, "delete", fail)
        assert retention.enforce_audio_retention(START + 5000)["failed_paths"] == [path]
    db.set_audio_retention_days(None)
    body = _tone_ogg(1, 600)
    audio.save("phone", START - 10000, body, "audio/ogg")
    db.conn().execute("UPDATE store_objects SET seal_at=0")
    seal.step()  # cannot seal into the old key yet
    assert len(mem.puts) == 1 and files() == [path.removeprefix("s3:")]
    assert retention.step()["paths"] == [path]
    seal.step()
    assert files() == [path] and len(mem.puts) == 2
    assert audio.read(db.conn().execute("SELECT * FROM pieces").fetchone()) == body


def test_zero_day_staged_late_audio_blocks_parent_until_safe(tmp_path, monkeypatch):
    _setup_app_tenant(tmp_path, monkeypatch)
    mem = remote(monkeypatch)
    audio.save("phone", START, _tone_ogg(2), "audio/ogg")
    db.conn().execute("UPDATE store_objects SET seal_at=0")
    seal.step()
    parent, = files()
    db.set_audio_retention_days(0)
    audio.save("phone", START - 4000, _tone_ogg(1, 350), "audio/ogg")
    stage, _ = files()
    assert stage.startswith("staging/") and parent.startswith("s3:")
    finalize()
    c = db.conn()
    c.execute("INSERT INTO late_spans(device,start_ms,end_ms,first_ms,last_ms,status,ranges) VALUES(?,?,?,?,?,?,?)",
              ("phone", START - 4000, START - 3000, START, START, 'processing', "[]"))
    assert retention.enforce_audio_retention(START + 3000)["deleted_objects"] == 0
    assert mem.exists(parent) and store.local().exists(stage)
    c.execute("UPDATE late_spans SET status='done'")
    assert set(retention.enforce_audio_retention(START + 3000)["paths"]) == {parent, stage}
    assert not files() and not seal.due() and len(mem.puts) == 1


def test_scheduled_legacy_object_and_other_tenant(tmp_path, monkeypatch):
    a = _setup_app_tenant(tmp_path, monkeypatch, "a")
    b = _setup_app_tenant(tmp_path, monkeypatch, "b")
    monkeypatch.setattr(core, "TENANTS", [a, b])
    for t in (a, b):
        tenant.enter(t)
        db.insert_conversation(db.conn(), dict(id="old", device="phone", start=_iso(START),
                                               end=_iso(START + 2000), participants=["S1"], speech_s=2, sentences=1))
        _legacy_archive("old")
        finalize()
    tenant.call(a, db.set_audio_retention_days, 30)
    monkeypatch.setattr(retention.time, "time", lambda: (START + 40 * DAY) / 1000)
    assert tenant.call(b, retention.step) is None
    assert tenant.call(a, retention.step)["deleted_conv_audio"] == 1
    assert not tenant.call(a, db.conversation_audio_rows, "old")
    assert tenant.call(b, db.conversation_audio_rows, "old")
    assert tenant.call(a, db.conversation, "old") and tenant.call(b, db.conversation, "old")


def test_lifespan_schedules_tenant_retention_without_blocking_forever(tmp_path, monkeypatch):
    t = _setup_app_tenant(tmp_path, monkeypatch)
    called = []
    for name in ("pipelines", "summary_worker", "voices_loop", "recap_loop", "status_loop", "late_processor"):
        monkeypatch.setattr(server, name, anyio.sleep_forever)
    monkeypatch.setattr(server.search_index, "backfill_loop", anyio.sleep_forever)
    monkeypatch.setattr(retention, "step", lambda: called.append(tenant.T().id))

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(server.run_tenant, t)
            with anyio.fail_after(3):
                while not called:
                    await anyio.sleep(0.01)
            tg.cancel_scope.cancel()
    anyio.run(run)
    assert called == [t.id]


def test_retention_cannot_delete_before_outer_commit(tmp_path, monkeypatch):
    _setup_app_tenant(tmp_path, monkeypatch)
    db.set_audio_retention_days(0)
    body = _tone_ogg(2)
    audio.save("phone", START, body, "audio/ogg")
    finalize()
    with db.tx(), pytest.raises(RuntimeError, match="another transaction"):
        retention.enforce_audio_retention(START + 9000)
    assert not pending() and audio.read(db.conn().execute("SELECT * FROM pieces").fetchone()) == body


def test_failed_local_unlink_recycled_hour_does_not_retain_old_bytes(tmp_path, monkeypatch):
    t = _setup_app_tenant(tmp_path, monkeypatch)
    audio.save("phone", START, _tone_ogg(2), "audio/ogg")
    path, = files()
    finalize()
    db.set_audio_retention_days(0)
    with monkeypatch.context() as patch:
        def flaky(self, path):
            raise OSError("simulated unlink failure")
        patch.setattr(store.Local, "delete", flaky)
        assert retention.enforce_audio_retention(START + 9000)["failed_paths"] == [path]
    assert pending() == [path]
    db.set_audio_retention_days(None)
    body = _tone_ogg(1, 650)
    audio.save("phone", START - 10000, body, "audio/ogg")
    assert not pending() and files() == [path]
    assert (t.recordings / path).read_bytes() == body
    assert retention.step() is None


def test_expired_trim_copy_waits_for_backup_purge(tmp_path, monkeypatch):
    t = _setup_app_tenant(tmp_path, monkeypatch)
    db.set_audio_retention_days(0)
    audio.save("phone", START, _tone_ogg(2), "audio/ogg")
    path, = files()
    db.conn().execute("INSERT INTO trims(path,copy,state,at) VALUES('original',?,'trimmed',0)", (path,))
    finalize()
    result = retention.enforce_audio_retention(START + 9000)
    assert not result["paths"] and result["deferred_paths"] == [path]
    assert pending() == [path] and (t.recordings / path).exists()
    db.conn().execute("UPDATE trims SET state='purged'")
    assert retention.enforce_audio_retention(START + 9000)["paths"] == [path]
    assert not pending() and not (t.recordings / path).exists()


@pytest.mark.parametrize("days", [0, 30, 90])
@pytest.mark.parametrize("samples", [16001, 16011])
def test_last_fractional_piece_uses_exact_final_sample(tmp_path, monkeypatch, days, samples):
    """A cursor one sample short cannot expire a piece, a complete cursor must expire it."""
    _setup_app_tenant(tmp_path, monkeypatch)
    data = io.BytesIO()
    with wave.open(data, "wb") as f:
        f.setparams((1, 2, audio.SR, 0, "NONE", ""))
        f.writeframes(bytes([1, 2]) * samples)
    audio.save("phone", START, data.getvalue(), "audio/wav")
    n, duration = db.conn().execute("SELECT samples,seconds FROM pieces").fetchone()
    assert n == samples and duration == round(samples / audio.SR, 3)
    db.set_audio_retention_days(days)
    now = START + days * DAY + 1001
    for complete in (False, True):
        end = dt.datetime.fromtimestamp(START / 1000) + dt.timedelta(seconds=(samples - int(not complete)) / audio.SR)
        db.put_kv("finalized_to:phone", end.isoformat(timespec="microseconds"))
        assert retention.enforce_audio_retention(now - 1)["deleted_pieces"] == 0
        result = retention.enforce_audio_retention(now)
        assert result["deleted_pieces"] == result["deleted_objects"] == int(complete)
        assert len(files()) == int(not complete)


def test_cli_zero_waits_for_recent_unvoiced_conversation(tmp_path, monkeypatch, capsys):
    t = _setup_app_tenant(tmp_path, monkeypatch)
    audio.save("phone", START, _tone_ogg(2), "audio/ogg")
    db.insert_conversation(db.conn(), dict(id="waiting", device="phone", start=_iso(START), end=_iso(START + 2000),
                                           participants=["S1"], speech_s=2, sentences=1))
    finalize()
    db.set_audio_retention_days(0)
    monkeypatch.setattr(sys, "argv", ["trim", "retention", "--tenant", t.id, "--now", _iso(START + 5000)])
    monkeypatch.setattr(tenant, "load", lambda: [t])
    trim.main()
    before = json.loads(capsys.readouterr().out)
    assert before["deleted_pieces"] == 0 and before["skipped_unfinalized"] == 1
    db.insert_voices(db.conn(), [{"conv": "waiting"}])
    trim.main()
    assert json.loads(capsys.readouterr().out)["deleted_pieces"] == 1
    assert len(files()) == 1  # default preview
    sys.argv.append("--yes")
    trim.main()
    assert json.loads(capsys.readouterr().out)["deleted_pieces"] == 1
    assert not files()


def _cli(t, *args):
    return subprocess.run(
        [sys.executable, "-B", "-m", "alldayrec.trim", "retention", "--db", str(t.db),
         "--recordings", str(t.recordings), "--now", _iso(START + 10000), *args],
        env={**os.environ, "STORAGE": "local"}, capture_output=True, text=True, timeout=15,
    )


@pytest.mark.parametrize("staged", [False, True])
def test_cli_cannot_unlink_between_file_append_and_index_commit(tmp_path, monkeypatch, staged):
    t = _setup_app_tenant(tmp_path, monkeypatch)
    if staged:
        remote(monkeypatch)
        audio.save("phone", START, _tone_ogg(1), "audio/ogg")
        db.conn().execute("UPDATE store_objects SET seal_at=0")
        seal.step()
    db.set_audio_retention_days(0)
    audio.save("phone", START - 30000, _tone_ogg(1), "audio/ogg")
    finalize(START - 20000)
    path = files()[0]
    assert path.startswith("staging/") == staged
    append = store.Local.append
    body = _tone_ogg(1, 530)
    attempted = []

    def interleave(self, key, data):
        pos = append(self, key, data)  # append's file lock is already released
        assert key == path
        result = _cli(t, "--yes")
        assert result.returncode != 0 and "offline tenant" in result.stderr
        attempted.append(True)
        return pos

    with monkeypatch.context() as patch:
        patch.setattr(store.Local, "append", interleave)
        assert audio.save("phone", START - 10000, body, "audio/ogg") > 0.99
    assert attempted == [True]
    row = db.conn().execute("SELECT * FROM pieces WHERE start_ms=?", (START - 10000,)).fetchone()
    assert audio.read(row) == body
    preview = _cli(t)
    assert preview.returncode == 0 and json.loads(preview.stdout)["deleted_pieces"] == 1
    assert files().count(path) == 2
    offline = _cli(t, "--yes")
    assert offline.returncode == 0 and json.loads(offline.stdout)["deleted_pieces"] == 1
    assert files().count(path) == 1 and audio.read(row) == body


def test_cli_cannot_apply_while_tenant_idle(tmp_path, monkeypatch):
    t = _setup_app_tenant(tmp_path, monkeypatch)
    for name in ("pipelines", "summary_worker", "voices_loop", "recap_loop", "status_loop", "late_processor"):
        monkeypatch.setattr(server, name, anyio.sleep_forever)
    monkeypatch.setattr(server.search_index, "backfill_loop", anyio.sleep_forever)
    monkeypatch.setattr(retention, "loop", anyio.sleep_forever)

    async def run():
        async with anyio.create_task_group() as tg:
            t.started = anyio.Event()
            tg.start_soon(server.run_tenant, t)
            await t.started.wait()
            assert not t._start_error
            result = await anyio.to_thread.run_sync(_cli, t, "--yes")
            assert result.returncode != 0 and "offline tenant" in result.stderr
            tg.cancel_scope.cancel()

    anyio.run(run)
    assert _cli(t, "--yes").returncode == 0


@pytest.mark.parametrize("stage", [False, True])
def test_restart_zero_retention_recovers_crashed_seal_before_object_expiry(tmp_path, monkeypatch, stage):
    t = _setup_app_tenant(tmp_path, monkeypatch)
    mem = remote(monkeypatch)
    audio.save("phone", START, _tone_ogg(1), "audio/ogg")
    key = files()[0]
    db.conn().execute("UPDATE store_objects SET seal_at=0")
    if stage:
        seal.step()
        audio.save("phone", START - 5000, _tone_ogg(1, 560), "audio/ogg")
        db.conn().execute("UPDATE store_objects SET late_last=0")
    local = files()[0]
    assert local.startswith("staging/") == stage
    finalize()

    with monkeypatch.context() as patch:
        def fail(*args):
            raise OSError("simulated crash after index commit")
        patch.setattr(seal, "release", fail)
        seal.step()
        assert files() == ["s3:" + key] * (1 + stage)
        assert (t.recordings / local).is_file() and mem.exists(key)
        db.set_audio_retention_days(0)
        db.close_thread()
        db.init()
        r = retention.enforce_audio_retention(START + 9000)
        assert r["failed_paths"] == ["s3:" + key] and not r["paths"]
        assert mem.exists(key) and seal.row(key) is not None and files()
    db.close_thread()
    db.init()
    r = retention.enforce_audio_retention(START + 9000)
    assert r["paths"] == ["s3:" + key]
    assert not mem.exists(key) and not (t.recordings / local).exists()
    assert seal.row(key) is None and not pending() and not files()
    db.set_audio_retention_days(None)
    data = _tone_ogg(1, 710)
    audio.save("phone", START - 9000, data, "audio/ogg")
    assert files() == [key] and (t.recordings / key).read_bytes() == data


def test_legacy_archive_without_device_is_reported_and_kept(tmp_path, monkeypatch, caplog):
    t = _setup_app_tenant(tmp_path, monkeypatch)
    db.insert_conversation(db.conn(), dict(id="legacy", device="phone", start=_iso(START), end=_iso(START + 2000),
                                           participants=["S1"], speech_s=2, sentences=1))
    path = _legacy_archive("legacy")["objects"][0]
    db.conn().execute("UPDATE conversations SET device=NULL WHERE id='legacy'")
    db.conn().execute("UPDATE conversation_audio SET device=NULL WHERE conv_id='legacy'")
    db.set_audio_retention_days(30)
    result = retention.enforce_audio_retention(START + 31 * DAY)
    assert result["skipped_no_device"] == result["skipped_unfinalized"] == 1
    assert "without a source device" in caplog.text
    assert (t.recordings / path).exists() and db.conversation_audio_rows("legacy")


def test_static_startup_rejects_offline_lock_and_can_restart(tmp_path, monkeypatch):
    t = _setup_app_tenant(tmp_path, monkeypatch)
    for name in ("pipelines", "summary_worker", "voices_loop", "recap_loop", "status_loop", "late_processor", "metrics_loop"):
        monkeypatch.setattr(server, name, anyio.sleep_forever)
    monkeypatch.setattr(server.search_index, "backfill_loop", anyio.sleep_forever)
    monkeypatch.setattr(retention, "loop", anyio.sleep_forever)

    async def run():
        with anyio.fail_after(5):
            with store.media_lock(offline=True):
                with pytest.raises(BaseExceptionGroup) as exc:
                    async with server.lifespan(server.app):
                        pytest.fail("server reported ready while offline maintenance owned the database")
                assert exc.value.subgroup(BlockingIOError) is not None
                assert t.stopped.is_set() and t.tg is None
            async with server.lifespan(server.app):
                assert t.started.is_set() and t.tg is not None and not t.stopped.is_set()
            assert t.stopped.is_set()
    anyio.run(run)
