---
type: reference
---

# HTTP API

<!-- 由 docs/gen-api.py 从服务端的 OpenAPI 生成，不要手改。 -->

这一页由 [`docs/gen-api.py`](https://github.com/suyiiyii/alldayrec/blob/main/docs/gen-api.py) 从服务端的 OpenAPI 生成。
说明是各个接口函数文档字符串的第一句（英文）。

## 认证

- 除了 `GET /api/health`、显式启用的直连配对入口（`POST /api/pair/request`、`GET /api/pair/status/{request_id}`、`POST /api/pair/verify`）（以及自定义 `AuthProvider` / `VoiceprintPolicyProvider` 显式声明的公开路径），每个请求都要带一个租户的 token：请求头 `Authorization: Bearer <token>`，或者 cookie `token`；集成方也可通过 `auth.install_provider()` 注入自定义鉴权与最小权限 scope 检查（未授权返回 403 / WebSocket 4403）。
- 任何一个 GET 页面带上 `?token=<token>` 打开一次，服务器会设置一年有效的 cookie，再 303 跳转到去掉 token 的地址。
- 没有有效 token：HTTP 返回 401，WebSocket 以 4401 关闭。
- `tenants.json` 里只有一个租户、且它的 token 为空时，不做认证。
- 写固件的接口（`POST /api/firmware`、`PATCH /api/firmware/{model}/{version}`）另外要 `X-Firmware-Token: <FIRMWARE_TOKEN>`。

- `POST /api/recorder-ownership/certificate` 要求有 `use` 权限的 Bearer 凭据，不能只用 cookie。JSON 仅含 `phone_pub`（32 字节原始 Ed25519 公钥，无填充 Base64url），响应的 `cert` 为同编码的 177 字节离线证书。

## 时刻和本地日期

- REST 请求带 `X-Time-Format: utc` 或查询参数 `time=utc`，网页推送连接用 `/ws?time=utc`。时刻返回 RFC 3339 UTC 字符串（后缀 `Z`）。未协商时沿用服务器当地时间。Unix 数值、时长、纯日期和 ID 保持原样。
- `/api/sentences`、`/api/conversations`、`/api/sounds/day` 和 `/api/recap` 优先使用 `from`（含）和 `to`（不含）。分别取设备日历当天和次日的零点，转换成带偏移的时刻。不要固定加 24 小时。对话按开始时刻归属，回顾只复用覆盖区间相同的缓存。
- 按日查询也可传 `date=YYYY-MM-DD`。上述接口、`/api/days`、`/api/calendar`、`/api/search`、`/api/ask` 和 `/mcp` 支持查询参数 `tz`（如 `Asia/Shanghai`），可回退到 `tz_offset_min`（东为正，如 `480`）。不提供时沿用账号时区，未设置的账号使用服务器日历。查看时区不会修改账号设置。固定偏移无法表达夏令时变化。
- 按时间翻页时原样回传末条的 `start` 和 `id` 作为 `before` 和 `before_id`。声音搜索提前暂停时改用响应头 `X-Searched-To` 和 `X-Searched-Id`。

## 不在下表里的

- 请求体是原始字节、不在 OpenAPI 里的：`POST /api/chunks` 的请求体是一个完整的音频文件，`POST /api/firmware` 的请求体是一个固件包。
- 返回的内容：表里只有请求。上传录音时用到的两个：`POST /api/chunks` 返回 `{"seconds": 这块的秒数, "slice": {…}}`，`GET /api/client-config` 返回 `{"slice": {…}, "client_perf": <布尔值>, "web_views": [<`/me?view=` 认得的视图>]}`。`slice` 是 App 现在每块音频该切的秒数（`foreground`、`background`、`screenOff`）；实时页 `/live` 开着时，`background` 和 `screenOff` 不超过 `SLICE_WATCHED_S`（见[配置](./configuration.md)）。
- `GET /ws`：WebSocket，服务器向网页推送这个租户的更新。
- `GET /api/ask/voice/ws`：WebSocket，说出的问题边说边识别。网页发二进制消息（16 kHz 单声道 int16 PCM，小端，约每 0.1 秒一块），松手时发 `{"type": "end"}`（可带 `diag`：麦克风的采样率、帧数、电平等，只进服务器日志，不含声音），要取消就直接关掉连接（关闭原因写进日志和调用记录）；服务器推回 `{"type": "partial", "text"}`（到目前为止听到的字），最后一条 `{"type": "final", "text"}`（没听到字时为空）或 `{"type": "error", "error"}`，然后关闭。最多 60 秒音频。
- 网页本身的路由（`/`、`/live`、`/conversations` 等）和 `/assets/*`，见[网页与 App](./web-and-app.md)。

## 接口

参数写法：`名字?` 表示可选；括号里是位置（query、path）和类型。

### `/api/firmware`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | One DFU (.zip) or MCUboot SMP (.zip/.bin) firmware package as the body; a version is published once per channel. | `model` (query, string)<br>`version` (query, string)<br>`commit` (query, string)<br>`built` (query, string)<br>`notes` (query, string)<br>`transport?` (query, string) |
| `GET` | A model's packages, newest first: the app's firmware page lists them with their notes. | `model` (query, string)<br>`transport?` (query, string) |

### `/api/firmware/{model}/{version}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `PATCH` | New notes for a published version (lr_release.py --version); the package stays as it is. | `model` (path, string)<br>`version` (path, string)<br>`notes` (query, string)<br>`transport?` (query, string) |

### `/api/firmware/latest`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | The newest package of a model (what the app compares with its recorder's revision), or 404. | `model` (query, string)<br>`transport?` (query, string) |

### `/api/firmware/{model}/{version}.zip`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Download a legacy DFU firmware zip package. | `model` (path, string)<br>`version` (path, string) |

### `/api/firmware/{model}/mcumgr_smp/{version}.{ext}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Download an MCUboot SMP firmware package (.zip or signed .bin). | `model` (path, string)<br>`version` (path, string)<br>`ext` (path, string) |

### `/api/addresses`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | （无说明） | — |

### `/app.apk`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | The Android client, for installing from the phone's browser. | — |

### `/api/app/latest`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Offer /app.apk only to its Android package. | `package?` (query, string) |

### `/api/late-backfill`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Inspect historical missed speech, or enqueue it. | `days?` (query, integer)<br>`dry_run?` (query, boolean)<br>`include_failed?` (query, boolean) |

### `/api/late-requeue`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Failed late spans (of one device when given; the progress page's Retry) waiting again with three new tries. | `device?` (query, string) |

### `/api/chunks`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | One self-contained audio file (the apps' Opus or AAC pieces), `start` its device time in unix ms, `n` the 16 kHz samples the client wrote into it (the iPhone's AAC: the decoder adds some at both ends). | `device` (query, string)<br>`start` (query, integer)<br>`n?` (query, integer)<br>`hold?` (query, integer)<br>`capture_gain_db?` (query, number)<br>`glance?` (query, boolean) |

### `/api/chunks/end`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | The recorder stopped at device time t (unix ms): the open conversation closes once its audio is processed. | `device` (query, string)<br>`t` (query, integer) |

### `/api/hold/release`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | No older audio of the recorder is coming from the phone: it no longer has the recorder (unbound, or another bound in its place), or its backlog is all up and no upload follows to let go (a recorder that stopped). | `device` (query, string) |

### `/api/devices`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Recorder identities and import batch source references for this tenant. | — |

### `/api/devices/{device_id}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `PATCH` | Edit display metadata only. | `device_id` (path, string)<br>body: JSON DeviceEdit {`alias`, `archived`} |

### `/api/import-batches`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Reserve an independent `import-*` upload key with an optional existing or new historical source. | body: JSON ImportBatch {`batch`, `request_id`, `source_device_id`, `new_device_name`} |

### `/api/device-status`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | What a client read from a BLE recorder (battery, card, firmware, model): each one kept, the newest shown with the device's pipeline. | `device` (query, string)<br>body: JSON object |

### `/api/device-log`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | A batch of a device's events, from the phone that read them; one sent again replaces the one kept. | `device` (query, string)<br>body: JSON DeviceEvent[] {`src`, `seq`, `at`, `data`} |
| `GET` | A device's events, status reports and audio by the minute (audio.minutes) in [since, until). | `device` (query, string)<br>`since` (query, string)<br>`until?` (query, string) |

### `/api/coverage`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | What of a device's audio the server has in [since, until) (unix ms, at most 31 days): `spans`, its pieces merged into [from, to) (audio.coverage: pieces at most 9 ms apart are one span, so a hole of one 10 ms frame is a gap; silence a trim dropped is a gap, so a phone may send it again, harmless: the server goes by time and does not transcribe it twice), and `first_bind` (unix ms, db.first_bind). | `device` (query, string)<br>`since` (query, integer)<br>`until` (query, integer) |

### `/api/quality`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | A device's speech quality by day in [since, until] (YYYY-MM-DD, at most 31 days; quality.report): days with scores only, newest first. on: QUALITY=1; low, clip: the thresholds its shares go by (low is provisional). | `device` (query, string)<br>`since` (query, string)<br>`until` (query, string) |

### `/api/phone-spans`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | When a phone recording with its microphone heard nothing and why (a call, another app holding it), and when it played media aloud, in [since, until) across devices (db.phone_spans): the timeline and 进度 say why a stretch is silent instead of leaving it blank. | `since` (query, string)<br>`until` (query, string) |

### `/api/calls`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Calls, measured operations and provider submissions since the requested boundary. | `since` (query, string) |

### `/api/perf`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | A day's (YYYY-MM-DD) performance rows in this tenant's store, oldest first (perf.day): {stalls, samples, requests, pieces, client}; the event loop's stalls and the process's minutes are in the first tenant's only. | `day` (query, string) |

### `/api/perf/client`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Ingest a sanitized batch of frontend and WebView profiling events when this tenant has client_perf enabled. | — |
| `GET` | A day's (YYYY-MM-DD) sanitized client profiling summary and events in this tenant's store. | `day` (query, string)<br>`kind?` (query, string)<br>`limit?` (query, integer) |

### `/api/upgrades`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | A device's firmware updates begun since `since`, oldest first: what its app logged joined with the recorder's DFU and BOOT records (db.upgrades). | `device` (query, string)<br>`since` (query, string) |

### `/api/client-config`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | What the apps ask on start and while recording: piece lengths per app state (the server changes them without a new build; short pieces in front make drafts quick, long ones in the background save requests), whether opt-in client profiling (client_perf) is enabled for this tenant, and the views of /me this server's pages know (web_views). | — |

### `/api/app-setup`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | For the web page's QR: the token to hand the app (its tenant's, the one the page sent), so it doesn't need typing in by hand. | — |

### `/api/events`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | （无说明） | — |

### `/api/live`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Each device's live analysis of its open conversation. | — |

### `/api/live/{device}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | 立即总结 (the live page's button): the device's live analysis now; 409 with why not. | `device` (path, string) |

### `/api/health`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | No token and no tenant (Tenants lets it through): for reverse proxies and docker-compose.yml's healthcheck. | — |

### `/api/status`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | （无说明） | — |

### `/api/lang`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | What the models write this tenant's summaries, recaps and answers in (tenant.py): {"lang": "zh"} or "en". | — |
| `PUT` | The language from the next model call on; existing summaries keep theirs (重新生成 rewrites one). | body: JSON object |

### `/api/audio-retention`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Tenant's original audio retention policy: null/'forever' (default) or an allowed day count. | — |
| `PUT` | Update tenant's original audio retention policy: null/'forever' (default) or an allowed day count. | body: JSON object |

### `/api/timezone`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Return this account's time zone and the instance zone used to interpret offset-free timestamps. | — |
| `PUT` | Set this account's IANA time zone. | body: JSON object |

### `/api/sentences`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Final and draft rows starting in the requested half-open day or interval. | `date?` (query, string)<br>`from?` (query, string)<br>`to?` (query, string) |

### `/api/conversations`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Open and closed conversations by start in the requested day or interval. | `date?` (query, string)<br>`from?` (query, string)<br>`to?` (query, string) |

### `/api/days`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Days that have sentences, newest first. | — |

### `/api/calendar`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Per day with sentences: closed conversations, their speech minutes and the sentence count, for the day picker and the calendar page. | — |

### `/api/search`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | db.search; `before` is the start of the last one already shown. | `q?` (query, string)<br>`tag?` (query, string)<br>`who?` (query, string)<br>`after?` (query, string)<br>`before?` (query, string)<br>`limit?` (query, integer)<br>`sound?` (query, string)<br>`sort?` (query, string)<br>`exact?` (query, integer)<br>`sources?` (query, boolean)<br>`before_id?` (query, string) |

### `/api/transcript/window`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Context window around a hit sentence or timestamp on a single device (db.context_window). | `conv_id?` (query, string)<br>`at?` (query, string)<br>`device?` (query, string)<br>`rowid?` (query, integer)<br>`sentence_id?` (query, string)<br>`before_n?` (query, integer)<br>`after_n?` (query, integer)<br>`around_s?` (query, number) |

### `/api/sounds/day`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Sound event runs per device in the requested day or interval. | `date?` (query, string)<br>`from?` (query, string)<br>`to?` (query, string) |

### `/api/sounds/wrong`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Every 不对 on a sound event, oldest first (the export for the gold labels). | — |
| `POST` | 不对 on a sound event: {device, start_ms, end_ms, event, conv?} kept with its model (sound_events.wrong): {id}. | body: JSON object |

### `/api/sounds/wrong/{wrong_id}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `DELETE` | Take a 不对 back (撤销): its row deleted. | `wrong_id` (path, integer) |

### `/api/ask`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | A question about my own past answered from this app's data (ask.py), in 10-30 s: {answer, sources, calls, usage}. | body: JSON object |

### `/api/ask/live/{device}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | A question said to the device (its button held, then let go) between `start` and `end`, unix ms on the clock of its /api/chunks pieces: {id} at once; its words are taken from the device's live transcript, the answer streamed on /ws as type `ask` (ask.live). | `device` (path, string)<br>body: JSON object |

### `/api/ask/voice`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Deprecated: the page streams its PCM on the WebSocket /api/ask/voice/ws since 2026-11; kept for pages cached before. | — |

### `/mcp`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | No server-sent stream and no sessions to end (2026-07-28). | — |
| `POST` | Remote MCP, authenticated by a tenant bearer or an MCP-only connection link: stateless, JSON only. | — |
| `DELETE` | No server-sent stream and no sessions to end (2026-07-28). | — |

### `/api/mcp-links`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | List this tenant's AI connection links: metadata only, never the secret or its hash. | — |
| `POST` | Create a revocable MCP-only credential from JSON {label, can_write?} (can_write: it may mark todos; read only by default): returns its path once (201). | — |

### `/api/mcp-links/{link_id}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `DELETE` | Disable this tenant's link: 204 when calls finish, 202 {pending: true} after 2 s; unknown ids return 404. | `link_id` (path, string) |

### `/api/recap`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | A day's recap, the newest one when no day is given; null when there is none. | `date?` (query, string)<br>`from?` (query, string)<br>`to?` (query, string) |

### `/api/todos/due`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | My dated reminders due today or earlier, excluding dismissed, folded and closed items. | — |

### `/api/todos/auto`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Recent automatic decisions. | `days?` (query, integer)<br>`dismissed?` (query, boolean) |

### `/api/todos/{todo_id}/auto`

| 方法 | 说明 | 参数 |
|---|---|---|
| `DELETE` | The undo of a todo's automatic marks (its group's): open again, not closed again on the same sentence. | `todo_id` (path, string) |

### `/api/todos/{todo_id}/mark`

| 方法 | 说明 | 参数 |
|---|---|---|
| `PUT` | Set done, wrong or dismiss. | `todo_id` (path, string)<br>body: JSON object |
| `DELETE` | Clear one user action. | `todo_id` (path, string)<br>`if_mark?` (query, string) |

### `/api/todos/marks`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Apply done, wrong, dismiss or null to ids atomically. | body: JSON object |

### `/api/todos/{todo_id}/restore`

| 方法 | 说明 | 参数 |
|---|---|---|
| `PUT` | Restore a todo folded by todo_gate back into the main lists (tenant "todo_gate": "on"). | `todo_id` (path, string) |
| `DELETE` | Undo a restore on a todo folded by todo_gate, returning it to the folded list (tenant "todo_gate": "on"). | `todo_id` (path, string) |

### `/api/recap/{date}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Write a day's recap again (15-20 s), e.g. after its summaries were redone. | `date` (path, string) |

### `/api/tags`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | （无说明） | — |

### `/api/terms`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | The 热词和术语 the owner keeps (terms, the latest set first) and the names of the people bank that go with them (names, the most recently in a conversation first): the hotwords the ASR engines and the prompts get (db.hotwords). | — |
| `POST` | A term added (term), changed (old to term) or dropped (old alone). | body: JSON object |

### `/api/terms/local`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Disable (ignored: true) or restore (ignored: false) local search variants for one word. | body: JSON object |

### `/api/episode/{ep_id}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | One L2 episode with its unified summary, deduplicated todos, cut markers, member list and stitched transcript. | `ep_id` (path, string) |

### `/api/episode/{ep_id}/unmerge`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Idempotent, lossless rollback of an L2 episode back to its original independent L1 conversations. | `ep_id` (path, string) |

### `/api/conversation/{conv_id}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | （无说明） | `conv_id` (path, string) |

### `/api/conversation/{conv_id}/live`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | 改回现场 (tenant "media_view"): the rows from..to (two rows' starts) of kind media or broadcast were said in the room: out of the summary's spans, and out of a redo's (summary.keep_live); the mark keeps the kind, for its undo. | `conv_id` (path, string)<br>body: JSON object |
| `DELETE` | 恢复为外放 (tenant "media_view"): the mark from..to taken back, its rows of its kind again (summary.unmark_live). | `conv_id` (path, string)<br>body: JSON object |

### `/api/conversation/{conv_id}/feedback`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | A correction in the owner's words (wrongly greyed as media, a wrong speaker, a bad summary); collected and read back in batches to fix the prompt, never acted on one by one. | `conv_id` (path, string)<br>body: JSON object |

### `/api/feedback`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Every correction, newest first, with the conversation's time and title for the read-back. | — |

### `/api/split`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Split the long conversations started since a day that are not checked yet, one at a time (the backfill script split.py). | `since` (query, string)<br>`apply?` (query, boolean) |

### `/api/split/recheck`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Ask again for the conversations split since a day and merge back the parts whose cut no longer stands (split.py --recheck); apply asks the model anew, so the cuts it undoes can differ from a dry run's, but it only ever undoes cuts, never adds one. | `since` (query, string)<br>`apply?` (query, boolean) |

### `/api/conversation/{conv_id}/summarize`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Write a conversation's summary again with the current prompt (重新生成, the backfill script resummarize.py). | `conv_id` (path, string) |

### `/api/people`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Stable person ids, original label keys, editable names and current group roots. | — |
| `POST` | Create a separate identity even for a name already in use. | body: JSON PersonCreate {`display_name`, `nickname`, `role`} |

### `/api/people/{person_id}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Group members, distinct conversations and the latest 50 user decisions. | `person_id` (path, string) |
| `PATCH` | Update display name, nickname or role without changing transcript labels or generated profiles. | `person_id` (path, string)<br>body: JSON PersonEdit {`display_name`, `nickname`, `role`} |

### `/api/people/{person_id}/merge`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Group this root under `target_id` and return a reversible `feedback_id`. | `person_id` (path, string)<br>body: JSON Merge {`target_id`, `reason`} |

### `/api/people/{person_id}/split`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Undo an active merge in this group by feedback_id, restoring the original identities and their members. | `person_id` (path, string)<br>body: JSON Split {`feedback_id`} |

### `/api/memory`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Read by id (add origin for a legacy record with revision 0), conversation or episode, person, project, or kind. | `id?` (query, string)<br>`conversation?` (query, string)<br>`person?` (query, string)<br>`project?` (query, string)<br>`kind?` (query, string)<br>`origin?` (query, string)<br>`limit?` (query, integer)<br>`offset?` (query, integer) |
| `POST` | Create a decision, fact or project, or revise a record by id and revision. | body: JSON Edit {`id`, `revision`, `origin`, `kind`, `text`, `effective_at`, `person_id`, `sources`, `members`, `same`, `supersedes`} |

### `/api/names`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Names already in use, most conversations first: suggestions for a rename. | — |

### `/api/conversation/{conv_id}/rename`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | One label renamed; with a name the conversation has already, a merge; to 我, its voice learnt too (learn_me). | `conv_id` (path, string)<br>body: JSON object |

### `/api/speakers/undo`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Takes back a rename, merge or 拆开 by the undo id its answer gave: the rows, the participants, the voices, pins and name hints as they were, the summaries redone, what the renamed sentences taught the people bank (the ledger, bank.py) both ways, the centroid a 「这是我」 added to 我's voiceprint dropped. 409 when the id is unknown (taken back already, too old, the server restarted) or a conversation changed since. | body: JSON object |

### `/api/speakers/evidence`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Accept only the two voices actually reviewed, while the same evidence is still available. | body: JSON object |

### `/api/speakers`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | The speakers page's cards of people (named, or OTHERS_MIN_S of speech over OTHERS_MIN_CONVS conversations) and how many other voices there are; ?others=1 the cards of those. | `others?` (query, boolean) |

### `/api/speakers/{gid}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | （无说明） | `gid` (path, string) |

### `/api/speakers/{gid}/halves`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | The two-half test of a card (bank.halves): mixed, and its two halves when it sounds like two people. | `gid` (path, string) |

### `/api/speakers/name`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Every member voice of a group (or of one of its suggestions) takes the name, in all of its conversations; with voices (conv\|label), only those. | body: JSON object |

### `/api/speakers/detach`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | A voice that is not this speaker: a named one goes back to a fresh S&lt;n> of its conversation; either way it is kept apart from the group from now on. | body: JSON object |

### `/api/speakers/{gid}/split`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | 拆开: the voices of a card a request picks (chosen: a half from the two-half test) out of it into a card of their own, in one transaction, with an undo. | `gid` (path, string)<br>body: JSON object |

### `/api/conversation/{conv_id}/speakers`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | （无说明） | `conv_id` (path, string) |

### `/api/aliases`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | （无说明） | — |
| `POST` | Another way a person is called (A哥 for A): hints with it suggest the name. | body: JSON object |

### `/api/person/{name}/speech`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Last non-media turn per conversation, up to five through the given date (YYYY-MM-DD). | `name` (path, string)<br>`through?` (query, string) |

### `/api/person/{name}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Everything about one named speaker: their conversations newest first with what they said there, the open todos they own (merged as one, as /api/todos/due), and what I promised them. | `name` (path, string) |

### `/api/person/{name}/profile`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Made (or made again) now: one chat call, some seconds. | `name` (path, string) |

### `/api/voice-clip/{name}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | A history voice's sample: as stored, or, when its device has a non-zero offset anywhere in the clip (gain.py), decoded with it, each sample at its own time's, as WAV (X-Gain-Db: its first sample's). | `name` (path, string) |

### `/api/self`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | The card while it is up: candidates most likely first (none preselected), each with a tier instead of a %. | — |
| `POST` | The answer to the card: a candidate's index becomes 我's voiceprint (owner-redimnet2.npz), taken by every pipeline from its next conversation on: the conversations before keep their labels and summaries. "none" (都不是) and "later" (以后再说) put the card away until selfvoice.due brings it again. | body: JSON object |

### `/api/voice-check`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | The card while it is up: the voice (conversation, label, when), the name it is asked about, the clip to hear. | — |
| `POST` | yes: as a rename by hand (a, b: the label becomes 我 or the name; c: the name's sentences teach its samples); no: the voice kept apart from the name (c: back to a fresh S&lt;n> first), nothing learnt; later: the card away. | body: JSON object |

### `/api/voiceprint`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | A sentence's voiceprint (voice_tools.voiceprint; sentence: its id, or &lt;conversation id>@HH:MM:SS; from_s / to_s: a stretch of it, from the audio): the one kept (seg_emb) or one made from the audio and not kept. 404 while the tenant's voice_tools is off. | `sentence` (query, string)<br>`from_s?` (query, number)<br>`to_s?` (query, number) |

### `/api/voiceprint/compare`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | The cosine of a sentence's voiceprint (or a stretch's) and exactly one of: other (a sentence), person (a known name or 我), label (S1 of its conversation, or &lt;conversation id>@S1); each kept part's too (voice_tools.compare). | `sentence` (query, string)<br>`from_s?` (query, number)<br>`to_s?` (query, number)<br>`other?` (query, string)<br>`other_from_s?` (query, number)<br>`other_to_s?` (query, number)<br>`person?` (query, string)<br>`label?` (query, string) |

### `/api/voiceprint/nearest`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | A sentence's voiceprint (or a stretch's) against every known person, 我 and its conversation's labels, the closest n first (voice_tools.nearest). | `sentence` (query, string)<br>`from_s?` (query, number)<br>`to_s?` (query, number)<br>`n?` (query, integer) |

### `/api/voiceprints`

| 方法 | 说明 | 参数 |
|---|---|---|
| `DELETE` | Atomically clear all biometric voiceprint data (`voiceprint_vault`, `voices`, `apart`, `seg_emb`, `enrolled`, `people`, `people_samples`), `owner-redimnet2.npz`, and local `voices.clip` files while keeping `contacts`, conversations, summaries, todos, and text profiles intact. | — |

### `/api/voiceprints/state`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Current voiceprint learning state (`disabled \| geo_blocked \| collecting \| ready_to_confirm \| active`) and clip selector rate-limit metadata. | — |

### `/api/voiceprints/clips`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Clean single-speaker clips from closed conversations within the last 48 hours for confirmation cards. | `limit?` (query, integer) |

### `/api/voiceprints/clips/skip`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Record a voiceprint card skip so cooldown and daily cap automatically back off. | — |

### `/api/voiceprints/ignore`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Mark a recurring non-person voice (`not_a_person`, such as TV or podcasts) as `role=ignored` so it stops popping cards. | body: JSON object |

### `/api/audio`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | WAV of [start, end] (+0.2 s each side) cut from the uploaded pieces of `device` (any when not given) covering it; X-Gain-Db (with a device): the gain its first sample of audio has over the stored audio (audio.play_db); a later since_ms of the device's offset inside the WAV changes it from there on, which this one number does not say. | `start` (query, string)<br>`end` (query, string)<br>`device?` (query, string) |

### `/api/conversation/{conv_id}/audio`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Export a conversation's audio; silence fills partial gaps, HTTP 410 if unavailable or its source is unknown. | `conv_id` (path, string)<br>`fmt?` (query, string) |

### `/api/listen`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Listening in on a device (the live page polls it): its audio after `after` (unix ms, the X-After of the answer before; none: its newest piece) as WAV, X-Start the first piece's start (X-Gain-Db: its gain, as /api/audio's); 204 when there is nothing newer. | `device` (query, string)<br>`after?` (query, integer) |

### `/api/device-gain`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Each device's gain rows (gain.py: since_ms on, capture_db, offset_db, source, note) and the level they calibrate to (target_dbov); read-only, set with server/gain.sh. | — |

### `/api/stars`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | The starred sentences as they read now (a rename shows), the newest star first, with their conversation's start and title (none while it goes on). ponytail: a star whose row a replay re-cut (another start, another id) drops out of the list. | — |

### `/api/sentences/{sid}/star`

| 方法 | 说明 | 参数 |
|---|---|---|
| `PUT` | A final row of `device`, its conversation closed or still going on. | `sid` (path, string)<br>body: JSON object |
| `DELETE` | （无说明） | `sid` (path, string) |

### `/api/sentences/{sid}/report`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | 上报问题 on a row as the page showed it (a draft or the sentence being said too: the row is the client's), with the owner's note. | `sid` (path, string)<br>body: JSON object |

### `/api/reports`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Every 上报问题, the newest first: the note, the page, the row as it read then (row), the closed conversation that holds its start (none: it goes on, then going, or its words made none). | — |

### `/api/recognition-feedback`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Choose local storage or preview an optional text recipient's purpose, retention and one-use grant. | — |
| `POST` | Send the approved note and optional single sentence. | body: JSON object |

### `/api/sentences/{sid}/speaker`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | This sentence was said by `to`. | `sid` (path, string)<br>body: JSON object |

### `/api/pair/request`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Start a two-minute request from a directly connected phone. | body: JSON Phone {`device_name`, `platform`, `app_version`} |

### `/api/pair/status/{request_id}`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | Use X-Pair-Secret from the originating phone. | `request_id` (path, string) |

### `/api/pair/requests`

| 方法 | 说明 | 参数 |
|---|---|---|
| `GET` | List codes for authenticated comparison. | — |

### `/api/pair/requests/{request_id}/approve`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Approve as this account after comparing the phone's code. | `request_id` (path, string)<br>body: JSON object |

### `/api/pair/requests/{request_id}/reject`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Reject a request. | `request_id` (path, string) |

### `/api/pair/verify`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Prove identity for a fresh nonce without receiving a bearer token. | body: JSON object |

### `/api/recorder-ownership/certificate`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Issue a 100-year offline LR certificate for the authenticated tenant's phone. | — |

### `/api/recorder-ownership/query`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Query recorder ownership state on this instance without mutating state or issuing a lease. | — |

### `/api/recorder-ownership/claim`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Reserve a claim lease for an unowned recorder with matching trusted claim authorization. | — |

### `/api/recorder-ownership/share`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Atomically replace a recorder's same-tenant sharing scope when owned and idle. | — |

### `/api/recorder-ownership/lease`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Reserve a 300-second exclusive connect, repair, or board_clear lease. | — |

### `/api/recorder-ownership/renew`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Issue a replacement 300-second renew lease for an active committed usage session. | — |

### `/api/recorder-ownership/release`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Reserve a release lease after trusted media cleanup verification and idle checks. | — |

### `/api/recorder-ownership/grant`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Verify managed LR HELLO + CHALLENGE and sign a single-use §9 GRANT with board_key. | — |

### `/api/recorder-ownership/commit`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Commit, cancel, or freeze as uncertain a previously permitted ownership lease. | — |

### `/api/recorder-ownership/result`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Inspect the current status and view of a prior lease request without transferring the lease. | — |

### `/api/recorder-ownership/close`

| 方法 | 说明 | 参数 |
|---|---|---|
| `POST` | Release an active usage lease cleanly while preserving pairing and ownership. | — |
