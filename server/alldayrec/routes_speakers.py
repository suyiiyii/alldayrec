"""Who speaks: a conversation's labels renamed, the speakers page (voices grouped across conversations), aliases, and a
person's page and profile. The voiceprints of closed conversations and the 「哪个是你？」 card: routes_voices.py."""
import datetime as dt
import hashlib
import itertools
import json
import logging
import os
import re
import secrets
import shutil
import time

import anyio.to_thread
import numpy as np
from fastapi import APIRouter, HTTPException
from fastapi.responses import FileResponse, Response

from alldayrec import audio
from alldayrec import bank
from alldayrec import compute
from alldayrec import db
from alldayrec import voiceprints
from alldayrec import diarist
from alldayrec import gain
from alldayrec import hints
from alldayrec import profiles
from alldayrec import routes_audio
from alldayrec import selfvoice
from alldayrec import sounds
from alldayrec import speakers
from alldayrec import summary
from alldayrec import threads
from alldayrec import ws
from alldayrec.core import all_conversations, conversation_rows, find_conversation, owner_npz, queue_summary, state
from alldayrec.tenant import T

log = logging.getLogger("live")
router = APIRouter()


@router.get("/api/names")
async def names():
    """Names already in use, most conversations first: suggestions for a rename."""
    return list(db.names())


@router.post("/api/conversation/{conv_id}/rename")
async def rename(conv_id: str, body: dict):
    """One label renamed; with a name the conversation has already, a merge; to 我, its voice learnt too (learn_me).
    The answer's undo takes it back (POST /api/speakers/undo); its also, the label's voice in earlier conversations
    still unnamed (earlier) for 一起改 (POST /api/speakers/name with them). With check, a name typed in: nothing renamed
    and {check} when there is a person it may be already (name_check)."""
    frm, to = body.get("from", ""), (body.get("to") or "").strip()
    _, to = db.resolve_voice(conv_id, to)
    conv_id, frm = db.resolve_voice(conv_id, frm)
    if body.get("check") and (q := await anyio.to_thread.run_sync(name_check, [(conv_id, frm)], to, limiter=threads.DB)):
        return {"check": q}
    also = None if speakers.ANON.fullmatch(to) else await earlier(conv_id, frm)
    me = [await voice_of_me(conv_id, frm)] if to == "我" else []  # before the merge deletes its voice
    r, rows, before = apply_rename(conv_id, frm, to)
    await enroll_soon(to, rows)
    return {**r, **learn_me(to, me, [before]), "undo": keep_undo([before]), "also": also}


# 「很像」 another name: what the diarist itself names by. Not the voice check's band under it (PEOPLE_MIN - NEAR, kind
# b): its replay on one instance's 41 days had a yes for 13 % of those cards, so 0.6-0.7 is mostly another person
LIKE_MIN = diarist.PEOPLE_MIN


def name_check(voices: list[tuple[str, str]], to: str) -> dict | None:
    """Before a typed name is given to voices (conv, label): the person it may be already. same: the name is in use in
    other conversations (convs; alike: the voices LIKE_MIN or more near its samples in the people bank, None without
    either; free: the name with a number, for another person of that name); like: the other names the voices are
    LIKE_MIN or more near, nearest first, two at most. None: nothing to ask. 我 and S<n> are never asked about."""
    if to == "我" or speakers.ANON.fullmatch(to):
        return None
    es = [v[0] for k in voices if (v := voice_of(*k))]
    e = selfvoice.unit(sum(selfvoice.unit(x) for x in es)) if es else None
    near = {k: float(np.max(x @ e)) for k, (_, x) in db.people().items()} if es else {}
    here, convs, used = {c for c, _ in voices}, 0, db.names()
    for cid, ps in db.conn().execute("SELECT id, participants FROM conversations"):
        convs += cid not in here and to in json.loads(ps)
    q = {}
    if convs or to in near:
        free = next(x for i in range(2, 999) if (x := f"{to[:20 - len(str(i))]}{i}") not in used)  # names are 20 at most
        q["same"] = {"name": to, "convs": convs, "alike": near[to] >= LIKE_MIN if to in near else None, "free": free}
    mine = {to, *(label for _, label in voices)}  # a named card's own name is near it by its own samples
    if like := sorted(((round(s, 3), n) for n, s in near.items() if s >= LIKE_MIN and n not in mine), reverse=True)[:2]:
        q["like"] = [{"name": n, "score": s} for s, n in like]
    return q or None


async def earlier(conv_id: str, label: str) -> dict | None:
    """The label's voice in earlier conversations still unnamed (B3, 「之前 N 段对话里也出现过」): the other voices of its
    card or of the suggestion it is in, from speaker_groups as last made (a rename since leaves some out, never a wrong
    one: each is checked against its conversation here). A card that sounds like two people (bank.halves): only this
    voice's half. voices: conv|label each; group (and suggestion): where they are, for speaker_name to test again; None
    when there are none. No await unless there are some: then the k-means (0.5 s for 3000 voices, 2 s more for
    k-means on 3000 voices) in a DB thread, not INFER's: a rename never waits on voiceprints or a remote infer down."""
    k, start = f"{conv_id}|{label}", conv_start(conv_id)
    # shortcut: none before the groups were first made (seconds of work, not here); the conversation page makes them
    gs, vec = T().speakers["groups"] or [], T().speakers["vec"]  # the card whole yet: after the rename it is made again without it
    g, x = next(((g, x) for g in gs for x in [g, *g["suggested"]] if any(voice_key(m) == k for m in x["members"])), (None, None))
    ms = x["members"] if x else []
    if not any(m["start"] < start and speakers.ANON.fullmatch(m["label"]) for m in ms):
        return None  # a named card's voices, say: nothing to offer, no k-means
    if h := await anyio.to_thread.run_sync(bank.halves, ms, vec, limiter=threads.DB):
        ms = next((y for y in h if any(voice_key(m) == k for m in y)), [])
    ms = [m for m in ms if m["start"] < start and speakers.ANON.fullmatch(m["label"])]
    now = {cid: json.loads(ps) for cid, ps in db.conn().execute(
        f"SELECT id, participants FROM conversations WHERE id IN ({','.join('?' * len(ms))})", [m["conv"] for m in ms])}
    vs = [voice_key(m) for m in ms if m["label"] in now.get(m["conv"], ())]
    return {"voices": vs, "n": len(vs), "group": g["id"], **({"suggestion": x["id"]} if x is not g else {})} if vs else None


def apply_rename(conv_id: str, frm: str, to: str) -> tuple[dict, list[dict], dict]:
    """One label of one conversation becomes a name: its rows, the participants, its voice and pins change in one
    transaction, and the summary is redone. Also returns up to ENROLL of its sentences to teach the diarist that voice
    for later conversations (enroll_soon: seconds of audio work per sentence, after the answer), and what it changed as
    it was before (undo_rename)."""
    _, to = db.resolve_voice(conv_id, to)
    conv_id, frm = db.resolve_voice(conv_id, frm)
    c = find_conversation(conv_id)
    if not c:
        raise HTTPException(404, "no such conversation")
    if not to or to == "S?" or len(to) > 20 or not to.isprintable() or to == frm or frm == "S?":  # S?: music and odd rows, one at a time only
        raise HTTPException(400, "bad name")
    hit = [r for r in conversation_rows(c) if r.get("speaker") == frm]
    if not hit:
        raise HTTPException(400, f"no sentence of {frm}")
    before = {"conv": conv_id, "from": frm, "participants": c["participants"]}
    c["participants"] = list(dict.fromkeys(to if p == frm else p for p in c["participants"]))
    with db.tx() as t:
        keys = (f"{conv_id}|{frm}", f"{conv_id}|{to}")
        # its device's rows only (conversation_rows): another device recording the same minutes has labels of its own
        before |= {"to": to, "after": c["participants"], "hints": db.name_hints(conv_id).get(conv_id),
                   "rows": [r[0] for r in t.execute("SELECT rowid FROM sentences WHERE start >= ? AND start <= ? AND speaker = ? AND (? IS NULL OR source = ?)",
                                                    (c["start"], c["end"], frm, c.get("device"), c.get("device")))],
                   "voices": [tuple(r) for r in t.execute("SELECT * FROM voices WHERE conv = ? AND label IN (?, ?)", (conv_id, frm, to))],
                   "apart": [tuple(r) for r in t.execute("SELECT voice, grp FROM apart WHERE voice IN (?, ?)", keys)]}
        t.execute(f"UPDATE sentences SET speaker = ? WHERE rowid IN ({','.join('?' * len(before['rows']))})", (to, *before["rows"]))
        t.execute("UPDATE conversations SET participants = ? WHERE id = ?", (json.dumps(c["participants"], ensure_ascii=False), conv_id))
        if t.execute("SELECT 1 FROM voices WHERE conv = ? AND label = ?", (conv_id, to)).fetchone():
            t.execute("DELETE FROM voices WHERE conv = ? AND label = ?", (conv_id, frm))  # a merge: the label's own voice stays
        else:
            t.execute("UPDATE voices SET label = ? WHERE conv = ? AND label = ?", (to, conv_id, frm))  # voices and pins follow
        t.execute("UPDATE OR REPLACE apart SET voice = ? WHERE voice = ?", keys[::-1])
        if h := db.name_hints(conv_id).get(conv_id):  # the names it was called go with it
            h["names"] = [{**x, **{k: to for k in ("who", "by") if x.get(k) == frm}} for x in h["names"]]
            db.put_name_hints(h, t)
        before["todo_labels"] = db.rename_todos(conv_id, frm, to, t)
        if to != "我" and not speakers.ANON.fullmatch(to):  # the user's name: never asked about as the diarist's (voice check)
            # shortcut: one kv list growing a key per rename; a table if it reaches tens of thousands
            db.put_kv("named", sorted(set(db.kv("named") or []) | {f"{conv_id}|{to}"}), t)
            db.ensure_contact(t, to)
        if frm != "我" and not speakers.ANON.fullmatch(frm):  # what these sentences taught the people bank as frm
            before["enrolled"] = bank.forget(t, frm, before["rows"])
    if before.get("enrolled"):
        bank.sync(frm)
    T().speakers["at"] = 0.0
    queue_summary(c, keep=True)
    long = learnable(conv_id, to, hit)
    ws.note(f"对话 {c['start'][11:19]}：{frm} 改名为 {to}", "state")
    # voiceprints: the sentences queued to learn from (a history conversation without its recording here gives none)
    return {"participants": c["participants"], "renamed": len(hit), "voiceprints": len(long)}, long, before


def learnable(conv_id: str, to: str, hit: list[dict]) -> list[dict]:
    """The sentences of a label named `to` that teach the people bank: up to ENROLL of bank.LEARN_MIN_S or more. S<n>
    means "not known": nothing to learn; 我 is learnt into its own voiceprint (learn_me), not the people bank. Tenant
    "media_view": none played aloud or broadcast (summary.not_live), the line's voice is not the person's."""
    if to == "我" or re.fullmatch(r"S\d+", to) or not state.get("embed"):
        return []
    decision = voiceprints.evaluate_policy()
    if not (decision.allowed and decision.enabled and not decision.geo_blocked and decision.allow_other):
        return []
    away = summary.not_live(db.summary(conv_id)) if T().media_view else []
    return sorted(({**r, "conv": conv_id} for r in hit if not summary.in_media(r, away) and db.seconds(r) >= bank.LEARN_MIN_S),
                  key=lambda r: r["start"])[:ENROLL]


ENROLL = 20
UNDO_KEEP = 20  # renames that can be taken back, the newest; in memory: not after a restart
ME_MIN_S = 10.0  # 「这是我」 needs this much total sentence speech per click across labels with voiceprints


async def label_voice(c: dict, label: str, rs: list[dict]) -> dict | None:
    """A label's voices row in conversation c (voices_loop's), from its sentences rs: the mean voiceprint of up to 4 of
    >= 1.5 s, the longest, each capped at 15 s; one with music under it (BG_GATE) is not one of the 4, n and speech_s
    count it still. used: those it is made of. None: no sentence of it to hear here."""
    if not voiceprints.policy_allows_embed():
        return None
    long = list(itertools.islice((r for r in sorted((r for r in rs if db.seconds(r) >= 1.5), key=db.seconds, reverse=True) if not sounds.under_music(r, "voices")), 4))
    es, ls, used = [], [], []
    for r in long:
        try:
            x = await routes_audio.cut(r["start"], min(r["end"], (dt.datetime.fromisoformat(r["start"]) + dt.timedelta(seconds=15)).isoformat()), "pcm", r.get("source"))
        except HTTPException:
            continue
        try:
            es.append(await anyio.to_thread.run_sync(state["embed"], x, limiter=threads.INFER))
        except compute.InferDegraded:
            break
        used.append(r)
        if (lv := selfvoice.level(x)) is not None:
            ls.append(lv)
    if not es:
        return None
    e = np.mean(es, 0)
    best = min(used, key=lambda r: abs(db.seconds(r) - 6))
    return {"conv": c["id"], "label": label, "device": c.get("device"), "n": len(rs), "speech_s": round(sum(db.seconds(r) for r in rs), 1),
            "k": len(es), "e": e / np.linalg.norm(e), "level": round(float(np.median(ls)), 2) if ls else None,
            "clip_start": best["start"], "clip_end": min(best["end"], (dt.datetime.fromisoformat(best["start"]) + dt.timedelta(seconds=10)).isoformat()),
            "clip_text": best.get("text"), "used": [(r["start"], r["end"], r.get("source")) for r in used]}


def voice_of(conv: str, label: str) -> tuple[np.ndarray, float] | None:
    """A label's voiceprint in one conversation (the voices table: a mean of its longest sentences) and its speech.
    BG_GATE in effect (sounds.gating): None for one not shown free of music under its sentences (sounds.verified)."""
    g = sounds.gating()
    r = db.conn().execute(f"SELECT e, speech_s{', used' if g else ''} FROM voices WHERE conv = ? AND label = ? AND e IS NOT NULL", (conv, label)).fetchone()
    return (db.vec(r[0]), r[1] or 0.0) if r and (not g or sounds.verified(r[2])) else None


async def voice_of_me(conv: str, label: str) -> tuple[np.ndarray, float] | None:
    """voice_of, for learn_me: a voice voice_of holds back (BG_GATE) made again here from the label's sentences, those
    with music under them left out (label_voice; not stored); None as voice_of when the label has no voice at all."""
    if (v := voice_of(conv, label)) or not sounds.gating() or not db.conn().execute(
            "SELECT 1 FROM voices WHERE conv = ? AND label = ? AND e IS NOT NULL", (conv, label)).fetchone():
        return v
    c = find_conversation(conv)
    v = c and await label_voice(c, label, [r for r in conversation_rows(c) if r.get("speaker") == label and not r.get("music")])
    return (v["e"], v["speech_s"]) if v else None


def save_owner(bank: dict[str, np.ndarray]):
    """我's voiceprint, whole or not at all (a restart loads it like a hand-made one); the pipelines take it from their
    next conversation on (device_pipeline: T().owner). No centroid left: no file, nobody is 我."""
    if bank:
        tmp = T().data / "owner-redimnet2.tmp.npz"
        np.savez(tmp, **bank)
        os.replace(tmp, owner_npz())
    else:
        owner_npz().unlink(missing_ok=True)
    T().owner = bank


def owner_bank() -> dict[str, np.ndarray]:
    if not owner_npz().exists():
        return {}
    with np.load(owner_npz()) as z:
        return dict(z)


def learn_me(to: str, vs: list[tuple[np.ndarray, float] | None], befores: list[dict]) -> dict:
    """「这是我」: voices (voice_of) renamed 我 in one click become one more centroid of 我's voiceprint, their unit mean
    weighted by speech. A centroid, not a mean into the old one: the diarist takes the best of them (Diarist.add), and a
    voice split from 我 is one the old centroids missed (another recorder, another room); a mean would pull the old
    one off the voice it does match. The npz before is kept beside it (.prev); the undo drops the centroid again (any
    order of undos), and so does 不是他 on its voices (forget_me: kv me_centroids holds them, conv|我 each). Less than
    ME_MIN_S of speech with a voiceprint learns nothing. Another name: nothing to say. vs: one per befores."""
    if to != "我":
        return {}
    if not voiceprints.policy_allows_vault():
        return {"learned": False}
    # a label without one: an open conversation, too little speech, no recording here
    vs, convs = [v for v in vs if v], [b["conv"] for v, b in zip(vs, befores) if v]
    s = sum(x for _, x in vs)
    if s < ME_MIN_S or not befores:
        return {"learned": False}
    bank = owner_bank()
    if bank:
        shutil.copyfile(owner_npz(), owner_npz().with_name(owner_npz().name + ".prev"))
    k = befores[0]["me"] = f"me-{secrets.token_hex(4)}"
    centroid = selfvoice.unit(sum(x * selfvoice.unit(e) for e, x in vs)).astype(np.float32)
    save_owner({**bank, k: centroid})
    db.put_kv("me_centroids", {**(db.kv("me_centroids") or {}), k: [f"{c}|我" for c in convs]})
    with db.tx() as t:
        for (e, dur), conv_id in zip(vs, convs):
            voiceprints.upsert_vote(t, name="我", role="owner", embedding=e, source_conv_id=conv_id, quality_score=min(1.0, dur / 15.0))
    ws.note(f"「我」的声音：多记住了一种（{round(s)} 秒），从下一段对话起认出", "state")
    return {"learned": True}


def forget_me(key: str | None = None, voice: str | None = None):
    """Centroids 「这是我」 added to 我's voiceprint taken out again: `key` (its undo), and those left without a voice
    once `voice` (conv|我, 不是他) leaves their list. No centroid left: no npz, nobody is 我."""
    # ponytail: a centroid of several voices keeps the share of one taken out until its last goes; keep each voice's
    # vector and speech with the list and recompute it if a mixed one ever lets others in
    orig = db.kv("me_centroids") or {}
    m = {k: [x for x in vs if x != voice] for k, vs in orig.items()}
    gone = {k for k, vs in m.items() if not vs} | ({key} if key else set())
    removed_convs: set[str] = set()
    if voice and "|" in voice:
        removed_convs.add(db.resolve_conversation(voice.split("|", 1)[0]))
    for k in gone:
        for entry in orig.get(k) or ():
            if "|" in entry:
                removed_convs.add(db.resolve_conversation(entry.split("|", 1)[0]))
    db.put_kv("me_centroids", {k: vs for k, vs in m.items() if k not in gone})
    bank = owner_bank()
    if [bank.pop(k) for k in gone if k in bank]:
        save_owner(bank)
    with db.tx() as t:
        if not bank:
            t.execute("DELETE FROM voiceprint_vault WHERE role = 'owner'")
        elif removed_convs:
            ph = ",".join("?" * len(removed_convs))
            t.execute(
                f"DELETE FROM voiceprint_vault WHERE role = 'owner' AND source_conv_id IN ({ph})",
                sorted(removed_convs),
            )


def keep_undo(befores: list[dict]) -> str:
    """The id that takes back the renames (apply_rename's befores) of one click."""
    u = T().undo
    u[k := secrets.token_hex(8)] = befores
    while len(u) > UNDO_KEEP:
        del u[next(iter(u))]
    return k


@router.post("/api/speakers/undo")
async def speaker_undo(body: dict):
    """Takes back a rename, merge or 拆开 by the undo id its answer gave: the rows, the participants, the voices, pins
    and name hints as they were, the summaries redone, what the renamed sentences taught the people bank (the ledger,
    bank.py) both ways, the centroid a 「这是我」 added to 我's voiceprint dropped. 409 when the id is unknown (taken back
    already, too old, the server restarted) or a conversation changed since."""
    bs = T().undo.pop(body.get("undo"), None)
    if not bs:
        raise HTTPException(409, "[undo_gone] 这次改名已经不能撤销了")
    with db.tx() as t:
        for b in reversed(bs):  # one conversation's renames in a row: the last first
            if "pins" in b:  # 拆开 of an unnamed card: the pins it added
                t.executemany("DELETE FROM apart WHERE voice = ? AND grp = ?", b["pins"])
                continue
            now = t.execute("SELECT participants FROM conversations WHERE id = ?", (b["conv"],)).fetchone()
            if not now or json.loads(now[0]) != b["after"]:
                raise HTTPException(409, "[undo_gone] 这次改名已经不能撤销了")
            t.execute(f"UPDATE sentences SET speaker = ? WHERE speaker = ? AND rowid IN ({','.join('?' * len(b['rows']))})",
                      (b["from"], b["to"], *b["rows"]))
            if b.get("music"):  # a ♪ row given to someone (routes_sentences): heard as music again
                t.execute(f"UPDATE sentences SET music = 1 WHERE speaker = ? AND rowid IN ({','.join('?' * len(b['music']))})",
                          (b["from"], *b["music"]))
            t.execute("UPDATE conversations SET participants = ? WHERE id = ?", (json.dumps(b["participants"], ensure_ascii=False), b["conv"]))
            t.execute("DELETE FROM voices WHERE conv = ? AND label IN (?, ?)", (b["conv"], b["from"], b["to"]))
            for v in b["voices"]:
                t.execute(f"INSERT INTO voices VALUES ({','.join('?' * len(v))})", v)
            t.execute("DELETE FROM apart WHERE voice IN (?, ?)", (f"{b['conv']}|{b['from']}", f"{b['conv']}|{b['to']}"))
            t.executemany("INSERT INTO apart VALUES (?, ?)", b["apart"])
            if b["hints"]:
                db.put_name_hints(b["hints"], t)
            db.undo_todo_rename(b["conv"], b.get("todo_labels") or {}, b["to"], t)
            bank.forget(t, b["to"], b["rows"])  # learnt already (enroll); a later one skips sentences no longer to's
            bank.restore(t, b.get("enrolled") or [])
            # Drop orphan empty contact created solely by the undone rename (keep any with profile, aliases, notes, or active speech)
            undone_name = b.get("to")
            if undone_name and undone_name != "我" and not speakers.ANON.fullmatch(undone_name):
                in_conv = t.execute(
                    "SELECT 1 FROM conversations c, json_each(c.participants) j WHERE j.value = ? LIMIT 1",
                    (undone_name,),
                ).fetchone()
                has_meta = (
                    t.execute("SELECT 1 FROM profiles WHERE name = ? LIMIT 1", (undone_name,)).fetchone()
                    or t.execute("SELECT 1 FROM aliases WHERE name = ? LIMIT 1", (undone_name,)).fetchone()
                    or t.execute("SELECT 1 FROM people WHERE name = ? LIMIT 1", (undone_name,)).fetchone()
                    or t.execute("SELECT 1 FROM voiceprint_vault WHERE name = ? LIMIT 1", (undone_name,)).fetchone()
                )
                if not in_conv and not has_meta:
                    t.execute("DELETE FROM contacts WHERE name = ? AND notes = '' AND profile_body IS NULL AND aliases = '[]'", (undone_name,))
    T().speakers["at"] = 0.0
    bank.sync(*{x for b in bs if "to" in b for x in (b["from"], b["to"])})
    for b in bs:  # 「这是我」's centroid: one a click, two for a rename with its 一起改
        if k := b.get("me"):
            forget_me(key=k)
    for cid in dict.fromkeys(b["conv"] for b in bs if "conv" in b):
        queue_summary(find_conversation(cid), keep=True)
    b = bs[0]
    ws.note("撤销拆开" if "pins" in b else f"撤销改名：{b['to']} 改回 {b['from']}" if len(bs) == 1 else
            f"撤销改名：{len(bs)} 段对话的 {b['to']} 改回原来的说话人", "state")
    return {"undone": len(bs)}


async def enroll_soon(to: str, rows: list[dict]):
    """rows (apply_rename's) teach the diarist to's voice in the tenant's tasks, one after another, after the rename's
    answer: a group of 10 conversations took 40 s, and the page waited on all of it (10-24). Without the tenant's tasks
    (a test) here and now."""
    if rows:
        if T().tg:
            T().tg.start_soon(enroll, to, rows, name=f"enroll:{to}")
        else:
            await enroll(to, rows)


async def enroll(to: str, rows: list[dict]):
    """Each row's voiceprint (from the recording, when still here) into to's in the people bank and the diarists: those
    bank.pick keeps (alike within their label, not what 我 could have said, at most CAP a click), recorded each in
    the ledger (bank.learn) so that an undo or 不是 takes them back out; a row heard as music (music.py), or with music
    under it (sounds.under_music, BG_GATE), teaches nothing. A failure is logged: it must not end the tenant's tasks
    beside it."""
    try:
        if not voiceprints.policy_allows_embed():
            return
        labels, bg = {}, 0  # conv: [(row, voiceprint)]; rows of one rename are one conversation's label
        for r in rows:
            if r.get("music"):
                continue
            if sounds.under_music(r, "enroll"):
                bg += 1
                continue
            try:
                x = await routes_audio.cut(r["start"], min(r["end"], (dt.datetime.fromisoformat(r["start"]) + dt.timedelta(seconds=15)).isoformat()), "pcm", r.get("source"))
            except HTTPException:  # history conversations have no recording here
                continue
            try:
                labels.setdefault(r.get("conv"), []).append((r, await anyio.to_thread.run_sync(state["embed"], x, limiter=threads.INFER)))
            except compute.InferDegraded:
                break
        if not labels and bg:
            ws.note(f"{to}：记住了 0 句的声纹，{bg} 句有背景音乐没用上", "state")
        if labels:
            ls = list(labels.items())
            had = db.people().get(to)
            keep = bank.pick([[e for _, e in l] for _, l in ls], had and had[1], (owner_bank() if T().owner is None else T().owner).values())
            with db.tx() as t:
                n = sum(bank.learn(t, to, conv, [l[j] for i2, j in keep if i2 == i]) for i, (conv, l) in enumerate(ls))
            bank.sync(to)
            ws.note(f"{to}：记住了 {n} 句的声纹" + (f"，{k} 句没用上" if (k := sum(map(len, labels.values())) - n) else "")
                    + (f"，{bg} 句有背景音乐没用上" if bg else ""), "state")
    except Exception:
        log.exception("enroll %s", to)

# speakers page: one voiceprint per conversation x label (history ones computed from the old recorder's audio and
# uploaded with a clip each; live ones computed here), grouped across conversations by speakers.py
SPEAKER_LINK = float(os.environ.get("SPEAKER_LINK", "0.5"))  # cosine (device-centred) to join an anonymous group
SPEAKER_SUGGEST = float(os.environ.get("SPEAKER_SUGGEST", "0.6"))  # cosine to offer an anonymous group to a name
# cosine (device-centred) to offer merging two labels of one conversation: in the history's named voices 0.4 % of
# two people's pairs reach 0.45, and 36 % of one person's (10-05)
MERGE_SUGGEST = float(os.environ.get("MERGE_SUGGEST", "0.45"))
# an unnamed group with less speech or in fewer conversations than these is folded into 其他声音 on the speakers page
# (one instance: 679 cards -> 99, 85 % of the unnamed speech still on cards; the folded are passers-by in
# crowded talks and media played aloud)
OTHERS_MIN_S, OTHERS_MIN_CONVS = 180, 2


def conv_start(conv_id: str) -> str:
    x = conv_id[1:]
    return f"{x[:4]}-{x[4:6]}-{x[6:8]}T{x[8:10]}:{x[10:12]}:{x[12:14]}"


def classified_voices(convs: dict | None = None) -> list[dict]:
    """Annotate stored voices from the current summary, regardless of which path wrote their voiceprints.
    Nothing is rewritten or backfilled; redoing a media summary can restore eligibility without rebuilding audio."""
    vs = db.voices()
    convs = convs if convs is not None else {c["id"]: c for c in all_conversations()}
    media = {}
    for cid in {v["conv"] for v in vs}:
        c = convs.get(cid)
        if c and (spans := summary.not_live(c.get("summary"))):
            media[cid] = summary.media_labels(conversation_rows(c), spans)
    return [{**v, "media": v["label"] in media.get(v["conv"], ())} for v in vs]


def self_voices() -> list[dict]:
    """Self candidates wait for a finished summary so pending media cannot enter an open card."""
    convs = {c["id"]: c for c in all_conversations() if (c.get("summary") or {}).get("status") in ("done", "failed")}
    return [v for v in classified_voices(convs) if v["conv"] in convs and not v["media"]]


def speaker_groups() -> list[dict]:
    """Takes seconds (every conversation and voice): kept 10 min, redone after a rename or new voices."""
    if evidence_enabled():
        # The warm-up and a simultaneous first page load share one tenant's build.
        with T().speaker_groups_lock:
            return _speaker_groups(batched=True)
    return _speaker_groups(batched=False)


def _speaker_groups(*, batched: bool) -> list[dict]:
    _speakers = T().speakers
    if _speakers["groups"] is not None and time.time() - _speakers["at"] < 600:
        return _speakers["groups"]
    if batched:
        _speakers["at"] = -1.0  # a concurrent rename or new voice sets it to 0 during the build
    convs = {c["id"]: c for c in all_conversations()}
    al, called = db.aliases(), {}
    for conv, h in db.name_hints().items():
        for x in hints.shown(h, (convs.get(conv) or {}).get("summary")):
            called.setdefault(f"{conv}|{x['who']}", set()).add(hints.canon(x["name"], al))
    vs, out = classified_voices(convs), []
    for g in speakers.speakers(vs, SPEAKER_LINK, SPEAKER_SUGGEST, db.apart(), batched=batched):
        out.append({"id": g["id"], "name": g["name"], **describe(g["members"], convs, called),
                    "suggested": [{"id": speakers.key(s["members"][0]), "score": s["score"], **describe(s["members"], convs, called)}
                                  for s in g["suggested"]]})
        live = [v for v in g["members"] if not v["media"]]
        out[-1]["minor"] = not g["name"] and (sum(v.get("speech_s", 0) for v in live) < OTHERS_MIN_S
                                               or len(live) < OTHERS_MIN_CONVS)
    order = lambda g: (g["name"] is not None, g["name"] == "我", -g["count"])  # unnamed and frequent first, 我 last
    out.sort(key=order)
    vec = speakers.centered(vs)
    _speakers.update(at=0.0 if batched and _speakers["at"] == 0 else time.time(), groups=out, vec=vec)
    return out


def describe(members: list[dict], convs: dict, called: dict[str, set[str]]) -> dict:
    ms = []
    for v in members:
        c = convs.get(v["conv"]) or {}
        s = (c.get("summary") or {})
        pts = next((p.get("points") or [] for p in s.get("people") or [] if p.get("who") == v["label"]), [])
        ms.append({"conv": v["conv"], "label": v["label"], "device": v.get("device"), "live": v.get("live"), "start": conv_start(v["conv"]), "n": v["n"], "speech_s": v["speech_s"],
                   "clip": v.get("clip"), "clip_start": v.get("clip_start"), "clip_end": v.get("clip_end"), "clip_text": v.get("clip_text"),
                   "title": s.get("title"), "points": pts[:2],
                   "with": [p for p in c.get("participants") or [] if p != v["label"]]})
    ms.sort(key=lambda m: m["start"], reverse=True)
    co, names = {}, {}
    for m in ms:
        for p in m["with"]:
            if not speakers.ANON.fullmatch(p):
                co[p] = co.get(p, 0) + 1
        for n in called.get(f"{m['conv']}|{m['label']}", ()):
            names.setdefault(n, []).append(m["conv"])
    return {"count": len(ms), "speech_s": round(sum(m["speech_s"] for m in ms), 1), "last": ms[0]["start"] if ms else None,
            "samples": ms[:: max(1, len(ms) // 4)][:4],  # spread over time: a group that mixes people sounds mixed
            "co": sorted(co, key=lambda k: -co[k])[:4], "members": ms,
            # what its voices were called (hints.py, aliases resolved), in the most conversations first
            "called": [{"name": n, "convs": cs} for n, cs in sorted(names.items(), key=lambda kv: -len(kv[1]))][:5]}


def evidence_enabled() -> bool:
    ids = os.environ.get("PERSON_EVIDENCE_TENANTS", "").split(",")
    return bool(T().id) and T().id in {i.strip() for i in ids}


def valid_hint(item: dict, name: str) -> bool:
    c = find_conversation(item["conv"])
    if not c or c["id"] != item["conv"] or name in c["participants"]:
        return False
    rows = conversation_rows(c)
    spans = summary.not_live(db.summary(item["conv"]))
    if item["label"] in summary.media_labels(rows, spans):
        return False
    request = {"who": item["label"], "name": name, "kind": item["kind"], "at": item["at"][11:19]}
    return any(h["at"] == item["at"] and h["quote"] == item["quote"]
               for h in hints.check({"names": [request]}, rows))


def name_evidence() -> list[dict]:
    """One pair per new name. No identity or reference vector is learned by reading this list."""
    known = set(db.names()) | set(db.aliases()) | hints.NOT_NAMES
    bank_samples = list(db.people().values())
    pool = {}
    checked = {}

    def verified(r, name):
        key = (r["conv"], r["label"], name, r["at"], r["quote"], r["kind"])
        if key not in checked:
            checked[key] = valid_hint(r, name)
        return checked[key]

    for cid, h in db.name_hints().items():
        if not h.get("names"):
            continue
        summary_row = db.summary(cid)
        for x in hints.shown(h, summary_row):
            if not x.get("quote"):
                continue
            name, label = x["name"], x["who"]
            if not (2 <= len(name) <= 20 and name.strip() == name and name.isprintable()) or name in known or speakers.ANON.fullmatch(name):
                continue
            if not re.fullmatch(r"S[0-9]+", label):
                known.add(name)  # a possible alias of a named voice: leave that decision to the ordinary editor
                continue
            if not (v := voice_of(cid, label)):
                continue
            row = db.conn().execute("SELECT participants FROM conversations WHERE id = ?", (cid,)).fetchone()
            if not row or label not in json.loads(row[0]):
                continue
            u = selfvoice.unit(v[0])
            if any(samples.shape[1] != len(u) or np.max(samples @ u) >= LIKE_MIN for _, samples in bank_samples):
                continue
            rec = {"conv": cid, "label": label, "kind": x.get("kind"), "at": x["at"], "quote": x["quote"]}
            pool.setdefault(name, []).append((rec, u))
    out = []
    apart = db.apart()
    for name, options in pool.items():
        if name in known:
            continue
        options.sort(key=lambda e: e[0]["at"], reverse=True)
        for (a, u), (b, v) in itertools.combinations(options, 2):
            if a["conv"] == b["conv"] or a["at"][:10] == b["at"][:10] or u.shape != v.shape or not (u @ v >= 0.70):
                continue
            keys = [voice_key(a), voice_key(b)]
            if (keys[0], keys[1]) in apart or (keys[1], keys[0]) in apart:
                continue
            pair = [a, b]
            if not all(verified(r, name) for r in pair):
                continue
            token = hashlib.sha256(json.dumps([name, pair]).encode() + u.tobytes() + v.tobytes()).hexdigest()
            if not db.kv("dismissed-pair:" + token):
                out.append({"name": name, "pair": pair, "id": token})
            break
    return sorted(out, key=lambda e: e["pair"][0]["at"], reverse=True)


@router.post("/api/speakers/evidence")
async def decide_evidence(body: dict):
    """Accept only the two voices actually reviewed, while the same evidence is still available."""
    if not evidence_enabled():
        raise HTTPException(404)
    if body.get("action") not in ("dismiss", "confirm"):
        raise HTTPException(400, "bad action")
    pairs = await anyio.to_thread.run_sync(name_evidence, limiter=threads.DB)
    current = next((p for p in pairs if p["id"] == body.get("id")), None)
    if not current:
        raise HTTPException(409, "[speakers_changed] 说话人分组已经变了，刷新页面再试")
    if body["action"] == "dismiss":
        db.put_kv("dismissed-pair:" + current["id"], True)
        return {"renamed": 0}
    for item in current["pair"]:
        if not valid_hint(item, current["name"]) or name_check([(item["conv"], item["label"])], current["name"]):
            raise HTTPException(409, "[speakers_changed] 说话人分组已经变了，刷新页面再试")
    return await speaker_name({"voices": [voice_key(item) for item in current["pair"]], "name": current["name"]})


@router.get("/api/speakers")
async def speaker_list(others: bool = False):
    """The speakers page's cards of people (named, or OTHERS_MIN_S of speech over OTHERS_MIN_CONVS conversations) and
    how many other voices there are; ?others=1 the cards of those. Cards as the page shows them (the home uplink is slow:
    whole groups were 706 KB on one instance); GET /api/speakers/{id} has a group whole, its member voices with it."""
    gs = await anyio.to_thread.run_sync(speaker_groups, limiter=threads.DB)
    extra = {}
    if not others and evidence_enabled():
        extra["evidence"] = await anyio.to_thread.run_sync(name_evidence, limiter=threads.DB)
    return {**extra, "cards": [{**card(g), "id": g["id"], "name": g["name"], "suggested": [{**card(x), "id": x["id"], "score": x["score"]} for x in g["suggested"]]}
                      for g in gs if g["minor"] == others],
            "others": sum(g["minor"] for g in gs)}


SAMPLE = ("conv", "label", "start", "clip", "clip_start", "clip_end", "clip_text", "title")


def card(g: dict) -> dict:
    """A group's card: its samples with their clip and first point, what its voices were called and in how many
    conversations."""
    return {"count": g["count"], "speech_s": g["speech_s"], "last": g["last"], "co": g["co"],
            "samples": [{k: v[k] for k in SAMPLE if v[k] is not None} | {"points": v["points"][:1]} for v in g["samples"]],
            "called": [{"name": x["name"], "n": len(x["convs"])} for x in g["called"]]}


def find_group(gid: str, sid: str | None = None) -> dict:
    gid = canonical_voice_key(gid)
    sid = canonical_voice_key(sid) if sid else sid
    g = next((g for g in speaker_groups() if g["id"] == gid), None)
    if g and sid:
        g = next((x for x in g["suggested"] if x["id"] == sid), None)
    if not g:
        raise HTTPException(409, "[speakers_changed] 说话人分组已经变了，刷新页面再试")
    return g


@router.get("/api/speakers/{gid}")
async def speaker_one(gid: str):
    return await anyio.to_thread.run_sync(find_group, gid, limiter=threads.DB)


def check_name(to: str):
    if not to or to == "S?" or len(to) > 20 or not to.isprintable() or speakers.ANON.fullmatch(to):
        raise HTTPException(400, "bad name")


def voice_key(m: dict) -> str:
    return f"{m['conv']}|{m['label']}"


def canonical_voice_key(key: str) -> str:
    if "|" not in key:
        return key
    conv, label = db.resolve_voice(*key.split("|", 1))
    return f"{conv}|{label}"


def chosen(g: dict, body: dict) -> list[dict]:
    """The voices of a card a request picks (naming a half, 拆开): voices, a list of conv|label. Another way to pick
    (say, the voices heard as music) is another key of the body here."""
    want = {canonical_voice_key(k) for k in body.get("voices") or []}
    return [m for m in g["members"] if voice_key(m) in want]


def half(ms: list[dict]) -> dict:
    """One half of a card that sounds like two people: its voices (conv|label), how many and how much speech, and 3
    of them spread over time to listen to (each a clip as the card's samples)."""
    return {"voices": [voice_key(m) for m in ms], "count": len(ms), "speech_s": round(sum(m["speech_s"] for m in ms), 1),
            "samples": [{k: m[k] for k in SAMPLE if m[k] is not None} for m in ms[:: max(1, len(ms) // 3)][:3]]}


def two_halves(g: dict) -> dict:
    h = bank.halves(g["members"], T().speakers["vec"])
    return {"mixed": bool(h), "halves": [half(x) for x in h or []]}


@router.get("/api/speakers/{gid}/halves")
async def speaker_halves(gid: str):
    """The two-half test of a card (bank.halves): mixed, and its two halves when it sounds like two people."""
    return await anyio.to_thread.run_sync(lambda: two_halves(find_group(gid)), limiter=threads.DB)


@router.post("/api/speakers/name")
async def speaker_name(body: dict):
    """Every member voice of a group (or of one of its suggestions) takes the name, in all of its conversations; with
    voices (conv|label), only those. A card of bank.MIXED_MIN voices or more that sounds like two people (bank.halves)
    is not named: the answer is {mixed: true, halves} for the page to ask, unless all is true or the voices are of one
    half; with check (a name typed in), before that, {check} when there is a person it may be already (name_check);
    without a group, or one no longer there (一起改 after a rename), the voices alone; with voices, undo (the rename's
    answer) is taken back by this answer's undo too. The answer comes when the store has it; the voice is learnt after
    (enroll_soon), 我's before it (learn_me)."""
    to = (body.get("name") or "").strip()
    check_name(to)
    g, vs = None, body.get("voices")
    try:
        g = body.get("group") and await anyio.to_thread.run_sync(find_group, body["group"], body.get("suggestion"), limiter=threads.DB)
    except HTTPException:
        if not vs:
            raise  # with voices, 一起改 after its rename: the card is made again without that voice, its id may be gone
    if g:
        ms = chosen(g, body) if vs else g["members"]
    else:  # voices alone: those, whichever cards they are on now
        ms = [dict(zip(("conv", "label"), canonical_voice_key(k).split("|", 1))) for k in vs or [] if "|" in k]
    if body.get("check") and (q := await anyio.to_thread.run_sync(name_check, [(m["conv"], m["label"]) for m in ms], to, limiter=threads.DB)):
        return {"check": q}
    # voices of both halves (一起改 on a card of two people) are not named together; one half is (只命名这一半)
    if g and not body.get("all") and (h := await anyio.to_thread.run_sync(two_halves, g, limiter=threads.DB))["mixed"] and not any(
            {voice_key(m) for m in ms} <= set(x["voices"]) for x in h["halves"]):
        return h
    rows, befores, me = [], [], []
    for m in ms:
        if m["label"] == to:
            continue
        v = await voice_of_me(m["conv"], m["label"]) if to == "我" else None  # before the merge deletes it
        try:
            _, more, before = apply_rename(m["conv"], m["label"], to)
        except HTTPException as e:  # the conversation changed since the page loaded
            log.warning("speaker name %s %s: %s", m["conv"], m["label"], e.detail)
            continue
        rows += more
        befores.append(before)
        me.append(v)
    await enroll_soon(to, rows)
    learnt = learn_me(to, me, befores)
    first = T().undo.pop(body.get("undo"), []) if vs else []  # 一起改: its rename's undo goes into this one's
    return {"renamed": len(befores), **learnt, "undo": keep_undo(first + befores) if first or befores else None}


@router.post("/api/speakers/detach")
async def speaker_detach(body: dict):
    """A voice that is not this speaker: a named one goes back to a fresh S<n> of its conversation; either way it is
    kept apart from the group from now on. Out of 我, the centroid a 「这是我」 learnt from it alone goes too."""
    conv, label, group = body["conv"], body["label"], body["group"]
    conv, label = db.resolve_voice(conv, label)
    group = canonical_voice_key(group)
    key = f"{conv}|{label}"
    if not speakers.ANON.fullmatch(label):
        new = unnamed(conv, label)[0]
        forget_me(voice=key)
        key = f"{conv}|{new}"
    db.conn().execute("INSERT OR IGNORE INTO apart VALUES (?, ?)", (key, group))
    T().speakers["at"] = 0.0
    return {"key": key}


def unnamed(conv: str, label: str) -> tuple[str, dict]:
    """A named label of a conversation back to a fresh S<n> of it (S<n>: nothing to learn), and apply_rename's before."""
    c = find_conversation(conv)
    if not c:
        raise HTTPException(404, "no such conversation")
    used = {int(p[1:]) for p in c["participants"] if re.fullmatch(r"S\d+", p)}
    new = f"S{max(used, default=0) + 1}"
    return new, apply_rename(conv, label, new)[2]


@router.post("/api/speakers/{gid}/split")
async def speaker_split(gid: str, body: dict):
    """拆开: the voices of a card a request picks (chosen: a half from the two-half test) out of it into a card of
    their own, in one transaction, with an undo. A named card's go back to a fresh S<n> each (what they taught the
    people bank going with them), kept apart from the name; an unnamed card's half without the card's leader (its id:
    pins are against it) is kept apart from it."""
    g = await anyio.to_thread.run_sync(find_group, gid, limiter=threads.DB)
    ms = chosen(g, body)
    if not ms or len(ms) == len(g["members"]):
        raise HTTPException(400, "bad voices")
    befores = []
    with db.tx() as t:
        if g["name"]:
            for m in ms:
                new, before = unnamed(m["conv"], m["label"])
                t.execute("INSERT OR IGNORE INTO apart VALUES (?, ?)", (f"{m['conv']}|{new}", g["name"]))
                befores.append(before)
        else:
            want = {voice_key(m) for m in ms}
            out = ms if gid not in want else [m for m in g["members"] if voice_key(m) not in want]
            pins = [(voice_key(m), gid) for m in out if not t.execute("SELECT 1 FROM apart WHERE voice = ? AND grp = ?", (voice_key(m), gid)).fetchone()]
            t.executemany("INSERT INTO apart VALUES (?, ?)", pins)
            befores.append({"pins": pins})
            ms = out
    T().speakers["at"] = 0.0
    if g["name"]:
        bank.sync(g["name"])
        if g["name"] == "我":
            for m in ms:
                forget_me(voice=voice_key(m))
    ws.note(f"拆开「{g['name'] or gid}」：{len(ms)} 段对话的声音分出去了", "state")
    return {"moved": len(ms), "undo": keep_undo(befores)}


def label_suggestions(c: dict, groups: list[dict], vec: dict, hs: dict | None, al: dict[str, str]) -> dict:
    """What the page offers for one conversation's labels, each applied only by a click (a rename): names it was called
    here (hints.py; a named label called by another name offers that name as an alias), two labels to merge (voices
    alike, or both called the same), and per unnamed label the named speaker its voice is near and the names its
    voice was called in other conversations."""
    cid, rows = c["id"], conversation_rows(c)
    n = {}
    for r in rows:
        n[r.get("speaker")] = n.get(r.get("speaker"), 0) + 1
    labels = [p for p in c["participants"] if p != "S?" and p in n]
    anon = lambda p: bool(speakers.ANON.fullmatch(p))
    names = [{**x, "canon": hints.canon(x["name"], al)} for x in hints.shown(hs, db.summary(cid)) if x["who"] in labels]
    names = [x for x in names if x["canon"] != x["who"]]  # a name it already has
    merge, seen = [], set()
    def offer(a, b, **why):
        """One person in two labels: the unnamed one into the named one, else the one with fewer rows into the other;
        two names were told apart by the owner. A label is offered into one other only, the first (most alike)."""
        if not anon(a) and not anon(b):
            return
        frm, to = (a, b) if anon(a) and (not anon(b) or n[a] < n[b]) else (b, a)
        if frm not in seen:
            seen.add(frm)
            merge.append({"from": frm, "to": to, **why})
    for score, a, b in speakers.close_pairs([f"{cid}|{p}" for p in labels], vec, MERGE_SUGGEST):
        offer(a.split("|", 1)[1], b.split("|", 1)[1], score=round(score, 2))
    by_name = {}
    for x in names:
        if anon(x["who"]):
            by_name.setdefault(x["canon"], set()).add(x["who"])
    for name, ls in by_name.items():
        ls = sorted(ls, key=lambda p: -n[p])
        for p in ls[1:]:
            offer(p, ls[0], name=name)
    where = {}  # voice key: (its group, the suggestion of a named group it is in)
    for g in groups:
        for m in g["members"]:
            where[f"{m['conv']}|{m['label']}"] = (g, None)
        for sg in g["suggested"]:
            for m in sg["members"]:
                where[f"{m['conv']}|{m['label']}"] = (g, sg)
    like, elsewhere = [], []
    for p in filter(anon, labels):
        g, sg = where.get(f"{cid}|{p}", (None, None))
        if sg:
            like.append({"who": p, "name": g["name"], "score": sg["score"]})
        for x in (sg or g or {}).get("called", []):
            if len(others := {v for v in x["convs"] if v != cid}) >= 2 and x["name"] != g["name"] and \
                    not any(y["who"] == p and y["canon"] == x["name"] for y in names):  # one other is too often a mixed group
                elsewhere.append({"who": p, "name": x["name"], "convs": len(others)})
    clips = {r[0]: {"clip": r[1], "clip_start": r[2], "clip_end": r[3]} for r in db.conn().execute(
        "SELECT label, clip, clip_start, clip_end FROM voices WHERE conv = ? AND e IS NOT NULL", (cid,))}  # to hear a label
    return {"names": names, "merge": merge, "like": like, "elsewhere": elsewhere, "clips": clips, "asked": hs is not None}


@router.get("/api/conversation/{conv_id}/speakers")
async def conversation_speakers(conv_id: str):
    conv_id = db.resolve_conversation(conv_id)
    c = find_conversation(conv_id)
    if not c:
        raise HTTPException(404, "no such conversation")
    groups = await anyio.to_thread.run_sync(speaker_groups, limiter=threads.DB)
    return label_suggestions(c, groups, T().speakers["vec"], db.name_hints(conv_id).get(conv_id), db.aliases())


@router.get("/api/aliases")
async def alias_list():
    return db.aliases()


@router.post("/api/aliases")
async def alias_set(body: dict):
    """Another way a person is called (A哥 for A): hints with it suggest the name. No name drops the alias."""
    alias, name = (body.get("alias") or "").strip(), (body.get("name") or "").strip()
    if not alias or len(alias) > 20 or alias == name:
        raise HTTPException(400, "bad alias")
    prev_row = db.conn().execute("SELECT name FROM aliases WHERE alias = ?", (alias,)).fetchone()
    if name:
        check_name(name)
        db.conn().execute("INSERT OR REPLACE INTO aliases VALUES (?, ?)", (alias, name))
        db.sync_contact_aliases(db.conn(), name)
    else:
        db.conn().execute("DELETE FROM aliases WHERE alias = ?", (alias,))
    if prev_row and prev_row[0] and prev_row[0] != name:
        db.sync_contact_aliases(db.conn(), prev_row[0])
    T().speakers["at"] = 0.0
    return db.aliases()


def latest_speech(name: str, convs: list[dict], through: str = "") -> list[dict]:
    """One direct quote per conversation. A summary mentioning the person is not a turn."""
    result = []
    for c in sorted(convs, key=lambda c: c["end"], reverse=True):
        if through and c["start"][:10] > through:
            continue
        if len(result) >= 5 and c["end"] <= result[4]["at"]:
            break
        spans = summary.not_live(c.get("summary"))
        for r in db.conn().execute(
                "SELECT start, text FROM sentences WHERE start >= ? AND start <= ? AND speaker = ? "
                "AND (? IS NULL OR source = ?) AND NOT coalesce(music, 0) AND text != '' ORDER BY start DESC",
                (c["start"], min(c["end"], through + "Z") if through else c["end"], name, c.get("device"), c.get("device"))):
            if not summary.in_media(r, spans):
                result.append({"conv": c["id"], "at": r["start"], "quote": r["text"][:100]})
                result.sort(key=lambda x: x["at"], reverse=True)
                break
    return result[:5]


@router.get("/api/person/{name}/speech")
async def person_speech(name: str, through: str = ""):
    """Last non-media turn per conversation, up to five through the given date (YYYY-MM-DD)."""
    if not evidence_enabled():
        raise HTTPException(404)
    def read():
        return latest_speech(name, [c for c in all_conversations() if name in (c.get("participants") or [])], through)
    return await anyio.to_thread.run_sync(read, limiter=threads.DB)


@router.get("/api/person/{name}")
async def person(name: str):
    """Everything about one named speaker: their conversations newest first with what they said there, the open todos
    they own (merged as one, as /api/todos/due), and what I promised them."""
    convs = [c for c in all_conversations() if name in (c.get("participants") or [])]
    shut, folded, same = db.shut_todos(), db.folded_todos(), db.same_todos()
    member_map = db.active_episode_member_map()
    out, co, tags, picked = [], {}, {}, {}
    for c in convs:
        s = c["summary"] if (c["summary"] or {}).get("status") == "done" else {}
        pts = next((p.get("points") or [] for p in s.get("people") or [] if p.get("who") == name), [])
        out.append({"id": c["id"], "start": c["start"], "end": c["end"], "title": s.get("title"), "summary": s.get("summary"),
                    "points": pts, "participants": c["participants"], "speech_s": c.get("speech_s")})
        for p in c["participants"]:
            if p != name and not speakers.ANON.fullmatch(p):
                co[p] = co.get(p, 0) + 1
        for t in s.get("tags") or []:
            tags[t] = tags.get(t, 0) + 1
        if c["id"] in member_map:
            continue  # member L1 todos are represented by their active L2 episode's deduplicated todos
        for i, t in db.visible_todos(c["id"], s.get("todos") or [], folded=folded):
            if i in shut:
                continue
            if t.get("owner") == name:
                group = "theirs"
            elif t.get("owner") == "我" and t.get("to") == name:  # to: prompt v4 on; older summaries have none
                group = "mine"
            else:
                continue
            said, h = t.get("at") or c["start"], same.get(i, i)
            if (prior := picked.get(h)) and prior[0] >= said:
                continue  # the newest said stands for the merged group, as db.due_todos
            picked[h] = (said, group, {**t, "id": i, "mark": None, "conversation": c["id"], "title": s.get("title"), "start": c["start"]})
    if db.episodes_enabled():
        for ep in db.episodes(status="active"):
            if name not in (ep.get("participants") or []):
                continue
            s = ep.get("summary") or {}
            for i, t in zip(db.todo_ids(ep["id"], s.get("todos") or []), s.get("todos") or []):
                if i in shut or i in folded:
                    continue
                if t.get("owner") == name:
                    group = "theirs"
                elif t.get("owner") == "我" and t.get("to") == name:
                    group = "mine"
                else:
                    continue
                said, h = t.get("at") or ep["start"], same.get(i, i)
                if (prior := picked.get(h)) and prior[0] >= said:
                    continue
                picked[h] = (said, group, {**t, "id": i, "mark": None, "conversation": ep["id"], "episode_id": ep["id"], "title": s.get("title"), "start": ep["start"]})
    if not convs:
        raise HTTPException(404, "no conversation with this name")
    theirs = [row for _, group, row in picked.values() if group == "theirs"]
    mine = [row for _, group, row in picked.values() if group == "mine"]
    top = lambda d, n: sorted(d, key=lambda k: -d[k])[:n]
    pf = db.profile(name)
    if pf and T().persona_v2 and not await anyio.to_thread.run_sync(profile_stands, pf, limiter=threads.DB):
        pf = None  # made from labels or words since changed (or by v1): void, made again on the next click
    extra = {}
    if evidence_enabled():
        extra["speech"] = await anyio.to_thread.run_sync(latest_speech, name, convs, limiter=threads.DB)
    return {**extra, "name": name, "count": len(convs), "first": convs[-1]["start"], "last": convs[0]["start"],
            "aliases": sorted(a for a, n in db.aliases().items() if n == name),
            "profile": pf, "profile_newer": sum(c["start"] > pf["upto"] for c in convs) if pf and pf.get("upto") else 0,
            "with": top(co, 6), "tags": top(tags, 8), "theirs": theirs, "mine": mine, "conversations": out}


def mentions(name: str, limit: int = 30, per_conv: int = 3) -> list[dict]:
    """Rows of other speakers holding the name or one of its aliases, newest first, each with two rows either side and
    its conversation; at most per_conv from one conversation (a name said over and over in one talk)."""
    terms = [name] + [a for a, n in db.aliases().items() if n == name]
    out, per = [], {}
    for r in db.conn().execute(f"SELECT start, source FROM sentences WHERE ({' OR '.join('instr(text, ?)' for _ in terms)}) "
                               "AND coalesce(speaker, '') != ? ORDER BY start DESC", (*terms, name)):
        c = db.conn().execute("SELECT c.id, s.body FROM conversations c LEFT JOIN summaries s ON s.conversation = c.id WHERE c.start <= ? "
                              "AND c.end >= ? AND (c.device IS NULL OR c.device IS ?) ORDER BY c.start DESC", (r[0], r[0], r[1])).fetchone()
        if not c or per.get(c[0], 0) >= per_conv:
            continue
        per[c[0]] = per.get(c[0], 0) + 1
        t = dt.datetime.fromisoformat(r[0])
        near = db.sentences((t - dt.timedelta(minutes=1)).isoformat(), (t + dt.timedelta(minutes=1)).isoformat(), source=r[1])
        i = next((k for k, x in enumerate(near) if x["start"] == r[0]), 0)
        out.append({"conv": c[0], "title": (json.loads(c[1]) if c[1] else {}).get("title"), "at": r[0],
                    "rows": [x for x in near[max(0, i - 2):i + 3] if x.get("text")]})
        if len(out) == limit:
            break
    return out


def profile_stands(pf: dict) -> bool:
    """A v2 profile's conversations still hold what it was made from (profiles.fresh)."""
    now = {}
    for x in pf.get("used") or []:
        c = find_conversation(x["conv"])
        now[x["conv"]] = profiles.sha(conversation_rows(c), db.summary(c["id"])) if c else None
    return profiles.fresh(pf, now)


def profile_inputs(name: str) -> tuple[str, dict, dict, str | None]:
    """profiles.evidence_v2's from the store, with the newest conversation with them (upto)."""
    convs = [c for c in all_conversations() if name in (c.get("participants") or [])]
    if not convs:
        raise HTTPException(404, "no conversation with this name")
    ms = [] if name == "我" else mentions(name)  # 我 is in nearly every row
    for m in ms:
        c = find_conversation(m["conv"])
        m.update(summary=db.summary(c["id"]), conv_rows=conversation_rows(c))
    return *profiles.evidence_v2(name, convs, ms, conversation_rows), convs[0]["start"]


async def make_profile(name: str, auto: bool = False) -> dict:
    """The person's profile from their 40 latest conversations, their todos and mine to them, and 30 mentions.
    persona_v2: from what they said themselves in the 40 latest conversations that can tell (profiles.evidence_v2),
    only of a named person, and no call when none can; auto (a refresh after a summary): none either when the model
    would be asked just what it was last time, the stored one kept up to the conversations as they are now."""
    if T().persona_v2:
        if speakers.ANON.fullmatch(name):  # an unnamed voice: nobody the owner named or confirmed
            raise HTTPException(400, "[not_named] 只给命名过的人写档案")
        text, ev, made, upto = await anyio.to_thread.run_sync(profile_inputs, name, limiter=threads.DB)
        if not any(e["kind"] == "self" for e in ev.values()):  # hearsay alone makes no profile
            raise HTTPException(422, f"[no_evidence] 还没有 {name} 自己说的、能当证据的原句")
        pf = db.profile(name)
        if auto and pf and pf.get("input") == profiles.key(text, ev):
            pf.update(upto=upto, used=made["used"], skipped=made["skipped"])
        else:
            pf = await profiles.profile_v2(name, text, ev, made, upto)
        db.put_profile(pf)
        return pf
    p = await person(name)
    ms = await anyio.to_thread.run_sync(mentions, name, limiter=threads.DB)
    pf = await profiles.profile(name, p["conversations"][:40], (p["theirs"] + p["mine"])[:30], ms)
    db.put_profile(pf)
    return pf


@router.post("/api/person/{name}/profile")
async def person_profile(name: str):
    """Made (or made again) now: one chat call, some seconds."""
    try:
        return await make_profile(name)
    except HTTPException:
        raise
    except Exception as e:  # the model: HTTP errors, a reply that is not JSON
        raise HTTPException(502, f"[llm_failed] 生成失败：{e!r}"[:300])


@router.get("/api/voice-clip/{name}")
async def voice_clip(name: str):
    """A history voice's sample: as stored, or, when its device has a non-zero offset anywhere in the clip (gain.py),
    decoded with it, each sample at its own time's, as WAV (X-Gain-Db: its first sample's). A clip of no time
    (clip_start NULL: the history generator wrote none) takes gain.only_db, its device's one offset for all time; else
    (several, or the first from after 0) it is served as stored, logged and counted (lr_gain_untimed_clips_total).
    Revalidated each time (no-cache): an offset set later must not meet a cached copy."""
    p = T().data / "voices" / "clips" / name  # the history voices' samples
    if not re.fullmatch(r"[\w.-]+\.ogg", name) or not p.is_file():
        raise HTTPException(404, "no such clip")
    r = await anyio.to_thread.run_sync(lambda: db.conn().execute(  # only a device with a non-zero offset is decoded
        "SELECT device, clip_start FROM voices WHERE clip = ? AND device IS NOT NULL AND EXISTS ("
        "SELECT 1 FROM device_gain g WHERE g.device = voices.device AND g.offset_db != 0) ORDER BY clip_start IS NULL LIMIT 1",
        (name,)).fetchone(), limiter=threads.DB)
    if r and r["clip_start"] is None:
        # shortcut: a history clip has no time, so it is calibrated only while its device's offset is one value for all
        # time; to calibrate it exactly, backfill its clip_start
        if (g := await anyio.to_thread.run_sync(gain.only_db, r["device"], limiter=threads.DB)) is None:
            log.warning("voice clip %s: no time, and %s's offset is not one value for all time: served as stored", name, r["device"])
            T().gain_untimed[r["device"]] = T().gain_untimed.get(r["device"], 0) + 1
        elif (x := await anyio.to_thread.run_sync(audio.decode, p.read_bytes(), limiter=threads.MEDIA)) is not None:
            y = x.astype(np.float32) * np.float32(10 ** (g / 20))  # gain.apply's, on every sample
            return Response(audio.wav(gain.to16(y, r["device"])), media_type="audio/wav",
                            headers={"Cache-Control": "no-cache", "X-Gain-Db": f"{g:g}"})
    elif r and (x := await anyio.to_thread.run_sync(audio.decode, p.read_bytes(), limiter=threads.MEDIA)) is not None:
        at = dt.datetime.fromisoformat(r["clip_start"]).timestamp() * 1000
        y, g = await anyio.to_thread.run_sync(lambda: (gain.apply(x, r["device"], at), gain.offset_db(r["device"], at)), limiter=threads.DB)
        if y is not x:  # some sample of it has a non-zero offset (apply: x itself where none has)
            return Response(audio.wav(gain.to16(y, r["device"])), media_type="audio/wav",
                            headers={"Cache-Control": "no-cache", "X-Gain-Db": f"{g or 0:g}"})
    return FileResponse(p, media_type="audio/ogg", headers={"Cache-Control": "no-cache"})
