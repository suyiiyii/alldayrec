---
type: how-to
description: "Change the ASR engine for final transcripts with ENGINE in .env (default qwen), or use ENGINE=local with no ASR key. Also draft and fallback engines."
---

# How to change the ASR engine

`ENGINE` in `.env` decides which ASR engine makes the final transcript; the default is `qwen` (Alibaba Cloud Bailian). For how the engines differ, see [Architecture and data flow](../explanation/architecture.md#two-transcription-layers) and [ASR benchmark](../explanation/asr-benchmark.md).

## Switch engines

1. In `.env`, set `ENGINE` to one of the values in the table, and fill in the key it needs:

   | `ENGINE` | Needs |
   |---|---|
   | `qwen` | `DASHSCOPE_API_KEY` |
   | `volc` | `VOLC_ASR_KEY` |
   | `stepfun-sse` | `STEPFUN_API_KEY` |
   | `stepfun` | `STEPFUN_API_KEY`, plus your own upload bridge and file-mode ASR service: `ASR_UPLOAD_BRIDGE_URL`, `ASR_UPLOAD_BRIDGE_TOKEN`, `ASR_SERVICE_URL`, `ASR_SERVICE_BASIC_AUTH` |
   | `stepfun-file` | Your own upload bridge and file-mode ASR service: `ASR_UPLOAD_BRIDGE_URL`, `ASR_UPLOAD_BRIDGE_TOKEN`, `ASR_SERVICE_URL`, `ASR_SERVICE_BASIC_AUTH` |
   | `assemblyai` | `ASSEMBLYAI_API_KEY` (optional: `ASSEMBLYAI_BASE_URL`, `ASSEMBLYAI_SPEECH_MODEL`, `ASSEMBLYAI_LANGUAGE`, `ASSEMBLYAI_SPEAKER_LABELS`) |
   | `local` | No key |

2. Restart the server. With Docker, run `docker compose up -d`: Compose recreates the container with the new `.env`.

When a key is missing, the server doesn't start, and the log says `not set: <missing variable> (see .env.example)`. When `ENGINE` is misspelled, the log lists the valid values.

Whichever engine you use, you need the three LLM settings (`LLM_BASE_URL`, `LLM_API_KEY`, `LLM_MODEL`).

## Using AssemblyAI Universal-2: `ENGINE=assemblyai`

For English or multilingual batch transcription with engine-side speaker diarization, set `ENGINE=assemblyai` and configure `ASSEMBLYAI_API_KEY` in `.env`:

```ini
ENGINE=assemblyai
ASSEMBLYAI_API_KEY=<your AssemblyAI key>
# Use https://api.eu.assemblyai.com for EU data residency
ASSEMBLYAI_BASE_URL=https://api.assemblyai.com
ASSEMBLYAI_SPEECH_MODEL=universal-2
# Leave empty for automatic language detection, or set e.g. en / zh
ASSEMBLYAI_LANGUAGE=
ASSEMBLYAI_SPEAKER_LABELS=1
```

By default it uses `universal-2` with single-session speaker labels, refined by local voiceprints for cross-conversation speaker identity; hotwords are passed through automatically unless `HOTWORDS=0`.

## No ASR key at all: `ENGINE=local`

`local` runs the X-ASR zh-en model with sherpa-onnx in the server process. It outputs text only, and speakers come from the server's own voiceprints. On far-field audio, it does worse than `qwen`.

It needs the `local` extra: the Docker image has it already; with uvx or pip, install `alldayrec[local]` (see [How to run with uvx or pip](./run-uvx.md)); from source, run `uv sync --extra local`.

Set these values in `.env`:

```ini
ENGINE=local
DRAFT_ENGINE=local
ENGINE_FALLBACK=
```

Also fill in `LLM_BASE_URL`, `LLM_API_KEY` and `LLM_MODEL` for summaries and questions. With `DRAFT_ENGINE=local`, drafts while a page is open also run on your CPU; they update in audio windows.

The first transcription request downloads the X-ASR model tarball (about 136 MB) and loads the model, after the startup log says `ready`. This takes time depending on the network and CPU. Import a short recording and wait for its transcript before starting all-day recording. The model stays in `MODELS_DIR`, which defaults to `data/models` in Docker's mounted data directory, for reuse. If the download is slow, set `LOCAL_ASR_URL` to the same tarball's address on a mirror; the server checks the file against its sha256.

## Drafts and fallback

- `DRAFT_ENGINE`: the engine that makes drafts while a page is open; empty means the same as `ENGINE`. With `qwen-stream`, the server streams the audio to Qwen while a page is open, so words show as they are said (needs `DASHSCOPE_API_KEY`). `qwen-stream` works only as `DRAFT_ENGINE`.
- `ENGINE_FALLBACK`: the engine to use when the main engine fails on a window (402, 451, 5xx, a timeout); empty means retry later.

All the related settings are in [Configuration](../reference/configuration.md).
