#!/usr/bin/env python3
"""Shared GitHub-hosted CI helpers for optional 1.8.0 telemetry defines and symbol uploads.

Strictly zero Sentry org, project, DSN, or token is hardcoded here.
Telemetry endpoints and privacy-policy URL overrides are injected ONLY when:
  1. Running on GitHub-hosted CI (`GITHUB_ACTIONS=true` and `RUNNER_ENVIRONMENT=github-hosted`),
  2. The caller explicitly enables injection (e.g. a formal release build), AND
  3. The corresponding secrets are non-empty in the environment.
"""

from __future__ import annotations

import os
from pathlib import Path
import re
from typing import Mapping
from urllib.parse import urlparse

ALLOWED_CHANNELS = frozenset({"app_store", "google_play", "github_apk", "testflight"})
ENV_RE = re.compile(r"^[a-z0-9_-]{1,24}$")

TELEMETRY_SECRET_ENV_KEYS = (
    "LR_TELEMETRY_DSN",
    "LR_TELEMETRY_HEARTBEAT_URL",
    "LR_TELEMETRY_CHANNEL",
    "LR_TELEMETRY_ENV",
    "LR_PRIVACY_POLICY_URL",
    "LR_PRIVACY_POLICY_URL_ZH",
    "LR_PRIVACY_POLICY_URL_EN",
)

SENTRY_ENV_KEYS = (
    "SENTRY_URL",
    "SENTRY_ORG",
    "SENTRY_PROJECT",
    "SENTRY_AUTH_TOKEN",
)


def is_github_hosted_ci(env: Mapping[str, str]) -> bool:
    """Return True only on GitHub-hosted Actions runners (never local dev or self-hosted)."""
    return (
        env.get("GITHUB_ACTIONS", "").strip().lower() == "true"
        and env.get("RUNNER_ENVIRONMENT", "").strip().lower() == "github-hosted"
    )


def sanitized_build_env(env: Mapping[str, str], *, extra_strip_keys: tuple[str, ...] = ()) -> dict[str, str]:
    """Return a copy of `env` with telemetry and Sentry secrets stripped for build subprocesses.

    Prevents third-party build tools (`flutter pub get`, Gradle, Xcode) from observing
    telemetry endpoints or `SENTRY_AUTH_TOKEN`; only `upload_telemetry_symbols.py` receives
    the original environment.
    """
    clean = dict(env)
    for key in (*TELEMETRY_SECRET_ENV_KEYS, *SENTRY_ENV_KEYS, *extra_strip_keys):
        clean.pop(key, None)
    return clean


def _validate_http_url(name: str, raw: str) -> str:
    value = raw.strip()
    if not value or re.search(r"\s", value):
        raise SystemExit(f"{name} must be a valid http(s) URL without whitespace")
    parsed = urlparse(value)
    if parsed.scheme not in ("https", "http") or not parsed.hostname:
        raise SystemExit(f"{name} must be a valid http(s) URL")
    return value


def collect_build_defines(
    env: Mapping[str, str],
    *,
    default_channel: str,
    default_env: str = "production",
    allow_injection: bool,
) -> tuple[list[str], dict[str, bool]]:
    """Build `--dart-define=...` arguments from CI environment without echoing secrets.

    Returns `(dart_define_args, status_flags)` where `status_flags` contains booleans only.
    """
    if default_channel not in ALLOWED_CHANNELS:
        raise ValueError(f"Unsupported default channel: {default_channel!r}")
    if not ENV_RE.fullmatch(default_env):
        raise ValueError(f"Unsupported default environment: {default_env!r}")

    test_mode = env.get("LR_TELEMETRY_TEST_MODE", "").strip().lower()
    if allow_injection and test_mode in ("1", "true", "yes"):
        raise SystemExit("LR_TELEMETRY_TEST_MODE must remain disabled in release builds")

    empty_flags = {
        "telemetry_configured": False,
        "has_sentry": False,
        "has_heartbeat": False,
        "has_privacy_url_override": False,
    }
    if not allow_injection or not is_github_hosted_ci(env):
        return [], empty_flags

    dsn = env.get("LR_TELEMETRY_DSN", "").strip()
    heartbeat_url = env.get("LR_TELEMETRY_HEARTBEAT_URL", "").strip()
    defines: list[str] = []

    if dsn:
        _validate_http_url("LR_TELEMETRY_DSN", dsn)
        defines.append(f"--dart-define=LR_TELEMETRY_DSN={dsn}")
    if heartbeat_url:
        _validate_http_url("LR_TELEMETRY_HEARTBEAT_URL", heartbeat_url)
        defines.append(f"--dart-define=LR_TELEMETRY_HEARTBEAT_URL={heartbeat_url}")

    telemetry_configured = bool(dsn or heartbeat_url)
    if telemetry_configured:
        channel = env.get("LR_TELEMETRY_CHANNEL", "").strip() or default_channel
        if channel not in ALLOWED_CHANNELS:
            raise SystemExit(f"LR_TELEMETRY_CHANNEL must be one of {sorted(ALLOWED_CHANNELS)}")
        telemetry_env = env.get("LR_TELEMETRY_ENV", "").strip() or default_env
        if not ENV_RE.fullmatch(telemetry_env):
            raise SystemExit("LR_TELEMETRY_ENV must match ^[a-z0-9_-]{1,24}$")
        defines.append(f"--dart-define=LR_TELEMETRY_CHANNEL={channel}")
        defines.append(f"--dart-define=LR_TELEMETRY_ENV={telemetry_env}")

    has_privacy_override = False
    for key in ("LR_PRIVACY_POLICY_URL", "LR_PRIVACY_POLICY_URL_ZH", "LR_PRIVACY_POLICY_URL_EN"):
        raw = env.get(key, "").strip()
        if raw:
            valid = _validate_http_url(key, raw)
            defines.append(f"--dart-define={key}={valid}")
            has_privacy_override = True

    return defines, {
        "telemetry_configured": telemetry_configured,
        "has_sentry": bool(dsn),
        "has_heartbeat": bool(heartbeat_url),
        "has_privacy_url_override": has_privacy_override,
    }


def validate_sentry_upload_env(env: Mapping[str, str], *, require_sentry: bool) -> bool:
    """Return True when Sentry symbol upload credentials are complete.

    Fails closed when `require_sentry=True` (a release will upload symbols for an injected
    `LR_TELEMETRY_DSN`) and any required upload credential is missing, so symbols are always
    uploaded before release.
    """
    missing = [k for k in ("SENTRY_ORG", "SENTRY_PROJECT", "SENTRY_AUTH_TOKEN") if not env.get(k, "").strip()]
    if not missing:
        sentry_url = env.get("SENTRY_URL", "").strip()
        if sentry_url:
            _validate_http_url("SENTRY_URL", sentry_url)
        return True
    if require_sentry:
        raise SystemExit(
            "LR_TELEMETRY_DSN is configured for this release, so Sentry symbol upload secrets "
            f"must be set before publishing (missing: {', '.join(missing)})"
        )
    return False


def build_symbol_upload_cmd(
    tool_script: Path,
    *,
    dry_run: bool,
    allow_github_runner_paths: bool = False,
    ios_dsym: list[Path] | None = None,
    android_native_libs: list[Path] | None = None,
    dart_symbols: list[Path] | None = None,
    android_mapping: Path | None = None,
    apk: Path | None = None,
    python_executable: str | None = None,
) -> list[str]:
    """Assemble an `upload_telemetry_symbols.py` invocation with `--check-host-paths` always on."""
    cmd = [python_executable or os.environ.get("PYTHON", "python3"), str(tool_script), "--check-host-paths"]
    if allow_github_runner_paths:
        cmd.append("--allow-github-runner-paths")
    if dry_run:
        cmd.append("--dry-run")
    for p in ios_dsym or []:
        cmd.extend(["--ios-dsym", str(p)])
    for p in android_native_libs or []:
        cmd.extend(["--android-native-libs", str(p)])
    for p in dart_symbols or []:
        cmd.extend(["--dart-symbols", str(p)])
    if android_mapping is not None:
        cmd.extend(["--android-mapping", str(android_mapping)])
    if apk is not None:
        cmd.extend(["--apk", str(apk)])
    return cmd
