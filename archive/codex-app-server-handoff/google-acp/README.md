# 与 Google Antigravity ACP 对接

项目群的另一端使用 Google 官方 `agy acp`。本目录附上原 Google 侧交接资料中的 [Python 参考探针](verify_acp.py)，以及从交接快照中按公开字段重新导出的 [能力摘要](capabilities.public.json)。参考探针是客户端示例，实际运行的后端为用户安装的官方 CLI。[Google ACP 编辑器集成](https://antigravity.google/docs/ide/extensions/acp)

| 工作台操作 | Codex App Server | Antigravity ACP |
| --- | --- | --- |
| 打开连接 | `initialize` 成功后发送 `initialized` | `initialize` 协商 `protocolVersion:1` 和客户端能力 |
| 创建或找回成员 | `thread/start`、`thread/resume`，保存 `thread.id` | `session/new`，保存 `sessionId`。按协商能力使用 `session/load` 或 `session/resume` |
| 核对成员型号 | `model/list` 取候选，检查 `thread/start.result.model` | 从建会话返回的 `configOptions` 找 `model`，使用 `session/set_config_option` 选择后核对新值 |
| 发送一轮 | `turn/start` 先返回回合 ID，再接收完成通知 | `session/prompt` 请求在运行中持续推送 `session/update`，其最终响应含 `stopReason` |
| 显示文字 | `item/agentMessage/delta` 和 `item/completed` | `session/update` 中的 `agent_message_chunk` |
| 权限与取消 | 反向审批按服务端请求 ID 返回，取消用 `turn/interrupt` | 反向 `session/request_permission` 按请求 ID 返回，取消使用 `session/cancel` 通知 |

给群成员分配稳定的本地成员 ID。两种协议分别保存自己的原生 ID，收到消息时按其绑定的适配器序列化。Google 侧的 `session/list` 可能返回其他项目，群端应按已登记的明确会话 ID 恢复。

## 本机交接证据

Google 签名的 `agy.exe` 启动后报告 `Antigravity ACP Server 1.5.18`、ACP v1。交接快照记录了新建和关闭会话，`model` 的默认值为 `gemini-4-neon`，候选值含 `gemini-4-carbon`。原快照没有实际聊天结果。群里显示 Carbon 前，应动态读取配置、显式选择 Carbon，并在一轮实际回复后登记该接入的验证状态。

从包根目录运行 `python -X utf8 google-acp/verify_acp.py` 可单独检查握手。探针的 `--chat` 使用该原生会话的当前默认模型；验证 Carbon 的实现需要在 `session/new` 和 `session/prompt` 之间加入选模调用。探针的可选 `--probe-session` 会查询本机原生会话列表，其报告应留在测试者的机器上。

```json
{"jsonrpc":"2.0","id":3,"method":"session/set_config_option","params":{"sessionId":"<sessionId>","configId":"model","value":"gemini-4-carbon"}}
```

Google ACP 文档列明了编辑器集成的范围。Google 对消费套餐下包装 `agy -p` 另有说明，托管或商业化场景应选择相应产品授权。[Google ACP](https://antigravity.google/docs/cli/acp/) · [Google FAQ](https://antigravity.google/docs/faq)
