"""Read-only playback links for recordings made before independent device transcription.

Historical standby coverage belongs to this device's processed ledger. Leave it intact on upgrade.
An old row identifies a time range, not which primary covered it. Check its recorded levels against
the requested device before offering a second recording. This never selects an ASR input.
"""
import datetime as dt

import numpy as np

from alldayrec import db
from alldayrec.audio import ENV_MS, devices

WINDOW_S = 300
MAX_LAG_S = 6
R_TOGETHER = 0.6
MIN_FRAMES = 0.6


def ms(t: dt.datetime) -> int:
    return round(t.timestamp() * 1000)


def levels(device: str, a: int, b: int) -> np.ndarray:
    """The device's level (-dBFS) each ENV_MS of [a, b) (unix ms), NaN where it has none."""
    out = np.full((b - a) // ENV_MS, np.nan)
    for start, env in db.conn().execute("SELECT start_ms, env FROM pieces WHERE device = ? AND start_ms < ? AND start_ms >= ? "
                                        "AND start_ms + seconds * 1000 > ? AND env IS NOT NULL ORDER BY start_ms",
                                        (device, b, a - 3600_000, a - ENV_MS)):
        v = np.frombuffer(env, np.uint8).astype(np.float64) / 2
        v[v > 127] = np.nan  # 255: zeros from the mic
        k = round((start - a) / ENV_MS)
        lo, hi = max(0, k), min(len(out), k + len(v))
        if lo < hi:
            out[lo:hi] = v[lo - k:hi - k]
    return out


def correlation(x: str, y: str, a: int, b: int) -> float | None:
    """The two devices' levels over [a, b) correlated (Pearson), at the best of the lags within MAX_LAG_S; None when
    under MIN_FRAMES of the window has both, or one is flat."""
    lag = MAX_LAG_S * 1000 // ENV_MS
    X, Y = levels(x, a, b), levels(y, a - lag * ENV_MS, b + lag * ENV_MS)
    nx = len(X)
    min_n = MIN_FRAMES * nx
    x_ok = ~np.isnan(X)
    y_ok = ~np.isnan(Y)
    best = None
    for k in range(2 * lag + 1):
        m = x_ok & y_ok[k:k + nx]
        cnt = int(m.sum())
        if cnt < min_n:
            continue
        xm, ym = X[m], Y[k:k + nx][m]
        if np.ptp(xm) == 0 or np.ptp(ym) == 0:
            continue
        dx = xm - xm.mean()
        dy = ym - ym.mean()
        den = float(np.dot(dx, dx) * np.dot(dy, dy))
        if den <= 0.0:
            continue
        r = float(np.dot(dx, dy) / np.sqrt(den))
        best = r if best is None else max(best, r)
    return best


def stood_by(device: str, start: str, end: str) -> list[str]:
    """Recorders other than device that stood by somewhere in [start, end] (iso) in the same place as device (their
    levels over WINDOW_S around that correlate R_TOGETHER: not one that stood by for a third device elsewhere): their audio of it is kept,
    to listen to."""
    a, b = (ms(dt.datetime.fromisoformat(x)) for x in (start, end))
    out = []
    for d in devices():
        if d != device and (rows := db.processed(d, a, b, "standby")):
            lo, hi = max(a, min(r[0] for r in rows)), min(b, max(r[1] for r in rows))
            mid, w = (lo + hi) // 2, WINDOW_S * 1000  # a short conversation: still WINDOW_S around it (as decide)
            if (r := correlation(device, d, min(lo, mid - w // 2), max(hi, mid + w // 2))) is not None and r >= R_TOGETHER:
                out.append(d)
    return out
