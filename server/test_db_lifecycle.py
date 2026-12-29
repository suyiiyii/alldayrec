"""Exercise upgrades, durable transactions and handle ownership on real SQLite files."""
import sqlite3
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing

import numpy as np
import pytest

from alldayrec import db, tenant


def fail_on_insert(c, target):
    def deny(action, table, column, database, trigger):
        return sqlite3.SQLITE_DENY if action == sqlite3.SQLITE_INSERT and table == target else sqlite3.SQLITE_OK

    c.set_authorizer(deny)
    try:
        with pytest.raises(sqlite3.DatabaseError, match="not authorized"):
            db.init()
    finally:
        c.set_authorizer(None)
    assert not c.in_transaction


def test_legacy_upgrade_rolls_back_and_reopens_once(tmp_path):
    t = tenant.enter(tenant.Tenant("legacy", "", tmp_path, tmp_path))
    c = db.conn()
    c.executescript("""
        CREATE TABLE stars (id TEXT PRIMARY KEY, conv TEXT NOT NULL, at TEXT NOT NULL);
        INSERT INTO stars VALUES ('f1', 'c1', '2026-02-10T11:10:00');
        CREATE TABLE people (name TEXT PRIMARY KEY, n INTEGER NOT NULL, e BLOB NOT NULL);
        CREATE TABLE mcp_links (id TEXT PRIMARY KEY, label TEXT, secret_hash TEXT, prefix TEXT,
                                created_at TEXT, last_used_at TEXT);
        INSERT INTO mcp_links(id) VALUES ('old');
    """)
    c.execute("INSERT INTO people VALUES ('Example', 2, ?)", (db.blob([1.0, 0.0]),))
    fail_on_insert(c, "contacts")  # after DDL, the star copy, and creation of the enrollment ledger
    assert [r[1] for r in c.execute("PRAGMA table_info(stars)")] == ["id", "conv", "at"]
    assert not c.execute("SELECT 1 FROM sqlite_master WHERE name IN ('enrolled', 'stars_old', 'voiceprint_vault')").fetchone()
    assert not c.execute("SELECT 1 FROM pragma_table_info('mcp_links') WHERE name = 'can_write'").fetchone()
    for _ in range(2):
        db.close_thread()
        db.init()
        with closing(db.read_only(t.db)) as check:
            assert check.execute("SELECT can_write FROM mcp_links WHERE id='old'").fetchone()[0] == 1
            assert tuple(check.execute("SELECT id, conv, device, start FROM stars").fetchone()) == ("f1", "c1", None, None)
            assert [tuple(r) for r in check.execute("SELECT name, n FROM enrolled")] == [("Example", 2)]
            assert [r[0] for r in check.execute("SELECT name FROM voiceprint_vault")] == ["Example"]
            assert check.execute("PRAGMA integrity_check").fetchone()[0] == "ok"


def test_owner_backfill_sql_error_does_not_consume_first_open(tmp_path):
    tenant.enter(tenant.Tenant("owner", "", tmp_path, tmp_path))
    np.savez(tmp_path / "owner-redimnet2.npz", sample=np.array([1., 0.]))
    c = db.conn()
    fail_on_insert(c, "voiceprint_vault")
    assert not c.execute("SELECT 1 FROM sqlite_master WHERE name = 'voiceprint_vault'").fetchone()
    db.init()
    db.init()
    assert c.execute("SELECT count(*) FROM voiceprint_vault WHERE role = 'owner'").fetchone()[0] == 1


def test_failed_open_never_caches_an_unconfigured_connection(tmp_path):
    t = tenant.enter(tenant.Tenant("broken", "", tmp_path, tmp_path))
    t.db.write_bytes(b"not a SQLite database")
    for _ in range(2):
        with pytest.raises(sqlite3.DatabaseError):
            db.conn()
        assert t.db not in db._local.c
        assert t.db not in db._local.c_meta


def test_nested_rollback_restores_durability_and_tenant_isolation(tmp_path):
    a = db.open_db(tmp_path / "a.db")
    b = db.open_db(tmp_path / "b.db")
    tenant.call(a, db.put_kv, "label", "a")
    tenant.call(b, db.put_kv, "label", "b")
    with pytest.raises(RuntimeError, match="abort"):
        with db.tx(durable=True) as outer:
            assert outer.execute("PRAGMA synchronous").fetchone()[0] == 2
            with db.tx() as inner:
                assert outer is inner
                db.put_kv("label", "uncommitted")
            assert tenant.call(a, db.kv, "label") == "a"
            assert db.conn() is outer

            def read_pair():
                try:
                    assert tenant.call(a, db.conn) is not tenant.call(b, db.conn)
                    assert tenant.call(b, db.conn) is not outer
                    return [tenant.call(t, db.kv, "label") for t in (b, a, b)]
                finally:
                    db.close_thread()

            with ThreadPoolExecutor(max_workers=1) as pool:
                assert pool.submit(read_pair).result(timeout=5) == ["b", "a", "b"]
            raise RuntimeError("abort")
    assert not db.conn().in_transaction
    assert db.conn().execute("PRAGMA synchronous").fetchone()[0] == 1
    assert db.kv("label") == "b"
    with db.tx():
        db.put_kv("label", "committed")
    with closing(db.read_only(b.db)) as check:
        assert check.execute("SELECT lower_contains(value, 'committed') FROM kv WHERE key='label'").fetchone()[0]
        with pytest.raises(sqlite3.OperationalError, match="readonly"):
            check.execute("UPDATE kv SET value = 'changed'")


def test_readonly_tool_transaction_does_not_open_writer(tmp_path, monkeypatch):
    t = db.open_db(tmp_path / "check.db")
    db.put_kv("evidence", "kept")
    with closing(db.read_only(t.db)) as ro:
        with monkeypatch.context() as m:
            m.setattr(db, "conn", lambda: ro)
            with pytest.raises(sqlite3.OperationalError, match="readonly"):
                with db.tx() as c:
                    db.put_kv("evidence", "changed", c)
    assert db.kv("evidence") == "kept"
