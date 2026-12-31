---
type: tutorial
description: "在 Mac、Windows 或 Linux 上启动 AllDayRec，用本机向导验证密钥，再用 6 位码、扫码或手填地址连接手机。"
---

# 新手入门

手机负责录音，电脑负责保存录音、整理转写和摘要。可以用[启动器](#launcher)、[本机 AI Agent](#agent) 或[命令行](#cli)安装服务端。已有服务器？直接[连接手机](#phone)。

## 在电脑上启动服务

### Mac 或 Windows 启动器 {#launcher}

在 [GitHub Releases](https://github.com/suyiiyii/alldayrec/releases) 找 `launcher-v*` 下适合本机的安装包和同版 `SHA256SUMS.txt`。`apk-v*` 是安卓手机包。如果还没有桌面包，请用下方的[命令行步骤](#cli)运行源码。

没有商业签名的版本首次打开时，系统可能会提示无法验证开发者。先确认下载来源，把下面命令中的文件名换成实际下载的文件名，核对完整的 SHA-256。**来源不明、缺少校验值、结果不符或系统报告恶意软件时，请停止安装。**

- **Mac** 在终端执行 `shasum -a 256 "文件名"`。核对通过后，解压后把 `AllDayRec.app` 移到「应用程序」并打开。若 Gatekeeper 提示开发者无法验证，按 [Apple 说明](https://support.apple.com/zh-cn/102445)在「系统设置 → 隐私与安全性」点「仍要打开」。
- **Windows x64** 在 PowerShell 执行 `Get-FileHash "文件名" -Algorithm SHA256`。核对通过后，运行安装程序，或完整解压便携 ZIP 后打开 `alldayrec_launcher.exe`。若 [SmartScreen](https://learn.microsoft.com/windows/apps/package-and-deploy/publish-first-app) 仅提示应用未被识别，可点「更多信息 → 仍要运行」。

打开启动器后，服务会自动启动。首次使用时点 **打开首次配置向导**，在默认浏览器中[完成配置](#setup)。

关掉窗口后，服务继续运行。可从 Mac 菜单栏或 Windows 系统托盘再打开窗口，开启 **开机启动**，或点 **复制给 AI Agent** 获取脱敏诊断摘要。要停止服务，点 **停止服务** 或退出启动器。

### 交给本机 AI Agent 安装 {#agent}

把下面这段话复制给能在本机执行命令的 Agent。密钥由你在电脑上输入。

<div class="prompt-wrap">

```text
按 https://alldayrec.suyiiyii.top/start 在本机装 AllDayRec（启动器、uvx alldayrec 或源码）。我在向导或 alldayrec set-key 输入密钥。用 alldayrec status 检查，异常时用 alldayrec diagnose。通过 /connect 或 alldayrec pair list 让我核对 6 位码再批准。不要泄露密钥、Token 或向导链接。
```

</div>

### 命令行（macOS、Windows、Linux） {#cli}

安装 [uv](https://docs.astral.sh/uv/getting-started/installation/) 和 [FFmpeg](https://ffmpeg.org/download.html)，确认终端能运行 `uvx --version` 和 `ffmpeg -version`。Mac 用 Homebrew 可执行 `brew install uv ffmpeg`。Windows 可直接用 PowerShell。

如果 PyPI 版本已包含向导，在没有预设密钥的环境中运行以下命令。

```bash
uvx alldayrec
```

**如果提示缺少密钥或不认识 `status`**，请用当前 `main`。先装 Git、Node.js 22 和 pnpm，再构建向导所需的网页。从新目录开始，无需创建 `.env`。

```bash
git clone https://github.com/suyiiyii/alldayrec.git
cd alldayrec/web
pnpm install --frozen-lockfile
pnpm build
cd ../server
uv run --locked alldayrec
```

保持终端开启。在这台电脑的浏览器中打开终端打印的完整 `http://127.0.0.1:8770/setup#…` 链接。保留 `#` 后面的会话信息，不要分享链接。接下来在浏览器中[完成配置](#setup)。

## 完成首次配置 {#setup}

1. 向导最初只允许本机访问。粘贴[阿里云百炼](https://bailian.console.aliyun.com/)北京区 API Key，点 **验证密钥**。这一步只向百炼查询可用模型。
2. 在可信网络上点 **允许局域网访问并连接手机**。服务会保存密钥并开启直连配对。首次启动需要下载模型，单账号配置完成后，浏览器会自动进入 **连接手机**（`/connect`）。
3. 密钥用于转写和摘要，配置的云服务会收到相应音频或文字。使用其他服务商或已有环境配置时，见[配置项](./reference/configuration.md)。已有配置可能跳过向导，直连配对默认关闭。

## 连接手机 {#phone}

[安装手机 App](./how-to/install-app.md)，打开 **连接服务器**。**我还没有服务器** 会打开本指南。让电脑和手机连上同一个可信 Wi-Fi，或用 Tailscale 直连。局域网 HTTP 不加密，公共 Wi-Fi 下请用 Tailscale 或 HTTPS。

1. 允许本地网络访问，App 会通过 mDNS 自动查找电脑。在 **附近的服务器** 中点自己的电脑，发起配对。
2. **两分钟内核对 6 位码**。手机和电脑显示的数字完全一致时，在启动器点 **允许连接**，或在电脑的 `/connect` 页点 **数字一致，允许**。无需输入数字。陌生请求或数字不符就拒绝，超时后重新点电脑。

**没找到电脑？** 旧版 App 可能没有附近列表。使用 Tailscale 跨网段连接，或使用容器、访客网络时，也可能收不到 mDNS 广播。

- 在电脑的 **连接手机** 页选手机可达的局域网或 Tailscale 地址，再用 App 的 **扫码连接** 扫二维码。
- 也可以在 App 的 **手动连接** 下填服务器完整地址和电脑连接页上的 Token。

二维码和 Token 都能登录账号，请勿分享。公网或反向代理请用 HTTPS 扫码或手填，保持直连配对关闭。

连接后允许麦克风访问，开始录音并说几句话，等上传和转写完成后在网页查看。电脑睡眠或关机时，手机可继续录音，等电脑恢复后再补传。

**电脑换了 IP？** 如果 App 保存了服务器标识，且能重新发现它，旧地址失联时 App 会先验证新地址确实属于原服务器，再切换地址并继续上传。找不到或验证失败时，请在电脑上确认地址后重新扫码。

## 查看状态和处理配对

在另一个终端里使用与服务相同的系统账号、数据目录和端口。下表假设你已安装 `alldayrec` 命令。用 `uvx` 时在命令前加 `uvx`（如 `uvx alldayrec status`），从源码运行时在 `server` 目录加 `uv run --locked`。

| 命令 | 用途 |
| --- | --- |
| `alldayrec status` | 查看状态和端口。默认端口为 `8770`，`setup` 表示仍在向导，`running` 表示服务已就绪。 |
| `alldayrec diagnose` | 检查网络、剩余磁盘、FFmpeg 和密钥验证结果。 |
| `alldayrec set-key` | 按提示输入百炼密钥，保存后重启服务。首次仍需在向导中确认网络访问。 |
| `alldayrec pair list` | 查看待批准请求的 `request_id` 和核对码。 |
| `alldayrec pair approve <request_id>` | 核对手机上的 6 位码后，用列表里的请求 ID 替换 `<request_id>` 批准连接。 |
| `alldayrec pair reject <request_id>` | 用请求 ID 拒绝连接。 |

多账号配对时加 `--tenant <账号ID>`。不要把 6 位码当作请求 ID。

## 更多安装方式

- [用 uvx 或 pip 读取已有配置](./how-to/run-uvx.md)
- [用 Docker 长期运行](./how-to/deploy-docker.md) · [从源码运行](./how-to/deploy-without-docker.md)
- [让手机远程访问服务器](./how-to/remote-access.md) · [排查连接问题](./how-to/troubleshooting.md)
- [把 AI 助手接入 MCP](./how-to/connect-mcp.md)
