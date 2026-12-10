"""DRAFT_ENGINE qwen-stream: while a page watches, the draft stream's audio goes to one streaming session as it comes;
each sentence the engine ends is a draft row at once, the sentence still being said goes to the pages as `partial`; a
session the server ends starts again from the end of the last draft row, nothing drafted twice or lost. A session opens
only with audio to send and is finished once none came for STREAM_IDLE_S: a phone with its screen off sends a minute
at once, and the service fails a session given no audio for 23 s. The pipeline and audio store of test_backlog, a fake
streaming engine that hears its tones. The session's audio goes uncompressed."""
import datetime as dt
import json
import math
import re
import time

import anyio
import numpy as np
import websockets

from alldayrec import asr
from alldayrec import db
from alldayrec import device_pipeline
from alldayrec import qwen_stream
from alldayrec import ws
from alldayrec.tenant import T
from test_backlog import DEVICE, SR, flac, hear, heard, rig, save, st, tone


class FakeSession:
    """Every tone in the audio sent is a sentence: partial while the audio still ends in it, final once 0.5 s of quiet
    follows it (or the task is finished). The first session ends after its first final sentence, as a server closing
    a connection would (ends_first); a session given no audio for idle_s fails, as the service's do after 23 s."""
    opened: list = []
    ends_first, idle_s = True, math.inf

    async def __aenter__(self):
        self.pcm, self.done, self.new = bytearray(), False, anyio.Event()
        FakeSession.opened.append(self)
        return self

    async def __aexit__(self, *exc):
        pass

    async def send(self, pcm: bytes):
        self.pcm += pcm
        self.new.set()

    async def finish(self):
        self.done = True
        self.new.set()

    async def results(self):
        n = 0
        while True:
            with anyio.move_on_after(self.idle_s) as idle:
                await self.new.wait()
            if idle.cancelled_caught:
                raise RuntimeError(f"qwen stream: CLIENT_ERROR request timeout after {self.idle_s} seconds.")
            self.new = anyio.Event()
            x = np.frombuffer(bytes(self.pcm), np.int16)
            for g in heard(x)[n:]:
                ended = self.done or len(x) / SR - g["end_ms"] / 1000 >= 0.5
                yield {"start_ms": g["start_ms"], "end_ms": g["end_ms"], "text": g["text"], "final": ended}
                if not ended:
                    break
                n += 1
                if self.ends_first and len(FakeSession.opened) == 1:
                    return
            if self.done:
                return


def test_stream_drafts(tmp_path, monkeypatch):
    async def never(x, partial=None):  # the final layer stays out of the way: drafts only
        await anyio.sleep_forever()
    rig(tmp_path, monkeypatch, never)
    monkeypatch.setattr(asr, "DRAFT_ENGINE", "qwen-stream")
    monkeypatch.setattr(qwen_stream, "Session", FakeSession)
    FakeSession.opened = []
    pushed = []

    async def broadcast(msg):
        pushed.append(msg)
    monkeypatch.setattr(ws, "broadcast", broadcast)
    n = 4  # tones 7..10, 2 s each with 3 s of quiet after, in 1 s pieces as an app in front sends them
    now = np.concatenate([np.concatenate([tone(7 + j, 2), np.zeros(3 * SR, np.int16)]) for j in range(n)])
    pieces = [flac(now[k * SR:(k + 1) * SR]) for k in range(len(now) // SR)]
    live0 = dt.datetime.fromtimestamp(round(time.time()) + 2)

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            for k, body in enumerate(pieces):
                await anyio.sleep(live0.timestamp() + k + 1 - time.time())
                await anyio.to_thread.run_sync(save, live0 + dt.timedelta(seconds=k), body)
            for _ in range(20):
                if len(st().drafts) >= n:
                    break
                await anyio.sleep(0.5)
            drafts = db.drafts("", None, DEVICE)
            assert [r["text"] for r in drafts] == [str(7 + j) for j in range(n)], drafts
            assert all(r["engine"] == "qwen-stream" and r["state"] == "draft" for r in drafts)
            starts = [dt.datetime.fromisoformat(r["start"]) for r in drafts]
            assert all(abs((s - live0).total_seconds() - 5 * j) < 0.3 for j, s in enumerate(starts)), starts  # on the audio's clock
            assert len(FakeSession.opened) >= 2, "the session the server ended was opened again"
            started = [e["text"] for e in T().events if "开始出初稿" in e["text"]]
            assert len(started) == 1 and re.fullmatch(rf"{DEVICE}：页面在看，开始出初稿（实时流，从 \d\d:\d\d:\d\d 起）", started[0]), started
            partial = [m["row"]["text"] for m in pushed if m["type"] == "partial" and m["row"]]
            assert set(partial) <= {str(7 + j) for j in range(n)} and partial, pushed
            tg.cancel_scope.cancel()

    anyio.run(run)


def test_stream_idle(tmp_path, monkeypatch):
    """Time at a tenth (a session finished after 3 s without audio, the service's limit 5.5 s, a phone with its screen
    off sending 8 s at once, a device recording for 12 s after its newest audio): 1 s pieces in front go to one session;
    then each burst to a session of its own that we finish once it is heard, with only the burst in it; no session
    while no audio comes; none fails; every tone a draft row."""
    async def never(x, partial=None):
        await anyio.sleep_forever()
    rig(tmp_path, monkeypatch, never)
    monkeypatch.setattr(asr, "DRAFT_ENGINE", "qwen-stream")
    monkeypatch.setattr(qwen_stream, "Session", FakeSession)
    monkeypatch.setattr(FakeSession, "ends_first", False)
    monkeypatch.setattr(FakeSession, "idle_s", 5.5)
    monkeypatch.setattr(device_pipeline, "STREAM_IDLE_S", 3)
    monkeypatch.setattr(device_pipeline, "LIVE_AUDIO_S", 12)
    FakeSession.opened = []

    async def broadcast(msg):
        pass
    monkeypatch.setattr(ws, "broadcast", broadcast)
    quiet = lambda s: np.zeros(int(s * SR), np.int16)
    front = np.concatenate([tone(7, 2), quiet(1), tone(8, 2), quiet(1)])
    live0 = dt.datetime.fromtimestamp(round(time.time()) + 2)
    pieces = [(k, k + 1, flac(front[k * SR:(k + 1) * SR])) for k in range(6)]  # (audio start, arrival, body) in s from live0
    pieces += [(6 + 8 * j, 14 + 8 * j, flac(np.concatenate([quiet(2), tone(9 + j, 2), quiet(4)]))) for j in range(2)]

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            for start, at, body in pieces:
                await anyio.sleep(live0.timestamp() + at - time.time())
                await anyio.to_thread.run_sync(save, live0 + dt.timedelta(seconds=start), body)
            await anyio.sleep(live0.timestamp() + 22 + 9 - time.time())
            assert st().drafting, "the device still records: a session could open"
            await anyio.sleep(live0.timestamp() + 22 + 12 + 1.5 - time.time())
            assert [r["text"] for r in db.drafts("", None, DEVICE)] == ["7", "8", "9", "10"]
            assert [len(s.pcm) / 2 / SR for s in FakeSession.opened] == [6, 8, 8]
            assert all(s.done for s in FakeSession.opened)
            calls = db.conn().execute("SELECT error FROM calls WHERE kind = 'draft'").fetchall()
            assert [c["error"] for c in calls] == [None] * 3, calls
            assert len(st().latency) == 4, "counted over the watch, not per session"
            tg.cancel_scope.cancel()

    anyio.run(run)


class DownSession(FakeSession):
    """FakeSession that fails to open while `down` (the first `down` sessions; math.inf: all), as an account in arrears
    does (11-29)."""
    down = math.inf

    async def __aenter__(self):
        await super().__aenter__()
        if len(FakeSession.opened) <= self.down:
            raise RuntimeError("qwen stream: Arrearage Access denied, please make sure your account is in good standing.")
        return self


def stream_down(tmp_path, monkeypatch, caplog, window):
    """test_stream_drafts' world with DownSession: the final layer's engine (window drafts try it first) and
    ENGINE_FALLBACK `fb` as given (window: [engine, fb]), sessions retried after 3 s; the tones and their times."""
    rig(tmp_path, monkeypatch, window[0])
    monkeypatch.setattr(asr, "DRAFT_ENGINE", "qwen-stream")
    monkeypatch.setattr(asr, "ENGINE_FALLBACK", "fb")
    monkeypatch.setitem(asr.PROVIDERS, "fb", window[1])
    monkeypatch.setattr(qwen_stream, "Session", DownSession)
    monkeypatch.setattr(FakeSession, "ends_first", False)
    monkeypatch.setattr(device_pipeline, "STREAM_RETRY_S", 3)
    FakeSession.opened = []
    caplog.set_level("INFO", "live")

    async def broadcast(msg):
        pass
    monkeypatch.setattr(ws, "broadcast", broadcast)
    n = 4
    now = np.concatenate([np.concatenate([tone(7 + j, 2), np.zeros(3 * SR, np.int16)]) for j in range(n)])
    return [flac(now[k * SR:(k + 1) * SR]) for k in range(len(now) // SR)], dt.datetime.fromtimestamp(round(time.time()) + 2)


async def feed(pieces, live0):
    for k, body in enumerate(pieces):
        await anyio.sleep(live0.timestamp() + k + 1 - time.time())
        await anyio.to_thread.run_sync(save, live0 + dt.timedelta(seconds=k), body)


def draft_calls() -> list[tuple[str, bool]]:
    return [(c["engine"], c["error"] is None) for c in db.conn().execute("SELECT engine, error FROM calls WHERE kind = 'draft' ORDER BY rowid")]


def logged(caplog, words: str) -> int:
    return sum(words in r.getMessage() for r in caplog.records)


async def arrears(x, partial=None):
    raise RuntimeError("qwen HTTP 402: Arrearage")


def test_stream_down_drafts_by_window(tmp_path, monkeypatch, caplog):
    """Sessions failing (the account in arrears): the drafts come from draft passes by ENGINE_FALLBACK alone, never
    the final layer's engine first (the same account), every try in the calls table; no session tried again before
    STREAM_RETRY_S, however many passes ran; the switch said once in the log."""
    pieces, live0 = stream_down(tmp_path, monkeypatch, caplog, [arrears, hear])
    monkeypatch.setattr(device_pipeline, "STREAM_RETRY_S", 100)

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            await feed(pieces, live0)
            for _ in range(20):
                if len(db.drafts("", None, DEVICE)) >= 4:
                    break
                await anyio.sleep(0.5)
            drafts = db.drafts("", None, DEVICE)
            assert [r["text"] for r in drafts] == ["7", "8", "9", "10"], drafts
            assert all(r["engine"] == "fb" and r["state"] == "draft" for r in drafts), drafts
            calls = draft_calls()
            stream = [ok for e, ok in calls if e == "qwen-stream"]
            assert stream == [False], calls  # the one that failed: none again within STREAM_RETRY_S
            assert ("fb", True) in calls and {e for e, _ in calls} == {"qwen-stream", "fb"}, calls
            assert logged(caplog, "draft stream down") == 1 and logged(caplog, "draft stream back") == 0
            tg.cancel_scope.cancel()

    anyio.run(run)


def test_stream_back_takes_drafts_back(tmp_path, monkeypatch, caplog):
    """The first session fails: draft passes draft until the next session, STREAM_RETRY_S later, works and takes the
    drafts back; every tone a draft once, in order; down and back once each in the log."""
    pieces, live0 = stream_down(tmp_path, monkeypatch, caplog, [arrears, hear])
    monkeypatch.setattr(DownSession, "down", 1)

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            await feed(pieces, live0)
            for _ in range(20):
                if len(db.drafts("", None, DEVICE)) >= 4:
                    break
                await anyio.sleep(0.5)
            drafts = db.drafts("", None, DEVICE)
            assert [r["text"] for r in drafts] == ["7", "8", "9", "10"], drafts
            engines = [r["engine"] for r in drafts]
            assert engines[0] == "fb" and engines[-1] == "qwen-stream" and engines == sorted(engines), engines  # fb ... then qwen-stream
            assert len(FakeSession.opened) >= 2
            assert logged(caplog, "draft stream down") == 1 and logged(caplog, "draft stream back") == 1
            tg.cancel_scope.cancel()

    anyio.run(run)


def test_stream_and_window_down(tmp_path, monkeypatch, caplog):
    """Sessions and ENGINE_FALLBACK failing: no drafts, the pipeline goes on, sessions and draft passes tried again
    and again (by the fallback alone), the error in the device's draft state; down said once."""
    pieces, live0 = stream_down(tmp_path, monkeypatch, caplog, [arrears, arrears])

    async def run():
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEVICE)
            await feed(pieces, live0)
            await anyio.sleep(3)
            assert db.drafts("", None, DEVICE) == []
            calls = draft_calls()
            assert not any(ok for _, ok in calls), calls
            assert sum(e == "qwen-stream" for e, _ in calls) >= 3, calls
            assert sum(e == "fb" for e, _ in calls) >= 2 and {e for e, _ in calls} == {"qwen-stream", "fb"}, calls
            assert "Arrearage" in st().draft["error"], st().draft
            assert logged(caplog, "draft stream down") == 1
            tg.cancel_scope.cancel()  # the pipeline still runs: a part that ended would have ended it, and this test

    anyio.run(run)


def test_session_no_deflate(monkeypatch):
    """No permessage-deflate on the session: deflating a page's first DRAFT_BACK_S of PCM in one send held the event
    loop up to 0.76 s (10-24), for 13-40 % fewer bytes."""
    got = {}

    class Peer:
        async def send(self, m):
            pass

        async def recv(self):
            return json.dumps({"header": {"event": "task-started"}})

        async def close(self):
            pass

    async def connect(url, **kw):
        got.update(kw)
        return Peer()
    monkeypatch.setattr(websockets, "connect", connect)
    monkeypatch.setenv("DASHSCOPE_API_KEY", "k")

    async def run():
        async with qwen_stream.Session():
            pass
    anyio.run(run)
    assert "compression" in got and got["compression"] is None, got
