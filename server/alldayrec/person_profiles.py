"""Read a tenant's person history and refresh evidence-backed profiles on request or after a summary."""
import datetime as dt
import json

import anyio.to_thread

from alldayrec import memory_writes
from alldayrec import model_client
from alldayrec import db, profiles, speakers, summary, tenant, threads
from alldayrec.core import all_conversations, conversation_rows, find_conversation
from alldayrec.people import evidence_enabled
from alldayrec.tenant import T


class NoConversations(LookupError):
    """None of this tenant's conversations include the requested name."""


class AnonymousSpeaker(ValueError):
    """An anonymous label cannot identify a person across conversations."""


class ProfileChanged(ValueError):
    """Attribution changed during generation."""


class NoProfileEvidence(ValueError):
    """There are no eligible quotes to support a profile."""


def latest_speech(name: str, convs: list[dict], through: str = "") -> list[dict]:
    """One direct quote per conversation. A summary mentioning the person is not a turn."""
    result = []
    for c in sorted(convs, key=lambda c: c["end"], reverse=True):
        if through and c["start"][:10] > through:
            continue
        if len(result) >= 5 and c["end"] <= result[4]["at"]:
            break
        spans = summary.not_live(c.get("summary"))
        for r in reversed(db.conversation_records(c)):
            if (r["speaker"] != name or not r["text"]
                    or (through and r["start"][:10] > through)):
                continue
            if not summary.in_media(r, spans):
                result.append({"conv": c["id"], "at": r["start"], "quote": r["text"][:100]})
                result.sort(key=lambda x: x["at"], reverse=True)
                break
    return result[:5]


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
        raise NoConversations("no conversation with this name")
    theirs = [row for _, group, row in picked.values() if group == "theirs"]
    mine = [row for _, group, row in picked.values() if group == "mine"]
    top = lambda d, n: sorted(d, key=lambda k: -d[k])[:n]
    pf = db.profile(name)
    if pf:
        if T().persona_v2 or "used" in pf:
            if not await anyio.to_thread.run_sync(profile_stands, pf, limiter=threads.DB):
                pf = None  # made from labels or words since changed (or by v1)
        elif not legacy_profile_stands(pf):
            pf = None
    if pf and "used" in pf:
        # A later merge can reveal that older evidence came from a single meeting.
        pf = {**pf, "facts": [f for f in pf.get("facts") or []
                              if f.get("kind") != "trait" or profiles.trait_stands(f.get("src") or [], member_map)]}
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
    for r in db.conn().execute(f"SELECT start, source, id FROM sentences WHERE ({' OR '.join('instr(text, ?)' for _ in terms)}) "
                               "AND coalesce(speaker, '') != ? ORDER BY start DESC", (*terms, name)):
        c = db.conn().execute("SELECT c.id, s.body FROM conversations c LEFT JOIN summaries s ON s.conversation = c.id WHERE c.start <= ? "
                              "AND c.end >= ? AND (c.device IS NULL OR c.device IS ?) ORDER BY c.start DESC, c.rowid DESC LIMIT 1", (r[0], r[0], r[1])).fetchone()
        if not c or per.get(c[0], 0) >= per_conv:
            continue
        per[c[0]] = per.get(c[0], 0) + 1
        t = dt.datetime.fromisoformat(r[0])
        near = db.sentences((t - dt.timedelta(minutes=1)).isoformat(), (t + dt.timedelta(minutes=1)).isoformat(), source=r[1])
        i = next((k for k, x in enumerate(near) if x["start"] == r[0] and x["id"] == r[2]), 0)
        out.append({"conv": c[0], "title": (json.loads(c[1]) if c[1] else {}).get("title"), "at": r[0],
                    "rows": [x for x in near[max(0, i - 2):i + 3] if x.get("text")]})
        if len(out) == limit:
            break
    return out


def _assignment_version(name: str) -> int:
    if name == "我":
        return db.kv("self_assignment_version") or 0
    row = db.conn().execute("SELECT assignment_version FROM contacts WHERE name=?", (name,)).fetchone()
    return row[0] if row else 0


def legacy_profile_stands(pf: dict) -> bool:
    """V1 profiles predate sentence hashes. Keep old profiles until a speaker correction."""
    return _assignment_version(pf.get("name", "")) == pf.get("assignment_version", 0)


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
        raise NoConversations("no conversation with this name")
    ms = [] if name == "我" else mentions(name)  # 我 is in nearly every row
    for m in ms:
        c = find_conversation(m["conv"])
        m.update(summary=db.summary(c["id"]), conv_rows=conversation_rows(c))
    return *profiles.evidence_v2(name, convs, ms, conversation_rows, db.active_episode_member_map()), convs[0]["start"]


async def make_profile(name: str, auto: bool = False) -> dict:
    """The person's profile from their 40 latest conversations, their todos and mine to them, and 30 mentions.
    persona_v2: from what they said themselves in the 40 latest conversations that can tell (profiles.evidence_v2),
    only of a named person, and no call when none can; auto (a refresh after a summary): none either when the model
    would be asked just what it was last time, the stored one kept up to the conversations as they are now."""
    version = _assignment_version(name)
    if T().persona_v2:
        if speakers.ANON.fullmatch(name):  # an unnamed voice: nobody the owner named or confirmed
            raise AnonymousSpeaker("[not_named] 只给命名过的人写档案")
        text, ev, made, upto = await anyio.to_thread.run_sync(profile_inputs, name, limiter=threads.DB)
        if not any(e["kind"] == "self" for e in ev.values()):  # hearsay alone makes no profile
            raise NoProfileEvidence(f"[no_evidence] 还没有 {name} 自己说的、能当证据的原句")
        pf = db.profile(name)
        if auto and pf and pf.get("input") == profiles.key(text, ev):
            pf.update(upto=upto, used=made["used"], skipped=made["skipped"])
        else:
            pf = await profiles.profile_v2(name, text, ev, made, upto)
        await tenant.wait_processing()
        with db.tx() as t:
            if not model_client.input_current() or version != _assignment_version(name):
                raise ProfileChanged("[speakers_changed] speaker attribution changed")
            memory_writes.put_profile(pf, t)
        return pf
    p = await person(name)
    ms = await anyio.to_thread.run_sync(mentions, name, limiter=threads.DB)
    pf = await profiles.profile(name, p["conversations"][:40], (p["theirs"] + p["mine"])[:30], ms)
    pf["assignment_version"] = version
    await tenant.wait_processing()
    with db.tx() as t:
        if not model_client.input_current() or not legacy_profile_stands(pf):
            raise ProfileChanged("[speakers_changed] speaker attribution changed")
        memory_writes.put_profile(pf, t)
    return pf
