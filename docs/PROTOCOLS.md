# 两端共用协议规格（PROTOCOLS）

> 本文是 AllDayRec 服务端、手机 App、Web 前端、桌面启动器与自制录音硬件固件之间的权威协议规格，覆盖两类「App 冻结后无法单边变更」的共享接口：
> 1. **本地发现、身份验真与局域网/Tailscale 直连配对**（对应电脑版服务端与手机自动发现连接）；
> 2. **长期冻结 App 预留扩展机制**（`/api/client-config` 动态入口与更新提示、WebView JS Bridge、BLE 命名放宽、未知设备状态透传与自制 LR 板通用命令通道）。
>
> 通用安全红线见 [SECURITY.md](SECURITY.md)，工程品味见 [DESIGN.md](DESIGN.md)，模块边界见 [ARCHITECTURE.md](ARCHITECTURE.md)。本文以仓库 `main` 现行代码为基线编写，不改动既有已发布接口的语义；其中 §1.2 与 §1.3 的 3 条未认证局域网直连配对端点属于拟新增的 `docs/SECURITY.md` §2.1 受限公开端点例外，服务端实施时须同步更新 `docs/SECURITY.md`、`server/test_routes_snapshot.py` 与 `server/test_isolation.py`。

## 0. 演进与兼容性总则

手机商店版发版后可能长期冻结，因此本文定义的所有接口必须满足双向兼容：

1. **缺失即默认**：服务端省略任何新增字段或返回 `null` 时，App 按各节内置默认值处理，表现与连接旧版服务端完全一致。
2. **未知即忽略**：出现不认识的顶层字段、子字段、图标名或未知版本扩展时，客户端静默忽略，不得崩溃或连带丢弃已有合法字段（例如 `slice`、`web_views`、`client_perf`）。
3. **单条隔离降级**：列表项（如 `me_entries`、`settings_entries`）中若某一条缺少必填字段或未通过安全校验（如跨源路径），仅丢弃该条，不影响其余合法条目。
4. **类型防御**：若服务端返回的新增字段类型不符预期，客户端仅忽略该字段，不阻塞整体响应解析。
5. **切换账号/服务器清态**：退出登录、切换账号或更换服务器地址时，必须清除来自原服务器的动态入口缓存、更新提示、已保存 `server_id`、配对临时态及设备命令去重记录。

---

## 1. 本地发现、身份验真与局域网/Tailscale 直连配对

### 1.1 mDNS / Bonjour 自动发现

服务端在允许局域网访问且本机支持 mDNS 时广播服务；若可选依赖缺失或运行在受限环境（如容器 bridge 网络、无 mDNS 守护进程），服务端优雅降级且不阻断启动。

- **服务类型**：`_alldayrec._tcp`（DNS-SD 域 `_alldayrec._tcp.local.`）
- **端口**：服务端实际监听端口（默认 `8770`）
- **TXT 记录精确字段**（UTF-8 `key=value`，严禁包含 token、邮箱、用户名或任何个人隐私信息）：

| Key | 必填 | 格式与约束 | 说明 |
|---|---|---|---|
| `v` | 是 | 十进制正整数字符串，当前为 `"1"` | 发现与配对协议主版本；遇到不认识的大版本时客户端保留扫码/手动连接 |
| `server_id` | 是 | 16–64 位 ASCII `[A-Za-z0-9_-]`，推荐 128-bit 加密随机小写 hex（32 字符） | 服务端首次启动生成并持久化于数据目录；重启、换 IP、换端口均不变 |
| `name` | 是 | UTF-8 展示名（建议 ≤ 48 字节，不含敏感信息） | 展示给用户区分电脑/服务端的友好名称（默认主机名或用户配置名） |

- **客户端解析规则**：
  - 忽略不认识的 TXT 键；缺少合法 `server_id` 或 `v` 时忽略该发现条目。
  - **只发现地址与服务端标识，绝不自动登录**。
- **平台权限声明约定**：
  - **iOS（`app/ios/Runner/Info.plist`）**：
    - `NSBonjourServices` 数组必须包含 `_alldayrec._tcp`。
    - `NSLocalNetworkUsageDescription` 文案须同时涵盖「发现并连接局域网内的 AllDayRec 服务端」与「连接录音豆临时热点取回录音」。
  - **Android**：适配本地网络与 `NsdManager` 局域网发现所需权限（含 Android 17 / `targetSdk 37` 本地网络权限）。

### 1.2 服务端身份证明（换 IP 后自动找回）

当手机已保存 `(server_url, token, server_id)`，且原地址不可达时，手机可通过 mDNS 发现同一 `server_id` 对应的新 `host:port`。`server_id` 可在首次配对或每次调用 `GET /api/client-config`（见 §2.1）时自动习得并持久化。

> **安全红线**：身份验真通过之前，手机**绝不得**向候选新地址发送明文 `token`、Cookie、录音音频或任何业务请求。

#### 端点：`POST /api/pair/verify`

- **认证**：拟新增的 `docs/SECURITY.md` §2.1 受限公开端点例外（不要求 Bearer / Cookie），按来源 IP 限流（建议每分钟 ≤ 20 次），仅允许直连私网 / Tailscale / 回环来源且无代理转发头（同 §1.3 访问限制；服务端落地时须同步覆盖 `server/test_routes_snapshot.py` 与 `server/test_isolation.py`）。
- **请求体（`application/json`）**：

```json
{
  "server_id": "<expected-server-id>",
  "nonce": "<client-random-32-to-128-ascii>",
  "key_id": "<optional-16-hex-hmac-prefix>"
}
```

| 字段 | 必填 | 约束与算法 |
|---|---|---|
| `server_id` | 否 | 若传入且与本服务端持久 `server_id` 不一致，直接返回 `404` |
| `nonce` | 是 | 客户端每次生成的加密随机串（`[A-Za-z0-9_-]{32,128}`，至少 128-bit 熵） |
| `key_id` | 条件必填 | 多租户服务端必填、单租户推荐始终携带。计算方式：`hex(HMAC-SHA256(key=utf8(token), msg=utf8("alldayrec-key-v1\n" + server_id)))[:16]`（小写 hex 前 16 字符，单向不可逆，绝不暴露明文 `token`） |

- **服务端校验逻辑**：
  1. 校验来源网络与代理头、IP 限流、`nonce` 格式及可选 `server_id`。
  2. 定位租户：
     - 若提供 `key_id`：遍历全部**非空 token** 的租户，用 `hmac.compare_digest` 恒定时间比对 `key_id`；未命中返回 `403`。
     - 若未提供 `key_id`：仅当存在唯一非空 token 租户时取该租户；多租户时返回 `400`（提示需要 `key_id`）；无非空 token（如回环无认证模式）返回 `403`。
  3. 计算证明值：
     ```text
     proof = lowercase_hex(HMAC-SHA256(
       key = utf8(tenant.token),
       msg = utf8("alldayrec-verify-v1\n" + server_id + "\n" + nonce)
     ))
     ```
- **成功响应（`200 OK`，响应头带 `Cache-Control: no-store`）**：

```json
{
  "v": 1,
  "server_id": "<server-id>",
  "name": "My Mac",
  "nonce": "<echoed-nonce>",
  "proof": "<64-char-lowercase-hex-hmac-sha256>"
}
```

- **客户端校验逻辑**：
  1. 校验返回 `server_id == saved.server_id` 且 `nonce == sent_nonce`。
  2. 用本地保存的 `token` 按相同公式计算 `expected_proof`，与 `response.proof` 做恒定时间比较。
  3. **仅当完全一致时**，才更新已保存的服务器基地址并恢复发送 `Authorization: Bearer` 与待上传录音队列；任何不匹配或超时均保持原地址不变，队列留在手机本地不丢失。

### 1.3 局域网 / Tailscale 直连配对协议

#### 安全接入前提（默认保守）

1. **公网默认关闭（受限公开端点例外）**：`POST /api/pair/request`、`GET /api/pair/status/{request_id}` 与 §1.2 的 `POST /api/pair/verify` 属于拟新增的 `docs/SECURITY.md` §2.1 公开端点例外（须在服务端实现时同步更新 `docs/SECURITY.md`、路由快照与隔离测试）。直连配对功能仅在明确开启（例如桌面启动器/向导开启局域网访问或配置开关启用）时生效；公网托管/反代部署默认关闭，所有公开配对端点返回 `403`。
2. **仅接受直连私网 / Tailscale / 回环来源**：按真实 TCP 对端地址（`request.client.host`，IPv4-mapped IPv6 先解包为 IPv4）判定。其中 IPv4 私网与 Tailscale 段沿用 `server/alldayrec/addresses.py` 现有常量，其余链路本地、IPv6 与 IPv4-mapped IPv6 判定为本次**新增规则**（当前 `addresses.py` 仅处理 IPv4 `LAN`/`TAILSCALE` 且过滤链路本地，服务端实现时须在 `addresses.py` 或配对网络校验模块中同步扩展）：
   - RFC 1918 私网 IPv4（沿用 `addresses.LAN`）；
   - RFC 6598 Tailscale CGNAT IPv4（沿用 `addresses.TAILSCALE`，`100.64/10`）与新增 Tailscale IPv6 ULA（`fd7a:115c:a1e0::/48`）；
   - 新增 RFC 3927 IPv4 链路本地、IPv6 链路本地（`fe80::/10`）及 IPv6 ULA（`fc00::/7`）；
   - 本机回环（`127.0.0.1`、`::1`）。
   - 其他公网地址一律返回 `403`。
3. **默认拒绝代理请求**：只要请求携带任意代理转发头（`X-Forwarded-For`、`Forwarded`、`X-Real-IP`、`CF-Connecting-IP`、`True-Client-IP`、`Via`），或 `addresses.proxied(...)` 判定经过反代，一律返回 `403`。

#### 状态机、超时与限流

- **状态流转**：`pending` → `approved` → `consumed`；或 `pending` → `rejected` / `expired`。
- **有效期**：默认 **120 秒（2 分钟）**，超时自动失效，服务端停止允许批准，轮询返回 `expired`。
- **核对数字（只核对、不输入）**：服务端为每条请求生成加密随机 **6 位十进制数字**（`000000`–`999999`，界面可分组展示为 `123 456`）。手机端与电脑端（启动器窗口 + 系统通知、已登录 Web 页面弹窗、CLI）同时显示该数字与设备名；用户目视核对一致后点击「允许」或「拒绝」。
- **限流**：
  - `POST /api/pair/request`：同一来源 IP 每分钟 ≤ 5 次、每 10 分钟 ≤ 15 次；全局并发 `pending` 请求 ≤ 10 条。超限返回 `429`（带 `Retry-After`）。
  - `GET /api/pair/status/{request_id}`：客户端建议每 1.5–2 s 轮询一次；须携带发起时下发的 `X-Pair-Secret`（不放 URL 查询串，避免进入日志）；`approved` 状态的 `token` **仅下发一次**并立即置 `consumed`。
- **多租户归属**：批准端点必须经过租户认证；谁点击允许，就将该批准者所属租户的现有 `token` 签发给此次配对请求。

#### 端点定义

| 方法与路径 | 鉴权与网络限制 | 说明 |
|---|---|---|
| `POST /api/pair/request` | 公开（拟增 `SECURITY.md` 例外）；仅私网/Tailscale/回环、拒代理头、限流 | 手机发起连接请求，获得 `request_id`、`poll_secret` 与 6 位核对码 `code` |
| `GET /api/pair/status/{request_id}` | 公开（拟增 `SECURITY.md` 例外）；须带请求头 `X-Pair-Secret: <poll_secret>`；仅私网/Tailscale/回环、拒代理头 | 手机轮询审批结果；首次获批返回 `token` 后立即转为 `consumed` |
| `GET /api/pair/requests` | **必须已认证**（Web Cookie / Bearer Token / 本机启动器授权） | 桌面启动器、已登录 Web 页、CLI 拉取当前 `pending` 列表 |
| `POST /api/pair/requests/{request_id}/approve` | **必须已认证** | 批准配对并绑定批准者租户 token；可选传 `{"code": "482913"}` 二次核对 |
| `POST /api/pair/requests/{request_id}/reject` | **必须已认证** | 拒绝配对 |
| `POST /api/pair/verify` | 公开（拟增 `SECURITY.md` 例外）；仅私网/Tailscale/回环、拒代理头、限流 | 换 IP 自动找回时的 HMAC 身份证明（见 §1.2） |

**`POST /api/pair/request` 请求 / 响应**：

```json
// Request
{
  "device_name": "iPhone SE",
  "platform": "ios",
  "app_version": "1.10.0"
}

// Response 201 (Cache-Control: no-store)
{
  "request_id": "<random-urlsafe-id>",
  "poll_secret": "<random-urlsafe-secret>",
  "code": "482913",
  "server_id": "<server-id>",
  "server_name": "My Mac",
  "expires_in": 120,
  "expires_at": "2027-01-01T02:02:00Z"
}
```

**`GET /api/pair/status/{request_id}` 响应（`Cache-Control: no-store`）**：

```json
// pending
{ "status": "pending", "expires_in": 85 }

// rejected / expired / consumed
{ "status": "rejected" }

// approved (first fetch only; immediately transitions to consumed)
{
  "status": "approved",
  "token": "<approver-tenant-token>",
  "server_id": "<server-id>",
  "server_name": "My Mac"
}
```

**`GET /api/pair/requests` 响应（供启动器 / Web / CLI）**：

```json
{
  "requests": [
    {
      "request_id": "<random-urlsafe-id>",
      "device_name": "iPhone SE",
      "platform": "ios",
      "app_version": "1.10.0",
      "remote_ip": "<lan-ip>",
      "code": "482913",
      "status": "pending",
      "created_at": "2027-01-01T02:00:00Z",
      "expires_at": "2027-01-01T02:02:00Z",
      "expires_in": 95
    }
  ]
}
```

**`POST /api/pair/requests/{request_id}/approve` 与 `/reject` 响应**：
- 成功：`200 OK`，`{"ok": true, "status": "approved" | "rejected", "request_id": "..."}`。
- 不存在：`404`；已处理、已过期或传入 `code` 不匹配：`409`。

### 1.4 「我还没有服务器」固定跳转地址与二维码向后兼容

- **「我还没有服务器」固定跳转地址**（App 提审前两端页面均须上线可用）：
  - 中文：`https://alldayrec.suyiiyii.top/start`
  - 英文：`https://suyiiyii.github.io/alldayrec/en/start`
  - 其他未单列语言默认回退英文地址。
- **二维码格式向后兼容**：
  - 保持现有格式不变：`<server>/?token=<url-encoded-token>`（见 `web/src/pages/Connect.vue` 与 `app/lib/qr_scan_page.dart` 的 `parseSignInQr`）。
  - 协议限定 `http` 或 `https`，保留可选路径前缀（如 `https://example.com/alldayrec`），去掉末尾 `/`，`token` 参数允许为空字符串（仅限回环无认证模式）。后续 §2.2 与 §3.4 的页面导航拼接必须保留该服务器子路径前缀。
  - 未来如在二维码 URL 追加可选查询参数（如 `server_id`），不得改动 `token` 参数名和路径结构，确保旧版 App `parseSignInQr` 照常解析，实现「新 App ↔ 旧服务端」与「旧 App ↔ 新服务端」双通。

---

## 2. `GET /api/client-config` 扩展协议

### 2.1 现有基线与新增字段

实盘核对 `server/alldayrec/routes_upload.py`（`client_config`）与 `app/lib/settings.dart`（`Slices.fetch`），既有响应体的基础字段如下。§2.2–2.5 的扩展已可选，§2.6–2.7、§3.4 的新增方法与 §5 的命令扩展为待实现契约。

```json
{
  "slice": {
    "foreground": 1,
    "background": 20,
    "screenOff": 60,
    "watched": false
  },
  "client_perf": false,
  "web_views": ["records", "language", "saved", "devices"]
}
```

在**完全保留既有字段与类型**的前提下，扩展以下**全部可选**的顶层字段：

```json
{
  "slice": { "foreground": 1, "background": 20, "screenOff": 60, "watched": false },
  "client_perf": false,
  "web_views": ["records", "language", "saved", "devices"],
  "server_id": "<server-id>",
  "server_name": "My Mac",
  "me_entries": [
    {
      "id": "weekly-digest",
      "title": "每周回顾",
      "icon": "calendar",
      "path": "/digest"
    }
  ],
  "settings_entries": [
    {
      "id": "ai-providers",
      "title": "模型与转写设置",
      "icon": "tune",
      "path": "/settings/providers"
    }
  ],
  "app_update_notice": {
    "title": "发现新版本",
    "body": "建议更新到最新版以获得新功能与稳定性修复。",
    "url": "https://alldayrec.suyiiyii.top/start",
    "min_version": "1.10.0"
  }
}
```

### 2.2 动态入口：`me_entries` 与 `settings_entries`

- **定位**：分别追加渲染在 App 的「我的」页与「设置」页扩展区；服务端缺省、返回 `null` 或空数组 `[]` 时，App 保持原有界面不变。
- **单条结构**：

| 字段 | 必填 | 约束 | 说明 |
|---|---|---|---|
| `id` | 否 | `[A-Za-z0-9._-]{1,64}` | 稳定条目 ID（缺省时客户端按 `path` 去重） |
| `title` | 是 | 非空字符串，建议 ≤ 48 字符 | 入口标题（纯文本，超长省略号截断） |
| `icon` | 否 | 小写英文短名（见下方推荐集） | 缺失或客户端不认识时，静默回退默认图标（如 `open_in_new`），绝不丢弃条目 |
| `path` | 是 | **严格同源相对路径** | 点击后在 App 内置同源 WebView 弹窗打开 |

- **推荐内置图标名集**（App 映射到内置矢量图标，其余一律回退默认图标）：
  `link`、`tune`、`settings`、`sparkles`、`calendar`、`mic`、`devices`、`folder`、`info`、`shield`、`download`、`bell`、`search`、`star`、`help`、`history`、`bolt`、`terminal`。
- **`path` 安全校验与子路径拼接（硬红线）**：
  1. 必须以单个 `/` 开头，且**不能**以 `//` 开头；
  2. 禁止包含协议方案（如 `http:`、`https:`、`javascript:`、`data:`、`file:`）、反斜杠 `\`、路径穿越段（如 `/../`）、空白控制字符或换行符；
  3. 允许同源查询串与锚点（如 `/me?view=saved`、`/connect#ai`）；
  4. **区分「导航拼接」与「同源校验」**：
     - **导航拼接（保留服务器子路径）**：将已规范化（去掉末尾 `/`）的 `settings.server` 与 `path` 直接拼接为 `target = "$normalizedServer$path"`（例如 `https://example.com/alldayrec` + `/digest` → `https://example.com/alldayrec/digest`），**不得**使用 `Uri.parse(server).resolve(path)` 覆盖掉原有的子路径前缀；
     - **同源校验**：对规范化解析后的 `target` 调用 `sameOrigin(target, settings.server)`（沿用 `app/lib/client_extensions.dart` 语义：同 `host` + 同 `scheme`/`port`，含单向 `http://H` → `https://H` 在 443 或原端口的升级例外），且确认解析后的 `target.path` 仍以 `serverUri.path` 前缀开头；
  5. 任何不合法条目**单条静默丢弃**；每组渲染上限建议为 20 条。

### 2.3 应用更新提示：`app_update_notice`

- **默认隐藏**：服务端缺省或返回 `null` 时不显示。
- **字段约束**：

| 字段 | 必填 | 约束 | 说明 |
|---|---|---|---|
| `title` | 是 | 非空字符串，建议 ≤ 60 字符 | 提示标题 |
| `body` | 是 | 非空字符串，建议 ≤ 300 字符 | 提示正文 |
| `url` | 否 | 仅允许 `http://` 或 `https://` 绝对链接 | 点击后交给系统外部浏览器打开；协议非法时隐藏操作按钮 |
| `min_version` | 是 | `MAJOR.MINOR.PATCH` 三段十进制数字（如 `"1.10.0"`，比较时忽略 `+build`） | 无法解析时静默忽略整条提示 |

- **展示与关闭规则**：
  - 仅当 **当前 App 版本 < `min_version`**（按主、次、修订号数值逐段比较）时展示横幅/卡片；当前版本 ≥ `min_version` 时隐藏。
  - 必须提供**可关闭**操作（客户端可按 `min_version` + `title` 记录已关闭态，服务端抬高 `min_version` 后再次展示）。
  - **绝不强制退出、绝不阻断录音/同步/查看对话等主功能**。

### 2.4 可选设备命令列表 `device_commands`

租户可在数据目录的 `client-config.json` 中配置 `device_commands` 数组。每项沿用 §5.2 的 `device_command` 参数，使用唯一的 `command_id`，例如 `{"command_id":"example-1","op":64,"kind":"confirm"}`。服务端逐项校验，省略空列表，缺失或未知类别按 `confirm` 处理。不支持命令列表的旧 App 忽略该字段，已支持旧区间的版本按 §3.4 探测。读取配置本身不会写入设备。

同源网页在需要时调用 `await nativeBridge?.command("example-1")`。该方法先查询能力，再通过 `api.ts` 读取 `GET /api/client-config`，沿用会话续期，禁止重定向，按 ID 取出命令并调用桥接。命令结果只回到请求页面。App 自己读取配置时仅允许一次同主机、同路径前缀的 HTTP 到 HTTPS 升级，端口规则见 §3.3。

### 2.5 标签、固定条目与界面模式

在租户数据目录的 `client-config.json` 中配置下列顶层可选字段，可与 §2.2 的追加入口并存。App 启动、回到前台或定期刷新时读取配置。删除字段后，下次成功刷新即恢复对应的内置布局，用户明确选过的界面偏好仍保留。下例中网页界面由用户选择，设 `ui_mode` 为 `"web"` 可向尚未选择的用户推荐网页界面。网页须自行提供导航，App 会在整屏页的 User-Agent 附加 `AllDayRecFullscreen/1`。只有桥接支持 `recording_control` 且指定了合法网页路径时，网页界面才可用。

```json
{
  "tabs": [
    {"id":"today","title":{"zh":"今天","en":"Today"},"icon":"calendar","path":"/"},
    {"id":"live","title":{"zh":"实时","en":"Live"},"icon":"mic","path":"/live"}
  ],
  "me_items": [{"id":"todos","hidden":true}],
  "settings_items": [{"id":"progress","title":{"zh":"进度","en":"Progress"},"path":"/progress"}],
  "audio_retention_options": [null,180,90,30,0],
  "ui_mode": "app",
  "fullscreen_web": {"path":"/"}
}
```

- `tabs` 是有序对象数组。每项必填稳定字符串 `id`（§2.2 格式，保留 `me`）、`title` 和 `path`。`path` 为字符串。标题为含 `zh` 或 `en` 的对象，每个值为去掉首尾空白后非空的纯文本，优先当前语言，缺译用另一种。可选 `icon` 仅接受 §2.2 内置名，缺失或未知用内置网页图标。所有新 `path` 都按 §2.2 拼接并校验，包括解码后的路径段，禁止跨源跳转。
- 列表先逐条校验，再按 `id` 保留首个有效项。按数组顺序取前 1–4 个有效网页标签，零项回到 `/`、`/live`、`/speakers` 和原有名称图标。App 始终在末位另放「我的」。深链按目标路径打开，不能把旧下标当新页面。
- `me_items`、`settings_items` 是覆盖现有条目的对象数组。每条必填下表对应页的 `id`，可选 `hidden`（布尔，默认 `false`）、`title`（同上，默认原名）、`path`（默认原动作，有值换成同源 WebView）。隐藏优先，未提到的项保留原顺序、可用条件和动作。错页、未知编号或已给出的覆盖值非法只丢本条。追加入口、适配器自定义项不能占用固定编号。

| 页面 | 可覆盖的稳定编号（按现有顺序） | 原生保留编号 |
|---|---|---|
| 我的 | `upload` 上传、`todos` 待办、`saved` 收藏与记忆、`incoming` 待处理音频、`import` 导入 | `account` 账号卡、`connect` 连接服务器、`logout` 退出登录、`source` 录音来源、`recorder` 录音设备、`settings` 设置入口 |
| 设置及其子页 | `copies` 录音副本、`language` 页面语言、`lock_screen_talk` 锁屏内容、`terms` 术语、`connect_ai` 连接 AI、`audio_retention` 保留期、`clear_voiceprints` 清除声纹、`check_update` 检查更新、`terms_of_service` 服务条款、`progress` 处理进度 | `permissions` 系统权限、`phone_recording` 手机录音、`version_licenses` 版本与许可、`privacy` 隐私说明、`interface` 界面 |

保留项及到达它们的父入口不能隐藏、替换或通过改名冒充其他操作，忽略对它们的覆盖。加载、重试、设备名等行随所属项显示。原生登录状态、平台和权限条件仍适用。

`audio_retention_options` 为服务端原音保留期数组，`null` 元素表示永久，整数 `0` 表示不留原音，正整数为天数（1–36500）。过滤非法项并按首次出现去重。服务端从同一允许集生成此数组和 `GET /api/audio-retention` 的 `allowed`，`PUT` 仍由服务端按允许集校验 `audio_retention_days`。App 以最新 `allowed` 为准，按配置排序并补齐其余允许值，不能过滤掉 180 等新值。配置缺失时沿用原顺序 `[null,90,30,0]` 与允许集的交集，再追加其余允许值。允许集缺失时用有效配置或上述四项。读取选项不改当前值，不影响手机副本。对旧 App 保留原四项的读写兼容。

#### 整屏网页与离线恢复

- 设置中公开「界面 → App 界面 / 网页界面」，审核备注写明入口、用途和返回方式，保留独立原生功能（[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) 2.5.19、4.2）。`ui_mode` 为 `"app"`（默认）或 `"web"`，只在用户未选择时提供默认值。`fullscreen_web` 为对象，必填 `path`。缺失或非法时使用 App 界面，网页选项说明不可用。选择优先于建议，不能用刷新配置覆盖用户的返回选择。
- 网页模式自行绘制底栏，App 在 WebView 外固定显示「返回 App 界面」、录音状态和停止按钮。网页不能覆盖、移除或接管这些控件。仅在支持 §3 录音控制时进入。主文档断网加载失败、HTTP 错误（含 500）、越界导航或渲染进程退出立即退回。首屏加载或前台连续白屏、无响应达 10 秒也退回。App 每 2 秒检查主文档响应及可见内容，单靠加载完成事件不能判成功。后台暂停计时。
- 返回或故障时销毁该页的桥接资格，恢复原生导航，不停止录音、同步或上传。故障时提示原因并记住 App 界面，用户可从设置重试，重启不循环进入坏页。
- 本机按服务器（含子路径）和账号持久化校验后的界面配置、用户选择及 §2.7 的参数。离线启动读取同一身份缓存并重新校验，网络错误不覆盖缓存。成功取到完整配置时按块替换，缺块恢复内置行为。退出、换账号或换服务器按 §0 清零，包括选择、回退状态和在途回调。弹窗断网按 §2.6 处理。旧 App 仍使用固定布局及旧追加项，新 App 连接旧服务端默认 App 界面。

### 2.6 危险操作确认

`action_prompts` 是由当前认证服务端下发的对象，以 §3.4 的动作名为键。App 自带按钮与网页使用同一原生弹窗。下例只展示一个键，其他键独立降级。未知键忽略，字段不合法只回退对应动作。

```json
{
  "action_prompts": {
    "format": {
      "confirm": true,
      "with_pending": {
        "title":"格式化 {device_name}？",
        "body":"还有 {pending_count} 段（{pending_bytes}）未上传。格式化会永久删除卡上全部录音。",
        "confirm_label":"格式化","cancel_label":"取消"
      },
      "without_pending": {
        "title":"格式化 {device_name}？",
        "body":"设备{connected}。格式化会永久删除卡上全部录音。",
        "confirm_label":"格式化","cancel_label":"取消"
      }
    }
  }
}
```

1. `confirm` 是布尔值，省略按 `true`。**本仓服务端始终对 `delete`、`format`、`unbind` 输出 `true`**，包括配置要求关闭时。自部署的其他服务端只有在线下发合法的显式 `false` 才可免弹普通动作。免弹不代表用户确认，`force:true` 即使收到免弹配置也必须用内置弹窗取得一次确认，才可生成 §5.3 的强制标志。网页请求不能指定或覆盖策略。原始通道继续使用 §5.2 的 `kind`。
2. 要求确认时，两个分支均为对象，四个字段均为非空纯文本字符串，禁止 HTML 或脚本。仅支持 `{device_name}`、`{pending_count}`、`{pending_bytes}`、`{connected}`，单次替换，不递归解析。App 在执行前取当前目标名称、受影响且未传完的段数与总字节数（非负整数，大小按本地单位显示）及连接状态（已连接/未连接）。包含设备上尚未同步的录音，不能仅凭手机队列为空断言已传完。
3. 段数大于零用 `with_pending`，确认零段才用 `without_pending`。断网、获取失败、配置缺失、类型错误、模板残缺、未知占位符或事实不足时用内置本地化弹窗，禁用缓存的免弹决定。已知积压显示警告和可得数量、大小，未知写「可能还有没传完的录音」。删除永久丢失所选录音，格式化永久丢失整卡录音，解绑只解除绑定，录音仍留在设备上。模板必须如实表达对应后果和积压警告，缺少时由 App 补齐。
4. 取消或关闭不执行。确认后核对仍为同一会话、设备及操作目标，立即进入原生流程。未上传不禁用确认按钮，不强制先上传，不加倒计时或二次确认。目标变化即取消，不能把一次确认转给另一台设备或另一个文件。

### 2.7 录音与上传参数 `capture_upload`

`GET /api/client-config` 和 `POST /api/chunks` 的 HTTP 200 JSON 都在 `slice` **旁边**返回同一个可选对象，取自同一租户配置（`routes_upload.py` 的 `client_config`、`chunk`）。保留 `slice`、`seconds`、`talk` 等既有语义。示例只覆盖两个参数。

```json
{
  "seconds": 1,
  "slice": {"foreground":1,"background":20,"screenOff":60,"watched":false},
  "capture_upload": {"batch_max":12,"bean_join_timeout_s":90}
}
```

下表两端现值按 `711555ef` 源码核对，作为缺省值。范围是新协议的闭区间，非设备实测极限。除音源外只接受 JSON 整数，`_ms` 为毫秒、`_s` 为秒。未知、类型错误（包括布尔、数字字符串、小数）、`null` 或平台不支持的字段逐项忽略。合法整数越界取最近边界，先判范围再转换为平台整数。

| 字段 | 范围或枚举 | Android 现值 | iOS 现值 |
|---|---|---|---|
| `batch_max` 单批块数 | [1,60] | 30 | 30 |
| `batch_gap_ms` 相邻起点最大正差 | [1,3000] | 1500 | 1500，麦克风另查采样连续 |
| `connect_timeout_s` 上传连接 | [3,60] | 15 | 无独立设置，忽略 |
| `read_timeout_s` 上传读取 | [5,180] | 60 | `URLRequest.timeoutInterval` 60，按请求超时使用 |
| `retry_min_s` 首次退避及步长 | [1,30] | 5 | 5 |
| `retry_max_s` 退避上限 | [5,300] | 30 | 30 |
| `refused_cooldown_s` 被拒冷却 | [30,86400] | 1800 | 1800 |
| `phone_gain_db` 手机增益 | [-12,12] dB | 0 | +6 |
| `android_audio_source` 手机音源 | 字符串 `MIC`、`VOICE_RECOGNITION`、`UNPROCESSED` | `MediaRecorder.AudioSource.MIC` | 忽略，`AVAudioEngine.inputNode`，`playAndRecord` + `measurement` |
| `opus_bitrate_bps` 手机 Opus 码率 | [12000,64000] | 24000 | 24000 |
| `bean_join_timeout_s` 单次入网等待 | [15,240] | 120 | 120 |
| `bean_join_late_s` 失败后重开阈值 | [5,120] | 无晚连分支 | 首次失败答复距开热点 ≥30 |
| `bean_join_reopens` 晚连重开次数 | [0,8] | 无晚连重开 | 3 |
| `bean_reopens` 每次快传总重开上限 | [0,16] | 断流 8 | 断流 8，与晚连共用计数 |
| `bean_file_retries` 单文件 Wi-Fi 重试 | [0,10] | 3 | 3 |
| `bean_day_tries` 单个已关闭文件 BLE 失败上限 | [1,30] | 10 | 10 |
| `bean_packet_gap_ms` 相邻 WebSocket 消息读取间隔 | [0,200] | 0 | 0 |
| `bean_file_gap_ms` 文件传输间隔 | [0,2000] | 200 | 200 |
| `low_battery_pct` 低电提醒 | [1,100] | ≤20% | ≤20% |
| `pending_age_s` 手机队列积压提醒 | [30,86400] | 通知 >120，小组件 ≥600 | 实时活动、小组件 ≥600 |
| `recorder_backlog_s` 设备积压提醒 | [60,86400] | 小组件 ≥1800 | 实时活动、小组件 ≥1800 |
| `pause_s` 默认暂停 | [1,86400] | 300 | 300 |

#### 现值依据和生效边界

- 上传见 `Uploader.kt` 的 `batch`、`sleep` 和 POST 设置，`Store.swift` 的 `batch`、`UploadAnswer` 及 `Uploader.swift`。不跨设备、录音断点或增益合批，iOS 麦克风还须同为带样本数的 Ogg、接缝误差 ≤1 ms。连续第 `n` 次可重试失败等待 `min(n × retry_min_s, retry_max_s)`，若上下限倒置，抬高上限至下限。401、403 和其他不可重试 4xx 走冷却，408、429 走重试。原有无法解码的音频隔离、用户主动重试及成功回执后才移出队列的规则不变。
- 采集见 `Slicer.kt`、`Slicer.swift`、`Store.swift` 的 `Capture` 和 `OggOpus.swift`。音源不可用回到 `MIC`。增益、音源、码率在**下次开录**一起取值，不在切片时重启录音。Android 现按常量上送，实施时需随块记录增益。旧队列按录制时增益上送 `capture_gain_db`，不能套用新值。时钟对齐、采样率、设备帧长、序号与确认规则均不可配置。
- 快传见两端 `BeanWifi`、`BeanSync` 的 `tried`、`done`、`BeanDebug.readGapMs` 和 iOS `Bean.joinMissed`。Android 目前系统拒绝或超时直接退出，系统声称成功但未取得地址才最多尝试 4 次。iOS 先排除系统未询问（耗时 <1 秒）。30 秒是重试策略，不能推断为固件硬限制。
- 新晚连逻辑只用于用户点击的快传。Android 实现后内置阈值 30 秒、晚连上限 3 次。以热点打开为起点，入网失败或超时且已达阈值才换新名称重开，不能单凭计时打断成功连接。明确取消立即退出。阈值最多等于入网超时，晚连重开同时受晚连和总上限约束，两者都按本次点击累计，初次打开不计。耗尽退回蓝牙，保留进度，不启停录音。每个热点每文件首试另算，Wi-Fi 重试不消耗 BLE 次数。BLE 达上限后该文件等待 24 小时再试。包间隔和文件间隔分别对应 `readGapMs` 和 `PACE_MS` / `paceMs`。
- 提醒见 `RecorderService.kt`、`GlanceModel.swift`、`RecordingViews.swift`、`Recorder.swift` 和共享 `home_widget.dart`。`pending_age_s` 显式下发时各入口统一按 ≥ 判断，未下发保留表中差异。设备主动延后补传时保留原有免提醒条件。低电提醒不改快传和升级电量检查。默认暂停不覆盖用户指定时长或已经启动的计时器。

#### 防配错与上报

1. 两个入口都是完整快照，按 §0 校验和上述范围夹紧，缺块或空对象恢复该平台内置值。旧 App 忽略整个对象。原生上传器在锁屏、后台也要独立解析和持久化，不依赖 Dart 运行或 `slice` 解析成功。按账号和服务器隔离，丢弃上个会话及早于已采用请求发起的迟到响应。网络失败不覆盖已有快照。上传从下一批、快传从下一次点击、提醒从下一次判断起生效。
2. 按规范化后与内置值不同的参数组合计数。连续 **3 次** `/api/chunks` 可重试失败（网络、超时、408、429、5xx）自动停用整组，恢复内置值并写 `device-log`（`data.kind="capture_upload_fallback"`、`failures`、`reason`）。成功或其他非重试结果中断连续计数，换参数重新计数。持久化被停用的组合，重启和两个入口重复下发同一组合都不能重新启用。服务端撤回或改为不同的有效组合才解除。回退同样遵守开录边界，不删待传块。
3. `/api/client-config` 始终走 App 内置超时与重试调度（`settings.dart` 的 `Slices.fetch` 连接 10 秒、等响应及读正文各 15 秒），不读上传超时、冷却或退避参数。
4. `POST /api/device-status` 的 JSON 根对象 `hw` 增加 `capture_upload`，例如 `{"effective":{"batch_max":30,"phone_gain_db":6},"fallback":true}`（节选）。`effective` 为本平台实际生效的全部支持字段，省略不支持项。录音中报本次开录值，`pending_age_s` 报原生通知或实时活动值，另报 `widget_pending_age_s` 表示小组件值。`fallback` 为布尔，默认 `false`，仅自动回退期间为 `true`。旧服务端原样保存未知字段，缺上报不能推定参数已生效。

---

## 3. WebView JS Bridge 扩展协议

### 3.1 既有通道基线（保持不变）

核对 `app/lib/home.dart`、`app/lib/native_bridge.dart`、`web/src/lib/app.ts` 与 `web/src/lib/nativeSession.ts`，现有通道如下，本协议对其**零破坏保留**：

- `AllDayRec`：单向字符串消息（`add-recorder`、`record`、`share-audio:<conv_id>:<m4a|wav>`、`title:<text>`）
- `AllDayRecSession`：会话续期请求通道（`postMessage(requestId)` + 回调 `window.__alldayrecSessionResult(requestId, ok)`）
- `AllDayRecPerf`：可选性能遥测通道
- User-Agent 标记：`AllDayRecApp/<version> (android|ios)`

### 3.2 新请求-响应通道：`AllDayRecBridge`

为支持异步返回值、能力探测与结构化错误，新增统一通道 `AllDayRecBridge`（沿用 Flutter `webview_flutter` 的 `addJavaScriptChannel` + `runJavaScript` 回调模式，不引入重型桥接依赖）：

- **前端发起调用**。页面从 `web/src/lib/nativeBridge.ts` 导入 `nativeBridge`，先查询能力。每次载入新文档后都要重新查询。在查询成功前调用其他方法会返回 `unsupported_method`。
  ```ts
  const methods = await nativeBridge?.capabilities();
  if (methods?.includes("recorder_status")) {
    const reply = await nativeBridge?.call("recorder_status");
  }
  ```
- **顶层文档认领**。上述模块自动处理请求和回调。自行实现时，顶层文档必须先保存 `raw = JSON.stringify({ id, method, params })`，再将原文传给 `window.AllDayRecBridge.postMessage(raw)`。App 在顶层调用 `window.__alldayrecBridgeClaim(id, raw)`。只有 ID 和完整原文与待处理请求逐字一致且首次认领时才能返回布尔值 `true`，随后立即清除认领资格并保留回复回调。包括能力查询在内，未认领的请求都静默丢弃，防止子框架冒用。仅改变查询参数不影响同一文档的回复。
  - `id`：前端生成的唯一 ASCII 标识，严格匹配 `^[A-Za-z0-9_-]{1,64}$`（不符合直接静默丢弃，杜绝注入）。
  - `method`：字符串方法名。
  - `params`：可选 JSON 对象（缺省视为 `{}`）。
- **App 回传结果**：
  App 在完成处理且再次确认 WebView 仍处于活动态、未切换账号、且当前文档仍同源后，通过 `runJavaScript` 调用：
  ```js
  window.__alldayrecBridgeReply?.(<json-encoded-id>, <json-encoded-payload>);
  ```
  - `id` 与 `payload` 必须全部经过标准 JSON 序列化，禁止字符串拼接。
  - 成功载荷：`{ "ok": true, "result": { ... } }`
  - 失败载荷：`{ "ok": false, "error": { "code": "<error_code>", "message": "<human-readable>" } }`
- **前端约定（能力查询优先）**：
  - 调用任何新原生能力前，网页端必须先检查 `typeof window.AllDayRecBridge?.postMessage === "function"`，并调用 `capabilities` 获取当前 App 支持的方法集合；**未列出的能力一律不展示对应按钮或入口**。
  - 网页端仅在顶层窗口（`window.top === window.self`）调用桥接。

### 3.3 严格同源校验与整屏网页

- **同源红线**：App 每次收到 `AllDayRecBridge` 消息时，**必须**同步验证主文档 `sameOrigin(await controller.currentUrl(), settings.server)` 且该 WebView 处于活动状态。同源判定**明确沿用** `app/lib/client_extensions.dart` 的 `sameOrigin` 语义（要求 `host` 完全一致，且同 `scheme`/`port` 或满足配置为 `http://H` 而页面跳转至 `https://H`（443 或同端口）的单向 HTTPS 升级例外；禁止反向降级、跨主机或跨端口）。若用户配置了服务器子路径前缀（如 `/alldayrec`），须额外确认当前文档路径位于该前缀下。第三方网站、外跳页面、`about:blank` 或非当前已连接服务器的页面一律静默拒绝（`untrusted_origin`，不执行任何原生动作，不回传设备状态）。
- 整屏页、标签页和替换条目共用 `strictOrigin`。拒绝带用户信息的 URL，规范化后路径必须等于服务器基路径或以该路径加 `/` 开头。导航、重定向、调用、执行前和回调时复核活动顶层文档、来源及账号，换页撤销未完成的认领。整屏页的原生返回和录音控件见 §2.5。

### 3.4 支持的方法定义

#### 1) `capabilities` — 能力查询

- `params`: `{}`
- `result`:
```json
{
  "bridge_version": 1,
  "platform": "ios",
  "app_version": "1.10.0",
  "methods": [
    "capabilities",
    "scan_qr",
    "share",
    "notify",
    "recorder_status",
    "device_command",
    "recording_control",
    "set_recording_source",
    "upload_status",
    "retry_upload",
    "open_permissions",
    "open_device",
    "open_connection",
    "device_action"
  ],
  "recording_actions": ["pause","resume"],
  "device_actions": ["delete","unbind","format","pause","gain","find","sync_now","reread_file","fetch_logs","firmware_update"],
  "raw_op_ranges": [[48,127]]
}
```

开发联调可在同一服务器的 Web 开发入口下打开 `web/bridge-test.html`（Vite 路径 `/bridge-test.html`）。先调用 `capabilities()`，换设备或来源后用 `capabilities(true)` 刷新。录音豆须在顶层可见按钮的真实点击处理器内同步调用 `nativeBridge.call`，不得先异步查询能力。未装桥时页面不操作设备。

#### 2) `scan_qr` — 扫二维码

- `params`: `{ "hint"?: string }`（可选扫码页提示文案，≤ 120 字符）
- `result`: `{ "text": "<raw-qr-content>" }`
- 行为：调起原生扫码器（支持相机与相册识别），只将识别出的原始字符串返回给同源网页，**不直接修改 App 当前登录态**。用户取消返回 `cancelled`，无权限返回 `permission_denied`。

#### 3) `share` — 系统分享

- `params`: `{ "title"?: string, "text"?: string, "url"?: string }`
  - `text` 与 `url` 至少提供一项；`text` ≤ 32 KB；`url` 若提供则须为 `http://` 或 `https://`。
- `result`: `{ "completed": true }`（用户取消可返回 `{ "completed": false }`）。

#### 4) `notify` — 本地通知

- `params`:
```json
{
  "title": "转写完成",
  "body": "今天的 3 段录音已整理完毕。",
  "path": "/todos",
  "tag": "daily-summary"
}
```
  - `title`（必填，≤ 120 字符）、`body`（必填，≤ 500 字符）。
  - `path`（可选）：点击通知跳转的页面，**必须通过 §2.2 同源相对路径校验**，非法则忽略跳转路径。
  - `tag`（可选，≤ 64 字符）：用于替换/合并同类通知。
- `result`: `{ "delivered": true }`；系统通知权限未授予时返回 `permission_denied`。

#### 5) `recorder_status` — 读取录音设备状态

- `params`: `{}`
- `result`:
```json
{
  "source": "ble",
  "recording": true,
  "device_name": "LR-N6-2022-A1B2",
  "device_type": "lr",
  "model": "LR-N6-2022",
  "fw": "20270101.000000-abcdef0",
  "connected": true,
  "battery": 84,
  "charge": "battery",
  "rssi": -61,
  "paused_until_ms": 0,
  "queue_n": 0,
  "raw_time_b64": "<base64-or-null>",
  "raw_adv_b64": "<base64-or-null>"
}
```
  - `source`: `"phone" | "ble" | "bean"`
  - `device_type`: `"lr" | "bean" | "phone" | null`
  - 未绑定或未连接时对应设备字段为 `null` / `false`，不抛错。

#### 6) `device_command` — 向自制 LR 板下发通用扩展命令

完整数据模型、弹窗确认与安全红线见 §5.2。

#### 7) 录音、上传和原生导航

以下新增方法沿用 §3.2。`capabilities.result.methods` 只列实际实现的方法。新增 `recording_actions`、`device_actions` 是当前目标支持的动作名字符串数组，`raw_op_ranges` 是允许的闭区间整数对数组（上面的能力示例对应 LR 板）。换设备或来源后重新探测，执行时再次核对。旧 App 无动作列表视为空，仅当已有 `device_command` 且缺少范围字段时沿用旧范围 `[[64,95]]`。范围不得突破 §5.2。旧网页继续调用原方法，不认识的新能力忽略。

| 方法 | `params`（除注明外必填） | 成功 `result` |
|---|---|---|
| `recording_control` | `command_id`、`action`（`start`、`pause`、`resume`、`stop`）、当前 `source`。仅暂停可带整数 `seconds` 1–86400，默认 §2.7 的 `pause_s` | 执行后 §3.4(5) 状态 |
| `set_recording_source` | `command_id`、目标 `source`。沿用 `phone`、`ble`（LR）、`bean`，设备须已绑定 | 切换后 §3.4(5) 状态 |
| `upload_status` | `{}` | `pending_count` 非负整数（手机待传块数），`last_error` 最近错误短码字符串，无则 `null` |
| `retry_upload` | `command_id` | `{"accepted":true}`，立即触发既有重试，上传是否成功另查 |
| `open_permissions`、`open_device`、`open_connection` | `{}` | `{"opened":true}`，分别打开本 App 系统权限设置、原生设备页、连接服务器页 |
| `device_action` | `command_id`、`action`、可选 `device`（同 §5.2）及下表对应字段 | `command_id`、`accepted:true` 表示原生流程已接手，长任务结果看原生进度与设备日志 |

未识别的可选扩展键忽略，试图通过附加参数覆盖设备身份、策略或授权时返回 `invalid_params`。`recording_actions` 只列 `recording_control` 可接受的动作。手机沿用系统权限和采集流程。LR 板仅支持暂停与恢复，不能将断开同步伪装为硬件停止。录音豆停止后仍保持连接与补传。切换来源只选来源，不能隐式启停录音豆。能力不符返回 `device_not_supported`，参数类型、必填键或枚举错误返回 `invalid_params`。

**录音豆必须由本人点击。** 启动、暂停、继续和停止都要求当前可见顶层页面的真实按钮点击。在受信点击处理期间同步提交请求，App 以原生侧可核验的用户交互为准，每次手势绑定当前文档、设备、动作和完整请求，只能消费一次，离开页面立即失效。不能只信网页传入的布尔值、时间戳或 §3.2 的认领。无法验证则不开放，拒绝合成点击、定时脚本、推送、服务端远程指令与手势复用。旧消息通道和来源切换也不能绕过。连接、重连、重启、同步和快传结束不改变录音状态。用户明确选择的定时暂停可由 App 到期继续，手动停止取消该计时。

#### 8) `device_action` — LR 板原生动作

只对当前已绑定、加密连接且按 §4 确认完整名的 LR 板执行。`device_actions` 按下表逐项声明，网页不能传入原始帧、容量码、确认结果或升级检查豁免。

| `action` | 附加参数与原生流程 |
|---|---|
| `delete` | `file_id` 为设备目录中可删除的 u32 文件号，按 §2.6 确认，走 `0x04`，设备正写入的文件返回 `busy`，成功后刷新目录 |
| `unbind` | 无。按 §2.6 确认，走 `[0x05,0x01]` 及 App 解绑流程，解除全部手机绑定（含本机），不清卡。单字节 `0x05` 会保留本机绑定 |
| `format` | `force` 可选布尔，默认 `false`。按 §2.6 确认，普通及强制格式见 §5.3 |
| `pause` | `seconds` 可选整数 0–86400，默认 `pause_s`，`0` 恢复。与录音控制共用 `0x20` 和相同弹窗策略 |
| `gain` | `gain_db` 为 −20 至 +20 的数，步长 0.5，App 换算为 `0x21` 的 `40 + 2 × gain_db` |
| `find` | `seconds` 可选整数 0–60，默认 30，`0` 停止查找，走 `0x22` |
| `sync_now`、`reread_file`、`fetch_logs` | 仅重读必填目录中有效 `file_id`（u32）。由原生同步器立即同步、重读指定文件、拉取并上报日志，保留文件归属、进度和确认规则 |
| `firmware_update` | `version` 为非空字符串，须在当前型号的 `/api/firmware` 列表中。走 App 升级流程，按设备实报型号、包 SHA-256 和低电量策略复核，禁止网页传下载地址或跳过检查 |

所有带 `command_id` 的方法沿用 §5.2 的格式、持久防重表和日志，跨入口共享。原生接手时登记，BLE 写出后结果未知也不能补发。日志以 `action` 记录语义动作（缺动作名用方法名），无单一命令号时省略 `op` 和字节长度。除 §2.6 三项外，`device_action` 其余动作同样可由 `action_prompts[action]` 控制，缺省确认，使用 `without_pending` 分支，缺文案用原生动作说明，升级检查始终保留。原生流程独占同步通道，先在安全边界停读并保存进度，冲突不能协调就回 `busy`。不得插入正在传输的帧。完成或失败后按实际设备状态刷新并恢复适用的同步流程。

沿用网页等待上限（能力查询 3 秒，其他方法 120 秒）。长任务在原生接手时即回复，不能等到格式化或升级结束才回复。未接手前取消、断连或超时不排队，已接手后的超时不意味着操作失败。对话框确认和原生执行前都要复核 §3.3。网页换页后不能把结果交给新页面。接手后发生的错误（含 `firmware_upgrade_required`）在原生界面提示并记日志，不发第二个桥接回调。

### 3.5 标准错误码

| `code` | 含义 |
|---|---|
| `untrusted_origin` | 当前页面与已连接服务器不同源或会话已失效 |
| `unsupported_method` | App 不支持该方法 |
| `invalid_params` | 参数缺失、类型错误、长度超限或非法路径 |
| `cancelled` | 用户主动取消（扫码取消、分享取消或拒绝确认弹窗） |
| `permission_denied` | 缺少相机 / 通知 / 蓝牙等系统权限 |
| `device_not_connected` | 目标录音设备未绑定或当前未建立已加密 BLE 连接 |
| `device_not_supported` | 设备类型不支持（例如录音豆或手机麦克风调用 `device_command`） |
| `opcode_forbidden` | 原始命令号不在 §5.2 允许范围内 |
| `user_gesture_required` | 无可核验的录音豆操作手势 |
| `firmware_upgrade_required` | 强制格式化遇到旧固件保护，须先升级 |
| `timeout` | 设备命令或原生操作超时 |
| `busy` | 同设备已有互斥命令正在执行 |
| `duplicate_command` | 同一 `command_id` 已执行过，防重拦截 |
| `io_error` | BLE 写入失败或其他底层 I/O 异常 |

---

## 4. BLE 硬件命名规则放宽

### 4.1 现状、问题与固件 31 字节广播前提

旧版 App 假设型号段不含连字符（`LR-[A-Z0-9]+`），只能匹配 `LR-P3-XXXX`、`LR-N6-XXXX`，会过滤掉型号内部含连字符的名称（如 `LR-N6-2022-XXXX`）。固件端命名逻辑位于 `firmware/devkit/src/transport.c`（`lr_set_name`）：将 `CONFIG_LR_NAME_PREFIX` 与芯片身份地址末两字节大写十六进制拼接为 `<model>-<4位HEX>`；广播包携带型号短名，扫描响应携带完整名。

- **固件 31 B 传统广播包前提（重要）**：实盘核对 `firmware/devkit/src/transport.c:235–239`，`bt_ad[]` 中 Flags（3 B）与 128-bit 服务 UUID（18 B）已占 21 B，传统 BLE 广播包（上限 31 B）扣除 2 B AD 头后，**仅余最多 8 字节**给 `BT_DATA_NAME_SHORTENED`。因此 10 字节型号名（如 `LR-N6-2022`）无法直接塞入当前 `bt_ad`——固件上板使用长型号名时，须约定**广播包放 ≤ 8 字节缩写（如 `LR-N6`），且广播缩写的末段不得是 4 位 hex**（保证 iOS 收到符合完整名正则的名字即可认定来自扫描响应），**扫描响应放完整名（如 `LR-N6-2022-XXXX`）**。**单改 App 端正则不自动保证固件把长型号名直接写入 `CONFIG_LR_NAME_PREFIX` 即可正常广播。**

### 4.2 放宽后的统一正则与 4 处实现位置

- **放宽后的自制 LR 完整名正则**：`^LR-[A-Z0-9]+(?:-[A-Z0-9]+)*-[0-9A-F]{4}$`
- **放宽后的自制 LR 型号短名正则**：`^LR-[A-Z0-9]+(?:-[A-Z0-9]+)*$`
- **关键歧义消解与防误合并/防误绑定原则（`LR-N6-2022` 陷阱）**：
  型号内部末尾段本身可能是 4 位十六进制字符（例如 `LR-N6-2022` 中的 `2022` 正好满足 `[0-9A-F]{4}`），甚至极端情况下某台设备的蓝牙地址后缀也恰巧为 `2022`（完整名 `LR-N6-2022-2022`）。**统一原则：已确认完整名优先；歧义未消除时按外设唯一标识分行，暂不按名合并、暂不按名绑定。**
  - **Android（`Ble.kt`）**：拥有真实 BLE 地址末两字节后缀 `addrSuffix = address.takeLast(5).replace(":", "").uppercase()`。在 `fullName(names, address)` 中：
    1. 若扫描响应已到达（AD 类型 `0x09` 的完整名字段明确存在），优先采用扫描响应中的完整名，置 `fullNameConfirmed = true`；
    2. 否则，优先选出匹配完整名正则**且以 `-$addrSuffix` 结尾**的候选（若同时存在多个匹配项取最长者），若来自扫描响应或已验证完整名则置 `fullNameConfirmed = true`；
    3. 若仅收到无扫描响应的广播短名，按短名拼接 `-$addrSuffix`（如 `LR-N6-2022` → `LR-N6-2022-A1B2`）；**凡是用短名拼出来的名字，一律 `fullNameConfirmed = false`，只用于显示和匹配已绑定的旧设备，不用于按名合并或新绑定**。
  - **iOS（`Ble.swift`）** 无 MAC 地址，CoreBluetooth 也不区分广播名字段类型。扫描列表以同次收到的 LR 厂商状态和符合完整名正则的本地名为确认依据，并按外设标识保留已确认完整名。仅有缓存或短名时优先显示最长的完整名候选，仍置 `fullNameConfirmed = false`，等待扫描响应。
  - **扫描列表合并与绑定（`add_recorder_page.dart` 等）**：`mergeNearby` **仅在 `fullNameConfirmed == true`** 时才允许按 `name` 跨扫描合并行；**未确认完整名（`fullNameConfirmed == false`）时，必须按外设唯一标识（Android MAC / iOS `peripheral.identifier`）独立成行，且暂不按名发起绑定**，防止不同硬件误合并或绑定错名。

| # | 实现位置 | 旧版正则 | 当前规则 |
|---|---|---|---|
| 1 | `app/android/app/src/main/kotlin/com/suyiiyii/live_record/Ble.kt`（`fullName`，约 68/74 行） | `LR-[A-Z0-9]+-[0-9A-F]{4}` 与 `LR-[A-Z0-9]+` | 放宽为多段连字符正则，扫描响应完整名置 `fullNameConfirmed = true`；凡由短名拼出的名字一律 `fullNameConfirmed = false`（仅用于显示与匹配已绑定旧设备） |
| 2 | `app/ios/Runner/Ble.swift`（`isFull` 委托 `Store.swift` 的 `fullName`） | `^LR-[A-Z0-9]+-[0-9A-F]{4}$` 与 `^LR-[A-Z0-9]+$` | 放宽为多段连字符正则，按外设标识保留扫描响应确认的完整名，仅短名时置 `fullNameConfirmed = false` |
| 3 | `app/lib/find_recorders_page.dart`（`isOwnRecorderName`，约 16 行） | `^LR-[A-Z0-9]+(-[0-9A-F]{4})?$` | 改为 `^LR-[A-Z0-9]+(?:-[A-Z0-9]+)*$`（继续排除 `D3200-*`） |
| 4 | `app/lib/add_recorder_page.dart`（`canBindNearby` / `mergeNearby`） | `^(LR-[A-Z0-9]+|D3200)-[0-9A-F]{4}$` | 改为 `^(LR-[A-Z0-9]+(?:-[A-Z0-9]+)*|D3200)-[0-9A-F]{4}$`，且仅认 `fullNameConfirmed == true` 才按名合并，否则按外设标识分行且暂不按名绑定 |

所有既有单段型号（如 `LR-X1-XXXX`、`LR-P3-XXXX`、`LR-N4-XXXX`、`LR-N5S-XXXX`、`LR-R2C-XXXX`、`D3200-XXXX`）均保持 100% 兼容。

---

## 5. 未知设备状态透传与自制 LR 板通用命令通道

### 5.1 未知设备状态透传（`POST /api/device-status`）

实盘核对 `firmware/devkit/src/lr_store.c`（`time_read`）与 `transport.c`（`lr_status`）：
- 当前固件 GATT `TIME` 特征（`7c3e0001-…`）长度为 **59 字节**（偏移 `0..58`）；
- 当前扫描响应 `0xFFFF` 厂商数据（不含 2 字节公司 ID `FF FF`）长度为 **3 字节**（偏移 `0..2`：`state`、`mv/20`、`card` errno）。

为支持未来新固件追加 App 尚不认识的状态字节/字段，App 在既有 `POST /api/device-status?device=<name>` 的 JSON 请求体 `hw` 中附带以下可选透传字段（服务端现有路由已按完整 JSON 原样落库并返回给 `/device/<name>`）：

| 字段 | 类型 | 触发条件与约束 |
|---|---|---|
| `raw_time_b64` | string (标准 Base64) | 每次读到非空 `TIME` 特征时上报完整原始字节（客户端限制上限 ≤ 512 字节原始数据） |
| `time_extra_b64` | string (标准 Base64) | 仅当 `TIME` 原始长度 > 当前 App 已解析边界（59 字节）时，附带 `raw[59:]` 未识别尾部字节 |
| `raw_adv_b64` | string (标准 Base64) | 收到扫描响应 `0xFFFF` 厂商数据时，上报不含 `FF FF` 前缀的原始字节（上限 ≤ 64 字节） |
| `adv_extra_b64` | string (标准 Base64) | 仅当 `0xFFFF` 厂商数据（不含 `FF FF`）长度 > 3 字节时，附带 `raw[3:]` 未识别尾部字节 |
| `raw_extra` | object | 可选键值映射，用于透传未来额外只读特征或 App 未识别的结构化状态字段 |

### 5.2 LR 板原始命令与原生动作分流

`711555ef` 的 `client_extensions.py`、`device_command.dart`、`Ble.kt`、`Ble.swift` 和 `Store.swift` 仅允许 `0x40–0x5F`，两端 `Ble` 还只把 `0xC0–0xDF` 分发给扩展通道。新协议要求同时更新服务端、Dart、原生发送校验和 Notify 分流，按无符号首字节匹配当前设备和在途请求。网页先查 §3.4 能力，读取 `device_commands` 只取得候选项，不会自动执行。下表是 `lr_store.c` 的 CTRL 命令与新接口的对应关系。

| 命令号 | 固件用途 | 网页可用路径 |
|---|---|---|
| `0x01–0x03`、`0x07`、`0x08` | LIST、READ、STOP、LOG、ACK | 禁止原始字节，仅 `sync_now`、`reread_file`、`fetch_logs` 交原生同步器处理 |
| `0x04`、`0x05`、`0x09` | DELETE、FORGET、FORMAT | 禁止原始字节，仅 `delete`、`unbind`、`format` |
| `0x06`、`0x10`、`0x13` | 已退役 USB_DISK、内部 SYNC、FOLLOW | 不开放 |
| `0x20–0x22` | PAUSE、GAIN、FIND | 禁止原始字节，仅原生暂停/恢复、增益和查找 |
| `0x30` | DEBUG，需 `CONFIG_LR_POWER_DEBUG` | 原始字节，回复 `0xB0`。普通固件可能不回复 |
| `0x31–0x3F` | 预留扩展 | 原始字节，回复 `0xB1–0xBF` |
| `0x40–0x7F` | 扩展命令 | 原始字节，回复 `0xC0–0xFF` |
| 其他（含 `0x80–0xFF` 回复段） | 未开放 | 禁止原始字节 |

#### 安全红线（Dart 与 Android/iOS 原生层分别强制校验）

1. `device_command` 仅接收本节请求模型中的整数 `op`，超出 `0x30–0x7F` 或非整数返回 `opcode_forbidden` 并记日志。原生动作的权限不扩展到原始通道。原始写入也要与同步互斥，尤其调试命令可能中断读流。
2. **仅限自制 LR 板**：仅允许对已建立加密连接的自制 LR 系列录音硬件（服务 UUID `7c3e0000-…`、蓝牙名符合 §4 放宽后的 `LR-*` 规则）写入 `CTRL` 特征（`7c3e0002-…`）。**严禁对录音豆（`D3200-*`）或手机麦克风执行**，否则返回 `device_not_supported`。
3. **显式类别与安全缺省**：
   - `kind == "confirm"`：必须弹出原生确认对话框，仅用户明确点「确认」才写入 BLE；点击取消或关闭弹窗**绝不写入 BLE**，返回 `cancelled`。
   - `kind == "silent"`：不弹窗直接执行并返回结果。
   - **`kind` 缺失、为 `null` 或为任何不认识的值：一律强制按 `"confirm"` 弹窗处理**。
   - 弹窗文案由服务端通过 `title`、`body`、`confirm_label`、`cancel_label` 指定（纯文本展示，不解析 HTML）；若 `confirm` 类缺省标题或正文，客户端使用内置本地化兜底文案并展示目标设备名与十六进制命令号（如 `0x40`）。
4. **仅接受同源服务端指令**：仅允许由当前已连接服务器的同源页面（经 `AllDayRecBridge` `device_command`）显式调用，服务端配置只提供参数；跨源按 §3.3 静默拒绝。
5. **未连接与离线行为**：目标 LR 设备未绑定、蓝牙关闭或未处于已加密连接态时，立即失败并返回 `device_not_connected`（UI 场景清晰提示用户确认设备已开机且在手机附近连接成功），**绝不缓存到后台在用户不知情时延后执行**。
6. **帧长与超时硬边界**：
   - 写入 BLE `CTRL` 特征的字节序列为 `[op:u8, payload...]`。
   - `payload`（解码后的原始字节，不含首字节 `op`）上限 **240 字节**（整帧 ≤ 241 字节，单次 ATT Write 完成，超出返回 `invalid_params`）。
   - `expect_reply`（默认 `true`）：
     - `false`：带响应写入（Write With Response）收到 ATT Write Response 即完成，返回 `reply_b64: null`。
     - `true`：写入后等待 `CTRL` Notify 首字节等于 `op + 0x80`（`0xB0–0xFF`）的单帧回复；回复最大长度 **244 字节**（含首字节回复码），以标准 Base64 返回 `reply_b64`。
   - `timeout_ms`：默认 **10000 ms（10 秒）**，客户端硬夹紧至 **`[1000, 30000]` ms**；超时返回 `timeout`，及时清理挂起状态不卡死后续同步。
   - 单设备同时仅允许一条通用命令在途，并发第二条返回 `busy`。
7. **幂等防重（`command_id`）与超时登记时机**：
   - 每条命令必填 `command_id`（`^[A-Za-z0-9._:-]{8,64}$`）。
   - **登记时机（硬规则）**：客户端先在调用原生写入前持久化占位，只在确定未写出时释放。最迟在 **BLE ATT 写入确认（收到 ATT Write Response，或帧已实际交给蓝牙栈发出）的瞬间**即将该 `command_id` 持久化记入防重表：`expect_reply=false` 的命令收到 ATT Write Response 即直接记为 `ok`（不停留在 `sent_unknown`）；`expect_reply=true` 的命令先记为 `sent_unknown`，收到合法回复后更新为 `ok` 并可缓存回复元数据。前置校验失败（如 `opcode_forbidden`、`device_not_connected`）或用户点击「取消」时未发生 BLE 写入，不记为已下发。
   - 客户端按账号/服务器隔离维护近期已执行 `command_id` 去重表（至少保留最近 200 条或 24 小时）：
     - 已收到回复（`ok`）的同 `command_id` 再次到达时，**绝不二次写入 BLE**，返回 `duplicate_command`（或带 `"deduplicated": true` 的缓存结果）；
     - 若上次写入已确认但等待回复超时（`sent_unknown`），随后同 `command_id` 重试到达时，**同样绝不二次写入 BLE**，返回 `duplicate_command` 且明确标明「命令已发出、执行结果未知」（如 `message` 说明及可选状态 `sent_unknown`），由上层先核查设备状态，确需再操作则生成新的 `command_id`；
     - 仍在执行中的同 `command_id` 返回 `busy`；
     - 用户点击「取消」时未真正写入设备，服务端重试须生成新的 `command_id`。
8. **全量审计写入设备日志（`POST /api/device-log`）**：
   - 沿用现有 `DeviceLog.kt` / `DeviceLog.swift` 规范：**`src` 必须使用安装级唯一标识 `"app:<install_id>"`**（严禁写死 `"app"`，以免多台手机上报时因 `(device, src, seq)` 主键冲突互相覆盖），`seq` 使用本安装单调递增毫秒时间戳（跨重启单调增）。
   - 每次调用（成功、取消、拦截、未连接、超时、去重或错误）均向 `POST /api/device-log?device=<url-encoded-device>` 上报 JSON 数组中的一条事件，`data.kind` 固定为 `"device_command"`，**命令类别字段命名为 `data.command_kind`**（`"confirm" | "silent"`，绝不与 `data.kind` 重名冲突），附带 `command_id`、`op`（如 `"0x40"`）、`payload_len`、`outcome`（`"ok" | "cancelled" | "rejected_opcode" | "not_connected" | "not_supported" | "timeout" | "duplicate" | "busy" | "error"`；其中等回复超时时日志 `outcome` 统一记 `"timeout"`，防重表内部保留 `"sent_unknown"` 供后续同 `command_id` 重试返回 `duplicate_command`）、`reply_len`（可选）、`duration_ms`、`error`（可选短码）。不记录原始 payload 内容。

   `POST /api/device-log?device=LR-N6-2022-A1B2` 请求体示例：
   ```json
   [
     {
       "src": "app:a1b2c3d4",
       "seq": 1798740000123,
       "at": 1798740000123,
       "data": {
         "kind": "device_command",
         "command_id": "cmd-20270101-0001",
         "op": "0x40",
         "command_kind": "confirm",
         "payload_len": 3,
         "outcome": "ok",
         "reply_len": 2,
         "duration_ms": 142
       }
     }
   ]
   ```

#### 通用命令请求 / 响应模型

```json
// Request (via AllDayRecBridge method "device_command")
{
  "command_id": "cmd-20270101-0001",
  "device": "LR-N6-2022-A1B2",
  "op": 64,
  "payload_b64": "AQID",
  "expect_reply": true,
  "timeout_ms": 10000,
  "kind": "confirm",
  "title": "切换录音模式",
  "body": "将设备离线模式调整为高灵敏度，更改立即生效。",
  "confirm_label": "切换",
  "cancel_label": "取消"
}

// Success Response
{
  "ok": true,
  "result": {
    "command_id": "cmd-20270101-0001",
    "device": "LR-N6-2022-A1B2",
    "op": 64,
    "reply_b64": "wAA=",
    "deduplicated": false,
    "duration_ms": 142
  }
}

// Rejected Example
{
  "ok": false,
  "error": {
    "code": "opcode_forbidden",
    "message": "Opcode 0x04 is outside the allowed range 0x30-0x7F"
  }
}
```

- `device` 字段可选：省略时作用于当前已绑定的 LR 设备；若显式传入，必须与当前已连接的 LR 设备完整名一致，否则返回 `device_not_connected`。
- `op` 必须为 JSON 整数 `48..127`（`0x30..0x7F`），拒绝字符串格式以避免进制歧义。

### 5.3 FORMAT 的兼容扩展

`firmware/devkit/src/lr_store.c` 的 `time_read` 在 TIME 偏移 49–52 给出 `card_kb = lr_sd_sectors / 2`。App 用当前值生成请求。设备页对空白卡发普通帧，对已挂载卡在确认后发强制帧。固件在存储独占期间复核容量，SD 还要核对重新探测的 CID。内置 NAND / NOR 通过介质日志的删除记录清空目录，不保证物理覆写。

| CTRL 帧（多字节整数均小端） | 长度 | 语义 |
|---|---|---|
| `[0x09, card_kb:u32]` | 5 B | 旧格式，仅允许空白卡。旧 App 对新固件仍走此路径 |
| `[0x09, card_kb:u32, 0x01]` | 6 B | 用户已确认强制格式化。只由 App 在 `force:true` 且本次原生确认后生成，末字节固定 `0x01` |
| `[0x89, total_kb:u32, status:i8]` | 6 B | 沿用 `reply` 布局，偏移 5 按有符号字节解析，0 成功，负数失败 |

- 新固件只接受上述两种请求，其他长度、标志或非零写偏移拒绝，不格式化。App 在确认前读当前设备 TIME，容量须为正，确认后复核设备和容量。固件在独占存储时重新探测并核对容量。强制只解除已有文件系统限制，不能略过介质、容量或 I/O 校验。容量相同不能证明是同一张卡，发现换卡须取消。
- 强制操作先停止同步读流、停止录音写入并关闭文件，取得存储独占权后再格式化。停止失败不得擦除。SD、NAND、NOR 分别实现强制分支，保留普通请求保护。重挂载并刷新状态成功后才回成功，App 重读 TIME 和目录，清除失效的设备文件进度，恢复可录音和同步状态，保留手机待上传副本。
- **旧固件会忽略第六字节**，空白卡仍可能按原流程成功。已有文件系统返回 `-EEXIST`（−17，`0xEF`），旧 `nand_card.c`、`nor_card.c` 的 `format_sd_card` 也固定拒绝。强制请求遇此回复提示「请先升级录音设备固件，再重新确认格式化」，不自动升级或重发。普通请求遇此码仅提示已有文件系统。
- `-EINVAL`（−22）表示参数或容量错误，`-ENODEV`（−19）无介质，`-EIO`（−5）格式化或挂载失败。保持原生等待 180 秒，超时按已发送、结果未知处理，先重读状态。不得用 ATT 写入成功代替 `0x89` 成功。

---

## 6. 并发开发速查表

| 模块 | 关键标识符 / 路径 | 必须守住的红线 |
|---|---|---|
| mDNS 发现 | `_alldayrec._tcp`，TXT: `v="1"`, `server_id`, `name`；iOS `NSBonjourServices` | TXT 严禁放 token / 个人隐私；只发现地址不自动登录 |
| 换 IP 验真 | `POST /api/pair/verify`（`nonce`, `key_id`, `server_id` → `proof`） | 验真通过前绝不发 token 或录音；HMAC 恒定时间比对 |
| 局域网配对 | `POST /api/pair/request`、`GET /api/pair/status/{id}`（`X-Pair-Secret`）、`GET /api/pair/requests`、`POST /approve` & `/reject` | 2 分钟失效、限流、6 位核对码只核对不输入、拒代理头、公网默认关、多租户归批准者、`token` 仅领一次 |
| 固定跳转页 | 中文 `https://alldayrec.suyiiyii.top/start`；英文 `https://suyiiyii.github.io/alldayrec/en/start` | 二维码保持 `<server>/?token=<token>` 向后兼容 |
| 动态配置 | `GET /api/client-config` 新增 `server_id`, `server_name`, `me_entries`, `settings_entries`, `app_update_notice` | `path` 严守同源相对路径；缺字段/未知值静默兼容；更新提示可关闭绝不强制退出 |
| 界面与参数 | `tabs`、`me_items`、`settings_items`、`audio_retention_options`、`ui_mode`、`fullscreen_web`、`capture_upload` | 原生入口不可遮挡，失败退回 App。参数也随 `/api/chunks` 成功响应下发 |
| WebView 桥 | `AllDayRecBridge` + `__alldayrecBridgeReply`，方法及动作见 §3.4 | 先查 `capabilities`，仅当前同源顶层文档可调用。录音豆启停必须本人点击 |
| BLE 命名 | `Ble.kt`, `Ble.swift`, `find_recorders_page.dart`, `add_recorder_page.dart` | 正则支持多连字符型号（如 `LR-N6-2022-XXXX`）；已确认完整名优先，歧义未消除按外设标识分行且暂不按名绑定；固件长型号名须用广播缩写（≤ 8 B）+ 扫描响应全名 |
| 未知状态透传 | `POST /api/device-status`：`raw_time_b64`, `time_extra_b64`, `raw_adv_b64`, `adv_extra_b64`, `raw_extra` | 基于 59 B `TIME` 与 3 B `0xFFFF` 基线无损透传 |
| LR 板控制 | `device_action` 与 `device_command` 分流，`action_prompts` 统一确认 | 原始只放行 `0x30–0x7F`，回复 `0xB0–0xFF`。原生动作独占同步通道，强制格式化见 §5.3。防重、超时、审计、不补发 |
