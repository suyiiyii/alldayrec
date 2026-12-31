# AllDayRec Launcher — Third-Party Notices

AllDayRec Launcher itself is licensed under the MIT License (see repository root `LICENSE`).

## Bundled at Packaging Time (Not Committed to Git)

To keep the Git repository free of large platform binaries, release packaging scripts (`launcher/scripts/fetch_ffmpeg_macos.sh` and `launcher/scripts/package_macos.sh`) stage and verify FFmpeg and the standalone Python server runtime into the `.app` bundle along with this notice file and `licenses/FFMPEG_LICENSE.txt`:

| Component | Usage | License | Source / Upstream |
|---|---|---|---|
| **FFmpeg** | Child-process audio decoding invoked by the local `alldayrec` server (`Contents/Resources/bin/ffmpeg`) | LGPL-2.1-or-later (preferred static LGPL build; verify via `ffmpeg -L`) | https://ffmpeg.org/ |
| **python-build-standalone** | Self-contained relocatable Python runtime bundled into `Contents/Resources/server/` | PSF-2.0 + bundled stdlib third-party licenses | https://github.com/astral-sh/python-build-standalone |

### Official Release Packaging Compliance Checklist
1. Bundle a **statically linked, LGPL-only** FFmpeg build (`otool -L` must show only `/System/Library/*` and `/usr/lib/*`; dynamically linked Homebrew builds are rejected by `fetch_ffmpeg_macos.sh` and `package_macos.sh`).
2. Before publishing the first official `launcher-v*` GitHub Release, include the full LGPL-2.1 (or GPL-2.0 if applicable) license text, exact FFmpeg version, upstream URL, SHA-256 checksum, and matching source offer in the release assets/notes.
3. Always attach a `SHA256SUMS.txt` asset covering every launcher zip/installer so the launcher's fail-closed updater can verify downloads.

## Flutter & Dart Dependencies

All Dart/Flutter packages declared in `launcher/pubspec.lock` (`flutter`, `cupertino_icons`, `crypto`, `http`, `path`) are licensed under BSD-3-Clause / MIT terms and are accessible at runtime via the launcher's **「开源许可」** dialog.
