# 人工席位 · API v1 / AgentsHost 0.10.x

**人工席位**（vendor `manual`）是圆桌上一个没有模型的成员。轮到它时，宿主不启动任何进程，而是把交给它的内容和前文整理成一份完整的 Markdown。用户把全文复制给自己选用的任意外部助手，再把回复粘贴回来。宿主把回复当作这个席位的发言发布，并读取回复末尾的结构化块：交付块交给下一位成员，任务报告块交给指挥者，立场 / 质询 / 答辩 / 裁决块记入讨论台账。

宿主不会联系任何外部服务，文字全程由用户手动搬运。是否、以及怎样使用外部助手，由用户自己按该助手的使用条款决定。

能力位：`members.manualSeat`（`GET /api/v1/capabilities` 的 `features`）。没有这个能力位的宿主不接受 vendor `manual`。

## 1. 创建和邀请

与其他自定义成员相同，向 POST `/api/v1/members` 提交档案（或 POST `rooms/{r}/members` 一次创建并邀请）：

```json
{
  "id": "outside-review",
  "name": "外部评审",
  "vendor": "manual",
  "model": "manual",
  "description": "把方案交给外部助手做第二意见",
  "instructions": "先给结论，再列风险。"
}
```

- `model` 总是存为 `manual`；`GET host/runtimes/manual/models` 只返回这一项。
- 席位固定只读（`readOnly` 预设，`accessMode: read-only`）：外部助手不能改工作目录里的文件，也不能调用圆桌工具。工作目录用不上，邀请时沿用圆桌项目根目录即可。
- 邀请、移出、归档、改名、改指令都走原有接口。

## 2. 一轮的过程

1. 回合照常开始：成员卡上出现一条进行中的回复（`state: streaming`）。过程里多出一步 `manual-reply`（等待中），成员状态变为 **`awaitingReply`**，`activity` 为“等待你粘贴外部助手的回复”，`turnKey` 是这一轮的回合键。
2. 等待期间这个席位**不占并行名额**（`maxParallel`）：排队的其他成员照常开工。
3. `GET attention` 多一条 `kind: "manual_reply"`、`priority: 1` 的待办（`title` 为“等你转交：{席位名}”，带 `memberId`、`messageId`=回合键、`createdAt`=开始等待的时间），`counts.manualReplies` 计数。开始和结束等待时都会推送 `attention.updated`。这条待办需要处理，不能“已知晓”。
4. GET `rooms/{r}/turns/{turnKey}/context` 的 `text` 就是给用户复制的完整 Markdown（见第 3 节）。
5. 用户粘贴回复后，前端用 `dryRun` 预览（见第 4 节），确认后正式提交。宿主先记录结构化内容（讨论台账、任务报告），再发布去掉结构化块的正文、结束回合；需要交付时随后以这条回复为引用，按成员 `send_message` 的同一路径投递，过程里记一步 `manual-handoff`。结构化内容的记录结果写在过程步骤 `manual-structured` 里。
6. 不想继续时，用原有的取消回合接口 POST `rooms/{r}/members/{m}/cancel-turn`（带 `turnKey`）。
7. 宿主在等待期间重启时，这一轮重新排队，按当时的圆桌重新整理输入并再次等待粘贴；指挥者派的任务除外，仍按指挥者原有的恢复规则处理。

主机声明 `members.partialHandoff` 时，提交回复可只传 `handoff.intent` 或 `handoff.note`。省略 `to` 会按本次回复正文解析去向，显式传入空数组则取消交付。只支持完整覆盖的旧主机可先用同一正文 `dryRun`，再把解析出的 `to` 带入提交。

## 3. 整理好的 Markdown

标题为 `# {圆桌名} · 交给「{席位名}」`，开头一段提示说明用法。正文按下列顺序，只出现本轮有内容的段落：

| 段落 | 内容 |
|---|---|
| 指挥者派给你的任务 | 仅指挥者派单时出现：派单信封（运行、任务、目标、说明、上游结论、交付与完成标准），去掉了调用工具的说明，并注明只读 |
| 你的角色 | 档案里的名称、职责说明、每轮指令 |
| 本次交给你的内容 | 这一轮投递给席位的消息或任务 |
| 成员之间的往来 | 被其他成员点名（交流 / 质疑 / 求助），或点名得到了回应时出现：谁、为什么找你，你的回复会交给谁、会不会唤醒 TA（见 [MEMBER_CALLS.md](MEMBER_CALLS.md)） |
| 被引用的原文 | 被回复引用的消息 |
| 接力 / 讨论进度 | 任务模式、目标、第几次交接、上一位的结论 |
| 讨论简报 | 讨论回合：阶段任务、规则、各方立场和争点台账（带争点编号）；原本要求调用 `debate_*` 工具的地方改为“写某某块” |
| 工作项、已批准的计划、审阅目标、看板目标、圆桌记忆、附件、分叉来源摘要 | 对应任务的上下文；附件只列元数据 |
| 更早的讨论（已压缩）、圆桌最近的公开发言 | 前文；公开发言写作 `**名字**：正文` |
| 回复要求 | 见下 |

“回复要求”按这一轮的身份给出写法和模板：

- **普通回合**（点名、各自作答，以及被其他成员点名的回合）：可选的交付块（第 5 节，可写 `intent` 交流 / 质疑 / 求助）和可交付的成员名单（名称、ID、职责、别名，以及“用户（user）”）。
- **不能交付的回合**：写明原因，不给交付块模板。原因与提交时一致：指挥者派的任务由指挥者安排下一步；接力或讨论任务由宿主按顺序交接；交接已达 8 层上限。主机 1.2 起各自作答的回合也可以交付（成员之间可以互相点名）。
- **讨论回合**：当前阶段需要的块模板（立论 `position`、质询 `challenge`、答辩 `answer`、裁决 `verdict`）。
- **指挥者任务**：任务报告块模板；审阅任务带 `approved`，测试任务带 `failures` 与 `total`。

人工席位每轮都带完整前文（不按会话游标省略），上下文预算是普通成员的 4 倍。

## 4. 提交回复：POST `rooms/{r}/members/{m}/manual-reply`

```json
{
  "turnKey": "m_8f2c…",
  "body": "方案可行……\n\n```handoff\nto: Sol, Carbon\nnote: 请复核边界条件\n```",
  "dryRun": true
}
```

| 字段 | 说明 |
|---|---|
| `turnKey` | 必填，必须是该席位正在进行的回合 |
| `body` | 必填，粘贴回来的完整回复（≤ 200 000 字符） |
| `dryRun` | `true` 只解析和校验，什么都不记录，用来实时预览 |
| `deliver` | 默认 `true`；`false` 只发布回复、不交付 |
| `handoff` | 可选 `{to: [...], note, intent}`，覆盖回复里写的交付要求（`source` 变为 `override`）；没给 `note` / `intent` 时沿用交付块里写的 |
| `report` | 可选，覆盖任务报告的字段：`status`（done / blocked / failed / progress）、`summary`、`risks`、`needs`、`artifacts`、`approved`、`failures`、`total`；只对指挥者派的任务生效 |

返回：

```json
{
  "turnKey": "m_8f2c…",
  "body": "方案可行……",
  "handoff": {"to": ["sol", "carbon"], "note": "请复核边界条件", "intent": "talk", "unknown": [], "source": "block", "deliver": true, "reason": null},
  "suggested": [],
  "task": null,
  "report": null,
  "debate": null,
  "problems": [],
  "applied": [],
  "accepted": false
}
```

- `body` 是将发布的正文：交付块和报告块去掉，讨论块换成易读的文字（例如“**质询 → Sol**（重要）：……”）。
- `handoff.to` 是解析出的成员 ID，不含用户和席位自己；`unknown` 是写了但不在本桌的名字；`reason` 不为空时不会交付（原因同第 3 节）。
- `suggested` 是正文里 `@` 到、但没写成交付要求的成员，只作提示。
- `task`：指挥者派的任务时为 `{runId, runTitle, taskId, title, kind, access}`。`report` 为合并后的任务报告：报告块 → `report` 覆盖字段 → 默认值（`status` 默认 `done`，`summary` 默认取正文第一段）；`source` 为 `block`、`override` 或 `default`。
- `debate`：讨论回合时为 `{phase, position, challenges, answers, verdict}`，每一项带 `ok` 和 `problem`（例如“只有质询阶段可以提出质询”“质询对象不在本桌”“坚持立场需要给出新的论据或证据”）。
- `problems` 汇总需要用户注意的问题；正式提交时还会加上没能记录的内容。`applied` 列出已经记录的内容（如“立场已记录”“质询已记录”“任务报告已记录”）。`accepted` 只有正式提交成功时为 `true`。

错误：`409 not_manual_seat`、`409 turn_not_active`（回合已切换）、`409 turn_not_ready`（还没开始等待，或已经收到回复）、`400 invalid_request`（正文为空、覆盖参数不合法等）。

## 5. 回复里的结构化块

所有块都是 Markdown 代码块，第一行写块名；块内每行 `键: 值`（中英文冒号都可以），列表值用分号分隔，也可以在下一行用 `- ` 继续。键名支持中文别名（如 `立场`、`论据`、`置信度`、`状态`、`结论`、`风险`）。

**交付块**（普通回合）：

````markdown
```handoff
to: Sol, Carbon
intent: 质疑
note: 请复核边界条件
```
````

- `to` 也可写作 `收件人`、`交给`、`交付`、`成员`；`note` 也可写作 `说明`、`备注`、`任务`、`内容`。名字按成员 ID、名称、别名匹配（不区分大小写，忽略空格和 `@`）；`用户`、`user`、`我` 表示交回给用户。
- `intent`（也可写 `意图`、`类型`、`方式`，可省略）：`交流` / `talk`（默认）、`质疑` / `反驳` / `challenge`、`求助` / `请教` / `ask`。质疑和求助时，对方的回复会交回这个席位并再轮到它一次（用户再转交一次）；看不懂时按交流处理并在 `problems` 里提示。交付走成员 `send_message` 的同一路径，规则见 [MEMBER_CALLS.md](MEMBER_CALLS.md)；不写说明时按方式给一句默认说明。
- 没有交付块时，**回复最后一行**写成 `交给：Sol`、`转交给：@Carbon 说明：补测试` 或 `Handoff to: Sol` 也算，前提是有冒号且至少一个名字在本桌。

**任务报告块**（指挥者任务）：`status`（done / blocked / failed / progress，或 完成 / 受阻 / 失败 / 进行中）、`summary`、`risks`、`needs`、`artifacts`、`approved`（yes / no）、`failures`、`total`。宿主代席位调用 `task_report`。

**讨论块**（讨论回合，与 `debate_*` 工具的参数一一对应）：

| 块 | 阶段 | 字段 |
|---|---|---|
| `position` | 立论、质询、答辩 | `stance`（必填）、`arguments`、`assumptions`、`confidence`（0–1 或百分数）、`wouldChangeMind`、`ready` |
| `challenge` | 质询，最多 3 个 | `target`、`claim`、`objection`（必填）、`evidence`、`severity`（blocking / major / minor）；继续追问自己提过的争点时写 `issue: iss_N`，省略 `target` 和 `claim` |
| `answer` | 答辩 | `issue`、`outcome`（concede / defend / refine，或 让步 / 坚持 / 修正）、`explanation`、`evidence`；坚持需要新的论据或证据 |
| `verdict` | 裁决，仅主持人 | `recommendation`（必填）、`rationale`、`consensus`、`dissent`（`成员名: 最强论据`，分号分隔）、`openQuestions`、`confidence`、`needsUser` |

没写立场块或裁决块时，宿主沿用原有的兜底规则，取正文开头作为立场或裁决。

## 6. 和指挥者一起用

- 指挥者的成员名单里，人工席位带一条 `note`：只能接 `access=read-only` 的任务（方案、审阅、第二意见），回复较慢。
- 写任务派给人工席位时，宿主拒绝启动（`409 manual_seat_readonly`），这一轮记为失败，指挥者收到后重新安排。
- 回复里写交付块不会生效：结果交给指挥者，由它安排下一步。

## 7. 限制

- 席位不能使用圆桌工具（发消息、提问、看板等），只能通过上面的结构化块表达。
- 外部助手看到的只是这份 Markdown；附件内容和工作目录文件需要用户自己决定是否另外提供。
