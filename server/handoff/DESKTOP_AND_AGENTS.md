# 原生项目、成员设置与消息显示

AgentsHost 使用 `http://127.0.0.1:18820/api/v1`。前端复用配对设备的 Bearer 令牌，路径由运行主机的操作系统解释。API 的完整类型、可选字段和状态码见 [openapi.json](openapi.json)。

## 从空目录开始

1. 调用 `POST projects/init` 创建本地 Git 仓库，或用 `POST projects` 登记已有仓库。
2. 调用 `POST projects/{p}/rooms` 创建圆桌。主机按成员名单准备所需的 Codex 或 Antigravity 桌面项目，使用实际的 Git 根目录。纯人工或自定义 ACP 圆桌可以独立就绪，书记员在需要处理纪要时调用自己的运行时。邀请成员和显式切换工作目录也会触发准备。
3. 调用 `POST rooms/{r}/start` 等待这次准备完成并读取逐成员结果。它可以重复调用，返回 `ready` 或 `partial`。读取 `GET projects/{p}/native-projects` 和 `GET rooms/{r}/members/{m}/native` 可刷新单张卡片。修复运行时登录、项目根目录或桌面登记后可再次启动。
4. `GET rooms/{r}/workspaces` 同时列出项目根、配置目录、原生回读目录和绑定会话。书记员以只读模式使用项目根。不同圆桌即使复用同一成员配置，也各自维护独立会话 ID。

宿主通过原生项目 ID 和会话 ID 关联席位。项目名相同或目录前缀重叠时，必须匹配解析后的完整根目录。成员显式调到其他项目后，原生会话归入该成员实际使用的项目。每个厂商故障单独返回；前端显示对应的 `code`、`error` 和重试操作。

| 字段 | 前端含义 |
|---|---|
| `nativeProjectId` | 厂商本机运行时项目 ID |
| `desktopProjectId` | 当前桌面认识的项目 ID。Windows Codex 会给同一项目分配独立的侧栏 ID |
| `desktopStatus` | `registered` 表示桌面项目登记已核实。`awaitingDesktopRegistration` 表示运行时已有项目，当前 Windows 客户端尚待登记 |
| `sessionId` | 该席位独立的原生会话 ID |
| `nativeVisibility` | `listed` 表示原生项目历史返回了该会话。Codex 新建的空会话可能为 `afterFirstMessage`。DS 席位使用 `runtimeManaged`，在席位的工作目录启动或恢复 Harness 会话，并返回原生 `sessionId` |
| `desktopAssignment` | 已观察到的桌面显式归属 ID。Codex 也可以按原生项目自动归组，此时单个席位的显式回执可为空 |
| `desktopLink` | Codex 的本机会话深链，适合在用户点击“打开原生会话”时使用 |

显式启动圆桌时，若桌面尚未登记项目，宿主会调用一次官方 Codex 桌面入口。传 `{"openCodex":false}` 可在后台准备。宿主每 30 秒核对桌面登记，目录首次登记后会重绑到桌面确认的项目。Windows Codex 第一次打开目录可能要求信任。提供“在 Codex 打开项目”按钮调用 `POST projects/{p}/native-projects/open`。若当前客户端仍显示待登记，可在其“文件 → 打开文件夹”选择 API 返回的项目根，并完成该目录的信任提示。完成后调用 `POST projects/{p}/native-projects/sync` 和 `POST rooms/{r}/start`。已打开的旧版侧栏若还缺某个成员，可用 `desktopLink` 打开会话，再用桌面的“聊天操作 → 移至项目”。界面分别显示原生项目的登记状态与桌面显式归属回执。后端保留原生应用对目录信任的确认流程。

Antigravity 使用桌面项目和桌面会话库。旧版 CLI 席位按原会话 ID 迁入，原历史保留。宿主仅迁移空闲且能验证格式的单个会话；先在隔离目录生成新的原生项目元数据，复制历史记录，经原生客户端重新打开并检查步骤数和项目成员身份后原子发布。目标已有不匹配会话时返回冲突。原 CLI 历史也保留。已打开的 Antigravity 窗口可能缓存旧的会话列表；下次重新打开桌面可读取新索引。旧书记员在宿主私有目录工作时会迁到项目根。若 Codex 桌面仍持有已结束会话的写入权，宿主通过原生分叉保留全部历史回合，核对后绑定新 ID，原 ID 记入 past-sessions。宿主所用的本地项目接口取决于已安装的 Antigravity 版本。

## 成员设置

先读 `GET rooms/{r}/members/{m}/settings`，再按返回的 `vendor` 和模型调用 `GET host/runtimes/{vendor}/models/{model}/options`。选择器使用该模型返回的 `reasoningEfforts`、`defaultReasoningEffort`、`approvalPolicies`、`approvalsReviewers` 或 `agyModes`。查询参数 `refresh=true` 可重新读取厂商选项。自定义角色的名称、职责提示、默认模型和外观来自成员配置接口，详见 [成员和工作目录](MEMBERS_AND_PROCESS.md)。

| 控件 | 序列化方式和生效条件 |
|---|---|
| 思考等级 | `reasoningEffort` 取当前模型提供的值。传 `null` 恢复原生默认值。切换模型而未同时指定等级时恢复新模型默认 |
| 访问范围 | `accessMode` 可为 `inherit`、`read-only`、`workspace-write` 或 `danger-full-access`。最后一项是“完全访问”，可能读取或修改项目以外的本机文件 |
| Codex 谁审批 | “我来批准”使用 `approvalsReviewer: "user"`。“帮我批准”使用 `"auto_review"`，由原生审查器判断请求，可能拒绝 |
| Codex 何时请求 | `approvalPolicy` 可为 `untrusted`、`on-request`、`never`。`never` 表示不发起提升审批。沙箱、审批策略及审查人都是独立字段 |
| Antigravity 交互方式 | `agyMode` 使用本模型原生目录返回的值，例如 `plan`、`default`、`accept-edits`、`auto`。权限请求仍由 ACP 原生协议处理 |
| Antigravity Turbo | `agyTurbo` 是独立布尔开关。启用时以 `--dangerously-skip-permissions` 启动该成员的进程。只读访问和书记员强制关闭，`null` 恢复默认值 `false` |
| Antigravity agent | `agentName` 接受本机已安装的 agent 名称，可用官方 `agy agents` 查看。传 `null` 恢复默认。宿主将名称作为独立启动参数传入 |
| 默认编辑权限 | 普通席位使用 `workspace-write`，书记员使用 `read-only`。多个成员和设备可以共同编辑。显式只读、计划模式及完全访问的选择按席位独立生效 |

`PATCH rooms/{r}/members/{m}/settings` 使用最新的 `If-Match`。遗漏版本返回 428，过期返回 412；不适用的模型选项返回 400，处理中返回 409。宿主重新连接原生会话并读回模型、等级和运行策略。Antigravity 的沙箱证据来自启动开关与原生模式。选项或原生应用失败时保留之前的设置。前端应并列展示 `requested`（保存值）、`effective`（按角色与访问设置计算的目标）、`applied`（当前进程回读）和 `lastApplied`（含时间的上次回读）。当前没有进程时 `applied` 为空。

```js
const settings = await host.agentSettings(roomId, memberId);
const options = await host.modelOptions(settings.vendor, settings.requested.model);
await host.updateAgentSettings(roomId, memberId, {
  reasoningEffort: options.reasoningEfforts.includes("high") ? "high" : null,
  accessMode: "workspace-write",
  approvalsReviewer: "auto_review",
  approvalPolicy: "on-request"
}, settings.etag); // Codex 成员
```

## Agy 模型目录与原生状态

从 `GET /api/v1/capabilities` 的 `features` 检查 `agy.richOptions` 与 `agy.turbo`。模型目录使用 `GET /api/v1/host/runtimes/{vendor}/models`，主动更新使用同一路径下的 `POST /refresh`。两者返回的 `modelDetails` 与 `models` 一一对应，按相同顺序排列。示例中的值用于说明字段类型。

```json
{"models":["gemini-4-carbon"],"modelDetails":[{"id":"gemini-4-carbon","name":"Gemini 4 Carbon","description":null}]}
```

`GET /api/v1/host/runtimes/{vendor}/models/{model}/options` 在原有选项上增加以下字段。前端使用 `name` 展示，提交模型时使用 `id`，提交模式时使用 `value`。Google 从当前模型的 ACP 配置读取选项。OpenAI 的 `modelName` 取运行时展示名或模型 ID，`supportsTurbo` 为 `false`，`defaultAgyMode` 为 `null`，两个明细数组均为空。已有目录缺少展示名时使用 ID，刷新目录会读取厂商元数据。

```json
{
  "modelName": "Gemini 4 Carbon",
  "defaultAgyMode": "default",
  "agyModeDetails": [{"value":"default","name":"Default","description":null}],
  "supportsTurbo": true,
  "extraConfigOptions": [
    {"id":"compact","name":"Auto Compact","description":null,"type":"boolean","currentValue":false,"options":[]},
    {"id":"style","name":"Style","description":null,"type":"select","currentValue":"short",
     "options":[{"value":"short","name":"Brief","description":null,"group":"Tone"}]}
  ]
}
```

`currentValue` 支持字符串、布尔值和 `null`。`options[].group` 仅在选择项有分组时出现。`extraConfigOptions` 供展示，成员设置的可写字段以 OpenAPI 的 `AgentPatch` 为准。目录探测复用专用会话，目录缓存没有会话 ID 或恢复失败时，宿主会新建目录会话并保存新 ID。

Google 席位的 `requested.agyTurbo` 和 `effective.agyTurbo` 始终为布尔值。运行时的 `applied` 和 `lastApplied` 对象包含 `agyTurbo` 与 `skipPermissionsFlag`，后者表示启动命令实际携带了跳过审批的参数。空闲且进程已退出时 `applied` 为 `null`。成员设置 PATCH 使用 `If-Match`，非布尔或非空的其他类型返回 `400 unsupported_setting`，为书记员启用 Turbo 返回 `400 scribe_read_only`。

| ACP 通知 | 可读取的字段 |
|---|---|
| `agent_thought_chunk` | `group=progress`、`kind=summary` 的折叠步骤接收公开文本，卡片使用 `summary.latestNarration.text`。每步正文最多 65,536 个码点 |
| `config_option_update`、`current_mode_update` | `member.settings.updated` 的 `applied.model`、`applied.reasoningEffort`、`applied.agyMode` 反映原生变更。执行中的回合也更新 `agentSettings` 并记录 `kind=modelChange` |
| `session_info_update`、`available_commands_update` | `kind=sessionInfo` 的 `attributes` 含已报告的 `title`、`updatedAt`。 `kind=availableCommands` 使用 `attributes.commandCount` 及正文中的命令名和说明 |
| `notice`、`compaction` | `kind=notice` 的步骤标题、正文及 `attributes.severity` 表示通知；`kind=compaction` 的 `attributes.compactionId`、可选 `attributes.status` 与步骤正文表示压缩进度和摘要 |
| `session/request_permission` | 审批选项形如 `{"id":"原生选项 ID","label":"显示名称","kind":"allowAlways"}`。`kind` 可为 `allowOnce`、`allowAlways`、`rejectOnce`、`rejectAlways`，提交审批时原样回传选定的 `id` |
| `result.usage.thoughtTokens` | 回合的 `summary.usage.reasoningOutputTokens` 和用量步骤的 `attributes.reasoningOutputTokens` 使用原生整数计数，零值保留 |

工具步骤在 `rawInput` 缺失时读取 ACP 的 `args`。Windows 盘符路径会去掉 ACP 附加的前导斜杠。使用文件记录的 `projectId` 与 `projectPath` 打开项目预览。

## 结构化正文和折叠过程

`GET rooms/{r}/messages/{id}/parts?offset=0&limit=40` 返回 `formatVersion: 1` 和按块分页的语法树。`offset` 按顶层块计数，`limit` 为 1–100。段落、标题、引用、嵌套列表、任务清单、表格与单元格、代码、diff、加粗、强调、行内代码、链接、图片和成员提及均有结构化节点。代码语言原样提供，长代码块有 `defaultCollapsed`。根节点 `lineStart/lineEnd` 是从 1 开始的闭区间；`start/end` 是原文 Unicode 码点的半开区间。列表序号见 `startNumber`。

渲染节点时使用文本节点。链接和图片由 `target.type` 区分 HTTP(S)、邮件、锚点或相对路径。无目标的内容保留为文字。相对项目文件通过已有的受权预览端点打开。附件使用响应中的 `attachmentIds`。消息的 `to` 决定投递，正文的 `mention` 只用于显示。流式更新可先显示原始文本，在消息更新或结束后读取解析结果。`If-None-Match` 命中返回 304。

`processRef.turnKey` 连接到现有的 `/turns/{turnKey}/process` 接口。过程卡片展示计划、厂商公开摘要、工具、文件变更、审批、用量和错误；按设备保存折叠偏好。新回合保存启动时实际采用的 `agentSettings`。旧记录继续展示当时可取得的过程数据。

可订阅 `native.project.updated`、`member.native.updated`、`member.settings.updated`、`room.updated` 和原有消息、过程事件。WebSocket 重连与文件预览的完整协议见 [前端交付手册](FRONTEND_HANDOFF.md)。
