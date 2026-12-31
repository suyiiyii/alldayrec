---
type: tutorial
description: "Start here: install AllDayRec with the Mac / Windows launcher or hand it to an AI agent, add one API key, connect your phone and record your first conversation."
---

# Start here

AllDayRec records your day, turns it into transcripts with speakers, summaries and to-dos, and keeps it on your own computer. You do not need to know the command line. Pick the path that fits you.

## Pick your path

### 1. Mac / Windows: use the graphical launcher

1. Download and install the AllDayRec launcher for macOS or Windows from [GitHub Releases](https://github.com/suyiiyii/alldayrec/releases).
2. Open the launcher. It starts the local server and opens a setup wizard in your browser.
3. In the wizard, enter your API key (by default an [Alibaba Cloud Bailian](https://bailian.console.aliyun.com/) key for the Beijing region; one key serves both speech recognition and the LLM) and check it on the spot.
4. Connect your phone as the wizard shows: scan the QR code on the page with the phone app, or tap the server found on the same Wi-Fi and allow it on your computer.
5. Open the web UI and say a few sentences into your phone to see your first conversation with speakers.

The launcher stays in the system tray and starts or stops the server and checks for updates; your recordings live in your own browser.

### 2. Let an AI agent install it

If you already use an AI agent such as Claude Code, Codex or Cursor, copy the prompt below to it. It reads this page, installs with `uvx` or Docker for your operating system, checks the port, network, key and disk with the diagnostic command, and stores your key with `set-key`.

**English prompt**

```text
Install the AllDayRec server on this computer for me. First read https://suyiiyii.github.io/alldayrec/en/start.html and follow the steps for this operating system, installing with uvx or Docker. Ask me for an API key when needed, store it with the set-key command, and run the diagnostic command to check the port, network, key and disk. Never print, forward or commit my API key. When the server is healthy, open the phone pairing page.
```

**中文提示词**

```text
帮我在这台电脑上安装 AllDayRec 服务端。先读 https://alldayrec.suyiiyii.top/start.html ，按里面适合本机系统的步骤用 uvx 或 Docker 安装。需要 API key 时问我要，用 set-key 命令填好，并用诊断命令确认端口、网络、key 和磁盘正常。不要把我的 API key 打印出来、发到聊天里或提交到任何地方。装好后确认服务正常，再打开手机配对页面。
```

The agent needs an LLM API key from you. Give it the key to store in your local configuration; do not put it in a public repository or send it to anyone else.

### 3. Linux / Docker / advanced setup

To run it yourself or keep it running long-term, go straight to the guides:

- [How to run with uvx or pip](./how-to/run-uvx.md): no Docker, no clone of the code.
- [How to deploy with Docker](./how-to/deploy-docker.md): long-term on Linux or macOS.
- [How to run from source](./how-to/deploy-without-docker.md): change the code or build it yourself.
- [How to reach the server from a phone](./how-to/remote-access.md): LAN, Tailscale or public HTTPS.
- [How to install and connect the phone app](./how-to/install-app.md): iPhone and Android.
- [Your first transcript](./tutorial/first-run.md): a complete walkthrough with Docker.

There is no graphical launcher for Linux: let an AI agent install it as a background process with the prompt above, or run it yourself following these guides.

## Limits to know before you start

- **When the computer is off or asleep**: the phone keeps recording, then uploads and transcribes once the computer is back, so no recording is lost.
- **Viewing your records away from home**: the phone or computer must reach the server; away from home, use a tool such as Tailscale or give the server a public HTTPS address.
- **The LAN uses plain `http://`**: it is not encrypted. On public Wi-Fi such as a company, school or café, prefer Tailscale or HTTPS.
- **Your data stays yours**: recordings and text are kept on this computer; only the speech recognition and LLM services you configure receive audio or text.

## Next steps

- [How to reach the server from a phone](./how-to/remote-access.md)
- [How to connect an AI agent over MCP](./how-to/connect-mcp.md): let your agent query every day's records.
- [How to publish with Cloudflare Tunnel](./how-to/cloudflare-tunnel.md): when you have no public server or domain.
