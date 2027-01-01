"""Voices: the voiceprints of closed live conversations (voices_loop), and the 「哪个是你？」 and 「这是你吗？」 cards each
round of them may pop (selfvoice.py)."""
import datetime as dt
import json
import logging
import secrets

import anyio.to_thread
import numpy as np
from fastapi import APIRouter, HTTPException, Request

from alldayrec import compute
from alldayrec import db
from alldayrec import account_time, audio_window, bank, people, summary
from alldayrec import selfvoice
from alldayrec import sounds
from alldayrec import threads
from alldayrec import voice_tools
from alldayrec import voiceprints
from alldayrec import ws
from alldayrec.core import all_conversations, conversation_rows, find_conversation, owner_npz, state
from alldayrec.bank import current_owner, save_owner
from alldayrec.people import self_voices, speaker_groups
from alldayrec.voice_learning import label_voice, learn_me, voice_of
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
    ignored = voiceprints.list_vault("ignored")
    vs = [v for v in self_voices() if not voiceprints.matches_ignored(ignored, v["conv"], v["label"], v["e"])]
    return [v for v in vs if voice_of(v["conv"], v["label"])] if sounds.gating() else vs


def self_bank(members: list | None) -> dict:
    """Re-read each source after the pick. Old cards without provenance cannot teach."""
    ignored = voiceprints.list_vault("ignored")
    return {c: selfvoice.unit(v[0]) for c, label in members or []
            if (v := voice_of(c, label)) and not voiceprints.matches_ignored(ignored, c, label, v[0])}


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
                    "members": [[m["conv"], m["label"]] for m in c["members"]]})  # self_bank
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
        sources = await anyio.to_thread.run_sync(self_bank, card["candidates"][a].get("members"), limiter=threads.DB)
        if generation != voiceprints.clear_generation():
            raise HTTPException(409, "[no_pending_voice] 声音已更改")
        if not sources:
            learned = {"learned": 0, "reason": "background_music"}
        else:
            unit_bank = selfvoice.unit(np.mean(list(sources.values()), 0)).astype(np.float32)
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
            ignored = voiceprints.list_vault("ignored")
            if any(voiceprints.matches_ignored(ignored, cid, None, e) for cid, e in sources.items()):
                raise HTTPException(409, "[no_pending_voice] 声音已更改")
            for cid, e in sources.items():
                if voiceprints.upsert_vote(t, name="我", role="owner", embedding=e, source_conv_id=cid) is None:
                    raise HTTPException(403, "[voiceprints_blocked] voiceprint learning disabled")
            db.put_kv("me_centroids", {"self": [f"{cid}|我" for cid in sources]}, t)
            save_owner({"self": unit_bank})
    if "confirmed" in st:
        ws.note(f"「我」的声音已确认（第 {a + 1} 个）：从下一段对话起认出「我」，已有的对话不变", "state")
    await ws.broadcast({"type": "self"})
    return {"ok": True, **learned}


# One batch per local date. Only the current question leaves the server.
def log_check(st, c, answer):
    st["log"] = (st.get("log") or [])[-199:] + [{
        "at": dt.datetime.now().isoformat(timespec="seconds"), "kind": c["kind"],
        "score": c["score"], "shown_at": c.get("shown_at"), "answer": answer}]
    if answer == "not_a_person":
        st["log"][-1].update(ignored=st["undo"]["ignored"], start=c["clip"]["start"])


def expire_check(st, today):
    c = st.get("card")
    if c and c.get("at", "")[:10] != today:
        if c.get("shown_at") and not st.get("answered"):
            st["skips"] = st.get("skips", 0) + 1
        log_check(st, c, "expired")
        st["card"] = None
    if (st.get("undo") or {}).get("question", {}).get("at", "")[:10] != today:
        st.pop("undo", None)


async def check_round():
    """Expire yesterday's card even when no new question is due or available."""
    if not voiceprints.policy_allows_others():
        return
    now = dt.datetime.now()
    with db.tx() as t:
        local_now = account_time.clock(t).now(now)
        today = local_now.date().isoformat()
        generation = voiceprints.clear_generation(t)
        st = db.kv("voicecheck", t) or {}
        previous, undo = st.get("card"), st.get("undo")
        expire_check(st, today)
        if previous != st.get("card") or undo != st.get("undo"):
            db.put_kv("voicecheck", st, t)
    if previous and not st.get("card"):
        await ws.broadcast({"type": "voicecheck"})
    if st.get("card") or not selfvoice.check_due(st, local_now.date()):
        return
    since = (now - dt.timedelta(hours=selfvoice.CHECK_H)).isoformat()
    asked = {k: v for k, v in st.get("asked", {}).items() if v >= since}

    def voices():
        end = {c["id"]: c["end"] for c in all_conversations() if c["end"] >= since and c["id"] not in asked}
        ignored = voiceprints.list_vault("ignored")
        vs = [{**v, "end": end[v["conv"]]} for v in self_voices() if v["conv"] in end
              and not voiceprints.matches_ignored(ignored, v["conv"], v["label"], v["e"])]
        people_bank = {k: e for k, (_, e) in db.people().items()}
        return selfvoice.unsure(vs, list(current_owner().values()), people_bank, named(), db.apart())

    questions = []
    for c in await anyio.to_thread.run_sync(voices, limiter=threads.DB):
        candidate = f"{c['conv']}|{c['label']}"
        if c["conv"] in asked or candidate in asked or (c["kind"] == "a" and any(q["kind"] == "a" for q in questions)):
            continue
        try:
            sample = await check_clip(c)
        except (audio_window.Unavailable, compute.InferDegraded):
            continue  # temporary decoder, storage or inference failure
        if not sample:
            asked[candidate] = now.isoformat()
        else:
            asked[c["conv"]] = now.isoformat()
            questions.append({**c, **sample, "id": secrets.token_hex(8), "at": local_now.isoformat()})
            if len(questions) == selfvoice.CHECK_LIMIT:
                break
    if not questions and asked == st.get("asked", {}):
        return
    with db.tx() as t:
        if (generation != voiceprints.clear_generation(t) or not voiceprints.policy_allows_others()
                or (db.kv("voicecheck", t) or {}) != st or account_time.clock(t).now().date() != local_now.date()):
            return
        if not questions:
            db.put_kv("voicecheck", {**st, "asked": asked}, t)
            return
        st.update(card={**questions[0], "rest": questions[1:]}, asked=asked, day=today, answered=False)
        db.put_kv("voicecheck", st, t)
    await ws.broadcast({"type": "voicecheck"})


def named() -> set[tuple[str, str]]:
    """Names the user gave or taught, never to be overwritten by a pending check."""
    return ({tuple(r) for r in db.conn().execute("SELECT DISTINCT conv, name FROM enrolled WHERE conv IS NOT NULL")}
            | {tuple(k.split("|", 1)) for k in db.kv("named") or []})


def clean_rows(c):
    conv = db.conversation(c["conv"])
    if not conv or conv["id"] != c["conv"]:
        return []
    return selfvoice.check_rows(conversation_rows(conv), c["label"], summary.not_live(db.summary(c["conv"])))


async def check_clip(c: dict) -> dict | None:
    v = voice_of(c["conv"], c["label"])
    if not v:
        return None
    for r in (await anyio.to_thread.run_sync(clean_rows, c, limiter=threads.DB))[:3]:
        placed = {}
        try:
            x = await audio_window.cut(r["start"], r["end"], "pcm", r["source"], placed)
        except audio_window.NoRecording:
            continue
        if not placed.get("complete") or not voiceprints.policy_allows_others() or not voiceprints.may_extract_at(r["start"]):
            continue
        e = selfvoice.unit(await anyio.to_thread.run_sync(state["embed"], x, limiter=threads.INFER))
        if (float(e @ selfvoice.unit(v[0])) >= bank.OWN_MIN
                and not voiceprints.is_ignored_voice(c["conv"], c["label"], e)):
            return {"speech_s": v[1], "clip": {"start": r["start"], "end": r["end"], "device": r["source"], "text": r.get("text")},
                    "sentence": r["id"], "sample": e.tolist()}
    return None


def next_question(rest):
    return {**rest[0], "rest": rest[1:]} if rest else None


def current_row(c):
    """Reject a changed label, a late media annotation or a newly ignored voice."""
    cid, label = c["conv"], c["label"]
    v = voice_of(cid, label)
    if (not v or (cid, label) in named() or (f"{cid}|{label}", c["name"]) in db.apart()
            or not voiceprints.may_extract_at(c["clip"]["start"])
            or voiceprints.is_ignored_voice(cid, label, v[0]) or voiceprints.is_ignored_voice(cid, label, c["sample"])
            or float(selfvoice.unit(v[0]) @ c["sample"]) < bank.OWN_MIN):
        return None
    return next((r for r in clean_rows(c) if r["id"] == c["sentence"] and r["start"] == c["clip"]["start"]
                 and r["end"] == c["clip"]["end"] and r["source"] == c["clip"]["device"]), None)


@router.get("/api/voice-check")
async def check_get(request: Request = None):
    """Fetch the current question. Only an on-screen acknowledgment counts as exposure."""
    hdrs = request.headers if request is not None else None
    if not voiceprints.policy_allows_others(hdrs):
        return {"card": None}
    with db.tx() as t:
        st = db.kv("voicecheck", t) or {}
        today = account_time.clock(t).now().date().isoformat()
        expire_check(st, today)
        while c := st.get("card"):
            if c.get("id") and current_row(c):
                break
            log_check(st, c, "stale")
            st["card"] = next_question(c.get("rest", []))
        if st and st != db.kv("voicecheck", t):
            db.put_kv("voicecheck", st, t)
        card = c and {k: c[k] for k in ("id", "kind", "conv", "label", "name", "clip")}
        if card:
            card.update(start=db.conversation(c["conv"])["start"], remaining=len(c["rest"]))
        return {"card": card}


def undo_check(t, st, key):
    undo = st.get("undo")
    if not undo or undo["id"] != key or undo["generation"] != voiceprints.clear_generation(t):
        raise HTTPException(409, "undo unavailable")
    c = undo["question"]
    if not db.conversation(c["conv"]) or db.resolve_conversation(c["conv"]) != c["conv"]:
        raise HTTPException(409, "conversation changed")
    if "rename" in undo:
        try:
            people.undo_changes(undo["rename"])
        except people.UndoUnavailable as exc:
            raise HTTPException(409, "conversation changed") from exc
    if "pin" in undo:
        t.execute("DELETE FROM apart WHERE voice=? AND grp=?", undo["pin"])
    if "learned" in undo:
        row = t.execute("SELECT e FROM enrolled WHERE rowid=? AND name=? AND conv=? AND row=?",
                        (undo["learned"], c["name"], c["conv"], undo["row"])).fetchone()
        if not row or not np.allclose(db.vec(row[0]), c["sample"], atol=1e-6):
            raise HTTPException(409, "sample changed")
        t.execute("DELETE FROM enrolled WHERE rowid=?", (undo["learned"],))
        bank.recompute(t, c["name"])
        bank._sync_vault_for_convs(t, c["name"], {c["conv"]})
        bank.sync(c["name"])
    if "ignored" in undo:
        if not t.execute("DELETE FROM voiceprint_vault WHERE role='ignored' AND id=? AND source_conv_id=?",
                         (undo["ignored"], c["conv"])).rowcount:
            raise HTTPException(409, "ignore entry changed")
    pending = st.get("card")
    rest = [{k: v for k, v in pending.items() if k != "rest"}, *pending["rest"]] if pending else []
    st.update(card={**c, "id": secrets.token_hex(8), "rest": rest}, skips=undo["skips"], answered=undo["answered"])
    st.pop("undo")
    log_check(st, c, "undo")


def apply_check(t, st, c, answer, row):
    """Use only the heard sample. No delayed enrollment can race a correction."""
    cid, label, name = c["conv"], c["label"], c["name"]
    generation = voiceprints.clear_generation(t)
    undo = {"id": secrets.token_hex(8), "generation": generation,
            "question": {k: v for k, v in c.items() if k != "rest"},
            "skips": st.get("skips", 0), "answered": st.get("answered", False)}
    e = np.asarray(c["sample"], dtype=np.float32)
    if c["kind"] == "c" and answer in ("no", "not_a_person"):
        label, before = people.unnamed(cid, label)
        undo["rename"] = people.keep_undo([before])
    if answer == "not_a_person":
        undo["ignored"] = voiceprints.record_ignored(t, embedding=e, source_conv_id=cid, label=label)
        if undo["ignored"] is None:
            raise HTTPException(403, "voiceprints blocked")
    elif answer == "no":
        pin = (f"{cid}|{label}", name)
        if t.execute("INSERT OR IGNORE INTO apart VALUES (?, ?)", pin).rowcount:
            undo["pin"] = pin
    else:
        if c["kind"] != "c":
            _, _, before = people.apply_rename(cid, label, name)
            if name == "我":
                learn_me(name, [(e, c["speech_s"])], [before], generation)
            undo["rename"] = people.keep_undo([before])
        if name != "我":
            had = db.people().get(name)
            if (bank.pick([[e]], had and had[1], current_owner().values())
                    and bank.learn(t, name, cid, [(row, e)])):
                if c["kind"] == "c":
                    undo["learned"], undo["row"] = t.execute(
                        "SELECT rowid,row FROM enrolled WHERE name=? AND conv=? ORDER BY rowid DESC LIMIT 1",
                        (name, cid)).fetchone()
                bank.sync(name)
    st.update(undo=undo, answered=True, skips=0)
    return undo["id"]


@router.post("/api/voice-check")
async def check_answer(body: dict, request: Request = None):
    """Send a question id with shown, yes, no, not_a_person or later, the returned undo id with undo, or an ignored id with restore. Resume daily checks with resume."""
    hdrs = request.headers if request is not None else None
    if not voiceprints.policy_allows_others(hdrs):
        raise HTTPException(403, "[voiceprints_blocked] voiceprint learning disabled")
    a, key = body.get("answer"), body.get("id")
    result = {"ok": True}
    with db.tx() as t:
        st = db.kv("voicecheck", t) or {}
        expire_check(st, account_time.clock(t).now().date().isoformat())
        if a == "resume":
            st["skips"] = 0
        elif a == "restore":
            if type(key) is not int or not t.execute("DELETE FROM voiceprint_vault WHERE id=? AND role='ignored'", (key,)).rowcount:
                raise HTTPException(409, "unknown ignored voice")
            if (st.get("undo") or {}).get("ignored") == key:
                st.pop("undo")
        elif a == "undo":
            undo_check(t, st, key)
        elif a in ("yes", "no", "later", "shown", "not_a_person"):
            c = st.get("card")
            if not c or not key or c.get("id") != key:
                raise HTTPException(409, "[no_pending_voice] 没有待确认的声音，刷新页面再试")
            c.setdefault("shown_at", dt.datetime.now().isoformat())
            if a == "shown":
                db.put_kv("voicecheck", st, t)
                return result
            st["card"] = next_question(c["rest"])
            if a == "later":
                st.pop("undo", None)
                if not st.get("answered"):
                    st["skips"] = st.get("skips", 0) + 1
                st["card"] = None
            elif row := current_row(c):
                result["undo"] = apply_check(t, st, c, a, row)
            else:
                a = "stale"
                result["ok"] = False
            log_check(st, c, a)
        else:
            raise HTTPException(400, "bad answer")
        db.put_kv("voicecheck", st, t)
    T().speakers["at"] = 0.0
    await ws.broadcast({"type": "voicecheck"})
    return result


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
    """Current voiceprint learning state (`disabled | geo_blocked | collecting | ready_to_confirm | active`) and daily check preferences."""
    hdrs = request.headers
    return await anyio.to_thread.run_sync(lambda: voiceprints.voice_learning_state(hdrs), limiter=threads.DB)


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
                st = db.kv("voicecheck", t) or {}
                card = st.get("card")
                if card and voiceprints.is_ignored_voice(card.get("conv"), card.get("label"), card.get("sample")):
                    st["card"] = next_question(card.get("rest", []))
                    db.put_kv("voicecheck", st, t)
            T().speakers["at"] = 0.0
            return {"ok": True, "id": vid, "role": "ignored", "conv_id": conv_id, "label": label}
        finally:
            voiceprints.request_headers.reset(hdr_ctx)

    res = await anyio.to_thread.run_sync(_ignore, limiter=threads.DB)
    await ws.broadcast({"type": "voicecheck"})
    return res
