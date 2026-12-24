---
name: verify
description: Verification loop for app/ changes in AllDayRec (Flutter app and platform glue). Run static analysis, Dart tests, native host checks, simulator and device loops at the right tier (T0-T3) before pushing or updating a PR.
---

# App verification (`app/`)

Read the root `.agents/skills/verify/SKILL.md` first for the changed-file check, privacy scan, tier policy and the `flock` helper. The CI reference is `.github/workflows/app.yml`. Never install debug builds on a daily-use phone; use a dedicated test device.

## T0: fast static and Dart tests (every app change)

```bash
cd app
flutter pub get --enforce-lockfile   # first run or after a pubspec change
flutter analyze
flutter test -j 4
```

CI runs `flutter analyze` and `flutter test -j 4`. If the pub host is unreachable, use the host recorded in `pubspec.lock` with `PUB_HOSTED_URL`.

## T1: native host and protocol checks

Run when changing Swift protocol glue (`ios/Runner/Store.swift`, `DeviceLog.swift`, `Dfu.swift`, `Listen.swift`, `Bean.swift`) or Android JVM code. These need no device.

macOS (matches the `app` and `bean-check` jobs in CI):

```bash
cd app
swiftc -o "$TMPDIR/storecheck" ios/Runner/Store.swift ios/Runner/DeviceLog.swift ios/Runner/Dfu.swift ios/Runner/Listen.swift "$PWD/ios/StoreCheck/main.swift" && "$TMPDIR/storecheck"
swiftc -o "$TMPDIR/beancheck" ios/Runner/Bean.swift ios/Runner/Store.swift "$PWD/ios/BeanCheck/main.swift" && "$TMPDIR/beancheck"
```

Android JVM regressions (Linux or macOS with Android SDK and Flutter; run the "Android JVM regression tests" step in `.github/workflows/app.yml`, which writes `local.properties`, copies Flutter's Gradle wrapper and runs the unit tests without signing):

```bash
cd app/android
./gradlew :app:testDebugUnitTest --no-daemon --max-workers=2 --no-parallel
```

## T2: simulator or emulator runtime

Run when the change alters screens, navigation or platform UI behaviour and you need to see it. macOS only for the iOS simulator; take the `ios-sim` lock first.

```bash
lock ios-sim "flutter build ios --simulator"
cd app
flutter build ios --simulator
# open a simulator and run the app on it (flutter run or simctl launch), check the changed screen, screenshot to a temp dir
```

For Android, use an emulator the same way. Do not commit screenshots or recordings to `main`.

## T3: device, hardware and heavy builds

Run when the change touches recording, Bluetooth/bean sync, background behaviour, firmware transfer or anything only a real device proves. These require macOS, Xcode, `flutter`, and (for `run.sh`/`uitest.sh`) `ffmpeg` with libopus, `cloudflared` and a dedicated test iPhone. Take the `ios-sim` lock for iOS builds and e2e runs, and a `device-<id>` lock when using a physical device:

```bash
lock ios-sim "app device e2e"
```

App debug interface over USB (enable the debug interface on the phone first; restore flags when done):

```bash
python3 app/tools/appdebug.py --ios --token <phone_token> state
python3 app/tools/appdebug.py --ios --token <phone_token> run scenario.json
# --android uses adb forward instead of iproxy
```

iOS BLE recorder end-to-end without a board (this Mac plays the recorder):

```bash
app/ios/e2e/run.sh --minutes 2
```

Full iPhone automation (dry run with `--fake`, or with a real board via `LR_NAME`):

```bash
app/ios/e2e/uitest.sh --fake
```

Heavy release builds (`flutter build ios --release`, `flutter build apk`): take a lock, and prefer CI for Android. Never write real device IDs, tokens or serials into the repository, a PR or a commit.

## Report

State the exact commands run, pass/fail counts, the highest tier reached, and every tier not run and why (for example: no simulator on this OS, no dedicated test phone, needs a physical recorder). Leave unrun tiers to CI or the owner honestly.
