# AllDayRec Launcher — Third-Party Notices

AllDayRec Launcher itself is licensed under the MIT License (see repository root `LICENSE`).

## Bundled at Packaging Time (Not Committed to Git)

To keep the Git repository free of large platform binaries, release packaging scripts (`launcher/scripts/fetch_ffmpeg_macos.sh` and `launcher/scripts/package_macos.sh`) stage and verify FFmpeg into the `.app` bundle (`Contents/Resources/bin/ffmpeg`) along with this notice file and `licenses/FFMPEG_LICENSE.txt`:

| Component | Usage | License | Source / Upstream |
|---|---|---|---|
| **FFmpeg** | Child-process audio decoding invoked by the local `alldayrec` server | LGPL-2.1-or-later (or GPL-2.0-or-later depending on packaged build flags; verify via `ffmpeg -L`) | https://ffmpeg.org/ |

### Release Packaging Compliance Checklist
1. Prefer an **LGPL-only** static build of FFmpeg (`--disable-gpl --disable-nonfree`) when distributing official macOS/Windows installers.
2. Always embed `THIRD_PARTY_NOTICES.md` and `licenses/FFMPEG_LICENSE.txt` inside `Contents/Resources/licenses/` (automated by `package_macos.sh`).
3. Record the exact FFmpeg version, upstream download URL, SHA-256 checksum, and `ffmpeg -version` output in the GitHub Release notes.

## Flutter & Dart Dependencies

All Dart/Flutter packages declared in `launcher/pubspec.lock` (`flutter`, `cupertino_icons`, `crypto`, `http`, `path`) are licensed under BSD-3-Clause / MIT terms and are also accessible at runtime via the launcher's **「开源许可」** dialog.
