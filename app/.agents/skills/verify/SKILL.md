---
name: verify
description: Verification loop for app/ changes in AllDayRec (Flutter app and platform glue). Run static analysis, Dart tests, native host checks, simulator and device loops at the right tier (T0-T3) before pushing or updating a PR.
---

# App verification (`app/`)

Read the root `.agents/skills/verify/SKILL.md` first for the changed-file check, privacy scan, tier policy and the `with_lock` helper. The CI reference is `.github/workflows/app.yml`. Never install debug builds on a daily-use phone; use a dedicated test device.

## T0: fast static and Dart tests (every app change)

```bash
cd app
flutter pub get --enforce-lockfile   # first run or after a pubspec change
flutter analyze
flutter test -j 4
```

CI runs `flutter analyze` and `flutter test -j 4`. If the pub host is unreachable, use the host recorded in `pubspec.lock` with `PUB_HOSTED_URL`.

## T1: native host and protocol checks

Run when changing Swift protocol glue (`ios/Runner/Store.swift`, `DeviceLog.swift`, `Dfu.swift`, `SmpDfu.swift`, `Listen.swift`, `UploadQueue.swift`, `Bean.swift`, `BeanSync.swift`) or Android JVM code. These need no device.

`storecheck` is Foundation-only and runs on Linux or macOS (CI's `app` job runs it on `ubuntu-24.04`); `uploadcheck` uses CryptoKit to verify account ownership. `beancheck` uses CryptoKit/CommonCrypto and runs on macOS only (CI's `bean-check` job runs on `macos-15`):

```bash
cd app
swiftc -o "${TMPDIR:-/tmp}/storecheck" ios/Runner/Store.swift ios/Runner/DeviceLog.swift ios/Runner/Dfu.swift ios/Runner/Listen.swift ios/Runner/SmpDfu.swift "$PWD/ios/StoreCheck/main.swift" && "${TMPDIR:-/tmp}/storecheck"
# macOS only
swiftc -o "${TMPDIR:-/tmp}/uploadcheck" ios/Runner/UploadQueue.swift ios/Runner/Store.swift "$PWD/ios/UploadCheck/main.swift" && "${TMPDIR:-/tmp}/uploadcheck"
swiftc -o "${TMPDIR:-/tmp}/beancheck" ios/Runner/Bean.swift ios/Runner/BeanSync.swift ios/Runner/Store.swift "$PWD/ios/BeanCheck/main.swift" && "${TMPDIR:-/tmp}/beancheck"
# RecorderAuth.swift, TenantCertAuth.swift, Ownership.swift
swiftc -o "${TMPDIR:-/tmp}/certcheck" ios/Runner/RecorderAuth.swift ios/Runner/TenantCertAuth.swift ios/CertCheck/FakeBoard.swift "$PWD/ios/CertCheck/main.swift" && "${TMPDIR:-/tmp}/certcheck"
python3 ios/OwnershipClientCheck/check.py
```

Android JVM regressions (Linux or macOS with Android SDK and Flutter; set `ANDROID_HOME` and `FLUTTER_ROOT` first; the ignored `local.properties`, `gradlew`, and `gradle-wrapper.jar` are recreated here as in `.github/workflows/app.yml`):

```bash
cd app/android
printf 'sdk.dir=%s\nflutter.sdk=%s\n' "$ANDROID_HOME" "$FLUTTER_ROOT" > local.properties
cp "$FLUTTER_ROOT/bin/cache/artifacts/gradle_wrapper/gradlew" .
cp "$FLUTTER_ROOT/bin/cache/artifacts/gradle_wrapper/gradle/wrapper/gradle-wrapper.jar" gradle/wrapper/
for i in 1 2 3 4 5; do ./gradlew --version --no-daemon -q > /dev/null && break; [ "$i" = 5 ] && exit 1; sleep 30; done
./gradlew :app:testDebugUnitTest --no-daemon --max-workers=2 --no-parallel \
  '-Dorg.gradle.jvmargs=-Xmx1536m -XX:MaxMetaspaceSize=512m -XX:ReservedCodeCacheSize=128m' \
  -Dorg.gradle.vfs.watch=false -Pkotlin.compiler.execution.strategy=in-process
```

## T2: simulator or emulator runtime

Run when the change alters screens, navigation or platform UI behaviour and you need to see it. macOS only for the iOS simulator; take the `ios-sim` lock first.

```bash
cd app
with_lock ios-sim "flutter build ios --simulator" -- flutter build ios --simulator
# open a simulator and run the app on it (flutter run or simctl launch), check the changed screen, screenshot to a temp dir
```

For Android, use an emulator the same way. Do not commit screenshots or recordings to `main`.

## T3: device, hardware and heavy builds

Run when the change touches recording, Bluetooth/bean sync, background behaviour, firmware transfer or anything only a real device proves. These require macOS, Xcode, `flutter`, and (for `run.sh`/`uitest.sh`) `ffmpeg` with libopus, `cloudflared` and a dedicated test iPhone. Take the `ios-sim` lock for iOS builds and e2e runs, and nest a `device-<id>` lock when using a physical device:

```bash
LR_DEVICE=<id>
with_lock ios-sim "app device e2e" -- \
  with_lock "device-$LR_DEVICE" "iPhone e2e" -- \
  app/ios/e2e/run.sh --minutes 2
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

Full iPhone automation (dry run with `--fake`, or with a real board via `LR_NAME`); `LR_DEVICE` is required by `uitest.sh`, and add `--build` on the first run or after native/UI changes:

```bash
LR_DEVICE=<id> app/ios/e2e/uitest.sh --fake
LR_DEVICE=<id> app/ios/e2e/uitest.sh --build --fake
```

Heavy release builds (`flutter build ios --release`, `flutter build apk`): take a lock, and prefer CI for Android. Never write real device IDs, tokens or serials into the repository, a PR or a commit.

## Report

State the exact commands run, pass/fail counts, the highest tier reached, and every tier not run and why (for example: no simulator on this OS, no dedicated test phone, needs a physical recorder). Leave unrun tiers to CI or the owner honestly.
