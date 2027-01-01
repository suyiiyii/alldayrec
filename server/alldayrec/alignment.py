"""Optional final-sentence timing evidence. Provider offsets are never interpreted as wall time."""
import datetime as dt
import math
import re

from alldayrec import squeeze
from alldayrec.segmenter import SR, sample_edge


# Version the mapping independently of provider names and the server build. The evidence belongs
# to the original final row. Changing an assignment or reading an old row does not run this again.
VERSION = 1


def _number(n):
    return type(n) in (int, float) and 0 <= n <= 1e9 and math.isfinite(n)


def provider_words(words, text, start, end):
    """Adapt native word fields. Let punctuation and spaces attach to the preceding word,
    but never guess the location of a substituted or missing spoken word."""
    if not isinstance(words, list) or not words:
        return []
    out = []
    pos = 0
    for item in words:
        if not isinstance(item, dict) or not isinstance(item.get("text"), str):
            return []
        word = item["text"].strip()
        if not word:
            continue
        i = text.find(word, pos)
        if i < 0 or any(ch.isalnum() for ch in text[pos:i]):
            return []
        if out:
            out[-1]["text"] += text[pos:i]
        left = i if out else 0
        out.append(dict(text=text[left:i + len(word)], start_ms=item.get(start), end_ms=item.get(end)))
        pos = i + len(word)
    if not out or any(ch.isalnum() for ch in text[pos:]):
        return []
    out[-1]["text"] += text[pos:]
    return out


def prepare(segment: dict, sent_ms: float, spans: list) -> dict:
    """Before unsqueeze: malformed optional timings must never cost a transcript or enter a splitter.
    Tokens have starts only. Map them here since unsqueeze expects complete word intervals."""
    seg = dict(segment)
    words = seg.pop("words", None)
    tokens = seg.pop("_token_starts", None)
    if words:
        limit = min(sent_ms, seg["end_ms"])
        starts = (isinstance(words, list) and all(
            isinstance(w, dict) and isinstance(w.get("text"), str) and _number(w.get("start_ms"))
            and seg["start_ms"] <= w["start_ms"] < limit for w in words)
            and "".join(w["text"] for w in words) == seg["text"]
            and all(a["start_ms"] <= b["start_ms"] for a, b in zip(words, words[1:])))
        if (starts and any(w.get("end_ms") is None for w in words) and
                all(w.get("end_ms") is None or (_number(w["end_ms"]) and w["start_ms"] < w["end_ms"] <= limit)
                    for w in words)):
            tokens = words  # actual starts only, never approximate ends to enable a voice cut
        elif (starts and all(_number(w.get("end_ms")) and w["start_ms"] < w["end_ms"] <= limit for w in words)
              and all(a["end_ms"] <= b["start_ms"] for a, b in zip(words, words[1:]))):
            seg["words"] = [{k: w[k] for k in ("text", "start_ms", "end_ms")} for w in words]
        else:
            seg["_invalid_words"] = True
    if tokens and isinstance(tokens, list):
        mapped = []
        for w in tokens:
            if not isinstance(w, dict) or not isinstance(w.get("text"), str):
                continue
            item = dict(text=w["text"], start_ms=None)
            if _number(w.get("start_ms")) and w["start_ms"] < sent_ms:
                item["start_ms"] = squeeze.at(w["start_ms"], spans)
                if _number(w.get("end_ms")) and w["start_ms"] < w["end_ms"] <= sent_ms:
                    item["end_ms"] = squeeze.at(w["end_ms"], spans, end=True)
            mapped.append(item)
        seg["_token_starts"] = mapped
    return seg


def _epoch(t: dt.datetime) -> int:
    # Floor sub-ms samples just as the existing final timestamp does (timespec='milliseconds').
    return round(t.replace(microsecond=t.microsecond // 1000 * 1000).timestamp() * 1000)


def _timings(parts, text, stamp):
    """Offsets in the exact stored text are half-open Unicode code-point ranges."""
    joined = "".join(g["text"] for g in parts)
    if joined.strip() != text:
        return [], "invalid"
    cursor = len(joined.lstrip()) - len(joined)
    result, last, partial = [], -1, False
    token_mode = any(g.get("_token_starts") for g in parts)
    for g in parts:
        words = g.get("_token_starts") or g.get("words")
        if not words:
            cursor += len(g["text"])
            partial = True
            continue
        if "".join(w["text"] for w in words) != g["text"]:
            return [], "invalid"
        for w in words:
            left = max(0, cursor)
            cursor += len(w["text"])
            right = min(len(text), cursor)
            if right <= left:
                continue
            a = w["start_ms"]
            if (a is None or not g["start_ms"] <= a <= g["end_ms"]
                    or (a == g["end_ms"] and "end_ms" in w)):
                partial = True
                continue
            start = stamp(a)
            entry = dict(text=text[left:right], char_start=left, char_end=right, start_ms=start)
            if start < last:
                return [], "invalid"
            last = start
            if "end_ms" in w:
                b = w["end_ms"]
                end = stamp(b, True)
                # No word can be located inside a clock jump between recording sessions.
                if not a < b <= g["end_ms"] or end <= start or abs(end - start - (b - a)) > 1:
                    partial = True
                    continue
                entry["end_ms"] = last = end
            result.append(entry)
    if not result:
        return [], "invalid" if any(g.get("_invalid_words") or g.get("words") for g in parts) else "unavailable"
    return result, "token" if token_mode else "partial" if partial else "word"


def attach(rows: list[dict], segs: list[dict], at, *, layer: str, commit: str | None = None) -> None:
    """Use the splitter-assigned row index, never timestamp equality, even with concurrent speakers."""
    def stamp(ms, end=False):
        # At a discontinuity an end belongs to the preceding sample, a start to the next.
        sample = round(ms * SR / 1000)
        return _epoch(sample_edge(at, sample / SR, end=end))

    groups = [[] for _ in rows]
    for g in sorted(segs, key=lambda g: g["start_ms"]):
        if g.get("row") is not None:
            groups[g["row"]].append(g)
    for row, parts in zip(rows, groups):
        if not parts:
            continue
        first = parts[0]
        words, timing = _timings(parts, row["text"], stamp)
        if not words and first.get("_timing") in ("vad", "segment"):
            timing = first["_timing"]
        meta = dict(version=VERSION, layer=layer, start_ms=stamp(first["start_ms"]),
                    end_ms=stamp(parts[-1]["end_ms"], True), timing=timing,
                    diarization="nemotron" if any("track" in g for g in parts) else "untracked")
        span_ms = round(parts[-1]["end_ms"] - first["start_ms"])
        if span_ms > 0 and meta["end_ms"] - meta["start_ms"] > span_ms + 1:
            # One ASR segment can span two recordings without usable words for a clean split.
            meta["audio_ms"] = span_ms
        windows = []
        for part in parts:
            event = part.get("_music_window")
            if event is not None:
                entry = {**event, "start_ms": stamp(event["start_ms"]), "end_ms": stamp(event["end_ms"], True)}
                if not windows or entry != windows[-1]:
                    windows.append(entry)
        if windows:
            meta["music_windows"] = windows
        if isinstance(commit, str) and re.fullmatch("[0-9a-f]{7,64}", commit):
            meta["commit"] = commit
        if first.get("_asr_model"):
            meta["model"] = first["_asr_model"]
        if first.get("fallback"):
            meta["fallback"] = True
        if words:
            row["words"] = words
            if timing != "word":
                meta["partial"] = True
        row["processing"] = meta
