---
name: verify
description: Verification router for AllDayRec. Run before committing, pushing, or opening or updating a PR to run the privacy scan and every matching sub-package verify loop (server, web, app) at the right tier (T0-T3), then report exact commands and results.
---

# AllDayRec verification router

Use this before every push and before opening or updating a PR:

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
- `fixtures/**`: shared protocol fixtures, so run the server, web and app T0 loops.
- `docs/**`: `cd docs && pnpm install --frozen-lockfile && pnpm docs:build`. After changing HTTP routes or MCP tools, also run `uv run --project server python docs/gen-api.py` from the repo root.
- `firmware/**`: host checks live in `.github/workflows/firmware-check.yml`.
- `.github/workflows/{server,web,app}.yml`: run the matching sub-package T3/CI-equivalent checks locally; if the environment cannot, say so and leave them to CI.
- Skill files only (`.agents/**`, `.claude/**`): run the privacy scan and confirm the router still renders (for example `omp render-system | grep verify`).

## 1. Changed files

```bash
{ git diff --name-only origin/main...HEAD; git status --porcelain | awk '{print $NF}'; } | sort -u
```

## 2. Privacy scan (always, before every push)

```bash
git diff origin/main... -- . |
  grep '^+' |
  grep -nEi '([0-9]{1,3}\.){3}[0-9]{1,3}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}|sk-[A-Za-z0-9]{10,}|(api[_-]?key|token|secret|password)["'"'"']?[[:space:]]*[:=][[:space:]]*["'"'"']?[A-Za-z0-9_-]{8,}|/(Users|home)/[A-Za-z0-9._-]+|(udid|imei|serial)["'"'"']?[[:space:]]*[:=]' |
  grep -vE '127\.0\.0\.1|::1'  # loopback addresses are fine
```

No output means zero hits.

Also review any untracked files by hand (they are not in `git diff`). Zero hits are required before pushing. Never add private hosts or IPs, personal names or emails, real device UDIDs or serials, tokens or keys, or internal deployment paths. If a hit is an intentional fictional fixture, say why in the PR.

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

Heavy machine-wide steps (the full server pytest suite, MinIO/OpenDAL storage tests, iOS simulator or Xcode builds, `flutter build`, physical devices) must be serialized with `flock` on `/tmp/su-locks/<name>.lock`. Use generic lock names only:

- `server-heavy.lock`: full server pytest suite, OpenDAL/MinIO storage suite, heavy server builds.
- `ios-sim.lock`: iOS simulator, Xcode builds, `flutter build ios`, `app/ios/e2e/*` runs.
- `device-<id>.lock`: a physical phone or recorder, where `<id>` comes from an environment variable such as `LR_DEVICE`. Never hardcode a real device ID.

```bash
lock() {
  local name="$1"; shift
  mkdir -p /tmp/su-locks
  exec 9>>"/tmp/su-locks/$name.lock"
  if ! flock -w 30 9; then
    echo "BUSY: $(tail -n 1 "/tmp/su-locks/$name.lock" 2>/dev/null || echo unknown)" >&2
    exit 75  # EX_TEMPFAIL: report the conflict and back off, never kill another run
  fi
  printf 'pid=%s start=%s cmd=%s\n' "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&9
}
lock server-heavy "full server pytest suite"
```

`flock` is part of util-linux on Linux; on macOS install it with `brew install flock`. The kernel releases the lock when the process exits, even if it is killed.

## 5. Report

In the PR description or delivery note, list for each touched sub-package: exact commands run, pass/fail counts, the highest tier reached, and every tier not run and why. Include the privacy scan command and its zero-hit result.
