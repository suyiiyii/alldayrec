# AGENTS.md

AllDayRec（`suyiiyii/alldayrec`）是开源、自部署的全天录音与个人记忆项目。本文件是仓库根级 Agent 入口；根目录同时保留相对软链 `CLAUDE.md -> AGENTS.md`，让主流客户端无需双份维护即可读到同一份入口：

- **Codex / OMP / pi / Antigravity**：自动读取根目录 `AGENTS.md`（OMP 与 pi 在同目录优先加载 `AGENTS.md`，不会重复注入 `CLAUDE.md`）。
- **Claude Code**：通过相对软链 `CLAUDE.md -> AGENTS.md` 读取本文件，并继续独立叠加开发者本机的本地私有配置。

## 开发入口

先定位所改的业务对象，再看对应的当前实现和回归用例。目标设计与已发布能力分开维护。

- [目标架构](docs/ARCHITECTURE.md) 给出模块职责、依赖方向和故障恢复边界。新增写入路径前，先找已有的业务入口。
- [领域模型](docs/DOMAIN.md) 定义实体身份、归属、修订和删除。改动采集、转写、对话、人物或记忆时，用其中的场景验收。
- [两端共用协议规格](docs/PROTOCOLS.md) 约定本地发现、配对与验真、冻结 App 扩展接口、WebView 桥接、BLE 命名放宽与自制 LR 板 `0x40–0x5F` 通用命令通道。
- 改动 AI 的提取、推断、展示或提醒时，先读 [AI 产品原则](docs/PRODUCT.md#ai-产品原则)，按 [AI 架构](docs/AI.md) 找到负责写入和读取的模块，再按 [AI 输出验收](docs/DESIGN.md#ai-输出验收) 核对用户实际看到的内容。
- [当前数据流](docs/explanation/architecture.md)、[对象与处理循环](docs/explanation/domain-model.md)、[存储格式](docs/reference/data.md) 和运行代码描述现状。迁移中以测试证明新旧行为的差异，分批同步中英文使用文档。

## 原则文档（按需读取，每篇 ≤70 行）

改动涉及产品方向、界面文案、数据建模或安全边界时，先读对应原则文档：

- [docs/PRODUCT.md](docs/PRODUCT.md)：定位、核心产品原则、非目标、何时必须停下来问人。
- [docs/DESIGN.md](docs/DESIGN.md)：品牌与两层文案、390px 交互品味、数据与工程品味。
- [docs/SECURITY.md](docs/SECURITY.md)：三层信任模型、真红线、明确接受的权衡（防过度保守）。

## 验证与开发入口

- **验证闭环与隐私扫描**：提交、推送或更新 PR 前，先加载根路由技能 [`.agents/skills/verify/SKILL.md`](.agents/skills/verify/SKILL.md)（Claude Code 经相对软链 `.claude/skills/verify` 自动发现），按改动路径执行 `server/`、`web/`、`app/` 对应子包的 `verify` 闭环，并如实报告实测命令与结果。
- **架构与提交规范**：模块边界、CI 门禁、发布构建与提交格式（英文 `[type][Area] subject`，≤72 字符，不写 `Co-authored-by`，二进制文件不入 `main`）见 [CONTRIBUTING.md](CONTRIBUTING.md)；领域模型与数据去向见 [docs/explanation/domain-model.md](docs/explanation/domain-model.md) 与 [docs/explanation/privacy.md](docs/explanation/privacy.md)。
- **公开仓库底线**：严禁非回环 IP、内网主机名、私人域名、个人姓名/邮箱、密钥、真实设备序列号/UDID 或私有部署路径进入仓库、提交说明或 PR。
