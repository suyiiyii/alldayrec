"""Local search aliases must stay out of ASR, prompts, and other tenants."""
import anyio
import pytest
from fastapi import HTTPException, Response

from alldayrec import db, routes_api
from test_db_queries import add


def search(q):
    return [c["id"] for c in anyio.run(lambda: routes_api.search(Response(), q=q))]


def toggle(word, ignored):
    return anyio.run(routes_api.toggle_local_term, {"word": word, "ignored": ignored})


def test_local_seed(tmp_path, monkeypatch):
    t = db.open_db(tmp_path / "test.db")
    add(0, summary={"title": "用 all day rec 吗"})
    add(1, summary={"title": "all day record"})
    add(2, summary={"title": "AllDayRecX"})
    add(3, summary={"todos": [{"All Day Rec": "not a title"}]})
    start, end = add(4, device="a")
    db.conn().executemany("INSERT INTO sentences(id,start,end,text,source) VALUES ('x',?,?,?,?)",
                          [(start, end, "A-B", "b"), (start, end, "AllDayRec 录-音-笔", "a")])
    assert search("AllDayRec") == ["4", "2"]
    assert "local" not in anyio.run(routes_api.terms)
    with pytest.raises(HTTPException):
        toggle("AllDayRec", True)
    monkeypatch.setenv("LOCAL_TERMS_TENANTS", "other, local")
    monkeypatch.setenv("LOCAL_TERMS_SEEDS", '{"local":["录音笔","AB","(bad)"],"other":["Private"]}')
    assert search("AllDayRec") == ["4", "2", "0"]  # literal substring stays, expansion requires token boundaries
    assert search("all-day-rec") == ["4", "0"]
    assert search("录音笔") == ["4"]
    assert search("AB") == []
    assert not db.search("all-day-rec")
    assert not db.hotwords()
    items = toggle("AllDayRec", True)["local"]
    assert [i["word"] for i in items] == ["AllDayRec", "TestFlight", "录音笔", "AB"]
    assert items[0]["ignored"] and search("all-day-rec") == []
    toggle("AllDayRec", False)
    assert search("all-day-rec") == ["4", "0"]
    t.id = "disabled"
    assert search("all-day-rec") == []


def test_recent_days(tmp_path, monkeypatch):
    monkeypatch.setenv("LOCAL_TERMS_TENANTS", "local")
    t = db.open_db(tmp_path / "days.db")
    add(0, summary={"title": "U S B"})
    for i, music in [(1, 0), (2, 0), (2, 0), (3, 1)]:
        d = f"2026-12-0{i}"
        db.conn().execute("INSERT INTO sentences(id,start,end,text,music) VALUES ('x',?,?,'USB 录 音 豆',?)", (d, d, music))
    assert search("USB") == []
    db.conn().execute("UPDATE sentences SET music=0")
    t.local_terms_until = 0
    assert search("USB") == ["0"]
    assert {x["word"]: x["days"] for x in anyio.run(routes_api.terms)["local"] if not x["seed"]} == {"USB": 3, "录音豆": 3}
    assert not db.hotwords()
    db.open_db(tmp_path / "other.db")
    assert all(i["seed"] for i in anyio.run(routes_api.terms)["local"])
