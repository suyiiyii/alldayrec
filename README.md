<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/suyiiyii/alldayrec/main/docs/public/brand/mark-dark.svg">
  <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/main/docs/public/brand/mark-light.svg" height="52" alt="AllDayRec">
</picture>

# AllDayRec（全天录）

读作 **all day rec**。

### 开源的全天录音，让 Agent 更懂你。

用你已有的设备记录每一天：戴着录、用手机录，或导入其他设备的录音，整理成运行在你自己服务器上、每句话都能回听原声、AI Agent 可经 MCP 检索的个人记忆。

**中文** | [English](README.en.md)

<p>
  <a href="https://apps.apple.com/app/id6838781769"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-app-store-zh-20261229.svg" height="44" alt="下载 App，请前往 App Store"></a>
  &nbsp;
  <a href="https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-google-play-zh-20261229.svg" height="44" alt="下载应用，请到 Google Play"></a>
  &nbsp;
  <a href="https://github.com/suyiiyii/alldayrec/releases"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-android-apk-zh-20261229.svg" height="44" alt="从 GitHub Releases 下载 Android APK"></a>
</p>

<p>
  <a href="https://alldayrec.suyiiyii.top/demo/">在线体验</a> ·
  <a href="https://alldayrec.suyiiyii.top/">文档站</a> ·
  <a href="https://alldayrec.suyiiyii.top/start.html">新手入门</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="#系统架构与演进">系统架构</a> ·
  <a href="#硬件">开源硬件</a> ·
  <a href="https://alldayrec.suyiiyii.top/SKILL.md">让 AI Agent 帮你部署（SKILL.md）</a>
</p>

<br>

<img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/live-zh-20261229.png" width="235" align="top" alt="实时字幕与 AI 实时议题摘要"> &nbsp; <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/timeline-feed-zh-20261229.png" width="235" align="top" alt="时间线：L2 同场续接合并卡片、昨日回顾与每日对话"> &nbsp; <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/episode-zh-20261229.png" width="235" align="top" alt="L2 Episode 详情：统一摘要、插播通话分隔条与去重待办">

<sub>实时字幕与 AI 实时摘要 · 时间线与 L2 同场合并卡片 · L2 Episode 统一详情与一键无损拆回</sub>

<br><br>

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![PyPI](https://img.shields.io/pypi/v/alldayrec)](https://pypi.org/project/alldayrec/)
[![Release](https://img.shields.io/github/v/release/suyiiyii/alldayrec?filter=v*&label=release)](https://github.com/suyiiyii/alldayrec/releases)
[![Android APK](https://img.shields.io/github/v/release/suyiiyii/alldayrec?filter=apk-v*&label=Android%20APK)](https://github.com/suyiiyii/alldayrec/releases)
[![Docker image](https://img.shields.io/badge/ghcr.io-alldayrec-2496ed?logo=docker&logoColor=white)](https://github.com/suyiiyii/alldayrec/pkgs/container/alldayrec)
[![GitHub stars](https://img.shields.io/github/stars/suyiiyii/alldayrec?style=flat)](https://github.com/suyiiyii/alldayrec)

`#自部署` `#全天录音` `#说话人识别` `#L2-Episode` `#MCP` `#开源硬件`

</div>

---

AllDayRec（全天录）是一套运行在你自己服务器上的全天录音与个人记忆服务。用手机、开源蓝牙录音设备或安克录音豆从早录到晚，服务端在本机完成语音检测、固定增益校准与声纹识别，结合你自选的云端或本地 ASR 与大模型，自动整理成带说话人的实时字幕、L1+L2 同场聚合时间线、待办与决定、`persona_v2` 人物档案和每日回顾。原始音频由你自主掌控，每句话都能点开听原声，你的 AI Agent 可通过远程 MCP 端点直接检索你的每一天。

## 核心能力矩阵

| 模块 | 核心能力 |
|---|---|
| **多端采集与客户端** | iPhone（[App Store](https://apps.apple.com/app/id6838781769)）、Android（[Google Play](https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec) / [GitHub Releases APK](https://github.com/suyiiyii/alldayrec/releases)）、浏览器 `/record` 页与[已有录音批量导入](https://alldayrec.suyiiyii.top/how-to/import-recordings.html)。支持 iOS 锁屏实时活动与灵动岛（含 OTA 进度）、查找附近录音设备（闪灯 / 蜂鸣器响铃 / 自定义别名）、20% 低电量 OTA 保护与 USB 调试接口。 |
| **两层转写与本地声纹** | 本机进程内运行 FireRed 流式 VAD 与 ReDimNet2 声纹模型（纯 NumPy 聚类，支持拆分至独立 `alldayrec --infer` 计算节点）。云端定稿支持 **阿里云百炼千问**、**火山引擎豆包 Seed-ASR 2.0**、**阶跃星辰**、**AssemblyAI Universal-2**，也可设置 `ENGINE=local` 纯本地 sherpa-onnx 转写；页面打开时几秒内输出流式初稿字幕。 |
| **L1 + S1 + L2 分层记忆** | 底层 L1 严格线性硬切保留原始时间结构；可选 **S1 语义哨兵与 Curator Agent** 自动抽离嵌入会议的独立插播电话；可选 **L2 `Episode` 同场聚合** 将被打断或短暂离席后续接的多段会话折叠为单张逻辑卡片，生成统一摘要、跨段去重待办与可点击插播分隔条，支持一键无损拆回。 |
| **说话人认人与 `persona_v2`** | 自动识别「我」与已命名人物，支持语音证据回听确认、别名合并与外放/广播媒体折叠；可选 **`persona_v2`** 仅以人物本人经声纹验证的原句作为证据生成人物侧写（事实、特征、近期动态、他人提及与未结事项），每条附原句时间锚点，源对话改动后自动失效重算。 |
| **待办闸门与每日回顾** | 自动提取带截止日期的待办与决定；可选五维 **Todo Gate** 过滤随口闲聊与非承诺项（支持一键恢复）；后续对话提到完成或放弃时自动闭环并保留原话证据；每日定时生成前一天回顾与轻量目录索引。 |
| **全文检索与远程 MCP** | SQLite FTS5 二元组全文检索，返回按相关度排序的对话与原句高亮；提供 `day`、`search`、`grep`、`transcript_at`、`person`、`due` 等 MCP 工具。网页「接入 AI」分为**网页/云端 AI**（按应用签发可随时作废的默认只读链接 `/mcp/k/<secret>`）与**本地 Agent**（Claude Code、Codex、Cursor、Cherry Studio）。 |
| **原音掌控、封存与多租户** | 原始音频不做软件 DSP 降噪，仅按设备做 −26 dBov 固定电平校准；支持本地磁盘或 S3 / OpenDAL 对象存储，按小时归档，支持**四档原音留存策略**（永久 / 90 天 / 30 天 / 0 天）。单进程隔离多租户，支持运行时动态热挂载/卸载租户与可插拔 `AuthProvider` 鉴权扩展点。 |
| **导出与开放数据** | 单段对话转写一键复制或导出 TXT / SRT，音频导出 m4a / WAV；全部结构化数据保存在标准 SQLite（`live.db`），可搭配命令行 `lr.py` 或直接查询，支持 Prometheus 指标推送（`VM_INGEST_URL`；独立 `--infer` 节点提供 `/metrics`）、`/api/perf` 与可选前端可观测指标。 |

## 界面一览

<div align="center">

<img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/person-zh-20261229.png" width="235" align="top" alt="persona_v2 人物侧写：每条事实附带原句时间戳可回听"> &nbsp; <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/search-zh-20261229.png" width="235" align="top" alt="FTS5 二元组全文检索与高亮定位"> &nbsp; <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/ios-timeline-zh-20261229.png" width="235" align="top" alt="iPhone App 原生界面">

<sub>`persona_v2` 原句实证人物档案 · FTS5 全文检索与相关度排序 · iOS 客户端实机界面</sub>

</div>

## 系统架构与演进

<a href="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-wide-zh-light-20261230.png">
<picture>
  <source media="(max-width: 600px) and (prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-narrow-zh-dark-20261230.png">
  <source media="(max-width: 600px)" srcset="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-narrow-zh-light-20261230.png">
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-wide-zh-dark-20261230.png">
  <img alt="AllDayRec 系统架构图：开源蓝牙录音硬件、安克录音豆、手机 App、浏览器直录与文件导入上传至自部署服务端；服务端完成按小时归档与原音清理、FireRed VAD、双层 ASR、ReDimNet2 声纹（可拆独立 --infer 节点）、L1+S1+L2 Episode 聚合、persona_v2 与 FTS5 索引；网页/App、全文检索、远程 MCP 与命令行共读同一份租户记忆" src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/architecture-wide-zh-light-20261230.png">
</picture>
</a>

近期核心架构演进：

1. **存储与原音留存**。支持本地磁盘与 S3 兼容存储，可选 OpenDAL。按设备和小时归档新录音。原音默认永久保留，也可在「我的」中选择 90 天、30 天或 0 天。原音过期后仍保留文字、摘要和待办。
2. **记忆分层（L1 → S1 Curator → L2 `Episode`）**：在严格线性的 L1 物理对话层之上，叠加 S1 语义哨兵抽离独立插播通话，并按需在 L2 将同场打断续接的多段折叠为统一 `Episode` 视图，保留所有原始 L1 数据且支持一键无损拆回。
3. **推理与鉴权解耦**：声纹聚类移除重依赖改用纯 NumPy，重模型可独立部署为 `alldayrec --infer` 节点；服务端新增动态租户热挂载/卸载与可插拔 `AuthProvider` 接口，方便二次集成与多用户隔离运行。
4. **检索与 Agent 接入升级**：内置 SQLite FTS5 二元组检索与 `transcript_at` / `grep` 上下文窗口原语；可撤销 `/mcp/k/<secret>` 链接严格限定仅访问 `/mcp`、默认只读且全链路剥离凭证日志。

完整数据流说明见[架构与数据流](https://alldayrec.suyiiyii.top/explanation/architecture.html)与[领域模型](https://alldayrec.suyiiyii.top/explanation/domain-model.html)。

## 快速开始

默认配置使用一把[阿里云百炼（DashScope）](https://bailian.console.aliyun.com/)北京区 API key（语音识别和大模型可共用），也可更换为 AssemblyAI Universal-2、豆包、阶跃星辰、任意 OpenAI 兼容模型或纯本地 `ENGINE=local`（见[更换语音识别引擎](https://alldayrec.suyiiyii.top/how-to/change-asr-engine.html)）。以下三种部署方式任选其一：

### 1. 用 `uvx` 运行（最快）

需要 [uv](https://docs.astral.sh/uv/)（Python 3.11–3.14）和 `ffmpeg`。在空目录新建 `.env`：

```ini
DASHSCOPE_API_KEY=<你的百炼 key>
LLM_API_KEY=<同一把百炼 key>
LLM_BASE_URL=https://dashscope.aliyuncs.com/compatible-mode/v1
LLM_MODEL=qwen-plus
```

执行启动命令，并打开日志里 `first start: ...` 提示的地址：

```bash
uvx --env-file .env alldayrec
```

pip 安装、数据目录与公网连接见[用 uvx 或 pip 运行](https://alldayrec.suyiiyii.top/how-to/run-uvx.html)。

### 2. 用 Docker Compose 部署

```bash
git clone https://github.com/suyiiyii/alldayrec && cd alldayrec
cp .env.example .env    # 填写 DASHSCOPE_API_KEY 和 LLM_API_KEY
mkdir -p data && echo '[{"id": "main", "token": "'$(openssl rand -hex 16)'", "data": "/data/main", "recordings": "/data/main/recordings"}]' > data/tenants.json && chmod 600 data/tenants.json
docker compose up -d && docker compose logs -f
```

打开 `http://<服务器 IP>:8770/?token=<你的 token>`（token 在 `data/tenants.json` 中）。端口、对象存储、独立推理节点与 HTTPS 反向代理见[用 Docker 部署](https://alldayrec.suyiiyii.top/how-to/deploy-docker.html)。

### 3. 从源码运行

需要 `uv`、`ffmpeg`、Node 22 和 `pnpm`：

```bash
git clone https://github.com/suyiiyii/alldayrec && cd alldayrec && cp .env.example .env    # 填写 API key
(cd web && pnpm install && pnpm build)
cd server && uv sync && set -a && . ../.env && set +a && uv run alldayrec
```

详见[从源码运行](https://alldayrec.suyiiyii.top/how-to/deploy-without-docker.html)。

### 连接客户端开始录音

- **iPhone**：从 [App Store](https://apps.apple.com/app/id6838781769) 安装（中国大陆与欧盟区暂未上架，可在这些地区用 Xcode 从源码构建）。
- **Android**：从 [Google Play](https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec) 安装，或下载 [GitHub Releases](https://github.com/suyiiyii/alldayrec/releases) 最新 `apk-v*` 安装包。
- **浏览器**：直接打开服务端 `/record` 页录音，或在 `/import` 页批量导入已有音频文件。

打开网页「连接手机」页扫描二维码即可完成服务端配对；详细步骤见[安装并连接手机 App](https://alldayrec.suyiiyii.top/how-to/install-app.html)与[让手机连上服务器](https://alldayrec.suyiiyii.top/how-to/remote-access.html)。

多台设备同时录音时，服务器分别转写每台设备的音频。离线补传也按各自的录音时间处理，使用付费转写服务时每路都可能产生费用。

## 硬件

想全天佩戴，可以接这几种录音设备：

- **开源录音设备**：自己做的 `LR-X1`（Seeed XIAO nRF52840 Sense，板载麦克风）或 `LR-P3`（Pro Micro nRF52840，nice!nano V2 兼容版，飞线手焊并装进 3D 打印外壳）。一直往存储卡里录，连上手机就同步；在 App 里可以查找附近的设备、让它闪灯或响铃（带蜂鸣器的机型），并设置别名。零件、接线和外壳：[录音设备硬件](https://alldayrec.suyiiyii.top/reference/hardware.html)、[`hardware/lr-p3/`](hardware/lr-p3/README.md)、[`firmware/devkit/`](firmware/devkit/README.md)。
- **更小的卡片式录音设备（开发中）**：自研板卡，板载存储、蜂鸣器和按键；固件已支持同系列自研录音板卡。完成首板实测后会在 Releases 和文档里公布型号、零件与复刻说明。
- **[安克录音豆（D3200）](https://alldayrec.suyiiyii.top/how-to/bind-recorder.html#安克录音豆)**：在 iPhone 或安卓 App 的「添加录音设备」里直接连接。

<p align="center">
  <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/hardware/lr-p3/renders/p3-assembled-4view.png" width="380" alt="LR-P3 开源手焊录音设备四视图">
</p>

## 文档导航

完整中英文文档站：[alldayrec.suyiiyii.top](https://alldayrec.suyiiyii.top/)

- [新手入门](https://alldayrec.suyiiyii.top/start.html)：交给 AI Agent 代装或按系统步骤装好，扫码连接手机，录下第一段对话（Mac / Windows 图形启动器即将推出）。
- [教程](https://alldayrec.suyiiyii.top/tutorial/first-run.html)：从零跑通第一句转写与第一张摘要卡片。
- [操作指南](https://alldayrec.suyiiyii.top/how-to/run-uvx.html)：自部署、手机配对、绑定录音设备、导入音频、接入 MCP、多租户、备份与升级。
- [参考手册](https://alldayrec.suyiiyii.top/reference/configuration.html)：环境变量、HTTP API、MCP 工具、CLI、数据目录、模型文件与硬件资料。
- [原理与说明](https://alldayrec.suyiiyii.top/explanation/intro.html)：产品定位、架构与数据流、隐私与数据去向、语音识别评测与[局限和路线图](https://alldayrec.suyiiyii.top/explanation/roadmap.html)。
- 仓库设计原则：[产品原则](docs/PRODUCT.md) · [设计与工程品味](docs/DESIGN.md) · [安全边界与威胁模型](docs/SECURITY.md)。

## 参与贡献

欢迎提交 [Issue](https://github.com/suyiiyii/alldayrec/issues) 与 PR。开发流程、测试分级与提交规范见[如何参与开发](https://alldayrec.suyiiyii.top/how-to/contribute.html)与 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 隐私与法律

录音会记录周围他人的声音。请在使用前告知对话参与者，按当地法律要求取得必要同意（部分司法辖区要求所有参与方明示同意）。数据留在你自己的服务器上，音频与文本只会发送给你显式配置的语音识别与大模型服务商；完整数据去向见[隐私与数据去向](https://alldayrec.suyiiyii.top/explanation/privacy.html)。

Anker、Soundcore 等第三方产品名称归各自权利人所有，本项目与它们没有隶属或合作关系。

## 许可

采用 MIT 协议开源，见 [LICENSE](LICENSE)。仓库内集成的第三方组件（Omi devkit、Opus、FireRedVAD 后处理等）保留各自原始许可，见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

## Star History

[![Star History Chart](https://api.star-history.com/svg?repos=suyiiyii/alldayrec&type=Date)](https://star-history.com/#suyiiyii/alldayrec&Date)
