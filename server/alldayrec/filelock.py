"""Locks live as long as the open file. Callers always own the handle in a with block."""
import sys


def acquire(file, *, shared=False, blocking=False):
    """Raise BlockingIOError on contention unless the caller can wait synchronously."""
    if sys.platform != "win32":
        import fcntl

        mode = fcntl.LOCK_SH if shared else fcntl.LOCK_EX
        fcntl.flock(file, mode if blocking else mode | fcntl.LOCK_NB)
        return

    import msvcrt
    import pywintypes
    import win32con
    import win32file
    import winerror

    # CRT locking has no shared mode. Lock one byte at offset zero, even on an empty lock file.
    flags = 0 if shared else win32con.LOCKFILE_EXCLUSIVE_LOCK
    if not blocking:
        flags |= win32con.LOCKFILE_FAIL_IMMEDIATELY
    try:
        win32file.LockFileEx(msvcrt.get_osfhandle(file.fileno()), flags, 1, 0, pywintypes.OVERLAPPED())
    except pywintypes.error as exc:
        if exc.winerror == winerror.ERROR_LOCK_VIOLATION:
            raise BlockingIOError("file already locked") from exc
        raise
