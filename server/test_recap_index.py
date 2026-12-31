"""The recap's light L1 directory and sentence anchors, and the narrow rules that mark a cached recap stale."""
import anyio

from alldayrec import db, late_merge
from alldayrec.routes_api import recap_get
from test_late_audio import A, D, E1, conv, iso, row, span, store  # noqa: F401

DAY = "2026-10-20"


def cached_recap(day=DAY, **kw):
    r = {"date": day, "conversations": 1, "headline": "old", "highlights": [], "todos": [], "people": [], **kw}
    db.put_kv(f"recap:{day}", r)
    return r


def test_directory_only_and_index_from_conversations_and_summaries(store):
    with db.tx() as t:
        db.insert_conversation(t, dict(id=A, start=iso(0), end=iso(300), participants=["我", "S1"], sentences=1, speech_s=200, device=D))
        db.put_summary({"conversation": A, "status": "done", "title": "聊存储", "topics": [
            {"title": "存储方案", "at": iso(60)}, {"title": "预算", "at": None}], "todos": [], "decisions": []}, t)
        db.insert_conversation(t, dict(id="c20261020101000", start=iso(600), end=iso(620), participants=["S1"], sentences=1, speech_s=20, device=D))
        db.put_summary({"conversation": "c20261020101000", "status": "done", "title": "碎片", "topics": []}, t)
        db.insert_conversation(t, dict(id="c20261020102000", start=iso(1200), end=iso(1500), participants=["我"], sentences=1, speech_s=180, device=D))
    r = anyio.run(recap_get, DAY)
    assert r["date"] == DAY and r["headline"] == "" and r["highlights"] == [] and r["todos"] == [] and r["people"] == []
    assert r["conversations"] == 2, "fragments are left out, pending summaries are listed"
    assert [e["id"] for e in r["index"]] == [A, "c20261020102000"]
    assert r["index"][0] == {"id": A, "start": iso(0), "end": iso(300), "title": "聊存储", "participants": ["我", "S1"],
                             "topics": [{"title": "存储方案", "at": iso(60)}, {"title": "预算", "at": None}]}
    assert r["index"][1]["title"] == "" and r["index"][1]["topics"] == []
    assert anyio.run(recap_get, "2026-10-19") is None, "no conversations and no recap: nothing"


def test_old_conversation_without_speech_s_stays_in_directory(store):
    with db.tx() as t:
        db.insert_conversation(t, dict(id=A, start=iso(0), end=iso(300), participants=["我"], sentences=1, device=D))
        db.put_summary({"conversation": A, "status": "done", "title": "旧对话"}, t)
    r = anyio.run(recap_get, DAY)
    assert [e["id"] for e in r["index"]] == [A]


def test_old_recap_renders_and_highlights_get_derived_at(store):
    with db.tx() as t:
        db.insert_conversation(t, dict(id=A, start=iso(0), end=iso(300), participants=["我", "S1"], sentences=1, speech_s=200, device=D))
        db.put_summary({"conversation": A, "status": "done", "title": "聊存储",
                        "topics": [{"title": "存储方案", "points": ["买硬盘"], "at": iso(60)}],
                        "decisions": [{"text": "下周买硬盘", "at": iso(180)}]}, t)
        db.put_kv(f"recap:{DAY}", {"date": DAY, "created_at": "2026-10-21T10:00:00", "conversations": 1, "headline": "定存储",
                                   "highlights": [{"text": "定了存储方案", "conv": A}, {"text": "下周买硬盘", "conv": A},
                                                  {"text": "随便说的事", "conv": A}, {"text": "没有对话", "conv": None}],
                                   "todos": [], "people": []}, t)
    r = anyio.run(recap_get, DAY)
    assert r["headline"] == "定存储" and r["todos"] == []
    assert [h.get("at") for h in r["highlights"]] == [iso(60), iso(180), iso(0), None]
    assert r["highlights"][0]["participants"] == ["我", "S1"]
    assert [e["id"] for e in r["index"]] == [A]
    assert anyio.run(recap_get)["date"] == DAY, "no date: the newest recap, with its index"


def test_no_date_returns_newest_recaps_index(store):
    with db.tx() as t:
        db.insert_conversation(t, dict(id=A, start=iso(0), end=iso(300), participants=["我"], sentences=1, speech_s=200, device=D))
        db.insert_conversation(t, dict(id="c20261019100000", start="2026-10-19T10:00:00.000", end="2026-10-19T10:05:00.000",
                                       participants=["我"], sentences=1, speech_s=200, device=D))
    cached_recap(DAY)
    cached_recap("2026-10-19")
    r = anyio.run(recap_get)
    assert r["date"] == DAY
    assert [e["id"] for e in r["index"]] == [A], "the index is the newest recap's day, and not empty"


def test_highlight_at_threshold_boundary(store):
    with db.tx() as t:
        db.insert_conversation(t, dict(id=A, start=iso(0), end=iso(300), participants=["我", "S1"], sentences=1, speech_s=200, device=D))
        db.put_summary({"conversation": A, "status": "done", "title": "聊存储",
                        "topics": [{"title": "存储方案", "at": iso(60)}]}, t)
        db.put_kv(f"recap:{DAY}", {"date": DAY, "created_at": "2026-10-21T10:00:00", "conversations": 1, "headline": "定存储",
                                   "highlights": [{"text": "存储", "conv": A}, {"text": "存储方", "conv": A}],
                                   "todos": [], "people": []}, t)
    r = anyio.run(recap_get, DAY)
    assert [h["at"] for h in r["highlights"]] == [iso(0), iso(60)], "one shared bigram falls back, two hit"


def test_late_merge_fragment_only_leaves_recap_alone(store):
    cached_recap()
    s = span(0, 20)
    late_merge.attach(s, [row(0, 20)], {"S1": E1}, {})
    assert not db.kv(f"recap:{DAY}").get("stale")
    assert db.kv(f"recap_revision:{DAY}") is None
    b = "c20261020103000"
    with db.tx() as t:
        conv(t, b, 300, 320)
    changed, _ = late_merge.attach(span(330, 350), [row(330, 350)], {"S1": E1}, {})
    assert [c["id"] for c in changed] == [b] and changed[0]["speech_s"] == 40
    assert not db.kv(f"recap:{DAY}").get("stale"), "still a fragment (40 s of speech): no LLM re-run"


def test_late_merge_new_or_grown_non_fragment_marks_recap_stale(store):
    cached_recap()
    s = span(0, 70)
    late_merge.attach(s, [row(0, 70)], {"S1": E1}, {})
    assert db.kv(f"recap:{DAY}")["stale"] and db.kv(f"recap_revision:{DAY}") == 1


def test_late_merge_growing_fragment_past_threshold_marks_recap_stale(store):
    with db.tx() as t:
        conv(t, A, 0, 20)
    cached_recap()
    late_merge.attach(span(30, 50), [row(30, 50)], {"S1": E1}, {})
    assert not db.kv(f"recap:{DAY}").get("stale")
    late_merge.attach(span(60, 90), [row(60, 90)], {"S1": E1}, {})
    assert db.kv(f"recap:{DAY}")["stale"], "grew past 60 s: the recap is redone"


def test_late_merge_marks_only_the_non_fragment_conversations_day(store):
    next_day = "2026-10-21"
    cached_recap(DAY)
    cached_recap(next_day)
    # 23:50 fragment on DAY and 00:10 non-fragment on next_day, in one late span under the 30-minute job cap
    s = span(13 * 3600 + 50 * 60, 14 * 3600 + 10 * 60)
    late_merge.attach(s, [row(13 * 3600 + 50 * 60, 13 * 3600 + 50 * 60 + 20),
                          row(14 * 3600 + 5 * 60, 14 * 3600 + 5 * 60 + 70)], {"S1": E1}, {})
    assert not db.kv(f"recap:{DAY}").get("stale"), "only a fragment that day: no recap re-run"
    assert db.kv(f"recap:{next_day}")["stale"], "the non-fragment conversation's day is redone"


def test_missing_says_only_what_is_proven(store):
    """A phone's silence no other device covers, audio not transcribed yet; not a mere hole."""
    ms = lambda s: db.ms(iso(s))
    def piece(device, a, b):
        with db.tx() as t:
            t.execute("INSERT INTO pieces(device, start_ms, seconds, path, pos, size, received_ms) VALUES (?,?,?,?,0,1,?)",
                      (device, ms(a), b - a, f"{device}-{a}.ogg", ms(b)))
    def lost(src, a, b):
        db.put_device_log("phone", [{"src": src, "seq": ms(s), "at": iso(s), "data": {"kind": k}} for s, k in ((a, "mic_lost"), (b, "mic_back"))])
    missing = lambda day=DAY: anyio.run(recap_get, day)["missing"]
    with db.tx() as t:
        db.insert_conversation(t, dict(id=A, start=iso(0), end=iso(300), participants=["我"], sentences=1, speech_s=200, device=D))
    piece(D, 0, 600)
    piece(D, 1800, 2400)  # a hole of 20 min before it: a pause, not said
    db.put_kv(f"finalized_to:{D}", iso(2400))
    assert missing() is None
    lost("app:a", 0, 900)  # the recorder heard its first 10 min
    assert missing() == {"mic_s": 300}
    with db.tx() as t:  # a device whose audio is deleted since heard 2 of the 5 min
        db.record_processed(t, "gone", [[ms(600), ms(720)]], "final")
    assert missing() == {"mic_s": 180}
    piece("other", 2100, 2700)  # both devices from 2100 to 2400 not final: counted once
    db.put_kv(f"finalized_to:{D}", iso(2100))
    assert missing() == {"mic_s": 180, "pending_s": 600}
    db.put_kv("finalized_to:other", iso(2700))
    db.put_kv(f"finalized_to:{D}", iso(2370))  # half a minute left: soon done
    assert missing() == {"mic_s": 180}
