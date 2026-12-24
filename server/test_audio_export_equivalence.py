"""Equivalence tests comparing the optimized audio decode/cut/export path against a verbatim copy of the legacy
per-piece ffmpeg reference implementation.

The reference helpers below are intentionally self-contained and never call the optimized decode/samples/cut/louder
implementations under test.
"""
import datetime as dt
import functools
import io
import os
import struct
import subprocess
import tempfile
import wave

import numpy as np
import pytest
from starlette.testclient import TestClient

from alldayrec import audio
from alldayrec import core
from alldayrec import db
from alldayrec import gain
from alldayrec import routes_audio
from alldayrec import server
from alldayrec import squeeze
from alldayrec import store

SR = audio.SR
AAC_DELAY = 2112
AAC_FRAME = 1024
COLD_MS = 40
PREROLL = 8
QUIET = 32768 * 10 ** (-60 / 20)
DEHUM_MIN = 50
PLAY_GAIN_DB = audio.PLAY_GAIN_DB
BLOCK = 10 * (SR // 1000)
LIFT_PEAK = 0.89 * 32768

T0 = int(dt.datetime(2026, 10, 2, 10, 0, 0).timestamp() * 1000)


# ---------------------------------------------------------------------------
# Verbatim legacy reference implementation (per-piece ffmpeg, no shared code
# with the optimized decode / samples / cut / ogg / louder functions)
# ---------------------------------------------------------------------------

def _ref_packets(ogg_bytes: bytes) -> list[bytes]:
    out, cur, i = [], b"", 0
    while ogg_bytes[i:i + 4] == b"OggS" and i + 27 <= len(ogg_bytes):
        n = ogg_bytes[i + 26]
        j = i + 27 + n
        for size in ogg_bytes[i + 27:j]:
            cur += ogg_bytes[j:j + size]
            j += size
            if size < 255:
                out.append(cur)
                cur = b""
        i = j
    return out


def _ref_crc_table() -> list[int]:
    out = []
    for i in range(256):
        r = i << 24
        for _ in range(8):
            r = (r << 1) ^ 0x04C11DB7 if r & 0x80000000 else r << 1
        out.append(r & 0xFFFFFFFF)
    return out


_REF_CRC = _ref_crc_table()


def _ref_ogg(audio_packets: list[bytes], frame_ms: int = 10, pre_skip: int = 0, channels: int = 1) -> bytes:
    pages = []

    def page(packet: bytes, flags: int, granule: int):
        lace = bytes([255] * (len(packet) // 255) + [len(packet) % 255])
        p = bytearray(b"OggS\0" + bytes([flags]) + struct.pack("<qIII", granule, 1, len(pages), 0) + bytes([len(lace)]) + lace + packet)
        crc = 0
        for b in p:
            crc = (crc << 8 & 0xFFFFFFFF) ^ _REF_CRC[crc >> 24 ^ b]
        struct.pack_into("<I", p, 22, crc)
        pages.append(bytes(p))

    page(b"OpusHead" + struct.pack("<BBHIhB", 1, channels, pre_skip, SR, 0, 0), 2, 0)
    page(b"OpusTags" + bytes(8), 0, 0)
    for k, p in enumerate(audio_packets):
        page(p, 4 if k == len(audio_packets) - 1 else 0, (k + 1) * frame_ms * 48)
    return b"".join(pages)


def _ref_celt(packet: bytes) -> int:
    return {2: 10, 3: 20}.get(packet[0] >> 3 & 3, 0) if len(packet) > 0 and packet[0] >> 3 >= 16 and packet[0] & 3 == 0 else 0


def _ref_sliced(ps: list[bytes]) -> int:
    ms = _ref_celt(ps[2]) if len(ps) > 2 else 0
    return ms if ms and ps[0].startswith(b"OpusHead") and struct.unpack_from("<H", ps[0], 10)[0] == 0 else 0


def _ref_primed(prev: bytes, body: bytes) -> bytes:
    ps, prev_pkts = _ref_packets(body), _ref_packets(prev)[2:][-PREROLL:]
    ms = _ref_sliced(ps)
    if not ms or len(prev_pkts) < PREROLL or any(_ref_celt(p) != ms for p in prev_pkts):
        return body
    return _ref_ogg(prev_pkts + ps[2:], ms, PREROLL * ms * 48, ps[0][9])


def _ref_unpad(x: np.ndarray) -> np.ndarray:
    return x[AAC_DELAY:len(x) - AAC_FRAME // 2] if len(x) > AAC_DELAY + AAC_FRAME else x


def _ref_dehum(x: np.ndarray) -> np.ndarray:
    f = x[:len(x) // 160 * 160].reshape(-1, 160).astype(np.float64)
    quiet = np.sqrt((f * f).mean(1)) < QUIET
    if quiet.sum() < DEHUM_MIN:
        return x
    return np.clip(np.round(x - np.resize(f[quiet].mean(0), len(x))), -32768, 32767).astype(np.int16)


def _ref_warmed(x: np.ndarray) -> np.ndarray:
    k, r = COLD_MS * SR // 1000, 60 * SR // 1000
    y = x.astype(np.float32)
    y[:k] = 0
    y[k:k + r] *= np.linspace(0, 1, r, endpoint=False)[:len(y[k:k + r])]
    return np.round(y).astype(np.int16)


def _ref_louder(x: np.ndarray, db_val: float) -> np.ndarray:
    n = len(x) // BLOCK
    if n == 0 or db_val <= 0:
        return x
    peak = np.abs(x[:n * BLOCK].astype(np.float64).reshape(n, BLOCK)).max(1)
    peak = np.maximum(peak, np.maximum(np.r_[peak[1:], 0], np.r_[0, peak[:-1]]))
    g = np.clip(np.minimum(db_val, 20 * np.log10(LIFT_PEAK / np.maximum(peak, 1))), 0, None)
    if not g.any():
        return x
    ramp = np.interp(np.arange(len(x)), np.arange(n) * BLOCK + BLOCK / 2, 10 ** (g / 20))
    if x.dtype != np.int16:
        return x * ramp
    return np.clip(np.round(x * ramp), -32768, 32767).astype(np.int16)


def _ref_played(parts: list[tuple[float, np.ndarray]], device: str) -> np.ndarray:
    x = np.concatenate([y for _, y in parts])
    if device.startswith("LR-"):
        bare, i = np.zeros(len(x) + 2, bool), 1
        for s, y in parts:
            for a, b, g in gain.segments(device, s, len(y)):
                bare[i + a:i + b] = g is None
            i += len(y)
        edges = np.flatnonzero(np.diff(bare))
        for a, b in zip(edges[::2], edges[1::2]):
            x[a:b] = _ref_louder(x[a:b], PLAY_GAIN_DB)
    return gain.to16(x, device)


def _ref_read(p) -> bytes:
    return store.of(p["path"]).read(p["path"], p["pos"], p["size"])


def _ref_before(device: str, start_ms: int) -> bytes | None:
    p = db.conn().execute("SELECT * FROM pieces WHERE device = ? AND start_ms < ? ORDER BY start_ms DESC LIMIT 1",
                          (device, start_ms)).fetchone()
    if p is None or not p["path"].endswith(".ogg") or abs(p["start_ms"] + p["seconds"] * 1000 - start_ms) >= 10:
        return None
    return _ref_read(p)


@functools.lru_cache(maxsize=256)
def _ref_decode(body: bytes, aac: bool = False, n: int | None = None, prev: bytes | None = None,
                *, opus_decoder: str | None = None) -> np.ndarray | None:
    if prev is not None:
        body = _ref_primed(prev, body)
    dec_args = ["-c:a", opus_decoder] if opus_decoder else []
    run = lambda args, data: subprocess.run(
        ["ffmpeg", "-nostdin", "-v", "error", "-threads", "1", *dec_args, *args, "-f", "s16le", "-ac", "1", "-ar", str(SR), "pipe:1"],
        input=data, capture_output=True,
    )

    def from_file(*args):
        with tempfile.NamedTemporaryFile() as f:
            f.write(body)
            f.flush()
            return run([*args, "-i", f.name], None)

    out = from_file("-f", "mov") if body[4:8] == b"ftyp" else run(["-i", "pipe:0"], body)
    if out.returncode or len(out.stdout) < 2:
        out = from_file()
    if out.returncode or len(out.stdout) < 2:
        return None
    x = np.frombuffer(out.stdout[:len(out.stdout) // 2 * 2], np.int16)
    if aac and n:
        return x[AAC_DELAY:AAC_DELAY + n]
    return _ref_unpad(x) if aac else x


def _ref_samples(p) -> np.ndarray | None:
    body, is_ogg = _ref_read(p), p["path"].endswith(".ogg")
    prev = _ref_before(p["device"], p["start_ms"]) if is_ogg else None
    x = _ref_decode(body, aac=p["path"].endswith(".aac"), n=p["n"], prev=prev)
    if x is not None and audio.DEHUM and is_ogg and _ref_celt((_ref_packets(body)[2:] or [b""])[0]) == 10:
        x = _ref_dehum(x)
    if (x is not None and is_ogg and prev is None and _ref_sliced(_ref_packets(body))
            and db.conn().execute("SELECT 1 FROM cold_starts WHERE device = ? AND start_ms = ?", (p["device"], p["start_ms"])).fetchone()):
        x = _ref_warmed(x)
    return x if x is None else gain.apply(x, p["device"], p["start_ms"])


def _ref_fresh(p, end: float) -> tuple[float, np.ndarray] | None:
    if p["start_ms"] + p["seconds"] * 1000 <= end:
        return None
    x = _ref_samples(p)
    k = max(0, round((end - p["start_ms"]) * SR / 1000))
    return None if x is None or k >= len(x) else (p["start_ms"] + k * 1000 / SR, x[k:])


def _ref_wav(x: np.ndarray) -> bytes:
    out = io.BytesIO()
    with wave.open(out, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(gain.to16(x).tobytes())
    return out.getvalue()


def _ref_cut(a: dt.datetime, b: dt.datetime, fmt: str, device: str | None = None) -> bytes | np.ndarray | None:
    a_ms, b_ms = int(a.timestamp() * 1000), int(b.timestamp() * 1000)
    pieces = db.conn().execute(
        "SELECT * FROM pieces WHERE start_ms <= ? AND start_ms + seconds * 1000 >= ? AND (? IS NULL OR device = ?) ORDER BY start_ms",
        (b_ms, a_ms, device, device)).fetchall()
    at, need = a_ms - 200, int(((b - a).total_seconds() + 0.4) * SR)
    parts, end = [], {}
    for p in pieces:
        if round((p["start_ms"] - at) * SR / 1000) >= need:
            break
        previous = end.get(p["device"], 0.0)
        if p["start_ms"] + p["seconds"] * 1000 <= previous:
            continue
        got = _ref_fresh(p, previous)
        if got is None:
            continue
        start, x = got
        count = len(x)
        end[p["device"]] = start + count * 1000 / SR
        off = round((start - at) * SR / 1000)
        lo, hi = max(0, -off), min(count, need - off)
        if lo >= hi:
            continue
        x = x[lo:hi]
        if len(x):
            parts.append((off + lo, x, p["device"]))
    if not parts:
        return None
    many = len({d for _, _, d in parts}) > 1
    play = many and fmt == "wav"
    x, free = np.zeros(need, np.int16 if play else np.result_type(*(y for _, y, _ in parts))), np.ones(need, bool)
    for i, y, d in parts:
        y = _ref_played([(at + i * 1000 / SR, y)], d) if play else y
        f = free[i:i + len(y)]
        x[i:i + len(y)][f] = y[f]
        free[i:i + len(y)] = False
    if fmt == "pcm":
        return x
    if fmt == "s16le":
        return gain.to16(x, parts[0][2] if not many else None).tobytes()
    return _ref_wav(x if many else _ref_played([(at, x)], parts[0][2]))


# ---------------------------------------------------------------------------
# Synthetic signal & encoding helpers
# ---------------------------------------------------------------------------

def _pcm_from_wav(wav_bytes: bytes) -> np.ndarray:
    with wave.open(io.BytesIO(wav_bytes)) as w:
        return np.frombuffer(w.readframes(w.getnframes()), np.int16)


def _synth_signal(rng: np.random.Generator, seconds: float, *, quiet_head_s: float = 0.0,
                  hum_db: float | None = None, hum_phase: float = 1.0, speech_db: float = -24.0) -> np.ndarray:
    n = round(seconds * SR)
    t = np.arange(n, dtype=np.float64) / SR
    # Quiet floor at -74 dBFS (well below -60 dBFS QUIET threshold)
    sig = rng.standard_normal(n) * 32768 * 10 ** (-74 / 20)
    q_end = round(quiet_head_s * SR)
    if q_end < n:
        tt = t[q_end:]
        f0 = rng.uniform(130.0, 220.0)
        f1 = rng.uniform(160.0, 280.0)
        freq = f0 + (f1 - f0) * (tt - tt[0]) / max(seconds - quiet_head_s, 0.1)
        ph = 2 * np.pi * np.cumsum(freq) / SR
        v = sum(np.sin(k * ph + rng.uniform(0, 2 * np.pi)) / (k ** 0.9) for k in range(1, 10))
        v *= 32768 * 10 ** (speech_db / 20) / max(np.sqrt(np.mean(v ** 2)), 1e-6)
        sig[q_end:] += v
    if hum_db is not None:
        ht = np.arange(160) / SR
        hum = 32768 * np.sqrt(2) * (10 ** (hum_db / 20) * np.sin(2 * np.pi * 100 * ht + hum_phase)
                                    + 10 ** ((hum_db - 8) / 20) * np.sin(2 * np.pi * 200 * ht + hum_phase * 1.7))
        sig += np.resize(hum, n)
    return np.clip(np.round(sig), -32768, 32767).astype(np.int16)


def _encode_opus_pkts(pcm: np.ndarray, *opts: str) -> list[bytes]:
    ogg_b = subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "s16le", "-ar", str(SR), "-ac", "1", "-i", "pipe:0",
         "-c:a", "libopus", *opts, "-f", "ogg", "pipe:1"],
        input=pcm.tobytes(), capture_output=True, check=True,
    ).stdout
    return _ref_packets(ogg_b)[2:]


def _encode_aac(pcm: np.ndarray) -> bytes:
    return subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "s16le", "-ar", str(SR), "-ac", "1", "-i", "pipe:0",
         "-af", "adelay=1088S", "-c:a", "aac", "-b:a", "24k", "-f", "adts", "pipe:1"],
        input=pcm.tobytes(), capture_output=True, check=True,
    ).stdout


def _assert_equiv(actual: np.ndarray, expected: np.ndarray, *, exact: bool = False, err_db_limit: float = -60.0,
                  label: str = ""):
    assert actual.shape == expected.shape, f"{label}: shape {actual.shape} != {expected.shape}"
    assert actual.dtype == expected.dtype, f"{label}: dtype {actual.dtype} != {expected.dtype}"
    if exact:
        assert np.array_equal(actual, expected), f"{label}: max_abs={np.abs(actual.astype(np.int64) - expected).max()}"
        return
    a = actual.astype(np.float64)
    e = expected.astype(np.float64)
    diff = a - e
    max_abs = float(np.max(np.abs(diff))) if len(diff) else 0.0
    sig_e = float(np.mean(e * e)) if len(e) else 0.0
    err_e = float(np.mean(diff * diff)) if len(diff) else 0.0
    if sig_e == 0.0:
        assert max_abs == 0.0, f"{label}: expected silence, got max_abs={max_abs}"
        return
    rel_db = 10 * np.log10(max(err_e, 1e-20) / sig_e)
    assert rel_db < err_db_limit, f"{label}: error energy {rel_db:.2f} dB >= {err_db_limit} dB (max_abs={max_abs})"


def _save_piece(device: str, start_ms: int, body: bytes, ext: str, n: int | None = None):
    ct = {"ogg": "audio/ogg", "aac": "audio/aac"}[ext]
    assert audio.save(device, start_ms, body, ct, n=n) is not None


# ---------------------------------------------------------------------------
# Randomized equivalence tests (20 seeds in repo; set EQUIV_SEEDS=200 locally)
# ---------------------------------------------------------------------------

N_SEEDS = int(os.environ.get("EQUIV_SEEDS", "20"))


@pytest.mark.parametrize("seed", range(N_SEEDS))
def test_randomized_equivalence(tmp_path, monkeypatch, seed):
    """Randomized synthetic suite comparing optimized cut()/window()/export against verbatim legacy ffmpeg reference.

    Each seed covers:
    - Recorder (LR-*) CELT 10ms: contiguous primed join, per-piece dehum (distinct hum phase/quiet vs loud piece),
      gap (silence), and cold_starts (warmed).
    - Phone SILK 20ms Ogg Opus.
    - ADTS AAC with exact n and without n (unpad).
    - Cross-window straddling pieces via multi-window export with bounded cache.
    - Two overlapping devices (device=None: first device wins).
    - Calibration offsets (with and without gain.put, including mid-window since_ms).
    """
    rng = np.random.default_rng(seed + 1000)
    t = db.open_db(tmp_path / f"s{seed}.db")
    monkeypatch.setattr(core, "TENANTS", [t])

    rec_dev = f"LR-EQ-{seed}"
    ph_dev = f"PH-EQ-{seed}"
    aac_dev = f"AAC-EQ-{seed}"

    # 1. Recorder CELT 10ms stream (6s total):
    #    Piece 0 (0..2s): 0.9s quiet + hum phase A + speech -> dehum applies
    #    Piece 1 (2..4s): contiguous! speech throughout (<DEHUM_MIN quiet frames) + hum phase B -> primed, NO dehum!
    #    Gap (4..5.5s): 1.5s silence
    #    Piece 2 (5.5..7.5s): after gap, marked in cold_starts -> warmed applies!
    hum_db = rng.uniform(-76.0, -70.0)
    p0_pcm = _synth_signal(rng, 2.0, quiet_head_s=0.9, hum_db=hum_db, hum_phase=rng.uniform(0, 6.28))
    p1_pcm = _synth_signal(rng, 2.0, quiet_head_s=0.0, hum_db=hum_db, hum_phase=rng.uniform(0, 6.28), speech_db=-22.0)
    p2_pcm = _synth_signal(rng, 2.0, quiet_head_s=0.8, hum_db=hum_db, hum_phase=rng.uniform(0, 6.28))
    rec_pkts = _encode_opus_pkts(np.concatenate([p0_pcm, p1_pcm, p2_pcm]),
                                 "-application", "lowdelay", "-frame_duration", "10", "-b:a", "32k")
    _save_piece(rec_dev, T0 + 0, _ref_ogg(rec_pkts[:200], 10, 0, 1), "ogg")
    _save_piece(rec_dev, T0 + 2000, _ref_ogg(rec_pkts[200:400], 10, 0, 1), "ogg")
    _save_piece(rec_dev, T0 + 5500, _ref_ogg(rec_pkts[400:600], 10, 0, 1), "ogg")
    with db.tx() as c:
        c.execute("INSERT OR IGNORE INTO cold_starts (device, start_ms) VALUES (?, ?)", (rec_dev, T0 + 5500))

    # 2. Second recorder/CELT device overlapping the first recorder's gap and second half (3.0..5.0s: overlaps rec at
    #    3..4s, fills gap 4..5s) for strict sample-by-sample overlap equivalence against verbatim native ffmpeg; plus a
    #    Phone SILK 20ms device tested separately below (native ffmpeg's opusdec vs reference libopus have a 2-sample
    #    @48kHz = 42 us SILK-to-48kHz resampler group-delay difference, so SILK is checked both against native ffmpeg
    #    for exact length/level/correlation and against ffmpeg -c:a libopus for <-60 dB sample equivalence).
    ov_dev = f"OV-EQ-{seed}"
    ov_pcm = _synth_signal(rng, 2.0, quiet_head_s=0.2, speech_db=-20.0)
    ov_pkts = _encode_opus_pkts(ov_pcm, "-application", "lowdelay", "-frame_duration", "10", "-b:a", "32k")
    _save_piece(ov_dev, T0 + 3000, _ref_ogg(ov_pkts[:200], 10, 0, 1), "ogg")

    ph_pcm = _synth_signal(rng, 2.0, quiet_head_s=0.2, speech_db=-20.0)
    ph_pkts = _encode_opus_pkts(ph_pcm, "-application", "voip", "-frame_duration", "20", "-b:a", "16k")
    ph_body = _ref_ogg(ph_pkts[:100], 20, 312, 1)
    _save_piece(ph_dev, T0 + 10_000, ph_body, "ogg")

    # 3. AAC pieces: piece A with exact n (not whole AAC frames), piece B without n (unpad), placed after rec so
    #    device=None ordering at T0+0 is unambiguous.
    aac_n = int(rng.integers(18000, 26000))
    aac_a_pcm = _synth_signal(rng, aac_n / SR, quiet_head_s=0.1, speech_db=-20.0)
    aac_b_pcm = _synth_signal(rng, 1.8, quiet_head_s=0.1, speech_db=-20.0)
    _save_piece(aac_dev, T0 + 20_000, _encode_aac(aac_a_pcm), "aac", n=aac_n)
    _save_piece(aac_dev, T0 + 22_500, _encode_aac(aac_b_pcm), "aac", n=None)

    # Optional calibration offset (even seeds: no offset; odd seeds: offset starting mid-conversation)
    if seed % 2 == 1:
        with db.tx():
            gain.put(rec_dev, T0 + 3000, float(rng.uniform(-4.0, 8.0)))
            gain.put(aac_dev, 0, float(rng.uniform(-3.0, 6.0)))

    at = lambda ms: dt.datetime.fromtimestamp(ms / 1000)

    # A. Direct cut() checks across formats (pcm, s16le, wav) on recorder (CELT 10ms, primed, dehum, gap, cold_starts)
    a_t, b_t = at(T0 + 200), at(T0 + 7200)
    for fmt in ("pcm", "s16le", "wav"):
        got = audio.cut(a_t, b_t, fmt, rec_dev)
        ref = _ref_cut(a_t, b_t, fmt, rec_dev)
        if fmt == "wav":
            _assert_equiv(_pcm_from_wav(got), _pcm_from_wav(ref), label=f"seed={seed} rec {fmt}")
        elif fmt == "s16le":
            _assert_equiv(np.frombuffer(got, np.int16), np.frombuffer(ref, np.int16), label=f"seed={seed} rec {fmt}")
        else:
            _assert_equiv(got, ref, label=f"seed={seed} rec {fmt}")

    # B. AAC cut() (with n and without n): must be bit-exact (max_abs == 0)!
    for fmt in ("s16le", "wav"):
        got = audio.cut(at(T0 + 20_200), at(T0 + 24_600), fmt, aac_dev)
        ref = _ref_cut(at(T0 + 20_200), at(T0 + 24_600), fmt, aac_dev)
        if fmt == "wav":
            _assert_equiv(_pcm_from_wav(got), _pcm_from_wav(ref), exact=True, label=f"seed={seed} aac {fmt}")
        else:
            _assert_equiv(np.frombuffer(got, np.int16), np.frombuffer(ref, np.int16), exact=True, label=f"seed={seed} aac {fmt}")

    # C. Overlapping two devices (device=None): first device wins where they overlap, gap filled by second device
    for fmt in ("s16le", "wav"):
        got = audio.cut(at(T0 + 200), at(T0 + 6800), fmt, None)
        ref = _ref_cut(at(T0 + 200), at(T0 + 6800), fmt, None)
        if fmt == "wav":
            _assert_equiv(_pcm_from_wav(got), _pcm_from_wav(ref), label=f"seed={seed} overlap {fmt}")
        else:
            _assert_equiv(np.frombuffer(got, np.int16), np.frombuffer(ref, np.int16), label=f"seed={seed} overlap {fmt}")

    # C2. Phone SILK 20ms: when libopus is active, verify strict sample equivalence (<-60 dB) vs ffmpeg -c:a libopus
    #     and exact length/RMS/correlation vs verbatim ffmpeg native opus (accounting for the 2-sample@48kHz SILK
    #     resampler group-delay difference). When libopus is unavailable (_LIBOPUS is None), verify bit-exact match
    #     with the ffmpeg native opus fallback.
    ph_got = audio.decode(ph_body)
    ph_ref_nat = _ref_decode(ph_body)
    if audio._LIBOPUS is None:
        _assert_equiv(ph_got, ph_ref_nat, exact=True, label=f"seed={seed} silk fallback")
    else:
        ph_ref_lib = _ref_decode(ph_body, opus_decoder="libopus")
        _assert_equiv(ph_got, ph_ref_lib, err_db_limit=-60.0, label=f"seed={seed} silk vs libopus")
        assert ph_got.shape == ph_ref_nat.shape
        rms_got = float(np.sqrt(np.mean(ph_got.astype(np.float64) ** 2)))
        rms_nat = float(np.sqrt(np.mean(ph_ref_nat.astype(np.float64) ** 2)))
        assert abs(20 * np.log10(rms_got / rms_nat)) < 0.2, f"seed={seed}: SILK RMS drift"
        # Best lag within +-1 sample at 16 kHz (42 us = 0.67 samples) has correlation > 0.995
        corr = max(float(np.corrcoef(ph_got[1:-1], ph_ref_nat[1 + lag:len(ph_ref_nat) - 1 + lag])[0, 1]) for lag in (-1, 0, 1))
        assert corr > 0.995, f"seed={seed}: SILK corr={corr:.5f}"

    # D. Multi-window conversation export across straddling piece boundaries (randomized window size 2.3..3.5s)
    win_ms = int(rng.integers(2300, 3500))
    monkeypatch.setattr(routes_audio, "WINDOW_MS", win_ms)
    exp_a, exp_b = T0, T0 + 7800
    a_iso = at(exp_a).isoformat(timespec="milliseconds")
    b_iso = at(exp_b).isoformat(timespec="milliseconds")
    with db.tx() as c:
        db.insert_conversation(c, dict(id=f"c-{seed}", start=a_iso, end=b_iso,
                                       participants=["me"], speech_s=6, sentences=1, device=rec_dev))
    # Verify cross-window straddling pieces are not decoded twice
    decoded_keys = []
    orig_samples = audio.samples
    monkeypatch.setattr(audio, "samples", lambda p: decoded_keys.append((p["device"], p["start_ms"])) or orig_samples(p))
    r = TestClient(server.app).get(f"/api/conversation/c-{seed}/audio", params={"fmt": "wav"})
    assert r.status_code == 200
    got_wav = _pcm_from_wav(r.content)
    expected_len = (exp_b - exp_a) * SR // 1000
    assert len(got_wav) == expected_len, f"seed={seed}: export length {len(got_wav)} != {expected_len}"
    assert len(decoded_keys) == len(set(decoded_keys)), f"seed={seed}: duplicate cross-window decodes: {decoded_keys}"

    # Build reference multi-window export using verbatim _ref_cut, and also compare fmt="played_s16le" directly
    ref_chunks = []
    ps16_chunks = []
    ps16_cache = {}
    for wt in range(exp_a, exp_b, win_ms):
        wms = min(win_ms, exp_b - wt)
        wn = wms * SR // 1000
        wa = at(wt + 200)
        wb = wa + dt.timedelta(milliseconds=wms)
        rw = _ref_cut(wa, wb, "wav", rec_dev)
        ref_chunks.append(np.zeros(wn, np.int16) if rw is None else _pcm_from_wav(rw)[:wn])
        gw = audio.cut(wa, wb, "played_s16le", rec_dev, cache=ps16_cache)
        ps16_chunks.append(np.zeros(wn, np.int16) if gw is None else np.frombuffer(gw[:2 * wn], np.int16))
    ref_wav = np.concatenate(ref_chunks)
    got_ps16 = np.concatenate(ps16_chunks)
    _assert_equiv(got_wav, ref_wav, label=f"seed={seed} export wav (win={win_ms}ms)")
    _assert_equiv(got_ps16, ref_wav, label=f"seed={seed} played_s16le (win={win_ms}ms)")


def test_bean_stereo_and_crc_equivalence(tmp_path):
    """Feishu bean stereo 20ms CELT (primed) and fast Ogg CRC-32 match legacy reference."""
    db.open_db(tmp_path / "bean.db")
    bean_ogg = subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "anoisesrc=d=4:c=pink:r=16000:a=0.05:seed=5",
         "-ac", "2", "-c:a", "libopus", "-application", "audio", "-frame_duration", "20",
         "-b:a", "64k", "-vbr", "off", "-f", "ogg", "pipe:1"],
        capture_output=True, check=True,
    ).stdout
    pkts = _ref_packets(bean_ogg)[2:]
    # Fast audio.ogg() must be byte-for-byte identical to legacy _ref_ogg()!
    a_new, a_ref = audio.ogg(pkts[:100], 20, 0, 2), _ref_ogg(pkts[:100], 20, 0, 2)
    b_new, b_ref = audio.ogg(pkts[100:200], 20, 0, 2), _ref_ogg(pkts[100:200], 20, 0, 2)
    assert a_new == a_ref and b_new == b_ref, "fast Ogg CRC must be byte-identical to legacy Ogg"

    _save_piece("BEAN-EQ", T0, a_new, "ogg")
    _save_piece("BEAN-EQ", T0 + 2000, b_new, "ogg")
    at = lambda ms: dt.datetime.fromtimestamp(ms / 1000)
    got = np.frombuffer(audio.cut(at(T0 + 200), at(T0 + 3800), "s16le", "BEAN-EQ"), np.int16)
    ref = np.frombuffer(_ref_cut(at(T0 + 200), at(T0 + 3800), "s16le", "BEAN-EQ"), np.int16)
    _assert_equiv(got, ref, err_db_limit=-60.0, label="bean stereo primed")


def test_per_piece_dehum_vs_whole_window_sensitivity(tmp_path):
    """Two contiguous recorder pieces with opposite hum phases: per-piece dehum removes both hums cleanly,
    whereas computing one hum waveform over the whole window would cancel them out and fail."""
    db.open_db(tmp_path / "dehum_sens.db")
    rng = np.random.default_rng(77)
    p0 = _synth_signal(rng, 2.0, quiet_head_s=2.0, hum_db=-68.0, hum_phase=0.0)
    p1 = _synth_signal(rng, 2.0, quiet_head_s=2.0, hum_db=-68.0, hum_phase=np.pi)  # opposite phase!
    pkts = _encode_opus_pkts(np.concatenate([p0, p1]), "-application", "lowdelay", "-frame_duration", "10", "-b:a", "32k")
    _save_piece("LR-DEHUM", T0, audio.ogg(pkts[:200], 10, 0, 1), "ogg")
    _save_piece("LR-DEHUM", T0 + 2000, audio.ogg(pkts[200:400], 10, 0, 1), "ogg")
    at = lambda ms: dt.datetime.fromtimestamp(ms / 1000)
    got = np.frombuffer(audio.cut(at(T0 + 200), at(T0 + 3800), "s16le", "LR-DEHUM"), np.int16)
    ref = np.frombuffer(_ref_cut(at(T0 + 200), at(T0 + 3800), "s16le", "LR-DEHUM"), np.int16)
    _assert_equiv(got, ref, err_db_limit=-60.0, label="opposite-phase per-piece dehum")
    # Also verify hum was actually removed in each piece (not cancelled by whole-window averaging)
    def periodic_rms(v):
        f = v[:len(v) // 160 * 160].reshape(-1, 160).astype(np.float64).mean(0)
        return 10 * np.log10(np.mean(f * f) / 32768 ** 2 + 1e-20)
    assert periodic_rms(got[:2 * SR]) < -85.0 and periodic_rms(got[2 * SR:]) < -85.0


def test_louder_float32_fast_path_exact(tmp_path):
    """squeeze.louder() with float32 input hitting the uniform-gain fast path promotes to float64 and matches the
    legacy reference sample-for-sample, including after gain.to16() and inside mixed-offset audio.played()."""
    db.open_db(tmp_path / "louder_f32.db")
    rng = np.random.default_rng(2026)
    # Quiet float32 signal where every 10 ms block gets the exact uniform 12 dB gain (fast path)
    x = (rng.standard_normal(SR * 2) * 500.0).astype(np.float32)
    got = squeeze.louder(x, PLAY_GAIN_DB)
    ref = _ref_louder(x, PLAY_GAIN_DB)
    assert got.dtype == np.float64, f"expected float64, got {got.dtype}"
    assert np.array_equal(got, ref), f"float32 fast path drifted: max_abs={np.abs(got - ref).max()}"
    assert np.array_equal(gain.to16(got), gain.to16(ref)), "to16 mismatch on float32 fast path"

    # Mixed calibration offset on a recorder: bare first half runs squeeze.louder() on a float32 slice inside played()
    dev = "LR-F32-MIX"
    with db.tx():
        gain.put(dev, T0 + 1000, 3.0)
    parts = [(float(T0), x[:SR]), (float(T0 + 1000), x[SR:])]
    assert np.array_equal(audio.played(parts, dev), _ref_played(parts, dev))


def test_ogg_corrupted_crc_fallback(tmp_path):
    """Corrupted Ogg page CRC must fall back to ffmpeg so upload rejection (bad first page) and tail truncation
    (bad last page) match legacy behavior identically."""
    db.open_db(tmp_path / "bad_crc.db")
    rng = np.random.default_rng(55)
    pcm = _synth_signal(rng, 2.0, quiet_head_s=0.2, speech_db=-22.0)
    pkts = _encode_opus_pkts(pcm, "-application", "voip", "-frame_duration", "20", "-b:a", "16k")
    good = audio.ogg(pkts[:100], 20, 312, 1)
    assert audio._ogg_opus_parse(good) is not None

    # 1. Corrupt first page CRC (page 0 carries OpusHead): ffmpeg rejects it -> decode() returns None, save() rejects
    bad_first = bytearray(good)
    bad_first[22] ^= 0xFF
    bad_first = bytes(bad_first)
    assert audio._ogg_opus_parse(bad_first) is None
    assert _ref_decode(bad_first) is None
    assert audio.decode(bad_first) is None
    assert audio.save("PH-BADCRC", T0, bad_first, "audio/ogg") is None

    # 2. Corrupt last page payload/CRC: ffmpeg drops the last 20 ms page -> decode() matches _ref_decode() bit-exact
    last_page = good.rindex(b"OggS")
    bad_last = bytearray(good)
    bad_last[last_page + 22] ^= 0xFF
    bad_last = bytes(bad_last)
    assert audio._ogg_opus_parse(bad_last) is None
    ref_last = _ref_decode(bad_last)
    got_last = audio.decode(bad_last)
    assert ref_last is not None and got_last is not None
    assert len(got_last) < len(audio.decode(good)), "corrupted last page must be dropped"
    _assert_equiv(got_last, ref_last, exact=True, label="bad last page CRC fallback")


def test_fallback_without_libopus(tmp_path, monkeypatch):
    """When libopus is unavailable (_LIBOPUS is None), decode()/cut()/export fall back cleanly to ffmpeg and match
    the legacy reference bit-for-bit across recorder CELT, phone SILK, stereo Bean, and AAC."""
    t = db.open_db(tmp_path / "no_libopus.db")
    monkeypatch.setattr(core, "TENANTS", [t])
    monkeypatch.setattr(audio, "_LIBOPUS", None)

    rng = np.random.default_rng(314)
    rec_pcm = np.concatenate([
        _synth_signal(rng, 2.0, quiet_head_s=0.9, hum_db=-72.0, hum_phase=0.5),
        _synth_signal(rng, 2.0, quiet_head_s=0.0, hum_db=-72.0, hum_phase=2.0),
        _synth_signal(rng, 2.0, quiet_head_s=0.8, hum_db=-72.0, hum_phase=1.0),
    ])
    rec_pkts = _encode_opus_pkts(rec_pcm, "-application", "lowdelay", "-frame_duration", "10", "-b:a", "32k")
    _save_piece("LR-FB", T0, audio.ogg(rec_pkts[:200], 10, 0, 1), "ogg")
    _save_piece("LR-FB", T0 + 2000, audio.ogg(rec_pkts[200:400], 10, 0, 1), "ogg")
    _save_piece("LR-FB", T0 + 5000, audio.ogg(rec_pkts[400:600], 10, 0, 1), "ogg")
    with db.tx() as c:
        c.execute("INSERT OR IGNORE INTO cold_starts (device, start_ms) VALUES (?, ?)", ("LR-FB", T0 + 5000))

    ph_pkts = _encode_opus_pkts(_synth_signal(rng, 2.0, speech_db=-22.0), "-application", "voip", "-frame_duration", "20", "-b:a", "16k")
    _save_piece("PH-FB", T0, audio.ogg(ph_pkts[:100], 20, 312, 1), "ogg")

    aac_pcm = _synth_signal(rng, 1.5, speech_db=-20.0)
    _save_piece("AAC-FB", T0, _encode_aac(aac_pcm), "aac", n=len(aac_pcm))

    at = lambda ms: dt.datetime.fromtimestamp(ms / 1000)
    for dev, end_ms in (("LR-FB", 6800), ("PH-FB", 1800), ("AAC-FB", 1400)):
        for fmt in ("s16le", "wav"):
            got = audio.cut(at(T0 + 200), at(T0 + end_ms), fmt, dev)
            ref = _ref_cut(at(T0 + 200), at(T0 + end_ms), fmt, dev)
            if fmt == "wav":
                _assert_equiv(_pcm_from_wav(got), _pcm_from_wav(ref), exact=True, label=f"fallback {dev} {fmt}")
            else:
                _assert_equiv(np.frombuffer(got, np.int16), np.frombuffer(ref, np.int16), exact=True, label=f"fallback {dev} {fmt}")
        got_ps16 = audio.cut(at(T0 + 200), at(T0 + end_ms), "played_s16le", dev)
        ref_wav = _pcm_from_wav(_ref_cut(at(T0 + 200), at(T0 + end_ms), "wav", dev))
        _assert_equiv(np.frombuffer(got_ps16, np.int16), ref_wav, exact=True, label=f"fallback {dev} played_s16le")


def test_ds48_to_16_boundary_samples():
    """_ds48_to_16 must match ffmpeg libswresample to <= 1 LSB on the first 50 samples, last 50 samples,
    and full array across lengths mod 3 (catches off-by-one boundary reflection regressions)."""
    rng = np.random.default_rng(999)
    for n48 in (4800, 4801, 4802, 24000):
        # Loud broadband signal right up to sample 0 and sample n48-1 so edge padding errors cannot hide
        pcm48 = (rng.standard_normal(n48) * 0.25).astype(np.float32)
        ref = np.frombuffer(subprocess.run(
            ["ffmpeg", "-nostdin", "-v", "error", "-f", "f32le", "-ar", "48000", "-ac", "1", "-i", "pipe:0",
             "-f", "s16le", "-ar", "16000", "-ac", "1", "pipe:1"],
            input=pcm48.tobytes(), capture_output=True, check=True,
        ).stdout, np.int16)
        got = audio._ds48_to_16(pcm48)
        assert len(got) == len(ref), f"n48={n48}: len {len(got)} != {len(ref)}"
        diff = np.abs(got.astype(np.int32) - ref.astype(np.int32))
        assert diff[:50].max() <= 1, f"n48={n48}: head50 max_abs={diff[:50].max()} ({diff[:10]})"
        assert diff[-50:].max() <= 1, f"n48={n48}: tail50 max_abs={diff[-50:].max()} ({diff[-10:]})"
        assert diff.max() <= 1, f"n48={n48}: full max_abs={diff.max()}"


def test_export_cache_eviction(tmp_path, monkeypatch):
    """Per-export cache in cut() must evict stale pieces after every window so memory stays bounded regardless
    of conversation length, while still decoding boundary-straddling pieces only once."""
    db.open_db(tmp_path / "cache_evict.db")
    rng = np.random.default_rng(404)
    # 12 contiguous 2 s pieces (0..24 s) + 1 overlapping 3 s piece at 5 s
    pkts = _encode_opus_pkts(_synth_signal(rng, 24.0, speech_db=-25.0), "-application", "lowdelay", "-frame_duration", "10", "-b:a", "32k")
    for k in range(12):
        _save_piece("LR-CACHE", T0 + k * 2000, audio.ogg(pkts[k * 200:(k + 1) * 200], 10, 0, 1), "ogg")
    _save_piece("LR-CACHE", T0 + 5000, audio.ogg(pkts[500:800], 10, 0, 1), "ogg")

    decoded = []
    orig_samples = audio.samples
    monkeypatch.setattr(audio, "samples", lambda p: decoded.append((p["device"], p["start_ms"])) or orig_samples(p))

    at = lambda ms: dt.datetime.fromtimestamp(ms / 1000)
    cache = {}
    win_ms = 3000
    for w_idx in range(8):
        wt = T0 + w_idx * win_ms
        wa = at(wt + 200)
        wb = wa + dt.timedelta(milliseconds=win_ms)
        cut_end_ms = wt + win_ms + 400
        out = audio.cut(wa, wb, "played_s16le", "LR-CACHE", cache=cache)
        assert out is not None
        pieces_cache = cache["pieces"]
        # Bounded: never accumulates pieces from past windows (at most the straddling piece(s) at the right edge)
        assert len(pieces_cache) <= 2, f"window {w_idx}: cache not evicted ({len(pieces_cache)} entries: {list(pieces_cache)})"
        for (_, p_start), arr in pieces_cache.items():
            assert arr is not None and p_start + len(arr) * 1000 / SR > cut_end_ms - 500, (
                f"window {w_idx}: stale piece {(p_start - T0)}ms still in cache at cut_end={(cut_end_ms - T0)}ms"
            )
    assert len(decoded) == len(set(decoded)), f"duplicate cross-window decodes: {decoded}"


def test_wav_decode_fast_path_and_fallback():
    """In-process _wav_decode matches ffmpeg bit-for-bit on 16 kHz mono 16-bit PCM WAV, and falls back to ffmpeg on
    non-standard sample rate/channels or truncated/malformed WAV."""
    rng = np.random.default_rng(123)
    x = rng.integers(-32768, 32768, size=SR + 37, dtype=np.int16)
    body = audio.wav(x)
    fast = audio._wav_decode(body)
    assert fast is not None and np.array_equal(fast, x)
    assert np.array_equal(audio.decode(body), _ref_decode(body))

    # Truncated header/payload: fast path declines, ffmpeg rejects
    assert audio._wav_decode(body[:20]) is None and audio.decode(body[:20]) is None
    assert audio._wav_decode(body[:44]) is None and audio.decode(body[:44]) is None
    assert audio._wav_decode(body[:-100]) is None

    # Stereo 16 kHz WAV: fast path declines, ffmpeg downmixes to mono identically to reference
    stereo = io.BytesIO()
    with wave.open(stereo, "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(rng.integers(-10000, 10000, size=SR * 2, dtype=np.int16).tobytes())
    sb = stereo.getvalue()
    assert audio._wav_decode(sb) is None
    assert np.array_equal(audio.decode(sb), _ref_decode(sb))

    # 48 kHz mono WAV: fast path declines, ffmpeg resamples identically to reference
    hi = io.BytesIO()
    with wave.open(hi, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(48000)
        w.writeframes(rng.integers(-10000, 10000, size=48000, dtype=np.int16).tobytes())
    hb = hi.getvalue()
    assert audio._wav_decode(hb) is None
    assert np.array_equal(audio.decode(hb), _ref_decode(hb))

    # Multi-data-chunk WAV: fast path declines so ffmpeg decodes both chunks identically to reference
    a = rng.integers(-10000, 10000, size=1600, dtype=np.int16)
    b = rng.integers(-10000, 10000, size=1600, dtype=np.int16)
    two = bytearray(audio.wav(a)) + b"data" + struct.pack("<I", len(b.tobytes())) + b.tobytes()
    struct.pack_into("<I", two, 4, len(two) - 8)
    two_b = bytes(two)
    assert audio._wav_decode(two_b) is None
    got_two = audio.decode(two_b)
    ref_two = _ref_decode(two_b)
    assert got_two is not None and ref_two is not None and len(got_two) == len(a) + len(b)
    assert np.array_equal(got_two, ref_two)

    # Trailing non-audio metadata chunk (JUNK): fast path still handles single-data WAV cleanly
    with_junk = bytearray(audio.wav(a)) + b"JUNK" + struct.pack("<I", 4) + b"\x00\x00\x00\x00"
    struct.pack_into("<I", with_junk, 4, len(with_junk) - 8)
    with_junk_b = bytes(with_junk)
    fast_junk = audio._wav_decode(with_junk_b)
    assert fast_junk is not None and np.array_equal(fast_junk, a)
    assert np.array_equal(audio.decode(with_junk_b), _ref_decode(with_junk_b))
