#!/usr/bin/env python3
"""Run AllDayRec telemetry fake-ingest verification scenarios on Android emulator or iOS simulator.

Covers all 6 required scenarios against a local 127.0.0.1 fake ingest server:
  1. preconsent       - onboarding checkbox checked by default, user has not confirmed -> 0 requests
  2. consent-accept   - user confirms with checkbox checked + canary Dart/native/log/metric + heartbeat
  3. consent-decline  - user unchecks and confirms -> 0 requests
  4. settings-disable - enabled then turned off in Settings -> 0 requests after disable
  5. dart-crash       - uncaught FlutterError with canary poison -> 1 sanitized event
  6. native-crash     - native crash (Java on Android; NSException + SIGSEGV on iOS) + flush-only

Usage:
  # Android emulator (uses adb reverse tcp:9000 tcp:9000):
  python3 app/tools/run_telemetry_fake_ingest.py --platform android --out /tmp/telemetry-e2e-android

  # iOS simulator (macOS with Xcode & booted simulator):
  python3 app/tools/run_telemetry_fake_ingest.py --platform ios --out /tmp/telemetry-e2e-ios
"""

from __future__ import annotations

import argparse
import gzip
import http.server
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP_DIR = ROOT / "app"

ALLOWED_EVENT_KEYS = {
    "event_id",
    "timestamp",
    "platform",
    "level",
    "release",
    "dist",
    "tags",
    "exception",
    "debug_meta",
}
ALLOWED_ITEM_TYPES = {"event"}
ALLOWED_HEARTBEAT_KEYS = {
    "schema_version",
    "event_type",
    "utc_date",
    "report_id",
    "daily_ephemeral_id",
    "app_version",
    "build_number",
    "platform",
    "os_major",
    "channel",
    "device_ram_tier",
    "cpu_cores_bucket",
    "run_mode",
    "asr_mode",
    "asr_preset_type",
    "llm_enabled",
    "llm_preset_type",
    "llm_feature_mask",
    "has_hardware_bean",
    "model_load_ms_p50",
    "model_load_ms_p95",
    "asr_local_rtf_p50",
    "asr_local_rtf_p95",
    "asr_local_segments_bucket",
    "asr_external_err_counts",
    "diarization_counts",
    "queue_backlog_max_bucket",
    "mem_peak_mb_bucket",
    "thermal_peak",
    "battery_drain_pct_hr_bucket",
    "rec_interrupt_counts",
    "exit_reason_counts",
}
DEFAULT_CANARIES = [
    "-".join(["sk", "canary", "secret", "7f3a9b2c"]),
    "canary-owner-home",
    "canary-person-lin",
    "selfhosted.canary.invalid",
    "canary-breadcrumb-msg",
    "canary-tag-value",
    "canary-extra-value",
    "canary-context-value",
    "canary-exception-message",
    "canary-log-message",
    "canary-metric-key",
    "canary-user-id",
    "canary-dsn-token",
    "canary-app-path",
    "canary-replay",
]
ABS_PATH_RE = re.compile(
    r"(?:^|[\"'\s:=,(])(/(?:Users|private|var|data|opt|tmp|System|Library|Applications)/[^\"'\s,)]*)"
)


class _FakeIngestHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "FakeTelemetryIngest/1.0"

    def log_message(self, fmt, *args):
        pass

    def _record(self, body: bytes) -> int:
        meta = {
            "received_at": time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime()),
            "epoch": time.time(),
            "method": self.command,
            "path": self.path,
            "headers": {k.lower(): v for k, v in self.headers.items()},
            "content_length": len(body),
            "client_address": self.client_address[0],
        }
        with self.server.lock:
            idx = self.server.next_index
            self.server.next_index += 1
            stem = Path(self.server.outdir) / f"{idx:04d}"
            stem.with_suffix(".body").write_bytes(body)
            meta["index"] = idx
            meta["body_file"] = stem.with_suffix(".body").name
            with (Path(self.server.outdir) / "index.jsonl").open("a", encoding="utf-8") as f:
                f.write(json.dumps(meta, ensure_ascii=False) + "\n")
        return idx

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0") or "0")
        if length < 0 or length > 20 * 1024 * 1024:
            self.send_response(413)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        body = self.rfile.read(length)
        idx = self._record(body)
        if self.path.startswith("/api/v1/heartbeat"):
            self.send_response(204)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        resp = json.dumps({"id": f"fake-{idx:04d}"}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(resp)))
        self.end_headers()
        self.wfile.write(resp)

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/__stats":
            with self.server.lock:
                count = self.server.next_index
            resp = json.dumps({"requests": count}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(resp)))
            self.end_headers()
            self.wfile.write(resp)
            return
        self.send_response(404)
        self.send_header("Content-Length", "0")
        self.end_headers()


class _FakeIngestServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def start_ingest(outdir: Path, port: int) -> tuple[_FakeIngestServer, threading.Thread]:
    if outdir.exists():
        shutil.rmtree(outdir)
    outdir.mkdir(parents=True, exist_ok=True)
    srv = _FakeIngestServer(("127.0.0.1", port), _FakeIngestHandler)
    srv.outdir = str(outdir)
    srv.next_index = 0
    srv.lock = threading.Lock()
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    return srv, t


def parse_envelope(raw: bytes, headers: dict) -> tuple[dict, list[tuple[dict, str, bytes]], bytes]:
    body = raw
    enc = (headers.get("content-encoding") or "").lower()
    if "gzip" in enc:
        body = gzip.decompress(raw)
    nl = body.find(b"\n")
    if nl < 0:
        raise ValueError("missing envelope header newline")
    env_header = json.loads(body[:nl].decode("utf-8"))
    pos = nl + 1
    items = []
    while pos < len(body):
        if body[pos : pos + 1] in (b"\n", b"\r"):
            pos += 1
            continue
        nl = body.find(b"\n", pos)
        if nl < 0:
            break
        item_header = json.loads(body[pos:nl].decode("utf-8"))
        pos = nl + 1
        item_type = item_header.get("type", "event")
        length = item_header.get("length")
        if length is None:
            nxt = body.find(b"\n", pos)
            if nxt < 0:
                payload = body[pos:]
                pos = len(body)
            else:
                payload = body[pos:nxt]
                pos = nxt + 1
        else:
            payload = body[pos : pos + length]
            pos += length
            if body[pos : pos + 1] == b"\n":
                pos += 1
        items.append((item_header, item_type, payload))
    return env_header, items, body


def scan_canaries(text: str) -> list[str]:
    low = text.lower()
    hits = [c for c in DEFAULT_CANARIES if c.lower() in low]
    if "canary" in low and not hits:
        hits.append("<generic:canary>")
    return hits


def analyze_captures(capdir: Path, json_out: Path) -> dict:
    idx_path = capdir / "index.jsonl"
    entries = []
    if idx_path.exists():
        for line in idx_path.read_text(encoding="utf-8").splitlines():
            if line.strip():
                entries.append(json.loads(line))

    requests_out = []
    all_canaries: list[str] = []
    forbidden_items: list[str] = []
    forbidden_event_types: list[str] = []
    extra_keys_union: set[str] = set()
    observed_event_keys: list[list[str]] = []
    abs_paths: list[str] = []
    empty_contexts = 0
    testflight_ephemeral_violations = 0
    heartbeat_count = 0
    heartbeat_errors: list[str] = []
    sentry_envelope_count = 0

    for e in entries:
        raw = (capdir / e["body_file"]).read_bytes()
        headers = e.get("headers", {})
        path = e.get("path", "")
        rec = {
            "index": e["index"],
            "path": path,
            "method": e.get("method"),
            "received_at": e.get("received_at"),
            "epoch": e.get("epoch"),
        }
        if path.startswith("/api/v1/heartbeat"):
            heartbeat_count += 1
            text = raw.decode("utf-8", errors="replace")
            c_hits = scan_canaries(text)
            all_canaries.extend(c_hits)
            hb_errs = []
            try:
                hb = json.loads(text)
            except Exception as exc:
                hb_errs.append(f"invalid_json:{exc}")
                hb = None
            if isinstance(hb, dict):
                extra = sorted(set(hb.keys()) - ALLOWED_HEARTBEAT_KEYS)
                if extra:
                    hb_errs.append(f"extra_keys:{extra}")
                if hb.get("channel") == "testflight" and hb.get("daily_ephemeral_id") is not None:
                    testflight_ephemeral_violations += 1
                    hb_errs.append("testflight_has_daily_ephemeral_id")
                p_hits = ABS_PATH_RE.findall(text)
                if p_hits:
                    abs_paths.extend(p_hits)
                rec["heartbeat_keys"] = sorted(hb.keys())
                rec["channel"] = hb.get("channel")
                rec["daily_ephemeral_id"] = hb.get("daily_ephemeral_id")
            heartbeat_errors.extend(hb_errs)
            rec["kind"] = "heartbeat"
            rec["canary_hits"] = c_hits
            rec["errors"] = hb_errs
        else:
            sentry_envelope_count += 1
            rec["kind"] = "sentry_envelope"
            a = {
                "body_bytes": len(raw),
                "content_encoding": headers.get("content-encoding"),
                "parse_error": None,
                "items": [],
                "event_keys": None,
                "extra_event_keys": [],
                "forbidden_item_types": [],
                "forbidden_event_types": [],
                "canary_hits": [],
                "abs_path_hits": [],
                "empty_contexts_present": False,
                "testflight_ephemeral_violation": False,
            }
            try:
                env_header, items, body = parse_envelope(raw, headers)
                a["envelope_header_keys"] = sorted(env_header.keys())
                text_blob = body.decode("utf-8", errors="replace")
                a["canary_hits"] = scan_canaries(text_blob)
                all_canaries.extend(a["canary_hits"])
                for item_header, item_type, payload in items:
                    if item_type not in ALLOWED_ITEM_TYPES:
                        a["forbidden_item_types"].append(item_type)
                        forbidden_items.append(item_type)
                    item_info = {"type": item_type, "length": len(payload)}
                    try:
                        data = json.loads(payload.decode("utf-8"))
                    except Exception:
                        data = None
                    if item_type == "event" and isinstance(data, dict):
                        if data.get("contexts") == {}:
                            a["empty_contexts_present"] = True
                            empty_contexts += 1
                            data = {k: v for k, v in data.items() if k != "contexts"}
                        keys = sorted(data.keys())
                        item_info["event_keys"] = keys
                        a["event_keys"] = keys
                        observed_event_keys.append(keys)
                        extra = sorted(set(keys) - ALLOWED_EVENT_KEYS)
                        a["extra_event_keys"] = extra
                        extra_keys_union.update(extra)
                        etype = data.get("type", "error")
                        item_info["event_type"] = etype
                        if etype != "error":
                            a["forbidden_event_types"].append(etype)
                            forbidden_event_types.append(etype)
                        tags = data.get("tags") or {}
                        if isinstance(tags, dict) and tags.get("channel") == "testflight" and "daily_ephemeral_id" in tags:
                            a["testflight_ephemeral_violation"] = True
                            testflight_ephemeral_violations += 1
                        ev_text = json.dumps(data, ensure_ascii=False)
                        p_hits = ABS_PATH_RE.findall(ev_text)
                        if p_hits:
                            a["abs_path_hits"] = sorted(set(p_hits))[:20]
                            abs_paths.extend(a["abs_path_hits"])
                    a["items"].append(item_info)
            except Exception as exc:
                a["parse_error"] = str(exc)
            rec["analysis"] = a
        requests_out.append(rec)

    report = {
        "captures_dir": str(capdir.resolve()),
        "request_count": len(entries),
        "requests": requests_out,
        "summary": {
            "request_count": len(entries),
            "sentry_envelope_count": sentry_envelope_count,
            "heartbeat_count": heartbeat_count,
            "heartbeat_errors": heartbeat_errors,
            "canary_leaks": sorted(set(all_canaries)),
            "forbidden_item_types": sorted(set(forbidden_items)),
            "forbidden_event_types": sorted(set(forbidden_event_types)),
            "extra_event_keys": sorted(extra_keys_union),
            "observed_event_key_sets": observed_event_keys,
            "abs_path_hits": sorted(set(abs_paths)),
            "empty_contexts_present_count": empty_contexts,
            "testflight_ephemeral_violations": testflight_ephemeral_violations,
            "empty_ok": len(entries) == 0,
        },
    }
    json_out.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    return report


def wait_for(pred, timeout: float = 60.0, interval: float = 0.5) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if pred():
            return True
        time.sleep(interval)
    return False


def run_android(args: argparse.Namespace) -> int:
    adb_bin = args.adb
    pkg = args.android_package
    activity = f"{pkg}/.MainActivity"
    apk = args.apk or (APP_DIR / "build/app/outputs/flutter-apk/app-debug.apk")

    def adb(*a: str, timeout: int = 30, binary: bool = False):
        r = subprocess.run([adb_bin, *a], capture_output=True, timeout=timeout)
        if binary:
            return r.returncode, r.stdout
        return r.returncode, r.stdout.decode("utf-8", errors="replace") + r.stderr.decode("utf-8", errors="replace")

    if not args.skip_build:
        dsn = f"http://0123456789abcdef0123456789abcdef@127.0.0.1:{args.port}/1"
        hb_url = f"http://127.0.0.1:{args.port}/api/v1/heartbeat"
        cmd = [
            args.flutter,
            "build",
            "apk",
            "--debug",
            "--target-platform",
            args.android_target_platform,
            f"--dart-define=LR_TELEMETRY_DSN={dsn}",
            f"--dart-define=LR_TELEMETRY_HEARTBEAT_URL={hb_url}",
            "--dart-define=LR_TELEMETRY_CHANNEL=testflight",
            "--dart-define=LR_TELEMETRY_ENV=testflight",
            "--dart-define=LR_TELEMETRY_TEST_MODE=true",
        ]
        print("+", " ".join(cmd), flush=True)
        subprocess.run(cmd, cwd=APP_DIR, check=True)

    if not apk.exists():
        raise SystemExit(f"Missing APK: {apk}")

    rc, out = adb("reverse", f"tcp:{args.port}", f"tcp:{args.port}")
    if rc != 0:
        raise SystemExit(f"adb reverse failed: {out}")
    rc, out = adb("install", "-r", str(apk), timeout=120)
    if rc != 0:
        raise SystemExit(f"adb install failed: {out}")

    def probe_text() -> str:
        rc, out = adb("shell", "run-as", pkg, "cat", "files/telemetry_probe.log", timeout=15)
        return out if rc == 0 else ""

    def app_alive() -> bool:
        _, out = adb("shell", "pidof", pkg, timeout=10)
        return bool(out.strip())

    scenarios = [
        ("preconsent", "preconsent_done", False, "empty"),
        ("consent-accept", "consent_accept_done", False, "nonempty"),
        ("consent-decline", "consent_decline_done", False, "empty"),
        ("settings-disable", "settings_disable_done", False, "zero_after_disable"),
        ("dart-crash", "dart_crash_done", False, "nonempty"),
        ("native-crash", "about_to_trigger_native_crash", True, "nonempty"),
    ]
    return _execute_scenarios(
        out_dir=args.out,
        port=args.port,
        scenarios=scenarios,
        prep_scenario=lambda: (adb("shell", "am", "force-stop", pkg), adb("shell", "pm", "clear", pkg)),
        launch=lambda sc: adb("shell", "am", "start", "-n", activity, "--es", "telemetryScenario", sc, timeout=30)[1],
        stop_app=lambda: adb("shell", "am", "force-stop", pkg),
        probe_text=probe_text,
        app_alive=app_alive,
        screenshot=lambda dst: dst.write_bytes(adb("exec-out", "screencap", "-p", timeout=20, binary=True)[1]),
    )


def run_ios(args: argparse.Namespace) -> int:
    bundle = args.ios_bundle
    app_bundle = args.ios_app or (APP_DIR / "build/ios/iphonesimulator/Runner.app")

    def simctl(*a: str, timeout: int = 30):
        return subprocess.run(["xcrun", "simctl", *a], capture_output=True, text=True, timeout=timeout)

    if not args.skip_build:
        dsn = f"http://0123456789abcdef0123456789abcdef@127.0.0.1:{args.port}/1"
        hb_url = f"http://127.0.0.1:{args.port}/api/v1/heartbeat"
        cmd = [
            args.flutter,
            "build",
            "ios",
            "--simulator",
            "--debug",
            "--no-codesign",
            f"--dart-define=LR_TELEMETRY_DSN={dsn}",
            f"--dart-define=LR_TELEMETRY_HEARTBEAT_URL={hb_url}",
            "--dart-define=LR_TELEMETRY_CHANNEL=testflight",
            "--dart-define=LR_TELEMETRY_ENV=testflight",
            "--dart-define=LR_TELEMETRY_TEST_MODE=true",
        ]
        print("+", " ".join(cmd), flush=True)
        subprocess.run(cmd, cwd=APP_DIR, check=True)

    if not app_bundle.exists():
        raise SystemExit(f"Missing iOS simulator app: {app_bundle}")
    if simctl("bootstatus", "booted", timeout=60).returncode != 0:
        raise SystemExit("No booted iOS simulator found. Boot a simulator first.")

    def container(kind: str = "data") -> str | None:
        r = simctl("get_app_container", "booted", bundle, kind)
        return r.stdout.strip() if r.returncode == 0 else None

    def probe_text() -> str:
        c = container("data")
        if not c:
            return ""
        p = Path(c) / "Documents/telemetry_probe.log"
        return p.read_text(encoding="utf-8", errors="replace") if p.exists() else ""

    def app_alive() -> bool:
        ap = container("app")
        if not ap:
            return False
        return subprocess.run(["pgrep", "-f", ap + "/Runner"], capture_output=True).returncode == 0

    def prep_ios():
        simctl("terminate", "booted", bundle)
        simctl("uninstall", "booted", bundle)
        r = simctl("install", "booted", str(app_bundle), timeout=60)
        if r.returncode != 0:
            raise RuntimeError(f"simctl install failed: {r.stderr}")

    scenarios = [
        ("preconsent", "preconsent_done", False, "empty"),
        ("consent-accept", "consent_accept_done", False, "nonempty"),
        ("consent-decline", "consent_decline_done", False, "empty"),
        ("settings-disable", "settings_disable_done", False, "zero_after_disable"),
        ("dart-crash", "dart_crash_done", False, "nonempty"),
        ("native-crash", "about_to_trigger_native_crash", True, "nonempty"),
        ("native-signal", "about_to_trigger_native_signal", True, "nonempty"),
    ]
    return _execute_scenarios(
        out_dir=args.out,
        port=args.port,
        scenarios=scenarios,
        prep_scenario=prep_ios,
        launch=lambda sc: simctl("launch", "booted", bundle, "-telemetryScenario", sc, timeout=30).stdout,
        stop_app=lambda: simctl("terminate", "booted", bundle),
        probe_text=probe_text,
        app_alive=app_alive,
        screenshot=lambda dst: subprocess.run(["xcrun", "simctl", "io", "booted", "screenshot", str(dst)], capture_output=True),
    )


def _execute_scenarios(
    out_dir: Path,
    port: int,
    scenarios: list[tuple[str, str, bool, str]],
    prep_scenario,
    launch,
    stop_app,
    probe_text,
    app_alive,
    screenshot,
) -> int:
    out_dir.mkdir(parents=True, exist_ok=True)
    summary = []

    for scenario, marker, is_crash, expect_mode in scenarios:
        print(f"== {scenario} ==", flush=True)
        sdir = out_dir / scenario
        if sdir.exists():
            shutil.rmtree(sdir)
        sdir.mkdir(parents=True)
        capdir = sdir / "captures"
        prep_scenario()
        srv, _ = start_ingest(capdir, port)
        result: dict = {"scenario": scenario, "ok": False}
        count_at_disable: int | None = None
        try:
            result["launch"] = str(launch(scenario)).strip()
            if expect_mode == "zero_after_disable":
                if wait_for(lambda: "settings_disabled_phase" in probe_text(), timeout=60):
                    time.sleep(0.5)
                    with srv.lock:
                        count_at_disable = srv.next_index
                    result["requests_before_disable"] = count_at_disable
            if not wait_for(lambda: marker in probe_text(), timeout=60):
                result["error"] = f"marker {marker} not seen; probe={probe_text()[-800:]}"
            elif is_crash:
                if not wait_for(lambda: not app_alive(), timeout=30, interval=0.3):
                    result["error"] = "app still alive after crash trigger"
                else:
                    time.sleep(2)
                    result["flush_launch"] = str(launch("flush-only")).strip()
                    if not wait_for(lambda: "flush_only_done" in probe_text(), timeout=60):
                        result["error"] = f"flush-only did not finish; probe={probe_text()[-600:]}"
                    else:
                        screenshot(sdir / "screen.png")
                        result["ok"] = True
            else:
                screenshot(sdir / "screen.png")
                result["ok"] = True
            probe = probe_text()
            (sdir / "probe.log").write_text(probe, encoding="utf-8")
        finally:
            stop_app()
            srv.shutdown()
            srv.server_close()

        report = analyze_captures(capdir, sdir / "analysis.json")
        s = report["summary"]
        result["summary"] = s

        # Invariant checks
        errs = []
        if s["canary_leaks"]:
            errs.append(f"canary_leaks={s['canary_leaks']}")
        if s["forbidden_item_types"]:
            errs.append(f"forbidden_item_types={s['forbidden_item_types']}")
        if s["forbidden_event_types"]:
            errs.append(f"forbidden_event_types={s['forbidden_event_types']}")
        if s["extra_event_keys"]:
            errs.append(f"extra_event_keys={s['extra_event_keys']}")
        if s["abs_path_hits"]:
            errs.append(f"abs_path_hits={s['abs_path_hits']}")
        if s["testflight_ephemeral_violations"]:
            errs.append(f"testflight_ephemeral_violations={s['testflight_ephemeral_violations']}")
        if s["heartbeat_errors"]:
            errs.append(f"heartbeat_errors={s['heartbeat_errors']}")
        if expect_mode == "empty" and s["request_count"] != 0:
            errs.append(f"expected 0 requests, got {s['request_count']}")
        if expect_mode == "nonempty" and s["sentry_envelope_count"] == 0:
            errs.append("expected >=1 sentry envelope, got 0")
        if expect_mode == "zero_after_disable":
            if count_at_disable is None:
                errs.append("settings_disabled_phase marker never observed")
            else:
                after = s["request_count"] - count_at_disable
                result["requests_after_disable"] = after
                if after != 0:
                    errs.append(f"expected 0 requests after disable, got {after}")

        if errs:
            result["ok"] = False
            result["error"] = "; ".join([x for x in [result.get("error"), *errs] if x])

        summary.append(result)
        print(
            json.dumps(
                {
                    "scenario": scenario,
                    "ok": result["ok"],
                    "requests": s["request_count"],
                    "envelopes": s["sentry_envelope_count"],
                    "heartbeats": s["heartbeat_count"],
                    "canary_leaks": s["canary_leaks"],
                    "extra_event_keys": s["extra_event_keys"],
                    "empty_contexts": s["empty_contexts_present_count"],
                    "error": result.get("error"),
                },
                ensure_ascii=False,
            ),
            flush=True,
        )

    (out_dir / "summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2), encoding="utf-8")
    failed = [x for x in summary if not x.get("ok")]
    print("FAILED" if failed else "ALL_OK", len(summary), "scenarios", flush=True)
    return 1 if failed else 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Run AllDayRec telemetry fake-ingest verification.")
    ap.add_argument("--platform", choices=["android", "ios"], required=True)
    ap.add_argument("--out", type=Path, required=True, help="Output directory for captures and analysis.json")
    ap.add_argument("--port", type=int, default=9000)
    ap.add_argument("--flutter", default="flutter")
    ap.add_argument("--skip-build", action="store_true")
    ap.add_argument("--adb", default=os.environ.get("ADB") or shutil.which("adb") or "adb")
    ap.add_argument("--android-package", default="com.suyiiyii.live_record")
    ap.add_argument("--android-target-platform", default="android-x64")
    ap.add_argument("--apk", type=Path)
    ap.add_argument("--ios-bundle", default="com.suyiiyii.liverecord")
    ap.add_argument("--ios-app", type=Path)
    args = ap.parse_args(argv)

    if args.platform == "android":
        return run_android(args)
    return run_ios(args)


if __name__ == "__main__":
    raise SystemExit(main())
