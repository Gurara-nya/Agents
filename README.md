# Agents · 多 AI 圆桌工作台

在同一张圆桌上，让多个 AI 成员（OpenAI `codex app-server`、Google `agy acp` 以及手动登记的其他 ACP 运行时）讨论、引用消息、分工接力、提交补丁，并接受原生权限审批。**指挥者**把你的一段话编成工作安排，按依赖派单、跟进、核对证据；权限边界由宿主把守。

当前版本：主机 **AgentsHost 0.10.0**（Windows x64，API v1）· 桌面客户端 **0.7.0**（Windows x64）。

## 安装

1. 将 `agents-host-0.10.0-windows-x64.msi` 发给使用者。在 Windows x64 上双击即可为当前用户安装，包内自带运行环境。
2. 端口一般保持默认 **18820**。建议勾选「每次登录 Windows 时自动启动主机」，完成时勾选「现在启动主机并检查连接」。
3. 完整解压 `agents-client-0.7.0-windows-x64.zip`，运行 `agents_client.exe`。右键任务栏右下角的 **AgentsHost 图标 → 获取配对码**，把 6 位配对码和向导显示的主机地址（默认 `http://127.0.0.1:18820`）填进客户端。

每台电脑运行自己的主机。要让某家的 AI 成员回答，请用该 Windows 用户安装并登录那家的工具。成员不回答时，打开开始菜单的 **AgentsHost → 环境诊断** 查看原因。升级、批量部署和发布方法见[后端安装说明](server/README.md#安装与部署)。

## 文档

| 想了解 | 打开 |
| --- | --- |
| 产品核心：指挥者怎样编排、自治边界与崩溃恢复 | [ORCHESTRATOR_DESIGN.md](ORCHESTRATOR_DESIGN.md)（第三版定稿） |
| 指挥者的前后端冻结契约 | [orchestrator/CONTRACT.md](orchestrator/CONTRACT.md) · [规格与参考实现](orchestrator/README.md) |
| 桌面客户端的设计、各版本界面改动和代码结构 | [CLIENT_DESIGN.md](CLIENT_DESIGN.md) |
| 宿主的安装、运行架构、源码运行与验收 | [server/README.md](server/README.md) |
| 机器可读的接口契约 | [server/handoff/openapi.json](server/handoff/openapi.json)（OpenAPI 3.1） |
| 当前评审：问题清单与后续计划 | [REVIEW.md](REVIEW.md)（2026-11-29） |
| 已完成的设计稿、交付包和旧构建 | [archive/](archive/README.md) |

按宿主版本排列的前端接入手册（都在 `server/handoff/`，随发行包分发）：

| 版本 | 手册 |
| --- | --- |
| 0.9 | [指挥者](server/handoff/ORCHESTRATOR_HANDOFF.md) · [成员单页](server/handoff/AGENT_PAGE.md) |
| 0.8 | [协作：快照与增量、审批与提问、工作项、计划与审阅、工作目录与记忆](server/handoff/COLLABORATION.md) · [可靠性](server/handoff/RELIABILITY.md) · [验收记录](server/handoff/IMPROVEMENT_VALIDATION.md) |
| 0.7 | [流程图与独立过程窗口](server/handoff/FLOW_AND_PROCESS.md) · [行内 Tab 补全](server/handoff/AUTOCOMPLETE.md) · [验收记录](server/handoff/VALIDATION.md) |
| 0.6 | [时间线、轮次与搜索](server/handoff/TIMELINE_API.md) · [原生项目与成员设置](server/handoff/DESKTOP_AND_AGENTS.md) · [自定义成员与折叠过程](server/handoff/MEMBERS_AND_PROCESS.md) |
| 0.3 起 | [首次接入：配对、事件、项目、文件与预览、附件](server/handoff/FRONTEND_HANDOFF.md) · [JS SDK](server/handoff/agents-client.mjs) · [冒烟脚本](server/handoff/smoke.py) |
| 0.2 | [客户端早期手写契约](client/docs/API.md)（已不完整，以 OpenAPI 为准）· [Windows 真机验收](server/WINDOWS_VALIDATION.md) |

## 目录结构

| 路径 | 说明 |
| --- | --- |
| `server/` | Windows 宿主 AgentsHost（Python asyncio + SQLite）：原生运行时、圆桌调度、审批、纪要、MCP，以及安装包构建脚本 |
| `server/room_server/orchestrator/` | 指挥者的宿主实现 |
| `server/handoff/` | 交给前端的接入手册、OpenAPI、JS SDK 和冒烟脚本 |
| `orchestrator/` | 指挥者冻结契约、安排 Schema、提示词和纯 Python 参考引擎 |
| `client/` | Flutter 桌面客户端（`windows/`、`linux/` 工程，含 `--demo` 演示模式） |
| `client/docs/BACKEND_REQUESTS.md` | 客户端向宿主提出的接口缺口（目前没有待处理项） |
| `agy_acp/` | Antigravity `agy acp` 的零依赖异步客户端库、实测文档和抓包样例 |
| `.github/workflows/` | 后端测试、客户端 CI，以及客户端、宿主的发版工作流 |
| `archive/` | 已完成或已被取代的设计稿、交付包和旧构建，见 [archive/README.md](archive/README.md) |
| `dist/` | 本地构建产物，不进 git |

## 开发

### 宿主

在仓库根目录使用 64 位 Python 3.12：

```powershell
python -m pip install -e ./agy_acp -e "./server[test]"
python -m pytest -q server/tests
python -m unittest discover -s orchestrator/reference
python server/export_api.py --check
```

改了接口后运行 `python server/export_api.py` 重新生成 `openapi.json`。源码运行宿主、真机验收脚本（会消耗模型额度）见 [server/README.md](server/README.md#源码运行与验收)。

### 客户端

环境要求：Flutter `3.50.1+`（Windows 需 Visual Studio C++ CMake 和 Windows 11 SDK；Ubuntu 需 `clang cmake ninja-build pkg-config libgtk-3-dev liblzma-dev dpkg-dev`）。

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

Ubuntu x64 构建与打包：

```bash
cd client
bash scripts/build_ubuntu_x64.sh
sudo apt install ./dist/agents-client_*_amd64.deb
agents --demo
```

## 发布

| 发行物 | 本地构建 | GitHub Actions |
| --- | --- | --- |
| 宿主 MSI | `python server/build_backend.py --installer-only` | 推送与 `server/pyproject.toml` 版本一致的 `host-v*` 标签，或手动运行 **Release Windows backend** |
| 宿主便携 ZIP 与前端交接包 | `python server/build_backend.py` | — |
| Windows 客户端 ZIP | `python client/scripts/build_windows_x64.py` | — |
| 客户端发版 | — | 推送 `client-v*` 标签，或手动运行 **Release Desktop Clients (Windows & Ubuntu x64)**。Ubuntu 产出 `.deb` 和 `.tar.gz`；Windows 一侧目前调用 `server/build_windows.py`，产出的是客户端与宿主的一体包 |

本地构建的产物都放在 `dist/`（Ubuntu 脚本放在 `client/dist/`）。例如按当前版本打标签：

```bash
git tag host-v0.10.0
git push origin host-v0.10.0
```
