"""A window's engine sentences become rows: the turns already final clipped off, speakers labelled by the diarist, the
final rows of a span, and how drafts and live analyses line up with them."""
import datetime as dt
import inspect
import logging
import os
from dataclasses import dataclass
from functools import cache

import numpy as np

from alldayrec import compute, infer
from alldayrec.diarist import distinct_tracks
from alldayrec.segmenter import SR, sample_edge


log = logging.getLogger("live")

TURN_GAP_S = float(os.environ.get("TURN_GAP_S", "1.0"))  # same speaker, closer than this: one final row; 0 keeps the engine's sentences as rows
EDGE_S = 3.0                               # rows touching the window edges may be cut: left to the next pass


# Two people in one engine sentence (#419: a quick back-and-forth the engine keeps as one), by voice (split_voice):
# 1.5 s voiceprints every 0.5 s over a sentence of 3 s or more; where the windows in the SPLIT_CTX_S before a time and
# those in the SPLIT_CTX_S after it are least alike, under SPLIT_COS, it is cut at the nearest word and each part
# labelled (and cut) on its own. 0: never cut
SPLIT_COS = float(os.environ.get("SPLIT_COS", "0.35"))
SPLIT_WIN_S, SPLIT_HOP_S, SPLIT_CTX_S = 1.5, 0.5, 3.0
SPLIT_MIN_S = 1.0  # a part shorter than this (the word nearest the change is far from it): no cut
# First, by turns (SPLIT_TURNS): where pyannote-segmentation-3.0 (infer.SEG) hears its local speaker change in a
# sentence of TURN_MIN_S or more, cut at the nearest word gap; a part under TURN_PART_S joins its neighbour, and a cut
# stays only where the voiceprints of the <= 3 s before it and the <= 3 s after it are under TURN_VCOS. Then split_voice
# on each part at TURN_COS, for the long turns pyannote misses. A quick 「对啊」 between two of one person's clauses is too
# short for 1.5 s windows: of the #419 GT's turns under 1.5 s split_voice alone cuts 31% in place, this 54%, with 4.6%
# of one-person sentences cut (3.3% before). Measured on that GT (578 spans of 5 reviewed recordings), 7 hand-labelled
# rows and 3491 spans of a week of recordings (silver: engine and voiceprint agreeing): see PR #288.
SPLIT_TURNS = os.environ.get("SPLIT_TURNS", "1") != "0"  # 0: by voice only, as before PR #288
TURN_MIN_S, TURN_PART_S, TURN_VCOS, TURN_COS = 1.0, 0.25, 0.25, 0.3
TURN_ACT, TURN_RUN_S, TURN_JOIN_S = 0.5, 0.15, 0.5  # a frame's speaker: the local one >= TURN_ACT; runs under TURN_RUN_S dropped
SEG_N, SEG_SHIFT, SEG_FIELD = 10 * SR, 270, 991  # pyannote's 10 s chunk; its frames' step and receptive field (samples)
SEG_FRAMES = (SEG_N - SEG_FIELD) // SEG_SHIFT + 1  # 589 frames a chunk
# the 7 powerset classes (none, 1, 2, 3, 1+2, 1+3, 2+3) -> each local speaker's probability
SEG_MAP = np.array([[0, 0, 0], [1, 0, 0], [0, 1, 0], [0, 0, 1], [1, 1, 0], [1, 0, 1], [0, 1, 1]], np.float32)


CLIP_JITTER_MS = 300  # a re-cut turn's start moves about this much between passes


def clip_turns(segs: list[dict], since_s: float) -> list[dict]:
    """The previous pass finalized every turn starting before `since` (its `to` is the start of the first
    turn it left out), so those are dropped here, whole: keeping the part after `since` re-emitted the
    sentence of a speaker overlapping the cut turn (phone case 09-29 13:12). Only a turn starting within
    the re-cut jitter of `since` is kept, clipped to it."""
    out = []
    for g in segs:
        if g["start_ms"] < since_s * 1000 - CLIP_JITTER_MS or g["end_ms"] <= since_s * 1000 + 200:
            continue
        if g["start_ms"] < since_s * 1000:
            g = {**g, "start_ms": int(since_s * 1000)}
        out.append(g)
    return out


def _part(g: dict, words: list[dict]) -> dict:
    return {**g, "start_ms": words[0]["start_ms"], "end_ms": words[-1]["end_ms"], "text": "".join(w["text"] for w in words), "words": words}


@cache
def _seg():
    return infer.session(infer.SEG, 1)


def segment(x: np.ndarray) -> np.ndarray:
    """int16 samples, at most SEG_N (padded to it) -> pyannote's frames: log-probabilities of its 7 powerset classes,
    (SEG_FRAMES, 7) float32. Compute.segment in this process."""
    y = np.pad(x.astype(np.float32) / 32768, (0, SEG_N - len(x)))
    return _seg().run(None, {"x": y[None, None]})[0][0]


def turns(x: np.ndarray, a: float, b: float, segment=segment) -> list[float]:
    """Times (s) in (a, b) of x where pyannote's dominant local speaker changes: one 10 s chunk centred on a shorter
    span, else chunks every 5 s and one ending at b; within a chunk, a frame's speaker is the local one at TURN_ACT or
    more, its runs (gaps under TURN_JOIN_S bridged) under TURN_RUN_S dropped; each change comes from the chunk whose
    middle is nearest it. segment: the frames of a chunk (Compute.segment: here, or the infer service)."""
    starts = [a] if b - a <= 10 else [*np.arange(a, b - 10, 5.0), b - 10]
    mids = np.array([(c0 + min(b, c0 + 10)) / 2 for c0 in starts])
    out = set()
    for k, c0 in enumerate(starts):
        c1 = min(b, c0 + 10)
        s0 = max(0, min(len(x) - SEG_N, int((c0 + c1) / 2 * SR) - SEG_N // 2))
        p = np.exp(segment(x[s0:s0 + SEG_N]))
        p = (p / p.sum(1, keepdims=True)) @ SEG_MAP
        ts = (s0 + np.arange(len(p)) * SEG_SHIFT + SEG_FIELD // 2) / SR
        runs = []  # [speaker, first, last frame time]
        for t, q in zip(ts, p):
            if not c0 <= t < c1 or q.max() < TURN_ACT:
                continue
            if runs and runs[-1][0] == q.argmax() and t - runs[-1][2] < TURN_JOIN_S:
                runs[-1][2] = t
            else:
                runs.append([q.argmax(), t, t])
        runs = [r for r in runs if r[2] - r[1] >= TURN_RUN_S]
        cs = [(r[2] + q[1]) / 2 for r, q in zip(runs, runs[1:]) if r[0] != q[0]]
        out |= {round(t, 3) for t in cs if np.abs(mids - t).argmin() == k}  # a chunk's edges hear badly: the most central one decides
    return sorted(out)


def split_speakers(g: dict, x: np.ndarray, embed, turns=None) -> list[dict]:
    """g as the parts different people said: at the changes turns(x, a, b) finds (None: none) the voiceprints
    agree with, then each part by voice (split_voice); [g] when it has no words to cut at."""
    words = g.get("words") or []
    a, b = g["start_ms"] / 1000, g["end_ms"] / 1000
    if turns is None or len(words) < 2 or b - a < TURN_MIN_S or not all(w.get("text") for w in words):
        return split_voice(g, x, embed)
    gaps = [(words[k - 1]["end_ms"] + words[k]["start_ms"]) / 2000 for k in range(1, len(words))]
    ks = sorted({min(range(len(gaps)), key=lambda j: abs(gaps[j] - t)) + 1 for t in turns(x, a, b)})
    parts = [words[i:k] for i, k in zip([0] + ks, ks + [len(words)])]
    j = 0
    while len(parts) > 1 and j < len(parts):  # a part too short to be a turn joins the one before it (the first: after)
        if parts[j][-1]["end_ms"] - parts[j][0]["start_ms"] < TURN_PART_S * 1000:
            i = max(j - 1, 0)
            parts[i:i + 2] = [parts[i] + parts[i + 1]]
        else:
            j += 1

    def edge(ws, end):  # the voiceprint of a part's last (end) or first <= 3 s; None under 0.1 s of audio
        p, q = (max(ws[0]["start_ms"], ws[-1]["end_ms"] - 3000), ws[-1]["end_ms"]) if end else (ws[0]["start_ms"], min(ws[-1]["end_ms"], ws[0]["start_ms"] + 3000))
        y = x[max(0, int(p * SR / 1000)):int(q * SR / 1000)]
        return embed(y) if len(y) >= SR // 10 else None
    keep = parts[:1]
    for p in parts[1:]:
        l, r = edge(keep[-1], True), edge(p, False)
        if l is not None and r is not None and float(l @ r) >= TURN_VCOS:  # one voice after all: no cut here
            keep[-1] = keep[-1] + p
        else:
            keep.append(p)
    return [q for p in keep for q in split_voice(_part(g, p) if len(keep) > 1 else g, x, embed, TURN_COS)]


def split_voice(g: dict, x: np.ndarray, embed, cos: float = None) -> list[dict]:
    """g cut where two people's voices meet (SPLIT_COS, or cos), each part cut again while it is long enough; [g] when
    it has no words to cut at."""
    return _split_voice(g, x, embed, SPLIT_COS if cos is None else cos, {})


def _split_voice(g: dict, x: np.ndarray, embed, cos: float, windows: dict[int, np.ndarray]) -> list[dict]:
    words = g.get("words") or []
    a, b = g["start_ms"] / 1000, g["end_ms"] / 1000
    if cos <= 0 or len(words) < 2 or b - a < 2 * SPLIT_WIN_S or not all(w.get("text") for w in words):
        return [g]
    start, stop, _ = slice(int(a * SR), int(b * SR)).indices(len(x))
    y = x[start:stop]
    w, h = int(SPLIT_WIN_S * SR), int(SPLIT_HOP_S * SR)
    starts = list(range(0, len(y) - w + 1, h))
    if not starts:
        return [g]
    if starts[-1] != len(y) - w:
        starts.append(len(y) - w)
    # A cut can revisit a parent's fixed-width windows. Reuse only exact sample offsets in this sentence.
    es = []
    for s in starts:
        at = start + s
        if at not in windows:
            windows[at] = embed(y[s:s + w])
        es.append((s / SR, windows[at]))
    unit = lambda v: v / np.linalg.norm(v)
    best = None
    for t in np.arange(SPLIT_WIN_S, len(y) / SR - SPLIT_WIN_S + 1e-6, SPLIT_HOP_S):
        left = [e for t0, e in es if t - SPLIT_CTX_S - 1e-6 <= t0 and t0 + SPLIT_WIN_S <= t + 1e-6]
        right = [e for t0, e in es if t - 1e-6 <= t0 and t0 + SPLIT_WIN_S <= t + SPLIT_CTX_S + 1e-6]
        if left and right and (c := float(unit(np.mean(left, 0)) @ unit(np.mean(right, 0)))) < (best or (cos, 0))[0]:
            best = (c, a + t)
    if not best:
        return [g]
    # the gap between two words nearest the change
    i = min(range(1, len(words)), key=lambda k: abs((words[k - 1]["end_ms"] + words[k]["start_ms"]) / 2000 - best[1]))
    l, r = _part(g, words[:i]), _part(g, words[i:])
    if min(p["end_ms"] - p["start_ms"] for p in (l, r)) < SPLIT_MIN_S * 1000:
        return [g]
    return _split_voice(l, x, embed, cos, windows) + _split_voice(r, x, embed, cos, windows)


def _word_bounds(g, limit_ms):
    words = g.get("words")
    if not words or not all(isinstance(w.get("text"), str) for w in words):
        return None
    if "".join(w["text"] for w in words) != g["text"]:
        return None
    bounds = [(w.get("start_ms"), w.get("end_ms")) for w in words]
    if not all(isinstance(a, (int, float)) and isinstance(b, (int, float)) and
               0 <= a < b <= limit_ms for a, b in bounds):
        return None
    if any(a < end for (_, end), (a, _) in zip(bounds, bounds[1:])):
        return None
    return bounds


@dataclass
class TrackTrace:
    """Per piece, never on the shared engine. The scores are stored on the words in passes.jsonl."""
    top2: list[list[tuple[int, float]]] | None = None
    pyannote_reviewed: bool = False
    adjusted: bool = False

    def fields(self):
        if self.top2 is None:
            return {}
        return {"diarization": {"pyannote_reviewed": self.pyannote_reviewed, "adjusted": self.adjusted}}


def _tracked_parts(segs, x, diarize, trace=None):
    """Run once on the original piece clock (ASR has already undone silence squeezing).
    Skip sentences without usable word times. Never replace an engine's text with different words.
    """
    offsets, times = {}, []
    for i, g in enumerate(segs):
        bounds = _word_bounds(g, len(x) * 1000 / SR)
        if not bounds:
            continue
        offsets[i] = len(times)
        times.extend(bounds)
    if not times or len(x) < SR // 10:
        return {}
    active_trace = trace
    try:
        bounds = np.asarray(times)
        if active_trace is not None:
            tracks = diarize(x, bounds, trace=active_trace)
        else:
            try:
                sig = inspect.signature(diarize)
            except (TypeError, ValueError):
                sig = None
            if sig and ("trace" in sig.parameters or any(p.kind == inspect.Parameter.VAR_KEYWORD for p in sig.parameters.values())):
                active_trace = TrackTrace()
                tracks = diarize(x, bounds, trace=active_trace)
            else:
                tracks = diarize(x, bounds)
    except Exception as exc:
        log.warning("diarization unavailable (%s); using legacy splitting for this piece", type(exc).__name__)
        tracks = None
    if trace is not None and trace.top2 is not None:
        for i, start in offsets.items():
            for j, word in enumerate(segs[i]["words"]):
                word["track_top2"] = trace.top2[start + j]
    if tracks is None:
        return {}
    reviewed = bool(active_trace and active_trace.pyannote_reviewed)
    out = {}
    for i, start in offsets.items():
        g = segs[i]
        parts = []
        # Keep whitespace with a neighbouring word so no blank turn disappears in final_rows.
        words = g["words"]
        left = 0
        track = None
        for j, word in enumerate(words):
            if not word["text"].strip():
                continue
            new = tracks[start + j]
            if track is not None and new != track:
                part = dict(_part(g, words[left:j]), track=track)
                if reviewed:
                    part["pyannote_reviewed"] = True
                parts.append(part)
                left = j
            track = new
        if track is not None:
            part = dict(_part(g, words[left:]), track=track)
            if reviewed:
                part["pyannote_reviewed"] = True
            parts.append(part)
            out[i] = parts
    return out


def track_key(g, piece):
    return (piece, g["track"]) if "track" in g and not g.get("pyannote_reviewed") else None


def group_key(g, piece):
    if "track" in g:
        return None if g.get("pyannote_reviewed") else ("track", piece, g["track"])
    if g.get("engine_speaker") and not g.get("split"):
        return (piece, g["engine_speaker"])
    return None


def is_music(music, y: np.ndarray, errors: list[tuple[float, Exception]] | None = None, *, segment=None) -> bool:
    try:
        heard, scores = compute.music_evidence(music, y)
        if scores is not None and segment is not None:
            start = segment["start_ms"]
            segment["_music_window"] = {**scores, "start_ms": start, "end_ms": start + len(y) * 1000 / SR}
        return heard
    except Exception as e:
        if errors is not None:
            errors.append((len(y) / SR, e))
        else:
            log.warning("music on %.3f s of samples failed, taken as not music: %r", len(y) / SR, e)
        return False


def _log_music_errors(errors: list[tuple[float, Exception]], checked: int):
    if not errors:
        return
    sample_s = errors[0][0]
    kinds = list(dict.fromkeys(f"{type(e).__name__}: {str(e)[:120]}" for _, e in errors))
    extra = f"; +{len(kinds) - 1} other error type(s): {kinds[1]}" if len(kinds) > 1 else ""
    log.warning("music failed on %d/%d sentences in piece (first %.3f s, %s%s), taken as not music",
                len(errors), checked, sample_s, kinds[0], extra)


def _fallback_anon_label(eng_spk, mapping: dict[str, str]) -> str | None:
    if not eng_spk or eng_spk == "S?":
        return None
    key = str(eng_spk)
    if key not in mapping:
        mapping[key] = f"S{len(mapping) + 1}"
    return mapping[key]


def voices(embed, segs: list[dict], x: np.ndarray, music=None, turns=None, diarize=None, trace=None) -> list:
    """label_sentences' voiceprints, the diarist untouched: per sentence None (too short to embed)
    or its parts (split_speakers) each with the voiceprint dia.add takes. A sentence with no samples in x is too short.
    music failing on a sentence's samples (the service's 400, 413 or 422: compute.py) is music not heard: as with
    MUSIC_DETECT=0, never the piece failed and its engine call made again, and failures within a piece are summarised
    into a single warning. When voiceprint policy blocks cross-day embedding or remote inference degrades
    (`compute.InferDegraded`), remote `/embed` calls are skipped and single-session anonymous speaker labels from
    `engine_speaker` are preserved without blocking ASR or downstream summaries."""
    out, music_errors, music_checked = [], [], 0
    for g in segs:
        g["engine_speaker"] = g.get("speaker")
    from alldayrec import voiceprints
    embed_allowed = (embed is not None) and voiceprints.policy_allows_embed()
    degraded = not embed_allowed
    anon_map: dict[str, str] = {}
    # The diarizer and the turn detector may inspect surrounding audio. Do not send a window
    # that spans a clearing boundary to either. Eligible individual utterances still work.
    restricted = any(g.get("_no_voice") for g in segs)
    if restricted:
        turns = None
    tracks = _tracked_parts(segs, x, diarize, trace) if (diarize and embed_allowed and not restricted) else {}

    def checked_embed(samples):
        if not voiceprints.policy_allows_embed():
            raise compute.InferDegraded("embed", "not authorized")
        return embed(samples)

    try:
        for i, g in enumerate(segs):
            a, b = g["start_ms"] / 1000, g["end_ms"] / 1000
            y = x[int(a * SR):int(min(b, a + 15) * SR)]
            short = b - a < 0.3 or not len(y)
            if not short and music:
                music_checked += 1
                if is_music(music, y, music_errors, segment=g):
                    g["music"] = 1
            if short and i not in tracks:
                out.append(None)
                continue
            if degraded or g.get("_no_voice"):
                p = {**g}
                if lbl := _fallback_anon_label(p.get("engine_speaker"), anon_map):
                    p["_degraded_speaker"] = lbl
                out.append([(p, None)])
                continue
            if i in tracks:
                # Track parts were made before the independent acoustic annotation.
                parts = tracks[i]
                for part in parts:
                    for key in ("music", "_music_window"):
                        if key in g:
                            part[key] = g[key]
            elif diarize and g.get("words") and not _word_bounds(g, len(x) * 1000 / SR):
                parts = [g]  # no usable boundaries: keep the engine text intact
            else:
                try:
                    parts = split_speakers(g, x, checked_embed, turns)
                except compute.InferDegraded:
                    degraded = True
                    parts = [g]
            es = []
            for p in parts:
                if degraded:
                    if lbl := _fallback_anon_label(p.get("engine_speaker"), anon_map):
                        p["_degraded_speaker"] = lbl
                    es.append(None)
                    continue
                if len(parts) > 1 or i in tracks:
                    pa, pb = p["start_ms"] / 1000, p["end_ms"] / 1000
                    y = x[int(pa * SR):int(min(pb, pa + 15) * SR)]
                if i in tracks and len(y) < SR // 10:
                    es.append(None)
                else:
                    try:
                        es.append(checked_embed(y))
                    except compute.InferDegraded:
                        degraded = True
                        if lbl := _fallback_anon_label(p.get("engine_speaker"), anon_map):
                            p["_degraded_speaker"] = lbl
                        es.append(None)
            out.append(list(zip(parts, es)))
    finally:
        _log_music_errors(music_errors, music_checked)
    return out


def label(dia, segs: list[dict], vs: list) -> list:
    """Speaker labels from the conversation clustering, in time order, of segs and their voices(); returns the diarist
    mark after each sentence (None when too short to embed) so a pass can take back the sentences it leaves open. A
    sentence too short to label gets S?. Music can accompany speech. A sentence two people said becomes its
    parts in segs, in place, each with `split` (its place, 1 on) and a label of its own."""
    marks, out = [], []
    for g, v in zip(segs, vs):
        if v is None:
            g["speaker"], g["confidence"] = "S?", 0.0
            marks.append(None)
            out.append(g)
            continue
        done = []
        for p, e in v:
            if e is None:
                fallback = p.pop("_degraded_speaker", None)
                p["speaker"], p["confidence"] = (fallback or "S?"), 0.
            else:
                p["speaker"], p["confidence"] = dia.add(e, (p["end_ms"] - p["start_ms"]) / 1000)
            if done and "track" not in p and done[-1][0]["speaker"] == p["speaker"]:  # the diarist hears one person after all: one part
                q = done[-1][0]
                p = {**_part(q, q["words"] + p["words"]), "confidence": max(q["confidence"], p["confidence"])}
            else:
                done.append(None)
            done[-1] = (p, dia.mark() if e is not None else None)
        for k, (p, m) in enumerate(done, 1):
            if len(done) > 1:
                p["split"] = k
            out.append(p)
            marks.append(m)
    keys = [track_key(g, 0) for g in out]
    if any(k is not None for k in keys):
        names = [g["speaker"] for g in out]
        durations = [(g["end_ms"] - g["start_ms"]) / 1000 for g in out]
        dia.nid = distinct_tracks(names, durations, keys, dia.nid)
        for g, key, name, mark in zip(out, keys, names, marks):
            if key is not None:
                # Confidence is the original voiceprint score, even if this track lost a name conflict.
                g["speaker"] = name
                if mark:
                    dia.ids[mark[0] - 1] = name
    segs[:] = out
    return marks


def label_sentences(dia, embed, segs: list[dict], x: np.ndarray, music=None, turns=None, diarize=None, trace=None) -> list:
    """voices() then label(): music (music.heard, the final layer's) hears a sentence as music; turns (the final
    layer's, SPLIT_TURNS) finds where speakers change in one."""
    return label(dia, segs, voices(embed, segs, x, music, turns, diarize, trace))


def _row_confidence(segs: list[dict], speaker: str, conf: dict | None = None) -> float | None:
    """Row confidence from its own constituent segments: pass through a single segment's
    confidence, take the duration-weighted mean when multiple segments merge (falling back
    to simple mean if total duration is zero), or fall back to `conf[speaker]` when no
    segment carries a per-segment confidence."""
    scored = [(float(g["confidence"]), max(0.0, (g.get("end_ms", 0) - g.get("start_ms", 0)) / 1000.0))
              for g in segs if g.get("confidence") is not None]
    if not scored:
        return (conf or {}).get(speaker)
    if len(scored) == 1:
        return scored[0][0]
    total = sum(d for _, d in scored)
    if total > 0.0:
        return round(sum(c * d for c, d in scored) / total, 3)
    return round(sum(c for c, _ in scored) / len(scored), 3)


def final_rows(segs: list[dict], names: dict, t0: dt.datetime, win_s: float, conf: dict | None = None,
               since: float = EDGE_S, at=None, edge: float = EDGE_S) -> tuple[dt.datetime, dt.datetime, list[dict]]:
    """Second pass: the diarized speaker turns of one window become the final rows for [from, to).

    VAD utterances glue fast back-and-forth into one line (no pause to cut at), so the final
    layer is built from the diarized turns instead. Consecutive pieces of one speaker are joined;
    rows near the window edges may be cut mid-turn and are left for the next, later window.
    `since` (seconds into the window) is where the previous pass stopped: rows before it are
    already final and never rewritten. `at` maps seconds into the window to wall time; the default
    is linear from t0, the live server passes the segmenter's clock (a new session's file starting
    inside the window jumps it). `edge` is how close to the window end a row may end: 0 when the window ends in
    a pause the VAD saw.
    """
    at = at or (lambda s: t0 + dt.timedelta(seconds=s))
    rows = []
    for g in sorted(segs, key=lambda g: g["start_ms"]):
        a, b, who = g["start_ms"] / 1000, g["end_ms"] / 1000, names[g["speaker"]]
        if (rows and who != "S?" and rows[-1]["speaker"] == who and a - rows[-1]["b"] < TURN_GAP_S
                and g.get("_timing") != "vad" and rows[-1]["segs"][-1].get("_timing") != "vad"
                and abs((at(a) - sample_edge(at, rows[-1]["b"], end=True)).total_seconds()
                        - (a - rows[-1]["b"])) <= .001):
            rows[-1]["music"] = rows[-1]["music"] or g.get("music")
            rows[-1]["b"], rows[-1]["text"] = b, rows[-1]["text"] + g["text"]
            rows[-1]["segs"].append(g)
        else:
            rows.append(dict(a=a, b=b, speaker=who, text=g["text"], music=g.get("music"), segs=[g]))
    lo, hi = since, win_s - edge
    keep = [r for r in rows if r["a"] >= lo - 0.05]  # turns are clipped to `since` by the caller
    cut = next((i for i, r in enumerate(keep) if r["b"] > hi), len(keep))
    to = keep[cut]["a"] if cut < len(keep) else hi
    went = [r for r in keep[:cut] if r["text"].strip()]
    out = [dict(id="f" + at(r["a"]).strftime("%Y%m%d%H%M%S%f")[:17], start=at(r["a"]).isoformat(timespec="milliseconds"),
                end=sample_edge(at, r["b"], end=True).isoformat(timespec="milliseconds"), speaker=r["speaker"], text=r["text"].strip(),
                speaker_confidence=_row_confidence(r["segs"], r["speaker"], conf), state="final") | ({"music": 1} if r["music"] else {})
           for r in went]
    for r in rows:
        for g in r["segs"]:  # the row it went in, its place in out (db seg_emb's sentence: device_pipeline.seg_embs); None: none
            g["row"] = None
    for k, r in enumerate(went):
        for g in r["segs"]:
            g["row"] = k
    return at(lo), at(to), out


def overlaps(lv: dict, c: dict) -> bool:
    """A live analysis (start to its last analyzed row, upto) and a conversation (start to end) share time: drafts and
    final rows give the same conversation slightly different starts."""
    return lv["start"] <= c["end"] and lv.get("upto", lv["start"]) >= c["start"]


def merge_drafts(finals: list[dict], drafts: list[dict], final_to: dict[str, str | None]) -> list[dict]:
    """What a page shows: final rows, and per device the drafts after its finalized time (before it, final rows
    cover the time; the drafts stay in the table for comparing the layers)."""
    return sorted(finals + [r for r in drafts if r["start"] >= (final_to.get(r.get("source")) or "")], key=lambda r: r["start"])
