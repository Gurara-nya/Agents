# 指挥者 · 规格与参考实现

本目录配合仓库根目录的 [ORCHESTRATOR_DESIGN.md](../ORCHESTRATOR_DESIGN.md)（第三版定稿）与前后端冻结契约 [CONTRACT.md](CONTRACT.md) 使用。

| 文件 | 内容 |
| --- | --- |
| `CONTRACT.md` | **Host 0.9 / Client 0.4.0 前后端冻结契约**（REST/WS/SQLite/Worktree/MCP 全定义） |
| `plan.schema.json` | 工作安排的 JSON Schema，可直接作为 Codex `turn/start` 的 `outputSchema` |
| `tools.json` | 指挥者和成员的 MCP 工具定义，并标明每个工具在第几期上线 |
| `prompts/conductor.md` | 指挥者的系统指令 |
| `prompts/compile.md` | 把一段话编译成工作安排的规则 |
| `prompts/assignment.md` | 派给成员的任务信封 |
| `prompts/digest.md` | 唤醒摘要的格式和唤醒规则 |
| `examples/plan.json` | 示例原话编译出的安排 |
| `examples/run.txt` | 用该安排模拟运行得到的时间线 |
| `reference/plan.py` | 安排的校验、锁定和修改，纯函数 |
| `reference/engine.py` | 宿主一侧的运行机制：派单检查、交流计数、迭代、催办、预算、摘要 |
| `reference/simulate.py` | 用脚本化的成员和固定策略的指挥者，把示例跑一遍 |
| `reference/test_reference.py` | 15 个单元测试 |

在仓库根目录运行。只用到标准库，需要 Python 3.11 及以上。

```powershell
python orchestrator/reference/simulate.py
```

```powershell
python orchestrator/reference/simulate.py --digest
```

```powershell
python -m unittest discover -s orchestrator/reference -v
```

## 接进宿主时

参考实现是同步的，状态都在内存里。接入时需要做以下几件事：

- **状态持久化**：存进 SQLite 的类型化表，包括 runs、plan_versions、task_runs、channel_use、run_events 和 decisions。指挥者每次唤醒时看到的摘要和它的工具调用都要存下来，便于审计。
- **监管循环**：宿主每分钟调用一次 `tick`。成员的过程更新（工具调用、文字输出）都要调用 `activity`，否则会被误判为卡住。
- **派单**：`assign` 被接受后，依次执行：
  1. 写一条锚点消息作为 `host_work.source`，避开 `UNIQUE(source, member)`；
  2. 写入 `host_work` 队列；
  3. 成员这一轮的输入使用 `prompts/assignment.md`。
- **成员侧工具**：
  - `task_report` 和 `ask_conductor` 是新增的成员侧 MCP 工具；
  - 运行进行中，`send_message` 先经过 `peer_message` 的轮次检查。
- **唤醒指挥者**：依次执行 `drain`、`digest`，然后用 `turn/start` 让指挥者走一轮。它的工具调用由 `Run.call` 执行；`ToolError` 作为工具结果返回给它，由它决定下一步。
- **`simulate.py` 里的 `conductor()`**：只是测试替身。真实系统里，下一步做什么由模型决定。
