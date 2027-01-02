"""Wire instants, process-local SQLite wall clocks, and the viewer's calendar.

Never change TZ at request time. Naive stored values use the same process zone as
datetime.fromtimestamp in the writer, including its historical offset rules.
"""
import datetime as dt
import re
from contextvars import ContextVar
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from fastapi import Depends, HTTPException
from fastapi.responses import JSONResponse
from starlette.requests import HTTPConnection

from alldayrec import account_time

utc = ContextVar("wire_utc", default=False)
_FIELDS = frozenset({
    "start", "end", "from", "to", "at", "shown_at", "created_at", "updated_at",
    "conv_start", "conv_end", "audio_start", "audio_end", "last_audio", "last_speech",
    "done_to", "draft_to", "received_to", "hold", "hold_seen", "hold_until",
    "clip_start", "clip_end", "judged_at", "unmerged_at", "restored_at", "fed_to", "upto",
    "t", "first", "last", "first_seen", "last_seen", "first_at", "last_at", "closed_at", "marked_at",
})
_STAMP = re.compile(r"\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(?:\.\d{1,6})?(?:Z|[+-]\d\d:\d\d)?")


def zone(params):
    if name := params.get("tz"):
        try:
            return ZoneInfo(name)
        except (ValueError, TypeError, ZoneInfoNotFoundError):
            if params.get("tz_offset_min") is None:
                raise HTTPException(400, "invalid time zone") from None
    if (offset := params.get("tz_offset_min")) is not None:
        try:
            minutes = int(str(offset))
            if -840 <= minutes <= 840:
                return dt.timezone(dt.timedelta(minutes=minutes))
        except ValueError:
            pass
        raise HTTPException(400, "invalid tz_offset_min")
    return None


async def negotiate(conn: HTTPConnection):
    # Keep timezone settings and background jobs independent of the device looking at a recording.
    path = conn.scope["route"].path
    interactive = path in ("/mcp", "/api/ask", "/api/ask/stream", "/api/calendar", "/api/days", "/api/recap", "/api/search",
                           "/api/sentences", "/api/conversations", "/api/sounds/day", "/api/phone-spans",
                           "/api/device-log", "/api/calls", "/api/upgrades", "/api/todos/due")
    v = account_time.viewer.set(zone(conn.query_params) if interactive else None)
    u = utc.set(conn.query_params.get("time", conn.headers.get("x-time-format")) == "utc")
    try:
        yield
    finally:
        account_time.viewer.reset(v)
        utc.reset(u)


def local(value: str) -> dt.datetime:
    """Instant -> storage wall clock. Legacy naive input already has that meaning."""
    d = dt.datetime.fromisoformat(value)
    return d.astimezone(account_time.INSTANCE).replace(tzinfo=None) if d.tzinfo else d


def _format(d: dt.datetime, original: str) -> str:
    # Preserve the writer's fractional width: cursors compare as SQLite TEXT.
    digits = re.search(r"\.(\d+)", original)
    if not digits:
        return d.isoformat(timespec="seconds")
    return d.isoformat(timespec="microseconds")[:20 + len(digits[1])]


def storage(value: str) -> str:
    return _format(local(value), value)


def instant(value: str) -> str:
    d = dt.datetime.fromisoformat(value)
    if d.tzinfo is None:
        d = d.replace(tzinfo=account_time.INSTANCE)
    d = d.astimezone(dt.timezone.utc)
    return _format(d.replace(tzinfo=None), value) + "Z"


def _render(value, render):
    if isinstance(value, str) and _STAMP.fullmatch(value):
        try:
            return render(value)
        except (ValueError, OverflowError):
            pass  # malformed legacy metadata
    return value


def convert(data, render=instant):
    """Copy only at the boundary. Never edit shared WS messages or model text."""
    if isinstance(data, list):
        return [convert(v, render) for v in data]
    if not isinstance(data, dict):
        return data
    out = {}
    for k, v in data.items():
        if k == "points_at" and isinstance(v, list):
            v = [_render(t, render) for t in v]
        elif k == "late_pending" and isinstance(v, dict) and isinstance(v.get("spans"), list):
            spans = [[_render(t, render) for t in pair] if isinstance(pair, list) else pair for pair in v["spans"]]
            v = {**v, "spans": spans}
        elif isinstance(v, (list, dict)):
            v = convert(v, render)
        elif k in _FIELDS and not (k == "to" and "from" not in data and data.get("type") != "final"):
            # A todo's "to" is a recipient. Only convert range endpoints.
            v = _render(v, render)
        out[k] = v
    return out


def managed_view(data, parent=None):
    """Project stored and live results without changing objects shared with the pipeline."""
    if isinstance(data, list):
        return [managed_view(v, parent) for v in data]
    if not isinstance(data, dict):
        return data
    summary = parent == "summary" or data.get("type") == "summary" or ("conversation" in data and "status" in data)
    out = {}
    for k, v in data.items():
        if k in ("engine", "commit", "usage", "prompt_version") or (parent == "processing" and k == "diarization"):
            continue
        if k == "model" and parent != "hw":
            if not summary:
                continue
            # The conversation page distinguishes a generated summary from a short recording by truthiness.
            v = "managed" if v else v
        elif k == "error" and summary and v:
            v = ("[resummarize_failed] 重新生成失败，已保留原摘要" if str(v).startswith("[resummarize_failed]")
                 else "[llm_failed] 摘要生成失败，请稍后重试")
        elif k == "calls" and "answer" in data:
            v = []
        elif isinstance(v, (list, dict)):
            # Device-log status rows are recorder reports too, without a wrapping hw key.
            hardware = k == "status" and "events" in data and "audio" in data
            v = managed_view(v, "hw" if hardware else k)
        out[k] = v
    return out


class ProtocolJSON(JSONResponse):
    def render(self, content):
        from alldayrec import auth  # offline time conversion does not require the server
        if auth.hide_operator_diagnostics():
            content = managed_view(content)
        return super().render(convert(content) if utc.get() else content)


def options():
    return dict(default_response_class=ProtocolJSON, dependencies=[Depends(negotiate)])


def query_time(value: str) -> str:
    try:
        if not value:
            return value
        if len(value) == 10:
            dt.date.fromisoformat(value)
            return account_time.clock().boundary(value)
        return storage(value)
    except (ValueError, OverflowError):
        raise HTTPException(400, "invalid timestamp") from None


def bounds(date="", start=None, end=None):
    """Return the calendar label and half-open storage range, never assume 24 hours."""
    try:
        clock = account_time.clock()
        if start is not None or end is not None:
            a, b = dt.datetime.fromisoformat(start or ""), dt.datetime.fromisoformat(end or "")
            if not a.tzinfo or not b.tzinfo or a >= b:
                raise ValueError
            day = dt.date.fromisoformat(date) if date else clock.now(a).date()
            return day.isoformat(), _bound(local(start)), _bound(local(end))
        day = dt.date.fromisoformat(date) if date else clock.now().date()
        return day.isoformat(), *clock.bounds(day.isoformat())
    except (ValueError, OverflowError):
        raise HTTPException(400, "expected YYYY-MM-DD or an increasing pair of offset timestamps") from None


def _bound(d):
    # Include exact whole seconds even when the client sends .000Z.
    return d.isoformat(timespec="microseconds").rstrip("0").rstrip(".")
