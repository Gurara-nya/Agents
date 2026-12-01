# 成员之间的点名往来 · API v1 / AgentsHost 1.2.x

对话模式（点名、各自作答）里，成员不再只能各自回答用户：回合中可以自己调用 `send_message` 点名其他成员**交流**、**质疑（反驳）**或**求助**。被点名的成员被唤醒并回复；质疑和求助的回复会交回发起者、再唤醒 TA 一次，由 TA 决定接受、继续追问还是收尾。用户只要在消息里写明想法（例如选中 Astra 和 Sol，写“Astra 去反驳 Sol”），成员会自己发起。

能力位：`members.calls`（`GET /api/v1/capabilities` 的 `features`）。接力、讨论、看板与指挥者的回合有各自的交接规则，不走这里。

## 1. 成员调用的工具

MCP 工具 `send_message` 多了两个可选参数：

| 参数 | 说明 |
|---|---|
| `to` | 必填，成员 ID 列表；`user` 表示发给用户，不唤醒任何人 |
| `body` | 必填，要说的话：观点、反驳理由或问题 |
| `intent` | `talk`（交流，默认）/ `challenge`（质疑：对方要让步、给理由坚持或修正）/ `ask`（求助） |
| `expectReply` | 对方的回复是否再唤醒发起者。默认 `challenge`、`ask` 为 `true`，`talk` 为 `false` |
| `replyTo` | 引用的消息 ID，默认是触发本回合的消息 |

返回 `{id, accepted, to}`；点名成员时再带 `intent`、`expectReply` 和一句 `next`（“已唤醒 Sol；TA 的回复会交回给你，并再唤醒你一次……”）。

拒绝的情况（工具返回 `isError`）：`intent` 不认识、点名自己、成员不在本桌、交接链已达 32 层，或者**这一轮（用户的一次发言）成员之间已经点名 32 次**。发给 `user` 的消息不算点名，也不受这个上限影响。

各自作答时成员是并行回答的，看不到彼此还没发布的回答。要反驳一个还没答完的成员，先写出自己的观点再质疑；对方答完后收到点名并回应，回应交回后发起者能看到对方完整的回答。

## 2. 宿主怎么投递

1. **点名**：宿主发布一条发起者的消息（`post_…`，`to` 是被点名者），`meta`：

   ```json
   {
     "producerTurnKey": "reply_astra1",
     "call": {"intent": "challenge", "expectReply": true, "targets": ["sol"], "origin": "user"}
   }
   ```

   `producerTurnKey` 指向发起者这一回合；`origin` 是发起者这一回合原本要回答的人（跟进的结论交给 TA）。每位被点名者按这条消息排一个回合（`deliveries` / `deliveryRecords` 记在这条消息上，回复出来后 `replyId` 指向回应）。

2. **回应**：被点名者这一回合的最终回复 `to` 为发起者，`replyToId` 是点名消息，`meta.callReply`：

   ```json
   {"callId": "post_…", "caller": "astra", "intent": "challenge", "wakes": true, "origin": "user"}
   ```

   回合一开始（`state: streaming`）就带上 `to` 和 `meta.callReply`，界面在回复过程中就能标出“回应 Astra 的质疑”。`wakes` 为真时宿主随后让发起者以这条回应为来源再排一个回合。

3. **跟进**：发起者被回应唤醒的回合，最终回复交给 `origin`（通常是用户），`meta.callFollowUp`：

   ```json
   {"callId": "post_…", "replyId": "reply_sol2", "with": "sol", "intent": "challenge"}
   ```

   跟进不会再唤醒对方；还要继续追问，就再调用一次 `send_message`。这样每多一次往来都要成员明确发起，配合每轮 32 次的上限，不会互相点名停不下来。

`talk`（或 `expectReply: false`）时，回应照样交给发起者（`callReply.wakes: false`），但不唤醒 TA。

## 3. 成员看到的提示词

- 圆桌指令（`delivery` 段）写明可以用 `send_message` 交流、质疑或求助，以及回复的去向。
- 被点名、或点名得到回应的回合多一段 `call`（`turnContext` 的分段 `kind: "call"`，标题“成员往来”）：谁、以什么方式找你，你的回复交给谁、会不会唤醒对方。
- 各自作答的回合在 `call` 段里列出同轮还有谁在并行回答，以及怎样点名 TA。
- 人工席位的 Markdown 多一节“成员之间的往来”；交付块可以写 `intent: 质疑 / 求助 / 交流`（见 [MANUAL_SEAT.md](MANUAL_SEAT.md) 第 5 节），由宿主代为点名。

## 4. 过程与流程图

- 过程步骤：`send_message` 的工具步骤带 `callIntent`（以及完成后的 `expectReply`、`targetMemberIds`），界面写“质疑 Sol 中”而不是“交付给 Sol 中”。人工席位代为点名记作 `manual-handoff` 步骤，`attributes` 带 `callIntent`。
- `GET rooms/{r}/rounds/{root}/flow` 的投递边多一个可选字段 `call`：点名边 `{"direction": "call", "intent", "expectReply"}`，回应唤醒发起者的边 `{"direction": "reply", "intent", "expectReply"}`。`kind` 保持原值（`reply`），旧客户端不受影响。

## 5. 客户端呈现（Agents 桌面 / 手机客户端）

- 点名消息并在发起者的回合卡片里（一个回合一张卡片），单独画成“质疑 Sol / 向 Sol 求助 / 和 Sol 交流”块：方式、对象、内容，以及对方的进度（排队 / 正在回应 / 已回应 · 查看）。它不并进答案正文、不算回合小结，收件人也不并进卡片头部。
- 回应卡片头部标“回应 Astra 的质疑”，跟进卡片标“收到 Sol 的回应”；卡片详情的「往来」页写明谁质疑了谁、回复交给谁、会不会唤醒对方。
- 各自作答：直接回答你的回复仍放在标签页里；成员之间的往来（回应、跟进）按时间列在标签页下方“成员之间的交流”里，不拆进各人的标签。
- 流程图：发起者 → 回应的连线标“质疑 / 求助 / 交流”，回应 → 跟进的连线标“回应 / 答复 / 回复”。
