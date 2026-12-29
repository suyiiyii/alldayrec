"""Long-lived records in the authenticated tenant's store."""
from typing import Literal

import anyio.to_thread
from fastapi import APIRouter, HTTPException, Query, Request
from pydantic import BaseModel, ConfigDict, Field

from alldayrec import memory, threads, time_protocol as tp

router = APIRouter()
Kind = Literal["todo", "decision", "fact", "project"]
FilterKind = Literal["todo", "decision", "fact", "project", "event", "preference", "plain_fact"]


class Evidence(BaseModel):
    model_config = ConfigDict(extra="forbid")
    conversation: str = Field(min_length=1, max_length=256)
    sentence_id: str | None = None
    at: str | None = None
    quote: str | None = Field(default=None, max_length=4000)


class Edit(BaseModel):
    model_config = ConfigDict(extra="forbid")
    id: str | None = None
    revision: int | None = Field(default=None, ge=0, strict=True)
    origin: str | None = None
    kind: Kind | None = None
    text: str | None = Field(default=None, max_length=8000)
    effective_at: str | None = None
    person_id: str | None = None
    sources: list[Evidence] = Field(default_factory=list, max_length=100)
    members: list[str] = Field(default_factory=list, max_length=500)
    same: list[str] = Field(default_factory=list, max_length=100)
    supersedes: str | None = None


def _authorize(request: Request, *, write=False):
    auth = request.scope.get("auth")
    if request.scope.get("auth_public") or request.scope.get("mcp_link_id"):
        raise HTTPException(403, "tenant access required")
    if auth is not None and auth.scopes is not None and "*" not in auth.scopes:
        if write or "read" not in auth.scopes:
            raise HTTPException(403, "insufficient access")


@router.get("/api/memory")
async def memory_list(request: Request, id: str | None = None, conversation: str | None = None, person: str | None = None,
                      project: str | None = None, kind: FilterKind | None = None, origin: str | None = None,
                      limit: int = Query(default=100, ge=1, le=200), offset: int = Query(default=0, ge=0)):
    """Read by id (add origin for a legacy record with revision 0), conversation or episode, person, project, or kind. The fact filter includes events and preferences. Use plain_fact for other facts."""
    _authorize(request)
    try:
        items = await anyio.to_thread.run_sync(memory.lookup, id, conversation, person, project, kind, limit, offset, origin, limiter=threads.DB)
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc
    return tp.ProtocolJSON({"items": items}, headers={"Cache-Control": "no-store"})


@router.post("/api/memory")
async def memory_edit(request: Request, body: Edit):
    """Create a decision, fact or project, or revise a record by id and revision. Sources append, lists replace."""
    _authorize(request, write=True)
    try:
        item = await anyio.to_thread.run_sync(memory.edit, tp.convert(body.model_dump(exclude_unset=True), tp.storage), limiter=threads.DB)
    except KeyError as exc:
        raise HTTPException(404, "unknown record") from exc
    except memory.Conflict as exc:
        raise HTTPException(409, str(exc)) from exc
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc
    return tp.ProtocolJSON(item, headers={"Cache-Control": "no-store"})
