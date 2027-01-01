"""Tenant-local speaker groups and reversible label edits, shared by the API and voice review."""
import json
import logging
import os
import re
import secrets
import time

import anyio.to_thread
import numpy as np

from alldayrec import bank, db, diarist, hints, person_identity, selfvoice, speakers, summary, threads, voiceprints, ws
from alldayrec.conversations import IGNORE
from alldayrec.core import all_conversations, conversation_rows, find_conversation, queue_summary, state
from alldayrec.tenant import T
from alldayrec.voice_learning import enroll_soon, forget_me, learn_me, learnable, voice_of, voice_of_me

log = logging.getLogger('live')
UNDO_KEEP = 20


class InvalidRename(ValueError):
    """The label or new name cannot be used for this conversation."""


class UnknownConversation(LookupError):
    """An edit referred to a conversation that no longer exists."""


class UndoUnavailable(LookupError):
    """An undo expired or its conversation changed."""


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
    if not voiceprints.policy_allows_others():
        return None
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


def _row_ref(r) -> tuple:
    # SQLite can reuse a rowid after a finalization pass replaces a sentence.
    return r["id"], r["source"], r["start"]


def apply_rename(conv_id: str, frm: str, to: str) -> tuple[dict, list[dict], dict]:
    """One label of one conversation becomes a name: its rows, the participants, its voice and pins change in one
    transaction, and the summary is redone. Also returns up to ENROLL of its sentences to teach the diarist that voice
    for later conversations (enroll_soon: seconds of audio work per sentence, after the answer), and what it changed as
    it was before (undo_rename)."""
    _, to = db.resolve_voice(conv_id, to)
    conv_id, frm = db.resolve_voice(conv_id, frm)
    c = find_conversation(conv_id)
    if not c:
        raise UnknownConversation("no such conversation")
    if not to or to == "S?" or len(to) > 20 or not to.isprintable() or to == frm or frm == "S?":  # S?: unknown speakers, one at a time only
        raise InvalidRename("bad name")
    hit = [r for r in conversation_rows(c) if r.get("speaker") == frm]
    if not hit:
        raise InvalidRename(f"no sentence of {frm}")
    before = {"conv": conv_id, "from": frm, "participants": c["participants"]}
    c["participants"] = list(dict.fromkeys(to if p == frm else p for p in c["participants"]))
    with db.tx() as t:
        keys = (f"{conv_id}|{frm}", f"{conv_id}|{to}")
        # its device's rows only (conversation_rows): another device recording the same minutes has labels of its own
        records = [r for r in db.conversation_records(c) if r["speaker"] == frm]
        refs = {r["rowid"]: _row_ref(r) for r in records}
        manual_before = {r["rowid"]: (r["speaker_manual"] if "speaker_manual" in r.keys() else 0) for r in records}
        before |= {"to": to, "after": c["participants"], "hints": db.name_hints(conv_id).get(conv_id),
                   "rows": list(refs), "refs": refs, "manual": manual_before, "generation": voiceprints.clear_generation(t),
                   "voices": [tuple(r) for r in t.execute("SELECT * FROM voices WHERE conv = ? AND label IN (?, ?)", (conv_id, frm, to))] if voiceprints.policy_allows_others() else [],
                   "apart": [tuple(r) for r in t.execute("SELECT voice, grp FROM apart WHERE voice IN (?, ?)", keys)]}
        t.execute(f"UPDATE sentences SET speaker = ?, speaker_manual = 1 WHERE rowid IN ({','.join('?' * len(before['rows']))})", (to, *before["rows"]))
        t.execute("UPDATE conversations SET participants = ? WHERE id = ?", (json.dumps(c["participants"], ensure_ascii=False), conv_id))
        if voiceprints.policy_allows_others():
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
            added = f"{conv_id}|{to}"
            names = set(db.kv("named") or [])
            if added not in names:
                before["added_name"] = added
                db.put_kv("named", sorted(names | {added}), t)
        person_identity.observe_label(t, before)
        if frm != "我" and not speakers.ANON.fullmatch(frm):  # what these sentences taught the people bank as frm
            before["enrolled"] = bank.forget(t, frm, before["rows"], conv=conv_id)
        queue_summary(c, keep=True, reason="rename")
    if before.get("enrolled"):
        bank.sync(frm)
    T().speakers["at"] = 0.0
    long = learnable(conv_id, to, hit)
    ws.note(f"对话 {c['start'][11:19]}：{frm} 改名为 {to}", "state")
    # voiceprints: the sentences queued to learn from (a history conversation without its recording here gives none)
    return {"participants": c["participants"], "renamed": len(hit), "voiceprints": len(long)}, long, before


def keep_undo(befores: list[dict]) -> str | None:
    """The id that takes back the renames (apply_rename's befores) of one click."""
    u = T().undo
    with db.tx() as t:
        generation = voiceprints.clear_generation(t)
        if any(b.get("generation") != generation for b in befores):
            return None  # these snapshots predate a wipe during the asynchronous work
        u[k := secrets.token_hex(8)] = befores
        for old in list(u)[:-UNDO_KEEP]:
            u.pop(old, None)
        return k


async def rename_label(conv_id: str, frm: str, to: str, *, check: bool = False,
                       generation: int | None = None) -> dict:
    """Rename a label, including previous voice suggestions, learning and the undo record."""
    if generation is None:
        generation = voiceprints.clear_generation()
    _, to = db.resolve_voice(conv_id, to)
    conv_id, frm = db.resolve_voice(conv_id, frm)
    if check and (q := await anyio.to_thread.run_sync(name_check, [(conv_id, frm)], to, limiter=threads.DB)):
        return {"check": q}
    also = None if speakers.ANON.fullmatch(to) else await earlier(conv_id, frm)
    me = [await voice_of_me(conv_id, frm)] if to == "我" else []  # before the merge deletes its voice
    r, rows, before = apply_rename(conv_id, frm, to)
    if before["generation"] != generation:
        # Keep the text edit without reusing evidence from a retired voice bank.
        return {**r, "voiceprints": 0, "undo": keep_undo([before]), "also": None}
    await enroll_soon(to, rows, generation)
    return {**r, **learn_me(to, me, [before], generation), "undo": keep_undo([before]), "also": also}


def undo_changes(key: str | None) -> dict:
    """Undo one action, reversing multi-label changes in reverse order."""
    bs = T().undo.pop(key, None)
    if not bs:
        raise UndoUnavailable("[undo_gone] 这次改名已经不能撤销了")
    with db.tx() as t:
        generation = voiceprints.clear_generation(t)
        if any(b.get("generation") != generation for b in bs):
            raise UndoUnavailable("[undo_gone] 这次改名已经不能撤销了")
        for b in reversed(bs):  # one conversation's renames in a row: the last first
            if "pins" in b:  # 拆开 of an unnamed card: the pins it added
                t.executemany("DELETE FROM apart WHERE voice = ? AND grp = ?", b["pins"])
                continue
            now = db.conversation(b["conv"])
            if not now or now["id"] != b["conv"] or now["participants"] != b["after"]:
                raise UndoUnavailable("[undo_gone] 这次改名已经不能撤销了")
            current = {r["rowid"]: _row_ref(r) for r in db.conversation_records(now)}
            if any(current.get(rid) != ref for rid, ref in b["refs"].items()):
                raise UndoUnavailable("[undo_gone] 这次改名已经不能撤销了")
            restored = t.execute(f"UPDATE sentences SET speaker = ? WHERE speaker = ? AND rowid IN ({','.join('?' * len(b['rows']))})",
                                 (b["from"], b["to"], *b["rows"]))
            # The set of participants can be unchanged after an intervening sentence correction.
            if restored.rowcount != len(b["rows"]):
                raise UndoUnavailable("[undo_gone] 这次改名已经不能撤销了")
            if manual_map := b.get("manual"):
                t.executemany("UPDATE sentences SET speaker_manual = ? WHERE rowid = ?",
                              [(int(manual_map.get(rid, 0)), rid) for rid in b["rows"]])
            t.execute("UPDATE conversations SET participants = ? WHERE id = ?", (json.dumps(b["participants"], ensure_ascii=False), b["conv"]))
            if voiceprints.policy_allows_others():
                t.execute("DELETE FROM voices WHERE conv = ? AND label IN (?, ?)", (b["conv"], b["from"], b["to"]))
                for v in b["voices"]:
                    t.execute(f"INSERT INTO voices VALUES ({','.join('?' * len(v))})", v)
                t.execute("DELETE FROM apart WHERE voice IN (?, ?)", (f"{b['conv']}|{b['from']}", f"{b['conv']}|{b['to']}"))
                t.executemany("INSERT INTO apart VALUES (?, ?)", b["apart"])
            if b["hints"]:
                db.put_name_hints(b["hints"], t)
            if added := b.get("added_name"):
                db.put_kv("named", [x for x in db.kv("named") or [] if x != added], t)
            db.undo_todo_rename(b["conv"], b.get("todo_labels") or {}, b["to"], t)
            bank.forget(t, b["to"], b["rows"], conv=b["conv"])  # learnt already (enroll); a later one skips sentences no longer to's
            bank.restore(t, b.get("enrolled") or [])
            # Keep the original id: corrections and merge history can outlive voice learning.
            person_identity.observe_label(t, b, undo=True)
        for cid in dict.fromkeys(b["conv"] for b in bs if "conv" in b):
            queue_summary(find_conversation(cid), keep=True, reason="undo")
    T().speakers["at"] = 0.0
    bank.sync(*{x for b in bs if "to" in b for x in (b["from"], b["to"])})
    for b in bs:  # 「这是我」's centroid: one a click, two for a rename with its 一起改
        if k := b.get("me"):
            # The file rewrite must not race a worker wiping the owner's bank.
            with db.tx() as t:
                if generation == voiceprints.clear_generation(t):
                    forget_me(key=k)
    b = bs[0]
    ws.note("撤销拆开" if "pins" in b else f"撤销改名：{b['to']} 改回 {b['from']}" if len(bs) == 1 else
            f"撤销改名：{len(bs)} 段对话的 {b['to']} 改回原来的说话人", "state")
    return {"undone": len(bs)}


def detach_voice(conv: str, label: str, group: str) -> dict:
    """Unname a voice and remember its exclusion from the group."""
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
        raise UnknownConversation("no such conversation")
    used = {int(p[1:]) for p in c["participants"] if re.fullmatch(r"S\d+", p)}
    new = f"S{max(used, default=0) + 1}"
    return new, apply_rename(conv, label, new)[2]


# speakers page: one voiceprint per conversation x label (history ones computed from the old recorder's audio and
# uploaded with a clip each; live ones computed here), grouped across conversations by speakers.py
SPEAKER_LINK = float(os.environ.get("SPEAKER_LINK", "0.5"))  # cosine (device-centred) to join an anonymous group
SPEAKER_SUGGEST = float(os.environ.get("SPEAKER_SUGGEST", "0.6"))  # cosine to offer an anonymous group to a name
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
    if not voiceprints.policy_allows_others():
        return []
    if evidence_enabled():
        # The warm-up and a simultaneous first page load share one tenant's build.
        with T().speaker_groups_lock:
            return _speaker_groups(batched=True)
    return _speaker_groups(batched=False)


def _speaker_groups(*, batched: bool) -> list[dict]:
    generation = voiceprints.clear_generation()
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
    if generation != voiceprints.clear_generation() or not voiceprints.policy_allows_others():
        return []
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
    return bool(T().id) and (T().person_evidence or T().id in {i.strip() for i in ids})


def voice_key(m: dict) -> str:
    return f"{m['conv']}|{m['label']}"


def canonical_voice_key(key: str) -> str:
    if "|" not in key:
        return key
    conv, label = db.resolve_voice(*key.split("|", 1))
    return f"{conv}|{label}"


async def rename_sentence(c: dict, r: dict, original_conv: str | None, to: str) -> dict:
    """Correct one row, or rename the label when this row is its only occurrence."""
    frm = r.get("speaker") or ""
    _, to = db.resolve_voice(original_conv or c["id"], to)
    if not to or to == "S?" or len(to) > 20 or not to.isprintable() or to == frm:
        raise InvalidRename("bad name")
    if frm in c["participants"] and sum(x.get("speaker") == frm for x in conversation_rows(c)) == 1:
        res, rows, before = apply_rename(c["id"], frm, to)
        after = res["participants"]
    else:
        after = c["participants"] + ([to] if to not in c["participants"] and to not in IGNORE else [])
        keys = (f"{c['id']}|{frm}", f"{c['id']}|{to}")
        with db.tx() as t:  # undo_rename's shape: the voices and pins as they are (unchanged), put back as they were
            before = {"conv": c["id"], "from": frm, "to": to, "participants": c["participants"], "after": after, "hints": None,
                      "generation": voiceprints.clear_generation(t), "refs": {r["rowid"]: _row_ref(r)},
                      "rows": [r["rowid"]], "manual": {r["rowid"]: int(r.get("speaker_manual") or 0)},
                      "voices": [tuple(v) for v in t.execute("SELECT * FROM voices WHERE conv = ? AND label IN (?, ?)", (c["id"], frm, to))] if voiceprints.policy_allows_others() else [],
                      "apart": [tuple(v) for v in t.execute("SELECT voice, grp FROM apart WHERE voice IN (?, ?)", keys)]}
            person_identity.observe_label(t, before, sentence=r)
            t.execute("UPDATE sentences SET speaker = ?, speaker_manual = 1 WHERE rowid = ?", (to, r["rowid"]))
            t.execute("UPDATE conversations SET participants = ? WHERE id = ?", (json.dumps(after, ensure_ascii=False), c["id"]))
            if frm != "我" and not speakers.ANON.fullmatch(frm):  # what it taught the people bank as frm (bank.py)
                before["enrolled"] = bank.forget(t, frm, [r["rowid"]])
            queue_summary({**c, "participants": after}, keep=True, reason="speaker")
        bank.sync(frm)
        if after != c["participants"]:
            T().speakers["at"] = 0.0
        learn = to != "我" and not re.fullmatch(r"S\d+", to) and state.get("embed")
        # One explicitly attributed sentence can still be evaluated by the enrollment quality checks.
        # Changing the person never removes the independent acoustic observation from storage.
        rows = [{**r, "conv": c["id"], "music": None}] if learn and db.seconds(r) >= bank.LEARN_MIN_S else []
        ws.note(f"对话 {c['start'][11:19]}：{r['start'][11:19]} 这一句 {frm} 改为 {to}", "state")
    await enroll_soon(to, rows, before["generation"])
    return {"speaker": to, "participants": after, "voiceprints": len(rows), "undo": keep_undo([before])}


async def name_voices(ms: list[dict], to: str, undo: str | None = None) -> dict:
    """Apply reviewed names as one undoable action, skipping stale labels."""
    generation = voiceprints.clear_generation()
    rows, befores, me = [], [], []
    for m in ms:
        if m["label"] == to:
            continue
        v = await voice_of_me(m["conv"], m["label"]) if to == "我" else None  # before the merge deletes it
        try:
            _, more, before = apply_rename(m["conv"], m["label"], to)
        except (InvalidRename, UnknownConversation) as e:  # the conversation changed since the page loaded
            log.warning("speaker name %s %s: %s", m["conv"], m["label"], e)
            continue
        rows += more
        befores.append(before)
        me.append(v)
    await enroll_soon(to, rows, generation)
    learnt = learn_me(to, me, befores, generation)
    first = T().undo.pop(undo, []) if undo is not None else []  # 一起改: its rename's undo goes into this one's
    return {"renamed": len(befores), **learnt, "undo": keep_undo(first + befores) if first or befores else None}


def split_voices(gid: str, g: dict, ms: list[dict]) -> dict:
    """Split a proper subset of the group and retain the original pins and labels for undo."""
    if not ms or len(ms) == len(g["members"]):
        raise InvalidRename("bad voices")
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
            befores.append({"pins": pins, "generation": voiceprints.clear_generation(t)})
            ms = out
    T().speakers["at"] = 0.0
    if g["name"]:
        bank.sync(g["name"])
        if g["name"] == "我":
            for m in ms:
                forget_me(voice=voice_key(m))
    ws.note(f"拆开「{g['name'] or gid}」：{len(ms)} 段对话的声音分出去了", "state")
    return {"moved": len(ms), "undo": keep_undo(befores)}
