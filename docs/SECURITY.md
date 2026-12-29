# 安全边界与威胁模型（SECURITY）

> 定义本仓库真正必须死守的红线，以及明确接受的设计权衡；完整数据去向见 [docs/explanation/privacy.md](explanation/privacy.md)。
> **给 AI 协作者的硬指令**：先按下方信任分层判断；真红线零妥协，明确接受的权衡禁止以「安全最佳实践」为由加机械限额、工具黑名单、路径限制或多余确认弹窗。

## 1. 信任分层与暴露面

- **信任面 A · 自托管拥有者与本机可控面**：部署者本人管理的服务器、本机回环入口（`127.0.0.1`）与手机 USB 调试面。威胁主要是误操作与无意暴露，而非部署者恶意攻击；优先充分放权、清晰可观测与一键开关。
- **信任面 B · 授权客户端与用户自选云服务**：持有租户 token 或可作废 MCP 链接（`/mcp/k/<secret>`）的 AI 助手，以及用户配置的云端 ASR/LLM。入口严守鉴权与最小写入面（MCP 链接默认只读），对不可信录音文本防提示词注入，但不因「理论可绕过」一刀切阉割用户显式开启的能力。
- **信任面 C · 跨租户、匿名公网与公开仓库**：同进程多租户之间、公网未认证入口、以及本公开 Git 仓库与 CI。必须硬隔离、强制认证、零私密泄露。

## 2. 真红线（代码与评审零妥协）

1. **认证与公网暴露**：除 `/api/health` 外，所有 HTTP 与 WebSocket 路由必须校验租户 token（Bearer 或 HttpOnly `SameSite=Lax` cookie，常量时间比对 `hmac.compare_digest`）或 MCP 链接（`server/alldayrec/auth.py`）。空 token 仅允许单租户且绑定回环地址（`127.0.0.1` / `localhost` / `::1`），禁止非回环无认证启动；`tenants.json` 强制 `0600` 权限（`server/alldayrec/tenant.py`）。
2. **多租户硬隔离**：当前租户经无默认值的 `contextvars.ContextVar` 传递，越界抛 `LookupError`；各租户的 `id`、`token`、`data`、`recordings` 与 SQLite 库严格独立，禁止模块级存放按人状态。新增或改动路由必须同步覆盖 `server/test_isolation.py` 与 `server/test_routes_snapshot.py`。
3. **可作废 MCP 链接隔离**：`/mcp/k/<secret>` 只能命中 `/mcp`，禁止回落到普通 API 或 Cookie 认证；库内仅存 SHA-256 哈希与短前缀，响应加 `Cache-Control: no-store`，日志与指标剥离凭证路径且不记录工具参数或转写正文（`server/alldayrec/mcp_links.py`、`mcp_server.py`）。
4. **公开仓与构建安全**：严禁非回环 IP、内网主机名、私人域名、个人姓名/邮箱、密钥、真实设备序列号/UDID 或私有部署路径进入仓库、提交、PR 或构建产物；不在本公开仓注册自建 CI runner（`CONTRIBUTING.md`）；本地 ONNX 模型按固定 SHA-256 校验启动（`server/alldayrec/infer.py`）。
5. **高敏能力默认关闭与不可逆操作保护**：`tenants.json` 的高敏可选能力（`seg_emb`、`voice_tools`、`place`、`place_sensitive`、`sound`、`persona_v2`）默认 `false`，按租户显式开启；破坏性 schema 变更与批量删用户数据不做自动化执行。

## 3. 明确接受的权衡（禁止 AI 过度保守）

- **App 内置调试接口（`app/lib/debug_server.dart`）**：随正式版分发，刻意开放删文件（`POST /bean/delete`）、解绑（`POST /bean/unbind`）、启停录音（`POST /bean/record`）与底层参数（`POST /flags`），且执行后**不自动恢复**原状，由调试者自行控制。边界由「默认关闭 + 手机端手动确认开启 + 底部持久状态条 + 仅监听 `127.0.0.1`（经 USB 转发）+ 8 位随机口令（常量时间比对、不写日志）+ 2 小时自动关闭 + 全量写入 `device-log` 审计」保障——**禁止以防误用为由删减危险端点、加命令白名单或强加自动恢复**。
- **用户自选云端依赖与显式开启能力**：自托管用户主动配置云端 ASR/LLM、接入自用 MCP 助手，或显式启用 `voice_tools`/`place_sensitive` 时，由文档透明说明去向并保留关闭与删数方法，不擅自叠加调用频次上限、内容截断或二次确认墙。
- **审计故障不阻塞主链路**：非核心审计或日志写入异常允许降级继续（如 `DebugServer._log` 吞掉日志写入错误保持调试响应），优先保证核心链路可用并靠可观测性事后排查。

## 4. 安全改动验证要求

- 账号、设备、人物和发言标识只用于定位数据，权限始终由当前租户和调用凭据决定。跨设备关联、补传、导入和后台重算也必须在同一租户内完成。
- 区分录音留存、清除声纹、撤销访问和清理账号数据。验证实际文件、索引、衍生引用和恢复路径；失败项必须可发现，不能仅凭数据库提交宣告清理成功。对外数据处理说明须与当前版本及部署范围一致。

- 涉及认证、租户隔离、MCP 链接或敏感能力开关的改动，必须补充负向测试（验证未认证、跨租户、已作废链接或关闭开关时被拒），并运行 `.agents/skills/verify/SKILL.md` 的隐私扫描与服务端 T1 隔离测试。
