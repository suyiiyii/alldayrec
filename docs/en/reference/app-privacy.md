---
type: reference
description: "Privacy notice for self-hosted AllDayRec apps (iOS and Android, including app store versions from 1.9.0), covering recordings, transcripts, voiceprints, logs, no usage reporting, and permissions."
---

# AllDayRec privacy notice (self-hosted)

This notice covers AllDayRec for iOS and Android connected to a self-hosted server: **builds compiled from the public repository**, and **version 1.9.0 and later from the Apple App Store and Google Play**. First effective December 5, 2026. Revised January 1, 2027. Features vary by version; the sections below apply only to the features you use.

From 1.9.0, the app store versions connect only to self-hosted servers. They have no official cloud account, and the app itself sends no crash or diagnostic reports. Version 1.9.0 on Google Play has one exception: see [QR scanner in older Android versions](#qr-scanner-in-older-android-versions). They are published by the developer listed on the app store page, which also gives contact details. Earlier app store versions are covered by the privacy policy their publisher provided.

These versions contain no ads, require no account with the open-source authors or the publisher, and perform no cross-app or cross-site tracking. Your recordings, voiceprints, transcripts, summaries, to-dos, people profiles, self-hosted server addresses, sign-in tokens, and server-side external API keys are never sent to the open-source authors or the publisher; apart from copies you explicitly save elsewhere, operational data goes to the self-hosted server you configure or trust.

## Self-hosted mode data flow

You enter your server address and sign-in token on the Account page, or connect by scanning a QR code. The app sends recordings, phone and optional recorder status, and app logs (including crash logs) to that self-hosted server. The server also receives what you type or say on its pages, including searches, questions, and people names. An `https://` connection encrypts data in transit; an `http://` connection does not.

You or someone you trust operates and maintains that server. On a shared server, your sign-in token determines which tenant’s data you can access. Server and tenant configuration determines what is kept, how long original audio is retained, and which external speech-recognition services, language models, and AI assistants can access it. Before connecting to a server operated by someone else, ask the administrator which external services are enabled and how they protect and retain data, and make sure you have permission to send recorded content to those services. See [Where your data goes](../explanation/privacy.md).

### Original audio retention

New recordings are archived by device and hour. Audio is kept forever by default. In Me, choose 90, 30 or 0 days for automatic removal. Text, summaries and to-dos remain available. Your self-hosted server administrator controls backups and cleanup.

### Voiceprints and external AI assistants

AllDayRec uses voiceprints to distinguish speakers and recognize familiar voices. Voiceprints are biometric data that can identify individuals and are stored solely on your self-hosted server. The self-hosted server provides one-click deletion of all stored voiceprint data (`DELETE /api/voiceprints`) without removing plain-text transcripts or people names. By default, the server does not expose voiceprint vectors or similarity scores to external AI assistants, and speaker recognition works without granting that access.

If you share an access link with an external AI assistant, that assistant can query the records you permit and may send query results to its underlying model provider. Only if the server administrator explicitly enables external voiceprint access can an assistant—including one using a read-only link—retrieve voiceprint vectors and similarity scores. Keep access links private and revoke them on your server when no longer needed.

### Local cache on the phone and switching servers

The phone stores your self-hosted server address, sign-in token, and any recordings and logs waiting to upload; successful uploads leave the queue. Automatic cleanup never removes recordings awaiting server confirmation. Uninstalling or deleting the app clears the app’s cache and pending uploads on this phone, but does not delete data already stored on your self-hosted server.

When you change the server address, change the token, or scan a new sign-in QR code, pending recordings, pending logs, and an ongoing recording may be routed to the new server or account. Logs can include device names, an installation identifier, and operational status. Stop recording and wait for uploads to finish before switching; if uploads remain pending, continue only if the new recipient is authorized to receive them.

## No usage statistics or crash reports

The app has no code that reports usage or crashes. It sends no usage data to the project's authors, the publisher or any third-party diagnostic service. Sign-in QR codes are decoded on your phone. Older Android versions that still use the Google scanner are an exception, described below.

The app's own logs go only to the server you connect to, so that you can look into problems yourself.

### QR scanner in older Android versions

Version 1.9.0 on Google Play, and other Android builds that have not switched scanners, use Google ML Kit to read sign-in QR codes on the phone. According to Google’s disclosure, this component sends device and app information, an installation ID, scanner configuration, feature versions and events, input/output sizes, performance metrics, and error codes to Google over an encrypted connection for diagnostics and usage analytics. See Google’s [ML Kit data disclosure](https://developers.google.com/ml-kit/android-data-disclosure). The project’s authors and the publisher do not receive this data.

Android builds switched to the open-source ZXing scanner (after 1.9.0) no longer include ML Kit. The iOS app does not use it.

## Copies on the phone: retention and deletion

In Settings, “Keep copies on this phone” only controls extra copies of uploaded recordings on this phone. It does not affect recordings saved on your server. Recordings waiting to upload stay on the phone until they are sent. Copies are kept by default for 3 days from server confirmation. Choose Off, 3 days, 30 days or Forever. The app periodically removes expired copies while running. Off stays off on upgrade and affects future confirmations only. Existing users who kept copies choose before cleanup. Older copies get at least the selected period from that choice.

The app does not use iCloud Drive by default. If you choose iCloud Drive or another location in iOS Files or select a folder on Android, new confirmed copies stay only there. Your provider may sync them under its own privacy and storage rules. The app never cleans that folder. If saving fails, the app keeps the copies internally. Retry in Settings to save them to the selected folder or switch to keeping them on this phone before retrying. With Off selected, removing temporary copies requires tapping Retry and confirming. Audio the server cannot decode stays separately in the app.

When paired with an optional recorder hardware device (recorder bean), the app attempts to delete each file from the device after the server confirms complete receipt. If confirmation or deletion fails, the file may remain on the recorder.

Stopping recording, signing out, or switching servers leaves existing copies on the phone in place. To remove app data from your phone: on iOS, choose Delete App (Offload App preserves documents and data); on Android, clear app storage or uninstall the app. Depending on your device and system settings, Android backups or device transfers may include sign-in settings and audio on the phone—check your exports and system backups separately.

Deleting the app does not erase copies already received by your self-hosted server or by external model/assistant providers connected to it. Manage server data directly or contact the relevant server administrator or third-party provider.

## Other data transfers

- **External links**: Opening the privacy notice or documentation takes you to the corresponding documentation site or GitHub in your system browser.
- **Report-an-answer email**: The web UI shows “Report this answer” only in builds that set `LR_REPORT_EMAIL`. App store versions set it; public source builds leave it empty by default. The action opens your mail client pre-filled with the question and the first 500 characters of the answer for you to edit, send or cancel.

## Permissions and people around you

- **Microphone**: Records audio continuously—including in the background or while the screen is locked—until you stop recording.
- **Bluetooth**: Connects to an optional Bluetooth recorder device and retrieves recorded audio.
- **Local network**: Lets the app reach a self-hosted server on your LAN and use the recorder’s temporary hotspot for faster transfers.
- **Camera and photo library**: The camera scans sign-in QR codes. If you choose a QR image from your photo library, the app reads only the image you select.
- **Android foreground service and nearby devices**: Foreground service notifications show recording and sync status. Connecting to recorders and their hotspots may require Nearby devices permission; older versions of Android may also request location permission for Bluetooth scanning.

Recordings may capture conversations of people around you. Tell people around you before recording, and obtain all consents required by applicable law before recording or sending content to external speech or language-model services. Ongoing conversation topics and live AI summaries appear silently in notifications and on the lock screen by default, where people nearby may see them; use your phone's system notification privacy settings to hide sensitive content on the lock screen.

## Contact

For questions or feedback about the open-source codebase’s privacy design, please open a [GitHub issue](https://github.com/suyiiyii/alldayrec/issues). Never post personal recordings, transcripts, server access links, tokens, or API keys in public issues. For anything private, write to [suyiiyii@gmail.com](mailto:suyiiyii@gmail.com). For app store versions, you can also use the developer contact details on the store page.
