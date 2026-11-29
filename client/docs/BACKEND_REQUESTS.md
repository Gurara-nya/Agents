# 客户端需要后端补充的接口

**当前没有待处理的项。**

之前的 17 项已由宿主 0.6 交付，后续轮次的缺口已由宿主 0.8、0.9 闭环。原清单见 [archive/client/docs/BACKEND_REQUESTS.md](../../archive/client/docs/BACKEND_REQUESTS.md)，各项的字段说明见 `server/handoff/` 下的交接文档。

## 新增一项时

按 P0（影响正确性或请求量）、P1、P2 排列，每项写明四件事：

1. **现状**：客户端现在卡在哪里，附文件和函数名。
2. **需要什么**：接口、事件或字段。
3. **建议字段**：附示例 JSON；字段以 `server/handoff/openapi.json` 的命名风格为准。
4. **兜底**：宿主还没提供时，客户端怎么做，以及用哪个能力标志开启新行为。
