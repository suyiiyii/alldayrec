# AllDayRec Desktop Launcher

Cross-platform Flutter desktop launcher for AllDayRec (macOS and Windows native hosts).

It manages the local AllDayRec server lifecycle, menu bar / system tray presence, phone pairing approvals, and safe updates — without embedding a browser (all web pages open in the user's own default browser).

## Architecture

```text
launcher/
├── lib/
│   ├── main.dart                         # App bootstrap & DI wiring
│   ├── models/launcher_models.dart       # State, settings, pairing, release models
│   ├── platform/                         # Cross-platform OS abstractions
│   │   ├── desktop_host.dart             # Tray, Window, AutoStart, Sleep, Notification, Shell, Process hooks
│   │   ├── macos_desktop_host.dart       # macOS MethodChannel implementation
│   │   ├── windows_desktop_host.dart     # Windows MethodChannel implementation + WindowsHostUtils
│   │   └── desktop_host_factory.dart     # Runtime platform selector + test host
│   ├── services/
│   │   ├── port_probe.dart               # Port 8770 conflict detection (TCP + /api/health)
│   │   ├── server_supervisor.dart        # Process supervision, continuous health watch, backoff, 0600 rotated logs
│   │   ├── diagnostic_redactor.dart      # Allowlist-based AI diagnostic builder + strict redactor
│   │   ├── server_api_client.dart        # Loopback HTTP client (/api/health, /api/status, /api/pair/requests)
│   │   ├── pairing_controller.dart       # Pending pairing cards, 2-min TTL, OS notifications
│   │   ├── update_manager.dart           # Manual `launcher-v*` Releases check, fail-closed SHA-256, WAL-safe DB rollback
│   │   └── launcher_controller.dart      # UI + tray + sleep lock coordinator
│   └── ui/
│       ├── launcher_home_page.dart       # Minimal management console (setup wizard + running + pairing)
│       ├── logs_dialog.dart              # Sanitized log viewer + Copy to AI Agent
│       └── update_dialog.dart            # Manual update confirmation & progress dialog
├── macos/Runner/
│   ├── DesktopBridge.swift               # Native NSStatusItem, NSWindowDelegate, IOPMAssertion,
│   │                                     # SMAppService/LaunchAgent, UNUserNotificationCenter
│   ├── AppDelegate.swift                 # Close-to-tray + graceful termination
│   └── MainFlutterWindow.swift           # Window sizing & bridge registration
├── windows/runner/
│   ├── desktop_bridge.{h,cpp}            # Native Win32 tray (Shell_NotifyIconW), close-to-tray, Job Object
│   │                                     # (JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE), HKCU\...\Run, SetThreadExecutionState,
│   │                                     # allowlisted ShellExecuteW, non-blocking pairing alerts
│   ├── flutter_window.{h,cpp}            # Bridge wiring & top-level WndProc dispatch
│   └── main.cpp                          # Single-instance guard + 480x700 window bootstrap
├── scripts/
│   ├── fetch_ffmpeg_macos.sh             # Fetch/stage static macOS ffmpeg (SHA-256 + lipo + otool -L gate)
│   ├── package_macos.sh                  # Build AllDayRec.app + bundle standalone server + static ffmpeg + sign
│   ├── fetch_ffmpeg_windows.ps1          # Fetch/stage verified Windows ffmpeg.exe (SHA-256 check)
│   ├── package_windows.ps1               # Build Windows portable ZIP + optional Inno Setup installer + self-check
│   └── installer_windows.iss             # Inno Setup 6 per-user installer definition
├── licenses/FFMPEG_LICENSE.txt           # Bundled FFmpeg license notice
└── THIRD_PARTY_NOTICES.md                # Third-party notice manifest
```

## Server API Contract (`127.0.0.1:<port>`)

Aligned with `docs/PROTOCOLS.md` and the desktop setup/pairing server endpoints. The launcher reads the first tenant token from `<DATA_DIR>/tenants.json` in memory (never logged or copied) and attaches `Authorization: Bearer <token>` on loopback API calls when non-empty.

| Endpoint | Purpose | Notes |
|---|---|---|
| `GET /api/health` | Port 8770 conflict check, continuous startup watch & update readiness | Unauthenticated; `{"ok": true}` → `running`, `{"ok": true, "setup": true}` → `setupRequired` |
| `GET /api/status` | Version/commit, phone last connection time, pending recordings | Compatible with existing `main` payload; displays `—` instead of fake `0` when unavailable |
| `GET /api/pair/requests` | Poll pending LAN/Tailscale pairing requests | Returns `{"enabled": bool, "requests": [{"request_id", "device_name", "code", "remote_ip", "created_at", "expires_at"}]}`; graceful 404 on older servers |
| `POST /api/pair/requests/{request_id}/approve` | Approve phone pairing and deliver token | Sends `{"code": "<6-digits>"}` |
| `POST /api/pair/requests/{request_id}/reject` | Reject phone pairing | Rejects pending request |
| `http://127.0.0.1:<port>/setup#<session>` | First-run setup wizard in default browser | Parsed from stdout in memory only; redacted as `/setup#[REDACTED]` in logs |
| `http://127.0.0.1:<port>/` & `/connect` | "打开网页" / "连接手机" in default browser | Never embedded WebView |

## Updates & Release Tagging (`launcher-v*`)

- The updater queries `/releases` and **strictly filters to `launcher-v<major>.<minor>.<patch>`** tags, ignoring Android (`apk-v*`) and firmware (`firmware-*`) releases.
- Release assets must include a `SHA256SUMS.txt` file; missing or unreachable checksums fail closed and abort installation.
- Before installing, the updater stops the managed server (refusing to hot-copy while an external 8770 server is running), creates a SHA-256 verified backup of `live.db` and `tenants.json`, and on any installation or post-update health failure removes post-upgrade `-wal`/`-shm` sidecars before restoring the database byte-for-byte.

## Development & Verification

```bash
cd launcher
flutter pub get
flutter analyze
flutter test
```

### Packaging a Standalone macOS `AllDayRec.app` (Clean Mac Ready)

Both a **statically linked** macOS `ffmpeg` (linking only `/System/Library/*` and `/usr/lib/*` — **do not** use Homebrew's dynamically linked `ffmpeg`, which is rejected by `otool -L`) and the standalone Python server runtime (`Contents/Resources/server/alldayrec`, with built `web/` assets `static/dist/index.html`, locked `server/uv.lock` dependencies, and bundle-relative `venv/bin/python` symlinks verified after relocation) are bundled at packaging time without committing large binaries to Git:

Prerequisites: `flutter`, `uv`, `pnpm`, and `codesign`.

```bash
cd launcher
# 1. Stage a pinned static macOS ffmpeg archive with its SHA-256 checksum
./scripts/fetch_ffmpeg_macos.sh \
  --url "<pinned-static-macos-ffmpeg-url>" \
  --sha256 "<64-hex-sha256>" \
  --arch arm64

# 2. Build web/ + AllDayRec.app + bundle standalone server + static ffmpeg + notices + sign
#    (Add APPLE_SIGN_IDENTITY="Developer ID Application: ..." for hardened runtime + timestamp)
./scripts/package_macos.sh --release
```

For fast local UI-only dev builds where `server/` and `ffmpeg` are already available on your machine:

```bash
./scripts/package_macos.sh --debug --skip-ffmpeg --skip-server
```

## Packaging for Windows (Portable ZIP & Inno Setup)

Prerequisites on Windows 10/11 (x64): Visual Studio Build Tools (Desktop development with C++), Flutter 3.47.5, `uv`, `pnpm`, and optionally Inno Setup 6 (`ISCC.exe`) for `-BuildInstaller`.

```powershell
cd launcher
# 1. Stage a pinned Windows ffmpeg.exe archive with its SHA-256 checksum
.\scripts\fetch_ffmpeg_windows.ps1 `
  -Url "<pinned-windows-ffmpeg-zip-url>" `
  -Sha256 "<64-hex-sha256>"

# 2. Build web/ + Flutter Windows Release + relocatable standalone Python
#    (server\python\python.exe + server\site-packages, no pyvenv.cfg)
#    + ffmpeg.exe + strict relocation self-check + portable ZIP + SHA256SUMS.txt
#    (Add -BuildInstaller to also build AllDayRec-<ver>-windows-x64-setup.exe via Inno Setup)
.\scripts\package_windows.ps1 -Mode release
```

For fast local UI-only dev builds where `server/` and `ffmpeg.exe` are already on your `PATH`:

```powershell
.\scripts\package_windows.ps1 -Mode debug -SkipFfmpeg -SkipServer
```

### Windows Runtime & SmartScreen Notes

- **Data & Logs**: `%LOCALAPPDATA%\AllDayRec` (sanitized logs under `%LOCALAPPDATA%\AllDayRec\logs\launcher-server.log`). Windows updates are performed manually via GitHub Releases (back up `live.db` before upgrading; the launcher never stops a running server when auto-install is unsupported).
- **Process Tree Safety**: Managed server processes (`server\python\python.exe -m alldayrec`) are bound fail-closed to a Win32 Job Object configured with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`, preventing orphan `python.exe` processes on quit or crash and refusing raw PID kills on reused PIDs.
- **SmartScreen**: Unsigned open-source builds trigger Windows Defender SmartScreen on first run. Verify `SHA256SUMS.txt` with `Get-FileHash <file> -Algorithm SHA256`, then choose **More info -> Run anyway**.
