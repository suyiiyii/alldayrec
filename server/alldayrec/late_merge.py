"""Attach late final rows and merge closed conversations, with all references in one transaction.

Only a later conversation's anonymous labels may change. Earlier rows and user edits stay intact.
"""
import datetime as dt
import hashlib
import json
import re

import numpy as np

from alldayrec import core, db
from alldayrec.conversations import counts_as_speech, GAP_S, IGNORE, MAX_S, split
from alldayrec.diarist import TH
from alldayrec.summary import MIN_SPEECH_S
from alldayrec.tenant import T

P = dt.datetime.fromisoformat
ANON = re.compile(r"S\d+")


def unit(e):
    return e / max(float(np.linalg.norm(e)), 1e-12)


def label_map(labels, vectors: dict, target: dict, used: set, *, tracked=()) -> dict:
    """Diarist's cosine distance and threshold; reserve every occupied label before assigning new ones."""
    out = {}
    # Only new late rows carry track provenance. In particular, merging existing
    # conversations or undoing a split must not reinterpret historical labels.
    labels = set(labels)
    protected = labels.intersection(tracked) if tracked and core.diarizer() is not None else set()
    claimed = {l for l in protected if not ANON.fullmatch(l)}
    # A new alias created to keep tracks apart must not become a candidate for an old label.
    for label in sorted(labels, key=lambda k: (k in protected, k)):
        if not ANON.fullmatch(label):
            out[label] = label
            continue
        e = vectors.get(label)
        score, near = max(((float(unit(e) @ unit(v)), k) for k, v in target.items() if v is not None),
                          default=(-1.0, None)) if e is not None else (-1.0, None)
        if near is not None and score > 1 - TH and (label not in protected or near not in claimed):
            out[label] = near
        else:
            n = max([int(x[1:]) for x in used if ANON.fullmatch(x)] or [0]) + 1
            out[label] = f"S{n}"
            used.add(out[label])
        if label in protected:
            claimed.add(out[label])
        if e is not None:
            target.setdefault(out[label], e)
    return out


def rewrite(value, ids: dict, voices: dict | None = None, labels: dict | None = None, field: str = ""):
    """Rewrite structured IDs (including dictionary keys), never replace words in users' prose."""
    if isinstance(value, dict):
        cid = value.get("conv") or value.get("conversation")
        if isinstance(cid, str) and cid in ids and voices:
            labels = {k.split("|", 1)[1]: v.split("|", 1)[1] for k, v in voices.items() if k.startswith(cid + "|")}
        return {rewrite(k, ids, voices): rewrite(v, ids, voices, labels, k) for k, v in value.items()}
    if isinstance(value, list):
        return [rewrite(x, ids, voices, labels, field) for x in value]
    if not isinstance(value, str):
        return value
    if field in ("text", "quote", "title", "summary", "content", "note", "clip_text", "name"):
        return value
    if voices and value in voices:
        return voices[value]
    if value in ids:
        return ids[value]
    for old, new in ids.items():
        if ":" not in old and value.startswith(old + "|"):
            return new + "|" + (labels or {}).get(value[len(old) + 1:], value[len(old) + 1:])
    if labels and field in ("speaker", "label", "who", "by", "owner", "to", "participants"):
        return labels.get(value, value)
    return value


def put_voice(t, v: dict):
    """Move a voice without dropping a colliding target's clip or enrolled evidence."""
    from alldayrec import voiceprints
    if not v.get("label") or not voiceprints.policy_allows_others():
        return
    v = {"n": 0, "speech_s": 0.0, "k": 1, **v}
    v["first_sample_ms"] = voiceprints.sample_ms(v.get("first_sample_ms") or v.get("clip_start"), v.get("used"))
    if v.get("e") and not voiceprints.may_extract_at(v["first_sample_ms"]):
        return
    if v.get("used") and not isinstance(v["used"], str):
        v["used"] = json.dumps(v["used"])
    old = t.execute("SELECT * FROM voices WHERE conv = ? AND label = ?", (v["conv"], v["label"])).fetchone()
    if old and voiceprints.may_extract_at(old["first_sample_ms"] or old["clip_start"], old["used"]):
        old = dict(old)
        inputs = [x for x in (old, v) if x.get("e")]
        es = [(db.vec(x["e"]), x.get("k") or 1) for x in inputs]
        # Never certify a partial list of contributors as complete for BG_GATE. A mixed mean
        # still expires with its oldest dated source, even if the retained preview is newer.
        dates = (voiceprints.sample_ms(x.get("first_sample_ms") or x.get("clip_start"), x.get("used")) for x in inputs)
        old["first_sample_ms"] = min((at for at in dates if at is not None), default=None)
        sources = [json.loads(x["used"]) if x.get("used") else None for x in inputs]
        spans = dict.fromkeys(tuple(s) for group in sources for s in group) if sources and all(sources) else None
        old["used"] = json.dumps(list(spans)) if spans else None
        old["e"] = db.blob(unit(sum(e * k for e, k in es))) if es else None
        for k in ("n", "speech_s", "k"):
            old[k] = (old.get(k) or 0) + (v.get(k) or 0)
        v = old
    cols = (*db.V_COLS, "used", "first_sample_ms")
    t.execute(f"INSERT OR REPLACE INTO voices ({','.join(cols)}) VALUES ({','.join('?' * len(cols))})",
              tuple(v.get(k) for k in cols))


def voice_record(cid: str, label: str, e, rows: list[dict], device: str, first_sample_ms=None) -> dict:
    rs = [r for r in rows if r.get("speaker") == label and counts_as_speech(r)]
    best = max(rs, key=db.seconds, default=None)
    return {"conv": cid, "label": label, "device": device, "e": db.blob(e), "k": 1, "n": len(rs),
            "speech_s": sum(db.seconds(r) for r in rs),
            "first_sample_ms": first_sample_ms if first_sample_ms is not None else min((db.ms(r["start"]) for r in rs), default=None),
            **({"clip_start": best["start"], "clip_end": min(best["end"], (P(best["start"]) + dt.timedelta(seconds=10)).isoformat()),
                "clip_text": best.get("text")} if best else {})}


def merge(t, early: dict, later: dict, mapping: dict) -> dict:
    """Every stored conversation reference: relational columns, structured JSON, voice keys and todo IDs."""
    from alldayrec import memory
    old, new = later["id"], early["id"]
    for cid in (old, new):
        memory.materialize(t, "summary:" + cid)
    db.invalidate_episodes_for_convs([old, new], t)
    ids, voices = {old: new}, {f"{old}|{k}": f"{new}|{v}" for k, v in mapping.items()}
    # Todo identity includes its conversation. Pin a unique identity first, then rewrite cached recap IDs.
    src = db.summary(old) or {}
    dst = db.summary(new) or {"conversation": new, "status": "pending"}
    moved = []
    for tid, todo in zip(db.todo_ids(old, src.get("todos") or []), src.get("todos") or []):
        nid = f"{new}:merged-{hashlib.sha1(tid.encode()).hexdigest()[:24]}"
        ids[tid] = nid
        moved.append({**rewrite(todo, ids, voices, mapping), "id": nid})
    # Also keep a mark whose summary is missing/corrupt. It must not silently become another action's mark.
    for r in t.execute("SELECT * FROM todo_marks WHERE conv = ?", (old,)).fetchall():
        nid = ids.setdefault(r["id"], f"{new}:merged-{hashlib.sha1(r['id'].encode()).hexdigest()[:24]}")
        t.execute("UPDATE todo_marks SET id = ?, conv = ? WHERE id = ?", (nid, new, r["id"]))
    db.move_todos(t, {k: v for k, v in ids.items() if ":" in k})
    t.execute("UPDATE todo_auto SET src = ? WHERE src = ?", (new, old))
    dst["todos"] = (dst.get("todos") or []) + moved
    db.put_summary(dst, t)
    from alldayrec import voiceprints
    if voiceprints.policy_allows_others():
        for v in t.execute("SELECT * FROM voices WHERE conv = ?", (old,)).fetchall():
            v = dict(v)
            v.update(conv=new, label=mapping.get(v["label"], v["label"]))
            put_voice(t, v)
        t.execute("DELETE FROM voices WHERE conv = ?", (old,))
    pins = t.execute("SELECT voice, grp FROM apart").fetchall()
    for voice, grp in pins:
        # A group can itself be an unnamed voice's key.
        nv, ng = rewrite(voice, ids, voices), rewrite(grp, ids, voices)
        if (nv, ng) != (voice, grp):
            t.execute("DELETE FROM apart WHERE voice = ? AND grp = ?", (voice, grp))
            t.execute("INSERT OR IGNORE INTO apart VALUES (?, ?)", (nv, ng))
    for table in ("feedback", "stars", "enrolled"):
        t.execute(f"UPDATE {table} SET conv = ? WHERE conv = ?", (new, old))
    # Migrate voiceprint_vault rows to the merged conversation ID while respecting the 1-vote-per-conv unique index
    for vid, vname, vrole, vmodel in t.execute(
        "SELECT id, name, role, model_version FROM voiceprint_vault WHERE source_conv_id = ?", (old,)
    ).fetchall():
        if vrole != "ignored" and t.execute(
            "SELECT 1 FROM voiceprint_vault WHERE COALESCE(name, '') = ? AND role = ? AND model_version = ? AND source_conv_id = ? LIMIT 1",
            (vname or "", vrole, vmodel, new),
        ).fetchone():
            t.execute("DELETE FROM voiceprint_vault WHERE id = ?", (vid,))
        else:
            t.execute("UPDATE voiceprint_vault SET source_conv_id = ? WHERE id = ?", (new, vid))
    h = db.name_hints(old).get(old)
    if h:
        h = rewrite(h, ids, voices, mapping)
        target_h = db.name_hints(new).get(new)
        if target_h:
            target_h["names"] = (target_h.get("names") or []) + (h.get("names") or [])
            h = target_h
        db.put_name_hints(h, t)
    timeline = db.timeline(old)
    if timeline:
        timeline = rewrite(timeline, ids, voices, mapping)
        target_tl = db.timeline(new)
        if target_tl:
            target_tl.setdefault("merged", []).append(timeline)
            timeline = target_tl
        db.put_timeline(new, timeline, t)
    memory.relink(t, old, lambda _: new)
    db.delete_summary(old, t)
    for table, col in (("timelines", "conversation"), ("name_hints", "conv")):
        t.execute(f"DELETE FROM {table} WHERE {col} = ?", (old,))
    for name, body in t.execute("SELECT name, body FROM profiles").fetchall():
        original = json.loads(body)
        changed = rewrite(original, ids, voices)
        if changed != original:
            t.execute("UPDATE profiles SET body = ? WHERE name = ?", (json.dumps(changed, ensure_ascii=False), name))
    for key, body in t.execute("SELECT key, value FROM kv WHERE key LIKE 'recap:%' OR key LIKE 'live:%' OR key IN ('me_centroids','selfvoice')").fetchall():
        if body is not None:
            original = json.loads(body)
            changed = rewrite(original, ids, voices)
            if changed != original:
                db.put_kv(key, changed, t)
    t.execute("INSERT INTO conversation_aliases (old,new,labels) VALUES (?,?,?)", (old, new, json.dumps(mapping)))
    t.execute("DELETE FROM conversations WHERE id = ?", (old,))
    return ids


def remap_rows(t, c: dict, mapping: dict):
    changes = [(k, v) for k, v in mapping.items() if k != v]
    if not changes:
        return
    cases = " ".join("WHEN ? THEN ?" for _ in changes)
    rowids = [r["rowid"] for r in db.conversation_records(c)]
    args = [x for pair in changes for x in pair]
    t.executemany(f"UPDATE sentences SET speaker = CASE speaker {cases} ELSE speaker END WHERE rowid=?",
                  ((*args, rid) for rid in rowids))


def record(group: dict, device: str) -> dict:
    cid = db.new_conversation_id(device, group["start"])
    return {**group, "id": cid, "device": device, "sentences": len(group["sentences"])}


def components(rows: list[dict], convs: list[dict]) -> list[dict]:
    """Only new speech inside a real gap can bridge two deliberately closed conversations, and never across a split's
    wall (split.py), even after late rows in the gap grew either side toward it."""
    speech = sorted((r for r in rows if counts_as_speech(r)), key=lambda r: r["start"])
    def bridges(left, right):
        a, b = P(left["end"]), P(right["start"])
        if b <= a or db.conn().execute("SELECT 1 FROM walls WHERE device = ? AND at >= ? AND at <= ?",
                                       (right.get("device"), left["end"], right["end"])).fetchone():
            return False
        inside = [(max(a, P(r["start"])), min(b, P(r["end"]))) for r in speech
                  if P(r["start"]) < b and P(r["end"]) > a]
        if not inside:
            return False
        end = a
        for lo, hi in inside:
            if (lo - end).total_seconds() >= GAP_S:
                return False
            end = max(end, hi)
        return (b - end).total_seconds() < GAP_S
    out = []
    for c in sorted(convs, key=lambda c: (c["start"], c["id"])):
        if out and (P(c["end"]) - P(out[-1]["start"])).total_seconds() <= MAX_S and bridges(out[-1]["convs"][-1], c):
            out[-1]["convs"].append(c)
            out[-1]["end"] = max(out[-1]["end"], c["end"])
        else:
            out.append({"start": c["start"], "end": c["end"], "convs": [c], "rows": []})
    unassigned = []
    for r in rows:
        choices = []
        for i, comp in enumerate(out):
            start, end = min(r["start"], comp["start"]), max(r["end"], comp["end"])
            distance = max(0.0, (P(comp["start"]) - P(r["end"])).total_seconds(), (P(r["start"]) - P(comp["end"])).total_seconds())
            if distance >= GAP_S or (P(end) - P(start)).total_seconds() > MAX_S:
                continue
            # Never grow across the next closed component merely to attach one row.
            if any(j != i and start < other["end"] and end > other["start"] for j, other in enumerate(out)):
                continue
            choices.append((distance, i))
        if choices:
            comp = out[min(choices)[1]]
            comp["rows"].append(r)
            comp["start"], comp["end"] = min(comp["start"], r["start"]), max(comp["end"], r["end"])
        else:
            unassigned.append(r)
    if unassigned:
        out.append({"convs": [], "rows": unassigned})
    return out


def attach(span: dict, rows: list[dict], vectors: dict, existing_vectors: dict, bad=()) -> tuple[list[dict], list[str]]:
    """Insert-only late rows, attach their connected groups, then move references atomically.

    Existing conversations are intervals; late speech connects them only across gaps shorter than GAP_S.
    Disconnected rows use the same Grouper MIN/MAX rules as the live layer.
    bad: ranges of pieces that would not decode (heard as silence): not committed as processed, the span keeps them.
    """
    from alldayrec import voiceprints
    device = span["device"]
    changed, removed = [], []
    stale_days: dict[str, set[str]] = {}
    with db.tx() as t:
        stamp = span.get("_voice_stamp")
        sampled, prior_ms = span.get("_voice_ms", {}), span.get("_existing_ms", {})
        voiceprints.filter_labels(rows, stamp)
        keep_samples = voiceprints.policy_allows_others() and (stamp is None or stamp == voiceprints.matching_stamp())
        if not keep_samples:
            vectors, existing_vectors = {}, {}
        elif (cutoff := voiceprints.extraction_cutoff_ms()) is not None:
            # An old row must not be renamed from a fresh vector carrying the same anonymous label.
            blocked = {r.get("speaker") for r in rows if db.ms(r["start"]) <= cutoff}
            vectors = {k: v for k, v in vectors.items() if k not in blocked and (k not in sampled or sampled[k] > cutoff)}
            existing_vectors = {cid: {k: v for k, v in vs.items() if k not in prior_ms.get(cid, {}) or prior_ms[cid][k] > cutoff}
                                for cid, vs in existing_vectors.items()}
        current = t.execute("SELECT * FROM late_spans WHERE id=?", (span["id"],)).fetchone()
        if not current or current["status"] in ("done", "failed") or any(current[k] != span[k] for k in ("status", "tries", "ranges")):
            return [], []  # restarted reader/processor invalidated this ASR snapshot, or its commit already succeeded
        from alldayrec.late_store import substantial, subtract, undecodable
        remaining = substantial(subtract(json.loads(current["ranges"]), db.processed(device, current["start_ms"], current["end_ms"])))
        # An open conversation may have appeared while model calls ran: caller retries after it closes.
        from alldayrec.late_store import blocked
        if blocked(span):
            t.execute("UPDATE late_spans SET status = 'deferred', tries = max(0,tries-1) WHERE id = ?", (span["id"],))
            return [], []
        kept = []
        for r in rows:
            # Full containment in one exact uncovered range; existing corrections and overlapping final rows win.
            a, b = round(P(r["start"]).timestamp() * 1000), round(P(r["end"]).timestamp() * 1000)
            # A native start-only token has no duration. Keep its text exactly once, with
            # the instant owned by the half-open range, without inventing a word end.
            instant = a == b and any(w.get("start_ms") == a and "end_ms" not in w for w in r.get("words") or [])
            if not any(lo <= a < hi and (instant or a < b <= hi) for lo, hi in remaining):
                continue
            # A pre-existing row can bridge a clock gap even though its ASR window never heard
            # that gap's audio. Coverage was subtracted at ingestion; an interval overlap alone
            # is not a duplicate. Row identity still protects corrections and retry idempotence.
            if t.execute("SELECT 1 FROM sentences WHERE source = ? AND id = ? LIMIT 1", (device, r["id"])).fetchone():
                continue
            samples = r.pop("_late_embs", None)
            ids = db.insert_sentences(t, [r])
            if samples and keep_samples and T().seg_emb:
                db.put_seg_embs(t, device, [r], ids, samples)
            t.execute("UPDATE sentences SET late = 1, late_job = ? WHERE id = ? AND source = ?", (span["id"], r["id"], device))
            kept.append(r)
        if kept:
            low, high = min(r["start"] for r in kept), max(r["end"] for r in kept)
            # A committed part can contain less than MIN_S of speech and create no conversation.
            # Regroup connected short rows, but never interpret an old S1 with this part's S1 vector.
            new_ids = {r["id"] for r in kept}
            orphaned = [db._sentence(r) | {"_late_job": r["late_job"]} for r in t.execute(
                "SELECT s.* FROM sentences s WHERE s.source=? AND s.late=1 AND s.start>=? AND s.start<=? "
                "AND NOT EXISTS (SELECT 1 FROM conversations c WHERE c.device=s.source AND c.start<=s.start AND c.end>=s.start)",
                (device, (P(low) - dt.timedelta(seconds=MAX_S)).isoformat(),
                 (P(high) + dt.timedelta(seconds=MAX_S)).isoformat())) if r["id"] not in new_ids]
            grouping = [r for group in split(kept + orphaned, min_s=0)
                        if any(r["id"] in new_ids for r in group["sentences"]) for r in group["sentences"]]
            used = {r.get("speaker", "S?") for r in grouping} | set(vectors)
            used.update(label for vs in existing_vectors.values() for label in vs)
            collisions = {r.get("speaker") for r in kept} | set(vectors)
            # Pre-ledger rows have no job ID: disconnected old groups are distinct diarists.
            legacy_jobs = {r["id"]: ("legacy", i) for i, group in enumerate(split(orphaned, min_s=0))
                           for r in group["sentences"]}
            carried_labels, label_jobs = {}, {label: ("current", span["id"]) for label in collisions}
            for r in grouping:
                label = r.get("speaker", "S?")
                if r["id"] in new_ids or not ANON.fullmatch(label):
                    continue
                job = ("job", r["_late_job"]) if r["_late_job"] is not None else legacy_jobs[r["id"]]
                key = (job, label)
                if key not in carried_labels:
                    if label in label_jobs and label_jobs[label] != job:
                        n = max([int(x[1:]) for x in used if ANON.fullmatch(x)] or [0]) + 1
                        carried_labels[key] = f"S{n}"
                        used.add(f"S{n}")
                    else:
                        carried_labels[key] = label
                        label_jobs[label] = job
                r["speaker"] = carried_labels[key]
                t.execute("UPDATE sentences SET speaker=? WHERE id=? AND source=?", (r["speaker"], r["id"], device))
            # Only connected orphan groups participate. Include their neighboring conversations too.
            low, high = min(r["start"] for r in grouping), max(r["end"] for r in grouping)
            convs = [db._conversation(r) for r in t.execute(
                "SELECT * FROM conversations WHERE device = ? AND start <= ? AND end >= ? ORDER BY start, id",
                (device, (P(high) + dt.timedelta(seconds=GAP_S)).isoformat(),
                 (P(low) - dt.timedelta(seconds=GAP_S)).isoformat()))]
            for comp in components(grouping, convs):
                if not comp["rows"]:
                    continue
                cs, rs = comp["convs"], comp["rows"]
                if not cs:
                    for group in split(rs):
                        rec = record(group, device)
                        db.insert_conversation(t, rec)
                        for label in rec["participants"]:
                            if label in vectors:
                                put_voice(t, voice_record(rec["id"], label, vectors[label], group["sentences"], device, sampled.get(label)))
                        changed.append(rec)
                        stale_days[rec["id"]] = {rec["start"][:10], rec["end"][:10]}
                    continue
                early, *later = cs
                new_ids = {r["id"] for r in kept}
                for c in cs:
                    for label, e in existing_vectors.get(c["id"], {}).items():
                        if label in c["participants"] and not t.execute("SELECT 1 FROM voices WHERE conv = ? AND label = ? AND e IS NOT NULL", (c["id"], label)).fetchone():
                            prior = [r for r in db.conversation_sentences(c) if r["id"] not in new_ids]
                            put_voice(t, voice_record(c["id"], label, e, prior, device, prior_ms.get(c["id"], {}).get(label)))
                target = {k: v for k, v in existing_vectors.get(early["id"], {}).items() if k in early["participants"]}
                used = set(early["participants"]) | set(target)
                # Historical anonymous voices can be renumbered, never promoted to a name on gap repair.
                anonymous = {k: v for k, v in target.items() if ANON.fullmatch(k)}
                for c in later:
                    lm = label_map(c["participants"], existing_vectors.get(c["id"], {}), anonymous, used)
                    remap_rows(t, c, lm)
                    # merge() does reference migration; rows have already been remapped simultaneously.
                    merge(t, early, c, lm)
                    removed.append(c["id"])
                tracked = {r["speaker"] for r in rs if r.get("_tracked")}
                lm = label_map({r.get("speaker", "S?") for r in rs}, vectors, target, used, tracked=tracked)
                for r in rs:
                    r["speaker"] = lm.get(r.get("speaker"), r.get("speaker"))
                    t.execute("UPDATE sentences SET speaker = ? WHERE id = ? AND source = ?", (r["speaker"], r["id"], device))
                for lab in {r.get("speaker") for r in rs}:
                    keys = [k for k in vectors if lm.get(k, k) == lab]
                    if keys:
                        at = min((sampled[k] for k in keys if k in sampled), default=None)
                        e = unit(np.mean([vectors[k] for k in keys], 0))
                        put_voice(t, voice_record(early["id"], lab, e, rs, device, at))
                early["start"] = min([early["start"]] + [c["start"] for c in later] + [r["start"] for r in rs])
                early["end"] = max([early["end"]] + [c["end"] for c in later] + [r["end"] for r in rs])
                all_rows = db.conversation_sentences(early)
                early.update(sentences=len(all_rows), speech_s=round(sum(db.seconds(r)
                             for r in all_rows if counts_as_speech(r)), 1),
                             participants=sorted({r["speaker"] for r in all_rows if r.get("speaker") and r["speaker"] not in IGNORE}))
                db.insert_conversation(t, early)
                for label in early["participants"]:
                    labeled = [r for r in all_rows if r.get("speaker") == label and counts_as_speech(r)]
                    t.execute("UPDATE voices SET n = ?, speech_s = ? WHERE conv = ? AND label = ?",
                              (len(labeled), sum(db.seconds(r) for r in labeled), early["id"], label))
                changed.append(early)
                stale_days[early["id"]] = ({early["start"][:10], early["end"][:10]}
                                           | {d for c in later for d in (c["start"][:10], c["end"][:10])})
        if changed or removed:
            db.invalidate_episodes_for_convs([c["id"] for c in changed] + list(removed), t)
        for c in changed:
            s = db.summary(c["id"]) or {"conversation": c["id"]}
            # its place was made from fewer rows: not shown again if the new summary fails and the old one stays
            db.put_summary({**{k: v for k, v in s.items() if k != "place"}, "status": "pending", "error": None}, t)
            db.bump_kv(f"conversation_revision:{c['id']}", t)
            db.put_kv(f"late_summary:{c['id']}", True, t)
            # Preserve the cached recap and references; regenerate once its new summaries have finished. Only a
            # non-fragment conversation (enough speech for a summary) changes what the recap says; fragment-only
            # changes leave it alone. The days are the conversation's own and those of the conversations merged into
            # it, not every day this span touched.
            if (c.get("speech_s") or 0) >= MIN_SPEECH_S:
                db.stale_recaps(stale_days.get(c["id"]) or {c["start"][:10], c["end"][:10]}, t)
        db.record_processed(t, device, subtract(remaining, bad), "late")
        if not undecodable(t, current, remaining, bad):
            t.execute("UPDATE late_spans SET status = 'done', done_ms = ?, note = NULL WHERE id = ?",
                      (round(dt.datetime.now().timestamp() * 1000), span["id"]))
    # An undo snapshot predating a merge could restore obsolete voice rows and participant lists. Expire it.
    touched = {c["id"] for c in changed} | set(removed)
    for key, bs in list(T().undo.items()):
        if any(b.get("conv") in touched for b in bs):
            del T().undo[key]
    T().speakers["at"] = 0.0
    T().tags["at"] = 0.0
    return [db.conversation(c["id"]) for c in changed], removed
