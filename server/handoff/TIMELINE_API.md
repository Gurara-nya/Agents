# AgentsHost 0.6.0 前端接入手册

Windows 服务地址为 `http://127.0.0.1:18820/api/v1`。配对方式、设备令牌和原有项目 ID 沿用。请求和响应的机器可读类型见 [OpenAPI](openapi.json)，调用示例见 [JavaScript SDK](agents-client.mjs)。

## 工作区编辑权限

`GET capabilities` 的 `features` 包含 `projects.sharedWrites` 时，移除“选择写入成员”“申请写锁”和“释放写锁”。普通席位的 `inherit` 生效为 `workspace-write`。同项目的不同成员、不同圆桌和配对设备可以一起工作。显式只读席位与书记员仍然只读，Antigravity 的计划模式限制文件编辑，完全访问由单个席位显式选择。旧数据库升级时清理已有持锁记录，并通知旧客户端刷新快照。

- 成员卡读取 `workspace.writable`。配置页读取 `agentSettings.effective`，运行时核对读取 `applied` 或有时间戳的 `lastApplied`。进程尚未启动时，旧的只读回读可能与下一次启动使用的配置不同。
- 保存已有文件时传 `If-Match`；新建时传 `If-None-Match: *`。同一版文件被抢先保存会返回 412，前端应保留当前草稿并加载新版。暂存和提交继续核对 `expectedHead` 和 `indexVersion`。外部编辑器和原生工具直接写磁盘时采用各自的并发处理方式。
- 兼容端点 `POST projects/{p}/git/lock` 仍接受旧请求，返回 Git 状态。当前的 `writeLockMemberId`、`writeLockRoomId` 均为 null，`writeLockHeld`、`restrictedByWriteLock` 均为 false。账户审批和操作系统的文件占用仍由相应系统处理。

## 聊天列表和轮次

| 需求 | API 或字段 | 接入方式 |
|---|---|---|
| 1 | `Message.roundId` | 用户消息以自己的 ID 开新轮，哪怕它引用上一轮。普通回复、MCP 发言、接力开始、交接和结束事件沿用触发它的用户轮次。缺少来源的系统事件为 null |
| 4 | `GET rooms/{r}/messages` | `authorId=sol,carbon`、`kind=chat` 或 `event`、`roundId` 可以组合，筛选覆盖完整历史。`before`、`after`、`around` 三选一。返回 `items,nextBefore,nextAfter,cursor`，消息按时间正序 |
| 5 | `GET rooms/{r}/rounds?before=&limit=30` | 轮次按用户根消息倒序，每页最多 100 轮。返回 ID、模式、收件人、实际发言成员、消息数、成员回复数、首末时间、状态和最后一条摘要。`round.updated` 的数据与列表项相同 |
| 6 | `Message.excerpt` | 最多 140 个 Unicode 码点，去掉 Markdown 格式，代码块显示为“〔代码〕”，表格显示为“〔表格〕”。流式回复在结束时补全 |
| 7 | `message.updated` | 补丁包含 `roomId,messageId,revision,patch`。按已有消息 ID 合并 `patch` 中出现的顶层字段；同名集合替换为补丁里的值。同一请求重试不会新增消息 |
| 10 | `GET/PATCH rooms/{r}/view` | 每台配对设备各有一份 `{authorFilter,showEvents,rounds}`。轮次值 true 表示折叠，false 表示展开，null 清除该轮偏好。rounds 为空时前端采用默认折叠规则 |
| 11 | `GET rooms/{r}/search?q=&scope=messages,process&authorId=&limit=20` | 按字面词搜索本桌完整消息及公开过程。默认两个范围，最多 100 条，返回命中片段及相对片段的 Unicode 码点半开区间。消息命中用 around 定位，步骤命中再用 turnKey、stepId 展开 |
| 12 | `to,deliveries,deliveryRecords` | 各自作答的用户根消息用 to 创建全部收件人标签。保留旧的字符串 deliveries；新增 deliveryRecords 提供每位成员的状态和对应 replyId |

`around` 总是包含本桌指定的锚点，整页以 limit 为上限，其余位置按筛选条件向两侧取，不满时从另一侧补足。游标采用实际命中消息的 ID。`includeRoots=true` 时 `items` 额外包含去重后的用户根消息，结果可能多于 limit。前端以消息 ID 合并，不用上下文根推算游标。默认 80 条，上限 500 条。

`deliveryRecords[memberId].state` 取 `queued/running/done/failed/cancelled/uncertain`。旧 `deliveries` 用 `working` 表示正在执行。排队时 replyId 为 null，回复消息创建后为对应原生回合的圆桌消息 ID。轮次有排队或执行中的工作时为 active，错误或无法确认的工作归为 failed，停止或取消显示 cancelled，其余为 done。lastAt 取本轮最近一次已记录的消息活动时间，last 指时间线上最后一条消息。成员主动公开发言计入 replyCount，系统事件只计入 messageCount。

### 实时订阅

新版 WebSocket 在连接地址添加 `messageEvents=patch`，SDK 已默认添加。事件日志以 `message.created` 表示首次创建，`message.delta` 追加文字，`message.updated` 携带局部修改。消息版本和过程摘要的 revision 各自递增；全局重连仍使用 seq。断线重播按 seq 去重，遇到 resync 重新读取快照。旧 Windows 客户端使用未带模式的 WebSocket 时，会收到兼容的整条消息替换。HTTP `GET events` 默认返回补丁，可显式传 `messageEvents=legacy` 获取兼容表示。

```js
const recent = await host.rounds(roomId, {limit: 2});
const page = await host.messages(roomId, {roundId: recent.items[0].id, limit: 80});
const hits = await host.searchRoom(roomId, "构建失败", {scope: "process"});
if (hits.items[0]?.messageId) {
  await host.messages(roomId, {around: hits.items[0].messageId, limit: 31});
}
```

## 展开工作过程

| 需求 | 位置 | 返回值及用途 |
|---|---|---|
| 2 | `processRef.summary`、`turn.process.updated.summary` | 相同的折叠卡摘要，含 state、revision、availability、起止时间、durationMs、counts、current 和 latestNarration。本轮有待审批时优先显示审批，其次显示正在进行的工具。公开进度摘录最多 160 字 |
| 3 | `GET …/process/steps` | 每步附 preview。计划返回已保存的全文，公开进度返回开头最多 600 字，工具返回末尾最多 400 字且 previewTail 为 true。detailLength 以可公开的详情正文为准 |
| 8 | `turn.process.updated.changed` | 合并通知按步骤 ID 去重，最多 32 项，给出 stepId、group、status、detailLength。超出时省略 changed 并置 overflow 为 true，此时刷新当前展开的列表 |
| 9 | `GET …/process/steps/{stepId}?tail=4096` | 一次读取最后 N 个码点，offset 为实际起点，total 为保留的全文长度。tail 为 1–16384，与 offset、limit 互斥 |
| 13 | `Approval.stepId` | 结合 turnKey 直达审批步骤。旧记录按 approvalId 补齐；历史证据缺失或超过采集上限时为 null |

`counts` 含 tools、toolsFailed、approvalsPending、changes、steps。changes 统计文件变更步骤。运行中 durationMs 可为空，可从 startedAt 计算实时用时。先用摘要画折叠卡，只有展开后再读取 groups 和 steps。

## 成员与目录

| 需求 | API | 行为 |
|---|---|---|
| 14 | `GET projects/{p}/files?path=&type=directory` | 先过滤，再计算 total 和分页；也支持 type=file |
| 15 | `member.profile.updated.profile` | 与主机 `GET members` 列表项相同，包含公开档案摘要。每轮 instructions 仍通过档案详情读取 |
| 16 | `POST rooms/{r}/workspaces/verify` | 返回与目录列表相同的 roomId 和 items，含书记员。只核对已绑定席位，每个厂商复用一个查询连接。Agy 一次翻页查找该厂商全部 ID。单个厂商失败时，相关行携带 verificationError，其他成员照常返回 |
| 17 | `POST rooms/{r}/members/{m}/past-sessions/{sessionId}/restore` | 使用当前工作区的 If-Match。在旧模型可用、旧会话属于本席位、原生目录与历史配置相符时，恢复目录、模型和原 ID。被替换的当前绑定写入过去会话，历史消息与过程快照保留。过期版本 412，缺版本 428，成员忙碌、归属冲突或原生目录不符 409 |

## 六项显示口径

1. **用量**　Codex 的 outputTokens 已含 reasoningOutputTokens，界面可显示“输出 N（推理 M）”。不可再次相加。本机 Carbon 的 ACP 回合已实际收到 inputTokens、outputTokens、totalTokens、cachedReadTokens、cachedWriteTokens；usage_update 的 used、size 表示上下文占用和容量。缺失值按未报告展示。 [OpenAI Responses 用量结构](https://developers.openai.com/api/reference/resources/responses/methods/create/)
2. **计划文本**　结构化计划项的文字为 `[status] 内容`。Codex 可以在列表前带 explanation，也会流式给出自由格式的计划草案。ACP 常规状态为 pending、in_progress、completed，宿主显示供应商原值，客户端应兼容未知值和普通文本。 [ACP Agent Plan](https://agentclientprotocol.com/protocol/agent-plan)
3. **结束与待核对**　成功结束时，仍是 running、pending 或 waiting 的工具与审批才转为 uncertain，含义是“回合已结束，但缺少该步的完成回执”。已经 done 的步骤保持 done。
4. **turnKey**　普通模型回复当前使用其回复消息 ID。书记员节点使用独立的 scribe_ 键，可能没有对应的聊天消息。前端读取 processRef.turnKey 或搜索结果的 turnKey。
5. **目录不符**　宿主用已配置的目录准备原生进程，并校验绑定会话的原生工作目录。若仍不一致，本次执行返回冲突，不会在错误目录继续写入。可在确认后更换绑定或恢复已核验的历史会话。
6. **保存期限**　默认完整保存。设备可在 host/settings 设置 retentionDays 或 retentionTurns。清理后的回合保留摘要和用量，availability 为 legacy。单步最多保存 65,536 字符，每回合最多 256 步、合计最多 1,048,576 个详情字符；查看 truncated 和 limited 判断完整度。缺少新版采集、但仍有旧成员消息时 availability 为 legacy；没有过程的用户或系统消息为 none；消息和回合都不存在时返回 404。WebSocket 事件保留窗口与过程记录独立。

## 0.8 流事件与上下文

按 messagePatch.toolCall 为同一工具 ID 合并单项，按 toolCalls 替换完整集合。message.delta.offset 是 Unicode 码点偏移。详情和实时重连见 [可靠性接口](RELIABILITY.md)。本轮的分段原文、附件引用、看板焦点和明确省略的消息序号见 [协作交付手册](COLLABORATION.md)。
