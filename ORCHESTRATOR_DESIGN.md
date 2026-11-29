# 圆桌指挥者（Orchestrator）设计方案 · 第三版定稿

2026-11-29 · 核心主线架构（整合全三期能力，对齐 Windows Host 0.9 与 Client 0.4.0）。
完整接口、事件、SQLite Schema 与边界契约见 [orchestrator/CONTRACT.md](orchestrator/CONTRACT.md)；结构化规格与参考实现见 [orchestrator/README.md](orchestrator/README.md)。

**一句话：圆桌指挥者是整个产品的多 Agent 协作核心。你用一段话交代目标与分工，指挥者编译为可交互的工作安排，随后作为事件驱动的项目经理派单、协调交流、核对证据、管理 Worktree 隔离与迭代，宿主守住一切边界。**

---

## 1. 产品定位与核心工作流

### 1.1 输入区心智收敛（三大主模式）
为避免编排方式碎片化，聊天输入区收敛为三个清晰的核心模式：
1. **指挥（`orchestrate`，首位核心模式）**：用自然语言发起多 Agent 协作运行；支持套用常用安排模板、附加文件，也可以说“直接开始”跳过确认。
   - **发言方式不默认为指挥**：按圆桌记住上次的发言方式，首次默认“对话”，避免随手一问就启动规划。
   - **每张圆桌默认同时只有一个进行中的 Run**：已有 Run 时，指挥模式的发言默认是对它插话。可在主机设置 `maxActiveRunsPerRoom` 中调高并发上限，最大 3。
2. **对话（点名 `direct` / 全群 `broadcast` / 各自 `independent`）**：轻量化日常问答与单轮操作。
3. **讨论（`discuss`）**：自由开放式多轮研讨与观点收敛。

> 原 `relay`（接力）与 `board`（手动看板派单）保留后端 API 与旧数据兼容，在前端输入区收纳至「更多模式」二级菜单，不再占据主模式栏。

### 1.2 三视图联动（时间线 / 流程 / 指挥台）
主工作区提供 **时间线 / 流程 / 指挥台** 三视图无缝切换：
- **时间线**：呈现自然对话流、指挥者**安排卡（Plan Card）**、派单锚点、成员公开回复与关键里程碑汇报；支持将整次 Run 折叠为一个轮次块。
- **流程**：展示单轮/多跳的实时成员过程卡片与交接连线。
- **指挥台（核心全画布工作台）**：
  - **顶部 Run 标题栏**：显示当前 Run 的名称、状态、迭代和预算。历史 Run 收进“历史”下拉。只有在主机调高了并发上限、并且同时有多个 Run 时，才显示并发 Run 胶囊切换栏。
  - **中央交互式 DAG 主画布**：按依赖分栏自动布局、并行任务纵排、交流渠道以 `↔ 轮次` 连线标注、迭代闭环高亮回指；支持切换历史/当前迭代轮次、查看预算与 Token/耗时成本条、以及暂停/继续/停止。
  - **右侧上下文详情抽屉**：
    - 未选中画布元素时：展示成员在线占用与催办次数、各轮迭代测试通过/失败趋势与设计结论、调度决策审计流（含每次唤醒摘要与笔记）、以及待用户处理项。
    - 点击任意任务节点：直接编辑负责人、说明、权限、Worktree 模式、验收命令、跳过/重试/立即催办，或一键打开该任务的完整工作过程窗口与产物 diff。
    - 点击任意交流渠道连线：直接修改轮次上限（或设为不限）、查看已用额度与通道消息记录。
  - **底部快捷条**：只放暂停、继续、停止。跟指挥者说话统一用主输入框；在指挥台选中某个 Run 时，主输入框自动以它为目标。“模板”“分工习惯”的入口放在主输入框的“指挥选项”菜单里。
- **右侧「会议桌」栏**：保留精简的指挥进度总览卡片（一键跳转指挥台），同时看板、待办收件箱与圆桌记忆与指挥者深度联通。

---

## 2. 指挥者大脑：双档可配置与动态成员别名

### 2.1 系统席位与双档模型路由
- 新增内置系统席位 `orchestrator`（与 `scribe` 同类，不占用普通参会成员名单，仅在运行期间持有原生会话；每次 Run 拥有独立线程）。
- **双档模型路由（主机级默认 + 圆桌级覆盖）**：
  - **规划/裁决档（`planningModel` / `planningEffort`）**：用于编译工作安排、修订安排卡、每轮迭代审阅决策、冲突/异常处理与最终收尾（默认 `openai` / `gpt-6.2-astra` / `high`）。
  - **日常跟进档（`routineModel` / `routineEffort`）**：用于常规派单、回答成员问题、卡顿催办与定时回访（默认 `openai` / `gpt-6.2-sol` / `medium`）。
  - **多运行时兼容**：默认使用 Codex App Server 线程（每轮 `turn/start` 显式传模型与推理档位，避免覆盖污染后续轮次；会话过长时调用 `thread/compact/start` 压缩，以宿主状态摘要为唯一事实源）；同时支持在设置页将指挥者切换为 `google`（Agy）或已启用的自定义 `acp:<id>` 运行时（不支持单线程切模型的运行时自动回退使用规划档模型）。
- **工具裁剪**：MCP `tools/list` 按身份严格裁剪：
  - `orchestrator` 只拿到指挥者专属工具集；
  - 执行成员在活跃 Run 中额外获得 `task_report` 与 `ask_conductor`，其 `send_message` 经过宿主交流渠道与轮次门控。

### 2.2 动态成员档案别名（`aliases`）
- 在 `member_profiles` 持久化 `aliases: string[]` 字段（如 `sol` 可配置 `["6.2 Sol", "6.2sol"]`，`carbon` 可配置 `["Neon", "4 Carbon"]`），可在成员管理面板随时维护。
- 编译工作安排时，宿主将本圆桌成员的 ID、显示名、模型、职责和 `aliases` 动态注入提示词，彻底移除写死在模板里的成员映射表。对不上的名字绝不瞎猜，写入安排卡 `questions` 并给出最接近候选作为默认值。

---

## 3. 核心引擎与全三期能力架构

```text
用户一句话 / 模板 / 定时观察 ──▶ 指挥者（规划档编译）──▶ 安排卡（确认或“直接开始”）──▶ Run 运行态
                                                                                          │
        ┌── 宿主事件聚合（2–5s 防抖）：完成/证据核对/提问/卡顿/交流超限/审批久等/Worktree冲突/用户插话 ◀───┐
        ▼                                                                                 │
 指挥者会话（按场景切规划/跟进档）──MCP 工具──▶ 宿主确定性引擎（SQLite + 校验 + 锁边界）──派单/插话──▶ 成员（共享或 Worktree 隔离）
   以宿主 Digest 为唯一事实来源                  看板同步 · 待办收件箱 · 用量归因 · 审计落盘       task_report / ask_conductor / send_message
```

### 3.1 完整工具集（全三期一步到位）
| 身份 | 工具 | 职责与宿主约束 |
| --- | --- | --- |
| 指挥者 | `propose_plan` | 开工前提交或修订符合 `plan.schema.json` 的安排卡 |
| 指挥者 | `update_plan` | 运行中增量补丁；触及用户 `locks` 字段一律拒绝对齐，必须先 `ask_user` 生成改动提议 |
| 指挥者 | `assign` | 派发就绪任务；校验前置完成、上游同伴消息已读、成员全局空闲、并行上限、写目录/Worktree 策略、桌面独占与预算 |
| 指挥者 | `message` | 通知 / 答复 / 催办（`kind=followUp` 计数）；工作中的 Codex 成员走 `turn/steer` 实时插话，ACP/空闲成员按 `wake` 排入下一轮 |
| 指挥者 | `request_report` | 要求成员用 `task_report` 汇报进展（计为一次催办） |
| 指挥者 | `start_iteration` | 开启下一轮迭代；校验本轮无运行中任务且未达 `maxIterations` |
| 指挥者 | `open_discussion` | 发起有主题、成员与轮次上限的受控专题讨论（解决跨人分歧），结束后由宿主回收结论 |
| 指挥者 | `run_check` | 由宿主在指定工作目录/集成分支执行验证命令（单测/构建/Lint），解析退出码与失败摘要并存档为不可篡改证据 |
| 指挥者 | `ask_user` | 向用户发起结构化决策（可附选项与 `blocking` 标记），统一进入 Attention 收件箱 |
| 指挥者 | `report_to_user` | 里程碑汇报（默认 10 分钟节流，`level=warning` 豁免） |
| 指挥者 | `set_timer` | 注册定时回访唤醒 |
| 指挥者 | `note` | 写入调度工作笔记（实时展示于指挥台并注入后续唤醒摘要） |
| 指挥者 | `mark_done` | 附证据标记 `kind=custom` 完成标准 |
| 指挥者 | `finish` | 核验完成标准满足且无在途任务后收尾交付总结（支持 `force=true` 写明原因强退）；可生成习惯沉淀建议与记忆同步提案 |
| 指挥者 | `wait` | 明确声明本次唤醒无需额外动作，继续等待事件 |
| 成员 | `task_report` | 汇报 `progress / done / blocked / failed`；测试任务填 `failures / total`，审阅任务填 `approved`；宿主自动执行证据核对 |
| 成员 | `ask_conductor` | 向指挥者求助、上报交流超限分歧或阻塞 |
| 成员 | `send_message` | 运行期间经过宿主交流渠道白名单与轮次上限拦截 |

### 3.2 智能 Worktree 隔离与单圆桌并发多 Run
- **隔离策略（`worktreeMode`：默认 `auto`，可在主机/安排卡/指挥台切为 `always` 或 `serialize`）**：
  - **单 Run 且目录不重叠**：Git 与非 Git 项目均可在工作区直接并行写入（如 `client/` 与 `server/`）。
  - **目录重叠或单圆桌并发多 Run（Git 项目）**：`auto` 模式自动为冲突写任务创建按 `(room, runId, member)` 粒度隔离的 Git Worktree（路径 `worktrees/{room}/runs/{runId}/{member}`，分支 `agents/{room}/run-{runId}/{member}`），杜绝并发 Run 互相污染。
  - **测试前预检与合入**：当并行写任务全部 `done`、下游 `test` 或 `review` 就绪前，宿主使用 `git merge-tree --write-tree` 预检：
    - 零冲突：自动合入 Run 集成分支/目标工作区并继续派发测试；
    - 存在冲突：自动暂停下游派单，发出 `run.worktree.conflict` 事件并写入 Attention 收件箱，由用户在指挥台查看 diff 冲突并裁决（或交指挥者指派成员解决）。
  - **非 Git 项目**：自动平滑退化为目录重叠串行写排队。
- **默认不并发**：每张圆桌同时只允许 1 个进行中的 Run，编译中、待确认、暂停的都算在内。超出时返回 `409 run_limit`。主机设置 `maxActiveRunsPerRoom` 调高（最大 3）后，才适用下面的仲裁规则。
- **并发多 Run 资源仲裁**：
  - **成员占用（圆桌全局）**：同一成员同一时刻仅执行一个任务；若 Run B 试图派单给正在执行 Run A 的成员，宿主返回可等待状态，待成员空闲时触发事件唤醒 Run B 继续派单。
  - **桌面独占（主机全局）**：`computerUse=true` 的任务全主机互斥，且开始前须经用户确认。
  - **并行上限**：同时遵守单 Run 的 `budget.maxParallel` 与主机全局 `hostSettings.maxParallel`。

### 3.3 自治边界、证据核对与安全规则
- **平衡自治默认值**：
  - 开工前默认先生成**安排卡**等你点「开始」；若原话明确含“直接开始 / 跳过确认”，校验通过后直接进入 `running`。
  - 指挥者可按分工习惯自主补充辅助任务（如先读代码、加审阅），必须标明 `addedBy: "conductor"` 并写入 `assumptions`。
  - 默认参数：`maxIterations = 3`、`channels.rounds = null` 安全上限 `8` 轮/迭代、`stallMinutes = 20`、`followUpMinutes = 15`、`maxNudges = 2`、汇报节流 `10` 分钟。
- **证据核对（Evidence Verification）**：
  - 成员调用 `task_report(status="done")` 时，宿主自动核查该成员本轮过程轨迹（`process_steps` 中的文件修改 diff、终端执行记录与退出码、已发布产物）以及 `run_check` 证据。
  - 若 `kind=implement` 声称完成却零 diff 且无解释，或 `kind=test` 报告 `failures=0` 却无任何成功测试命令记录/与最近 `run_check` 矛盾，宿主在唤醒事件中附带 `evidenceWarnings[]`，指挥者必须要求补充证据或调用 `run_check` 独立验证。
- **`run_check` 审批规则**：
  - 在安排卡上已展示并经用户点击「开始」确认的验证命令（如 `testCommand` 及其子命令），在对应 Run 内调用 `run_check` 自动免审执行；
  - 临时新增的检查命令遵循圆桌既有 `ApprovalRules`（命中放行前缀则自动执行，否则走原生审批弹窗）。
- **长等审批提醒**：成员任务等待用户原生权限审批超过阈值（默认 5 分钟，主机设置可配）时，宿主触发 `approval.waiting` 提醒指挥者与收件箱，避免误判为成员卡顿。

---

## 4. 与 Host 0.8 现有系统的深度融合

| Host 0.8 既有系统 | 融合方式 |
| --- | --- |
| **看板（Board）** | Run 中每个任务实时投影/同步为看板条目（带 `runId`、`orchestratorTaskId`、`iteration` 元数据），在会议桌看板页签可直观查看并跳转指挥台 |
| **统一待办（Attention Inbox）** | 指挥者的安排卡待确认、`ask_user`、检查点、卡顿升级、预算耗尽、迭代上限、审批久等提醒、Worktree 合并冲突与习惯沉淀建议全部汇总至 `GET /api/v1/attention`，统一红点与快捷键处理 |
| **用量与成本（Usage）** | 新增 `orchestrator_turn_links` 表记录每次成员与指挥者回合归属的 `(runId, taskId, iteration, actorRole)`，扩展 `GET /api/v1/host/usage` 与 `GET /api/v1/rooms/{r}/runs/{id}/usage` 输出按 Run / 任务 / 迭代 / 成员维度的 Token、耗时与估算成本 |
| **定时自动化（Automations）** | 扩展现有 `automations` 支持 `mode: "orchestrate_observe"`：按周定时触发只读「观察运行」，仅允许 `access="read-only"` 任务（读代码、巡检、跑只读检查），产出观察报告或待确认的修复安排卡，绝不未经确认自动改代码 |
| **圆桌记忆（MEMORY.md）** | Run 收尾时可一键将核心交付、设计决策与遗留项写入圆桌 `MEMORY.md`（或生成待审核记忆提案） |
| **分工习惯与常用模板** | 持久化全局与圆桌级自然语言「分工习惯（`habits`）」，Run 结束时指挥者可提议沉淀新习惯（需用户同意）；任意已完成 Run 可一键「保存为常用安排模板（`templates`）」，后续在指挥输入框一键套用或口头引用“按上次的模板做 X” |

---

## 5. 可靠性与崩溃恢复

1. **宿主 SQLite 为唯一事实来源**：Run 状态、安排版本历史、任务执行实例、交流用量、调度决策审计（含每次唤醒 Digest + 工具调用）、用户待办、定时器、分工习惯与模板全部存入版本化迁移（Migration 6）的类型化表。
2. **宿主重启恢复**：重启后所有未终结 Run 自动恢复监管循环；中断时处于 `working` 且结果不明的成员回合标为 `uncertain`（绝不盲目重发写操作），并向指挥者注入恢复说明 Digest 由其核对后决定继续或重试。
3. **权限只收紧不放宽**：指挥者只能下调任务权限（如改为 `read-only`）、增加审阅或减少并行，绝不能替用户批准原生权限请求或越过用户 `locks`。

---

## 6. 交付与协同实施路线

1. **契约冻结**：以本文件与 [orchestrator/CONTRACT.md](orchestrator/CONTRACT.md) 为前后端唯一准绳，同步升级 [orchestrator/](orchestrator/README.md) 规格与参考引擎单元测试。
2. **Codex 架构审阅**：新开独立 `gpt-6.2-astra` 后端线程审阅契约，确认 SQLite 迁移、Codex App Server 双模型切换、Worktree 预检合入与 MCP 裁剪无遗漏。
3. **前后端并行落地**：
   - **后端（Codex · Host 0.9）**：实现 `server/room_server/orchestrator/`、动态 `aliases`、全套 REST/WS/MCP 端点、成本归因、定时观察与完整单测/真机验收，导出最新 `openapi.json` 与 handoff。
   - **前端（Antigravity · Client 0.4.0）**：收敛输入区三模式、实现安排卡、三视图切换与全画布交互式「指挥台」（并发 Run 切换、实时可编辑 DAG、上下文抽屉、迭代对比、调度日志、成本面板、习惯与模板库、Mock 全链路演示），完成单测与暗/亮视觉验收。
4. **端到端联调与发布**：真实 Host 0.9 ↔ Client 0.4.0 联调验证，构建独立 Windows x64 Client 0.4.0 并启动验收。
