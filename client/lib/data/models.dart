import 'package:flutter/foundation.dart';

import 'collab_models.dart';
import 'debate_models.dart';
import 'orchestrator_models.dart';

export 'call_models.dart';
export 'collab_models.dart';
export 'debate_models.dart';
export 'orchestrator_models.dart';

/// 客户端与主机服务之间的数据模型。
///
/// 覆盖：项目与共享 Git 状态、一项目多专题圆桌、消息与投递、会议桌跟踪面板、
/// 双轨时间对齐纪要（参会 AI 交接简报 || 轻量书记员客观纪要）、产物与原生权限审批。
/// 所有 fromJson 都按 docs/API.md 的约定解析，服务端字段缺失时取保守默认值。

typedef Json = Map<String, Object?>;

const userId = 'user';
const systemId = 'system';
const scribeId = 'scribe';
const _keep = Object();

T _enum<T extends Enum>(List<T> values, Object? name, T fallback) => values.asNameMap()[name] ?? fallback;
DateTime _time(Object? v) => v is String ? (DateTime.tryParse(v) ?? DateTime.now()) : DateTime.now();
List<String> _strings(Object? v) => v is List ? v.map((e) => e.toString()).toList() : const [];
List<Json> _maps(Object? v) => v is List ? v.whereType<Map>().map((e) => e.cast<String, Object?>()).toList() : const [];

// ---------------------------------------------------------------------------
// 成员与轻量书记员
// ---------------------------------------------------------------------------

/// `manual` 是人工席位：没有模型，由用户把宿主整理的 Markdown 交给外部助手，再把回复粘贴回来。
enum Vendor { openai, google, deepseek, manual }

extension VendorInfo on Vendor {
  String get label => switch (this) { Vendor.openai => 'OpenAI', Vendor.google => 'Google', Vendor.deepseek => 'DeepSeek Harness', Vendor.manual => '人工席位' };
  String get runtime =>
      switch (this) { Vendor.openai => 'codex app-server', Vendor.google => 'agy acp', Vendor.deepseek => 'dsh --profile acp', Vendor.manual => '人工转交' };
  String get sessionKey =>
      switch (this) { Vendor.openai => 'thread_id', Vendor.google || Vendor.deepseek => 'sessionId', Vendor.manual => 'manual' };
}

enum MemberStatus { offline, idle, queued, thinking, streaming, tool, awaitingApproval, awaitingReply, error }

extension MemberStatusInfo on MemberStatus {
  bool get isBusy => this == MemberStatus.thinking || this == MemberStatus.streaming || this == MemberStatus.tool;
  bool get isActive =>
      isBusy ||
      this == MemberStatus.awaitingApproval ||
      this == MemberStatus.awaitingReply ||
      this == MemberStatus.queued;
  String get label => switch (this) {
        MemberStatus.offline => '离线',
        MemberStatus.idle => '空闲',
        MemberStatus.queued => '排队中',
        MemberStatus.thinking => '思考中',
        MemberStatus.streaming => '正在回复',
        MemberStatus.tool => '执行工具',
        MemberStatus.awaitingApproval => '等待审批',
        MemberStatus.awaitingReply => '等待人工回复',
        MemberStatus.error => '异常',
      };
}

@immutable
class Member {
  const Member({
    required this.id,
    required this.name,
    required this.vendor,
    this.vendorId,
    required this.model,
    this.modelVerified = false,
    this.status = MemberStatus.idle,
    this.queued = 0,
    this.activity,
    this.unavailableReason,
    this.turnKey,
    this.description = '',
    this.aliases = const [],
    this.color,
    this.builtin = false,
    this.archived = false,
    this.defaultModel,
    this.profileEtag,
    this.workspace,
  });

  final String id;
  final String name;
  final Vendor vendor;

  /// 原始厂商标识（例如 `openai`、`google` 或 `acp:<id>`）。
  final String? vendorId;

  bool get isCustomAcp => vendorId != null && vendorId!.startsWith('acp:');
  bool get isKnownVendor =>
      vendorId == null || vendorId == 'openai' || vendorId == 'google' || vendorId == 'deepseek' || vendorId == 'manual';
  String get vendorLabel => !isKnownVendor ? vendorId! : vendor.label;
  String get shortVendorLabel => !isKnownVendor
      ? (isCustomAcp ? 'ACP · ${vendorId!.substring(4)}' : vendorId!)
      : switch (vendor) { Vendor.openai => 'Codex', Vendor.google => 'Agy', Vendor.deepseek => 'DeepSeek', Vendor.manual => '人工席位' };
  String get runtimeLabel => isCustomAcp ? 'generic acp' : (!isKnownVendor ? vendorId! : vendor.runtime);
  String get sessionKey => !isKnownVendor ? 'sessionId' : vendor.sessionKey;

  /// 界面上显示的型号：人工席位没有模型，写“人工转交”。
  String get modelLabel => vendor == Vendor.manual ? '人工转交' : model;

  /// 实际绑定的型号，例如 gpt-6.2-astra / gemini-4-carbon。
  final String model;

  /// 首次完整作答后才标记为已验证（模型目录可能有缓存）。
  final bool modelVerified;
  final MemberStatus status;

  /// 忙时来信排队的条数。
  final int queued;

  /// 正在做什么，比如“复核断网场景”。
  final String? activity;

  /// 模型不可用时显示在成员卡上的原因。
  final String? unavailableReason;
  final String? turnKey;

  /// 档案里的职责说明（成员卡副标题）。
  final String description;

  /// 动态成员别名（用于指挥者自然语言点将匹配，如 6.2 Sol / Neon）。
  final List<String> aliases;

  /// 档案颜色 #RRGGBB；为空时按 ID 取内置配色。
  final String? color;
  final bool builtin;
  final bool archived;

  /// 档案默认模型；已有会话保持其绑定模型（[model]）。
  final String? defaultModel;
  final String? profileEtag;

  /// 本桌工作目录（成员对象来自某张圆桌时才有）。
  final MemberWorkspace? workspace;

  Member copyWith({
    MemberStatus? status,
    int? queued,
    bool? modelVerified,
    String? model,
    Object? activity = _keep,
    Object? unavailableReason = _keep,
    String? name,
    String? description,
    List<String>? aliases,
    Object? color = _keep,
    bool? archived,
    String? defaultModel,
    String? profileEtag,
    Object? workspace = _keep,
  }) =>
      Member(
        id: id,
        name: name ?? this.name,
        vendor: vendor,
        vendorId: vendorId,
        model: model ?? this.model,
        modelVerified: modelVerified ?? this.modelVerified,
        status: status ?? this.status,
        queued: queued ?? this.queued,
        activity: identical(activity, _keep) ? this.activity : activity as String?,
        turnKey: turnKey,
        unavailableReason:
            identical(unavailableReason, _keep) ? this.unavailableReason : unavailableReason as String?,
        description: description ?? this.description,
        aliases: aliases ?? this.aliases,
        color: identical(color, _keep) ? this.color : color as String?,
        builtin: builtin,
        archived: archived ?? this.archived,
        defaultModel: defaultModel ?? this.defaultModel,
        profileEtag: profileEtag ?? this.profileEtag,
        workspace: identical(workspace, _keep) ? this.workspace : workspace as MemberWorkspace?,
      );

  /// 用档案更新显示信息（名称、说明、颜色、默认模型），保留运行状态。
  Member withProfile(MemberProfile p) => copyWith(
        name: p.name,
        description: p.description,
        aliases: p.aliases,
        color: p.color,
        archived: p.archived,
        defaultModel: p.model,
        profileEtag: p.etag,
      );

  factory Member.fromJson(Json j) => Member(
        id: j['id'] as String,
        name: j['name'] as String,
        vendor: _enum(Vendor.values, j['vendor'], Vendor.openai),
        vendorId: j['vendor'] as String?,
        model: j['model'] as String? ?? '',
        modelVerified: j['modelVerified'] as bool? ?? false,
        status: _enum(MemberStatus.values, j['status'], MemberStatus.idle),
        queued: (j['queued'] as num?)?.toInt() ?? 0,
        activity: j['activity'] as String?,
        turnKey: j['turnKey'] as String?,
        unavailableReason: j['unavailableReason'] as String?,
        description: j['description'] as String? ?? '',
        aliases: _strings(j['aliases']),
        color: j['color'] as String?,
        builtin: j['builtin'] as bool? ?? false,
        archived: j['archived'] as bool? ?? false,
        defaultModel: j['defaultModel'] as String?,
        profileEtag: (j['profileEtag'] ?? j['etag']) as String?,
        workspace: j['workspace'] is Map ? MemberWorkspace.fromJson((j['workspace'] as Map).cast<String, Object?>()) : null,
      );
}

enum ScribeStatus { idle, observing, summarizing }

extension ScribeStatusInfo on ScribeStatus {
  String get label => switch (this) {
        ScribeStatus.idle => '待命',
        ScribeStatus.observing => '旁听对齐中',
        ScribeStatus.summarizing => '正在追加纪要…',
      };
}

@immutable
class ScribeInfo {
  const ScribeInfo({
    this.id = scribeId,
    this.name = '轻量书记员',
    this.model = 'lightweight-scribe（占位）',
    this.status = ScribeStatus.observing,
    this.lastAlignedAt,
    this.error,
    this.pending = 0,
  });

  final String id;
  final String name;
  final String model;
  final ScribeStatus status;
  final DateTime? lastAlignedAt;
  final String? error;
  final int pending;

  ScribeInfo copyWith({ScribeStatus? status, Object? lastAlignedAt = _keep}) => ScribeInfo(
        id: id,
        name: name,
        model: model,
        status: status ?? this.status,
        lastAlignedAt: identical(lastAlignedAt, _keep) ? this.lastAlignedAt : lastAlignedAt as DateTime?,
      );

  factory ScribeInfo.fromJson(Json j) => ScribeInfo(
        id: j['id'] as String? ?? scribeId,
        name: j['name'] as String? ?? '轻量书记员',
        model: j['model'] as String? ?? 'lightweight-scribe',
        status: _enum(ScribeStatus.values, j['status'], ScribeStatus.observing),
        error: j['error'] as String?,
        pending: (j['pending'] as num?)?.toInt() ?? 0,
        lastAlignedAt: j['lastAlignedAt'] == null ? null : _time(j['lastAlignedAt']),
      );
}

// ---------------------------------------------------------------------------
// 项目（共享一份 Git）与多专题圆桌
// ---------------------------------------------------------------------------

@immutable
class GitState {
  const GitState({
    this.branch = 'main',
    this.dirtyCount = 0,
    this.lastCommit = '',
    this.writeLockMemberId,
    this.writeLockRoomId,
    this.updatedAt,
  });

  final String branch;
  final int dirtyCount;
  final String lastCommit;

  /// 兼容旧主机保留字段（现代主机默认并行可写）。
  final String? writeLockMemberId;
  final String? writeLockRoomId;
  final DateTime? updatedAt;

  GitState copyWith({
    String? branch,
    int? dirtyCount,
    String? lastCommit,
    Object? writeLockMemberId = _keep,
    DateTime? updatedAt,
  }) =>
      GitState(
        branch: branch ?? this.branch,
        dirtyCount: dirtyCount ?? this.dirtyCount,
        lastCommit: lastCommit ?? this.lastCommit,
        writeLockRoomId: writeLockRoomId,
        writeLockMemberId: identical(writeLockMemberId, _keep) ? this.writeLockMemberId : writeLockMemberId as String?,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  factory GitState.fromJson(Json j) => GitState(
        branch: j['branch'] as String? ?? 'main',
        dirtyCount: (j['dirtyCount'] as num?)?.toInt() ?? 0,
        lastCommit: j['lastCommit'] as String? ?? '',
        writeLockRoomId: j['writeLockRoomId'] as String?,
        writeLockMemberId: j['writeLockMemberId'] as String?,
        updatedAt: j['updatedAt'] == null ? null : _time(j['updatedAt']),
      );
}

@immutable
class Room {
  const Room({
    required this.id,
    required this.projectId,
    required this.name,
    required this.memberIds,
    this.sessions = const {},
    this.active,
    this.unread = 0,
    this.lastPreview,
    this.lastAt,
  });

  final String id;
  final String projectId;
  final String name;
  final List<String> memberIds;

  /// 成员在这个专题圆桌里的原生会话：memberId → thread_id / sessionId。
  final Map<String, String> sessions;
  final bool? active;
  final int unread;
  final String? lastPreview;
  final DateTime? lastAt;

  Room copyWith({
    bool? active,
    int? unread,
    String? lastPreview,
    DateTime? lastAt,
    List<String>? memberIds,
    Map<String, String>? sessions,
  }) =>
      Room(
        id: id,
        projectId: projectId,
        name: name,
        memberIds: memberIds ?? this.memberIds,
        sessions: sessions ?? this.sessions,
        active: active ?? this.active,
        unread: unread ?? this.unread,
        lastPreview: lastPreview ?? this.lastPreview,
        lastAt: lastAt ?? this.lastAt,
      );

  factory Room.fromJson(Json j) => Room(
        id: j['id'] as String,
        projectId: j['projectId'] as String? ?? '',
        name: j['name'] as String,
        memberIds: _strings(j['memberIds']),
        sessions: (j['sessions'] as Map?)?.map((k, v) => MapEntry(k.toString(), v.toString())) ?? const {},
        active: j['active'] as bool?,
        unread: (j['unread'] as num?)?.toInt() ?? 0,
        lastPreview: j['lastPreview'] as String?,
        lastAt: j['lastAt'] == null ? null : _time(j['lastAt']),
      );
}

@immutable
class Project {
  const Project({
    required this.id,
    required this.name,
    required this.path,
    required this.rooms,
    this.git = const GitState(),
  });

  final String id;
  final String name;

  /// 主机上的项目目录（该项目下所有专题圆桌共用同一份 Git）。
  final String path;
  final List<Room> rooms;
  final GitState git;

  Project copyWith({List<Room>? rooms, GitState? git}) => Project(
        id: id,
        name: name,
        path: path,
        rooms: rooms ?? this.rooms,
        git: git ?? this.git,
      );

  factory Project.fromJson(Json j) => Project(
        id: j['id'] as String,
        name: j['name'] as String,
        path: j['path'] as String? ?? '',
        rooms: _maps(j['rooms']).map(Room.fromJson).toList(),
        git: j['git'] is Map ? GitState.fromJson((j['git'] as Map).cast<String, Object?>()) : const GitState(),
      );
}

// ---------------------------------------------------------------------------
// 会议桌：跟踪面板（Tracking Board）
// ---------------------------------------------------------------------------

enum BoardItemStatus { todo, doing, review, blocked, done }

extension BoardItemStatusInfo on BoardItemStatus {
  String get label => switch (this) {
        BoardItemStatus.todo => '待处理',
        BoardItemStatus.doing => '进行中',
        BoardItemStatus.review => '待审阅',
        BoardItemStatus.blocked => '阻塞',
        BoardItemStatus.done => '已完成',
      };

  BoardItemStatus get next => switch (this) {
        BoardItemStatus.todo => BoardItemStatus.doing,
        BoardItemStatus.doing => BoardItemStatus.review,
        BoardItemStatus.review => BoardItemStatus.done,
        BoardItemStatus.blocked => BoardItemStatus.doing,
        BoardItemStatus.done => BoardItemStatus.todo,
      };
}

@immutable
class BoardItem {
  const BoardItem({
    required this.id,
    required this.roomId,
    required this.title,
    this.status = BoardItemStatus.todo,
    this.ownerId,
    this.summary = '',
    this.priority = 0,
    this.artifactIds = const [],
    this.dependsOn = const [],
    this.claimedBy,
    this.claimedAt,
    this.paths = const [],
    this.acceptance,
    this.mandate,
    this.runId,
    this.orchestratorTaskId,
    this.iteration,
    this.updatedBy = systemId,
    required this.updatedAt,
    this.version = 1,
  });

  final String id;
  final String roomId;
  final String title;
  final BoardItemStatus status;
  final String? ownerId;
  final String summary;
  final int priority;
  final List<String> artifactIds;
  final List<String> dependsOn;
  final String? claimedBy;
  final DateTime? claimedAt;
  final List<String> paths;
  final AcceptanceSpec? acceptance;
  final Json? mandate;
  final String? runId;
  final String? orchestratorTaskId;
  final int? iteration;
  final String updatedBy;
  final DateTime updatedAt;
  final int version;

  BoardItem copyWith({
    String? title,
    BoardItemStatus? status,
    Object? ownerId = _keep,
    String? summary,
    int? priority,
    List<String>? artifactIds,
    List<String>? dependsOn,
    Object? claimedBy = _keep,
    Object? claimedAt = _keep,
    List<String>? paths,
    Object? acceptance = _keep,
    Object? mandate = _keep,
    String? updatedBy,
    DateTime? updatedAt,
    int? version,
  }) =>
      BoardItem(
        id: id,
        roomId: roomId,
        title: title ?? this.title,
        status: status ?? this.status,
        ownerId: identical(ownerId, _keep) ? this.ownerId : ownerId as String?,
        summary: summary ?? this.summary,
        priority: priority ?? this.priority,
        artifactIds: artifactIds ?? this.artifactIds,
        dependsOn: dependsOn ?? this.dependsOn,
        claimedBy: identical(claimedBy, _keep) ? this.claimedBy : claimedBy as String?,
        claimedAt: identical(claimedAt, _keep) ? this.claimedAt : claimedAt as DateTime?,
        paths: paths ?? this.paths,
        acceptance: identical(acceptance, _keep) ? this.acceptance : acceptance as AcceptanceSpec?,
        mandate: identical(mandate, _keep) ? this.mandate : mandate as Json?,
        runId: runId,
        orchestratorTaskId: orchestratorTaskId,
        iteration: iteration,
        updatedBy: updatedBy ?? this.updatedBy,
        updatedAt: updatedAt ?? this.updatedAt,
        version: version ?? this.version,
      );

  factory BoardItem.fromJson(Json j) => BoardItem(
        id: j['id'] as String,
        roomId: j['roomId'] as String? ?? '',
        title: j['title'] as String? ?? '',
        status: _enum(BoardItemStatus.values, j['status'], BoardItemStatus.todo),
        ownerId: j['ownerId'] as String?,
        summary: j['summary'] as String? ?? '',
        priority: (j['priority'] as num?)?.toInt() ?? 0,
        artifactIds: _strings(j['artifactIds']),
        dependsOn: _strings(j['dependsOn']),
        claimedBy: j['claimedBy'] as String?,
        claimedAt: j['claimedAt'] == null ? null : _time(j['claimedAt']),
        paths: _strings(j['paths']),
        acceptance: AcceptanceSpec.fromWire(j['acceptance']),
        mandate: (j['mandate'] as Map?)?.cast<String, Object?>(),
        runId: j['runId'] as String?,
        orchestratorTaskId: j['orchestratorTaskId'] as String?,
        iteration: (j['iteration'] as num?)?.toInt(),
        updatedBy: j['updatedBy'] as String? ?? systemId,
        updatedAt: _time(j['updatedAt']),
        version: (j['version'] as num?)?.toInt() ?? 1,
      );
}

@immutable
class BoardSnapshot {
  const BoardSnapshot({
    required this.roomId,
    required this.projectId,
    this.goal = '',
    this.focusItemId,
    this.git = const GitState(),
    this.items = const [],
    required this.updatedAt,
    this.version = 1,
  });

  final String roomId;
  final String projectId;
  final String goal;
  final String? focusItemId;
  final GitState git;
  final List<BoardItem> items;
  final DateTime updatedAt;
  final int version;

  BoardSnapshot copyWith({
    String? goal,
    Object? focusItemId = _keep,
    GitState? git,
    List<BoardItem>? items,
    DateTime? updatedAt,
    int? version,
  }) =>
      BoardSnapshot(
        roomId: roomId,
        projectId: projectId,
        goal: goal ?? this.goal,
        focusItemId: identical(focusItemId, _keep) ? this.focusItemId : focusItemId as String?,
        git: git ?? this.git,
        items: items ?? this.items,
        updatedAt: updatedAt ?? this.updatedAt,
        version: version ?? this.version,
      );

  factory BoardSnapshot.fromJson(Json j) => BoardSnapshot(
        roomId: j['roomId'] as String? ?? '',
        projectId: j['projectId'] as String? ?? '',
        goal: j['goal'] as String? ?? '',
        focusItemId: j['focusItemId'] as String?,
        git: j['git'] is Map ? GitState.fromJson((j['git'] as Map).cast<String, Object?>()) : const GitState(),
        items: _maps(j['items']).map(BoardItem.fromJson).toList(),
        updatedAt: _time(j['updatedAt']),
        version: (j['version'] as num?)?.toInt() ?? 1,
      );
}

// ---------------------------------------------------------------------------
// 会议桌：双轨时间对齐纪要（参会 AI 交接轨 || 轻量书记员轨）
// ---------------------------------------------------------------------------

enum MinuteTrack { participant, scribe, user }

extension MinuteTrackInfo on MinuteTrack {
  String get label => switch (this) {
        MinuteTrack.participant => '参会交接',
        MinuteTrack.scribe => '轻量书记员',
        MinuteTrack.user => '用户拍板',
      };
}

enum MinuteKind { decision, handoff, progress, risk, artifact }

extension MinuteKindInfo on MinuteKind {
  String get label => switch (this) {
        MinuteKind.decision => '定调拍板',
        MinuteKind.handoff => '交接节点',
        MinuteKind.progress => '阶段进展',
        MinuteKind.risk => '风险异议',
        MinuteKind.artifact => '产物落地',
      };
}

@immutable
class MinuteEntry {
  const MinuteEntry({
    required this.id,
    required this.roomId,
    required this.seq,
    required this.milestoneId,
    required this.alignedAt,
    required this.track,
    required this.kind,
    required this.authorId,
    required this.title,
    this.bullets = const [],
    this.refMessageIds = const [],
    this.boardItemId,
    this.gitRef,
    required this.createdAt,
  });

  final String id;
  final String roomId;
  final int seq;

  /// 双轨对齐锚点：同一节点的参会 AI 简报与轻量书记员简报共享同一 milestoneId 与 alignedAt。
  final String milestoneId;
  final DateTime alignedAt;
  final MinuteTrack track;
  final MinuteKind kind;
  final String authorId;
  final String title;
  final List<String> bullets;
  final List<String> refMessageIds;
  final String? boardItemId;
  final String? gitRef;
  final DateTime createdAt;

  factory MinuteEntry.fromJson(Json j) => MinuteEntry(
        id: j['id'] as String,
        roomId: j['roomId'] as String? ?? '',
        seq: (j['seq'] as num?)?.toInt() ?? 0,
        milestoneId: j['milestoneId'] as String? ?? '',
        alignedAt: _time(j['alignedAt']),
        track: _enum(MinuteTrack.values, j['track'], MinuteTrack.participant),
        kind: _enum(MinuteKind.values, j['kind'], MinuteKind.progress),
        authorId: j['authorId'] as String? ?? systemId,
        title: j['title'] as String? ?? '',
        bullets: _strings(j['bullets']),
        refMessageIds: _strings(j['refMessageIds']),
        boardItemId: j['boardItemId'] as String?,
        gitRef: j['gitRef'] as String?,
        createdAt: _time(j['createdAt']),
      );
}

/// 按时间锚点对齐的双轨纪要节点。
@immutable
class AlignedMilestone {
  const AlignedMilestone({
    required this.milestoneId,
    required this.alignedAt,
    required this.kind,
    this.participantEntries = const [],
    this.scribeEntries = const [],
    this.userEntries = const [],
  });

  final String milestoneId;
  final DateTime alignedAt;
  final MinuteKind kind;
  final List<MinuteEntry> participantEntries;
  final List<MinuteEntry> scribeEntries;
  final List<MinuteEntry> userEntries;

  bool get isDualAligned => participantEntries.isNotEmpty && scribeEntries.isNotEmpty;
}

// ---------------------------------------------------------------------------
// 消息与投递
// ---------------------------------------------------------------------------

enum MessageKind { chat, event }

/// uncertain：已发出但结果不明的写操作，保留为“待核对”。
enum MessageState { streaming, done, failed, cancelled, uncertain }

/// 每个收件人各有接收状态。
enum DeliveryState { queued, delivered, working, done, failed, cancelled, uncertain }

DeliveryState deliveryStateOf(Object? value) => switch (value) {
  'preparing' || 'running' => DeliveryState.working,
  _ => _enum(DeliveryState.values, value, DeliveryState.uncertain),
};

class MessageRemoval {
  const MessageRemoval({required this.removedIds, required this.cancelled});
  final List<String> removedIds;
  final List<String> cancelled;

  factory MessageRemoval.fromJson(Json j) => MessageRemoval(
    removedIds: _strings(j['removedIds']),
    cancelled: _strings(j['cancelled']),
  );
}

extension DeliveryLabel on DeliveryState {
  String get label => switch (this) {
        DeliveryState.queued => '排队',
        DeliveryState.delivered => '已送达',
        DeliveryState.working => '处理中',
        DeliveryState.done => '已完成',
        DeliveryState.failed => '失败',
        DeliveryState.cancelled => '已取消',
        DeliveryState.uncertain => '待核对',
      };
}

enum ToolKind { read, edit, execute, search, fetch, other }

enum ToolStatus { pending, running, done, failed }

@immutable
class ToolCall {
  const ToolCall({required this.id, required this.title, required this.kind, required this.status, this.detail});

  final String id;
  final String title;
  final ToolKind kind;
  final ToolStatus status;
  final String? detail;

  ToolCall copyWith({ToolStatus? status, String? detail}) =>
      ToolCall(id: id, title: title, kind: kind, status: status ?? this.status, detail: detail ?? this.detail);

  factory ToolCall.fromJson(Json j) => ToolCall(
        id: j['id'] as String,
        title: j['title'] as String? ?? '',
        kind: _enum(ToolKind.values, j['kind'], ToolKind.other),
        status: _enum(ToolStatus.values, j['status'], ToolStatus.pending),
        detail: j['detail'] as String?,
      );
}

/// 单个收件人的投递记录（0.6+ deliveryRecords：状态 + 对应的回复消息 ID）。
@immutable
class DeliveryRecord {
  const DeliveryRecord({required this.state, this.replyId, this.error, this.updatedAt});
  final String state;
  final String? replyId;
  final String? error;
  final DateTime? updatedAt;

  bool get isActive => state == 'queued' || state == 'running' || state == 'working' || state == 'preparing';

  factory DeliveryRecord.fromJson(Json j) => DeliveryRecord(
        state: j['state'] as String? ?? 'queued',
        replyId: j['replyId'] as String?,
        error: j['error'] as String?,
        updatedAt: j['updatedAt'] == null ? null : _time(j['updatedAt']),
      );
}

@immutable
class Message {
  const Message({
    required this.id,
    required this.roomId,
    required this.authorId,
    required this.createdAt,
    this.to = const [],
    this.replyToId,
    this.body = '',
    this.thoughts = '',
    this.thinkingSeconds,
    this.state = MessageState.done,
    this.kind = MessageKind.chat,
    this.toolCalls = const [],
    this.artifactIds = const [],
    this.deliveries = const {},
    this.deliveryRecords = const {},
    this.meta = const {},
    this.processRef,
    this.attachmentIds = const [],
    this.roundId,
    this.excerpt,
    this.revision = 1,
    this.updatedAt,
    this.purpose,
    this.systemPurpose,
  });

  final String id;
  final String roomId;

  /// user / system / 成员 ID。服务端根据会话凭据填写，客户端不能伪造。
  final String authorId;

  /// 收件人；为空表示面向全群。
  final List<String> to;
  final String? replyToId;
  final DateTime createdAt;
  final String body;
  final String thoughts;
  final int? thinkingSeconds;
  final MessageState state;
  final MessageKind kind;
  final List<ToolCall> toolCalls;
  final List<String> artifactIds;
  final Map<String, DeliveryState> deliveries;

  /// 0.6+ 结构化投递记录：memberId → {state, replyId}（用于各自作答占位与精准关联）。
  final Map<String, DeliveryRecord> deliveryRecords;

  /// 事件消息的附加信息，例如 {type: handoff, from, to, n, limit}。
  final Json meta;

  /// 成员回合的执行过程（工具、计划、中途输出、审批、用量）。
  final ProcessRef? processRef;
  final List<String> attachmentIds;

  /// 所属轮次（由宿主提供时使用；见 docs/BACKEND_REQUESTS.md）。缺省时客户端按回复链推断。
  final String? roundId;

  /// 宿主生成的纯文本摘要（最多 140 字符）。
  final String? excerpt;
  final int revision;
  final DateTime? updatedAt;

  /// 阶段 3 / B29：消息用途（normal / decision_needed / blocker / handoff_to_user）。
  final String? purpose;

  /// 系统消息用途标记。
  final String? systemPurpose;

  bool get isUser => authorId == userId;
  bool get isEvent => kind == MessageKind.event;
  bool get toAll => to.isEmpty;
  bool get isStreaming => state == MessageState.streaming;
  bool get canRecall => isUser && revision > 0 &&
      const {'direct', 'fanout'}.contains(meta['mode']) && deliveries.containsValue(DeliveryState.queued);
  bool get canDelete => revision > 0 && !isEvent && authorId != systemId && !isStreaming &&
      !deliveries.values.any((s) => s == DeliveryState.queued || s == DeliveryState.working || s == DeliveryState.delivered);

  Message copyWith({
    List<String>? to,
    String? body,
    String? thoughts,
    Object? thinkingSeconds = _keep,
    MessageState? state,
    List<ToolCall>? toolCalls,
    List<String>? artifactIds,
    Map<String, DeliveryState>? deliveries,
    Map<String, DeliveryRecord>? deliveryRecords,
    Object? processRef = _keep,
    List<String>? attachmentIds,
    Object? roundId = _keep,
    Object? excerpt = _keep,
    int? revision,
    Object? updatedAt = _keep,
    Object? purpose = _keep,
    Object? systemPurpose = _keep,
    Json? meta,
  }) =>
      Message(
        id: id,
        roomId: roomId,
        authorId: authorId,
        createdAt: createdAt,
        to: to ?? this.to,
        replyToId: replyToId,
        body: body ?? this.body,
        thoughts: thoughts ?? this.thoughts,
        thinkingSeconds: identical(thinkingSeconds, _keep) ? this.thinkingSeconds : thinkingSeconds as int?,
        state: state ?? this.state,
        kind: kind,
        toolCalls: toolCalls ?? this.toolCalls,
        artifactIds: artifactIds ?? this.artifactIds,
        deliveries: deliveries ?? this.deliveries,
        deliveryRecords: deliveryRecords ?? this.deliveryRecords,
        meta: meta ?? this.meta,
        processRef: identical(processRef, _keep) ? this.processRef : processRef as ProcessRef?,
        attachmentIds: attachmentIds ?? this.attachmentIds,
        roundId: identical(roundId, _keep) ? this.roundId : roundId as String?,
        excerpt: identical(excerpt, _keep) ? this.excerpt : excerpt as String?,
        revision: revision ?? this.revision,
        updatedAt: identical(updatedAt, _keep) ? this.updatedAt : updatedAt as DateTime?,
        purpose: identical(purpose, _keep) ? this.purpose : purpose as String?,
        systemPurpose: identical(systemPurpose, _keep) ? this.systemPurpose : systemPurpose as String?,
      );

  factory Message.fromJson(Json j) => Message(
        id: j['id'] as String,
        roomId: j['roomId'] as String,
        authorId: j['authorId'] as String,
        createdAt: _time(j['createdAt']),
        to: _strings(j['to']),
        replyToId: j['replyToId'] as String?,
        body: j['body'] as String? ?? '',
        thoughts: j['thoughts'] as String? ?? '',
        thinkingSeconds: (j['thinkingSeconds'] as num?)?.toInt(),
        state: _enum(MessageState.values, j['state'], MessageState.done),
        kind: _enum(MessageKind.values, j['kind'], MessageKind.chat),
        toolCalls: _maps(j['toolCalls']).map(ToolCall.fromJson).toList(),
        artifactIds: _strings(j['artifactIds']),
        deliveries: {
          if (j['deliveryRecords'] case final Map records)
            for (final e in records.entries)
              e.key.toString(): deliveryStateOf(e.value is Map ? e.value['state'] : e.value),
          if (j['deliveries'] case final Map states)
            for (final e in states.entries) e.key.toString(): deliveryStateOf(e.value),
        },
        deliveryRecords: (j['deliveryRecords'] as Map?)?.map(
              (k, v) => MapEntry(
                k.toString(),
                v is Map ? DeliveryRecord.fromJson(v.cast<String, Object?>()) : DeliveryRecord(state: '$v'),
              ),
            ) ??
            const {},
        meta: (j['meta'] as Map?)?.cast<String, Object?>() ?? const {},
        processRef: j['processRef'] is Map ? ProcessRef.fromJson((j['processRef'] as Map).cast<String, Object?>()) : null,
        attachmentIds: _strings(j['attachmentIds']),
        roundId: j['roundId'] as String?,
        excerpt: j['excerpt'] as String?,
        revision: (j['revision'] as num?)?.toInt() ?? 1,
        updatedAt: j['updatedAt'] == null ? null : _time(j['updatedAt']),
        purpose: j['purpose'] as String?,
        systemPurpose: j['systemPurpose'] as String?,
      );
}

// ---------------------------------------------------------------------------
// 任务、圆桌讨论 / 接力与产物
// ---------------------------------------------------------------------------

/// 发言方式：指挥（0.9 核心编排）、全群、点名、各自作答、讨论，以及向后兼容保留的接力与看板协作。
enum SendMode { orchestrate, group, direct, fanout, discuss, relay, board }

extension SendModeInfo on SendMode {
  String get label => switch (this) {
        SendMode.orchestrate => '指挥',
        SendMode.group => '全群',
        SendMode.direct => '点名',
        SendMode.fanout => '各自作答',
        SendMode.discuss => '讨论',
        SendMode.relay => '接力',
        SendMode.board => '看板协作',
      };

  bool get usesBudget => this == SendMode.relay || this == SendMode.discuss;
  bool get isBoard => this == SendMode.board;
  bool get isOrchestrate => this == SendMode.orchestrate;
  bool get isChatMode => this == SendMode.direct || this == SendMode.group || this == SendMode.fanout;
}

enum RelayStatus { idle, running, paused, awaitingUser, finished, stopped }

extension RelayStatusInfo on RelayStatus {
  String get label => switch (this) {
        RelayStatus.idle => '未开始',
        RelayStatus.running => '进行中',
        RelayStatus.paused => '已暂停',
        RelayStatus.awaitingUser => '等你决定',
        RelayStatus.finished => '已完成',
        RelayStatus.stopped => '已停止',
      };
  bool get isLive => this == RelayStatus.running || this == RelayStatus.paused || this == RelayStatus.awaitingUser;
}

@immutable
class Handoff {
  const Handoff({required this.from, required this.to, required this.at, this.messageId, this.note});
  final String from;
  final String to;
  final DateTime at;
  final String? messageId;
  final String? note;

  factory Handoff.fromJson(Json j) => Handoff(
        from: j['from'] as String,
        to: j['to'] as String,
        at: _time(j['at']),
        messageId: j['messageId'] as String?,
        note: j['note'] as String?,
      );
}

@immutable
class Criterion {
  const Criterion(this.text, {this.done = false});
  final String text;
  final bool done;

  factory Criterion.fromJson(Json j) => Criterion(j['text'] as String? ?? '', done: j['done'] as bool? ?? false);
}

@immutable
class TaskInfo {
  const TaskInfo({
    required this.id,
    required this.roomId,
    required this.goal,
    required this.ownerId,
    required this.participantIds,
    required this.handoffs,
    required this.handoffLimit,
    required this.status,
    this.holderId,
    this.criteria = const [],
    this.chain = const [],
    this.convergence,
    this.mode,
    this.debate,
  });

  final String id;
  final String roomId;
  final String goal;
  final String ownerId;
  final List<String> participantIds;
  final int handoffs;
  final int handoffLimit;
  final RelayStatus status;

  /// 当前持有发言/接力棒的成员（或 user，表示回到用户）。
  final String? holderId;
  final List<Criterion> criteria;
  final List<Handoff> chain;
  final DiscussionConvergence? convergence;

  /// relay / discuss / board。
  final String? mode;

  /// 讨论协议（protocol=debate）的状态；旧宿主或接力式讨论为空。
  final DebateState? debate;

  bool get isDebate => debate != null;

  TaskInfo copyWith({
    int? handoffs,
    RelayStatus? status,
    Object? holderId = _keep,
    List<Criterion>? criteria,
    List<Handoff>? chain,
    Object? convergence = _keep,
    DebateState? debate,
  }) =>
      TaskInfo(
        id: id,
        roomId: roomId,
        goal: goal,
        ownerId: ownerId,
        participantIds: participantIds,
        handoffs: handoffs ?? this.handoffs,
        handoffLimit: handoffLimit,
        status: status ?? this.status,
        holderId: identical(holderId, _keep) ? this.holderId : holderId as String?,
        criteria: criteria ?? this.criteria,
        chain: chain ?? this.chain,
        convergence: identical(convergence, _keep) ? this.convergence : convergence as DiscussionConvergence?,
        mode: mode,
        debate: debate ?? this.debate,
      );

  factory TaskInfo.fromJson(Json j) => TaskInfo(
        id: j['id'] as String,
        roomId: j['roomId'] as String,
        goal: j['goal'] as String? ?? '',
        ownerId: j['ownerId'] as String? ?? '',
        participantIds: _strings(j['participantIds']),
        handoffs: (j['handoffs'] as num?)?.toInt() ?? 0,
        handoffLimit: (j['handoffLimit'] as num?)?.toInt() ?? 8,
        status: _enum(RelayStatus.values, j['status'], RelayStatus.idle),
        holderId: j['holderId'] as String?,
        criteria: _maps(j['criteria']).map(Criterion.fromJson).toList(),
        chain: _maps(j['chain']).map(Handoff.fromJson).toList(),
        convergence: j['convergence'] is Map
            ? DiscussionConvergence.fromJson((j['convergence'] as Map).cast<String, Object?>())
            : null,
        mode: j['mode'] as String?,
        debate: j['protocol'] == 'debate' && j['debate'] is Map
            ? DebateState.fromJson((j['debate'] as Map).cast<String, Object?>())
            : null,
      );
}

enum ArtifactKind { patch, file, tests }

@immutable
class Artifact {
  const Artifact({
    required this.id,
    required this.roomId,
    required this.kind,
    required this.title,
    required this.authorId,
    required this.createdAt,
    this.path,
    this.version = 1,
    this.summary,
    this.diff,
    this.diffBytes = 0,
    this.additions = 0,
    this.deletions = 0,
    this.status,
  });

  final String id;
  final String roomId;
  final ArtifactKind kind;
  final String title;
  final String authorId;
  final DateTime createdAt;
  final String? path;
  final int version;
  final String? summary;

  /// 统一 diff 文本；v2 快照中省略，客户端选中时按需读取详情。
  final String? diff;
  final int diffBytes;
  final int additions;
  final int deletions;
  final String? status;

  Artifact copyWith({Object? diff = _keep, int? diffBytes}) => Artifact(
        id: id,
        roomId: roomId,
        kind: kind,
        title: title,
        authorId: authorId,
        createdAt: createdAt,
        path: path,
        version: version,
        summary: summary,
        diff: identical(diff, _keep) ? this.diff : diff as String?,
        diffBytes: diffBytes ?? this.diffBytes,
        additions: additions,
        deletions: deletions,
        status: status,
      );

  factory Artifact.fromJson(Json j) => Artifact(
        id: j['id'] as String,
        roomId: j['roomId'] as String,
        kind: _enum(ArtifactKind.values, j['kind'], ArtifactKind.file),
        title: j['title'] as String? ?? '',
        authorId: j['authorId'] as String? ?? '',
        createdAt: _time(j['createdAt']),
        path: j['path'] as String?,
        version: (j['version'] as num?)?.toInt() ?? 1,
        summary: j['summary'] as String?,
        diff: j['diff'] as String?,
        diffBytes: (j['diffBytes'] as num?)?.toInt() ?? 0,
        additions: (j['additions'] as num?)?.toInt() ?? 0,
        deletions: (j['deletions'] as num?)?.toInt() ?? 0,
        status: j['status'] as String?,
      );
}

// ---------------------------------------------------------------------------
// 原生权限请求与审批规则（B9 / F10）
// ---------------------------------------------------------------------------

enum PermissionKind { allowOnce, allowAlways, allowSession, allowPrefix, rejectOnce, rejectAlways }

extension PermissionKindInfo on PermissionKind {
  bool get isAllow =>
      this == PermissionKind.allowOnce ||
      this == PermissionKind.allowAlways ||
      this == PermissionKind.allowSession ||
      this == PermissionKind.allowPrefix;
}

@immutable
class PermissionOption {
  const PermissionOption({required this.id, required this.label, required this.kind, this.prefix});
  final String id;
  final String label;
  final PermissionKind kind;

  /// 当 kind == allowPrefix 时，宿主建议的命令参数前缀列表（可由用户微调后回传）。
  final List<String>? prefix;

  factory PermissionOption.fromJson(Json j) => PermissionOption(
        id: j['id'] as String,
        label: j['label'] as String? ?? '',
        kind: _enum(PermissionKind.values, j['kind'], PermissionKind.rejectOnce),
        prefix: j['prefix'] is List ? _strings(j['prefix']) : null,
      );
}

@immutable
class ApprovalRule {
  const ApprovalRule({
    required this.id,
    required this.match,
    required this.decision,
    this.prefix,
    this.glob,
  });

  final String id;

  /// commandPrefix / pathGlob
  final String match;

  /// allow / deny / ask
  final String decision;
  final List<String>? prefix;
  final String? glob;

  Json toJson() => {
        if (id.isNotEmpty) 'id': id,
        'match': match,
        'decision': decision,
        if (match == 'commandPrefix' && prefix != null) 'prefix': prefix,
        if (match == 'pathGlob' && glob != null) 'glob': glob,
      };

  String get patternLabel => match == 'commandPrefix' ? (prefix ?? const []).join(' ') : (glob ?? '');

  factory ApprovalRule.fromJson(Json j) => ApprovalRule(
        id: j['id'] as String? ?? '',
        match: j['match'] as String? ?? 'commandPrefix',
        decision: j['decision'] as String? ?? 'allow',
        prefix: j['prefix'] is List ? _strings(j['prefix']) : null,
        glob: j['glob'] as String?,
      );
}

/// 宿主内置固定安全守卫（只读，展示在权限页中，不随规则 PUT 修改）。
@immutable
class ApprovalGuard {
  const ApprovalGuard({required this.id, required this.text});
  final String id;
  final String text;

  factory ApprovalGuard.fromJson(Json j) => ApprovalGuard(
        id: j['id'] as String? ?? '',
        text: j['text'] as String? ?? '',
      );
}

@immutable
class ApprovalRulesDoc {
  const ApprovalRulesDoc({
    required this.roomId,
    required this.memberId,
    this.revision = 1,
    this.etag = '',
    this.rules = const [],
    this.guards = const [],
  });

  final String roomId;
  final String memberId;
  final int revision;
  final String etag;
  final List<ApprovalRule> rules;
  final List<ApprovalGuard> guards;

  factory ApprovalRulesDoc.fromJson(Json j) => ApprovalRulesDoc(
        roomId: j['roomId'] as String? ?? '',
        memberId: j['memberId'] as String? ?? '',
        revision: (j['revision'] as num?)?.toInt() ?? 1,
        etag: j['etag'] as String? ?? '',
        rules: _maps(j['rules']).map(ApprovalRule.fromJson).toList(),
        guards: _maps(j['guards']).map(ApprovalGuard.fromJson).toList(),
      );
}

@immutable
class ApprovalRequest {
  const ApprovalRequest({
    required this.id,
    required this.roomId,
    required this.memberId,
    required this.action,
    required this.detail,
    required this.options,
    required this.createdAt,
    this.cwd,
    this.reason,
    this.resolvedOptionId,
    this.stepId,
    this.turnKey,
    this.risk = const [],
    this.suggestedRule,
    this.compact = false,
  });

  final String id;
  final String roomId;
  final String memberId;
  final String action;
  final String detail;
  final String? cwd;
  final String? reason;
  final List<PermissionOption> options;
  final DateTime createdAt;
  final String? resolvedOptionId;
  final String? stepId;
  final String? turnKey;
  final List<String> risk;
  final ApprovalRule? suggestedRule;
  final bool compact;

  bool get isPending => resolvedOptionId == null;
  bool get isHighRisk =>
      risk.contains('blocked') ||
      risk.contains('protected_write') ||
      risk.contains('force_push') ||
      risk.contains('protected_git');

  PermissionOption? get resolvedOption => options.where((o) => o.id == resolvedOptionId).firstOrNull;

  ApprovalRequest resolve(String optionId) => ApprovalRequest(
        id: id,
        roomId: roomId,
        memberId: memberId,
        action: action,
        detail: detail,
        options: options,
        createdAt: createdAt,
        cwd: cwd,
        reason: reason,
        resolvedOptionId: optionId,
        stepId: stepId,
        turnKey: turnKey,
        risk: risk,
        suggestedRule: suggestedRule,
        compact: compact,
      );

  factory ApprovalRequest.fromJson(Json j) => ApprovalRequest(
        id: j['id'] as String,
        roomId: j['roomId'] as String,
        memberId: j['memberId'] as String,
        action: j['action'] as String? ?? '',
        detail: j['detail'] as String? ?? '',
        cwd: j['cwd'] as String?,
        reason: j['reason'] as String?,
        options: _maps(j['options']).map(PermissionOption.fromJson).toList(),
        createdAt: _time(j['createdAt']),
        resolvedOptionId: j['resolvedOptionId'] as String?,
        stepId: j['stepId'] as String?,
        turnKey: j['turnKey'] as String?,
        risk: _strings(j['risk']),
        suggestedRule: j['suggestedRule'] is Map
            ? ApprovalRule.fromJson((j['suggestedRule'] as Map).cast<String, Object?>())
            : null,
        compact: j['compact'] as bool? ?? false,
      );
}

// ---------------------------------------------------------------------------
// 模型提问卡（B10 / F11）
// ---------------------------------------------------------------------------

@immutable
class QuestionOption {
  const QuestionOption({required this.label, this.description = ''});
  final String label;
  final String description;

  factory QuestionOption.fromJson(Json j) => QuestionOption(
        label: j['label'] as String? ?? '',
        description: j['description'] as String? ?? '',
      );
}

@immutable
class QuestionField {
  const QuestionField({
    required this.id,
    required this.question,
    this.header = '',
    this.type = 'string',
    this.required = true,
    this.isOther = false,
    this.isSecret = false,
    this.options = const [],
    this.enumValues = const [],
    this.url,
  });

  final String id;
  final String question;
  final String header;
  final String type;
  final bool required;
  final bool isOther;
  final bool isSecret;
  final List<QuestionOption> options;
  final List<Object?> enumValues;
  final String? url;

  factory QuestionField.fromJson(Json j) => QuestionField(
        id: j['id'] as String? ?? '',
        question: j['question'] as String? ?? '',
        header: j['header'] as String? ?? '',
        type: j['type'] as String? ?? 'string',
        required: j['required'] as bool? ?? true,
        isOther: j['isOther'] as bool? ?? false,
        isSecret: j['isSecret'] as bool? ?? false,
        options: _maps(j['options']).map(QuestionOption.fromJson).toList(),
        enumValues: j['enum'] is List ? List<Object?>.from(j['enum'] as List) : const [],
        url: j['url'] as String?,
      );
}

@immutable
class QuestionRequest {
  const QuestionRequest({
    required this.id,
    required this.roomId,
    required this.memberId,
    required this.turnKey,
    required this.questions,
    required this.createdAt,
    this.stepId,
    this.method = 'item/tool/requestUserInput',
    this.isBlocking = true,
    this.autoResolutionMs,
    this.state = 'pending',
    this.answer,
    this.answeredAt,
  });

  final String id;
  final String roomId;
  final String memberId;
  final String turnKey;
  final String? stepId;
  final String method;
  final List<QuestionField> questions;
  final bool isBlocking;
  final int? autoResolutionMs;
  final String state;
  final Json? answer;
  final DateTime createdAt;
  final DateTime? answeredAt;

  bool get isPending => state == 'pending';

  factory QuestionRequest.fromJson(Json j) => QuestionRequest(
        id: j['id'] as String,
        roomId: j['roomId'] as String? ?? '',
        memberId: j['memberId'] as String? ?? '',
        turnKey: j['turnKey'] as String? ?? '',
        stepId: j['stepId'] as String?,
        method: j['method'] as String? ?? 'item/tool/requestUserInput',
        questions: _maps(j['questions']).map(QuestionField.fromJson).toList(),
        isBlocking: j['isBlocking'] as bool? ?? true,
        autoResolutionMs: (j['autoResolutionMs'] as num?)?.toInt(),
        state: j['state'] as String? ?? 'pending',
        answer: j['answer'] is Map ? (j['answer'] as Map).cast<String, Object?>() : null,
        createdAt: _time(j['createdAt']),
        answeredAt: j['answeredAt'] == null ? null : _time(j['answeredAt']),
      );
}

// ---------------------------------------------------------------------------
// 历史翻页、轮次摘要、房间视图偏好、搜索与附件（F3 / F5 / F6 / F7）
// ---------------------------------------------------------------------------

@immutable
class MessagesPage {
  const MessagesPage({this.items = const [], this.nextBefore, this.nextAfter, this.cursor = 0});
  final List<Message> items;
  final String? nextBefore;
  final String? nextAfter;
  final int cursor;

  factory MessagesPage.fromJson(Json j) => MessagesPage(
        items: _maps(j['items']).map(Message.fromJson).toList(),
        nextBefore: j['nextBefore'] as String?,
        nextAfter: j['nextAfter'] as String?,
        cursor: (j['cursor'] as num?)?.toInt() ?? 0,
      );
}

@immutable
class RoundSummary {
  const RoundSummary({
    required this.id,
    required this.roomId,
    this.mode = SendMode.direct,
    this.recipients = const [],
    this.authors = const [],
    this.messageCount = 0,
    this.replyCount = 0,
    required this.startedAt,
    required this.lastAt,
    this.state = 'done',
    this.lastMessageId,
    this.lastAuthorId,
    this.lastExcerpt,
    this.convergence,
  });

  final String id;
  final String roomId;
  final SendMode mode;
  final List<String> recipients;
  final List<String> authors;
  final int messageCount;
  final int replyCount;
  final DateTime startedAt;
  final DateTime lastAt;
  final String state;
  final String? lastMessageId;
  final String? lastAuthorId;
  final String? lastExcerpt;
  final DiscussionConvergence? convergence;

  bool get active => state == 'active';

  factory RoundSummary.fromJson(Json j) {
    final last = j['last'] is Map ? (j['last'] as Map).cast<String, Object?>() : null;
    return RoundSummary(
      id: j['id'] as String,
      roomId: j['roomId'] as String? ?? '',
      mode: _enum(SendMode.values, j['mode'], SendMode.direct),
      recipients: _strings(j['recipients']),
      authors: _strings(j['authors']),
      messageCount: (j['messageCount'] as num?)?.toInt() ?? 0,
      replyCount: (j['replyCount'] as num?)?.toInt() ?? 0,
      startedAt: _time(j['startedAt']),
      lastAt: _time(j['lastAt'] ?? j['startedAt']),
      state: j['state'] as String? ?? 'done',
      lastMessageId: last?['messageId'] as String?,
      lastAuthorId: last?['authorId'] as String?,
      lastExcerpt: last?['excerpt'] as String?,
      convergence: j['convergence'] is Map
          ? DiscussionConvergence.fromJson((j['convergence'] as Map).cast<String, Object?>())
          : null,
    );
  }
}

@immutable
class RoundsPage {
  const RoundsPage({this.items = const [], this.nextBefore});
  final List<RoundSummary> items;
  final String? nextBefore;

  factory RoundsPage.fromJson(Json j) => RoundsPage(
        items: _maps(j['items']).map(RoundSummary.fromJson).toList(),
        nextBefore: j['nextBefore'] as String?,
      );
}

@immutable
class RoomViewPrefs {
  const RoomViewPrefs({this.authorFilter = const [], this.showEvents = true, this.rounds = const {}});
  final List<String> authorFilter;
  final bool showEvents;
  final Map<String, bool> rounds;

  factory RoomViewPrefs.fromJson(Json j) => RoomViewPrefs(
        authorFilter: _strings(j['authorFilter']),
        showEvents: j['showEvents'] as bool? ?? true,
        rounds: (j['rounds'] as Map?)?.map((k, v) => MapEntry(k.toString(), v == true)) ?? const {},
      );
}

@immutable
class SearchHit {
  const SearchHit({
    required this.scope,
    this.messageId,
    this.turnKey,
    this.stepId,
    required this.authorId,
    required this.createdAt,
    required this.snippet,
    this.highlights = const [],
  });

  final String scope;
  final String? messageId;
  final String? turnKey;
  final String? stepId;
  final String authorId;
  final DateTime createdAt;
  final String snippet;
  final List<(int, int)> highlights;

  factory SearchHit.fromJson(Json j) {
    final hl = <(int, int)>[];
    if (j['highlights'] is List) {
      for (final pair in (j['highlights'] as List)) {
        if (pair is List && pair.length >= 2 && pair[0] is num && pair[1] is num) {
          hl.add(((pair[0] as num).toInt(), (pair[1] as num).toInt()));
        }
      }
    }
    return SearchHit(
      scope: j['scope'] as String? ?? 'messages',
      messageId: j['messageId'] as String?,
      turnKey: j['turnKey'] as String?,
      stepId: j['stepId'] as String?,
      authorId: j['authorId'] as String? ?? systemId,
      createdAt: _time(j['createdAt']),
      snippet: j['snippet'] as String? ?? '',
      highlights: hl,
    );
  }
}

@immutable
class SearchResult {
  const SearchResult({this.items = const [], this.indexingPending = 0});
  final List<SearchHit> items;
  final int indexingPending;

  factory SearchResult.fromJson(Json j) => SearchResult(
        items: _maps(j['items']).map(SearchHit.fromJson).toList(),
        indexingPending: ((j['indexing'] as Map?)?['pending'] as num?)?.toInt() ?? 0,
      );
}

@immutable
class AttachmentMeta {
  const AttachmentMeta({
    required this.id,
    required this.roomId,
    required this.name,
    this.size = 0,
    this.mime = 'application/octet-stream',
    this.sha256,
    this.createdAt,
  });

  final String id;
  final String roomId;
  final String name;
  final int size;
  final String mime;
  final String? sha256;
  final DateTime? createdAt;

  factory AttachmentMeta.fromJson(Json j) => AttachmentMeta(
        id: j['id'] as String,
        roomId: j['roomId'] as String? ?? '',
        name: j['name'] as String? ?? j['filename'] as String? ?? j['id'] as String,
        size: (j['size'] as num?)?.toInt() ?? 0,
        mime: j['mime'] as String? ?? 'application/octet-stream',
        sha256: j['sha256'] as String?,
        createdAt: j['createdAt'] == null ? null : _time(j['createdAt']),
      );
}

// ---------------------------------------------------------------------------
// 主机与快照
// ---------------------------------------------------------------------------

@immutable
class HostInfo {
  const HostInfo({required this.name, required this.version, this.protocol = 1, this.runtimes = const []});

  final String name;
  final String version;
  final int protocol;
  final List<String> runtimes;

  factory HostInfo.fromJson(Json j) => HostInfo(
        name: j['name'] as String? ?? '主机',
        version: j['version'] as String? ?? '',
        protocol: (j['protocol'] as num?)?.toInt() ?? 1,
        runtimes: _strings(j['runtimes']),
      );
}

class RoomSnapshot {
  const RoomSnapshot({
    required this.room,
    required this.messages,
    this.cursor = 0,
    this.members = const [],
    this.scribe,
    this.task,
    this.board,
    this.minutes = const [],
    this.artifacts = const [],
    this.approvals = const [],
    this.questions = const [],
    this.minutesCursor,
    this.artifactsNextOffset,
    this.pendingApprovalsCursor,
    this.resolvedApprovalsCursor,
    this.activeRuns = const [],
    this.runsNextBefore,
    this.view,
    this.roundsPage,
  });

  final Room room;
  final int cursor;
  final List<Member> members;
  final ScribeInfo? scribe;
  final List<Message> messages;
  final TaskInfo? task;
  final BoardSnapshot? board;
  final List<MinuteEntry> minutes;
  final List<Artifact> artifacts;
  final List<ApprovalRequest> approvals;
  final List<QuestionRequest> questions;
  final String? minutesCursor;
  final int? artifactsNextOffset;
  final String? pendingApprovalsCursor;
  final String? resolvedApprovalsCursor;
  final List<RunSummary> activeRuns;
  final String? runsNextBefore;
  final RoomViewPrefs? view;
  final RoundsPage? roundsPage;

  factory RoomSnapshot.fromJson(Json j) => RoomSnapshot(
        view: switch (j['timeline']) {
          {'view': final Map view} => RoomViewPrefs.fromJson(view.cast<String, Object?>()),
          _ => null,
        },
        roundsPage: switch (j['timeline']) {
          {'rounds': final Map rounds} => RoundsPage.fromJson(rounds.cast<String, Object?>()),
          _ => null,
        },
        cursor: (j['cursor'] as num?)?.toInt() ?? 0,
        members: _maps(j['members']).map(Member.fromJson).toList(),
        scribe: j['scribe'] is Map ? ScribeInfo.fromJson((j['scribe'] as Map).cast<String, Object?>()) : null,
        room: Room.fromJson((j['room'] as Map).cast<String, Object?>()),
        messages: _maps(j['messages']).map(Message.fromJson).toList(),
        task: j['task'] == null ? null : TaskInfo.fromJson((j['task'] as Map).cast<String, Object?>()),
        board: j['board'] == null ? null : BoardSnapshot.fromJson((j['board'] as Map).cast<String, Object?>()),
        minutes: _maps(j['minutes']).map(MinuteEntry.fromJson).toList(),
        artifacts: _maps(j['artifacts']).map(Artifact.fromJson).toList(),
        approvals: _maps(j['approvals']).map(ApprovalRequest.fromJson).toList(),
        questions: _maps(j['questions']).map(QuestionRequest.fromJson).toList(),
        minutesCursor: j['minutesCursor'] as String?,
        artifactsNextOffset: (j['artifactsNextOffset'] as num?)?.toInt(),
        pendingApprovalsCursor: j['pendingApprovalsCursor'] as String?,
        resolvedApprovalsCursor: j['resolvedApprovalsCursor'] as String?,
        activeRuns: _maps(j['activeRuns']).map(RunSummary.fromJson).toList(),
        runsNextBefore: j['runsNextBefore'] as String?,
      );
}

/// 已接收的消息。早期主机只回传 id，指挥模式额外返回运行摘要。
class SendReceipt {
  const SendReceipt({required this.id, this.message, this.run});

  final String id;
  final Message? message;
  final RunSummary? run;
}

/// 客户端发言请求。clientMessageId 由客户端生成，服务端据此去重。
class SendMessageRequest {
  const SendMessageRequest({
    required this.clientMessageId,
    required this.roomId,
    required this.body,
    required this.mode,
    this.recipients = const [],
    this.replyToId,
    this.handoffLimit,
    this.doneWhen,
    this.attachmentIds = const [],
    this.board,
    this.orchestrate,
    this.discussion,
    this.allowMemberCalls = true,
  });

  final String clientMessageId;
  final String roomId;
  final String body;
  final SendMode mode;

  /// 点名：1 位；各自作答/圆桌互评/看板协作：若干位；接力：按顺序，第一位是起点；指挥可为空。
  final List<String> recipients;
  final String? replyToId;
  final int? handoffLimit;
  final String? doneWhen;
  final List<String> attachmentIds;

  /// mode=board 时的结构化看板定义：{budget, items:[{id,title,dependsOn,paths,acceptance}]}。
  final Json? board;

  /// mode=orchestrate 时的指挥参数：{runId, templateId, autoStart, observeOnly, worktreeMode}。
  final Json? orchestrate;

  /// mode=discuss 且宿主支持 discussion.debate 时的讨论协议参数；为空则是接力式讨论。
  final DebateOptions? discussion;
  final bool allowMemberCalls;

  /// 讨论协议下全体参与者并行立论；接力式只唤醒第一位。
  List<String> get firstWake => switch (mode) {
    SendMode.group || SendMode.orchestrate || SendMode.board => const [],
    SendMode.relay => recipients.take(1).toList(),
    SendMode.discuss when discussion == null => recipients.take(1).toList(),
    _ => recipients,
  };

  Json toJson() => {
        'clientMessageId': clientMessageId,
        'body': body,
        'mode': mode.name,
        'recipients': recipients,
        if (mode.isChatMode && !allowMemberCalls) 'allowMemberCalls': false,
        if (replyToId != null) 'replyToId': replyToId,
        if (attachmentIds.isNotEmpty) 'attachmentIds': attachmentIds,
        if (mode.usesBudget) 'relay': {if (handoffLimit != null) 'handoffLimit': handoffLimit, 'doneWhen': doneWhen},
        if (mode.isBoard && board != null) 'board': board,
        if (mode.isOrchestrate && orchestrate != null) 'orchestrate': orchestrate,
        if (mode == SendMode.discuss && discussion != null) 'discussion': discussion!.toJson(),
      };
}

// ---------------------------------------------------------------------------
// 回合执行过程：GET rooms/{r}/turns/{turnKey}/process（+ /steps、/steps/{id}、/view）
// ---------------------------------------------------------------------------

/// 宿主能力声明（GET /api/v1/capabilities）。
@immutable
class HostCapabilities {
  const HostCapabilities({
    this.features = const {},
    this.localClient,
    this.projectsHome,
    this.defaultBranch = 'main',
  });
  final Set<String> features;

  /// 后端判定的本机直连标识（回环且无反代转发头）；老宿主未返回时为 null。
  final bool? localClient;

  /// 主机默认新建项目目录（capabilities.projectsHome）。
  final String? projectsHome;

  /// 主机新建 Git 仓库默认分支名（capabilities.git.defaultBranch）。
  final String defaultBranch;

  bool has(String feature) => features.contains(feature);
  bool get sharedWrites => has('projects.sharedWrites');
  bool get roundsFlow => has('rounds.flow');
  bool get fileEvidence => has('turns.fileEvidence');
  bool get activitySummary => has('turns.activitySummary');
  bool get detailGeneration => has('turns.detailGeneration');
  bool get autocomplete => has('autocomplete');
  bool get revealLocal => has('files.revealLocal');

  /// 项目文件模糊搜索（GET /projects/{id}/files/search）：输入框路径补全、快速打开。
  bool get filesSearch => has('files.search');

  /// 列出项目目录（含文件），老主机也都有。
  bool get filesBrowse => has('files.browse');
  bool get turnsPhase => has('turns.phase');
  bool get cancelQueued => has('turns.cancelQueued');
  bool get projectInit => has('project.init');
  bool get agyTurbo => has('agy.turbo');
  bool get agyRichOptions => has('agy.richOptions');
  bool get messagesRounds => has('messages.rounds');
  bool get roomsView => has('rooms.view');
  bool get roomsSearch => has('rooms.search');
  bool get messagesAttachments => has('messages.attachments');
  bool get workspacesBatchVerify => has('workspaces.batchVerify');
  bool get workspacesRestoreSession => has('workspaces.restoreSession');
  bool get snapshotV2 => has('snapshot.v2');
  bool get approvalsRules => has('approvals.rules');
  bool get questions => has('questions');
  bool get attention => has('attention');
  bool get turnContext => has('turn.context');
  bool get turnsSteer => has('turns.steer');
  bool get hostDiagnostics => has('host.diagnostics');
  bool get messagePatchToolCall => has('messagePatch.toolCall');
  bool get messageEventsLive => has('messageEvents.live');
  bool get searchBackground => has('search.background');
  bool get discussionSignal => has('discussion.signal');
  bool get discussionDebate => has('discussion.debate');
  bool get boardExpectedVersion => has('board.expectedVersion');
  bool get boardCollaboration => has('board.collaboration');
  bool get boardAcceptanceGate => has('board.acceptanceGate');
  bool get plansGate => has('plans.gate');
  bool get reviews => has('reviews');
  bool get roomsFork => has('rooms.fork');
  bool get workspacesWorktree => has('workspaces.worktree');
  bool get roomsMemory => has('rooms.memory');
  bool get roomsWarm => has('rooms.warm');
  bool get hostHealth => has('host.health');
  bool get hostSettings => has('host.settings');
  bool get hostUltraMode => has('host.ultraMode');
  bool get hostStorage => has('host.storage');

  /// 远程浏览主机上的文件夹（手机等远程设备选择项目 / 工作目录）。
  bool get hostDirectories => has('host.directories');
  bool get hostUsage => has('host.usage');
  bool get deepseekHarness => has('runtimes.deepseek');
  bool get runtimesAcpProfiles => has('runtimes.acpProfiles');
  bool get hostAutomations => has('host.automations');
  bool get orchestratorV1 => has('orchestrator.v1');
  bool get orchestratorControls => has('orchestrator.controls');
  bool get orchestratorMultiRun => has('orchestrator.multiRun');
  bool get orchestratorCheckIds => has('orchestrator.checkIds');
  bool get membersAliases => has('members.aliases');
  bool get membersAgentPage => has('members.agentPage');

  /// 人工席位：宿主整理 Markdown 输入，用户粘贴外部回复（`POST …/manual-reply`）。
  bool get membersManualSeat => has('members.manualSeat');

  /// 对话模式里成员可以互相点名交流、质疑、求助（send_message 的 intent，见 call_models.dart）。
  bool get membersCalls => has('members.calls');
  bool get memberCallsToggle => has('members.callsToggle');
  bool get stopRoomWork => has('rooms.stopAll');
  bool get recallMessages => has('messages.recall');
  bool get deleteMessages => has('messages.delete');
  bool get roomTokenUsage => has('rooms.tokenUsage');
  bool get artifactsPreview => has('artifacts.preview') || has('files.browse');

  factory HostCapabilities.fromJson(Json j) => HostCapabilities(
        features: _strings(j['features']).toSet(),
        localClient: j['localClient'] as bool?,
        projectsHome: j['projectsHome'] as String?,
        defaultBranch: ((j['git'] as Map?)?['defaultBranch'] as String?) ?? 'main',
      );
}

/// 0.8 卡片精细阶段（收到谁的任务、撰写纪要中、更新面板中、交付给谁中等）。
@immutable
class TurnPhase {
  const TurnPhase({
    required this.code,
    this.label = '',
    this.actorId,
    this.fromMemberId,
    this.toMemberIds = const [],
    this.target,
    this.detail,
  });

  final String code;
  final String label;
  final String? actorId;
  final String? fromMemberId;
  final List<String> toMemberIds;
  final String? target;
  final String? detail;

  factory TurnPhase.fromJson(Json j) => TurnPhase(
        code: j['code'] as String? ?? 'running',
        label: j['label'] as String? ?? '',
        actorId: j['actorId'] as String?,
        fromMemberId: j['fromMemberId'] as String?,
        toMemberIds: _strings(j['toMemberIds']),
        target: j['target'] as String?,
        detail: j['detail'] as String?,
      );
}

/// 常见文件预览数据（对齐 AgentsHost `file_api.py` + `previews.py`）。
@immutable
class FilePreviewData {
  const FilePreviewData({
    required this.name,
    required this.kind,
    this.mime = 'application/octet-stream',
    this.size = 0,
    this.etag = '',
    this.text,
    this.encoding,
    this.language,
    this.offset = 0,
    this.startLine = 1,
    this.nextOffset,
    this.total,
    this.truncated = false,
    this.downloadOnly = false,
    this.page = 0,
    this.pages,
    this.width,
    this.height,
    this.format,
    this.sheet = 0,
    this.sheets = const [],
    this.rows = const [],
    this.blocks = const [],
    this.paragraphs = const [],
    this.entries = const [],
    this.links = const {},
  });

  final String name;
  final String kind;
  final String mime;
  final int size;
  final String etag;
  final String? text;
  final String? encoding;
  final String? language;
  final int offset;
  final int startLine;
  final int? nextOffset;
  final int? total;
  final bool truncated;
  final bool downloadOnly;
  final int page;
  final int? pages;
  final int? width;
  final int? height;
  final String? format;
  final int sheet;
  final List<String> sheets;
  final List<List<String>> rows;
  final List<Json> blocks;
  final List<String> paragraphs;
  final List<Json> entries;
  final Map<String, String> links;

  bool get canRenderRaster => kind == 'image' || kind == 'pdf';

  factory FilePreviewData.fromJson(Json j) {
    final rawRows = j['rows'];
    final parsedRows = <List<String>>[];
    if (rawRows is List) {
      for (final r in rawRows) {
        if (r is List) {
          parsedRows.add([for (final c in r) '${c ?? ''}']);
        } else if (r is Map && r['cells'] is List) {
          parsedRows.add([for (final c in (r['cells'] as List)) '${c ?? ''}']);
        }
      }
    }
    return FilePreviewData(
      name: j['name'] as String? ?? '',
      kind: j['kind'] as String? ?? 'binary',
      mime: j['mime'] as String? ?? 'application/octet-stream',
      size: (j['size'] as num?)?.toInt() ?? 0,
      etag: j['etag'] as String? ?? '',
      text: j['text'] as String?,
      encoding: j['encoding'] as String?,
      language: j['language'] as String?,
      offset: (j['offset'] as num?)?.toInt() ?? 0,
      startLine: (j['startLine'] as num?)?.toInt() ?? 1,
      nextOffset: (j['nextOffset'] as num?)?.toInt(),
      total: (j['total'] as num?)?.toInt(),
      truncated: j['truncated'] as bool? ?? false,
      downloadOnly: j['downloadOnly'] as bool? ?? false,
      page: (j['page'] as num?)?.toInt() ?? 0,
      pages: (j['pages'] as num?)?.toInt(),
      width: (j['width'] as num?)?.toInt(),
      height: (j['height'] as num?)?.toInt(),
      format: j['format'] as String?,
      sheet: (j['sheet'] as num?)?.toInt() ?? 0,
      sheets: _strings(j['sheets']),
      rows: parsedRows,
      blocks: _maps(j['blocks']),
      paragraphs: _strings(j['paragraphs']),
      entries: _maps(j['entries']),
      links: (j['links'] as Map?)?.map((k, v) => MapEntry(k.toString(), v.toString())) ?? const {},
    );
  }
}

/// 过程折叠卡上的计数摘要（0.6/0.7 宿主统一字段）。
@immutable
class ProcessActivityCounts {
  const ProcessActivityCounts({
    this.tools = 0,
    this.toolsFailed = 0,
    this.approvalsPending = 0,
    this.changes = 0,
    this.steps = 0,
    this.commands = 0,
    this.filesRead = 0,
    this.filesChanged = 0,
  });

  final int tools;
  final int toolsFailed;
  final int approvalsPending;
  final int changes;
  final int steps;
  final int commands;
  final int filesRead;
  final int filesChanged;

  factory ProcessActivityCounts.fromJson(Json j) => ProcessActivityCounts(
        tools: (j['tools'] as num?)?.toInt() ?? 0,
        toolsFailed: (j['toolsFailed'] as num?)?.toInt() ?? 0,
        approvalsPending: (j['approvalsPending'] as num?)?.toInt() ?? 0,
        changes: (j['changes'] as num?)?.toInt() ?? 0,
        steps: (j['steps'] as num?)?.toInt() ?? 0,
        commands: (j['commands'] as num?)?.toInt() ?? 0,
        filesRead: (j['filesRead'] as num?)?.toInt() ?? 0,
        filesChanged: (j['filesChanged'] as num?)?.toInt() ?? 0,
      );
}

/// 折叠卡/流程卡最近步骤摘要（最多 4 步，免去逐卡拉取全部步骤）。
@immutable
class ProcessRecentStep {
  const ProcessRecentStep({
    required this.stepId,
    required this.group,
    required this.kind,
    required this.title,
    required this.status,
    this.at,
    this.updatedAt,
    this.preview,
    this.toolKind,
    this.server,
    this.tool,
    this.detail,
  });

  final String stepId;
  final String group;
  final String kind;
  final String title;
  final StepStatus status;
  final DateTime? at;
  final DateTime? updatedAt;
  final String? preview;
  final String? toolKind;
  final String? server;
  final String? tool;
  final String? detail;

  factory ProcessRecentStep.fromJson(Json j) => ProcessRecentStep(
        stepId: (j['stepId'] ?? j['id']) as String? ?? '',
        group: j['group'] as String? ?? 'run',
        kind: j['kind'] as String? ?? 'other',
        title: j['title'] as String? ?? '',
        status: stepStatusOf(j['status']),
        at: j['at'] == null ? null : _time(j['at']),
        updatedAt: j['updatedAt'] == null ? null : _time(j['updatedAt']),
        preview: j['preview'] as String?,
        toolKind: j['toolKind'] as String?,
        server: j['server'] as String?,
        tool: j['tool'] as String?,
        detail: j['detail'] as String?,
      );
}

/// 折叠卡、流程卡与实时事件共用的回合摘要（0.6/0.7/0.8 宿主统一）。
@immutable
class ProcessSummary {
  const ProcessSummary({
    this.state = 'done',
    this.revision = 0,
    this.availability = 'recorded',
    this.startedAt,
    this.finishedAt,
    this.durationMs,
    this.counts = const ProcessActivityCounts(),
    this.current,
    this.latestNarration,
    this.recentSteps = const [],
    this.usage = const {},
    this.sourceAuthorId,
    this.targetMemberIds = const [],
    this.phase,
  });

  final String state;
  final int revision;
  final String availability;
  final DateTime? startedAt;
  final DateTime? finishedAt;
  final int? durationMs;
  final ProcessActivityCounts counts;
  final ProcessRecentStep? current;
  final String? latestNarration;
  final List<ProcessRecentStep> recentSteps;
  final Json usage;
  final String? sourceAuthorId;
  final List<String> targetMemberIds;
  final TurnPhase? phase;

  bool get live => state == 'preparing' || state == 'running' || state == 'streaming' || state == 'waiting';

  factory ProcessSummary.fromJson(Json j) {
    final nar = j['latestNarration'];
    final narText = nar is Map ? (nar['text'] as String?) : (nar is String ? nar : null);
    return ProcessSummary(
      state: j['state'] as String? ?? 'done',
      revision: (j['revision'] as num?)?.toInt() ?? 0,
      availability: j['availability'] as String? ?? 'recorded',
      startedAt: j['startedAt'] == null ? null : _time(j['startedAt']),
      finishedAt: j['finishedAt'] == null ? null : _time(j['finishedAt']),
      durationMs: (j['durationMs'] as num?)?.toInt(),
      counts: j['counts'] is Map
          ? ProcessActivityCounts.fromJson((j['counts'] as Map).cast<String, Object?>())
          : const ProcessActivityCounts(),
      current: j['current'] is Map
          ? ProcessRecentStep.fromJson((j['current'] as Map).cast<String, Object?>())
          : null,
      latestNarration: narText,
      recentSteps: _maps(j['recentSteps']).map(ProcessRecentStep.fromJson).toList(),
      usage: (j['usage'] as Map?)?.cast<String, Object?>() ?? const {},
      sourceAuthorId: j['sourceAuthorId'] as String?,
      targetMemberIds: _strings(j['targetMemberIds']),
      phase: j['phase'] is Map ? TurnPhase.fromJson((j['phase'] as Map).cast<String, Object?>()) : null,
    );
  }
}

/// 过程详情关联的原始上桌消息（0.7.0 `GET .../process` 返回 `sourceMessage`）。
@immutable
class SourceMessageBrief {
  const SourceMessageBrief({
    required this.id,
    this.authorId = '',
    this.body = '',
    this.createdAt,
    this.truncated = false,
  });

  final String id;
  final String authorId;
  final String body;
  final DateTime? createdAt;
  final bool truncated;

  factory SourceMessageBrief.fromJson(Json j) => SourceMessageBrief(
        id: j['id'] as String? ?? '',
        authorId: j['authorId'] as String? ?? '',
        body: j['body'] as String? ?? '',
        createdAt: j['createdAt'] == null ? null : _time(j['createdAt']),
        truncated: j['truncated'] as bool? ?? false,
      );
}

/// 0.7/0.8 去重后的回合文件证据（`GET .../process/files`）。
@immutable
class TurnFileEvidence {
  const TurnFileEvidence({
    required this.id,
    required this.path,
    this.oldPath,
    this.operations = const [],
    this.stepIds = const [],
    this.changed = false,
    this.proposed = false,
    this.basis = '',
    this.additions,
    this.deletions,
    this.statsComplete = true,
    this.patchVersion = 0,
    this.patchLength = 0,
    this.projectId,
    this.projectPath,
    this.exists,
  });

  final String id;
  final String path;
  final String? oldPath;
  final List<String> operations;
  final List<String> stepIds;
  final bool changed;
  final bool proposed;
  final String basis;
  final int? additions;
  final int? deletions;
  final bool statsComplete;
  final int patchVersion;
  final int patchLength;
  final String? projectId;
  final String? projectPath;
  final bool? exists;

  String get name => path.split(RegExp(r'[\\/]')).last;
  String get dir {
    final i = path.lastIndexOf(RegExp(r'[\\/]'));
    return i <= 0 ? '' : path.substring(0, i);
  }

  factory TurnFileEvidence.fromJson(Json j) => TurnFileEvidence(
        id: j['id'] as String? ?? '',
        path: j['path'] as String? ?? '',
        oldPath: j['oldPath'] as String?,
        operations: _strings(j['operations']),
        stepIds: _strings(j['stepIds']),
        changed: j['changed'] as bool? ?? false,
        proposed: j['proposed'] as bool? ?? false,
        basis: j['basis'] as String? ?? '',
        additions: (j['additions'] as num?)?.toInt(),
        deletions: (j['deletions'] as num?)?.toInt(),
        statsComplete: j['statsComplete'] as bool? ?? true,
        patchVersion: (j['patchVersion'] as num?)?.toInt() ?? 0,
        patchLength: (j['patchLength'] as num?)?.toInt() ?? 0,
        projectId: j['projectId'] as String?,
        projectPath: j['projectPath'] as String?,
        exists: j['exists'] as bool?,
      );
}

@immutable
class TurnFilesPage {
  const TurnFilesPage({
    this.items = const [],
    this.changedCount = 0,
    this.readCount = 0,
    this.proposedCount = 0,
    this.total = 0,
    this.offset = 0,
    this.nextOffset,
  });

  final List<TurnFileEvidence> items;
  final int changedCount;
  final int readCount;
  final int proposedCount;
  final int total;
  final int offset;
  final int? nextOffset;

  factory TurnFilesPage.fromJson(Json j) => TurnFilesPage(
        items: _maps(j['items']).map(TurnFileEvidence.fromJson).toList(),
        changedCount: (j['changedCount'] as num?)?.toInt() ?? 0,
        readCount: (j['readCount'] as num?)?.toInt() ?? 0,
        proposedCount: (j['proposedCount'] as num?)?.toInt() ?? 0,
        total: (j['total'] as num?)?.toInt() ?? 0,
        offset: (j['offset'] as num?)?.toInt() ?? 0,
        nextOffset: (j['nextOffset'] as num?)?.toInt(),
      );
}

@immutable
class TurnFilePatchPage {
  const TurnFilePatchPage({
    required this.file,
    this.text = '',
    this.offset = 0,
    this.endOffset = 0,
    this.total = 0,
    this.nextOffset,
  });

  final TurnFileEvidence file;
  final String text;
  final int offset;
  final int endOffset;
  final int total;
  final int? nextOffset;

  factory TurnFilePatchPage.fromJson(Json j) {
    final text = j['text'] as String? ?? '';
    final offset = (j['offset'] as num?)?.toInt() ?? 0;
    return TurnFilePatchPage(
      file: TurnFileEvidence.fromJson((j['file'] as Map? ?? const {}).cast<String, Object?>()),
      text: text,
      offset: offset,
      endOffset: (j['endOffset'] as num?)?.toInt() ?? (offset + text.length),
      total: (j['total'] as num?)?.toInt() ?? 0,
      nextOffset: (j['nextOffset'] as num?)?.toInt(),
    );
  }
}

/// 0.7.0 后端流程图边与节点（`GET rooms/{r}/rounds/{roundId}/flow`）。
@immutable
class RoundFlowEdge {
  const RoundFlowEdge({
    required this.id,
    required this.kind,
    required this.source,
    required this.target,
    this.handoff,
  });

  final String id;
  final String kind; // dispatch | handoff | reply | post | return
  final String source;
  final String target;
  final Json? handoff;

  factory RoundFlowEdge.fromJson(Json j) => RoundFlowEdge(
        id: j['id'] as String? ?? '',
        kind: j['kind'] as String? ?? 'reply',
        source: j['source'] as String? ?? '',
        target: j['target'] as String? ?? '',
        handoff: (j['handoff'] as Map?)?.cast<String, Object?>(),
      );
}

@immutable
class RoundFlowNode {
  const RoundFlowNode({
    required this.id,
    required this.kind,
    this.messageId,
    this.authorId,
    this.state,
    this.processRef,
  });

  final String id;
  final String kind;
  final String? messageId;
  final String? authorId;
  final String? state;
  final ProcessRef? processRef;

  factory RoundFlowNode.fromJson(Json j) => RoundFlowNode(
        id: j['id'] as String? ?? '',
        kind: j['kind'] as String? ?? 'message',
        messageId: j['messageId'] as String?,
        authorId: j['authorId'] as String?,
        state: j['state'] as String?,
        processRef: j['processRef'] is Map ? ProcessRef.fromJson((j['processRef'] as Map).cast<String, Object?>()) : null,
      );
}

@immutable
class RoundFlowGraph {
  const RoundFlowGraph({
    required this.roundId,
    this.nodes = const [],
    this.edges = const [],
    this.nextAfter,
    this.cursor = 0,
  });

  final String roundId;
  final List<RoundFlowNode> nodes;
  final List<RoundFlowEdge> edges;
  final String? nextAfter;
  final int cursor;

  factory RoundFlowGraph.fromJson(Json j) {
    final round = j['round'] is Map ? (j['round'] as Map).cast<String, Object?>() : const <String, Object?>{};
    return RoundFlowGraph(
      roundId: (round['id'] ?? j['roundId']) as String? ?? '',
      nodes: _maps(j['nodes']).map(RoundFlowNode.fromJson).toList(),
      edges: _maps(j['edges']).map(RoundFlowEdge.fromJson).toList(),
      nextAfter: j['nextAfter'] as String?,
      cursor: (j['cursor'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 消息上的过程引用。新成员回复都带有 turnKey，0.6/0.7 宿主直接附带折叠卡 summary。
@immutable
class ProcessRef {
  const ProcessRef({required this.turnKey, this.defaultCollapsed = true, this.summary});
  final String turnKey;
  final bool defaultCollapsed;
  final ProcessSummary? summary;

  factory ProcessRef.fromJson(Json j) => ProcessRef(
        turnKey: j['turnKey'] as String,
        defaultCollapsed: j['defaultCollapsed'] as bool? ?? true,
        summary: j['summary'] is Map ? ProcessSummary.fromJson((j['summary'] as Map).cast<String, Object?>()) : null,
      );
}

/// 过程分组。顺序与宿主一致：运行、计划、公开进度、工具调用、审批、文件变更、用量与结果。
abstract final class ProcessGroups {
  static const order = ['run', 'plan', 'progress', 'tools', 'approvals', 'changes', 'usage'];
  static const titles = {
    'run': '运行',
    'plan': '计划',
    'progress': '公开进度',
    'tools': '工具调用',
    'approvals': '审批',
    'changes': '文件变更',
    'usage': '用量与结果',
  };
  static String title(String id) => titles[id] ?? id;
}

enum StepStatus { pending, running, waiting, done, failed, cancelled, uncertain, rejected, expired }

extension StepStatusInfo on StepStatus {
  bool get isLive => this == StepStatus.pending || this == StepStatus.running || this == StepStatus.waiting;
  bool get isBad => this == StepStatus.failed || this == StepStatus.rejected || this == StepStatus.expired;
  String get label => switch (this) {
        StepStatus.pending => '待开始',
        StepStatus.running => '进行中',
        StepStatus.waiting => '等待中',
        StepStatus.done => '完成',
        StepStatus.failed => '失败',
        StepStatus.cancelled => '已取消',
        StepStatus.uncertain => '待核对',
        StepStatus.rejected => '已拒绝',
        StepStatus.expired => '已过期',
      };
}

StepStatus stepStatusOf(Object? v) => StepStatus.values.asNameMap()[v] ?? StepStatus.uncertain;

/// 一次成员回合的概要（折叠卡）。
@immutable
class ProcessRun {
  const ProcessRun({
    required this.turnKey,
    required this.roomId,
    this.memberId,
    this.origin,
    this.sourceId,
    this.state = 'done',
    this.vendor,
    this.model,
    this.workspace,
    this.startedAt,
    this.finishedAt,
    this.durationMs,
    this.attempt,
    this.revision = 0,
    this.limited = false,
    this.availability = 'recorded',
    this.agentSettings,
  });

  final String turnKey;
  final String roomId;
  final String? memberId;
  final String? origin;
  final String? sourceId;

  /// preparing / running / done / failed / cancelled / uncertain（旧记录沿用消息状态）。
  final String state;
  final String? vendor;
  final String? model;
  final Json? workspace;
  final DateTime? startedAt;
  final DateTime? finishedAt;
  final int? durationMs;
  final int? attempt;
  final int revision;

  /// 步骤或字符数超过宿主上限。
  final bool limited;

  /// recorded：完整记录；legacy：旧回合只有工具事实；none：没有过程（用户公告等）。
  final String availability;
  final Json? agentSettings;

  bool get live => state == 'preparing' || state == 'running' || state == 'streaming' || state == 'waiting';
  bool get failed => state == 'failed' || state == 'uncertain';
  String? get cwd => (workspace?['displayCwd'] ?? workspace?['configuredCwd']) as String?;

  factory ProcessRun.fromJson(Json j) => ProcessRun(
        turnKey: j['turnKey'] as String,
        roomId: j['roomId'] as String? ?? '',
        memberId: j['memberId'] as String?,
        origin: j['origin'] as String?,
        sourceId: j['sourceId'] as String?,
        state: j['state'] as String? ?? 'done',
        vendor: j['vendor'] as String?,
        model: j['model'] as String?,
        workspace: (j['workspace'] as Map?)?.cast<String, Object?>(),
        startedAt: j['startedAt'] == null ? null : _time(j['startedAt']),
        finishedAt: j['finishedAt'] == null ? null : _time(j['finishedAt']),
        durationMs: (j['durationMs'] as num?)?.toInt(),
        attempt: (j['attempt'] as num?)?.toInt(),
        revision: (j['revision'] as num?)?.toInt() ?? 0,
        limited: j['limited'] as bool? ?? false,
        availability: j['availability'] as String? ?? 'recorded',
        agentSettings: (j['agentSettings'] as Map?)?.cast<String, Object?>(),
      );
}

@immutable
class ProcessGroup {
  const ProcessGroup({required this.id, required this.title, required this.count, this.states = const {}, this.collapsed = true});
  final String id;
  final String title;
  final int count;
  final Map<String, int> states;
  final bool collapsed;

  int countOf(bool Function(StepStatus s) test) =>
      states.entries.where((e) => test(stepStatusOf(e.key))).fold(0, (a, e) => a + e.value);

  ProcessGroup copyWith({bool? collapsed}) =>
      ProcessGroup(id: id, title: title, count: count, states: states, collapsed: collapsed ?? this.collapsed);

  factory ProcessGroup.fromJson(Json j) => ProcessGroup(
        id: j['id'] as String,
        title: j['title'] as String? ?? ProcessGroups.title(j['id'] as String),
        count: (j['count'] as num?)?.toInt() ?? 0,
        states: (j['states'] as Map?)?.map((k, v) => MapEntry(k.toString(), (v as num).toInt())) ?? const {},
        collapsed: j['collapsed'] as bool? ?? true,
      );
}

/// 本设备的折叠偏好：true 表示折叠。
@immutable
class ProcessView {
  const ProcessView({this.collapsed = true, this.groups = const {}, this.steps = const {}});
  final bool collapsed;
  final Map<String, bool> groups;
  final Map<String, bool> steps;

  ProcessView merge(Json patch) => ProcessView(
        collapsed: patch['collapsed'] as bool? ?? collapsed,
        groups: {...groups, ...?(patch['groups'] as Map?)?.cast<String, bool>()},
        steps: {...steps, ...?(patch['steps'] as Map?)?.cast<String, bool>()},
      );

  factory ProcessView.fromJson(Json j) => ProcessView(
        collapsed: j['collapsed'] as bool? ?? true,
        groups: (j['groups'] as Map?)?.map((k, v) => MapEntry(k.toString(), v == true)) ?? const {},
        steps: (j['steps'] as Map?)?.map((k, v) => MapEntry(k.toString(), v == true)) ?? const {},
      );
}

@immutable
class ProcessPanel {
  const ProcessPanel({
    required this.run,
    this.groups = const [],
    this.view = const ProcessView(),
    this.summary,
    this.sourceMessageIds = const [],
    this.sourceMessage,
  });
  final ProcessRun run;
  final List<ProcessGroup> groups;
  final ProcessView view;
  final ProcessSummary? summary;
  final List<String> sourceMessageIds;
  final SourceMessageBrief? sourceMessage;

  int get stepCount => groups.fold(0, (a, g) => a + g.count);
  ProcessGroup? group(String id) => groups.where((g) => g.id == id).firstOrNull;

  ProcessPanel withView(ProcessView v) => ProcessPanel(
        run: run,
        view: v,
        summary: summary,
        sourceMessageIds: sourceMessageIds,
        sourceMessage: sourceMessage,
        groups: [for (final g in groups) g.copyWith(collapsed: v.groups[g.id] ?? true)],
      );

  factory ProcessPanel.fromJson(Json j) => ProcessPanel(
        run: ProcessRun.fromJson(j),
        groups: _maps(j['groups']).map(ProcessGroup.fromJson).toList(),
        view: j['view'] is Map ? ProcessView.fromJson((j['view'] as Map).cast<String, Object?>()) : const ProcessView(),
        summary: j['summary'] is Map ? ProcessSummary.fromJson((j['summary'] as Map).cast<String, Object?>()) : null,
        sourceMessageIds: _strings(j['sourceMessageIds']),
        sourceMessage: j['sourceMessage'] is Map
            ? SourceMessageBrief.fromJson((j['sourceMessage'] as Map).cast<String, Object?>())
            : null,
      );
}

/// 一个公开的过程步骤。详情（输出、计划、进度稿）按需分页读取。
@immutable
class ProcessStep {
  const ProcessStep({
    required this.id,
    required this.group,
    required this.kind,
    required this.title,
    required this.status,
    this.parentId,
    this.startedAt,
    this.finishedAt,
    this.updatedAt,
    this.durationMs,
    this.attributes = const {},
    this.hasDetail = false,
    this.hasText = false,
    this.detailAvailability = 'none',
    this.detailLength = 0,
    this.textGeneration,
    this.truncated = false,
    this.defaultCollapsed = true,
    this.preview,
  });

  final String id;
  final String group;

  /// setup / execution / plan / summary / narration / activity / toolProgress / tool / approval / policy /
  /// diff / proposal / tokens / context / response / modelChange / compaction / error。
  final String kind;
  final String title;
  final StepStatus status;
  final String? parentId;
  final DateTime? startedAt;
  final DateTime? finishedAt;
  final DateTime? updatedAt;
  final int? durationMs;
  final Json attributes;
  final bool hasDetail;
  final bool hasText;

  /// text / metadataOnly / none。
  final String detailAvailability;
  final int detailLength;
  final int? textGeneration;
  final bool truncated;
  final bool defaultCollapsed;

  /// 宿主若在列表里附带文本摘要（见 docs/BACKEND_REQUESTS.md），优先用它，免去逐条读取详情。
  final String? preview;

  String? attr(String key) {
    final v = attributes[key];
    return v == null ? null : '$v';
  }

  factory ProcessStep.fromJson(Json j) => ProcessStep(
        id: j['id'] as String,
        group: j['group'] as String? ?? 'run',
        kind: j['kind'] as String? ?? 'other',
        title: j['title'] as String? ?? '',
        status: stepStatusOf(j['status']),
        parentId: j['parentId'] as String?,
        startedAt: j['startedAt'] == null ? null : _time(j['startedAt']),
        finishedAt: j['finishedAt'] == null ? null : _time(j['finishedAt']),
        updatedAt: j['updatedAt'] == null ? null : _time(j['updatedAt']),
        durationMs: (j['durationMs'] as num?)?.toInt(),
        attributes: (j['attributes'] as Map?)?.cast<String, Object?>() ?? const {},
        hasDetail: j['hasDetail'] as bool? ?? false,
        hasText: j['hasText'] as bool? ?? false,
        detailAvailability: j['detailAvailability'] as String? ?? 'none',
        detailLength: (j['detailLength'] as num?)?.toInt() ?? 0,
        textGeneration: (j['textGeneration'] as num?)?.toInt(),
        truncated: j['truncated'] as bool? ?? false,
        defaultCollapsed: j['defaultCollapsed'] as bool? ?? true,
        preview: j['preview'] as String?,
      );
}

@immutable
class ProcessStepPage {
  const ProcessStepPage({this.items = const [], this.total = 0, this.offset = 0, this.nextOffset});
  final List<ProcessStep> items;
  final int total;
  final int offset;
  final int? nextOffset;

  factory ProcessStepPage.fromJson(Json j) => ProcessStepPage(
        items: _maps(j['items']).map(ProcessStep.fromJson).toList(),
        total: (j['total'] as num?)?.toInt() ?? 0,
        offset: (j['offset'] as num?)?.toInt() ?? 0,
        nextOffset: (j['nextOffset'] as num?)?.toInt(),
      );
}

@immutable
class ProcessDetail {
  const ProcessDetail({
    required this.step,
    this.text = '',
    this.offset = 0,
    this.endOffset,
    this.total = 0,
    this.nextOffset,
    this.textGeneration = 0,
  });
  final ProcessStep step;
  final String text;
  final int offset;

  /// 0.7.0 宿主返回的 Unicode 码点结束游标（等待流式增长续读时传给 offset，避免 Dart UTF-16 length 偏差）。
  final int? endOffset;
  final int total;
  final int? nextOffset;

  /// 0.7.0 正文代数：续读时传给 generation，厂商改写前缀时宿主返回 409 step_text_changed。
  final int textGeneration;

  int get resumeOffset => nextOffset ?? endOffset ?? (offset + text.runes.length);

  factory ProcessDetail.fromJson(Json j) {
    final text = j['text'] as String? ?? '';
    final offset = (j['offset'] as num?)?.toInt() ?? 0;
    return ProcessDetail(
      step: ProcessStep.fromJson((j['step'] as Map).cast<String, Object?>()),
      text: text,
      offset: offset,
      endOffset: (j['endOffset'] as num?)?.toInt(),
      total: (j['total'] as num?)?.toInt() ?? 0,
      nextOffset: (j['nextOffset'] as num?)?.toInt(),
      textGeneration: (j['textGeneration'] as num?)?.toInt() ?? 0,
    );
  }
}

// ---------------------------------------------------------------------------
// 成员档案、圆桌名单与工作目录（AgentsHost 0.5.0）
// ---------------------------------------------------------------------------

/// 主机上的成员档案：可复用的名称、运行时、默认模型、职责与每轮指令。
/// 同一档案可以加入多张圆桌，每张桌各有独立的原生会话与工作目录。
@immutable
class MemberProfile {
  const MemberProfile({
    required this.id,
    required this.name,
    required this.vendor,
    this.vendorId,
    required this.model,
    this.description = '',
    this.aliases = const [],
    this.instructions,
    this.color,
    this.builtin = false,
    this.archived = false,
    this.revision = 1,
    this.etag = '',
  });

  final String id;
  final String name;
  final Vendor vendor;
  final String? vendorId;

  bool get isCustomAcp => vendorId != null && vendorId!.startsWith('acp:');
  bool get isKnownVendor =>
      vendorId == null || vendorId == 'openai' || vendorId == 'google' || vendorId == 'deepseek' || vendorId == 'manual';
  String get vendorLabel => !isKnownVendor ? vendorId! : vendor.label;
  String get shortVendorLabel => !isKnownVendor
      ? (isCustomAcp ? 'ACP · ${vendorId!.substring(4)}' : vendorId!)
      : switch (vendor) { Vendor.openai => 'Codex', Vendor.google => 'Agy', Vendor.deepseek => 'DeepSeek', Vendor.manual => '人工席位' };

  /// 默认模型：新会话使用；已有会话保持其绑定模型。
  final String model;
  final String description;
  final List<String> aliases;

  /// 每轮指令；列表接口不返回，读取单个档案时才有（为 null 表示未读取）。
  final String? instructions;
  final String? color;
  final bool builtin;
  final bool archived;
  final int revision;

  /// 修改与归档时原样放进 If-Match。
  final String etag;

  factory MemberProfile.fromJson(Json j) => MemberProfile(
        id: j['id'] as String,
        name: j['name'] as String? ?? j['id'] as String,
        vendor: _enum(Vendor.values, j['vendor'], Vendor.openai),
        vendorId: j['vendor'] as String?,
        model: (j['defaultModel'] ?? j['model']) as String? ?? '',
        description: j['description'] as String? ?? '',
        aliases: _strings(j['aliases']),
        instructions: j['instructions'] as String?,
        color: j['color'] as String?,
        builtin: j['builtin'] as bool? ?? false,
        archived: j['archived'] as bool? ?? false,
        revision: (j['revision'] as num?)?.toInt() ?? 1,
        etag: (j['profileEtag'] ?? j['etag']) as String? ?? '',
      );

  MemberProfile copyWith({
    String? name,
    String? model,
    String? description,
    List<String>? aliases,
    Object? instructions = _keep,
    Object? color = _keep,
    bool? archived,
    int? revision,
    String? etag,
  }) =>
      MemberProfile(
        id: id,
        name: name ?? this.name,
        vendor: vendor,
        vendorId: vendorId,
        model: model ?? this.model,
        description: description ?? this.description,
        aliases: aliases ?? this.aliases,
        instructions: identical(instructions, _keep) ? this.instructions : instructions as String?,
        color: identical(color, _keep) ? this.color : color as String?,
        builtin: builtin,
        archived: archived ?? this.archived,
        revision: revision ?? this.revision,
        etag: etag ?? this.etag,
      );
}

/// 新建或修改档案的表单内容。
@immutable
class ProfileDraft {
  const ProfileDraft({
    this.id,
    required this.name,
    required this.vendor,
    this.vendorId,
    required this.model,
    this.description = '',
    this.aliases = const [],
    this.instructions = '',
    this.color,
  });

  /// 可选的稳定 ID（小写字母开头）；为空时由宿主生成。
  final String? id;
  final String name;
  final Vendor vendor;

  /// 支持自定义 ACP 运行时（如 `acp:my-agent`）；为空时回落 `vendor.name`。
  final String? vendorId;
  final String model;
  final String description;
  final List<String> aliases;
  final String instructions;
  final String? color;

  Json toCreateJson() => {
        if (id != null && id!.isNotEmpty) 'id': id,
        'name': name.trim(),
        'vendor': (vendorId != null && vendorId!.isNotEmpty) ? vendorId : vendor.name,
        'model': model.trim(),
        'description': description.trim(),
        if (aliases.isNotEmpty) 'aliases': aliases,
        'instructions': instructions.trim(),
        'color': color,
      };

  /// 相对已有档案的变更（只发送改动过的字段）。
  Json patchFrom(MemberProfile p) => {
        if (name.trim() != p.name) 'name': name.trim(),
        if (model.trim() != p.model) 'model': model.trim(),
        if (description.trim() != p.description) 'description': description.trim(),
        if (!listEquals(aliases, p.aliases)) 'aliases': aliases,
        if (p.instructions != null && instructions.trim() != p.instructions) 'instructions': instructions.trim(),
        if (color != p.color) 'color': color,
      };
}

/// 工作目录显示值的来源。
enum WorkspaceSource { native, lastNative, process, configuration }

extension WorkspaceSourceLabel on WorkspaceSource {
  String get label => switch (this) {
        WorkspaceSource.native => '实例报告',
        WorkspaceSource.lastNative => '上次实例报告',
        WorkspaceSource.process => '进程启动目录',
        WorkspaceSource.configuration => '按配置',
      };
}

/// 成员在某张圆桌的工作目录：配置值、受管进程目录和厂商按会话 ID 报告的原生目录。
@immutable
class MemberWorkspace {
  const MemberWorkspace({
    required this.roomId,
    required this.memberId,
    this.roomName,
    this.memberName,
    this.roomProjectId = '',
    this.projectId,
    this.projectName,
    this.projectRoot,
    this.relativePath = '',
    this.configuredCwd = '',
    this.displayCwd,
    this.displaySource = WorkspaceSource.configuration,
    this.processCwd,
    this.lastLaunchCwd,
    this.nativeCwd,
    this.matchesConfigured,
    this.available = true,
    this.nativeSessionId,
    this.checkedAt,
    this.evidence = 'configured',
    this.sourceMode = 'roomProject',
    this.writable = false,
    this.isolation = 'shared',
    this.worktreeRoot,
    this.baseCommit,
    this.revision = 1,
    this.etag = '',
  });

  final String roomId;
  final String memberId;
  final String? roomName;
  final String? memberName;
  final String roomProjectId;
  final String? projectId;
  final String? projectName;
  final String? projectRoot;

  /// 项目内子目录，空串表示项目根目录。
  final String relativePath;

  /// 下次启动使用的绝对路径。
  final String configuredCwd;
  final String? displayCwd;
  final WorkspaceSource displaySource;
  final String? processCwd;
  final String? lastLaunchCwd;
  final String? nativeCwd;

  /// 原生目录与配置是否一致；缺少原生证据时为 null。
  final bool? matchesConfigured;
  final bool available;
  final String? nativeSessionId;
  final DateTime? checkedAt;

  /// configured / launchArguments / nativeMetadata / notReported。
  final String evidence;

  /// roomProject / assigned / scribePrivate / projectReadOnly。
  final String sourceMode;

  /// 当前席位是否可写。
  final bool writable;

  /// 0.8 Worktree 隔离模式：`shared` 或 `worktree`。
  final String isolation;
  final String? worktreeRoot;
  final String? baseCommit;
  final int revision;
  final String etag;

  bool get isWorktree => isolation == 'worktree' || (worktreeRoot != null && worktreeRoot!.isNotEmpty);

  String get shownCwd => (displayCwd == null || displayCwd!.isEmpty) ? configuredCwd : displayCwd!;
  bool get readOnly => sourceMode == 'projectReadOnly' || sourceMode == 'scribePrivate';
  bool get assigned => sourceMode == 'assigned';
  bool get atProjectRoot => relativePath.isEmpty;

  /// 换目录前需要显式开启新会话。
  bool get bound => nativeSessionId != null && nativeSessionId!.isNotEmpty;

  /// 项目内位置的简短描述，例如“file-sync / server”。
  String get locationLabel {
    final project = projectName ?? projectId ?? '';
    return relativePath.isEmpty ? project : '$project / $relativePath';
  }

  factory MemberWorkspace.fromJson(Json j) => MemberWorkspace(
        roomId: j['roomId'] as String? ?? '',
        memberId: j['memberId'] as String? ?? '',
        roomName: j['roomName'] as String?,
        memberName: j['memberName'] as String?,
        roomProjectId: j['roomProjectId'] as String? ?? '',
        projectId: j['projectId'] as String?,
        projectName: j['projectName'] as String?,
        projectRoot: j['projectRoot'] as String?,
        relativePath: j['relativePath'] as String? ?? '',
        configuredCwd: j['configuredCwd'] as String? ?? '',
        displayCwd: j['displayCwd'] as String?,
        displaySource: _enum(WorkspaceSource.values, j['displaySource'], WorkspaceSource.configuration),
        processCwd: j['processCwd'] as String?,
        lastLaunchCwd: j['lastLaunchCwd'] as String?,
        nativeCwd: j['nativeCwd'] as String?,
        matchesConfigured: j['matchesConfigured'] as bool?,
        available: j['available'] as bool? ?? true,
        nativeSessionId: j['nativeSessionId'] as String?,
        checkedAt: j['checkedAt'] == null ? null : _time(j['checkedAt']),
        evidence: j['evidence'] as String? ?? 'configured',
        sourceMode: j['sourceMode'] as String? ?? 'roomProject',
        writable: j['writable'] as bool? ?? false,
        isolation: j['isolation'] as String? ?? 'shared',
        worktreeRoot: j['worktreeRoot'] as String?,
        baseCommit: j['baseCommit'] as String?,
        revision: (j['revision'] as num?)?.toInt() ?? 1,
        etag: j['etag'] as String? ?? '',
      );
}

/// 指定工作目录：已登记项目 + 子目录，或单独一个绝对路径（由宿主匹配到项目）。
@immutable
class WorkspaceTarget {
  const WorkspaceTarget({this.projectId, this.relativePath, this.cwd});
  final String? projectId;
  final String? relativePath;
  final String? cwd;

  Json toJson() => cwd != null
      ? {'cwd': cwd}
      : {
          'projectId': ?projectId,
          'relativePath': relativePath ?? '',
        };
}

/// 因切换工作目录而保留的旧原生会话（可追溯，不再续接）。
@immutable
class PastSession {
  const PastSession({required this.sessionId, required this.model, this.workspace, this.endedAt});
  final String sessionId;
  final String model;
  final MemberWorkspace? workspace;
  final DateTime? endedAt;

  factory PastSession.fromJson(Json j) => PastSession(
        sessionId: j['sessionId'] as String? ?? '',
        model: j['model'] as String? ?? '',
        workspace: j['workspace'] is Map ? MemberWorkspace.fromJson((j['workspace'] as Map).cast<String, Object?>()) : null,
        endedAt: j['endedAt'] == null ? null : _time(j['endedAt']),
      );
}

/// 运行时模型目录中的单项元数据（兼容 0.8+ modelDetails）。
@immutable
class ModelDetail {
  const ModelDetail({required this.id, required this.name, this.description});
  final String id;
  final String name;
  final String? description;

  factory ModelDetail.fromJson(Json j) => ModelDetail(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? j['id'] as String? ?? '',
        description: j['description'] as String?,
      );
}

/// 运行时模型目录。source=configuredProfiles 表示只有已配置的型号，刷新后为 nativeCatalog。
@immutable
class ModelCatalog {
  const ModelCatalog({
    required this.vendor,
    this.models = const [],
    this.modelDetails = const [],
    this.source = 'configuredProfiles',
    this.checkedAt,
  });
  final Vendor vendor;
  final List<String> models;
  final List<ModelDetail> modelDetails;
  final String source;
  final DateTime? checkedAt;
  bool get native => source == 'nativeCatalog';

  /// 查找模型的人类可读展示名（若与 id 不同则返回，否则 null）。
  String? displayNameOf(String id) {
    final hit = modelDetails.where((d) => d.id == id).firstOrNull;
    if (hit == null || hit.name.trim().isEmpty || hit.name == id) return null;
    return hit.name;
  }

  factory ModelCatalog.fromJson(Json j) => ModelCatalog(
        vendor: _enum(Vendor.values, j['vendor'], Vendor.openai),
        models: _strings(j['models']),
        modelDetails: _maps(j['modelDetails']).map(ModelDetail.fromJson).toList(),
        source: j['source'] as String? ?? 'configuredProfiles',
        checkedAt: j['checkedAt'] == null ? null : _time(j['checkedAt']),
      );
}

/// 项目内的一个目录项（目录选择器、文件浏览、路径补全共用）。
@immutable
class DirEntry {
  const DirEntry({
    required this.path,
    required this.name,
    this.isDirectory = true,
    this.size,
    this.modifiedAt,
    this.previewKind,
  });
  final String path;
  final String name;
  final bool isDirectory;

  /// 文件字节数；目录为 null。
  final int? size;
  final DateTime? modifiedAt;

  /// 主机按扩展名与内容给出的预览类别（code / markdown / image / pdf / directory …）。
  final String? previewKind;

  /// 父目录的项目相对路径（根目录下为空串）。
  String get parent {
    final i = path.lastIndexOf('/');
    return i < 0 ? '' : path.substring(0, i);
  }

  factory DirEntry.fromJson(Json j) => DirEntry(
        path: j['path'] as String? ?? '',
        name: j['name'] as String? ?? '',
        isDirectory: j['type'] == 'directory',
        size: (j['size'] as num?)?.toInt(),
        modifiedAt: j['modifiedAt'] is String ? DateTime.tryParse(j['modifiedAt'] as String)?.toLocal() : null,
        previewKind: j['previewKind'] as String?,
      );
}

@immutable
class DirListing {
  const DirListing({required this.path, this.items = const [], this.nextOffset, this.total});
  final String path;
  final List<DirEntry> items;
  final int? nextOffset;
  final int? total;

  factory DirListing.fromJson(Json j) => DirListing(
        path: j['path'] as String? ?? '',
        items: _maps(j['items']).map(DirEntry.fromJson).toList(),
        nextOffset: (j['nextOffset'] as num?)?.toInt(),
        total: (j['total'] as num?)?.toInt(),
      );
}

/// 项目文件搜索结果（GET /projects/{id}/files/search）。[recent] 为 true 时是“最近修改的文件”。
@immutable
class FileSearchResult {
  const FileSearchResult({
    required this.query,
    this.path = '',
    this.recent = false,
    this.items = const [],
    this.total = 0,
    this.truncated = false,
  });
  final String query;
  final String path;
  final bool recent;
  final List<DirEntry> items;
  final int total;

  /// 项目太大，扫描在上限处停下，结果可能不全。
  final bool truncated;

  factory FileSearchResult.fromJson(Json j) => FileSearchResult(
        query: j['query'] as String? ?? '',
        path: j['path'] as String? ?? '',
        recent: j['mode'] == 'recent',
        items: _maps(j['items']).map(DirEntry.fromJson).toList(),
        total: (j['total'] as num?)?.toInt() ?? 0,
        truncated: j['truncated'] == true,
      );
}

/// 主机上的一个文件夹（GET /api/v1/host/directories，能力位 host.directories）。
@immutable
class HostDirEntry {
  const HostDirEntry({required this.name, required this.path, this.git = false, this.projectId});
  final String name;
  final String path;

  /// 这个文件夹本身是 Git 仓库，可以直接打开为项目。
  final bool git;

  /// 已经登记为项目时的项目 ID。
  final String? projectId;

  factory HostDirEntry.fromJson(Json j) => HostDirEntry(
        name: j['name'] as String? ?? '',
        path: j['path'] as String? ?? '',
        git: j['git'] == true,
        projectId: j['projectId'] as String?,
      );
}

/// 主机上的常用位置（主目录、桌面、文档、下载、默认项目目录、已打开的项目、磁盘）。
@immutable
class HostDirShortcut {
  const HostDirShortcut({required this.label, required this.path, required this.kind});
  final String label;
  final String path;

  /// home | folder | projectsHome | project | drive
  final String kind;

  factory HostDirShortcut.fromJson(Json j) => HostDirShortcut(
        label: j['label'] as String? ?? '',
        path: j['path'] as String? ?? '',
        kind: j['kind'] as String? ?? 'folder',
      );
}

/// 主机上一层文件夹的列表。[path] 为空表示“常用位置与磁盘”（看 [shortcuts]）。
@immutable
class HostDirListing {
  const HostDirListing({
    required this.path,
    this.parent,
    this.separator = '\\',
    this.git = false,
    this.projectId,
    this.items = const [],
    this.truncated = false,
    this.shortcuts = const [],
  });
  final String path;

  /// 上一级；空串表示回到常用位置与磁盘，null 表示已在最上层。
  final String? parent;
  final String separator;
  final bool git;
  final String? projectId;
  final List<HostDirEntry> items;
  final bool truncated;
  final List<HostDirShortcut> shortcuts;

  bool get isRoots => path.isEmpty;

  factory HostDirListing.fromJson(Json j) => HostDirListing(
        path: j['path'] as String? ?? '',
        parent: j['parent'] as String?,
        separator: j['separator'] as String? ?? '\\',
        git: j['git'] == true,
        projectId: j['projectId'] as String?,
        items: _maps(j['items']).map(HostDirEntry.fromJson).toList(),
        truncated: j['truncated'] == true,
        shortcuts: _maps(j['shortcuts']).map(HostDirShortcut.fromJson).toList(),
      );
}

// ---------------------------------------------------------------------------
// 成员运行设置（模型、思考强度、权限、审批策略 / Agy 模式）
// ---------------------------------------------------------------------------

/// 权限档位可读标签（成员单页 5 档人话抽象）。
String permissionPresetLabel(String preset) => switch (preset) {
      'readOnly' => '只读',
      'askFirst' => '可改项目，先问我',
      'autoRules' => '可改项目，常用命令自动放行',
      'handsOff' => '放手做',
      'fullAccess' => '完全访问',
      _ => preset,
    };

/// 席位模型来源与验证状态（Host 0.9 `members.agentPage`）。
@immutable
class SeatModelInfo {
  const SeatModelInfo({
    required this.value,
    this.source = 'profile',
    this.profileDefault = '',
    this.verified = false,
  });

  final String value;

  /// `profile`（跟随角色默认）或 `seat`（本桌单独指定）。
  final String source;
  final String profileDefault;
  final bool verified;

  bool get isFollowingDefault => source == 'profile';

  factory SeatModelInfo.fromJson(Json j) => SeatModelInfo(
        value: j['value'] as String? ?? '',
        source: j['source'] as String? ?? 'profile',
        profileDefault: j['profileDefault'] as String? ?? '',
        verified: j['verified'] as bool? ?? false,
      );
}

/// 生效权限上的额外限制条（如宿主守卫、计划先审、指挥运行只读、书记员只读）。
@immutable
class PermissionRestriction {
  const PermissionRestriction({required this.source, required this.text});
  final String source; // hostGuard | planGate | orchestratorTask | scribe
  final String text;

  String get sourceLabel => switch (source) {
        'orchestratorTask' => '指挥运行限制',
        'planGate' => '计划先审',
        'scribe' => '书记员只读',
        'hostGuard' => '宿主守卫',
        _ => source,
      };

  factory PermissionRestriction.fromJson(Json j) => PermissionRestriction(
        source: j['source'] as String? ?? '',
        text: j['text'] as String? ?? '',
      );
}

/// 宿主汇总的席位权限档位、人话摘要与限制来源（Host 0.9 `members.agentPage`）。
@immutable
class PermissionInfo {
  const PermissionInfo({
    required this.preset,
    this.summary = const [],
    this.effective = const {},
    this.restrictions = const [],
  });

  final String preset;
  final List<String> summary;
  final Json effective;
  final List<PermissionRestriction> restrictions;

  factory PermissionInfo.fromJson(Json j) => PermissionInfo(
        preset: j['preset'] as String? ?? 'autoRules',
        summary: _strings(j['summary']),
        effective: (j['effective'] as Map?)?.cast<String, Object?>() ?? const {},
        restrictions: _maps(j['restrictions']).map(PermissionRestriction.fromJson).toList(),
      );
}

/// 成员单页展示的权限档位选项（来自 `/options` 的 `permissionPresets`）。
@immutable
class PermissionPresetOption {
  const PermissionPresetOption({
    required this.id,
    required this.label,
    required this.description,
    this.available = true,
    this.reason,
  });

  final String id;
  final String label;
  final String description;
  final bool available;
  final String? reason;

  factory PermissionPresetOption.fromJson(Json j) => PermissionPresetOption(
        id: j['id'] as String? ?? '',
        label: j['label'] as String? ?? '',
        description: j['description'] as String? ?? '',
        available: j['available'] as bool? ?? true,
        reason: j['reason'] as String?,
      );

  /// 兼容未实现 `members.agentPage` 的旧宿主时，由旧能力位推算的 5 档权限列表。
  static List<PermissionPresetOption> fallbackFor(AgentOptions opt) {
    final supportsHandsOff = opt.vendor == Vendor.openai
        ? opt.approvalPolicies.isEmpty || opt.approvalPolicies.contains('never')
        : opt.vendor == Vendor.deepseek || opt.supportsTurbo;
    final supportsFull = opt.accessModes.contains('danger-full-access');
    return [
      const PermissionPresetOption(
        id: 'readOnly',
        label: '只读',
        description: '只能读代码和分析，不能修改文件或执行写命令。',
      ),
      const PermissionPresetOption(
        id: 'askFirst',
        label: '可改项目，先问我',
        description: '可修改本桌工作目录，触发宿主审批的操作都会先询问你。',
      ),
      const PermissionPresetOption(
        id: 'autoRules',
        label: '可改项目，常用命令自动放行',
        description: '可修改本桌工作目录，已登记的自动放行规则直接通过，其余询问你。',
      ),
      PermissionPresetOption(
        id: 'handsOff',
        label: '放手做',
        description: opt.vendor == Vendor.google
            ? '在本桌目录内自动执行（开启 Agy Turbo），不再逐项询问。'
            : '在本桌目录内执行，不触发交互式审批弹窗。',
        available: supportsHandsOff,
        reason: supportsHandsOff ? null : '此运行时或模型不支持免询问模式',
      ),
      PermissionPresetOption(
        id: 'fullAccess',
        label: '完全访问',
        description: '不限工作目录，执行命令、改文件都不再逐项询问；风险较高，保存前需二次确认。',
        available: supportsFull,
        reason: supportsFull ? null : '此运行时不支持完全访问范围',
      ),
    ];
  }
}

/// 成员在某张圆桌的运行设置：requested 是你要求的值；effective 是宿主结合权限后实际生效的值；
/// applied 是正在运行的实例回读到的值；modelInfo/permission 是 Host 0.9 成员单页聚合视图。
@immutable
class AgentSettings {
  const AgentSettings({
    required this.roomId,
    required this.memberId,
    required this.vendor,
    this.vendorId,
    this.revision = 1,
    this.etag = '',
    this.requested = const {},
    this.effective = const {},
    this.applied,
    this.lastApplied,
    this.modelInfo,
    this.permission,
    this.writeLockHeld = false,
    this.restrictedByWriteLock = false,
  });

  final String roomId;
  final String memberId;
  final Vendor vendor;
  final String? vendorId;
  bool get isCustomAcp => vendorId != null && vendorId!.startsWith('acp:');
  bool get isKnownVendor =>
      vendorId == null || vendorId == 'openai' || vendorId == 'google' || vendorId == 'deepseek' || vendorId == 'manual';
  final int revision;
  final String etag;
  final Json requested;
  final Json effective;
  final Json? applied;
  final Json? lastApplied;
  final SeatModelInfo? modelInfo;
  final PermissionInfo? permission;
  final bool writeLockHeld;
  final bool restrictedByWriteLock;

  String get model => modelInfo?.value.isNotEmpty == true
      ? modelInfo!.value
      : ((requested['model'] ?? effective['model']) as String? ?? '');
  String get modelSource => modelInfo?.source ?? 'seat';
  String get profileDefaultModel => modelInfo?.profileDefault.isNotEmpty == true ? modelInfo!.profileDefault : model;
  bool get modelVerified => modelInfo?.verified ?? false;
  bool get followsProfileDefault => modelInfo?.isFollowingDefault ?? false;

  String? get reasoningEffort => requested['reasoningEffort'] as String?;
  String get accessMode => requested['accessMode'] as String? ?? 'inherit';
  String get effectiveAccess => effective['accessMode'] as String? ?? accessMode;
  String? get approvalPolicy => requested['approvalPolicy'] as String?;
  String? get effectiveApprovalPolicy => effective['approvalPolicy'] as String? ?? approvalPolicy;
  String? get approvalsReviewer => requested['approvalsReviewer'] as String?;
  String? get agyMode => requested['agyMode'] as String?;
  String? get effectiveAgyMode => effective['agyMode'] as String?;
  bool get agyTurbo => requested['agyTurbo'] == true;
  bool get effectiveAgyTurbo => effective['agyTurbo'] == true;
  String? get agentName => requested['agentName'] as String?;
  String get planGate => requested['planGate'] as String? ?? 'off';
  String get effectivePlanGate => effective['planGate'] as String? ?? planGate;
  String get isolation => requested['isolation'] as String? ?? 'shared';
  String get effectiveIsolation => effective['isolation'] as String? ?? isolation;

  /// 生效权限档位：新宿主直读 `permission.preset`，旧宿主按原生字段推算。
  String get effectivePermissionPreset => permission?.preset ?? inferPermissionPreset();

  /// 生效权限人话摘要：新宿主直读 `permission.summary`，旧宿主按 `effective` 拼装。
  List<String> get permissionSummaryLines =>
      (permission != null && permission!.summary.isNotEmpty) ? permission!.summary : fallbackPermissionSummary();

  List<PermissionRestriction> get permissionRestrictions => permission?.restrictions ?? const [];

  PermissionRestriction? get orchestratorTaskRestriction =>
      permissionRestrictions.where((r) => r.source == 'orchestratorTask').firstOrNull;

  String inferPermissionPreset() {
    if (effectiveAccess == 'read-only' || (vendor == Vendor.google && effectiveAgyMode == 'plan')) {
      return 'readOnly';
    }
    if (effectiveAccess == 'danger-full-access') return 'fullAccess';
    if (vendor == Vendor.openai && effectiveApprovalPolicy == 'never') return 'handsOff';
    if (vendor == Vendor.deepseek && effective['dshApprovalPolicy'] == 'never') return 'handsOff';
    if (vendor == Vendor.google && (effectiveAgyTurbo || effectiveAgyMode == 'auto')) return 'handsOff';
    final reqPreset = requested['permissionPreset'] as String?;
    if (reqPreset != null && reqPreset.isNotEmpty) return reqPreset;
    return 'autoRules';
  }

  List<String> fallbackPermissionSummary() {
    final accessText = switch (effectiveAccess) {
      'read-only' => '仅只读，不可修改文件',
      'danger-full-access' => '可访问完整系统环境',
      _ => '可修改本桌工作目录',
    };
    final policyText = switch (inferPermissionPreset()) {
      'readOnly' => '只读模式，不执行写操作',
      'askFirst' => '所有触发审批的操作先询问你',
      'handsOff' => '目录内自动执行，不逐项弹窗询问',
      'fullAccess' => '不限目录，执行命令和改文件都不再逐项询问（高风险）',
      _ => '已登记的规则自动放行，其余询问你',
    };
    return [accessText, policyText];
  }

  /// 旧宿主（无 `members.agentPage`）下把 5 档权限映射回旧原生字段。
  static Json legacyPatchForPreset(String preset, Vendor vendor) {
    if (vendor == Vendor.deepseek) {
      return {
        'accessMode': switch (preset) {
          'readOnly' => 'read-only',
          'fullAccess' => 'danger-full-access',
          _ => 'workspace-write',
        },
        'dshApprovalPolicy': switch (preset) {
          'readOnly' || 'handsOff' || 'fullAccess' => 'never',
          _ => 'ask',
        },
      };
    }
    if (vendor == Vendor.google) {
      return switch (preset) {
        'readOnly' => {'accessMode': 'read-only', 'agyMode': 'plan', 'agyTurbo': false},
        'askFirst' => {'accessMode': 'workspace-write', 'agyMode': 'default', 'agyTurbo': false},
        'autoRules' => {'accessMode': 'workspace-write', 'agyMode': 'default', 'agyTurbo': false},
        'handsOff' => {'accessMode': 'workspace-write', 'agyMode': 'default', 'agyTurbo': true},
        'fullAccess' => {'accessMode': 'danger-full-access', 'agyMode': 'default', 'agyTurbo': true},
        _ => {'accessMode': 'workspace-write', 'agyMode': 'default', 'agyTurbo': false},
      };
    }
    return switch (preset) {
      'readOnly' => {'accessMode': 'read-only', 'approvalPolicy': 'never', 'approvalsReviewer': 'user'},
      'askFirst' => {'accessMode': 'workspace-write', 'approvalPolicy': 'untrusted', 'approvalsReviewer': 'user'},
      'autoRules' => {'accessMode': 'workspace-write', 'approvalPolicy': 'untrusted', 'approvalsReviewer': 'user'},
      'handsOff' => {'accessMode': 'workspace-write', 'approvalPolicy': 'never', 'approvalsReviewer': 'user'},
      'fullAccess' => {'accessMode': 'danger-full-access', 'approvalPolicy': 'never', 'approvalsReviewer': 'user'},
      _ => {'accessMode': 'workspace-write', 'approvalPolicy': 'untrusted', 'approvalsReviewer': 'user'},
    };
  }

  factory AgentSettings.fromJson(Json j) => AgentSettings(
        roomId: j['roomId'] as String? ?? '',
        memberId: j['memberId'] as String? ?? '',
        vendor: _enum(Vendor.values, j['vendor'], Vendor.openai),
        vendorId: j['vendor'] as String?,
        revision: (j['revision'] as num?)?.toInt() ?? 1,
        etag: j['etag'] as String? ?? '',
        requested: (j['requested'] as Map?)?.cast<String, Object?>() ?? const {},
        effective: (j['effective'] as Map?)?.cast<String, Object?>() ?? const {},
        applied: (j['applied'] as Map?)?.cast<String, Object?>(),
        lastApplied: (j['lastApplied'] as Map?)?.cast<String, Object?>(),
        modelInfo: j['model'] is Map ? SeatModelInfo.fromJson((j['model'] as Map).cast<String, Object?>()) : null,
        permission: j['permission'] is Map ? PermissionInfo.fromJson((j['permission'] as Map).cast<String, Object?>()) : null,
        writeLockHeld: j['writeLockHeld'] as bool? ?? false,
        restrictedByWriteLock: j['restrictedByWriteLock'] as bool? ?? false,
      );
}

/// Agy 模式的详细元数据（来自 ACP `mode` configOption）。
@immutable
class AgyModeDetail {
  const AgyModeDetail({required this.value, required this.name, this.description});
  final String value;
  final String name;
  final String? description;

  factory AgyModeDetail.fromJson(Json j) => AgyModeDetail(
        value: j['value'] as String? ?? '',
        name: j['name'] as String? ?? j['value'] as String? ?? '',
        description: j['description'] as String?,
      );
}

/// 运行时可能返回的额外动态配置项（例如新版 agy acp 布尔或扩展选项）。
@immutable
class ExtraConfigOption {
  const ExtraConfigOption({
    required this.id,
    required this.name,
    this.description,
    this.type = 'select',
    this.currentValue,
    this.options = const [],
  });

  final String id;
  final String name;
  final String? description;
  final String type;
  final Object? currentValue;
  final List<Json> options;

  factory ExtraConfigOption.fromJson(Json j) => ExtraConfigOption(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? j['id'] as String? ?? '',
        description: j['description'] as String?,
        type: j['type'] as String? ?? 'select',
        currentValue: j['currentValue'],
        options: _maps(j['options']),
      );
}

/// 某个模型支持的选项（宿主从原生运行时读取）。
@immutable
class AgentOptions {
  const AgentOptions({
    required this.vendor,
    required this.model,
    this.modelName,
    this.reasoningEfforts = const [],
    this.defaultReasoningEffort,
    this.agyModes = const [],
    this.defaultAgyMode,
    this.agyModeDetails = const [],
    this.accessModes = const ['inherit', 'read-only', 'workspace-write', 'danger-full-access'],
    this.approvalPolicies = const [],
    this.approvalsReviewers = const [],
    this.supportsAgentName = false,
    this.supportsTurbo = false,
    this.extraConfigOptions = const [],
    this.permissionPresets = const [],
  });

  final Vendor vendor;
  final String model;
  final String? modelName;
  final List<String> reasoningEfforts;
  final String? defaultReasoningEffort;
  final List<String> agyModes;
  final String? defaultAgyMode;
  final List<AgyModeDetail> agyModeDetails;
  final List<String> accessModes;
  final List<String> approvalPolicies;
  final List<String> approvalsReviewers;
  final bool supportsAgentName;
  final bool supportsTurbo;
  final List<ExtraConfigOption> extraConfigOptions;
  final List<PermissionPresetOption> permissionPresets;

  List<PermissionPresetOption> get effectivePermissionPresets =>
      permissionPresets.isNotEmpty ? permissionPresets : PermissionPresetOption.fallbackFor(this);

  AgyModeDetail? modeDetailOf(String value) => agyModeDetails.where((d) => d.value == value).firstOrNull;

  factory AgentOptions.fromJson(Json j) {
    final vendor = _enum(Vendor.values, j['vendor'], Vendor.openai);
    return AgentOptions(
      vendor: vendor,
      model: j['model'] as String? ?? '',
      modelName: j['modelName'] as String?,
      reasoningEfforts: _strings(j['reasoningEfforts']),
      defaultReasoningEffort: j['defaultReasoningEffort'] as String?,
      agyModes: _strings(j['agyModes']),
      defaultAgyMode: j['defaultAgyMode'] as String?,
      agyModeDetails: _maps(j['agyModeDetails']).map(AgyModeDetail.fromJson).toList(),
      accessModes: j['accessModes'] == null
          ? const ['inherit', 'read-only', 'workspace-write', 'danger-full-access']
          : _strings(j['accessModes']),
      approvalPolicies: _strings(j['approvalPolicies']),
      approvalsReviewers: _strings(j['approvalsReviewers']),
      supportsAgentName: j['supportsAgentName'] as bool? ?? false,
      supportsTurbo: j['supportsTurbo'] as bool? ?? (vendor == Vendor.google),
      extraConfigOptions: _maps(j['extraConfigOptions']).map(ExtraConfigOption.fromJson).toList(),
      permissionPresets: _maps(j['permissionPresets']).map(PermissionPresetOption.fromJson).toList(),
    );
  }
}
