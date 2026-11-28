# Windows 后端 0.8 源码验收

范围为交付方案 B0–B32 和补充交接 P0–P2。验收使用 Windows、本地临时宿主、动态回环端口和隔离的 SQLite/Git 工程。公开接口详见 [协作交付手册](COLLABORATION.md) 和 [导出契约](openapi.json)。

## 实测结果

| 项目 | 测试条件 | 本轮结果 |
|---|---|---|
| 后端回归 | Python 3.12，pytest，含原有业务用例和新增协议、并发与失败恢复用例 | 119 项通过，另有 23 个子测试通过 |
| 前端 HTTP 联调 | windows_flow_client_acceptance.py 将当前 Dart 客户端复制到临时目录，经配对连接实际运行的 0.8 宿主，补全提供方为本地模拟服务 | 流程图、文件补丁和 9 项补全操作通过 |
| 前端补充夹具 | 当前 client/test/plan_f1_f17_test.dart，离线安装已有 Flutter 依赖，临时副本运行 | 13 项通过，覆盖工具补丁、审批、提问、注意力和 Diff 交互 |
| 接口契约 | GET openapi.json 与离线导出对照，再进行 OpenAPI 3.1 验证 | 150 个路径，188 个 HTTP 操作，52 种事件，17 个 MCP 工具 |
| 存量升级 | 对正式库使用 SQLite 只读连接建立一致副本，仅迁移副本 | schema 3 → 5。35 条消息、22 个回合和 92 条审批迁移前后一致。生成 2 份阶段备份，quick_check 返回 ok |
| 故障回退 | 测试库在第二个迁移步骤中创建部分结构后主动抛错 | 原 schema 和审批数据恢复，部分结构消失，原文件可关闭及重新打开 |
| 流式写入 | 500 个含中文、emoji 的文字片段，共 5,000 个 Unicode 码点 | 默认 patch 模式合并为 10 条 delta，消息主表写 1 次。单独验证 live 模式无线性 delta 事件落库，重连收到完整活动正文 |
| 大房间快照 | 1,000 条消息、200 个含 64 KiB 补丁的产物、500 次审批，含 4 个待处理 | v2 快照 22,739 字节，此次生成 11.88 ms |
| 搜索积压 | 5,000 条待索引记录，同时在独立连接做批量索引 | 首次搜索 1.47 ms，结果报告 5,000 条待索引。该轮并发测得最大额外循环延迟 8.67 ms |
| 席位审批 | 已登记测试前缀后连续发出 5 次匹配请求，再发出禁止的强制推送审批请求 | 5 次自动放行，禁止项被拒绝，共新增 0 张人工审批卡。未执行强制推送 |
| 原生 Codex 协议 | 本机已安装的 app-server、临时 CODEX_HOME、合成 MCP 令牌、回环 Responses 服务 | 空闲线程注入后 0 个回合。turn/steer、review/start 和 thread/fork 成功；分叉读取仅含选定回合。3 次 Responses 请求全部由回环服务响应 |
| MCP 身份边界 | 同一 app-server 内创建两个线程，为第二线程更换席位请求的凭据 | 第二个线程的 MCP 握手仍使用进程级令牌；实现保留每席位独立进程、可预热和可配置回收 |
| 通用 ACP | 用配对设备登记并显式启用临时 stdio 运行时，建立新成员并接入实际 transport | 新建会话、公开回复、关闭进程及恢复同一会话 ID 均通过 |

快照和搜索用时是这台主机的一次测量。历史库中的 92 次审批保持原样，规则效果来自独立的重复请求试验。

## 编号和验收入口

| 编号 | 已实现内容 | 验证位置 |
|---|---|---|
| B0 | Windows/Linux CI 定义、升级前只读基线、源码和契约交接 | .github/workflows/backend-tests.yml；Git 入库和远端 CI 留待提交阶段 |
| B1–B5 | 合并 delta、live 重连、单工具补丁、事务回滚、进程错误收尾、分页快照、后台索引 | test_reliability.py、test_collaboration_platform.py、bench_reliability.py |
| B6–B10 | 互评信号、结构化只读工具识别、幂等写入、看板版本、规则审批和表单回包 | test_reliability.py，以及原有 Agy、Codex 和审批用例 |
| B11–B13 | 带备份和回退的类型化迁移、可持久重试的副作用、调度状态与子服务拆分 | test_host_structure.py；覆盖关闭时实际 Git/SQLite 后台工作的等待边界 |
| B14–B16 | 席位预热、冷启动观测、上下文预算、书记员批处理 | 原生协议探针；连续 30 回合在 512 token 估算预算内；6 个书记员节点由至多 2 个成功批次写完，初次调用故障后可恢复 |
| B17–B20 | 主机配置、结构化错误、保留与体积统计、首次询问登录启动 | test_host_structure.py；启动选择使用模拟回调，真实注册表保持原状 |
| B21–B24 | 多工作项的依赖和认领、计划先审、按目标审阅和行内批注、进行中插话 | test_collaboration_platform.py；3 个成员、6 个有依赖的工作项；原生 review/steer 实测 |
| B25–B28 | 按消息分叉、席位 worktree、完成门禁、记忆提案与 ETag | 临时 Git 项目预检和合并、脏目录保护、基线 diff 与不可变附件，门禁通过及被席位规则拒绝两条路径 |
| B29–B32 | 全主机注意力、用量和限额、手动 ACP 注册、按周自动化与观察建议 | HTTP 聚合与作用域测试，真实 stdio 夹具，DST 秋季同一时刻的重复投递保护，观察后启用 auto |

## 本地复验

在仓库根目录的 Windows 开发环境执行以下命令。Flutter 验收脚本使用 FLUTTER_ROOT 或已有的 G:\dev\flutter，依赖须已存入本机 Pub 缓存。原生协议探针只需本机 Codex 可执行文件。

~~~powershell
python -m pip install -e ./agy_acp -e "./server[test]"
python server/export_api.py --check
python -m pytest -q server/tests
python server/tests/bench_reliability.py
python server/tests/windows_flow_client_acceptance.py
python server/tests/windows_native_collaboration_probe.py
~~~

本次交付到工作区源码。正式宿主部署、正式库升级、远端 CI 和实际付费模型推理均未作为本轮验收步骤。上一发布版本的原始验收记录仍在 [0.7 记录](VALIDATION.md)。
