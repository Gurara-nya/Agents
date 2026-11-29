# AgentsHost 后端优化与完善方案

2026-11-28 · 交给后端 agent

- **范围**：`server/room_server`（0.7.0，约 1.9 万行）、`server/agents_host.py`、`agy_acp`。
- **相关文档**：
  - 同包的 [FRONTEND_NEEDS.md](FRONTEND_NEEDS.md)：前端依赖哪些后端项。前端方案的编号为 F，方案本身不在本包内。
  - 同包的 [RESEARCH.md](RESEARCH.md)：调研背景。
  - 仓库根目录的 `REVIEW.md`：上一版审阅。
- **依据**：代码阅读，以及对本机库 `%LOCALAPPDATA%\AgentsHost\rooms.sqlite3` 的只读统计。当前环境没有装依赖，所以没有运行测试。
- **路径约定**：`xxx.py:行号` 不带目录时，指 `server/room_server/` 下的文件。

## 执行约定

- **B0（第 0 步）：先把 `server/` 纳入版本控制。** `git status` 显示整个 `server/` 目录都未跟踪，后端代码、测试和交接文档都不在 git 里。先征得用户同意后提交，之后每完成一项单独提交。
  - 补一个后端 CI 工作流：在 Windows 和 Ubuntu 上运行 `python -m unittest discover -s server/tests`，依赖用 `pip install -e ./agy_acp -e "./server[test]"` 安装。
  - 开工前运行同包的 `baseline.py`，记下本机基线。B1、B5、B9 验收时再运行一次做对比。
- **兼容旧客户端。** 新接口和新事件都通过 `GET capabilities` 的功能标志暴露。改变现有行为的接口（如 B4 的快照），先用参数开启，等前端切换后再改默认值。当前客户端 0.2.0+2 必须一直可用。
- **契约同步。**
  - 每次改接口都运行 `python server/export_api.py`，更新 `server/handoff/openapi.json`。
  - 在 `server/handoff/` 写一页交接说明，格式参照 `TIMELINE_API.md`。
  - 前端提出的缺口记在 `client/docs/BACKEND_REQUESTS.md`。
- **以下原则保持不变**（`REVIEW.md` 已确认）：
  - 消息与投递在同一事务入库；
  - 结果不明的写操作不自动重发；
  - 只监听回环地址；
  - 令牌只存哈希；
  - 审批不能由成员转授。
- **测试。** 每项都配单元测试。涉及真实模型的，用现有的 `server/tests/windows_*_acceptance.py` 验收。

## 现状

**11-27 审阅之后已经解决的：**
- WebSocket 改为事件驱动推送（`http_api.py:132`、`:642`），不再轮询。
- 校验 Host 和 Origin（`http_api.py:211`）。
- Agy 的差异改用 `difflib` 生成（`patches.py:89`）。
- 新增了：
  - `message.updated` 局部事件；
  - 请求体 schema 校验（`contract.validate_input`）；
  - 搜索、轮次、分页、视图偏好、工作过程、逐文件证据和流程图等接口。

**仍未解决的（`REVIEW.md` 编号）：**
- P0 第 2 条（部分）、第 3–6 条；
- P1 第 9、11、12、13、16、17 条；
- P2 第 19、20 条。
- 调度器已经从约 780 行涨到 1,306 行。

**本机库统计**：由同包的 `baseline.py` 统计。库里含旧版本留下的数据，只作量级参考。

| 指标 | 数值 |
| --- | --- |
| 消息 | 35 条 |
| 事件 | 6,989 条，`data_json` 合计 12.6 MB；平均每条消息产生约 94 条 `message.*` 事件 |
| `message.delta` | 2,638 条 |
| `message.updated` | 362 条，合计 5.4 MB，平均每条 15.2 KB |
| `turn.process.updated` | 2,710 条，合计 3.9 MB |
| 审批 | 22 个回合触发 92 次 |
| 搜索索引 | `search_dirty` 有 1,147 行待处理，`search_docs` 为 0 |

`host.log` 里有一次未处理的异常：`Task exception was never retrieved … AgyAcpClient._dispatch_server_request … ConnectionResetError`。

## 阶段 1：正确性、性能与安全（约 1–1.5 周）

### B1 流式写入改为线性，事件瘦身

**现状**
- `ledger.py:270` 的 `append_text` 每收到一段文字，就把整条消息的 JSON 读出、拼接、整体写回 `host_messages`，再插一条 `message.delta` 事件。写入量随回复长度呈平方增长，`timeline_search.py:33` 的触发器也跟着每段触发一次。
- `scheduler.py:443-450` 每次工具状态变化，都用 `change(toolCalls=<整张表>)` 发一条 `message.updated`。每个工具的 detail 最多 3,000 字，补丁越滚越大。`message.updated` 平均 15.2 KB 就是这么来的。

**做法**
1. 每条流式消息在内存里维护一个缓冲区。正文最多每秒写库一次，作为检查点，回合结束时再写一次。
2. `message.delta` 先合并再发送：攒够 150–250 ms 或 1 KB 发一条。每条加 `offset` 字段，表示这段文字在正文中的起始字符位置，供客户端去重和发现缺口。
3. 工具补丁瘦身，分两步走。
   - **先不改契约。** 按 `server/handoff/TIMELINE_API.md` 第 7 项，补丁里的集合仍然整体替换。消息里 `toolCalls` 每项的 detail 只保留末尾约 400 字，完整输出已经在工作过程的步骤里。只在工具状态变化时发补丁，同一条消息最多每秒发一次。
   - **前端完成 F1 后再改。** 增加能力标志 `messagePatch.toolCall`，开启后补丁只带单个 `toolCall`，表示插入或更新其中一项。改之前要同步三处：
     - `message_events.py:44` 的 `LegacyMessages.apply`：把 `toolCall` 合并进 `toolCalls`。否则旧客户端收到的整条消息帧会丢掉工具更新。
     - `server/handoff/agents-client.mjs`。
     - `TIMELINE_API.md` 第 7 项的说明。
   - 客户端 `events.dart` 里虽然有单数 `toolCall` 的分支，但宿主至今从未发送过这个字段，不能假设现有客户端已经支持。
4. 回合结束时只发一次 `message.updated {body, state, excerpt, to, revision}`。
5. 可选的第二步，用标志 `messageEvents=live` 开启：增量完全不落库。客户端重连时，宿主先把仍在流式输出的消息正文作为 `message.updated` 补发过去。

**验收**
- 一段由 500 个增量组成的 5,000 字回答，`host_messages` 的写入次数不超过“耗时秒数 + 2”，这条消息产生的事件不超过 40 条。
- 0.2.0+2 客户端的流式显示正常。
- 流式输出途中断线重连，客户端最终拿到的正文与宿主完全一致（写单测）。

### B2 统一事务边界

**现状**
- `RoomDatabase` 的一些方法会自己提交：`storage.py:542` 的 `append_minute_entry`、`:577` 的 `_commit_board`、`:584` 的 `record_event`。
- `Ledger.transaction()`（`ledger.py:71`）在同一个连接上用 `with self.sql:` 开事务。
- 在外层事务里调用上面这些方法，会把外层已经写了一半的内容提前提交，之后的回滚就不完整了。
- 现在靠调用顺序避开了这个问题，但它仍是隐患。

**做法**
- 统一成一个工作单元，嵌套时用 SAVEPOINT。`RoomDatabase` 的方法在已有事务里不再自行提交。
- 唤醒推送的 `event_listener` 改为在提交之后触发。
- 加一条测试断言：事务进行中不得调用 `commit()`。

**验收**：在同一事务里先改看板、再写消息，然后人为抛错，两处改动都回滚。

### B3 原生子进程健壮性

**现状**
- **ACP 回包失败。** `agy_acp/agy_acp/client.py:360-391` 的 `_dispatch_server_request`：进程断开后，异常分支会再发一次回包，又抛出 `ConnectionResetError`，于是留下了 `host.log` 里那条“Task exception was never retrieved”。
- **任务未回收。** 服务端发来的请求所对应的任务，在 `close()` 时没有统一取消。
- **stderr 丢失。** `native.py:114` 把 Codex 的 stderr 丢给 DEVNULL。认证失败或崩溃时，用户只能看到“Codex 进程已断开”。

**做法**
- 回包统一走一个 `_reply()` 方法，进程已退出时吞掉传输错误。
- 服务端请求的任务登记在一个集合里，关闭时统一取消，并加 done-callback 记录意外异常。
- Codex 的 stderr 参照 ACP 客户端，保留最近 200 行到环形缓冲。
- 进程退出时，把退出码和 stderr 末尾写进成员的 `unavailableReason`，并提供 `GET host/diagnostics`。

**验收**：在有待处理审批时结束 agy 或 codex 进程：
- `host.log` 里没有未取回的异常；
- 审批卡 1 秒内变为“已过期”；
- 成员卡上显示退出原因。

### B4 快照有界

**现状**：`http_api.py:347-361` 的 `snapshot()` 一次返回：
- 全部纪要；
- 全部产物，每条都带完整 diff，最多 1 MB（`scheduler.py:455`）；
- 全部审批，本机已有 92 条。

**做法**：请求带 `?shape=v2` 时，快照收缩为：
- **纪要**：只给最近 50 条，外加 `minutesCursor`。
- **产物**：只给元数据（`diffBytes`、`additions`、`deletions`），不带 `diff`。
- **审批**：只给待处理的和最近 20 条。

按需读取的接口，有的已经有了，有的还要补：
- **已有，沿用。** `GET rooms/{r}/artifacts?offset&limit` 用于分页，`GET rooms/{r}/artifacts/{id}` 和 `/preview` 用于取详情和 diff，见 `server/handoff/FRONTEND_HANDOFF.md` 第 5 节。
- **新增。** `GET rooms/{r}/approvals?state=pending|resolved&before&limit`。
- **扩展。** 现有的 `GET rooms/{r}/minutes` 只支持 `track` 参数，需要加上 `before` 和 `limit`。

前端切换后，在 0.9 把 v2 改成默认。

**验收**：一张有 1,000 条消息、200 个产物、500 次审批的圆桌，快照小于 300 KB，本机 150 ms 内返回。

### B5 搜索索引改到后台

**现状**
- `timeline_search.py:142-149` 只在第一次搜索时，才在事件循环上分批补建索引，每批 32 行。本机已有 1,147 行待索引，一行都还没建。
- `process_steps` 每更新一次，都会触发一次入队（`timeline_search.py:40`）。

**做法**
- 后台索引任务每 2 秒最多处理 200 行，放在单独的线程和数据库连接上，或者交给 B12 的副作用队列。
- 过程步骤进入终态时才入队。
- 搜索结果附带 `indexing.pending`，界面据此显示“索引中”。

**验收**
- 5,000 条消息的圆桌，首次搜索在 200 ms 内返回。
- 建索引期间，事件循环延迟低于 50 ms。需要加一个循环延迟探针来测。

### B6 讨论收敛改用结构化信号

**现状**：`scheduler.py:255` 在提示词里要求成员在正文末尾写 `[CONVERGED]`，`:484` 用 `endswith` 判断。成员引用了别人的原话，或者在末尾多写一个字，都会误判或漏判。

**做法**
- 新增 MCP 工具 `discussion_signal({converged, summary, agreements[], disagreements[], openQuestions[]})`，只在互评任务中可用。
- 信号记在交接链上，结论直接写进参会纪要。
- 字符串后缀作为兜底，再保留一个版本。能力标志为 `discussion.signal`。

**验收**
- 成员引用别人的 `[CONVERGED]`，不会结束讨论。
- 信号里的 summary 出现在纪要中。

### B7 只读成员的放行改看结构化字段

**现状**：`scheduler.py:613-624` 用正则匹配运行时生成的标题，来判断一个请求是不是圆桌工具。厂商一改标题格式，这个判断就会失效。

**做法**
- 改看 ACP `tool_call` 的 `name`、`kind` 和 `rawInput`。这几个字段在 `agy_acp/docs/03-conversation-and-returns.md:112` 已经实测过。
- 用录制的 agy 帧写单测，锁定格式。
- 识别失败时默认拒绝，与现在一致。

### B8 MCP 写操作幂等、看板乐观锁、钩子隔离

**现状**
- `minutes_append` 每次调用都生成新 ID。
- 看板的 `upsert_board_item`（`storage.py:386`）是后写覆盖先写。
- `hooks.py:66` 的 `gather` 没有隔离异常。钩子失败时，条目已经写入，工具却报错；模型一重试，就产生重复纪要。

**做法**
- **幂等键。** 用“turnKey + 原生工具调用 ID”作幂等键；拿不到调用 ID 时，用本回合内参数的摘要代替，写法参照 `scheduler.py:1048` 的 `post_` 摘要。
- **乐观锁。** 看板写操作带 `expectedVersion`，版本不符时返回 409，并附上当前条目。
- **钩子隔离。** 改为 `gather(return_exceptions=True)`，失败时记日志，并计入健康状态。

**验收**
- 同一个 MCP 调用重放两次，只产生一条纪要。
- 用过期版本写看板，返回 409。

### B9 审批分级与规则，减少审批疲劳

**现状**
- `native.py:176-191` 只放行 accept、decline、cancel 三种字符串决定。
- Codex 协议另外还支持：
  - `acceptForSession`；
  - 对象形式的 `{"acceptWithExecpolicyAmendment": {"execpolicy_amendment": [...]}}`。命令审批请求本身就带 `proposedExecpolicyAmendment`（见 `codex-app-server-handoff/schema`）。
- ACP 一侧已经有 `allow_always` 和 `reject_always` 的映射（`agy_events.py:8`）。
- 本机 22 个回合触发了 92 次审批。

**做法**
1. **透传两种新选项**：“本会话内允许”和“总是允许此命令前缀”。前缀取自 `proposedExecpolicyAmendment`。文件改动也支持 `acceptForSession`。
2. **宿主侧规则**：每个席位维护一组规则，按命令前缀或项目内路径 glob 匹配，取值为 allow、deny 或 ask。规则在请求转给用户之前评估。
3. **末端守卫**：只能拒绝、不能放行，参照 Harness 的 ToolGuard。下面这些操作，任何规则都放不过去：
   - 写入项目以外的路径；
   - `git push --force`；
   - 删除 `.git`。
4. **审计**：每次自动决定都记一个 `approvals/policy` 过程步骤，并带上规则 ID。

**接口**
- `GET/PUT rooms/{r}/members/{m}/approval-rules`，带 ETag。
- 事件 `approval.rules.updated`。
- 审批对象新增 `suggestedRule` 和 `risk` 标签。

**验收**
- 选了“总是允许 `python -m pytest`”之后，同一席位后续以这个前缀开头的命令自动放行，并在过程里可见。
- 即使有放行规则，`git push --force` 仍会被守卫拒绝。
- 同样的任务与本机基线（22 个回合 92 次审批）对比，审批次数明显下降。

### B10 让模型能向用户提问

**现状**
- `native.py:202-205` 对 `item/tool/requestUserInput` 回空答案，对 `mcpServer/elicitation/request` 直接取消。
- `agy_acp` 已经有 `on_elicitation` 钩子，但 `native.Agy` 没有接上。

**做法**
- 新增对象 `question`，字段包括：`id`、`roomId`、`memberId`、`turnKey`、`stepId`、`questions`、`isBlocking`、`autoResolutionMs`、`answer`。
- 新增事件 `question.requested`、`question.answered`，以及接口 `POST questions/{id}/answer`。
- 等待回答复用审批的 future 机制。到了 `autoResolutionMs` 仍无人回答时，按协议自动处理，并记一个“无人回答”步骤。

**验收**：Codex 发起提问时，界面上出现提问卡；回答在同一回合内送回模型。

## 阶段 2：结构（约 2 周）

### B11 类型化表与版本化迁移

**现状**
- `host_objects` 键值表里存了很多不同的东西：审批（92 条）、产物、书记员任务、讨论任务、发言方式、取消标记、交接深度、`posts`、回合设置、成员状态和目录缓存。
- 迁移靠零散的 `ALTER` 和 `user_version`（`storage.py:140-156`），另外还有一些 `migration` 对象。
- `backups/` 里的备份是连同 `-wal`、`-shm` 文件一起直接拷贝的；代码里没有自动备份的逻辑。

**做法**
- 新建 `schema.py`，按编号列出迁移步骤。每次迁移前，用 `sqlite3.Connection.backup()` 或 `VACUUM INTO` 自动生成一份一致的备份。
- 审批、产物、工作项（B21）、副作用（B12）和成员状态，改成带索引的类型化表。
- 取消标记、交接深度这类短期控制状态，放进内存，或者放进单独的短期表。

**验收**：0.7 的库能自动迁移；迁移失败时保留备份并原样回退。

### B12 副作用队列与发件箱

参照 dsh-superagent 的 Effects 和 Outbox。

**做法**
- 新建表 `effects(kind, key, payload, due_at, attempts, last_error, state)`。副作用在业务事务内写入，提交之后才由执行器处理。
- kind 包括：
  - `scribe`、`brief`：书记员和交接简报；
  - `mirror`：纪要和看板的镜像文件；
  - `git_refresh`、`native_schedule`、`search_index`。
- 同一个（kind，key）只保留一条。
- 失败后从 2 秒开始翻倍退避，最长 60 秒，最多重试 3 次。连续失败 3 次时，在 `GET host/health` 报错，并发出 `host.health.updated`。
- 这套机制取代 `host_objects` 里的 `scribeJob`、`briefJob`，以及手动重试接口 `scribe/retry`（`http_api.py:511`）。

**验收**
- 书记员模型调用失败后会自动重试。
- 重启后，未完成的副作用继续执行，而且不会重复执行。

### B13 拆分调度器

**现状**：`scheduler.py` 共 1,306 行，同时承担投递队列、回合执行、提示词、审批、讨论与接力状态机、产物、MCP 桥接、书记员和恢复，各处传递的载荷都是字典。

**做法**
- 拆成七个模块：`DeliveryQueue`、`TurnRunner`、`PromptBuilder`（见 B15）、`DiscussionMachine`、`ApprovalBroker`、`ScribeWorker`（见 B16）和 `Recovery`。
- 状态转移写成显式的表，载荷改用 dataclass。
- 每类状态只有一个写者，这是 dsh 的规则。例如 `host_work` 只由 DeliveryQueue 写，讨论任务只由 DiscussionMachine 写。
- 最后统一跑一次 `ruff format`。

**验收**：现有测试全部通过，单个模块不超过约 400 行。

### B14 进程复用与预热

**现状**：每个“圆桌 × 成员”各开一个原生进程（`fleet.py:178`），空闲 10 分钟后回收（`fleet.py:622`）。回收之后，第一轮要冷启动。

**注意 MCP 身份**：成员的 MCP 身份是在进程启动参数里配置的，即 `native.py:93-107` 的 `mcp_servers.roundtable.*` 加上环境变量 `AGENTS_MEMBER_TOKEN`。多个成员共用一个 app-server，就会共用同一个 MCP 身份。所以先实测 `thread/start` 的 `config` 能不能按线程覆盖 `mcp_servers`。

**做法**
- **能按线程覆盖**：每个“厂商 + 项目 + 沙箱模式”组合共用一个 app-server。
- **不能**：保留每个成员一个进程，但做三件事：
  - 打开圆桌时预热成员进程，可以用 `POST rooms/{r}/warm`，或者在加载快照时触发；
  - 空闲回收时间改为可配置，默认 30 分钟；
  - 把冷启动耗时记进过程的“运行信息”。
- **Agy**：继续一个会话一个进程。带 HTTP MCP 时，官方要求这样做。

### B15 上下文构建器：有预算、可审计

**现状**
- `scheduler.py:209-259` 按条数截取最近 36 条公开消息，每条截到 2,800 字，被引用的原文截到 6,000 字。
- 每一轮都把职责说明、成员名单、附件、看板目标和整个讨论任务（含交接链）序列化成 JSON 放进提示词。交接链越长，提示词越大。

**做法**
- **按预算组装**：按 token 预算组装提示词（先用字符数估算），分成以下几段：
  - 职责说明：只在首轮或档案变化时发。
  - 成员名单：只在变化时发。
  - 游标之后的新公开消息：较早的部分用书记员纪要代替，并注明替代了哪些消息序号（Harness 的压缩做法）。
  - 被引用的原文、附件引用、看板焦点。
- **交接只传结论**：接力和互评交接时，只传上一位的结论（B6 的信号或摘要）和消息 ID。成员需要细节时，自己用 `get_message` 去取（Kimi 的做法）。
- **记录实际发出的内容**：每一轮都把实际发出的分段、消息 ID、字符数和估算的 token 数存进 `process_runs`，并提供 `GET rooms/{r}/turns/{k}/context`（Harness：“模型看到的都要记下来”）。
- **实测 `thread/inject_items`**：如果它能把公开消息同步进空闲成员的线程，而不触发新回合，就用它减少重复上下文。实测不可行就放弃。

**验收**
- 连续讨论 30 轮后，单轮提示词大小保持稳定，不再随轮数增长。
- 任意一个回合都能查到它实际看到的内容。

### B16 书记员改为批处理

**现状**：`scheduler.py:1175-1295` 每个节点都发起一次完整的模型调用。

**做法**：通过 B12 的队列，等 20–30 秒或者攒够 5 个节点，再合并调用一次；失败时按退避规则重试。

**验收**：一轮讨论有 6 次交接时，书记员只调用 1–2 次。

### B17 配置外置

**现状**：以下配置写死在代码里：
- 内置成员名单：`ledger.py:317-322`；
- 新建圆桌时的默认成员：`http_api.py:433`；
- 书记员默认模型 `gpt-6-luna`：前后端都有，前端见 `client/lib/state/app_controller.dart:522`。

**做法**：这些配置改存进数据库，首次运行时写入默认值；提供 `GET/PATCH host/settings`。

### B18 错误映射

**现状**：`http_api.py:302` 把所有 `KeyError` 都映射成 404，代码缺陷也会被报告为“找不到”。

**做法**：定义 `NotFound` 等明确的异常类型。没有预料到的 `KeyError` 按 500 处理，并记录 requestId。

### B19 数据保留与体积

**现状**：事件只在“超过 1 天且序号落后 1 万条”时清理（`http_api.py:144-148`）。`process_chunks`、`process_steps`、`search_docs` 从不清理。dsh-superagent 的文档也承认有同样的缺口。

**做法**
- 过程数据按天数或每张圆桌的回合数保留。超出保留期的回合返回 `availability=legacy`。
- 定期执行 WAL 检查点。
- 新增 `GET host/storage`，列出各表的体积，显示在主机管理页上。

### B20 登录启动改为首次询问

**现状**：`agents_host.py:52` 的 `launch()` 每次启动都会静默调用 `startup(True)`。

**做法**：首次运行时，请用户选择是否开机自启，并持久化这个选择；托盘菜单显示实际状态。

## 阶段 3：协作能力（借鉴同类产品，按价值排序）

建议先做 B21、B22、B23、B29，其余按需推进。

### B21 工作项与看板驱动的协作

**现状**
- 每张圆桌只有一个结构化任务，即 `scheduler.py:130` 的 `task/current`。
- 交接按固定顺序轮转：`scheduler.py:521` 的 `people[n % len(people)]`。
- `tool_message` 只允许交给排在下一位的成员（`scheduler.py:1041`）。

**做法**（借鉴 Claude Code 的共享任务表和 dsh 的 Ticket、Mandate）
- **看板条目新增字段：**
  - `dependsOn[]`：依赖的条目。
  - `claimedBy`、`claimedAt`：认领人和认领时间。
  - `acceptance`：完成条件，可以是文字，也可以是命令（见 B27）。
  - `paths[]`：文件归属。
  - `mandate`：不可变的授权记录，包括谁发起、什么模式、交接上限、授予的权限和策略版本。
- **新增 MCP 工具：** `task_create`、`task_claim(id, expectedVersion)`、`task_update(id, status, summary, expectedVersion)`。
- **新增发言方式“看板协作”：**
  1. 你给出目标、参与者和预算。
  2. 宿主唤醒空闲成员去认领未阻塞的条目。条目完成后，依赖它的条目自动解锁。
  3. 全部完成或预算用完时，交回给你。
- **多个工作项并存：** 一张圆桌可以同时有多个工作项，接力和互评变成工作项的两种类型。接力时，当前持有人可以用 `handoff(to, reason)` 交给任意一位参与者，不再强制按顺序。
- **文件归属冲突：** 成员改动了归属于其他条目的文件时，记一条“归属冲突”提醒。数据来自逐文件证据。

**验收**：3 位成员、6 项带依赖的任务：
- 每项任务只被认领一次；
- 后续任务在前置任务完成后才开始；
- 并发认领不会产生重复认领（用模拟 agent 测试）。

### B22 计划先审

**做法**
1. 席位新增设置 `planGate`，取值为 `off`、`onWrite` 或 `always`。
2. 开启后，第一轮在只读模式下运行：Codex 用 read-only 沙箱，Agy 用 plan 模式。成员用 MCP `plan_submit({steps[], files[], risks[]})` 提交计划。
3. 计划生成一条待处理事项。你可以批准、按步骤留言要求修改，或者拒绝。
4. 批准后再开一轮：这一轮带写权限，并附上已批准的计划。

**验收**：开启了 planGate 的可写成员，在计划批准前无法写文件。这一点由沙箱保证。

### B23 指定成员审阅、行内评论

**做法**
- **发起审阅：** `POST rooms/{r}/reviews {target: artifactId | turnKey | base..head, reviewerId, focus[]}`，为审阅人开一个审阅回合。如果审阅人是 Codex，实测原生的 `review/start`。
- **结构化意见：** 审阅意见通过 MCP `review_comment({path, line, side, severity, body, suggestion?})` 提交，存进 `review_comments` 表，同时发出 `review.updated` 事件。
- **你的评论：** 你自己写的行内评论走 `POST rooms/{r}/artifacts/{id}/comments`。选中若干条评论后，可以一键发给作者修改。

### B24 回合进行中插话

**做法**
- 新增接口 `POST rooms/{r}/members/{m}/steer {turnKey, text}`。
- Codex 用 `turn/steer` 实现，参数按 schema 实测确定。ACP 没有对应能力，插话排进下一轮。
- 插话在工作过程里记为一步“用户插话”。

### B25 分叉讨论

**做法**：新增接口 `POST rooms/{r}/fork {fromMessageId, name}`，在同一项目下新建一张圆桌，复制截至该消息的公开记录。
- Codex 成员用 `thread/fork` 从对应回合分叉。
- Agy 成员开一个新会话，并附上摘要。

### B26 用 worktree 隔离并行写入

**做法**
- 席位新增设置 `isolation`，取值为 `shared` 或 `worktree`。
- 选 `worktree` 时，宿主执行 `git worktree add <数据目录>/worktrees/<room>/<member> -b agents/<room>/<member>`。产物的 diff 以基线为准。
- 新增接口 `POST rooms/{r}/members/{m}/merge`：把改动合并回圆桌的主工作树，并列出冲突。
- 成员移出圆桌时，清理对应的 worktree。

### B27 完成门禁

**做法**
- 当工作项的 `acceptance` 是一条命令（例如 `python -m pytest -q`）时，成员标记完成后，由宿主在 Job Object 里执行这条命令，并遵守 B9 的规则。
- 退出码非零时，条目退回“进行中”，命令输出的末尾反馈给这位成员。参照 Claude Code 的 `TaskCompleted` 钩子。

### B28 圆桌记忆

**做法**
- 新增接口 `GET/PUT rooms/{r}/memory`，内容是 Markdown，带版本号和 ETag。
- 书记员在节点之后提出修改建议，作为一条待处理事项，由你批准。
- 记忆作为 B15 的一个固定分段进入提示词，同时镜像到 `exports/<room>/MEMORY.md`。

### B29 注意力收件箱

**做法**
- 新增接口 `GET attention?roomId=`，汇总所有需要你处理的事项：
  - 待审批；
  - 提问；
  - 待批准的计划；
  - 已完成的审阅；
  - 失败或待核对的回合；
  - 书记员失败。
- 新增事件 `attention.updated`。
- 系统消息新增 `purpose` 字段，取值为 `ack`、`answer`、`result` 或 `attention`。客户端据此只为需要你处理的事发通知（dsh 的注意力原则）。

### B30 用量与额度

**做法**
- 读取 Codex 的 `account/rateLimits/read`，并订阅 `account/rateLimits/updated`。
- 用量按圆桌、成员和天汇总，数据来自已经记录的 token。
- 新增接口 `GET usage?roomId=&from=&to=`。

### B31 通用 ACP 成员

**做法**
- 把 `agy_acp` 拆成通用的 ACP 客户端，再为每种运行时写一份配置：可执行文件、参数、能力和登录方式。
- 运行时可以是 agy，也可以是其他 ACP agent，例如 DeepSeek Harness 的 `dsh --profile acp`、Gemini CLI。
- 成员档案的 `vendor` 字段支持 `acp:<profileId>`。
- 每个运行时都需要你在主机管理里手动启用，并提示核对该厂商的使用条款。这与 `DESIGN.md` 对 Google 的处理方式一致。

### B32 定时任务与主动建议

**做法**
- **定时任务：** 新增 `automations` 表，按周设置时区、星期和时间，并记录圆桌、提示词、收件人和发言方式。到点后生成一个普通的轮次，结果进入 B29 的收件箱。
- **主动建议：** 例如检测到测试失败、工作树出现新改动。这类建议先只做 observe：只记录“本来会做什么”，显示为建议卡。你复核过一段时间的记录后，再按圆桌开启 auto。

## 契约变化汇总

| 项 | 接口或事件 | 能力标志 |
| --- | --- | --- |
| B1 | `message.delta.offset`；单个 `patch.toolCall`（前端完成 F1 后）；可选 `messageEvents=live` | `messagePatch.toolCall`、`messageEvents.live` |
| B3 | `GET host/diagnostics` | `host.diagnostics` |
| B4 | `GET rooms/{r}?shape=v2`；新增 `GET rooms/{r}/approvals`；`GET rooms/{r}/minutes` 加 `before`、`limit` | `snapshot.v2` |
| B5 | 搜索结果的 `indexing.pending` | — |
| B6 | MCP 工具 `discussion_signal` | `discussion.signal` |
| B8 | 看板写操作的 `expectedVersion`，冲突返回 409 | `board.expectedVersion` |
| B9 | `approval-rules`、`approval.rules.updated`；审批对象的 `suggestedRule`、`risk` | `approvals.rules` |
| B10 | `question.requested`、`question.answered`、`POST questions/{id}/answer` | `questions` |
| B12 | `GET host/health`、`host.health.updated` | `host.health` |
| B15 | `GET rooms/{r}/turns/{k}/context` | `turn.context` |
| B21–B32 | 见各条 | 每项单独一个标志 |

## 里程碑

| 阶段 | 内容 | 验收 |
| --- | --- | --- |
| 0 | `server/` 入库；后端测试 CI | PR 上自动运行单测 |
| 1 | B1–B10 | 流式写入线性增长；快照有界；首次搜索不卡顿；没有未取回的异常；审批次数明显下降 |
| 2 | B11–B20 | 旧库自动迁移；副作用可重试；调度器完成拆分；提示词大小稳定 |
| 3 | B21–B32，先做 B21、B22、B23、B29 | 见各条验收 |
