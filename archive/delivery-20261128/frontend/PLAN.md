# Agents 客户端优化与完善方案

2026-11-28 · 交给前端 agent

- **对象**：`client/`，版本 0.2.0+2，`lib` 约 3.9 万行 Dart，Flutter 3.50。
- **相关文档**：后端对应方案见 [server/IMPROVEMENT_PLAN.md](../server/IMPROVEMENT_PLAN.md)（编号 B），调研背景见 [RESEARCH.md](../RESEARCH.md)。
- **依据**：本文只依据代码阅读。当前环境没有 Flutter SDK，没有运行 `flutter analyze` 和 `flutter test`。
- **路径约定**：Dart 路径相对于 `client/lib/`，后端路径从仓库根目录写起。

## 执行约定

- **依赖。** 继续保持零三方运行时依赖。
  - 需要持久化时，用 `dart:io` 写 JSON 文件。
  - `flutter_localizations` 和 `integration_test` 是 SDK 自带的包，可以用。
- **按能力开关。** 新功能的入口按宿主 `GET capabilities` 返回的标志显示。宿主没有提供时，隐藏入口或走兜底，保证连接 0.7 宿主也能用。
- **演示模式同步。** 每个新接口都在 `MockBackend` 里同步实现，保证 `--demo` 能完整演示。
- **测试。** 每项都配 widget 测试或单元测试。性能相关的项附 profile 模式的实测数据。
- **契约。** 以 `server/handoff/openapi.json` 为准。缺的接口写进 `client/docs/BACKEND_REQUESTS.md`，不要在客户端猜字段。

## 现状

**做得好的，保留：**
- `RoomBackend` 是唯一的后端接口，有 Mock 和 Remote 两种实现。
- 消息列表用 `ListView.builder`，配合 `reverse` 和 `findChildIndexCallback`。
- WebSocket 断线后按 `cursor` 续传，重连采用指数退避。
- 发送消息时先乐观插入，失败后用同一个 `clientMessageId` 幂等重试。
- 工作过程卡懒加载，220 ms 合并刷新。
- 处理 ETag 冲突。
- 设备令牌存在 Windows 凭据管理器里。
- 有成套的设计令牌和弹簧动效。

**主要问题：**

| 问题 | 对应项 |
| --- | --- |
| 宿主发来的补丁有一半字段被丢弃，属于契约 bug | F1 |
| 流式输出时，每来一段文字就重新解析整段 Markdown | F2 |
| 只载入最近 80 条消息，无法向上翻页 | F3 |
| 偏好不持久化；Ubuntu 每次启动都要重新配对 | F4 |
| 不能发附件 | F5 |
| 宿主 0.6 已交付的搜索、轮次、`around` 等接口大多没有接入 | F6、F7 |

## 阶段 1：正确性与性能（不依赖后端新接口，约 1–1.5 周）

### F1 修正 `message.updated` 的补丁合并

**现状**
- `data/events.dart:25-39` 只读取补丁里的 `state`、`body`、`thinkingSeconds`、`toolCall`、`deliveries`、`artifactIds` 和 `processRef`。
- 宿主补丁里实际还有以下字段，客户端都没有处理：
  - `to`：交接后改写的收件人，见 `server/room_server/scheduler.py:531`。
  - `toolCalls`：整张工具表，见 `server/room_server/scheduler.py:450`。
  - `deliveryRecords`：带 `replyId` 和 `turnKey`，见 `server/room_server/ledger.py:297`。
  - `excerpt`、`revision`、`updatedAt`。
- 由此造成三个现象：
  - 交接后，消息头仍显示旧的收件人。
  - 没有过程记录的旧消息，工具列表不会更新。
  - 各自作答时，无法给排队中的成员显示占位标签。`BACKEND_REQUESTS.md` 第 12 项宿主已经交付，但客户端没有用上。

**做法**
- 把补丁通用地合并进 `Message`，处理所有已知字段，同时兼容 `toolCall` 和 `toolCalls` 两种形式。
- 按 `revision` 丢弃过期的补丁。
- `MessageDelta` 支持可选的 `offset` 字段（见 B1）：重复的部分直接丢弃；发现缺口时，用 `GET rooms/{r}/messages/{id}` 重新取整条消息。

**验收**
- 用录制的宿主帧写单测：交接补丁到达后，消息头显示新的收件人。
- 乱序到达的补丁被忽略。
- 各自作答时，排队中的成员也有占位标签。

### F2 降低流式渲染开销

**现状**
- `ui/widgets/markdown_text.dart:34` 每次 build 都调用 `_parse(source)` 解析全文。
- `state/room_controller.dart:323-326` 每收到一段增量，都要拼接字符串并给 ValueNotifier 赋值。结果是每段文字都会重建整张消息卡片，并重新解析全文，回复越长越慢。
- 消息卡片后面还有毛玻璃效果。

**做法**
1. 解析结果按“消息 ID + 正文长度”缓存，用 LRU，容量 200。
2. 改为增量解析：已经闭合的块不再重新解析，只从最后一个块的边界开始解析。
3. 合并增量：控制器先缓冲，每帧最多发布一次（用 `SchedulerBinding.scheduleFrameCallback`），或者限制在 30 Hz 以内。
4. 正文用 `StringBuffer` 累积。
5. 流式卡片和玻璃面板各包一层 `RepaintBoundary`。
6. 两位及以上成员同时输出时，自动降低模糊强度。这个行为可以在设置里关闭。

**验收**：在 profile 模式、1440×900 窗口下，让三位成员同时各输出 5,000 字：
- UI 线程和光栅线程每帧耗时的 p90 都低于 8 ms；
- 超过 16 ms 的帧少于 1%。

### F3 历史加载与时间线窗口化

**现状**
- **只取 80 条。** `data/remote_backend.dart:153` 打开圆桌时只拉 `limit=80`。state 和 ui 里都没有向上翻页，更早的消息只能通过 `jumpTo` 逐条取。
- **轮次在本地推导。** 见 `state/room_controller.dart:125`。
- **不处理 `round.updated`。** `data/events.dart` 里没有这个事件的分支。
- **宿主 0.6 已提供的接口：**
  - `GET rooms/{r}/messages?before&after&around&authorId&roundId&includeRoots`
  - `GET rooms/{r}/rounds`
  - `round.updated` 事件

**做法**
- 打开圆桌时，载入最近两轮的完整消息；更早的轮次通过 `rounds` 接口显示成一行摘要。
- 滚到顶部时，翻页加载更早的轮次。展开折叠的轮次时，按 `roundId` 拉取这一轮的消息。
- 成员筛选改用宿主查询（`authorId=…&includeRoots=true`）；跳转到引用的原话改用 `around`。
- 处理 `round.updated` 事件。
- 内存里最多保留约 1,000 条消息，离视口较远的轮次释放掉。

**验收**
- 含 2,000 条消息的圆桌，500 ms 内打开，并且可以一直滚到第一条。
- “只看 Carbon”能显示 Carbon 的全部历史发言。

### F4 偏好与凭据持久化

**现状**
- **偏好不落盘。** `state/settings.dart` 只存在内存里。主题、布局、毛玻璃、减少动画、快捷键和服务地址，每次启动都恢复默认。
- **令牌只在 Windows 上保存。** `data/remote_backend.dart:42`、`:90`、`:108` 都判断了 `Platform.isWindows`，Ubuntu 每次启动都要重新配对。
- **视图偏好不落盘。** 圆桌的筛选、折叠、是否显示事件，也只在内存里。宿主 0.6 已经有按设备保存的 `GET/PATCH rooms/{r}/view`。

**做法**
- **新建 `PrefsStore`。** Windows 存在 `%APPDATA%\Agents\prefs.json`，Linux 存在 `$XDG_CONFIG_HOME/agents/prefs.json`，原子写入。窗口大小和最近连接过的主机也一起保存。
- **Linux 令牌。** 通过 linux runner 的 method channel 调用 libsecret。拿不到时，退回权限为 0600 的文件，并给出提示。
- **忘记此设备。** “忘记此设备”接上已有的 `forgetDeviceToken`。
- **视图偏好。** 接入 `rooms/{r}/view`，450 ms 合并一次再写回，与过程折叠偏好的做法一致。
- **顺手更新文档。** `CLIENT_DESIGN.md` 第 56 行（令牌“只放在内存里”）和 `pubspec.yaml` 的 description 已经过时，一并改掉。

**验收**
- 重启后所有偏好都保留。
- Ubuntu 重新连接时不需要再次配对。

### F5 附件

**现状**
- **宿主侧已就绪。** 发送接口接受最多 16 个 `attachmentIds`（`server/room_server/scheduler.py:75-84`），附件上传接口 0.3 就有了。
- **客户端没接上。** 模型能解析 `attachmentIds`（`data/models.dart:679`），但 `SendMessageRequest` 和输入框都不支持附件，消息里也不显示附件。

**做法**
- **附件按钮。** 在 `windows/runner/host_controls.cpp` 已有的 `pickDirectory` 旁边，加一个 `pickFiles`。
- **拖放。** 在 Windows 和 GTK 的 runner 里各实现一个放置目标。
- **粘贴截图。** Windows 上从剪贴板读取 CF_DIB 格式的图片。
- **上传与芯片。** 上传时显示进度条；已添加的附件以芯片形式显示，可以移除。
- **消息里的附件。** 消息里也显示附件芯片，点开后用文件预览页查看。

**验收**：附上 3 个文件，再粘贴一张截图，然后发送。成员能读到这些附件：在工作过程里可以看到 `attachment_preview` 的调用。

### F6 搜索

**现状**：宿主已经提供 `GET rooms/{r}/search`（FTS5 trigram，覆盖消息和工作过程），但客户端还没有接入。

**做法**
- 按 Ctrl+K 打开命令面板式的搜索框。
- 范围可以选“消息”或“过程”，也可以按作者筛选。结果里高亮命中的部分。
- 按回车后，用 `around` 跳到原消息，并展开对应的过程步骤。
- 宿主返回 `indexing.pending` 时（见 B5），显示“索引中”。

**验收**：搜索工具输出里的一段命令，能跳到并展开正确的过程步骤。

### F7 接入其余已交付的接口

`BACKEND_REQUESTS.md` 里的 17 项，宿主 0.6 已经全部交付。客户端还没有接入下面这几项：

- **批量核对目录**：`POST rooms/{r}/workspaces/verify`。目前“全部核对”是一个一个地发请求。
- **只列目录**：目录选择器传 `type=directory`。
- **续接历史会话**：换回原目录时续接历史会话（第 17 项），按宿主实际采用的方案实现。
- **步骤详情取末尾**：步骤详情支持 `tail`，长日志可以直接取末尾。
- **档案摘要**：`member.profile.updated` 事件已经带档案摘要，收到后不必再请求一次。

动手之前，先对照 `server/handoff/TIMELINE_API.md` 和 `server/handoff/MEMBERS_AND_PROCESS.md` 核对字段。

### F8 资源与生命周期

**现状**
- **控制器只增不减。** 访问过的 `RoomController` 一直缓存到断开连接（`state/app_controller.dart:524`）。收到 `HostReset` 时，所有缓存的控制器同时重新加载（`:609`）。
- **定时器各自为政。** 工作过程卡、流程视图和回合详情，各自开一个 1 秒的定时器：`ui/chat/process_card.dart:125`、`ui/chat/flow_view.dart:415`、`ui/process/turn_detail.dart:242`。
- **频繁测延迟。** 延迟胶囊每 3 秒发一次 REST 请求（`state/app_controller.dart:686`）。
- **错误被吞掉。** 有 7 处 `onError: (Object _) {}` 把错误直接丢弃。

**做法**
- **控制器 LRU。** 只保留当前圆桌和最近访问的 2 张，其余释放。收到 `HostReset` 时，只重新加载可见的圆桌。
- **共用时钟。** 全局共用一个时钟，只在有回合运行时才计时。
- **延迟测量。** 改用 WebSocket 的 ping/pong 测量；或者降到每 15 秒一次，窗口最小化时暂停。
- **错误可见。** 吞掉的错误统一写进诊断日志，影响用户的要给出提示。设置页加一个“复制诊断信息”。

**验收**
- 依次访问 20 张圆桌，内存保持平稳。
- 没有成员在工作时，CPU 占用接近 0。

## 阶段 2：体验（依赖后端阶段 1–2）

| 项 | 依赖 | 宿主未就绪时 |
| --- | --- | --- |
| F9 注意力收件箱 | B29 | 在本地汇总待审批、失败和待核对的消息 |
| F10 审批体验 | B9 | 只显示“允许一次”和“拒绝” |
| F11 提问卡 | B10 | 隐藏 |
| F12 本轮上下文 | B15 | 隐藏 |
| F13 插话 | B24 | 隐藏 |
| F14 成员面板与键盘 | 无 | — |

### F9 注意力收件箱：需要你处理

- 标题栏和侧栏放一个角标，点开就是收件箱。内容按类型分组：审批、提问、待批准的计划、审阅完成、失败或待核对。
- 键盘操作：J/K 上下移动，A 允许，D 拒绝，Enter 打开。
- Windows 通知只为这些事项发出，普通消息不发通知。

### F10 审批体验

- **新选项**：显示“本会话内允许”和“总是允许此前缀”。前缀默认取宿主给出的建议值，可以修改。
- **信息与风险**：显示完整的命令、工作目录和 diff，并标出风险：写到项目以外、联网、删除。
- **批量处理**：同一成员、同一前缀的请求可以批量处理。
- **规则管理**：每位成员有一个规则管理页，可以查看和删除规则。
- **过程卡标注**：被规则自动放行的请求，在过程卡里显示“按规则自动允许 · 规则 #n”。

### F11 提问卡

- 按 `questions` 的结构渲染文本输入、选项和确认。在过程卡和收件箱里都能回答。
- `autoResolutionMs` 显示为倒计时。

### F12 本轮上下文

在工作过程卡里加一节“TA 看到了什么”，列出：
- 本轮包含的消息，可以跳转；
- 附件；
- 看板焦点；
- 记忆分段；
- 估算的 token 数。

这一节用来回答“为什么 Carbon 不知道这件事”这类问题。

### F13 插话

成员正在工作时，可以在工作过程卡或成员行上插话，按 Ctrl+Enter 发送。插话显示为工作过程中的一步。

### F14 成员面板与键盘

参照 Claude Code 的 agent 面板：
- 侧栏里每位成员占一行，显示当前步骤和排队数，可以直接审批。
- 空闲的成员超过 3 位时，折叠成一行。
- 快捷键：Alt+↑/↓ 选择成员，Enter 打开 TA 最近的一个回合，Esc 取消选择。

## 阶段 3：协作能力（对应后端阶段 3）

### F15 看板协作

依赖 B21。

- 输入框新增“看板”发言方式，需要填写目标、参与者和预算。
- 看板条目显示依赖关系、认领人头像、文件归属和完成条件。
- 看板页加一张依赖图，复用 `ui/widgets/flow_graph.dart`。
- 认领和解锁时有动画。

### F16 计划审批卡

依赖 B22。

- 显示计划的步骤、涉及的文件和风险。
- 你可以批准、按步骤留言要求修改，或者拒绝。

### F17 审阅视图

依赖 B23。统一视图、并排视图和块间跳转不依赖后端，可以先做。

- diff 支持统一视图和并排视图，用 n/p 在改动块之间跳转，可以写行内评论。
- 可以从产物或 diff 发起“请 X 审阅”，审阅意见锚定到具体的行。
- 选中若干条评论后，一键“发给作者修改”。

### F18 多成员轨迹视图

参照 Harness 的轨迹视图：
- 一轮讨论里，每位成员一条泳道，标出回合、工具调用、等待审批的时间段和交接。
- 鼠标悬停时显示耗时和 token；点击后跳到对应的过程步骤。
- 在现有的 `ui/chat/flow_view.dart` 和 `ui/widgets/flow_graph.dart` 上扩展。

### F19 其他

| 功能 | 对应后端项 |
| --- | --- |
| 分叉讨论 | B25 |
| worktree 状态，以及“合并回主工作区”（附冲突列表） | B26 |
| 完成门禁的结果 | B27 |
| 圆桌记忆页：带 ETag 的 Markdown 编辑，书记员的修改建议以 diff 显示，由你批准 | B28 |
| 用量面板 | B30 |
| 新建角色时可选 ACP 运行时 | B31 |
| 自动化的列表与创建 | B32 |

## 横切：质量与工程

### F20 拆大文件

| 文件 | 行数 | 拆分方式 |
| --- | --- | --- |
| `ui/sheets/member_admin.dart` | 2,668 | 邀请、档案编辑、目录选择、目录总览 |
| `data/models.dart` | 2,546 | 按领域：消息、过程、成员、项目、文件、补全 |
| `data/mock_backend.dart` | 2,417 | 按功能拆成 mixin |
| `ui/process/turn_detail.dart` | 1,492 | 按区块拆分 |
| `ui/sheets/autocomplete_settings_pane.dart` | 1,424 | 按区块拆分 |
| `ui/widgets/flow_graph.dart` | 1,321 | 布局与绘制分开 |

### F21 契约测试

- 从真实宿主录制每个接口的响应和 WebSocket 帧，存成 JSON 夹具。可以参考宿主侧的 `server/handoff/smoke.py` 和 `server/tests/fixtures/`。
- 测试要覆盖三件事：
  - 每个夹具都能正确解析；
  - 未知事件类型被忽略；
  - `resync` 流程正确。

### F22 无障碍与快捷键

- **现状。** 整个 `lib` 里，`Semantics` 和快捷键相关的写法只有 6 处。
- **语义与焦点。** 图标按钮和状态点都要加语义标签，并整理焦点顺序。新审批到达时，由读屏软件播报。
- **对比度。** 深色和浅色主题都要检查对比度。
- **快捷键。**

| 快捷键 | 作用 |
| --- | --- |
| Ctrl+K | 搜索 |
| Ctrl+Enter | 发送 |
| Ctrl+1 … 9 | 切换圆桌 |
| Ctrl+Shift+A | 打开收件箱 |
| Esc | 关闭面板或取消选择 |

### F23 文案抽取

界面文字目前直接写在代码里。用 SDK 自带的 gen-l10n 把它们抽到 ARB 文件，先只做中文，为以后加英文做准备。优先级最低。

### F24 CI

现在只有发版工作流。需要新增一个 PR 工作流，包含：
- `flutter analyze`
- `flutter test`
- Windows 构建冒烟

## 里程碑

| 阶段 | 内容 | 验收 |
| --- | --- | --- |
| 1 | F1–F8 | 补丁合并正确；三路同时流式不掉帧；2,000 条历史可以完整浏览；偏好和令牌重启后保留；能发附件；能搜索 |
| 2 | F9–F14，随后端就绪逐项打开 | 审批可以按会话或规则放行；收件箱汇总所有需要你处理的事项 |
| 3 | F15–F19 | 见各条验收 |
| 横切 | F20–F24，随各阶段推进 | PR 上自动运行 CI |
