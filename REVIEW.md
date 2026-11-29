# 项目评审与后续计划

2026-11-29 · 对象：宿主 AgentsHost 0.9.0、桌面客户端 0.6.0、指挥者（`orchestrator/` 与 `server/room_server/orchestrator/`）。上一版评审（11-27）见 [archive/REVIEW.md](archive/REVIEW.md)。

## 结论

**功能做得快，工程设计也扎实，但交付流程跟不上开发速度。** 三天里，项目从一份设计草案做到了带指挥者的宿主 0.9 和客户端 0.6。可靠性、安全边界和前后端兼容的设计都经得起推敲，测试也全部通过。最大的风险在流程上，不在代码里：
- 0.8 之后的工作都没有提交到 git；
- 核心功能指挥者还没有用真实模型跑过一次完整流程；
- 发版流水线还按 0.2 时代的文件名和打包方式在走。

## 现状

| 部分 | 规模 | 本次实测 |
| --- | --- | --- |
| 宿主 `server/room_server` | 106 个模块，约 2.9 万行 Python。其中指挥者子包 16 个模块，约 4.2k 行 | pytest 149 项通过，另有 33 个子测试通过；OpenAPI 导出与仓库一致 |
| 指挥者参考引擎 `orchestrator/reference` | 约 1.3k 行，只用标准库 | 19 项通过 |
| 客户端 `client/lib` | 89 个文件，约 6.3 万行 Dart。其中演示后端 `mock_*.dart` 约 8.9k 行 | `flutter analyze` 无问题，78 项测试通过 |
| 接口契约 | OpenAPI 3.1：170 个路径、209 个操作、64 种 WebSocket 事件、17 个成员 MCP 工具 | — |

上表是归档整理前后各跑一次的结果，两次一致。

## 做得好的，继续保持

- **可靠性设计一以贯之。** 消息与投递在同一事务入库，`clientMessageId` 去重。结果不明的回合标为“待核对”，不自动重发。资源用 ETag，任务操作带 attempt。迁移有阶段备份，失败时自动回退。
- **安全边界清楚。** 宿主只监听回环地址，并校验 Host 和 Origin。设备令牌存在 Windows 凭据管理器，宿主只存哈希。每个席位有独立的 MCP 凭据。指挥者只能收紧权限、不能放宽，命令授权按 argv 和工作目录精确绑定。
- **前后端解耦。** 新能力通过 `capabilities.features` 协商，字段只增不改，旧客户端一直可用。`openapi.json` 从宿主契约生成，CI 用 `export_api.py --check` 校验。
- **上一轮评审的结构问题基本已解决。** WebSocket 改为事件驱动；调度器拆成投递队列、回合执行、提示词、讨论状态机、审批和书记员几个模块；存储改为类型化表加版本化迁移；收敛改为结构化信号；MCP 写入做了幂等。
- **交付可追溯。** 每轮都有方案、验收标准和验收记录，决策写在文档里，见 `archive/delivery-*` 和 `server/handoff/*VALIDATION.md`。

## 问题，按风险排序

### P0：先处理

1. **工作没有入库。**
   - 本次整理之前，已跟踪文件中有 165 个改动未提交，约 +2.6 万 / −1.6 万行；另有 27 处新文件或目录未跟踪，包括整个 `server/room_server/orchestrator/`、`server/installer/` 和客户端的 `ui/members/`、`ui/orchestrator/`。
   - 仓库只有 2 个提交，最新的一个也没有推送（`main` 领先 `origin/main` 1 个提交）。
   - 后果：一次误操作或磁盘故障就会丢掉两天的工作；CI 也没有在这些代码上跑过。0.8 验收里 B0 的“Git 入库和远端 CI 留待提交阶段”至今没有完成。
2. **核心功能没有经过真实模型的端到端验证。**
   - 指挥者的测试由协议替身驱动。`server/handoff/ORCHESTRATOR_HANDOFF.md` 写明，在线账号与客户端的真机联调“需在发布环境另行验收”。
   - `server/tests/windows_*.py`、`live_*.py` 这些真机脚本，没有一个覆盖指挥者。
   - 客户端 78 项测试都跑在 MockBackend 上。唯一连真实宿主的 `client/integration_test/windows_host_test.dart` 是 0.2 时代写的。
3. **CI 与发版有三处断点。**
   - `.github/workflows/client-ci.yml` 的打包冒烟写死了 `dist/agents-client-0.2.0-windows-x64.zip`。客户端已经是 0.6.0，推送后这一步会因为找不到文件而失败。
   - `release-client.yml` 的 Windows 任务调用 `server/build_windows.py`，产出以宿主版本命名的“客户端 + 宿主”一体包。这和“前后端独立发行、宿主用 MSI 分发”的做法不一致；独立的客户端 ZIP 目前只能在本地构建。
   - `server/tests/windows_acceptance.py` 和 `windows_ui.py --release-host` 写死了 0.2.0 一体包，验的是旧版本。

### 产品边界：扩大分发之前

4. **使用条款需要重新核对。**
   - 首版设计（[archive/DESIGN.md](archive/DESIGN.md)“两个官方接入点”一节）指出：ACP 文档明示的是编辑器集成，对外提供多人服务、或把跨厂商自主调度作为后台服务，需要单独核对授权。Codex 交接包也提醒，App Server 原生登录有用途限制。
   - 项目现在正朝这几个方向走：README 写的是把 MSI“发给使用者”，并提供批量部署；指挥者本身就是跨厂商的自主调度；定时自动化的 `orchestrate_observe` 模式会在后台按周触发运行。
   - 建议：扩大分发或默认开启定时指挥之前，对照 OpenAI 和 Google 当前的条款确认一遍，并把结论写成文档。

### P1：可维护性

5. **契约靠手写同步，演示后端相当于第二份实现。**
   - Dart 侧的 `models.dart`（约 3.5k 行）和 `orchestrator_models.dart`（约 1.9k 行）都是手写解析。
   - `mock_*.dart` 完整模拟了宿主语义。每加一个接口，要同步改四处：宿主、OpenAPI、Dart 模型、Mock。
   - 已有 F21 的 JSON 夹具测试和 0.7 的 HTTP 联调夹具。但 0.9 的指挥者和成员页只有手写 JSON 的测试，Mock 的行为与真实宿主是否一致，也没有自动校验。
6. **文件过大。**
   - 客户端：`mock_backend.dart` 3.5k 行、`models.dart` 3.5k、`composer.dart` 2.4k、`flow_graph.dart` 2.3k、`orchestrator_console.dart` 2.1k、`member_admin.dart` 1.9k。
   - 宿主：`contract.py` 1.2k 行、`process_trace.py` 1.0k。
   - 越晚拆分，成本越高。
7. **废弃字段与过时文档。**
   - `writeLockHeld`、`restrictedByWriteLock` 仍在宿主契约和客户端模型里（11-29 交付方案的遗留项）。
   - `client/docs/API.md` 还在描述写锁接口，却仍被 `build_windows.py` 打进一体包。
   - `server/README.md` 的版本记录缺 0.9.0。
   - `CLIENT_DESIGN.md` 开头仍写“以 0.2.0 为准”，“代码结构”一节还说 RemoteBackend“主机服务实现后即可联调”。
8. **接口文档按版本分散。** 当前接口散在 12 份按版本写的交接手册、`orchestrator/CONTRACT.md` 和 911 KB 的 `openapi.json` 里，新人得按版本顺序读。根 README 已经加了按版本的索引，但还缺一份按功能组织的“当前接口导读”。

### P2：分发与平台

9. **安装包没有签名。** 构建脚本里没有代码签名步骤。MSI 和 `agents_client.exe` 发到别的电脑上会触发 SmartScreen 警告。
10. **Linux 客户端停在 0.1.0。** `client/linux/` 工程和发版工作流里的 Ubuntu 任务都还在，但最近一次出包是 0.1.0。系统托盘、单实例只在 Windows runner 实现，Linux 现在能不能用没有验证过。
11. **CI 的 Flutter 版本没有固定。** `client-ci.yml` 只写了 `channel: stable`，`release-client.yml` 固定 3.50.1，两边可能用到不同版本。

## 后续工作

功能面已经很宽：行内补全、看板、双轨纪要、计划与审阅、工作树、记忆、用量、定时自动化，再加上指挥者。其中大部分只在替身或演示后端上验证过。**建议下一阶段暂停新功能，先把已有的跑通、发出去。**

| 顺序 | 内容 | 验收 |
| --- | --- | --- |
| 1. 入库 | 按模块拆分提交当前改动（宿主 0.9 与指挥者、MSI 安装器、客户端 0.4–0.6、文档与归档）并推送；顺手修好 `client-ci.yml` 写死的版本号，改为从 `pubspec.yaml` 读取 | `origin/main` 与本地一致；Backend tests 和 Client CI 两个工作流全绿 |
| 2. 真机验收 | 参照 `windows_acceptance.py` 用临时 Git 仓库的做法，新增指挥者真机脚本：编译安排 → 按 `checkIds` 确认 → 两位成员派单 → `run_check` → 收尾。再用客户端 0.6 连宿主 0.9 手动走一遍 | 一次真实模型的完整 Run，记录写进 `server/handoff/` |
| 3. 发版对齐 | `release-client.yml` 改用 `client/scripts/build_windows_x64.py`；真机脚本改用当前版本的宿主包或 MSI 安装结果；决定 Linux 是否继续支持；评估代码签名 | 推送 `host-v0.9.0`、`client-v0.6.0` 两个标签，各自产出正确的发行物 |
| 4. 契约与清理 | 用宿主录制的真实响应同时测试 RemoteBackend 的解析和 Mock 的行为（或从 OpenAPI 生成 Dart 模型）；确认旧客户端不再读取后删除废弃字段；`client/docs/API.md` 改为指向交接手册的索引；补上 0.9.0 版本记录；拆分最大的几个文件 | 一致性测试进 CI；`writeLockHeld` 从契约中移除 |
| 5. 产品边界 | 核对使用条款（第 4 条）；决定定时自动化的默认值；在安装向导里写清使用范围 | 有一页记录结论的文档 |

**顺带验证产品本身：用指挥者来执行下一轮交付。** 过去几轮都是手工把 `delivery-*` 方案粘贴给各个 agent，这正是指挥者要替代的工作。挑第 4 步里风险低的任务（例如清理废弃字段、拆文件），在隔离工作树里交给指挥者跑。这既是第 2 步需要的真实模型验收，也是最直接的产品反馈。
