# Codex App Server 协议与返回手册

## 接入结构

工作台以子进程方式启动 `codex app-server --listen stdio://`。浏览器界面由本地后端代管这个进程。双方在标准输入输出上以 UTF-8 交换逐行 JSON，每行一帧，采用 JSON-RPC 语义。本文和参考程序使用 Codex 实测帧格式。每条连接先握手一次，连接内可以有多条线程；每条线程中的一次模型执行称为回合。[OpenAI App Server](https://developers.openai.com/codex/app-server/)

| 帧 | 判断方式 | 接收端的动作 |
| --- | --- | --- |
| 发出请求 | 有 `method` 和 `id` | 先登记待处理请求，再写入管道。响应按该连接和该 `id` 匹配。 |
| 方法响应 | 有 `id`，含 `result` 或 `error` | 兑现对应请求。这样也能发现启动回合之前的参数错误。 |
| 服务端通知 | 有 `method`，没有 `id` | 根据 `threadId`、`turnId`、`itemId` 分发。通知与方法响应可以交错。 |
| 服务端反向请求 | 服务端发来 `method` 和 `id` | 交给 UI 决策，沿原连接回传相同的 `id`。客户端自身分配的请求 ID 可以和此 ID 相同。 |

标准错误单独收集或重定向，保持标准输出专用于协议帧。读循环应从进程启动一直运行到 EOF，等待审批、等待模型和切换窗口时都持续读取。参考客户端在读取端登记通知队列，允许回合通知先于 `turn/start` 方法响应抵达。Astra 的实测样例出现过这一顺序。

## 握手、登录与能力发现

```jsonl
{"id":1,"method":"initialize","params":{"clientInfo":{"name":"my_project_room","title":"My Project Room","version":"1.0.0"}}}
{"method":"initialized"}
{"id":2,"method":"model/list","params":{"limit":50,"cursor":null}}
```

先收到第 1 条的成功响应，再发送 `initialized` 通知和请求 2。握手响应包括平台信息、本机配置目录和用户代理字符串。公开诊断只需记录 CLI 版本与平台。返回 `model/list.result.data[]` 后，如有 `nextCursor`，将它原样传入下一页。读取 `model`、`displayName`、`inputModalities`、`supportedReasoningEfforts`、`defaultReasoningEffort`。本次两种型号均列出文本和图像输入，实际对话样例使用文本。目录默认强度为 `low`，实测线程因本机配置选择了 `max`。界面以生效的线程或回合配置为准。[本机模型快照](examples/capabilities.json)

个人原生客户端可通过 `account/read`（`refreshToken:false`）读取账户状态。响应可能带邮箱、工作区或用户 ID，展示连接状态只需提取所需字段。原生登录可通过 `account/login/start` 启动，认证流程及完成通知见官方文档。使用自己的 OpenAI API 项目时，按项目的 API 授权与计费方式配置。[Codex 身份验证](https://developers.openai.com/codex/auth/)

使用第三方应用获准的 ChatGPT 套餐授权时，官方方案通过 Responses provider 将请求发往 `https://api.openai.com/v1`，以环境变量向子进程提供应用自己的访问令牌。精确启动参数见 `codex_probe.py` 的 `server_command`。注册用的应用标识应与 `initialize.clientInfo.name` 对应。应用可用相同授权查询官方 `/v1/models` 获得该账户的目录。刷新令牌后按文档重启子进程、重新握手、按原 ID 恢复线程。[应用专用 App Server 配置](https://developers.openai.com/siwc/token-sharing-open-source/codex-app-server) · [应用授权的模型目录与推理](https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference)

## 常用能力与方法

| 能力 | 客户端调用或订阅 | 实现要点 |
| --- | --- | --- |
| 建立成员会话 | `thread/start` | 传实际模型、工作目录、沙箱和审批策略。保存返回的 `thread.id`、`model`、`modelProvider`。 |
| 恢复与读历史 | `thread/resume`、`thread/read` | 续聊传确切 `threadId`。读取带历史的结果可用 `includeTurns:true`。较大线程用 `thread/turns/list`、`thread/items/list` 分页。 |
| 新一轮问答 | `turn/start` | 必填 `threadId` 和 `input` 数组。返回 `result.turn.id`，之后按通知接收进度和结果。 |
| 图片、约束输出 | `turn/start.input`、`outputSchema` | 文本使用 `{"type":"text","text":"…"}`。支持图像的模型可用 `{"type":"localImage","path":"<本机绝对路径>"}`。结构化输出可在 `outputSchema` 传目标 JSON Schema；消费前仍应解析并校验最终正文。 |
| 中断或主动修订 | `turn/interrupt`、`turn/steer` | 中断传 `threadId` 和 `turnId`，等终态通知。主动修订运行中回合传 `expectedTurnId` 和 `input`。普通群来信按成员队列投递。 |
| 工具和文件变化 | `item/started`、`item/completed`、`turn/diff/updated` | 按 item 类型显示命令、文件差异、MCP 工具等活动。`turn/plan/updated` 可驱动任务进度视图。 |
| 模型改派和用量 | `model/rerouted`、`thread/tokenUsage/updated` | 改派含 `fromModel`、`toModel`、`reason`。分别记录 `last` 与 `total` 的最新用量快照，按所属回合更新 UI。恢复连接可能重复报告旧值。 |
| 群消息工具 | 通过 Codex 配置项目使用的 MCP server | 可提供定向发信、读取引用、交付产物工具；由群服务校验成员身份。详情见 [实现交接](HANDOFF.md)。 |

方法、类型和枚举以当前 CLI 导出的 [Schema](schema/codex_app_server_protocol.schemas.json) 为准。图片、工具执行、文件改动、MCP 和结构化输出在本包列为协议能力，测试范围见 [样例记录](examples/README.md)。

## 从第一条消息到下一轮

以下是客户端发送的请求骨架。真实运行时替换绝对目录和服务端返回的 ID，发送各请求前按顺序完成依赖步骤。

```jsonl
{"id":3,"method":"thread/start","params":{"model":"gpt-6.2-sol","cwd":"C:/demo/project","sandbox":"read-only","approvalPolicy":"on-request","ephemeral":false}}
{"id":4,"method":"turn/start","params":{"threadId":"<result.thread.id>","clientUserMessageId":"<本次投递的唯一标识>","input":[{"type":"text","text":"记住编号 ORBIT-73。这一轮只回复 RECORDED。"}]}}
```

1. 从 `thread/start.result.model` 与 `result.thread.id` 核实成员绑定。Astra 与 Sol 各建一条线程。
2. 记录本次群消息与 `clientUserMessageId` 的对应关系，提交 `turn/start`。如果按回合指定 `model` 或 `effort`，本版本可将其沿用到后续回合，界面应同步生效配置。
3. 保存 `turn/start.result.turn.id`。把相同线程和回合的原生通知交给这个成员的时间线。不同 item 的内容各自累计。
4. 收到 `turn/completed` 后，按下一节的规则得到正文、状态和错误。只有确认成功的正式产物进入下一位成员的收件箱。
5. 同一进程内继续对话可直接对原线程发起下一轮。重启后先完成握手，再 `thread/resume`；成功后向同一 `threadId` 发送新增消息。本机已用这条路径恢复两轮 Sol 对话。[首轮收发](examples/sol-first.jsonl) · [跨进程续聊](examples/sol-resume.jsonl)

## 把流式返回还原成可交付结果

| 从哪里取值 | 字段 | 如何处理 |
| --- | --- | --- |
| `item/agentMessage/delta` | `params.delta` | 追加到该 `itemId` 的预览。Sol 样例实际收到 `REC`、`OR`、`DED` 三段。 |
| `item/completed` | `params.item.type`、`id`、`text`、`phase` | `agentMessage` 的完整 `text` 覆盖同一 item 的流式预览，以免出现 `RECORDEDRECORDED`。 |
| `turn/completed` | `params.turn.id`、`status`、`error` | 将状态落库。成功为 `completed`，失败为 `failed`，已中断为 `interrupted`。列出的终态之外，`inProgress` 表示仍在运行。 |
| `error` 通知 | `error.message`、`willRetry`、`threadId`、`turnId` | 记录诊断。`willRetry:true` 表示服务端计划重试，继续读取该回合的终态。 |

`agentMessage.phase` 可取 `commentary`、`partial_answer` 或 `final_answer`，旧版也可能缺省。保留完整 item 列表，区分过程说明、已形成的阶段答案和最终答案。参考客户端将最终阶段文本写入 `finalText`；旧版缺少阶段时，使用最后一个无阶段的已完成文本 item。只有部分答案或仅产出工具结果时，返回的 `finalText` 可以是 `null`。消息的正式发布以回合终态为准。界面可以单独呈现阶段答案、文件和差异。

参考客户端输出的是给业务层的 JSON，摘录如下。完整实现可同时保存每个 item 的阶段和正文。

```json
{
  "threadId": "01000000-0000-4000-8000-000000000001",
  "turnId": "02000000-0000-4000-8000-000000000001",
  "model": "gpt-6.2-sol",
  "status": "completed",
  "finalText": "RECORDED",
  "messages": [{"id":"03000000-0000-4000-8000-000000000001","phase":"final_answer","text":"RECORDED"}],
  "error": null
}
```

## 反向请求与权限

命令和文件审批分别使用 `item/commandExecution/requestApproval` 与 `item/fileChange/requestApproval`。从请求中读取原始 `id`、线程、回合、item、命令和目录。UI 展示操作内容，并在用户操作后回复同一个请求 ID。命令事件提供 `availableDecisions` 时按其中选项渲染。多个审批可以属于同一个 item，前端以连接和请求 ID 定位弹窗。[审批收发示意](examples/approval.synthetic.jsonl)

```jsonl
{"id":72,"result":{"decision":"decline"}}
```

其他反向调用各有自己的返回结构。`item/permissions/requestApproval` 返回授予的 `permissions` 和适用范围；`item/tool/requestUserInput` 返回按问题 ID 组织的 `answers`；`mcpServer/elicitation/request` 返回 `action` 和可选的 `content`。参考程序按无人值守的只读示例处理，命令与文件请求拒绝，额外权限授予空集，人工表单取消。需要人工审批的产品应接入真实 UI，并让后台读循环持续工作。未实现的反向方法以相同 ID 回送 `-32601`。

## 超时、重启与重试

- **请求直接失败。** 含 `id` 和 `error` 的响应代表该 RPC 失败，记录 `code`、`message` 和可选的 `data`。本机对无效线程 ID 调用 `thread/read` 返回了 `-32600`。[真实错误帧](examples/rpc-error.jsonl)
- **模型运行失败。** `turn/start` 可能先返回成功，随后回合以 `failed` 结束。从 `turn.error.message` 及可选的 `codexErrorInfo` 生成状态提示，用量或授权出错时单独处理。[离线失败样例](examples/failed.synthetic.jsonl)
- **用户取消。** `turn/interrupt` 的成功响应表示已受理中断；观察对应回合的实际终态。如果完成与取消发生竞争，按服务端最终状态显示。[实测中断](examples/interrupted.jsonl)
- **连接断开。** 保留已知的线程、回合、客户端消息和收件人，用 `thread/read` 或分页历史核对结果。断在发送之后、收到回合 ID 之前时，先按已知信息核对投递。无法确认的操作标记为“待核对”。客户端消息标识便于关联，群服务自身仍需保证“群消息 ID + 收件人”的投递去重。[实测读回两轮历史](examples/history-read.json)

升级 CLI 时可执行 `codex app-server generate-json-schema --out schema-current`，与本包导出比较，再运行离线回放和一次在线续聊。实验功能需要按当前官方协议单独协商。包内 Schema 使用该 CLI 默认的导出选项，来源和许可证见 [Schema 说明](schema/README.md)。
