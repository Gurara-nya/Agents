# 客户端需要后端补充的接口

> **2026-11-28 最新汇总**：0.6 的 17 项已全部接入前端；针对当前最新一轮前端改造（F1–F24）审计出的**全部后端缺口、能力位漂移、OpenAPI 导出项及 Stage 1–3 待补接口**，已统一整理到交付文稿：[delivery-20261128/BACKEND_GAPS_HANDOFF.md](../../delivery-20261128/BACKEND_GAPS_HANDOFF.md)。

对应 AgentsHost 0.5.0 · 2026-11-28

**后端交付进度（0.6.0）**　下列 17 项已接入。具体字段、旧客户端兼容方式及六项口径的答复见 [后端 0.6 接入说明](../../server/handoff/TIMELINE_API.md)。

客户端已经接入 0.5.0 的折叠过程接口，包括：

- `processRef`
- `GET …/turns/{turnKey}/process`
- `…/process/steps`
- `…/process/steps/{id}`
- `PATCH …/process/view`
- `turn.process.updated`

聊天页按“轮次”组织后，又加了成员筛选、轮次折叠、工作过程卡和各自作答标签页，随后接入了成员档案与工作目录管理。下面是做这些功能时发现的缺口，按优先级排列。每项写明现状、需要什么、建议的字段，以及客户端现在怎么兜底。没有这些接口，客户端也能用，只是在长历史和多回合下会慢、会不准。

## 总表

| # | 优先级 | 内容 | 解决的问题 |
|---|---|---|---|
| 1 | P0 | 每条消息带 `roundId` | 分轮不准：系统事件、翻页、MCP 发言 |
| 2 | P0 | `processRef.summary`，事件同样携带 | 每条回复都要单独请求一次才能画出折叠卡 |
| 3 | P0 | 步骤列表带 `preview` | 计划、公开进度要逐条读详情 |
| 4 | P1 | 消息按作者、轮次、类型筛选，并支持 `around` 定位 | “只看 TA”只能筛已载入的消息 |
| 5 | P1 | `GET rooms/{r}/rounds` 和 `round.updated` | 较早的轮次要先载入全部消息才能折叠显示 |
| 6 | P1 | 消息 `excerpt` 纯文本摘要 | 折叠摘要、引用行要在客户端剥 Markdown |
| 7 | P1 | `message.updated` 局部更新 | 投递状态每变一次就重发整条消息 |
| 8 | P1 | 过程事件带变更范围 `changed` | 合并通知后客户端只能整表重读 |
| 9 | P1 | 步骤详情支持 `tail` | 长日志要先读长度、再算偏移，需请求两次 |
| 10 | P2 | 房间视图偏好按设备保存 | 筛选、轮次折叠重启后丢失 |
| 11 | P2 | 搜索（消息和过程） | 无法在长讨论里找原话或命令 |
| 12 | P2 | 各自作答：投递状态集合与 `replyId` | 未开始回复的成员没有标签页 |
| 13 | P2 | 审批带 `stepId` | 审批提醒不能直接跳到过程里的那一步 |
| 14 | P2 | 目录列表可只返回目录（`type=directory`） | 目录选择器要拉整页文件再过滤 |
| 15 | P2 | `member.profile.updated` 带档案摘要 | 每次档案变化都要再读一次档案 |
| 16 | P2 | 批量核对 `POST rooms/{r}/workspaces/verify` | “全部核对”只能逐个请求 |
| 17 | P2 | 换回原目录时可续接历史会话 | 切回旧目录只能再开新会话 |

---

## P0：影响正确性或请求量

### 1. 消息带上所属轮次 `roundId`

**现状**：客户端沿 `replyToId` 回溯到你的发言，以此分轮。有三种情况分不准：

- 系统事件（接力开始、交接、结束）没有 `replyToId`，只能挂到最新一轮。
- 向上翻页时，一轮的根消息可能还没载入，这一轮会暂时变成“无头轮次”。
- 成员通过 MCP `send_message` 主动发的消息，不一定能回溯到根。

**需要**：

- 每条消息都带 `roundId`，包括 `kind=event` 的消息。
- `roundId` 取引发本轮的那条用户消息的 id。用户消息自己的 `roundId` 就是自己的 id。
- MCP 发出的消息取当前回合所属的轮次。
- 没有用户根消息的事件（如建桌）可以为 null。

**客户端**：已兼容读取 `message.roundId`，有值时优先使用。

### 2. `processRef` 携带折叠卡摘要

**现状**：折叠卡的标题行是“工作过程 · 2 个工具 · 待审批 · 1 处变更 · 用时”。为了显示它，每条成员回复在进入视口时都要请求一次 `GET …/process`。一屏 10 条回复就是 10 个请求，翻页时还会更多。

**需要**：在 `processRef` 里附一份摘要。`turn.process.updated` 的事件数据也带上同一份 `summary`，这样卡片折叠时完全不用请求，只有展开时才读 groups 和 steps。

```json
"processRef": {
  "turnKey": "reply_8f2c",
  "defaultCollapsed": true,
  "summary": {
    "state": "running",
    "revision": 12,
    "availability": "recorded",
    "startedAt": "2026-11-28T08:40:54Z",
    "finishedAt": null,
    "durationMs": null,
    "counts": { "tools": 2, "toolsFailed": 0, "approvalsPending": 1, "changes": 1, "steps": 14 },
    "current": { "stepId": "step_…", "group": "approvals", "title": "等待操作审批", "status": "waiting" },
    "latestNarration": { "stepId": "step_…", "text": "跑一下 python -m sync.sim --drop-ack，用实际结果验证。", "at": "…" }
  }
}
```

- `current` 指当前最值得看的一步。有待审批时取审批步骤，否则取进行中的工具。
- `latestNarration.text` 是最近一条公开进度稿，最多约 160 字。

**客户端**：卡片进入视口时懒加载 `GET …/process`（现在的做法），收到 `turn.process.updated` 后再刷新。

### 3. 步骤列表带 `preview`

**现状**：计划和公开进度（summary、narration、toolProgress）在卡片里内联显示。一个回合常有 10–30 条进度稿，每条都要再请求一次步骤详情。

**需要**：`…/process/steps` 返回的每一步加 `preview` 字段：

- 计划：给全文。
- 进度稿：给开头，最多约 600 字。
- 工具输出：给末尾，最多约 400 字，并加 `previewTail: true`。

`preview` 长度不小于 `detailLength` 时，客户端就不再请求详情。

**客户端**：已兼容读取 `step.preview`。

---

## P1：长历史下的筛选、折叠和实时性

### 4. 消息列表按作者、轮次、类型筛选，并支持定位

**现状**：消息只能用 `limit` 和 `before` 翻页。“只看 Carbon”只能在已载入的消息里筛。历史一长，就只能提示“在已载入的记录里还没有发言”。

**需要**：

```
GET rooms/{r}/messages?authorId=carbon,sol&kind=chat&roundId=&before=&after=&around=<messageId>&limit=50&includeRoots=true
→ { items, nextBefore, nextAfter }
```

- `authorId` 可以传多个值，`user` 表示“你”。
- `includeRoots=true` 时，把命中消息所在轮次的用户根消息一起返回。客户端会把它显示成一行上下文。
- `around` 返回指定消息前后各 limit/2 条。用于跳到被引用的原话、搜索结果和审批来源。

### 5. 轮次列表

**需要**：

```
GET rooms/{r}/rounds?before=<roundId>&limit=30
→ { "items": [{
      "id": "msg_root", "mode": "fanout", "recipients": ["astra", "sol"],
      "authors": ["astra", "sol"], "messageCount": 6, "replyCount": 3,
      "startedAt": "…", "lastAt": "…", "state": "active",
      "last": { "messageId": "…", "authorId": "sol", "excerpt": "…" }
   }], "nextBefore": "…" }
```

- `state` 取 active、done、failed 或 cancelled。
- 新增 `round.updated` 事件，数据结构与列表项相同。

**用途**：较早的轮次直接显示成一行摘要（谁回复了、几条、历时、最后一句），用户展开时再按 `roundId` 读取消息。房间打开时，只需载入最近两轮的完整消息。

**客户端**：现在从已载入的消息本地推导轮次。

### 6. 消息纯文本摘要 `excerpt`

**需要**：消息带 `excerpt`，规则如下：

- 去掉 Markdown。
- 代码块替换为“〔代码〕”，表格替换为“〔表格〕”。
- 最多 140 字。
- 流式消息结束后补全。

用于折叠轮次的摘要、引用行和系统通知。

**客户端**：本地剥符号后截断，不识别代码块和表格。

### 7. `message.updated` 局部更新

**现状**：`ledger.change` 每改一次投递状态或 state，都用 `message.created` 重发整条消息。长回复加多个收件人时流量很大，客户端也分不清“新消息”还是“变更”，这会影响新消息动画和未读计数。

**需要**：

- 新增事件 `message.updated {roomId, messageId, revision, patch: {state?, deliveries?, body?, processRef?, excerpt?}}`。
- `message.created` 只在消息创建时发送。
- 过渡期内两种事件都发也可以，客户端两种都能处理。

### 8. 过程更新事件带变更范围

**现状**：连续输出合并通知时，`_flush` 发出的 `group` 和 `stepId` 都是 null。客户端只能把整张步骤表重读一遍。

**需要**：合并通知时附上本次变化的步骤：

```json
"changed": [{ "stepId": "…", "group": "tools", "status": "running", "detailLength": 18233 }]
```

- 最多列 32 项。超出时省略列表，并置 `overflow: true`。
- 客户端据此只补读长度增长的输出。

### 9. 步骤详情支持 `tail`

**需要**：`GET …/process/steps/{id}?tail=4096` 返回最后 N 个字符，响应里的 `offset` 填实际起点。测试和构建日志，用户最先看的是结尾。

---

## P2：体验增强

### 10. 房间视图偏好按设备保存

**需要**：

```
GET / PATCH rooms/{r}/view
{ "authorFilter": ["carbon"], "showEvents": true, "rounds": { "<roundId>": true } }
```

`rounds` 里 true 表示折叠。与过程折叠偏好一样，按配对设备保存。

**客户端**：现在只保存在内存里。重启后恢复默认：最近两轮展开，更早且已结束的轮次自动折叠。

### 11. 搜索

**需要**：

```
GET rooms/{r}/search?q=&authorId=&scope=messages,process&limit=20
→ { "items": [{ "messageId": "…", "turnKey": "…", "stepId": "…", "authorId": "…",
     "createdAt": "…", "snippet": "…", "highlights": [[12, 18]] }] }
```

搜索命中消息或过程步骤后，配合第 4 项的 `around` 定位并展开。

### 12. 各自作答：预期回复人与回复关联

**现状**：各自作答时，客户端按“已经出现的回复作者”生成标签页。还在排队、尚未开始回复的成员没有标签。

**需要**：

- 确认源消息 `deliveries[memberId]` 的完整取值，例如 queued、running、done、failed、cancelled。
- 成员开始回复后，在投递记录里加 `replyId`（即回复消息 id，也就是 turnKey）。

有了这两项，客户端能给排队中的成员显示占位标签，并把回复和投递精确对应。

### 13. 审批带 `stepId`

`Approval` 已经有 `turnKey` 和 `toolItemId`。再加上过程里审批步骤的 `stepId`，审批提醒和会议桌的审批页就能直接跳到对应的工作过程，并展开这一步。

**客户端**：现在用 `turnKey` 找到消息，再按 `attributes.approvalId` 在步骤里查找。

### 14. 目录列表可只返回目录

**现状**：选择工作目录时，客户端用 `GET projects/{p}/files?path=` 浏览项目。接口同时返回文件和目录，单页最多 200 项。文件多的目录里，子目录可能落在后面几页。

**需要**：支持 `type=directory` 过滤，`total` 和翻页都只按目录计算。

### 15. `member.profile.updated` 带档案摘要

**现状**：事件只带 `memberId`、`revision`、`archived`。所有在线设备收到后，都要再请求一次 `GET members/{id}`。

**需要**：事件数据附上与 `GET members` 列表项相同的档案摘要，不含每轮指令。

### 16. 批量核对目录

**需要**：`POST rooms/{r}/workspaces/verify` 一次核对本桌所有已绑定会话的成员，返回与 `GET rooms/{r}/workspaces` 相同的列表。逐个核对时，Agy 每次都要启动目录查询会话，批量做能共用一次。

### 17. 换回原目录时可续接历史会话

**现状**：换目录后，旧会话只能在 `past-sessions` 里追溯。即使把目录换回原处，也只能开新会话。

**需要**：二选一。

- 新增 `POST rooms/{r}/members/{m}/past-sessions/{sessionId}/restore`：校验当时的目录和模型仍然可用，切回那个目录，并重新绑定该会话。
- 或者在 `PUT …/workspace` 时，若目标目录恰好是某个历史会话的目录，用 `resumeSessionId` 指定续接哪一个。

---

## 需要后端确认的口径

以下几项不一定要改接口，但需要后端确认：

- **用量**：`outputTokens` 是否已包含 `reasoningOutputTokens`（Codex 的口径）？Agy 实际提供哪些用量字段？客户端显示为“输出 N（推理 M）”。
- **计划文本**：格式是否固定为每行 `[status] 内容`？status 是否只有 completed、in_progress、pending 三种，Agy 有没有其他取值？
- **回合结束时的状态**：`finish` 会把仍是 done 的工具和审批步骤改成 uncertain。请确认它的含义是“回合结束时还没收到完成信号”。客户端显示为“待核对”。
- **turnKey**：它是否恒等于回复消息 id？客户端不依赖这一点，只读 `processRef.turnKey`。
- **原生目录与配置不一致**（`matchesConfigured=false`）：下一轮启动按配置目录，还是沿用会话报告的原生目录？客户端现在提示“下一次启动按配置目录运行”。
- **过程数据能读多久**：步骤和详情的保存期限是多久？过期后的回合会返回 `availability=legacy`，还是 404？
