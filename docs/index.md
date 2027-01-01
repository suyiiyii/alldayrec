---
layout: home
# Keep the SEO title aligned with the README hook; the hero uses the brand tagline.
title: 开源的全天录音，让 Agent 更懂你
titleTemplate: "AllDayRec（全天录）：:title"
hero:
  name: AllDayRec（全天录）
  text: 全天记录，让 Agent 更懂你
  tagline: 从早录到晚，把一天整理成可以查的记录：谁说了什么，定了什么，你答应过什么。录音和文字保存在你自己的服务器上。<br>读作 all day rec。
  image:
    src: https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/live-zh-20261229.png
    alt: 实时页：边说边出的字幕和对话摘要（示例数据）
  actions:
    # the online demo is pages of its own next to the docs: target keeps the docs' router from taking the link
    - theme: brand
      text: 在线体验
      link: /demo/
      target: _self
    - theme: alt
      text: 开始使用
      link: /start
    - theme: alt
      text: GitHub
      link: https://github.com/suyiiyii/alldayrec
features:
  - title: 看得到谁说了什么
    details: 打开实时页，说话几秒后就有字幕，随后整理成带说话人的文字。给一个声音起过名字，下次就能认出来。
  - title: 记得你答应过的事
    details: 每段对话都有标题、摘要、决定和待办。待办附着当时的原话，方便核对。
  - title: 找得回每一句
    details: 搜标题、摘要和全部原文。原音还在时，点一句就能听当时的声音。
  - title: 每天一篇回顾
    details: 几分钟看完昨天聊了什么、和谁聊的、还有什么没办。
  - title: 让 Agent 帮你查
    details: 接上 Claude Code、Codex 或 Cursor，直接问「我上周二答应了谁什么事」。
    link: /how-to/connect-mcp
    linkText: 接入方法
  - title: 数据由你保管
    details: 原音可以一直保留，也可以设成 90、30 或 0 天后清理。声纹能一键清空。
    link: /explanation/privacy
    linkText: 数据会发到哪里
---

<div class="vp-doc" style="max-width: 960px; margin: 40px auto 0; padding: 0 24px">

## 界面一览

<div class="home-gallery">
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/timeline-feed-zh-20261229.png" alt="时间线：每段对话的摘要、昨天的回顾和待办">
    <figcaption>时间线和昨天的回顾</figcaption>
  </figure>
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/episode-zh-20261229.png" alt="一段对话的详情：摘要、参与的人和议题">
    <figcaption>一段对话的摘要和议题</figcaption>
  </figure>
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/person-zh-20261229.png" alt="人物页：介绍和近况，每条附带出处时间">
    <figcaption>人物页，每条都有出处</figcaption>
  </figure>
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/search-zh-20261229.png" alt="搜索「固件」：列出对话并标出命中的原句">
    <figcaption>搜索每一句原话</figcaption>
  </figure>
</div>

截图里的人物和对话都是示例。<a href="./demo/" target="_self">在线体验</a>用的也是示例数据，不用安装。

## 用什么录

- **手机**：iPhone 和安卓都能在锁屏后继续录。
- **录音设备**：可以[自己做一个](./reference/hardware.md)，图纸和固件都开源，也可以连接[安克录音豆](./how-to/bind-recorder.md#安克录音豆)。
- **浏览器**：打开网页录音页，用电脑的麦克风录。
- **已有的录音**：[导入音频文件](./how-to/import-recordings.md)，按录音时间归到当天。

## 需要准备什么

- **一台保存录音的电脑或服务器**：Mac、Windows、Linux 都行。它关机时手机照常录，开机后再补传。
- **一部手机**：用来录音和查看。只想先试试，用电脑浏览器也可以。
- **一把语音识别和大模型的 API Key**：默认用阿里云百炼，一把就够。软件免费，识别费用付给你选的服务商，默认引擎约 ¥0.05 每小时音频，大模型另计。也可以[在本机转写](./how-to/change-asr-engine.md)。

使用外部服务时，它们会收到要处理的音频或文字。录音前请告诉身边的人，并遵守当地法律。

## 怎么开始

1. **在电脑上启动服务**：照着[新手入门](./start.md)做，也可以[交给电脑上的 AI Agent](./start.md#agent)代装。
2. **装好手机 App**：从下面选一个安装。App Store 目前没有在中国大陆和欧盟上架，见[安装说明](./how-to/install-app.md)。
3. **连接手机，说几句话**：[核对 6 位码或扫码](./start.md#phone)，开始录音，转写完成后就能在时间线看到。

<div class="home-badges" id="获取客户端">
  <a href="https://apps.apple.com/app/id6838781769"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-app-store-zh-20261229.svg" alt="下载 App，请前往 App Store"></a>
  <a href="https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-google-play-zh-20261229.svg" alt="下载应用，请到 Google Play"></a>
  <a href="https://github.com/suyiiyii/alldayrec/releases"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-android-apk-zh-20261229.svg" alt="从 GitHub Releases 下载 Android APK"></a>
</div>

## 技术细节 {#文档导航}

- **转写**：语音检测和声纹在你的服务器上运行，文字由[你选的识别引擎](./how-to/change-asr-engine.md)生成，支持千问、豆包、阶跃星辰、AssemblyAI 和本机转写。
- **整理**：可选把被打断的同一场对话合成一条，随时能拆回原来的片段。见[架构与数据流](./explanation/architecture.md)和[领域模型](./explanation/domain-model.md)。
- **接入**：提供 [MCP](./reference/mcp.md)、[HTTP API](./reference/api.md) 和[命令行](./reference/cli.md)。
- **部署**：可用 [uvx](./how-to/run-uvx.md)、[Docker](./how-to/deploy-docker.md) 或[源码](./how-to/deploy-without-docker.md)运行，音频存本地磁盘或 S3，一台服务器可以给[多个人](./how-to/add-person.md)分开使用。见[配置项](./reference/configuration.md)。
- **开源**：代码采用 MIT 许可，欢迎[参与开发](./how-to/contribute.md)。

给 AI Agent 的入口：<a href="./llms.txt" target="_self">llms.txt</a>（全部页面的目录）、<a href="./llms-full.txt" target="_self">llms-full.txt</a>（全部内容合成一个文件）、<a href="./SKILL.md" target="_self">SKILL.md</a>（部署并连接 AllDayRec 的 Agent 技能文件）。每一页把地址里的 `.html` 换成 `.md` 就是它的 Markdown 原文。

## 联系

使用问题和建议请提 [GitHub Issue](https://github.com/suyiiyii/alldayrec/issues)。不方便公开的，写信到 [suyiiyii@gmail.com](mailto:suyiiyii@gmail.com)。另见 [App 隐私政策](./reference/app-privacy.md)。

</div>
