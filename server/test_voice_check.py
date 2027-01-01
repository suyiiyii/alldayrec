"""「这是你吗？」/「这是 P 吗？」(selfvoice.unsure, routes_voices check_*): which voices are asked about and in what order,
one batch per day, each conversation once; yes is a rename by hand, no a pin, nothing learnt by itself."""
import datetime as dt

import anyio
import numpy as np
import pytest
from fastapi import HTTPException

from alldayrec import bank, core, db, audio_window, people, routes_voices, selfvoice

E = np.eye(8)
ME, P = E[0], E[1]
SR = 16000


def near(v, s, other=E[7]):
    """A unit voiceprint s from v (cosine)."""
    return s * v + np.sqrt(1 - s * s) * other


def test_unsure_kinds_and_order():
    T = "2026-11-09T10:00:00"
    v = lambda conv, label, e, n=3, speech_s=12.0, end=T: dict(conv=conv, label=label, n=n, speech_s=speech_s, e=e, end=end)
    vs = [v("c1", "S1", near(ME, 0.68)),                         # a, 0.02 under
          v("c2", "S1", near(ME, 0.695)),                        # a, 0.005 under: the first a
          v("c3", "S2", near(P, 0.66, E[2])),                    # b
          v("c4", "P", near(P, 0.9, E[3]), end="2026-11-09T09:00:00"),  # c
          v("c5", "P", near(P, 0.9, E[4]), end="2026-11-09T11:00:00"),  # c, later: the first
          v("c6", "P", near(P, 0.9, E[5])),                      # named by the user
          v("c7", "S1", near(ME, 0.68), n=2),                    # too few sentences
          v("c8", "S1", near(ME, 0.68)),                         # pinned apart
          v("c9", "S1", near(ME, 0.65)),                         # under NEAR_ME
          v("c10", "S1", near(ME, 0.68), speech_s=9.0),          # too little speech to teach 我
          v("c11", "Q", near(ME, 0.68)),                         # a name the user gave: not asked if 我
          v("c12", "我", near(ME, 0.68))]
    got = selfvoice.unsure(vs, [ME], {"P": np.array([P])}, {("c6", "P"), ("c11", "Q")}, {("c8|S1", "我")})
    assert [(c["kind"], c["conv"], c["name"]) for c in got] == [
        ("c", "c5", "P"), ("c", "c4", "P"), ("a", "c2", "我"), ("a", "c1", "我"), ("b", "c3", "P")]
    assert selfvoice.unsure(vs[:3], [], {"P": np.array([P])}, set(), set())[0]["kind"] == "b", "no 我 voiceprint: no a"
    both = v("c3", "S2", bank.unit(P + 0.95 * ME))  # 0.73 to P, 0.69 to 我: P by too little, and near 我
    assert [c["kind"] for c in selfvoice.unsure([both], [ME], {"P": np.array([P])}, set(), set())] == ["b"]
    assert [c["kind"] for c in selfvoice.unsure([both], [E[6]], {"P": np.array([P])}, set(), set())] == [], "P, clearly"
    two = {**both, "e": bank.unit(P + E[2])}  # 0.71 to P and to Q: past PEOPLE_MIN, no margin
    assert [(c["kind"], c["score"]) for c in selfvoice.unsure([two], [E[6]], {"P": np.array([P]), "Q": np.array([E[2]])}, set(), set())] == [("b", 0.05)]


SAID: dict[str, np.ndarray] = {}


@pytest.fixture
def store(tmp_path, monkeypatch):
    SAID.clear()
    db.open_db(tmp_path / "t.db")

    async def cut(start, end, fmt, device=None, placed=None):  # the sentence's start, then a second of tone: loud enough for a level
        if placed is not None:
            placed["complete"] = True
        return np.frombuffer(start.ljust(24).encode() + (3000 * np.sin(np.arange(SR) / 5)).astype(np.int16).tobytes(), np.int16)
    monkeypatch.setattr(audio_window, "cut", cut)
    monkeypatch.setitem(core.state, "embed", lambda x: SAID[x[:12].tobytes().decode().strip()])
    bank.save_owner({"self": ME.astype(np.float32)})
    with db.tx() as t:  # P, taught from a conversation of its own
        db.conn().execute("INSERT INTO enrolled VALUES ('P', 'c-old', 1, 1, ?)", (db.blob(P),))
        bank.recompute(t, "P")


def conv(hour: int, label: str, v: np.ndarray) -> str:
    """A conversation of today: three 6 s sentences of label saying v, its voice and a finished summary."""
    at = dt.datetime.combine(dt.date.today(), dt.time(hour))
    rows = [dict(id=f"{hour}-{k}", start=core.iso(at + dt.timedelta(seconds=8 * k)), end=core.iso(at + dt.timedelta(seconds=8 * k + 6)),
                 speaker=label, text="一句说得够长的话", source="mic") for k in range(3)]
    cid = "c" + at.strftime("%Y%m%d%H%M%S")
    with db.tx() as t:
        db.insert_sentences(t, rows)
        db.insert_conversation(t, {"id": cid, "start": rows[0]["start"], "end": rows[-1]["end"], "participants": [label],
                                   "sentences": 3, "speech_s": 18.0, "device": "mic"})
        db.insert_voices(t, [{"conv": cid, "label": label, "device": "mic", "n": 3, "speech_s": 12.0, "e": bank.unit(v)}])
        db.put_summary({"conversation": cid, "status": "done"}, t)
    SAID.update({r["start"]: bank.unit(v) for r in rows})
    return cid


def card():
    return anyio.run(routes_voices.check_get)["card"]


def answer(a, key=None):
    return anyio.run(routes_voices.check_answer, {"answer": a, "id": key or (db.kv("voicecheck") or {}).get("card", {}).get("id")})


def test_c_then_a(store):
    """c first: yes teaches P a sample from it, once though two pages answer; then a: no pins it apart from 我."""
    ca, cc = conv(1, "S1", near(ME, 0.68)), conv(2, "P", near(P, 0.9))
    with pytest.raises(HTTPException):
        answer("no")
    anyio.run(routes_voices.check_round)
    assert {k: v for k, v in card().items() if k not in ("remaining", "id")} | {"clip": None} == {"kind": "c", "conv": cc, "label": "P", "name": "P", "clip": None, "start": db.conversation(cc)["start"]}
    assert card()["clip"]["text"] == "一句说得够长的话"
    anyio.run(routes_voices.check_round)
    assert card()["conv"] == cc, "one card at a time"

    key = card()["id"]
    async def two_pages():
        out = []

        async def answer():
            try:
                out.append((await routes_voices.check_answer({"answer": "yes", "id": key}))["ok"])
            except HTTPException as e:
                out.append(e.status_code)
        async with anyio.create_task_group() as tg:
            tg.start_soon(answer)
            tg.start_soon(answer)
        return out
    assert sorted(map(str, anyio.run(two_pages))) == ["409", "True"]
    assert [r[0] for r in db.conn().execute("SELECT conv FROM enrolled")].count(cc) == 1, "learnt once"
    assert db.people()["P"][1].shape == (2, 8), "a sample of its own"
    anyio.run(routes_voices.check_round)
    assert card()["kind"] == "a" and card()["conv"] == ca
    assert answer("no")["undo"]
    assert (f"{ca}|S1", "我") in db.apart() and db.conversation(ca)["participants"] == ["S1"] and card() is None
    anyio.run(routes_voices.check_round)
    assert card() is None, "both conversations asked"
    assert [x["answer"] for x in db.kv("voicecheck")["log"]] == ["yes", "no"]


def test_later_not_asked_again(store):
    """以后再说 changes nothing, and the conversation is not asked about again."""
    ca = conv(1, "S1", near(P, 0.66, E[2]))  # b: no quota of its own
    anyio.run(routes_voices.check_round)
    assert card()["conv"] == ca
    answer("later")
    anyio.run(routes_voices.check_round)
    assert card() is None and db.apart() == set() and db.conversation(ca)["participants"] == ["S1"]


def test_unanswered_card_expires(store):
    """An old unanswered card expires without blocking a new date."""
    old = (dt.datetime.now() - dt.timedelta(hours=selfvoice.CHECK_H + 1)).isoformat(timespec="seconds")
    db.put_kv("voicecheck", {"card": {"kind": "c", "conv": "c-gone", "label": "P", "name": "P", "score": 0.2, "at": old}, "asked": {"c-gone": old}})
    ca = conv(1, "S1", near(ME, 0.68))
    anyio.run(routes_voices.check_round)
    assert card()["conv"] == ca and card()["kind"] == "a"
    assert [(x["kind"], x["answer"]) for x in db.kv("voicecheck")["log"]] == [("c", "expired")]


def test_a_once_a_day(store):
    conv(1, "S1", near(ME, 0.68)), conv(2, "S1", near(ME, 0.69, E[2]))
    anyio.run(routes_voices.check_round)
    answer("no")
    anyio.run(routes_voices.check_round)
    assert card() is None, "one owner question: the other a waits for tomorrow"


def test_names_the_user_gave_not_asked(store, monkeypatch):
    """A label the user named is not the diarist's to check (c) nor asked as 我 (a), though it taught nothing."""
    cp, cq = conv(1, "S1", near(P, 0.9)), conv(2, "S1", near(ME, 0.68))
    embed = core.state.pop("embed")  # nothing learnt: no recording to learn from
    people.apply_rename(cp, "S1", "P")
    people.apply_rename(cq, "S1", "Q")
    core.state["embed"] = embed
    assert [r[0] for r in db.conn().execute("SELECT conv FROM enrolled")] == ["c-old"]
    anyio.run(routes_voices.check_round)
    assert card() is None


def test_yes_renames_and_stale_second_question(store, monkeypatch):
    """b: yes renames the label to P as a rename by hand would (and P learns it); past CHECK_DAY a day, no card."""
    cb, cb2 = conv(1, "S1", near(P, 0.66, E[2])), conv(2, "S1", near(P, 0.67, E[3]))
    anyio.run(routes_voices.check_round)
    assert (card()["kind"], card()["conv"]) == ("b", cb2), "the closest to PEOPLE_MIN first"
    answer("yes")
    assert db.conversation(cb2)["participants"] == ["P"] and {r[0] for r in db.conn().execute("SELECT conv FROM enrolled")} == {"c-old", cb2}
    anyio.run(routes_voices.check_round)
    assert card()["conv"] == cb
    db.conn().execute("UPDATE sentences SET speaker = 'S9' WHERE speaker = 'S1'")  # renamed since it popped
    assert answer("yes") == {"ok": False} and card() is None


def test_renamed_since_the_card(store):
    """A voice the user named after its card popped: a yes neither makes it 我 (a) nor says it learnt anything (c)."""
    cr = conv(1, "R", near(ME, 0.68))
    anyio.run(routes_voices.check_round)
    assert card()["kind"] == "a" and card()["conv"] == cr
    with db.tx() as t:  # another voice of theirs merged into R since
        db.put_kv("named", [f"{cr}|R"], t)
    assert answer("yes") == {"ok": False}
    assert db.conversation(cr)["participants"] == ["R"] and card() is None
    db.put_kv("voicecheck", {**db.kv("voicecheck"), "day": "2020-01-01"})
    cc = conv(2, "P", near(P, 0.9))
    anyio.run(routes_voices.check_round)
    assert card()["kind"] == "c" and card()["conv"] == cc
    db.conn().execute("UPDATE sentences SET speaker = 'S9' WHERE speaker = 'P'")
    assert answer("yes") == {"ok": False}
    assert [r[0] for r in db.conn().execute("SELECT conv FROM enrolled")] == ["c-old"]
    assert [x["answer"] for x in db.kv("voicecheck")["log"]] == ["stale", "stale"]


def test_partial_retract(tmp_path):
    from alldayrec import voiceprints
    db.open_db(tmp_path / "partial.db")
    with db.tx() as t:
        for i, e in enumerate([P, ME], 1):
            t.execute("INSERT INTO enrolled VALUES ('P', 'sample', ?, 1, ?)", (i, db.blob(e)))
        bank._sync_vault_for_convs(t, "P", {"sample"})
        bank.forget(t, "P", [2])
    vote, = voiceprints.list_vault("other")
    residual = float(vote["embedding"] @ ME)
    print(f"partial retract: wrong cosine={residual:.6f}")
    assert residual == 0 and vote["embedding"] @ P == pytest.approx(1)


def test_forget_after_rebuild(tmp_path):
    from alldayrec import voice_learning, voiceprints
    db.open_db(tmp_path / "rebuild.db")
    for cid, e in zip(["drop", "keep", "wrong"], [E[2], ME, P]):
        before = {"conv": cid}
        voice_learning.learn_me("我", [(e, 15)], [before])
    voiceprints.retract_conversation("drop")
    voice_learning.forget_me(key=before["me"])
    with np.load(core.owner_npz()) as saved:
        residual = max(float(e @ P) for e in saved.values())
        print(f"forget after rebuild: wrong cosine={residual:.6f}")
        assert residual == 0 and set(saved) == set(db.kv("me_centroids"))
        assert len(saved) == 1 and next(iter(saved.values())) @ ME == pytest.approx(1)


def test_self_answer_sources(tmp_path):
    from alldayrec import voiceprints
    db.open_db(tmp_path / "self.db")
    c1, c2 = conv(1, "S1", ME), conv(2, "S1", P)
    db.put_kv("selfvoice", {"card": {"why": "rule", "convs": 2, "candidates": [
        {"p": 0.99, "bank": bank.unit(ME + P).tolist(), "members": [[c1, "S1"], [c2, "S1"]]}]}})
    anyio.run(routes_voices.self_answer, {"answer": 0})
    sources = {r["source_conv_id"] for r in voiceprints.list_vault("owner")}
    db.delete_conversation(c2)
    residual = float(bank.owner_bank()["self"] @ P)
    db.delete_conversation(c1)
    print(f"self: linked={len(sources - {None})}, wrong cosine={residual:.6f}, file remains={core.owner_npz().exists()}")
    assert sources == {c1, c2} and residual == 0
    assert not core.owner_npz().exists() and not voiceprints.list_vault("owner")
    assert "confirmed" not in db.kv("selfvoice")


@pytest.mark.parametrize("label,e", [("P", near(P, 0.9)), ("S1", near(P, 0.66)), ("S1", near(ME, 0.68))])
@pytest.mark.parametrize("choice", ["yes", "no"])
def test_undo_restores_only_this_answer(store, choice, label, e):
    from alldayrec import voiceprints
    cid = conv(1, label, e)
    anyio.run(routes_voices.check_round)
    original = card()
    undo = answer(choice)["undo"]
    if choice == "no":
        assert db.apart()
    else:
        assert voiceprints.list_vault()
    answer("undo", undo)
    assert not db.apart() and not voiceprints.list_vault()
    assert db.conversation(cid)["participants"] == [label]
    assert db.conn().execute("SELECT COUNT(*) FROM enrolled").fetchone()[0] == 1
    assert list(bank.owner_bank()) == ["self"] and np.allclose(bank.owner_bank()["self"], ME)
    assert card()["conv"] == cid and card()["id"] != original["id"]
    with pytest.raises(HTTPException):
        answer(choice, original["id"])
    with pytest.raises(HTTPException):
        answer("undo", undo)
    assert answer("no" if choice == "yes" else "yes")["ok"]


def test_one_batch_three_questions(store):
    for h in range(5):
        conv(h, "P", near(P, 0.91, E[h + 2]))
    anyio.run(routes_voices.check_round)
    for left in (2, 1, 0):
        assert card()["remaining"] == left and "sample" not in card()
        answer("no")
        anyio.run(routes_voices.check_round)
    assert card() is None
    assert len(db.apart()) == 3


def test_backoff_shown_expiry_and_resume(store):
    from alldayrec import voiceprints
    today = dt.date.today()
    for i in range(6):
        st = db.kv("voicecheck") or {}
        st["day"] = (today - dt.timedelta(days=7)).isoformat()
        db.put_kv("voicecheck", st)
        conv(i, "P", P)
        anyio.run(routes_voices.check_round)
        assert card() and not db.kv("voicecheck")["card"].get("shown_at")
        answer("shown")
        shown = db.kv("voicecheck")["card"]["shown_at"]
        answer("shown")
        if i % 2:
            answer("later")
        else:
            st = db.kv("voicecheck")
            st["day"] = st["card"]["at"] = (today - dt.timedelta(days=1)).isoformat()
            db.put_kv("voicecheck", st)
            anyio.run(routes_voices.check_round)
        st = db.kv("voicecheck")
        assert st["log"][-1]["shown_at"] == shown
        assert st["skips"] == i + 1
        if i == 2:
            assert not selfvoice.check_due(st, today + dt.timedelta(days=5))
            assert selfvoice.check_due(st, today + dt.timedelta(days=6))
    assert voiceprints.voice_learning_state()["check_frequency"] == "paused"
    assert not selfvoice.check_due(st, today + dt.timedelta(days=30))
    answer("resume", "resume")
    assert selfvoice.check_due(db.kv("voicecheck"), today + dt.timedelta(days=1))


def test_ignored_across_conversations_and_restore(store):
    from alldayrec import voiceprints, voice_learning
    v = near(P, 0.91)
    for h in range(2):
        conv(h, "P", v)
    anyio.run(routes_voices.check_round)
    answer("not_a_person")
    ignored, = voiceprints.voice_learning_state()["ignored"]
    assert not card() and not routes_voices.self_cands()
    assert not voice_learning.learn_me("我", [(v, 12)], [{"conv": "other"}])["learned"]
    with db.tx() as t:
        row = core.conversation_rows(db.conversations()[0])[0]
        assert not bank.learn(t, "P", "other", [(row, v)])
    answer("restore", ignored["id"])
    assert len(routes_voices.self_cands()) == 2 and not voiceprints.list_vault("ignored")
    assert not voiceprints.list_vault("other")


def test_strict_rows(store):
    cid = conv(1, "P", P)
    row = core.conversation_rows(db.conversation(cid))[0]
    at = dt.datetime.fromisoformat(row["start"])
    def rows(*rs, spans=None):
        return selfvoice.check_rows(rs, "P", spans or [])
    def sec(n):
        return core.iso(at + dt.timedelta(seconds=n))
    for duration in (4.99, 5, 10, 10.01):
        assert bool(rows({**row, "end": sec(duration)})) == (5 <= duration <= 10)
    for start, end in [(-1, 0), (-2, -0.99), (3, 8), (6.99, 9)]:
        assert not rows(row, dict(speaker="Q", start=sec(start), end=sec(end)))
    assert rows(row, dict(speaker="Q", start=sec(7), end=sec(8)))
    assert not rows(row, dict(speaker="P", start=sec(5), end=sec(7)))
    assert not rows({**row, "music": True})
    assert not rows(row, spans=[{"from": sec(0), "to": sec(6)}])


def test_partial_missing_and_inconsistent_recordings(store, monkeypatch):
    cid = conv(1, "P", P)
    monkeypatch.setitem(core.state, "embed", lambda x: ME)
    anyio.run(routes_voices.check_round)
    assert not card()
    async def partial(*args):
        args[-1]["complete"] = False
        return np.ones(SR)
    monkeypatch.setitem(core.state, "embed", lambda x: P)
    monkeypatch.setattr(audio_window, "cut", partial)
    anyio.run(routes_voices.check_round)
    assert not card()
    async def missing(*args):
        raise audio_window.Unavailable()
    monkeypatch.setattr(audio_window, "cut", missing)
    with pytest.raises(audio_window.Unavailable):
        anyio.run(routes_voices.check_clip, dict(conv=cid, label="P"))


def test_undo_first_of_batch_then_delete_next_source(store):
    cid = conv(1, "P", P)
    other = conv(2, "P", P)
    anyio.run(routes_voices.check_round)
    assert card()["conv"] == other
    key = answer("yes")["undo"]
    assert card()["conv"] == cid
    db.delete_conversation(cid)
    answer("undo", key)
    assert card()["conv"] == other and not card()["remaining"]
    assert cid not in str(db.kv("voicecheck")["card"])


def test_unseen_yesterday_does_not_count_as_skip(store):
    old = (dt.datetime.now() - dt.timedelta(days=1)).isoformat()
    db.put_kv("voicecheck", {"day": old[:10], "skips": 2,
                             "card": {"kind": "c", "score": 0.1, "at": old}})
    cid = conv(1, "P", P)
    anyio.run(routes_voices.check_round)
    assert card()["conv"] == cid and db.kv("voicecheck")["skips"] == 2
    answer("yes")
    assert db.kv("voicecheck")["skips"] == 0


def test_late_broadcast_and_wipe_discard_pending_samples(store):
    from alldayrec import voiceprints
    cid = conv(1, "P", P)
    anyio.run(routes_voices.check_round)
    q = card()
    c = db.conversation(cid)
    db.put_summary({"conversation": cid, "status": "done",
                    "broadcast_spans": [{"from": c["start"], "to": c["end"]}]})
    assert answer("yes", q["id"]) == {"ok": False}
    assert not voiceprints.list_vault("other")
    db.put_kv("voicecheck", {})
    conv(2, "S1", near(ME, 0.68))
    anyio.run(routes_voices.check_round)
    key = answer("yes")["undo"]
    voiceprints.clear_voiceprints()
    with pytest.raises(HTTPException):
        answer("undo", key)
    assert not db.kv("voicecheck") and not core.owner_npz().exists()


def test_partial_owner_forget(tmp_path):
    from alldayrec import voice_learning, voiceprints
    db.open_db(tmp_path / "group.db")
    before = [{"conv": "left"}, {"conv": "right"}]
    voice_learning.learn_me("我", [(ME, 9), (P, 12)], before)
    voice_learning.forget_me(voice="right|我")
    assert db.kv("me_centroids") == {before[0]["me"]: ["left|我"]}
    assert np.allclose(bank.owner_bank()[before[0]["me"]], ME)
    assert [r["source_conv_id"] for r in voiceprints.list_vault("owner")] == ["left"]

def test_account_day_and_ignored_undo(store):
    from alldayrec import account_time, voiceprints
    account_time.set_zone("Pacific/Kiritimati")
    cid = conv(1, "P", P)
    anyio.run(routes_voices.check_round)
    assert db.kv("voicecheck")["day"] == account_time.clock(db.conn()).now().date().isoformat()
    assert voiceprints.voice_learning_state()["pending_clips_count"] == 1
    key = answer("not_a_person")["undo"]
    assert voiceprints.is_ignored_voice(cid, "P", P)
    answer("undo", key)
    assert not voiceprints.is_ignored_voice(cid, "P", P) and card()["conv"] == cid


@pytest.mark.parametrize("action", ["key", "voice", "delete"])
def test_migrated_owner_survives_new_undo_then_retracts(tmp_path, action):
    from alldayrec import voice_learning, voiceprints
    db.open_db(tmp_path / "migration.db")
    old = near(ME, 0.83).astype(np.float32)
    bank.save_owner({"me-old": old, "manual": P})
    original = {"me-old": ["old|我"]}
    db.put_kv("me_centroids", original)
    db._migrate_contacts_and_vault(True)
    assert [v["source_conv_id"] for v in voiceprints.list_vault("owner")] == [None, None]
    before = {"conv": "new"}
    voice_learning.learn_me("我", [(E[2], 15)], [before])
    voice_learning.forget_me(key=before["me"])
    assert db.kv("me_centroids") == original
    voiceprints._sync_owner_from_vault_or_clear()
    assert db.kv("me_centroids") == original
    assert set(bank.owner_bank()) == {"me-old", "manual"}
    assert np.array_equal(bank.owner_bank()["me-old"], old)
    if action == "delete":
        voiceprints.retract_conversation("old")
    elif action == "voice":
        voice_learning.forget_me(voice="old|我")
    else:
        voice_learning.forget_me(key="me-old")
    assert not db.kv("me_centroids")
    assert set(bank.owner_bank()) == {"manual"}
    row, = voiceprints.list_vault("owner")
    assert np.array_equal(row["embedding"], P)


def test_ignore_unnames_media_and_undo_restores_it(store):
    from alldayrec import voiceprints
    cid = conv(1, "P", P)
    anyio.run(routes_voices.check_round)
    assert card()["kind"] == "c"
    db.conn().execute("UPDATE sentences SET text='another line' WHERE start != ?", (card()["clip"]["start"],))
    key = answer("not_a_person")["undo"]
    assert db.conversation(cid)["participants"] == ["S1"]
    assert voiceprints.list_vault("ignored")[0]["name"] == f"{cid}|S1"
    assert voiceprints.voice_learning_state()["ignored"][0]["excerpt"] == "一句说得够长的话"
    answer("undo", key)
    assert db.conversation(cid)["participants"] == ["P"]
    assert not voiceprints.list_vault("ignored") and card()["kind"] == "c"


@pytest.mark.parametrize("reason", ["incomplete", "mismatch", "missing", "temporary", "degraded"])
def test_check_round_retries_only_transient_failures(store, monkeypatch, reason):
    from alldayrec import compute
    conv(1, "P", P)
    calls = []
    async def cut(*args):
        calls.append(1)
        if reason == "temporary":
            raise audio_window.Unavailable()
        if reason == "missing":
            raise audio_window.NoRecording()
        args[-1]["complete"] = reason != "incomplete"
        return ME
    def embed(x):
        if reason == "degraded":
            raise compute.InferDegraded("embed", "timeout")
        return x
    with monkeypatch.context() as m:
        m.setattr(audio_window, "cut", cut)
        m.setitem(core.state, "embed", embed)
        anyio.run(routes_voices.check_round)
        assert calls and not card()
        calls.clear()
        anyio.run(routes_voices.check_round)
        retry = reason in ("temporary", "degraded")
        assert bool(calls) == retry
    conv(2, "P", P)
    anyio.run(routes_voices.check_round)
    assert card()["remaining"] == int(retry)
