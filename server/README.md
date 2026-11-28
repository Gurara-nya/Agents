# AgentsHost · Windows x64

0.8.0 Windows 后端已加入分段流、审批规则、结构化提问、持久任务队列、看板协作、计划与审阅、分叉和隔离工作树。前端按 capabilities.features 启用各项。交付入口见 [协作接口手册](handoff/COLLABORATION.md)、[OpenAPI](handoff/openapi.json) 和 [本轮验收](handoff/IMPROVEMENT_VALIDATION.md)。


0.7.0 新增逐文件变更、按消息关联的流程图、用量与最近步骤简报，以及 Tab 补全接口。前端审阅与联调用法见 [流程与独立窗口](handoff/FLOW_AND_PROCESS.md)。

0.6.0 使用原 AgentsHost 数据目录和 18820 端口。启动圆桌时按工作目录登记 Codex、Antigravity 的原生项目及成员会话。前端可配置每席模型、思考等级、访问与审批策略，读取结构化正文及可折叠过程。接口与示例见 [桌面项目及 Agent 设置](handoff/DESKTOP_AND_AGENTS.md)、[成员与执行过程](handoff/MEMBERS_AND_PROCESS.md) 和 [完整 OpenAPI](handoff/openapi.json)。


0.3.0 的 Windows 后端可独立交给前端开发者。新建 Git 项目、文件操作、预览、附件和浏览器订阅的接入方法见 [前端交付手册](handoff/FRONTEND_HANDOFF.md)，完整契约见 [OpenAPI](handoff/openapi.json)。从仓库根目录运行 `python server/build_backend.py` 生成独立宿主包和轻量交接包。首次构建前在虚拟环境安装 `./agy_acp`、`./server[test]` 和 PyInstaller。运行 `python server/export_api.py --check` 校验离线契约。

以下为原生工作台与默认 18820 实例的运行说明。


将发行包完整解压到固定目录，双击 **Start Agents.cmd**。它启动 Flutter 前端和独立的 AgentsHost，并为当前 Windows 用户登记登录启动。通知区域的 AgentsHost 图标提供「获取配对码」「打开工作台」「查看诊断日志」「关闭登录启动」和「停止宿主」。首次在前端填写五分钟有效的一次性配对码。已配对客户端重开时自动连接。

## 第一次使用

1. 确认本机安装 Git、官方 Codex CLI 和 Antigravity CLI，并已按各自原生流程登录。工作台使用当前用户的安装和权限；发行包自带 Python 运行时、原生界面及服务依赖。
2. 点击左栏的「主机管理」，在「运行环境」内选择本机 Git 项目，返回后点「专题圆桌」旁的加号邀请角色。每个项目可以有多张桌，共享同一工作树。
3. 「会话目录」按厂商列出本机原生会话。在原端结束操作后，可移交给同项目未绑定的角色。旧会话保留原 ID，「圆桌角色 → 查看原生历史」可以挑选原话上桌。
4. 点名、各自作答、互评或接力时，前端显示每个实际回合。普通成员默认可编辑工作区。需限制某个席位时，在成员设置中选择只读。审批卡展示请求所属角色、命令或变更和目录。关闭前端后，宿主会继续运行，待处理的审批可以在重新连接后响应。
5. 书记员默认使用独立的 `gpt-6-luna` 会话。节点按同一时间锚点对齐。模型失败时，在纪要页查看原因并重试。复制纪要获取主机保存的完整 Markdown。

## 运行架构

```text
Windows Flutter 客户端
         │ 设备令牌 · HTTP / WebSocket
         ▼
AgentsHost（当前用户登录会话，127.0.0.1:18820）
  ├─ 主机目录、移交、角色权限与进程生命周期
  ├─ 圆桌调度 → 持久队列 → 每张桌每位成员至多一个活动回合
  ├─ Codex app-server ── Astra / Sol / Luna，各自独立线程与进程
  ├─ agy acp --process-per-session --sandbox ── Carbon
  ├─ /mcp ── 每个成员独立身份，读写本桌、发送与引用公开消息
  └─ SQLite WAL、跟踪面板、双轨纪要、差异及事件序号
```

- 宿主通过独立标准输入输出连接官方进程。Windows Job Object 约束宿主创建的子进程树。停止角色只影响对应的受管实例。本机目录与受管会话分别记录，外部状态不可核实时显示「外部状态未知」。
- 设备凭据保存在 Windows Credential Manager，宿主只保存其哈希。每个角色有单独的本机 MCP 凭据。Codex 仅预授权该成员的圆桌工具；操作系统命令、额外权限及项目写入沿用原生策略。
- 权威数据在 `%LOCALAPPDATA%\AgentsHost\rooms.sqlite3`。可读镜像在 `exports`，诊断日志在 `host.log`。在停止宿主后可以复制整个数据目录。启动时自动扩展旧原型数据库。
- 消息与指定收件人的投递原子入库。客户端从带序号的快照续接 WebSocket。异常退出后，宿主核对已发出的原生回合；缺少完成凭据的操作显示「待核对」。失去原生连接的旧审批会过期。恢复 Agy 会话时重新应用模型与模式。
- 默认探测官方 CLI 的安装路径。也可通过当前用户环境变量 `AGENTS_CODEX_EXE`、`AGENTS_AGY_EXE` 指定官方可执行文件的绝对路径。主机管理页显示实际路径与版本。测试其他本机实例时，可使用 `agents_client.exe --host=http://127.0.0.1:端口/`。
- 登录启动项位于当前用户的 Windows Run 注册表项。移动发行目录后重新运行启动入口即可更新路径。命令行也支持 `AgentsHost.exe enable-startup`、`disable-startup`，以及 `serve --no-tray --data-dir <目录> --port <端口>`。

## 源码运行与验收

在仓库根目录使用 Python 3.12，通过虚拟环境安装两个本地包。

```powershell
python -m pip install -e ./agy_acp -e ./server
python server/agents_host.py serve
python -m unittest discover -s server/tests -v
```

设置好 Flutter 与 Visual Studio C++ 工具链后，用独立构建目录生成发行包。源码模式的前端从 `client` 运行 `flutter run -d windows`。

```powershell
python -m pip install pyinstaller
python server/build_windows.py
python server/tests/windows_acceptance.py
python server/tests/live_peer_tools.py
python server/tests/windows_ui.py
```

后三项使用真实模型额度，在临时 Git 项目和新建会话里执行。运行时测试用到的厂商会话会出现在原生历史中。发行包中的 `API.md` 提供接口契约，`WINDOWS_VALIDATION.md` 提供对应运行文件的实测记录。源码契约位于 `client/docs/API.md`。

## 后端文件接口验收

普通后端测试使用 `python -m unittest discover -s server/tests -v`。若要在 Windows 上复现独立发行包的 Office、PDF 与浏览器验收，安装开发依赖 `python -m pip install "./server[test,acceptance]"`，保留 0.2.0 基线 ZIP，运行 `python server/tests/windows_files_acceptance.py`。该脚本在临时目录验证数据迁移，使用 Edge 或 Chrome 的独立临时配置测试跨源 fetch、WebSocket 和视频播放器。第三方文档生成器、浏览器驱动和视频编码器是验收工具。
