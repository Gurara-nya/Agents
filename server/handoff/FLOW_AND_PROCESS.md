# Windows 流程图与独立过程窗口 · AgentsHost 0.7

本版兼容 API v1。先读 `GET capabilities`。流程图、文件证据、折叠卡和分页正文分别使用 `rounds.flow`、`turns.fileEvidence`、`turns.activitySummary`、`turns.detailGeneration`。路径都相对 `http://127.0.0.1:18820/api/v1`，使用原有配对设备令牌。

## 流程图

`GET rooms/{roomId}/rounds/{roundId}/flow?limit=100&after={messageId}` 返回 `round,nodes,edges,nextAfter,cursor`。roundId 是发起轮次的用户消息 ID。默认一页 100 条消息，上限 500。待投递席位和交回用户的节点随相关消息附送。分页按消息顺序推进，前端用节点和边各自的 id 合并各页；上一页的父节点可以先以引用显示。

| 图数据 | 含义 |
|---|---|
| `nodes[].id`、`messageId` | 消息节点使用稳定的 `msg:{id}`。排队节点先用预约的回复 ID，占位节点的 messageId 为空。回复写入后沿用同一个节点 ID |
| `edges[].source`、`target` | 均为节点 ID。dispatch 表示初次投递，handoff 表示任务链交接，reply 表示普通回复，post 是成员在本回合中的主动发言，return 指向交回用户的节点 |
| `handoff` | 含 taskId、mode、from、to、n、limit、fromMessageId、toMessageId 和已有证据支持的 fromTurnKey。toMessageId 在交回用户时为空。重复出现的相同成员组合拥有独立边 |
| `nodes[].processRef.summary` | 可以直接绘制回复卡的用量、用时、最近步骤和文件计数 |

普通消息列表也已经兼容现有流程视图。用户根消息同时返回顶层 `mode` 和 `meta.mode`。接力和讨论的系统交接消息包含 `meta.type="handoff"` 与完整交接字段；开始、暂停、恢复和停止事件有独立类型。MCP 主动发言携带 `meta.producerTurnKey`，引用的 `replyToId` 可以属于另一轮。历史数据按已有工作项、任务链和事件记录补齐，可以证明的关系才会作为交接展示。

## 卡片与独立窗口

折叠卡的 `processRef.summary`、实时 `turn.process.updated.summary` 和过程详情的 `summary` 共用字段。实时简报按现有合并周期更新；刚写入步骤时，直接读取的详情可能比上一个推送 revision 更新。

- `recentSteps` 最多四步，按发生顺序排列。含 stepId、group、kind、title、status、at、updatedAt、preview。公开进度摘录最多 160 个 Unicode 码点。
- `usage` 返回原生实际报告的计数。Codex 的 reasoningOutputTokens 属于 outputTokens。modelContextWindow 是模型容量。Antigravity 的 used、size 表示上下文使用量及容量；cachedReadTokens 同时以 cachedInputTokens 提供，cachedWriteTokens 单独返回。缺少的用量字段不显示为零。
- `counts.commands` 为终端及可识别 MCP 调用数，`filesRead` 与 `filesChanged` 按文件计数。`counts.changes` 保持原来的变更步骤计数。
- `GET rooms/{r}/turns/{t}/process` 额外返回 sourceMessageIds 和 sourceMessage。普通回复关联原始公开消息；书记员节点关联有记录的公开引用。sourceMessage.body 最多 4096 个码点，truncated 为 true 时可通过 `GET rooms/{r}/messages/{id}` 读取完整消息。这里展示的是上桌内容。
- 命令步骤的 attributes 可带 command、cwd、exitCode、durationMs、paths、commandActions、server 和 tool。命令与读文件、列目录或搜索动作取自厂商结构化报告。终端正文保持可供 ANSI 渲染的文本。运行时给出工具耗时时 durationSource 为 runtime，同时提供宿主计时 observedDurationMs。

## 文件列表与差异

`GET rooms/{r}/turns/{t}/process/files?offset=0&limit=50` 返回该回合的文件列表、每个文件的操作和来源步骤，以及 changedCount、readCount、proposedCount。文件名按 Windows 路径规则归一，同一文件可同时有读取、修改与提案记录。项目内路径显示为相对项目根的路径。此接口使用保留的原生证据，不读取当前工作树文件内容。

| 字段 | 解读 |
|---|---|
| `id,path,oldPath` | 文件 ID 根据规范化路径生成；重命名另带原路径 |
| `operations,stepIds` | 文件上观察到的操作和来源步骤，可跳回过程时间线 |
| `changed,proposed` | 已应用的变更与待审提案独立。单纯收到提案不会增加 changedCount |
| `basis` | turnDiff 使用厂商的整轮工作树快照；appliedEdits 汇总各次已应用修改的行数。收到快照后又有新编辑时，snapshotPlusEdits 表示混合证据，行数待下一次快照核准。reportedTool、recordedPatch 分别表示仅有工具记录或旧版保留补丁 |
| `additions,deletions,statsComplete` | 二进制或不完整差异的行统计可为空。完整快照覆盖以前的逐项记录，重复上报同一工具 ID 不会叠加 |
| `patchVersion,patchLength` | 用于同一文件跨页一致性，长度按 Unicode 码点计算 |

`GET …/process/files/{fileId}?offset=0&limit=4096&version={patchVersion}` 返回 file、text、offset、endOffset、total、nextOffset。上限 16384 个码点。读取过程中发生变化且携带旧版本时返回 409 turn_file_changed。没有差异文本的读文件记录仍能在列表中查看。

步骤列表与详情默认给出兼容的 `attributes.fileChanges` 元数据和数值 fileCount。需要按当前 Dart `DiffFile.fromJson` 取保留的逐文件 patch 时，可传 `fileFormat=structured`。有可识别文件时 `attributes.files` 为数组；空清单兼容旧客户端的数值回退。每个 patch 的 offset、length 针对该步骤已保留的公开正文。多个步骤可能描述同一操作，文件页和徽标应使用回合文件列表的去重结果。

## 长日志游标

`GET …/process/steps/{stepId}?offset=0&limit=4096` 返回 textGeneration 和 endOffset。继续读取时使用宿主返回的 nextOffset；已到当前末尾、等待流式增长时保存 endOffset。续读可带 `generation={textGeneration}`。厂商重写了已经显示的前缀时，宿主返回 409 step_text_changed，前端清空该步骤并从起点重读。单纯追加保留原代数。Dart 的 `String.length` 是 UTF-16 代码单元数，emoji 等字符会占两个单元。

## 文件定位、卡片阶段与精准停止

`GET capabilities` 顶层的 `localClient` 随当前请求计算。设备端同时检查 `files.revealLocal` 与 `localClient === true` 再显示“打开文件所在位置”。判定要求实际对端为 127.0.0.1 或 ::1，Host 为 localhost 或回环 IP，且没有 Forwarded、Via、X-Real-IP、X-Forwarded-*、CF-Connecting-IP 等转发头。反代接入应保留转发标志。预览、渲染及下载继续使用已有的配对设备接口。

| 方法 | 路径 | 行为 |
|---|---|---|
| POST | `projects/{p}/files/reveal` | 传 `{"path":"src/说明.md"}`。文件由 Windows 资源管理器选中，目录直接打开。返回 `{revealed:true,path,absolutePath}` |
| POST | `rooms/{r}/artifacts/{a}/reveal` | 传 `{}`。file、patch、tests 产物有明确关联且文件仍存在时定位工作树文件。单纯的补丁文本、测试摘要或附件副本返回 409 no_local_file |
| GET | `rooms/{r}/turns/{t}/process/files` | 每项附 `projectId,projectPath,exists`。projectPath 已相对于登记项目根归一，可直接用于 files/preview、render、content 或 reveal。文件删除后仍可返回路径，exists 随磁盘重新检查。工作区外或受保护路径返回 null 路径和 false |
| POST | `rooms/{r}/members/{m}/cancel-turn` | 传 `{"turnKey":"reply_…"}`。活跃回合返回 200 `{cancelled:true,turnKey,scope:"active"}`，最终中断状态随事件送达。排队回合返回 200、scope 为 queued，此时队列及投递状态已提交。已结束、未知或属于其他席位的键返回 409 conflict |

单卡片按钮使用 `deliveryRecords[memberId].turnKey` 或流程投递节点的 `turnKey`。该键在入队时就已分配；replyId 仍在回复实际创建后填写。取消排队卡片会更新来源消息、轮次、成员和过程事件。可以按预约键读取已取消卡片的过程摘要，尚未开始的卡片没有原生执行时间。兼容的无 turnKey 请求只定位该席位当前的活跃回合。

`turns.phase` 支持从消息的 processRef.summary、`GET …/process` 的 summary 及 turn.process.updated.summary 读取相同的字段。sourceAuthorId 是来源消息作者或纪要节点的发起成员。targetMemberIds 是交付对象，phase 含 code、label、fromMemberId、toMemberIds、target 和最多 160 个码点的公开 detail。current、recentSteps 条目带 kind、toolKind、server、tool、detail。业务逻辑使用 code 和稳定成员 ID，label 可直接展示。

| 优先级 | 条件 | phase.code |
|---|---|---|
| 1 | 终态；成功且有实际交付目标 | cancelled、failed、uncertain、delivered、done |
| 2 | 有待处理审批 | awaiting_approval |
| 3 | 正在调用圆桌纪要、跟踪面板、产物、发言工具 | writing_minutes、updating_board、publishing_artifact、handing_off |
| 4 | 运行命令、修改文件、查阅或搜索 | running_command、editing_files、reading_files、searching |
| 5 | 书记员执行纪要、已有流式正文、公开推理活动，或刚收到任务 | writing_minutes、responding、thinking、received_task |

Codex MCP 与动态工具、Agy 工具的公开参数保存在 attributes.arguments（至多 4096 字符的 JSON 文本或摘要），短预览为 inputSummary。工具文本结果经过脱敏并沿用步骤详情上限。写纪要、更新面板、发布产物和发言会产生 kind=roundtableAction 的宿主语义步骤，含 server=roundtable、tool、脱敏参数和 resultSummary，并按动作携带 targetMemberIds、boardItemId、artifactId、minuteId、milestoneId 或 messageId。有唯一可核对的原生工具步骤时，通过 parentId 关联。原生工具计数沿用既有口径，运行阶段、公开摘要和步骤详情遵守原采集限额。

定位失败可按 code 区分。403 local_only 表示当前连接不满足本机直连判定；404 file_not_found 表示项目文件或目录已不存在；409 no_local_file 表示产物没有可定位的工作树文件；路径校验仍可能返回 400 invalid_path 或 403 protected_path。Windows 启动器失败返回 502 reveal_failed，非 Windows 平台返回 501 reveal_unavailable。

## 前端审阅记录

- 原生详情窗持有创建时的 RoomController 和消息对象。退出连接时主控制器会释放这些对象，窗口注册表没有对应的关闭调用，窗口键也没有主机标识。切换主机前应先关闭该连接的详情窗，避免显示上一个连接的内容。[app_controller.dart](../../client/lib/state/app_controller.dart) · [app_windows.dart](../../client/lib/ui/windows/app_windows.dart)

- 流程视图目前按 from/to 角色组合查找首条交接。同一对成员多次交接时，使用后端边的消息 ID 和 n 才能显示正确序号。 [flow_view.dart](../../client/lib/ui/chat/flow_view.dart)
- 过程控制器当前用已拼接字符串的 length 计算续读位置，且会把同长度的最终输出当成原文。请使用上面的宿主游标和代数。 [turn_process.dart](../../client/lib/state/turn_process.dart)
- 运行设置页仍可能显示“未持有写锁时按只读运行”。在启用 projects.sharedWrites 的宿主上，界面应展示 effective.accessMode 和 workspace.writable。 [member_admin.dart](../../client/lib/ui/sheets/member_admin.dart)
- 流程卡当前调用 ensureSteps，ProcessRef 模型仅读取 turnKey 和 defaultCollapsed。直接消费 summary 的 recentSteps 和 usage，可让折叠卡省掉逐卡读取全部步骤的请求。 [flow_view.dart](../../client/lib/ui/chat/flow_view.dart) · [models.dart](../../client/lib/data/models.dart)

本次 Windows 源码快照通过 Flutter 静态分析和 x64 Release 编译。现有 Flutter 测试为 26 项通过、2 项失败。timeline_test 的日志记录了对“工作过程”的点击未命中标题；flow_view_test 已打开 TurnDetail，窗口里存在待审批状态和测试命令，但预期的整条审批标签未被找到。这两项均为演示数据的 Widget 测试，建议前端分别核对点击命中区域、可滚动区域内的查找与标题文字。[timeline_test.dart](../../client/test/timeline_test.dart) · [flow_view_test.dart](../../client/test/flow_view_test.dart)

真实客户端/宿主的跨语言验收入口为 `python server/tests/windows_flow_client_acceptance.py`。脚本复制当前 Flutter 源码到临时目录，用 RemoteBackend 的正常 HTTP 方法验证消息、流程、文件和 Tab 补全。测试模型位于回环地址，测试用的房间、设备和凭据均留在临时目录。
