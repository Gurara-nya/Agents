# Agents · 多 AI 圆桌工作台

把 Codex、Antigravity、DeepSeek Harness 和人工成员放在同一张项目圆桌上。你可以让一位成员提方案、另一位实现，再请第三位审阅代码。每位成员在自己的工作目录和权限内执行，需要批准的操作会交给你。

**当前版本为 1.20.1。** 主机可在 Windows 或 Ubuntu Server x64 上长期运行，桌面和手机可以连接同一台主机。

**1.20 支持用配对码选择电脑。** 将转发服务和各台主机升级到 1.20。每台主机都可在主机设置中填写独立 ID。App 首次输入转发地址和密钥，核对证书指纹。网页首次验证同一转发密钥。此后输入电脑上的 6 位配对码即可连接。已配对设备还可以从列表切换主机。

客户端会恢复上次打开的项目和圆桌。切换项目时，未发送的草稿和附件保留在本次连接中。协作面板「进度」和工作过程直接显示模型公开摘要、过程回复，长文单独滚动。往上翻可暂停，点「跟随最新」继续。手机浏览器也可连接主机，见 [网页端部署说明](server/WEB_ACCESS.md)。

对话默认排队。用发送键旁的菜单选择正在工作的成员，可以向当前回合插话，无法实时插话的运行时会标明排入下一轮。排队栏可撤回尚未开始的投递，已经开始的成员继续工作。消息和答复可单独删除，时间线、流程图和搜索同步更新。删除不会回滚执行结果或清除原生会话、纪要和审计记录。撤回和删除需要配套的 1.19 主机。

全局 Ultra 影响同一主机上所有模型成员的新回合，使用完全访问权限并临时覆盖常规计划先审。显式只读任务、系统书记员和人工席位保留各自限制。关闭 Ultra 后使用原有成员配置。

对话模式会恢复本桌上次选中的席位。关闭「允许成员交流」后，当次消息由所选席位独立处理。输入区显示本桌累计 Token 用量，Android 小窗和后台常驻通知同步显示。当前圆桌有正在运行或排队的任务时，输入区显示「全停」。

[Windows 客户端 MSI](https://github.com/Gurara-nya/Agents/releases/download/client-v1.20.1/agents-client-1.20.1-windows-x64.msi) · [Windows 一体包](https://github.com/Gurara-nya/Agents/releases/download/client-v1.20.1/agents-1.20.1-windows-x64.zip) · [Ubuntu 客户端](https://github.com/Gurara-nya/Agents/releases/download/client-v1.20.1/agents-client_1.20.1_amd64.deb) · [Android APK](https://github.com/Gurara-nya/Agents/releases/download/client-v1.20.1/agents-1.20.1-android.apk) · [主机安装包](https://github.com/Gurara-nya/Agents/releases/tag/host-v1.20.1) · [安装与配对](#安装)

## 界面展示

在自带的 `file-sync` 演示项目里，Astra 把重试方案交给 Carbon 复核，Sol 的回归测试正在等待批准。桌面端把成员状态、对话和共享 Git 分支放在同一个窗口。

[![Windows 客户端的重试机制设计圆桌，右侧协作面板列出待审阅的回归测试](docs/screenshots/desktop-roundtable.png)](docs/screenshots/desktop-roundtable.png)

### 指挥台预览（默认隐藏）

指挥台里的前后端交付示例有五项任务。Astra 完成设计后，Sol 和 Carbon 并行实现前端和后端，再汇合做回归测试和终审。右侧列出两轮验证结果，上方标出仍需你决定的事项。

[![指挥台的五项任务依赖图，Sol 和 Carbon 分别负责前后端，右侧显示成员状态和两轮测试结果](docs/screenshots/desktop-workflow.png)](docs/screenshots/desktop-workflow.png)

### 在手机上审阅改动

在 Android 连接页选择「进入演示模式」，就能打开同一份 `file-sync` 示例。圆桌里，Astra 请 Sol 分别测试「写入前断网」和「写入后丢回执」。打开协作面板的「产物」，选中 `src/sync/retry.py`，可以逐行查看代码增删，也可以请成员审阅。

<p align="center">
  <a href="docs/screenshots/android-roundtable.png"><img src="docs/screenshots/android-roundtable.png" width="320" alt="Android 圆桌中 Astra 交接给 Sol 的消息，以及本轮改动的两个 Python 文件"></a>
  <a href="docs/screenshots/android-artifact-diff.png"><img src="docs/screenshots/android-artifact-diff.png" width="320" alt="Android 协作面板中 retry.py 的产物详情、统一代码差异和请成员审阅按钮"></a>
</p>

## 能做什么

| | |
| --- | --- |
| **圆桌成员** | OpenAI Codex（`codex app-server`）、Google Antigravity（`agy acp`）、DeepSeek Harness（`dsh --profile acp`）、手动登记的其他 ACP 运行时，以及没有模型的**人工席位**。同一个模型可以扮演多个角色，每个角色有自己的职责、每轮指令、工作目录和权限 |
| **对话** | 点成员头像选择请谁回答：选一位是单独提问，选几位是各自作答，一位不选就只发到群里。成员需要时会自己点名其他成员**交流、质疑（反驳）或求助**，你也可以直接安排，例如选中 Astra 和 Sol 写“Astra 去反驳 Sol”；质疑和求助的回应会交回发起者再跟进一次，往来在时间线和流程图里单独标出。可以引用消息、附加文件和截图 |
| **指挥（默认隐藏）** | 说出目标，指挥者把它编成分工安排请你确认，再按依赖派单、跟进、催办，核对测试和改动证据，关键决定交给你 |
| **讨论** | 立论（可盲答）→ 质询 → 答辩 → 主持人裁决。分歧记进争点台账，是否收敛看全体表态，而不是最后一个发言的人；不限轮数，分歧处理完或一轮没有新进展时由主持人裁决 |
| **人工席位** | 轮到它时，主机把交给它的内容和前文整理成一份完整的 Markdown。你复制给任意外部助手，再把回复贴回来。回复里的结构化块可以把工作交给下一位成员、向指挥者报告任务结果，或参加讨论 |
| **看得见的过程** | 每位成员一轮一张卡片，点开先看「往来」：谁交给 TA、实际收到的提示词、TA 的回复和决定；工具调用、计划、文件改动和用量在「过程」页。流程图按阶段画出谁交给了谁、谁质疑了谁，指挥台展示派单进度 |
| **把关** | 原生权限审批与审批规则、计划先审、隔离工作树。需要你处理的审批、提问、计划和人工转交都汇总在顶栏的「待处理」 |
| **纪要与记忆** | 轻量书记员自动整理纪要，圆桌有长期记忆，可以从任意一条消息分叉出新圆桌 |
| **文件** | 回复里提到的文件都能点开预览，包括 `src/a.py:42`、`#L42` 和紧贴中文的写法（“修改src/a.py的第3行”）；源码按语言高亮，可以查找（Ctrl+F）、跳到行（Ctrl+G）、切换自动换行。输入框里打 `src/`、`./` 按目录补全项目里的路径，`@文件名` 在整个项目里模糊搜索；Ctrl+P 搜索、浏览项目文件并把路径插入输入框 |
| **输入补全** | 结合圆桌上下文的行内 Tab 补全，可接 OpenAI、Gemini、Ollama 等服务（使用你自己配置的密钥） |

## 安装

**Windows 桌面** 直接安装 [Agents 客户端 MSI](https://github.com/Gurara-nya/Agents/releases/download/client-v1.20.1/agents-client-1.20.1-windows-x64.msi)。安装后从开始菜单打开 Agents，在「设置 → 应用 → 已安装的应用」中卸载。使用便携版的用户可先从托盘退出 Agents，再安装 MSI，沿用已有设置和配对。使用同一安装包可修复或卸载客户端。

**Ubuntu 桌面** 双击 [Agents 客户端 DEB](https://github.com/Gurara-nya/Agents/releases/download/client-v1.20.1/agents-client_1.20.1_amd64.deb)，通过软件安装器安装。也可以在下载目录执行 `sudo apt install ./agents-client_1.20.1_amd64.deb`。从应用菜单搜索「Agents 客户端」启动，终端命令为 `agents`。卸载时使用系统软件管理器或 `sudo apt remove agents-client`。

**运行主机的电脑** 另装 [Windows 主机 MSI](https://github.com/Gurara-nya/Agents/releases/download/host-v1.20.1/agents-host-1.20.1-windows-x64.msi) 或 [Ubuntu 主机 DEB](https://github.com/Gurara-nya/Agents/releases/download/host-v1.20.1/agents-host_1.20.1_amd64.deb)。Windows 也可使用包含客户端和主机的便携一体包，完整解压后双击 `Start Agents.cmd`。

**客户端更新** 在「设置 → 更新」查看安装方式和版本。下载后会校验 SHA-256。Windows 点击「退出客户端并安装」，Ubuntu 点击「打开软件安装器」或复制页面上的 APT 安装命令。

**配对**：右键任务栏右下角的 AgentsHost 图标，选「获取配对码」（或在「主机设置」页里获取），然后把主机地址（默认 `127.0.0.1`、端口 `18820`）和 6 位配对码填进客户端。连过的主机记在连接页的「历史连接」里，已配对的点一下直接登录，可以起名字、改地址或删除；客户端再次打开时自动连接上次用的那台。

从 Windows 托盘或开始菜单打开**主机设置**，可以在本机浏览器获取配对码、管理设备和配置远程访问。有新版本时，在「检查主机更新」中点「下载更新」即可保存经过 SHA-256 校验的本机安装包。Ubuntu 也可以在终端运行 `agents-host check-update --download`。

<details>
<summary>查看主机更新界面</summary>

这台演示主机使用 `18825` 端口，检查结果显示它与转发服务器提供的主机版本一致。

[![AgentsHost 设置页显示本机与转发服务器提供的版本均为 1.14.0](docs/screenshots/host-updates.png)](docs/screenshots/host-updates.png)

</details>

**Ubuntu x64**：在 Ubuntu Server 24.04 或 26.04 上安装主机发行版的 `agents-host_1.20.1_amd64.deb`，运行 `systemctl --user enable --now agents-host` 后用 `agents-host pair` 获取配对码。桌面客户端可从客户端发行版单独下载。[Ubuntu 安装、配对与远程访问](server/README.md#ubuntu-server)

**Android 手机**：下载客户端发行版里的 `agents-1.20.1-android.apk` 安装（Android 7.0 及以上），也可以自己构建（见下方「客户端」一节）。主机只监听电脑的本机地址，手机有两种连法：
- **数据线**：手机打开 USB 调试并连上电脑，在电脑上运行 `adb reverse tcp:18820 tcp:18820`，手机里的主机地址保持默认 `http://127.0.0.1:18820`。
- **远程（经你自己的转发服务器）**：几台电脑可以共用一台有公网 IP 的 Linux 服务器。服务器上运行一个单文件转发程序（`sudo python3 agents_relay.py install --port 18900`，只依赖 Python 标准库，自签证书），每台电脑装主机时在安装向导第二页填服务器地址、端口和转发密钥，装完自动连上、断线自动重连。手机和其他电脑在连接页选「经转发服务器」，核对一次证书指纹，输入配对码即可连接对应电脑。留空配对码可查看主机列表。详见[远程访问](server/REMOTE_ACCESS.md)。
- **其他隧道**：也可以用 Tailscale、Cloudflare Tunnel 等把电脑上的 `127.0.0.1:18820` 发布成 HTTPS 地址；如果代理转发时保留了原来的域名，主机需要设置环境变量 `AGENTS_HOST_NAMES=你的域名`。手机只接受 HTTPS，配对码和圆桌内容不会以明文经过网络。

若旧版手机已经下载完成却提示「无法打开安装程序」，请在手机浏览器中重新下载[1.20.1 正式 APK](https://github.com/Gurara-nya/Agents/releases/download/client-v1.20.1/agents-1.20.1-android.apk)，从下载完成通知或系统「下载」打开并选择覆盖安装，已有配对可继续使用。后续版本可从应用内更新。

**iPhone / iPad** 可以用 Mac 上的 Xcode 签名安装到自己的设备。连接主机的网络与配对方式见[个人安装说明](client/ios/README.md)。

配对方法和电脑上一样：右键托盘图标「获取配对码」。手机上的设备令牌用 Android Keystore 加密保存，不随系统备份迁移。

连接页会依次显示地址解析、握手、配对和同步。网络请求与动画同时进行，成功动画至少约 3.8 秒。首桌准备好后进入工作区。网络慢时页面持续显示进度，也可以取消。打开圆桌、文件和回合详情时，流线表示内容正在读取。开启减弱动效后，流线会静止。

折叠屏和平板也能用：折起时是手机的单栏页面，展开后是左侧栏 + 聊天，协作面板从右侧浮出；半开成书本形态时按折痕分成左右两半。支持安卓的预测式返回手势，界面会让开状态栏、手势条和任务栏（Dock）。

应用在后台时，成员请求审批、向你提问、都忙完了会发系统通知，审批通知上可以直接允许或拒绝；成员工作时离开应用会缩成画中画悬浮窗显示进度。在手机上打开项目、选工作目录时，浏览的是电脑（主机）上的文件夹。这些都可以在设置「通知与悬浮窗」里调整。

**升级**：先右键托盘图标选「停止主机」，再运行新版 MSI 或换上新的一体包。圆桌、附件和配对都会保留。脚本部署和静默安装见[主机说明](server/README.md#安装与部署)。

## 第一次使用

1. **让 AI 成员能回答**：用运行主机的操作系统用户安装并登录要用的官方工具。Codex 成员需要 [Codex CLI](https://developers.openai.com/codex/cli/)，Antigravity 成员需要桌面版和 agy CLI（[入门指南](https://antigravity.google/docs/cli/tutorial/)）。使用 DeepSeek 时，在本机 Harness 配好提供方，邀请成员时选择「DeepSeek Harness」和实际列出的模型。成员不回答时，在 Windows 开始菜单选择 **AgentsHost → 环境诊断**，在 Ubuntu 终端运行 `agents-host diagnose`。只用人工席位时，不需要安装任何工具。
2. **建一张圆桌**：选一个项目目录，用默认成员，或在「邀请成员」里新建角色。想接入别的助手，选「人工席位」页签，一步即可加入。
3. **发第一条消息**：在输入框上方选「对话 / 指挥 / 讨论」，点头像选择请谁回答，按 Enter 发送。
4. **处理待办**：需要你决定的事都会出现在顶栏的「待处理」里。轮到人工席位时，它的成员卡上会出现转交面板。

没有装主机也可以先看看：运行 `agents_client.exe --demo` 进入演示模式，加 `--autoplay` 会自动演示一次接力。

窗口宽时，左侧栏和右侧协作面板都可以从顶栏两端的按钮收起，也可以按 Ctrl+B / Ctrl+Alt+B；收起状态会记住。按 Ctrl+/ 查看全部快捷键，Ctrl+P 打开项目文件，Ctrl+K 搜索本圆桌。

手机上点回复里的文件引用可全屏预览。源码引用支持 `src/main.py:42`、`#L42` 和运行时引用标记。PDF 可以捏合缩放，点页码跳页。复制、下载和切换视图在右上角的文件操作菜单里。远程读取使用配对主机上的项目、附件或产物。

## 使用须知

Agents 本身只负责调度，不附带任何模型或账号。各家模型由你在本机安装并登录的官方工具运行，请按各家的使用条款使用。人工席位不连接任何外部服务，内容由你手动转交；用哪个外部助手、怎样使用，由你自己按那个助手的条款决定。输入补全只调用你自己配置的服务。

## 文档

| 想了解 | 打开 |
| --- | --- |
| 产品核心：指挥者怎样编排、自治边界与崩溃恢复 | [ORCHESTRATOR_DESIGN.md](ORCHESTRATOR_DESIGN.md)（第三版定稿） |
| 指挥者的前后端冻结契约 | [orchestrator/CONTRACT.md](orchestrator/CONTRACT.md) · [规格与参考实现](orchestrator/README.md) |
| 圆桌讨论协议：阶段、争点台账与收敛规则 | [DISCUSSION_DESIGN.md](DISCUSSION_DESIGN.md) |
| DeepSeek Harness 配置、模型、权限与会话恢复 | [DEEPSEEK_HARNESS.md](server/handoff/DEEPSEEK_HARNESS.md) |
| 人工席位：整理好的输入、回复里的块与接口 | [server/handoff/MANUAL_SEAT.md](server/handoff/MANUAL_SEAT.md) |
| 桌面客户端的设计、各版本界面改动和代码结构 | [CLIENT_DESIGN.md](CLIENT_DESIGN.md) |
| 主机的安装、运行架构、源码运行与验收 | [server/README.md](server/README.md) |
| 远程访问：多台电脑共用一台转发服务器（agents_relay.py、安装向导、客户端主机列表） | [server/REMOTE_ACCESS.md](server/REMOTE_ACCESS.md) |
| 机器可读的接口契约 | [server/handoff/openapi.json](server/handoff/openapi.json)（OpenAPI 3.1） |
| 当前评审：问题清单与后续计划 | [REVIEW.md](REVIEW.md)（2026-11-29） |
| 已完成的设计稿、交付包和旧构建 | [archive/](archive/README.md) |

前端接入手册按主机版本排列，都在 `server/handoff/`，会随发行包一起分发：

| 版本 | 手册 |
| --- | --- |
| 1.14 | [主机检查更新与 Android 覆盖安装](server/REMOTE_ACCESS.md#发布新版本检查更新) |
| 1.13 | [Ubuntu Server 主机安装与配对](server/README.md#ubuntu-server) · 圆桌待处理事项与主机降级状态 |
| 1.12 | [检查更新：版本清单与安装包放在转发服务器上](server/REMOTE_ACCESS.md#发布新版本检查更新)（`bootstrap.updates` 告诉客户端去哪里检查；能力位 `updates.relay`） |
| 1.11 | [省流量与本地缓存：gzip、内容摘要与 304、精简的聊天快照](server/handoff/FRONTEND_HANDOFF.md#1-启动配对与事件)（能力位 `http.contentHash`、`bootstrap.capabilities`、`messages.slimTools`） |
| 1.10 | [远程访问：转发服务器协议、主机设置页与安装向导](server/REMOTE_ACCESS.md)（主机 API 不变；经转发时请求带 `X-Relay-Key`，地址为 `https://服务器:端口/h/<主机编号>/`） |
| 1.9 | [项目文件搜索：路径补全与快速打开（能力位 `files.search`）](server/handoff/FRONTEND_HANDOFF.md#项目文件搜索主机-19能力位-filessearch) |
| 1.2 | [成员之间的点名往来：交流、质疑、求助（能力位 `members.calls`）](server/handoff/MEMBER_CALLS.md) |
| 0.11 | [人工席位：转交、预览与提交，交付块、任务报告块与讨论块](server/handoff/MANUAL_SEAT.md) |
| 0.10 | 圆桌讨论协议（能力位 `discussion.debate`，字段见 [DISCUSSION_DESIGN.md](DISCUSSION_DESIGN.md) 与 [OpenAPI](server/handoff/openapi.json)） |
| 0.9 | [指挥者](server/handoff/ORCHESTRATOR_HANDOFF.md) · [成员单页](server/handoff/AGENT_PAGE.md) |
| 0.8 | [协作：快照与增量、审批与提问、工作项、计划与审阅、工作目录与记忆](server/handoff/COLLABORATION.md) · [可靠性](server/handoff/RELIABILITY.md) · [验收记录](server/handoff/IMPROVEMENT_VALIDATION.md) |
| 0.7 | [流程图与独立过程窗口](server/handoff/FLOW_AND_PROCESS.md) · [行内 Tab 补全](server/handoff/AUTOCOMPLETE.md) · [验收记录](server/handoff/VALIDATION.md) |
| 0.6 | [时间线、轮次与搜索](server/handoff/TIMELINE_API.md) · [原生项目与成员设置](server/handoff/DESKTOP_AND_AGENTS.md) · [自定义成员与折叠过程](server/handoff/MEMBERS_AND_PROCESS.md) |
| 0.3 起 | [首次接入：配对、事件、项目、文件与预览、附件](server/handoff/FRONTEND_HANDOFF.md) · [JS SDK](server/handoff/agents-client.mjs) · [冒烟脚本](server/handoff/smoke.py) |
| 0.2 | [客户端早期手写契约](client/docs/API.md)（已不完整，以 OpenAPI 为准）· [Windows 真机验收](server/WINDOWS_VALIDATION.md) |

## 目录结构

| 路径 | 说明 |
| --- | --- |
| `server/` | Windows / Ubuntu 主机 AgentsHost（Python asyncio + SQLite）：原生运行时、圆桌调度、审批、纪要、MCP，以及安装包构建脚本 |
| `server/room_server/orchestrator/` | 指挥者的主机实现 |
| `server/handoff/` | 交给前端的接入手册、OpenAPI、JS SDK 和冒烟脚本 |
| `orchestrator/` | 指挥者冻结契约、安排 Schema、提示词和纯 Python 参考引擎 |
| `client/` | Flutter 桌面客户端（`windows/`、`linux/` 工程，含 `--demo` 演示模式） |
| `client/docs/BACKEND_REQUESTS.md` | 客户端向主机提出的接口缺口（目前没有待处理项） |
| `agy_acp/` | Antigravity `agy acp` 的零依赖异步客户端库、实测文档和抓包样例 |
| `.github/workflows/` | 主机测试、客户端 CI，以及主机、客户端的发版工作流 |
| `archive/` | 已完成或已被取代的设计稿、交付包和旧构建，见 [archive/README.md](archive/README.md) |
| `dist/` | 本地构建产物，不进 git |

## 开发

### 主机

使用 64 位 Python 3.12。测试要在 `server/` 目录里运行，以免仓库里的 `agy_acp/` 目录遮住已安装的包：

```powershell
python -m pip install -e ./agy_acp -e "./server[test]"
cd server
python -m pytest -q tests
python export_api.py --check
cd ..
python -m unittest discover -s orchestrator/reference
```

改了接口后运行 `python server/export_api.py`，重新生成 `openapi.json`。从源码运行主机、真机验收脚本（会消耗模型额度）见 [server/README.md](server/README.md#源码运行与验收)。

### 客户端

需要 Flutter `3.50.1+`。Windows 另需 Visual Studio 的 C++ CMake 工具和 Windows 11 SDK；Ubuntu 另需 `clang cmake ninja-build pkg-config libgtk-3-dev liblzma-dev dpkg-dev`。

```bash
cd client
flutter pub get
flutter analyze
flutter test
```

Windows x64 运行与构建：

```powershell
cd client
flutter build windows --release
.\build\windows\x64\runner\Release\agents_client.exe --demo
# 或自动发起一次接力演示：
.\build\windows\x64\runner\Release\agents_client.exe --demo --autoplay
```

Android 构建（需要 JDK 17、Android SDK 36 与 NDK 28.2，`flutter doctor` 里 Android toolchain 通过即可）：

```powershell
cd client
flutter build apk --release
# 产物：build\app\outputs\flutter-apk\app-release.apk
```

发布签名放在 `client/android/key.properties`（`storeFile`、`storePassword`、`keyAlias`、`keyPassword`），这个文件和签名库都不要提交；没有它时 release 包使用调试签名。

在自己的手机上调试：手机打开 USB 调试并连上电脑（`adb devices` 里能看到它），电脑上运行主机和 `adb reverse tcp:18820 tcp:18820`，再在 `client` 目录运行 `flutter run`。调试版装成单独的「Agents 调试版」（应用 ID 末尾加 `.debug`），和正式版可以同时装在手机上，各自配对；`flutter run --release` 或 `adb install -r` 安装正式包会原地升级正式版，配对保留。

Ubuntu x64 构建与打包：

```bash
cd client
bash scripts/build_ubuntu_x64.sh
sudo apt install ./dist/agents-client_*_amd64.deb
agents --demo
```

## 发布

1. 改版本号：主机改 `server/pyproject.toml` 和 `server/room_server/version.py`，再运行 `python server/export_api.py`（`openapi.json` 里也写着主机版本）；客户端改 `client/pubspec.yaml` 和 `client/lib/core/version.dart`。
2. 提交并推送后，按要发布的组件打标签。1.20.1 同时发布主机和客户端：

   ```bash
   git tag host-v1.20.1
   git tag client-v1.20.1
   git push origin host-v1.20.1 client-v1.20.1
   ```

3. 工作流先跑完测试再发布。主机标签必须和 `server/pyproject.toml` 里的版本一致。
   - 主机发行版包含 Windows MSI、Ubuntu AMD64 DEB、两份 SHA-256 及 `Install-AgentsHost.ps1`。
   - 客户端发行版包含独立的 Windows MSI、Ubuntu DEB、两份 SHA-256 和 Windows、Linux 便携包。
   - Android APK 用发布签名在本地构建（签名文件不进仓库），再上传到客户端发行版：`gh release upload client-v1.20.1 agents-1.20.1-android.apk`。
4. 把安装包发布到转发服务器，客户端「检查更新」从那里下载（见 [REMOTE_ACCESS.md](server/REMOTE_ACCESS.md#发布新版本检查更新)）：

   ```bash
   scp dist/agents-1.20.1-android.apk dist/agents-1.20.1-windows-x64.zip dist/agents-client-1.20.1-windows-x64.msi dist/agents-host-1.20.1-windows-x64.msi client/dist/agents-client_1.20.1_amd64.deb client/dist/agents-1.20.1-linux-x64.tar.gz dist/agents-host_1.20.1_amd64.deb 服务器:/tmp/
   sudo python3 /opt/agents-relay/agents_relay.py publish --version 1.20.1 --notes "这一版的改动" /tmp/agents-*1.20.1*
   ```

   发布完成后，可以在 GitHub 上补充发行说明。

也可以在本地构建，产物放在 `dist/`（Ubuntu 脚本的产物放在 `client/dist/`）：

| 发行物 | 本地构建 | GitHub Actions |
| --- | --- | --- |
| 主机 MSI | `python server/build_backend.py --installer-only` | 推送 `host-v*` 标签，或手动运行 **Release AgentsHost for Windows and Ubuntu** |
| Ubuntu 主机 DEB | `python server/build_ubuntu.py`（Ubuntu 24.04 amd64） | 同主机 MSI |
| 主机便携 ZIP 与前端交接包 | `python server/build_backend.py` | — |
| Windows 客户端 MSI 与便携一体包 | `python server/build_windows.py` | 推送 `client-v*` 标签，或手动运行 **Release Desktop Clients (Windows & Ubuntu x64)** |
| Windows 客户端 ZIP | `python client/scripts/build_windows_x64.py` | — |
| Ubuntu `.deb` 与 `.tar.gz` | `bash client/scripts/build_ubuntu_x64.sh` | 同客户端发版 |
| Android APK | 在 `client/` 运行 `flutter build apk --release`（需要 `client/android/key.properties`） | — （本地构建后上传） |

## 许可证

本项目以 [MIT 许可证](LICENSE) 发布。许可证只覆盖本仓库的代码；Codex、Antigravity 等第三方工具和服务按各自的条款使用。
