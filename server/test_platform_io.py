"""Native locks, private config and the seekable upload path, also exercised on Windows."""
import datetime as dt
import os
from pathlib import Path
import subprocess
import sys
from types import SimpleNamespace

import numpy as np
import pytest

from alldayrec import audio, db, filelock, gain, store, tenant


def test_gain_limit_is_printable():
    last = dt.datetime.fromtimestamp(gain.MAX_MS / 1000)
    assert last.year == (3000 if sys.platform == "win32" else 9999)


def test_media_lock_shared_offline_and_exception(tmp_path):
    db.open_db(tmp_path / "test.db")
    with store.media_lock(), store.media_lock():
        with pytest.raises(BlockingIOError), store.media_lock(offline=True):
            pytest.fail("cleanup overlapped live writers")
    with pytest.raises(RuntimeError, match="interrupted"), store.media_lock(offline=True):
        with pytest.raises(BlockingIOError), store.media_lock():
            pytest.fail("writer overlapped cleanup")
        raise RuntimeError("interrupted")
    with store.media_lock():
        pass


def test_lock_across_processes(tmp_path):
    path = tmp_path / "exclusive.lock"
    script = """
import sys
from alldayrec import filelock
with open(sys.argv[1], 'a') as handle:
    try:
        filelock.acquire(handle)
    except BlockingIOError:
        sys.exit(7)
"""
    cmd = [sys.executable, "-c", script, str(path)]
    with path.open("a") as current:
        filelock.acquire(current)
        assert subprocess.run(cmd, timeout=15).returncode == 7
    subprocess.run(cmd, timeout=15, check=True)
    path.unlink()


def test_windows_lock_flags_and_errors(tmp_path, monkeypatch):
    calls = []

    class WinError(Exception):
        def __init__(self, number):
            self.winerror = number

    def lock(handle, flags, low, high, offset):
        calls.append((handle, flags, low, high, offset))
        if len(calls) >= 4:
            raise WinError(33 if len(calls) == 4 else 5)

    monkeypatch.setattr(filelock, "sys", SimpleNamespace(platform="win32"))
    for name, module in {
        "msvcrt": SimpleNamespace(get_osfhandle=lambda fd: fd + 1),
        "pywintypes": SimpleNamespace(error=WinError, OVERLAPPED=lambda: 0),
        "win32con": SimpleNamespace(LOCKFILE_EXCLUSIVE_LOCK=2, LOCKFILE_FAIL_IMMEDIATELY=1),
        "win32file": SimpleNamespace(LockFileEx=lock),
        "winerror": SimpleNamespace(ERROR_LOCK_VIOLATION=33),
    }.items():
        monkeypatch.setitem(sys.modules, name, module)
    with (tmp_path / "guard").open("a") as f:
        filelock.acquire(f, shared=True)
        filelock.acquire(f)
        filelock.acquire(f, blocking=True)
        assert calls == [(f.fileno() + 1, flag, 1, 0, 0) for flag in (1, 3, 2)]
        with pytest.raises(BlockingIOError):
            filelock.acquire(f)
        with pytest.raises(WinError):
            filelock.acquire(f)


def test_seekable_upload_and_unlink(tmp_path):
    db.open_db(tmp_path / "test.db")
    with audio.decoder_input() as source:
        name = Path(source.name)
        source.write(audio.wav(np.zeros(audio.SR, np.int16)))
        source.flush()
        assert audio.save_file("fixture", 1759370400000, source, "audio/wav") == 1
    assert not name.exists()
    path, = db.conn().execute("SELECT path FROM pieces").fetchone()
    assert path.startswith("chunks/fixture/") and "\\" not in path
    assert not audio.delete_unreferenced_audio(path)
    with db.tx() as conn:
        conn.execute("DELETE FROM pieces")
    assert audio.delete_unreferenced_audio(path)
    assert not store.local().exists(path)
    assert store.local().append(path, b"new") == 0


def test_decoder_input_cleanup_on_error():
    with pytest.raises(ValueError), audio.decoder_input() as f:
        name = Path(f.name)
        assert name.read_bytes() == b""
        raise ValueError
    assert not name.exists()


def test_private_tenant_file(tmp_path):
    path = tmp_path / "测试" / "tenants.json"
    created = tenant.create(path)
    assert tenant.load(path)[0].token == created
    if os.name == "nt":
        import win32security as security

        # Even one extra grant (Everyone, read) must prevent loading the file.
        info = security.GetFileSecurity(str(path), security.DACL_SECURITY_INFORMATION)
        acl = info.GetSecurityDescriptorDacl()
        acl.AddAccessAllowedAce(security.ACL_REVISION, 1, security.ConvertStringSidToSid("S-1-1-0"))
        info.SetSecurityDescriptorDacl(True, acl, False)
        security.SetFileSecurity(str(path), security.DACL_SECURITY_INFORMATION, info)
    else:
        path.chmod(0o644)
    with pytest.raises(SystemExit, match="icacls" if os.name == "nt" else "chmod 600"):
        tenant.load(path)
