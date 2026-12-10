# 圆桌行内 Tab 补全

配对设备先读取 `GET /api/v1/capabilities`。当 `features` 含 `autocomplete` 时，Flutter 或浏览器可调用下列接口。请求沿用宿主设备 Bearer。SDK 用法见 [agents-client.mjs](agents-client.mjs)，完整 JSON 类型见 [openapi.json](openapi.json)。

| 方法 | `/api/v1/autocomplete` 下的路径 | 作用 |
|---|---|---|
| GET | `/catalog` | 四类服务商、六个兼容预设、模型候选、风格和推理等级 |
| GET / PATCH | `/settings` | 读取或局部保存主机级设置，响应体和响应头都携带 ETag |
| POST | `/models` | 从当前服务商拉取模型，按补全优先级排序。响应含 endpoint、count、models、latencyMs、error |
| POST | `/test` | 用“帮我检查一下这个函数的”验证连通性和锚定续写，返回 sample |
| POST | `/predict` | 按光标左右文本生成可直接插入的 completion |
| GET | `/stats` | 读取持久化统计 |
| POST | `/events` | 记录 accept、partial_accept、dismiss 或 send |
| POST | `/stats/reset` | 清零计数，并以当前 Unix 秒数作为 since |

## Ubuntu 密钥备份

Ubuntu 主机使用 AES-GCM 加密补全服务商密钥。备份时一起保留主机数据库和数据目录下的 `autocomplete.key`，恢复后该文件应归运行主机的用户所有，权限为 `0600`。

## 输入框接线

客户端按 `debounceMs` 防抖，在草稿、选区、收件人或房间变化时取消旧请求，并用本地草稿版本识别迟到结果。`prefix` 是光标左侧，`suffix` 是右侧。`roomId` 可省略。传 `replyToId` 时需要它所属的 roomId。style 为 null 时沿用设置。服务端读取最近 contextTurns 个用户轮次，优先保留每轮根消息，再按新近程度选取公开回复（最多 128 条回复，正文预算共 16,000 字），并注入引用摘要、成员名称、看板目标、聚焦项与产物路径。可选工作区清单只收集文件名称，最多 60 个相对路径，缓存 30 秒。

```js
const controller = new AbortController();
const result = await host.predictAutocomplete({
  roomId, prefix, suffix, mode: 'direct', recipients: ['carbon'], replyToId: null, style: null
}, controller.signal);
if (result.completion && draftVersion === currentDraftVersion) showGhostText(result.completion);
```

`ai` 表示服务商返回，`local_fallback` 表示无云端密钥时使用本机文件名、对话词组和短语。禁用返回 disabled，空草稿或不足 minChars 返回 idle。网络或服务商错误返回 error。模型输出必须是带 sentence 的 JSON，且以当前句锚点精确开头。抢答或无效续写会得到空 completion，客户端隐藏灰字即可。

相同设置、草稿和上下文的非空建议缓存 45 秒，按最近使用顺序保留 96 项。`forceFresh:true` 跳过缓存，可手动触发短草稿。响应中的 `contextTurns` 是实际选取的轮数，`latencyMs` 是本次请求的耗时。采纳后是否继续触发由前端依据 autoTriggerAfterAccept 控制。

## 设置与服务商测试

PATCH 可选 `If-Match: "ac-1"`。过期返回 412。省略时直接保存。成功后 revision 递增、缓存清空，WebSocket 广播 `autocomplete.settings.updated`，data 与 GET settings 相同。数值越界自动收敛到契约中的范围。写入新密钥用 `providers.<name>.apiKey`，空串保留，`clearApiKey:true` 清空。表单回显的 hasApiKey、apiKeyMasked 不参与密钥写入。本地 Ollama 的 hasApiKey 为 true 表示可免密调用，apiKeyMasked 为空。配置了可选的网关密钥时显示掩码。

`/models` 和 `/test` 接受空请求或 `{"override":{...}}`。临时配置支持 providers 嵌套写法，也支持在 override 的顶层填写当前 provider、model、baseUrl、apiKey、proxyUrl。若临时更换服务地址或代理，请一并传入本次使用的密钥，已保存的密钥只用于原连接配置。探测返回 ok 和脱敏错误，且独立于正式预测统计。配置的 HTTP(S) 服务或代理 URL 使用无账号密码、查询串和片段的地址。

配置和统计保存在本宿主的 SQLite 数据库中。密钥优先由 Windows 当前用户 DPAPI 加密。没有用户级 DPAPI 配置的 Windows 服务账户可使用机器级 DPAPI，并附加宿主私有的随机熵。熵文件 `autocomplete.entropy` 的访问权限限定为所有者和 LocalSystem。此模式下恢复密钥需要原机器上的数据库及这份文件。前端使用 hasApiKey 和 apiKeyMasked 显示配置状态。

OpenAI 和兼容网关使用 Chat Completions。GPT-5 系列按模型处理 reasoning_effort 与 max_completion_tokens。Gemini 使用 generateContent、密钥请求头和模型适用的 thinkingBudget。Ollama 使用本机 /api/chat 与 /api/tags。各适配器只在 HTTP 400 明确指向可降级参数时重试，最多两次，整个调用共用 timeoutSec。具体供应商字段可查阅 [OpenAI 模型文档](https://developers.openai.com/api/docs/models/gpt-5.4-mini)、[Gemini API](https://ai.google.dev/gemini-api/docs) 和 [Ollama Chat](https://docs.ollama.com/api/chat)。

## 统计口径

predictions 计已完成的 AI、本地和缓存预测，包含模型返回后被锚点过滤的空建议。disabled、idle、error 和已取消的请求不计。aiPredictions、avgLatencyMs 和 byProvider 统计实际完成的非缓存模型调用。cacheHits 单独计数。totalAccepts 是完整与逐词采纳次数之和。charsAccepted 只累加这两类事件的 chars。send 由客户端在实际发出消息时上报一次。acceptRate、cacheHitRate 均为 0–100 的百分数，采纳率最高显示 100%。统计跨重启保留，预测缓存仅在内存中。

同一设备、同一房间的同一输入框有新草稿时，宿主会取消尚未完成的旧预测；旧请求返回空的 idle（已关闭时为 disabled）。同时到达的相同草稿共享一次调用。多输入框可各自传稳定的 `editorId`，其他设备及不同输入框互不取消。已经进入服务商的请求以服务商实际计量为准。

保存的密钥与配置的服务地址和代理绑定。仅保存新地址不会把旧密钥交给新地址。切回原连接可继续使用原密钥，直至手动清除或为该服务商替换密钥。
