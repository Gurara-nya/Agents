# 04 · 项目群工作台对接指南（适配 `../DESIGN.md`）

> 本文档专门针对 `Agents/DESIGN.md` 中的**「多 AI 项目群（本地浏览器 UI + Python 异步服务 + SQLite）」**架构，给出 `agy` 端（如 Carbon 成员）的直接落地写法与验收对照。

---

## 1. 推荐进程与会话拓扑

```text
Python 异步主服务 (FastAPI / aiohttp + SQLite + WebSocket)
  ├── Local HTTP MCP Server (127.0.0.1:<port>/mcp)
  │     • 按 Authorization: Bearer <group_member_token> 鉴权并识别发送者身份
  │     • 暴露工具: send_message(to, body, reply_to) / get_message(id)
  │
  ├── Codex Adapter (codex app-server) ──► Astra (thread_id_1), Sol (thread_id_2)
  │
  └── Google Antigravity Adapter (复用 agy_acp.AgyAcpClient)
        • 进程启动: agy.exe acp --process-per-session
        • 成员 Carbon -> 绑定独立 sessionId + model="gemini-4-carbon"
        • 新增 Google 成员 -> 复用同一个 AgyAcpClient 连接，新建独立 sessionId
```

> **为什么开启 `--process-per-session`？**
> 1. 官方要求：只有开启 `--process-per-session`，`agy acp` 才开放 `mcpCapabilities.http: true`，允许为每个成员会话传入各自带独立 `Bearer token` 的本地 HTTP MCP 服务；
> 2. 隔离性：每个成员会话由独立 worker 进程提供服务，单会话异常或取消不会拖垮其他成员。

---

## 2. 成员初始化与重启恢复的标准代码骨架

直接复用本包内置的零依赖 `agy_acp` 模块：

```python
from agy_acp import AgyAcpClient, McpHttpServer, PermissionRequest

async def handle_update(session_id: str, update: dict) -> None:
    # 1. 根据 session_id 反查 SQLite 中的 (group_id, member_id)
    # 2. 通过 WebSocket 推送流式增量到浏览器（思考、工具卡片、Diff、正文流、usage）
    ...

async def handle_permission(req: PermissionRequest) -> dict:
    # 1. 根据 req.session_id 反查发起成员 (e.g. Carbon)
    # 2. 将 req.tool_call (name / args / title / locations) + req.options 推到右栏「待批准操作」
    # 3. await 一个挂起的 asyncio.Future，等待用户在浏览器点击批准/拒绝
    #    注意：此时 stdout 读循环仍在后台继续接收流式事件，完全不阻塞！
    chosen_option_id = await wait_for_user_decision(req)
    if not chosen_option_id:
        return {"outcome": {"outcome": "cancelled"}}
    return {"outcome": {"outcome": "selected", "optionId": chosen_option_id}}

client = AgyAcpClient(
    cwd=project_dir,
    client_name="multi-ai-project-group",
    client_title="Multi-AI Project Group Workbench",
    client_version="0.1.0",
    process_per_session=True,
    on_session_update=handle_update,
    on_permission_request=handle_permission,
)
await client.start()

# --- 情况 A：首次建群创建 Carbon 成员 ---
mcp = McpHttpServer(
    name="project-group",
    url=f"http://127.0.0.1:{mcp_port}/mcp",
    headers={"Authorization": f"Bearer {carbon_member_token}"},
)
setup = await client.new_session(cwd=project_dir, mcp_servers=[mcp])
# 显式切换模型并核对服务端确认值（避免默认停留在 Neon！）
opts = await client.select_model(
    setup.session_id,
    "gemini-4-carbon",
    thought_level="high",
    mode="default",
)
# 将 setup.session_id 与 "gemini-4-carbon" 写入 SQLite

# --- 情况 B：重启工作台后恢复 Carbon 成员 ---
# 优先用 resume_session（不重复回放历史消息，直接用 SQLite 中已有群聊时间线）
# 若需要核对断线前那一轮的原生最终输出，则改用 load_session 捕获回放事件
await client.resume_session(saved_session_id, cwd=project_dir, mcp_servers=[mcp])
# ⚠️ 必做！agy v1.5.18 重启后 resume/load 会重置模型回默认值，必须重新 select_model！
await client.select_model(saved_session_id, "gemini-4-carbon", thought_level="high", mode="default")
```

---

## 3. 编写本地 HTTP MCP 服务的 4 个关键点（实测总结）

`DESIGN.md` 规划通过本地 HTTP MCP 向双厂商暴露 `send_message(to, body, reply_to)` 和 `get_message(id)`。结合本机实测 `agy acp v1.5.18` 的真实 HTTP 请求，你的 MCP Server 需要注意：

1. **必须兼容 `server/discover` 方法**：`agy acp` 会在 `initialize` 之前先 `POST` 一条 `method: "server/discover"`；服务端不要抛 500，返回 JSON-RPC `-32601`（Method not found）或空 result 即可顺利进入标准 `initialize` → `notifications/initialized` → `tools/list`。
2. **返回 `202 Accepted`（或 `200`）处理通知**：`notifications/initialized` 与 `notifications/roots/list_changed` 没有 JSON-RPC `id`，属于通知。
3. **身份校验放在 HTTP `Authorization` 头**：实测 `agy acp` 会在每次 `POST` 请求中完整透传 `headers` 里的 `Authorization: Bearer <token>`，因此你的服务端可直接据此绑定 `(group_id, member_id)`，防止模型伪造发件人。
4. **工具审批仍走原生 `session/request_permission`**：如果 `mode="default"`，调用外部 MCP 工具可能触发审批；若希望 `send_message` / `get_message` 在群内流转顺畅，可在右栏弹窗展示并支持用户一键批准，或在 `~/.gemini/antigravity-cli/settings.json` 的 `permissions.allow` 中针对你的只读/群消息工具做精细放行。

---

## 4. 对照 `DESIGN.md` 首版 4 项验收清单

| 验收项 | `agy_acp` 侧已验证状态 | 工作台开发接入要点 |
| :--- | :--- | :--- |
| **1. 显式切到 Carbon 并核对** | ✅ 已实测通过（Neon → Carbon，`thought_level` 联动变为 3 档，真实返回 `end_turn`） | `new_session` / `resume_session` / `load_session` 后均调用 `select_model()`；失败时捕获 `AcpError`/`AcpRpcError` 显示到成员卡 |
| **2. 跨厂商 MCP 消息到达** | ✅ 已实测 `--process-per-session` 下 `agy acp` 携带 `Bearer` 主动握手本地 HTTP MCP 并拉取 `tools/list` | 本地 MCP 服务实现 `server/discover` 兼容 + `initialize` + `tools/list` + `tools/call` |
| **3. 关掉界面重启恢复** | ✅ 已实测跨进程重启 `session/load`（完整回放 9 条事件）与 `session/resume`（静默恢复）均成功 | SQLite 存显式 `sessionId`；重启恢复时必须重调 `select_model()`；断线前未决写操作可通过 `session/load` 核对原生结果 |
| **4. 共同编辑、Diff 与权限审批** | ✅ 已实测 `default` 模式下捕获真实 `session/request_permission`（string `id`），批准后工具完成并继续流式输出 | 前端处理 `tool_call_update.content[]` 中的 `type:"diff"`，权限弹窗按 `options` 原样回传 `optionId`，取消时调用 `cancel_turn()` |
