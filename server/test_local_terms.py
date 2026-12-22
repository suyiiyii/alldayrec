"""Local search aliases must stay out of ASR, prompts, and other tenants."""
import anyio
import pytest
from fastapi import HTTPException, Response

from alldayrec import db, routes_api
from test_db_queries import add


def search(q, **kw):
    return [c["id"] for c in anyio.run(lambda: routes_api.search(Response(), q=q, **kw))]


def toggle(word, ignored):
    return anyio.run(routes_api.toggle_local_term, {"word": word, "ignored": ignored})


def test_local_seed(tmp_path, monkeypatch):
    t = db.open_db(tmp_path / "test.db")
    add(0, summary={"title": "用 all day rec 吗"})
    add(1, summary={"title": "all day record"})
    add(2, summary={"title": "AllDayRecX"})
    add(3, summary={"todos": [{"All Day Rec": "not a title"}]})
    start, end = add(4, device="a")
    with db.tx() as c:
        db.insert_sentences(c, [
            {"id": "x", "start": start, "end": end, "text": "A-B", "source": "b"},
            {"id": "x", "start": start, "end": end, "text": "AllDayRec 录-音-笔", "source": "a"},
        ])
    assert set(search("AllDayRec")) == {"4", "2"}
    assert search("AllDayRec", sort="time") == ["4", "2"]
    assert "local" not in anyio.run(routes_api.terms)
    with pytest.raises(HTTPException):
        toggle("AllDayRec", True)
    monkeypatch.setenv("LOCAL_TERMS_TENANTS", "other, local")
    monkeypatch.setenv("LOCAL_TERMS_SEEDS", '{"local":["录音笔","AB","(bad)"],"other":["Private"]}')
    assert set(search("AllDayRec")) == {"4", "2", "0"}  # prefix match stays, expansion requires token boundaries
    assert search("AllDayRec", sort="time") == ["4", "2", "0"]
    assert set(search("all-day-rec")) == {"4", "0"}
    assert search("录音笔") == ["4"]
    assert search("AB") == []
    assert not db.search("all-day-rec")
    assert not db.hotwords()
    items = toggle("AllDayRec", True)["local"]
    assert [i["word"] for i in items] == ["AllDayRec", "TestFlight", "录音笔", "AB"]
    assert items[0]["ignored"] and search("all-day-rec") == []
    toggle("AllDayRec", False)
    assert set(search("all-day-rec")) == {"4", "0"}
    t.id = "disabled"
    assert search("all-day-rec") == []


def test_recent_days(tmp_path, monkeypatch):
    monkeypatch.setenv("LOCAL_TERMS_TENANTS", "local")
    t = db.open_db(tmp_path / "days.db")
    add(0, summary={"title": "U S B"})
    with db.tx() as c:
        for i, music in [(1, 0), (2, 0), (2, 0), (3, 1)]:
            d = f"2026-12-0{i}"
            db.insert_sentences(c, [{"id": "x", "start": d, "end": d, "text": "USB 录 音 豆", "music": music}])
        for date in ["2026-11-01", "2026-11-02", "2026-11-03"]:
            db.insert_sentences(c, [
                {"id": "y", "start": date + "T00:01", "end": date + "T00:02", "text": "Fi"},
                {"id": "y", "start": date + "T00:03", "end": date + "T00:04", "text": "Wi"},
            ])
    assert search("USB") == []
    db.conn().execute("UPDATE sentences SET music=0")
    t.local_terms_until = 0
    assert search("USB") == ["0"]
    assert {x["word"]: x["days"] for x in anyio.run(routes_api.terms)["local"] if not x["seed"]} == {"USB": 3, "录音豆": 3}
    assert not db.hotwords()
    db.open_db(tmp_path / "other.db")
    assert all(i["seed"] for i in anyio.run(routes_api.terms)["local"])


def test_alias_prefilter_keeps_escaped_metadata_and_boundaries(tmp_path, monkeypatch):
    monkeypatch.setenv("LOCAL_TERMS_TENANTS", "local")
    monkeypatch.setenv("LOCAL_TERMS_SEEDS", '{"local":["Kit","录音笔","null"]}')
    db.open_db(tmp_path / "terms.db")
    add(0, summary={"title": "Kit"})
    add(1, summary={"title": "录-音 笔"})
    add(2)
    db.conn().execute("UPDATE summaries SET body = ? WHERE conversation = '1'", (r'{"title":"\u5f55-\u97f3 \u7b14"}',))
    assert search("kit") == ["0"]
    assert search("录音笔") == ["1"]
    assert search("null") == []  # FTS5 indexes real summary text, not missing JSON nulls


def test_alias_search_limits_python_calls(tmp_path, monkeypatch):
    monkeypatch.setenv("LOCAL_TERMS_TENANTS", "local")
    db.open_db(tmp_path / "calls.db")
    start, end = add(0, summary={"title": "Unrelated"})
    with db.tx() as c:
        db.insert_sentences(c, [
            {"id": "x", "start": start, "end": end, "text": "another spelling"}
        ] * 100 + [
            {"id": "x", "start": start, "end": end, "text": "all-day RECorder"},
            {"id": "x", "start": start, "end": end, "text": "all day rec"},
        ])
    c = db.conn()
    calls = []
    from alldayrec import local_terms
    c.create_function("local_match", 2, lambda s, rx: calls.append(s) or local_terms.matches(s, rx))
    # Under FTS5, PR #512 expansion compiles to FTS5 OR with zero Python UDF calls
    assert len(db.search(q="AllDayRec", local=True)) == 1
    assert calls == []
    # During legacy fallback (before FTS backfill finishes), local_match stays pre-filtered to 2 rows
    c.execute("DELETE FROM kv WHERE key = 'fts_version'")
    assert len(db.search(q="AllDayRec", local=True)) == 1
    assert calls == ["all-day RECorder", "all day rec"]
