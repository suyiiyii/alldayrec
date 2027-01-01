---
type: how-to
description: "用 .env 里的 ENGINE 更换定稿用的语音识别引擎（默认千问），或者用 ENGINE=local 在本机转写、不需要语音识别 key。也讲初稿和兜底引擎。"
---

# 如何更换语音识别引擎

定稿用哪个语音识别引擎由 `.env` 里的 `ENGINE` 决定，默认是 `qwen`（阿里云百炼）。各引擎的差别见[架构与数据流](../explanation/architecture.md#两层转写)和[语音识别评测](../explanation/asr-benchmark.md)。

## 换引擎

1. 在 `.env` 里把 `ENGINE` 改成下表中的一个，并填上它需要的 key：

   | `ENGINE` | 需要 |
   |---|---|
   | `qwen` | `DASHSCOPE_API_KEY` |
   | `volc` | `VOLC_ASR_KEY` |
   | `stepfun-sse` | `STEPFUN_API_KEY` |
   | `stepfun` | `STEPFUN_API_KEY`，以及你自己的上传桥和文件模式语音识别服务：`ASR_UPLOAD_BRIDGE_URL`、`ASR_UPLOAD_BRIDGE_TOKEN`、`ASR_SERVICE_URL`、`ASR_SERVICE_BASIC_AUTH` |
   | `stepfun-file` | 你自己的上传桥和文件模式语音识别服务：`ASR_UPLOAD_BRIDGE_URL`、`ASR_UPLOAD_BRIDGE_TOKEN`、`ASR_SERVICE_URL`、`ASR_SERVICE_BASIC_AUTH` |
   | `assemblyai` | `ASSEMBLYAI_API_KEY`（可选：`ASSEMBLYAI_BASE_URL`、`ASSEMBLYAI_SPEECH_MODEL`、`ASSEMBLYAI_LANGUAGE`、`ASSEMBLYAI_SPEAKER_LABELS`） |
   | `openai-compatible` | `OPENAI_ASR_BASE_URL`, `OPENAI_ASR_MODEL` |
   | `local` | 不需要 key |

2. 重启服务器。Docker 里运行 `docker compose up -d`，Compose 会用新的 `.env` 重建容器。

缺 key 时服务器不会启动，日志里会写 `not set: <缺的变量> (see .env.example)`。`ENGINE` 写错时，日志里会列出可选的值。

大模型的三项（`LLM_BASE_URL`、`LLM_API_KEY`、`LLM_MODEL`）不管用哪个引擎都要填。

## 使用 AssemblyAI Universal-2：`ENGINE=assemblyai`

需要英文或多语种批量转写（含引擎说话人分离）时，可将 `ENGINE` 设为 `assemblyai`，并在 `.env` 中填入 `ASSEMBLYAI_API_KEY`：

```ini
ENGINE=assemblyai
ASSEMBLYAI_API_KEY=<你的 AssemblyAI key>
# 欧盟数据驻留可改为 https://api.eu.assemblyai.com
ASSEMBLYAI_BASE_URL=https://api.assemblyai.com
ASSEMBLYAI_SPEECH_MODEL=universal-2
# 留空启用自动语种检测；固定语种可填 en、zh 等
ASSEMBLYAI_LANGUAGE=
ASSEMBLYAI_SPEAKER_LABELS=1
```

默认启用 `universal-2` 模型与单场说话人分离，再由服务端本地声纹完成跨对话认人与校准；热词会随请求透传（`HOTWORDS=0` 可关闭）。

## 不用任何语音识别 key：`ENGINE=local`

`local` 在服务器进程里用 sherpa-onnx 跑 X-ASR 中英模型，只出文字，说话人靠服务器自己的声纹区分；远场录音的效果比 `qwen` 差。

它要装 `local` 这一组依赖：Docker 镜像里已经有了；用 uvx 或 pip 运行时装 `alldayrec[local]`（见[如何用 uvx 或 pip 运行](./run-uvx.md)）；从源码运行时用 `uv sync --extra local`。

在 `.env` 里设置：

```ini
ENGINE=local
DRAFT_ENGINE=local
ENGINE_FALLBACK=
```

再填好 `LLM_BASE_URL`、`LLM_API_KEY`、`LLM_MODEL`，供总结和问答使用。`DRAFT_ENGINE=local` 让页面开着时的初稿也在本机转写；初稿按音频窗口更新。

首次转写请求会下载约 136 MB 的 X-ASR 模型包并加载模型，这一步在启动日志的 `ready` 之后发生，耗时取决于网络和 CPU。建议先导入一段短录音，等转写完成后再开始全天录音。模型保存在 `MODELS_DIR`，Docker 默认是挂载的数据目录里的 `data/models`，后续复用。下载慢的话，把 `LOCAL_ASR_URL` 设成同一个模型包在镜像站上的地址；文件按 sha256 校验。

## 初稿和兜底

- `DRAFT_ENGINE`：页面开着时出初稿用的引擎，空着就和 `ENGINE` 一样。设成 `qwen-stream` 会在页面开着时把音频流式推给千问，边说边出字（需要 `DASHSCOPE_API_KEY`）。`qwen-stream` 可用于初稿和语音提问。
- `ENGINE_FALLBACK`：主引擎在某个窗口上失败（402、451、5xx、超时）时改用这个引擎；空着就稍后重试。

所有相关变量见[配置项](../reference/configuration.md)。

## 接入自建转写服务

已有同步的 OpenAI 格式转写服务时，保留现有的总结和问答配置，只改三项。将示例域名换成服务器能访问的地址，模型名照服务实际提供的填写。

```dotenv
ENGINE=openai-compatible
OPENAI_ASR_BASE_URL=https://asr.example.com/v1
OPENAI_ASR_MODEL=Qwen/Qwen3-ASR-0.6B
```

重启后到「处理进度 → 自建转写服务 → 测试连接」，或在相同环境中运行 `alldayrec diagnose`。测试会向配置的转写地址发送 1.5 秒合成音，不带录音或热词。只有转写返回 404 时才会尝试查询模型列表。连接成功只能说明请求能完成，定位精度以实际语音结果为准。

### 按服务选择设置

以下配方按接口格式编写，使用模拟服务验证，未逐一运行这些模型。

- [vLLM + Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR) 可从上面的配置开始。确定服务只返回文字时加 `OPENAI_ASR_TIMESTAMPS=none`，省去尝试时间戳的请求。
- [speaches](https://github.com/speaches-ai/speaches) 使用已安装的 Whisper 模型名，例如 `Systran/faster-whisper-small`。设 `OPENAI_ASR_TIMESTAMPS=segment`，需要显式开启时间信息的版本再加 `OPENAI_ASR_EXTRA_FIELDS={"without_timestamps":false}`。需要词级时间且服务支持时改用 `word`。
- [whisper.cpp](https://github.com/ggml-org/whisper.cpp/blob/master/examples/server/README.md) 可用 `--inference-path /v1/audio/transcriptions`，或清空 `OPENAI_ASR_BASE_URL` 并填写完整的 `OPENAI_ASR_ENDPOINT=https://asr.example.com/inference`。模型名填服务加载的模型，例如 `base`。
- **语音全本地**可把上述服务也部署在自己的电脑上，设 `DRAFT_ENGINE=local`，按前文安装本地引擎，留空 `ENGINE_FALLBACK`。语音提问默认跟随初稿引擎，单独指定用 `ASR_VOICE_ENGINE`。提问不会使用录音的备用引擎。若希望总结和问答也留在本地，请另外配置本地大模型。

### 数据去向和定位

服务接收单声道 16 kHz WAV。只向信任的服务发送录音。地址二选一，基础地址会自动追加 `/audio/transcriptions`，不跟随跳转。`OPENAI_ASR_API_KEY` 留空时不发密钥，也不借用总结服务的密钥。热词默认关闭，`OPENAI_ASR_HOTWORDS=terms` 发送手工术语，`all` 还包括人名。`HOTWORDS=0` 关闭两者。语言可用 `OPENAI_ASR_LANGUAGE` 指定，额外表单参数用 `OPENAI_ASR_EXTRA_FIELDS` 填简单 JSON 对象。

默认 `auto` 先请求 `verbose_json`，遇到 400 或 422 改试普通 JSON，成功后记住这个选择。只返回文字时，按停顿和录音断点分块，通常每块 8–15 秒。短回复可能更短。回放定位到块首，每块只标一个说话人，抢话可能分不清。没有逐字时间估算。服务需同步返回含 `text` 或时间段的 JSON。

### 转写变慢或断开

默认一次发一个请求，每次限 120 秒、25,000,000 字节，分别由 `OPENAI_ASR_CONCURRENCY`、`OPENAI_ASR_TIMEOUT_S`、`OPENAI_ASR_MAX_BYTES` 控制。定稿优先。定稿通常等到停顿或攒满 5 分钟才提交。未定稿的音频超过 8 分钟（正常的一块再加 3 分钟）时，暂停使用该服务的初稿。对至少 8 秒的语音片段，如果请求耗时超过片段时长的 90%，也会暂时让初稿让路。排队时间不计入耗时。每次响应最多接收 4 MiB。

网络故障、限流或服务忙时自动延长重试间隔。连续三次配置错误后暂停请求。检查地址、权限和模型名，改了环境变量需先重启 AllDayRec 服务，再测试连接。服务恢复后可在网页重新测试解除暂停。Docker 内的 localhost 指向容器自己。若收到网页，请核对代理路径和登录设置。上传过大时检查本地限制、代理和转写服务的上传限制。
