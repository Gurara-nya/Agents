# Windows 客户端与 AgentsHost 接口 v1

**0.7.0 流程与过程窗口**　后端提供按消息 ID 关联的交接、折叠卡用量与最近步骤、文件变更证据和正文版本分页。字段、兼容方式与前端审阅记录见 [流程与独立窗口接入手册](../../server/handoff/FLOW_AND_PROCESS.md)。

**0.6.0 接入变化**　普通成员默认可编辑工作区。检测 `projects.sharedWrites` 后隐藏写锁控件，用 `workspace.writable` 显示席位权限。WebSocket 加 `messageEvents=patch` 后按 `data.patch` 合并字段。0.5 的兼容用法保留如下，新接口与响应示例见 [0.6 接入说明](../../server/handoff/TIMELINE_API.md)。

默认基址 `http://127.0.0.1:18820/api/v1/`。桌面端从同源 `/api/v1/stream?cursor=N` 订阅 WebSocket。除健康检查和配对，所有接口均需要设备 Bearer 令牌。MCP 为独立身份域，使用根路径 `/mcp`。

## 主机及圆桌

| 方法 | 路径 | 输入与结果 |
| --- | --- | --- |
| GET | health | 版本、协议版本与运行时类型 |
| POST | pair | code、deviceName，返回 deviceId、deviceToken。配对码一次有效，超时或连续 8 次错误需从托盘重新获取 |
| DELETE | device | 吊销调用设备 |
| GET | bootstrap | 同一时刻的 cursor、projects、members 和待审批列表 |
| GET | host/runtimes | 真实厂商安装路径、版本与受管子进程 |
| GET | host/sessions | vendor=openai 或 google，可选 cursor、q，Codex 可传 archived=true |
| GET / POST | projects | 列出项目，或通过绝对 path 注册既有 Git 工作树 |
| POST | projects/{p}/rooms | name、goal、memberIds，创建项目内专题圆桌 |
| POST | projects/{p}/git | 刷新共享工作树状态 |
| POST | projects/{p}/git/lock | roomId、memberId；memberId 为 null 时释放本桌写锁，冲突返回 409 |
| GET | rooms/{r} | 最新消息、任务、成员、书记员、会议桌、纪要、审批和产物快照，含 cursor；limit、before 支持消息翻页 |
| POST | rooms/{r}/read | 标记该设备读到此桌当前消息 |
| GET | members | 角色目录，可用 roomId 查询本桌当前状态 |
| POST | rooms/{r}/members/{m}/attach | sessionId、released=true，先经目录发现，校验项目、原 ID 和占用情况 |
| GET | rooms/{r}/members/{m}/history | 已接入角色的原生历史选段及原文摘要值 |
| POST | rooms/{r}/members/{m}/quote | index、hash，只将所选原话发布到圆桌 |
| GET / POST | rooms/{r}/members/{m}/models、model | GET 查询运行时目录，POST model 设置并核对实际模型 |
| POST | rooms/{r}/members/{m}/start、stop、restart、cancel-turn | 成员实例与回合控制。活动回合结束后可停止、重启或换模 |
| POST | approvals/{id}/resolve | optionId 由原生请求生成；重复或过期返回 409 |

## 发言、会议桌与纪要

`POST rooms/{r}/messages` 接受 clientMessageId、body、mode、recipients、replyToId。返回 `202 {id}`。同一 ID 和相同载荷重试返回同一结果。ID 复用为不同请求返回 409。group、direct、fanout、discuss、relay 对应公告、点名、各自答复、互评和顺序接力。后两种读取 `relay.handoffLimit` 与 `relay.doneWhen`，控制接口为 `POST rooms/{r}/relay`，command 支持 pause、resume、stop。

跟踪面板接口为 GET/PATCH `rooms/{r}/board`、POST `rooms/{r}/board/items`、DELETE `rooms/{r}/board/items/{id}`。卡片状态为 todo、doing、review、blocked、done。Git 状态包含 branch、lastCommit、dirtyCount、writeLockRoomId、writeLockMemberId。

GET/POST `rooms/{r}/minutes` 查询双轨记录或追加用户纪要。写入参数为 title、bullets、kind、triggerScribe。GET `rooms/{r}/minutes/export` 返回完整 Markdown；POST `rooms/{r}/scribe/retry` 重试失败的书记员任务。每条记录含 milestoneId、alignedAt、track、bullets、refMessageIds，必要时附 boardItemId、gitRef。

## 成员回合的工作过程（AgentsHost 0.5.0）

成员回复带 `processRef {turnKey, defaultCollapsed}`。客户端按需调用以下接口，路径前缀都是 `rooms/{r}/turns/{turnKey}/process`：

| 方法 | 路径 | 客户端用途 |
| --- | --- | --- |
| GET | （前缀本身） | 画折叠卡。返回平铺的回合摘要（state、model、workspace、startedAt、durationMs、revision、availability、agentSettings），以及 `groups[{id,title,count,states,collapsed}]` 和本设备的 `view` |
| GET | `/steps?group=&offset=&limit≤200` | 展开卡片时一次读完全部步骤。每步字段：id、group、kind、title、status、parentId、时间、attributes、hasText、detailLength、truncated |
| GET | `/steps/{stepId}?offset=&limit≤16384` | 读步骤正文。计划和公开进度在步骤列表到达后自动读取，工具输出在展开时读取。输出增长时从已有长度续读 |
| PATCH | `/view` | 写回卡片、分组、单步的折叠状态，true 表示折叠。客户端合并 450 ms 内的改动后发送 |

`turn.process.updated {roomId, turnKey, memberId, state, revision, group, stepId}` 只是失效通知。客户端只刷新已经显示过的卡片，按 revision 去重，并在 220 ms 内合并刷新。审批步骤通过 `attributes.approvalId` 调用 `approvals/{id}/resolve`。

还缺哪些能力、建议的字段，见 [BACKEND_REQUESTS.md](BACKEND_REQUESTS.md)。

## 成员档案、圆桌名单与工作目录（AgentsHost 0.5.0）

档案在主机上共用；每张圆桌各有一份席位，包括原生会话、工作目录和写锁。下表中“需带 If-Match”的修改，客户端都把上次读取到的 `etag` 原样放进 If-Match。

| 方法 | 路径 | 客户端用途 |
| --- | --- | --- |
| GET | `members?includeArchived=true` | 邀请列表与档案管理。返回不含每轮指令 |
| GET / POST / PATCH | `members/{id}` · `members` | 读取档案（含指令）、新建档案；修改档案或归档、恢复（`archived`）。修改需带 If-Match |
| GET / POST | `host/runtimes/{vendor}/models` · `…/refresh` | 默认模型的候选。`source` 为 `configuredProfiles` 时提示可以刷新 |
| POST | `rooms/{r}/members` | 邀请：`{memberId}` 或 `{profile}`，可附 `workspace: {projectId, relativePath}` |
| DELETE | `rooms/{r}/members/{m}` | 移出本桌，需带 If-Match（取工作区的 ETag） |
| GET | `rooms/{r}/workspaces` | 目录总览，含书记员 |
| GET / PUT | `rooms/{r}/members/{m}/workspace` | 读取或更换目录。PUT 需带 If-Match；成员已有会话时传 `newSession: true` |
| POST | `…/workspace/verify` | 按原生会话 ID 只读核对实际目录 |
| GET | `rooms/{r}/members/{m}/past-sessions` | 因换目录保留的旧会话 |
| GET / POST | `projects/{p}/files?path=` · `projects/{p}/files/directories` | 目录选择器：浏览子目录、新建文件夹 |

**事件。**
- `room.roster.updated`：更新名单。
- `member.workspace.updated`：更新目录。
- `member.profile.updated`：只带修订号，客户端收到后再读一次档案。
- `member.updated`：成员对象带本桌 `workspace`，客户端一并缓存。

**错误码。** 客户端读取错误体 `{error, code, details}`，按 `code` 给出说明：

| code | 含义 |
| --- | --- |
| `session_rebind_required` | 需要确认在新目录开启新会话 |
| `revision_conflict`（412） | 已被修改，重新读取 |
| `member_busy` | 成员忙碌 |
| `workspace_locked` | 成员持有写锁 |
| `directory_not_found` | 目录不存在 |
| `workspace_not_registered` | 目录不属于已登记项目 |
| `member_in_use` | 角色仍在其他圆桌使用 |
| `system_member` | 内置成员或书记员不能执行此操作 |

## 行内 Tab 输入补全（`/api/v1/autocomplete/*`）

客户端在 `GET capabilities` 的 `features` 包含 `autocomplete` 时启用行内灰字补全。全部模型调用、防抢答锚定续写、圆桌上下文组装、缓存、DPAPI 密钥加密与统计托管在宿主后端；前端只负责灰字渲染、动效、快捷键与设置/统计面板。完整契约见 [圆桌行内 Tab 补全接入手册](../../server/handoff/AUTOCOMPLETE.md)。

| 方法 | 路径 | 客户端用途 |
| --- | --- | --- |
| GET | `autocomplete/catalog` | 获取四类服务商（OpenAI / Gemini / 兼容 API 6 预设 / Ollama）、模型候选、风格与推理等级 |
| GET / PATCH | `autocomplete/settings` | 读取或局部更新脱敏补全配置（含 `etag`/`revision`，可选 `If-Match`，不回传明文 Key） |
| POST | `autocomplete/models` | 从官方接口实时拉取并按补全速度排序模型列表（支持未保存表单 `override`） |
| POST | `autocomplete/test` | 测试连通性并返回锚定续写样例（支持 `override`） |
| POST | `autocomplete/predict` | 按当前草稿 `prefix`/`suffix` 及圆桌上下文生成行内灰字建议（支持 45s LRU 缓存与本地兜底） |
| GET | `autocomplete/stats` | 获取持久化统计（预测数、采纳率、平均延迟、缓存命中率、按服务商分布） |
| POST | `autocomplete/events` | 上报 `accept` / `partial_accept` / `dismiss` / `send` 交互事件 |
| POST | `autocomplete/stats/reset` | 清零补全统计 |

## 事件与原生工具

WebSocket 每帧为 `{seq,type,data}`。序号单调递增。客户端丢弃快照序号及之前的重播，收到 resync 时刷新项目与已打开房间快照。message.created 携带完整消息，按同一 ID 替换；message.delta 仅追加公开正文。其他事件包括 member.updated、project.updated、room.updated、task.updated、board.updated、project.git_updated、minutes.appended、scribe.updated、artifact.created、approval.requested、approval.resolved、autocomplete.settings.updated。成员与书记员状态带 roomId。

原生 MCP 工具为 send_message、get_message、artifact_publish、board_get、board_upsert_item、board_set_focus、minutes_append、minutes_list。artifact_publish 将项目内文件按相对路径和 SHA-256 登记，或引用本轮实际终端结果作为测试产物，可关联工作项。服务端根据 Bearer 凭据认定作者和房间。工具调用、引用检索和每次收件人投递在同一房间校验。ACP 的 server/discover 返回 JSON-RPC -32601，通知返回 HTTP 202。
