---
type: explanation
description: "服务器里有哪些对象（上传块、定稿段、句子、对话、总结、声音、人），它们靠什么关联，三层转写和两层 AI 各读写什么，以及定稿循环怎样切段、提交、重试和续跑。"
---

# 领域模型：块、句子和对话

本页讲服务器里有哪些对象、它们之间是什么关系、处理循环怎样推进。组成部分和音频怎么进来见[架构与数据流](./architecture.md)；每张表存什么见[数据目录](../reference/data.md)。

本页的每个事实都来自 `server/alldayrec/` 下的代码，括号里写出文件名。

## 两种「块」

「块」这个词在代码里指两样东西，它们之间没有对应关系。

| | 上传块（piece） | 定稿段（final piece） |
|---|---|---|
| 是什么 | 客户端上传的一个音频文件 | 定稿层一次送给语音识别引擎的一段音频 |
| 谁切的 | 客户端。App 在前台每块 1 秒，后台 20 秒，安卓熄屏 60 秒；有网页在看实时页时，后台和熄屏都不超过 2 秒（`routes_upload.py` 的 `SLICE_*_S`）。导入的整段录音文件也是一个块 | 服务器，在停顿处切（`segmenter.py` 的 `next_cut`），最长 300 秒（`CHUNK_S`） |
| 存在哪 | 字节原样追加到这台设备这个小时的文件里，索引在 `pieces` 表（`audio.py`） | 只在内存里，最多保留 900 秒音频（`BUFFER_S`）。处理完只留下 `processed_audio` 里的覆盖记录和 `<日期>.passes.jsonl` 里的一行引擎原始输出 |
| 唯一键 | `(device, start_ms)` | 没有 |

服务器把一台设备的所有上传块拼成一条按时间排好的音频流（`audio.stream`），定稿层在这条流上自己找切点。所以一个定稿段可以跨几十个上传块，一个长的导入块也会被切成很多个定稿段。

手机问服务器有这台设备哪些音频时（`GET /api/coverage`，`audio.coverage`），服务器把上传块合并成一段段时间范围：相隔不超过 9 毫秒（`COVERAGE_GAP_MS`）的块算一段。豆子对时一步最多挪 9 毫秒，录音器一帧是 10 毫秒，所以缺一帧也会作为缺口返回，手机会再读一遍。录音器对时或豆子大幅对时挪得更多时，段也会断开，代价只是手机多读几秒。

## 对象

几乎所有对象都带一台设备（`device` 或 `source`）和一个时间范围。下面四张表按音频、文字、AI、人分组，列出每个对象是什么、唯一键、存在哪、谁创建、谁修改、什么时候结束。

### 音频侧

| 对象 | 是什么 | 唯一键 | 存在哪 | 谁创建 | 谁修改 | 生命周期 |
|---|---|---|---|---|---|---|
| 上传块 | 一次上传的音频 | `(device, start_ms)` | `pieces` 表 + `recordings/chunks/<设备>/<日期>/<HH>.<扩展名>` | `POST /api/chunks`（`audio.save`、`audio.save_file`） | 同一设备、同一开始时刻再传一次更长的，替换这一行；一样长或更短的不替换 | 按原音保留期清理 |
| 历史对话音频 | 旧版独立 Opus 文件 | `(conv_id, part)` | `conversation_audio` | 旧版本 | 新录音按小时写入 | 按保留期清理 |
| 定稿段 | 定稿层一次送给引擎的音频 | 无 | 内存 | `device_pipeline.py` 的 `final_piece` | — | 提交后从内存里丢掉 |
| 处理覆盖 | 本设备已处理的时间范围，含停顿 | `(device, start_ms, end_ms, layer)` | `processed_audio` | 定稿段提交（`final`）或迟到区间提交（`late`） | 补传时只检查本设备的覆盖 | 保留，旧版 `standby` 仍计入覆盖 |
| 迟到区间 | 到得太晚、定稿层已经读过去的一段音频。上传块只有读取位置之前的部分算，之后的部分照常进实时流 | `id` | `late_spans` | 上传时判定为迟到（`late_store.record`）、历史补扫（`late_backfill.py`） | 迟到处理器：拆分、改状态、记重试 | `waiting` → `processing` → `done`，或 `deferred`、`failed`（重试：`late_store.requeue`，回到 `waiting`） |
| 设备进度 | 每台设备的游标和标志 | 键名 | `kv` 表 | 处理流程、上传接口 | 同左 | 见下文[处理循环](#处理循环) |

`kv` 里和一台设备 `<d>` 有关的键：

| 键 | 含义 | 写入的代码 |
|---|---|---|
| `finalized_to:<d>` | 定稿层处理到的时刻（到微秒） | `device_pipeline.py` 的 `commit` |
| `open_conversation:<d>` | 正在进行的对话，连同它的句子 | `commit` |
| `draft_to:<d>` | 草稿层出到的时刻 | `publish_drafts`、`draft_pass` |
| `live:<d>` | 正在进行的对话的实时分析 | `live_update`；对话结束时清空 |
| `read_to:<d>`、`read_end:<d>` | 定稿层的读取器拿到的最后一块的开始和结束 | `audio.stream` |
| `hold:<d>` | 手机说还有更早的音频要补传，定稿层在这一刻前等着 | `audio.hold`、`audio.held` |
| `end_at:<d>` | 录音设备停录的时刻 | `POST /api/chunks/end` |
| `first_bind:<d>` | 这台设备第一次绑定的时刻（unix ms）：从这一刻起它的音频都算这个账号的，换手机重新绑定、解除绑定都不改它。第一次用到时定下：这台设备最早一条 App `connect` 事件；没有 connect 才用最早一块音频（块的时间可能是豆子没对时的时钟），都没有就返回当时、不存，等第一条 connect 或第一块音频到了再定 | `db.first_bind`（`GET /api/coverage`、带 `connect` 的 `POST /api/device-log`） |

### 文字侧

| 对象 | 是什么 | 唯一键 | 存在哪 | 谁创建 | 谁修改 | 生命周期 |
|---|---|---|---|---|---|---|
| 句子 | 定稿的一句话：时间、说话人、文字 | 新定稿沿用 `f` 加毫秒时间前缀，后接不透明后缀。客户端应保存完整 `id` 和 `source`。旧行沿用原 ID | `sentences` | 定稿段提交（`db.replace_sentences`）；迟到区间提交（只插入，`late = 1`） | 只改说话人：对话结束时整段重新认人（`relabel_rows`）、改名、单句改人、迟到合并时的标签对齐。服务端代码不改文字 | 一直保留 |
| 草稿句子 | 草稿层出的句子 | `id` 是 `d` 加开始时刻 | `drafts` | 草稿层 | — | 定稿覆盖这段时间后页面不再显示，表里仍保留 |
| 对话 | 一段按停顿归在一起的句子 | 优先用 `cYYYYMMDDHHMMSS`，若已被现存对话或旧链接占用则加唯一后缀 | 进行中：`kv` 的 `open_conversation:<d>`；结束后：`conversations` | `Grouper`（`conversations.py`）关闭时由 `commit` 写入；迟到层新建；长对话切开时，后面几段新建（`split.py`） | 改名改 `participants`；迟到合并改起止、句数、说话秒数 | 被合并或撤销切分时删除，留下一条 `conversation_aliases` |
| 对话别名 | 被合并掉的对话 `id` 指向保留的对话，连同说话人标签的映射 | `old` | `conversation_aliases` | `late_merge.merge`（迟到音频把两段连起来，或撤销切分） | — | 一直保留：旧链接靠它跳到新对话（`db.resolve_conversation`） |
| 分界 | 长对话被切开的位置，迟到音频不会跨它合并 | `(device, at)` | `walls` | `split.py` | 撤销切分时删除 | — |

### AI 侧

| 对象 | 是什么 | 唯一键 | 存在哪 | 谁创建 | 谁修改 | 生命周期 |
|---|---|---|---|---|---|---|
| 实时分析 | 进行中对话的议题时间线，一个多轮对话的 Agent 维护 | 设备 | 进行中：`kv` 的 `live:<d>`；对话结束时：`timelines` | `device_pipeline.py` 的 `live_update`（`live.py`） | 每多 120 秒新语音重算一次（`LIVE_EVERY_S`） | 对话结束时存进 `timelines`，`kv` 清空 |
| 总结 | 对话的标题、摘要、要点、待办、决定、标签，以及哪些句子是对 AI 说的、外放的（`media_spans`）、广播和提示音（`broadcast_spans`，租户开了 `media_view`；用户「改回现场」的记在 `live_spans`，重新生成时保留） | `conversation` | `summaries`（`body` 是 JSON） | 对话关闭时写一行 `pending`（`commit`），总结 worker 生成（`summaries.py`） | 改名、改人、迟到合并后重写 | `pending` → `done` 或 `failed` |
| 待办 | 总结里的一条待办 | 对话 `id` 加说出它的时刻，同一时刻第二条起加 `#2`、`#3`；重新生成后靠 `preserve_todos` 保住原 `id` | `summaries.body` 的 `todos`，没有单独的表 | 总结 | 重新生成总结 | 随总结 |
| 待办标记 | 待办上的「完成」或「不对」 | 待办 `id` | `todo_marks` | 网页 | 删除这一行就是撤销 | — |
| 收起提醒 | 收起后仍可查看原话，结果可以未知 | 待办 `id` | `todo_dismissals` | 网页 | 撤销收起后移除该标记 | — |
| 自动标记 | 自动判定的完成、取消、可能不需要了、提示，带理由、原句和模型 | 待办 `id` | `todo_auto` | `todo_auto.py`（摘要之后、每天一次） | 撤销只填 `undone_at`，行不删；手动标记优先 | `undone_at` 为空才算数 |
| 重复待办 | 几段对话里说的同一件事 | 待办 `id` 指向组里最早的一条 | `todo_same` | `todo_auto.py` | 只合并，不拆 | — |
| 收藏 | 收藏的一句定稿 | 句子 `id` | `stars`，另记设备和开始时刻；所在对话读的时候现查（旧收藏存了 `conv`） | 网页 | 切分、合并时改旧收藏的 `conv` | 取消收藏时删除 |
| 上报 | 用户说某一句哪里有问题 | 自增 `id` | `reports`，存那一句当时的快照、设备和开始时刻；所在对话读的时候现查 | 网页 | — | 一直保留 |
| 反馈 | 用户说总结哪里错了 | 无 | `feedback` | 网页 | — | 一直保留，写下一次总结时读 |
| 称呼线索 | 每个标签在对话里被怎么称呼，只用于建议名字 | `conv` | `name_hints` | 总结完成后（`hints.py`） | 改名时跟着改 | — |
| 人物卡片 | 一个有名字的人的介绍，每行带出处 | `name` | `profiles` | 人物页（`profiles.py`） | 这个人参加的对话总结完成后更新 | — |
| 待办门控 | 候选待办的 L0 规则与 5 维大模型准入判定 | 待办 `id` | `todo_gate` | `todo_gate.py`（租户 `todo_gate` 为 `shadow` / `on`） | 用户点「恢复」写 `restored_at`；已判过的不重判 | 不删除原始待办 |
| S1 策展记录 | 语义哨兵与 Curator Agent 对插播通话的查证与拆段审计 | 自增 `id` | `curations` | `curator.py`（租户开了 `curator`） | 无损撤回时写 `unsplit_at` | 一直保留 |
| L2 同场聚合 | 将被打断/短暂离席后续接的多段 L1 对话折成统一视图 | `id` | `episodes`、`episode_members` | `episodes.py`（租户开了 `episodes`，成员 ≥ 2） | 新续接段并入或重算统一摘要 | 一键无损拆回（`unmerge`）标 `unmerged`，恢复 L1 展示并写防重聚锁 |
| 每日回顾 | 前一天的回顾 | 日期 | `kv` 的 `recap:<日期>` | `recap_schedule.py` | 迟到音频改动那天的对话后标为过时 | — |

### 人侧

| 对象 | 是什么 | 唯一键 | 存在哪 | 谁创建 | 谁修改 | 生命周期 |
|---|---|---|---|---|---|---|
| 说话人标签 | 一句话是谁说的：「我」、人名、`S1` `S2`…，或 `S?`（未知） | — | `sentences.speaker` | 定稿时由声纹聚类给出（`diarist.py`、`transcript.py` 的 `label_sentences`） | 见下文[说话人标签](#说话人标签) | 随句子 |
| 声音 | 一段对话里一个标签的平均声纹和一段示例音频 | `(conv, label)`，别处写成 `conv\|label` | `voices` | 每 5 分钟给最近 3 天结束的对话补算（`routes_voices.py` 的 `voices_loop`）；迟到层 | 改名时跟着标签走 | — |
| 不是这个人 | 一个声音被标成「不属于这一组」 | `(voice, grp)` | `apart` | 人物页的「不是」「拆开」 | 改名、合并时跟着改 | — |
| 声音样本 | 一个有名字的人的声纹：最多 5 个样本，聚类跟最近的那个比 | `name` | `people`（均值）、`people_samples` | 第一次有句子学进这个名字 | 每学一句或撤一句，从 `enrolled` 重新生成：每段对话一个样本，最像的两两合并，直到剩 5 个（`bank.py`） | — |
| 声纹来源 | 一个人的声纹是从哪句学来的，一句一行 | 无；`row` 是句子的 `rowid` | `enrolled` | 改名后学声纹（`enroll`） | 改走、撤销时删掉对应行 | — |
| 别名 | 一个人的另一个称呼 | `alias` | `aliases` | 网页 | — | — |
| 人物 | 显示名、昵称、角色和历史录音使用的固定标签 | `id` | `contacts` | 对话出现已命名说话人或在人物页新增 | 按 ID 编辑人物属性 | 清除声纹后保留 |
| 人物分组 | 从成员到上级人物的可撤销关联 | `member_id` | `person_links` | 合并两个分组的根人物 | 按对应的 `feedback_id` 撤销 | 两个旧 ID 都能继续访问 |
| 人物反馈 | 编辑属性、纠正发言归属、合并人物的记录 | `id` | `person_feedback` | 用户操作 | 撤销追加记录 | 重新生成画像和清除声纹后保留 |
| 声纹库 | 物理隔离的生物特征向量（ReDimNet2 B6，每对话最多一票） | `(name, role, model_version, source_conv_id)` | `voiceprint_vault` | 确认声纹卡片或改名学习（`voiceprints.py`） | 按声纹策略维护 | `DELETE /api/voiceprints` 一键原子清空 |
| 「我」的声纹 | 录音者本人 | — | data 目录下的 `owner-redimnet2.npz` | 「哪个是你」卡片、「这是你吗」卡片，或把标签改成「我」 | 同左 | `DELETE /api/voiceprints` 一并清空 |

两个人可以同名。人物页显示昵称、角色和录音标签以供区分。纠正一段对话、单句或一组声音的归属时可以传 `person_id`。手动输入名称并启用 `check` 时，遇到重名要先选人。旧客户端仍可传原来的录音标签。

`GET /api/people/{person_id}` 汇总分组内的成员和对话，同一段对话只列一次。合并保留双方原来的录音标签、画像和声音样本。服务重启后也可以撤销合并，恢复原分组。编辑显示名不改历史转录。纠正说话人会改变发言归属，依赖这一归属的旧画像随之失效。

## 关系

### 按设备和时间关联

发言和录音主要按设备与时间关联。建表和升级由 `db_schema.py` 管理，连接和事务由 `db_connection.py` 管理。部分引用有显式外键，例如声纹库关联联系人。对话与待办等业务引用由写入方在同一事务中维护。

- **一句话最多归入一个当前对话**。`db.conversation_records` 在读取时按设备和发言起点确定归属。起点恰好等于一段的结束和另一段的开始时只归后一段。与搜索保持一致，范围重叠时取开始最晚者，同一开始时刻以较大的对话 `rowid` 解开平局。未记录设备的历史对话可匹配多个音源。没有归属的短句仍保留在转写中。
- **对话由 `Grouper` 切出来**（`conversations.py`）。它按时间顺序吃定稿句子：和上一句之间停顿满 300 秒（`GAP_S`）、对话满 4 小时（`MAX_S`）、录音设备停录，或者 20 分钟没有任何事件（`IDLE_S`，兜底），就关闭当前对话。说话不到 10 秒（`MIN_S`）的对话直接丢掉，句子还在。未知说话人的有效发言计入时长，仍保持匿名。已标明的远处、外放及非语音占位符不计入。
- **定稿段和对话是多对多**。一个定稿段的句子可以先关掉一个对话、再开始下一个；一个长对话跨很多个定稿段。
- **上传块和句子也只按时间对应**。播放一句话时，服务器按它的设备和起止时刻从上传块里现切音频（`audio.cut`）。

### 按键关联

- **总结、实时分析和对话一对一**：`summaries` 和 `timelines` 都以对话 `id` 为主键。实时分析只在有网页看着时才有，所以一个对话有 0 或 1 个。
- **待办标记指向总结里的待办**，不指向句子。待办 `id` 由对话 `id` 和说出它的时刻拼成；重新生成总结时，`db.preserve_todos` 按文字（或原话）、负责人和对象唯一匹配，把旧 `id` 钉到新待办上，匹配不上但已标记的旧待办原样保留。
- **收藏指向句子 `id`**，另存设备和开始时刻。查收藏时按「这个 `id`、在这台设备上」找句子；所在对话不存（只有改动前的旧收藏存了 `conv`），读的时候现查：同一台设备上起止包含这句开始时刻的已结束对话（没记设备的旧对话不算），不写回库（`db.conv_at`）。切分处前一段的结束和后一段的开始是同一刻，这一刻归后一段（开始最晚的那段）。所以切分、合并后归属自动跟着变。查不到就是「不在任何对话里」：对话还在进行，或者这句落在切分处的停顿、话太少没成对话、停了马上又开的那一刻；网页按时间跳到实时页。上报存的是那一句的快照，句子以后重写了也还在，开始和结束统一存到毫秒；读的时候不合格的快照逐条跳过并记日志；页面传来的对话不用（页面打开后对话可能刚被切开）。
- **声音指向「对话 + 标签」**，`apart` 指向声音，`enrolled` 指向句子的 `rowid` 和人名。

### 发言 ID 和历史引用

实时定稿与迟到补传都由 `db.identify_finals` 分配发言 ID。来源设备、发言起止时间、原始转写和同批相同发言的次序参与生成。即使两人同一毫秒说相同的话，分成两次发言后也可分别标记。修改说话人、切分对话和合并对话保持 ID 不变。旧 ID 优先精确匹配。只给出旧时间前缀时，可在来源明确、候选唯一时定位新记录。收藏和单句改人遇到歧义时返回 409，请刷新后使用完整 ID。

- 正常处理按进度续跑。手动回退 `finalized_to` 强制重写已有定稿时，`db.replace_sentences` 删除再插入。时间或文字变化会使 ID 改变，旧收藏可能找不到原句。
- 旧版声纹来源 `enrolled` 和内存改名撤销仍依赖 SQLite 的 `rowid`。强制重写可能使这些引用失效。升级不会重写历史发言。

迟到层插入的句子标了 `late = 1`，`replace_sentences` 不删它们，也不插入和它们时间重叠的新句子。

### 说话人标签

1. **定稿时在对话内编号**。每台设备的定稿层有一个 `Diarist`，每来一句就把当前对话的声纹重新聚类：聚类的平均声纹接近「我」的声纹，标「我」；接近 `people` 里某个人，标这个人的名字；否则标 `S<n>`。很短的发言可能无法分人。音乐标签不覆盖说话人。对话关闭时，`Diarist` 清空，下一个对话从 `S1` 重新编号。所以 `S1` 只在一段对话里有意义。
2. **对话关闭时整段重新认人**。`relabel_rows` 拿整段的声纹再分一次，改掉不一致的标签，然后才写进 `conversations`。
3. **之后由人改名**。改名（`POST /api/conversation/{id}/rename`）在一个事务里改这个对话里这个标签的句子、`participants`、声音、`apart` 和称呼线索，然后重写总结。新名字是人名时，再从这些句子里挑最多 20 句学进 `people`，每句在 `enrolled` 记一行；同一租户所有设备的 `Diarist` 也立刻学到，后面的对话直接认出这个人。网页上手打的名字先查重（`check`）：已有同名的人，或这个声音的声纹很像另一个已命名的人，先问是合并还是新建；改名后回答里带上之前还没命名、听着是同一个声音的对话（`also`），点「一起改」就按人物页的命名（`POST /api/speakers/name`）一起改掉。那张卡听着像两个人时只带上和这段同一半的声音；一次撤销连同这次改名一起改回。

改名不另写一张改名记录表。撤销靠内存里最近 20 次改名的快照（`UNDO_KEEP`），服务器重启后就没有了；持久留下的痕迹是 `enrolled` 里学到的句子。`conversation_aliases` 记的是对话合并，不是改名。

### 关系图

下面三张图里，实线是存了对方的键；虚线是按设备和时间现查，没有存键。

#### 音频和文字

```mermaid
erDiagram
    pieces {
        text device PK
        int start_ms PK
    }
    final_piece {
        text device
        time from_to "只在内存"
    }
    late_spans {
        int id PK
        text status
    }
    drafts {
        text source
        text id
    }
    sentences {
        text source
        text id
        text speaker
    }
    walls {
        text device PK
        text at PK
    }
    conversation_aliases {
        text old PK
        text new
    }
    processed_audio {
        text device PK
        int start_ms PK
        int end_ms PK
        text layer PK
    }
    conversations {
        text id PK
        text device
    }

    pieces }o..o{ final_piece : "时间重叠"
    final_piece ||..o{ processed_audio : "提交时写下"
    pieces }o..o{ late_spans : "迟到的部分"
    final_piece ||..o{ sentences : "提交时写下"
    late_spans ||..o{ sentences : "late_job"
    drafts }o..o{ sentences : "finalized_to 之后才显示"
    sentences }o..o| conversations : "同设备、开始时刻在起止内"
    walls }o..|| conversations : "切开的位置"
    conversation_aliases }o--|| conversations : "new"
```

#### 对话上的 AI 和引用

```mermaid
erDiagram
    conversations {
        text id PK
        text device
    }
    summaries {
        text conversation PK
    }
    sentences {
        text source
        text id
        text speaker
    }
    timelines {
        text conversation PK
    }
    name_hints {
        text conv PK
    }
    feedback {
        text conv
    }
    todo_dismissals {
        text id PK
        text conv
    }
    todo_marks {
        text id PK
        text conv
    }
    stars {
        text id PK
        text device
        text start
        text conv
    }
    reports {
        int id PK
        text device
        text start
    }

    conversations ||--o| summaries : "conversation"
    conversations ||--o| timelines : "conversation"
    conversations ||--o| name_hints : "conv"
    conversations ||--o{ feedback : "conv"
    summaries ||--o{ todo_dismissals : "todo id"
    summaries ||--o{ todo_marks : "待办 id"
    conversations ||--o{ stars : "conv"
    sentences ||--o{ stars : "id"
    reports }o..o| conversations : "同设备、开始时刻在起止内"
    sentences }o..o| conversations : "同设备、开始时刻在起止内"
```

#### 人

```mermaid
erDiagram
    conversations {
        text id PK
        text device
    }
    voices {
        text conv
        text label
    }
    sentences {
        text source
        text id
        text speaker
    }
    contacts {
        text id PK
        text name UK
        text display_name
    }
    person_links {
        text member_id PK
        text parent_id
        int feedback_id
    }
    person_feedback {
        int id PK
        text person_id
    }
    people {
        text name PK
    }
    apart {
        text voice PK
        text grp PK
    }
    enrolled {
        text name
        int row
    }
    aliases {
        text alias PK
        text name
    }
    profiles {
        text name PK
    }

    conversations ||--o{ voices : "conv"
    voices ||--o{ apart : "conv|label"
    sentences }o..o{ voices : "speaker = label"
    sentences ||--o{ enrolled : "row = rowid"
    people ||--o{ enrolled : "name"
    contacts ||--o| people : "name"
    contacts ||--o{ aliases : "name"
    contacts ||--o| profiles : "name"
    contacts ||--o{ person_feedback : "person_id"
    contacts ||--o| person_links : "member_id"
    contacts ||--o{ person_links : "parent_id"
    person_feedback ||--o| person_links : "feedback_id"
```

## 层

服务器在同一条音频流上跑三层转写，在对话上跑两层 AI。

| 层 | 什么时候跑 | 读 | 写 |
|---|---|---|---|
| 定稿层 | 每台设备一直跑（`device_pipeline.py` 的 `final_loop`） | 设备的音频流：从 `finalized_to` 起，跳过 `hold` 之后的和迟到层已处理的 | `sentences`、`processed_audio`（`final`）、`conversations`、`summaries`（`pending`）、`timelines`；`kv` 的 `finalized_to`、`open_conversation`、`live` |
| 草稿层 | 有网页在看、这台设备 120 秒内有新音频（`drafting`） | 设备最新 300 秒音频（`edge_feed`，跳过积压） | `drafts`，`kv` 的 `draft_to` |
| 迟到层 | 每个租户一个串行处理器（`late.py` 的 `processor`） | `late_spans`，按精确时间读上传块（`read_exact`） | `sentences`（`late = 1`）、新建或合并 `conversations`、`voices`、`conversation_aliases`、`processed_audio`（`late`）、`summaries`（重写） |
| 实时分析 | 有网页在前台，当前对话说话满 60 秒，之后每多 120 秒新语音；或点「立即总结」 | 进行中对话的定稿句子加草稿（`open_view`） | `kv` 的 `live:<d>`；对话结束时写进 `timelines` |
| 总结 | 对话关闭后排队，4 个 worker（`SUMMARY_WORKERS`） | `conversation_rows`；有实时分析时用它的 Agent 写最终总结 | `summaries`；之后 `name_hints`，以及已有卡片的 `profiles` |

说话满 10 分钟的对话（`SPLIT_MIN_S`）在写总结前先检查要不要切开（`split.py`）：切开时第一段保留原 `id`，后面几段建新对话、写 `walls`，各自排队写总结。说话不到 60 秒的对话不调大模型，标题取第一句（`summary.py`）。

**摘要与订阅。** 服务端将重做意图写进同一租户的 `summary_versions`。只有接受最新正文的事务提交后，才发送 `SummaryCommitted`。待办核查、观察模式筛选、姓名建议、已有画像和同场续接分别保存消费进度。地点异步试点另用 `place_progress`，补齐字段不会重新发布正文。首次启用跳过旧记录，重启后按序号检查遗漏。手动重做失败时保留旧摘要和仍然适用的分析。待办 ID、标记与证据迁移在 `todo_store.py` 中处理，待办和摘要仍可共享一次模型请求。

插播核查发生在最终正文提交前，同场续接在提交后检查所有成员能否聚合。

- **S1 Curator（`curator.py`）**：摘要语义哨兵标出疑似插播通话（`detached_spans`）且 `curated_depth == 0` 时，调用 4 个只读库内工具查证；集齐独立实证后以 `split.apply(..., force=True)` 原子落墙拆段，并记 `curations` 与 `curated_depth = 1` 防止递归，支持 `split.unsplit()` 无损撤回。
- **L2 `Episode`（`episodes.py`）**：仅在目标 L1、同场 S1 拆分兄弟段及近 60 分钟前序候选全部脱离 `pending`/`curator.due` 后触发；惰性聚合 ≥ 2 段同场续接 L1 对话，生成统一摘要与去重待办/决定，完整保留每段 L1 原始摘要与待办标记，并支持 `unmerge_episode` 幂等 100% 无损拆回。

按设备和小时归档新录音。原音默认永久保留，也可在「我的」中选择 90 天、30 天或 0 天。原音过期后仍保留文字、摘要和待办。

### 证据、每日回顾与模型调用

摘要、人物画像和同场会话由 `memory_writes.py` 在源数据写入的同一事务内更新证据。替换旧内容前先保存已有的来源，证据写入失败时回滚整次修改。补充地点、标注现场音和更新错误提示只改摘要附加字段，不再次提取记忆或触发分析。

`recap_schedule.py` 根据账号的当地时间处理手动生成、定时生成和迟到录音引起的重算，共用同一个租户锁。`recap.py` 负责选择当天的材料和生成回顾。各功能通过 `model_client.py` 调用模型，共用流式响应处理、重试、权限检查和用量记录。提示词、证据校验和结果解释归各自功能。

## 处理循环

定稿层不是写死几种状态的状态机，是「一个游标加一个循环」：`finalized_to` 之前都已定稿，循环每次从游标往后切一段、处理、提交、推进游标。

```mermaid
flowchart TD
    A["上传块进 pieces"] --> B["audio.stream<br/>按时间读这台设备的流<br/>hold 之后的先不给<br/>迟到层处理过的跳过"]
    B --> C["Segmenter<br/>VAD 找出说话的地方<br/>内存最多留 900 秒"]
    C --> D{"next_cut<br/>finalized_to 之后<br/>有切点吗？"}
    D -- "有" --> E{"这段有人说话？"}
    E -- "没有" --> T
    D -- "没有" --> W["等 2 秒"] --> D
    E -- "有" --> G["引擎识别<br/>声纹标说话人"]
    G -- "失败" --> R["撤回声纹<br/>等 10 秒<br/>游标不动"] --> W
    G -- "成功" --> H["Grouper<br/>句子归进对话<br/>停顿满 300 秒关闭"]
    H --> T["一次事务提交<br/>推进 finalized_to<br/>记录本设备处理覆盖"]
    T --> D
```

### 切点

`segmenter.py` 的 `next_cut` 从 `finalized_to` 往后看，按顺序：

1. 遇到一段满 30 秒的静音（`QUIET_S`，开头和结尾的静音也算），在静音开始 15 秒处切。
2. 没有这样的静音，等攒够 300 秒（`CHUNK_S`），在最后 60 秒（`CUT_SEARCH_S`）里最宽的停顿中间切；一个停顿都没有，就在 300 秒处切。
3. 录音设备停录（`end_at:<d>`）且这台设备的音频都已进流，在已有音频的末尾切，哪怕正在说话。
4. 以上都不满足，返回空，等更多音频。

除了第 3 条，切点总在静音里或正好 300 秒处，所以引擎总能听到一句话说完。

### 一次事务提交

`commit` 把一个定稿段的结果放进一个事务：替换这段时间的句子、写 `processed_audio`、写关闭的对话及其 `pending` 总结和实时分析时间线、推进 `finalized_to`、保存 `open_conversation`。要么全写进去，要么全不写。提交之后才排队写总结、推送给网页。

### 失败重试

- **引擎调用失败**：先试 `ENGINE_FALLBACK`（配置了的话，`asr.py`）。还失败，就撤回这次给 `Diarist` 加的声纹，等 10 秒，`finalized_to` 不动，下一轮从同一处重新切。
- **整个流程出异常**：`server.py` 的 `lasting` 等 60 秒（`RESTART_S`）后从 `finalized_to` 重新开始，和服务器重启一样。
- **解码失败**：一个长文件连续 3 次解码失败，这台设备的流暂停，网页提示检查文件后重启服务器（`audio.stream`）。
- **总结失败**：隔 10、60、300 秒重试；都失败标 `failed`，原来有总结的保留原来的。
- **迟到区间失败**：隔 30 秒、60 秒重试，第 3 次失败标 `failed`（`late_store.failed`）。

### 重启后接着做

存在库里的进度都能接上；只在内存里的要重算：

| 状态 | 存在哪 | 重启后 |
|---|---|---|
| 定稿到哪 | `finalized_to:<d>` | 从持有这一刻的上传块开始重读流 |
| 进行中的对话 | `open_conversation:<d>` | `Grouper` 接着这个对话 |
| 草稿到哪、实时分析 | `draft_to:<d>`、`live:<d>` | 接着用 |
| 正在处理的迟到区间 | `late_spans` 的 `processing` | 改回 `waiting`，重试次数保留；已满 3 次的标 `failed`（`late_store.recover`）。等推理服务时停服的，停服时已改回 `waiting`、退回这次的重试次数，同一区间最多 3 次（`late_store.stopped`） |
| 没写完的总结 | `summaries` 的 `pending` | 总结 worker 启动时重新排队 |
| 内存里的音频、VAD 和声纹聚类 | 内存 | 从 `finalized_to` 重新喂；之前的声纹没了，关闭对话时整段重新认人可能跳过 |
| 改名撤销 | 内存 | 丢失 |

`finalized_to` 存到微秒，就是为了重启后不把最后几个采样当成没定稿的重新送去识别。

### hold：等补传

手机一边上传现在说的话，一边从录音设备的卡上读回断开期间的旧录音。这时每次上传都带 `hold=<毫秒时刻>`，意思是「这一刻之前还有音频没传完」。定稿层读到这一刻就停下等，草稿层不等（`audio.hold`、`audio.held`）。

以下任一情况发生就不再等：

- 手机上传时不再带 `hold`，或调用 `POST /api/hold/release`。
- 手机还在说 hold，但 20 分钟（`HOLD_STALE_S`）没有更早的音频到达。
- 从第一次说 hold 起满 12 小时（`HOLD_MAX_S`）。
- `finalized_to` 已经过了这一刻。

不再等之后才到的旧音频，按迟到音频处理。

### 迟到音频怎样分流

```mermaid
flowchart TD
    U["一个上传块到了"] --> L{"早于定稿层<br/>已读到的位置？"}
    L -- "否" --> Q["进 pieces<br/>定稿层按顺序读"]
    L -- "是" --> N["进 pieces 供播放<br/>没被别的块覆盖的<br/>部分（≥0.5 秒）<br/>记进 late_spans"]
    N --> J["相距 2 秒内的合并<br/>每段最多 30 分钟"]
    J --> K{"可以处理了？<br/>180 秒没再收到<br/>或 hold 已放开<br/>且定稿层已读过"}
    K -- "否" --> K
    K -- "是" --> O{"300 秒内有<br/>进行中的对话？"}
    O -- "有" --> DF["deferred<br/>等它关闭"] --> K
    O -- "没有" --> X["本设备尚未处理的区间<br/>用 next_cut 切段<br/>识别、认人"]
    X --> Y["一次事务<br/>只插入句子 late = 1<br/>归进相邻对话或新建<br/>空隙不再满 300 秒的<br/>两段对话合并<br/>写 conversation_aliases"]
    Y --> Z["processed_audio 记 late<br/>区间标 done<br/>改动的对话重写总结"]
```

迟到层的句子只插入、不替换：和已有句子重叠的、`id` 已存在的都不插。合并对话时，后一段的匿名标签按声纹对到前一段的标签上；收藏、反馈、待办和标记、声音、声纹来源、称呼线索、实时分析时间线、人物卡片和回顾里的引用在同一个事务里改指向（`late_merge.merge`）。`walls` 两边永远不合并。

## 相关页面

- [架构与数据流](./architecture.md)：组成部分、音频怎么进来、各引擎的说话人从哪里来。
- [数据目录](../reference/data.md)：每张表、每个文件存什么。
- [配置项](../reference/configuration.md)：本页的值里哪些可以用环境变量调整。

## 长期信息与证据

例如，上周决定周五发版，本周改到下周一。保存第二条决定时用 `supersedes` 指向第一条。两次讨论各自保留原句。再次提到同一件事可用 `same` 关联。事实的 `effective_at` 是生效时间，证据的 `at` 是发言时间，两者可以不同。项目用 `members` 串联多个对话或有效场次，各自的边界保持不变。

- `GET /api/memory` 用 `id`、`conversation`、`person`、`project` 或 `kind` 之一查询。查看旧摘要或画像时，尚未存为独立条目的内容可按来源读取，版本为 0。按人物查会包含同组成员的证据，撤销合并后各自可查。
- `POST /api/memory` 可新建事实、决定、项目，或带上 `id` 和 `revision` 修订已有条目。修订版本 0 时一并带上返回的 `origin`。冲突返回 409，重新读取再修改。来源列表追加，关联列表整组替换。待办沿用原完成状态。读权限可查询，修改需要完整权限。
- `memory_items` 保存当前值，`memory_sources` 引用对话和可定位的发言，`memory_links` 记录关联，`memory_revisions` 保存历史版本。重新生成摘要或画像时保留用户修订。按 ID 可以回查失效的推断及其历史。

### 可选长期记忆

在指定账号开启 `memory_capture` 后，进入「我的 → 长期记忆」。按事实、偏好、事件、项目、待办或决定查看，点击出处回到对应对话。同名项目可以分开保存。自动关联要核对主体和具体事项，名称本身只够说明曾经提过。查看关联记录时，结果按整段对话展开，其中可能包含同场讨论的其他事情。

- 事件和偏好沿用事实记录。`GET /api/memory?kind=fact` 包含全部事实。用 `plain_fact`、`event` 或 `preference` 分别查询三个分类。事件的 `effective_at` 只采用原话中明确可核对的日期，日期不确定时仍可查看原句。
- 对话结束时，从定稿提取有复用价值的信息。支持短于十秒的独立交流。普通摘要和实时分析收尾共用这次提取请求。每条新增事实、偏好、事件和项目记录都要有可定位的引文。转述和推测分别标明，推测还要附理由并引用至少两条不同的发言。同一句措辞近似不代表说话的是同一个人。
- 决定可附原文支持的理由和备选项。待办保留责任人和接收人，例如对方承诺给我交图纸，责任人是对方。同场多句支持当次推测，不能仅凭这些话推断长期规律。主体和事项一致、有明确更改依据时可关联原决定或原日期。提议保留原有计划，改期后仍可回看前后出处。
- 内置问答可以按关键词查询带出处的长期记录。它会看到关联的修正或已记录的决定替代关系。时间变化未明确建立替代关系时，需要对照原话判断。模型提取可能遗漏或理解错误，查看出处可以核实。未标记、已收起和已过时都允许结果未知。补充来源只说明出处。

### 续接与同录

启用同场聚合后，换设备或跨午夜仍可续接同一场讨论。时间范围不能重叠，前后两段都要有可核实的原话、共同内容和明确的承接线索。依据不足就分开保留。混合设备的会话按成员选择录音源，无法可靠定位时回到原段。每个来源各自保留发言和引用。

日期目录与每日回顾可以归并时间高度重合且多句吻合的同录对话。仍可通过检索找到各个来源。日历统计存储的对话段数，可能高于去除同录后的交流次数。
