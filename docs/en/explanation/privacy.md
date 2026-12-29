---
type: explanation
description: "What stays on your server (audio, database, voiceprints), what goes to the ASR, LLM and AI-agent vendors you pick, and how to keep it all local."
---

# Privacy: where your data goes

AllDayRec starts from one idea: a whole day of audio is very private data and belongs on your own machine. But AllDayRec is not fully offline: audio and text go to the services you choose. This page sets out what stays local and what goes to whom. For the iOS and Android apps themselves (including zero telemetry in open-source builds and optional anonymous crash and diagnostic reports in store builds), see the [App privacy policy](../reference/app-privacy.md).

## What stays on your server

- New recordings are archived by device and hour. Audio is kept forever by default. In Me, choose 90, 30 or 0 days for automatic removal. Text, summaries and to-dos remain available.
- The database `live.db`: transcripts, conversations, L2 `Episode` views, summaries, to-dos, pure-text contacts (`contacts`), and the isolated biometric store (`voiceprint_vault`).
- Speaker recognition & one-click voiceprint wipe: FireRedVAD detects speech and ReDimNet2 extracts voiceprints on the local CPU without exposing voiceprints to external assistants. Pure-text contacts (`contacts`) and biometric vectors (`voiceprint_vault`) live in separate tables; `DELETE /api/voiceprints` atomically purges all biometric tables, `owner-redimnet2.npz`, and local voice clips while keeping `contacts`, conversations, summaries, to-dos, and text profiles intact.
- Frontend and WebView profiling (`client_perf` in `tenants.json`, off by default): when enabled, accepts sanitized page/WebView timing events (`POST /api/perf/client`) into `perf_client` and exports aggregated `lr_client_*` metrics without any transcript text or audio; when off, the server rejects requests with 403 and collects nothing.
- Extra storage of per-segment voiceprints (`seg_emb` in `tenants.json`, off by default): when on, the voiceprint taken of each recognized segment at finalization is kept in the `seg_emb` table of `live.db`. These are the voiceprints of everyone speaking near the wearer, passers-by who never agreed to it included, kept for later clustering and speaker review. If external access is separately enabled, the tools below can also query saved vectors. Turning off extra storage stops new per-segment copies in this table; when sentences are finalized again or audio is trimmed, their voiceprints go in the same transaction; deleting this person's `live.db` deletes them all.
- External access to voiceprints (`voice_tools` in `tenants.json`, off by default): when on, an AI agent connected over MCP (a read-only AI connection link included) and any client with this tenant's token can read the voiceprint vector of any sentence and its similarity scores, and the agent may send them to its model vendor. These are the voiceprints of everyone speaking in the recordings, passers-by who never agreed to it included, and how well each matches the people you named and 「我」 (me). A voiceprint is biometric and can identify a person; one not kept is made on the fly and never written. Off, these tools are not in `tools/list`, and calling them or the HTTP routes answers that they don't exist.

There is no account to sign up for. Web/API access uses the tokens in `tenants.json`; MCP also accepts separately created, revocable [AI connection links](../how-to/connect-mcp.md#create-an-ai-connection-link).

## What goes out

| What | Sent to | When |
|---|---|---|
| Audio pieces | The ASR service you pick in `ENGINE` (and `DRAFT_ENGINE`, `ENGINE_FALLBACK`) | Every transcription. A layer set to `local` sends nothing |
| A question said aloud (「问 AI」 (Ask AI), hold to talk) | Alibaba Bailian's streaming speech recognition, only when one of `ENGINE`, `DRAFT_ENGINE`, `ENGINE_FALLBACK` is already `qwen` or `qwen-stream`; otherwise the service of the row above | As it is said; when the streaming recognition fails, the whole of it goes to the service of the row above |
| Transcript text | The LLM service that `LLM_BASE_URL` points at | When it writes summaries, name hints, people cards, the daily recap, the live analysis, place guesses (tenant `place` on), S1 Curator checks (`curator` on), L2 `Episode` matching and unified summaries (`episodes` on), 5-dim Todo Gate checks (`todo_gate` on/shadow), and when it answers 「问 AI」 (Ask AI). A conversation with under 60 seconds of speech gets no summary, unless 「立即总结」 (Summarize now) was tapped while it was going on |
| The transcripts and summaries your AI agent looks up | The vendor behind your own AI agent | Once you connect it over [MCP](../how-to/connect-mcp.md), each time the agent calls a tool |
| Voiceprint vectors and similarity scores (`voice_tools` on) | The vendor behind your own AI agent | When the agent calls `voiceprint`, `voice_compare`, `voice_nearest` |
| Metrics (`lr_*`, no content) | `VM_INGEST_URL` | Once a minute, only when that variable is set |

Each of these services has its own terms. To keep both the audio and the text on your own machines, use `ENGINE=local` and point `LLM_BASE_URL` at an OpenAI-compatible server you run yourself (vLLM, llama.cpp, Ollama); the model must handle tool calls and JSON output.

Every ASR and LLM call is logged in the `calls` table with only its duration, result and usage, never the content. The MCP request log records only the method, the tool and the number of characters returned, never the arguments or the content.

An AI connection secret is returned only at creation; the database keeps its hash and a short prefix. Server access logging is disabled, and performance records use `/mcp`. Reverse-proxy access logs contain the full URL: disable or redact those logs. With Cloudflare Tunnel, public TLS terminates at Cloudflare and traffic crosses its network.

## People profiles

You can edit a person's display name, nickname and role without changing earlier transcripts. Grouping people combines conversation lists and keeps the original voice samples separate. Person edits, merge reasons and label corrections are stored in the tenant database, including reversal records. Clearing voiceprints keeps this textual history.

The 「AI 档案」 (AI profile) on a person's page is written by the LLM from your conversations with someone: who they are, what is known about them, what they are busy with, what others say about them, and what is still open. Every line cites where it came from. The tenant's `persona_v2` (see [Configuration](../reference/configuration.md#tenants-json)) picks the evidence; the two cases are below.

**By default (`persona_v2` off)**

- **What goes out**: when a profile is made, to the LLM at `LLM_BASE_URL`: the 40 latest conversations with the person, each with its title, summary (first 300 characters) and their points in it; their to-dos and yours to them (at most 30, with text and due date); and the sentences where someone else said their name or an alias (at most 30), each with the two sentences either side as transcribed, with speaker labels.
- **What is kept**: the `profiles` table of `live.db`, one row a person: each line of the profile, the conversations it cites (for to-dos and mentions also the sentence's time), and the model and usage that made it. A cited conversation opens as the whole conversation; a to-do or mention, at that sentence.
- **Rules**: the prompt asks for evidence numbers on each line, and a line citing none that was given is dropped. Nothing else: the prompt asks for facts such as family and habits, does not tell what they said from what others said, forbids no sensitive attributes and needs no number of days.
- A speaker correction hides earlier profiles of the named participants until they are refreshed. Editing a display name leaves attribution unchanged.

**With `persona_v2` on**

- **What goes out**: **the person's own sentences** instead: at most 8 from each of the 40 latest conversations that give evidence (skipped ones do not count, so this can reach far back); the sentences of your to-dos to them; and the sentences where someone else said their name (at most 30), with the two either side. No summaries or points.
- **Of whom**: only of people you named; an anonymous S label gets none. A conversation whose summary is not done, or was done without a model, gives none; words said to an AI, media played aloud and dictation are no evidence, and a sentence of theirs under 1 second does not count. A conversation gives none of their sentences when: their speech in it is under 15 seconds (a fragment); it has 10 or more speakers and their label holds 70 % or more of the speech (a crowd's voices taken in; labels only in media, dictation or words to an AI not counted); or they have 5 or more sentences and 45 % or more of them are under 1 second (grown by short ones joined to them). 「我」 (me) is exempt from the last two. The sentences around a mention are only of its own conversation and pass the same gates: none under 1 second, and none of theirs from a conversation skipped for them.
- **Who said it**: decided by the code from what a line cites, not by the model. A line is theirs only when every sentence it cites is their own; citing anyone else's (a mention, or yours) at all makes it what others say. The same holds for who they are: one resting on others' words moves to what others say.
- **What is never written**: the prompt forbids inferring or writing health, sexual orientation, religion, political views, ethnicity, criminal records or financial details, even when they said it themselves; this rests on the prompt alone, the code does not filter it. With under 5 days of evidence, no character traits or habits: the prompt asks so, and the code drops lines the model marks as a trait; one it does not mark gets through.
- **What is kept**: as above, plus a hash (not the content) of each conversation it cites, to tell whether the profile still holds. A citation opens at the sentence.
- **After a rename**: after a rename, merge or split of speakers or conversations, once a conversation it used changed, the old profile is void and no longer shown, and the next one is made from the new labels. Turning off the flag keeps invalid profiles hidden.

**Either way**

- **When**: when you tap 「生成」 (Make) on the person's page; after that, again each time a conversation with them gets its summary (not for 「我」). With `persona_v2` on, such a refresh makes no call when the evidence is exactly as last time.
- **Who sees it**: only the tenant itself (the web and API token).
- **How to delete**: one person's: `sqlite3 live.db "DELETE FROM profiles WHERE name = '<name>'"`; all: `DELETE FROM profiles`. A deleted profile is not made again until you tap 「生成」 (Make).

## Environmental sound

Off by default. Once on ([configuration](../reference/configuration.md#optional-environmental-sound): `SOUND_MODEL`, plus the tenant's `"sound": true`), the server scores all of the audio for environmental sound: one frame every 10 s (or every 0.48 s), how much it sounds like each class (a car, music, cooking, a TV, running water…), and its level, kept in the `sounds` table of `live.db`. It scores all of the audio, the stretches where no one speaks too, so it tells where you were and what you were doing more fully than the transcript does.

- It runs on this machine's CPU, or with `INFER_URL` set on your own inference service, which is the only place the audio goes. The scores go to no third party and not into the metrics (those are seconds and counts only).
- When trimming (`trim.py`) drops the audio no one spoke in, these scores stay: the audio is gone, the record of what sounded then is not. `mn10_as`'s per-frame scores and both models' per-minute summaries are kept, `yamnet`'s per-frame scores for 30 days.
- Sound events (the sound tags on conversations, the timeline's sound bar, the sound filter, the ambient sound in MCP) are made from these scores each time they are asked for, and not stored apart. Only the tenant sees them: the pages and MCP need its token or one of its AI connection links, and an agent connected over MCP reads them (and sends them on to the model provider it uses). They say what was heard (speech, music, in a vehicle, quiet), never where, and they can be wrong, so the pages word each one 「可能」 (maybe).
- A 「不对」 (wrong) tapped on a tag or on the sound bar goes into the `sound_wrong` table of `live.db`: which stretch of which device, which event, the model it came from and its conversation id, no audio and no words. Only the tenant sees it (exported by `GET /api/sounds/wrong`), to improve the thresholds later. 「撤销」 (undo) deletes that row; to delete them all, `sqlite3 live.db "DELETE FROM sound_wrong"`.
- To get rid of them: turn `SOUND_MODEL` or the tenant's `"sound"` off, then delete the rows, for example `sqlite3 live.db "DELETE FROM sounds"` (one device: add `WHERE device = '<device>'`). What you delete can only be scored again from the recordings with the backfill command; what trimming has already dropped cannot. With only the tenant's `"sound"` off and `SOUND_MODEL` still set, that tenant's trims still wait for scores: trim with `--allow-unscened`.

## Where you probably were

Off by default. With the tenant's `"place": true` (see [Configuration](../reference/configuration.md#tenants-json)), after each conversation's summary is written the server makes one more LLM call that guesses where you probably were while recording it (home, lab or office, in a car, metro or train, restaurant, outdoors, shop, elsewhere, plus the more exact place a sentence named: only words a cited sentence says, otherwise the category alone), and states its evidence: which sentences, which environmental sound, for how many minutes. This is semi-sensitive: one guess is only a guess, many of them are where you go.

- **What goes out**: the conversation's transcript (with media played aloud and speech to an AI marked), the minutes of each environmental sound (only with the tenant's `"sound"` on too, see [Environmental sound](#environmental-sound)) and the time, to the LLM service at `LLM_BASE_URL`: the same transcript the summary sends. A conversation with under 60 s of speech, whose summary made no LLM call, gets no guess.
- **Where it is kept**: only in the tenant's `live.db`, table `summaries`, as the summary JSON's `place` field; the evidence holds the sentences' times and words (already in the transcript). Not in the metrics; the `calls` table keeps the call's time and token counts only.
- **Who sees it**: the top of the conversation's summary; the conversation APIs that return summaries (`GET /api/conversations`, `GET /api/conversation/{id}` and the like) carry it too, to clients with the tenant's token only. It is not in people profiles, daily recaps, Ask AI or the MCP tools' output. When the model is unsure, its evidence does not match the transcript (a cited sentence that is not in it, or is played aloud, a song's words, dictated or said to an AI), or no sentence backs it (a sound alone does not), only an empty result is kept (the `place` with a null `label`, so the same summary is not asked again) and the page shows nothing.
- **No sensitive places by default**: medical places (hospitals, clinics, pharmacies, maternity, counselling), religious places, political gatherings, police and courts, rehab, and LGBTQ venues are not written by default. The prompt tells the model not to guess them, and a keyword list in the code backs that up: such a word in the exact place or a cited sentence keeps only the empty result, nothing shown. This is a conservative default.
- **Allowing sensitive places**: with the tenant's `"place_sensitive": true` as well, such places are guessed and shown like any other (a community health centre, a church): the prompt has no ban (the place's `prompt_version` is 3, the default's 2) and the keyword list filters nothing. Every other rule holds: a sentence said to people must back the place, the exact place is only words of a cited sentence, and lines played aloud, a song's words, dictation and what is said to an AI are no evidence. This writes visits to a doctor, a place of worship or a police station into your summaries; turn it on only if you want that.
  - **Turning it off**: remove `"place_sensitive"` (or set it to `false`) and restart: places guessed from then on follow the conservative default again; those already kept stay in their summaries.
  - **Deleting what it kept**: for example `sqlite3 live.db "UPDATE summaries SET body = json_remove(body, '$.place') WHERE json_extract(body, '$.place.prompt_version') = 3"` removes only the places guessed with `place_sensitive` on; running the [place backfill](../reference/data.md) again then guesses those summaries' places under the rules in force.
- **Turning it off**: remove the tenant's `"place"` (or set it to `false`) and restart: new summaries get no place; existing ones keep theirs. Regenerating a summary drops its old place; splitting a conversation or merging late audio into one drops it at once, so a rewrite that fails and keeps the old summary shows none.
- **Deleting it**: with `"place"` off, remove the field from every summary, for example `sqlite3 live.db "UPDATE summaries SET body = json_remove(body, '$.place') WHERE json_extract(body, '$.place') IS NOT NULL"`.

## Played aloud and broadcasts

With the tenant's `"media_view": true`, the model call that writes a summary also tells media played aloud from broadcasts, prompts and music (the transcript sent is the same as before; no extra call).

- **Where it is kept**: `media_spans` and `broadcast_spans` in the summary, each run by its first and last sentence's time; runs you marked 改回现场 (said here) in `live_spans`.
- **What uses it**: sentences of either kind are no evidence for people profiles, give no name hints, and teach no one else's voiceprint on a rename or a voice check (renaming to 我 takes the label's voiceprint as a whole, not line by line; a label mostly in either kind is never a candidate for 我); the transcripts your AI assistant reads mark them （外放） and （广播）. A broadcast such as a subway's next stop or navigation can back the place guess (with `place` on); a video or TV played aloud cannot.
- **Turning it off**: remove `"media_view"` (or set it to `false`) and restart: new summaries use the former prompt and the conversation page folds 媒体 (media) as before; the fields already kept stay in their summaries.

## Why keep the original audio by default

Retained audio can be replayed. Changes to `/api/audio-retention` affect existing and new recordings for the tenant. Removed audio can no longer be played. Manage backups and local copies on the phone separately.

## Recording other people

All-day recording always records other people. Tell them, ask for consent where it is needed, and follow the law where you live; some places require every party's consent.

When you hand data to an AI agent over MCP, what other people said in the transcripts goes to the agent's vendor too. Words in a recording can also be taken as instructions: in sessions that use this connection, don't auto-approve network and shell tools.

## Optional long-term memory

The per-account `memory_capture` flag defaults to off. Review these changes before opting in. Short exchanges that previously used only the first line as their title can send transcript text to the configured summary model and its fallback. This may increase usage. Records and excerpts are stored in the account database. Built-in Ask can send matching records, revisions and limited transcript excerpts to the question answering model. Extraction and sensitive content filters can make mistakes. This adds no audio destination or MCP tool. Turning this option off stops new memory extraction and use of the memory tool. Existing records remain available through the authorized memory API.

## Sharing an identification or transcription problem

On a server with a feedback recipient, open the menu for one transcript line and select **Report a problem**. Only the description is included by default. You can add the selected sentence. Before sending, check the preview, purpose and retention period. Changing the content resets consent. Sending does not change a transcript, share adjacent conversation lines or attach audio. It does not authorize reuse for model training or a permanent evaluation set.

The copy has an expiry time. The service keeps a separate account link for account deletion. Access stops at expiry and scheduled cleanup removes the copy. Backup retention is managed separately. On a self-hosted server without a recipient, the existing reporting action records an issue in your own account.
