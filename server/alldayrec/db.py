"""The server's store: one SQLite file per tenant (tenant.py), the current tenant's. Audio (uploaded pieces, voice
clips) stays on disk; the passes trace stays a jsonl log. One connection per thread and file (the summary and speaker
work runs in threads, shared by the tenants), WAL so reads never wait for a write; every multi-step change is one `tx()`.
"""
import bisect
import datetime as dt
import hashlib
import json
import logging
import os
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
CREATE TABLE IF NOT EXISTS contacts (          -- pure-text contact directory (zero biometrics; survives voiceprint wipe)
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL UNIQUE,
    aliases TEXT NOT NULL DEFAULT '[]',
    profile_body TEXT,
    notes TEXT NOT NULL DEFAULT '',
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS voiceprint_vault (  -- isolated biometric embeddings (ReDimNet2 B6, 1 vote per source_conv_id)
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    contact_id TEXT REFERENCES contacts(id) ON DELETE SET NULL,
    name TEXT,
    role TEXT NOT NULL CHECK (role IN ('owner', 'other', 'ignored')),
    model_version TEXT NOT NULL DEFAULT 'redimnet2-b6',
    embedding_f16 BLOB NOT NULL,
    source_conv_id TEXT,
    quality_score REAL NOT NULL DEFAULT 1.0,
    created_at TEXT NOT NULL,
    expires_at TEXT,
    last_matched_at TEXT);
CREATE INDEX IF NOT EXISTS voiceprint_vault_contact ON voiceprint_vault(contact_id, role, model_version);
CREATE INDEX IF NOT EXISTS voiceprint_vault_conv ON voiceprint_vault(source_conv_id);
CREATE INDEX IF NOT EXISTS voiceprint_vault_role_model ON voiceprint_vault(role, model_version);
CREATE INDEX IF NOT EXISTS voiceprint_vault_expires ON voiceprint_vault(expires_at) WHERE expires_at IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS voiceprint_vault_one_vote
    ON voiceprint_vault(COALESCE(name, ''), role, model_version, source_conv_id)
    WHERE source_conv_id IS NOT NULL AND role != 'ignored';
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
CREATE TABLE IF NOT EXISTS conversation_audio (  -- seal.py: per-conversation sealed Opus objects (O(1) delete friendly)
    conv_id TEXT NOT NULL, part INTEGER NOT NULL DEFAULT 0, device TEXT,
    start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL,
    path TEXT NOT NULL, size INTEGER NOT NULL, sha256 TEXT,
    codec TEXT NOT NULL DEFAULT 'opus', created_at TEXT NOT NULL,
    PRIMARY KEY (conv_id, part));
CREATE INDEX IF NOT EXISTS conversation_audio_range ON conversation_audio(device, start_ms, end_ms);
CREATE INDEX IF NOT EXISTS conversation_audio_path ON conversation_audio(path);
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
CREATE TABLE IF NOT EXISTS curations (       -- curator.py: S1 Curator Agent decisions, tool traces and applied splits
    id INTEGER PRIMARY KEY, conv TEXT NOT NULL, device TEXT, at TEXT NOT NULL,
    mode TEXT NOT NULL, curated_depth INTEGER NOT NULL DEFAULT 0,
    action TEXT NOT NULL,                    -- summary action: extract | keep_and_highlight | dismiss
    spans TEXT NOT NULL,                     -- JSON list of validated per-span decisions
    applied_cuts TEXT NOT NULL,              -- JSON list of ISO cut timestamps applied (empty when not split)
    parts TEXT NOT NULL,                     -- JSON list of resulting conversation IDs (empty when not split)
    tool_trace TEXT NOT NULL,                -- JSON list of read-only tool calls and compact outputs
    reason TEXT NOT NULL DEFAULT '',
    model TEXT, prompt_version INTEGER,
    unsplit_at TEXT);                        -- non-NULL: rolled back via unsplit_curation()
CREATE INDEX IF NOT EXISTS curations_conv ON curations(conv);
CREATE TABLE IF NOT EXISTS episodes (        -- episodes.py: L2 logical sessions grouping same-session interrupted/resumed L1 segments
    id TEXT PRIMARY KEY,
    device TEXT,
    start TEXT NOT NULL,
    end TEXT NOT NULL,
    participants TEXT NOT NULL,              -- JSON list of union participants
    speech_s REAL NOT NULL DEFAULT 0,
    sentences INTEGER NOT NULL DEFAULT 0,
    status TEXT NOT NULL DEFAULT 'active',   -- active | unmerged
    summary TEXT NOT NULL,                   -- JSON unified summary (title, summary, topics, deduplicated todos/decisions, etc.)
    cut_markers TEXT NOT NULL DEFAULT '[]',  -- JSON list of interruption / >5 min silence gap markers between consecutive members
    reason TEXT NOT NULL DEFAULT '',
    model TEXT,
    prompt_version INTEGER,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    unmerged_at TEXT);                       -- non-NULL: rolled back via unmerge_episode()
CREATE INDEX IF NOT EXISTS episodes_start ON episodes(start);
CREATE INDEX IF NOT EXISTS episodes_status_start ON episodes(status, start);
CREATE TABLE IF NOT EXISTS episode_members ( -- episodes.py: ordered L1 conversations belonging to an L2 episode
    episode_id TEXT NOT NULL,
    conv_id TEXT NOT NULL,
    ord INTEGER NOT NULL,
    PRIMARY KEY (episode_id, conv_id));
CREATE INDEX IF NOT EXISTS episode_members_conv ON episode_members(conv_id);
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
CREATE TABLE IF NOT EXISTS todo_gate (       -- todo_gate.py: admission gate metadata per todo (todo_ids), never deletes raw todo
    todo TEXT PRIMARY KEY, conv TEXT NOT NULL,
    decision TEXT NOT NULL CHECK (decision IN ('keep', 'fold')),
    l0_rule TEXT,                            -- NULL or l0_due_now | l0_same_conv_dup | l0_cross_conv_repeat
    horizon TEXT, status TEXT, audience TEXT, relation TEXT, specificity TEXT,
    reason TEXT NOT NULL DEFAULT '',
    model TEXT, prompt_version INTEGER,
    fail_open INTEGER NOT NULL DEFAULT 0,
    judged_at TEXT NOT NULL,
    restored_at TEXT);                       -- non-NULL: owner restored a folded todo back to main list
CREATE INDEX IF NOT EXISTS todo_gate_conv ON todo_gate(conv);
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
    at TEXT NOT NULL, kind TEXT NOT NULL,     -- kind: final, draft (ASR); summary, split, curate, curate_sentinel, hints, profile, recap, resolve, todo_gate, live, ask (LLM)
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
CREATE TABLE IF NOT EXISTS perf_client (      -- sanitized web & WebView profiling (perf.ingest_client), kept perf.KEEP_DAYS
    at TEXT NOT NULL, kind TEXT NOT NULL,     -- kind: load, nav, cache, api, longtask, avail, ws, webview, error
    source TEXT NOT NULL, platform TEXT NOT NULL,  -- source: web | app; platform: ios | android | web
    app_ver TEXT NOT NULL, route TEXT NOT NULL,    -- sanitized version and normalized route template
    name TEXT NOT NULL, ok INTEGER,           -- sub-event name; ok: 1 ok/complete, 0 fail/blank/timeout/error, NULL neutral
    ms REAL, data TEXT);                      -- primary ms duration; compact sanitized JSON details
CREATE INDEX IF NOT EXISTS perf_client_at ON perf_client(at);
CREATE INDEX IF NOT EXISTS perf_client_kind_at ON perf_client(kind, at);
"""

log = logging.getLogger(__name__)
_local = threading.local()  # .c: this thread's connection per file, .conv_cache: per-connection conversation interval index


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
    vault_new = conn().execute("SELECT 1 FROM sqlite_master WHERE name = 'voiceprint_vault'").fetchone() is None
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
    if "unsplit_at" not in {r[1] for r in conn().execute("PRAGMA table_info(curations)")}:
        conn().execute("ALTER TABLE curations ADD COLUMN unsplit_at TEXT")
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
    _migrate_contacts_and_vault(vault_new=vault_new)
    search_index.ensure_schema(conn())


_MAX_THREAD_CONNS = 8  # cap per-thread open SQLite connections (tests open one tmp DB per test)
_gen_lock = threading.Lock()
_path_generations: dict[str, int] = {}  # normalized abs path -> generation bumped by invalidate_path()


def _norm_path_key(path: Path | str) -> str:
    s = str(path)
    return s if s == ":memory:" else os.path.abspath(s)


def _file_inode(path: Path) -> tuple[int, int] | None:
    if str(path) == ":memory:":
        return None
    try:
        st = os.stat(path)
        return (st.st_dev, st.st_ino)
    except OSError:
        return None


def _close_cached_conn(path: Path) -> None:
    conns = getattr(_local, "c", None)
    meta = getattr(_local, "c_meta", None)
    if meta is not None:
        meta.pop(path, None)
    if conns and (old_conn := conns.pop(path, None)) is not None:
        cache = getattr(_local, "conv_cache", None)
        if cache:
            cache.pop(id(old_conn), None)
        try:
            old_conn.close()
        except sqlite3.Error:
            pass


def invalidate_path(path: Path | str) -> int:
    """Bump the generation for `path` and immediately close any cached handle on this thread.

    Worker threads holding stale connections to `path` detect the bumped generation (or changed inode)
    on their next `conn()` call (including when serving another tenant via piggyback sweep) and close them.
    """
    key = _norm_path_key(path)
    with _gen_lock:
        gen = _path_generations.get(key, 0) + 1
        _path_generations[key] = gen
    conns = getattr(_local, "c", None)
    if conns:
        for p in [p for p in list(conns) if _norm_path_key(p) == key]:
            _close_cached_conn(p)
    return gen


def close_thread():
    """Close all SQLite connections cached on this thread (for test teardown)."""
    conns = getattr(_local, "c", None)
    if conns:
        for p in list(conns):
            _close_cached_conn(p)
        conns.clear()
    meta = getattr(_local, "c_meta", None)
    if meta:
        meta.clear()
    cache = getattr(_local, "conv_cache", None)
    if cache:
        cache.clear()


def conn() -> sqlite3.Connection:
    """The current tenant's store, on this thread's connection to it."""
    path = tenant.T().db
    if not hasattr(_local, "c"):
        _local.c = {}
    if not hasattr(_local, "c_meta"):
        _local.c_meta = {}

    # Piggyback-sweep any invalidated connections on this thread so unmounted tenants do not leak FDs.
    if _path_generations and _local.c:
        for p, oc in list(_local.c.items()):
            if p == path or oc.in_transaction:
                continue
            p_key = _norm_path_key(p)
            cur_g = _path_generations.get(p_key, 0)
            if _local.c_meta.get(p, (0, None))[0] != cur_g:
                _close_cached_conn(p)

    key = _norm_path_key(path)
    cur_gen = _path_generations.get(key, 0)
    c = _local.c.get(path)
    if c is not None:
        conn_gen, conn_ino = _local.c_meta.get(path, (0, None))
        cur_ino = _file_inode(path)
        if conn_gen != cur_gen or (conn_ino is not None and cur_ino is not None and cur_ino != conn_ino):
            if not c.in_transaction:
                _close_cached_conn(path)
                c = None
    if c is None:
        while len(_local.c) >= _MAX_THREAD_CONNS:
            victim = next(((p, oc) for p, oc in _local.c.items() if not oc.in_transaction), None)
            if victim is None:
                break
            _close_cached_conn(victim[0])
        c = _local.c[path] = sqlite3.connect(path, isolation_level=None, timeout=30)  # autocommit outside tx()
        _local.c_meta[path] = (cur_gen, _file_inode(path))
        _functions(c)
        c.execute("PRAGMA journal_mode=WAL")
        c.execute("PRAGMA synchronous=NORMAL")
    return c


def _lower_contains(text: str | None, needle_lower: str) -> bool:
    return isinstance(text, str) and needle_lower in text.lower()


def _summary_contains(body: str | None, needle_lower: str) -> bool:
    if not body:
        return False
    try:
        summ = json.loads(body)
    except (TypeError, ValueError):
        return False
    return needle_lower in " ".join(search_index.summary_plain_parts(summ)).lower()


def _functions(c: sqlite3.Connection):
    """Row access and search()'s function, once per connection: redefining a function while a statement on the
    connection is still stepping fails."""
    c.row_factory = sqlite3.Row
    c.create_function("metadata_contains", 3, _metadata_contains, deterministic=True)
    c.create_function("local_match", 2, local_terms.matches, deterministic=True)
    c.create_function("metadata_contains", 2, _metadata_contains, deterministic=True)
    c.create_function("lower_contains", 2, _lower_contains, deterministic=True)
    c.create_function("summary_contains", 2, _summary_contains, deterministic=True)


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


def vec_f16(b: bytes | None) -> np.ndarray | None:
    return None if b is None else np.frombuffer(b, np.float16).astype(np.float32)


def blob_f16(e) -> bytes:
    return np.asarray(e, np.float16).tobytes()


_ANON_SPEAKER_RE = re.compile(r"S(\d+|\?)")


def contact_id_for_name(name: str) -> str:
    return "c_" + hashlib.sha256(name.strip().encode("utf-8")).hexdigest()[:16]


def ensure_contact(
    c: sqlite3.Connection,
    name: str,
    *,
    now: str | None = None,
    profile_body: str | None = None,
) -> str | None:
    clean = (name or "").strip()
    if not clean or clean == "我" or _ANON_SPEAKER_RE.fullmatch(clean):
        return None
    ts = now or dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")
    row = c.execute("SELECT id, profile_body FROM contacts WHERE name = ?", (clean,)).fetchone()
    if row is not None:
        if profile_body is not None and row[1] != profile_body:
            c.execute("UPDATE contacts SET profile_body = ?, updated_at = ? WHERE id = ?", (profile_body, ts, row[0]))
        return row[0]
    cid = contact_id_for_name(clean)
    alias_list = [r[0] for r in c.execute("SELECT alias FROM aliases WHERE name = ? ORDER BY alias", (clean,)).fetchall()]
    prof = profile_body
    if prof is None:
        pr = c.execute("SELECT body FROM profiles WHERE name = ?", (clean,)).fetchone()
        prof = pr[0] if pr else None
    c.execute(
        "INSERT OR IGNORE INTO contacts (id, name, aliases, profile_body, notes, created_at, updated_at) "
        "VALUES (?, ?, ?, ?, '', ?, ?)",
        (cid, clean, json.dumps(alias_list, ensure_ascii=False), prof, ts, ts),
    )
    r = c.execute("SELECT id FROM contacts WHERE name = ?", (clean,)).fetchone()
    return r[0] if r else cid


def sync_contact_aliases(c: sqlite3.Connection, name: str) -> None:
    clean = (name or "").strip()
    if not clean or clean == "我" or _ANON_SPEAKER_RE.fullmatch(clean):
        return
    cid = ensure_contact(c, clean)
    if cid is None:
        return
    alias_list = [r[0] for r in c.execute("SELECT alias FROM aliases WHERE name = ? ORDER BY alias", (clean,)).fetchall()]
    ts = dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")
    c.execute("UPDATE contacts SET aliases = ?, updated_at = ? WHERE id = ?", (json.dumps(alias_list, ensure_ascii=False), ts, cid))


def contacts() -> list[dict]:
    out = []
    for r in conn().execute("SELECT id, name, aliases, profile_body, notes, created_at, updated_at FROM contacts ORDER BY name"):
        try:
            al = json.loads(r[2]) if r[2] else []
        except (TypeError, ValueError):
            al = []
        try:
            pb = json.loads(r[3]) if r[3] else None
        except (TypeError, ValueError):
            pb = None
        out.append({
            "id": r[0],
            "name": r[1],
            "aliases": al,
            "profile": pb,
            "notes": r[4] or "",
            "created_at": r[5],
            "updated_at": r[6],
        })
    return out


def contact(name: str) -> dict | None:
    r = conn().execute(
        "SELECT id, name, aliases, profile_body, notes, created_at, updated_at FROM contacts WHERE name = ?",
        (name,),
    ).fetchone()
    if r is None:
        return None
    try:
        al = json.loads(r[2]) if r[2] else []
    except (TypeError, ValueError):
        al = []
    try:
        pb = json.loads(r[3]) if r[3] else None
    except (TypeError, ValueError):
        pb = None
    return {
        "id": r[0],
        "name": r[1],
        "aliases": al,
        "profile": pb,
        "notes": r[4] or "",
        "created_at": r[5],
        "updated_at": r[6],
    }


def _migrate_contacts_and_vault(*, vault_new: bool) -> None:
    """Idempotently backfill pure-text `contacts` once (gated by `kv['contacts_backfilled_v1']`) and
    losslessly migrate existing biometrics into `voiceprint_vault` when the table is newly created."""
    backfilled = bool(kv("contacts_backfilled_v1"))
    if backfilled and not vault_new:
        return
    ts = dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")
    with tx() as c:
        if not backfilled:
            known: set[str] = set()
            for (nm,) in c.execute("SELECT name FROM profiles").fetchall():
                known.add(nm)
            for (nm,) in c.execute("SELECT DISTINCT name FROM aliases").fetchall():
                known.add(nm)
            for (nm,) in c.execute("SELECT name FROM people").fetchall():
                known.add(nm)
            for (nm,) in c.execute("SELECT DISTINCT name FROM enrolled").fetchall():
                known.add(nm)
            for (ps,) in c.execute("SELECT participants FROM conversations").fetchall():
                try:
                    for nm in json.loads(ps) or []:
                        known.add(nm)
                except (TypeError, ValueError):
                    continue
            for (lb,) in c.execute("SELECT DISTINCT label FROM voices WHERE label IS NOT NULL").fetchall():
                known.add(lb)

            for nm in sorted(known):
                cid = ensure_contact(c, nm, now=ts)
                if cid is not None:
                    sync_contact_aliases(c, nm)
            put_kv("contacts_backfilled_v1", True, c)

        if not vault_new:
            return

        # Group existing enrolled ledger rows by (name, conv) -> 1 vote per source conversation in voiceprint_vault
        grouped: dict[tuple[str, str | None], list[tuple[int, np.ndarray]]] = {}
        for nm, conv, n_cnt, emb_b in c.execute("SELECT name, conv, n, e FROM enrolled").fetchall():
            if not nm or nm == "我" or _ANON_SPEAKER_RE.fullmatch(nm):
                continue
            v = vec(emb_b)
            if v is None or not len(v):
                continue
            grouped.setdefault((nm, conv), []).append((int(n_cnt or 1), v.astype(np.float64)))

        for (nm, conv), items in grouped.items():
            cid = ensure_contact(c, nm, now=ts)
            total_w = sum(w for w, _ in items) or 1
            mean_v = sum(w * v for w, v in items) / total_w
            norm = float(np.linalg.norm(mean_v))
            if norm <= 0 or not np.isfinite(norm):
                continue
            unit_v = (mean_v / norm).astype(np.float32)
            c.execute(
                "INSERT OR IGNORE INTO voiceprint_vault "
                "(contact_id, name, role, model_version, embedding_f16, source_conv_id, quality_score, created_at, expires_at, last_matched_at) "
                "VALUES (?, ?, 'other', 'redimnet2-b6', ?, ?, ?, ?, NULL, ?)",
                (cid, nm, blob_f16(unit_v), conv, round(min(1.0, total_w / 5.0), 4), ts, ts),
            )

        # Migrate owner-redimnet2.npz centroids if present on disk and not yet in vault
        owner_file = tenant.T().data / "owner-redimnet2.npz"
        if owner_file.is_file():
            try:
                with np.load(owner_file) as z:
                    for key in z.files:
                        arr = np.asarray(z[key], dtype=np.float64).reshape(-1)
                        norm = float(np.linalg.norm(arr))
                        if norm <= 0 or not np.isfinite(norm):
                            continue
                        unit_v = (arr / norm).astype(np.float32)
                        c.execute(
                            "INSERT INTO voiceprint_vault "
                            "(contact_id, name, role, model_version, embedding_f16, source_conv_id, quality_score, created_at, expires_at, last_matched_at) "
                            "VALUES (NULL, '我', 'owner', 'redimnet2-b6', ?, NULL, 1.0, ?, NULL, ?)",
                            (blob_f16(unit_v), ts, ts),
                        )
            except Exception as exc:
                log.warning("voiceprint_vault migration skipped owner npz %s: %s", owner_file, exc)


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
    search_index.index_sentences(c, ((rid, r.get("text"), r.get("start")) for rid, r in zip(rids, rows)))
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


def _build_conv_index(convs: list[tuple[str, str, str, str | None, int]]):
    """Build per-device interval lookup tables matching SQL `ORDER BY k.start DESC, k.rowid DESC LIMIT 1`.

    Each entry stores (starts, ends, cids, rids, prefix_max_ends) sorted by (start, rowid) ASC so
    bisect_right finds the latest-starting conversation containing a sentence timestamp in O(log C)
    time (handling both non-overlapping and overlapping intervals identically to SQL).
    """
    grouped: dict[str | None, list[tuple[str, int, str, str]]] = {}
    for cid, cs, ce, cd, crid in convs:
        grouped.setdefault(cd, []).append((cs, crid, ce, cid))
    by_dev: dict[str, tuple[list[str], list[str], list[str], list[int], list[str]]] = {}
    null_entry: tuple[list[str], list[str], list[str], list[int], list[str]] | None = None
    for dev, items in grouped.items():
        items.sort(key=lambda x: (x[0], x[1]))
        starts: list[str] = []
        ends: list[str] = []
        cids: list[str] = []
        rids: list[int] = []
        max_ends: list[str] = []
        cur_max = ""
        for cs, crid, ce, cid in items:
            starts.append(cs)
            ends.append(ce)
            cids.append(cid)
            rids.append(crid)
            if ce > cur_max:
                cur_max = ce
            max_ends.append(cur_max)
        entry = (starts, ends, cids, rids, max_ends)
        if dev is None:
            null_entry = entry
        else:
            by_dev[dev] = entry
    return by_dev, null_entry


def _all_convs_cached(c: sqlite3.Connection):
    """Cached (convs, conv_idx, conv_map) for all conversations on connection `c`.

    Verifies `entry[0] is c` alongside `(PRAGMA data_version, c.total_changes)` so `id(c)` reuse
    after closing an older connection can never serve stale data, and any write on this or another
    connection invalidates immediately.
    """
    cache = getattr(_local, "conv_cache", None)
    if cache is None:
        cache = _local.conv_cache = {}
    dv = c.execute("PRAGMA data_version").fetchone()[0]
    tc = c.total_changes
    entry = cache.get(id(c))
    if entry is not None and entry[0] is c and entry[1] == dv and entry[2] == tc:
        return entry[3]
    if len(cache) >= 16:
        cache.clear()
    cur = c.cursor()
    cur.row_factory = None
    convs = cur.execute(
        "SELECT id, start, end, device, rowid FROM conversations ORDER BY start DESC, rowid DESC"
    ).fetchall()
    conv_idx = _build_conv_index(convs)
    conv_map = {cid: (cs, ce, cd) for cid, cs, ce, cd, _ in convs}
    val = (convs, conv_idx, conv_map)
    cache[id(c)] = (c, dv, tc, val)
    return val


def _convs_cache_warm(c: sqlite3.Connection) -> bool:
    cache = getattr(_local, "conv_cache", None)
    if not cache:
        return False
    entry = cache.get(id(c))
    if entry is None or entry[0] is not c:
        return False
    dv = c.execute("PRAGMA data_version").fetchone()[0]
    return entry[1] == dv and entry[2] == c.total_changes


def _resolve_conv_for_rows(
    c: sqlite3.Connection, pairs: list[tuple[str | None, str]]
) -> tuple[list[str | None], dict[str, str]]:
    """Resolve owning conversation IDs (and start times) for `(source, start)` pairs.

    Uses the cached full-DB interval index when warm or for >32 rows; for small cold-cache
    queries (<=32 rows), resolves directly via conversations_start to avoid a cold full-table scan.
    Both paths follow identical `ORDER BY k.start DESC, k.rowid DESC LIMIT 1` semantics.
    """
    if not pairs:
        return [], {}
    if len(pairs) <= 32 and not _convs_cache_warm(c):
        cur = c.cursor()
        cur.row_factory = None
        cids: list[str | None] = []
        starts: dict[str, str] = {}
        for src, st in pairs:
            r = cur.execute(
                "SELECT k.id, k.start FROM conversations k"
                " WHERE k.start <= ? AND k.end >= ? AND (k.device IS NULL OR k.device = ?)"
                " ORDER BY k.start DESC, k.rowid DESC LIMIT 1",
                (st, st, src),
            ).fetchone()
            if r is None:
                cids.append(None)
            else:
                cids.append(r[0])
                starts[r[0]] = r[1]
        return cids, starts
    _, all_conv_idx, all_conv_map = _all_convs_cached(c)
    cids = [_resolve_conv(all_conv_idx, src, st) for src, st in pairs]
    starts = {cid: all_conv_map[cid][0] for cid in cids if cid is not None}
    return cids, starts


def _lookup_entry(
    entry: tuple[list[str], list[str], list[str], list[int], list[str]], st: str
) -> tuple[str, str, int] | None:
    starts, ends, cids, rids, max_ends = entry
    idx = bisect.bisect_right(starts, st) - 1
    while idx >= 0 and max_ends[idx] >= st:
        if st <= ends[idx]:
            return cids[idx], starts[idx], rids[idx]
        idx -= 1
    return None


def _resolve_conv(conv_idx, source: str | None, st: str) -> str | None:
    by_dev, null_entry = conv_idx
    hit1 = _lookup_entry(by_dev[source], st) if (source is not None and source in by_dev) else None
    hit2 = _lookup_entry(null_entry, st) if null_entry is not None else None
    if hit1 is not None and hit2 is not None:
        return hit1[0] if (hit1[1], hit1[2]) >= (hit2[1], hit2[2]) else hit2[0]
    if hit1 is not None:
        return hit1[0]
    if hit2 is not None:
        return hit2[0]
    return None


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
                    ORDER BY k.start DESC, k.rowid DESC LIMIT 1) AS conv_id
            FROM sentences s
            WHERE {' AND '.join(clauses)}
            ORDER BY s.start DESC, s.rowid DESC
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
    - limit <= 0 returns all matching rows linearly (no limit, O(N log C) conv mapping).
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

        cur = c.cursor()
        cur.row_factory = None
        if sort_mode == "time":
            rows = cur.execute(
                f"""SELECT s.rowid, s.id, s.start, s.end, s.speaker, s.text, s.source, 0.0 AS score
                    FROM sentences_fts f
                    JOIN sentences s ON s.rowid = f.rowid
                    WHERE sentences_fts MATCH ?{and_extra}
                    ORDER BY s.start DESC, s.rowid DESC
                    LIMIT ?""",
                (fts_expr, *extra_args, lim),
            ).fetchall()
        elif not extra_clauses and limit > 0:
            # Unfiltered bounded relevance: score via compact sentences_fts_meta first (avoids full sentences PK reads)
            rows = cur.execute(
                f"""WITH top AS MATERIALIZED (
                        SELECT f.rowid AS rid,
                               bm25(sentences_fts) * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                                   1.0 + coalesce(max(0.0, (? - m.jd) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                               )) AS score,
                               m.jd AS jd
                        FROM sentences_fts f
                        JOIN sentences_fts_meta m ON m.rowid = f.rowid
                        WHERE sentences_fts MATCH ?
                        ORDER BY score ASC, jd DESC, f.rowid DESC
                        LIMIT ?
                    )
                    SELECT s.rowid, s.id, s.start, s.end, s.speaker, s.text, s.source, top.score
                    FROM top
                    JOIN sentences s ON s.rowid = top.rid
                    ORDER BY top.score ASC, s.start DESC, s.rowid DESC""",
                (now_jd, fts_expr, lim),
            ).fetchall()
        else:
            # Filtered or unlimited relevance: apply sentence filters BEFORE LIMIT, using precomputed m.jd
            rows = cur.execute(
                f"""SELECT s.rowid, s.id, s.start, s.end, s.speaker, s.text, s.source,
                           bm25(sentences_fts) * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                               1.0 + coalesce(max(0.0, (? - m.jd) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                           )) AS score
                    FROM sentences_fts
                    JOIN sentences_fts_meta m ON m.rowid = sentences_fts.rowid
                    JOIN sentences s ON s.rowid = sentences_fts.rowid
                    WHERE sentences_fts MATCH ?{and_extra}
                    ORDER BY score ASC, s.start DESC, s.rowid DESC
                    LIMIT ?""",
                (now_jd, fts_expr, *extra_args, lim),
            ).fetchall()
        if not rows:
            return []
        conv_ids, _ = _resolve_conv_for_rows(c, [(src, st) for _, _, st, _, _, _, src, _ in rows])
        mk = "fuzzy" if is_fuzzy else "fts"
        return [
            {
                "rowid": rid,
                "id": sid,
                "start": st,
                "end": en,
                "speaker": spk,
                "text": txt,
                "source": src,
                "conv_id": cid,
                "score": float(sc),
                "match_kind": mk,
                "fuzzy": is_fuzzy,
            }
            for (rid, sid, st, en, spk, txt, src, sc), cid in zip(rows, conv_ids)
        ]

    hits = _run_fts(cq.fts_strict, False)
    if not hits and fuzzy and cq.fts_relaxed:
        hits = _run_fts(cq.fts_relaxed, True)
    return hits


CONTEXT_WINDOW_MAX_N = 50
CONTEXT_WINDOW_MAX_S = 300.0
_ANY_SOURCE = object()
_WIN_COLS = "rowid, id, start, end, speaker, text, source"


def _normalize_at(s: str) -> tuple[str, dt.datetime]:
    """Parse and normalize a local ISO timestamp (no timezone allowed; space -> 'T'; date-only -> 00:00:00)."""
    d = dt.datetime.fromisoformat(s.strip())
    if d.tzinfo is not None:
        raise ValueError("at must be a local timestamp without timezone")
    spec = "seconds" if d.microsecond == 0 else ("milliseconds" if d.microsecond % 1000 == 0 else "microseconds")
    return d.isoformat(timespec=spec), d


def _source_clause(src: str | None) -> tuple[str, tuple]:
    return ("source IS NULL", ()) if src is None else ("source = ?", (src,))


def _pick_anchor(candidates: list[tuple | None], at_dt: dt.datetime) -> tuple | None:
    """Pick anchor for `at_dt`: exact match > covering sentence > nearest (ties favor start >= at_dt, then rowid)."""
    rows = sorted((r for r in candidates if r is not None), key=lambda r: (r[2], r[0]))
    if not rows:
        return None
    for r in rows:
        if dt.datetime.fromisoformat(r[2]) == at_dt:
            return r
    for r in rows:
        st = dt.datetime.fromisoformat(r[2])
        if st <= at_dt <= (dt.datetime.fromisoformat(r[3]) if r[3] else st):
            return r
    return min(rows, key=lambda r: (abs(d := (dt.datetime.fromisoformat(r[2]) - at_dt).total_seconds()), 0 if d >= 0 else 1, r[2], r[0]))


def _nearest_row(cur: sqlite3.Cursor, at_iso: str, at_dt: dt.datetime, src=_ANY_SOURCE,
                 lo_dt: dt.datetime | None = None, hi_dt: dt.datetime | None = None) -> tuple | None:
    """Find the anchor row nearest to `at_iso`, optionally scoped to `src` and `[lo_dt, hi_dt]`."""
    src_sql, src_args = ("", ()) if src is _ANY_SOURCE else _source_clause(src)
    pre = f"{src_sql} AND " if src_sql else ""
    hi_cond, hi_args = (" AND start <= ?", (hi_dt.isoformat(timespec="seconds") + ".999999",)) if hi_dt else ("", ())
    lo_cond, lo_args = (" AND start >= ?", (lo_dt.isoformat(timespec="seconds"),)) if lo_dt else ("", ())
    nr = cur.execute(f"SELECT {_WIN_COLS} FROM sentences WHERE {pre}start >= ?{hi_cond} ORDER BY start ASC, rowid ASC LIMIT 1",
                     (*src_args, at_iso, *hi_args)).fetchone()
    pr = cur.execute(f"SELECT {_WIN_COLS} FROM sentences WHERE {pre}start < ?{lo_cond} ORDER BY start DESC, rowid DESC LIMIT 1",
                     (*src_args, at_iso, *lo_args)).fetchone()
    if lo_dt is not None and hi_dt is not None:
        nr = nr if nr and lo_dt <= dt.datetime.fromisoformat(nr[2]) <= hi_dt else None
        pr = pr if pr and lo_dt <= dt.datetime.fromisoformat(pr[2]) <= hi_dt else None
    return _pick_anchor([pr, nr], at_dt)


def annotate_media(rows: list[dict], c: sqlite3.Connection | None = None) -> list[dict]:
    """Attach per-row `media` ('media' | 'broadcast' | None) from each row's own conversation summary."""
    if not rows:
        return rows
    if not tenant.T().media_view:
        for r in rows:
            r["media"] = None
        return rows
    c = c or conn()
    if any("conv_id" not in r for r in rows):
        cids, _ = _resolve_conv_for_rows(c, [(r.get("source"), r["start"]) for r in rows])
        for r, cid in zip(rows, cids):
            r.setdefault("conv_id", cid)
    unique_cids = list(dict.fromkeys(r["conv_id"] for r in rows if r.get("conv_id")))
    summ_map: dict[str, dict | None] = {}
    if unique_cids:
        cur = c.cursor()
        cur.row_factory = None
        for i in range(0, len(unique_cids), 500):
            chunk = unique_cids[i : i + 500]
            for cid, body in cur.execute(f"SELECT conversation, body FROM summaries WHERE conversation IN ({','.join('?' * len(chunk))})", chunk):
                try:
                    summ_map[cid] = json.loads(body) if body else None
                except (TypeError, ValueError):
                    summ_map[cid] = None
    from alldayrec import summary
    for r in rows:
        r["media"] = summary.media_kind(r, summ_map.get(r.get("conv_id")))
    return rows


def _resolve_anchor(c: sqlite3.Connection, cur: sqlite3.Cursor, *, conv_id: str | None, at: str | None,
                    device: str | None, sec: float | None, rowid: int | None, sentence_id: str | None):
    """Resolve `(source, anchor_row, center_dt)` for `context_window`, or None if unanchored."""
    conv = conversation(conv_id) if conv_id else None
    if conv_id and conv is None:
        return None
    dev = device or None
    if rowid is not None:
        row = cur.execute(f"SELECT {_WIN_COLS} FROM sentences WHERE rowid = ?", (int(rowid),)).fetchone()
        return None if (row is None or (dev is not None and row[6] != dev)) else (row[6], row, dt.datetime.fromisoformat(row[2]))
    if sentence_id:
        src = dev if dev is not None else (conv.get("device") if conv else None)
        sql, args = ((f"SELECT {_WIN_COLS} FROM sentences WHERE id = ? AND source = ? ORDER BY start ASC, rowid ASC LIMIT 1", (sentence_id, src))
                     if src is not None else (f"SELECT {_WIN_COLS} FROM sentences WHERE id = ? ORDER BY start ASC, rowid ASC LIMIT 1", (sentence_id,)))
        row = cur.execute(sql, args).fetchone()
        return None if row is None else (row[6], row, dt.datetime.fromisoformat(row[2]))
    raw_at = at if at else (conv["start"] if conv else None)
    if not raw_at:
        return None
    center_iso, center_dt = _normalize_at(raw_at)
    lo_dt = center_dt - dt.timedelta(seconds=sec) if sec is not None else None
    hi_dt = center_dt + dt.timedelta(seconds=sec) if sec is not None else None
    anchor_row: tuple | None = None
    if dev is not None:
        src = dev
    elif conv is not None and conv.get("device") is not None:
        src = conv["device"]
    elif conv is not None:
        _, all_conv_idx, _ = _all_convs_cached(c)
        cur.execute(f"SELECT {_WIN_COLS} FROM sentences WHERE start >= ? AND start <= ? ORDER BY start ASC, rowid ASC", (conv["start"], conv["end"]))
        first_owned = next((r for r in cur if _resolve_conv(all_conv_idx, r[6], r[2]) == conv["id"]), None)
        if first_owned is None:
            return None
        src = first_owned[6]
    else:
        ref = _nearest_row(cur, center_iso, center_dt, lo_dt=lo_dt, hi_dt=hi_dt)
        if ref is None:
            return None
        src, anchor_row = ref[6], (ref if sec is None else None)
    if sec is None and anchor_row is None:
        anchor_row = _nearest_row(cur, center_iso, center_dt, src=src)
        if anchor_row is None:
            return None
    return src, anchor_row, center_dt


def _fetch_window_rows(cur: sqlite3.Cursor, source: str | None, anchor_row: tuple | None,
                       center_dt: dt.datetime, before_n: int, after_n: int, sec: float | None) -> tuple[list[tuple], int | None]:
    """Fetch single-device window rows (by time `sec` or count) and return `(rows, hit_rowid)`."""
    src_sql, src_args = _source_clause(source)
    if sec is not None:
        lo_dt, hi_dt = center_dt - dt.timedelta(seconds=sec), center_dt + dt.timedelta(seconds=sec)
        raw = cur.execute(
            f"SELECT {_WIN_COLS} FROM sentences WHERE {src_sql} AND start >= ? AND start <= ? ORDER BY start ASC, rowid ASC",
            (*src_args, lo_dt.isoformat(timespec="seconds"), hi_dt.isoformat(timespec="seconds") + ".999999"),
        ).fetchall()
        win = [r for r in raw if lo_dt <= dt.datetime.fromisoformat(r[2]) <= hi_dt]
        if not win:
            return [], None
        hit_rid = anchor_row[0] if anchor_row is not None else (_pick_anchor(win, center_dt) or (None,))[0]
        return win, hit_rid

    assert anchor_row is not None
    bn, an = max(0, min(int(before_n), CONTEXT_WINDOW_MAX_N)), max(0, min(int(after_n), CONTEXT_WINDOW_MAX_N))
    before = cur.execute(
        f"SELECT {_WIN_COLS} FROM sentences WHERE {src_sql} AND (start, rowid) < (?, ?) ORDER BY start DESC, rowid DESC LIMIT ?",
        (*src_args, anchor_row[2], anchor_row[0], bn),
    ).fetchall() if bn > 0 else []
    after = cur.execute(
        f"SELECT {_WIN_COLS} FROM sentences WHERE {src_sql} AND (start, rowid) > (?, ?) ORDER BY start ASC, rowid ASC LIMIT ?",
        (*src_args, anchor_row[2], anchor_row[0], an),
    ).fetchall() if an > 0 else []
    return list(reversed(before)) + [anchor_row] + after, anchor_row[0]


def _hydrate_window_rows(c: sqlite3.Connection, rows: list[tuple], hit_rowids: list[int | None]) -> list[dict]:
    if not rows:
        return []
    cids, _ = _resolve_conv_for_rows(c, [(r[6], r[2]) for r in rows])
    return annotate_media([
        {"rowid": r[0], "id": r[1], "start": r[2], "end": r[3], "speaker": r[4], "text": r[5],
         "source": r[6], "conv_id": cid, "hit": r[0] == hit_rid, "media": None}
        for r, cid, hit_rid in zip(rows, cids, hit_rowids)
    ], c)


def context_window(conv_id: str | None = None, at: str | None = None, device: str | None = None,
                   before_n: int = 5, after_n: int = 5, around_s: float | None = None,
                   rowid: int | None = None, sentence_id: str | None = None) -> list[dict]:
    """Fetch a single-device transcript window around a hit sentence or local timestamp.

    Anchor precedence: `rowid` > `sentence_id` > `at` (falling back to `conv_id`'s start when `at` is omitted).
    `at` normalization: parsed once as a local ISO timestamp (timezone offsets like 'Z' / '+08:00' raise ValueError;
    space-separated date/time is normalized to 'T'; date-only 'YYYY-MM-DD' becomes '00:00:00').
    Window mode precedence: when `around_s` is not None, `[center - around_s, center + around_s]` (clamped to
    `[0, 300]` s) takes precedence over `before_n` / `after_n` (default 5, each clamped to `[0, 50]`).
    Single-device via `sentences_source_start(source, start)` in `(start ASC, rowid ASC)` order; empty/None `device`
    infers source from the anchor (for `device=None` legacy conversations, from the first sentence owned by it).
    Each dict has `rowid`, `id`, `start`, `end`, `speaker`, `text`, `source`, `conv_id`, `hit`, `media`.
    """
    sec: float | None = None
    if around_s is not None:
        val = float(around_s)
        if val != val or val in (float("inf"), float("-inf")):
            raise ValueError("around_s must be finite")
        sec = max(0.0, min(val, CONTEXT_WINDOW_MAX_S))
    c = conn()
    cur = c.cursor()
    cur.row_factory = None
    resolved = _resolve_anchor(c, cur, conv_id=conv_id, at=at, device=device, sec=sec, rowid=rowid, sentence_id=sentence_id)
    if resolved is None:
        return []
    win_rows, hit_rid = _fetch_window_rows(cur, *resolved, before_n, after_n, sec)
    return _hydrate_window_rows(c, win_rows, [hit_rid] * len(win_rows))


def context_windows(rowids: list[int], before_n: int = 5, after_n: int = 5) -> list[list[dict]]:
    """Batch count-based context windows for hit sentence rowids (batch conv_id resolution & summary lookup)."""
    if not rowids:
        return []
    c = conn()
    cur = c.cursor()
    cur.row_factory = None
    anchor_map: dict[int, tuple] = {}
    unique = list(dict.fromkeys(int(r) for r in rowids))
    for i in range(0, len(unique), 500):
        chunk = unique[i : i + 500]
        for row in cur.execute(f"SELECT {_WIN_COLS} FROM sentences WHERE rowid IN ({','.join('?' * len(chunk))})", chunk):
            anchor_map[row[0]] = row
    flat_rows, flat_hits, sizes = [], [], []
    for rid in rowids:
        anchor = anchor_map.get(int(rid))
        if anchor is None:
            sizes.append(0)
            continue
        win, hit_rid = _fetch_window_rows(cur, anchor[6], anchor, dt.datetime.fromisoformat(anchor[2]), before_n, after_n, None)
        flat_rows.extend(win)
        flat_hits.extend([hit_rid] * len(win))
        sizes.append(len(win))
    hydrated = _hydrate_window_rows(c, flat_rows, flat_hits)
    out, pos = [], 0
    for sz in sizes:
        out.append(hydrated[pos : pos + sz])
        pos += sz
    return out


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

    # Scan candidate conversations satisfying metadata filters, then check summary plain text + owned sentences
    where_sql = (" WHERE " + " AND ".join(conv_clauses)) if conv_clauses else ""
    rows = c.execute(
        f"SELECT c.*, s.body FROM conversations c LEFT JOIN summaries s ON s.conversation = c.id{where_sql}"
        f" ORDER BY c.start DESC, c.rowid DESC",
        conv_args,
    ).fetchall()
    if not rows:
        return []
    _, all_conv_idx, _ = _all_convs_cached(c)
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
        cand_rows = c.execute(
            f"SELECT t.id, t.start, t.end, t.speaker, t.text, t.source FROM sentences t WHERE {sent_sql}"
            f" ORDER BY t.start ASC, t.rowid ASC",
            (r["start"], r["end"], r["device"], r["device"], *sent_args),
        ).fetchall()
        hit_rows = []
        for hr in cand_rows:
            if _resolve_conv(all_conv_idx, hr["source"], hr["start"]) == r["id"]:
                hit_rows.append(hr)
                if len(hit_rows) >= 2:
                    break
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
    - limit <= 0 returns all matching conversations linearly (no limit, single-pass scan).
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
    has_conv_filters = bool(after or before or who or tag or device)
    w_args = search_index.SUMMARY_WEIGHTS
    needles_lower = [n.lower() for n in cq.instr_terms]

    cur = c.cursor()
    cur.row_factory = None

    # Always resolve sentence ownership against ALL conversations (`all_conv_idx`) so overlapping
    # conversations never misattribute a sentence to an older filtered conversation.
    _valid_convs_cache: list[tuple[str, str, str, str | None, int]] | None = None
    _valid_cid_set_cache: set[str] | None = None
    conv_start_by_id: dict[str, str] = {}

    def _get_valid_convs() -> tuple[list[tuple[str, str, str, str | None, int]], set[str]]:
        nonlocal _valid_convs_cache, _valid_cid_set_cache
        if _valid_convs_cache is None:
            if not has_conv_filters:
                all_convs, _, _ = _all_convs_cached(c)
                _valid_convs_cache = all_convs
                _valid_cid_set_cache = {cid for cid, _, _, _, _ in all_convs}
            else:
                if tag:
                    _valid_convs_cache = cur.execute(
                        f"SELECT c.id, c.start, c.end, c.device, c.rowid FROM conversations c"
                        f" LEFT JOIN summaries sm ON sm.conversation = c.id{conv_where_sql}"
                        f" ORDER BY c.start DESC, c.rowid DESC",
                        conv_args,
                    ).fetchall()
                else:
                    _valid_convs_cache = cur.execute(
                        f"SELECT c.id, c.start, c.end, c.device, c.rowid FROM conversations c{conv_where_sql}"
                        f" ORDER BY c.start DESC, c.rowid DESC",
                        conv_args,
                    ).fetchall()
                _valid_cid_set_cache = {cid for cid, _, _, _, _ in _valid_convs_cache}
        return _valid_convs_cache, _valid_cid_set_cache

    # L1 SQL predicates (push single-char instr_terms into SQL WHERE before any ordering/LIMIT)
    l1_instr_clauses = ["summary_contains(sm.body, ?)" for _ in needles_lower]
    l1_instr_sql = (" AND " + " AND ".join(l1_instr_clauses)) if l1_instr_clauses else ""

    # Sentence-level single-char instr predicates (reused across all L2 queries)
    instr_clauses, instr_args = [], []
    for needle in cq.instr_terms:
        cl, arg = _text_instr_clause("s.text", needle)
        instr_clauses.append(cl)
        instr_args.append(arg)
    instr_sql = (" AND " + " AND ".join(instr_clauses)) if instr_clauses else ""

    def _sent_push(
        valid_convs: list[tuple[str, str, str, str | None, int]] | None, *, use_meta_jd: bool = False
    ) -> tuple[str, list]:
        clauses, args = [], []
        if valid_convs and (after or before):
            # Safe bounding time window derived from valid_convs (prunes sentences for both `after` and `before`)
            if after:
                if use_meta_jd and (after_jd := search_index.iso_to_jd(after)) is not None:
                    clauses.append("m.jd >= ?")
                    args.append(after_jd - 1.0)
                clauses.append("s.start >= ?")
                args.append(after)
            if before:
                max_ce = max(ce for _, _, ce, _, _ in valid_convs)
                if use_meta_jd and (max_jd := search_index.iso_to_jd(max_ce)) is not None:
                    clauses.append("m.jd <= ?")
                    args.append(max_jd + 1.0)
                clauses.append("s.start <= ?")
                args.append(max_ce)
        elif after:
            if use_meta_jd and (after_jd := search_index.iso_to_jd(after)) is not None:
                clauses.append("m.jd >= ?")
                args.append(after_jd - 1.0)
            clauses.append("s.start >= ?")
            args.append(after)
        if device:
            clauses.append("s.source = ?")
            args.append(device)
        clauses.extend(instr_clauses)
        args.extend(instr_args)
        return ((" AND " + " AND ".join(clauses)) if clauses else ""), args

    def _query_l1(fts_expr: str) -> dict[str, float]:
        # Summaries table is small (~1 row per conversation); compute exact decayed score in SQL
        # with all metadata and summary_contains filters pushed down so L1 never truncates early.
        if sort_mode == "time":
            rows = cur.execute(
                f"""WITH l1 AS (
                        SELECT c.id, c.start, 0.0 AS score
                        FROM summaries_fts f
                        JOIN summaries sm ON sm.rowid = f.rowid
                        JOIN conversations c ON c.id = sm.conversation
                        WHERE summaries_fts MATCH ?{l1_extra_sql}{l1_instr_sql}
                    )
                    SELECT id, start, score FROM l1""",
                (fts_expr, *conv_args, *needles_lower),
            ).fetchall()
        else:
            rows = cur.execute(
                f"""WITH l1 AS (
                        SELECT c.id, c.start,
                               bm25(summaries_fts, ?, ?, ?, ?, ?, ?) * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                                   1.0 + coalesce(max(0.0, (? - julianday(c.start)) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                               )) AS score
                        FROM summaries_fts
                        JOIN summaries sm ON sm.rowid = summaries_fts.rowid
                        JOIN conversations c ON c.id = sm.conversation
                        WHERE summaries_fts MATCH ?{l1_extra_sql}{l1_instr_sql}
                    )
                    SELECT id, start, score FROM l1""",
                (*w_args, now_jd, fts_expr, *conv_args, *needles_lower),
            ).fetchall()
        for cid, cs, _ in rows:
            conv_start_by_id[cid] = cs
        return {cid: float(sc) for cid, _, sc in rows}

    def _combine(s_score: float | None, l1_score: float | None) -> float:
        if s_score is not None and l1_score is not None:
            return min(s_score, l1_score) + 0.15 * max(s_score, l1_score)
        if s_score is not None:
            return s_score
        return l1_score if l1_score is not None else 0.0

    def _push_top2(best: dict[str, list[tuple[float, str, int]]], cid: str, item: tuple[float, str, int]) -> None:
        lst = best.get(cid)
        if lst is None:
            best[cid] = [item]
        elif len(lst) == 1:
            if item < lst[0]:
                lst.insert(0, item)
            else:
                lst.append(item)
        else:
            if item < lst[0]:
                lst[1] = lst[0]
                lst[0] = item
            elif item < lst[1]:
                lst[1] = item

    def _fetch_l2_hits_for_convs(
        target_cids: list[str], fts_expr: str
    ) -> dict[str, list[tuple[float, str, int]]]:
        """Exact decayed L2 Top-2 hits for `target_cids`, verified against full-DB overlap ownership."""
        if not target_cids:
            return {}
        _, all_conv_idx, all_conv_map = _all_convs_cached(c)
        cand_rids: list[int] = []
        rid_to_cid: dict[int, str] = {}
        for cid in target_cids:
            info = all_conv_map.get(cid)
            if info is None:
                continue
            cs, ce, cd = info
            if cd is not None:
                s_rows = cur.execute(
                    "SELECT rowid, start, source FROM sentences WHERE source = ? AND start >= ? AND start <= ?",
                    (cd, cs, ce),
                ).fetchall()
            else:
                s_rows = cur.execute(
                    "SELECT rowid, start, source FROM sentences WHERE start >= ? AND start <= ?",
                    (cs, ce),
                ).fetchall()
            for rid, st, src in s_rows:
                if rid not in rid_to_cid and _resolve_conv(all_conv_idx, src, st) == cid:
                    rid_to_cid[rid] = cid
                    cand_rids.append(rid)
        if not cand_rids:
            return {}
        # Unary `+f.rowid` forces one FTS5 scan with a Bloom filter on json_each instead of per-rowid xFilter.
        rows = cur.execute(
            f"""WITH scored AS (
                    SELECT s.rowid, s.start,
                           bm25(sentences_fts) * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                               1.0 + coalesce(max(0.0, (? - m.jd) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                           )) AS score
                    FROM sentences_fts f
                    JOIN sentences_fts_meta m ON m.rowid = f.rowid
                    JOIN sentences s ON s.rowid = f.rowid
                    WHERE sentences_fts MATCH ? AND +f.rowid IN (SELECT value FROM json_each(?)){instr_sql}
                )
                SELECT rowid, start, score FROM scored""",
            (now_jd, fts_expr, json.dumps(cand_rids), *instr_args),
        ).fetchall()
        out_best: dict[str, list[tuple[float, str, int]]] = {}
        for rid, st, sc in rows:
            _push_top2(out_best, rid_to_cid[rid], (sc, st, rid))
        return out_best

    def _hydrate(winner_ids: list[str], hit_rids_by_conv: dict[str, list[int]], is_fuzzy: bool) -> list[dict]:
        if not winner_ids:
            return []
        conv_map: dict[str, sqlite3.Row] = {}
        for i in range(0, len(winner_ids), 500):
            chunk = winner_ids[i : i + 500]
            ph = ",".join("?" * len(chunk))
            for r in c.execute(
                f"SELECT c.*, s.body FROM conversations c LEFT JOIN summaries s ON s.conversation = c.id"
                f" WHERE c.id IN ({ph})",
                chunk,
            ).fetchall():
                conv_map[r["id"]] = r
        needed_rids: list[int] = []
        for cid in winner_ids:
            needed_rids.extend(hit_rids_by_conv.get(cid, ())[:2])
        sent_map: dict[int, dict] = {}
        if needed_rids:
            unique_rids = list(dict.fromkeys(needed_rids))
            for i in range(0, len(unique_rids), 500):
                chunk = unique_rids[i : i + 500]
                ph = ",".join("?" * len(chunk))
                for r in c.execute(
                    f"SELECT rowid, id, start, end, speaker, text FROM sentences WHERE rowid IN ({ph})",
                    chunk,
                ).fetchall():
                    sent_map[r["rowid"]] = dict(r)
        out = []
        for cid in winner_ids:
            r = conv_map.get(cid)
            if r is None:
                continue
            summ = json.loads(r["body"]) if r["body"] else None
            top_hits = [
                _format_hit(sent_map[rid], cq, is_fuzzy)
                for rid in hit_rids_by_conv.get(cid, ())[:2]
                if rid in sent_map
            ]
            entry = {**_conversation(r), "summary": summ, "hits": top_hits}
            if is_fuzzy:
                entry["fuzzy"] = True
            out.append(entry)
        return out

    def _text_ok(txt: str | None) -> bool:
        if not needles_lower:
            return True
        if not isinstance(txt, str):
            return False
        tl = txt.lower()
        return all(nl in tl for nl in needles_lower)

    def _run_fts(fts_expr: str, is_fuzzy: bool) -> list[dict]:
        l1_scores = _query_l1(fts_expr)

        # ---- Path 1: sort="time" (newest conversation first, exact pagination) ----
        if sort_mode == "time":
            rids = {
                r[0]
                for r in cur.execute(
                    "WITH f AS (SELECT rowid FROM sentences_fts WHERE sentences_fts MATCH ?) SELECT rowid FROM f",
                    (fts_expr,),
                ).fetchall()
            }
            if not rids and not l1_scores:
                return []
            valid_convs, valid_cid_set = _get_valid_convs()
            if not valid_convs:
                return []
            hit_rids_by_conv: dict[str, list[int]] = {}
            if not rids:
                winner_ids = [cid for cid, _, _, _, _ in valid_convs if cid in l1_scores]
                if limit > 0:
                    winner_ids = winner_ids[:limit]
                return _hydrate(winner_ids, hit_rids_by_conv, is_fuzzy)

            _, all_conv_idx, _ = _all_convs_cached(c)
            sent_push_sql, sent_push_args = _sent_push(valid_convs)
            if len(rids) <= 2000 or limit <= 0:
                # Sparse FTS match set or unlimited: fetch matching sentences once, resolve ownership on all_conv_idx
                rid_list = sorted(rids)
                by_conv_timed: dict[str, list[tuple[str, int]]] = {}
                for i in range(0, len(rid_list), 500):
                    chunk = rid_list[i : i + 500]
                    ph = ",".join("?" * len(chunk))
                    for rid, st, src in cur.execute(
                        f"SELECT s.rowid, s.start, s.source FROM sentences s"
                        f" WHERE s.rowid IN ({ph}){sent_push_sql}",
                        (*chunk, *sent_push_args),
                    ).fetchall():
                        cid = _resolve_conv(all_conv_idx, src, st)
                        if cid is not None and cid in valid_cid_set:
                            by_conv_timed.setdefault(cid, []).append((st, rid))
                for cid, items in by_conv_timed.items():
                    items.sort()
                    hit_rids_by_conv[cid] = [rid for _, rid in items[:2]]
                winner_ids = [
                    cid for cid, _, _, _, _ in valid_convs if (cid in hit_rids_by_conv or cid in l1_scores)
                ]
                if limit > 0:
                    winner_ids = winner_ids[:limit]
                return _hydrate(winner_ids, hit_rids_by_conv, is_fuzzy)

            # Dense FTS match set with bounded limit: walk filtered conversations newest-first using
            # covering index sentences_source_start, checking full-DB ownership to prevent overlap double-counting.
            winner_ids = []
            for cid, c_start, c_end, c_dev, _ in valid_convs:
                if c_dev is not None:
                    s_rows = cur.execute(
                        "SELECT rowid, start, source FROM sentences"
                        " WHERE source = ? AND start >= ? AND start <= ? ORDER BY start ASC, rowid ASC",
                        (c_dev, c_start, c_end),
                    ).fetchall()
                else:
                    s_rows = cur.execute(
                        "SELECT rowid, start, source FROM sentences"
                        " WHERE start >= ? AND start <= ? ORDER BY start ASC, rowid ASC",
                        (c_start, c_end),
                    ).fetchall()
                hits_here: list[int] = []
                for rid, st, src in s_rows:
                    if rid not in rids or _resolve_conv(all_conv_idx, src, st) != cid:
                        continue
                    if needles_lower:
                        tr = cur.execute("SELECT text FROM sentences WHERE rowid = ?", (rid,)).fetchone()
                        if not tr or not _text_ok(tr[0]):
                            continue
                    hits_here.append(rid)
                    if len(hits_here) >= 2:
                        break
                if hits_here:
                    hit_rids_by_conv[cid] = hits_here
                    winner_ids.append(cid)
                elif cid in l1_scores:
                    winner_ids.append(cid)
                if len(winner_ids) >= limit:
                    break
            return _hydrate(winner_ids, hit_rids_by_conv, is_fuzzy)

        # ---- Path 2: sort="relevance" (BM25 * time decay, exact ranking + complete Top-2 hits) ----
        def _scan_full_relevance(
            valid_convs: list[tuple[str, str, str, str | None, int]],
            valid_cid_set: set[str],
        ) -> dict[str, list[tuple[float, str, int]]]:
            _, all_conv_idx, _ = _all_convs_cached(c)
            sent_push_sql, sent_push_args = _sent_push(valid_convs, use_meta_jd=True)
            best_all: dict[str, list[tuple[float, str, int]]] = {}
            cur.execute(
                f"""WITH scored AS (
                        SELECT s.rowid, s.start, s.source,
                               bm25(sentences_fts) * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                                   1.0 + coalesce(max(0.0, (? - m.jd) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                               )) AS score
                        FROM sentences_fts
                        JOIN sentences_fts_meta m ON m.rowid = sentences_fts.rowid
                        JOIN sentences s ON s.rowid = sentences_fts.rowid
                        WHERE sentences_fts MATCH ?{sent_push_sql}
                    )
                    SELECT rowid, start, source, score FROM scored""",
                (now_jd, fts_expr, *sent_push_args),
            )
            for rid, st, src, sc in cur:
                cid = _resolve_conv(all_conv_idx, src, st)
                if cid is not None and cid in valid_cid_set:
                    _push_top2(best_all, cid, (sc, st, rid))
            return best_all

        best_l2: dict[str, list[tuple[float, str, int]]] = {}
        truncated = False
        last_score = 0.0
        refreshed_cids: set[str] = set()

        if limit <= 0:
            valid_convs, valid_cid_set = _get_valid_convs()
            if not valid_convs:
                return []
            best_l2 = _scan_full_relevance(valid_convs, valid_cid_set)
        else:
            valid_convs = None
            valid_cid_set = None
            use_selective = False
            cand_k = max(search_index.CANDIDATE_LIMIT, limit * 10)
            if has_conv_filters:
                valid_convs, valid_cid_set = _get_valid_convs()
                if not valid_convs:
                    return []
                if who or tag:
                    if len(valid_convs) <= 250:
                        use_selective = True
                    else:
                        total_convs = len(_all_convs_cached(c)[0]) or 1
                        selectivity = len(valid_convs) / total_convs
                        cand_k = min(2500, max(cand_k, int(cand_k / max(selectivity, 0.12))))

            if use_selective and valid_convs is not None:
                # Selective who/tag filter (<=250 convs): single Bloom-filtered FTS5 scan over owned sentences
                best_l2 = _fetch_l2_hits_for_convs([cid for cid, _, _, _, _ in valid_convs], fts_expr)
                for cid, cs, _, _, _ in valid_convs:
                    conv_start_by_id[cid] = cs
            else:
                # Exact decayed-score Top-K in SQLite C via compact sentences_fts_meta (eliminates x1.35 slack).
                # Certified exact only when exhausted OR cutoff strictly beats last_score and every L1 conv
                # that could reach <= cutoff via L2 bonus has its exact L2 hits resolved; otherwise falls back.
                sent_push_sql, sent_push_args = _sent_push(valid_convs, use_meta_jd=True)
                if not sent_push_sql:
                    rows = cur.execute(
                        f"""WITH top AS MATERIALIZED (
                                SELECT f.rowid AS rid,
                                       bm25(sentences_fts) * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                                           1.0 + coalesce(max(0.0, (? - m.jd) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                                       )) AS score,
                                       m.jd AS jd
                                FROM sentences_fts f
                                JOIN sentences_fts_meta m ON m.rowid = f.rowid
                                WHERE sentences_fts MATCH ?
                                ORDER BY score ASC, jd DESC, f.rowid DESC
                                LIMIT ?
                            )
                            SELECT s.rowid, s.start, s.source, top.score
                            FROM top
                            JOIN sentences s ON s.rowid = top.rid
                            ORDER BY top.score ASC, s.start DESC, s.rowid DESC""",
                        (now_jd, fts_expr, cand_k),
                    ).fetchall()
                else:
                    rows = cur.execute(
                        f"""WITH scored AS (
                                SELECT s.rowid, s.start, s.source,
                                       bm25(sentences_fts) * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                                           1.0 + coalesce(max(0.0, (? - m.jd) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                                       )) AS score
                                FROM sentences_fts
                                JOIN sentences_fts_meta m ON m.rowid = sentences_fts.rowid
                                JOIN sentences s ON s.rowid = sentences_fts.rowid
                                WHERE sentences_fts MATCH ?{sent_push_sql}
                                ORDER BY score ASC, s.start DESC, s.rowid DESC
                                LIMIT ?
                            )
                            SELECT rowid, start, source, score FROM scored""",
                        (now_jd, fts_expr, *sent_push_args, cand_k),
                    ).fetchall()
                if not rows and not l1_scores:
                    return []
                if rows:
                    row_cids, row_starts = _resolve_conv_for_rows(c, [(src, st) for _, st, src, _ in rows])
                    conv_start_by_id.update(row_starts)
                    for (rid, st, _, sc), cid in zip(rows, row_cids):
                        if cid is not None and (valid_cid_set is None or cid in valid_cid_set):
                            _push_top2(best_l2, cid, (sc, st, rid))

                if len(rows) >= cand_k:
                    last_score = float(rows[-1][3])
                    truncated = True
                    all_cids_cand = set(best_l2) | set(l1_scores)
                    certified = False
                    if len(all_cids_cand) >= limit:
                        prelim = [
                            (
                                _combine(best_l2[cid][0][0] if cid in best_l2 else None, l1_scores.get(cid)),
                                conv_start_by_id[cid],
                                cid,
                            )
                            for cid in all_cids_cand
                        ]
                        prelim.sort(key=lambda x: x[2])
                        prelim.sort(key=lambda x: x[1], reverse=True)
                        prelim.sort(key=lambda x: x[0])
                        cutoff = prelim[limit - 1][0]
                        if cutoff < last_score:
                            # Any L1-only conv whose potential L2 bonus could reach <= cutoff must be resolved
                            l1_missing = [
                                cid
                                for cid, l1_sc in l1_scores.items()
                                if cid not in best_l2 and _combine(last_score, l1_sc) <= cutoff
                            ]
                            if not l1_missing:
                                certified = True
                            elif len(l1_missing) <= 60:
                                extra_l2 = _fetch_l2_hits_for_convs(l1_missing, fts_expr)
                                best_l2.update(extra_l2)
                                refreshed_cids.update(l1_missing)
                                certified = True
                    if not certified:
                        if valid_convs is None:
                            valid_convs, valid_cid_set = _get_valid_convs()
                        best_l2 = _scan_full_relevance(valid_convs, valid_cid_set)
                        for cid, cs, _, _, _ in valid_convs:
                            conv_start_by_id[cid] = cs
                        truncated = False

        all_cids = set(best_l2) | set(l1_scores)
        if not all_cids:
            return []
        missing_starts = [cid for cid in all_cids if cid not in conv_start_by_id]
        if missing_starts:
            _, _, all_conv_map = _all_convs_cached(c)
            for cid in missing_starts:
                conv_start_by_id[cid] = all_conv_map[cid][0]
        ranked = [
            (
                _combine(best_l2[cid][0][0] if cid in best_l2 else None, l1_scores.get(cid)),
                conv_start_by_id[cid],
                cid,
            )
            for cid in all_cids
        ]
        ranked.sort(key=lambda x: x[2])
        ranked.sort(key=lambda x: x[1], reverse=True)
        ranked.sort(key=lambda x: x[0])
        if limit > 0:
            ranked = ranked[:limit]
        winner_ids = [cid for _, _, cid in ranked]

        # Ensure Top-2 sentence hits are 100% complete for every winning conversation when Top-K truncated
        if truncated:
            need_hits = [
                cid
                for cid in winner_ids
                if cid not in refreshed_cids
                and (cid not in best_l2 or len(best_l2[cid]) < 2 or best_l2[cid][1][0] >= last_score)
            ]
            if need_hits:
                refreshed = _fetch_l2_hits_for_convs(need_hits, fts_expr)
                for cid in need_hits:
                    if cid in refreshed:
                        best_l2[cid] = refreshed[cid]

        hit_rids_by_conv = {
            cid: [rid for _, _, rid in best_l2[cid][:2]]
            for cid in winner_ids
            if cid in best_l2
        }
        return _hydrate(winner_ids, hit_rids_by_conv, is_fuzzy)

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
    """The todo with this id, from its conversation's summary or an active L2 episode's summary."""
    cid = id.split(":", 1)[0]
    if episodes_enabled() and (ep := episode(cid)) and ep.get("status") == "active":
        ts = (ep.get("summary") or {}).get("todos") or []
        return next((t for i, t in zip(todo_ids(ep["id"], ts), ts) if i == id), None)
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
    """Todos given new ids (a merge, a split; old to new): their automatic marks, gate verdicts and groups follow."""
    for old, new in ids.items():
        c.execute("UPDATE todo_auto SET todo = ?, conv = ? WHERE todo = ?", (new, new.split(":", 1)[0], old))
        c.execute("UPDATE todo_gate SET todo = ?, conv = ? WHERE todo = ?", (new, new.split(":", 1)[0], old))
        c.execute("UPDATE todo_same SET id = ? WHERE id = ?", (new, old))
        c.execute("UPDATE todo_same SET head = ? WHERE head = ?", (new, old))


def todos_since(lo: str, hi: str) -> list[tuple[dict, str, dict]]:
    """(conversation_or_episode, id, todo) of the done summaries started in [lo, hi), newest first.
    When episodes are enabled for the tenant, active episode members are excluded and replaced by their episode's
    deduplicated todos."""
    member_map = active_episode_member_map()
    out = []
    for r in conn().execute("SELECT c.*, s.body FROM conversations c JOIN summaries s ON s.conversation = c.id"
                            " WHERE c.start >= ? AND c.start < ? AND s.status = 'done' ORDER BY c.start DESC", (lo, hi)):
        conv = _conversation(r)
        if conv["id"] in member_map:
            continue
        ts = json.loads(r["body"]).get("todos") or []
        out += [(conv, i, t) for i, t in zip(todo_ids(conv["id"], ts), ts)]
    if episodes_enabled():
        for ep in episodes(lo, hi, status="active"):
            ts = (ep.get("summary") or {}).get("todos") or []
            out += [(ep, i, t) for i, t in zip(todo_ids(ep["id"], ts), ts)]
        out.sort(key=lambda x: x[0]["start"], reverse=True)
    return out


def sources(ids: set[str]) -> list[dict]:
    """Where each todo of a group was said, the first first: {id, conv, at, quote, title, start}."""
    out = []
    for i in sorted(ids):
        cid = i.split(":", 1)[0]
        if (t := todo(i)) is not None:
            if episodes_enabled() and (ep := episode(cid)) and ep.get("status") == "active":
                out.append({"id": i, "conv": ep["id"], "episode_id": ep["id"], "at": t.get("at"), "quote": t.get("quote"),
                            "title": (ep.get("summary") or {}).get("title"), "start": ep["start"]})
            elif c := conversation(cid):
                out.append({"id": i, "conv": cid, "at": t.get("at"), "quote": t.get("quote"), "title": (summary(cid) or {}).get("title"), "start": c["start"]})
    return out


def mark_todos(ids: list[str], mark: str | None):
    """Mark these todos done or wrong; None drops their marks (the undo).
    Marks explicitly set or cleared on an active L2 episode todo mirror onto its mapped L1 source_todo_ids,
    and marks set or cleared on an L1 todo mirror onto its active L2 episode todo when all mapped source todos
    for that episode item share the same mark state."""
    resolved: list[str] = []
    mirrored: list[str] = []
    touched_l1: list[str] = []
    ep_on = episodes_enabled()
    for raw_id in ids:
        cid = raw_id.split(":", 1)[0]
        if ep_on and (ep := episode(cid)) and ep.get("status") == "active":
            resolved.append(raw_id)
            ts = (ep.get("summary") or {}).get("todos") or []
            matched = next((t for tid, t in zip(todo_ids(ep["id"], ts), ts) if tid == raw_id), None)
            for src_id in (matched or {}).get("source_todo_ids") or []:
                if isinstance(src_id, str) and ":" in src_id:
                    mirrored.append(resolve_todo(src_id))
        else:
            r_id = resolve_todo(raw_id)
            resolved.append(r_id)
            touched_l1.append(r_id)
    all_ids = list(dict.fromkeys(resolved + mirrored))
    with tx() as c:
        now = dt.datetime.now().isoformat(timespec="seconds")
        if mark is None:
            c.executemany("DELETE FROM todo_marks WHERE id = ?", [(i,) for i in all_ids])
        else:
            c.executemany("INSERT OR REPLACE INTO todo_marks VALUES (?, ?, ?, ?)", [(i, i.split(":", 1)[0], mark, now) for i in all_ids])

        # Bidirectional sync: L1 -> active Episode todo when all mapped source_todo_ids share the same mark state
        if ep_on and touched_l1:
            touched_set = set(touched_l1)
            seen_eps: set[str] = set()
            for l1_tid in touched_l1:
                l1_cid = l1_tid.split(":", 1)[0]
                ep = episode_for_conversation(l1_cid, active_only=True, c=c)
                if not ep or ep["id"] in seen_eps:
                    continue
                seen_eps.add(ep["id"])
                ep_ts = (ep.get("summary") or {}).get("todos") or []
                for ep_tid, ep_t in zip(todo_ids(ep["id"], ep_ts), ep_ts):
                    srcs = [resolve_todo(s) for s in (ep_t.get("source_todo_ids") or []) if isinstance(s, str) and ":" in s]
                    if not srcs or not (touched_set & set(srcs)):
                        continue
                    ph = ",".join("?" * len(srcs))
                    cur_marks = {
                        r[0]: r[1]
                        for r in c.execute(f"SELECT id, mark FROM todo_marks WHERE id IN ({ph})", srcs).fetchall()
                    }
                    states = {cur_marks.get(s) for s in srcs}
                    if len(states) == 1:
                        unified_mark = next(iter(states))
                        if unified_mark is None:
                            c.execute("DELETE FROM todo_marks WHERE id = ?", (ep_tid,))
                        else:
                            c.execute("INSERT OR REPLACE INTO todo_marks VALUES (?, ?, ?, ?)", (ep_tid, ep["id"], unified_mark, now))
                    else:
                        c.execute("DELETE FROM todo_marks WHERE id = ?", (ep_tid,))


def preserve_todos(conv: str, old: list[dict], new: list[dict], c: sqlite3.Connection) -> list[dict]:
    """Pin a uniquely matched action to its old ID; keep unmatched marked actions unchanged. Marks never move.
    Text, else quote, must match uniquely on both sides with the same owner/recipient. New actions get fresh IDs,
    so a removed action's ID (including a cached recap's) cannot be reused by another action. A mark here is one by
    hand, an automatic one (todo_auto: its evidence and undo stay shown) or a group of the same (todo_same)."""
    marks = {r[0] for r in c.execute("SELECT id FROM todo_marks WHERE conv = ? UNION SELECT todo FROM todo_auto WHERE conv = ? AND kind != 'seen'"
                                     " UNION SELECT todo FROM todo_gate WHERE conv = ? AND restored_at IS NOT NULL"
                                     " UNION SELECT id FROM todo_same UNION SELECT head FROM todo_same", (conv, conv, conv))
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
    v8 on date them. Not closed: no mark, none automatic that closes it (shut_todos), and not folded by todo_gate when on.
    Todos merged as one (todo_same) are one, the newest said with a due (a due put off is the one that counts), with
    sources: where each was said. When tenant episodes is on, active episode member L1 todos are excluded and replaced by
    their episode's deduplicated todos."""
    closed, shut, folded, al, auto, same, newest = closed_todos(), shut_todos(), folded_todos(), aliases(), auto_marks(), same_todos(), {}
    member_map = active_episode_member_map()
    for r in conn().execute("SELECT c.*, s.body FROM summaries s JOIN conversations c ON c.id = s.conversation"
                            " WHERE s.prompt_version >= 8 AND s.status = 'done'"):
        conv = _conversation(r)
        if conv["id"] in member_map:
            continue
        s = json.loads(r["body"])
        for i, t in visible_todos(conv["id"], s.get("todos") or [], folded=folded):
            said = t.get("at") or conv["start"]
            if t.get("owner") == "我" and t.get("due_date") and i not in shut and said > newest.get(h := same.get(i, i), ("",))[0]:
                newest[h] = (said, conv, s, i, t)
    if episodes_enabled():
        for ep in episodes(status="active"):
            s = ep.get("summary") or {}
            ts = s.get("todos") or []
            for i, t in zip(todo_ids(ep["id"], ts), ts):
                if i in folded:
                    continue
                said = t.get("at") or ep["start"]
                if t.get("owner") == "我" and t.get("due_date") and i not in shut and said > newest.get(h := same.get(i, i), ("",))[0]:
                    newest[h] = (said, ep, s, i, t)
    out = []
    for h, (_, conv, s, i, t) in newest.items():
        if t["due_date"] <= day:
            age = (dt.date.fromisoformat(day) - dt.date.fromisoformat(t["due_date"])).days
            extra = {}
            if conv.get("kind") == "episode":
                extra["episode_id"] = conv["id"]
                if t.get("source_conv"):
                    extra["source_conv"] = t["source_conv"]
            out.append({**todo_view(conv, s, i, t, closed, al, auto), **extra, "age_days": age,
                        "stale": age > (3 if any(w in (t.get("due") or "") for w in SAME_DAY) else 7),
                        **({"sources": sources(group_of(h, same))} if h in same.values() else {})})
    return sorted(out, key=lambda t: (t["due_date"], t["conv"]))


def auto_todos(since: str) -> list[dict]:
    """The todos (anyone's) closed automatically since then and not undone, one per group, the last judged first: as the
    due list has them (todo_view) with their owner, and with sources when merged. Folded todos are excluded when todo_gate is on;
    active episode member L1 todos are excluded when episodes is on."""
    closed, folded, al, auto, same, out = closed_todos(), folded_todos(), aliases(), auto_marks(), same_todos(), {}
    member_map = active_episode_member_map()
    for i, r in auto.items():
        cid = i.split(":", 1)[0]
        if cid in member_map:
            continue
        if r["kind"] in CLOSE and r["at"] >= since and i not in folded and (h := same.get(i, i)) not in out and (t := todo(i)) is not None:
            if episodes_enabled() and (ep := episode(cid)) and ep.get("status") == "active":
                out[h] = {**todo_view(ep, ep.get("summary") or {}, i, t, closed, al, auto), "episode_id": ep["id"], "owner": t.get("owner")}
            elif c := conversation(cid):
                out[h] = {**todo_view(c, summary(c["id"]) or {}, i, t, closed, al, auto), "owner": t.get("owner")}
            else:
                continue
            if len(g := group_of(i, same)) > 1:
                out[h]["sources"] = sources(g)
    return sorted(out.values(), key=lambda v: v["auto"]["judged_at"], reverse=True)


def auto_closed_on(day: str) -> int:
    """How many todos (groups) were closed automatically on day (YYYY-MM-DD) and stay so, excluding folded todos when todo_gate is on."""
    folded = folded_todos()
    member_map = active_episode_member_map()
    return len({(r["todo"], r["kind"], r["at"]) for i, r in auto_marks().items()
                if r["kind"] in CLOSE and r["at"][:10] == day and i not in folded and i.split(":", 1)[0] not in member_map})


def put_todo_gates(rows: list[dict], c: sqlite3.Connection | None = None):
    """Persist todo_gate verdicts for one or more todos, preserving any prior owner restore."""
    if not rows:
        return
    sql = (
        "INSERT INTO todo_gate (todo, conv, decision, l0_rule, horizon, status, audience, relation, specificity,"
        " reason, model, prompt_version, fail_open, judged_at, restored_at)"
        " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)"
        " ON CONFLICT(todo) DO UPDATE SET"
        " conv=excluded.conv, decision=excluded.decision, l0_rule=excluded.l0_rule,"
        " horizon=excluded.horizon, status=excluded.status, audience=excluded.audience,"
        " relation=excluded.relation, specificity=excluded.specificity, reason=excluded.reason,"
        " model=excluded.model, prompt_version=excluded.prompt_version, fail_open=excluded.fail_open,"
        " judged_at=excluded.judged_at, restored_at=todo_gate.restored_at"
    )
    params = [
        (
            r["todo"], r["conv"], r["decision"], r.get("l0_rule"),
            r.get("horizon"), r.get("status"), r.get("audience"), r.get("relation"), r.get("specificity"),
            r.get("reason") or "", r.get("model"), r.get("prompt_version"),
            1 if r.get("fail_open") else 0,
            r.get("judged_at") or dt.datetime.now().isoformat(timespec="seconds"),
        )
        for r in rows
    ]
    if c is not None:
        c.executemany(sql, params)
    else:
        with tx() as t:
            t.executemany(sql, params)


def todo_gates(conv: str | None = None) -> dict[str, dict]:
    """Todo id to raw todo_gate row dict (for one conversation or the whole store)."""
    if conv is None:
        cur = conn().execute("SELECT * FROM todo_gate")
    else:
        cur = conn().execute("SELECT * FROM todo_gate WHERE conv = ?", (resolve_conversation(conv),))
    return {r["todo"]: dict(r) for r in cur}


def todo_gate_row(id: str) -> dict | None:
    """One todo's raw todo_gate row, or None."""
    r = conn().execute("SELECT * FROM todo_gate WHERE todo = ?", (resolve_todo(id),)).fetchone()
    return dict(r) if r else None


def gate_view(r: dict | None) -> dict | None:
    """A todo_gate row as the HTTP API returns it."""
    return r and {
        "decision": r["decision"],
        "l0_rule": r["l0_rule"],
        "horizon": r["horizon"],
        "status": r["status"],
        "audience": r["audience"],
        "relation": r["relation"],
        "specificity": r["specificity"],
        "reason": r["reason"],
        "model": r["model"],
        "prompt_version": r["prompt_version"],
        "fail_open": bool(r["fail_open"]),
        "judged_at": r["judged_at"],
        "restored": r["restored_at"] is not None,
        "restored_at": r["restored_at"],
    }


def folded_todos() -> set[str]:
    """Todo ids currently folded by todo_gate: non-empty only when the tenant's todo_gate is 'on'."""
    if tenant.T().todo_gate != "on":
        return set()
    return {r[0] for r in conn().execute("SELECT todo FROM todo_gate WHERE decision = 'fold' AND restored_at IS NULL")}


def visible_todos(conv: str | dict, todos: list[dict] | None = None, folded: set[str] | None = None) -> list[tuple[str, dict]]:
    """(todo_id, todo) pairs for a conversation excluding folded todos when todo_gate is 'on'."""
    if isinstance(conv, dict):
        cid = conv["id"]
        ts = ((conv.get("summary") or {}).get("todos") or []) if todos is None else todos
    else:
        cid = resolve_conversation(conv)
        ts = ((summary(cid) or {}).get("todos") or []) if todos is None else todos
    if not ts:
        return []
    hidden = folded_todos() if folded is None else folded
    return [(i, t) for i, t in zip(todo_ids(cid, ts), ts) if i not in hidden]


def set_todo_restored(id: str, restored: bool) -> dict | None:
    """Restore (or un-restore) a folded todo; returns updated row dict, or None when no folded gate row exists."""
    tid = resolve_todo(id)
    now = dt.datetime.now().isoformat(timespec="seconds") if restored else None
    with tx() as c:
        cur = c.execute("UPDATE todo_gate SET restored_at = ? WHERE todo = ? AND decision = 'fold'", (now, tid))
        if not cur.rowcount:
            return None
        r = c.execute("SELECT * FROM todo_gate WHERE todo = ?", (tid,)).fetchone()
        return dict(r) if r else None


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
    body = json.dumps(p, ensure_ascii=False)
    c = conn()
    c.execute("INSERT OR REPLACE INTO profiles VALUES (?, ?)", (p["name"], body))
    ensure_contact(c, p["name"], profile_body=body)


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


def add_curation(conv: str, device: str | None, mode: str, curated_depth: int, action: str, spans: list[dict],
                 applied_cuts: list[str], parts: list[str], tool_trace: list[dict], reason: str = "",
                 model: str | None = None, prompt_version: int | None = None,
                 c: sqlite3.Connection | None = None) -> int:
    """Record one Curator Agent audit decision (curator.py)."""
    cur = (c or conn()).execute(
        "INSERT INTO curations (conv, device, at, mode, curated_depth, action, spans, applied_cuts, parts, tool_trace, reason, model, prompt_version) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        (conv, device, dt.datetime.now().isoformat(timespec="seconds"), mode, curated_depth, action,
         json.dumps(spans, ensure_ascii=False), json.dumps(applied_cuts, ensure_ascii=False),
         json.dumps(parts, ensure_ascii=False), json.dumps(tool_trace, ensure_ascii=False),
         reason, model, prompt_version),
    )
    return cur.lastrowid


def mark_curation_unsplit(curation_id: int, c: sqlite3.Connection | None = None) -> None:
    """Mark a curation record as rolled back so repeated unsplit_curation calls stay idempotent."""
    (c or conn()).execute(
        "UPDATE curations SET unsplit_at = ? WHERE id = ?",
        (dt.datetime.now().isoformat(timespec="seconds"), curation_id),
    )


def curations(conv_id: str | None = None) -> list[dict]:
    """Curator Agent audit records, newest first; filtered by conversation ID when given."""
    q = "SELECT * FROM curations WHERE conv = ? ORDER BY id DESC" if conv_id else "SELECT * FROM curations ORDER BY id DESC"
    args = (conv_id,) if conv_id else ()
    out = []
    for r in conn().execute(q, args).fetchall():
        d = dict(r)
        for k in ("spans", "applied_cuts", "parts", "tool_trace"):
            d[k] = json.loads(d[k])
        out.append(d)
    return out


# L2 Episodes (episodes.py)

def episodes_enabled() -> bool:
    """Tenant-isolated switch for L2 Episodes: off by default in multi-tenant servers (opt in per tenant via
    `"episodes": true` in tenants.json). `EPISODES_ENABLED=0` globally disables; `EPISODES_ENABLED=1` enables only
    in single-tenant setups."""
    env = os.environ.get("EPISODES_ENABLED")
    if env is not None and env.strip().lower() in ("0", "false", "off", "no"):
        return False
    t = tenant.current.get(None)
    if t is not None and t.episodes:
        return True
    if env is not None and env.strip().lower() in ("1", "true", "on", "yes"):
        from alldayrec import core
        return len(core.TENANTS) <= 1
    return False


def _episode_row(r: sqlite3.Row, member_ids: list[str]) -> dict:
    cut_markers = json.loads(r["cut_markers"]) if r["cut_markers"] else []
    summ = json.loads(r["summary"]) if r["summary"] else {}
    interruption_count = sum(1 for m in cut_markers if isinstance(m, dict) and m.get("kind") == "interruption")
    return {
        "id": r["id"],
        "kind": "episode",
        "episode_id": r["id"],
        "device": r["device"],
        "start": r["start"],
        "end": r["end"],
        "state": "closed",
        "participants": json.loads(r["participants"]) if r["participants"] else [],
        "speech_s": r["speech_s"],
        "sentences": r["sentences"],
        "status": r["status"],
        "summary": summ,
        "cut_markers": cut_markers,
        "member_ids": member_ids,
        "member_count": len(member_ids),
        "interruption_count": interruption_count,
        "reason": r["reason"] or "",
        "model": r["model"],
        "prompt_version": r["prompt_version"],
        "created_at": r["created_at"],
        "updated_at": r["updated_at"],
        "unmerged_at": r["unmerged_at"],
    }


def _episode_members_map(ep_ids: list[str], c: sqlite3.Connection | None = None) -> dict[str, list[str]]:
    if not ep_ids:
        return {}
    con = c or conn()
    out: dict[str, list[str]] = {eid: [] for eid in ep_ids}
    for i in range(0, len(ep_ids), 500):
        chunk = ep_ids[i : i + 500]
        ph = ",".join("?" * len(chunk))
        for r in con.execute(
            f"SELECT episode_id, conv_id FROM episode_members WHERE episode_id IN ({ph}) ORDER BY episode_id, ord ASC",
            chunk,
        ).fetchall():
            out.setdefault(r["episode_id"], []).append(r["conv_id"])
    return out


def episode(ep_id: str, c: sqlite3.Connection | None = None) -> dict | None:
    """Fetch one L2 episode by ID with ordered member_ids, or None."""
    con = c or conn()
    try:
        r = con.execute("SELECT * FROM episodes WHERE id = ?", (ep_id,)).fetchone()
    except sqlite3.OperationalError:
        return None  # legacy read-only DB from before episodes migration
    if not r:
        return None
    members = _episode_members_map([ep_id], con).get(ep_id, [])
    return _episode_row(r, members)


def episodes(lo: str | None = None, hi: str | None = None, *, status: str | None = "active",
             c: sqlite3.Connection | None = None) -> list[dict]:
    """L2 episodes: all newest first, or [lo, hi) by start oldest first."""
    con = c or conn()
    clauses, args = [], []
    if status is not None:
        clauses.append("status = ?")
        args.append(status)
    if lo:
        clauses.append("start >= ? AND start < ?")
        args.extend((lo, hi))
    q = "SELECT * FROM episodes" + (" WHERE " + " AND ".join(clauses) if clauses else "")
    q += " ORDER BY start ASC" if lo else " ORDER BY start DESC"
    try:
        rows = con.execute(q, args).fetchall()
    except sqlite3.OperationalError:
        return []  # legacy read-only DB from before episodes migration
    if not rows:
        return []
    mmap = _episode_members_map([r["id"] for r in rows], con)
    return [_episode_row(r, mmap.get(r["id"], [])) for r in rows]


def episode_for_conversation(conv_id: str, *, active_only: bool = True,
                             c: sqlite3.Connection | None = None) -> dict | None:
    """Return the L2 episode containing conv_id (resolved through aliases), or None."""
    con = c or conn()
    cid = resolve_conversation(conv_id)
    sql = ("SELECT e.id FROM episode_members em JOIN episodes e ON e.id = em.episode_id"
           " WHERE em.conv_id = ?" + (" AND e.status = 'active'" if active_only else "") +
           " ORDER BY e.updated_at DESC LIMIT 1")
    try:
        r = con.execute(sql, (cid,)).fetchone()
    except sqlite3.OperationalError:
        return None
    return episode(r["id"], con) if r else None


def active_episode_member_map(c: sqlite3.Connection | None = None) -> dict[str, str]:
    """Map of {conv_id: episode_id} for all active L2 episodes; empty dict when tenant episodes is off."""
    if not episodes_enabled():
        return {}
    con = c or conn()
    try:
        rows = con.execute(
            "SELECT em.conv_id, em.episode_id FROM episode_members em"
            " JOIN episodes e ON e.id = em.episode_id WHERE e.status = 'active'"
        ).fetchall()
    except sqlite3.OperationalError:
        return {}
    return {r["conv_id"]: r["episode_id"] for r in rows}


def unmerged_episode_peers(conv_id: str, c: sqlite3.Connection | None = None) -> set[str]:
    """All peer conversation IDs that were explicitly unmerged from an episode alongside conv_id.

    Automatic L1-mutation invalidations (`reason = 'invalidated_by_l1_mutation'`) are excluded so
    newly settled L1 conversations remain eligible for fresh L2 evaluation."""
    con = c or conn()
    cid = resolve_conversation(conv_id)
    peers: set[str] = set()
    lock = kv(f"episode_unmerged_lock:{cid}")
    if isinstance(lock, dict):
        peers.update(p for p in (lock.get("peers") or []) if isinstance(p, str))
    try:
        rows = con.execute(
            "SELECT em2.conv_id FROM episode_members em1"
            " JOIN episodes e ON e.id = em1.episode_id"
            " JOIN episode_members em2 ON em2.episode_id = e.id"
            " WHERE em1.conv_id = ? AND e.status = 'unmerged'"
            " AND COALESCE(e.reason, '') != 'invalidated_by_l1_mutation' AND em2.conv_id != ?",
            (cid, cid),
        ).fetchall()
        peers.update(r["conv_id"] for r in rows)
    except sqlite3.OperationalError:
        pass
    return peers


def put_episode(ep: dict, member_ids: list[str], c: sqlite3.Connection | None = None) -> None:
    """Atomically upsert an L2 episode and its ordered member list (enforces len(member_ids) >= 2)."""
    if len(member_ids) < 2:
        raise ValueError("L2 episode must contain at least 2 member conversations (lazy creation)")

    def _write(t: sqlite3.Connection):
        now = dt.datetime.now().isoformat(timespec="seconds")
        created = ep.get("created_at") or now
        updated = ep.get("updated_at") or now
        t.execute(
            """INSERT OR REPLACE INTO episodes
               (id, device, start, end, participants, speech_s, sentences, status, summary, cut_markers,
                reason, model, prompt_version, created_at, updated_at, unmerged_at)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                ep["id"],
                ep.get("device"),
                ep["start"],
                ep["end"],
                json.dumps(ep.get("participants") or [], ensure_ascii=False),
                float(ep.get("speech_s") or 0.0),
                int(ep.get("sentences") or 0),
                ep.get("status") or "active",
                json.dumps(ep.get("summary") or {}, ensure_ascii=False),
                json.dumps(ep.get("cut_markers") or [], ensure_ascii=False),
                ep.get("reason") or "",
                ep.get("model"),
                ep.get("prompt_version"),
                created,
                updated,
                ep.get("unmerged_at"),
            ),
        )
        t.execute("DELETE FROM episode_members WHERE episode_id = ?", (ep["id"],))
        t.executemany(
            "INSERT INTO episode_members (episode_id, conv_id, ord) VALUES (?, ?, ?)",
            [(ep["id"], cid, idx) for idx, cid in enumerate(member_ids)],
        )

    if c is not None:
        _write(c)
    else:
        with tx() as t:
            _write(t)


def mark_episode_unmerged(ep_id: str, c: sqlite3.Connection | None = None, *, reason: str | None = None) -> str:
    """Mark an L2 episode as unmerged (keeps rows for audit & idempotency)."""
    now = dt.datetime.now().isoformat(timespec="seconds")
    con = c or conn()
    if reason is not None:
        con.execute(
            "UPDATE episodes SET status = 'unmerged', reason = ?, unmerged_at = ?, updated_at = ? WHERE id = ?",
            (reason, now, now, ep_id),
        )
    else:
        con.execute(
            "UPDATE episodes SET status = 'unmerged', unmerged_at = ?, updated_at = ? WHERE id = ?",
            (now, now, ep_id),
        )
    return now


def invalidate_episodes_for_convs(conv_ids, c: sqlite3.Connection) -> list[dict]:
    """Atomically unmerge any active L2 Episode containing one of `conv_ids` during an L1 structural mutation
    (split.apply, split.unsplit, late_merge.merge, late_merge.attach).

    Syncs any Episode todo_marks back onto their mapped L1 source_todo_ids (INSERT OR REPLACE), clears
    episode_checked so the mutated L1 parts can be re-evaluated once settled, and intentionally does NOT write
    a permanent episode_unmerged_lock. Records invalidated episodes on the current tenant for async WS broadcast."""
    cids = list(dict.fromkeys(cid for cid in conv_ids if isinstance(cid, str) and cid))
    if not cids:
        return []
    ph = ",".join("?" * len(cids))
    try:
        ep_ids = [
            r[0]
            for r in c.execute(
                f"SELECT DISTINCT e.id FROM episodes e"
                f" JOIN episode_members em ON em.episode_id = e.id"
                f" WHERE e.status = 'active' AND em.conv_id IN ({ph})",
                cids,
            ).fetchall()
        ]
    except sqlite3.OperationalError:
        return []
    if not ep_ids:
        return []

    invalidated: list[dict] = []
    affected_days: set[str] = set()
    for ep_id in ep_ids:
        ep = episode(ep_id, c)
        if not ep or ep.get("status") != "active":
            continue
        member_ids = list(ep.get("member_ids") or [])
        ep_todos = (ep.get("summary") or {}).get("todos") or []
        ep_marks = {
            r[0]: (r[1], r[2])
            for r in c.execute("SELECT id, mark, at FROM todo_marks WHERE conv = ?", (ep_id,)).fetchall()
        }
        for tid, td in zip(todo_ids(ep_id, ep_todos), ep_todos):
            if tid not in ep_marks:
                continue
            mk, at = ep_marks[tid]
            for src_id in td.get("source_todo_ids") or []:
                if isinstance(src_id, str) and ":" in src_id:
                    resolved = resolve_todo(src_id)
                    c.execute(
                        "INSERT OR REPLACE INTO todo_marks VALUES (?, ?, ?, ?)",
                        (resolved, resolved.split(":", 1)[0], mk, at),
                    )
        mark_episode_unmerged(ep_id, c, reason="invalidated_by_l1_mutation")
        for mid in member_ids:
            put_kv(f"episode_checked:{mid}", None, c)
        if ep.get("start"):
            affected_days.add(ep["start"][:10])
        if ep.get("end"):
            affected_days.add(ep["end"][:10])
        rec = {"id": ep_id, "member_ids": member_ids}
        invalidated.append(rec)
        if (cur_t := tenant.current.get(None)) is not None:
            cur_t.invalidated_episodes.append(rec)
    if affected_days:
        stale_recaps(affected_days, c)
    return invalidated


# Per-conversation sealed audio index, audio retention policy, and hard conversation deletion

AUDIO_RETENTION_DAYS_ALLOWED = (None, 0, 30, 90)
_on_conversation_deleted_hooks: list = []


def normalize_audio_retention(value) -> int | None:
    """Validate and normalize audio_retention_days: None/'forever' (default), 0, 30, or 90."""
    if value is None:
        return None
    if isinstance(value, bool):
        raise ValueError("audio_retention_days must be null/'forever', 0, 30, or 90")
    if isinstance(value, str):
        v = value.strip().lower()
        if v in ("", "null", "none", "forever"):
            return None
        if v in ("0", "30", "90"):
            return int(v)
        raise ValueError("audio_retention_days must be null/'forever', 0, 30, or 90")
    if isinstance(value, int) and value in (0, 30, 90):
        return value
    raise ValueError("audio_retention_days must be null/'forever', 0, 30, or 90")


def audio_retention_days() -> int | None:
    """Tenant's configured original audio retention period in days; None means forever (default)."""
    raw = kv("audio_retention_days")
    if raw is None:
        return None
    try:
        return normalize_audio_retention(raw)
    except ValueError:
        return None


def set_audio_retention_days(value, c: sqlite3.Connection | None = None) -> int | None:
    """Persist validated audio_retention_days (None/'forever', 0, 30, 90) in tenant kv."""
    days = normalize_audio_retention(value)
    put_kv("audio_retention_days", days, c)
    return days


def conversation_audio_rows(conv_id: str, c: sqlite3.Connection | None = None) -> list[dict]:
    """Ordered per-conversation sealed Opus objects for conv_id (resolved through aliases)."""
    con = c or conn()
    cid = resolve_conversation(conv_id)
    try:
        rows = con.execute(
            "SELECT * FROM conversation_audio WHERE conv_id = ? ORDER BY part ASC",
            (cid,),
        ).fetchall()
    except sqlite3.OperationalError:
        return []
    return [dict(r) for r in rows]


def put_conversation_audio(rows: list[dict], c: sqlite3.Connection | None = None) -> None:
    """Replace a conversation's sealed audio rows atomically."""
    if not rows:
        return
    conv_id = rows[0]["conv_id"]
    now = dt.datetime.now().isoformat(timespec="seconds")

    def _write(t: sqlite3.Connection):
        t.execute("DELETE FROM conversation_audio WHERE conv_id = ?", (conv_id,))
        t.executemany(
            """INSERT INTO conversation_audio
               (conv_id, part, device, start_ms, end_ms, path, size, sha256, codec, created_at)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            [
                (
                    r["conv_id"],
                    int(r.get("part", idx)),
                    r.get("device"),
                    int(r["start_ms"]),
                    int(r["end_ms"]),
                    r["path"],
                    int(r["size"]),
                    r.get("sha256"),
                    r.get("codec") or "opus",
                    r.get("created_at") or now,
                )
                for idx, r in enumerate(rows)
            ],
        )

    if c is not None:
        _write(c)
    else:
        with tx(durable=True) as t:
            _write(t)


def register_on_conversation_deleted(fn):
    """Register a callback `fn(conv_id)` invoked after a conversation is hard-deleted (e.g. voiceprint retraction)."""
    if fn not in _on_conversation_deleted_hooks:
        _on_conversation_deleted_hooks.append(fn)
    return fn


def unregister_on_conversation_deleted(fn) -> None:
    """Remove a previously registered `on_conversation_deleted` callback."""
    if fn in _on_conversation_deleted_hooks:
        _on_conversation_deleted_hooks.remove(fn)


def on_conversation_deleted(conv_id: str) -> None:
    """Post-delete hook slot for downstream consumers (e.g. voiceprint pool retraction)."""
    for fn in list(_on_conversation_deleted_hooks):
        try:
            fn(conv_id)
        except Exception:
            log.exception("on_conversation_deleted hook %r failed for %s", fn, conv_id)


def _all_alias_ids(t: sqlite3.Connection, canonical_id: str) -> list[str]:
    """Return [canonical_id, ...old_ids] for every alias transitively pointing to canonical_id."""
    found = {canonical_id}
    frontier = [canonical_id]
    while frontier:
        ph = ",".join("?" * len(frontier))
        rows = t.execute(f"SELECT old FROM conversation_aliases WHERE new IN ({ph})", frontier).fetchall()
        nxt = [r[0] for r in rows if r[0] not in found]
        found.update(nxt)
        frontier = nxt
    return sorted(found)


def exclusive_conv_pieces(
    t: sqlite3.Connection,
    exclude_conv_ids: list[str],
    device: str | None,
    a_ms: int,
    b_ms: int,
    *,
    require_finalized: bool = False,
) -> tuple[list[tuple[str, int]], set[str]]:
    """Return `(pieces_to_delete, touched_paths)` for pieces overlapping `[a_ms, b_ms]` that are NOT
    shared with any other conversation (`id NOT IN exclude_conv_ids`).

    Crucially checks other conversations against the FULL bounding span of the candidate pieces
    `[min(p_start), max(p_end)]`, so a long imported piece spanning two non-overlapping conversations
    A and B is never deleted when A is deleted or sealed.
    When `require_finalized=True` (used by seal drop_pieces), also keeps any piece whose tail extends past
    `finalized_to:<device>` or overlaps an open `late_spans` entry so untranscribed tail audio is never lost.
    """
    piece_rows = t.execute(
        "SELECT device, start_ms, seconds, path FROM pieces WHERE (? IS NULL OR device = ?) AND start_ms < ? AND start_ms + seconds * 1000 > ?",
        (device, device, b_ms, a_ms),
    ).fetchall()
    if not piece_rows:
        return [], set()

    min_p_start = min(r[1] for r in piece_rows)
    max_p_end = max(round(r[1] + r[2] * 1000) for r in piece_rows)
    span_lo = dt.datetime.fromtimestamp(min_p_start / 1000).isoformat(timespec="milliseconds")
    span_hi = dt.datetime.fromtimestamp(max_p_end / 1000).isoformat(timespec="milliseconds")

    ex_ph = ",".join("?" * len(exclude_conv_ids))
    other_convs = t.execute(
        f"SELECT start, end, device FROM conversations WHERE id NOT IN ({ex_ph}) "
        f"AND (? IS NULL OR device IS NULL OR device = ?) AND start < ? AND end > ?",
        [*exclude_conv_ids, device, device, span_hi, span_lo],
    ).fetchall()
    other_ranges = [(ms(r[0]), ms(r[1]), r[2]) for r in other_convs]

    finalized: dict[str, int] = {}
    if require_finalized:
        for k, v in t.execute("SELECT key, value FROM kv WHERE substr(key, 1, 13) = 'finalized_to:'").fetchall():
            at = json.loads(v)
            if at:
                finalized[k[13:]] = ms(at)

    to_del: list[tuple[str, int]] = []
    touched: set[str] = set()
    for pr in piece_rows:
        p_dev, p_start = pr[0], pr[1]
        p_end = round(p_start + pr[2] * 1000)
        if any(
            (o_dev is None or o_dev == p_dev) and o_a < p_end and o_b > p_start
            for o_a, o_b, o_dev in other_ranges
        ):
            continue
        if require_finalized and p_dev:
            fin = finalized.get(p_dev)
            if fin is None or p_end > fin:
                continue
            if t.execute(
                "SELECT 1 FROM late_spans WHERE device = ? AND status NOT IN ('done', 'failed') AND start_ms < ? AND end_ms > ? LIMIT 1",
                (p_dev, p_end, p_start),
            ).fetchone():
                continue
        to_del.append((p_dev, p_start))
        touched.add(pr[3])
    return to_del, touched


def _scrub_profile_body(prof: dict, deleted_ids: set[str]) -> tuple[bool, bool, dict]:
    """Filter deleted conversation/episode references out of a profiles.body JSON object.
    Returns `(changed, keep_row, updated_prof)`."""
    changed = False

    def _src_keep(src_list) -> tuple[list, bool]:
        nonlocal changed
        if not isinstance(src_list, list):
            return src_list, False
        kept = []
        had_any = len(src_list) > 0
        for s in src_list:
            ref = s.get("conv") if isinstance(s, dict) else (s if isinstance(s, str) else None)
            if ref in deleted_ids:
                changed = True
                continue
            kept.append(s)
        return kept, had_any

    if "who_src" in prof and isinstance(prof["who_src"], list):
        kept_who, had_who = _src_keep(prof["who_src"])
        if changed and had_who:
            prof["who_src"] = kept_who
            if not kept_who:
                prof["who"] = ""

    remaining_items = 0
    for key in ("facts", "recent", "mentions", "open"):
        items = prof.get(key)
        if not isinstance(items, list):
            continue
        new_items = []
        for item in items:
            if not isinstance(item, dict):
                new_items.append(item)
                continue
            if "src" in item and isinstance(item["src"], list):
                kept_src, had_src = _src_keep(item["src"])
                if had_src and not kept_src:
                    continue
                if len(kept_src) != len(item["src"]):
                    item = {**item, "src": kept_src}
            new_items.append(item)
        prof[key] = new_items
        remaining_items += len(new_items)

    # For v1 profiles (no who_src), clear unverified free-text `who` whenever profile items were scrubbed.
    if changed and "who_src" not in prof and prof.get("who"):
        prof["who"] = ""

    has_who = bool((prof.get("who") or "").strip())
    keep_row = (not changed) or remaining_items > 0 or has_who
    return changed, keep_row, prof


def delete_conversation(conv_id: str) -> dict | None:
    """Hard-delete a single conversation across all live tables, FTS indexes, episodes, profiles, recaps,
    voice clips, and backing audio objects/files; invokes `on_conversation_deleted(conv_id)` on completion.

    Returns a summary dict or None if the conversation does not exist.
    """
    cid = resolve_conversation(conv_id)
    conv = conversation(cid)
    if not conv:
        return None

    from alldayrec import audio
    from alldayrec import bank
    from alldayrec import store

    device = conv.get("device")
    start_iso, end_iso = conv["start"], conv["end"]
    a_ms, b_ms = ms(start_iso), ms(end_iso)

    counts: dict[str, int] = {}
    affected_names: set[str] = set()
    candidate_clips: set[str] = set()
    conv_audio_paths: list[str] = []
    candidate_piece_paths: set[str] = set()
    invalidated_episodes: list[dict] = []

    with tx(durable=True) as t:
        all_ids = _all_alias_ids(t, cid)
        id_ph = ",".join("?" * len(all_ids))

        # 1. Episode cascade: capture ALL linked episodes (active AND unmerged), sync surviving sibling marks,
        #    then hard-delete those episodes, their member rows, and episode-scoped todo metadata (no summary residual).
        linked_ep_ids = [
            r[0]
            for r in t.execute(
                f"SELECT DISTINCT episode_id FROM episode_members WHERE conv_id IN ({id_ph})", all_ids
            ).fetchall()
        ]
        invalidated_episodes = invalidate_episodes_for_convs(all_ids, t)
        ep_days: set[str] = set()
        if linked_ep_ids:
            ep_ph = ",".join("?" * len(linked_ep_ids))
            for r in t.execute(f"SELECT start, end FROM episodes WHERE id IN ({ep_ph})", linked_ep_ids).fetchall():
                if r[0]:
                    ep_days.add(r[0][:10])
                if r[1]:
                    ep_days.add(r[1][:10])
            counts["episode_members"] = t.execute(
                f"DELETE FROM episode_members WHERE episode_id IN ({ep_ph}) OR conv_id IN ({id_ph})",
                [*linked_ep_ids, *all_ids],
            ).rowcount
            counts["episodes"] = t.execute(f"DELETE FROM episodes WHERE id IN ({ep_ph})", linked_ep_ids).rowcount
        else:
            counts["episode_members"] = t.execute(
                f"DELETE FROM episode_members WHERE conv_id IN ({id_ph})", all_ids
            ).rowcount
            counts["episodes"] = 0

        # 2. Sentences + FTS (sentences_fts, sentences_fts_meta) + drafts
        sent_rows = t.execute(
            "SELECT rowid, id, source, start FROM sentences WHERE start >= ? AND start <= ? AND (? IS NULL OR source = ?)",
            (start_iso, end_iso, device, device),
        ).fetchall()
        sent_rowids = [r[0] for r in sent_rows]
        sent_ids = [r[1] for r in sent_rows if r[1]]
        if sent_rowids:
            search_index.delete_sentences(t, sent_rowids)
            rid_ph = ",".join("?" * len(sent_rowids))
            counts["sentences"] = t.execute(f"DELETE FROM sentences WHERE rowid IN ({rid_ph})", sent_rowids).rowcount
        else:
            counts["sentences"] = 0
        counts["drafts"] = t.execute(
            "DELETE FROM drafts WHERE start >= ? AND start <= ? AND (? IS NULL OR source = ?)",
            (start_iso, end_iso, device, device),
        ).rowcount

        # 3. Summaries + summaries_fts (also collect todo_ids before removing summaries)
        conv_todo_ids: set[str] = set()
        sum_del = 0
        for aid in all_ids:
            srow = t.execute("SELECT body FROM summaries WHERE conversation = ?", (aid,)).fetchone()
            if srow:
                sum_del += 1
                try:
                    sbody = json.loads(srow[0])
                    ts = sbody.get("todos") or []
                    if ts:
                        conv_todo_ids.update(todo_ids(aid, ts))
                except (TypeError, ValueError):
                    pass
            delete_summary(aid, t)
        counts["summaries"] = sum_del

        # 4. Segment embeddings (seg_emb)
        seg_del = 0
        if sent_rowids:
            rid_ph = ",".join("?" * len(sent_rowids))
            seg_del += t.execute(f"DELETE FROM seg_emb WHERE sentence IN ({rid_ph})", sent_rowids).rowcount
        seg_del += t.execute(
            "DELETE FROM seg_emb WHERE (? IS NULL OR device = ?) AND start_ms >= ? AND start_ms <= ? "
            "AND NOT EXISTS (SELECT 1 FROM sentences s WHERE s.rowid = seg_emb.sentence AND s.source = seg_emb.device AND s.start = seg_emb.sentence_start)",
            (device, device, a_ms, b_ms),
        ).rowcount
        counts["seg_emb"] = seg_del

        # 5. Voices, apart, enrolled (+ recompute people bank) & voice clip filenames
        voice_rows = t.execute(
            f"SELECT conv, label, clip FROM voices WHERE conv IN ({id_ph})", all_ids
        ).fetchall()
        voice_keys = [f"{r[0]}|{r[1]}" for r in voice_rows if r[1] is not None]
        candidate_clips.update(r[2] for r in voice_rows if r[2])
        apart_del = 0
        if voice_keys:
            vk_ph = ",".join("?" * len(voice_keys))
            apart_del += t.execute(f"DELETE FROM apart WHERE voice IN ({vk_ph})", voice_keys).rowcount
        for aid in all_ids:
            pref = f"{aid}|"
            apart_del += t.execute("DELETE FROM apart WHERE substr(voice, 1, ?) = ?", (len(pref), pref)).rowcount
        counts["apart"] = apart_del
        counts["voices"] = t.execute(f"DELETE FROM voices WHERE conv IN ({id_ph})", all_ids).rowcount

        enr_clauses = [f"conv IN ({id_ph})"]
        enr_args: list = list(all_ids)
        if sent_rowids:
            rid_ph = ",".join("?" * len(sent_rowids))
            enr_clauses.append(f"row IN ({rid_ph})")
            enr_args.extend(sent_rowids)
        enr_where = " OR ".join(enr_clauses)
        for (name,) in t.execute(f"SELECT DISTINCT name FROM enrolled WHERE {enr_where}", enr_args).fetchall():
            affected_names.add(name)
        counts["enrolled"] = t.execute(f"DELETE FROM enrolled WHERE {enr_where}", enr_args).rowcount
        for name in sorted(affected_names):
            bank.recompute(t, name)

        # 6. Name hints, timelines, feedback, curations (incl. curations.parts), sound_wrong
        counts["name_hints"] = t.execute(f"DELETE FROM name_hints WHERE conv IN ({id_ph})", all_ids).rowcount
        counts["timelines"] = t.execute(f"DELETE FROM timelines WHERE conversation IN ({id_ph})", all_ids).rowcount
        counts["feedback"] = t.execute(f"DELETE FROM feedback WHERE conv IN ({id_ph})", all_ids).rowcount
        cur_del = t.execute(f"DELETE FROM curations WHERE conv IN ({id_ph})", all_ids).rowcount
        all_ids_set = set(all_ids)
        for cur_id, parts_json in t.execute("SELECT id, parts FROM curations WHERE parts != '[]'").fetchall():
            try:
                parts_list = json.loads(parts_json)
            except (TypeError, ValueError):
                continue
            if isinstance(parts_list, list) and any(p in all_ids_set for p in parts_list):
                kept_parts = [p for p in parts_list if p not in all_ids_set]
                if not kept_parts:
                    cur_del += t.execute("DELETE FROM curations WHERE id = ?", (cur_id,)).rowcount
                else:
                    t.execute("UPDATE curations SET parts = ? WHERE id = ?", (json.dumps(kept_parts, ensure_ascii=False), cur_id))
        counts["curations"] = cur_del
        counts["sound_wrong"] = t.execute(f"DELETE FROM sound_wrong WHERE conv IN ({id_ph})", all_ids).rowcount

        # 7. Stars & reports
        star_clauses = [f"conv IN ({id_ph})", "((? IS NULL OR device = ?) AND start >= ? AND start <= ?)"]
        star_args: list = [*all_ids, device, device, start_iso, end_iso]
        if sent_ids:
            sid_ph = ",".join("?" * len(sent_ids))
            star_clauses.append(f"id IN ({sid_ph})")
            star_args.extend(sent_ids)
        counts["stars"] = t.execute(f"DELETE FROM stars WHERE {' OR '.join(star_clauses)}", star_args).rowcount

        rep_clauses = ["((? IS NULL OR device = ?) AND start >= ? AND start <= ?)"]
        rep_args: list = [device, device, start_iso, end_iso]
        if sent_ids:
            sid_ph = ",".join("?" * len(sent_ids))
            rep_clauses.append(f"sentence IN ({sid_ph})")
            rep_args.extend(sent_ids)
        counts["reports"] = t.execute(f"DELETE FROM reports WHERE {' OR '.join(rep_clauses)}", rep_args).rowcount

        # 8. Todo tables (conv IDs + deleted episode IDs): exact substr prefix matching (safe against '_' / '%')
        todo_owners = list(dict.fromkeys([*all_ids, *linked_ep_ids]))
        own_ph = ",".join("?" * len(todo_owners))
        for tbl, col in (("todo_marks", "id"), ("todo_auto", "todo"), ("todo_gate", "todo")):
            for (tid,) in t.execute(f"SELECT DISTINCT {col} FROM {tbl} WHERE conv IN ({own_ph})", todo_owners).fetchall():
                conv_todo_ids.add(tid)
        for oid in todo_owners:
            pref = f"{oid}:"
            plen = len(pref)
            for (tid,) in t.execute(
                "SELECT id FROM todo_same WHERE substr(id, 1, ?) = ? OR substr(head, 1, ?) = ?",
                (plen, pref, plen, pref),
            ).fetchall():
                if tid.startswith(pref):
                    conv_todo_ids.add(tid)

        tm_del = t.execute(f"DELETE FROM todo_marks WHERE conv IN ({own_ph})", todo_owners).rowcount
        ta_del = t.execute(
            f"DELETE FROM todo_auto WHERE conv IN ({own_ph}) OR src IN ({own_ph})", [*todo_owners, *todo_owners]
        ).rowcount
        tg_del = t.execute(f"DELETE FROM todo_gate WHERE conv IN ({own_ph})", todo_owners).rowcount
        ts_del = 0
        for oid in todo_owners:
            pref = f"{oid}:"
            plen = len(pref)
            tm_del += t.execute("DELETE FROM todo_marks WHERE substr(id, 1, ?) = ?", (plen, pref)).rowcount
            ta_del += t.execute("DELETE FROM todo_auto WHERE substr(todo, 1, ?) = ?", (plen, pref)).rowcount
            tg_del += t.execute("DELETE FROM todo_gate WHERE substr(todo, 1, ?) = ?", (plen, pref)).rowcount
            ts_del += t.execute(
                "DELETE FROM todo_same WHERE substr(id, 1, ?) = ? OR substr(head, 1, ?) = ?",
                (plen, pref, plen, pref),
            ).rowcount
        if conv_todo_ids:
            tlist = sorted(conv_todo_ids)
            tph = ",".join("?" * len(tlist))
            tm_del += t.execute(f"DELETE FROM todo_marks WHERE id IN ({tph})", tlist).rowcount
            ta_del += t.execute(f"DELETE FROM todo_auto WHERE todo IN ({tph})", tlist).rowcount
            tg_del += t.execute(f"DELETE FROM todo_gate WHERE todo IN ({tph})", tlist).rowcount
            ts_del += t.execute(f"DELETE FROM todo_same WHERE id IN ({tph}) OR head IN ({tph})", [*tlist, *tlist]).rowcount
        counts["todo_marks"] = tm_del
        counts["todo_auto"] = ta_del
        counts["todo_same"] = ts_del
        counts["todo_gate"] = tg_del

        # 9. Scrub profiles.body referencing deleted conversations/episodes
        deleted_ref_ids = set(todo_owners)
        prof_updated = 0
        for pname, pbody in t.execute("SELECT name, body FROM profiles").fetchall():
            try:
                prof = json.loads(pbody)
            except (TypeError, ValueError):
                continue
            if not isinstance(prof, dict):
                continue
            changed, keep_row, updated = _scrub_profile_body(prof, deleted_ref_ids)
            if changed:
                prof_updated += 1
                if keep_row:
                    t.execute("UPDATE profiles SET body = ? WHERE name = ?", (json.dumps(updated, ensure_ascii=False), pname))
                else:
                    t.execute("DELETE FROM profiles WHERE name = ?", (pname,))
        counts["profiles_scrubbed"] = prof_updated

        # 10. Conversation aliases
        counts["conversation_aliases"] = t.execute(
            f"DELETE FROM conversation_aliases WHERE old IN ({id_ph}) OR new IN ({id_ph})",
            [*all_ids, *all_ids],
        ).rowcount

        # 11. Per-conversation sealed audio objects (conversation_audio)
        ca_rows = t.execute(
            f"SELECT path FROM conversation_audio WHERE conv_id IN ({id_ph})", all_ids
        ).fetchall()
        counts["conversation_audio"] = t.execute(
            f"DELETE FROM conversation_audio WHERE conv_id IN ({id_ph})", all_ids
        ).rowcount
        for (p,) in ca_rows:
            if p not in conv_audio_paths:
                conv_audio_paths.append(p)

        # 12. Exclusive audio pieces (verified against FULL bounding span of candidate pieces!)
        pieces_to_del, touched_piece_paths = exclusive_conv_pieces(t, all_ids, device, a_ms, b_ms)
        if pieces_to_del:
            t.executemany("DELETE FROM pieces WHERE device = ? AND start_ms = ?", pieces_to_del)
            t.executemany("DELETE FROM cold_starts WHERE device = ? AND start_ms = ?", pieces_to_del)
        counts["pieces"] = len(pieces_to_del)
        candidate_piece_paths.update(touched_piece_paths)

        # 13. Per-conversation kv metadata, cached recaps, and conversations row
        for aid in all_ids:
            for k in (
                f"conversation_revision:{aid}",
                f"episode_checked:{aid}",
                f"episode_unmerged_lock:{aid}",
                f"split_checked:{aid}",
                f"curated_depth:{aid}",
                f"curated_checked:{aid}",
            ):
                t.execute("DELETE FROM kv WHERE key = ?", (k,))
        counts["conversations"] = t.execute(f"DELETE FROM conversations WHERE id IN ({id_ph})", all_ids).rowcount

        # Purge cached kv['recap:{day}'] for affected days (and any recap referencing deleted IDs) so 0 deleted text survives
        affected_days = {start_iso[:10], end_iso[:10]} | ep_days
        recaps_cleared = 0
        for rkey, rval in t.execute("SELECT key, value FROM kv WHERE substr(key, 1, 6) = 'recap:'").fetchall():
            day = rkey[6:]
            hit = day in affected_days
            if not hit:
                try:
                    rdata = json.loads(rval)
                except (TypeError, ValueError):
                    rdata = None
                if isinstance(rdata, dict):
                    hit = any(
                        isinstance(item, dict) and item.get("conv") in deleted_ref_ids
                        for item in (*(rdata.get("highlights") or []), *(rdata.get("todos") or []))
                    )
            if hit:
                t.execute("DELETE FROM kv WHERE key = ?", (rkey,))
                bump_kv(f"recap_revision:{day}", t)
                recaps_cleared += 1
        counts["recaps_cleared"] = recaps_cleared

        # Determine which voice clips are now completely unreferenced
        unreferenced_clips = [
            clip
            for clip in sorted(candidate_clips)
            if Path(clip).name == clip
            and t.execute("SELECT 1 FROM voices WHERE clip = ? LIMIT 1", (clip,)).fetchone() is None
        ]

    # Post-commit: clear in-memory caches, sync people bank, remove unreferenced clips & audio objects, fire hook
    cache = getattr(_local, "conv_cache", None)
    if cache:
        cache.pop(id(conn()), None)
    if (cur_t := tenant.current.get(None)) is not None:
        cur_t.tags["at"] = 0.0
        cur_t.speakers["at"] = 0.0
    if affected_names:
        bank.sync(*sorted(affected_names))

    deleted_clips: list[str] = []
    clips_dir = tenant.T().data / "voices" / "clips"
    for clip in unreferenced_clips:
        clip_path = clips_dir / clip
        if clip_path.is_file():
            try:
                clip_path.unlink(missing_ok=True)
                deleted_clips.append(clip)
            except OSError as exc:
                log.warning("delete_conversation %s: failed to remove clip %s: %s", cid, clip, exc)

    deleted_audio: list[str] = []
    failed_audio: list[str] = []
    for p in conv_audio_paths:
        try:
            store.of(p).delete(p)
            deleted_audio.append(p)
        except Exception as exc:
            log.warning("delete_conversation %s: failed to delete audio %s: %s", cid, p, exc)
            failed_audio.append(p)
    for p in sorted(candidate_piece_paths):
        if p in conv_audio_paths:
            continue
        try:
            if audio.delete_unreferenced_audio(p):
                deleted_audio.append(p)
        except Exception as exc:
            log.warning("delete_conversation %s: failed to delete piece audio %s: %s", cid, p, exc)
            failed_audio.append(p)

    _local.deleted_conv_aliases = list(all_ids)
    try:
        on_conversation_deleted(cid)
    finally:
        _local.deleted_conv_aliases = None
    return {
        "id": cid,
        "deleted": True,
        "counts": counts,
        "deleted_audio": deleted_audio,
        "failed_audio": failed_audio,
        "deleted_clips": deleted_clips,
        "invalidated_episodes": invalidated_episodes,
    }
