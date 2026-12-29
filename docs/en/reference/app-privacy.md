---
type: reference
description: "Privacy notice for self-hosted builds of AllDayRec (iOS and Android) compiled from the public open-source repository, covering recordings, transcripts, voiceprints, logs, zero default telemetry, and permissions."
---

# AllDayRec privacy notice (open-source self-hosted builds)

This notice covers AllDayRec for iOS and Android **when compiled directly from the public open-source repository and connected to a self-hosted server**. First effective December 5, 2026. Revised December 29, 2026 (review draft). Features vary by version; the sections below apply only to the features you use.

If you installed an official distribution of AllDayRec from the Apple App Store or Google Play, the privacy policy published by the publisher listed on that app store page governs your use.

Builds compiled directly from the public open-source repository with default build settings contain no ads, require no account with the open-source authors, and perform no cross-app or cross-site tracking. Your recordings, voiceprints, transcripts, summaries, to-dos, people profiles, self-hosted server addresses, sign-in tokens, and server-side external API keys are never sent to the open-source authors; all operational data goes only to the self-hosted server you configure or trust.

## Self-hosted mode data flow

You enter your server address and sign-in token in Settings, or connect by scanning a QR code. The app sends recordings, phone and optional recorder status, and app logs (including crash logs) to that self-hosted server. The server also receives what you type or say on its pages, including searches, questions, and people names. An `https://` connection encrypts data in transit; an `http://` connection does not.

You or someone you trust operates and maintains that server. On a shared server, your sign-in token determines which tenant’s data you can access. Server and tenant configuration determines what is kept, how long original audio is retained, and which external speech-recognition services, language models, and AI assistants can access it. Before connecting to a server operated by someone else, ask the administrator which external services are enabled and how they protect and retain data, and make sure you have permission to send recorded content to those services. See [Where your data goes](../explanation/privacy.md).

### Original audio retention and conversation deletion

The self-hosted server supports configuring original audio retention (forever by default, or automatic cleanup after 90 days, 30 days, or 0 days immediately after transcription) as well as hard deletion of individual conversations. Actual enforcement, backup schedules, and disk cleanup are controlled by you or your server administrator.

### Voiceprints and external AI assistants

AllDayRec uses voiceprints to distinguish speakers and recognize familiar voices. Voiceprints are biometric data that can identify individuals and are stored solely on your self-hosted server. The self-hosted server provides one-click deletion of all stored voiceprint data (`DELETE /api/voiceprints`) without removing plain-text transcripts or people names. By default, the server does not expose voiceprint vectors or similarity scores to external AI assistants, and speaker recognition works without granting that access.

If you share an access link with an external AI assistant, that assistant can query the records you permit and may send query results to its underlying model provider. Only if the server administrator explicitly enables external voiceprint access can an assistant—including one using a read-only link—retrieve voiceprint vectors and similarity scores. Keep access links private and revoke them on your server when no longer needed.

### Local cache on the phone and switching servers

The phone stores your self-hosted server address, sign-in token, and any recordings and logs waiting to upload; successful uploads leave the queue. “Keep recordings on the phone” in Settings is on by default and retains an extra audio copy on the device. Uninstalling or deleting the app clears local cache and pending uploads inside the app, but does not delete data already stored on your self-hosted server.

When you change the server address, change the token, or scan a new sign-in QR code, pending recordings, pending logs, and an ongoing recording may be routed to the new server or account. Logs can include device names, an installation identifier, and operational status. Stop recording and wait for uploads to finish before switching; if uploads remain pending, continue only if the new recipient is authorized to receive them.

## Build-time telemetry slots and zero default telemetry

The public source tree includes optional build-time diagnostic slots (`LR_TELEMETRY_DSN`, `LR_TELEMETRY_HEARTBEAT_URL`, and related defines). **In the public repository, all telemetry endpoint environment variables are empty by default.**

When you compile directly from the public source code without injecting telemetry endpoints:

- No crash or diagnostic SDK is initialized;
- No diagnostic toggle or onboarding telemetry checkbox is shown;
- No local ephemeral identifier is generated;
- Zero telemetry network requests are ever sent to the open-source authors or any third party.

If a distributor or store publisher injects diagnostic endpoints and a privacy policy URL when packaging a store build, data handling for that distribution is governed by the publisher’s privacy policy listed on the relevant app store page.

## Local copies, retention, and deletion

“Keep recordings on the phone” is enabled by default. On iOS, extra local copies are stored in Files › On My iPhone › AllDayRec › recordings. On Android, they are stored in the `recordings` folder within app-specific storage. Turning this setting off does not delete existing local copies or records already on your server.

When paired with an optional recorder hardware device (recorder bean), the app attempts to delete each file from the device after the server confirms complete receipt. If confirmation or deletion fails, the file may remain on the recorder.

Stopping recording, signing out, or switching servers leaves existing local copies in place. To remove local data from your phone: on iOS, choose Delete App (Offload App preserves documents and data); on Android, clear app storage or uninstall the app. Depending on your device and system settings, Android backups or device transfers may include sign-in settings and local audio—check your exports and system backups separately.

Deleting the app does not erase copies already received by your self-hosted server or by external model/assistant providers connected to it. Manage server data directly or contact the relevant server administrator or third-party provider.

## Other data transfers

- **Android QR scanner**: On Android, Google ML Kit scans sign-in QR codes on the device. According to Google’s disclosure, this component sends device and app information, an installation ID, scanner configuration, feature versions and events, input/output sizes, performance metrics, and error codes to Google over an encrypted connection for diagnostics and usage analytics. See Google’s [ML Kit data disclosure](https://developers.google.com/ml-kit/android-data-disclosure). The iOS app does not use this component.
- **External links**: Opening the privacy notice or documentation takes you to the corresponding documentation site or GitHub in your system browser.
- **Report-an-answer email (off by default)**: Only if a builder explicitly injects `LR_REPORT_EMAIL` at build time does the web UI display a “Report this answer” action, which opens your mail client pre-filled with the question and the first 500 characters of the answer for you to edit or cancel. Public source builds leave this address empty by default.

## Permissions and people around you

- **Microphone**: Records audio continuously—including in the background or while the screen is locked—until you stop recording.
- **Bluetooth**: Connects to an optional Bluetooth recorder device and retrieves recorded audio.
- **Local network**: Lets the app reach a self-hosted server on your LAN and use the recorder’s temporary hotspot for faster transfers.
- **Camera and photo library**: The camera scans sign-in QR codes. If you choose a QR image from your photo library, the app reads only the image you select.
- **Android foreground service and nearby devices**: Foreground service notifications show recording and sync status. Connecting to recorders and their hotspots may require Nearby devices permission; older versions of Android may also request location permission for Bluetooth scanning.

Recordings may capture conversations of people around you. Tell people around you before recording, and obtain all consents required by applicable law before recording or sending content to external speech or language-model services. If you enable “Show conversations on the lock screen,” people nearby may see conversation topics and note snippets on your lock screen or in notifications.

## Contact

For questions or feedback about the open-source codebase’s privacy design, please open a [GitHub issue](https://github.com/suyiiyii/alldayrec/issues). Never post personal recordings, transcripts, server access links, tokens, or API keys in public issues. For official store distributions, use the publisher privacy policy and contact details listed on the relevant app store page.
