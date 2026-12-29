"""Read-only associations between independent recordings for the unfiltered timeline.

Two sources must agree in time *and* in most of their words. Never change membership,
summary, device progress or access rights. Use the current tenant's database only.
"""
import datetime as dt
import re
from collections import defaultdict, deque

from alldayrec import db

MIN_OVERLAP = 0.8
MAX_OFFSET_MS = 3000
MIN_CHARS = 8
MIN_DISTINCT = 3


def _speech(record: dict) -> list[tuple[int, str]]:
    rows = db.conn().execute(
        "SELECT start, text FROM sentences WHERE source=? AND start>=? AND start<=? ORDER BY start",
        (record["device"], record["start"], record["end"]),
    )
    return [(db.ms(at), re.sub(r"[\W_]+", "", (text or '').casefold())) for at, text in rows]


def _same(a: list[tuple[int, str]], b: list[tuple[int, str]]) -> bool:
    # Pair each utterance at most once. One repeating phrase is weak evidence even
    # if the time stamps line up, e.g. two devices receiving periodic announcements.
    times = defaultdict(deque)
    for at, text in a:
        if len(text) >= MIN_CHARS:
            times[text].append(at)
    distinct = set()
    matched = 0
    pairs = []
    for at, text in b:
        candidates = times.get(text)
        if not candidates:
            continue
        while candidates and candidates[0] < at - MAX_OFFSET_MS:
            candidates.popleft()
        if candidates and candidates[0] <= at + MAX_OFFSET_MS:
            pairs.append((candidates.popleft(), at))
            distinct.add(text)
            matched += len(text)
    if len(distinct) < MIN_DISTINCT:
        return False
    # A shared opening (e.g. a broadcast) cannot hide two different conversations.
    for times, rows in zip(zip(*pairs), (a, b)):
        if 2 * (max(times) - min(times)) < rows[-1][0] - rows[0][0]:
            return False
    return 2 * matched > max(
        sum(len(text) for _, text in a), sum(len(text) for _, text in b)
    )


def associate(cards: list[dict]) -> list[dict]:
    """Attach alternative source links without changing the search cursor or page size.

    Look just outside the page for recordings that straddle a pagination boundary.
    Never use a different device's transcript in place of the selected source.
    """
    if not cards:
        return cards
    c = db.conn()
    members = db.active_episode_member_map() if db.episodes_enabled() else {}
    cache = {}

    def speech(row):
        if row["id"] not in cache:
            cache[row["id"]] = _speech(row)
        return cache[row["id"]]

    for card in cards:
        if card.get("kind") == "episode" or not card.get("device") or card.get("state") == "open":
            continue
        a, b = map(dt.datetime.fromisoformat, (card["start"], card["end"]))
        if b <= a:
            continue
        # At 80% mutual coverage a candidate may precede this start by at most
        # one quarter of this duration. Use the start index before reading any text.
        margin = (b - a) / 4
        alternatives = []
        for other in c.execute(
            "SELECT id,device,start,end FROM conversations WHERE start BETWEEN ? AND ? "
            "AND device != ? ORDER BY start DESC, id",
            ((a - margin).isoformat(), (a + margin).isoformat(), card["device"]),
        ):
            if other["id"] in members or not other["device"]:
                continue
            x, y = map(dt.datetime.fromisoformat, (other["start"], other["end"]))
            if min(b, y) - max(a, x) < max(b - a, y - x) * MIN_OVERLAP:
                continue
            if _same(speech(card), speech(other)):
                alternatives.append({"id": other["id"], "device": other["device"]})
        if alternatives:
            card["other_recordings"] = alternatives
    return cards
