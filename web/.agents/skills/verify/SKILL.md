---
name: verify
description: Verification loop for web/ changes in AllDayRec. Run types, build, check tests, a local runtime loop and a real browser visual check at the right tier (T0-T3) before pushing or updating a PR.
---

# Web verification (`web/`)

Read the root `.agents/skills/verify/SKILL.md` first for the changed-file check, privacy scan, tier policy and `with_lock` helper. The CI reference is `.github/workflows/web.yml`.

Use `pnpm` 12+ (`web/package.json`'s `devEngines` pins 12.8.1); pnpm 10 fails `--frozen-lockfile` with `ERR_PNPM_BROKEN_LOCKFILE`.

## T0: fast static and unit checks (every web change)

```bash
cd web
pnpm install --frozen-lockfile   # first run or after a lockfile change
pnpm exec vue-tsc -b             # types
pnpm exec vp build               # builds pages into ../server/alldayrec/static/dist
for f in *.check.ts; do node --experimental-strip-types "$f" || exit 1; done
```

All `*.check.ts` files are fast; run all of them. `pnpm build` is the shorthand for `vue-tsc -b && vp build`.

## T1: local runtime loop

Run when the change touches API calls, WebSocket handling or state that needs real data. Build the pages (T0) and serve them from a throwaway local server (server skill T1), or run the dev server with its proxy pointed at a local server:

```bash
cd web
LIVE_SERVER=http://127.0.0.1:8770 LIVE_RECORD_TOKEN=<tenant token> pnpm dev
```

With the built pages served by the throwaway server, open `http://127.0.0.1:8770/?token=<tenant token>`. Verify the changed request path returns real data and that no request fails.

## T2: real browser visual and interaction check

Run for any visible UI, layout, routing or copy change before delivery. Use a real browser (for example `agent-browser` when installed) against the local build:

- Load the changed pages at 390x844 (mobile) and desktop viewports.
- Confirm the console has no errors.
- Click through the changed flow.
- Take screenshots outside the repository and inspect them yourself; record a short video for scroll behaviour when relevant.
- Never commit screenshots or other binary files to `main`.

## T3: CI-equivalent clean run

Run before asking for merge, and when changing dependencies, lockfiles, build config, `*.check.ts` or shared protocols.

```bash
cd web
pnpm install --frozen-lockfile
pnpm exec vue-tsc -b
pnpm exec vp build
for f in *.check.ts; do node --experimental-strip-types "$f" || exit 1; done
```

This matches `.github/workflows/web.yml`. If the change touches `fixtures/**`, also run the app T0 loop and the firmware host checks in `.github/workflows/firmware-check.yml` (do not run the server loop for fixtures alone). If `web/src/lib/api.ts` or `web/src/pages/Connect.vue` changed, run the server skill's T2.

## Report

State the exact commands run, the check files that ran, the highest tier reached, and any tier not run and why. For visible changes, say whether you looked at the rendered page at 390px and what the console showed.
