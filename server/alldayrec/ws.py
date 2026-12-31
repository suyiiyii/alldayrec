"""The pages' WebSocket: its tenant's pushes (broadcast), the system log lines the page shows (note), a page's watch."""
import datetime as dt
import json
import time

import anyio

from fastapi import APIRouter, WebSocket, WebSocketDisconnect

from alldayrec import account_time
from alldayrec import tenant
from alldayrec import time_protocol
from alldayrec.tenant import T

router = APIRouter()


async def broadcast(msg: dict):
    if msg.get("type") == "summary" and (cid := msg.get("conversation")) and T().clients:
        # Don't let a fast subscriber overtake the initial body while a slow socket is sending.
        locks = T().summary_sends
        lock = locks.setdefault(cid, anyio.Lock())
        try:
            async with lock:
                await _send(msg)
        finally:
            if not lock.locked() and not lock.statistics().tasks_waiting:
                locks.pop(cid, None)
        return
    await _send(msg)


async def _send(msg: dict):
    clients = list(T().clients)
    if not clients:
        return
    from alldayrec import auth  # the offline Ask bundle uses ws without the server
    if msg.get("type") in ("conversation", "final", "draft", "partial", "live"):
        msg = account_time.clock().annotate(msg)
    if auth.hide_operator_diagnostics():
        if msg.get("type") == "event":
            return
        msg = time_protocol.managed_view(msg)
    for ws in clients:
        try:
            await ws.send_json(time_protocol.convert(msg) if getattr(ws, "query_params", {}).get("time") == "utc" else msg)
        except Exception:
            T().clients.discard(ws)


def note(text: str, kind: str = "info"):
    """One line of the system log the page shows: what arrived, what each pass did, state changes."""
    from alldayrec import auth
    if auth.hide_operator_diagnostics():
        return
    e = {"type": "event", "at": dt.datetime.now().isoformat(timespec="seconds"), "kind": kind, "text": text}
    T().events.append(e)
    del T().events[:-300]
    if T().tg:  # none: a test without the tenant's tasks, nobody to send it to
        T().tg.start_soon(broadcast, e)


@router.websocket("/ws")
async def ws_endpoint(ws: WebSocket):
    """Its tenant's pushes (Tenants let it in by its token)."""
    await ws.accept()
    t = T()
    with tenant.LOCK:
        closed = t.closed
        if not closed:
            t.clients.add(ws)
    if closed:
        await ws.close(code=4401)
        return
    try:
        while True:
            try:
                m = json.loads(await ws.receive_text())
            except ValueError:
                continue
            if isinstance(m, dict) and m.get("type") == "watch":  # a page in front: every 20 s; wake: it just came to the front
                T().watch_until = time.time() + 60
                if m.get("live"):  # the live page, not 今天's live card: short pieces from the phones (routes_upload.slices)
                    T().live_until = T().watch_until
                if m.get("wake"):
                    T().wake_at = time.time()
    except WebSocketDisconnect:
        T().clients.discard(ws)
