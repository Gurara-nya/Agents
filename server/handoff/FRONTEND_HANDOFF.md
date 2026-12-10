# AgentsHost 0.7.0 · Windows 前端交付手册

流程图、文件预览关联、本机定位、卡片阶段和精准停止的字段与错误码查阅 [0.7 流程与过程接口](FLOW_AND_PROCESS.md)。

编辑器行内 Tab 补全使用配对设备的 REST 接口，字段、取消请求和采纳统计见 [行内补全接入手册](AUTOCOMPLETE.md)。

轮次、局部事件、全文搜索、批量目录核对和写锁升级方式见 [0.6 时间线与成员接口](TIMELINE_API.md)。原生项目、成员访问与审批、思考等级及结构化消息的接入示例见 [桌面项目与成员设置](DESKTOP_AND_AGENTS.md)。

第一次接入可以先走完一条短链路：配对设备，新建项目，保存一份 Markdown，预览它，把当前版本作为附件发到圆桌，最后做一次本地 Git 提交。这个过程可以在一台没有 Git 软件、没有 Office、没有模型登录的机器上完成。

| 随包文件 | 用途 |
|---|---|
| `openapi.json` | OpenAPI 3.1，包含请求体、响应体、查询参数、条件请求头、错误、事件类型及 MCP 工具。可直接导入接口工具或生成客户端 |
| `agents-client.mjs` | 浏览器或支持 fetch 的 JavaScript 环境使用的传输示例。含配对、保存、预览、媒体展示链接和 WebSocket 握手 |
| `smoke.py` | 只依赖 Python 3 标准库的端到端示例。运行成功后输出项目目录、圆桌 ID 和首个 commit SHA |
| `VALIDATION.md` | 本次 Windows 构建的验收记录 |

成员与执行过程接入见 [自定义成员、项目目录和折叠过程](MEMBERS_AND_PROCESS.md)。这份手册包含邀请角色、显示原生 cwd、切换项目以及按需展开工具明细的完整调用顺序。

## 1. 启动、配对与事件

完整解压 Windows 后端包，运行 **Start Backend.cmd**。主机地址是 `http://127.0.0.1:18820`，数据库在 `%LOCALAPPDATA%\AgentsHost`。已配对的设备可沿用现有令牌。通知区域的宿主图标可生成 5 分钟有效的六位配对码。运行原生成员需要对应 CLI、当前 Windows 用户的厂商登录，以及 Antigravity 桌面版。

- 原生客户端请求 `GET /api/v1/health`，再向 `POST /api/v1/pair` 发送 `{"code":"六位码","deviceName":"我的客户端"}`。成功后将 `deviceToken` 作为 `Authorization: Bearer …` 发送。Windows 原生应用可以用系统凭据管理器保存令牌。受保护接口返回 401 时重新配对。
- 浏览器开发启动脚本默认允许 `http://localhost:5173` 和 `http://127.0.0.1:5173`。其他前端端口可在**启动服务前**设置环境变量 `AGENTS_UI_ORIGINS`，多个完整 origin 用英文逗号隔开。CORS 预检允许 Authorization、Range 和条件请求头。宿主仍绑定回环地址。若已有本机反向代理，应转发正确 Host，或通过 `AGENTS_HOST_NAMES` 指定受信主机名。主机 1.10 起，经转发服务器来的请求 Host 为 `relay.invalid`（主机已信任），并带 `X-Forwarded-For`，不算本机请求（转发协议见 [REMOTE_ACCESS.md](../REMOTE_ACCESS.md)）。
- 配对后读取 `GET /api/v1/capabilities` 得到预览格式、大小上限、默认项目目录与 Git 可用性。读取 `GET /api/v1/bootstrap` 得到项目、成员、待审批及同一时点的事件游标。在线规范在 `GET /api/v1/openapi.json`。
- 原生 WebSocket 在 `/api/v1/stream?cursor=N` 握手时带设备 Bearer。浏览器先调用 **POST /api/v1/stream/ticket**，再把返回的 ticket 用在 `ws://127.0.0.1:18820/api/v1/stream?cursor=N&ticket=…`。票据 30 秒有效，每次握手使用一张。收到 `{seq,type,data}` 后按顺序应用，记录已应用的 seq。断线时用最后已应用的 seq 重连。收到 `resync` 时重拉 bootstrap 和当前房间快照，再从新游标订阅。
- 也可用 `GET /api/v1/events?cursor=N&limit=200` 分页补读，按 nextCursor 和 hasMore 继续；事件已过期时同样返回 resync。
- **省流量与本地缓存（主机 1.11，能力位 `http.contentHash`、`bootstrap.capabilities`、`messages.slimTools`）**：
  - 请求带 `Accept-Encoding: gzip` 时，1 KB 以上的 JSON 和文本响应按 gzip 压缩（`Content-Encoding: gzip`）。
  - `/api/v1/` 下 GET 的 JSON 响应都带 `X-Content-Hash`。客户端存下正文和摘要，下次带 `X-If-Content-Hash: <摘要>` 请求；内容没变时返回 `304`、没有正文，客户端用本地那份。
  - 带整数 `cursor` 的结果（房间快照、bootstrap、消息分页）计算摘要时不含 `cursor`（任何房间有事件游标都会变），当前游标另放在 `X-Cursor`，304 也带；用本地正文时把 `cursor` 换成这个值。
  - `GET /api/v1/bootstrap` 另带 `host`（同 health）和 `capabilities`（同 capabilities），已配对的客户端连接时一次往返即可。
  - 主机 1.12 起，主机连着转发服务器时 `bootstrap` 还带 `updates: {server, port, fingerprint}`（能力位 `updates.relay`）：客户端去 `https://server:port/updates/v1/latest.json` 检查新版本，证书按 `fingerprint` 固定（见 [REMOTE_ACCESS.md](../REMOTE_ACCESS.md#发布新版本检查更新)）。
  - 房间快照、消息分页和单条消息里，带 `processRef` 的消息不再附带 `toolCalls`（聊天列表只显示过程卡片；工具明细走 `/turns/{turnKey}/process`）。没有 `processRef` 的旧消息照旧带。
- `project.files.changed` 包含 projectId、operation 和 paths，表示通过本服务完成的文件操作。刷新相关目录或当前预览即可。宿主若在文件操作中途停止，重启后会发 refresh 通知，客户端应核对路径的实际状态，宿主不会自动重做写操作。原生 Git 或外部编辑器直接改盘后，前端重新检查 entry 和 git/changes。聊天、工作项、产物、附件和审批事件的载荷见规范的 `x-websocket-events`。

用交付样例做首次验收：

```powershell
python .\smoke.py --base http://127.0.0.1:18820
```

脚本会提示输入配对码，在默认项目目录新建一个带随机后缀的测试项目，保留文件及一次提交。它只发群公告，结束时解除本次测试设备的配对。

浏览器项目也可以直接导入随包示例。配对码由用户从本机托盘取得。

```javascript
import { AgentsClient } from "./agents-client.mjs";

const host = new AgentsClient("http://127.0.0.1:18820");
await host.pair(pairingCode, "我的前端");
const { project } = await host.initProject({ name: "训练项目" });
const tree = await host.listFiles(project.id);
console.log(project.path, tree.items);
```

## 2. 没有本地仓库时怎样开始

以下地址省略 `/api/v1`。项目路径指向运行 AgentsHost 的 Windows 主机。

| 用户动作 | 请求 | 结果 |
|---|---|---|
| 只输入项目名 | POST `projects/init`，`{"name":"训练项目","initialBranch":"main"}` | 在默认项目目录下创建工作树和真实的 `.git`，并登记到宿主。默认目录可用 `AGENTS_PROJECTS_DIR` 指定 |
| 选择自定义位置 | POST `projects/init`，`{"name":"实验 A","path":"D:\\Projects\\ExperimentA"}` | 父目录须存在。新目录或已有空目录都可以使用 |
| 普通目录里已有文件 | 先按上例请求，收到 `409 directory_not_empty` 后让用户决定是否传 `allowNonEmpty:true` 重试 | 文件保留原样，后续由用户选取要暂存的文件 |
| 打开现有仓库 | POST `projects`，`{"path":"D:\\Projects\\ExperimentA"}` | 可以选择仓库的子目录，返回所属工作树 |
| 重复创建同一仓库根 | 再次 POST `projects/init` | 返回 200 和 `initialized:false`，已有分支、提交与工作树保持原样 |
| 创建讨论桌 | POST `projects/{projectId}/rooms`，发送 name、goal、memberIds | 返回 201 和 Room。一个项目可以有多张圆桌 |

新建成功是 201。项目刚创建时 `git/changes.head` 为 null，历史为空。创建项目不会自动创建远程仓库、设置全局身份或生成初始提交。在另一工作树的子目录中请求新建会返回 `409 nested_repository`。

**保存第一个 Git 版本。** 先读取 `GET projects/{p}/git/changes`，用返回的 head 作为 expectedHead，并保留 indexVersion。POST `projects/{p}/git/stage` 发送 `{paths,expectedHead,indexVersion}`。检查 `GET projects/{p}/git/diff?scope=staged&path=…` 后，使用**暂存响应里的新 indexVersion** 向 `POST projects/{p}/git/commits` 发送 `{message,author:{name,email},expectedHead,indexVersion}`。提交范围是整个已暂存区，前端应展示清单。作者仅用于本次提交，仓库本身的提交钩子和配置由 Git 库处理。撤销暂存用 `git/unstage`，工作树文件保留。浏览历史用 `git/log`。这些本地操作随宿主内置 Git 库交付，不需要命令行 Git。若另一个客户端改变了分支或暂存区，服务返回 412，重新读取 changes 再操作。

## 3. 文件树、编辑与回收

文件路径始终相对于已注册项目，用 `/` 分隔。通过 URLSearchParams 或等价编码器传入查询参数，中文、空格、`#` 和 `+` 都能正确处理。项目根路径用空字符串。文件接口不接受盘符、`..`、NTFS 数据流、Git 内部目录、重解析点或穿越嵌套仓库的路径。

| 动作 | 接口 | 前端需要保留的状态 |
|---|---|---|
| 展开目录 | GET `projects/{p}/files?path=docs&offset=0&limit=100&q=笔记` | 目录在前，同类按名排序。q 筛选本层名称。nextOffset 为 null 表示最后一页 |
| 选中文件 | GET `projects/{p}/files/entry?path=docs/a.md` | 取返回的 etag。目录列表中的轻量条目 etag 为 null |
| 新建文本 / 上传新文件 | PUT `files/text` 的 JSON 为 `{text,encoding?}`，或 PUT `files/content` 发送原始字节。两者都传 path 查询参数 | 请求头 `If-None-Match: *`；父目录须存在，成功返回 201 |
| 保存已有文件 | 同上 | `If-Match` 的值使用 entry 或上次保存返回的完整双引号 ETag。成功后用新 ETag 替换旧值 |
| 新建目录 | POST `files/directories`，`{path}` | 初次成功为 201 |
| 移动、重命名、复制 | POST `files/move` 或 `files/copy`，`{"from":"old/a.md","to":"new/b.md"}` | 携带源条目的 If-Match。目的父目录须存在，目标重名返回 409 |
| 删除与恢复 | DELETE `files/entry?path=…` 携带 If-Match。GET `files/trash` 查询。POST `files/trash/{trashId}/restore` 恢复 | 保存 trashId。原位置已占用时可传 `{"path":"恢复/a.md"}`。回收区通常位于 Git 控制目录；跨磁盘工作树使用根目录下自忽略的 .agents-host-private。宿主重启后仍可恢复 |

文件写入采用临时文件与同卷替换。大于 2 MiB 的原文件不接受文本整页保存，可改用完整文件上传。文本新建默认 UTF-8，编辑时默认沿用可识别的原编码。接口原样写入提交的换行，编辑器可依据预览文本保留 CRLF。二进制上传使用流式请求，单文件上限为 256 MiB。文本编辑上限为编码后 2 MiB，JSON 编辑请求另有大小上限。复制总量上限为 512 MiB，目录操作最多检查 10,000 个后代。目录 ETag 反映直接子项的元数据；要编辑子文件，应使用该文件自己的 ETag。

### 项目文件搜索（主机 1.9，能力位 `files.search`）

GET `projects/{p}/files/search?q=retry&limit=50` 在整个项目里按名称或路径模糊搜索，供输入框路径补全和快速打开使用。返回 `{query, path, mode, items, total, scanned, truncated}`，`items` 与目录列表的条目同构（`etag` 为 null，带 `previewKind`）。

- **排序**：完全同名 > 去掉扩展名同名 > 名称前缀 > 名称包含 > 路径包含 > 名称子序列 > 路径子序列，同分时文件在前、路径短的在前。`q` 含 `/` 时按路径匹配（`src/sync`），空格分隔的多个关键词须全部命中（`sync retry`）。
- **最近文件**：`q` 为空时 `mode` 为 `recent`，按修改时间返回最近的文件。
- **范围**：`path=src` 只在该目录下搜，`type=file|directory` 只要文件或只要目录。跳过 Git 内部目录、嵌套仓库、链接与重解析点、依赖与构建目录（`node_modules`、`.venv`、`__pycache__`、`.dart_tool` 等）和其他隐藏目录（`.github`、`.vscode` 等除外），并遵守 `.gitignore`。
- **规模**：单次最多扫描 40,000 项或 2.5 秒，超出时 `truncated` 为 true。结果缓存约 8 秒，经接口写入文件后立即失效。

没有这个能力位的旧主机，客户端退回用 `files?path=…&q=…` 在当前目录里按名称筛选。

0.6 支持共享写入。设备可直接保存文件、暂存和提交；成员按自己的访问策略工作。前端在 capabilities.features 包含 `projects.sharedWrites` 时移除申请、释放写锁的按钮，使用 `workspace.writable` 显示该成员能否编辑。文件保存继续携带最新 ETag，Git 操作继续携带 expectedHead 和 indexVersion。

## 4. 预览器怎样选择

对项目文件 GET `projects/{p}/files/preview?path=…`。对附件或产物，在其资源地址后加 `/preview`。成功响应包含 `kind`、`name`、`size`、`mime`、`etag` 和 `links`。OpenAPI 的 Preview 是按 kind 区分的联合类型。

| 返回 kind | 常见输入 | 显示与交互 |
|---|---|---|
| text、code、markdown、diff | 文本、源码、JSON、YAML、Markdown、HTML、SVG、补丁 | 按 text 显示原文或交给前端的安全渲染器。offset 以 Unicode 字符为单位，用 nextOffset 续读。每段最多 65,536 字符，最多分析源文件前 2 MiB。truncated 表示源扫描已截断 |
| table | CSV、TSV | rows 是二维字符串数组，支持引号及单元格内换行。offset/limit 按记录分页 |
| image | PNG、JPEG、GIF、WebP、BMP、TIFF、ICO、AVIF | 读取源尺寸及帧数。请求 links.render 加 edge 得到等比 PNG 缩略图。动画缩略图取首帧，原图通过 content 读取 |
| pdf | PDF | page 从 0 开始，返回 pages、尺寸和可提取文本。links.render 加 page、edge 生成指定页 PNG。扫描件可显示页面图像，文字提取仅限已有文字层 |
| document | DOCX | blocks 保留段落和表格行顺序，按 offset/limit 翻页 |
| workbook | XLSX | sheets 给出工作表列表，page 选择工作表；rows 含原始行号及 cells。保留前 48 列、每格前 512 字符，公式显示为文本，日期与数字按文件存储值展示 |
| slides | PPTX | page 选择幻灯片，读取 paragraphs 和总页数。Office 三类提供结构化内容，原版式通过下载原件查看 |
| audio、video | WAV、MP3、FLAC、MP4、WebM、MOV 等 | 播放器使用内容 URL，支持单段 HTTP Range 拖动与续传。能否解码取决于客户端支持的编解码器 |
| archive | ZIP | 按页列出成员名称、原始和压缩大小。预览不会解压到项目目录 |
| binary | 未识别二进制、旧版二进制 Office、任意其他数据 | 显示文件信息与下载操作。无法解析的已知格式会返回结构化错误，仍可以下载原件 |

PDF、Office、ZIP 的服务端预览上限为 64 MiB。单个 Office XML 部件上限为 8 MiB，图片像素上限为 3,200 万。PNG 渲染最长边可选 32–1600 像素。HTML、SVG 的预览返回文本。请在界面中转义来源内容，避免将其插入可执行页面。文本编码可显式指定 utf-8、utf-8-sig、utf-16、utf-16-le、utf-16-be、gb18030 或 windows-1252。

**原件与播放器。** GET/HEAD `content` 支持 `Range: bytes=0-65535`、后缀区间、If-Range 和 If-None-Match。一次只请求一个区间。206 带 Content-Range，416 带 `bytes */总长度`。用 `disposition=attachment` 强制下载。小型预览可用带 Bearer 的 fetch 获取 Blob，在展示结束时释放 Object URL。

浏览器的图片或播放器标签无法附加任意认证头时，向 **links["view-link"]** 发 POST，用返回的 url 设置 src。链接限定文件版本，5 分钟有效，可多次 Range；设备解除配对或宿主重启后失效。遇到 401、404、412 时重新检查设备、文件版本并重新签发。不要将播放链接、配对码或设备令牌写入公开日志。

## 5. 区分原文件、附件与产物

- **项目文件**随工作树变化。需要发给成员讨论时，向 `POST rooms/{r}/attachments/from-project` 发送 `{path}`，同时携带原文件的 If-Match。也可以用 `POST rooms/{r}/attachments?name=…` 上传原始字节。相同圆桌内，同名同内容的附件重试返回同一 ID。
- **附件**保存不可变快照。先上传，再向 `POST rooms/{r}/messages` 发送 `attachmentIds:[…]`。一条消息至多挂 16 个本桌附件，可以只发附件。clientMessageId 在第一次点击发送时生成，同一请求重试时复用。消息列表和详情都会返回附件 ID。已发布的附件可以由该圆桌成员通过 MCP 的 attachment_preview 检索结构化内容。未发布草稿可用 DELETE 移除；已被消息或产物引用时返回 409。
- **产物**通过 `GET rooms/{r}/artifacts` 分页和 `GET rooms/{r}/artifacts/{id}` 取详情。补丁、测试结果分别提供 diff 和 text 预览。新发布且不超过附件上限的文件产物指向快照。旧产物及超大文件按发布时的 SHA-256 核对工作树；原件有变化时返回 412，旧结论不会悄悄显示成新文件。
- 附件和产物的 content、preview、render、view-link 使用与项目文件相同的响应约定。文本补丁和测试报告可以直接下载。

## 6. 保留已有圆桌功能与错误处理

1.3.0 的项目文件、附件和产物预览接受可选的 `line`（从 1 开始）。文本、源码和 Markdown 可直接从引用行读取，响应中的 `startLine` 是返回片段第一行的行号。`nextOffset` 仍是服务器返回的续页游标。客户端拼接续页时要核对 ETag。通过带路径前缀的反向代理播放音视频时，将 `view-link` 回执中的 `/api/v1/views/…` 接在配对时使用的主机基址后面。

从 1.2.1 起，`POST rooms/{r}/messages` 的 202 回执包含已入库的 `message`。用 `id` 对齐本地消息，并按 `revision` 合并回执和 WebSocket 更新。指挥模式还会返回 `run` 摘要，可立即显示对应安排。对接较早的主机时，收到只有 `id` 的回执即可确认发送，完整消息可从事件流或单条消息接口取得。

原有设备、运行时、原生会话发现与移交、成员模型选择、暂停/恢复/取消、原生审批、面板、双轨纪要等继续使用 v1。新前端按需读取 `rooms/{r}/messages?limit=…&before=…`，返回页内消息按时间正序，nextBefore 可用于向前翻页。首次进入房间仍可用房间快照获得一致的 cursor。MCP 使用角色专属凭据；设备端对接 REST 和 WebSocket 即可。

REST 错误的固定字段为 `{error,code,details,requestId}`。X-Request-Id 可由客户端传入，服务会回传合法的请求标识。OpenAPI 根节点的 `x-error-codes` 按 HTTP 状态列出本版错误代码。对错误优先判断 HTTP 状态与 code，error 用于呈现文字。

| 状态 | 常见 code | 客户端动作 |
|---|---|---|
| 400、403 | invalid_request、invalid_path、origin_forbidden、protected_path | 检查字段、相对路径或开发来源配置 |
| 401、404 | unauthorized、attachment_not_found、view_link_expired | 重新配对、刷新目录，或重新签发一次性用途的链接 |
| 409 | directory_not_empty、destination_exists、attachment_in_use、nothing_staged | 呈现冲突原因，保留用户草稿，让用户决定下一步 |
| 412、428 | revision_conflict、git_state_changed、precondition_required | 重新读取 entry 或 git/changes，展示差异后带新条件提交 |
| 413、415、422 | preview_limit、upload_limit、not_text、no_raster_preview、invalid_document | 缩小上传或预览范围，改用下载。损坏、加密或不支持的文档有明确错误 |
| 416 | invalid_range | 重新获取文件长度和 ETag |
| 502 | runtime_error | 显示原生运行时状态，记录 requestId。写操作重试应遵守上面的幂等与版本规则 |

项目配置、媒体预览、文件编辑、附件引用以及本地 Git 操作都可以单独联调。开始接入真实模型前，可以先在群公告模式完成文件与聊天的整条交互。
