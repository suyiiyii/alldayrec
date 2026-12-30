"""Todo identity, ownership, marks, reminder state and evidence-preserving migrations.

The public summary format is unchanged. Cross-domain operations pass their open transaction here.
"""
import datetime as dt
import hashlib
import json
import secrets
import sqlite3

from alldayrec import memory_writes
from alldayrec import tenant

SAME_DAY = ("待会", "等下", "一会", "今晚", "晚上", "下午", "今天", "明天")  # a due said like this is stale 3 days after, not 7


def todo_ids(conv: str, todos: list[dict]) -> list[str]:
    """The ids of a summary's todos, in its order: the conversation and the time the todo was said (else a hash of its
    text); a later one said at the same time gets #2, #3… Regeneration pins identity in each todo's id."""
    seen, out = {}, []
    for t in todos:
        base = f"{conv}:{t.get('at') or hashlib.sha1((conv + (t.get('text') or '')).encode()).hexdigest()[:16]}"
        seen[base] = n = seen.get(base, 0) + 1
        pinned = t.get("id")
        out.append(pinned if isinstance(pinned, str) and pinned.startswith(conv + ":") else base if n == 1 else f"{base}#{n}")
    return out


def _todos(conv: str) -> list[tuple[str, dict]]:
    """Id and todo of each todo of conv's summary."""
    todos = (db.summary(conv) or {}).get("todos") or []
    return list(zip(todo_ids(conv, todos), todos))


def revised_todos() -> dict[str, str]:
    """Current user-edited action text by live ID. A new source or link alone is not a wording change."""
    c = db.conn()
    if not c.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='memory_revisions'").fetchone():
        return {}  # read-only exports from before the memory schema
    rows = c.execute(
        "SELECT m.todo_id,m.text FROM memory_items m WHERE m.kind='todo' AND m.manual=1 AND m.active=1"
        " AND m.todo_id IS NOT NULL AND EXISTS (SELECT 1 FROM memory_revisions r WHERE r.item_id=m.id"
        " AND json_extract(r.body,'$.by')='user' AND json_extract(r.body,'$.text')=m.text)")
    changed, originals = {}, {}
    for tid, text in rows:
        cid = tid.partition(":")[0]
        if cid not in originals:
            originals[cid] = dict(_todos(cid))
            if not originals[cid] and db.episodes_enabled() and (ep := db.episode(cid)) and ep["status"] == "active":
                ts = (ep.get("summary") or {}).get("todos") or []
                originals[cid] = dict(zip(todo_ids(cid, ts), ts))
        original = originals[cid].get(tid)
        if original and original.get("text") != text:
            changed[tid] = text
    return changed


def todo_revision(tid: str, edits: dict[str, str]) -> dict:
    return {"text": edits[tid], "revised": True} if tid in edits else {}


def todo_by_text(conv: str, text: str) -> tuple[str, dict] | None:
    """Match the current displayed wording only. An ambiguous name must not mark an arbitrary action."""
    rows = _todos(conv)
    if not rows and db.episodes_enabled() and (ep := db.episode(conv)) and ep["status"] == "active":
        ts = (ep.get("summary") or {}).get("todos") or []
        rows = list(zip(todo_ids(conv, ts), ts))
    edits = revised_todos()
    hits = [(i, {**t, **todo_revision(i, edits)}) for i, t in rows if edits.get(i, t.get("text")) == text]
    return hits[0] if len(hits) == 1 else None


def todo(id: str) -> dict | None:
    """The todo with this id, from its conversation's summary or an active L2 episode's summary."""
    cid = id.split(":", 1)[0]
    if db.episodes_enabled() and (ep := db.episode(cid)) and ep.get("status") == "active":
        ts = (ep.get("summary") or {}).get("todos") or []
        return next((t for i, t in zip(todo_ids(ep["id"], ts), ts) if i == id), None)
    id = resolve_todo(id)
    return next((t for i, t in _todos(id.split(":", 1)[0]) if i == id), None)


def resolve_todo(id: str) -> str:
    cid = id.split(":", 1)[0]
    seen = set()
    while cid not in seen:
        seen.add(cid)
        r = db.conn().execute("SELECT new FROM conversation_aliases WHERE old = ?", (cid,)).fetchone()
        if not r:
            break
        cid = r[0]
        id = f"{cid}:merged-{hashlib.sha1(id.encode()).hexdigest()[:24]}"
    return id


def _dismissed(c: sqlite3.Connection) -> dict[str, str]:
    """Map to dismissal time. Read-only exports can predate this table."""
    if not c.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='todo_dismissals'").fetchone():
        return {}
    return dict(c.execute("SELECT id, at FROM todo_dismissals"))


def _marked(c: sqlite3.Connection) -> dict[str, str]:
    return dict(c.execute("SELECT id, mark FROM todo_marks"))


def closed_todos() -> dict[str, str]:
    """Direct user actions for display. Dismissal is never evidence of completion."""
    c = db.conn()
    return dict.fromkeys(_dismissed(c), "dismiss") | _marked(c)


def todo_outcome(state: str | None) -> str:
    """A manual completion is a historical mark, possibly from the original bulk-clear UI."""
    if state == "done":
        return "user_marked_done"
    return state if state in ("auto_done", "auto_dropped") else "unknown"


def wrong_todos(device: str | None, n: int = 20) -> list[dict]:
    """The last n todos marked 不对 in this device's conversations, the newest mark first: the summary's counter-examples."""
    out = []
    for (i,) in db.conn().execute("SELECT m.id FROM todo_marks m JOIN conversations c ON c.id = m.conv"
                               " WHERE m.mark = 'wrong' AND c.device IS ? ORDER BY m.at DESC", (device,)):
        if len(out) == n:
            break
        if t := todo(i):
            out.append(t)
    return out


CLOSE = ("done", "dropped", "stale")  # the automatic marks (todo_auto) that close a todo; hint only shows, seen only dates a mention


def same_todos() -> dict[str, str]:
    """Id to its group's head of the todos merged as one (todo_same)."""
    return {r[0]: r[1] for r in db.conn().execute("SELECT id, head FROM todo_same")}


def _groups(same: dict[str, str]) -> dict[str, set[str]]:
    """Head to every id of its group, the head too."""
    out = {}
    for i, h in same.items():
        out.setdefault(h, {h}).add(i)
    return out


def group_of(i: str, same: dict[str, str] | None = None) -> set[str]:
    same = same_todos() if same is None else same
    return _groups(same).get(same.get(i, i), {i})


def auto_marks() -> dict[str, dict]:
    """Todo id to its standing automatic mark (a todo_auto row): the newest not undone that closes it, else the newest
    hint; a group's (todo_same) stands for each of its todos. A group with a todo marked by hand (todo_marks) has none:
    a mark always beats an automatic one."""
    marks, same, by = _marked(db.conn()), same_todos(), {}
    edited_groups = {same.get(i, i) for i in revised_todos()}
    rank = {"hint": 0, "stale": 1, "done": 2, "dropped": 2}
    for r in db.conn().execute("SELECT * FROM todo_auto WHERE undone_at IS NULL AND kind != 'seen' ORDER BY at, rowid"):
        h = same.get(r["todo"], r["todo"])
        if h in edited_groups:
            continue
        # A timer or weak hint cannot replace an evidenced resolution, even if it arrives later.
        if h not in by or rank[r["kind"]] >= rank[by[h]["kind"]]:
            by[h] = dict(r)
    groups, out = _groups(same), {}
    for h, r in by.items():
        if not (ids := groups.get(h, {h})) & marks.keys():
            out |= dict.fromkeys(ids, r)
    return out


def _todo_states(*, include_hidden: bool) -> dict[str, str]:
    """Expand the effective state to every member. User result marks override automatic evidence."""
    marks, same = _marked(db.conn()), same_todos()
    groups = _groups(same)
    out = {i: "auto_" + r["kind"] for i, r in auto_marks().items()
           if r["kind"] in ("done", "dropped") or include_hidden and r["kind"] == "stale"}
    if include_hidden:
        for i in _dismissed(db.conn()):
            for k in groups.get(same.get(i, i), {i}):
                if out.get(k) not in ("auto_done", "auto_dropped"):
                    out[k] = "dismiss"
    for i, m in marks.items():
        for k in groups.get(same.get(i, i), {i}):
            out[k] = marks.get(k, m)
    return out


def fulfillment_todos() -> dict[str, str]:
    """Result marks for evidence processing. Hidden promises can still receive subsequent evidence."""
    return _todo_states(include_hidden=False)


def shut_todos() -> dict[str, str]:
    """Reasons to exclude a todo from due lists and recaps. Use todo_outcome for questions about results."""
    return _todo_states(include_hidden=True)


def auto_view(r: dict | None) -> dict | None:
    """An automatic mark as the pages show it: why, and the sentence it rests on (src, its start at, its id), who said
    it, the model and when it judged."""
    return r and {"kind": r["kind"], "reason": r["reason"], "conv": r["src"], "at": r["at_said"], "sentence": r["sentence"],
                  "speaker": r["speaker"], "quote": r["quote"], "model": r["model"], "judged_at": r["at"]}


def done_hints() -> dict[str, dict]:
    """Todo id to a sentence that suggests it is done ({conv, at, quote…}; todo_auto hints): shown, never a mark."""
    return {i: auto_view(r) for i, r in auto_marks().items() if r["kind"] == "hint"}


def add_auto(rows: list[dict]) -> list[dict]:
    """Keep what todo_auto.py found (todo_auto rows, without undone_at), the rows it took. Never over a mark by hand; a
    quote already kept (undone too) is not kept again, and after an undo of the group's a todo closes only on a quote said
    later than the one undone; stale only once."""
    took = []
    with db.tx() as c:
        marks, same, edits = _marked(c), same_todos(), revised_todos()
        for r in rows:
            ids = group_of(r["todo"], same)
            if ids & marks.keys() or ids & edits.keys():
                continue
            q = ",".join("?" * len(ids))
            had = c.execute(f"SELECT kind, at_said, undone_at FROM todo_auto WHERE todo IN ({q}) AND kind != 'seen'", (*ids,)).fetchall()
            if r["kind"] == "stale" and any(k == "stale" for k, _, _ in had):
                continue
            if r["kind"] in ("done", "dropped") and any(u and a and a >= (r.get("at_said") or "") for k, a, u in had if k != "stale"):
                continue
            cur = c.execute("INSERT OR IGNORE INTO todo_auto VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)",
                            (r["todo"], r["todo"].split(":", 1)[0], r["kind"], r.get("reason") or "", *(r.get(k) for k in (
                                "src", "sentence", "at_said", "speaker", "quote", "model")), r.get("at") or dt.datetime.now().isoformat(timespec="seconds")))
            if cur.rowcount:
                took.append(r)
    return took


def undo_auto(id: str) -> int:
    """The undo of the automatic marks of id's group (closing ones and hints): the rows stay, undone now. How many."""
    ids = group_of(resolve_todo(id))
    with db.tx() as c:
        return c.execute(f"UPDATE todo_auto SET undone_at = ? WHERE todo IN ({','.join('?' * len(ids))}) AND undone_at IS NULL AND kind != 'seen'",
                         (dt.datetime.now().isoformat(timespec="seconds"), *ids)).rowcount


def merge_same(ids: list[str], model: str | None = None):
    """These todos are one: their groups become one, its head the first said (the smallest id: conversation, then time)."""
    with db.tx() as c:
        same = same_todos()
        heads = {same.get(i, i) for i in ids}
        if any(same.get(i, i) in heads for i in revised_todos()):
            return
        groups = _groups(same)
        all_ids = set(ids).union(*(groups.get(h, {h}) for h in heads))
        head = min(all_ids)
        now = dt.datetime.now().isoformat(timespec="seconds")
        c.executemany("INSERT OR REPLACE INTO todo_same VALUES (?, ?, ?, ?)", [(i, head, model, now) for i in all_ids if i != head and same.get(i) != head])
        c.execute("DELETE FROM todo_same WHERE id = ?", (head,))


def move_todos(c: sqlite3.Connection, ids: dict[str, str]):
    """Todos given new ids (a merge, a split; old to new): their automatic marks, gate verdicts and groups follow."""
    from alldayrec import memory
    for old, new in ids.items():
        memory.move_todo(c, old, new)
        c.execute("UPDATE todo_dismissals SET id = ?, conv = ? WHERE id = ?", (new, new.split(":", 1)[0], old))
        c.execute("UPDATE todo_auto SET todo = ?, conv = ? WHERE todo = ?", (new, new.split(":", 1)[0], old))
        c.execute("UPDATE todo_gate SET todo = ?, conv = ? WHERE todo = ?", (new, new.split(":", 1)[0], old))
        c.execute("UPDATE todo_same SET id = ? WHERE id = ?", (new, old))
        c.execute("UPDATE todo_same SET head = ? WHERE head = ?", (new, old))


def todos_since(lo: str, hi: str) -> list[tuple[dict, str, dict]]:
    """(conversation_or_episode, id, todo) of the done summaries started in [lo, hi), newest first.
    When episodes are enabled for the tenant, active episode members are excluded and replaced by their episode's
    deduplicated todos."""
    member_map = db.active_episode_member_map()
    out = []
    for r in db.conn().execute("SELECT c.*, s.body FROM conversations c JOIN summaries s ON s.conversation = c.id"
                            " WHERE c.start >= ? AND c.start < ? AND s.status = 'done' ORDER BY c.start DESC", (lo, hi)):
        conv = db._conversation(r)
        if conv["id"] in member_map:
            continue
        ts = json.loads(r["body"]).get("todos") or []
        out += [(conv, i, t) for i, t in zip(todo_ids(conv["id"], ts), ts)]
    if db.episodes_enabled():
        for ep in db.episodes(lo, hi, status="active"):
            ts = (ep.get("summary") or {}).get("todos") or []
            out += [(ep, i, t) for i, t in zip(todo_ids(ep["id"], ts), ts)]
        out.sort(key=lambda x: x[0]["start"], reverse=True)
    return out


def sources(ids: set[str]) -> list[dict]:
    """Where each todo of a group was said, the first first: {id, conv, at, quote, title, start}."""
    out = []
    for i in sorted(ids):
        cid = i.split(":", 1)[0]
        if (t := todo(i)) is not None:
            if db.episodes_enabled() and (ep := db.episode(cid)) and ep.get("status") == "active":
                out.append({"id": i, "conv": ep["id"], "episode_id": ep["id"], "at": t.get("at"), "quote": t.get("quote"),
                            "title": (ep.get("summary") or {}).get("title"), "start": ep["start"]})
            elif c := db.conversation(cid):
                out.append({"id": i, "conv": cid, "at": t.get("at"), "quote": t.get("quote"), "title": (db.summary(cid) or {}).get("title"), "start": c["start"]})
    return out


class MarkConflict(ValueError):
    """The client is trying to dismiss a result or undo a mark that has changed."""


def set_todo_mark(c: sqlite3.Connection, tid: str, mark: str | None, at: str):
    """The caller owns the transaction. A visibility action must never overwrite a result."""
    cid = tid.partition(":")[0]
    if mark == "dismiss":
        c.execute("INSERT OR IGNORE INTO todo_dismissals (id,conv,at) SELECT ?,?,? "
                  "WHERE NOT EXISTS (SELECT 1 FROM todo_marks WHERE id=?)", (tid, cid, at, tid))
    else:
        c.execute("DELETE FROM todo_dismissals WHERE id=?", (tid,))
        if mark is None:
            c.execute("DELETE FROM todo_marks WHERE id=?", (tid,))
        else:
            c.execute("INSERT OR REPLACE INTO todo_marks VALUES (?,?,?,?)", (tid, cid, mark, at))


def restore_episode_marks(c: sqlite3.Connection, ep: dict):
    """Sync marks to their original sources on unmerge, including a structural invalidation."""
    eid = ep["id"]
    marks = {r[0]: (r[1], r[2]) for r in c.execute(
        "SELECT id,'dismiss',at FROM todo_dismissals WHERE conv=? UNION ALL "
        "SELECT id,mark,at FROM todo_marks WHERE conv=?", (eid, eid))}
    todos = (ep.get("summary") or {}).get("todos") or []
    for tid, t in zip(todo_ids(eid, todos), todos):
        if tid in marks:
            for source in t.get("source_todo_ids") or []:
                if isinstance(source, str) and ":" in source:
                    set_todo_mark(c, resolve_todo(source), *marks[tid])


def mark_todos(ids: list[str], mark: str | None, *, actor: str = "user", if_mark: str | None = None):
    """Set a user result or dismiss from reminders, mirroring through current episode membership.
    Resolve aliases and check conditional undo under the same write lock as the update."""
    with db.tx(durable=True) as c:
        before = closed_todos()
        direct = list(dict.fromkeys(resolve_todo(i) for i in ids))
        if if_mark is not None and any(before.get(i) != if_mark or not todo(i) for i in direct):
            raise MarkConflict("mark changed")
        same = same_todos()
        groups = _groups(same)
        targets = dict.fromkeys(direct, mark)
        ep_on = db.episodes_enabled()
        # A grouped reminder has a single dismissal. Its other mentions must stay reversible as well.
        # Completing it explicitly clears dismissals but does not assign a result to another source.
        pending = list(direct)
        while pending:
            tid = pending.pop()
            value = targets[tid]
            if value == "dismiss" and before.get(tid) in ("done", "wrong"):
                raise MarkConflict("already marked")
            if if_mark == "dismiss" and before.get(tid) in ("done", "wrong"):
                raise MarkConflict("source mark changed")
            for peer in groups.get(same.get(tid, tid), ()):
                if peer not in targets and (value == "dismiss" or before.get(peer) == "dismiss"):
                    targets[peer] = "dismiss" if value == "dismiss" else None
                    pending.append(peer)
            cid = tid.partition(":")[0]
            if not ep_on or not (ep := db.episode(cid, c)) or ep["status"] != "active":
                continue
            ts = (ep.get("summary") or {}).get("todos") or []
            matched = next((t for key, t in zip(todo_ids(cid, ts), ts) if key == tid), {})
            for source in matched.get("source_todo_ids") or []:
                if not isinstance(source, str) or ":" not in source:
                    continue
                src = resolve_todo(source)
                if src not in targets:
                    targets[src] = value
                    pending.append(src)

        now = dt.datetime.now().isoformat(timespec="microseconds")
        for tid, value in targets.items():
            set_todo_mark(c, tid, value, now)
        # An L2 item inherits a value only if all of its source items agree.
        if ep_on:
            after = before | targets
            seen_eps = set()
            for cid in {tid.partition(":")[0] for tid in targets}:
                ep = db.episode_for_conversation(cid, active_only=True, c=c)
                if not ep or ep["id"] in seen_eps:
                    continue
                seen_eps.add(ep["id"])
                ts = (ep.get("summary") or {}).get("todos") or []
                for tid, item in zip(todo_ids(ep["id"], ts), ts):
                    srcs = {resolve_todo(s) for s in item.get("source_todo_ids") or []
                            if isinstance(s, str) and ":" in s}
                    if not srcs.intersection(targets):
                        continue
                    values = {after.get(s) for s in srcs}
                    value = next(iter(values)) if len(values) == 1 else None
                    if after.get(tid) != value:
                        set_todo_mark(c, tid, value, now)
                        targets[tid] = value

        from alldayrec import memory
        memory.record_marks(c, direct, [i for i in targets if i not in direct], actor)


def preserve_todos(conv: str, old: list[dict], new: list[dict], c: sqlite3.Connection) -> list[dict]:
    """Pin a uniquely matched action to its old ID; keep unmatched marked actions unchanged. Marks never move.
    Text, else quote, must match uniquely on both sides with the same owner/recipient. New actions get fresh IDs,
    so a removed action's ID (including a cached recap's) cannot be reused by another action. A mark here is one by
    hand, an automatic one (todo_auto: its evidence and undo stay shown) or a group of the same (todo_same)."""
    marks = {r[0] for r in c.execute("SELECT id FROM todo_marks WHERE conv = ? UNION SELECT todo FROM todo_auto WHERE conv = ? AND kind != 'seen'"
                                     " UNION SELECT id FROM todo_dismissals WHERE conv = ?"
                                     " UNION SELECT todo FROM todo_gate WHERE conv = ? AND restored_at IS NOT NULL"
                                     " UNION SELECT todo_id FROM memory_items WHERE origin=? AND manual=1 AND todo_id IS NOT NULL"
                                     " UNION SELECT id FROM todo_same UNION SELECT head FROM todo_same", (conv, conv, conv, conv, "summary:" + conv))
             if r[0].split(":", 1)[0] == conv}
    before = list(zip(todo_ids(conv, old), old))
    after = [{k: v for k, v in t.items() if k not in ("id", "mark")} for t in new]
    used = set()
    for id, t in before:
        matches = []
        for key in ("text", "quote"):
            def same(n):
                return t.get(key) and n.get(key) == t[key] and all(n.get(k) == t.get(k) for k in ("owner", "to"))
            matches = [i for i, n in enumerate(new) if same(n)]
            if len(matches) == 1 and sum(bool(same(n)) for n in old) == 1:
                break
            matches = []
        if matches and matches[0] not in used:
            after[matches[0]]["id"] = id
            used.add(matches[0])
        elif id in marks:
            after.append({**t, "id": id})
    reserved = marks | {i for i, _ in before}
    for t in after:
        if "id" not in t:
            id = f"{conv}:{secrets.token_hex(16)}"
            while id in reserved:
                id = f"{conv}:{secrets.token_hex(16)}"
            t["id"] = id
        reserved.add(t["id"])
    return after


def rename_todos(conv: str, frm: str, to: str, c: sqlite3.Connection) -> dict:
    """Apply an authorized full-label rename immediately; record changed fields by pinned ID for merge-safe undo."""
    s, changed = db.summary(conv), {}
    if not s or not s.get("todos"):
        return changed
    for id, t in zip(todo_ids(conv, s["todos"]), s["todos"]):
        t["id"] = id
        fields = {k: t[k] for k in ("owner", "to") if t.get(k) == frm}
        if fields:
            changed[id] = fields
            t.update({k: to for k in fields})
    memory_writes.put_summary(s, c)
    return changed


def undo_todo_rename(conv: str, changed: dict, to: str, c: sqlite3.Connection):
    s = db.summary(conv)
    if not s or not changed:
        return
    for id, t in zip(todo_ids(conv, s.get("todos") or []), s.get("todos") or []):
        for k, value in changed.get(id, {}).items():
            if t.get(k) == to:
                t[k] = value
    memory_writes.put_summary(s, c)


def todo_view(conv: dict, s: dict, i: str, t: dict, closed: dict, al: dict, auto: dict,
              edits: dict[str, str] | None = None) -> dict:
    """A todo as the pages show it: with its id and mark, the sentence it came from, whom it is to (an alias as its
    person; none given: the others in the conversation), the conversation's title and start, and its automatic mark
    (auto: auto_marks'): a hint as done_hint, one that closes it as auto."""
    edits = revised_todos() if edits is None else edits
    to, a = al.get(t.get("to"), t.get("to")), auto.get(i)
    return {"id": i, "mark": closed.get(i), "done_hint": auto_view(a) if a and a["kind"] == "hint" else None,
            "auto": auto_view(a) if a and a["kind"] in CLOSE else None, "conv": conv["id"], "text": t.get("text"), "to": t.get("to"),
            **todo_revision(i, edits), **{k: t.get(k) for k in ("due", "due_date", "due_certainty", "at", "quote")}, "title": s.get("title"), "start": conv["start"],
            "with": [to] if to else [al.get(p, p) for p in conv["participants"] if p not in ("我", "S?")]}


def due_todos(day: str) -> list[dict]:
    """My todos due on day (YYYY-MM-DD) or before and not closed, oldest due first, each with its age_days past due and
    stale: past due over 7 days, over 3 for a due said as the same or the next day (SAME_DAY). Only summaries from prompt
    v8 on date them. Not closed: no mark, none automatic that closes it (shut_todos), and not folded by todo_gate when on.
    Todos merged as one (todo_same) are one, the newest said with a due (a due put off is the one that counts), with
    sources: where each was said. When tenant episodes is on, active episode member L1 todos are excluded and replaced by
    their episode's deduplicated todos."""
    closed, shut, folded, al, auto, same, newest = closed_todos(), shut_todos(), folded_todos(), db.aliases(), auto_marks(), same_todos(), {}
    member_map = db.active_episode_member_map()
    edits = revised_todos()
    for r in db.conn().execute("SELECT c.*, s.body FROM summaries s JOIN conversations c ON c.id = s.conversation"
                            " WHERE s.prompt_version >= 8 AND s.status = 'done'"):
        conv = db._conversation(r)
        if conv["id"] in member_map:
            continue
        s = json.loads(r["body"])
        for i, t in visible_todos(conv["id"], s.get("todos") or [], folded=folded):
            said = t.get("at") or conv["start"]
            if not t.get("unsupported") and t.get("owner") == "我" and t.get("due_date") and i not in shut and said > newest.get(h := same.get(i, i), ("",))[0]:
                newest[h] = (said, conv, s, i, t)
    if db.episodes_enabled():
        for ep in db.episodes(status="active"):
            s = ep.get("summary") or {}
            ts = s.get("todos") or []
            for i, t in zip(todo_ids(ep["id"], ts), ts):
                if i in folded:
                    continue
                said = t.get("at") or ep["start"]
                if not t.get("unsupported") and t.get("owner") == "我" and t.get("due_date") and i not in shut and said > newest.get(h := same.get(i, i), ("",))[0]:
                    newest[h] = (said, ep, s, i, t)
    out = []
    for h, (_, conv, s, i, t) in newest.items():
        if t["due_date"] <= day:
            age = (dt.date.fromisoformat(day) - dt.date.fromisoformat(t["due_date"])).days
            extra = {}
            if conv.get("kind") == "episode":
                extra["episode_id"] = conv["id"]
                if t.get("source_conv"):
                    extra["source_conv"] = t["source_conv"]
            out.append({**todo_view(conv, s, i, t, closed, al, auto, edits), **extra, "age_days": age,
                        "stale": age > (3 if any(w in (t.get("due") or "") for w in SAME_DAY) else 7),
                        **({"sources": sources(group_of(h, same))} if h in same.values() else {})})
    return sorted(out, key=lambda t: (t["due_date"], t["conv"]))


def dismissed_todos() -> list[dict]:
    """User-hidden reminders, latest first. Keep the individual origin reachable after a partial episode undo."""
    marked, auto, al, same = closed_todos(), auto_marks(), db.aliases(), same_todos()
    hidden = _dismissed(db.conn())
    edits = revised_todos()
    members = db.active_episode_member_map()
    groups = _groups(same)
    mirrored = set()
    for eid in set(members.values()) & {tid.partition(":")[0] for tid in hidden}:
        ep = db.episode(eid)
        todos = ((ep or {}).get("summary") or {}).get("todos") or []
        for tid, t in zip(todo_ids(eid, todos), todos):
            if tid in hidden:
                mirrored.update(t.get("source_todo_ids") or [])
    out = {}
    for tid, at in sorted(hidden.items(), key=lambda x: x[1], reverse=True):
        head = same.get(tid, tid)
        if tid in mirrored or head in out or marked.get(tid) != "dismiss":
            continue
        if not (t := todo(tid)):
            continue
        cid = tid.partition(":")[0]
        if db.episodes_enabled() and (ep := db.episode(cid)) and ep["status"] == "active":
            row = {**todo_view(ep, ep.get("summary") or {}, tid, t, marked, al, auto, edits), "episode_id": cid}
        elif conv := db.conversation(cid):
            row = todo_view(conv, db.summary(cid) or {}, tid, t, marked, al, auto, edits)
        else:
            continue
        out[head] = {**row, "owner": t.get("owner"), "dismissed_at": at}
        if head in groups:
            out[head]["sources"] = sources(groups[head])
    return list(out.values())


def auto_todos(since: str) -> list[dict]:
    """The todos (anyone's) closed automatically since then and not undone, one per group, the last judged first: as the
    due list has them (todo_view) with their owner, and with sources when merged. Folded todos are excluded when todo_gate is on;
    active episode member L1 todos are excluded when episodes is on."""
    closed, folded, al, auto, same, out = closed_todos(), folded_todos(), db.aliases(), auto_marks(), same_todos(), {}
    member_map = db.active_episode_member_map()
    edits = revised_todos()
    for i, r in auto.items():
        cid = i.split(":", 1)[0]
        if cid in member_map:
            continue
        if r["kind"] in CLOSE and r["at"] >= since and i not in folded and (h := same.get(i, i)) not in out and (t := todo(i)) is not None:
            if db.episodes_enabled() and (ep := db.episode(cid)) and ep.get("status") == "active":
                out[h] = {**todo_view(ep, ep.get("summary") or {}, i, t, closed, al, auto, edits), "episode_id": ep["id"], "owner": t.get("owner")}
            elif c := db.conversation(cid):
                out[h] = {**todo_view(c, db.summary(c["id"]) or {}, i, t, closed, al, auto, edits), "owner": t.get("owner")}
            else:
                continue
            if len(g := group_of(i, same)) > 1:
                out[h]["sources"] = sources(g)
    return sorted(out.values(), key=lambda v: v["auto"]["judged_at"], reverse=True)


def auto_closed_on(day: str) -> int:
    """How many todos (groups) were closed automatically on day (YYYY-MM-DD) and stay so, excluding folded todos when todo_gate is on."""
    from alldayrec import account_time
    clock = account_time.clock()
    folded = folded_todos()
    member_map = db.active_episode_member_map()
    return len({(r["todo"], r["kind"], r["at"]) for i, r in auto_marks().items()
                if r["kind"] in CLOSE and clock.day(r["at"]) == day and i not in folded and i.split(":", 1)[0] not in member_map})


def put_todo_gates(rows: list[dict], c: sqlite3.Connection | None = None):
    """Persist todo_gate verdicts for one or more todos, preserving any prior owner restore."""
    if not rows:
        return
    sql = (
        "INSERT INTO todo_gate (todo, conv, decision, l0_rule, horizon, status, audience, relation, specificity,"
        " reason, model, prompt_version, fail_open, judged_at, restored_at)"
        " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)"
        " ON CONFLICT(todo) DO UPDATE SET"
        " conv=excluded.conv, decision=excluded.decision, l0_rule=excluded.l0_rule,"
        " horizon=excluded.horizon, status=excluded.status, audience=excluded.audience,"
        " relation=excluded.relation, specificity=excluded.specificity, reason=excluded.reason,"
        " model=excluded.model, prompt_version=excluded.prompt_version, fail_open=excluded.fail_open,"
        " judged_at=excluded.judged_at, restored_at=todo_gate.restored_at"
    )
    params = [
        (
            r["todo"], r["conv"], r["decision"], r.get("l0_rule"),
            r.get("horizon"), r.get("status"), r.get("audience"), r.get("relation"), r.get("specificity"),
            r.get("reason") or "", r.get("model"), r.get("prompt_version"),
            1 if r.get("fail_open") else 0,
            r.get("judged_at") or dt.datetime.now().isoformat(timespec="seconds"),
        )
        for r in rows
    ]
    if c is not None:
        c.executemany(sql, params)
    else:
        with db.tx() as t:
            t.executemany(sql, params)


def todo_gates(conv: str | None = None) -> dict[str, dict]:
    """Todo id to raw todo_gate row dict (for one conversation or the whole store)."""
    if conv is None:
        cur = db.conn().execute("SELECT * FROM todo_gate")
    else:
        cur = db.conn().execute("SELECT * FROM todo_gate WHERE conv = ?", (db.resolve_conversation(conv),))
    return {r["todo"]: dict(r) for r in cur}


def todo_gate_row(id: str) -> dict | None:
    """One todo's raw todo_gate row, or None."""
    r = db.conn().execute("SELECT * FROM todo_gate WHERE todo = ?", (resolve_todo(id),)).fetchone()
    return dict(r) if r else None


def gate_view(r: dict | None) -> dict | None:
    """A todo_gate row as the HTTP API returns it."""
    return r and {
        "decision": r["decision"],
        "l0_rule": r["l0_rule"],
        "horizon": r["horizon"],
        "status": r["status"],
        "audience": r["audience"],
        "relation": r["relation"],
        "specificity": r["specificity"],
        "reason": r["reason"],
        "model": r["model"],
        "prompt_version": r["prompt_version"],
        "fail_open": bool(r["fail_open"]),
        "judged_at": r["judged_at"],
        "restored": r["restored_at"] is not None,
        "restored_at": r["restored_at"],
    }


def folded_todos() -> set[str]:
    """Todo ids currently folded by todo_gate: non-empty only when the tenant's todo_gate is 'on'."""
    if tenant.T().todo_gate != "on":
        return set()
    return {r[0] for r in db.conn().execute("SELECT todo FROM todo_gate WHERE decision = 'fold' AND restored_at IS NULL")}


def visible_todos(conv: str | dict, todos: list[dict] | None = None, folded: set[str] | None = None) -> list[tuple[str, dict]]:
    """(todo_id, todo) pairs for a conversation excluding folded todos when todo_gate is 'on'."""
    if isinstance(conv, dict):
        cid = conv["id"]
        ts = ((conv.get("summary") or {}).get("todos") or []) if todos is None else todos
    else:
        cid = db.resolve_conversation(conv)
        ts = ((db.summary(cid) or {}).get("todos") or []) if todos is None else todos
    if not ts:
        return []
    hidden = folded_todos() if folded is None else folded
    return [(i, t) for i, t in zip(todo_ids(cid, ts), ts) if i not in hidden]


def set_todo_restored(id: str, restored: bool) -> dict | None:
    """Restore (or un-restore) a folded todo; returns updated row dict, or None when no folded gate row exists."""
    tid = resolve_todo(id)
    now = dt.datetime.now().isoformat(timespec="seconds") if restored else None
    with db.tx() as c:
        cur = c.execute("UPDATE todo_gate SET restored_at = ? WHERE todo = ? AND decision = 'fold'", (now, tid))
        if not cur.rowcount:
            return None
        r = c.execute("SELECT * FROM todo_gate WHERE todo = ?", (tid,)).fetchone()
        return dict(r) if r else None


def split_todos(t, cid, ids, s, where):
    todos, owner = [[] for _ in ids], {}
    for tid, todo in zip(todo_ids(cid, s.get("todos") or []), s.get("todos") or []):
        pid = where(todo.get("at"))
        if pid == cid:
            todos[0].append({**todo, "id": tid})
        else:
            owner[tid] = (f"{pid}:split-{hashlib.sha1(tid.encode()).hexdigest()[:24]}", pid)
            todos[ids.index(pid)].append({**todo, "id": owner[tid][0]})
    for tid, (nid, pid) in owner.items():
        t.execute("UPDATE todo_marks SET id = ?, conv = ? WHERE id = ?", (nid, pid, tid))
    move_todos(t, {tid: nid for tid, (nid, _) in owner.items()})
    for rowid, at in t.execute("SELECT rowid, at_said FROM todo_auto WHERE src = ?", (cid,)).fetchall():
        t.execute("UPDATE todo_auto SET src = ? WHERE rowid = ?", (where(at), rowid))  # the quote's part
    return todos, owner


def merge_todos(t, old, new, ids, voices, mapping, rewrite):
    # Todo identity includes its conversation. Pin a unique identity first, then rewrite cached recap IDs.
    src = db.summary(old) or {}
    dst = db.summary(new) or {"conversation": new, "status": "pending"}
    moved = []
    for tid, todo in zip(todo_ids(old, src.get("todos") or []), src.get("todos") or []):
        nid = f"{new}:merged-{hashlib.sha1(tid.encode()).hexdigest()[:24]}"
        ids[tid] = nid
        moved.append({**rewrite(todo, ids, voices, mapping), "id": nid})
    # Also keep a mark whose summary is missing/corrupt. It must not silently become another action's mark.
    for r in t.execute("SELECT * FROM todo_marks WHERE conv = ?", (old,)).fetchall():
        nid = ids.setdefault(r["id"], f"{new}:merged-{hashlib.sha1(r['id'].encode()).hexdigest()[:24]}")
        t.execute("UPDATE todo_marks SET id = ?, conv = ? WHERE id = ?", (nid, new, r["id"]))
    move_todos(t, {k: v for k, v in ids.items() if ":" in k})
    t.execute("UPDATE todo_auto SET src = ? WHERE src = ?", (new, old))
    dst["todos"] = (dst.get("todos") or []) + moved
    return dst


# db re-exports this module's stable API. Resolve its other stores only after defining that API.
from alldayrec import db
