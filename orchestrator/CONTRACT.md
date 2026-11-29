# 圆桌指挥者（Orchestrator）前后端冻结契约 · v1.0（Host 0.9 / Client 0.4.0）

> **状态：已通过 Codex（`gpt-6.2-astra`）后端架构审阅并冻结。**
> 本文档是后端（`server/` · Codex 实施）与前端（`client/` · Antigravity 实施）并行开发的唯一接口与数据结构准绳。所有路径均挂载在 `/api/v1` 下，字段统一 `camelCase`，遵循 Host 0.8 的 ETag（`If-Match`）、错误信封 `{error, code, requestId, details}` 与持久化 WebSocket 事件协议。

---

## 1. 能力标志（`GET /api/v1/capabilities`）

后端在 `features[]` 按阶段验收通过后发布以下标志，前端据此按需门控：

- `"orchestrator.v1"`：基础指挥引擎（编译安排卡、对话修订、事件唤醒调度、交流轮次、迭代循环、催办升级、预算、崩溃恢复）。
- `"orchestrator.controls"`：交互式编排增强（指挥台直接改图、`run_check`、`open_discussion`、证据核对、分工习惯与沉淀建议、常用模板库、审批久等提醒）。
- `"orchestrator.multiRun"`：多运行并发与隔离（单圆桌并发多 Run、智能 `(run, member)` Worktree 隔离与累计集成分支预检、Run/Task/Iteration 成本归因、`orchestrate_observe` 定时观察运行）。单圆桌并发受主机设置 `orchestrator.maxActiveRunsPerRoom` 约束，**默认 `1`，即默认不并发**；用户在主机设置调高后才会出现并发（最大 `3`）。
- `"members.aliases"`：成员档案动态别名 `aliases: string[]`。
- `"orchestrator.checkIds"`：安排卡的验证命令是结构化的。宿主提供 `checkCandidates`，`confirm` 接受 `checkIds`，并提供 `RunSummary.estimate`。
- `"members.agentPage"`：成员页的数据支撑，包括模型继承来源、权限档位与生效说明、守卫清单。字段见 `server/handoff/AGENT_PAGE.md`，由后端交付。

---

## 2. 数据模型与扩展字段

### 2.1 成员档案扩展（`MemberProfile` / `Member`）
- `member_profiles` 增加 `aliases TEXT NOT NULL DEFAULT '[]'`。
- `GET /members`、`POST /members`、`PATCH /members/{id}` 支持 `aliases: string[]`（最多 16 项，每项 1–40 字符，去重非空）。
  - **别名只是名字**，例如 `6.2sol`、`小索`，不是能力关键词。
  - 与其他成员的名称或别名冲突时（忽略大小写和空白）返回 `409 alias_conflict`，`details: { alias, memberId }`。
- 系统席位 `orchestrator`（与 `scribe` 同级，不可被普通入席/默认名单选中、不可归档）；若历史库已存在用户自建 `id='orchestrator'` 普通成员，迁移时保留原记录及历史引用并做显式系统席位隔离（不覆盖旧身份与凭证）。

### 2.2 宿主与圆桌指挥者设置
1. **宿主设置 `GET/PATCH /host/settings`**（带 `If-Match`）新增可选对象 `orchestrator`：
```json
{
  "vendor": "openai",
  "planningModel": "gpt-6.2-astra",
  "planningEffort": "high",
  "routineModel": "gpt-6.2-sol",
  "routineEffort": "medium",
  "defaultWorktreeMode": "auto",
  "maxActiveRunsPerRoom": 1,
  "approvalWaitWarnMinutes": 5,
  "defaultMaxIterations": 3,
  "unlimitedChannelSafetyCap": 8,
  "defaultStallMinutes": 20,
  "defaultFollowUpMinutes": 15,
  "defaultMaxNudges": 2
}
```
   - `maxActiveRunsPerRoom`：每张圆桌同时处于 `compiling / draft / running / waiting_user / paused` 的 Run 上限，取值 `1–3`，默认 `1`。**仅主机级**，圆桌覆盖不接受此字段。
2. **圆桌覆盖 `GET/PATCH /rooms/{roomId}/orchestrator/settings`**（带 `If-Match`），支持上述字段子集（`maxActiveRunsPerRoom` 除外；`null` 表示继承宿主默认），返回 `{ roomId, overrides, effective, revision, etag }`。

### 2.3 工作安排（`OrchestratorPlan`，详见 `orchestrator/plan.schema.json`）
在 v2 schema 基础上扩展以下字段（所有字段必填，可选为 `null`）：
- 顶层新增：
  - `worktreeMode`: `"auto" | "always" | "serialize"`
  - `readOnlyObserve`: `boolean`（只读观察运行时由宿主强制锁定为 `true`，禁止任何 `write` 任务）
  - `proposedCheckCommands`: `[{ id, label, argv: string[], workspace: string | null }]`
    - 模型在安排卡中建议的检查命令，一条命令一项。
    - 不含 shell 运算符（`&&`、`;`、`|`、重定向），复合命令拆成多项，说明文字放在 `label`。
    - **仅作为提议，绝不自动产生执行授权**。
    - `plan.schema.json` 同步对齐；旧的 `string[]` 形态只读兼容。
  - `templateId`: `string | null`
- 每个 `task` 新增：
  - `worktree`: `"inherit" | "isolated" | "shared"`
  - `acceptanceCheckId`: `string | null`
    - 引用 `proposedCheckCommands[].id`，同样须经设备授权或审批规则后才能执行。
    - 旧字段 `acceptanceCommand: string | null` 只读兼容。

> **安全铁律（命令提议与设备授权分离）**：
> - `plan.proposedCheckCommands` 与 `task.acceptanceCheckId` 属于模型可编辑的建议字段；
> - 真正免审执行依据是宿主独立持久化的 **`approvedCheckGrants`**（绑定 `(runId, argv: string[], workspace: string)`），**仅当用户在配对设备上显式调用 `POST /rooms/{r}/runs/{id}/confirm`（或审批放行）时写入**；`autoStart`、模板派生或指挥者 `update_plan` 均绝不自动授予免审权限。
> - `run_check.command` 接受原命令字符串或完整 argv 数组；结构化候选使用后者以保留参数边界。
> - `run_check` 复用 Host 0.8 的 `argv` 执行器（超时 + Job Object 进程树回收）；观察模式下强制只读沙箱/命令约束。

### 2.4 轻量摘要（`RunSummary`，用于 Snapshot v2 与列表）
```json
{
  "id": "run_01...",
  "roomId": "room_...",
  "title": "为圆桌增加指挥者",
  "state": "compiling | draft | running | waiting_user | paused | done | stopped | failed",
  "observeOnly": false,
  "iteration": 1,
  "maxIterations": 3,
  "planVersion": 1,
  "activeTaskCount": 2,
  "doneTaskCount": 3,
  "totalTaskCount": 6,
  "pendingUserItemCount": 1,
  "estimate": { "turnsMin": 12, "turnsMax": 20 },
  "turnsUsed": 9,
  "maxTurns": 40,
  "elapsedMinutes": 24,
  "maxMinutes": 300,
  "totalTokens": 128400,
  "estimatedUsd": null,
  "rootMessageId": "msg_...",
  "planCardMessageId": "msg_...",
  "createdAt": "...",
  "updatedAt": "...",
  "finishedAt": null,
  "revision": 12,
  "etag": "\"run-12\""
}
```
> - 当 `state == "compiling"` 时，`plan`、`planCardMessageId` 可为 `null`。
> - `estimate` 是编译后估算的成员回合数区间，没有估算时为 `null`。
> - 编译失败或用户取消时，Run 回到 `draft`，并在 `userItems` 中给出可读的原因。

### 2.5 完整运行对象（`OrchestratorRun`）
在 `RunSummary` 所有字段基础上补充：
- `plan`: `OrchestratorPlan | null`
- `planEtag`: `"\"plan-{planVersion}\""`（**与 Run `etag` 分离**，避免用量/心跳更新导致指挥台编辑安排 `412` 冲突）
- `approvedCheckGrants`: `[{ id, argv: string[], workspace: string, grantedAt }]`
- `checkCandidates`: `[{ id, label, argv: string[], workspace: string, grantable: boolean, reason: string | null, granted: boolean }]`
  - 宿主用 `approval_rules.inspect_request` 对 `plan.proposedCheckCommands` 逐条预检后得到的列表，安排卡直接用它展示。
  - 非简单命令、或被规则拒绝的命令，`grantable=false`，并在 `reason` 里写明原因。
- `integration`: `{ branch: string | null, commit: string | null, state: "none | clean | conflict | published", conflicts: string[] }`
- `tasks`: `OrchestratorTaskRun[]`：
  ```json
  {
    "taskId": "backend",
    "iteration": 1,
    "attempt": 1,
    "ownerId": "carbon",
    "state": "planned | waiting_member | working | done | blocked | failed | skipped | uncertain",
    "startedAt": "...",
    "finishedAt": null,
    "lastActivityAt": "...",
    "lastNudgeAt": null,
    "nudges": 0,
    "stallFlagged": false,
    "turnKey": "msg_...",
    "boardItemId": "ticket_...",
    "worktree": {
      "isolated": true,
      "worktreeRoot": "...",
      "branch": "agents/room/run-xxx/carbon",
      "baseCommit": "abc123",
      "headCommit": "def456",
      "dirty": false,
      "mergeState": "none | clean | merged | conflict",
      "conflicts": []
    },
    "report": {
      "at": "...",
      "status": "done | blocked | failed",
      "summary": "...",
      "artifacts": [],
      "risks": [],
      "needs": [],
      "failures": 0,
      "total": 14,
      "approved": true,
      "evidenceStatus": "verified | warning | unverified",
      "evidenceWarnings": []
    }
  }
  ```
- `channels`: `[{ id, members, rounds, effectiveLimit, scope, usedMessages, usedRounds, unreadByMember, purpose }]`
- `discussions`: `[{ id, topic, members, roundsLimit, usedRounds, state, summary }]`
- `checks`: `[{ id, iteration, argv, command, workspace, preApproved, exitCode, passed, summary, outputExcerpt, at }]`
- `iterations`: `[{ iteration, startedAt, finishedAt, testsPassed, testsFailed, testsTotal, reviewerId, approved, reviewSummary }]`
- `userItems`: `[{ id, kind, title, question, options, blocking, resolved, answer, metadata, createdAt, resolvedAt }]`
  - `kind`: `"plan_confirm" | "question" | "checkpoint" | "plan_proposal" | "budget_exhausted" | "iteration_exhausted" | "task_escalated" | "worktree_conflict" | "approval_waiting" | "habit_suggestion"`
- `notes`: `[{ id, at, text }]`
- `budget`: `{ turnsUsed, maxTurns, conductorTurns, elapsedMinutes, maxMinutes, maxParallel, warningIssued }`
- `usage`:
  ```json
  {
    "turns": 11,
    "measuredTurns": 11,
    "conductorTurns": 14,
    "totalTokens": 128400,
    "inputTokens": 92000,
    "outputTokens": 36400,
    "cachedInputTokens": 41000,
    "reasoningOutputTokens": 12000,
    "durationMs": 420000,
    "estimatedUsd": null,
    "byMember": [{ "memberId": "sol", "actorRole": "member | conductor", "model": "gpt-6.2-sol", "turns": 4, "measuredTurns": 4, "durationMs": 120000, "inputTokens": 30000, "outputTokens": 12000, "totalTokens": 42000, "cachedInputTokens": 10000, "reasoningOutputTokens": 3000, "estimatedUsd": null }],
    "byTask": [{ "taskId": "backend", "iteration": 1, "ownerId": "carbon", "turns": 2, "measuredTurns": 2, "durationMs": 95000, "totalTokens": 38000, "estimatedUsd": null }],
    "byIteration": [{ "iteration": 1, "turns": 6, "measuredTurns": 6, "conductorTurns": 7, "durationMs": 210000, "totalTokens": 68000, "estimatedUsd": null }]
  }
  ```
- `summary`: `string | null`
- `memorySyncState`: `"none | proposed | synced"`

### 2.6 调度日志（`RunLogEntry`）、分工习惯（`OrchestratorHabits`）与模板（`OrchestratorTemplate`）
- `RunLogEntry`: `{ seq, id, runId, at, actor, kind, title, detail, digest?, tool?, toolArgs?, model?, iteration?, taskId? }`
- `OrchestratorHabits`: `{ scope: "host | room", roomId: string | null, markdown: string, revision: int, etag: string, updatedAt: string }`
- `HabitSuggestion`: `{ id, runId, roomId, scope: "host | room", proposedText, reason, state: "pending | accepted | dismissed", createdAt }`
- `OrchestratorTemplate`: `{ id, name, description, roomId: string | null, sourceRunId: string | null, planSkeleton, tags: string[], useCount: int, revision: int, etag: string, createdAt, updatedAt }`

---

## 3. REST API 冻结清单（全部位于 `/api/v1`）

### 3.1 消息发起与对话交互（兼容现有 `POST /rooms/{roomId}/messages`）
- **路径**：`POST /rooms/{roomId}/messages` → 返回 **`202 Accepted`**
- **线上传输模式值**：保留现有 `group`（前端「全群」）、`direct`（点名）、`fanout`（各自作答）、`discuss`（讨论）、`relay`（兼容旧接力）、`board`（兼容旧看板），新增 **`orchestrate`**（指挥）。
- **请求体扩展**：`mode: "orchestrate"` 时允许 `recipients: []`，并支持可选对象：
  ```json
  "orchestrate": {
    "runId": null,
    "templateId": null,
    "autoStart": false,
    "observeOnly": false,
    "worktreeMode": "auto"
  }
  ```
- **幂等与路由规则**：
  - 保留顶层响应字段 `id`（与现有消息响应一致），`mode == "orchestrate"` 时附加 `run: RunSummary`；
  - 同一 `clientMessageId` + 相同请求参数幂等返回同一消息与同一 Run；异参复用返回 `409`；
  - 若正文含 `@指挥者` 且未指定 `orchestrate.runId`：若当前圆桌恰有 1 个活跃/草案 Run 则自动路由；若存在多个候选 Run 返回 `409 ambiguous_run`（`details.candidateRunIds: string[]`），由客户端提示用户选择目标 Run 或新建 Run。默认上限为 1 时，`@指挥者` 总能唯一路由到当前 Run。
  - **并发上限**：新建 Run（未指定 `orchestrate.runId`）时，若本圆桌处于 `compiling / draft / running / waiting_user / paused` 的 Run 数已达 `maxActiveRunsPerRoom`，返回 `409 run_limit`，`details: { limit, activeRuns: RunSummary[] }`，不创建消息和 Run。客户端在已有进行中的 Run 时，默认把指挥模式的发言作为对该 Run 的插话（显式带 `orchestrate.runId`）；要开新 Run，需要先结束当前 Run，或在主机设置调高上限。

### 3.2 Run 生命周期、直接编辑与操作
| 方法与路径 | 必需头 / 并发控制 | 请求体 | 成功响应 |
| --- | --- | --- | --- |
| `GET /rooms/{r}/runs?state=all\|active\|finished&limit=30&before={cursor}` | — | — | `200 { runs: RunSummary[], nextBefore: string\|null }`（`(updatedAt DESC, id DESC)` 复合游标） |
| `GET /rooms/{r}/runs/{id}` | — | — | `200 OrchestratorRun` + `ETag: "run-{revision}"` |
| `GET /rooms/{r}/runs/{id}/logs?limit=100&beforeSeq={seq}&kind={kind}` | — | — | `200 { logs: RunLogEntry[], nextBeforeSeq: int\|null }` |
| `GET /rooms/{r}/runs/{id}/usage` | — | — | `200 RunUsage` |
| `POST /rooms/{r}/runs/{id}/confirm` | `If-Match: "plan-{v}"` 或 `"run-{rev}"` | `{ answers?: { [qid]: string }, checkIds?: string[], approvedCheckGrants?: [{ argv: string[], workspace?: string }]（旧，兼容）, worktreeMode?: "auto"\|"always"\|"serialize" }`。宿主按 `checkIds` 从 `checkCandidates` 取 `argv` 与 `workspace` 写入授权；`grantable=false` 的 id 返回 `400 invalid_request`；**未显式选择时不授权任何命令**。旧设备只传 `approvedCheckGrants` 时按显式列表预检；两者同时出现时仅使用 `checkIds`（包括空数组） | `200 OrchestratorRun` + `ETag` |
| `POST /rooms/{r}/runs/{id}/pause` | `If-Match: "run-{rev}"` | `{ reason?: string }` | `200 OrchestratorRun` + `ETag` |
| `POST /rooms/{r}/runs/{id}/resume` | `If-Match: "run-{rev}"` | `{}` | `200 OrchestratorRun` + `ETag` |
| `POST /rooms/{r}/runs/{id}/stop` | `If-Match: "run-{rev}"` | `{ reason?: string, cancelActiveTurns?: bool }` | `200 OrchestratorRun` + `ETag` |
| `PATCH /rooms/{r}/runs/{id}/plan` | `If-Match: "plan-{planVersion}"` | `{ ops: PlanPatchOp[], note?: string }`（`op: "set"\|"add"\|"remove"`, `path`, `value?`） | `200 OrchestratorRun` + `ETag`（`planVersion + 1`，不受 `locks` 限制） |
| `POST /rooms/{r}/runs/{id}/tasks/{taskId}/action` | `If-Match: "run-{rev}"` | `{ action: "skip"\|"retry"\|"nudge"\|"reassign"\|"cancel", iteration: int, attempt?: int, ownerId?: string, instruction?: string, reason?: string }` | `200 { run: OrchestratorRun, task: OrchestratorTaskRun }`（`cancel` 终态记为 `skipped` 或 `blocked` 并取消在途回合；过期 `iteration`/`attempt` 返回 `409 stale_task_attempt`） |
| `POST /rooms/{r}/runs/{id}/answers` | `If-Match: "run-{rev}"` | `{ userItemId: string, text?: string, option?: string, approve?: bool, extendTurns?: int, extendMinutes?: int, extendIterations?: int }` | `200 { run: OrchestratorRun, item: RunUserItem }` |
| `POST /rooms/{r}/runs/{id}/worktrees/merge` | `If-Match: "run-{rev}"` | `{ action: "preview"\|"merge"\|"abandon", target?: "integration"\|"workspace", memberId?: string }` | `200 { run: OrchestratorRun, target, integrationCommit, results: [{ memberId, branch, ok, state, dirty, conflicts, error? }] }`（逐成员返回，绝不把部分成功伪装为全成功） |
| `POST /rooms/{r}/runs/{id}/sync-memory` | `If-Match: "run-{rev}"` | `{ mode: "propose"\|"append", markdown?: string }` | `200 { run: OrchestratorRun, memorySyncState, proposalId? }` |

### 3.3 指挥者设置、分工习惯与常用安排模板
| 方法与路径 | 必需头 | 说明 |
| --- | --- | --- |
| `GET /rooms/{r}/orchestrator/settings` | — | 返回圆桌级指挥者设置与继承有效值（含 `ETag`） |
| `PATCH /rooms/{r}/orchestrator/settings` | `If-Match` | 更新圆桌级指挥者模型/Worktree 等覆盖 |
| `GET /orchestrator/habits` / `PUT /orchestrator/habits` | PUT 需 `If-Match` | 全局分工习惯 `{ markdown }` |
| `GET /rooms/{r}/orchestrator/habits` / `PUT /rooms/{r}/orchestrator/habits` | PUT 需 `If-Match` | 圆桌专属分工习惯 `{ markdown }` |
| `GET /orchestrator/habits/suggestions?roomId=...&state=pending` | — | 返回 `{ suggestions: HabitSuggestion[] }` |
| `POST /orchestrator/habits/suggestions/{id}/resolve` | — | `{ decision: "accept"\|"dismiss", scope?: "host"\|"room" }` |
| `GET /orchestrator/templates?roomId=...` | — | 返回 `{ templates: OrchestratorTemplate[] }` |
| `POST /orchestrator/templates` | — | `{ name, description?, sourceRunId?, roomId?, tags?, planSkeleton? }` → `201 OrchestratorTemplate` |
| `PATCH /orchestrator/templates/{id}` / `DELETE /orchestrator/templates/{id}` | `If-Match` | 修改或删除常用安排模板 |

### 3.4 对齐现有 Host 0.8 端点的扩展（严禁新建重复路径）
- **`GET /rooms/{roomId}?shape=v2`**：在 v2 快照中新增 `activeRuns: RunSummary[]`（最多 10 条）与 `runsNextBefore: string | null`（默认 `shape=v1` 保持完全兼容）。
- **`GET /usage?roomId=...&runId=...&from=...&to=...`**：沿用现有 `/usage` 路径，新增可选 `runId` 过滤与可选 `byRun[]` 汇总；兼容在线 `process_runs` 与已归档 `retired_runs`，保留 `measuredTurns`，无单价表时 `estimatedUsd: null`。
- **`POST /automations` / `PATCH /automations/{automationId}`**：沿用现有 `/automations` 路径，扩展 `mode` 枚举支持 `"orchestrate_observe"`（允许 `recipients: []`；触发时由宿主强制 `observeOnly=true`）。
- **`GET /attention`**：保留现有 `counts` 字段（`total`, `approvals`, `questions`, `blockers`, `decisions`）并追加可选 `orchestrator` 计数；未处理 `run.userItems` 统一投影进 `items[]`（附 `runId`, `userItemId`, `blocking`）。**`blocking=true` 的项禁止普通 `ack`（返回 `409 blocking_attention_item`），必须通过对应裁决接口处理后自动撤红点。**
- **标准错误码**：沿用 `{ error, code, requestId, details }`：`428 precondition_required`、`412 revision_conflict`（含 `details.etag`）、`400 invalid_request`、`404 not_found`、`409`（`ambiguous_run` / `run_limit` / `alias_conflict` / `stale_task_attempt` / `blocking_attention_item` / `readonly_unsupported` / `git_conflict` / `invalid_run_state`）。

---

## 4. WebSocket 实时事件协议（沿用 Host 0.8 统一信封）

严格沿用既有持久化事件信封：**`{ seq, type, data, createdAt }`**（房间事件在 `data.roomId` 中携带房间 ID；外层 `seq` 为断线续传游标与去重键；保留 `{ type: "resync", seq }` 特例）：

| `type` | `data` 固定结构 | 触发 `attention.updated` |
| --- | --- | --- |
| `run.created` | `{ roomId, run: RunSummary }` | 否 |
| `run.updated` | `{ roomId, runId, revision, patch }`（固定增量补丁对象：如 `state`, `iteration`, `budget`, `usage`, `summary`, `integration`, `memorySyncState`） | 当 `patch.state` 变为 `draft`/`waiting_user`/`paused` 时 |
| `run.plan.updated` | `{ roomId, runId, revision, planVersion, planEtag, plan, actor, note }` | 否 |
| `run.task.updated` | `{ roomId, runId, revision, task: OrchestratorTaskRun }` | 当 `task.state` 变为 `blocked`/`failed`/`uncertain` 时 |
| `run.channel.updated` | `{ roomId, runId, revision, channel }` | 否 |
| `run.check.recorded` | `{ roomId, runId, revision, check }` | 否 |
| `run.worktree.conflict` | `{ roomId, runId, revision, memberId, branch, conflicts, userItem }` | 是 |
| `run.user_item.updated` | `{ roomId, runId, revision, item: RunUserItem }` | 是 |
| `run.log` | `{ roomId, runId, entry: RunLogEntry }`（注意 `entry.seq` 是日志分页序号，外层 `seq` 是 WS 游标） | 否 |
| `orchestrator.habits.updated` | `{ roomId?, habits: OrchestratorHabits }` | 否 |
| `orchestrator.template.updated` | `{ roomId?, template? , id, deleted? }` | 否 |
| `orchestrator.settings.updated` | `{ roomId?, settings }` | 否 |

---

## 5. SQLite Migration 6 与关键后端约束

1. **Migration 6 建表顺序安全**：在 `schema.py` 第 6 版迁移事务内，先 `CREATE TABLE IF NOT EXISTS member_profiles(...)` 与 `board_items(...)`（确保全新空库同样成功），再补列 `member_profiles.aliases` 与 `board_items(run_id, orchestrator_task_id, iteration)` 及唯一映射索引 `(run_id, orchestrator_task_id, iteration)`（旧行保持 `NULL`）。
2. **原子派单与资源唯一锁**：在单次 `BEGIN IMMEDIATE` 事务中检查 Run 状态、依赖、旧队列占用、单 Run 与主机全局并行上限、以及两张唯一占用表：
   - `orchestrator_member_locks(room TEXT NOT NULL, member TEXT NOT NULL, run_id TEXT NOT NULL, task_id TEXT NOT NULL, iteration INTEGER NOT NULL, attempt INTEGER NOT NULL, PRIMARY KEY(room, member))`
   - `orchestrator_desktop_lock(singleton INTEGER PRIMARY KEY CHECK(singleton=1), room TEXT NOT NULL, run_id TEXT NOT NULL, task_id TEXT NOT NULL)`
   - 任务执行尝试表以 `(run_id, task_id, iteration, attempt)` 为唯一主键；派单锚点消息 + `host_work` + `orchestrator_turn_links` + 看板投影 + 审计 + 事件同事务提交，提交后才唤起 worker。
3. **完成释放时序**：`task_report(status="done")` 仅先记录结构化报告，**待成员原生回合结束、Worktree diff 与证据核对落盘后**再释放 `orchestrator_member_locks` 并触发下游合并预检与唤醒。
4. **Run 级独立指挥者会话与 MCP 鉴权**：
   - 新增 `orchestrator_sessions(run_id PRIMARY KEY, room, vendor, native_thread, active_tier, model, effort, token_hash, ...)`，**严禁复用 `(room, member)` 缓存键**，彻底隔离并发多 Run；
   - Codex 指挥者每轮 `turn/start` 显式传入 `model`、`effort`、`approvalPolicy: "never"`、`sandboxPolicy: {"type": "readOnly", "networkAccess": false}`；Agy/ACP 核对只读约束，不支持只读时显式返回 `readonly_unsupported`；
   - `tools/list`、`tools/call` 与 Codex 启动预授权共享同一白名单函数；指挥者 token 绑定 `runId`，成员 token 在活跃 Run 期间校验当前 `turnKey/attempt`；宿主强制执行单次唤醒 8 次工具调用上限。
5. **Worktree 累计集成预检**：
   - 并行写任务全部结束后，按确定顺序将所有隔离分支 tip 依次对**累计集成树**做 `git merge-tree --write-tree` 预检，发现脏工作树或未提交文件显式报错（绝不虚报已集成）；全部干净后落盘 `integrationCommit`，下游测试与审阅固定在该精确提交与隔离 cwd 上执行；
   - 默认合入 Run 集成分支，合回用户主工作区为显式操作（`target="workspace"`）；创建/合并/清理均记录意图与目标 OID，支持宿主崩溃后核对实际 refs 恢复。
6. **核心表清单**：`orchestrator_runs`（含原子 `revision`）、`orchestrator_plan_versions`、`orchestrator_task_runs`（含 `attempt`）、`orchestrator_channel_use`、`orchestrator_logs`、`orchestrator_user_items`、`orchestrator_timers`、`orchestrator_turn_links`、`orchestrator_sessions`、`orchestrator_check_grants`、`orchestrator_member_locks`、`orchestrator_desktop_lock`、`orchestrator_habits`、`orchestrator_habit_suggestions`、`orchestrator_templates`。
