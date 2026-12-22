"""The server's store: one SQLite file per tenant (tenant.py), the current tenant's. Audio (uploaded pieces, voice
clips) stays on disk; the passes trace stays a jsonl log. One connection per thread and file (the summary and speaker
work runs in threads, shared by the tenants), WAL so reads never wait for a write; every multi-step change is one `tx()`.
"""
import datetime as dt
import hashlib
import json
import logging
import re
import secrets
import sqlite3
import threading
import time
from contextlib import contextmanager
from pathlib import Path

import numpy as np

from alldayrec import local_terms
from alldayrec import search_index
from alldayrec import tenant

SCHEMA = """
CREATE TABLE IF NOT EXISTS mcp_links (
    id TEXT PRIMARY KEY, label TEXT NOT NULL, secret_hash TEXT NOT NULL UNIQUE,
    prefix TEXT NOT NULL, created_at TEXT NOT NULL, last_used_at TEXT,
    can_write INTEGER NOT NULL DEFAULT 0);  -- 1: the link may call mark_todo
CREATE TABLE IF NOT EXISTS sentences (       -- final rows; a finalization pass replaces the ones starting in [from, to)
    id TEXT NOT NULL, start TEXT NOT NULL, end TEXT NOT NULL, speaker TEXT, speaker_confidence REAL, text TEXT,
    source TEXT, engine TEXT, shown_at TEXT, dictation TEXT,  -- dictation: the app dictated into (history rows)
    music INTEGER, late INTEGER NOT NULL DEFAULT 0, late_job INTEGER);  -- late: insert-only rows protected from a live replay
CREATE INDEX IF NOT EXISTS sentences_start ON sentences(start);
CREATE INDEX IF NOT EXISTS sentences_source_start ON sentences(source, start);
CREATE INDEX IF NOT EXISTS sentences_id_source ON sentences(id, source);  -- a row by its id (relabel); id first: on (source, id) a
                                                                          -- pass's DELETE (start range and source) took it and walked the device's history
CREATE TABLE IF NOT EXISTS drafts (          -- the draft layer's rows (only while a page watches); kept after final rows cover their time
    id TEXT NOT NULL, start TEXT NOT NULL, end TEXT NOT NULL, speaker TEXT, speaker_confidence REAL, text TEXT,
    source TEXT, engine TEXT, shown_at TEXT);
CREATE INDEX IF NOT EXISTS drafts_start ON drafts(start);
CREATE TABLE IF NOT EXISTS conversations (
    id TEXT PRIMARY KEY, start TEXT NOT NULL, end TEXT NOT NULL, participants TEXT NOT NULL, speech_s REAL,
    sentences INTEGER NOT NULL, source TEXT, device TEXT);  -- device: its sentences' source
CREATE INDEX IF NOT EXISTS conversations_start ON conversations(start);
CREATE TABLE IF NOT EXISTS summaries (        -- body: the summary as the API returns it
    conversation TEXT PRIMARY KEY, status TEXT NOT NULL, prompt_version INTEGER, body TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS summaries_done_hints ON summaries(conversation)  -- init reads these few (prompt v15-v17), not every body
    WHERE status = 'done' AND json_array_length(body, '$.done_hints') > 0;
CREATE TABLE IF NOT EXISTS voices (           -- one label of one conversation; label and e NULL: no recording, not retried
    conv TEXT NOT NULL, label TEXT, device TEXT, n INTEGER, speech_s REAL, k INTEGER, e BLOB,
    clip TEXT, clip_start TEXT, clip_end TEXT, clip_text TEXT, level REAL,  -- level: dBFS of its sentences (selfvoice.level)
    used TEXT,  -- the sentences e is made of, written while BG_GATE is on (sounds.verified); last: undo inserts rows by position
    UNIQUE (conv, label));
CREATE TABLE IF NOT EXISTS apart (voice TEXT NOT NULL, grp TEXT NOT NULL, PRIMARY KEY (voice, grp));
CREATE TABLE IF NOT EXISTS people (name TEXT PRIMARY KEY, n INTEGER NOT NULL, e BLOB NOT NULL);  -- bank.py: the mean of enrolled
CREATE TABLE IF NOT EXISTS people_samples (   -- bank.fill: a name's voiceprints (e: k x dim) made from enrolled when it
    name TEXT PRIMARY KEY, n INTEGER NOT NULL, e BLOB NOT NULL);  -- had n sentences; people.e stays the mean (code before reads it)
CREATE TABLE IF NOT EXISTS enrolled (          -- bank.py: what taught each people row: a sentence (row: its rowid in sentences,
    name TEXT NOT NULL, conv TEXT, row INTEGER, n INTEGER NOT NULL, e BLOB NOT NULL);  -- n 1, e its voiceprint), or with row
CREATE INDEX IF NOT EXISTS enrolled_name ON enrolled(name);  -- NULL the people row as it was before this table (n its sentences)
CREATE TABLE IF NOT EXISTS aliases (alias TEXT PRIMARY KEY, name TEXT NOT NULL);  -- another way a person is called (A哥 = A)
CREATE TABLE IF NOT EXISTS terms (term TEXT PRIMARY KEY, at TEXT NOT NULL);  -- 热词和术语 the owner keeps (hotwords), at: set
CREATE TABLE IF NOT EXISTS name_hints (conv TEXT PRIMARY KEY, body TEXT NOT NULL);  -- hints.py: what each label was called; suggestions only
CREATE TABLE IF NOT EXISTS profiles (name TEXT PRIMARY KEY, body TEXT NOT NULL);  -- profiles.py: a named person's profile, every line with its sources
CREATE TABLE IF NOT EXISTS pieces (           -- uploaded audio pieces, the ingest queue; size bytes at pos of path (the
    device TEXT NOT NULL, start_ms INTEGER NOT NULL, seconds REAL NOT NULL, path TEXT NOT NULL,  -- hour file, relative
    pos INTEGER, size INTEGER, n INTEGER,                                                       -- to the recordings dir;
    received_ms INTEGER, rms REAL, hum REAL, zero_ms INTEGER, full INTEGER,                     -- n: samples the client wrote;
    env BLOB, samples INTEGER,                                                                  -- received_ms: when it came
    PRIMARY KEY (start_ms, device));                                                            -- (NULL before 10-07);
                                                                                                -- rms..full: audio.health();
                                                                                                -- env: audio.envelope() (colocate.py);
                                                                                                -- samples: what it decoded to
                                                                                                -- (NULL before 11-16)
CREATE INDEX IF NOT EXISTS pieces_device ON pieces(device, start_ms);  -- each device's stream and backlog
CREATE INDEX IF NOT EXISTS pieces_end ON pieces(device, start_ms + seconds * 1000);  -- where its audio ends: backlog, a stream's start, pending
CREATE TABLE IF NOT EXISTS store_objects (    -- STORAGE=s3 (seal.py): each hour file (and import) on its way to an object;
    path TEXT PRIMARY KEY,                          -- path: the local file, s3:path the object; its rows' start_ms
    lo_ms INTEGER NOT NULL, hi_ms INTEGER NOT NULL,  -- in [lo, hi]. state: open (local), sealing, sealed (the object),
    state TEXT NOT NULL, seal_at INTEGER,           -- local (over one PUT: stays on disk); seal_at: when it may be sealed;
    size INTEGER, sha256 TEXT, etag TEXT,           -- sealed: the object's (etag: a merge replaces only that version);
                                                    -- late pieces go to staging/<path w/o ext>.<gen>.<ext>,
    gen INTEGER NOT NULL DEFAULT 0,                 -- late_*: those staged since the last merge (received_ms, bytes);
    late_first INTEGER, late_last INTEGER, late_bytes INTEGER NOT NULL DEFAULT 0,  -- intent: what the upload under way
    intent TEXT);                                   -- makes the object (size, sha256, the rows to move), till it is done
CREATE TABLE IF NOT EXISTS trims (            -- trim.py: an hour file cut down to its pieces near speech. path: the
    path TEXT PRIMARY KEY, copy TEXT NOT NULL,      -- original (s3: an object), its kept rows now in copy; state: writing
    state TEXT NOT NULL, at INTEGER NOT NULL,       -- (copy being made), abandoned (a copy being deleted), trimmed (at:
    device TEXT, size INTEGER, sha256 TEXT,         -- when), purging / purged (original deleted), whole (all kept,
    kept_size INTEGER, kept_sha256 TEXT,            -- nothing written); size, sha256: the original's; kept_*: the copy's;
    pieces INTEGER, kept INTEGER, seconds REAL, kept_seconds REAL,  -- rows: every row of it as it was (zlib'd JSON),
    rows BLOB, purged INTEGER, backup INTEGER);     -- for a restore from the backup; backup: the one purge was told has it
CREATE TABLE IF NOT EXISTS cold_starts (       -- trim.py: pieces whose piece right before was dropped by a trim (a
    device TEXT NOT NULL, start_ms INTEGER NOT NULL, PRIMARY KEY (device, start_ms));  -- recorder's: audio.warmed)
CREATE TABLE IF NOT EXISTS late_spans (
    id INTEGER PRIMARY KEY, device TEXT NOT NULL, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL,
    first_ms INTEGER NOT NULL, last_ms INTEGER NOT NULL, status TEXT NOT NULL DEFAULT 'waiting',
    tries INTEGER NOT NULL DEFAULT 0, note TEXT, next_ms INTEGER NOT NULL DEFAULT 0,
    ready INTEGER NOT NULL DEFAULT 0, done_ms INTEGER, ranges TEXT NOT NULL, seam_ms INTEGER,
    stops INTEGER NOT NULL DEFAULT 0);  -- stops: claims given back by late_store.stopped()
CREATE INDEX IF NOT EXISTS late_spans_queue ON late_spans(status, start_ms);
CREATE INDEX IF NOT EXISTS late_spans_device ON late_spans(device, status);
CREATE TABLE IF NOT EXISTS processed_audio (  -- layer final / late: transcribed; standby: left to another device (colocate.py)
    device TEXT NOT NULL, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, layer TEXT NOT NULL,
    PRIMARY KEY(device, start_ms, end_ms, layer));
CREATE INDEX IF NOT EXISTS processed_audio_range ON processed_audio(device, end_ms);
CREATE TABLE IF NOT EXISTS sounds (            -- sounds.py: a scene model's raw output over one stretch of a device's decoded
    device TEXT NOT NULL, model TEXT NOT NULL,      -- audio (<= 300 s, piece-less time in it only as gaps). model: <name>@<sha256 12>
    start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL,  -- (sound.MODELS); frame i: start_ms + i * hop_ms, window_ms long
    hop_ms INTEGER NOT NULL, window_ms INTEGER NOT NULL, n INTEGER NOT NULL,  -- (to end_ms at most; mn10_as's last up to 12 s)
    db BLOB NOT NULL,                               -- int8 x n: each frame's level, dBFS, as recorded
    top BLOB,                                       -- zlib(n x K x (uint16 class, float16 score)); NULL past the model's keep_days
    minutes BLOB NOT NULL,                          -- zlib: per wall-clock minute (by each frame's middle): minute (unix),
    gaps TEXT NOT NULL,                             -- frames, float16 mean x classes, uint8 frames >= 0.2 x classes. gaps: JSON
    gain_db REAL NOT NULL DEFAULT 0,                -- [[a, b] ms] in the row with no piece (zeros to the model, not covered).
    at INTEGER NOT NULL,                            -- gain_db: the gain its input got before the model (none yet: 0)
    PRIMARY KEY (device, model, start_ms));         -- audio that would not decode has no row (a hole, tried again)
CREATE INDEX IF NOT EXISTS sounds_end ON sounds(device, model, end_ms);
CREATE TABLE IF NOT EXISTS quality (           -- quality.py (QUALITY=1): one window of a device's speech, its first and
    device TEXT NOT NULL, start_ms INTEGER NOT NULL,  -- last sample's time (unix ms), speech_ms of it (the rest of the 9.01 s
    end_ms INTEGER NOT NULL, speech_ms INTEGER NOT NULL,  -- repeated); model: dnsmos-p808@<sha256 12>; p808: its raw MOS;
    model TEXT NOT NULL, p808 REAL NOT NULL,        -- clip: the share of samples at |x| >= 32700, rms_db the level, both as
    clip REAL NOT NULL, rms_db REAL NOT NULL, at INTEGER NOT NULL,  -- recorded (offset undone); at: when scored
    PRIMARY KEY (device, start_ms));
CREATE TABLE IF NOT EXISTS sound_wrong (        -- sound_events.py: the owner's 不对 on a sound event (event) of [start_ms,
    id INTEGER PRIMARY KEY, at TEXT NOT NULL,       -- end_ms) of device (a conversation's tag: conv), as the model (its id,
    device TEXT NOT NULL, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL,  -- sounds.model) said it; at: when. For
    event TEXT NOT NULL, model TEXT NOT NULL, conv TEXT);  -- the gold labels later; a row dropped is the undo
CREATE TABLE IF NOT EXISTS seg_emb (          -- tenant "seg_emb" only: the voiceprint the final layer's diarist took of each
    device TEXT NOT NULL, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL,  -- engine segment (transcript.voices: its
    part INTEGER NOT NULL, engine_speaker TEXT,     -- first 15 s) or part, unix ms; part: of one split_speakers cut (1 on,
                                                    -- each its own even when label() joins them again), 0 whole
    model TEXT NOT NULL, e BLOB NOT NULL,           -- model: <file>@<sha256 12> (infer.MODELS); e: float16 x dim
    gain_db REAL NOT NULL DEFAULT 0,                -- the gain its audio was given before the model (dB; 0: as decoded)
    sentence INTEGER NOT NULL,                      -- its row's rowid in sentences: segments overlap and two rows can
    seg INTEGER NOT NULL,                           -- start in one ms (one id); seg: its engine segment's place in the
    sentence_start TEXT NOT NULL,                   -- piece (0 on); sentence_start: that row's start as it went in.
    PRIMARY KEY (sentence, seg, part));             -- Goes with its sentence (replace_sentences), its audio (trim.py)
-- A voiceprint's sentence: rowid = sentence AND source = device AND start = sentence_start, else none (its own span
-- tells nothing: final_rows can end a row before a segment in it starts).
-- shortcut: sentences has no INTEGER PRIMARY KEY, so a rowid holds only while the file is copied whole (the backup
-- API; docs/how-to/backup.md); a SQL dump or INSERT ... SELECT renumbers it: the rule leaves orphans (trim.py drops
-- them with their audio) and mixes up only two rows of one device starting in one ms. To take a logical import, give
-- sentences an explicit INTEGER PRIMARY KEY in a controlled migration (enrolled.row too)
CREATE INDEX IF NOT EXISTS seg_emb_audio ON seg_emb(device, start_ms);  -- trim.py's delete with the audio
CREATE TABLE IF NOT EXISTS conversation_aliases (old TEXT PRIMARY KEY, new TEXT NOT NULL, labels TEXT NOT NULL DEFAULT '{}');
CREATE TABLE IF NOT EXISTS walls (device TEXT NOT NULL, at TEXT NOT NULL, PRIMARY KEY (device, at));  -- split.py: where a later part starts; late audio never merges across
CREATE TABLE IF NOT EXISTS timelines (conversation TEXT PRIMARY KEY, body TEXT NOT NULL);  -- the live analysis as it stood at the close
CREATE TABLE IF NOT EXISTS feedback (conv TEXT NOT NULL, at TEXT NOT NULL, text TEXT NOT NULL);  -- what the owner says a summary got wrong, read back in batches
CREATE TABLE IF NOT EXISTS todo_marks (       -- 完成 / 不对 on one todo (todo_ids), at: when; a row dropped is the undo
    id TEXT PRIMARY KEY, conv TEXT NOT NULL, mark TEXT NOT NULL CHECK (mark IN ('done', 'wrong')), at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS todo_auto (        -- what todo_auto.py found about a todo (todo_ids) of conv, never deleted:
    todo TEXT NOT NULL, conv TEXT NOT NULL,   -- done / dropped close it on a quote, stale (no quote) as 可能不需要了, hint
    kind TEXT NOT NULL CHECK (kind IN ('done', 'dropped', 'stale', 'hint', 'seen')),  -- only shows, seen: talked about, open
    reason TEXT NOT NULL, src TEXT, sentence TEXT, at_said TEXT, speaker TEXT, quote TEXT,  -- the sentence (its id, start) in src
    model TEXT, at TEXT NOT NULL, undone_at TEXT,  -- at: when judged; the undo keeps the row and its quote closes it no more
    UNIQUE (todo, kind, src, sentence));
CREATE INDEX IF NOT EXISTS todo_auto_todo ON todo_auto(todo);
CREATE TABLE IF NOT EXISTS todo_same (       -- duplicates (todo_auto.py): each todo of a group to its first one; by: the
    id TEXT PRIMARY KEY, head TEXT NOT NULL, model TEXT, at TEXT NOT NULL);  -- model that said so, at: when
CREATE TABLE IF NOT EXISTS stars (id TEXT PRIMARY KEY, conv TEXT, at TEXT NOT NULL,  -- 收藏: a final sentence (id, device, start), when;
    device TEXT, start TEXT);                       -- conv: stars from before 11-16 only (the rest: db.conv_at, as read)
CREATE TABLE IF NOT EXISTS reports (              -- 上报问题 on one row, any state: the owner's note, the row as it read (row: JSON
    id INTEGER PRIMARY KEY, at TEXT NOT NULL,       -- text speaker start end state device engine), the page (live or
    note TEXT NOT NULL, page TEXT NOT NULL,         -- conversation); its conversation: db.conv_at, as read
    sentence TEXT NOT NULL, device TEXT, start TEXT NOT NULL, row TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT);  -- per device: finalized_to:<d>, draft_to:<d>, open_conversation:<d>, end_at:<d>, live:<d>
CREATE TABLE IF NOT EXISTS device_log (       -- what happened to a device, as its phone uploads it. src 'rec': the recorder's
    device TEXT NOT NULL, src TEXT NOT NULL,  -- own event log (firmware lr_log.h), seq that log's, data its record (boot t
    seq INTEGER NOT NULL, at TEXT,            -- code x a b); any other src: an app's events, seq its own. at: when, put on
    data TEXT NOT NULL, PRIMARY KEY (device, src, seq));  -- the clock by the phone; NULL when it could not be
CREATE INDEX IF NOT EXISTS device_log_at ON device_log(device, at);
CREATE INDEX IF NOT EXISTS device_log_app ON device_log(at) WHERE src != 'rec';  -- the apps' events of every device (phone_spans)
CREATE TABLE IF NOT EXISTS device_status (    -- every status a client read from a BLE recorder (battery, card, firmware)
    device TEXT NOT NULL, at TEXT NOT NULL, body TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS device_status_at ON device_status(device, at);
CREATE TABLE IF NOT EXISTS device_gain (      -- gain.py: a device's gain from since_ms (unix ms) on, each column its newest
    device TEXT NOT NULL, since_ms INTEGER NOT NULL,  -- non-NULL value: capture_db, what the device set (reported) or
    capture_db REAL, offset_db REAL,          -- someone wrote down; offset_db, the calibration offset every reader gets
    source TEXT NOT NULL, note TEXT,          -- (none: 0). source: manual (set by hand), reported (by its client)
    PRIMARY KEY (device, since_ms, source));
CREATE TABLE IF NOT EXISTS calls (            -- every ASR and LLM call: how it went and what it took, never what it said.
    at TEXT NOT NULL, kind TEXT NOT NULL,     -- kind: final, draft (ASR); summary, split, hints, profile, recap, resolve, live, ask (LLM)
    engine TEXT NOT NULL, device TEXT,        -- engine: the provider or model; device: whose audio (ASR)
    ms INTEGER NOT NULL, error TEXT,          -- error: NULL when it answered, else its class, code and first words
    audio_s REAL, sent_s REAL,                -- ASR: the window, and what was sent of it (silences squeezed)
    prompt_tokens INTEGER, completion_tokens INTEGER);
CREATE INDEX IF NOT EXISTS calls_at ON calls(at);
CREATE TABLE IF NOT EXISTS balances (at TEXT NOT NULL, provider TEXT NOT NULL, cny REAL NOT NULL);  -- a prepaid account, hourly
-- what the server spent (perf.py), kept perf.KEEP_DAYS. The process's own (stalls, samples): in the first tenant's store
CREATE TABLE IF NOT EXISTS perf_stalls (      -- the event loop held up (monitor.loop_stalls): a row per log line, at its end;
    at TEXT NOT NULL, ms INTEGER NOT NULL,    -- frames: where the loop was; suppressed: the stalls since the last row
    frames TEXT NOT NULL, suppressed INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS perf_stalls_at ON perf_stalls(at);
CREATE TABLE IF NOT EXISTS perf_samples (     -- the process each minute: s since the last row, cpu_s self + children in it;
    at TEXT NOT NULL, s REAL NOT NULL, cpu_s REAL NOT NULL,  -- rss_mb Linux only; hwm_mb: rss high-water mark; lag: the
    rss_mb REAL, hwm_mb REAL, lag_p50_ms REAL, lag_p99_ms REAL, lag_max_ms REAL,  -- event loop's beat late by;
    threads TEXT, queued INTEGER, clients INTEGER);  -- threads: per pool (threads.py) busy on average, most waiting
CREATE INDEX IF NOT EXISTS perf_samples_at ON perf_samples(at);
CREATE TABLE IF NOT EXISTS perf_requests (    -- HTTP requests: one of perf.SLOW_MS or more (n NULL; at its end), and per
    at TEXT NOT NULL, method TEXT NOT NULL,   -- minute, method, route and status all of them (n; ms the slowest, p50,
    route TEXT NOT NULL, status INTEGER NOT NULL, n INTEGER,  -- p95); bytes: of the response bodies
    ms REAL NOT NULL, p50 REAL, p95 REAL, bytes INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS perf_requests_at ON perf_requests(at);
CREATE TABLE IF NOT EXISTS perf_pieces (      -- a device's final pieces and draft passes (device_pipeline): ms each step took;
    at TEXT NOT NULL, device TEXT NOT NULL, layer TEXT NOT NULL,  -- decode, vad, fed_s: its layer's stream since the
    piece_s REAL, sentences INTEGER,          -- layer's last row (the draft layer's while no page watches: rows of its own,
    decode_ms REAL, vad_ms REAL, fed_s REAL,  -- piece_s NULL, beside the final rows)
    asr_ms REAL, embed_ms REAL, commit_ms REAL);
CREATE INDEX IF NOT EXISTS perf_pieces_at ON perf_pieces(at);
"""

log = logging.getLogger(__name__)
_local = threading.local()  # .c: this thread's connection per file


def open_db(path: Path, recordings: Path | None = None) -> tenant.Tenant:
    """The store at path for the code that runs from here on (a script's, a test's): a tenant of its own, its
    recordings beside it unless given."""
    t = tenant.enter(tenant.Tenant("local", "", path.parent, recordings or path.parent, db=path))
    init()
    return t


def init():
    """The current tenant's store made or brought up to date (the server, for each tenant at the start), its data dir
    too (a first start: an empty volume)."""
    tenant.T().db.parent.mkdir(parents=True, exist_ok=True)
    marks_new = conn().execute("SELECT 1 FROM sqlite_master WHERE name = 'todo_marks'").fetchone() is None
    enrolled_new = conn().execute("SELECT 1 FROM sqlite_master WHERE name = 'enrolled'").fetchone() is None
    old_stars = conn().execute("SELECT \"notnull\" FROM pragma_table_info('stars') WHERE name = 'conv'").fetchone()
    if old_stars and old_stars[0]:  # 11-16: a star had to name a closed conversation; now its sentence's device and start
        conn().execute("ALTER TABLE stars RENAME TO stars_old")
    conn().executescript(SCHEMA)
    # 11-16: a summary's done_hints (prompt v15-v17) become hint rows, the summaries keep theirs. Each start, only the
    # ones not there yet (undone ones are there): a start cut off halfway, or a store put back, is caught up the next time.
    # There by the todo and the sentence's start, wherever it is now: a split moves the row's src, the summary's stays
    with tx() as c:
        for cid, device, body in c.execute("SELECT c.id, c.device, s.body FROM summaries s JOIN conversations c ON c.id = s.conversation"
                                           " WHERE s.status = 'done' AND json_array_length(s.body, '$.done_hints') > 0").fetchall():
            s = json.loads(body)
            for h in s["done_hints"]:
                tid = resolve_todo(h["id"])
                if c.execute("SELECT 1 FROM todo_auto WHERE todo = ? AND kind = 'hint' AND at_said IS ?", (tid, h.get("at"))).fetchone():
                    continue
                r = c.execute("SELECT id, speaker FROM sentences WHERE start = ? AND (? IS NULL OR source = ?)", (h.get("at"), device, device)).fetchone()
                c.execute("INSERT OR IGNORE INTO todo_auto VALUES (?, ?, 'hint', '', ?, ?, ?, ?, ?, ?, ?, NULL)",
                          (tid, tid.split(":", 1)[0], cid, r and r[0], h.get("at"), r and r[1], h.get("quote"),
                           s.get("model"), s.get("created_at") or dt.datetime.now().isoformat(timespec="seconds")))
    if conn().execute("SELECT 1 FROM sqlite_master WHERE name = 'stars_old'").fetchone():
        with tx() as c:
            c.execute("INSERT OR IGNORE INTO stars SELECT s.id, s.conv, s.at, x.source, x.start FROM stars_old s"
                      " LEFT JOIN conversations k ON k.id = s.conv LEFT JOIN sentences x ON x.id = s.id"
                      " AND x.start >= k.start AND x.start <= k.end AND (k.device IS NULL OR x.source = k.device)")
            c.execute("DROP TABLE stars_old")
    if enrolled_new:  # 10-25: the people bank was a running mean; what it learnt before stays, as one row each
        conn().execute("INSERT INTO enrolled SELECT name, NULL, NULL, n, e FROM people")
    if marks_new:  # 10-24: marks were feedback lines (TODO_MARKS) keyed by the todo's text; the lines stay, the log for the prompt
        with tx() as c:
            for conv, at, text in c.execute("SELECT conv, at, text FROM feedback").fetchall():
                for mark, prefix in zip(("done", "wrong"), TODO_MARKS):
                    if text.startswith(prefix) and (found := todo_by_text(conv, text[len(prefix):])):
                        c.execute("INSERT OR IGNORE INTO todo_marks VALUES (?, ?, ?, ?)", (found[0], conv, mark, at))
    if "can_write" not in {r[1] for r in conn().execute("PRAGMA table_info(mcp_links)")}:  # 11-09: links made before could write
        conn().execute("ALTER TABLE mcp_links ADD COLUMN can_write INTEGER NOT NULL DEFAULT 1")
    if "music" not in {r[1] for r in conn().execute("PRAGMA table_info(sentences)")}:  # 10-25: songs kept out of voiceprints
        conn().execute("ALTER TABLE sentences ADD COLUMN music INTEGER")
    if "late" not in {r[1] for r in conn().execute("PRAGMA table_info(sentences)")}:
        conn().execute("ALTER TABLE sentences ADD COLUMN late INTEGER NOT NULL DEFAULT 0")
    if "late_job" not in {r[1] for r in conn().execute("PRAGMA table_info(sentences)")}:
        conn().execute("ALTER TABLE sentences ADD COLUMN late_job INTEGER")
    if "seam_ms" not in {r[1] for r in conn().execute("PRAGMA table_info(late_spans)")}:
        conn().execute("ALTER TABLE late_spans ADD COLUMN seam_ms INTEGER")
    if "stops" not in {r[1] for r in conn().execute("PRAGMA table_info(late_spans)")}:
        conn().execute("ALTER TABLE late_spans ADD COLUMN stops INTEGER NOT NULL DEFAULT 0")
    from alldayrec import bank  # 11-09: a name's samples, for a store from before them or written by code before them
    for (name,) in conn().execute("SELECT p.name FROM people p LEFT JOIN people_samples s ON s.name = p.name "
                                  "WHERE s.n IS NOT p.n").fetchall():
        bank.fill(name)
    if "used" not in {r[1] for r in conn().execute("PRAGMA table_info(voices)")}:  # 11-17: voices made before BG_GATE: not known
        conn().execute("ALTER TABLE voices ADD COLUMN used TEXT")
    # 11-27 (#355): a live voice was written as device 'live'; now its conversation's recorder. Those before 10-02 (no
    # conversations.device) stay 'live'; LIVE_VOICE takes both
    conn().execute("UPDATE voices SET device = (SELECT c.device FROM conversations c WHERE c.id = voices.conv) "
                   "WHERE device = 'live' AND (SELECT c.device FROM conversations c WHERE c.id = voices.conv) IS NOT NULL")
    if "env" not in {r[1] for r in conn().execute("PRAGMA table_info(pieces)")}:  # 11-05: colocate.py; older pieces have none
        conn().execute("ALTER TABLE pieces ADD COLUMN env BLOB")
    if "samples" not in {r[1] for r in conn().execute("PRAGMA table_info(pieces)")}:  # 11-16: sounds.py's exact coverage; older pieces have none
        conn().execute("ALTER TABLE pieces ADD COLUMN samples INTEGER")
    for col in ("kind", "dictation_share"):  # 10-24: 口述 (history rows imported as dictation) no longer a kind of its own
        if col in {r[1] for r in conn().execute("PRAGMA table_info(conversations)")}:
            conn().execute(f"ALTER TABLE conversations DROP COLUMN {col}")
    if (lang := kv("lang")) in tenant.LANGS:  # PUT /api/lang's, over tenants.json's
        tenant.T().lang = lang
    search_index.ensure_schema(conn())


def conn() -> sqlite3.Connection:
    """The current tenant's store, on this thread's connection to it."""
    path = tenant.T().db
    if not hasattr(_local, "c"):
        _local.c = {}
    if (c := _local.c.get(path)) is None:
        c = _local.c[path] = sqlite3.connect(path, isolation_level=None, timeout=30)  # autocommit outside tx()
        _functions(c)
        c.execute("PRAGMA journal_mode=WAL")
        c.execute("PRAGMA synchronous=NORMAL")
    return c


def _lower_contains(text: str | None, needle_lower: str) -> bool:
    return isinstance(text, str) and needle_lower in text.lower()


def _functions(c: sqlite3.Connection):
    """Row access and search()'s function, once per connection: redefining a function while a statement on the
    connection is still stepping fails."""
    c.row_factory = sqlite3.Row
    c.create_function("metadata_contains", 3, _metadata_contains, deterministic=True)
    c.create_function("local_match", 2, local_terms.matches, deterministic=True)
    c.create_function("metadata_contains", 2, _metadata_contains, deterministic=True)
    c.create_function("lower_contains", 2, _lower_contains, deterministic=True)


def read_only(path) -> sqlite3.Connection:
    """A script's connection to a copy of a store that it only reads (never open_db: it writes the schema)."""
    c = sqlite3.connect(f"file:{path}?mode=ro", uri=True, check_same_thread=False)
    _functions(c)
    return c


@contextmanager
def tx(durable=False):
    """durable: the commit is on disk when this returns, for writes a client is told are kept (synchronous=FULL; under
    WAL, NORMAL's latest commits can be lost to an OS crash or power cut)."""
    c = conn()
    if c.in_transaction:  # inside another tx(): a part of it, committed or rolled back with it
        yield c
        return
    if durable:
        c.execute("PRAGMA synchronous=FULL")
    try:
        c.execute("BEGIN IMMEDIATE")
        try:
            yield c
            c.execute("COMMIT")
        except BaseException:
            if c.in_transaction:  # a failed COMMIT may leave it open: the PRAGMA below would fail and hide why
                c.execute("ROLLBACK")
            raise
    finally:
        if durable:
            c.execute("PRAGMA synchronous=NORMAL")


def vec(b: bytes | None) -> np.ndarray | None:
    return None if b is None else np.frombuffer(b, np.float32)


def blob(e) -> bytes:
    return np.asarray(e, np.float32).tobytes()


# stars and reports

def conv_at(table: str) -> str:
    """SQL for the closed conversation of a star's or a report's device whose span holds its start, as it is read: a
    split or a merge moves it with nothing to rewrite, a read writes nothing. Two parts that touch both hold the cut:
    the later one has it (a split's later part starts on that row). NULL: no closed one of that device holds it (its
    conversation goes on, or its words made none: a pause a split cut at, too few to keep, a stop and a start again).
    One indexed lookup per row (conversations_start)."""
    return (f"(SELECT c.id FROM conversations c WHERE c.start <= {table}.start AND c.end >= {table}.start"
            f" AND c.device = {table}.device ORDER BY c.start DESC LIMIT 1)")


SNAPSHOT = (("text", 2000), ("speaker", 40), ("start", 26), ("end", 26), ("state", 10), ("source", 80), ("engine", 40))  # the longest
AT = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d{1,6})?")  # a row's start or end as a page sends it


def at_ms(s) -> str | None:
    """A row's start or end as conversations hold it (to the ms), None: not a time (no month 13, no 30 February)."""
    try:
        return dt.datetime.fromisoformat(s).isoformat(timespec="milliseconds") if isinstance(s, str) and AT.fullmatch(s) else None
    except ValueError:
        return None


def snapshot(row) -> dict | None:
    """A report's row (as the page sent it, or as it was kept) with its fields of SNAPSHOT, strings no longer than
    those, start (required) and end to the ms; None: it is not one."""
    if not (isinstance(row, dict) and all(row.get(k) is None or isinstance(row[k], str) and len(row[k]) <= n for k, n in SNAPSHOT)):
        return None
    snap = {k: row[k] for k, _ in SNAPSHOT if row.get(k)}
    for k in ("start", "end"):
        if k in snap:
            snap[k] = at_ms(snap[k])
    return snap if snap.get("start") and snap.get("end", "") is not None else None


def reports() -> list[dict]:
    """Every report, the newest first (上报问题: GET /api/reports, MCP's reports). going: in no conversation yet, its
    device's open one started at or before it. A row that does not read (written by other code, a bad snapshot) is
    left out, logged: the others still read."""
    out = []
    for r in conn().execute(f"SELECT id, at, note, page, sentence, device, start, {conv_at('reports')} AS conv, row FROM reports"
                            " ORDER BY at DESC, id DESC"):
        try:
            row, start = snapshot(json.loads(r["row"])), at_ms(r["start"])
            if not (row and start and isinstance(r["at"], str) and isinstance(r["note"], str)):
                raise ValueError("not a report")
            o = not r["conv"] and kv(f"open_conversation:{r['device']}")
            going = bool(o) and dt.datetime.fromisoformat(o["start"]) <= dt.datetime.fromisoformat(start)
        except (TypeError, ValueError, KeyError) as e:
            log.warning("report %s left out: %r", r["id"], e)
            continue
        out.append({**dict(r), "row": row, "going": going})
    return out


# sentences

S_COLS = ("id", "start", "end", "speaker", "speaker_confidence", "text", "source", "engine", "shown_at", "dictation", "music")


def _sentence(r: sqlite3.Row) -> dict:
    return {k: r[k] for k in S_COLS if r[k] is not None} | {"state": "final"}


def sentences(lo: str, hi: str, inclusive: bool = False, source: str | None = None) -> list[dict]:
    """Rows starting in [lo, hi), or [lo, hi] with inclusive (a conversation's own rows); of one source when given."""
    op = "<=" if inclusive else "<"
    return [_sentence(r) for r in conn().execute(f"SELECT * FROM sentences WHERE start >= ? AND start {op} ? AND (? IS NULL OR source = ?) ORDER BY start",
                                                 (lo, hi, source, source))]


def replace_sentences(c: sqlite3.Connection, lo: str, hi: str, rows: list[dict], source: str) -> list[int | None]:
    """A device's pass replaces only that device's rows: another device may have recorded the same minutes. Returns
    each row's rowid as it went in, None for one the late layer protected."""
    q = "FROM sentences WHERE start >= ? AND start < ? AND source = ? AND late = 0"
    gone = c.execute(f"SELECT rowid, source, start {q}", (lo, hi, source)).fetchall()
    c.execute(f"DELETE {q}", (lo, hi, source))
    search_index.delete_sentences(c, (r[0] for r in gone))
    # their voiceprints, by row (db seg_emb's rule): a joined row's later segments can start at hi or after (a shorter
    # pass now), another row's can start in this one's span
    c.executemany("DELETE FROM seg_emb WHERE sentence = ? AND device = ? AND sentence_start = ?", gone)
    protected = c.execute("SELECT id, start, end FROM sentences WHERE source = ? AND late = 1 AND start < ? AND end > ?", (source, hi, lo)).fetchall()
    return [None if any(p["id"] == r["id"] or p["start"] < r["end"] and p["end"] > r["start"] for p in protected)
            else insert_sentences(c, [r])[0] for r in rows]


def ms(s: str) -> int:
    """An ISO time (a row's start or end, a kv value, a CLI argument) as unix ms, truncated: as seg_emb holds it."""
    return int(dt.datetime.fromisoformat(s).timestamp() * 1000)


def seconds(r: dict) -> float:
    """How long a row (or anything with ISO start and end) lasts, in seconds."""
    return (dt.datetime.fromisoformat(r["end"]) - dt.datetime.fromisoformat(r["start"])).total_seconds()


def put_seg_embs(c: sqlite3.Connection, source: str, rows: list[dict], ids: list[int | None], embs: list[tuple]) -> bool:
    """A pass's voiceprints (device_pipeline.seg_embs: each with its row's place in the pass's rows) beside the rows
    replace_sentences put in (ids: what it returned), none for a row it did not. False: none written (logged, a key
    already there too); the rows stay, for the voiceprints are only beside them."""
    c.execute("SAVEPOINT seg_emb")
    try:
        c.executemany("INSERT INTO seg_emb VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                      [(*e[:8], ids[e[8]], e[9], rows[e[8]]["start"]) for e in embs if ids[e[8]] is not None])
    except Exception as e:
        if not c.in_transaction:  # SQLite dropped the whole transaction (disk full, I/O): the rows are gone too
            raise
        c.execute("ROLLBACK TO seg_emb")
        log.warning("%s: segment voiceprints not kept: %r", source, e)
        return False
    finally:
        if c.in_transaction:
            c.execute("RELEASE seg_emb")
    return True


def insert_sentences(c: sqlite3.Connection, rows: list[dict]) -> list[int]:
    """Their rowids, in order."""
    q = f"INSERT INTO sentences ({','.join(S_COLS)}) VALUES ({','.join('?' * len(S_COLS))})"
    rids = [c.execute(q, tuple(r.get(k) for k in S_COLS)).lastrowid for r in rows]
    search_index.index_sentences(c, zip(rids, (r.get("text") for r in rows)))
    return rids


def processed(device: str, start_ms: int, end_ms: int, layer: str | None = None) -> list[list[int]]:
    """Committed sample coverage, including pauses; written atomically with its final rows."""
    return [list(r) for r in conn().execute("SELECT start_ms,end_ms FROM processed_audio WHERE device=? AND start_ms < ? AND end_ms > ? "
                                           "AND (? IS NULL OR layer=?)", (device, end_ms, start_ms, layer, layer))]


def record_processed(t, device: str, ranges: list, layer: str):
    t.executemany("INSERT OR IGNORE INTO processed_audio VALUES (?,?,?,?)", [(device, a, b, layer) for a, b in ranges if b > a])


D_COLS = S_COLS[:-2]  # a draft has no dictation, no music


def drafts(lo: str, hi: str | None = None, source: str | None = None) -> list[dict]:
    """Draft rows starting in [lo, hi) (no upper bound when hi is None), of one source when given."""
    return [{k: r[k] for k in D_COLS if r[k] is not None} | {"state": "draft"}
            for r in conn().execute("SELECT * FROM drafts WHERE start >= ? AND (? IS NULL OR start < ?) AND (? IS NULL OR source = ?) ORDER BY start",
                                    (lo, hi, hi, source, source))]


def insert_drafts(c: sqlite3.Connection, rows: list[dict]):
    c.executemany(f"INSERT INTO drafts ({','.join(D_COLS)}) VALUES ({','.join('?' * len(D_COLS))})",
                  [tuple(r.get(k) for k in D_COLS) for r in rows])


def has_text(lo: str, hi: str, q: str, source: str | None = None) -> bool:
    return conn().execute("SELECT 1 FROM sentences WHERE start >= ? AND start <= ? AND (? IS NULL OR source = ?) AND instr(text, ?) LIMIT 1",
                          (lo, hi, source, source, q)).fetchone() is not None


# conversations and summaries

C_COLS = ("id", "start", "end", "participants", "speech_s", "sentences", "source", "device")


def _conversation(r: sqlite3.Row) -> dict:
    d = {k: r[k] for k in C_COLS if r[k] is not None}
    return {**d, "participants": json.loads(d["participants"]), "state": "closed"}


def insert_conversation(c: sqlite3.Connection, conv: dict):
    # OR REPLACE: a same-second id would otherwise abort the finalization transaction and stop the pipeline
    c.execute(f"INSERT OR REPLACE INTO conversations ({','.join(C_COLS)}) VALUES ({','.join('?' * len(C_COLS))})",
              tuple(json.dumps(conv[k], ensure_ascii=False) if k == "participants" else conv.get(k) for k in C_COLS))


def conversation(conv_id: str) -> dict | None:
    conv_id = resolve_conversation(conv_id)
    r = conn().execute("SELECT * FROM conversations WHERE id = ?", (conv_id,)).fetchone()
    return _conversation(r) if r else None


def resolve_conversation(cid: str) -> str:
    """Old conversation links survive a merge, including a chain of merges."""
    return resolve_voice(cid, "")[0]


def resolve_voice(cid: str, label: str) -> tuple[str, str]:
    seen = set()
    while cid not in seen:
        seen.add(cid)
        r = conn().execute("SELECT new, labels FROM conversation_aliases WHERE old = ?", (cid,)).fetchone()
        if not r:
            break
        cid, label = r[0], json.loads(r[1]).get(label, label)
    return cid, label


def conversations(lo: str | None = None, hi: str | None = None) -> list[dict]:
    """Closed conversations with their summary (None when there is none): all newest first, or [lo, hi) by start oldest first."""
    q, args = "SELECT c.*, s.body FROM conversations c LEFT JOIN summaries s ON s.conversation = c.id", ()
    if lo:
        q, args = q + " WHERE c.start >= ? AND c.start < ?", (lo, hi)
    return [{**_conversation(r), "summary": json.loads(r["body"]) if r["body"] else None}
            for r in conn().execute(q + (" ORDER BY c.start" if lo else " ORDER BY c.start DESC"), args)]


def last_conversation(device: str, since: str) -> dict | None:
    """The device's newest closed conversation begun since `since` with its summary (None when there is none)."""
    r = conn().execute("SELECT c.*, s.body FROM conversations c LEFT JOIN summaries s ON s.conversation = c.id"
                       " WHERE c.start >= ? AND c.device = ? ORDER BY c.start DESC LIMIT 1", (since, device)).fetchone()
    return {**_conversation(r), "summary": json.loads(r["body"]) if r["body"] else None} if r else None


def _metadata_contains(fields: str | None, q: str, rx: str | None = None) -> bool:
    # Keep Python's Unicode lower() and JSON spacing/escaping: queries may themselves
    # contain JSON punctuation. SQLite extracts only the searchable fields, not the body.
    meta = json.loads(fields) if fields else [None] * 5
    return q in json.dumps(meta, ensure_ascii=False).lower() or bool(rx and local_terms.metadata(meta, rx))


def _now_jd() -> float:
    now = dt.datetime.now().astimezone()
    offset = now.utcoffset().total_seconds() if now.utcoffset() else 0.0
    return (now.timestamp() + offset) / 86400.0 + 2440587.5


def _text_instr_clause(col: str, needle: str) -> tuple[str, str]:
    nl = needle.lower()
    if nl.isascii() or nl == needle.upper():
        return f"instr(lower({col}), ?) > 0", nl
    return f"lower_contains({col}, ?)", nl


def _legacy_search(q: str = "", tag: str = "", who: str = "", after: str = "", before: str = "", limit: int = 30,
                   local: bool = False, device: str = "") -> list[dict]:
    """Pre-FTS5 conversation search (used while backfill is still running, and when q is empty)."""
    clauses, args = [], []
    for value, clause in (
        (after, "c.start >= ?"),
        (before, "c.start < ?"),
        (device, "c.device = ?"),
        (who, "EXISTS (SELECT 1 FROM json_each(c.participants) WHERE value = ?)"),
        (tag, "EXISTS (SELECT 1 FROM json_each(s.body, '$.tags') WHERE value = ?)"),
    ):
        if value:
            clauses.append(clause)
            args.append(value)
    if q:
        rx = local_terms.query(conn(), q, kv("ignored_local_terms") or []) if local and local_terms.enabled() else None
        fields = "json_extract(s.body, '$.title', '$.summary', '$.tags', '$.todos', '$.decisions')"
        meta = f"metadata_contains({fields}, ?)"
        text = "instr(t.text, ?)"
        if rx:
            key = local_terms.key(q)
            text += """ OR ((instr(t.text, ?) OR instr(t.text, ?))
                      AND instr(lower(replace(replace(t.text, ' ', ''), '-', '')), ?)
                      AND local_match(t.text, ?))"""
            meta = f"metadata_contains({fields}, ?, ?)"
            if not _metadata_contains(None, q.lower()):
                meta = f"""((instr(lower(replace(replace(s.body, ' ', ''), '-', '')), ?)
                         OR instr(s.body, char(92)) OR instr(s.body, 'K') OR instr(s.body, 'İ')) AND {meta})"""
                args.append(key)
            args.extend((q.lower(), rx, q, key[0], key[0].upper(), key, rx))
        else:
            args.extend((q.lower(), q))
        clauses.append(f"""({meta}
            OR EXISTS (SELECT 1 FROM sentences t
                       WHERE t.start >= c.start AND t.start <= c.end
                       AND (c.device IS NULL OR t.source = c.device) AND ({text})))""")
    query = "SELECT c.*, s.body FROM conversations c LEFT JOIN summaries s ON s.conversation = c.id"
    if clauses:
        query += " WHERE " + " AND ".join(clauses)
    query += " ORDER BY c.start DESC LIMIT ?"
    args.append(limit if limit > 0 else -1)
    return [{**_conversation(r), "summary": json.loads(r["body"]) if r["body"] else None}
            for r in conn().execute(query, args)]


def _search_sentences_instr(
    c: sqlite3.Connection,
    needles: list[str],
    *,
    after: str = "",
    before: str = "",
    source: str = "",
    who: str = "",
    limit: int = 30,
    match_kind: str = "instr",
) -> list[dict]:
    clauses, args = ["s.text IS NOT NULL"], []
    for needle in needles:
        cl, arg = _text_instr_clause("s.text", needle)
        clauses.append(cl)
        args.append(arg)
    for value, clause in (
        (after, "s.start >= ?"),
        (before, "s.start < ?"),
        (source, "s.source = ?"),
        (who, "s.speaker = ?"),
    ):
        if value:
            clauses.append(clause)
            args.append(value)
    lim = limit if limit > 0 else -1
    rows = c.execute(
        f"""SELECT s.rowid, s.id, s.start, s.end, s.speaker, s.text, s.source,
                   (SELECT k.id FROM conversations k
                    WHERE k.start <= s.start AND k.end >= s.start
                      AND (k.device IS NULL OR k.device = s.source)
                    ORDER BY k.start DESC LIMIT 1) AS conv_id
            FROM sentences s
            WHERE {' AND '.join(clauses)}
            ORDER BY s.start DESC
            LIMIT ?""",
        (*args, lim),
    ).fetchall()
    return [
        {
            "rowid": r["rowid"],
            "id": r["id"],
            "start": r["start"],
            "end": r["end"],
            "speaker": r["speaker"],
            "text": r["text"],
            "source": r["source"],
            "conv_id": r["conv_id"],
            "score": 0.0,
            "match_kind": match_kind,
            "fuzzy": False,
        }
        for r in rows
    ]


def search_sentences(
    q: str,
    after: str = "",
    before: str = "",
    source: str = "",
    who: str = "",
    limit: int = 30,
    sort: str = "relevance",
    exact: bool = False,
    local: bool = True,
    fuzzy: bool = True,
) -> list[dict]:
    """Sentence-level L2 search shared by web, MCP, and Ask AI.

    Uses FTS5 bigram index with BM25 * time decay when ready; falls back to instr for exact=True,
    single CJK chars, symbol queries, or while backfill is still running.
    Notes on semantics:
    - limit <= 0 returns all matching rows (no limit).
    - exact=True and automatic instr fallback always order newest-first (s.start DESC), ignoring sort='relevance'.
    """
    c = conn()
    cq = search_index.compile_query(c, q, local=local, exact=exact)
    if cq.mode == "empty":
        return []
    if not search_index.is_ready(c):
        return _search_sentences_instr(
            c, [q.strip()], after=after, before=before, source=source, who=who, limit=limit, match_kind="instr"
        )
    if cq.mode == "instr":
        needles = [cq.exact_literal] if cq.exact_literal else list(cq.instr_terms)
        return _search_sentences_instr(
            c, needles, after=after, before=before, source=source, who=who, limit=limit, match_kind="instr"
        )

    now_jd = _now_jd()
    sort_mode = sort or "relevance"
    lim = limit if limit > 0 else -1
    has_filters = bool(after or before or source or who or cq.instr_terms)

    def _run_fts(fts_expr: str, is_fuzzy: bool) -> list[dict]:
        extra_clauses, extra_args = [], []
        for value, clause in (
            (after, "s.start >= ?"),
            (before, "s.start < ?"),
            (source, "s.source = ?"),
            (who, "s.speaker = ?"),
        ):
            if value:
                extra_clauses.append(clause)
                extra_args.append(value)
        for needle in cq.instr_terms:
            cl, arg = _text_instr_clause("s.text", needle)
            extra_clauses.append(cl)
            extra_args.append(arg)
        and_extra = (" AND " + " AND ".join(extra_clauses)) if extra_clauses else ""

        if sort_mode == "time":
            sql = f"""
                WITH matched AS (
                    SELECT s.rowid, s.id, s.start, s.end, s.speaker, s.text, s.source, 0.0 AS score
                    FROM sentences_fts f
                    JOIN sentences s ON s.rowid = f.rowid
                    WHERE sentences_fts MATCH ?{and_extra}
                    ORDER BY s.start DESC
                    LIMIT ?
                )
                SELECT matched.*,
                       (SELECT k.id FROM conversations k
                        WHERE k.start <= matched.start AND k.end >= matched.start
                          AND (k.device IS NULL OR k.device = matched.source)
                        ORDER BY k.start DESC LIMIT 1) AS conv_id
                FROM matched
            """
            rows = c.execute(sql, (fts_expr, *extra_args, lim)).fetchall()
        elif not has_filters and limit > 0:
            # Unfiltered relevance fast path: top-N BM25 heap strictly inside FTS5 before joining sentences
            cand_limit = max(search_index.CANDIDATE_LIMIT, limit * 5)
            sql = f"""
                WITH cand AS MATERIALIZED (
                    SELECT rowid, bm25(sentences_fts) AS bm
                    FROM sentences_fts
                    WHERE sentences_fts MATCH ?
                    ORDER BY bm
                    LIMIT ?
                ),
                scored AS (
                    SELECT s.rowid, s.id, s.start, s.end, s.speaker, s.text, s.source,
                           cand.bm * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                               1.0 + coalesce(max(0.0, (? - julianday(s.start)) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                           )) AS score
                    FROM cand
                    JOIN sentences s ON s.rowid = cand.rowid
                    ORDER BY score ASC, s.start DESC
                    LIMIT ?
                )
                SELECT scored.*,
                       (SELECT k.id FROM conversations k
                        WHERE k.start <= scored.start AND k.end >= scored.start
                          AND (k.device IS NULL OR k.device = scored.source)
                        ORDER BY k.start DESC LIMIT 1) AS conv_id
                FROM scored
            """
            rows = c.execute(sql, (fts_expr, cand_limit, now_jd, lim)).fetchall()
        else:
            # Filtered or unlimited relevance: apply sentence filters BEFORE any LIMIT so rare targets are never truncated
            cand_limit = max(search_index.CANDIDATE_LIMIT, limit * 5) if limit > 0 else -1
            sql = f"""
                WITH cand AS MATERIALIZED (
                    SELECT s.rowid, s.id, s.start, s.end, s.speaker, s.text, s.source,
                           bm25(sentences_fts) AS bm
                    FROM sentences_fts
                    JOIN sentences s ON s.rowid = sentences_fts.rowid
                    WHERE sentences_fts MATCH ?{and_extra}
                    ORDER BY bm
                    LIMIT ?
                ),
                scored AS (
                    SELECT cand.rowid, cand.id, cand.start, cand.end, cand.speaker, cand.text, cand.source,
                           cand.bm * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                               1.0 + coalesce(max(0.0, (? - julianday(cand.start)) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                           )) AS score
                    FROM cand
                    ORDER BY score ASC, cand.start DESC
                    LIMIT ?
                )
                SELECT scored.*,
                       (SELECT k.id FROM conversations k
                        WHERE k.start <= scored.start AND k.end >= scored.start
                          AND (k.device IS NULL OR k.device = scored.source)
                        ORDER BY k.start DESC LIMIT 1) AS conv_id
                FROM scored
            """
            rows = c.execute(sql, (fts_expr, *extra_args, cand_limit, now_jd, lim)).fetchall()

        mk = "fuzzy" if is_fuzzy else "fts"
        return [
            {
                "rowid": r["rowid"],
                "id": r["id"],
                "start": r["start"],
                "end": r["end"],
                "speaker": r["speaker"],
                "text": r["text"],
                "source": r["source"],
                "conv_id": r["conv_id"],
                "score": float(r["score"]),
                "match_kind": mk,
                "fuzzy": is_fuzzy,
            }
            for r in rows
        ]

    hits = _run_fts(cq.fts_strict, False)
    if not hits and fuzzy and cq.fts_relaxed:
        hits = _run_fts(cq.fts_relaxed, True)
    return hits


def _conv_filters(after: str, before: str, who: str, tag: str, device: str, *, summary_alias: str = "s") -> tuple[list[str], list]:
    clauses, args = [], []
    for value, clause in (
        (after, "c.start >= ?"),
        (before, "c.start < ?"),
        (device, "c.device = ?"),
        (who, "EXISTS (SELECT 1 FROM json_each(c.participants) WHERE value = ?)"),
        (tag, f"EXISTS (SELECT 1 FROM json_each({summary_alias}.body, '$.tags') WHERE value = ?)"),
    ):
        if value:
            clauses.append(clause)
            args.append(value)
    return clauses, args


def _format_hit(row: dict, cq: search_index.CompiledQuery, is_fuzzy: bool) -> dict:
    return {
        "id": row["id"],
        "start": row["start"],
        "end": row["end"],
        "speaker": row["speaker"],
        "text": row["text"],
        "spans": search_index.highlight_spans(row["text"] or "", cq, fuzzy=is_fuzzy),
        "fuzzy": is_fuzzy,
    }


def _search_conversations_instr(
    c: sqlite3.Connection,
    cq: search_index.CompiledQuery,
    *,
    tag: str,
    who: str,
    after: str,
    before: str,
    limit: int,
    sort_mode: str,
    device: str,
) -> list[dict]:
    needles = [cq.exact_literal] if cq.exact_literal else list(cq.instr_terms)
    conv_clauses, conv_args = _conv_filters(after, before, who, tag, device)
    sent_args = [_text_instr_clause("t.text", n)[1] for n in needles]

    # Scan candidate conversations satisfying metadata filters, then check summary plain text + sentences
    where_sql = (" WHERE " + " AND ".join(conv_clauses)) if conv_clauses else ""
    rows = c.execute(
        f"SELECT c.*, s.body FROM conversations c LEFT JOIN summaries s ON s.conversation = c.id{where_sql} ORDER BY c.start DESC",
        conv_args,
    ).fetchall()
    needles_lower = [n.lower() for n in needles]
    out = []
    for r in rows:
        summ = json.loads(r["body"]) if r["body"] else None
        meta_hit = False
        if summ:
            plain = " ".join(search_index.summary_plain_parts(summ)).lower()
            meta_hit = all(nl in plain for nl in needles_lower)
        sent_sql = " AND ".join(
            ["t.start >= ?", "t.start <= ?", "(? IS NULL OR t.source = ?)", "t.text IS NOT NULL"]
            + [_text_instr_clause("t.text", n)[0] for n in needles]
        )
        hit_rows = c.execute(
            f"SELECT t.id, t.start, t.end, t.speaker, t.text FROM sentences t WHERE {sent_sql} ORDER BY t.start LIMIT 2",
            (r["start"], r["end"], r["device"], r["device"], *sent_args),
        ).fetchall()
        if not meta_hit and not hit_rows:
            continue
        hits = [_format_hit(dict(hr), cq, False) for hr in hit_rows]
        out.append({**_conversation(r), "summary": summ, "hits": hits})
        if limit > 0 and len(out) >= limit:
            break
    return out


def search(
    q: str = "",
    tag: str = "",
    who: str = "",
    after: str = "",
    before: str = "",
    limit: int = 30,
    local: bool = False,
    sort: str = "",
    device: str = "",
    exact: bool = False,
    fuzzy: bool = True,
) -> list[dict]:
    """Closed conversations, with L2+L1 FTS5 search, BM25+time-decay ranking, and Top-2 sentence hits.

    When q is empty, behavior is 100% unchanged (newest first, no hits field).
    While FTS5 backfill is still running, falls back to the legacy instr/UDF search automatically.
    Notes on semantics:
    - limit <= 0 returns all matching conversations (no limit).
    - exact=True and automatic instr fallback always order newest-first (c.start DESC), ignoring sort='relevance'.
    """
    if not (q and q.strip()):
        return _legacy_search("", tag, who, after, before, limit, local, device)

    c = conn()
    if not search_index.is_ready(c):
        return _legacy_search(q, tag, who, after, before, limit, local, device)

    sort_mode = sort or "relevance"
    cq = search_index.compile_query(c, q, local=local, exact=exact)
    if cq.mode == "empty":
        return _legacy_search("", tag, who, after, before, limit, local, device)
    if cq.mode == "instr":
        return _search_conversations_instr(
            c, cq, tag=tag, who=who, after=after, before=before, limit=limit, sort_mode=sort_mode, device=device
        )

    now_jd = _now_jd()
    conv_clauses, conv_args = _conv_filters(after, before, who, tag, device, summary_alias="sm")
    conv_where_sql = (" WHERE " + " AND ".join(conv_clauses)) if conv_clauses else ""
    l1_extra_sql = (" AND " + " AND ".join(conv_clauses)) if conv_clauses else ""
    has_conv_filters = bool(after or before or who or tag or device or cq.instr_terms)
    w_args = search_index.SUMMARY_WEIGHTS

    def _run_fts(fts_expr: str, is_fuzzy: bool) -> list[dict]:
        # Sentence-level pushdown predicates safe before conversation join
        sent_push_clauses, sent_push_args = [], []
        if after:
            # Every sentence in a conversation starts at or after c.start
            sent_push_clauses.append("s.start >= ?")
            sent_push_args.append(after)
        if device:
            sent_push_clauses.append("s.source = ?")
            sent_push_args.append(device)
        for needle in cq.instr_terms:
            cl, arg = _text_instr_clause("s.text", needle)
            sent_push_clauses.append(cl)
            sent_push_args.append(arg)
        sent_push_sql = (" AND " + " AND ".join(sent_push_clauses)) if sent_push_clauses else ""

        def _query_l1(l1_limit: int) -> dict[str, tuple[sqlite3.Row, dict | None, float]]:
            if sort_mode == "time":
                l1_rows = c.execute(
                    f"""SELECT c.*, sm.body, 0.0 AS score
                        FROM summaries_fts f
                        JOIN summaries sm ON sm.rowid = f.rowid
                        JOIN conversations c ON c.id = sm.conversation
                        WHERE summaries_fts MATCH ?{l1_extra_sql}
                        ORDER BY c.start DESC
                        LIMIT ?""",
                    (fts_expr, *conv_args, l1_limit),
                ).fetchall()
            elif not has_conv_filters and l1_limit > 0:
                l1_rows = c.execute(
                    f"""WITH cand AS MATERIALIZED (
                            SELECT rowid, bm25(summaries_fts, ?, ?, ?, ?, ?, ?) AS bm
                            FROM summaries_fts
                            WHERE summaries_fts MATCH ?
                            ORDER BY bm
                            LIMIT ?
                        )
                        SELECT c.*, sm.body,
                               cand.bm * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                                   1.0 + coalesce(max(0.0, (? - julianday(c.start)) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                               )) AS score
                        FROM cand
                        JOIN summaries sm ON sm.rowid = cand.rowid
                        JOIN conversations c ON c.id = sm.conversation""",
                    (*w_args, fts_expr, l1_limit, now_jd),
                ).fetchall()
            else:
                l1_rows = c.execute(
                    f"""SELECT c.*, sm.body,
                               bm25(summaries_fts, ?, ?, ?, ?, ?, ?) * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                                   1.0 + coalesce(max(0.0, (? - julianday(c.start)) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                               )) AS score
                        FROM summaries_fts
                        JOIN summaries sm ON sm.rowid = summaries_fts.rowid
                        JOIN conversations c ON c.id = sm.conversation
                        WHERE summaries_fts MATCH ?{l1_extra_sql}
                        ORDER BY score ASC, c.start DESC
                        LIMIT ?""",
                    (*w_args, now_jd, fts_expr, *conv_args, l1_limit),
                ).fetchall()
            out_l1: dict[str, tuple[sqlite3.Row, dict | None, float]] = {}
            for r in l1_rows:
                if cq.instr_terms and r["body"]:
                    summ = json.loads(r["body"])
                    plain = " ".join(search_index.summary_plain_parts(summ)).lower()
                    if not all(n.lower() in plain for n in cq.instr_terms):
                        continue
                    out_l1[r["id"]] = (r, summ, float(r["score"]))
                else:
                    out_l1[r["id"]] = (r, None, float(r["score"]))
            return out_l1

        # Unfiltered relevance fast path: Top-N FTS5 heap before joining sentences/conversations.
        # Falls through to the per-conversation grouped query if a single dense conversation crowded out `limit`.
        if sort_mode == "relevance" and not has_conv_filters and limit > 0:
            cand_limit = max(search_index.CANDIDATE_LIMIT, limit * 5)
            s_rows = c.execute(
                f"""WITH cand AS MATERIALIZED (
                        SELECT rowid, bm25(sentences_fts) AS bm
                        FROM sentences_fts
                        WHERE sentences_fts MATCH ?
                        ORDER BY bm
                        LIMIT ?
                    )
                    SELECT s.rowid, s.id, s.start, s.end, s.speaker, s.text, s.source,
                           cand.bm * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                               1.0 + coalesce(max(0.0, (? - julianday(s.start)) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                           )) AS score,
                           (SELECT k.id FROM conversations k
                            WHERE k.start <= s.start AND k.end >= s.start
                              AND (k.device IS NULL OR k.device = s.source)
                            ORDER BY k.start DESC LIMIT 1) AS conv_id
                    FROM cand
                    JOIN sentences s ON s.rowid = cand.rowid
                    ORDER BY score ASC, s.start DESC""",
                (fts_expr, cand_limit, now_jd),
            ).fetchall()
            sent_by_conv: dict[str, list[dict]] = {}
            for r in s_rows:
                cid = r["conv_id"]
                if cid:
                    sent_by_conv.setdefault(cid, []).append(dict(r))
            l1_by_conv = _query_l1(cand_limit)
            all_cids = set(sent_by_conv) | set(l1_by_conv)
            if len(all_cids) >= limit or len(s_rows) < cand_limit:
                # Fetch conversation start for L2-only candidates only when needed, then decode summaries only for top `limit`
                ranked_ids: list[tuple[float, str, str]] = []
                for cid in all_cids:
                    s_hits = sent_by_conv.get(cid)
                    s_score = s_hits[0]["score"] if s_hits else None
                    l1_score = l1_by_conv[cid][2] if cid in l1_by_conv else None
                    if s_score is not None and l1_score is not None:
                        score = min(s_score, l1_score) + 0.15 * max(s_score, l1_score)
                    else:
                        score = s_score if s_score is not None else (l1_score if l1_score is not None else 0.0)
                    tie = l1_by_conv[cid][0]["start"] if cid in l1_by_conv else s_hits[0]["start"]
                    ranked_ids.append((score, tie, cid))
                ranked_ids.sort(key=lambda x: x[1], reverse=True)
                ranked_ids.sort(key=lambda x: x[0])
                top_cids = [cid for _, _, cid in ranked_ids[:limit]]
                need_fetch = [cid for cid in top_cids if cid not in l1_by_conv]
                fetched: dict[str, sqlite3.Row] = {cid: l1_by_conv[cid][0] for cid in top_cids if cid in l1_by_conv}
                if need_fetch:
                    placeholders = ",".join("?" * len(need_fetch))
                    for r in c.execute(
                        f"SELECT c.*, s.body FROM conversations c LEFT JOIN summaries s ON s.conversation = c.id"
                        f" WHERE c.id IN ({placeholders})",
                        need_fetch,
                    ).fetchall():
                        fetched[r["id"]] = r
                # Keep tie-break consistent with conversation start when scores are identical
                final_items = []
                for score, _, cid in ranked_ids[:limit]:
                    r = fetched.get(cid)
                    if r is None:
                        continue
                    summ = l1_by_conv[cid][1] if (cid in l1_by_conv and l1_by_conv[cid][1] is not None) else (
                        json.loads(r["body"]) if r["body"] else None
                    )
                    s_hits = sent_by_conv.get(cid, [])
                    top_hits = [_format_hit(h, cq, is_fuzzy) for h in s_hits[:2]]
                    entry = {**_conversation(r), "summary": summ, "hits": top_hits}
                    if is_fuzzy:
                        entry["fuzzy"] = True
                    final_items.append((score, r["start"], entry))
                final_items.sort(key=lambda x: x[1], reverse=True)
                final_items.sort(key=lambda x: x[0])
                return [item[2] for item in final_items]

        # Filtered relevance, unlimited (limit <= 0), crowded-out relevance, or sort="time":
        # Apply ALL conversation filters and group per conversation (rn <= 2) BEFORE any LIMIT.
        conv_cap = (
            (limit if limit > 0 else -1)
            if sort_mode == "time"
            else (max(search_index.CANDIDATE_LIMIT, limit * 5) if limit > 0 else -1)
        )
        if sort_mode == "time":
            s_rows = c.execute(
                f"""WITH matched AS (
                        SELECT s.rowid, s.id, s.start, s.end, s.speaker, s.text, s.source, 0.0 AS score,
                               (SELECT k.id FROM conversations k
                                WHERE k.start <= s.start AND k.end >= s.start
                                  AND (k.device IS NULL OR k.device = s.source)
                                ORDER BY k.start DESC LIMIT 1) AS conv_id
                        FROM sentences_fts
                        JOIN sentences s ON s.rowid = sentences_fts.rowid
                        WHERE sentences_fts MATCH ?{sent_push_sql}
                    ),
                    filtered AS (
                        SELECT m.*, c.start AS c_start,
                               ROW_NUMBER() OVER (PARTITION BY m.conv_id ORDER BY m.start ASC) AS rn
                        FROM matched m
                        JOIN conversations c ON c.id = m.conv_id
                        LEFT JOIN summaries sm ON sm.conversation = c.id
                        {conv_where_sql}
                    ),
                    ranked_convs AS (
                        SELECT conv_id, c_start
                        FROM filtered
                        WHERE rn = 1
                        ORDER BY c_start DESC
                        LIMIT ?
                    )
                    SELECT f.*
                    FROM filtered f
                    JOIN ranked_convs rc ON rc.conv_id = f.conv_id
                    WHERE f.rn <= 2
                    ORDER BY f.c_start DESC, f.start ASC""",
                (fts_expr, *sent_push_args, *conv_args, conv_cap),
            ).fetchall()
        else:
            s_rows = c.execute(
                f"""WITH matched AS (
                        SELECT s.rowid, s.id, s.start, s.end, s.speaker, s.text, s.source,
                               bm25(sentences_fts) * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                                   1.0 + coalesce(max(0.0, (? - julianday(s.start)) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                               )) AS score,
                               (SELECT k.id FROM conversations k
                                WHERE k.start <= s.start AND k.end >= s.start
                                  AND (k.device IS NULL OR k.device = s.source)
                                ORDER BY k.start DESC LIMIT 1) AS conv_id
                        FROM sentences_fts
                        JOIN sentences s ON s.rowid = sentences_fts.rowid
                        WHERE sentences_fts MATCH ?{sent_push_sql}
                    ),
                    filtered AS (
                        SELECT m.*, c.start AS c_start,
                               ROW_NUMBER() OVER (PARTITION BY m.conv_id ORDER BY m.score ASC, m.start ASC) AS rn
                        FROM matched m
                        JOIN conversations c ON c.id = m.conv_id
                        LEFT JOIN summaries sm ON sm.conversation = c.id
                        {conv_where_sql}
                    ),
                    ranked_convs AS (
                        SELECT conv_id, score AS best_score, c_start
                        FROM filtered
                        WHERE rn = 1
                        ORDER BY best_score ASC, c_start DESC
                        LIMIT ?
                    )
                    SELECT f.*
                    FROM filtered f
                    JOIN ranked_convs rc ON rc.conv_id = f.conv_id
                    WHERE f.rn <= 2
                    ORDER BY f.score ASC, f.start ASC""",
                (now_jd, fts_expr, *sent_push_args, *conv_args, conv_cap),
            ).fetchall()

        sent_by_conv = {}
        for r in s_rows:
            sent_by_conv.setdefault(r["conv_id"], []).append(dict(r))

        l1_by_conv = _query_l1(conv_cap)
        conv_rows: dict[str, tuple[sqlite3.Row, dict | None]] = {
            cid: (r, summ) for cid, (r, summ, _) in l1_by_conv.items()
        }
        l2_only_ids = [cid for cid in sent_by_conv if cid not in conv_rows]
        for i in range(0, len(l2_only_ids), 500):
            chunk = l2_only_ids[i : i + 500]
            placeholders = ",".join("?" * len(chunk))
            for r in c.execute(
                f"SELECT c.*, s.body FROM conversations c LEFT JOIN summaries s ON s.conversation = c.id"
                f" WHERE c.id IN ({placeholders})",
                chunk,
            ).fetchall():
                conv_rows[r["id"]] = (r, None)

        merged = []
        for cid, (r, summ) in conv_rows.items():
            s_hits = sent_by_conv.get(cid, [])
            if sort_mode != "time":
                s_hits.sort(key=lambda h: (h["score"], h["start"]))
            s_score = s_hits[0]["score"] if s_hits else None
            l1_score = l1_by_conv[cid][2] if cid in l1_by_conv else None
            if s_score is not None and l1_score is not None:
                score = min(s_score, l1_score) + 0.15 * max(s_score, l1_score)
            else:
                score = s_score if s_score is not None else (l1_score if l1_score is not None else 0.0)
            merged.append((score, r["start"], cid, r, summ, s_hits))

        if sort_mode == "time":
            merged.sort(key=lambda x: x[1], reverse=True)
        else:
            merged.sort(key=lambda x: x[1], reverse=True)
            merged.sort(key=lambda x: x[0])

        if limit > 0:
            merged = merged[:limit]
        out = []
        for _, _, cid, r, summ, s_hits in merged:
            if summ is None and r["body"]:
                summ = json.loads(r["body"])
            top_hits = [_format_hit(h, cq, is_fuzzy) for h in s_hits[:2]]
            entry = {**_conversation(r), "summary": summ, "hits": top_hits}
            if is_fuzzy:
                entry["fuzzy"] = True
            out.append(entry)
        return out

    results = _run_fts(cq.fts_strict, False)
    if not results and fuzzy and cq.fts_relaxed:
        results = _run_fts(cq.fts_relaxed, True)
    return results


def names() -> dict[str, int]:
    """Names in use and their conversations, most first; a voice in the people bank with none yet at 0."""
    n = {}
    for r in conn().execute("SELECT participants FROM conversations ORDER BY start DESC"):
        for p in json.loads(r["participants"]) or []:
            if p != "我" and not re.fullmatch(r"S(\d+|\?)", p):
                n[p] = n.get(p, 0) + 1
    for r in conn().execute("SELECT name FROM people"):
        n.setdefault(r["name"], 0)
    return dict(sorted(n.items(), key=lambda kv: -kv[1]))


def summary(conv_id: str) -> dict | None:
    conv_id = resolve_conversation(conv_id)
    r = conn().execute("SELECT body FROM summaries WHERE conversation = ?", (conv_id,)).fetchone()
    return json.loads(r["body"]) if r else None


def put_summary(s: dict, c: sqlite3.Connection | None = None):
    def _write(t: sqlite3.Connection):
        cid = s["conversation"]
        old = t.execute("SELECT rowid FROM summaries WHERE conversation = ?", (cid,)).fetchone()
        if old:
            search_index.delete_summary_rowid(t, old[0])
        cur = t.execute(
            "INSERT OR REPLACE INTO summaries VALUES (?, ?, ?, ?)",
            (cid, s["status"], s.get("prompt_version"), json.dumps(s, ensure_ascii=False)),
        )
        search_index.index_summary(t, cur.lastrowid, s)

    if c is not None:
        _write(c)
    else:
        with tx() as t:
            _write(t)


def delete_summary(conv_id: str, c: sqlite3.Connection | None = None):
    """Delete a conversation's summary and its summaries_fts entry atomically (no ghost FTS rows)."""
    def _delete(t: sqlite3.Connection):
        old = t.execute("SELECT rowid FROM summaries WHERE conversation = ?", (conv_id,)).fetchone()
        if old:
            search_index.delete_summary_rowid(t, old[0])
        t.execute("DELETE FROM summaries WHERE conversation = ?", (conv_id,))

    if c is not None:
        _delete(c)
    else:
        with tx() as t:
            _delete(t)


def timeline(conv_id: str) -> dict | None:
    conv_id = resolve_conversation(conv_id)
    r = conn().execute("SELECT body FROM timelines WHERE conversation = ?", (conv_id,)).fetchone()
    return json.loads(r["body"]) if r else None


def put_timeline(conv_id: str, body: dict, c: sqlite3.Connection | None = None):
    (c or conn()).execute("INSERT OR REPLACE INTO timelines VALUES (?, ?)", (conv_id, json.dumps(body, ensure_ascii=False)))


def feedback(conv_id: str | None = None) -> list[dict]:
    """Newest first; every conversation's when none is given."""
    conv_id = resolve_conversation(conv_id) if conv_id else conv_id
    q = "SELECT * FROM feedback" + (" WHERE conv = ?" if conv_id else "") + " ORDER BY at DESC"
    return [dict(r) for r in conn().execute(q, (conv_id,) if conv_id else ())]


def add_feedback(conv_id: str, text: str):
    conv_id = resolve_conversation(conv_id)
    conn().execute("INSERT INTO feedback VALUES (?, ?, ?)", (conv_id, dt.datetime.now().isoformat(timespec="seconds"), text))


TODO_MARKS = ("待办完成：", "待办不对：")  # before todo_marks, 完成 / 不对 were feedback lines: the mark, then the todo's text
SAME_DAY = ("待会", "等下", "一会", "今晚", "晚上", "下午", "今天", "明天")  # a due said like this is stale 3 days after, not 7


def todo_ids(conv: str, todos: list[dict]) -> list[str]:
    """The ids of a summary's todos, in its order: the conversation and the time the todo was said (else a hash of its
    text); a later one said at the same time gets #2, #3… Regeneration pins identity in each todo's id."""
    seen, out = {}, []
    for t in todos:
        base = f"{conv}:{t.get('at') or hashlib.sha1((conv + (t.get('text') or '')).encode()).hexdigest()[:16]}"
        seen[base] = n = seen.get(base, 0) + 1
        pinned = t.get("id")
        out.append(pinned if isinstance(pinned, str) and pinned.startswith(conv + ":") else base if n == 1 else f"{base}#{n}")
    return out


def _todos(conv: str) -> list[tuple[str, dict]]:
    """Id and todo of each todo of conv's summary."""
    todos = (summary(conv) or {}).get("todos") or []
    return list(zip(todo_ids(conv, todos), todos))


def todo_by_text(conv: str, text: str) -> tuple[str, dict] | None:
    """Id and todo of conv's summary with this text (the recaps before ids, the marks before todo_marks name one by it)."""
    return next(((i, t) for i, t in _todos(conv) if t.get("text") == text), None)


def todo(id: str) -> dict | None:
    """The todo with this id, from its conversation's summary."""
    id = resolve_todo(id)
    return next((t for i, t in _todos(id.split(":", 1)[0]) if i == id), None)


def resolve_todo(id: str) -> str:
    cid = id.split(":", 1)[0]
    seen = set()
    while cid not in seen:
        seen.add(cid)
        r = conn().execute("SELECT new FROM conversation_aliases WHERE old = ?", (cid,)).fetchone()
        if not r:
            break
        cid = r[0]
        id = f"{cid}:merged-{hashlib.sha1(id.encode()).hexdigest()[:24]}"
    return id


def closed_todos() -> dict[str, str]:
    """Id to mark (done, wrong) of the marked todos: they leave the due list and the recaps."""
    return {r[0]: r[1] for r in conn().execute("SELECT id, mark FROM todo_marks")}


def wrong_todos(device: str | None, n: int = 20) -> list[dict]:
    """The last n todos marked 不对 in this device's conversations, the newest mark first: the summary's counter-examples."""
    out = []
    for (i,) in conn().execute("SELECT m.id FROM todo_marks m JOIN conversations c ON c.id = m.conv"
                               " WHERE m.mark = 'wrong' AND c.device IS ? ORDER BY m.at DESC", (device,)):
        if len(out) == n:
            break
        if t := todo(i):
            out.append(t)
    return out


CLOSE = ("done", "dropped", "stale")  # the automatic marks (todo_auto) that close a todo; hint only shows, seen only dates a mention


def same_todos() -> dict[str, str]:
    """Id to its group's head of the todos merged as one (todo_same)."""
    return {r[0]: r[1] for r in conn().execute("SELECT id, head FROM todo_same")}


def _groups(same: dict[str, str]) -> dict[str, set[str]]:
    """Head to every id of its group, the head too."""
    out = {}
    for i, h in same.items():
        out.setdefault(h, {h}).add(i)
    return out


def group_of(i: str, same: dict[str, str] | None = None) -> set[str]:
    same = same_todos() if same is None else same
    return _groups(same).get(same.get(i, i), {i})


def auto_marks() -> dict[str, dict]:
    """Todo id to its standing automatic mark (a todo_auto row): the newest not undone that closes it, else the newest
    hint; a group's (todo_same) stands for each of its todos. A group with a todo marked by hand (todo_marks) has none:
    a mark always beats an automatic one."""
    marks, same, by = closed_todos(), same_todos(), {}
    for r in conn().execute("SELECT * FROM todo_auto WHERE undone_at IS NULL AND kind != 'seen' ORDER BY at, rowid"):
        h = same.get(r["todo"], r["todo"])
        if r["kind"] in CLOSE or by.get(h, {}).get("kind") not in CLOSE:
            by[h] = dict(r)
    groups, out = _groups(same), {}
    for h, r in by.items():
        if not (ids := groups.get(h, {h})) & marks.keys():
            out |= dict.fromkeys(ids, r)
    return out


def shut_todos() -> dict[str, str]:
    """Id to why each closed todo is closed: its mark (done, wrong) or an automatic one (auto_done, auto_dropped,
    auto_stale); a group's for each of its todos. Closed todos leave the due list, the recaps and the resolve pass."""
    marks, same = closed_todos(), same_todos()
    out = {i: "auto_" + r["kind"] for i, r in auto_marks().items() if r["kind"] in CLOSE}
    groups = _groups(same)
    for i, m in marks.items():
        for k in groups.get(same.get(i, i), {i}):
            out[k] = marks.get(k, m)
    return out


def auto_view(r: dict | None) -> dict | None:
    """An automatic mark as the pages show it: why, and the sentence it rests on (src, its start at, its id), who said
    it, the model and when it judged."""
    return r and {"kind": r["kind"], "reason": r["reason"], "conv": r["src"], "at": r["at_said"], "sentence": r["sentence"],
                  "speaker": r["speaker"], "quote": r["quote"], "model": r["model"], "judged_at": r["at"]}


def done_hints() -> dict[str, dict]:
    """Todo id to a sentence that suggests it is done ({conv, at, quote…}; todo_auto hints): shown, never a mark."""
    return {i: auto_view(r) for i, r in auto_marks().items() if r["kind"] == "hint"}


def add_auto(rows: list[dict]) -> list[dict]:
    """Keep what todo_auto.py found (todo_auto rows, without undone_at), the rows it took. Never over a mark by hand; a
    quote already kept (undone too) is not kept again, and after an undo of the group's a todo closes only on a quote said
    later than the one undone; stale only once."""
    took = []
    with tx() as c:
        marks, same = closed_todos(), same_todos()
        for r in rows:
            ids = group_of(r["todo"], same)
            if ids & marks.keys():
                continue
            q = ",".join("?" * len(ids))
            had = c.execute(f"SELECT kind, at_said, undone_at FROM todo_auto WHERE todo IN ({q}) AND kind != 'seen'", (*ids,)).fetchall()
            if r["kind"] == "stale" and any(k == "stale" for k, _, _ in had):
                continue
            if r["kind"] in ("done", "dropped") and any(u and a and a >= (r.get("at_said") or "") for k, a, u in had if k != "stale"):
                continue
            cur = c.execute("INSERT OR IGNORE INTO todo_auto VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)",
                            (r["todo"], r["todo"].split(":", 1)[0], r["kind"], r.get("reason") or "", *(r.get(k) for k in (
                                "src", "sentence", "at_said", "speaker", "quote", "model")), r.get("at") or dt.datetime.now().isoformat(timespec="seconds")))
            if cur.rowcount:
                took.append(r)
    return took


def undo_auto(id: str) -> int:
    """The undo of the automatic marks of id's group (closing ones and hints): the rows stay, undone now. How many."""
    ids = group_of(resolve_todo(id))
    with tx() as c:
        return c.execute(f"UPDATE todo_auto SET undone_at = ? WHERE todo IN ({','.join('?' * len(ids))}) AND undone_at IS NULL AND kind != 'seen'",
                         (dt.datetime.now().isoformat(timespec="seconds"), *ids)).rowcount


def merge_same(ids: list[str], model: str | None = None):
    """These todos are one: their groups become one, its head the first said (the smallest id: conversation, then time)."""
    with tx() as c:
        same = same_todos()
        heads = {same.get(i, i) for i in ids}
        groups = _groups(same)
        all_ids = set(ids).union(*(groups.get(h, {h}) for h in heads))
        head = min(all_ids)
        now = dt.datetime.now().isoformat(timespec="seconds")
        c.executemany("INSERT OR REPLACE INTO todo_same VALUES (?, ?, ?, ?)", [(i, head, model, now) for i in all_ids if i != head and same.get(i) != head])
        c.execute("DELETE FROM todo_same WHERE id = ?", (head,))


def move_todos(c: sqlite3.Connection, ids: dict[str, str]):
    """Todos given new ids (a merge, a split; old to new): their automatic marks and groups follow."""
    for old, new in ids.items():
        c.execute("UPDATE todo_auto SET todo = ?, conv = ? WHERE todo = ?", (new, new.split(":", 1)[0], old))
        c.execute("UPDATE todo_same SET id = ? WHERE id = ?", (new, old))
        c.execute("UPDATE todo_same SET head = ? WHERE head = ?", (new, old))


def todos_since(lo: str, hi: str) -> list[tuple[dict, str, dict]]:
    """(conversation, id, todo) of the done summaries of the conversations started in [lo, hi), the newest first."""
    out = []
    for r in conn().execute("SELECT c.*, s.body FROM conversations c JOIN summaries s ON s.conversation = c.id"
                            " WHERE c.start >= ? AND c.start < ? AND s.status = 'done' ORDER BY c.start DESC", (lo, hi)):
        conv, ts = _conversation(r), json.loads(r["body"]).get("todos") or []
        out += [(conv, i, t) for i, t in zip(todo_ids(conv["id"], ts), ts)]
    return out


def sources(ids: set[str]) -> list[dict]:
    """Where each todo of a group was said, the first first: {id, conv, at, quote, title, start}."""
    out = []
    for i in sorted(ids):
        cid = i.split(":", 1)[0]
        if (t := todo(i)) is not None and (c := conversation(cid)):
            out.append({"id": i, "conv": cid, "at": t.get("at"), "quote": t.get("quote"), "title": (summary(cid) or {}).get("title"), "start": c["start"]})
    return out


def mark_todos(ids: list[str], mark: str | None):
    """Mark these todos done or wrong; None drops their marks (the undo)."""
    ids = [resolve_todo(i) for i in ids]
    with tx() as c:
        if mark is None:
            c.executemany("DELETE FROM todo_marks WHERE id = ?", [(i,) for i in ids])
        else:
            now = dt.datetime.now().isoformat(timespec="seconds")
            c.executemany("INSERT OR REPLACE INTO todo_marks VALUES (?, ?, ?, ?)", [(i, i.split(":", 1)[0], mark, now) for i in ids])


def preserve_todos(conv: str, old: list[dict], new: list[dict], c: sqlite3.Connection) -> list[dict]:
    """Pin a uniquely matched action to its old ID; keep unmatched marked actions unchanged. Marks never move.
    Text, else quote, must match uniquely on both sides with the same owner/recipient. New actions get fresh IDs,
    so a removed action's ID (including a cached recap's) cannot be reused by another action. A mark here is one by
    hand, an automatic one (todo_auto: its evidence and undo stay shown) or a group of the same (todo_same)."""
    marks = {r[0] for r in c.execute("SELECT id FROM todo_marks WHERE conv = ? UNION SELECT todo FROM todo_auto WHERE conv = ? AND kind != 'seen'"
                                     " UNION SELECT id FROM todo_same UNION SELECT head FROM todo_same", (conv, conv))
             if r[0].split(":", 1)[0] == conv}
    before = list(zip(todo_ids(conv, old), old))
    after = [{k: v for k, v in t.items() if k not in ("id", "mark")} for t in new]
    used = set()
    for id, t in before:
        matches = []
        for key in ("text", "quote"):
            def same(n):
                return t.get(key) and n.get(key) == t[key] and all(n.get(k) == t.get(k) for k in ("owner", "to"))
            matches = [i for i, n in enumerate(new) if same(n)]
            if len(matches) == 1 and sum(bool(same(n)) for n in old) == 1:
                break
            matches = []
        if matches and matches[0] not in used:
            after[matches[0]]["id"] = id
            used.add(matches[0])
        elif id in marks:
            after.append({**t, "id": id})
    reserved = marks | {i for i, _ in before}
    for t in after:
        if "id" not in t:
            id = f"{conv}:{secrets.token_hex(16)}"
            while id in reserved:
                id = f"{conv}:{secrets.token_hex(16)}"
            t["id"] = id
        reserved.add(t["id"])
    return after


def rename_todos(conv: str, frm: str, to: str, c: sqlite3.Connection) -> dict:
    """Apply an authorized full-label rename immediately; record changed fields by pinned ID for merge-safe undo."""
    s, changed = summary(conv), {}
    if not s or not s.get("todos"):
        return changed
    for id, t in zip(todo_ids(conv, s["todos"]), s["todos"]):
        t["id"] = id
        fields = {k: t[k] for k in ("owner", "to") if t.get(k) == frm}
        if fields:
            changed[id] = fields
            t.update({k: to for k in fields})
    put_summary(s, c)
    return changed


def undo_todo_rename(conv: str, changed: dict, to: str, c: sqlite3.Connection):
    s = summary(conv)
    if not s or not changed:
        return
    for id, t in zip(todo_ids(conv, s.get("todos") or []), s.get("todos") or []):
        for k, value in changed.get(id, {}).items():
            if t.get(k) == to:
                t[k] = value
    put_summary(s, c)


def todo_view(conv: dict, s: dict, i: str, t: dict, closed: dict, al: dict, auto: dict) -> dict:
    """A todo as the pages show it: with its id and mark, the sentence it came from, whom it is to (an alias as its
    person; none given: the others in the conversation), the conversation's title and start, and its automatic mark
    (auto: auto_marks'): a hint as done_hint, one that closes it as auto."""
    to, a = al.get(t.get("to"), t.get("to")), auto.get(i)
    return {"id": i, "mark": closed.get(i), "done_hint": auto_view(a) if a and a["kind"] == "hint" else None,
            "auto": auto_view(a) if a and a["kind"] in CLOSE else None, "conv": conv["id"], "text": t.get("text"), "to": t.get("to"),
            **{k: t.get(k) for k in ("due", "due_date", "due_certainty", "at", "quote")}, "title": s.get("title"), "start": conv["start"],
            "with": [to] if to else [al.get(p, p) for p in conv["participants"] if p not in ("我", "S?")]}


def due_todos(day: str) -> list[dict]:
    """My todos due on day (YYYY-MM-DD) or before and not closed, oldest due first, each with its age_days past due and
    stale: past due over 7 days, over 3 for a due said as the same or the next day (SAME_DAY). Only summaries from prompt
    v8 on date them. Not closed: no mark, none automatic that closes it (shut_todos). Todos merged as one (todo_same)
    are one, the newest said with a due (a due put off is the one that counts), with sources: where each was said."""
    closed, shut, al, auto, same, newest = closed_todos(), shut_todos(), aliases(), auto_marks(), same_todos(), {}
    for r in conn().execute("SELECT c.*, s.body FROM summaries s JOIN conversations c ON c.id = s.conversation"
                            " WHERE s.prompt_version >= 8 AND s.status = 'done'"):
        conv, s = _conversation(r), json.loads(r["body"])
        todos = s.get("todos") or []
        for i, t in zip(todo_ids(conv["id"], todos), todos):
            said = t.get("at") or conv["start"]
            if t.get("owner") == "我" and t.get("due_date") and i not in shut and said > newest.get(h := same.get(i, i), ("",))[0]:
                newest[h] = (said, conv, s, i, t)
    out = []
    for h, (_, conv, s, i, t) in newest.items():
        if t["due_date"] <= day:
            age = (dt.date.fromisoformat(day) - dt.date.fromisoformat(t["due_date"])).days
            out.append({**todo_view(conv, s, i, t, closed, al, auto), "age_days": age,
                        "stale": age > (3 if any(w in (t.get("due") or "") for w in SAME_DAY) else 7),
                        **({"sources": sources(group_of(h, same))} if h in same.values() else {})})
    return sorted(out, key=lambda t: (t["due_date"], t["conv"]))


def auto_todos(since: str) -> list[dict]:
    """The todos (anyone's) closed automatically since then and not undone, one per group, the last judged first: as the
    due list has them (todo_view) with their owner, and with sources when merged."""
    closed, al, auto, same, out = closed_todos(), aliases(), auto_marks(), same_todos(), {}
    for r in auto.values():
        i = r["todo"]
        if r["kind"] in CLOSE and r["at"] >= since and (h := same.get(i, i)) not in out and (t := todo(i)) is not None:
            c = conversation(i.split(":", 1)[0])
            out[h] = {**todo_view(c, summary(c["id"]) or {}, i, t, closed, al, auto), "owner": t.get("owner")}
            if len(g := group_of(i, same)) > 1:
                out[h]["sources"] = sources(g)
    return sorted(out.values(), key=lambda v: v["auto"]["judged_at"], reverse=True)


def auto_closed_on(day: str) -> int:
    """How many todos (groups) were closed automatically on day (YYYY-MM-DD) and stay so."""
    return len({(r["todo"], r["kind"], r["at"]) for r in auto_marks().values() if r["kind"] in CLOSE and r["at"][:10] == day})


# voices, apart pins, people bank, aliases, name hints

# not used: a row written through these (a merge, a split, late) is not known to be free of music (sounds.verified)
V_COLS = ("conv", "label", "device", "n", "speech_s", "k", "e", "clip", "clip_start", "clip_end", "clip_text", "level")
# a voice of the live pipeline (a recorder's or an import's conversation), not a history one (device: its microphone)
LIVE_VOICE = "(voices.device = 'live' OR voices.device = (SELECT c.device FROM conversations c WHERE c.id = voices.conv))"


def voices() -> list[dict]:
    """Every voice with a voiceprint; live: LIVE_VOICE."""
    return [{k: r[k] for k in V_COLS if r[k] is not None} | {"e": vec(r["e"]), "live": bool(r["live"])}
            for r in conn().execute(f"SELECT *, {LIVE_VOICE} AS live FROM voices WHERE e IS NOT NULL")]


def voiced_conversations() -> set[str]:
    return {r[0] for r in conn().execute("SELECT DISTINCT conv FROM voices")}


def insert_voices(c: sqlite3.Connection, vs: list[dict]):
    c.executemany(f"INSERT OR REPLACE INTO voices ({','.join(V_COLS)}) VALUES ({','.join('?' * len(V_COLS))})",
                  [tuple(blob(v[k]) if k == "e" and v.get(k) is not None else v.get(k) for k in V_COLS) for v in vs])


def apart() -> set[tuple[str, str]]:
    return {(r[0], r[1]) for r in conn().execute("SELECT voice, grp FROM apart")}


def people() -> dict[str, tuple[int, np.ndarray]]:
    """name: (sentences that taught it, its voiceprints k x dim: bank.samples; not made yet for these n: the mean)."""
    out = {}
    for name, n, e, sn, s in conn().execute("SELECT p.name, p.n, p.e, s.n, s.e FROM people p LEFT JOIN people_samples s ON s.name = p.name"):
        m = vec(e)
        out[name] = (n, vec(s).reshape(-1, len(m)) if sn == n else m[None])
    return out


def aliases() -> dict[str, str]:
    return {r[0]: r[1] for r in conn().execute("SELECT alias, name FROM aliases")}


def terms() -> list[str]:
    """The 热词和术语 the owner keeps (names, products, jargon), the latest set first."""
    return [r[0] for r in conn().execute("SELECT term FROM terms ORDER BY at DESC, term")]


WORD_MAX = 30  # characters a term or hotword has at most
HOTWORDS_S = 10  # db.hotwords read again after this: each ASR window and summary asks, it reads every conversation (20 ms at 20k)


def word(w: str) -> str:
    """A term or name as the prompts and engines get it: no newlines or control characters; "" when longer than WORD_MAX."""
    w = "".join(ch for ch in w if ch.isprintable()).strip()
    return w if len(w) <= WORD_MAX else ""


def hotwords() -> list[str]:
    """What the ASR engines listen for and the prompts spell by, the most recently used first: the terms (by when each
    was set) and the names of the people bank but 我 (by the last conversation each was in), each a word(); kept on
    the tenant for HOTWORDS_S (a term set drops it at once)."""
    cache = tenant.T().hotwords
    if time.monotonic() - cache["at"] < HOTWORDS_S:
        return cache["words"]
    last = dict(conn().execute("SELECT j.value, max(c.start) FROM conversations c, json_each(c.participants) j GROUP BY j.value"))
    at = {}
    for w, t in [(r[0], last.get(r[0]) or "") for r in conn().execute("SELECT name FROM people WHERE name != '我'")] + \
            list(conn().execute("SELECT term, at FROM terms")):
        if w := word(w):
            at[w] = max(t, at.get(w, ""))
    cache.update(at=time.monotonic(), words=sorted(at, key=lambda w: (at[w], w), reverse=True))
    return cache["words"]


def name_hints(conv_id: str | None = None) -> dict[str, dict]:
    """By conversation: one's, or every one's."""
    q = "SELECT conv, body FROM name_hints" + (" WHERE conv = ?" if conv_id else "")
    return {r[0]: json.loads(r[1]) for r in conn().execute(q, (conv_id,) if conv_id else ())}


def put_name_hints(h: dict, c: sqlite3.Connection | None = None):
    (c or conn()).execute("INSERT OR REPLACE INTO name_hints VALUES (?, ?)", (h["conv"], json.dumps(h, ensure_ascii=False)))


def profile(name: str) -> dict | None:
    r = conn().execute("SELECT body FROM profiles WHERE name = ?", (name,)).fetchone()
    return json.loads(r[0]) if r else None


def put_profile(p: dict):
    p = resolve_references(p)
    conn().execute("INSERT OR REPLACE INTO profiles VALUES (?, ?)", (p["name"], json.dumps(p, ensure_ascii=False)))


def resolve_references(value):
    """A profile call can finish after a merge; canonicalize its structured source citations on write."""
    if isinstance(value, list):
        return [resolve_references(x) for x in value]
    if isinstance(value, dict):
        return {k: resolve_conversation(v) if k in ("conv", "conversation") and isinstance(v, str)
                else resolve_references(v) for k, v in value.items()}
    return value


# pieces and state

def kv(key: str):
    r = conn().execute("SELECT value FROM kv WHERE key = ?", (key,)).fetchone()
    return json.loads(r[0]) if r else None


def put_kv(key: str, value, c: sqlite3.Connection | None = None):
    (c or conn()).execute("INSERT OR REPLACE INTO kv VALUES (?, ?)", (key, json.dumps(value, ensure_ascii=False)))


def bump_kv(key: str, c: sqlite3.Connection | None = None) -> int:
    """Add one to a counter in kv (absent counts as 0) and return it."""
    n = (kv(key) or 0) + 1
    put_kv(key, n, c)
    return n


def stale_recaps(days, c: sqlite3.Connection | None = None):
    """Mark each day's cached recap stale (it is redone once its summaries are in) and bump its revision."""
    for day in days:
        if recap := kv(f"recap:{day}"):
            put_kv(f"recap:{day}", {**recap, "stale": True}, c)
            bump_kv(f"recap_revision:{day}", c)


# device log and status history

def put_device_log(device: str, events: list[dict]):
    """A record sent again replaces the one kept: the same one from a retry, or a new one after the recorder's log was
    erased and its seq started over."""
    with tx() as c:
        c.executemany("INSERT OR REPLACE INTO device_log VALUES (?, ?, ?, ?, ?)",
                      [(device, e["src"], e["seq"], e["at"], json.dumps(e["data"], ensure_ascii=False)) for e in events])


def first_bind(device: str) -> int:
    """When this store first had the device (unix ms): its audio from then on is this person's, whichever of their phones
    sends it later (GET /api/coverage). Kept as kv first_bind:<d> the first time it is asked (that GET, or a phone's
    connect event in POST /api/device-log), and never changed after: neither an unbind nor another bind moves it. Then:
    its first app connect event (the apps log one only for the recorder they are bound to; they send no bind of their
    own), else its first piece (a device from before the apps logged; a piece's time can be a recorder's unset clock).
    With neither: now, not kept (a connect sent after this GET, from before it, still sets it)."""
    if (v := kv(f"first_bind:{device}")) is not None:
        return v
    c = conn()
    at = c.execute("""SELECT at FROM device_log WHERE device = ? AND src != 'rec' AND at IS NOT NULL
                        AND json_extract(data, '$.kind') = 'connect' ORDER BY at LIMIT 1""", (device,)).fetchone()
    v = (ms(at[0]) if at else
         c.execute("SELECT min(start_ms) FROM pieces WHERE device = ?", (device,)).fetchone()[0])
    if v is None:
        return int(time.time() * 1000)
    c.execute("INSERT OR IGNORE INTO kv VALUES (?, ?)", (f"first_bind:{device}", json.dumps(v)))  # a racing first one stays
    return kv(f"first_bind:{device}")


def device_log(device: str, lo: str, hi: str | None = None) -> list[dict]:
    """Events at [lo, hi) (no upper bound when hi is None), and the recorder's undated records between its dated ones
    before and after the range (a boot that ended before any phone set its clock), unsorted."""
    q = """SELECT * FROM device_log WHERE device = :d AND (at >= :lo AND (:hi IS NULL OR at < :hi) OR at IS NULL AND src = 'rec'
             AND seq > coalesce((SELECT max(seq) FROM device_log WHERE device = :d AND src = 'rec' AND at < :lo), -1)
             AND seq < coalesce((SELECT min(seq) FROM device_log WHERE device = :d AND src = 'rec' AND at >= :hi), 1 << 62))"""
    return [{**dict(r), "data": json.loads(r["data"])} for r in conn().execute(q, {"d": device, "lo": lo, "hi": hi})]


def phone_spans(lo: str, hi: str, device: str | None = None) -> list[dict]:
    """What the phone apps said of their microphone while recording with it (Slicer in both apps), the spans that
    overlap [lo, hi), oldest first: {device, kind, reason, from, to}. kind mic: it heard nothing (reason: call, other_app
    (Android), interrupted (iOS: a call or another app), route, system); media: the phone played media aloud. A span ends at its closing event or at the app's next
    launch (the process died meanwhile: what came after is unknown); to None: still open."""
    # shortcut: a span opened over a day before lo is not seen; look further back if gaps that long turn up
    since = (dt.datetime.fromisoformat(lo) - dt.timedelta(days=1)).isoformat()
    rows = conn().execute("""SELECT device, src, at, data FROM device_log WHERE src != 'rec' AND at >= ? AND at < ?
                               AND json_extract(data, '$.kind') IN ('mic_lost', 'mic_back', 'media_on', 'media_off', 'launch')
                             ORDER BY at, seq""", (since, hi))
    pairs = {"mic_lost": ("mic", True), "mic_back": ("mic", False), "media_on": ("media", True), "media_off": ("media", False)}
    open_, out = {}, []
    for d, src, at, data in rows:
        e = json.loads(data)
        for (s, kind), x in list(open_.items()):  # a launch ends both of that install's; a close or a new open ends its own
            if s == src and (e["kind"] == "launch" or pairs[e["kind"]][0] == kind):
                x["to"] = at
                del open_[s, kind]
        if e["kind"] in pairs and pairs[e["kind"]][1]:
            kind = pairs[e["kind"]][0]
            open_[src, kind] = x = {"device": d, "kind": kind, "reason": e.get("reason"), "from": at, "to": None}
            out.append(x)
    return [x for x in out if (device is None or x["device"] == device) and (x["to"] is None or x["to"] > lo)]


def upgrades(device: str, lo: str) -> list[dict]:
    """The firmware updates begun since lo, oldest first: an app's "dfu" events (DfuLog in the apps: start, boot, send,
    progress, done or fail, back) joined with the recorder's own DFU record (lr_log.h 21) and the BOOT records around it
    (b: the firmware's hash), or a DFU no app logged (lr_dfu.py, lr.sh flash, apps before 1.4.1). from/to: the app's
    revisions, else the BOOTs' hashes; ms: start to done or fail, else to the next BOOT; via: the bootloader the recorder
    went to (ota, usb); ok None: no end and no BOOT yet, or with no app, a BOOT on the same firmware (a failed update or
    the same one again: the recorder's records cannot tell)."""
    def boot(seq, before):  # the recorder's BOOT before or after its record seq: when, and the firmware's hash
        r = conn().execute(f"""SELECT at, json_extract(data, '$.b') FROM device_log WHERE device = ? AND src = 'rec'
                                 AND json_extract(data, '$.code') & 127 = 1 AND seq {'<' if before else '>'} ?
                               ORDER BY seq {'DESC' if before else ''} LIMIT 1""", (device, seq)).fetchone()
        return r and (r[0], f"{r[1] & 0xFFFFFFF:07x}{'+' if r[1] >> 28 & 1 else ''}" if r[1] & 0xFFFFFFF else None)
    ms = lambda a, b: round((dt.datetime.fromisoformat(b) - dt.datetime.fromisoformat(a)).total_seconds() * 1000)
    rows = conn().execute("""SELECT src, seq, at, data FROM device_log WHERE device = ? AND at >= ?
                               AND (src = 'rec' AND json_extract(data, '$.code') & 127 = 21
                                    OR src != 'rec' AND json_extract(data, '$.kind') = 'dfu') ORDER BY at, seq""", (device, lo))
    out = []
    for src, seq, at, data in rows:
        d = json.loads(data)
        if src == "rec":  # the update an app began up to 2 min before, else one no app logged
            u = next((u for u in reversed(out) if u["app"] and "dfu" not in u and ms(u["at"], at) < 120_000), None)
            if not u:
                out.append(u := {"at": at, "app": False, "from": None, "to": None, "ms": None, "ok": None, "why": None})
            old, new = boot(seq, True), boot(seq, False)
            u.update({"dfu": at, "via": {0xA8: "ota", 0x57: "usb"}.get(d["x"]), "boot": new and new[0],
                      "from": u["from"] or old and old[1], "to": u["to"] or new and new[1]})
            if new and new[0] and u["ms"] is None:  # a BOOT no phone could date: no time
                u["ms"] = ms(u["at"], new[0])
            if new and u["ok"] is None and u["app"]:  # no word from the app yet: the revision it booted
                u["ok"] = new[1] == (u["to"] or "").rsplit("-", 1)[-1]
            elif new and not u["app"] and new[1] != (old and old[1]):
                u["ok"] = True
            elif new and not u["app"]:
                u["why"] = "重启后版本没变"
        elif d.get("step") == "start":
            out.append({"at": at, "app": True, "src": src, "from": d.get("from"), "to": d.get("to"), "ms": None, "ok": None,
                        "why": None})
        elif u := next((u for u in reversed(out) if u.get("src") == src), None):  # none: begun before lo
            if d.get("step") in ("done", "fail"):
                u.update(ms=d.get("ms"), ok=d["step"] == "done")
            if d.get("step") == "fail":
                u.update(why=d.get("error"), stage=d.get("stage"), pct=d.get("pct"))
            if d.get("step") == "back":
                u.update(back_ms=d.get("ms"), fw=d.get("fw"))
                if u["ok"] and not d.get("ok"):
                    u.update(ok=False, why=f"升级后固件是 {d.get('fw')}，不是 {u['to']}")
    return out


def add_device_status(device: str, at: str, body: dict):
    conn().execute("INSERT INTO device_status VALUES (?, ?, ?)", (device, at, json.dumps(body, ensure_ascii=False)))


def device_statuses(device: str, lo: str, hi: str | None = None) -> list[dict]:
    return [{**json.loads(r[1]), "at": r[0]} for r in conn().execute(
        "SELECT at, body FROM device_status WHERE device = ? AND at >= ? AND (? IS NULL OR at < ?) ORDER BY at", (device, lo, hi, hi))]


def device_status(device: str) -> dict | None:
    """The newest one."""
    r = conn().execute("SELECT at, body FROM device_status WHERE device = ? ORDER BY at DESC LIMIT 1", (device,)).fetchone()
    return {**json.loads(r[1]), "at": r[0]} if r else None


# what the ASR and LLM calls took

def add_call(kind: str, engine: str, device: str | None, ms: int, error: str | None = None, audio_s: float | None = None,
             sent_s: float | None = None, prompt_tokens: int | None = None, completion_tokens: int | None = None):
    if tenant.current.get(None) is None:  # a script on a read-only copy (db.conn replaced), a test without a store: no ledger
        return
    conn().execute("INSERT INTO calls VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                   (dt.datetime.now().isoformat(timespec="milliseconds"), kind, engine, device, ms, error, audio_s, sent_s,
                    prompt_tokens, completion_tokens))


def calls(lo: str) -> list[dict]:
    """Since lo, by kind and engine: calls, failures (by HTTP code or exception class), ms (median, 90th percentile of the
    answered ones), audio hours sent, tokens."""
    out = {}
    for r in conn().execute("SELECT * FROM calls WHERE at >= ? ORDER BY at", (lo,)):
        c = out.setdefault((r["kind"], r["engine"]), {"kind": r["kind"], "engine": r["engine"], "n": 0, "failed": {}, "ms": [],
                                                      "sent_h": 0.0, "prompt_tokens": 0, "completion_tokens": 0})
        c["n"] += 1
        if r["error"]:
            why = re.search(r"\b[45]\d\d\b", r["error"])
            why = why[0] if why else r["error"].split(":")[0]
            c["failed"][why] = c["failed"].get(why, 0) + 1
        else:
            c["ms"].append(r["ms"])
        c["sent_h"] += (r["sent_s"] or 0) / 3600
        c["prompt_tokens"] += r["prompt_tokens"] or 0
        c["completion_tokens"] += r["completion_tokens"] or 0
    for c in out.values():
        ms = sorted(c.pop("ms"))
        c.update(ms50=ms[len(ms) // 2] if ms else None, ms90=ms[int(len(ms) * 0.9)] if ms else None, sent_h=round(c["sent_h"], 2))
    return sorted(out.values(), key=lambda c: (c["kind"], c["engine"]))


def add_balance(provider: str, cny: float):
    conn().execute("INSERT INTO balances VALUES (?, ?, ?)", (dt.datetime.now().isoformat(timespec="seconds"), provider, cny))


def balance(provider: str, days: int = 7) -> dict | None:
    """The newest balance, what went out a day over the last `days` (top-ups left out) and the days it lasts at that."""
    lo = (dt.datetime.now() - dt.timedelta(days=days)).isoformat()
    rs = conn().execute("SELECT at, cny FROM balances WHERE provider = ? AND at >= ? ORDER BY at", (provider, lo)).fetchall()
    if not rs:
        return None
    spent = sum(max(0.0, a[1] - b[1]) for a, b in zip(rs, rs[1:]))
    span = (dt.datetime.fromisoformat(rs[-1][0]) - dt.datetime.fromisoformat(rs[0][0])).total_seconds() / 86400
    per_day = spent / span if span >= 0.5 else None  # half a day at least: an hour's step says little
    return {"at": rs[-1][0], "cny": rs[-1][1], "per_day": per_day and round(per_day, 2),
            "days_left": round(rs[-1][1] / per_day, 1) if per_day else None}
