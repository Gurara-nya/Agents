# 自定义成员、工作目录和折叠过程 · API v1 / AgentsHost 0.6.0

主机上的**成员档案**保存可复用的名称、厂商、默认模型、角色说明、每轮指令及可选头像颜色。**圆桌成员**在每张桌上有独立的原生会话、项目目录和写权限。同一档案可以参加多张桌；同一模型也可以由多个自定义角色分别使用。

## 1. 创建和邀请

向 POST `/api/v1/members` 发送以下内容，或向 POST `/api/v1/rooms/{roomId}/members` 一次提交 `{profile,workspace}`，同时创建并邀请。后一种操作失败时两项一起回滚。

```json
{
  "id": "backend-review",
  "name": "后端审阅员",
  "vendor": "openai",
  "model": "gpt-6.2-sol",
  "description": "检查后端接口和数据一致性",
  "instructions": "引用具体接口与测试结果，列出仍待核对的事项。",
  "color": "#3977A9"
}
```

- vendor 支持 openai（Codex App Server）和 google（Agy ACP）。可省略 id 由宿主生成；自填 ID 为小写字母开头的稳定标识。中文名称可直接用于 name。名称用于显示，发消息与分派任务用 id。
- GET `host/runtimes/{vendor}/models` 返回目录与来源。source 为 configuredProfiles 时仅有已配置型号；POST 同路径加 `/refresh` 可向官方运行时查询。Google 需要会话才能返回选项，宿主为此复用一个私有目录中的目录查询会话。模型是否真正可用由实际回合确认。
- 档案创建成功后，POST `rooms/{r}/members` 传 `{"memberId":"backend-review","workspace":{"relativePath":"server"}}`。同一邀请可重试。GET `rooms/{r}/members` 或房间快照可取本桌名单。建桌时显式传空数组 memberIds 可创建空桌，再逐一邀请。省略 memberIds 使用内置参会成员。
- PATCH `members/{id}` 修改名称、说明、指令、颜色或默认模型，携带上次读取档案的 If-Match。完整指令可从 GET members/{id} 读取。指令从下一轮输入起生效；已有会话保持其已绑定模型，需要换模时用本桌原有的 `members/{id}/model` 路由。
- DELETE `rooms/{r}/members/{id}` 用 workspace 的 ETag 移出该成员。公开消息、历史回合和该桌原有会话仍可追溯。相同角色在原桌重新加入可续接原会话。DELETE `members/{id}` 使用档案自己的 ETag，将已从各桌移出的自定义角色归档；PATCH `{"archived":false}` 可恢复。系统书记员单独管理。

## 2. 直接回答“谁在哪个目录工作”

GET **`rooms/{r}/workspaces`** 一次返回参会角色和书记员的目录。GET **`host/workspaces`** 可按 projectId、memberId 跨桌查询。列表含 roomName、memberName、displayCwd 和 displaySource；前端可直接生成“成员 / 工作目录”表格。可点击成员卡单独读取 `rooms/{r}/members/{id}/workspace`。

| 字段 | 前端建议 |
|---|---|
| displayCwd、displaySource | 名单主行。native 为当前实例报告的路径，lastNative 为上次原生元数据，process 来自活动子进程的启动目录，configuration 为下次启动配置 |
| roomProjectId、projectId、projectRoot、relativePath | 分别对应圆桌主项目与该成员的工作项目、绝对根目录和子目录。外部项目使用已登记的项目 ID |
| configuredCwd、available | 下一次运行将使用的绝对路径以及目录可用性 |
| processCwd、lastLaunchCwd | 当前受管进程的启动目录与最近一次启动记录。进程退出后 processCwd 为 null |
| nativeCwd、checkedAt、matchesConfigured | 厂商按精确会话 ID 给出的工作目录、校验时间以及与配置是否相符。缺少原生证据时 matchesConfigured 为 null |
| nativeSessionId、writable、etag | 绑定的原生 ID、该席位是否允许编辑工作文件、修改目录所用的 If-Match |

POST `rooms/{r}/members/{id}/workspace/verify` 只读核对精确 ID。Codex 读取线程元数据，Agy 在会话目录中按精确 ID 匹配。新成员在尚未启动时返回配置状态。目录指向已经变化或失效时，应显示实际结果并允许用户重新选择。

**选择目录。** PUT `rooms/{r}/members/{id}/workspace` 携带工作区的 If-Match。默认使用圆桌项目根。可以传 `{"relativePath":"server"}`、`{"projectId":"另一个已登记项目","relativePath":"src"}`，也可直接传 `{"cwd":"D:\\Projects\\Example\\src"}`。绝对目录由宿主匹配到最具体的已登记项目。先用项目文件接口创建还不存在的子目录。书记员以只读方式使用所属圆桌的项目根目录。0.4 的历史过程快照会保留当时记录的私有目录。

**已有会话换目录。** 首次请求会返回 409 session_rebind_required。用户决定在新目录开启会话后，沿用同一配置与 ETag 并加 `newSession:true`。旧绑定列在 GET `rooms/{r}/members/{id}/past-sessions`，历史回复的工作区快照保留原值。保存后宿主会为新目录准备独立原生会话。成员忙碌、排队或尚在讨论中时，先完成对应工作。历史会话可用 restore 接口续接。

**访问与产物。** 子目录指定命令启动位置。普通成员默认可编辑其工作区，书记员只读。每张桌可单独指定成员的访问模式。文件产物的相对输入路径从成员 cwd 解析，结果记录实际 projectId 和项目根相对路径。文件型产物和原生审批带有对应目录。圆桌工具 workspace_get 可供成员核对自己的路径、会话与同桌名单。

## 3. 折叠式执行面板

新成员回复附带 `processRef.turnKey`。GET `rooms/{r}/turns` 分页列出已记录的回合，也包含独立书记员的 milestone 回合。书记员状态返回 latestTurnKey。按以下顺序读取即可实现按需展开。

| 操作 | 接口 | 返回 |
|---|---|---|
| 显示折叠卡 | GET `rooms/{r}/turns/{turnKey}/process` | 成员、模型、回合状态、开始与结束时间、耗时、当时工作区、分组计数和现设备的折叠偏好 |
| 展开一组 | GET `…/process/steps?group=tools&offset=0&limit=50` | 按首次出现顺序排列的步骤摘要、稳定 id、parentId、状态、时间、属性和详情可用性 |
| 查看步骤详情 | GET `…/process/steps/{stepId}?offset=0&limit=4096` | 结构化 step 以及可分页的公开 text。detailAvailability 为 text、metadataOnly 或 none。metadataOnly 时展示工具标题、路径、状态、参数摘要等实际拥有的字段 |
| 保存折叠 | PATCH `…/process/view` | `{"collapsed":false,"groups":{"tools":false},"steps":{"实际步骤ID":false}}`。true 表示折叠。局部更新可叠加，`{"reset":true}` 恢复默认 |

分组包含运行、计划、公开进度、工具、审批、文件变更以及用量与结果。按接口返回的 groups 来画卡片。步骤顶层 durationMs 是宿主观测用时，attributes.durationMs 仅在厂商另行报告时出现。Codex 支持运行时公开的摘要、计划和进度稿，以及命令输出、退出码、工作路径、工具进度、补丁与用量。Agy 支持公开计划、工具状态变化、路径、返回内容或退出码、文件差异和可用用量。处理活动可记录起止时间。Agy 的一些文件读取只提供工具名和位置，该类步骤允许展开查看元数据。Agy 使用宿主 turnKey 关联本轮，原生 sessionId 位于 workspace 对象。

正文和过程可分别订阅。收到 `turn.process.updated` 后用 roomId、turnKey 和 revision 定位卡片；展开的面板刷新摘要或指定步骤。连续输出会合并通知，事件本身只携带失效提示。断线后从已应用的事件游标恢复。审批步骤通过 parentId 关联工具步骤，通过 approvalId 调用既有审批接口。历史未采集的回合返回 availability=legacy，仅可显示当时已保存的工具事实；用户公告等返回 none。时间及用量缺失时字段可为空。

默认回合和分组折叠。渲染单个步骤时，可用 `view.steps[step.id] ?? step.defaultCollapsed` 得到此设备的显示状态。折叠偏好按**配对设备＋圆桌＋回合**保存，宿主重启后仍生效。输出详情按 Unicode 字符切片，单次至多 16,384 字符，每步最多保留 65,536 字符，每回合最多 256 步和 1,048,576 字符详情。超限结果用 truncated 或 limited 标记。此面板呈现公开工作过程，厂商没有发布的摘要会自然缺席。

```javascript
const items = await api.roomWorkspaces(roomId);
const panel = await api.processPanel(roomId, turnKey);
await api.setProcessView(roomId, turnKey, {collapsed: false, groups: {tools: false}});
const tools = await api.processSteps(roomId, turnKey, {group: "tools"});
if (tools.items[0]?.hasDetail) {
  const details = await api.processDetail(roomId, turnKey, tools.items[0].id);
  console.log(details.step.attributes, details.text);
}
```

成员配置与目录变更分别广播 member.profile.updated、room.roster.updated 和 member.workspace.updated。以配对设备保存的折叠偏好仅供该设备读取。涉及并发时用 412 重新读取 ETag；遇到 409 应显示 code 和原因，保留用户正在编辑的配置。


## 验收入口

在源码仓库根目录运行 `python server/tests/windows_members_acceptance.py`。脚本启动发行宿主，在两个临时 Git 项目中创建不同角色，验证真实 Codex、Agy、Luna、工作目录、处理步骤、设备折叠状态、重启和显式换目录。该项使用官方运行时登录及模型额度，测试会话会保留在各自的原生历史中。普通无模型回归使用 `python -m unittest discover -s server/tests -v`。
