---
type: tutorial
description: "新手入门：交给 AI Agent 代装，或按 macOS / Windows / Linux 步骤跑起 AllDayRec，填入 API Key，扫码连接手机，录下第一段对话（Mac / Windows 图形启动器即将推出）。"
---

# 新手入门

AllDayRec（全天录）把你每天说的话录下来，转成带说话人的文字、摘要和待办，存在你自己的电脑里。按下面的方式选一条适合你的路即可。

## 选一条适合你的路

### 1. Mac / Windows 图形启动器（即将推出）

Mac / Windows 桌面图形启动器**即将随桌面安装包提供**（当前阶段请先使用下方「交给 AI Agent 代装」或「按系统安装」的步骤）。

图形启动器发布后，将常驻系统托盘负责开关服务与检查更新，你可以在自己的浏览器里查看记录（录音和文字仍保存在这台电脑上）。

### 2. 交给 AI Agent 代装

如果你已经在用 Claude Code、Codex、Cursor 这类本机 AI Agent，把下面这段话直接复制给它。它会读取本页，按你当前系统的步骤安装、写入本机配置并检查服务状态。

**中文提示词**

<div class="prompt-wrap">

```text
帮我在这台电脑上安装 AllDayRec 服务端。先读 https://alldayrec.suyiiyii.top/start ，按里面适合本机系统（macOS / Windows / Linux）的步骤安装。需要 API key 时问我要，帮我写入本机 .env（权限 600）；不要把我的 API key 或 token 回显出来、转发给他人或提交到任何仓库。启动后用 /api/health 确认服务正常，再帮我打开手机配对页（/connect）让我扫码连接。
```

</div>

**English prompt**

<div class="prompt-wrap">

```text
Install the AllDayRec server on this computer for me. First read https://suyiiyii.github.io/alldayrec/en/start and follow the steps for this operating system (macOS, Windows, or Linux). Ask me for an API key when needed and write it into the local .env (mode 600); never echo, print, forward, or commit my API key or tenant token. After starting the server, verify /api/health returns {"ok":true} and open the phone pairing page (/connect) so I can scan the QR code.
```

</div>

**关于 API Key**：可以把 API Key 交给本机运行的 AI Agent 代为配置，但 Agent 不得将其回显、转发到外部聊天或提交到仓库。默认使用[阿里云百炼](https://bailian.console.aliyun.com/)北京区的 key（语音识别和大模型共用这一把），也支持其他兼容的语音识别与大模型服务（见[配置项](./reference/configuration.md)）。

备注：桌面图形启动器发布后，macOS / Windows 将统一安装图形启动器（AI Agent 也会直接安装启动器），Linux 继续运行后台服务。

### 3. 按系统安装（今天可直接执行）

下面按操作系统给出当前版本可直接运行的极简步骤，手动操作或交给 AI Agent 都可以照做。

#### macOS

1. 安装 `uv` 和 `ffmpeg`（已安装可跳过）：

   ```bash
   brew install uv ffmpeg
   ```

2. 创建工作目录并写入 `.env`（把 `<你的百炼 key>` 换成真实 key；`HOST=0.0.0.0` 允许同一局域网或 Tailscale 下的手机连上）：

   ```bash
   mkdir -p ~/alldayrec && cd ~/alldayrec
   cat > .env <<'EOF'
   DASHSCOPE_API_KEY=<你的百炼 key>
   LLM_API_KEY=<同一把百炼 key>
   LLM_BASE_URL=https://dashscope.aliyuncs.com/compatible-mode/v1
   LLM_MODEL=qwen-plus
   HOST=0.0.0.0
   EOF
   chmod 600 .env
   ```

3. 启动服务端（首次会自动下载约 70 MB 模型、生成权限为 `600` 的 `tenants.json`，并在日志里打印 `/connect?token=<token>` 链接，只在首次启动时打印一次，链接本身可重复打开，请勿发给他人）：

   ```bash
   uvx --env-file .env alldayrec
   ```

4. 在另一个终端确认健康检查返回 `{"ok":true}`：

   ```bash
   curl -s http://127.0.0.1:8770/api/health
   ```

5. 在浏览器打开启动日志里的 `http://127.0.0.1:8770/connect?token=<token>`，在页面上选择电脑的局域网或 Tailscale 地址，再用手机扫码连接。想用容器长期运行也可以改用 Docker Compose（见下方 Linux 方式 A）。

#### Windows（当前需通过 WSL2）

当前服务端依赖 POSIX 文件锁，暂不能直接在原生 Windows Python 中运行；请先启用 WSL2（Ubuntu），在 **WSL2 的 Linux 文件系统**（例如 `~/alldayrec`，不要放在 `/mnt/c/` 下，以免 `tenants.json` 的 `chmod 600` 校验失败）中任选一种方式（以下 WSL2 路径未在 Windows 实机逐条实测）：

- **方式 A（WSL2 内用 `uvx`）**：先装 `ffmpeg` 和 `uv`，其余步骤与下方 **Linux 方式 B** 相同：

  ```bash
  sudo apt update && sudo apt install -y ffmpeg
  curl -LsSf https://astral.sh/uv/install.sh | sh
  . "$HOME/.local/bin/env"
  ```

- **方式 B（WSL2 + Docker Desktop）**：

  ```bash
  git clone https://github.com/suyiiyii/alldayrec ~/alldayrec && cd ~/alldayrec
  cp .env.example .env
  # 编辑 .env，填入 DASHSCOPE_API_KEY 与 LLM_API_KEY
  docker compose up -d
  docker compose logs -f
  ```

  首次启动会自动下载约 70 MB 模型，等日志出现 `ready on`（按 <kbd>Ctrl</kbd>+<kbd>C</kbd> 退出日志跟踪）后再检查健康状态与配对链接：

  ```bash
  curl -s http://127.0.0.1:8770/api/health
  ```

手机连接时，用 Windows 电脑的局域网或 Tailscale 地址打开 `http://<电脑地址>:8770/connect?token=<token>`（或在 `/connect` 页的「自己填」里输入该地址）；若 WSL2 处于 NAT 模式，需配置端口转发并放行 Windows 防火墙的 `8770` 端口（见[常见问题排查](./how-to/troubleshooting.md)）。

#### Linux

- **方式 A（Docker Compose，推荐长期后台运行）**：

  ```bash
  git clone https://github.com/suyiiyii/alldayrec && cd alldayrec
  cp .env.example .env
  # 编辑 .env，填入 DASHSCOPE_API_KEY 与 LLM_API_KEY
  docker compose up -d
  docker compose logs -f
  ```

  首次启动会自动下载约 70 MB 模型并生成 `data/tenants.json`（权限 `600`），等日志出现 `ready on`（按 <kbd>Ctrl</kbd>+<kbd>C</kbd> 退出日志跟踪）后再检查健康状态与日志中打印的 `/connect?token=<token>` 配对链接（只在首次启动时打印一次，链接本身可重复打开，请勿发给他人）：

  ```bash
  curl -s http://127.0.0.1:8770/api/health
  ```

  Docker 容器内无法列出宿主机网卡地址，请用宿主机局域网或 Tailscale 地址打开 `http://<宿主机地址>:8770/connect?token=<token>`（或在 `/connect` 页的「自己填」里手动输入）。

- **方式 B（`uvx`，不用 Docker）**：

  ```bash
  sudo apt update && sudo apt install -y ffmpeg   # Debian / Ubuntu
  curl -LsSf https://astral.sh/uv/install.sh | sh
  . "$HOME/.local/bin/env"
  mkdir -p ~/alldayrec && cd ~/alldayrec
  cat > .env <<'EOF'
  DASHSCOPE_API_KEY=<你的百炼 key>
  LLM_API_KEY=<同一把百炼 key>
  LLM_BASE_URL=https://dashscope.aliyuncs.com/compatible-mode/v1
  LLM_MODEL=qwen-plus
  HOST=0.0.0.0
  EOF
  chmod 600 .env
  uvx --env-file .env alldayrec
  ```

  在另一个终端执行 `curl -s http://127.0.0.1:8770/api/health` 确认返回 `{"ok":true}`，再打开日志中的 `/connect?token=<token>`。

### 4. 连接手机并录下第一段对话

1. 安装手机 App（见[如何安装并连接手机 App](./how-to/install-app.md)）。
2. 在电脑浏览器打开 `/connect` 页面，确认二维码里是手机能访问到的局域网或 Tailscale 地址。
3. 在手机 App 里点 **扫码连接**（未登录时在首页；已登录时在 **我的** › 顶部账号卡），扫描网页上的二维码；也可在同一页手动填写服务器地址和 Token。
4. 对着手机说几句话，稍等片刻就能在网页里看到第一段带说话人的对话。

### 5. Linux / Docker / 进阶部署文档

想看完整参数、长期运维或从源码构建，直接看这些详细文档：

- [用 uvx 或 pip 运行](./how-to/run-uvx.md)：不用 Docker，不克隆代码。
- [用 Docker 部署](./how-to/deploy-docker.md)：长期在 Linux 或 macOS 上运行。
- [从源码运行](./how-to/deploy-without-docker.md)：改代码或自行构建。
- [如何让手机连上服务器](./how-to/remote-access.md)：局域网、Tailscale 或公网 HTTPS。
- [如何安装并连接手机 App](./how-to/install-app.md)：iPhone 和安卓。
- [第一次跑起来](./tutorial/first-run.md)：用 Docker 走一遍完整流程。

## 开始之前要知道的限制

- **电脑关机或睡眠时**：手机照常录音，等电脑恢复后再补传和转写，录音不会丢。
- **出门在外看记录**：手机或电脑要在同一个能访问服务器的网络里；在外面看记录需要装 Tailscale 这类工具，或者给服务器配 HTTPS 公网地址。
- **局域网默认走 `http://`**：不加密。在公司、学校、咖啡馆等公共 Wi-Fi 下，建议用 Tailscale 或 HTTPS。
- **数据在你自己手里**：录音和文字保存在这台电脑上；只有你配置的语音识别和大模型服务会收到音频或文字。

## 下一步

- [如何让手机连上服务器](./how-to/remote-access.md)
- [如何把 AI 助手接入 MCP](./how-to/connect-mcp.md)：让你的 AI Agent 查询每天的记录。
- [如何用 Cloudflare Tunnel 提供公网地址](./how-to/cloudflare-tunnel.md)：没有公网服务器或域名时。
