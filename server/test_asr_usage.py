"""Count submitted recognition jobs, without sending any audio or relying on an actual provider."""
import json
from types import SimpleNamespace

import anyio
import httpx2
import numpy as np
import pytest
import websockets

from alldayrec import asr, assemblyai_asr, db, net, qwen_asr, qwen_stream, routes_api, stepfun_asr, volc_asr
from test_volc_asr import Peer, install


@pytest.fixture(autouse=True)
def isolated(tmp_path, monkeypatch):
    db.open_db(tmp_path / "calls.db")
    monkeypatch.setattr(asr, "ENGINE_FALLBACK", "")
    monkeypatch.setattr(asr, "SQUEEZE_KEEP_S", 0.0)
    monkeypatch.setattr(asr, "refused_at", {})
    monkeypatch.setattr(asr, "REJECTED", {})
    monkeypatch.setattr(asr, "hotwords", lambda *args: ["Demo"])
    monkeypatch.setattr(assemblyai_asr, "POLL_S", 0)
    monkeypatch.setattr(assemblyai_asr, "RETRY_BASE_S", 0)
    monkeypatch.setattr(qwen_asr, "POLL_S", 0)
    monkeypatch.setattr(net, "TRANSPORT", httpx2.MockTransport(lambda req: pytest.fail("unexpected HTTP")))
    monkeypatch.setattr(websockets, "connect", lambda *a, **kw: pytest.fail("unexpected WebSocket"))


def transcribe(engine):
    return anyio.run(asr.engine_segs, np.zeros(16000, np.int16), [], None, engine)


def usage():
    return [json.loads(row[0]) for row in db.conn().execute("SELECT providers FROM call_usage ORDER BY rowid")]


@pytest.mark.parametrize("engine,key", [("assemblyai", "ASSEMBLYAI_API_KEY"), ("qwen", "DASHSCOPE_API_KEY"),
                                        ("stepfun-sse", "STEPFUN_API_KEY"), ("volc", "VOLC_ASR_KEY")])
def test_missing_configuration_is_not_a_submission(monkeypatch, engine, key):
    monkeypatch.delenv(key, raising=False)
    with pytest.raises(RuntimeError):
        transcribe(engine)
    assert usage() == [[]]
    assert db.usage_totals(0)["submitted_ms"] == 0
    assert asr._submissions.get() is None


@pytest.mark.parametrize("failure", ["upload", "submit", "poll", None])
def test_assemblyai_retry_budget_and_hotwords(monkeypatch, failure):
    monkeypatch.setenv("ASSEMBLYAI_API_KEY", "k")
    attempts = []

    def handler(req):
        path = req.url.path
        if path == "/v2/upload":
            return httpx2.Response(503 if failure == "upload" else 200, json={"upload_url": "audio"})
        if path == "/v2/transcript":
            attempts.append("keyterms_prompt" in json.loads(req.content))
            if failure == "submit" or len(attempts) == 1:
                return httpx2.Response(503)
            if attempts[-1]:
                return httpx2.Response(400)
            return httpx2.Response(200, json={"id": "job"})
        assert req.method == "GET" and path == "/v2/transcript/job"
        return httpx2.Response(503 if failure == "poll" else 200, json={"status": "completed"})

    monkeypatch.setattr(net, "TRANSPORT", httpx2.MockTransport(handler))
    if failure:
        with pytest.raises(RuntimeError):
            transcribe("assemblyai")
    else:
        assert transcribe("assemblyai") == []
    assert attempts == ([] if failure == "upload" else [True] * (assemblyai_asr.MAX_RETRIES + 1)
                        if failure == "submit" else [True, True, False])
    assert usage() == [["assemblyai"] * len(attempts)]
    assert db.usage_totals(0)["submitted_ms"] == len(attempts) * 1000


@pytest.mark.parametrize("upload_fails", [True, False])
def test_qwen_policy_upload_and_poll_are_not_recognition(monkeypatch, upload_fails):
    monkeypatch.setenv("DASHSCOPE_API_KEY", "k")
    attempts = []

    def handler(req):
        path = req.url.path
        if path.endswith("/uploads"):
            return httpx2.Response(200, json={"data": dict(upload_host="https://example.test/audio", upload_dir="x",
                oss_access_key_id="x", signature="x", policy="x", x_oss_object_acl="x", x_oss_forbid_overwrite="x")})
        if path == "/audio":
            return httpx2.Response(503 if upload_fails else 200)
        if path.endswith("/transcription"):
            attempts.append("vocabulary" in json.loads(req.content)["parameters"])
            return httpx2.Response(400 if attempts[-1] else 200, json={"output": {"task_id": "job"}})
        assert req.method == "GET" and path.endswith("/tasks/job")
        return httpx2.Response(200, json={"output": {"task_status": "FAILED", "code": qwen_asr.NOTHING_SAID[0]}})

    monkeypatch.setattr(net, "TRANSPORT", httpx2.MockTransport(handler))
    if upload_fails:
        with pytest.raises(RuntimeError):
            transcribe("qwen")
    else:
        assert transcribe("qwen") == []
    assert attempts == ([] if upload_fails else [True, False])
    assert usage() == [["qwen"] * len(attempts)]


def test_combined_file_retry_and_stream_retry_have_one_operation(monkeypatch):
    monkeypatch.setenv("STEPFUN_API_KEY", "k")
    monkeypatch.setenv("ASR_SERVICE_BASIC_AUTH", "u:p")
    monkeypatch.setenv("ASR_SERVICE_URL", "https://example.test")
    jobs, hints = [], []

    async def encode(*a, **kw):
        return SimpleNamespace(stdout=b"OggS")

    async def upload(*a):
        return "audio"

    def handler(req):
        if str(req.url) == stepfun_asr.URL:
            hints.append("hotwords" in json.loads(req.content)["audio"]["input"]["transcription"])
            return httpx2.Response(400 if hints[-1] else 200, content=b'data: {"type":"transcript.text.done"}\n\n')
        if req.method == "POST":
            jobs.append(json.loads(req.content)["model"])
            return httpx2.Response(200, json={"job_id": str(len(jobs))})
        if req.url.path == "/jobs/1":
            return httpx2.Response(200, json={"status": "FAILED", "error": "risk"})
        return httpx2.Response(200, json={"status": "COMPLETED", "segments": []})

    monkeypatch.setattr(anyio, "run_process", encode)
    monkeypatch.setattr(asr, "upload", upload)
    monkeypatch.setattr(net, "TRANSPORT", httpx2.MockTransport(handler))
    assert transcribe("stepfun") == []
    assert hints == [True, False] and jobs == list(asr.FILE_MODELS[:2])
    providers, = usage()
    assert sorted(providers) == ["doubao-file", "stepaudio-file", "stepfun-sse", "stepfun-sse"]
    stats = db.usage_totals(0)
    assert (stats["operations"], stats["calls"], stats["attempts"], stats["submitted_ms"]) == (1, 1, 4, 4000)


def test_volc_connect_is_not_a_job_and_pcm_packets_are_not_retries(monkeypatch):
    monkeypatch.setenv("VOLC_ASR_KEY", "k")
    def unavailable(*a, **kw):
        raise TimeoutError()
    monkeypatch.setattr(websockets, "connect", unavailable)
    with pytest.raises(RuntimeError):
        transcribe("volc")
    peer = Peer()
    install(monkeypatch, peer)
    transcribe("volc")
    assert len(peer.sent) > 2 and usage() == [[], ["volc"]]


@pytest.mark.parametrize("cut_short", [False, True])
def test_volc_counts_only_packets_sent_after_hotword_retry(monkeypatch, cut_short):
    class Refused(Peer):
        async def recv(self):
            raise RuntimeError("invalid parameter")

    class Interrupted(Peer):
        async def send(self, wire):
            if len(self.sent) == 2:  # handshake and first audio packet were sent
                raise TimeoutError()
            await super().send(wire)

    monkeypatch.setenv("VOLC_ASR_KEY", "k")
    peers = iter([Refused(), Interrupted() if cut_short else Peer()])
    monkeypatch.setattr(websockets, "connect", lambda *a, **kw: next(peers))
    if cut_short:
        with pytest.raises(RuntimeError):
            transcribe("volc")
    else:
        transcribe("volc")
    assert usage() == [["volc", "volc"]]
    assert db.usage_totals(0)["submitted_ms"] == (volc_asr.PACKET_MS if cut_short else 1000)


@pytest.mark.parametrize("failure", ["connect", "partial", None])
def test_voice_stream_tracks_run_tasks_and_only_sent_pcm(monkeypatch, failure):
    monkeypatch.setenv("DASHSCOPE_API_KEY", "k")
    monkeypatch.setattr(asr, "DRAFT_ENGINE", "qwen-stream")
    monkeypatch.setattr(asr, "ENGINE", "local")
    raw = b"\0" * 48000
    tasks = []

    async def fallback(samples):
        return []

    class Peer:
        def __init__(self):
            self.finished = anyio.Event()
            self.packets = 0

        async def send(self, message):
            if isinstance(message, bytes):
                self.packets += 1
                if failure == "partial" and self.packets == 2:
                    raise TimeoutError()
            elif json.loads(message)["header"]["action"] == "run-task":
                tasks.append("vocabulary" in json.loads(message)["payload"]["parameters"])
            else:
                self.finished.set()

        async def recv(self):
            return json.dumps({"header": {"event": "task-failed", "error_code": "invalid parameter"}
                               if tasks[-1] else {"event": "task-started"}})

        async def __aiter__(self):
            await self.finished.wait()
            yield json.dumps({"header": {"event": "task-finished"}})

        async def close(self):
            pass

    async def connect(*args, **kwargs):
        if failure == "connect":
            raise TimeoutError()
        return Peer()

    class Page:
        messages = iter([{"type": "websocket.receive", "bytes": raw}, {"type": "websocket.receive", "text": '{"type":"end"}'}])

        async def accept(self):
            pass

        async def receive(self):
            return next(self.messages)

        async def send_json(self, answer):
            assert answer["type"] == "final"

        async def close(self):
            pass

    monkeypatch.setattr(asr.local_asr, "transcribe", fallback)
    monkeypatch.setattr(qwen_stream.websockets, "connect", connect)
    anyio.run(routes_api.ask_voice_ws, Page())
    assert tasks == ([] if failure == "connect" else [True, False])
    assert usage() == [["qwen-stream"] * len(tasks)] + ([[]] if failure else [])
    stats = db.usage_totals(0)
    assert stats["operations"] == 1
    assert stats["submitted_ms"] == {"connect": 0, "partial": 1000, None: 1500}[failure]
