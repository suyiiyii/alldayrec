"""Late arrivals: durable coverage, closed-conversation attachment and atomic reference migration."""
import datetime as dt
import json
import time

import anyio
import numpy as np
import pytest

from alldayrec import audio, core, db, late, late_backfill, late_merge, late_store, monitor, routes_api, routes_speakers, routes_upload, tenant
from alldayrec.tenant import T
from test_backlog import EnergyVad, heard, tone, wav

BASE = dt.datetime(2026, 10, 20, 10)
D = "test-recorder"
A, B = "c20261020100000", "c20261020101000"
E1, E2, E3 = np.eye(3, dtype=np.float32)


def ms(s):
    return round((BASE + dt.timedelta(seconds=s)).timestamp() * 1000)


def iso(s):
    return core.iso(BASE + dt.timedelta(seconds=s))


def row(s, end=None, speaker="S1", text=None):
    return dict(id=f"f{s}", start=iso(s), end=iso(end if end is not None else s + 15),
                speaker=speaker, source=D, text=text or str(s), engine="test", state="final")


def conv(t, cid, start, end, labels=("S1",)):
    c = dict(id=cid, start=iso(start), end=iso(end), participants=list(labels), sentences=1, speech_s=end-start, device=D)
    db.insert_conversation(t, c)
    db.insert_sentences(t, [row(start, end, labels[0])])
    return c


def span(a, b, ready=True):
    with db.tx() as t:
        late_store.enqueue(t, D, ms(a), ms(b), round(time.time()*1000), ready)
    db.put_kv(f"finalized_to:{D}", iso(b+1000))
    return dict(db.conn().execute("SELECT * FROM late_spans ORDER BY id DESC LIMIT 1").fetchone())


@pytest.fixture
def store(tmp_path):
    db.open_db(tmp_path / "live.db")
    return tmp_path


def test_ledger_predicate_duplicates_and_longer_resend(store, monkeypatch):
    monkeypatch.setattr(audio, "decode", lambda body, **kw: np.zeros(len(body)*audio.SR, np.int16))
    monkeypatch.setattr(audio, "health", lambda x: (0, 0, 0, 0))
    audio.save(D, ms(30), b"aaa", "audio/wav")
    assert not list(db.conn().execute("SELECT * FROM late_spans"))
    T().read_to[D] = ms(30)
    assert late_store.is_late(D, ms(0))
    audio.save(D, ms(0), b"aaa", "audio/wav")
    audio.save(D, ms(0), b"aaa", "audio/wav")
    s = dict(db.conn().execute("SELECT * FROM late_spans").fetchone())
    assert json.loads(s["ranges"]) == [[ms(0), ms(3)]]
    audio.save(D, ms(0), b"aaaaa", "audio/wav")
    s = dict(db.conn().execute("SELECT * FROM late_spans").fetchone())
    assert json.loads(s["ranges"]) == [[ms(0), ms(5)]]
    audio.save("other", ms(0), b"aaa", "audio/wav")
    assert db.conn().execute("SELECT count(*) FROM late_spans").fetchone()[0] == 1


def test_save_reports_late_like_save_file(store, monkeypatch):
    monkeypatch.setattr(audio, "decode", lambda body, **kw: np.zeros(len(body)*audio.SR, np.int16))
    monkeypatch.setattr(audio, "health", lambda x: (0, 0, 0, 0))
    report = {}
    assert audio.save(D, ms(30), b"aaa", "audio/wav", report=report) == 3
    assert report == {"late": False}
    T().read_to[D] = ms(30)
    assert audio.save(D, ms(0), b"aaa", "audio/wav", report=report) == 3
    assert report == {"late": True}
    assert audio.save(D, ms(0), b"aa", "audio/wav", report=report) == 3, "a shorter resend gets the kept copy's seconds"
    assert report == {"late": False}
    row = db.conn().execute("SELECT seconds, size, samples, env FROM pieces WHERE start_ms = ?", (ms(0),)).fetchone()
    assert tuple(row) == (3, 3, 3 * audio.SR, audio.envelope(np.zeros(3 * audio.SR, np.int16)))


def test_piece_starting_behind_the_reader_only_its_overlap_is_late_and_its_new_end_streams(store):
    """A recorder's new file starts with audio sent before it: its first piece starts behind the reader's and ends past
    it (12-30: 7.5 s of new speech registered late, heard minutes afterwards)."""
    x = np.concatenate([tone(i, 1) for i in range(60)])
    save = lambda a, b: audio.save(D, ms(a), wav(x[round(a * audio.SR):round(b * audio.SR)]), "audio/wav")
    ranges = lambda: [json.loads(r[0]) for r in db.conn().execute("SELECT ranges FROM late_spans ORDER BY start_ms")]
    save(15, 25)

    got = []

    async def read():
        async for _, y in audio.stream(D, None):
            got.append(y)

    async def until(seconds):  # the reader has been handed that much, and waits for more
        with anyio.fail_after(10):
            while sum(map(len, got)) < seconds * audio.SR or audio.queued(D):
                await anyio.sleep(0.02)

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(read)
            await until(10)
            assert not ranges()
            save(12, 32)
            assert audio.queued(D) == 1, "the pipeline does not finalize past audio its reader still gets"
            assert ranges() == [[[ms(12), ms(15)]]], "what is before the reader's place, less what was there"
            await until(17)
            save(20, 24), save(26, 31)  # behind the reader and all of it there already: neither late nor handed out
            save(32, 40)
            await until(25)
            tg.cancel_scope.cancel()
    anyio.run(run)
    assert ranges() == [[[ms(12), ms(15)]]]
    heard_x = np.concatenate(got)
    assert len(heard_x) == 25 * audio.SR and np.array_equal(heard_x, x[15 * audio.SR:40 * audio.SR]), "15-40 s, each moment once"
    assert db.kv(f"read_to:{D}") == ms(32) and db.kv(f"read_end:{D}") == ms(40)


def test_queue_counts_what_the_reader_hands_out_to_the_sample(store):
    """queued() looks at the reader's own rows, in its order, from where it is done to: ends to the sample, not the ms
    their seconds are rounded to, and nothing it has not read counts as read."""
    x = np.concatenate([tone(i, 1) for i in range(1, 41)])
    n = 25 * audio.SR
    cut = lambda a, b: audio.save(D, ms(0) + a * 1000 // audio.SR, wav(x[a:b]), "audio/wav")
    done = lambda at, end: (T().read_to.update({D: at}), T().read_done.update({D: end}))

    async def read(after=None):  # all there is, then what the reader is done with
        got = []

        async def take():
            async for _, y in audio.stream(D, after):
                got.append(y)
        async with anyio.create_task_group() as tg:
            tg.start_soon(take)
            with anyio.fail_after(10):
                await anyio.sleep(0.1)
                while audio.queued(D):
                    await anyio.sleep(0.02)
            tg.cancel_scope.cancel()
        return np.concatenate(got)

    # two tails that start behind the reader, one inside the other: the first in start order brings all there is
    cut(15 * audio.SR, n), cut(12 * audio.SR, 32 * audio.SR), cut(14 * audio.SR, 30 * audio.SR)
    done(ms(15), ms(25))
    assert audio.queued(D) == 1
    # an end 7 samples (0.44 ms) past what was read: 25 s to the ms, 7 samples of new audio all the same
    db.conn().execute("DELETE FROM pieces")
    cut(15 * audio.SR, n), cut(16 * audio.SR, n + 7)
    assert db.conn().execute("SELECT count(DISTINCT start_ms + seconds * 1000) FROM pieces").fetchone()[0] == 1
    done(ms(15), ms(25))
    assert audio.queued(D) == 1
    assert np.array_equal(anyio.run(read), x[15 * audio.SR:n + 7])
    # one from before the window, never read, over all that waits: it takes nothing off the queue
    db.conn().execute("DELETE FROM pieces")
    with db.tx() as t:
        for a, sec in ((0, 1500), (1000, 10), (1010, 10), (1020, 10)):
            t.execute("INSERT INTO pieces (device, start_ms, seconds, path) VALUES (?, ?, ?, 'x')", (D, ms(a), sec))
    done(ms(1000), ms(1010))
    assert audio.queued(D) == 2


def test_piece_long_behind_the_reader_is_late_as_a_whole(store):
    """The reader looks TAIL_MS back for a new end: one starting earlier goes to the late queue with all of it."""
    T().read_to[D] = ms(700)
    db.put_kv(f"read_to:{D}", ms(700))
    db.put_kv(f"read_end:{D}", ms(710))
    with db.tx() as t:
        late_store.record(t, D, ms(0), ms(720), 1)
    assert [json.loads(r[0]) for r in db.conn().execute("SELECT ranges FROM late_spans")] == [[[ms(0), ms(720)]]]
    with db.tx() as t:
        late_store.record(t, D, ms(705), ms(708), 2)  # started after the reader's: not late, once() skips it
    assert db.conn().execute("SELECT count(*) FROM late_spans").fetchone()[0] == 1


def test_ledger_subtracts_all_prior_coverage_and_preserves_holes(store):
    for start, sec in [(10, 10), (30, 10), (15, 2)]:
        db.conn().execute("INSERT INTO pieces (device,start_ms,seconds,path,received_ms) VALUES (?,?,?,?,?)", (D, ms(start), sec, "x", 1))
    db.put_kv(f"read_to:{D}", ms(90))
    T().read_to[D] = ms(90)
    with db.tx() as t:
        late_store.record(t, D, ms(0), ms(50), 100)
    assert [json.loads(r[0]) for r in db.conn().execute("SELECT ranges FROM late_spans ORDER BY start_ms")] == [
        [[ms(0), ms(10)]], [[ms(20), ms(30)]], [[ms(40), ms(50)]]]
    assert late_store.subtract([[0, 10]], [[1, 2], [2, 6], [8, 10]]) == [[0, 1], [6, 8]]


def test_upload_note_uses_save_snapshot_when_reader_advances_during_await(store, monkeypatch):
    save = audio.save_file
    def advancing(*args):
        result = save(*args)
        db.put_kv(f"read_to:{D}", ms(100))
        T().read_to[D] = ms(100)
        return result
    monkeypatch.setattr(audio, "save_file", advancing)
    class Upload:
        headers = {"content-type": "audio/wav"}
        async def stream(self):
            yield wav(np.zeros(audio.SR, np.int16))
    anyio.run(routes_upload.chunk, Upload(), D, ms(0))
    assert late_store.is_late(D, ms(0)), "the reader advanced before the route resumed"
    assert T().events[-1]["kind"] == "info"
    assert db.conn().execute("SELECT count(*) FROM late_spans").fetchone()[0] == 0
    anyio.run(routes_upload.chunk, Upload(), D, ms(-10))
    assert T().events[-1]["kind"] == "warn"
    assert db.conn().execute("SELECT count(*) FROM late_spans").fetchone()[0] == 1


def test_settle_defer_release_and_final_commit_barrier(store, monkeypatch):
    monkeypatch.setattr(late_store, "LATE_SETTLE_S", 180)
    with db.tx() as t:
        late_store.enqueue(t, D, ms(0), ms(30), 1_000)
    assert late_store.claim(1_000_000) is None
    db.put_kv(f"finalized_to:{D}", iso(100))
    assert late_store.claim(180_000) is None
    db.put_kv(f"open_conversation:{D}", {"start": iso(100), "end": iso(120)})
    assert late_store.claim(182_000) is None
    assert db.conn().execute("SELECT status FROM late_spans").fetchone()[0] == "deferred"
    db.put_kv(f"open_conversation:{D}", None)
    assert late_store.claim(182_000)["tries"] == 1
    s = span(500, 520, ready=False)
    late_store.release(D)
    assert late_store.claim(s["last_ms"])["ready"] == 1


def test_bean_status_with_nothing_left_releases_late_audio(store):
    """A bean's status saying its phone lacks nothing and sends nothing releases the late audio in by then."""
    bean = {"model": "D3200", "battery": 90, "recording": True, "queue_n": 0, "queue_kb": 0}
    ready = lambda: [r[0] for r in db.conn().execute("SELECT ready FROM late_spans ORDER BY id")]
    report = lambda hw: anyio.run(routes_upload.device_status_report, D, hw)
    span(0, 30, ready=False)
    # fields missing or saying more is coming: the settle stays
    for hw in ({**bean, "backlog_s": 5389, "backlog_held": "recording"},  # the bean has audio the phone lacks
               {**bean, "queue_n": 3},                                    # the phone has pieces still to send
               {k: v for k, v in bean.items() if k != "queue_n"},         # an older app: no queue in its status
               {**bean, "model": "LR-X1"}):                               # a recorder: its backlog goes by the hold
        report(hw)
        assert ready() == [0]
    report(bean)
    assert ready() == [1]
    assert late_store.claim(round(time.time() * 1000))["start_ms"] == ms(0)
    # a late status: audio arriving after it was not in its view, and waits for the settle (or the next status)
    time.sleep(0.002)  # a later millisecond than the release's
    s = span(100, 130, ready=False)
    assert ready() == [1, 0]
    assert late_store.claim(s["last_ms"]) is None
    assert late_store.claim(s["last_ms"] + late_store.LATE_SETTLE_S * 1000)["start_ms"] == ms(100)


def test_retry_backoff_failed_and_restart(store):
    span(0, 20)
    for i in range(1, 4):
        s = late_store.claim(round(time.time()*1000)+1_000_000*i)
        assert s["tries"] == i
        late_store.failed(s, ValueError("provider secret should never persist"), now_ms=i*1_000)
        assert db.conn().execute("SELECT note FROM late_spans").fetchone()[0] == "ValueError"
    assert db.conn().execute("SELECT status FROM late_spans").fetchone()[0] == "failed"
    assert late_store.claim(10**16) is None
    s = span(100, 120)
    assert late_store.claim(10**16)
    db.open_db(store / "live.db")
    assert late_store.is_late(D, ms(1))
    late_store.recover()
    assert db.conn().execute("SELECT status,tries FROM late_spans WHERE id=?", (s["id"],)).fetchone()[:] == ("waiting", 1)


@pytest.mark.parametrize("a,b", [(20, 40), (100, 120), (-100, -80)])
def test_attach_inside_adjacent_and_earlier_keeps_id(store, a, b):
    with db.tx() as t:
        conv(t, A, 0, 60)
    before = [tuple(r) for r in db.conn().execute("SELECT rowid,* FROM sentences")]
    s = span(a, b)
    changed, removed = late_merge.attach(s, [row(a, b)], {"S1": E1}, {A: {"S1": E1}})
    assert not removed and changed[0]["id"] == A and changed[0]["sentences"] == 2
    assert db.summary(A)["status"] == "pending"
    assert tuple(db.conn().execute("SELECT rowid,* FROM sentences ORDER BY rowid").fetchone()) == before[0]


def test_new_conversations_use_gap_minimum_and_keep_corrections(store):
    s = span(0, 1100)
    rs = [row(0, 20), row(700, 720), row(1090, 1095)]
    cs, removed = late_merge.attach(s, rs, {"S1": E1}, {})
    assert len(cs) == 2 and not removed
    assert [c["start"] for c in cs] == [iso(0), iso(700)]
    assert len(db.sentences("", "z")) == 3
    db.conn().execute("UPDATE sentences SET text = ?, speaker = ? WHERE id = ?", ("corrected", "Named", "f0"))
    before = [tuple(r) for r in db.conn().execute("SELECT rowid,* FROM sentences")]
    late_merge.attach(s, rs, {"S1": E1}, {})
    assert [tuple(r) for r in db.conn().execute("SELECT rowid,* FROM sentences")] == before


def test_speaker_mapping_uses_cosine_threshold_and_reserves_collisions():
    got = late_merge.label_map(["S1", "S2", "S3", "我", "Named", "S?"], {"S1": E2, "S2": E1, "S3": E3}, {"S1": E1}, {"S1"})
    assert got == {"Named": "Named", "S1": "S2", "S2": "S1", "S3": "S3", "S?": "S?", "我": "我"}


def test_inside_hole_preserves_edited_rows_and_later_live_gap_commit(store):
    with db.tx() as t:
        c = conv(t, A, 0, 20)
        c.update(end=iso(120), sentences=2)
        db.insert_conversation(t, c)
        db.insert_sentences(t, [row(100, 120, "Named", "corrected existing text")])
    s = span(40, 60)
    cs, _ = late_merge.attach(s, [row(40, 60)], {"S1": E1}, {A: {"S1": E1}})
    assert cs[0]["sentences"] == 3
    db.conn().execute("UPDATE sentences SET text = 'corrected late text' WHERE id = 'f40'")
    with db.tx() as t:
        db.replace_sentences(t, iso(20), iso(90), [], D)
        db.replace_sentences(t, iso(20), iso(90), [row(39, 61, text="replayed copy")], D)
    assert [(r["id"], r["text"]) for r in db.sentences(iso(20), iso(90), source=D)] == [("f40", "corrected late text")]
    assert db.sentences(iso(100), iso(121), source=D)[0]["text"] == "corrected existing text"


def test_longer_retransmit_tail_is_processable_once_live_reader_is_drained(store):
    s = span(60, 90)
    db.put_kv(f"finalized_to:{D}", iso(60))
    db.put_kv(f"read_end:{D}", ms(60))
    assert late_store.claim(10**16)["id"] == s["id"]


def test_alias_chains_preserve_old_todo_and_voice_requests(store):
    with db.tx() as t:
        conv(t, A, 0, 30)
        conv(t, B, 600, 630)
        db.put_summary({"conversation": B, "status": "done", "todos": [{"text": "action", "owner": "我"}]}, t)
    original = db.todo_ids(B, db.summary(B)["todos"])[0]
    s = span(40, 600)
    late_merge.attach(s, [row(40, 590)], {"S1": E1}, {})
    earlier = "c20261020095000"
    with db.tx() as t:
        conv(t, earlier, -600, -570)
    s = span(-560, 0)
    late_merge.attach(s, [row(-560, -10)], {"S1": E1}, {})
    assert db.resolve_conversation(B) == earlier
    assert db.resolve_conversation(A) == earlier
    assert db.todo(original)["text"] == "action"
    anyio.run(routes_api.todo_mark, original, {"mark": "done"})
    assert db.closed_todos()[db.resolve_todo(original)] == "done"


def test_deferred_again_if_open_conversation_appears_during_model_call(store):
    s = span(0, 30)
    db.put_kv(f"open_conversation:{D}", {"start": iso(45), "end": iso(90)})
    assert late_merge.attach(s, [row(0, 20)], {}, {}) == ([], [])
    assert db.conn().execute("SELECT status FROM late_spans").fetchone()[0] == "deferred"
    assert not db.sentences("", "z")


def test_inflight_old_summary_cannot_overwrite_merged_transcript(store, monkeypatch):
    from alldayrec import summaries
    with db.tx() as t:
        conv(t, A, 0, 30)
    seen = []
    async def run():
        started, finish = anyio.Event(), anyio.Event()
        async def summarize(c, tags):
            seen.append(c["sentences"])
            if len(seen) == 1:
                started.set()
                await finish.wait()
            return {"conversation": c["id"], "status": "done", "title": str(c["sentences"]), "todos": []}
        monkeypatch.setattr(summaries, "summarize", summarize)
        T().summaries[0].send_nowait(db.conversation(A))
        async with anyio.create_task_group() as tg:
            tg.start_soon(summaries.summarize_loop)
            await started.wait()
            s = span(60, 80)
            cs, _ = late_merge.attach(s, [row(60, 80)], {"S1": E1}, {A: {"S1": E1}})
            late_store.queue_summaries()
            finish.set()
            with anyio.fail_after(5):
                while (db.summary(A) or {}).get("status") != "done":
                    await anyio.sleep(0.01)
            tg.cancel_scope.cancel()
    anyio.run(run)
    assert seen == [1, 2] and db.summary(A)["title"] == "2"


def test_bridge_moves_every_reference_and_alias_api(store):
    with db.tx() as t:
        conv(t, A, 0, 30)
        conv(t, B, 600, 630, ("S1", "S2", "Named"))
        db.insert_sentences(t, [row(615, 625, "S2", "second voice")])
        db.insert_voices(t, [{"conv": A, "label": "S1", "device": "live", "e": E1, "k": 1},
                             {"conv": B, "label": "S1", "device": "live", "e": E2, "k": 1},
                             {"conv": B, "label": "S2", "device": "live", "e": E1, "k": 1}])
        for cid in (A, B):
            db.put_summary({"conversation": cid, "status": "done", "todos": [{"owner": "我", "to": "S1", "text": cid, "at": iso(10 if cid == A else 610)}]}, t)
        todo = db.todo_ids(B, db.summary(B)["todos"])[0]
        db.mark_todos([todo], "done")
        t.execute("INSERT INTO todo_auto VALUES (?, ?, 'hint', '', ?, 'f600', 'x', NULL, NULL, NULL, 'now', NULL)", (todo, B, B))
        db.put_timeline(B, {"conversation": B, "speaker": "S1", "messages": []}, t)
        db.put_name_hints({"conv": B, "names": [{"who": "S1", "by": "S2", "name": "test"}]}, t)
        t.execute("INSERT INTO feedback VALUES (?,?,?)", (B, "now", "keep feedback"))
        t.execute("INSERT INTO stars (id, conv, at) VALUES (?,?,?)", ("f600", B, "now"))
        t.execute("INSERT INTO enrolled VALUES (?,?,?,1,?)", ("Named", B, 2, db.blob(E1)))
        t.execute("INSERT INTO apart VALUES (?,?)", (B+"|S1", B+"|S2"))
        db.put_profile({"name": "Named", "facts": [{"text": "fact", "src": [{"conv": B}]}]})
        db.put_kv("recap:2026-10-20", {"date": "2026-10-20", "todos": [{"conv": B, "id": todo, "text": B}], "highlights": [{"conv": B}]}, t)
        db.put_kv("me_centroids", {"me-test": [B+"|我"]}, t)
        db.put_kv(f"live:{D}", {"conversation": B}, t)
        db.put_kv("selfvoice", {"card": {"candidates": [{"members": [{"conv": B, "label": "S1"}]}]}}, t)
    T().undo["old"] = [{"conv": B}]
    s = span(40, 600)
    rows = [row(i, i+20) for i in (40, 200, 400, 580)]
    cs, gone = late_merge.attach(s, rows, {"S1": E1}, {A: {"S1": E1}, B: {"S1": E2, "S2": E1, "Named": E3}})
    assert gone == [B] and cs[0]["id"] == A
    assert db.conversation(B)["id"] == A
    assert db.resolve_voice(B, "S1") == (A, "S2") and db.resolve_voice(B, "S2") == (A, "S1")
    assert db.conn().execute("SELECT speaker FROM sentences WHERE id=?", ("f600",)).fetchone()[0] == "S2"
    assert db.conn().execute("SELECT speaker FROM sentences WHERE id=?", ("f615",)).fetchone()[0] == "S1"
    assert {v["conv"] for v in db.voices()} == {A}
    for table in ("feedback", "stars", "enrolled", "todo_marks"):
        assert db.conn().execute(f"SELECT conv FROM {table}").fetchone()[0] == A
    nid = db.resolve_todo(todo)
    assert db.closed_todos()[nid] == "done" and db.todo(todo)["id"] == nid
    assert tuple(db.conn().execute("SELECT todo, conv, src FROM todo_auto").fetchone()) == (nid, A, A)
    assert db.name_hints(A)[A]["names"][0]["who"] == "S2"
    assert db.timeline(A)["conversation"] == A
    assert db.apart() == {(A+"|S2", A+"|S1")}
    assert db.profile("Named")["facts"][0]["src"][0]["conv"] == A
    assert db.kv("me_centroids")["me-test"] == [A+"|我"]
    assert db.kv(f"live:{D}")["conversation"] == A
    assert db.kv("selfvoice")["card"]["candidates"][0]["members"][0] == {"conv": A, "label": "S2"}
    assert db.kv("recap:2026-10-20")["stale"] and db.kv("recap_revision:2026-10-20") == 1
    assert db.kv(f"conversation_revision:{A}") == 1
    assert db.kv("recap:2026-10-20")["todos"][0]["id"] == nid
    assert "old" not in T().undo
    got = anyio.run(routes_api.conversation, B)
    assert got["id"] == A and got["summary"]["conversation"] == A
    anyio.run(routes_api.add_feedback, B, {"text": "through old link"})
    assert db.feedback(A)[0]["conv"] == A
    anyio.run(routes_api.todo_unmark, todo)
    assert nid not in db.closed_todos()
    anyio.run(routes_speakers.rename, B, {"from": "S1", "to": "S2"})
    assert "S2" not in db.conversation(A)["participants"], "both labels of an old-ID rename resolve through its alias"


def test_merge_atomic_rollback(store, monkeypatch):
    with db.tx() as t:
        conv(t, A, 0, 30)
        conv(t, B, 600, 630)
    s = span(40, 600)
    def boom(*args):
        raise RuntimeError("transaction test")
    monkeypatch.setattr(late_merge, "merge", boom)
    with pytest.raises(RuntimeError):
        late_merge.attach(s, [row(40, 590)], {"S1": E1}, {})
    assert db.resolve_conversation(B) == B
    assert len(db.sentences("", "z")) == 2 and len(db.conversations()) == 2


def test_tenant_isolation_and_status_without_live_pipeline(store):
    first = T()
    s = span(0, 20)
    assert monitor.status()["devices"][0]["late"]["waiting"]["spans"] == 1
    db.open_db(store / "other/live.db")
    assert late_store.claim(10**16) is None and monitor.status()["devices"] == []
    tenant.enter(first)
    assert late_store.claim(10**16)["id"] == s["id"]


@pytest.mark.parametrize("persist", [False, True])
def test_processor_uses_exact_audio_and_logs_late_pass(store, monkeypatch, persist):
    T().seg_emb = persist
    from alldayrec import infer
    monkeypatch.setattr(infer, "StreamVad", EnergyVad)
    monkeypatch.setitem(core.state, "embed", lambda x: E1)
    np.savez(store / "owner-redimnet2.npz", owner=E2)
    x = np.concatenate([tone(1, 5), np.zeros(2*audio.SR, np.int16), tone(2, 5)])
    audio.save(D, ms(0), wav(x), "audio/wav")
    s = span(0, 12)
    async def engine(x, speech, **kw):
        assert kw["kind"] == "late"
        return [{**g, "engine": "test"} for g in heard(x)]
    monkeypatch.setattr(late.asr, "engine_segs", engine)
    assert np.array_equal(late.read_exact(D, ms(3), ms(9)), x[3*audio.SR:9*audio.SR])
    anyio.run(late.process, s)
    trace = [json.loads(l) for l in (store/"2026-10-20.passes.jsonl").read_text().splitlines()]
    assert all(p["layer"] == "late" and p["device"] == D for p in trace)
    assert db.conn().execute("SELECT status FROM late_spans").fetchone()[0] == "done"
    assert len(db.sentences("", "z")) >= 1
    kept = db.conn().execute("SELECT count(*) FROM seg_emb e JOIN sentences s ON e.sentence=s.rowid "
                             "AND e.device=s.source AND e.sentence_start=s.start WHERE s.late=1").fetchone()[0]
    assert bool(kept) is persist
    assert db.conn().execute("SELECT first_sample_ms FROM voices WHERE label='S1'").fetchone()[0] == ms(0)
    assert {r["speaker"] for r in db.sentences("", "z")} == {"S1"}, "close-time evidence resolves the initial S?"
    assert len(db.conversations()) == 1


def test_unicode_pass_roundtrip(store, monkeypatch):
    """Run the actual late pipeline and backfill reader under the platform's default locale."""
    from alldayrec import infer
    monkeypatch.setattr(infer, "StreamVad", EnergyVad)
    monkeypatch.setitem(core.state, "embed", lambda x: E1)
    text = "补传完成 🎙️"

    async def engine(x, speech, **kw):
        return [{**g, "engine": "test", "text": text} for g in heard(x)]

    monkeypatch.setattr(late.asr, "engine_segs", engine)
    audio.save(D, ms(0), wav(tone(1, 5)), "audio/wav")
    anyio.run(late.process, span(0, 5))
    path = store / f"{BASE.date()}.passes.jsonl"
    lines = path.read_text(encoding="utf-8").splitlines()
    assert len(lines) == 1 and text in lines[0]
    assert json.loads(lines[0])["segs"][0]["text"] == text
    assert db.conn().execute("SELECT status FROM late_spans").fetchone()[0] == "done"
    assert late_backfill.candidates(1, BASE.date())[0] == {}


def test_backfill_hand_built_history_dry_run_and_idempotence(store, monkeypatch):
    from alldayrec import infer
    monkeypatch.setattr(infer, "StreamVad", EnergyVad)
    day = dt.date.today()
    base = round(dt.datetime.combine(day, dt.time(10)).timestamp()*1000)
    for offset, received in [(0, 100), (20, 200), (40, 100), (60, None)]:
        audio.save(D, base+offset*1000, wav(tone(1, 10)), "audio/wav")
        db.conn().execute("UPDATE pieces SET received_ms=? WHERE start_ms=?", (received, base+offset*1000))
    p = {"layer": "final", "device": D, "from": core.iso(dt.datetime.fromtimestamp(base/1000)),
         "to": core.iso(dt.datetime.fromtimestamp(base/1000)+dt.timedelta(seconds=60)),
         "at": dt.datetime.fromtimestamp(0.15).isoformat()}
    (store/f"{day}.passes.jsonl").write_text(json.dumps(p)+"\n")
    before = db.conn().total_changes
    found = anyio.run(late_backfill.scan, 30, True)
    assert found["days"][0]["spans"] == 1 and found["days"][0]["minutes"] == 0.17
    assert found["days"][0]["speech_minutes"] > 0
    assert found["skipped_null_received_days"] == [str(day)]
    assert db.conn().total_changes == before
    assert anyio.run(late_backfill.scan, 30, False)["enqueued"] == 1
    assert anyio.run(late_backfill.scan, 30, False)["enqueued"] == 0


def test_backfill_exact_pass_ranges_skip_final_speech_but_keep_clock_holes(store):
    day = dt.date.today()
    start = dt.datetime.combine(day, dt.time(10))
    base = round(start.timestamp()*1000)
    for offset, received in [(0, 100), (20, 200), (40, 100)]:
        db.conn().execute("INSERT INTO pieces (device,start_ms,seconds,path,received_ms) VALUES (?,?,?,?,?)",
                          (D, base+offset*1000, 10, "x", received))
    t = lambda s: core.iso(start+dt.timedelta(seconds=s))
    path = store/f"{day}.passes.jsonl"
    p = {"layer": "final", "device": D, "from": t(0), "to": t(50), "audio_ranges": [[t(0), t(10)], [t(40), t(50)]]}
    path.write_text(json.dumps(p)+"\n")
    found, _ = late_backfill.candidates(1)
    assert found[D] == [[[base+20_000, base+30_000]]]
    p["audio_ranges"].append([t(20), t(30)])
    path.write_text(json.dumps(p)+"\n")
    found, _ = late_backfill.candidates(1)
    assert not found[D]


def test_legacy_pass_row_crossing_hole_does_not_hide_audio_received_after_pass(store):
    day = dt.date.today()
    start = dt.datetime.combine(day, dt.time(10))
    base = round(start.timestamp()*1000)
    for offset, received in [(0, base+100_000), (20, base+200_000), (40, base+100_000)]:
        db.conn().execute("INSERT INTO pieces (device,start_ms,seconds,path,received_ms) VALUES (?,?,?,?,?)",
                          (D, base+offset*1000, 10, "x", received))
    t = lambda s: core.iso(start+dt.timedelta(seconds=s))
    with db.tx() as tx:
        db.insert_sentences(tx, [{"id": "crosses-gap", "start": t(5), "end": t(45), "source": D, "text": "heard on either side"}])
    trace = {"layer": "final", "device": D, "from": t(0), "to": t(50), "at": t(150)}
    (store/f"{day}.passes.jsonl").write_text(json.dumps(trace)+"\n")
    found, _ = late_backfill.candidates(1)
    assert found[D] == [[[base+20_000, base+30_000]]]


def test_pending_spans_and_eta_for_the_pages(store):
    assert late_store.pending(D) is None
    a = span(0, 600)
    span(630, 1200)  # 30 s on: one stretch with the first
    span(4000, 4060)
    now = round(time.time() * 1000)
    p = late_store.pending(D, now)
    assert p["spans"] == [[iso(0)[:19], iso(1200)[:19]], [iso(4000)[:19], iso(4060)[:19]]]
    assert p["eta_s"] is None and not p["deferred"], "no pace after a restart: no number"
    T().late_pace = [(600_000, 60.0)]  # 10 min of audio in a minute
    assert late_store.pending(D, now)["eta_s"] == round((600 + 570 + 60) / 10)
    db.conn().execute("UPDATE late_spans SET status='processing' WHERE id=?", (a["id"],))
    T().late_claim = (a["id"], now / 1000 - 30)
    assert late_store.pending(D, now)["eta_s"] == round((600 / 10 - 30) + (570 + 60) / 10), "what it has had of its turn"
    T().late_claim = (a["id"], now / 1000 - 600)
    assert late_store.pending(D, now)["eta_s"] == round((570 + 60) / 10), "an overdue span counts none, not less than none"
    db.conn().execute("UPDATE late_spans SET status='deferred' WHERE id=?", (a["id"],))
    assert late_store.pending(D, now)["eta_s"] is None and late_store.pending(D, now)["deferred"]
    db.conn().execute("UPDATE late_spans SET status='done', done_ms=? WHERE status != 'done'", (now,))
    assert late_store.pending(D, now) is None and monitor.status()["devices"][0]["late_pending"] is None


def test_pending_waits_out_the_settle(store):
    s = span(0, 60, ready=False)
    T().late_pace = [(60_000, 6.0)]
    assert late_store.pending(D, s["last_ms"] + 30_000)["eta_s"] == round(6 + late_store.LATE_SETTLE_S - 30)


def test_processor_keeps_its_pace_of_spans_done(store, monkeypatch):
    first, second = span(0, 20), span(100, 160)
    async def run():
        async def process(s):
            if s["id"] == second["id"]:
                db.conn().execute("UPDATE late_spans SET status='done' WHERE id=?", (s["id"],))
                tg.cancel_scope.cancel()
            else:
                db.conn().execute("UPDATE late_spans SET status='deferred' WHERE id=?", (s["id"],))
                db.conn().execute("UPDATE late_spans SET next_ms=? WHERE id=?", (10**16, s["id"]))
        monkeypatch.setattr(late, "process", process)
        async with anyio.create_task_group() as tg:
            tg.start_soon(late.processor)
            with anyio.fail_after(2):
                await anyio.sleep_forever()
    anyio.run(run)
    assert [a for a, _ in T().late_pace] == [60_000], "a span deferred again is no measure"


def test_pending_says_no_number_while_the_processor_cannot_take_it(store):
    s = span(0, 600)
    T().late_pace = [(600_000, 60.0)]
    now = round(time.time() * 1000)
    assert late_store.pending(D, now)["eta_s"] == 60
    db.conn().execute("UPDATE late_spans SET next_ms=? WHERE id=?", (now + 60_000, s["id"]))
    assert late_store.pending(D, now)["eta_s"] is None, "a retry's backoff"
    db.conn().execute("UPDATE late_spans SET next_ms=0 WHERE id=?", (s["id"],))
    db.put_kv(f"finalized_to:{D}", iso(300))
    p = late_store.pending(D, now)
    assert p["eta_s"] is None and p["spans"], "the final reader short of it: shown, with no number that would not go down"


def test_processor_pace_leaves_out_the_infer_outage(store, monkeypatch):
    from alldayrec import compute
    span(0, 60)
    monkeypatch.setattr(compute, "REMOTE", type("R", (), {"up": lambda self: True, "down_since": None})())
    async def hold(limit):  # the infer service down the whole span: hold() pushed the deadline on by all of it
        limit.deadline += 0.3
        await anyio.sleep_forever()
    monkeypatch.setattr(late, "hold", hold)
    async def run():
        async def process(s):
            await anyio.sleep(0.3)
            db.conn().execute("UPDATE late_spans SET status='done' WHERE id=?", (s["id"],))
        monkeypatch.setattr(late, "process", process)
        async with anyio.create_task_group() as tg:
            tg.start_soon(late.processor)
            with anyio.fail_after(2):
                while not T().late_pace:
                    await anyio.sleep(0.01)
            tg.cancel_scope.cancel()
    anyio.run(run)
    [(audio_ms, wall)] = T().late_pace
    assert audio_ms == 60_000 and wall < 0.15, wall


def test_bridge_does_not_name_an_old_anonymous_speaker(store):
    with db.tx() as t:
        conv(t, A, 0, 20, ["Existing"])
        conv(t, B, 500, 515)
    late_merge.attach(span(250, 265), [row(250, 265, "S?")], {},
                      {A: {"Existing": E1}, B: {"S1": E1}})
    assert db.resolve_conversation(B) == A
    assert db.conn().execute("SELECT speaker FROM sentences WHERE id='f500'").fetchone()[0].startswith("S")


@pytest.mark.parametrize("claimed", [False, True])
def test_paused_drain_preserves_late_retry_budget(store, monkeypatch, claimed):
    owner = T()
    span(0, 20)
    # Prior outages have used the separate allowance for unplanned stops.
    db.conn().execute("UPDATE late_spans SET tries=2, stops=3")
    queued = []
    monkeypatch.setattr(late.compute, "REMOTE", None)
    monkeypatch.setattr(late_store, "queue_summaries", lambda: queued.append(True))

    async def process(s):
        assert claimed and s["tries"] == 3
        owner.processing_policy = lambda _: False
        await tenant.wait_processing()

    monkeypatch.setattr(late, "process", process)
    if not claimed:
        owner.processing_policy = lambda _: False

    async def run():
        with anyio.fail_after(3):
            async with anyio.create_task_group() as tg:
                tg.start_soon(late.processor)
                while not owner.drain_requested.statistics().tasks_waiting:
                    await anyio.sleep(0.01)
                assert owner.active_batches == int(claimed)
                owner.draining = True
                owner.drain_requested.set()
                await anyio.wait_all_tasks_blocked()
                assert owner.active_batches == 0 and not queued
                assert db.conn().execute("SELECT status, tries FROM late_spans").fetchone()[:] == ("waiting", 2)
                tg.cancel_scope.cancel()
    anyio.run(run)


def test_late_completion_during_drain_does_not_queue_summaries(store, monkeypatch):
    span(0, 20)
    queued = []

    async def process(s):
        db.conn().execute("UPDATE late_spans SET status='done' WHERE id=?", (s["id"],))
        T().draining = True
        T().drain_requested.set()

    monkeypatch.setattr(late, "process", process)
    monkeypatch.setattr(late.compute, "REMOTE", None)
    monkeypatch.setattr(late_store, "queue_summaries", lambda: queued.append(True))

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(late.processor)
            await anyio.wait_all_tasks_blocked()
            assert T().draining and not queued and T().active_batches == 0
            tg.cancel_scope.cancel()
    anyio.run(run)
