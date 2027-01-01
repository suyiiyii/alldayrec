"""A device's pipeline: its audio stream through the final layer (pieces to the engine once, sentences, conversations)
and, while a page watches and the device records, the draft layer and the live analysis."""
import collections
import datetime as dt
import json
import logging
import math
import os
import time

import anyio
import anyio.to_thread
import numpy as np

from alldayrec import account_time, alignment, asr
from alldayrec import audio
from alldayrec import compute
from alldayrec import db
from alldayrec import gain
from alldayrec import infer
from alldayrec import live
from alldayrec import perf
from alldayrec import push_dispatch
from alldayrec import qwen_stream
from alldayrec import summary
from alldayrec import tenant
from alldayrec import threads
from alldayrec import voiceprint_backfill
from alldayrec import ws
from alldayrec.conversations import counts_as_speech, IGNORE, Grouper
from alldayrec.core import diarizer, iso, queue_summary, state
from alldayrec.pipeline_state import PipelineState
from alldayrec.segmenter import BUFFER_S, CHUNK_S, MERGE_GAP_S, SR, Segmenter, next_cut, sample_edge, speech_in
from alldayrec.tenant import T
from alldayrec.transcript import EDGE_S, TrackTrace, clip_turns, final_rows, group_key, label, label_sentences, overlaps, track_key, voices

log = logging.getLogger("live")


VAD_CUT_S = 0.5                            # a VAD-driven pass ends this far into the pause (< MERGE_GAP_S: still silence)
REFINE_EVERY_S = int(os.environ.get("REFINE_EVERY_S", "30"))  # draft layer: a pass after this long without a pause
REFINE_WINDOW_S = int(os.environ.get("REFINE_WINDOW_S", "240"))    # draft layer: most audio one pass takes
REFINE_MARGIN_S = 1.0                      # audio re-read before the last drafted time: the engine's sentence starts come a little late
DRAFT_BACK_S = 300                         # a page that opens gets drafts this far back at most (the minutes not final yet)
LIVE_AUDIO_S = 120                         # a device whose audio came this recently is recording now: drafts and live analysis
LIVE_EVERY_S = int(os.environ.get("LIVE_EVERY_S", "120"))  # new speech in the open conversation before the live analysis is redone
GLANCE_EVERY_S = int(os.environ.get("GLANCE_EVERY_S", "300"))  # ... when only a phone's lock screen shows it (glance_until)
# qwen-stream: a session given no new audio this long is finished by us; the server fails one after 23 s without audio
# (10-25: "request timeout after 23 seconds" between the 60 s pieces of a phone with its screen off). Far above the
# gaps between 1 s pieces in front (~2 s: audio.stream polls each second), 11 s below the server's limit
STREAM_IDLE_S = 12
# qwen-stream: a session that failed (not one ended idle, by the page going or by the server) hands the drafts to
# draft passes by ENGINE_FALLBACK alone and is tried again this long after: a fault that lasts (11-29: an account in
# arrears, hours of a failure every 4 s and no drafts) costs one failed try a minute, one that passes (a network blip,
# a server restart) a minute of window drafts at most. Not ENGINE first: the final layer's qwen is on the stream's
# account, in arrears with it, and a qwen timing out would hold every draft pass up by its timeout
STREAM_RETRY_S = 60
# a backlog's final pieces of one device on their way at once (cut ahead, labelled and committed in order): engine
# calls, and of them taking voiceprints (each a threads.INFER call, INFER_THREADS threads). Realtime has one piece
FINAL_ASR_CONCURRENCY = int(os.environ.get("FINAL_ASR_CONCURRENCY", "4"))
FINAL_EMBED_CONCURRENCY = int(os.environ.get("FINAL_EMBED_CONCURRENCY", "2"))
FINAL_RETRY_S = float(os.environ.get("FINAL_RETRY_S", "10"))
FINAL_SAMPLE_ERROR_TRIES = int(os.environ.get("FINAL_SAMPLE_ERROR_TRIES", "3"))
FINAL_SAMPLE_ERROR_BACKOFF_S = (10.0, 60.0)  # wait after a sample error (400/413/422), doubling up to the last


def _clone_segs(segs: list[dict]) -> list[dict]:
    return [{**g, **({"words": [dict(w) for w in g["words"]]} if g.get("words") else {})} for g in segs]


def _assign_anon_speakers(segs: list[dict], anon_map: dict[str, str], piece_ms: float | None = None) -> None:
    """Assign deterministic session-local anonymous speakers purely from ASR engine_speaker
    (S1, S2, ...; or S? when missing, past the end of sent audio, or too short to carry audio),
    without waiting on remote /embed, /segment, or /music."""
    for g in segs:
        raw = g.get("speaker")
        g["engine_speaker"] = raw
        past_end = bool(g.pop("_past_end", False))
        start_ms = float(g.get("start_ms", 0))
        end_ms = float(g.get("end_ms", 0))
        eff_end = min(end_ms, piece_ms) if piece_ms is not None else end_ms
        if not past_end and raw and raw != "S?" and (eff_end - start_ms) >= 300.0:
            key = str(raw)
            if key not in anon_map:
                anon_map[key] = f"S{len(anon_map) + 1}"
            g["speaker"] = anon_map[key]
        else:
            g["speaker"] = "S?"
        g["confidence"] = 0.0


def _row_engine_speakers(segs: list[dict], n_rows: int) -> list[str | None]:
    """Primary ASR engine_speaker per final row (longest segment contributing to that row)."""
    best: list[tuple[int, str | None]] = [(-1, None)] * n_rows
    for g in segs:
        idx = g.get("row")
        if idx is None or not (0 <= idx < n_rows):
            continue
        dur = int(g.get("end_ms", 0)) - int(g.get("start_ms", 0))
        eng = g.get("engine_speaker")
        if eng and dur > best[idx][0]:
            best[idx] = (dur, str(eng))
    return [eng for _, eng in best]


def _row_segments(segs: list[dict], n_rows: int, at) -> list[list[dict]]:
    """Pre-merge constituent ASR segments per final row so async voiceprint backfill preserves
    original segment boundaries and runs music/embed across segments past 15 s."""
    out: list[list[dict]] = [[] for _ in range(n_rows)]
    for g in segs:
        idx = g.get("row")
        if idx is None or not (0 <= idx < n_rows):
            continue
        s_iso = iso(sample_edge(at, g["start_ms"] / 1000.0, end=False))
        e_iso = iso(sample_edge(at, g["end_ms"] / 1000.0, end=True))
        item = {"start": s_iso, "end": e_iso}
        if g.get("engine_speaker"):
            item["engine_speaker"] = str(g["engine_speaker"])
        out[idx].append(item)
    return out


def present(st, o: dict, gap: float) -> bool:
    """The device is recording now and o is the conversation going on: during a backlog the drafts of what is said
    now (open_view starts one of them after the gap), not the old conversation the final layer is still on."""
    edge = st.edge_end
    return bool(edge) and (dt.datetime.now() - edge).total_seconds() <= LIVE_AUDIO_S and \
        (edge - dt.datetime.fromisoformat(o["end"])).total_seconds() <= gap


def select_live_base(st, o: dict, *, watched: bool) -> dict | None:
    """Choose the reusable live-analysis context for `o`.

    - Watched `/live` pages reuse `st.live` when it overlaps `o`.
    - Notification / glance-only analysis strictly uses finalized-only context (`st.final_live`, or
      `st.live` only when `not st.live.get("drafted")`) so `/live` draft history and draft `fed_to`
      cursors never leak into notifications or skip same-timestamp finalized corrections.
    """
    if watched:
        base = st.live
    else:
        flv = getattr(st, "final_live", None)
        base = flv if (flv and not flv.get("drafted")) else (st.live if st.live and not st.live.get("drafted") else None)
    return base if (base and overlaps(base, o)) else None


def live_analysis_due(
    *,
    now: float,
    watch_until: float,
    glance_until: float,
    live_failed: float,
    wake_at: float,
    st,
    open_view_fn,
    final_open_view_fn,
    gap: float,
    min_speech_s: float | None = None,
    live_every_s: int | None = None,
    glance_every_s: int | None = None,
    push_enabled: bool | None = None,
) -> bool:
    """Pure cadence check for live analysis: watched pages use open_view() at LIVE_EVERY_S;
    glance-only updates require GLANCE_EVERY_S > 0, use finalized sentences only (final_open_view_fn)
    and an isolated finalized live state (st.final_live), and run at GLANCE_EVERY_S (default 300 s)."""
    watched = now <= watch_until
    g_every = GLANCE_EVERY_S if glance_every_s is None else glance_every_s
    l_every = LIVE_EVERY_S if live_every_s is None else live_every_s
    min_s = summary.MIN_SPEECH_S if min_speech_s is None else min_speech_s
    has_push = (
        not isinstance(push_dispatch.get_push_dispatcher(), push_dispatch.NoopPushDispatcher)
        if push_enabled is None
        else push_enabled
    )
    glance_on = g_every > 0 and (now <= glance_until or has_push)
    if not (watched or glance_on) or now - live_failed < 120:
        return False
    o = open_view_fn() if watched else final_open_view_fn()
    if not o or o["speech_s"] < min_s or not present(st, o, gap):
        return False
    lv = select_live_base(st, o, watched=watched)
    if not lv:
        return True
    grown = o["speech_s"] - lv["speech_s"]
    if watched:
        return grown >= l_every or (grown > 0 and wake_at > lv["wall"])
    return grown >= g_every


def seg_embs(device: str, segs: list[dict], vs: list, at) -> list[tuple]:
    """seg_emb's rows of a final piece: the voiceprint voices() took of each engine segment or of each of its parts
    (vs), with its own span, as float16, the row it went in (its place in final_rows' rows; segs: as label() and
    final_rows left them) and the segment's place in vs; none for a part in no row. No new inference; db.put_seg_embs
    puts the rowid and the start for the row."""
    model = f"{infer.EMB}@{infer.MODELS[infer.EMB][:12]}"
    ts = lambda s, end=False: db.ms(iso(sample_edge(at, s / 1000, end=end)))  # as its row's start: db.ms of the same iso
    rows = {id(o): g["row"] for g in segs for o in (g, *(g.get("words") or []))}
    # a part is in segs, or label() joined it again into one holding its first word (by identity: segments overlap)
    row = lambda p: rows.get(id(p if id(p) in rows or not p.get("words") else p["words"][0]))
    return [(device, ts(p["start_ms"]), ts(p["end_ms"], True), k if len(v) > 1 else 0, p.get("engine_speaker"), model,
             np.asarray(e, np.float16).tobytes(), gain.offset_db(device, ts(p["start_ms"])) or 0.0, r, i)
            # gain_db: the offset x (as voices() embeds it; lift: the engine's) has at the segment's start; one over a
            # since_ms of the offset (gain.py) is recorded at its start's, the later part's not said
            for i, v in enumerate(vs) if v for k, (p, e) in enumerate(v, 1) if e is not None and (r := row(p)) is not None]


def record_speed(st, elapsed, seconds):
    if seconds >= 8:
        st.slow_until = time.monotonic() + 60 if elapsed > .9 * seconds else 0


def pause_draft(st, backlog_s):
    return backlog_s > CHUNK_S + 180 or time.monotonic() < st.slow_until


async def pipeline(device: str):
    """Two layers over one audio stream. The final layer always runs: pieces of up to CHUNK_S cut in pauses go whole
    to the engine once, become the device's sentences, conversations and summaries. The draft layer runs only while
    a page watches and the device is recording now, on its own stream of the device's newest audio (edge_feed): each
    pause its VAD sees sends the stretch before it at once; its rows go to the drafts table and the page until the
    final layer covers their time."""
    seg, dseg = Segmenter(), Segmenter()  # the final layer's audio, the draft layer's
    resume = db.kv(f"finalized_to:{device}")
    done0 = dt.datetime.fromisoformat(resume) if resume else None
    from alldayrec import late_store
    late_store.reset_reader(device, int(done0.timestamp() * 1000) if done0 else 0)
    draft0 = db.kv(f"draft_to:{device}")
    st = T().devices[device] = PipelineState(
        seg=seg, done_to=done0,
        draft_to=dt.datetime.fromisoformat(draft0) if draft0 else None,
        drafts=db.drafts(iso(done0) if done0 else "", None, device))
    if resume:
        log.info("%s resuming after the last finalized row at %s", device, resume)
    fcost, dcost = {}, {}  # what the final and the draft layer spent since their last perf_pieces row (perf.piece)

    cut_to = done0  # where the last piece cut ends (plan); the pieces between done_to and it are on their way
    # the feed's buffer gate: where finalization stood one piece at a time (the piece being finalized starts there,
    # or nothing is on its way: cut_to), so each piece is cut from the audio one at a time had fed (plan)
    gate_at, waiting = done0, False
    embeds = anyio.CapacityLimiter(FINAL_EMBED_CONCURRENCY)
    diarize = diarizer()

    def full() -> bool:
        """BUFFER_S - 300 s of audio fed past gate_at: the buffer must not drop audio before it is cut."""
        a = max(seg.audio_base, seg.sample_at(gate_at)) if seg.anchors and gate_at else seg.audio_base
        return (seg.samples - a) / SR > BUFFER_S - 300

    async def feed():
        """The device's audio stream into the final layer's segmenter, the next stretch only while not full()."""
        nonlocal waiting
        await tenant.wait_processing(park_on_drain=True)
        async for t, x in audio.stream(device, st.done_to, spent=fcost):
            await tenant.wait_processing(park_on_drain=True)
            while full():
                waiting = True
                await anyio.sleep(0.1)
            waiting = False
            st.audio_end = t + dt.timedelta(seconds=len(x) / SR)
            with perf.timed(fcost, "vad_ms"):
                try:
                    st.utts += [(u[0], u[1]) for u in await seg.apush(t, x)]
                except Exception:
                    log.exception("%s: segmenter failed on %.1f s at %s", device, len(x) / SR, t.time())

    async def edge_feed():
        """The draft layer's own stream: the device's newest DRAFT_BACK_S of audio, whatever the final layer is busy
        with. A backlog (a phone back after hours offline sends them at once) is skipped here and finalized in order
        by the final layer; fed through feed(), drafts waited until it was all final (10-06: hours)."""
        await tenant.wait_processing(park_on_drain=True)
        async for t, x in audio.stream(device, None, edge_s=DRAFT_BACK_S, spent=dcost):
            await tenant.wait_processing(park_on_drain=True)
            st.edge_end = t + dt.timedelta(seconds=len(x) / SR)
            with perf.timed(dcost, "vad_ms"):
                try:
                    utts = await dseg.apush(t, x)
                except Exception:
                    log.exception("%s: draft segmenter failed on %.1f s at %s", device, len(x) / SR, t.time())
                    continue
            for i, u in enumerate(utts):
                st.last_speech = u[1]  # a piece with no VAD speech is not sent to the engine
                st.draft_utts.append((u[0], u[1]))
                nxt = utts[i + 1][0] if i + 1 < len(utts) else dseg.time_at(dseg.pending[0]) if dseg.pending else None
                if nxt is None or (nxt - u[1]).total_seconds() >= MERGE_GAP_S:  # a pause, not a split of a long utterance
                    st.vad_to = u[1] + dt.timedelta(seconds=VAD_CUT_S)
                    st.wake.set()
            del st.draft_utts[:-200]

    from alldayrec import voiceprints
    from alldayrec.diarist import Diarist, relabel
    initial_decision = voiceprints.evaluate_policy()
    owner_policy_transient = initial_decision.reason in voiceprints.TRANSIENT_POLICY_REASONS
    initial_stamp = voiceprints.matching_stamp(initial_decision)
    owner, bank = voiceprints.matching_banks(initial_decision)
    embed, dia = state["embed"], Diarist(owner, people=bank)
    grouper = Grouper(open_=db.kv(f"open_conversation:{device}"), capture=T().memory_capture)
    ddia = Diarist(owner, people=bank)  # the drafts' own clustering: it never touches the final labels
    T().dias.extend([dia, ddia])  # a rename on the conversation page teaches every diarist of the tenant a name
    stamps = {dia: initial_stamp, ddia: initial_stamp}
    anon_map: dict[str, str] = {}
    draft_anon_map: dict[str, str] = {}

    def refresh_bank(recognizer):
        # Reset on the owning pipeline, never while the worker is updating the cluster arrays.
        nonlocal owner, owner_policy_transient
        d = voiceprints.evaluate_policy()
        stamp = voiceprints.matching_stamp(d)
        if recognizer is dia:
            owner_policy_transient = d.reason in voiceprints.TRANSIENT_POLICY_REASONS
        if stamps[recognizer] != stamp:
            fresh_owner, fresh_people = voiceprints.matching_banks(d)
            recognizer.reset()
            recognizer.set_bank(fresh_owner)
            recognizer.people = fresh_people
            stamps[recognizer] = stamp
            if recognizer is dia:
                owner = fresh_owner
                st.voiced.clear()
        return stamp

    live_failed = 0.0

    def sync_open_sentences(c=None):
        """Merge authoritative speakers/confidence/music from `sentences` into in-memory `grouper.open`
        so async voiceprint backfills are never overwritten by stale in-memory copies."""
        o = grouper.open
        if not o or not o.get("sentences"):
            return
        con = c or db.conn()
        db_rows = {
            r["id"]: r
            for r in con.execute(
                "SELECT id, speaker, speaker_confidence, music FROM sentences "
                "WHERE source = ? AND start >= ? AND start <= ?",
                (device, o["start"], o["end"]),
            ).fetchall()
        }
        for s in o["sentences"]:
            cur = db_rows.get(s.get("id"))
            if cur is None:
                continue
            if cur["speaker"] is not None:
                s["speaker"] = cur["speaker"]
            if cur["speaker_confidence"] is not None:
                s["speaker_confidence"] = cur["speaker_confidence"]
            if cur["music"]:
                s["music"] = cur["music"]

    def final_open_view() -> dict | None:
        """The open conversation from finalized sentences only: used when live analysis runs for notifications
        without a live page watching, so draft ASR is neither started nor consumed."""
        sync_open_sentences()
        o = grouper.open
        if not o or not o["sentences"]:
            return None
        rows = list(o["sentences"])
        said = {r["speaker"] for r in rows if r.get("speaker") and r["speaker"] not in IGNORE}
        return {"start": o["start"], "end": max(r["end"] for r in rows),
                "sentences": rows, "speech_s": o["speech_s"], "people": len(said)}

    def open_view() -> dict | None:
        """The conversation going on now as the pages and the live analysis see it: the open conversation's final rows
        and the drafts after the finalized time; drafts alone start one before any final row has come."""
        sync_open_sentences()
        o, done = grouper.open, st.done_to
        ds = [r for r in st.drafts if not done or r["start"] >= iso(done)]
        if o and ds and (dt.datetime.fromisoformat(ds[0]["start"]) - dt.datetime.fromisoformat(o["end"])).total_seconds() >= grouper.gap:
            o = None  # the drafts begin after the open conversation's gap: a new one
        if not o and not ds:
            return None
        speech = sum(db.seconds(r) for r in ds if counts_as_speech(r))
        rows = (o["sentences"] if o else []) + ds
        # people from one layer: the drafts' own clustering labels the same voice apart from the final rows
        said = {r["speaker"] for r in (o["sentences"] if o and o["sentences"] else ds) if r.get("speaker") and r["speaker"] not in IGNORE}
        return {"start": o["start"] if o else ds[0]["start"], "end": max(r["end"] for r in rows),
                "sentences": rows, "speech_s": (o["speech_s"] if o else 0.0) + speech, "people": len(said)}

    def show_open():
        v = open_view()
        st.conversation = {"start": v["start"], "end": v["end"], "sentences": len(v["sentences"]), "speech_s": round(v["speech_s"]),
                              "people": v["people"], "device": device} if v else None

    if (lv := db.kv(f"live:{device}")) and "messages" in lv and (v := open_view()) and overlaps(lv, v):
        st.live = lv
        if not lv.get("drafted"):
            st.final_live = lv
    if st.final_live is None and (flv := db.kv(f"final_live:{device}")) and "messages" in flv and not flv.get("drafted"):
        if (fv := final_open_view()) and overlaps(flv, fv):
            st.final_live = flv
    show_open()
    if grouper.open:
        log.info("%s continuing the open conversation from %s", device, grouper.open["start"])
        ws.note(f"{device}：接着上次打开的对话 {grouper.open['start'][11:19]}", "state")
    else:
        ws.note(f"{device}：开始处理", "state")

    def record(c: dict, reserved: set[str]) -> dict:
        cid = db.new_conversation_id(device, c["start"], reserved)
        return {"id": cid, "start": c["start"], "end": c["end"], "participants": c["participants"],
                "sentences": len(c["sentences"]), "speech_s": round(c["speech_s"], 1), "device": device}

    def relabel_rows(rec: dict, following: str | None) -> tuple[list[dict], int, list[int]] | None:
        """A closed conversation's final rows labelled again with all its sentences in view (diarist.relabel), and how
        many changed; None when its voices do not cover its rows (a restart lost the earlier ones)."""
        def belongs(start: str) -> bool:
            return rec["start"] <= start <= rec["end"] and (following is None or start < following)

        vs = [v for v in st.voiced if belongs(v["start"])]
        records = [r for r in db.conversation_records(rec) if belongs(r["start"])]
        rows = [db._sentence(r) for r in records]
        if not vs or not rows or all(v["e"] is None for v in vs):
            return None
        if stamps[dia] != voiceprints.matching_stamp() or not stamps[dia][1]:
            return None
        eff_owner = owner
        eff_people = dia.people if stamps[dia][2] else {}
        # Tracked parts can touch exactly. Use the row assigned by final_rows so
        # the next speaker's first word never votes for the preceding row.
        labels = relabel([v["e"] for v in vs], [v["dur"] for v in vs], eff_owner,
                         [v["key"] or ("alone", i) for i, v in enumerate(vs)], people=eff_people,
                         tracks=[v["track"] for v in vs],
                         pyannote_reviewed=[bool(v.get("pyannote_reviewed")) for v in vs])
        changed, missing = 0, 0
        tied = len(rows) != len({r["start"] for r in rows})
        for r in rows:
            mine = [(v["dur"], lab) for v, lab in zip(vs, labels)
                    if (v["row"] == r["id"] if diarize or tied else r["start"] <= v["start"] <= r["end"])]
            if not mine:
                missing += 1
                continue
            new = max(mine)[1]  # a row of several sentences: its longest one's
            if new != r.get("speaker"):
                r["speaker"], changed = new, changed + 1
        return (rows, changed, [r["rowid"] for r in records]) if missing <= len(rows) // 10 else None

    async def commit(closed: list[dict], rows: list[dict] | None = None, lo: str = "", hi: dt.datetime | None = None, coverage=None,
                     embs: list[tuple] = (), voice_stamp=None, enqueue_speakers: list[str | None] | None = None,
                     allow_owner: bool = True, piece_key: str | None = None,
                     session_ids: list[int | None] | None = None, segments_by_row: list[list[dict]] | None = None,
                     ended_sessions: list[int] | None = None):
        """One transaction: the piece's rows (and its segments' voiceprints, embs: seg_embs, whose failure leaves the
        rest) replace [lo, hi), closed conversations (with the live analysis that overlaps one), the finalized time,
        the open conversation. Coverage belongs only to this device."""
        lv = st.live
        flv = st.final_live
        enqueued = 0
        with db.tx() as t:
            if voice_stamp is not None and voice_stamp != voiceprints.matching_stamp():
                voiceprints.filter_labels(rows, voice_stamp)
                st.voiced.clear()
                embs = ()
                for c in closed:
                    c["participants"] = sorted({r["speaker"] for r in c["sentences"] if r.get("speaker") and r["speaker"] not in IGNORE})
            reserved: set[str] = set()
            recs = [record(c, reserved) for c in closed]
            if rows is not None:
                ids = db.replace_sentences(t, lo, iso(hi), rows, device)
                if embs and not db.put_seg_embs(t, device, rows, ids, embs):
                    st.seg_emb_failed += 1
                if enqueue_speakers is not None:
                    enqueued = db.enqueue_voiceprint_jobs(
                        t, device, rows, ids, enqueue_speakers,
                        allow_owner=allow_owner, piece_key=piece_key,
                        session_ids=session_ids, segments_by_row=segments_by_row,
                    )
                db.record_processed(t, device, coverage or [], "final")
            attached, relabelled = False, []
            for index, rec in enumerate(recs):
                successor = recs[index + 1] if index + 1 < len(recs) else grouper.open
                following = successor["start"] if successor else None
                if (rl := relabel_rows(rec, following)) and rl[1]:
                    t.executemany("UPDATE sentences SET speaker = ? WHERE rowid = ?",
                                  [(r["speaker"], rid) for r, rid in zip(rl[0], rl[2])])
                    rec["participants"] = sorted({r["speaker"] for r in rl[0] if r.get("speaker") and r["speaker"] not in IGNORE}, key=str)
                    relabelled.append((rec, rl[0], rl[1], following))
                    if lv and overlaps(lv, rec):
                        lv = {**lv, "drafted": True}  # its agent saw other labels: the closing turn resends the final transcript
                elif diarize is None:
                    # Refresh participants from persisted sentences so any async voiceprint backfills or manual
                    # edits completed while the conversation was open are reflected accurately at close.
                    cur_recs = [r for r in db.conversation_records(rec)
                                if rec["start"] <= r["start"] <= rec["end"] and (following is None or r["start"] < following)]
                    if cur_recs:
                        rec["participants"] = sorted(
                            {r["speaker"] for r in cur_recs if r["speaker"] and r["speaker"] not in IGNORE},
                            key=str,
                        )
                st.voiced = [v for v in st.voiced if v["start"] > rec["end"] or (following and v["start"] >= following)]
                db.insert_conversation(t, rec)
                if lv and overlaps(lv, rec):
                    db.put_timeline(rec["id"], lv, t)
                    rec["via_live"] = True  # its agent writes the final summary
                    attached = True
                elif flv and overlaps(flv, rec):
                    db.put_timeline(rec["id"], flv, t)
                    rec["via_live"] = True
                    attached = True
                queue_summary(rec, reason="closed")
            # The first upload after days offline may take this ordinary path, without a late span.
            # A midnight-spanning peer can move the day's single observation to the preceding day.
            affected = {stamp for r in recs if T().memory_capture or r["speech_s"] >= summary.MIN_SPEECH_S
                        for stamp in (r["start"], r["end"])}
            if affected:
                db.stale_recaps(affected, t)
            if hi:
                # to the µs, the sample it is (Segmenter.sample_at): to the ms, a restart took the last samples
                # before it as not final yet (10-24: 11 samples alone to the engine, again and again)
                db.put_kv(f"finalized_to:{device}", hi.isoformat(timespec="microseconds"), t)
            sync_open_sentences(t)
            db.put_kv(f"open_conversation:{device}", grouper.open, t)
            if hi:
                st.drafts = [r for r in st.drafts if r["start"] >= iso(hi)]  # covered by final rows now
            # the analysis ends with its conversation, or when nothing is going on any more (a too short one is dropped)
            live_ends = bool(lv) and (attached or open_view() is None)
            if live_ends:
                db.put_kv(f"live:{device}", None, t)
            final_live_ends = bool(flv) and (
                any(overlaps(flv, rec) for rec in recs) or final_open_view() is None
            )
            if final_live_ends:
                db.put_kv(f"final_live:{device}", None, t)
        if enqueued:
            voiceprint_backfill.notify()
        if hi:
            st.finalized(hi, time.time())
        if rows is not None:
            await ws.broadcast({"type": "final", "device": device, "from": lo, "to": iso(hi), "rows": rows})
        for rec, rs, n, following in relabelled:
            log.info("%s relabelled %d of %d rows of %s", device, n, len(rs), rec["id"])
            ws.note(f"对话 {rec['start'][11:19]}：整段重新认人，{len(rs)} 句里改了 {n} 句", "state")
            until = iso(dt.datetime.fromisoformat(rec["end"]) + dt.timedelta(milliseconds=1))
            await ws.broadcast({"type": "final", "device": device, "from": rec["start"],
                                "to": min(following, until) if following else until, "rows": rs})
        for rec in recs:
            dia.reset()
            ddia.reset()
            anon_map.clear()
            draft_anon_map.clear()
            voiceprint_backfill.on_conversation_closed(device, rec["start"], rec["end"])
            log.info("%s conversation closed %s", device, rec)
            ws.note(f"对话结束：{rec['start'][11:19]} 到 {rec['end'][11:19]}，{rec['sentences']} 句，参与 {'、'.join(rec['participants']) or '—'}", "state")
            await ws.broadcast({"type": "conversation", **db.conversation(rec["id"])})
        if ended_sessions:
            if not recs:
                # Short (<10s) recording explicitly stopped/dropped without creating a conversation row:
                # still reset session-local speaker state and evict its backfill cache boundary.
                dia.reset()
                ddia.reset()
                anon_map.clear()
                draft_anon_map.clear()
            for ended_sid in ended_sessions:
                voiceprint_backfill.on_session_closed(device, ended_sid)
        show_open()
        if final_live_ends:
            st.final_live = None
        if live_ends:
            st.live = None
            await ws.broadcast({"type": "live", "device": device, "live": None})

    def live_due() -> bool:
        return live_analysis_due(
            now=time.time(),
            watch_until=T().watch_until,
            glance_until=T().glance_until,
            live_failed=live_failed,
            wake_at=T().wake_at,
            st=st,
            open_view_fn=open_view,
            final_open_view_fn=final_open_view,
            gap=grouper.gap,
        )

    async def live_update(asked: bool = False):
        nonlocal live_failed
        watched = asked or time.time() <= T().watch_until
        o = open_view() if watched else final_open_view()
        if o is None:  # it closed between the start and now
            return
        if base := select_live_base(st, o, watched=watched):
            lv = base
        else:
            clock = account_time.clock()
            lo = clock.boundary(clock.day(o["start"]))
            lv = live.new(o["start"], device, db.conversations(lo, o["start"]))
        rows, speech = [r for r in o["sentences"] if r.get("text")], o["speech_s"]
        try:
            res = await live.analyze(lv, rows)
        except Exception as e:
            live_failed = time.time()
            log.warning("%s live analysis failed: %r", device, e)
            ws.note(f"{device}：实时分析失败：{str(e)[:120]}，2 分钟后再试", "error")
            return
        res.update(speech_s=speech, wall=time.time(), at=dt.datetime.now().isoformat(timespec="seconds"),
                   upto=rows[-1]["start"], sentences=len(rows), asked=lv.get("asked") or asked)
        is_finalized_only = not res.get("drafted")
        if is_finalized_only and (fv := final_open_view()) and overlaps(res, fv):
            st.final_live = res
            db.put_kv(f"final_live:{device}", res)
            has_push = not isinstance(push_dispatch.get_push_dispatcher(), push_dispatch.NoopPushDispatcher)
            if GLANCE_EVERY_S > 0 and (time.time() <= T().glance_until or has_push):
                await push_dispatch.emit_for_ongoing(fv, res, device=device, lang=T().lang)
        if (v := open_view()) and overlaps(res, v):
            if watched or st.live is None or not st.live.get("drafted"):
                st.live = res
                db.put_kv(f"live:{device}", res)
                await ws.broadcast({"type": "live", "device": device, "live": live.public(res)})
        elif r := db.conn().execute("SELECT id FROM conversations WHERE device = ? AND start <= ? AND end >= ? ORDER BY start DESC",
                                    (device, res["upto"], res["start"])).fetchone():
            db.put_timeline(r[0], res)  # it closed while the call ran

    async def analysis(asked: bool = False):
        try:
            await live_update(asked)
        except Exception:  # a bug here must not end the pipeline beside it (its task group would)
            log.exception("%s live analysis", device)
        finally:
            st.analyzing = False

    def start_analysis(asked: bool = False):
        """One at a time, in the pipeline's task group: it ends with the pipeline."""
        st.analyzing = True
        ptg.start_soon(analysis, asked, name=f"live:{device}")

    def maybe_live():
        if not st.analyzing and live_due():
            start_analysis()

    def ask() -> str | None:
        """立即总结: the live analysis of the conversation going on, now: before its minute of speech, before LIVE_EVERY_S
        more, during a failure's wait. One at a time, and only with speech it has not seen (the page holds its button 10 s
        after a press). None when it started, else why not. Asked once, its agent writes the final summary however short
        it stays (summarize)."""
        o, lv = open_view(), st.live
        if st.analyzing:
            return "[analyzing] 正在分析"
        if not o or not present(st, o, grouper.gap):
            return "[no_open_conversation] 没有进行中的对话"
        if o["speech_s"] <= (lv["speech_s"] if lv and overlaps(lv, o) else 0):
            return "[no_new_speech] 没有新的语音"
        start_analysis(asked=True)
        return None

    def final_row(piece_s: float, sentences: int):
        perf.piece(device, "final", piece_s, sentences, fcost)
        if not st.drafting and dcost:  # no page watches, no draft passes: the draft layer's stream in a row of its own
            perf.piece(device, "draft", None, None, dcost)

    def rebank():
        nonlocal owner
        if (not grouper.open and T().owner is not None and T().owner is not owner
                and voiceprints.policy_allows_vault() and not voiceprints.expired_sources("owner")
                and not db.kv("voiceprints_owner_rebuild")):
            owner = T().owner  # 我 picked on the card (self_answer): from the next conversation on, never the open one
            dia.set_bank(owner)
            ddia.set_bank(owner)

    def plan() -> dict | None:
        """Cut the next gap, quiet interval or speech piece on this device's own audio clock.
        Only cut when settled: the available audio affects pause selection, including when cutting ahead."""
        nonlocal cut_to, gate_at
        if not seg.anchors:
            return None
        base = cut_to or seg.time_at(seg.audio_base)
        st.utts = [u for u in st.utts if u[1] > base]
        rel = lambda t: (t - base).total_seconds()
        end_at = db.kv(f"end_at:{device}")
        force = bool(end_at) and not audio.queued(device)  # the recorder stopped and all its audio is in: no more is coming
        end = rel(seg.time_at(seg.samples))
        known = st.utts + ([(seg.time_at(seg.pending[0]), seg.time_at(seg.pending[1]))] if seg.pending else [])  # one waiting for a merge
        cut = next_cut([(max(0.0, rel(a)), rel(b)) for a, b in known], end, seg.speaking(), force)
        if cut is None:
            return None
        a0 = max(seg.audio_base, seg.sample_at(base))
        b0 = min(seg.samples, seg.sample_at(base + dt.timedelta(seconds=cut)))
        if b0 <= a0:
            # finalized to the very end of a recording, the next one after a pause: the cut fell in the pause, no audio
            # to finalize. The pause has no speech: on to where the audio goes on (10-07: the iPhone's microphone waited
            # here from 17:59 on, 370 pieces queued; a restart started over the same way)
            if a0 < seg.samples and (nxt := seg.time_at(a0)) > base:
                cut_to = gate_at = nxt
                return {"kind": "gap", "base": base, "hi": nxt}
            return None
        x = seg.audio[a0 - seg.audio_base:b0 - seg.audio_base].copy()  # the buffer drops it once cut (feed)
        at = lambda s: seg.time_at(a0 + round(s * SR))  # the piece may span a session boundary, where the clock jumps
        hi = at(len(x) / SR)
        points = [a0] + [i for i, _ in seg.anchors if a0 < i < b0] + [b0]
        heard = [[round(seg.time_at(a).timestamp() * 1000),
                  round((seg.time_at(a) + dt.timedelta(seconds=(b - a) / SR)).timestamp() * 1000)]
                 for a, b in zip(points, points[1:])]
        # no speech: nothing to send, the clock still advances. Nor in less than a VAD frame (25 ms), whatever the VAD is
        # in at the newest audio: a store finalized to the ms before this fix left the last samples of a recording here
        speech = len(x) >= SR // 40 and (any(rel(u[0]) < cut for u in known) or seg.speaking())
        cut_to, gate_at = hi, base
        j = {"kind": "speech" if speech else "quiet", "base": base, "hi": hi, "x": x, "a0": a0, "at": at,
             "heard": heard, "took": 0.0, "cost": {}, "error": None}
        if j["kind"] == "speech":  # the loose VAD's speech as it is now (the buffer moves on); done: prepared
            if asr.OPENAI in (asr.ENGINE, asr.ENGINE_FALLBACK):
                j["window"] = dict(anchors=[i - a0 for i in points[1:-1]], cache={},
                                   on_speed=lambda elapsed, seconds: record_speed(st, elapsed, seconds))
            j["speech"], j["done"] = speech_in(seg, a0, len(x)), anyio.Event()
        return j

    async def prepare(j: dict):
        """A speech piece's ASR call (FINAL_ASR_CONCURRENCY). In the default decoupled mode (`diarize is None`),
        prepare() runs ASR only and never waits on `/embed`, `/segment`, or `/music`; voiceprints and music tags
        are backfilled asynchronously by `voiceprint_backfill`. Opt-in Nemotron diarization (`diarize is not None`)
        keeps synchronous word-level splitting so 1->N row boundaries are established before row-ID assignment."""
        t = time.perf_counter()
        try:
            if "asr_segs" not in j:
                with perf.timed(j["cost"], "asr_ms"):
                    j["asr_segs"] = await asr.engine_segs(j["x"], j["speech"], device=device, **j.get("window", {}))
            segs = _clone_segs(j["asr_segs"])
            if diarize is None:
                j["trace"] = TrackTrace()
                j["vs"] = None
                j["segs"] = segs
            else:
                async with embeds:
                    with perf.timed(j["cost"], "embed_ms"):  # with music.py's YAMNet when on
                        j["trace"] = TrackTrace()
                        j["voice_stamp"] = voiceprints.matching_stamp()
                        voiceprints.restrict_segments(segs, j["at"])
                        j["vs"] = await anyio.to_thread.run_sync(
                            voices, embed, segs, j["x"], state["music"], state["turns"], diarize, j["trace"], limiter=threads.INFER)
                j["segs"] = segs
        except Exception as e:
            j["error"] = e
        finally:
            j["took"] = time.perf_counter() - t  # refine's ms: what the piece took, not its wait for those before it
            j["done"].set()

    async def finish(j: dict) -> bool:
        """Commit a finalized piece in order; False when it failed (prepare it again). In default decoupled mode
        (`diarize is None`), ASR text is committed immediately with session-local anonymous speakers (engine_speaker
        or S?) and enqueued into `voiceprint_jobs` for asynchronous voiceprint backfill — never waiting on remote
        `/embed`, `/segment`, or `/music`."""
        nonlocal owner, owner_policy_transient
        x, base, hi, heard = j.get("x"), j["base"], j["hi"], j.get("heard")
        if j["kind"] == "gap":
            await commit(grouper.advance(hi), [], iso(base), hi)
            return True
        if j["kind"] == "quiet":
            with perf.timed(fcost, "commit_ms"):  # no rows: pages still drop their drafts of this time
                await commit(grouper.advance(hi), [], iso(base), hi, heard)
            final_row(len(x) / SR, 0)
            return True
        at, t = j["at"], time.perf_counter()
        was_open = bool(grouper.open)
        perf.add(fcost, **j["cost"])  # a failed try's too, as before
        j["cost"] = {}
        degraded = None
        if diarize is None:
            if j["error"]:
                log.warning("%s final piece failed: %r", device, j["error"])
                ws.note(f"{device}：定稿引擎调用失败：{str(j['error'])[:120]}，稍后重试这一块", "error")
                st.refine = {"error": str(j["error"])[:200]}
                j["retry_wait"] = getattr(j["error"], "retry_after_s", None) or FINAL_RETRY_S
                return False
            segs = _clone_segs(j["segs"])
            _assign_anon_speakers(segs, anon_map, len(x) * 1000.0 / SR)
            engine = segs[0]["engine"] if segs else None
            by_label = {g["speaker"]: 0.0 for g in segs}
            lo, hi, rows = final_rows(segs, {g["speaker"]: g["speaker"] for g in segs}, base, len(x) / SR, None, 0.0, at, 0.0)
            alignment.attach(rows, segs, at, layer="final", commit=state.get("commit"))
            db.identify_finals(device, rows)
            row_eng = _row_engine_speakers(segs, len(rows))
            row_segs = _row_segments(segs, len(rows), at)
            with open(T().data / f"{lo.date()}.passes.jsonl", "a", encoding="utf-8") as f:
                ranges = [[iso(dt.datetime.fromtimestamp(x / 1000)) for x in r] for r in heard]
                f.write(json.dumps({"at": dt.datetime.now().isoformat(timespec="seconds"), "layer": "final", "device": device, "t0": iso(base), "since": 0.0,
                                    "from": iso(lo), "to": iso(hi), "audio_ranges": ranges, "segs": segs,
                                    **j["trace"].fields()}, ensure_ascii=False) + "\n")
            shown = dt.datetime.now()
            for r in rows:
                r["source"], r["engine"], r["shown_at"] = device, engine, iso(shown)
                st.final_latency.append(round((shown - dt.datetime.fromisoformat(r["end"])).total_seconds(), 1))
            del st.final_latency[:-10]
            closed = []
            ended_sessions: list[int] = []
            row_session_ids: list[int | None] = []
            for r in rows:
                prev_open = grouper.open
                c_now = grouper.sentence(r)
                if prev_open is not None and grouper.open is not prev_open:
                    if prev_open.get("session_id") is not None:
                        ended_sessions.append(int(prev_open["session_id"]))
                closed.extend(c_now)
                if grouper.open is not None:
                    if grouper.open.get("session_id") is None:
                        with db.tx() as t_seq:
                            grouper.open["session_id"] = db.bump_kv(f"voiceprint_session_seq:{device}", t_seq)
                    row_session_ids.append(int(grouper.open["session_id"]))
                else:
                    row_session_ids.append(None)
            prev_open = grouper.open
            adv_closed = grouper.advance(hi)
            if prev_open is not None and grouper.open is not prev_open:
                if prev_open.get("session_id") is not None:
                    ended_sessions.append(int(prev_open["session_id"]))
            closed += adv_closed
            # Evaluate policy once outside the write tx; never permanently stamp allow_owner=0 on transient policy outages
            # while still honoring the no-mid-conversation-selfvoice contract when no owner was enrolled at conversation start.
            pstate_fin, d_fin = voiceprints.policy_state()
            if pstate_fin == "allow" and (owner_policy_transient or not was_open):
                # Refresh owner bank on policy recovery or at the start of a new conversation (reusing d_fin: 0 extra policy calls).
                fresh_owner, fresh_people = voiceprints.matching_banks(d_fin)
                owner = fresh_owner
                dia.set_bank(fresh_owner)
                dia.people = fresh_people
                stamps[dia] = voiceprints.matching_stamp(d_fin)
                owner_policy_transient = False
            allow_owner_now = bool(owner) or (pstate_fin == "transient")
            with perf.timed(fcost, "commit_ms"):
                await commit(
                    closed, rows, iso(lo), hi, heard,
                    enqueue_speakers=row_eng, allow_owner=allow_owner_now,
                    piece_key=iso(base), session_ids=row_session_ids,
                    segments_by_row=row_segs, ended_sessions=ended_sessions,
                )
            final_row(len(x) / SR, len(rows))
            st.refine = {"at": dt.datetime.now().isoformat(timespec="seconds"), "ms": round((j["took"] + time.perf_counter() - t) * 1000),
                            "engine": engine, "speakers": by_label, "changed": len(rows), "piece_s": round(len(x) / SR),
                            "backlog_s": round((seg.time_at(seg.samples) - hi).total_seconds())}
            log.info("final %s: %s", device, st.refine)
            ws.note(f"定稿一块：{device} {lo.strftime('%H:%M:%S')}–{hi.strftime('%H:%M:%S')}（{len(x) / SR:.0f} s）给 {engine or asr.ENGINE}，"
                 f"{st.refine['ms'] / 1000:.1f} s，{len(rows)} 句，积压 {st.refine['backlog_s']} s")
            if segs and segs[0].get("fallback"):
                ws.note(f"{device}：定稿引擎失败（{segs[0]['fallback'][:120]}），这一块改用 {engine}", "warn")
            if grouper.open and not was_open:
                ws.note(f"{device}：对话开始 {grouper.open['start'][11:19]}", "state")
            return True

        stamp = refresh_bank(dia)
        m0 = dia.mark()
        try:
            if j["error"]:
                raise j["error"]
            segs = list(j["segs"])  # label() puts a split sentence's parts in it: a retry starts from the engine's again
            if j.get("voice_stamp") != stamp:
                j["vs"] = [None] * len(segs)
            with perf.timed(fcost, "embed_ms"):
                marks = await anyio.to_thread.run_sync(label, dia, segs, j["vs"], limiter=threads.INFER)
        except Exception as e:
            dia.rollback(m0)
            root = threads.first(e)
            reason = compute.sample_error_reason(root)
            if reason is None or "asr_segs" not in j:
                log.warning("%s final piece failed: %r", device, e)
                ws.note(f"{device}：定稿引擎调用失败：{str(e)[:120]}，稍后重试这一块", "error")
                st.refine = {"error": str(e)[:200]}
                j["retry_wait"] = getattr(j["error"], "retry_after_s", None) or FINAL_RETRY_S
                return False
            tries = j["sample_tries"] = j.get("sample_tries", 0) + 1
            limit = max(1, FINAL_SAMPLE_ERROR_TRIES)
            if tries < limit:
                wait = min(FINAL_SAMPLE_ERROR_BACKOFF_S[0] * (2 ** (tries - 1)), FINAL_SAMPLE_ERROR_BACKOFF_S[1])
                log.warning("%s final piece sample error (%s, try %d/%d), retrying in %.0f s: %r",
                            device, reason, tries, limit, wait, root)
                ws.note(f"{device}：定稿推理样本错误（{reason}，第 {tries}/{limit} 次），{wait:.0f} 秒后重试", "warn")
                st.refine = {"error": str(root)[:200], "sample_tries": tries}
                j["retry_wait"] = wait
                return False
            degraded = reason
            segs = _clone_segs(j["asr_segs"])
            j["vs"] = [None] * len(segs)
            j["trace"] = TrackTrace()
            j["error"] = None
            log.error("%s final piece sample error (%s) after %d tries; committing %d sentences as S? without voiceprints: %r",
                      device, reason, tries, len(segs), root)
            ws.note(f"{device}：定稿推理持续样本错误（{reason}，已重试 {tries} 次），本块 {len(segs)} 句保留文字并降级为 S?", "error")
            with perf.timed(fcost, "embed_ms"):
                marks = await anyio.to_thread.run_sync(label, dia, segs, j["vs"], limiter=threads.INFER)
        voiceprints.filter_labels(segs, stamp)
        engine = segs[0]["engine"] if segs else None
        by_label = {}
        for g in segs:  # summary log for st.refine["speakers"]; rows keep per-segment confidence
            g.pop("_no_voice", None)
            by_label[g["speaker"]] = max(by_label.get(g["speaker"], 0.0), g["confidence"])
        lo, hi, rows = final_rows(segs, {g["speaker"]: g["speaker"] for g in segs}, base, len(x) / SR, None, 0.0, at, 0.0)
        alignment.attach(rows, segs, at, layer="final", commit=state.get("commit"))
        db.identify_finals(device, rows)
        reviewed = bool(j["trace"].pyannote_reviewed)
        st.voiced += [{"start": iso(at(g["start_ms"] / 1000)), "dur": (g["end_ms"] - g["start_ms"]) / 1000,
                          "e": dia.E[m[0] - 1] if m else None,  # no embedding leaves the row anonymous
                          "key": group_key(g, iso(base)), "track": track_key(g, iso(base)),
                          "pyannote_reviewed": bool(g.get("pyannote_reviewed") or reviewed),
                          "row": rows[g["row"]]["id"] if g["row"] is not None else None}
                         for g, m in zip(segs, marks)]
        with open(T().data / f"{lo.date()}.passes.jsonl", "a", encoding="utf-8") as f:  # every piece's raw engine output, for tracing lost rows
            ranges = [[iso(dt.datetime.fromtimestamp(x / 1000)) for x in r] for r in heard]
            f.write(json.dumps({"at": dt.datetime.now().isoformat(timespec="seconds"), "layer": "final", "device": device, "t0": iso(base), "since": 0.0,
                                "from": iso(lo), "to": iso(hi), "audio_ranges": ranges, "segs": segs,
                                **j["trace"].fields()}, ensure_ascii=False) + "\n")
        shown = dt.datetime.now()
        for r in rows:
            r["source"], r["engine"], r["shown_at"] = device, engine, iso(shown)
            st.final_latency.append(round((shown - dt.datetime.fromisoformat(r["end"])).total_seconds(), 1))
        del st.final_latency[:-10]
        closed = [c for r in rows for c in grouper.sentence(r)]
        closed += grouper.advance(hi)
        embs = []
        if T().seg_emb and stamp[2]:
            try:
                embs = seg_embs(device, segs, j["vs"], at)
            except Exception as e:  # only beside the rows: never holds them up
                log.warning("%s: segment voiceprints not kept: %r", device, e)
                st.seg_emb_failed += 1
        with perf.timed(fcost, "commit_ms"):
            await commit(closed, rows, iso(lo), hi, heard, embs=embs, voice_stamp=stamp)
        final_row(len(x) / SR, len(rows))
        st.refine = {"at": dt.datetime.now().isoformat(timespec="seconds"), "ms": round((j["took"] + time.perf_counter() - t) * 1000),
                        "engine": engine, "speakers": by_label, "changed": len(rows), "piece_s": round(len(x) / SR),
                        "backlog_s": round((seg.time_at(seg.samples) - hi).total_seconds()),
                        **({"degraded": degraded} if degraded else {})}
        log.info("final %s: %s", device, st.refine)
        ws.note(f"定稿一块：{device} {lo.strftime('%H:%M:%S')}–{hi.strftime('%H:%M:%S')}（{len(x) / SR:.0f} s）给 {engine or asr.ENGINE}，"
             f"{st.refine['ms'] / 1000:.1f} s，{len(rows)} 句，积压 {st.refine['backlog_s']} s")
        if segs and segs[0].get("fallback"):
            ws.note(f"{device}：定稿引擎失败（{segs[0]['fallback'][:120]}），这一块改用 {engine}", "warn")
        if grouper.open and not was_open:
            ws.note(f"{device}：对话开始 {grouper.open['start'][11:19]}", "state")
        return True

    def settled() -> bool:
        """The feed rests: it waits at its buffer gate (full()), or the queue reader waits for a piece (all audio there
        is now is in). One piece at a time cut each piece as finalization reached it, the feed having caught up."""
        return st.read_idle or waiting and full()

    async def final_loop():
        """Pieces cut in order (plan), up to FINAL_ASR_CONCURRENCY of them on their way at once (prepare: only in a
        backlog, one at a time otherwise), labelled and committed in order (finish); a piece that failed is tried again
        after 10 s, those after it waiting."""
        jobs = collections.deque()
        owner = T()
        try:
            await finalize_batches(owner, jobs)
        finally:
            if jobs:
                owner.active_batches -= 1
        if owner.draining:
            await anyio.sleep_forever()

    async def finalize_batches(owner, jobs):
        nonlocal gate_at
        async with anyio.create_task_group() as tg:
            while True:
                while True:
                    rebank()
                    if owner.draining and not jobs:
                        await anyio.sleep_forever()
                    while not owner.draining and len(jobs) < FINAL_ASR_CONCURRENCY and settled():
                        if not (j := plan()):
                            if not jobs:  # one at a time: finalized to cut_to, waiting for more audio
                                gate_at = cut_to
                            break
                        if not jobs:
                            owner.active_batches += 1
                        jobs.append(j)
                        if j["kind"] == "speech":
                            tg.start_soon(prepare, j, name=f"prepare:{device}")
                    if not jobs and not settled():  # the feed is on its way to the next piece's audio
                        await anyio.sleep(0.1)
                        continue
                    if not jobs:
                        break
                    if "done" in jobs[0] and not jobs[0]["done"].is_set():
                        with anyio.move_on_after(0.25):  # meanwhile the feed may let the next piece be cut
                            await jobs[0]["done"].wait()
                        continue
                    j = jobs[0]
                    if isinstance(j.get("error"), tenant.TenantDraining):
                        return  # join later preparations without committing past this window
                    if not await finish(j):
                        if not await tenant.retry_when_active(j.pop("retry_wait", FINAL_RETRY_S)):
                            # Wait for outstanding submissions before returning from the task group.
                            # The persisted cursor still precedes the failed window.
                            return
                        if j["error"]:
                            j.update(error=None, done=anyio.Event())
                            tg.start_soon(prepare, j, name=f"prepare:{device}")
                        break
                    jobs.popleft()
                    if not jobs:
                        owner.active_batches -= 1
                    maybe_live()
                closed, was = [], grouper.open
                end_at = db.kv(f"end_at:{device}")
                final_all = not seg.anchors or (st.done_to and (seg.time_at(seg.samples) - st.done_to).total_seconds() < 0.5)
                if end_at and not audio.queued(device) and final_all:
                    closed += grouper.end(dt.datetime.fromisoformat(end_at))  # the recorder stopped and its last audio is final
                    db.put_kv(f"end_at:{device}", None)
                idle = grouper.tick()  # the safety net: nothing at all for IDLE_S (the recorder died without an end)
                if idle:
                    ws.note(f"{device}：20 分钟没有任何事件，按兜底规则关闭对话", "warn")
                closed += idle
                if grouper.open is not was:  # closed, or dropped as too short (nothing closed): the store and pages too
                    ended = [int(was["session_id"])] if was and was.get("session_id") is not None else []
                    await commit(closed, ended_sessions=ended)
                maybe_live()
                await anyio.sleep(2)

    def drafting() -> bool:
        """Only a watcher and this device's live edge determine whether to draft."""
        ok = (time.time() < T().watch_until and bool(dseg.anchors) and st.edge_end is not None
              and (dt.datetime.now() - st.edge_end).total_seconds() < LIVE_AUDIO_S)
        if not ok:
            st.drafting = st.draft_paused = False
        return ok

    async def publish_drafts(rows: list[dict], upto: dt.datetime, engine: str):
        """Store, push and advance draft_to: a crash after this does not redo these rows."""
        shown = dt.datetime.now()
        for r in rows:
            r["id"], r["state"] = "d" + r["id"][1:], "draft"
            r["source"], r["engine"], r["shown_at"] = device, engine, iso(shown)
            st.latency.append(round((shown - dt.datetime.fromisoformat(r["end"])).total_seconds(), 1))
        del st.latency[:-10]
        with db.tx() as t:
            voiceprints.filter_labels(rows, stamps[ddia])
            db.insert_drafts(t, rows)
            db.put_kv(f"draft_to:{device}", iso(upto), t)
        st.draft_to = upto
        done = st.done_to
        st.drafts += [r for r in rows if not done or r["start"] >= iso(done)]
        if rows:
            await ws.broadcast({"type": "draft", "device": device, "rows": rows})
        show_open()
        maybe_live()

    draft_cache = {}
    draft_base = None

    async def draft_pass(end: dt.datetime | None = None, engine: str | None = None) -> bool:
        """One draft pass; True when more remains. Timer (end None): [draft_to - margin, + window], rows near its end
        left open; VAD: from 1 s before the first undrafted utterance to `end`, a point in the pause after one. By
        `engine`, else window_engine(), then ENGINE_FALLBACK (engine_segs)."""
        nonlocal draft_base
        engine = engine or asr.window_engine()
        use_blocks = asr.OPENAI in (engine, asr.ENGINE_FALLBACK)
        if engine == asr.OPENAI and time.monotonic() < st.slow_until:
            st.draft_paused, st.drafting = True, False
            return False
        dto = st.draft_to
        t_run = time.perf_counter()
        if end is None:
            t0, x = dseg.window(REFINE_WINDOW_S, dto - dt.timedelta(seconds=REFINE_MARGIN_S))
        else:
            us = st.draft_utts = [u for u in st.draft_utts if u[1] > dto]
            if not us:
                return False
            start = max(us[0][0] - dt.timedelta(seconds=1), dto - dt.timedelta(seconds=REFINE_MARGIN_S))
            t0, x = dseg.window(min(REFINE_WINDOW_S, (dseg.sample_at(end) - dseg.sample_at(start)) / SR), start)
        a0 = dseg.sample_at(t0)
        at = lambda s: dseg.time_at(a0 + int(s * SR))
        since = max(0.0, (dseg.sample_at(dto) - a0) / SR)
        edge = 0.0 if end is not None and len(x) / SR < REFINE_WINDOW_S else EDGE_S  # a window cut short of its pause may end mid-sentence
        if len(x) / SR - since < (0.3 if end is not None else EDGE_S + 10):
            return False
        hi = at(len(x) / SR - EDGE_S)
        if end is None and not dseg.speaking() and (st.last_speech is None or st.last_speech <= dto):
            st.draft_to = hi  # silence: nothing to send
            db.put_kv(f"draft_to:{device}", iso(hi))
            return (dseg.time_at(dseg.samples) - hi).total_seconds() > REFINE_WINDOW_S - REFINE_MARGIN_S
        sent, n_rows = since, 0  # seconds into the window up to which rows went out while the call ran

        async def publish(rows: list[dict], upto: dt.datetime, engine: str):
            nonlocal n_rows
            with perf.timed(dcost, "commit_ms"):
                await publish_drafts(rows, upto, engine)
            n_rows += len(rows)

        async def early(segs: list[dict]):
            """An answer during the call: its sentences but the last (it may still grow) go out now, labelled in order."""
            nonlocal sent
            segs = clip_turns(segs[:-1], sent)
            if not segs:
                return
            _assign_anon_speakers(segs, draft_anon_map)
            rows = final_rows(segs, {g["speaker"]: g["speaker"] for g in segs}, t0, len(x) / SR, None, sent, at, 0.0)[2]
            sent = segs[-1]["end_ms"] / 1000
            await publish(rows, at(sent), segs[0]["engine"])

        options = {}
        if use_blocks:
            if draft_base != (a0, since):
                draft_cache.clear()
                draft_base = (a0, since)
            options = dict(anchors=[i - a0 for i, _ in dseg.anchors if a0 < i < a0 + len(x)],
                           draft_range=(round(since * SR), len(x) - round(edge * SR)), cache=draft_cache,
                           on_speed=lambda elapsed, seconds: record_speed(st, elapsed, seconds))
        send, answers = anyio.create_memory_object_stream(math.inf)
        got = []

        async def call():
            with send, perf.timed(dcost, "asr_ms"):  # closed when the call ends, and with it the answers
                got.append(await asr.engine_segs(x, speech_in(dseg, a0, len(x)), send.send_nowait, engine, "draft", device, **options))
        try:
            with answers:
                async with anyio.create_task_group() as tg:  # a pass failing or cancelled takes its engine call with it
                    tg.start_soon(call)
                    async for segs in answers:  # a 5 min backfill window: its first sentences in ~3 s, not after the whole call
                        await early(segs)
            raw = got[0]
            segs = clip_turns(raw, sent)
            _assign_anon_speakers(segs, draft_anon_map)
        except Exception as e:
            e = threads.first(e)
            if isinstance(e, tenant.TenantDraining):
                await anyio.sleep_forever()
            log.warning("%s draft pass failed: %r", device, e)
            st.draft = {"error": str(e)[:200]}
            return False
        # Only complete blocks went out. Do not drop the last one a second time at EDGE_S,
        # or advance past an unfinished tail. Even a completed empty response counts.
        window_s = len(x) / SR
        if use_blocks and (raw[0]["engine"] if raw else engine) == asr.OPENAI:
            if not draft_cache:
                return False
            window_s = max(b for a, b in draft_cache) / SR
            draft_cache.clear()
            if window_s <= sent:
                return False
            edge = 0
        lo, hi, rows = final_rows(segs, {g["speaker"]: g["speaker"] for g in segs}, t0, window_s, None, sent, at, edge)
        hi = max(hi, at(sent))  # rows that went out early near the window's end: never draft them twice
        with open(T().data / f"{lo.date()}.passes.jsonl", "a", encoding="utf-8") as f:
            f.write(json.dumps({"at": dt.datetime.now().isoformat(timespec="seconds"), "layer": "draft", "t0": iso(t0), "since": since,
                                "early_to": sent, "from": iso(at(since)), "to": iso(hi), "segs": raw}, ensure_ascii=False) + "\n")
        engine = raw[0]["engine"] if raw else engine
        await publish(rows, hi, engine)
        perf.piece(device, "draft", len(x) / SR, n_rows, dcost)
        st.draft = {"at": dt.datetime.now().isoformat(timespec="seconds"), "ms": round((time.perf_counter() - t_run) * 1000),
                       "engine": engine, "changed": n_rows, "early_s": round(sent - since), "to": iso(hi)}
        log.info("draft %s: %s", device, st.draft)
        if end is not None:  # pauses that came during the pass have set wake again
            return len(x) / SR >= REFINE_WINDOW_S
        return (dseg.time_at(dseg.samples) - hi).total_seconds() > REFINE_WINDOW_S - REFINE_MARGIN_S

    def catch_up(how: str) -> bool:
        """Moves draft_to to where drafts or final rows stop, but no further back than DRAFT_BACK_S: a page that opens
        sees the minutes not final yet, not a backlog. True when this starts a watch."""
        floor = dseg.time_at(dseg.samples) - dt.timedelta(seconds=DRAFT_BACK_S)
        st.draft_to = max(t for t in (st.draft_to, st.done_to, floor, dseg.time_at(dseg.audio_base)) if t)
        if st.drafting:
            return False
        st.drafting = True
        st.latency.clear()  # counted afresh: the rows of an earlier watch say nothing of this one
        ws.note(f"{device}：页面在看，开始出初稿（{how}从 {st.draft_to.strftime('%H:%M:%S')} 起）", "state")
        return True

    async def draft_round(engine: str | None = None):
        """The draft passes after the next pause, or REFINE_EVERY_S without one, while drafting(); by `engine`, else
        window_engine(), then ENGINE_FALLBACK (engine_segs)."""
        with anyio.move_on_after(REFINE_EVERY_S):  # a pause after speech drafts at once; the timer covers pause-less speech
            await st.wake.wait()
        by_vad = st.take_draft_wake()
        if not drafting():
            return
        if (engine or asr.window_engine()) == asr.OPENAI:
            backlog, _ = await anyio.to_thread.run_sync(audio.backlog, device, st.done_to, limiter=threads.DB)
            st.draft_paused = pause_draft(st, backlog)
            if st.draft_paused:
                st.drafting = False
                return
        if catch_up(""):
            while await draft_pass(engine=engine):  # what came before the page opened, in windows
                pass
        if by_vad:
            while st.vad_to and st.vad_to > st.draft_to and await draft_pass(st.vad_to, engine):
                pass
        else:
            while await draft_pass(engine=engine):
                pass

    async def draft_loop():
        while True:
            await draft_round()

    async def stream_sentence(g: dict, base: int):
        """A sentence of the streaming session that began at stream sample `base`: one still being said goes to the
        pages as `partial` (replaced by the next one); one it ended becomes a draft row, labelled as a draft pass's."""
        a = base + g["start_ms"] * SR // 1000
        b = max(a, base + g["end_ms"] * SR // 1000)
        at = lambda s: dseg.time_at(a + int(s * SR))
        if not g["final"]:
            st.partial = {"id": "p" + device, "start": at(0).isoformat(timespec="milliseconds"), "end": at((b - a) / SR).isoformat(timespec="milliseconds"),
                          "speaker": "", "text": g["text"], "state": "draft", "source": device, "engine": "qwen-stream"}
            await ws.broadcast({"type": "partial", "device": device, "row": st.partial})
            return
        st.partial = None
        seg = {"start_ms": 0, "end_ms": (b - a) * 1000 // SR, "text": g["text"], "speaker": None}
        _assign_anon_speakers([seg], draft_anon_map)
        rows = final_rows([seg], {seg["speaker"]: seg["speaker"]}, at(0), (b - a) / SR, None, 0.0, at, 0.0)[2]
        await publish_drafts(rows, at((b - a) / SR), "qwen-stream")
        st.draft = {"at": dt.datetime.now().isoformat(timespec="seconds"), "engine": "qwen-stream", "to": iso(st.draft_to)}

    async def stream_loop():
        """DRAFT_ENGINE qwen-stream: while drafting(), one streaming session (qwen_stream) fed the draft stream's audio as
        it comes, every 0.2 s, from where drafts or final rows stop (as draft_loop); each sentence it ends is a draft row
        at once, the one still being said is shown as `partial`. A session opens only when there is audio past that
        point and is finished once STREAM_IDLE_S pass without new audio (a phone with its screen off sends a minute at
        once: a session a minute). A session that ends (idle, the page went, the server closed it, it failed) is one
        call in the calls table; the next starts again at the end of the last draft row, or of the audio a finished
        session heard. One that failed hands the drafts to draft passes (draft_round) by ENGINE_FALLBACK (window_engine
        when there is none) for STREAM_RETRY_S, then the next session is tried: one that hears a sentence or ends takes
        them back."""
        down, retry_at = None, 0.0  # since when sessions fail (monotonic; None: they work), and when to try the next

        def up():
            nonlocal down
            if down is not None:
                log.info("%s draft stream back after %.0f s of draft passes", device, time.monotonic() - down)
                down = None
        while True:
            await anyio.sleep(1)
            if time.monotonic() < retry_at:
                await draft_round(asr.ENGINE_FALLBACK or asr.window_engine())
                continue
            if not drafting():
                continue
            await tenant.wait_processing(park_on_drain=True)
            catch_up("实时流，")
            base = max(dseg.audio_base, dseg.sample_at(st.draft_to))
            if dseg.samples <= base:
                continue  # nothing to send: the server would end the session after 23 s and count it failed
            sent, t, err, finished = base, time.perf_counter(), None, False
            session = qwen_stream.Session()
            try:
                async with session as s, anyio.create_task_group() as tg:
                    async def pump():
                        nonlocal sent, finished
                        new = time.perf_counter()
                        while drafting() and time.perf_counter() - new < STREAM_IDLE_S:
                            if dseg.samples > sent:
                                lo, sent = max(sent, dseg.audio_base), dseg.samples
                                await s.send(gain.to16(dseg.audio[lo - dseg.audio_base:sent - dseg.audio_base], device).tobytes())
                                new = time.perf_counter()
                            await anyio.sleep(0.2)
                        await s.finish()
                        finished = True
                    tg.start_soon(pump)
                    async for g in s.results():
                        up()
                        await stream_sentence(g, base)
                    tg.cancel_scope.cancel()  # the task finished: no more audio into it
                up()
                if finished:  # every sentence of what it heard is a draft row, after the last one no speech: not sent again
                    st.draft_to = max(st.draft_to, dseg.time_at(sent))
                    db.put_kv(f"draft_to:{device}", iso(st.draft_to))
                log.info("%s draft stream ended after %.0f s, %.0f s of audio", device, time.perf_counter() - t, (sent - base) / SR)
            except BaseException as e:
                err = threads.first(e)
                if not isinstance(err, Exception):
                    raise
                log.warning("%s draft stream failed after %.0f s: %r", device, time.perf_counter() - t, err)
                st.draft = {"error": str(err)[:200]}
                if down is None:
                    down = time.monotonic()
                    log.warning("%s draft stream down: draft passes by %s until a session works, one tried every %d s",
                                device, asr.ENGINE_FALLBACK or asr.window_engine(), STREAM_RETRY_S)
                retry_at = time.monotonic() + STREAM_RETRY_S
            finally:
                duration = (sent - base) / SR
                db.add_call("draft", "qwen-stream", device, round((time.perf_counter() - t) * 1000), err and asr.failure(err),
                            duration, **qwen_stream.usage(session, duration))
            st.partial = None
            await ws.broadcast({"type": "partial", "device": device, "row": None})

    async def forever(part):
        await part()
        raise RuntimeError(f"{part.__name__} returned")

    # each part runs for good: the first to end (an exception) ends the pipeline, its task group taking the others and
    # the live analysis with it (nothing left behind: two readers on one device would both move its queue), and
    # lasting() starts it again whole
    try:
        async with anyio.create_task_group() as ptg:
            st.ask = ask
            drafts = stream_loop if asr.DRAFT_ENGINE == "qwen-stream" else draft_loop
            for name, part in (("feed", feed), ("edge", edge_feed), ("draft", drafts), ("final", final_loop)):
                ptg.start_soon(forever, part, name=f"{name}:{device}")
    finally:
        st.ask = None  # no task group to run in until lasting() starts it again
        T().read_to.pop(device, None)
        T().dias.remove(dia)
        T().dias.remove(ddia)
