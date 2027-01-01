"""Only loopback and synthetic PCM. Exercise multipart encoding and the real ASGI entry point."""
import datetime as dt
import json
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import anyio
import httpx2
import numpy as np
import pytest
from fastapi.testclient import TestClient

from alldayrec import alignment, asr, auth, core, db, device_pipeline, net, openai_asr, server, setup, tenant
from alldayrec.pipeline_state import PipelineState
from alldayrec.segmenter import SR
from alldayrec.transcript import final_rows


@pytest.fixture
def service(monkeypatch, tmp_path):
    for key in list(os.environ):
        if key.startswith("OPENAI_ASR_") or key == "DASHSCOPE_API_KEY":
            monkeypatch.delenv(key)
    requests, responses = [], []

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            requests.append((self.path, self.headers, self.rfile.read(int(self.headers.get("Content-Length", 0)))))
            status, body, *headers = responses.pop(0)
            self.send_response(status)
            for k, v in dict(*headers).items():
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(body if isinstance(body, bytes) else json.dumps(body).encode())

        do_GET = do_POST

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as http:
        thread = threading.Thread(target=lambda: http.serve_forever(.01))
        thread.start()
        try:
            monkeypatch.setenv("OPENAI_ASR_BASE_URL", f"http://127.0.0.1:{http.server_port}/v1")
            monkeypatch.setenv("OPENAI_ASR_MODEL", "custom/test")
            monkeypatch.setenv("LLM_API_KEY", "unused")
            monkeypatch.setattr(asr, "_adapter", None)
            monkeypatch.setattr(asr, "ENGINE", asr.OPENAI)
            monkeypatch.setattr(asr, "DRAFT_ENGINE", asr.OPENAI)
            monkeypatch.setattr(asr, "ENGINE_FALLBACK", "")
            t = db.open_db(tmp_path / "db")
            monkeypatch.setattr(core, "TENANTS", [t])
            yield requests, responses
        finally:
            http.shutdown()
            thread.join()


def run(seconds=1, speech=(), **kw):
    x = np.ones(int(seconds * SR), np.int16)
    return anyio.run(lambda: asr.engine_segs(x, speech, engine=asr.OPENAI, **kw))


def attach(segs, seconds, at=None):
    base = dt.datetime(2025, 1, 1)
    at = at or (lambda s: base + dt.timedelta(seconds=s))
    for g in segs:
        g["speaker"] = "S1"
    rows = final_rows(segs, {"S1": "S1"}, base, seconds, since=0, at=at, edge=0)[2]
    alignment.attach(rows, segs, at, layer="final")
    return rows


@pytest.mark.parametrize("name,value", [
    ("MODEL", ""), ("BASE_URL", ""), ("ENDPOINT", "http://localhost"), ("BASE_URL", "ftp://localhost"),
    ("BASE_URL", "http://user:private@localhost"), ("TIMESTAMPS", "guess"), ("CONCURRENCY", "0"),
    ("TIMEOUT_S", "nan"), ("MAX_BYTES", "x"), ("HOTWORDS", "on"), ("EXTRA_FIELDS", "["),
    ("EXTRA_FIELDS", '{"file":"override"}'), ("EXTRA_FIELDS", '["a"]'),
])
def test_validation(service, monkeypatch, name, value):
    monkeypatch.setenv("OPENAI_ASR_" + name, value)
    with pytest.raises(SystemExit, match="OPENAI_ASR") as err:
        asr.validate()
    assert "private" not in str(err.value) and not service[0]


def test_blocks():
    x = np.ones(33 * SR, np.int16)
    x[12 * SR:12 * SR + SR // 10] = 0
    chunks = list(openai_asr.blocks(x, [(0, 33)]))
    assert chunks[0] == (0, round(12.05 * SR))
    assert all(8 * SR <= b-a <= 15 * SR for a, b in chunks)
    assert list(openai_asr.blocks(x, [(1, 5), (6, 12), (13.2, 15)])) == [
        (round(.7 * SR), round(12.3 * SR)), (round(12.9 * SR), round(15.3 * SR))]


@pytest.mark.parametrize("status", [400, 422])
def test_plain_cache_clock_and_usage(service, status):
    req, resp = service
    assert not asr.validate() and asr.SPECS[asr.OPENAI].concurrency == 1
    resp.extend([(status, {}), (200, {"text": "one."}), (503, {"error": "redact"}), (200, {"text": "two!"})])
    cache = {}
    with pytest.raises(asr.ASRError) as e:
        run(24, anchors=[12 * SR], cache=cache)
    assert e.value.retryable and 9 <= e.value.retry_after_s <= 11 and len(cache) == 1
    asr.compatible().until = 0
    segs = run(24, anchors=[12 * SR], cache=cache)
    assert len(req) == 4 and b"verbose_json" in req[0][2]
    assert all(b"verbose_json" not in body for _, _, body in req[1:])
    assert all("Authorization" not in headers and b"prompt" not in body for _, headers, body in req)
    assert db.usage_totals(0)["submitted_ms"] == 48000
    def clock(s):
        return dt.datetime(2025, 1, 1) + dt.timedelta(seconds=s + (30 if s >= 12 else 0))
    assert len(attach(segs, 24)) == 2  # same speaker, adjacent pieces
    rows = attach(segs, 24, clock)
    assert [r["text"] for r in rows] == ["one.", "two!"]
    assert rows[0]["end"].endswith("00:12.000") and rows[1]["start"].endswith("00:42.000")
    for row in rows:
        assert row["processing"]["timing"] == "vad" and "words" not in row
        assert row["processing"]["model"].startswith("custom@")


@pytest.mark.parametrize("mode", ["word", "segment", "auto"])
def test_verbose(service, monkeypatch, mode):
    req, resp = service
    monkeypatch.setenv("OPENAI_ASR_TIMESTAMPS", mode)
    monkeypatch.setenv("OPENAI_ASR_LANGUAGE", "en")
    monkeypatch.setenv("OPENAI_ASR_EXTRA_FIELDS", '{"without_timestamps":false}')
    data = {"segments": [dict(text="Hello!", start=.1, end=.9)]}
    if mode == "word":
        data["words"] = [dict(word="Hello", start=.2, end=.8)]
    resp.append((200, data))
    row, = attach(run(), 1)
    assert row["start"].endswith("00.100") and row["end"].endswith("00.900")
    assert row["processing"]["timing"] == ("word" if mode == "word" else "segment")
    if mode == "word":
        assert row["words"][0]["text"] == "Hello!"
        assert b"timestamp_granularities[]" in req[0][2]
    assert b"without_timestamps" in req[0][2] and b"language" in req[0][2]


@pytest.mark.parametrize("status,body,kind", [(401, {}, "auth"), (403, {}, "auth"), (404, {}, "path"),
    (413, {}, "size"), (200, b"<html>", "html"), (200, b"bad", "json"), (200, {}, "json"),
    (307, {}, "redirect")])
def test_pause_and_resume(service, status, body, kind, caplog):
    req, resp = service
    adapter = asr.compatible()
    for _ in range(3):
        resp.append((status, body, {"Location": "/elsewhere"}))
        adapter.until = 0
        with pytest.raises(asr.ASRError) as caught:
            run()
        assert caught.value.kind == kind
    adapter.until = 0
    with pytest.raises(asr.ASRError):
        run()
    assert adapter.status()["paused"] and len(req) == 3 and "/v1/" not in caplog.text
    resp.append((200, {"text": ""}))
    assert anyio.run(adapter.probe)["ok"] and not adapter.status()["paused"]


def test_whisper_zero_length_segment_only_affects_its_block(service):
    req, resp = service
    valid = dict(text="ok", start=.1, end=.8)
    resp.extend([(200, {"segments": [dict(text=" ", start=0, end=0), valid]}),
                 (200, {"text": "whole block", "segments": [valid, dict(text="bad", start=.8, end=.8)]}),
                 (200, {"segments": [valid]})])
    assert run()[0]["_timing"] == "segment"
    row, = attach(run(), 1)
    assert row["text"] == "whole block" and row["processing"]["timing"] == "vad"
    assert row["start"].endswith("00.000") and row["end"].endswith("01.000")
    assert asr.compatible().timing == "segment"
    assert run()[0]["_timing"] == "segment"
    assert all(b"verbose_json" in body for _, _, body in req)


def test_oversized_response_stops_reading(service, monkeypatch):
    async def stream():
        for _ in range(64):
            yield b" " * 65536
        yield b"x"
        pytest.fail("read past the first byte over 4 MiB")

    def oversized(request):
        return httpx2.Response(200, content=stream())
    monkeypatch.setattr(net, "TRANSPORT", httpx2.MockTransport(oversized))
    with pytest.raises(asr.ASRError) as caught:
        run()
    assert caught.value.kind == "response_size" and not caught.value.retryable


def test_backoff(service, monkeypatch):
    req, resp = service
    adapter = asr.compatible()
    monkeypatch.setattr(openai_asr.random, "uniform", lambda a, b: 1)
    for code, wait in zip([500, 502, 503, 504, 500, 500, 500, 429], [10, 20, 40, 60, 120, 240, 300, 360]):
        resp.append((code, {}, {"Retry-After": "360"} if code == 429 else {}))
        adapter.until = 0
        with pytest.raises(asr.ASRError) as caught:
            run()
        assert caught.value.retry_after_s == wait and not adapter.status()["paused"]
        with pytest.raises(asr.ASRError):
            run()
    assert len(req) == 8


def test_probe(service, monkeypatch):
    req, resp = service
    monkeypatch.setenv("OPENAI_ASR_API_KEY", "example")
    monkeypatch.setenv("OPENAI_ASR_HOTWORDS", "all")
    monkeypatch.setenv("OPENAI_ASR_EXTRA_FIELDS", '{"initial_prompt":"private","without_timestamps":false}')
    monkeypatch.setattr(db, "hotwords", lambda: ["private"])
    client = TestClient(server.app)
    monkeypatch.setattr(auth, "hide_operator_diagnostics", lambda: True)
    assert client.post("/api/asr/test").status_code == 404
    assert "asr" not in client.get("/api/status").json() and not req
    monkeypatch.setattr(auth, "hide_operator_diagnostics", lambda: False)
    resp.extend([(404, {"message":"example"}), (200, {"data":[{"id":"tiny"}, {"id":"example"}]})])
    report = client.post("/api/asr/test", json={"url": "http://localhost/ignored", "model":"bad"}).json()
    assert report["models"] == ["tiny"] and "example" not in str(report)
    assert [r[0] for r in req] == ["/v1/audio/transcriptions", "/v1/models"]
    _, headers, data = req[0]
    assert headers["Authorization"] == "Bearer example"
    assert b"without_timestamps" in data and b"initial_prompt" not in data
    assert b"RIFF" in data and 48000 < len(data) < 50000 and b"private" not in data
    resp.extend([(400, {}), (200, {"text": ""})])
    assert client.post("/api/asr/test").json() == {"ok": True, "timing": "vad"}
    assert len(req) == 4 and client.get("/api/status").json()["asr"]["timing"] == "vad"
    resp.append((200, {"text":"ok"}))
    run()
    assert b"private" in req[-1][2]


def test_network_and_diagnose(service, monkeypatch):
    def offline(request):
        raise httpx2.ConnectError("redact")
    monkeypatch.setattr(net, "TRANSPORT", httpx2.MockTransport(offline))
    with pytest.raises(asr.ASRError) as err:
        run()
    assert err.value.retryable and "redact" not in repr(err.value)
    monkeypatch.delenv("LLM_API_KEY")
    monkeypatch.setattr(setup, "saved", lambda: "")
    result = anyio.run(setup.report, 1, True)
    assert result["asr"]["error"] == "docker"
    hint = result["asr"]["hint"]
    assert hint.index("service is running") < hint.index("Docker") < hint.index("restart")


def test_admission_and_speed_exclude_waits(service, monkeypatch):
    adapter = asr.compatible()
    samples = []
    now = 0

    async def wait():
        nonlocal now
        assert adapter.active == 0
        now += 30

    async def request(*args, **kwargs):
        nonlocal now
        assert adapter.active == 1
        now += 2
        return {"text": "ok"}

    monkeypatch.setattr(tenant, "wait_processing", wait)
    monkeypatch.setattr(adapter, "request", request)
    monkeypatch.setattr(openai_asr.time, "perf_counter", lambda: now)
    run(18, anchors=[9 * SR], on_speed=lambda elapsed, seconds: samples.append((elapsed, seconds)))
    assert samples == [(2, 9), (2, 9)]


def test_priority_and_slow_device(service):
    adapter = asr.compatible()
    order = []
    async def enter(kind):
        async with adapter.slot(kind == "draft"):
            order.append(kind)
            assert adapter.active == 1
    async def run_all():
        async with anyio.create_task_group() as tg:
            async with adapter.slot(False):
                tg.start_soon(enter, "draft")
                await anyio.sleep(0)
                tg.start_soon(enter, "final")
                await anyio.sleep(.01)
    anyio.run(run_all)
    assert order == ["final", "draft"]
    a, b = PipelineState(), PipelineState()
    device_pipeline.record_speed(a, 9.1, 10)
    assert device_pipeline.pause_draft(a, 0) and not device_pipeline.pause_draft(b, 180)
    device_pipeline.record_speed(b, 12, 7.99)
    assert not device_pipeline.pause_draft(b, 240)
    assert not device_pipeline.pause_draft(b, 480)
    assert device_pipeline.pause_draft(b, 481)
    device_pipeline.record_speed(b, 7.3, 8)
    assert device_pipeline.pause_draft(b, 0)


def test_timer_draft_pass(service, tmp_path, monkeypatch):
    import test_backlog as rig
    req, resp = service
    async def busy(x, partial):
        await anyio.sleep_forever()
    monkeypatch.setattr(asr, "ENGINE", "qwen")
    rig.rig(tmp_path, monkeypatch, busy)
    monkeypatch.setattr(asr, "DRAFT_ENGINE", asr.OPENAI)
    monkeypatch.setattr(device_pipeline, "REFINE_EVERY_S", .15)
    t0 = dt.datetime.fromtimestamp(round(time.time()) - 24)
    resp.extend([(200, {"text": "1"})] * 5)
    async def watch():
        rig.save(t0, rig.wav(rig.tone(1, 24)))
        with anyio.fail_after(6):
            async with anyio.create_task_group() as tg:
                tg.start_soon(device_pipeline.pipeline, rig.DEVICE)
                while rig.DEVICE not in tenant.T().devices or not rig.st().drafts:
                    await anyio.sleep(.05)
                await anyio.sleep(.4)
                rows = rig.st().drafts
                assert len(rows) == len(req) and 1 <= len(rows) <= 2
                assert rig.st().draft_to == dt.datetime.fromisoformat(rows[-1]["end"])
                assert 8 <= (rig.st().draft_to - t0).total_seconds() <= 21
                tg.cancel_scope.cancel()
    anyio.run(watch)


def test_final_enters_voiceprint_queue(service, tmp_path, monkeypatch):
    import test_backlog as rig
    req, resp = service
    monkeypatch.setattr(asr, "ENGINE", "qwen")
    rig.rig(tmp_path, monkeypatch, rig.hear)
    monkeypatch.setattr(asr, "ENGINE", asr.OPENAI)
    monkeypatch.setitem(core.state, "diarize", None)
    tenant.T().watch_until = 0
    start = dt.datetime(2025, 1, 1)
    end = start + dt.timedelta(seconds=24)
    resp.extend([(200, {"text": str(i)}) for i in range(4)])
    rig.save(start, rig.wav(rig.tone(1, 24)))
    db.put_kv(f"end_at:{rig.DEVICE}", core.iso(end))

    async def finish():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, rig.DEVICE)
            with anyio.fail_after(8):
                while db.kv(f"end_at:{rig.DEVICE}") or not db.sentences("", "z"):
                    await anyio.sleep(.05)
            tg.cancel_scope.cancel()
    anyio.run(finish)
    rows = db.sentences("", "z")
    assert len(req) == len(rows) >= 2
    assert all(r["processing"]["timing"] == "vad" for r in rows)
    assert db.conn().execute("SELECT count(*) FROM voiceprint_jobs").fetchone()[0] == len(rows)


def test_explicit_endpoint_limits_and_terms(service, monkeypatch):
    req, resp = service
    url = openai_asr.Config.read().endpoint.replace("/v1/audio/transcriptions", "/inference")
    monkeypatch.delenv("OPENAI_ASR_BASE_URL")
    monkeypatch.setenv("OPENAI_ASR_ENDPOINT", url)
    monkeypatch.setenv("OPENAI_ASR_HOTWORDS", "terms")
    monkeypatch.setenv("OPENAI_ASR_TIMESTAMPS", "none")
    monkeypatch.setenv("OPENAI_ASR_MAX_BYTES", "40000")
    monkeypatch.setattr(db, "terms", lambda: ["sample"])
    monkeypatch.setattr(db, "hotwords", lambda: pytest.fail("asked for names"))
    resp.append((200, {"text":"yes"}))
    run()
    assert req[0][0] == "/inference" and b"sample" in req[0][2] and b"verbose_json" not in req[0][2]
    with pytest.raises(asr.ASRError) as caught:
        run(2)
    assert caught.value.status_code == 413 and len(req) == 1


def test_nested_words_and_timeout(service, monkeypatch):
    req, resp = service
    resp.append((200, {"segments":[dict(text="Hi", start=0, end=.6, words=[dict(word="Hi", start=.1, end=.5)])]}))
    assert attach(run(), 1)[0]["processing"]["timing"] == "word"
    def timeout(request):
        raise httpx2.ReadTimeout("hidden")
    monkeypatch.setattr(net, "TRANSPORT", httpx2.MockTransport(timeout))
    with pytest.raises(asr.ASRError) as caught:
        run()
    assert caught.value.retryable and "hidden" not in str(caught.value)


def test_late_clock_and_retry_budget(service, tmp_path, monkeypatch):
    import test_backlog as rig
    from test_late_audio import D, ms, span
    from alldayrec import audio, late, late_store
    req, resp = service
    monkeypatch.setattr(asr, "ENGINE", "qwen")
    rig.rig(tmp_path, monkeypatch, rig.hear)
    monkeypatch.setattr(asr, "ENGINE", asr.OPENAI)
    monkeypatch.setitem(core.state, "diarize", None)
    audio.save(D, ms(0), rig.wav(rig.tone(1, 13)), "audio/wav")
    span(0, 13)
    job = late_store.claim()
    resp.extend([(429, {}, {"Retry-After": "91"}), (200, {"text": "late"})])
    with pytest.raises(asr.ASRError) as caught:
        anyio.run(late.process, job)
    late_store.unreachable(job, now_ms=ms(0), delay=caught.value.retry_after_s)
    assert not late_store.claim(now_ms=ms(90))
    retry = late_store.claim(now_ms=ms(92))
    assert retry["tries"] == 1
    asr.compatible().until = 0
    anyio.run(late.process, retry)
    row, = db.sentences("", "z")
    assert row["processing"]["timing"] == "vad" and row["processing"]["layer"] == "late"
    assert row["processing"]["start_ms"] == ms(0) and len(req) == 2


def test_late_interleaved_claims_keep_completed_blocks(service, monkeypatch):
    from alldayrec import compute, late, late_store, store

    jobs = iter([1, 2, 3, 1, 2])
    seen = []

    class Finished(Exception):
        pass

    def claim():
        job = next(jobs, None)
        if job is None:
            raise Finished
        if job == 3:
            return {"id": job}  # storage outage before any audio is available
        return {"id": job, "ranges": "[[0,10000]]"}

    async def process(span):
        if span["id"] == 3:
            raise store.Unreachable("offline")
        cache = span.setdefault("_blocks", {})
        seen.append(cache.get("window"))
        cache["window"] = {(0, SR): span["id"]}
        raise asr.ASRError("busy")

    monkeypatch.setattr(compute, "REMOTE", None)
    monkeypatch.setattr(late_store, "claim", claim)
    monkeypatch.setattr(late_store, "unreachable", lambda *args, **kwargs: None)
    monkeypatch.setattr(late_store, "queue_summaries", lambda: None)
    monkeypatch.setattr(late, "process", process)
    with pytest.raises(Finished):
        anyio.run(late.processor)
    assert seen == [None, None, {(0, SR): 1}, {(0, SR): 2}]
