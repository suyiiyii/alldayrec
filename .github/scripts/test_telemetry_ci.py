#!/usr/bin/env python3
"""Unit tests for GitHub-hosted CI telemetry build defines and symbol upload gates."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import sys
import unittest

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from telemetry_ci import (  # noqa: E402
    SENTRY_ENV_KEYS,
    TELEMETRY_SECRET_ENV_KEYS,
    build_symbol_upload_cmd,
    collect_build_defines,
    is_github_hosted_ci,
    sanitized_build_env,
    validate_sentry_upload_env,
)


def _load_script_module(filename: str, module_name: str):
    spec = importlib.util.spec_from_file_location(module_name, SCRIPT_DIR / filename)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _sample_dsn() -> str:
    # Build dynamically so repository static scanners see no literal email-like patterns.
    return "https://" + "0123456789abcdef" + "@" + "relay.example.invalid/1"


class TelemetryCiTests(unittest.TestCase):
    def test_only_github_hosted_ci_injects_defines(self) -> None:
        base = {
            "LR_TELEMETRY_DSN": _sample_dsn(),
            "LR_TELEMETRY_HEARTBEAT_URL": "https://relay.example.invalid/api/v1/heartbeat",
            "LR_PRIVACY_POLICY_URL": "https://docs.example.invalid/privacy",
        }
        for env in (
            base,
            {**base, "GITHUB_ACTIONS": "true", "RUNNER_ENVIRONMENT": "self-hosted"},
            {**base, "GITHUB_ACTIONS": "false", "RUNNER_ENVIRONMENT": "github-hosted"},
        ):
            self.assertFalse(is_github_hosted_ci(env))
            defines, flags = collect_build_defines(env, default_channel="github_apk", allow_injection=True)
            self.assertEqual(defines, [])
            self.assertFalse(flags["telemetry_configured"])
            self.assertFalse(flags["has_privacy_url_override"])

    def test_non_formal_build_stays_zero_telemetry_even_on_github_hosted(self) -> None:
        env = {
            "GITHUB_ACTIONS": "true",
            "RUNNER_ENVIRONMENT": "github-hosted",
            "LR_TELEMETRY_DSN": _sample_dsn(),
            "LR_PRIVACY_POLICY_URL": "https://docs.example.invalid/privacy",
        }
        self.assertTrue(is_github_hosted_ci(env))
        defines, flags = collect_build_defines(env, default_channel="github_apk", allow_injection=False)
        self.assertEqual(defines, [])
        self.assertFalse(flags["telemetry_configured"])

    def test_empty_secrets_stay_zero_telemetry(self) -> None:
        env = {"GITHUB_ACTIONS": "true", "RUNNER_ENVIRONMENT": "github-hosted"}
        defines, flags = collect_build_defines(env, default_channel="github_apk", allow_injection=True)
        self.assertEqual(defines, [])
        self.assertFalse(flags["telemetry_configured"])
        self.assertFalse(flags["has_sentry"])
        self.assertFalse(flags["has_heartbeat"])
        self.assertFalse(flags["has_privacy_url_override"])

    def test_formal_github_hosted_injects_telemetry_and_privacy_urls(self) -> None:
        dsn = _sample_dsn()
        env = {
            "GITHUB_ACTIONS": "true",
            "RUNNER_ENVIRONMENT": "github-hosted",
            "LR_TELEMETRY_DSN": dsn,
            "LR_TELEMETRY_HEARTBEAT_URL": "https://relay.example.invalid/api/v1/heartbeat",
            "LR_PRIVACY_POLICY_URL": "https://docs.example.invalid/privacy",
            "LR_PRIVACY_POLICY_URL_ZH": "https://docs.example.invalid/privacy-zh",
            "LR_PRIVACY_POLICY_URL_EN": "https://docs.example.invalid/privacy-en",
        }
        defines, flags = collect_build_defines(env, default_channel="github_apk", allow_injection=True)
        self.assertEqual(
            defines,
            [
                f"--dart-define=LR_TELEMETRY_DSN={dsn}",
                "--dart-define=LR_TELEMETRY_HEARTBEAT_URL=https://relay.example.invalid/api/v1/heartbeat",
                "--dart-define=LR_TELEMETRY_CHANNEL=github_apk",
                "--dart-define=LR_TELEMETRY_ENV=production",
                "--dart-define=LR_PRIVACY_POLICY_URL=https://docs.example.invalid/privacy",
                "--dart-define=LR_PRIVACY_POLICY_URL_ZH=https://docs.example.invalid/privacy-zh",
                "--dart-define=LR_PRIVACY_POLICY_URL_EN=https://docs.example.invalid/privacy-en",
            ],
        )
        self.assertTrue(flags["telemetry_configured"])
        self.assertTrue(flags["has_sentry"])
        self.assertTrue(flags["has_heartbeat"])
        self.assertTrue(flags["has_privacy_url_override"])

    def test_rejects_test_mode_in_formal_builds(self) -> None:
        env = {
            "GITHUB_ACTIONS": "true",
            "RUNNER_ENVIRONMENT": "github-hosted",
            "LR_TELEMETRY_TEST_MODE": "true",
        }
        with self.assertRaises(SystemExit):
            collect_build_defines(env, default_channel="testflight", allow_injection=True)

    def test_rejects_invalid_channel_or_url(self) -> None:
        base = {"GITHUB_ACTIONS": "true", "RUNNER_ENVIRONMENT": "github-hosted"}
        with self.assertRaises(SystemExit):
            collect_build_defines(
                {**base, "LR_TELEMETRY_DSN": _sample_dsn(), "LR_TELEMETRY_CHANNEL": "invalid"},
                default_channel="github_apk",
                allow_injection=True,
            )
        for bad_url in (
            "javascript:alert(1)",
            "https://:80/privacy",
            "https:///privacy",
            "https://docs.example.invalid/privacy policy",
            "https://docs.example.invalid/\tprivacy",
        ):
            with self.assertRaises(SystemExit, msg=f"Expected rejection for {bad_url!r}"):
                collect_build_defines(
                    {**base, "LR_PRIVACY_POLICY_URL": bad_url},
                    default_channel="github_apk",
                    allow_injection=True,
                )

    def test_sentry_upload_env_fails_closed_when_dsn_requires_it(self) -> None:
        self.assertFalse(validate_sentry_upload_env({}, require_sentry=False))
        with self.assertRaises(SystemExit):
            validate_sentry_upload_env({"SENTRY_ORG": "demo"}, require_sentry=True)
        complete = {
            "SENTRY_ORG": "demo-org",
            "SENTRY_PROJECT": "demo-proj",
            "SENTRY_AUTH_TOKEN": "demo",
            "SENTRY_URL": "https://us.sentry.io",
        }
        self.assertTrue(validate_sentry_upload_env(complete, require_sentry=True))

    def test_sanitized_build_env_strips_telemetry_and_sentry_secrets(self) -> None:
        raw = {
            "PATH": "/usr/bin",
            "PUB_HOSTED_URL": "https://pub.flutter-io.cn",
            **{k: "val" for k in TELEMETRY_SECRET_ENV_KEYS},
            **{k: "val" for k in SENTRY_ENV_KEYS},
            "EXTRA_SECRET": "val",
        }
        clean = sanitized_build_env(raw, extra_strip_keys=("EXTRA_SECRET",))
        self.assertEqual(clean["PATH"], "/usr/bin")
        self.assertEqual(clean["PUB_HOSTED_URL"], "https://pub.flutter-io.cn")
        for key in (*TELEMETRY_SECRET_ENV_KEYS, *SENTRY_ENV_KEYS, "EXTRA_SECRET"):
            self.assertNotIn(key, clean)

    def test_symbol_upload_cmd_checks_host_paths_and_runner_flag(self) -> None:
        cmd_local = build_symbol_upload_cmd(
            Path("app/tools/upload_telemetry_symbols.py"),
            dry_run=True,
            allow_github_runner_paths=False,
            ios_dsym=[Path("Runner.app.dSYM")],
            dart_symbols=[Path("dart-symbols")],
            android_mapping=Path("mapping.txt"),
            apk=Path("app-release.apk"),
            python_executable="python3",
        )
        self.assertIn("--check-host-paths", cmd_local)
        self.assertNotIn("--allow-github-runner-paths", cmd_local)
        self.assertIn("--dry-run", cmd_local)
        self.assertIn("--ios-dsym", cmd_local)
        self.assertIn("--dart-symbols", cmd_local)
        self.assertIn("--android-mapping", cmd_local)
        self.assertIn("--apk", cmd_local)

        cmd_ci = build_symbol_upload_cmd(
            Path("app/tools/upload_telemetry_symbols.py"),
            dry_run=False,
            allow_github_runner_paths=True,
            dart_symbols=[Path("dart-symbols")],
            python_executable="python3",
        )
        self.assertIn("--check-host-paths", cmd_ci)
        self.assertIn("--allow-github-runner-paths", cmd_ci)
        self.assertNotIn("--dry-run", cmd_ci)

    def test_ios_build_defaults_to_dry_run_for_no_codesign(self) -> None:
        ios_build = _load_script_module("ios-build.py", "ios_build_mod")
        self.assertFalse(ios_build.upload_symbols_requested({}))
        self.assertFalse(ios_build.upload_symbols_requested({"IOS_UPLOAD_SYMBOLS": "false"}))
        self.assertTrue(ios_build.upload_symbols_requested({"IOS_UPLOAD_SYMBOLS": "true"}))


if __name__ == "__main__":
    unittest.main()
