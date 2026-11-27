# 多 AI 项目群 · 原生客户端方案

2026-11-27 · 在 [DESIGN.md](DESIGN.md) 的基础上，把“本地浏览器界面”换成原生客户端。**首版同步支持 Windows x64 与 Ubuntu Linux x64 桌面端**（已生成 `client/windows` 和 `client/linux` 工程及打包/CI 配置），后续按同一套 Flutter 代码扩展到 macOS 和安卓。Python 异步服务、SQLite 和两个官方接入点保持不变。

## 形态

```
┌──────────────────────── 主机（这台 Windows）──────────────────────────┐
│  群服务 room-server（Python asyncio，只监听 127.0.0.1）               │
│   ├─ Codex 接入层 ── codex app-server（stdio）── Astra、Sol           │
│   ├─ ACP 接入层  ── agy acp（stdio）────────── Carbon                │
│   ├─ 调度器：投递队列、接力、交接上限、去重、待核对                       │
│   ├─ MCP：send_message / get_message（每个原生会话一份凭据）            │
│   ├─ SQLite：群、成员、消息与投递、任务与产物                            │
│   └─ 客户端 API：REST + WebSocket 事件流（docs/API.md）                 │
└──────────────────────────────┬────────────────────────────────────────┘
                               │ 隧道：frp / ssh -R / WireGuard
                     ┌─────────▼─────────┐
                     │  你的中转服务器     │  TLS 终止 + 反向代理（如 Caddy）
                     └─────────┬─────────┘
          ┌────────────────────┼────────────────────┐
     Windows 客户端        macOS 客户端          安卓客户端      ← 同一套 Flutter 代码
```

- 模型、工具执行和原生权限检查都留在主机上，客户端只是一个“遥控器 + 观察窗”。
- 关掉客户端不影响主机上正在跑的一轮。重新连上后用事件序号 `seq` 补齐断线期间的消息，满足 DESIGN.md 验收 3 的“关掉界面还能接着工作”。

## 技术选型：Flutter

| 要求 | Flutter 的做法 |
| --- | --- |
| 本地应用，不要网页 | 编译成原生机器码，自绘渲染（Impeller / Skia），没有 WebView |
| Win、Mac、安卓一套代码 | 三端都是官方稳定支持，以后要 iOS 也是同一份代码 |
| 动画流畅灵动 | 逐帧可控的动画系统，配合 CustomPainter 画流场和接力图，桌面和手机都能稳定 60/120 fps |

备选方案的问题：
- Tauri：界面本质是 WebView。
- Compose Multiplatform：桌面端依赖 JVM，启动和体积都偏重。
- React Native：桌面端分属两套社区维护的分支。

客户端除 Flutter 3.50 官方拆出的 `material_ui` 包外零第三方运行时依赖：网络用 `dart:io` 的 HttpClient / WebSocket，状态用 ChangeNotifier，升级 Flutter 时不容易被三方包卡住。

### 首版平台范围与运行方式

- 首版已生成 Windows（`client/windows`）与 Linux（`client/linux`，Ubuntu x64）两个桌面端工程，窗口标题均为 `Agents`，默认尺寸 `1440×900`，并通过 `MethodChannel('agents/window')` 让原生标题栏跟随应用深浅主题实时切换（Windows 走 DWM `DWMWA_USE_IMMERSIVE_DARK_MODE` / `DWMWA_CAPTION_COLOR`，Ubuntu 走 GTK `gtk-application-prefer-dark-theme`）。
- 支持桌面端命令行参数：`--demo` 启动后直接进入演示模式，`--autoplay` 配合 `--demo` 自动发起一次接力任务以展示流式回复、工具调用和权限审批。
- Ubuntu x64 构建与打包脚本位于 `client/scripts/build_ubuntu_x64.sh`（产出 `.deb` 与 `.tar.gz`），双端同步发布 CI 位于 `.github/workflows/release-client.yml`（`windows-latest` + `ubuntu-22.04`）。
- 后续需要 macOS 或安卓端时，在 `client/` 下按需执行 `flutter create --platforms=macos,android .` 即可复用全部 Dart 代码与三种宽度自适应布局。

## 连接与安全

- 主机服务只绑定 `127.0.0.1`，经隧道到中转服务器，由中转服务器对外提供 HTTPS / WSS。主机不直接暴露端口。
- 首次连接用主机显示的一次性配对码换取设备令牌。之后每个请求都带令牌，主机可以逐台吊销。
- 令牌存放在系统安全存储（DPAPI / Keychain / Keystore），当前版本只放在内存里，标为 TODO。
- 使用范围仍按 DESIGN.md：这是你一个人在自己几台设备上使用的工作台。不要把这个入口开放给其他人。对外多人服务或后台自主调度需要先单独核对两家的授权条款。

## 界面

**三种布局，按窗口宽度自动切换**。把桌面窗口拖窄就能看到手机布局。

| 宽度 | 布局 |
| --- | --- |
| ≥ 1180 | 三栏：左栏是项目、群和成员，中栏是群聊，右栏是协作面板 |
| 720–1180 | 两栏，协作面板改为右侧抽屉 |
| < 720（手机） | 单栏页面栈：群列表 → 聊天 → 协作面板。支持安卓返回手势 |

**主要界面**
- **连接页**：填写服务地址和配对码，连接时逐步显示进度（解析地址、握手、校验设备、同步）。失败时卡片会抖动并给出原因。也可以一键进入演示模式。页面用动画展示“主机 → 中转服务器 → 这台设备”的链路。
- **左栏**：
  - 顶部是连接状态胶囊，显示呼吸灯和实时延迟。
  - 项目切换器显示主机目录，其他项目有未读时会标红点。
  - 群列表显示未读角标和最新一句预览。
  - 成员卡片显示模型、是否已验证、当前活动和排队数。
- **群聊**：
  - 每条成员消息显示“作者 → 收件人”、可点击跳转的引用原话（跳过去后原消息会闪烁）、可折叠的思考过程、工具调用状态、产物卡片，以及每个收件人各自的投递状态。
  - 引用里出现的 `@成员` 按普通文字显示。
  - 消息有四种状态标记：流式输出时末尾有光标，另外有已取消、失败、待核对。
- **输入区**：
  - 有四种发言方式：全群（不唤醒成员）、点名、各自作答、接力。
  - 支持 `@` 补全（Tab 确认）和回复引用（Esc 取消）。
  - 接力模式可以设置交接上限和完成条件。
  - 收件人选择会显示接力顺序。
- **接力状态条**：显示谁拿着接力棒和交接进度，可以暂停后续投递、继续、停止或取消当前回合。
- **协作面板**：
  - **任务**：任务目标、交接进度环、接力图（每次交接是一条弧线，最近一次上有流动的光点）、完成条件、交接记录（点击可跳到对应消息）。
  - **产物**：补丁、文件和测试。
  - **差异**：双行号、语法高亮。
  - **审批**：原生权限请求会写明发起成员、命令和目录。
- **审批提醒**：新请求会从顶部滑入，可以直接处理，也可以到面板里查看。

## 视觉与动效

- 默认深色，同时提供浅色主题。颜色都定义在 `core/theme.dart` 里。
- 每位成员有自己的身份色：Astra 是紫，Sol 是暖橙，Carbon 是青绿。品牌标志是这三颗光球绕核心运行。
- **环境流场**：背景是缓慢漂移的极光色团，加上沿向量场流动的细线。群里越忙流得越快，颜色会靠向正在工作的成员。
- 其他动效：
  - 新消息会把旧消息平滑顶上去。
  - 状态环：忙碌时旋转，等待审批时琥珀色呼吸，排队时变成虚线。
  - 分段选择器的滑块会滑动，数字变化时会滚动。
  - 页面之间有共享轴转场，右栏展开时不挤压内容。
  - 按钮按下会回弹，桌面上悬停时有反馈。
- 尊重系统的“减少动画”设置，应用内也有“减弱动效”开关。毛玻璃在安卓上默认关闭以省电。

## 代码结构

```
client/
  lib/
    core/      主题令牌、动效令牌、格式化
    data/      models（数据模型）· events（事件）· backend（接口）
               mock_backend（演示模拟）· remote_backend（HTTPS + WSS，占位）
    state/     AppController（连接、选择、成员、跨群审批）· RoomController（时间线）
    ui/        connect · shell · sidebar · chat · context · sheets · widgets
  docs/API.md  客户端 ↔ 主机接口契约
  test/        冒烟测试：桌面、平板、手机三种宽度
```

后端和接口按“占位”处理：
- `RoomBackend` 是唯一的接口，界面只依赖它。
- `MockBackend` 完整模拟流式回复、工具调用、审批、接力、暂停、取消和排队，用于演示和开发界面。
- `RemoteBackend` 已按 API.md 写好请求和事件流的骨架，主机服务实现后即可联调。

## 下一步

1. 主机侧：在现有接入层之上实现 API.md 的 REST、WebSocket 和配对，再接上调度器和 SQLite。
2. 联调：先在局域网直连，再走中转服务器，验证断线续传和 `resync`。
3. 客户端：
   - 用 `shared_preferences` 持久化偏好，用 `flutter_secure_storage` 保存令牌。
   - 补齐新建群、切换模型、附件等占位接口。
   - 安卓在后台时，审批提醒需要推送或前台服务。
4. 打包：
   - Windows x64：已可通过 `flutter build windows --release` 构建，或由 `.github/workflows/release-client.yml` 自动打 zip；后续可补 MSIX 或安装包签名。
   - Ubuntu Linux x64：在 Ubuntu 22.04/24.04（或 CI 的 `ubuntu-22.04` runner）执行 `bash client/scripts/build_ubuntu_x64.sh` 产出 `.deb` 与 `.tar.gz`。
   - macOS：需要在 Mac 上构建、签名和公证。
   - 安卓：装好 JDK 17 和 Android SDK 后执行 `flutter build apk`。
