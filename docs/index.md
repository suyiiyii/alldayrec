---
layout: home
# Keep the SEO title aligned with the README hook; the hero uses the brand tagline.
title: 开源的全天录音，让 Agent 更懂你
titleTemplate: "AllDayRec（全天录）：:title"
hero:
  name: AllDayRec（全天录）
  text: 全天记录，让 Agent 更懂你
  tagline: 用你已有的设备记录每一天：戴着录、用手机录，或导入其他设备的录音，整理成运行在你自己服务器上、每句话都能回听原声、AI Agent 可经 MCP 检索的个人记忆。<br>读作 all day rec。
  image:
    src: https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/live-zh-20261229.png
    alt: 实时页：实时流式字幕与 AI 实时议题摘要（示例数据）
  actions:
    # the online demo is pages of its own next to the docs: target keeps the docs' router from taking the link
    - theme: brand
      text: 在线体验
      link: /demo/
      target: _self
    - theme: alt
      text: 新手入门
      link: /start
    - theme: alt
      text: 快速开始
      link: /tutorial/first-run
    - theme: alt
      text: 系统架构
      link: /explanation/architecture
    - theme: alt
      text: GitHub
      link: https://github.com/suyiiyii/alldayrec
features:
  - title: 多端采集与开放硬件
    details: iPhone（App Store）、Android（Google Play / APK）、浏览器直录与音频文件导入；支持开源录音设备（LR-X1 / LR-P3）与安克录音豆实时同步。
    link: /how-to/install-app
  - title: 两层转写与本地声纹
    details: 本机运行 FireRed VAD 与 ReDimNet2 声纹（纯 NumPy 聚类，可拆独立 <code>--infer</code> 节点）；云端定稿支持千问、豆包、阶跃、AssemblyAI Universal-2，也可 <code>ENGINE=local</code> 本机转写。
    link: /how-to/change-asr-engine
  - title: L1 + S1 + L2 分层记忆
    details: 底层 L1 严格线性切分；可选 S1 Curator 抽离插播通话，L2 <code>Episode</code> 将同场打断续接折叠为统一摘要与去重待办，支持一键无损拆回。
    link: /explanation/architecture
  - title: 声纹认人与 persona_v2
    details: 认出自己与已命名人物，支持原声复核与一键清空声纹（<code>DELETE /api/voiceprints</code>）；可选 <code>persona_v2</code> 仅以本人原句为证据生成侧写，源对话改动自动失效重算。
    link: /explanation/privacy
  - title: 待办闸门、FTS5 与 MCP
    details: 可选五维 Todo Gate 过滤闲聊（支持一键恢复），后续对话提到完成或放弃时自动闭环待办（<code>todo_auto</code>）；SQLite FTS5 二元组检索；远程 MCP 端点按网页/云端 AI（可作废只读链接）与本地 Agent 分别接入。
    link: /how-to/connect-mcp
  - title: 原音掌控与隔离多租户
    details: 按设备和小时归档，支持本地磁盘或 S3、四档原音留存及多租户隔离。
    link: /reference/configuration
---

<div class="vp-doc" style="max-width: 960px; margin: 40px auto 0; padding: 0 24px">

## 获取客户端

<div class="home-badges">
  <a href="https://apps.apple.com/app/id6838781769"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-app-store-zh-20261229.svg" alt="下载 App，请前往 App Store"></a>
  <a href="https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-google-play-zh-20261229.svg" alt="下载应用，请到 Google Play"></a>
  <a href="https://github.com/suyiiyii/alldayrec/releases"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-android-apk-zh-20261229.svg" alt="从 GitHub Releases 下载 Android APK"></a>
</div>

## 界面一览

<div class="home-gallery">
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/timeline-feed-zh-20261229.png" alt="时间线：L2 同场续接合并卡片、昨日回顾与每日对话">
    <figcaption>时间线与 L2 同场合并卡片</figcaption>
  </figure>
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/episode-zh-20261229.png" alt="L2 Episode 详情：统一摘要、插播通话分隔条与去重待办">
    <figcaption>L2 Episode 统一详情与无损拆回</figcaption>
  </figure>
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/person-zh-20261229.png" alt="persona_v2 人物侧写：每条事实附带原句时间戳可回听">
    <figcaption>persona_v2 原句实证人物档案</figcaption>
  </figure>
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/search-zh-20261229.png" alt="FTS5 二元组全文检索与高亮定位">
    <figcaption>FTS5 全文检索与高亮定位</figcaption>
  </figure>
</div>

## 文档导航

- [新手入门](./start.md)：交给 AI Agent 代装或按系统步骤装好，填入 API Key，扫码连接手机，录下第一段对话（Mac / Windows 图形启动器即将推出）。
- [教程](./tutorial/first-run.md)：从零开始跑起服务器，在网页上看到第一句转写。
- [操作指南](./how-to/run-uvx.md)：uvx / Docker / 源码部署、安装并连接 App、绑定录音设备、导入录音、更换 ASR、接入 MCP、多租户、备份与升级。
- [参考](./reference/configuration.md)：配置项、HTTP API、MCP 工具、命令行 `lr.py`、网页与 App、数据目录、模型文件、硬件与隐私政策。
- [说明](./explanation/intro.md)：产品定位、架构与数据流、领域模型、隐私与数据去向、语音识别评测、局限与路线图。

给 AI Agent 的入口：<a href="./llms.txt" target="_self">llms.txt</a>（全部页面的目录）、<a href="./llms-full.txt" target="_self">llms-full.txt</a>（全部内容合成一个文件）、<a href="./SKILL.md" target="_self">SKILL.md</a>（部署并连接 AllDayRec 的 Agent 技能文件）。每一页把地址里的 `.html` 换成 `.md` 就是它的 Markdown 原文。

</div>
