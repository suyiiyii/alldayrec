"""Voices: the voiceprints of closed live conversations (voices_loop), and the 「哪个是你？」 and 「这是你吗？」 cards each
round of them may pop (selfvoice.py)."""
import datetime as dt
import json
import logging

import anyio.to_thread
import numpy as np
from fastapi import APIRouter, HTTPException, Request

from alldayrec import compute
from alldayrec import db
from alldayrec import audio_window, people
from alldayrec import selfvoice
from alldayrec import sounds
from alldayrec import threads
from alldayrec import voice_tools
from alldayrec import voiceprints
from alldayrec import ws
from alldayrec.core import all_conversations, conversation_rows, find_conversation, owner_npz, state
from alldayrec.bank import current_owner, save_owner
from alldayrec.people import self_voices, speaker_groups
from alldayrec.voice_learning import enroll_soon, label_voice, learnable, voice_of
from alldayrec.tenant import T

log = logging.getLogger("live")
router = APIRouter()


async def voices_loop():
    """Voiceprints for the labels of closed live conversations (history ones are uploaded; label_voice): up to 4
    sentences of >= 1.5 s, each capped at 15 s, independent of its summary. speech_s is the label's total sentence duration.
    Short voices keep their clips and suggestions; learning 我 still needs ME_MIN_S per click. A conversation without
    a recording here is marked and not retried. Automatic people need enough non-media speech across conversations."""
    while True:
        if voiceprints.cleanup_pending():
            await anyio.to_thread.run_sync(lambda: voiceprints.clear_voiceprints(retry_only=True), limiter=threads.DB)
        await anyio.to_thread.run_sync(speaker_groups, limiter=threads.DB)  # warm: the page's first load would otherwise wait seconds
        await anyio.sleep(300)
        if not state.get("embed") or not voiceprints.policy_allows_others():
            continue
        generation = voiceprints.clear_generation()
        seen, convs = await anyio.to_thread.run_sync(lambda: (db.voiced_conversations(), all_conversations()), limiter=threads.DB)
        since = (dt.date.today() - dt.timedelta(days=3)).isoformat()
        cleared_at = db.kv("voiceprints_cleared_at") or ""
        for c in convs:
            if c["start"] < since or c["id"] in seen or c["end"] <= cleared_at:
                continue
            if db.has_pending_voiceprints(c.get("device"), c["start"], c["end"]):
                continue
            if generation != voiceprints.clear_generation() or not voiceprints.policy_allows_others():
                break
            revision = db.kv(f"conversation_revision:{c['id']}")
            rows = conversation_rows(c)
            by = {}
            cutoff = voiceprints.extraction_cutoff_ms()
            for r in rows:
                if (r.get("speaker") and r["speaker"] != "S?" and not r.get("music") and not r.get("dictation")
                        and (cutoff is None or db.ms(r["start"]) > cutoff)):
                    by.setdefault(r["speaker"], []).append(r)
            out = []
            for label, rs in by.items():
                if v := await label_voice(c, label, rs):
                    out.append(v)
            with db.tx() as t:
                if generation != voiceprints.clear_generation(t) or not voiceprints.policy_allows_others():
                    break  # discard this round, including its already computed embeddings
                if db.resolve_conversation(c["id"]) != c["id"] or db.kv(f"conversation_revision:{c['id']}") != revision:
                    continue
                db.insert_voices(t, out or [{"conv": c["id"]}])
                # The learning gate needs full provenance. insert_voices records retention even with the gate off.
                if sounds.BG_GATE:
                    t.executemany("UPDATE voices SET used = ? WHERE conv = ? AND label = ?", [(json.dumps(v["used"]), v["conv"], v["label"]) for v in out])
            T().speakers["at"] = 0.0
        if generation != voiceprints.clear_generation():
            continue
        try:
            await self_round()
        except Exception:
            log.exception("self voice round")
        try:
            await check_round()
        except Exception:
            log.exception("voice check round")


# 「哪个是你？」(selfvoice.py): on an instance without 我's voiceprint a card lets the user pick their own voice;
# the pick is written as that voiceprint and the pipelines take it from their next conversation on
CLIP_CONVS = 6  # a candidate's clips come from its biggest conversations: a sentence decoded costs ~5 CPU-s of ReDimNet2


def self_cands() -> list[dict]:
    """self_voices, those the card's candidates are made of: BG_GATE in effect, only those shown free of music under
    them (voice_of; a voice made before the gate is not one), so that the bank picked is one self_answer can learn."""
    vs = self_voices()
    return [v for v in vs if voice_of(v["conv"], v["label"])] if sounds.gating() else vs


def self_bank(members: list | None) -> np.ndarray | None:
    """BG_GATE: a candidate's bank again from its voices (members, conv and label) still shown free of music under
    them now (voice_of: scores may have come in since the card), the unit mean selfvoice.wearer makes; None: none
    left, or a card made before the gate (no members), nothing to learn."""
    es = [selfvoice.unit(v[0]) for c, label in members or [] if (v := voice_of(c, label))]
    return selfvoice.unit(np.mean(es, 0)) if es else None


async def self_round():
    """After the voices of closed conversations came in: pop the card when it is due (selfvoice.due). Off while 我 has a
    voiceprint (a hand-made npz, or the one picked here)."""
    if not voiceprints.policy_allows_others():
        return
    generation = voiceprints.clear_generation()
    st = await anyio.to_thread.run_sync(db.kv, "selfvoice", limiter=threads.DB) or {}
    if owner_npz().exists() or st.get("card"):  # the card up waits for the user; nothing else changes st meanwhile
        return
    vs = await anyio.to_thread.run_sync(self_cands, limiter=threads.DB)
    if not vs:
        return
    now = dt.datetime.now()
    st.setdefault("first_at", now.isoformat(timespec="seconds"))
    cands, n = await anyio.to_thread.run_sync(selfvoice.candidates, vs, limiter=threads.DB)
    if why := selfvoice.due(st, cands, n, now):
        st["card"] = await self_card(cands[:selfvoice.SHOW], vs, why, n)
        st.pop("wait", None)
        log.info("self voice card (%s): %s", why, [(c["p"], c["convs"], len(c["clips"])) for c in st["card"]["candidates"]])
    with db.tx() as t:
        if generation != voiceprints.clear_generation(t) or owner_npz().exists() or not voiceprints.policy_allows_others():
            return
        db.put_kv("selfvoice", st, t)
    if why:
        ws.note("「哪个是你？」可以确认了：到「对话」页听一听，选出你自己的声音", "state")
        await ws.broadcast({"type": "self"})


async def self_card(cands: list[dict], vs: list[dict], why: str, n: int) -> dict:
    """The card: per candidate its tier, conversations, speech, voiceprint and 3 clips (selfvoice.pick) from its
    biggest conversations, decoded and embedded here (a few minutes of CPU, once per card)."""
    lvl = {(v["conv"], v["label"]): v.get("level") for v in vs}
    banks, out = [c["bank"] for c in cands], []
    for c in cands:
        pool = []
        for m in sorted(c["members"], key=lambda m: -m["speech_s"])[:CLIP_CONVS]:
            if not (conv := db.conversation(m["conv"])):
                continue
            for r in await anyio.to_thread.run_sync(selfvoice.shortlist, conversation_rows(conv), m["label"], limiter=threads.DB):
                try:
                    x = await audio_window.cut(r["start"], r["end"], "pcm", r.get("source"))
                except audio_window.Unavailable:
                    continue
                if not voiceprints.policy_allows_others() or not voiceprints.may_extract_at(r["start"]):
                    continue
                try:
                    emb = await anyio.to_thread.run_sync(state["embed"], x, limiter=threads.INFER)
                except compute.InferDegraded:
                    break
                pool.append({**r, "conv": m["conv"], "lvl": selfvoice.level(x), "lmed": lvl.get((m["conv"], m["label"])),
                             "e": emb})
        clips = selfvoice.pick(pool, c["bank"], [b for b in banks if b is not c["bank"]])
        out.append({"tier": selfvoice.tier(c["p"]), "p": round(c["p"], 3), "convs": c["convs"], "speech_s": round(c["speech_s"]),
                    "bank": [float(x) for x in c["bank"]],
                    "clips": [{"start": r["start"], "end": r["end"], "device": r.get("source"), "text": r.get("text")} for r in clips],
                    **({"members": [[m["conv"], m["label"]] for m in c["members"]]} if sounds.gating() else {})})  # self_bank
    return {"at": dt.datetime.now().isoformat(timespec="seconds"), "why": why, "convs": n, "candidates": out}


@router.get("/api/self")
async def self_get(request: Request = None):
    """The card while it is up: candidates most likely first (none preselected), each with a tier instead of a %."""
    hdrs = request.headers if request is not None else None
    if not voiceprints.policy_allows_others(hdrs):
        return {"card": None}
    st = db.kv("selfvoice") or {}
    c = None if owner_npz().exists() else st.get("card")
    return {"card": c and {**c, "candidates": [{k: v for k, v in x.items() if k not in ("bank", "p", "members")} for x in c["candidates"]]}}


@router.post("/api/self")
async def self_answer(body: dict, request: Request = None):
    """The answer to the card: a candidate's index becomes 我's voiceprint (owner-redimnet2.npz), taken by every
    pipeline from its next conversation on: the conversations before keep their labels and summaries. "none" (都不是)
    and "later" (以后再说) put the card away until selfvoice.due brings it again. Every answer is logged with the card's
    probabilities: what POP_P and the tiers are to be checked against. BG_GATE in effect: what is learnt is the bank of
    the candidate's voices shown free of music under them now (self_bank); none: ok, but learned 0 and reason
    background_music, nothing learnt and the card away, to come again from the voices there are then."""
    hdrs = request.headers if request is not None else None
    decision = voiceprints.evaluate_policy(hdrs)
    if not (decision.allowed and decision.enabled and not decision.geo_blocked and decision.allow_other):
        raise HTTPException(403, f"[voiceprints_blocked] {decision.reason}")
    generation = voiceprints.clear_generation()
    unit_bank = None
    st = db.kv("selfvoice") or {}
    card, a, now, learned = st.get("card"), body.get("answer"), dt.datetime.now(), {}
    if not card or owner_npz().exists():
        raise HTTPException(409, "[no_pending_voice] 没有待确认的声音，刷新页面再试")
    if a == "none":
        vs = await anyio.to_thread.run_sync(self_cands, limiter=threads.DB)
        st["wait"] = {"convs": len({v["conv"] for v in vs})}
    elif a == "later":
        st["wait"] = {"until": (now + dt.timedelta(seconds=selfvoice.LATER_S)).isoformat(timespec="seconds")}
    elif isinstance(a, int) and not isinstance(a, bool) and 0 <= a < len(card["candidates"]):
        bank = card["candidates"][a]["bank"]
        if sounds.gating():
            bank = await anyio.to_thread.run_sync(self_bank, card["candidates"][a].get("members"), limiter=threads.DB)
        if bank is None:
            learned = {"learned": 0, "reason": "background_music"}
        else:
            unit_bank = selfvoice.unit(bank).astype(np.float32)
            st["confirmed"] = {"at": now.isoformat(timespec="seconds"), "pick": a}
    else:
        raise HTTPException(400, "bad answer")
    st["log"] = st.get("log", []) + [{"at": now.isoformat(timespec="seconds"), "why": card["why"], "convs": card["convs"],
                                      "p": [x["p"] for x in card["candidates"]], "answer": a, **learned}]
    st["card"] = None
    with db.tx() as t:
        # Revalidate after self_bank / self_cands. Only the original pending
        # card, still unanswered in this generation, may publish an owner.
        if (generation != voiceprints.clear_generation(t) or owner_npz().exists() or not voiceprints.policy_allows_others(hdrs)
                or (db.kv("selfvoice", t) or {}).get("card") != card):
            raise HTTPException(409, "[no_pending_voice] 没有待确认的声音，刷新页面再试")
        db.put_kv("selfvoice", st, t)
        if unit_bank is not None:
            if voiceprints.upsert_vote(t, name="我", role="owner", embedding=unit_bank) is None:
                raise HTTPException(403, "[voiceprints_blocked] voiceprint learning disabled")
            save_owner({"self": unit_bank})
    if "confirmed" in st:
        ws.note(f"「我」的声音已确认（第 {a + 1} 个）：从下一段对话起认出「我」，已有的对话不变", "state")
    await ws.broadcast({"type": "self"})
    return {"ok": True, **learned}


# 「这是你吗？」/「这是 P 吗？」(selfvoice.unsure): one voice at a time, CHECK_DAY a day, each conversation asked once; kv
# voicecheck: card (the one up), asked {conv: when}, day [date, cards, kind a cards], log (every answer, what NEAR and
# NEAR_ME are to be checked by)


async def check_round():
    """Pop the next card when none is up (one unanswered CHECK_H is taken down, logged expired) and the day has cards
    left: the first voice of selfvoice.unsure of a conversation not asked yet that has a clip to hear (a conversation
    without one is passed over for good), and of kind c, sentences a yes would teach; of kind a, CHECK_ME_DAY a day."""
    if not voiceprints.policy_allows_others():
        return
    generation = voiceprints.clear_generation()
    st = await anyio.to_thread.run_sync(db.kv, "voicecheck", limiter=threads.DB) or {}
    today = dt.date.today().isoformat()
    day = (st.get("day") if (st.get("day") or [None])[0] == today else [today, 0]) + [0]
    since = (dt.datetime.now() - dt.timedelta(hours=selfvoice.CHECK_H)).isoformat()
    if gone := (c := st.get("card")) and c["at"] < since:  # unanswered that long: it went away, or no card ever came after it
        st["card"] = None
        st["log"] = (st.get("log") or [])[-199:] + [{"at": dt.datetime.now().isoformat(timespec="seconds"), "kind": c["kind"], "score": c["score"], "answer": "expired"}]
    if st.get("card") or day[1] >= selfvoice.CHECK_DAY:
        return
    st["asked"] = {k: v for k, v in (st.get("asked") or {}).items() if v >= since}

    def voices():
        end = {c["id"]: c["end"] for c in all_conversations() if c["end"] >= since and c["id"] not in st["asked"]}
        vs = [{**v, "end": end[v["conv"]]} for v in self_voices() if v["conv"] in end and not voiceprints.is_ignored_voice(v["conv"], v["label"], v.get("e"))]
        people = {k: e for k, (_, e) in db.people().items()}
        return selfvoice.unsure(vs, list(current_owner().values()), people, named(), db.apart())
    for c in await anyio.to_thread.run_sync(voices, limiter=threads.DB):
        if c["conv"] in st["asked"] or (c["kind"] == "a" and day[2] >= selfvoice.CHECK_ME_DAY):
            continue
        st["asked"][c["conv"]] = dt.datetime.now().isoformat(timespec="seconds")
        if c["kind"] == "c" and not taught_by(c):
            continue
        if clip := await check_clip(c):
            st["card"] = {**c, "clip": clip, "at": st["asked"][c["conv"]]}
            st["day"] = [today, day[1] + 1, day[2] + (c["kind"] == "a")]
            log.info("voice check card %s %.3f", c["kind"], c["score"])
            break
    with db.tx() as t:
        if generation != voiceprints.clear_generation(t) or not voiceprints.policy_allows_others():
            return
        db.put_kv("voicecheck", st, t)
    if st.get("card") or gone:
        await ws.broadcast({"type": "voicecheck"})


def named() -> set[tuple[str, str]]:
    """(conv, name) the user gave (kv named, apply_rename) or taught the bank from: never asked about as the diarist's."""
    return ({tuple(r) for r in db.conn().execute("SELECT DISTINCT conv, name FROM enrolled WHERE conv IS NOT NULL")}
            | {tuple(k.split("|", 1)) for k in db.kv("named") or []})


def taught_by(c: dict) -> list[dict]:
    """The sentences of the card's label a yes teaches its name (as a rename would)."""
    conv = find_conversation(c["conv"])
    return learnable(c["conv"], c["name"], [r for r in conversation_rows(conv) if r.get("speaker") == c["label"]]) if conv else []


async def check_clip(c: dict) -> dict | None:
    """The card's clip: of the label's sentences, the one sounding most like its voice and least like the name asked
    about (selfvoice.shortlist, pick); none when the recording is not here."""
    conv = db.conversation(c["conv"])
    v = conv and db.conn().execute("SELECT e,coalesce(first_sample_ms,clip_start) AS sample_at,used FROM voices WHERE conv = ? AND label = ?", (c["conv"], c["label"])).fetchone()
    if not v or not voiceprints.may_extract_at(v["sample_at"], v["used"]):
        return None
    pool = []
    for r in await anyio.to_thread.run_sync(selfvoice.shortlist, conversation_rows(conv), c["label"], limiter=threads.DB):
        try:
            x = await audio_window.cut(r["start"], r["end"], "pcm", r.get("source"))
        except audio_window.Unavailable:
            continue
        if not voiceprints.policy_allows_others() or not voiceprints.may_extract_at(r["start"]):
            continue
        try:
            emb = await anyio.to_thread.run_sync(state["embed"], x, limiter=threads.INFER)
        except compute.InferDegraded:
            break
        pool.append({**r, "conv": c["conv"], "lvl": selfvoice.level(x), "e": emb})
    got = selfvoice.pick(pool, selfvoice.unit(db.vec(v[0])), [], 1)
    return got and {"start": got[0]["start"], "end": got[0]["end"], "device": got[0].get("source"), "text": got[0].get("text")}


@router.get("/api/voice-check")
async def check_get(request: Request = None):
    """The card while it is up: the voice (conversation, label, when), the name it is asked about, the clip to hear."""
    hdrs = request.headers if request is not None else None
    if not voiceprints.policy_allows_others(hdrs):
        return {"card": None}
    c = (db.kv("voicecheck") or {}).get("card")
    conv = c and find_conversation(c["conv"])
    return {"card": c and conv and {k: c[k] for k in ("kind", "conv", "label", "name", "clip")} | {"start": conv["start"]}}


@router.post("/api/voice-check")
async def check_answer(body: dict, request: Request = None):
    """yes: as a rename by hand (a, b: the label becomes 我 or the name; c: the name's sentences teach its samples);
    no: the voice kept apart from the name (c: back to a fresh S<n> first), nothing learnt; later: the card away. The
    conversation is not asked about again either way; every answer is logged with the card's kind and score. A voice
    renamed since the card popped (a: named by the user; c: its label gone): nothing done, ok false, logged stale. A
    c's yes whose sentences all have music under them (sounds.under_music): ok, but learned 0 and reason
    background_music, nothing taught."""
    hdrs = request.headers if request is not None else None
    decision = voiceprints.evaluate_policy(hdrs)
    if not (decision.allowed and decision.enabled and not decision.geo_blocked and decision.allow_other):
        raise HTTPException(403, f"[voiceprints_blocked] {decision.reason}")
    if body.get("answer") not in ("yes", "no", "later"):
        raise HTTPException(400, "bad answer")
    with db.tx() as t:
        generation = voiceprints.clear_generation(t)
        st, a, learned = db.kv("voicecheck") or {}, body["answer"], {}
        if not (c := st.get("card")):
            raise HTTPException(409, "[no_pending_voice] 没有待确认的声音，刷新页面再试")
        st["card"] = None
        db.put_kv("voicecheck", st)  # taken before any await: a second answer (another page) finds no card, learns nothing twice
    try:
        if a == "yes" and c["kind"] == "a" and (c["conv"], c["label"]) in named():
            raise HTTPException(409, "named by the user since")  # their name is not overwritten with 我
        if a == "yes" and c["kind"] != "c":
            await people.rename_label(c["conv"], c["label"], (c["name"] or "").strip(), generation=generation)
        elif a == "yes":
            if not (rows := taught_by(c)):
                raise HTTPException(409, "renamed since")  # the label's sentences gone: nothing to teach, not an empty ok
            if rows := [r for r in rows if not sounds.under_music(r, "check")]:
                await enroll_soon(c["name"], rows, generation)
            else:  # every one with music under it (BG_GATE): a yes that taught nothing, said so
                learned = {"learned": 0, "reason": "background_music"}
        elif a == "no" and c["kind"] == "c":
            people.detach_voice(c["conv"], c["label"], c["name"])
        elif a == "no":
            conv, label = db.resolve_voice(c["conv"], c["label"])
            db.conn().execute("INSERT OR IGNORE INTO apart VALUES (?, ?)", (f"{conv}|{label}", c["name"]))
            T().speakers["at"] = 0.0
    except (HTTPException, people.InvalidRename, people.UnknownConversation) as e:  # stale card
        log.warning("voice check %s %s: %s", c["conv"], c["label"], e.detail if isinstance(e, HTTPException) else str(e))
        a = "stale"
    with db.tx() as t:
        if generation != voiceprints.clear_generation(t) or not voiceprints.policy_allows_others():
            return {"ok": False}
        st = db.kv("voicecheck") or {}  # a round may have popped the next card meanwhile
        st["log"] = (st.get("log") or [])[-199:] + [{"at": dt.datetime.now().isoformat(timespec="seconds"), "kind": c["kind"], "score": c["score"], "answer": a}]
        db.put_kv("voicecheck", st)
    await ws.broadcast({"type": "voicecheck"})
    return {"ok": a != "stale", **learned}


# voice tools (tenant "voice_tools", voice_tools.py): an agent's reads over HTTP, as MCP's voiceprint, voice_compare
# and voice_nearest; the tenant's voice_tools off, none of them is there (404)

async def voice_call(f, *args):
    if not voice_tools.on():
        raise HTTPException(404, "Not Found")
    try:
        stamp = voiceprints.matching_stamp()
        result = await anyio.to_thread.run_sync(f, *args, limiter=threads.DB)
        if stamp != voiceprints.matching_stamp() or not voice_tools.on():
            raise HTTPException(403, "[voiceprints_blocked] access changed")
        return result
    except voice_tools.Refused as e:
        raise HTTPException(e.status, str(e))


@router.get("/api/voiceprint")
async def voiceprint(sentence: str, from_s: float | None = None, to_s: float | None = None):
    """A sentence's voiceprint (voice_tools.voiceprint; sentence: its id, or <conversation id>@HH:MM:SS; from_s / to_s:
    a stretch of it, from the audio): the one kept (seg_emb) or one made from the audio and not kept. 404 while the
    tenant's voice_tools is off."""
    v = await voice_call(voice_tools.voiceprint, sentence, from_s, to_s)
    return {**v, "model": voice_tools.model(), "e": v["e"].tolist(), "parts": [{**p, "e": p["e"].tolist()} for p in v["parts"]]}


@router.get("/api/voiceprint/compare")
async def voiceprint_compare(sentence: str, from_s: float | None = None, to_s: float | None = None, other: str = "",
                             other_from_s: float | None = None, other_to_s: float | None = None, person: str = "", label: str = ""):
    """The cosine of a sentence's voiceprint (or a stretch's) and exactly one of: other (a sentence), person (a known
    name or 我), label (S1 of its conversation, or <conversation id>@S1); each kept part's too (voice_tools.compare)."""
    return await voice_call(voice_tools.compare, sentence, from_s, to_s, other, other_from_s, other_to_s, person, label)


@router.get("/api/voiceprint/nearest")
async def voiceprint_nearest(sentence: str, from_s: float | None = None, to_s: float | None = None, n: int = 5):
    """A sentence's voiceprint (or a stretch's) against every known person, 我 and its conversation's labels, the
    closest n first (voice_tools.nearest)."""
    return await voice_call(voice_tools.nearest, sentence, from_s, to_s, n)


# Voiceprint vault management, Omi-style clip selector, not_a_person ignore list, and voice_learning_state

@router.delete("/api/voiceprints")
async def voiceprints_clear():
    """Atomically clear all biometric voiceprint data (`voiceprint_vault`, `voices`, `apart`, `seg_emb`, `enrolled`,
    `people`, `people_samples`), `owner-redimnet2.npz`, and local `voices.clip` files while keeping `contacts`,
    conversations, summaries, todos, and text profiles intact."""
    res = await anyio.to_thread.run_sync(voiceprints.clear_voiceprints, limiter=threads.DB)
    if not res["cleared"]:
        raise HTTPException(503, "[voiceprint_cleanup_pending] Voiceprint cleanup is pending. Retry to finish.")
    await ws.broadcast({"type": "voiceprints_cleared"})
    return res


@router.get("/api/voiceprints/state")
async def voiceprints_state(request: Request):
    """Current voiceprint learning state (`disabled | geo_blocked | collecting | ready_to_confirm | active`) and
    clip selector rate-limit metadata."""
    hdrs = request.headers
    return await anyio.to_thread.run_sync(lambda: voiceprints.voice_learning_state(hdrs), limiter=threads.DB)


@router.get("/api/voiceprints/clips")
async def voiceprints_clips(request: Request, limit: int | None = None):
    """Clean single-speaker clips from closed conversations within the last 48 hours for confirmation cards."""
    hdrs = request.headers
    def _load():
        decision = voiceprints.evaluate_policy(hdrs)
        sel = voiceprints.VoiceprintClipSelector()
        clips = sel.select(limit=limit, allow_other=decision.allow_other, headers=hdrs)
        return {"clips": clips, "selector": sel.status(), "allowed": bool(decision.allowed and decision.enabled and not decision.geo_blocked)}
    return await anyio.to_thread.run_sync(_load, limiter=threads.DB)


@router.post("/api/voiceprints/clips/skip")
async def voiceprints_clips_skip(request: Request):
    """Record a voiceprint card skip so cooldown and daily cap automatically back off."""
    def _skip():
        return {"ok": True, "selector": voiceprints.VoiceprintClipSelector().record_skip()}
    return await anyio.to_thread.run_sync(_skip, limiter=threads.DB)


@router.post("/api/voiceprints/ignore")
async def voiceprints_ignore(body: dict, request: Request):
    """Mark a recurring non-person voice (`not_a_person`, such as TV or podcasts) as `role=ignored` so it stops popping cards."""
    hdrs = request.headers
    conv_id = (body.get("conv_id") or body.get("conv") or "").strip() or None
    label = (body.get("label") or "").strip() or None
    reason = (body.get("reason") or "").strip()
    raw_emb = body.get("embedding")

    def _ignore():
        hdr_ctx = voiceprints.request_headers.set(hdrs)
        try:
            decision = voiceprints.evaluate_policy(hdrs)
            if not (decision.allowed and decision.enabled and not decision.geo_blocked and decision.allow_other):
                raise HTTPException(403, f"[voiceprints_blocked] {decision.reason}")
            generation = voiceprints.clear_generation()
            emb = None
            if raw_emb is not None:
                emb = np.asarray(raw_emb, dtype=np.float32)
            elif conv_id and label:
                cid, lbl = db.resolve_voice(conv_id, label)
                row = db.conn().execute(
                    "SELECT e,coalesce(first_sample_ms,clip_start) AS sample_at,used FROM voices WHERE conv = ? AND label = ? AND e IS NOT NULL",
                    (cid, lbl),
                ).fetchone()
                if row is not None and voiceprints.may_extract_at(row["sample_at"], row["used"]):
                    emb = db.vec(row[0])
            if emb is None:
                raise HTTPException(400, "embedding or known (conv_id, label) with voiceprint required")
            with db.tx() as t:
                if generation != voiceprints.clear_generation(t) or not voiceprints.policy_allows_others(hdrs):
                    raise HTTPException(409, "[voiceprints_changed] voice data changed")
                vid = voiceprints.record_ignored(
                    t,
                    embedding=emb,
                    source_conv_id=conv_id,
                    label=label,
                    reason=reason,
                )
            # Clear pending voicecheck card if it matches the ignored voice
            st = db.kv("voicecheck") or {}
            card = st.get("card")
            if card and conv_id and label and card.get("conv") == db.resolve_conversation(conv_id) and card.get("label") == label:
                st["card"] = None
                db.put_kv("voicecheck", st)
            T().speakers["at"] = 0.0
            return {"ok": True, "id": vid, "role": "ignored", "conv_id": conv_id, "label": label}
        finally:
            voiceprints.request_headers.reset(hdr_ctx)

    res = await anyio.to_thread.run_sync(_ignore, limiter=threads.DB)
    await ws.broadcast({"type": "voicecheck"})
    return res
