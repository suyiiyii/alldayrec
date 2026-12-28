<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/suyiiyii/alldayrec/main/docs/public/brand/mark-dark.svg">
  <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/main/docs/public/brand/mark-light.svg" height="48" alt="">
</picture>

# AllDayRec（全天录）

Pronounced **"all day rec"**.

### An open-source, self-hosted recorder for your whole day, so your agent knows you.

Record every day with the devices you already have: wear a recorder, use your phone, or import recordings from other devices. It all becomes a personal memory on your own server that your agent can query.

[中文](README.md) | **English**

<img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/live-captions-en-summary-20261026.gif" width="240" align="top" alt="The Live page: captions as people speak, with the AI live summary keeping up"> <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/timeline-en-named-20261026c.png" width="240" align="top" alt="Timeline: the conversation going on, due to-dos, each day's conversations"> <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/conversation-en-summary-20261026.png" width="240" align="top" alt="One conversation: the summary, to-dos and decisions, each with its audio one tap away">

Live captions · Timeline · One conversation

[iPhone · App Store](https://apps.apple.com/app/id6838781769) · [Android · Google Play](https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec) · [Android APK](https://github.com/suyiiyii/alldayrec/releases) · [Try the demo](https://suyiiyii.github.io/alldayrec/demo/)

The web UI switches to English on the 「我的」 (Me) page.

</div>

AllDayRec is an all-day recording and memory service that runs on your own server. Record from morning to night with your phone, an open-source recorder or a Feishu recorder bean, and within a minute your server turns the audio into transcripts with speakers, then into a timeline of your day: conversation summaries, the people you talked to, to-dos and a daily recap. The original audio is kept, so every line can be played back. Your agent can search your days over MCP.

## What it does

- **Use the devices you already have**: the Feishu recorder bean and the open-source recorder connect to the app and sync live; recordings from other devices can be imported; with no device at all, the Android app, the iPhone app and a browser record directly.
- **Transcribes in two layers**: the final transcript comes from a cloud ASR engine (default: Alibaba Cloud Bailian Qwen, about ¥0.05 per hour of audio), and drafts show within seconds while a page is open; `ENGINE=local` transcribes on your machine instead.
- **Knows who spoke**: it learns your own voice and remembers the names you give others; you can replay and review mislabeled speakers.
- **Remembers**: conversation summaries, to-dos with due dates, a daily recap, and full-text search.
- **Exports**: copy a conversation's transcript or export it as TXT or SRT; export the audio as m4a or WAV.
- **Opens up**: a web UI, a remote MCP endpoint (Claude Code, Codex, Cursor), a CLI.
- **Imports recordings**: audio files you already have can be [imported](https://suyiiyii.github.io/alldayrec/en/how-to/import-recordings.html) from the web page.

<div align="center">

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![PyPI](https://img.shields.io/pypi/v/alldayrec)](https://pypi.org/project/alldayrec/)
[![Release](https://img.shields.io/github/v/release/suyiiyii/alldayrec?filter=v*&label=release)](https://github.com/suyiiyii/alldayrec/releases)
[![Android APK](https://img.shields.io/github/v/release/suyiiyii/alldayrec?filter=apk-v*&label=Android%20APK)](https://github.com/suyiiyii/alldayrec/releases)
[![Docker image](https://img.shields.io/badge/ghcr.io-alldayrec-2496ed?logo=docker&logoColor=white)](https://github.com/suyiiyii/alldayrec/pkgs/container/alldayrec)
[![GitHub stars](https://img.shields.io/github/stars/suyiiyii/alldayrec?style=flat)](https://github.com/suyiiyii/alldayrec)

[Docs](https://suyiiyii.github.io/alldayrec/en/) · [Quickstart](#quickstart) · [How it compares](https://suyiiyii.github.io/alldayrec/en/explanation/intro.html#how-it-compares) · [Hardware](#hardware) · [Roadmap](https://suyiiyii.github.io/alldayrec/en/explanation/roadmap.html) · [Let an AI agent deploy it (SKILL.md)](https://suyiiyii.github.io/alldayrec/SKILL.md)

`#self-hosted` `#lifelog` `#speaker-diarization` `#MCP` `#open-hardware`

</div>

## Architecture

<a href="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-wide-en-light-name-20261026.png">
<picture>
  <source media="(max-width: 600px) and (prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-narrow-en-dark-name-20261026.png">
  <source media="(max-width: 600px)" srcset="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-narrow-en-light-name-20261026.png">
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-wide-en-dark-name-20261026.png">
  <img alt="Architecture: the open recorder, the Feishu bean and the phone mic upload through the phone app, the browser's /record page uploads directly; the self-hosted server stores the audio, then runs VAD, ASR and speakers, and an LLM writes summaries; the web UI, MCP and CLI read the results" src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-wide-en-light-name-20261026.png">
</picture>
</a>

What each part does and how the data flows: [Architecture and data flow](https://suyiiyii.github.io/alldayrec/en/explanation/architecture.html).

## Quickstart

You need an [Alibaba Cloud Bailian (DashScope)](https://bailian.console.aliyun.com/) API key, Beijing region; one key can run both the ASR and the LLM. Other engines: [How to change the ASR engine](https://suyiiyii.github.io/alldayrec/en/how-to/change-asr-engine.html). Pick one of three ways to run it.

### With uvx (the quickest)

You need [uv](https://docs.astral.sh/uv/) (Python 3.11–3.14; uv downloads one if there is none) and ffmpeg. In an empty directory, make a `.env`:

```ini
DASHSCOPE_API_KEY=<your Bailian key>
LLM_API_KEY=<the same Bailian key>
LLM_BASE_URL=https://dashscope.aliyuncs.com/compatible-mode/v1
LLM_MODEL=qwen-plus
```

Run `uvx --env-file .env alldayrec` and, on this computer, open the link in the log's `first start: ...` line. pip, the data directory and phones: [How to run with uvx or pip](https://suyiiyii.github.io/alldayrec/en/how-to/run-uvx.html).

### With Docker

```bash
git clone https://github.com/suyiiyii/alldayrec && cd alldayrec
cp .env.example .env    # fill in DASHSCOPE_API_KEY and LLM_API_KEY
mkdir -p data && echo '[{"id": "main", "token": "'$(openssl rand -hex 16)'", "data": "/data/main", "recordings": "/data/main/recordings"}]' > data/tenants.json && chmod 600 data/tenants.json
docker compose up -d && docker compose logs -f
```

Open `http://<server IP>:8770/?token=<your token>` (the token is in `data/tenants.json`). The port, time zone, image versions and public access: [How to deploy with Docker](https://suyiiyii.github.io/alldayrec/en/how-to/deploy-docker.html).

### From source

You need uv, ffmpeg, Node 22 and pnpm.

```bash
git clone https://github.com/suyiiyii/alldayrec && cd alldayrec && cp .env.example .env    # fill in the keys
(cd web && pnpm install && pnpm build)
cd server && uv sync && set -a && . ../.env && set +a && uv run alldayrec
```

Details: [How to run from source](https://suyiiyii.github.io/alldayrec/en/how-to/deploy-without-docker.html).

### Start recording

- Android: install from [Google Play](https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec) or download the latest `apk-v*` APK from [Releases](https://github.com/suyiiyii/alldayrec/releases).
- iPhone: install [AllDayRec from the App Store](https://apps.apple.com/app/id6838781769). It isn't offered in mainland China or the EU for now; there, build it from source with Xcode.
- Browser: open the web UI's `/record` page.

Installing and connecting the app: [Install and connect the phone app](https://suyiiyii.github.io/alldayrec/en/how-to/install-app.html). Reaching the server from other devices: [Reach the server from a phone](https://suyiiyii.github.io/alldayrec/en/how-to/remote-access.html).

## Hardware

For all-day wear, connect one of these recorders:

- **Open-source recorder**: build an `LR-X1` (Seeed XIAO nRF52840 Sense) or an `LR-P3` (Pro Micro nRF52840, nice!nano V2 compatible, in a 3D-printed case). It records to an SD card all the time and syncs to the phone when connected; in the app you can find nearby recorders, flash or ring them (on models with a buzzer) and set aliases. Parts, wiring and firmware: [Recorder hardware](https://suyiiyii.github.io/alldayrec/en/reference/hardware.html), [`hardware/lr-p3/`](hardware/lr-p3/README.md), [`firmware/devkit/`](firmware/devkit/README.md).
- **[Feishu recorder bean](https://suyiiyii.github.io/alldayrec/en/how-to/bind-recorder.html#feishu-recorder-bean)** (飞书录音豆): the Android app connects to it directly from **Add recorder**.

## Docs

[suyiiyii.github.io/alldayrec](https://suyiiyii.github.io/alldayrec/en/), in English and Chinese:

- [Tutorials](https://suyiiyii.github.io/alldayrec/en/tutorial/first-run.html): run it for the first time and see your first transcript.
- [How-to guides](https://suyiiyii.github.io/alldayrec/en/how-to/run-uvx.html): deploy, reach the server from a phone, bind a recorder, import recordings, connect MCP, add people, upgrade and back up.
- [Reference](https://suyiiyii.github.io/alldayrec/en/reference/configuration.html): configuration, HTTP API, MCP tools, the CLI, data layout, model files, hardware.
- [Explanation](https://suyiiyii.github.io/alldayrec/en/explanation/intro.html): what it is, architecture and data flow, privacy, the ASR benchmark.
- [Limitations and roadmap](https://suyiiyii.github.io/alldayrec/en/explanation/roadmap.html).

## Contributing

Issues and PRs are welcome: [issues](https://github.com/suyiiyii/alldayrec/issues). Local checks and commit messages: [How to contribute](https://suyiiyii.github.io/alldayrec/en/how-to/contribute.html); code boundaries, CI and release builds: [CONTRIBUTING.md](CONTRIBUTING.md).

## Privacy and the law

You are recording other people. Tell them, ask for consent where it is needed, and follow the law where you live; some places require every party's consent. The data stays on your server; audio and text go to the ASR service and the LLM you choose, see [Privacy: where your data goes](https://suyiiyii.github.io/alldayrec/en/explanation/privacy.html).

Feishu, Plaud and other product names belong to their owners; this project is not affiliated with any of them.

## License

MIT, see [LICENSE](LICENSE). Bundled third-party code (the Omi devkit, Opus, FireRedVAD's post-processor and others) keeps its own license: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Star history

[![Star History Chart](https://api.star-history.com/svg?repos=suyiiyii/alldayrec&type=Date)](https://star-history.com/#suyiiyii/alldayrec&Date)
