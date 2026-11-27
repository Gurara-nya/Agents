# Agents · 多 AI 项目群工作台

在一个项目群里让 **Astra**、**Sol**（OpenAI `codex app-server`）与 **Carbon**（Google `agy acp`）协同讨论、引用消息、接力分工、提交补丁并接受原生权限审批。

## 目录结构

| 路径 | 说明 |
| --- | --- |
| `DESIGN.md` | 整体架构、跨厂商调度与首版验收设计 |
| `CLIENT_DESIGN.md` | Flutter 桌面客户端视觉、交互与平台说明（Windows x64 / Ubuntu x64） |
| `client/` | Flutter 原生客户端源码（`windows/` + `linux/`，内置演示模式与 `RemoteBackend` 骨架） |
| `client/docs/API.md` | 客户端 ↔ 主机群服务 `room-server` 的 REST + WebSocket 契约 |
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
git tag client-v0.1.0
git push origin client-v0.1.0
```
