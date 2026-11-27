# 客户端 ↔ 主机群服务 接口契约 v1

2026-11-27 · 客户端已按本文实现 `RemoteBackend`（`lib/data/remote_backend.dart`），**尚未与真实服务联调**。演示模式用 `MockBackend` 模拟同样的事件流。

## 连接方式

```
客户端 ──HTTPS / WSS──▶ 中转服务器（TLS 终止，反向代理）──隧道──▶ 主机 127.0.0.1:<port>
```

- 基地址由用户在连接页填写，可带路径前缀：`https://relay.example.com/agents/`。下文路径都相对于它。
- 主机服务只监听 `127.0.0.1`，由隧道（frp / `ssh -R` / WireGuard 等）带到中转服务器。中转服务器需透传 WebSocket。
- 除 `/health` 和 `/pair` 外，所有请求都带 `Authorization: Bearer <deviceToken>`。返回 401 时客户端回到配对。

## 配对

1. 主机服务首次启动或执行“添加设备”时，在本机终端或托盘里显示 6 位配对码（一次性，5 分钟过期）。
2. 客户端 `POST api/v1/pair`，请求体为 `{code, deviceName, platform}`，返回 `{deviceId, deviceToken}`。
3. 客户端把令牌存进系统安全存储（Windows DPAPI、macOS Keychain、Android Keystore）。主机可以随时吊销某台设备。

## REST

| 方法 | 路径 | 请求体 | 返回 |
| --- | --- | --- | --- |
| GET | `api/v1/health` | | `HostInfo` |
| POST | `api/v1/pair` | `{code, deviceName, platform}` | `{deviceId, deviceToken}` |
| GET | `api/v1/members` | | `{members: Member[]}` |
| GET | `api/v1/projects` | | `{projects: Project[]}`，每个项目内含 `rooms: Room[]` |
| GET | `api/v1/rooms/{roomId}?limit=80&before={messageId}` | | `RoomSnapshot` |
| POST | `api/v1/rooms/{roomId}/messages` | `SendMessageRequest` | `202 {id}`，`id` 等于 `clientMessageId` |
| POST | `api/v1/rooms/{roomId}/relay` | `{command: "pause" \| "resume" \| "stop"}` | `204` |
| POST | `api/v1/rooms/{roomId}/read` | `{cursor}` | `204`，同时表示该设备当前打开的群 |
| POST | `api/v1/members/{memberId}/cancel-turn` | | `204` |
| POST | `api/v1/approvals/{approvalId}/resolve` | `{optionId}` | `204` |

占位、尚未实现的接口：新建群、邀请成员、切换模型、附件上传、打开主机项目目录。

### 发言 `SendMessageRequest`

```json
{
  "clientMessageId": "msg_3f9a…",
  "body": "先拟重试方案，请 Carbon 用断网场景复核，最后由 Sol 整理测试。",
  "mode": "relay",
  "recipients": ["astra", "carbon", "sol"],
  "replyToId": "m3",
  "relay": { "handoffLimit": 8, "doneWhen": "Sol 提交测试并由我审阅" }
}
```

| mode | 含义 | recipients |
| --- | --- | --- |
| `group` | 只进公共时间线，不唤醒任何成员 | 空 |
| `direct` | 点名，为这位成员安排一轮 | 1 位 |
| `fanout` | 各自作答，互不接力 | 若干位 |
| `relay` | 有终点的接力任务 | 有序，第一位是起点 |

服务端按 `clientMessageId` 去重，客户端重试时不会重复投递。投递按“消息 ID + 收件人”去重。

## 事件流

`WSS api/v1/stream?cursor={seq}`，每帧一条 JSON：

```json
{ "seq": 1024, "type": "message.delta", "data": { "roomId": "r-retry", "messageId": "m9", "text": "这时重发" } }
```

- `seq` 单调递增。客户端记住最后一个 `seq`，重连时作为 `cursor` 传回，服务端补发其后的事件。
- 服务端保留最近一段事件（例如 24 小时）。`cursor` 太旧时发 `{type: "resync"}`，客户端重新拉快照。客户端处理 `resync` 的逻辑待补。
- 客户端断线后按 0.8 s、1.6 s、3.2 s …… 指数退避重连，上限 30 s。

| type | data |
| --- | --- |
| `message.created` | `Message` |
| `message.delta` | `{roomId, messageId, text?, thought?}`，只用于流式展示，正式投递只发生一次 |
| `message.updated` | `{roomId, messageId, state?, thinkingSeconds?, toolCall?, deliveries?, artifactIds?}`，其中 `toolCall` 按 id 插入或更新，`deliveries` 与已有状态合并 |
| `member.updated` | `Member` |
| `room.updated` | `Room`，包括未读数和最新预览 |
| `task.updated` | `TaskInfo` |
| `artifact.created` | `Artifact` |
| `approval.requested` | `ApprovalRequest` |
| `approval.resolved` | `{roomId, approvalId, optionId}` |

## 数据类型

字段名与 `lib/data/models.dart` 一致，时间为 ISO 8601。

**HostInfo** `{name, version, protocol: 1, runtimes: ["codex app-server 0.171.0-alpha.13.2", "agy acp 1.5.18"]}`

**Member** `{id, name, vendor: "openai" | "google", model, modelVerified, status, queued, activity?, unavailableReason?}`。`status` 取值为 `offline | idle | queued | thinking | streaming | tool | awaitingApproval | error`。

**Room** `{id, projectId, name, memberIds[], sessions: {memberId: threadId | sessionId}, unread, lastPreview?, lastAt?}`

**Message** 的字段如下：

- `{id, roomId, authorId, to[], replyToId?, createdAt, body, thoughts, thinkingSeconds?, state, kind, toolCalls[], artifactIds[], deliveries, meta}`
- `authorId` 由服务端按会话凭据填写；`to` 为空表示全群。
- `state` 取值为 `streaming | done | failed | cancelled | uncertain`，其中 `uncertain` 表示“已发出但结果不明，待核对”。
- `kind` 取值为 `chat | event`，事件消息的 `meta` 例如 `{type: "handoff", from, to, n, limit}`。
- `deliveries` 是 `{memberId: queued | delivered | working | done | failed}`。

**ToolCall** `{id, title, kind: read | edit | execute | search | fetch | other, status: pending | running | done | failed, detail?}`

**TaskInfo** `{id, roomId, goal, ownerId, participantIds[], handoffs, handoffLimit, status, holderId?, criteria: [{text, done}], chain: [{from, to, at, messageId?, note?}]}`，其中 `status` 取值为 `idle | running | paused | awaitingUser | finished | stopped`。

**Artifact** `{id, roomId, kind: patch | file | tests, title, path?, version, authorId, createdAt, summary?, diff?, additions, deletions, status?}`

**ApprovalRequest** `{id, roomId, memberId, action, detail, cwd?, reason?, options: [{id, label, kind: allowOnce | allowAlways | rejectOnce | rejectAlways}], createdAt, resolvedOptionId?}`

**RoomSnapshot** `{room, messages[], task?, artifacts[], approvals[]}`

## 与两个原生后端的对应

| 客户端概念 | Codex App Server | agy acp |
| --- | --- | --- |
| 成员会话 | `thread_id`（`thread/start`、`thread/resume`） | `sessionId`（`session/new`、`session/load`） |
| 正在思考 / 回复 | `item/agentMessage/delta` 等通知 | `session/update` 中的 `agent_thought_chunk`、`agent_message_chunk` |
| 工具调用 | `commandExecution`、`fileChange` 等 item | `tool_call`、`tool_call_update`（kind / status 可直接映射） |
| 原生权限请求 | `item/commandExecution/requestApproval`、`item/fileChange/requestApproval` | `session/request_permission`，选项为 allow_once、allow_always、reject_once、reject_always |
| 取消当前回合 | `turn/interrupt` | `session/cancel`（并取消挂起的权限请求） |
| 模型绑定校验 | `thread/start` 返回的 `model` | `session/set_config_option` 返回的 `currentValue` |

服务端把两边的选项统一成 `PermissionOption`，客户端只回传 `optionId`。
