# 同类产品调研 · 可借鉴点

2026-11-28 · 起因：DeepSeek 开源了 dsh-superagent。本文只记事实和借鉴结论，具体任务见各交付包里的 `PLAN.md`：后端包编号为 B，前端包编号为 F。两个包里各附一份本文，内容相同。dsh-superagent 和 DeepSeek Harness 读的是仓库文档，其余来自官方文档和发布报道，链接在文末。

## 结论

我们的定位是：多家厂商的原生会话坐在同一张圆桌上，公开讨论、互相点名接力、提交补丁，原生权限由你审批。拿看过的产品对照：

- **没有直接对标的产品。**
  - 多数产品是单一厂商的并行 worker：Codex app、dsh-superagent、Kimi Agent Swarm、DeerFlow。
  - 多厂商的产品各跑各的：JetBrains Air 的 agent 各自运行，只能“换一个 agent 来审阅”。
  - 成员之间直接发消息、共享任务表的，只有 Claude Code Agent Teams（DeepSeek Harness 也有一个实验开关），都只支持自家模型。
  - 跨厂商圆桌这个方向成立。
- **差距在三处：**
  1. **协作机制。** 我们靠轮流发言：接力和互评都按固定顺序轮转。别人用共享任务表（依赖、认领、完成门禁）、计划先审和互审来组织多人工作。
  2. **注意力。** 本机库里 22 个回合触发了 92 次审批。dsh-superagent 的原则是只在需要人时打扰人。Codex 协议本身支持“本会话内允许”和“按命令前缀放行”，我们还没接。
  3. **运行时工程。** 流式增量仍然落库，每段都重写整条消息；副作用散落在调度器里。DeepSeek Harness 的“流式只走内存、结束时提交一次”，以及 dsh-superagent 的“单写者 + 事务内入队的副作用队列 + 发件箱”，正好对应这两个问题。

## DeepSeek dsh-superagent

**是什么。**
- 2026-10-31 开源（MIT），仓库 `deepseek-ai/dsh-superagent-prototype`。
- README 写明是研究原型，“不是 DeepSeek 官方产品”，与内部版本也不同。
- 它是 DeepSeek Harness 的一个 bundle（TypeScript），盯住一个 GitHub 仓库，可选接入飞书（默认关闭）。
- 有权限的人提出请求后，它开一张工单，在独立会话里做完，再把结果（通常是 PR）回到原对话。

**流程。**

1. Source 产生不可变的 Trigger，Intake 去重后入库。
2. Gate 按确定性规则判断发起人有没有权限，以及请求强度是 explicit 还是 inferred。
3. 主会话里的 MasterAssessor 用模型判断：accept、attach、stop 或 ignore。
4. Accept 在一个事务里同时创建：
   - Ticket；
   - Mandate，即不可变的授权记录；
   - Assignment；
   - 确认消息。
5. DshExecutor 为每张工单开一个 worker 会话和一个目录，目录通常是 git worktree。
6. worker 用 `orchestrator_report` 回报状态：progress、waiting、ready、blocked、failed 或 dropped。
7. 回复经 Outbox 发出，用途只有 acknowledgement、answer、result、attention 四种。

**值得学的设计。**
- **单写者。** Engine 是领域状态的唯一写者，方法同步执行。外部动作在事务内写进 Effects 队列，提交后才执行。
- **副作用队列。** 同一 kind/key 的副作用合并成一条。失败后指数退避（2 秒起翻倍，最多 60 秒）；连续失败 3 次才在健康面板报错。
- **发件箱。** Outbox 按消息 ID 记回执，从不重复入队。同一张工单发往同一对话的消息保持顺序。
- **主动行为分三档。** off、observe（只记录“本来会接”）、auto。文档建议先用 observe，复核记录后再开 auto。
- **少占用注意力。** 原则是“尽量少占用人的注意力”：开工确认一次，工作时保持安静，只在出结果、要提问或失败时再说话。面板只列需要人处理的事。
- **重启恢复。** 重启后，中断的 Assignment 带一段恢复说明继续，要求 worker 先检查目录、git 历史和 GitHub，再决定是否重复外部操作。

**短板**（文档自述）：
- worker 以运行者的系统账户执行命令，不逐条审批。
- 包装和目录“不是安全边界”。
- 旧记录不清理，会无限增长。
- 信任边界尚未定义。

所以借它的编排和可靠性设计，不借它的权限模型。

## DeepSeek Harness（dsh）

**是什么。** 2026-08 发布的开发者预览（MIT，Node/TypeScript，基于 Cordis 插件框架）。模型适配、工具、会话日志和 agent loop 都是可替换的插件。内置 `web`、`headless`、`sdk`、`sdk-minimal`、`acp` 几种 profile；其中 `acp` 让它本身可以作为 ACP agent 被调用。

**值得学的设计。**
- **会话即日志。** 会话是带连续 `seq` 的追加式事件日志，模型的消息历史从日志推导出来，不单独存。原则是“模型看到的都要记下来”：每次请求都能从日志复原。
- **流式不落库。** 流式片段只在进程内广播。一次回答结束时整体提交为一条消息，失败的尝试单独记录。
- **事件分级。** 事件分为必需和可忽略两类。遇到不认识的必需事件时拒绝复原，不静默丢弃。
- **压缩可追溯。** 压缩表示为“替换一个 seq 区间”，摘要必须列出被替换的序号，原始记录保留。
- **工具决策只有四种。** 工具调用前的决定是 allow、deny、ask、cancel 之一，策略不能改写参数，理由是历史、审计、界面和执行必须一致。最后还有一道只能拒绝、不能放行的 ToolGuard。
- **工具结果卡片。** 结果按类型渲染成 generic、terminal、diff、search、read、web 等卡片。卡片是参数加结果的纯函数，可以从日志重放。
- **轨迹视图。** Web UI 按回合显示轨迹：总耗时和调用数，以及每次调用的输入、模型、参数、结果和用时。
- **结束原因枚举。** 回合结束原因有 completed、blocked、max-tokens、aborted、error、interrupted（崩溃恢复时补记）和 forked。

**注意**：它有一个会话日志上传服务（`sessionLogDeepSeek`，可配置排除规则），上传策略我们没有核实。只借设计，不引入代码。

## Claude Code Agent Teams

**是什么。** Anthropic 的实验功能，用 `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1` 开启。一个 lead 会话带若干 teammate，每个 teammate 是独立的实例。

**值得学的设计。**
- **共享任务表。**
  - 状态有 pending、in progress、completed 三种。
  - 任务可以依赖其他任务，前置完成后自动解锁。
  - 认领用文件锁防止并发冲突。
  - teammate 做完一项后，会自己认领下一项未阻塞的任务。
- **直接发消息。** 成员之间用 `SendMessage` 直接通信，写进对方收件箱成功才算发出。teammate 停下时，会把最终答复作为空闲通知发给 lead。
- **计划审批。** 计划审批是一条协议消息：先出计划，批准后才动手。
- **审批不可转交。** 权限请求都汇总到 lead 那里，由用户处理。teammate 不能替用户批准；被拒的操作也不能转交给别的 teammate 去做。
- **质量门禁。** 有 `TeammateIdle`、`TaskCreated`、`TaskCompleted` 三个钩子。退出码 2 表示拦下，并把原因反馈回去。
- **成员面板。** 界面上每位成员一行，可以用键盘选中，查看记录、发消息或停止。空闲成员超过三位时折叠成一行。
- **官方建议。** 3–5 位成员，每人 5–6 项任务，按文件划分归属以避免冲突。已知问题是任务状态可能滞后，导致后续任务卡住。

## OpenAI Codex app 与 app-server 协议

**Codex app**（Windows 版 2026-03-04 发布）：
- 一个窗口里管理多条线程。
- 内置 worktree，多个 agent 可以并行修改同一个仓库。
- 审阅面板可以对 diff 写行内评论，交给 Codex 修改，也可以按块暂存或回退。
- 自动化按计划在后台 worktree 里运行，结果进入审阅队列。

**协议里我们还没用上的能力**（来自 `codex-app-server-handoff/schema`，CLI 0.171.0-alpha.13.2）：
- **审批决定。** 除了 accept、decline、cancel，还有：
  - `acceptForSession`：同一会话的审批缓存内不再询问。
  - 对象形式的 `acceptWithExecpolicyAmendment`：命令审批请求本身带 `proposedExecpolicyAmendment`，即建议放行的命令前缀。

  `server/room_server/native.py:176` 目前把这些都过滤掉了。
- **向用户提问。** `item/tool/requestUserInput`（带 `questions`、`isBlocking`、`autoResolutionMs`）让模型向用户提问，我们目前直接回空答案。
- **其他方法。** `turn/steer`（回合进行中插话）、`thread/fork`、`review/start`、`thread/compact/start`、`thread/inject_items`、`thread/goal/set`、`account/rateLimits/read`、`command/exec`、`fuzzyFileSearch`。

## JetBrains Air

- **时间线。** 2026-03 公开预览，2026-10 以插件形式进入 JetBrains IDE（EAP）。
- **支持的 agent。** Codex、Claude Agent、Gemini CLI、Junie 各在独立的任务循环里运行；后来又支持 GitHub Copilot、OpenCode、Cline 等 ACP agent。
- **隔离。** 远程 agent 默认隔离，也可以放进 Docker 运行。
- **审阅。** “Review with <agent>”另开一个新会话，按你指定的关注点审 diff，并在具体行上留评论。diff 可以切换统一视图和并排视图，逐块接受、编辑或回退。

**启发**：多厂商之间统一靠 ACP 接入，这条路已经有人走通。我们的 `agy_acp` 可以抽象成通用 ACP 客户端，让任何 ACP agent 都能上桌，包括 dsh 的 `acp` profile。

## Kimi Agent Swarm 与 ByteDance DeerFlow 2.0

- **Kimi Agent Swarm**（规模数字均为厂商自述）：
  - 2026-01-27 随 K2.5 推出，最多 100 个子 agent；K2.6（2026-04-20）提到 300 个子 agent、单任务 4,000 次工具调用；现在由 K3 驱动。
  - 每个子 agent 记自己的笔记，只把关键结论报给 orchestrator，避免撑满 orchestrator 的上下文。
  - 训练时专门惩罚“串行塌缩”（全部交给一个子 agent）和假并行。
- **DeerFlow 2.0**：
  - 重写后的 LangGraph “super agent harness”，由 lead agent 拆分子任务，交给隔离的子 agent。
  - 技能按需加载；沙箱可选本地、Docker 或 K8s；有跨会话的长期记忆。

**启发**：
- 交接时只传结论和原话指针，不传整段记录。
- 一张圆桌应该有一份长期“记忆”，记下约定、决定和术语，由书记员维护、你来批准。

## 借鉴清单

| 借鉴点 | 来源 | 落到 |
| --- | --- | --- |
| 流式只走内存，结束时提交一次 | Harness | B1 · F1、F2 |
| 单写者；事务内入队的副作用队列；发件箱 | dsh-superagent | B2、B12、B13 |
| 审批分级：本会话允许、命令前缀规则、末端只拒不放的守卫 | Codex 协议 · Harness | B9 · F10 |
| 模型向用户提问 | Codex 协议 · dsh 的 attention | B10 · F11 |
| 记下每轮模型实际看到的上下文 | Harness | B15 · F12 |
| 交接只传结论和原话指针；长讨论用纪要压缩 | Kimi · Harness | B15 |
| 共享任务表：依赖、认领、自动解锁 | Agent Teams · dsh Ticket | B21 · F15 |
| 不可变的授权记录（谁、以什么模式授权） | dsh Mandate | B21 |
| 计划先审 | Agent Teams | B22 · F16 |
| 指定成员审阅 diff，行内评论交回作者 | JetBrains Air · Codex app | B23 · F17 |
| 回合进行中插话 | Codex `turn/steer` | B24 · F13 |
| 每个写入者一个 worktree，最后合并 | Codex app · Air · dsh | B26 · F19 |
| 完成门禁：命令失败就打回并反馈 | Agent Teams 钩子 | B27 |
| 圆桌长期记忆 | DeerFlow | B28 · F19 |
| “需要你处理”收件箱，只为这些事打扰人 | dsh-superagent | B29 · F9 |
| 通用 ACP 成员 | Air · Harness `acp` profile | B31 |
| 定时任务；主动建议先 observe 后 auto | Codex 自动化 · dsh | B32 |
| 多成员轨迹视图 | Harness 轨迹视图 | F18 |
| 成员面板：每人一行、键盘操作、空闲折叠 | Agent Teams | F14 |

## 不建议照搬

- **dsh-superagent 的免审批执行。** 它与我们的原生审批原则冲突。我们用分级和规则减少审批次数，不取消审批。
- **大规模并行。** Kimi 一次调度 100–300 个子 agent，但我们的成员是真实计费的原生会话。默认并行不超过 5 个，这与 Claude Code 的建议一致。
- **一上来就全自动的主动行为。** 先做 observe，只记录建议，复核后再开放。
- **Harness 的代码与日志上传。** 只借设计。

## 来源

- dsh-superagent：[GitHub 仓库](https://github.com/deepseek-ai/dsh-superagent-prototype)（README 及 docs/000、001、002、003、007）· [TheNextWeb](https://thenextweb.com/news/deepseek-open-sources-super-agent-a-prototype-autonomous-coding-agent) · [Dataconomy](https://dataconomy.com/2026/11/02/deepseek-releases-open-source-dsh-superagent-coding-agent/) · [TechNode Global](https://technode.global/2026/11/02/deepseek-dsh-superagent-research-prototype/)
- DeepSeek Harness：[官网](https://deepseek.com/harness/en/) · [GitHub](https://github.com/deepseek-ai/deepseek-harness)（README、docs/architecture.md、docs/subsystems/session.md、tools.md）· [Quickstart](https://deepseek-harness.github.io/deepseek-harness/en/guide/quickstart) · [InfoQ](https://infoq.com/news/2026/08/deep-seek-harness)
- Claude Code Agent Teams：[官方文档](https://code.claude.com/docs/en/agent-teams)
- Codex app：[功能文档](https://developers.openai.com/codex/app/features) · [发布文章](https://openai.com/index/introducing-the-codex-app/) · [Windows 版报道](https://www.engadget.com/ai/openai-brings-its-codex-coding-app-to-windows-195345429.html)
- JetBrains Air：[公开预览公告](https://blog.jetbrains.com/air/2026/03/air-launches-as-public-preview-a-new-wave-of-dev-tooling-built-on-26-years-of-experience/) · [IDE 内 EAP](https://blog.jetbrains.com/ai/2026/10/air-in-ides-eap/) · [帮助文档](https://www.jetbrains.com/help/air/quick-start-with-air.html)
- Kimi Agent Swarm：[发布博客](https://www.kimi.com/en/blog/agent-swarm) · [帮助页](https://www.kimi.com/help/agent/agent-swarm)
- DeerFlow 2.0：[README](https://cdn.jsdelivr.net/gh/bytedance/deer-flow@main/README.md) · [VentureBeat](https://venturebeat.com/orchestration/what-is-deerflow-and-what-should-enterprises-know-about-this-new-local-ai)
