"""The web app's pages and its build output, and the Android app's APK."""
from email.utils import formatdate, parsedate_to_datetime
import hashlib
import os
from pathlib import Path

import anyio.to_thread
from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import FileResponse, PlainTextResponse, Response

from alldayrec import apk
from alldayrec import core
from alldayrec import threads
from alldayrec.core import NO_CACHE

router = APIRouter()


DIST = Path(__file__).resolve().parent / "static/dist"  # the web app (web/: pnpm build; deploy.sh, Docker, the wheel)


def _etag_for(path: Path, st: os.stat_result, *, content_etag: bool) -> str:
    """Compute a quoted strong ETag. Entry HTML hashes its content so rebuilds always invalidate even
    if timestamps/sizes collide; hashed /assets/* files use stat metadata."""
    if not content_etag:
        digest = hashlib.sha256(f"{st.st_mtime_ns}-{st.st_size}".encode()).hexdigest()[:16]
        return f'"{digest}"'
    digest = hashlib.sha256(path.read_bytes()).hexdigest()[:16]
    return f'"{digest}"'


def _weak_etag(tag: str) -> str:
    tag = tag.strip()
    if len(tag) >= 2 and tag[:2].lower() == "w/":
        return tag[2:].strip()
    return tag


def _not_modified(request: Request, etag: str, mtime: float) -> bool:
    """RFC 9110 §13.1 conditional check using weak ETag comparison so reverse proxies that compress
    responses (turning strong ETags into W/"...") still get 304 Not Modified."""
    inm = request.headers.get("if-none-match")
    if inm is not None:
        target = _weak_etag(etag)
        for part in inm.split(","):
            candidate = part.strip()
            if candidate == "*" or _weak_etag(candidate) == target:
                return True
        return False
    ims = request.headers.get("if-modified-since")
    if ims is not None:
        try:
            since = parsedate_to_datetime(ims)
        except (TypeError, ValueError):
            return False
        if since.tzinfo is None:
            return False
        return int(mtime) <= int(since.timestamp())
    return False


def _cached_file(request: Request, path: Path, cache_headers: dict[str, str], *, content_etag: bool = False) -> Response:
    st = path.stat()
    etag = _etag_for(path, st, content_etag=content_etag)
    last_modified = formatdate(st.st_mtime, usegmt=True)
    headers = {**cache_headers, "ETag": etag, "Last-Modified": last_modified}
    if _not_modified(request, etag, st.st_mtime):
        return Response(status_code=304, headers=headers)
    return FileResponse(path, stat_result=st, headers=headers)


@router.get("/")
@router.get("/live")
@router.get("/me")
@router.get("/todos")
@router.get("/conversations")
@router.get("/c/{conv_id}")
@router.get("/episode/{ep_id}")
@router.get("/record")
@router.get("/import")
@router.get("/speakers")
@router.get("/calendar")
@router.get("/progress")
@router.get("/connect")
@router.get("/terms")
@router.get("/p/{name}")
@router.get("/device/{name}")
async def page(request: Request, conv_id: str = "", ep_id: str = "", name: str = ""):
    index = DIST / "index.html"
    if not index.is_file():  # a checkout without the web app built: the API works, the pages don't
        return PlainTextResponse(f"the web app is not built: cd web && pnpm install && pnpm build (into {DIST})", 503)
    return _cached_file(request, index, NO_CACHE, content_etag=True)


@router.get("/assets/{name}")
async def asset(request: Request, name: str):
    """Build output with a content hash in the name: never changes, so cached for good."""
    p = DIST / "assets" / name
    if not p.is_file():
        raise HTTPException(404, "no such asset")
    return _cached_file(request, p, {"Cache-Control": "public, max-age=31536000, immutable"})


@router.get("/app.apk")
async def app_apk():
    """The Android client, for installing from the phone's browser."""
    p = core.TENANTS[0].data / "live-record.apk"  # every tenant's: the first one's
    if not p.exists():
        raise HTTPException(404, "no apk uploaded")
    return FileResponse(p, media_type="application/vnd.android.package-archive", filename="alldayrec.apk")


@router.get("/api/app/latest")
async def apk_latest(package: str = "com.suyiiyii.live_record"):
    """Offer /app.apk only to its Android package. Clients without a package use the original GitHub ID."""
    p = core.TENANTS[0].data / "live-record.apk"  # every tenant's: the first one's
    if not p.exists():
        raise HTTPException(404, "no apk uploaded")
    version = await anyio.to_thread.run_sync(apk.version, p, limiter=threads.DB)
    if version["package"] != package:
        raise HTTPException(404, "no compatible apk")
    return {**version, "size": p.stat().st_size}
