"""Tenant-local durable claims and their evidence. No inference or model calls.

Generated records belong to one producer (summary, episode or profile). Regenerating it can
retire an inference, never a correction or another producer's citation. A todo keeps the first
id it had here, with a separate live key for the existing mark/group/gate machinery.
"""
import datetime as dt
import hashlib
import json
import uuid

from alldayrec import db


class Conflict(ValueError):
    """The record changed between reading it and writing a correction."""


def _str(value):
    return value.strip() if isinstance(value, str) else ""


def _rows(values):
    return [v for v in values if isinstance(v, dict)] if isinstance(values, list) else []


def _key(kind, *parts):
    return kind + "_" + hashlib.sha256(json.dumps(parts, sort_keys=True).encode()).hexdigest()[:32]


def _date(value):
    if not _str(value):
        return None
    try:
        dt.datetime.fromisoformat(value)
        return value
    except ValueError:
        return None


def _source(c, cid, raw, *, manual=False):
    """A conversation is sufficient evidence. Do not guess when timestamps collide."""
    at, quote, sid = (_str(raw.get(k)) for k in ("at", "quote", "sentence_id"))
    if sid:
        rows = db.sentence_refs(sid, any_device=True)
    elif at:
        rows = c.execute("SELECT id, source, start, text FROM sentences WHERE start=?", (at,)).fetchall()
    else:
        rows = []
    candidates = [r for r in rows if (not at or at == r["start"]) and (not quote or quote in (r["text"] or ""))]
    owners, _ = db._resolve_conv_for_rows(c, [(r["source"], r["start"]) for r in candidates])
    matches = [r for r, owner in zip(candidates, owners) if owner == cid]
    if manual and (at or quote or sid) and len(matches) != 1:
        raise ValueError("evidence must identify one sentence in the conversation")
    anchor = matches[0] if len(matches) == 1 else None
    return dict(conversation=cid, at=anchor["start"] if anchor else at,
                sentence_id=(anchor["id"] or "") if anchor else "", quote=quote)


def _item(i, kind, text, effective, origin, sources, person=None, todo=None):
    return dict(id=i, kind=kind, text=text, effective_at=effective, origin=origin, sources=sources,
                person_id=person, todo_id=todo, revision=0, manual=False, active=True, details="{}")


def _summary(c, origin, cid, body):
    if not isinstance(body, dict):
        return
    episode = origin.startswith("episode:")
    members = {r[0] for r in c.execute("SELECT conv_id FROM episode_members WHERE episode_id=?", (cid,))} if episode else set()
    todos = [t for t in _rows(body.get("todos")) if isinstance(t.get("text"), str)]
    for kind, rows, ids in (("todo", todos, db.todo_ids(cid, todos)),
                            ("decision", _rows(body.get("decisions")), [])):
        for pos, row in enumerate(rows):
            text = _str(row.get("text"))
            if not text or (kind == "decision" and row.get("unsupported")):
                continue
            source = cid
            if episode:
                sub = _str(row.get("source_conv"))
                if sub in members:
                    source = sub
                elif at := _str(row.get("at")):
                    matches = [m for m in members if (conv := db.conversation(m)) and conv["start"] <= at <= conv["end"]]
                    if len(matches) == 1:
                        source = matches[0]
            ref = _source(c, source, row)
            live = ids[pos] if ids else None
            if live:
                existing = c.execute("SELECT id FROM memory_items WHERE todo_id=?", (live,)).fetchone()
                i = existing[0] if existing else live
                if not existing and (taken := c.execute("SELECT todo_id FROM memory_items WHERE id=?", (live,)).fetchone()):
                    # The first owner moved to another conversation. Never overwrite its history on timestamp reuse.
                    i = _key(kind, live, taken[0])
            else:
                # Separate claims may be made in a single sentence.
                i = _key(kind, origin, ref["at"], ref["quote"], text)
            item = _item(i, kind, text, _date(row.get("effective_at")), origin, [ref], todo=live)
            if live:
                item["details"] = json.dumps({k: row[k] for k in ("owner", "to", "due", "due_date", "due_certainty", "unsupported")
                                              if k in row}, ensure_ascii=False)
            if live and episode and isinstance(row.get("source_todo_ids"), list):
                item["source_todo_ids"] = [s for s in row["source_todo_ids"]
                                           if isinstance(s, str) and s.partition(":")[0] in members]
            yield item


def _profile(c, person, body):
    for row in _rows(body.get("facts")):
        text = _str(row.get("text"))
        if not text or row.get("kind", "fact") != "fact" or row.get("by") == "others":
            continue
        refs = [_source(c, conv["id"], raw) for raw in _rows(row.get("src"))
                if (cid := _str(raw.get("conv"))) and (conv := db.conversation(cid))]
        if refs:
            effective = _date(row.get("effective_at"))
            yield _item(_key("fact", person, text, effective), "fact", text, effective, "profile:" + person, refs, person)


def _save_sources(c, i, origin, refs):
    c.executemany("INSERT OR IGNORE INTO memory_sources VALUES (?,?,?,?,?,?)",
                  [(i, origin, r["conversation"], r["at"], r["sentence_id"], r["quote"]) for r in refs])


def _revise(c, i, event):
    c.execute("UPDATE memory_items SET revision=revision+1 WHERE id=?", (i,))
    now = dt.datetime.now(dt.timezone.utc).isoformat()
    c.execute("INSERT INTO memory_revisions SELECT id, revision, ?, ? FROM memory_items WHERE id=?",
              (now, json.dumps(event, ensure_ascii=False), i))


def retire(c, origin):
    c.execute("UPDATE memory_items SET active=0 WHERE origin=? AND active=1", (origin,))


def _sync(c, origin, records):
    retire(c, origin)
    grouped = {}
    for record in records:
        i = record["id"]
        if i in grouped:
            grouped[i]["sources"].extend(record["sources"])
        else:
            grouped[i] = record
    for i, record in grouped.items():
        old = c.execute("SELECT text,effective_at,details,manual FROM memory_items WHERE id=?", (i,)).fetchone()
        if old and old["manual"]:
            # A later summary may add a due date but cannot erase the wording or evidence the user kept.
            record.update(text=old["text"], effective_at=old["effective_at"])
        if old is None:
            c.execute("INSERT INTO memory_items VALUES (:id,:kind,:text,:effective_at,:person_id,:todo_id,0,0,:origin,1,:details)", record)
        else:
            c.execute("UPDATE memory_items SET active=1,text=:text,effective_at=:effective_at,details=:details WHERE id=:id", record)
        changed = {k: record[k] for k in ("text", "effective_at", "details") if old is None or old[k] != record[k]}
        if "details" in changed:
            changed["details"] = json.loads(changed["details"])
        previous = {tuple(r) for r in c.execute("SELECT conversation,at,sentence_id,quote FROM memory_sources "
                                                "WHERE item_id=? AND origin=?", (i, origin))}
        current = {(r["conversation"], r["at"], r["sentence_id"], r["quote"]) for r in record["sources"]}
        if old and old["manual"]:
            current |= previous
        if current != previous:
            if previous - current:
                c.execute("DELETE FROM memory_sources WHERE item_id=? AND origin=?", (i, origin))
            _save_sources(c, i, origin, record["sources"])
            changed["citations"] = [dict(conversation=cid, at=at, sentence_id=sid) for cid, at, sid, _ in sorted(current)]
        if changed:
            _revise(c, i, dict(by=origin, **changed))
        c.execute("DELETE FROM memory_links WHERE item_id=? AND relation='source_todo'", (i,))
        for live in record.get("source_todo_ids", ()):
            target = c.execute("SELECT id FROM memory_items WHERE todo_id=?", (live,)).fetchone()
            c.execute("INSERT OR IGNORE INTO memory_links VALUES (?,'source_todo',?)", (i, target[0] if target else live))


def sync_summary(c, cid, body, *, episode=False):
    if not episode and body.get("status") != "done":
        return  # a retry, split or merge can carry a pending placeholder
    origin = ("episode:" if episode else "summary:") + cid
    _sync(c, origin, _summary(c, origin, cid, body))


def sync_profile(c, person, body):
    _sync(c, "profile:" + person, _profile(c, person, body))


def move_todo(c, old, new):
    # relink() moves the producer after all summary writes in the same split / merge.
    c.execute("UPDATE memory_items SET todo_id=? WHERE todo_id=?", (new, old))


def relink(c, previous, where):
    """Called inside the split/merge transaction. Untimed references stay with the first part."""
    for row in c.execute("SELECT rowid, * FROM memory_sources WHERE conversation=?", (previous,)).fetchall():
        dest = where(row["at"])
        if dest != previous:
            origin = row["origin"]
            if origin == "summary:" + previous:
                origin = "summary:" + dest
                c.execute("UPDATE memory_items SET origin=? WHERE id=?", (origin, row["item_id"]))
            c.execute("UPDATE OR REPLACE memory_sources SET conversation=?, origin=? WHERE rowid=?", (dest, origin, row["rowid"]))
    replacement = where("")
    if replacement != previous:
        c.execute("UPDATE OR REPLACE memory_links SET target=? WHERE relation='member' AND target=?", (replacement, previous))


def purge_sources(c, ids):
    """Internal hard cleanup only. Remove a deleted source from every producer, including retired records."""
    for cid in ids:
        touched = [r[0] for r in c.execute("SELECT item_id FROM memory_sources WHERE conversation=?"
                                          " UNION SELECT id FROM memory_items WHERE origin IN (?,?)",
                                          (cid, "summary:" + cid, "episode:" + cid))]
        c.execute("DELETE FROM memory_links WHERE relation='member' AND target=?", (cid,))
        c.execute("DELETE FROM memory_sources WHERE conversation=?", (cid,))
        for i in touched:
            if c.execute("SELECT 1 FROM memory_sources WHERE item_id=?", (i,)).fetchone() and not c.execute(
                    "SELECT 1 FROM memory_items WHERE id=? AND origin IN (?,?)", (i, "summary:" + cid, "episode:" + cid)).fetchone():
                continue
            c.execute("DELETE FROM memory_links WHERE item_id=? OR target=?", (i, i))
            c.execute("DELETE FROM memory_sources WHERE item_id=?", (i,))
            c.execute("DELETE FROM memory_revisions WHERE item_id=?", (i,))
            c.execute("DELETE FROM memory_items WHERE id=?", (i,))


def _legacy(c, origin):
    """A pre-migration source is projected only when needed. A read must never migrate data."""
    name, _, key = origin.partition(":")
    if c.execute("SELECT 1 FROM memory_items WHERE origin=?", (origin,)).fetchone():
        return []
    if name == "profile":
        row = c.execute("SELECT p.body FROM contacts c JOIN profiles p ON p.name=c.name WHERE c.id=?", (key,)).fetchone()
        return list(_profile(c, key, json.loads(row[0]))) if row else []
    if name == "episode":
        ep = db.episode(key, c)
        return list(_summary(c, origin, key, ep["summary"])) if ep and ep["status"] == "active" else []
    if name == "summary" and key == db.resolve_conversation(key) and (summary := db.summary(key)) and summary.get("status") == "done":
        return list(_summary(c, origin, key, summary))
    return []


def materialize(c, origin):
    """First write for a legacy producer, before the old body can be replaced."""
    if rows := _legacy(c, origin):
        _sync(c, origin, rows)


def record_marks(c, direct, mirrored, actor):
    """History only. Distinguish an explicit action from marks propagated to an episode or its sources."""
    marks = db.closed_todos()
    for live in dict.fromkeys([*direct, *mirrored]):
        cid = live.partition(":")[0]
        if not c.execute("SELECT 1 FROM memory_items WHERE todo_id=?", (live,)).fetchone():
            for origin in ("summary:" + cid, "episode:" + cid):
                if rows := _legacy(c, origin):
                    _sync(c, origin, rows)
                    break
        row = c.execute("SELECT id FROM memory_items WHERE todo_id=?", (live,)).fetchone()
        if row:
            event = dict(by=actor) if live in direct else dict(by="mirror", via=actor)
            _revise(c, row[0], dict(**event, mark=marks.get(live)))


def _read(c, item, detail=False):
    i = item["id"]
    if "sources" not in item:
        # An automatic citation and a user citation may name the same sentence. Prefer its fuller quote.
        refs = {}
        for r in c.execute("SELECT conversation,at,sentence_id,quote FROM memory_sources WHERE item_id=? "
                           "ORDER BY at,conversation,sentence_id,length(quote) DESC,quote", (i,)):
            refs.setdefault((r["conversation"], r["at"], r["sentence_id"] or r["quote"]), dict(r))
        item["sources"] = list(refs.values())
    item["active"], item["manual"] = bool(item["active"]), bool(item["manual"])
    item["details"] = json.loads(item["details"])
    links = list(c.execute("SELECT relation,target FROM memory_links WHERE item_id=? ORDER BY target", (i,)))
    if item["kind"] == "decision":
        item["supersedes"] = next((t for r, t in links if r == "supersedes"), None)
        item["superseded_by"] = [r[0] for r in c.execute("SELECT item_id FROM memory_links WHERE target=? AND relation='supersedes'", (i,))]
    if item["kind"] == "project":
        item["members"] = [t for r, t in links if r == "member"]
    same = {t for r, t in links if r in ("same", "source_todo")}
    same.update(r[0] for r in c.execute("SELECT l.item_id FROM memory_links l JOIN memory_items m ON l.item_id=m.id "
                                        "WHERE l.target=? AND (l.relation='same' OR (l.relation='source_todo' AND m.active=1))", (i,)))
    if live := item["todo_id"]:
        head = c.execute("SELECT head FROM todo_same WHERE id=?", (live,)).fetchone()
        head = head[0] if head else live
        group = {head, *(r[0] for r in c.execute("SELECT id FROM todo_same WHERE head=?", (head,)))}
        same.update(item.get("source_todo_ids", ()))
        for member in group - {live}:
            other = c.execute("SELECT id FROM memory_items WHERE todo_id=?", (member,)).fetchone()
            same.add(other[0] if other else member)
        item["gate"] = db.gate_view(db.todo_gate_row(live))
    item["same"] = sorted(same - {i})
    if detail:
        item["history"] = [dict(revision=r[0], edited_at=r[1], **json.loads(r[2])) for r in c.execute(
            "SELECT revision, edited_at, body FROM memory_revisions WHERE item_id=? ORDER BY revision", (i,))]
    return item


def _profile_stands(c, origin):
    from alldayrec import person_profiles

    row = c.execute("SELECT p.body FROM contacts c JOIN profiles p ON p.name=c.name WHERE c.id=?",
                    (origin.partition(":")[2],)).fetchone()
    if not row:
        return False
    pf = json.loads(row[0])
    return person_profiles.profile_stands(pf) if "used" in pf else person_profiles.legacy_profile_stands(pf)


def lookup(id=None, conversation=None, person=None, project=None, kind=None, limit=100, offset=0, origin=None):
    """One indexed scope per request. A stored id also retrieves a retired claim with its history."""
    c = db.conn()
    if sum(bool(arg) for arg in (id, conversation, person, project, kind)) != 1:
        raise ValueError("specify one of id, conversation, person, project or kind")
    if origin and not id:
        raise ValueError("origin is only used to resolve a legacy id")
    origins = []
    if id:
        condition, args = "id=? OR (todo_id=? AND NOT EXISTS (SELECT 1 FROM memory_items WHERE id=?))", (id, id, id)
        if origin:
            origins = [origin]
        elif ":" in id:
            cid = id.partition(":")[0]
            origins = ["summary:" + cid, "episode:" + cid]
    elif person:
        from alldayrec import person_identity

        try:
            members = person_identity.member_ids(person)
        except person_identity.MissingPerson:
            return []
        condition, args = "person_id IN (SELECT value FROM json_each(?))", (json.dumps(members),)
        origins = ["profile:" + member for member in members]
    elif conversation:
        cid = db.resolve_conversation(conversation)
        condition = "id IN (SELECT item_id FROM memory_sources WHERE conversation=? UNION SELECT item_id FROM memory_links WHERE relation='member' AND target=?) OR origin=?"
        args = (cid, cid, "episode:" + cid)
        origins = ["summary:" + cid, "episode:" + cid]
    elif project:
        condition = ("id IN (SELECT item_id FROM memory_sources WHERE conversation IN "
                     "(SELECT target FROM memory_links WHERE item_id=? AND relation='member')) "
                     "OR origin IN (SELECT 'episode:' || target FROM memory_links WHERE item_id=? AND relation='member') "
                     "OR (kind='project' AND id=?)")
        args = (project, project, project)
    else:
        condition, args = "kind=?", (kind,)
    visible = "" if id else " AND (active=1 OR manual=1)"
    rows = c.execute(f"SELECT * FROM memory_items WHERE ({condition}){visible} ORDER BY id", args)
    projected = {r["id"]: r for origin in origins for r in _legacy(c, origin) if not id or r["id"] == id}
    records = map(dict, rows)
    if projected:
        projected.update({r["id"]: r for r in records})
        records = (projected[i] for i in sorted(projected))
    result, valid = [], {}
    for record in records:
        origin = record["origin"]
        if record["active"] and origin.startswith("profile:"):
            if origin not in valid:
                valid[origin] = _profile_stands(c, origin)
            if not valid[origin]:
                if not (id or record["manual"]):
                    continue
                record["active"] = False
        if offset:
            offset -= 1
            continue
        result.append(_read(c, record, bool(id)))
        if len(result) == limit:
            break
    if any(r.get("todo_id") for r in result):
        marks, states = db.closed_todos(), db.shut_todos()
        for r in result:
            if tid := r.get("todo_id"):
                r.update(mark=marks.get(tid), state=states.get(tid), outcome=db.todo_outcome(states.get(tid)))
    return result


def decision_context(conversation_ids, limit=40):
    """Current edits and replacements for the requested conversations. Never expose revisions or unlinked notes.
    Follow supersession beyond the requested date range. Only the end of each chain is a current alternative.
    """
    ids = list(dict.fromkeys(x for x in conversation_ids if isinstance(x, str) and x))
    cap = max(0, min(limit, 100))
    if not ids or not cap:
        return {}
    c = db.conn()
    if not c.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='memory_items'").fetchone():
        return {}  # read-only pre-migration databases
    # Use the indexed conversation, link target and item lookups. Never read full transcripts or revision bodies.
    # An inactive Episode cannot contribute a claim, even if an earlier edit kept the item in the user's store.
    rows = c.execute(f"""
        WITH RECURSIVE requested(cid,conv) AS (
            SELECT value,value FROM json_each(:ids)
            UNION SELECT e.id,em.conv_id FROM json_each(:ids) j
              JOIN episodes e ON e.id=j.value AND e.status='active' JOIN episode_members em ON em.episode_id=e.id
              WHERE :episodes
        ), roots(cid,root) AS (
            SELECT DISTINCT r.cid,i.id FROM requested r
              JOIN memory_sources s ON s.conversation=r.conv
              JOIN memory_items i ON i.id=s.item_id
              WHERE i.kind='decision' AND (i.manual OR EXISTS (
                SELECT 1 FROM memory_links WHERE relation='supersedes' AND target=i.id))
              LIMIT :limit
        ), chain(cid,root,id) AS (
            SELECT cid,root,root FROM roots
            UNION SELECT h.cid,h.root,l.item_id FROM chain h
              JOIN memory_links l ON l.target=h.id AND l.relation='supersedes'
              LIMIT :budget
        )
        SELECT h.cid,h.root,i.id,substr(i.text,1,320),i.manual,s.conversation,s.at,
               EXISTS (SELECT 1 FROM memory_links l WHERE l.target=i.id AND l.relation='supersedes')
        FROM chain h JOIN memory_items i ON i.id=h.id JOIN memory_sources s ON s.item_id=i.id
        WHERE i.kind='decision' AND (i.active OR i.manual OR (h.id=h.root AND s.sentence_id!=''))
          AND (i.origin NOT LIKE 'episode:%' OR (:episodes AND EXISTS
               (SELECT 1 FROM episodes WHERE id=substr(i.origin,9) AND status='active')))
          AND (EXISTS (SELECT 1 FROM conversations WHERE id=s.conversation)
               OR (:episodes AND EXISTS (SELECT 1 FROM episodes WHERE id=s.conversation AND status='active')))
          AND ((s.sentence_id='' AND s.at='' AND s.quote='') OR EXISTS
               (SELECT 1 FROM sentences x WHERE x.id=s.sentence_id AND x.start=s.at AND instr(x.text,s.quote)
                AND {db._owner_sql('x.start', 'x.source')}=s.conversation))
          AND (h.id!=h.root OR EXISTS (SELECT 1 FROM requested WHERE cid=h.cid AND conv=s.conversation))
        ORDER BY h.cid,h.root,h.id!=h.root,s.at DESC LIMIT :budget
    """, dict(ids=json.dumps(ids), episodes=db.episodes_enabled(), limit=cap, budget=cap*8))
    out, found = {}, {}
    for cid, root, item, text, manual, conv, at, replaced in rows:
        if item != root and (replaced or (cid, root, root) not in found):
            continue
        parent = found.get((cid, root, root))
        if (cid, root, item) not in found:
            entry = {"text": text, "manual": bool(manual), "sources": []}
            if item == root:
                entry.update(superseded=bool(replaced), successors=[])
                out.setdefault(cid, []).append(entry)
            elif len(parent["successors"]) < 3:
                parent["successors"].append(entry)
            else:
                continue
            found[cid, root, item] = entry
        refs = found[cid, root, item]["sources"]
        ref = {"conversation": conv, "at": at}
        if len(refs) < 3 and ref not in refs:
            refs.append(ref)
    return out


def _require_item(c, i, target, kind):
    if not target or target == i or not c.execute("SELECT 1 FROM memory_items WHERE id=? AND kind=?", (target, kind)).fetchone():
        raise ValueError("expected another record of the same kind")


def _links(c, item, patch):
    i, kind = item["id"], item["kind"]
    if "members" in patch:
        if kind != "project":
            raise ValueError("only projects can contain conversations or episodes")
        c.execute("DELETE FROM memory_links WHERE item_id=? AND relation='member'", (i,))
        for member in patch["members"]:
            conv = db.conversation(member)
            if not conv and not ((ep := db.episode(member, c)) and ep["status"] == "active"):
                raise ValueError("unknown conversation or inactive episode")
            member = conv["id"] if conv else member
            materialize(c, ("summary:" if conv else "episode:") + member)
            c.execute("INSERT OR IGNORE INTO memory_links VALUES (?,'member',?)", (i, member))
    if "supersedes" in patch:
        if kind != "decision":
            raise ValueError("only a decision can supersede another decision")
        c.execute("DELETE FROM memory_links WHERE item_id=? AND relation='supersedes'", (i,))
        if (target := patch["supersedes"]) is not None:
            _require_item(c, i, target, kind)
            if c.execute("WITH RECURSIVE chain(id) AS (SELECT ? UNION SELECT l.target FROM memory_links l JOIN chain "
                         "ON chain.id=l.item_id WHERE relation='supersedes') SELECT 1 FROM chain WHERE id=?", (target, i)).fetchone():
                raise ValueError("supersession would form a cycle")
            c.execute("INSERT INTO memory_links VALUES (?,'supersedes',?)", (i, target))
    if "same" in patch:
        previous = {r[0] for r in c.execute("SELECT target FROM memory_links WHERE item_id=? AND relation='same' "
                                            "UNION SELECT item_id FROM memory_links WHERE target=? AND relation='same'", (i, i))}
        c.execute("DELETE FROM memory_links WHERE (item_id=? OR target=?) AND relation='same'", (i, i))
        for target in patch["same"]:
            _require_item(c, i, target, kind)
            c.execute("INSERT OR IGNORE INTO memory_links VALUES (?,'same',?)", (i, target))
        for target in previous ^ set(patch["same"]):
            _revise(c, target, dict(by="relation", other=i, linked=target not in previous))


def edit(patch):
    """Manual corrections preserve the original inference and add citations, never replacing source material."""
    with db.tx(durable=True) as c:
        if "id" in patch:
            i = patch["id"]
            if not i:
                raise ValueError("id must be non-empty")
            revision = patch.get("revision")
            if revision == 0 and patch.get("origin"):
                origin = patch["origin"]
                rows = _legacy(c, origin)
                if not any(r["id"] == i for r in rows):
                    raise Conflict("legacy source changed")
                _sync(c, origin, rows)
                revision = 1
            row = c.execute("SELECT * FROM memory_items WHERE id=?", (i,)).fetchone()
            if not row:
                raise KeyError(i)
            item = dict(row)
            if revision != item["revision"]:
                raise Conflict("stale revision")
            if "kind" in patch and item["kind"] != patch["kind"]:
                raise ValueError("cannot change kind")
        else:
            if patch.get("kind") not in ("decision", "fact", "project"):
                raise ValueError("create a decision, fact or project; edit an existing todo by id")
            i = patch["kind"] + "_" + uuid.uuid4().hex
            item = _item(i, patch["kind"], "", None, "manual", [])
            c.execute("INSERT INTO memory_items VALUES (:id,:kind,:text,:effective_at,:person_id,NULL,0,1,:origin,1,:details)", item)
        text = _str(patch.get("text", item["text"]))
        effective = patch.get("effective_at", item["effective_at"])
        person = patch.get("person_id", item["person_id"])
        if not text or (effective is not None and not _date(effective)):
            raise ValueError("text and a valid optional ISO effective date are required")
        if item["origin"].startswith("profile:") and person != item["person_id"]:
            raise ValueError("a profile fact belongs to its source person")
        if person is not None and not c.execute("SELECT 1 FROM contacts WHERE id=?", (person,)).fetchone():
            raise ValueError("unknown person")
        refs = []
        for raw in patch.get("sources", ()):
            conv = db.conversation(raw["conversation"])
            if not conv:
                raise ValueError("unknown conversation")
            refs.append(_source(c, conv["id"], raw, manual=True))
        _links(c, item, patch)
        _save_sources(c, i, "manual", refs)
        c.execute("UPDATE memory_items SET text=?, effective_at=?, person_id=?, manual=1 WHERE id=?", (text, effective, person, i))
        event = {k: patch[k] for k in ("effective_at", "person_id", "members", "same", "supersedes") if k in patch}
        if "text" in patch:
            event["text"] = text
        if refs:
            event["citations"] = [{k: r[k] for k in ("conversation", "sentence_id", "at")} for r in refs]
        if not event:
            raise ValueError("a correction, link or citation is required")
        _revise(c, i, dict(by="user", **event))
        return lookup(id=i)[0]
