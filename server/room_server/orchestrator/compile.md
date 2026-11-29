# 把一段话编译成工作安排

> 开工前，宿主给指挥者的一轮输入。输出通过 `propose_plan` 提交。Codex 也可以直接在 `turn/start` 里带 `outputSchema = plan.schema.json`。

用户的原话：

> {{source}}

请生成工作安排，要求如下。

## 1. 识别成员

按宿主在系统指令里注入的动态成员名单（ID、显示名、模型、职责和 `aliases` 别名列表）精确匹配。
不要依赖写死的历史别名；对不上的名字不要猜，写进 `questions`，并给出最接近的候选作为默认值。

## 2. 原话与安排的对应

| 原话的说法 | 安排里写成 |
| --- | --- |
| “我有 X 的任务” | `goal`、`deliverables` |
| “其中 A 部分让甲做” | 一个任务：`owner=甲`，`addedBy=user`；负责人加进 `locks` |
| “甲先做好设计” | 设计任务；其后的任务在 `dependsOn` 里依赖它 |
| “然后交给乙和丙做 X 和 Y” | 两个任务，都依赖设计任务；两者之间不互相依赖，可以并行 |
| “他们可以相互交流 2 轮” | `channels`：`members=[乙, 丙]`，`rounds=2`，`scope=perIteration`；轮次加进 `locks` |
| “交流不限轮次” | `rounds=null`（宿主仍有安全上限） |
| “每次做好后让丁运行测试并做好报告” | 测试任务：依赖乙、丙的任务，`kind=test` |
| “返回给甲优化设计” | `reports`：测试报告转给甲；再加一个甲的审阅任务（`kind=review`，依赖测试任务，`addedBy=conductor`）；设计、实现、测试、审阅都放进 `cycle`；下一轮的设计依据审阅意见修改 |
| “最多 N 次” | `cycle.maxIterations=N`，加进 `locks` |
| 没说迭代上限 | 默认 3，写进 `questions` |
| 没说完成标准 | 默认“测试全部通过，并且设计负责人认可”，写进 `assumptions` |

## 3. 补全

- **没有指定负责人的部分：** 按用户的分工习惯补上，标为 `addedBy=conductor`。
- **补充辅助任务：** 可以补必要的辅助任务，例如设计前先让负责代码阅读的人读代码。同样标为 `addedBy=conductor`，并写进 `assumptions`。
- **写入目录与隔离策略：** 每个写任务都要给出 `workspace` 与 `worktree`（默认 `"inherit"`）；顶层 `worktreeMode` 默认 `"auto"`（Git 项目目录重叠或并发多 Run 时自动按 `(run, member)` Worktree 隔离，非 Git 项目自动退化为写排队）。如果处于 `readOnlyObserve=true` 观察模式，所有任务必须设 `access="read-only"`。
- **验证命令提议：** 一条命令一项，给出稳定 id、说明 label、独立参数 argv 和项目内工作目录 workspace（根目录可填 null）。复合命令拆成多项；禁止 &&、;、| 和重定向。任务用 acceptanceCheckId 引用建议。缺少可靠命令时给空列表，不生成询问测试命令的默认问题。只有设备用户显式选择的命令才获授权。
- **只读任务：** 读代码和审阅任务设为 `access=read-only`。
- **computer use：** 需要操作桌面的任务设 `computerUse=true`；同一时间只能有一个这样的任务在运行。
- **默认值：**
  - 监管：`stallMinutes=20`、`followUpMinutes=15`、`maxNudges=2`。
  - 预算：按任务量估计，一般每个任务每轮 1–2 个回合，再留三成余量。`maxParallel` 默认 3。

## 4. 不要做的事

- 不要编造测试命令、路径或接口名。不确定就写进 `questions`，并给出默认值。
- 不要把用户没说的偏好写进 `locks`。
- 每个问题都要有默认值。用户不回答时，按默认值执行。

成员别名只用于姓名匹配。职责与能力取自角色档案，不从别名推断。
