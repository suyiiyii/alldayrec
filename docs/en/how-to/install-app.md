---
type: how-to
description: "Install the AllDayRec phone app (Android from Google Play or APK, iOS from the App Store) and connect it to your server. It records the phone's mic or a BLE recorder."
---

# How to install and connect the phone app

The app records the phone's mic or a BLE recorder, uploads the audio to your server and shows the server's web pages. Its UI follows the phone's system language: Chinese or English (since 1.5.1). It supports iOS lock-screen Live Activity and Dynamic Island (including BLE firmware OTA progress), Find Nearby Recorders (LED flash, buzzer ring, custom aliases), a 20% low-battery OTA guard, and a local USB debug interface. For data boundaries in store vs. self-built copies, see the [App privacy policy](../reference/app-privacy.md).

<div class="home-badges">
  <a href="https://apps.apple.com/app/id6838781769"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-app-store-en-20261229.svg" alt="Download on the App Store"></a>
  <a href="https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-google-play-en-20261229.svg" alt="Get it on Google Play"></a>
  <a href="https://github.com/suyiiyii/alldayrec/releases"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-android-apk-en-20261229.svg" alt="Download Android APK from GitHub Releases"></a>
</div>

::: info Version
On Android you can install from [Google Play](https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec) or install the newest `apk-v*` release from [Releases](https://github.com/suyiiyii/alldayrec/releases). Android builds since 1.5.1 connect to `https://` and to `http://` servers (Tailscale, LAN), see [Reach the server from a phone](./remote-access.md).
:::

## Install

### Android

Pick one way:

- Install from [Google Play](https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec).
- Download the APK under an `apk-v*` tag from the [Releases page](https://github.com/suyiiyii/alldayrec/releases) and install it.
- Build it yourself:

  ```bash
  cd app
  PUB_HOSTED_URL=https://pub.flutter-io.cn flutter pub get --enforce-lockfile
  flutter build apk --release
  ```

- When the server hosts an APK, open `https://<your-server>/app.apk` in the phone's browser to download it. The **连接手机** (Connect a phone) page of the web UI also shows this download button.

The APK the server offers is the file `live-record.apk` in the first tenant's data directory (`server/alldayrec/routes_pages.py`). In a Docker setup that follows the quickstart, that is `data/main/live-record.apk`. The app compares this file's version number with its own and offers the update.

### iOS

Install [AllDayRec from the App Store](https://apps.apple.com/app/id6838781769).

The app isn't offered in mainland China or the EU for now, so Apple IDs from there can't find it. In that case build and install it from source with Xcode:

1. Copy `app/ios/Flutter/Signing.local.xcconfig.example` to `app/ios/Flutter/Signing.local.xcconfig`.
2. Fill in your Team ID (`DEVELOPMENT_TEAM`) there. The bundle id defaults to the author's; with another team, uncomment the `LR_TEST_ID` line and put in a suffix of your own.
3. Build the app in Xcode and install it on your iPhone.

An app you install with a free Apple ID stops opening after 7 days and has to be installed again; a paid developer account removes that limit.

## Connect to the server

1. In a browser on your computer, open the web UI at an address the phone can reach (see [Reach the server from a phone](./remote-access.md)), then open **连接手机** (`/connect`).
2. In the app, open **我的** (Me), tap the account card at the top, then **扫码连接** (Scan QR code), and scan the QR code on the web page. The app fills in and saves the server address and token for you. Before you sign in, the button is on the app's first page.

If scanning isn't convenient, fill in **服务器地址** (Server URL) and **Token** by hand on the same page, then tap **连接** (Connect).

## Next steps

- If you have a BLE recorder, [bind the recorder](./bind-recorder.md). If not, the app records the phone's mic directly.
- The app's settings are listed in [Web pages and app settings](../reference/web-and-app.md#app-settings).
