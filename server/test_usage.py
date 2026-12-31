"""Count operations, endpoint calls and submissions independently, without any live provider."""
import json
from types import SimpleNamespace
import urllib.error

import anyio
import numpy as np
import pytest

from alldayrec import model_client
from alldayrec import asr, db, net, routes_upload, tenant


@pytest.fixture
def configured(tmp_path, monkeypatch):
    current = db.open_db(tmp_path / "account.db")
    base = "https://chat.example.invalid/v1"
    for k, v in dict(LLM_BASE_URL=base, LLM_API_KEY="test", LLM_MODEL="test",
                     LLM_FALLBACK_BASE_URL=base + "-backup", LLM_FALLBACK_API_KEY="test",
                     LLM_FALLBACK_MODEL="other").items():
        monkeypatch.setenv(k, v)
    current.chat_options = tenant.ChatOptions((base,), (("X-Demo", "present"),), 2)
    return current


def test_retry_and_fallback_are_one_operation(configured, monkeypatch):
    seen = []
    async def request(method, url, timeout, **kwargs):
        seen.append((url, kwargs))
        if len(seen) < 3:
            raise urllib.error.URLError("temporary")
        return SimpleNamespace(content=json.dumps({"usage": {"prompt_tokens": 11, "completion_tokens": 3}}).encode())
    monkeypatch.setattr(net, "request", request)
    anyio.run(model_client.call, [{"role": "user", "content": "private words"}])
    assert len(seen) == 3 and "X-Demo" not in seen[-1][1]["headers"]
    stats = db.usage_totals(0)
    assert (stats["operations"], stats["calls"], stats["attempts"], stats["failures"]) == (1, 2, 3, 1)
    assert stats["input_tokens"] == 11 and stats["output_tokens"] == 3
    assert db.usage_totals(0, stats["first_ms"])["operations"] == 0
    assert "private words" not in str(list(map(tuple, db.conn().execute("SELECT * FROM call_usage"))))
    assert anyio.run(routes_upload.calls, "2000-01-01")["usage"] == stats
    another = db.open_db(configured.data / "another.db")
    assert another.chat_options is None and db.usage_totals(0)["calls"] == 0


def test_stream_with_visible_content_is_never_replayed(configured, monkeypatch):
    requests, pieces = [], []
    async def lines(method, url, timeout, **kwargs):
        requests.append(url)
        yield 'data: {"choices":[{"delta":{"content":"hello"}}]}'
        raise urllib.error.URLError("disconnected")
    async def delta(value):
        pieces.append(value)
    monkeypatch.setattr(net, "lines", lines)
    with pytest.raises(urllib.error.URLError):
        anyio.run(lambda: model_client.call([], on_delta=delta))
    assert len(requests) == 1 and pieces == ["hello"]
    assert db.usage_totals(0)["attempts"] == 1


def test_parallel_asr_jobs_and_fallback_share_only_their_own_operation(configured, monkeypatch):
    async def provider(samples, partial):
        async def send(name):
            await anyio.sleep(0)
            asr._submitted(name)
        async with anyio.create_task_group() as group:
            group.start_soon(send, "file")
            group.start_soon(send, "stream")
        raise TimeoutError()
    async def retry(samples, partial):
        asr._submitted("second")
        return []
    monkeypatch.setattr(asr, "PROVIDERS", {"dual": provider, "backup": retry})
    monkeypatch.setattr(asr, "ENGINE_FALLBACK", "backup")
    monkeypatch.setattr(asr, "SQUEEZE_KEEP_S", 0.0)
    async def run():
        async with anyio.create_task_group() as tg:
            for _ in range(2):
                tg.start_soon(asr.engine_segs, np.zeros(16000, dtype=np.int16), [], None, "dual")
    anyio.run(run)
    stats = db.usage_totals(0)
    assert (stats["operations"], stats["calls"], stats["attempts"]) == (2,4,6)
    assert stats["submitted_ms"] == 6000
    assert asr._submissions.get() is None


def test_rate_limited_ask_retries_one_logical_turn(configured, monkeypatch):
    from alldayrec import ask
    sent = []
    async def request(method, url, timeout, **kwargs):
        payload = json.loads(kwargs["content"])
        assert "_operation" not in payload
        sent.append(url)
        if len(sent) == 1:
            raise urllib.error.HTTPError(url, 429, "busy", {"Retry-After": "0"}, None)
        return SimpleNamespace(content=b'{"usage":{"prompt_tokens":8}}')
    monkeypatch.delenv("LLM_FALLBACK_BASE_URL")
    monkeypatch.setattr(net, "request", request)
    anyio.run(ask.call, [])
    stats = db.usage_totals(0)
    assert (stats["operations"], stats["attempts"], stats["calls"], stats["input_tokens"]) == (1,2,2,8)


def test_usage_operator_read_only_calendar_range(configured):
    import sqlite3
    from contextlib import closing

    db.add_call("voice", "qwen-stream", None, 5, sent_s=2.5, attempts=["first", "second"])
    first = db.usage_totals(0)
    assert first["submitted_ms"] == 2500 and first["attempts"] == 2
    stamp = first["first_ms"]
    with closing(sqlite3.connect(configured.db.as_uri() + "?mode=ro", uri=True)) as source:
        db.open_db(configured.data / "second.db")
        assert not db.usage_totals(0)["operations"]
        assert db.usage_totals(stamp, stamp + 1, connection=source) == first
        assert not db.usage_totals(0, stamp, connection=source)["calls"]
