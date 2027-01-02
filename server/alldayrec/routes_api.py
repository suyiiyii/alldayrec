"""The pages' API: the live analyses, the status, the language, days and conversations, search and ask, the MCP
endpoint, recaps and todos, tags, feedback and summaries redone."""
import datetime as dt
import json
import logging
import math
import time
import uuid
from typing import Annotated

import anyio
import anyio.to_thread
import numpy as np
from fastapi import APIRouter, BackgroundTasks, Depends, HTTPException, Query, Request, WebSocket, WebSocketDisconnect
from fastapi.responses import JSONResponse, Response, StreamingResponse

from alldayrec import account_time
from alldayrec import time_protocol as tp
from alldayrec import ask
from alldayrec import asr
from alldayrec import audio
from alldayrec import auth
from alldayrec import colocate
from alldayrec import db
from alldayrec import episodes
from alldayrec import live
from alldayrec import local_asr
from alldayrec import local_terms
from alldayrec import mcp_server
from alldayrec import mcp_links
from alldayrec import qwen_stream
from alldayrec import recap
from alldayrec import simultaneous
from alldayrec import sound_events
from alldayrec import split
from alldayrec import summary
from alldayrec import tenant
from alldayrec import threads
from alldayrec import ws
from alldayrec.core import conversation_rows, conversation_source, find_conversation, queue_summary, tag_counts
from alldayrec.monitor import status
from alldayrec.recap_schedule import write_recap
from alldayrec.tenant import T
from alldayrec.transcript import merge_drafts

log = logging.getLogger("live")
router = APIRouter()
VOICE_MAX_S = 61  # a spoken question (the page stops at 60 s)
VOICE_END_S = 10  # after the page let go, how long the stream has for its last words before the fallback hears it whole


@router.post("/api/asr/test")
async def test_asr():
    """Check the configured transcription service with a synthetic tone."""
    if auth.hide_operator_diagnostics() or asr.OPENAI not in asr.engines():
        raise HTTPException(404)
    await tenant.require_processing()
    return await asr.compatible().probe()


@router.get("/api/events")
async def events():
    return [] if auth.hide_operator_diagnostics() else T().events


@router.get("/api/live")
async def live_now():
    """Each device's live analysis of its open conversation."""
    clock = account_time.clock()
    return [clock.annotate(live.public(st.live)) for st in T().devices.values() if st.live]


@router.post("/api/live/{device}", dependencies=[Depends(tenant.processing_request)])
async def live_ask(device: str):
    """立即总结 (the live page's button): the device's live analysis now; 409 with why not."""
    st = T().devices.get(device)
    ask = st.ask if st else None  # none until its pipeline's task group is ready
    if not ask:
        raise HTTPException(404, "[no_pipeline] 没有这台设备的处理流程")
    if why := ask():
        raise HTTPException(409, why)
    return {"analyzing": True}


@router.get("/api/health")
async def health():
    """No token and no tenant (Tenants lets it through): for reverse proxies and docker-compose.yml's healthcheck."""
    return {"ok": True}


@router.get("/api/status")
async def status_now():
    return await anyio.to_thread.run_sync(status, limiter=threads.DB)


@router.get("/api/lang")
async def lang_get():
    """What the models write this tenant's summaries, recaps and answers in (tenant.py): {"lang": "zh"} or "en"."""
    return {"lang": T().lang}


@router.put("/api/lang")
async def lang_put(body: dict):
    """The language from the next model call on; existing summaries keep theirs (重新生成 rewrites one). Kept in the
    tenant's store: it outlasts a restart, over tenants.json's lang (or UI_LANG)."""
    if body.get("lang") not in tenant.LANGS:
        raise HTTPException(400, "lang is zh or en")
    db.put_kv("lang", body["lang"])
    T().lang = body["lang"]
    return {"lang": T().lang}


def _retention_view(body=None) -> dict:
    from alldayrec import client_extensions
    allowed = client_extensions.retention_options(client_extensions.read_config()) or list(db.AUDIO_RETENTION_DAYS_ALLOWED)
    days = (db.audio_retention_days() if body is None
            else db.set_audio_retention_days(body["audio_retention_days"], allowed=allowed))
    return {
        "audio_retention_days": days,
        "mode": "forever" if days is None else f"{days}d",
        "allowed": allowed,
    }


@router.get("/api/audio-retention")
async def audio_retention_get():
    """Tenant's original audio retention policy: null/'forever' (default) or an allowed day count."""
    return await anyio.to_thread.run_sync(_retention_view, limiter=threads.DB)


@router.put("/api/audio-retention")
async def audio_retention_put(body: dict):
    """Update tenant's original audio retention policy: null/'forever' (default) or an allowed day count."""
    if not isinstance(body, dict) or "audio_retention_days" not in body:
        raise HTTPException(400, "audio_retention_days is required")
    try:
        return await anyio.to_thread.run_sync(_retention_view, body, limiter=threads.DB)
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from None


@router.get("/api/timezone")
async def timezone_get():
    """Return this account's time zone and the instance zone used to interpret offset-free timestamps."""
    return account_time.clock().info()


@router.put("/api/timezone")
async def timezone_put(body: dict):
    """Set this account's IANA time zone. The latest valid client report wins without rewriting recordings."""
    try:
        return account_time.set_zone(body.get("timezone"))
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from None


From = Annotated[str | None, Query(alias="from")]


@router.get("/api/sentences")
async def sentences(date: str | None = None, start: From = None, to: str | None = None):
    """Final and draft rows starting in the requested half-open day or interval."""
    _, lo, hi = tp.bounds(date, start, to)
    clock = account_time.clock()
    drafts = db.drafts(lo, hi)
    rows = merge_drafts(db.sentences(lo, hi), drafts, {d: db.kv(f"finalized_to:{d}") for d in {r.get("source") for r in drafts}})
    return [clock.annotate(row) for row in rows]


@router.get("/api/conversations")
async def conversations(date: str | None = None, start: From = None, to: str | None = None):
    """Open and closed conversations by start in the requested day or interval."""
    _, lo, hi = tp.bounds(date, start, to)
    clock = account_time.clock()
    open_convs = [
        {**st.conversation, "state": "open"}
        for st in T().devices.values()
        if st.conversation and lo <= st.conversation["start"] < hi
    ]

    def _load():
        closed = db.conversations(lo, hi)
        if episodes.enabled():
            closed = episodes.fold_day_conversations(closed)
        return [clock.annotate(c) for c in sound_events.with_tags(closed + open_convs)]

    return await anyio.to_thread.run_sync(_load, limiter=threads.DB)


@router.get("/api/days")
async def days():
    """Days that have sentences, newest first."""
    return await anyio.to_thread.run_sync(lambda: [d for d, _ in account_time.clock().counts(sentences=True)], limiter=threads.DB)


@router.get("/api/calendar")
async def calendar():
    """Per day with sentences: closed conversations, their speech minutes and the sentence count, for the day picker
    and the calendar page."""
    def _load():
        clock = account_time.clock()
        out = {d: {"conversations": 0, "speech_min": 0.0, "sentences": n}
               for d, n in clock.counts(sentences=True)}
        for d, n, s in clock.counts():
            x = out.setdefault(d, {"conversations": 0, "speech_min": 0.0, "sentences": 0})
            x["conversations"], x["speech_min"] = n, round(s / 60, 1)
        return dict(sorted(out.items(), reverse=True))
    return await anyio.to_thread.run_sync(_load, limiter=threads.DB)


@router.get("/api/search")
async def search(response: Response, q: str = "", tag: str = "", who: str = "", after: str = "", before: str = "", limit: int = 30,
                 sound: str = "", sort: str = "", exact: int = 0, sources: bool = False, before_id: str = ""):
    """db.search; `before` is the start of the last one already shown. When q is non-empty, sort defaults to
    `relevance` (or `time`), and each conversation includes Top-2 `hits`. sound (music, vehicle, quiet): only those
    with that sound tag (sound_events.search; the tenant's sound off: ignored). When `sound` is set, `sort` is
    ignored and conversations are always scanned newest-first so `X-Searched-To` pagination stays exact. Looking at
    only so many conversations per call, it may stop before `limit`: then the header X-Searched-To is where it
    stopped, the `before` to go on with. In unfiltered timeline browsing, `sources=true` adds links to
    strongly matching parallel captures as `other_recordings`. Use `before_id` alongside `before` to page across tied starts."""
    after, before = tp.query_time(after), tp.query_time(before)
    if sort not in ("", "relevance", "time"):
        raise HTTPException(400, "sort is relevance or time")
    clock = account_time.clock()
    if sound and sound_events.model():
        if sound not in ("music", "vehicle", "quiet"):
            raise HTTPException(400, "sound is music, vehicle or quiet")
        cursor = {}
        cs, to = await anyio.to_thread.run_sync(
            lambda: sound_events.search(sound, q, tag, who, after, before, limit, True, sort=sort, exact=bool(exact),
                                        before_id=before_id, cursor=cursor),
            limiter=threads.DB,
        )
        if episodes.enabled():
            cs = await anyio.to_thread.run_sync(
                lambda: episodes.fold_day_conversations(cs, descending=True),
                limiter=threads.DB,
            )
        if to:
            response.headers["X-Searched-To"] = tp.instant(to) if tp.utc.get() else to
            if cursor:
                response.headers["X-Searched-Id"] = cursor["id"]
        return [clock.annotate(c) for c in cs]
    def load():
        timeline = sources and not (q or tag or who or after or sound)
        cards = episodes.search_with_episodes(
            q, tag, who, after, before, limit, local=True, sort=sort, exact=bool(exact), with_sound_tags=True,
            before_id=before_id if timeline or tp.utc.get() or before_id else None,
        )
        if timeline:
            cards = simultaneous.associate(cards)
        return [clock.annotate(c) for c in cards]

    return await anyio.to_thread.run_sync(load, limiter=threads.DB)


@router.get("/api/transcript/window")
async def transcript_window(
    conv_id: str | None = None,
    at: str | None = None,
    device: str | None = None,
    rowid: int | None = None,
    sentence_id: str | None = None,
    before_n: int = 5,
    after_n: int = 5,
    around_s: float | None = None,
):
    """Context window around a hit sentence or timestamp on a single device (db.context_window).
    When around_s is provided, time-based windowing (clamped to [0, 300] s) takes precedence over before_n/after_n."""
    if rowid is None and not sentence_id and not at and not conv_id:
        raise HTTPException(400, "one of rowid, sentence_id, at or conv_id is required")
    if before_n < 0 or after_n < 0:
        raise HTTPException(400, "before_n and after_n must be >= 0")
    if around_s is not None and (not math.isfinite(around_s) or around_s < 0):
        raise HTTPException(400, "around_s must be finite and >= 0")
    if at is not None:
        try:
            at = tp.local(at.strip()).isoformat()
            db._normalize_at(at)
        except (ValueError, OverflowError) as e:
            raise HTTPException(400, str(e)) from None
    try:
        return await anyio.to_thread.run_sync(
            lambda: db.context_window(
                conv_id=conv_id,
                at=at,
                device=device,
                before_n=before_n,
                after_n=after_n,
                around_s=around_s,
                rowid=rowid,
                sentence_id=sentence_id,
            ),
            limiter=threads.DB,
        )
    except db.AmbiguousSentence as exc:
        raise HTTPException(409, str(exc)) from exc


@router.get("/api/sounds/day")
async def sounds_day(date: str = "", start: From = None, to: str | None = None):
    """Sound event runs per device in the requested day or interval."""
    if not date and start is None:
        raise HTTPException(400, "missing day")
    _, lo, hi = tp.bounds(date, start, to)
    return await anyio.to_thread.run_sync(sound_events.day, lo, hi, limiter=threads.DB)


@router.post("/api/sounds/wrong")
async def sound_wrong(body: dict):
    """不对 on a sound event: {device, start_ms, end_ms, event, conv?} kept with its model (sound_events.wrong): {id}."""
    if not sound_events.model():
        raise HTTPException(404, "[no_sound] 环境声音没有打开")
    a, b = body.get("start_ms"), body.get("end_ms")
    if body.get("event") not in sound_events.EVENTS or not isinstance(body.get("device"), str) or not all(
            isinstance(x, int) and not isinstance(x, bool) for x in (a, b)) or a >= b:
        raise HTTPException(400, "device, start_ms < end_ms (unix ms) and event, one of " + ", ".join(sound_events.EVENTS))
    conv = body.get("conv") if isinstance(body.get("conv"), str) else None
    return {"id": sound_events.wrong(body["device"], a, b, body["event"], conv)}


@router.delete("/api/sounds/wrong/{wrong_id}")
async def sound_wrong_undo(wrong_id: int):
    """Take a 不对 back (撤销): its row deleted."""
    with db.tx() as c:
        if not c.execute("DELETE FROM sound_wrong WHERE id = ?", (wrong_id,)).rowcount:
            raise HTTPException(404, "no such mark")
    return {"ok": True}


@router.get("/api/sounds/wrong")
async def sound_wrongs():
    """Every 不对 on a sound event, oldest first (the export for the gold labels)."""
    return sound_events.wrongs()


def _parse_ask_body(body: dict) -> tuple[str, str]:
    q = (body.get("q") or "").strip()
    if not q or len(q) > 500:
        raise HTTPException(400, "empty or too long")
    mode = (body.get("mode") or "fast").strip()
    if mode not in ask.VALID_MODES:
        raise HTTPException(400, "invalid mode")
    return q, mode


async def _run_with_disconnect(request: Request, fn):
    """Run async `fn()` while watching `request.is_disconnected()`; client disconnect cancels `fn()` cleanly."""
    result = None
    exc: BaseException | None = None
    disconnected = False
    cancelled_exc = anyio.get_cancelled_exc_class()

    async with anyio.create_task_group() as tg:
        async def watch():
            nonlocal disconnected
            while True:
                if await request.is_disconnected():
                    disconnected = True
                    tg.cancel_scope.cancel()
                    return
                await anyio.sleep(0.1)

        async def work():
            nonlocal result, exc
            try:
                result = await fn()
            except cancelled_exc:
                raise
            except BaseException as e:
                exc = e
            finally:
                tg.cancel_scope.cancel()

        tg.start_soon(watch)
        tg.start_soon(work)

    if exc is not None:
        raise exc
    if disconnected:
        return None, True
    return result, False


def _sse_frame(event: str, payload: dict) -> str:
    return f"event: {event}\ndata: {json.dumps(payload, ensure_ascii=False)}\n\n"


SSE_PING_S = 15.0  # SSE keepalive comment interval to prevent reverse-proxy idle disconnects


def _wire_payload(data: dict) -> dict:
    if auth.hide_operator_diagnostics():
        data = tp.managed_view(data)
    if tp.utc.get():
        data = tp.convert(data)
    return data


@router.post("/api/ask", dependencies=[Depends(tenant.processing_request)])
async def ask_ai(body: dict, request: Request):
    """A question about my own past answered from this app's data (ask.py / ask_deep.py), in 2-35 s: {answer, sources, calls, usage, mode, suggest_deep}."""
    q, mode = _parse_ask_body(body)
    zone = account_time.viewer.get() or tp.zone(body)
    previous = account_time.viewer.set(zone)
    try:
        coro = (lambda: ask.ask(q)) if mode == "fast" else (lambda: ask.ask(q, mode=mode))
        res, disconnected = await _run_with_disconnect(request, coro)
        if disconnected:
            return Response(status_code=499)
        return res
    except HTTPException:
        raise
    except Exception as e:  # HTTP errors, timeouts
        log.warning("ask failed: %r", e)
        raise HTTPException(502, auth.provider_error("[llm_failed] 模型调用失败", e))
    finally:
        account_time.viewer.reset(previous)


@router.post("/api/ask/stream", dependencies=[Depends(tenant.processing_request)])
async def ask_ai_stream(body: dict, request: Request):
    """Streaming SSE endpoint for fast and multi-day deep ask (`progress`, `delta`, `done`, `error`), cancelling in-flight LLM calls on client disconnect."""
    q, mode = _parse_ask_body(body)
    zone = account_time.viewer.get() or tp.zone(body)
    use_utc = tp.utc.get()

    async def event_stream():
        prev_zone = account_time.viewer.set(zone)
        prev_utc = tp.utc.set(use_utc)
        send_ch, recv_ch = anyio.create_memory_object_stream(64)
        cancelled_exc = anyio.get_cancelled_exc_class()

        async def on_event(ev: dict):
            ev_type = ev.get("type") or "progress"
            payload = {k: v for k, v in ev.items() if k != "type"}
            try:
                await send_ch.send((ev_type, payload))
            except (anyio.ClosedResourceError, anyio.BrokenResourceError):
                pass

        try:
            async with anyio.create_task_group() as tg:
                async def watch():
                    while True:
                        if await request.is_disconnected():
                            tg.cancel_scope.cancel()
                            return
                        await anyio.sleep(0.1)

                async def work():
                    try:
                        res = await ask.ask(q, mode=mode, on_event=on_event)
                        await send_ch.send(("done", _wire_payload(res)))
                    except cancelled_exc:
                        raise
                    except Exception as e:
                        log.warning("ask stream failed: %r", e)
                        err_msg = auth.provider_error("[llm_failed] 模型调用失败", e)
                        try:
                            await send_ch.send(("error", {"error": err_msg}))
                        except (anyio.ClosedResourceError, anyio.BrokenResourceError):
                            pass
                    finally:
                        await send_ch.aclose()

                tg.start_soon(watch)
                tg.start_soon(work)
                async with recv_ch:
                    while True:
                        item = None
                        timed_out_ping = False
                        with anyio.move_on_after(SSE_PING_S) as ping_scope:
                            try:
                                item = await recv_ch.receive()
                            except anyio.EndOfStream:
                                break
                        if ping_scope.cancelled_caught:
                            timed_out_ping = True
                        if timed_out_ping:
                            yield ": ping\n\n"
                            continue
                        ev_type, payload = item
                        yield _sse_frame(ev_type, payload)
                tg.cancel_scope.cancel()
        finally:
            with anyio.CancelScope(shield=True):
                await send_ch.aclose()
                await recv_ch.aclose()
            account_time.viewer.reset(prev_zone)
            tp.utc.reset(prev_utc)

    return StreamingResponse(
        event_stream(),
        media_type="text/event-stream",
        headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
    )


@router.post("/api/ask/live/{device}", dependencies=[Depends(tenant.processing_request)])
async def ask_live(device: str, body: dict, tasks: BackgroundTasks):
    """A question said to the device (its button held, then let go) between `start` and `end`, unix ms on the clock of
    its /api/chunks pieces: {id} at once; its words are taken from the device's live transcript, the answer streamed
    on /ws as type `ask` (ask.live)."""
    try:
        lo, hi = (dt.datetime.fromtimestamp(int(body[k]) / 1000) for k in ("start", "end"))
    except (KeyError, TypeError, ValueError, OverflowError):
        raise HTTPException(400, "start and end are unix ms")
    if not lo < hi <= lo + dt.timedelta(seconds=VOICE_MAX_S):
        raise HTTPException(400, f"[bad_span] 问题要在 {VOICE_MAX_S} 秒以内")
    id = uuid.uuid4().hex[:12]
    tasks.add_task(ask.live, device, id, lo, hi)  # after the answer is sent
    return {"id": id}


@router.post("/api/ask/voice", dependencies=[Depends(tenant.processing_request)])
async def ask_voice(request: Request):
    """Deprecated: the page streams its PCM on the WebSocket /api/ask/voice/ws since 2026-11; kept for pages cached before.
    A question said aloud (what the browser's MediaRecorder wrote, webm, ogg or mp4; iPhone's mp4 came out as its first
    second alone) as text, {text}, for the page to show and ask with /api/ask; "" when nothing was heard. Decoded as an uploaded piece
    (audio.decode), heard by the draft layer's engine when it takes a whole window (fast, text alone; qwen-stream is a
    session), else the final layer's, no recording fallback, each try in the calls table as `voice`. Nothing kept."""
    body = await request.body()
    if not body or len(body) > 4 << 20:
        raise HTTPException(400, "empty or too long")
    x = await anyio.to_thread.run_sync(audio.decode, body, limiter=threads.MEDIA)
    if x is None or len(x) > VOICE_MAX_S * audio.SR:
        raise HTTPException(400, "[bad_audio] 不是一段能听的录音，或超过一分钟")
    try:
        segs = await asr.engine_segs(x, [], engine=voice_engine(), kind="voice")
    except HTTPException:
        raise
    except Exception as e:  # engine_segs: the last engine's error once the fallback failed too
        log.warning("ask voice failed: %r", e)
        raise HTTPException(502, auth.provider_error("[asr_failed] 语音识别失败", e))
    return {"text": local_asr.text([" " + g["text"] for g in segs])}  # sentences as words: CJK joined, English spaced


def voice_engine() -> str:
    """Whole questions never use the recording fallback."""
    chosen = asr.ASR_VOICE_ENGINE or asr.DRAFT_ENGINE
    if chosen == "qwen-stream":
        return "qwen" if asr.ASR_VOICE_ENGINE else asr.ENGINE
    return chosen or asr.ENGINE


@router.websocket("/api/ask/voice/ws")
async def ask_voice_ws(ws: WebSocket):
    """A question said aloud as it is said (the ask sheet's hold-to-talk). The page sends its microphone as binary
    messages, 16 kHz mono int16 PCM, little-endian, every 0.1 s or so, then {"type": "end"} once let go; it closes
    the socket to drop the question. Back come {"type": "partial", "text"} as the words grow, then one
    {"type": "final", "text"} ("" when nothing was heard) or {"type": "error", "error"}, and the server closes.
    The end may carry `diag`, how the page's microphone went (held_ms, rate, frames, levels, ...: AskVoice.vue), and
    a page that drops the question may say why in the close reason: both go to the log with the length of the text
    heard (never the text), the reason to the calls table as the error ("cancelled: short 230").
    Heard by Bailian's streaming ASR (qwen_stream) when selected for questions (qwen,
    qwen-stream), else, and whenever the stream fails or has not ended VOICE_END_S after the end, whole by
    voice_engine. At most VOICE_MAX_S of audio (the rest is dropped, and the question ends there) and VOICE_MAX_S + 5 s
    of socket; a page gone closes the stream at once. Each try in the calls table as `voice`, audio_s the seconds
    received. Nothing kept."""
    if not await tenant.processing_allowed():
        await ws.close(code=4402, reason="processing_paused")
        return
    await ws.accept()
    cap = VOICE_MAX_S * audio.SR * 2
    pcm, said, out = bytearray(), [""], {}  # the sentences ended, then the one being said
    streams = (asr.ASR_VOICE_ENGINE or asr.DRAFT_ENGINE or asr.ENGINE) in ("qwen", "qwen-stream")
    session = qwen_stream.Session() if streams else None
    operation = uuid.uuid4().hex
    tx, rx = anyio.create_memory_object_stream(float("inf"))  # bounded by cap: what the page sends, to the stream
    done = anyio.Event()
    t = time.perf_counter()
    diag = None

    async def stream():
        try:
            async with session as s, anyio.create_task_group() as tg:
                async def feed():
                    async with rx:
                        async for b in rx:
                            await s.send(b)
                    await s.finish()
                tg.start_soon(feed)
                async for g in s.results():
                    said[-1] = g["text"]  # a sentence's begin_time moves as it grows: not a key
                    if g["final"]:
                        said.append("")
                    await ws.send_json({"type": "partial", "text": joined()})
                tg.cancel_scope.cancel()
            out["text"] = joined()
        except WebSocketDisconnect:  # a partial to a page gone: the receive loop logs why
            pass
        except Exception as e:
            out["error"] = threads.first(e)
            log.warning("ask voice stream failed after %.1f s: %r", time.perf_counter() - t, out["error"])
        finally:
            rx.close()  # a failed stream takes no more audio
            done.set()

    joined = lambda: local_asr.text([" " + x for x in said if x])  # sentences as words: CJK joined, English spaced
    async with anyio.create_task_group() as tg:
        if streams:
            tg.start_soon(stream)
        else:
            rx.close()
            done.set()
        try:
            with anyio.move_on_after(VOICE_MAX_S + 5):  # a page that never says end: what it sent is the question
                while len(pcm) < cap:
                    m = await ws.receive()
                    if m["type"] == "websocket.disconnect":
                        raise WebSocketDisconnect(m.get("code", 1000), m.get("reason") or "")
                    if not await tenant.processing_allowed():
                        await ws.close(code=4402, reason="processing_paused")
                        raise WebSocketDisconnect(4402, "processing_paused")
                    if b := m.get("bytes"):
                        b = b[:min(len(b) & ~1, cap - len(pcm))]  # whole samples
                        pcm += b
                        try:
                            tx.send_nowait(b)
                        except (anyio.BrokenResourceError, anyio.ClosedResourceError):
                            pass  # the stream failed: the fallback hears it whole
                    elif (end := ended(m.get("text"))) is not None:
                        diag = end.get("diag")
                        break
        except WebSocketDisconnect as e:  # dropped (slid up, Escape, too short) or the page went: no answer, no more audio
            tg.cancel_scope.cancel()
            why = f"cancelled: {e.reason[:60] or f'the page went ({e.code})'}"
            log.info("ask voice %s after %.2f s of audio, %d ms", why, len(pcm) / 2 / audio.SR,
                     round((time.perf_counter() - t) * 1000))
            if streams:
                secs = len(pcm) / 2 / audio.SR
                db.add_call("voice", "qwen-stream", None, round((time.perf_counter() - t) * 1000), why,
                            secs, operation=operation, **qwen_stream.usage(session, secs))
            return
        tx.close()
        with anyio.move_on_after(VOICE_END_S):
            await done.wait()
        if not done.is_set():
            out["error"] = TimeoutError(f"no end {VOICE_END_S} s after the last audio")
            tg.cancel_scope.cancel()
    secs = len(pcm) / 2 / audio.SR
    if streams:
        err = out.get("error")
        db.add_call("voice", "qwen-stream", None, round((time.perf_counter() - t) * 1000), err and asr.failure(err),
                    secs, operation=operation, **qwen_stream.usage(session, secs))
    reply = {"type": "final", "text": out.get("text", "")}
    if "text" not in out and pcm:
        if not await tenant.processing_allowed():
            await ws.close(code=4402, reason="processing_paused")
            return
        try:
            segs = await asr.engine_segs(np.frombuffer(bytes(pcm), np.int16), [], engine=voice_engine(),
                                         kind="voice", operation=operation)
            reply["text"] = local_asr.text([" " + g["text"] for g in segs])
        except Exception as e:  # engine_segs: the last engine's error once the fallback failed too
            log.warning("ask voice failed: %r", e)
            reply = {"type": "error", "error": auth.provider_error("[asr_failed] 语音识别失败", e)}
    log.info("ask voice: %.2f s of audio, heard %s chars by %s; page %s", secs,
             len(reply["text"]) if "text" in reply else "no", "stream" if "text" in out else "whole",
             json.dumps(diag, ensure_ascii=False)[:800])  # the page's word, quoted: one line whatever it sent
    try:
        await ws.send_json(reply)
        await ws.close()
    except Exception:  # the page went meanwhile
        pass


def ended(text: str | None) -> dict | None:
    """The page's {"type": "end", ...}, else None."""
    try:
        m = json.loads(text or "null")
        return m if m.get("type") == "end" else None
    except (ValueError, AttributeError):
        return None


@router.post("/mcp")
async def mcp(request: Request):
    """Remote MCP, authenticated by a tenant bearer or an MCP-only connection link: stateless, JSON only."""
    if not mcp_server.origin_ok(request.headers):
        return JSONResponse({"jsonrpc": "2.0", "error": {"code": -32600, "message": "Origin not allowed"}}, 403)
    try:
        msg = await request.json()
    except ValueError:
        return JSONResponse({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}}, 400)
    args = (mcp_server.handle, msg, request.headers)
    if link_id := request.scope.get("mcp_link_id"):
        args = (mcp_links.handle, link_id, msg, request.headers)
    status, out = await anyio.to_thread.run_sync(*args, limiter=threads.DB)
    return Response(status_code=status) if out is None else JSONResponse(out, status)


@router.api_route("/mcp", methods=["GET", "DELETE"])
async def mcp_stream():
    """No server-sent stream and no sessions to end (2026-07-28)."""
    return Response(status_code=405, headers={"Allow": "POST"})


@router.get("/api/mcp-links")
def mcp_links_list():
    """List this tenant's AI connection links: metadata only, never the secret or its hash."""
    return JSONResponse(mcp_links.listing(), headers={"Cache-Control": "no-store"})


@router.post("/api/mcp-links")
async def mcp_links_create(request: Request):
    """Create a revocable MCP-only credential from JSON {label, can_write?} (can_write: it may mark todos; read only by
    default): returns its path once (201)."""
    if not mcp_server.origin_ok(request.headers):
        raise HTTPException(403, "Origin not allowed")
    try:
        body = await request.json()
    except ValueError:
        raise HTTPException(400, "Invalid JSON")
    label = body.get("label") if isinstance(body, dict) else None
    if not isinstance(label, str) or not 1 <= len(label.strip()) <= 80:
        raise HTTPException(400, "Label must contain 1–80 characters")
    if not isinstance(can_write := body.get("can_write", False), bool):
        raise HTTPException(400, "can_write must be true or false")
    try:
        row = await anyio.to_thread.run_sync(mcp_links.create, label.strip(), can_write, limiter=threads.DB)
    except mcp_links.LimitReached:
        raise HTTPException(409, "[mcp_link_limit] Revoke a connection link before creating another (limit 20)")
    return JSONResponse(row, status_code=201, headers={"Cache-Control": "no-store"})


@router.delete("/api/mcp-links/{link_id}")
async def mcp_links_revoke(link_id: str, request: Request):
    """Disable this tenant's link: 204 when calls finish, 202 {pending: true} after 2 s; unknown ids return 404."""
    if not mcp_server.origin_ok(request.headers):
        raise HTTPException(403, "Origin not allowed")
    # Delete before draining: no new execution lease can pass its live check.
    # Default pool: queued MCP calls must not tie revocation to threads.DB.
    if not await anyio.to_thread.run_sync(mcp_links.revoke, link_id):
        raise HTTPException(404, "Link not found")
    done = False
    with anyio.move_on_after(mcp_links.REVOKE_WAIT_S):
        done = await anyio.to_thread.run_sync(mcp_links.drained, link_id, time.monotonic() + mcp_links.REVOKE_WAIT_S,
                                             abandon_on_cancel=True)
    if not done:
        return JSONResponse({"pending": True}, status_code=202, headers={"Cache-Control": "no-store"})
    return Response(status_code=204, headers={"Cache-Control": "no-store"})


@router.get("/api/recap")
async def recap_get(date: str = "", start: From = None, to: str | None = None):
    """A day's recap, the newest one when no day is given; null when there is none. Its todos as the due list has them
    (id, the sentence, whom to), a todo closed since left out; auto: how many todos closed automatically that day
    (closed) and, on yesterday's, how many of mine are due today (due). Always carries the day's light L1 index
    (conversations and their topics, from conversations + summaries), even on a day without an LLM recap yet, when the
    answer is the directory alone. Each highlight gets the sentence time it rests on (derived from its conversation's
    topics/decisions, else its start). missing, for a day over: what of it the server knows is not in (recap.missing)."""
    clock = account_time.clock()
    if date or start is not None or to is not None:
        date, lo, hi = tp.bounds(date, start, to)
        body = db.kv(f"recap:{date}")
        r = None
        if body:
            # Pre-zone recaps used storage midnight. Compare both endpoints even for an explicit partial day.
            source = account_time.for_zone(body.get("timezone"))
            if (not body.get("timezone") or source.account) and tuple(map(tp.local, source.bounds(date))) == (tp.local(lo), tp.local(hi)):
                r = body
        index, by_id = recap.day_data(date, bounds=(lo, hi))
    else:
        r = next((body for value, in db.conn().execute("SELECT value FROM kv WHERE key LIKE 'recap:%' ORDER BY key DESC")
                  if (body := json.loads(value)) and recap.in_zone(body, clock)), None)
        index, by_id = recap.day_data(r["date"]) if r and r.get("date") else ([], {})
    if not r:
        if not date or not index:
            return None
        r = {"date": date, "conversations": len(index), "headline": "", "highlights": [], "todos": [], "people": []}
    else:
        closed, shut, folded, al, auto, todos = db.closed_todos(), db.shut_todos(), db.folded_todos(), db.aliases(), db.auto_marks(), []
        member_map = db.active_episode_member_map()
        edits = db.revised_todos()
        for x in r.get("todos") or []:
            if x.get("id") in shut or x.get("id") in folded:
                continue
            xc = x["conv"]
            if xc in member_map or x.get("unsupported"):
                continue  # superseded by an active episode or missing evidence
            ep = db.episode(xc) if episodes.enabled() else None
            if ep and ep.get("status") == "active":
                c, s = ep, ep.get("summary") or {}
            else:
                c, s = db.conversation(xc), db.summary(xc) or {}
            ts = s.get("todos") or []
            pairs = list(zip(db.todo_ids(xc, ts), ts))
            # A pinned ID survives rewording, time changes and renames. Legacy unpinned IDs still need a text match.
            matches = [(i, t) for i, t in pairs if x.get("id") == i == t.get("id")]
            if not matches:
                matches = [(i, t) for i, t in pairs if t.get("owner") == "我" and t.get("text") == x["text"]
                           and all(t.get(k) == x[k] for k in ("to", "due") if k in x)]
            if c and len(matches) == 1:
                if matches[0][1].get("owner") != "我" or matches[0][1].get("unsupported"):
                    continue
                v = {**x, **db.todo_view(c, s, *matches[0], closed, al, auto, edits)}
                if v.get("revised"):
                    v["short"] = v["text"]
                if c.get("kind") == "episode":
                    v["episode_id"] = c["id"]
            else:
                v = {**x, "id": None} if x.get("id") else x
            if v.get("id") not in shut and v.get("id") not in folded:
                todos.append(v)
        r["todos"] = todos
        if r.get("date"):  # due: only yesterday's recap says it (today's), and due_todos reads every summary
            nxt = (dt.date.fromisoformat(r["date"]) + dt.timedelta(days=1)).isoformat()
            due = sum(t["due_date"] == nxt for t in db.due_todos(nxt)) if nxt == account_time.clock().now().date().isoformat() else 0
            r["auto"] = {"closed": db.auto_closed_on(r["date"]), "due": due}
        for h in r.get("highlights") or []:
            if h.get("conv"):
                cid = h["conv"]
                pair = by_id.get(cid)
                if not pair:
                    cid = db.resolve_conversation(cid)
                    pair = by_id.get(cid)
                if not pair and (c := db.conversation(cid)):
                    pair = (c, db.summary(cid) or {})
                if pair:
                    c, s = pair
                    h["participants"] = c["participants"]
                    h["at"] = recap.highlight_at(h.get("text") or "", s, c)
    r["index"] = index
    if date and db.ms(hi) <= time.time() * 1000:  # a day over: what its recap lacks
        r["missing"] = await anyio.to_thread.run_sync(recap.missing, lo, hi, limiter=threads.DB)
    return r


@router.get("/api/todos/due")
async def todos_due():
    """My dated reminders due today or earlier, excluding dismissed, folded and closed items."""
    return db.due_todos(account_time.clock().now().date().isoformat())


MARKS = ("done", "wrong", "dismiss")


@router.get("/api/todos/auto")
async def todos_auto(days: int = 14, dismissed: bool = False):
    """Recent automatic decisions. Set dismissed=true to list user-dismissed reminders of any age instead."""
    if dismissed:
        return db.dismissed_todos()
    return db.auto_todos((dt.datetime.now() - dt.timedelta(days=days)).isoformat(timespec="seconds"))


@router.delete("/api/todos/{todo_id}/auto")
async def todo_auto_undo(todo_id: str):
    """The undo of a todo's automatic marks (its group's): open again, not closed again on the same sentence."""
    if not db.todo(todo_id):
        raise HTTPException(404, "no such todo")
    return {"id": todo_id, "undone": db.undo_auto(todo_id)}


def _mark_todos(ids, mark, if_mark=None):
    if mark not in (*MARKS, None) or if_mark not in (*MARKS, None) or (if_mark is not None and mark is not None):
        raise HTTPException(400, "use done, wrong, dismiss or null; if_mark is only valid on undo")
    if not isinstance(ids, list) or not 1 <= len(ids) <= 500 or not all(isinstance(i, str) and i for i in ids):
        raise HTTPException(400, "ids must be a list of todo ids")
    try:
        with db.tx(durable=True):
            if mark is not None and not all(db.todo(i) for i in ids):
                raise HTTPException(404, "no such todo")
            db.mark_todos(ids, mark, if_mark=if_mark)
    except db.MarkConflict as exc:
        raise HTTPException(409, "todo mark changed; refresh and try again") from exc


@router.put("/api/todos/{todo_id}/mark")
async def todo_mark(todo_id: str, body: dict):
    """Set done, wrong or dismiss. Dismissal does not record completion or replace an explicit result."""
    if body.get("mark") is None:
        raise HTTPException(400, "mark is done, wrong or dismiss")
    _mark_todos([todo_id], body["mark"], body.get("if_mark"))
    return {"id": todo_id, "mark": body["mark"]}


@router.delete("/api/todos/{todo_id}/mark")
async def todo_unmark(todo_id: str, if_mark: str | None = None):
    """Clear one user action. An optional if_mark protects against undoing a newer, different mark."""
    _mark_todos([todo_id], None, if_mark)
    return {"id": todo_id, "mark": None}


@router.post("/api/todos/marks")
async def todo_marks(body: dict):
    """Apply done, wrong, dismiss or null to ids atomically. For a conditional undo include if_mark, e.g. dismiss."""
    ids, mark = body.get("ids"), body.get("mark")
    if "mark" not in body:
        raise HTTPException(400, "mark is required")
    _mark_todos(ids, mark, body.get("if_mark"))
    return {"ids": ids, "mark": mark}


@router.put("/api/todos/{todo_id}/restore")
async def todo_restore(todo_id: str):
    """Restore a todo folded by todo_gate back into the main lists (tenant "todo_gate": "on")."""
    if T().todo_gate != "on":
        raise HTTPException(404, "todo_gate is not on")
    if not db.todo(todo_id):
        raise HTTPException(404, "no such todo")
    row = db.set_todo_restored(todo_id, True)
    if not row:
        raise HTTPException(404, "no folded gate for this todo")
    return {"id": todo_id, "restored": True, "restored_at": row["restored_at"]}


@router.delete("/api/todos/{todo_id}/restore")
async def todo_unrestore(todo_id: str):
    """Undo a restore on a todo folded by todo_gate, returning it to the folded list (tenant "todo_gate": "on")."""
    if T().todo_gate != "on":
        raise HTTPException(404, "todo_gate is not on")
    if not db.todo(todo_id):
        raise HTTPException(404, "no such todo")
    row = db.set_todo_restored(todo_id, False)
    if not row:
        raise HTTPException(404, "no folded gate for this todo")
    return {"id": todo_id, "restored": False, "restored_at": None}


@router.post("/api/recap/{date}", dependencies=[Depends(tenant.processing_request)])
async def recap_redo(date: str):
    """Write a day's recap again (15-20 s), e.g. after its summaries were redone."""
    try:
        dt.date.fromisoformat(date)
    except ValueError:
        raise HTTPException(400, "date is YYYY-MM-DD")
    try:
        r = await write_recap(date)
    except HTTPException:
        raise
    except Exception as e:
        log.warning("recap %s failed: %r", date, e)
        raise HTTPException(502, auth.provider_error("[llm_failed] 模型调用失败", e))
    if not r:
        raise HTTPException(404, "[no_summaries] 那天没有摘要")
    return r


@router.get("/api/tags")
async def tags():
    return tag_counts()


@router.get("/api/terms")
async def terms():
    """The 热词和术语 the owner keeps (terms, the latest set first) and the names of the people bank that go with them
    (names, the most recently in a conversation first): the hotwords the ASR engines and the prompts get (db.hotwords)."""
    own = db.terms()
    result = {"terms": own, "names": [w for w in db.hotwords() if w not in set(own)]}
    if local_terms.enabled():
        def entries():
            return local_terms.entries(db.conn(), db.kv("ignored_local_terms") or [])
        result["local"] = await anyio.to_thread.run_sync(entries, limiter=threads.DB)
    return result


@router.post("/api/terms/local")
async def toggle_local_term(body: dict):
    """Disable (ignored: true) or restore (ignored: false) local search variants for one word. Returns the updated terms."""
    if not local_terms.enabled():
        raise HTTPException(404)
    word, ignored = body.get("word"), body.get("ignored")
    if not isinstance(word, str) or word not in (*local_terms.TRUSTED, *local_terms.seeds().values()) or not isinstance(ignored, bool):
        raise HTTPException(400, "bad local term")
    with db.tx() as c:
        words = set(db.kv("ignored_local_terms") or [])
        (words.add if ignored else words.discard)(word.lower())
        db.put_kv("ignored_local_terms", sorted(words), c)
    return await terms()


@router.post("/api/terms")
async def term_set(body: dict):
    """A term added (term), changed (old to term) or dropped (old alone)."""
    term, old = (body.get("term") or "").strip(), (body.get("old") or "").strip()
    if not (term or old) or len(term) > db.WORD_MAX or not term.isprintable():
        raise HTTPException(400, "bad term")
    with db.tx() as c:
        c.execute("DELETE FROM terms WHERE term = ?", (old,))
        if term:
            c.execute("INSERT OR REPLACE INTO terms VALUES (?, ?)", (term, dt.datetime.now().isoformat(timespec="seconds")))
    T().hotwords["at"] = 0.0
    return await terms()


@router.get("/api/episode/{ep_id}")
async def episode_get(ep_id: str):
    """One L2 episode with its unified summary, deduplicated todos, cut markers, member list and stitched transcript."""
    if not episodes.enabled():
        raise HTTPException(404, "no such episode")
    detail = await anyio.to_thread.run_sync(episodes.episode_detail, ep_id, limiter=threads.DB)
    if not detail:
        raise HTTPException(404, "no such episode")
    return account_time.clock().annotate(detail)


@router.post("/api/episode/{ep_id}/unmerge")
async def episode_unmerge(ep_id: str):
    """Idempotent, lossless rollback of an L2 episode back to its original independent L1 conversations."""
    if not episodes.enabled():
        raise HTTPException(404, "no such episode")
    res = await anyio.to_thread.run_sync(episodes.unmerge_episode, ep_id, limiter=threads.DB)
    if not res:
        raise HTTPException(404, "no such episode")
    if not res.get("already_unmerged"):
        await ws.broadcast({"type": "episode_unmerged", "id": ep_id, "member_ids": res["member_ids"]})
    return res


@router.get("/api/conversation/{conv_id}")
async def conversation(conv_id: str):
    c = find_conversation(conv_id)
    if not c:
        raise HTTPException(404, "no such conversation")
    conv_id = c["id"]
    s, closed = db.summary(conv_id), db.closed_todos()
    gate_on = T().todo_gate == "on"
    if s and s.get("todos"):  # each todo with its id and mark, for 完成 / 不对 (/api/todos/{id}/mark), its automatic one, and its gate when on
        auto = db.auto_marks()
        edits = db.revised_todos()
        gates = db.todo_gates(conv_id) if gate_on else {}
        s["todos"] = [{**t, "id": i, "mark": closed.get(i), **db.todo_revision(i, edits),
                       **{k: v[k] for v in [db.todo_view(c, s, i, t, closed, {}, auto, edits)] for k in ("done_hint", "auto")},
                       **({"gate": db.gate_view(gates.get(i))} if gate_on and i in gates else {})}
                      for i, t in zip(db.todo_ids(conv_id, s["todos"]), s["todos"])]
    tags = await anyio.to_thread.run_sync(sound_events.tags, c, limiter=threads.DB)
    rows = conversation_rows(c)
    device = conversation_source(c, rows)
    available = await anyio.to_thread.run_sync(audio.has_recording, c, device, limiter=threads.DB)
    clock = account_time.clock()
    rows = [clock.annotate(r) for r in rows]
    return {**clock.annotate(c), "audio_available": available, "summary": s, "timeline": live.public(t) if (t := db.timeline(conv_id)) else None, "feedback": db.feedback(conv_id),
            "rows": rows, "standby": colocate.stood_by(c.get("device"), c["start"], c["end"]), **({"sounds": tags} if tags else {}),
            **({"media_view": True} if T().media_view else {}),
            **({"todo_gate": "on"} if gate_on else {})}


@router.post("/api/conversation/{conv_id}/live")
async def mark_live(conv_id: str, body: dict):
    """改回现场 (tenant "media_view"): the rows from..to (two rows' starts) of kind media or broadcast were said in the
    room: out of the summary's spans, and out of a redo's (summary.keep_live); the mark keeps the kind, for its undo.
    The summary as it is now."""
    return await live_mark(conv_id, body, True)


@router.delete("/api/conversation/{conv_id}/live")
async def unmark_live(conv_id: str, body: dict):
    """恢复为外放 (tenant "media_view"): the mark from..to taken back, its rows of its kind again (summary.unmark_live)."""
    return await live_mark(conv_id, body, False)


async def live_mark(conv_id: str, body: dict, on: bool) -> dict:
    c = find_conversation(conv_id)
    if not c or not T().media_view:  # off: as if the route were not there
        raise HTTPException(404, "no such conversation")
    body = tp.convert(body, tp.storage)
    a, b, s = body.get("from"), body.get("to"), db.summary(c["id"])
    if not (isinstance(a, str) and isinstance(b, str) and a <= b):
        raise HTTPException(400, "from <= to: the first and last row's start")
    if not s or s.get("status") != "done":
        raise HTTPException(409, "no summary yet")
    rows = conversation_rows(c)
    if on:
        kind, starts = body.get("kind"), {r["start"] for r in rows}
        if kind not in ("media", "broadcast") or not {a, b} <= starts or not summary.in_media({"start": a}, s.get(kind + "_spans") or []):
            raise HTTPException(400, "kind media or broadcast; from and to two rows' starts, from in a span of that kind")
        s = summary.keep_live(s, (s.get("live_spans") or []) + [{"from": a, "to": b, "kind": kind}], rows)
    elif mark := next((x for x in s.get("live_spans") or [] if (x["from"], x["to"]) == (a, b)), None):
        s = summary.unmark_live(s, mark, rows)
    else:
        raise HTTPException(404, "no such mark")
    with db.tx() as t:
        db.patch_summary(t, c["id"], **{k: s[k] for k in ("live_spans", "media_spans", "broadcast_spans", "media_share")})
    T().speakers["at"] = 0.0  # media labels may have changed: the voice cards again
    return db.summary(c["id"])


@router.post("/api/conversation/{conv_id}/feedback")
async def add_feedback(conv_id: str, body: dict):
    """A correction in the owner's words (wrongly greyed as media, a wrong speaker, a bad summary); collected
    and read back in batches to fix the prompt, never acted on one by one."""
    text = (body.get("text") or "").strip()
    if not find_conversation(conv_id):
        raise HTTPException(404, "no such conversation")
    if not text or len(text) > 2000:
        raise HTTPException(400, "empty or too long")
    db.add_feedback(conv_id, text)
    return db.feedback(conv_id)


@router.get("/api/feedback")
async def feedback():
    """Every correction, newest first, with the conversation's time and title for the read-back."""
    return [{**f, "start": (find_conversation(f["conv"]) or {}).get("start"), "title": (db.summary(f["conv"]) or {}).get("title")}
            for f in db.feedback()]


@router.post("/api/split", dependencies=[Depends(tenant.processing_request)])
async def split_backfill(since: str, apply: bool = False):
    """Split the long conversations started since a day that are not checked yet, one at a time (the backfill script
    split.py). Without apply it only lists the cuts: the model calls are made, nothing is written."""
    try:
        since = dt.date.fromisoformat(since).isoformat()
    except ValueError:
        raise HTTPException(400, "since: YYYY-MM-DD")
    out = []
    for c in db.conversations(since, "9999"):
        revision = db.kv(f"conversation_revision:{c['id']}")
        if split.due(c) and not split.checked(c, revision):
            out.append({"id": c["id"], "start": c["start"], "cuts": await split.check(c, revision, dry=not apply)})
    return out


@router.post("/api/split/recheck", dependencies=[Depends(tenant.processing_request)])
async def split_recheck(since: str, apply: bool = False):
    """Ask again for the conversations split since a day and merge back the parts whose cut no longer stands (split.py
    --recheck); apply asks the model anew, so the cuts it undoes can differ from a dry run's, but it only ever undoes
    cuts, never adds one. Without apply it only lists them: the model calls are made, nothing is written."""
    try:
        since = dt.date.fromisoformat(since).isoformat()
    except ValueError:
        raise HTTPException(400, "since: YYYY-MM-DD")
    return await split.recheck(since, apply)


@router.post("/api/conversation/{conv_id}/summarize", dependencies=[Depends(tenant.processing_request)])
async def resummarize(conv_id: str):
    """Write a conversation's summary again with the current prompt (重新生成, the backfill script resummarize.py). The
    old summary stays until the new one is written, and stays if every try fails; the old todos' marks carry over."""
    c = find_conversation(conv_id)
    if not c:
        raise HTTPException(404, "no such conversation")
    queue_summary(c, keep=True)
    return {"status": "pending"}
