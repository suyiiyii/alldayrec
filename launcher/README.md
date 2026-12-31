# AllDayRec Desktop Launcher

Cross-platform Flutter desktop launcher for AllDayRec (macOS complete; platform interfaces ready for Windows).

It manages the local AllDayRec server lifecycle, menu bar / system tray presence, phone pairing approvals, and safe updates — without embedding a browser (all web pages open in the user's own default browser).

## Architecture

```text
launcher/
├── lib/
│   ├── main.dart                         # App bootstrap & DI wiring
│   ├── models/launcher_models.dart       # State, settings, pairing, release models
│   ├── platform/                         # Cross-platform OS abstractions
│   │   ├── desktop_host.dart             # Tray, Window, AutoStart, Sleep, Notification, Shell
│   │   ├── macos_desktop_host.dart       # macOS MethodChannel implementation
│   │   ├── windows_desktop_host.dart     # Windows MethodChannel stub/adapter (Wave 2)
│   │   └── desktop_host_factory.dart     # Runtime platform selector + test host
│   ├── services/
│   │   ├── port_probe.dart               # Port 8770 conflict detection (TCP + /api/health)
│   │   ├── server_supervisor.dart        # Child process supervision, backoff, log sanitization
│   │   ├── diagnostic_redactor.dart      # Strict scrubbing for "复制给 AI Agent"
│   │   ├── server_api_client.dart        # Loopback HTTP client (/api/health, /api/status, /api/pair/*)
│   │   ├── pairing_controller.dart       # Pending pairing cards, 2-min TTL, OS notifications
│   │   ├── update_manager.dart           # Manual GitHub Releases check, live.db backup & rollback
│   │   └── launcher_controller.dart      # UI + tray + sleep lock coordinator
│   └── ui/
│       ├── launcher_home_page.dart       # Minimal management console
│       ├── logs_dialog.dart              # Sanitized log viewer + Copy to AI Agent
│       └── update_dialog.dart            # Manual update confirmation & progress dialog
├── macos/Runner/
│   ├── DesktopBridge.swift               # Native NSStatusItem, NSWindowDelegate, IOPMAssertion,
│   │                                     # SMAppService/LaunchAgent, UNUserNotificationCenter
│   ├── AppDelegate.swift                 # Close-to-tray + graceful termination
│   └── MainFlutterWindow.swift           # Window sizing & bridge registration
├── scripts/
│   ├── fetch_ffmpeg_macos.sh             # Fetch/stage & SHA-256 verify ffmpeg (not committed)
│   └── package_macos.sh                  # Build AllDayRec.app + embed ffmpeg + licenses + sign
├── licenses/FFMPEG_LICENSE.txt           # Bundled FFmpeg license notice
└── THIRD_PARTY_NOTICES.md                # Third-party notice manifest
```

## Server API Contract (`127.0.0.1:<port>`)

The launcher reads the first tenant token from `<DATA_DIR>/tenants.json` in memory (never logged or copied) and attaches `Authorization: Bearer <token>` on loopback API calls when non-empty.

| Endpoint | Purpose | Notes |
|---|---|---|
| `GET /api/health` | Port 8770 conflict check & startup/update readiness | Unauthenticated; expects HTTP 200 `{"ok": true}` |
| `GET /api/status` | Version, phone last connection time, pending recordings | Compatible with existing `main` payload (`queued`, `devices`, `recorders`, `last_audio`, `commit`, `summaries_pending`) and optional `version`, `phone_last_connected_at`, `pending_recordings`, `setup_required`, `lan_enabled` |
| `GET /api/pair/pending` | Poll pending LAN/Tailscale pairing requests | Returns `{"requests": [{"id", "device_name", "code", "remote_ip", "created_at", "expires_at"}]}` (or top-level JSON list); graceful 404 fallback on older servers |
| `POST /api/pair/requests/{id}/approve` | Approve phone pairing and deliver token | Fallback on 404: `POST /api/pair/{id}/approve` |
| `POST /api/pair/requests/{id}/reject` | Reject phone pairing | Fallback on 404: `POST /api/pair/{id}/reject` |
| `http://127.0.0.1:<port>/` | "打开网页" in user's default browser | Never embedded WebView |
| `http://127.0.0.1:<port>/connect` | "连接手机" QR page in user's default browser | Never embedded WebView |

## Development & Verification

```bash
cd launcher
flutter pub get
flutter analyze
flutter test
flutter build macos --debug
```

### Packaging with Bundled `ffmpeg` (macOS)

```bash
cd launcher
./scripts/fetch_ffmpeg_macos.sh --from-local "$(which ffmpeg)"
./scripts/package_macos.sh --release
```

## Extending to Windows (Wave 2)

All Flutter UI, supervision, redaction, pairing, and backup/rollback logic are already OS-agnostic. Adding Windows support only requires:
1. Running `flutter create --platforms=windows .` inside `launcher/`.
2. Implementing the `com.alldayrec.launcher/desktop` MethodChannel in `launcher/windows/runner/` matching `WindowsDesktopHost` (`Shell_NotifyIconW`, `SetThreadExecutionState`, `HKCU\...\Run`, Windows Toast notifications).
3. Adding `scripts/fetch_ffmpeg_windows.ps1` and `scripts/package_windows.ps1`.
