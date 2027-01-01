"""Authoritative base schema and upgrades for a tenant's live.db.

Keep table definitions here and upgrade earlier layouts in the same transaction.
The rebuildable full-text index owns its separate, SQLite-version-aware schema
in search_index and is initialized in autocommit mode after the base upgrade.
"""
import datetime as dt
import json
import sqlite3
from collections.abc import Callable

from alldayrec import device_registry

SCHEMA = """
CREATE TABLE IF NOT EXISTS mcp_links (
    id TEXT PRIMARY KEY, label TEXT NOT NULL, secret_hash TEXT NOT NULL UNIQUE,
    prefix TEXT NOT NULL, created_at TEXT NOT NULL, last_used_at TEXT,
    can_write INTEGER NOT NULL DEFAULT 0);  -- 1: the link may call mark_todo
CREATE TABLE IF NOT EXISTS sentences (       -- final rows; a finalization pass replaces the ones starting in [from, to)
    id TEXT NOT NULL, start TEXT NOT NULL, end TEXT NOT NULL, speaker TEXT, speaker_confidence REAL, text TEXT,
    source TEXT, engine TEXT, shown_at TEXT, dictation TEXT,  -- dictation: the app dictated into (history rows)
    music INTEGER, words TEXT, processing TEXT,  -- optional JSON for new finals: capture-clock alignment and provenance
    late INTEGER NOT NULL DEFAULT 0, late_job INTEGER,  -- late: insert-only rows protected from a live replay
    speaker_manual INTEGER NOT NULL DEFAULT 0);  -- 1: speaker edited by user; background voiceprint backfill never overwrites
CREATE INDEX IF NOT EXISTS sentences_start ON sentences(start);
CREATE INDEX IF NOT EXISTS sentences_source_start ON sentences(source, start);
CREATE INDEX IF NOT EXISTS sentences_id_source ON sentences(id, source);  -- a row by its id (relabel); id first: on (source, id) a
                                                                          -- pass's DELETE (start range and source) took it and walked the device's history
CREATE TABLE IF NOT EXISTS voiceprint_jobs ( -- persistent async voiceprint backfill queue for finalized sentences
    device TEXT NOT NULL,
    sentence_id TEXT NOT NULL,
    sentence_rowid INTEGER,
    sentence_start TEXT NOT NULL,
    sentence_end TEXT NOT NULL,
    initial_speaker TEXT,
    engine_speaker TEXT,
    piece_key TEXT,
    session_id INTEGER,
    segments TEXT,
    allow_owner INTEGER NOT NULL DEFAULT 1,
    job_version INTEGER NOT NULL DEFAULT 1,
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'done', 'skipped')),
    tries INTEGER NOT NULL DEFAULT 0,
    next_at REAL NOT NULL DEFAULT 0,
    reason TEXT,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    PRIMARY KEY (device, sentence_id));
CREATE INDEX IF NOT EXISTS voiceprint_jobs_pending ON voiceprint_jobs(status, next_at, device, sentence_start);
CREATE INDEX IF NOT EXISTS voiceprint_jobs_device_start ON voiceprint_jobs(device, sentence_start);
CREATE INDEX IF NOT EXISTS voiceprint_jobs_device_session ON voiceprint_jobs(device, session_id, sentence_start);
CREATE TABLE IF NOT EXISTS drafts (          -- the draft layer's rows (only while a page watches); kept after final rows cover their time
    id TEXT NOT NULL, start TEXT NOT NULL, end TEXT NOT NULL, speaker TEXT, speaker_confidence REAL, text TEXT,
    source TEXT, engine TEXT, shown_at TEXT);
CREATE INDEX IF NOT EXISTS drafts_start ON drafts(start);
CREATE TABLE IF NOT EXISTS conversations (
    id TEXT PRIMARY KEY, start TEXT NOT NULL, end TEXT NOT NULL, participants TEXT NOT NULL, speech_s REAL,
    sentences INTEGER NOT NULL, source TEXT, device TEXT);  -- device: its sentences' source
CREATE INDEX IF NOT EXISTS conversations_start ON conversations(start);
CREATE TABLE IF NOT EXISTS summary_versions (
    conversation TEXT PRIMARY KEY, requested INTEGER NOT NULL, reason TEXT NOT NULL,
    status TEXT NOT NULL, accepted INTEGER, sequence INTEGER, revision INTEGER);
CREATE UNIQUE INDEX IF NOT EXISTS summaries_sequence ON summary_versions(sequence);
CREATE INDEX IF NOT EXISTS summary_pending ON summary_versions(conversation) WHERE status='pending';
CREATE TABLE IF NOT EXISTS place_progress (
    conversation TEXT PRIMARY KEY, sequence INTEGER NOT NULL, status TEXT NOT NULL,
    tries INTEGER NOT NULL DEFAULT 0, next_at REAL NOT NULL DEFAULT 0, error TEXT);
CREATE INDEX IF NOT EXISTS place_ready ON place_progress(next_at,sequence) WHERE status='pending';
CREATE TABLE IF NOT EXISTS summaries (        -- body: the summary as the API returns it
    conversation TEXT PRIMARY KEY, status TEXT NOT NULL, prompt_version INTEGER, body TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS summaries_done_hints ON summaries(conversation)  -- init reads these few (prompt v15-v17), not every body
    WHERE status = 'done' AND json_array_length(body, '$.done_hints') > 0;
CREATE TABLE IF NOT EXISTS voices (           -- one label of one conversation; label and e NULL: no recording, not retried
    conv TEXT NOT NULL, label TEXT, device TEXT, n INTEGER, speech_s REAL, k INTEGER, e BLOB,
    clip TEXT, clip_start TEXT, clip_end TEXT, clip_text TEXT, level REAL,  -- level: dBFS of its sentences (selfvoice.level)
    used TEXT,  -- the sentences e is made of, written while BG_GATE is on (sounds.verified)
    first_sample_ms INTEGER,  -- oldest contributor, independent of the preview or BG_GATE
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
    name TEXT NOT NULL UNIQUE,               -- immutable key used in historical transcripts, profiles and links
    aliases TEXT NOT NULL DEFAULT '[]',
    profile_body TEXT,
    notes TEXT NOT NULL DEFAULT '',
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    display_name TEXT,                       -- NULL means use the original name. Homonyms are allowed
    nickname TEXT NOT NULL DEFAULT '',
    role TEXT NOT NULL DEFAULT '',
    assignment_version INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS person_feedback (
    id INTEGER PRIMARY KEY,
    person_id TEXT REFERENCES contacts(id),       -- no contact for the owner or anonymous labels
    action TEXT NOT NULL,
    other_id TEXT REFERENCES contacts(id),
    at TEXT NOT NULL,
    details TEXT NOT NULL);                  -- explicit user observations, separate from generated profiles
CREATE INDEX IF NOT EXISTS person_feedback_by_person ON person_feedback(person_id, id);
CREATE INDEX IF NOT EXISTS person_feedback_by_peer ON person_feedback(other_id, id);
CREATE TABLE IF NOT EXISTS person_links (
    member_id TEXT PRIMARY KEY REFERENCES contacts(id),
    parent_id TEXT NOT NULL REFERENCES contacts(id),
    feedback_id INTEGER NOT NULL UNIQUE REFERENCES person_feedback(id),
    CHECK (member_id != parent_id));
CREATE INDEX IF NOT EXISTS person_links_parent ON person_links(parent_id);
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
CREATE INDEX IF NOT EXISTS pieces_path ON pieces(path);  -- only reclaim a backing file after its last reference
CREATE TABLE IF NOT EXISTS audio_retention_pending (path TEXT PRIMARY KEY);  -- unlinked in DB, physical removal still due
CREATE TABLE IF NOT EXISTS conversation_audio (  -- legacy per-conversation Opus objects, read until retention expires
    conv_id TEXT NOT NULL, part INTEGER NOT NULL DEFAULT 0, device TEXT,
    start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL,
    path TEXT NOT NULL, size INTEGER NOT NULL, sha256 TEXT,
    codec TEXT NOT NULL DEFAULT 'opus', created_at TEXT NOT NULL,
    PRIMARY KEY (conv_id, part));
CREATE INDEX IF NOT EXISTS conversation_audio_range ON conversation_audio(device, start_ms, end_ms);
CREATE INDEX IF NOT EXISTS conversation_audio_path ON conversation_audio(path);
CREATE TABLE IF NOT EXISTS store_objects (    -- STORAGE=s3|dir (seal.py): each hour file (and import) on its way to cold storage;
    path TEXT PRIMARY KEY,                          -- path: the local file, s3:/cold:path the remote copy; its rows' start_ms
    lo_ms INTEGER NOT NULL, hi_ms INTEGER NOT NULL,  -- in [lo, hi]. state: open (local), sealing, sealed (in cold store),
    state TEXT NOT NULL, seal_at INTEGER,           -- local (over one PUT: stays on disk); seal_at: when it may be sealed;
    size INTEGER, sha256 TEXT, etag TEXT,           -- sealed: the object's (etag: S3 merge replaces only that version);
                                                    -- late pieces go to staging/<path w/o ext>.<gen>.<ext>,
    gen INTEGER NOT NULL DEFAULT 0,                 -- late_*: those staged since the last merge (received_ms, bytes);
    late_first INTEGER, late_last INTEGER, late_bytes INTEGER NOT NULL DEFAULT 0,  -- intent: what the upload under way
    intent TEXT,                                    -- makes the object (size, sha256, target, the rows to move), till done
    obj_path TEXT,                                  -- active remote key without prefix (NULL == path; .g<N> on cold-dir merge)
    stale_objs TEXT);                               -- JSON list of superseded remote keys awaiting deletion after DB switch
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
-- Dismissal changes reminders only. Preserve the old done/wrong constraint and every historic mark.
CREATE TABLE IF NOT EXISTS todo_dismissals (
    id TEXT PRIMARY KEY, conv TEXT NOT NULL, at TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS todo_dismissals_conv ON todo_dismissals(conv);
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
CREATE TABLE IF NOT EXISTS devices (
    id TEXT PRIMARY KEY NOT NULL,
    raw_device TEXT UNIQUE,  -- immutable protocol stream key; NULL for a historical source with no live stream
    alias TEXT NOT NULL DEFAULT '',
    archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)));
CREATE TABLE IF NOT EXISTS recorder_ownership_records (
    device_ref TEXT PRIMARY KEY,
    family TEXT NOT NULL,
    device_name TEXT NOT NULL,
    hardware_id TEXT,
    identity_level TEXT NOT NULL,
    owner_instance_id TEXT,
    owner_tenant_uid TEXT,
    owner_subject_id TEXT,
    shared_scope TEXT NOT NULL,
    owner_epoch INTEGER NOT NULL,
    min_protocol INTEGER NOT NULL,
    updated_at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS import_batches (
    batch TEXT PRIMARY KEY NOT NULL,  -- separate import-* stream for progress, coverage and retransmission
    source_device_id TEXT REFERENCES devices(id),
    request_id TEXT UNIQUE);  -- NULL for earlier clients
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
-- Written atomically with the legacy calls row. No audio, prompt,
-- response, HTTP headers, or account identifiers. Retain legacy insert compatibility.
CREATE TABLE IF NOT EXISTS call_usage (
    id TEXT PRIMARY KEY, operation TEXT NOT NULL, at_ms INTEGER NOT NULL,
    kind TEXT NOT NULL, engine TEXT NOT NULL, attempts INTEGER NOT NULL CHECK(attempts >= 0),
    providers TEXT NOT NULL, ok INTEGER NOT NULL, latency_ms INTEGER NOT NULL,
    audio_ms INTEGER, sent_ms INTEGER, input_tokens INTEGER, output_tokens INTEGER);
CREATE INDEX IF NOT EXISTS usage_by_time ON call_usage(at_ms,operation);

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

-- Stable records are independent of any one generated summary. A todo's initial id stays
-- stable while its live todo_id can move on a conversation split or merge.
CREATE TABLE IF NOT EXISTS memory_items (
    id TEXT PRIMARY KEY, kind TEXT NOT NULL, text TEXT NOT NULL, effective_at TEXT,
    person_id TEXT, todo_id TEXT UNIQUE, revision INTEGER NOT NULL, manual INTEGER NOT NULL,
    origin TEXT NOT NULL, active INTEGER NOT NULL, details TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS memory_items_kind ON memory_items(kind,id);
CREATE INDEX IF NOT EXISTS memory_todo_head ON todo_same(head);
CREATE INDEX IF NOT EXISTS memory_items_origin ON memory_items(origin);
CREATE INDEX IF NOT EXISTS memory_items_person ON memory_items(person_id);
CREATE INDEX IF NOT EXISTS memory_edited_todos ON memory_items(todo_id) WHERE kind='todo' AND manual=1 AND active=1;
CREATE TABLE IF NOT EXISTS memory_sources (
    item_id TEXT NOT NULL, origin TEXT NOT NULL, conversation TEXT NOT NULL,
    at TEXT NOT NULL, sentence_id TEXT NOT NULL, quote TEXT NOT NULL,
    PRIMARY KEY(item_id, origin, conversation, at, sentence_id, quote));
CREATE INDEX IF NOT EXISTS memory_sources_origin ON memory_sources(origin);
CREATE INDEX IF NOT EXISTS memory_sources_conv ON memory_sources(conversation);
CREATE TABLE IF NOT EXISTS memory_links (
    item_id TEXT NOT NULL, relation TEXT NOT NULL, target TEXT NOT NULL,
    PRIMARY KEY(item_id, relation, target));
CREATE INDEX IF NOT EXISTS memory_links_target ON memory_links(target);
CREATE TABLE IF NOT EXISTS memory_revisions (
    item_id TEXT NOT NULL, revision INTEGER NOT NULL, edited_at TEXT NOT NULL, body TEXT NOT NULL,
    PRIMARY KEY(item_id, revision));

CREATE TABLE IF NOT EXISTS perf_client (      -- sanitized web & WebView profiling (perf.ingest_client), kept perf.KEEP_DAYS
    at TEXT NOT NULL, kind TEXT NOT NULL,     -- kind: load, nav, cache, api, longtask, avail, ws, webview, error
    source TEXT NOT NULL, platform TEXT NOT NULL,  -- source: web | app; platform: ios | android | web
    app_ver TEXT NOT NULL, route TEXT NOT NULL,    -- sanitized version and normalized route template
    name TEXT NOT NULL, ok INTEGER,           -- sub-event name; ok: 1 ok/complete, 0 fail/blank/timeout/error, NULL neutral
    ms REAL, data TEXT);                      -- primary ms duration; compact sanitized JSON details
CREATE INDEX IF NOT EXISTS perf_client_at ON perf_client(at);
CREATE INDEX IF NOT EXISTS perf_client_kind_at ON perf_client(kind, at);
"""

TODO_MARKS = ("待办完成：", "待办不对：")  # before todo_marks, 完成 / 不对 were feedback lines: the mark, then the todo's text


def _create_tables(c: sqlite3.Connection) -> None:
    # executescript() can commit the caller's transaction before the first statement.
    # Use SQLite's parser for statement boundaries (including comments with semicolons).
    statement = ""
    for line in SCHEMA.splitlines(keepends=True):
        statement += line
        if sqlite3.complete_statement(statement):
            c.execute(statement)
            statement = ""
    if statement.strip():
        raise ValueError("Incomplete tenant schema")


def _upgrade_columns(c: sqlite3.Connection) -> None:
    contacts = {r[1] for r in c.execute("PRAGMA table_info(contacts)")}
    for column, definition in (("display_name", "TEXT"), ("nickname", "TEXT NOT NULL DEFAULT ''"),
                               ("role", "TEXT NOT NULL DEFAULT ''"), ("assignment_version", "INTEGER NOT NULL DEFAULT 0")):
        if column not in contacts:
            c.execute(f"ALTER TABLE contacts ADD COLUMN {column} {definition}")
    if "can_write" not in {r[1] for r in c.execute("PRAGMA table_info(mcp_links)")}:  # 11-09: links made before could write
        c.execute("ALTER TABLE mcp_links ADD COLUMN can_write INTEGER NOT NULL DEFAULT 1")
    if "music" not in {r[1] for r in c.execute("PRAGMA table_info(sentences)")}:  # 10-25: songs kept out of voiceprints
        c.execute("ALTER TABLE sentences ADD COLUMN music INTEGER")
    # No inference or historical rewriting at startup. Legacy rows retain their exact ids and text.
    columns = {r[1] for r in c.execute("PRAGMA table_info(sentences)")}
    for column in ("words", "processing"):
        if column not in columns:
            c.execute(f"ALTER TABLE sentences ADD COLUMN {column} TEXT")
    if "late" not in {r[1] for r in c.execute("PRAGMA table_info(sentences)")}:
        c.execute("ALTER TABLE sentences ADD COLUMN late INTEGER NOT NULL DEFAULT 0")
    if "late_job" not in {r[1] for r in c.execute("PRAGMA table_info(sentences)")}:
        c.execute("ALTER TABLE sentences ADD COLUMN late_job INTEGER")
    if "speaker_manual" not in {r[1] for r in c.execute("PRAGMA table_info(sentences)")}:
        c.execute("ALTER TABLE sentences ADD COLUMN speaker_manual INTEGER NOT NULL DEFAULT 0")
    vp_cols = {r[1] for r in c.execute("PRAGMA table_info(voiceprint_jobs)")}
    for col, ddl in (
        ("piece_key", "TEXT"),
        ("session_id", "INTEGER"),
        ("segments", "TEXT"),
        ("allow_owner", "INTEGER NOT NULL DEFAULT 1"),
        ("job_version", "INTEGER NOT NULL DEFAULT 1"),
    ):
        if col not in vp_cols:
            c.execute(f"ALTER TABLE voiceprint_jobs ADD COLUMN {col} {ddl}")
    if "seam_ms" not in {r[1] for r in c.execute("PRAGMA table_info(late_spans)")}:
        c.execute("ALTER TABLE late_spans ADD COLUMN seam_ms INTEGER")
    if "stops" not in {r[1] for r in c.execute("PRAGMA table_info(late_spans)")}:
        c.execute("ALTER TABLE late_spans ADD COLUMN stops INTEGER NOT NULL DEFAULT 0")
    if "unsplit_at" not in {r[1] for r in c.execute("PRAGMA table_info(curations)")}:
        c.execute("ALTER TABLE curations ADD COLUMN unsplit_at TEXT")
    if "used" not in {r[1] for r in c.execute("PRAGMA table_info(voices)")}:  # 11-17: voices made before BG_GATE: not known
        c.execute("ALTER TABLE voices ADD COLUMN used TEXT")
    if "first_sample_ms" not in {r[1] for r in c.execute("PRAGMA table_info(voices)")}:
        c.execute("ALTER TABLE voices ADD COLUMN first_sample_ms INTEGER")
    # 11-27 (#355): a live voice was written as device 'live'; now its conversation's recorder. Those before 10-02 (no
    # conversations.device) stay 'live'; LIVE_VOICE takes both
    c.execute("UPDATE voices SET device = (SELECT c.device FROM conversations c WHERE c.id = voices.conv) "
              "WHERE device = 'live' AND (SELECT c.device FROM conversations c WHERE c.id = voices.conv) IS NOT NULL")
    if "env" not in {r[1] for r in c.execute("PRAGMA table_info(pieces)")}:  # 11-05: colocate.py; older pieces have none
        c.execute("ALTER TABLE pieces ADD COLUMN env BLOB")
    if "samples" not in {r[1] for r in c.execute("PRAGMA table_info(pieces)")}:  # 11-16: sounds.py's exact coverage; older pieces have none
        c.execute("ALTER TABLE pieces ADD COLUMN samples INTEGER")
    so_cols = {r[1] for r in c.execute("PRAGMA table_info(store_objects)")}
    for col in ("obj_path", "stale_objs"):
        if col not in so_cols:
            c.execute(f"ALTER TABLE store_objects ADD COLUMN {col} TEXT")
    for col in ("kind", "dictation_share"):  # 10-24: 口述 (history rows imported as dictation) no longer a kind of its own
        if col in {r[1] for r in c.execute("PRAGMA table_info(conversations)")}:
            c.execute(f"ALTER TABLE conversations DROP COLUMN {col}")


def upgrade(
    c: sqlite3.Connection, *,
    resolve_todo: Callable[[str], str],
    todo_by_text: Callable[[str, str], tuple[str, dict] | None],
    backfill_contacts: Callable[[bool], None],
) -> None:
    """Run under db.tx(). A failed one-time backfill must roll back its new table too."""
    if not c.in_transaction:
        raise RuntimeError("tenant schema upgrade requires a write transaction")
    existing = {r[0] for r in c.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    old_stars = c.execute("SELECT \"notnull\" FROM pragma_table_info('stars') WHERE name = 'conv'").fetchone()
    if old_stars and old_stars[0]:
        c.execute("ALTER TABLE stars RENAME TO stars_old")
    _create_tables(c)
    _upgrade_columns(c)
    device_registry.discover(c)

    # A previous version may have stopped between renaming the old table and copying its rows.
    if c.execute("SELECT 1 FROM sqlite_master WHERE name = 'stars_old'").fetchone():
        c.execute("INSERT OR IGNORE INTO stars SELECT s.id, s.conv, s.at, x.source, x.start FROM stars_old s"
                  " LEFT JOIN conversations k ON k.id = s.conv LEFT JOIN sentences x ON x.id = s.id"
                  " AND x.start >= k.start AND x.start <= k.end AND (k.device IS NULL OR x.source = k.device)")
        c.execute("DROP TABLE stars_old")
    if "enrolled" not in existing:  # keep the old running mean as one ledger row per name
        c.execute("INSERT INTO enrolled SELECT name, NULL, NULL, n, e FROM people")
    if "todo_marks" not in existing:  # the feedback text remains available to the summary prompt
        for conv, at, text in c.execute("SELECT conv, at, text FROM feedback").fetchall():
            for mark, prefix in zip(("done", "wrong"), TODO_MARKS):
                if text.startswith(prefix) and (found := todo_by_text(conv, text[len(prefix):])):
                    c.execute("INSERT OR IGNORE INTO todo_marks VALUES (?, ?, ?, ?)", (found[0], conv, mark, at))

    # Carry forward missing hints on every open, including stores last written by an older
    # binary. A split may have moved the source conversation, so match by todo and time.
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
    backfill_contacts("voiceprint_vault" not in existing)
