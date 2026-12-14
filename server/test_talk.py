"""The device's conversation in the upload answers of a phone that shows it on its lock screen (`glance`, SU-776):
the one going on now with the live analysis' newest topic, the one that closed for half an hour, and nothing otherwise;
`glance` keeps the live analysis going for the lock screen."""
import datetime as dt
import json
import time

from starlette.testclient import TestClient

from alldayrec import audio
from alldayrec import core
from alldayrec import db
from alldayrec import pipeline_state
from alldayrec import server


def test_talk(tmp_path, monkeypatch):
    t = db.open_db(tmp_path / "live.db")  # one tenant without a token: no auth
    monkeypatch.setattr(core, "TENANTS", [t])
    monkeypatch.setattr(audio, "save_file", lambda *a: 2.0)
    c = TestClient(server.app)
    up = lambda glance="true": c.post("/api/chunks", params={"device": "bean", "start": 1_000, "glance": glance}, content=b"x",
                                      headers={"content-type": "audio/ogg"}).json()

    assert "talk" not in up(glance="false") and t.glance_until == 0, "a phone that does not show it: not asked"
    assert "talk" not in up(), "no conversation: nothing"
    assert t.glance_until > time.time()

    now = dt.datetime.now()
    iso = lambda d: d.isoformat(timespec="milliseconds")
    st = t.devices["bean"] = pipeline_state.PipelineState()
    st.conversation = {"start": iso(now - dt.timedelta(minutes=5)), "end": iso(now), "sentences": 9, "speech_s": 130, "people": 2,
                       "device": "bean"}
    assert "talk" not in up(), "no audio of now: the conversation a backlog's final layer is on"
    st.edge_end = now
    assert up()["talk"] == {"state": "going", "start": st.conversation["start"], "speech_s": 130, "people": 2, "topic": None}
    st.live = {"start": st.conversation["start"], "upto": iso(now), "topics": [{"title": "周五上线"}, {"title": "排期"}]}
    assert up()["talk"]["topic"] == "排期", "the newest topic"
    st.live = {"start": iso(now - dt.timedelta(hours=2)), "upto": iso(now - dt.timedelta(hours=1)), "topics": [{"title": "旧的"}]}
    assert up()["talk"]["topic"] is None, "an analysis of an earlier conversation"

    st.conversation = None
    conn = db.conn()
    db.insert_conversation(conn, {"id": "c1", "start": iso(now - dt.timedelta(minutes=20)), "end": iso(now - dt.timedelta(minutes=10)),
                                  "participants": ["我", "老王"], "speech_s": 300, "sentences": 20, "device": "bean"})
    db.insert_conversation(conn, {"id": "c0", "start": iso(now - dt.timedelta(hours=3)), "end": iso(now - dt.timedelta(hours=2)),
                                  "participants": [], "speech_s": 60, "sentences": 3, "device": "bean"})
    db.insert_conversation(conn, {"id": "c2", "start": iso(now - dt.timedelta(minutes=5)), "end": iso(now - dt.timedelta(minutes=4)),
                                  "participants": [], "speech_s": 60, "sentences": 3, "device": "other"})
    conn.commit()
    end = iso(now - dt.timedelta(minutes=10))
    assert up()["talk"] == {"state": "done", "end": end, "summarized": False, "todos": 0}, "no summary yet"
    db.put_summary({"conversation": "c1", "status": "done", "todos": [{"owner": "老王", "text": "写文档"}, {"owner": "我", "text": "订会议室"}]})
    conn.commit()
    assert up()["talk"] == {"state": "done", "end": end, "summarized": True, "todos": 2}

    conn.execute("UPDATE conversations SET end = ? WHERE id = 'c1'", (iso(now - dt.timedelta(minutes=31)),))
    conn.commit()
    assert "talk" not in up(), "closed over half an hour ago"
    assert json.loads(conn.execute("SELECT body FROM summaries WHERE conversation = 'c1'").fetchone()[0])["status"] == "done"
