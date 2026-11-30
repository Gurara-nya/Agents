# 归档

2026-11-29 整理。这里放已经完成或已被新文档取代的设计稿、交付包和旧构建，只供追溯，不再更新。

**路径规则：归档位置 = `archive/` + 原路径。** 例如原来的 `delivery-20261128/` 现在是 `archive/delivery-20261128/`，原来的 `client/docs/BACKEND_REQUESTS.md` 现在是 `archive/client/docs/BACKEND_REQUESTS.md`。

文件内容保持原样。文中的相对链接、行号和“当前状态”都以写作当天的仓库为准；指向仓库其他位置的链接，需要多退一层目录才能打开。

## 文档

| 归档位置 | 写于 | 内容 | 归档原因 · 现在看哪里 |
| --- | --- | --- | --- |
| `DESIGN.md` | 11-27 | 首版设计草案：使用方式、两个官方接入点及其授权边界、群与原生会话如何协作、首版四项验收 | 首版已在 0.2.0 通过验收（`server/WINDOWS_VALIDATION.md`）。浏览器界面、单写者写锁、固定三名成员等设定已被取代。现行设计见根目录 `ORCHESTRATOR_DESIGN.md`、`CLIENT_DESIGN.md` |
| `REVIEW.md` | 11-27 | 宿主 0.2 与客户端数据层的架构审阅：21 条问题、目标结构和分阶段计划 | 未解决的条目已并入 `delivery-20261128/backend/PLAN.md` 的 B 项，由宿主 0.8 完成 |
| `client/docs/BACKEND_REQUESTS.md` | 11-28 | 客户端向宿主提出的 17 项接口缺口 | 宿主 0.6 已全部交付（`server/handoff/TIMELINE_API.md`）。原位置保留了一份空清单，新的缺口继续写在那里 |
| `agy_acp/HANDOFF_PROMPT.md` | 11-27 | 交给开发 agent、用于实现 Antigravity 接入层的开场指令 | 接入层已经实现。协议文档、抓包样例和客户端库仍在 `agy_acp/` |
| `CLAUDE_RUNTIME_DESIGN.md` | 11-29 | 把 Claude 作为第三个运行时接入圆桌的方案草案：官方接入方式比较、Anthropic 条款转述、本机登录模式与 API 模式、权限映射、实施阶段 | 2026-11-29 出于合规顾虑决定不接入，从未实施。日后如果重新考虑，以届时的官方条款为准：官方明确推荐的方式，是每个用户使用自己的 Console API key 或云厂商凭据 |

## 交付包

| 归档位置 | 内容 | 状态 |
| --- | --- | --- |
| `delivery-20261128/` | 后端方案 B0–B32（含同类产品调研和本机基线脚本 `baseline.py`）、前端方案 F1–F24、补充交接 P0–P2 | 宿主 0.8.0 与客户端 0.3.0 闭环。验收见 `server/handoff/IMPROVEMENT_VALIDATION.md` |
| `delivery-20261129/` | 第三版指挥者评审后的前后端方案：F1 成员单页、F2 指挥者交互收敛、B1 成员页数据、B2 命令授权与默认值 | 宿主 0.9.0 与客户端 0.4.0–0.6.0 已实现，见 `server/handoff/AGENT_PAGE.md`、`server/handoff/ORCHESTRATOR_HANDOFF.md` 和 `CLIENT_DESIGN.md`。遗留一项：确认旧客户端不再读取后，删除已废弃的 `writeLockHeld`、`restrictedByWriteLock` |
| `codex-app-server-handoff/` 和 `codex-app-server-handoff-20261127.zip` | Codex `app-server` 接入交接包：协议手册、CLI 0.171.0-alpha.13.2 导出的 JSON Schema、实测样例和标准库探针 `codex_probe.py`。ZIP 是同一份内容 | 接入层已经实现。升级 Codex CLI 时，用新版 CLI 重新导出 Schema，不要以这里的旧版为准 |

## 旧构建

`archive/dist/` 约 420 MB，不进 git（`.gitignore` 的 `dist/` 规则对任意层级生效）。内容：

- 0.1.0 一体包：Windows ZIP、Linux tar.gz 和 `.deb`；
- 客户端 0.2.0–0.5.1：ZIP 及解压目录；
- 宿主 0.4.0–0.8.0：ZIP；
- 前端交接包 0.3.0–0.8.0：ZIP。

解压目录与同名 ZIP 内容相同。确认不再需要回滚到这些版本时，可以整个删除 `archive/dist/`。

`dist/` 里放发布页上的最新发行物：宿主的 MSI、SHA-256 和部署脚本，客户端的 Windows 一体包和 Ubuntu 包。发布页不提供宿主便携 ZIP 和前端交接包，需要时运行 `python server/build_backend.py` 在本地生成（`windows_files_acceptance.py` 和 `windows_members_acceptance.py` 要用当前版本的便携 ZIP）。另有两个旧包仍被验收脚本按固定路径读取，所以留在 `dist/`：

| 文件 | 读取它的脚本 |
| --- | --- |
| `agents-0.2.0-windows-x64.zip` | `server/tests/windows_acceptance.py`、`server/tests/windows_ui.py --release-host` |
| `agents-host-0.3.0-windows-x64.zip` | `server/tests/windows_files_acceptance.py`，作为数据迁移的旧版基线 |
