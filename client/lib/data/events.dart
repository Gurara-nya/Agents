import 'autocomplete_models.dart';
import 'models.dart';

/// 主机推送给客户端的事件。WebSocket 每帧形如 {seq, type, data}，seq 单调递增，
/// 断线重连时带上最后的 seq，服务端补发其后的事件。
sealed class BackendEvent {
  const BackendEvent();
  static final sequences = Expando<int>();

  /// 事件所属的群；与群无关的事件（如成员状态、项目 Git 状态）返回 null。
  String? get roomId => null;

  static BackendEvent? fromJson(Json frame) {
    final data = (frame['data'] as Map?)?.cast<String, Object?>() ?? const <String, Object?>{};
    switch (frame['type']) {
      case 'message.created':
        return MessageCreated(Message.fromJson(data));
      case 'message.delta':
        return MessageDelta(
          roomId: data['roomId'] as String,
          messageId: data['messageId'] as String,
          text: data['text'] as String? ?? '',
          thought: data['thought'] as String? ?? '',
          offset: (data['offset'] as num?)?.toInt(),
          revision: (data['revision'] as num?)?.toInt(),
          updatedAt: data['updatedAt'] is String ? DateTime.tryParse(data['updatedAt'] as String) : null,
        );
      case 'message.updated':
        final src = data['patch'] is Map ? (data['patch'] as Map).cast<String, Object?>() : data;
        return MessagePatched(
          roomId: data['roomId'] as String,
          messageId: data['messageId'] as String,
          state: MessageState.values.asNameMap()[src['state']],
          body: src['body'] as String?,
          to: src['to'] is List ? (src['to'] as List).map((e) => e.toString()).toList() : null,
          thinkingSeconds: (src['thinkingSeconds'] as num?)?.toInt(),
          toolCall: src['toolCall'] is Map ? ToolCall.fromJson((src['toolCall'] as Map).cast<String, Object?>()) : null,
          toolCalls: src['toolCalls'] is List
              ? (src['toolCalls'] as List)
                  .whereType<Map>()
                  .map((e) => ToolCall.fromJson(e.cast<String, Object?>()))
                  .toList()
              : null,
          deliveries: (src['deliveries'] as Map?)?.map(
            (k, v) => MapEntry(k.toString(), DeliveryState.values.asNameMap()[v] ?? DeliveryState.queued),
          ),
          deliveryRecords: (src['deliveryRecords'] as Map?)?.map(
            (k, v) => MapEntry(
              k.toString(),
              v is Map ? DeliveryRecord.fromJson(v.cast<String, Object?>()) : DeliveryRecord(state: '$v'),
            ),
          ),
          artifactIds: (src['artifactIds'] as List?)?.map((e) => e.toString()).toList(),
          attachmentIds: (src['attachmentIds'] as List?)?.map((e) => e.toString()).toList(),
          processRef: src['processRef'] is Map ? ProcessRef.fromJson((src['processRef'] as Map).cast<String, Object?>()) : null,
          excerpt: src['excerpt'] as String?,
          meta: src['meta'] is Map ? (src['meta'] as Map).cast<String, Object?>() : null,
          revision: (data['revision'] as num?)?.toInt() ?? (src['revision'] as num?)?.toInt(),
          updatedAt: (data['updatedAt'] ?? src['updatedAt']) is String
              ? DateTime.tryParse((data['updatedAt'] ?? src['updatedAt']) as String)
              : null,
          purpose: src['purpose'] as String?,
          systemPurpose: src['systemPurpose'] as String?,
        );
      case 'round.updated':
        return RoundUpdated(RoundSummary.fromJson(data));
      case 'project.updated':
        return ProjectChanged(Project.fromJson(data));
      case 'member.updated':
        return MemberChanged(Member.fromJson(data), data['roomId'] as String?);
      case 'room.updated':
        return RoomChanged(Room.fromJson(data));
      case 'room.activity.updated':
        return RoomActivityChanged(data['roomId'] as String, data['active'] == true);
      case 'task.updated':
        return TaskChanged(TaskInfo.fromJson(data));
      case 'board.updated':
        return BoardChanged(BoardSnapshot.fromJson(data));
      case 'minutes.appended':
        return MinuteAppended(MinuteEntry.fromJson(data));
      case 'project.git_updated':
        return ProjectGitChanged(
          projectId: data['projectId'] as String? ?? '',
          git: GitState.fromJson((data['git'] as Map? ?? const {}).cast<String, Object?>()),
        );
      case 'scribe.updated':
        return ScribeStatusChanged(ScribeInfo.fromJson(data), data['roomId'] as String?);
      case 'artifact.created':
        return ArtifactAdded(Artifact.fromJson(data));
      case 'approval.requested':
        return ApprovalRequested(ApprovalRequest.fromJson(data));
      case 'approval.rules.updated':
        return ApprovalRulesUpdated(ApprovalRulesDoc.fromJson(data));
      case 'question.requested':
        return QuestionRequested(QuestionRequest.fromJson(data));
      case 'question.answered':
        return QuestionAnswered(QuestionRequest.fromJson(data));
      case 'turn.process.updated':
        return ProcessUpdated(
          roomId: data['roomId'] as String,
          turnKey: data['turnKey'] as String,
          memberId: data['memberId'] as String?,
          state: data['state'] as String?,
          revision: (data['revision'] as num?)?.toInt() ?? 0,
          group: data['group'] as String?,
          stepId: data['stepId'] as String?,
          summary: data['summary'] is Map ? ProcessSummary.fromJson((data['summary'] as Map).cast<String, Object?>()) : null,
          changed: [
            for (final item in (data['changed'] as List? ?? const []))
              if (item is Map) item.cast<String, Object?>(),
          ],
          overflow: data['overflow'] as bool? ?? false,
        );
      case 'member.profile.updated':
        return MemberProfileChanged(
          memberId: data['memberId'] as String,
          revision: (data['revision'] as num?)?.toInt() ?? 0,
          archived: data['archived'] as bool? ?? false,
          profile: data['profile'] is Map
              ? MemberProfile.fromJson((data['profile'] as Map).cast<String, Object?>())
              : null,
        );
      case 'room.roster.updated':
        return RosterChanged(
          roomId: data['roomId'] as String,
          memberId: data['memberId'] as String? ?? '',
          added: data['action'] == 'added',
          memberIds: (data['memberIds'] as List? ?? const []).map((e) => e.toString()).toList(),
        );
      case 'member.workspace.updated':
        return WorkspaceChanged(MemberWorkspace.fromJson(data));
      case 'member.settings.updated':
        return AgentSettingsChanged(AgentSettings.fromJson(data));
      case 'autocomplete.settings.updated':
        return AutocompleteSettingsChanged(AutocompleteSettings.fromJson(data));
      case 'approval.resolved':
        return ApprovalResolved(
          roomId: data['roomId'] as String,
          approvalId: data['approvalId'] as String,
          optionId: data['optionId'] as String,
        );
      case 'attention.updated':
      case 'attention.resolved':
        return AttentionChanged(
          roomId: data['roomId'] as String?,
          resolved: frame['type'] == 'attention.resolved',
        );
      case 'plan.submitted':
      case 'plan.resolved':
        return PlanUpdated(WorkPlan.fromJson(data));
      case 'review.updated':
        return ReviewUpdated(
          roomId: data['roomId'] as String? ?? '',
          reviewId: (data['reviewId'] ?? data['id']) as String?,
          review: data['reviewerId'] != null ? CodeReview.fromJson(data) : null,
        );
      case 'memory.updated':
        return MemoryUpdated(roomId: data['roomId'] as String? ?? '');
      case 'memory.proposed':
      case 'memory.resolved':
        return MemoryProposalUpdated(
          roomId: data['roomId'] as String? ?? '',
          proposal: data['id'] is String ? MemoryProposal.fromJson(data) : null,
        );
      case 'host.health.updated':
        return HostHealthUpdated(HostHealth.fromJson(data));
      case 'host.settings.updated':
        return HostSettingsUpdated(
          data.isEmpty ? null : HostSettingsDoc.fromJson(data),
        );
      case 'runtime.profile.updated':
        return const AcpProfileUpdated();
      case 'automation.updated':
      case 'automation.fired':
      case 'automation.failed':
        return AutomationUpdated(type: frame['type'] as String, data: data);
      case 'proactive.updated':
      case 'suggestion.updated':
        return ProactiveUpdated(roomId: data['roomId'] as String? ?? '');
      case 'board.item.claimed':
      case 'gate.result':
      case 'ownership.conflict':
        return BoardActivityEvent(
          roomId: data['roomId'] as String? ?? '',
          kind: frame['type'] as String,
          data: data,
        );
      case 'usage.updated':
        return const UsageUpdated();
      case 'run.created':
        return RunCreatedEvent(
          roomId: data['roomId'] as String? ?? '',
          run: RunSummary.fromJson((data['run'] as Map? ?? data).cast<String, Object?>()),
        );
      case 'run.updated':
        return RunUpdatedEvent(
          roomId: data['roomId'] as String? ?? '',
          runId: data['runId'] as String? ?? '',
          revision: (data['revision'] as num?)?.toInt() ?? 0,
          patch: (data['patch'] as Map?)?.cast<String, Object?>() ?? const {},
        );
      case 'run.plan.updated':
        return RunPlanUpdatedEvent(
          roomId: data['roomId'] as String? ?? '',
          runId: data['runId'] as String? ?? '',
          revision: (data['revision'] as num?)?.toInt() ?? 0,
          planVersion: (data['planVersion'] as num?)?.toInt() ?? 1,
          planEtag: data['planEtag'] as String? ?? '"plan-${(data['planVersion'] as num?)?.toInt() ?? 1}"',
          plan: data['plan'] is Map ? OrchestratorPlan.fromJson((data['plan'] as Map).cast<String, Object?>()) : null,
          actor: data['actor'] as String? ?? 'conductor',
          note: data['note'] as String? ?? '',
        );
      case 'run.task.updated':
        return RunTaskUpdatedEvent(
          roomId: data['roomId'] as String? ?? '',
          runId: data['runId'] as String? ?? '',
          revision: (data['revision'] as num?)?.toInt() ?? 0,
          task: OrchestratorTaskRun.fromJson((data['task'] as Map? ?? const {}).cast<String, Object?>()),
        );
      case 'run.channel.updated':
        return RunChannelUpdatedEvent(
          roomId: data['roomId'] as String? ?? '',
          runId: data['runId'] as String? ?? '',
          revision: (data['revision'] as num?)?.toInt() ?? 0,
          channel: OrchestratorChannelState.fromJson((data['channel'] as Map? ?? const {}).cast<String, Object?>()),
        );
      case 'run.check.recorded':
        return RunCheckRecordedEvent(
          roomId: data['roomId'] as String? ?? '',
          runId: data['runId'] as String? ?? '',
          revision: (data['revision'] as num?)?.toInt() ?? 0,
          check: OrchestratorCheckResult.fromJson((data['check'] as Map? ?? const {}).cast<String, Object?>()),
        );
      case 'run.worktree.conflict':
        return RunWorktreeConflictEvent(
          roomId: data['roomId'] as String? ?? '',
          runId: data['runId'] as String? ?? '',
          revision: (data['revision'] as num?)?.toInt() ?? 0,
          memberId: data['memberId'] as String? ?? '',
          branch: data['branch'] as String? ?? '',
          conflicts: (data['conflicts'] as List? ?? const []).map((e) => e.toString()).toList(),
          userItem: data['userItem'] is Map ? RunUserItem.fromJson((data['userItem'] as Map).cast<String, Object?>()) : null,
        );
      case 'run.user_item.updated':
        return RunUserItemUpdatedEvent(
          roomId: data['roomId'] as String? ?? '',
          runId: data['runId'] as String? ?? '',
          revision: (data['revision'] as num?)?.toInt() ?? 0,
          item: RunUserItem.fromJson((data['item'] as Map? ?? const {}).cast<String, Object?>()),
        );
      case 'run.log':
        return RunLogAppendedEvent(
          roomId: data['roomId'] as String? ?? '',
          runId: data['runId'] as String? ?? '',
          entry: RunLogEntry.fromJson((data['entry'] as Map? ?? data).cast<String, Object?>()),
        );
      case 'orchestrator.habits.updated':
        return OrchestratorHabitsUpdatedEvent(
          roomId: data['roomId'] as String?,
          habits: data['habits'] is Map ? OrchestratorHabits.fromJson((data['habits'] as Map).cast<String, Object?>()) : null,
        );
      case 'orchestrator.template.updated':
        return OrchestratorTemplateUpdatedEvent(
          roomId: data['roomId'] as String?,
          templateId: (data['id'] ?? (data['template'] is Map ? (data['template'] as Map)['id'] : null)) as String?,
          deleted: data['deleted'] as bool? ?? false,
        );
      case 'orchestrator.settings.updated':
        return OrchestratorSettingsUpdatedEvent(roomId: data['roomId'] as String?);
    }
    return null;
  }
}

final class MessageCreated extends BackendEvent {
  const MessageCreated(this.message);
  final Message message;
  @override
  String get roomId => message.roomId;
}

/// 流式文字（支持 B1 `offset` 去重与缺口检测）。
final class MessageDelta extends BackendEvent {
  const MessageDelta({
    required this.roomId,
    required this.messageId,
    this.text = '',
    this.thought = '',
    this.offset,
    this.revision,
    this.updatedAt,
  });
  @override
  final String roomId;
  final String messageId;
  final String text;
  final String thought;
  final int? offset;
  final int? revision;
  final DateTime? updatedAt;
}

/// 局部补丁更新（F1：完整合并 to / toolCalls / deliveryRecords / excerpt / revision / updatedAt）。
final class MessagePatched extends BackendEvent {
  const MessagePatched({
    required this.roomId,
    required this.messageId,
    this.state,
    this.body,
    this.to,
    this.thinkingSeconds,
    this.toolCall,
    this.toolCalls,
    this.deliveries,
    this.deliveryRecords,
    this.artifactIds,
    this.attachmentIds,
    this.processRef,
    this.excerpt,
    this.meta,
    this.revision,
    this.updatedAt,
    this.purpose,
    this.systemPurpose,
  });
  @override
  final String roomId;
  final String messageId;
  final MessageState? state;
  final String? body;
  final List<String>? to;
  final int? thinkingSeconds;
  final ToolCall? toolCall;
  final List<ToolCall>? toolCalls;
  final Map<String, DeliveryState>? deliveries;
  final Map<String, DeliveryRecord>? deliveryRecords;
  final List<String>? artifactIds;
  final List<String>? attachmentIds;
  final ProcessRef? processRef;
  final String? excerpt;

  /// 宿主整体替换的 meta（例如讨论协议在回合结束后写入的 meta.debate）。
  final Json? meta;
  final int? revision;
  final DateTime? updatedAt;
  final String? purpose;
  final String? systemPurpose;
}

/// 轮次摘要变更（0.6+ `round.updated`）。
final class RoundUpdated extends BackendEvent {
  const RoundUpdated(this.round);
  final RoundSummary round;
  @override
  String get roomId => round.roomId;
}

final class MemberChanged extends BackendEvent {
  const MemberChanged(this.member, [this.roomId]);
  @override
  final String? roomId;
  final Member member;
}

final class RoomChanged extends BackendEvent {
  const RoomChanged(this.room);
  final Room room;
  @override
  String get roomId => room.id;
}

final class RoomActivityChanged extends BackendEvent {
  const RoomActivityChanged(this.roomId, this.active);

  @override
  final String roomId;
  final bool active;
}

final class TaskChanged extends BackendEvent {
  const TaskChanged(this.task);
  final TaskInfo task;
  @override
  String get roomId => task.roomId;
}

final class BoardChanged extends BackendEvent {
  const BoardChanged(this.board);
  final BoardSnapshot board;
  @override
  String get roomId => board.roomId;
}

final class MinuteAppended extends BackendEvent {
  const MinuteAppended(this.entry);
  final MinuteEntry entry;
  @override
  String get roomId => entry.roomId;
}

final class ProjectGitChanged extends BackendEvent {
  const ProjectGitChanged({required this.projectId, required this.git});
  final String projectId;
  final GitState git;
}

final class ScribeStatusChanged extends BackendEvent {
  const ScribeStatusChanged(this.scribe, [this.roomId]);
  @override
  final String? roomId;
  final ScribeInfo scribe;
}

final class ArtifactAdded extends BackendEvent {
  const ArtifactAdded(this.artifact);
  final Artifact artifact;
  @override
  String get roomId => artifact.roomId;
}

final class ApprovalRequested extends BackendEvent {
  const ApprovalRequested(this.approval);
  final ApprovalRequest approval;
  @override
  String get roomId => approval.roomId;
}

final class ApprovalResolved extends BackendEvent {
  const ApprovalResolved({required this.roomId, required this.approvalId, required this.optionId});
  @override
  final String roomId;
  final String approvalId;
  final String optionId;
}

final class ApprovalRulesUpdated extends BackendEvent {
  const ApprovalRulesUpdated(this.rules);
  final ApprovalRulesDoc rules;
  @override
  String get roomId => rules.roomId;
}

final class QuestionRequested extends BackendEvent {
  const QuestionRequested(this.question);
  final QuestionRequest question;
  @override
  String get roomId => question.roomId;
}

final class QuestionAnswered extends BackendEvent {
  const QuestionAnswered(this.question);
  final QuestionRequest question;
  @override
  String get roomId => question.roomId;
}

final class HostReset extends BackendEvent {
  const HostReset(this.data);
  final Json data;
}

final class ProjectChanged extends BackendEvent {
  const ProjectChanged(this.project);
  final Project project;
}

/// 回合过程有更新：0.6/0.7 附带 summary 与 changed 列表，折叠卡免重读，展开视图按需续读。
final class ProcessUpdated extends BackendEvent {
  const ProcessUpdated({
    required this.roomId,
    required this.turnKey,
    this.memberId,
    this.state,
    this.revision = 0,
    this.group,
    this.stepId,
    this.summary,
    this.changed = const [],
    this.overflow = false,
  });
  @override
  final String roomId;
  final String turnKey;
  final String? memberId;
  final String? state;
  final int revision;
  final String? group;
  final String? stepId;
  final ProcessSummary? summary;
  final List<Json> changed;
  final bool overflow;
}

/// 角色档案变化：0.6+ 事件直接附带公开档案摘要 [profile]，客户端免重复请求。
final class MemberProfileChanged extends BackendEvent {
  const MemberProfileChanged({
    required this.memberId,
    required this.revision,
    required this.archived,
    this.profile,
  });
  final String memberId;
  final int revision;
  final bool archived;
  final MemberProfile? profile;
}

/// 圆桌名单变化：成员加入或被移出。
final class RosterChanged extends BackendEvent {
  const RosterChanged({required this.roomId, required this.memberId, required this.added, required this.memberIds});
  @override
  final String roomId;
  final String memberId;
  final bool added;
  final List<String> memberIds;
}

/// 成员工作目录变化（换目录、核对结果、进程启动目录）。
final class WorkspaceChanged extends BackendEvent {
  const WorkspaceChanged(this.workspace);
  final MemberWorkspace workspace;
  @override
  String get roomId => workspace.roomId;
}

/// 成员运行设置已应用（模型、思考强度、权限……）。
final class AgentSettingsChanged extends BackendEvent {
  const AgentSettingsChanged(this.settings);
  final AgentSettings settings;
  @override
  String get roomId => settings.roomId;
}

/// 后端 Tab 输入补全配置已更新（跨设备同步）。
final class AutocompleteSettingsChanged extends BackendEvent {
  const AutocompleteSettingsChanged(this.settings);
  final AutocompleteSettings settings;
}

/// 0.8 全局注意力收件箱变更（attention.updated / attention.resolved）。
final class AttentionChanged extends BackendEvent {
  const AttentionChanged({this.roomId, this.resolved = false});
  @override
  final String? roomId;
  final bool resolved;
}

/// 0.8 计划提交或决策（plan.submitted / plan.resolved）。
final class PlanUpdated extends BackendEvent {
  const PlanUpdated(this.plan);
  final WorkPlan plan;
  @override
  String get roomId => plan.roomId;
}

/// 0.8 审阅状态或批注更新（review.updated）。
final class ReviewUpdated extends BackendEvent {
  const ReviewUpdated({required this.roomId, this.reviewId, this.review});
  @override
  final String roomId;
  final String? reviewId;
  final CodeReview? review;
}

/// 0.8 圆桌记忆更新（memory.updated）。
final class MemoryUpdated extends BackendEvent {
  const MemoryUpdated({required this.roomId});
  @override
  final String roomId;
}

/// 0.8 书记员记忆修订提案变更（memory.proposed / memory.resolved）。
final class MemoryProposalUpdated extends BackendEvent {
  const MemoryProposalUpdated({required this.roomId, this.proposal});
  @override
  final String roomId;
  final MemoryProposal? proposal;
}

/// 0.8 主机健康状态变更（host.health.updated）。
final class HostHealthUpdated extends BackendEvent {
  const HostHealthUpdated(this.health);
  final HostHealth health;
}

/// 0.8 主机配置变更（host.settings.updated）。
final class HostSettingsUpdated extends BackendEvent {
  const HostSettingsUpdated(this.settings);
  final HostSettingsDoc? settings;
}

/// 0.8 自定义 ACP 运行时变更（runtime.profile.updated）。
final class AcpProfileUpdated extends BackendEvent {
  const AcpProfileUpdated();
}

/// 0.8 定时自动化变更/触发/失败（automation.*）。
final class AutomationUpdated extends BackendEvent {
  const AutomationUpdated({required this.type, this.data = const {}});
  final String type;
  final Json data;
}

/// 0.8 主动观察模式或建议变更（proactive.updated / suggestion.updated）。
final class ProactiveUpdated extends BackendEvent {
  const ProactiveUpdated({required this.roomId});
  @override
  final String roomId;
}

/// 0.8 看板认领、门禁验收或文件归属冲突事件。
final class BoardActivityEvent extends BackendEvent {
  const BoardActivityEvent({required this.roomId, required this.kind, this.data = const {}});
  @override
  final String roomId;
  final String kind;
  final Json data;
}

/// 0.8 用量更新（usage.updated）。
final class UsageUpdated extends BackendEvent {
  const UsageUpdated();
}

// ---------------------------------------------------------------------------
// 0.9 圆桌指挥者实时事件（run.* / orchestrator.*）
// ---------------------------------------------------------------------------

final class RunCreatedEvent extends BackendEvent {
  const RunCreatedEvent({required this.roomId, required this.run});
  @override
  final String roomId;
  final RunSummary run;
}

final class RunUpdatedEvent extends BackendEvent {
  const RunUpdatedEvent({
    required this.roomId,
    required this.runId,
    required this.revision,
    this.patch = const {},
  });
  @override
  final String roomId;
  final String runId;
  final int revision;
  final Json patch;
}

final class RunPlanUpdatedEvent extends BackendEvent {
  const RunPlanUpdatedEvent({
    required this.roomId,
    required this.runId,
    required this.revision,
    required this.planVersion,
    required this.planEtag,
    this.plan,
    this.actor = 'conductor',
    this.note = '',
  });
  @override
  final String roomId;
  final String runId;
  final int revision;
  final int planVersion;
  final String planEtag;
  final OrchestratorPlan? plan;
  final String actor;
  final String note;
}

final class RunTaskUpdatedEvent extends BackendEvent {
  const RunTaskUpdatedEvent({
    required this.roomId,
    required this.runId,
    required this.revision,
    required this.task,
  });
  @override
  final String roomId;
  final String runId;
  final int revision;
  final OrchestratorTaskRun task;
}

final class RunChannelUpdatedEvent extends BackendEvent {
  const RunChannelUpdatedEvent({
    required this.roomId,
    required this.runId,
    required this.revision,
    required this.channel,
  });
  @override
  final String roomId;
  final String runId;
  final int revision;
  final OrchestratorChannelState channel;
}

final class RunCheckRecordedEvent extends BackendEvent {
  const RunCheckRecordedEvent({
    required this.roomId,
    required this.runId,
    required this.revision,
    required this.check,
  });
  @override
  final String roomId;
  final String runId;
  final int revision;
  final OrchestratorCheckResult check;
}

final class RunWorktreeConflictEvent extends BackendEvent {
  const RunWorktreeConflictEvent({
    required this.roomId,
    required this.runId,
    required this.revision,
    required this.memberId,
    required this.branch,
    this.conflicts = const [],
    this.userItem,
  });
  @override
  final String roomId;
  final String runId;
  final int revision;
  final String memberId;
  final String branch;
  final List<String> conflicts;
  final RunUserItem? userItem;
}

final class RunUserItemUpdatedEvent extends BackendEvent {
  const RunUserItemUpdatedEvent({
    required this.roomId,
    required this.runId,
    required this.revision,
    required this.item,
  });
  @override
  final String roomId;
  final String runId;
  final int revision;
  final RunUserItem item;
}

final class RunLogAppendedEvent extends BackendEvent {
  const RunLogAppendedEvent({
    required this.roomId,
    required this.runId,
    required this.entry,
  });
  @override
  final String roomId;
  final String runId;
  final RunLogEntry entry;
}

final class OrchestratorHabitsUpdatedEvent extends BackendEvent {
  const OrchestratorHabitsUpdatedEvent({this.roomId, this.habits});
  @override
  final String? roomId;
  final OrchestratorHabits? habits;
}

final class OrchestratorTemplateUpdatedEvent extends BackendEvent {
  const OrchestratorTemplateUpdatedEvent({this.roomId, this.templateId, this.deleted = false});
  @override
  final String? roomId;
  final String? templateId;
  final bool deleted;
}

final class OrchestratorSettingsUpdatedEvent extends BackendEvent {
  const OrchestratorSettingsUpdatedEvent({this.roomId});
  @override
  final String? roomId;
}
