"""Backfill: date bounds, version resume, failure counts, sequential timeout stop and 429 backoff."""
import datetime as dt
import io
import urllib.error

import pytest

from alldayrec import resummarize as r


def conv(id="a", version=10, mark="done"):
    return {"id": id, "start": "2026-10-26T10:00:00", "state": "closed", "speech_s": 120,
            "summary": {"status": "done", "prompt_version": version, "todos": [{"text": "send", "mark": mark}]}}


def test_backfill_resume_counts_and_backoff(monkeypatch):
    state = {"a": conv(), "b": conv("b"), "current": conv("current", r.PROMPT_VERSION)}
    days, posted, sleeps = [], [], []
    fail = False

    def api(method, path, **params):
        nonlocal fail
        if path == "/api/conversations":
            days.append(params["date"])
            return list(state.values()) if len(days) == 1 else []
        if path == "/api/calls":
            return {"calls": [{"kind": "summary", "n": 2, "failed": {"429": 1} if fail else {}}]}
        id = path.split("/")[3]
        if method == "POST":
            posted.append(id)
            fail = True
            if id == "a":
                state[id] = conv(id, r.PROMPT_VERSION)
            else:
                state[id]["summary"]["error"] = "[resummarize_failed] unsafe marks"
            return {"status": "pending"}
        return state[id]

    monkeypatch.setenv("LIVE_RECORD_URL", "http://localhost")
    monkeypatch.setenv("LIVE_RECORD_TOKEN", "test")
    monkeypatch.setattr(r, "client", lambda *args: api)
    monkeypatch.setattr(r.time, "sleep", sleeps.append)
    got = r.main(["--days", "2", "--delay", "5"])
    today = dt.date.today()
    assert days == [(today - dt.timedelta(days=1)).isoformat(), today.isoformat()]
    assert posted == ["a", "b"] and sleeps == [3, 10, 3]
    assert (got["redone"], got["failed"], got["todos"], got["marked"]) == (1, 1, [2, 2], [2, 2])
    posted.clear(); days.clear()
    assert r.main(["--days", "1", "--dry-run"])["todo"] == 1
    assert posted == [], "dry run and current-version resume do not queue anything"


def test_timeout_stops_before_next_post(monkeypatch):
    posted = []
    def api(method, path, **params):
        if path == "/api/conversations":
            return [conv(), conv("b")]
        if path == "/api/calls":
            return {"calls": []}
        if method == "POST":
            posted.append(path)
        return conv()
    monkeypatch.setenv("LIVE_RECORD_URL", "http://localhost")
    monkeypatch.setenv("LIVE_RECORD_TOKEN", "test")
    monkeypatch.setattr(r, "client", lambda *args: api)
    ticks = iter([0, 0, 0, 2, 2, 2])
    monkeypatch.setattr(r.time, "monotonic", lambda: next(ticks, 2))
    got = r.main(["--days", "1", "--timeout", "1"])
    assert got["failed"] == 1 and len(posted) == 1


def test_http_429_retry(monkeypatch):
    count, sleeps = [], []
    def open(req, timeout):
        count.append(1)
        if len(count) < 3:
            raise urllib.error.HTTPError(req.full_url, 429, "limited", {"Retry-After": "7"}, None)
        return io.BytesIO(b'{"ok": true}')
    monkeypatch.setattr(r.urllib.request, "urlopen", open)
    monkeypatch.setattr(r.time, "sleep", sleeps.append)
    assert r.client("http://localhost", "test", 5, 20)("POST", "/summarize") == {"ok": True}
    assert sleeps == [7, 10]


def test_failed_retry_waits_for_this_attempt_before_next_post(tmp_path, monkeypatch):
    import anyio
    from alldayrec import db, summaries
    from alldayrec import routes_api
    db.open_db(tmp_path / "t.db")
    for id in ("a", "b"):
        with db.tx() as c:
            db.insert_conversation(c, {"id": id, "start": "2026-10-26T10:00:00.000", "end": "2026-10-26T10:03:00.000",
                                       "participants": ["我"], "sentences": 1, "speech_s": 120})
            db.put_summary({"conversation": id, "status": "failed", "error": "old failure"}, c)
    posted, polls, finished = [], [], []
    gate = anyio.Event()
    async def fake(c, tags):
        if c["id"] == "a":
            await gate.wait()
        finished.append(c["id"])
        return {"conversation": c["id"], "status": "done", "prompt_version": r.PROMPT_VERSION, "title": "t", "todos": []}
    def api(method, path, **params):
        if path == "/api/conversations":
            return sorted(db.conversations(), key=lambda c: c["id"])
        if path == "/api/calls":
            return {"calls": []}
        id = path.split("/")[3]
        if method == "POST":
            if posted:
                assert posted[-1] in finished, "the previous model call must finish before the next POST"
            posted.append(id)
            out = anyio.from_thread.run(routes_api.resummarize, id)
            if id == "a":
                assert db.summary(id)["status"] == "pending", "an old failure is not this attempt's outcome"
            return out
        out = anyio.from_thread.run(routes_api.conversation, id)
        if id == "a" and posted and out["summary"]["status"] == "pending":
            polls.append(out["summary"]["status"])
            if len(polls) == 3:
                anyio.from_thread.run_sync(gate.set)
        return out
    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(summaries.summarize_loop)
            with anyio.fail_after(3):
                result = await anyio.to_thread.run_sync(lambda: r.main(["--days", "1", "--delay", "0"]))
            tg.cancel_scope.cancel()
        return result
    monkeypatch.setattr(summaries, "summarize", fake)
    monkeypatch.setattr(r, "client", lambda *args: api)
    monkeypatch.setattr(r.time, "sleep", lambda _: None)
    monkeypatch.setenv("LIVE_RECORD_URL", "http://localhost")
    monkeypatch.setenv("LIVE_RECORD_TOKEN", "test")
    result = anyio.run(run)
    assert result["redone"] == 2 and result["failed"] == 0 and polls[:3] == ["pending"] * 3


def test_new_versions_leave_the_old_media_prompt_outdated(monkeypatch):
    """Old media_view summaries at 19 are redone by both new prompts; polling accepts a higher version than asked."""
    assert (r.PROMPT_VERSION, r.MEDIA_VERSION) == (24, 25)
    for old_version in (22, 23):
        assert r.due(conv("old", old_version)) is None
    old_media = conv("old", 19)
    assert r.due(old_media) is None and r.due(old_media, r.MEDIA_VERSION) is None
    assert r.due(conv("default", r.PROMPT_VERSION)) == "current"
    assert r.due(conv("media", r.MEDIA_VERSION)) == "current", "a newer media summary is current for the default prompt too"
    polls = []

    def api(method, path, **params):
        if path == "/api/calls":
            return {"calls": []}
        if method == "POST":
            return {"status": "pending"}
        polls.append(path)
        return conv("old", r.MEDIA_VERSION)

    monkeypatch.setattr(r.time, "sleep", lambda s: None)
    got, hit429 = r.redo(api, old_media, 1.0, version=r.PROMPT_VERSION)
    assert got and got["summary"]["prompt_version"] == r.MEDIA_VERSION and not hit429
    assert polls == ["/api/conversation/old"]


def test_version_flag_redoes_summaries_below_it(monkeypatch):
    """A media_view tenant's backfill (--version MEDIA_VERSION): its previous summaries are not current, and a redo waits for it."""
    state = {"old": conv("old", r.PROMPT_VERSION), "new": conv("new", r.MEDIA_VERSION)}
    posted = []

    def api(method, path, **params):
        if path == "/api/conversations":
            return list(state.values())
        if path == "/api/calls":
            return {"calls": []}
        id = path.split("/")[3]
        if method == "POST":
            posted.append(id)
            state[id] = conv(id, r.MEDIA_VERSION)
            return {"status": "pending"}
        return {**state[id], "media_view": on}

    on = True
    monkeypatch.setenv("LIVE_RECORD_URL", "http://localhost")
    monkeypatch.setenv("LIVE_RECORD_TOKEN", "test")
    monkeypatch.setattr(r, "client", lambda *args: api)
    monkeypatch.setattr(r.time, "sleep", lambda s: None)
    assert r.main(["--days", "1", "--dry-run"])["todo"] == 0, "the default version is current without the flag"
    on = False
    with pytest.raises(SystemExit):  # a tenant with media_view off would write the default version again and wait for MEDIA_VERSION
        r.main(["--days", "1", "--version", str(r.MEDIA_VERSION)])
    with pytest.raises(SystemExit):
        r.main(["--days", "1", "--version", str(r.MEDIA_VERSION + 1)])
    assert posted == []
    on = True
    got = r.main(["--days", "1", "--version", str(r.MEDIA_VERSION)])
    assert posted == ["old"] and got["redone"] == 1, (posted, got)


def test_calls_includes_todo_gate():
    """resummarize.calls() includes todo_gate and curate kinds in the model calls ledger alongside other LLM kinds."""
    api = lambda method, path, **params: {
        "calls": [
            {"kind": "summary", "n": 2, "failed": {}},
            {"kind": "todo_gate", "n": 1, "failed": {"429": 1}},
            {"kind": "curate", "n": 3, "failed": {}},
            {"kind": "curate_sentinel", "n": 1, "failed": {}},
            {"kind": "final", "n": 9, "failed": {}},
        ]
    }
    got = r.calls(api, "2026-12-25T00:00:00")
    assert got == {
        "summary": {"n": 2, "failed": {}},
        "todo_gate": {"n": 1, "failed": {"429": 1}},
        "curate": {"n": 3, "failed": {}},
        "curate_sentinel": {"n": 1, "failed": {}},
    }
