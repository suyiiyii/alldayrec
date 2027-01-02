---
type: reference
---

# Configuration

Start `alldayrec` without keys to use the default Qwen engine. Open the session link printed in the terminal, verify a Bailian Beijing key and allow network access. The server then downloads models and opens the connection page. Complete environment configurations still start as before. Configure other engines with the variables below.

## Local setup and diagnostics

- Setup listens on `127.0.0.1` only. The wizard saves the key for Qwen and the default `qwen-plus` in `dashscope.key` (mode `0600` on Unix, access limited to the current user on Windows) under the data directory. Verification and consent create `lan.enabled`. The regular server respects an explicit `HOST` setting. A loopback address prevents phone connections. Stop the service and move this marker aside to repeat setup.
- `alldayrec status` and `alldayrec diagnose` output JSON. Choose a port with `--port`. Diagnostics check health, configured binding, interface types, free disk, ffmpeg and model catalog access without sending recordings. Catalog access does not guarantee quota for every model.
- `alldayrec set-key` reads one line from standard input or prompts without echoing. Restart after updating the key. Initial consent still happens in the browser. For Docker, supply environment settings first, then enter a reachable host address and published port on the connection page.
- The connection page offers a QR code and pending requests. The wizard enables discovery and direct pairing with network access. Existing installations must opt in with `PAIRING_ENABLED=1` on a trusted direct network. Set it to `0` to disable. HTTP is unencrypted. Keep pairing off on public or proxied deployments. mDNS advertises on LAN interfaces only. For Tailscale or networks without multicast, select an address reachable from the phone and scan its QR code.
- Run `alldayrec pair list`. Compare the six digits on both screens before running `alldayrec pair approve <request_id>`. If they differ, use `alldayrec pair reject <request_id>`. Select the approving account with `--tenant <id>` on multi-account servers.

## tenants.json

A JSON array with one entry per person (tenant). Its permissions must be 600.

```json
[{"id": "main", "token": "<token>", "data": "/data/main", "recordings": "/data/main/recordings"}]
```

| Field | Description |
|---|---|
| `id` | The tenant name, used in logs and metrics |
| `token` | The token the app and the web pages send (`Authorization: Bearer` or a cookie) |
| `data` | The data directory: `live.db` and more, see [Data layout](./data.md) |
| `recordings` | The recordings directory |
| `lang` | Optional. The language the LLM writes this person's content in (summaries, to-dos, live analysis, the daily recap, "ask AI" answers and more): `zh` or `en`. Without it, `UI_LANG` applies, and without `UI_LANG`, `zh`. Once the language is switched on the web page 「我的」 (Me) (`PUT /api/lang`), that choice wins: it is kept in this person's database and survives a restart |
| `sound` | Optional, default `false`. `true`: with `SOUND_MODEL` set, this person's recordings get environmental sound scores by themselves (see [Environmental sound](#optional-environmental-sound) below). Either way, with `SOUND_MODEL` set, trims wait for those scores |
| `memory_capture` | Optional, default `false`. Enables the [optional long-term memory](../explanation/domain-model.md#optional-long-term-memory) for this account. Short transcripts may also go to the configured model and built-in Ask can search cited records. Review [data sharing](../explanation/privacy.md#optional-long-term-memory) first. |
| `seg_emb` | Optional, default `false`. `true`: the voiceprint (ReDimNet2, fp16) taken of each recognized segment at finalization is kept in the `seg_emb` table of this person's `live.db`, with no extra computation and no change to any recognition result. These are the voiceprints of everyone near the wearer, see [Privacy](../explanation/privacy.md). About 1.1 MB a day at some 3,000 segments a day (384 bytes a vector). It only keeps them; letting an AI agent read them is `voice_tools` |
| `persona_v2` | Optional, default `false`. `true`: people profiles take the person's own sentences as evidence instead of summary points; only people you named get one, and fragments, a label that took most of the speech in a crowd, words said to an AI, media played aloud and dictation are no evidence; a profile is void once its labels change. See [Privacy](../explanation/privacy.md#people-profiles). With `false`, profiles use summaries. Correcting speaker attribution hides affected profiles until refresh. Up to about 20,000 input tokens a profile |
| `voice_tools` | Optional, default `false`. `true`: a connected AI agent (MCP's `voiceprint`, `voice_compare`, `voice_nearest`; HTTP's `GET /api/voiceprint*`) can read the voiceprint of any sentence (or a stretch of one) and compare it with other sentences, the people you named, 「我」 (me) and a conversation's labels, to check for itself who said it. Read only: a voiceprint `seg_emb` kept is used as it is, any other is made from the audio and not kept, so it works with `seg_emb` off too. One made from the audio takes at most 15 s of it, one at a time in the whole process, and another is refused at once (「正在算别的声纹」); with an inference service (`INFER_URL`) it is one try of at most 10 s, and for 30 s after a failed one, calls get an error at once; so do calls while the service is marked failing, until finalization's calls bring it back. None of this holds up finalization. `false`: none of these tools and routes is there. Separate from `seg_emb`: `seg_emb` decides whether everyone's voiceprints are kept, `voice_tools` whether an AI agent may read voiceprints. See [Privacy](../explanation/privacy.md) |
| `place` | Optional, default `false`. `true`: after each conversation's summary is written, one more LLM call (`place` in `calls`) guesses where you probably were from the transcript, the conversation's environmental sound and the time, cites its evidence (which sentence, which sound), and keeps it as the summary's `place` field, shown at the top of the conversation's summary; nothing is shown when it is unsure, and sensitive places (medical, religious, police and courts and the like) are not guessed by default (see `place_sensitive`). No other field of the summary changes, and people profiles are unaffected. See [Privacy](../explanation/privacy.md#where-you-probably-were). `false`: exactly as before. About 6,000 input tokens a conversation (mostly the transcript) |
| `place_async` | Optional, default `false`. With `place` enabled, a tenant worker processes locations for new summaries. Remount the tenant after changing the flags. First activation skips existing summaries. Restarts resume unfinished work. Changing the location policy retires pending work. Turn this flag off for inline processing, or disable `place` to stop location analysis. |
| `place_sensitive` | Optional, default `false`; matters only with `place` on. `true`: medical, religious, political-gathering, police and court, rehab and LGBTQ places are guessed and shown like any other: the prompt has no ban on them (`prompt_version` 3) and the code filters no sensitive words; every other rule (a cited sentence and so on) holds. See [Privacy](../explanation/privacy.md#where-you-probably-were). `false`: exactly as without it |
| `media_view` | Optional, default `false`. `true`: the summary tells three kinds of sound apart (`prompt_version` 25): media played aloud (videos, TV, podcasts: `media_spans`), broadcasts, prompts and music (a subway's next stop, navigation, pure music: `broadcast_spans`), and live speech; a call on speaker and an online meeting are live, the far end takes part. Neither kind goes into the summary text, people, todos or decisions. On the conversation page's transcript each run is greyed and folded, named 外放 (played aloud) or 广播/提示音 (announcement/prompt), with 改回现场 (said here) beside it: that run becomes live speech, and stays so when the summary is written again; 恢复为外放 (back to played aloud) or 恢复为广播/提示音 in its place undoes it. Renaming a label to someone else and a 「是」 to a voice check that teaches someone's voiceprint learn no line of either kind; renaming a label to 我 takes the label's voiceprint as a whole, not line by line, and a label mostly in either kind is never a candidate; the transcripts your AI assistant reads (MCP `transcript`, 问 AI) mark such lines （外放） and （广播）. See [Privacy](../explanation/privacy.md#played-aloud-and-broadcasts). Existing summaries stay; redo them with `resummarize --version 23` (see [Data](./data.md)). `false`: exactly as before |
| `client_perf` | Optional, default `false`. `true`: accepts sanitized frontend and WebView profiling events (`POST /api/perf/client`) into this tenant's `perf_client` table and exports aggregated `lr_client_*` Prometheus metrics without any transcript text or audio. `false`: returns 403 and collects nothing |
| `curator` | Optional, default `false`. `true`: enables the S1 post-summary Curator Agent (`curator.py`) when the summary sentinel flags `detached_spans` and `curated_depth=0`, using 4 local read-only DB tools to verify and extract embedded calls with lossless rollback. Off by default in multi-tenant setups; single-tenant setups may also enable via `CURATOR_ENABLED=1` |
| `episodes` | Optional, default `false`. `true`: enables L2 `Episode` same-session aggregation (`episodes.py`) after L1 and S1 settle, lazily folding ≥ 2 interrupted/resumed L1 segments within 60 minutes into one timeline card with unified summary, deduplicated to-dos/decisions, and lossless rollback (`POST /api/episode/{id}/unmerge`). Off by default in multi-tenant setups; single-tenant setups may also enable via `EPISODES_ENABLED=1` |
| `todo_gate` | Optional, default `"off"`; one of `"off"`, `"shadow"`, or `"on"`. `"shadow"`: whenever a conversation's summary finishes or is regenerated (`status=done`) with any **un-gated candidate to-do IDs**, spawns an independent background task (never blocking summary workers; per-tenant concurrency is capped by `TODO_GATE_CONCURRENCY`, default `2`) to run deterministic L0 rules (R1 immediate-only timing, R2 same-conversation duplicates, R3 7-day cross-conversation repeated long quotes; explicit reminders matching 提醒我 / 帮我记 / 记一下 / 别忘了 / 加到提醒事项 skip R1, R3, and the 5-dim gate and are always kept, except R2 still folds duplicate extractions at the same `(at, owner)` within one conversation so one copy remains) and a 5-dimensional LLM gate (`todo_gate` in `calls`, reusing `LLM_*`; any error or timeout fails open and keeps the item) on only those un-gated IDs, leaving already-gated IDs and any owner `restored_at` untouched, writing verdicts into `todo_gate` without deleting or mutating raw to-dos, while leaving the UI and automatic resolution (`todo_auto`) unchanged. `"on"`: the conversation page collapses folded to-dos into "Folded N items" where each can be expanded and restored (persisted, with undo); `/todos`, person pages, daily recaps, `todo_auto` (tracking pool, auto-resolved list, and recap count), and agent queries (including conversation details) show only kept or restored to-dos. Untouched historical conversations are never automatically backfilled on startup. `"off"`: gate disabled |

- Location: `DATA_DIR/tenants.json` (see `DATA_DIR` below). In the Docker image `DATA_DIR` is `/data`, which makes it `data/tenants.json` on the host.
- When the file is missing, the server's first start makes one: one tenant `main` with a random token and the directories `DATA_DIR/main` and `DATA_DIR/main/recordings`, and logs the link that signs you in, `http://127.0.0.1:<PORT>/connect?token=<token>`.
- `id`, `token`, `data` and `recordings` must each be unique across tenants.
- With a single tenant the token can be empty. The server then skips authentication and must stay on `127.0.0.1`. With several tenants, each one needs a token.
- The server reads this file only at startup.

## .env

[`.env.example`](https://github.com/suyiiyii/alldayrec/blob/main/.env.example) lists every variable below, each with a comment. "Example value" is the value in `.env.example`, your starting point once you copy it to `.env`; "When unset" is the default in the code when the variable doesn't exist at all.

Put each comment in `.env` on a line of its own: Docker Compose reads `VAR=   # comment` as the value `# comment`.

### Required: ASR

| Variable | Example value | When unset | Description |
|---|---|---|---|
| `ENGINE` | `qwen` | `qwen` | The ASR engine of the final layer: `qwen`, `volc`, `stepfun-sse`, `stepfun`, `stepfun-file`, `assemblyai`, `openai-compatible`, `local`. See [Change the ASR engine](../how-to/change-asr-engine.md) |
| `DASHSCOPE_API_KEY` | empty | — | Alibaba Cloud Bailian (DashScope) key, Beijing region. Used by `qwen` and `qwen-stream` |

### Required: LLM

Used for conversation summaries, to-dos, "ask AI" and the daily recap. Any OpenAI-compatible `POST /chat/completions` endpoint that supports tool calls and `response_format` `json_object` works: a cloud service, or one you run yourself (vLLM, llama.cpp, Ollama).

| Variable | Example value | When unset | Description |
|---|---|---|---|
| `LLM_BASE_URL` | `https://dashscope.aliyuncs.com/compatible-mode/v1` | required | The endpoint; the server appends `/chat/completions` |
| `LLM_API_KEY` | empty | required | The endpoint's key; with the example's Bailian compatible mode it is the same key as `DASHSCOPE_API_KEY` |
| `LLM_MODEL` | `qwen-plus` | required | The model name |
| `ASK_LLM_BASE_URL`, `ASK_LLM_API_KEY`, `ASK_LLM_MODEL`, `ASK_LLM_EXTRA` | empty | falls back to `LLM_*` / `{}` | Optional dedicated endpoint and extra JSON request fields for "ask AI" (`kind=ask`, e.g. disabling reasoning). Each unset field falls back to `LLM_*` |
| `SUB_LLM_BASE_URL`, `SUB_LLM_API_KEY`, `SUB_LLM_MODEL`, `SUB_LLM_EXTRA` | empty / `qwen-flash` | falls back to `ASK_LLM_*` → `LLM_*` | Optional lightweight sub-model for multi-day deep ask Map calls (`kind=ask_sub`). Each unset field falls back to `ASK_LLM_*` then `LLM_*` so single-key setups work out of the box |
| `DEEP_ASK_CONCURRENCY`, `DEEP_ASK_TIMEOUT_S` | `8`, `35` | `8`, `35` | Optional concurrency cap (1–16) and total Map wall-clock timeout (seconds) for multi-day deep ask; unfinished shards cancel cleanly on timeout while completed evidence still synthesizes |
| `LLM_FALLBACK_BASE_URL`, `LLM_FALLBACK_API_KEY`, `LLM_FALLBACK_MODEL` | `https://api.deepseek.com`, empty, `deepseek-chat` | no fallback | A backup endpoint, used only when all three are set. Any LLM call (summaries, 问 AI, recaps and the rest) that times out, gets a 429 or a 5xx, or cannot connect is tried once more there. A 4xx is not (the request itself is wrong), nor a streamed answer that has started. Each try is its own row in the calls log; the backup's model name is prefixed `fallback:` |

### Optional

| Variable | Example value | When unset | Description |
|---|---|---|---|
| `DATA_DIR` | empty | the user data directory: `~/.local/share/alldayrec` on Linux (`alldayrec` under `XDG_DATA_HOME` when that is set), `~/Library/Application Support/alldayrec` on macOS | The directory `tenants.json` is in; without `MODELS_DIR` the model files go in its `models`, and the tenant a first start makes in its `main`. Fixed at `/data` in Docker |
| `MODELS_DIR` | empty | `DATA_DIR/models` | The model files directory, an absolute, writable path; missing files are downloaded here at startup. Fixed at `/data/models` in Docker |
| `PORT` | `8770` | `8770` | The port to listen on. Docker Compose fixes it at `8770` |
| `HOST` | `127.0.0.1` | `127.0.0.1` | The address to listen on; set `0.0.0.0` when the reverse proxy runs on another machine. Docker Compose fixes it at `0.0.0.0` |
| `HOLD_STALE_S` | `1200` | `1200` | While the phone keeps reporting its backfill hold, resume finals after this many seconds without new audio before it. A silent phone is still waited for up to 12 hours; returning after more than 5 minutes gives fresh grace for its backlog. Older audio that arrives later is transcribed as late audio (see `LATE_SETTLE_S`). Set very high (e.g. `315360000`) to effectively disable the no-progress timeout; `0` expires immediately, it does not disable it |
| `DRAFT_ENGINE` | empty | same as `ENGINE` | The engine of the draft layer (while a page is open); it can also be `qwen-stream`: while a page is open, the audio streams to Qwen (Bailian qwen-audio-3.1-asr-flash-streaming, with `DASHSCOPE_API_KEY`), so words show as they are said |
| `ASR_VOICE_ENGINE` | empty | draft engine | Spoken questions only. Never uses the recording fallback. |
| `ENGINE_FALLBACK` | empty | none | The engine used when `ENGINE` or `DRAFT_ENGINE` fails on a window (402, 451, 5xx, timeout); empty means a retry later |
| `LOCAL_TERMS_TENANTS` | | | Comma-separated tenant IDs for [local search terms](../how-to/add-terms.md). Empty disables it |
| `LOCAL_TERMS_SEEDS` | `{}` | `{}` | JSON object mapping each tenant ID to up to 50 seed terms |
| `HOTWORDS` | `1` | `1` | `0` sends no ASR engine the hotwords ([terms](../how-to/add-terms.md)); the prompts for summaries and answers still carry them |
| `VOLC_ASR_KEY` | empty | — | The API key of a Volcengine Ark Agent Plan, used by `volc` |
| `STEPFUN_API_KEY` | empty | — | StepFun key, used by `stepfun` and `stepfun-sse` |
| `STEPFUN_SSE_URL` | empty | `https://api.stepfun.com/v1/audio/asr/sse` | The StepFun SSE endpoint; the default is the pay-as-you-go address; for Step Plan use `.../step_plan/v1/audio/asr/sse` |
| `LOCAL_ASR_URL` | empty | the k2-fsa/sherpa-onnx GitHub Release | Where `local` downloads its model tarball (about 136 MB) from; the same tarball on a mirror works too (sha256-checked) |
| `ASSEMBLYAI_API_KEY` | empty | — | AssemblyAI API key, used by `assemblyai` |
| `ASSEMBLYAI_BASE_URL` | empty | `https://api.assemblyai.com` | AssemblyAI API base URL; use `https://api.eu.assemblyai.com` for EU data residency or a self-hosted proxy |
| `ASSEMBLYAI_SPEECH_MODEL` | empty | `universal-2` | Comma-separated AssemblyAI `speech_models` list, defaulting to `universal-2` |
| `ASSEMBLYAI_LANGUAGE` | empty | empty (auto-detect) | Fixed AssemblyAI `language_code` (e.g. `en`, `zh`); empty enables `language_detection=true` |
| `ASSEMBLYAI_SPEAKER_LABELS` | `1` | `1` | AssemblyAI single-session speaker diarization (`speaker_labels`); `0` turns it off |
| `UI_LANG` | `zh` | `zh` | The language of what the LLM writes (summaries, to-dos, live analysis, the daily recap, "ask AI" answers and more): `zh` or `en`. A `lang` in `tenants.json` wins. The web pages use it too in a browser that hasn't picked a language; the app's UI doesn't change |
| `RECAP_AT` | `07:00` | `07:00` | Generate the previous day's recap at this account-local time. An empty value disables automatic recaps. Manual regeneration and reminder expiry remain available |
| `SPLIT_MIN_S` | `600` | `600` | Before a conversation at least this many seconds long (start to end) is summarized, one more LLM call checks whether an unrelated conversation began inside it (splitting only on 5 quiet minutes lets voices around, in a mall or on the street, chain several into one) and splits it there, each part with its own summary; `0` never splits. Late audio never merges the parts back. The call sends `reasoning_effort`, so it needs an endpoint that accepts it (a reasoning model); set `0` when yours does not. Existing conversations: `python -m alldayrec.split --since YYYY-MM-DD` (see the top of that file) |
| `CURATOR_ENABLED` | empty | empty (per-tenant) | Global control for the S1 Curator Agent: `0` disables globally; in multi-tenant setups enable per tenant via `"curator": true` in `tenants.json`; `1` enables globally in single-tenant setups only |
| `EPISODES_ENABLED` | empty | empty (per-tenant) | Global control for L2 `Episode` aggregation: `0` disables globally; in multi-tenant setups enable per tenant via `"episodes": true` in `tenants.json`; `1` enables globally in single-tenant setups only |
| `LATE_SETTLE_S` | `180` | `180` | Seconds after the last extension before late audio is processed; end/hold release, or a bean's status saying its phone lacks none of the bean's recording and has no piece left to send, settles it immediately. Spans near an open conversation wait for it to close |
| `LATE_PROCESS_TIMEOUT_S` | `1800` | `1800` | Maximum seconds for one late-audio job; each job contains at most 30 minutes of audio, so processing must be faster than real time (including diarization, RTF < 1); timeouts back off and stop after three attempts, retaining the failure reason |
| `TZ` | `Asia/Shanghai` | the system time zone | The instance zone used for offset-free capture timestamps and the default for accounts without a zone. Docker defaults to UTC. Empty `TZ=` also means UTC |
| `REFINE_EVERY_S` | `20` | `30` | Draft layer: run once after this many seconds without a pause |
| `TURN_GAP_S` | `0` | `1.0` | Above 0, joins adjacent sentences of the same speaker less than this many seconds apart into one line; 0 keeps the engine's own sentence split |
| `FIRMWARE_TOKEN` | empty | none | The token needed, besides the tenant token, to upload recorder firmware (`firmware/devkit/lr_release.py`); empty means no uploads |
| `VM_INGEST_URL` | empty | none | A VictoriaMetrics import URL (e.g. `https://example.com/api/v1/import/prometheus`); the server pushes `lr_*` metrics to it every minute; empty means no push |
| `VM_INGEST_USER`, `VM_INGEST_PASSWORD` | empty | empty | Basic auth for pushing metrics |

### Account time zone and daily recap

Clients send an IANA name such as `{"timezone":"Asia/Shanghai"}` to `PUT /api/timezone`. The last valid update received from any device on the account wins. `GET /api/timezone` reports the selected zone, its source and the instance zone. The calendar, date filters and recap directory follow the new zone. A conversation spanning midnight stays on its start date. A local day may last 23 or 25 hours across a daylight saving change.

Keep the instance `TZ` stable. Original `start` and `end` values remain the playback anchors and pagination cursors. After a client sets a zone, lists also include offset-bearing `start_local` and `end_local`. Old records without offsets cannot distinguish the two occurrences of a repeated hour. A `timezone_warning` identifies ambiguous or skipped wall times and unknown instance zones.

The calendar counts original conversations and speech time per device. Daily answers and recaps count verified simultaneous recordings as one exchange. An exchange spanning midnight belongs to the earliest recording's day. Each transcript remains available. Recaps skip short fragments without useful information. Transcript links keep their original timestamps. A deadline such as “tomorrow” uses the account's local date at the time of the statement.

A day without usable summaries can have an empty recap. If some summaries fail or are queued, the available summaries can still produce a partial recap. The scheduler revisits only dates it actually queued in the past seven calendar days. New inputs refresh the result, with up to three automatic attempts per version. Older uploads refresh only affected dates with an existing recap or an empty-day marker. Changing zones does not launch a historical backfill. The directory omits recaps from other zones. To regenerate one day, use `POST /api/recap/{YYYY-MM-DD}`.

### Optional: hybrid cold storage (object storage or cold directory) {#optional-recordings-in-object-storage}

Without cold storage configured, every recording stays in the `recordings` directory (`STORAGE=local`), as before. Configure either a mounted HDD/NAS cold directory (`STORAGE=dir` + `COLD_DIR`) or an S3-compatible object store (`STORAGE=s3`) to enable automatic hot/cold tiering: the hour being recorded stays on the local SSD; once that hour is over and no piece has arrived for `LOCAL_KEEP_MIN` minutes (default `10`), the whole file is moved to cold storage, verified, and only then deleted locally, so local disk holds roughly the last hour or two. Pieces arriving later go to a local staging file first and are merged into cold storage in batches. The whole process: [Architecture and data flow](../explanation/architecture.md#where-recordings-are-kept).

| Variable | Example value | When unset | Description |
|---|---|---|---|
| `STORAGE` | `s3` or `dir` | `dir` if `COLD_DIR` is set and `STORAGE` is omitted, else `local` | `local`: keep all recordings on local disk; `dir`: seal into a mounted HDD or NAS directory (see `COLD_DIR`); `s3`: seal into an S3-compatible object store with conditional writes (see `S3_ENDPOINT`). `dir` and `s3` are mutually exclusive |
| `STORE_IMPL` | `opendal` | `opendal` | `STORAGE=s3` only. Object store driver: `opendal` (Apache OpenDAL, core dependency and default) or `legacy` (built-in `sigv4.py` + `httpx2`, single PUT, kept for rollback). Both drivers share the same object keys and metadata, so rolling back only requires setting `STORE_IMPL=legacy` and restarting. `STORAGE=dir` always uses OpenDAL |
| `COLD_DIR` | `/mnt/hdd/alldayrec` | required with `STORAGE=dir` | Mounted HDD or NAS directory (mutually exclusive with `STORAGE=s3`; **Linux/macOS POSIX `dir_fd` only** — on Windows, use `STORAGE=s3` with OpenDAL or `STORAGE=local`). Each tenant's cold files live under `<COLD_DIR>/<tenant id>/`. **Create an empty mount marker file `.alldayrec-cold` on the mounted drive once** (e.g. `touch /mnt/hdd/alldayrec/.alldayrec-cold`); the server binds all checks and I/O to an opened mount directory handle and verifies the marker at startup and before/after every transfer so an unmounted drive never writes through onto an empty directory on the local SSD |
| `S3_ENDPOINT` | `https://s3.example.com` | required with `STORAGE=s3` | The endpoint, a port and a path allowed. Path-style requests (`<endpoint>/<bucket>/<key>`), not bucket-named hosts. The store must take conditional writes (`If-None-Match`, `If-Match`) and give an ETag on HEAD: MinIO (tested from 2024-11 releases on), AWS S3 and Cloudflare R2 do; Alibaba Cloud OSS and Volcengine TOS are untested |
| `S3_BUCKET` | `alldayrec` | required with `STORAGE=s3` | The bucket; create it first |
| `S3_ACCESS_KEY`, `S3_SECRET_KEY` | empty | required with `STORAGE=s3` | The access key, allowed to read, write, delete and HEAD in that bucket |
| `S3_REGION` | `us-east-1` | `us-east-1` | The region requests are signed for; for MinIO usually `us-east-1` |
| `S3_PREFIX` | `alldayrec/` | empty | The keys' prefix. Each tenant's objects are under `<S3_PREFIX><tenant id>/`. One prefix per server instance; instances sharing a bucket each use their own. A tenant records the prefix in its own store the first time it uses the object store and keeps it, so a tenant moved into another instance (`tenants.sh merge`) still reads its own objects; the instance it moves into must use the same `S3_ENDPOINT` and `S3_BUCKET` (the store records only the prefix) |
| `LOCAL_KEEP_MIN` | `10` | `10` | Minutes after an hour ends and its last piece arrives before moving it to cold storage and deleting the local file (e.g. `10080` for 7 days). **Note: raising this value means recordings exist only as a single local copy during that window and consume more local disk space** |
| `SEAL_IDLE_S` | `600` | determined by `LOCAL_KEEP_MIN` | Legacy seconds-based setting, still honored when set; when both `LOCAL_KEEP_MIN` and `SEAL_IDLE_S` are set, `LOCAL_KEEP_MIN` wins |
| `MERGE_IDLE_S` | `90` | `90` | A sealed hour's staged late pieces are merged into cold storage once none has come for this many seconds |
| `MERGE_MAX_BYTES` | `33554432` | 32 MiB | ... or as soon as they add up to this many bytes |
| `MERGE_MAX_S` | `1800` | `1800` | ... or as soon as the first of them has waited this many seconds |

- One cold file/object is at most 5 GB: for S3, `STORE_IMPL=opendal` streams files larger than 5 MiB via S3 Multipart Upload while keeping the 5 GB cap for rollback parity (requiring the store to enforce conditional headers on `CompleteMultipartUpload`, and a bucket lifecycle rule to abort incomplete multipart uploads is recommended); `STORE_IMPL=legacy` uses a single PUT. A file over 5 GB (only a very large import can be one) stays on local disk with an error in the log, and reads as usual.
- Cold directory (`STORAGE=dir`, Linux/macOS POSIX `dir_fd` only) does not depend on extended attributes (xattrs) or ETags: all verification and I/O are bound to an opened mount directory handle; writes stage in `<COLD_DIR>/.alldayrec-tmp` with `fsync`, publish atomically without overwriting (`os.link` / `renameat2(RENAME_NOREPLACE)` / `O_CREAT|O_EXCL`, never overwriting concurrent writers), and `fsync` the full parent directory chain; checksums are stored in SQLite; late merges write a new generation-tagged file (`<HH>.g<gen>.<ext>`), verify size and SHA-256 against the file bytes, atomically switch SQLite rows, and only then delete the superseded file. If the drive unmounts, transfers and reads fail cleanly (playback returns 503, new recordings keep writing locally) without ever writing into an unmounted mountpoint; remounting recovers automatically. On Windows, use `STORAGE=s3` (OpenDAL) or `STORAGE=local`.
- With cold storage unreachable, uploads are written to local disk as ever; sealing and merging retry after 30 s, 60 s, ... up to 10 minutes, and local disk grows. Sealed audio cannot be read meanwhile: playback answers 503 and transcription waits at that piece until storage is back.
- Recordings already on local disk before switching to `s3` or `dir` stay there and read as usual; they are not moved automatically. To move them into cold storage, run `seal adopt` with the instance's environment and time zone: it only marks those hour files as due for sealing, and the running instance seals them as any other (a stopped one once started): write, verify, point rows at cold storage, delete local file. The hour now, a file a piece came to within `LOCAL_KEEP_MIN`, and a file over 5 GB stay local. It takes the same lock as `trim.py`'s `apply` and `purge`, so they never run together. First `--dry-run` to see which files it would take and their total bytes, then `--limit` in batches, each once `lr_store_pending_seal` is back to 0:

  ```sh
  cd server
  uv run python -m alldayrec.seal adopt --tenant main --dry-run    # only lists the files and their total bytes
  uv run python -m alldayrec.seal adopt --tenant main --limit 200
  ```
- The server never overwrites another's object: a new file/object is written only if its key does not exist yet (`If-None-Match: *` / `if_not_exists`), S3 merges replace only the sealed version (`If-Match`), and cold-directory merges always write a new generation-tagged file. Two instances given the same prefix by mistake: the later seal is refused with an error in the log, and that hour stays on local disk.
- Switching `s3` or `dir` back to `local` for a while, then back again: pieces that came meanwhile for hours already sealed are in new local hour files; after switching back these files and their pieces stay on local disk and read as usual, with an error in the log, and are not deleted.

### Optional: environmental sound

Scores every recording (with speech or without) on AudioSet's classes and keeps the scores as they came in the `sounds` table of `live.db` (format: [Data directory](./data.md#environmental-sound-sounds); privacy: [Privacy](../explanation/privacy.md#environmental-sound)). For a tenant with it on, the web pages and MCP make a few reliable sound events from these scores (speech, music, in a vehicle, quiet): sound tags on conversations, a sound bar for each day on the timeline, and a sound filter for conversations (see [Sound tags](../how-to/sound-tags.md); the rules: [Data directory](./data.md#sound-events-sound-events)); for a tenant with it off, nothing shows. Off by default.

| Variable | Default | Description |
|---|---|---|
| `SOUND_MODEL` | empty (off) | The models to run, comma-separated: `mn10_as` (EfficientAT, one result per 10 s) and `yamnet` (a frame every 0.48 s). The first is the main model the trim gate looks at. Both can run at once, each stored on its own. `mn10_as.onnx` is downloaded and checked only when named here (`yamnet.onnx` is always, for hearing music) |
| `SOUND_SINCE` | none | Required with `SOUND_MODEL` (the server refuses to start without it): the server scores the recordings from this time on (ISO, the instance's time zone, e.g. `2026-11-17`) by itself; the history before it only through the backfill command below, never by itself. A new model file (another sha256: a new model) also starts from this time |
| `SOUND_EVERY_S`, `SOUND_SETTLE_S` | `60`, `120` | How often to look for recordings not scored yet; how many seconds after a piece arrived it is scored |
| `SOUND_EVENTS_MODEL` | the first of `SOUND_MODEL` | Whose scores the sound events (tags, the sound bar, the sound filter, MCP) are made from; one of `SOUND_MODEL`'s, or the server refuses to start |

- A tenant also needs `"sound": true` in `tenants.json` to be scored by itself. One without it is not scored, but the trim gate still holds it (below): backfill first, or trim with `--allow-unscened`.
- What gets scored is every uploaded audio piece, transcribed or not, whether its transcription worked or not. A piece that will not decode, or decodes shorter than its recorded length, gets no result and is tried again after a backoff. The models run on one thread in the server process (one stretch at a time in the whole process, the tenants taking turns); with `INFER_URL` set, on the inference service's `POST /scene/<model>`, which needs the same `SOUND_MODEL`. Before the first result from the service is used, the sha256 of its scene models in `/health` is checked; another one is not used, it is logged as an error and tried again after a backoff. An inference service without the model, or with another one, delays only the sound scores, never the voiceprints.
- Metrics: `lr_scene_audio_seconds_total` (seconds of audio scored), `lr_scene_compute_seconds_total` (time in the model), `lr_scene_failed_total` (stretches that failed, waiting to be tried again), each by `model`; `lr_scene_decode_seconds_total` (time decoding: once for all the models) and `lr_scene_backlog_seconds` (seconds some model has still not scored after the hourly full pass, those waiting to be tried again after a failure too; 0 once all are done).
- The trim gate: with `SOUND_MODEL` set, for every tenant (with `"sound"` or not, a `--db` store too), `trim.py` leaves an hour whole (reason `no sound`) while any millisecond of the pieces it would drop has no result of the main model, the history before `SOUND_SINCE` too. There is no tolerance: an unscored bit at the end of a piece, a piece that will not decode or decodes short, all count as not covered. Backfill first, then trim; when those results are really not wanted, `--allow-unscened` trims anyway and logs how many seconds of unscored audio it dropped. With `SOUND_MODEL` empty, trimming is exactly as before.
- Backfilling history (heavy, on one core, per recorded hour: 45–120 s decoding (once for all the models), about 30 s for EfficientAT, 35–40 s for YAMNet; wall-clock time measured on a busy older CPU):

```sh
uv run python -m alldayrec.sounds backfill --tenant main --since 2026-10-01 --until 2026-11-17   # SOUND_MODEL's models
uv run python -m alldayrec.sounds backfill --db <copy>/live.db --recordings <copy>/recordings --since 2026-10-01 --until 2026-11-17 --model mn10_as
```

Backfilling checks the models it runs first (`--model`'s too): run locally, it downloads missing files and checks their sha256; with `INFER_URL` set, it checks the sha256 of the inference service's scene models in `/health`. Another one stops it with an error, nothing written.

Scored on a copy, only the results can be copied back: `sqlite3 live.db "ATTACH '<copy>/live.db' AS c; INSERT OR IGNORE INTO sounds SELECT * FROM c.sounds"`. Keep `--until` no later than `SOUND_SINCE`, so it does not overlap what the server scores itself.

What turning on the background-music gate (`BG_GATE`, in [Other environment variables](#other-environment-variables)) costs. It only keeps what voiceprints learn from: the People page's groups, picking the 这是你吗 (is this you) card's candidates, and splits and merges still use the conversations' voices as they are, and may still show groups that music got into.

- **Renaming to 我 makes the voice again on the spot.** A conversation's voice not made with the gate on, or with music found under it since, is embedded again from the recording when its label is renamed 我 (on a conversation or on the People page): at most 4 sentences of at most 15 s per label. Naming N labels at once on the People page makes up to N×4, one after the other, sharing `INFER_CALLS` with the other voiceprint work, and the request waits for them. What it makes is not stored, so the next time makes it again. Time it on the real inference service before turning the gate on.
- **An old conversation whose recording is gone cannot teach 我.** A voice that needs making again, as above, cannot be made once its recording is trimmed (or for an imported history conversation): the rename still goes through and answers `learned: false`, and no 我 voiceprint is made. Renaming a label to 我 is not the same as remembering 我's voice. A voice made with the gate on and still with no music found under it teaches as before after its recording is gone.
- **Fewer "sounds like X" hints.** `name_check`'s acoustic hint (`like`) on a rename only looks at voices shown free of music; old ones do not count, so `alike` can be empty. The hint that a person of that name exists (`same`) is as before. What is made again on the spot is not stored, so such an old conversation's hint does not come back from it.
- **The 哪个是你 (which one is you) card waits for new conversations.** Its candidates are only voices made with the gate on and still with no music found under them; conversations from before do not count, so after turning it on the card waits until enough new ones come in. On a pick, the candidate's voices are checked again with the scores there are then, and 我's voiceprint is made from those left. None left (music scored after the card came up, or a card from before the gate): nothing is saved, the answer is `learned: 0` and `reason: background_music`, the page says nothing was saved this time, and the card comes again later. Until there is a 我 voiceprint, each round (5 minutes) looks up at most 4 scores per conversation voice.
- **`bank relearn` only uses voices shown free of music.** Those made before the gate do not count; a person with fewer than 5 is kept as is, and its line says `N not shown free of music (BG_GATE)`. The command reads `BG_GATE` and `SOUND_MODEL` from its own environment, so run it with the instance's `.env`, and the tenant's `"sound"` from `tenants.json` when given `--tenant ID` (instead of the store's path; that tenant's store): `python -m alldayrec.bank relearn --tenant <ID> [--apply]`. Given the store's path, it does not know the tenant and filters nothing, as before the gate.
- **A voice changed by a merge, a split or late audio is not known to be free of music**, and is made again the next time a voiceprint learns from it.
- **What the score lookups cost.** Each sentence is one query of the `sounds` table, and the older the sentence, the more rows it scans (on 100,000 synthetic rows, about 347 days: about 31 ms for the oldest sentence, 16 ms halfway).

### Optional: daily sound quality

Scores the sound quality of each device's speech and sums it up by day on the device page of the web app (the "Sound quality" card, not shown while there are no scores). Off by default.

| Variable | Default | Description |
|---|---|---|
| `QUALITY` | `0` (off) | `1`: score every tenant's recordings in the background; `dnsmos-p808.onnx` is downloaded and checked at start (see [Model files](./models.md)) |
| `QUALITY_SINCE` | midnight of the day it is first on | Score from this time on (ISO, the instance's time zone); never earlier |
| `QUALITY_LOW` | `2.5` | Under this is a low score. **Provisional**: of 35 clips the owner rated blind (3.8 on average), 3.0 put 69 % low, too strict; 2.5 is not settled either, until a week of real scores has been looked at |
| `QUALITY_EVERY_S` | `600` | How often (seconds) to look for hours ready to score |

- What is scored: the audio under each device's final sentences (`sentences`), an hour at a time, once that device's final layer is past the end of the hour; each hour once (sentences the late layer adds later are not scored). The hour's speech is joined in time order (10 ms fades at the joins) and cut into 9.01 s windows with no overlap; a last one shorter than 9.01 s is repeated to fill it when it is 3 s or more, else dropped. Audio that did not decode is left out.
- A row per window (the `quality` table, see [Data directory](./data.md)): DNSMOS P.808's raw score (1–5; the model hears the audio at −26 dBFS, the level is kept as `rms_db`) and the share of samples at |x| ≥ 32700 as recorded (calibration gain undone): clipping.
- The report (`GET /api/quality?device=&since=&until=`, by day in the instance's time zone): P.808's median; the share of speech that scored low (speech time of windows under `QUALITY_LOW` over all speech time); minutes of speech in windows clipped over 1 %. Media played aloud (the summaries' `media_spans` and `broadcast_spans`) and the rest are also counted apart: a window is media when half or more of its sentences' time is inside those spans; conversations with no summary yet count as in the room.
- Cost: one thread in the server process, one hour at a time for the whole process (tenants take turns), none of the transcription's or voiceprints' threads. About 70 CPU seconds per hour of speech (measured on one Apple M-series core, audio in 3 s Opus pieces: over 80 % of it is ffmpeg decoding piece by piece, the model itself about 10 ms per window).

### Advanced: only for `stepfun` and `stepfun-file`

When `stepfun` or `stepfun-file` appears in `ENGINE`, `DRAFT_ENGINE` or `ENGINE_FALLBACK`, all four `ASR_*` variables below are required.

| Variable | Example value | When unset | Description |
|---|---|---|---|
| `ASR_UPLOAD_BRIDGE_URL` | empty | — | Your own upload bridge: `POST {filename, content_type}`, returns `{upload_url, download_url}` |
| `ASR_UPLOAD_BRIDGE_TOKEN` | empty | — | The upload bridge's token |
| `ASR_SERVICE_URL` | empty | — | Your own file-mode ASR service (with speakers and word times): `POST /audio/transcriptions {audio_url, model}`, `GET /jobs/{id}` |
| `ASR_SERVICE_BASIC_AUTH` | empty | — | That service's basic auth, written as `user:password` |
| `FILE_MODELS` | `stepaudio-2.5-asr-8006,doubao-seedasr-2.0` | same as the example value | The file-mode engines, in order; a window the first one rejects goes to the second |

### Only for offline scripts

| Variable | Used in | Description |
|---|---|---|
| `LIVE_DATA` | `replay_case.py` | A tenant's data directory |
| `CASES_DIR` | `eval_all.sh` | The directory of labeled evaluation cases |
| `EMB_MODEL`, `SEG_MODEL`, `OWNER_SURE`, `LINK_MIN`, `OWNER_DEFAULT_DEVICE` | `replay_case.py`, `service_case.py` | See those scripts |
| `TRIM_AFTER_DAYS` (default `2`), `TRIM_PAD_S` (`10`), `TRIM_VAD` (`0.1`), `TRIM_PURGE_AFTER_H` (`24`) | `trim.py` | Trimming: how many days after its newest piece an hour file may be trimmed; the seconds kept on each side of speech and of sentences; the VAD threshold for speech (a VAD file made at another threshold is not used); how many hours after a trim `purge` may delete the original (at least 24: less and `purge` refuses to run). See [Where recordings are kept](../explanation/architecture.md#where-recordings-are-kept). With `SOUND_MODEL` set there is also a gate, for every tenant: see [Environmental sound](#optional-environmental-sound) |

### Device gain (`device_gain`)

Not an environment variable: set with a command, `server/gain.sh set <tenant> <device> <dB> [--since <time>]` (`python -m alldayrec.gain` locally). See [Levels and gains](../explanation/architecture.md#levels-and-gains).

- An offset that calibrates the device's own sensitivity is set from `--since 0` (the default), so all of its audio is calibrated by it, the history voices' clips too.
- Some history voice clips (`/api/voice-clip`) have no time (`voices.clip_start` empty: the early external generator wrote none). Such a clip is calibrated only while its device's offset is one value for all time: when the device's first offset row starts at 0 and every offset set is the same, the whole clip gets that offset, as WAV with `X-Gain-Db`. When the device has different offsets, or its first one starts after 0, there is no telling which one the clip falls under: the stored file is served as it is, logged, and counted in the metric `lr_gain_untimed_clips_total` (by device). A device with no non-zero offset gets the stored file. To calibrate these clips exactly, backfill their `clip_start`.

## Other environment variables

The server also reads the variables below, which `.env.example` doesn't list. They are for tuning, and their defaults are the values the author uses.

| Variable | When unset | Description | Source |
|---|---|---|---|
| `SLICE_FOREGROUND_S`, `SLICE_BACKGROUND_S`, `SLICE_SCREEN_OFF_S` | `1`, `20`, `60` | Seconds of audio per piece while the app is in the foreground, in the background, or with the screen off (Android); the app reads them from `/api/client-config` and from the answer to each upload | `routes_upload.py` |
| `SLICE_WATCHED_S` | `2` | While the 实时 (Live) page `/live` is open, pieces in the background and with the screen off are at most this many seconds, so captions appear within seconds even with the phone in a pocket; the card of the conversation going on, on the 时间线 (Timeline) page, does not count. Back to normal within a minute after the page closes | `routes_upload.py` |
| `REFINE_WINDOW_S` | `240` | The most seconds of audio the draft layer handles at once | `device_pipeline.py` |
| `LIVE_EVERY_S` | `120` | The live analysis is redone each time an ongoing conversation gains this many seconds of speech | `device_pipeline.py` |
| `GLANCE_EVERY_S` | `300` | When no live page is open and only the phone notification or lock screen shows live summaries, analysis starts after 1 minute of finalized speech and repeats after each additional N seconds of finalized speech (never triggers draft ASR); raise to slow down or set `0` to disable | `device_pipeline.py` |
| `SQUEEZE_KEEP_S` | `3` | Before audio goes to the engine, silences longer than this many seconds are cut to this length; 0 sends the audio whole | `asr.py` |
| `SQUEEZE_VAD` | `0.3` | The VAD threshold that finds those silences | `segmenter.py` |
| `SUMMARY_WORKERS` | `4` | How many summaries are written at once | `summaries.py` |
| `TODO_GATE_CONCURRENCY` | `2` | Maximum concurrent background `todo_gate` tasks per tenant, preventing LLM call pile-ups when multiple new summaries finish at once | `summaries.py` |
| `QWEN_ASR_MODEL` | `qwen-audio-3.1-asr-flash-filetrans` | The Bailian model the `qwen` engine uses | `qwen_asr.py` |
| `ASR_CALLS`, `INFER_CALLS`, `DB_CALLS`, `MEDIA_CALLS` | `1`, `2`, `8`, `16` | How many local ASR runs, voiceprint computations, whole-database queries and audio encodes or decodes run at once | `threads.py` |
| `FINAL_ASR_CONCURRENCY`, `FINAL_EMBED_CONCURRENCY` | `4`, `2` | Per device: during its backlog, how many final pieces go to the engine at once, and how many of them compute voiceprints at once. Two devices with a backlog each send up to twice as many; voiceprints across the process still share the `INFER_CALLS` slots. Pieces are still labelled, split into conversations and stored in time order, with the same result as one at a time. Without a backlog each device processes one piece at a time. Simultaneous recording on another device does not change this device’s concurrency limit | `device_pipeline.py` |
| `INFER_THREADS` | `4` | onnxruntime threads per voiceprint computation | `infer.py` |
| `INFER_GRAPH_OPT` | `all` | onnxruntime graph optimization level: `all` or `extended` (no NCHWc conv layout; several times faster on some Intel CPUs, ~10 % slower on AMD) | `infer.py` |
| `INFER_URL` | empty | The address of the separate inference service (started with `alldayrec --infer`), for example `https://infer.example.com`. When set, voiceprints, music detection and pyannote are computed only there, and the server neither downloads nor loads their models; while the service fails, the calls wait and try again (2 s, doubling to 60 s) until it answers. Empty: in the server process | `compute.py` |
| `INFER_TOKEN` | empty | The inference service's token. Required with `INFER_URL`; set the same value on the server and on `alldayrec --infer` | `compute.py`, `infer_server.py` |
| `INFER_TIMEOUT` | `30` (`15` when `INFER_CIRCUIT_BREAKER` is on) | Seconds the inference service may take to answer a try (connecting: 2 s); defaults to `15` s when `INFER_CIRCUIT_BREAKER` is on and `INFER_TIMEOUT` is unset, otherwise `30` s | `compute.py` |
| `INFER_CIRCUIT_BREAKER` | `0` | Set `1` / `true` for non-blocking circuit-breaker mode on remote inference: after any failure or timeout (except bad-sample `400` / `413` / `422`), opens the breaker and raises `InferDegraded` during cooldown so ASR and summaries never stall | `compute.py` |
| `INFER_CIRCUIT_OPEN_S` | `60` | Cooldown seconds before the remote inference circuit breaker allows a single recovery probe | `compute.py` |
| `INFER_HOST`, `INFER_PORT` | `127.0.0.1`, `8771` | Where `alldayrec --infer` listens (`--port` sets only its port too; its own variables, so it never takes the server's `HOST` and `PORT` from a shared `.env`) | `infer_server.py` |
| `MUSIC_DETECT` | `1` | Show a musical note when music may be present. Setting this to 0 turns off the annotation. A speaker and music can coexist. Naming the speaker keeps the tag. Sample selection for voice learning has separate quality and permission checks. | `music.py` |
| `BG_GATE`, `BG_MUSIC_MIN` | `0`, `0.23` | Background-music gate: at 1, a sentence with music under its voice (the highest Music score of the `mn10_as` 10 s frames it overlaps reaching `BG_MUSIC_MIN`) teaches no voiceprint: it is not enrolled into a person's voiceprint, not counted into the conversation's voice (so renaming a label to 我 cannot learn it either; a conversation's voice made before the gate was on, or before its scores came in, is checked again with the scores there are then each time 我 learns from it or late audio is matched to it, and made again without such sentences: one made before the gate counts as not known and is always made again), and not used as a clip on the 哪个是你 (which one is you) or 这是你吗 / 这是 P 吗 (is this you / is this P) cards; a yes on 这是 P 吗 for a person already named, whose sentences all have it, is answered with `learned: 0` and `reason: background_music`. It is still transcribed and labelled as usual, with no music note (unlike `MUSIC_DETECT`). It takes effect only for a tenant with environmental sound on (`"sound": true`) and `mn10_as` in `SOUND_MODEL`; a sentence with no recorder (no `source`) is matched against the scores of every recorder of the tenant; otherwise, or where that stretch has no scores yet, it behaves as when off and only counts `lr_bg_gate_unscored_total`; sentences it holds back count in `lr_bg_gate_skipped_total`. Both are by `use`, where the sentence was asked about (`enroll`: a person's voiceprint, `voices`: a conversation's voice, `cached`: one checked again, `late`, `clip`, `check`), and one sentence can be counted in several. 0.23 is tentative, from 74 sample windows with no music in them (about 5 % false alarms): too few, to be checked again on new data. What turning it on costs: [Optional: environmental sound](#optional-environmental-sound) | `sounds.py` |
| `VAD_GAIN_MAX_DB` | `16` | The most dB the VAD's features are raised (this affects only speech detection, not the audio sent to the engine or played back); worked out after the device's calibration offset ([Levels and gains](../explanation/architecture.md#levels-and-gains)); 0 turns it off | `infer.py` |
| `ASR_GAIN_MAX_DB` | `16` | The most dB the audio sent to the engine is raised, after the device's calibration offset; 0 sends it as is | `squeeze.py` |
| `DEHUM` | `1` | Removes the recorder's 10 ms periodic hum when its audio is read; 0 turns it off | `audio.py` |
| `PLAY_GAIN_DB` | `12` | How many dB louder our recorders' audio (devices named `LR-…`) plays on the web and when listening in, held under −1 dBFS (no clipping); phones, beans and imports play as they came. Playback only: storage, transcription and voiceprints are unchanged; 0 turns it off. Not for audio under a calibration offset (`device_gain`, from its `since_ms` on): that plays at the offset alone. Once every recorder has an offset, this can go | `audio.py` |
| `SPEAKER_LINK`, `SPEAKER_SUGGEST`, `MERGE_SUGGEST` | `0.5`, `0.6`, `0.45` | Voiceprint similarity thresholds of the 人物 (People) page: join an anonymous group, suggest a name, suggest merging two labels in the same conversation | `people.py`, `routes_speakers.py` |
| `DIAR_ENGINE` | `legacy` | Set `nemotron` to assign speakers by word in final transcripts, including late uploads. The server runs the [FP32 model](./models.md) locally even with `INFER_URL`. First use downloads about 399 MB at startup. A failed checksum stops startup. Low-confidence pieces get a second pass with pyannote. Distinct tracks keep separate labels when the conversation closes. Drafts, sentences without word times and pieces where inference fails use the existing pipeline. Restart with `legacy` to disable. Existing transcripts are unchanged. | `nemotron.py` |
| `PERSON_EVIDENCE_TENANTS` | empty | Comma-separated tenant IDs for speaker evidence and recent speech. Empty disables both. | `people.py` |
| `DIAR_TENANTS` | empty | Comma-separated tenant IDs for `nemotron`. Empty enables the selected engine for all tenants. When `nemotron` is on, startup logs list the enabled tenants. Unknown IDs trigger a warning. | `core.py` |
| `SPLIT_TURNS` | `1` | When the engine joins two people's words into one sentence (a quick back-and-forth), pyannote segmentation-3.0 first hears where the speaker changes in it; it is cut at the nearest word gap, a cut stays only where the voiceprints of the ≤3 s before and after it differ, and each part gets its own speaker. Only sentences with word times (the `qwen` engine); 0 turns it off and cuts by `SPLIT_COS` alone | `transcript.py` |
| `SPLIT_COS` | `0.35` | With `SPLIT_TURNS=0`, 1.5 s voiceprints every 0.5 s are taken over it; where the windows in the 3 s before and the 3 s after a point are less alike than this, it is cut at the nearest word and each part gets its own speaker. Only sentences of 3 s or more with word times (the `qwen` engine); 0 turns it off | `transcript.py` |
| `DIAR_TH`, `DIAR_JOIN`, `DIAR_GUARD`, `PEOPLE_MIN` | `0.5`, `0.35`, `0.6`, `0.7` | Thresholds for telling speakers apart within a conversation | `diarist.py` |
| `SELFVOICE_POP_P` | `0.95` | The probability the top candidate needs before the 「哪个是你？」 (Which one is you?) card pops up by itself | `selfvoice.py` |
| `LOOP_STALL_MS` | `100` | When the event loop is held up longer than this many milliseconds, the log gets one line with how long and in which function (at most a line a second, the ones in between counted), and the `perf_stalls` table a row; it also measures the loop's lag and the thread pools' use each minute. About 0.6% of a core; `0` turns it off | `monitor.py` |
