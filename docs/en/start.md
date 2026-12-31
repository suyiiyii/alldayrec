---
type: tutorial
description: "Start AllDayRec on Mac, Windows or Linux, verify your API key locally and connect your phone by comparing six digits, scanning a QR code or entering the details manually."
---

# Start here

Your phone records audio. Your computer stores the recordings, transcripts and summaries. Start with the [launcher](#launcher), [a local AI agent](#agent) or [the command line](#cli). Already have a server? [Connect your phone](#phone).

## Start the server on your computer

### Mac or Windows launcher {#launcher}

Look for a `launcher-v*` release on [GitHub Releases](https://github.com/suyiiyii/alldayrec/releases). Download the package for your computer and its matching `SHA256SUMS.txt`. The `apk-v*` releases are for Android. If there’s no desktop package yet, [run from source](#cli) below.

Builds without a commercial signing certificate may trigger a warning on first launch. Check the download source, replace `filename` with the download’s actual name and compare the entire SHA-256 value with the entry for that file. **Stop if you can’t verify the source, the checksum is missing or differs, or the system reports malware.**

- **Mac** In Terminal, run `shasum -a 256 "filename"`. Unpack the archive, move `AllDayRec.app` to Applications and open it. If Gatekeeper can’t verify the developer, follow [Apple’s instructions](https://support.apple.com/en-us/102445) under **System Settings → Privacy & Security → Open Anyway**.
- **Windows x64** In PowerShell, run `Get-FileHash "filename" -Algorithm SHA256`. Run the installer, or extract the entire portable ZIP and open `alldayrec_launcher.exe`. If [SmartScreen](https://learn.microsoft.com/windows/apps/package-and-deploy/publish-first-app) only warns that the app is unrecognized, choose **More info → Run anyway**.

Opening the launcher starts the server automatically. On first use, click **打开首次配置向导** (Open wizard) to [finish setup](#setup) in your default browser.

Closing the window leaves the server running. Reopen the launcher from the Mac menu bar or Windows system tray to enable **开机启动** (start at login) or click **复制给 AI Agent** to copy a redacted diagnostic summary. To stop the server, click **停止服务** or quit the launcher.

### Ask a local AI agent to install it {#agent}

Copy this prompt into an agent that can run commands on your computer. Enter the key yourself on the computer.

<div class="prompt-wrap">

```text
Install AllDayRec using https://suyiiyii.github.io/alldayrec/en/start (launcher, uvx alldayrec or source). I’ll enter the key locally in the wizard or alldayrec set-key. Check with alldayrec status or alldayrec diagnose. Show me /connect or alldayrec pair list so I can compare the six digits before approval. Keep credentials and setup links private.
```

</div>

### Command line (macOS, Windows or Linux) {#cli}

Install [uv](https://docs.astral.sh/uv/getting-started/installation/) and [FFmpeg](https://ffmpeg.org/download.html). Check that `uvx --version` and `ffmpeg -version` work in your terminal. On Mac with Homebrew, run `brew install uv ffmpeg`. On Windows, use PowerShell directly.

If the PyPI package includes the wizard, start it without any API keys set in the environment.

```bash
uvx alldayrec
```

**If the server reports missing keys or doesn’t recognize `status`**, use the current `main` branch. Install Git, Node.js 22 and pnpm, then build the web interface for the wizard. Start in a fresh directory and leave out `.env`.

```bash
git clone https://github.com/suyiiyii/alldayrec.git
cd alldayrec/web
pnpm install --frozen-lockfile
pnpm build
cd ../server
uv run --locked alldayrec
```

Keep the terminal open. On the same computer, open the full `http://127.0.0.1:8770/setup#…` link printed in the terminal. Include the session information after `#` and keep the link private. [Finish setup](#setup) in your browser.

## Finish setup {#setup}

1. Only this computer can access the wizard. Paste your [Alibaba Cloud Bailian](https://bailian.console.aliyun.com/) API key for the Beijing region and click **Verify key**. This step only queries the provider’s model list.
2. On a trusted network, click **Allow network access and connect**. The server saves the key and enables direct pairing. The first start downloads models. For a single account, the browser then opens the phone connection page (`/connect`) automatically.
3. The cloud services you configure receive audio for transcription and text for summaries. For other providers or existing deployments, see [Configuration](./reference/configuration.md). Existing settings may skip the wizard, in which case direct pairing defaults to off.

## Connect your phone {#phone}

[Install the phone app](./how-to/install-app.md) and open **Connect to a server**. **I don’t have a server yet** opens this guide. Use the same trusted Wi-Fi network or connect directly over Tailscale. LAN HTTP is unencrypted. Use Tailscale or HTTPS on public Wi-Fi.

1. Allow local network access. The app uses mDNS to find computers automatically. Under **Nearby servers**, tap your computer to request pairing.
2. **Compare the six digits within two minutes.** Only if both screens match, click **允许连接** (Allow connection) in the launcher or **Digits match, allow** on the computer’s `/connect` page. You don’t need to type the digits. Reject unexpected or mismatched requests. Tap the computer again if the request expires.

**No computer listed?** Older apps may lack this list. mDNS may be unavailable over Tailscale, in containers or on guest Wi-Fi.

- On `/connect`, choose a LAN or Tailscale address your phone can reach, then tap **Scan QR code** in the app.
- Under **Connect manually**, enter the full server URL and the token from that page.

Keep both the QR code and token private. For public or reverse-proxied servers, use HTTPS with QR or manual sign-in and leave direct pairing off.

Allow microphone access, start recording and say a few sentences. Check the web page once upload and transcription finish. If your computer sleeps or shuts down, your phone can keep recording and upload when the server returns.

**Did the computer’s IP address change?** If the old address stops responding and the app rediscovers the saved server ID, it verifies the server’s identity before switching addresses and resuming uploads. If discovery or verification fails, confirm the address on the computer and scan again.

## Check status and manage pairing

Use another terminal with the same user account, data directory and port as the server. The commands below assume `alldayrec` is installed. For `uvx`, prefix each command with `uvx` (for example, `uvx alldayrec status`). For a source checkout, prefix it with `uv run --locked` from the `server` directory.

| Command | What it does |
| --- | --- |
| `alldayrec status` | Shows the state and port (default `8770`). `setup` means the wizard is active. `running` means the server is ready. |
| `alldayrec diagnose` | Checks networking, free disk space, FFmpeg and key validation. |
| `alldayrec set-key` | Prompts for a Bailian key. Restart the server after saving. First-time setup still requires network approval in the wizard. |
| `alldayrec pair list` | Lists pending requests with their `request_id` and comparison digits. |
| `alldayrec pair approve <request_id>` | After comparing the six digits on your phone, replace `<request_id>` with the ID from the list to approve the connection. |
| `alldayrec pair reject <request_id>` | Rejects the specified request. |

For multiple accounts, add `--tenant <account_id>` to pairing commands. The six digits are only for comparison. Use the request ID for approval or rejection.

## More installation options

- [Use existing settings with uvx or pip](./how-to/run-uvx.md)
- [Deploy with Docker](./how-to/deploy-docker.md) · [Run from source](./how-to/deploy-without-docker.md)
- [Reach the server remotely](./how-to/remote-access.md) · [Troubleshoot connections](./how-to/troubleshooting.md)
- [Connect an AI agent over MCP](./how-to/connect-mcp.md)
