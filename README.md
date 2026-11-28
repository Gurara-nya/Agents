# Agents · 多 AI 项目群工作台

在一个项目群里让 **Astra**、**Sol**（OpenAI `codex app-server`）与 **Carbon**（Google `agy acp`）协同讨论、引用消息、接力分工、提交补丁并接受原生权限审批。

## Windows 后端 0.7.0

流程图、独立过程窗口和逐文件证据的接口见 [0.7 联调手册](server/handoff/FLOW_AND_PROCESS.md)。

主机服务使用 18820。普通成员默认可编辑工作区，多个成员和已配对设备可同时操作同一项目。新版还提供轮次、搜索、过程摘要和历史会话恢复。详见 [时间线接口](server/handoff/TIMELINE_API.md)。启动圆桌时登记 Codex 和 Antigravity 的原生项目，为每个席位准备独立会话。前端可按成员配置模型、思考等级、访问范围和审批，按块渲染消息及折叠执行过程。详见 [桌面项目与成员设置](server/handoff/DESKTOP_AND_AGENTS.md)。

## Windows 后端 0.3.0

该版本引入了新建 Git 项目、文件预览与编辑、不可变附件及浏览器实时订阅。当前接入方式见 [交付手册](server/handoff/FRONTEND_HANDOFF.md) 和 [OpenAPI 3.1 契约](server/handoff/openapi.json)。

## Windows 本地主机版 0.2.0

从 `dist/agents-0.2.0-windows-x64.zip` 解压后运行 **Start Agents.cmd**。第一次连接在 Windows 通知区域的 AgentsHost 获取配对码。前端通过 REST 和 WebSocket 控制本机宿主，实际模型进程、工作队列、共享 Git 与双轨纪要都在宿主运行。源码运行、主机设置、打包与真机测试见 [AgentsHost](server/README.md)，API 见 [前端契约](client/docs/API.md) 和 [Windows 真机验收](server/WINDOWS_VALIDATION.md)。

## 目录结构

| 路径 | 说明 |
| --- | --- |
| `DESIGN.md` | 整体架构、跨厂商调度与首版验收设计 |
| `CLIENT_DESIGN.md` | Flutter 桌面客户端视觉、交互与平台说明（Windows x64 / Ubuntu x64） |
| `REVIEW.md` | 架构审阅与后续计划（2026-11-27）：问题清单、目标结构与分阶段验收 |
| `server/` | Windows AgentsHost：官方运行时、全机会话发现与接管、实时圆桌、审批、SQLite 与双轨纪要 |
| `client/` | Flutter 原生客户端源码（`windows/` + `linux/`，含连接本机、主机管理、实时圆桌、双轨纪要与独立演示模式） |
| `client/docs/API.md` | 客户端 ↔ 主机群服务 `room-server` 的 REST + WebSocket 契约 |
| `client/docs/BACKEND_REQUESTS.md` | 客户端需要后端补充的接口（按优先级，含建议字段） |
| `agy_acp/` | Google Antigravity `agy acp` 接入封装与协议文档 |
| `codex-app-server-handoff/` | OpenAI `codex app-server` 协议文档、Schema 与示例 |
| `.github/workflows/release-client.yml` | GitHub Actions 双端构建与发版工作流（Windows x64 + Ubuntu x64） |

## 快速开发客户端

环境要求：Flutter `3.50.1+`（Windows 需 Visual Studio C++ CMake + Windows 11 SDK；Ubuntu 需 `clang cmake ninja-build pkg-config libgtk-3-dev liblzma-dev dpkg-dev`）。

```bash
cd client
flutter pub get
flutter analyze
flutter test
```

### Windows x64 运行与构建

```powershell
cd client
flutter build windows --release
.\build\windows\x64\runner\Release\agents_client.exe --demo
# 或自动发起一次接力演示：
.\build\windows\x64\runner\Release\agents_client.exe --demo --autoplay
```

### Ubuntu x64 构建与打包

```bash
cd client
bash scripts/build_ubuntu_x64.sh
sudo apt install ./dist/agents-client_0.1.0_amd64.deb
agents --demo
```

## 同步发布 Windows & Ubuntu x64

推送 `client-v*` 标签，或在 GitHub Actions 手动运行 **Release Desktop Clients (Windows & Ubuntu x64)**：

```bash
git tag client-v0.2.0
git push origin client-v0.2.0
```
