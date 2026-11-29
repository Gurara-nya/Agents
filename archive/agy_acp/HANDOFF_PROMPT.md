# 给开发 Agent 的 `agy` 侧交接说明

```text
请先完整阅读 `Agents/DESIGN.md` 以及 `Agents/agy_acp/` 下的交付包文档与源码，再开始实现 Google Antigravity（Carbon 成员）接入层：

1. 先读总览：`agy_acp/README.md`
2. 再读 4 篇实测文档：
   - `agy_acp/docs/01-capabilities-and-env.md`（能力矩阵、模型/思考强度、HTTP MCP 条件、合规红线）
   - `agy_acp/docs/02-invocation-and-lifecycle.md`（启动参数、防死锁并发模型、HTTP MCP 握手顺序、重启恢复坑）
   - `agy_acp/docs/03-conversation-and-returns.md`（对话输入、全量 session/update 返回体、权限审批、错误码）
   - `agy_acp/docs/04-workbench-integration.md`（与 DESIGN.md 多 AI 项目群的直接对接骨架与验收项）
3. 对照真实抓包样本：`agy_acp/examples/`（01~05，已脱敏，可直接作单元测试 Mock）
4. 直接复用或扩展零依赖异步客户端库：`agy_acp/agy_acp/`（`AgyAcpClient`、`McpHttpServer`、`PermissionRequest`、`normalize_workspace_path`）

实现时的硬性约束：
- 启动 `agy acp` 时必须带 `--process-per-session`（以支持每成员独立的带 Bearer Token 的本地 HTTP MCP）。
- 每次 `new_session` / `load_session` / `resume_session` 之后，必须调用 `select_model()` 显式切回该成员绑定的模型（如 `gemini-4-carbon`）并核对服务端确认值，因为重启后 `agy acp` 会将配置重置回默认值。
- 本地 HTTP MCP 服务必须妥善处理 `agy acp` 先发的 `server/discover` 探测请求（不能 500 报错）。
- 处理 `session/request_permission` 时必须兼容 string 类型的 JSON-RPC `id`（如 `"jetski-acp-front:2"`），并在等待用户审批期间保持异步流式事件持续推送。
- 严格遵守零风控红线：仅调用本机官方原版 `agy.exe acp`，如实填写自定义 `clientInfo`，不提取/代理任何本地 OAuth 凭据。

请先运行 `python agy_acp/scripts/verify_acp.py --model gemini-4-carbon` 验证本机 Google 侧后端状态正常，然后再开始编码。
```
