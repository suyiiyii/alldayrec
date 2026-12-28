#!/usr/bin/env python3
"""Build an iOS Release bundle on GitHub-hosted CI with path-stripped symbols and host-path checks.

No Sentry org/project/token, telemetry URL, or Apple signing identifier is hardcoded here.
Telemetry defines and privacy-policy URL overrides are injected ONLY on GitHub-hosted CI
(`GITHUB_ACTIONS=true`, `RUNNER_ENVIRONMENT=github-hosted`) when secrets are configured.

Because Xcode assigns a fresh Mach-O UUID on every build/archive and `--no-codesign` artifacts
are not signed or distributed directly, symbol upload defaults to `--dry-run` (still running
the full `--check-host-paths` gate) unless `IOS_UPLOAD_SYMBOLS=true` is explicitly requested
for a signed archive distribution flow.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from telemetry_ci import (  # noqa: E402
    build_symbol_upload_cmd,
    collect_build_defines,
    is_github_hosted_ci,
    sanitized_build_env,
    validate_sentry_upload_env,
)

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "app"
SYMBOL_TOOL = APP / "tools/upload_telemetry_symbols.py"


def capture(command: list[str], **kwargs) -> str:
    return subprocess.check_output(command, text=True, **kwargs).strip()


def read_version() -> tuple[str, str]:
    match = re.search(
        r"^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+)\s*$",
        (APP / "pubspec.yaml").read_text(encoding="utf-8"),
        re.M,
    )
    if not match:
        raise SystemExit("pubspec.yaml must contain an explicit versionName+versionCode")
    return match.group(1), match.group(2)


def find_dsyms(release_dir: Path) -> list[Path]:
    if not release_dir.is_dir():
        return []
    return sorted(p for p in release_dir.glob("*.dSYM") if p.is_dir())


def upload_symbols_requested(env: dict[str, str] | os._Environ[str]) -> bool:
    """Return True only when live Sentry upload is explicitly enabled (off by default for --no-codesign)."""
    return env.get("IOS_UPLOAD_SYMBOLS", "").strip().lower() == "true"


def build() -> None:
    version, code = read_version()
    commit = capture(["git", "rev-parse", "HEAD"], cwd=ROOT)
    want_upload = upload_symbols_requested(os.environ)

    dart_defines, telemetry_flags = collect_build_defines(
        os.environ,
        default_channel="testflight",
        default_env="testflight",
        allow_injection=True,
    )
    sentry_upload_ready = validate_sentry_upload_env(
        os.environ,
        require_sentry=want_upload and telemetry_flags["has_sentry"],
    )

    # Lint PrivacyInfo.xcprivacy before building.
    subprocess.run(["plutil", "-lint", str(APP / "ios/Runner/PrivacyInfo.xcprivacy")], check=True)

    # Strip telemetry and Sentry credentials from flutter/Xcode build subprocesses.
    env = sanitized_build_env(os.environ, extra_strip_keys=("IOS_UPLOAD_SYMBOLS",))

    runner_temp = os.environ.get("RUNNER_TEMP") or tempfile.gettempdir()
    with tempfile.TemporaryDirectory(prefix="ios-symbols-", dir=runner_temp) as staging:
        dart_symbols = Path(staging) / "dart-symbols"
        dart_symbols.mkdir(parents=True, exist_ok=True)

        subprocess.run(["flutter", "pub", "get", "--enforce-lockfile"], cwd=APP, env=env, check=True)
        # Release.xcconfig applies -debug-prefix-map / -fdebug-prefix-map for SRCROOT,
        # FLUTTER_APPLICATION_PATH, and FLUTTER_ROOT so dSYM/DIF carry zero personal host paths.
        build_cmd = [
            "flutter", "build", "ios", "--release", "--no-codesign", "--no-pub",
            f"--split-debug-info={dart_symbols}",
            *dart_defines,
        ]
        subprocess.run(build_cmd, cwd=APP, env=env, check=True)

        release_dir = APP / "build/ios/Release-iphoneos"
        runner_app = release_dir / "Runner.app"
        if not runner_app.is_dir():
            raise SystemExit(f"Expected built app bundle at {runner_app}")
        bundled_privacy = runner_app / "PrivacyInfo.xcprivacy"
        if not bundled_privacy.is_file():
            raise SystemExit("Built Runner.app is missing PrivacyInfo.xcprivacy")
        subprocess.run(["plutil", "-lint", str(bundled_privacy)], check=True)

        dsyms = find_dsyms(release_dir)
        dart_symbol_inputs = [dart_symbols] if any(dart_symbols.rglob("*")) else []
        if not dsyms and not dart_symbol_inputs:
            raise SystemExit("Expected at least one iOS .dSYM or Dart symbol file from Release build")

        # Always run host-path leak gate; only upload live symbols when explicitly enabled for a
        # matched archive release (never upload orphan --no-codesign UUIDs to production Sentry).
        do_live_upload = bool(want_upload and telemetry_flags["has_sentry"] and sentry_upload_ready)
        upload_cmd = build_symbol_upload_cmd(
            SYMBOL_TOOL,
            dry_run=not do_live_upload,
            allow_github_runner_paths=is_github_hosted_ci(os.environ),
            ios_dsym=dsyms,
            dart_symbols=dart_symbol_inputs,
            python_executable=sys.executable,
        )
        subprocess.run(upload_cmd, cwd=ROOT, env=os.environ, check=True)

        output = ROOT / "dist/ios"
        if output.exists():
            shutil.rmtree(output)
        output.mkdir(parents=True, exist_ok=True)
        stem = f"alldayrec-ios-v{version}+{code}-{commit[:12]}"
        metadata = {
            "source_commit": commit,
            "version_name": version,
            "version_code": int(code),
            "telemetry_configured": telemetry_flags["telemetry_configured"],
            "privacy_url_overridden": telemetry_flags["has_privacy_url_override"],
            "dsyms_checked": [p.name for p in dsyms],
            "symbols_uploaded": do_live_upload,
        }
        metadata_path = output / f"{stem}.json"
        metadata_path.write_text(json.dumps(metadata, indent=2) + "\n", encoding="utf-8")
        digest = hashlib.sha256(metadata_path.read_bytes()).hexdigest()
        (output / "SHA256SUMS").write_text(f"{digest}  {metadata_path.name}\n", encoding="utf-8")


def check() -> None:
    read_version()
    want_upload = upload_symbols_requested(os.environ)
    _, telemetry_flags = collect_build_defines(
        os.environ,
        default_channel="testflight",
        default_env="testflight",
        allow_injection=True,
    )
    validate_sentry_upload_env(
        os.environ,
        require_sentry=want_upload and telemetry_flags["has_sentry"],
    )


if __name__ == "__main__":
    if sys.argv[1:] == ["--check"]:
        check()
    elif not sys.argv[1:]:
        build()
    else:
        raise SystemExit("Usage: ios-build.py [--check]")
