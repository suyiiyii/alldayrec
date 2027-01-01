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
| 录音设备归属 | §7 同服裁决、§8 原生接入、§9 受管 LR | 先取操作许可，再配对。换址、重配、清配对均不释放归属 |
| MCUboot/SMP OTA | §10 线协议、共享向量 `docs/test-vectors/mcumgr_smp_v1.json`、`/api/firmware*` 双通道 | 仓内纯代码实现零新增第三方依赖；按 GATT 自动路由且禁跨通道刷机（`transportMismatch`）；默认 `confirm:false` Test 模式由新固件自确认 |

---

## 7. 录音设备归属与操作许可 v1

**目标契约，尚未上线。** 1.10.0 冻结前，服务端实现同服裁决，Android 和 iOS 实现 §7–9 全部客户端行为。§9 的签发服务和受管固件可在冻结后启用，无需再发 App。下文的「配对」指录音设备与手机的 BLE 配对，§1 的手机登录不能代替设备授权。§0 的缺省规则对本功能意味着「没有新增授权」。安全约束见 [SECURITY](SECURITY.md)。

### 7.1 身份、记录与冲突

认证后的 `GET /api/client-config` 增加可选顶层对象 `recorder_ownership`，由认证层生成，不能由租户配置覆盖。示例为单人自部署、尚未启用硬件签发的实例。

```json
{
  "recorder_ownership": {
    "ownership_version": 1,
    "instance_id": "example_instance",
    "tenant_uid": "example_tenant",
    "subject_id": "example_owner",
    "credential_id": null,
    "permissions": ["use", "manage"],
    "protocol_versions": []
  }
}
```

- ID 为区分大小写的 `[A-Za-z0-9_-]{1,64}`。实例、租户及主体 ID 持久、不可回收，重建同名租户必须换 ID。实例身份由首次可信配置固定，保留服务基路径，换址先按 §1.2 验真。发现用的 `server_id`、域名相同均不足以证明实例相同。
- `principal = (instance_id, tenant_uid, subject_id)`。服务端从当前认证结果映射稳定主体，插件按提供方与稳定 subject 映射。单人租户可显式配置唯一主体。多人共用一枚旧 token 无法区分个人，须明确配置为共享租户主体，不能默认授予个人管理权。无法解析主体即拒绝。换证不换主体，`credential_id` 仅在认证层能区分凭据时返回 ID，否则为 null。权限 `use` 与 `manage` 分别允许使用和管理，互不隐含。每次请求重新计算。
- 租户记录为 `{family,device_ref,device_name,hardware_id,identity_level,owner_subject,shared_scope,owner_epoch,min_protocol}`。所有者 `owner_subject` 是含 `instance_id,tenant_uid,subject_id` 的对象，`shared_scope` 只取 `private`（默认）或 `tenant`（原主明确授权当前租户内有 use 权限的主体使用）。禁止跨租户共享。实例级唯一索引只保存裁决所需的设备键、归属引用、代次、最低协议与互斥状态，不跨库查音频。索引与租户记录更新必须原子可见，不一致时冻结流转。
- `family` 为 `lr` 或 `bean`。`device_ref` 为实例生成的稳定 ID，归属键为 `(instance_id,family,device_ref)`。旧 LR 和 D3200 均为 `identity_level=legacy`，`hardware_id=null`，以 §4 确认的完整 `device_name` 作实例内唯一候选索引。首次登记须现场核对。多候选、同名碰撞、既有引用与名字不符均停止，保留分行，不按信号强度或地址另建记录。受管板 `identity_level=verified`，`hardware_id` 为 §9 的 `device_key_id`，另设实例内唯一约束。升级须核对原记录并原位绑定硬件键，不另起时间轴。MAC、系统外设 ID、配对位、序列号、上传来源和历史日志都不能确权。
- `owner_epoch` 为 u32，从 0 起，每次认领和释放成功各加一，不回绕。保留释放后的空归属记录。换机、共享变化、换址和配对修复不改代次。`min_protocol` 为 0 或 1，升到 1 后在板、服务端与手机持久化，取各方最高值。退出清会话，不得把已受管设备当旧板重新登记。

| 查询 `state` | 证据 | 下一步 |
|---|---|---|
| `unowned` | 明确释放完成或可信初始化已核实空归属 | 现场确认后申请认领 |
| `owned_by_me` | 当前 principal 等于原主 | 按权限使用或管理 |
| `shared_with_me` | 同租户显式共享且有 use | 可接力，不可再分享、清配对或释放 |
| `owned_by_other` | 有原主且不满足以上条件 | 提示需原主释放，不返回他人信息 |
| `unknown` | 无记录、歧义、证据不足或转让中 | 停止自动操作，补证或查原请求结果 |

**未知不等于可认领。** 在可信管理端核对目标和介质后，才可为无记录旧板建立空归属记录。要求原主明确释放的可信交接证明，或现场物理清配对后人工确认并核验残余录音已处理。旧 LR 的 `LR_BOUND=0`、D3200 厂商位和客户端自报均不能单独证明。已有原主时即使长按也不能走此入口。受管板必须走 §9 的可信初始化。管理端与手机申请共用唯一索引，冲突不得覆盖。初始化或转让时，可信管理端将现场核实的接收主体和设备、代次一起登记为一次性认领授权。claim 须匹配该授权，提交成功即消费。该管理步骤可在服务端本机执行，无需向手机开放改写归属的接口。

### 7.2 HTTP 请求与响应

以下均为认证基路径下 `POST /api/recorder-ownership/<操作>`，原生使用当前完整授权的 Bearer，禁止重定向、Cookie 代办、MCP 和仅上传凭据。请求和响应为 UTF-8 JSON 对象，响应含 `Cache-Control: no-store`。以下字段除标明可选外必填。整数不接受布尔、浮点或数字字符串。二进制在 JSON 中统一用无填充 [Base64url](https://www.rfc-editor.org/rfc/rfc4648.html#section-5)。版本 1 忽略无关响应扩展，缺必填、未知决定或枚举一律拒绝。

**共同请求**见下例。服务端核对前三个身份 ID，不能按请求切租户或指定他人为原主。`install_id` 为本安装随机 ID，`session_id` 每次登录、换服、启动恢复重新随机生成。两者及 `request_id` 均为 16 个随机字节编码。一个业务动作从申请到查结果沿用同一请求号。查询、续期和新动作各用新号。

```json
{
  "ownership_version": 1,
  "instance_id": "example_instance",
  "tenant_uid": "example_tenant",
  "subject_id": "example_owner",
  "install_id": "AAAAAAAAAAAAAAAAAAAAAA",
  "session_id": "BBBBBBBBBBBBBBBBBBBBBA",
  "request_id": "CCCCCCCCCCCCCCCCCCCCCQ"
}
```

**目标**为平铺字段 `family,device_name,device_ref,hardware_id`，query 可用 null 表示未知的 device_ref 或 hardware_id。其他操作使用记录值，旧板的 hardware_id 始终为 null。**前置条件**为目标加 `owner_epoch`，必须与查询结果完全一致。目标、代次和动作均由服务端核对，返回同名字段时类型不变。**许可引用**为 `lease_id,action` 加前置条件。下表仅列共同请求之外的字段。

| 操作 | 增加的请求字段 | 成功效果或额外响应 |
|---|---|---|
| `query` | 目标 | 返回下述视图，无写入、不发许可 |
| `claim` | 前置条件、`confirmed:true` | 仅 manage 且 unowned 并有 §7.1 认领授权，预约 `claim`，默认 private |
| `share` | 前置条件、`shared_scope` | 仅原主 manage，无在途许可时原子替换共享范围并返回视图 |
| `lease` | 前置条件、`action` | 只接受 `connect`、`repair`（本人或共享者 use）、`board_clear`（原主 manage，另需 `confirmed:true,previous_lease_id`） |
| `renew` | 前置条件、当前 `lease_id` | 仅已提交且仍有效的使用会话，重新核权，动作 `renew`，同一链路换发新许可 |
| `release` | 前置条件、`confirmed:true`、`media` 为 `cleared` 或 `replaced` | 仅原主 manage，核验 §8.3 后预约 `release`。成功提交才释放 |
| `grant` | 许可引用、`hello,challenge`（§9 完整消息体） | 仅受管板，返回 `grant` 与无填充 Base64url 的 `board_key`（32 B，见 §9.3）。每份许可仅签一份挑战 |
| `commit` | 许可引用、`outcome`，受管成功另带 `result` | `ok` 提交、`cancelled` 仅限确定未执行、`uncertain` 冻结待核。返回视图 |
| `result` | 原请求号，无附加字段 | 返回该请求当前状态与视图，不重发指令 |
| `close` | 当前许可引用及对应原请求号 | 手机停止重连、断开后交还使用许可，保留配对与归属 |

**共同响应**为 HTTP 200，`{ownership_version:1,request_id,action,decision,reason}`。lease 的 action 取申请值，grant、commit、result、close 回显原许可动作，其余取操作名。decision 为 `ok`（查询、共享或关闭成功）、`permitted`（已预约）、`committed`、`cancelled`、`uncertain` 或 `expired`。reason 成功为 null，未决为 `verify_required`，过期为 `lease_expired`。result 只查许可事务，返回当前决定（已关闭返回 ok）和视图，不返回授权材料。所有响应都核对请求与当前会话。

- 视图为顶层 `state` 及 `record`。本人返回 §7.1 记录，共享者省略 owner_subject，空归属的 owner_subject 为 null。unknown 和 owned_by_other 返回 null 记录，无他户 ID、代次、别名或活动信息。本人有未决事务时仅允许按原号核查。
- claim、lease、renew、release 预约成功及 grant 返回 `decision="permitted"`、目标、`owner_epoch,min_protocol,lease_id,server_time,expires_at`。lease_id 为服务端随机 16 字节编码。时间为 Unix 秒整数，固定有效期 300 秒，含握手时间。手机以请求发出时的单调时钟加两时间之差设上界，重试不延长。使用许可（connect、repair、renew）提交后沿用原截止时间，剩 120 秒发起续期，续期提交前旧截止仍生效。其余许可一次性消耗。
- 失败为 `{decision:"deny",reason,request_id}`，无法解析请求号时为 null。400 `invalid_request`，401 `unauthenticated`，403 `forbidden`，404 `request_not_found`，409 `unknown_device / owner_conflict / stale_epoch / busy / request_conflict / verify_required`，410 `lease_expired`，422 `invalid_proof`，501 `unsupported_version`，503 `unavailable`。跨主体查请求同不存在。HTTP 超时 10 秒，无可信响应不视为许可或成功。

例如，申请旧板重配时在共同请求中加入以下字段。服务端成功预约后回第二个对象。commit 仍用同一请求号和目标，补上返回的 lease_id 和执行结果 `outcome`。

```json
{
  "family":"lr", "device_name":"LR-R2C-A1B2", "device_ref":"example_board",
  "hardware_id":null, "owner_epoch":3, "action":"repair"
}
```

```json
{
  "ownership_version":1, "request_id":"CCCCCCCCCCCCCCCCCCCCCQ",
  "action":"repair", "decision":"permitted", "reason":null,
  "family":"lr", "device_name":"LR-R2C-A1B2", "device_ref":"example_board",
  "hardware_id":null, "owner_epoch":3, "min_protocol":0,
  "lease_id":"DDDDDDDDDDDDDDDDDDDDDA", "server_time":1800000000, "expires_at":1800000300
}
```

### 7.3 原子性和恢复

1. 服务端按设备串行比较并更新。许可绑定 principal、当前认证上下文（含可用的 credential_id）、安装、会话、目标、代次、动作与请求号。再次核验权限、撤销、代次和期限后才能签发或提交。不可把 connect 升为清除或释放。两个手机同时申请最多一个成功。对端占线时先在对端暂停重连并交还，不能抢断。
2. 仅当前会话可在使用许可内串行申请 renew 或 board_clear，携带旧 `lease_id`（board_clear 用 `previous_lease_id`）。新许可提交时替换旧许可，board_clear 结束连接。release 和 claim 要求无活动许可，release 前先停流并交还。撤销后拒绝续期及新动作，未确认断开前保留排他至旧许可到期。服务端重启不能丢失互斥与未决记录。
3. 同一 principal 与安装下，一个请求号只绑定一次申请。各阶段按请求号和操作名防重。先鉴权，写请求同内容重试返回原结果及原期限，不重复增代次或签发。异内容复用报 request_conflict，终态不可覆盖。仅 result 可由同主体同安装的新会话查旧号，不转移许可。写出后失联先查 result，仅在原会话、原许可仍有效且结果未提交时原样重交回执，不重做硬件动作。使用许可过期停用。受管 claim、release 一旦签发或 board_clear 许可已发且可能执行，不接受客户端单方取消。无确定结果至到期则保持 uncertain，直至可信管理端核对板端持久状态与原请求再完成或撤销，不能靠超时开放下一户。

## 8. 手机接入与配对恢复

### 8.1 所有入口共用的顺序

1. **清旧意图。** Android `MainActivity.kt` / `Ble.kt`、iOS `Recorder.swift` / `Ble.swift` 在首次启动及后台恢复入口先废弃旧 `bindPending`、`bindForce` 及未完成选择，不执行 `forgetOthers`。保存上次有效来源、`bleKicked`、镜像和待传队列。不能辨认上次有效选择时要求重选。Flutter `add_recorder_page.dart` 删除强绑按钮，原生拒绝旧强绑请求 `bind(force:true)`。永不为添加或修复发送单字节 `0x05`。
2. **扫描与裁决。** 添加、重新添加、后台/系统恢复、自动重连、快捷入口、切源、附近查找、网页、调试、升级后重连均须在原生层校验当前身份、扫描目标、query 与许可。忙碌提示在原机暂停，证据缺失先重扫。此前不得停旧源、写入新偏好、删 bond、主动连目标、发起配对或订阅音频。系统已恢复的链路先隔离，丢弃早到通知，未获准即断开。
3. **仅按许可接入。** 旧板 claim 只提交登记，受管 claim 按 §9 登记后断开，两者都另取 connect。新 LR 连接发现特征后按 §9 分流。旧 LR 仅在 connect 或 repair 许可下走原有加密配对，先核验设备再提交。受管 LR 还需 §9 的成功回执。未成功提交使用许可前不得切源、订阅 DATA/LIVE、同步、读录音或发业务命令。提交成功后才持久化选择，恢复同户进度并检查录音是否恢复。续期只延长同一使用会话。
4. **持续复核。** 使用许可仅覆盖同户正常采集、同步、按既有确认规则回收已传文件和 §2–5 已允许的操作，仍需原动作权限、互斥和确认。board_clear 另取许可。退出、换账号、换目标、撤销或过期立即禁止新 I/O，停订阅、断开、清临时材料，丢弃迟到回调。已发出且无法取消的动作记结果未知。断线重连重新取许可，保留合法旧队列。原生拒绝时桥接返回 `permission_denied`，不透露他户信息。

**兼容矩阵**

| 条件 | 行为 |
|---|---|
| 旧服务端无归属协议 | 不新增绑定、不重配、不清人。仅限从未见过 v1 且本次认证配置成功、确实无能力块。只允许升级前已核实的原账号、原服、原安装、同一旧设备且配对仍有效的既有使用路径，保留本机录音和队列。无法确认则停止设备接入，提示升级服务端 |
| 已见 v1 后字段消失、接口 404、认证失败、离线或回包非法 | 不回旧路径。断网时原会话最多用到许可截止，明确拒绝立即停止。手机离线采集和本地保存不依赖新许可 |
| v1 服务端与旧 LR | 不新增任何必需的固件字段、操作码或特征写入。按 §7 核权，保留原 GATT 流程。无记录走 unknown |
| D3200（bean） | 同服同样检查，BeanLink 在许可内建立厂商会话，commit 后才能订阅音频、快传、同步与清理。保留 §3.4 点击要求。不写 LR 帧、不改厂商绑定、不支持 board_clear。约束只在本 App，不能阻止其他实例或厂商客户端连接 |
| 受管 LR 与旧 App、未启用签发的服务端或未知协议版本 | 不开放受保护功能。提示需要兼容的 App 或服务端，禁止静默退回旧协议 |

### 8.2 换机、换址与单边失配

- 同人或显式共享范围内的手机可双向接力，默认保留其他手机配对。旧板名额有限，无法确认剩余名额时不自动新增配对，提示可能挤掉旧记录，用户明确选择后才普通配对。暂停本机重连只交还许可。
- R2C 全清配对时轮换静态随机地址高 4 字节，低 2 字节固定，`LR-R2C-XXXX` 和 §4 后缀校验不变。地址及 iOS 外设标识仅为定位符。物理操作仍是**单键长按 10 秒**，只清板端配对并换址，绝不清原音、改归属、降低保护级别或免除转让提醒。
- iOS `Ble.swift` 前台失联后短扫 5–10 秒，唯一同完整名、`LR_BOUND=0` 的新定位符可提示「一键重新配对」。`peerRemovedPairingInformation` 仅表示配对失效。用户点击后对原 device_ref 重查、取得 repair 许可，受管板还要匹配硬件键。成功后仅更新定位符，保留 owner_epoch、队列和旧录音映射。无匹配、歧义或失败不循环抢连，旧固件保留系统设置中忽略设备的指引。
- Android `Dfu.kt` 按 `00001530` 服务 UUID 兜底发现 bootloader 只用于已授权的升级流程。非 LR 名的引导设备、DFU 地址和同名广播都不能创建或替换归属。升级后按原引用重新验权。

### 8.3 移除、清配对和转让

| 操作 | 可观察的结果 | 归属 |
|---|---|---|
| `local_remove` | 仅本机停重连、断开、清本机选择，尽力交还许可。离线可做。不写板、不清系统密钥、不删录音或队列 | 不变 |
| `board_clear` | 仅当前连接的原主按 §2.6 确认后，用专用许可向加密 LR 发 CTRL `[0x05,0x01]`，清全部手机配对。§3.4 的 unbind 映射到此动作，网页 accepted 仅表示接手 | 不变，录音留在板上 |
| `release` | 原主在可信管理流程明确发起并确认转让，按下述顺序完成。独立于网页 unbind、掉配对和本机移除 | 成功提交后才变为 unowned |

旧固件 `lr_store.c` 先回 `[0x85,count:u32LE]` 再清配对，count 是清除前数量。必须收到对应回包并在断开后重新扫描，现场核实同一唯一目标已无配对位，才能显示「板端已确认清除（兼容模式）」。此证据不能证明身份或授权转让。受管板以 §9 验签通过的持久清除回执为准。成功提交 board_clear 后同时执行本机移除。只收到 ATT 成功、普通断线、目标不明或 CTRL 发出后 30 秒内未核实，一律显示「板端待确认」，记 uncertain，不补发、不偷偷改成本机移除。

转让时先提示「解除配对不会清除录音」，展示未传数量或未知风险，让原主同步或明确放弃未传部分。停止采集与旧流，在原授权下独立确认清理或更换介质，核实无残留、无新写入及旧配对已处理，再交还使用许可。§5.3 格式化不保证物理覆写。管理端须记录原主对目标、代次、清理结果和交接边界的复核，期间若有新使用许可则作废复核，不能只信请求的 media。无法确保隔离时保持转让未完成。旧板 release 只在服务端提交，受管板另按 §9 清除板端归属后提交。跨实例无共同裁决者，新实例仍须核验交接，不能自动继承旧服记录。

新户从本次交接后建立新的来源映射、时间下界、镜像、游标与 coverage。A → B → A 也不按旧 first_bind 捞取中间一任的文件。跨界分段、时间不可信或归属不明的数据隔离，不上传、不确认、不清理。旧队列只向核实过的原户补传。凭据作废不清配对，无法复核原户时保留并暂停队列。这里不更换登录凭据体系，不迁移历史队列。

## 9. 受管 LR 原生验权 v2 与 v1 兼容

**1.10.0 主线为 `protocol_version = 2`。** 这节定义手机和板的目标契约。服务端只在手机取证时参与。v2 板的接入和现场重绑以下列规则为准，覆盖 §7–8 的在线许可、个人共享与转让流程。每次 BLE 连接都能离线完成，无需 query、lease、grant、commit 或 300 秒续期。§7 的服务端数据隔离、原户补传边界不变，离线认主不能改写服务端旧归属、历史或手机待传文件。§9.1–9.4 仅供已按 v1 初始化的设备兼容。

### 9.A 发现和取证

- §7.1 的 `ownership_version` 仍为 1。`GET /api/client-config` 的 `recorder_ownership` 块默认含 `protocol_versions: [2]` 和 `certificate_endpoint: "/api/recorder-ownership/certificate"`。有 v1 签发键时为 `[1, 2]` 并保留 `issuer_key`。v2 不需要有线预置该键。版本按整数成员判断，与证书版本及 API 版本独立。
- 沿用 §9.1 的广播 bit5、bit6、两条完整 UUID 和特征权限。先发现，再在 AUTH 开指示。已知 v2 或新受管板从 v2 HELLO 开始，只有明确初始化为 v1 的板走 v1。已见 v2 要持久记住最低版本。缺证、超时、版本错误、特征不全、发现失败或历史记录冲突均停止，不能降级。仅完整发现且两特征都不存在、无受管要求的旧 LR，以及 D3200，继续走原路径。
- 每台手机按可信实例、租户隔离持久 Ed25519 密钥对 `(phone_priv, phone_pub)`，私钥留在本机安全存储。首次登录或缺证时通过已验真的 HTTPS 向同一服务基路径 POST 上述端点。要求有 `use` 的租户 Bearer 凭据，不接受匿名、仅 cookie、上传或 MCP 凭据。JSON 仅含 `phone_pub`（32 B 原始公钥），不接受客户端指定租户。所有二进制 JSON 值均为规范无填充 Base64url。
- 成功返回 HTTP 200、`Cache-Control: no-store` 和 JSON 字段 `ok=true, protocol_version=2, cert_version=1, tenant_id, tenant_id_hash, tenant_root_pub, phone_pub, issued_at, expires_at, cert`。`tenant_id` 是认证所得持久 `tenant_uid`，不是显示名。时间为 Unix 整秒。手机核对版本、当前租户、自己的公钥、全部证书字段及签名后安全缓存证书。断网时只使用当前登录身份对应的有效缓存，退出或切户停止原会话。非法请求 400，缺凭据 401，权限不足 403，存储不可用 503。
- 每租户独立生成一次 Ed25519 根。归属库旁的 `<库名>.roots/<tenant_id_hash 小写十六进制>.key` 仅服务账号可读写，归属库固定公钥。两者一起备份、恢复。已固定的私钥丢失或不匹配时停止签发，不能自动换根。离线板不会即时收到服务端撤销，已发证书在有效期内仍可能可用。根轮换按异主处理，须先回传需保留的录音。

### 9.B 证书和帧

所有整数为无符号小端，`bN` 为 N 个原始字节，无填充、无 ASN.1。签名用纯 [Ed25519](https://www.rfc-editor.org/rfc/rfc8032.html#section-5.1)，ASCII 前缀与原始字节直接拼接，不含引号、终止符、帧头或 JSON。切片右端不含。

| 证书偏移 | 字段 | 值 |
|---|---|---|
| 0 | `cert_version:u8` | 1 |
| 1 | `tenant_id_hash:b32` | SHA-256(tenant_uid UTF-8) |
| 33 | `tenant_root_pub:b32` | 租户根公钥 |
| 65 | `phone_pub:b32` | 手机公钥 |
| 97 | `issued_at:u64` | 签发秒 |
| 105 | `expires_at:u64` | issued_at + 100 × 365 × 86400，不能截成 32 位 |
| 113 | `cert_sig:b64` | 根签名，至此共 177 B |

每个 ATT 值为 `[protocol_version:u8=2, type:u8, offset:u16, total:u16, data...]`。total 必须等于下表消息体长度。offset 从零开始，每片取剩余与 14 的较小值，含头最多 20 B，大 MTU 也不变。逐片等 Write Response 或 Indication 确认，每链路一轮、每方向单消息在途。仅按下表顺序，ERROR 可提前终止。错序、重复、空片、跨版本、类型或长度变化、尾随数据均清缓冲并拒绝。HELLO 整帧为 `02 01 00 00 01 00 00`，CERT_PROOF 共 18 片。

| type 与方向 | 消息体 | 字节数 |
|---|---|---|
| `01 HELLO` 手机 → AUTH | `flags:u8`，必须为 0 | 1 |
| `02 CHALLENGE` 板 → AUTH | `capabilities:u8, bean_state:u8, board_nonce:b32` | 34 |
| `03 CERT_PROOF` 手机 → AUTH | `cert:b177, proof_sig:b64` | 241 |
| `04 READY` 板 → AUTH | `ready_flags:u8, link_nonce:b32` | 33 |
| `05 PROVE_SECURE` 手机 → AUTH_SECURE | `secure_sig:b64`，仅加密写 | 64 |
| `06 RESULT` 板 → AUTH | `status:u8=0, outcome:u8`，加密指示 | 2 |
| `07 ERROR` 板 → AUTH | `status:u8, failed_type:u8` | 2 |

`H(cert) = SHA-256(cert)`，输入是本轮完整的 177 B 原始证书（含 cert_sig）。32 B 摘要只参与签名，不上链路。手机两次签名使用同一份证书。板端从收到的 03 计算摘要，验签通过后将摘要和 phone_pub 一起保留在本连接，05 必须用这对值验签。即便公钥相同也不能替换证书。

```text
cert_sig   = Sign(tenant_root_priv, "LR2/CERT"  || cert[0:113])
proof_sig  = Sign(phone_priv,       "LR2/PROOF" || CHALLENGE || H(cert))
secure_sig = Sign(phone_priv,       "LR2/SEC"   || CHALLENGE || READY || H(cert))
```

### 9.C 每次连接的顺序与拒绝条件

1. **开始。** capabilities 的 bit0 必须为 1（支持 v2），ready_flags 的 bit0 为 erase_required，两者其余位为零。bean_state 取下表的 0、1、2。板为每轮每条连接独立生成两个 32 B 加密随机数，禁止复用。广播和明文 CHALLENGE 不得披露租户哈希、锚点或公钥。手机的 03 含公开证书，在首次未加密连接上可能被观察和关联。所有握手材料禁止进入日志、网页、状态透传和通用命令通道。
2. **验书、验持钥、比锚点。** 板核对证书尺寸、版本、固定期限、根签名和本轮 proof_sig。签发、验签均拒绝非规范、非曲线点和小阶公钥。可信时钟要求 `issued_at ≤ now < expires_at`，无可信 RTC 的板只能校验签名和期限差，不采信未授权的 TIME，手机仍须检查绝对时间。锚点是 `(tenant_id_hash, tenant_root_pub)`，两项相等才是同主。前者区分同服不同户，后者区分跨实例同名租户或换根。不同手机公钥和续签时间不影响归属。嵌入的根只证明证书自洽，BOUND 必须再匹配已存锚点。坏证、坏签名或重放返回 `ERROR(5,3)`，有效异主连 BOUND 返回 `ERROR(8,3)`。均拒配、不占槽、不清盘。
3. **仅放行配对。** 通过 03 后才按表发 READY，仅对本连接开放 BLE LE Secure Connections（LESC）加密配对。已有 bond 或系统提前加密也不跳步。手机遇到 erase_required=1 必须提示旧录音将永久删除，确认现场目标与转让意图后才继续，取消即断开。板只接受同一加密连接的 05，按 03 的 phone_pub 和本轮原始 CHALLENGE、READY 验签并消费挑战。明文拒绝 `ERROR(7,5)`，签名或 link_nonce 不符拒绝 `ERROR(5,5)`。失败不保留新配对。
4. **开放业务。** 仅在 05 成功、下表持久操作全部完成并在加密连接返回成功 RESULT 后开放业务。手机核对 outcome 与状态、erase_required 一致才允许时间设置、音频读取、订阅、控制和同步。只授权本连接，断线、加密丢失、重启均收回。每片 5 秒，从 HELLO 到完成 05 最多 60 秒。超时或错误停止并断开，清临时授权。擦除一旦提交不受握手超时或断链取消，结果丢失时重新验权，禁止自动重复重置。
5. **安全边界。** 05 绑定两次随机数和本次握手内容，结合板端同连接检查拒绝重放和内容篡改。签名输入不含 BLE 链路密钥或板端身份证明，不能单独证明物理对端或阻止透明中继。需要主动中间人防护时须使用具备身份认证的 LESC 配对方式，[Just Works 属未认证配对](https://www.bluetooth.com/wp-content/uploads/Files/Specification/HTML/Core-61/out/en/host/security-manager-specification.html)。首次认主和重绑必须在现场控制目标设备。

### 9.D 延迟异主清盘

| bean_state | 有效证书与原锚点 | erase_required | 05 验证后的操作与 outcome |
|---|---|---|---|
| 0 UNBOUND | 无锚点，仅限已知空白介质 | 0 | 写锚点，1 claimed |
| 1 BOUND | 相同 | 0 | 不改锚点，0 authorized |
| 1 BOUND | 任一不同 | 无 READY | 在 03 拒绝，维持原状 |
| 2 REBIND_PENDING | 相同 | 0 | 原样保留全部录音与索引，恢复回传，2 rebound_same_tenant_preserved |
| 2 REBIND_PENDING | 任一不同 | 1 | 先完成整盘擦除再写新锚点，3 rebound_new_tenant_wiped |

成功后状态均为 BOUND。长按 10 秒立即收回业务与在途挑战，持久转入 REBIND_PENDING，清 BLE 配对槽、轮换地址高 4 B，保留原锚点和外部 Flash 全部录音。重复长按不清盘，未完成重绑前禁止读取。并发认领或重绑只允许一轮提交，状态变化作废旧挑战。锚点丢失或状态不明不得推断为空白设备。

异主重绑仅在加密 05 成功后，先在外部录音盘之外持久写入 `WIPE_IN_PROGRESS` 和目标锚点，暂停写入、隔离所有业务，再整盘擦除外部 Flash（含旧录音、索引和残留区）并验证完成，最后原子提交新锚点、BOUND 并清标记。任一中断都不能先放行或回退给旧主。启动时优先恢复标记，必要时从头重擦，完成前拒绝业务和新认领。失败保留标记，不能报告成功。重启后仍须重新握手。

ERROR 的 failed_type 是失败对应的消息编号。沿用 §9.3 的 1–11，另加 `12=wipe_failed`（擦除或校验失败，failed_type=5），持久状态写入失败用 11。ERROR 不能充当转让凭据。

### 9.E 跨端互通

[共享向量](test-vectors/tenant_cert_auth_v2.json) 的二进制均为小写十六进制。按 `cases` 七组逐条回放，每条从独立的 state、anchor 开始。messages 给出完整消息体和 ATT 帧，expected 规定配对、擦除、业务和最终状态。负例中的 signed_challenge、signed_ready 或 signed_cert 仅用于复现签名，验签必须用本轮实际消息。A_prime 与 A 复用租户 ID 和手机 A1，仅换根。`replace_cert` 中手机签的是新根证书，03 携带旧根证书，须在比较锚点之前返回 `ERROR(5,3)` 并保持 REBIND_PENDING。

从仓库根执行 `uv run --locked --project server python docs/test-vectors/generate_tenant_cert_auth_v2.py`。测试专用 Ed25519 种子为 UTF-8 字符串 `LR2/test/root/<租户标签>` 或 `LR2/test/phone/<device>` 的 SHA-256，绝不能作真实密钥。Python、Kotlin、Swift、C 均须对齐字节、错误分支及旧板分流。仿真和实板另验拒配不占槽、断电恢复、全盘擦除和同户保留录音，向量通过不能替代这些测试。

### 9.1 v1 兼容协议的能力与信任起点

- 服务端启用时，§7.1 的 `protocol_versions` 包含整数 1，能力块另含 `issuer_key`（32 B 公钥，无填充 Base64url）。仅在可信配置中固定该键，签发全程走已验证的 HTTPS。未启用 v1 时数组不含 1，省略 issuer_key。板与服务端各持独立签名密钥，手机每轮生成临时密钥，仅在内存保存私钥。使用标准库的 [Ed25519](https://www.rfc-editor.org/rfc/rfc8032.html#section-5.1)（纯模式，原始公钥 32 B、签名 64 B），`H` 表示 SHA-256。
- 首次启用须在现场经可信管理通道双向登记板公钥和签发公钥，例如本机有线初始化。管理端核对设备、原归属与介质，板固定签发公钥，服务端固定板公钥，双方对齐 owner_epoch 和是否已有原主。未认领时约定空归属，迁入现有设备不得清空原归属。设备键 `device_key_id = H(板公钥)`，与蓝牙密钥分区持久化。禁止从首次 BLE 写入或未经核实的广播采信公钥。释放后再次认领前（含换实例）须现场重新登记签发键，继承板端代次。遗失密钥时停止，不能以换址或回滚固件恢复权限。
- §5.1 的厂商数据 state **bit5** 为支持验权，bit6 为已认领提示，低 5 位不变。广播不含账号、公钥、指纹或挑战。App 在连接前结合扫描、持久最低版本、服务端记录判断。任一方要求验权而签发不可用时停止。持许可连接后必须完整发现 §5.2 LR 服务的特征，先于 TIME 读写、配对和业务订阅。
- 新增 `AUTH`（`7c3e0006-…`，Write With Response + Indicate，含 CCC）和 `AUTH_SECURE`（`7c3e0007-…`，仅加密 Write With Response），UUID 后 12 字节与 STORE 相同。前者允许明文启用指示、交换公开证明，后者用于加密链路上的最终持钥确认。两者共用的 UUID 后缀四段依次为 `1a2b`、`4c5d`、`8e9f`、`6c6976657265`。仅当完整发现成功、两者均不存在且无任何受管要求时，旧 LR 原样继续。特征不全、发现失败、受管标志与记录冲突或已见新特征却仍为旧记录时停止并提示核对升级，不能试写旧固件。
- 所有消息独立于 CTRL、TIME、DATA 和 LIVE。禁止经 §3 网页桥或 §5.2 的 `0x30–0x7F` / `0xB0–0xFF` 转送。不得进入 raw_extra、设备状态、日志或网页。受管固件在授权前关闭业务读写、配对保存、业务通知及旧客户端旁路，已有 bond 或系统先行加密也不放行。

### 9.2 字节布局

所有整数无符号小端，`bN` 为连续 N 字节，不补齐。每个 ATT 值为 `[protocol_version:u8=1,type:u8,offset:u16,total:u16,data...]`。total 为消息体字节数（1–512），offset 从 0 开始，每片固定取剩余与 14 的较小值，整帧最多 20 B。按方向串行逐片等 ATT 确认，每链路仅一轮在途。错序、重复、空片、变更类型或长度、超长或尾随数据均拒绝并清缓冲。下表长度不含 6 B 头，编号均为十六进制。

| type 与方向 | 消息体，按线上顺序 | 长度 |
|---|---|---|
| `01 HELLO` 手机 → AUTH | `action:u8, request_id:b16, phone_key:b32` | 49 |
| `02 CHALLENGE` 板 → AUTH | `capabilities:u8, device_key_id:b32, owner_epoch:u32, nonce:b32, board_sig:b64` | 133 |
| `03 GRANT` 手机 → AUTH | `action:u8, request_id:b16, device_key_id:b32, owner_epoch:u32, transcript:b32, ttl_s:u16, issuer_sig:b64` | 151 |
| `04 READY` 板 → AUTH | `grant_hash:b32, link_nonce:b32` | 64 |
| `05 PROVE` 手机 → AUTH_SECURE | `phone_sig:b64` | 64 |
| `06 RESULT` 板 → AUTH | `status:u8, request_id:b16, epoch_after:u32, grant_hash:b32, result_sig:b64` | 117 |
| `07 ERROR` 板 → AUTH | `status:u8, failed_type:u8` | 2 |

action 为 `1 connect / 2 repair / 3 renew / 4 claim / 5 board_clear / 6 release`。capabilities 的 bit0 必须为 1（支持 v1），bit1 表示已有原主，其余位为 0。claim 要求无主，其余动作要求有主。request_id 为 HTTP 字段解码值。nonce 与 link_nonce 均为每轮板端独立生成的 32 个加密随机字节。签名输入用 ASCII 前缀直接拼接下列原始字节，不含引号、终止符、帧头或 JSON。切片右端不含，`||` 表示拼接。

```text
board_sig  = Sign(board,  "LR1/C" || HELLO || CHALLENGE[0:69])
transcript = H(HELLO || CHALLENGE)
issuer_sig = Sign(issuer, "LR1/G" || GRANT[0:87])
grant_hash = H(GRANT)
phone_sig  = Sign(phone,  "LR1/P" || READY)
result_sig = Sign(board,  "LR1/R" || RESULT[0:53])
```

例如 HELLO 的首片头为 `01 01 00 00 31 00`，第 4 片头为 `01 01 2A 00 31 00`，末片带 7 B。GRANT 共 11 片。AUTH 的编号仅在上述特征内解释。

### 9.3 每次连接与续期

1. **挑战。** 手机持 permitted，开启 AUTH 指示并写 HELLO。板核对动作和当前状态，建立只属于本链路的挑战。手机校验版本、能力、设备键和代次，调用 §7.2 grant。服务端检查许可、HELLO、板签名、受管记录及挑战新鲜性，同一挑战只接受一次（同请求幂等除外）。响应除 grant 外带 `board_key`（32 B），手机按固定的设备键核对其哈希并复验挑战。
2. **仅开放配对。** 服务端取 `ttl_s = expires_at - 当前服务端整秒 - 1`，仅签 1–299 秒。手机核对全部回显、摘要与签发签名后转发 GRANT。板按固定签发键验证签名，逐项匹配本轮请求、设备、代次、动作与 transcript，拒绝过期或重用。板以发出挑战时的单调时间加 ttl_s 为会话上界，不信任手机壁钟。成功才发 READY，允许本链路建立加密。手机核对 grant_hash 后通过 AUTH_SECURE 写 PROVE，必要时由该写触发系统配对。板核实同一加密连接和 HELLO 公钥的签名，消费挑战。失败不得保留新配对。
3. **执行与回执。** connect、repair、renew 只授权本链路使用到截止。claim、release 仅原子写入对应归属状态并增加代次，不能读音频。release 同时废止全部配对及旧签发授权，保留设备键、代次和待领取回执。使用会话始终禁止 FORGET。renew、board_clear 另要求同一有效使用链路。board_clear 的 PROVE 验证成功后才确认最后一片写入，只准下一条 CTRL 为 `[0x05,0x01]`，板收到后才执行并出 RESULT。清除全部配对时先持久化失效状态，再在当前加密链路回执并断开，重启必须先完成清除。其他情况 PROVE 后直接回 RESULT，除 claim、release 外 epoch_after 等于原代次。
4. **提交。** 手机及服务端各自按板公钥验签并核对请求号、grant_hash、状态与预期代次。只有 status=0 且 commit 成功才报告成功。使用会话此时才开放 App 侧同步。管理动作后断开。续期在原加密连接暂停业务并重走全流程，未通过验证不能延长旧授权。续期提交失败时手机立即断开，服务端按已签发的最晚截止保留排他。板在过期、断开或重启时清除临时授权，禁止继续业务。签发密钥和板私钥均不交给 App。
5. **失败与恢复。** 每片 5 秒、每轮从 HELLO 开始 60 秒（含 HTTP、系统配对和管理动作），同时受许可截止约束。超时、取消、断链、错误帧、校验失败立即停止并销毁临时状态。ERROR 仅用于失败提示，不作为执行证明。执行前失败可取消，执行结果不明按 §7.3 查证。板将 claim、release、board_clear 的最近一次请求号与已签回执和状态原子持久化，掉电后由可信管理通道核对，重启不恢复会话或重放命令。

| status | 含义与处理 |
|---|---|
| 0 | 仅 RESULT 成功 |
| 1 / 2 | `unsupported_version` / `bad_frame`，检查兼容性 |
| 3 / 4 | `wrong_device` / `stale_epoch`，停止并重查归属 |
| 5 / 6 | `bad_signature` / `challenge_invalid`，拒绝签名、过期或重复挑战 |
| 7 / 8 | `encryption_required` / `denied`，不得走明文替代或扩大动作范围 |
| 9 / 10 | `busy` / `timeout`，不抢占，先查是否执行 |
| 11 | `storage_failure`，冻结变更并核对持久状态 |

### 9.4 冻结前互通门槛

v1 兼容测试须用模拟外设与测试服务跑通以下场景。不能把解析能力位或网页命令成功当作握手通过。

- 同一套字节样例验证 20 B 帧、签名与回执、初认领、已有配对、续期、清配对、释放与重新认领。注入错片、换设备、错误密钥、旧代次、过期、断电及回执丢失，验证不放行、不降级、不重复执行。
- 两部手机正反向接力、并发申请、撤销共享、换号和后台恢复。检查首个配对请求和首个音频订阅的顺序，前置拒绝时两者均为零，配对后失败也不得订阅音频。覆盖旧强绑挂起、同名两板、换址重配、DFU 回连、D3200 两种厂商位和旧服原机。
- 两租户与另一实例分别验证未知拒绝、转让中断和 A → B → A 的补传边界。后续实板另测配对表容量、掉电持久化、清除后录音恢复及固件回退。引导程序、物理重刷和独立实例间的信任不由 App 保证。

---

## 10. MCUboot / SMP (MCUmgr) BLE OTA 协议 v1

为在商店版 App 冻结前预埋标准 AB 双分区空中升级能力，本节锁定双端 App（Android / iOS）、服务端与 Zephyr MCUboot 固件共用的 **SMP (Simple Management Protocol / MCUmgr) over BLE** 协议规格、MCUboot 签名镜像校验规则、GATT 自动路由与服务端 `/api/firmware*` 双通道兼容契约。字节级确定性测试向量见 `docs/test-vectors/mcumgr_smp_v1.json`。

本协议与现役 Adafruit Legacy DFU（`00001530-1212-EFDE-1523-785FEABCD123`）严格共存、零破坏向后兼容。

### 10.1 客户端架构选型与合规对比

双端 App 统一采用 **仓内自研轻量纯代码 SMP v1/v2 BLE 客户端（零新增第三方依赖）**，Android（Kotlin）与 iOS（Swift）各维护独立纯代码实现，并共用 `docs/test-vectors/mcumgr_smp_v1.json` 作为字节级黄金测试集。

| 评估维度 | 仓内自研轻量纯代码 SMP v1/v2 客户端（已选定） | Nordic 官方库（`Android-nRF-Connect-Device-Manager` + `IOS-nRF-Connect-Device-Manager`） |
|---|---|---|
| **开源协议（License）** | **MIT**（与本仓一致，无传递依赖许可证义务） | 双端主库均为 **Apache-2.0**；直接/传递依赖较多（Android 侧引入 Jackson CBOR / SLF4J 等；iOS 侧直接依赖 `SwiftCBOR` + `ZIPFoundation`） |
| **F-Droid 合规性** | **0 新增第三方/闭源依赖**，纯源码（可复现构建将在 Wave M1 客户端实现中实证） | 无闭源二进制，但引入多条 Maven 传递依赖，增加 F-Droid 供应链审计与构建复现面 |
| **iOS Privacy Manifest** | 目标 **0 新增 Required Reason API 声明**（仅复用既有 CoreBluetooth / Foundation / CryptoKit；Wave M1 客户端实现中逐项核验 `PrivacyInfo.xcprivacy`） | 需逐一核查并合并上游 SwiftPM 依赖（含 `ZIPFoundation` 等）的 `PrivacyInfo.xcprivacy` 声明 |
| **最低系统版本与 SDK 兼容** | 沿用现行基线（**iOS 15+ / Android `minSdk 29` / `targetSdk 37`**），不额外抬高版本（Xcode 27.2 与 `targetSdk 37` 编译兼容性将在 Wave M1 客户端实现中实证） | 需随上游适配 Xcode 27.2 / Swift 6 并发检查与 Android `targetSdk 37` 及 Jackson R8 混淆规则 |
| **包体增量（估算）** | **估算 ~15 KB**（仅实现 OTA 必需的确定性 CBOR 子集、8 B SMP 帧、Image/OS 3 条命令与 MCUboot TLV 校验） | **估算 ~1.5–3 MB**（打包完整 FS / Shell / Stats / Config / Log 等未用管理组与完整序列化/解压框架） |
| **CI 确定性可测性** | **Linux CI（`StoreCheck` + JUnit + pytest）100% 离线确定性测试**：直接对共享测试向量与模拟外设状态机跑字节级回归 | 深度耦合平台 BLE 栈与上游回调对象，无真机环境下难以做完整字节级状态机回归 |
| **工程维护边界** | 仅需 1 个 GATT 特征 + 8 B 帧头 + 3 条命令，每端约 500–800 行纯代码，冻结版 App 行为完全可控 | 冻结后若上游库在 R8/新系统版本踩坑无法热修 |

### 10.2 BLE GATT 传输层与 SMP 线协议（对齐 NCS v2.7.0）

#### 1) GATT UUID 与链路安全（锁定 NCS v2.7.0 `smp_bt.c`）

| 角色 | UUID | 属性与安全要求 |
|---|---|---|
| **SMP Service** | `8D53DC1D-1DB7-4CD3-868B-8A527460AA84` | 主服务；发现此服务即判定设备走 `mcumgr_smp` 通道 |
| **SMP Characteristic** | `DA2E7828-FBCE-4E01-AE9E-261174997C48` | **Write Without Response** + **Notify**（CCCD `00002902-0000-1000-8000-00805F9B34FB`）；固件侧要求**已加密 / 已配对（bonded/encrypted）BLE 链路**，明文链路拒绝写入与通知 |
| **Legacy DFU Service（对照）** | `00001530-1212-EFDE-1523-785FEABCD123` | 现役 Adafruit Bootloader 通道（`legacy_dfu`），严禁与 SMP 混用 |

#### 2) 8 字节大端 SMP Header

所有多字节整数字段采用**大端序（Big-Endian）**，紧随 8 字节头之后为 `len` 字节 CBOR 载荷：

| 偏移 | 长度 | 字段 | 定义 |
|---|---|---|---|
| `0` | 1 B | `ver \| op` | `byte0 = ((ver & 0x03) << 3) \| (op & 0x07)`；高 3 位保留恒为 `0`。`ver`: `0` = SMP v1、`1` = SMP v2；`op`: `0` = Read Req、`1` = Read Rsp、`2` = Write Req、`3` = Write Rsp |
| `1` | 1 B | `flags` | 保留标志，固定 `0x00` |
| `2..3` | 2 B | `len` | `uint16 BE`，仅计 CBOR 载荷字节数（不含本 8 字节头） |
| `4..5` | 2 B | `group` | `uint16 BE`，管理组 ID：`0` = OS Management、`1` = Image Management |
| `6` | 1 B | `seq` | `uint8`，请求序号（`0..255` 递增），响应原样回显用于匹配在途请求 |
| `7` | 1 B | `id` | `uint8`，组内命令 ID（见下表） |

- **客户端版本协商**：客户端默认发送 **SMP v2（`ver = 1`）** 请求（亦兼容发送 `ver = 0`）；接收端**必须同时支持解析 `ver = 0` 与 `ver = 1` 响应**。
- **本协议使用的 SMP 命令集合**：

| 命令 | `op` (Req / Rsp) | `group` | `id` | 请求 CBOR 载荷 |
|---|---|---|---|---|
| `Image State Read` | `0` / `1` | `1` | `0` | `{}` |
| `Image Upload` | `2` / `3` | `1` | `1` | 首包（`off == 0`）：`{"image": 0, "len": <u32>, "off": 0, "sha": <32B file_sha256>, "data": <bstr>}`；续传包（`off > 0`）：`{"off": <u32>, "data": <bstr>}` |
| `Image State Write` | `2` / `3` | `1` | `0` | `{"hash": <32B tlv_sha256>, "confirm": false}`（可选 `confirm: true`） |
| `OS Reset` | `2` / `3` | `0` | `5` | `{}` |

#### 3) BLE 通知分片重组与 MTU 自适应分片写入

- **通知分片重组（设备 → 手机）**：
  1. 维护单帧重组缓冲 `buf`，每次收到 SMP 特征 Notify 将负载追加到 `buf`。
  2. 当 `buf.len < 8` 时继续等待后续 Notify 包（不提前解析）。
  3. 当 `buf.len >= 8` 时，计算期望总帧长 `expected = 8 + uint16_be(buf[2..4])`。
  4. 防御上限：若 `expected > 4096`，立即清空缓冲并判为 `bad_frame`。
  5. 继续追加直到 `buf.len == expected`；若 `buf.len > expected`（越界溢出），清空缓冲并判为 `bad_frame`。
  6. 帧收齐后解析 8 字节头与 `buf[8..expected]` CBOR 载荷，清空缓冲，并核对 `op` 为对应响应（`1` 或 `3`）、`group`、`id`、`seq` 与当前在途请求一致；序号失配的迟到帧丢弃并记日志。
- **MTU 自适应 8 字节对齐与上行分片写（手机 → 设备）**：
  - 单次 ATT 写负载上限 `att_payload = max(20, negotiated_mtu - 3)`。
  - **首包头完整性硬约束（`off == 0`）**：NCS `zephyr_img_mgmt.c` 在处理 `off == 0` 首包时会直接解析 32 字节 MCUboot 固定 `image_header`，因此 **`off == 0` 的 `data` 长度必须至少为 32 字节**（在 `len(bin) >= 32` 时绝不允许发送 `< 32` B 的首包 `data`）。
  - **先组整帧、再按 `att_payload` 切分写片**：
    1. 计算当前上传包的 `data` 长度：在大 MTU 链路（`att_payload` 扣除 8 B SMP 头与 CBOR 封装开销后仍足够容纳目标块时），按 `(budget // 8) * 8` 向下对齐到 8 字节整数倍（`off == 0` 时下限 **32 B**，`off > 0` 时下限 **8 B**；最后一片按精确剩余长度 `len(bin) - off` 发送），兼顾 MCUboot 4 B / 8 B Flash 写块对齐与高吞吐单包直达；
    2. 组装完整的序列化 SMP 请求帧（`8 B SMP Header + CBOR 载荷`）；
    3. 按 `att_payload`（例如小 MTU=23 时 `att_payload = 20` B）将整帧顺序切分为连续的 Write Without Response 分片发送，直至整帧发完再等待响应（iOS 遵循 `canSendWriteWithoutResponse` 流控，Android 按写回调/短间隔节流）。
  - **固件侧必开重组**：为保证小 MTU（如 23 B）下 `off == 0`（整帧 ≥ 100 B）等多片写请求可靠收齐，固件侧**必须启用 `CONFIG_MCUMGR_TRANSPORT_BT_REASSEMBLY=y`**，且传输缓冲区（`CONFIG_MCUMGR_TRANSPORT_NETBUF_SIZE`）不小于客户端单次上传帧上限（建议 ≥ 384 B）。
  - **超时**：普通命令等待响应 10 秒；`Image Upload` 首包（`off == 0`，可能触发 Slot 1 Flash 整区擦除）等待响应上限放宽至 **20 秒**。

#### 4) CBOR 确定性子集（RFC 8949）与错误码兼容

- **编码（手机 → 设备）**严格采用 RFC 8949 §4.2.1 确定性定长子集：
  - **Major 0**（无符号整数 `0..2^64-1`）：最短宽度编码（`0..23` 单字节、`0x18` + u8、`0x19` + u16 BE、`0x1a` + u32 BE、`0x1b` + u64 BE）；
  - **Major 1**（负整数 `-1 - n`）：同最短宽度规则；
  - **Major 2**（字节串 `bstr`）与 **Major 3**（UTF-8 文本串 `tstr`）：定长头 + 原始字节；
  - **Major 4**（定长数组）与 **Major 5**（定长映射）：Map 键按**编码后 CBOR 字节序列的字典序**排序（对短文本键即先按字节长度升序、同长按字节序升序，例如 `Image Upload` 首包键序为 `"len" < "off" < "sha" < "data" < "image"`；`Image State Write` 键序为 `"hash" < "confirm"`）；
  - **Major 7**：仅使用 `false`（`0xF4`）、`true`（`0xF5`）、`null`（`0xF6`）。
- **解码（设备 → 手机）**：
  - 支持全部上述 Major 0/1/2/3/4/5/7 类型（含 `0xF7` `undefined` 映射为 `null`）；
  - **必须同时兼容不定长数组（`0x9F ... 0xFF`）与不定长映射（`0xBF ... 0xFF`）**：Zephyr NCS v2.7.0 的 `zcbor` 在未开启 canonical 模式时默认输出不定长容器，以 `0xFF` break 终止；
  - 忽略响应映射中不认识的扩展键，保证未来固件新增字段向后兼容。
- **SMP v1 / v2 错误响应与末包 `match` 校验**：
  - 若顶层存在整数 `rc` 且 `rc != 0` → 视为 SMP 通用错误（`MGMT_ERR_*`，如 `3 = EINVAL`、`8 = ENOTSUP`、`9 = ECORRUPT`、`10 = EBUSY`）；
  - 若顶层存在映射 `err` 且整数 `err.rc != 0` → 视为 SMP v2 组错误（记录 `err.group` 与 `err.rc`；对齐 NCS v2.7.0 `img_mgmt.h` Image 组 `group=1` 常见枚举：`4 = NO_TLVS`、`8 = HASH_NOT_FOUND`、`20 = INVALID_OFFSET`、`24 = INVALID_HASH`）；
  - `Image Upload` 末包（`off == len(bin)`）响应若包含布尔字段 **`match: false`** → 固件端镜像校验失败，客户端**必须立即中止报错，严禁继续执行 `Image State Write`（Test）或 `OS Reset`**；`match: true` 或缺省 `match`（兼容未开启固件端 match 检查的配置）则继续进入上传后 `Image State Read` 复查；
  - `rc == 0` 或两者均缺省（且未返回 `match: false`）视为成功。

### 10.3 AB 双槽安全升级状态机

1. **前置闸门与镜像校验**：校验型号一致、通道一致（`mcumgr_smp`，跨通道立即返回 `transportMismatch`）、电量门槛（`<20%` 或 `<3650mV`）、下载包整体 SHA-256 及 §10.4 MCUboot 头与 TLV `0x10` SHA-256；通过 `SU-1806` 归属许可 `prepareDfu` → `Ownership.takeDfu()` 取得升级独占（`finally` 中无条件 `Ownership.finishDfu()`）。
2. **步骤 1 · `Image State Read`**：读取当前槽位状态列表 `images[]`（字段 `slot`、`version`、`hash`、`bootable`、`pending`、`confirmed`、`active`、`permanent`）。
   - 核验 `slot == 0` 处于 `active == true` 且 `confirmed == true`（若当前仍在未确认测试态，中止升级避免破坏回滚状态）。
   - 若 `slot == 1` 已存在且 `bootable == true` 且 `hash == tlv_sha256`，可跳过上传直接进入步骤 4。
3. **步骤 2 · `Image Upload`（支持断点续传）**：
   - 首包 `off = 0` 携带 `image: 0`、`len: len(bin)`、`off: 0`、`sha: SHA256(bin)`（整文件 32 B 会话标识）、`data: chunk0`（**`len(chunk0) >= 32`**，先组完整 SMP 帧再按 `ATT MTU - 3` 切分写片）；
   - 固件响应返回已落盘偏移 `off`（若固件已保留同一 `sha` 的部分上传，可能直接返回大于首包长度的 `off` 实现断点续传）；
   - 后续包仅携带 `off` 与 `data`，始终以固件回传的 `off` 为下一片起点，直到 `off == len(bin)`；持续回调 `(sentBytes, totalBytes)` 进度；若固件返回非法 `off`（大于 `len` 或倒退死循环）、非零错误码，或**末包响应返回 `match: false`**，立即中止并报错，绝不进入步骤 4 或步骤 5（`match` 为 `true` 或缺省时正常进入步骤 3）。
4. **步骤 3 · 上传后复查 `Image State Read`**：重新查询槽位，必须核验 `slot == 1` 存在、`bootable == true` 且 `hash == tlv_sha256`（与待刷 `.bin` 的 `IMAGE_TLV_SHA256` 逐字节相等）；不符则立即中止，绝不标记 pending 或复位。
5. **步骤 4 · `Image State Write`（强制默认 Test 模式）**：
   - 默认发送 `{"hash": slot1_hash, "confirm": false}`（**Test 模式**），响应核验 `slot == 1` 的 `pending == true` 且 `permanent != true`。
   - **回滚安全红线**：正常 OTA **绝不直接发送 `confirm: true`（permanent）**。重启后 MCUboot 将 Slot 1 临时切入 Slot 0 运行，由新固件完成 NOR 存储初始化、BLE 广播启动、WDT 运行与健康稳定窗口自检后自行调用 `boot_write_img_confirmed()` 永久确认；若新固件崩溃、死循环或触发看门狗复位，MCUboot 自动回滚到旧 Slot 0 固件。
   - 客户端同时实现可选 `confirm: true` 能力，仅用于显式诊断或人工确认接口，不得作为默认升级路径。
6. **步骤 5 · `OS Reset`**：发送 `{}`（`op=2, group=0, id=5`）触发重启。发送后固件可能立即断开 BLE（甚至在回包到达前复位），客户端对紧随 `OS Reset` 发生的断连按预期处理。
7. **步骤 6 · 释放闸门与重启回连**：调用 `Ownership.finishDfu()` 交还 DFU 独占；等待设备完成 MCUboot Swap 启动（nRF52840 内部 Flash 约 5–25 秒），按 §8 正常归属流程重连，核对新版本号并上报升级结果（`/api/upgrades` / `device-log`）。

### 10.4 MCUboot 签名 `.bin` 校验与 `.zip` 封装格式

#### 1) MCUboot `image_header`（32 字节固定头，小端序）

| 偏移 | 长度 | 类型 | 字段与校验规则 |
|---|---|---|---|
| `0x00` | 4 B | `uint32 LE` | `ih_magic`：必须等于 **`0x96f3b83d`**（字节序 `3d b8 f3 96`） |
| `0x04` | 4 B | `uint32 LE` | `ih_load_addr` |
| `0x08` | 2 B | `uint16 LE` | `ih_hdr_size`：必须 `>= 32`（典型值 `0x0200` = 512 B） |
| `0x0A` | 2 B | `uint16 LE` | `ih_protect_tlv_size`：`0` 表示无受保护 TLV；非 `0` 时必须 `>= 4` |
| `0x0C` | 4 B | `uint32 LE` | `ih_img_size`：必须 `> 0`，且 `ih_hdr_size + ih_img_size + ih_protect_tlv_size <= len(bin)` |
| `0x10` | 4 B | `uint32 LE` | `ih_flags` |
| `0x14` | 8 B | `u8,u8,u16,u32` | `iv_major`、`iv_minor`、`iv_revision`、`iv_build_num` |
| `0x1C` | 4 B | `uint32 LE` | `_pad1` |

#### 2) TLV 区解析与 `IMAGE_TLV_SHA256` 校验

1. **可选 Protected TLV 区**（仅当 `ih_protect_tlv_size > 0`）：
   - 起始偏移 `prot_off = ih_hdr_size + ih_img_size`；
   - 前 4 字节为 `image_tlv_info`（小端）：`it_magic == 0x6908`（字节 `08 69`）、`it_tlv_tot == ih_protect_tlv_size`；
   - 其后 `[prot_off + 4, prot_off + ih_protect_tlv_size)` 内每条 TLV 为 `(it_type: u16 LE, it_len: u16 LE, value[it_len])`，不得越界。
2. **必填 Unprotected TLV 区**：
   - 起始偏移 `tlv_off = ih_hdr_size + ih_img_size + ih_protect_tlv_size`；
   - 前 4 字节为 `image_tlv_info`（小端）：`it_magic == 0x6907`（字节 `07 69`）、`it_tlv_tot >= 4` 且 `tlv_off + it_tlv_tot <= len(bin)`；
   - 扫描 `[tlv_off + 4, tlv_off + it_tlv_tot)` 内全部 TLV 条目（校验无截断、无越界），必须恰好找到一条 **`IMAGE_TLV_SHA256`**（`it_type == 0x0010`，`it_len == 32`），记其 32 字节值为 `tlv_sha256`。
3. **摘要核对（区分两个 SHA-256）**：
   - **`mcuboot_hash`（即 `tlv_sha256`）**：必须满足 `SHA256(bin[0 : ih_hdr_size + ih_img_size + ih_protect_tlv_size]) == tlv_sha256`。该值与固件 `Image State Read` 返回的 `images[i].hash` 及 `Image State Write` 传入的 `hash` 完全一致，写入服务端元数据字段 `mcuboot_hash`。
   - **`file_sha256`**：`SHA256(bin)`（含 unprotected TLV 的完整 `.bin` 摘要），用作 `Image Upload` 首包 `sha` 会话标识与 `manifest.json` 中 `files[0].sha256`。

#### 3) MCUboot SMP `.zip` 封装格式（`manifest.json`）

构建产物可为原始签名 `.bin`（`format: "mcuboot_bin"`）或标准 `.zip` 封装（`format: "mcuboot_zip"`）。`.zip` 根目录包含 `manifest.json` 与镜像文件（如 `app_update.bin`）：

```json
{
  "transport": "mcumgr_smp",
  "format": "mcuboot_zip",
  "model": "LR-R2C",
  "version": "20270101.120000-abcdef0",
  "files": [
    {
      "file": "app_update.bin",
      "image_index": 0,
      "size": 327680,
      "sha256": "<64-hex-sha256-of-app_update.bin>",
      "mcuboot_hash": "<64-hex-tlv-0x10-sha256>"
    }
  ]
}
```

服务端入库与 App 刷机前均须**强制校验**主镜像条目（`image_index == 0`）同时具备并匹配以下全部字段（缺任一项或不匹配即拒收）：`file` 为安全相对路径且存在于 zip 中、`size`（必填）与解压后字节数一致、`sha256`（必填）与 `SHA256(bin)` 一致、`mcuboot_hash`（必填）与解析所得 TLV `0x10` 摘要一致；若提供 `model` / `version` 则须与目标型号和版本一致。同时服务端对上传请求体（上限 16 MiB）与 `manifest.json`（上限 256 KiB）实施大小保护。

### 10.5 App GATT 自动路由、防错闸门与服务端双通道 API

#### 1) App GATT 自动路由与防错闸门

- **按连接设备实测 GATT 服务判定 `otaTransport`**（不按型号名硬编码，允许同一型号如 `LR-R2C` 同时存在 Adafruit 旧板与 MCUboot 新板）：
  - 连接设备发现 SMP 服务 `8D53DC1D-1DB7-4CD3-868B-8A527460AA84`（含特征 `DA2E7828-FBCE-4E01-AE9E-261174997C48`）→ `otaTransport = "mcumgr_smp"`；
  - 否则（存在 Legacy DFU `00001530-1212-EFDE-1523-785FEABCD123` 或传统 LR 固件）→ `otaTransport = "legacy_dfu"`。
- **严禁跨通道刷机**：Flutter 与原生层独立核对「目标包通道 == 设备 `otaTransport`」且核对包内魔数/manifest 形态；`mcumgr_smp` 包绝不发给 `legacy_dfu` 设备，反之亦然，任何不匹配立即拒绝并返回明确错误码 **`transportMismatch`**。
- **沿用与豁免闸门**：
  - `mcumgr_smp` 设备**跳过** Adafruit 专属的 `bootloader == "0.6.0"` 与 `dfuBootUnknown` 拦阻；
  - `mcumgr_smp` 设备 **100% 沿用** `SU-1806` 归属许可（`prepareDfu` / `takeDfu` / `finishDfu`）、型号一致、版本防重复、低电门槛（`<20%` / `<3650mV`，UI 可显式二次确认突破、网页桥禁止突破）与下载包整文件 SHA-256 校验。
- **下载路径选择**：新 App 按设备 `otaTransport` 请求 `GET /api/firmware?model=<model>&transport=<otaTransport>`，并优先使用服务端元数据返回的 `download_path` 下载（仅当连接旧服务端缺少 `download_path` 且设备为 `legacy_dfu` 时回退 `/api/firmware/{model}/{version}.zip`）。

#### 2) 服务端 `/api/firmware*` 双通道最小兼容契约

- **双通道正向识别与独立落盘（同型号同 commit 零冲突共存）**：
  - **Legacy DFU `.zip`**（正向校验）：`manifest.json` 必须满足传统 Adafruit/Nordic DFU 格式（`manifest.application` 存在且含 `bin_file`、`dat_file`，对应成员实际存在于 ZIP 中，不含顶层 `files` 且 `transport` 为缺省或 `"legacy_dfu"`），继续落盘 `DATA/firmware/<model>/{version}.zip` 与 `{version}.json`；缺少 `transport` 的 NCS 原生 `files` 清单或混合/未知格式一律拒收（`400`），防止误入 `legacy_dfu` 通道；
  - **MCUboot SMP `.zip` 或签名 `.bin`**：`.zip` 须显式声明 `"transport": "mcumgr_smp"` 且主镜像条目必填并核对 `size`、`sha256`、`mcuboot_hash`（缺任一项返 `400`）；原始 `.bin` 与 `.zip` 内镜像均须通过魔数 `0x96f3b83d` 与 TLV `0x10` SHA-256 校验，落盘至独立子目录 `DATA/firmware/<model>/mcumgr_smp/{version}.{zip|bin}` 与 `{version}.json`。旧版服务端与旧版扫描逻辑绝不会误读子目录。
- **元数据字段（100% 保留原有字段，向后兼容读取旧 `.json` 时自动补齐缺省字段）**：
  - 原有字段不变：`model`、`version`、`commit`、`built`、`notes`、`size`、`sha256`、`uploaded`；
  - `legacy_dfu` 新增：`"transport": "legacy_dfu"`、`"format": "legacy_dfu_zip"`、`"download_path": "/api/firmware/{model}/{version}.zip"`；
  - `mcumgr_smp` 新增：`"transport": "mcumgr_smp"`、`"format": "mcuboot_zip" | "mcuboot_bin"`、`"download_path": "/api/firmware/{model}/mcumgr_smp/{version}.{zip|bin}"`、`"mcuboot_hash": "<64 lowercase hex>"`。
- **接口与兼容路由规则**：
  - `POST /api/firmware?model=...&version=...&commit=...&built=...&notes=...[&transport=legacy_dfu|mcumgr_smp]`：正向识别 Legacy `.zip`、MCUboot `.zip` 与 MCUboot 原始 `.bin`；请求体上限 16 MiB、`manifest.json` 上限 256 KiB；若显式传 `transport` 且与包体不符、或清单缺必填字段/镜像损坏/魔数错误/截断/SHA-256 不符，一律返回 `400`。
  - `GET /api/firmware?model=X[&transport=legacy_dfu|mcumgr_smp]` 与 `GET /api/firmware/latest?model=X[&transport=legacy_dfu|mcumgr_smp]`：
    - 非法 `transport` 返回 `400`；
    - 显式传入 `transport` 时，严格只返回对应通道的版本列表或最新版本（无包时列表返回 `[]`、`latest` 返回 `404`）；
    - **省略 `transport`（兼容旧 1.9.x App）**：采用**显式纯 SMP 型号白名单**（服务端 `SMP_DEFAULT_MODELS = {"LR-N6"}`，含 `LR-N6-*` 系列）。对 `LR-R2C` / `LR-P1` / `LR-P2` / `LR-P3` / `LR-N4` / `LR-X1` 等旧/混用型号，省略 `transport` 时**只查 `legacy_dfu`**（即便该型号尚未上传旧包、已先上传 SMP 包，也严格返回 `[]` / `404`，绝不把 MCUboot 包暴露给旧 1.9.x App；新版 App 显式传 `transport=mcumgr_smp` 正常获取）；仅当型号在纯 SMP 白名单内且无 `legacy_dfu` 包时，省略 `transport` 才回退返回 `mcumgr_smp`。
  - `GET /api/firmware/{model}/{version}.zip`：现役 Legacy DFU 下载路由保持不变。
  - `GET /api/firmware/{model}/mcumgr_smp/{version}.{ext}`：新增 MCUboot SMP 下载路由，`ext` 仅允许 `zip` / `bin`（其他返回 `400`，包不存在返回 `404`）。
  - `PATCH /api/firmware/{model}/{version}?notes=...[&transport=legacy_dfu|mcumgr_smp]`：支持可选 `transport` 修改对应通道的 release notes（省略时仅针对 `legacy_dfu`，纯 SMP 白名单型号无旧包时回退 `mcumgr_smp`）。
