"""Which tenant a request or a WebSocket is: its token (Bearer or the cookie), or a plugged AuthProvider."""
from collections.abc import Mapping
from dataclasses import dataclass, field
import hashlib
import hmac
import re
import threading
from typing import Any, Protocol, runtime_checkable
from urllib.parse import parse_qsl

import anyio
from fastapi import APIRouter, FastAPI
from fastapi.responses import JSONResponse, RedirectResponse, Response
from starlette.requests import HTTPConnection

from alldayrec import core
from alldayrec import mcp_links, tenant, threads

LINK = re.compile(r"/mcp/k/([A-Za-z0-9_-]{43})", re.ASCII)
SCOPE_COOKIE = "lr_scope"
_COOKIE_MAX_AGE = 365 * 86400

SCOPE_FULL = "*"
SCOPE_UPLOAD = "upload"
UPLOAD_SCOPE_PATHS: frozenset[tuple[str, str]] = frozenset({
    ("POST", "/api/chunks"),
    ("POST", "/api/chunks/end"),
    ("POST", "/api/hold/release"),
    ("GET", "/api/client-config"),
})


@dataclass(frozen=True)
class AuthResult:
    """Authenticated principal returned by an AuthProvider."""

    tenant: tenant.Tenant
    scopes: frozenset[str] | None = None  # None or {"*"} = full access; e.g. frozenset({"upload"}) = least-privilege
    subject: str | None = None
    token_kind: str = "token"
    set_scope_cookie: bool = False
    response_headers: tuple[tuple[bytes, bytes], ...] = ()
    extras: Mapping[str, Any] = field(default_factory=dict)


@runtime_checkable
class AuthProvider(Protocol):
    """Pluggable request authentication, least-privilege scope check, and custom auth route hook."""

    def is_public_path(self, scope: Mapping[str, Any]) -> bool:
        """Return True if this HTTP/WS scope should bypass tenant auth (e.g. login/logout endpoints)."""
        ...

    async def authenticate(self, conn: HTTPConnection, scope: Mapping[str, Any]) -> AuthResult | Response | None:
        """Authenticate an incoming HTTP or WebSocket connection.

        Return an ``AuthResult`` on success, a ``Response`` to short-circuit (e.g. 303/401/403/429),
        or ``None`` when unauthenticated.
        """
        ...

    def authorize(self, result: AuthResult, scope: Mapping[str, Any]) -> bool:
        """Return True if ``result`` is permitted to access ``scope``; False yields 403 / WS 4403."""
        ...

    def router(self) -> APIRouter | None:
        """Optional FastAPI router providing custom login/logout/session endpoints."""
        ...


def is_scope_allowed(
    scopes: frozenset[str] | None,
    scope: Mapping[str, Any],
    *,
    upload_paths: frozenset[tuple[str, str]] = UPLOAD_SCOPE_PATHS,
) -> bool:
    """Default least-privilege route check for scoped tokens (e.g. upload-only device tokens)."""
    if scopes is None or SCOPE_FULL in scopes:
        return True
    if scope.get("type") == "websocket":
        return "ws" in scopes
    if scope.get("type") != "http":
        return False
    if SCOPE_UPLOAD not in scopes:
        return False
    path = scope.get("path", "")
    method = (scope.get("method") or "").upper()
    if (method, path) not in upload_paths:
        return False
    raw = scope.get("raw_path")
    if raw is not None and raw.split(b"?", 1)[0] != path.encode("ascii"):
        return False
    if path == "/api/chunks":
        qs = scope.get("query_string") or b""
        if isinstance(qs, bytes):
            qs = qs.decode("latin-1")
        for k, v in parse_qsl(qs, keep_blank_values=True):
            if k.lower() == "glance" and v.strip().lower() not in ("", "0", "false", "no", "off"):
                return False
    return True


class BaseAuthProvider:
    """Convenience base class implementing sensible defaults for AuthProvider plugins."""

    fallback_to_static: bool = False
    # Managed providers set this before installation, including when no tenants exist yet.
    hide_operator_diagnostics: bool = False

    def is_public_path(self, scope: Mapping[str, Any]) -> bool:
        return False

    async def authenticate(self, conn: HTTPConnection, scope: Mapping[str, Any]) -> AuthResult | Response | None:
        return None

    def authorize(self, result: AuthResult, scope: Mapping[str, Any]) -> bool:
        return is_scope_allowed(result.scopes, scope)

    def router(self) -> APIRouter | None:
        return None


_PROVIDER_LOCK = threading.RLock()
_provider: AuthProvider | None = None


def get_provider() -> AuthProvider | None:
    """Return the currently installed AuthProvider, or None for default static token auth."""
    with _PROVIDER_LOCK:
        return _provider


def hide_operator_diagnostics() -> bool:
    """Process-wide policy for both background jobs and tenant-facing diagnostics."""
    return getattr(get_provider(), "hide_operator_diagnostics", False)


def provider_error(message: str, exc: Exception) -> str:
    """Keep the client error code and omit the upstream exception on managed deployments."""
    return message if hide_operator_diagnostics() else f"{message}：{exc!r}"[:300]


def set_provider(provider: AuthProvider | None) -> AuthProvider | None:
    """Install (or clear with None) the process-wide AuthProvider; returns the previous provider."""
    global _provider
    with _PROVIDER_LOCK:
        previous = _provider
        _provider = provider
        return previous


def mount_auth_routes(app: FastAPI, provider: AuthProvider) -> list:
    """Mount a provider's optional custom login/logout router onto ``app``; returns added route objects."""
    get_router = getattr(provider, "router", None)
    router = get_router() if callable(get_router) else None
    if router is None:
        return []
    before = len(app.router.routes)
    app.include_router(router)
    return list(app.router.routes[before:])


def unmount_auth_routes(app: FastAPI, mounted: list) -> None:
    """Remove previously mounted provider routes from ``app``."""
    if not mounted:
        return
    ids = {id(r) for r in mounted}
    app.router.routes[:] = [r for r in app.router.routes if id(r) not in ids]


def install_provider(app: FastAPI, provider: AuthProvider) -> tuple[AuthProvider | None, list]:
    """Register ``provider`` and mount its optional routes on ``app``; returns an uninstall handle."""
    previous = set_provider(provider)
    try:
        mounted = mount_auth_routes(app, provider)
    except Exception:
        set_provider(previous)
        raise
    return previous, mounted


def uninstall_provider(app: FastAPI, handle: tuple[AuthProvider | None, list]) -> None:
    """Reverse ``install_provider``: unmount routes and restore the prior provider."""
    previous, mounted = handle
    unmount_auth_routes(app, mounted)
    set_provider(previous)


def scope_id(t: tenant.Tenant) -> str:
    """Opaque per-account fingerprint for client-side snapshot isolation. Never exposes the token or tenant id."""
    return hmac.new(b"alldayrec-scope-v1", f"{t.id}\0{t.token}".encode("utf-8"), hashlib.sha256).hexdigest()[:16]


def _scope_cookie_header(value: str) -> bytes:
    return f"{SCOPE_COOKIE}={value}; Max-Age={_COOKIE_MAX_AGE}; Path=/; SameSite=lax".encode("ascii")


def _is_ownership_path(scope: Mapping[str, Any]) -> bool:
    return scope.get("type") == "http" and scope.get("path", "").startswith("/api/recorder-ownership/")


def certificate_denied(status_code: int, reason: str) -> JSONResponse:
    return JSONResponse(
        {"decision": "deny", "reason": reason, "request_id": None},
        status_code=status_code,
        headers={"Cache-Control": "no-store"},
    )


class Tenants:
    """Every request and WebSocket runs as the tenant its token is (tenant.current), Bearer or the cookie; none: 401
    (a WebSocket closed with 4401). Open any page once with ?token=<its token>: a year-long cookie replaces the browser's
    basic-auth prompt that Android Chrome forgets on every reload. A process of one tenant without a token: no auth
    (loopback only). When an AuthProvider is installed, it handles authentication and least-privilege route checks."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] not in ("http", "websocket") or scope["path"] == "/api/health":  # lifespan; health: no token
            return await self.app(scope, receive, send)
        if scope["type"] == "http":
            from alldayrec import voiceprints
            c = HTTPConnection(scope)
            client = scope.get("client")
            client_ip = client[0] if (isinstance(client, (tuple, list)) and client) else None
            hdr_tok = voiceprints.request_headers.set(c.headers)
            ip_tok = voiceprints.request_client_ip.set(client_ip)
            try:
                return await self._dispatch(scope, receive, send, c)
            finally:
                voiceprints.request_headers.reset(hdr_tok)
                voiceprints.request_client_ip.reset(ip_tok)
        c = HTTPConnection(scope)
        return await self._dispatch(scope, receive, send, c)

    async def _dispatch(self, scope, receive, send, c: HTTPConnection):
        if scope["type"] == "http" and scope["path"].startswith("/api/pair/"):
            from alldayrec import pairing
            if pairing.public(scope):
                if not pairing.enabled(c):
                    return await Response(status_code=403)(scope, receive, send)
                return await self.app({**scope, "auth_public": True}, receive, send)
        if scope["path"].startswith("/mcp/k"):
            # Only this exact, unencoded HTTP path can use a link. Never let a link
            # fall through to bearer/cookie auth, redirects, files or another API.
            match = LINK.fullmatch(scope["path"])
            raw = scope.get("raw_path", b"").split(b"?", 1)[0]
            found = None
            if scope["type"] == "http" and match and raw == scope["path"].encode("ascii"):
                found = await anyio.to_thread.run_sync(mcp_links.resolve, tenant.snapshot(core.TENANTS), match[1], limiter=threads.DB)
            if found is None:
                if scope["type"] == "websocket":
                    return await send({"type": "websocket.close", "code": 4404})
                return await Response(status_code=404, headers={"Cache-Control": "no-store"})(scope, receive, send)
            t, link_id = found
            tenant.enter(t)
            # Route and measure the canonical endpoint. Downstream errors and
            # redirects cannot reflect a credential path, nor can metrics retain it.
            scope = {**scope, "path": "/mcp", "raw_path": b"/mcp", "mcp_link_id": link_id}
            async def private_send(message):
                if message["type"] == "http.response.start":
                    message = {**message, "headers": [*message.get("headers", []), (b"cache-control", b"no-store")]}
                await send(message)
            return await self.app(scope, receive, private_send)

        if scope.get("auth_public"):
            scope = {**scope, "auth_public": False}

        from alldayrec import voiceprints
        vp_policy = voiceprints.get_policy_provider()
        vp_public = getattr(vp_policy, "is_public_path", None)
        if callable(vp_public) and vp_public(scope):
            return await self.app({**scope, "auth_public": True}, receive, send)

        provider = get_provider()
        if provider is not None:
            is_public = getattr(provider, "is_public_path", None)
            if callable(is_public) and is_public(scope):
                return await self.app({**scope, "auth_public": True}, receive, send)
            outcome = await provider.authenticate(c, scope)
            if isinstance(outcome, Response):
                return await outcome(scope, receive, send)
            if isinstance(outcome, AuthResult):
                authorize = getattr(provider, "authorize", None)
                allowed = authorize(outcome, scope) if callable(authorize) else is_scope_allowed(outcome.scopes, scope)
                if not allowed:
                    if scope["type"] == "websocket":
                        return await send({"type": "websocket.close", "code": 4403})
                    if _is_ownership_path(scope):
                        return await certificate_denied(403, "forbidden")(scope, receive, send)
                    return await Response("forbidden", 403, headers={"Cache-Control": "no-store"})(scope, receive, send)
                tenant.enter(outcome.tenant)
                scope = {**scope, "auth": outcome, "auth_public": False}
                extra_headers = list(outcome.response_headers)
                if (
                    scope["type"] == "http"
                    and outcome.set_scope_cookie
                    and not scope["path"].startswith("/assets/")
                ):
                    expected = scope_id(outcome.tenant)
                    if c.cookies.get(SCOPE_COOKIE) != expected:
                        extra_headers.append((b"set-cookie", _scope_cookie_header(expected)))
                if extra_headers:
                    async def provider_send(message):
                        if message["type"] == "http.response.start":
                            message = {**message, "headers": [*message.get("headers", []), *extra_headers]}
                        await send(message)
                    return await self.app(scope, receive, provider_send)
                return await self.app(scope, receive, send)
            if not getattr(provider, "fallback_to_static", False):
                if scope["type"] == "websocket":
                    return await send({"type": "websocket.close", "code": 4401})
                if _is_ownership_path(scope):
                    return await certificate_denied(401, "unauthenticated")(scope, receive, send)
                return await Response("authentication required", 401, headers={"Cache-Control": "no-store"})(scope, receive, send)

        ownership_req = _is_ownership_path(scope)
        q = c.query_params.get("token")
        if scope["type"] == "http" and not ownership_req and q and (t := tenant.by_token(core.TENANTS, q)) and t.token:
            u = c.url.remove_query_params("token")
            resp = RedirectResponse(
                u.path + (f"?{u.query}" if u.query else ""),
                status_code=303,
                headers={"Cache-Control": "no-store"},
            )  # relative: the proxy owns the scheme
            resp.set_cookie("token", t.token, max_age=_COOKIE_MAX_AGE, httponly=True, samesite="lax")
            resp.set_cookie(SCOPE_COOKIE, scope_id(t), max_age=_COOKIE_MAX_AGE, httponly=False, samesite="lax")
            return await resp(scope, receive, send)
        auth_hdr = c.headers.get("authorization", "")
        bearer_tok = auth_hdr[7:] if len(auth_hdr) > 7 and auth_hdr[:7].lower() == "bearer " else ""
        snap = tenant.snapshot(core.TENANTS)
        if len(snap) == 1 and not snap[0].token:
            t, auth_via = snap[0], ("bearer" if bearer_tok else "loopback")
        elif t_bearer := tenant.by_token(core.TENANTS, bearer_tok):
            t, auth_via = t_bearer, "bearer"
        elif t_cookie := tenant.by_token(core.TENANTS, c.cookies.get("token")):
            t, auth_via = t_cookie, "cookie"
        else:
            t, auth_via = None, None
        if t is None:
            if scope["type"] == "websocket":
                return await send({"type": "websocket.close", "code": 4401})
            if ownership_req:
                return await certificate_denied(401, "unauthenticated")(scope, receive, send)
            return await Response("token required: open /?token=<your token> once", 401)(scope, receive, send)
        if ownership_req and auth_via == "cookie":
            return await certificate_denied(401, "unauthenticated")(scope, receive, send)
        tenant.enter(t)  # this request's task and what it starts
        scope = {**scope, "auth_via": auth_via}
        # Keep the non-HttpOnly scope cookie aligned for browser/WebView page and API sessions (including existing
        # sessions upgrading to this server and single-tenant loopback no-auth sessions). Never attach per-tenant
        # Set-Cookie headers to public immutable /assets/* responses; Bearer-only API callers are also untouched.
        if (
            scope["type"] == "http"
            and not ownership_req
            and not scope["path"].startswith("/assets/")
            and (c.cookies.get("token") is not None or not t.token)
        ):
            expected = scope_id(t)
            if c.cookies.get(SCOPE_COOKIE) != expected:
                cookie_hdr = _scope_cookie_header(expected)
                async def scoped_send(message):
                    if message["type"] == "http.response.start":
                        message = {**message, "headers": [*message.get("headers", []), (b"set-cookie", cookie_hdr)]}
                    await send(message)
                return await self.app(scope, receive, scoped_send)
        await self.app(scope, receive, send)
