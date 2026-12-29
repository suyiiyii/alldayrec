"""Bounded read projection for the optional built-in memory tool. No history or implicit backfill."""
import json

from alldayrec import account_time, db, memory
from alldayrec.tenant import T


def _clip(value, length=160):
    if not isinstance(value, str):
        return ""
    text = " ".join(value.split())
    return text if len(text) <= length else text[:length - 1] + "…"


def _sources(c, item, details, conversation):
    # A manual correction need not have been said verbatim. Never use an earlier utterance as its quote.
    decision = item["kind"] == "decision" and not item["manual"]
    primary = details.get("primary_source") if decision else None
    key = (primary["sentence_id"], primary["at"], primary["quote"]) if primary else (None, None, None)
    # Even a long list of later alternatives cannot displace the decision itself.
    reason = details.get("reason") if decision else None
    clock = account_time.clock(c)
    refs = []
    for cid, at, sid, quote in c.execute(
        "SELECT DISTINCT conversation,at,sentence_id,quote FROM memory_sources "
        "WHERE item_id=? AND (?='' OR conversation=?) "
        "ORDER BY (sentence_id=? AND at=? AND quote=?) DESC, (instr(quote,?)>0) DESC, at DESC LIMIT 4",
        (item["id"], conversation, conversation, *key, reason)
    ):
        if primary and not refs and (sid, at, quote) != key:
            return []  # a removed or out-of-scope decision cannot be cited from an option
        if not c.execute("SELECT 1 FROM conversations WHERE id=?", (cid,)).fetchone():
            if not db.episodes_enabled() or not c.execute(
                "SELECT 1 FROM episodes WHERE id=? AND status='active'", (cid,)
            ).fetchone():
                continue
        ref = {"ref": f"[{cid}]"}
        if not item["manual"] and sid and at and quote:
            # The UI resolves HH:MM:SS to the first row in that second. Avoid ambiguous jumps.
            rows = c.execute(
                "SELECT s.id,s.start,s.speaker,s.text FROM sentences s WHERE s.start>=? AND s.start<? "
                f"AND {db._owner_sql('s.start', 's.source')}=? LIMIT 2", (at[:19], at[:19] + 'Z', cid)
            ).fetchall()
            if len(rows) == 1 and rows[0]["id"] == sid and rows[0]["start"] == at:
                text = rows[0]["text"] or ""
                excerpt = _clip(quote, 110)
                local, warning = clock.local(at)
                if excerpt and quote in text and not warning:
                    ref = {"ref": f"[{cid} {local[11:19]}]", "speaker": _clip(rows[0]["speaker"], 40), "quote": excerpt}
        if ref not in refs:
            refs.append(ref)
        if len(refs) == (3 if decision else 2):
            break
    return refs


def _view(c, item, profiles, conversation):
    origin = item["origin"]
    if origin.startswith("episode:") and not db.episodes_enabled():
        return None
    if not memory.capture_stands(c, item):
        return None
    if origin.startswith("profile:") and not item["manual"]:
        if origin not in profiles:
            profiles[origin] = memory._profile_stands(c, origin)
        if not profiles[origin]:
            return None
    details = json.loads(item["details"])
    if not isinstance(details, dict) or (details.get("unsupported") and not item["manual"]):
        return None
    refs = _sources(c, item, details, conversation)
    if not refs:
        return None
    basis = details.get("basis")
    if basis not in ("explicit", "reported", "inferred"):
        basis = "unspecified"
    result = {"kind": item["kind"], "text": _clip(item["text"], 280), "sources": refs,
              "basis": basis, "manual": bool(item["manual"]), "revised": memory.revised(c, item)}
    if item["effective_at"]:
        result["effective_at"] = _clip(item["effective_at"], 40)
    if item["person"]:
        result["person"] = _clip(item["person"], 50)
    elif details.get("subject") == "我" and not item["manual"]:
        result["person"] = "我"
    if item["kind"] == "todo":
        if not item["todo_id"]:
            return None
        if "states" not in profiles:
            profiles["states"] = db.shut_todos()
        state = profiles["states"].get(item["todo_id"], "unknown")
        if state == "wrong":
            return None
        result.update(state=state, outcome=db.todo_outcome(state))
        for field in ("owner", "to", "due", "due_date", "due_certainty", "project"):
            if value := _clip(details.get(field), 60):
                result[field] = value
    elif item["kind"] == "fact" and details.get("category") in ("event", "preference"):
        result["category"] = details["category"]
    elif origin == "auto:project":
        result["link_basis"] = details.get("link_basis", "mention")
        if result["link_basis"] == "mention":
            result["caution"] = "这里只能确认提及，不可按同名合并。"
    if not result["revised"]:
        for key in ("subject", "object", "change"):
            if value := _clip(details.get(key), 100):
                result[key] = value
    if not item["manual"]:
        if basis == "inferred" and (reason := _clip(details.get("rationale"))):
            result["rationale"] = reason
        if item["kind"] == "decision" and refs[0].get("quote"):
            # Only expose details the model can verify in a visible excerpt, even after clipping.
            def evidenced(value):
                text = " ".join(value.split()) if isinstance(value, str) else ""
                return text if text and any(text in r.get("quote", "") for r in refs) else None

            if reason := evidenced(details.get("reason")):
                result["reason"] = reason
            if isinstance(alts := details.get("alternatives"), list):
                if visible := [s for x in alts[:12] if (s := evidenced(x))][:3]:
                    result["alternatives"] = visible
    return result


_VISIBLE = """SELECT m.*, coalesce(p.display_name,p.name) AS person FROM memory_items m
              LEFT JOIN contacts p ON p.id=m.person_id
              WHERE (m.active=1 OR m.manual=1) AND EXISTS
              (SELECT 1 FROM memory_sources s WHERE s.item_id=m.id)"""


def search(q="", kind="", conversation="", owner="", limit=6):
    """Only query persisted items. Filter and limit in SQLite before resolving evidence for a few matches."""
    if T().memory_capture is not True:
        raise PermissionError("memory unavailable")
    if not all(isinstance(x, str) for x in (q, kind, conversation, owner)) or type(limit) is not int:
        raise ValueError("invalid memory query")
    if not (q.strip() or conversation or owner) or len(q) > 160 or len(q.split()) > 8:
        raise ValueError("use up to eight keywords, a conversation id or a todo owner")
    limit = max(1, min(limit, 8))
    c = db.conn()
    sql, args = _VISIBLE, []
    if conversation:
        sql += " AND m.id IN (SELECT item_id FROM memory_sources WHERE conversation=?)"
        args.append(conversation)
    if kind in ("event", "preference"):
        sql += " AND m.kind='fact' AND json_extract(m.details,'$.category')=?"
        args.append(kind)
    elif kind:
        sql += " AND m.kind=?"
        args.append(kind)
    if owner:
        sql += " AND m.kind='todo' AND json_extract(m.details,'$.owner')=?"
        args.append(owner)
    if T().todo_gate == "on":
        sql += (" AND NOT EXISTS (SELECT 1 FROM todo_gate g WHERE g.todo=m.todo_id AND g.decision='fold'"
                " AND g.restored_at IS NULL)")
    for word in q.split():
        # Match corrections by their original evidence too, without exposing the prior wording.
        sql += (" AND (instr(lower(m.text),lower(?)) OR instr(lower(coalesce(p.display_name,p.name)),lower(?))"
                " OR instr(lower(p.nickname),lower(?)) OR instr(lower(json_extract(m.details,'$.project')),lower(?))"
                " OR (m.manual=1 AND EXISTS (SELECT 1 FROM memory_sources r WHERE r.item_id=m.id"
                " AND (?='' OR r.conversation=?) AND instr(lower(r.quote),lower(?)))))")
        args.extend([word, word, word, word, conversation, conversation, word])
    results, profiles, visited = [], {}, set()

    def add(item):
        if len(results) >= limit or len(visited) >= limit * 4 or item["id"] in visited:
            return
        visited.add(item["id"])
        public = _view(c, item, profiles, conversation)
        if not public:
            return
        scope = memory.related(c, item, json.loads(item["details"]), conversation)
        if public["basis"] == "inferred":
            public["scope"] = scope.get("scope", "single_session")
            if contrary := scope.get("counter"):
                public["caution"] = "同一事项有不同说法，请核对出处。"
                for other in c.execute(_VISIBLE + " AND m.id IN (SELECT value FROM json_each(?))", (json.dumps(contrary),)):
                    add(other)
        if scope.get("next"):
            public["superseded"] = True
            successor = c.execute(_VISIBLE + " AND m.id=?", (scope["next"]["id"],)).fetchone()
            if successor:
                add(successor)
        if item["kind"] == "decision":
            replacements = c.execute(_VISIBLE + " AND m.kind='decision' AND m.id IN "
                                     "(SELECT item_id FROM memory_links WHERE target=? AND relation='supersedes')"
                                     " ORDER BY m.rowid DESC LIMIT 3", (item["id"],)).fetchall()
            if replacements:
                public["superseded"] = True
                for newer in replacements:
                    add(newer)
        if len(results) < limit:
            results.append(public)

    for item in c.execute(sql + " ORDER BY m.manual DESC,m.rowid DESC LIMIT ?", (*args, limit * 4)):
        add(item)
        if len(results) >= limit:
            break
    return results
