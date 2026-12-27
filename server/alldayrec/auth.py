"""Which tenant a request or a WebSocket is: its token (Bearer or the cookie)."""
import hashlib
import hmac
import re

import anyio
from fastapi.responses import RedirectResponse, Response
from starlette.requests import HTTPConnection

from alldayrec import core
from alldayrec import tenant
from alldayrec import mcp_links, threads

LINK = re.compile(r"/mcp/k/([A-Za-z0-9_-]{43})", re.ASCII)
SCOPE_COOKIE = "lr_scope"
_COOKIE_MAX_AGE = 365 * 86400


def scope_id(t: tenant.Tenant) -> str:
    """Opaque per-account fingerprint for client-side snapshot isolation. Never exposes the token or tenant id."""
    return hmac.new(b"alldayrec-scope-v1", f"{t.id}\0{t.token}".encode("utf-8"), hashlib.sha256).hexdigest()[:16]


def _scope_cookie_header(value: str) -> bytes:
    return f"{SCOPE_COOKIE}={value}; Max-Age={_COOKIE_MAX_AGE}; Path=/; SameSite=lax".encode("ascii")


class Tenants:
    """Every request and WebSocket runs as the tenant its token is (tenant.current), Bearer or the cookie; none: 401
    (a WebSocket closed with 4401). Open any page once with ?token=<its token>: a year-long cookie replaces the browser's
    basic-auth prompt that Android Chrome forgets on every reload. A process of one tenant without a token: no auth
    (loopback only)."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] not in ("http", "websocket") or scope["path"] == "/api/health":  # lifespan; health: no token
            return await self.app(scope, receive, send)
        c = HTTPConnection(scope)
        if scope["path"].startswith("/mcp/k"):
            # Only this exact, unencoded HTTP path can use a link. Never let a link
            # fall through to bearer/cookie auth, redirects, files or another API.
            match = LINK.fullmatch(scope["path"])
            raw = scope.get("raw_path", b"").split(b"?", 1)[0]
            found = None
            if scope["type"] == "http" and match and raw == scope["path"].encode("ascii"):
                found = await anyio.to_thread.run_sync(mcp_links.resolve, core.TENANTS, match[1], limiter=threads.DB)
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
        q = c.query_params.get("token")
        if scope["type"] == "http" and q and (t := tenant.by_token(core.TENANTS, q)) and t.token:
            u = c.url.remove_query_params("token")
            resp = RedirectResponse(
                u.path + (f"?{u.query}" if u.query else ""),
                status_code=303,
                headers={"Cache-Control": "no-store"},
            )  # relative: the proxy owns the scheme
            resp.set_cookie("token", t.token, max_age=_COOKIE_MAX_AGE, httponly=True, samesite="lax")
            resp.set_cookie(SCOPE_COOKIE, scope_id(t), max_age=_COOKIE_MAX_AGE, httponly=False, samesite="lax")
            return await resp(scope, receive, send)
        t = tenant.by_token(core.TENANTS, c.headers.get("authorization", "")[7:]) or tenant.by_token(core.TENANTS, c.cookies.get("token"))
        if t is None:
            if scope["type"] == "websocket":
                return await send({"type": "websocket.close", "code": 4401})
            return await Response("token required: open /?token=<your token> once", 401)(scope, receive, send)
        tenant.enter(t)  # this request's task and what it starts
        # Keep the non-HttpOnly scope cookie aligned for browser/WebView page and API sessions (including existing
        # sessions upgrading to this server and single-tenant loopback no-auth sessions). Never attach per-tenant
        # Set-Cookie headers to public immutable /assets/* responses; Bearer-only API callers are also untouched.
        if (
            scope["type"] == "http"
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
