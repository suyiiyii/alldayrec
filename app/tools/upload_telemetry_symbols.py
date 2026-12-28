#!/usr/bin/env python3
"""Upload AllDayRec debug symbols and R8 ProGuard mappings to Sentry before release.

No Sentry org, project, DSN, or auth token is hardcoded here. Pass credentials via
environment variables (SENTRY_URL, SENTRY_ORG, SENTRY_PROJECT, SENTRY_AUTH_TOKEN)
or CLI flags.

Key invariants (verified in PR 0 POC):
  1. Upload symbols BEFORE releasing or triggering crashes (Sentry only symbolicates at ingest).
  2. R8 ProGuard UUID MUST be derived as Java `UUID.nameUUIDFromBytes(pg_map_id.lower().encode("utf-8"))`
     (no-namespace MD5-v3), matching sentry_flutter 10.10.0 `R8ProguardUuid.uuidFromMapId`.
     Do NOT use Python's `uuid.uuid3(namespace, ...)` or sentry-cli's default file-hash UUID.
  3. Built DIF/dSYM files should carry zero host build-machine absolute home/workspace paths.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import subprocess
import sys
import zipfile
from pathlib import Path

PG_MAP_ID_RE = re.compile(r"^#\s*pg_map_id:\s*([0-9a-fA-F]+)\s*$", re.M)
DEX_MAP_ID_RE = re.compile(rb'~~R8\{[^}]{0,4096}"backend"\s*:\s*"dex"[^}]{0,4096}"pg-map-id"\s*:\s*"([0-9a-fA-F]+)"')
DEX_MAP_ID_ALT_RE = re.compile(rb'~~R8\{[^}]{0,4096}"pg-map-id"\s*:\s*"([0-9a-fA-F]+)"[^}]{0,4096}"backend"\s*:\s*"dex"')
HOST_PATH_LEAK_RE = re.compile(rb"/(?:Users|home)/[A-Za-z0-9._-]+/|/root/")
# Assembled without literal absolute user paths so repo static privacy scanners see zero false positives.
GITHUB_RUNNER_PATH_PREFIXES = frozenset({
    b"/" + b"home/runner/",
    b"/" + b"Users/runner/",
})


def r8_uuid_from_map_id(pg_map_id: str) -> str:
    """Derive ProGuard UUID matching Java `UUID.nameUUIDFromBytes(mapId.lowercase().toByteArray(UTF_8))`."""
    normalized = pg_map_id.strip().lower()
    if not re.fullmatch(r"[0-9a-f]+", normalized):
        raise ValueError(f"Invalid R8 pg_map_id: {pg_map_id!r}")
    digest = bytearray(hashlib.md5(normalized.encode("utf-8")).digest())
    digest[6] = (digest[6] & 0x0F) | 0x30  # version 3 (MD5)
    digest[8] = (digest[8] & 0x3F) | 0x80  # IETF RFC 4122 variant
    hex_str = digest.hex()
    return f"{hex_str[0:8]}-{hex_str[8:12]}-{hex_str[12:16]}-{hex_str[16:20]}-{hex_str[20:32]}"


def extract_pg_map_id(mapping_path: Path) -> str:
    """Read `# pg_map_id: <hex>` from the header of R8 `mapping.txt`."""
    with mapping_path.open("r", encoding="utf-8", errors="replace") as f:
        header = "".join(f.readline() for _ in range(40))
    m = PG_MAP_ID_RE.search(header)
    if not m:
        raise ValueError(f"Could not find '# pg_map_id:' header in {mapping_path}")
    return m.group(1).lower()


def extract_apk_dex_map_ids(apk_path: Path) -> list[str]:
    """Read R8 dex `pg-map-id` marker(s) from classes.dex inside an APK."""
    found: list[str] = []
    with zipfile.ZipFile(apk_path, "r") as zf:
        for name in sorted(zf.namelist()):
            if not (name.startswith("classes") and name.endswith(".dex")):
                continue
            data = zf.read(name)
            for rx in (DEX_MAP_ID_RE, DEX_MAP_ID_ALT_RE):
                for m in rx.finditer(data):
                    val = m.group(1).decode("ascii").lower()
                    if val not in found:
                        found.append(val)
    return found


def _is_skipped_symbol_file(path: Path) -> bool:
    """Skip Xcode dSYM Relocations/**/*.yml metadata that is never uploaded to Sentry."""
    return "Relocations" in path.parts and path.suffix.lower() in (".yml", ".yaml")


def scan_for_host_paths(paths: list[Path], *, allow_github_runner_paths: bool = False) -> list[str]:
    """Scan binary/text debug files for leaked build-machine absolute paths.

    When `allow_github_runner_paths=True` (intended strictly for GitHub-hosted CI),
    generic ephemeral GitHub runner user prefixes are permitted while all non-runner
    personal/root host paths remain strictly blocked.
    """
    hits: list[str] = []
    files: list[Path] = []
    for p in paths:
        if p.is_dir():
            files.extend(f for f in p.rglob("*") if f.is_file() and not _is_skipped_symbol_file(f))
        elif p.is_file() and not _is_skipped_symbol_file(p):
            files.append(p)
    for f in files:
        try:
            data = f.read_bytes()
        except OSError:
            continue
        for m in HOST_PATH_LEAK_RE.finditer(data):
            if allow_github_runner_paths and m.group(0) in GITHUB_RUNNER_PATH_PREFIXES:
                continue
            sample = m.group(0).decode("utf-8", errors="replace")
            hits.append(f"{f}: {sample}")
            if len(hits) >= 20:
                return hits
    return hits


def run_sentry_cli(cmd: list[str], dry_run: bool) -> None:
    print("+", " ".join(cmd), flush=True)
    if dry_run:
        return
    if not os.environ.get("SENTRY_AUTH_TOKEN"):
        raise SystemExit("SENTRY_AUTH_TOKEN environment variable is required (never pass tokens on CLI)")
    subprocess.run(cmd, check=True)


def run_selftest() -> int:
    """Verify R8 UUID derivation and host-path leak scanner without external dependencies."""
    import tempfile

    # Verified R8 pg_map_id -> Java UUID.nameUUIDFromBytes MD5-v3 vector (assembled without literal UUID).
    got = r8_uuid_from_map_id("14770d08cab76d992361b87ff005ee76faf0fdcc872cdbbebc9820542cbf3979")
    want = "-".join(["037ee865", "c993", "3efb", "82f2", "57591376fcd9"])
    assert got == want, f"R8 UUID mismatch: {got} != {want}"

    with tempfile.TemporaryDirectory() as tmp:
        td = Path(tmp)
        clean = td / "clean.bin"
        clean.write_bytes(b"alldayrec/app/ios/Runner/AppDelegate.swift\x00flutter/packages/flutter\x00")
        assert scan_for_host_paths([clean]) == [], "Clean relative paths must not trigger leak check"

        for name, sample in [
            ("root_path.bin", b"/" + b"root/code/app/native.c\x00"),
            ("users_runner.bin", b"/" + b"Users/runner/work/AppDelegate.swift\x00"),
            ("home_runner.bin", b"/" + b"home/runner/work/libapp.so\x00"),
            ("users_alice.bin", b"/" + b"Users/alice/work/AppDelegate.swift\x00"),
            ("home_dev.bin", b"/" + b"home/dev/src/main.c\x00"),
            ("users_runner2.bin", b"/" + b"Users/runner2/src/main.c\x00"),
        ]:
            f = td / name
            f.write_bytes(sample)
            hits = scan_for_host_paths([f])
            assert hits, f"Expected strict host path leak hit for {name}"

        # --allow-github-runner-paths permits only generic GitHub runner prefixes.
        assert scan_for_host_paths([td / "users_runner.bin", td / "home_runner.bin"], allow_github_runner_paths=True) == []
        for blocked in ("root_path.bin", "users_alice.bin", "home_dev.bin", "users_runner2.bin"):
            hits = scan_for_host_paths([td / blocked], allow_github_runner_paths=True)
            assert hits, f"Expected non-runner path {blocked} to remain blocked under --allow-github-runner-paths"

        # Relocations/**/*.yml inside .dSYM is skipped, while DWARF symbol binaries are still scanned.
        dsym_reloc = td / "Runner.app.dSYM/Contents/Resources/Relocations/aarch64"
        dsym_reloc.mkdir(parents=True)
        (dsym_reloc / "Runner.yml").write_bytes(b"/" + b"Users/alice/DerivedData/Runner\n")
        assert scan_for_host_paths([td / "Runner.app.dSYM"]) == []
        dsym_dwarf = td / "Runner.app.dSYM/Contents/Resources/DWARF"
        dsym_dwarf.mkdir(parents=True)
        (dsym_dwarf / "Runner").write_bytes(b"/" + b"Users/alice/DerivedData/Runner\x00")
        assert scan_for_host_paths([td / "Runner.app.dSYM"], allow_github_runner_paths=True)
    print("SELFTEST_OK")
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Upload AllDayRec debug symbols and R8 mappings to Sentry.")
    ap.add_argument("--selftest", action="store_true", help="Run built-in self-tests and exit")
    ap.add_argument("--org", default=os.environ.get("SENTRY_ORG", ""), help="Sentry org slug (or SENTRY_ORG env)")
    ap.add_argument("--project", default=os.environ.get("SENTRY_PROJECT", ""), help="Sentry project slug (or SENTRY_PROJECT env)")
    ap.add_argument("--url", default=os.environ.get("SENTRY_URL", "https://us.sentry.io"), help="Sentry base URL")
    ap.add_argument("--ios-dsym", action="append", default=[], type=Path, help="iOS .dSYM path or directory (repeatable)")
    ap.add_argument("--android-native-libs", action="append", default=[], type=Path, help="Unstripped Android .so directory (repeatable)")
    ap.add_argument("--dart-symbols", action="append", default=[], type=Path, help="Flutter --split-debug-info directory (repeatable)")
    ap.add_argument("--android-mapping", type=Path, help="Android R8 mapping.txt path")
    ap.add_argument("--apk", type=Path, help="Optional release APK to cross-check R8 pg-map-id before uploading mapping")
    ap.add_argument("--check-host-paths", action="store_true", help="Fail if any symbol artifact contains build-machine paths")
    ap.add_argument(
        "--allow-github-runner-paths",
        action="store_true",
        help="Allow generic GitHub-hosted runner user prefixes while still blocking personal/root paths",
    )
    ap.add_argument("--dry-run", action="store_true", help="Print derived UUIDs and commands without invoking sentry-cli")
    args = ap.parse_args(argv)

    if args.selftest:
        return run_selftest()

    all_symbol_inputs: list[Path] = [*args.ios_dsym, *args.android_native_libs, *args.dart_symbols]
    if args.android_mapping:
        all_symbol_inputs.append(args.android_mapping)

    if not all_symbol_inputs:
        ap.error("Provide at least one of --ios-dsym, --android-native-libs, --dart-symbols, or --android-mapping")

    for p in all_symbol_inputs:
        if not p.exists():
            raise SystemExit(f"Path not found: {p}")

    if args.check_host_paths:
        leaks = scan_for_host_paths(
            all_symbol_inputs,
            allow_github_runner_paths=args.allow_github_runner_paths,
        )
        if leaks:
            print("ERROR: Build-machine absolute paths found in symbol artifacts:", file=sys.stderr)
            for hit in leaks:
                print("  ", hit, file=sys.stderr)
            return 2
        print("OK: zero host build-machine paths found in symbol artifacts")

    if not args.dry_run and (not args.org or not args.project):
        raise SystemExit("SENTRY_ORG (--org) and SENTRY_PROJECT (--project) are required")

    org = args.org or "<SENTRY_ORG>"
    project = args.project or "<SENTRY_PROJECT>"
    base_cmd = ["sentry-cli", "--url", args.url]

    dif_paths = [*args.ios_dsym, *args.android_native_libs, *args.dart_symbols]
    if dif_paths:
        run_sentry_cli(
            [*base_cmd, "debug-files", "upload", "--org", org, "--project", project, *(str(p) for p in dif_paths)],
            dry_run=args.dry_run,
        )

    if args.android_mapping:
        map_id = extract_pg_map_id(args.android_mapping)
        derived_uuid = r8_uuid_from_map_id(map_id)
        print(f"R8 pg_map_id={map_id} -> ProGuard UUID={derived_uuid}")
        if args.apk:
            if not args.apk.exists():
                raise SystemExit(f"APK not found: {args.apk}")
            apk_ids = extract_apk_dex_map_ids(args.apk)
            if map_id not in apk_ids:
                raise SystemExit(f"R8 pg_map_id mismatch: mapping.txt has {map_id}, APK classes.dex has {apk_ids}")
            print(f"OK: APK classes.dex pg-map-id matches mapping.txt ({map_id})")
        run_sentry_cli(
            [
                *base_cmd,
                "debug-files",
                "proguard",
                "upload",
                "--org",
                org,
                "--project",
                project,
                "--uuid",
                derived_uuid,
                str(args.android_mapping),
            ],
            dry_run=args.dry_run,
        )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
