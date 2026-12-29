"""Optional recipient for a single, explicitly previewed text submission.

The recipient has no link to the sentence or the tenant's local reports. Authentication
is used only to scope the preview, retries and account deletion.
"""
from typing import Protocol

import anyio
from fastapi import HTTPException, Request
from fastapi.responses import JSONResponse

from alldayrec import threads
from alldayrec.tenant import T

PURPOSE = "recognition_review_v1"


class Recipient(Protocol):
    def preview(self, subject: str, session: str) -> tuple[str, int]:
        """Issue a short-lived grant bound to this account, purpose and retention days."""
        ...

    def submit(self, subject: str, session: str, grant: str, note: str, sentence: str | None) -> None:
        """Return only after saving the approved copy or verifying an identical retry."""
        ...


def recipient(request: Request) -> Recipient | None:
    return getattr(request.app.state, "recognition_feedback", None)


def _session(request: Request) -> tuple[str, str]:
    auth = request.scope.get("auth")
    if (request.scope.get("auth_public") or request.scope.get("mcp_link_id") or not auth
            or auth.token_kind != "session" or (auth.scopes is not None and "*" not in auth.scopes)
            or auth.tenant is not T() or not auth.subject or not auth.extras.get("session_id")):
        raise HTTPException(403, "account session required")
    return auth.subject, auth.extras["session_id"]


async def _run(fn, *args):
    try:
        return await anyio.to_thread.run_sync(fn, *args, limiter=threads.DB)
    except PermissionError:
        raise HTTPException(403, "account session required") from None
    except ValueError:
        raise HTTPException(409, "review the submission again") from None
    except Exception:
        # A storage error must not echo user content, grant or provider details.
        raise HTTPException(503, "feedback unavailable") from None


async def preview(request: Request):
    target = recipient(request)
    data = {"mode": "local"}
    if target is not None:
        grant, days = await _run(target.preview, *_session(request))
        data = {"mode": "text", "purpose": PURPOSE, "retention_days": days, "grant": grant}
    return JSONResponse(data, headers={"Cache-Control": "no-store"})


async def submit(request: Request, body: dict):
    target = recipient(request)
    if target is None:
        raise HTTPException(404, "feedback unavailable")
    subject, session = _session(request)
    note, text, grant = body.get("note"), body.get("sentence"), body.get("grant")
    if (set(body) - {"grant", "consent", "note", "sentence"} or body.get("consent") is not True
            or not isinstance(grant, str) or not 1 <= len(grant) <= 512 or not grant.isascii()
            or not isinstance(note, str) or not note.strip() or len(note) > 2000
            or ("sentence" in body and (not isinstance(text, str) or not text.strip() or len(text) > 4000))):
        raise HTTPException(400, "invalid feedback or missing consent")
    await _run(target.submit, subject, session, grant, note, text)
    return JSONResponse({"accepted": True}, headers={"Cache-Control": "no-store"})
