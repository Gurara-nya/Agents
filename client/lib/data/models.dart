import 'package:flutter/foundation.dart';

/// 客户端与主机服务之间的数据模型。
///
/// 字段与 DESIGN.md 中“平台保存的对象”一一对应：群和成员、消息和投递记录、任务与产物、待批准操作。
/// 所有 fromJson 都按 docs/API.md 的约定解析，服务端字段缺失时取保守默认值。

typedef Json = Map<String, Object?>;

const userId = 'user';
const systemId = 'system';
const _keep = Object();

T _enum<T extends Enum>(List<T> values, Object? name, T fallback) => values.asNameMap()[name] ?? fallback;
DateTime _time(Object? v) => v is String ? (DateTime.tryParse(v) ?? DateTime.now()) : DateTime.now();
List<String> _strings(Object? v) => v is List ? v.map((e) => e.toString()).toList() : const [];
List<Json> _maps(Object? v) => v is List ? v.whereType<Map>().map((e) => e.cast<String, Object?>()).toList() : const [];

// ---------------------------------------------------------------------------
// 成员
// ---------------------------------------------------------------------------

enum Vendor { openai, google }

extension VendorInfo on Vendor {
  String get label => switch (this) { Vendor.openai => 'OpenAI', Vendor.google => 'Google' };
  String get runtime => switch (this) { Vendor.openai => 'codex app-server', Vendor.google => 'agy acp' };
  String get sessionKey => switch (this) { Vendor.openai => 'thread_id', Vendor.google => 'sessionId' };
}

enum MemberStatus { offline, idle, queued, thinking, streaming, tool, awaitingApproval, error }

extension MemberStatusInfo on MemberStatus {
  bool get isBusy => this == MemberStatus.thinking || this == MemberStatus.streaming || this == MemberStatus.tool;
  bool get isActive => isBusy || this == MemberStatus.awaitingApproval || this == MemberStatus.queued;
  String get label => switch (this) {
        MemberStatus.offline => '离线',
        MemberStatus.idle => '空闲',
        MemberStatus.queued => '排队中',
        MemberStatus.thinking => '思考中',
        MemberStatus.streaming => '正在回复',
        MemberStatus.tool => '执行工具',
        MemberStatus.awaitingApproval => '等待审批',
        MemberStatus.error => '异常',
      };
}

@immutable
class Member {
  const Member({
    required this.id,
    required this.name,
    required this.vendor,
    required this.model,
    this.modelVerified = false,
    this.status = MemberStatus.idle,
    this.queued = 0,
    this.activity,
    this.unavailableReason,
  });

  final String id;
  final String name;
  final Vendor vendor;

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

  Member copyWith({
    MemberStatus? status,
    int? queued,
    bool? modelVerified,
    String? model,
    Object? activity = _keep,
    Object? unavailableReason = _keep,
  }) =>
      Member(
        id: id,
        name: name,
        vendor: vendor,
        model: model ?? this.model,
        modelVerified: modelVerified ?? this.modelVerified,
        status: status ?? this.status,
        queued: queued ?? this.queued,
        activity: identical(activity, _keep) ? this.activity : activity as String?,
        unavailableReason:
            identical(unavailableReason, _keep) ? this.unavailableReason : unavailableReason as String?,
      );

  factory Member.fromJson(Json j) => Member(
        id: j['id'] as String,
        name: j['name'] as String,
        vendor: _enum(Vendor.values, j['vendor'], Vendor.openai),
        model: j['model'] as String? ?? '',
        modelVerified: j['modelVerified'] as bool? ?? false,
        status: _enum(MemberStatus.values, j['status'], MemberStatus.idle),
        queued: (j['queued'] as num?)?.toInt() ?? 0,
        activity: j['activity'] as String?,
        unavailableReason: j['unavailableReason'] as String?,
      );
}

// ---------------------------------------------------------------------------
// 项目与群
// ---------------------------------------------------------------------------

@immutable
class Room {
  const Room({
    required this.id,
    required this.projectId,
    required this.name,
    required this.memberIds,
    this.sessions = const {},
    this.unread = 0,
    this.lastPreview,
    this.lastAt,
  });

  final String id;
  final String projectId;
  final String name;
  final List<String> memberIds;

  /// 成员在这个群里的原生会话：memberId → thread_id / sessionId。
  /// 一个成员加入另一个群时建立独立绑定。
  final Map<String, String> sessions;
  final int unread;
  final String? lastPreview;
  final DateTime? lastAt;

  Room copyWith({int? unread, String? lastPreview, DateTime? lastAt}) => Room(
        id: id,
        projectId: projectId,
        name: name,
        memberIds: memberIds,
        sessions: sessions,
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
        unread: (j['unread'] as num?)?.toInt() ?? 0,
        lastPreview: j['lastPreview'] as String?,
        lastAt: j['lastAt'] == null ? null : _time(j['lastAt']),
      );
}

@immutable
class Project {
  const Project({required this.id, required this.name, required this.path, required this.rooms});

  final String id;
  final String name;

  /// 主机上的项目目录。
  final String path;
  final List<Room> rooms;

  factory Project.fromJson(Json j) => Project(
        id: j['id'] as String,
        name: j['name'] as String,
        path: j['path'] as String? ?? '',
        rooms: _maps(j['rooms']).map(Room.fromJson).toList(),
      );
}

// ---------------------------------------------------------------------------
// 消息与投递
// ---------------------------------------------------------------------------

enum MessageKind { chat, event }

/// uncertain：已发出但结果不明的写操作，保留为“待核对”。
enum MessageState { streaming, done, failed, cancelled, uncertain }

/// 每个收件人各有接收状态。
enum DeliveryState { queued, delivered, working, done, failed }

extension DeliveryLabel on DeliveryState {
  String get label => switch (this) {
        DeliveryState.queued => '排队',
        DeliveryState.delivered => '已送达',
        DeliveryState.working => '处理中',
        DeliveryState.done => '已完成',
        DeliveryState.failed => '失败',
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
    this.meta = const {},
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

  /// 事件消息的附加信息，例如 {type: handoff, from, to, n, limit}。
  final Json meta;

  bool get isUser => authorId == userId;
  bool get isEvent => kind == MessageKind.event;
  bool get toAll => to.isEmpty;
  bool get isStreaming => state == MessageState.streaming;

  Message copyWith({
    String? body,
    String? thoughts,
    Object? thinkingSeconds = _keep,
    MessageState? state,
    List<ToolCall>? toolCalls,
    List<String>? artifactIds,
    Map<String, DeliveryState>? deliveries,
  }) =>
      Message(
        id: id,
        roomId: roomId,
        authorId: authorId,
        createdAt: createdAt,
        to: to,
        replyToId: replyToId,
        body: body ?? this.body,
        thoughts: thoughts ?? this.thoughts,
        thinkingSeconds: identical(thinkingSeconds, _keep) ? this.thinkingSeconds : thinkingSeconds as int?,
        state: state ?? this.state,
        kind: kind,
        toolCalls: toolCalls ?? this.toolCalls,
        artifactIds: artifactIds ?? this.artifactIds,
        deliveries: deliveries ?? this.deliveries,
        meta: meta,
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
        deliveries: (j['deliveries'] as Map?)?.map(
              (k, v) => MapEntry(k.toString(), _enum(DeliveryState.values, v, DeliveryState.queued)),
            ) ??
            const {},
        meta: (j['meta'] as Map?)?.cast<String, Object?>() ?? const {},
      );
}

// ---------------------------------------------------------------------------
// 任务、接力与产物
// ---------------------------------------------------------------------------

/// 发言方式：全群发言不唤醒任何人；点名、各自作答、接力才会为收件人安排一轮。
enum SendMode { group, direct, fanout, relay }

extension SendModeInfo on SendMode {
  String get label => switch (this) {
        SendMode.group => '全群',
        SendMode.direct => '点名',
        SendMode.fanout => '各自作答',
        SendMode.relay => '接力',
      };
}

enum RelayStatus { idle, running, paused, awaitingUser, finished, stopped }

extension RelayStatusInfo on RelayStatus {
  String get label => switch (this) {
        RelayStatus.idle => '未开始',
        RelayStatus.running => '接力中',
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
  });

  final String id;
  final String roomId;
  final String goal;
  final String ownerId;
  final List<String> participantIds;
  final int handoffs;
  final int handoffLimit;
  final RelayStatus status;

  /// 当前持有接力棒的成员（或 user，表示回到用户）。
  final String? holderId;
  final List<Criterion> criteria;
  final List<Handoff> chain;

  TaskInfo copyWith({
    int? handoffs,
    RelayStatus? status,
    Object? holderId = _keep,
    List<Criterion>? criteria,
    List<Handoff>? chain,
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

  /// 统一 diff 文本；大文件由服务端分页，客户端按需拉取。
  final String? diff;
  final int additions;
  final int deletions;
  final String? status;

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
        additions: (j['additions'] as num?)?.toInt() ?? 0,
        deletions: (j['deletions'] as num?)?.toInt() ?? 0,
        status: j['status'] as String?,
      );
}

// ---------------------------------------------------------------------------
// 原生权限请求
// ---------------------------------------------------------------------------

enum PermissionKind { allowOnce, allowAlways, rejectOnce, rejectAlways }

extension PermissionKindInfo on PermissionKind {
  bool get isAllow => this == PermissionKind.allowOnce || this == PermissionKind.allowAlways;
}

@immutable
class PermissionOption {
  const PermissionOption({required this.id, required this.label, required this.kind});
  final String id;
  final String label;
  final PermissionKind kind;

  factory PermissionOption.fromJson(Json j) => PermissionOption(
        id: j['id'] as String,
        label: j['label'] as String? ?? '',
        kind: _enum(PermissionKind.values, j['kind'], PermissionKind.rejectOnce),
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
  });

  final String id;
  final String roomId;

  /// 发起成员。
  final String memberId;

  /// 操作类型，例如“执行命令”“写入文件”。
  final String action;

  /// 命令行或文件路径。
  final String detail;
  final String? cwd;
  final String? reason;
  final List<PermissionOption> options;
  final DateTime createdAt;
  final String? resolvedOptionId;

  bool get isPending => resolvedOptionId == null;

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

  /// 主机已握手的原生后端，例如 codex app-server 0.171.0 / agy acp 1.5.18。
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
    this.task,
    this.artifacts = const [],
    this.approvals = const [],
  });

  final Room room;
  final List<Message> messages;
  final TaskInfo? task;
  final List<Artifact> artifacts;
  final List<ApprovalRequest> approvals;

  factory RoomSnapshot.fromJson(Json j) => RoomSnapshot(
        room: Room.fromJson((j['room'] as Map).cast<String, Object?>()),
        messages: _maps(j['messages']).map(Message.fromJson).toList(),
        task: j['task'] == null ? null : TaskInfo.fromJson((j['task'] as Map).cast<String, Object?>()),
        artifacts: _maps(j['artifacts']).map(Artifact.fromJson).toList(),
        approvals: _maps(j['approvals']).map(ApprovalRequest.fromJson).toList(),
      );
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
  });

  final String clientMessageId;
  final String roomId;
  final String body;
  final SendMode mode;

  /// 点名：1 位；各自作答：若干位；接力：按顺序，第一位是起点。
  final List<String> recipients;
  final String? replyToId;
  final int? handoffLimit;
  final String? doneWhen;

  Json toJson() => {
        'clientMessageId': clientMessageId,
        'body': body,
        'mode': mode.name,
        'recipients': recipients,
        if (replyToId != null) 'replyToId': replyToId,
        if (mode == SendMode.relay) 'relay': {'handoffLimit': handoffLimit ?? 8, 'doneWhen': doneWhen},
      };
}
