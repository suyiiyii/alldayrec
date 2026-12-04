---
type: reference
description: "Privacy policy of the AllDayRec phone app: the developer receives none of your data, and recordings and the app's logs go only to your own server."
---

# App privacy policy

Effective: 2026-12-05

This page covers the AllDayRec phone app. For what the server does with your data, see [Privacy: where your data goes](../explanation/privacy.md).

## The developer receives none of your data

Apart from the privacy policy and documentation links you open yourself (hosted on GitHub Pages / GitHub), the app connects to no server of the developer's. It has no accounts or ads, and does no analytics or tracking of its own. The developer receives none of your recordings, transcripts, device information or usage.

One exception is scanning on Android: the Google ML Kit component that reads the sign-in QR code sends diagnostic data (device and app information, an installation ID, performance metrics, error codes and the like) to Google over an encrypted connection, for diagnostics and usage analytics; see Google's [ML Kit data disclosure](https://developers.google.com/ml-kit/android-data-disclosure). The iPhone app does not use it.

In store builds, Report this answer under an Ask AI answer opens your mail app with the question and the answer filled in; the developer receives them only if you send that email.

## Data goes only to your server

The app sends data only to the server you set up in Settings, by typing its address or scanning its QR code:

- recordings;
- the state and logs of the phone and the recorder, including how the app ran and crashed;
- what you type or say in the server's pages, such as searches, questions to Ask AI and names you give people.

Whether this data is encrypted depends on the server address: `https://` encrypts it, `http://` does not.

Google Play counts data sent to your own server as collected by the app, so the store listing's Data safety section lists these types.

That server is run by you or someone you trust. What it keeps, for how long, and which speech recognition and language model services it hands the audio and text to are all up to its configuration.

## What stays on the phone

- the server address and token;
- recordings and logs not uploaded yet, deleted once uploaded;
- with Settings › Keep recordings on the phone on (the default), uploaded recordings too.

Deleting the app deletes all of the above.

## Permissions

- Microphone: to record with the phone. Once started, it keeps recording, also while the app is in the background or the screen is locked, until you stop it.
- Bluetooth: to connect to the recorder and fetch what it recorded.
- Local network: to reach a server on your local network, and to join the recorder's hotspot and fetch audio faster.
- Camera: to scan the QR code that signs you in. On Android, Google ML Kit reads the code on the phone; see above.

## People around you

The app records the sound around you, including what other people say. Tell the people around you before you record.

## Contact

Ask in a [GitHub issue](https://github.com/suyiiyii/alldayrec/issues). When this page changes, its effective date changes with it.
