---
type: how-to
---

# 如何排查常见问题

先看日志：Docker 里运行 `docker compose logs -f`。网页的 **处理进度** 页（`/progress`）也会显示转写、摘要做到哪了和系统日志。

## 服务器启动就退出

- 日志写 `not set: ...`：`.env` 里缺这些变量。见[配置项](../reference/configuration.md)。
- 日志写 `ENGINE, DRAFT_ENGINE, ENGINE_FALLBACK must be one of ...`：这三项里有一个值写错了，日志里列出了可选的值。如果你写的值在[如何更换语音识别引擎](./change-asr-engine.md)里有、日志里却没有，说明本机的镜像比文档旧，先运行 `docker compose pull`。
- 日志写 `ffmpeg is not on PATH`：装上 ffmpeg（macOS：`brew install ffmpeg`；Debian、Ubuntu：`sudo apt install ffmpeg`）。Docker 镜像里已经有。
- 日志写 `ENGINE=local needs sherpa-onnx`：装带 `local` 的版本：`pip install 'alldayrec[local]'`，uvx 加 `--from 'alldayrec[local]'`，从源码运行时 `uv sync --extra local`。Docker 镜像里已经有。
- 日志写 `others can read it, and it holds every token: chmod 600`：对 `DATA_DIR` 里的 `tenants.json` 运行 `chmod 600`（Docker 里是 `chmod 600 data/tenants.json`）。
- 日志里说某个模型文件下载失败、`is missing` 或 `has another sha256`：删掉那个文件再重启，或者从日志里给出的同一个地址下载这个文件，放进 `MODELS_DIR`（Docker 里是 `data/models`）。自己用 `export_onnx.py` 导出的 ReDimNet2 文件和发布的文件逐字节不同，会被拒绝。

## 打开网页只看到 `token required`

这个浏览器还没登录。用 `http(s)://<你的服务器>/?token=<你的 token>` 打开一次，之后靠 cookie 保持登录。

## 摘要失败，或者「问 AI」报「服务器出错了，稍后再试」

- 百炼的 key 在控制台里限定了可用模型时，调对话模型会返回 403。换一把没有限定模型的 key。
- 用别的大模型服务时，它必须支持工具调用和 JSON 输出（`response_format` 为 `json_object`）。

## 有的对话没有摘要

说话不到 60 秒的对话不调大模型（进行中时点过「立即总结」的除外）：标题取第一句，没有摘要和待办（`server/alldayrec/summary.py` 里的 `MIN_SPEECH_S`）。

## 用 `ENGINE=local` 时第一条转写很慢

第一段音频到达时，服务器要先下载约 136 MB 的模型包，第一条转写要等一分钟左右。之后就不用再下载。

## 导入的录音最后一段一直没有转写

传完一批文件后要调用一次 `POST /api/chunks/end`，见[如何导入已有录音](./import-recordings.md)。调用之前，这一批的最后一段对话也可能还显示「进行中」。

## 手机扫码后连不上

- 二维码里的服务器地址是 **连接手机** 页「手机用哪个地址」里选中的那个。选的是 `127.0.0.1` 或者手机访问不到的地址时，换一个手机能访问的地址，或者在「自己填」里填，再扫。
- 地址是 `http://` 时，1.5.0 及更早的 APK 连不上，升级到 1.5.1 以上。见[如何让手机连上服务器](./remote-access.md)。

## 换了 Wi-Fi 或手机热点后，App 连不上原来的服务器

1. 在电脑上确认当前的局域网地址和端口。如果用的是 WSL 2 的 NAT 模式和端口转发，请使用 Windows 无线网卡的地址，并检查转发和防火墙规则是否仍适用于当前网络。
2. 让手机连到同一个可信网络，用浏览器打开 `http://<电脑地址>:8770/api/health`（端口按实际配置填写）。这个检查不用 token。超时时，先检查地址、端口和路由器是否允许设备互访。
3. 看到 `{"ok":true}` 后，在 App **我的** 里点最上面的账号卡，只改 **服务器地址**，填同一台服务器的新地址（如 `http://192.168.1.20:8770`，去掉 `/api/health`），保留原 token，点 **连接**。正在录音时，新设置在下次开始录音时生效。

## iPhone 上的 App 打不开了

用 Xcode 构建、用免费 Apple ID 装的 App 7 天后会失效，用 Xcode 重新安装一次。付费开发者账号没有这个限制。

## 用 nginx 反向代理时导入文件返回 413

nginx 默认只收 1 MB 以内的请求体，调大 `client_max_body_size`。

## 旧版 Safari 能播放录音吗

能。网页播放和收听的音频由服务器解码成 WAV 再给浏览器（`/api/audio`、`/api/listen`），因为 Safari 18.4 以前解码不了录音的 Ogg Opus 格式。

## LR 连不上，或者点不了「响一下」

- **新手机没有证书**。联网后通过 HTTPS 登录原账号，检查手机时间，再试一次。旧版 LR 和安克 D3200 无需证书，离线也能配对。
- **附近设备不能响铃**。在添加页，只有未绑定的 LR 可以免配对响 5 秒。已连到本机的设备请到「录音设备」页操作。
- **换手机却提示清空录音**。先取消，核对账号和服务器签发密钥。单独长按 10 秒不会清盘，换账号或换根密钥后确认重绑并通过验证才会清盘。
- **取证返回 HTTP 503**。管理员请检查存储权限，必要时从[同一份备份](./backup.md)恢复证书数据库和对应根密钥。不要生成新密钥来消除报错。

## 存储卡显示「未格式化」

录音设备读得到这张卡，但卡上没有它能用的 FAT32 或 exFAT 文件系统，也看不出有过（见下面「无法识别」），比如全新的空白卡，或者在电脑上格式化成了 ext4、NTFS 的卡。这时录音只走实时上传，手机不在旁边时录不下来。

在 App 的 **录音设备** 页点 **格式化存储卡**，确认后录音设备把卡格式化，约需几十秒，完成后开始往卡上录音：32 GB 及以下格式化成 FAT32，更大的格式化成 exFAT。卡上原有的内容会全部清空。录音设备只格式化这种卡；能正常读的卡，以及下面「无法识别」的卡，App 都不显示这个按钮。需要新固件。

## 存储卡显示「无法识别」

录音设备读得到这张卡，卡上也有分区或 FAT32、exFAT 的痕迹，但挂载不上。常见的两种：

- 在 Mac 的「磁盘工具」里抹掉整张卡时，默认用的是 GUID 分区表（GPT），录音设备不认 GPT。
- 卡上的文件系统坏了，比如录音时断电。

这种卡上可能还有录音或别的文件，所以录音设备不会格式化它，App 也不显示格式化按钮。请把卡取出来接到电脑上，先把要留的文件拷出来，再格式化：

- 用「主引导记录」（MBR）分区方案，或者不分区；
- 文件系统选 FAT32（32 GB 及以下）或 exFAT。

在那之前，录音只走实时上传。
