---
type: how-to
---

# 如何备份与恢复

需要备份的东西都在一个目录里：Docker 部署是 `./data`，不用 Docker 时是 `DATA_DIR` 里的 `tenants.json` 加上每个租户的 `data` 和 `recordings` 目录（第一次启动生成的租户 `main` 也在 `DATA_DIR` 里）。里面有什么见[数据目录](../reference/data.md)。

使用 LR 证书时，停服后把 `DATA_DIR/recorder_ownership.db`、旁边的 `recorder_ownership.db.roots` 目录和各租户的 `live.db` 一起备份。设置了 `RECORDER_OWNERSHIP_DB` 时使用指定路径和对应的 `.roots` 目录。备份含私钥，请妥善保管。恢复时在 POSIX 系统上为密钥目录设 `0700`、密钥文件设 `0600`。已固定的私钥丢失或不匹配会导致停止签发。

模型文件（`data/models`）可以不备份，缺了服务器启动时会重新下载。

## 停机备份（最简单）

```bash
docker compose stop
tar czf alldayrec-backup-$(date +%Y%m%d).tar.gz data
docker compose start
```

## 不停机备份数据库

录音文件只会追加，可以直接复制；数据库 `live.db` 在运行中会被写，要用 SQLite 的备份接口复制。下面的命令在容器里把快速开始的租户 `main` 的数据库复制成 `data/main/live-backup.db`：

```bash
docker compose exec alldayrec python -c "import sqlite3; sqlite3.connect('/data/main/live.db').backup(sqlite3.connect('/data/main/live-backup.db'))"
```

每个租户都要做一遍，路径换成它在 `tenants.json` 里的 `data` 目录。

## 恢复

1. 停掉服务器：

   ```bash
   docker compose stop
   ```

2. 把备份的 `data` 目录（或其中某个租户的 `live.db`）放回原处。只放回整个库文件（停机打包的，或上面用 SQLite 备份接口复制的）；不要用 SQL dump（`.dump`、`iterdump()`）或 `INSERT … SELECT` 重建数据库：逐段声纹（`seg_emb`）和声纹学过的句子（`enrolled`）都按句子的 `rowid` 记，重建会重新编号，它们就对不上自己的句子了。
3. 启动：

   ```bash
   docker compose start
   ```
