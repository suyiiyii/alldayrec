"""Tenant-local identity directory and durable corrections, independent of voice model state."""
from contextlib import contextmanager

from fastapi import APIRouter, Depends, HTTPException, Request, Response
from pydantic import BaseModel, ConfigDict, Field

from alldayrec import auth, person_identity as people


async def _require_access(request: Request, response: Response):
    """A provider exposing a public route or a device credential cannot grant access by mistake."""
    if request.scope.get("auth_public") or request.scope.get("mcp_link_id"):
        raise HTTPException(403, "tenant access required")
    principal = request.scope.get("auth")
    if principal is not None and principal.scopes is not None and auth.SCOPE_FULL not in principal.scopes:
        if request.method != "GET" or "read" not in principal.scopes:
            raise HTTPException(403, "insufficient access")
    response.headers["Cache-Control"] = "no-store"


router = APIRouter(dependencies=[Depends(_require_access)])


class PersonEdit(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    display_name: str | None = None
    nickname: str | None = None
    role: str | None = None


class PersonCreate(PersonEdit):
    display_name: str


class Merge(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    target_id: str
    reason: str = Field(default="", max_length=500)


class Split(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    feedback_id: int = Field(gt=0)


@contextmanager
def _errors():
    try:
        yield
    except people.MissingPerson as exc:
        raise HTTPException(404, str(exc)) from exc
    except people.Changed as exc:
        raise HTTPException(409, str(exc)) from exc
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc


@router.get("/api/people")
def person_directory():
    """Stable person ids, original label keys, editable names and current group roots. Display names may repeat."""
    return people.directory()


@router.post("/api/people")
def person_create(body: PersonCreate):
    """Create a separate identity even for a name already in use. No voice sample is required."""
    with _errors():
        return people.create(**body.model_dump(exclude_unset=True))


@router.get("/api/people/{person_id}")
def person_detail(person_id: str):
    """Group members, distinct conversations and the latest 50 user decisions. Old ids still work after merging."""
    with _errors():
        return people.detail(person_id)


@router.patch("/api/people/{person_id}")
def person_edit(person_id: str, body: PersonEdit):
    """Update display name, nickname or role without changing transcript labels or generated profiles."""
    with _errors():
        return people.edit(person_id, **body.model_dump(exclude_unset=True))


@router.post("/api/people/{person_id}/merge")
def person_merge(person_id: str, body: Merge):
    """Group this root under `target_id` and return a reversible `feedback_id`."""
    with _errors():
        return people.merge(person_id, body.target_id, body.reason.strip())


@router.post("/api/people/{person_id}/split")
def person_split(person_id: str, body: Split):
    """Undo an active merge in this group by feedback_id, restoring the original identities and their members."""
    with _errors():
        return people.split(person_id, body.feedback_id)
