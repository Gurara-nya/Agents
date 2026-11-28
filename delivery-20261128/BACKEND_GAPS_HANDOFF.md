# Agents 后端补充与契约对齐交付文稿（已于 0.8 / 前端 0.3.0 闭环）

> **闭环状态（2026-11-28）**：本文列出的全部 P0、P1 与 P2 项均已由 Windows 宿主 **0.8.0**（详见 `server/handoff/COLLABORATION.md` 与 `server/handoff/IMPROVEMENT_VALIDATION.md`）完整交付，前端独立客户端已同步升级至 **0.3.0+3** 并全量按能力位接入验证。以下保留原始交接清单供历史追溯。

- **生成日期**：2026-11-28
- **适用基线**：前端 `client/`（v0.2.0+2 → 已升级至 **v0.3.0+3**）；后端对照当前 `server/room_server/` 源码与 `delivery-20261128/backend/PLAN.md`（B0–B32）逐项审计。
- **架构约束**：前后端严格保持独立应用；所有新能力必须通过 `GET /api/v1/capabilities` 的 `features[]` 声明协商，并同步更新 `server/room_server/contract.py` 与 `server/handoff/openapi.json`（`python server/export_api.py --write`），保持旧客户端向后兼容。

---

## 一、前端已完成的对接与兜底总览

| 前端计划项 | 功能内容 | 前端状态 | 后端现状 / 缺口级别 |
|---|---|---|---|
| **F1** | `message.updated` 完整补丁合并（`to`/`toolCalls`/`deliveryRecords`/`excerpt`/`revision`/`updatedAt`）、`revision` 单调递增、各自作答未回复占位标签页 | **已完成** | 0.6/B1 主体已就绪；**P1 缺 `messagePatch.toolCall` 单项补丁能力位** |
| **F2** | 流式性能（Markdown 块级 LRU + 增量前缀解析、按帧合批 delta + `offset` 去重与缺口重拉、`RepaintBoundary`、多路流式自动降模糊） | **已完成** | B1 `message.delta.offset` 已上线；**P0 缺 OpenAPI schema 导出** |
| **F3** | 历史分页（`before`/`roundId`/`around`）、服务端轮次摘要（`GET rooms/{r}/rounds` + `round.updated`）、作者服务端筛选、`rooms/view` 偏好持久化、内存窗口上限裁剪 | **已完成** | 0.6 已全部在线且已声明能力位 |
| **F4** | 本机原子 JSON 偏好持久化（`PrefsStore`）、`rooms/view` 同步、「忘记此设备」注销流程 | **已完成** | 已闭环 |
| **F5** | 消息附件全链路：Win32 原生多文件选择（`pickFiles`）与剪贴板截图（`readClipboardImage`）、Composer 上传条、消息附件胶囊与预览/下载 | **已完成** | 0.6 `messages.attachments` 已在线 |
| **F6** | 房间全文搜索面板（`Ctrl+K`）：范围切换（全部/消息/过程）、作者筛选、高亮片段、`indexing.pending` 提示、跳转与过程打开 | **已完成** | B5 已在线；**P0 缺 `SearchResult.indexing` OpenAPI schema** |
| **F7** | 0.6 遗留接口全接：`POST workspaces/verify` 批量核对、`listDirectory(type=directory)`、历史会话「恢复此会话」、步骤长输出 `tail=4096`、`member.profile.updated.profile` 免二次拉取 | **已完成** | 0.6 已全部在线 |
| **F8** | 工程收尾：全局 `SharedClock`、LRU 3 房间缓存、`HostReset` 仅重载当前房、Ping 降频 15s、`DiagLog` 环形缓冲 + 「复制诊断信息」、`pubspec.yaml` 清理 | **已完成** | **P1 缺 B3 `GET /api/v1/host/diagnostics` 与 B12 `GET /api/v1/host/health`** |
| **F9** | 全局注意力收件箱（`Ctrl+Shift+A`、`J/K/A/D/Enter/Esc` 键盘流） | **已完成（本地聚合兜底）** | **P1 缺 B29 `GET /api/v1/attention` + `attention.updated` + `Message.purpose`** |
| **F10** | 审批卡片升级（风险标签、`allowSession`、`allowPrefix` 可编辑前缀、同类批量允许）+ 成员「审批规则管理」弹层 | **已完成** | B9 后端路由已实现；**P0 漏声明 `approvals.rules` 能力位与 OpenAPI 导出** |
| **F11** | 模型结构化提问卡（`QuestionCard`：选项/自定义其他/布尔/数字/密码/HTTPS 确认 + 倒计时） | **已完成** | B10 后端路由已实现；**P0 漏声明 `questions` 能力位与 OpenAPI 导出** |
| **F12** | 「TA 看到了什么」本轮上下文检查面板 | 待后端 B15 | **P1 缺 B15 `GET rooms/{r}/turns/{turnKey}/context`** |
| **F13** | 回合进行中插话（Steer） | 待后端 B24 | **P1 缺 B24 `POST rooms/{r}/members/{m}/steer`** |
| **F14** | 侧栏成员实时状态展示 + 超 3 位空闲成员自动折叠 | **已完成** | 已闭环 |
| **F15–F19** | 看板协作（B21）、计划先审（B22）、审阅批注（B23；**前端并排 Diff + Hunk 导航 F17-FE 已完成**）、分叉/Worktree/记忆/用量/ACP/自动化（B25–B32） | F17-FE 已完成，其余待后端 Stage 3 | **P2 缺 B21–B23, B25–B28, B30–B32** |
| **F21 / F22 / F24** | 契约夹具测试、全局快捷键（`Ctrl+K` / `Ctrl+Shift+A` / `Ctrl+1..9` / `Alt+↑↓`）与无障碍 `Semantics`、GitHub Actions Client CI | **已完成** | 已闭环 |

---

## 二、P0 — 必须立刻补齐的契约与能力声明漂移（后端逻辑已写，但未向客户端宣告/导出）

> 我们在审计 `server/room_server/` 源码时发现：**B1（部分）、B4、B5、B9、B10 的业务逻辑已经在 `http_api.py` / `approval_rules.py` / `questions.py` / `timeline_search.py` / `stream_journal.py` 中实现**，但 `GET /api/v1/capabilities`、`contract.py` 和 `server/handoff/openapi.json` 尚未同步更新。若不补齐，严格按 `capabilities.features` 门控的前端在直连远程宿主时无法自动开启这些入口。

### P0-1：补全 `GET /api/v1/capabilities` 的 `features[]` 能力位

- **文件**：`server/room_server/file_api.py`（`capabilities()` 函数）
- **现状**：已返回 `messages.rounds`、`rooms.view`、`rooms.search`、`messages.attachments`、`workspaces.batchVerify`、`workspaces.restoreSession` 等 0.6/0.7/0.8 标志，但**遗漏了以下 3 个后端已经实现的能力标志**：
  1. `"snapshot.v2"`（对应 `GET /api/v1/rooms/{roomId}?shape=v2`、`GET rooms/{r}/minutes`、`GET rooms/{r}/approvals`、`GET rooms/{r}/approvals/{id}`）
  2. `"approvals.rules"`（对应 B9 审批规则 `GET/PUT rooms/{r}/members/{m}/approval-rules`、`allowSession`、`allowPrefix`、`risk`、`suggestedRule`）
  3. `"questions"`（对应 B10 模型提问 `snapshot.questions`、`GET rooms/{r}/questions`、`POST questions/{id}/answer`、`question.requested`、`question.answered`）
- **要求**：在 `features` 列表中补齐上述 3 个字符串，并保持列表有序去重。

### P0-2：同步 `server/room_server/contract.py` 并重新生成 `server/handoff/openapi.json`

- **文件**：`server/room_server/contract.py` → 运行 `python server/export_api.py --write` 刷新 `server/handoff/openapi.json`
- **当前 OpenAPI 中缺失的 REST 路径与字段**：
  1. `GET /api/v1/rooms/{roomId}`：补充可选查询参数 `shape=v2`（以及响应体新增字段 `questions`、`minutesCursor`、`artifactsNextOffset`、`pendingApprovalsCursor`、`resolvedApprovalsCursor`、`artifacts[].diffBytes`）。
  2. `GET /api/v1/rooms/{roomId}/minutes`（查询参数 `before`、`limit`）。
  3. `GET /api/v1/rooms/{roomId}/approvals`（查询参数 `state`、`before`、`limit`）与 `GET /api/v1/rooms/{roomId}/approvals/{approvalId}`。
  4. `POST /api/v1/approvals/{approvalId}/resolve`：请求体补充可选字段 `prefix: string[]`（用于 `allowPrefix` 用户自定义前缀）。
  5. `GET /api/v1/rooms/{roomId}/members/{memberId}/approval-rules` 与 `PUT /api/v1/rooms/{roomId}/members/{memberId}/approval-rules`（带 `ETag` / `If-Match` 头，响应 `{roomId, memberId, revision, etag, rules: [{id, match, decision, prefix?, glob?}]}`）。
  6. `GET /api/v1/rooms/{roomId}/questions` 与 `POST /api/v1/questions/{questionId}/answer`（请求体 `{answers?: object, cancel?: boolean}`）。
  7. `ApprovalRequest` schema 补充字段：`turnKey`、`stepId`、`risk: string[]`、`suggestedRule: {match, decision, prefix?, glob?}`、`compact: boolean`；`PermissionOption.kind` 枚举补充 `allowSession`、`allowPrefix`，选项对象补充 `prefix?: string[]`。
  8. `SearchResult` schema 补充 `indexing: {pending: integer}`。
  9. `x-websocket-events` 补充：
     - `message.delta` 增加 `offset?: integer`、`revision?: integer`、`updatedAt?: string`；
     - `approval.rules.updated`；
     - `question.requested`、`question.answered`。

### P0-3：补充 `server/handoff/` 契约示例与错误码说明

- 在 `server/handoff/` 新增或补充文档，明确以下接口的请求/响应 JSON 样例与错误码表：
  - B9 审批规则错误码：`invalid_rules`、`revision_conflict`（412）、`precondition_required`（428）、`approval_not_found`（404）、`approval_closed`（409）。
  - B10 提问卡错误码：`question_not_found`（404）、`question_closed`（409）、`invalid_answer`（400）。
  - B4 `shape=v2` 在大历史房间下 `artifacts[].diff` 省略阈值与 `diffBytes` 行为。

---

## 三、P1 — Stage 1–2 后端尚未实现的功能接口（直接阻塞或增强现有前端体验）

### P1-1：B1 补完 — 工具调用单条增量补丁 & 实时流能力位

- **能力位**：`"messagePatch.toolCall"`（及可选 `"messageEvents.live"`）
- **问题**：目前 `stream_journal.py` 在 `message.updated` 中仅广播截断后的完整 `toolCalls` 数组；当一轮包含数十个工具调用时，单条工具状态变更会重发整个数组。
- **需要**：
  - 支持在 `message.updated` 补丁中发送单条增量 `toolCall: {id, title, kind, status, detail}`（前端 `RoomController` 已同时兼容 `toolCalls` 整体替换与 `toolCall` 单条 upsert）。
  - 如启用 `messageEvents=live` 压缩策略，声明 `"messageEvents.live"` 并在 WebSocket 握手参数中支持。

### P1-2：B3 — 宿主诊断导出接口（配合前端「复制诊断信息」）

- **能力位**：`"host.diagnostics"`
- **接口**：`GET /api/v1/host/diagnostics`
- **响应**：
  ```json
  {
    "generatedAt": "2026-11-28T21:00:00Z",
    "host": { "name": "...", "version": "...", "python": "3.12.x", "platform": "win32" },
    "runtimes": [
      { "vendor": "openai", "binary": "codex", "version": "...", "status": "ok", "recentStderr": ["..."] }
    ],
    "recentErrors": [
      { "at": "...", "source": "scheduler", "code": "...", "message": "..." }
    ],
    "storage": { "dbBytes": 1234567, "attachmentsBytes": 890123 }
  }
  ```
- **前端衔接**：客户端已在设置页提供「复制诊断信息」（目前导出客户端日志与连接信息）；该接口上线后将自动合并宿主侧诊断，一键定位运行时崩溃、进程卡死或网络问题。

### P1-3：B12 — 后台副作用与书记员健康状态接口

- **能力位**：`"host.health"`
- **接口**：`GET /api/v1/host/health` + WebSocket 事件 `host.health.updated`
- **响应**：
  ```json
  {
    "status": "ok",
    "degraded": [
      { "component": "scribe", "roomId": "r-retry", "failures": 2, "lastError": "...", "nextRetryAt": "..." }
    ]
  }
  ```
- **价值**：让前端侧栏底部和书记员行能在书记员/索引/落盘重试异常时明确告知用户，而不是静默失败。

### P1-4：B6 — 圆桌互评结构化收敛信号（`discussion_signal` MCP 工具）

- **能力位**：`"discussion.signal"`
- **内容**：为 `discuss` 模式提供 MCP 工具 `discussion_signal(stance, blockingConcerns?, readyToConverge)`，取代纯文本启发式收敛判断，并在 `task.updated` / `round.updated` 中透出当前收敛进度与未解分歧列表。

### P1-5：B8 — 跟踪面板（Board）乐观锁并发保护

- **能力位**：`"board.expectedVersion"`
- **内容**：`POST/PUT /api/v1/rooms/{roomId}/board/items` 与 `PATCH /api/v1/rooms/{roomId}/board/focus` 支持可选 `expectedVersion` 字段；版本冲突时返回 HTTP `409` `{code: "board_version_conflict", details: {currentVersion, item}}`，避免用户与 AI 成员同时改看板互相覆盖。

### P1-6：B15 — 本轮上下文审计接口（支撑前端 **F12「TA 看到了什么」**）

- **能力位**：`"turn.context"`
- **接口**：`GET /api/v1/rooms/{roomId}/turns/{turnKey}/context`
- **响应**：
  ```json
  {
    "turnKey": "m5",
    "memberId": "sol",
    "mode": "relay",
    "charCount": 14820,
    "estimatedTokens": 4200,
    "segments": [
      { "kind": "instructions", "title": "角色每轮指令", "chars": 320, "preview": "..." },
      { "kind": "messages", "title": "近期圆桌消息", "messageIds": ["m1", "m2", "m3", "m4"], "chars": 6400 },
      { "kind": "attachments", "title": "消息附件", "attachmentIds": ["att_1"], "chars": 1200 },
      { "kind": "board", "title": "会议桌焦点与工作项", "focusItemId": "bi-tests", "chars": 980 },
      { "kind": "minutes", "title": "近期双轨纪要", "minuteIds": ["min-3s"], "chars": 1100 },
      { "kind": "memory", "title": "圆桌长期记忆", "chars": 0 }
    ]
  }
  ```
- **前端衔接**：接入后可在 `TurnDetail` 增加「上下文」标签页，精确展示本轮实际喂给模型的消息、附件、看板与指令来源及 token 估算。

### P1-7：B24 — 回合进行中插话接口（支撑前端 **F13 回合进行中插话**）

- **能力位**：`"turns.steer"`
- **接口**：`POST /api/v1/rooms/{roomId}/members/{memberId}/steer`
- **请求**：`{ "turnKey": "m5", "text": "先别改 transport.py，先只补单测" }`
- **行为**：
  - 运行时支持中段注入时（如 Codex `turn/steer`）实时注入并在回合过程记录 `kind: "userSteer"` 步骤（附带 `delivered: true`）；
  - 若当前运行时不支持热插话，返回 `409 {code: "steer_unsupported_runtime"}` 或自动排队为下一轮首条指令并在响应中声明 `mode: "queued_next_turn"`。

### P1-8：B29 — 统一服务端注意力收件箱（升级前端 **F9 注意力收件箱**）

- **能力位**：`"attention"`
- **接口**：`GET /api/v1/attention?roomId=` + WebSocket 事件 `attention.updated`
- **扩展字段**：`Message.purpose`（`"normal" | "decision_needed" | "blocker" | "handoff_to_user"`，前端模型与 `message.updated` 补丁已提前预留字段）。
- **响应**：
  ```json
  {
    "items": [
      {
        "id": "att_item_1",
        "kind": "approval | question | decision | blocker | failed_turn",
        "priority": 1,
        "roomId": "r-retry",
        "memberId": "sol",
        "messageId": "m5",
        "approvalId": "ap-sol-pytest",
        "questionId": null,
        "title": "Sol 请求执行命令 pytest -q tests/test_retry.py",
        "createdAt": "2026-11-28T10:31:10Z"
      }
    ],
    "counts": { "total": 2, "approvals": 1, "questions": 1, "blockers": 0 }
  }
  ```
- **前端衔接**：目前前端已在 `AttentionSheet`（`Ctrl+Shift+A`）实现跨房待审批 + 待回答提问 + 当前房失败/待核对消息的本地聚合兜底；后端上线 `"attention"` 后可无缝切换为全主机统一收件箱（覆盖未打开房间的阻塞与决策请求）。

---

## 四、P2 — Stage 3 协作与平台扩展待建项（对应前端 F15–F19）

> 以下均为阶段三扩展能力，建议每项单独带 `capabilities.features` 标志，前端按标志渐进开启 UI：

| 后端编号 | 对应前端 | 建议能力位 | 所需核心接口与事件 |
|---|---|---|---|
| **B21** | F15 看板驱动协作 | `board.collaboration` | `SendMode.board`；`BoardItem` 扩展 `dependsOn`、`claimedBy`、`claimedAt`、`acceptance`、`paths`、`mandate`；MCP 工具 `task_create`/`task_claim`/`task_update`/`handoff`；事件 `board.item.claimed` 与 `paths` 冲突提醒 |
| **B22** | F16 计划先审 | `plans.gate` | 席位运行设置 `planGate: "off" \| "onWrite" \| "always"`；MCP `plan_submit`；计划审批对象 + `POST /api/v1/plans/{id}/resolve`（`approve` / `revise` / `reject`）+ `plan.submitted`/`plan.resolved` 事件 |
| **B23** | F17 审阅视图后端 | `reviews` | `POST /api/v1/rooms/{r}/reviews`、`GET /api/v1/rooms/{r}/reviews`、`POST /api/v1/rooms/{r}/artifacts/{id}/comments`；MCP `review_comment`；`review.updated` 事件（注：前端 `DiffView` 统一/并排切换与 Hunk 导航已先期完成） |
| **B25** | F19 分叉讨论 | `rooms.fork` | `POST /api/v1/rooms/{r}/fork {fromMessageId, name}`，复制截至该消息的上下文与纪要并创建新专题圆桌 |
| **B26** | F19 Worktree 隔离与合并 | `workspaces.worktree` | 席位 `isolation: "shared" \| "worktree"`；`GET /api/v1/rooms/{r}/members/{m}/merge`（预检冲突文件清单）与 `POST .../merge`（执行合并/放弃） |
| **B27** | F19 完成门禁 | `board.acceptanceGate` | Board item 验收命令执行器，记录最后一次验收命令、退出码、输出摘录并在完成门禁未过时阻止自动置 `done` |
| **B28** | F19 圆桌长期记忆 | `rooms.memory` | `GET /api/v1/rooms/{r}/memory`、`PUT /api/v1/rooms/{r}/memory`（Markdown + `ETag`）及书记员记忆补丁提案审批 |
| **B30** | F19 用量与限额面板 | `host.usage` | `GET /api/v1/usage?roomId=&from=&to=`（按成员/模型/房间汇总 token 与耗时，并透出 Codex `account/rateLimits/read` 实时余量） |
| **B31** | F19 通用 ACP 成员 | `runtimes.acpProfiles` | 角色档案支持 `vendor: "acp:<profileId>"` 及运行时注册表管理接口（增删改查自定义 ACP CLI 配置） |
| **B32** | F19 定时自动化与主动建议 | `host.automations` | `GET/POST/PATCH/DELETE /api/v1/automations`，以及 observe/auto 建议事件流 |

---

## 五、后端交付自检清单

每次后端补齐上述任一分项后，建议按以下顺序验收再交回前端联调：

1. 在 `server/room_server/file_api.py` 注册对应 `capabilities.features` 能力位。
2. 更新 `server/room_server/contract.py` 并执行 `python server/export_api.py --write`，确保 `server/handoff/openapi.json` 无漂移。
3. 运行完整后端测试套件：`pytest -q server/tests`（含新接口的单测、并发/ETag 412 冲突测试、旧客户端兼容性测试）。
4. 运行端到端联调验收：`python server/tests/windows_flow_client_acceptance.py`。
5. 在 `server/handoff/` 附简短变更说明与样本 JSON，便于前端刷新契约夹具测试（`client/test/plan_f1_f17_test.dart`）。
