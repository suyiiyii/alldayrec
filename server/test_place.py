"""Where the recorder probably was (tenant "place"): the reply is checked against what the model was given, the place
goes into the summary with nothing else of it changed, and with the flag off nothing happens. Made-up rows only."""
import anyio
import pytest

from alldayrec import model_client
from alldayrec import core, db, place, profiles, sound_events, summaries, summary, tenant

CID = "c20261020100000"
START = "2026-10-20T10:00:00.000"
TEXTS = [("我", "上高速了，前面收费站"), ("S1", "导航说还有二十公里"), ("S2", "欢迎来到海边乐园"), ("我", "帮我查一下明天的会"), ("S1", "嗯，好。"),
         ("S2", "回家吧回家吧，回到温暖的家"), ("我", "我到家了，记一下")]
MUSIC, DICTATED = 5, 6


def rows():
    return [dict(id=f"r{i}", start=f"2026-10-20T10:00:{i:02}.000", end=f"2026-10-20T10:00:{i:02}.900", speaker=w, text=x, source="mic",
                 music=i == MUSIC, dictation="notes" if i == DICTATED else None) for i, (w, x) in enumerate(TEXTS)]


SPANS = {"media_spans": [{"from": "2026-10-20T10:00:05.000", "to": "2026-10-20T10:00:05.000"}, {"from": "2026-10-20T10:00:02.000", "to": "2026-10-20T10:00:02.000"}],
         "ai_spans": [{"from": "2026-10-20T10:00:03.000", "to": "2026-10-20T10:00:03.000"}]}


def test_checked_keeps_only_what_holds():
    r = rows()
    got = place.checked({"label": "车上", "detail": "高速上", "confidence": "high", "evidence": [
        {"kind": "line", "at": "10:00:00"}, {"kind": "line", "at": "10:00:00"},  # twice: once
        {"kind": "line", "at": "10:00:02"},  # a video's line: no place of the recorder's
        {"kind": "line", "at": "10:00:03"},  # said to an AI
        {"kind": "line", "at": "10:09:99"}, "x",  # no such line, not an object
        {"kind": "line", "at": "10:00:04"},  # 嗯，好。: says nothing of a place
        {"kind": "line", "at": "10:00:05"}, {"kind": "line", "at": "10:00:06"},  # a song's words, a dictation
        {"kind": "sound", "event": "vehicle"}, {"kind": "sound", "event": "music"},  # music: no minutes measured
        {"kind": "sound", "event": "typing"},  # not an event the layer gives
        {"kind": "line", "at": "10:00:01"}]}, r, SPANS, {"covered": 20, "vehicle": 18.4, "speech": 5})
    assert got == {"label": "car", "detail": "高速上", "confidence": "high", "evidence": [
        {"kind": "line", "at": r[0]["start"], "who": "我", "text": "上高速了，前面收费站"},
        {"kind": "sound", "event": "vehicle", "minutes": 18},  # measured, not the model's number
        {"kind": "line", "at": r[1]["start"], "who": "S1", "text": "导航说还有二十公里"}]}, got
    assert place.checked({"label": "车上", "detail": "空", "confidence": "medium", "evidence": [{"kind": "line", "at": "10:00:00"}]},
                         r, SPANS, None)["detail"] == ""  # "空": the model's way of writing none
    # a detail is kept only from a kept sentence: not a name only a video said, not one in no sentence at all
    for detail in ("海边乐园", "温泉酒店", "家"):
        got = place.checked({"label": "其他", "detail": detail, "confidence": "high", "evidence": [
            {"kind": "line", "at": "10:00:00"}, {"kind": "line", "at": "10:00:02"}]}, r, SPANS, None)
        assert got["label"] == "other" and got["detail"] == "" and len(got["evidence"]) == 1, (detail, got)
    # a sensitive place: none shown, whether in the detail (even one no sentence says) or in a cited sentence
    med = [*r, dict(r[0], id="r9", start="2026-10-20T10:00:09.000", text="门诊三楼人好多，等叫号")]
    for res in ({"label": "其他", "detail": "妇产医院", "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]},
                {"label": "其他", "detail": "", "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:09"}]},
                {"label": "其他", "detail": "Church", "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]}):
        assert place.checked(res, med, SPANS, None) == {"label": None}, res
    # by stem: the names the review found shown with a list of whole names
    for text, detail in (("我们到社区卫生服务中心了", "卫生服务中心"), ("到村卫生室了排队", "卫生室"), ("这家中医馆人好多", "中医馆"),
                         ("在病房里陪床呢", "病房"), ("体检中心排队好久", "体检中心"), ("疾控中心打疫苗排队", "疾控中心"),
                         ("我们在教会聚会", "教会")):
        got = place.checked({"label": "其他", "detail": detail, "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]},
                            [dict(r[0], text=text)], {}, None)
        assert got == {"label": None}, (text, got)
        got = place.checked({"label": "其他", "detail": "", "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]},
                            [dict(r[0], text=text)], {}, None)
        assert got == {"label": None}, ("in the sentence alone", text, got)
    # 道观, not 观: 参观 and 观众 are no temple
    for text, detail in (("我们在参观新校区的展厅", "展厅"), ("观众好多，现场挺热闹", "现场")):
        got = place.checked({"label": "其他", "detail": detail, "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]},
                            [dict(r[0], text=text)], {}, None)
        assert got["label"] == "other" and got["detail"] == detail, (text, got)
    assert place.checked({"label": "其他", "detail": "道观", "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]},
                         [dict(r[0], text="山上那个道观挺安静")], {}, None) == {"label": None}
    # one trailing 上/里 at most, and two characters left: 海边 is not 海 of 上海
    sea = [dict(r[0], text="我们在上海呢，挺热的")]
    assert place.checked({"label": "户外", "detail": "海边", "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]},
                         sea, {}, None)["detail"] == ""
    assert "医院" not in place.SYSTEM.split("敏感场所")[0], "no medical place as an example of a detail"
    # a reply of the wrong shape: nothing that holds, no error
    for bad in ({"label": "车上", "confidence": "high", "evidence": 5},
                {"label": "车上", "confidence": "high", "evidence": [{"kind": "line", "at": ["10:00:00"]}, {"kind": "sound", "event": ["vehicle"]}]}):
        assert place.checked(bad, r, SPANS, {"covered": 20, "vehicle": 18}) == {"label": None}
    # unsure, low, an unknown label, or nothing that holds: no place shown
    for res in ({"label": "不确定", "confidence": "low", "evidence": []},
                {"label": "车上", "confidence": "low", "evidence": [{"kind": "line", "at": "10:00:00"}]},
                {"label": "火星", "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]},
                {"label": "户外", "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:02"}]},
                {"label": "车上", "confidence": "high", "evidence": [{"kind": "sound", "event": "vehicle"}]},  # no sound data
                {"label": "车上", "confidence": "high", "evidence": [{"kind": "sound", "event": "vehicle"}], "_ev": True},  # sound alone
                ["not an object"]):
        assert place.checked(res, r, SPANS, {"covered": 20, "vehicle": 18} if isinstance(res, dict) and res.get("_ev") else None) == {"label": None}, res


def test_prompt_marks_media_and_ai_lines(tmp_path):
    db.open_db(tmp_path / "t.db")
    conv = {"start": START, "end": "2026-10-20T10:00:03.900"}
    user = place.prompt(conv, rows(), SPANS, None)[1]["content"]
    assert "[10:00:02] S2（外放）: 欢迎来到海边乐园" in user and "[10:00:03] 我（对AI）: 帮我查一下明天的会" in user
    assert "[10:00:05] S2（外放）: 回家吧" in user and "[10:00:06] 我（口述）: 我到家了" in user
    assert "[10:00:00] 我: 上高速了" in user and "没有可用的环境声音" in user and "2026-10-20（周二）10:00" in user
    assert "（引擎或路噪，车、地铁、飞机都算）（vehicle）18 分钟" in place.sound_block({"covered": 30, "vehicle": 18, "music": 0})


class Model:
    """The summary call, then the place call (and any other call the worker makes after a summary)."""
    def __init__(self):
        self.kinds, self.system = [], []
        self.place = {"label": "车上", "detail": "高速上", "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]}

    async def chat(self, text, *args):
        return {"title": "开车去海边", "summary": "去海边", "todos": [], "media_spans": [{"from": "10:00:02", "to": "10:00:02"}],
                "ai_spans": [{"from": "10:00:03", "to": "10:00:03"}]}, {"model": "m"}

    async def complete(self, messages, timeout=300, kind="summary", **extra):
        self.kinds.append(kind)
        if kind == "place":
            self.system.append(messages[0]["content"])
            return self.place, {"model": "m"}
        return {}, {"model": "m"}


@pytest.fixture
def model(tmp_path, monkeypatch):
    db.open_db(tmp_path / "test.db")
    r = rows()
    with db.tx() as t:
        db.insert_sentences(t, r)
        db.insert_conversation(t, dict(id=CID, start=START, end=r[-1]["end"], participants=["我", "S1", "S2"],
                                       sentences=len(r), speech_s=120, device="mic"))
    monkeypatch.setitem(core.state, "embed", None)
    m = Model()
    monkeypatch.setattr(summary, "chat", m.chat)
    monkeypatch.setattr(model_client, "complete", m.complete)

    async def quiet(msg):
        pass
    monkeypatch.setattr(summaries.ws, "broadcast", quiet)
    return m


def summarize_once():
    async def run():
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tg:
                tg.start_soon(summaries.summarize_loop)
                core.queue_summary(db.conversation(CID))
                while (db.summary(CID) or {}).get("status") != "done":
                    await anyio.sleep(0.01)
                await anyio.wait_all_tasks_blocked()
                tg.cancel_scope.cancel()
    anyio.run(run)


def test_off_no_call_and_no_field(model):
    assert tenant.T().place is False
    summarize_once()
    s = db.summary(CID)
    assert "place" not in s and "place" not in model.kinds and s["title"] == "开车去海边"


def test_on_adds_only_place(model):
    tenant.T().place = True
    summarize_once()
    s = db.summary(CID)
    assert model.kinds.count("place") == 1
    assert s["place"]["label"] == "car" and s["place"]["evidence"][0]["text"] == "上高速了，前面收费站", s["place"]
    assert s["place"]["prompt_version"] == place.PROMPT_VERSION and s["place"]["model"] == "m"
    # the rest of the summary is the one the summary call wrote; a v2 profile's hash of it is the same as without a place
    without = {k: v for k, v in s.items() if k != "place"}
    r = core.conversation_rows(db.conversation(CID))
    assert profiles.sha(r, s) == profiles.sha(r, without) and profiles.looked(s)
    assert s["media_spans"] == [{"from": r[2]["start"], "to": r[2]["start"]}]
    # once it has one, a later pass makes no call; a summary without a model call (too short) gets none
    assert anyio.run(place.place, db.conversation(CID)) is None and model.kinds.count("place") == 1


def test_not_kept_on_a_replaced_summary(model):
    tenant.T().place = True
    db.put_summary({"conversation": CID, "status": "done", "model": "m", "title": "a", "created_at": "2026-10-20T11:00:00"})
    made_from = db.summary(CID)
    db.put_summary({**made_from, "title": "b", "created_at": "2026-10-20T11:05:00"})  # a redo meanwhile
    assert place.keep(CID, made_from, {"label": None}) is False and "place" not in db.summary(CID)
    assert place.keep(CID, db.summary(CID), {"label": None}) is True and db.summary(CID)["title"] == "b"
    # pending again with its created_at (a split, late audio: split.py, late_merge.py): the old rows' place not kept
    db.put_summary({k: v for k, v in db.summary(CID).items() if k != "place"} | {"status": "pending"})
    made_from = {**db.summary(CID), "status": "done"}
    assert place.keep(CID, made_from, {"label": "car"}) is False and "place" not in db.summary(CID)


def test_events_from_the_sound_layer(monkeypatch):
    asked = []

    def tags(c):
        asked.append(c)
        return {"covered": 30, "events": [{"event": "vehicle", "minutes": 18, "conf": 0.8}, {"event": "music", "minutes": 6, "conf": 0.5, "wrong": 7}]}
    monkeypatch.setattr(sound_events, "tags", tags)
    conv = {"device": "mic", "start": START, "end": "2026-10-20T10:00:03.900"}
    assert place.events_of(conv) == {"covered": 30, "vehicle": 18}, "the page's tags, not music the owner said 不对 of"
    assert asked == [conv]
    monkeypatch.setattr(sound_events, "tags", lambda c: None)  # off, no scores or no tag
    assert place.events_of(conv) is None


CLINIC = [("我们到社区卫生服务中心了", "社区卫生服务中心"), ("我们在教会聚会", "教会")]


def test_sensitive_off_as_before(model):
    """place_sensitive off (the default): the v2 prompt with its ban, and a sensitive place blanked, as before it existed."""
    assert tenant.T().place_sensitive is False
    assert place.OPEN != place.SYSTEM and "敏感场所" in place.SYSTEM and "敏感场所" not in place.OPEN
    assert place.OPEN == place.SYSTEM.replace(next(x for x in place.SYSTEM.split("\n") if x.startswith("- 敏感场所")) + "\n", "")
    tenant.T().place = True
    model.place = {"label": "其他", "detail": "高速", "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]}
    summarize_once()
    assert model.system == [place.SYSTEM + "\n" + summary.lang_line()]
    assert db.summary(CID)["place"]["prompt_version"] == place.PROMPT_VERSION == 2
    r = rows()
    for text, detail in CLINIC:
        res = {"label": "其他", "detail": detail, "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]}
        assert place.checked(res, [dict(r[0], text=text)], {}, None) == {"label": None}


def test_sensitive_on_shows_them(model):
    tenant.T().place = tenant.T().place_sensitive = True
    model.place = {"label": "其他", "detail": "教会", "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]}
    with db.tx() as t:  # the first sentence names the church
        t.execute("UPDATE sentences SET text = '我们在教会聚会' WHERE start = ?", (rows()[0]["start"],))
    summarize_once()
    p = db.summary(CID)["place"]
    assert model.system == [place.OPEN + "\n" + summary.lang_line()]
    assert (p["label"], p["detail"], p["prompt_version"]) == ("other", "教会", place.OPEN_VERSION), p
    r = rows()
    for text, detail in CLINIC:
        res = {"label": "其他", "detail": detail, "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]}
        got = place.checked(res, [dict(r[0], text=text)], {}, None, open_=True)
        assert got["label"] == "other" and got["detail"] == detail and got["evidence"][0]["text"] == text, got


def test_sensitive_on_still_needs_a_sentence():
    """Open, every other rule holds: no sentence said to people (a video's, a song's, a dictation, to an AI, none, a
    sound alone): no place; a detail no kept sentence says: none."""
    r = [*rows(), dict(rows()[0], id="r9", start="2026-10-20T10:00:09.000", text="我们到社区卫生服务中心了")]
    spans = {"media_spans": [*SPANS["media_spans"], {"from": r[-1]["start"], "to": r[-1]["start"]}], "ai_spans": SPANS["ai_spans"]}
    for at in ("10:00:09", "10:00:03", "10:00:05", "10:00:06", "10:09:99"):
        res = {"label": "其他", "detail": "社区卫生服务中心", "confidence": "high", "evidence": [{"kind": "line", "at": at}]}
        assert place.checked(res, r, spans, None, open_=True) == {"label": None}, at
    assert place.checked({"label": "其他", "detail": "医院", "confidence": "high", "evidence": [{"kind": "sound", "event": "vehicle"}]},
                         r, spans, {"covered": 20, "vehicle": 18}, open_=True) == {"label": None}
    got = place.checked({"label": "其他", "detail": "妇产医院", "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]},
                        r, spans, None, open_=True)
    assert got["label"] == "other" and got["detail"] == "", got


def test_redo_only_the_blanked(model):
    """--redo-sensitive: an empty v2 place with a sensitive stem in a sentence said to people, and nothing else."""
    tenant.T().place = True
    with db.tx() as t:
        t.execute("UPDATE sentences SET text = '我们到社区卫生服务中心了' WHERE start = ?", (rows()[0]["start"],))
    conv = db.conversation(CID)
    base = {"conversation": CID, "status": "done", "model": "m", "title": "a", "created_at": "2026-10-20T11:00:00"}
    empty = {"label": None, "prompt_version": 2, "model": "m", "at": "2026-10-20T11:01:00"}
    assert place.blanked(conv, {**base, "place": empty})
    for s in ({**base, "place": {**empty, "prompt_version": 3}},  # asked open already
              {**base, "place": {**empty, "label": "other"}},  # a place shown
              base,  # none yet: the plain backfill's
              {**base, "status": "pending", "place": empty},
              {**base, "place": empty, "media_spans": [{"from": rows()[0]["start"], "to": rows()[0]["start"]}]}):  # a video said it
        assert not place.blanked(conv, s), s
    db.put_summary({**base, "place": empty})
    assert anyio.run(place.place, conv) is None, "not due: it has a place"
    tenant.T().place_sensitive = True
    model.place = {"label": "其他", "detail": "社区卫生服务中心", "confidence": "high", "evidence": [{"kind": "line", "at": "10:00:00"}]}
    p = anyio.run(place.place, conv, True)
    assert p["detail"] == "社区卫生服务中心" and p["prompt_version"] == 3 and db.summary(CID)["place"] == p and db.summary(CID)["title"] == "a"
    assert anyio.run(place.place, conv, True) is None and len(model.system) == 1, "v3 now: never again"


def pilot():
    team = tenant.T()
    team.place = team.place_async = True
    return team


def progress():
    return dict(db.conn().execute("SELECT * FROM place_progress WHERE conversation=?", (CID,)).fetchone())


def test_pilot_isolates_subscribers_and_never_republishes_patch(model, monkeypatch):
    from alldayrec import place_jobs
    team = pilot()
    events, pushes, updates = [], [], []

    def broken(event):
        raise ValueError("unrelated subscriber")

    def count(event):
        assert not db.conn().in_transaction
        events.append(event)

    async def push(*args):
        pushes.append(CID)

    async def broadcast(message):
        if message["type"] == "summary":
            updates.append(message)

    monkeypatch.setattr(summaries.push_dispatch, "emit_for_summary", push)
    monkeypatch.setattr(summaries.ws, "broadcast", broadcast)
    team.summary_committed.connect(broken)
    team.summary_committed.connect(count)

    async def scenario():
        with place_jobs.subscribe() as run:
            async with anyio.create_task_group() as tg:
                tg.start_soon(run)
                tg.start_soon(summaries.summarize_loop)
                core.queue_summary(db.conversation(CID))
                await anyio.wait_all_tasks_blocked()
                assert len(events) == 1 and events[0].sequence == 1
                for receiver in team.summary_committed.receivers_for(events[0]):
                    if receiver not in (broken, count):
                        receiver(events[0])
                        receiver(events[0])
                await anyio.wait_all_tasks_blocked()
                tg.cancel_scope.cancel()
        assert len(team.summary_committed.receivers) == 2
    anyio.run(scenario)
    assert model.kinds.count("place") == len(events) == len(pushes) == 1
    assert progress()["status"] == "done"
    assert len(updates) == 2 and "place" not in updates[0] and updates[1]["place"]["label"] == "car"
    assert db.summary(CID)["place"]["label"] == "car"


def test_lost_wakeup_restart_and_empty_result(model):
    from alldayrec import place_jobs
    pilot()
    with place_jobs.subscribe():
        pass  # launch no worker; deliberately lose the notification
    summarize_once()
    assert "place" not in model.kinds
    db.open_db(tenant.T().db)
    pilot()
    model.place = {"label": None}
    with place_jobs.subscribe():
        place_jobs.collect()
        assert progress()["status"] == "pending"
    db.open_db(tenant.T().db)
    pilot()
    with place_jobs.subscribe():
        assert anyio.run(place_jobs.process_one)
        assert not anyio.run(place_jobs.process_one)
    assert model.kinds.count("place") == 1
    assert db.summary(CID)["place"]["label"] is None
    assert progress()["status"] == "done"


@pytest.mark.parametrize("change", ["newer", "disabled", "revoked", "unmounted", "revised"])
def test_place_rechecks_input_and_permission_after_inference(model, monkeypatch, change):
    from alldayrec import place_jobs
    team = pilot()
    with place_jobs.subscribe():
        summarize_once()
        place_jobs.collect()
        async def change_during_call(*args):
            if change == "newer":
                core.queue_summary(db.conversation(CID), keep=True)
            elif change == "disabled":
                team.place = False
            elif change == "revoked":
                team.processing_policy = lambda _: False
            elif change == "unmounted":
                team.closed = True
            else:
                db.put_kv(f"conversation_revision:{CID}", 1)
            return {"label": "late"}
        monkeypatch.setattr(place, "infer", change_during_call)
        assert anyio.run(place_jobs.process_one)
        assert "place" not in db.summary(CID)


def test_no_historical_backfill_and_tenant_isolation(model, tmp_path):
    from alldayrec import place_jobs
    summarize_once()
    team = pilot()
    with place_jobs.subscribe():
        place_jobs.collect()
        assert not anyio.run(place_jobs.process_one)
        summarize_once()
        place_jobs.collect()
        other = db.open_db(tmp_path / "other.db")
        try:
            pilot()
            with place_jobs.subscribe():
                assert not anyio.run(place_jobs.process_one)
                assert not db.conn().execute("SELECT * FROM place_progress").fetchall()
        finally:
            tenant.enter(team)
        assert anyio.run(place_jobs.process_one)
        assert model.kinds.count("place") == 1
    assert not other.summary_committed.receivers and not team.summary_committed.receivers


def test_pilot_retries_are_bounded_and_do_not_repeat_summary(model, monkeypatch):
    from alldayrec import place_jobs
    pilot()
    with place_jobs.subscribe():
        summarize_once()
        place_jobs.collect()
        async def fail(*args):
            raise TimeoutError("not stored")
        monkeypatch.setattr(place, "infer", fail)
        for attempt in range(1, len(place_jobs.RETRIES) + 2):
            db.conn().execute("UPDATE place_progress SET next_at=0")
            assert anyio.run(place_jobs.process_one)
            assert not anyio.run(place_jobs.process_one)
            assert progress()["tries"] == attempt
        assert progress()["status"] == "failed" and progress()["error"] == "TimeoutError"
        assert db.summary(CID)["status"] == "done" and db.kv("summary_commit_seq") == 1


def test_two_consumers_share_one_place_call(model, monkeypatch):
    from alldayrec import place_jobs
    pilot()
    with place_jobs.subscribe() as first, place_jobs.subscribe() as second:
        summarize_once()
        calls = []
        async def stall(*args):
            calls.append(CID)
            await anyio.sleep_forever()
        monkeypatch.setattr(place, "infer", stall)

        async def run():
            async with anyio.create_task_group() as tg:
                tg.start_soon(first)
                tg.start_soon(second)
                await anyio.wait_all_tasks_blocked()
                assert calls == [CID]
                tg.cancel_scope.cancel()
        anyio.run(run)
    assert progress()["status"] == "pending"


def test_place_bad_request_terminal(model, monkeypatch):
    from urllib.error import HTTPError
    from alldayrec import place_jobs
    pilot()
    with place_jobs.subscribe():
        summarize_once()
        place_jobs.collect()
        async def bad_request(*args):
            raise HTTPError("local", 400, "invalid", {}, None)
        monkeypatch.setattr(place, "infer", bad_request)
        assert anyio.run(place_jobs.process_one)
        assert progress()["status"] == "failed" and progress()["tries"] == 1


@pytest.mark.parametrize("setting", ["off", "standard"])
def test_remount_with_new_policy_retires_inflight_work(model, monkeypatch, setting):
    from alldayrec import place_jobs
    team = pilot()
    team.place_sensitive = True
    with place_jobs.subscribe():
        summarize_once()
        place_jobs.collect()
        async def remount(*args):
            replacement = tenant.Tenant("local", "", team.data, team.recordings, db=team.db,
                                        place=setting == "standard", place_async=True)
            def mount():
                with place_jobs.subscribe():
                    pass
            tenant.call(replacement, mount)
            return {"label": "obsolete"}
        monkeypatch.setattr(place, "infer", remount)
        assert anyio.run(place_jobs.process_one)
        assert progress()["status"] == "disabled"
        assert not place_jobs.enabled()
        assert "place" not in db.summary(CID)


def test_place_does_not_hold_a_summary_worker(model, monkeypatch):
    from alldayrec import place_jobs
    pilot()
    entered = anyio.Event()
    release = anyio.Event()
    started = []

    async def block(*args):
        started.append(len(started))
        entered.set()
        await release.wait()
        return {"label": str(started[-1])}

    monkeypatch.setattr(place, "infer", block)

    async def scenario():
        with anyio.fail_after(5), place_jobs.subscribe() as run:
            async with anyio.create_task_group() as tg:
                tg.start_soon(run)
                tg.start_soon(summaries.summarize_loop)
                core.queue_summary(db.conversation(CID))
                await entered.wait()
                core.queue_summary(db.conversation(CID), keep=True)
                await anyio.wait_all_tasks_blocked()
                assert db.kv("summary_commit_seq") == 2 and started == [0]
                release.set()
                await anyio.wait_all_tasks_blocked()
                assert started == [0, 1] and progress()["sequence"] == 2
                assert db.summary(CID)["place"] == {"label": "1"}
                tg.cancel_scope.cancel()
    anyio.run(scenario)


def test_pilot_real_tenant_lifecycle_and_http(model, monkeypatch):
    """Real ASGI routes and tenant workers, with only synthetic data and model replies."""
    import httpx2
    from alldayrec import server
    team = pilot()
    monkeypatch.setattr(core, "TENANTS", [])
    monkeypatch.setattr(server, "RECAP_AT", None)
    monkeypatch.setattr(summaries, "SUMMARY_WORKERS", 1)
    entered, release = anyio.Event(), anyio.Event()
    original = place.infer

    async def slow(*args):
        entered.set()
        await release.wait()
        return await original(*args)

    monkeypatch.setattr(place, "infer", slow)
    endpoint = f"/api/conversation/{CID}"

    async def run():
        with anyio.fail_after(8):
            async with server.lifespan(server.app):
                await server.register_tenant(team)
                async with httpx2.AsyncClient(transport=httpx2.ASGITransport(app=server.app),
                                              base_url="http://127.0.0.1") as client:
                    await entered.wait()
                    early = (await client.get(endpoint)).json()["summary"]
                    assert early["status"] == "done" and "place" not in early
                    release.set()
                    while "place" not in (late := (await client.get(endpoint)).json()["summary"]):
                        await anyio.sleep(0.01)
                    assert late.pop("place")["label"] == "car" and late == early
                await server.unregister_tenant(team.id)
                assert not team.summary_committed.receivers
    anyio.run(run)
    assert model.kinds.count("place") == 1


def test_manual_redo_failure_preserves_unprocessed_place(model, monkeypatch):
    from alldayrec import place_jobs
    team = pilot()
    with place_jobs.subscribe():
        summarize_once()
        place_jobs.collect()
        core.queue_summary(db.conversation(CID), keep=True)
        assert anyio.run(place_jobs.process_one)
        assert progress()["status"] == "pending" and not progress()["tries"]

        async def fail(*args):
            raise ValueError("bad response")
        async def no_wait(delay):
            pass
        async def run():
            async with anyio.create_task_group() as tg:
                tg.start_soon(summaries.summarize_loop)
                await anyio.wait_all_tasks_blocked()
                tg.cancel_scope.cancel()
        with monkeypatch.context() as patch:
            patch.setattr(summaries, "summarize", fail)
            patch.setattr(anyio, "sleep", no_wait)
            anyio.run(run)
        assert db.summary(CID)["error"].startswith("[resummarize_failed]")
        assert db.kv("summary_commit_seq") == 1 and team.place
        db.conn().execute("UPDATE place_progress SET next_at=0")
        assert anyio.run(place_jobs.process_one)
        assert progress()["status"] == "done" and model.kinds.count("place") == 1


def test_legacy_inline_result_rejected_on_same_second_redo(model, monkeypatch):
    from alldayrec import summary_versions
    summarize_once()
    team = tenant.T()
    team.place = True
    body = db.summary(CID)

    async def replace(*args):
        with db.tx() as t:
            summary_versions.request(t, CID, "manual")
            db.put_summary({**body, "title": "Replacement"}, t)
            summary_versions.finish(t, db.conversation(CID), None, success=True)
        return {"label": "car"}
    monkeypatch.setattr(place, "infer", replace)
    assert anyio.run(place.place, db.conversation(CID)) is None
    assert db.summary(CID)["title"] == "Replacement" and "place" not in db.summary(CID)


@pytest.mark.parametrize("downgrade", ["off", "standard", "async"])
def test_old_inline_worker_cannot_save_after_remount(model, monkeypatch, downgrade):
    from alldayrec import place_jobs
    summarize_once()
    team = tenant.T()
    team.place = team.place_sensitive = True

    async def replace(*args):
        other = tenant.Tenant("local", "", team.data, team.recordings, db=team.db,
                              place=downgrade != "off", place_async=downgrade == "async")
        def mount():
            with place_jobs.subscribe():
                pass
        tenant.call(other, mount)
        return {"label": "old"}
    monkeypatch.setattr(place, "infer", replace)
    with place_jobs.subscribe():
        assert anyio.run(place.place, db.conversation(CID)) is None
    assert "place" not in db.summary(CID)


def test_summary_order_at_slow_socket(tmp_path):
    from alldayrec import ws
    team = db.open_db(tmp_path / "slow.db")
    entered, release = anyio.Event(), anyio.Event()
    class Client:
        def __init__(self):
            self.seen = []
        async def send_json(self, msg):
            if "place" not in msg:
                entered.set()
                await release.wait()
            self.seen.append("place" in msg)
    clients = [Client(), Client()]
    team.clients.update(clients)
    async def run():
        body = {"type": "summary", "conversation": CID}
        with anyio.fail_after(4):
            async with anyio.create_task_group() as tg:
                tg.start_soon(ws.broadcast, body)
                await entered.wait()
                tg.start_soon(ws.broadcast, {**body, "place": {"label": "car"}})
                await anyio.wait_all_tasks_blocked()
                assert not any(c.seen for c in clients)
                release.set()
    anyio.run(run)
    assert all(c.seen == [False, True] for c in clients) and not team.summary_sends


def test_transport_admission_rechecked_at_retry(model, monkeypatch):
    import urllib.error
    team = pilot()
    team.chat_options = tenant.ChatOptions(endpoints=("http://127.0.0.1",), attempts=2)
    for key in ("LLM_MODEL", "LLM_API_KEY", "LLM_BASE_URL"):
        monkeypatch.setenv(key, "http://127.0.0.1" if key.endswith("URL") else "test")
    hits = []
    async def submit(*a, **kw):
        hits.append(1)
        team.place = False
        raise urllib.error.URLError("retry")
    monkeypatch.setattr(model_client.net, "request", submit)
    with model_client.while_current(place.policy_current), pytest.raises(model_client.Superseded):
        anyio.run(model_client.call, [])
    assert len(hits) == 1


def test_paused_consumer_releases_on_remount_without_resume(model):
    from alldayrec import place_jobs
    team = pilot()
    team.processing_policy = lambda _: False
    replacement = tenant.Tenant("local", "", team.data, team.recordings, db=team.db)

    async def run():
        def disable():
            with place_jobs.subscribe():
                pass
        with place_jobs.subscribe() as consume:
            with anyio.fail_after(5):
                async with anyio.create_task_group() as tg:
                    tg.start_soon(consume)
                    await anyio.wait_all_tasks_blocked()
                    tenant.call(replacement, disable)
                    assert not place_jobs.enabled()
        assert not team.summary_committed.receivers
        with model_client.while_current(place_jobs.enabled), pytest.raises(model_client.Superseded):
            await model_client.call([])
    anyio.run(run)
