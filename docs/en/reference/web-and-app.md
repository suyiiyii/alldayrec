---
type: reference
---

# Web pages and app settings

The web pages come in Chinese and English: pick one under **语言 · Language** on the 「我的」 (Me) page (in the app, under Me › Settings › Summaries and AI › Web and AI summary language). The choice is kept in that browser, and it also switches the language the LLM writes in (summaries, recaps, "ask AI" answers and more) to match; see `lang` in [Configuration](./configuration.md). A browser that hasn't picked one uses the server's language setting. The web pages and the app both follow the system's dark mode.

## Web pages

The server serves the web pages (`web/` builds into `server/alldayrec/static/dist`). The table lists the pages in `web/src/router.ts` on the main branch; v0.3.0 and later have all of them. v0.1.0 doesn't have 「我的」 (Me), 「待办」 (To-dos) or `/live` yet, and there `/` is the live captions page. Four tabs sit at the top of the pages (at the bottom on a phone): **时间线** (Timeline), **实时** (Live), **人物** (People) and **我的** (Me).

| Address | Page | Content |
|---|---|---|
| `/` (also `/conversations`) | 时间线 (Timeline) | Every conversation by day, newest first; with L2 `Episode` enabled, interrupted/resumed same-session segments fold into a single card. On today with no filter, the conversation going on (tap **全屏** (Full screen) to go to `/live`) and the due to-dos sit at the top; each past day opens with its recap and lightweight index, and short conversations without a summary fold into one line. At the top: a day picker, **日历** (Calendar), FTS5 full-text search box, **问 AI** (Ask AI; a round button at the bottom right on a phone) and tags An overnight conversation is counted on its start day. The next day links to the same record. |
| `/live` | 实时 (Live) | The live captions and analysis of the conversation going on; you can also pick a day to read its transcript |
| `/todos` | 待办 (To-dos) | Review dated commitments from recordings. The outcome may be unknown. Tap the text to find the original quote, the check to mark completion, or **⋯** to dismiss a reminder or flag an error. **Dismiss all** applies to the earlier group only. Restore a reminder from **Dismissed reminders** or use **Undo** right after dismissing. |
| `/c/<id>` | 对话 (Conversation) | One conversation's summary, to-dos (with expandable folded section and one-tap restore when Todo Gate is on), and transcript; tap a line to play from there, copy or export TXT / SRT, or export m4a / WAV audio |
| `/episode/<id>` | Episode (L2) | Unified detail view for interrupted/resumed same-session L1 segments: unified summary, continuation flow with clickable interruption dividers, deduplicated to-dos and decisions, stitched playback, and one-tap lossless unmerge |
| `/calendar` | 日历 (Calendar) | How many conversations each day has |
| `/speakers` | 人物 (People) | Find people by name, review conversations and to-dos, or organize voices |
| `/me` | 我的 (Me) | At the top, this server's address and whether it is connected; three groups follow. The app has the account, to-dos, imports and settings on pages of its own: its Starred and memory and its Other devices and logs open only that part of this page. **设备与采集** (Devices and capture): every device that has recorded, with its battery (the Anker Soundcore Work also shows the charging case battery level), free card space and lag (devices with no audio for over 7 days, none at all, or archived fold under 「其他设备」 (Other devices)), and links to connecting a phone and web recording (only in a browser). **记录与记忆** (Records and memory): 「收藏」 (Starred) and 「账户内的问题记录」 (Reports saved in this account) (tap to unfold; each sentence opens its conversation's transcript, or the live page at its time while the conversation goes on), memory, to-dos, imports and terms. **设置** (Settings): audio retention, clearing voiceprints, connecting AI, the page language, progress (under Advanced) and the version |
| `/progress` | 处理进度 (Progress) | How far along transcription and summaries are, AI calls and the system log |
| `/device/<name>` | 设备日志 (Device log) | One device's events and status history |
| `/connect` | 连接手机 (Connect a phone) | The Android app download, the QR code to sign in by scanning (with the app: fills in the address and token; with the phone camera: opens the web UI signed in), and the settings for connecting AI (MCP) |
| `/record` | 网页录音 (Web recording) | Records with the browser's microphone or a Bluetooth recorder when you have no app |
| `/import` | 导入录音 (Import recordings) | Uploads the audio files you pick onto the timeline and lists past imports. See [How to import recordings you already have](../how-to/import-recordings.md) |
| `/terms` | 热词和术语 (Terms) | Add, change and remove terms; the names added for you are listed below them. See [How to add terms](../how-to/add-terms.md) |

### People and profiles

In **People**, search for a name and select it. Wide screens show the list and the person's details side by side. On a phone, tap **Back to people** to return to your search results. Both `/speakers?person=<name>` and older `/p/<name>` links select the person here.

- **Overview** shows the profile and recent speech or conversations. Choose **Generate profile** the first time or **Update profile** to refresh it. Expand **Details and sources** and select a timestamp to read the transcript. Browsing people does not generate a profile.
- **Chats** lets you filter by date or search titles, summaries and key points. Select a title to open the full conversation.
- **To-dos** separates your promises to this person from their to-dos. Select the source to see what was said.
- **Voice** lets you play clips and manage other names. Use **Review sources** to remove a misattributed conversation or **Rename or split voices** to edit the group. Voice samples may cover only some of the conversations.

To identify an unfamiliar voice, choose **Organize voices** in the list and expand **Voice options**. Listen to the clips, then choose **Name** or **This is me**. You can also review your own voice here. Selecting a named person with similar voices opens their **Voice** tab. Listen to each group before deciding whether to merge it.

### Speaker evidence

Set `PERSON_EVIDENCE_TENANTS` to a comma-separated list of tenant IDs on the server. Leave it empty to disable both features.

- If several contacts share the same name, compare each suggestion with their role, previous assignments and available voice evidence. No candidate is preselected. Select the person, check the scope and confirm, or leave it undecided. The system rechecks both excerpts before applying a change.

- In **Organize voices**, expand **Name suggestions** to review one pair of voices from different days at a time. Someone else may have said the **Name clue**, so check the two **Candidate** lines. Play each line, expand **Context** or open the **Transcript**. Choose **Same person**, check the line count and tap **Confirm rename**. All lines carrying those two labels in their respective conversations at submission will be assigned to that name. The system will try to learn the voiceprint. You can undo the change from the notification. **Later** skips the pair for this visit. **Dismiss pair** remembers your decision.
- In **Overview**, pick a date under **Recent speech** to see up to five conversations through that date. Each entry shows the last line attributed to the speaker, excluding marked music and media. Play the line or expand **Context**. The **Transcript** remains available even when individual clips are unavailable. Labels may be wrong. Hearing a voice does not establish that you met in person.

### Web recording (`/record`)

- Source: **本机麦克风** (This device's microphone), or **蓝牙录音硬件** (Bluetooth recorder; the browser must support Web Bluetooth).
- The page cuts the microphone audio into a piece every 20 seconds and uploads it as WebM/Opus to `/api/chunks`; tapping **停止** (Stop) calls `/api/chunks/end`.
- The device name defaults to `web-recorder-<8 random characters>`, and you can change it; a Bluetooth recorder's audio is uploaded under the recorder's own name.
- Uncheck **上传** (Upload) to record on the page only, without uploading.

## App

Of the app's four bottom tabs, **时间线** (Timeline), **实时** (Live) and **人物** (People) show the server's web pages (`/`, `/live`, `/speakers`); **我的** (Me) is the app's own page:

| Entry | Content |
|---|---|
| Account card | The account or server you are signed in to. It opens the **账号** (Account) page: change the server address and token, scan a QR code, sign out; a build with managed sign-in also switches the connection and deletes the account here |
| 录音设备 (Recorder) | Find other nearby recorders (which ones are nearby, how strong their signal is) and Other devices and logs (every device's status on the web page, where the server supports it). The bound Bluetooth recorder: battery (the Anker Soundcore Work also shows the charging case battery level), card, custom alias, Ring this recorder (LED flash / buzzer ring), pause, live listening, offline recording sync, firmware update (with 20% low-battery guard and live progress in iOS Live Activity / Dynamic Island), Remove this recorder (the Anker Soundcore Work has no pause, live listening or firmware update; on the phone (iPhone and Android alike) it has Wi‑Fi fast transfer instead: while it does not record, its hotspot fetches the audio not sent yet, fast) |
| 上传与处理 (Upload and processing) | The phone's upload queue, and how far the server has processed this device's audio |
| 待办 (To-dos) | The web page `/todos` |
| 收藏与记忆 (Starred and memory) | Starred sentences, memory and reports from the web page `/me`; an older server opens all its records |
| 导入录音 (Import recordings) | The web page `/import` |
| 设置 (Settings) | See below |

### Switching accounts with pending audio

If you record offline on account A and switch to B, B can upload only its own recordings. The phone keeps A’s queue for when you reconnect as A. A temporary network outage preserves the queue. Signing out stops recording for that account, and signing out, switching accounts, or changing servers immediately clears the previous account’s conversation content from notifications and the lock screen.

- Self-hosted queues use the server address and static credential. Changing either selects a separate queue. Finish pending uploads before rotating a credential.
- With account sign-in, the app handles web renewal and uses a separate credential for background uploads. If this credential cannot be obtained, the phone can reuse one it already holds only for the same server and account.
- Files from older versions stay in their original locations. The app never assigns unverified files to the next account. Signing out keeps copies already saved or exported on the phone.

### App settings

| Setting | Description |
|---|---|
| 在手机上保留录音副本 (Keep copies on this phone) | Only controls extra copies of uploaded recordings on this phone. It does not affect recordings saved on your server. Keep copies for 3 days after server confirmation by default, or choose Off, 30 days or Forever. Choose a folder (including iCloud Drive) to keep copies only there indefinitely. Failed exports stay in the app for retry. Default locations follow. On iOS, look under Files › On My iPhone › AllDayRec › recordings in the account folder. On Android, look in the account’s `recordings` folder under `Android/data/com.suyiiyii.alldayrec/files/accounts/`. Existing copies stay in their original recordings folder. |
| 网页与 AI 摘要语言 (Web and AI summary language) | The language of the web pages and of what the LLM writes, the same setting as **Language** on the web Me page |
| 通知与锁屏显示 (Notifications and lock screen) | Read-only note: ongoing conversations and live AI summaries appear silently in notifications and on the lock screen by default; hiding sensitive content on the lock screen follows the system notification privacy setting. Starting the first iOS Live Activity for a conversation that begins after screen lock requires a registered APNs `PushDispatcher` (push-to-start); self-hosted setups without APNs start a new card when returning to the foreground and continue updating an already-active card silently in the background |
| 热词和术语, 接入 AI (Terms, Connect AI) | The web pages `/terms` and `/connect` |
| 原音留存, 清除声纹库 (Original audio retention, Clear voiceprints) | Where the server supports them. Separate from Keep copies on this phone, which is only about the phone's own copies |
| 检查更新 (Check for updates) | A build installed from an app store gets a button to its store page; an Android build installed from an APK asks the server for a newer one |
| 隐私政策, 版本与开源许可 (Privacy policy, Version and licenses) | The privacy policy opens in the browser |
| 高级 › 处理进度 (Advanced › Progress) | The web page `/progress` |
| 高级 › 手机录音参数 › 设备名 (Advanced › Phone recording details › Device name) | Read-only, taken from the phone name in the system settings; a Bluetooth recorder's audio is uploaded under the recorder's own name |
| 高级 › 手机录音参数 › 录音分段时长 (Advanced › Phone recording details › Recording segment length) | Read-only: seconds of audio per piece in the foreground and in the background (and with the screen off on Android), set by the server's `SLICE_*` variables |

A switch takes effect at once; one that cannot be saved goes back and says so. When you build your own iOS store version, name its App Store page with `--dart-define=LR_IOS_STORE_URL=https://apps.apple.com/app/id<your app ID>`; without it there is no button.

### Capture gain and what is reported

The standard: the wearer's normal speech at −26 dBov (ITU-T P.56). It takes two steps: a gain at capture on the device (as high as it goes without clipping), then a per-device calibration offset the server multiplies in after decoding. The app only reports its capture gain; it never sets the server's offset.

| Source | Capture gain | Reported |
|---|---|---|
| iPhone microphone | **+6 dB** in float before the encoder; a sample still under 0.9 of full scale after the gain is exactly the input times the gain, past 0.9 a tanh soft limiter keeps it at most full scale. The AVAudioSession runs in `.measurement` mode (no voice processing by the system) | Each piece is named with the gain it was recorded with (`<start>_g6_<n>.ogg`) and uploaded with it as `capture_gain_db=6`; pieces recorded by an app before this one go up without the field. A `capture` event in the device log records `capture_gain_db`, `session_mode`, `input_gain`, `input_gain_settable` |
| Android microphone | **0 dB**, source `MIC` | Each uploaded piece carries `capture_gain_db=0`; a `capture` event in the device log records `capture_gain_db`, `audio_source` |
| Bluetooth recorder | The recorder's own PDM gain (firmware); the app adds none | Read from byte 53 of its TIME status as `mic_gain_db = int8 / 2` (dB, 0 = 0x28) and sent with its status (`/api/device-status`); older firmware has a 53-byte TIME, and the value is null |

The app writes a `capture` event only when one of its values differs from the last one it logged (kept across recordings and app launches). For the gains themselves, the server's gain history adds a row only when a value changes. A change of capture gain needs a new calibration of the offset.
