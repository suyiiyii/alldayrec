---
type: reference
description: "Privacy policy for AllDayRec on iOS and Android, covering recordings, transcripts, logs, optional external processing, and optional anonymous crash and diagnostic reports in store builds."
---

# AllDayRec privacy policy

This policy covers AllDayRec for iOS and Android. First effective December 5, 2026. Revised December 28, 2026. Features vary by version. The sections below apply to the features you use.

Official builds of AllDayRec distributed through the App Store and Google Play are published by the publisher listed on the app store page, which acts as the controller for the optional technical diagnostic data described below (for store distributions, the publisher’s store-linked privacy policy and the in-app payload preview govern). Builds compiled directly from the public open-source repository leave all telemetry endpoints empty, hide the diagnostic toggle, and send no diagnostic data.

AllDayRec has no ads, requires no account with the developer or publisher, and performs no cross-app or cross-site tracking. The app never sends the developer or publisher your recordings, voiceprints, transcripts, summaries, to-dos, people profiles, self-hosted server addresses, or external API keys. Store distributions of version 1.8.0 and later offer optional **anonymous crash and diagnostic reports**; no diagnostic SDK is initialized and zero network requests are made before you confirm and enter the app. Where all other data goes depends on the operating mode and permissions you choose.

## Self-hosted mode on iOS and Android

The server you enter in Settings or connect to by QR code receives recordings, phone and recorder status, app logs and crash reports. It also receives what you type or say on its pages, including searches, questions and names. An `https://` connection encrypts data in transit. An `http://` connection does not.

You or someone you trust runs the server. On a shared server, your token determines which tenant’s data you can access. Server and tenant settings determine what the server keeps, for how long, and what speech services, language models and AI assistants can access. Before connecting, ask the administrator which external services are enabled and how they protect and retain data. Make sure you have permission to share the recorded content with those services. See [Where your data goes](../explanation/privacy.md).

AllDayRec uses voiceprints to distinguish speakers and recognize known voices. Voiceprints are biometric data that can identify people. Your server does not give external assistants access to voiceprint vectors or similarity scores by default. Speaker recognition works without granting this access.

If you share an access link with an assistant, it can query the records you allow. If the administrator separately allows access to voiceprints, even a read-only link can return voiceprint vectors and similarity scores. The assistant may share results with its model provider. Keep the link private and revoke it on your server when you no longer need it.

The phone stores your server address, sign-in token and any recordings and logs awaiting upload. Successful uploads leave the queue. “Keep recordings on the phone” in Settings is on by default and retains a separate audio copy. Uninstalling the app clears pending uploads and leaves server data intact.

Changing the server or token, including by scanning a sign-in code, can route pending recordings, logs and an ongoing recording to the new server or account. Logs can include device names, an installation identifier and operational status. Stop recording and wait for uploads to finish before switching. If uploads are still pending, continue only if the recipient may receive them.

## On-device mode where available

On iOS and Android versions that offer on-device mode, you can run the server on your phone. This mode is off by default. You can choose it during first setup. When switching modes later in Settings, force-quit and reopen the app. The on-device server uses separate settings and recording queues. It uses voiceprints on the phone to recognize speakers and stores recordings, transcripts, voiceprints and summaries there. Switching modes does not automatically upload this history to your self-hosted server.

External transcription and language models are off by default. Each needs separate permission. You can use local transcription without allowing external transcription. The app contacts external models only for the uses you allow.

Review or revoke permissions in Me › Settings. Before choosing a service, check the destination, terms, retention period and deletion options. A service may process data abroad or forward it through a gateway to another model provider. Using your own API key does not guarantee that the service discards your data. Share only content you have permission to send.

### Speech transcription

After you opt in, the phone automatically sends new audio segments directly to your chosen service over HTTPS for final transcription. If that fails, it tries local transcription.

“OpenAI-compatible” describes an interface. The address in Settings determines the recipient. For compatible transcription, live drafts stay on the phone. Only new audio segments for final transcription are sent, without hotwords, contacts or the people database.

Some earlier test builds also offered live cloud transcription and temporary uploads. Check the recipient and region shown at consent in those builds. When live transcription is enabled, opening Timeline or Live can send up to five minutes of unfinished audio recorded after consent. Streaming can continue for one minute in the background. Audio may be uploaded again and stored temporarily for final transcription. Manually saved hotwords, including names added later, are included only with separate permission.

### External language models

Choose a preset or enter a custom service address. For each use you allow, the phone sends text over HTTPS directly to the service shown when you confirm. Audio and voiceprints stay out of these requests.

- **Ask AI** can send your question, seven days of summaries, hotwords, information about people and excerpts from older transcripts. Spoken questions are transcribed locally. The transcription hotword setting does not apply to Ask AI.
- **Summaries and live analysis** send transcripts. You can request a summary of a past conversation. Automatic summaries cover only new conversations begun after consent. Live analysis may send a new conversation’s transcript repeatedly while you view Timeline, Live or lock screen updates, and briefly afterward. If you also allow name suggestions, automatic summaries may send the transcript and speaker labels again to suggest names for your review.
- **Daily recaps** use conversation titles, times, participants, summaries and to-dos. Manual recaps cover the day you select. Automatic recaps cover yesterday’s conversations that began after consent.
- **Person profiles** can include a named person’s past statements, related to-dos, mentions by others and the surrounding text. If you also allow automatic updates, a model summary of a new recording begun after consent can trigger an update to an existing profile using this history.

### Connection tests

Where connection tests are available, confirming a speech test sends the OpenAI-compatible transcription service a two-second synthetic sample without your recordings or hotwords. The language model gets fixed test prompts in up to two requests based on the uses you allowed. Tests use the corresponding saved key and may incur charges. Running a test does not pause automatic processing you already enabled.

### Keys and withdrawal of consent

On-device mode stores each service’s API key separately. iOS uses the system Keychain. Android encrypts these credentials locally with keys protected by Android Keystore. Each service receives its own key for authentication. Turn off external transcription to remove the speech key. Use the removal option in Settings for any previous authorization. Use “Clear settings and key” to remove the text model key. Revoking permission keeps existing recordings and transcripts and cannot recall data already sent. Each provider’s fees and retention terms apply.

## Optional anonymous crash and diagnostic reports (store distributions only)

To diagnose crashes, improve background recording and hardware reliability, and understand overall stability, store distributions of version 1.8.0 and later offer optional anonymous crash and diagnostic reporting. Builds compiled from the public open-source repository without injected telemetry endpoints leave this feature completely inert.

### Choice, zero pre-consent initialization, and payload preview

- **First launch**: New installs display a “Share anonymous crash & diagnostic reports” checkbox on the onboarding screen (checked by default; you may uncheck it before continuing). Until you tap to confirm and enter the app, no diagnostic SDK is initialized and zero network requests are made. If you uncheck the box and continue, diagnostics remain completely uninitialized and send nothing.
- **Upgrades from earlier versions**: Existing installs upgrading from a version without this feature keep diagnostic reporting off by default and are never silently opted in.
- **Turn off anytime**: You can turn reporting off anytime in Settings › Crash & diagnostic reports. Turning it off immediately closes both the Flutter and native diagnostic SDKs, drops any in-flight events, deletes the local daily ephemeral identifier, and stops future heartbeats.
- **Live payload preview**: Whether reporting is on or off, you can open Settings › Crash & diagnostic reports › Preview report payload to inspect the active relay host, the exact daily diagnostic heartbeat JSON, and a sanitized crash sample processed by the same whitelist code. Opening the preview reads local state only and sends zero network traffic.

### What is sent (strict allowlist)

Only when enabled does the app transmit two types of stripped technical reports:

1. **Sanitized crash and exception reports** (sent only when a crash or uncaught exception occurs):
   - Strictly limited to: a random event ID, UTC timestamp, platform and severity level, app version and build number, distribution channel, OS major version only, coarse device RAM tier (`≤4 GB`, `6 GB`, `8 GB`, or `≥12 GB`), a daily-rotating ephemeral identifier (omitted on TestFlight builds), exception type name (**exception message text is forced to an empty string**), stack frames stripped of local paths, local variables, and source-code context, and binary debug metadata stripped to basenames only for crash symbolication.
   - Whole-event whitelist reconstruction runs independently across the Dart, iOS native, and Android native layers. Automatic session tracking, breadcrumbs, logs, metrics, performance tracing, session replay, screenshots, view hierarchy capture, and failed HTTP request capture are all explicitly disabled.
2. **Daily anonymous health heartbeat** (sent at most once per UTC calendar day, including on foreground resume across UTC midnight; failed sends retry within ±2 days reusing the same random report ID for deduplication):
   - Includes: schema version, event type, UTC date, random report ID (UUIDv4), daily-rotating ephemeral identifier (`null` on TestFlight builds), app version, build number, platform (`ios` or `android`), OS major version, distribution channel, device RAM tier, CPU core count, operating mode (such as self-hosted or on-device), whether an optional hardware recorder is paired (boolean yes/no only), and coarse device-health indicators (peak thermal state; on supported Android versions, 16 MB-bucketed memory usage and counts of the app’s historical process exit reasons).
   - On versions that support on-device mode or additional health instrumentation, the heartbeat may also include schema-whitelisted coarse configuration enums and numeric health buckets (speech/text model enablement and preset category, model load and local transcription latency percentiles, local segment count buckets, external request error-category counts, diarization outcome counts, queue backlog buckets, battery drain rate buckets, and recording interruption reason counts)—never custom URLs, model names, or user content.

### What is never collected

Diagnostic reports never include: audio recordings, voiceprints, environmental sound labels, transcripts, summaries, to-dos, people names or profiles, hotwords, searches, Ask AI questions, self-hosted server URLs or tokens, external speech/LLM URLs or API keys, MCP access links, phone or recorder names or custom aliases, Bluetooth MAC addresses, hardware serial numbers, IDFA/IDFV or other permanent device identifiers, GPS/Wi-Fi location, exception messages, local absolute file paths, screenshots, or UI text.

### Daily-rotating ephemeral identifier

To measure daily crash impact without tracking devices across days, the app generates a random 16-character hexadecimal identifier (`daily_ephemeral_id`) locally while reporting is enabled. It is derived purely from cryptographic randomness—never from hardware or account identifiers—rotates and discards the prior value every day at 00:00 UTC, and is deleted immediately when you turn reporting off. TestFlight builds never collect this identifier.

### Network transit, recipients, and IP handling

- **How reports travel**: The app sends stripped technical reports over HTTPS to the publisher’s stateless relay (the active relay host is shown in Settings › Crash & diagnostic reports › Preview report payload), hosted on **Cloudflare, Inc.**’s edge network. Crash reports are validated and forwarded with all incoming headers stripped to the crash-analysis service provider, **Sentry (Functional Software, Inc.)**, hosted in the United States, for symbolication and aggregate stability analysis. Daily anonymous heartbeats are schema-validated and written verbatim to **Cloudflare R2** object storage hosted outside mainland China for internal aggregate stability reporting (dashboards enforce a `k ≥ 5` anonymity threshold).
- **What is visible in transit**: While routing requests and protecting against abuse, Cloudflare’s edge infrastructure can see your IP address, User-Agent, and coarse IP-derived network metadata in real time.
- **What the relay does not do**: The relay does not read, log, or store IP addresses or request access logs, strips all incoming request headers before forwarding to Sentry, and runs with platform observability and logpush disabled. Live request-stream inspection is not run under normal production operations; any emergency troubleshooting session by authorized personnel is strictly transient and never persisted.
- **Sentry processing**: Sentry is hosted in the United States, acts as a service provider under a Data Processing Addendum (DPA), and is configured with “Prevent Storing of IP Addresses” enabled. Any coarse region indicator shown in Sentry (such as US) reflects the relay’s egress, not your actual location.

### Retention and deletion of diagnostic data

- Raw daily diagnostic heartbeats (in Cloudflare R2 and internal deduplication storage) are automatically deleted after **90 days**.
- De-identified daily aggregate statistics (with `daily_ephemeral_id` and `report_id` removed) are retained for up to **1 year**.
- Sanitized crash reports in Sentry expire automatically under Sentry’s standard retention period (up to 30 days on the Developer plan, or up to 90 days on the Team plan).
- Because diagnostic data contains no account, name, or permanent device identifier, the publisher cannot locate or retrieve historical records for a specific individual. Turning off reporting in Settings stops all future collection immediately, and existing anonymous records expire automatically as stated above.

## Retention and deletion

Both modes can keep an extra audio copy on the phone. “Keep recordings on the phone” is on by default. In Files on iOS, look under On My iPhone › AllDayRec › recordings, or EmbeddedRecorder › recordings for on-device mode. On Android, the extra copies are in the recordings folder in app-specific storage. Turning the setting off leaves existing copies and server records in place.

If you use a recorder bean, the app tries to delete a file from it once the server confirms complete receipt. If confirmation or deletion fails, the file may remain on the recorder.

Stopping recording, signing out, switching modes or withdrawing permission leaves existing records in place. To remove local data, first clear any service keys you configured. On iOS, choose Delete App. Offloading keeps documents and data. On Android, clear app storage or uninstall the app. Depending on the device and settings, Android backups or device transfers may include sign-in settings and local audio. Check any exports and backups separately.

Deleting the app does not erase copies already received by servers or third parties. Contact the relevant server administrator, model provider or assistant provider about retention, access and deletion. For automatic expiration of optional crash and diagnostic data, see “Optional anonymous crash and diagnostic reports” above.

## Other data transfers

- On Android, Google ML Kit reads sign-in QR codes on the phone. It sends device and app information, an installation ID, scanner configuration, feature versions and events, input and output sizes, performance metrics and error codes to Google over an encrypted connection for diagnostics and usage analytics. See Google’s [ML Kit data disclosure](https://developers.google.com/ml-kit/android-data-disclosure). The iPhone app does not use this component.
- Opening the privacy policy or documentation takes you to the corresponding documentation site or GitHub.
- Where available, “Report this answer” opens your mail app with the full question and the first 500 characters of the answer filled in. You can edit or cancel. Only if you send the message does the publisher listed on the app store page receive your email address and the final message to investigate, handle and respond to the report. These emails are kept only as long as needed for those purposes or legal obligations, then deleted. You can request deletion by emailing the report recipient from the same address.

## Permissions and people around you

The microphone records audio even in the background or with the screen locked, until you stop recording. Bluetooth connects to your recorder and retrieves audio. Local network access lets the app reach a server on your network and use the recorder’s hotspot for faster transfers. The camera scans sign-in QR codes. If you choose a QR code from your photo library, the app reads the image you select.

On Android, foreground service notifications can show recording and sync status. Connecting to recorders and their hotspots can require Nearby devices permission. Older versions of Android may also request location permission for Bluetooth scanning.

Recordings may capture other people’s conversations. Tell people around you before recording. Obtain any required consent before recording or sharing content with external services. If you enable “Show conversations on the lock screen,” other people may see topics and notes on your lock screen or in notifications.

## Contact

For store distributions, see the publisher identity, official privacy policy, and developer contact email on the store listing. For questions about the open-source codebase’s privacy design, you may also open a [GitHub issue](https://github.com/suyiiyii/alldayrec/issues). Keep personal recordings, transcripts, access links and keys out of public posts.
