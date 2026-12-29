"""Account calendar over immutable instance-local ISO stamps. Never change the process TZ."""
import datetime as dt
import functools
import os
from contextvars import ContextVar
from dataclasses import dataclass
from pathlib import Path
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError, available_timezones

from alldayrec import db


def instance() -> ZoneInfo | None:
    """Use the instance's IANA history when available. A current UTC offset isn't a time zone."""
    name = os.environ.get("TZ")
    if name is None:
        try:
            name = str(Path("/etc/localtime").resolve(strict=True)).split("/zoneinfo/", 1)[1]
        except (OSError, IndexError):
            return None
    try:
        return ZoneInfo(name.removeprefix(":") or "UTC")
    except (ZoneInfoNotFoundError, ValueError):
        return None


# Immutable instance configuration and IANA catalog only. Account settings stay in the bound database.
INSTANCE = instance()
viewer = ContextVar[dt.tzinfo | None]("viewer", default=None)
IANA_NAMES = frozenset(available_timezones() - {"localtime", "posixrules"})


def set_zone(name: str) -> dict:
    if not isinstance(name, str) or name not in IANA_NAMES:
        raise ValueError("timezone must be an IANA time zone")
    with db.tx() as c:
        if db.kv("timezone", c) != name:
            db.put_kv("timezone", name, c)
        return clock(c).info()


@dataclass(frozen=True)
class Clock:
    storage: ZoneInfo | None
    account: dt.tzinfo | None = None

    @property
    def name(self):
        zone = self.account or self.storage
        return str(zone) if zone else None

    def info(self) -> dict:
        return {"timezone": self.name, "source": "account" if self.account else "instance",
                "instance_timezone": self.storage.key if self.storage else None,
                **({"timezone_warning": "unknown_instance_zone"} if not self.storage else {})}

    def now(self, instant: dt.datetime | None = None) -> dt.datetime:
        """An injected naive time uses the original instance clock, like stored timestamps."""
        time = instant or dt.datetime.now(dt.timezone.utc)
        if time.tzinfo is None:
            time = time.replace(tzinfo=self.storage)
        return time.astimezone(self.account or self.storage)

    def local(self, stamp: str) -> tuple[str, str | None]:
        if not self.account:
            return stamp, None
        try:
            raw = dt.datetime.fromisoformat(stamp)
            warning = None
            if raw.tzinfo is None:
                raw = raw.replace(tzinfo=self.storage)
                if self.storage is None:
                    warning = "unknown_instance_zone"
                elif raw.utcoffset() != raw.replace(fold=1).utcoffset():
                    # Original offset-free rows have no fold bit. Do not claim exact playback time.
                    check = raw.astimezone(dt.timezone.utc).astimezone(self.storage)
                    warning = "ambiguous_instance_time" if check == raw else "nonexistent_instance_time"
            return raw.astimezone(self.account).isoformat(timespec="milliseconds"), warning
        except (TypeError, ValueError, OverflowError):
            return stamp, "invalid_instance_time"

    def day(self, stamp: str) -> str:
        return self.local(stamp)[0][:10] if self.account and len(stamp) > 10 else stamp[:10]

    def annotate(self, row: dict) -> dict:
        """Raw timestamps remain the only cursors, audio positions and sentence keys."""
        if not self.account:
            return row
        out = dict(row)
        for key in ("start", "end"):
            if row.get(key):
                out[key + "_local"], warning = self.local(row[key])
                if warning:
                    out["timezone_warning"] = warning
        for key in ("members", "segments", "rows", "hits"):
            if row.get(key):
                out[key] = [self.annotate(item) for item in row[key]]
        if row.get("other_recordings"):
            alternatives = []
            for link in row["other_recordings"]:
                source = db.conversation(link["id"])
                if source and source["id"] == link["id"] and source.get("device") == link.get("device"):
                    link = {**link, "start": source["start"], "end": source["end"]}
                alternatives.append(self.annotate(link))
            out["other_recordings"] = alternatives
        for key in ("row", "live"):
            if isinstance(row.get(key), dict):
                out[key] = self.annotate(row[key])
        return out

    def wall(self, value: str) -> str:
        """Convert a user-selected local wall time, refusing a DST gap or repeated hour."""
        raw = dt.datetime.fromisoformat(value)
        if raw.tzinfo:
            return self.boundary(value)
        if not self.account:
            return value
        raw = raw.replace(tzinfo=self.account)
        if raw.utcoffset() != raw.replace(fold=1).utcoffset():
            raise ValueError(f"{value} 在 {self.name} 不存在或对应两个时刻，请扩大查询时间范围")
        return raw.astimezone(self.storage).replace(tzinfo=None).isoformat(timespec="milliseconds")

    def display_rows(self, rows: list[dict]) -> list[dict]:
        """For plain-text displays only. Structured citations keep their raw timestamps."""
        if not self.account:
            return rows
        return [{**r, "start": self.local(r["start"])[0]} for r in rows]

    def boundary(self, day: str) -> str:
        """Date-only filters use local midnight. Opaque pagination cursors pass through."""
        if len(day) > 10:
            try:
                raw = dt.datetime.fromisoformat(day)
            except ValueError:
                return day
            if raw.tzinfo:
                return raw.astimezone(self.storage).replace(tzinfo=None).isoformat(timespec="milliseconds")
        if not self.account or len(day) != 10:
            return day
        try:
            wall = dt.datetime.combine(dt.date.fromisoformat(day), dt.time.min, self.account)
        except ValueError:
            return day
        return wall.astimezone(self.storage).replace(tzinfo=None).isoformat(timespec="seconds")

    def bounds(self, day: str) -> tuple[str, str]:
        date = dt.date.fromisoformat(day)
        return self.boundary(date.isoformat()), self.boundary((date + dt.timedelta(days=1)).isoformat())

    def counts(self, *, sentences=False, month=""):
        """Aggregate by account date without scanning full sentence bodies or leaking SQL state to other tenants."""
        c = db.conn()
        group = "account_day(substr(start,1,16))" if self.account else "substr(start,1,10)"
        if self.account:
            c.create_function("account_day", 1, functools.lru_cache(maxsize=64)(self.day))
        try:
            if sentences:
                return list(c.execute(f"SELECT {group}, count(*) FROM sentences GROUP BY 1 ORDER BY 1 DESC"))
            return list(c.execute(f"SELECT {group} AS d,count(*),coalesce(sum(speech_s),0) FROM conversations"
                                  " WHERE d LIKE ? GROUP BY 1 ORDER BY 1 DESC", (month + "%",)))
        finally:
            if self.account:
                c.create_function("account_day", 1, None)


def for_zone(zone: str | None) -> Clock:
    return Clock(INSTANCE, ZoneInfo(zone) if isinstance(zone, str) and zone in IANA_NAMES else None)


def clock(c=None) -> Clock:
    # Explicit viewer overrides are scoped to interactive requests. Writes always use the bound account.
    if c is None and (zone := viewer.get()) is not None:
        return Clock(INSTANCE, zone)
    return for_zone(db.kv("timezone", c))
