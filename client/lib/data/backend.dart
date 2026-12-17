import 'dart:typed_data';

import 'package:flutter/foundation.dart' show immutable;

import 'autocomplete_models.dart';
import 'events.dart';
import 'models.dart';

/// 连接过程的步骤，用于连接页的进度动画。
enum ConnectStep { resolve, handshake, pair, sync }

extension ConnectStepLabel on ConnectStep {
  String get label => switch (this) {
        ConnectStep.resolve => '解析地址',
        ConnectStep.handshake => '与主机握手',
        ConnectStep.pair => '校验设备',
        ConnectStep.sync => '同步群与成员',
      };
}

/// 接力 / 讨论的控制：暂停、继续、停止；retry = 讨论在某个阶段中断后从这个阶段重来。
enum RelayCommand { pause, resume, stop, retry }

/// 一次文件预览请求：项目文件（projectId + path）、产物（roomId + artifactId）或附件（roomId + attachmentId）。
@immutable
class FilePreviewRequest {
  const FilePreviewRequest.projectFile(String this.projectId, String this.path, {this.page = 0, this.offset = 0, this.limit = 40, this.line})
      : roomId = null,
        artifactId = null,
        attachmentId = null;
  const FilePreviewRequest.artifact(String this.roomId, String this.artifactId, {this.page = 0, this.offset = 0, this.limit = 40, this.line})
      : projectId = null,
        path = null,
        attachmentId = null;
  const FilePreviewRequest.attachment(String this.roomId, String this.attachmentId, {this.page = 0, this.offset = 0, this.limit = 40, this.line})
      : projectId = null,
        path = null,
        artifactId = null;

  final String? projectId;
  final String? path;
  final String? roomId;
  final String? artifactId;
  final String? attachmentId;
  final int page;
  final int offset;
  final int limit;
  final int? line;
}

class BackendException implements Exception {
  const BackendException(
    this.message, {
    this.status,
    this.code,
    this.requestId,
    this.details = const {},
    this.unreachable = false,
  });
  final String message;
  final int? status;

  /// 连不上主机（网络断开、超时、转发服务器说主机离线）。这时可以改用本机缓存离线查看。
  final bool unreachable;

  /// 宿主的错误代码，例如 session_rebind_required、revision_conflict、board_version_conflict、member_busy。
  final String? code;

  /// 宿主的 X-Request-Id（用于排障关联）。
  final String? requestId;

  /// 错误附带的字段，例如 sessionId、etag、roomIds、currentVersion、item。
  final Json details;

  /// 412：别处已修改，需要重新读取。
  bool get conflict => status == 412 || code == 'revision_conflict';
  bool get boardConflict => status == 409 && code == 'board_version_conflict';
  @override
  String toString() => message;
}

/// 客户端看到的“群服务”。主机上的 Python 服务实现它，客户端有两种实现：
///
/// * [MockBackend]：本地模拟，完整演示会议桌、双轨时间对齐纪要、圆桌互评与审批，不需要主机。
/// * [RemoteBackend]：HTTP(S) + WebSocket，对接本机 AgentsHost 调度器（接口契约见 docs/API.md）。
abstract interface class RoomBackend {
  bool get isDemo;

  /// 主机推送的事件流（广播）。
  Stream<BackendEvent> get events;

  Future<HostInfo> connect({void Function(ConnectStep step)? onStep});
  Future<void> close();

  /// 宿主能力声明（0.6/0.7 特性协商：projects.sharedWrites、rounds.flow、turns.fileEvidence 等）。
  Future<HostCapabilities> capabilities();

  /// 往返延迟（毫秒）。
  Future<int> ping();

  Future<List<Member>> listMembers();
  Future<List<Project>> listProjects();
  Future<RoomSnapshot> loadRoom(String roomId, {bool bounded = false});

  // ---------------------------------------------------------------------------
  // 本机缓存（不联网）：上次同样的请求主机返回了什么。没有缓存（或演示模式）时为 null。
  // 界面先显示这一份，同时照常向主机读取（主机没变时回 304，不重传正文）。
  // ---------------------------------------------------------------------------

  Future<RoomSnapshot?> cachedRoom(String roomId, {bool bounded = false});
  Future<MessagesPage?> cachedMessages(String roomId, {String? before, int limit = 80});
  Future<ProcessPanel?> cachedProcessPanel(String roomId, String turnKey);
  Future<ProcessStepPage?> cachedProcessSteps(String roomId, String turnKey, {int offset = 0, int limit = 200, String? fileFormat});
  Future<ProcessDetail?> cachedProcessDetail(
    String roomId,
    String turnKey,
    String stepId, {
    int offset = 0,
    int limit = 4096,
    int? generation,
  });
  Future<FilePreviewData?> cachedPreview(FilePreviewRequest request);

  /// 解除当前设备配对并清除本地凭据（F4）。
  Future<void> forgetDevice();

  /// 历史消息分页、筛选与定位（F1/F3：`before` / `after` / `around` / `authorId` / `roundId` / `includeRoots`）。
  Future<Message> getMessage(String roomId, String messageId);
  Future<MessagesPage> listMessages(
    String roomId, {
    List<String>? authorIds,
    String? kind,
    String? roundId,
    String? before,
    String? after,
    String? around,
    int limit = 80,
    bool includeRoots = false,
  });

  /// 轮次摘要分页（F3：`GET rooms/{r}/rounds`）。
  Future<RoundsPage> listRounds(String roomId, {String? before, int limit = 30});

  /// 按设备保存的房间视图偏好（F4：`GET/PATCH rooms/{r}/view`）。
  Future<RoomViewPrefs> getRoomView(String roomId);
  Future<RoomViewPrefs> patchRoomView(String roomId, Json patch);

  /// 房间全文搜索（F6：`GET rooms/{r}/search`）。
  Future<SearchResult> searchRoom(
    String roomId,
    String query, {
    List<String> scopes = const ['messages', 'process'],
    List<String>? authorIds,
    int limit = 20,
  });

  /// 附件上传、元数据、删除与预览/渲染/下载（F5）。
  Future<AttachmentMeta> uploadAttachment(String roomId, String filename, Uint8List bytes);
  Future<AttachmentMeta> getAttachment(String roomId, String attachmentId);
  Future<void> deleteAttachment(String roomId, String attachmentId);
  Future<FilePreviewData> previewAttachment(String roomId, String attachmentId, {int page = 0, int offset = 0, int limit = 40, int? line});
  Future<Uint8List> renderAttachment(String roomId, String attachmentId, {int page = 0, int edge = 1024});
  Future<(Uint8List bytes, String filename)> downloadAttachment(String roomId, String attachmentId);

  /// 打开（登记）主机上已有的目录 / Git 项目。
  Future<Project> openProject(String path, {String? name});

  /// 新建并初始化 Git 项目（支持默认 projectsHome 或自定义绝对路径）。
  Future<({Project project, bool initialized})> initProject({
    String? name,
    String? path,
    String initialBranch = 'main',
    bool allowNonEmpty = false,
  });

  /// 在同一项目下新建专题圆桌（共用该项目 Git）。
  Future<Room> createRoom(String projectId, {required String name, required List<String> memberIds, String goal = ''});

  /// 会议桌：原子新增或更新单条跟踪面板卡片（0.8 支持 expectedVersion / dependsOn / paths / acceptance）。
  Future<BoardSnapshot> upsertBoardItem(
    String roomId, {
    String? id,
    required String title,
    required BoardItemStatus status,
    String? ownerId,
    String summary = '',
    int? expectedVersion,
    List<String>? dependsOn,
    List<String>? paths,
    AcceptanceSpec? acceptance,
  });

  /// 会议桌：设置当前聚焦目标或聚焦卡片（0.8 支持 expectedVersion）。
  Future<BoardSnapshot> setBoardFocus(
    String roomId, {
    String? goal,
    String? focusItemId,
    int? expectedVersion,
  });

  /// Snapshot v2 分页与详情（0.8）：纪要、产物、产物详情（拉取 diff）、审批页与详情。
  Future<MinutesPage> listMinutes(String roomId, {String? before, int limit = 50});
  Future<ArtifactsPage> listArtifacts(String roomId, {int offset = 0, int limit = 50});
  Future<Artifact> getArtifact(String roomId, String artifactId);
  Future<ApprovalsPage> listApprovals(String roomId, {String? state, String? before, int limit = 40});
  Future<ApprovalRequest> getApproval(String roomId, String approvalId);

  /// 会议桌：人工追加纪要（可选触发轻量书记员时间对齐）。
  Future<MinuteEntry> appendUserMinute(
    String roomId, {
    required String title,
    required List<String> bullets,
    MinuteKind kind = MinuteKind.decision,
    bool triggerScribe = true,
  });

  /// 兼容旧主机接口（现代主机默认并行可写）。
  Future<GitState> setGitWriteLock(String projectId, String? memberId);

  Future<SendReceipt> sendMessage(SendMessageRequest request);

  /// 回合执行过程：折叠卡概览（含本设备折叠偏好）。
  Future<ProcessPanel> processPanel(String roomId, String turnKey);

  /// 过程步骤（按首次出现顺序）；group 为空表示全部分组；0.7 可传 fileFormat=structured。
  Future<ProcessStepPage> processSteps(
    String roomId,
    String turnKey, {
    String? group,
    int offset = 0,
    int limit = 200,
    String? fileFormat,
  });

  /// 单个步骤的结构化信息与可分页的公开文本（支持 0.7 代数校验 generation 与 F7 tail 尾读）。
  Future<ProcessDetail> processDetail(
    String roomId,
    String turnKey,
    String stepId, {
    int offset = 0,
    int limit = 4096,
    int? generation,
    int? tail,
  });

  /// 0.7.0 去重后的回合文件证据列表。
  Future<TurnFilesPage> processFiles(String roomId, String turnKey, {int offset = 0, int limit = 50});

  /// 0.7.0 读取单个回合文件的分页差异正文（携带 version 校验一致性）。
  Future<TurnFilePatchPage> processFilePatch(
    String roomId,
    String turnKey,
    String fileId, {
    int offset = 0,
    int limit = 4096,
    int? version,
  });

  /// 0.7.0 后端流程图（nodes + edges + handoff 精确消息 ID）。
  Future<RoundFlowGraph> roundFlow(String roomId, String roundId, {int limit = 100, String? after});

  /// 保存本设备的折叠偏好：{collapsed, groups:{id:bool}, steps:{id:bool}}，true 表示折叠。
  Future<ProcessView> setProcessView(String roomId, String turnKey, Json patch);
  Future<void> relayControl(String roomId, RelayCommand command);

  /// 单独取消某位成员正在执行或排队中的一轮（可指定圆桌与 turnKey 精准停止单张卡片）。
  Future<void> cancelTurn(String memberId, {String? roomId, String? turnKey});
  Future<void> stopRoom(String roomId);
  Future<MessageRemoval> removeMessage(String roomId, String messageId, {required bool recall});
  Future<int?> roomTokens(String roomId);

  /// 审批决定（F10：支持可选自定义命令前缀 `prefix`）。
  Future<void> resolveApproval(String approvalId, String optionId, {List<String>? prefix});

  /// 席位审批规则管理（F10 / B9）。
  Future<ApprovalRulesDoc> getApprovalRules(String roomId, String memberId);
  Future<ApprovalRulesDoc> putApprovalRules(
    String roomId,
    String memberId,
    List<ApprovalRule> rules, {
    required String etag,
  });

  /// 回答模型提问（F11 / B10）。
  Future<QuestionRequest> answerQuestion(String questionId, {Json? answers, bool cancel = false});

  Future<void> markRead(String roomId);

  // ---------------------------------------------------------------------------
  // 常见文件预览、下载与本机定位（本机连接才支持 reveal）
  // ---------------------------------------------------------------------------

  Future<FilePreviewData> previewProjectFile(String projectId, String path, {int page = 0, int offset = 0, int limit = 40, int? line});
  Future<FilePreviewData> previewArtifact(String roomId, String artifactId, {int page = 0, int offset = 0, int limit = 40, int? line});
  Future<Uint8List> renderProjectFile(String projectId, String path, {int page = 0, int edge = 1024});
  Future<Uint8List> renderArtifact(String roomId, String artifactId, {int page = 0, int edge = 1024});
  Future<(Uint8List bytes, String filename)> downloadProjectFile(String projectId, String path);
  Future<(Uint8List bytes, String filename)> downloadArtifact(String roomId, String artifactId);
  Future<String> revealProjectFile(String projectId, String path);
  Future<String> revealArtifact(String roomId, String artifactId);

  // ---------------------------------------------------------------------------
  // 成员档案（主机级，可复用到多张圆桌）
  // ---------------------------------------------------------------------------

  /// 全部角色档案（不含每轮指令）。includeArchived 为 true 时包括已归档的自定义角色。
  Future<List<MemberProfile>> listProfiles({bool includeArchived = false});

  /// 单个档案，含每轮指令与最新 ETag。
  Future<MemberProfile> getProfile(String memberId);
  Future<MemberProfile> createProfile(ProfileDraft draft);

  /// 修改名称、说明、指令、颜色、默认模型或归档状态（archived）；etag 为上次读取的档案 ETag。
  Future<MemberProfile> updateProfile(String memberId, Json patch, {required String etag});

  /// 运行时模型目录；refresh 为 true 时向官方运行时查询。
  Future<ModelCatalog> modelCatalog(Vendor vendor, {bool refresh = false});

  // ---------------------------------------------------------------------------
  // 圆桌名单与工作目录
  // ---------------------------------------------------------------------------

  /// 邀请已有角色（memberId），或在同一事务里新建并邀请（profile）；workspace 为空时用圆桌项目根目录。
  Future<Member> inviteMember(String roomId, {String? memberId, ProfileDraft? profile, WorkspaceTarget? workspace});

  /// 移出圆桌：公开消息与历史回合保留，重新加入可续接原会话。etag 为该成员工作区的 ETag。
  Future<void> removeMember(String roomId, String memberId, {required String etag});

  /// 本桌参会成员与书记员的工作目录。
  Future<List<MemberWorkspace>> roomWorkspaces(String roomId);
  Future<MemberWorkspace> memberWorkspace(String roomId, String memberId);

  /// 换目录；已有原生会话时须 newSession=true（否则 409 session_rebind_required）。
  Future<MemberWorkspace> setWorkspace(
    String roomId,
    String memberId,
    WorkspaceTarget target, {
    required String etag,
    bool newSession = false,
  });

  /// 按已保存的原生会话 ID 只读核对实际目录。
  Future<MemberWorkspace> verifyWorkspace(String roomId, String memberId);

  /// 批量核对本桌全部成员工作目录（F7：`POST rooms/{r}/workspaces/verify`）。
  Future<List<MemberWorkspace>> verifyRoomWorkspaces(String roomId);

  /// 因换目录保留的旧原生会话。
  Future<List<PastSession>> pastSessions(String roomId, String memberId);

  /// 换回原目录时续接历史原生会话（F7：`POST .../past-sessions/{sessionId}/restore`）。
  Future<MemberWorkspace> restorePastSession(
    String roomId,
    String memberId,
    String sessionId, {
    required String etag,
  });

  // ---------------------------------------------------------------------------
  // 项目目录（工作目录选择器）
  // ---------------------------------------------------------------------------

  /// 列出项目内某个目录（path 为项目相对路径，空串为根目录；F7 支持 type='directory' 只列目录）。
  Future<DirListing> listDirectory(String projectId, String path, {int offset = 0, int limit = 200, String? type, String? query});

  /// 按名称或路径模糊搜索项目文件（能力位 files.search）。[query] 为空时返回最近修改的文件。
  Future<FileSearchResult> searchProjectFiles(String projectId, String query, {String? path, String? type, int limit = 50});

  /// 新建项目内目录，返回其项目相对路径。
  Future<String> makeDirectory(String projectId, String path);

  /// 浏览主机上的文件夹（只列文件夹），供手机等远程设备选择项目或工作目录。
  /// [path] 为空时返回常用位置与磁盘。能力位 `host.directories`（`GET /api/v1/host/directories`）。
  Future<HostDirListing> browseHostDirectories(String? path, {bool hidden = false});

  // ---------------------------------------------------------------------------
  // 成员运行设置（模型、思考强度、权限、审批策略 / Agy 模式）
  // ---------------------------------------------------------------------------

  Future<AgentSettings> agentSettings(String roomId, String memberId);

  /// 修改并应用：宿主会重启该成员的实例（保留原生会话），下一轮生效。etag 为上次读取的设置 ETag。
  Future<AgentSettings> updateAgentSettings(String roomId, String memberId, Json patch, {required String etag});

  /// 某个模型支持的思考强度、权限、审批策略与 Agy 模式。
  Future<AgentOptions> agentOptions(Vendor vendor, String model, {bool refresh = false, String? vendorId});

  // ---------------------------------------------------------------------------
  // Tab 输入补全（服务端托管模型调用、上下文抽取、缓存与统计；前端纯展示）
  // ---------------------------------------------------------------------------

  Future<AutocompleteCatalog> autocompleteCatalog();
  Future<AutocompleteSettings> autocompleteSettings();
  Future<AutocompleteSettings> updateAutocompleteSettings(Json patch, {String? ifMatch});
  Future<AutocompleteModelsResult> autocompleteModels({Json? override});
  Future<AutocompleteTestResult> autocompleteTest({Json? override});
  Future<AutocompletePredictResult> predictAutocomplete(AutocompletePredictRequest request);
  Future<AutocompleteStats> autocompleteStats();
  Future<AutocompleteStats> recordAutocompleteEvent(String event, {int chars = 0, String? roomId});
  Future<AutocompleteStats> resetAutocompleteStats();

  // ---------------------------------------------------------------------------
  // Windows 宿主 0.8 协作与平台管理能力（按 capabilities.features 门控）
  // ---------------------------------------------------------------------------

  /// F9 / B29：全局或单圆桌统一注意力收件箱。
  Future<AttentionFeed> getAttention({String? roomId});
  Future<void> ackAttention(String roomId, String attentionId);

  /// F12 / B15：读取本轮提交给成员的实际上下文与分段。
  Future<TurnContext> turnContext(String roomId, String turnKey);

  /// F13 / B24：回合进行中热注入插话。
  Future<SteerReceipt> steerMember(
    String roomId,
    String memberId, {
    required String turnKey,
    required String text,
    String? clientMessageId,
  });

  /// 人工席位：提交（或 `dryRun` 预览）用户粘贴回来的外部回复。
  /// `handoffTo` 不为空时覆盖回复里写的交付对象；`deliver: false` 只发布、不交付。
  /// `report` 覆盖指挥者任务的报告字段（例如 `{'status': 'blocked'}`），只对指挥者派的任务生效。
  /// `handoffIntent` 覆盖交付方式（交流 / 质疑 / 求助，宿主能力位 `members.calls`），需要同时给出 `handoffTo`。
  Future<ManualReply> submitManualReply(
    String roomId,
    String memberId, {
    required String turnKey,
    required String body,
    bool dryRun = false,
    bool deliver = true,
    List<String>? handoffTo,
    String? handoffNote,
    CallIntent? handoffIntent,
    Json? report,
  });

  /// F16 / B22：计划先审（列表与批准/要求修改/拒绝）。
  Future<List<WorkPlan>> listPlans(String roomId);
  Future<WorkPlan> resolvePlan(
    String planId, {
    required String decision,
    Object? comments,
    int? expectedVersion,
  });

  /// F17 / B23：审阅与行内批注。
  Future<List<CodeReview>> listReviews(String roomId);
  Future<CodeReview> startReview(
    String roomId, {
    required String reviewerId,
    required Object target,
    List<String> focus = const [],
  });
  Future<CodeReview> getReview(String roomId, String reviewId);
  Future<List<ReviewComment>> listArtifactComments(String roomId, String artifactId);
  Future<ReviewComment> postArtifactComment(String roomId, String artifactId, ReviewComment comment);
  Future<void> forwardReviewComments(String roomId, String reviewId, List<String> commentIds);

  /// F19 / B25：按消息分叉出新圆桌。
  Future<ForkReceipt> forkRoom(
    String roomId, {
    required String fromMessageId,
    required String name,
    String? clientRequestId,
  });

  /// F19 / B26：席位 Worktree 预检、合并与清理。
  Future<WorktreeMerge> previewWorktreeMerge(String roomId, String memberId);
  Future<WorktreeMerge> mergeWorktree(String roomId, String memberId, {String action = 'merge'});

  /// F19 / B28：圆桌记忆读写（ETag）与书记员记忆修订提案。
  Future<RoomMemory> getRoomMemory(String roomId);
  Future<RoomMemory> putRoomMemory(String roomId, {required String markdown, required String etag});
  Future<List<MemoryProposal>> listMemoryProposals(String roomId);
  Future<void> resolveMemoryProposal(String roomId, String proposalId, {required String decision});

  /// B14：预热圆桌成员进程。
  Future<List<WarmSeatResult>> warmRoom(String roomId, {List<String>? memberIds});

  /// B3 / B12 / B17 / B19：主机诊断、健康、配置与存储。
  Future<HostDiagnostics> hostDiagnostics();
  Future<HostHealth> hostHealth();
  Future<HostSettingsDoc> hostSettings();
  Future<HostSettingsDoc> patchHostSettings(Json patch, {required String etag});
  Future<HostStorage> hostStorage();

  /// F19 / B30：用量与账户限额（0.9 支持 runId 过滤与 byRun 归因）。
  Future<UsageReport> usageReport({String? roomId, String? runId, String? from, String? to});

  /// F19 / B31：手动注册通用 ACP 运行时档案。
  Future<List<AcpProfile>> listAcpProfiles();
  Future<AcpProfile> createAcpProfile(Json body);
  Future<AcpProfile> updateAcpProfile(String id, Json body, {required String etag});
  Future<void> deleteAcpProfile(String id, {required String etag});

  /// F19 / B32：定时自动化与圆桌主动观察建议。
  Future<List<AutomationRule>> listAutomations();
  Future<AutomationRule> createAutomation(Json body);
  Future<AutomationRule> updateAutomation(String id, Json body, {required String etag});
  Future<void> deleteAutomation(String id, {required String etag});
  Future<ProactiveConfig> getProactive(String roomId);
  Future<ProactiveConfig> setProactive(String roomId, String mode, {required String etag});
  Future<List<ProactiveSuggestion>> listSuggestions(String roomId);
  Future<ProactiveSuggestion> reviewSuggestion(String roomId, String suggestionId);

  // ---------------------------------------------------------------------------
  // Windows 宿主 0.9 圆桌指挥者（Orchestrator · 全三期核心能力）
  // ---------------------------------------------------------------------------

  Future<RunsPage> listRuns(String roomId, {String state = 'all', int limit = 30, String? before});
  Future<OrchestratorRun> getRun(String roomId, String runId);
  Future<RunLogsPage> listRunLogs(String roomId, String runId, {int limit = 100, int? beforeSeq, String? kind});
  Future<RunUsageReport> getRunUsage(String roomId, String runId);

  Future<OrchestratorRun> confirmRun(
    String roomId,
    String runId, {
    required String etag,
    Map<String, String>? answers,
    List<String>? checkIds,
    List<Json>? approvedCheckGrants,
    WorktreeMode? worktreeMode,
  });

  Future<OrchestratorRun> pauseRun(String roomId, String runId, {required String etag, String? reason});
  Future<OrchestratorRun> resumeRun(String roomId, String runId, {required String etag});
  Future<OrchestratorRun> stopRun(
    String roomId,
    String runId, {
    required String etag,
    String? reason,
    bool cancelActiveTurns = true,
  });

  Future<OrchestratorRun> patchRunPlan(
    String roomId,
    String runId, {
    required String planEtag,
    required List<PlanPatchOp> ops,
    String? note,
  });

  Future<({OrchestratorRun run, OrchestratorTaskRun task})> runTaskAction(
    String roomId,
    String runId,
    String taskId, {
    required String etag,
    required String action,
    required int iteration,
    int? attempt,
    String? ownerId,
    String? instruction,
    String? reason,
  });

  Future<({OrchestratorRun run, RunUserItem item})> answerRunUserItem(
    String roomId,
    String runId, {
    required String etag,
    required String userItemId,
    String? text,
    String? option,
    bool? approve,
    int? extendTurns,
    int? extendMinutes,
    int? extendIterations,
  });

  Future<RunWorktreeMergeReceipt> mergeRunWorktrees(
    String roomId,
    String runId, {
    required String etag,
    String action = 'preview',
    String target = 'integration',
    String? memberId,
  });

  Future<OrchestratorRun> syncRunToMemory(
    String roomId,
    String runId, {
    required String etag,
    String mode = 'propose',
    String? markdown,
  });

  Future<RoomOrchestratorSettings> getRoomOrchestratorSettings(String roomId);
  Future<RoomOrchestratorSettings> patchRoomOrchestratorSettings(
    String roomId,
    Json patch, {
    required String etag,
  });

  Future<OrchestratorHabits> getOrchestratorHabits({String? roomId});
  Future<OrchestratorHabits> putOrchestratorHabits(
    String markdown, {
    String? roomId,
    required String etag,
  });
  Future<List<HabitSuggestion>> listHabitSuggestions({String? roomId, String state = 'pending'});
  Future<HabitSuggestion> resolveHabitSuggestion(
    String suggestionId, {
    required String decision,
    String? scope,
  });

  Future<List<OrchestratorTemplate>> listOrchestratorTemplates({String? roomId});
  Future<OrchestratorTemplate> createOrchestratorTemplate({
    required String name,
    String description = '',
    String? sourceRunId,
    String? roomId,
    List<String> tags = const [],
    Json? planSkeleton,
  });
  Future<OrchestratorTemplate> updateOrchestratorTemplate(
    String templateId,
    Json patch, {
    required String etag,
  });
  Future<void> deleteOrchestratorTemplate(String templateId, {required String etag});
}
