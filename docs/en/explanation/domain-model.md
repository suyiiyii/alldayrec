---
type: explanation
description: "The objects on the server (uploaded pieces, final pieces, sentences, conversations, summaries, voices, people), how they relate, what each transcription and AI layer reads and writes, and how the final loop cuts, commits, retries and resumes."
---

# Domain model: pieces, sentences and conversations

This page explains which objects the server keeps, how they relate, and how the processing loop moves forward. For the parts of the system and how audio comes in, see [Architecture and data flow](./architecture.md). For what each table holds, see [Data layout](../reference/data.md).

Every fact on this page comes from the code in `server/alldayrec/`. File names are in brackets.

## Two kinds of piece

The code uses "piece" for two different things. They do not map to each other.

| | Uploaded piece | Final piece |
|---|---|---|
| What it is | One audio file a client uploads | One stretch of audio the final layer sends to the ASR engine at once |
| Who cuts it | The client. The app cuts 1 s pieces in the foreground, 20 s in the background and 60 s with the Android screen off; while a page watches the live view, background and screen-off pieces are at most 2 s (`SLICE_*_S` in `routes_upload.py`). An imported recording file is one piece too | The server, in a pause (`next_cut` in `segmenter.py`), at most 300 s (`CHUNK_S`) |
| Where it is kept | Its bytes are appended unchanged to the device's file for that hour, indexed in the `pieces` table (`audio.py`) | Only in memory, which holds at most 900 s of audio (`BUFFER_S`). After it is processed, only its coverage rows in `processed_audio` and one line of raw engine output in `<date>.passes.jsonl` remain |
| Unique key | `(device, start_ms)` | None |

The server joins a device's uploaded pieces into one time-ordered audio stream (`audio.stream`). The final layer finds its own cut points on that stream. So one final piece can span dozens of uploaded pieces, and one long imported piece becomes many final pieces.

When a phone asks which of a device's audio the server has (`GET /api/coverage`, `audio.coverage`), the server merges the uploaded pieces into time spans: pieces at most 9 ms apart (`COVERAGE_GAP_MS`) are one span. A bean re-dates its audio by at most 9 ms a step and a recorder's frame is 10 ms, so even one missing frame comes back as a gap and the phone reads it again. A recorder's clock sync or a bean's large re-dating moves further and splits a span too; that only costs the phone a few seconds of reading again.

## Objects

Almost every object carries a device (`device` or `source`) and a time range. The four tables below group the objects by audio, text, AI and people. Each row gives what the object is, its unique key, where it is stored, who creates it, who changes it, and when it ends.

### Audio

| Object | What it is | Unique key | Stored in | Created by | Changed by | Lifecycle |
|---|---|---|---|---|---|---|
| Uploaded piece | The audio of one upload | `(device, start_ms)` | `pieces` table + `recordings/chunks/<device>/<date>/<HH>.<ext>` | `POST /api/chunks` (`audio.save`, `audio.save_file`) | A longer copy with the same device and start replaces the row; a copy as long or shorter does not | Expires with the audio retention policy |
| Legacy archive | Opus object | `(conv_id, part)` | `conversation_audio` | Older versions | New uploads use hourly storage | Expires per policy |
| Final piece | Audio the final layer sends to the engine at once | None | Memory | `final_piece` in `device_pipeline.py` | — | Dropped from memory after its commit |
| Processed coverage | Time this device has processed, including pauses | `(device, start_ms, end_ms, layer)` | `processed_audio` | Final piece (`final`) or late span (`late`) commit | Late uploads check only this device’s coverage | Kept, including historical `standby` ranges |
| Late span | Audio that arrived after the final layer had read past its time. Of an upload, only what lies before the reader's place: the rest streams as usual | `id` | `late_spans` | An upload found late (`late_store.record`) or a historical scan (`late_backfill.py`) | The late processor: splits it, sets its status, counts tries | `waiting` → `processing` → `done`, or `deferred`, `failed` (a retry, `late_store.requeue`: back to `waiting`) |
| Device progress | Each device's cursors and flags | Key name | `kv` table | The pipeline and the upload endpoints | Same | See [The processing loop](#the-processing-loop) |

The `kv` keys for a device `<d>`:

| Key | Meaning | Written by |
|---|---|---|
| `finalized_to:<d>` | Where the final layer has finalized to (to the µs) | `commit` in `device_pipeline.py` |
| `open_conversation:<d>` | The conversation going on, with its sentences | `commit` |
| `draft_to:<d>` | Where the draft layer has drafted to | `publish_drafts`, `draft_pass` |
| `live:<d>` | The live analysis of the conversation going on | `live_update`; cleared when the conversation closes |
| `read_to:<d>`, `read_end:<d>` | Start and end of the last piece the final reader took | `audio.stream` |
| `hold:<d>` | The phone has older audio still to send; the final layer waits at this time | `audio.hold`, `audio.held` |
| `end_at:<d>` | When the recorder stopped | `POST /api/chunks/end` |
| `first_bind:<d>` | When the device was first bound (unix ms): its audio from then on is this account's; binding it to another phone or unbinding it never changes this. Set the first time it is needed: the device's first app `connect` event; with none, its first piece (a piece's time can be a recorder's unset clock); with neither, that moment is returned and not kept, so the first connect or piece still sets it | `db.first_bind` (`GET /api/coverage`, `POST /api/device-log` with a `connect`) |

### Text

| Object | What it is | Unique key | Stored in | Created by | Changed by | Lifecycle |
|---|---|---|---|---|---|---|
| Sentence | One final sentence: time, speaker, text | New finals keep the `f` plus millisecond prefix and append an opaque suffix. Clients should keep the full `id` and `source`. Existing rows keep their IDs | `sentences` | A final piece's commit (`db.replace_sentences`); a late span's commit (insert only, `late = 1`) | Only the speaker: relabelling the whole conversation at its close (`relabel_rows`), renames, a single sentence's speaker, label matching in late merges. Server code never changes the text | Kept |
| Draft sentence | A sentence of the draft layer | `id` is `d` plus its start time | `drafts` | The draft layer | — | Pages stop showing it once final rows cover its time; it stays in the table |
| Conversation | Sentences grouped by pauses | `cYYYYMMDDHHMMSS` when free, with a unique suffix if a conversation or old link already uses the ID | Going on: `open_conversation:<d>` in `kv`; closed: `conversations` | `commit`, when the `Grouper` (`conversations.py`) closes it; the late layer; a split's later parts (`split.py`) | Renames change `participants`; late merges change its start, end, sentence count and speech seconds | Deleted when merged into another or when a split is undone, leaving a `conversation_aliases` row |
| Conversation alias | A merged conversation's `id` pointing to the one kept, with a map of speaker labels | `old` | `conversation_aliases` | `late_merge.merge` (late audio joins two conversations, or a split is undone) | — | Kept: old links resolve through it (`db.resolve_conversation`) |
| Wall | Where a long conversation was split; late audio never merges across it | `(device, at)` | `walls` | `split.py` | Deleted when the split is undone | — |

### AI

| Object | What it is | Unique key | Stored in | Created by | Changed by | Lifecycle |
|---|---|---|---|---|---|---|
| Live analysis | A topic timeline of the conversation going on, kept by one multi-turn agent | Device | Going on: `live:<d>` in `kv`; at the close: `timelines` | `live_update` in `device_pipeline.py` (`live.py`) | Redone after every 120 s of new speech (`LIVE_EVERY_S`) | Saved into `timelines` when the conversation closes; the `kv` key is cleared |
| Summary | A conversation's title, summary, points, todos, decisions and tags, and which sentences were said to an AI, played aloud (`media_spans`) or broadcast (`broadcast_spans`, tenant `media_view`; runs the user marked 改回现场 in `live_spans`, kept when it is written again) | `conversation` | `summaries` (`body` is JSON) | A `pending` row when the conversation closes (`commit`); the summary workers write it (`summaries.py`) | Rewritten after a rename, a speaker correction or a late merge | `pending` → `done` or `failed` |
| Todo | One todo in a summary | The conversation `id` plus the time it was said, with `#2`, `#3` for later ones at the same time; `preserve_todos` keeps the old `id` when the summary is written again | `todos` in `summaries.body`; no table of its own | The summary | A new summary | With its summary |
| Todo mark | 完成 (done) or 不对 (wrong) on a todo | The todo's `id` | `todo_marks` | The web pages | Deleting the row is the undo | — |
| Dismissal | Hide a reminder without claiming completion | Todo ID | `todo_dismissals` | Web | Restoring it removes the dismissal | — |
| Automatic mark | Done, dropped, probably not needed, or a hint, judged automatically, with the reason, the sentence and the model | The todo's `id` | `todo_auto` | `todo_auto.py` (after each summary, once a day) | The undo only sets `undone_at`; the row stays; a mark by hand wins | Counts while `undone_at` is empty |
| Duplicate todos | The same task said in several conversations | Each todo's `id` points to the group's first | `todo_same` | `todo_auto.py` | Merged only, never split | — |
| Star | A starred final sentence | The sentence's `id` | `stars`, with its device and start; its conversation is looked up when read (older stars keep `conv`) | The web pages | Splits and merges change older stars' `conv` | Deleted when unstarred |
| Report | What the user says is wrong with one sentence | An autoincrement `id` | `reports`, with a snapshot of the row, its device and start; its conversation is looked up when read | The web pages | — | Kept |
| Feedback | What the user says a summary got wrong | None | `feedback` | The web pages | — | Kept; read when summaries are written |
| Name hints | What each label was called in a conversation; only for suggesting names | `conv` | `name_hints` | After a summary is done (`hints.py`) | Follows a rename | — |
| Profile | A named person's profile, each line with its sources | `name` | `profiles` | The person page (`profiles.py`) | Updated after a summary of a conversation the person took part in | — |
| Todo gate | L0 rule and 5-dim LLM admission verdicts for candidate to-dos | The todo's `id` | `todo_gate` | `todo_gate.py` (tenant `todo_gate` `shadow` / `on`) | User restore sets `restored_at`; already-gated IDs are not re-judged | Raw to-dos stay intact |
| S1 curation trace | Audit trace of semantic sentinel & Curator Agent call extraction | Autoincrement `id` | `curations` | `curator.py` (tenant `curator` on) | Lossless undo sets `unsplit_at` | Kept |
| L2 Episode | Logical session folding interrupted/resumed L1 segments | `id` | `episodes`, `episode_members` | `episodes.py` (tenant `episodes` on; always ≥ 2 members) | Additional continuations merged or unified summary refreshed | Lossless `unmerge` marks `unmerged`, restores L1 cards, writes lock markers |
| Daily recap | The recap of the day before | Date | `recap:<date>` in `kv` | `recap_schedule.py` | Marked stale when late audio changes a conversation of that day | — |

### People

| Object | What it is | Unique key | Stored in | Created by | Changed by | Lifecycle |
|---|---|---|---|---|---|---|
| Speaker label | Who said a sentence: 我 (me), a name, `S1` `S2`…, or `S?` (unknown) | — | `sentences.speaker` | Voiceprint clustering at finalization (`diarist.py`, `label_sentences` in `transcript.py`) | See [Speaker labels](#speaker-labels) | With its sentence |
| Voice | One label of one conversation: its mean voiceprint and a sample clip | `(conv, label)`, written `conv\|label` elsewhere | `voices` | Every 5 minutes for conversations closed in the last 3 days (`voices_loop` in `routes_voices.py`); the late layer | Follows its label on a rename | — |
| Apart pin | A voice marked as not belonging to a group | `(voice, grp)` | `apart` | 不是 (not this person) and 拆开 (split) on the person page | Follows renames and merges | — |
| Voice samples | A named person's voiceprints: up to 5 samples, the nearest one names a cluster | `name` | `people` (the mean), `people_samples` | The first sentence learnt for the name | Remade from `enrolled` after each sentence learnt or taken back: one sample per conversation, the most alike merged down to 5 (`bank.py`) | — |
| Enrolled sentence | Which sentence taught a person's voiceprint, one row each | None; `row` is the sentence's `rowid` | `enrolled` | Learning after a rename (`enroll`) | Rows are deleted when a rename moves the sentences away or is undone | — |
| Alias | Another name for a person | `alias` | `aliases` | The web pages | — | — |
| Person | Display name, nickname and role, with a permanent key for old recordings | `id` | `contacts` | A named speaker or the People page | Edit these attributes using the id | Survives voiceprint clearing |
| Person group | A reversible link from a member to a parent | `member_id` | `person_links` | Merge two roots | Undo that merge by its `feedback_id` | Both ids remain valid after undo |
| Person feedback | A person's edits, attribution corrections and merge decisions | `id` | `person_feedback` | A user action | Undo adds an event | Independent of profile refresh and voiceprint clearing |
| Voiceprint vault | Physically isolated biometric vectors (ReDimNet2 B6, 1 vote per conversation) | `(name, role, model_version, source_conv_id)` | `voiceprint_vault` | Voiceprint confirmation or rename learning (`voiceprints.py`) | Managed by the voiceprint policy | Atomically purged by `DELETE /api/voiceprints` |
| My voiceprint | The person who records | — | `owner-redimnet2.npz` in the data directory | The 哪个是你 (which one is you) card, a yes on the 这是你吗 (is this you) card, or renaming a label to 我 | Same | Purged with `DELETE /api/voiceprints` |

Two people can share a display name. The People page shows their nicknames, roles and recording labels. A correction can send `person_id` to the conversation rename, sentence speaker or voice group naming endpoint. A typed name that matches multiple people with `check` enabled requires an explicit choice. Old clients can still send an exact recording label.

`GET /api/people/{person_id}` lists a group's members and distinct conversations. A merge keeps each person's original labels, profile and samples. Undoing the link restores the previous groups even after a restart. Editing a display name leaves past transcripts intact. Correcting a speaker changes the attributed words and invalidates profiles that rely on that attribution.

## Relationships

### By device and time

Speech and audio are related by device and time. `db_schema.py` owns the schema and upgrades, and `db_connection.py` owns connections and transactions. Some links have explicit foreign keys, such as the voiceprint vault reference to contacts. The writer maintains application-level references such as conversations and todos in one transaction.

- **A sentence belongs to at most one current conversation.** At read time, `db.conversation_records` uses the device and the start of the sentence. A sentence at a shared boundary belongs to the later part only. For overlapping ranges the latest start wins, then the largest conversation `rowid`, as in search. Older conversations without a device can match several sources. Short utterances without a conversation stay in the transcript.
- **The `Grouper` cuts conversations** (`conversations.py`). It takes final sentences in time order. It closes the open conversation after a 300 s pause between sentences (`GAP_S`), after 4 hours (`MAX_S`), when the recorder stops, or after 20 minutes with no event at all (`IDLE_S`, the safety net). A conversation with less than 10 s of speech (`MIN_S`) is dropped; its sentences stay. Intelligible speech from an unknown speaker counts toward duration without adding a named participant. Distant voices, playback and non-speech markers do not count.
- **Final pieces and conversations are many to many.** One final piece's sentences can close a conversation and start the next. One long conversation spans many final pieces.
- **Uploaded pieces and sentences relate by time only.** To play a sentence, the server cuts its audio from the pieces by its device and times (`audio.cut`).

### By key

- **A summary and a live analysis each belong to one conversation.** `summaries` and `timelines` both use the conversation `id` as their primary key. A live analysis exists only while a page watches, so a conversation has 0 or 1.
- **A todo mark points to a todo in a summary**, not to a sentence. A todo's `id` joins the conversation `id` and the time it was said. When a summary is written again, `db.preserve_todos` matches each old todo uniquely by its text (else its quote), owner and recipient, and pins the old `id` on the new todo. A marked old todo that matches none stays as it was.
- **A star points to a sentence `id`**, with its device and start. Reading stars finds the sentence by that `id` on that device; its conversation is not stored (only stars from before this change keep `conv`). It is looked up when read: the closed conversation of that same device whose span holds the start (an old conversation with no device never counts), never written back (`db.conv_at`). Where a split cut, the earlier part ends at the moment the later one starts; that moment belongs to the later part (the one that starts last). So splits and merges move it with nothing to rewrite. None found means 「不在任何对话里」 (in no conversation): it is still going on, or the row sits in the pause a split cut at, in words too few to make a conversation, or in the moment recording stopped and started again. The page then jumps to the live page at that time. A report keeps a snapshot of the row, so it outlives a rewrite of the sentence, its start and end kept to the ms; a snapshot that does not read is skipped and logged; the conversation the page sends is not used (a split may have just cut it in two).
- **A voice points to a conversation and a label**; `apart` points to a voice; `enrolled` points to a sentence's `rowid` and a name.

### Sentence IDs and historical references

Both the final and late layers use `db.identify_finals`. IDs incorporate the device, the interval, the original words and the occurrence number of otherwise identical turns in the same batch. Two speakers saying the same words at the same millisecond in separate turns can each be marked. Speaker corrections, conversation splits and merges preserve IDs. Old IDs match exactly first. A legacy time prefix can resolve a new row if the match is unique in scope. Ambiguous star and single-sentence speaker edits return 409. Refresh and use the full ID.

- Normal processing resumes at the recorded cursor. Manually rewinding `finalized_to` to rewrite committed speech makes `db.replace_sentences` delete and reinsert rows. Changed timing or words can change an ID and leave a star without a matching sentence.
- The enrollment ledger (`enrolled`) and in-memory rename undo still refer to SQLite `rowid` values. A forced rewrite can invalidate these references. An upgrade leaves historical sentences in place.

Sentences the late layer inserts carry `late = 1`. `replace_sentences` never deletes them, and never inserts a new sentence that overlaps one.

### Speaker labels

1. **Numbered within a conversation at finalization.** Each device's final layer has a `Diarist`. With each new sentence it clusters the open conversation's voiceprints again. A cluster whose mean is close to my voiceprint is labelled 我; close to a person in `people`, that person's name; otherwise `S<n>`. Very short turns may stay anonymous. The music tag does not replace the speaker. When a conversation closes, the `Diarist` is reset and the next conversation starts again at `S1`. So `S1` means something only within one conversation.
2. **Relabelled as a whole when the conversation closes.** `relabel_rows` clusters the whole conversation's voiceprints again and changes the labels that differ, before the conversation is written to `conversations`.
3. **Then renamed by a person.** A rename (`POST /api/conversation/{id}/rename`) changes, in one transaction, the label's sentences in that conversation, `participants`, the voice, `apart` and the name hints, then redoes the summary. When the new name is a person's name, up to 20 of those sentences are learnt into `people`, each recorded as a row in `enrolled`. Every `Diarist` of the tenant gets the new voiceprint at once, so later conversations recognize that person. A name typed on the pages is checked first (`check`): when the name is in use already, or the voice sounds like another named person, the page asks whether to merge or start a new person. The answer of a rename lists the earlier conversations where the same voice is still unnamed (`also`); 「一起改」 (rename them too) names those as the speakers page does (`POST /api/speakers/name`). When that card sounds like two people, only the voices of this one's half are listed; one undo takes back both the rename and 「一起改」.

A rename writes no table of renames. Its undo is a snapshot of the 20 latest renames in memory (`UNDO_KEEP`), lost on a server restart. What persists is the sentences learnt in `enrolled`. `conversation_aliases` records merged conversations, not renames.

### Diagrams

In the three diagrams below, a solid line is a stored key. A dashed line is a lookup by device and time, with no key stored.

#### Audio and text

```mermaid
erDiagram
    pieces {
        text device PK
        int start_ms PK
    }
    final_piece {
        text device
        time from_to "memory only"
    }
    late_spans {
        int id PK
        text status
    }
    drafts {
        text source
        text id
    }
    sentences {
        text source
        text id
        text speaker
    }
    walls {
        text device PK
        text at PK
    }
    conversation_aliases {
        text old PK
        text new
    }
    processed_audio {
        text device PK
        int start_ms PK
        int end_ms PK
        text layer PK
    }
    conversations {
        text id PK
        text device
    }

    pieces }o..o{ final_piece : "overlapping time"
    final_piece ||..o{ processed_audio : "written at commit"
    pieces }o..o{ late_spans : "the late parts"
    final_piece ||..o{ sentences : "written at commit"
    late_spans ||..o{ sentences : "late_job"
    drafts }o..o{ sentences : "shown after finalized_to"
    sentences }o..o| conversations : "same device, start within"
    walls }o..|| conversations : "where it was split"
    conversation_aliases }o--|| conversations : "new"
```

#### AI and references on a conversation

```mermaid
erDiagram
    conversations {
        text id PK
        text device
    }
    summaries {
        text conversation PK
    }
    sentences {
        text source
        text id
        text speaker
    }
    timelines {
        text conversation PK
    }
    name_hints {
        text conv PK
    }
    feedback {
        text conv
    }
    todo_dismissals {
        text id PK
        text conv
    }
    todo_marks {
        text id PK
        text conv
    }
    stars {
        text id PK
        text device
        text start
        text conv
    }
    reports {
        int id PK
        text device
        text start
    }

    conversations ||--o| summaries : "conversation"
    conversations ||--o| timelines : "conversation"
    conversations ||--o| name_hints : "conv"
    conversations ||--o{ feedback : "conv"
    summaries ||--o{ todo_dismissals : "todo id"
    summaries ||--o{ todo_marks : "todo id"
    conversations ||--o{ stars : "conv"
    sentences ||--o{ stars : "id"
    reports }o..o| conversations : "same device, start within"
    sentences }o..o| conversations : "same device, start within"
```

#### People

```mermaid
erDiagram
    conversations {
        text id PK
        text device
    }
    voices {
        text conv
        text label
    }
    sentences {
        text source
        text id
        text speaker
    }
    contacts {
        text id PK
        text name UK
        text display_name
    }
    person_links {
        text member_id PK
        text parent_id
        int feedback_id
    }
    person_feedback {
        int id PK
        text person_id
    }
    people {
        text name PK
    }
    apart {
        text voice PK
        text grp PK
    }
    enrolled {
        text name
        int row
    }
    aliases {
        text alias PK
        text name
    }
    profiles {
        text name PK
    }

    conversations ||--o{ voices : "conv"
    voices ||--o{ apart : "conv|label"
    sentences }o..o{ voices : "speaker = label"
    sentences ||--o{ enrolled : "row = rowid"
    people ||--o{ enrolled : "name"
    contacts ||--o| people : "name"
    contacts ||--o{ aliases : "name"
    contacts ||--o| profiles : "name"
    contacts ||--o{ person_feedback : "person_id"
    contacts ||--o| person_links : "member_id"
    contacts ||--o{ person_links : "parent_id"
    person_feedback ||--o| person_links : "feedback_id"
```

## Layers

The server runs three transcription layers over one audio stream and two AI layers over conversations.

| Layer | When it runs | Reads | Writes |
|---|---|---|---|
| Final | Always, per device (`final_loop` in `device_pipeline.py`) | The device's stream from `finalized_to`, without what lies after a `hold` or what the late layer has processed | `sentences`, `processed_audio` (`final`), `conversations`, `summaries` (`pending`), `timelines`; `finalized_to`, `open_conversation`, `live` in `kv` |
| Draft | A page watches and the device had new audio in the last 120 s (`drafting`) | The device's newest 300 s of audio (`edge_feed`, skipping any backlog) | `drafts`; `draft_to` in `kv` |
| Late | One serial processor per tenant (`processor` in `late.py`) | `late_spans`; pieces read at exact times (`read_exact`) | `sentences` (`late = 1`), new or merged `conversations`, `voices`, `conversation_aliases`, `processed_audio` (`late`), `summaries` (written again) |
| Live analysis | A page is in front, the conversation going on has 60 s of speech, then after every 120 s of new speech; or 立即总结 (summarize now) is pressed | The open conversation's final sentences plus drafts (`open_view`) | `live:<d>` in `kv`; `timelines` when the conversation closes |
| Summary | Queued when a conversation closes; 4 workers (`SUMMARY_WORKERS`) | `conversation_rows`; when a live analysis exists, its agent writes the final summary | `summaries`; then `name_hints`, and `profiles` that already exist |

Before a conversation of at least 10 minutes (`SPLIT_MIN_S`) is summarized, `split.py` checks whether to split it. On a split, the first part keeps the `id`; each later part becomes a new conversation with a row in `walls`, and each part is queued for its own summary. A conversation with less than 60 s of speech gets no LLM call; its title is its first sentence (`summary.py`).

**Summary subscriptions.** A tenant records requests in `summary_versions`. Only the transaction accepting the latest body publishes `SummaryCommitted` after commit. Todo resolution, shadow evaluation, name hints, existing profiles and episode checks track progress independently. The optional place worker uses `place_progress`. Adding a place never publishes another body. Readers start with new summaries and catch up by sequence after a restart. A failed manual rewrite preserves the previous body and any still-applicable analysis. `todo_store.py` owns task identities, user marks and reference changes. A single model call can still produce both a summary and its todos.

Curator checks interruptions before the final body commits. Episode checks member readiness after commit.

- **S1 Curator (`curator.py`)**: when the summary sentinel flags embedded calls (`detached_spans`) and `curated_depth == 0`, the Curator Agent verifies them with 4 local read-only DB tools, applies atomic wall splits (`split.apply(..., force=True)`) with `curated_depth = 1` anti-recursion and an audit row in `curations`, and supports lossless rollback via `split.unsplit()`.
- **L2 `Episode` (`episodes.py`)**: runs only once the target L1, any S1 sibling parts, and recent lookback candidates (within 60 min) have left `pending` / `curator.due`; lazily folds ≥ 2 same-session L1 segments into a unified summary with deduplicated to-dos/decisions while keeping all original L1 summaries and user marks intact, with idempotent 100% lossless rollback via `unmerge_episode`.

New recordings are archived by device and hour. Audio is kept forever by default. In Me, choose 90, 30 or 0 days for automatic removal. Text, summaries and to-dos remain available.

### Evidence, daily recaps and model calls

`memory_writes.py` updates evidence in the transaction that writes the summary, profile or episode. It preserves existing citations before replacing a source. A failed evidence write rolls back the source change. Place, live audio corrections and error notes are metadata patches and do not trigger extraction or further analysis.

`recap_schedule.py` coordinates manual requests, local-time schedules and late-audio recovery under the same tenant lock. `recap.py` selects the day's inputs and generates the recap. Features use `model_client.py` for streaming, retries, permission checks and usage reporting. Each feature owns its prompts, evidence checks and interpretation of the response.

## The processing loop

The final layer is not a state machine with fixed states. It is one cursor and one loop: everything before `finalized_to` is final, and each turn of the loop cuts the next stretch after the cursor, processes it, commits it and moves the cursor.

```mermaid
flowchart TD
    A["A piece arrives<br/>in pieces"] --> B["audio.stream<br/>the device's stream in order<br/>nothing after a hold<br/>skips what the late<br/>layer processed"]
    B --> C["Segmenter<br/>VAD finds speech<br/>at most 900 s in memory"]
    C --> D{"next_cut<br/>a cut point after<br/>finalized_to?"}
    D -- "yes" --> E{"speech<br/>in it?"}
    E -- "no" --> T
    D -- "not yet" --> W["wait 2 s"] --> D
    E -- "yes" --> G["engine<br/>voiceprint labels"]
    G -- "fails" --> R["take back voiceprints<br/>wait 10 s<br/>cursor unchanged"] --> W
    G -- "ok" --> H["Grouper<br/>sentences into conversations<br/>closed after a 300 s pause"]
    H --> T["commit in one transaction<br/>move finalized_to<br/>record this device’s coverage"]
    T --> D
```

### Cut points

`next_cut` in `segmenter.py` looks after `finalized_to`, in this order:

1. At the first silence of 30 s (`QUIET_S`; leading and trailing silence count), it cuts 15 s into that silence.
2. Without one, once 300 s of audio is there (`CHUNK_S`), it cuts in the middle of the widest pause in the last 60 s (`CUT_SEARCH_S`). With no pause at all, it cuts at 300 s.
3. When the recorder has stopped (`end_at:<d>`) and all its audio is in the stream, it cuts at the end of the audio, even in speech.
4. Otherwise it returns nothing and waits for more audio.

Except in case 3, every cut lies in silence or at exactly 300 s, so the engine always hears the end of a sentence.

### One transaction per commit

`commit` writes one final piece's results in one transaction: the sentences that replace its time, its `processed_audio`, the conversations it closed with their `pending` summaries and live timelines, the new `finalized_to`, and `open_conversation`. All of it is written, or none. Summaries are queued and pages are told only after the commit.

### Retries

- **The engine call fails:** `ENGINE_FALLBACK` is tried first, when set (`asr.py`). If that fails too, the voiceprints this piece added to the `Diarist` are taken back, the loop waits 10 s, and `finalized_to` stays. The next turn cuts again from the same place.
- **The pipeline raises:** `lasting` in `server.py` starts it again from `finalized_to` 60 s later (`RESTART_S`), as after a server restart.
- **Decoding fails:** after 3 failures in a row on a long file, the device's stream stops and the pages ask you to check the file and restart the server (`audio.stream`).
- **A summary fails:** it is tried again after 10, 60 and 300 s. If all fail, it is `failed`; an existing summary is kept.
- **A late span fails:** it is tried again after 30 s, then 60 s. The third failure makes it `failed` (`late_store.failed`).

### Resuming after a restart

Progress kept in the store resumes. State kept only in memory is rebuilt:

| State | Kept in | After a restart |
|---|---|---|
| Where finalization is | `finalized_to:<d>` | The stream is read again from the piece holding that time |
| The conversation going on | `open_conversation:<d>` | The `Grouper` continues it |
| Drafts, live analysis | `draft_to:<d>`, `live:<d>` | Used again |
| A late span being processed | `processing` in `late_spans` | Back to `waiting` with its try count kept; one with 3 tries becomes `failed` (`late_store.recover`). One waiting for the infer service is already back to `waiting` at the stop, that try given back, at most 3 times a span (`late_store.stopped`) |
| Summaries not written | `pending` in `summaries` | Queued again when the summary workers start |
| Audio, VAD and voiceprint clusters | Memory | Fed again from `finalized_to`. The earlier voiceprints are gone, so relabelling the whole conversation at its close may be skipped |
| Rename undo | Memory | Lost |

`finalized_to` is stored to the µs so that a restart does not send the last few samples to the engine again as not yet final.

### Hold: waiting for a backlog

A phone may upload what is said now while it reads older audio off the recorder's card from a time they were apart. Each upload then carries `hold=<unix ms>`: "there is still audio before this time to send". The final layer stops at that time and waits; the draft layer does not (`audio.hold`, `audio.held`).

It stops waiting when any of these happens:

- An upload comes without `hold`, or the phone calls `POST /api/hold/release`.
- The phone keeps saying hold, but no older audio arrives for 20 minutes (`HOLD_STALE_S`).
- 12 hours pass since the hold was first said (`HOLD_MAX_S`).
- `finalized_to` is already past that time.

Older audio that arrives after that is late audio.

### How late audio is routed

```mermaid
flowchart TD
    U["A piece arrives"] --> L{"Before where the<br/>final layer has read?"}
    L -- "no" --> Q["Into pieces<br/>the final layer<br/>reads it in order"]
    L -- "yes" --> N["Into pieces for playback<br/>parts no other piece<br/>covers (≥ 0.5 s)<br/>into late_spans"]
    N --> J["Spans within 2 s join<br/>each at most 30 minutes"]
    J --> K{"Ready?<br/>nothing new for 180 s<br/>or the hold let go<br/>and the final layer<br/>has passed it"}
    K -- "no" --> K
    K -- "yes" --> O{"A conversation<br/>going on within<br/>300 s?"}
    O -- "yes" --> DF["deferred<br/>wait for it to close"] --> K
    O -- "no" --> X["Unprocessed intervals on this device<br/>cut by next_cut<br/>transcribed, labelled"]
    X --> Y["One transaction<br/>insert sentences only<br/>late = 1, into a neighbour<br/>or a new conversation<br/>two conversations with<br/>no 300 s gap left merge<br/>conversation_aliases"]
    Y --> Z["processed_audio late<br/>span done<br/>changed conversations<br/>summarized again"]
```

The late layer only inserts sentences and never replaces any: it skips a sentence that overlaps an existing one or whose `id` exists. When two conversations merge, the later one's anonymous labels are matched to the earlier one's by voiceprint. The references in stars, feedback, todos and their marks, voices, enrolled sentences, name hints, the live timeline, profiles and recaps move in the same transaction (`late_merge.merge`). Conversations never merge across a wall.

## Related pages

- [Architecture and data flow](./architecture.md): the parts, how audio comes in, where each engine's speakers come from.
- [Data layout](../reference/data.md): what each table and file holds.
- [Configuration](../reference/configuration.md): which values on this page environment variables can change.

## Long-lived records and evidence

Suppose a release shifts from Friday to Monday. Save the new decision with `supersedes` pointing to the first decision. Both discussions retain their original evidence. Use `same` to link repeated mentions. A fact can take effect on a date (`effective_at`) different from when someone mentioned it (`at`). Project `members` can span conversations and active episodes without joining their boundaries.

- Query `GET /api/memory` by one of `id`, `conversation`, `person`, `project` or `kind`. A source query can return records from old summaries or profiles at revision 0 before they have their own rows. Person queries include members of the same group until the merge is undone.
- Use `POST /api/memory` to create a fact, decision or project, or to edit a record by `id` and `revision`. Include the returned `origin` for revision 0. Re-read after a 409 conflict. Sources append and link lists replace the previous lists. Todos keep their existing completion state. Read access permits queries. Edits require full access.
- `memory_items` holds current values, `memory_sources` cites conversations and identifiable utterances, `memory_links` stores relationships and `memory_revisions` retains history. Regeneration preserves manual edits. Lookup by id also retrieves retired claims and their history.

### Optional long-term memory

Enable `memory_capture` for an individual account and open **Me → Long-term memory**. Browse facts, preferences, events, projects, todos and decisions. Follow a citation to the original conversation. The same name may refer to several projects. Automatic links require matching evidence for both the subject and the work involved. The related view includes records from the whole conversation, including other matters discussed there.

- Events and preferences are categories of facts. The `fact` filter on `GET /api/memory` includes all three. Select `plain_fact`, `event` or `preference` for just one category. An event may have an explicit date in `effective_at`. When no date can be verified, consult the cited words.
- Extraction uses final utterances at summary time, including when closing a live analysis. Even standalone exchanges under ten seconds can qualify. New facts, preferences, events and projects require identifiable evidence. Reports and inferences have separate labels. An inference needs a reason and at least two distinct utterances.
- Decisions can include quoted reasons and alternatives. Todos keep their owner and recipient separate. If someone promises to send you the drawings, they own the task. One conversation supports an interpretation of that occasion. A recurring pattern needs independent occasions. A new date can replace an earlier plan when the subject, action and explicit change are supported by the source. Both records remain available.
- Built-in Ask can search records with conversation evidence by keyword, including revisions and explicit decision replacements. Check the cited transcript for mistakes or omissions, especially when a change of plans has no recorded replacement link.

### Interrupted conversations and shared recordings

With Episodes enabled, non-overlapping turns on another device or across midnight may continue an earlier discussion. This requires an explicit resumption, material in common and two verified excerpts within the lookback window. Ambiguous candidates stay separate. For mixed-device sessions the player selects the device of the current segment or links back to its conversation if the source cannot be established. A replayed source retains its own identifiers.

Day lists and recaps can group recordings that overlap strongly and contain multiple matching phrases. The original conversations stay searchable. The calendar counts stored segments, which may differ from the number of distinct exchanges.
