"""The audio store: what clients upload goes in, one endless time-stamped stream of 16 kHz mono samples comes out.

Only this module knows how audio is kept (each uploaded piece appended unchanged to its device's file for the hour it
starts in, chunks/<device>/<date>/<HH>.<ext>, and indexed in the pieces table by path, pos and size; one file a piece
made 3600 tiny files an hour while the app was in front); its bytes are read and written through store.py. Each device is its own stream: the pipeline of a device reads `stream(device, after)`, the playback reads `cut()`;
neither cares about formats, files or piece lengths. A stream pauses when nothing new has arrived and when its reader
stops asking (it pulls at its own pace), and a gap between two pieces is only a jump in their start times. A device
that sends a backlog of older audio while another one is recording is streamed on its own, not dropped. A device's
pieces may overlap (a recorder's card read again over what its phone sent live: both kept); each reader takes every
moment once (fresh).
"""
import contextlib
import ctypes
import ctypes.util
import datetime as dt
import io
import logging
import math
import os
import re
import signal
import struct
import subprocess
import tempfile
import threading
import time
import wave
import zlib
from contextlib import nullcontext
from pathlib import Path, PurePosixPath

import anyio
import anyio.to_thread
import numpy as np

from alldayrec import db
from alldayrec import gain
from alldayrec import late_store
from alldayrec import perf
from alldayrec import seal
from alldayrec import squeeze
from alldayrec import store
from alldayrec import threads
from alldayrec import ws
from alldayrec.tenant import T

log = logging.getLogger("live")
SR = 16000
# the current tenant's recordings dir: T().recordings; per device, the start of the last piece its reader has finished
# with (later ones are queued): T().read_to
HOLD_MAX_S = 12 * 3600  # total life of one hold boundary, including silence, reconnects and progress
HOLD_STALE_S = int(os.environ.get("HOLD_STALE_S", "1200"))  # no older audio arriving while the phone keeps saying hold
_holds = threading.RLock()  # a hold refresh, older-piece arrival and expiry must preserve each other's persisted state
_append = threading.Lock()  # uploads are saved in threads (threads.MEDIA): one append (and its index row) at a time


# Played louder: our recorders (LR-*) come out 11-13 dB quieter than a bean or a phone at the same distance (11-06,
# the same speech side by side: a fixed gain, not their floor). Their mic gain stays where it is (its full scale is the
# mic's own overload point: more gain clips in the PDM first) and what is kept and transcribed is as it came; only what
# is played to someone (/api/audio's WAV, /api/listen) is raised, by louder()'s limiter. 0: as it came. Only where the
# recorder has no calibration offset (gain.py): one that has is played as the models hear it, at its offset alone.
# Once every recorder has one, this goes
PLAY_GAIN_DB = float(os.environ.get("PLAY_GAIN_DB", "12"))


def played(parts: list[tuple[float, np.ndarray]], device: str) -> np.ndarray:
    """A device's audio as it is played, int16: parts (start unix ms, samples), back to back. samples() already has
    its calibration offset (gain.py), which is all a device's samples under one get; a recorder's samples under none
    PLAY_GAIN_DB louder, held under -1 dBFS (squeeze.louder: on each stretch of them, so with no offset at all the
    whole of it as before); a phone's, a bean's or an import's as it came; then int16 (gain.to16). One gain, not a level
    target: the conversation player plays back to back 110 s cuts and the live page 1 s polls, and a gain set by each
    one's level would jump between them."""
    x = np.concatenate([y for _, y in parts])
    if device.startswith("LR-"):
        bare, i = np.zeros(len(x) + 2, bool), 1  # bare[1 + k]: sample k has no offset
        for s, y in parts:
            for a, b, g in gain.segments(device, s, len(y)):
                bare[i + a:i + b] = g is None
            i += len(y)
        edges = np.flatnonzero(np.diff(bare))
        for a, b in zip(edges[::2], edges[1::2]):
            x[a:b] = squeeze.louder(x[a:b], PLAY_GAIN_DB)
    return gain.to16(x, device)


def play_db(device: str, at_ms: float) -> float:
    """The gain (dB) what played() hands out at at_ms has over the stored audio (X-Gain-Db: at the response's first
    sample): the offset, else PLAY_GAIN_DB for a recorder (its limiter may take peaks lower), else 0."""
    g = gain.offset_db(device, at_ms)
    return g if g is not None else PLAY_GAIN_DB if device.startswith("LR-") else 0.0


AAC_DELAY = 2112  # samples an AAC encoder puts before the audio (at the iPhone's 16 kHz: 132 ms)
AAC_FRAME = 1024  # it pads the end to whole frames: 0 to 1023 samples, unknown, so half is cut


def unpad(x: np.ndarray) -> np.ndarray:
    """An ADTS AAC piece without its encoder's delay and (on average) its last-frame padding. Each iPhone piece is a
    new encoder: decoded, a piece was 0.18 s longer than its audio, overlapped the next piece and spliced 0.1 s of
    silence into speech at every piece; this leaves at most +-32 ms."""
    return x[AAC_DELAY:len(x) - AAC_FRAME // 2] if len(x) > AAC_DELAY + AAC_FRAME else x


def packets(ogg: bytes) -> list[bytes]:
    """The packets of an Ogg stream (RFC 3533) in order, Opus's two header packets included."""
    out, cur, i, end = [], bytearray(), 0, len(ogg)
    while i + 27 <= end and ogg[i:i + 4] == b"OggS":
        n = ogg[i + 26]
        j = i + 27 + n
        if j > end:
            break
        for size in ogg[i + 27:j]:
            nxt = j + size
            if not cur and size < 255:
                out.append(ogg[j:nxt])
            else:
                cur.extend(ogg[j:nxt])
                if size < 255:
                    out.append(bytes(cur))
                    cur.clear()
            j = nxt
        i = j
    return out


_REV_BYTE = bytes(int(f"{i:08b}"[::-1], 2) for i in range(256))


def _ogg_crc(data: bytes | bytearray) -> int:
    """Ogg's CRC-32 (polynomial 0x04C11DB7, non-reflected, init 0, final xor 0) via zlib.crc32 + bit reversal."""
    c = zlib.crc32(data.translate(_REV_BYTE), 0xFFFFFFFF) ^ 0xFFFFFFFF
    return ((_REV_BYTE[c & 0xFF] << 24) | (_REV_BYTE[(c >> 8) & 0xFF] << 16)
            | (_REV_BYTE[(c >> 16) & 0xFF] << 8) | _REV_BYTE[(c >> 24) & 0xFF])


def ogg(audio_packets: list[bytes], frame_ms: int = 10, pre_skip: int = 0, channels: int = 1) -> bytes:
    """Opus packets (each one frame of frame_ms) as one 16 kHz Ogg Opus stream (RFC 7845), a packet a page;
    pre_skip in 48 kHz samples, decoded and dropped by the reader."""
    pages = []

    def page(packet: bytes, flags: int, granule: int):
        lace = bytes([255] * (len(packet) // 255) + [len(packet) % 255])
        p = bytearray(b"OggS\0" + bytes([flags]) + struct.pack("<qIII", granule, 1, len(pages), 0) + bytes([len(lace)]) + lace + packet)
        struct.pack_into("<I", p, 22, _ogg_crc(p))
        pages.append(bytes(p))
    page(b"OpusHead" + struct.pack("<BBHIhB", 1, channels, pre_skip, SR, 0, 0), 2, 0)
    page(b"OpusTags" + bytes(8), 0, 0)
    for k, p in enumerate(audio_packets):
        page(p, 4 if k == len(audio_packets) - 1 else 0, (k + 1) * frame_ms * 48)
    return b"".join(pages)


COLD_MS = 40  # warmed(): how long the start of a recorder's piece decoded cold is muted
PREROLL = 8  # packets (80 ms, libopus's advice) of the piece before that a recorder piece's decoder hears first
DEHUM = os.environ.get("DEHUM", "1") != "0"  # a recorder's 10 ms hum taken out of its pieces as they are read (dehum); 0: as decoded
QUIET = 32768 * 10 ** (-60 / 20)  # a 10 ms frame under this RMS (-60 dBFS) has no one speaking in it
DEHUM_MIN = 50  # quiet frames (0.5 s) a piece needs for its hum to be taken out


def celt(packet: bytes) -> int:
    """The ms of an Opus packet whose TOC says CELT, one frame of 10 ms (a recorder's encoder, firmware codec.c) or
    20 ms (the D3200 bean's, stereo); 0 for anything else."""
    return {2: 10, 3: 20}.get(packet[0] >> 3 & 3, 0) if len(packet) > 0 and packet[0] >> 3 >= 16 and packet[0] & 3 == 0 else 0


def dehum(x: np.ndarray) -> np.ndarray:
    """A recorder piece without its board's hum. Since the 10 ms microphone buffers the encoder's burst of work
    in each 10 ms frame couples into the microphone (on battery: 100 Hz at about -80 dBFS, the level of a quiet room's
    floor, and its harmonics): a waveform that repeats every 160 samples. The mean of the piece's quiet frames is that
    waveform (the room's noise averages out) and is taken from every frame, speech too (the hum is under it as well);
    a piece is whole frames, so whatever its offset the waveform lines up. x unchanged with fewer than DEHUM_MIN quiet
    frames (a loud room; speech throughout). The 10 Hz flutter of the 100 ms buffers before is not a fixed waveform (the
    noise's power rises and falls) and stays."""
    f = x[:len(x) // 160 * 160].reshape(-1, 160).astype(np.float64)
    quiet = np.sqrt((f * f).mean(1)) < QUIET
    if quiet.sum() < DEHUM_MIN:
        return x
    return np.clip(np.round(x - np.resize(f[quiet].mean(0), len(x))), -32768, 32767).astype(np.int16)


def primed(prev: bytes, body: bytes) -> bytes:
    """body, an Ogg Opus piece of a recorder, with the last PREROLL packets of the piece it goes on from (`prev`) put
    ahead of its own and skipped (pre-skip): the decoder then has the state the board's encoder had. A recorder's pieces
    are slices of one running encoder (CELT, 10 ms frames, pre-skip 0: the app's Store.oggOpus, lr_sync; a D3200
    bean's: 20 ms, stereo); a fresh decoder starting inside it put out the piece's first 10-40 ms up to 26 dB too loud,
    a click at every join, each second while the app is in front (10-08). Anything else (an iPhone's own microphone:
    SILK, 20 ms; a phone that starts each piece anew) is body unchanged."""
    ps, prev = packets(body), packets(prev)[2:][-PREROLL:]
    ms = sliced(ps)
    if not ms or len(prev) < PREROLL or any(celt(p) != ms for p in prev):
        return body
    return ogg(prev + ps[2:], ms, PREROLL * ms * 48, ps[0][9])


def sliced(ps: list[bytes]) -> int:
    """The frame length (ms) of an Ogg Opus piece's packets when it is a slice of a recorder's running encoder (CELT,
    pre-skip 0: primed); 0 when not."""
    ms = celt(ps[2]) if len(ps) > 2 else 0
    return ms if ms and ps[0].startswith(b"OpusHead") and struct.unpack_from("<H", ps[0], 10)[0] == 0 else 0


def warmed(x: np.ndarray) -> np.ndarray:
    """A recorder's piece whose piece before, its decoder's priming, a trim dropped (cold_starts): its first COLD_MS
    muted and the next 60 ms faded in. Cold, the decoder puts out the first 5 ms up to 28 dB too loud, still 3 dB at
    60 ms (11-10 probe: 1 s pieces of a 10 ms CELT stream): a click where kept audio begins. A piece after a real gap
    (a reconnect) is not one: it plays as it always did, speech in it too."""
    k, r = COLD_MS * SR // 1000, 60 * SR // 1000
    y = x.astype(np.float32)
    y[:k] = 0
    y[k:k + r] *= np.linspace(0, 1, r, endpoint=False)[:len(y[k:k + r])]
    return np.round(y).astype(np.int16)


def before(device: str, start_ms: int, max_bytes: int | None = None) -> bytes | None:
    """The stored Ogg piece of `device` that ends where start_ms begins (within a frame), as uploaded; None after a gap."""
    p = db.conn().execute("SELECT * FROM pieces WHERE device = ? AND start_ms < ? ORDER BY start_ms DESC LIMIT 1", (device, start_ms)).fetchone()
    if p is None or not p["path"].endswith(".ogg") or abs(p["start_ms"] + p["seconds"] * 1000 - start_ms) >= 10 or gone(p):
        return None
    return None if max_bytes is not None and p["size"] > max_bytes else read(p)


_OPUS_SET_GAIN_REQUEST = 4034
_OPUS_SR = 48000
_OPUS_MAX_FRAME = 5760  # max Opus frame (120 ms) at 48 kHz


def _swr_48_to_16_polyphase() -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """100-tap Kaiser-windowed sinc FIR matching ffmpeg libswresample's default 48 kHz -> 16 kHz filter
    (filter_size=32, kaiser_beta=9, cutoff=0.97), split into 3 polyphase branches for contiguous np.correlate."""
    lags = np.arange(-50, 50, dtype=np.float64)
    w = np.i0(9.0 * np.sqrt(np.maximum(0.0, 1.0 - (lags / 50.0) ** 2))) / np.i0(9.0)
    h = np.sinc(lags * (0.97 / 3.0)) * w
    h_rev = (h / h.sum())[::-1].astype(np.float32)
    return (np.ascontiguousarray(h_rev[0::3]), np.ascontiguousarray(h_rev[1::3]), np.ascontiguousarray(h_rev[2::3]))


_SWR_H0, _SWR_H1, _SWR_H2 = _swr_48_to_16_polyphase()


def _ds48_to_16(pcm48: np.ndarray) -> np.ndarray:
    """Downsample 48 kHz float32 mono PCM to 16 kHz int16 matching ffmpeg libswresample (<= 1 LSB across all samples)."""
    n = len(pcm48)
    n_out = (n + 1) // 3
    xp = np.empty(n + 99, np.float32)
    xp[:49] = pcm48[49:0:-1]  # left reflect around sample 0
    xp[49:49 + n] = pcm48
    xp[49 + n:] = pcm48[-1:-51:-1]  # right symmetric around sample n - 1
    y = np.correlate(xp[0::3], _SWR_H0, mode="valid")[:n_out]
    y += np.correlate(xp[1::3], _SWR_H1, mode="valid")[:n_out]
    y += np.correlate(xp[2::3], _SWR_H2, mode="valid")[:n_out]
    y *= 32768.0
    np.rint(y, out=y)
    np.clip(y, -32768.0, 32767.0, out=y)
    return y.astype(np.int16)


def _load_libopus():
    """Load system libopus (shipped alongside ffmpeg on Debian/Ubuntu and Homebrew macOS); None if unavailable."""
    candidates = []
    if found := ctypes.util.find_library("opus"):
        candidates.append(found)
    candidates.extend((
        "libopus.so.0", "libopus.so",
        "/opt/homebrew/lib/libopus.0.dylib", "/opt/homebrew/lib/libopus.dylib",
        "/usr/local/lib/libopus.0.dylib", "/usr/local/lib/libopus.dylib",
        "libopus.0.dylib", "libopus.dylib",
    ))
    seen = set()
    for name in candidates:
        if name in seen:
            continue
        seen.add(name)
        try:
            lib = ctypes.CDLL(name)
            lib.opus_decoder_create.argtypes = [ctypes.c_int32, ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
            lib.opus_decoder_create.restype = ctypes.c_void_p
            lib.opus_decode_float.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int32, ctypes.c_void_p, ctypes.c_int, ctypes.c_int]
            lib.opus_decode_float.restype = ctypes.c_int
            lib.opus_decoder_ctl.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int32]
            lib.opus_decoder_ctl.restype = ctypes.c_int
            lib.opus_decoder_destroy.argtypes = [ctypes.c_void_p]
            lib.opus_decoder_destroy.restype = None
            return lib
        except (OSError, AttributeError):
            continue
    return None


_LIBOPUS = _load_libopus()


def _ogg_page_crc(data: bytes, start: int, end: int) -> int:
    """Ogg CRC-32 of page data[start:end] with checksum field [start+22:start+26] treated as zero."""
    c = zlib.crc32(data[start:start + 22].translate(_REV_BYTE), 0xFFFFFFFF)
    c = zlib.crc32(b"\x00\x00\x00\x00", c)
    c = zlib.crc32(data[start + 26:end].translate(_REV_BYTE), c) ^ 0xFFFFFFFF
    return ((_REV_BYTE[c & 0xFF] << 24) | (_REV_BYTE[(c >> 8) & 0xFF] << 16)
            | (_REV_BYTE[(c >> 16) & 0xFF] << 8) | _REV_BYTE[(c >> 24) & 0xFF])


def _ogg_opus_parse(data: bytes) -> tuple[list[bytes], int] | None:
    """Single-stream Ogg parser returning (packets, last_granule), or None on malformed / bad-CRC / chained streams."""
    out, cur, i, end = [], bytearray(), 0, len(data)
    last_granule, serial = -1, None
    while i + 27 <= end and data[i:i + 4] == b"OggS":
        granule, s, stored_crc = struct.unpack_from("<qI4xI", data, i + 6)
        if serial is None:
            serial = s
        elif s != serial:
            return None  # chained Ogg stream: let ffmpeg handle it
        if granule >= 0:
            last_granule = granule
        n = data[i + 26]
        hdr_end = i + 27 + n
        if hdr_end > end:
            return None
        segs = data[i + 27:hdr_end]
        page_end = hdr_end + sum(segs)
        if page_end > end:
            return None
        if _ogg_page_crc(data, i, page_end) != stored_crc:
            return None  # corrupted page CRC: fall back to ffmpeg for exact legacy rejection / truncation
        j = hdr_end
        for size in segs:
            nxt = j + size
            if not cur and size < 255:
                out.append(data[j:nxt])
            else:
                cur.extend(data[j:nxt])
                if size < 255:
                    out.append(bytes(cur))
                    cur.clear()
            j = nxt
        i = page_end
    if i != end or cur or serial is None:
        return None
    return out, last_granule


def _opus_decode(body: bytes, prev: bytes | None = None) -> np.ndarray | None:
    """In-process Ogg Opus decode to 16 kHz mono int16 via libopus (48 kHz) + swresample-matched 3:1 FIR; None to fall
    back to ffmpeg. Applies OpusHead pre_skip, output_gain, end-of-stream granule trimming (RFC 7845), stereo-to-mono
    downmix, and recorder preroll priming directly without re-muxing Ogg or spawning ffmpeg."""
    if _LIBOPUS is None:
        return None
    parsed = _ogg_opus_parse(body)
    if parsed is None:
        return None
    ps, last_granule = parsed
    if len(ps) < 3 or not ps[0].startswith(b"OpusHead") or len(ps[0]) < 19:
        return None
    ver, ch, pre_skip, _, gain_q8, mapping = struct.unpack_from("<BBHIhB", ps[0], 8)
    if ver != 1 or ch not in (1, 2) or mapping != 0:
        return None
    err = ctypes.c_int(0)
    dec = _LIBOPUS.opus_decoder_create(_OPUS_SR, ch, ctypes.byref(err))
    if err.value != 0 or not dec:
        return None
    try:
        if gain_q8:
            _LIBOPUS.opus_decoder_ctl(dec, _OPUS_SET_GAIN_REQUEST, ctypes.c_int32(gain_q8))
        decode_f = _LIBOPUS.opus_decode_float
        if prev is not None:
            ms = sliced(ps)
            if ms:
                prev_pkts = packets(prev)[2:][-PREROLL:]
                if len(prev_pkts) >= PREROLL and all(celt(p) == ms for p in prev_pkts):
                    scratch = np.empty(_OPUS_MAX_FRAME * ch, np.float32)
                    for pkt in prev_pkts:
                        if decode_f(dec, pkt, len(pkt), scratch.ctypes.data, _OPUS_MAX_FRAME, 0) < 0:
                            return None
        audio_pkts = ps[2:]
        pos = 0
        cap = max(len(audio_pkts) * 960, _OPUS_MAX_FRAME) + _OPUS_MAX_FRAME
        fbuf = np.empty(cap, np.float32)
        if ch == 1:
            base = fbuf.ctypes.data
            for pkt in audio_pkts:
                if pos + _OPUS_MAX_FRAME > cap:
                    cap *= 2
                    nb = np.empty(cap, np.float32)
                    nb[:pos] = fbuf[:pos]
                    fbuf = nb
                    base = fbuf.ctypes.data
                n = decode_f(dec, pkt, len(pkt), base + pos * 4, _OPUS_MAX_FRAME, 0)
                if n < 0:
                    return None
                pos += n
        else:
            scratch = np.empty(_OPUS_MAX_FRAME * 2, np.float32)
            for pkt in audio_pkts:
                n = decode_f(dec, pkt, len(pkt), scratch.ctypes.data, _OPUS_MAX_FRAME, 0)
                if n < 0:
                    return None
                if pos + n > cap:
                    cap = max(cap * 2, pos + n)
                    nb = np.empty(cap, np.float32)
                    nb[:pos] = fbuf[:pos]
                    fbuf = nb
                fbuf[pos:pos + n] = 0.5 * (scratch[0:2 * n:2] + scratch[1:2 * n:2])
                pos += n
        hi = min(pos, last_granule) if last_granule > pre_skip else pos
        if hi - pre_skip < 50:
            return None
        return _ds48_to_16(fbuf[pre_skip:hi])
    finally:
        _LIBOPUS.opus_decoder_destroy(dec)


def _wav_decode(body: bytes) -> np.ndarray | None:
    """In-process decode for standard single-data-chunk 16 kHz mono 16-bit PCM WAV; None to fall back to ffmpeg."""
    if len(body) < 44 or body[:4] != b"RIFF" or body[8:12] != b"WAVE":
        return None
    buf = io.BytesIO(body)
    try:
        with wave.open(buf, "rb") as w:
            if w.getnchannels() != 1 or w.getsampwidth() != 2 or w.getframerate() != SR or w.getcomptype() != "NONE":
                return None
            nframes = w.getnframes()
            if nframes < 1:
                return None
            raw = w.readframes(nframes)
    except (wave.Error, EOFError, struct.error):
        return None
    if len(raw) != nframes * 2:
        return None
    if buf.tell() < len(body):
        pos, data_chunks = 12, 0
        while pos < len(body):
            if pos + 8 > len(body):
                return None
            cid = body[pos:pos + 4]
            csize = struct.unpack_from("<I", body, pos + 4)[0]
            if pos + 8 + csize > len(body):
                return None
            if cid == b"data":
                data_chunks += 1
                if data_chunks > 1:
                    return None
            elif cid == b"RIFF":
                return None
            pos += 8 + csize + (csize & 1)
    return np.frombuffer(raw, np.int16).copy()


@contextlib.contextmanager
def decoder_input(suffix=""):
    """A seekable input ffmpeg can reopen by name, including on Windows before Python 3.12."""
    if os.name != "nt":
        with tempfile.NamedTemporaryFile(suffix=suffix) as f:
            yield f
        return
    f = tempfile.NamedTemporaryFile(suffix=suffix, delete=False)
    try:
        with f:
            yield f
    finally:
        Path(f.name).unlink(missing_ok=True)


def decode(body: bytes, aac: bool = False, n: int | None = None, prev: bytes | None = None) -> np.ndarray | None:
    """One piece's bytes as 16 kHz mono int16; None when it cannot be decoded. aac: an ADTS piece, cut to the n
    samples its client wrote (exact), or unpadded when it did not say (older apps, a piece cut short by a kill).
    prev: the piece this one goes on from (before()), for a recorder's decoder to start where it left off (primed)."""
    if not aac and body[:4] == b"OggS":
        if (x := _opus_decode(body, prev=prev)) is not None:
            return x
    if not aac and prev is None and body[:4] == b"RIFF":
        if (x := _wav_decode(body)) is not None:
            return x
    if prev is not None:
        body = primed(prev, body)
    run = lambda args, data: subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-threads", "1", *args, "-f", "s16le", "-ac", "1", "-ar", str(SR),
                                             "pipe:1"], input=data, capture_output=True, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))

    def from_file(*args):  # an .m4a keeps its index (moov) after the audio: ffmpeg cannot seek back to it in a pipe
        with decoder_input() as f:  # (10-26: an imported 60 s one decoded to nothing)
            f.write(body)
            f.flush()
            return run([*args, "-i", f.name], None)

    # MP4/M4A/3GP straight from a file, with the mov demuxer only (no probing of other local-file readers)
    out = from_file("-f", "mov") if body[4:8] == b"ftyp" else run(["-i", "pipe:0"], body)
    if out.returncode or len(out.stdout) < 2:  # an Opus piece can be one 20 ms packet (the last one of a run)
        out = from_file()  # an old .mov, a leading free atom
    if out.returncode or len(out.stdout) < 2:
        return None
    x = np.frombuffer(out.stdout[:len(out.stdout) // 2 * 2], np.int16)
    if aac and n:
        return x[AAC_DELAY:AAC_DELAY + n]
    return unpad(x) if aac else x


HUM = np.exp(-2j * np.pi * np.outer(np.arange(SR), np.arange(50, 251, 50)) / SR)  # a second's DFT at 50..250 Hz
ZERO_RUN = SR // 100  # exact zeros this long (10 ms) in a row: the mic sent nothing (the recorder's high-pass turns a stuck input into 0)


def _hum_energy(f: np.ndarray) -> float:
    n_full = len(f) // SR * SR
    total = 0.0
    if n_full:
        m = f[:n_full].reshape(-1, SR) @ HUM
        total += float((2 * (m.real * m.real + m.imag * m.imag)).sum() / SR)
    if n_full < len(f):
        rem = f[n_full:]
        m = rem @ HUM[:len(rem)]
        total += float((2 * (m.real * m.real + m.imag * m.imag)).sum() / len(rem))
    return total


def health(x: np.ndarray) -> tuple[float, float, int, int]:
    """How a piece sounds, measured as lr_listen.py does each second (no content: levels only): RMS and mains hum (the
    50..250 Hz harmonics, each second's, averaged) in dBFS, ms in runs of exact zeros of 10 ms or more (no data from
    the mic: a loose wire), and full-scale samples (clipping)."""
    f = x.astype(np.float64)
    hum = _hum_energy(f)
    edges = np.flatnonzero(np.diff(np.r_[0, x == 0, 0]))  # where each run of zeros starts and ends
    runs = edges[1::2] - edges[::2]
    dbfs = lambda ms: round(10 * np.log10(max(ms, 1e-3) / 32768 ** 2), 1)
    return (dbfs(np.mean(f * f) if len(f) else 0), dbfs(hum / max(len(f), 1)), int(runs[runs >= ZERO_RUN].sum()) * 1000 // SR,
            int(np.count_nonzero((x >= 32767) | (x <= -32767))))


ENV_MS = 500  # colocate.py: two recorders in one place hear the same rise and fall of the room's level


def envelope(x: np.ndarray) -> bytes:
    """A piece's level each ENV_MS from its start (the last part frame dropped), in -0.5 dBFS steps, 255 where the mic
    sent only zeros: levels, never what was said."""
    k = SR * ENV_MS // 1000
    f = x[:len(x) // k * k].astype(np.float64).reshape(-1, k)
    e = (f * f).mean(1)
    return bytes(np.where(e > 0, np.clip(np.round(-20 * np.log10(np.maximum(e, 1e-12) / 32768 ** 2)), 0, 254), 255).astype(np.uint8))


def hour_file(device: str, start_ms: int, ext: str) -> PurePosixPath:
    """Where a piece starting at start_ms goes, relative to the recordings dir: its device's file for that (local) hour."""
    t = dt.datetime.fromtimestamp(start_ms / 1000)
    return PurePosixPath("chunks") / _name(device) / f"{t:%Y-%m-%d}" / f"{t:%H}.{ext}"


def _name(device: str) -> str:
    """A device as a file name."""
    return re.sub(r"[^\w.-]", "_", device)


def rejected(device: str, start_ms: int, ext: str) -> str:
    """Where an upload that is not audio is kept (always on local disk), for a look later."""
    return f"rejected/{_name(device)}/{start_ms}.{ext}"


def save(device: str, start_ms: int, body: bytes, content_type: str, n: int | None = None, report: dict | None = None) -> float | None:
    """Keeps one uploaded piece (start_ms: its device time, n: the samples its client wrote, when it says); returns
    its seconds, None when it is not audio. It is on disk and in the index before this returns, so the client may
    delete its copy once told so. Of a piece sent again (same device and start) the longer copy (in bytes) is kept: a
    resend as long or shorter only gets the kept copy's seconds back; a longer one replaces the row, appended to the
    hour file (an Android batch retried with more pieces after the answer to the first try was lost)."""
    if report is not None:
        report["late"] = False  # the upload's note uses the save transaction, not a cursor read after the await
    if r := _kept(device, start_ms, len(body)):
        return r[0]
    ext = _ext(content_type)
    x = decode(body, aac=ext == "aac", n=n, prev=before(device, start_ms) if ext == "ogg" else None)
    if x is None:  # the client drops it on the 400 that follows: its bytes stay here, for a look later
        store.local().write(rejected(device, start_ms, ext), body)
        return None
    return _index(device, start_ms, ext, body, len(body), len(x), n, health(x), envelope(x), report)


BLOCK_S = 10  # long files: bounded decode/health/VAD working sets
WHOLE_S = 300  # keep ordinary device pieces and <=5-minute imports on their existing read path
COPY_BYTES = 1024 * 1024
DECODE_IDLE_S = 300  # no PCM progress, not a limit on the recording's duration
DECODE_ATTEMPTS = 3
GONE_RETRY_S = 60  # stream(): how long it waits before looking again for a piece whose file is missing


class DecoderTerminated(RuntimeError):
    """The decoder subprocess exited because of a signal."""


def decode_process(args, output):
    """Own the PCM writes so storage failures have a real OSError errno.
    Supervise progress instead of imposing a total runtime on long recordings.
    """
    async def run():
        async with await anyio.open_process(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0)) as process:
            try:
                while True:
                    try:
                        with anyio.fail_after(DECODE_IDLE_S):
                            data = await process.stdout.receive(COPY_BYTES)
                    except anyio.EndOfStream:
                        break
                    output.write(data)
                with anyio.fail_after(DECODE_IDLE_S):
                    code = await process.wait()
                output.flush()
            except BaseException as exc:
                if process.returncode is None:
                    with contextlib.suppress(ProcessLookupError):
                        process.kill()
                if isinstance(exc, TimeoutError):
                    raise subprocess.TimeoutExpired(args, DECODE_IDLE_S) from None
                raise
        # a stop's signal (a service stop): it kills ffmpeg only in its first ms; after that ffmpeg's own handler stops
        # it with partial PCM and exit 255 (fftools/ffmpeg.c), which a file it cannot read never gives (it exits with an
        # error code below 255, or 0). Any other signal (SIGSEGV, SIGABRT) is ffmpeg crashing on the file: a bad file,
        # which would crash it again on every resend
        if code == 255 or (code < 0 and -code in (signal.SIGTERM, signal.SIGINT, getattr(signal, "SIGKILL", None))):
            raise DecoderTerminated(f"audio decoder terminated by signal {-code}" if code < 0 else
                                    "audio decoder stopped by a signal (exit 255)")
        return code
    # This API is synchronous (also used by offline readers); in the HTTP path
    # its caller already runs in the bounded media pool, away from the event loop.
    return anyio.run(run)


@contextlib.contextmanager
def decoded_file(source, aac=False, n=None, prev=None):
    """Seekable upload -> disk PCM, with the same priming and AAC trimming as decode().
    stdout/stderr never accumulate in RAM, even for a small compressed file lasting hours.
    """
    with tempfile.TemporaryFile() as pcm, decoder_input() as priming:
        source.seek(0)
        if prev is not None:
            body = source.read(COPY_BYTES + 1)
            source.seek(0)
            if len(body) <= COPY_BYTES:
                priming.write(primed(prev, body))
                priming.flush()
                source = priming
        source.seek(0)
        mov = source.read(8)[4:8] == b"ftyp"
        source.seek(0)
        args = ["ffmpeg", "-nostdin", "-v", "error", "-threads", "1", *(["-f", "mov"] if mov else []),
                "-i", source.name, "-f", "s16le", "-ac", "1", "-ar", str(SR), "pipe:1"]
        code = decode_process(args, pcm)
        count = os.fstat(pcm.fileno()).st_size // 2
        if code or not count:
            yield None
            return
        lo = AAC_DELAY if aac and (n or count > AAC_DELAY + AAC_FRAME) else 0
        hi = min(count, AAC_DELAY + n) if aac and n else count - AAC_FRAME // 2 if aac and lo else count
        pcm.seek(lo * 2)
        yield pcm, max(0, hi - lo)


def pcm_blocks(pcm, count):
    """Owned arrays: no view can retain the rest of a file behind a short tail."""
    while count > 0:
        x = np.frombuffer(pcm.read(min(count, BLOCK_S * SR) * 2), np.int16)
        if not len(x):
            raise OSError("decoded audio ended early")
        count -= len(x)
        yield x


def file_health(pcm, count, env: list | None = None):
    """health() in bounded blocks, carrying zero runs over block boundaries; each block's envelope() onto env (BLOCK_S
    is whole ENV_MS frames)."""
    energy = hum = full = zeros = run = 0
    for x in pcm_blocks(pcm, count):
        if env is not None:
            env.append(envelope(x))
        f = x.astype(np.float64)
        energy += np.dot(f, f)
        hum += _hum_energy(f)
        full += int(np.count_nonzero((x >= 32767) | (x <= -32767)))
        if x[0] != 0:
            zeros += run if run >= ZERO_RUN else 0
            run = 0
        edges = np.flatnonzero(np.diff(np.r_[0, x == 0, 0]))
        carried, run = run, 0
        for a, b in zip(edges[::2], edges[1::2]):
            length = b - a + (carried if a == 0 else 0)
            if b == len(x):
                run = length
            elif length >= ZERO_RUN:
                zeros += length
    zeros += run if run >= ZERO_RUN else 0
    dbfs = lambda ms: round(10 * np.log10(max(ms, 1e-3) / 32768 ** 2), 1)
    return dbfs(energy / max(count, 1)), dbfs(hum / max(count, 1)), int(zeros) * 1000 // SR, full  # numpy ints go to SQLite as BLOBs


def save_file(device, start_ms, source, content_type, n=None, report=None):
    """HTTP upload already spooled to disk; retain the original bytes and one pieces row.
    A failed decode publishes no row, so retrying never exposes a partial import to the pipeline.
    """
    if report is not None:
        report["late"] = False
    size = os.fstat(source.fileno()).st_size
    if r := _kept(device, start_ms, size):
        return r[0]
    ext = _ext(content_type)
    prev = before(device, start_ms, COPY_BYTES) if ext == "ogg" and size <= COPY_BYTES else None
    from alldayrec.tenant import require_processing_now
    with decoded_file(source, ext == "aac", n, prev) as decoded:
        if decoded is None:
            require_processing_now()
            store.local().write(rejected(device, start_ms, ext), source)
            return None
        pcm, count = decoded
        env = []
        h = file_health(pcm, count, env)
        env = b"".join(env)
    # The admission decision can change while a large import is being decoded.
    require_processing_now()
    return _index(device, start_ms, ext, source, size, count, n, h, env, report)


def _kept(device: str, start_ms: int, size: int):
    """The row (seconds,) of a copy of this piece at least size bytes long, None when there is none."""
    return db.conn().execute("SELECT seconds FROM pieces WHERE device = ? AND start_ms = ? AND size >= ?",
                             (device, start_ms, size)).fetchone()


def _ext(content_type: str) -> str:
    return {"audio/ogg": "ogg", "audio/webm": "webm", "audio/aac": "aac"}.get(content_type.split(";")[0], "bin")


def _index(device, start_ms, ext, data, size, count, n, h, env, report) -> float:
    """save's and save_file's end: data (size bytes, count samples) appended to its hour file and indexed, its hold's
    progress noted; its seconds, or the kept copy's when one as long came in meanwhile."""
    from alldayrec import device_registry
    path = str(hour_file(device, start_ms, ext))
    # Protect the fsync-to-index window even for a standalone writer or while the tenant shuts down.
    with store.media_lock(), _append:
        if r := _kept(device, start_ms, size):  # the same piece in two requests at once
            return r[0]
        whole = count / SR > WHOLE_S
        path = seal.place(path, start_ms, size, whole)
        # A new upload may reuse a retired hour's path before its failed unlink is retried.
        # Do not append to stale bytes and send them back into object storage.
        if db.conn().execute("SELECT 1 FROM audio_retention_pending WHERE path=?", (path,)).fetchone():
            if not _audio_path_still_used(path):
                store.local().delete(path)
            with db.tx(durable=True) as t:
                t.execute("DELETE FROM audio_retention_pending WHERE path=?", (path,))
        pos = store.of(path).append(path, data)
        received = int(time.time() * 1000)
        with db.tx(durable=True) as t:
            device_registry.observe(t, device)
            seal.placed(t, path, start_ms, size, received, whole)
            is_late = late_store.record(t, device, start_ms, start_ms + round(count * 1000 / SR), received)
            t.execute("INSERT OR REPLACE INTO pieces (device, start_ms, seconds, path, pos, size, n, received_ms, rms, hum, zero_ms, full, env, samples) "
                      "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                      (device, start_ms, round(count / SR, 3), path, pos, size, n, received, *h, env, count))
        if report is not None:
            report["late"] = is_late
        with _holds:
            held = db.kv(f"hold:{device}")
            if held and start_ms < held["at"] and not held.get("released"):
                held["progress"] = time.time()
                db.put_kv(f"hold:{device}", held)
    return count / SR


class MissingPiece(FileNotFoundError):
    """The indexed recording was absent, as distinct from a missing decoder executable."""


_MOVED_RETRIES = 4  # bounded retries across consecutive seal / cold-dir generation moves


@contextlib.contextmanager
def piece_file(p):
    """Isolate one indexed piece from its append-only hour file, in bounded copies."""
    def copy(p, out):
        done = 0
        while done < p["size"]:
            try:
                data = store.of(p["path"]).read(p["path"], p["pos"] + done, min(p["size"] - done, COPY_BYTES))
            except FileNotFoundError as exc:
                raise MissingPiece(p["path"]) from exc
            if not data:
                raise OSError("stored audio ended early")
            out.write(data)
            done += len(data)

    with decoder_input() as source:
        cur = p
        for attempt in range(_MOVED_RETRIES + 1):
            source.seek(0)
            source.truncate()
            try:
                copy(cur, source)
                break
            except (FileNotFoundError, store.MissingObject):
                if attempt >= _MOVED_RETRIES or not (q := moved(cur)):
                    raise
                cur = q  # sealed or merged before or while it was copied: again from where its bytes are now
        source.flush()
        yield source


class StoredDecodeError(ValueError):
    """The decoder returned no usable audio for an indexed piece."""


@contextlib.contextmanager
def piece_blocks(p, end):
    """Long stored files decoded on disk, then read at the consumer's pace (including its backpressure)."""
    with piece_file(p) as source:
        with decoded_file(source, p["path"].endswith(".aac"), p["n"]) as decoded:
            if decoded is None:
                raise StoredDecodeError("stored audio could not be decoded")
            pcm, count = decoded
            skip = max(0, round((end - p["start_ms"]) * SR / 1000))
            pcm.seek(skip * 2, os.SEEK_CUR)

            def blocks(i=skip):  # each block at its own time: an offset set inside the piece starts where it says
                for x in pcm_blocks(pcm, max(0, count - skip)):
                    yield gain.apply(x, p["device"], p["start_ms"] + i * 1000 / SR)
                    i += len(x)
            yield blocks(), skip


def piece_window(p, offset, count, exact=False, apply_gain=True):
    """Only decode the requested samples of a long import, with 2 s codec preroll.
    Short device pieces retain samples()'s exact Opus priming/dehum/AAC behavior. Both with the device's offset (gain.py).
    exact: a long AAC also to its samples at upload, past its seconds (to the ms), so one decoded short is seen.
    """
    if p["seconds"] <= WHOLE_S:
        x = samples(p) if apply_gain else samples(p, apply_gain=False)
        return None if x is None else x[offset:offset + count]
    if gone(p):
        return None
    at = p["start_ms"] + offset * 1000 / SR  # its first sample's time, for its offset (gain.apply)
    if p["path"].endswith(".aac"):
        # Not past its registered length: the last frame's padding (save_file cut half a frame, 32 ms) is no audio
        # and would stand in for the start of the next piece. Other formats end at their audio: EOF decides there.
        count = min(count, max(round(p["seconds"] * SR), exact and p["samples"] or 0) - offset)
        if count <= 0:
            return np.zeros(0, np.int16)
        offset += AAC_DELAY
    seek = max(0, offset // SR - 2)
    with piece_file(p) as source, tempfile.TemporaryFile() as pcm:
        source.seek(0)
        header = source.read(512)
        # Ogg's first packet identifies the codec, even for an upload stored as
        # .bin. ffmpeg's FLAC-in-Ogg input seek can misalign data and timestamps.
        if header.startswith(b"OggS") and len(header) >= 27 and header[27 + header[26]:].startswith(b"\x7fFLAC"):
            with decoded_file(source) as decoded:
                if decoded is None:
                    return None
                decoded_pcm, _ = decoded
                decoded_pcm.seek(offset * 2, os.SEEK_CUR)
                raw = np.frombuffer(decoded_pcm.read(count * 2), np.int16)
                return gain.apply(raw, p["device"], at) if apply_gain else raw
        mov = header[4:8] == b"ftyp"
        args = ["ffmpeg", "-nostdin", "-v", "error", "-threads", "1", *(["-ss", str(seek)] if seek else []),
                *(["-f", "mov"] if mov else []), "-i", source.name,
                "-af", f"aresample={SR}:first_pts=0,atrim=start_sample={offset - seek * SR},asetpts=PTS-STARTPTS",
                "-t", str(count / SR),
                "-f", "s16le", "-ac", "1", "-ar", str(SR), "pipe:1"]
        if decode_process(args, pcm):
            return None
        pcm.seek(0)
        raw = np.frombuffer(pcm.read(count * 2), np.int16)
        return gain.apply(raw, p["device"], at) if apply_gain else raw


def gone(p) -> bool:
    """Whether a pieces row's file is missing (a store copied without its recordings, a file deleted by hand): its
    audio reads as none, as where nothing was recorded, and the file is warned of once instead of failing every reader
    (the speaker loops retry every 5 minutes). Only for readers that can do without it (playback, voiceprints, listening):
    stream() holds on a missing file instead, since what it hands the pipeline is finalized for good."""
    if store.is_remote(p["path"]) or store.of(p["path"]).exists(p["path"]) or moved(p):
        return False  # an object is not looked for each read: one missing fails its read (store.Unreachable)
    f = T().recordings / p["path"]
    if f not in T().gone:
        T().gone.add(f)
        log.warning("stored audio missing: %s", f)
    return True


def moved(p):
    """p's row as it is now when a seal or merge (STORAGE=s3), or a trim's purge (trim.py), has moved its bytes since
    p was read and deleted the local file p points at; None when it has not (or its row is gone: a piece trimmed away)."""
    q = db.conn().execute("SELECT * FROM pieces WHERE device = ? AND start_ms = ?", (p["device"], p["start_ms"])).fetchone()
    return q if q is not None and (q["path"], q["pos"]) != (p["path"], p["pos"]) else None


def read(p) -> bytes:
    """A pieces row's bytes, as uploaded; follows concurrent seal/merge generation moves (bounded)."""
    cur = p
    for attempt in range(_MOVED_RETRIES + 1):
        try:
            return store.of(cur["path"]).read(cur["path"], cur["pos"], cur["size"])
        except (FileNotFoundError, store.MissingObject):
            if attempt >= _MOVED_RETRIES or not (q := moved(cur)):
                raise
            cur = q


def samples(p, apply_gain: bool = True, *, require_file=False) -> np.ndarray | None:
    """A pieces row's audio, decoded, a recorder's going on from the piece before it (decode, primed), without its
    board's 10 ms hum (dehum) and with its device's calibration offset (gain.apply). Every reader takes pieces from
    here (the pipeline, playback, listening), long imports from piece_window and piece_blocks, which apply it too; the
    levels stored at upload (save) and the stored bytes (read) stay those of the piece as it came."""
    if gone(p):
        if require_file:
            raise MissingPiece(p["path"])
        return None
    try:
        body, is_ogg = read(p), p["path"].endswith(".ogg")
    except FileNotFoundError as exc:
        raise MissingPiece(p["path"]) from exc
    ps = packets(body) if is_ogg else None
    is_sliced = bool(ps and sliced(ps))
    prev = before(p["device"], p["start_ms"]) if is_sliced else None
    x = decode(body, aac=p["path"].endswith(".aac"), n=p["n"], prev=prev)
    if x is not None and DEHUM and is_ogg and celt((ps[2:] or [b""])[0]) == 10:
        x = dehum(x)
    if (x is not None and is_sliced and prev is None
            and db.conn().execute("SELECT 1 FROM cold_starts WHERE device = ? AND start_ms = ?", (p["device"], p["start_ms"])).fetchone()):
        x = warmed(x)  # the first of a kept stretch (trim.py): the piece before it, its decoder's priming, is gone
    if x is None or not apply_gain:
        return x
    return gain.apply(x, p["device"], p["start_ms"])


# Where a pieces row's audio ends (unix ms), in SQL and in Python, to the sample: its seconds are rounded to the ms (all
# that rows from before 11-16's `samples` have), a few samples past or short of its end
END_MS = f"(start_ms + coalesce(samples * 1000.0 / {SR}, seconds * 1000))"


def end_ms(p) -> float:
    return p["start_ms"] + (p["seconds"] * 1000 if p["samples"] is None else p["samples"] * 1000 / SR)


def fresh(p, end: float, apply_gain: bool = True, *, require_file=False) -> tuple[float, np.ndarray] | None:
    """A pieces row's audio after `end` (unix ms: where its device's audio a reader has taken so far ends) and where
    that starts (unix ms); None when the piece adds nothing (all of it before `end`: not decoded; not audio). Pieces
    of a device may overlap (10-12: 859 of 3184 of LR-P3-BDAE's, by 22 s median, up to 60 s): a reader taking
    them in start order whole went back in time at the second copy and heard what was said there twice."""
    if end_ms(p) <= end:
        return None
    if require_file:
        x = samples(p, apply_gain, require_file=True)
    else:
        x = samples(p) if apply_gain else samples(p, apply_gain=False)
    k = max(0, round((end - p["start_ms"]) * SR / 1000))
    return None if x is None or k >= len(x) else (p["start_ms"] + k * 1000 / SR, x[k:])


def covered(device: str, ms: int) -> float:
    """Where the device's pieces starting at or before ms end (unix ms; each piece is far shorter than an hour): what a
    reader that has had them has heard."""
    return db.conn().execute("SELECT max(start_ms + seconds * 1000) FROM pieces WHERE device = ? AND start_ms <= ? AND start_ms > ?",
                             (device, ms, ms - 3600_000)).fetchone()[0] or 0.0


# Pieces this close are one span: a bean re-dates its live file by up to 9 ms a step (Bean.step), under a recorder's
# 10 ms frame, so a hole of even one frame stays a gap a phone reads again. Bigger re-datings (a recorder's TIME, a
# bean's jump) split a span too: harmless, the phone reads a few seconds again (11-23: no span under 8 s more).
COVERAGE_GAP_MS = 9


def coverage(device: str, lo_ms: int, hi_ms: int) -> list[list[int]]:
    """The device's stored audio in [lo_ms, hi_ms) as spans [from, to) (unix ms), oldest first, clipped to the range:
    its pieces merged, overlaps once, gaps up to COVERAGE_GAP_MS closed."""
    out = []
    # shortcut: a piece that began over a day before lo_ms is not seen (an imported file is hours long, not days)
    for a, sec in db.conn().execute("SELECT start_ms, seconds FROM pieces WHERE device = ? AND start_ms > ? AND start_ms < ? "
                                    "AND start_ms + seconds * 1000 > ? ORDER BY start_ms", (device, lo_ms - 86400_000, hi_ms, lo_ms)):
        b = round(a + sec * 1000)
        if out and a <= out[-1][1] + COVERAGE_GAP_MS:
            out[-1][1] = max(out[-1][1], b)
        else:
            out.append([a, b])
    return [[max(a, lo_ms), min(b, hi_ms)] for a, b in out]


def once(rows, end: float) -> tuple[int, float]:
    """Of (start_ms, seconds) rows in start order, how many add audio after `end` (unix ms) and how many seconds they
    add: overlapping pieces counted once, as fresh() hands them out."""
    n, s = 0, 0.0
    for a, sec in rows:
        if (b := a + sec * 1000) > end:
            n, s, end = n + 1, s + (b - max(a, end)) / 1000, b
    return n, s


def queued(device: str) -> int:
    """Pieces of a device its stream has not handed out yet, the one its reader is at included (one waited for, its file
    not to be read now: stream's wait_file), and will: one that adds nothing to what the reader is done with is not. The
    rows stream() looks at next, in its order."""
    at = T().read_to.get(device, -1)
    taken = T().read_done.get(device, 0) if at >= 0 else 0
    return once(db.conn().execute(f"SELECT start_ms, ({END_MS} - start_ms) / 1000 FROM pieces WHERE device = ? AND start_ms > ? "
                                  f"AND (start_ms > ? OR {END_MS} > ?) ORDER BY start_ms",
                                  (device, at - late_store.TAIL_MS, at, taken)), taken)[0]


def backlog(device: str, after: dt.datetime | None) -> tuple[float, dt.datetime | None]:
    """Seconds of a device's stored audio after `after` (its finalized time), overlaps once, and where its stored
    audio ends."""
    ms = int(after.timestamp() * 1000) if after else 0
    _, s = once(db.conn().execute("SELECT start_ms, seconds FROM pieces WHERE device = ? AND start_ms + seconds * 1000 > ? ORDER BY start_ms",
                                  (device, ms)), ms)
    last = db.conn().execute("SELECT max(start_ms + seconds * 1000) FROM pieces WHERE device = ?", (device,)).fetchone()[0]
    return round(s, 1), dt.datetime.fromtimestamp(last / 1000) if last else None


def minutes(device: str, lo_ms: int, hi_ms: int) -> list[dict]:
    """How a device's audio starting in [lo_ms, hi_ms) sounded and arrived, a row per minute it has audio in (pieces
    from before 10-07 have neither): its seconds; RMS and hum in dBFS (energy-weighted); s in zero runs and full-scale
    samples (audio.health); lag_s: how long after its end the minute's median piece arrived."""
    out = {}
    for p in db.conn().execute("SELECT * FROM pieces WHERE device = ? AND start_ms >= ? AND start_ms < ? AND rms IS NOT NULL ORDER BY start_ms",
                               (device, lo_ms, hi_ms)):
        m = out.setdefault(p["start_ms"] // 60_000, {"s": 0.0, "rms": 0.0, "hum": 0.0, "zero_s": 0.0, "full": 0, "lag": []})
        m["s"] += p["seconds"]
        m["rms"] += 10 ** (p["rms"] / 10) * p["seconds"]
        m["hum"] += 10 ** (p["hum"] / 10) * p["seconds"]
        m["zero_s"] += p["zero_ms"] / 1000
        m["full"] += p["full"]
        if p["received_ms"]:
            m["lag"].append((p["received_ms"] - p["start_ms"]) / 1000 - p["seconds"])
    dbfs = lambda e, s: round(10 * np.log10(max(e / s, 1e-12)), 1) if s else None
    return [{"t": dt.datetime.fromtimestamp(k * 60).isoformat(timespec="seconds"), "s": round(m["s"], 1), "rms": dbfs(m["rms"], m["s"]),
             "hum": dbfs(m["hum"], m["s"]), "zero_s": round(m["zero_s"], 2), "full": m["full"],
             "lag_s": round(sorted(m["lag"])[len(m["lag"]) // 2], 1) if m["lag"] else None} for k, m in out.items()]


def arrival(device: str) -> dict | None:
    """The device's newest audio: when it came (unix ms) and how long after its end (s): what is said now, how late."""
    p = db.conn().execute("SELECT * FROM pieces WHERE device = ? ORDER BY start_ms DESC LIMIT 1", (device,)).fetchone()
    return p and p["received_ms"] and {"at": p["received_ms"], "lag_s": round((p["received_ms"] - p["start_ms"]) / 1000 - p["seconds"], 1)}


def devices(table: str = "pieces") -> list[str]:
    """Every device with pieces (or with rows in another table indexed by device): an index lookup each (SELECT DISTINCT read the whole index, 89 ms at 1.3 M pieces)."""
    return [r[0] for r in db.conn().execute(
        f"WITH RECURSIVE d(x) AS (SELECT min(device) FROM {table} UNION ALL SELECT (SELECT min(device) FROM {table} WHERE device > x) FROM d "
        "WHERE x IS NOT NULL) SELECT x FROM d WHERE x IS NOT NULL")]


def pending(running: set[str]) -> list[str]:
    """Devices, of those whose pipeline is not `running`, with audio after their finalized time (none yet: any audio).
    Unbounded per device (an imported file is one piece, hours long): its caller runs it in a thread."""
    out = []
    for d in devices():
        if d not in running:
            v = db.kv(f"finalized_to:{d}")
            end = db.conn().execute("SELECT max(start_ms + seconds * 1000) FROM pieces WHERE device = ?", (d,)).fetchone()[0]
            if end > (db.ms(v) if v else 0):
                out.append(d)
    return out


def hold(device: str, at_ms: int | None):
    """A phone still has audio of `device` older than at_ms to send (a backlog it reads off the recorder's card while it
    sends what is said now): the device's queue (stream without edge_s) hands out nothing from at_ms on until
    that audio is in, so none of it arrives behind the reader. None: nothing older is coming. Every upload says it
    again; kept across a restart."""
    with _holds:
        h = db.kv(f"hold:{device}")
        released = at_ms is None and h is not None
        now = time.time()
        if at_ms is None:
            h = None
        elif h and h["at"] == at_ms:
            h.setdefault("since", h["seen"])  # a legacy hold's earliest known contact, before seen is refreshed
            if now - h["seen"] > 5 * 60:
                h["progress"] = now  # reconnect: live pieces upload first, so give the backlog a fresh grace period
            h.setdefault("progress", now)  # a pre-timeout store gets one full grace period after upgrade
            h["seen"] = now  # repeating a hold does not mean older audio made progress, or rearm an expired hold
        else:
            h = {"at": at_ms, "since": now, "seen": now, "progress": now}
        db.put_kv(f"hold:{device}", h)
    if released:
        late_store.release(device)


def held(device: str) -> int | None:
    """Where finals wait (unix ms). The no-progress clock advances only as the phone repeats the hold.
    New older audio or a reconnect renews stale grace, within HOLD_MAX_S from this boundary's first set.
    Expiry is persisted: repeated uploads and restarts cannot rearm the same hold or repeat its warning."""
    with _holds:
        h = db.kv(f"hold:{device}")
        if not h or h.get("released"):
            return None
        if "since" not in h:
            h["since"] = h["seen"]
            db.put_kv(f"hold:{device}", h)
        if time.time() - h["since"] >= HOLD_MAX_S:
            h["released"] = "max"
            db.put_kv(f"hold:{device}", h)
            late_store.release(device)
            return None
        done = db.kv(f"finalized_to:{device}")
        if done and db.ms(done) >= h["at"]:
            return None  # already passed: late pieces cannot be put back in front of the reader
        if "progress" not in h:
            h["progress"] = time.time()
            db.put_kv(f"hold:{device}", h)
        if h["seen"] - h["progress"] < HOLD_STALE_S:
            return h["at"]
        h.update(released="stale", stale_s=HOLD_STALE_S)
        db.put_kv(f"hold:{device}", h)
    late_store.release(device)
    text = f"{device}：补传等了 {HOLD_STALE_S / 60:g} 分钟没有进展，先定稿；之后到的更早录音会补转写"
    log.warning("%s", text)
    # monitor.status runs in an AnyIO worker; ws.note schedules its broadcast on the tenant's event loop.
    if T().tg:
        try:
            anyio.get_current_task()
        except RuntimeError:
            anyio.from_thread.run_sync(ws.note, text, "warn")
        else:
            ws.note(text, "warn")
    else:
        ws.note(text, "warn")
    return None


def hold_expired(device: str) -> dict | None:
    """Why the queue stopped waiting, retained until the phone releases or replaces that hold."""
    h = db.kv(f"hold:{device}")
    return {"reason": "stale", "seconds": h["stale_s"]} if h and h.get("released") == "stale" else None


def hold_seen(device: str) -> float | None:
    """When a phone last said the device's hold (unix s)."""
    h = db.kv(f"hold:{device}")
    return h and h["seen"]


def hold_until(device: str) -> float | None:
    """The hold's total-life deadline (unix s), unchanged by reconnects or older-piece arrivals."""
    h = db.kv(f"hold:{device}")
    return h.get("since", h["seen"]) + HOLD_MAX_S if h else None


def piece_in(device: str):
    """A piece of the device came in (chunk()): its readers waiting in wait_piece() take it now."""
    if st := T().devices.get(device):
        st.piece_in.set()
        st.piece_in = anyio.Event()


@contextlib.contextmanager
def idle(device: str, queue: bool):
    """The device's queue reader (queue) hands out nothing more meanwhile: its final layer cuts from what it has
    (PipelineState.read_idle)."""
    st = T().devices.get(device) if queue else None
    if st:
        st.read_idle = True
    try:
        yield
    finally:
        if st:
            st.read_idle = False


async def wait_piece(device: str, queue: bool = False):
    """Until the device's next piece comes in, 1 s at most: an idle reader's poll (the edge reader picked up a
    question's last piece up to 1 s late, the device's voice ask waiting for it). queue: the device's queue reader."""
    st = T().devices.get(device)
    with idle(device, queue), anyio.move_on_after(1):
        await (st.piece_in.wait() if st else anyio.sleep(1))


async def stream(device: str, after: dt.datetime | None, edge_s: float | None = None, spent: dict | None = None):
    """(start time, samples) of one device in time order, from the piece holding `after` (its first piece when None),
    forever, each moment once (fresh). A piece arriving older than one already handed out is kept for playback but not
    streamed, except what it has past the end of all handed out (the rest is late: late_store.late_until). A phone that
    sends what is said now ahead of older audio holds the queue (hold()) until the older audio is in. edge_s: only the
    device's newest edge_s seconds (before its newest piece's end or the clock, whichever is later), for a reader of
    what is said now: older pieces, a backlog arriving, are skipped; such a reader is not the
    device's queue (read_to, queued). spent: the ms its pieces took to decode (decode_ms) and the seconds it handed out
    (fed_s) added to it (perf.piece)."""
    ms = int(after.timestamp() * 1000) if after else 0
    if edge_s is None:
        late_store.reset_reader(device, ms)
    p = db.conn().execute("SELECT * FROM pieces WHERE device = ? AND start_ms + seconds * 1000 > ? ORDER BY start_ms LIMIT 1",
                          (device, ms)).fetchone() if after else None  # None: from 0 all the same, and pieces_end would sort every piece
    # from `after` (or the piece holding it), not from the first piece there is now: that one may be held, older
    # audio after `after` still on its way (a pipeline started mid catch-up took 3 such pieces as late)
    at, lo, end = min(p["start_ms"] - 1, ms) if p else ms, 0, float(ms)
    taken = float(ms)  # where the pieces taken end, those that did not decode too (end: the samples handed out)
    decode_failures, waiting = 0, None

    async def wait_file(p, unreachable: bool = False):
        """The queue reader's piece not yet read whose file is gone: not read as silence (the cursor would move on, the
        final layer never transcribe it), waited on until the file is back (a directory briefly unavailable, a
        restore), the final layer cutting what it was fed meanwhile (idle). Said once per piece; a file deleted for
        good holds until its row goes. A draft reader passes over such a piece (the final layer has it). unreachable:
        its object could not be read (STORAGE=s3, the store down), waited on the same way."""
        nonlocal waiting
        if waiting != p["start_ms"]:
            waiting = p["start_ms"]
            log.warning("audio paused at %s: %s", waiting, "storage unreachable" if unreachable else "file missing")
            ws.note(f"{device}：对象存储读不到 {p['path']}，已暂停在这里；恢复后自动继续" if unreachable else
                    f"{device}：音频文件 {p['path']} 缺失，已暂停在这里；文件补上后自动继续", "warn")
        with idle(device, True):
            await anyio.sleep(GONE_RETRY_S)

    def unfed(x, s, end):
        """(start time, samples) of x, s to end (unix ms), less what the queue reader has as late audio already, each
        part's seconds added to spent (fed_s)."""
        ranges = [[s, end]] if edge_s is not None else late_store.subtract([[s, end]], db.processed(device, round(s), round(end), "late"))
        for a, b in ranges:
            y = x[round((a - s) * SR / 1000):round((b - s) * SR / 1000)]
            if len(y):
                perf.add(spent, fed_s=len(y) / SR)
                yield dt.datetime.fromtimestamp(a / 1000), y

    while True:
        if edge_s is None:
            # the reader came back for more, so the piece it had is done
            T().read_to[device], T().read_done[device] = at, taken
        else:
            last = db.conn().execute("SELECT start_ms + seconds * 1000 FROM pieces WHERE device = ? ORDER BY start_ms DESC LIMIT 1", (device,)).fetchone()
            lo = max(last[0] if last else 0, time.time() * 1000) - edge_s * 1000
        # the edge reader by the end (pieces_end: its last edge_s); by start (pieces_device), an idle device's reader
        # (at 0: nothing handed out yet) walked all its pieces each second
        h = held(device) if edge_s is None else None
        # a piece behind the reader too, when it ends past all taken: a recorder's new file starts with audio it sent before
        query = (f"SELECT * FROM pieces{' INDEXED BY pieces_end' if edge_s else ''} WHERE device = ? AND start_ms > ? "
                 f"AND (start_ms > ? OR {END_MS} > ?) AND start_ms + seconds * 1000 > ? ORDER BY start_ms LIMIT 1")
        args = (device, at - late_store.TAIL_MS, at, taken, lo)
        p = db.conn().execute(query, args).fetchone()
        if p is None or h is not None and p["start_ms"] >= h:
            await wait_piece(device, edge_s is None)
            continue  # idle readers never take a write lock
        # Save's late predicate and selection's cursor advance are serialized by SQLite. An upload
        # cannot slip between the SELECT and advancing the reader and disappear behind it unregistered.
        with db.tx() if edge_s is None else nullcontext(db.conn()) as t:
            p = t.execute(query, args).fetchone()
            if p is not None and h is not None and p["start_ms"] >= h:
                p = None
            if p is not None and edge_s is None:
                db.put_kv(f"read_to:{device}", max(at, p["start_ms"]), t)
                db.put_kv(f"read_end:{device}", round(max(taken, end_ms(p))), t)
        if p is None:
            await wait_piece(device, edge_s is None)
            continue
        stop = end_ms(p)
        past = (max(at, p["start_ms"]), max(taken, stop))  # at and taken once this piece is done with
        after_ms = taken if p["start_ms"] <= at else end  # one behind the reader: what it has before `taken` is late audio
        if p["seconds"] > WHOLE_S:
            if stop <= max(after_ms, ms, lo):
                at, taken = past  # adds nothing (fresh): not decoded, its file not opened
                continue
            if gone(p):  # piece_blocks would fail on it
                if edge_s is None:
                    await wait_file(p)
                else:
                    at, taken = past
                continue
            # Keep both decode and each read off the loop. The context owns temporary files;
            # cancellation/close releases them even while the consumer is waiting on ASR.
            with contextlib.ExitStack() as stack:
                with perf.timed(spent, "decode_ms"):
                    try:
                        blocks, skip = await anyio.to_thread.run_sync(
                            lambda: stack.enter_context(piece_blocks(p, max(after_ms, ms, lo))), limiter=threads.MEDIA)
                    except (MissingPiece, store.Unreachable) as exc:
                        if edge_s is None:
                            await wait_file(p, isinstance(exc, store.Unreachable))
                        else:
                            at, taken = past
                        continue
                    except (subprocess.TimeoutExpired, StoredDecodeError, DecoderTerminated) as exc:
                        # Entry decodes to disk before handing out any PCM. Later
                        # block/consumer failures must propagate outside this budget.
                        reason = "无进展" if isinstance(exc, subprocess.TimeoutExpired) else "失败"
                        decode_failures += 1
                        if decode_failures >= DECODE_ATTEMPTS:
                            log.warning("audio paused at %s after %d decode failures: %s", p["start_ms"], decode_failures, type(exc).__name__)
                            ws.note(f"{device}：音频解码连续 {DECODE_ATTEMPTS} 次{reason}，已暂停；请检查文件后重启服务器", "error")
                            # Keep the piece queued, without skipping audio or letting
                            # lasting() restart the same failing decode forever. A server
                            # restart retries from finalized progress with a fresh budget.
                            with idle(device, edge_s is None):
                                await anyio.sleep_forever()
                        log.warning("audio decode at %s failed (%d/%d): %s, retry in 60 s",
                                    p["start_ms"], decode_failures, DECODE_ATTEMPTS, type(exc).__name__)
                        ws.note(f"{device}：音频解码{reason}，60 s 后重试（{decode_failures}/{DECODE_ATTEMPTS}）", "warn")
                        with idle(device, edge_s is None):
                            await anyio.sleep(60)
                        continue
                    decode_failures = 0
                for_block = lambda: next(blocks, None)
                while (x := await anyio.to_thread.run_sync(for_block, limiter=threads.MEDIA)) is not None:
                    s = p["start_ms"] + skip * 1000 / SR
                    skip += len(x)
                    end = p["start_ms"] + skip * 1000 / SR
                    for item in unfed(x, s, end):
                        yield item
            at, taken = past
            continue
        try:
            with perf.timed(spent, "decode_ms"):
                # Preserve absence observed by the decoder. A restored file may already
                # exist again when this coroutine resumes. Never advance past that piece.
                got = await anyio.to_thread.run_sync(
                    lambda: fresh(p, after_ms, require_file=edge_s is None), limiter=threads.MEDIA)
        except (MissingPiece, store.Unreachable) as exc:
            if edge_s is None:
                await wait_file(p, isinstance(exc, store.Unreachable))
            else:
                at, taken = past
            continue
        at, taken = past
        if got is not None:
            s, x = got
            end = s + len(x) * 1000 / SR
            for item in unfed(x, s, end):
                yield item


def has_recording(conversation: dict, device: str | None) -> bool:
    """Whether any original audio is indexed for playback in this conversation's time span."""
    a_ms, b_ms = (round(dt.datetime.fromisoformat(conversation[k]).timestamp() * 1000) for k in ("start", "end"))
    # A partially covered export still needs silence for holes. Do not manufacture
    # an entirely silent file after expiry, or read another recorder instead.
    con = db.conn()
    if device is None:
        # With no known source, an unrelated device in the same time window
        # is not evidence that this conversation can be played.
        return False
    if con.execute("SELECT 1 FROM pieces WHERE device=? AND start_ms < ? AND start_ms+seconds*1000 > ? LIMIT 1",
                   (device, b_ms, a_ms)).fetchone():
        return True
    return con.execute(
        "SELECT 1 FROM conversation_audio WHERE conv_id=? AND start_ms < ? AND end_ms > ? LIMIT 1",
        (conversation["id"], b_ms, a_ms),
    ).fetchone() is not None


def _conv_audio_window(ca, offset: int, count: int, apply_gain: bool = True) -> np.ndarray | None:
    """Decode [offset, offset+count) samples from a per-conversation sealed Opus object (local or s3:)."""
    path = ca["path"]
    if not store.is_remote(path) and not store.local().exists(path):
        f = T().recordings / path
        if f not in T().gone:
            T().gone.add(f)
            log.warning("stored conversation audio missing: %s", f)
        return None
    dur_s = max(0.0, (ca["end_ms"] - ca["start_ms"]) / 1000.0)
    dev = ca["device"] or ""
    at = ca["start_ms"] + offset * 1000 / SR
    if dur_s <= WHOLE_S:
        body = store.of(path).read(path, 0, ca["size"])
        x = decode(body)
        if x is None:
            return None
        w = x[offset:offset + count]
        if not len(w):
            return None
        return gain.apply(w, dev, at) if (apply_gain and dev) else w
    seek = max(0, offset // SR - 2)
    with decoder_input(suffix=".opus") as src, tempfile.TemporaryFile() as pcm:
        done = 0
        while done < ca["size"]:
            chunk = store.of(path).read(path, done, min(ca["size"] - done, COPY_BYTES))
            if not chunk:
                break
            src.write(chunk)
            done += len(chunk)
        src.flush()
        args = ["ffmpeg", "-nostdin", "-v", "error", "-threads", "1", *(["-ss", str(seek)] if seek else []),
                "-i", src.name,
                "-af", f"aresample={SR}:first_pts=0,atrim=start_sample={offset - seek * SR},asetpts=PTS-STARTPTS",
                "-t", str(count / SR),
                "-f", "s16le", "-ac", "1", "-ar", str(SR), "pipe:1"]
        if decode_process(args, pcm):
            return None
        pcm.seek(0)
        raw = np.frombuffer(pcm.read(count * 2), np.int16)
        if not len(raw):
            return None
        return gain.apply(raw, dev, at) if (apply_gain and dev) else raw


def _audio_path_still_used(path: str) -> bool:
    return (
        db.conn().execute("SELECT 1 FROM pieces WHERE path = ? LIMIT 1", (path,)).fetchone() is not None
        or db.conn().execute("SELECT 1 FROM conversation_audio WHERE path = ? LIMIT 1", (path,)).fetchone() is not None
    )


def delete_unreferenced_audio(path: str, *, forget_store_row: bool = True) -> bool:
    """Safely delete an audio file/object ONLY if no DB rows in `pieces` or `conversation_audio` still point to it.

    For local files, acquires `_append` and the cross-process append lock and re-checks the DB
    so neither in-process `/api/chunks` uploads nor standalone `trim retention` processes can suffer a TOCTOU unlink race.
    """
    if not store.is_remote(path):
        with _append:
            if _audio_path_still_used(path):
                return False
            f = T().recordings / path
            with store.deletion_lock(f) as exists:
                if _audio_path_still_used(path):
                    return False
                if exists:
                    store.local().delete(path)
            if forget_store_row:
                with db.tx(durable=True) as t:
                    t.execute("DELETE FROM store_objects WHERE path = ?", (path,))
            return True
    if _audio_path_still_used(path):
        return False
    store.of(path).delete(path)
    if forget_store_row:
        with db.tx(durable=True) as t:
            t.execute("DELETE FROM store_objects WHERE path = ?", (seal.logical_path(path),))
    return True


def cut(a: dt.datetime, b: dt.datetime, fmt: str, device: str | None = None, placed: dict | None = None,
        cache: dict | None = None, apply_gain: bool = True, pad_ms: int = 200,
        use_conv_audio: bool = True) -> bytes | np.ndarray | None:
    """[a, b] (+pad_ms each side, default 0.2 s) of one device (any when None) as `fmt`, or None when no stored audio
    covers it: wav to be played (played(): a recorder's louder where it has no offset), played_s16le those samples as
    raw int16 bytes (used by conversation export to skip WAV framing), pcm the samples as the models get them
    (voiceprints: int16, float32 where an offset is set), s16le those as int16 bytes; all with each sample's offset
    (samples). Reads per-conversation sealed Opus objects (conversation_audio) when present and seamlessly falls back
    to legacy hourly/staging pieces for full backward compatibility."""
    a_ms, b_ms = int(a.timestamp() * 1000), int(b.timestamp() * 1000)
    at = a_ms - pad_ms
    need = int(((b - a).total_seconds() + 2 * pad_ms / 1000.0) * SR)
    if need <= 0:
        return None
    cut_end_ms = at + need * 1000 / SR
    parts = []  # (where in the cut, samples, device)

    # 1. Per-conversation sealed Opus objects (O(1) per-conversation archive), honoring full [at, cut_end_ms) pad span
    conv_objs = []
    if use_conv_audio:
        try:
            q_end = math.ceil(cut_end_ms)
            if device is None:
                conv_objs = db.conn().execute(
                    "SELECT * FROM conversation_audio WHERE start_ms < ? AND end_ms > ? ORDER BY start_ms, part",
                    (q_end, at),
                ).fetchall()
            else:
                conv_objs = db.conn().execute(
                    "SELECT * FROM conversation_audio WHERE (device = ? OR device IS NULL) AND start_ms < ? AND end_ms > ? ORDER BY start_ms, part",
                    (device, q_end, at),
                ).fetchall()
        except Exception:
            conv_objs = []

    for ca in conv_objs:
        off = round((ca["start_ms"] - at) * SR / 1000)
        total_samples = max(0, round((ca["end_ms"] - ca["start_ms"]) * SR / 1000))
        lo = max(0, -off)
        hi = min(total_samples, need - off)
        if lo >= hi:
            continue
        w = _conv_audio_window(ca, lo, hi - lo, apply_gain=apply_gain)
        if w is not None and len(w):
            parts.append((off + lo, w, ca["device"] or (device or "")))

    # 2. Legacy / unsealed pieces (fills uncovered ranges or serves legacy self-hosted stores verbatim)
    if device is None:
        pieces = db.conn().execute(
            "SELECT * FROM pieces WHERE start_ms <= ? AND start_ms + seconds * 1000 >= ? ORDER BY start_ms",
            (b_ms, a_ms)).fetchall()
    else:
        pieces = db.conn().execute(
            "SELECT * FROM pieces WHERE device = ? AND start_ms <= ? AND start_ms + seconds * 1000 >= ? ORDER BY start_ms",
            (device, b_ms, a_ms)).fetchall()
    cached_pieces = cache.setdefault("pieces" if apply_gain else "raw_pieces", {}) if cache is not None else None
    end = {}
    for p in pieces:
        if round((p["start_ms"] - at) * SR / 1000) >= need:
            break
        previous = end.get(p["device"], 0.0)
        if p["start_ms"] + p["seconds"] * 1000 <= previous:
            continue
        skip = max(0, round((previous - p["start_ms"]) * SR / 1000))
        if p["seconds"] <= WHOLE_S:
            key = (p["device"], p["start_ms"])
            if cached_pieces is not None and key in cached_pieces:
                full = cached_pieces[key]
                k = max(0, round((previous - p["start_ms"]) * SR / 1000))
                if full is None or k >= len(full):
                    continue
                start, x = p["start_ms"] + k * 1000 / SR, full[k:]
            else:
                if cached_pieces is not None and p["start_ms"] + p["seconds"] * 1000 > cut_end_ms - 500:
                    full = samples(p) if apply_gain else samples(p, apply_gain=False)
                    cached_pieces[key] = full
                    k = max(0, round((previous - p["start_ms"]) * SR / 1000))
                    if full is None or k >= len(full):
                        continue
                    start, x = p["start_ms"] + k * 1000 / SR, full[k:]
                else:
                    got = fresh(p, previous) if apply_gain else fresh(p, previous, apply_gain=False)
                    if got is None:
                        continue
                    start, x = got
            count = len(x)
        else:
            start = p["start_ms"] + skip * 1000 / SR
            count = max(0, round(p["seconds"] * SR) - skip)
            x = None
        end[p["device"]] = start + count * 1000 / SR
        off = round((start - at) * SR / 1000)
        # the piece's samples inside the cut; pieces.seconds is rounded to milliseconds: EOF, rather than that
        # metadata, decides a long file's end
        lo, hi = max(0, -off), need - off if x is None else min(count, need - off)
        if lo >= hi:
            continue
        if x is None:
            x = piece_window(p, skip + lo, hi - lo) if apply_gain else piece_window(p, skip + lo, hi - lo, apply_gain=False)
            if x is not None:
                end[p["device"]] = start + (lo + len(x)) * 1000 / SR
        else:
            x = x[lo:hi]
        if x is not None and len(x):
            parts.append((off + lo, x, p["device"]))
    if cached_pieces is not None:
        # Keep only pieces extending past the current window (bounded to pieces straddling the right edge,
        # including any overlapping pieces there, so cache size never grows with conversation length)
        stale = [k for k, v in cached_pieces.items()
                 if v is None or k[1] + len(v) * 1000 / SR <= cut_end_ms - 500]
        for k in stale:
            del cached_pieces[k]
    if not parts:
        return None
    if placed is not None:
        placed["first_ms"] = at + min(i for i, _, _ in parts) * 1000 / SR
    many = len({d for _, _, d in parts}) > 1  # no device asked for and two answered: each piece at its own device's gain
    play = many and fmt in ("wav", "played_s16le")
    x, free = np.zeros(need, np.int16 if play else np.result_type(*(y for _, y, _ in parts))), np.ones(need, bool)
    for i, y, d in parts:  # where two devices overlap, the first one's
        y = played([(at + i * 1000 / SR, y)], d) if play else y
        f = free[i:i + len(y)]
        x[i:i + len(y)][f] = y[f]
        free[i:i + len(y)] = False
    if placed is not None:
        pad = round(pad_ms * SR / 1000)
        placed["complete"] = not free[pad:need - pad].any()
    if fmt == "pcm":
        return x
    if fmt == "s16le":
        return gain.to16(x, parts[0][2] if not many else None).tobytes()
    out = x if many else played([(at, x)], parts[0][2])
    if fmt == "played_s16le":
        return gain.to16(out).tobytes()
    return wav(out)


def wav(x: np.ndarray) -> bytes:
    out = io.BytesIO()
    with wave.open(out, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(gain.to16(x).tobytes())  # int16 already when played()
    return out.getvalue()


LISTEN_BACK_S = 30  # a listener asking from further back than this before a device's newest audio skips ahead


def newer(device: str, after: int | None) -> tuple[int, int, np.ndarray] | None:
    """For listening in on a device: its pieces starting after `after` (unix ms; None: its newest piece only), within
    LISTEN_BACK_S of its newest audio (a page back from the background, a backlog arriving), back to back and played();
    with the first one's start and the last one's (the next `after`); each moment once (fresh), also across calls: what
    the pieces up to `after` covered is not sent again. None when there is none."""
    last = db.conn().execute("SELECT start_ms, seconds FROM pieces WHERE device = ? ORDER BY start_ms DESC LIMIT 1", (device,)).fetchone()
    if last is None:
        return None
    lo = last["start_ms"] + last["seconds"] * 1000 - LISTEN_BACK_S * 1000
    ps = db.conn().execute("SELECT * FROM pieces WHERE device = ? AND start_ms > ? AND start_ms + seconds * 1000 > ? ORDER BY start_ms",
                           (device, last["start_ms"] - 1 if after is None else after, lo)).fetchall()
    end, xs = covered(device, after) if after is not None else 0.0, []
    for p in ps:
        if got := fresh(p, end):
            end = got[0] + len(got[1]) * 1000 / SR
            xs.append(got)
    return (round(xs[0][0]), ps[-1]["start_ms"], played(xs, device)) if xs else None


if __name__ == "__main__":  # the stream's order, resume point and late pieces, on synthetic tones
    DIR = Path(tempfile.mkdtemp())
    db.open_db(DIR / "t.db")
    tone = lambda s: subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"sine=f=440:d={s}", "-c:a", "libopus", "-f", "ogg", "pipe:1"],
                                    capture_output=True, check=True).stdout
    M = lambda m: int(dt.datetime(2026, 10, 2, 10, m).timestamp() * 1000)
    for m in (0, 1, 5):  # 10:00, 10:01, a gap, 10:05
        assert save("phone", M(m), tone(60), "audio/ogg") > 59
    assert save("phone", M(9), b"not audio", "audio/ogg") is None
    assert (DIR / f"rejected/phone/{M(9)}.ogg").read_bytes() == b"not audio", "an undecodable piece's bytes are kept"
    assert 0 < save("phone", M(8), tone(0.02), "audio/ogg") < 0.1, "a 20 ms piece is audio too"
    db.conn().execute("DELETE FROM pieces WHERE start_ms = ?", (M(8),))
    files = [p.relative_to(DIR).as_posix() for p in (DIR / "chunks").rglob("*.ogg")]
    assert files == ["chunks/phone/2026-10-02/10.ogg"], files
    # how pieces sound (no content): ffmpeg's sine is at 1/8 of full scale (-21 dBFS RMS); 50 Hz is hum, 440 Hz is not
    i = np.arange(2 * SR)
    hum = (0.25 * 32767 * np.sin(2 * np.pi * 50 * i / SR)).astype(np.int16)
    assert health(hum)[:2] == (-15.1, -15.1), health(hum)
    assert health((0.25 * 32767 * np.sin(2 * np.pi * 440 * i / SR)).astype(np.int16))[1] < -60, "440 Hz is not hum"
    broken = hum.copy()
    broken[1000:1800], broken[5000:5100], broken[9000:9010], broken[9500] = 0, 0, 32767, -32768
    assert health(broken)[2:] == (50, 11), "50 ms of zero runs >= 10 ms (the 6 ms one does not count), 11 full-scale samples"
    assert health(np.zeros(1, np.int16)) == (-120.3, -120.3, 0, 0)
    p = db.conn().execute("SELECT * FROM pieces WHERE start_ms = ?", (M(0),)).fetchone()
    assert abs(p["rms"] + 21.1) < 0.3 and p["hum"] < -60 and p["zero_ms"] == p["full"] == 0, dict(p)
    assert 0 <= time.time() * 1000 - p["received_ms"] < 60_000, "when it came"
    m = minutes("phone", M(0), M(2))
    assert [r["t"][11:16] for r in m] == ["10:00", "10:01"] and m[0]["s"] > 59 and abs(m[0]["rms"] + 21.1) < 0.3, m
    assert m[0]["lag_s"] > 3600, "arrived long after (this test runs after 2026-10-02 10:01)"
    db.conn().execute("UPDATE pieces SET rms = -40, hum = -40, zero_ms = 1500, full = 3, received_ms = start_ms + 61000 WHERE start_ms = ?", (M(1),))
    assert minutes("phone", M(1), M(2))[0] | {"t": 0, "s": 0} == {"t": 0, "s": 0, "rms": -40.0, "hum": -40.0, "zero_s": 1.5, "full": 3, "lag_s": 1.0}
    assert arrival("phone")["lag_s"] > 3600 and arrival("nobody") is None
    x = np.arange(16000, dtype=np.int16)
    assert len(unpad(x)) == 16000 - AAC_DELAY - AAC_FRAME // 2 and unpad(x)[0] == AAC_DELAY, "AAC: the encoder's delay and half a frame go"
    assert len(unpad(x[:3000])) == 3000, "too short to hold both: left alone"
    # an iPhone piece of n = 16333 samples (not whole frames). Apple's encoder puts 2112 samples before them; ffmpeg's
    # puts 1024, so 1088 of silence in front stand in for the rest (aac_at, Apple's own, exists only on a Mac)
    aac = subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=f=440:r=16000", "-af", "atrim=end_sample=16333,adelay=1088S",
                          "-c:a", "aac", "-b:a", "24k", "-f", "adts", "pipe:1"], capture_output=True, check=True).stdout
    assert len(decode(aac)) == 19 * AAC_FRAME, len(decode(aac))  # 2112 + 16333, padded to whole frames
    assert save("iphone", M(20), aac, "audio/aac", n=16333) == 16333 / SR
    assert len(samples(db.conn().execute("SELECT * FROM pieces WHERE start_ms = ?", (M(20),)).fetchone())) == 16333
    assert len(decode(aac, aac=True)) == len(decode(aac)) - AAC_DELAY - AAC_FRAME // 2, "no n: unpadded as before"

    async def take(after, n, device="phone"):
        out, s = [], stream(device, after)
        async for t, x in s:
            out.append(t.minute)
            if len(out) == n:
                break
        await s.aclose()
        return out
    assert anyio.run(take, None, 3) == [0, 1, 5]
    assert anyio.run(take, dt.datetime(2026, 10, 2, 10, 1, 30), 2) == [1, 5], "resumes from the piece holding `after`"
    assert queued("phone") == 1, "the last piece handed out counts until the reader comes back"
    assert save("iphone", M(2), tone(30), "audio/aac") > 29  # another device, inside phone's gap
    assert anyio.run(take, None, 1, "iphone") == [2], "each device streams on its own"
    db.put_kv("finalized_to:phone", "2026-10-02T10:06:00")
    assert devices() == ["iphone", "phone"] and pending(set()) == ["iphone"], "phone done, iphone has none finalized"
    assert pending({"iphone"}) == [], "a device whose pipeline runs is not asked about"
    db.conn().execute("INSERT INTO pieces (device, start_ms, seconds, path) VALUES ('import', ?, 10800, 'x')", (M(0),))  # one 3 h file
    db.put_kv("finalized_to:import", "2026-10-02T11:30:00")  # a restart 1.5 h into it: the rest is still to do
    assert pending({"iphone"}) == ["import"], "a piece hours long counts to its end"
    db.conn().execute("DELETE FROM pieces WHERE device = 'import'")
    assert cut(dt.datetime(2026, 10, 2, 10, 2, 5), dt.datetime(2026, 10, 2, 10, 2, 6), "s16le", "phone") is None
    left, end = backlog("phone", dt.datetime(2026, 10, 2, 10, 1, 30))
    assert 89 < left < 91 and end == dt.datetime(2026, 10, 2, 10, 6), (left, end)  # 30 s of 10:01 + all of 10:05
    assert len(cut(dt.datetime(2026, 10, 2, 10, 0, 59), dt.datetime(2026, 10, 2, 10, 1, 1), "s16le")) > 2 * SR * 2
    with wave.open(io.BytesIO(cut(dt.datetime(2026, 10, 2, 10, 0, 59), dt.datetime(2026, 10, 2, 10, 1, 1), "wav", "phone"))) as w:
        assert w.getframerate() == SR and abs(w.getnframes() - 2.4 * SR) < 2, w.getnframes()
    # played louder: a recorder's WAV PLAY_GAIN_DB up, its s16le (voiceprints) and samples() (the pipeline) as stored
    for d in ("LR-P3-TEST", "D3200-TEST"):
        assert save(d, M(30), tone(10), "audio/ogg") > 9
    a_, b_ = dt.datetime(2026, 10, 2, 10, 30, 2), dt.datetime(2026, 10, 2, 10, 30, 6)
    rms = lambda y: 20 * np.log10(np.sqrt((y.astype(float) ** 2).mean()))
    for d, up in (("LR-P3-TEST", PLAY_GAIN_DB), ("D3200-TEST", 0)):
        raw = np.frombuffer(cut(a_, b_, "s16le", d), np.int16)
        with wave.open(io.BytesIO(cut(a_, b_, "wav", d))) as w:
            y = np.frombuffer(w.readframes(w.getnframes()), np.int16)
        assert len(y) == len(raw) and abs(rms(y) - rms(raw) - up) < 0.05, (d, rms(y) - rms(raw))
        p = db.conn().execute("SELECT * FROM pieces WHERE device = ?", (d,)).fetchone()
        assert np.array_equal(raw, samples(p)[round(1.8 * SR):round(1.8 * SR) + len(raw)]), "s16le: the stored samples"
        assert abs(rms(newer(d, None)[2]) - rms(samples(p)) - up) < 0.05, "listening: the same gain"
    f = T().recordings / p["path"]  # D3200-TEST's file gone: no audio there (a 404), warned of once, nothing raised
    f.rename(f.with_suffix(".away"))
    assert cut(a_, b_, "s16le", d) is None and cut(a_, b_, "wav", d) is None and f in T().gone
    f.with_suffix(".away").rename(f)
    db.conn().execute("DELETE FROM pieces WHERE start_ms = ?", (M(30),))

    async def pieces(after, got):  # the stream's pieces into got, one at a time as it hands them out
        s = stream("phone", after)
        try:
            async for t, x in s:
                await got.send(t)
        finally:
            await s.aclose()

    async def next_in(got, s: float):  # the next piece within s seconds, None when the stream holds it back
        with anyio.move_on_after(s):
            return (await got.receive()).minute

    async def held_back():  # 10:05 came first, the phone still has older audio: 10:03 is to go before it
        send, got = anyio.create_memory_object_stream()
        db.put_kv("finalized_to:phone", None)  # the earlier pending() check's completed recording is not this reader
        hold("phone", M(5))
        with send, got:
            async with anyio.create_task_group() as tg:
                tg.start_soon(pieces, None, send)
                out = [await next_in(got, 5) for _ in range(2)]
                assert out == [0, 1] and await next_in(got, 2.5) is None, "10:05 waits"
                assert save("phone", M(3), tone(60), "audio/ogg") > 59
                out.append(await next_in(got, 5))
                assert out == [0, 1, 3] and await next_in(got, 2.5) is None, "still held"
                hold("phone", None)
                out.append(await next_in(got, 5))
                assert out == [0, 1, 3, 5], out
                tg.cancel_scope.cancel()
    anyio.run(held_back)
    hold("phone", M(5))
    assert held("phone") == M(5) and anyio.run(take, dt.datetime(2026, 10, 2, 10, 4), 1, "iphone") == [20], "a hold is the device's own"

    async def started_held():  # the reader starts while all there is after `after` is held: older audio still goes first
        send, got = anyio.create_memory_object_stream()
        with send, got:
            async with anyio.create_task_group() as tg:
                tg.start_soon(pieces, dt.datetime(2026, 10, 2, 10, 4), send)
                assert await next_in(got, 1.5) is None, "10:05 is held"
                assert save("phone", M(4) + 30_000, tone(20), "audio/ogg") > 19  # 10:04:30, after `after`, before 10:05
                t = await got.receive()
                tg.cancel_scope.cancel()
        return t
    assert anyio.run(started_held) == dt.datetime(2026, 10, 2, 10, 4, 30), "not passed over for the held piece"
    db.put_kv("hold:phone", {"at": M(5), "seen": time.time() - HOLD_MAX_S - 1})
    assert held("phone") is None, "a hold not said again for HOLD_MAX_S is let go"
    assert anyio.run(take, dt.datetime(2026, 10, 2, 10, 4), 2) == [4, 5]
    async def gone_held():  # a piece's file missing: the stream holds on it (the cursor stays), goes on once the file is back
        global GONE_RETRY_S
        GONE_RETRY_S = 0.3
        for m in (40, 41):
            assert save("ghost", M(m), tone(20), "audio/ogg") > 19
        f = T().recordings / db.conn().execute("SELECT path FROM pieces WHERE device = 'ghost'").fetchone()["path"]
        f.rename(f.with_suffix(".away"))
        send, got = anyio.create_memory_object_stream()
        with send, got:
            async with anyio.create_task_group() as tg:
                async def ghost():
                    s = stream("ghost", None)
                    try:
                        async for t, x in s:
                            await send.send(t)
                    finally:
                        await s.aclose()
                tg.start_soon(ghost)
                assert await next_in(got, 1.5) is None, "a missing file is not read as silence"
                f.with_suffix(".away").rename(f)
                assert [await next_in(got, 5) for _ in range(2)] == [40, 41], "heard once the file is back"
                tg.cancel_scope.cancel()
    anyio.run(gone_held)
    print("ok")
