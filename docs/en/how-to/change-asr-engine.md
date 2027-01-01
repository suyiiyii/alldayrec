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
   | `openai-compatible` | `OPENAI_ASR_BASE_URL`, `OPENAI_ASR_MODEL` |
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

- `DRAFT_ENGINE`: the engine that makes drafts while a page is open; empty means the same as `ENGINE`. With `qwen-stream`, the server streams the audio to Qwen while a page is open, so words show as they are said (needs `DASHSCOPE_API_KEY`). `qwen-stream` is available for drafts and spoken questions.
- `ENGINE_FALLBACK`: the engine to use when the main engine fails on a window (402, 451, 5xx, a timeout); empty means retry later.

All the related settings are in [Configuration](../reference/configuration.md).

## Connect a self-hosted transcription service

Keep your summary and chat settings. For a synchronous OpenAI-compatible endpoint, change three settings. Use an address reachable from the server and the model name your service advertises.

```dotenv
ENGINE=openai-compatible
OPENAI_ASR_BASE_URL=https://asr.example.com/v1
OPENAI_ASR_MODEL=Qwen/Qwen3-ASR-0.6B
```

Restart and open **Progress → Self-hosted transcription → Test connection**, or run `alldayrec diagnose` with the same environment. The check sends a 1.5-second tone to the configured endpoint without recordings or hotwords. It looks up model names only after a 404. Success confirms connectivity. Actual speech determines the available timing detail.

### Service recipes

These examples cover the formats tested with a mock service. Individual model deployments have not been tested.

- [vLLM with Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR) can use the settings above. For text-only results, set `OPENAI_ASR_TIMESTAMPS=none` to skip the timestamp request.
- For [speaches](https://github.com/speaches-ai/speaches), choose an installed Whisper model such as `Systran/faster-whisper-small`. Set `OPENAI_ASR_TIMESTAMPS=segment`. Add `OPENAI_ASR_EXTRA_FIELDS={"without_timestamps":false}` for versions requiring explicit timestamps. Choose `word` for word times if supported.
- Run [whisper.cpp](https://github.com/ggml-org/whisper.cpp/blob/master/examples/server/README.md) with `--inference-path /v1/audio/transcriptions`, or clear `OPENAI_ASR_BASE_URL` and set `OPENAI_ASR_ENDPOINT=https://asr.example.com/inference`. Use the loaded model name, for example `base`.
- **Local speech recognition** works by hosting the service on your computer, installing the local engine described above, setting `DRAFT_ENGINE=local` and leaving `ENGINE_FALLBACK` empty. Spoken questions follow the draft engine unless you set `ASR_VOICE_ENGINE`. They never use the recording fallback. Configure a local language model separately to keep summaries and answers local too.

### Data and playback

Only use a trusted service. It receives mono 16 kHz WAV audio. Choose one address. The base URL gets `/audio/transcriptions` appended. Redirects are disabled. A blank `OPENAI_ASR_API_KEY` sends no authorization header. The language model key is never used for transcription. Vocabulary is off by default. `OPENAI_ASR_HOTWORDS=terms` sends saved terms and `all` also sends names. `HOTWORDS=0` disables both. Set `OPENAI_ASR_LANGUAGE` for a language hint and `OPENAI_ASR_EXTRA_FIELDS` for additional scalar form fields as a JSON object.

The default `auto` requests `verbose_json`, tries basic JSON after HTTP 400 or 422 and remembers a successful downgrade. The service must return a synchronous JSON object with `text` or timed segments. For text alone, pauses and recording boundaries define clips, typically 8–15 seconds long. Brief replies may be shorter. Playback starts at the clip boundary. No word times are estimated. Fast exchanges within a clip may be assigned to a single speaker.

### Slow or unavailable service

Defaults are one request at a time, 120 seconds and 25,000,000 bytes per upload. Adjust `OPENAI_ASR_CONCURRENCY`, `OPENAI_ASR_TIMEOUT_S` and `OPENAI_ASR_MAX_BYTES` respectively. Finals take priority. Finals wait for a pause or up to five minutes of audio. Drafts using this service pause when more than eight minutes are pending (one full window plus three minutes). For clips of at least eight seconds, drafts also pause if a request takes over 90% of the clip duration, excluding queue time. Each response is limited to 4 MiB.

Network failures, rate limits and service errors trigger progressively longer waits. Three consecutive configuration failures pause requests. Check the URL, permissions and model. After changing environment variables, restart the AllDayRec server before testing again. Test again in the browser to resume after fixing the service. In Docker, localhost points to the container. A web page in the response suggests checking the proxy path and sign-in settings. For oversized uploads check the local, proxy and service limits.
