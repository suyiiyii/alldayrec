---
type: how-to
description: "录音设备升级中断、无法开机、蓝牙搜不到，或 App 提示需通过 USB 更新时，如何判断设备型号并通过 USB 线重刷固件恢复。"
---

# 如何用 USB 恢复录音设备

日常更新固件时，请直接在手机 App 的 **我的 › 录音设备 › 固件更新** 里通过蓝牙完成。

只有在以下情况时，才需要用 USB 线接电脑处理：
- 蓝牙升级中途失败、设备从蓝牙列表消失、指示灯异常或设备无响应；
- App 提示需通过 USB 更新（例如 `LR-P1` 或带旧版 `0.6.0` 恢复程序的 DIY 板子，安卓端会为防中断禁用蓝牙升级）。

::: tip 不会丢失卡里的历史录音
通过 USB 重刷固件只会重写设备程序，**不会删除 microSD 卡里已经录好的历史录音**。恢复后连回手机，未同步的录音会自动补传。
:::

## 第一步：先确认你的设备型号

不同录音设备的恢复方式不一样。插 USB 线前，先对照下表确认你的设备类型，避免白插线或误操作：

| 设备类型 | 能否用本页 USB 恢复 | 正确恢复入口 |
|---|---|---|
| **DIY `LR-X1`**<br>Seeed XIAO + SD 模块（`LR-X1-XXXX`） | **可以**<br>U 盘模式拖 `.uf2` | [LR-X1 操作步骤](#lr-x1-进入-u-盘模式) |
| **DIY `LR-P3` / `LR-P1`**<br>`LR-P3`：拨动开关外壳（`LR-P3-XXXX`）<br>`LR-P1`：无开关主板（`LR-P1-XXXX`） | **可以**<br>U 盘模式拖 `.uf2` | [LR-P3 / LR-P1 操作步骤](#lr-p3-进入-u-盘模式) |
| **按键 / 密封款 LR 设备**<br>卡片式或无 USB 数据口机型 | **不走 U 盘刷机** | 按蓝牙是否可搜到分流，见[其他设备说明](#其他设备说明) |
| **安克录音豆**<br>Soundcore Work（`D3200-XXXX`） | **不可以**<br>严禁刷开源固件 | 退出原厂 App 或放仓重置，见[其他设备说明](#其他设备说明) |

```mermaid
%%{init: {'flowchart': {'useMaxWidth': true, 'nodeSpacing': 18, 'rankSpacing': 28, 'padding': 8}}}%%
flowchart TD
    S["升级中断 / 蓝牙搜不到 / 提示 USB 更新"] --> Q1{"App 还能连上且支持蓝牙升级？"}
    Q1 -- "能" --> A1["无需 USB 恢复<br/>App 升级或看排查页"]
    Q1 -- "不能" --> Q2{"是 LR-X1 / LR-P3 / LR-P1？"}
    Q2 -- "是" --> A2["先插数据线看 U 盘<br/>拖入对应 .uf2 恢复"]
    Q2 -- "不是" --> A3["密封 LR：看下方分流<br/>安克：放仓重置"]
```

## 第二步：准备材料（适用于 `LR-X1` / `LR-P3` / `LR-P1`）

开始前准备好以下三样东西：

1. **一根支持数据传输的 USB-C 线**
   - 请务必使用**数据线**，不要使用只能充电的线。用纯充电线插电脑时，充电灯可能会亮，但电脑永远不会弹出恢复 U 盘。
2. **一台电脑**（macOS、Windows 或 Linux 均可），建议直接插在电脑机身 USB 口上，尽量避开无供电的扩展坞。
3. **与你型号完全匹配的 `.uf2` 固件文件**
   - 预编译的各型号 `.uf2` 固件包（`LR-X1.uf2`、`LR-P3.uf2`、`LR-P1.uf2` 等）将在后续 [GitHub Releases](https://github.com/suyiiyii/alldayrec/releases) 正式发布固件标签后提供下载。
   - **现阶段请先按文末「开发者与高级兜底」中的源码步骤构建生成 `zephyr.uf2`**；待 Releases 正式发布固件压缩包后，直接下载对应型号并解压取出 `.uf2` 即可。

::: warning 请核对型号，不要混刷
`LR-X1`、`LR-P3` 和 `LR-P1` 的硬件配置不同，请只拖入与设备型号一致的 `.uf2` 文件（**`LR-P1` 不要刷 `LR-P3` 的固件**，否则无开关的板子会误判为关机状态）。如果不小心刷错了型号，可以重新进入 U 盘模式刷回对应型号的正确固件。
:::

## 第三步：让设备进入 USB 恢复模式（U 盘模式）

进入恢复模式后，电脑的「访达」或「文件资源管理器」里会出现一个新的可移动磁盘，里面通常能看到 `INFO_UF2.TXT` 文件。

::: tip 先直接插线等 5 秒——很多时候不用拆壳，也不用按复位
蓝牙固件升级中途失败后，设备常常已经自动停在 USB U 盘恢复模式。**请先直接用支持数据传输的 USB-C 线连上电脑，等待约 5 秒**：
- 如果电脑上已经弹出 **`XIAO-SENSE`**（`LR-X1`）或 **`NICENANO`**（`LR-P3` / `LR-P1`）磁盘，**直接跳到[第四步](#第四步-拖入-uf2-固件并等待自动重启)**拖入固件即可，完全不需要拆开外壳或按复位。
- 只有插线等待 5 秒后仍未出现 U 盘时，再按下面对应型号的方法手动触发。
:::

### `LR-X1` 进入 U 盘模式

1. 保持 `LR-X1` 用支持数据传输的 USB-C 线连着电脑。
2. 找到 USB-C 接口旁边的**小复位按钮（Reset）**。
3. 用指甲或牙签**快速连按两下复位按钮**（两下间隔在半秒以内）。
4. 等待 1–3 秒，电脑上会出现名为 **`XIAO-SENSE`** 的可移动磁盘。

### `LR-P3` 进入 U 盘模式

先检查电量与开关：插上 USB-C 线充电 1–2 分钟。即使侧边拨动开关处于「关」的位置，`LR-P3` 插着 USB 线时也会保持 USB 口可用（不录音，但可接收固件）。

如果插线 5 秒后未自动出现 `NICENANO` 磁盘，且设备已经卡死、升级中断或无法通过软件触发恢复，请按以下步骤手动进入 U 盘模式：

1. **打开卡扣外壳**：在远离 USB-C 接口的那一端找到外壳上的指甲槽，轻轻撬开顶盖（SD 卡模块与麦克风板固定在盖子一侧，操作时不要拉扯内部细导线）。
2. **轻移电池露出主板背面**：装机时主板元件面朝下，开盖后最先看到的是贴在主板背面的锂电池。**用手指轻轻将电池往一侧掀开一小角**，露出靠近 USB-C 端的那几排焊点即可，切勿用力拉扯电池线。
3. **先核对正反面方向（极其重要）**：主板翻到背面后，**左右两列焊盘会与元件面丝印完全左右互换**！请将 **USB-C 接口朝上**，对照下方示意图确认孔位（从 USB-C 端往下数第 3 孔是 `GND`、第 4 孔是 `RST`）：
   - **开盖后直接看到的背面（无丝印焊点面，USB-C 朝上）**：`GND`（第 3 孔）与 `RST`（第 4 孔）在**左侧那一列**。右侧那一列是麦克风等信号焊点，切勿短接。
   - **如果主板已拆出外壳、看的是元件面（有丝印的一面，USB-C 朝上）**：`GND`（第 3 孔）与 `RST`（第 4 孔）在**右侧那一列**。

<svg viewBox="0 0 600 238" role="img" aria-label="LR-P3 主板背面与正面复位焊盘位置示意图（USB-C 朝上）" style="width:100%;max-width:580px;height:auto;display:block;margin:14px auto;border-radius:10px;border:1px solid #d0d7de;background:#f8fafc;">
  <rect x="0" y="0" width="600" height="238" rx="10" fill="#f8fafc"/>
  <line x1="300" y1="14" x2="300" y2="224" stroke="#cbd5e1" stroke-dasharray="4 4"/>
  <!-- Left Panel: Back (Solder side seen after opening lid) -->
  <text x="150" y="24" text-anchor="middle" font-size="13" font-weight="700" fill="#0f172a">开盖后看到的背面（无丝印）</text>
  <text x="150" y="40" text-anchor="middle" font-size="11" fill="#475569">USB-C 朝上 · 复位焊盘在左侧</text>
  <rect x="112" y="54" width="76" height="156" rx="8" fill="#ffffff" stroke="#64748b" stroke-width="1.5"/>
  <rect x="132" y="47" width="36" height="14" rx="3" fill="#cbd5e1" stroke="#475569" stroke-width="1.2"/>
  <text x="150" y="57" text-anchor="middle" font-size="8.5" font-weight="700" fill="#1e293b">USB-C</text>
  <!-- Left column of Back = B+, hole2, GND, RST, hole5 -->
  <circle cx="122" cy="76" r="4.5" fill="#fef3c7" stroke="#d97706" stroke-width="1.5"/>
  <circle cx="122" cy="96" r="4" fill="#e2e8f0" stroke="#94a3b8" stroke-width="1.2"/>
  <circle cx="122" cy="116" r="5" fill="#dcfce7" stroke="#16a34a" stroke-width="2"/>
  <circle cx="122" cy="136" r="5" fill="#dcfce7" stroke="#16a34a" stroke-width="2"/>
  <circle cx="122" cy="156" r="4" fill="#e2e8f0" stroke="#94a3b8" stroke-width="1.2"/>
  <!-- Right column of Back = signal pads -->
  <circle cx="178" cy="76" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="178" cy="96" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="178" cy="116" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="178" cy="136" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="178" cy="156" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <!-- Labels for Back -->
  <text x="104" y="80" text-anchor="end" font-size="10.5" font-weight="700" fill="#b45309">1: B+（勿碰）</text>
  <text x="104" y="120" text-anchor="end" font-size="10.5" font-weight="700" fill="#15803d">3: GND</text>
  <text x="104" y="140" text-anchor="end" font-size="10.5" font-weight="700" fill="#15803d">4: RST</text>
  <path d="M 110 116 L 106 116 L 106 136 L 110 136" fill="none" stroke="#16a34a" stroke-width="1.8"/>
  <text x="104" y="160" text-anchor="end" font-size="10" font-weight="700" fill="#15803d">轻碰两下</text>
  <text x="196" y="120" text-anchor="start" font-size="10" fill="#64748b">信号焊点</text>
  <text x="196" y="134" text-anchor="start" font-size="10" fill="#64748b">勿短接</text>
  <text x="150" y="192" text-anchor="middle" font-size="10" fill="#64748b">（先轻移电池）</text>
  <!-- Right Panel: Front (Component / silkscreen side) -->
  <text x="450" y="24" text-anchor="middle" font-size="13" font-weight="700" fill="#0f172a">裸板正面（有丝印的一面）</text>
  <text x="450" y="40" text-anchor="middle" font-size="11" fill="#475569">USB-C 朝上 · 复位焊盘在右侧</text>
  <rect x="412" y="54" width="76" height="156" rx="8" fill="#ffffff" stroke="#64748b" stroke-width="1.5"/>
  <rect x="432" y="47" width="36" height="14" rx="3" fill="#cbd5e1" stroke="#475569" stroke-width="1.2"/>
  <text x="450" y="57" text-anchor="middle" font-size="8.5" font-weight="700" fill="#1e293b">USB-C</text>
  <!-- Left column of Front = signal pads -->
  <circle cx="422" cy="76" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="422" cy="96" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="422" cy="116" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="422" cy="136" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="422" cy="156" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <!-- Right column of Front = B+, hole2, GND, RST, hole5 -->
  <circle cx="478" cy="76" r="4.5" fill="#fef3c7" stroke="#d97706" stroke-width="1.5"/>
  <circle cx="478" cy="96" r="4" fill="#e2e8f0" stroke="#94a3b8" stroke-width="1.2"/>
  <circle cx="478" cy="116" r="5" fill="#dcfce7" stroke="#16a34a" stroke-width="2"/>
  <circle cx="478" cy="136" r="5" fill="#dcfce7" stroke="#16a34a" stroke-width="2"/>
  <circle cx="478" cy="156" r="4" fill="#e2e8f0" stroke="#94a3b8" stroke-width="1.2"/>
  <!-- Labels for Front -->
  <text x="496" y="80" text-anchor="start" font-size="10.5" font-weight="700" fill="#b45309">1: B+（勿碰）</text>
  <text x="496" y="120" text-anchor="start" font-size="10.5" font-weight="700" fill="#15803d">3: GND</text>
  <text x="496" y="140" text-anchor="start" font-size="10.5" font-weight="700" fill="#15803d">4: RST</text>
  <path d="M 490 116 L 494 116 L 494 136 L 490 136" fill="none" stroke="#16a34a" stroke-width="1.8"/>
  <text x="496" y="160" text-anchor="start" font-size="10" font-weight="700" fill="#15803d">轻碰两下</text>
  <text x="404" y="120" text-anchor="end" font-size="10" fill="#64748b">信号焊点</text>
  <text x="404" y="134" text-anchor="end" font-size="10" fill="#64748b">勿短接</text>
  <text x="450" y="192" text-anchor="middle" font-size="10" fill="#64748b">（丝印朝上）</text>
</svg>

4. **快速短接两下复位焊盘**：保持 USB-C 数据线插在电脑上，用金属镊子尖端或短导线**快速轻触第 3 孔（`GND`）与第 4 孔（`RST`）两下**（两下间隔在半秒以内，触碰后立刻松开；如果你的板子自带小复位按钮，直接快速连按两下即可）。
5. 等待 1–3 秒，电脑上会出现名为 **`NICENANO`** 的可移动磁盘。

::: warning 操作注意
- **不要一直短接 `RST` 和 `GND`**，持续短接会让主板一直停在复位状态，必须「碰一下、松开、马上再碰一下」。
- 金属镊子只接触第 3、4 孔（`GND` 与 `RST`），**不要碰到同一列最上方挨着 USB-C 外壳的电池正极（`B+`）焊盘**，避免短路；轻移电池时不要拉扯焊线。
:::

## 第四步：拖入 `.uf2` 固件并等待自动重启

1. 打开电脑上刚出现的 **`XIAO-SENSE`**（`LR-X1`）或 **`NICENANO`**（`LR-P3` / `LR-P1`）磁盘。
2. 将对应型号的 `.uf2` 文件**直接拖入**这个磁盘（或复制粘贴进去）。
3. **复制过程中请勿拔掉 USB 线。**
4. 几秒后，设备写完固件会**自动重启**，这个可移动磁盘会随之自动消失——这代表刷写已经完成。

::: tip macOS 弹出「磁盘未正常推出」是正常现象
在 Mac 上拖入 `.uf2` 后，设备在写入最后一刻会立刻重启，系统因此可能提示「磁盘未正常推出」或复制进度条末尾报错。只要拔线或拨开开关后设备指示灯恢复正常，就可以忽略这条提示。
:::

## 第五步：核对灯效并重新连接 App

1. **核对指示灯**（`LR-P3` 请先把电池放平、确认无压线后合回外壳，并将侧边拨动开关拨到**「开」**保持 0.5 秒以上）：

| 状态 | `LR-P3`（红灯） | `LR-X1`（彩色灯） |
|---|---|---|
| 刚开机 / 开始录音 | 常亮 1 秒 | 依次闪红、绿、蓝、白 |
| 未绑定手机 | 每秒闪 1 下 | 蓝灯闪烁 |
| 录音中（手机已连） | 每 3 秒闪 1 下 | 蓝灯常亮 |
| 录音中（仅写卡） | 每 3 秒闪 2 下 | 红灯常亮 |
| 存储卡异常 / 无卡 | 每 3 秒闪 3 下 | 请在 App 查看卡状态 |
| 充电中 | 旁边蓝灯亮 | 绿灯闪烁 |

2. **回到手机 App 连接**：
   - 打开 App 的 **我的 › 录音设备**。
   - 设备的蓝牙名（`LR-X1-XXXX`、`LR-P3-XXXX` 或 `LR-P1-XXXX`）跟着芯片走，重刷固件后不会变化。
   - 如果之前绑定过但一直连不上：在 iPhone 上先前往 **设置 › 蓝牙 › 设备名 › 忽略此设备**，再回到 App 重新绑定，详见[如何绑定录音设备](./bind-recorder.md)。
3. **检查存储卡与历史录音**：
   - 历史录音保存在 microSD 卡中，重刷固件不会删除它们。
   - 如果恢复后 App 提示存储卡「未格式化」或「无法识别」，或 `LR-P3` 红灯每 3 秒闪 3 下，说明是存储卡本身的文件系统或接触问题，请按[常见问题：存储卡排查](./troubleshooting.md#存储卡显示「未格式化」)处理。

## 其他设备说明

如果你使用的不是 `LR-X1` / `LR-P3` / `LR-P1`，请不要尝试通过电脑 U 盘拖入开源 `.uf2` 文件：

- **带按键 / 密封款 LR 录音设备**：
  - **常规升级与配对重置**：平时通过 App 的 **录音设备 › 固件更新** 升级（电量低于 20% 时默认拦截以防中途断电）。出现配对异常或换手机时，先充电，再尝试**长按设备按键 10 秒**重置蓝牙配对——**用原账号重新绑定不会删除录音**（换其他账号重绑并确认才会清空录音）；iPhone 需先在系统 **设置 › 蓝牙** 里「忽略此设备」后再重绑。
  - **升级中断后怎么分流**：
    1. **设备仍在 App 里能连上 / 搜得到**：回到 App 重新发起蓝牙固件更新即可。
    2. **设备已从蓝牙列表消失，或卡在升级中再点升级也连不上**：
       - 采用双分区自动回滚的新固件，如果新固件没能正常启动，断电或重启后会自动退回旧版固件恢复工作；
       - 如果有 USB 数据口（DIY 板子），请按本页步骤接电脑走 USB 恢复；
       - 如果是**无 USB 数据口的密封款**，静置等待电池彻底耗尽自动硬件复位后再重新充电尝试连接；若仍无反应，请展开文末开发者兜底或联系设备制作者协助处理。
- **安克录音豆（Anker Soundcore Work / `D3200`）**：
  - 安克录音豆属于厂商成品硬件，**不支持通过 USB 刷入 AllDayRec 开源固件**。
  - 连不上或异常时，先彻底退出安克原厂 App（或关闭原厂 App 的蓝牙权限），确认电量充足；若仍无响应，请将录音豆放回充电仓，按安克官方说明在仓内长按重置或用原厂 App 检查更新。日常使用说明见[如何绑定录音设备：安克录音豆](./bind-recorder.md#安克录音豆)。

## 常见问题（FAQ）

### 插上电脑后，一直没有出现 `XIAO-SENSE` 或 `NICENANO` 磁盘

按以下顺序逐项排查：

1. **换一根确认能传数据的 USB-C 线**：这是最常见原因。很多充电线缺少数据芯，插上后充电灯会亮，但电脑完全识别不到设备。
2. **换一个电脑直连 USB 口**：不要通过无供电扩展坞或转接头，优先直接插在电脑机身接口上。
3. **核对双击节奏与正反面**：只按（或短接）一下只会普通重启，必须**快速连按/连碰两下**（间隔小于半秒）；`LR-P3` 开盖后从背面操作时，务必确认短接的是**左侧**第 3、4 孔。
4. **先充几分钟电**：电池彻底放空保护时，刚插线可能来不及响应，先充电 3–5 分钟再试。

### Mac 提示「磁盘未正常推出」，是不是刷失败了？

不是。`.uf2` 文件写完后设备会自动断掉 U 盘并立刻重启运行新固件，macOS 来不及执行常规推出流程，所以会弹出提醒。只要拔线或拨开开关后指示灯按正常节奏闪烁、App 能连上，就说明已经刷写成功。

### 不小心拖入了错误型号的 `.uf2` 文件怎么办？

可以重新双击复位按钮（`LR-X1`）或快速短接两下 `RST` 与 `GND`（`LR-P3`），让恢复 U 盘重新出现，再刷回对应型号的正确 `.uf2` 文件。

### 反复尝试后还是没反应、电脑完全认不到设备

如果更换多根数据线和 USB 口、确认充电且多次双击复位后依然没有任何盘符出现，可能是主板恢复程序异常、全新空白主板尚未烧录恢复程序，或存在焊点松动/硬件供电故障。请展开下方开发者兜底说明，或按硬件文档检查焊接与主板供电。

::: details 开发者与高级兜底（源码构建 / 命令行刷写 / 空白板烧录）

本节仅面向自行编译固件或排查底层故障的开发者，普通用户无需操作。

- **从源码构建 `.uf2` 固件**（需要 nRF Connect SDK v2.7.0）：
  - `LR-X1`：`cd firmware/devkit && ./lr.sh build sdmod`（产物：`build/lr-sdmod/zephyr/zephyr.uf2`）
  - `LR-P3`：`cd firmware/devkit && ./lr.sh build promicro-p3`（产物：`build/lr-promicro-p3/zephyr/zephyr.uf2`）
  - `LR-P1`：`cd firmware/devkit && ./lr.sh build promicro`（产物：`build/lr-promicro/zephyr/zephyr.uf2`）
  - 构建完成后，可直接将 `zephyr.uf2` 拖入 U 盘恢复（macOS、Windows、Linux 通用）。
- **免拆壳命令行刷写（仅适用于 macOS，且须先完成上述 `./lr.sh build`）**：
  - 固件仍在运行时，开机约 10 秒后会启用 USB 串口；串口收到 **1200 bps** 波特率触碰会自动重启进入 U 盘恢复模式，可在 macOS 上直接执行：
    - `LR-X1`：`cd firmware/devkit && ./lr.sh flash sdmod`
    - `LR-P3`：`cd firmware/devkit && ./lr.sh flash promicro-p3`
    - `LR-P1`：`cd firmware/devkit && ./lr.sh flash promicro`
  - 若设备当前固件未开启 USB 串口、但蓝牙仍在广播，`./lr.sh flash` 也会尝试经蓝牙通知进入 U 盘模式（`lr_dfu.py --uf2`）。
- **无恢复程序 / 恢复程序损坏 / 无 USB 恢复口的自定义板卡**：
  - 需要通过 SWD 调试接口重新烧录底层恢复程序与配置（以及双分区 MCUboot 固件），具体工具链与命令请参考仓库内源码文档：
    - 固件构建、刷写与双分区 MCUboot 说明：[`firmware/devkit/README.md`](https://github.com/suyiiyii/alldayrec/blob/main/firmware/devkit/README.md)
    - `LR-P3` 硬件引脚、叠层与危险区说明：[`hardware/lr-p3/README.md`](https://github.com/suyiiyii/alldayrec/blob/main/hardware/lr-p3/README.md)
    - 自研板卡定制引导说明：[`firmware/bootloader-r2c/README.md`](https://github.com/suyiiyii/alldayrec/blob/main/firmware/bootloader-r2c/README.md)

:::

## 相关页面

- [如何绑定录音设备](./bind-recorder.md)：首次绑定、换手机保留录音、重置配对与安克录音豆说明。
- [如何排查常见问题](./troubleshooting.md)：存储卡显示「未格式化」或「无法识别」、连不上服务器等常见故障排查。
- [录音设备硬件](../reference/hardware.md)：`LR-X1` / `LR-P3` 硬件规格、开关与灯效说明。
