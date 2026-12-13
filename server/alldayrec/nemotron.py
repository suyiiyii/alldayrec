"""Optional CPU diarization of final ASR pieces with word times. No speaker state crosses a piece
boundary here: the conversation diarist matches the local tracks to names and earlier speakers.
NVIDIA Nemotron 3 Diarization, DimQ1 ONNX export (OpenMDW-1.1). See THIRD_PARTY_NOTICES.md.
"""
import http.client
import itertools
import json
import logging
import os

import numpy as np

from alldayrec import infer, transcript
from alldayrec.segmenter import SR

log = logging.getLogger(__name__)
BASE = "https://huggingface.co/DimQ1/nemotron-3-diarization-onnx/resolve/abdef3b34628e38018558aeb701478c9a67458f8/fp32/"
FRONT, STEP, CONFIG = "diar_frontend.onnx", "diar_step.onnx", "diar_config.json"
FILES = (
    (FRONT, "d989c70605b36e3a1ccbf9c49d50f4c6e7ef9cb70a9a4688531f47e29619751b"),
    (STEP, "68554eace8707f3138f619652c2410cf85e57ef4475e0c7ea875f5bd8f0f71fb"),
    (CONFIG, "c9ca962306f145b4ddd7f74399cbbae6c37f4435364a6489a97b4ba1056791e3"),
)
# Offline geometry of this export. One encoder frame covers eight 10 ms mel frames.
CHUNK, RIGHT, FIFO, CACHE = 340, 40, 40, 264


def load(segment):
    """Only the main server loads these files, even with INFER_URL. segment is Compute.segment."""
    engine = os.getenv("DIAR_ENGINE") or "legacy"
    if engine == "legacy":
        return None
    if engine != "nemotron":
        raise SystemExit("DIAR_ENGINE must be legacy or nemotron")
    for name, sha in FILES:
        path = infer.DIR / name
        if not path.is_file():
            log.info("models: downloading %s", name)
            try:
                infer.download(BASE + name, path, sha)
            except (OSError, RuntimeError, http.client.IncompleteRead) as exc:
                raise SystemExit(f"could not fetch {name} from {BASE}{name} ({type(exc).__name__}). "
                                 f"Place the pinned model in {infer.DIR} or set DIAR_ENGINE=legacy.") from None
        if infer.sha(path) != sha:
            raise SystemExit(f"{path} has another sha256; expected {sha} from {BASE}{name}")
    silence = np.asarray(json.loads((infer.DIR / CONFIG).read_text())["silence_embed"], np.float32)
    return Engine(infer.session(FRONT, 1), infer.session(STEP, 1), silence, segment)


def _compress(emb, probs, silence):
    """Arrival-order speaker cache: keep the best solo frames, ordered by speaker then time.
    A small boost for new frames and two quotas per speaker stop a long monologue evicting the others.
    """
    off = np.maximum(1 - probs, .25)
    score = np.log(np.maximum(probs, .25) / off) + np.log(off).sum(1, keepdims=True) + np.log(2.)
    active = probs > .5
    strong = active & (score > 0)
    score[~np.where(strong.sum(0) >= 16, strong, active)] = -np.inf
    score[CACHE:] += .05
    ranks = np.argsort(np.argsort(-score, axis=0, kind="stable"), axis=0)
    score += ((ranks < 24) * 2 + (ranks < 48)) * np.log(2.)
    # One silence separator per speaker, then pad unused slots with silence as well.
    flat = np.column_stack((score.T, np.full(8, np.inf))).ravel()
    best = np.argsort(-flat, kind="stable")[:CACHE]
    ids = np.sort(best[flat[best] > -np.inf]) % (len(emb) + 1)
    ids = np.pad(ids, (0, CACHE - len(ids)), constant_values=len(emb))
    return np.vstack((emb, silence))[ids], np.vstack((probs, np.zeros(8, np.float32)))[ids]


class Engine:
    def __init__(self, frontend, step, silence, segment):
        self.frontend, self.step, self.silence, self.segment = frontend, step, silence, segment

    def frames(self, x):
        """16 kHz samples at int16 scale -> probability of each of 8 tracks every 10 ms."""
        n = len(x) // 160
        y = x.astype(np.float32) / 32768
        y[1:] -= .97 * y[:-1]
        mel = self.frontend.run(None, {"audio": np.pad(y, 256)[None]})[0][:, :n]
        mel = np.pad(mel, ((0, 0), (0, -n % 8), (0, 0)))
        # Short final pieces fit in a single forward pass. Avoid a cache boundary
        # (and a second pass over the look-ahead) near the end of a short exchange.
        chunk = 500 if mel.shape[1] <= 500 * 8 else CHUNK
        anchors = recent = np.empty((0, 512), np.float32)
        saved = np.empty((0, 8), np.float32)
        parts = []
        for i in range(0, mel.shape[1], chunk * 8):
            memory = np.vstack((anchors, recent))
            window = mel[:, i:i + (chunk + RIGHT) * 8]
            emb, probs, pooled = self.step.run(None, {"features": window, "cache_embeds": memory[None]})
            parts.append(probs[0, len(memory) * 8:(len(memory) + chunk) * 8].copy())
            if i + chunk * 8 >= mel.shape[1]:
                break
            # Look-ahead is re-read next step. Compressed frames retain their original probabilities.
            history = np.vstack((memory, emb[0, :chunk]))
            recent = history[-FIFO:]
            anchors = history[:-FIFO]
            scores = np.vstack((saved, pooled[0, len(saved):len(anchors)]))
            anchors, saved = _compress(anchors, scores, self.silence)
        q = np.vstack(parts)[:n]
        if q.shape != (n, 8) or not np.isfinite(q).all() or q.min() < 0 or q.max() > 1:
            raise ValueError("invalid Nemotron frame probabilities")
        return q

    def __call__(self, x, times, trace=None):
        """times: ordered word bounds in ms, on the unsqueezed audio clock."""
        q = self.frames(x)
        t = np.arange(len(q)) * 10 + 5
        raw = _means(t, q, times)
        review = bool(np.mean(raw.max(1) < .5) >= .5)
        if trace is not None:
            # Keep the original word scores even if the second pass abstains or fails.
            top = np.argsort(-raw, axis=1, kind="stable")[:, :2]
            trace.top2 = [[(int(k), round(float(scores[k]), 3)) for k in ids] for scores, ids in zip(raw, top)]
            trace.pyannote_reviewed = review
        if review:
            t, q = _review(x, self.segment)
            if not np.isfinite(q).all() or q.max() < .5:
                return None
        else:
            q = _smooth(q)
        return assign(t, q, times, trace)


def _review(x, segment):
    """Weak piece: pyannote's three local channels permute between overlapping 10 s windows.
    Match on shared speech before averaging, tapering the window edges.
    """
    n = transcript.SEG_N
    grid = np.arange(10, len(x) * 1000 / SR, 20)
    total, weights = np.zeros((len(grid), 3)), np.zeros(len(grid))
    last = max(0, len(x) - n)
    for a in [*range(0, last, n // 2), last]:
        p = np.exp(segment(x[a:a + n]))
        p = (p / p.sum(1, keepdims=True)) @ transcript.SEG_MAP
        t = (a + np.arange(len(p)) * transcript.SEG_SHIFT + transcript.SEG_FIELD // 2) * 1000 / SR
        start = a * 1000 / SR
        ix = np.flatnonzero((grid >= start) & (grid < start + 10000))
        frame = np.column_stack([np.interp(grid[ix], t, v) for v in p.T])
        w = np.maximum(.04, 1 - ((grid[ix] - start - 5000) / 5000) ** 2)
        sim = total[ix].T @ (w[:, None] * frame)
        order = max(itertools.permutations(range(3)), key=lambda order: sum(sim[j, k] for j, k in enumerate(order)))
        total[ix] += w[:, None] * frame[:, order]
        weights[ix] += w
    return grid, total / weights[:, None]


def _runs(labels):
    bounds = [0, *(np.flatnonzero(np.diff(labels)) + 1), len(labels)]
    return zip(bounds, bounds[1:])


def _smooth(q):
    """Suppress a weak run of at most 800 ms between two confident runs of the same voice.
    Strong short answers survive even when both neighbours agree. Units are 10 ms frames.
    """
    top = np.where(q.max(1) >= .5, q.argmax(1), -1)
    runs = [(i, j, top[i], q[i:j, top[i]].mean()) for i, j in _runs(top) if top[i] >= 0 and j - i >= 16]
    out = q.copy()
    for (l, f, a, left), (i, j, b, mid), (s, e, c, right) in zip(runs, runs[1:], runs[2:]):
        if (a == c and a != b and j - i <= 80 and min(f - l, e - s) >= 50 and max(i - f, s - j) <= 50
                and min(left, right) >= .85 and mid < .75):
            out[i:j, a] = q[i:j, b]
            out[i:j, b] = 0
    return out


def _means(t, q, times):
    lo, hi = np.searchsorted(t, times).T
    summed = np.vstack((np.zeros(q.shape[1]), q.cumsum(0, dtype=np.float64)))
    values = (summed[hi] - summed[lo]) / np.maximum(1, hi - lo)[:, None]
    empty = hi == lo
    values[empty] = q[np.minimum(len(q) - 1, lo[empty])]
    return values


def assign(t, q, times, trace=None):
    """Project tracks onto whole words. A competing voice in overlap must have some solo speech
    to take a word from the continuing speaker at an uninterrupted word boundary.
    """
    tracks = _means(t, q, times).argmax(1)
    out = tracks.copy()
    for i, j in _runs(tracks):
        if not i or j == len(tracks) or tracks[i - 1] != tracks[j]:
            continue
        if times[j - 1, 1] - times[i, 0] > 1000 or times[i, 0] - times[i - 1, 1] > 40:
            continue
        lo, hi = np.searchsorted(t, [times[i, 0], times[j - 1, 1]])
        prev, cur = q[lo:hi, tracks[i - 1]], q[lo:hi, tracks[i]]
        if len(prev) and prev.mean() >= .50 and np.count_nonzero((cur > .5) & (prev < .30)) * (t[1] - t[0]) < 80:
            out[i:j] = tracks[i - 1]
    if trace is not None:
        smoothed = not trace.pyannote_reviewed and any(k != scores[0][0] for k, scores in zip(tracks, trace.top2 or []))
        trace.adjusted = smoothed or not np.array_equal(tracks, out)
    return out.tolist()
