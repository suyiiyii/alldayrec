"""Pluggable silent live-summary push dispatch protocol and on-demand gating.

The open-source server defines the versioned JSON payload contract (`schema_version: 1`),
the strict on-demand gate (only finalized conversations with real speech and non-empty
analysis emit `active`), and a module-level `PushDispatcher` registry whose default is a
zero-dependency `NoopPushDispatcher`. Commercial or custom deployments register a concrete
dispatcher (for example APNs Live Activity + FCM data-only senders) at startup without
coupling credentials or vendor SDKs into the public repository.
"""
from __future__ import annotations

import datetime as dt
import logging
import os
import re
import time
from dataclasses import dataclass, field
from typing import Any, Literal, Protocol, runtime_checkable

import anyio

from alldayrec import account_time, tenant

log = logging.getLogger("live")

SCHEMA_VERSION = 1
DEFAULT_STALE_AFTER_S = max(60, int(os.environ.get("LIVE_SUMMARY_STALE_AFTER_S", "1800")))
TALK_GOING_STALE_S = max(60, int(os.environ.get("TALK_GOING_STALE_S", "180")))
DEFAULT_DISPATCH_TIMEOUT_S = max(0.5, float(os.environ.get("LIVE_SUMMARY_DISPATCH_TIMEOUT_S", "5.0")))
MAX_TITLE_CHARS = 60
MAX_SUMMARY_CHARS = 160
MAX_DISPLAY_TITLE_CHARS = 60
MAX_DISPLAY_BODY_CHARS = 280
MAX_GOING_SUMMARY_CHARS = 220
MAX_ITEM_CHARS = 80
MAX_GOING_POINTS = 3
MAX_GOING_DECISIONS = 2
MAX_GOING_TODOS = 2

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
    going: bool = False
    display_title: str = ""
    display_body: str = ""
    tenant_id: str = ""

    def __post_init__(self) -> None:
        if not self.deep_link:
            object.__setattr__(self, "deep_link", conversation_deep_link(self.conversation_id))
        if self.speaker_count == 0 and self.speakers:
            object.__setattr__(self, "speaker_count", len(self.speakers))

    def to_dict(self) -> dict[str, Any]:
        out: dict[str, Any] = {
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
        if self.going:
            out["going"] = True
        if self.display_title:
            out["display_title"] = self.display_title
        if self.display_body:
            out["display_body"] = self.display_body
        if self.tenant_id:
            out["tenant_id"] = self.tenant_id
        return out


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
    except cancel_exc:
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


def build_dismiss_payload(
    conversation_id: str,
    *,
    tenant_id: str = "",
    now: float | None = None,
) -> LiveSummaryPayload:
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
        tenant_id=(tenant_id or "").strip(),
    )


def build_live_summary_payload(
    conv: dict[str, Any],
    summary_row: dict[str, Any] | None,
    *,
    tenant_id: str = "",
    now: float | None = None,
    stale_after_s: int | None = None,
) -> LiveSummaryPayload | None:
    """Build an `event="active"` payload only when finalized analysis produced meaningful content.

    Returns `None` (strict silent skip) when:
    - summary status is not `"done"`;
    - there is no speech (`speech_s <= 0` or `sentences == 0` when present);
    - cleaned `summary` body is empty (title-only or short-speech short-circuit never activates); or
    - the finalized summary or conversation end has aged past `stale_after_s` (default 30 min).

    `stale_after` is anchored to `conv["end"] + stale_after_s` (falling back to `created_at`
    then `now` only when `conv["end"]` is absent), aligning with `/api/chunks?glance=1` and
    pending-summary expiry so repeated reads never extend TTL and closing-window cutoffs match.
    `updated_at` reflects `created_at` (falling back to `conv["end"]`).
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
    created_ts = _parse_iso_ts(summary_row.get("created_at"))
    stale_anchor = end_ts if end_ts is not None else (created_ts if created_ts is not None else now_val)
    stale_after = int(stale_anchor) + ttl
    if now_val >= stale_after:
        return None
    updated_at = int(created_ts if created_ts is not None else stale_anchor)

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
        tenant_id=(tenant_id or "").strip(),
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
    resolved_tenant = tenant_id
    if resolved_tenant is None:
        cur = tenant.current.get(None)
        resolved_tenant = cur.id if cur is not None else ""
    payload = build_live_summary_payload(
        conv,
        summary_row,
        tenant_id=resolved_tenant,
        now=now,
        stale_after_s=stale_after_s,
    )
    if payload is None:
        return None
    device = conv.get("device")
    return LiveSummaryEvent(
        tenant_id=resolved_tenant,
        device=device if isinstance(device, str) and device else None,
        payload=payload,
    )


def _truncate_body(lines: list[str], max_chars: int = MAX_DISPLAY_BODY_CHARS, *, preserve_last: bool = False) -> str:
    clean = [line.strip() for line in lines if isinstance(line, str) and line.strip()]
    if not clean:
        return ""
    joined = "\n".join(clean)
    if len(joined) <= max_chars:
        return joined
    if preserve_last and len(clean) >= 2:
        tail = clean[-1]
        if len(tail) >= max_chars:
            return tail[: max_chars - 1].rstrip() + "…"
        budget = max_chars - len(tail) - 1
        head = "\n".join(clean[:-1])
        if budget <= 1:
            return tail
        if len(head) > budget:
            head = head[: budget - 1].rstrip() + "…"
        return f"{head}\n{tail}" if head else tail
    return joined[: max_chars - 1].rstrip() + "…"


def _clock_hhmm(unix_ts: int | float | None) -> str:
    if unix_ts is None or unix_ts <= 0:
        return ""
    try:
        iso_s = dt.datetime.fromtimestamp(float(unix_ts)).isoformat(timespec="seconds")
        local_iso, _ = account_time.clock().local(iso_s)
        return local_iso[11:16]
    except (ValueError, OverflowError, OSError):
        return ""


def _clean_items(raw: Any, limit: int, max_chars: int = MAX_ITEM_CHARS) -> list[str]:
    if not isinstance(raw, list):
        return []
    out: list[str] = []
    for item in raw:
        if len(out) >= limit:
            break
        if isinstance(item, dict):
            who = _clean_text(item.get("who") or item.get("owner"), 24)
            what = _clean_text(item.get("what") or item.get("text"), max_chars)
            if not what:
                continue
            text = f"{who}：{what}" if who else what
            cleaned = _clean_text(text, max_chars)
        else:
            cleaned = _clean_text(item, max_chars)
        if cleaned:
            out.append(cleaned)
    return out


def _clean_speakers(raw: Any) -> list[str]:
    if not isinstance(raw, list):
        return []
    seen: set[str] = set()
    out: list[str] = []
    for item in raw:
        if not isinstance(item, str):
            continue
        name = _WHITESPACE.sub(" ", item).strip()
        if not name or name == "S?" or name in seen:
            continue
        seen.add(name)
        out.append(name)
    return out


def _pick_live_topic(live_state: dict[str, Any] | None) -> dict[str, Any] | None:
    if not isinstance(live_state, dict):
        return None
    topics = live_state.get("topics")
    if not isinstance(topics, list) or not topics:
        return None
    for topic in reversed(topics):
        if not isinstance(topic, dict):
            continue
        has_content = (
            bool(_clean_text(topic.get("title"), MAX_DISPLAY_TITLE_CHARS))
            or bool(_clean_items(topic.get("points"), 1))
            or bool(_clean_items(topic.get("decisions"), 1))
            or bool(_clean_items(topic.get("todos"), 1))
        )
        if has_content:
            return topic
    return None


def build_going_talk_fields(
    conv: dict[str, Any],
    live_state: dict[str, Any] | None,
    *,
    lang: str = "zh",
    now: float | None = None,
    stale_after_s: int | None = None,
) -> dict[str, Any]:
    """Build ongoing-conversation live-summary and server-rendered display fields for `/api/chunks?glance=1`.

    Preserves strict length caps and backward compatibility (old clients ignore unknown keys; new clients
    display `display_title` / `display_body` directly and fall back to structured fields on old servers).
    """
    is_en = str(lang or "").lower().startswith("en")
    now_val = time.time() if now is None else float(now)
    ttl = TALK_GOING_STALE_S if stale_after_s is None else max(30, int(stale_after_s))
    stale_after = int(now_val) + ttl

    speech_s = max(0, int(round(float(conv.get("speech_s") or 0))))
    minutes = max(1, speech_s // 60)
    speakers = _clean_speakers((live_state or {}).get("participants") or conv.get("participants"))
    people = max(len(speakers), max(0, int(conv.get("people") or 0)))

    topic = _pick_live_topic(live_state)
    live_wall = (live_state or {}).get("wall")
    live_at = _parse_iso_ts((live_state or {}).get("at"))
    updated_at = (
        int(float(live_wall))
        if isinstance(live_wall, (int, float)) and live_wall > 0
        else (int(live_at) if live_at is not None else int(now_val))
    )

    if is_en:
        people_part = f"{people} {'person' if people == 1 else 'people'}" if people > 0 else ""
        dur_part = f"{minutes} min"
        default_going_title = " · ".join(p for p in ("In a conversation", people_part, dur_part) if p)
    else:
        people_part = f"{people} 人" if people > 0 else ""
        dur_part = f"已说 {minutes} 分钟"
        default_going_title = " · ".join(p for p in ("对话中", people_part, dur_part) if p)

    out: dict[str, Any] = {
        "updated_at": updated_at,
        "stale_after": stale_after,
        "deep_link": "alldayrec://live",
        "display_title": _clean_text(default_going_title, MAX_DISPLAY_TITLE_CHARS),
        "display_body": "",
    }
    if speakers:
        out["speakers"] = speakers
    if people > 0:
        out["speaker_count"] = people

    if topic is None:
        return out

    title = _clean_text(topic.get("title"), MAX_DISPLAY_TITLE_CHARS)
    points = _clean_items(topic.get("points"), MAX_GOING_POINTS)
    decisions = _clean_items(topic.get("decisions"), MAX_GOING_DECISIONS)
    todo_items = _clean_items(topic.get("todos"), MAX_GOING_TODOS)

    sep = "; " if is_en else "；"
    body_lines: list[str] = []
    if points:
        body_lines.append(sep.join(points))
    if decisions:
        prefix = "Decisions: " if is_en else "决定："
        body_lines.append(prefix + sep.join(decisions))
    if todo_items:
        prefix = "To-dos: " if is_en else "待办："
        body_lines.append(prefix + sep.join(todo_items))

    summary_text = _truncate_body(body_lines, MAX_GOING_SUMMARY_CHARS)
    clock_str = _clock_hhmm(updated_at)
    upd_part = (f"Updated {clock_str}" if is_en else f"更新 {clock_str}") if clock_str else ""
    meta_line = " · ".join(p for p in (people_part, dur_part, upd_part) if p)

    display_title = title or ("In a conversation" if is_en else "对话中")
    display_body = _truncate_body(
        [*body_lines, meta_line],
        MAX_DISPLAY_BODY_CHARS,
        preserve_last=bool(meta_line),
    )

    out.update({
        "title": title,
        "summary": summary_text,
        "points": points,
        "decisions": decisions,
        "todo_items": todo_items,
        "display_title": display_title,
        "display_body": display_body,
    })
    return out


def build_done_display_fields(
    conv: dict[str, Any],
    summary_row: dict[str, Any] | None,
    live_payload: LiveSummaryPayload | None,
    *,
    lang: str = "zh",
    stale_after_s: int | None = None,
) -> dict[str, Any]:
    """Build server-rendered display fields for a recently closed conversation (`state == 'done'`).

    - Pending summary (`status` not `"done"` / `"failed"`): shows `"纪要生成中"` / `"Generating summary"`.
    - Finalized valid summary (`live_payload` present): returns title + formatted summary body.
    - Failed or empty short-circuited summary (`status == "done"` with `live_payload is None`): returns `{}`
      so the client stays silent and does not surface an empty shell.
    """
    is_en = str(lang or "").lower().startswith("en")
    s = summary_row or {}
    status = s.get("status")
    if status == "done":
        if live_payload is None:
            return {}
        title = live_payload.title or ("Latest summary" if is_en else "最新对话总结")
        speaker_line = ""
        if live_payload.speakers:
            head = " · ".join(live_payload.speakers[:4])
            extra = max(live_payload.speaker_count, len(live_payload.speakers)) - min(4, len(live_payload.speakers))
            speaker_line = f"{head} +{extra}" if extra > 0 else head
        elif live_payload.speaker_count > 0:
            speaker_line = (
                f"{live_payload.speaker_count} {'speaker' if live_payload.speaker_count == 1 else 'speakers'}"
                if is_en
                else f"{live_payload.speaker_count} 位说话人"
            )
        body = _truncate_body([speaker_line, live_payload.summary], MAX_DISPLAY_BODY_CHARS)
        return {
            "display_title": _clean_text(title, MAX_DISPLAY_TITLE_CHARS),
            "display_body": body,
        }
    if status == "failed":
        return {}
    cid = str(conv.get("id") or "").strip()
    ttl = DEFAULT_STALE_AFTER_S if stale_after_s is None else max(1, int(stale_after_s))
    end_ts = _parse_iso_ts(conv.get("end"))
    anchor = int(end_ts) if end_ts is not None else int(time.time())
    out: dict[str, Any] = {
        "updated_at": anchor,
        "stale_after": anchor + ttl,
        "display_title": "Generating summary" if is_en else "纪要生成中",
        "display_body": "",
    }
    if cid:
        out["conversation_id"] = cid
        out["deep_link"] = conversation_deep_link(cid)
    return out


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
    except cancel_exc:
        raise
    except Exception as exc:
        log.warning("live summary payload build failed: %r", exc)
        return None
    if event is None:
        return None
    await emit_live_summary(event, timeout=timeout)
    return event


def build_going_live_summary_payload(
    conv: dict[str, Any],
    live_state: dict[str, Any] | None,
    *,
    device: str = "",
    lang: str = "zh",
    tenant_id: str = "",
    now: float | None = None,
    stale_after_s: int | None = None,
) -> LiveSummaryPayload | None:
    """Build an `event="active", going=True` payload for an ongoing conversation with finalized live analysis.

    Enables iOS APNs push-to-start (creating the first Live Activity while locked/in background) and
    Android FCM silent ongoing updates when a concrete `PushDispatcher` is registered.
    Returns `None` (strict silent skip) when:
    - `live_state` contains draft ASR (`drafted=True`) or has no meaningful topic; or
    - `conv` has no speech (`speech_s <= 0` or empty sentences).
    """
    if not isinstance(conv, dict) or not isinstance(live_state, dict):
        return None
    if live_state.get("drafted"):
        return None
    speech_s = conv.get("speech_s")
    if speech_s is not None and float(speech_s) <= 0:
        return None
    sentences = conv.get("sentences")
    if isinstance(sentences, list) and not sentences:
        return None
    if isinstance(sentences, int) and sentences <= 0:
        return None
    if _pick_live_topic(live_state) is None:
        return None

    fields = build_going_talk_fields(conv, live_state, lang=lang, now=now, stale_after_s=stale_after_s)
    title = _clean_text(fields.get("title") or fields.get("display_title"), MAX_TITLE_CHARS)
    summary_text = _clean_text(fields.get("summary"), MAX_GOING_SUMMARY_CHARS)
    display_title = str(fields.get("display_title") or "").strip()
    display_body = str(fields.get("display_body") or "").strip()
    if not (title or summary_text or display_title or display_body):
        return None

    start_key = str(conv.get("start") or live_state.get("start") or "").strip()
    dev_key = str(device or conv.get("device") or "").strip()
    conv_id = f"going:{dev_key}:{start_key}" if dev_key else f"going:{start_key}"
    speakers = list(fields.get("speakers") or [])
    speaker_count = max(len(speakers), int(fields.get("speaker_count") or 0))
    return LiveSummaryPayload(
        schema_version=SCHEMA_VERSION,
        event="active",
        conversation_id=conv_id,
        title=title,
        summary=summary_text,
        speakers=speakers,
        speaker_count=speaker_count,
        updated_at=int(fields.get("updated_at") or 0),
        stale_after=int(fields.get("stale_after") or 0),
        deep_link="alldayrec://live",
        going=True,
        display_title=display_title,
        display_body=display_body,
        tenant_id=(tenant_id or "").strip(),
    )


def build_going_live_summary_event(
    conv: dict[str, Any],
    live_state: dict[str, Any] | None,
    *,
    device: str = "",
    lang: str = "zh",
    tenant_id: str | None = None,
    now: float | None = None,
    stale_after_s: int | None = None,
) -> LiveSummaryEvent | None:
    """Wrap a finalized ongoing live summary with tenant and device metadata, or return `None`."""
    resolved_tenant = tenant_id
    if resolved_tenant is None:
        cur = tenant.current.get(None)
        resolved_tenant = cur.id if cur is not None else ""
    payload = build_going_live_summary_payload(
        conv,
        live_state,
        device=device,
        lang=lang,
        tenant_id=resolved_tenant,
        now=now,
        stale_after_s=stale_after_s,
    )
    if payload is None:
        return None
    dev = device or (conv.get("device") if isinstance(conv.get("device"), str) else None)
    return LiveSummaryEvent(
        tenant_id=resolved_tenant,
        device=dev if isinstance(dev, str) and dev else None,
        payload=payload,
    )


async def emit_for_ongoing(
    conv: dict[str, Any],
    live_state: dict[str, Any] | None,
    *,
    device: str = "",
    lang: str = "zh",
    tenant_id: str | None = None,
    now: float | None = None,
    stale_after_s: int | None = None,
    timeout: float | None = None,
) -> LiveSummaryEvent | None:
    """Gate and dispatch an ongoing finalized live summary (e.g. iOS push-to-start while locked)."""
    cancel_exc = anyio.get_cancelled_exc_class()
    try:
        event = build_going_live_summary_event(
            conv,
            live_state,
            device=device,
            lang=lang,
            tenant_id=tenant_id,
            now=now,
            stale_after_s=stale_after_s,
        )
    except cancel_exc:
        raise
    except Exception as exc:
        log.warning("ongoing live summary payload build failed: %r", exc)
        return None
    if event is None:
        return None
    await emit_live_summary(event, timeout=timeout)
    return event
