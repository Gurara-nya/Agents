# 03 · 对话流程与全量返回格式参考

> 本文档完整记录 `session/prompt` 输入格式、流式返回 `session/update` 的全部变体、反向请求（权限审批与表单提问）、轮次结束返回体与错误码，并全部对照本机 `agy.exe v1.5.18` 真实抓包数据。

---

## 1. 发起一轮对话（`session/prompt`）

### 1.1 请求格式
```json
{
  "jsonrpc": "2.0",
  "id": 5,
  "method": "session/prompt",
  "params": {
    "sessionId": "e74909e6-6c41-4602-8f65-84645f3247e0",
    "prompt": [
      { "type": "text", "text": "请检查重试机制在回执丢失时是否会重复写入。" }
    ]
  }
}
```

### 1.2 支持的 `ContentBlock` 类型（已按本机 `promptCapabilities` 核对）

| `type` | 本机支持 | 结构示例 | 典型用途 |
| :--- | :---: | :--- | :--- |
| `text` | ✅ | `{"type":"text","text":"..."}` | 普通文字、斜杠命令（如 `"/plan ..."`） |
| `image` | ✅ | `{"type":"image","mimeType":"image/png","data":"<base64>"}` | 截图、架构图粘贴 |
| `resource` | ✅ | `{"type":"resource","resource":{"uri":"file:///C:/.../a.py","mimeType":"text/x-python","text":"..."}}` | @引用文件、传入带上下文的引用内容 |
| `resource_link` | ✅ | `{"type":"resource_link","uri":"file:///C:/.../doc.md","name":"doc.md","mimeType":"text/markdown"}` | 轻量文件链接引用 |
| `audio` | ❌ | `promptCapabilities.audio == false` | 本机版本暂勿发送 |

### 1.3 轮次结束响应（本机真实抓包）
一轮推理与所有工具调用完成后，服务端回复 `session/prompt` 的 JSON-RPC Result：
```json
{
  "jsonrpc": "2.0",
  "id": 5,
  "result": {
    "stopReason": "end_turn",
    "usage": {
      "inputTokens": 14459,
      "outputTokens": 782,
      "cachedReadTokens": 9841,
      "cachedWriteTokens": 0,
      "thoughtTokens": 601,
      "totalTokens": 25082
    }
  }
}
```
* **`stopReason` 枚举值**：
  * `end_turn`：正常回答结束
  * `cancelled`：被客户端通过 `session/cancel` 取消
  * `max_tokens`：达到单轮最大 Token 限制
  * `max_turn_requests`：达到单轮最大模型调用次数
  * `refusal`：模型/安全策略拒绝继续
* **`usage`**：本机 `agy acp v1.5.18` 会直接随 `session/prompt` 返回本轮详细 Token 统计（含 `cachedReadTokens` 与 `thoughtTokens`），非常适合落库记录成本与活跃度。

### 1.4 取消与中途纠偏
* **取消正在执行的轮次**（单向通知，无 `id`）：
  ```json
  { "jsonrpc": "2.0", "method": "session/cancel", "params": { "sessionId": "<sid>" } }
  ```
  > 发送 `session/cancel` 时，客户端**必须同时对所有尚未回复的 `session/request_permission` 回传 `{"outcome":{"outcome":"cancelled"}}`**，否则服务端会持续等待审批。（`AgyAcpClient.cancel_turn()` 已自动处理。）
* **中途纠偏（Steering）**：上一轮 `session/prompt` 运行中再次向同一 `sessionId` 发 `session/prompt` 会引导当前轮次；若你的工作台设计为“每成员同时只跑一轮、忙时来信排队”（如 `DESIGN.md`），则在调度层串行排队即可，不需要并发发两个 `session/prompt`。

---

## 2. 实测一轮完整对话的事件时间线

以下是本机 `gemini-4-carbon` 执行“读 `sample.txt` + 运行 `echo ACP_CMD_OK`”的**真实事件顺序**（完整原始流见 [`../examples/03-prompt-turn-stream.ndjson`](../examples/03-prompt-turn-stream.ndjson)）：

1. `session/update` (`config_option_update`) — 确认当前生效的 `model` / `thought_level` / `mode`
2. `session/update` (`session_info_update`) — 服务端自动生成会话标题（`"title": "Reading File And Shell Command"`）
3. `session/update` (`agent_thought_chunk`) — 第一段思考推理流
4. `session/update` (`usage_update`) — 当前上下文占用（`used: 12208`, `size: 1048576`）
5. `session/update` (`tool_call`) — 发起 `read_file`（`status: "in_progress"`, `kind: "read"`）
6. `session/update` (`tool_call_update`) — `read_file` 完成（`status: "completed"`）
7. `session/update` (`tool_call`) — 发起 `run_command`（`status: "in_progress"`, `kind: "execute"`, `title: "echo ACP_CMD_OK"`）
8. `session/update` (`tool_call_update`) — `run_command` 进入 `status: "pending"`（等待审批）
9. **服务端反向请求 `session/request_permission`**（`id: "jetski-acp-front:2"`）→ **客户端回复 `selected: "allow"`**
10. `session/update` (`tool_call_update`) — `run_command` 恢复 `status: "in_progress"`
11. `session/update` (`tool_call_update`) — `run_command` 完成（`status: "completed"`, 含 `rawOutput.exit_code == 0` 与 `content[]`）
12. `session/update` (`agent_thought_chunk`) — 汇总结果的思考流
13. `session/update` (`agent_message_chunk`) × 4 — 逐片流式输出最终回复文本
14. `session/update` (`usage_update`) — 更新最新上下文占用（`used: 12874`）
15. `session/prompt` Result — 返回 `stopReason: "end_turn"` 与 `usage` 统计

---

## 3. 全量 `session/update` 返回体对照表

所有流式通知均包裹在：
```json
{
  "jsonrpc": "2.0",
  "method": "session/update",
  "params": {
    "sessionId": "<sessionId>",
    "update": { "sessionUpdate": "<variant>", "...": "..." }
  }
}
```

| `sessionUpdate` 类型 | 本机实测是否出现 | 关键字段 | UI / 后端处理要点 |
| :--- | :---: | :--- | :--- |
| `agent_message_chunk` | ✅ 已实测 | `content: { type:"text", text }`, `messageId?` | **注意：`agy v1.5.18` 实测省略了 `messageId`**，需按当前轮次缓冲拼接，轮次结束时定稿 |
| `agent_thought_chunk` | ✅ 已实测 | `content: { type:"text", text }`, `messageId?` | 渲染到可折叠“思考过程”区，不要混入正式发言正文 |
| `user_message_chunk` | ✅ `load`回放实测 | `content: { type:"text", text }` | 仅在 `session/load` 历史回放时出现 |
| `tool_call` | ✅ 已实测 | `toolCallId`, `name`, `args`, `rawInput`, `kind`, `title`, `status`, `locations?`, `content?` | 创建工具卡片；`kind` 取值：`read`/`edit`/`delete`/`move`/`search`/`execute`/`think`/`fetch`/`switch_mode`/`other` |
| `tool_call_update` | ✅ 已实测 | `toolCallId`, 增量字段（`status`, `locations`, `rawOutput`, `content[]`） | 按 `toolCallId` 合并更新；**`content[]` 存在时为整数组替换**；若含 `type:"diff"`（`path`, `oldText`, `newText`）则渲染代码 Diff 视图 |
| `config_option_update` | ✅ 已实测 | `configOptions[]` | 整体替换当前会话的配置项状态 |
| `available_commands_update` | ✅ 已实测 | `availableCommands: [{ name, description, input? }]` | 更新输入框 `/` 补全列表 |
| `session_info_update` | ✅ 已实测 | `title?`, `updatedAt?`, `_meta?` | 局部 patch 刷新会话标题（省略字段保持不变，`null` 表示清空） |
| `usage_update` | ✅ 已实测 | `used`, `size`, `cost?: { amount, currency }` | 刷新上下文占用条（如 `12,874 / 1,048,576`） |
| `plan` / `plan_update` / `plan_removed` | 按需触发 | `entries[]` 或 `plan: { type:"items"\|"markdown", planId, entries\|content, path? }` | 展示步骤清单或 Markdown 计划（每次推送均为完整替换） |
| `notice` | 按需触发 | `severity` (`info`\|`warning`\|`error`), `title`, `description?` | 实时 Toast/横幅提示，不写入会话历史 |
| `compaction_update` / `compaction_summary_chunk` | 长会话触发 | `compactionId`, `status`, `summary?`, `content?` | 时间线上的上下文压缩节点 |
| `subagent_update` / `session_message` / `session_message_chunk` | 调用子 Agent 时触发 | `sessionId`, `senderSessionId?`, `recipientSessionId?`, `content` | 展示子 Agent 状态与父子消息 |
| `current_mode_update` | 旧版兼容 | `currentModeId` | 已有 `configOptions` 时可忽略 |

### 工具输出中的 Diff 结构（`tool_call_update.content[]`）
当 Agent 编辑文件时，`content` 数组中的 `diff` 项格式为：
```json
{
  "type": "diff",
  "path": "C:\\path\\to\\file.py",
  "oldText": "old content (新建文件时为 null)",
  "newText": "new content"
}
```
> 记得对 `path` 和 `locations[].path` 调用 `normalize_workspace_path()`，因为实测 `read_file` 完成时服务端可能返回 `/C:/...` 形式路径。

---

## 4. 服务端反向请求与响应格式（必须实现）

### 4.1 权限审批：`session/request_permission`（本机真实抓包）
服务端请求：
```json
{
  "id": "jetski-acp-front:2",
  "jsonrpc": "2.0",
  "method": "session/request_permission",
  "params": {
    "sessionId": "e74909e6-6c41-4602-8f65-84645f3247e0",
    "toolCall": {
      "sessionUpdate": "tool_call",
      "toolCallId": "call_6174799787377573960",
      "name": "run_command",
      "args": {
        "CommandLine": "echo ACP_CMD_OK",
        "WaitMsBeforeAsync": 5000,
        "toolSummary": "Echo ACP_CMD_OK"
      },
      "status": "pending",
      "kind": "execute",
      "title": "echo ACP_CMD_OK",
      "rawInput": {
        "CommandLine": "echo ACP_CMD_OK",
        "WaitMsBeforeAsync": 5000,
        "toolSummary": "Echo ACP_CMD_OK"
      }
    },
    "options": [
      { "optionId": "allow", "name": "Allow", "kind": "allow_once" },
      { "optionId": "deny",  "name": "Deny",  "kind": "reject_once" }
    ]
  }
}
```

客户端响应（用户点击某个选项）：
```json
{
  "jsonrpc": "2.0",
  "id": "jetski-acp-front:2",
  "result": {
    "outcome": {
      "outcome": "selected",
      "optionId": "allow"
    }
  }
}
```
或用户取消/关闭轮次时：
```json
{
  "jsonrpc": "2.0",
  "id": "jetski-acp-front:2",
  "result": {
    "outcome": { "outcome": "cancelled" }
  }
}
```
> ⚠️ **不要写死 `optionId`**：本机实测返回的是 `"allow"` / `"deny"` 而非 spec 示例里的 `"allow-once"` / `"reject-once"`。UI 应直接渲染 `params.options`，并按 `kind`（`allow_once` / `allow_always` / `reject_once` / `reject_always`）配色和映射快捷键，回传用户选中项的原样 `optionId`。

### 4.2 结构化表单/URL 提问：`elicitation/create`
* **`mode: "form"`**：按 `params.requestedSchema`（扁平 JSON Schema）渲染表单并展示 `params.message`，提交后回复：
  ```json
  { "jsonrpc": "2.0", "id": "<orig_id>", "result": { "action": "accept", "content": { "field": "value" } } }
  ```
* **`mode: "url"`**：向用户完整展示目标域名和 `params.url`，获得确认后用系统浏览器打开，回复 `{"action": "accept"}`。
* 拒绝或关闭分别回复 `{"action": "decline"}` / `{"action": "cancel"}`。

---

## 5. 常见 JSON-RPC 错误码速查

| 错误码 | 含义 | 处理建议 |
| :--- | :--- | :--- |
| `-32000` | `Authentication required` | 提示用户在终端执行 `agy` 或 `agy acp --login` 登录后重连 |
| `-32002` | `Resource not found` | 会话不存在或已关闭；`session/close` 收到此码视为成功 |
| `-32600` | `Invalid request` | 未完成 `initialize` 即发送了其他请求 |
| `-32601` | `Method not found` | 方法不支持（收到未知反向请求时也应回此码） |
| `-32602` | `Invalid params` | 参数无效（如无效的模型 `value` 或过期 `cursor`） |
| `-32800` | `Request cancelled` | 请求已取消 |
