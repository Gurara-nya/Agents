# 后端优化与提升方案（交付版）

2026-11-29 · 对象：`server/` 与 `orchestrator/`（Host 0.9 开发中）· 交给后端开发者或后端 agent。路径都相对于仓库根目录。

## 1. 背景

Agents 是一个多 AI 圆桌工作台，后端是运行在 Windows 本机的 AgentsHost（Python asyncio + SQLite），驱动 Codex app-server 与 Antigravity ACP 成员，并由“指挥者”编排协作。本轮只做两件事：

- **B1** 给前端的“成员单页”提供数据支撑：模型继承、权限档位、可读的生效说明、守卫清单。
- **B2** 修正指挥者里会让交互混乱或让授权失效的地方。

依据：
- 评审结论：[README.md](README.md)。
- 前后端唯一准绳：`orchestrator/CONTRACT.md`。本文涉及的指挥者改动，契约里已经写好，按契约实现即可。
- 前端会怎么使用这些字段：见 [frontend.md](frontend.md) 第 4 节。

## 2. 已定决策（不再讨论）

1. 每张圆桌默认同时只有一个进行中的 Run（`maxActiveRunsPerRoom = 1`，仅主机级可调，最大 3）。
2. 验证命令结构化。只有用户在确认时传了 `checkIds`，才授权对应命令；不传就一条都不授权。
3. 成员的模型可以“跟随角色默认”，也可以“本桌单独指定”。
4. 权限对外用五个档位表达；映射到各厂商原生设置的逻辑只放在后端。
5. 别名只是名字，与其他成员冲突时拒绝保存。
6. 旧客户端必须继续可用：新字段只增不改，旧字段继续接受。

## 3. 任务

### B1 成员页的数据支撑

**现状**

- `server/room_server/agent_settings.py` 的 `view()` 返回 `requested` 和 `effective`，有三个问题：
  - **模型：** `binding.model` 永远有值，表达不了“本桌跟随角色默认”；改了角色默认模型，已入席的成员不会变。
  - **权限：** 由 `accessMode`、`approvalPolicy`、`approvalsReviewer`、`agyMode`、`agyTurbo`、`planGate` 拼起来，前端只能自己猜语义。其中 `planGate` 会经 `turn_policy` 把回合强制改为只读，用户看不出来。
  - **遗留字段：** `writeLockHeld`、`restrictedByWriteLock` 恒为 `False`。
- 守卫写在 `approval_rules.py` 的 `inspect_request` 和 `decide` 里，前端拿不到守卫清单。

**做法**

1. **模型继承**
   - 本桌设置的 `model` 允许为 `null`，表示跟随角色默认。
   - `GET rooms/{r}/members/{m}/settings` 返回 `model: { value, source: "seat" | "profile", profileDefault, verified }`。
   - 角色默认模型变化后，跟随默认的席位在下一轮切换到新模型，并重置“已验证”：Codex 在 `turn/start` 里显式传 `model`，Agy 用会话配置切换。
   - 迁移：已有席位中，`binding.model` 等于 `profile.model` 的，视为跟随默认；不相等的，视为本桌指定。
2. **权限档位**
   - 模型能力接口 `GET host/runtimes/{vendor}/models/{model}/options` 增加 `permissionPresets: [{ id, label, description, available, reason? }]`。
     - `id` 取 `readOnly`、`askFirst`、`autoRules`、`handsOff`、`fullAccess` 之一。
     - 可用性按厂商和模型能力判断，例如不支持 Turbo 的 Agy 没有 `handsOff`。
   - `PATCH …/settings` 支持写 `permissionPreset`，由宿主映射成 `accessMode`、`approvalPolicy`、`approvalsReviewer`、`agyMode`、`agyTurbo`。
     - 映射只写在 `agent_settings.py` 一处，并配单测。
     - 旧字段继续接受。
   - `GET …/settings` 返回 `permission: { preset, summary: string[], effective, restrictions: [{ source, text }] }`。
     - `summary` 用中文写清楚三件事：能改哪里、跑命令前问不问、谁审批。例如：`["可改：client/（本桌工作目录）", "跑命令前问你；命中自动放行规则的直接执行", "Codex 实际设置：workspace-write · untrusted · 审批人：你"]`。
     - `restrictions[].source` 取 `planGate`、`orchestratorTask`、`scribe`、`hostGuard` 之一，用来说明此刻为什么权限比档位更紧。
3. **守卫清单**
   - `GET rooms/{r}/members/{m}/approval-rules` 增加 `guards: [{ id, text }]`，只读，内容必须与 `decide` 里的实际守卫一致。
4. **清理**
   - 先发布能力标志 `members.agentPage`；等前端切换后，再删除 `writeLockHeld` 和 `restrictedByWriteLock`。
5. **文档**
   - 新增 `server/handoff/AGENT_PAGE.md`，写清每个字段的含义并附示例 JSON。
   - 同步更新 `openapi.json`。

**验收**

- 单测覆盖：
  - 五个档位 × 两个厂商的映射；
  - `planGate`、指挥任务、书记员各自产生的 `restrictions`；
  - 模型在“跟随默认”和“本桌指定”之间切换，以及迁移；
  - 只写旧字段时依然生效。
- 旧客户端不认识新字段时，行为与现在完全一致。

### B2 指挥者：命令授权与默认值修正

**现状**

- 安排卡上的验证命令是字符串。客户端按空格切分出 argv 再回传，宿主却按 argv 和工作目录精确匹配（`server/room_server/orchestrator/operations.py:823`），并拒绝非简单命令。结果是带引号、`&&` 或中文说明的命令，授权了也不生效。
- “测试用什么命令？”这个默认问题，与授权列表重复。
- 同一张圆桌可以同时开多个 Run，`@指挥者` 的路由经常需要用户二选一。

**做法**（契约 `orchestrator/CONTRACT.md` 已写好，按契约实现）

1. **验证命令结构化**
   - `orchestrator/plan.schema.json` 改为：
     - `proposedCheckCommands: [{ id, label, argv: string[], workspace: string | null }]`；
     - `task.acceptanceCheckId` 替代原来的 `acceptanceCommand`；
     - 旧的字符串形态只读兼容。
   - `orchestrator/prompts/compile.md` 要求：
     - 一条命令一项，给出 argv 数组和工作目录；
     - 不写 `&&`、`;`、`|`、重定向等运算符，复合命令拆成多项；说明文字放进 `label`；
     - 删掉“测试用什么命令？”这个默认问题。
   - 编译完成后，用 `approval_rules.inspect_request` 预检每条命令，结果放进 `run.checkCandidates`，每项带 `grantable`、`reason`、`granted`。非简单命令或被规则拒绝的命令，`grantable=false`。
   - `POST rooms/{r}/runs/{id}/confirm`：
     - 接受 `checkIds`，按 id 从 `checkCandidates` 取 argv 和工作目录，写入 `approvedCheckGrants`；
     - 传入 `grantable=false` 的 id 时返回 `400`；
     - 继续接受旧的 `approvedCheckGrants`；
     - 不传 `checkIds` 时，一条都不授权。
2. **默认每张圆桌一个 Run**
   - 主机设置的 `orchestrator.maxActiveRunsPerRoom` 默认为 1，可设 1–3；圆桌级覆盖不接受这个字段。
   - 计数时，`compiling`、`draft`、`running`、`waiting_user`、`paused` 都算进行中。
   - 新建时超出上限，返回 `409 run_limit`，`details` 为 `{ limit, activeRuns: RunSummary[] }`，并且不创建消息和 Run。
3. **预计开销与失败可读**
   - `RunSummary.estimate` 为 `{ turnsMin, turnsMax }`，由编译结果估算。
   - 编译失败或用户取消时，Run 回到 `draft`，并在 `userItems` 里给出可读的原因。
4. **别名校验**
   - `PATCH members/{id}` 时，别名与其他成员的名称或别名冲突（忽略大小写和空白），返回 `409 alias_conflict`，`details` 为 `{ alias, memberId }`。
   - 编译时只把别名当作名字来匹配。
5. **同步**
   - 同步更新 `openapi.json`、`orchestrator/reference` 及其单测。
   - 契约有任何偏差，要先改 `orchestrator/CONTRACT.md`，再改代码。

**验收**

单测覆盖以下情况：
- 命令结构化，以及简单命令预检；
- 按 id 授权后，`run_check` 免审执行；
- 不传 `checkIds` 时不授权；
- 旧客户端仍能确认开工；
- `run_limit`，以及 `@指挥者` 在单 Run 下唯一路由；
- `alias_conflict`；
- 编译失败时有可读原因。

## 4. 能力标志

| 标志 | 何时发布 |
| --- | --- |
| `members.agentPage` | B1 全部完成后 |
| `orchestrator.checkIds` | B2 第 1、3 条完成后 |
| `run_limit` | 默认行为，不需要标志；前端按错误码处理 |

## 5. 测试与交付

- 每条做法都配单测。普通回归用 `python -m unittest discover -s server/tests -v`；指挥者参考实现用 `python -m unittest discover -s orchestrator/reference -v`。
- 用到真实模型额度的验收脚本，运行前先告诉需求方。
- 不改 `client/`。
- B1 和 B2 分开提交。每次改接口都要运行 `python server/export_api.py`，并在 `server/handoff/` 写交接说明。
- 汇报内容：改动的文件、迁移说明、契约变化、测试结果，以及没做完的部分。

## 附：开场提示（直接粘贴给 agent）

```text
你负责 server/ 和 orchestrator/。

1. 请完整阅读 delivery-20261129/backend.md，严格遵守第 2 节的已定决策，先做 B2，再做 B1。
2. 指挥者相关的改动以 orchestrator/CONTRACT.md 为准；契约要变，先改契约。
3. 旧客户端必须继续可用，不要改 client/。
4. 每条做法都配单测；改了接口就运行 python server/export_api.py，并写交接说明。
5. B1、B2 做完后各自单独提交，然后按第 5 节汇报。
```
