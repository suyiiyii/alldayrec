"""A person has a stable contact id. Display names may repeat and old voice keys stay valid.

A merge is a link between two roots, never a rewrite of transcripts or voice evidence.
Removing that exact link restores the member's whole subtree, including after restart.
"""
import datetime as dt
import itertools
import json
import sqlite3

from alldayrec import db


class MissingPerson(LookupError):
    """No such id in this tenant."""


class Changed(ValueError):
    """The group or assignment target changed while it was being reviewed."""


def _time() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def _record(c: sqlite3.Connection, person_id: str | None, action: str, other_id: str | None = None, **details) -> int:
    return c.execute(
        "INSERT INTO person_feedback(person_id,action,other_id,at,details) VALUES (?,?,?,?,?)",
        (person_id, action, other_id, _time(), json.dumps(details, ensure_ascii=False)),
    ).lastrowid


def observe_label(c: sqlite3.Connection, before: dict, *, sentence: dict | None = None, undo: bool = False) -> None:
    """Called in the correction transaction. Retain identifiers and labels, not text or samples."""
    old, new = (db.ensure_contact(c, before[k]) for k in ("from", "to"))
    # V1 profiles use the whole conversation summary. A correction may also invalidate
    # its description of a co-speaker, even when both labels being corrected are anonymous.
    names = [*before["participants"], before["from"], before["to"]]
    c.execute("UPDATE contacts SET assignment_version=assignment_version+1 "
              "WHERE name IN (SELECT value FROM json_each(?))", (json.dumps(names),))
    if "我" in names:
        db.bump_kv("self_assignment_version", c)
    details = {"conversation": before["conv"], "from_label": before["from"], "to_label": before["to"]}
    if sentence is not None:
        details.update(sentence=sentence["id"], start=sentence["start"], device=sentence.get("source"))
    if undo:
        details["reverses"] = before.get("feedback_id")
    event = _record(c, new or old, "undo" if undo else "assign", old if new else None, **details)
    if not undo:
        before["feedback_id"] = event


def directory() -> list[dict]:
    """Resolve all roots from one consistent snapshot without changing recorded identities."""
    rows = [dict(r) for r in db.conn().execute(
        "SELECT c.id,c.name,COALESCE(c.display_name,c.name) display_name,c.nickname,c.role,l.parent_id,l.feedback_id "
        "FROM contacts c LEFT JOIN person_links l ON c.id=l.member_id ORDER BY c.name"
    )]
    parents = {r["id"]: r["parent_id"] for r in rows if r["parent_id"]}
    roots = {}
    for r in rows:
        pid = r["id"]
        path = set()
        while pid in parents and pid not in roots:
            if pid in path:
                raise sqlite3.IntegrityError("cycle in person links")
            path.add(pid)
            pid = parents[pid]
        r["root_id"] = roots.get(pid, pid)
        roots.update(dict.fromkeys(path, r["root_id"]))
    return rows


def get_by_name(name: str) -> dict | None:
    """A historical transcript names one unambiguous key, even after a merge."""
    return next((p for p in directory() if p["name"] == name), None)


def _find(rows: list[dict], pid: str) -> dict:
    for row in rows:
        if row["id"] == pid:
            return row
    raise MissingPerson("no such person")


def _group(rows: list[dict], pid: str) -> list[dict]:
    root = _find(rows, pid)["root_id"]
    return [r for r in rows if r["root_id"] == root]


def member_ids(person_id: str) -> list[str]:
    return [r["id"] for r in _group(directory(), person_id)]


def detail(person_id: str) -> dict:
    """Keep links and event history available from any original id; count joint appearances once."""
    rows = directory()
    members = _group(rows, person_id)
    ids = json.dumps([p["id"] for p in members])
    names = json.dumps([p["name"] for p in members])
    feedback = [{**dict(r), "details": json.loads(r["details"])} for r in db.conn().execute(
        "SELECT * FROM person_feedback WHERE person_id IN (SELECT value FROM json_each(?)) "
        "OR other_id IN (SELECT value FROM json_each(?)) ORDER BY id DESC LIMIT 50", (ids, ids)
    )]
    conversations = [dict(r) for r in db.conn().execute(
        "SELECT id,start,end FROM conversations WHERE EXISTS (SELECT 1 FROM json_each(participants) "
        "WHERE value IN (SELECT value FROM json_each(?))) ORDER BY start DESC, id", (names,)
    )]
    return {**_find(rows, person_id), "members": members, "feedback": feedback, "conversations": conversations}


def _validate(fields: dict) -> dict:
    allowed = {"display_name": 20, "nickname": 40, "role": 80}
    if not fields or not fields.keys() <= allowed.keys():
        raise ValueError("invalid fields")
    cleaned = {}
    for k, value in fields.items():
        if not isinstance(value, str) or not value.isprintable() or len(value.strip()) > allowed[k]:
            raise ValueError("invalid " + k)
        cleaned[k] = value.strip()
    label = cleaned.get("display_name")
    if label is not None and (not label or label == "我" or db._ANON_SPEAKER_RE.fullmatch(label) or any(ch in label for ch in "|/")):
        raise ValueError("invalid display_name")
    return cleaned


def create(**fields) -> dict:
    values = _validate(fields)
    if not (display := values.get("display_name")):
        raise ValueError("missing display_name")
    with db.tx(durable=True) as c:
        taken = {r[0] for r in c.execute("SELECT name FROM contacts UNION SELECT alias FROM aliases")}
        key = display
        for i in itertools.count(2):
            if key not in taken:
                break
            suffix = f" #{i}"
            key = display[:20 - len(suffix)] + suffix
        pid = db.ensure_contact(c, key)
        c.execute("UPDATE contacts SET display_name=?,nickname=?,role=? WHERE id=?",
                  (display, values.get("nickname", ""), values.get("role", ""), pid))
        _record(c, pid, "create", name=key, **values)
        return _find(directory(), pid)


def edit(person_id: str, **fields) -> dict:
    values = _validate(fields)
    with db.tx(durable=True) as c:
        old = _find(directory(), person_id)
        new = {**old, **values}
        if old != new:
            c.execute("UPDATE contacts SET display_name=?,nickname=?,role=?,updated_at=? WHERE id=?",
                      (new["display_name"], new["nickname"], new["role"], _time(), person_id))
            _record(c, person_id, "edit", before={k: old[k] for k in values}, after=values)
        return new


def merge(person_id: str, target_id: str, reason: str = "") -> dict:
    with db.tx(durable=True) as c:
        rows = directory()
        member, parent = _find(rows, person_id), _find(rows, target_id)
        if member["parent_id"] or parent["parent_id"] or person_id == target_id:
            raise Changed("choose two distinct current roots")
        event = _record(c, person_id, "merge", target_id, reason=reason, member=member["name"], parent=parent["name"])
        c.execute("INSERT INTO person_links(member_id,parent_id,feedback_id) VALUES (?,?,?)", (person_id, target_id, event))
        return _find(directory(), person_id)


def split(person_id: str, feedback_id: int) -> dict:
    with db.tx(durable=True) as c:
        group = _group(directory(), person_id)
        edge = next((m for m in group if m["feedback_id"] == feedback_id and m["parent_id"]), None)
        if not edge:
            raise Changed("merge already undone or outside this group")
        c.execute("DELETE FROM person_links WHERE feedback_id=?", (feedback_id,))
        _record(c, edge["id"], "split", edge["parent_id"], reverses=feedback_id)
        return _find(directory(), edge["id"])


def assignment(body: dict, key: str) -> str:
    """Resolve an explicit id or accept a legacy canonical key without guessing from a display name."""
    name = body.get(key) or ""
    if not isinstance(name, str):
        raise ValueError("invalid label")
    name = name.strip()
    if "person_id" not in body:
        # "check" is a typed name. A raw legacy key alone still denotes the exact speaker.
        if body.get("check") or body.get("hint"):
            matches = db.conn().execute(
                "SELECT name FROM contacts WHERE COALESCE(display_name,name)=? OR name=?", (name, name)
            ).fetchall()
            if len(matches) > 1 or (matches and matches[0][0] != name):
                raise Changed("[person_ambiguous] choose an existing person")
        return name
    pid = body["person_id"]
    if not isinstance(pid, str):
        raise ValueError("invalid person id")
    target = _find(directory(), pid)
    if name and target["name"] != name:
        raise Changed("person and label do not match")
    return target["name"]
