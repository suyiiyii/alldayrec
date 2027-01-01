"""One serial late-audio processor per tenant, beside its live device pipelines."""
import datetime as dt
import json
import logging
import os
import re
import subprocess
import time

import anyio
import numpy as np

from alldayrec import alignment, asr, audio, compute, db, late_merge, late_store, sounds, store, threads, ws
from alldayrec.conversations import GAP_S
from alldayrec.core import conversation_rows, diarizer, iso, state
from alldayrec.diarist import MIN_DUR, Diarist, relabel
from alldayrec.segmenter import CHUNK_S, CUT_SEARCH_S, SR, Segmenter, next_cut, speech_in
from alldayrec import tenant
from alldayrec.tenant import T
from alldayrec.transcript import TrackTrace, final_rows, group_key, label_sentences, track_key

log = logging.getLogger("live")
LATE_PROCESS_TIMEOUT_S = float(os.environ.get("LATE_PROCESS_TIMEOUT_S", "1800"))


def read_exact(device: str, a: int, b: int, bad: list | None = None, filled: list | None = None) -> np.ndarray:
    """Exact [a,b) on its wall clock (playback cut() adds 0.2 s each side, which ASR timestamps do not want). A piece
    that will not decode raises, or with `bad` is silence and its part of [a,b) goes onto bad (the span retries it alone).
    filled: given, gets what of [a,b) has decoded audio (whole ms; a piece decoded short of its samples at upload not
    its last ms); the rest is zeros (no piece there, or one that would not decode), which sounds.py must not take for
    silence. The audio and bad are the same with or without it. int16, float32 where a piece has an offset
    (gain.apply)."""
    x = np.zeros(round((b - a) * SR / 1000), np.int16)
    end, missed, got = a, [], []
    peek = 0 if filled is None else 16  # a ms past b: a piece that ends at b from one cut short there (filled only)
    for p in db.conn().execute("SELECT * FROM pieces WHERE device = ? AND start_ms < ? AND start_ms + seconds * 1000 > ? ORDER BY start_ms",
                               (device, b, a)).fetchall():
        if p["start_ms"] + p["seconds"] * 1000 <= end:
            continue
        offset = max(0, round((max(a, end) - p["start_ms"]) * SR / 1000))
        start = p["start_ms"] + offset * 1000 / SR
        i = round((start - a) * SR / 1000)
        if i >= len(x):
            break
        # Long imports decode only this window; short pieces retain codec priming/dehum.
        try:
            y = audio.piece_window(p, offset, len(x) - i + peek, filled is not None)
        except subprocess.TimeoutExpired:
            if bad is None:
                raise
            y = None
        if y is None:
            if bad is None:
                raise ValueError("stored late audio could not be decoded")
            lo, hi = round(max(a, end, p["start_ms"])), min(b, round(p["start_ms"] + p["seconds"] * 1000))
            log.warning("late audio of %s: piece %s (%s) would not decode, %.1f s", device, p["start_ms"], p["path"], (hi - lo) / 1000)
            missed.append([lo, hi])
            continue  # end stays: a later piece overlapping this one may have its audio
        decoded = len(y)
        if p["path"].endswith(".aac") and p["seconds"] > audio.WHOLE_S:
            y = y[:max(0, round(p["seconds"] * SR) - offset)]  # the audio as without filled (exact may read past its seconds)
        n = min(len(y), len(x) - i)
        if n > 0 and i >= 0:
            if y.dtype != x.dtype == np.int16:
                x = x.astype(np.float32)  # a piece with an offset (gain.apply): float32 from here on
            x[i:i + n] = y[:n]
            end = start + n * 1000 / SR
            got.append([round(start), round(end)])
            if filled is not None:  # sounds.py's coverage, in whole ms (sounds.span()'s), none past what decoded
                total, want, last = offset + decoded, p["samples"], round(p["start_ms"] + p["seconds"] * 1000)
                to = p["start_ms"] + (offset + n) * 1000 // SR
                if decoded < len(x) - i + peek:  # it ended by then: all of it, or short (never its last ms then)
                    # all: its seconds (to 1 ms) and its samples at upload, exactly (pieces before 11-16 have none)
                    whole = round(total / SR, 3) >= p["seconds"] and (want is None or total >= want)
                    to = min(b, last) if whole else min(to, last - 1)
                filled.append([p["start_ms"] + offset * 1000 // SR, to])  # its first ms: the piece before has the rest
    if missed:
        bad += late_store.subtract(missed, got)
    return x


async def transcribe(span: dict) -> tuple[list[dict], dict, list]:
    """Its rows, its speakers' vectors and the ranges of its pieces that would not decode (read_exact's bad)."""
    if not await quiet_seam(span):
        return [], {}, []  # the final reader invalidated this claim during lookahead
    ranges = json.loads(span["ranges"])
    from alldayrec import voiceprints
    stamp = voiceprints.matching_stamp()
    owner, others = voiceprints.matching_banks()
    dia = Diarist(owner, people=others)
    rows, embeddings, windows, bad = [], {}, [], []
    sampled = span["_voice_ms"] = {}
    # Renames during model calls teach this diarist just like a live one.
    T().dias.append(dia)
    try:
        for a, b in ranges:
            # Feed at most one final window at a time; a long backlog never becomes a whole-day PCM allocation.
            seg, utts, done = Segmenter(), [], 0
            at0 = dt.datetime.fromtimestamp(a / 1000)
            pos = a
            while pos < b or done < seg.samples:
                if pos < b:
                    end = min(b, pos + 30_000)
                    x = await anyio.to_thread.run_sync(read_exact, span["device"], pos, end, bad, limiter=threads.MEDIA)
                    utts += [(u[0], u[1]) for u in await seg.apush(dt.datetime.fromtimestamp(pos / 1000), x)]
                    pos = end
                while done < seg.samples:
                    relative = [((s - at0).total_seconds() - done / SR, (e - at0).total_seconds() - done / SR)
                                for s, e in utts if (e - at0).total_seconds() > done / SR]
                    cut = next_cut(relative, (seg.samples - done) / SR, seg.speaking(), force=pos >= b)
                    if cut is None:
                        break
                    n = min(seg.samples - done, round(min(cut, CHUNK_S) * SR))
                    if n <= 0:
                        done = seg.samples
                        break
                    x = seg.audio[done - seg.audio_base:done - seg.audio_base + n]
                    base = at0 + dt.timedelta(seconds=done / SR)
                    # speech_in has all the buffer's speech, not just this window's: the earlier speech sent every quiet window after it
                    speech = [(max(0.0, lo), min(n / SR, hi)) for lo, hi in speech_in(seg, done, n) if hi > 0 and lo < n / SR]
                    segs = []
                    if speech and n >= SR // 40:
                        options = {}
                        if asr.OPENAI in (asr.ENGINE, asr.ENGINE_FALLBACK):
                            options["cache"] = span.setdefault("_blocks", {}).setdefault((base, n), {})
                        segs = await asr.engine_segs(x, speech, kind="late", device=span["device"], **options)
                    # Preserve the provider's sentences, sharing word dicts for the raw track scores.
                    raw = [dict(s) for s in segs]
                    trace = TrackTrace()
                    voiceprints.restrict_segments(segs, lambda seconds: base + dt.timedelta(seconds=seconds))
                    marks = await anyio.to_thread.run_sync(
                        label_sentences, dia, state["embed"], segs, x, state["music"], state["turns"], diarizer(), trace, limiter=threads.INFER)
                    # Clamp providers' edge jitter to this exact uncovered range before final_rows.
                    for g in segs:
                        g.pop("_no_voice", None)
                        g["start_ms"] = max(0, min(n * 1000 / SR, g["start_ms"]))
                        g["end_ms"] = max(g["start_ms"], min(n * 1000 / SR, g["end_ms"]))
                    windows.append((base, n, segs, marks, bool(trace.pyannote_reviewed)))
                    lo, hi = base, base + dt.timedelta(seconds=n / SR)
                    with open(T().data / f"{lo.date()}.passes.jsonl", "a", encoding="utf-8") as f:
                        f.write(json.dumps({"at": iso(dt.datetime.now()), "layer": "late", "device": span["device"],
                                            "span": span["id"], "from": iso(lo), "to": iso(hi), "segs": raw,
                                            **trace.fields()}, ensure_ascii=False) + "\n")
                    done += n
                if pos >= b and seg.samples - done <= SR // 20:
                    break
        # The live layer relabels at close with all the evidence in view. Do the same for these
        # new sentences: a fresh Diarist's first few S? labels must not become permanent.
        gs = [(base, g, m, reviewed) for base, _, segs, marks, reviewed in windows for g, m in zip(segs, marks)]
        es = [dia.E[m[0] - 1] if m else None for _, _, m, _ in gs]
        if gs and any(e is not None for e in es) and stamp == voiceprints.matching_stamp() and stamp[1]:
            eff_owner = owner
            eff_people = dia.people if stamp[2] else {}
            labels = await anyio.to_thread.run_sync(
                lambda: relabel(es, [(g["end_ms"] - g["start_ms"]) / 1000 for _, g, _, _ in gs], eff_owner,
                                [group_key(g, iso(base)) or ("alone", i) for i, (base, g, _, _) in enumerate(gs)],
                                people=eff_people, tracks=[track_key(g, iso(base)) for base, g, _, _ in gs],
                                pyannote_reviewed=[bool(g.get("pyannote_reviewed") or reviewed) for _, g, _, reviewed in gs]),
                limiter=threads.INFER)
            for (base, g, _, _), e, label in zip(gs, es, labels):
                if "track" in g or re.fullmatch(r"S(?:\d+|\?)", g["speaker"]):
                    g["speaker"] = label
                if e is not None and ("track" not in g or g["end_ms"] - g["start_ms"] >= MIN_DUR * 1000):
                    embeddings.setdefault(g["speaker"], []).append(e)
                    at = int((base + dt.timedelta(milliseconds=g["start_ms"])).timestamp() * 1000)
                    sampled[g["speaker"]] = min(at, sampled.get(g["speaker"], at))
        for base, n, segs, marks, reviewed in windows:
            rs = final_rows(segs, {g["speaker"]: g["speaker"] for g in segs}, base, n / SR, since=0, edge=0)[2]
            alignment.attach(rs, segs, lambda s: base + dt.timedelta(seconds=s), layer="late", commit=state.get("commit"))
            if T().seg_emb and stamp[2] and stamp == voiceprints.matching_stamp():
                from alldayrec.device_pipeline import seg_embs
                # Share the final layer's time/model/gain encoding. Only committed rows may own a sample.
                vs = [[(g, dia.E[m[0] - 1])] if m else None for g, m in zip(segs, marks)]
                for entry in seg_embs(span["device"], segs, vs, lambda s: base + dt.timedelta(seconds=s)):
                    rs[entry[8]].setdefault("_late_embs", []).append((*entry[:8], 0, entry[9]))
            for g in segs:
                if track_key(g, 0) is not None and not reviewed and g["row"] is not None:
                    rs[g["row"]]["_tracked"] = True  # only for attach(), never persisted
            for r in rs:
                r.update(source=span["device"], engine=segs[0]["engine"], shown_at=iso(dt.datetime.now()))
            rows += rs
        voiceprints.filter_labels(rows, stamp)
        if not stamp[2] or stamp != voiceprints.matching_stamp():
            embeddings.clear()
        db.identify_finals(span["device"], rows)
        return rows, {k: late_merge.unit(np.mean(es, 0)) for k, es in embeddings.items()}, bad
    finally:
        T().dias.remove(dia)


async def quiet_seam(span):
    """A bounded VAD-only lookahead; ASR still hears each sample in exactly one job."""
    ranges = json.loads(span["ranges"])
    # Length cannot distinguish a chosen seam from a short remainder of the next job.
    if span.get("seam_ms") == span["end_ms"]:
        return True
    if not db.conn().execute("SELECT 1 FROM late_spans WHERE device=? AND start_ms=? "
                             "AND status IN ('waiting','deferred') LIMIT 1",
                             (span["device"], span["end_ms"])).fetchone():
        return True
    a, b = ranges[-1]
    a = max(a, b - round(CUT_SEARCH_S * 1000))
    if b - a < 2 * late_store.MIN_LATE_MS:
        return True
    x = await anyio.to_thread.run_sync(read_exact, span["device"], a, b, [], limiter=threads.MEDIA)  # transcribe() notes bad pieces
    seg = Segmenter()
    await seg.apush(dt.datetime.fromtimestamp(a / 1000), x)
    # A VAD max-utterance split ends at a frame's start and resumes at the next frame.
    # Include that last 10 ms frame: its bookkeeping gap is not an acoustic silence.
    speech = [[max(a, a + round(lo * 1000)), min(b, a + round(hi * 1000) + 10)]
              for lo, hi in speech_in(seg, 0, len(x))]
    pauses = late_store.subtract([[a, b]], speech)
    # Keep the cut on the VAD's 10 ms frame grid, including when its midpoint is at 5 ms.
    pauses = [(hi - lo, (lo + hi) // 20 * 10) for lo, hi in pauses if hi > lo]
    pauses = [(width, cut) for width, cut in pauses
              if ranges[-1][0] + late_store.MIN_LATE_MS <= cut <= b - late_store.MIN_LATE_MS]
    if not pauses:
        return True  # no VAD silence: the hard cap remains the bounded fallback
    return late_store.move_seam(span, max(pauses)[1])


async def conversation_vectors(span: dict) -> dict:
    from alldayrec import voiceprints
    if not voiceprints.policy_allows_others():
        return {}
    lo = iso(dt.datetime.fromtimestamp(span["start_ms"] / 1000) - dt.timedelta(seconds=GAP_S))
    hi = iso(dt.datetime.fromtimestamp(span["end_ms"] / 1000) + dt.timedelta(seconds=GAP_S))
    cs = [db._conversation(r) for r in db.conn().execute(
        "SELECT * FROM conversations WHERE device = ? AND start <= ? AND end >= ?", (span["device"], hi, lo))]
    out, g = {}, sounds.gating()
    sampled = span["_existing_ms"] = {}
    for c in cs:
        if not voiceprints.may_extract_at(c["end"]):
            continue
        vs = {}
        for r in db.conn().execute("SELECT * FROM voices WHERE conv = ? AND e IS NOT NULL", (c["id"],)):
            at = voiceprints.sample_ms(r["first_sample_ms"] or r["clip_start"] or c["start"], r["used"])
            if voiceprints.may_extract_at(at) and (not g or sounds.verified(r["used"])):
                vs[r["label"]] = db.vec(r["e"])
                if at is not None:
                    sampled.setdefault(c["id"], {})[r["label"]] = at
        missing = set(c["participants"]) - set(vs)
        from alldayrec import compute
        if missing and state.get("embed") and voiceprints.policy_allows_others():
            # Closed conversations may not have reached the five-minute voices loop (or be historical).
            rs = conversation_rows(c)
            for label in missing:
                es, starts = [], []
                for r in sorted((r for r in rs if r.get("speaker") == label and r.get("text") and not r.get("dictation")),
                                key=lambda r: (r["end"], r["start"]), reverse=True):
                    a = round(dt.datetime.fromisoformat(r["start"]).timestamp() * 1000)
                    b = min(a + 15_000, round(dt.datetime.fromisoformat(r["end"]).timestamp() * 1000))
                    if b - a < 1500 or not voiceprints.may_extract_at(r["start"]) or sounds.under_music(r, "late"):  # music under it (BG_GATE): no voiceprint from it
                        continue
                    x = await anyio.to_thread.run_sync(read_exact, span["device"], a, b, limiter=threads.MEDIA)
                    if not voiceprints.policy_allows_others():
                        return {}
                    try:
                        es.append(await anyio.to_thread.run_sync(state["embed"], x, limiter=threads.INFER))
                    except compute.InferDegraded:
                        break
                    starts.append(a)
                    if len(es) >= 4:
                        break
                if es:
                    vs[label] = late_merge.unit(np.mean(es, 0))
                    sampled.setdefault(c["id"], {})[label] = min(starts)
        out[c["id"]] = vs
    return out


async def process(span: dict):
    from alldayrec import voiceprints
    span["_voice_stamp"] = voiceprints.matching_stamp()
    rows, vectors, bad = await transcribe(span)
    existing = await conversation_vectors(span) if rows else {}
    changed, removed = late_merge.attach(span, rows, vectors, existing, bad)
    # One range update replaces drafts and refreshes an open transcript with existing edited rows included.
    if changed:
        lo = min(c["start"] for c in changed)
        hi = iso(dt.datetime.fromisoformat(max(c["end"] for c in changed)) + dt.timedelta(milliseconds=1))
        await ws.broadcast({"type": "final", "device": span["device"], "from": lo, "to": hi,
                            "rows": db.sentences(lo, hi, source=span["device"])})
    for old in removed:
        await ws.broadcast({"type": "conversation_removed", "id": old, "new": db.resolve_conversation(old)})
    for c in changed:
        await ws.broadcast({"type": "conversation", **c})
    from alldayrec import episodes
    await episodes.broadcast_invalidated()


async def hold(limit: anyio.CancelScope):
    """limit's deadline pushed on while the infer service is down: waiting for it is no time of the span's (a timeout
    would spend one of its tries and the ASR already paid for)."""
    t = anyio.current_time()
    while True:
        await anyio.sleep(1)
        now = anyio.current_time()
        if ((compute.REMOTE is not None and not getattr(compute.REMOTE, "fail_fast", False)
             and compute.REMOTE.down_since is not None) or not await tenant.processing_allowed()):
            limit.deadline += now - t
        t = now


async def processor():
    late_store.recover()
    pending = {}
    while True:
        await tenant.wait_processing(park_on_drain=True)  # before claiming a span or consuming a retry
        r = compute.REMOTE
        # INFER_URL, the service failing (or unchecked since start): no claim, so no try spent and no ASR paid for a
        # span that would only wait; claimed once it answers (up() asks /health as the backoff allows)
        if r is not None and not await anyio.to_thread.run_sync(r.up, abandon_on_cancel=True):
            await anyio.sleep(1)
            continue
        owner = T()
        if owner.draining:
            await anyio.sleep_forever()
        span = late_store.claim()
        if not span:
            late_store.queue_summaries()
            await anyio.sleep(2)
            continue
        cached = pending.pop(span["id"], None)
        if cached and cached[0] == span.get("ranges"):
            span["_blocks"] = cached[1]
        T().late_claim = (span["id"], time.time())
        owner.active_batches += 1
        try:
            with anyio.fail_after(LATE_PROCESS_TIMEOUT_S) as limit:
                deadline = limit.deadline
                async with anyio.create_task_group() as tg:
                    if T().processing_policy or (compute.REMOTE is not None and not getattr(compute.REMOTE, "fail_fast", False)):
                        tg.start_soon(hold, limit)
                    await process(span)
                    tg.cancel_scope.cancel()
            if db.conn().execute("SELECT 1 FROM late_spans WHERE id=? AND status='done'", (span["id"],)).fetchone():
                # its pace for the pages' 约还要 N 分钟 (late_store.pending), less the infer service's outages (what hold()
                # pushed the deadline on by); a span deferred again is no measure
                took = time.time() - T().late_claim[1] - (limit.deadline - deadline)
                T().late_pace = [*T().late_pace[-9:], (sum(b - a for a, b in json.loads(span["ranges"])), max(took, 0.001))]
        except Exception as e:
            e = threads.first(e)
            if isinstance(e, tenant.TenantDraining):
                late_store.stopped(span, handoff=True)
                continue
            if isinstance(e, asr.ASRError):
                if any(span.get("_blocks", {}).values()):
                    pending[span["id"]] = (span["ranges"], span["_blocks"])
                    if len(pending) > 16:  # bound stale entries if the ledger merges or splits waiting spans
                        del pending[next(iter(pending))]
                late_store.unreachable(span, delay=e.retry_after_s)
            elif isinstance(e, store.Unreachable):  # STORAGE=s3, the store down: not a try; again once it may be back
                late_store.unreachable(span)
            else:
                late_store.failed(span, e)
            log.warning("late span %s: %s", span["id"], type(e).__name__)
        except BaseException as e:
            if isinstance(threads.first(e), compute.Stopping):
                late_store.stopped(span)
            raise
        finally:
            owner.active_batches -= 1
        if not owner.draining:
            late_store.queue_summaries()
