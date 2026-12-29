---
type: explanation
---

# 架构与数据流

AllDayRec 是一个 Python 服务器加多个客户端。音频从开源录音设备、飞书录音豆、手机 App、浏览器或导入文件进来，服务器在本机完成语音检测、固定电平校准和声纹识别，结合你自选的云端或本机 ASR 与大模型，输出 L1+S1+L2 分层对话、待办、`persona_v2` 人物档案和每日回顾；结果存进 SQLite（支持 FTS5 二元组全文检索），原始录音可按需长期留存、按对话 Opus 封存或按四档策略自动清理。

<a class="only-light" href="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-wide-zh-light-20261229c.png">
<picture>
  <source media="(max-width: 600px)" srcset="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-narrow-zh-light-20261229c.png">
  <img alt="AllDayRec 系统架构图：开源蓝牙录音硬件、飞书录音豆、手机 App、浏览器直录与文件导入上传至自部署服务端；服务端完成按对话 Opus 封存与留存治理、FireRed VAD、双层 ASR、ReDimNet2 声纹（可拆独立 --infer 节点）、L1+S1+L2 Episode 聚合、persona_v2 与 FTS5 索引；网页/App、全文检索、远程 MCP 与命令行共读同一份租户记忆" src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-wide-zh-light-20261229c.png">
</picture>
</a>
<a class="only-dark" href="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-wide-zh-dark-20261229c.png">
<picture>
  <source media="(max-width: 600px)" srcset="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-narrow-zh-dark-20261229c.png">
  <img alt="AllDayRec 系统架构图：开源蓝牙录音硬件、飞书录音豆、手机 App、浏览器直录与文件导入上传至自部署服务端；服务端完成按对话 Opus 封存与留存治理、FireRed VAD、双层 ASR、ReDimNet2 声纹（可拆独立 --infer 节点）、L1+S1+L2 Episode 聚合、persona_v2 与 FTS5 索引；网页/App、全文检索、远程 MCP 与命令行共读同一份租户记忆" src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-wide-zh-dark-20261229c.png">
</picture>
</a>

图的可编辑源文件是 [`docs/diagrams/architecture.drawio`](https://github.com/suyiiyii/alldayrec/blob/main/docs/diagrams/architecture.drawio)（可用 draw.io 打开编辑），矢量导出位于 `assets` 分支的 `svg/architecture-{wide,narrow}-zh-{light,dark}-20261229c.svg`。

## 组成部分

| 目录 | 内容 |
|---|---|
| `server/` | 服务端：上传队列、VAD 和声纹、语音识别引擎、对话、摘要、MCP（Python 3.11，uv） |
| `web/` | 网页：时间线、实时、人物、我的，以及对话、日历、待办、设备页（Vue，pnpm） |
| `app/` | iOS 和安卓手机 App：录手机麦克风或蓝牙录音设备、上传、固件升级（Flutter） |
| `firmware/devkit/` | nRF52840 板子的蓝牙录音设备固件（Zephyr / nRF Connect SDK），基于 Omi devkit |
| `firmware/selftest/`、`firmware/blerelay/` | 板子自检固件；测试用的 ESP32 蓝牙中继 |
| `hardware/lr-p3/` | LR-P3 录音设备的零件、接线和 3D 打印外壳 |
| `cli/` | `lr.py`：在终端或 Agent 里读你的对话 |

## 音频怎么进来

录音设备一直往 SD 卡里写，连着手机时把同一份记录同时推给手机；断开期间的部分，手机回来后从卡上读回来补齐。手机 App 把音频切成 Opus 短块上传到 `POST /api/chunks`；离线时块在手机上排队，之后再传。

服务器把每一块先存进磁盘，再按时间顺序交给这台设备的处理流程。所以一个断网很久的客户端回来后可以一次把积压全传上来，别的设备不受影响。能 POST 音频文件的东西都能当音源，这也是[导入已有录音](../how-to/import-recordings.md)的方式。

## 两层转写

每台设备独立生成初稿与定稿。两台设备同时录到同一场会议时，各自保留发言和对话。晚到的一路即使与另一路时间重合，也只按本设备已处理的范围去重。用某台设备的录音提问时，只读取该设备的转写。

时间线默认把高度重合、在相近时刻有多条长句吻合且整体内容一致的不同设备对话折成一张卡。展开「同场录音」可分别打开原始对话。关键词搜索与条件筛选仍按来源展示。同录关联不更改发言、对话和摘要，也不替代同场续接的 Episode。

为兼容旧客户端，`GET /api/status` 中每台设备的 `standby` 字段返回 `null`。旧版留下的备用时段仍算已处理，升级不会触发补转写。历史对话详情 `GET /api/conversation/{conv_id}` 中的 `standby` 列表仍可指向同场可回听的其他设备。

服务器在本机用 FireRedVAD 找出哪里有人说话，然后分两层转写：

- **定稿层** 一直在跑。它在停顿处把音频切开，每段最长 5 分钟，每段只送一次给语音识别引擎（`ENGINE`），结果就是最终的转写。
- **初稿层** 只在有网页开着时跑。它在停顿处（一直没有停顿时每隔 `REFINE_EVERY_S` 秒）把新的音频送给 `DRAFT_ENGINE`，几秒内出字；`DRAFT_ENGINE=qwen-stream` 时改为把音频持续流式推给千问，边说边出字。初稿只在定稿还没覆盖的时间段显示，定稿到了就被替换。

文字和分句来自语音识别引擎；本机负责语音检测和说话人身份，各引擎的说话人从哪里来见下表。送给引擎之前，长于 3 秒的静音会被剪到 3 秒（`SQUEEZE_KEEP_S`）。

各引擎的说话人来源不同：

| `ENGINE` | 服务商 | 说话人 |
|---|---|---|
| `qwen` | 阿里云百炼，千问 Qwen-Audio 文件转写 | 引擎给出，再用本地声纹修正 |
| `volc` | 火山引擎豆包 Seed-ASR 2.0 | 本地声纹 |
| `stepfun-sse` | 阶跃星辰流式语音识别 | 本地声纹 |
| `stepfun`、`stepfun-file` | 阶跃星辰文件模式 | 引擎给出，再用本地声纹修正 |
| `assemblyai` | AssemblyAI Universal-2 批量转写 | 引擎给出，再用本地声纹修正 |
| `local` | 服务器进程里的 sherpa-onnx X-ASR 中英模型，只出文字 | 本地声纹 |

本地引擎和云端引擎的准确率对比见[语音识别评测](./asr-benchmark.md)。

## 认人与声纹留存清除

声纹模型 ReDimNet2 B6 在本机 CPU（或独立 `--infer` 节点）上运行，聚类采用纯 NumPy 实现（不依赖 `scipy` / `scikit-learn`）。服务器认得出「我」（录音者本人），在一段对话里把其他人分成 `S1`、`S2`…；太短或听成音乐的句子标成 `S?`。你在网页上给某个标签起了名字，之后的对话里同一个声音就会被认出来。

声纹与人物目录在数据库里物理分离（`server/alldayrec/voiceprints.py`）：

- **纯文本目录与声纹分表**：纯文本联系人元数据保存在 `contacts`（零生物特征）；生物特征向量保存在 `voiceprint_vault`（绑定模型版本 `redimnet2-b6`，对 `(name, role, model_version, source_conv_id)` 强制单对话最多一票，防止单场长会扭曲某人的均值声纹）。
- **单人清晰片段确认与降噪**：服务端提供 `/api/voiceprints/state`（学习状态 `disabled | geo_blocked | collecting | ready_to_confirm | active`）、`/api/voiceprints/clips`（近 48 小时已结束对话的清晰单人片段，供确认卡片试听）、`/api/voiceprints/clips/skip`（跳过自动退避）与 `/api/voiceprints/ignore`（将电视/播客等高频非人声标为 `ignored`，不再反复弹窗）。
- **精准撤票与一键清空**：单对话硬删除会自动回调 `retract_conversation`，仅撤回该对话贡献的声纹投票并重算受影响人物；`DELETE /api/voiceprints` 可一键原子清除全部生物特征表（`voiceprint_vault`、`voices`、`apart`、`seg_emb`、`enrolled`、`people`、`people_samples`）、`owner-redimnet2.npz` 及本地 `voices/clips/` 音频片段，同时完整保留 `contacts`、对话、摘要、待办与纯文本档案。
- **可插拔声纹策略钩子**：`VoiceprintPolicyProvider`（默认 `AllowAllVoiceprintPolicy`，对自托管全部放行）允许二次集成方按租户或请求头注入跨日声纹读写、远程 `/embed` 与策略开关控制，无需在公开核心硬编码外部规则。

## 计算接口

声纹、音乐检测和换人检测（pyannote，找一句话里换人的位置）是服务器里最重的三项计算，都放在同一个计算接口后面（`server/alldayrec/compute.py` 的 `Compute`）。接口只收 16 kHz 的 int16 采样，返回声纹向量、「是不是音乐」或一段 10 秒音频的逐帧说话人概率，不读数据库，不读音频文件，也不知道是哪个租户的数据。

- **默认在进程内计算**：不设 `INFER_URL` 时，服务器自己用 onnxruntime 算，和以前完全一样。
- **独立推理服务**：用同一个命令加参数启动的 `alldayrec --infer` 只提供这三项计算，可以部署在另一台机器上，比如有空闲 CPU 或 GPU 的机器。服务器设了 `INFER_URL` 和 `INFER_TOKEN` 后，把采样 POST 给它，自己不加载、也不下载这三个模型，服务器那台机器不用为它们花 CPU 和内存。默认自托管模式下，推理服务停了、卡住了、回 401 或 403，或者返回无效结果时，调用按指数退避等待它恢复（2 秒、4 秒、8 秒，最长 60 秒）直到成功，不丢任何一句声纹。
- **可选非阻塞熔断模式**：需要保证远端推理异常时绝不阻塞 ASR 与摘要链路时，可设 `INFER_CIRCUIT_BREAKER=1`（未显式设 `INFER_TIMEOUT` 时单次超时默认 15 秒；打开窗口 `INFER_CIRCUIT_OPEN_S`，默认 60 秒）。除 `400` / `413` / `422` 坏样本外，任何失败或超时后立刻打开熔断器并抛出 `InferDegraded`，后续调用在冷却期内快速短路降级（跳过远程声纹），ASR 定稿与摘要照常推进；冷却期过后由单个探针试探恢复。

以下默认退避细节适用于未开启 `INFER_CIRCUIT_BREAKER` 时：这期间上传照常收音频、落盘、入库，网页照常能打开；只是这台设备的转写和说话人识别在排队，服务恢复后自动追上，一句不少。迟到区间（补传的旧录音）在服务失败期间不认领，重启后第一次核对 `/health` 没通过时也一样：服务器不先付这段的 ASR，也不用掉它的重试次数，只按退避时间去问 `/health`，通了才开始处理。已经在处理的区间等服务恢复，等的时间不算它的超时；这时停服会退回认领和这次的重试次数。同一个区间最多退回 3 次（每次认领都要重新付 ASR），只有服务在它处理时反复挂掉、又反复停服才会用完，之后按普通中断算，重试满 3 次标成 `failed`。声纹学习（改说话人以后学声纹、生成自己声音的卡片）也要等服务恢复。错误日志每分钟最多一条，`lr_infer_down_seconds` 给出服务已经失败了多久，可以用来告警。启动时服务器带令牌请求一次服务的 `/health`，核对模型文件和声纹维度；和服务器的不一致时，每次调用也照样等，日志里写明原因。采样按 16 位整数发（`application/octet-stream`）；登记了标定偏移的设备的音频按 32 位浮点发（`application/x-f32le`，见[电平和增益](#电平和增益)），前提是服务的 `/health` 在 `formats` 里列了 `f32le`；旧版服务收到的是取整到 16 位的音频，日志里警告一次。升级时先升推理服务，再升服务器。

语音检测（VAD）、ffmpeg 解码和聚类认人留在服务器进程里。VAD 每台设备一路，要带着上一块的状态往下算，单次计算比一次网络往返还轻。解码读的是磁盘上的音频，聚类读的是这个租户的声纹库，这几项都必须和库、音频放在一起。部署：

```sh
# 推理机器上：模型文件和服务器的一样，缺的第一次启动时下载到 MODELS_DIR
INFER_TOKEN=<随机令牌> INFER_HOST=0.0.0.0 INFER_PORT=8771 alldayrec --infer
# 服务器的 .env：只经内网、Tailscale 或 HTTPS 反向代理访问它（不走环境变量里的代理）
INFER_URL=http://infer.example.com:8771
INFER_TOKEN=<同一个令牌>
```

`GET /health` 不需要令牌；`GET /metrics` 需要令牌，返回每项计算的调用次数、耗时和音频秒数。变量见[配置项](../reference/configuration.md#其他环境变量)。

一次请求最长 600 秒音频，换人检测（`/segment`）最长 10 秒，超过时服务回 413；模型不接受这段音频时（onnxruntime 报输入不合法）回 422。这两种都说明是请求本身有问题，重试没有用，所以服务器不等也不重试：记一条错误日志，这次调用直接报错，后面的调用照常进行。

推理服务和服务器要同时升级到同一个版本。服务器要求 `/health` 里的模型文件和自己的完全一样，版本之间模型有变化（比如加了换人检测）时，先升哪一边都对不上，所有调用都会一直等，直到另一边也升级；这期间上传照常收，升级完以后自动追上。

## 电平和增益

每台录音设备的音量不一样：同样一段话，手机、录音豆、导入的录音可以差几十 dB。所有设备都对齐到同一个标准电平：佩戴者自己说话的有效语音电平（ITU-T P.56）**−26 dBov**。分两步：

1. **采集增益**，在设备上设：录音豆调 PDM 增益，手机在 App 里编码前乘。前提是最响的真实情况也不削顶，在此前提下尽量高。设备上报的值（录音豆设备状态里的 `mic_gain_db`，手机上传音频块时的 `capture_gain_db`）变了，服务器就在 `device_gain` 表里记一行（来源 `reported`）；它只做记录，不改音频。
2. **标定偏移**，在服务器上乘：解码以后用浮点乘一个固定的 dB 数（`offset_db`），把这台设备的电平映射到 −26 dBov，没有信息损失。只能手工设：`server/gain.sh set <租户> <设备> <dB>`（或本机 `python -m alldayrec.gain`），`server/gain.sh list` 列出。标定设备本身灵敏度的偏移从 `--since 0`（默认）开始登记，没有时间的历史声纹片段才能被标定（[设备增益](../reference/configuration.md#设备增益-device-gain)）。

`device_gain` 每行从 `since_ms` 起生效：给定设备和时刻，两列各取 `since_ms` 不晚于它的最新一个非空值；每个样本按它自己的时刻取偏移：一块音频、一段剪辑、一次收听跨过某个 `since_ms`，就在那里切开分别乘。没有记录就是 0 dB，音频和以前逐字节一样。

偏移在 `audio.py` 每一块解码出来的地方乘（`samples`、长导入的 `piece_window` 和 `piece_blocks`），只乘一次，所以读音频的地方都拿到同一个增益：转写和 VAD、声纹、音乐检测、迟到音频、`trim.py` 的 VAD、网页和 App 的回放（`/api/audio`）、实时收听（`/api/listen`）和历史声纹片段（`/api/voice-clip`）。有偏移时，音频以 32 位浮点往下传，不取整、不限幅（超过满幅也照样），一直到模型输入（VAD、声纹、音乐检测、分段；发给独立推理服务时用 `application/x-f32le`）。只在必须是 16 位整数的地方转一次：给人听的 WAV，和发给 ASR 引擎的音频（挤掉静音、提升之后）。转的时候超过满幅 0.9 的样本走软限幅，压在满幅以下（不硬削波；0.9 以下的样本只取整，逐个不变），这些样本数记在指标 `lr_gain_limited_samples_total`（转 int16 时进入限幅区的样本数）。之后才是自适应增益：VAD 的 `VAD_GAIN_MAX_DB` 和送引擎前的 `ASR_GAIN_MAX_DB`，它们在已经乘过偏移的音频上再算。存下的原始字节、上传时记下的电平（`pieces` 的 rms、包络）都不变。`/api/audio`（带设备时）和 `/api/listen` 的回答带 `X-Gain-Db` 头：这段里第一个有音频的样本比存下的音频大了多少 dB（回答中间再跨过某个 `since_ms`，从那里起就变了）。

没有覆盖的：App 本地收听（手机直接播自己录的，不经过服务器）、没有设备上下文的离线工具（`speaker_eval.py`、`volc_asr.py` 的命令行）、网页里用语音提问（`/api/ask/voice`，浏览器麦克风，没有设备）。`replay_case.py` 从 case 的 `meta.json` 读偏移（`offset_db`，缺省 0），结果另存在 `work@<dB>/`。

有偏移的那段音频，回放只用这个偏移；录音豆没有偏移的那段（第一个 `since_ms` 之前，或还没登记）回放照旧加 `PLAY_GAIN_DB`。等所有录音豆都登记了偏移，`PLAY_GAIN_DB` 就可以删掉。

## 录音存在哪里

`server/alldayrec/audio.py` 里所有对录音字节的读写都经过一个存储接口（`store.py`；`STORE_IMPL=opendal` 时切换到基于 Apache OpenDAL 的 `store_opendal.py`）：追加（只在本地）、按位置和长度读、整个写、是否存在、删除。每一块在 `pieces` 表里记着路径、位置和长度。默认 `STORAGE=local`，录音全在 `recordings` 目录里。`STORAGE=s3` 时默认按小时文件封存（`SEAL_MODE=hour`），一个小时文件这样走完一生：

1. **开着（本地）**：这一小时的块照旧追加到本地的小时文件，fsync 之后、索引行提交之后才回复客户端。
2. **封存**：这一小时过去、又 `SEAL_IDLE_S`（默认 600）秒没有新块时，后台把整个文件上传成一个对象，核对大小和 SHA-256（PUT 时按内容的 SHA-256 签名，存储收到的字节不对会拒收），在一个事务里把这些块的路径改成对象（`s3:` 开头），然后才删本地文件。所以本地一般只有当前这一小时和正在封存的那一小时。
3. **迟到的块**（落在已封存的小时里）：先 fsync 到本地的暂存文件 `staging/<小时文件>.<代>`，建好索引就回复客户端。之后按小时成批合并：这一小时 `MERGE_IDLE_S`（默认 90）秒没再来迟到的块、暂存超过 `MERGE_MAX_BYTES`，或最早一块等了 `MERGE_MAX_S`（默认 1800）秒时，下载对象，把暂存的块按顺序接在后面，上传到同一个键，核对，在一个事务里改这些块的路径和位置，再删暂存文件。对象原有的字节一个不动，所以以前的每一行索引都还对；读旧版本的人读到的是同样的前缀。合并开始时代号加一，合并期间新来的块写进下一个暂存文件。
4. **读**：路径指向本地或暂存文件的块读本地文件；指向对象的块发一个带 Range 的 GET，只取这一块。读的时候文件刚好被封存或合并删掉了，就按最新的索引行再读一次。回放（`/api/audio`）把每一块放在它自己的时间上，没有块的地方（两块之间、第一块之前、最后一块之后）是静音，所以 WAV 的一秒就是录音的一秒，对话页的播放和跟读高亮不会错位。
5. **同一块又传了一份更长的**（按现在的规则保留更长的）：更长的那份照样追加（本地，或者小时已封存时进暂存文件），索引行换成它。
6. **导入的长文件**（超过 5 分钟的一块）：单独一个本地文件，马上整个上传成自己的对象，不合并。

崩溃也不丢：每次上传之前，`store_objects` 表先记下这个对象应有的大小、SHA-256 和要改的索引行。上传后、事务提交前崩溃了，重启时核对对象：和记的一致就只补做事务，不一致就重新上传。上传都是条件写入：新对象只在键还不存在时写，合并只覆盖封存时的版本（按 ETag），所以不会盖掉别的实例的对象。本地和暂存的字节要等对象核对无误、事务提交、而且没有索引行再指向它们以后才删；封存过的小时文件还要和对象的字节完全一样才删（中途改回过 `local`、又写进了新块的文件会留下）。同一个对象同一时刻只做一次封存或合并。对象存储连不上时上传不受影响，封存和合并退避重试，本地文件变多；已封存的录音读不到时播放返回 503，转写停在那一块等它恢复。

每个租户的对象在 `<S3_PREFIX><租户 id>/` 下面，这个前缀在租户第一次用时记进它自己的数据库，一个租户读写不到另一个的对象，合并进别的实例后也还是原来的前缀。监控指标：`lr_store_local_bytes`（还没封存的小时文件和暂存文件的字节数，不算改成 `s3` 之前的录音）、`lr_store_pending_seal`（到时间还没封存的文件数）、`lr_store_pending_merge`（有块在暂存的小时数）、`lr_store_errors_total{op,kind}` 和 `lr_store_seconds_count{op}`、`lr_store_seconds_sum{op}`（对象存储每种调用和每次封存、合并的次数、失败次数和耗时；`kind` 分开存储连不上 `unreachable`、写入被拒 `conflict`（键已被别的对象占着）、存储不给 ETag `no_etag` 和其他 `other`，后两种重试也好不了，日志里是 ERROR）。`lr_store_pending_seal` 持续大于几个、或 `lr_store_local_bytes` 一直涨，说明对象存储出了问题，可以拿来告警。变量见[配置项](../reference/configuration.md)里的「可选：录音存进对象存储」。

**只留有人说话的部分（`trim.py`，手动跑的离线工具）。** 没有人说话的录音可以丢掉：一个小时文件最新的一块到达满 `TRIM_AFTER_DAYS`（默认 2）天（每晚的备份已经有了原件）、这台设备已经定稿过它、上面没有还在等的迟到区间，封存过的还要没有暂存或正在合并的块，才会被修剪。用服务端同一个 FireRed 流式 VAD（带同样的增益）按 `TRIM_VAD`（默认 0.1，比送去转写的 0.3 宽得多）找出人声，人声和这台设备的句子两侧各留 `TRIM_PAD_S`（默认 10）秒，碰到这些范围的块留下，VAD 没听到或没拿到的块（解码不了、VAD 之后才到、VAD 之后被更长的重传替换）也留下，其余的块丢掉。开着[环境声音](../reference/configuration.md#可选-环境声音)（设了 `SOUND_MODEL`）时，所有租户还有一道闸门：要丢掉的块里只要有 1 毫秒还没有主模型的打分，这个小时就整个留着（原因 `no sound`），先回填再修剪。块是整块丢的，留下的块按原样、按顺序拷进旁边的 `<HH>.trim.<扩展名>`（本地文件，或者对象存储里自己的对象），不重新编码；核对后，在一个事务里把留下的块的索引行指过去、删掉丢掉的行，并在 `trims` 表里记下这个小时和它修剪前的全部索引行。原件先不动，等 `purge` 时才删。`purge` 默认只列出会删哪些，加 `--yes` 才真删。删一个原件要同时满足：`--confirm-backup` 给出一次已经核对过、确实包含这些录音的备份的开始时间，而且这个小时是在那之前修剪的；修剪后已过 `TRIM_PURGE_AFTER_H`（默认 24）小时；副本还是写入时的字节（大小和 SHA-256）；没有索引行再指向原件；原件还是修剪时的那些字节。封存过的原件先删它在 `store_objects` 里的行，之后再来的迟到块会建新的小时文件。本地原件在每次追加都要拿的那把锁下核对和删除，这期间来的迟到块会等它删完，再写进一个新的小时文件，所以不用停服务。同一个租户同时只能跑一个 `apply`、`purge` 或 `seal adopt`（`live.db` 旁边的锁文件，第二个直接退出），三者都只接受 `--tenant`。崩溃也不丢：副本写好前 `trims` 里先记一行（本地副本先写成别的名字再改名），事务没提交就崩溃的副本，下次运行时删掉或重写；已经修剪过的小时，拿着旧计划的 `apply` 不会再写它。回放按时间放置每一块，丢掉的地方是静音，留下的音频时间不动；网页播放器遇到没有录音的窗口会一直往后找，直到对话结束。留下的块解码和以前一样，只有录音豆紧跟在被修剪丢掉的块后面的那一块例外（丢掉的块在同一个小时里，或者在上一个小时的末尾；修剪时记下来）：它的解码器不再有前一块预热，所以前 40 ms 静音、接下来 60 ms 渐入（不然会有最高 28 dB 的爆音），这一块其余部分和以前最多差几个最低位（约 −75 dBFS，听不出来）。这一块的开头离 VAD 听到的人声和任何句子都至少 `TRIM_PAD_S`，否则前面那块不会被丢掉。真实断档（重连）之后的第一块不处理，和以前一样播放，里面有人声也一样。局限：VAD 按设备和日期、只在可修剪的小时上跑，挨着午夜或挨着没修剪的小时的地方，VAD 的余量只有一侧（句子的余量照样算）；句子时间和小时文件名都是实例所在时区的时间，`trim.py` 要在同一个时区里跑（代码不检查：换了时区，块附近找不到句子，只靠 VAD 保留）。

```sh
cd server
uv run python -m alldayrec.trim vad --db <副本>/live.db --recordings <副本>/recordings > vad.jsonl   # 很重：在副本上跑
uv run python -m alldayrec.trim plan  --tenant main --vad vad.jsonl   # 只打印会做什么，不改任何东西
uv run python -m alldayrec.trim apply --tenant main --vad vad.jsonl   # 修剪
uv run python -m alldayrec.trim purge --tenant main --confirm-backup 2026-11-12T03:00   # 列出会删哪些原件
uv run python -m alldayrec.trim purge --tenant main --confirm-backup 2026-11-12T03:00 --yes   # 真删
```

### 单对话 Opus 封存、级联硬删除与四档原音留存

除了传统的按小时封存（`SEAL_MODE=hour`）与离线静音修剪（`trim.py`），服务端还支持按对话粒度的音频封存与生命周期治理：

- **单对话 Opus 封存（`SEAL_MODE=conv`）**：对话结束且定稿推进超过其末尾、无待补迟到区间后，`seal.py` 将该段对话编码为独立 Opus 对象（`audio/conv/<conv_id>.opus`，超长对话按 `CONV_SLICE_S` 默认 600 秒切分为 `_p01.opus`、`_p02.opus`…，码率由 `CONV_OPUS_BITRATE` 默认 `24k` 控制），写入 `conversation_audio` 表后释放仅属于该对话的原始 `pieces` 块。回放优先读取独立封存对象，删除单段对话时可直接 O(1) 回收对象，无需重写整小时文件。
- **全量级联硬删除（`DELETE /api/conversation/{id}`）**：在单个事务内连同其句子、摘要、实时时间线、待办标记与门控记录、收藏、反馈、FTS5 索引项、L2 `Episode` 关联、该对话贡献的声纹投票（`retract_conversation`）及独享底层音频（`conversation_audio` 与独享 `pieces`）一并彻底清除。
- **四档原音留存策略（`GET / PUT /api/audio-retention`）**：租户可自主选择 `forever`（`null`，默认永久留存）、`90` 天、`30` 天或 `0` 天。设为 `0` 天时，定稿并完成封存判定后不写入音频存储并清理该对话独享的原始音频块（保留文字转写、摘要与待办）；设为 `30` 或 `90` 天时，过期音频由留存清理流程按天回收。

## 对话、L1 + S1 + L2 分层记忆与人物侧写 {#对话、摘要和回顾}

AllDayRec 将录音整理拆成清晰的分层，底层 L1 保持严格线性不可变，上层聚合与过滤全部可逆：

1. **L1 线性硬切（底层原子对话）**：句子按时间归成对话：5 分钟没有人说话、录音设备停了，或者一段对话满 4 小时，它就结束。说话少于 10 秒的对话不保留成一段对话（句子还在转写里）。较长的对话（`SPLIT_MIN_S`，默认 10 分钟）写摘要前，先让大模型按内容看一遍：换了人、换了事且存在真实停顿就落墙（`walls`）切开，各写各的摘要，切开处之后不会被迟到音频重新合并。
2. **摘要、Todo Gate 与待办自动闭环**：对话结束后，服务器用你配置的大模型写摘要：标题、摘要、每个人的要点、待办（带截止日期）、决定和标签（说话不到 60 秒的对话不调大模型，标题取第一句）。租户开启 `todo_gate`（`"shadow"` 影子模式或 `"on"` 正式折叠）时，摘要完成后另起独立后台任务，对未判过的待办跑 L0 确定性规则与五维大模型门控，将随口闲聊或非承诺项折叠进对话页「已折叠」区并支持一键恢复。摘要写完后再运行 `todo_auto.py`，对照前 14 天未关待办自动闭环已完成/放弃项、合并重复待办，并每天把过期 7 天以上无人再提的收进「可能不需要了」（每条留理由和原话，可撤销）。每天 `RECAP_AT`（默认 10:00）生成前一天回顾与轻量目录。
3. **S1 语义哨兵与 Curator Agent（可选：`curator: true` 或单租户 `CURATOR_ENABLED=1`）**：当主线对话（如开会、聊天）中嵌有一通独立插播电话或面向录音者本人的个人业务 IVR 时，摘要期的语义哨兵标出疑似 `detached_spans`，由 `curator.py` 仅调用 4 个纯库内只读工具（`search_history`、`get_neighbor_context`、`check_speaker_isolation`、`inspect_turn_rhythm`）查证；集齐独立实证后按规则执行 `extract`（原子插墙拆成独立片段并记 `curations`、`curated_depth=1` 防递归，支持无损拆回）、`keep_and_highlight`（极短确认电话保留高亮防摘要漏吞）或 `dismiss`（旁观第三人通话等不拆）。
4. **L2 `Episode` 同场聚合（可选：`episodes: true` 或单租户 `EPISODES_ENABLED=1`）**：在 L1 摘要与 S1 Curator 全部落定后，对同一天、近 60 分钟内因插播电话或短暂离席（静音 > 5 分钟）被打断后续接的 L1 片段惰性聚合（成员数始终 ≥ 2，单段绝不套壳）。`episodes.py` 拼出带插播/离席分隔线的统一视图，生成统一标题、摘要和跨段去重待办/决定，时间线折叠为单张逻辑卡片，详情页 `/episode/<id>` 支持点击插播分隔条跳转独立通话，并支持 `POST /api/episode/{id}/unmerge` **一键 100% 无损拆回**（完整保留所有 L1 原摘要与待办标记并写入防重聚锁）。
5. **`persona_v2` 原句实证人物侧写（可选：`persona_v2: true`）**：只给已命名人物生成档案，不再用摘要要点，改以该人物自己经声纹确认的原句作为证据（过滤碎片、外放、广播、口述与对 AI 说的话），每条事实附可点击回听的原句时间锚点，并在 `profiles` 中保存源对话内容哈希——说话人改名、拆分或合并导致源对话变动后，旧档案自动失效并按新标签重算。
6. **全文检索与「问 AI」**：服务端维护 SQLite FTS5 二元组全文索引（`search_index.py`），返回按相关度排序的对话与原句高亮；「问 AI」结合近几日摘要与 `search` / `grep` / `transcript_at` 等数据库工具回答问题，每条结论附出处对话 id。

## 动态多租户与 `AuthProvider` 扩展点

一台服务器可以在同一个进程内隔离运行多个租户（每人独立的 `live.db`、录音目录、token 与内存态，当前租户通过无默认值的 `contextvars.ContextVar` 传递，越界抛 `LookupError`）。除静态 `tenants.json` 外，服务端提供两类面向二次集成的公开扩展钩子：

- **运行时动态租户挂载/卸载**：`server.py` 暴露 `register_tenant()` / `unregister_tenant()`（及同步包装 `register_tenant_sync()` / `unregister_tenant_sync()`），支持在进程运行期间动态启动或优雅回收某个租户的后台流水线与 WebSocket 会话，无需重启整进程。
- **可插拔 `AuthProvider` 协议（`server/alldayrec/auth.py`）**：默认使用 `tenants.json` 的静态 Bearer token / HttpOnly Cookie 认证；外部集成方可通过 `auth.install_provider(app, provider)` 注册自定义 `AuthProvider`（实现 `is_public_path`、`authenticate`、`authorize`、`router`），挂载自定义登录/会话路由并执行最小权限 scope 检查（如仅允许 `POST /api/chunks`、`POST /api/chunks/end`、`POST /api/hold/release`、`GET /api/client-config` 的 `upload` 作用域，拒绝未授权路由返回 403 / WebSocket 4403）。

## 可观测性与性能采集

- **Prometheus 指标推送与独立推理 `/metrics`**：主服务端在配置 `VM_INGEST_URL` 后每分钟向 VictoriaMetrics / Prometheus 导入接口推送 `lr_*` 指标（不含转写正文或音频）；独立推理节点 `alldayrec --infer` 另暴露 `GET /metrics`（需 `INFER_TOKEN`）。
- **服务端性能表与 `/api/perf`**：事件循环卡顿监控（`LOOP_STALL_MS`）、每分钟资源采样、慢 HTTP 请求与转写各阶段耗时存入 `perf_stalls`、`perf_samples`、`perf_requests`、`perf_pieces`（保留 90 天，仅记耗时与计数），通过 `GET /api/perf?day=YYYY-MM-DD` 查看。
- **可选前端与 WebView 性能采集（`client_perf`）**：租户在 `tenants.json` 显式开启 `"client_perf": true` 后，网页与 App WebView 可经 `POST /api/perf/client` 上报脱敏渲染与首屏耗时，存入 `perf_client` 表并聚合输出 `lr_client_*` 指标；关闭时服务端拒收（403）且零采集。

## 谁在读这些数据

网页、App 里的网页、[MCP 端点](../reference/mcp.md)和[命令行](../reference/cli.md)读的都是同一个租户的数据库。数据库是 SQLite，你也可以自己直接读，表结构见[数据目录](../reference/data.md)，表之间怎么关联、处理循环怎样推进见[领域模型](./domain-model.md)。
