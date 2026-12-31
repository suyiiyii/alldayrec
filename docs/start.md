---
type: tutorial
description: "新手入门：用 Mac / Windows 图形启动器或 AI Agent 一键装好 AllDayRec，填一个 API Key，连接手机，录下第一段对话。"
---

# 新手入门

AllDayRec（全天录）把你每天说的话录下来，转成带说话人的文字、摘要和待办，存在你自己的电脑里。你不需要懂命令行，按下面的情况选一条路就行。

## 选一条适合你的路

### 1. Mac / Windows：用图形启动器

1. 从 [GitHub Releases](https://github.com/suyiiyii/alldayrec/releases) 下载并安装 AllDayRec 启动器（macOS 或 Windows）。
2. 打开启动器，它会启动本机服务并打开浏览器里的网页向导。
3. 在向导里填入你的 API Key（默认用[阿里云百炼](https://bailian.console.aliyun.com/)北京区的 key，语音识别和大模型共用这一把），当场验证。
4. 按向导提示连接手机：用手机 App 扫网页上的二维码，或者在同一 Wi-Fi 下点一下发现的服务端，再在电脑上点允许。
5. 打开网页，对着手机说几句话，就能看到第一段带说话人的对话。

启动器平时待在系统托盘里，负责开关服务和检查更新；记录都在你自己的浏览器里看。

### 2. 交给 AI Agent 一键代装

如果你已经在用 Claude Code、Codex、Cursor 这类 AI Agent，把下面这段话直接复制给它。它会读本页，按你的系统用 `uvx` 或 Docker 安装，用诊断命令检查端口、网络、key 和磁盘，并用 `set-key` 命令帮你填好 key。

**中文提示词**

```text
帮我在这台电脑上安装 AllDayRec 服务端。先读 https://alldayrec.suyiiyii.top/start.html ，按里面适合本机系统的步骤用 uvx 或 Docker 安装。需要 API key 时问我要，用 set-key 命令填好，并用诊断命令确认端口、网络、key 和磁盘正常。不要把我的 API key 打印出来、发到聊天里或提交到任何地方。装好后确认服务正常，再打开手机配对页面。
```

**English prompt**

```text
Install the AllDayRec server on this computer for me. First read https://suyiiyii.github.io/alldayrec/en/start.html and follow the steps for this operating system, installing with uvx or Docker. Ask me for an API key when needed, store it with the set-key command, and run the diagnostic command to check the port, network, key and disk. Never print, forward or commit my API key. When the server is healthy, open the phone pairing page.
```

Agent 需要你提供一把大模型 API Key；把 key 交给它填进本机配置即可，不要写进公开仓库或发给其他人。

### 3. Linux / Docker / 进阶部署

想自己动手或长期运行，直接看这些详细文档：

- [用 uvx 或 pip 运行](./how-to/run-uvx.md)：不用 Docker，不克隆代码。
- [用 Docker 部署](./how-to/deploy-docker.md)：长期在 Linux 或 macOS 上运行。
- [从源码运行](./how-to/deploy-without-docker.md)：改代码或自行构建。
- [如何让手机连上服务器](./how-to/remote-access.md)：局域网、Tailscale 或公网 HTTPS。
- [如何安装并连接手机 App](./how-to/install-app.md)：iPhone 和安卓。
- [第一次跑起来](./tutorial/first-run.md)：用 Docker 走一遍完整流程。

Linux 没有图形启动器，可以让 AI Agent 按上面的提示词装成后台进程，或按这些文档手动运行。

## 开始之前要知道的限制

- **电脑关机或睡眠时**：手机照常录音，等电脑恢复后再补传和转写，录音不会丢。
- **出门在外看记录**：手机或电脑要在同一个能访问服务器的网络里；在外面看记录需要装 Tailscale 这类工具，或者给服务器配 HTTPS 公网地址。
- **局域网默认走 `http://`**：不加密。在公司、学校、咖啡馆等公共 Wi-Fi 下，建议用 Tailscale 或 HTTPS。
- **数据在你自己手里**：录音和文字保存在这台电脑上；只有你配置的语音识别和大模型服务会收到音频或文字。

## 下一步

- [如何让手机连上服务器](./how-to/remote-access.md)
- [如何把 AI 助手接入 MCP](./how-to/connect-mcp.md)：让你的 AI Agent 查询每天的记录。
- [如何用 Cloudflare Tunnel 提供公网地址](./how-to/cloudflare-tunnel.md)：没有公网服务器或域名时。
