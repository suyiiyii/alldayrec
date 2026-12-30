"""HTTP endpoints for speaker review, corrections, aliases, profiles and voice clips."""
import datetime as dt
import hashlib
import itertools
import json
import logging
import os
import re

import anyio.to_thread
import numpy as np
from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import FileResponse, Response

from alldayrec import audio, bank, db, gain, hints, people, person_identity, person_profiles, selfvoice, speakers, summary, threads
from alldayrec import auth, person_candidates, voiceprints
from alldayrec.core import all_conversations, conversation_rows, find_conversation
from alldayrec.people import canonical_voice_key, evidence_enabled, name_check, speaker_groups, voice_key
from alldayrec.person_profiles import latest_speech
from alldayrec import tenant
from alldayrec.tenant import T
from alldayrec.voice_learning import enroll_soon, voice_of

log = logging.getLogger("live")
router = APIRouter()


@router.get("/api/names")
async def names():
    """Names already in use, most conversations first: suggestions for a rename."""
    return list(db.names())


def _assignment(body: dict, key: str) -> str:
    try:
        return person_identity.assignment(body, key)
    except person_identity.MissingPerson as exc:
        raise HTTPException(404, str(exc)) from exc
    except person_identity.Changed as exc:
        raise HTTPException(409, str(exc)) from exc
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc


@router.post("/api/conversation/{conv_id}/rename")
async def rename(conv_id: str, body: dict):
    """One label renamed; with a name the conversation has already, a merge; to 我, its voice learnt too (learn_me).
    The answer's undo takes it back (POST /api/speakers/undo); its also, the label's voice in earlier conversations
    still unnamed (earlier) for 一起改 (POST /api/speakers/name with them). With check, a name typed in: nothing renamed
    and {check} when there is a person it may be already (name_check)."""
    frm, to = body.get("from", ""), _assignment(body, "to")
    try:
        return await people.rename_label(conv_id, frm, to, check=bool(body.get("check")))
    except people.UnknownConversation as exc:
        raise HTTPException(404, str(exc)) from exc
    except people.InvalidRename as exc:
        raise HTTPException(400, str(exc)) from exc


@router.post("/api/speakers/undo")
async def speaker_undo(body: dict):
    """Takes back a rename, merge or 拆开 by the undo id its answer gave: the rows, the participants, the voices, pins
    and name hints as they were, the summaries redone, what the renamed sentences taught the people bank (the ledger,
    bank.py) both ways, the centroid a 「这是我」 added to 我's voiceprint dropped. 409 when the id is unknown (taken back
    already, too old, the server restarted) or a conversation changed since."""
    try:
        return people.undo_changes(body.get("undo"))
    except people.UndoUnavailable as exc:
        raise HTTPException(409, str(exc)) from exc


# cosine (device-centred) to offer merging two labels of one conversation: in the history's named voices 0.4 % of
# two people's pairs reach 0.45, and 36 % of one person's (10-05)
MERGE_SUGGEST = float(os.environ.get("MERGE_SUGGEST", "0.45"))


def _reviewed(item, name):
    """Re-anchor a direct name clue and identify every current line the user would change."""
    c = db.conversation(item["conv"])
    label = item["label"]
    if not c or c["id"] != item["conv"] or label not in c["participants"] or name in c["participants"]:
        return None
    rows = conversation_rows(c)
    s = db.summary(c["id"]) or {}
    excluded = summary.not_live(s) + (s.get("ai_spans") or [])
    requests = {a["at"] for a in s.get("ai_requests") or [] if a.get("at")}
    request = {"who": label, "name": name, "kind": item["kind"], "at": item["at"][11:19]}
    if not any(h["at"] == item["at"] and h["quote"] == item["quote"] for h in hints.check({"names": [request]}, rows)):
        return None
    if not any(x["who"] == label and x["name"] == name and x.get("kind") == item["kind"] and
               x["at"] == item["at"] and x.get("quote") == item["quote"]
               for x in hints.shown(db.name_hints(c["id"]).get(c["id"]), s)):
        return None
    # Never let media, dictation or a name merely mentioned near a turn stand in for a speaker.
    affected = []
    for r in rows:
        if r["start"] == item["at"] or r.get("speaker") == label:
            if summary.in_media(r, excluded) or r["start"] in requests or r.get("dictation"):
                return None
            affected.append([r.get(k) for k in ("id", "source", "start", "end", "speaker", "text")])
    return c, affected


def _dismissal(name, pair):
    return "dismissed-pair:" + hashlib.sha256(json.dumps([name, pair]).encode()).hexdigest()


def _proposal(name, pair, directory, generation, cache):
    keys = [voice_key(r) for r in pair]
    if any(k in directory.apart for k in (tuple(keys), tuple(reversed(keys)))):
        return None
    vectors = []
    for row in pair:
        key = voice_key(row)
        if key not in cache:
            v = voice_of(row["conv"], row["label"])
            cache[key] = selfvoice.unit(v[0]) if v else None
        if cache[key] is None:
            return None
        vectors.append(cache[key])
    u, v = vectors
    if u.shape != v.shape or not u @ v >= 0.70:
        return None
    # Honour prior dismissals even though the new review token binds more than the two vectors.
    legacy = hashlib.sha256(json.dumps([name, pair]).encode() + u.tobytes() + v.tobytes()).hexdigest()
    if db.kv(_dismissal(name, pair)) or db.kv("dismissed-pair:" + legacy):
        return None
    reviewed = [_reviewed(r, name) for r in pair]
    if not all(reviewed):
        return None
    a, b = (r[0] for r in reviewed)
    if max(a["start"], b["start"]) < min(a["end"], b["end"]):
        return None  # two devices at the same event, even if the clues straddle midnight
    present = set(a["participants"] + b["participants"])
    choices, reserved = directory.choices(name, pair, vectors, present)
    if reserved and not choices:
        return None
    # A stale tab must not attach newly arrived lines, a renamed person or a new group of homonyms.
    selected = [directory.people[x["person_id"]] for x in choices]
    state = [generation, legacy, [x[1] for x in reviewed], choices, selected]
    token = hashlib.sha256(json.dumps(state, sort_keys=True).encode()).hexdigest()
    return {"name": name, "pair": pair, "id": token, **({"candidates": choices} if choices else {})}


def name_evidence(identities=None) -> list[dict]:
    """One cross-day pair per name clue. Reading suggestions never learns a name or reference vector."""
    if not voiceprints.policy_allows_others():
        return []
    generation = voiceprints.clear_generation()
    directory = person_candidates.Directory(identities)
    pool, cache = {}, {}
    for cid, h in db.name_hints().items():
        if not h.get("names"):
            continue
        for x in hints.shown(h, db.summary(cid)):
            name, label = x["name"], x["who"]
            if not (isinstance(name, str) and 2 <= len(name) <= 20 and name.strip() == name and name.isprintable()):
                continue
            if (name in hints.NOT_NAMES or any(ch in name for ch in "|/") or speakers.ANON.fullmatch(name)
                    or not isinstance(label, str) or not re.fullmatch(r"S[0-9]+", label)):
                continue
            if not hints.direct(x.get("kind"), name, x.get("quote")):
                continue
            rec = {"conv": cid, "label": label, "kind": x["kind"], "at": x["at"], "quote": x["quote"]}
            pool.setdefault(name, []).append(rec)
    out = []
    for name, options in pool.items():
        options.sort(key=lambda e: e["at"], reverse=True)
        for a, b in itertools.combinations(options, 2):
            if a["conv"] == b["conv"] or a["at"][:10] == b["at"][:10]:
                continue
            if db.kv(_dismissal(name, [a, b])):
                break
            if suggestion := _proposal(name, [a, b], directory, generation, cache):
                out.append(suggestion)
                break
    if generation != voiceprints.clear_generation() or not voiceprints.policy_allows_others():
        return []
    return sorted(out, key=lambda e: e["pair"][0]["at"], reverse=True)


async def _review_access(request: Request, response: Response):
    auth = request.scope.get("auth")
    if request.scope.get("auth_public") or request.scope.get("mcp_link_id"):
        raise HTTPException(403, "tenant access required")
    if auth is not None and auth.scopes is not None and "*" not in auth.scopes:
        if request.method != "GET" or "read" not in auth.scopes:
            raise HTTPException(403, "insufficient access")
    response.headers["Cache-Control"] = "no-store"


@router.post("/api/speakers/evidence", dependencies=[Depends(_review_access)])
async def decide_evidence(body: dict):
    """Accept only the two voices actually reviewed, while the same evidence is still available."""
    if not evidence_enabled():
        raise HTTPException(404)
    if body.get("action") not in ("dismiss", "confirm"):
        raise HTTPException(400, "bad action")
    if not voiceprints.policy_allows_others():
        raise HTTPException(403, "[voiceprints_blocked] Voice review is unavailable")
    pairs = await anyio.to_thread.run_sync(name_evidence, limiter=threads.DB)
    current = next((p for p in pairs if p["id"] == body.get("id")), None)
    changed = HTTPException(409, "[speakers_changed] 说话人分组已经变了，刷新页面再试")
    if not current:
        raise changed
    clue, pair = current["name"], current["pair"]
    with db.tx(durable=True):
        if not voiceprints.policy_allows_others():
            raise HTTPException(403, "[voiceprints_blocked] Voice review is unavailable")
        generation = voiceprints.clear_generation()
        if _proposal(clue, pair, person_candidates.Directory(), generation, {}) != current:
            raise changed
        if body["action"] == "dismiss":
            db.put_kv(_dismissal(clue, pair), True)
            return {"renamed": 0}
        if current.get("candidates"):
            pid = body.get("person_id")
            if not any(pid == option["person_id"] for option in current["candidates"]):
                raise changed
            name = _assignment({"person_id": pid}, "name")
        else:
            if "person_id" in body or name_check([(r["conv"], r["label"]) for r in pair], clue):
                raise changed
            name = _assignment({"name": clue, "hint": True}, "name")
        check_name(name)
        # Apply both or neither. Network and inference work stays outside the transaction.
        try:
            renamed = [people.apply_rename(r["conv"], r["label"], name) for r in pair]
        except (people.InvalidRename, people.UnknownConversation) as exc:
            raise changed from exc
    await enroll_soon(name, [row for _, rows, _ in renamed for row in rows], generation)
    return {"renamed": len(renamed), "undo": people.keep_undo([before for _, _, before in renamed])}


@router.get("/api/speakers", dependencies=[Depends(_review_access)])
async def speaker_list(others: bool = False):
    """The speakers page's cards of people (named, or OTHERS_MIN_S of speech over OTHERS_MIN_CONVS conversations) and
    how many other voices there are; ?others=1 the cards of those. Cards as the page shows them (the home uplink is slow:
    whole groups were 706 KB on one instance); GET /api/speakers/{id} has a group whole, its member voices with it."""
    gs = await anyio.to_thread.run_sync(speaker_groups, limiter=threads.DB)
    extra = {} if others else {"identities": person_identity.directory()}
    if not others and evidence_enabled():
        extra["evidence"] = await anyio.to_thread.run_sync(name_evidence, extra["identities"], limiter=threads.DB)
    if not voiceprints.policy_allows_others():
        gs = []
        extra.pop("evidence", None)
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
    to = _assignment(body, "name")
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
    return await people.name_voices(ms, to, body.get("undo") if vs else None)


@router.post("/api/speakers/detach")
async def speaker_detach(body: dict):
    """A voice that is not this speaker: a named one goes back to a fresh S<n> of its conversation; either way it is
    kept apart from the group from now on. Out of 我, the centroid a 「这是我」 learnt from it alone goes too."""
    try:
        return people.detach_voice(body["conv"], body["label"], body["group"])
    except people.UnknownConversation as exc:
        raise HTTPException(404, str(exc)) from exc
    except people.InvalidRename as exc:
        raise HTTPException(400, str(exc)) from exc


@router.post("/api/speakers/{gid}/split")
async def speaker_split(gid: str, body: dict):
    """拆开: the voices of a card a request picks (chosen: a half from the two-half test) out of it into a card of
    their own, in one transaction, with an undo. A named card's go back to a fresh S<n> each (what they taught the
    people bank going with them), kept apart from the name; an unnamed card's half without the card's leader (its id:
    pins are against it) is kept apart from it."""
    g = await anyio.to_thread.run_sync(find_group, gid, limiter=threads.DB)
    ms = chosen(g, body)
    try:
        return people.split_voices(gid, g, ms)
    except people.UnknownConversation as exc:
        raise HTTPException(404, str(exc)) from exc
    except people.InvalidRename as exc:
        raise HTTPException(400, str(exc)) from exc


def label_suggestions(c: dict, groups: list[dict], vec: dict, hs: dict | None, al: dict[str, str]) -> dict:
    """What the page offers for one conversation's labels, each applied only by a click (a rename): names it was called
    here (hints.py; a named label called by another name offers that name as an alias), two labels to merge (voices
    alike, or both called the same), and per unnamed label the named speaker its voice is near and the names its
    voice was called in other conversations."""
    cid, rows = c["id"], conversation_rows(c)
    permitted = voiceprints.policy_allows_others()
    if not permitted:
        groups, vec = [], {}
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
        "SELECT label, clip, clip_start, clip_end FROM voices WHERE conv = ? AND e IS NOT NULL", (cid,))} if permitted else {}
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
    try:
        profile = await person_profiles.person(name)
        return {**profile, "identity": person_identity.get_by_name(name)}
    except person_profiles.NoConversations as exc:
        raise HTTPException(404, str(exc)) from exc


@router.post("/api/person/{name}/profile", dependencies=[Depends(tenant.processing_request)])
async def person_profile(name: str):
    """Made (or made again) now: one chat call, some seconds."""
    try:
        return await person_profiles.make_profile(name)
    except person_profiles.NoConversations as exc:
        raise HTTPException(404, str(exc)) from exc
    except person_profiles.AnonymousSpeaker as exc:
        raise HTTPException(400, str(exc)) from exc
    except person_profiles.ProfileChanged as exc:
        raise HTTPException(409, str(exc)) from exc
    except person_profiles.NoProfileEvidence as exc:
        raise HTTPException(422, str(exc)) from exc
    except HTTPException:
        raise
    except Exception as e:  # the model: HTTP errors, a reply that is not JSON
        log.warning("profile generation failed: %r", e)
        raise HTTPException(502, auth.provider_error("[llm_failed] 生成失败", e))


@router.get("/api/voice-clip/{name}")
async def voice_clip(name: str):
    """A history voice's sample: as stored, or, when its device has a non-zero offset anywhere in the clip (gain.py),
    decoded with it, each sample at its own time's, as WAV (X-Gain-Db: its first sample's). A clip of no time
    (clip_start NULL: the history generator wrote none) takes gain.only_db, its device's one offset for all time; else
    (several, or the first from after 0) it is served as stored, logged and counted (lr_gain_untimed_clips_total).
    Revalidated each time (no-cache): an offset set later must not meet a cached copy."""
    if not voiceprints.policy_allows_others():
        raise HTTPException(403, "[voiceprints_blocked] Voice review is unavailable")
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
