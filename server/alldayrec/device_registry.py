"""Tenant-local recorder identities. A file import's source is metadata, never its upload key."""
import json
import secrets
import sqlite3


def imported(device: str) -> bool:
    """Keep the legacy web and script import naming convention."""
    return device == "import" or device.startswith("import-")


def observe(c: sqlite3.Connection, device: str) -> None:
    """Called inside the existing write transaction. Never update a user's alias or archive flag."""
    if imported(device):
        c.execute("INSERT INTO import_batches(batch) VALUES (?) ON CONFLICT(batch) DO NOTHING", (device,))
    else:
        c.execute("INSERT INTO devices(id, raw_device) VALUES (lower(hex(randomblob(16))), ?) "
                  "ON CONFLICT(raw_device) DO NOTHING", (device,))


def discover(c: sqlite3.Connection) -> None:
    """Find historical streams without walking the audio or logs, also after running an older server."""
    # Index seeks, as in audio.devices(). A rollback can write a new stream without registering it.
    for table in ("pieces", "device_log", "device_status", "device_gain"):
        for (device,) in c.execute(
            f"WITH RECURSIVE d(x) AS (SELECT min(device) FROM {table} UNION ALL "
            f"SELECT (SELECT min(device) FROM {table} WHERE device > x) FROM d WHERE x IS NOT NULL) "
            "SELECT x FROM d WHERE x IS NOT NULL"
        ):
            observe(c, device)
    for (key,) in c.execute("SELECT key FROM kv WHERE key GLOB 'first_bind:*'"):
        observe(c, key.removeprefix("first_bind:"))


def _devices(c: sqlite3.Connection, device_id: str | None = None) -> list[dict]:
    # The registry reads the committed first_bind only. Asking about a recorder must never create a binding.
    sql = ("SELECT d.id, d.raw_device, d.alias, d.archived, k.value FROM devices d "
           "LEFT JOIN kv k ON k.key = 'first_bind:' || d.raw_device")
    rows = c.execute(sql + " WHERE d.id = ?", (device_id,)) if device_id else c.execute(sql + " ORDER BY d.rowid")
    return [{"id": did, "raw_device": raw, "alias": alias, "archived": bool(archived),
             "first_bind": json.loads(first) if first is not None else None}
            for did, raw, alias, archived, first in rows]


def listing(c: sqlite3.Connection) -> dict:
    return {"import_sources": dict(c.execute("SELECT batch, source_device_id FROM import_batches")),
            "devices": _devices(c)}


def update(c: sqlite3.Connection, device_id: str, alias: str | None, archived: bool | None) -> dict | None:
    found = c.execute("UPDATE devices SET alias = coalesce(?, alias), archived = coalesce(?, archived) WHERE id = ?",
                      (alias, archived, device_id))
    return _devices(c, device_id)[0] if found.rowcount else None


class BatchConflict(Exception):
    """An independent upload has already claimed this batch name or request ID."""


def reserve_batch(c: sqlite3.Connection, batch: str, request_id: str,
                  source_device_id: str | None, new_device_name: str | None) -> dict | None:
    """Reserve a new import stream before the first POST /api/chunks. Call inside a write transaction."""
    old = c.execute("SELECT batch, source_device_id, request_id FROM import_batches WHERE batch = ? OR request_id = ?",
                    (batch, request_id)).fetchone()
    if old:
        if old[0] != batch or old[2] != request_id:
            raise BatchConflict
        # A lost response can leave the form editable. Never quietly select a different source.
        if new_device_name:
            if not c.execute("SELECT 1 FROM devices WHERE id = ? AND raw_device IS NULL AND alias = ?",
                             (old[1], new_device_name)).fetchone():
                raise BatchConflict
        elif old[1] != source_device_id:
            raise BatchConflict
        return {"batch": batch, "source_device_id": old[1]}
    if source_device_id is not None:
        if not c.execute("SELECT 1 FROM devices WHERE id = ?", (source_device_id,)).fetchone():
            return None
    elif new_device_name:
        source_device_id = secrets.token_hex(16)
        c.execute("INSERT INTO devices(id, alias) VALUES (?, ?)", (source_device_id, new_device_name))
    c.execute("INSERT INTO import_batches(batch, source_device_id, request_id) VALUES (?, ?, ?)",
              (batch, source_device_id, request_id))
    return {"batch": batch, "source_device_id": source_device_id}
