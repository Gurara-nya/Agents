# 前端依赖的后端项

2026-11-28 · 给后端 agent。

前端方案（编号 F）不在本包内，这里只摘出依赖后端的部分，方便你安排顺序。前端阶段 1（F1–F8）只用宿主 0.7 已有的接口，可以和你同时开工，不需要等你。

## 优先级

前端阶段 2 在等下面几项，建议在后端阶段 1 里先做：

1. **B1**：`message.delta.offset`，以及工具补丁瘦身。瘦身第一步不改契约。
2. **B9**：审批新选项和规则接口。
3. **B10**：模型向用户提问。
4. **B4**：快照 v2。
5. **B5**：搜索结果的 `indexing.pending`。

再往后是 B15（本轮上下文）、B24（插话）和 B29（收件箱）。

## 对照表

| 前端项 | 依赖 | 前端需要的内容 | 宿主未就绪时前端怎么做 |
| --- | --- | --- | --- |
| F1 补丁合并 | B1 | 继续按 `TIMELINE_API.md` 第 7 项发送顶层字段；`message.delta` 加 `offset`；能力标志 `messagePatch.toolCall` 开启后，才只发单个 `toolCall` | 按现有契约合并；没有 `offset` 时不检测缺口 |
| F2 流式渲染 | B1 | 增量合并后条数更少；用 `offset` 去重 | 客户端自己按帧合并 |
| F3 历史与轮次 | 已交付；B4 | 大圆桌的快照用 `?shape=v2`；产物 diff 用现有的产物详情接口按需读取 | 继续用 `limit=80` 的快照 |
| F6 搜索 | B5 | 搜索结果带 `indexing.pending` | 不显示“索引中” |
| F9 收件箱 | B29 | `GET attention`、`attention.updated` 事件，以及消息的 `purpose` 字段 | 在本地汇总待审批、失败和待核对的消息 |
| F10 审批体验 | B9 | 每个选项带 `kind`，能区分“允许一次”“本会话允许”和“按前缀允许”；按前缀允许要给出建议前缀，允许用户改过再回传；`approval-rules` 接口；`risk` 标签；自动决定的过程步骤带规则 ID | 只显示“允许一次”和“拒绝” |
| F11 提问卡 | B10 | `question.requested` 和 `question.answered` 事件；`questions` 的结构，包括字段、选项、`isBlocking`、`autoResolutionMs`；`POST questions/{id}/answer` | 隐藏 |
| F12 本轮上下文 | B15 | `GET rooms/{r}/turns/{k}/context`，返回分段、消息 ID、字符数和估算 token 数 | 隐藏 |
| F13 插话 | B24 | `POST rooms/{r}/members/{m}/steer`；过程里的“用户插话”步骤 | 隐藏 |
| F15 看板协作 | B21 | 条目的新字段、认领事件、发言方式 `board` | 隐藏 |
| F16 计划审批卡 | B22 | 计划对象（steps、files、risks）和审批接口 | 隐藏 |
| F17 审阅视图 | B23 | 审阅接口、`review_comments`、`review.updated` 事件、产物评论接口 | 只做纯前端部分：统一/并排视图和块间跳转 |
| F19 其他 | B25–B28、B30–B32 | 见 `PLAN.md` 各条 | 隐藏 |

## 交付时请做到

- **能力标志**：每项新能力都在 `GET capabilities` 的 `features` 里给出标志。
- **交接说明**：`server/handoff/` 里的交接说明要给出请求和响应的 JSON 示例，并列出错误码。
- **事件语义**：改 `message.updated` 或 `message.delta` 的语义时，三处一起改：
  - `TIMELINE_API.md` 第 7 项；
  - `message_events.py` 里给旧客户端用的兼容转换；
  - `agents-client.mjs`。
- **新缺口**：前端提出的新缺口，会按现有格式写进 `client/docs/BACKEND_REQUESTS.md`。

## 前端已发现的契约问题（仅供参考，后端不用改）

- **补丁合并**：客户端没有按第 7 项合并 `to`、`toolCalls`、`deliveryRecords`、`excerpt` 和 `revision`。这是前端的问题，记为 F1。
- **文档过时**：`client/docs/API.md` 没有写 `message.updated`、轮次和搜索，前端会更新它，或者改为指向 `server/handoff/`。
