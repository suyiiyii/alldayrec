<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/suyiiyii/alldayrec/main/docs/public/brand/mark-dark.svg">
  <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/main/docs/public/brand/mark-light.svg" height="52" alt="AllDayRec">
</picture>

# AllDayRec（全天录）

Pronounced **"all day rec"**.

### An open-source, self-hosted recorder for your whole day, so your agent knows you.

Record every day with the devices you already have: wear an open-source recorder, use your phone, or import audio from other devices. It becomes a personal memory on your own server—with playable original audio for every sentence and an MCP endpoint your AI agent can query.

[中文](README.md) | **English**

<p>
  <a href="https://apps.apple.com/app/id6838781769"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-app-store-en-20261229.svg" height="44" alt="Download on the App Store"></a>
  &nbsp;
  <a href="https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-google-play-en-20261229.svg" height="44" alt="Get it on Google Play"></a>
  &nbsp;
  <a href="https://github.com/suyiiyii/alldayrec/releases"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-android-apk-en-20261229.svg" height="44" alt="Download Android APK from GitHub Releases"></a>
</p>

<p>
  <a href="https://suyiiyii.github.io/alldayrec/demo/">Try the demo</a> ·
  <a href="https://suyiiyii.github.io/alldayrec/en/">Docs</a> ·
  <a href="https://suyiiyii.github.io/alldayrec/en/start.html">Start here</a> ·
  <a href="#quickstart">Quickstart</a> ·
  <a href="#architecture--evolution">Architecture</a> ·
  <a href="#hardware">Hardware</a> ·
  <a href="https://suyiiyii.github.io/alldayrec/SKILL.md">Let an AI agent deploy it (SKILL.md)</a>
</p>

<sub>The web UI switches between English and Chinese on the <b>Me</b> (我的) page.</sub>

<br><br>

<img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/live-en-20261229.png" width="235" align="top" alt="Live captions with real-time AI topic summary"> &nbsp; <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/timeline-feed-en-20261229.png" width="235" align="top" alt="Timeline showing an L2 Episode folded card and Daily Recap"> &nbsp; <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/episode-en-20261229.png" width="235" align="top" alt="L2 Episode detail with unified summary, interruption divider, and deduplicated todos">

<sub>Live captions & AI topic summary · Timeline with L2 Episode & Daily Recap · L2 Episode detail with lossless split</sub>

<br><br>

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![PyPI](https://img.shields.io/pypi/v/alldayrec)](https://pypi.org/project/alldayrec/)
[![Release](https://img.shields.io/github/v/release/suyiiyii/alldayrec?filter=v*&label=release)](https://github.com/suyiiyii/alldayrec/releases)
[![Android APK](https://img.shields.io/github/v/release/suyiiyii/alldayrec?filter=apk-v*&label=Android%20APK)](https://github.com/suyiiyii/alldayrec/releases)
[![Docker image](https://img.shields.io/badge/ghcr.io-alldayrec-2496ed?logo=docker&logoColor=white)](https://github.com/suyiiyii/alldayrec/pkgs/container/alldayrec)
[![GitHub stars](https://img.shields.io/github/stars/suyiiyii/alldayrec?style=flat)](https://github.com/suyiiyii/alldayrec)

`#self-hosted` `#lifelog` `#speaker-diarization` `#L2-Episode` `#MCP` `#open-hardware`

</div>

---

AllDayRec is an all-day recording and personal memory service that runs on your own server. Record from morning to night with your phone, an open-source BLE recorder, or an Anker Soundcore Work. Your server runs local voice activity detection, fixed per-device gain calibration, and local voiceprint diarization alongside your chosen cloud or local ASR and LLM—turning raw audio into live captions, an L1+L2 timeline of conversations, deduplicated to-dos and decisions, sentence-grounded `persona_v2` profiles, and daily recaps. Original audio stays under your control so every line plays back on tap, and your AI agent can search your days over MCP.

## Capabilities at a Glance

| Area | Capabilities |
|---|---|
| **Multi-Source Capture & Apps** | iPhone ([App Store](https://apps.apple.com/app/id6838781769)), Android ([Google Play](https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec) / [GitHub Releases APK](https://github.com/suyiiyii/alldayrec/releases)), browser `/record` page, and [batch audio file import](https://suyiiyii.github.io/alldayrec/en/how-to/import-recordings.html). Features iOS lock-screen Live Activity & Dynamic Island (including OTA progress), Find Nearby Recorders (LED flash, buzzer ring, custom aliases), 20% low-battery OTA guard, and a USB debug interface. |
| **Dual-Layer ASR & Local Voiceprints** | In-process FireRed Stream-VAD and ReDimNet2 voiceprints (pure-NumPy clustering; optionally offloaded to a standalone `alldayrec --infer` compute node). Cloud finalization supports **Alibaba Cloud Bailian Qwen**, **Volcengine Doubao Seed-ASR 2.0**, **StepFun**, and **AssemblyAI Universal-2**, or set `ENGINE=local` for on-device sherpa-onnx transcription; streaming drafts appear within seconds while a page is open. |
| **L1 + S1 + L2 Layered Memory** | Atomic L1 conversations stay strictly linear and immutable; opt-in **S1 semantic sentinel & Curator Agent** extracts embedded phone calls into standalone items; opt-in **L2 `Episode` aggregation** folds interrupted/resumed same-session segments into one timeline card with unified summaries, deduplicated to-dos, clickable interruption dividers, and one-tap lossless unmerge. |
| **Speaker Recognition & `persona_v2`** | Learns your own voice and remembers named people with aliases, audio evidence review, and played-media/broadcast folding. Opt-in **`persona_v2`** builds person profiles strictly from each speaker's own verified sentences with clickable playback timestamps and automatic hash-based invalidation when source transcripts change. |
| **Todo Gate & Daily Recap** | Extracts to-dos with due dates and decisions; opt-in 5-dimension **Todo Gate** folds casual non-commitments (with one-tap restore); auto-closes to-dos when later speech confirms completion or cancellation (preserving quoted evidence); writes a morning Daily Recap with a lightweight day index. |
| **FTS5 Search & Remote MCP** | SQLite FTS5 bigram full-text search with relevance ranking and highlighted sentence hits, plus `day`, `search`, `grep`, `transcript_at`, `person`, and `due` MCP tools. **Connect AI** separates **Web / Cloud AI** (per-app revocable read-only `/mcp/k/<secret>` links) from **Local Agents** (Claude Code, Codex, Cursor, Cherry Studio via `/mcp`). |
| **Audio Ownership, Sealing & Multi-Tenant** | Zero software DSP denoising—uses fixed per-device gain calibration (−26 dBov). Supports local disk or S3 / OpenDAL storage with hourly archiving and **4-tier original audio retention** (`forever` / `90d` / `30d` / `0d`). Multi-tenant isolation in one process with runtime dynamic tenant hot-mount/unmount and pluggable `AuthProvider` hooks. |
| **Export & Open Store** | Copy transcripts or export TXT / SRT; export audio as m4a / WAV; inspect standard SQLite (`live.db`) directly or via the `lr.py` CLI, with Prometheus metrics push (`VM_INGEST_URL`; standalone `--infer` exposes `/metrics`), `/api/perf`, and opt-in client profiling. |

## Interface Preview

<div align="center">

<img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/person-en-20261229.png" width="235" align="top" alt="persona_v2 person profile with sentence-grounded evidence links"> &nbsp; <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/search-en-20261229.png" width="235" align="top" alt="FTS5 bigram full-text search with ranked results"> &nbsp; <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/ios-timeline-en-20261229.png" width="235" align="top" alt="Native iPhone app timeline">

<sub>`persona_v2` sentence-grounded profile · FTS5 ranked full-text search · Native iOS app</sub>

</div>

## Architecture & Evolution

<a href="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-wide-en-light-20261230.png">
<picture>
  <source media="(max-width: 600px) and (prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-narrow-en-dark-20261230.png">
  <source media="(max-width: 600px)" srcset="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-narrow-en-light-20261230.png">
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-wide-en-dark-20261230.png">
  <img alt="AllDayRec system architecture: open-source BLE recorders, Anker Soundcore Work, phone apps, browser /record, and file import upload Opus chunks to the self-hosted server; the server handles hourly storage and audio retention, FireRed VAD, dual-layer ASR, ReDimNet2 voiceprints (optionally on a standalone --infer node), L1+S1+L2 Episode memory, persona_v2, and FTS5 indexing; Web/App, full-text search, remote MCP, and CLI read the same tenant store" src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-wide-en-light-20261230.png">
</picture>
</a>

Key architectural milestones in the current release:

1. **Storage and retention.** Local disk and S3-compatible stores are supported, including the optional OpenDAL driver. New recordings are archived by device and hour. Audio is kept forever by default. In Me, choose 90, 30 or 0 days for automatic removal. Text, summaries and to-dos remain available.
2. **Layered Memory (`L1 → S1 Curator → L2 Episode`)**: Keeps L1 physical segments strictly linear while letting S1 Curator extract standalone embedded calls and L2 `Episode` fold interrupted/resumed same-session segments—100% reversible with lossless unmerge.
3. **Decoupled Compute & Extensible Auth**: Replaced heavy ML clustering libraries with pure NumPy, supports offloading voiceprint/music/turn models to `alldayrec --infer`, and exposes runtime dynamic tenant management plus pluggable `AuthProvider` hooks.
4. **Search & Least-Privilege MCP**: Built-in SQLite FTS5 bigram search with `transcript_at` / `grep` context-window primitives; revocable `/mcp/k/<secret>` links are locked strictly to `/mcp`, default to read-only, and strip credentials from logs and metrics.

Full walkthrough: [Architecture and data flow](https://suyiiyii.github.io/alldayrec/en/explanation/architecture.html) and [Domain model](https://suyiiyii.github.io/alldayrec/en/explanation/domain-model.html).

## Quickstart

The default configuration uses one [Alibaba Cloud Bailian (DashScope)](https://bailian.console.aliyun.com/) API key (Beijing region) for both ASR and LLM. You can switch to AssemblyAI Universal-2, Volcengine, StepFun, any OpenAI-compatible LLM, or local `ENGINE=local` transcription ([How to change the ASR engine](https://suyiiyii.github.io/alldayrec/en/how-to/change-asr-engine.html)). Pick one of three ways to run:

### 1. With `uvx` (fastest)

Requires [uv](https://docs.astral.sh/uv/) (Python 3.11–3.14) and `ffmpeg`. Create a `.env` file in an empty folder:

```ini
DASHSCOPE_API_KEY=<your Bailian key>
LLM_API_KEY=<the same Bailian key>
LLM_BASE_URL=https://dashscope.aliyuncs.com/compatible-mode/v1
LLM_MODEL=qwen-plus
```

Start the server and open the `first start: ...` URL printed in the log:

```bash
uvx --env-file .env alldayrec
```

pip installation, data directory layout, and remote phone setup: [How to run with uvx or pip](https://suyiiyii.github.io/alldayrec/en/how-to/run-uvx.html).

### 2. With Docker Compose

```bash
git clone https://github.com/suyiiyii/alldayrec && cd alldayrec
cp .env.example .env    # fill in DASHSCOPE_API_KEY and LLM_API_KEY
mkdir -p data && echo '[{"id": "main", "token": "'$(openssl rand -hex 16)'", "data": "/data/main", "recordings": "/data/main/recordings"}]' > data/tenants.json && chmod 600 data/tenants.json
docker compose up -d && docker compose logs -f
```

Open `http://<server IP>:8770/?token=<your token>` (the token is in `data/tenants.json`). Ports, object storage, standalone inference nodes, and HTTPS reverse proxies: [How to deploy with Docker](https://suyiiyii.github.io/alldayrec/en/how-to/deploy-docker.html).

### 3. From source

Requires `uv`, `ffmpeg`, Node 22, and `pnpm`:

```bash
git clone https://github.com/suyiiyii/alldayrec && cd alldayrec && cp .env.example .env    # fill in your API keys
(cd web && pnpm install && pnpm build)
cd server && uv sync && set -a && . ../.env && set +a && uv run alldayrec
```

Details: [How to run from source](https://suyiiyii.github.io/alldayrec/en/how-to/deploy-without-docker.html).

### Connect a client and start recording

- **iPhone**: Install from the [App Store](https://apps.apple.com/app/id6838781769) (not currently distributed in mainland China or the EU; build from source with Xcode in those regions).
- **Android**: Install from [Google Play](https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec) or download the latest `apk-v*` APK from [GitHub Releases](https://github.com/suyiiyii/alldayrec/releases).
- **Browser**: Open `/record` to record directly from your mic, or `/import` to upload existing audio files.

Scan the QR code on the web UI's **Connect** page to pair your phone app. See [Install and connect the phone app](https://suyiiyii.github.io/alldayrec/en/how-to/install-app.html) and [Reach the server from a phone](https://suyiiyii.github.io/alldayrec/en/how-to/remote-access.html).

When several devices record at the same time, the server transcribes each source independently. Offline uploads follow each device’s recording time. A paid transcription provider may charge for each source.

## Hardware

For all-day wear, connect one of these recorders:

- **Open-source recorder**: build an `LR-X1` (Seeed XIAO nRF52840 Sense, built-in mic) or an `LR-P3` (Pro Micro nRF52840, nice!nano V2 compatible, hand-wired into a 3D-printed case). It records to a memory card all the time and syncs to the phone when connected; in the app you can find nearby recorders, flash or ring them (on models with a buzzer) and set aliases. Parts, wiring and case: [Recorder hardware](https://suyiiyii.github.io/alldayrec/en/reference/hardware.html), [`hardware/lr-p3/`](hardware/lr-p3/README.md), [`firmware/devkit/`](firmware/devkit/README.md).
- **Smaller card-shaped recorder (in development)**: our own board with onboard storage, a buzzer and a button; the firmware already supports our newer in-house recorder boards. Model name, parts list and build notes will be published after first-article testing.
- **[Anker Soundcore Work (D3200)](https://suyiiyii.github.io/alldayrec/en/how-to/bind-recorder.html#anker-soundcore-work)**: connect directly from **Add recorder** in the iPhone or Android app.

<p align="center">
  <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/hardware/lr-p3/renders/p3-assembled-4view.png" width="380" alt="LR-P3 open-source hand-wired recorder four-view render">
</p>

## Docs

Full English & Chinese documentation: [suyiiyii.github.io/alldayrec/en/](https://suyiiyii.github.io/alldayrec/en/)

- [Start here](https://suyiiyii.github.io/alldayrec/en/start.html): let an AI agent install it or follow the steps for your OS, scan the QR code with your phone and record your first conversation (Mac / Windows graphical launcher coming soon).
- [Tutorials](https://suyiiyii.github.io/alldayrec/en/tutorial/first-run.html): run your first instance and see your first transcript.
- [How-to guides](https://suyiiyii.github.io/alldayrec/en/how-to/run-uvx.html): self-hosting, phone pairing, binding recorders, importing audio, connecting MCP, multi-tenant setups, backup, and upgrades.
- [Reference](https://suyiiyii.github.io/alldayrec/en/reference/configuration.html): environment variables, HTTP API, MCP tools, CLI, data layout, model files, and hardware.
- [Explanation](https://suyiiyii.github.io/alldayrec/en/explanation/intro.html): positioning, architecture and data flow, privacy, ASR benchmarks, and [limitations & roadmap](https://suyiiyii.github.io/alldayrec/en/explanation/roadmap.html).
- Repository principles: [Product](docs/PRODUCT.md) · [Design](docs/DESIGN.md) · [Security](docs/SECURITY.md).

## Contributing

Issues and PRs are welcome: [issues](https://github.com/suyiiyii/alldayrec/issues). Local verification tiers and commit conventions: [How to contribute](https://suyiiyii.github.io/alldayrec/en/how-to/contribute.html) and [CONTRIBUTING.md](CONTRIBUTING.md).

## Privacy and the Law

Recording captures other people's voices. Inform participants and obtain consent as required by applicable local law (some jurisdictions require all-party consent). Your data stays on your own server; audio and text are sent only to the ASR and LLM providers you configure. See [Privacy: where your data goes](https://suyiiyii.github.io/alldayrec/en/explanation/privacy.html).

Anker, Soundcore and other third-party product names belong to their respective owners; this project is not affiliated with them.

## License

MIT — see [LICENSE](LICENSE). Bundled third-party components (Omi devkit, Opus, FireRedVAD post-processing, etc.) retain their respective licenses in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Star History

[![Star History Chart](https://api.star-history.com/svg?repos=suyiiyii/alldayrec&type=Date)](https://star-history.com/#suyiiyii/alldayrec&Date)
