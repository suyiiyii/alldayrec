"""Bailian qwen-audio-3.1-asr-flash-streaming over a WebSocket, for the draft layer (DRAFT_ENGINE=qwen-stream): audio in
as it comes, each sentence back as it grows and once it ends. On the GT cases (2026-10-19, home case in real time) the
words came ~0.3 s behind the audio and a sentence's final text ~1.1 s after it ended (p90 2.1 s); billed by tokens,
¥0.25 an hour of audio sent.
"""
import json
import os
import uuid

import websockets

from alldayrec import asr
from alldayrec import qwen_asr, tenant

MODEL = "qwen-audio-3.1-asr-flash-streaming"
URL = "wss://dashscope.aliyuncs.com/api-ws/v1/inference"
PCM_BYTES_PER_S = 16_000 * 2  # 16 kHz int16
FRAME = PCM_BYTES_PER_S  # bytes in one message


def usage(session, duration):
    """A refused run-task has no audio. Count only PCM frames handed off on the accepted session."""
    return dict(attempts=getattr(session, "attempts", None), sent_s=getattr(session, "sent_seconds", duration))


class Session:
    """One recognition task: send(pcm) as the audio comes, finish() when no more comes; results() yields each sentence
    as it changes, {start_ms, end_ms, text, final}, ms since the first sample sent, until the task has finished.
    Raises on task-failed and on a connection closed before the task finished."""

    def __init__(self):
        self.attempts = []
        self.sent_seconds = 0.0

    async def __aenter__(self):
        return await asr.hinted("qwen-stream", URL, self.start, qwen_asr.HOTWORDS, qwen_asr.fits)  # the file job's hotwords

    async def start(self, words):
        self.task = uuid.uuid4().hex
        # no permessage-deflate: PCM hardly compresses, and deflating a page's first 300 s in one send held the event loop up to 0.76 s
        self.ws = await websockets.connect(URL, additional_headers={"Authorization": f"Bearer {os.environ['DASHSCOPE_API_KEY']}"}, max_size=None,
                                           compression=None)
        request = json.dumps({"header": {"action": "run-task", "task_id": self.task, "streaming": "duplex"}, "payload": {
            "task_group": "audio", "task": "asr", "function": "recognition", "model": MODEL,
            "parameters": {"format": "pcm", "sample_rate": 16000, "language_hints": ["zh", "en"],
                           **({"vocabulary": dict.fromkeys(words, qwen_asr.WEIGHT)} if words else {})}, "input": {}}})
        try:
            await tenant.require_processing()
        except BaseException:
            await self.ws.close()
            raise
        self.attempts.append("qwen-stream")
        await self.ws.send(request)
        m = json.loads(await self.ws.recv())
        if m["header"]["event"] != "task-started":
            await self.ws.close()
            raise RuntimeError(f"qwen stream: {m['header'].get('error_code')} {m['header'].get('error_message')}")
        return self

    async def __aexit__(self, *exc):
        await self.ws.close()

    async def send(self, pcm: bytes):
        for k in range(0, len(pcm), FRAME):
            packet = pcm[k:k + FRAME]
            await tenant.require_processing()
            await self.ws.send(packet)
            self.sent_seconds += len(packet) / PCM_BYTES_PER_S

    async def finish(self):
        await self.ws.send(json.dumps({"header": {"action": "finish-task", "task_id": self.task, "streaming": "duplex"}, "payload": {"input": {}}}))

    async def results(self):
        async for raw in self.ws:
            m = json.loads(raw)
            event = m["header"]["event"]
            if event == "task-finished":
                return
            if event == "task-failed":
                raise RuntimeError(f"qwen stream: {m['header'].get('error_code')} {m['header'].get('error_message')}")
            s = m.get("payload", {}).get("output", {}).get("sentence") or {}
            if event != "result-generated" or s.get("heartbeat") or s.get("begin_time") is None:
                continue
            end = s.get("end_time") or (s.get("words") or [{}])[-1].get("end_time") or s["begin_time"]
            yield {"start_ms": s["begin_time"], "end_ms": end, "text": s.get("text", ""), "final": bool(s.get("sentence_end"))}
        raise RuntimeError("qwen stream: connection closed before the task finished")
