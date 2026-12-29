"""Conversation-level speaker labels. Every new sentence re-clusters the open conversation's voiceprints
(ReDimNet2, average-link cosine) and takes its cluster's label: 我 when that cluster's mean voiceprint is
close to the owner bank (>= OWNER_MIN; a split owner stays 我 in every piece), else a person's name when that
close to one of a name's voiceprints (its few samples, bank.SAMPLES: the nearest counts) named by hand on the
conversation page (>= PEOPLE_MIN; closer than the bank wins when both pass;
by PEOPLE_MARGIN over the next name and 我, else no name), else the S<n> most of the cluster's earlier sentences
carry, so ids follow membership as clusters grow and merge. Only the new sentence is labelled; earlier
rows are never rewritten. Case replays 09-29: see artifacts/record/voiceprint.

    uv run python -m alldayrec.diarist   # self-check on synthetic voiceprints
"""
import os

import numpy as np

from alldayrec.cluster import agglomerative_clustering, linear_sum_assignment

TH = float(os.environ.get("DIAR_TH", "0.5"))  # cosine distance; lower splits one person into several ids (mergeable later), higher merges people (not undoable): 0.6 merged two colleagues in the 05-26 meeting
OWNER_MIN = 0.7   # ReDimNet2 cluster vs owner bank: my clusters 0.79-0.99, others <= 0.63 (incl. unseen channels)
MIN_DUR = 1.0     # shorter sentences are not clustered: they join the nearest labelled centroid (11-09 replay: 0.5
                  # named 1.1 % of a person's sentences wrong, 1.5 left 2.3 % more unnamed)
JOIN = float(os.environ.get("DIAR_JOIN", "0.35"))  # ... when at least this close, else S?; also for a lone long sentence
MIN_ME = 3        # a cluster needs this many sentences before it can be 我 or a name
PEOPLE_MIN = float(os.environ.get("PEOPLE_MIN", "0.7"))  # same evidence as OWNER_MIN: other people score <= 0.63 against one person's voiceprint
# a name also beats the next name and 我 by this much: on one instance 25 voices of others passed PEOPLE_MIN against a
# person's voiceprint, 5 of them the owner's own. 11-09 replay: 0 named 0.3 % of 我's voices someone else, 0.08 and
# 0.12 named 0.7-6 % fewer of a person's and none less wrong
PEOPLE_MARGIN = 0.05
KEEP = 1500       # clustering is O(n^2): a four-hour conversation keeps its latest sentences
SR = 16000


def load_embedder():
    """ReDimNet2 B6, VoxBlink2 + VoxCeleb2 + CN-Celeb (Interspeech 2026), on onnxruntime (infer.py); int16 audio -> unit vector."""
    from alldayrec import infer
    return infer.embedder()


def _unit(v):
    return v / np.linalg.norm(v)


def _rows(v) -> np.ndarray:
    """A name's samples (one voiceprint or several, k x dim) as unit rows."""
    v = np.atleast_2d(np.asarray(v, np.float64))
    return v / np.linalg.norm(v, axis=1, keepdims=True)


def _closest(m: np.ndarray, people: dict[str, np.ndarray]) -> tuple[float, str | None]:
    return max(((float(np.max(v @ m)), k) for k, v in people.items()), default=(0.0, None))


def _name(m: np.ndarray, owner: float, people: dict[str, np.ndarray]) -> str | None:
    """The name of a cluster with mean voiceprint m scoring `owner` against the bank: the closest named voice when it
    passes PEOPLE_MIN and is PEOPLE_MARGIN closer than both the next one and the bank (as _me lets a closer name win,
    a name close to 我 or to another name is no name: S<n>, named by hand when it is someone)."""
    s = sorted(((float(np.max(v @ m)), k) for k, v in people.items()), reverse=True)
    if s and s[0][0] >= PEOPLE_MIN and s[0][0] - max(s[1][0] if len(s) > 1 else 0.0, owner) >= PEOPLE_MARGIN:
        return s[0][1]
    return None


def _me(owner: float, near: tuple[float, str | None]) -> bool:
    """A cluster scoring `owner` against the bank and `near` (score, name) against the closest named voice is 我 only
    when no named voice passes PEOPLE_MIN closer: a person who sounds like the owner on one recorder can pass both
    (10-06, a friend's instance: the owner's cluster 0.69-0.73 against the friend's bank, 0.94 against the owner's own voiceprint)."""
    return owner >= OWNER_MIN and not (near[0] >= PEOPLE_MIN and near[0] > owner)


class Diarist:
    def __init__(self, bank: dict[str, np.ndarray], th: float = TH, people: dict[str, np.ndarray] | None = None):
        self.th = th
        self.set_bank(bank)
        self.people = {k: _rows(v) for k, v in (people or {}).items()}  # the server adds names as they are given
        self.reset()

    def set_bank(self, bank: dict[str, np.ndarray]):
        """The owner bank: 我 confirmed on the card (selfvoice) comes in between conversations, without a restart."""
        self.bank = [_unit(v) for v in bank.values()]

    def reset(self):
        self.E, self.dur, self.ids, self.nid = [], [], [], 0

    def mark(self) -> tuple[int, int]:
        return len(self.E), self.nid

    def rollback(self, mark: tuple[int, int]):
        """Forget sentences added after mark (labelled in a pass but left open for the next one)."""
        n, self.nid = mark
        del self.E[n:], self.dur[n:], self.ids[n:]

    def add(self, e: np.ndarray, dur: float) -> tuple[str, float]:
        """Label one sentence (its unit voiceprint and seconds); returns (label, owner score of its cluster)."""
        self.E.append(e); self.dur.append(dur); self.ids.append(None)
        i = len(self.E) - 1
        lo = max(0, i + 1 - KEEP)
        big = [j for j in range(lo, i + 1) if self.dur[j] >= MIN_DUR]
        E = np.array(self.E)
        if i not in big:
            return self._nearest(i, big)
        lab = agglomerative_clustering(E[big], n_clusters=None, distance_threshold=self.th, metric="cosine",
                                       linkage="average") if len(big) > 1 else np.zeros(1, int)
        mean = {c: _unit(E[big][lab == c].mean(0)) for c in set(lab)}
        owner = {c: max((float(m @ o) for o in self.bank), default=0.0) for c, m in mean.items()}  # no bank: never 我
        near = {c: _closest(m, self.people) for c, m in mean.items()}
        me = {c for c in owner if (lab == c).sum() >= MIN_ME and _me(owner[c], near[c])}
        c = lab[big.index(i)]
        if c in me:
            self.ids[i] = "我"
            return "我", round(owner[c], 3)
        if (lab == c).sum() >= MIN_ME and (who := _name(mean[c], owner[c], self.people)):
            self.ids[i] = who
            return who, round(near[c][0], 3)
        clusters = sorted(set(lab) - me)
        known = sorted({v for v in self.ids if v not in (None, "S?", "我")})
        cmap = {}
        if known:
            M = np.array([[sum(1 for j, l in zip(big, lab) if l == cl and self.ids[j] == k) for k in known] for cl in clusters])
            r, cc = linear_sum_assignment(-M)
            cmap = {clusters[a]: known[b] for a, b in zip(r, cc) if M[a, b] > 0}
        members = [j for j, l in zip(big, lab) if l == c]
        if c in cmap:
            self.ids[i] = cmap[c]
        elif len(members) >= 2:  # a new person once two sentences agree; the earlier one adopts the id for later rounds
            self.nid += 1
            self.ids[i] = f"S{self.nid}"
            for j in members:
                if self.ids[j] in (None, "S?"):
                    self.ids[j] = self.ids[i]
        else:  # alone in its cluster: the nearest speaker if close enough
            return self._nearest(i, [j for j in big if j != i])
        return self.ids[i], round(owner[c], 3)

    def _nearest(self, i: int, pool: list[int]) -> tuple[str, float]:
        cents = {}
        for j in pool:
            if self.ids[j] not in (None, "S?"):
                cents.setdefault(self.ids[j], []).append(self.E[j])
        best = max(((k, float(self.E[i] @ _unit(np.mean(v, 0)))) for k, v in cents.items()), key=lambda t: t[1], default=("S?", 0.0))
        self.ids[i] = best[0] if best[1] >= JOIN else "S?"
        return self.ids[i], round(best[1], 3)


TRACK_MAJORITY = 0.5  # minimum share of a track's voted duration required to claim a label in distinct_tracks


def distinct_tracks(labels, durations, tracks, nid=0):
    """Keep local track IDs one-to-one with labels inside each piece, including during
    conversation-wide relabelling. Cluster votes from long speech can name a track.
    A track without long votes may keep its short segments' voiceprint match, but only
    after every long track has claimed its label. A candidate (track, name) must hold at
    least TRACK_MAJORITY (50%) of that track's voted duration so a minority label cannot
    hijack the track when its dominant label is already claimed by another track.
    """
    pieces = {}
    for i, key in enumerate(tracks):
        if key is not None:
            piece, track = key
            pieces.setdefault(piece, {}).setdefault(track, []).append(i)
    used = set(labels)
    for members in pieces.values():
        long_votes, short_votes, track_totals = {}, {}, {}
        for track, indices in members.items():
            known = [i for i in indices if labels[i] not in (None, "S?")]
            anchors = [i for i in known if durations[i] >= MIN_DUR]
            votes = long_votes if anchors else short_votes
            total = 0.0
            for i in anchors or known:
                pair = track, labels[i]
                votes[pair] = votes.get(pair, 0.) + durations[i]
                total += durations[i]
            track_totals[track] = total
        chosen = {}
        for votes in (long_votes, short_votes):
            eligible = {pair: dur for pair, dur in votes.items()
                        if track_totals[pair[0]] > 0.0 and dur >= track_totals[pair[0]] * TRACK_MAJORITY}
            for track, name in sorted(eligible, key=eligible.get, reverse=True):
                if track not in chosen and name not in chosen.values():
                    chosen[track] = name
        for track, indices in members.items():
            if track not in chosen:
                nid += 1
                while f"S{nid}" in used:
                    nid += 1
                chosen[track] = f"S{nid}"
                used.add(chosen[track])
            for i in indices:
                labels[i] = chosen[track]
    return nid


GUARD = float(os.environ.get("DIAR_GUARD", "0.6"))  # an engine group whose long sentence is this far from the group's mean voiceprint is split


def relabel(E: list, dur: list[float], bank: dict[str, np.ndarray], groups: list | None = None,
            people: dict[str, np.ndarray] | None = None, th: float = TH, guard: float | None = GUARD,
            tracks: list | None = None, pyannote_reviewed: list[bool] | None = None) -> list[str]:
    """Labels for a whole conversation at once, after it closed: the online labels of a sentence were fixed with only
    the sentences before it. E: unit voiceprints (None: too short to embed); dur: seconds; groups: per sentence a key
    the engine gives (its speaker id within one piece): sentences sharing one are clustered as one unit, their mean
    voiceprint, so a turn's short sentences follow its long ones. Same rules as add(): 我 when a cluster of MIN_ME
    sentences is OWNER_MIN close to the bank, a name PEOPLE_MIN close to a named voice (the closer wins), else S<n> in order of first
    appearance; a sentence in no cluster joins the nearest labelled centroid at JOIN, else S?."""
    bank_v = [_unit(v) for v in bank.values()]
    people = {k: _rows(v) for k, v in (people or {}).items()}
    if pyannote_reviewed is not None:
        reviewed = [bool(r) for r in pyannote_reviewed]
        if groups is not None:
            groups = [("alone", i) if rev else k for i, (k, rev) in enumerate(zip(groups, reviewed))]
        if tracks is not None:
            tracks = [None if rev else t for t, rev in zip(tracks, reviewed)]
    keys = groups if groups is not None else list(range(len(E)))
    units: dict = {}
    for i, k in enumerate(keys):
        if E[i] is not None:
            units.setdefault(k, []).append(i)
    long = lambda m: [i for i in m if dur[i] >= MIN_DUR]
    units = {k: m for k, m in units.items() if long(m)}  # a unit needs one sentence long enough to trust its voiceprint
    split_groups: set = set()
    split_tracks: set = set()
    if groups is not None and guard is not None:  # the engine may give two people one id in a piece: such a group falls apart
        for k in list(units):
            m = _unit(np.mean([E[i] for i in long(units[k])], 0))
            if any(float(E[i] @ m) < guard for i in long(units[k])):
                split_groups.add(k)
                members = units.pop(k)
                if tracks:
                    split_tracks.update(tracks[i] for i in members if tracks[i] is not None)
                for i in members:
                    units[("alone", i)] = [i]
        units = {k: m for k, m in units.items() if long(m)}
    ks = list(units)
    out: list[str | None] = [None] * len(E)
    if ks:
        V = np.array([_unit(np.mean([E[i] for i in long(units[k])], 0)) for k in ks])
        lab = agglomerative_clustering(V, n_clusters=None, distance_threshold=th, metric="cosine",
                                       linkage="average") if len(ks) > 1 else np.zeros(1, int)
        names, n_s = {}, 0
        for c in sorted(set(lab), key=lambda c: min(min(units[k]) for k, l in zip(ks, lab) if l == c)):
            members = [i for k, l in zip(ks, lab) if l == c for i in units[k]]
            m = _unit(np.mean([E[i] for i in members if dur[i] >= MIN_DUR], 0))
            owner = max((float(m @ o) for o in bank_v), default=0)
            if len(members) >= MIN_ME and _me(owner, _closest(m, people)):
                names[c] = "我"
            elif len(members) >= MIN_ME and (who := _name(m, owner, people)):
                names[c] = who
            else:
                n_s += 1
                names[c] = f"S{n_s}"
        for k, l in zip(ks, lab):
            for i in units[k]:
                out[i] = names[l]
    cents: dict[str, list] = {}
    for i, l in enumerate(out):
        if l and dur[i] >= MIN_DUR:
            cents.setdefault(l, []).append(E[i])
    cents = {k: _unit(np.mean(v, 0)) for k, v in cents.items()}
    for i, k in enumerate(keys):
        if out[i] is None:
            # Without a long anchor, each tracked reply must cast its own vote.
            # A preceding short reply may have no embedding or a weaker match.
            tracked = bool(tracks) and tracks[i] is not None
            mates = [out[j] for j, kk in enumerate(keys) if kk == k and out[j]
                     and (not tracked or dur[j] >= MIN_DUR)] if groups is not None and k not in split_groups else []
            if mates:
                out[i] = max(set(mates), key=mates.count)  # its turn mates' label
            elif E[i] is not None and cents:
                score, best = max((float(E[i] @ v), k2) for k2, v in cents.items())
                out[i] = best if score >= JOIN else "S?"
            else:
                out[i] = "S?"
    if tracks:
        active_tracks = [None if t in split_tracks else t for t in tracks] if split_tracks else tracks
        if any(t is not None for t in active_tracks):
            distinct_tracks(out, dur, active_tracks)
    return out


if __name__ == "__main__":
    rng = np.random.default_rng(0)
    me, a, b = (_unit(rng.normal(size=192)) for _ in range(3))
    noisy = lambda v: _unit(v + rng.normal(size=192) * 0.035)  # cos to own centre ~0.8, like real sentences
    d = Diarist({"dji-mac": noisy(me)})
    seq = [me, a, me, a, b, a, me, b, b, me, a] * 3
    out = [d.add(noisy(v), 2.0)[0] for v in seq]
    tail = out[11:]
    assert all(l == "我" for l, v in zip(tail, seq[11:]) if v is me), out
    assert len({l for l, v in zip(tail, seq[11:]) if v is a}) == 1 and len({l for l, v in zip(tail, seq[11:]) if v is b}) == 1, out
    m = d.mark(); d.add(noisy(a), 2.0); d.rollback(m)
    assert d.mark() == m
    assert d.add(noisy(a), 0.4)[0] == tail[1], "a short sentence joins its speaker"
    d = Diarist({"dji-mac": noisy(me)}, people={"李四": noisy(a)})
    named = [d.add(noisy(v), 2.0)[0] for v in seq]
    assert set(l for l, v in zip(named[11:], seq[11:]) if v is a) == {"李四"}, named
    assert "李四" not in {l for l, v in zip(named, seq) if v is b}, named
    E = [noisy(v) for v in seq]  # the same conversation, labelled once at its close
    lab = relabel(E, [2.0] * len(E), {"dji-mac": noisy(me)})
    assert all(l == "我" for l, v in zip(lab, seq) if v is me), lab
    assert len({l for l, v in zip(lab, seq) if v is a}) == 1 and len({l for l, v in zip(lab, seq) if v is b}) == 1, lab
    assert {l for l, v in zip(lab, seq) if v is a}.isdisjoint({l for l, v in zip(lab, seq) if v is b}), lab
    mixed = relabel(E, [2.0] * len(E), {"dji-mac": noisy(me)}, groups=["one"] * len(E))  # an engine id over everyone
    assert mixed == lab, "a group whose voices disagree falls apart instead of making one speaker"
    # someone who sounds like the owner on this recorder: their cluster passes the bank too; named, the closer voice wins
    f = _unit(0.76 * me + np.sqrt(1 - 0.76 ** 2) * b)
    seq2 = [me, f, f, me] * 8
    E2 = [_unit(v + rng.normal(size=192) * 0.06) for v in seq2]  # cos ~0.77 to their centre, as real rows on one recorder
    both = relabel(E2, [2.0] * len(E2), {"mic": me})
    assert set(both) == {"我"}, both  # the old rule: both clusters 我
    lab2 = relabel(E2, [2.0] * len(E2), {"mic": me}, people={"王五": f})
    assert [l for l, v in zip(lab2, seq2) if v is f] == ["王五"] * 16 and [l for l, v in zip(lab2, seq2) if v is me] == ["我"] * 16, lab2
    d = Diarist({"mic": me}, people={"王五": f})
    on = [d.add(e, 2.0)[0] for e in E2]
    assert set(l for l, v in zip(on[8:], seq2[8:]) if v is f) == {"王五"} and set(l for l, v in zip(on[8:], seq2[8:]) if v is me) == {"我"}, on
    # 王五 and 赵六 sound alike: a cluster close to both by less than PEOPLE_MARGIN is no name, either side
    g = _unit(f + 0.01 * rng.normal(size=192))
    near2 = {"王五": f, "赵六": g}
    assert _name(f, 0.5, {"王五": f}) == "王五" and abs(float(f @ g) - 1) < PEOPLE_MARGIN, float(f @ g)
    assert _name(_unit(f + g), 0.5, near2) is None and _name(f, 0.98, {"王五": f}) is None, "a name close to 我: none"
    lab3 = relabel(E2, [2.0] * len(E2), {"mic": me}, people=near2)
    assert "王五" not in lab3 and "赵六" not in lab3 and [l for l, v in zip(lab3, seq2) if v is me] == ["我"] * 16, lab3
    print("ok", out, named)
