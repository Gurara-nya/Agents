# 01 · 能力矩阵、本机环境与合规边界

> 本文档说明本机 Google Antigravity CLI（`agy acp`）实测支持的能力、模型与参数配置、MCP 支持条件以及合规使用红线。

---

## 1. 本机已验证环境

| 项目 | 实测值 |
| :--- | :--- |
| 操作系统 | Windows 64-bit |
| 官方二进制路径 | `C:\Users\LLG-P\AppData\Local\agy\bin\agy.exe`（已写入用户 `PATH`） |
| 二进制签名 | Google LLC 有效签名 |
| 实测版本 | `Antigravity ACP Server 1.5.18`（ACP Protocol `v1`） |
| 鉴权状态 | **已静默共享本机 Antigravity App 登录态**（`Google AI Ultra`，无需 API Key） |
| Python 运行时 | Python `3.12.10`（`C:\Users\LLG-P\AppData\Local\Programs\Python\Python312\python.exe`） |
| CLI 配置目录 | `%USERPROFILE%\.gemini\antigravity-cli\settings.json` |
| ACP 日志目录 | `%USERPROFILE%\.gemini\antigravity-cli\log\acp-*.log` |

> 二进制定位原则：客户端应优先查找 `PATH` 中的 `agy`，未命中时回退到 `%LOCALAPPDATA%\agy\bin\agy.exe`（`agy_acp.find_agy_binary()` 已封装）。

---

## 2. 服务端实测能力矩阵（`initialize`）

> 原始抓包见 [`../examples/01-initialize.json`](../examples/01-initialize.json)。

| 能力字段 | 默认启动 (`agy acp`) | 隔离进程启动 (`agy acp --process-per-session`) | 说明 |
| :--- | :---: | :---: | :--- |
| `protocolVersion` | `1` | `1` | ACP v1 主版本 |
| `loadSession` | `true` | `true` | 支持 `session/load` 历史回放 |
| `sessionCapabilities.list` | ✅ `{}` | ✅ `{}` | 支持 `session/list` 列举历史会话 |
| `sessionCapabilities.load` | ✅ `{}` | ✅ `{}` | 支持带历史回放的会话恢复 |
| `sessionCapabilities.resume` | ✅ `{}` | ✅ `{}` | 支持不回放历史的静默重连 |
| `sessionCapabilities.close` | ✅ `{}` | ✅ `{}` | 支持释放活动会话 |
| `sessionCapabilities.additionalDirectories` | ✅ `{}` | ✅ `{}` | 支持多根目录工作区 |
| `sessionCapabilities.delete` | ❌ 未声明 | ❌ 未声明 | **切勿调用 `session/delete`** |
| `promptCapabilities.image` | `true` | `true` | 支持 Base64 图片输入 |
| `promptCapabilities.embeddedContext` | `true` | `true` | 支持嵌入文件资源（`type: "resource"`） |
| `promptCapabilities.audio` | `false` | `false` | 暂不支持音频块 |
| **`mcpCapabilities.http`** | ❌ **未声明** | ✅ **`true`** | **传入本地 HTTP MCP 服务时必须加 `--process-per-session`！** |
| `auth.logout` | ✅ `{}` | ✅ `{}` | 支持协议内登出 |
| `_meta.antigravity.tier` | `true` | `true` | 会话返回中附带订阅等级信息 |
| `_meta.antigravity.systemPrompt.append` | `true` | `true` | 支持 Antigravity 扩展追加系统提示 |

> **关键实测发现**：如果不加 `--process-per-session`，`initialize` 不会声明 `mcpCapabilities.http`。只要加上 `--process-per-session`，`mcpCapabilities.http` 立即变为 `true`，且实测会携带自定义 `Authorization: Bearer ...` 请求头主动连接你的本地 HTTP MCP 服务（详见 [02 · 调用与生命周期](./02-invocation-and-lifecycle.md)）。

---

## 3. 动态配置项能力（`configOptions`）

每次 `session/new`、`session/load`、`session/resume` 都会返回 `configOptions` 数组（本机实测同时返回 3 组）：

### 3.1 模型选择器（`id: "model"`, `category: "model"`）
* 实测默认选中：`gemini-4-neon`
* 本机实测候选列表（节选，前端必须动态渲染，禁止写死）：
  * `gemini-4-neon`（Gemini 4 Neon）
  * `gemini-4-carbon`（Gemini 4 Carbon）← 对应项目群成员 **Carbon**
  * `gemini-4-argon`（Gemini 4 Argon）
  * `gemini-4-hydrogen`（Gemini 4 Hydrogen）
  * `gemini-pro-orchestrator-neon` / `gemini-pro-orchestrator` / `gemini-pro-orchestrator-argon`
  * `gemini-3.8-flash`（Gemini 3.8 Flash）
* 实测行为：
  * 从 `gemini-4-neon` 切换到 `gemini-4-carbon` 后，服务端会确认 `currentValue: "gemini-4-carbon"`，并且**联动更新** `thought_level` 候选项。

### 3.2 思考强度（`id: "thought_level"`, `category: "thought_level"`）
* 依赖当前模型动态变化（实测）：
  * `gemini-4-neon` 下有 4 档：`low` (Low) / `medium` (Medium) / `high` (High) / `xhigh` (Extra)
  * `gemini-4-carbon` 下有 3 档：`low` (Low) / `medium` (Medium) / `high` (High)

### 3.3 执行与权限模式（`id: "mode"`, `category: "mode"`）
| `value` | 名称 | 行为 |
| :--- | :--- | :--- |
| `default` | Default | 按权限规则在文件写入、命令执行前触发 `session/request_permission` |
| `accept-edits` | Accept edits | 工作区内文件编辑免确认，终端命令等仍按规则询问 |
| `auto` | Auto | 自动放行安全/可逆操作，危险或不可逆操作前询问 |
| `plan` | Plan | 先规划再执行 |

---

## 4. 自动继承的生态能力

通过 `agy acp` 启动后，会话自动具备：
1. **原生内置工具**：`read_file`、文件编辑（输出标准 `diff` 块）、搜索、`run_command`（终端执行）、网页检索、Subagents 委托等；**前端无需自行实现 `fs/*` 或 `terminal/*`**。
2. **斜杠命令与本地 Skills**：会话建立后服务端通过 `available_commands_update` 自动下发全部内置命令与已安装插件 Skills（本机实测 17 项：`/goal`、`/compact`、`/schedule`、`/browser`、`/plan`、`/grill-me`、`/teamwork`、`/learn`、`/boost`、`/swarm` 等）。
3. **跨客户端会话互通**：与本机 Antigravity App / Antigravity CLI 共享同一份本地会话存储。
4. **上下文计量**：实测返回 1M 上下文窗口（`size: 1048576`），并在流式过程中推送 `usage_update`，轮次结束返回详细 Token 统计。

---

## 5. 合规与零风控红线

1. **必须调用官方原版未修改的 `agy.exe acp`**，不得抓包、提取、代理本地 OAuth Token。
2. **`clientInfo` 必须如实填写你自己的客户端名称**（例如 `local-agents-workbench`），不得冒充 `zed`、`jetbrains`、`xcode`、`android-studio` 等合作编辑器标识。
3. **仅限本机单人正常交互工作台使用**，不得包装为多人共享代理池、多账号轮换或无人值守刷量服务；消费套餐下不得把无头命令 `agy -p` 封装为第三方应用外壳。
4. **模型可用性容错**：官方 ACP 文档注明第三方模型仅面向部分合作编辑器开放，自定义客户端应以 `configOptions` 实时返回为准；若切换或调用某个模型失败，在 UI 成员卡中清晰展示服务端返回的错误原因，切勿静默降级到错误模型。
