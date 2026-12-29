"""A read-only choice of existing contacts for two voices. Never export reference vectors."""
from collections import defaultdict

import numpy as np

from alldayrec import db, person_identity
from alldayrec.people import LIKE_MIN, voice_key


def _prior_assignments():
    """A manual label still in effect elsewhere is useful context, not a vote for this pair."""
    rows = db.conn().execute("""
        SELECT f.person_id, c.id
          FROM person_feedback f
          JOIN contacts p ON p.id=f.person_id AND p.name=json_extract(f.details, '$.to_label')
          JOIN conversations c ON c.id=json_extract(f.details, '$.conversation')
         WHERE f.action='assign' AND p.name IN (SELECT value FROM json_each(c.participants))
           AND f.id NOT IN (SELECT json_extract(details,'$.reverses') FROM person_feedback
                           WHERE action='undo' AND json_extract(details,'$.reverses') IS NOT NULL)
         ORDER BY f.id
    """)
    return dict(rows)


class Directory:
    """One per list read. Speaker keys are immutable, display names and nicknames need not be unique."""
    def __init__(self, identities=None):
        self.aliases = db.aliases()
        self.known = set(db.names()) | self.aliases.keys()
        self.apart = db.apart()
        self.bank = db.people()
        self.prior = _prior_assignments()
        self.groups = defaultdict(list)
        # An undone first naming can leave an empty, never-edited text key. It is not a confirmed person.
        undone = {r[0] for r in db.conn().execute(
            "SELECT f.person_id FROM person_feedback f JOIN contacts c ON c.id=f.person_id "
            "WHERE f.action='undo' AND c.display_name IS NULL AND c.profile_body IS NULL AND c.notes=''"
        )}
        self.people = {p["id"]: p for p in (person_identity.directory() if identities is None else identities)}
        for p in self.people.values():
            if p["id"] in undone and p["name"] not in self.known and not p["parent_id"] and p["id"] not in self.prior:
                continue
            self.groups[p["root_id"]].append(p)

    def choices(self, name, pair, vectors, present):
        """Show matches on what was said and on BOTH recordings. A single weak match
        can block creating a duplicate identity, but cannot nominate somebody on its own."""
        near = set()
        for key, (_, samples) in self.bank.items():
            if samples.shape[1] != len(vectors[0]):
                continue
            norms = np.linalg.norm(samples, axis=1)
            valid = np.isfinite(norms) & (norms > 0)
            for i, v in enumerate(vectors):
                if np.any((samples[valid] @ v) / norms[valid] >= LIKE_MIN):
                    near.add((key, i))
        options, reserved = [], bool(near) or name in self.known
        for pid, members in self.groups.items():
            labels = {p["name"] for p in members} | {self.people[pid]["name"]}
            hit = self.aliases.get(name) in labels or any(
                name in (p["display_name"], p["nickname"]) for p in members)
            reserved |= hit or name in labels
            matches = sum(any((key, i) in near for key in labels) for i in range(2))
            if not (hit or matches == 2) or labels & present:
                continue
            if any((voice_key(row), key) in self.apart for row in pair for key in labels):
                continue
            previous = next((self.prior[p["id"]] for p in members if p["id"] in self.prior), None)
            options.append(dict(person_id=pid, name_match=hit,
                                voice_matches=matches if labels & self.bank.keys() else None,
                                previous=previous))
        options.sort(key=lambda x: (not x["name_match"], -(x["voice_matches"] or 0),
                                    not x["previous"], x["person_id"]))
        return options, reserved
