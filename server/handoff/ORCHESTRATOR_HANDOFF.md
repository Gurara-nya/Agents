# Windows Host 0.9 圆桌指挥者交接

接口基准为仓库的 `orchestrator/CONTRACT.md` v1.0。运行时和离线交付使用同一个 OpenAPI 3.1 生成器。客户端可用 `features` 中的 `orchestrator.v1`、`orchestrator.controls`、`orchestrator.multiRun` 和 `members.aliases` 分别门控功能。

## 发起、重连与并发编辑

- 向 `POST /api/v1/rooms/{roomId}/messages` 发送 `clientMessageId`、`mode="orchestrate"` 和正文或附件，返回 `202 {id,run}`。新 Run 的第一帧为 compiling，安排卡稍后通过事件到达。显式 `orchestrate.runId` 可续谈。多候选时读取 `409 ambiguous_run` 的 `details.candidateRunIds`。
- 初次加载使用 `GET /api/v1/rooms/{roomId}?shape=v2`。读取最多十条 `activeRuns`，将 `runsNextBefore` 原样传给 `GET /rooms/{roomId}/runs?state=active&before=…`。详情、日志和用量按需读取。
- 编辑计划携带详情的 `planEtag`，生命周期和任务动作使用 `etag`。任务操作同时传当前 `iteration` 和 `attempt`。收到 412 后重取资源。运行事件按外层 `seq` 去重，同一提交内可有多个相同 revision 的子事件。日志分页使用 `entry.seq`。
- 需用户处理的事项进入原 `/attention`。安排卡由 confirm 处理，阻塞问题由 answers 处理。工作树批量操作逐项检查 `results[].ok`。取成本时使用原 `/usage?runId=…`，缺少单价的估算为 null。

## 执行边界

- 同一 Run 拥有专属指挥线程，每次唤醒轮换 MCP 凭证。成员凭证绑定本次执行尝试。每次唤醒最多八次工具调用。普通席位的持久原生会话与指挥任务独立。
- 在 Workspace Write 执行前同时检查席位权限、项目路径、圆桌成员占用、主机桌面占用与并发上限。任务报告先入库，原生回合退出后再检查文件和测试证据、更新看板并释放占用。结果不明的写回合进入 uncertain，由设备核对后重试或跳过。
- 设备授权绑定 Run、规范化 argv 和工作目录。计划、模板和自动开始均只携带命令建议。观察运行允许的宿主命令限定为固定的 Git 对象查询，包括 `git rev-parse HEAD`、`git rev-parse --show-toplevel`、`git cat-file -t HEAD` 和 `git ls-tree --name-only HEAD`。普通运行复用带超时和进程树回收的 Host 执行器。
- Git 工作树记录基线和分支 tip。测试、审阅及检查使用精确集成提交。目标默认是 Run 集成分支，发布至主工作区需显式指定 `target="workspace"` 并满足干净、可快进条件。脏树、未合入的提交和工作树身份不符会阻止清理。旧库自建的同名普通成员及凭证保留，系统身份使用独立记录。
- Codex 按轮显式传模型、推理强度、只读 sandboxPolicy 和 never 审批策略。Agy 核对 plan 模式和实际选项，通用 ACP 使用已启用配置的 readOnlyArgs。无法在跟进档运行时尝试规划档。诊断依据为原生回执和 Run 日志。

## 自动化验证

在仓库根目录使用指定 Windows 虚拟环境执行以下命令。

```powershell
.\.venv\Scripts\python.exe server/export_api.py
.\.venv\Scripts\python.exe server/export_api.py --check
.\.venv\Scripts\python.exe -m pytest -q server/tests
.\.venv\Scripts\python.exe -m unittest discover -s orchestrator/reference -q
```

验证包含原有 119 项回归、设备 HTTP 到 MCP 的完整派单收尾、双档参数与凭证隔离、真实 Git 累计冲突与发布、SQLite 恢复、定时观察、授权、预算、频道、待办和归档用量。Git 与通用 ACP stdio 测试实际启动子进程，Codex 和 Agy 模型轮次由协议替身驱动。在线账号与 Client 0.4.0 真机联调需在发布环境另行验收。

### 2026-11-29 Windows 验收记录

| 检查 | 实测结果 |
| --- | --- |
| 指定虚拟环境下的全量 server 测试 | 137 passed，另有 23 subtests passed。含原有 119 项及新增 18 项 |
| 指挥者参考引擎 | 18 项通过 |
| 离线 OpenAPI | 导出成功，`--check` 一致，OpenAPI 3.1 结构校验通过 |
| 指挥者子包及专项测试静态检查 | Ruff 通过 |

并发验收使用两个线程同时竞争同一席位，断言仅提交一个派单锚点对应的工作回合和一份占用。恢复验收覆盖可从原生回执还原正文的回合，以及结果不明、保留占用等待核对的回合。定时验收覆盖在同一时间槽重复触发，以及提示词含 `@指挥者` 时与已有可写 Run 的隔离。

## B2 安排卡确认

以 `orchestrator.checkIds` 探测。计划中的 `proposedCheckCommands` 每项包含 id、label、argv 和项目相对 workspace（null 表示项目根），任务用 acceptanceCheckId 引用。Run 详情的 checkCandidates 提供规范化绝对目录、grantable、reason 和 granted。配对设备只需提交选中的 checkIds。两个授权字段都缺省时不授予任何权限；旧设备仍可显式传 approvedCheckGrants，同时出现时以 checkIds 为准。授权按完整 argv 及目录匹配，run_check.command 可直接传 argv。
默认每桌 1 个活跃 Run，主机可配置至 3 个。409 run_limit 包含 limit 和 activeRuns。estimate 为成员回合估算，下限按任务数、上限按每次任务两回合及最大迭代数计算，两者均受成员回合预算约束；待编译为 null。取消编译或编译失败后可在同一草案续谈，或对草案执行 stop 释放名额。
