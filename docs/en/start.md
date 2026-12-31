---
type: tutorial
description: "Start here: let an AI agent install AllDayRec or follow the macOS, Windows, or Linux steps, add an API key, scan the QR code with your phone and record your first conversation (Mac / Windows graphical launcher coming soon)."
---

# Start here

AllDayRec records your day, turns it into transcripts with speakers, summaries and to-dos, and keeps it on your own computer. Pick the path that fits you below.

## Pick your path

### 1. Mac / Windows graphical launcher (coming soon)

The Mac and Windows desktop graphical launcher is **coming soon with the desktop installer** (there is no downloadable desktop installer yet; for now, use the AI agent prompt or the per-OS steps below).

Once released, the launcher will stay in the system tray to start or stop the server and check for updates, while you view your recordings in your own browser (the audio and transcripts stay stored on your computer).

### 2. Let an AI agent install it

If you already use a local AI agent such as Claude Code, Codex or Cursor, copy the prompt below to it. It reads this page, follows the steps for your operating system, writes your local configuration and checks that the server is healthy.

**English prompt**

<div class="prompt-wrap">

```text
Install the AllDayRec server on this computer for me. First read https://suyiiyii.github.io/alldayrec/en/start and follow the steps for this operating system (macOS, Windows, or Linux). Ask me for an API key when needed and write it into the local .env (mode 600); never echo, print, forward, or commit my API key or tenant token. After starting the server, verify /api/health returns {"ok":true} and open the phone pairing page (/connect) so I can scan the QR code.
```

</div>

**中文提示词**

<div class="prompt-wrap">

```text
帮我在这台电脑上安装 AllDayRec 服务端。先读 https://alldayrec.suyiiyii.top/start ，按里面适合本机系统（macOS / Windows / Linux）的步骤安装。需要 API key 时问我要，帮我写入本机 .env（权限 600）；不要把我的 API key 或 token 回显出来、转发给他人或提交到任何仓库。启动后用 /api/health 确认服务正常，再帮我打开手机配对页（/connect）让我扫码连接。
```

</div>

**About your API key**: you can give your API key to an AI agent running locally on this computer so it can write it into your local `.env`, and the agent must never echo, print, forward it to an external chat, or commit it to a repository. By default, AllDayRec uses an [Alibaba Cloud Bailian](https://bailian.console.aliyun.com/) key for the Beijing region (one key serves both speech recognition and the LLM); other supported ASR and LLM providers can be configured in `.env` (see [Configuration](./reference/configuration.md)).

Note: once the desktop graphical launcher is released, macOS and Windows will standardize on the launcher (including when installed by an AI agent), while Linux will continue to run as a background service.

### 3. Install by operating system (ready to run today)

These concise steps match what is on `main` today, whether you run them yourself or hand them to an AI agent.

#### macOS

1. Install `uv` and `ffmpeg` (skip if already installed):

   ```bash
   brew install uv ffmpeg
   ```

2. Create a working directory and write `.env` (replace `<your Bailian key>` with your real key; `HOST=0.0.0.0` lets your phone connect over the same LAN or Tailscale):

   ```bash
   mkdir -p ~/alldayrec && cd ~/alldayrec
   cat > .env <<'EOF'
   DASHSCOPE_API_KEY=<your Bailian key>
   LLM_API_KEY=<the same Bailian key>
   LLM_BASE_URL=https://dashscope.aliyuncs.com/compatible-mode/v1
   LLM_MODEL=qwen-plus
   HOST=0.0.0.0
   EOF
   chmod 600 .env
   ```

3. Start the server (the first run downloads ~70 MB of models, creates `tenants.json` with mode `600`, and logs a `/connect?token=<token>` link printed once on first start—stays valid, do not share it):

   ```bash
   uvx --env-file .env alldayrec
   ```

4. In another terminal, check that the health endpoint returns `{"ok":true}`:

   ```bash
   curl -s http://127.0.0.1:8770/api/health
   ```

5. Open the `http://127.0.0.1:8770/connect?token=<token>` link from the startup log in your browser, pick the computer's LAN or Tailscale address on the page, and scan the QR code with your phone. If you prefer running in a container, you can also use Docker Compose (see Linux option A below).

#### Windows (currently via WSL2)

The current server on `main` uses POSIX file locking and cannot run natively under Windows Python yet. Enable WSL2 (Ubuntu) and run one of the options below inside the **WSL2 Linux filesystem** (for example `~/alldayrec`, not `/mnt/c/`, so `chmod 600` on `tenants.json` succeeds; the WSL2 path below is not directly tested on a Windows machine):

- **Option A (`uvx` inside WSL2)**: install `ffmpeg` and `uv`, then follow **Linux option B** below:

  ```bash
  sudo apt update && sudo apt install -y ffmpeg
  curl -LsSf https://astral.sh/uv/install.sh | sh
  . "$HOME/.local/bin/env"
  ```

- **Option B (WSL2 + Docker Desktop)**:

  ```bash
  git clone https://github.com/suyiiyii/alldayrec ~/alldayrec && cd ~/alldayrec
  cp .env.example .env
  # Edit .env and fill in DASHSCOPE_API_KEY and LLM_API_KEY
  docker compose up -d
  docker compose logs -f
  ```

  The first start downloads ~70 MB of models; wait until the log shows `ready on` (press <kbd>Ctrl</kbd>+<kbd>C</kbd> to stop following logs) before checking health and opening the pairing link:

  ```bash
  curl -s http://127.0.0.1:8770/api/health
  ```

To pair your phone, open `http://<Windows LAN or Tailscale IP>:8770/connect?token=<token>` (or enter that address under **Enter it yourself** on `/connect`). If WSL2 is in NAT mode, forward port `8770` and allow it in Windows Firewall (see [Troubleshoot common problems](./how-to/troubleshooting.md)).

#### Linux

- **Option A (Docker Compose, recommended for long-running background service)**:

  ```bash
  git clone https://github.com/suyiiyii/alldayrec && cd alldayrec
  cp .env.example .env
  # Edit .env and fill in DASHSCOPE_API_KEY and LLM_API_KEY
  docker compose up -d
  docker compose logs -f
  ```

  The first start downloads ~70 MB of models and creates `data/tenants.json` (mode `600`); wait until the log shows `ready on` (press <kbd>Ctrl</kbd>+<kbd>C</kbd> to stop following logs) before checking health and opening the `/connect?token=<token>` pairing link printed once on first start (stays valid—do not share it):

  ```bash
  curl -s http://127.0.0.1:8770/api/health
  ```

  Inside Docker the server cannot list the host's network interfaces, so open `http://<host LAN or Tailscale IP>:8770/connect?token=<token>` (or enter that address under **Enter it yourself** on `/connect`).

- **Option B (`uvx`, without Docker)**:

  ```bash
  sudo apt update && sudo apt install -y ffmpeg   # Debian / Ubuntu
  curl -LsSf https://astral.sh/uv/install.sh | sh
  . "$HOME/.local/bin/env"
  mkdir -p ~/alldayrec && cd ~/alldayrec
  cat > .env <<'EOF'
  DASHSCOPE_API_KEY=<your Bailian key>
  LLM_API_KEY=<the same Bailian key>
  LLM_BASE_URL=https://dashscope.aliyuncs.com/compatible-mode/v1
  LLM_MODEL=qwen-plus
  HOST=0.0.0.0
  EOF
  chmod 600 .env
  uvx --env-file .env alldayrec
  ```

  In another terminal, verify `curl -s http://127.0.0.1:8770/api/health` returns `{"ok":true}`, then open the `/connect?token=<token>` link from the startup log.

### 4. Connect your phone and record your first conversation

1. Install the phone app (see [How to install and connect the phone app](./how-to/install-app.md)).
2. Open `/connect` in your computer's browser and confirm the QR code uses a LAN or Tailscale address reachable from your phone.
3. In the phone app, tap **Scan QR code** (on the first screen when signed out, or under **Me** › the account card when signed in) and scan the QR code on the page; you can also enter the server address and token manually on the same screen.
4. Say a few sentences into your phone, and shortly you will see your first conversation with speakers in the web UI.

### 5. Linux / Docker / advanced setup guides

For full configuration options, long-term operations or building from source, go straight to the guides:

- [How to run with uvx or pip](./how-to/run-uvx.md): no Docker, no clone of the code.
- [How to deploy with Docker](./how-to/deploy-docker.md): long-term on Linux or macOS.
- [How to run from source](./how-to/deploy-without-docker.md): change the code or build it yourself.
- [How to reach the server from a phone](./how-to/remote-access.md): LAN, Tailscale or public HTTPS.
- [How to install and connect the phone app](./how-to/install-app.md): iPhone and Android.
- [Your first transcript](./tutorial/first-run.md): a complete walkthrough with Docker.

## Limits to know before you start

- **When the computer is off or asleep**: the phone keeps recording, then uploads and transcribes once the computer is back, so no recording is lost.
- **Viewing your records away from home**: the phone or computer must reach the server; away from home, use a tool such as Tailscale or give the server a public HTTPS address.
- **The LAN uses plain `http://`**: it is not encrypted. On public Wi-Fi such as a company, school or café, prefer Tailscale or HTTPS.
- **Your data stays yours**: recordings and text are kept on this computer; only the speech recognition and LLM services you configure receive audio or text.

## Next steps

- [How to reach the server from a phone](./how-to/remote-access.md)
- [How to connect an AI agent over MCP](./how-to/connect-mcp.md): let your agent query every day's records.
- [How to publish with Cloudflare Tunnel](./how-to/cloudflare-tunnel.md): when you have no public server or domain.
