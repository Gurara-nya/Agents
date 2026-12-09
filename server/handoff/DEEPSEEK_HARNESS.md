# DeepSeek Harness 席位

在运行 AgentsHost 的电脑上以同一 Windows 用户安装 DeepSeek Harness，先在 Harness 中选定提供方并完成一次对话。在 Agents 客户端打开「邀请成员」，选择「DeepSeek Harness」，从本机模型目录选择模型，再填写席位名。手机与桌面客户端使用同一台主机的设置。[DeepSeek Harness 官方 ACP 文档](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/acp/acp/README.md)

## 主机发现与连接

主机按 `AGENTS_DSH_EXE`、PATH 中的 `dsh`、Windows 桌面版安装目录的顺序查找。自定义安装可将 `AGENTS_DSH_EXE` 设为 CLI 的绝对路径。设置了 `DSH_HOME` 时，主机沿用该目录。登录凭据由 Harness 管理。凭据失效时，在 Harness 更新对应提供方的配置并重试。

主机使用本地标准输入输出建立 ACP v1 会话，通过席位专属的 HTTP MCP 授权接入圆桌。客户端可通过 `GET /api/v1/host/runtimes/deepseek/models` 取得模型目录，在成员设置中读取所选模型声明的思考强度。已验证的 Windows 桌面版为 `0.2.2-rc.5`。

## 对话与派单

DS 可作为普通成员接受提问，也可以参与讨论、被指挥者派单或担任指挥者。公开发言使用当前席位名。圆桌工具使用 Harness 暴露的 `mcp__roundtable__` 前缀，例如 `mcp__roundtable__send_message`。收件人支持席位名、别名和稳定的成员编号。重名时可通过编号指定。

主机保存原生会话编号，下次连接时恢复同一会话。已发布发言可在圆桌时间线查看。若运行时仅声明恢复能力，直接请求重放原生历史会得到 `409 history_unavailable`。流式回复、工具步骤、结束原因和取消通过原生回合反馈。思考过程在客户端显示为活动状态。

## 权限与设置

只读、工作区可写和完全访问三种原生沙箱随席位设置生效。工作区可写时，审批可选询问或免询问。主机通过随包扩展在新建和恢复时应用席位授权，回读会话实际工作目录、沙箱和审批策略，核实后才投递。原生模型与思考强度也会回读，可在席位设置的生效值中查看。

维护者可以从已安装后端依赖的环境运行 `server/tests/windows_deepseek_acceptance.py`。默认使用本机 Harness、独立配置目录和回环模型端点验证派单链路。传入 `--live` 时使用本机已配置的真实提供方，会产生一次模型请求流程。
