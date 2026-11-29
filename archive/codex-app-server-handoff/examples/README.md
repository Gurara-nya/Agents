# 样例索引与实测记录

2026-11-27 在 Windows 的独立空目录里运行官方 Codex App Server。Astra 和 Sol 各自选用对应的 `gpt-6.2-*` 型号。人工构造的数据在文件名中标出 `synthetic`。

| 文件 | 来源 | 可核验的内容 |
| --- | --- | --- |
| [capabilities.json](capabilities.json) | 实测，选取两条目录记录 | 两个模型的 ID、输入类型、推理强度选项和目录默认值。 |
| [sol-first.jsonl](sol-first.jsonl) | 实测 | 新建持久 Sol 线程，首次提示中给出 `ORBIT-73`。实际回复 `RECORDED`，记录流式分片和完整 item。 |
| [sol-resume.jsonl](sol-resume.jsonl) | 实测 | 重启 App Server 后恢复原线程。新提示中没有编号，实际回复 `ORBIT-73`。恢复连接时先出现上一轮的用量通知。 |
| [astra-first.jsonl](astra-first.jsonl) | 实测 | 独立临时线程选择 Astra，实际回复 `ASTRA-OK`。此轮的 `turn/started` 通知先于 `turn/start` 方法响应。 |
| [history-read.json](history-read.json) | 实测，业务字段投影 | 又一次启动独立 App Server，对持久 Sol 线程调用 `thread/read` 并设置 `includeTurns:true`，读回两个完成回合和各自的最终回答。 |
| [interrupted.jsonl](interrupted.jsonl) | 实测 | 在另一个临时 Sol 线程收到回合 ID 后立即请求中断，`turn/completed` 返回 `interrupted`。 |
| [rpc-error.jsonl](rpc-error.jsonl) | 实测 | 对无效线程 ID 发出只读 RPC，收到与请求 ID 对应的错误码和错误文本。 |
| [approval.synthetic.jsonl](approval.synthetic.jsonl) | 按 Schema 构造 | 服务端向客户端请求运行一条命令，客户端按同一请求 ID 拒绝。用于审批 UI 对接。 |
| [failed.synthetic.jsonl](failed.synthetic.jsonl) | 按协议构造的事件投影 | 收到过程消息后服务端报告失败，最终状态为 `failed`，业务层 `finalText` 应为 `null`。 |

JSONL 中每行的 `from` 和 `frame` 是本包为阅读而加的外层。实际发给 App Server 的是 `frame` 中的对象。实测文件保留所选事件的原始先后、文本分片、回复和状态。原生 ID 已作一致替换，绝对目录统一表示为 `<PROJECT_DIR>`。握手、线程、回合和 item 结果仅保留相关字段，省略的字段须从当前 Schema 阅读，不能从样例推定为空。模型用量是当时运行的快照。

在包根目录运行以下命令可重放两种异常终态。两条命令都应输出对应状态并返回退出码 1。命令审批和 RPC 错误文件是独立收发帧，适合交给传输层或 UI 测试。

```powershell
python -X utf8 codex_probe.py replay examples/interrupted.jsonl
python -X utf8 codex_probe.py replay examples/failed.synthetic.jsonl
```

包中只含专门编写的测试提示。应用专属 OAuth、真实交互审批、图像输入、文件修改、跨厂商消息和 macOS/Linux 运行未做本轮端到端验证。
