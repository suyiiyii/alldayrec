"""Tenant-local suspension. Real HTTP routes, synthetic audio and local provider doubles only."""
import datetime as dt
import threading

import anyio
import numpy as np
import pytest
from fastapi import HTTPException
from starlette.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from alldayrec import model_client
from alldayrec import asr, audio, core, db, late, routes_api, server, summaries, tenant
from test_ask_voice_ws import CHUNK, Fake
from test_backlog import hear, rig, save, tone, wav, DEVICE
from test_late_audio import A, conv, span


@pytest.fixture
def paused(tmp_path, monkeypatch):
    t = db.open_db(tmp_path / "live.db")
    monkeypatch.setattr(core, "TENANTS", [t])
    gate = threading.Event()
    t.processing_policy = lambda uid: uid == t.id and gate.is_set()
    with db.tx() as c:
        conv(c, A, 0, 120)
        db.put_summary(dict(conversation=A, status="done", title="kept"), c)
    return t, gate, TestClient(server.app)


def test_upload_and_generation_fail_before_mutation_while_history_remains(paused):
    t, gate, client = paused
    for path in ("chunks?device=a&start=0", "import-batches", "ask", "ask/voice", "ask/live/a", "live/a",
                 "split", "split/recheck", "person/example/profile", "late-backfill", "late-requeue",
                 "recap/2026-10-20", f"conversation/{A}/summarize"):
        response = client.post("/api/" + path, json={})
        assert response.status_code == 402 and response.json()["detail"] == "processing_paused", path
    assert db.summary(A)["status"] == "done"
    assert not db.conn().execute("SELECT 1 FROM pieces").fetchone()
    assert client.get("/api/conversation/" + A).status_code == 200
    assert client.get("/api/search").status_code == 200
    assert client.get("/api/calendar").status_code == 200
    assert client.get("/api/client-config").status_code == 200
    assert client.get(f"/api/conversation/{A}/audio").status_code != 402
    assert client.post("/api/todos/marks", json={}).status_code != 402
    gate.set()
    response = client.post("/api/chunks?device=a&start=1700000000000", content=wav(tone(0, 1)),
                           headers={"Content-Type": "audio/wav"})
    assert response.status_code == 200
    assert db.conn().execute("SELECT count(*) FROM pieces").fetchone()[0] == 1


def test_expiry_while_decoding_cannot_ack_or_publish(paused, monkeypatch):
    _, gate, client = paused
    gate.set()
    original = audio.file_health
    def expire(*args, **kw):
        gate.clear()
        return original(*args, **kw)
    monkeypatch.setattr(audio, "file_health", expire)
    response = client.post("/api/chunks?device=a&start=1700000000000", content=wav(tone(0, 1)),
                           headers={"Content-Type": "audio/wav"})
    assert response.status_code == 402
    assert not db.conn().execute("SELECT 1 FROM pieces").fetchone()


def test_question_stream_stops_before_another_frame_or_fallback(paused, monkeypatch):
    _, gate, client = paused
    monkeypatch.setattr(routes_api.qwen_stream, "Session", Fake)
    monkeypatch.setattr(Fake, "opened", [])
    monkeypatch.setattr(asr, "DRAFT_ENGINE", "qwen-stream")
    with pytest.raises(WebSocketDisconnect) as denied:
        with client.websocket_connect("/api/ask/voice/ws"):
            pytest.fail("no session expected")
    assert denied.value.code == 4402 and not Fake.opened
    gate.set()
    with client.websocket_connect("/api/ask/voice/ws") as ws:
        ws.send_bytes(CHUNK)
        assert ws.receive_json()["type"] == "partial"
        gate.clear()
        ws.send_bytes(CHUNK)
        with pytest.raises(WebSocketDisconnect) as stopped:
            ws.receive_json()
        assert stopped.value.code == 4402
    assert len(Fake.opened) == 1 and Fake.opened[0].got == len(CHUNK) and Fake.opened[0].closed


def test_policy_scoped_to_account_and_failures_pause_without_spending_attempts(paused, tmp_path):
    t, _, _ = paused
    other = tenant.from_config({"id":"free", "data":tmp_path / "b", "recordings":tmp_path / "other"})
    assert tenant.call(other, lambda: anyio.run(tenant.processing_allowed))
    t.processing_policy = lambda uid: 1 / 0
    assert not anyio.run(tenant.processing_allowed)
    assert db.summary(A)["title"] == "kept"
    with pytest.raises(ValueError):
        tenant.from_config({"id":"bad", "data":tmp_path / "c", "recordings":tmp_path, "processing_policy":"invalid"})


def test_paused_summary_and_late_work_resume_without_a_failed_claim(paused, monkeypatch):
    t, gate, _ = paused
    seen = []
    queued = db.conversation(A)
    db.put_summary({"conversation": A, "status": "pending"})
    span(600, 720)
    async def fake(c, tags):
        seen.append(c["id"])
        await anyio.sleep_forever()
    async def run_late(job):
        seen.append("late")
        await anyio.sleep_forever()
    monkeypatch.setattr(summaries, "summarize", fake)
    monkeypatch.setattr(late, "process", run_late)
    monkeypatch.setattr(late.compute, "REMOTE", None)
    async def run():
        t.summaries[0].send_nowait(queued)
        with anyio.fail_after(5):
            async with anyio.create_task_group() as tg:
                tg.start_soon(summaries.summarize_loop)
                tg.start_soon(late.processor)
                await anyio.sleep(0.1)
                assert not seen and db.summary(A)["status"] == "pending"
                assert db.conn().execute("SELECT tries FROM late_spans").fetchone()[0] == 0
                gate.set()
                while len(seen) < 2:
                    await anyio.sleep(0.02)
                assert sorted(seen) == [A, "late"]
                tg.cancel_scope.cancel()
    anyio.run(run)


def test_before_provider_submission_and_retry(paused, monkeypatch):
    t, gate, _ = paused
    called = []
    async def recognize(x, partial):
        called.append("asr")
        return []
    monkeypatch.setitem(asr.PROVIDERS, "fake", recognize)
    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(asr.engine_segs, np.zeros(16000, dtype=np.int16), [], None, "fake")
            tg.start_soon(model_client.call, [])
            await anyio.sleep(0.1)
            assert not called and not db.conn().execute("SELECT 1 FROM call_usage").fetchone()
            tg.cancel_scope.cancel()
        gate.set()
        await asr.engine_segs(np.zeros(16000, dtype=np.int16), [], engine="fake")
        assert called == ["asr"]
        guard = tenant.processing_request()
        await anext(guard)
        try:
            gate.clear()
            with pytest.raises(HTTPException) as denied:
                await model_client.call([])
            assert denied.value.status_code == 402
        finally:
            await guard.aclose()
    anyio.run(run)


def test_normal_queue_preserved_until_resume(tmp_path, monkeypatch):
    from alldayrec import device_pipeline
    rig(tmp_path, monkeypatch, hear)
    gate = threading.Event()
    t = tenant.T()
    t.watch_until = 0
    start = dt.datetime.now().replace(microsecond=0) - dt.timedelta(minutes=25)
    save(start, wav(np.concatenate([tone(1, 12), np.zeros(2 * audio.SR, np.int16)])))
    db.put_kv(f"end_at:{DEVICE}", core.iso(start + dt.timedelta(seconds=14)))
    t.processing_policy = lambda uid: gate.is_set()
    async def run():
        with anyio.fail_after(9):
            async with anyio.create_task_group() as tg:
                tg.start_soon(device_pipeline.pipeline, DEVICE)
                await anyio.sleep(0.2)
                assert not db.kv("finalized_to:" + DEVICE) and not db.conversations()
                assert not db.conn().execute("SELECT 1 FROM call_usage").fetchone()
                gate.set()
                while not db.conversations():
                    await anyio.sleep(0.05)
                tg.cancel_scope.cancel()
    anyio.run(run)
    assert len(db.conversations()) == 1 and db.kv("finalized_to:" + DEVICE)


def test_expiry_between_provider_attempts_blocks_failover(paused, monkeypatch):
    _, gate, _ = paused
    calls = []
    gate.set()
    async def failed(x, partial):
        calls.append("first")
        gate.clear()
        raise TimeoutError("synthetic")
    async def fallback(x, partial):
        calls.append("second")
        return []
    monkeypatch.setitem(asr.PROVIDERS, "first", failed)
    monkeypatch.setitem(asr.PROVIDERS, "second", fallback)
    monkeypatch.setattr(asr, "ENGINE_FALLBACK", "second")
    async def run():
        scope = tenant.processing_request()
        await anext(scope)
        try:
            with pytest.raises(HTTPException) as denied:
                await asr.engine_segs(np.zeros(audio.SR, dtype=np.int16), [], engine="first")
            assert denied.value.status_code == 402
        finally:
            await scope.aclose()
    anyio.run(run)
    assert calls == ["first"]
