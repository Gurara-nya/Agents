# AgentsHost 0.7.0 · Windows 验收记录

2026 年 11 月 28 日在 Windows x64 主机 WIN-DEV 上完成。正式宿主使用原数据库 `%LOCALAPPDATA%\AgentsHost\rooms.sqlite3` 和 `127.0.0.1:18820`。

| 验收项 | 实际观察 |
|---|---|
| 流程图与历史迁移 | 在正式数据库副本上两次打开，新旧消息 ID 均可沿用。11 条用户根消息都具有 meta.mode。11 张轮次流程图返回 17 条关系边，3 条带历史交接证据。重复交接、排队节点、分页和返回用户的边均有自动测试 |
| 文件与公开过程 | 测试覆盖多文件新增/删除/重命名、中文和带空格路径、Git 八进制引号路径、二进制与截断差异、同一项的重复通知、提案、整轮快照和撤销改动。命令、路径、退出码、原生用量和最近步骤均从公开字段读取。emoji 跨页续读和旧文本代数冲突通过 |
| Tab 补全 | 已打包的 EXE 依次通过 OpenAI、OpenAI 兼容、Gemini 和 Ollama 的回环模拟上游。每种配置均验证模型列表、连接测试和预测，共 4 次测试预测、4 次缓存命中。已测设置掩码、统计与重置。保存新目的地后旧密钥不会被选用。相同预测共享调用，新草稿取消同一编辑器内旧请求，独立设备和编辑器互不取消 |
| Flutter 与实际 HTTP | 临时复制用户当前的客户端源码，直接用 Flutter RemoteBackend 向配对宿主发起真实 HTTP 请求。Dart 模型正确解析 fanout、逐文件改动和命令。9 个补全操作通过，测试凭据与模型均在隔离目录/回环服务 |
| Windows 客户端审阅 | Flutter analyze 通过。使用当前源码完成 Windows x64 Release 编译。原样运行现有 Flutter 测试为 26 项通过、2 项失败。分别为时间线折叠点击未命中与流程详情审批标题断言，详见 [前端审阅记录](FLOW_AND_PROCESS.md) |
| 原生项目与设置回归 | 在隔离的用户资料目录建立真实 Codex、Antigravity 项目，核验稳定的席位 ID、模型选项、工作区/审批设置与批量目录核对。Codex 切回旧目录后恢复了原会话 ID。该项通过配置回读验证，无需模型生成 |
| 平台与契约 | 67 项后端自动测试通过，离线/在线 OpenAPI 3.1 一致，包含 135 个 HTTP 操作。JavaScript SDK 语法和相关 Python 语法及未定义名称检查通过。发行 EXE 的空库冒烟测试完成配对、文件预览、附件和本地 Git 提交 |
| 正式部署 | 切换前备份并核验 SQLite，确认没有进行中/排队工作、待审批项或纪要作业。切换后数据库 quick_check 返回 ok，27 条消息、11 轮、4 个原生绑定、1 个配对设备均保留。四个席位均为 ready。18820 与 18821 范围内仅有一个监听，健康接口报告 0.7.0 |

## 复查

```powershell
python -m unittest discover -s server/tests -q
python server/tests/windows_flow_client_acceptance.py
python server/tests/windows_desktop_settings_acceptance.py
python server/export_api.py --check
node --check server/handoff/agents-client.mjs
```

跨语言测试复制当前 Flutter 客户端至临时目录，使用已安装 SDK 及离线依赖。云端补全协议使用本机模拟服务验证，正式实例没有配置或调用用户的云端补全密钥。

## 被测发行物

- AgentsHost.exe 的 SHA-256 为 `8ab9995d8867c1691de5a70fa62cbff498bebd4106f5c43dd705cb2d66a19c2b`。
- 186 个运行文件的整体 SHA-256 指纹为 `f15c6f26f8c529878907bec0491d58f28327e7c329f887a3fc6025162dd276e6`。发布脚本校验指纹后将此记录附入后端包及前端交付包。
