"""Short-lived direct pairing. State transitions run on the ASGI event loop without yielding."""
from collections import deque
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import hashlib
import hmac
import ipaddress
import math
import re
import secrets
import time

from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

from alldayrec import addresses, core, discovery, server_identity, tenant

TTL = 120
router = APIRouter()
PROXY = frozenset(("forwarded", "via", "x-real-ip", "cf-connecting-ip", "true-client-ip", "x-client-ip",
                   "x-original-forwarded-for", "x-envoy-external-address"))


def public(scope):
    path = scope["path"]
    return ((scope["method"] == "POST" and path in ("/api/pair/request", "/api/pair/verify")) or
            (scope["method"] == "GET" and re.fullmatch(r"/api/pair/status/[A-Za-z0-9_-]+", path)))


def enabled(request):
    from alldayrec import auth

    if auth.get_provider() is None:
        return getattr(request.app.state, "pairing", None)


def direct(request):
    state = enabled(request)
    if not state:
        raise HTTPException(403, "pairing_disabled")
    ip = request.client.host if request.client else ""
    if not discovery.private(ip):
        raise HTTPException(403, "direct_only")
    forwarded = any(k.lower() in PROXY or k.lower().startswith("x-forwarded-") for k in request.headers)
    if addresses.proxied(request.headers.get("host", ""), forwarded, state.port):
        raise HTTPException(403, "direct_only")
    addr = ipaddress.ip_address(ip)
    return state, str(getattr(addr, "ipv4_mapped", None) or addr)


class Phone(BaseModel):
    device_name: str = Field(default="Phone", max_length=96)
    platform: str = Field(default="", max_length=32)
    app_version: str = Field(default="", max_length=32)


@dataclass
class Pending:
    phone: Phone
    peer: str
    code: str
    created: datetime
    deadline: float
    digest: bytes
    status: str = "pending"
    owner: tenant.Tenant | None = None

    def remaining(self):
        return max(0, math.ceil(self.deadline - time.monotonic()))

    def expires_at(self):
        return timestamp(self.created + timedelta(seconds=TTL))


def timestamp(value):
    return value.isoformat(timespec="seconds").replace("+00:00", "Z")


class Pairing:
    def __init__(self, server_id: str, host: str, port: int):
        self.server_id = server_id
        self.name = discovery.name(server_id)
        self.host = host
        self.port = port
        self.pending: dict[str, Pending] = {}
        self.attempts: dict[str, deque] = {}

    def limit(self, action: str, peer: str, count: int, seconds=60):
        now = time.monotonic()
        hits = self.attempts.setdefault(action, deque())
        while hits and hits[0][0] <= now - seconds:
            hits.popleft()
        if len(hits) >= 1000 or sum(ip == peer for _, ip in hits) >= count:
            raise HTTPException(429, "rate_limited", headers={"Retry-After": str(seconds)})
        hits.append((now, peer))

    def prune(self):
        now = time.monotonic()
        for key, p in list(self.pending.items()):
            if p.deadline + TTL <= now:
                del self.pending[key]
            elif p.deadline <= now and p.status in ("pending", "approved"):
                p.status, p.owner = "expired", None

    def get(self, key):
        self.prune()
        if key not in self.pending:
            raise HTTPException(404, "unknown_request")
        return self.pending[key]


def reply(status_code=200, **fields):
    return JSONResponse(fields, status_code=status_code, headers={"Cache-Control": "no-store"})


@router.post("/api/pair/request", status_code=201)
async def request_pair(request: Request, body: Phone):
    """Start a two-minute request from a directly connected phone."""
    state, peer = direct(request)
    state.limit("request", peer, 5)
    state.limit("window", peer, 15, 600)
    state.prune()
    if sum(p.status == "pending" for p in state.pending.values()) >= 10:
        raise HTTPException(429, "queue_full", headers={"Retry-After": "10"})
    key = secrets.token_urlsafe(24)
    secret = secrets.token_urlsafe(32)
    code = f"{secrets.randbelow(1_000_000):06d}"
    entry = Pending(body, peer, code, datetime.now(timezone.utc), time.monotonic() + TTL,
                    hashlib.sha256(secret.encode()).digest())
    state.pending[key] = entry
    inst_id = server_identity.instance_id(request.app.state)
    pub_key = server_identity.verify_public_key(request.app.state)
    return reply(201, request_id=key, poll_secret=secret, code=code, expires_in=TTL,
                 expires_at=entry.expires_at(), server_id=state.server_id, server_name=state.name,
                 instance_id=inst_id, server_verify_pub=pub_key)


@router.get("/api/pair/status/{request_id}")
async def poll(request: Request, request_id: str):
    """Use X-Pair-Secret from the originating phone. Collect the approver's token once."""
    state, peer = direct(request)
    state.limit("poll", peer, 240)
    entry = state.get(request_id)
    digest = hashlib.sha256(request.headers.get("x-pair-secret", "").encode()).digest()
    if entry.peer != peer or not hmac.compare_digest(entry.digest, digest):
        raise HTTPException(403, "forbidden")
    if entry.status == "pending":
        return reply(status="pending", expires_in=entry.remaining())
    if entry.status != "approved":
        return reply(status=entry.status)
    t = entry.owner
    if not t or not t.token or tenant.by_id(core.TENANTS, t.id) is not t:
        entry.owner = None
        entry.status = "expired"
        return reply(status=entry.status)
    inst_id = server_identity.instance_id(request.app.state)
    pub_key = server_identity.verify_public_key(request.app.state)
    owner_uid = tenant.call(t, server_identity.tenant_queue_owner)
    entry.owner = None
    entry.status = "consumed"
    return reply(status="approved", token=t.token, server_id=state.server_id, server_name=state.name,
                 instance_id=inst_id, server_verify_pub=pub_key, queue_owner=owner_uid)


@router.get("/api/pair/requests")
async def pending(request: Request):
    """List codes for authenticated comparison. Never include a poll credential."""
    if not enabled(request):
        return reply(enabled=False, requests=[])
    state, _ = direct(request)
    state.prune()
    return reply(enabled=True, requests=[
        {**p.phone.model_dump(), "request_id": k, "code": p.code, "remote_ip": p.peer, "status": p.status,
         "created_at": timestamp(p.created), "expires_at": p.expires_at(), "expires_in": p.remaining()}
        for k, p in state.pending.items() if p.status == "pending"
    ])


def decide(request, request_id, allow, body=None):
    state, _ = direct(request)
    origin = request.headers.get("origin")
    host = request.headers.get("host", "")
    if not host or (origin is not None and origin != f"{request.url.scheme}://{host}"):
        raise HTTPException(403, "origin_mismatch")
    entry = state.get(request_id)
    if entry.status != "pending":
        raise HTTPException(409, "already_decided")
    if allow:
        code = body.get("code") if isinstance(body, dict) else None
        if code is not None and (not isinstance(code, str) or not code.isascii()
                                 or not hmac.compare_digest(code, entry.code)):
            entry.status = "rejected"
            raise HTTPException(409, "mismatch")
        entry.status, entry.owner = "approved", tenant.T()
    else:
        entry.status = "rejected"
    return reply(ok=True, status=entry.status, request_id=request_id)


@router.post("/api/pair/requests/{request_id}/approve")
async def approve(request: Request, request_id: str, body: dict | None = None):
    """Approve as this account after comparing the phone's code."""
    return decide(request, request_id, True, body)


@router.post("/api/pair/requests/{request_id}/reject")
async def reject(request: Request, request_id: str):
    """Reject a request. A decision cannot be reversed."""
    return decide(request, request_id, False)


@router.post("/api/pair/verify")
async def verify(request: Request, body: dict):
    """Prove identity for a fresh nonce without receiving a bearer token.
    Legacy clients use HMAC with tenant token; newer clients send mode='ed25519' and verify
    the server's Ed25519 signature using the pinned server_verify_pub."""
    state, peer = direct(request)
    state.limit("verify", peer, 20)
    server_id = body.get("server_id")
    if server_id is not None and (not isinstance(server_id, str) or server_id != state.server_id):
        raise HTTPException(404, "unknown_server")
    nonce = body.get("nonce")
    if not isinstance(nonce, str) or not re.fullmatch(r"[A-Za-z0-9_-]{32,128}", nonce):
        raise HTTPException(400, "invalid_nonce")
    mode = body.get("mode")
    if mode == "ed25519":
        inst = server_identity.instance_id(request.app.state)
        req_inst = body.get("instance_id")
        if req_inst is not None and (not isinstance(req_inst, str) or req_inst != inst):
            raise HTTPException(404, "unknown_server")
        ts = int(time.time())
        inst, sig = server_identity.sign_verify_challenge(request.app.state, state.server_id, nonce, ts)
        return reply(
            v=2,
            alg="ed25519",
            server_id=state.server_id,
            instance_id=inst,
            name=state.name,
            nonce=nonce,
            ts=ts,
            signature=sig,
        )
    if mode is not None:
        raise HTTPException(400, "invalid_mode")
    keys = [t.token.encode() for t in tenant.snapshot(core.TENANTS) if t.token]
    key_id = body.get("key_id")
    if key_id is not None:
        if not isinstance(key_id, str):
            raise HTTPException(403, "unknown_key")
        tag = key_id.encode()
        label = f"alldayrec-key-v1\n{state.server_id}".encode()
        keys = [k for k in keys if hmac.compare_digest(tag, hmac.digest(k, label, "sha256").hex()[:16].encode())]
    elif len(keys) > 1:
        raise HTTPException(400, "key_id_required")
    if len(keys) != 1:
        raise HTTPException(403, "unknown_key")
    message = f"alldayrec-verify-v1\n{state.server_id}\n{nonce}".encode()
    return reply(v=1, server_id=state.server_id, name=state.name, nonce=nonce,
                 proof=hmac.digest(keys[0], message, "sha256").hex())
