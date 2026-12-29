"""Tenant-local durable claims and their evidence. No inference or model calls.

Generated records belong to one producer (summary, episode or profile). Regenerating it can
retire an inference, never a correction or another producer's citation. A todo keeps the first
id it had here, with a separate live key for the existing mark/group/gate machinery.
"""
import datetime as dt
import hashlib
import json
import uuid

from alldayrec import db, tenant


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


def _context(c, row, ref):
    """Recheck the primary line against its owning device. A mention or a display name is not an actor."""
    from alldayrec.memory_extract import context

    if not tenant.T().memory_capture or not row.get("object") or not ref["sentence_id"]:
        return {}
    lines = c.execute(
        "SELECT s.speaker,s.text FROM sentences s WHERE s.id=? AND s.start=? AND instr(s.text,?) "
        f"AND {db._owner_sql('s.start', 's.source')}=? LIMIT 2",
        (ref["sentence_id"], ref["at"], ref["quote"], ref["conversation"])).fetchall()
    if len(lines) != 1:
        return {}
    subject, line = lines[0]
    if subject != "我" and not c.execute("SELECT 1 FROM contacts WHERE name=?", (subject,)).fetchone():
        return {}
    return context(row, ref["quote"], line, subject)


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
                item["details"] = json.dumps({k: row[k] for k in ("owner", "to", "due", "due_date", "due_certainty", "unsupported", "project")
                                              if k in row}, ensure_ascii=False)
            if kind == "decision" and not episode:
                details = _context(c, row, ref)
                if reason := _str(row.get("reason")):
                    refs = _citations(c, source, [row.get("reason_source")])
                    if refs:
                        details["reason"] = reason
                        item["sources"].extend(refs)
                options = row.get("alternatives")
                if isinstance(options, list) and isinstance(row.get("alternative_sources"), list):
                    for option, raw in zip(options, row["alternative_sources"]):
                        if _str(option) and (refs := _citations(c, source, [raw])):
                            details.setdefault("alternatives", []).append(_str(option))
                            item["sources"].extend(refs)
                if (len(item["sources"]) > 1 or row.get("sentence_id")) and ref["sentence_id"]:
                    details["primary_source"] = {k: ref[k] for k in ("at", "quote", "sentence_id")}
                item["details"] = json.dumps(details, ensure_ascii=False)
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


def _match_corrections(c, origin, grouped):
    """Rephrasing a single corrected claim must not create a competing copy.
    Never guess when several facts share evidence, or match by words alone.
    """
    fixed = c.execute("SELECT id,kind,details FROM memory_items WHERE origin=? AND manual=1 "
                      "AND kind IN ('fact','decision')", (origin,)).fetchall()
    if not fixed:
        return

    def key(item, refs):
        data = json.loads(item["details"])
        if item["kind"] == "decision" and "primary_source" in data:
            refs = [data["primary_source"]]
        anchors = frozenset((r["sentence_id"], r["quote"]) for r in refs if r["sentence_id"])
        return item["kind"], data.get("category"), data.get("subject"), anchors

    candidates = {}
    for i, item in grouped.items():
        if item["kind"] in ("fact", "decision"):
            candidates.setdefault(key(item, item["sources"]), []).append(i)
    matched = {}
    for old in fixed:
        k = key(old, c.execute("SELECT sentence_id,quote FROM memory_sources WHERE item_id=? AND origin=?",
                               (old["id"], origin)))
        if k[-1]:
            matched.setdefault(k, []).append(old["id"])
    for k, ids in matched.items():
        if len(ids) == len(candidates.get(k, [])) == 1 and ids[0] not in grouped:
            new_id, old_id = candidates[k][0], ids[0]
            record = grouped.pop(new_id)
            record["id"] = old_id
            grouped[old_id] = record


def _sync(c, origin, records, *, partial=False):
    if not partial:
        retire(c, origin)
    grouped = {}
    for record in records:
        i = record["id"]
        if i in grouped:
            grouped[i]["sources"].extend(record["sources"])
        else:
            grouped[i] = record
    if origin.startswith(("summary:", "capture:")):
        _match_corrections(c, origin, grouped)
    for i, record in grouped.items():
        old = c.execute("SELECT text,effective_at,details,manual FROM memory_items WHERE id=?", (i,)).fetchone()
        if old and old["manual"]:
            # A later summary may add a due date but cannot erase the wording or evidence the user kept.
            record.update(text=old["text"], effective_at=old["effective_at"])
            if record["kind"] == "fact":
                record["details"] = old["details"]
            elif record["kind"] == "decision":
                preserved = json.loads(old["details"])
                if primary := json.loads(record["details"]).get("primary_source"):
                    preserved.setdefault("primary_source", primary)
                record["details"] = json.dumps(preserved, ensure_ascii=False)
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
        if origin.startswith(("summary:", "capture:")) and record["kind"] in ("decision", "fact"):
            # Index possible matches only. Recheck the live evidence at read time, including after late arrivals.
            data = json.loads(record["details"])
            c.execute("DELETE FROM memory_links WHERE item_id=? AND relation='context'", (i,))
            if data.get("subject") and data.get("object") and data.get("basis") != "reported":
                ctx = _key("context", data.get("category", "decision"), data["subject"], data["object"].casefold())
                c.execute("INSERT INTO memory_links VALUES (?,'context',?)", (i, ctx))
        c.execute("DELETE FROM memory_links WHERE item_id=? AND relation='source_todo'", (i,))
        for live in record.get("source_todo_ids", ()):
            target = c.execute("SELECT id FROM memory_items WHERE todo_id=?", (live,)).fetchone()
            c.execute("INSERT OR IGNORE INTO memory_links VALUES (?,'source_todo',?)", (i, target[0] if target else live))


def _citations(c, cid, values):
    """Bind only literal, uniquely owned quotes. Never guess across overlapping devices."""
    refs = []
    for raw in _rows(values):
        if not _str(raw.get("quote")) or not _str(raw.get("sentence_id")):
            continue
        ref = _source(c, cid, raw)
        if ref["sentence_id"] and ref not in refs:
            refs.append(ref)
    return refs


def _captured(c, cid, values):
    """The extractor can't set an id, alter a transcript or assert a new identity."""
    origin = "capture:" + cid
    for candidate in _rows(values):
        category = candidate.get("kind")
        basis = candidate.get("basis")
        text = _str(candidate.get("text"))
        if not text or category not in ("event", "preference", "fact", "project"):
            continue
        if basis not in ("explicit", "reported", "inferred"):
            continue
        sources = _citations(c, cid, candidate.get("sources"))
        if not sources:
            continue
        context = _context(c, candidate, sources[0]) if basis != "reported" else {}
        if category == "project":
            if basis != "explicit" or not any(text in src["quote"] for src in sources):
                continue
            # An unqualified name is a mention local to this conversation, not a project identity.
            name = " ".join(text.casefold().split())
            scoped = (context and context["object"].casefold() not in (name, name + "项目")
                      and text in sources[0]["quote"] and all(_speaker_is(c, r, context["subject"]) for r in sources))
            if scoped:
                i = _key("project", "scoped", name, context["subject"], context["object"].casefold())
                details = dict(basis=basis, link_basis="scoped", **context)
            else:
                i = _key("project", "mention", name, cid)
                details = dict(basis=basis, link_basis="mention")
            record = _item(i, "project", text, None, "auto:project", sources)
        else:
            details = {"category": category, "basis": basis, **context}
            if context:
                details["primary_source"] = {k: sources[0][k] for k in ("at", "quote", "sentence_id")}
            if category != "event" or basis != "explicit":
                details.pop("change", None)
            if basis == "inferred":
                rationale = _str(candidate.get("rationale"))
                if not rationale or len({r["sentence_id"] for r in sources}) < 2:
                    continue
                details["rationale"] = rationale
            subject = _str(candidate.get("subject"))
            person = None
            if subject:
                details["subject"] = subject
                # A display name alone can refer to several people. Only accept
                # a known speaker on one of the source rows, by canonical key.
                if basis != "reported" and all(_speaker_is(c, ref, subject) for ref in sources):
                    match = c.execute("SELECT id FROM contacts WHERE name=?", (subject,)).fetchone()
                    person = match[0] if match else None
            i = _key(category, origin, subject, text, sorted(s["sentence_id"] for s in sources))
            record = _item(i, "fact", text, _date(candidate.get("effective_at")), origin, sources, person=person)
        record["details"] = json.dumps(details, ensure_ascii=False)
        yield record


def _refresh_project(c, i):
    # Editing a project explicitly freezes the user's selection of members.
    if not c.execute("SELECT 1 FROM memory_items WHERE id=? AND origin='auto:project' AND manual=0", (i,)).fetchone():
        return
    c.execute("DELETE FROM memory_links WHERE item_id=? AND relation='member'", (i,))
    c.execute("INSERT INTO memory_links SELECT DISTINCT ?, 'member', conversation FROM memory_sources WHERE item_id=?", (i, i))
    c.execute("UPDATE memory_items SET active=EXISTS (SELECT 1 FROM memory_sources WHERE item_id=?) WHERE id=?", (i, i))


def _sync_projects(c, cid, projects, *, partial=False):
    """Update only this producer's evidence. Keep other conversations and user-owned projects."""
    previous = {}
    for i, at, sid, quote in c.execute(
        "SELECT item_id, at, sentence_id, quote FROM memory_sources WHERE conversation=? AND origin='auto:project'", (cid,)
    ):
        previous.setdefault(i, set()).add((at, sid, quote))
    for i in previous.keys() | projects.keys():
        refs = projects[i]["sources"] if i in projects else []
        current = {(r["at"], r["sentence_id"], r["quote"]) for r in refs}
        if partial and previous.get(i):
            if i not in projects:
                continue
            for at, sid, quote in previous[i] - current:
                refs.append(dict(conversation=cid, at=at, sentence_id=sid, quote=quote))
            current |= previous[i]
        if previous.get(i, set()) == current:
            continue
        old = c.execute("SELECT manual FROM memory_items WHERE id=?", (i,)).fetchone()
        if old and old[0]:
            continue
        if not old:
            c.execute("INSERT INTO memory_items VALUES (:id,'project',:text,NULL,NULL,NULL,0,0,:origin,1,:details)", projects[i])
        c.execute("DELETE FROM memory_sources WHERE item_id=? AND conversation=? AND origin='auto:project'", (i, cid))
        _save_sources(c, i, "auto:project", refs)
        _refresh_project(c, i)
        _revise(c, i, dict(by="summary:" + cid, citations=[
            dict(conversation=cid, at=at, sentence_id=sid) for at, sid, _ in sorted(current)]))


def sync_capture(c, cid, values, *, partial=False):
    claims, projects = [], {}
    for record in _captured(c, cid, values):
        if record["kind"] != "project":
            claims.append(record)
        elif record["id"] in projects:
            projects[record["id"]]["sources"].extend(record["sources"])
        else:
            projects[record["id"]] = record
    _sync(c, "capture:" + cid, claims, partial=partial)
    _sync_projects(c, cid, projects, partial=partial)


def sync_summary(c, cid, body, *, episode=False):
    if not episode and body.get("status") != "done":
        return  # a retry, split or merge can carry a pending placeholder
    origin = ("episode:" if episode else "summary:") + cid
    _sync(c, origin, _summary(c, origin, cid, body))
    if not episode and isinstance(body.get("memories"), list):
        sync_capture(c, cid, body["memories"], partial=body.get("memories_partial") is True)


def retire_summary(c, cid):
    retire(c, "summary:" + cid)
    retire(c, "capture:" + cid)
    _sync_projects(c, cid, {})


def sync_profile(c, person, body):
    _sync(c, "profile:" + person, _profile(c, person, body))


def move_todo(c, old, new):
    # relink() moves the producer after all summary writes in the same split / merge.
    c.execute("UPDATE memory_items SET todo_id=? WHERE todo_id=?", (new, old))


def relink(c, previous, where):
    """Called inside the split/merge transaction. Untimed references stay with the first part."""
    moved_projects = set()
    # The primary assertion owns a decision. A reason, alternative or added citation may land
    # in another segment and must follow its own utterance without taking the decision with it.
    owners = {}
    for item, origin, at in c.execute(
            "SELECT i.id,i.origin,coalesce(json_extract(i.details,'$.primary_source.at'),min(s.at)) "
            "FROM memory_items i JOIN memory_sources s ON s.item_id=i.id AND s.origin=i.origin "
            "WHERE i.origin IN (?,?) AND s.conversation=? GROUP BY i.id",
            ("summary:" + previous, "capture:" + previous, previous)).fetchall():
        dest = where(at)
        if dest != previous:
            new_origin = origin.partition(":")[0] + ":" + dest
            owners[item, origin] = new_origin
            c.execute("UPDATE memory_items SET origin=? WHERE id=?", (new_origin, item))
    for row in c.execute("SELECT rowid, * FROM memory_sources WHERE conversation=?", (previous,)).fetchall():
        dest = where(row["at"])
        origin = owners.get((row["item_id"], row["origin"]), row["origin"])
        if dest != previous and origin == "auto:project":
            moved_projects.add(row["item_id"])
        if dest != previous or origin != row["origin"]:
            c.execute("UPDATE OR REPLACE memory_sources SET conversation=?, origin=? WHERE rowid=?",
                      (dest, origin, row["rowid"]))
    for (item, old_origin), new_origin in owners.items():
        c.execute("UPDATE OR REPLACE memory_sources SET origin=? WHERE item_id=? AND origin=?",
                  (new_origin, item, old_origin))
    replacement = where("")
    if replacement != previous:
        c.execute("UPDATE OR REPLACE memory_links SET target=? WHERE relation='member' AND target=?", (replacement, previous))
    for i in moved_projects:
        _refresh_project(c, i)


def purge_sources(c, ids):
    """Internal hard cleanup only. Remove a deleted source from every producer, including retired records."""
    deleted, removed = set(ids), set()
    for cid in deleted:
        touched = [r[0] for r in c.execute("SELECT item_id FROM memory_sources WHERE conversation=?"
                                          " UNION SELECT id FROM memory_items WHERE origin IN (?,?,?)",
                                          (cid, "summary:" + cid, "episode:" + cid, "capture:" + cid))]
        c.execute("DELETE FROM memory_links WHERE relation='member' AND target=?", (cid,))
        c.execute("DELETE FROM memory_sources WHERE conversation=?", (cid,))
        for i in touched:
            owned = c.execute("SELECT 1 FROM memory_items WHERE id=? AND origin IN (?,?,?)",
                              (i, "summary:" + cid, "episode:" + cid, "capture:" + cid)).fetchone()
            if not owned and c.execute("SELECT 1 FROM memory_sources WHERE item_id=? "
                                       "UNION SELECT 1 FROM memory_links WHERE item_id=? AND relation='member'",
                                       (i, i)).fetchone():
                continue
            removed.add(i)
            c.execute("DELETE FROM memory_links WHERE item_id=? OR target=?", (i, i))
            c.execute("DELETE FROM memory_sources WHERE item_id=?", (i,))
            c.execute("DELETE FROM memory_revisions WHERE item_id=?", (i,))
            c.execute("DELETE FROM memory_items WHERE id=?", (i,))
    # Shared projects and later corrections can outlive a source. Scrub history too, even if the citation
    # had already been withdrawn. Keep revision numbers stable so an old editor cannot reuse a version.
    origins = {producer + ":" + i for producer in ("summary", "capture", "episode") for i in deleted}
    rows = c.execute("SELECT item_id,revision,body FROM memory_revisions WHERE EXISTS "
                     "(SELECT 1 FROM json_each(?) WHERE instr(body,value))", (json.dumps(sorted(deleted | removed)),))
    for item, revision, body in rows.fetchall():
        event = json.loads(body)
        if event.get("by") in origins or event.get("other") in removed:
            event = {"by": "purged"}
        else:
            if "citations" in event:
                event["citations"] = [s for s in event["citations"] if s.get("conversation") not in deleted]
            if "members" in event:
                event["members"] = [member for member in event["members"] if member not in deleted]
            if "same" in event:
                event["same"] = [i for i in event["same"] if i not in removed]
            if event.get("supersedes") in removed:
                event.pop("supersedes")
        clean = json.dumps(event, ensure_ascii=False)
        if clean != body:
            c.execute("UPDATE memory_revisions SET body=? WHERE item_id=? AND revision=?", (clean, item, revision))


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


def revised(c, item):
    """A citation, a link or a task mark alone doesn't change the wording."""
    return bool(item["manual"] and (item["origin"] == "manual" or c.execute(
        "SELECT 1 FROM memory_revisions r JOIN memory_items i ON i.id=r.item_id WHERE i.id=? "
        "AND json_extract(r.body,'$.by')='user' AND json_extract(r.body,'$.text')=i.text LIMIT 1",
        (item["id"],)).fetchone()))


def related(c, item, details, conversation=""):
    """Derive current links from a bounded set of candidates, never from a supplied id or insertion order."""
    if not tenant.T().memory_capture or not details.get("object") or not details.get("subject"):
        return {}
    category = details.get("category", item["kind"])
    chronology = category in ("decision", "event")
    if not chronology and details.get("basis") != "inferred":
        return {}
    # Stay conservative on ambiguous or oversize groups. Manual links and revisions always stand on their own.
    peers = c.execute("""
        SELECT i.*,s.conversation,s.at,s.quote,s.sentence_id,v.start,v.end,v.device,
               (SELECT em.episode_id FROM episode_members em JOIN episodes e
                  ON e.id=em.episode_id AND e.status='active' WHERE em.conv_id=v.id LIMIT 1) AS episode
        FROM memory_links a JOIN memory_links b ON b.target=a.target AND b.relation='context'
        JOIN memory_items i ON i.id=b.item_id AND i.active=1
        JOIN memory_sources s ON s.item_id=i.id AND s.origin=i.origin
            AND s.sentence_id=json_extract(i.details,'$.primary_source.sentence_id')
            AND s.quote=json_extract(i.details,'$.primary_source.quote')
        JOIN conversations v ON v.id=s.conversation
        WHERE a.item_id=? AND a.relation='context'
          AND NOT EXISTS (SELECT 1 FROM memory_links l WHERE l.relation='supersedes'
                          AND (l.item_id=i.id OR l.target=i.id))
        ORDER BY s.at LIMIT 33
    """, (item["id"],)).fetchall()
    if not 2 <= len(peers) <= 32:
        return {}
    valid = []
    for peer in peers:
        if revised(c, peer) or not _speaker_is(c, peer, details["subject"]) or not capture_stands(c, peer):
            continue
        if chronology and json.loads(peer["details"]).get("basis", "explicit") != "explicit":
            continue
        valid.append(peer)
    current = next((p for p in valid if p["id"] == item["id"]), None)
    if not current:
        return {}
    if not chronology:
        # Two quotes in one discussion, a repeated recording and a second device are still one observation.
        if conversation:
            return {}
        independent = []
        for p in valid:
            if p["conversation"] == current["conversation"] or current["episode"] and current["episode"] == p["episode"]:
                continue
            if p["start"][:10] == current["start"][:10] or p["start"] <= current["end"] and current["start"] <= p["end"]:
                continue
            independent.append(p)
        other = [p["id"] for p in independent if p["text"] != current["text"]]
        if other:
            return {"counter": other[-2:]}
        return {"scope": "multiple_sessions"} if independent else {}
    # Different recorders can share an observation. Match the entire conversation
    # AND the cited utterance; a common project name or timestamp is not enough.
    from alldayrec import simultaneous
    groups = []
    for peer in valid:
        candidates = [group for group in reversed(groups) if
                      abs(db.ms(peer["at"]) - db.ms(group[0]["at"])) <= simultaneous.MAX_OFFSET_MS
                      and peer["quote"] == group[0]["quote"]
                      and all(p["device"] != peer["device"] for p in group)]
        for group in candidates:
            cards = [dict(id=p["conversation"], device=p["device"], start=p["start"], end=p["end"])
                     for p in (*group, peer)]
            if len(simultaneous.observations(cards)) == 1:
                group.append(peer)
                break
        else:
            groups.append([peer])
    links = {}
    for left, right in zip(groups, groups[1:]):
        if (min(p["at"] for p in right) <= max(p["at"] for p in left)
                or not all(json.loads(p["details"]).get("change") for p in right)):
            continue
        if any(p["at"] in (left[0]["at"], right[0]["at"]) for g in groups
               if g is not left and g is not right for p in g):
            continue
        for prev in left:
            links[prev["id"]] = right[0]
    return {"previous": next((i for i, p in links.items() if p["id"] == item["id"]), None),
            "next": links.get(item["id"]), "links": links}


def _read(c, item, detail=False):
    i = item["id"]
    if "sources" not in item:
        # An automatic citation and a user citation may name the same sentence. Prefer its fuller quote.
        refs = {}
        for r in c.execute("SELECT conversation,at,sentence_id,quote FROM memory_sources WHERE item_id=? "
                           "ORDER BY at,conversation,sentence_id,length(quote) DESC,quote", (i,)):
            # A decision, its reason and another option can share one sentence.
            detail_key = r["quote"] if item["kind"] == "decision" else ""
            refs.setdefault((r["conversation"], r["at"], r["sentence_id"] or r["quote"], detail_key), dict(r))
        item["sources"] = list(refs.values())
    item["active"], item["manual"] = bool(item["active"]), bool(item["manual"])
    item["revised"] = revised(c, item)
    item["details"] = json.loads(item["details"])
    derived = related(c, item, item["details"])
    if item["details"].get("basis") == "inferred":
        item["details"]["scope"] = derived.get("scope", "single_session")
        if derived.get("counter"):
            item["details"]["counter"] = derived["counter"]
    links = list(c.execute("SELECT relation,target FROM memory_links WHERE item_id=? ORDER BY target", (i,)))
    if item["kind"] == "decision" or item["details"].get("category") == "event":
        item["supersedes"] = next((t for r, t in links if r == "supersedes"), derived.get("previous"))
        item["superseded_by"] = [r[0] for r in c.execute("SELECT item_id FROM memory_links WHERE target=? AND relation='supersedes'", (i,))]
        if derived.get("next"):
            item["superseded_by"].append(derived["next"]["id"])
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


def _speaker_is(c, ref, subject):
    # Old imports may have identical ids and clocks on different devices.
    return bool(c.execute(
        "SELECT 1 FROM sentences s WHERE s.id=? AND s.start=? AND s.speaker=? "
        f"AND instr(s.text,?) AND {db._owner_sql('s.start','s.source')}=? LIMIT 1",
        (ref["sentence_id"], ref["at"], subject, ref["quote"], ref["conversation"]),
    ).fetchone())


def capture_stands(c, item):
    """A corrected speaker label invalidates a claim about the original speaker immediately."""
    if item["origin"].startswith("episode:"):
        return bool(c.execute(
            "SELECT 1 FROM episodes WHERE id=? AND status='active'",
            (item["origin"].removeprefix("episode:"),)).fetchone())
    if item["kind"] == "decision" and item["origin"].startswith("summary:"):
        details = json.loads(item["details"])
        if not (subject := details.get("subject")) or revised(c, item):
            return True
        primary = details.get("primary_source") or {}
        ref = c.execute("SELECT * FROM memory_sources WHERE item_id=? AND origin=? "
                        "AND sentence_id=? AND at=? AND quote=?",
                        (item["id"], item["origin"], primary.get("sentence_id"),
                         primary.get("at"), primary.get("quote"))).fetchone()
        return bool(ref and _speaker_is(c, ref, subject))
    if not item["origin"].startswith(("capture:", "auto:project")) or revised(c, item):
        return True
    details = json.loads(item["details"])
    subject = details.get("subject")
    inferred = details.get("basis") == "inferred"
    if not subject and not inferred:
        return True
    refs = c.execute("SELECT * FROM memory_sources WHERE item_id=? AND origin!='manual'", (item["id"],)).fetchall()
    if inferred and not item["manual"]:
        if len({r["sentence_id"] for r in refs}) < 2 or len({r["conversation"] for r in refs}) != 1:
            return False
        if any(not _source(c, ref["conversation"], dict(ref))["sentence_id"] for ref in refs):
            return False
    return bool(refs) and (not subject or all(_speaker_is(c, ref, subject) for ref in refs))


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
        root = c.execute("SELECT * FROM memory_items WHERE id=? AND kind='project' AND (active=1 OR manual=1)", (project,)).fetchone()
        if not root or not capture_stands(c, root):
            return []
        condition = ("id IN (SELECT item_id FROM memory_sources WHERE conversation IN "
                     "(SELECT target FROM memory_links WHERE item_id=? AND relation='member')) "
                     "OR origin IN (SELECT 'episode:' || target FROM memory_links WHERE item_id=? AND relation='member') "
                     "OR (kind='project' AND id=?)")
        args = (project, project, project)
    elif kind in ("event", "preference", "plain_fact"):
        category = "fact" if kind == "plain_fact" else kind
        condition, args = "kind='fact' AND COALESCE(json_extract(details, '$.category'),'fact')=?", (category,)
    else:
        condition, args = "kind=?", (kind,)
    visible = "" if id else " AND (active=1 OR manual=1)"
    # Show recent evidence first in the optional shelf. Keep the original API order otherwise.
    order = "id"
    if kind and tenant.T().memory_capture:
        order = "(SELECT max(s.at) FROM memory_sources s WHERE s.item_id=memory_items.id) DESC, id"
    rows = c.execute(f"SELECT * FROM memory_items WHERE ({condition}){visible} ORDER BY {order}", args)
    projected = {r["id"]: r for origin in origins for r in _legacy(c, origin) if not id or r["id"] == id}
    records = map(dict, rows)
    if projected:
        projected.update({r["id"]: r for r in records})
        records = (projected[i] for i in sorted(projected))
    result, valid = [], {}
    folded = db.folded_todos() if not id and kind in (None, "todo") else set()
    for record in records:
        if record.get("todo_id") in folded:
            continue
        origin = record["origin"]
        if (record["active"] or origin.startswith("episode:")) and not capture_stands(c, record):
            if not id:
                continue
            record["active"] = False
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
                SELECT 1 FROM memory_links WHERE relation='supersedes' AND target=i.id)
                OR (:capture AND i.active AND EXISTS (
                    SELECT 1 FROM memory_links a JOIN memory_links b ON b.target=a.target AND b.relation='context'
                    WHERE a.item_id=i.id AND a.relation='context' AND b.item_id!=i.id)))
              LIMIT :limit
        ), chain(cid,root,id) AS (
            SELECT cid,root,root FROM roots
            UNION SELECT h.cid,h.root,l.item_id FROM chain h
              JOIN memory_links l ON l.target=h.id AND l.relation='supersedes'
              LIMIT :budget
        )
        SELECT h.cid,h.root,i.id,substr(i.text,1,320),i.manual,s.conversation,s.at,
               EXISTS (SELECT 1 FROM memory_links l WHERE l.target=i.id AND l.relation='supersedes'),
               i.origin,i.details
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
    """, dict(ids=json.dumps(ids), episodes=db.episodes_enabled(), capture=tenant.T().memory_capture,
              limit=cap, budget=cap*8))
    out, found = {}, {}
    for cid, root, item, text, manual, conv, at, replaced, origin, details in rows:
        if item != root and (replaced or (cid, root, root) not in found):
            continue
        parent = found.get((cid, root, root))
        if (cid, root, item) not in found:
            row = dict(id=item, origin=origin, manual=manual, kind="decision")
            entry = {"text": text, "manual": revised(c, row), "sources": []}
            if item == root:
                entry.update(superseded=bool(replaced), successors=[])
                if not replaced and not entry["manual"]:
                    derived = related(c, row, json.loads(details))
                    if not (end := derived.get("next")):
                        continue
                    while end["id"] in derived["links"]:
                        end = derived["links"][end["id"]]
                    entry.update(superseded=True, successors=[dict(
                        text=end["text"][:320], manual=False, sources=[dict(conversation=end["conversation"], at=end["at"])])])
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
        if "text" in patch and text != item["text"]:
            event["text"] = text
        if refs:
            event["citations"] = [{k: r[k] for k in ("conversation", "sentence_id", "at")} for r in refs]
        if not event:
            raise ValueError("a correction, link or citation is required")
        _revise(c, i, dict(by="user", **event))
        return lookup(id=i)[0]
