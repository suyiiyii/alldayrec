---
name: verify
description: Verification router for AllDayRec. Run before committing, pushing, or opening or updating a PR to run the privacy scan and every matching sub-package verify loop (server, web, app) at the right tier (T0-T3), then report exact commands and results.
---

# AllDayRec verification router

Repository rules and principle docs live in `AGENTS.md` (`docs/PRODUCT.md`, `docs/DESIGN.md`, `docs/SECURITY.md`); read them when a change touches product behavior, UI/copy, data modeling or security boundaries.

Use this before every commit, push, or PR update:

1. Inspect the changed files.
2. Always run the privacy scan.
3. Load and execute every matching sub-package `verify` skill:

| Changed paths | Load and run |
| --- | --- |
| `server/**` | `server/.agents/skills/verify/SKILL.md` |
| `web/**` | `web/.agents/skills/verify/SKILL.md` |
| `app/**` | `app/.agents/skills/verify/SKILL.md` |

Cross-cutting paths:

- `web/src/lib/api.ts` or `web/src/pages/Connect.vue`: the server's `mcp-browser` CI job also runs, so run the server skill's T2 too.
- `fixtures/**`: shared protocol fixtures; run the web T0 loop, the app T0 loop, and the firmware host checks (`.github/workflows/firmware-check.yml`). Do not run the server loop for fixtures alone.
- `docs/**`, `server/alldayrec/*.py`, `server/pyproject.toml`, `server/uv.lock`, `web/**`, or `.github/workflows/docs.yml`: the docs workflow also builds. From the repo root run `uv run --locked --project server python docs/gen-api.py`, then `cd docs && pnpm install --frozen-lockfile && pnpm docs:build`.
- `firmware/devkit/**`, `firmware/selftest/**`, `fixtures/**`, `.github/scripts/firmware-setup-ncs.sh`, or `.github/workflows/firmware-check.yml`: firmware host checks in `.github/workflows/firmware-check.yml`. Other `firmware/**` changes go to `.github/workflows/firmware-build.yml`; run available host checks or leave board builds to CI.
- `README.md`, `.github/scripts/test_pypi_readme.py`, or `.github/workflows/pypi.yml`: the server `wheel` job also runs (`.github/workflows/server.yml`); `pypi.yml` publishes on tags. Run the server loop and the wheel commands in that job.
- `Dockerfile` or `.dockerignore`: the docker workflow (`.github/workflows/docker.yml`) builds the image; run `docker build .` locally when Docker is available, otherwise leave it to CI.
- `.github/scripts/apk-toolchain.sh` or `.github/workflows/app.yml`: run the app T3/CI-equivalent checks locally when the Android toolchain is available, otherwise leave them to CI.
- `.github/workflows/{server,web,app,docker,docs,firmware-check}.yml`: run the matching skill's T3/CI-equivalent checks locally; if the environment cannot, say so and leave them to CI.
- Skill files only (`.agents/**`, `.claude/**`): run the privacy scan and confirm the router still renders (for example `omp render-system | grep verify`).

## 1. Changed files

```bash
base=$(git merge-base origin/main HEAD)
{ git diff --name-only "$base"; git ls-files --others --exclude-standard; } | sort -u
```

## 2. Privacy scan (always, before every push)

```bash
base=$(git merge-base origin/main HEAD)
privacy_re='([0-9]{1,3}\.){3}[0-9]{1,3}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}|sk-[A-Za-z0-9]{10,}|(api[_-]?key|token|secret|password)["'"'"']?[[:space:]]*[:=][[:space:]]*["'"'"']?[A-Za-z0-9_-]{8,}|/(Users|home|opt)/[A-Za-z0-9._-]+|(udid|imei|serial)["'"'"']?[[:space:]]*[:=]'
{
  # committed, staged and unstaged changes against the merge-base; skip +++ headers
  git diff "$base" -- . |
    awk '/^\+\+\+ /{file=substr($0,5); next} /^\+/{print file ": " substr($0,2)}' |
    sed -E 's/127\.0\.0\.1|::1//g'
  # commit messages not on main; ignore the platform bot trailer, not private data
  git log origin/main..HEAD --format=%B |
    sed -E 's/127\.0\.0\.1|::1//g' |
    grep -vE '^Co-authored-by: multica-agent <github@multica\.ai>$'
} | grep -nEi "$privacy_re"
```

No output means zero hits. The scan exits **1** when there are no hits (grep's no-match status); treat exit 1 as pass, and exit 2 or a pipeline error as a failed scan. Under `set -e`, guard it (for example `... || [ $? -eq 1 ]`). The `git log` scan skips only the platform-generated `multica-agent` bot trailer: that public bot address is not private, and repository commit rules separately reject co-author trailers (squash before merge).

The scan covers committed, staged and unstaged tracked changes against the merge-base plus commit messages. Untracked files are not in the diff: review them by hand. Added lines are scanned after skipping `+++` headers; only the loopback literals `127.0.0.1` and `::1` are stripped with `sed` (not the whole line), so a line that also contains a private IP, personal email, token or key still matches. Zero hits are required before pushing. Never add private hosts or non-loopback IPs, personal names or emails, real device UDIDs or serials, tokens or keys, or internal deployment paths including `/opt/`. If a hit is an intentional fictional fixture, say why in the PR.

## 3. Tiers

Run through the highest tier touched by the change. Every sub-package skill defines the exact commands for each tier.

| Tier | What it proves | When |
| --- | --- | --- |
| T0 | fast static checks and targeted unit tests | every change |
| T1 | local real service, API, protocol or native host loop, no mocks | changes to routes, auth, tenant isolation, protocols, storage, native platform glue |
| T2 | real browser or UI interaction and visual inspection | changes to web UI, pages, MCP authorization, app screens |
| T3 | full suite, CI-equivalent clean run, simulator, device or hardware | before asking for merge; changes to CI, dependencies, lockfiles or build tooling; heavy paths that cannot be skipped |

If a tier cannot run in this environment (no phone, no simulator, another OS), state that plainly and leave it to CI or the owner. Never claim a tier ran when it did not.

## 4. Exclusive resource locks

Heavy machine-wide steps (the full server pytest suite, MinIO/OpenDAL storage tests, iOS simulator or Xcode builds, `flutter build`, physical devices) must be serialized with `with_lock`, which takes a `flock` lock on `/tmp/su-locks/<name>.lock` in a subshell while it runs a command. Use generic lock names only:

- `server-heavy.lock`: full server pytest suite, OpenDAL/MinIO storage suite, heavy server builds.
- `ios-sim.lock`: iOS simulator, Xcode builds, `flutter build ios`, `app/ios/e2e/*` runs.
- `device-<id>.lock`: a physical phone or recorder, where `<id>` comes from an environment variable such as `LR_DEVICE`. Never hardcode a real device ID.

```bash
with_lock() {
  local name="$1" desc="$2" sep="$3"
  if [ -z "$name" ] || [ -z "$desc" ] || [ "$sep" != "--" ]; then
    echo "usage: with_lock <name> <desc> -- <command...>" >&2
    return 64
  fi
  shift 3
  [ $# -gt 0 ] || { echo "usage: with_lock <name> <desc> -- <command...>" >&2; return 64; }
  local lockdir=/tmp/su-locks
  mkdir -p "$lockdir" || return 1
  local lockfile="$lockdir/$name.lock"
  (
    exec 9>>"$lockfile"
    if ! flock -w "${SU_LOCK_WAIT:-30}" 9; then
      echo "BUSY: $(tail -n 1 "$lockfile" 2>/dev/null || echo unknown)" >&2
      exit 75  # EX_TEMPFAIL; exits this subshell, so the caller can fall back
    fi
    printf 'pid=%s start=%s cmd=%s\n' "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$desc" >"$lockfile"
    "$@"
  )
}
with_lock server-heavy "full server pytest suite" -- bash -c 'cd server && INFER_GRAPH_OPT=extended uv run --with pytest pytest -q'
```

The lock is held by the subshell and released when the command exits (even if killed); it can be nested to hold two locks at once. A busy lock waits up to `SU_LOCK_WAIT` seconds (default 30), then prints `BUSY: <holder>` and returns **75** from `with_lock` without killing the caller, so `with_lock ... || fallback` works.

`flock` is part of util-linux on Linux; on macOS install it with `brew install flock`. The kernel releases the lock when the process exits, even if it is killed.

## 5. Report

In the PR description or delivery note, list for each touched sub-package: exact commands run, pass/fail counts, the highest tier reached, and every tier not run and why. Include the privacy scan command and its zero-hit result.
