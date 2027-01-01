"""What the apps send and ask: the audio pieces, a recording's end, a hold let go, what they read off the recorders
(status, event logs), the calls and firmware updates, and the settings they start with."""
import datetime as dt
import errno
import json
import logging
import os
import sqlite3
import subprocess
import time

import anyio.to_thread
from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import JSONResponse, Response
from pydantic import BaseModel, ConfigDict, Field, StrictBool

from alldayrec import account_time, client_extensions
from alldayrec import audio
from alldayrec import auth
from alldayrec import db, time_protocol as tp
from alldayrec import device_pipeline
from alldayrec import device_registry
from alldayrec import gain
from alldayrec import late_store
from alldayrec import perf
from alldayrec import push_dispatch
from alldayrec import quality
from alldayrec import threads
from alldayrec import ws
from alldayrec.core import iso
from alldayrec import tenant
from alldayrec.tenant import T
from alldayrec.conversations import GAP_S
from alldayrec.transcript import overlaps

log = logging.getLogger("live")
router = APIRouter()


@router.post("/api/late-backfill", dependencies=[Depends(tenant.processing_request)])
async def late_backfill(days: int = 30, dry_run: bool = True, include_failed: bool = False):
    """Inspect historical missed speech, or enqueue it. Authenticated by the same tenant token as uploads.
    include_failed: failed late spans of those days are queued again too (late_store.requeue)."""
    if not 1 <= days <= 366:
        raise HTTPException(400, "days must be between 1 and 366")
    from alldayrec.late_backfill import scan
    return await scan(days, dry_run, include_failed)


@router.post("/api/late-requeue", dependencies=[Depends(tenant.processing_request)])
async def late_requeue(device: str | None = None):
    """Failed late spans (of one device when given; the progress page's Retry) waiting again with three new tries."""
    return {"requeued": await anyio.to_thread.run_sync(late_store.requeue, device, limiter=threads.DB)}


SLICE_FOREGROUND_S = int(os.environ.get("SLICE_FOREGROUND_S", "1"))   # the apps' piece seconds with the app in front: 1 s
SLICE_BACKGROUND_S = int(os.environ.get("SLICE_BACKGROUND_S", "20"))  # ... in the background             (drafts ~8 s vs ~13 s at 5 s)
SLICE_SCREEN_OFF_S = int(os.environ.get("SLICE_SCREEN_OFF_S", "60"))  # ... screen off (Android)
SLICE_WATCHED_S = int(os.environ.get("SLICE_WATCHED_S", "2"))  # ... at most this in both while /live is open
# the parts of /me an app can open alone (?view=, the web's lib/app.ts ME_VIEWS). 1.8.0 opens records and language
# without asking: keep both.
WEB_VIEWS = ("records", "language", "saved", "devices")


def slices() -> dict:
    """The piece lengths the apps cut now, per app state. While the tenant's live page is open (ws: its watch says
    live; 今天's live card does not), the background and screen-off ones are at most SLICE_WATCHED_S, so its captions
    come within seconds also from a phone in a pocket; they are back to theirs within a minute of the page leaving.
    `watched`: the page is open (the Android app then goes live with a recorder bean before filling holes over a minute)."""
    watched = time.time() < T().live_until
    cap = (lambda s: min(s, SLICE_WATCHED_S)) if watched else (lambda s: s)
    return {"foreground": SLICE_FOREGROUND_S, "background": cap(SLICE_BACKGROUND_S), "screenOff": cap(SLICE_SCREEN_OFF_S),
            "watched": watched}


TALK_DONE_S = 30 * 60  # a closed conversation stays on the phone's lock screen this long (talk())
GLANCE_S = 60  # a phone that shows conversations on its lock screen keeps the live analysis on this long after an upload


def talk(device: str) -> dict | None:
    """What the phone's lock screen and notification say about the device's conversation (SU-776 / SU-1772):
    the one going on (its speech, people, live analysis summary, and server-rendered display text), else for
    TALK_DONE_S the one that closed (generating summary, or finalized title/summary and to-dos). The live analysis
    runs for ongoing conversations without a page in front (glance_until, gated by GLANCE_EVERY_S > 0), using
    finalized sentences only."""
    T().glance_until = time.time() + GLANCE_S
    lang = T().lang
    st = T().devices.get(device)
    if st and (c := st.conversation) and device_pipeline.present(st, c, GAP_S):  # not the old one a backlog's final layer is on
        flv = getattr(st, "final_live", None)
        if flv and not flv.get("drafted") and overlaps(flv, c):
            lv = flv
        elif st.live and not st.live.get("drafted") and overlaps(st.live, c):
            lv = st.live
        else:
            lv = None
        out = {
            "state": "going",
            "start": c["start"],
            "speech_s": c["speech_s"],
            "people": c.get("people", 0),
            "topic": (lv["topics"][-1].get("title") or None) if lv and lv.get("topics") else None,
        }
        out.update(push_dispatch.build_going_talk_fields(c, lv, lang=lang))
        return out
    c = db.last_conversation(device, (dt.datetime.now() - dt.timedelta(days=1)).isoformat())
    if not c or (dt.datetime.now() - dt.datetime.fromisoformat(c["end"])).total_seconds() > TALK_DONE_S:
        return None
    s = c["summary"] or {}
    raw_status = s.get("status")
    summary_status = "done" if raw_status == "done" else ("failed" if raw_status == "failed" else "pending")
    out = {
        "state": "done",
        "end": c["end"],
        "summarized": summary_status == "done",
        "summary_status": summary_status,
        "todos": len(s.get("todos") or []),
    }
    live_payload = push_dispatch.build_live_summary_payload(c, s) if summary_status == "done" else None
    if live_payload is not None:
        out.update({
            "conversation_id": live_payload.conversation_id,
            "title": live_payload.title,
            "summary": live_payload.summary,
            "speakers": live_payload.speakers,
            "speaker_count": live_payload.speaker_count,
            "updated_at": live_payload.updated_at,
            "stale_after": live_payload.stale_after,
            "deep_link": live_payload.deep_link,
        })
    out.update(push_dispatch.build_done_display_fields(c, s, live_payload, lang=lang))
    return out


BAD_AUDIO = "could not decode"  # /api/chunks' detail for a piece that is not audio: see chunk()


@router.post("/api/chunks", dependencies=[Depends(tenant.processing_request)])
async def chunk(request: Request, device: str, start: int, n: int | None = None, hold: int | None = None,
                capture_gain_db: float | None = None, glance: bool = False):
    """One self-contained audio file (the apps' Opus or AAC pieces), `start` its device time in unix ms, `n` the 16 kHz
    samples the client wrote into it (the iPhone's AAC: the decoder adds some at both ends). Kept on disk (also
    for playback) and queued; the device's pipeline takes its pieces in time order at the pace finalization keeps up
    with, so a client back from an outage sends its whole backlog at once, whatever other devices are doing. `hold`
    (unix ms): the client still has older audio of this device than that to send (it sends what is said now while it
    reads a backlog off the recorder's card): finalization waits there for it, drafts go on (audio.hold); an upload
    without it lets go. The answer has the piece's seconds and the piece lengths now (`slice`, slices()): the apps'
    native uploaders take them from here, as Dart does not run in the background to ask /api/client-config.
    `capture_gain_db`: the gain the phone gave its audio before the encoder (gain.report: a row when it changed).
    `glance`: the phone shows the conversation on its lock screen; the answer has it as `talk` (when there is one)."""
    released = hold is None and db.kv(f"hold:{device}") is not None
    audio.hold(device, hold)  # before the piece is in: the queue must not hand it out ahead of the older audio
    saved = {}
    kind = request.headers.get("content-type", "")
    try:
        with audio.decoder_input() as source:
            body = anyio.wrap_file(source)
            async for block in request.stream():
                await body.write(block)
            await body.flush()
            # A long upload can outlive admission. A refusal must leave the source queued on the client.
            await tenant.require_processing()
            size = await anyio.to_thread.run_sync(lambda: os.fstat(body.wrapped.fileno()).st_size)
            seconds = await anyio.to_thread.run_sync(audio.save_file, device, start, body.wrapped, kind, n, saved, limiter=threads.MEDIA)
    except subprocess.TimeoutExpired:
        log.exception("%s: import decoder stopped making progress", device)
        raise HTTPException(504, "Audio decoding timed out without progress; check the file and retry")
    except OSError as exc:
        log.exception("%s: import could not be stored", device)
        detail = ("Import could not be stored; check free disk space and retry"
                  if exc.errno in (errno.ENOSPC, getattr(errno, "EDQUOT", errno.ENOSPC), errno.EIO)
                  else "Import I/O failed; check server logs and retry")
        raise HTTPException(503, detail)
    if seconds is None:
        log.warning("%s: piece at %s (%s, %d bytes) could not be decoded", device, dt.datetime.fromtimestamp(start / 1000), kind, size)
        ws.note(f"{device} 的一块音频（起于 {dt.datetime.fromtimestamp(start / 1000).strftime('%H:%M:%S')}）无法解码，客户端会丢弃它；原始字节留在 recordings/rejected/", "error")
        # the one answer the clients drop a piece on (#328): 400 with exactly this detail. Any other 4xx (a proxy's, a
        # token's) they keep the audio for, 5xx they retry; keep the words as they are (the apps out there match them)
        raise HTTPException(400, BAD_AUDIO)
    if capture_gain_db is not None:
        gain.report(device, start, capture_gain_db)
    audio.piece_in(device)
    if released:
        late_store.release(device)
    T().chunks = {"device": device, "at": time.time()}
    late = ((" (late audio; queued for transcription)" if T().lang == "en" else "（迟到音频，稍后补转写）")
            if saved.get("late") else "")
    ws.note(f"收到 {device} 的块 {seconds:.1f} s，起于 {dt.datetime.fromtimestamp(start / 1000).strftime('%H:%M:%S')}{late}", "warn" if late else "info")
    out = {"seconds": round(seconds, 2), "slice": slices()}
    if cu := client_extensions.capture_upload_config():
        out["capture_upload"] = cu
    auth_res = (getattr(request, "scope", None) or {}).get("auth")
    if auth_res is not None and auth_res.scopes is not None and "*" not in auth_res.scopes:
        glance = False
    if glance:  # only a phone with 设置 › 锁屏显示对话内容 on: the others pay nothing for it
        try:
            if t := await anyio.to_thread.run_sync(talk, device, limiter=threads.DB):
                out["talk"] = t
        except Exception:  # the lock screen's line is no reason to have the piece sent again
            log.exception("talk %s", device)
    return out


@router.post("/api/chunks/end")
async def chunk_end(device: str, t: int):
    """The recorder stopped at device time t (unix ms): the open conversation closes once its audio is processed."""
    end = dt.datetime.fromtimestamp(t / 1000)
    db.put_kv(f"end_at:{device}", iso(end))  # kept across a restart: the queue may still hold the audio before it
    late_store.release(device)
    log.info("%s stopped recording at %s", device, end.time())
    ws.note(f"{device} 停止录音（{end.strftime('%H:%M:%S')}），处理完剩余音频后关闭对话")
    return {"ok": True}


@router.post("/api/hold/release")
async def hold_release(device: str):
    """No older audio of the recorder is coming from the phone: it no longer has the recorder (unbound, or another bound
    in its place), or its backlog is all up and no upload follows to let go (a recorder that stopped). Finalization
    stops waiting for it now, not HOLD_MAX_S after the phone last said the hold (10-07: LR-P3-116C's 261 pieces waited
    from 17:47 to 05:47)."""
    late_store.release(device)
    if db.kv(f"hold:{device}"):
        log.info("%s hold let go: no older audio is coming from its phone", device)
        ws.note(f"{device} 的旧录音不用再等了，继续定稿")
    audio.hold(device, None)  # clear an expired hold's reason too
    return {"ok": True}


@router.get("/api/devices")
def devices_list():
    """Recorder identities and import batch source references for this tenant. Archived devices remain accessible."""
    return device_registry.listing(db.conn())


class DeviceEdit(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    alias: str | None = Field(default=None, max_length=80)
    archived: StrictBool | None = None


@router.patch("/api/devices/{device_id}")
def device_edit(device_id: str, body: DeviceEdit):
    """Edit display metadata only. Clear a recorder alias with an empty string. Archiving never stops uploads."""
    if body.alias is None and body.archived is None:
        raise HTTPException(422, "alias or archived is required")
    with db.tx() as c:
        row = device_registry.update(c, device_id, body.alias, body.archived)
    if row is None:
        raise HTTPException(404, "unknown device")
    return row


class ImportBatch(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    batch: str = Field(min_length=8, pattern=r"^import-\S+$")
    request_id: str = Field(min_length=1, max_length=128)
    source_device_id: str | None = Field(default=None, min_length=1)
    new_device_name: str | None = Field(default=None, min_length=1, max_length=80)


@router.post("/api/import-batches", dependencies=[Depends(tenant.processing_request)])
def import_batch(body: ImportBatch):
    """Reserve an independent `import-*` upload key with an optional existing or new historical source. Use the same
    request_id for a retry and the returned batch as device for all chunks and the end marker."""
    if body.source_device_id is not None and body.new_device_name is not None:
        raise HTTPException(422, "choose one source")
    try:
        with db.tx() as c:
            row = device_registry.reserve_batch(c, body.batch, body.request_id, body.source_device_id, body.new_device_name)
    except device_registry.BatchConflict:
        raise HTTPException(409, "import batch already registered") from None
    if row is None:
        raise HTTPException(404, "unknown source device")
    return row


@router.post("/api/device-status")
async def device_status_report(device: str, hw: dict):
    """What a client read from a BLE recorder (battery, card, firmware, model): each one kept, the newest shown with
    the device's pipeline. Its mic_gain_db (a recorder's PDM gain), when there: gain.report, a row when it changed."""
    now = dt.datetime.now()
    db.add_device_status(device, iso(now), hw)
    if "mic_gain_db" in hw:
        gain.report(device, int(now.timestamp() * 1000), hw["mic_gain_db"])
    # A bean's phone lacks none of its recording (BeanSync.owe() leaves backlog_s out at 0) and has no piece left to
    # send: the late audio in now is all there is, so it need not wait LATE_SETTLE_S for more. Without queue_n (older
    # apps) or for a recorder (its backlog has the hold), the settle stays.
    if hw.get("model") == "D3200" and "backlog_s" not in hw and hw.get("queue_n") == 0:
        late_store.release(device)
    return {"ok": True}


class DeviceEvent(BaseModel):
    src: str               # "rec": a record of the recorder's own event log (firmware lr_log.h); else the app that wrote it
    seq: int               # the recorder log's sequence number, or the app's own: unique per device and src
    at: int | None = None  # epoch ms, put on the clock by the phone (a record's frame by the boot's TIME records); None: unknown
    data: dict             # rec: {boot, t, code, x, a, b} as recorded; an app's: {kind, text?, ...}


@router.post("/api/device-log")
async def device_log_upload(device: str, events: list[DeviceEvent]):
    """A batch of a device's events, from the phone that read them; one sent again replaces the one kept."""
    db.put_device_log(device, [{**e.model_dump(), "at": None if e.at is None else iso(dt.datetime.fromtimestamp(e.at / 1000))} for e in events])
    if any(e.src != "rec" and e.data.get("kind") == "connect" for e in events):
        db.first_bind(device)  # a phone bound to it: kept from its first one on
    return {"ok": True}


@router.get("/api/device-log")
async def device_log(device: str, since: str, until: str | None = None):
    """A device's events, status reports and audio by the minute (audio.minutes) in [since, until)."""
    since, until = tp.query_time(since), tp.query_time(until) if until else until
    return {"events": db.device_log(device, since, until), "status": db.device_statuses(device, since, until),
            "audio": audio.minutes(device, db.ms(since), db.ms(until) if until else 1 << 62)}


@router.get("/api/coverage")
async def coverage(device: str, since: int, until: int):
    """What of a device's audio the server has in [since, until) (unix ms, at most 31 days): `spans`, its pieces merged
    into [from, to) (audio.coverage: pieces at most 9 ms apart are one span, so a hole of one 10 ms frame is a gap; silence a trim dropped is a gap, so a phone may send it again, harmless: the server
    goes by time and does not transcribe it twice), and `first_bind` (unix ms, db.first_bind). A phone that binds the
    recorder later sends only what is missing from first_bind on, whichever phone sent the rest; a phone that never asks
    works as before. A trimmed stretch sent again was transcribed already (processed_audio), so no late job takes it
    again; only its bytes are kept again."""
    if not (0 <= since and until <= 1 << 62 and 0 < until - since <= 31 * 86400_000):
        raise HTTPException(400, "since to until: unix ms, more than 0, at most 31 days")
    spans = await anyio.to_thread.run_sync(audio.coverage, device, since, until, limiter=threads.DB)
    return {"first_bind": db.first_bind(device), "spans": spans}


@router.get("/api/quality")
async def quality_days(device: str, since: str, until: str):
    """A device's speech quality by day in [since, until] (YYYY-MM-DD, at most 31 days; quality.report): days with
    scores only, newest first. on: QUALITY=1; low, clip: the thresholds its shares go by (low is provisional)."""
    try:
        a, b = dt.date.fromisoformat(since), dt.date.fromisoformat(until)
    except ValueError:
        raise HTTPException(400, "since and until are YYYY-MM-DD")
    if not 0 <= (b - a).days <= 30:
        raise HTTPException(400, "since to until: 1 to 31 days")
    days = [(d, await anyio.to_thread.run_sync(quality.report, device, d, limiter=threads.DB))
            for d in (b - dt.timedelta(days=i) for i in range((b - a).days + 1))]
    return {"on": quality.ON, "low": quality.LOW, "clip": quality.CLIP, "days": [{"day": d.isoformat(), **r} for d, r in days if r]}


@router.get("/api/phone-spans")
async def phone_spans(since: str, until: str):
    """When a phone recording with its microphone heard nothing and why (a call, another app holding it), and when it
    played media aloud, in [since, until) across devices (db.phone_spans): the timeline and 进度 say why a stretch is
    silent instead of leaving it blank."""
    try:
        dt.datetime.fromisoformat(since)
    except ValueError:
        raise HTTPException(400, "since is an ISO time")
    clock = account_time.clock()
    spans = db.phone_spans(tp.query_time(since), tp.query_time(until) if until != "9999" else until)
    if clock.account:
        for item in spans:
            for key in ("from", "to"):
                if item.get(key):
                    item[key + "_local"] = clock.local(item[key])[0]
    return spans


@router.get("/api/calls")
async def calls(since: str):
    """Calls, measured operations and provider submissions since the requested boundary. These are not invoices."""
    if auth.hide_operator_diagnostics():
        return {"calls": []}
    try:
        start = tp.query_time(since) if since else ""
        start_ms = db.ms(start) if start else 0
    except (ValueError, OverflowError, OSError):
        raise HTTPException(400, "since must be an ISO date or timestamp")
    return {"calls": db.calls(start), "usage": db.usage_totals(start_ms), "balance": db.balance("stepfun")}


@router.get("/api/perf")
async def perf_day(day: str):
    """A day's (YYYY-MM-DD) performance rows in this tenant's store, oldest first (perf.day): {stalls, samples, requests,
    pieces, client}; the event loop's stalls and the process's minutes are in the first tenant's only."""
    if auth.hide_operator_diagnostics():
        raise HTTPException(404)
    try:
        dt.date.fromisoformat(day)
    except ValueError:
        raise HTTPException(400, "day is YYYY-MM-DD")
    # thousands of rows: read and encoded off the event loop (FastAPI's own encoding of a list that long takes ~20 ms on it)
    body = await anyio.to_thread.run_sync(lambda: json.dumps(perf.day(db.conn(), day), ensure_ascii=False), limiter=threads.DB)
    return Response(body, media_type="application/json")


CLIENT_PERF_MAX_BYTES = 65536


@router.post("/api/perf/client")
async def perf_client_ingest(request: Request):
    """Ingest a sanitized batch of frontend and WebView profiling events when this tenant has client_perf enabled.
    Accepts application/json or same-origin text/plain (for navigator.sendBeacon); rejects when client_perf is off."""
    if not T().client_perf:
        raise HTTPException(403, "client_perf is off for this tenant")
    # Guard cookie-authenticated simple POSTs (e.g. sendBeacon text/plain) against cross-site submissions
    if not request.headers.get("authorization", "").lower().startswith("bearer "):
        if request.headers.get("sec-fetch-site") == "cross-site":
            raise HTTPException(403, "cross-site client perf rejected")
        origin = request.headers.get("origin")
        host = request.headers.get("host")
        if origin and host:
            from urllib.parse import urlparse
            if urlparse(origin).netloc.lower() != host.lower():
                raise HTTPException(403, "cross-origin client perf rejected")
    if (cl := request.headers.get("content-length")) is not None:
        try:
            n = int(cl)
        except ValueError:
            raise HTTPException(400, "invalid Content-Length")
        if n < 0:
            raise HTTPException(400, "invalid Content-Length")
        if n > CLIENT_PERF_MAX_BYTES:
            raise HTTPException(413, "payload too large")
    raw = await request.body()
    if len(raw) > CLIENT_PERF_MAX_BYTES:
        raise HTTPException(413, "payload too large")
    try:
        body = json.loads(raw) if raw else {}
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise HTTPException(400, "invalid JSON")
    events = body.get("events") if isinstance(body, dict) else (body if isinstance(body, list) else None)
    if not isinstance(events, list):
        raise HTTPException(400, "events list required")
    accepted = await anyio.to_thread.run_sync(perf.ingest_client, events, limiter=threads.DB)
    return {"accepted": accepted}


@router.get("/api/perf/client")
async def perf_client_day(day: str, kind: str | None = None, limit: int = 500):
    """A day's (YYYY-MM-DD) sanitized client profiling summary and events in this tenant's store."""
    if auth.hide_operator_diagnostics():
        raise HTTPException(404)
    try:
        dt.date.fromisoformat(day)
    except ValueError:
        raise HTTPException(400, "day is YYYY-MM-DD")
    if kind is not None and kind not in perf.CLIENT_KINDS:
        raise HTTPException(400, "unknown kind")
    if not 1 <= limit <= 2000:
        raise HTTPException(400, "limit must be between 1 and 2000")
    body = await anyio.to_thread.run_sync(
        lambda: json.dumps(perf.client_day(db.conn(), day, kind, limit), ensure_ascii=False),
        limiter=threads.DB,
    )
    return Response(body, media_type="application/json")


@router.get("/api/upgrades")
async def upgrades(device: str, since: str):
    """A device's firmware updates begun since `since`, oldest first: what its app logged joined with the recorder's DFU
    and BOOT records (db.upgrades)."""
    return db.upgrades(device, tp.query_time(since))


@router.get("/api/client-config")
async def client_config(request: Request):
    """What the apps ask on start and while recording: piece lengths per app state (the server changes them without
    a new build; short pieces in front make drafts quick, long ones in the background save requests), whether
    opt-in client profiling (client_perf) is enabled for this tenant, and the views of /me this server's pages know
    (web_views). The lengths now (slices()), shortened while the live page is open, the same as /api/chunks answers:
    the app's poll never undoes them."""
    from alldayrec import pairing, recorder_ownership, server_identity
    result = {"slice": slices(), "client_perf": T().client_perf, "web_views": WEB_VIEWS, **client_extensions.config()}
    for key in server_identity.RESERVED_CONFIG_KEYS:
        result.pop(key, None)
    if pair := pairing.enabled(request):
        result.update(server_id=pair.server_id, server_name=pair.name)
    try:
        identity = await anyio.to_thread.run_sync(server_identity.client_config_identity, request, limiter=threads.DB)
    except (sqlite3.DatabaseError, OSError, ValueError):
        log.warning("server_identity storage unavailable during GET /api/client-config")
    else:
        result.update(identity)
    # Auth-layer generated capability block; tenant client-config.json can never inject or override it.
    result.pop("recorder_ownership", None)
    try:
        ownership = await anyio.to_thread.run_sync(recorder_ownership.client_config_block, request, limiter=threads.DB)
    except (sqlite3.DatabaseError, OSError, ValueError):
        log.warning("recorder_ownership storage unavailable during GET /api/client-config")
        return JSONResponse(
            {"detail": "recorder ownership unavailable"},
            status_code=503,
            headers={"Cache-Control": "no-store"},
        )
    if ownership is not None:
        result["recorder_ownership"] = ownership
    return result


@router.get("/api/app-setup")
async def app_setup():
    """For the web page's QR: the token to hand the app (its tenant's, the one the page sent), so it doesn't need
    typing in by hand. Empty in no-auth mode, same as everywhere else."""
    return {"token": T().token}
