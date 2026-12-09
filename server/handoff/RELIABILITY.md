# 后端可靠性接口 · 阶段一

路径均以 `/api/v1` 为前缀。配对设备继续使用 Bearer。0.2.0+2 客户端沿用默认快照和原事件模式。

| 能力 | 请求或事件示例 |
|---|---|
| `snapshot.timeline` | 1.3.1 起可请求 `GET rooms/r?shape=v2&include=timeline`。响应的 `timeline.view` 是本设备的视图偏好，`timeline.rounds` 是倒序的首批 30 个轮次及 `nextBefore`。两者和消息共用外层快照游标。未提供相应字段时，客户端分别使用原有的 `/view` 和 `/rounds` 接口 |
| `messages.deltaOffset` | `message.delta {"roomId":"r","messageId":"m","offset":20,"text":"继续","revision":4}`，offset 按 Unicode 码点计数。客户端丢弃重复前缀，发现缺口时读取单条消息。补丁中的集合仍然整表替换，工具摘要最多保留 400 字，全部输出走过程步骤接口 |
| `snapshot.v2` | `GET rooms/r?shape=v2` 返回最近 50 条纪要、50 个产物元数据、待处理审批页和最近 20 条已处理审批。通过 minutesCursor、artifactsNextOffset、pendingApprovalsCursor、resolvedApprovalsCursor 续页。审批的 compact 表示可通过详情读取变更 |
| `snapshot.v2` | `GET rooms/r/minutes?limit=50&before=min_id` → `{roomId,entries,nextBefore}`；`GET rooms/r/approvals?state=pending&limit=40` → `{roomId,items,nextBefore}`。单个审批为 `GET rooms/r/approvals/{id}` |
| `search.background` | 搜索结果增加 `{"indexing":{"pending":120},"items":[…]}`。主机每两秒最多索引 200 行，使用独立连接和小事务。查询可立即显示最近的匹配，后台追平后可重查 |
| `approvals.rules` | `GET/PUT rooms/r/members/sol/approval-rules`，PUT 携带最新 If-Match，例如 `{"rules":[{"match":"commandPrefix","prefix":["python","-m","pytest"],"decision":"allow"}]}`。项目相对路径规则使用 `{"match":"pathGlob","glob":"src/*.py","decision":"ask"}`。事件为 approval.rules.updated |
| `approvals.rules` | 审批返回 risk、suggestedRule 和原生可用选项。按前缀决定时 `POST approvals/{id}/resolve {"optionId":"allowPrefix","prefix":["python","-m","pytest","tests"]}`。前缀以参数为单位，设备可进一步收窄。自动决定在审批步骤内记录 ruleId。规则只作用于实际送达宿主的原生审批请求 |
| `questions` | `question.requested` 与 `question.answered` 携带同一张提问卡。`POST questions/{id}/answer {"answers":{"choice":["继续"]}}`，原生表单类型按字段给值。设备可提交 `{"cancel":true}`。到期或重启后不重放旧回包。秘密字段仅向当前原生请求返回，数据库、事件和快照使用脱敏值 |
| `discussion.signal` | MCP `discussion_signal({"converged":true,"summary":"试验达标","agreements":[],"disagreements":[],"openQuestions":[]})`，限当前互评席位。结论记录在交接链和参会纪要 |
| `board.expectedVersion` | 设备或 MCP 写工作项时可带 `expectedVersion`，创建时为 0。重复提交相同写工具以当前回合和调用标识去重 |
| `host.diagnostics` | `GET host/diagnostics` 返回原生故障摘要、队列、钩子故障数量和循环延迟 |

缺少修改规则的 ETag 返回 428，版本过期返回 412。失效的审批、提问和看板版本冲突返回 409，看板冲突详情含 current。非法答案、前缀、规则或筛选返回 400。跨房间游标或详情返回 404。用户主动指定的原生审批设置继续生效。

流式正文先合并再广播；追加式检查点和已提交的增量支持中途重连。尚未广播的最后一小段在突然掉电时可能丢失，恢复依据原生回合结果。最终正文作为一个终态补丁发送。功能位 messagePatch.toolCall 表示前端可按 ID 合并单项工具补丁。工具的完整输出仍可用过程详情读取。WebSocket 可显式选择 messageEvents=live。所有在线客户端均选择 live 时，宿主只在内存分发增量事件，并向 SQLite 追加正文检查点。重连会补发进行中消息的正文，游标过早或内存帧已过期时会要求重新拉快照。混合连接沿用持久增量，默认旧模式可继续重放完整消息。
