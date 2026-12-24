---
name: verify
description: Verification loop for server/ changes in AllDayRec. Run the right tier (T0-T3) of server checks before pushing or updating a PR, and report exact commands and results.
---

# Server verification (`server/`)

Read the root `.agents/skills/verify/SKILL.md` first for the changed-file check, privacy scan, tier policy and the `with_lock` helper. The CI reference is `.github/workflows/server.yml`.

## T0: fast static and targeted tests (every server change)

Run the tests covering the files you touched. Test files are flat in `server/` (`test_<area>.py`); for example `alldayrec/addresses.py` maps to `test_addresses.py`. Do not start with the full suite.

```bash
cd server
uv run --with pytest pytest -q test_<area>.py
```

If the change has no direct test file, run the closest existing tests, or move to T1 for a real API loop. Run `uv run --with pytest pytest -q --collect-only` if you need to confirm a test file imports cleanly.

## T1: local real API and protocol loop

Run when the change touches routes, authentication, tenant isolation, WebSocket handling, storage or shared server state. These tests drive the real ASGI app over HTTP/WebSocket with throwaway tenants in temporary directories; no cloud keys and no model downloads are needed.

```bash
cd server
uv run --with pytest pytest -q test_isolation.py test_routes_snapshot.py
```

Add the route or protocol test files for the area you changed.

Optional manual server smoke (needs the required `.env` values and model files; the first start downloads models, so prefer the tests above for quick checks):

```bash
d=$(mktemp -d)
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
DATA_DIR="$d" HOST=127.0.0.1 PORT="$port" uv run alldayrec &
pid=$!
# wait for GET http://127.0.0.1:$port/api/health to return {"ok": true}, then exercise the changed endpoint with a tenant token
kill "$pid"; wait "$pid" 2>/dev/null || true; rm -rf "$d"
```

## T2: real browser MCP authorization loop

Run when `web/src/pages/Connect.vue`, `web/src/lib/api.ts`, MCP links or MCP authorization change (the server CI also runs this job for those paths). It needs Chrome and `agent-browser` on `PATH`, plus the built web pages.

```bash
(cd web && pnpm install --frozen-lockfile && pnpm exec vp build)
cd server
MCP_BROWSER=1 uv run --locked --with pytest pytest -q test_mcp_link_security.py -k browser
```

## T3: full suite and CI-equivalent steps

Run before asking for merge, and when changing dependencies, `uv.lock`, CI, the pipeline, database schema or shared recording/transcription paths. Use the `with_lock` helper from the root skill and `ffmpeg` on `PATH`.

```bash
cd server
uv sync --locked
with_lock server-heavy "server full pytest suite" -- \
  env INFER_GRAPH_OPT=extended uv run --with pytest pytest -q
```

`INFER_GRAPH_OPT=extended` matches CI to avoid slow convolution kernels on some runners.

If the change touches storage (`store*.py`, `store_opendal.py`, `seal.py`, `trim.py`), also run the OpenDAL suite from CI. It needs a MinIO at `127.0.0.1:9000`; if you cannot start one locally, report that gap and leave the job to CI.

```bash
cd server
with_lock server-heavy "server OpenDAL suite" -- \
  env LR_S3_TEST=1 LR_OPENDAL_TEST=1 TEST_S3_ENDPOINT=http://127.0.0.1:9000 \
  TEST_S3_ACCESS_KEY=minioadmin TEST_S3_SECRET_KEY=minioadmin INFER_GRAPH_OPT=extended \
  uv run --locked --extra storage --with pytest pytest -q test_store.py test_store_s3.py test_trim_s3.py test_seal_adopt.py
```

If you changed HTTP routes or MCP tools, regenerate the docs reference from the repo root:

```bash
uv run --locked --project server python docs/gen-api.py
```

## Report

State the exact commands run, pass/fail/skip counts, the highest tier reached, and any tier you could not run and why.
