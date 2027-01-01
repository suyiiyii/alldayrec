---
type: how-to
description: "在 Linux 或 macOS 机器上用 Docker Compose 长期运行 AllDayRec：填 .env、启动、固定镜像版本、设时区，以及数据存在哪。"
---

# 如何用 Docker 部署

这篇讲在一台 Linux 或 macOS 机器上用 Docker Compose 长期运行 AllDayRec。第一次接触的话，先跟着[第一次跑起来](../tutorial/first-run.md)走一遍。

::: info 适用版本
`docker-compose.yml` 默认用镜像 `ghcr.io/suyiiyii/alldayrec:latest`，即最新的版本标签；`main` 标签跟着 main 分支。要用哪个版本见下面的[固定镜像版本](#固定镜像版本)。
:::

## 前提

- Docker（带 Compose），amd64 或 arm64。
- 选择云端转写时，需要一把[阿里云百炼](https://bailian.console.aliyun.com/)北京区的 API key，或者其他语音识别引擎的 key；在本机 CPU 上转写可选 `ENGINE=local`（见[如何更换语音识别引擎](./change-asr-engine.md)）。
- 一个 OpenAI 兼容的大模型接口；用百炼时同一把 key 就行。

## 步骤

1. 取得代码并复制配置模板：

   ```bash
   git clone https://github.com/suyiiyii/alldayrec && cd alldayrec
   cp .env.example .env
   ```

2. 编辑 `.env`。使用默认的云端转写时，填 `DASHSCOPE_API_KEY` 和 `LLM_API_KEY`。用 `.env.example` 里的大模型设置（百炼兼容模式、`qwen-plus`）时，两者填同一把 key。所有项见[配置项](../reference/configuration.md)。

   要在本机 CPU 上转写，按[本地转写配置](./change-asr-engine.md#不用任何语音识别-key-engine-local)设置 `ENGINE`、`DRAFT_ENGINE` 和 `ENGINE_FALLBACK`，并填好 `LLM_BASE_URL`、`LLM_API_KEY`、`LLM_MODEL`，供总结和问答使用。

   注释要单独占一行：Compose 会把 `VAR=   # 注释` 读成值 `# 注释`。

3. 生成 `data/tenants.json`，里面是你的 token：

   ```bash
   mkdir -p data && echo '[{"id": "main", "token": "'$(openssl rand -hex 16)'", "data": "/data/main", "recordings": "/data/main/recordings"}]' > data/tenants.json && chmod 600 data/tenants.json
   ```

4. 启动并看日志：

   ```bash
   docker compose up -d
   docker compose logs -f
   ```

   日志出现 `ready on 0.0.0.0:8770` 就可以用了。第一次启动会先下载模型文件（约 70 MB）。

5. 在浏览器里打开 `http://<服务器 IP>:8770/?token=<你的 token>`：在这台机器上用 `127.0.0.1`，在别的电脑上用这台机器的局域网或 Tailscale 地址。之后靠 cookie 保持登录。

`docker-compose.yml` 把 8770 端口发布在这台机器的所有网卡上，同一个局域网或 Tailscale 网络里的手机可以直接连，见[如何让手机连上服务器](./remote-access.md)。挡住别人的只有 `data/tenants.json` 里的 token，token 为空时服务不会启动。只想本机访问，把 `ports:` 下那一行改成 `"127.0.0.1:8770:8770"`；要从公网访问，在前面放一个带 TLS 的反向代理。

## 常见的调整

### key 调对话模型返回 403

如果这把百炼 key 在控制台里限定了可用模型，调对话模型（`qwen-plus`）会返回 403。换一把没有限定模型的 key，或者把 `LLM_*` 指向别的大模型服务。

### 时区

容器默认用 UTC。`.env.example` 里的 `TZ=Asia/Shanghai` 设置实例时区。部署后请保持这个值稳定。客户端同步[账号时区](../reference/configuration.md#账号时区与每日回顾)后，日期和每日回顾时间 `RECAP_AT` 按账号时区计算。

### 固定镜像版本

把 `docker-compose.yml` 里 `image:` 一行的标签换成下面任意一种，然后 `docker compose up -d`：

| 标签 | 是什么 |
|---|---|
| `latest` | 最新的版本标签（`v*`） |
| `0.1.0`、`0.1` | 某个版本，或某个小版本系列的最新版 |
| `main` | main 分支最新一次构建 |
| `sha-<7 位提交号>` | main 上的某一次提交，比如 `sha-1971bca` |

这些标签由 `.github/workflows/docker.yml` 发布。

### 在本机构建镜像

把 `docker-compose.yml` 里 `# build: .` 那一行取消注释，然后：

```bash
docker compose up -d --build
```

## 进阶能力（按需开启）

- **按小时归档与混合存储**。支持 `STORAGE=dir` + `COLD_DIR`（机械盘 / NAS 挂载目录，需先在目录内创建 `.alldayrec-cold` 标记文件）或 `STORAGE=s3`（默认 OpenDAL，保留 `STORE_IMPL=legacy` 回退），可用 `LOCAL_KEEP_MIN`（默认 `10` 分钟）控制搬运前本地保留时长。旧的 `SEAL_MODE`、`CONV_SLICE_S` 和 `CONV_OPUS_BITRATE` 不再用于新录音，可以从环境中移除。保留历史对象及其索引。
- **独立推理节点**：在另一台有空闲 CPU/GPU 的机器上运行 `alldayrec --infer`，在 `.env` 填入 `INFER_URL` 与 `INFER_TOKEN`（可选 `INFER_CIRCUIT_BREAKER=1` 开启非阻塞熔断），主服务器即可卸载 ReDimNet2、YAMNet 与 pyannote 推理。
- **L1 + S1 + L2 分层记忆与门控**：在 `tenants.json` 为租户开启 `"curator": true`、`"episodes": true`、`"persona_v2": true` 或 `"todo_gate": "on"`（单租户也可在 `.env` 设 `CURATOR_ENABLED=1` / `EPISODES_ENABLED=1`），详见[配置项](../reference/configuration.md)。

## 数据在哪

所有数据都在 `./data`：`tenants.json`、模型文件（`data/models`），以及每个人的数据库和原始录音（快速开始里是 `data/main`）。完整的目录结构见[数据目录](../reference/data.md)，备份见[如何备份与恢复](./backup.md)。

没有公网服务器或域名时，可按 [Cloudflare Tunnel](./cloudflare-tunnel.md) 获取公网 HTTPS 地址，再连接手机或云端 Agent。
