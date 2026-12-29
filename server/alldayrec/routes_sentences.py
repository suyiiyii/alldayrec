"""One sentence, as a long press on its row offers: starred (收藏, the list on the 我的 page; a final row), reported
(上报问题; any row), or, in a closed conversation, its speaker fixed alone, which the answer's undo takes back like a
rename (POST /api/speakers/undo)."""
import datetime as dt
import json
from fastapi import APIRouter, HTTPException, Request

from alldayrec import db, people, person_identity, recognition_feedback
from alldayrec import time_protocol as tp
from alldayrec.core import find_conversation

router = APIRouter()


def sentence(sid: str, conv_id: str | None) -> tuple[dict, dict]:
    """The conversation and its row with this id, the row's rowid with it: its device's row, as two devices may cut a
    row in the same ms."""
    c = find_conversation(conv_id or "")
    if not c:
        raise HTTPException(404, "no such conversation")
    refs = db.sentence_refs(sid, c.get("device"), any_device=c.get("device") is None)
    members = {r["rowid"] for r in db.conversation_records(c)}
    matches = [r for r in refs if r["rowid"] in members]
    if not matches:
        raise HTTPException(404, "no such sentence")
    if len(matches) != 1:
        raise HTTPException(409, "ambiguous sentence id")
    return c, dict(matches[0])


@router.get("/api/stars")
async def stars():
    """The starred sentences as they read now (a rename shows), the newest star first, with their conversation's start
    and title (none while it goes on). ponytail: a star whose row a replay re-cut (another start, another id) drops out
    of the list."""
    return [dict(r) for r in db.conn().execute(
        # MATERIALIZED: conv_at once a star (inlined, each use of s.conv would run it again); conv: an old star's
        f"WITH s AS MATERIALIZED (SELECT id, at, device, start, COALESCE({db.conv_at('stars')}, conv) AS conv FROM stars)"
        " SELECT s.id, s.conv, s.at, s.device, x.start, x.end, x.speaker, x.text, c.start AS conv_start, json_extract(m.body, '$.title') AS title"
        " FROM s JOIN sentences x ON x.rowid = (SELECT min(v.rowid) FROM sentences v"
        " WHERE v.id = s.id AND v.source IS s.device AND (s.start IS NULL OR v.start = s.start))"
        " LEFT JOIN conversations c ON c.id = s.conv LEFT JOIN summaries m ON m.conversation = s.conv ORDER BY s.at DESC")]


@router.put("/api/sentences/{sid}/star")
async def star(sid: str, body: dict):
    """A final row of `device`, its conversation closed or still going on."""
    refs = db.sentence_refs(sid, body.get("device"))
    if not refs:
        raise HTTPException(404, "no such sentence")
    if len(refs) != 1:
        raise HTTPException(409, "ambiguous sentence id")
    r = refs[0]
    with db.tx() as t:
        existing = t.execute("SELECT device, start FROM stars WHERE id = ?", (r["id"],)).fetchone()
        if existing and (existing["device"], existing["start"]) != (r["source"], r["start"]):
            raise HTTPException(409, "ambiguous sentence id")
        t.execute("INSERT OR IGNORE INTO stars (id, at, device, start) VALUES (?, ?, ?, ?)",
                  (r["id"], dt.datetime.now().isoformat(timespec="seconds"), r["source"], r["start"]))
    return {"starred": True}


@router.delete("/api/sentences/{sid}/star")
async def unstar(sid: str):
    if not db.conn().execute("SELECT 1 FROM stars WHERE id = ?", (sid,)).fetchone():
        refs = db.sentence_refs(sid, any_device=True)
        if len(refs) > 1:
            raise HTTPException(409, "ambiguous sentence id")
        if refs:
            sid = refs[0]["id"]
    db.conn().execute("DELETE FROM stars WHERE id = ?", (sid,))
    return {"starred": False}


@router.post("/api/sentences/{sid}/report")
async def report(sid: str, body: dict, request: Request = None):
    """上报问题 on a row as the page showed it (a draft or the sentence being said too: the row is the client's), with the
    owner's note. Its conversation is found as it is read (db.conv_at), never the page's: a split may have just cut that
    one in two."""
    if request is not None and recognition_feedback.recipient(request) is not None:
        raise HTTPException(409, "review the submission first")
    row = body.get("row")
    if isinstance(row, dict):
        row = tp.convert(row, tp.storage)
    note, page, snap = body.get("note"), body.get("page"), db.snapshot(row)
    if not (isinstance(note, str) and 0 < len(note := note.strip()) <= 2000 and page in ("live", "conversation") and len(sid) <= 80 and snap):
        raise HTTPException(400, "bad report")
    with db.tx(durable=True) as t:
        rid = t.execute("INSERT INTO reports (at, note, page, sentence, device, start, row) VALUES (?, ?, ?, ?, ?, ?, ?)",
                        (dt.datetime.now().isoformat(timespec="seconds"), note, page, sid, snap.get("source"), snap["start"],
                         json.dumps(snap, ensure_ascii=False))).lastrowid
    return {"id": rid}


@router.get("/api/reports")
async def reports():
    """Every 上报问题, the newest first: the note, the page, the row as it read then (row), the closed conversation that
    holds its start (none: it goes on, then going, or its words made none)."""
    return db.reports()


@router.get("/api/recognition-feedback")
async def feedback_policy(request: Request):
    """Choose local storage or preview an optional text recipient's purpose, retention and one-use grant."""
    return await recognition_feedback.preview(request)


@router.post("/api/recognition-feedback")
async def send_feedback(request: Request, body: dict):
    """Send the approved note and optional single sentence. No recording or transcript identifier is accepted."""
    return await recognition_feedback.submit(request, body)


@router.post("/api/sentences/{sid}/speaker")
async def sentence_speaker(sid: str, body: dict):
    """This sentence was said by `to`. The only one of its label: the label renamed (apply_rename: its voice, pins and
    name hints go with it). Else the row alone, and the participants gain `to` when new. Every correction redoes the
    summary. A named person's voice is learnt from it after the answer (enroll); 我 and S<n> teach nothing here. A row
    heard as music (S?: always the row alone) given to someone is a voice: its music flag goes, the undo puts it back."""
    c, r = sentence(sid, body.get("conv"))
    try:
        return await people.rename_sentence(c, r, body.get("conv"), person_identity.assignment(body, "to"))
    except person_identity.Changed as exc:
        raise HTTPException(409, str(exc)) from exc
    except (people.UnknownConversation, person_identity.MissingPerson) as exc:
        raise HTTPException(404, str(exc)) from exc
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc
