# 成员单页接口

Host 0.9，API v1。客户端在 `GET /api/v1/capabilities` 检测 `members.agentPage`。以下路径省略 `/api/v1`。所有旧字段仍返回，`writeLockHeld` 和 `restrictedByWriteLock` 保持原有布尔值。

## 模型

`GET /rooms/{r}/members/{m}/settings` 的 `model` 是对象；同一路径 PATCH 请求里的 `model` 是字符串或 JSON null。PATCH 使用 GET 返回的 ETag 作为 `If-Match`。省略 model 保留现有来源。显式传字符串即选择本桌指定，即使字符串与角色默认相同。传 null 恢复跟随。修改角色默认走 `PATCH /members/{m}`，使用档案 ETag。

```json
{"model":{"value":"gpt-6.2-sol","source":"profile","profileDefault":"gpt-6.2-sol","verified":false}}
```

`value` 是下个成员回合应使用的模型。来源为 `profile` 或 `seat`。`profileDefault` 始终是角色档案当前模型。`verified` 表示持久席位绑定已经通过对应模型的回合验证。历史的 `lastApplied` 可用于诊断。更改角色默认后，正在运行的原生回合可完成，跟随席位在下次启动时切换；本桌指定席位保持自己的选择。角色默认改变时重新读取席位设置，使用新的 ETag 保存。旧字段 `requested.model` 和 `effective.model` 继续返回字符串。

首次进入 Migration 7 时，比较已存绑定和档案模型，相同记为 profile，其余记为 seat。结果写入 `host_bindings.model_source`。此后两个字符串碰巧相同也会保留已选来源。迁移沿用宿主已有备份与事务机制。

## 权限

`GET /host/runtimes/{vendor}/models/{model}/options` 返回五个 permissionPresets。不可用项保留 id 和原因，前端可据此禁用。

```json
{"id":"handsOff","label":"放手做","description":"在本桌目录内执行，无交互式权限提升。","available":false,"reason":"此运行时或模型不支持免询问模式"}
```

`PATCH /rooms/{r}/members/{m}/settings` 示例：

```json
{"permissionPreset":"autoRules","model":null}
```

| id | Codex 访问范围 / 审批策略 / 审批人 | Agy 访问范围 / 模式 / Turbo |
|---|---|---|
| readOnly | read-only / never / user | read-only / plan / 关 |
| askFirst | workspace-write / untrusted / user | workspace-write / default / 关 |
| autoRules | workspace-write / untrusted / user | workspace-write / default / 关 |
| handsOff | workspace-write / never / user | workspace-write / default / 开 |
| fullAccess | danger-full-access / on-request / user | danger-full-access / default / 关 |

显式 askFirst 会把厂商提交给宿主的审批请求交给用户，拒绝规则和内置守卫仍然优先。autoRules 允许已匹配的放行规则自动处理。未选过档位的旧席位继续使用原有规则，旧原生字段仍可单独写；后端根据存量配置给出显示档位。一次请求混合互相矛盾的档位和原生字段会返回 400。Agy 通过已安装程序的 `acp --help` 检查 Turbo 启动能力并缓存。启动器或所选模型缺少 Turbo 时，handsOff 不可选。自定义 ACP 的可选范围依据登记的启动方式。完全访问的二次确认由设备在发出 PATCH 前完成。

GET 返回示例（以下是节选）：

```json
{
  "permission": {
    "preset": "autoRules",
    "summary": ["可改：client", "命令和改动触发审批时按宿主规则处理，未命中时询问你", "Codex 实际策略：workspace-write · untrusted · 审批人：你"],
    "effective": {"model":"gpt-6.2-sol","reasoningEffort":null,"accessMode":"workspace-write","approvalPolicy":"untrusted","approvalsReviewer":"user"},
    "restrictions": [{"source":"hostGuard","text":"进入宿主审批的操作须通过路径与 Git 安全守卫"}]
  }
}
```

`preset` 表示选择或从旧配置推导出的档位。`summary` 给出写入范围、询问策略及原生设置。`permission.effective` 与同响应的顶层 effective 一致；核对厂商回执使用 applied 和 lastApplied。restrictions 的来源为 planGate（计划先审）、orchestratorTask（本轮指挥任务只读）、scribe（书记员固定只读）和 hostGuard（宿主回合限制及审批守卫）。原生未向宿主发起审批的操作受对应运行时的沙箱和审批设置约束。

## 守卫

`GET /rooms/{r}/members/{m}/approval-rules` 增加 guards。id 稳定，text 供展示，不随 PUT 更新。原 rules 数组和规则 ETag 沿用。

```json
{"guards":[
  {"id":"protected_write","text":"拒绝工作目录越界、向项目外写入及修改 .git 内部文件。"},
  {"id":"force_push","text":"拒绝强制 Git 推送（包括强制更新 refspec）。"},
  {"id":"protected_git","text":"拒绝通过删除命令移除 .git 元数据。"}
]}
```

## B1 / B2 验收

Windows 仓库虚拟环境运行全量 pytest：149 项通过（原 137 项及新增 12 项），另有 33 个子测试通过。参考实现 19 项通过。离线 OpenAPI 已导出，逐字一致性检查和 OpenAPI 3.1 校验通过。`ruff check server orchestrator` 零告警。验证使用隔离数据、协议替身和本地子进程，没有调用付费模型。

## B1 / B2 交付范围

成员页接口集中在 `agent_settings.py`、`approval_rules.py`、`desktop_contract.py` 和 `reliability_contract.py`。模型来源迁移与原生绑定涉及 `schema.py`、`base_tables.py`、`ledger.py`、`member_api.py`、`room_history.py`、`native.py`。命令候选、确认和 Run 上限详见同目录 `ORCHESTRATOR_HANDOFF.md` 的 B2 节。新增专项测试为 `server/tests/test_agent_page.py`、`server/tests/test_check_candidates.py`；原多 Run 测试显式设置并发上限，快照分页用历史超限数据验证。

<details><summary>后端范围 Ruff 验收涉及的额外存量文件（88 个，供联调后拆分提交）</summary>

- `server/`：`agents_host.py`、`build_windows.py`
- `server/room_server/`：`__init__.py`、`agy_events.py`、`artifact_actions.py`、`attachments.py`、`autocomplete.py`、`autocomplete_catalog.py`、`autocomplete_contract.py`、`autocomplete_fim.py`、`autocomplete_keys.py`、`autocomplete_providers.py`、`autocomplete_settings.py`、`automations.py`、`board_service.py`、`collaboration_api.py`、`collaboration_contract.py`、`collaboration_fields.py`、`collaboration_service.py`、`collaboration_tools.py`、`delivery_queue.py`、`desktop_api.py`、`discussion_machine.py`、`effects.py`、`file_store.py`、`file_transport.py`、`fleet.py`、`flow_contract.py`、`git_api.py`、`google_desktop.py`、`hooks.py`、`host_insights.py`、`host_settings.py`、`live_journal.py`、`mcp_tools.py`、`member_contract.py`、`message_parts.py`、`minutes_service.py`、`native_progress.py`、`native_projects.py`、`patches.py`、`previews.py`、`process_files.py`、`process_trace.py`、`projects.py`、`prompt_builder.py`、`questions.py`、`recovery.py`、`review_service.py`、`room_pages.py`、`round_flow.py`、`runtime_profiles.py`、`scheduler.py`、`scribe_worker.py`、`storage.py`、`table_routes.py`、`timeline.py`、`timeline_contract.py`、`timeline_search.py`、`tool_activity.py`、`turn_phase.py`、`turn_runner.py`、`work_items.py`、`work_state.py`、`worktrees.py`、`write_receipts.py`
- `server/tests/`：`bench_reliability.py`、`live_peer_tools.py`、`live_windows.py`、`test_agy_acp.py`、`test_autocomplete.py`、`test_collaboration_platform.py`、`test_composer_destination.py`、`test_desktop_agents.py`、`test_flow_files.py`、`test_host_runtime.py`、`test_host_structure.py`、`test_local_phase_cancel.py`、`test_members_process.py`、`test_reliability.py`、`test_table_and_minutes.py`、`test_timeline_api.py`、`test_workspace_api.py`、`windows_acceptance.py`、`windows_files_acceptance.py`、`windows_members_acceptance.py`、`windows_native_collaboration_probe.py`、`windows_ui.py`

</details>
