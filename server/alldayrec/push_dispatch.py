"""Pluggable silent live-summary push dispatch protocol and on-demand gating.

The open-source server defines the versioned JSON payload contract (`schema_version: 1`),
the strict on-demand gate (only finalized conversations with real speech and non-empty
analysis emit `active`), and a module-level `PushDispatcher` registry whose default is a
zero-dependency `NoopPushDispatcher`. Commercial or custom deployments register a concrete
dispatcher (for example APNs Live Activity + FCM data-only senders) at startup without
coupling credentials or vendor SDKs into the public repository.
"""
from __future__ import annotations

import asyncio
import datetime as dt
import logging
import os
import re
import time
from dataclasses import dataclass, field
from typing import Any, Literal, Protocol, runtime_checkable

import anyio

from alldayrec import tenant

log = logging.getLogger("live")

SCHEMA_VERSION = 1
DEFAULT_STALE_AFTER_S = max(60, int(os.environ.get("LIVE_SUMMARY_STALE_AFTER_S", "1800")))
DEFAULT_DISPATCH_TIMEOUT_S = max(0.5, float(os.environ.get("LIVE_SUMMARY_DISPATCH_TIMEOUT_S", "5.0")))
MAX_TITLE_CHARS = 60
MAX_SUMMARY_CHARS = 160

_WHITESPACE = re.compile(r"\s+")
_PUNCT_ONLY = re.compile(r"^[\W_]+$", re.UNICODE)
_SHELL_TEXTS = frozenset({"无", "暂无", "无内容", "无摘要", "none", "n/a", "null", "empty"})


def _clean_text(value: Any, max_chars: int) -> str:
    if not isinstance(value, str):
        return ""
    text = _WHITESPACE.sub(" ", value).strip()
    if not text or _PUNCT_ONLY.fullmatch(text) or text.lower() in _SHELL_TEXTS:
        return ""
    if len(text) <= max_chars:
        return text
    return text[: max_chars - 1].rstrip() + "…"


def _parse_iso_ts(value: Any) -> float | None:
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        parsed = dt.datetime.fromisoformat(value)
    except ValueError:
        return None
    return parsed.timestamp()


def _extract_speakers(conv: dict[str, Any], summary_row: dict[str, Any]) -> list[str]:
    seen: set[str] = set()
    ordered: list[str] = []

    def add(raw: Any) -> None:
        if not isinstance(raw, str):
            return
        name = _WHITESPACE.sub(" ", raw).strip()
        if not name or name == "S?" or name in seen:
            return
        seen.add(name)
        ordered.append(name)

    for item in summary_row.get("people") or []:
        if isinstance(item, dict):
            add(item.get("who"))
    for participant in conv.get("participants") or []:
        add(participant)
    return ordered


def conversation_deep_link(conversation_id: str) -> str:
    cid = (conversation_id or "").strip()
    return f"alldayrec://conversation/{cid}" if cid else "alldayrec://live"


@dataclass(frozen=True)
class LiveSummaryPayload:
    """Canonical silent live-summary JSON payload (`schema_version: 1`)."""

    event: Literal["active", "dismiss"]
    conversation_id: str
    title: str = ""
    summary: str = ""
    speakers: list[str] = field(default_factory=list)
    speaker_count: int = 0
    updated_at: int = 0
    stale_after: int = 0
    deep_link: str = ""
    schema_version: int = SCHEMA_VERSION

    def __post_init__(self) -> None:
        if not self.deep_link:
            object.__setattr__(self, "deep_link", conversation_deep_link(self.conversation_id))
        if self.speaker_count == 0 and self.speakers:
            object.__setattr__(self, "speaker_count", len(self.speakers))

    def to_dict(self) -> dict[str, Any]:
        return {
            "schema_version": self.schema_version,
            "event": self.event,
            "conversation_id": self.conversation_id,
            "title": self.title,
            "summary": self.summary,
            "speakers": list(self.speakers),
            "speaker_count": self.speaker_count,
            "updated_at": self.updated_at,
            "stale_after": self.stale_after,
            "deep_link": self.deep_link,
        }


@dataclass(frozen=True)
class LiveSummaryEvent:
    """Tenant-scoped live-summary push dispatch envelope."""

    tenant_id: str
    device: str | None
    payload: LiveSummaryPayload

    def to_dict(self) -> dict[str, Any]:
        return {
            "tenant_id": self.tenant_id,
            "device": self.device,
            "payload": self.payload.to_dict(),
        }


@runtime_checkable
class PushDispatcher(Protocol):
    async def dispatch_live_summary(self, event: LiveSummaryEvent) -> None: ...


class NoopPushDispatcher:
    """Default open-source dispatcher: zero external dependencies and zero network calls."""

    async def dispatch_live_summary(self, event: LiveSummaryEvent) -> None:
        return None


_NOOP = NoopPushDispatcher()
_dispatcher: PushDispatcher = _NOOP


def register_push_dispatcher(dispatcher: PushDispatcher | None) -> None:
    """Register the process-wide push dispatcher, or pass `None` to restore the default no-op."""
    global _dispatcher
    _dispatcher = _NOOP if dispatcher is None else dispatcher


def get_push_dispatcher() -> PushDispatcher:
    """Return the currently registered `PushDispatcher` (defaults to `NoopPushDispatcher`)."""
    return _dispatcher


async def emit_live_summary(
    event: LiveSummaryEvent,
    *,
    timeout: float | None = None,
) -> None:
    """Dispatch one live-summary event with timeout and error isolation.

    Dispatcher exceptions and timeouts are logged so they never slow down or interrupt
    summary persistence, while task cancellation (`CancelledError`) still propagates.
    """
    timeout_s = DEFAULT_DISPATCH_TIMEOUT_S if timeout is None else max(0.01, float(timeout))
    cancel_exc = anyio.get_cancelled_exc_class()
    try:
        with anyio.fail_after(timeout_s):
            await get_push_dispatcher().dispatch_live_summary(event)
    except (cancel_exc, asyncio.CancelledError):
        raise
    except TimeoutError:
        log.warning(
            "live summary push dispatch timed out after %.2fs for %s (%s)",
            timeout_s,
            event.payload.conversation_id,
            event.payload.event,
        )
    except Exception as exc:
        log.warning(
            "live summary push dispatch failed for %s (%s): %r",
            event.payload.conversation_id,
            event.payload.event,
            exc,
        )


def build_dismiss_payload(conversation_id: str, *, now: float | None = None) -> LiveSummaryPayload:
    """Construct a canonical `event="dismiss"` payload to clear an expired or removed live summary."""
    now_ts = int(time.time() if now is None else now)
    return LiveSummaryPayload(
        schema_version=SCHEMA_VERSION,
        event="dismiss",
        conversation_id=(conversation_id or "").strip(),
        title="",
        summary="",
        speakers=[],
        speaker_count=0,
        updated_at=now_ts,
        stale_after=now_ts,
        deep_link=conversation_deep_link(conversation_id),
    )


def build_live_summary_payload(
    conv: dict[str, Any],
    summary_row: dict[str, Any] | None,
    *,
    now: float | None = None,
    stale_after_s: int | None = None,
) -> LiveSummaryPayload | None:
    """Build an `event="active"` payload only when finalized analysis produced meaningful content.

    Returns `None` (strict silent skip) when:
    - summary status is not `"done"`;
    - there is no speech (`speech_s <= 0` or `sentences == 0` when present);
    - cleaned `summary` body is empty (title-only or short-speech short-circuit never activates); or
    - the finalized summary or conversation end has aged past `stale_after_s` (default 30 min).

    `updated_at` and `stale_after` are anchored to the persisted summary `created_at` (falling back
    to `conv["end"]`) rather than current wall-clock read time so repeated uploads/reads never
    extend TTL.
    """
    if not isinstance(conv, dict) or not isinstance(summary_row, dict):
        return None
    if summary_row.get("status") != "done":
        return None

    conversation_id = str(conv.get("id") or summary_row.get("conversation") or "").strip()
    if not conversation_id:
        return None

    speech_s = conv.get("speech_s")
    if speech_s is not None and float(speech_s) <= 0:
        return None
    sentences = conv.get("sentences")
    if sentences is not None and int(sentences) <= 0:
        return None

    title = _clean_text(summary_row.get("title"), MAX_TITLE_CHARS)
    summary_text = _clean_text(summary_row.get("summary"), MAX_SUMMARY_CHARS)

    # Strict cross-repo contract: finalized summary body must be non-empty.
    if not summary_text:
        return None

    now_val = time.time() if now is None else float(now)
    ttl = DEFAULT_STALE_AFTER_S if stale_after_s is None else max(1, int(stale_after_s))
    end_ts = _parse_iso_ts(conv.get("end"))
    if end_ts is not None and (now_val - end_ts) >= ttl:
        return None

    created_ts = _parse_iso_ts(summary_row.get("created_at"))
    anchor_ts = created_ts if created_ts is not None else (end_ts if end_ts is not None else now_val)
    updated_at = int(anchor_ts)
    stale_after = updated_at + ttl
    if int(now_val) >= stale_after:
        return None

    speakers = _extract_speakers(conv, summary_row)
    speaker_count = len(speakers) if speakers else max(0, int(conv.get("people") or 0))
    return LiveSummaryPayload(
        schema_version=SCHEMA_VERSION,
        event="active",
        conversation_id=conversation_id,
        title=title,
        summary=summary_text,
        speakers=speakers,
        speaker_count=speaker_count,
        updated_at=updated_at,
        stale_after=stale_after,
        deep_link=conversation_deep_link(conversation_id),
    )


def build_live_summary_event(
    conv: dict[str, Any],
    summary_row: dict[str, Any] | None,
    *,
    tenant_id: str | None = None,
    now: float | None = None,
    stale_after_s: int | None = None,
) -> LiveSummaryEvent | None:
    """Wrap a valid `LiveSummaryPayload` with tenant and device metadata, or return `None`."""
    payload = build_live_summary_payload(conv, summary_row, now=now, stale_after_s=stale_after_s)
    if payload is None:
        return None
    resolved_tenant = tenant_id
    if resolved_tenant is None:
        cur = tenant.current.get(None)
        resolved_tenant = cur.id if cur is not None else ""
    device = conv.get("device")
    return LiveSummaryEvent(
        tenant_id=resolved_tenant,
        device=device if isinstance(device, str) and device else None,
        payload=payload,
    )


async def emit_for_summary(
    conv: dict[str, Any],
    summary_row: dict[str, Any] | None,
    *,
    tenant_id: str | None = None,
    now: float | None = None,
    stale_after_s: int | None = None,
    timeout: float | None = None,
) -> LiveSummaryEvent | None:
    """Gate and dispatch a finalized conversation summary; malformed inputs and dispatch errors never raise."""
    cancel_exc = anyio.get_cancelled_exc_class()
    try:
        event = build_live_summary_event(
            conv,
            summary_row,
            tenant_id=tenant_id,
            now=now,
            stale_after_s=stale_after_s,
        )
    except (cancel_exc, asyncio.CancelledError):
        raise
    except Exception as exc:
        log.warning("live summary payload build failed: %r", exc)
        return None
    if event is None:
        return None
    await emit_live_summary(event, timeout=timeout)
    return event
