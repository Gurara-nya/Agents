# 02 · 调用方式、进程与会话生命周期

> 本文档说明如何正确启动 `agy acp`、建立防死锁 JSON-RPC 2.0 通信、接入 HTTP MCP、处理鉴权、管理会话全生命周期以及避免 Windows 平台常见陷阱。

---

## 1. 进程启动命令与参数

始终使用数组形式启动子进程（`asyncio.create_subprocess_exec` / `child_process.spawn`），**不要经过 shell 拼接字符串**，并将工作目录设为项目绝对路径：

```python
cmd = [
    agy_binary_path,           # C:\Users\LLG-P\AppData\Local\agy\bin\agy.exe
    "acp",
    "--process-per-session",   # 需要为会话传入本机 HTTP MCP 时必选！
    # 可选参数：
    # "--sandbox",
    # "--add-dir", r"D:\other\repo",
    # "--agent", "custom-agent-name",
    # "--log-file", r"C:\logs\acp.log",
    # "--disable-telemetry",
]
```

### 常用参数速查（实测于 `agy.exe v1.5.18`）

| 参数 | 用途 |
| :--- | :--- |
| `--process-per-session` | 每个 ACP 会话运行在独立 worker 进程中；**开启后 `initialize` 才会声明 `mcpCapabilities.http: true`**，强烈建议多成员项目群始终开启 |
| `--sandbox` | 开启操作系统级终端沙箱限制 |
| `--add-dir <path>` | 为工作区追加额外根目录（可重复） |
| `--agent <name>` | 指定自定义 Agent（通过 `agy agents` 查看） |
| `--login` | 交互式终端登录（粘贴授权码后退出） |
| `--log-file <path>` | 指定 ACP 服务端日志输出路径 |
| `--disable-telemetry` | 关闭遥测 |
| `--dangerously-skip-permissions` | 跳过所有权限询问（**日常本地工作台禁止默认开启**） |

---

## 2. 传输协议与防死锁并发模型

### 2.1 帧格式
* 传输层：`stdin` / `stdout` 上的 **UTF-8 NDJSON**（每行一个合法 JSON-RPC 2.0 对象，以 `\n` 结尾；解析时兼容 `\r\n`）。
* 诊断流：`stderr` 仅用于服务端诊断日志。**必须起独立异步协程持续读取并排空 `stderr`**，否则 Windows 匿名管道缓冲区写满会导致子进程永久挂起。

### 2.2 并发分派模型（防死锁铁律）
在 `session/prompt` 尚未返回最终 `result` 之前，服务端不仅会持续发单向通知（`session/update`），还会**反向发送请求**（`session/request_permission`、`elicitation/create`）并阻塞等待客户端回包！

因此必须使用独立的 `stdout` 读协程按以下规则分派每一行：

```text
读取 stdout 一行 JSON -> msg
├── 含 "id" 且不含 "method"  ──► 兑现本地 pending_requests[id] 的 Future
├── 含 "id" 且含 "method"    ──► 服务端反向请求！spawn 异步任务处理（绝不阻塞读循环）
│                                • session/request_permission -> 推送给前端审批弹窗
│                                • elicitation/create         -> 推送给前端表单/URL弹窗
│                                • 其他未知 method            -> 立刻返回 JSON-RPC -32601
└── 不含 "id" 且含 "method"  ──► 服务端单向通知（session/update 等），立刻广播给前端
```

> ⚠️ **实测陷阱 1：`id` 可以是字符串！**
> `agy acp --process-per-session` 反向发来的 `session/request_permission` 实测请求 ID 为 `"jetski-acp-front:2"`（**string 类型，不是 int**）。响应时必须原样回传该 `id`，不要强制转成整数！

---

## 3. 握手与认证流程

### 3.1 `initialize`（必发首条请求）
```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "initialize",
  "params": {
    "protocolVersion": 1,
    "clientCapabilities": {
      "auth": { "terminal": true },
      "elicitation": { "form": {}, "url": {} },
      "plan": {},
      "session": {
        "configOptions": { "boolean": {} },
        "compaction": {},
        "notices": {}
      },
      "subagents": {}
    },
    "clientInfo": {
      "name": "local-agents-workbench",
      "title": "Local Agents Workbench",
      "version": "0.1.0"
    }
  }
}
```
* **故意省略 `fs` 和 `terminal`**：不声明时 `agy acp` 会使用自身完整的内置文件/终端工具链，客户端无需托管本地终端与文件读写 RPC。
* `elicitation` 必须显式写 `{"form": {}, "url": {}}`，仅写 `{}` 在 ACP 中表示“不支持任何模式”。

### 3.2 认证检查与 `-32000` 恢复
* 本机已登录 Antigravity App / CLI 时，`agy acp` 静默复用系统凭据管理器，**不需要调用 `authenticate`**。
* 若后续 `session/new` 或 `session/list` 返回 JSON-RPC 错误码 **`-32000`（Authentication required）**：
  1. 推荐：在前端展示登录引导，提示用户在终端运行 `agy` 或 `agy acp --login` 完成登录，随后点击重连；
  2. 或调用协议内 `authenticate`：
     ```json
     { "jsonrpc": "2.0", "id": 2, "method": "authenticate", "params": { "methodId": "oauth-personal" } }
     ```
     （注意：`type: "terminal"` 的 `terminal-login` 不能传给 `authenticate`，必须按 ACP 规范在独立终端启动 `agy acp --login`。）

---

## 4. 会话全生命周期管理

| 操作 | 方法名 | 关键参数 | 返回与副作用 |
| :--- | :--- | :--- | :--- |
| 新建会话 | `session/new` | `cwd`, `mcpServers`, `additionalDirectories?` | 返回 `sessionId`、`configOptions`、`_meta.antigravity.tier`；随后立即推送 `available_commands_update` 与 `usage_update` |
| 列举会话 | `session/list` | `cwd?`, `cursor?` | 返回 `sessions[]` 与可选 `nextCursor` |
| 加载会话（带回放） | `session/load` | `sessionId`, `cwd`, `mcpServers`, `additionalDirectories?` | **先通过 `session/update` 完整回放历史消息与工具记录**，完成后再返回 `result` |
| 恢复会话（无回放） | `session/resume` | `sessionId`, `cwd`, `mcpServers`, `additionalDirectories?` | 仅恢复上下文并重新挂载 `mcpServers`，**不回放历史消息**（只发 `available_commands_update` 与 `session_info_update`），最适合自带 SQLite 历史的工作台重启恢复！ |
| 关闭活动会话 | `session/close` | `sessionId` | 取消进行中的任务并释放会话资源；幂等，收到 `-32002` 亦视作已关闭 |

---

## 5. 本机实测发现的 3 个极易踩坑的关键行为

### 坑 1：重启后 `session/load` 与 `session/resume` 会把模型重置回默认值！
实测验证（见 [`../examples/05-restart-load-and-resume.json`](../examples/05-restart-load-and-resume.json)）：
* 重启前我们把会话切换为 `gemini-4-carbon` 并完成了一轮对话；
* 关闭进程重启后，无论是 `session/load` 还是 `session/resume`，返回的 `configOptions` 中 `model.currentValue` **均回退为了 CLI 默认值 `gemini-4-neon`**（`thought_level` 和 `mode` 也回到默认值）！
* **强制最佳实践**：
  > 每次调用 `session/new`、`session/load` 或 `session/resume` 成功后，**都必须紧接着调用 `session/set_config_option`**，重新应用你在本地 SQLite 中为该成员绑定的 `model`、`thought_level` 和 `mode`，并校验服务端返回的 `currentValue` 与预期一致后再发 `session/prompt`！（`AgyAcpClient.select_model()` 已内置校验。）

### 坑 2：传入本地 HTTP MCP 服务器时的真实握手顺序
在 `session/new` / `session/load` / `session/resume` 中传入：
```json
"mcpServers": [
  {
    "type": "http",
    "name": "group-bridge",
    "url": "http://127.0.0.1:19876/mcp",
    "headers": [
      { "name": "Authorization", "value": "Bearer <member-scoped-token>" }
    ]
  }
]
```
本机实测（`--process-per-session` 开启时），`agy acp` 会立即向 `url` 连续发起以下 5 个 HTTP `POST` 请求（均携带 `Authorization`、`Content-Type: application/json`、`Accept: application/json, text/event-stream`）：
1. `POST` `method: "server/discover"`（MCP `2026-07-28` 探测请求！**你的本地 HTTP MCP 服务必须妥善响应它，不要返回 500 崩溃**；返回普通 JSON-RPC 空对象或 `-32601` 均可让它平滑继续到第 2 步）
2. `POST` `method: "initialize"`（`protocolVersion: "2025-11-25"`）
3. `POST` `method: "notifications/initialized"`（返回 HTTP `202` 或 `200`）
4. `POST` `method: "tools/list"`（返回 `send_message`、`get_message` 等群工具定义）
5. `POST` `method: "notifications/roots/list_changed"`

### 坑 3：`session/list` 与 `tool_call` 的 Windows 路径格式混杂
* `session/list` 即使传了 `cwd`，仍可能返回跨项目会话；且原生 Antigravity App 创建的会话 `cwd` 形如 `"/c%3A/Users/LLG-P/Documents/Antigravity%20Design"`，而 CLI 会话是 `"c:\\Users\\LLG-P\\Documents\\Antigravity Design"`。
* `tool_call_update` 的 `locations[].path` 也可能出现 `"/C:/Users/..."` 与 `"C:\\Users\\..."` 混用。
* **解决方案**：
  1. 群成员与会话绑定**始终按本地 SQLite 存下的显式 `sessionId`** 调用 `session/resume` / `session/load`，不要靠 `session/list` 猜；
  2. 所有展示或路径比对统一经过 `agy_acp.normalize_workspace_path()` 归一化。

---

## 6. 进程优雅关闭与异常恢复

1. **正常关闭**：先关闭子进程 `stdin` 等待 2~3 秒让 `agy acp` 优雅退出；超时再调用 `terminate()` / `kill()`。
2. **意外崩溃（`stdout` EOF）**：读循环立即 fail 所有 pending futures，标记该成员连接断开；重建子进程后对各成员调用 `session/resume` + 重新 `select_model()` 即可无缝接续。
3. **排错定位**：检查 `client.stderr_lines` 与 `%USERPROFILE%\.gemini\antigravity-cli\log\acp-*.log`。
