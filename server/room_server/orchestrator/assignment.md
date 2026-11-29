# 派单信封

> `assign` 被接受后，宿主把下面这段作为该成员本轮的输入，后面接 B15 上下文构建器给出的圆桌上下文。`{{…}}` 由宿主填入，空的段落整段省略。

```text
[指挥者派单 · {{runTitle}} · 任务 {{taskId}} · 第 {{iteration}}/{{maxIterations}} 轮]

目标：{{title}}
说明：{{instruction}}
指挥者补充：{{extraInstruction}}

输入：
{{#each inputs}}- {{from}}：{{summary}}（{{ref}}）
{{/each}}

交付：{{deliverable}}
完成标准：{{doneCriteria}}
权限：{{access}}，工作目录 {{workspace}}

交流：你可以直接和 {{peers}} 交流，本轮还剩 {{roundsLeft}} 轮（一来一回算一轮）。
      超出后，把问题写进报告，或用 ask_conductor 交给指挥者。

完成后调用 task_report：status=done，summary 写结论而不是过程，并列出 artifacts、risks、needs。
{{#if isTest}}测试任务请填写 failures 和 total。{{/if}}
{{#if isReview}}审阅任务请填写 approved：设计不需要再改为 true，否则在 summary 里列出要优化的点。{{/if}}
遇到阻碍时，先用 task_report(status=blocked) 说明卡在哪里、需要谁做什么。
```

说明：
- **输入**：只放上游报告的结论和产物引用（如 `patch_xxx`、测试报告编号），不放上游的完整正文。成员需要原文时，用 `get_message` 去取。
- **剩余轮次**：由宿主按渠道用量实时计算。
- **权限**：Codex 成员每轮都在 `turn/start` 显式传 `sandboxPolicy`、`approvalPolicy`、`effort`，避免本轮的覆盖延续到之后的普通回合。
