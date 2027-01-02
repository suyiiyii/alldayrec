---
type: reference
---

# 配置项

首次用默认千问引擎启动 `alldayrec` 时，可以不填密钥。在电脑上打开终端打印的会话链接，验证百炼北京区密钥，确认允许局域网访问。服务端随后下载模型并打开连接页。已有完整的环境变量配置仍按原方式启动。其他引擎请按下表设置环境变量。

## 本机安装与诊断

- 向导只监听 `127.0.0.1`。密钥写入数据目录的 `dashscope.key`（Unix 权限为 `0600`，Windows 仅允许当前用户访问），同时用于千问和默认的 `qwen-plus`。通过验证并确认后写入 `lan.enabled`。若显式设置了 `HOST`，正式服务仍按该地址监听，设为回环地址时手机无法连接。停止服务并移走此标记可重新进入向导。
- `alldayrec status` 和 `alldayrec diagnose` 输出 JSON，可用 `--port` 选择端口。诊断检查健康端点、监听配置、接口类型、磁盘、ffmpeg 与模型列表访问权限，不发送录音。模型列表可访问不保证所有模型都有额度。
- `alldayrec set-key` 从标准输入读取一行或交互式隐藏输入。更新后重启，首次仍需在网页中确认。Docker 请先在宿主机配置环境变量，再在连接页填写手机能访问的宿主机地址和映射端口。
- 连接页提供二维码和待批准请求。向导开启局域网时默认启用发现与直连配对。已有部署须显式设 `PAIRING_ENABLED=1`，仅适用于可信直连网络。设为 `0` 关闭。HTTP 不加密，请勿在公网或反代后开启。mDNS 只在局域网接口上广播。通过 Tailscale 直连或多播不可用时，可在连接页选择手机能访问的地址后扫码。
- `alldayrec pair list` 列出请求。核对手机与电脑上的六位数字后，运行 `alldayrec pair approve <request_id>`，不一致则运行 `alldayrec pair reject <request_id>`。多账号用 `--tenant <id>` 选择授权账号。

## tenants.json

一个 JSON 数组，每个人（租户）一条。权限必须是 600。

```json
[{"id": "main", "token": "<token>", "data": "/data/main", "recordings": "/data/main/recordings"}]
```

| 字段 | 说明 |
|---|---|
| `id` | 租户名，用在日志和监控指标里 |
| `token` | App 和网页发来的 token（`Authorization: Bearer` 或 cookie） |
| `data` | 数据目录：`live.db` 等，见[数据目录](./data.md) |
| `recordings` | 录音目录 |
| `lang` | 可选。大模型给这个人写的内容（摘要、待办、实时分析、每日回顾、「问 AI」回答等）用的语言：`zh` 或 `en`。不写时用 `UI_LANG`，`UI_LANG` 也没有时是 `zh`。在网页「我的」页切换语言（`PUT /api/lang`）之后，以切换的结果为准，记在这个人的数据库里，重启后也保留 |
| `sound` | 可选，默认 `false`。`true`：设了 `SOUND_MODEL` 时给这个人的录音自动算环境声音（见下面的[环境声音](#可选-环境声音)）。写没写都一样：设了 `SOUND_MODEL`，修剪就要等环境声音算完 |
| `memory_capture` | 可选，默认 `false`。为该账号启用[可选长期记忆](../explanation/domain-model.md#可选长期记忆)。短对话转写也会发给已配置的摘要模型，内置问答可检索有来源的记录。请先查看[数据去向](../explanation/privacy.md#可选长期记忆)。 |
| `seg_emb` | 可选，默认 `false`。`true`：定稿时每个识别分段算出的声纹（ReDimNet2，fp16）存进这个人 `live.db` 的 `seg_emb` 表，不多做任何计算，也不改识别结果。存的是佩戴者附近所有人的声纹，见[隐私](../explanation/privacy.md)。每天约 3 千个分段时约 1.1 MB/天（每个向量 384 字节）。只管存，不让 AI 助手读，那是 `voice_tools` |
| `persona_v2` | 可选，默认 `false`。`true`：人物档案改用这个人自己说的原句当证据，不再用摘要要点；只给命名过的人写，碎片、人多场景里吸走大部分说话的标签、对 AI 说的话、外放媒体和口述都不当证据；改了标签以后旧档案作废。见[隐私](../explanation/privacy.md#人物档案)。`false` 时用摘要生成档案，纠正说话人后会隐藏相关的旧档案。每次生成最多约 2 万个输入 token |
| `voice_tools` | 可选，默认 `false`。`true`：接入的 AI 助手（MCP 的 `voiceprint`、`voice_compare`、`voice_nearest`，HTTP 的 `GET /api/voiceprint*`）可以读任意一句（或句里一段）的声纹，和别的句子、认出名字的人、「我」、对话里的标签比相似度，用来自己核对是谁说的。只读：`seg_emb` 存过的直接用，没存的从录音现算、算完不存，所以不开 `seg_emb` 也能用。现算一次最多 15 秒录音，整个进程同时只算一个，多的立刻返回「正在算别的声纹」；用推理服务（`INFER_URL`）时只试一次、最多 10 秒，失败后 30 秒内直接报错；推理服务被标成故障时也直接报错，等定稿的调用把它恢复。都不影响定稿。`false` 时这些工具和接口都不存在。和 `seg_emb` 是两个独立的决定：`seg_emb` 管「把所有人的声纹存进库」，`voice_tools` 管「允许 AI 助手读声纹」。见[隐私](../explanation/privacy.md) |
| `place` | 可选，默认 `false`。`true`：每段对话写完摘要后，再单独调用一次大模型（`calls` 里记作 `place`），根据转写、这段的环境声音和时间推断「可能在哪里」，附上依据（哪句话、哪类声音），存进摘要的 `place` 字段，显示在对话页摘要顶部；没把握时不显示，医院、宗教场所、警局法院这类敏感场所默认不推断（见下面的 `place_sensitive`）。摘要的其他字段一个不改，人物档案不受影响。见[隐私](../explanation/privacy.md#可能在哪里)。`false` 时和以前完全一样。每段约 6 千个输入 token（主要是转写） |
| `place_async` | 可选，默认 `false`。与 `place` 同时开启后，租户的独立后台任务处理新摘要的地点。切换开关需要重新挂载租户。首次启用不重算历史，进程重启后继续未完成的工作。切换地点权限时放弃旧任务。关闭此选项恢复原来的串行调用，关闭 `place` 则不再分析地点。 |
| `place_sensitive` | 可选，默认 `false`。开了 `place` 时才有用。`true`：看病的地方、宗教场所、政治集会、警局法院、戒断机构、性少数相关场所也照常推断和显示，提示词去掉这类禁令（`prompt_version` 3），代码也不再按敏感词过滤；要有原句依据等其他规则不变。见[隐私](../explanation/privacy.md#可能在哪里)。`false` 时和没有这个开关完全一样 |
| `media_view` | 可选，默认 `false`。`true`：摘要按三类分开录音里的声音（`prompt_version` 25）：外放媒体（视频、电视、播客等，`media_spans`），广播、提示音和音乐（地铁报站、导航、纯音乐，`broadcast_spans`），其余是现场说话；免提打电话、线上会议算现场，对方是参与者。两类都不进摘要正文、人物、待办和决定。对话页原文里每段外放标「外放」、广播标「广播/提示音」，灰显并默认折叠，旁边的「改回现场」把这一段改成现场说话，之后重新生成摘要也保留；改错了在同一位置点「恢复为外放」（或「恢复为广播/提示音」）撤销。把标签改名成别人、声纹确认答「是」教别人的声纹时，这两类里的句子不学；改名成「我」用的是这个标签整体的声纹，不逐句跳过，只有大半落在这两类里的标签不当候选；AI 助手读到的原文（MCP 的 `transcript`、「问 AI」）在这些行上标（外放）、（广播）。见[隐私](../explanation/privacy.md#外放和广播)。已有摘要不重写，要重做用 `resummarize --version 23`（见[数据目录](./data.md)）。`false` 时和以前完全一样 |
| `client_perf` | 可选，默认 `false`。`true`：接受网页与 App WebView 上报的脱敏性能事件（`POST /api/perf/client`），存入该租户的 `perf_client` 表并聚合输出 `lr_client_*` Prometheus 指标，不含任何转写正文或音频。`false` 时拒收（403）且零采集 |
| `curator` | 可选，默认 `false`。`true`：启用 S1 摘要期语义策展 Agent（`curator.py`），在摘要语义哨兵标出疑似 `detached_spans` 且 `curated_depth=0` 时，仅调用 4 个库内只读工具核实并原子拆出独立插播通话（支持无损拆回）。多租户下默认按租户显式开启；单租户也可在 `.env` 设 `CURATOR_ENABLED=1` |
| `episodes` | 可选，默认 `false`。`true`：启用 L2 `Episode` 同场聚合（`episodes.py`），在 L1 摘要与 S1 Curator 落定后，惰性聚合近 60 分钟内被打断或短暂离席后续接的多段 L1 对话（成员 ≥ 2），生成统一摘要与去重待办/决定，时间线折叠为单张逻辑卡片，支持一键无损拆回（`POST /api/episode/{id}/unmerge`）。多租户下默认按租户显式开启；单租户也可在 `.env` 设 `EPISODES_ENABLED=1` |
| `todo_gate` | 可选，默认 `"off"`，取 `"off"` / `"shadow"` / `"on"`。`"shadow"`：每次对话摘要生成或重算完成（`status=done`）且含**尚未判过的候选待办 id** 时，另起独立后台任务，仅对未判过的待办 id 跑 L0 规则（R1 纯即时词、R2 同对话冗余、R3 7 天内跨对话重复长原句；显式提醒「提醒我 / 帮我记 / 记一下 / 别忘了 / 加到提醒事项」跳过 R1、R3 与 5 维门控一律保留，仅同对话同一 `(at, owner)` 抽出重复条目时 R2 照常折叠多余副本）和 5 维大模型门控（`calls` 里记作 `todo_gate`，复用 `LLM_*` 配置；出错或超时一律 fail-open 保留），已判过的待办（含用户手动恢复的 `restored_at`）不重判、不覆盖，不阻塞摘要 worker（每租户后台门控并发受 `TODO_GATE_CONCURRENCY` 限制，默认 `2`），把判定写进 `todo_gate` 表，不删不改原始待办，界面和自动整理（`todo_auto`）完全照旧。`"on"`：对话页把被折叠的待办收进「已折叠 N 条」，可展开查看原因并一键「恢复」（持久化，支持撤销）；`/todos`、人物页、每日回顾、`todo_auto`（自动整理列表、计数与跟踪池）与 AI 助手查询（含对话详情）只看保留或已恢复的待办。服务启动时不会自动回填未触发重算的历史旧对话。`"off"` 时完全不运行门控 |

- 位置：`DATA_DIR/tenants.json`（见下面的 `DATA_DIR`）。Docker 镜像里 `DATA_DIR` 是 `/data`，也就是宿主机的 `data/tenants.json`。
- 文件不存在时，服务器第一次启动会生成一个：一个租户 `main`，随机 token，目录是 `DATA_DIR/main` 和 `DATA_DIR/main/recordings`，并在日志里写出登录链接 `http://127.0.0.1:<PORT>/connect?token=<token>`。
- `id`、`token`、`data`、`recordings` 在租户之间都不能重复。
- 只有一个租户时 token 可以为空，这时不做认证，服务器只能放在 `127.0.0.1` 上。有多个租户时每个都必须有 token。
- 服务器只在启动时读这个文件。

## .env

[`.env.example`](https://github.com/suyiiyii/alldayrec/blob/main/.env.example) 列出了下面每一项并附有注释。「示例值」是 `.env.example` 里写的值，复制成 `.env` 后就是你的起点；「不设时」是变量完全不存在时代码里的默认值。

`.env` 里的注释要单独占一行：Docker Compose 会把 `VAR=   # 注释` 读成值 `# 注释`。

### 必填：语音识别

| 变量 | 示例值 | 不设时 | 说明 |
|---|---|---|---|
| `ENGINE` | `qwen` | `qwen` | 定稿层的语音识别引擎：`qwen`、`volc`、`stepfun-sse`、`stepfun`、`stepfun-file`、`assemblyai`、`openai-compatible`、`local`。见[如何更换语音识别引擎](../how-to/change-asr-engine.md) |
| `DASHSCOPE_API_KEY` | 空 | — | 阿里云百炼（DashScope）的 key，北京区。`qwen` 和 `qwen-stream` 用 |

### 必填：大模型

用于对话摘要、待办、「问 AI」和每日回顾。可以是任何支持工具调用和 `response_format` 为 `json_object` 的 OpenAI 兼容 `POST /chat/completions` 接口：云服务，或者你自己运行的服务（vLLM、llama.cpp、Ollama）。

| 变量 | 示例值 | 不设时 | 说明 |
|---|---|---|---|
| `LLM_BASE_URL` | `https://dashscope.aliyuncs.com/compatible-mode/v1` | 必填 | 接口地址，服务器在后面加 `/chat/completions` |
| `LLM_API_KEY` | 空 | 必填 | 接口的 key；用示例的百炼兼容模式时和 `DASHSCOPE_API_KEY` 是同一把 |
| `LLM_MODEL` | `qwen-plus` | 必填 | 模型名 |
| `ASK_LLM_BASE_URL`、`ASK_LLM_API_KEY`、`ASK_LLM_MODEL`、`ASK_LLM_EXTRA` | 空 | 回落 `LLM_*` / `{}` | 可选。「问 AI」主回答（`kind=ask`）专用模型与额外 JSON 请求字段（例如关闭推理思考）。未设的字段逐项回落到 `LLM_*` |
| `SUB_LLM_BASE_URL`、`SUB_LLM_API_KEY`、`SUB_LLM_MODEL`、`SUB_LLM_EXTRA` | 空 / `qwen-flash` | 回落 `ASK_LLM_*` → `LLM_*` | 可选。「问 AI」跨多天深度提问并行筛查与原文提取子调用（`kind=ask_sub`）专用轻量模型；未设字段逐项回落到 `ASK_LLM_*` → `LLM_*`（同厂商换模型只需填 `SUB_LLM_MODEL`；若跨厂商使用不同服务商，请成套配置 `SUB_LLM_BASE_URL`、`SUB_LLM_API_KEY` 与 `SUB_LLM_MODEL`） |
| `DEEP_ASK_CONCURRENCY`、`DEEP_ASK_TIMEOUT_S` | `8`、`35` | `8`、`35` | 可选。跨多天深度提问并发分片上限（1–16）与 Map 阶段总超时秒数；超时后自动取消未回分片并基于已回证据整理回答 |
| `LLM_FALLBACK_BASE_URL`、`LLM_FALLBACK_API_KEY`、`LLM_FALLBACK_MODEL` | `https://api.deepseek.com`、空、`deepseek-chat` | 不切换 | 备用接口，三个都设了才生效。任何一次大模型调用（摘要、问 AI、回顾等）超时、返回 429 或 5xx、连不上时，改用它再试一次；返回 4xx 时不换（请求本身有问题）。流式回答已经开始输出后不再换。每次调用在调用记录里各占一行，备用的模型名前面加 `fallback:` |

### 可选

| 变量 | 示例值 | 不设时 | 说明 |
|---|---|---|---|
| `DATA_DIR` | 空 | 用户数据目录：Linux 是 `~/.local/share/alldayrec`（设了 `XDG_DATA_HOME` 时是它下面的 `alldayrec`），macOS 是 `~/Library/Application Support/alldayrec` | `tenants.json` 所在的目录；`MODELS_DIR` 不设时模型文件在它下面的 `models`，第一次启动生成的租户在它下面的 `main`。Docker 里固定为 `/data` |
| `MODELS_DIR` | 空 | `DATA_DIR/models` | 模型文件目录，绝对路径、可写；缺的文件启动时下载到这里。Docker 里固定为 `/data/models` |
| `PORT` | `8770` | `8770` | 监听端口。Docker Compose 里固定为 `8770` |
| `HOST` | `127.0.0.1` | `127.0.0.1` | 监听地址；反向代理在另一台机器上时设 `0.0.0.0`。Docker Compose 里固定为 `0.0.0.0` |
| `HOLD_STALE_S` | `1200` | `1200` | 手机持续上报补传 hold，但 hold 之前这么多秒没有新音频到达，就继续定稿；静默手机仍等最多 12 小时，静默超过 5 分钟后回来重新获得宽限期。之后到的更早录音按迟到音频补转写（见 `LATE_SETTLE_S`）。设得很大（如 `315360000`）可实际关闭无进展超时；`0` 会立即过期，不是关闭 |
| `DRAFT_ENGINE` | 空 | 同 `ENGINE` | 初稿层（页面开着时）的引擎；另可设 `qwen-stream`：页面开着时把音频流式推给千问（百炼 qwen-audio-3.1-asr-flash-streaming，用 `DASHSCOPE_API_KEY`），边说边出字 |
| `ASR_VOICE_ENGINE` | 空 | 同初稿 | 语音提问专用，不使用录音的备用引擎。 |
| `ENGINE_FALLBACK` | 空 | 无 | `ENGINE` 或 `DRAFT_ENGINE` 在某个窗口上失败（402、451、5xx、超时）时改用的引擎；空着就稍后重试 |
| `LOCAL_TERMS_TENANTS` | | | 逗号分隔的租户 ID。仅为选中租户开启[本地搜索词](../how-to/add-terms.md)，留空关闭 |
| `LOCAL_TERMS_SEEDS` | `{}` | `{}` | 按租户给出的 JSON 对象，每个值为最多 50 个种子词的数组 |
| `HOTWORDS` | `1` | `1` | 设成 `0` 时不给任何语音识别引擎传热词（[热词和术语](../how-to/add-terms.md)）；摘要和问答的提示词照样带 |
| `VOLC_ASR_KEY` | 空 | — | 火山方舟 Agent Plan 的 API key，`volc` 用 |
| `STEPFUN_API_KEY` | 空 | — | 阶跃星辰的 key，`stepfun`、`stepfun-sse` 用 |
| `STEPFUN_SSE_URL` | 空 | `https://api.stepfun.com/v1/audio/asr/sse` | 阶跃 SSE 接口；默认是按量付费的地址，Step Plan 用 `.../step_plan/v1/audio/asr/sse` |
| `LOCAL_ASR_URL` | 空 | k2-fsa/sherpa-onnx 的 GitHub Release | `local` 的模型包（约 136 MB）从哪里下载；镜像站上同一个模型包也行（按 sha256 校验） |
| `ASSEMBLYAI_API_KEY` | 空 | — | AssemblyAI 的 API key，`assemblyai` 用 |
| `ASSEMBLYAI_BASE_URL` | 空 | `https://api.assemblyai.com` | AssemblyAI 接口基址；欧盟数据驻留可设 `https://api.eu.assemblyai.com`，也可填自建代理 |
| `ASSEMBLYAI_SPEECH_MODEL` | 空 | `universal-2` | AssemblyAI 的 `speech_models` 列表（逗号分隔），默认 `universal-2` |
| `ASSEMBLYAI_LANGUAGE` | 空 | 空（自动检测） | AssemblyAI 固定语言代码（`language_code`，如 `en`、`zh`）；留空时启用 `language_detection=true` |
| `ASSEMBLYAI_SPEAKER_LABELS` | `1` | `1` | AssemblyAI 单场说话人分离（`speaker_labels`）；设 `0` 关闭 |
| `UI_LANG` | `zh` | `zh` | 大模型写的内容（摘要、待办、实时分析、每日回顾、「问 AI」回答等）用的语言：`zh` 或 `en`。`tenants.json` 里的 `lang` 优先。没选过语言的浏览器打开网页时也用它；App 的界面不受影响 |
| `RECAP_AT` | `07:00` | `07:00` | 按账号当地时间生成前一天的回顾。留空关闭自动生成，手动重写和过期待办整理仍可用 |
| `SPLIT_MIN_S` | `600` | `600` | 一段对话从开始到结束至少这么多秒时，写摘要前多做一次大模型调用，看其中是否从某处起已是另一段互不相干的对话（只按 5 分钟静默切分，商场、路上的人声会把几段连成一段），是就从那里切开，各段分别写摘要；`0` 表示不切。迟到音频不会把切开的两段重新合并。这次调用带 `reasoning_effort`，需要接受它的接口（推理模型）；用的模型不支持时设为 `0`。已有的对话用 `python -m alldayrec.split --since YYYY-MM-DD` 回填（见该文件开头的说明） |
| `CURATOR_ENABLED` | 空 | 空（按租户配置） | S1 摘要期 Curator Agent 全局控制：`0` 全局禁用；多租户下请在 `tenants.json` 按租户设 `"curator": true`；`1` 仅在单租户下全局开启 |
| `EPISODES_ENABLED` | 空 | 空（按租户配置） | L2 `Episode` 同场聚合全局控制：`0` 全局禁用；多租户下请在 `tenants.json` 按租户设 `"episodes": true`；`1` 仅在单租户下全局开启 |
| `LATE_SETTLE_S` | `180` | `180` | 迟到音频停止增长后等待的秒数；设备结束、释放补传等待，或录音豆的状态报告说手机既不缺豆子上的录音、也没有待传的块时，立即处理。正在进行的对话结束后再补转写 |
| `LATE_PROCESS_TIMEOUT_S` | `1800` | `1800` | 单段补转写的最长处理秒数；每份最多 30 分钟音频，因此处理须快于实时（含说话人识别，RTF < 1）；超时退避重试，最多三次后保留失败原因 |
| `TZ` | `Asia/Shanghai` | 系统的时区 | 实例时区，用来解释没有时区偏移的采集时间。未设置账号时区时也用它划分日期。Docker 默认 UTC，`TZ=` 也表示 UTC |
| `REFINE_EVERY_S` | `20` | `30` | 初稿层：这么久没有停顿就做一次 |
| `TURN_GAP_S` | `0` | `1.0` | 大于 0 时，把同一个说话人间隔小于这个秒数的相邻句子合成一行；0 保留引擎原来的分句 |
| `FIRMWARE_TOKEN` | 空 | 无 | 上传录音设备固件（`firmware/devkit/lr_release.py`）时除租户 token 外还需要的 token；空着就不能上传 |
| `VM_INGEST_URL` | 空 | 无 | VictoriaMetrics 的导入地址（比如 `https://example.com/api/v1/import/prometheus`），每分钟推送 `lr_*` 指标；空着就不推 |
| `VM_INGEST_USER`、`VM_INGEST_PASSWORD` | 空 | 空 | 推送指标用的 basic auth |

### 账号时区与每日回顾

客户端用 `PUT /api/timezone` 发送 IANA 时区名，例如 `{"timezone":"Asia/Shanghai"}`。同一账号多台设备以服务器最后收到的有效设置为准。`GET /api/timezone` 返回当前时区、来源和实例时区。切换时区后，日历、日期检索和回顾目录按新时区重新划分。对话按开始日归档，跨午夜仍保留一份。夏令时切换日可能只有 23 小时，也可能有 25 小时。

保持实例的 `TZ` 不变。服务器保留原始 `start`、`end` 作为回放时间和翻页游标。设置账号时区后，列表另附带偏移的 `start_local`、`end_local`。早期记录没有偏移时，无法区分夏令时结束时重复的一小时。遇到重复、跳过的本地时刻或无法识别的实例时区，`timezone_warning` 会说明限制。

日历统计各设备的原始对话段数和说话时长。问答的每日列表和回顾按交流统计，能明确认出的同场录音只算一次，跨午夜按最早的录音归档，仍能分别查看原文。回顾会略过没有重要信息的短片段。转写原始时间用于定位，摘要中的「明天」按发言时对应的账号当地日期推算。

当天没有可用摘要时，回顾可以留空。部分摘要失败或排队时，先用已完成的部分生成。系统只复查最近七个自然日里实际排过队的日期，输入补齐后更新，每版输入最多自动尝试三次。较早录音补传只更新已有回顾或空回顾标记的相关日期。旅行切换时区不会批量重写历史，旧时区的回顾不会套用到新时区的目录。需要重新生成某一天时，调用 `POST /api/recap/{YYYY-MM-DD}`。

### 可选：混合存储（对象存储或冷目录）

不设冷存储时录音全在 `recordings` 目录里（`STORAGE=local`），和以前一样。配置机械盘/NAS 冷目录（`STORAGE=dir` + `COLD_DIR`）或对象存储（`STORAGE=s3`）后，自动进入冷热分层：正在录的这一小时仍写在本地固态盘上；这一小时过去、且最后一块到达满 `LOCAL_KEEP_MIN` 分钟（默认 `10`）后，整个文件搬到冷存储，核对无误后删掉本地文件，所以本地通常只有最近一两个小时。之后才到的块先写进本地的暂存文件，再成批合并进冷存储。整个过程见[架构与数据流](../explanation/architecture.md#录音存在哪里)。

| 变量 | 示例值 | 不设时 | 说明 |
|---|---|---|---|
| `STORAGE` | `s3` 或 `dir` | 未设且配了 `COLD_DIR` 时为 `dir`，否则 `local` | `local`：录音全在本地磁盘；`dir`：封存到机械盘或 NAS 挂载目录（见 `COLD_DIR`）；`s3`：封存进兼容 S3、支持条件写入的对象存储（见 `S3_ENDPOINT`）。`dir` 与 `s3` 二选一，不能同时配置 |
| `STORE_IMPL` | `opendal` | `opendal` | 仅 `STORAGE=s3` 生效。对象存储驱动实现：`opendal`（Apache OpenDAL，现为正式依赖与默认实现）或 `legacy`（内置 `sigv4.py` + `httpx2`，单次 PUT，用于过渡期随时回切）。两种实现的对象键与元数据完全兼容，改回 `legacy` 重启即可回滚。`STORAGE=dir` 固定使用 OpenDAL |
| `COLD_DIR` | `/mnt/hdd/alldayrec` | `STORAGE=dir` 时必填 | 机械盘或 NAS 挂载目录（与 `STORAGE=s3` 互斥；**仅支持 Linux/macOS 等具备 POSIX `dir_fd` 的系统**，Windows 建议使用 `STORAGE=s3`（OpenDAL）或 `STORAGE=local`）。每个租户的文件放在 `<COLD_DIR>/<租户 id>/` 下。**必须先在已挂载的硬盘目录里手动创建一个空标记文件 `.alldayrec-cold`**（例如 `touch /mnt/hdd/alldayrec/.alldayrec-cold`）；服务器启动和每次搬运前后都会通过已打开的挂载目录句柄核验该标记文件，硬盘未挂载时拒绝写入，防止误写进固态盘上的空挂载目录 |
| `S3_ENDPOINT` | `https://s3.example.com` | `STORAGE=s3` 时必填 | 接口地址，可以带端口和路径。按路径访问（`<地址>/<桶>/<键>`），不用桶名开头的域名。存储要支持条件写入（`If-None-Match`、`If-Match`），HEAD 要返回 ETag：MinIO（2024-11 及以后的版本实测过）、AWS S3、Cloudflare R2 支持；阿里云 OSS、火山引擎 TOS 未验证 |
| `S3_BUCKET` | `alldayrec` | `STORAGE=s3` 时必填 | 桶名，要先建好 |
| `S3_ACCESS_KEY`、`S3_SECRET_KEY` | 空 | `STORAGE=s3` 时必填 | 访问密钥，要有这个桶的读、写、删和 HEAD 权限 |
| `S3_REGION` | `us-east-1` | `us-east-1` | 签名用的区域；MinIO 一般就是 `us-east-1` |
| `S3_PREFIX` | `alldayrec/` | 空 | 键的前缀。每个租户的对象在 `<S3_PREFIX><租户 id>/` 下面。一个服务器实例用一个前缀，几个实例共用一个桶时各用各的。租户第一次用对象存储时把这个前缀记进自己的数据库，之后一直用它，所以租户被合并进另一个实例（`tenants.sh merge`）以后照样读得到自己的对象；合并进去的实例要用同一个 `S3_ENDPOINT` 和 `S3_BUCKET`（库里只记了前缀） |
| `LOCAL_KEEP_MIN` | `10` | `10` | 一小时过去后，等最后一块到达这么多分钟再搬到冷存储并删本地（例如留 7 天设为 `10080`）。**注意：调大后，录音在这段时间里只有本地一份，也会占用更多本地磁盘空间** |
| `SEAL_IDLE_S` | `600` | 由 `LOCAL_KEEP_MIN` 决定 | 旧版按秒配置的兼容变量，已设的继续有效；与 `LOCAL_KEEP_MIN` 同时设置时以 `LOCAL_KEEP_MIN` 为准 |
| `MERGE_IDLE_S` | `90` | `90` | 一个已封存的小时这么多秒没有再来迟到的块，就把暂存的块合并进冷存储 |
| `MERGE_MAX_BYTES` | `33554432` | 32 MiB | 暂存的块加起来到这么多字节就马上合并 |
| `MERGE_MAX_S` | `1800` | `1800` | 最早暂存的一块等了这么多秒就马上合并 |

- 一个冷文件/对象最大 5 GB：S3 `STORE_IMPL=opendal` 对大于 5 MiB 的文件流式写入时会走 S3 Multipart Upload（仍保持 5 GB 上限以兼容回滚；需对象存储支持在 `CompleteMultipartUpload` 上执行条件头，且建议给桶配置生命周期规则清理异常中断留下的未完成分片）；`STORE_IMPL=legacy` 使用单次 PUT。超过 5 GB 的文件（只可能是很大的导入文件）留在本地磁盘，日志里报错，照常能读。
- 冷目录（`STORAGE=dir`，仅限 Linux/macOS POSIX `dir_fd` 环境）不依赖文件扩展属性（xattr）或 ETag：全部校验与 I/O 绑定到已打开的挂载目录句柄；写入时先在 `<COLD_DIR>/.alldayrec-tmp` 落盘并 `fsync`，再以原子不覆盖方式发布到目标路径（`os.link` / `renameat2(RENAME_NOREPLACE)` / `O_CREAT|O_EXCL`，绝不覆写并发写者）并 `fsync` 整条父目录链；校验值存在 SQLite 数据库里；合并迟到录音时写成带代号的新文件（`<HH>.g<代>.<扩展名>`），逐字节核对大小和 SHA-256、数据库原子切过去后再删旧文件。硬盘掉挂载时搬运与回听立即报错（播放返回 503，新录音照常写本地），绝不会写进未挂载的空目录；重新挂载后自动恢复。Windows 节点请改用 `STORAGE=s3`（OpenDAL）或 `STORAGE=local`。
- 冷存储连不上时，上传照常写进本地；封存和合并按 30 秒、60 秒……最长 10 分钟的间隔重试，本地文件会变多。已封存的录音这时读不到：播放返回 503，转写停在那一块，等恢复后继续。
- 改成 `s3` 或 `dir` 之前已经在本地的录音留在本地，照常读，不会自动搬走。要搬进冷存储，用实例的环境和时区跑 `seal adopt`：它只给这些小时文件记一行「到时间该封存了」，搬运、核对、改索引、删本地文件都由正在运行的实例照常封存（停着的实例启动后再做）。当前这一小时、`LOCAL_KEEP_MIN` 内还来过块的文件和超过 5 GB 的文件留在本地。和 `trim.py` 的 `apply`、`purge` 用同一把锁，不会同时跑。先 `--dry-run` 看要收哪些、一共多少字节，再用 `--limit` 分批，每批看 `lr_store_pending_seal` 回到 0 再跑下一批：

  ```sh
  cd server
  uv run python -m alldayrec.seal adopt --tenant main --dry-run    # 只列出会收哪些文件和总字节数
  uv run python -m alldayrec.seal adopt --tenant main --limit 200
  ```
- 服务器不会覆盖别人的对象：新文件/对象只在目标路径还不存在时才写（`If-None-Match: *` / `if_not_exists`），S3 合并只覆盖封存时的版本（`If-Match`），冷目录合并总是写带新代号的文件。两个实例配错成同一个前缀时，后封存的那个会被拒绝，日志里报错，那一小时留在本地。
- 从 `s3` 或 `dir` 改回 `local` 一段时间再改回去：这期间已封存的小时又来的块写在新的本地小时文件里；改回后，这些文件和它们的块留在本地照常读，日志里报一条错误，不会被删。

### 可选：环境声音

给全部录音（有人说话的和没人说话的）算 AudioSet 类别的打分，原样存进 `live.db` 的 `sounds` 表（格式见[数据目录](./data.md#环境声音-sounds)，隐私见[隐私](../explanation/privacy.md#环境声音)）。开了的租户，网页和 MCP 从这些打分推出几种可靠的声音事件（说话、音乐、交通工具上、安静），显示成对话上的声音标签、时间线上每天的声音条，也能按声音筛对话（见[查看声音标签](../how-to/sound-tags.md)，规则见[数据目录](./data.md#声音事件-sound-events)）；没开的租户什么都不显示。默认关。

| 变量 | 默认 | 说明 |
|---|---|---|
| `SOUND_MODEL` | 空（关） | 跑哪些模型，逗号隔开：`mn10_as`（EfficientAT，每 10 秒一个结果）、`yamnet`（每 0.48 秒一帧）。第一个是修剪闸门看的主模型。两个可以同时跑，各存各的。`mn10_as.onnx` 只有写进这里才下载和校验（`yamnet.onnx` 听音乐也要用，总会下载） |
| `SOUND_SINCE` | 无 | 设了 `SOUND_MODEL` 时必填，不填服务器拒绝启动：从这个时刻（ISO，实例所在时区，例如 `2026-11-17`）起的录音由服务器自己补算；之前的历史只用下面的回填命令算，服务器不会自己去算。换了模型文件（sha256 变了，算新模型）也只从这个时刻起算 |
| `SOUND_EVERY_S`、`SOUND_SETTLE_S` | `60`、`120` | 每隔多少秒找一次还没算的录音；一块音频到了多少秒后才算 |
| `SOUND_EVENTS_MODEL` | `SOUND_MODEL` 的第一个 | 声音事件（标签、声音条、按声音筛、MCP）用哪个模型的打分；必须是 `SOUND_MODEL` 里的一个，否则服务器拒绝启动 |

- 每个租户还要在 `tenants.json` 里写 `"sound": true` 才自动算。没写的租户不算，但修剪闸门照样拦它（见下）：要修剪，先回填，或者加 `--allow-unscened`。
- 算的范围以上传的音频块为准，不管有没有转写、转写成没成功。解不开的块、解出来比记录的时长短的块不写结果，之后退避重试。在服务器进程里用一个线程算（全进程同时只算一段，所有租户轮流）；设了 `INFER_URL` 时在推理服务的 `POST /scene/<模型>` 上算，推理服务也要设同样的 `SOUND_MODEL`。第一次采用推理服务的结果之前，先核对它 `/health` 里场景模型的 sha256，对不上就不采用，日志里报错，之后退避重试。推理服务没有这个模型或模型不对时，只有环境声音推迟，声纹照常。
- 监控指标：`lr_scene_audio_seconds_total`（算了多少秒音频）、`lr_scene_compute_seconds_total`（模型用的时间）、`lr_scene_failed_total`（失败、等重试的段数），按 `model` 分；`lr_scene_decode_seconds_total`（解码用的时间，所有模型共用一次解码）、`lr_scene_backlog_seconds`（每小时一次全量扫描做完后，还有模型没算的秒数，失败后等重试的也算；都算完是 0）。
- 修剪闸门：设了 `SOUND_MODEL` 时，所有租户（不管 `"sound"` 写没写，`--db` 指定的库也一样）的 `trim.py` 要丢掉的块里，只要有 1 毫秒没有主模型的结果，这个小时就整个留着（原因 `no sound`），`SOUND_SINCE` 之前的历史也一样。没有任何容差：块尾没算到的一小段、解不开或解短的块，都算没覆盖。先回填再修剪；确实不要这些结果时加 `--allow-unscened`，日志里写明丢掉了多少秒没算过的音频。`SOUND_MODEL` 为空时，修剪和以前完全一样。
- 回填历史（很重，按 1 个核算，每小时录音：解码 45–120 秒（所有模型共用一次），EfficientAT 约 30 秒，YAMNet 约 35–40 秒；在一台忙的老 CPU 上测的墙钟时间）：

```sh
uv run python -m alldayrec.sounds backfill --tenant main --since 2026-10-01 --until 2026-11-17   # 用 SOUND_MODEL 里的模型
uv run python -m alldayrec.sounds backfill --db <副本>/live.db --recordings <副本>/recordings --since 2026-10-01 --until 2026-11-17 --model mn10_as
```

回填先校验要跑的模型（包括 `--model` 指定的）：本地算时下载缺的文件、核对 sha256；设了 `INFER_URL` 时核对推理服务 `/health` 里场景模型的 sha256。对不上直接报错退出，不写任何结果。

在副本上算完，可以只把结果拷回去：`sqlite3 live.db "ATTACH '<副本>/live.db' AS c; INSERT OR IGNORE INTO sounds SELECT * FROM c.sounds"`。`--until` 不要晚于 `SOUND_SINCE`，免得和服务器自己算的重叠。

背景音乐把关（`BG_GATE`，见[其他环境变量](#其他环境变量)）打开以后的代价。它只管学声纹的地方：人物页的分组、「这是你吗」卡片挑候选、拆分合并仍用已有的对话声纹，可能照样显示受音乐影响的分组。

- **改名为「我」时当场重算。** 对话声纹不是开关打开以后建的、或者建好以后又查出音乐的，改名为「我」（对话页或人物页）时当场从录音里重新嵌入：每个标签最多 4 句、每句最多 15 秒；人物页一次给 N 个标签命名，最多 N×4 次，一个接一个算，和别的声纹计算共用 `INFER_CALLS`，请求要等它们算完。重算的结果不存，下次还要重算。打开前用真实的推理服务测一下耗时。
- **录音已经不在的旧对话教不了「我」。** 上面那种要重算的对话声纹，录音修剪掉了（或者是导入的历史对话）就算不出来：改名照样成功，返回 `learned: false`，不建「我」的声纹。把标签改成「我」和记住「我」的声音是两回事。开关打开以后建的、现在仍查不出音乐的对话声纹，录音不在了也照常能教。
- **「这个声音像 X」的提示会少。** 改名时 `name_check` 的声学相似提示（`like`）只看查得出没有音乐的对话声纹，旧的不算，返回里的 `alike` 可能为空；同名人物的提示（`same`）照旧。当场重算的结果不存，所以这类旧对话的提示也不会因此回来。
- **「哪个是你」卡片要等新对话。** 候选只用开关打开以后建的、现在仍查不出音乐的对话声纹，打开前的对话不算，所以打开后卡片要等新对话攒够才弹。选「这是我」时，按当时已有的分数把这个候选的对话声纹重新核对一遍，用剩下的算「我」的声纹；一个都不剩（弹卡以后才到的分数查出了音乐，或者卡片是开关打开前弹的），什么都不存，返回 `learned: 0` 和 `reason: background_music`，网页上说这次没有记下，之后再弹一次。还没有「我」的声纹时，每轮（5 分钟）对每个对话声纹最多查 4 次分数。
- **`bank relearn` 只用查得出没有音乐的对话声纹。** 打开前建的不算，够不上 5 个的人保持原样，输出里写 `N not shown free of music (BG_GATE)`。这个命令从自己的环境变量读 `BG_GATE`、`SOUND_MODEL`，所以要带着实例的 `.env` 跑；租户的 `"sound"` 要用 `--tenant ID`（代替数据库路径，用这个租户的库）从 `tenants.json` 读：`python -m alldayrec.bank relearn --tenant <ID> [--apply]`。给的是数据库路径时，它不知道是哪个租户，什么都不过滤，和没有这个开关时一样。
- **合并、拆分、补录改过的对话声纹，算不知道用了哪些句子**，之后要学声纹时一样重算。
- **查分数的开销。** 每句查一次 `sounds` 表，越早的句子要扫的行越多（在合成的 10 万行、约 347 天上，最早的一句约 31 ms，中间的约 16 ms）。

### 可选：音质日报

给每台设备有人说话的录音打音质分，在网页的设备页按天汇总（「音质」一栏，没有分数时不显示）。默认关。

| 变量 | 默认 | 说明 |
|---|---|---|
| `QUALITY` | `0`（关） | `1`：后台给所有租户的录音打分，启动时下载并校验 `dnsmos-p808.onnx`（见[模型文件](./models.md)） |
| `QUALITY_SINCE` | 第一次打开那天的 0 点 | 从这个时刻（ISO，实例所在时区）起打分，不往前补 |
| `QUALITY_LOW` | `2.5` | 低于它算低分。**暂定**：35 段主人盲听打分（平均 3.8 分）里，3.0 会把 69 % 算成低分，太严；2.5 也还没定死，要看上线后一周的真实分布再定 |
| `QUALITY_EVERY_S` | `600` | 每隔多少秒找一次可以算的小时 |

- 算什么：每台设备定稿句子（`sentences`）覆盖的音频，按小时算，等这台设备的定稿推进过这个小时的末尾才算，每个小时只算一次（之后迟到层补进来的句子不再算）。这一小时的语音按时间拼起来（接缝处 10 ms 淡入淡出），切成不重叠的 9.01 秒窗口；最后不满 9.01 秒的，3 秒以上就循环补满再算，不足 3 秒丢掉。没解出来的音频不算。
- 每个窗口存一行（`quality` 表，见[数据目录](./data.md#live-db-的表)）：DNSMOS P.808 的原始分（1–5，模型听到的是归一到 −26 dBFS 的音频，电平另存为 `rms_db`），以及录音原样（去掉校准增益）里 |x| ≥ 32700 的样本占比（削波）。
- 日报（`GET /api/quality?device=&since=&until=`，按天，实例所在时区）：P.808 中位数；低分语音占比（低于 `QUALITY_LOW` 的窗口的语音时长 / 全部语音时长）；削波 > 1 % 的窗口的语音分钟数。外放（摘要里的 `media_spans` 和 `broadcast_spans`）和现场分开再各算一遍：一个窗口里一半以上的句子时长在外放段里就算外放；还没出摘要的对话算现场。
- 代价：在服务器进程里用一个线程算，全进程同时只算一小时（所有租户轮流），不占转写和声纹的线程。每小时语音约 70 CPU 秒（Apple M 系列单核实测，录音是 3 秒一块的 Opus：八成多是 ffmpeg 逐块解码，模型本身每个窗口约 10 ms）。

### 高级：只有 `stepfun` 和 `stepfun-file` 用

`stepfun` 或 `stepfun-file` 出现在 `ENGINE`、`DRAFT_ENGINE` 或 `ENGINE_FALLBACK` 里时，下面四个 `ASR_*` 都必填。

| 变量 | 示例值 | 不设时 | 说明 |
|---|---|---|---|
| `ASR_UPLOAD_BRIDGE_URL` | 空 | — | 你自己的上传桥：`POST {filename, content_type}`，返回 `{upload_url, download_url}` |
| `ASR_UPLOAD_BRIDGE_TOKEN` | 空 | — | 上传桥的 token |
| `ASR_SERVICE_URL` | 空 | — | 你自己的文件模式语音识别服务（带说话人和词时间）：`POST /audio/transcriptions {audio_url, model}`、`GET /jobs/{id}` |
| `ASR_SERVICE_BASIC_AUTH` | 空 | — | 这个服务的 basic auth，写成 `user:password` |
| `FILE_MODELS` | `stepaudio-2.5-asr-8006,doubao-seedasr-2.0` | 同示例值 | 文件模式引擎，按顺序；第一个拒绝的窗口交给第二个 |

### 只有离线脚本用

| 变量 | 用在 | 说明 |
|---|---|---|
| `LIVE_DATA` | `replay_case.py` | 一个租户的数据目录 |
| `CASES_DIR` | `eval_all.sh` | 标注好的评测用例目录 |
| `EMB_MODEL`、`SEG_MODEL`、`OWNER_SURE`、`LINK_MIN`、`OWNER_DEFAULT_DEVICE` | `replay_case.py`、`service_case.py` | 见这几个脚本 |
| `TRIM_AFTER_DAYS`（默认 `2`）、`TRIM_PAD_S`（`10`）、`TRIM_VAD`（`0.1`）、`TRIM_PURGE_AFTER_H`（`24`） | `trim.py` | 修剪：小时文件最新一块到达多少天后才修剪；人声和句子两侧各留多少秒；判人声的 VAD 阈值（别的阈值跑出来的 VAD 文件不用）；修剪后多少小时 `purge` 才能删原件（至少 24，配得更小 `purge` 直接报错），见[录音存在哪里](../explanation/architecture.md#录音存在哪里)。设了 `SOUND_MODEL` 时所有租户还有闸门，见[环境声音](#可选-环境声音) |

### 设备增益（`device_gain`）

不是环境变量，用命令登记：`server/gain.sh set <租户> <设备> <dB> [--since <时间>]`（本机 `python -m alldayrec.gain`），见[电平和增益](../explanation/architecture.md#电平和增益)。

- 标定设备本身灵敏度的偏移，从 `--since 0`（默认值）开始登记，这样它的全部音频都按它标定，包括历史声纹片段。
- 历史声纹片段（`/api/voice-clip`）有的没有时间（`voices.clip_start` 为空，早期的外部生成器没有写）。这种片段只在这台设备的偏移对所有时间都是同一个值时才标定：最早一行偏移从 0 开始，而且所有登记的偏移都相同，就整段乘这个偏移，返回 WAV，带 `X-Gain-Db`。设备登记了不同的偏移，或者最早一行从 0 以后才开始，就无法判断片段在哪一段：原样返回存下的文件，记一条日志，计入指标 `lr_gain_untimed_clips_total`（按设备）。设备没有任何非 0 的偏移时，原样返回。要精确标定这些片段，需要回补它们的 `clip_start`。

## 其他环境变量

服务器还读下面这些变量，`.env.example` 里没有列出。它们是调参用的，默认值就是作者在用的值。

| 变量 | 不设时 | 说明 | 源码 |
|---|---|---|---|
| `SLICE_FOREGROUND_S`、`SLICE_BACKGROUND_S`、`SLICE_SCREEN_OFF_S` | `1`、`20`、`60` | App 在前台、后台、熄屏（安卓）时每块音频的秒数，App 通过 `/api/client-config` 和每次上传的回答读取 | `routes_upload.py` |
| `SLICE_WATCHED_S` | `2` | 实时页 `/live` 开着时，后台和熄屏的每块音频最多这么多秒，手机在口袋里字幕也几秒内出来；「时间线」页上进行中对话的小窗不算。页面关掉后一分钟内恢复 | `routes_upload.py` |
| `REFINE_WINDOW_S` | `240` | 初稿层一次最多处理的音频秒数 | `device_pipeline.py` |
| `LIVE_EVERY_S` | `120` | 进行中的对话新增这么多秒语音后，重做实时分析 | `device_pipeline.py` |
| `GLANCE_EVERY_S` | `300` | 实时页未打开、仅手机通知和锁屏显示实时总结时，定稿语音满 1 分钟后开始，之后每新增这么多秒定稿语音更新一次（不启动实时初稿转写）；调大可降低频率，设为 `0` 关闭 | `device_pipeline.py` |
| `SQUEEZE_KEEP_S` | `3` | 送给引擎前，长于这个秒数的静音剪到这么长；0 表示整段送 | `asr.py` |
| `SQUEEZE_VAD` | `0.3` | 判断上面那些静音用的 VAD 阈值 | `segmenter.py` |
| `SUMMARY_WORKERS` | `4` | 同时写摘要的数量 | `summaries.py` |
| `TODO_GATE_CONCURRENCY` | `2` | 每个租户同时运行的后台待办门控（`todo_gate`）任务上限，避免多段新对话同时完成摘要时堆积大模型调用 | `summaries.py` |
| `QWEN_ASR_MODEL` | `qwen-audio-3.1-asr-flash-filetrans` | `qwen` 引擎用的百炼模型 | `qwen_asr.py` |
| `ASR_CALLS`、`INFER_CALLS`、`DB_CALLS`、`MEDIA_CALLS` | `1`、`2`、`8`、`16` | 同时进行的本地语音识别、声纹计算、全库查询、音频编解码的数量 | `threads.py` |
| `FINAL_ASR_CONCURRENCY`、`FINAL_EMBED_CONCURRENCY` | `4`、`2` | 按设备算：一个设备积压时，同时送引擎的定稿块数，和其中同时算声纹的块数。两个设备同时积压，各送各的，合计可到两倍；全进程的声纹计算仍共用 `INFER_CALLS` 名额。块照旧按时间顺序认人、切对话、写库，结果和逐块处理一样。没有积压时每台设备逐块处理。同一时段有其他设备录音不影响本设备的并发设置 | `device_pipeline.py` |
| `INFER_THREADS` | `4` | 每次声纹计算用的 onnxruntime 线程数 | `infer.py` |
| `INFER_GRAPH_OPT` | `all` | onnxruntime 图优化级别：`all` 或 `extended`（不用 NCHWc 卷积布局；部分 Intel CPU 上快数倍，AMD 上慢约 10 %） | `infer.py` |
| `INFER_URL` | 空 | 独立推理服务（`alldayrec --infer` 启动）的地址，例如 `https://infer.example.com`。设了以后声纹、音乐检测和 pyannote 只在那里算，服务器不下载、也不加载这三个模型；服务失败时调用等它恢复，按 2 秒起、翻倍到 60 秒的间隔一直重试。空：在服务器进程里算 | `compute.py` |
| `INFER_TOKEN` | 空 | 推理服务的令牌。设了 `INFER_URL` 时必填，服务器和 `alldayrec --infer` 两边设成同一个值 | `compute.py`、`infer_server.py` |
| `INFER_TIMEOUT` | `30`（开启 `INFER_CIRCUIT_BREAKER` 且未显式设置时为 `15`） | 每次尝试等推理服务回答的秒数（连接：2 秒）；开启 `INFER_CIRCUIT_BREAKER` 且未显式设置时默认 `15` 秒，否则 `30` 秒 | `compute.py` |
| `INFER_CIRCUIT_BREAKER` | `0` | 设成 `1` / `true` 时启用远端推理非阻塞熔断：除 `400` / `413` / `422` 坏样本外，任何失败或超时后立刻打开熔断器并抛出 `InferDegraded`，冷却期内快速跳过远程声纹，不阻塞 ASR 与摘要链路 | `compute.py` |
| `INFER_CIRCUIT_OPEN_S` | `60` | `INFER_CIRCUIT_BREAKER` 熔断器打开后的冷却秒数，到期后放行单次探针恢复 | `compute.py` |
| `INFER_HOST`、`INFER_PORT` | `127.0.0.1`、`8771` | `alldayrec --infer` 监听的地址和端口（`--port` 也只改它的端口；它自己的变量，共用 `.env` 时不会拿到服务器的 `HOST`、`PORT`） | `infer_server.py` |
| `MUSIC_DETECT` | `1` | 定稿时给可能有音乐的发言标注音符。设为 0 关闭。音乐和说话人可同时出现，改说话人保留音符。学习声纹另行检查样本质量与权限。 | `music.py` |
| `BG_GATE`、`BG_MUSIC_MIN` | `0`、`0.23` | 句下背景音乐把关：设成 1 时，人声下面压着音乐的句子（和这句重叠的 `mn10_as` 10 秒帧里，Music 分数最高的达到 `BG_MUSIC_MIN`）不拿来学声纹：不进人物的声纹登记，不算进对话的声纹（把标签改成「我」也就学不到它；开关打开前、或者分数到之前就建好的对话声纹，每次「我」要从它学、或者补录的音频要和它比对时，都按当时已有的分数重新检查一遍，用到的句子里有压着音乐的就去掉这些句子重新算；开关打开前建的不知道用了哪些句子，一律重新算），不当「哪个是你」「这是你吗」「这是 P 吗」卡片的试听片段；已经命名的人在「这是 P 吗」卡片上的句子全被挡时，回答「是」返回 `learned: 0` 和 `reason: background_music`。这句照常转写，说话人照常标，也不加音符（和 `MUSIC_DETECT` 不同）。生效的前提是租户开了环境声音（`"sound": true`），并且 `SOUND_MODEL` 里有 `mn10_as`；没有录音设备（没有 `source`）的句子，会查同一租户下所有设备的分数；不满足，或者这段还没算出分数时，和关闭时一样，只计数 `lr_bg_gate_unscored_total`；被挡掉的句数计 `lr_bg_gate_skipped_total`。两个都按 `use` 分，即在哪里判的（`enroll`：人物的声纹登记，`voices`：对话的声纹，`cached`：重新检查已建好的对话声纹，`late`、`clip`、`check`），同一句可能在几处各计一次。0.23 是暂定值，来自 74 个没有音乐的样本窗（误报约 5%），样本太少，以后要在新数据上复测。打开以后的代价见[可选：环境声音](#可选-环境声音) | `sounds.py` |
| `VAD_GAIN_MAX_DB` | `16` | 给 VAD 的特征最多提升多少 dB（只影响语音检测，不影响送给引擎和回放的音频）；在设备的标定偏移之后算（[电平和增益](../explanation/architecture.md#电平和增益)）；0 关闭 | `infer.py` |
| `ASR_GAIN_MAX_DB` | `16` | 送给引擎的音频最多提升多少 dB；在设备的标定偏移之后算；0 原样送 | `squeeze.py` |
| `DEHUM` | `1` | 读取录音设备的音频时去掉它 10 ms 周期的哼声；0 关闭 | `audio.py` |
| `PLAY_GAIN_DB` | `12` | 网页回放和实时收听时，自家录音豆（设备名 `LR-` 开头）的音频调响这么多 dB，峰值限制在 −1 dBFS 以下，不削波；手机、安克录音豆和导入的录音不变。只影响播放，不影响存储、转写和声纹；0 关闭。登记了标定偏移（`device_gain`）的那段音频（从它的 `since_ms` 起）不再加它，回放只用偏移；等所有录音豆都登记了偏移，这一项就可以删掉 | `audio.py` |
| `SPEAKER_LINK`、`SPEAKER_SUGGEST`、`MERGE_SUGGEST` | `0.5`、`0.6`、`0.45` | 人物页的声纹相似度阈值：并入匿名组、建议给名字、建议合并同一段对话里的两个标签 | `people.py`, `routes_speakers.py` |
| `DIAR_ENGINE` | `legacy` | 设成 `nemotron` 后，定稿和补传会按词分配说话人。即使配置了 `INFER_URL`，[FP32 模型](./models.md)也在服务器本机运行。首次启用会下载约 399 MB 的文件，校验失败会阻止启动。置信度低时用 pyannote 复核，收尾重标时保留不同轨道的独立标签。草稿、无词时间戳的句子和推理失败的片段沿用原流程。改回 `legacy` 并重启即可关闭，不改历史字幕。 | `nemotron.py` |
| `PERSON_EVIDENCE_TENANTS` | 空 | 启用跨日称呼确认和最近发言的租户 ID，逗号分隔。留空关闭。 | `people.py` |
| `DIAR_TENANTS` | 空 | 用逗号分隔启用 `nemotron` 的租户 ID。留空表示所选引擎适用于所有租户。启用 `nemotron` 后，启动日志会列出实际启用的租户。未知 ID 会触发警告。 | `core.py` |
| `SPLIT_TURNS` | `1` | 引擎把两个人的话并成一句时（快速的一问一答），先用 pyannote segmentation-3.0 听出句子里换人的地方，在最近的字边界切开，切点前后各 ≤3 s 的声纹不像才保留，每段各自认人；只对带字级时间的句子（`qwen` 引擎）生效；0 关闭，只按 `SPLIT_COS` 切 | `transcript.py` |
| `SPLIT_COS` | `0.35` | `SPLIT_TURNS=0` 时，在句子里每 0.5 s 取一个 1.5 s 窗的声纹，切点前、后各 3 s 内的窗口相似度低于这个值就在最近的字边界切开，每段各自认人；只对 3 s 以上、带字级时间的句子（`qwen` 引擎）生效；0 关闭 | `transcript.py` |
| `DIAR_TH`、`DIAR_JOIN`、`DIAR_GUARD`、`PEOPLE_MIN` | `0.5`、`0.35`、`0.6`、`0.7` | 一段对话内区分说话人的阈值 | `diarist.py` |
| `SELFVOICE_POP_P` | `0.95` | 「哪个是你？」卡片自动弹出前，第一个候选需要达到的概率 | `selfvoice.py` |
| `LOOP_STALL_MS` | `100` | 事件循环被卡住超过这么多毫秒时，日志里记一行卡了多久、卡在哪个函数（每秒最多一行，其间的次数一并记上），同时存进 `perf_stalls` 表；每分钟的循环延迟和线程池占用也靠它测。约占 0.6% 个核；`0` 关闭 | `monitor.py` |
