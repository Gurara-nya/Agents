# Claude 接入方案（草案）

2026-11-29（当天修订：增加“本机登录模式”，见 2.2）· 让 Claude 成为圆桌的第三个官方运行时，与 Codex（`codex app-server`）、Antigravity（`agy acp`）并列。本文只是方案，代码未改动。文中的政策与接口依据 Anthropic 官方文档（见文末“依据”，查阅于 2026-11-29），实施时以届时的官方页面为准。

## 结论

**能接，而且有官方为这种场景准备的方式。**

- **主方案：宿主托管的 Claude 席位。** 用 Claude Agent SDK（Python）实现。它是官方的“把 Claude Code 当作库来用”的产品，自带工具、权限、会话、钩子和 MCP，运行在本机进程里。这和宿主现在驱动 Codex、Agy 的方式一一对应：宿主调度、审批卡、过程轨迹、重启恢复都能对齐。
- **鉴权有两种模式（见 2.2）：**
  - **本机登录模式（自己用）：** 宿主调用你本人已登录的官方 Claude Code，和现在调用本机 Codex CLI 是同一个性质。宿主不接触任何凭据，用量记在你自己的订阅上，受订阅额度限制。官方本身支持以编程方式运行 Claude Code（`claude -p`、Agent SDK），订阅额度也是按 Claude Code 与 Agent SDK 的普通个人使用来设计的。
  - **API 模式（分发给别人时的默认）：** 每个用户用自己的 Console API key，或 Amazon Bedrock、Google Cloud、Microsoft Foundry 的凭据。官方规定，第三方开发者未经事先批准，不得在自己的产品里提供 claude.ai 登录或订阅额度。
- **订阅用户也可以走 API 模式。** Max、Ultra、Team 订阅附带每月 API 额度，可以关联到一个 Console 组织，再用那里的 API key 接入。
- **补充方案：外部成员。** 把圆桌的 MCP 接进用户自己的 Claude Code，作为“外部成员”上桌。订阅照常可用，宿主不经手任何凭据，但宿主不能主动唤醒它，也看不到它的工作过程。
- **不做：**
  - 在宿主里提供 claude.ai 登录，或读取、复制、保存、转发 Claude Code 的登录凭据和令牌；
  - 把一个人的订阅给别人用，或替别人付费、转售用量；
  - 使用社区的订阅桥接适配器；
  - 修改或重新打包 Claude Code 二进制。

## 1. 可选的官方接入方式

| 方式 | 适合 | 结论 |
| --- | --- | --- |
| **Claude Agent SDK（Python）** | 在自己的应用里嵌入 Claude Code 的代理循环；进程由自己运维 | **推荐。** 宿主本身就是 Python asyncio，`ClaudeSDKClient` 提供会话、流式消息、`can_use_tool` 审批回调、钩子、HTTP MCP、中断和用量 |
| Claude Code CLI 无界面模式（`claude -p --output-format stream-json`） | 非 Python/TypeScript 语言调用同一循环 | 能力相同。Agent SDK 就是它的官方封装，自己解析协议没有额外收益 |
| Claude API（Messages API） | 单次调用、宿主自己控制循环 | 用于书记员、行内补全这类不需要工具的角色（见第 5 节）。普通席位如果用它，要自己实现读写文件和执行命令，不划算 |
| Managed Agents | Anthropic 托管代理循环；沙箱在云端，或自托管 | 不选。云沙箱看不到本机仓库。自托管沙箱虽然可行，但仍是 beta，会话时长另行计费，会话历史保存在 Anthropic 一侧，不符合宿主本地优先的设计 |
| ACP 适配器 | 让 Claude 以 ACP 代理身份接入现有“通用 ACP”运行时 | 不作为正式接入。查阅时没有找到 Anthropic 原生的 ACP 支持，现有的是 Zed 维护、基于 Agent SDK 的 `claude-agent-acp`。另有社区桥接项目让订阅账号接入 ACP 客户端，与下文第 2 节的凭据规则冲突，明确不用 |

## 2. 合规与鉴权

### 2.1 官方规则（转述）

- **登录方式：** 订阅账号的 OAuth 登录只用于 Claude Code 和 Anthropic 自己的应用。开发者构建的产品或服务（包括基于 Agent SDK 的）应使用 Console API key 或受支持的云厂商凭据。
- **以编程方式运行是官方功能：** Claude Code 支持非交互模式（`claude -p`）和 Agent SDK，官方还提供 `claude setup-token`，供脚本和 CI 用订阅身份运行。合规页同时写明：在产品里运行未修改的 Claude Code 时，最终用户可以用自己的订阅登录这个二进制。
- **不得做的事：**
  - 提供 claude.ai 登录，或替用户把请求路由到 Free/Pro/Max/Ultra 订阅凭据上；
  - 收集、存储或中转 claude.ai 凭据或会话令牌；登录必须在 Anthropic 自己的流程里完成。
- **费用归属：** 不得替最终用户付费、转售或中转 Claude 用量。每个最终用户使用自己的 API key 或云厂商凭据，费用直接记在用户自己名下。
- **条款：** 在产品里运行 Claude Code 要遵守 Anthropic 商业条款，二进制必须按官方发布的原样安装运行，不得修改，也不得移除其内置的登录方式。Agent SDK 的使用同样受商业条款约束。
- **品牌：**
  - 可以用“Claude Agent”（下拉菜单首选）；在已经标为“Agents”的菜单里，也可以只写“Claude”；或者写“<自有名称> Powered by Claude”。
  - 不能把“Claude Code”“Claude Code Agent”当作产品或功能名，也不要模仿 Claude Code 的视觉元素。产品要保持自己的品牌。
  - 可以用纯文字如实说明运行的是 Claude Code。
- **使用政策：** 遵守 Anthropic Usage Policy。Pro/Max/Ultra 订阅的额度按普通的个人使用设计。

### 2.2 两种鉴权模式

| | 本机登录模式 | API 模式 |
| --- | --- | --- |
| 适用 | 你自己在本机使用，和现在用本机 Codex CLI 的方式相同 | 把 MSI 分发给其他人时的默认 |
| 谁来登录 | 你本人在自己的终端运行 `claude`，按 Anthropic 的流程登录 | 用户在主机管理里填写自己的 API key，或选择云厂商渠道 |
| 宿主是否接触凭据 | 不接触：不读、不复制、不保存、不转发，也不替你发起登录 | 只保管用户填写的 API key（DPAPI 加密）；云凭据不保管 |
| 计费 | 你自己的订阅额度 | 用户自己的 API 账户或云账户 |
| 配置目录 | 你默认的 `%USERPROFILE%\.claude`；席位会话会出现在你自己的 Claude Code 历史里，就像 Codex 线程会出现在它的原生历史中 | 宿主私有目录，与个人配置完全隔离 |
| 用量限制 | 订阅额度，按普通的个人使用设计 | API 速率限制和消费上限 |

**本机登录模式的规则：**

1. **用官方原版。** 用官方安装器或 winget 安装的 Claude Code，不修改、不打包，也不借用桌面版应用内部自带的那一份。
2. **登录交给 Claude Code 自己。**
   - 不设置 `CLAUDE_CONFIG_DIR`，不注入 `ANTHROPIC_API_KEY`，不改动任何与登录相关的环境变量。
   - 不用 `--bare`：bare 模式不读订阅登录。
   - 仍然设置 `setting_sources=[]` 和 `strict_mcp_config`，不加载你个人的 settings、hooks 和插件。登录凭据不属于 settings，预计不受影响，原型阶段确认。
3. **开席前检查登录状态。** 运行 `claude auth status`，在主机管理里显示是否已登录、登录何时到期。没登录时只提示“请在终端运行 claude 完成登录”，宿主不代为登录。
4. **控制用量。** 订阅额度按普通的个人使用设计，多席位并行和定时自动运行会很快用完，Anthropic 也保留执行限制的权利。因此：
   - 宿主默认限制同时运行的 Claude 席位数，建议 1–2 个；
   - 这个模式的席位默认不参与定时自动化；
   - 额度用尽时显示恢复时间，不自动重试。
5. **只给本机使用。** 对外分发时默认切到 API 模式。如果想让其他人在各自电脑上用各自的订阅，两条官方规定之间有灰色地带，要先向 Anthropic 确认：
   - 合规页允许最终用户用自己的订阅，登录产品里运行的未修改的 Claude Code；
   - Agent SDK 页规定第三方开发者不得为其产品提供 claude.ai 登录或订阅额度。
6. **注意会话占用。** 宿主正在使用的会话，不要同时在你自己的 Claude Code 里打开，沿用现有“移交前核对占用”的做法。

### 2.3 API 模式的做法

**凭据。** 只接受三类，都由用户本人提供，费用记在用户自己的账户：

| 来源 | 宿主保存什么 | 注入给 Claude 子进程 |
| --- | --- | --- |
| Console API key（默认） | 用现有 DPAPI `HostKeys`（`autocomplete_keys.py`）加密保存，只有当前 Windows 用户能解开 | `ANTHROPIC_API_KEY` |
| 云厂商：Bedrock、Claude Platform on AWS、Google Cloud、Foundry | 不保存云密钥，只记录用户选择的渠道 | `CLAUDE_CODE_USE_BEDROCK=1` 等开关；凭据由该 Windows 用户的云 CLI 自己提供 |
| Console 组织登录（可选，后续） | 不读取凭据文件，只记录 profile 名 | `ANTHROPIC_PROFILE`，指向用户用 `ant auth login` 建好的 profile；这仍是 API 计费 |

**与个人登录隔离。** Windows 上 Claude Code 的订阅登录保存在配置目录下的 `.credentials.json`，非交互模式下有 `ANTHROPIC_API_KEY` 就一定优先用它。据此：

1. 子进程使用宿主私有的 `CLAUDE_CONFIG_DIR`（例如 `%LOCALAPPDATA%\AgentsHost\claude`），用户本机的订阅登录、个人设置和会话历史都不会被读到。
2. 启动前从子进程环境里删掉 `CLAUDE_CODE_OAUTH_TOKEN`（订阅长期令牌）、`ANTHROPIC_AUTH_TOKEN`、`ANTHROPIC_PROFILE`、联邦身份变量和 `ANTHROPIC_BASE_URL`，再注入宿主管理的凭据。
3. 没有配置凭据时，席位直接报“未配置 Anthropic 凭据”，不启动进程，不给二进制回落到其他登录方式的机会。
4. 每次开席读取 `system/init` 消息，核对实际模型和凭据来源（字段名在原型阶段确认），不一致就拒绝开席。

**给订阅用户的指引。** 在凭据设置处说明：Max（每月 $100）、Ultra（$200）、Team（每席位 $20 或 $100，全队共享，最多 $500）可以在 claude.ai「设置 → 账单」里，把每月 API 额度关联到一个 Console 组织，然后在 Console 创建 API key 填进来。注意：
- 这份额度可用于 Claude API 和 Agent SDK，不能用于 Claude Code 本身；
- 每个账单周期清零，不累积；
- 一个订阅只能关联一个组织，关联后自己改不了。

**费用。**
- 建议在 Console 里给工作台单独建一个 workspace 并设消费上限。
- 每轮和每个 Run 用 `max_budget_usd` 兜底。
- 界面上的费用是 SDK 的客户端估算，以 Console 账单为准。

### 2.4 两种模式共同的规则

**启用流程。** 沿用通用 ACP 运行时的做法：Claude 运行时默认关闭。用户在主机管理里选好鉴权模式，并勾选“已核对 Anthropic 商业条款与使用政策”之后才能启用；没勾选时返回现有的 `terms_required` 错误。

**明确不做：**
- 不在宿主里提供 claude.ai 登录按钮，也不替用户发起登录；
- 不读取、复制、保存或转发 `.credentials.json` 和任何登录令牌，包括 `claude setup-token` 生成的令牌；
- 不把一个人的订阅给别人用，不替别人付费或转售用量。

**数据。**
- 席位入桌时提示：本桌的公开消息、被引用的原文和附件会发送给 Anthropic。这沿用“建群时能看到哪些厂商接收群消息和附件”的原则。
- 部分模型（例如 Fable 5.2）不支持零数据保留。

**品牌。**
- 运行时名称显示为“Claude Agent”，厂商标“Anthropic”。
- 成员照旧用自定义名字，可以加“Powered by Claude”标记。
- 诊断页可以如实写“运行 Claude Code 2.x”，但界面上不把“Claude Code”用作功能名。

## 3. 主方案：宿主托管的 Claude 席位

```text
AgentsHost
  ├─ Codex app-server ─── Codex 席位
  ├─ agy acp ─────────── Agy 席位
  └─ Claude Agent SDK ── 每个席位一个 ClaudeSDKClient ── 用户安装的 claude.exe
         ├─ cwd：本桌工作目录，或指挥任务的隔离 worktree
         ├─ MCP：roundtable（HTTP，带席位 Bearer）
         ├─ can_use_tool ──▶ ApprovalBroker.approve（原生审批卡）
         └─ PreToolUse 钩子 ──▶ approval_rules.inspect_request（宿主守卫，钩子出错即拒绝）
```

新增厂商标识 `anthropic`，能力标志 `runtimes.anthropic`。客户端按这个标志显示入口，旧客户端不受影响。

### 3.1 适配器

在 `server/room_server/` 新增 `claude_runtime.py`，实现与 `native.py` 里 `Codex`、`Agy` 相同的接口，再由 `adapter()` 分发：

| 宿主接口 | 现在的语义 | Claude 的实现 |
| --- | --- | --- |
| `start()` | 启动进程并放进 Job Object | 组装 `ClaudeAgentOptions` 后 `connect()`。SDK 没有公开子进程 PID，计划通过 `ClaudeSDKClient` 的 `transport` 参数接入自定义传输层，拿到 PID 后放进 `OwnedJob`（原型第一项验证） |
| `setup(sid, model, writable)` | 新建或恢复会话，核对模型与权限 | 新会话：宿主先生成 UUID 作为 `session_id` 并落库，再开第一轮。恢复：`resume=sid`。读取 init 消息核对模型、`mcp_servers` 状态和 `mcp_server_errors`，用 `capabilities` 做功能探测；不符就失败。最后写入 `self.applied` |
| `run(text, update, approve)` | 一轮对话：推送过程、发起审批 | `client.query(text)` 之后读 `receive_response()`，映射规则见 3.5。`ResultMessage` 提供 `usage`、`model_usage`、`total_cost_usd`、`subtype` 和 `terminal_reason` |
| `cancel()` | 取消当前回合 | `client.interrupt()`，再把这一轮剩余的消息读完 |
| `history(sid)` | 回放原生历史 | `get_session_messages()` |
| `native_directory(sid)` | 查询会话工作目录 | `get_session_info()` |
| `close()` | 关闭 | `disconnect()`（SDK 先结束输入，等待中的审批随之取消），最后关闭 Job |

`executable()` 增加 `AGENTS_CLAUDE_EXE` 覆盖，其次在 PATH 里找 `claude.exe`。`fleet.py` 按现有方式管理“每席一个进程、空闲回收”。

**关键选项：**

| 选项 | 取值 | 原因 |
| --- | --- | --- |
| `cwd` | 本桌目录或 worktree | 与现有席位一致 |
| `cli_path` | 用户安装的 `claude.exe` | 见 6.1 |
| `env` | API 模式：私有 `CLAUDE_CONFIG_DIR` 和宿主凭据，订阅类变量已剔除。本机登录模式：不改动与登录相关的环境 | 见第 2 节 |
| `setting_sources` | `[]` | 不加载用户和仓库的 settings、hooks、插件和 CLAUDE.md。官方文档提醒，不加限制的非交互会话会执行仓库 `.claude/settings.json` 里的 hooks，不可信仓库能借此执行命令 |
| `strict_mcp_config` | `True` | 只连接宿主提供的 MCP，忽略仓库里的 `.mcp.json` |
| `mcp_servers` | `{"roundtable": {"type": "http", "url": "<宿主>/mcp", "headers": {"Authorization": "Bearer <席位令牌>"}}}` | 与 Codex、Agy 共用同一个圆桌 MCP 和席位身份 |
| `allowed_tools` | `["mcp__roundtable__*"]` | 圆桌工具免审，其余调用走权限流程 |
| `system_prompt` | `{"type": "preset", "preset": "claude_code", "append": <角色说明与每轮指令>}` | 保留 Claude Code 自带的工具使用说明 |
| `hooks` | `PreToolUse` 接宿主守卫，并设 `on_failure="block"`；`PostToolUse` 记录过程和文件证据 | 被允许规则或 `acceptEdits` 放行的调用不会进入 `can_use_tool`，所以守卫和审计必须放在钩子里 |
| `can_use_tool` | 转给 `ApprovalBroker.approve` | 生成原生审批卡 |
| `model`、`effort` | 见 3.3 | — |
| `thinking` | `{"type": "adaptive", "display": "summarized"}` | 过程卡里能看到思考摘要，成员页可以关掉 |
| `include_partial_messages` | `True` | 正文流式输出 |
| `max_budget_usd`、`max_turns` | 按席位或 Run 的预算 | 成本兜底 |

不用 bare 模式（`--bare`）。它不读订阅登录，本机登录模式根本用不了；它也不执行 Agent SDK 的钩子回调，而且仍会读取设置文件里的权限规则。设置的隔离靠 `setting_sources=[]` 和 `strict_mcp_config`；API 模式下凭据的隔离靠私有配置目录和环境清理。

### 3.2 权限档位

成员页的五个档位（`agent_settings.py` 的 `PRESETS`）这样映射。后三项优先由宿主判断，这样每次放行都留下宿主记录：

| 档位 | Claude 设置 | 说明 |
| --- | --- | --- |
| 只读 | `permission_mode="dontAsk"`，`disallowed_tools=["Edit", "Write", "NotebookEdit"]` | 工作目录内读文件、Claude Code 认定的只读命令照常运行；其余需要审批的调用直接拒绝 |
| 可改项目，先问我（默认） | `permission_mode="default"` | 改文件、执行命令都经 `can_use_tool` 生成审批卡 |
| 常用命令自动放行 | `default` 加宿主规则 | 放行规则仍由 `ApprovalRules.decide` 在审批回调里判断，不转写成 Claude 的 allow 规则 |
| 放手做 | `acceptEdits` 加宿主规则 | 工作目录内改文件不再询问；命令仍按规则放行或走审批。官方的 `auto` 模式（由分类器审查命令）可以作为后续选项，先确认所选模型和渠道是否支持 |
| 完全访问 | 首版不开放：`permissionPresets` 里 `available=false` | 原生 Windows 不支持 Claude Code 的系统级沙箱，`bypassPermissions` 等于完全放开。等有 WSL 2 方案或更强的宿主隔离再议 |
| 计划先审 | `permission_mode="plan"`，同时关闭计划阶段的 auto 模式审查（`useAutoModeDuringPlan: false`） | 计划阶段的命令全部回到宿主审批 |
| 指挥运行中的只读任务 | 与“只读”相同 | 只收紧，不放宽 |

成员页的 `permission.summary` 和 `restrictions` 按上表生成，例如“Claude 实际设置：default · 审批人：你”。

### 3.3 模型与思考强度

- **模型目录：** 用用户的凭据调用 Models API 获取可用模型及其能力字段，不在代码里写死。
- **建议默认值：**
  - Claude Opus 5.5（`claude-opus-5-5`）做主力；
  - Claude Sonnet 5.5（`claude-sonnet-5-5`）兼顾速度和成本；
  - Claude Haiku 5.5（`claude-haiku-5-5`）适合书记员和补全；
  - Claude Fable 5.2（`claude-fable-5-2`）能力最强，价格也最高。
  - 价格以官方定价页为准。
- **思考强度：** `effort` 取 low、medium、high、xhigh、max。Opus 5.5 的默认值是 medium，宿主要显式传入用户选择的强度；指挥任务建议用 high。
- **验证：** 以 `AssistantMessage.model` 和 `ResultMessage.model_usage` 为准，第一轮完成后才标“已验证”，与首版设计的原则一致。
- **换模：** 用 `set_model()`，下一轮生效。

### 3.4 会话与恢复

- **存放位置：** 会话文件在配置目录的 `projects\<编码后的 cwd>\<id>.jsonl`。API 模式下在宿主私有目录；本机登录模式下在你自己的 `%USERPROFILE%\.claude`，所以你在 Claude Code 里也能看到这些会话。宿主重启后用 `resume` 恢复同一个 ID，只限同一台机器。
- **先绑定再开轮：** 会话 ID 由宿主预先生成并落库，与 Codex、Agy 的做法一致。
- **结果不明的回合：** 宿主重启时这类回合标为“待核对”，不自动重跑。因此不设置 `CLAUDE_CODE_RESUME_INTERRUPTED_TURN`。
- **分叉（B25）：** `resume` 加 `fork_session=True`。
- **插话（B24）：** 原型阶段验证回合进行中追加消息的行为；不支持的话，先用“中断后发新消息”。
- **接管外部会话：** 首版不做。本机登录模式下，你自己在 Claude Code 里开的会话也在 `~/.claude` 里，以后可以像 Codex 那样做“移交上桌”，读取前要你明确确认。

### 3.5 过程轨迹与文件证据

| SDK 消息 | 过程卡上显示 |
| --- | --- |
| `TextBlock` 和流式增量 | 正文 |
| `ThinkingBlock` | 思考摘要 |
| `ToolUseBlock` | 步骤开始：命令、编辑或写入的路径、MCP 工具名 |
| 工具结果（`UserMessage`） | 步骤结束：退出码、输出尾部 |
| `system/api_retry` | “正在重试”及原因 |
| `permission_denied` | 被拒绝的调用 |
| `ResultMessage` | 本轮用量与估算费用 |

文件证据沿用现有做法：Edit/Write 的输入，加上相对工作区基线的 git diff。

### 3.6 Windows 注意事项

- **安装：** 用官方安装器（PowerShell 运行 `irm https://claude.ai/install.ps1 | iex`）或 `winget install Anthropic.ClaudeCode`。
- **Shell：** 装了 Git for Windows 时，Bash 工具用 Git Bash，同时也有 PowerShell 工具；没装时只有 PowerShell 工具。环境诊断要显示当前是哪种。
- **没有系统沙箱：** 原生 Windows 不支持 Claude Code 的系统级沙箱（WSL 2 支持）。“只读”等限制靠权限规则、宿主守卫和 Job Object 实现，成员页要如实说明。
- **ARM64：** ARM64 Windows 上 Python SDK 不带二进制，必须使用本机安装的 Claude Code。

## 4. 补充方案：你自己的 Claude Code 作为外部成员

用户在自己的 Claude Code 里添加圆桌的 MCP 服务（HTTP，带该成员的 Bearer 令牌），然后在会话里让 Claude 读取发给它的消息并在圆桌发言。

| 方面 | 情况 |
| --- | --- |
| 鉴权 | 用户本人正常使用 Claude Code，订阅照常可用；宿主不接触任何 Anthropic 凭据 |
| 调度 | 宿主不能主动唤醒它。发给它的消息先排队，等用户在 Claude Code 里让它去读 |
| 审批 | 由 Claude Code 自己的权限提示处理，不进工作台的审批卡 |
| 过程 | 工作台只看到它在圆桌发布的内容，看不到它的工具过程 |
| 宿主要补的 | 新增“外部成员”类型（没有原生运行时）；在成员页签发和吊销它的 MCP 令牌，并给出添加命令（以官方 MCP 文档为准）；增加一个“收件箱”MCP 工具，用来列出发给自己的未读消息（现有 `get_message` 只能按 ID 取） |

适合偶尔请 Claude 参与讨论或复核。需要被调度、要走审批卡的工作，用主方案。

## 5. 其他角色

| 角色 | 方式 | 阶段 |
| --- | --- | --- |
| 普通席位 | Agent SDK（第 3 节） | P0–P1 |
| 书记员 | 官方 `anthropic` Python SDK 的 Messages API 加结构化输出，用 Haiku 5.5 或 Sonnet 5.5，不需要工具 | P2 |
| 指挥者（双档之一） | Agent SDK，用 `output_format` 按 `orchestrator/plan.schema.json` 输出安排；指挥工具走现有 MCP | P3 |
| 行内补全 | Messages API 加 Haiku 5.5，作为新的补全提供方；直接用官方 SDK，不走 OpenAI 兼容层 | P3，可选 |

## 6. 打包与依赖

### 6.1 Claude Code 二进制

- **推荐：MSI 不打包 Claude Code。**
  - 用户用官方安装器或 winget 安装，获得官方签名并自动更新；宿主用 `cli_path` 指向它。本机登录模式用的就是你自己安装并登录的这一份。
  - 主机管理显示路径和版本，并设一个测试过的最低版本。
  - 这与 Codex、Agy 使用用户本机官方安装的做法一致，二进制按官方发布原样运行，安全更新也不受我们的发版节奏影响。
- **备选：使用 Python SDK 平台安装包自带的二进制。**
  - 好处：版本与 SDK 锁定，用户免安装。
  - 代价：这属于在产品里预装 Claude Code，须遵守商业条款中不修改、不限制登录方式等条件；MSI 会变大，二进制更新也要跟着我们发版。
- **版本兼容：** 用户本机的 Claude Code 自动更新后，可能比 SDK 新。用 init 消息里的 `capabilities` 做功能探测，不比较版本字符串；CI 固定 SDK 版本，并跑一组协议替身测试。

### 6.2 依赖

- `server/pyproject.toml` 增加 `claude-agent-sdk`，固定小版本。如果采用推荐方案，PyInstaller 收集时排除 SDK 自带的二进制。
- 需要真实模型的验收脚本使用用户自己的 API key，运行前要告诉用户会产生费用。

## 7. 实施阶段与验收

| 阶段 | 内容 | 验收 |
| --- | --- | --- |
| P0 原型 | `anthropic` 厂商与启用流程；**本机登录模式**，先在你自己的电脑上验证，不需要 API key；适配器的启动、开席、对话、取消和关闭；“只读”和“先问我”两档；圆桌 MCP；审批卡 | 对照首版设计的四项验收：①席位确实连上指定模型；②一个随机编号依次经过 Codex、Claude、Agy，作者、收件人和引用链都正确；③宿主重启后恢复同一会话，结果不明的回合显示“待核对”；④在临时 Git 仓库里，Claude 改一个文件，另一位成员审阅，处理一次原生审批，然后停止后续交接 |
| P1 完整席位 | API 模式（凭据保存与环境隔离）；档位映射（完全访问除外）、计划先审、worktree、分叉、过程轨迹与文件证据、用量与费用、成员页字段（`permissionPresets`、`summary`、`restrictions`）、OpenAPI 与交接文档、客户端与演示模式 | 单测覆盖：档位映射；订阅类变量被剔除；没有凭据时拒绝开席；钩子出错时拒绝调用。`export_api.py --check` 通过 |
| P2 书记员与指挥任务 | Claude 书记员；指挥者给 Claude 成员派单 | 一次真实 Run：三家厂商的成员协作，按 `checkIds` 授权的检查通过 |
| P3 可选 | Claude 做指挥者、补全提供方、auto 模式、外部成员（第 4 节）、接管外部会话 | 各项都有单测和真机记录 |

## 8. 风险与待确认

1. **授权边界。** 本机登录模式只用于你自己的电脑，属于本人对 Claude Code 的普通使用；对外分发时默认切到 API 模式。如果想让其他用户在各自电脑上用各自的订阅，先向 Anthropic 确认（合规页提供了咨询入口）。
2. **商业条款。** 对外分发 MSI 之前，确认本产品使用 Agent SDK、运行 Claude Code 的条款义务；分发范围较大时，直接向 Anthropic 确认。
3. **原生 Windows 没有沙箱。** “只读”档依赖权限层的判断，脚本类命令的风险靠“非只读命令一律要审批或直接拒绝”来兜底。
4. **进程归属。** SDK 没有公开子进程 PID，需要验证自定义 transport 的方案。做不到的话，改为用 Job Object 约束整个宿主子进程树。
5. **版本漂移。** 用户本机的 Claude Code 会自动更新，用 `capabilities` 探测并设最低版本。
6. **费用与额度。** API 模式按 API 计费，建议单独建 workspace 并设消费上限。本机登录模式和你平时使用 Claude Code 共用同一份订阅额度，多席位并行会很快用完。
7. **数据外发。** 圆桌内容会发送给 Anthropic，且跨厂商转发；成员入桌时要提示。

## 依据

Anthropic 官方文档，查阅于 2026-11-29：

- Agent SDK：[概览](https://code.claude.com/docs/en/agent-sdk/overview)（含鉴权说明与品牌规范）· [快速上手](https://code.claude.com/docs/en/agent-sdk/quickstart) · [Python 参考](https://code.claude.com/docs/en/agent-sdk/python) · [权限](https://code.claude.com/docs/en/agent-sdk/permissions) · [会话](https://code.claude.com/docs/en/agent-sdk/sessions) · [钩子](https://code.claude.com/docs/en/agent-sdk/hooks)
- Claude Code：[鉴权与优先级](https://code.claude.com/docs/en/authentication) · [法律与合规](https://code.claude.com/docs/en/legal-and-compliance) · [无界面模式与 bare 模式](https://code.claude.com/docs/en/headless) · [安装与 Windows 说明](https://code.claude.com/docs/en/setup)
- Claude Platform：[订阅附带的 API 额度](https://platform.claude.com/docs/en/about-claude/api-credits-for-subscribers)
- 条款：[商业条款](https://www.anthropic.com/legal/commercial-terms) · [使用政策](https://www.anthropic.com/legal/aup)
