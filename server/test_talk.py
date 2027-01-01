"""The device's conversation in the upload answers of a phone that shows it on its lock screen and notification
(`glance`, SU-776 / SU-1772): ongoing conversation with live AI summary and server-rendered display text,
recently closed conversation (generating summary -> finalized summary for 30 min), backlog guard, and
GLANCE_EVERY_S=0 disable switch."""
import datetime as dt
import json
import time

import anyio
from starlette.testclient import TestClient

from alldayrec import audio
from alldayrec import core
from alldayrec import db
from alldayrec import device_pipeline
from alldayrec import live
from alldayrec import model_client
from alldayrec import pipeline_state
from alldayrec import push_dispatch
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
    going_no_summary = up()["talk"]
    assert going_no_summary["state"] == "going"
    assert going_no_summary["start"] == st.conversation["start"]
    assert going_no_summary["speech_s"] == 130
    assert going_no_summary["people"] == 2
    assert going_no_summary["topic"] is None
    assert going_no_summary["display_title"] == "对话中 · 2 人 · 已说 2 分钟"
    assert going_no_summary["display_body"] == ""
    assert going_no_summary["deep_link"] == "alldayrec://live"
    assert going_no_summary["stale_after"] > going_no_summary["updated_at"]

    # Backfill of an old conversation while live audio is present must NOT show as ongoing.
    st.conversation = {"start": iso(now - dt.timedelta(hours=3)), "end": iso(now - dt.timedelta(hours=2, minutes=50)),
                       "sentences": 12, "speech_s": 240, "people": 2, "device": "bean"}
    assert "talk" not in up(), "backfilled old conversation must not be treated as ongoing"

    # Backfill with old edge_end (device stopped hours ago) must NOT show as ongoing.
    st.edge_end = now - dt.timedelta(hours=2)
    assert "talk" not in up(), "old edge_end must not be treated as ongoing"

    # Restore present ongoing conversation with rich live analysis (points, decisions, todos).
    st.edge_end = now
    st.conversation = {"start": iso(now - dt.timedelta(minutes=12)), "end": iso(now), "sentences": 30, "speech_s": 610, "people": 2,
                       "device": "bean"}
    wall_ts = int(now.timestamp())
    st.live = {
        "start": st.conversation["start"],
        "upto": iso(now),
        "wall": wall_ts,
        "participants": ["我", "老王", "S?"],
        "topics": [
            {"id": 1, "title": "周五上线", "points": ["旧要点"]},
            {
                "id": 2,
                "title": "排期",
                "points": ["确认灰度节奏", "今晚完成单测"],
                "decisions": ["明天上午先发内测"],
                "todos": [{"who": "老王", "what": "更新发布清单"}],
            },
        ],
    }
    going_with_summary = up()["talk"]
    assert going_with_summary["topic"] == "排期", "the newest topic"
    assert going_with_summary["title"] == "排期"
    assert going_with_summary["display_title"] == "排期"
    assert "确认灰度节奏" in going_with_summary["display_body"]
    assert "决定：明天上午先发内测" in going_with_summary["display_body"]
    assert "待办：老王：更新发布清单" in going_with_summary["display_body"]
    assert "2 人 · 已说 10 分钟 · 更新 " in going_with_summary["display_body"]
    assert going_with_summary["points"] == ["确认灰度节奏", "今晚完成单测"]
    assert going_with_summary["decisions"] == ["明天上午先发内测"]
    assert going_with_summary["todo_items"] == ["老王：更新发布清单"]
    assert going_with_summary["speakers"] == ["我", "老王"]
    assert going_with_summary["updated_at"] == wall_ts
    assert len(going_with_summary["display_title"]) <= push_dispatch.MAX_DISPLAY_TITLE_CHARS
    assert len(going_with_summary["display_body"]) <= push_dispatch.MAX_DISPLAY_BODY_CHARS

    # Length cap enforced on oversized live summary.
    st.live["topics"][-1] = {
        "id": 2,
        "title": "话" * 100,
        "points": ["要" * 120, "点" * 120, "三" * 120],
        "decisions": ["决" * 120],
        "todos": [{"who": "我", "what": "做" * 120}],
    }
    capped = up()["talk"]
    assert len(capped["display_title"]) <= push_dispatch.MAX_DISPLAY_TITLE_CHARS
    assert len(capped["display_body"]) <= push_dispatch.MAX_DISPLAY_BODY_CHARS
    assert "更新 " in capped["display_body"], "meta line with update time is preserved after truncation"

    # Stale analysis from an earlier conversation is ignored.
    st.live = {"start": iso(now - dt.timedelta(hours=2)), "upto": iso(now - dt.timedelta(hours=1)), "topics": [{"title": "旧的"}]}
    stale_live = up()["talk"]
    assert stale_live["topic"] is None, "an analysis of an earlier conversation"
    assert stale_live["display_title"] == "对话中 · 2 人 · 已说 10 分钟"

    # Closed conversation: generating summary -> done with summary -> expired after 30 min.
    st.conversation = None
    conn = db.conn()
    end = iso(now - dt.timedelta(minutes=10))
    db.insert_conversation(conn, {"id": "c1", "start": iso(now - dt.timedelta(minutes=20)), "end": end,
                                  "participants": ["我", "老王"], "speech_s": 300, "sentences": 20, "device": "bean"})
    db.insert_conversation(conn, {"id": "c0", "start": iso(now - dt.timedelta(hours=3)), "end": iso(now - dt.timedelta(hours=2)),
                                  "participants": [], "speech_s": 60, "sentences": 3, "device": "bean"})
    db.insert_conversation(conn, {"id": "c2", "start": iso(now - dt.timedelta(minutes=5)), "end": iso(now - dt.timedelta(minutes=4)),
                                  "participants": [], "speech_s": 60, "sentences": 3, "device": "other"})
    conn.commit()
    pending_done = up()["talk"]
    assert pending_done["state"] == "done"
    assert pending_done["end"] == end
    assert pending_done["summarized"] is False
    assert pending_done["summary_status"] == "pending"
    assert pending_done["todos"] == 0
    assert pending_done["display_title"] == "纪要生成中"
    assert pending_done["conversation_id"] == "c1"
    assert pending_done["deep_link"] == "alldayrec://conversation/c1"

    # Failed summary explicitly marks summary_status="failed" and omits display_title/display_body (P1-5).
    db.put_summary({"conversation": "c1", "status": "failed", "error": "timeout"})
    conn.commit()
    failed_done = up()["talk"]
    assert failed_done == {"state": "done", "end": end, "summarized": False, "summary_status": "failed", "todos": 0}
    assert "display_title" not in failed_done
    assert "display_body" not in failed_done

    # Short/empty done summary keeps legacy keys + summary_status="done" and omits display_title/display_body (silent skip).
    db.put_summary({"conversation": "c1", "status": "done", "todos": [{"owner": "老王", "text": "写文档"}, {"owner": "我", "text": "订会议室"}]})
    conn.commit()
    empty_done = up()["talk"]
    assert empty_done == {"state": "done", "end": end, "summarized": True, "summary_status": "done", "todos": 2}

    # Valid done summary carries both structured fields and server-rendered display fields.
    db.put_summary({
        "conversation": "c1",
        "status": "done",
        "title": "发版复盘",
        "summary": "敲定明天上午发内测，老王负责更新清单。",
        "people": [{"who": "我", "points": ["跟进"]}, {"who": "老王", "points": ["写文档"]}],
        "todos": [{"owner": "老王", "text": "写文档"}, {"owner": "我", "text": "订会议室"}],
    })
    conn.commit()
    ready_done = up()["talk"]
    assert ready_done["state"] == "done"
    assert ready_done["summarized"] is True
    assert ready_done["todos"] == 2
    assert ready_done["conversation_id"] == "c1"
    assert ready_done["deep_link"] == "alldayrec://conversation/c1"
    assert ready_done["display_title"] == "发版复盘"
    assert "敲定明天上午发内测" in ready_done["display_body"]

    # English locale formatting.
    t.lang = "en"
    en_done = up()["talk"]
    assert en_done["display_title"] == "发版复盘"
    st.conversation = {"start": iso(now - dt.timedelta(minutes=5)), "end": iso(now), "sentences": 9, "speech_s": 180, "people": 2,
                       "device": "bean"}
    st.live = None
    en_going = up()["talk"]
    assert en_going["display_title"] == "In a conversation · 2 people · 3 min"
    st.conversation = None
    t.lang = "zh"

    conn.execute("UPDATE conversations SET end = ? WHERE id = 'c1'", (iso(now - dt.timedelta(minutes=31)),))
    conn.commit()
    assert "talk" not in up(), "closed over half an hour ago"
    assert json.loads(conn.execute("SELECT body FROM summaries WHERE conversation = 'c1'").fetchone()[0])["status"] == "done"


def test_glance_every_s_zero_disables_glance_analysis_and_never_runs_draft(tmp_path, monkeypatch):
    """Cost-control guard: GLANCE_EVERY_S <= 0 disables notification-only live analysis; glance uses finalized
    sentences only and follows the 60s start + 300s update cadence (while watched /live keeps 120s)."""
    assert device_pipeline.GLANCE_EVERY_S == 300
    now_dt = dt.datetime.now()
    now_ts = time.time()
    iso = lambda d: d.isoformat(timespec="milliseconds")
    st = pipeline_state.PipelineState()
    st.edge_end = now_dt
    draft_only = {"start": iso(now_dt - dt.timedelta(minutes=2)), "end": iso(now_dt), "speech_s": 90.0}
    final_short = {"start": iso(now_dt - dt.timedelta(minutes=2)), "end": iso(now_dt), "speech_s": 40.0}
    final_ready = {"start": iso(now_dt - dt.timedelta(minutes=2)), "end": iso(now_dt), "speech_s": 70.0}

    # 1. Draft-only speech never triggers glance-only analysis (final_open_view returns None).
    assert not device_pipeline.live_analysis_due(
        now=now_ts, watch_until=0, glance_until=now_ts + 60, live_failed=0, wake_at=0,
        st=st, open_view_fn=lambda: draft_only, final_open_view_fn=lambda: None, gap=180,
    )
    # 2. Under 60s finalized speech does not start.
    assert not device_pipeline.live_analysis_due(
        now=now_ts, watch_until=0, glance_until=now_ts + 60, live_failed=0, wake_at=0,
        st=st, open_view_fn=lambda: final_short, final_open_view_fn=lambda: final_short, gap=180,
    )
    # 3. >= 60s finalized speech starts first glance analysis.
    assert device_pipeline.live_analysis_due(
        now=now_ts, watch_until=0, glance_until=now_ts + 60, live_failed=0, wake_at=0,
        st=st, open_view_fn=lambda: final_ready, final_open_view_fn=lambda: final_ready, gap=180,
    )
    # 4. GLANCE_EVERY_S=0 disables glance-only analysis completely...
    assert not device_pipeline.live_analysis_due(
        now=now_ts, watch_until=0, glance_until=now_ts + 60, live_failed=0, wake_at=0,
        st=st, open_view_fn=lambda: final_ready, final_open_view_fn=lambda: final_ready, gap=180,
        glance_every_s=0,
    )
    # ...while watched /live page still runs normally.
    assert device_pipeline.live_analysis_due(
        now=now_ts, watch_until=now_ts + 60, glance_until=now_ts + 60, live_failed=0, wake_at=0,
        st=st, open_view_fn=lambda: draft_only, final_open_view_fn=lambda: None, gap=180,
        glance_every_s=0,
    )
    # 5. Subsequent updates wait GLANCE_EVERY_S (300s) for glance, vs LIVE_EVERY_S (120s) for watched /live.
    st.live = {"start": final_ready["start"], "upto": iso(now_dt), "speech_s": 70.0, "wall": now_ts - 10}
    grown_200 = {**final_ready, "speech_s": 270.0}
    grown_370 = {**final_ready, "speech_s": 370.0}
    assert not device_pipeline.live_analysis_due(
        now=now_ts, watch_until=0, glance_until=now_ts + 60, live_failed=0, wake_at=0,
        st=st, open_view_fn=lambda: grown_200, final_open_view_fn=lambda: grown_200, gap=180,
    ), "200s growth waits for 300s GLANCE_EVERY_S"
    assert device_pipeline.live_analysis_due(
        now=now_ts, watch_until=now_ts + 60, glance_until=now_ts + 60, live_failed=0, wake_at=0,
        st=st, open_view_fn=lambda: grown_200, final_open_view_fn=lambda: grown_200, gap=180,
    ), "200s growth triggers 120s LIVE_EVERY_S when /live is open"
    assert device_pipeline.live_analysis_due(
        now=now_ts, watch_until=0, glance_until=now_ts + 60, live_failed=0, wake_at=0,
        st=st, open_view_fn=lambda: grown_370, final_open_view_fn=lambda: grown_370, gap=180,
    ), "300s growth triggers glance update"
    # Slower custom GLANCE_EVERY_S=600 holds off 300s growth.
    assert not device_pipeline.live_analysis_due(
        now=now_ts, watch_until=0, glance_until=now_ts + 60, live_failed=0, wake_at=0,
        st=st, open_view_fn=lambda: grown_370, final_open_view_fn=lambda: grown_370, gap=180,
        glance_every_s=600,
    )

    # Verify build_going_talk_fields works cleanly with English + summary too.
    fields = push_dispatch.build_going_talk_fields(
        {"speech_s": 360, "people": 3},
        {"wall": int(now_dt.timestamp()), "topics": [{"title": "Release sync", "points": ["Ship beta"], "decisions": ["Go"], "todos": [{"who": "Bob", "what": "Tag"}]}]},
        lang="en",
        now=now_dt.timestamp(),
    )
    assert fields["display_title"] == "Release sync"
    assert "Ship beta" in fields["display_body"]
    assert "Decisions: Go" in fields["display_body"]
    assert "To-dos: Bob：Tag" in fields["display_body"] or "To-dos: Bob" in fields["display_body"]
    assert "3 people · 6 min · Updated " in fields["display_body"]


def test_draft_on_live_page_never_leaks_to_notification_and_final_correction_at_same_start_runs(tmp_path, monkeypatch):
    """P1-3 regression: opening /live produces a drafted st.live with fed_to at T0; closing /live and
    receiving finalized correction at the EXACT SAME timestamp T0 must not reuse st.live or skip T0,
    and /api/chunks?glance=1 must never expose drafted /live topics."""
    t = db.open_db(tmp_path / "live.db")
    monkeypatch.setattr(core, "TENANTS", [t])
    monkeypatch.setattr(audio, "save_file", lambda *a: 2.0)
    c = TestClient(server.app)

    now = dt.datetime.now()
    iso = lambda d: d.isoformat(timespec="milliseconds")
    t0 = iso(now - dt.timedelta(minutes=2))
    t1 = iso(now - dt.timedelta(minutes=1))

    draft_rows = [
        {"start": t0, "end": t1, "speaker": "我", "text": "初稿误识别：把服务器删掉", "state": "draft"},
    ]
    final_rows = [
        {"start": t0, "end": t1, "speaker": "我", "text": "定稿更正：保留服务器并加监控", "state": "final"},
    ]
    draft_view = {"start": t0, "end": t1, "sentences": draft_rows, "speech_s": 90.0, "people": 1}
    final_view = {"start": t0, "end": t1, "sentences": final_rows, "speech_s": 90.0, "people": 1}

    seen_prompts: list[str] = []

    async def fake_complete(messages, **kwargs):
        user_msg = messages[-1]["content"]
        seen_prompts.append(user_msg)
        if "初稿误识别" in user_msg:
            ops = [{"op": "add", "title": "初稿错误话题", "start": t0[11:19], "points": ["误识别内容"]}]
        else:
            ops = [{"op": "add", "title": "定稿正确话题", "start": t0[11:19], "points": ["保留服务器并加监控"]}]
        raw_content = json.dumps({"ops": ops}, ensure_ascii=False)
        return {"ops": ops}, {"model": "fake-live", "usage": {}, "choices": [{"message": {"content": raw_content}}]}

    monkeypatch.setattr(live, "complete", fake_complete)

    st = t.devices["phone"] = pipeline_state.PipelineState()
    st.edge_end = now
    st.conversation = {"start": t0, "end": t1, "sentences": 1, "speech_s": 90, "people": 1, "device": "phone"}

    # Step 1: /live is open -> live.analyze runs on draft rows, producing st.live with drafted=True & fed_to=t0.
    lv_draft = live.new(t0, "phone", [])
    res_draft = anyio.run(live.analyze, lv_draft, draft_rows)
    res_draft.update(speech_s=90.0, wall=time.time(), upto=t0)
    assert res_draft["drafted"] is True
    assert res_draft["fed_to"] == t0
    st.live = res_draft

    # Even while st.live overlaps st.conversation, notification talk() MUST NOT show drafted topic!
    up = lambda: c.post("/api/chunks", params={"device": "phone", "start": int(time.time() * 1000), "glance": "true"},
                        content=b"x", headers={"content-type": "audio/ogg"}).json()["talk"]
    while_draft = up()
    assert while_draft["state"] == "going"
    assert while_draft["topic"] is None
    assert "初稿错误话题" not in while_draft["display_title"]
    assert "误识别内容" not in while_draft["display_body"]

    # Step 2: /live closes (watch_until=0) and finalized correction arrives at the SAME timestamp t0.
    # live_analysis_due MUST return True (cannot consider drafted st.live as already covering final_view).
    now_ts = time.time()
    assert device_pipeline.live_analysis_due(
        now=now_ts, watch_until=0, glance_until=now_ts + 60, live_failed=0, wake_at=0,
        st=st, open_view_fn=lambda: draft_view, final_open_view_fn=lambda: final_view, gap=180,
    ) is True

    # select_live_base(watched=False) MUST return None instead of drafted st.live, so live.analyze does NOT
    # skip t0 via draft fed_to and does NOT inherit draft messages.
    assert device_pipeline.select_live_base(st, final_view, watched=False) is None
    lv_final = live.new(t0, "phone", [])
    res_final = anyio.run(live.analyze, lv_final, final_rows)
    res_final.update(speech_s=90.0, wall=time.time(), upto=t0)
    assert res_final["drafted"] is False
    st.final_live = res_final

    # Verify the finalized prompt actually contained the corrected text at t0 (not skipped by fed_to=t0).
    assert any("定稿更正：保留服务器并加监控" in p for p in seen_prompts)

    # Step 3: talk() now shows ONLY the finalized topic and points.
    after_final = up()
    assert after_final["topic"] == "定稿正确话题"
    assert after_final["display_title"] == "定稿正确话题"
    assert "保留服务器并加监控" in after_final["display_body"]
    assert "初稿错误话题" not in after_final["display_title"]

    # Step 4: When a concrete PushDispatcher is registered, glance cadence runs even when glance_until == 0
    # (locked iOS / managed account push-to-start path, P1-4), and GLANCE_EVERY_S=0 still disables it.
    st_push = pipeline_state.PipelineState(edge_end=now)
    assert device_pipeline.live_analysis_due(
        now=now_ts, watch_until=0, glance_until=0, live_failed=0, wake_at=0,
        st=st_push, open_view_fn=lambda: final_view, final_open_view_fn=lambda: final_view, gap=180,
        push_enabled=True,
    ) is True
    assert device_pipeline.live_analysis_due(
        now=now_ts, watch_until=0, glance_until=0, live_failed=0, wake_at=0,
        st=st_push, open_view_fn=lambda: final_view, final_open_view_fn=lambda: final_view, gap=180,
        push_enabled=True, glance_every_s=0,
    ) is False
