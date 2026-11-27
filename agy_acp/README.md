# `agy_acp` — Google Antigravity (`agy acp`) 本地后端接入包

> 面向 Windows 单人本地工作台与 [`../DESIGN.md`](../DESIGN.md)（多 AI 项目群）整理的 Google Antigravity 侧完整交付包。
> 包含：**实测文档（能力 / 调用 / 对话 / 返回）**、**零依赖 Python 3.10+ 异步客户端库**、**脱敏后的真实协议抓包样本**，以及**一键验通脚本**。

---

## 目录结构

```text
agy_acp/
├── README.md                                 # 本总览与快速上手
├── HANDOFF_PROMPT.md                         # 可直接交给开发 Agent 的对接指令
├── pyproject.toml                            # 支持 `pip install -e ./agy_acp` 本地可编辑安装
├── agy_acp/                                  # 零外部依赖 Python 异步客户端包（可直接 import）
│   ├── __init__.py                           # 公共导出
│   ├── client.py                             # AgyAcpClient（防死锁并发读写、生命周期、权限/提问回调）
│   ├── models.py                             # 强类型模型（ConfigOption、PermissionRequest、McpHttpServer 等）
│   └── paths.py                              # agy.exe 自动定位 + Windows/URI cwd 路径归一化
├── docs/                                     # 按主题拆分的完整技术文档
│   ├── 01-capabilities-and-env.md            # 【能力】能力矩阵、模型/思考强度/模式、HTTP MCP 条件、合规红线
│   ├── 02-invocation-and-lifecycle.md        # 【调用】启动参数、防死锁并发、鉴权、会话生命周期、3大实测避坑
│   ├── 03-conversation-and-returns.md        # 【对话与返回】输入块、流式时间线、全量 session/update、权限审批、错误码
│   └── 04-workbench-integration.md           # 【落地对接】适配 DESIGN.md 多AI项目群的完整代码骨架与验收对照
├── examples/                                 # 本机 agy.exe v1.5.18 真实抓包样本（已脱敏，可直接作 Mock）
│   ├── 01-initialize.json                    # 开启 --process-per-session 的 initialize 握手实测
│   ├── 02-session-new-and-switch-carbon.json # session/new + 切换 gemini-4-carbon + HTTP MCP 握手实测
│   ├── 03-prompt-turn-stream.ndjson          # 完整一轮对话流（思考、工具、权限、正文流、usage、end_turn）
│   ├── 04-permission-and-elicitation.json    # 真实 session/request_permission（string id）与 elicitation 规范
│   └── 05-restart-load-and-resume.json       # 重启后 session/load 回放与 session/resume 实测对比
└── scripts/
    └── verify_acp.py                         # 一键端到端验通脚本
```

---

## 本机实测已确认状态（2026-11-27）

* **官方二进制**：`C:\Users\LLG-P\AppData\Local\agy\bin\agy.exe`（`Antigravity ACP Server 1.5.18`，Google LLC 签名，已入用户 `PATH`）
* **登录与配额**：已静默共享本机 Antigravity App 登录态（`Google AI Ultra`，**无需额外 API Key**）
* **全链路实测通过**：
  * ✅ `agy acp --process-per-session` 开启 `mcpCapabilities.http: true`，携带自定义 `Authorization: Bearer ...` 成功握手本地 HTTP MCP 并拉取 `tools/list`
  * ✅ `session/set_config_option` 成功从默认 `gemini-4-neon` 显式切换到 `gemini-4-carbon`（且 `thought_level` 联动更新为 `low`/`medium`/`high` 3 档）
  * ✅ 真实完成一轮 `session/prompt`（含思考流、文件读取、命令执行、原生 `session/request_permission` 审批、流式回复、Token `usage` 统计与 `stopReason: "end_turn"`）
  * ✅ 彻底关闭进程重启后，`session/load`（历史回放）与 `session/resume`（静默恢复）均实测通过

---

## 3 分钟快速上手

### 1. 一键验通本机 `agy acp` 后端
```powershell
# 仅验证握手、模型切换与会话关闭（不消耗对话配额）
python .\agy_acp\scripts\verify_acp.py --model gemini-4-carbon

# 额外测试一轮真实流式回复（会触发一次对话）
python .\agy_acp\scripts\verify_acp.py --model gemini-4-carbon --chat "用一句话确认你已就绪"
```

### 2. 在你的 Python 异步后端中直接复用
```powershell
# 可选：以可编辑模式安装到当前 Python 环境（零第三方依赖）
pip install -e .\agy_acp
```
```python
import asyncio
from agy_acp import AgyAcpClient

async def main():
    def on_update(session_id: str, update: dict):
        if update.get("sessionUpdate") == "agent_message_chunk":
            print(update["content"].get("text", ""), end="", flush=True)

    async with AgyAcpClient(
        cwd=r"C:\Users\LLG-P\Documents\Agents",
        process_per_session=True,
        on_session_update=on_update,
    ) as client:
        setup = await client.new_session()
        await client.select_model(setup.session_id, "gemini-4-carbon", thought_level="high")
        turn = await client.prompt(setup.session_id, "只回复两个字：就绪")
        print(f"\n[stopReason={turn.stop_reason}, tokens={turn.usage.get('totalTokens')}]")
        await client.close_session(setup.session_id)

asyncio.run(main())
```

---

## 必读避坑摘要（30 秒看完不踩雷）

1. **传入本地 HTTP MCP 时必须加 `--process-per-session`**（`process_per_session=True`），否则服务端不开启 `mcpCapabilities.http`；本地 HTTP MCP 需兼容 `agy acp` 先发的 `server/discover` 探测请求。
2. **重启后 `session/load` / `session/resume` 会把模型重置回默认值（`gemini-4-neon`）**，恢复会话后**必须立刻重调 `select_model()` / `session/set_config_option`** 再发消息！
3. **`session/request_permission` 的 JSON-RPC `id` 是字符串**（如 `"jetski-acp-front:2"`），`optionId` 实测为 `"allow"` / `"deny"`，回传时必须原样使用服务端给的 `id` 与 `optionId`。
4. **Windows `cwd` 与文件路径混用**：原生 App 会话与部分工具返回 `/c%3A/...` 或 `/C:/...`，统一用 `agy_acp.normalize_workspace_path()` 归一化；群成员绑定始终使用 SQLite 存下的明确 `sessionId`。
