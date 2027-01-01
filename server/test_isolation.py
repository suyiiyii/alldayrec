"""Two tenants in one process: each sees only its own data through every route and its WebSocket, and its
requests never change the other's store or recordings; their pipelines run side by side on devices of the same name;
code outside any tenant fails instead of reaching one; nothing per person stays in a module. A route added without a
line in REQUESTS (or a reason in SHARED) fails test_every_route."""
import ast
import contextvars
import datetime as dt
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

import anyio
import httpx2
import numpy as np
import pytest
from starlette.testclient import TestClient

from alldayrec import model_client
from alldayrec import asr
from alldayrec import audio
from alldayrec import auth
from alldayrec import core
from alldayrec import db
from alldayrec import device_pipeline
from alldayrec import gain
from alldayrec import infer
from alldayrec import monitor
from alldayrec import perf
from alldayrec import pipeline_state
from alldayrec import routes_api, routes_speakers
from alldayrec import server
from alldayrec import sounds
from alldayrec import summary
from alldayrec import tenant
from alldayrec import time_protocol
from alldayrec import voiceprint_backfill
from alldayrec import ws
from test_backlog import PIECE_S, SR, hear, rig, tone, wav

DEV = "iPhone"  # both tenants have one
TODAY = dt.date.today().isoformat()
CID = "c" + TODAY.replace("-", "") + "100000"  # both have this conversation, each its own
AT = f"{TODAY}T10:00:05.000"
MS = int(dt.datetime.fromisoformat(AT).timestamp() * 1000)
OGG = subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=f=440:d=2:r=16000", "-c:a", "libopus", "-f", "ogg", "pipe:1"],
                     capture_output=True, check=True).stdout
VEC = np.ones(4) / 2
TODO = db.todo_ids(CID, [{"text": "MARKa 待办"}])[0]  # a's todo (seed); b's has another id


def make(root: Path, id: str, token: str) -> tenant.Tenant:
    t = tenant.Tenant(id, token, root / id, root / id)
    t.data.mkdir(parents=True)
    tenant.call(t, db.init)
    return t


def seed(t: tenant.Tenant):
    """Everything a tenant keeps, each text holding MARK<id>: the store, the recordings, its state in memory."""
    mark = f"MARK{t.id}"

    def store():
        with db.tx() as c:
            db.insert_sentences(c, [dict(id="f1", start=AT, end=f"{TODAY}T10:00:09.000", speaker="S1", text=f"{mark} 说的话", source=DEV)])
            db.insert_drafts(c, [dict(id="d1", start=f"{TODAY}T23:59:00.000", end=f"{TODAY}T23:59:01.000", speaker="S1", text=f"{mark} 初稿",
                                      source=DEV)])
            db.insert_conversation(c, dict(id=CID, start=f"{TODAY}T10:00:00.000", end=f"{TODAY}T10:30:00.000", participants=["我", "S1"],
                                           speech_s=600, sentences=1, device=DEV))
            db.put_summary({"conversation": CID, "status": "done", "prompt_version": 8, "title": f"{mark} 标题", "summary": mark, "tags": [mark],
                            "people": [{"who": "S1", "points": [mark]}],
                            "todos": [{"owner": "我", "text": f"{mark} 待办", "due": "今天", "due_date": TODAY}]}, c)
            db.insert_voices(c, [{"conv": CID, "label": "S1", "device": "live", "n": 3, "speech_s": 10, "k": 1, "e": VEC, "clip": f"{mark}.ogg",
                                  "clip_start": AT, "clip_end": f"{TODAY}T10:00:07.000", "clip_text": mark}])
            c.execute("INSERT INTO people VALUES (?, 1, ?)", (f"{mark}人", db.blob(VEC)))
            c.execute("INSERT INTO aliases VALUES (?, ?)", (f"{mark}哥", f"{mark}人"))
            c.execute("INSERT INTO terms VALUES (?, ?)", (f"{mark}词", AT))
            c.execute("INSERT INTO reports (at, note, page, sentence, device, start, row) VALUES (?, ?, 'live', 'f1', ?, ?, '{}')",
                      (AT, f"{mark} 上报", DEV, AT))
            db.put_name_hints({"conv": CID, "names": [{"who": "S1", "name": f"{mark}人", "kind": "self", "at": AT, "by": "S1", "quote": mark}]}, c)
            db.put_kv(f"recap:{TODAY}", {"date": TODAY, "headline": mark, "todos": [], "highlights": [], "people": []}, c)
        db.put_profile({"name": f"{mark}人", "facts": [{"text": mark, "src": []}]})
        db.add_feedback(CID, f"{mark} 反馈")
        db.put_device_log(DEV, [{"src": "app", "seq": 1, "at": AT, "data": {"kind": mark}},
                                {"src": "app", "seq": 3, "at": AT, "data": {"kind": "mic_lost", "reason": mark}}])  # GET /api/phone-spans
        db.add_device_status(DEV, AT, {"battery": 50, "note": mark})
        gain.put(DEV, 0, 3.0, note=mark)  # GET /api/device-gain; /api/audio, /api/listen: each its own offset
        with db.tx() as c:  # a quiet minute of a's own (/api/sounds/day, a conversation's tags) and a 不对 on it
            sounds.write(c, DEV, "mn10_as", sounds.row("mn10_as", MS, np.full(60 * SR, 5, np.int16), np.full((6, 527), 0.01, np.float32)), (), 3.0)
            c.execute("INSERT INTO sound_wrong (at, device, start_ms, end_ms, event, model, conv) VALUES (?, ?, ?, ?, 'quiet', 'mn10_as@x', ?)",
                      (AT, DEV, MS, MS + 60_000, mark))
        db.add_call("final", f"engine-{mark}", DEV, 100)
        db.add_balance("stepfun", 1.0)
        audio.save(DEV, MS, OGG, "audio/ogg")
        (t.data / "voices" / "clips").mkdir(parents=True)
        (t.data / "voices" / "clips" / f"{mark}.ogg").write_bytes(OGG)
    tenant.call(t, store)
    t.events.append({"type": "event", "at": AT, "kind": "info", "text": mark})
    t.sound = True  # SOUND_MODEL: the fixture two
    t.voice_tools = True
    t.client_perf = True
    t.devices[DEV] = pipeline_state.PipelineState(
        conversation={"start": f"{TODAY}T11:00:00.000", "end": f"{TODAY}T11:01:00.000", "sentences": 1, "speech_s": 30,
                      "device": DEV, "note": mark},
        live={"start": f"{TODAY}T11:00:00.000", "topics": [{"title": mark}], "messages": []})


def snapshot(t: tenant.Tenant) -> str:
    """Every row of its store and every file of it, as one hash; not its perf_* rows (its own requests are timed there)."""
    def rows():
        c = db.conn()
        return [(name, sorted(map(tuple, c.execute(f"SELECT * FROM {name}")))) for (name,) in
                c.execute("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'perf_%' ORDER BY name")]
    files = sorted((str(p.relative_to(t.data)), p.read_bytes()) for p in t.data.rglob("*") if p.is_file() and not p.name.startswith("live.db"))
    return hashlib.sha256(repr((tenant.call(t, rows), files)).encode()).hexdigest()


# what a's token is sent to, route by route: (method, path, request kwargs)
REQUESTS = {
    ("POST", "/api/late-backfill"): ("POST", "/api/late-backfill", dict(params={"days": 1, "dry_run": False})),
    ("POST", "/api/late-requeue"): ("POST", "/api/late-requeue", dict(params={"device": DEV})),
    ("POST", "/api/split"): ("POST", "/api/split", dict(params={"since": TODAY, "apply": True})),  # a's 30 min one: split in two
    ("POST", "/api/split/recheck"): ("POST", "/api/split/recheck", dict(params={"since": TODAY, "apply": True})),
    ("POST", "/api/chunks"): ("POST", "/api/chunks", dict(params={"device": DEV, "start": MS + 60_000}, content=OGG, headers={"content-type": "audio/ogg"})),
    ("POST", "/api/chunks/end"): ("POST", "/api/chunks/end", dict(params={"device": DEV, "t": MS + 62_000})),
    ("POST", "/api/hold/release"): ("POST", "/api/hold/release", dict(params={"device": DEV})),
    ("GET", "/api/devices"): ("GET", "/api/devices", {}),
    ("PATCH", "/api/devices/{device_id}"): ("PATCH", "/api/devices/missing", dict(json={"alias": "Demo"})),
    ("POST", "/api/import-batches"): ("POST", "/api/import-batches", dict(json={"batch": "import-sample", "request_id": "one"})),
    ("POST", "/api/device-status"): ("POST", "/api/device-status", dict(params={"device": DEV}, json={"battery": 1})),
    ("POST", "/api/device-log"): ("POST", "/api/device-log", dict(params={"device": DEV}, json=[{"src": "app", "seq": 2, "at": MS, "data": {"kind": "x"}}])),
    ("GET", "/api/device-log"): ("GET", "/api/device-log", dict(params={"device": DEV, "since": TODAY})),
    ("GET", "/api/coverage"): ("GET", "/api/coverage", dict(params={"device": DEV, "since": MS - 60_000, "until": MS + 60_000})),
    ("GET", "/api/quality"): ("GET", "/api/quality", dict(params={"device": DEV, "since": TODAY, "until": TODAY})),
    ("GET", "/api/phone-spans"): ("GET", "/api/phone-spans", dict(params={"since": TODAY, "until": "9999"})),
    ("GET", "/api/calls"): ("GET", "/api/calls", dict(params={"since": TODAY})),
    ("GET", "/api/perf"): ("GET", "/api/perf", dict(params={"day": TODAY})),
    ("POST", "/api/perf/client"): ("POST", "/api/perf/client", dict(json={"events": [{"kind": "avail", "source": "web", "platform": "ios", "app_ver": "1.7.0", "route": "/", "name": "complete", "ok": 1, "ms": 320}]})),
    ("GET", "/api/perf/client"): ("GET", "/api/perf/client", dict(params={"day": TODAY})),
    ("GET", "/api/upgrades"): ("GET", "/api/upgrades", dict(params={"device": DEV, "since": TODAY})),
    ("GET", "/api/client-config"): ("GET", "/api/client-config", {}),
    ("GET", "/api/app-setup"): ("GET", "/api/app-setup", {}),
    ("GET", "/api/events"): ("GET", "/api/events", {}),
    ("GET", "/api/live"): ("GET", "/api/live", {}),
    ("POST", "/api/live/{device}"): ("POST", f"/api/live/{DEV}", {}),
    ("GET", "/api/status"): ("GET", "/api/status", {}),
    ("GET", "/api/lang"): ("GET", "/api/lang", {}),
    ("PUT", "/api/lang"): ("PUT", "/api/lang", dict(json={"lang": "en"})),
    ("GET", "/api/timezone"): ("GET", "/api/timezone", {}),
    ("PUT", "/api/timezone"): ("PUT", "/api/timezone", dict(json={"timezone": "UTC"})),
    ("GET", "/api/sentences"): ("GET", "/api/sentences", {}),
    ("GET", "/api/conversations"): ("GET", "/api/conversations", {}),
    ("GET", "/api/days"): ("GET", "/api/days", {}),
    ("GET", "/api/calendar"): ("GET", "/api/calendar", {}),
    ("GET", "/api/search"): ("GET", "/api/search", dict(params={"q": "说的话"})),
    ("GET", "/api/sounds/day"): ("GET", "/api/sounds/day", dict(params={"date": TODAY})),
    ("POST", "/api/sounds/wrong"): ("POST", "/api/sounds/wrong", dict(json={"device": DEV, "start_ms": MS, "end_ms": MS + 60_000, "event": "quiet", "conv": "MARKa"})),
    ("DELETE", "/api/sounds/wrong/{wrong_id}"): ("DELETE", "/api/sounds/wrong/999", {}),  # none of a's: 404
    ("GET", "/api/sounds/wrong"): ("GET", "/api/sounds/wrong", {}),
    ("POST", "/api/ask"): ("POST", "/api/ask", dict(json={"q": "说过什么？"})),
    ("POST", "/api/ask/live/{device}"): ("POST", f"/api/ask/live/{DEV}", dict(json={"start": MS, "end": MS + 2000})),
    ("POST", "/api/ask/voice"): ("POST", "/api/ask/voice", dict(content=OGG, headers={"content-type": "audio/ogg"})),
    ("POST", "/mcp"): ("POST", "/mcp", dict(json={"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "grep", "arguments": {"q": "说的话"}}})),
    ("DELETE", "/mcp"): ("DELETE", "/mcp", {}),
    ("GET", "/mcp"): ("GET", "/mcp", {}),
    ("GET", "/api/mcp-links"): ("GET", "/api/mcp-links", {}),
    ("POST", "/api/mcp-links"): ("POST", "/api/mcp-links", dict(json={"label": "MARKa Agent"})),
    ("DELETE", "/api/mcp-links/{link_id}"): ("DELETE", "/api/mcp-links/not-present", {}),
    ("GET", "/api/recap"): ("GET", "/api/recap", {}),
    ("GET", "/api/memory"): ("GET", f"/api/memory?conversation={CID}", {}),
    ("POST", "/api/memory"): ("POST", "/api/memory", dict(json={"kind": "project", "text": "MARKa project", "members": [CID]})),
    ("GET", "/api/todos/due"): ("GET", "/api/todos/due", {}),
    ("GET", "/api/todos/auto"): ("GET", "/api/todos/auto", {}),
    ("DELETE", "/api/todos/{todo_id}/auto"): ("DELETE", f"/api/todos/{TODO}/auto", {}),
    ("PUT", "/api/todos/{todo_id}/mark"): ("PUT", f"/api/todos/{TODO}/mark", dict(json={"mark": "done"})),
    ("DELETE", "/api/todos/{todo_id}/mark"): ("DELETE", f"/api/todos/{TODO}/mark", {}),
    ("POST", "/api/todos/marks"): ("POST", "/api/todos/marks", dict(json={"ids": [TODO], "mark": "wrong"})),
    ("PUT", "/api/todos/{todo_id}/restore"): ("PUT", f"/api/todos/{TODO}/restore", {}),
    ("DELETE", "/api/todos/{todo_id}/restore"): ("DELETE", f"/api/todos/{TODO}/restore", {}),
    ("POST", "/api/recap/{date}"): ("POST", f"/api/recap/{TODAY}", {}),
    ("GET", "/api/tags"): ("GET", "/api/tags", {}),
    ("GET", "/api/conversation/{conv_id}"): ("GET", f"/api/conversation/{CID}", {}),
    ("GET", "/api/audio-retention"): ("GET", "/api/audio-retention", {}),
    ("PUT", "/api/audio-retention"): ("PUT", "/api/audio-retention", dict(json={"audio_retention_days": 30})),
    ("GET", "/api/episode/{ep_id}"): ("GET", "/api/episode/e20260101100000", {}),
    ("POST", "/api/episode/{ep_id}/unmerge"): ("POST", "/api/episode/e20260101100000/unmerge", {}),
    ("POST", "/api/conversation/{conv_id}/feedback"): ("POST", f"/api/conversation/{CID}/feedback", dict(json={"text": "不对"})),
    ("GET", "/api/feedback"): ("GET", "/api/feedback", {}),
    ("POST", "/api/conversation/{conv_id}/live"): ("POST", f"/api/conversation/{CID}/live", dict(json={"from": AT, "to": AT})),
    ("DELETE", "/api/conversation/{conv_id}/live"): ("DELETE", f"/api/conversation/{CID}/live", dict(json={"from": AT, "to": AT})),
    ("POST", "/api/conversation/{conv_id}/summarize"): ("POST", f"/api/conversation/{CID}/summarize", {}),
    ("GET", "/api/names"): ("GET", "/api/names", {}),
    ("GET", "/api/people"): ("GET", "/api/people", {}),
    ("POST", "/api/people"): ("POST", "/api/people", dict(json={"display_name": "Sam"})),
    ("GET", "/api/people/{person_id}"): ("GET", "/api/people/missing", {}),
    ("PATCH", "/api/people/{person_id}"): ("PATCH", "/api/people/missing", dict(json={"role": "chef"})),
    ("POST", "/api/people/{person_id}/merge"): ("POST", "/api/people/missing/merge", dict(json={"target_id": "other"})),
    ("POST", "/api/people/{person_id}/split"): ("POST", "/api/people/missing/split", dict(json={"feedback_id": 1})),
    ("POST", "/api/conversation/{conv_id}/rename"): ("POST", f"/api/conversation/{CID}/rename", dict(json={"from": "S1", "to": "MARKa人"})),
    ("POST", "/api/speakers/evidence"): ("POST", "/api/speakers/evidence", dict(json={"id": "unknown", "action": "confirm"})),
    ("GET", "/api/person/{name}/speech"): ("GET", "/api/person/MARKa人/speech", {}),
    ("GET", "/api/speakers"): ("GET", "/api/speakers", {}),
    ("GET", "/api/speakers/{gid}"): ("GET", "/api/speakers/{gid}", {}),  # gid: the first group a's /api/speakers lists
    ("GET", "/api/speakers/{gid}/halves"): ("GET", "/api/speakers/{gid}/halves", {}),
    ("POST", "/api/speakers/{gid}/split"): ("POST", "/api/speakers/{gid}/split", dict(json={"voices": [f"{CID}|S1"]})),  # all of it: 400
    ("POST", "/api/speakers/name"): ("POST", "/api/speakers/name", dict(json={"group": "{gid}", "name": "老王"})),
    ("POST", "/api/speakers/detach"): ("POST", "/api/speakers/detach", dict(json={"conv": CID, "label": "老王", "group": "{gid}"})),
    ("POST", "/api/speakers/undo"): ("POST", "/api/speakers/undo", dict(json={"undo": "x"})),  # none of a's: 409
    ("GET", "/api/conversation/{conv_id}/speakers"): ("GET", f"/api/conversation/{CID}/speakers", {}),
    ("GET", "/api/aliases"): ("GET", "/api/aliases", {}),
    ("POST", "/api/aliases"): ("POST", "/api/aliases", dict(json={"alias": "王哥", "name": "老王"})),
    ("GET", "/api/terms"): ("GET", "/api/terms", {}),
    ("POST", "/api/terms/local"): ("POST", "/api/terms/local", dict(json={"word": "AllDayRec", "ignored": True})),
    ("POST", "/api/terms"): ("POST", "/api/terms", dict(json={"term": "灵犀"})),
    ("GET", "/api/person/{name}"): ("GET", "/api/person/MARKa人", {}),
    ("POST", "/api/person/{name}/profile"): ("POST", "/api/person/MARKa人/profile", {}),
    ("GET", "/api/voice-clip/{name}"): ("GET", "/api/voice-clip/MARKb.ogg", {}),  # the other's clip: not found here
    ("GET", "/api/self"): ("GET", "/api/self", {}),
    ("POST", "/api/self"): ("POST", "/api/self", dict(json={"answer": "later"})),
    ("GET", "/api/voice-check"): ("GET", "/api/voice-check", {}),
    ("POST", "/api/voice-check"): ("POST", "/api/voice-check", dict(json={"answer": "later"})),
    ("GET", "/api/audio"): ("GET", "/api/audio", dict(params={"start": AT, "end": f"{TODAY}T10:00:06.000", "device": DEV})),
    ("GET", "/api/conversation/{conv_id}/audio"): ("GET", f"/api/conversation/{CID}/audio", dict(params={"fmt": "wav"})),  # a's device's
    ("GET", "/api/listen"): ("GET", "/api/listen", dict(params={"device": DEV})),
    ("GET", "/api/device-gain"): ("GET", "/api/device-gain", {}),
    ("PUT", "/api/sentences/{sid}/star"): ("PUT", "/api/sentences/f1/star", dict(json={"device": DEV})),
    ("POST", "/api/sentences/{sid}/report"): ("POST", "/api/sentences/f1/report",
                                              dict(json={"note": "MARKa 上报", "page": "live", "row": {"start": AT, "source": DEV}})),
    ("GET", "/api/reports"): ("GET", "/api/reports", {}),
    ("GET", "/api/recognition-feedback"): ("GET", "/api/recognition-feedback", {}),
    ("POST", "/api/recognition-feedback"): ("POST", "/api/recognition-feedback", dict(json={})),
    ("GET", "/api/stars"): ("GET", "/api/stars", {}),
    ("DELETE", "/api/sentences/{sid}/star"): ("DELETE", "/api/sentences/f1/star", {}),
    ("POST", "/api/sentences/{sid}/speaker"): ("POST", "/api/sentences/f1/speaker", dict(json={"conv": CID, "to": "我"})),
    ("GET", "/api/voiceprint"): ("GET", "/api/voiceprint", dict(params={"sentence": "f1"})),  # its audio: a's recording
    ("GET", "/api/voiceprint/compare"): ("GET", "/api/voiceprint/compare", dict(params={"sentence": "f1", "person": "MARKa人"})),
    ("GET", "/api/voiceprint/nearest"): ("GET", "/api/voiceprint/nearest", dict(params={"sentence": "f1"})),  # a's people only
    ("GET", "/api/transcript/window"): ("GET", "/api/transcript/window", dict(params={"at": AT, "device": DEV})),
    ("GET", "/api/voiceprints/state"): ("GET", "/api/voiceprints/state", {}),
    ("GET", "/api/voiceprints/clips"): ("GET", "/api/voiceprints/clips", {}),
    ("POST", "/api/voiceprints/clips/skip"): ("POST", "/api/voiceprints/clips/skip", {}),
    ("POST", "/api/voiceprints/ignore"): ("POST", "/api/voiceprints/ignore", dict(json={"embedding": [1.0] + [0.0] * 191, "label": "tv"})),
    ("DELETE", "/api/voiceprints"): ("DELETE", "/api/voiceprints", {}),
    ("POST", "/api/recorder-ownership/certificate"): ("POST", "/api/recorder-ownership/certificate", dict(json={})),
    ("POST", "/api/recorder-ownership/query"): ("POST", "/api/recorder-ownership/query", dict(json={})),
    ("POST", "/api/recorder-ownership/claim"): ("POST", "/api/recorder-ownership/claim", dict(json={})),
    ("POST", "/api/recorder-ownership/share"): ("POST", "/api/recorder-ownership/share", dict(json={})),
    ("POST", "/api/recorder-ownership/lease"): ("POST", "/api/recorder-ownership/lease", dict(json={})),
    ("POST", "/api/recorder-ownership/renew"): ("POST", "/api/recorder-ownership/renew", dict(json={})),
    ("POST", "/api/recorder-ownership/release"): ("POST", "/api/recorder-ownership/release", dict(json={})),
    ("POST", "/api/recorder-ownership/grant"): ("POST", "/api/recorder-ownership/grant", dict(json={})),
    ("POST", "/api/recorder-ownership/commit"): ("POST", "/api/recorder-ownership/commit", dict(json={})),
    ("POST", "/api/recorder-ownership/result"): ("POST", "/api/recorder-ownership/result", dict(json={})),
    ("POST", "/api/recorder-ownership/close"): ("POST", "/api/recorder-ownership/close", dict(json={})),
}
SHARED = {  # routes with no tenant data: the same for every tenant, by design
    "/": "the web app's page", "/conversations": "page", "/c/{conv_id}": "page", "/episode/{ep_id}": "page", "/record": "page", "/import": "page", "/speakers": "page",
    "/live": "page", "/me": "page", "/todos": "page", "/calendar": "page", "/progress": "page", "/connect": "page", "/terms": "page", "/p/{name}": "page", "/device/{name}": "page",
    "/assets/{name}": "the web app's files", "/app.apk": "the Android app: one for all", "/api/app/latest": "the Android app's version",
    "/api/firmware": "the recorders' firmware: one shelf for all", "/api/firmware/{model}/{version}": "firmware",
    "/api/firmware/latest": "firmware", "/api/firmware/{model}/{version}.zip": "firmware",
    "/api/firmware/{model}/mcumgr_smp/{version}.{ext}": "firmware",
    "/api/addresses": "this machine's IPs for the 连接手机 page: the process's, not a tenant's (a token still needed)",
    "/openapi.json": "FastAPI's", "/docs": "FastAPI's", "/docs/oauth2-redirect": "FastAPI's", "/redoc": "FastAPI's",
    "/api/health": "no tenant (test_health)",
    "/api/pair/request": "direct-only when enabled; no tenant (test_pairing)",
    "/api/pair/status/{request_id}": "initiating peer and poll secret; one approving tenant only (test_pairing)",
    "/api/pair/verify": "server proof bound to the supplied key id (test_pairing)",
    "/api/pair/requests": "only pending codes shared by authenticated accounts (test_pairing)",
    "/api/pair/requests/{request_id}/approve": "binds to the current tenant (test_pairing)",
    "/api/pair/requests/{request_id}/reject": "closes a pending request (test_pairing)",
}


def routes() -> set[tuple[str, str]]:
    out = set()

    def walk(rs):
        for r in rs:
            if hasattr(r, "path"):
                out.update((m, r.path) for m in (getattr(r, "methods", None) or {"WS"}) - {"HEAD"})
            else:
                walk(r.original_router.routes)
    walk(server.app.routes)
    return out


def test_every_route():
    missing = [r for r in routes() if r not in REQUESTS and r[1] not in SHARED and r not in (("WS", "/ws"), ("WS", "/api/ask/voice/ws"))]  # test_websocket
    assert not missing, f"routes without an isolation check (REQUESTS) or a reason (SHARED): {sorted(missing)}"


def test_every_page_is_served():
    """Each path of the web app's router has its page here: else a reload of it, or the App opening it, is a 404."""
    pages = re.findall(r'path: "([^"]+)"', (Path(__file__).parent.parent / "web/src/router.ts").read_text())
    served = {re.sub(r"\{\w+\}", "{}", p) for m, p in routes() if m == "GET"}
    missing = [p for p in pages if re.sub(r":\w+", "{}", p) not in served]
    assert pages and not missing, f"router.ts paths the server does not serve: {missing}"


@pytest.fixture
def two(tmp_path, monkeypatch):
    a, b = make(tmp_path, "a", "ta"), make(tmp_path, "b", "tb")
    for t in (a, b):
        seed(t)
    monkeypatch.setattr(core, "TENANTS", [a, b])
    monkeypatch.setitem(core.state, "embed", lambda x: VEC)
    monkeypatch.setenv("SOUND_MODEL", "mn10_as")  # every tenant's sound events on (seed)
    return a, b


def test_routes(two, monkeypatch):
    """a's token through every route: a's data, never b's (in the answer, in what the model is sent), b's store and
    files untouched; b's own token sees b's."""
    a, b = two
    monkeypatch.setenv("PERSON_EVIDENCE_TENANTS", "a")
    monkeypatch.setenv("LOCAL_TERMS_TENANTS", "a")
    prompts, kinds = [], set()

    def more():  # a's conversation as two talks around a 130 s pause, for POST /api/split
        with db.tx() as c:
            db.insert_sentences(c, [dict(id=f"s{m}", start=f"{TODAY}T10:{m:02}:00.000", end=f"{TODAY}T10:{m:02}:50.000", speaker="S1",
                                         text=f"MARKa {m}", source=DEV) for m in (1, 2, 3, 6, 7, 8)])
    tenant.call(a, more)

    async def llm(messages, timeout=300, kind="summary", **extra):
        prompts.append(json.dumps(messages, ensure_ascii=False))
        kinds.add(kind)
        if kind == "split":
            return {"choices": [{"message": {"content": json.dumps({"parts": [
                {"start": "10:00:05", "kind": "交谈", "scene": "a"}, {"start": "10:06:00", "kind": "交谈", "scene": "b"}]})}}]}
        if kind == "ask" and not any(m["role"] == "tool" for m in messages):
            return {"choices": [{"message": {"tool_calls": [{"id": "t1", "type": "function",
                                                              "function": {"name": "grep", "arguments": '{"q": "说的话"}'}}]}}]}
        return {"choices": [{"message": {"content": json.dumps({"headline": "h", "answer": "a"}) if kind != "ask" else f"好 [{CID}]"}}]}
    monkeypatch.setattr(model_client, "call", llm)
    monkeypatch.setattr(perf, "SLOW_MS", 0)  # every request a row of its own, in its tenant's store

    async def heard(x, partial=None):  # a spoken question
        return [{"start_ms": 0, "end_ms": 1000, "text": "说过什么？"}]
    monkeypatch.setitem(asr.PROVIDERS, asr.DRAFT_ENGINE, heard)
    before = snapshot(b)

    async def run():
        async with httpx2.AsyncClient(transport=httpx2.ASGITransport(app=server.app), base_url="http://live.test") as c:
            as_a = {"Authorization": "Bearer ta"}
            gid = (await c.get("/api/speakers?others=1", headers=as_a)).json()["cards"][0]["id"]  # one 10 s voice: folded
            for key, (method, path, kw) in REQUESTS.items():
                kw, path = dict(kw), path.replace("{gid}", gid)
                if "json" in kw:
                    kw["json"] = json.loads(json.dumps(kw["json"]).replace("{gid}", gid))
                headers = kw.pop("headers", {})
                assert (await c.request(method, path, headers=headers, **kw)).status_code == 401, (key, "no token: refused")
                r = await c.request(method, path, headers={**as_a, **headers}, **kw)
                if path == "/api/terms/local":
                    assert r.status_code == 200
                assert r.status_code < 500, (key, r.status_code, r.text[:300])
                assert b"MARKb" not in r.content and b'"tb"' not in r.content, (key, r.text[:300])
            local = (await c.get("/api/terms", headers=as_a)).json()["local"]
            assert any(item["word"] == "AllDayRec" and item["ignored"] for item in local)
            as_b = {"Authorization": "Bearer tb"}
            assert "local" not in (await c.get("/api/terms", headers=as_b)).json()
            assert (await c.post("/api/terms/local", headers=as_b, json={"word": "AllDayRec", "ignored": True})).status_code == 404
            assert (await c.get("/api/app-setup", headers=as_a)).json() == {"token": "ta"}
            got = (await c.get(f"/api/conversation/{CID}", headers={"Authorization": "Bearer tb"})).json()
            assert got["summary"]["title"] == "MARKb 标题" and "MARKa" not in json.dumps(got, ensure_ascii=False), "b's token: b's"
            assert (await c.get("/api/status", headers={"Cookie": "token=tb"})).json()["devices"][0]["conversation"]["note"] == "MARKb"
            for tok, mark in (("ta", "MARKa"), ("tb", "MARKb")):  # each its own silent stretch: the check above is not empty
                got = (await c.get("/api/phone-spans", params={"since": TODAY, "until": "9999"}, headers={"Authorization": f"Bearer {tok}"})).json()
                assert [x["reason"] for x in got] == [mark], (tok, got)
            r = await c.get("/?token=tb")
            assert r.status_code == 303 and "token=tb" in r.headers["set-cookie"], "?token= of b: b's cookie"
    anyio.run(run)
    assert prompts and not [p for p in prompts if "MARKb" in p], "the model saw nothing of b's"
    assert any("MARKa" in p for p in prompts), "ask's tools read a's store"
    assert snapshot(b) == before, "nothing of b's changed"
    assert "split" in kinds and tenant.call(a, lambda: [c["start"][11:19] for c in db.conversations(TODAY, "9999")]) == ["10:00:00", "10:06:00"]
    timed = lambda t: tenant.call(t, lambda: {r[0] for r in db.conn().execute("SELECT route FROM perf_requests")})
    expected = {"/api/status", "/api/conversation/{conv_id}", "/api/phone-spans", "/api/terms", "/api/terms/local"}
    assert timed(b) == expected and "/api/perf" in timed(a), "each request timed in its own store"
    assert b.events[-1]["text"] == "MARKb" and len(b.events) == 1 and b.devices[DEV].conversation["note"] == "MARKb"
    assert a.chunks and b.chunks is None, "the upload is a's"
    assert a.lang == "en" and b.lang == "zh", "a's PUT /api/lang is a's"
    assert b.summaries[1].statistics().current_buffer_used == 0 and a.summaries[1].statistics().current_buffer_used >= 1


def test_health(two):
    """GET /api/health answers without a token; every other route still wants one."""
    c = TestClient(server.app)  # no `with`: the lifespan does not start
    assert c.get("/api/health").json() == {"ok": True}
    assert c.get("/api/status").status_code == 401


class ManagedProvider(auth.BaseAuthProvider):
    fallback_to_static = True
    hide_operator_diagnostics = True


@pytest.mark.parametrize("managed", [False, True])
def test_progress_diagnostics(two, monkeypatch, managed):
    if managed:
        monkeypatch.setattr(auth, "_provider", ManagedProvider())
    monkeypatch.setitem(core.state, "commit", "internal-build")
    private = {"engine", "draft_engine", "fallback_engine", "commit", "balance"}
    for t in two:
        t.memory_capture = True
        st = t.devices[DEV]
        st.draft = {"engine": "internal-draft"}
        st.refine = {"error": "internal-trace"} if t is two[0] else {"at": AT, "ms": 20, "engine": "internal-final"}
        c = TestClient(server.app, headers={"Authorization": f"Bearer {t.token}"})
        status = c.get("/api/status").json()
        assert {"recording", "last_audio", "devices", "recorders", "imports", "lang", "summaries_pending",
                "memory_capture", "client_perf", "sound_events"} <= status.keys()
        assert status["devices"][0]["device"] == DEV
        assert status["refine"] == status["devices"][0]["refine"]
        calls = c.get("/api/calls", params={"since": TODAY}).json()
        events = c.get("/api/events").json()
        if managed:
            assert private.isdisjoint(status) and "internal-" not in json.dumps(status)
            assert status["refine"] == ({"error": "—"} if t is two[0] else {"at": AT, "ms": 20})
            assert calls == {"calls": []} and events == []
            assert "lr_stepfun_balance" not in tenant.call(t, monitor.metrics)
        else:
            assert private <= status.keys() and status["commit"] == "internal-build"
            assert status["balance"]["cny"] == calls["balance"]["cny"] == 1
            assert calls["calls"] and events and status["draft"] == st.draft and status["refine"] == st.refine
        assert "internal-" in str(st.refine)
        for path in ("/api/perf", "/api/perf/client"):
            assert c.get(path, params={"day": TODAY}).status_code == (404 if managed else 200)

        async def push():
            tenant.enter(t)
            await ws.broadcast(t.events[0])
            await monitor.status_loop()

        with c.websocket_connect("/ws") as w:
            task = w.portal.start_task_soon(push)
            try:
                if not managed:
                    assert w.receive_json() == events[0]
                msg = w.receive_json()
                assert msg["type"] == "status" and msg["devices"][0]["device"] == DEV
                assert private.intersection(msg) == (set() if managed else private)
                assert ("internal-" in json.dumps(msg)) != managed
            finally:
                task.cancel()


def test_managed_nested_results():
    raw = {"model": "private-model", "usage": {"prompt_tokens": 7}}
    summary = {**raw, "conversation": CID, "status": "failed", "error": "private-error"}
    result = time_protocol.managed_view({
        "profile": raw, "gate": raw, "episode": {**raw, "summary": summary},
        "short": {**summary, "model": None}, "hw": {"model": "recorder"},
        "rows": [{"engine": "private-engine", "processing": {**raw, "commit": "private-build", "timing": "word"}}],
    })
    assert "private-" not in json.dumps(result)
    assert result["episode"]["summary"]["model"] == "managed"
    assert result["episode"]["summary"]["error"].startswith("[llm_failed]")
    assert result["short"]["model"] is None and result["hw"]["model"] == "recorder"
    assert result["rows"] == [{"processing": {"timing": "word"}}]
    assert summary["model"] == "private-model" and summary["error"] == "private-error"


@pytest.mark.parametrize("managed", [False, True])
def test_historical_summary(two, monkeypatch, managed):
    t = two[0]
    stored = {**tenant.call(t, db.summary, CID), "model": "fixture-model", "error": "[resummarize_failed] fixture-error"}
    tenant.call(t, db.put_summary, stored)
    if managed:
        monkeypatch.setattr(auth, "_provider", ManagedProvider())
    client = TestClient(server.app, headers={"Authorization": "Bearer ta"})
    detail = client.get(f"/api/conversation/{CID}").json()["summary"]
    with client.websocket_connect("/ws") as w:
        async def push():
            tenant.enter(t)
            await ws.broadcast({"type": "summary", **db.summary(CID)})
        w.portal.call(push)
        message = w.receive_json()
    for result in (detail, message):
        assert result["summary"] == stored["summary"]
        assert result["model"] == ("managed" if managed else stored["model"])
        assert result["error"].startswith("[resummarize_failed]")
        assert ("fixture-error" in result["error"]) != managed
    assert tenant.call(t, db.summary, CID) == stored


@pytest.mark.parametrize("managed", [False, True])
def test_provider_errors(two, monkeypatch, managed, caplog):
    if managed:
        monkeypatch.setattr(auth, "_provider", ManagedProvider())
    client = TestClient(server.app, headers={"Authorization": "Bearer ta"})

    async def fail(*args, **kwargs):
        raise RuntimeError("private-provider")

    monkeypatch.setattr(routes_api.ask, "ask", fail)
    monkeypatch.setattr(routes_api, "write_recap", fail)
    monkeypatch.setattr(routes_speakers.person_profiles, "make_profile", fail)
    monkeypatch.setattr(asr, "ENGINE", "fixture")
    monkeypatch.setattr(asr, "DRAFT_ENGINE", "fixture")
    monkeypatch.setattr(asr, "ENGINE_FALLBACK", "")
    monkeypatch.setattr(asr, "engine_segs", fail)
    for path, body, message in [
        ("/api/ask", {"json": {"q": "hello"}}, "[llm_failed] 模型调用失败"),
        (f"/api/recap/{TODAY}", {}, "[llm_failed] 模型调用失败"),
        ("/api/person/demo/profile", {}, "[llm_failed] 生成失败"),
        ("/api/ask/voice", {"content": OGG}, "[asr_failed] 语音识别失败"),
    ]:
        response = client.post(path, **body)
        assert response.status_code == 502
        assert response.json()["detail"] == message + ("" if managed else "：RuntimeError('private-provider')")
    assert "profile generation failed: RuntimeError('private-provider')" in caplog.text
    with client.websocket_connect("/api/ask/voice/ws") as w:
        w.send_bytes(bytes(32000))
        w.send_json({"type": "end"})
        assert w.receive_json() == {"type": "error", "error": response.json()["detail"]}


def test_balance_policy(two, monkeypatch):
    async def sample():
        return 42

    def count(t):
        return tenant.call(t, lambda: db.conn().execute("SELECT count(*) FROM balances").fetchone()[0])

    monkeypatch.setattr(monitor.stepfun_asr, "balance", sample)
    before = list(map(count, two))
    with monkeypatch.context() as patch:
        patch.setattr(auth, "_provider", ManagedProvider())
        patch.setattr(monitor.stepfun_asr, "balance", lambda: pytest.fail("managed balance request"))
        anyio.run(monitor.balance_loop)
        assert list(map(count, two)) == before

    async def once():
        async with anyio.create_task_group() as tg:
            tg.start_soon(monitor.balance_loop)
            with anyio.fail_after(2):
                while count(two[0]) == before[0]:
                    await anyio.sleep(0.01)
            tg.cancel_scope.cancel()

    anyio.run(once)
    assert list(map(count, two)) == [before[0] + 1, before[1]]


def test_websocket(two, monkeypatch):
    """Each page gets its own tenant's pushes; a watch is its tenant's; a question said aloud is its tenant's call."""
    a, b = two
    c = TestClient(server.app)  # no `with`: the lifespan (the tenants' loops) does not start
    with c.websocket_connect("/ws", headers={"Authorization": "Bearer ta"}) as wa, \
            c.websocket_connect("/ws", headers={"Cookie": "token=tb"}) as wb:
        wa.send_json({"type": "watch", "wake": True})
        wb.send_json({"type": "ping"})
        async def push(t, msg):  # a push of t's (a pipeline's, a note's): it runs as t
            tenant.enter(t)
            await ws.broadcast(msg)
        for t, w, msg in ((b, wb, {"type": "event", "text": "MARKb"}), (a, wa, {"type": "event", "text": "MARKa"})):
            w.portal.call(push, t, msg)  # each WebSocket's own event loop (the test client's thread)
        assert wa.receive_json() == {"type": "event", "text": "MARKa"}, "a's first push is a's, b's went to b alone"
        assert wb.receive_json() == {"type": "event", "text": "MARKb"}
    assert a.watch_until > 0 and a.wake_at > 0 and b.watch_until == 0 and b.wake_at == 0
    assert not a.clients and not b.clients, "gone when they close"
    monkeypatch.setattr(asr, "ENGINE", "local")  # a question said aloud: heard whole (no stream), in its tenant's calls table
    monkeypatch.setattr(asr, "DRAFT_ENGINE", "fake")
    async def engine(x, partial=None):
        return [{"start_ms": 0, "end_ms": 1, "text": "嗯"}]
    monkeypatch.setitem(asr.PROVIDERS, "fake", engine)
    with c.websocket_connect("/api/ask/voice/ws", headers={"Cookie": "token=tb"}) as w:
        w.send_bytes(bytes(3200))
        w.send_json({"type": "end"})
        assert w.receive_json() == {"type": "final", "text": "嗯"}
    voice = lambda t: tenant.call(t, lambda: db.conn().execute("SELECT count(*) FROM calls WHERE engine = 'fake'").fetchone()[0])
    assert (voice(a), voice(b)) == (0, 1)
    with pytest.raises(Exception):
        with c.websocket_connect("/ws", headers={"Authorization": "Bearer nobody"}):
            pass


def test_pipelines_side_by_side(tmp_path, monkeypatch):
    """Both tenants' pipelines on a device of the same name at once: each finalizes only its own audio, keeps its own
    queue position and diarists; a rename in one teaches only its own diarists."""
    rig(tmp_path, monkeypatch, hear)  # the fake VAD, engines and LLM
    a, b = make(tmp_path, "a", "ta"), make(tmp_path, "b", "tb")
    a.seg_emb = True  # a keeps its segments' voiceprints, b (as by default) does not
    silence = np.zeros(PIECE_S * SR, np.int16)
    t0 = dt.datetime.fromtimestamp(round(dt.datetime.now().timestamp()) - 6 * PIECE_S)
    tones = {a: (1, 2), b: (51, 52)}
    finals = lambda: [r["text"] for r in db.sentences(core.iso(t0), "~", source=DEV)]

    async def one(t):
        tenant.enter(t)
        np.savez(t.data / "owner-redimnet2.npz", owner=np.array([1.0, 0, 0, 0]))
        for k, i in enumerate(tones[t]):
            audio.save(DEV, int((t0 + dt.timedelta(seconds=PIECE_S * k)).timestamp() * 1000),
                       wav(np.concatenate([silence[:10 * SR], tone(i, 3), silence[13 * SR:]])), "audio/wav")
        async with anyio.create_task_group() as tg:
            tg.start_soon(device_pipeline.pipeline, DEV)
            tg.start_soon(voiceprint_backfill.loop)
            for _ in range(120):
                if len(finals()) >= 2 and not db.has_pending_voiceprints(DEV, "", "~"):
                    break
                await anyio.sleep(0.5)
            dias[t.id] = list(t.dias)
            assert DEV in t.read_to, "a running pipeline has its own reader cursor"
            positions[t.id] = dict(t.read_to)
            tg.cancel_scope.cancel()
        return finals()

    got, dias, positions = {}, {}, {}

    async def both():
        async def keep(t):
            got[t.id] = await one(t)
        async with anyio.create_task_group() as tg:
            for t in (a, b):
                tg.start_soon(keep, t)
    anyio.run(both)
    assert got == {"a": ["1", "2"], "b": ["51", "52"]}, got
    assert DEV in positions["a"] and DEV in positions["b"] and a.read_to is not b.read_to
    assert not a.read_to and not b.read_to, "stopped readers cannot leave live read-ahead behind"
    assert a.devices[DEV].seg is not b.devices[DEV].seg
    assert len(dias["a"]) == len(dias["b"]) == 2 and not set(map(id, dias["a"])) & set(map(id, dias["b"])), "each its own diarists"
    assert not a.dias and not b.dias, "gone with their pipelines"
    embs = {t.id: tenant.call(t, lambda: db.conn().execute("SELECT * FROM seg_emb ORDER BY start_ms").fetchall()) for t in (a, b)}
    rows = tenant.call(a, db.sentences, core.iso(t0), "~", False, DEV)
    assert [(r["device"], r["part"], r["engine_speaker"], r["model"], r["gain_db"]) for r in embs["a"]] == [(DEV, 0, "SPEAKER_0", f"redimnet2-b6.onnx@{infer.MODELS[infer.EMB][:12]}", 0.0)] * 2
    owners = tenant.call(a, lambda: [r[0] for r in db.conn().execute("SELECT s.id FROM seg_emb e JOIN sentences s ON s.rowid = e.sentence AND s.source = e.device"
                                                                    " AND s.start = e.sentence_start ORDER BY e.start_ms")])
    assert owners == [r["id"] for r in rows], "each with its own row"
    assert [(r["start_ms"], r["end_ms"]) for r in embs["a"]] == [tuple(int(dt.datetime.fromisoformat(r[k]).timestamp() * 1000) for k in ("start", "end")) for r in rows]
    assert all(np.allclose(np.frombuffer(r["e"], np.float16), [0, 1, 0, 0]) for r in embs["a"]), "the voiceprint the diarist took, as float16"
    assert embs["b"] == [], "off: nothing kept"


def test_outside_any_tenant():
    """No tenant, no data: an error, never someone's store."""
    for f in (db.conn, lambda: audio.queued(DEV), lambda: ws.note("x"), monitor.status, lambda: tenant.T()):
        with pytest.raises(LookupError):
            contextvars.Context().run(f)


def test_asr_requests(two, monkeypatch):
    """Each tenant's hotwords (its terms and named people) go in its own ASR requests only, both side by side, the
    hotwords kept on each tenant (db.hotwords) as they are in the server."""
    from alldayrec import net
    a, b = two
    monkeypatch.setenv("STEPFUN_API_KEY", "k")
    sent = []

    def handler(req):
        sent.append(json.loads(req.content)["audio"]["input"]["transcription"]["hotwords"])
        return httpx2.Response(200, content=b'data: {"type": "transcript.text.done", "text": ""}\n\n')
    monkeypatch.setattr(net, "TRANSPORT", httpx2.MockTransport(handler))
    got = {}

    async def one(t):
        tenant.enter(t)
        for _ in range(2):
            await asr.stepfun_sse(np.zeros(1600, np.int16))
        got[t.id] = sent[-1]

    async def both():
        async with anyio.create_task_group() as tg:
            for t in (a, b):
                tg.start_soon(one, t)
    anyio.run(both)
    assert got == {"a": ["MARKa词", "MARKa人"], "b": ["MARKb词", "MARKb人"]} and len(sent) == 4
    assert not [w for w in sent if "MARKa词" in w and "MARKb词" in w]


def test_nothing_per_person_in_a_module():
    """The modules the server runs keep no mutable state at module level but these (none of them a person's): a cache
    or a dict added there would be shared by every tenant."""
    allowed = {"core": {"TENANTS", "state", "NO_CACHE"}, "asr": {"PROVIDERS", "refused_at", "REJECTED"}, "monitor": {"CHARGE"}, "ask": {"TOOLS", "SPECS"},
               "db": {"_on_conversation_deleted_hooks"}, "db_connection": {"_local", "_path_generations"},
               "conversations": {"IGNORE"}, "hints": {"NOT_NAMES"}, "mcp_server": {"SERVER", "S", "CURSOR", "DATE", "READ", "TOOLS", "N", "EVIDENCE", "GREP_EVIDENCE", "READ_LIST", "SOUND_WORDS", "SPAN", "REF"},
               "infer": {"MODELS", "SOURCES", "@cache _vad"},  # the model files' hashes and URLs; the VAD model, loaded once for everyone
               "local_asr": {"FILES"},  # the model files' hashes (its recognizer is one for everyone too, like the VAD)
               "perf": {"POOLS", "_minute", "_last"},  # the thread pools; the process's minute (its CPU, the loop's lag), no tenant's
               "music": {"@cache _yamnet"},  # the music model, loaded once for everyone like the VAD
               "sound": {"MODELS", "@cache _session", "@cache _remote"},  # the scene models' settings and sessions, the service's client: everyone's
               "quality": {"@cache _mel_basis", "@cache _session"},  # the model's filter bank and session: everyone's
               "sound_events": {"CLASSES", "THRESH"},  # each model's AudioSet classes of an event and its thresholds, read only
               "transcript": {"@cache _seg"},  # the speaker-turn model, the same
               "speaker_eval": {"BASELINE", "SLACK"},  # the nightly eval's fixed rates, read only (no server path uses it)
               "place": {"LABELS", "SOUNDS"},  # the prompt's categories and sound events, read only
               "replay_case": {"DEVICE_PARAMS"},  # an offline tool's per-microphone settings, read only (no server path uses it)
               "compute": {"CALLS"}, "infer_server": {"state"}}  # calls to the inference service by op and result; its model and token
    # asr's: the engines that refused the hotwords and how often (an engine's, at its endpoint, for everyone)
    here = Path(server.__file__).parent
    mutable = (ast.Dict, ast.List, ast.Set, ast.DictComp, ast.ListComp, ast.SetComp)
    found = {}
    for name, m in list(sys.modules.items()):  # a getattr below may import a module (seen on 3.14)
        f = Path(getattr(m, "__file__", "") or "")
        if f.parent != here or f.name == "__init__.py":
            continue
        name = name.removeprefix("alldayrec.")
        tree = ast.parse(f.read_text())
        for node in tree.body:
            if isinstance(node, (ast.Assign, ast.AnnAssign)):
                v = node.value
                call = isinstance(v, ast.Call) and getattr(v.func, "id", getattr(v.func, "attr", "")) in (
                    "dict", "list", "set", "defaultdict", "deque", "OrderedDict", "Counter", "local", "Queue")
                if isinstance(v, mutable) or call:
                    for t in node.targets if isinstance(node, ast.Assign) else [node.target]:
                        if isinstance(t, ast.Name) and t.id not in allowed.get(name, set()):
                            found.setdefault(name, []).append(t.id)
            for d in getattr(node, "decorator_list", []):
                if "cache" in ast.unparse(d) and f"@{ast.unparse(d)} {node.name}" not in allowed.get(name, set()):
                    found.setdefault(name, []).append(f"@{ast.unparse(d)} {node.name}")
    assert not found, f"module-level state (put it on tenant.Tenant, or explain it in `allowed`): {found}"


def test_tenant_tasks(tmp_path, monkeypatch):
    """A tenant's loops run in its task group: one failing is started again on its own (its siblings and the other
    tenant go on), cancelling a tenant's scope stops all of its tasks and none of the other's."""
    a, b = make(tmp_path, "a", "ta"), make(tmp_path, "b", "tb")
    ticks, failed = {"a": 0, "b": 0}, []

    async def loop():  # stands in for a tenant's loops: counts its tenant's ticks
        while True:
            ticks[tenant.T().id] += 1
            await anyio.sleep(0.01)

    async def flaky():
        if not failed:
            failed.append(tenant.T().id)
            raise RuntimeError("a bug, once")
        await anyio.sleep_forever()
    for name in ("pipelines", "summary_worker", "voices_loop", "recap_loop"):
        monkeypatch.setattr(server, name, loop if name == "pipelines" else lambda: anyio.sleep_forever())
    monkeypatch.setattr(server, "status_loop", flaky)
    monkeypatch.setattr(server, "RESTART_S", 0.05)

    async def run():
        async with anyio.create_task_group() as tg:
            for t in (a, b):
                tg.start_soon(server.run_tenant, t)
            await anyio.sleep(0.3)
            assert failed and ticks["a"] > 5 and ticks["b"] > 5, (failed, ticks)
            a.scope.cancel()
            await anyio.sleep(0.05)
            stopped = dict(ticks)
            await anyio.sleep(0.2)
            assert ticks["a"] == stopped["a"] and ticks["b"] > stopped["b"] + 5, "a stopped, b goes on"
            tg.cancel_scope.cancel()
    anyio.run(run)


def test_tenants_file(tmp_path, monkeypatch):
    """tenants.json is who the server serves, the only place with the tokens: mode 600, one id and one token each."""
    f = tmp_path / "tenants.json"
    with pytest.raises(SystemExit, match="no tenants file"):
        tenant.load(f)
    write = lambda ts, mode=0o600: (f.write_text(json.dumps(ts)), f.chmod(mode))
    one = {"id": "main", "token": "x", "data": str(tmp_path / "d"), "recordings": str(tmp_path / "r")}
    write([one], 0o644)
    with pytest.raises(SystemExit, match="chmod 600"):
        tenant.load(f)
    two = {"id": "friend", "token": "y", "data": str(tmp_path / "d2"), "recordings": str(tmp_path / "r2")}
    write([one, two])
    assert [(t.id, t.db) for t in tenant.load(f)] == [("main", tmp_path / "d" / "live.db"), ("friend", tmp_path / "d2" / "live.db")]
    for bad in ([one, {**two, "id": "main"}], [one, {**two, "token": "x"}], [one, {**two, "data": one["data"]}], [one, {**two, "recordings": one["recordings"]}],
                [{**one, "token": ""}, two], []):
        write(bad)
        with pytest.raises(SystemExit, match="one each"):
            tenant.load(f)
    write([{**one, "token": ""}])
    monkeypatch.delenv("HOST", raising=False)
    assert tenant.by_token(tenant.load(f), None).id == "main", "the only tenant without a token: no auth"
    assert tenant.by_token(tenant.load(f), "anything").id == "main"
    monkeypatch.setenv("HOST", "0.0.0.0")  # Docker's: an auth-less server reachable from the network never starts
    with pytest.raises(SystemExit, match="no token, and HOST=0.0.0.0"):
        tenant.load(f)
