"""Learn voice samples from a tenant's labelled speech, including the recorder's own voice."""
import datetime as dt
import itertools
import logging
import re
import secrets
import shutil

import anyio.to_thread
import numpy as np

from alldayrec import audio_window, bank, compute, db, selfvoice, sounds, summary, threads, voiceprints, ws
from alldayrec.bank import owner_bank, save_owner
from alldayrec.core import conversation_rows, find_conversation, owner_npz, state
from alldayrec.tenant import T

log = logging.getLogger("live")
ENROLL = 20
ME_MIN_S = 10.0  # minimum speech to learn an owner centroid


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


async def label_voice(c: dict, label: str, rs: list[dict]) -> dict | None:
    """A label's voices row in conversation c (voices_loop's), from its sentences rs: the mean voiceprint of up to 4 of
    >= 1.5 s, the longest, each capped at 15 s; one with music under it (BG_GATE) is not one of the 4, n and speech_s
    count it still. used: those it is made of. None: no sentence of it to hear here."""
    if not voiceprints.policy_allows_embed():
        return None
    generation = voiceprints.clear_generation()
    long = list(itertools.islice((r for r in sorted((r for r in rs if db.seconds(r) >= 1.5), key=db.seconds, reverse=True) if not sounds.under_music(r, "voices")), 4))
    es, ls, used = [], [], []
    for r in long:
        if not voiceprints.may_extract_at(r["start"]):
            continue
        try:
            x = await audio_window.cut(r["start"], min(r["end"], (dt.datetime.fromisoformat(r["start"]) + dt.timedelta(seconds=15)).isoformat()), "pcm", r.get("source"))
        except audio_window.Unavailable:
            continue
        if generation != voiceprints.clear_generation() or not voiceprints.policy_allows_embed():
            return None
        try:
            es.append(await anyio.to_thread.run_sync(state["embed"], x, limiter=threads.INFER))
        except compute.InferDegraded:
            break
        used.append(r)
        if (lv := selfvoice.level(x)) is not None:
            ls.append(lv)
    if not es or generation != voiceprints.clear_generation() or not voiceprints.policy_allows_embed():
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
    if not voiceprints.policy_allows_others():
        return None
    r = db.conn().execute("SELECT e,speech_s,used,coalesce(first_sample_ms,clip_start) AS sample_at FROM voices WHERE conv=? AND label=? AND e IS NOT NULL",
                          (conv, label)).fetchone()
    if not r or not voiceprints.may_extract_at(r["sample_at"], r["used"]) or (sounds.gating() and not sounds.verified(r["used"])):
        return None
    return db.vec(r["e"]), r["speech_s"] or 0.0


async def voice_of_me(conv: str, label: str) -> tuple[np.ndarray, float] | None:
    """voice_of, for learn_me: a voice voice_of holds back (BG_GATE) made again here from the label's sentences, those
    with music under them left out (label_voice; not stored); None as voice_of when the label has no voice at all."""
    if not voiceprints.policy_allows_vault():
        return None
    if not voiceprints.policy_allows_others():
        # A user can identify their own turn without granting access to a mixed-speaker bank.
        c = find_conversation(conv)
        v = c and await label_voice(c, label, [r for r in conversation_rows(c)
                                                if r.get("speaker") == label and not r.get("music")])
        return (v["e"], v["speech_s"]) if v else None
    if (v := voice_of(conv, label)) or not sounds.gating() or not db.conn().execute(
            "SELECT 1 FROM voices WHERE conv = ? AND label = ? AND e IS NOT NULL", (conv, label)).fetchone():
        return v
    c = find_conversation(conv)
    v = c and await label_voice(c, label, [r for r in conversation_rows(c) if r.get("speaker") == label and not r.get("music")])
    return (v["e"], v["speech_s"]) if v else None


def learn_me(to: str, vs: list[tuple[np.ndarray, float] | None], befores: list[dict], generation: int | None = None) -> dict:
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
    with db.tx() as t:
        if generation is not None and generation != voiceprints.clear_generation(t):
            return {"learned": False}
        # Do not mix a new label into a different, independently undoable click.
        represented = {row["source_conv_id"] for row in voiceprints.list_vault("owner")}
        pairs = [(v, b["conv"]) for v, b in zip(vs, befores)
                 if v and b["conv"] not in represented
                 and not voiceprints.is_ignored_voice(b["conv"], b.get("from"), v[0])]
        vs, convs = [v for v, _ in pairs], [c for _, c in pairs]
        s = sum(x for _, x in vs)
        if s < ME_MIN_S:
            return {"learned": False}
        bank = owner_bank()
        if not voiceprints.policy_allows_vault():
            return {"learned": False}
        if bank and owner_npz().is_file() and not owner_npz().is_symlink():
            shutil.copyfile(owner_npz(), owner_npz().with_name(owner_npz().name + ".prev"))
        k = befores[0]["me"] = f"me-{secrets.token_hex(4)}"
        centroid = selfvoice.unit(sum(x * selfvoice.unit(e) for e, x in vs)).astype(np.float32)
        save_owner({**bank, k: centroid})
        db.put_kv("me_centroids", {**(db.kv("me_centroids") or {}), k: [f"{c}|我" for c in convs]})
        for (e, dur), conv_id in zip(vs, convs):
            voiceprints.upsert_vote(t, name="我", role="owner", embedding=e, source_conv_id=conv_id, quality_score=min(1.0, dur / 15.0))
    ws.note(f"「我」的声音：多记住了一种（{round(s)} 秒），从下一段对话起认出", "state")
    return {"learned": True}


def forget_me(key: str | None = None, voice: str | None = None):
    """Centroids 「这是我」 added to 我's voiceprint taken out again: `key` (its undo), and those left without a voice
    once `voice` (conv|我, 不是他) leaves their list. No centroid left: no npz, nobody is 我."""
    with db.tx() as t:
        if not voiceprints.policy_allows_vault():
            return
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
        if not gone and orig == m:
            return
        bank = owner_bank()
        # A legacy aggregate cannot be split. Remove it when any of its sources is withdrawn.
        changed = gone | {k for k in orig if orig[k] != m[k]}
        voiceprints.drop_migrated_owner(t, changed)
        kept = {k: vs for k, vs in m.items() if k not in gone}
        db.put_kv("me_centroids", kept, t)
        removed_convs.difference_update(x.split("|", 1)[0] for vs in kept.values() for x in vs)
        if removed_convs:
            ph = ",".join("?" * len(removed_convs))
            t.execute(f"DELETE FROM voiceprint_vault WHERE role = 'owner' AND source_conv_id IN ({ph})",
                      sorted(removed_convs))
        # Keep hand-imported keys, but never reuse a partial or pre-rebuild centroid.
        rebuilt, mapping = voiceprints.owner_centroids(voiceprints.list_vault("owner"))
        for k in list(bank):
            if k in gone or k.startswith("vault-") or (k in orig and orig[k] != mapping.get(k)):
                bank.pop(k)
        db.put_kv("me_centroids", mapping, t)
        for name, vector in rebuilt.items():
            bank.setdefault(name, vector)
        save_owner(bank)
        if not T().owner and (st := db.kv("selfvoice", t)) and "confirmed" in st:
            st.pop("confirmed")
            db.put_kv("selfvoice", st, t)
        owner_npz().with_name(owner_npz().name + ".prev").unlink(missing_ok=True)
        for dia in T().dias:
            dia.set_bank(T().owner or {})


async def enroll_soon(to: str, rows: list[dict], generation: int | None = None):
    """rows (apply_rename's) teach the diarist to's voice in the tenant's tasks, one after another, after the rename's
    answer: a group of 10 conversations took 40 s, and the page waited on all of it (10-24). Without the tenant's tasks
    (a test) here and now."""
    if rows:
        if generation is None:
            generation = voiceprints.clear_generation()
        if T().tg:
            T().tg.start_soon(enroll, to, rows, generation, name=f"enroll:{to}")
        else:
            await enroll(to, rows, generation)


async def enroll(to: str, rows: list[dict], generation: int | None = None):
    """Each row's voiceprint (from the recording, when still here) into to's in the people bank and the diarists: those
    bank.pick keeps (alike within their label, not what 我 could have said, at most CAP a click), recorded each in
    the ledger (bank.learn) so that an undo or 不是 takes them back out; a row heard as music (music.py), or with music
    under it (sounds.under_music, BG_GATE), teaches nothing. A failure is logged: it must not end the tenant's tasks
    beside it."""
    try:
        if not voiceprints.policy_allows_others():
            return
        if generation is None:
            generation = voiceprints.clear_generation()
        elif generation != voiceprints.clear_generation():
            return
        labels, bg = {}, 0  # conv: [(row, voiceprint)]; rows of one rename are one conversation's label
        for r in rows:
            if r.get("music") or r.get("dictation") or not voiceprints.may_extract_at(r["start"]):
                continue
            if sounds.under_music(r, "enroll"):
                bg += 1
                continue
            try:
                x = await audio_window.cut(r["start"], min(r["end"], (dt.datetime.fromisoformat(r["start"]) + dt.timedelta(seconds=15)).isoformat()), "pcm", r.get("source"))
            except audio_window.Unavailable:  # history conversations have no recording here
                continue
            if not voiceprints.policy_allows_others() or generation != voiceprints.clear_generation():
                return
            try:
                labels.setdefault(r.get("conv"), []).append((r, await anyio.to_thread.run_sync(state["embed"], x, limiter=threads.INFER)))
            except compute.InferDegraded:
                break
        if not labels and bg:
            ws.note(f"{to}：记住了 0 句的声纹，{bg} 句有背景音乐没用上", "state")
        if labels:
            ls = list(labels.items())
            had = db.people().get(to)
            keep = bank.pick([[e for _, e in l] for _, l in ls], had and had[1], bank.current_owner().values())
            with db.tx() as t:
                if generation != voiceprints.clear_generation(t) or not voiceprints.policy_allows_others():
                    return
                n = sum(bank.learn(t, to, conv, [l[j] for i2, j in keep if i2 == i]) for i, (conv, l) in enumerate(ls))
            bank.sync(to)
            ws.note(f"{to}：记住了 {n} 句的声纹" + (f"，{k} 句没用上" if (k := sum(map(len, labels.values())) - n) else "")
                    + (f"，{bg} 句有背景音乐没用上" if bg else ""), "state")
    except Exception:
        log.exception("enroll %s", to)
