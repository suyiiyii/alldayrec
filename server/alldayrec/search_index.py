"""SQLite FTS5 inverted index for L2 sentences and L1 summaries.

Zero external dependencies: NFKC + lowercase pre-tokenization splits CJK runs into overlapping bigrams
(single CJK chars kept as unigrams) and ASCII/Latin/digit words into whole tokens (hyphen/underscore
compounds emit both split parts and the joined form).

On SQLite >= 3.43, uses contentless tables with contentless_delete=1 (~29 MiB per 410k sentences);
on older SQLite (< 3.43), degrades automatically to standard content-storing FTS5 tables.
Synchronization happens explicitly inside db.tx() transactions — no SQLite triggers.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import logging
import re
import sqlite3
import unicodedata
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable

import anyio
import anyio.to_thread

from alldayrec import local_terms, threads

log = logging.getLogger("live")

FTS_VERSION = 1
FTS_META_VERSION = 1
MODE_CONTENTLESS = "contentless_delete"
MODE_CONTENT = "content"
BACKFILL_BATCH = 10_000
CANDIDATE_LIMIT = 300
SUMMARY_WEIGHTS = (4.0, 2.0, 2.0, 1.5, 1.5, 1.5)  # title, summary, tags, topics, todos, decisions
TIME_DECAY_BOOST = 0.35
TIME_DECAY_HALF_DAYS = 30.0

_CJK_CLASS = r"\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff"
_WORD_CHAR = r"0-9a-z\u00c0-\u024f\u1e00-\u1eff"
_TOKEN_RE = re.compile(rf"([{_CJK_CLASS}]+)|([{_WORD_CHAR}]+(?:[-_]+[{_WORD_CHAR}]+)*)")
_CJK_ONLY_RE = re.compile(rf"[{_CJK_CLASS}]+")
_ALLOWED_QUERY_RE = re.compile(rf"^[{_CJK_CLASS}{_WORD_CHAR}\s\-_]+$")
_SEP_RE = re.compile(r"[-_]+")
_CAMEL_RE = re.compile(r"[A-Z]+(?=[A-Z][a-z]|\d|$)|[A-Z]?[a-z]+|\d+")


def _sqlite_version_info() -> tuple[int, ...]:
    return sqlite3.sqlite_version_info


def supports_contentless_delete() -> bool:
    """SQLite >= 3.43 supports DELETE on content='' FTS5 tables via contentless_delete=1."""
    return _sqlite_version_info() >= (3, 43, 0)


def _existing_fts_mode(c: sqlite3.Connection) -> str | None:
    """Detect existing FTS5 table mode from sqlite_master DDL, or None if tables do not exist yet."""
    rows = c.execute(
        "SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name IN ('sentences_fts', 'summaries_fts')"
    ).fetchall()
    if not rows:
        return None
    for _, sql in rows:
        if sql and ("contentless_delete" in sql or "content=''" in sql):
            return MODE_CONTENTLESS
    return MODE_CONTENT


_FTS_SHADOW_SUFFIXES = ("_data", "_idx", "_docsize", "_config", "_content")


def _drop_shadow_tables(c: sqlite3.Connection, name: str) -> bool:
    """Best-effort drop of all FTS5 shadow tables for `name`. Returns True if any existed and were dropped."""
    existing = {
        r[0]
        for r in c.execute(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE ?",
            (f"{name}_%",),
        ).fetchall()
    }
    dropped = False
    first_err: Exception | None = None
    for suffix in _FTS_SHADOW_SUFFIXES:
        shadow = f"{name}{suffix}"
        if shadow not in existing:
            continue
        try:
            c.execute(f"DROP TABLE IF EXISTS {shadow}")
            dropped = True
        except sqlite3.Error as e:
            if first_err is None:
                first_err = e
    if first_err is not None:
        raise first_err
    return dropped


def _drop_orphan_shadows(c: sqlite3.Connection, name: str) -> bool:
    """If virtual table `name` is absent from sqlite_master, drop any leftover orphan shadow tables."""
    has_vtab = (
        c.execute("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", (name,)).fetchone() is not None
    )
    if has_vtab:
        return False
    return _drop_shadow_tables(c, name)


def _drop_fts_table(c: sqlite3.Connection, name: str) -> None:
    """Drop an FTS5 virtual table, surviving SQLite < 3.43 opening a contentless_delete=1 table.

    SQLite < 3.43 rejects `DROP TABLE` on a virtual table whose DDL contains `contentless_delete=1`
    with OperationalError('unrecognized option: "contentless_delete"'). In that case, requires
    autocommit (never silently commits an outer transaction), removes only the virtual table's
    rootpage=0 header from sqlite_master via PRAGMA writable_schema (then RESET to reload schema),
    and best-effort drops all shadow tables with standard DROP TABLE so no B-tree pages are leaked.
    """
    try:
        c.execute(f"DROP TABLE IF EXISTS {name}")
        _drop_orphan_shadows(c, name)
        return
    except sqlite3.OperationalError as e:
        if "unrecognized option" not in str(e).lower():
            raise
    if c.in_transaction:
        raise RuntimeError(
            f"cannot rebuild incompatible FTS5 table {name!r} inside an open transaction; "
            "call ensure_schema() in autocommit mode"
        )
    c.execute("PRAGMA writable_schema = ON")
    try:
        c.execute("DELETE FROM sqlite_master WHERE type = 'table' AND name = ?", (name,))
    finally:
        c.execute("PRAGMA writable_schema = RESET")
    _drop_shadow_tables(c, name)


def iso_to_jd(iso_str: str | None) -> float | None:
    """Convert an ISO-8601 timestamp string to Julian day matching SQLite's julianday()."""
    if not iso_str:
        return None
    try:
        parsed = dt.datetime.fromisoformat(iso_str)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.timestamp() / 86400.0 + 2440587.5


def _create_fts_tables(c: sqlite3.Connection, mode: str) -> bool:
    """Create FTS5 virtual tables and meta table, cleaning any orphan shadow tables first.

    Returns True if orphan shadow tables from an interrupted drop/rebuild were cleaned up.
    """
    cleaned = _drop_orphan_shadows(c, "sentences_fts")
    cleaned = _drop_orphan_shadows(c, "summaries_fts") or cleaned
    opts = "content='', contentless_delete=1, " if mode == MODE_CONTENTLESS else ""
    c.execute(
        f"CREATE VIRTUAL TABLE IF NOT EXISTS sentences_fts USING fts5("
        f"tok, {opts}tokenize='unicode61 remove_diacritics 2')"
    )
    c.execute("CREATE TABLE IF NOT EXISTS sentences_fts_meta (rowid INTEGER PRIMARY KEY, jd REAL)")
    c.execute(
        f"CREATE VIRTUAL TABLE IF NOT EXISTS summaries_fts USING fts5("
        f"title, summary, tags, topics, todos, decisions, "
        f"{opts}tokenize='unicode61 remove_diacritics 2')"
    )
    return cleaned


def ensure_schema(c: sqlite3.Connection) -> None:
    """Create or reconcile FTS5 virtual tables across SQLite versions and supporting indexes.

    Records the active table mode in kv['fts_mode']. If a DB created with contentless_delete=1
    is opened on SQLite < 3.43, drops and rebuilds the FTS tables in content-storing mode and
    resets backfill state so legacy instr serves queries until re-backfill completes.
    In the reverse direction (content-storing DB opened on SQLite >= 3.43), keeps the existing
    tables working and logs an informational notice.
    Must be called in autocommit mode when a downgrade rebuild may occur.
    """
    want_mode = MODE_CONTENTLESS if supports_contentless_delete() else MODE_CONTENT
    existing = _existing_fts_mode(c)
    meta_existed = (
        c.execute("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sentences_fts_meta'").fetchone()
        is not None
    )
    r_mode = c.execute("SELECT value FROM kv WHERE key = 'fts_mode'").fetchone()
    recorded = None
    if r_mode is not None:
        try:
            recorded = json.loads(r_mode[0])
        except (TypeError, ValueError):
            recorded = None

    effective = existing or recorded
    if effective == MODE_CONTENTLESS and want_mode == MODE_CONTENT:
        log.warning(
            "fts5 downgrade detected: rebuilding contentless tables for SQLite %s",
            ".".join(str(x) for x in _sqlite_version_info()),
        )
        _drop_fts_table(c, "sentences_fts")
        _drop_fts_table(c, "summaries_fts")
        c.execute("DROP TABLE IF EXISTS sentences_fts_meta")
        c.execute("DELETE FROM kv WHERE key IN ('fts_version', 'fts_backfill_rowid', 'fts_mode', 'fts_meta_version')")
        meta_existed = False
        active_mode = MODE_CONTENT
    elif existing == MODE_CONTENT and want_mode == MODE_CONTENTLESS:
        log.info(
            "fts5 tables use content-storing mode on SQLite %s; keeping existing tables "
            "(run `python -m alldayrec.search_index backfill --force` to compact)",
            ".".join(str(x) for x in _sqlite_version_info()),
        )
        active_mode = MODE_CONTENT
    else:
        active_mode = want_mode

    cleaned_orphans = _create_fts_tables(c, active_mode)
    if cleaned_orphans:
        log.warning("fts5 orphan shadow tables cleaned during recovery; resetting backfill state")
        c.execute("DELETE FROM kv WHERE key IN ('fts_version', 'fts_backfill_rowid', 'fts_meta_version')")
    c.execute("INSERT OR REPLACE INTO kv VALUES ('fts_mode', ?)", (json.dumps(active_mode),))
    c.execute("CREATE INDEX IF NOT EXISTS sentences_source_start ON sentences(source, start)")

    # Reconcile sentences_fts_meta regardless of is_ready(): covers upgrades from pre-meta DBs
    # that were already ready, partially backfilled, or had partial/dropped meta rows.
    r_meta = c.execute("SELECT value FROM kv WHERE key = 'fts_meta_version'").fetchone()
    meta_ver = None
    if r_meta is not None:
        try:
            meta_ver = json.loads(r_meta[0])
        except (TypeError, ValueError):
            meta_ver = None
    if not meta_existed or meta_ver != FTS_META_VERSION:
        c.execute(
            "INSERT OR IGNORE INTO sentences_fts_meta(rowid, jd)"
            " SELECT s.rowid, julianday(s.start) FROM sentences s"
            " WHERE s.text IS NOT NULL"
            "   AND NOT EXISTS (SELECT 1 FROM sentences_fts_meta m WHERE m.rowid = s.rowid)"
        )
        c.execute("INSERT OR REPLACE INTO kv VALUES ('fts_meta_version', ?)", (json.dumps(FTS_META_VERSION),))

    r = c.execute("SELECT value FROM kv WHERE key = 'fts_version'").fetchone()
    if r is None:
        has_rows = (
            c.execute("SELECT 1 FROM sentences LIMIT 1").fetchone() is not None
            or c.execute("SELECT 1 FROM summaries LIMIT 1").fetchone() is not None
        )
        if not has_rows:
            c.execute("INSERT OR REPLACE INTO kv VALUES ('fts_backfill_rowid', '0')")
            c.execute("INSERT OR REPLACE INTO kv VALUES ('fts_version', ?)", (json.dumps(FTS_VERSION),))


def is_ready(c: sqlite3.Connection) -> bool:
    """True once FTS5 backfill has completed for FTS_VERSION."""
    r = c.execute("SELECT value FROM kv WHERE key = 'fts_version'").fetchone()
    if r is None:
        return False
    try:
        return json.loads(r[0]) == FTS_VERSION
    except (TypeError, ValueError):
        return False


def tokenize_list(text: str | None) -> list[str]:
    """NFKC + lowercase -> CJK overlapping bigrams (1-char kept) + ASCII/Latin/digit words."""
    if not text:
        return []
    norm = unicodedata.normalize("NFKC", text).lower()
    out: list[str] = []
    for m in _TOKEN_RE.finditer(norm):
        cjk, word = m.group(1), m.group(2)
        if cjk:
            n = len(cjk)
            if n == 1:
                out.append(cjk)
            else:
                out.extend(cjk[i : i + 2] for i in range(n - 1))
        else:
            if "-" in word or "_" in word:
                parts = [p for p in _SEP_RE.split(word) if p]
                if len(parts) > 1:
                    out.extend(parts)
                    out.append("".join(parts))
                elif parts:
                    out.append(parts[0])
            else:
                out.append(word)
    return out


def tokenize(text: str | None) -> str:
    return " ".join(tokenize_list(text))


def _collect_strings(items, fields: tuple[str, ...]) -> str:
    parts: list[str] = []
    if not isinstance(items, list):
        return ""
    for item in items:
        if isinstance(item, str):
            parts.append(item)
        elif isinstance(item, dict):
            for k in fields:
                v = item.get(k)
                if isinstance(v, str) and v:
                    parts.append(v)
                elif isinstance(v, list):
                    parts.extend(x for x in v if isinstance(x, str) and x)
    return " ".join(parts)


def summary_plain_parts(s: dict) -> tuple[str, str, str, str, str, str]:
    """Raw searchable strings (title, summary, tags, topics, todos, decisions) for a summary dict."""
    title = s.get("title") if isinstance(s.get("title"), str) else ""
    body = s.get("summary") if isinstance(s.get("summary"), str) else ""
    tags = " ".join(x for x in (s.get("tags") or []) if isinstance(x, str))
    topics = _collect_strings(s.get("topics"), ("title", "points"))
    todos = _collect_strings(s.get("todos"), ("text", "quote", "owner", "to"))
    decisions = _collect_strings(s.get("decisions"), ("text", "quote"))
    return title, body, tags, topics, todos, decisions


def summary_fields(s: dict) -> tuple[str, str, str, str, str, str]:
    """Pre-tokenized (title, summary, tags, topics, todos, decisions) for summaries_fts."""
    return tuple(tokenize(part) for part in summary_plain_parts(s))  # type: ignore[return-value]


def index_sentences(c: sqlite3.Connection, rows: Iterable[tuple]) -> None:
    """Insert tokenized sentence rows into sentences_fts and sentences_fts_meta inside caller's tx."""
    fts_batch = []
    meta_batch = []
    for row in rows:
        if len(row) == 3:
            rid, text, start_iso = row
        else:
            rid, text = row
            start_iso = None
        tok = tokenize(text)
        if tok:
            fts_batch.append((rid, tok))
            meta_batch.append((rid, iso_to_jd(start_iso)))
    if fts_batch:
        c.executemany("INSERT OR REPLACE INTO sentences_fts(rowid, tok) VALUES (?, ?)", fts_batch)
        c.executemany("INSERT OR REPLACE INTO sentences_fts_meta(rowid, jd) VALUES (?, ?)", meta_batch)


def delete_sentences(c: sqlite3.Connection, rowids: Iterable[int]) -> None:
    """Delete sentence rowids from sentences_fts and sentences_fts_meta inside caller's tx."""
    rids = [(rid,) for rid in rowids]
    if rids:
        c.executemany("DELETE FROM sentences_fts WHERE rowid = ?", rids)
        c.executemany("DELETE FROM sentences_fts_meta WHERE rowid = ?", rids)


def index_summary(c: sqlite3.Connection, rowid: int, s: dict) -> None:
    """Insert tokenized summary columns into summaries_fts inside the caller's transaction."""
    cols = summary_fields(s)
    if any(cols):
        c.execute(
            "INSERT OR REPLACE INTO summaries_fts(rowid, title, summary, tags, topics, todos, decisions) "
            "VALUES (?, ?, ?, ?, ?, ?, ?)",
            (rowid, *cols),
        )


def delete_summary_rowid(c: sqlite3.Connection, rowid: int) -> None:
    """Delete one summary rowid from summaries_fts inside the caller's transaction."""
    c.execute("DELETE FROM summaries_fts WHERE rowid = ?", (rowid,))


def _fts_quote(tokens: list[str], *, prefix: bool = False) -> str:
    if not tokens:
        return ""
    if len(tokens) == 1 and prefix:
        return f'"{tokens[0]}"*'
    return '"' + " ".join(tokens) + '"'


def _cjk_partitions(word: str) -> list[str]:
    """All FTS5 phrases for possible hyphen/space splits of a short CJK local term."""
    n = len(word)
    phrases: list[str] = []
    seen: set[str] = set()
    if 2 <= n <= 5:
        for mask in range(1 << (n - 1)):
            parts: list[str] = []
            start = 0
            for i in range(n - 1):
                if mask & (1 << i):
                    parts.append(word[start : i + 1])
                    start = i + 1
            parts.append(word[start:])
            toks = tokenize_list(" ".join(parts))
            expr = _fts_quote(toks)
            if expr and expr not in seen:
                seen.add(expr)
                phrases.append(expr)
    else:
        for variant in (word, " ".join(word)):
            expr = _fts_quote(tokenize_list(variant))
            if expr and expr not in seen:
                seen.add(expr)
                phrases.append(expr)
    return phrases


def _active_local_terms(c: sqlite3.Connection, ignored: list[str] | set[str]) -> dict[str, str]:
    """Active PR #512 local terms for the current tenant: {lower_key: canonical_spelling}."""
    if not local_terms.enabled():
        return {}
    ign = {x.lower() for x in ignored}
    fixed = local_terms.seeds()
    found = local_terms.counts(c)
    active = {k: v for k, v in fixed.items() if k not in ign}
    for w in local_terms.TRUSTED:
        k = w.lower()
        if k not in ign and k not in active and found.get(k, 0) >= 3:
            active[k] = w
    return active


def _expand_local_term(canon: str, raw_seg: str, *, allow_prefix: bool) -> list[str]:
    """Compile a PR #512 local term into FTS5 OR variants."""
    phrases: list[str] = []
    seen: set[str] = set()

    def add(expr: str) -> None:
        if expr and expr not in seen:
            seen.add(expr)
            phrases.append(expr)

    if _CJK_ONLY_RE.fullmatch(canon):
        for expr in _cjk_partitions(canon):
            add(expr)
        return phrases

    k = local_terms.key(canon)
    if allow_prefix and k.isascii() and len(k) >= 3:
        add(f'"{k}"*')
    else:
        add(f'"{k}"')

    # CamelCase splits (e.g. AllDayRec -> all day rec, GitHub -> git hub, WiFi -> wi fi)
    camel = [p.lower() for p in _CAMEL_RE.findall(canon)]
    if 2 <= len(camel) <= 4:
        m = len(camel)
        for mask in range(1 << (m - 1)):
            merged: list[str] = []
            cur = camel[0]
            for i in range(m - 1):
                if mask & (1 << i):
                    merged.append(cur)
                    cur = camel[i + 1]
                else:
                    cur += camel[i + 1]
            merged.append(cur)
            if len(merged) > 1:
                add(_fts_quote(merged))

    # Short acronyms / terms may be spaced letter-by-letter (e.g. "U S B")
    if 2 <= len(k) <= 5 and k.isascii():
        add(_fts_quote(list(k)))

    # If the user typed a hyphenated/spaced spelling (e.g. "all-day-rec"), include its split form too
    user_parts = [p for p in re.split(r"[\s\-_]+", unicodedata.normalize("NFKC", raw_seg).lower()) if p]
    if len(user_parts) > 1:
        add(_fts_quote(user_parts))
        add(_fts_quote([*user_parts, "".join(user_parts)]))
    return phrases


@dataclass(frozen=True)
class CompiledQuery:
    raw: str
    mode: str  # "empty" | "fts" | "instr"
    fts_strict: str = ""
    fts_relaxed: str = ""
    instr_terms: tuple[str, ...] = ()
    exact_literal: str = ""
    local_patterns: tuple[str, ...] = ()
    highlight_terms: tuple[str, ...] = ()
    fuzzy_cjk_terms: tuple[str, ...] = ()


def compile_query(
    c: sqlite3.Connection,
    q: str,
    *,
    local: bool = False,
    exact: bool = False,
    prefix: bool = True,
    ignored_local: list[str] | None = None,
) -> CompiledQuery:
    """Compile a user query into FTS5 strict/relaxed MATCH expressions or instr fallback."""
    stripped = (q or "").strip()
    if not stripped:
        return CompiledQuery(raw=q or "", mode="empty")

    if exact:
        return CompiledQuery(raw=q, mode="instr", exact_literal=stripped, highlight_terms=(stripped,))

    # Quoted literal phrase ("蓝牙 断连") -> contiguous substring fallback
    if len(stripped) >= 3 and stripped[0] == '"' and stripped[-1] == '"':
        inner = stripped[1:-1].strip()
        if inner:
            return CompiledQuery(raw=q, mode="instr", exact_literal=inner, highlight_terms=(inner,))

    norm = unicodedata.normalize("NFKC", stripped).lower()

    # Pure symbols or technical punctuation (C++, 3.14, @user, /api) -> literal instr fallback
    if not _ALLOWED_QUERY_RE.match(norm):
        return CompiledQuery(raw=q, mode="instr", exact_literal=stripped, highlight_terms=(stripped,))

    # Single CJK character -> instr fallback (bigrams don't index inner single chars)
    if len(norm) == 1 and _CJK_ONLY_RE.fullmatch(norm):
        return CompiledQuery(raw=q, mode="instr", exact_literal=norm, highlight_terms=(norm,))

    active_local: dict[str, str] = {}
    if local and local_terms.enabled():
        if ignored_local is None:
            r = c.execute("SELECT value FROM kv WHERE key = 'ignored_local_terms'").fetchone()
            ignored_local = json.loads(r[0]) if r else []
        active_local = _active_local_terms(c, ignored_local)

    # Whole-query local_terms match (handles "all-day-rec", "all day rec", "U S B", "录-音-笔", "AllDayRec")
    whole_key = local_terms.key(norm)
    if active_local and whole_key in active_local:
        canon = active_local[whole_key]
        is_plain_ascii = norm.isascii() and "-" not in norm and "_" not in norm and " " not in norm
        variants = _expand_local_term(canon, norm, allow_prefix=prefix and is_plain_ascii)
        expr = f"({' OR '.join(variants)})" if len(variants) > 1 else variants[0]
        rx = local_terms.pattern(whole_key)
        hl = (norm,) if is_plain_ascii else ()
        return CompiledQuery(
            raw=q,
            mode="fts",
            fts_strict=expr,
            fts_relaxed="",
            local_patterns=(rx,),
            highlight_terms=hl,
        )

    strict_exprs: list[str] = []
    relaxed_exprs: list[str] = []
    has_relaxed = False
    instr_terms: list[str] = []
    local_patterns: list[str] = []
    highlight_terms: list[str] = []
    fuzzy_cjk_terms: list[str] = []

    for part in norm.split():
        for m in _TOKEN_RE.finditer(part):
            cjk, word = m.group(1), m.group(2)
            if cjk:
                if len(cjk) == 1:
                    instr_terms.append(cjk)
                    highlight_terms.append(cjk)
                    continue
                highlight_terms.append(cjk)
                if active_local and cjk in active_local:
                    variants = _expand_local_term(active_local[cjk], cjk, allow_prefix=False)
                    expr = f"({' OR '.join(variants)})" if len(variants) > 1 else variants[0]
                    strict_exprs.append(expr)
                    relaxed_exprs.append(expr)
                    local_patterns.append(local_terms.pattern(cjk))
                else:
                    bigrams = [cjk[i : i + 2] for i in range(len(cjk) - 1)]
                    phrase = _fts_quote(bigrams)
                    strict_exprs.append(phrase)
                    if len(cjk) >= 3:
                        has_relaxed = True
                        fuzzy_cjk_terms.append(cjk)
                        relaxed_exprs.append("(" + " OR ".join(f'"{b}"' for b in bigrams) + ")")
                    else:
                        relaxed_exprs.append(phrase)
            else:
                highlight_terms.append(word)
                wkey = local_terms.key(word)
                has_sep = "-" in word or "_" in word
                if active_local and wkey in active_local:
                    allow_pre = prefix and (not has_sep) and word.isascii() and len(word) >= 3
                    variants = _expand_local_term(active_local[wkey], word, allow_prefix=allow_pre)
                    expr = f"({' OR '.join(variants)})" if len(variants) > 1 else variants[0]
                    strict_exprs.append(expr)
                    relaxed_exprs.append(expr)
                    local_patterns.append(local_terms.pattern(wkey))
                elif has_sep:
                    parts = [p for p in _SEP_RE.split(word) if p]
                    if len(parts) > 1:
                        expr = _fts_quote([*parts, "".join(parts)])
                    elif parts:
                        expr = f'"{parts[0]}"'
                    else:
                        continue
                    strict_exprs.append(expr)
                    relaxed_exprs.append(expr)
                else:
                    if prefix and word.isascii() and len(word) >= 3:
                        expr = f'"{word}"*'
                    else:
                        expr = f'"{word}"'
                    strict_exprs.append(expr)
                    relaxed_exprs.append(expr)

    if not strict_exprs:
        if instr_terms:
            return CompiledQuery(
                raw=q,
                mode="instr",
                instr_terms=tuple(instr_terms),
                highlight_terms=tuple(highlight_terms),
            )
        return CompiledQuery(raw=q, mode="instr", exact_literal=stripped, highlight_terms=(stripped,))

    return CompiledQuery(
        raw=q,
        mode="fts",
        fts_strict=" AND ".join(strict_exprs),
        fts_relaxed=" AND ".join(relaxed_exprs) if has_relaxed else "",
        instr_terms=tuple(instr_terms),
        local_patterns=tuple(local_patterns),
        highlight_terms=tuple(highlight_terms),
        fuzzy_cjk_terms=tuple(fuzzy_cjk_terms),
    )


def _merge_spans(spans: list[tuple[int, int]], limit_len: int) -> list[list[int]]:
    cleaned = [(max(0, a), min(limit_len, b)) for a, b in spans if a < b and a < limit_len and b > 0]
    if not cleaned:
        return []
    cleaned.sort()
    merged: list[list[int]] = [[cleaned[0][0], cleaned[0][1]]]
    for a, b in cleaned[1:]:
        if a <= merged[-1][1]:
            if b > merged[-1][1]:
                merged[-1][1] = b
        else:
            merged.append([a, b])
    return merged


def _norm_with_map(text: str) -> tuple[str, list[int], list[int]]:
    """NFKC + lowercase with per-character [start, end) index maps back into the original string.

    Handles both NFKC expansions (e.g. ligature 'ﬁ' -> 'fi') and casefold/lower length changes
    (e.g. 'İ' -> 'i\\u0307') without shifting subsequent highlight offsets.
    """
    chars: list[str] = []
    starts: list[int] = []
    ends: list[int] = []
    for idx, ch in enumerate(text):
        piece = unicodedata.normalize("NFKC", ch).lower()
        for out_ch in piece:
            chars.append(out_ch)
            starts.append(idx)
            ends.append(idx + 1)
    return "".join(chars), starts, ends


def highlight_spans(text: str, compiled: CompiledQuery, *, fuzzy: bool = False) -> list[list[int]]:
    """Compute application-layer [start, end] highlight ranges in text (never uses FTS5 snippet())."""
    if not text or compiled.mode == "empty":
        return []
    spans: list[tuple[int, int]] = []
    hay_lower, starts, ends = _norm_with_map(text)
    if not hay_lower:
        return []

    def add_norm_span(a: int, b: int) -> None:
        if 0 <= a < b <= len(hay_lower):
            spans.append((starts[a], ends[b - 1]))

    if compiled.mode == "instr":
        needles = [compiled.exact_literal] if compiled.exact_literal else list(compiled.instr_terms)
        for needle in needles:
            nl = unicodedata.normalize("NFKC", needle).lower()
            if not nl:
                continue
            pos = 0
            while (idx := hay_lower.find(nl, pos)) != -1:
                add_norm_span(idx, idx + len(nl))
                pos = idx + len(nl)
        return _merge_spans(spans, len(text))

    for rx in compiled.local_patterns:
        for m in re.finditer(rx, hay_lower, re.I | re.ASCII):
            add_norm_span(m.start(), m.end())

    for term in compiled.highlight_terms:
        if not term:
            continue
        if _CJK_ONLY_RE.fullmatch(term):
            # Exact occurrence first
            found_exact = False
            pos = 0
            while (idx := hay_lower.find(term, pos)) != -1:
                add_norm_span(idx, idx + len(term))
                pos = idx + len(term)
                found_exact = True
            if fuzzy and not found_exact and len(term) >= 3:
                for i in range(len(term) - 1):
                    bg = term[i : i + 2]
                    pos = 0
                    while (idx := hay_lower.find(bg, pos)) != -1:
                        add_norm_span(idx, idx + 2)
                        pos = idx + 2
        else:
            # ASCII/Latin word: match token (prefix for ASCII >= 3) and hyphen/underscore joined variants
            if "-" in term or "_" in term:
                parts = [re.escape(p) for p in _SEP_RE.split(term) if p]
                pat = r"(?<![a-z0-9])" + r"[-_\s]*".join(parts) + r"(?![a-z0-9])"
            elif term.isascii() and len(term) >= 3:
                # Match either direct prefix or hyphen/underscore-split form (e.g. "usbc" in "USB-C")
                pat = r"(?<![a-z0-9])" + re.escape(term)
            else:
                pat = r"(?<![a-z0-9])" + re.escape(term) + r"(?![a-z0-9])"
            for m in re.finditer(pat, hay_lower, re.I):
                add_norm_span(m.start(), m.end())
            # Also highlight hyphenated/underscored compound when user searched joined form (e.g. "usbc" -> "USB-C")
            if term.isascii() and "-" not in term and "_" not in term and len(term) >= 2:
                sep_pat = r"(?<![a-z0-9])" + r"[-_]*".join(re.escape(ch) for ch in term) + r"(?![a-z0-9])"
                for m in re.finditer(sep_pat, hay_lower, re.I):
                    if "-" in m.group(0) or "_" in m.group(0):
                        add_norm_span(m.start(), m.end())

    return _merge_spans(spans, len(text))


def rebuild_summaries(c: sqlite3.Connection) -> int:
    """Rebuild summaries_fts cleanly from all rows in summaries."""
    c.execute("DELETE FROM summaries_fts")
    count = 0
    batch: list[tuple[int, str, str, str, str, str, str]] = []
    for rowid, body in c.execute("SELECT rowid, body FROM summaries").fetchall():
        try:
            s = json.loads(body)
        except (TypeError, ValueError):
            continue
        if not isinstance(s, dict):
            continue
        cols = summary_fields(s)
        if any(cols):
            batch.append((rowid, *cols))
        count += 1
    if batch:
        c.executemany(
            "INSERT INTO summaries_fts(rowid, title, summary, tags, topics, todos, decisions) "
            "VALUES (?, ?, ?, ?, ?, ?, ?)",
            batch,
        )
    c.execute("INSERT INTO summaries_fts(summaries_fts) VALUES ('optimize')")
    return count


def backfill_step(c: sqlite3.Connection | None = None, batch_size: int = BACKFILL_BATCH) -> tuple[int, bool]:
    """Advance resumable FTS5 backfill by up to batch_size sentences. Returns (indexed_count, done)."""
    from alldayrec import db

    def _run(t: sqlite3.Connection) -> tuple[int, bool]:
        if is_ready(t):
            return 0, True
        r = t.execute("SELECT value FROM kv WHERE key = 'fts_backfill_rowid'").fetchone()
        last_rid = json.loads(r[0]) if r else 0
        rows = t.execute(
            "SELECT rowid, text, julianday(start) FROM sentences WHERE rowid > ? ORDER BY rowid LIMIT ?",
            (last_rid, batch_size),
        ).fetchall()
        if rows:
            max_rid = rows[-1][0]
            # INSERT OR REPLACE is idempotent against interrupted runs or live writes without extra DELETEs
            fts_batch = []
            meta_batch = []
            for r in rows:
                tok = tokenize(r[1])
                if tok:
                    fts_batch.append((r[0], tok))
                    meta_batch.append((r[0], r[2]))
            if fts_batch:
                t.executemany("INSERT OR REPLACE INTO sentences_fts(rowid, tok) VALUES (?, ?)", fts_batch)
                t.executemany("INSERT OR REPLACE INTO sentences_fts_meta(rowid, jd) VALUES (?, ?)", meta_batch)
            t.execute("INSERT OR REPLACE INTO kv VALUES ('fts_backfill_rowid', ?)", (json.dumps(max_rid),))
        if len(rows) < batch_size:
            rebuild_summaries(t)
            t.execute("INSERT INTO sentences_fts(sentences_fts) VALUES ('optimize')")
            t.execute("INSERT OR REPLACE INTO kv VALUES ('fts_version', ?)", (json.dumps(FTS_VERSION),))
            return len(rows), True
        return len(rows), False

    if c is not None:
        if not c.in_transaction:
            ensure_schema(c)
        return _run(c)
    ensure_schema(db.conn())
    with db.tx() as t:
        return _run(t)


def backfill_all(c: sqlite3.Connection | None = None, batch_size: int = BACKFILL_BATCH) -> int:
    """Run resumable backfill to completion. Returns total sentences processed."""
    total = 0
    while True:
        n, done = backfill_step(c, batch_size=batch_size)
        total += n
        if done:
            return total


async def backfill_loop() -> None:
    """Background per-tenant task: incrementally backfill FTS5 in 10k batches, then exit cleanly."""
    from alldayrec import db

    total = 0
    while True:
        try:
            n, done = await anyio.to_thread.run_sync(backfill_step, None, BACKFILL_BATCH, limiter=threads.DB)
            total += n
            if done:
                if total:
                    log.info("fts5 backfill complete: %d sentences indexed", total)
                return
            await anyio.sleep(0.05)
        except anyio.get_cancelled_exc_class():
            raise
        except Exception as e:
            log.warning("fts5 backfill step failed: %r; retrying in 10s", e)
            await anyio.sleep(10)


def main(argv: list[str] | None = None) -> int:
    """CLI: python -m alldayrec.search_index (backfill | rebuild-summaries) --db PATH."""
    from alldayrec import db, tenant

    ap = argparse.ArgumentParser(prog="python -m alldayrec.search_index")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_bf = sub.add_parser("backfill", help="Resumable FTS5 backfill of sentences_fts and summaries_fts")
    p_bf.add_argument("--db", type=Path, help="Path to live.db (default: first tenant)")
    p_bf.add_argument("--batch-size", type=int, default=BACKFILL_BATCH)
    p_bf.add_argument("--force", action="store_true", help="Reset progress and rebuild from scratch")

    p_rs = sub.add_parser("rebuild-summaries", help="Rebuild summaries_fts from summaries table")
    p_rs.add_argument("--db", type=Path, help="Path to live.db (default: first tenant)")

    args = ap.parse_args(argv)
    db_path = args.db
    if db_path is None:
        tenants = tenant.load()
        db_path = tenants[0].db
    db.open_db(db_path)

    if args.cmd == "backfill":
        if args.force:
            c = db.conn()
            _drop_fts_table(c, "sentences_fts")
            _drop_fts_table(c, "summaries_fts")
            c.execute("DROP TABLE IF EXISTS sentences_fts_meta")
            c.execute("DELETE FROM kv WHERE key IN ('fts_version', 'fts_backfill_rowid', 'fts_mode', 'fts_meta_version')")
            ensure_schema(c)
        n = backfill_all(batch_size=args.batch_size)
        print(f"backfill complete: {n} sentences indexed")
        return 0

    if args.cmd == "rebuild-summaries":
        ensure_schema(db.conn())
        with db.tx() as t:
            n = rebuild_summaries(t)
        print(f"rebuild-summaries complete: {n} summaries indexed")
        return 0
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
