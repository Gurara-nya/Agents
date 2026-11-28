# Windows 宿主 0.8 前端交付手册

前端只连接已配对的宿主。下列路径均以 /api/v1 为前缀，HTTP 使用设备 Bearer，成员进程只持有自己席位的 MCP Bearer。首次连接读取 GET capabilities，按 features 开启入口。完整的可执行契约和字段定义见 [OpenAPI](openapi.json)，调用示例见 [JS 客户端](agents-client.mjs)。历史客户端仍可使用默认快照和 WebSocket 的 legacy 模式。

## 快照、增量和错误处理

| 场景 | 客户端行为 |
|---|---|
| 打开大房间 | 有 snapshot.v2 时请求 GET rooms/{roomId}?shape=v2。首屏取最近 50 条纪要、50 个产物、最多 200 个待批和 20 个已处理审批。产物列表一律省略 diff 正文，包括 1 字节的补丁。diffBytes 按 UTF-8 字节计。按返回游标获取更多纪要、审批，按 artifactsNextOffset 获取下一页产物。详情和下载仍走产物资源接口。 |
| 追加文字 | message.delta.offset 是 Unicode 码点位置。Dart 可用 runes.length。已收区段跳过，出现缺口重读消息。用 revision 过滤旧补丁。 |
| 工具多次更新 | messagePatch.toolCall 支持按 patch.toolCall.id 插入或更新，patch.toolCalls 替换整组。列表只保留 400 个字符的输出尾部，步骤详情提供保留的完整输出。 |
| 实时流和断线 | WebSocket 握手可选 messageEvents=live，默认客户端仍可用 patch。全部在线连接选 live 时，文字增量在内存分发，正文按段写入检查点。重连补发活动正文。内存窗口或宿主重启导致游标失效时收到 resync，重拉快照并从快照游标继续。 |
| 搜索 | GET rooms/{roomId}/search 返回 indexing.pending。结果可即时显示，待索引数量大于零时可稍后刷新。 |
| 异常 | 读取状态码、code、details 及 X-Request-Id。编辑规则或配置前保存响应 ETag，写入时原样放入 If-Match。 |

例如，GET rooms/r?shape=v2 返回的以下字段可直接驱动列表和分页按钮。游标为 null 时已到该列表末尾。此处仅展示与分页相关的字段。

~~~json
{"minutesCursor":"min_50","artifactsNextOffset":50,"pendingApprovalsCursor":null,"resolvedApprovalsCursor":"ap_20","artifacts":[{"id":"patch_8","roomId":"r","kind":"patch","title":"解析修复","authorId":"sol","createdAt":"2026-11-28T10:30:00Z","diffBytes":8192,"additions":12,"deletions":3}],"questions":[]}
~~~

### 审批和用户提问

设备读取 GET rooms/r/members/sol/approval-rules 后，以返回的 ETag 提交同一路径的 PUT。

~~~json
{"rules":[{"id":"local-tests","match":"commandPrefix","decision":"allow","prefix":["python","-m","pytest"]}]}
~~~

~~~json
{"roomId":"r","memberId":"sol","revision":2,"etag":"\"rules-2\"","rules":[{"id":"local-tests","match":"commandPrefix","decision":"allow","prefix":["python","-m","pytest"]}]}
~~~

审批卡携带 risk、suggestedRule 和原生 options。POST approvals/{approvalId}/resolve 使用选项的 id。用户选中 allowPrefix 时可提交更具体的 prefix。已记录的自动决定可在 approvals/policy 步骤核对。宿主收到的请求先检查项目范围和禁止操作，再判断席位规则。显式选择完全访问的原生进程按厂商沙箱设置运行。

收到 question.requested 后按 questions 中的类型渲染。POST questions/{questionId}/answer 的例子如下。密码值只送回提出问题的原生请求，持久化处脱敏。超时或连接结束会关闭卡片，重连可用 GET rooms/r/questions 核对状态。

~~~json
{"answers":{"choice":["继续"]}}
~~~

例如，选择原生提供的 allowPrefix 选项时，POST approvals/ap1/resolve 可发送以下正文。成功返回 204，该席位的 approval.rules.updated 和 approval.resolved 更新列表。

~~~json
{"optionId":"allowPrefix","prefix":["python","-m","pytest","-q"]}
~~~

问题卡通过列表或 question.requested 给出。下例展示单选问题的待回答状态。

~~~json
{"id":"q1","roomId":"r","memberId":"sol","turnKey":"m5","stepId":"s1","method":"item/tool/requestUserInput","questions":[{"id":"choice","type":"string","header":"继续执行","question":"是否继续？","required":true,"isSecret":false,"isOther":false,"options":[{"label":"继续","description":""}]}],"isBlocking":true,"autoResolutionMs":60000,"state":"pending","answer":null,"createdAt":"2026-11-28T10:30:00Z"}
~~~

POST questions/q1/answer 成功返回同一问题对象，state 变为 answered，同时发出 question.answered。取消时发送 {"cancel":true}。

| HTTP | code | 处理 |
|---|---|---|
| 400 | invalid_rules、invalid_rule_prefix、invalid_answer | 标出无效规则、前缀或答案后重新提交 |
| 404 | approval_not_found、question_not_found | 从列表移除失效本地缓存 |
| 409 | approval_closed、question_closed | 卡片已处理或原生连接已结束，刷新状态 |
| 409 | board_version_conflict | details.currentVersion 和 details.item 是当前值，重新合并编辑 |
| 412 | revision_conflict | 重新 GET，向用户显示发生冲突的修改 |
| 428 | precondition_required | 使用资源最新的 ETag |

## 工作项、计划和审阅

| 能力位 | 接口和语义 |
|---|---|
| board.collaboration、board.acceptanceGate | POST rooms/r/messages 可发送 mode=board。依赖满足后由空闲席位认领。每个工作项有独立版本、claimedBy、claimedAt、paths 和创建时授权。配对设备可提供 acceptance.argv，成员可提供文字条件。运行中状态为 review，验收结果带 argv、退出码、输出尾部和策略规则。失败回到 doing 并在剩余预算内反馈给原成员。 |
| board.expectedVersion | POST 或 PUT rooms/r/board/items 接受工作项版本。PATCH rooms/r/board/focus 接受看板版本。MCP task_create、task_claim、task_update 作用域限当前看板授权。handoff 的目标必须是本任务的其他参与者。GET rooms/r/tasks 查询并行任务。 |
| plans.gate | PATCH rooms/r/members/m/settings 保存 planGate 和原设置 ETag。off、onWrite、always 控制首轮原生只读执行。成员通过 plan_submit 写入步骤、文件和风险。GET rooms/r/plans 查询。POST plans/{id}/resolve 接受 approve、revise 或 reject，可附 comments 和 expectedVersion。批准只绑定到返回的 followupTurnKey，目录或策略改变需重新审核。 |
| reviews | POST rooms/r/reviews 的 target 可以是本桌 artifactId、turnKey 或本项目 Git base..head，另传 reviewerId 和 focus 数组。Codex 用原生 review/start，审阅回合只读。GET rooms/r/reviews/{id} 返回评论。成员用 review_comment，用户用 POST rooms/r/artifacts/{id}/comments。POST rooms/r/reviews/{id}/forward 携带 commentIds，把选中的批注作为新消息送回作者。 |
| discussion.signal | 可提交 stance、blockingConcerns、readyToConverge，原 converged、summary、disagreements 形式也有效。task.updated 与 round.updated 含当前 convergence，交接摘要进入纪要。 |
| turn.context、turns.steer | GET rooms/r/turns/{turnKey}/context 返回宿主实际提交的文本、来源、charCount、estimatedTokens 和可折叠的 segments。POST rooms/r/members/m/steer 要求匹配活动 turnKey。返回 live 表示已热注入，queued_next_turn 表示已排入下一回合。重复请求可使用相同 clientMessageId。遇到原生回执不明可用相同编号查询。 |
| attention | GET attention，可传 roomId。pending 审批、提问、计划、完成审阅、失败回合、验收或书记员异常和记忆提案统一返回 items、counts。收到 attention.updated 时重读。Message.purpose 使用 normal、decision_needed、blocker、handoff_to_user。systemPurpose 标记系统消息用途。 |

~~~json
{"clientMessageId":"board-1","mode":"board","body":"补齐导入流程","recipients":["sol","astra"],"board":{"budget":6,"items":[{"id":"parser","title":"修复解析","paths":["src/parser.py"]},{"id":"cases","title":"验收样例","dependsOn":["parser"],"acceptance":{"argv":["python","-m","pytest","-q"]}}]}}
~~~

~~~json
{"path":"src/parser.py","line":36,"side":"right","severity":"warning","body":"缺少空输入用例","suggestion":"为现有测试补一个空字符串分支。"}
~~~

## 工作目录、记忆和主机管理

| 能力位 | 接口和语义 |
|---|---|
| rooms.fork | POST rooms/r/fork 提交 fromMessageId、name，可传 clientRequestId。返回新 roomId、源消息、新消息 ID 和复制数量。公开消息、关联附件及截至该点的纪要映射到新桌。历史增量已经清理且无法还原当时仍在输出的消息时，partialMessageIds 列出涉及的源消息。Codex 有可核验的源会话和回合时使用 thread/fork 到该回合，其他席位首次运行时带入公开摘要。 |
| workspaces.worktree | 席位 settings.isolation 可选 shared 或 worktree。默认 shared。隔离目录位于宿主数据目录的 worktrees/{room}/{member}，分支为 agents/{room}/{member}。workspace 返回 configuredCwd、worktreeRoot 和 baseCommit。GET rooms/r/members/m/merge 预检，POST 同一路径提交 action=merge。脏工作树或冲突返回 409 及明细。切回 shared 后可对已合并且干净的工作树执行 abandon；移除席位时也检查未保存的工作。 |
| rooms.memory | GET/PUT rooms/r/memory 读写 markdown，PUT 需要 If-Match。书记员可随一批节点提出记忆修改。GET rooms/r/memory/proposals 返回 diff 和 baseEtag。POST rooms/r/memory/proposals/{id}/resolve 接受 approve 或 reject。批准的记忆进入当前桌后续提示词和 exports/{room}/MEMORY.md。 |
| host.diagnostics、host.health | GET host/diagnostics 返回主机、原生版本、脱敏错误和数据体积。GET host/health 及 host.health.updated 提供 degraded、failures 和 nextRetryAt。书记员、简报、镜像、索引、Git、原生项目准备和验收使用可恢复队列。 |
| rooms.warm、host.settings、host.storage | POST rooms/r/warm 可带 memberIds，返回逐席位启动结果。GET/PATCH host/settings 管理默认成员、书记员模型、预热保留时间、并发、上下文预算和过程保留期限。GET host/storage 标明按 SQLite 页或逻辑字节统计的口径。retentionDays 和 retentionTurns 默认均为 0，启用后退休回合保留 legacy 摘要。 |
| host.usage | GET usage?roomId=r&from=2026-11-01&to=2026-11-28，日期含两端。groups 按圆桌、成员、模型、UTC 日期统计 token 和耗时，measuredTurns 区分实际获得的计量。复用已启动的 Codex 获取账户限额；limitsStatus、checkedAt 表示是否取得和时间。 |
| runtimes.acpProfiles | GET/POST host/acp-profiles，GET/PATCH/PUT/DELETE host/acp-profiles/{id}。每个注册项指定本机可执行文件绝对路径、args、独立 readOnlyArgs、models 和登录说明。默认停用。用户核对条款后设置 enabled 和 termsAcknowledged。成员档案使用 vendor=acp:<id>。会话、取消、审批、提问和 MCP 身份均归属具体席位。 |
| host.automations | GET/POST automations，GET/PATCH/DELETE automations/{id}。weekdays 使用 ISO 1–7，time 为 HH:MM，timezone 使用 IANA 名称。同一当地日期和时间只生成一个轮次。宿主运行并跨过指定分钟时触发。GET/PUT rooms/r/proactive 管理 off、observe、auto。先用 GET rooms/r/suggestions 查看并 POST rooms/r/suggestions/{id}/review 复核观察，才可启用 auto。 |

~~~json
{"name":"周五核对","roomId":"r","prompt":"请汇总尚未完成的验收项","mode":"direct","recipients":["sol"],"timezone":"Asia/Shanghai","weekdays":[5],"time":"17:30","enabled":true}
~~~

## 前端验收入口

1. 使用旧的快照请求、旧 WebSocket 模式连接一次，再按 features 切换各入口。
2. 经真实 HTTP 完成审批规则 ETag 冲突、问题关闭、看板版本冲突、计划批准、行内批注和记忆冲突。支持的请求字段和响应以运行中宿主的 GET openapi.json 为准。
3. 在同一条回合对照 turn.context、过程步骤和最终消息。分别断开重连 patch 和 live 流，核对最终 Unicode 正文及工具列表。
4. 在临时 Git 项目验证 worktree 的路径、基线、未提交变更保护和合并。所有本轮实测结果见 [验收记录](IMPROVEMENT_VALIDATION.md)。
