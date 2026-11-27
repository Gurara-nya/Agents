# GPT / Codex 本地接入交接包

本包供实现多 AI 项目群的开发者使用。通过 OpenAI 官方 `codex app-server`，可将 Astra 和 Sol 分别绑定到独立会话，在自己的界面发送任务、显示流式回复、处理工具审批，并在程序重启后继续对话。协议经过 Windows、Python 3.12.10、Codex CLI `0.171.0-alpha.13.2` 验证，日期为 2026-11-27。

## 从哪里开始

| 你现在要做什么 | 打开 |
| --- | --- |
| 在另一台电脑复现或回放一次对话 | 本页的三个步骤、[标准库参考客户端](codex_probe.py) |
| 写自己的接入层，查方法名、参数、返回和失败处理 | [协议与返回手册](PROTOCOL.md) |
| 把 GPT 接到项目群，和其他厂商成员交接 | [实现任务与验收](HANDOFF.md) |
| 看项目整体设计，并接上 Carbon 一侧 | [项目群设计](PROJECT_DESIGN.md) · [Google ACP 对照与参考探针](google-acp/README.md) |
| 给前端接入实测数据，或验证解析器 | [样例索引与实测记录](examples/README.md) |
| 查全部方法、精确字段、枚举和可选性 | [按通信方向排列的方法索引](schema/METHODS.md) · [CLI 导出的完整 JSON Schema](schema/codex_app_server_protocol.schemas.json) |

## 1. 离线看真实返回

解压后在本文件所在目录打开终端。需要 Python 3.11 或更高版本。回放使用 Python 标准库，输入来自包内的实测消息。

```powershell
python -X utf8 codex_probe.py replay
python -X utf8 codex_probe.py replay examples/sol-resume.jsonl
python -X utf8 codex_probe.py replay examples/astra-first.jsonl
```

三个结果的 `finalText` 依次是 `RECORDED`、`ORBIT-73`、`ASTRA-OK`。第二个样例中，客户端重启后只问“上一轮的编号”，Sol 从保留的原生会话中找回了编号。离线回放无需 Codex、账号或网络。

## 2. 检查本机 Codex 和模型目录

安装官方 Codex CLI，使用该机器所有者的官方登录方式。在终端运行以下命令。最后一条只查询模型目录。Windows 桌面版自带的二进制若未出现在 PATH，可在子命令前加 `--codex "C:\实际安装位置\codex.exe"`。[官方 CLI 安装](https://developers.openai.com/codex/cli/) · [Codex 登录方式](https://developers.openai.com/codex/auth/)

```powershell
codex --version
codex app-server --help
python -X utf8 codex_probe.py inspect
```

`models[].model` 给出请求使用的型号。目录可以来自缓存，实际调用权限以一次成功完成的回合为准。现场检查在 `inspect` 结果中查找 `gpt-6.2-astra` 和 `gpt-6.2-sol`。

## 3. 发送、读取与续聊

以下为 PowerShell，可整段顺序执行。三个进程互相独立。前两条对话命令复用 Sol 的同一条线程，第三条为 Astra 建立临时线程。真实调用使用该账号适用的额度。示例按只读沙箱运行。

```powershell
$first = python -X utf8 codex_probe.py chat --cwd . --model gpt-6.2-sol --effort low "记住编号 ORBIT-73。这一轮只回复 RECORDED。无需调用工具。" | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or $first.status -ne 'completed') { throw '首轮未完成' }
$first | Select-Object threadId, turnId, model, finalText

python -X utf8 codex_probe.py chat --thread $first.threadId --stream "只回复我上一轮给你的编号。无需调用工具。"
python -X utf8 codex_probe.py chat --cwd . --ephemeral --model gpt-6.2-astra --effort low "只回复 ASTRA-OK。无需调用工具。"
```

JSON 结果写到标准输出，线程及回合编号和可选的流式预览写到标准错误。需要将文字安全地交给子进程时，传 `-` 作为提示并从标准输入写入 UTF-8 文本。`--ephemeral` 适合一次性测试，需跨进程续聊的成员使用普通持久线程。其他平台可直接调用同一 Python 文件，将 `--thread` 设置为上一轮返回的 ID。

参考客户端的退出码为 `0` 成功、`1` 回合失败或已中断、`2` 调用或连接错误、`130` 用户键盘中断。`--timeout` 控制收到回合编号之后的等待秒数。超时后检查已输出的原线程和回合编号。

## 上线前的登录决策

此包用本机已登录的官方 CLI 完成了个人开发自测。新工作台如让用户授权其 ChatGPT 套餐，应采用 OpenAI 的 **Sign in with ChatGPT** 应用授权，使用自己的应用标识、令牌存储、刷新和退出流程。官方说明限定了原生 App Server 登录的用途，商业或托管分发按相应应用接入方案办理。[原生 App Server 身份验证](https://developers.openai.com/codex/app-server/#authentication) · [第三方应用接入](https://developers.openai.com/siwc/token-sharing-open-source/codex-app-server)

客户端的 `--auth app` 支持向 App Server 注入**本应用已获授权**的访问令牌。环境变量名为 `ROOM_OPENAI_ACCESS_TOKEN`。接入者在自己的授权流程中向子进程提供该变量，再运行 `python -X utf8 codex_probe.py --auth app chat --model gpt-6.2-sol "你好"`。应用应替换示例中的 `CLIENT` 身份，并使用自身的系统凭据存储。包内未集成 OAuth 注册、回调和刷新，本次真实对话使用原生登录路径。
