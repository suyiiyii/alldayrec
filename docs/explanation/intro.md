---
type: explanation
description: "AllDayRec（全天录）：开源的全天录音，让 Agent 更懂你。界面一览、能做什么，以及和录音豆、心力球、Plaud 等产品的对比。"
---

# 简介与定位

全天录是跑在你自己服务器上的全天录音和记忆服务。用手机、开源录音设备或飞书录音豆从早录到晚，服务器在一分钟内把音频变成带说话人的转写，再整理成一天的时间线：对话摘要、认出的人、待办和每日回顾。原始录音一直留着，每句话都能点开听原声。

## 界面一览

| ![实时字幕与 AI 实时摘要](https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/live-zh-20261229.png) | ![时间线与 L2 同场合并卡片](https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/timeline-feed-zh-20261229.png) | ![L2 Episode 统一详情](https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/episode-zh-20261229.png) |
|:--:|:--:|:--:|
| 实时字幕与 AI 实时摘要 | 时间线：L2 同场续接合并卡片与昨日回顾 | L2 Episode：统一摘要、插播通话分隔条与去重待办 |

| ![persona_v2 人物档案](https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/person-zh-20261229.png) | ![FTS5 全文检索](https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/search-zh-20261229.png) | ![iPhone App 原生界面](https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/ios-timeline-zh-20261229.png) |
|:--:|:--:|:--:|
| `persona_v2` 原句实证人物侧写 | FTS5 二元组全文检索与高亮定位 | iPhone App 原生界面 |

以上截图均由真实服务端、网页与 iOS 模拟器在隔离示例数据上实拍。

## 为什么做这个

- **用你已有的设备。** [飞书录音豆](../how-to/bind-recorder.md#飞书录音豆)和[开源录音设备](../reference/hardware.md)直接连 App 实时同步；其他设备的录音文件可以[导入](../how-to/import-recordings.md)；没有设备，安卓、iPhone App 和浏览器都能直接录。
- **原始录音一直留着。** 每句话都能点开回放核对，以后有了更好的模型，还能把过去重新转写一遍。
- **数据在你自己的服务器上。** 音频只发给你选的语音识别服务，转写只发给你选的大模型。
- **软件免费，按用量付费。** 转写和大模型按用量付给你选的服务，默认的千问转写约 ¥0.05/小时音频。
- **你的 Agent 能查你的每一天。** 通过远程 MCP 端点（Claude Code、Codex、Cursor）。

## 能做什么

- **多端采集与开放硬件。** iPhone（[App Store](https://apps.apple.com/app/id6838781769)）、Android（[Google Play](https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec) / [APK](https://github.com/suyiiyii/alldayrec/releases)）、浏览器 `/record` 页直接录；[飞书录音豆](../how-to/bind-recorder.md#飞书录音豆)与[开源录音设备](../reference/hardware.md)直连 App 实时同步；已有音频文件可从网页[批量导入](../how-to/import-recordings.md)。
- **两层转写与本地声纹。** 定稿支持阿里云百炼千问、火山引擎豆包 Seed-ASR 2.0、阶跃星辰、AssemblyAI Universal-2，也可 `ENGINE=local` 本机转写；页面开着时几秒内出流式初稿。本机纯 NumPy 声纹聚类（可拆独立 `--infer` 节点）。
- **L1 + S1 + L2 分层记忆。** 底层 L1 严格线性切分；可选 S1 Curator 抽离插播通话，L2 `Episode` 同场聚合折叠卡片并生成统一摘要与去重待办，一键无损拆回。
- **认人与 `persona_v2`。** 认出自己和已命名人物，支持语音片段确认与通过 `DELETE /api/voiceprints` 一键清空声纹；可选 `persona_v2` 仅以人物本人原句生成带时间戳出处的侧写。
- **待办闸门、FTS5 与远程 MCP。** 可选五维 Todo Gate 过滤随口闲聊（支持一键恢复），后续对话提到完成或放弃时由 `todo_auto` 自动闭环并保留原话证据；每日回顾；SQLite FTS5 全文检索；远程 MCP 按网页/云端 AI（可作废只读链接）与本地 Agent 分别接入。
- **原音掌控与隔离多租户。** 默认长期保留原音，并支持单对话 Opus 封存、级联硬删除与四档原音留存策略（永久 / 90 天 / 30 天 / 0 天）；单进程多租户隔离，支持运行时动态挂载与 `AuthProvider` 扩展点。

## 和市面产品比

<div class="compare">

| | **AllDayRec** | 飞书录音豆 | OPPO 心力球 | 钉钉 A1 | Plaud | Bee（Amazon） | Omi |
|---|---|---|---|---|---|---|---|
| **价格 / 订阅** | 软件免费；转写按量付费，千问约 ¥0.05/小时；大模型另计 | ¥899 起；送 6 个月 AI 权益，之后会员 ¥69/月[^lrd]，会员转写约 50 小时/月[^lrd3] | ¥499 体验价，邀请制，凭邀请码购买[^xlq2][^xlq3]；只配 OPPO、一加、realme 手机[^xlq]；正式软件定价预计 11 月底公布[^xlq4] | ¥499 / ¥799[^a1c]；会员 ¥599 或 ¥1499/年[^a1] | NotePin S $179[^plaud-dev]；免费 300 分钟/月，Pro $17.99/月[^plaud-plan] | 2026-10-15 重新发布：Frontier $74.99，美国在售；Eclipse $99.99，未定上市日期；Pro $11.99/月[^bee] | 吊坠 $179（促销 $129）；免费 300 云端分钟/月，Pro $269/年[^omi-price] |
| **全天佩戴** | 是：手机 App、飞书录音豆，或自制录音设备边录边写卡 | 单次 8 小时，带充电仓 32 小时[^lrd] | 24 小时连续记录[^xlq] | 贴在手机背面的卡片，连续录 45 小时[^a1] | NotePin S 约 20 小时[^plaud-dev] | Frontier 腕带或衣夹，7 天续航[^bee-x] | 吊坠 |
| **保留原音** | 是，每句可回放、可重新转写 | 设备上传后删除，云端保留；只能在妙记网页逐条下载[^lrd] | 否，「只留文字、不留原音」[^xlq] | 未知 | 是，可导出 MP3 / WAV[^plaud-exp] | 否，处理后删除[^bee] | 可选，默认不存[^omi-audio] |
| **数据在哪** | 你自己的服务器 | 飞书云[^lrd] | OPPO PCC 私密云[^xlq] | 设备 64 GB + 钉钉云[^a1] | Plaud 云[^plaud-plan] | Bee 的云（Bee Private Compute）[^bee] | Omi 云，或自己部署后端[^omi-docs] |
| **说话人识别** | 本机声纹：认得出你自己，记得你起的名字 | 声纹区分说话人[^lrd2] | 声纹区分佩戴者本人[^xlq] | 注册声纹后显示姓名[^a1b] | 区分说话人，可查找替换说话人名[^plaud-rn] | 认得出佩戴者；别人和佩戴者一起做过声音训练后才标名字[^bee-gw] | 区分说话人[^omi-docs] |
| **摘要 / 待办 / 回顾** | 摘要、待办和截止日期、决定、每日回顾 | 纪要、待办[^lrd2] | 今日摘要、待办、项目串联[^xlq] | 纪要、章节、分析与后续跟进[^a1c] | 模板摘要、To-dos[^plaud-app] | 摘要（Pro 不限量）[^bee] | 摘要、待办、日报[^omi-home] |
| **问 AI / MCP** | 问 AI 带出处；远程 MCP | AI 问答[^lrd2]；MCP 未知 | 在微信、飞书里问；MCP[^xlq] | 未知 | Ask Plaud；MCP[^plaud-mcp] | 未知 | Chat；MCP[^omi-mcp] |
| **开放硬件** | 是（`hardware/lr-p3/`） | 否 | 否 | 否 | 否 | 否 | 是[^omi-docs] |
| **开源** | 是（MIT：服务端、网页、App、固件） | 否 | 否 | 否 | 否 | 否 | 是（MIT）[^omi-docs] |

</div>

截至 2026-10-25。「否」指没有公开的设计文件或源码，「未知」指没查到可靠资料。

和 OPPO 心力球、飞书录音豆的逐项对比和怎么选，见[AllDayRec 和心力球、录音豆对比](./vs-xinliqiu.md)。

Limitless 2025-12-05 被 Meta 收购后停售[^limitless]。

## 名字和许可

「LR」「lr」是项目的内部代号，硬件和代码里还在用：录音设备型号 `LR-P3`、固件工具 `lr.sh`、命令行 `lr.py`。

项目以 MIT 许可发布，打包进来的第三方代码（Omi devkit、Opus、FireRedVAD 的后处理等）保留各自的许可，见 [THIRD_PARTY_NOTICES.md](https://github.com/suyiiyii/alldayrec/blob/main/THIRD_PARTY_NOTICES.md)。

[^lrd]: [爱搞机，安克 AI 录音豆评测（价格、AI 权益与会员、续航、音频导出、云端存储）](https://m.igao7.com/news/202601/M0rs0SQkAdD05EZY.html)
[^lrd2]: [52audio，安克 AI 录音豆（声纹、纪要与待办、AI 问答）](https://www.52audio.com/archives/267283.html)
[^lrd3]: [X 用户 @zengge1984：飞书 AI 会员「每个月只有50小时转写」（2026-10-19）](https://x.com/zengge1984/status/2112130096152658009)
[^xlq]: [极客公园，OPPO AI 心力球与白鲸 AI（不留原音、PCC 私密云、声纹、MCP、适配机型）](https://www.geekpark.net/news/372428)
[^xlq2]: [新浪科技，OPPO 心力球 499 元体验价](https://finance.sina.com.cn/tech/digi/2026-09-22/doc-inistexc1962351.shtml)
[^xlq3]: [X 用户 @chenreason：心力球「购买需要邀请码」（2026-10-20）](https://x.com/chenreason/status/2112516784146575480)
[^xlq4]: [X 用户 @QiBoden 转发的心力球套餐说明截图：「预计 2026 年 11 月底公布正式软件版本定价」（2026-10-20）](https://x.com/QiBoden/status/2112436871234256981)
[^a1]: [量子位，DingTalk A1 发布（价格、会员、续航、存储）](https://www.qbitai.com/2025/09/331938.html)
[^a1b]: [钉钉 AI 听记（注册声纹后标注姓名）](https://www.dingtalk.io/zh/blog/ai-minutes-redefining-notes)
[^a1c]: [极客公园，DingTalk A1 体验（转写、纪要、章节、分析）](https://www.geekpark.net/news/353280)
[^plaud-dev]: [Plaud 设备对比（NotePin S 价格、续航）](https://www.plaud.ai/pages/compare-plaud-devices)
[^plaud-plan]: [Plaud AI 会员价格](https://www.plaud.ai/pages/plaud-ai-plan-pricing)
[^plaud-exp]: [Plaud 帮助中心，导出文件（MP3 / WAV）](https://support.plaud.ai/hc/en-us/articles/50835453223705-Export-files)
[^plaud-rn]: [Plaud 更新日志（查找替换说话人名）](https://www.plaud.ai/pages/plaud-release-notes)
[^plaud-app]: [Plaud App 3.0（Highlights、Summary、To-dos、Ask）](https://www.plaud.ai/blogs/news/plaud-app-3-design-intelligence)
[^plaud-mcp]: [Plaud MCP 文档](https://docs.plaud.ai/plaud-mcp-cli/mcp)
[^limitless]: [TechInformed，Meta 收购 Limitless，吊坠停止向新用户销售（2025-12-09）](https://techinformed.com/meta-acquires-limitless-pendant-users-moved-to-free-unlimited-plan/)；[X 上的收购消息（2025-12-05）](https://x.com/LuxAlgo/status/1997019782499987471)
[^bee]: [The Next Web，Amazon 重新推出 Bee（2026-10-15；价格、订阅、美国在售、音频处理后删除）](https://thenextweb.com/news/amazon-bee-frontier-eclipse-subscription)
[^bee-gw]: [GeekWire，Amazon 的 Bee 设备：检测不到佩戴者的声音会自动关机，别人要和佩戴者一起做声音训练才标名字（2026-10-16）](https://www.geekwire.com/2026/amazons-new-bee-ai-devices-have-a-bystander-problem-says-former-aws-security-engineer/)
[^bee-x]: [Bee 官方 X：Frontier 腕戴或夹在衣服上，7 天续航（2026-10-15）](https://x.com/bee__computer/status/2110709597568897052)
[^omi-price]: [Omi 价格](https://www.omi.me/pages/pricing)
[^omi-docs]: [Omi 文档（硬件、固件、App、后端全部开源，可自己部署，说话人识别）](https://docs.omi.me/doc/get_started/introduction)
[^omi-audio]: [Omi 后端，`store_recording_permission` 默认关闭](https://github.com/BasedHardware/omi/blob/main/backend/database/users.py)
[^omi-home]: [Omi 的 README（摘要和待办）](https://github.com/BasedHardware/omi)；[首页源码（Daily Recaps）](https://github.com/BasedHardware/omi/blob/main/app/lib/pages/home/home_content.dart)
[^omi-mcp]: [Omi MCP 文档](https://docs.omi.me/doc/developer/MCP)
