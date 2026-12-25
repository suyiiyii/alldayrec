---
type: reference
description: "Privacy policy for AllDayRec on iOS and Android, covering recordings, transcripts, logs and optional external processing."
---

# AllDayRec privacy policy

This policy covers AllDayRec for iOS and Android. First effective December 5, 2026. Revised December 25, 2026. Features vary by version. The sections below apply to the features you use.

AllDayRec has no ads and does no tracking or analytics of its own. You don’t need an account with the developer. The app does not automatically send the developer your recordings, transcripts or logs.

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

## Retention and deletion

Both modes can keep an extra audio copy on the phone. “Keep recordings on the phone” is on by default. In Files on iOS, look under On My iPhone › AllDayRec › recordings, or EmbeddedRecorder › recordings for on-device mode. On Android, the extra copies are in the recordings folder in app-specific storage. Turning the setting off leaves existing copies and server records in place.

If you use a recorder bean, the app tries to delete a file from it once the server confirms complete receipt. If confirmation or deletion fails, the file may remain on the recorder.

Stopping recording, signing out, switching modes or withdrawing permission leaves existing records in place. To remove local data, first clear any service keys you configured. On iOS, choose Delete App. Offloading keeps documents and data. On Android, clear app storage or uninstall the app. Depending on the device and settings, Android backups or device transfers may include sign-in settings and local audio. Check any exports and backups separately.

Deleting the app does not erase copies already received by servers or third parties. Contact the relevant server administrator, model provider or assistant provider about retention, access and deletion.

## Other data transfers

- On Android, Google ML Kit reads sign-in QR codes on the phone. It sends device and app information, an installation ID, scanner configuration, feature versions and events, input and output sizes, performance metrics and error codes to Google over an encrypted connection for diagnostics and usage analytics. See Google’s [ML Kit data disclosure](https://developers.google.com/ml-kit/android-data-disclosure). The iPhone app does not use this component.
- Opening the privacy policy or documentation takes you to GitHub Pages or GitHub.
- Where available, “Report this answer” opens your mail app with the full question and the first 500 characters of the answer filled in. You can edit or cancel. Only if you send the message does the developer receive your email address and the final message to investigate, handle and respond to the report. The developer keeps these emails only as long as needed for those purposes or legal obligations, then deletes them. You can request deletion by emailing the report recipient from the same address.

## Permissions and people around you

The microphone records audio even in the background or with the screen locked, until you stop recording. Bluetooth connects to your recorder and retrieves audio. Local network access lets the app reach a server on your network and use the recorder’s hotspot for faster transfers. The camera scans sign-in QR codes. If you choose a QR code from your photo library, the app reads the image you select.

On Android, foreground service notifications can show recording and sync status. Connecting to recorders and their hotspots can require Nearby devices permission. Older versions of Android may also request location permission for Bluetooth scanning.

Recordings may capture other people’s conversations. Tell people around you before recording. Obtain any required consent before recording or sharing content with external services. If you enable “Show conversations on the lock screen,” other people may see topics and notes on your lock screen or in notifications.

## Contact

For privacy questions, use the developer contact information on the store listing or open a [GitHub issue](https://github.com/suyiiyii/alldayrec/issues). Keep personal recordings, transcripts, access links and keys out of public posts.
