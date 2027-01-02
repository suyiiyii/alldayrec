---
type: how-to
---

# How to troubleshoot common problems

Start with the log: with Docker, run `docker compose logs -f`. The web page **处理进度** (Progress, `/progress`) also shows how far transcription and summaries have got, and the system log.

## The server exits right after it starts

- The log says `not set: ...`: these variables are missing from `.env`. See [Configuration](../reference/configuration.md).
- The log says `ENGINE, DRAFT_ENGINE, ENGINE_FALLBACK must be one of ...`: one of these three has a wrong value, and the log lists the allowed values. If your value is in [Change the ASR engine](./change-asr-engine.md) but not in the log, the image on your machine is older than the docs: run `docker compose pull` first.
- The log says `ffmpeg is not on PATH`: install ffmpeg (macOS: `brew install ffmpeg`; Debian, Ubuntu: `sudo apt install ffmpeg`). The Docker image has it.
- The log says `ENGINE=local needs sherpa-onnx`: install it with the `local` extra: `pip install 'alldayrec[local]'`, uvx with `--from 'alldayrec[local]'`, from source `uv sync --extra local`. The Docker image has it.
- The log says `others can read it, and it holds every token: chmod 600`: run `chmod 600` on the `tenants.json` in `DATA_DIR` (with Docker, `chmod 600 data/tenants.json`).
- The log says a model file failed to download, `is missing` or `has another sha256`: delete that file and restart, or download it from the same address the log gives and put it in `MODELS_DIR` (`data/models` with Docker). A ReDimNet2 file you export yourself with `export_onnx.py` differs byte for byte from the released one, and the server refuses it.

## The web page shows only `token required`

This browser isn't signed in yet. Open `http(s)://<your-server>/?token=<your token>` once; after that a cookie keeps you signed in.

## Summaries fail, or "ask AI" reports 「服务器出错了，稍后再试」 (Something went wrong on the server. Try again later)

- When a Bailian key is restricted to specific models in the console, calls to the chat models return 403. Use a key without a model restriction.
- Another LLM service must support tool calls and JSON output (`response_format` of `json_object`).

## Some conversations have no summary

A conversation with under 60 seconds of speech doesn't go to the LLM (unless 「立即总结」 (Summarize now) was tapped while it was going on): its title is its first sentence, and it has no summary or to-dos (`MIN_SPEECH_S` in `server/alldayrec/summary.py`).

## The first transcript is slow with `ENGINE=local`

When the first audio arrives, the server first downloads a model tarball of about 136 MB, so the first transcript takes about a minute. It doesn't download it again after that.

## The last part of imported recordings is never transcribed

After you upload a batch of files, call `POST /api/chunks/end` once. See [Import recordings you already have](./import-recordings.md). Until then, the batch's last conversation may also still show as 「进行中」 (in progress).

## The phone can't connect after scanning the QR code

- The server address in the QR code is the one picked under 「手机用哪个地址」 (Address for the phone) on the **连接手机** page. If it is `127.0.0.1` or another address the phone can't reach, pick one the phone can reach, or type it under 「自己填」 (Enter it yourself), then scan again.
- With an `http://` address, APKs 1.5.0 and older can't connect: upgrade to 1.5.1 or newer. See [Reach the server from a phone](./remote-access.md).

## The app loses its server after switching Wi-Fi networks or hotspots

1. Check the computer’s current LAN address and port. With WSL 2 in NAT mode and port forwarding set up, use the Windows Wi-Fi adapter’s address. Check that the forwarding and firewall rules still match the current network.
2. On the same trusted network, open `http://<computer-address>:8770/api/health` in the phone’s browser (adjust the port as needed). This check needs no token. If it times out, check the address, port and whether the network allows devices to reach each other.
3. Once you see `{"ok":true}`, open **Me** in the app and tap the account card at the top. Change only **Server URL** to the new address of the same server (e.g. `http://192.168.1.20:8770`, without `/api/health`), keep the token and tap **Connect**. If recording is in progress, the change takes effect the next time you start recording.

## The app on the iPhone no longer opens

An app you built with Xcode and installed with a free Apple ID stops working after 7 days. Install it again from Xcode. A paid developer account doesn't have this limit.

## Importing a file returns 413 behind an nginx reverse proxy

By default nginx accepts request bodies of up to 1 MB only. Raise `client_max_body_size`.

## Can older Safari play the recordings?

Yes. The server decodes the audio for playback and live listening on the web page to WAV before the browser gets it (`/api/audio`, `/api/listen`), because Safari before 18.4 can't decode the recordings' Ogg Opus format.

## My LR recorder won't connect or ring

- **No certificate on a new phone?** Sign in to the original account over HTTPS while online. Check the phone clock and retry. Older LR firmware and the Anker D3200 can pair offline without a certificate.
- **Can't ring a nearby recorder?** On the Add recorder page, only unbound LR recorders can ring for 5 seconds without pairing. For your connected recorder, use its controls on the Recorder page.
- **Unexpected erase prompt?** Cancel. Check the account and server signing key. Holding the button for 10 seconds alone does not erase audio. Confirming a different account or root key and completing authentication does.
- **HTTP 503 while getting a certificate?** Check storage access and restore the matching database and root keys from the [same backup](./backup.md). Do not generate a replacement key to clear this error.
- **Interrupted firmware update, unresponsive recorder, or missing from Bluetooth?** DIY open-source models (`LR-X1` / `LR-P3`) can be recovered over USB with a computer; for other LR models and Anker Soundcore Work, see [Recover a recorder over USB](./usb-recovery.md) for the model-by-model steps.

## The card says "Not formatted"

The recorder can reach the card, but it holds no FAT32 or exFAT file system the recorder can use, nor any sign of one (see "Not readable" below): a new blank card, say, or one formatted as ext4 or NTFS on a computer. Until it is formatted, recording goes to live upload only, so nothing is recorded while the phone is away.

On the app's **录音设备** (Recorder) page, tap **格式化存储卡** (Format card) and confirm. The recorder formats the card in tens of seconds, then records to it: FAT32 for cards up to 32 GB, exFAT for larger ones. Everything on the card is erased. The recorder formats only such a card; for a card that reads fine, or one shown as "Not readable" (below), the app shows no such button. This needs the new firmware.

## The card says "Not readable"

The recorder can reach the card, and the card shows a partition or traces of FAT32 or exFAT, but it does not mount. Two common causes:

- macOS Disk Utility erases a whole card with a GUID partition map (GPT) by default, and the recorder does not read GPT.
- The card's file system is damaged, for example by a power cut while recording.

Such a card may still hold recordings or other files, so the recorder never formats it and the app shows no format button. Take the card out and put it in a computer. Copy off anything you want to keep, then format it:

- with the Master Boot Record (MBR) scheme, or no partition at all;
- as FAT32 (cards up to 32 GB) or exFAT.

Until then, recording goes to live upload only.
