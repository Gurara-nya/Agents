# AgentsHost · Windows 和 Ubuntu x64

1.20.0 支持按配对码匹配主机。在「主机设置 → 远程访问」设置主机 ID，每台电脑各用一个，也可以使用自动编号。App 和网页首次验证转发密钥后，输入配对码即可连接。转发服务器也要更新到 1.20。详见[远程访问](REMOTE_ACCESS.md)。

在「检查主机更新」中点击「下载更新」，主机会先校验大小和 SHA-256，再通过浏览器保存本机对应的 MSI 或 DEB。Ubuntu 无桌面环境运行 `agents-host check-update --download`，安装包会保存到当前目录。等任务结束后再升级。

1.14.0 增加主机更新检查。在 Windows 托盘中选择「检查主机更新」，或打开「主机设置」并点击同名按钮。Ubuntu 运行 `agents-host check-update`，主机服务停止时也可以检查。已启用并核对证书指纹的转发服务器优先，其它情况下可从 GitHub 的稳定主机发行版查询。结果包含当前版本、来源和本平台的发布版本；有更新时显示安装包名称。

1.13.0 增加 Ubuntu Server 安装包和无桌面管理命令。主机把缺失的工作目录、当前账号不可见的 Codex 会话列入对应圆桌的待处理事项。恢复目录或切换回拥有会话的账号后，在该圆桌菜单点击「提前启动成员（第一次回复更快）」即可复查。

1.12.0 起转发服务器同时是更新服务器：`agents_relay.py publish` 发布安装包，客户端从 `/updates/v1/` 检查和下载（不需要转发密钥，证书照样按指纹固定）；`bootstrap` 里的 `updates` 告诉本机客户端去哪里检查。

1.11.0 让远处的客户端（经转发服务器、手机）用得更顺：1 KB 以上的 JSON 和文本按 gzip 压缩；GET 响应带内容摘要，客户端带着摘要再问时没变就回 304、不重传正文；聊天快照里带过程卡片的消息不再附带工具调用原始输出；bootstrap 一并返回主机信息和能力声明。实测打开一个 70 条消息的圆桌，传输量从 657 KB 降到 62 KB，再次打开且没变时为 0。主机侧转发连接池从 4 条增加到 6 条。

1.10.0 新增**多台电脑共用一台转发服务器**的远程访问：服务器上运行单文件程序 `agents_relay.py`（随主机一起发布，主机设置页可下载），每台电脑在安装向导第二页填服务器地址、端口和转发密钥，主机自动连上并断线重连；客户端从在线主机列表里选。还新增「主机设置」页（托盘菜单或开始菜单打开，只限本机）：转发状态与设置、配对码、已配对设备。见 [REMOTE_ACCESS.md](REMOTE_ACCESS.md)。

1.9.0 新增项目文件模糊搜索（`GET /api/v1/projects/{id}/files/search`，能力位 `files.search`，见[前端手册](handoff/FRONTEND_HANDOFF.md#项目文件搜索主机-19能力位-filessearch)），客户端的输入框路径补全与快速打开用它。1.5.0 起支持 DeepSeek Harness 原生席位。模型、思考强度和实际生效的权限由本机 Harness 回读。[DeepSeek Harness 配置](handoff/DEEPSEEK_HARNESS.md)

## 安装与部署

### Ubuntu Server

Ubuntu 24.04 和 26.04（amd64）从[主机 1.20.0 发行页](https://github.com/Gurara-nya/Agents/releases/tag/host-v1.20.0)下载 `agents-host_1.20.0_amd64.deb` 和同名 `.sha256`。在下载目录中，用将来运行模型 CLI 的普通用户执行：

```bash
sha256sum -c agents-host_1.20.0_amd64.deb.sha256
sudo apt install ./agents-host_1.20.0_amd64.deb
systemctl --user daemon-reload
systemctl --user enable --now agents-host.service
agents-host pair
```

主机监听 `127.0.0.1:18820`。`agents-host pair` 会签发一个五分钟有效的一次性配对码，`agents-host diagnose` 显示服务和厂商 CLI 的状态。在无人值守的服务器上执行 `sudo loginctl enable-linger "$USER"`，服务即可在开机后启动并在退出 SSH 后继续运行。日志可用 `journalctl --user -u agents-host` 查看。

远程客户端可沿用[转发服务器](REMOTE_ACCESS.md)。在 Ubuntu 上运行 `agents-host settings` 取得本机设置页地址。在自己的电脑执行 `ssh -N -L 18821:127.0.0.1:18820 用户@服务器`，再在本机浏览器打开该地址，把端口改为 `18821` 并保留 `#key=` 及后面的内容。在页面里配置转发服务器后，手机或桌面客户端选择「经转发服务器」并配对。

把项目放在运行主机的 Ubuntu 用户可访问的目录。需要哪种模型席位，就以该用户安装、登录对应 CLI。自定义安装可在 `~/.config/agents-host/environment` 写入 `AGENTS_CODEX_EXE`、`AGENTS_AGY_EXE`、`AGENTS_AGY_DESKTOP_SERVER` 或 `AGENTS_DSH_EXE` 的绝对路径，每行一项，修改后执行 `systemctl --user restart agents-host`。Windows 1.12 客户端如果要在 `/` 或与默认目录仅大小写不同的位置创建项目，请使用「完整路径」输入框。

数据默认保存在 `$XDG_DATA_HOME/agents-host`，未设置时为 `~/.local/share/agents-host`，目录权限为 `0700`。升级前等当前回合结束，执行 `systemctl --user stop agents-host`，备份整个数据目录，再安装新 `.deb`、运行 `systemctl --user daemon-reload` 和 `systemctl --user start agents-host`。原设备配对和圆桌历史会沿用。移除程序时先 `systemctl --user disable --now agents-host`，再 `sudo apt remove agents-host`。

### Windows x64

**给普通用户发 MSI 即可。** 双击 `agents-host-1.20.0-windows-x64.msi`，选择本机端口和是否登录自启动。向导按当前 Windows 用户安装，默认目录为 `%LOCALAPPDATA%\Programs\AgentsHost`。完成时勾选启动，看到服务返回的版本和连接地址后，在通知区域右键 AgentsHost 获取五分钟有效的六位配对码。默认地址为 `http://127.0.0.1:18820`。

| 日常操作 | 入口 |
| --- | --- |
| 启动、确认能否连接 | 开始菜单 → AgentsHost → 启动 AgentsHost |
| 远程访问、配对码、已配对设备 | 右键托盘图标「主机设置（远程访问、设备）…」，或开始菜单 → AgentsHost → 主机设置。见 [REMOTE_ACCESS.md](REMOTE_ACCESS.md) |
| 检查模型环境 | 开始菜单 → AgentsHost → 环境诊断。使用 Codex 的成员需要本机 Codex CLI 及登录，使用 Antigravity 的成员需要桌面版、agy CLI 及登录 |
| 换端口、修改登录启动或修复程序 | 先右键任务栏右下角的 AgentsHost 图标选「停止主机」，再打开同版本 MSI，修改选项并点「安装」 |
| 从便携版迁移 | 等任务完成，在旧版托盘菜单里关闭登录启动并停止旧主机，再安装 MSI。标准数据目录中的历史和配对自动沿用 |
| 升级、备份和卸载 | 「停止主机」后可备份 `%LOCALAPPDATA%\AgentsHost`，运行新版 MSI 即可升级。Windows「已安装的应用」提供卸载入口，圆桌、附件和配对数据保留 |

开始菜单里的「使用指南」也提供厂商的安装和登录入口。[Codex CLI](https://developers.openai.com/codex/cli/) · [Antigravity 入门指南](https://antigravity.google/docs/cli/tutorial/)

### 脚本部署

将 MSI、同名的 `.sha256` 和 `Install-AgentsHost.ps1` 放在同一目录。直接运行脚本会打开同一个中文向导。以下命令可用于批量安装，日志位置会输出到终端。静默安装完成后，用户可以从开始菜单启动。也可以在当前登录会话中执行最后一行来启动并检查服务。

```powershell
.\Install-AgentsHost.ps1 -Quiet -Port 18820 -StartAtLogon On
# 多个 MSI 共存时，用 -Package 指定文件
.\Install-AgentsHost.ps1 -Package '.\agents-host-1.20.0-windows-x64.msi' -Quiet -StartAtLogon Off
& "$env:LOCALAPPDATA\Programs\AgentsHost\AgentsHost.exe" start --port 18820
```

在限制 PowerShell 脚本的电脑上，双击 MSI 即可打开向导。静默部署可直接运行 `msiexec /i "agents-host-1.20.0-windows-x64.msi" /qn /norestart HOSTPORT=18820 AUTOSTART=1`。首次安装默认关闭登录启动，升级时沿用已保存的端口和登录启动选项。[Windows Installer 命令行参考](https://learn.microsoft.com/windows-server/administration/windows-commands/msiexec)

后端只监听本机回环地址。使用者在自己的电脑上安装、运行和配对。要从外面连回来，在「主机设置」里开启经你自己服务器的转发（[REMOTE_ACCESS.md](REMOTE_ACCESS.md)）；命令行 `AgentsHost.exe settings --port <端口>` 也能打开设置页。

### 制作发行包

在 Windows x64 上使用 **64 位 CPython 3.12**。从仓库根目录运行以下命令即可生成 `dist/` 下的 MSI、SHA-256 和部署脚本。这条构建路径使用系统自带的 Windows Installer 和 Python 3.12 的 MSI 构建库，无需 Flutter。

```powershell
python -m pip install ./agy_acp "./server[test]" pyinstaller
python server/build_backend.py --installer-only
```

Ubuntu 安装包在 Ubuntu 24.04 amd64 上构建。安装上述 Python 依赖和 PyInstaller 后运行 `python server/build_ubuntu.py`。GitHub Actions 的 **Release AgentsHost for Windows and Ubuntu** 会构建两种安装包并完成安装验收。推送与后端版本相符的 `host-vX.Y.Z` 标签触发发布。

## 版本记录

1.10.0 新增转发服务器（`room_server/relay/agents_relay.py`，部署到用户自己的 Linux 服务器）和主机侧的连接器 `room_server/relay_link.py`：主机用数据目录 `relay/identity.json` 里的主机编号和主机密钥登记，保持一条控制连接和 6 条空闲数据连接（1.10 为 4 条），被分配的数据连接接到本机回环端口；证书按 SHA-256 指纹固定（安装时填写或第一次连上时记住，变化即停止），断线按 2–60 秒退避重连。安装向导第二页的转发设置写到 `HKCU\Software\AgentsWorkbench\AgentsHost` 的 `Relay*` 值（`installer_config.py`），只用于默认数据目录的主机，按配置变化应用一次，「主机设置」里的修改会写回。本机「主机设置」页（`/host-settings`）只接受这台电脑、不经代理的请求，JSON 调用另需每次启动随机生成、写在数据目录 `settings-page.json` 里的密钥。经转发来的请求 Host 为 `relay.invalid` 并带 `X-Forwarded-For`：不算本机请求，不能访问设置页、`/mcp` 和「打开文件所在位置」。客户端 API 和能力位不变。

1.2.0 新增 `GET /api/v1/host/directories`（能力位 `host.directories`）：手机、另一台电脑等远程设备可以浏览主机上的文件夹，选择要打开的项目、新项目放在哪里，或成员的工作目录。只列文件夹、不列文件；隐藏和系统文件夹默认不显示；不浏览网络共享路径；空路径返回主目录、桌面、文档、下载、默认项目目录、已打开的项目和磁盘。

1.2.0 还新增成员之间的点名往来（能力位 `members.calls`，见 [MEMBER_CALLS.md](handoff/MEMBER_CALLS.md)）：对话模式（点名、各自作答）里成员可以用 `send_message` 的 `intent`（`talk` 交流 / `challenge` 质疑 / `ask` 求助）点名其他成员，被点名者的回复交回发起者，质疑和求助时再唤醒发起者跟进一次，结论交回最初的提问人；各自作答不再限制只能回复用户；每轮成员之间最多点名 32 次。消息 `meta` 新增 `call`、`callReply`、`callFollowUp`，流程图投递边新增可选的 `call`；人工席位的交付块支持 `intent:` 一行。

1.1.0 讨论和接力不再限轮数、不再限回合时长：讨论在分歧处理完、各方表示可以收敛或一轮没有新进展时由主持人裁决（只留 10 轮防死循环保护），某阶段全员失败先自动重来一次，仍失败可「重试本阶段」（`POST /rooms/{id}/relay` 的 `retry`）。圆桌自带工具不再弹原生审批；「完全访问」改为不限目录且不再逐项询问；agy 报网络中断时自动重试，不再把报错当成发言；讨论回合的卡片不再显示交给 system。

1.0.0 正式版：主机与客户端统一为 1.0.0，接口（API v1）与能力位和 0.11.0 相同，可直接升级。

0.11.0 新增人工席位（vendor `manual`，能力位 `members.manualSeat`）：没有模型的成员，轮到它时主机把交给它的内容和前文整理成 Markdown，由用户转交外部助手后粘贴回复；回复里的交付块、任务报告块和讨论块分别用于交接、向指挥者报告只读任务和记入讨论台账。等待中的席位不占并行名额，进入「待处理」，主机重启后重新等待。用法与接口见 [人工席位手册](handoff/MANUAL_SEAT.md)。

0.10.0 新增圆桌讨论协议（立论 → 质询 → 答辩 → 裁决，能力位 `discussion.debate`），设计见仓库根目录的 [DISCUSSION_DESIGN.md](../DISCUSSION_DESIGN.md)；安装向导、托盘菜单和诊断提示统一说法。

0.8.0 Windows 后端已加入分段流、审批规则、结构化提问、持久任务队列、看板协作、计划与审阅、分叉和隔离工作树。前端按 capabilities.features 启用各项。交付入口见 [协作接口手册](handoff/COLLABORATION.md)、[OpenAPI](handoff/openapi.json) 和 [本轮验收](handoff/IMPROVEMENT_VALIDATION.md)。


0.7.0 新增逐文件变更、按消息关联的流程图、用量与最近步骤简报，以及 Tab 补全接口。前端审阅与联调用法见 [流程与独立窗口](handoff/FLOW_AND_PROCESS.md)。

0.6.0 使用原 AgentsHost 数据目录和 18820 端口。启动圆桌时按工作目录登记 Codex、Antigravity 的原生项目及成员会话。前端可配置每席模型、思考等级、访问与审批策略，读取结构化正文及可折叠过程。接口与示例见 [桌面项目及 Agent 设置](handoff/DESKTOP_AND_AGENTS.md)、[成员与执行过程](handoff/MEMBERS_AND_PROCESS.md) 和 [完整 OpenAPI](handoff/openapi.json)。


0.3.0 的 Windows 后端可独立交给前端开发者。新建 Git 项目、文件操作、预览、附件和浏览器订阅的接入方法见 [前端交付手册](handoff/FRONTEND_HANDOFF.md)，完整契约见 [OpenAPI](handoff/openapi.json)。从仓库根目录运行 `python server/build_backend.py` 生成独立宿主包和轻量交接包。首次构建前在虚拟环境安装 `./agy_acp`、`./server[test]` 和 PyInstaller。运行 `python server/export_api.py --check` 校验离线契约。

以下为原生工作台与默认 18820 实例的运行说明。


使用前后端一体的旧便携包时，将它完整解压到固定目录，双击 **Start Agents.cmd**。它启动 Flutter 前端和独立的 AgentsHost，首次会询问是否启用登录启动。通知区域的 AgentsHost 图标提供「打开 Agents」「获取配对码」「查看运行日志」「登录 Windows 时自动启动 / 不再自动启动」和「停止主机」。首次在前端填写五分钟有效的一次性配对码。已配对客户端重开时自动连接。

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
- 权威数据在 `%LOCALAPPDATA%\AgentsHost\rooms.sqlite3`。可读镜像在 `exports`，诊断日志在 `host.log`。「停止主机」后可以复制整个数据目录。启动时自动扩展旧原型数据库。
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
