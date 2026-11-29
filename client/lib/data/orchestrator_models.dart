import 'package:flutter/foundation.dart';

typedef OrchJson = Map<String, Object?>;

const orchestratorId = 'orchestrator';

DateTime? _optTime(Object? v) => v is String ? DateTime.tryParse(v) : null;
DateTime _reqTime(Object? v) => _optTime(v) ?? DateTime.now();
List<String> _strList(Object? v) => v is List ? v.map((e) => e.toString()).toList() : const [];
List<OrchJson> _mapList(Object? v) =>
    v is List ? v.whereType<Map>().map((e) => e.cast<String, Object?>()).toList() : const [];

// ---------------------------------------------------------------------------
// 枚举与展示辅助
// ---------------------------------------------------------------------------

enum RunState { compiling, draft, running, waitingUser, paused, done, stopped, failed }

extension RunStateInfo on RunState {
  String get wire => switch (this) {
        RunState.waitingUser => 'waiting_user',
        _ => name,
      };

  static RunState fromWire(Object? raw) => switch (raw) {
        'compiling' => RunState.compiling,
        'draft' => RunState.draft,
        'running' => RunState.running,
        'waiting_user' || 'waitingUser' => RunState.waitingUser,
        'paused' => RunState.paused,
        'done' => RunState.done,
        'stopped' => RunState.stopped,
        'failed' => RunState.failed,
        _ => RunState.draft,
      };

  String get label => switch (this) {
        RunState.compiling => '编译安排中',
        RunState.draft => '待确认开工',
        RunState.running => '运行中',
        RunState.waitingUser => '等你裁决',
        RunState.paused => '已暂停',
        RunState.done => '已完成',
        RunState.stopped => '已停止',
        RunState.failed => '异常结束',
      };

  bool get isLive =>
      this == RunState.compiling ||
      this == RunState.draft ||
      this == RunState.running ||
      this == RunState.waitingUser ||
      this == RunState.paused;

  bool get isTerminal => this == RunState.done || this == RunState.stopped || this == RunState.failed;
}

enum OrchTaskState { planned, waitingMember, working, done, blocked, failed, skipped, uncertain }

extension OrchTaskStateInfo on OrchTaskState {
  String get wire => switch (this) {
        OrchTaskState.waitingMember => 'waiting_member',
        _ => name,
      };

  static OrchTaskState fromWire(Object? raw) => switch (raw) {
        'planned' => OrchTaskState.planned,
        'waiting_member' || 'waitingMember' => OrchTaskState.waitingMember,
        'working' => OrchTaskState.working,
        'done' => OrchTaskState.done,
        'blocked' => OrchTaskState.blocked,
        'failed' => OrchTaskState.failed,
        'skipped' => OrchTaskState.skipped,
        'uncertain' => OrchTaskState.uncertain,
        _ => OrchTaskState.planned,
      };

  String get label => switch (this) {
        OrchTaskState.planned => '待开始',
        OrchTaskState.waitingMember => '等成员空闲',
        OrchTaskState.working => '进行中',
        OrchTaskState.done => '已完成',
        OrchTaskState.blocked => '受阻',
        OrchTaskState.failed => '失败',
        OrchTaskState.skipped => '已跳过',
        OrchTaskState.uncertain => '待核对',
      };
}

enum WorktreeMode { auto, always, serialize }

extension WorktreeModeInfo on WorktreeMode {
  String get label => switch (this) {
        WorktreeMode.auto => '智能隔离（推荐）',
        WorktreeMode.always => '始终 Worktree 隔离',
        WorktreeMode.serialize => '同目录排队',
      };

  String get shortLabel => switch (this) {
        WorktreeMode.auto => '智能隔离',
        WorktreeMode.always => '全隔离',
        WorktreeMode.serialize => '排队写',
      };

  static WorktreeMode fromWire(Object? raw) => WorktreeMode.values.asNameMap()[raw] ?? WorktreeMode.auto;
}

// ---------------------------------------------------------------------------
// 指挥者设置（主机级默认 + 圆桌级覆盖）
// ---------------------------------------------------------------------------

@immutable
class OrchestratorConfig {
  const OrchestratorConfig({
    this.vendor = 'openai',
    this.planningModel = 'gpt-6.2-astra',
    this.planningEffort = 'high',
    this.routineModel = 'gpt-6.2-sol',
    this.routineEffort = 'medium',
    this.defaultWorktreeMode = WorktreeMode.auto,
    this.maxActiveRunsPerRoom = 1,
    this.approvalWaitWarnMinutes = 5,
    this.defaultMaxIterations = 3,
    this.unlimitedChannelSafetyCap = 8,
    this.defaultStallMinutes = 20,
    this.defaultFollowUpMinutes = 15,
    this.defaultMaxNudges = 2,
  });

  final String vendor;
  final String planningModel;
  final String planningEffort;
  final String routineModel;
  final String routineEffort;
  final WorktreeMode defaultWorktreeMode;
  final int maxActiveRunsPerRoom;
  final int approvalWaitWarnMinutes;
  final int defaultMaxIterations;
  final int unlimitedChannelSafetyCap;
  final int defaultStallMinutes;
  final int defaultFollowUpMinutes;
  final int defaultMaxNudges;

  factory OrchestratorConfig.fromJson(OrchJson j) => OrchestratorConfig(
        vendor: j['vendor'] as String? ?? 'openai',
        planningModel: j['planningModel'] as String? ?? 'gpt-6.2-astra',
        planningEffort: j['planningEffort'] as String? ?? 'high',
        routineModel: j['routineModel'] as String? ?? 'gpt-6.2-sol',
        routineEffort: j['routineEffort'] as String? ?? 'medium',
        defaultWorktreeMode: WorktreeModeInfo.fromWire(j['defaultWorktreeMode']),
        maxActiveRunsPerRoom: ((j['maxActiveRunsPerRoom'] as num?)?.toInt() ?? 1).clamp(1, 3),
        approvalWaitWarnMinutes: (j['approvalWaitWarnMinutes'] as num?)?.toInt() ?? 5,
        defaultMaxIterations: (j['defaultMaxIterations'] as num?)?.toInt() ?? 3,
        unlimitedChannelSafetyCap: (j['unlimitedChannelSafetyCap'] as num?)?.toInt() ?? 8,
        defaultStallMinutes: (j['defaultStallMinutes'] as num?)?.toInt() ?? 20,
        defaultFollowUpMinutes: (j['defaultFollowUpMinutes'] as num?)?.toInt() ?? 15,
        defaultMaxNudges: (j['defaultMaxNudges'] as num?)?.toInt() ?? 2,
      );

  OrchJson toJson() => {
        'vendor': vendor,
        'planningModel': planningModel,
        'planningEffort': planningEffort,
        'routineModel': routineModel,
        'routineEffort': routineEffort,
        'defaultWorktreeMode': defaultWorktreeMode.name,
        'maxActiveRunsPerRoom': maxActiveRunsPerRoom,
        'approvalWaitWarnMinutes': approvalWaitWarnMinutes,
        'defaultMaxIterations': defaultMaxIterations,
        'unlimitedChannelSafetyCap': unlimitedChannelSafetyCap,
        'defaultStallMinutes': defaultStallMinutes,
        'defaultFollowUpMinutes': defaultFollowUpMinutes,
        'defaultMaxNudges': defaultMaxNudges,
      };
}

@immutable
class RoomOrchestratorSettings {
  const RoomOrchestratorSettings({
    required this.roomId,
    this.overrides = const {},
    this.effective = const OrchestratorConfig(),
    this.revision = 1,
    this.etag = '',
  });

  final String roomId;
  final OrchJson overrides;
  final OrchestratorConfig effective;
  final int revision;
  final String etag;

  factory RoomOrchestratorSettings.fromJson(OrchJson j) => RoomOrchestratorSettings(
        roomId: j['roomId'] as String? ?? '',
        overrides: (j['overrides'] as Map?)?.cast<String, Object?>() ?? const {},
        effective: j['effective'] is Map
            ? OrchestratorConfig.fromJson((j['effective'] as Map).cast<String, Object?>())
            : const OrchestratorConfig(),
        revision: (j['revision'] as num?)?.toInt() ?? 1,
        etag: j['etag'] as String? ?? '',
      );
}

// ---------------------------------------------------------------------------
// 工作安排（OrchestratorPlan）
// ---------------------------------------------------------------------------

@immutable
class PlanDoneCondition {
  const PlanDoneCondition({required this.id, required this.kind, this.member, required this.text});
  final String id;
  final String kind; // testsPass | approvedBy | userApproves | custom
  final String? member;
  final String text;

  factory PlanDoneCondition.fromJson(OrchJson j) => PlanDoneCondition(
        id: j['id'] as String? ?? '',
        kind: j['kind'] as String? ?? 'custom',
        member: j['member'] as String?,
        text: j['text'] as String? ?? '',
      );

  OrchJson toJson() => {'id': id, 'kind': kind, 'member': member, 'text': text};
}

@immutable
class PlanRole {
  const PlanRole({required this.member, required this.responsibility});
  final String member;
  final String responsibility;

  factory PlanRole.fromJson(OrchJson j) => PlanRole(
        member: j['member'] as String? ?? '',
        responsibility: j['responsibility'] as String? ?? '',
      );

  OrchJson toJson() => {'member': member, 'responsibility': responsibility};
}

@immutable
class PlanTask {
  const PlanTask({
    required this.id,
    required this.title,
    required this.owner,
    this.kind = 'implement',
    this.dependsOn = const [],
    this.access = 'write',
    this.workspace,
    this.worktree = 'inherit',
    this.acceptanceCheckId,
    this.acceptanceCommand,
    this.computerUse = false,
    this.inCycle = false,
    this.instruction = '',
    this.addedBy = 'user',
  });

  final String id;
  final String title;
  final String owner;
  final String kind; // read | design | implement | test | review | report | other
  final List<String> dependsOn;
  final String access; // read-only | write
  final String? workspace;
  final String worktree; // inherit | isolated | shared
  final String? acceptanceCheckId;
  final String? acceptanceCommand;
  final bool computerUse;
  final bool inCycle;
  final String instruction;
  final String addedBy; // user | conductor

  String get kindLabel => switch (kind) {
        'read' => '读代码',
        'design' => '设计',
        'implement' => '实现',
        'test' => '测试',
        'review' => '审阅',
        'report' => '报告',
        _ => '任务',
      };

  String get accessLabel => access == 'read-only' ? '只读' : '可写';

  String get worktreeLabel => switch (worktree) {
        'isolated' => '独立分支',
        'shared' => '共享工作区',
        _ => '跟随默认',
      };

  factory PlanTask.fromJson(OrchJson j) => PlanTask(
        id: j['id'] as String? ?? '',
        title: j['title'] as String? ?? '',
        owner: j['owner'] as String? ?? '',
        kind: j['kind'] as String? ?? 'implement',
        dependsOn: _strList(j['dependsOn']),
        access: j['access'] as String? ?? 'write',
        workspace: j['workspace'] as String?,
        worktree: j['worktree'] as String? ?? 'inherit',
        acceptanceCheckId: j['acceptanceCheckId'] as String?,
        acceptanceCommand: j['acceptanceCommand'] as String?,
        computerUse: j['computerUse'] as bool? ?? false,
        inCycle: j['inCycle'] as bool? ?? false,
        instruction: j['instruction'] as String? ?? '',
        addedBy: j['addedBy'] as String? ?? 'user',
      );

  OrchJson toJson() => {
        'id': id,
        'title': title,
        'owner': owner,
        'kind': kind,
        'dependsOn': dependsOn,
        'access': access,
        'workspace': workspace,
        'worktree': worktree,
        if (acceptanceCheckId != null) 'acceptanceCheckId': acceptanceCheckId,
        'acceptanceCommand': acceptanceCommand,
        'computerUse': computerUse,
        'inCycle': inCycle,
        'instruction': instruction,
        'addedBy': addedBy,
      };
}

@immutable
class PlanChannel {
  const PlanChannel({
    required this.id,
    required this.members,
    this.rounds,
    this.scope = 'perIteration',
    this.purpose = '',
  });
  final String id;
  final List<String> members;
  final int? rounds;
  final String scope; // perIteration | total
  final String purpose;

  factory PlanChannel.fromJson(OrchJson j) => PlanChannel(
        id: j['id'] as String? ?? '',
        members: _strList(j['members']),
        rounds: (j['rounds'] as num?)?.toInt(),
        scope: j['scope'] as String? ?? 'perIteration',
        purpose: j['purpose'] as String? ?? '',
      );

  OrchJson toJson() => {'id': id, 'members': members, 'rounds': rounds, 'scope': scope, 'purpose': purpose};
}

@immutable
class PlanCycle {
  const PlanCycle({
    this.tasks = const [],
    this.maxIterations = 3,
    this.until = const [],
    this.onExhausted = 'askUser',
  });
  final List<String> tasks;
  final int maxIterations;
  final List<String> until;
  final String onExhausted;

  factory PlanCycle.fromJson(OrchJson j) => PlanCycle(
        tasks: _strList(j['tasks']),
        maxIterations: (j['maxIterations'] as num?)?.toInt() ?? 3,
        until: _strList(j['until']),
        onExhausted: j['onExhausted'] as String? ?? 'askUser',
      );

  OrchJson toJson() => {'tasks': tasks, 'maxIterations': maxIterations, 'until': until, 'onExhausted': onExhausted};
}

@immutable
class PlanReportRoute {
  const PlanReportRoute({required this.fromTask, required this.to, this.format = 'summary'});
  final String fromTask;
  final String to;
  final String format;

  factory PlanReportRoute.fromJson(OrchJson j) => PlanReportRoute(
        fromTask: j['fromTask'] as String? ?? '',
        to: j['to'] as String? ?? '',
        format: j['format'] as String? ?? 'summary',
      );

  OrchJson toJson() => {'fromTask': fromTask, 'to': to, 'format': format};
}

@immutable
class PlanCheckpoint {
  const PlanCheckpoint({required this.after, this.action = 'showUser'});
  final String after;
  final String action; // showUser | askUser

  factory PlanCheckpoint.fromJson(OrchJson j) => PlanCheckpoint(
        after: j['after'] as String? ?? '',
        action: j['action'] as String? ?? 'showUser',
      );

  OrchJson toJson() => {'after': after, 'action': action};
}

@immutable
class PlanSupervision {
  const PlanSupervision({this.stallMinutes = 20, this.followUpMinutes = 15, this.maxNudges = 2});
  final int stallMinutes;
  final int followUpMinutes;
  final int maxNudges;

  factory PlanSupervision.fromJson(OrchJson j) => PlanSupervision(
        stallMinutes: (j['stallMinutes'] as num?)?.toInt() ?? 20,
        followUpMinutes: (j['followUpMinutes'] as num?)?.toInt() ?? 15,
        maxNudges: (j['maxNudges'] as num?)?.toInt() ?? 2,
      );

  OrchJson toJson() => {
        'stallMinutes': stallMinutes,
        'followUpMinutes': followUpMinutes,
        'maxNudges': maxNudges,
      };
}

@immutable
class PlanBudget {
  const PlanBudget({this.maxTurns = 40, this.maxMinutes = 300, this.maxParallel = 3});
  final int maxTurns;
  final int maxMinutes;
  final int maxParallel;

  factory PlanBudget.fromJson(OrchJson j) => PlanBudget(
        maxTurns: (j['maxTurns'] as num?)?.toInt() ?? 40,
        maxMinutes: (j['maxMinutes'] as num?)?.toInt() ?? 300,
        maxParallel: (j['maxParallel'] as num?)?.toInt() ?? 3,
      );

  OrchJson toJson() => {'maxTurns': maxTurns, 'maxMinutes': maxMinutes, 'maxParallel': maxParallel};
}

@immutable
class PlanQuestion {
  const PlanQuestion({required this.id, required this.question, this.defaultAnswer = ''});
  final String id;
  final String question;
  final String defaultAnswer;

  factory PlanQuestion.fromJson(OrchJson j) => PlanQuestion(
        id: j['id'] as String? ?? '',
        question: j['question'] as String? ?? '',
        defaultAnswer: (j['default'] ?? j['defaultAnswer']) as String? ?? '',
      );

  OrchJson toJson() => {'id': id, 'question': question, 'default': defaultAnswer};
}

/// 结构化提议的验证命令（支持新结构 `{id, label, argv, workspace}` 与旧字符串兼容）。
@immutable
class ProposedCheckCommand {
  const ProposedCheckCommand({
    required this.id,
    this.label = '',
    this.argv = const [],
    this.workspace,
    this.rawCommand = '',
  });

  final String id;
  final String label;
  final List<String> argv;
  final String? workspace;
  final String rawCommand;

  String get commandText => argv.isNotEmpty ? argv.join(' ') : rawCommand;
  String get displayLabel => label.isNotEmpty ? label : commandText;

  factory ProposedCheckCommand.fromDynamic(Object? raw, int index) {
    if (raw is Map) {
      final j = raw.cast<String, Object?>();
      final argv = _strList(j['argv']);
      final cmd = j['command'] as String? ?? argv.join(' ');
      return ProposedCheckCommand(
        id: j['id'] as String? ?? 'chk_${index + 1}',
        label: j['label'] as String? ?? '',
        argv: argv,
        workspace: j['workspace'] as String?,
        rawCommand: cmd,
      );
    }
    final text = raw?.toString() ?? '';
    return ProposedCheckCommand(
      id: 'legacy_${index + 1}',
      label: '',
      argv: const [],
      rawCommand: text,
    );
  }

  Object toJson() => argv.isNotEmpty
      ? {
          'id': id,
          'label': label,
          'argv': argv,
          'workspace': workspace,
        }
      : rawCommand;
}

/// 宿主预检后的结构化验证命令候选（`run.checkCandidates`，能力位 `orchestrator.checkIds`）。
@immutable
class CheckCandidate {
  const CheckCandidate({
    required this.id,
    this.label = '',
    this.argv = const [],
    this.workspace = '.',
    this.grantable = true,
    this.reason,
    this.granted = false,
  });

  final String id;
  final String label;
  final List<String> argv;
  final String workspace;
  final bool grantable;
  final String? reason;
  final bool granted;

  String get commandText => argv.join(' ');
  String get displayLabel => label.isNotEmpty ? label : commandText;

  factory CheckCandidate.fromJson(OrchJson j) => CheckCandidate(
        id: j['id'] as String? ?? '',
        label: j['label'] as String? ?? '',
        argv: _strList(j['argv']),
        workspace: j['workspace'] as String? ?? '.',
        grantable: j['grantable'] as bool? ?? true,
        reason: j['reason'] as String?,
        granted: j['granted'] as bool? ?? false,
      );

  OrchJson toJson() => {
        'id': id,
        'label': label,
        'argv': argv,
        'workspace': workspace,
        'grantable': grantable,
        'reason': reason,
        'granted': granted,
      };
}

/// 编译后估算的成员回合数区间（`RunSummary.estimate`）。
@immutable
class RunEstimate {
  const RunEstimate({required this.turnsMin, required this.turnsMax});
  final int turnsMin;
  final int turnsMax;

  String get rangeText => turnsMin == turnsMax ? '$turnsMin' : '$turnsMin–$turnsMax';

  factory RunEstimate.fromJson(OrchJson j) => RunEstimate(
        turnsMin: (j['turnsMin'] as num?)?.toInt() ?? 0,
        turnsMax: (j['turnsMax'] as num?)?.toInt() ?? 0,
      );

  OrchJson toJson() => {'turnsMin': turnsMin, 'turnsMax': turnsMax};
}

@immutable
class OrchestratorPlan {
  const OrchestratorPlan({
    this.version = 1,
    this.source = '',
    this.goal = '',
    this.deliverables = const [],
    this.doneWhen = const [],
    this.roles = const [],
    this.tasks = const [],
    this.channels = const [],
    this.cycle,
    this.reports = const [],
    this.checkpoints = const [],
    this.supervision = const PlanSupervision(),
    this.budget = const PlanBudget(),
    this.worktreeMode = WorktreeMode.auto,
    this.readOnlyObserve = false,
    this.proposedCheckCommands = const [],
    this.proposedCheckItems = const [],
    this.templateId,
    this.locks = const [],
    this.assumptions = const [],
    this.questions = const [],
  });

  final int version;
  final String source;
  final String goal;
  final List<String> deliverables;
  final List<PlanDoneCondition> doneWhen;
  final List<PlanRole> roles;
  final List<PlanTask> tasks;
  final List<PlanChannel> channels;
  final PlanCycle? cycle;
  final List<PlanReportRoute> reports;
  final List<PlanCheckpoint> checkpoints;
  final PlanSupervision supervision;
  final PlanBudget budget;
  final WorktreeMode worktreeMode;
  final bool readOnlyObserve;
  final List<String> proposedCheckCommands;
  final List<ProposedCheckCommand> proposedCheckItems;
  final String? templateId;
  final List<String> locks;
  final List<String> assumptions;
  final List<PlanQuestion> questions;

  /// 判断是否存在可能并发写入同一目录的任务对（用于按需展示隔离选项）。
  bool get hasOverlappingParallelWrites {
    final writes = tasks.where((t) => t.access == 'write').toList();
    if (writes.length < 2) return false;
    bool dependsTransitively(String a, String b) {
      final seen = <String>{};
      final stack = <String>[a];
      final byId = {for (final t in tasks) t.id: t};
      while (stack.isNotEmpty) {
        final cur = stack.removeLast();
        final task = byId[cur];
        if (task == null) continue;
        for (final dep in task.dependsOn) {
          if (dep == b) return true;
          if (seen.add(dep)) stack.add(dep);
        }
      }
      return false;
    }

    bool pathsOverlap(String? a, String? b) {
      final na = (a ?? '').trim().replaceAll('\\', '/').replaceAll(RegExp(r'^/+|/+$'), '');
      final nb = (b ?? '').trim().replaceAll('\\', '/').replaceAll(RegExp(r'^/+|/+$'), '');
      if (na.isEmpty || nb.isEmpty) return true;
      if (na == nb) return true;
      return na.startsWith('$nb/') || nb.startsWith('$na/');
    }

    for (var i = 0; i < writes.length; i++) {
      for (var j = i + 1; j < writes.length; j++) {
        final a = writes[i];
        final b = writes[j];
        if (!dependsTransitively(a.id, b.id) && !dependsTransitively(b.id, a.id) && pathsOverlap(a.workspace, b.workspace)) {
          return true;
        }
      }
    }
    return false;
  }

  /// 某任务是否包含用户明说锁定的字段。
  bool isTaskLocked(String taskId) => locks.any((l) => l == 'tasks.$taskId' || l.startsWith('tasks.$taskId.'));

  factory OrchestratorPlan.fromJson(OrchJson j) {
    final rawChecks = j['proposedCheckCommands'] ?? j['approvedCheckCommands'];
    final items = <ProposedCheckCommand>[];
    final strings = <String>[];
    if (rawChecks is List) {
      for (var i = 0; i < rawChecks.length; i++) {
        final item = ProposedCheckCommand.fromDynamic(rawChecks[i], i);
        items.add(item);
        if (item.commandText.isNotEmpty) strings.add(item.commandText);
      }
    }
    return OrchestratorPlan(
      version: (j['version'] as num?)?.toInt() ?? 1,
      source: j['source'] as String? ?? '',
      goal: j['goal'] as String? ?? '',
      deliverables: _strList(j['deliverables']),
      doneWhen: _mapList(j['doneWhen']).map(PlanDoneCondition.fromJson).toList(),
      roles: _mapList(j['roles']).map(PlanRole.fromJson).toList(),
      tasks: _mapList(j['tasks']).map(PlanTask.fromJson).toList(),
      channels: _mapList(j['channels']).map(PlanChannel.fromJson).toList(),
      cycle: j['cycle'] is Map ? PlanCycle.fromJson((j['cycle'] as Map).cast<String, Object?>()) : null,
      reports: _mapList(j['reports']).map(PlanReportRoute.fromJson).toList(),
      checkpoints: _mapList(j['checkpoints']).map(PlanCheckpoint.fromJson).toList(),
      supervision: j['supervision'] is Map
          ? PlanSupervision.fromJson((j['supervision'] as Map).cast<String, Object?>())
          : const PlanSupervision(),
      budget: j['budget'] is Map
          ? PlanBudget.fromJson((j['budget'] as Map).cast<String, Object?>())
          : const PlanBudget(),
      worktreeMode: WorktreeModeInfo.fromWire(j['worktreeMode']),
      readOnlyObserve: j['readOnlyObserve'] as bool? ?? false,
      proposedCheckCommands: strings,
      proposedCheckItems: items,
      templateId: j['templateId'] as String?,
      locks: _strList(j['locks']),
      assumptions: _strList(j['assumptions']),
      questions: _mapList(j['questions']).map(PlanQuestion.fromJson).toList(),
    );
  }

  OrchJson toJson() => {
        'version': version,
        'source': source,
        'goal': goal,
        'deliverables': deliverables,
        'doneWhen': [for (final c in doneWhen) c.toJson()],
        'roles': [for (final r in roles) r.toJson()],
        'tasks': [for (final t in tasks) t.toJson()],
        'channels': [for (final c in channels) c.toJson()],
        'cycle': cycle?.toJson(),
        'reports': [for (final r in reports) r.toJson()],
        'checkpoints': [for (final cp in checkpoints) cp.toJson()],
        'supervision': supervision.toJson(),
        'budget': budget.toJson(),
        'worktreeMode': worktreeMode.name,
        'readOnlyObserve': readOnlyObserve,
        'proposedCheckCommands': proposedCheckItems.isNotEmpty
            ? [for (final c in proposedCheckItems) c.toJson()]
            : proposedCheckCommands,
        'templateId': templateId,
        'locks': locks,
        'assumptions': assumptions,
        'questions': [for (final q in questions) q.toJson()],
      };
}

@immutable
class PlanPatchOp {
  const PlanPatchOp({required this.op, required this.path, this.value});
  final String op; // set | add | remove
  final String path;
  final Object? value;

  OrchJson toJson() => {
        'op': op,
        'path': path,
        if (op != 'remove') 'value': value,
      };
}

// ---------------------------------------------------------------------------
// 运行状态明细：任务、Worktree、交流、检查、迭代、待处理项、成本与日志
// ---------------------------------------------------------------------------

@immutable
class ApprovedCheckGrant {
  const ApprovedCheckGrant({
    required this.id,
    required this.argv,
    this.workspace = '',
    this.grantedAt,
  });
  final String id;
  final List<String> argv;
  final String workspace;
  final DateTime? grantedAt;

  String get commandText => argv.join(' ');

  factory ApprovedCheckGrant.fromJson(OrchJson j) => ApprovedCheckGrant(
        id: j['id'] as String? ?? '',
        argv: _strList(j['argv']),
        workspace: j['workspace'] as String? ?? '',
        grantedAt: _optTime(j['grantedAt']),
      );
}

@immutable
class RunIntegrationState {
  const RunIntegrationState({
    this.branch,
    this.commit,
    this.state = 'none',
    this.conflicts = const [],
  });
  final String? branch;
  final String? commit;
  final String state; // none | clean | conflict | published
  final List<String> conflicts;

  String get stateLabel => switch (state) {
        'clean' => '可合并',
        'conflict' => '有冲突',
        'published' => '已合入',
        _ => '未集成',
      };

  factory RunIntegrationState.fromJson(OrchJson j) => RunIntegrationState(
        branch: j['branch'] as String?,
        commit: j['commit'] as String?,
        state: j['state'] as String? ?? 'none',
        conflicts: _strList(j['conflicts']),
      );
}

@immutable
class TaskWorktreeInfo {
  const TaskWorktreeInfo({
    this.isolated = false,
    this.worktreeRoot,
    this.branch,
    this.baseCommit,
    this.headCommit,
    this.dirty = false,
    this.mergeState = 'none',
    this.conflicts = const [],
  });
  final bool isolated;
  final String? worktreeRoot;
  final String? branch;
  final String? baseCommit;
  final String? headCommit;
  final bool dirty;
  final String mergeState; // none | clean | merged | conflict
  final List<String> conflicts;

  static String mergeStateLabelOf(String s) => switch (s) {
        'clean' => '可合并',
        'merged' || 'published' => '已合入',
        'conflict' => '有冲突',
        'abandoned' => '已放弃',
        _ => '未合并',
      };

  String get mergeStateLabel => mergeStateLabelOf(mergeState);

  factory TaskWorktreeInfo.fromJson(OrchJson j) => TaskWorktreeInfo(
        isolated: j['isolated'] as bool? ?? false,
        worktreeRoot: j['worktreeRoot'] as String?,
        branch: j['branch'] as String?,
        baseCommit: j['baseCommit'] as String?,
        headCommit: j['headCommit'] as String?,
        dirty: j['dirty'] as bool? ?? false,
        mergeState: j['mergeState'] as String? ?? 'none',
        conflicts: _strList(j['conflicts']),
      );
}

@immutable
class TaskReportInfo {
  const TaskReportInfo({
    this.at,
    this.status = 'done',
    this.summary = '',
    this.artifacts = const [],
    this.risks = const [],
    this.needs = const [],
    this.failures,
    this.total,
    this.approved,
    this.evidenceStatus = 'unverified',
    this.evidenceWarnings = const [],
  });

  final DateTime? at;
  final String status;
  final String summary;
  final List<String> artifacts;
  final List<String> risks;
  final List<String> needs;
  final int? failures;
  final int? total;
  final bool? approved;
  final String evidenceStatus; // verified | warning | unverified
  final List<String> evidenceWarnings;

  String get evidenceStatusLabel => switch (evidenceStatus) {
        'verified' => '已核对',
        'warning' => '待补证据',
        _ => '未核对',
      };

  factory TaskReportInfo.fromJson(OrchJson j) => TaskReportInfo(
        at: _optTime(j['at']),
        status: j['status'] as String? ?? 'done',
        summary: j['summary'] as String? ?? '',
        artifacts: _strList(j['artifacts']),
        risks: _strList(j['risks']),
        needs: _strList(j['needs']),
        failures: (j['failures'] as num?)?.toInt(),
        total: (j['total'] as num?)?.toInt(),
        approved: j['approved'] as bool?,
        evidenceStatus: j['evidenceStatus'] as String? ?? 'unverified',
        evidenceWarnings: _strList(j['evidenceWarnings']),
      );
}

@immutable
class OrchestratorTaskRun {
  const OrchestratorTaskRun({
    required this.taskId,
    this.iteration = 1,
    this.attempt = 1,
    required this.ownerId,
    this.state = OrchTaskState.planned,
    this.startedAt,
    this.finishedAt,
    this.lastActivityAt,
    this.lastNudgeAt,
    this.nudges = 0,
    this.stallFlagged = false,
    this.turnKey,
    this.boardItemId,
    this.worktree,
    this.report,
  });

  final String taskId;
  final int iteration;
  final int attempt;
  final String ownerId;
  final OrchTaskState state;
  final DateTime? startedAt;
  final DateTime? finishedAt;
  final DateTime? lastActivityAt;
  final DateTime? lastNudgeAt;
  final int nudges;
  final bool stallFlagged;
  final String? turnKey;
  final String? boardItemId;
  final TaskWorktreeInfo? worktree;
  final TaskReportInfo? report;

  factory OrchestratorTaskRun.fromJson(OrchJson j) => OrchestratorTaskRun(
        taskId: (j['taskId'] ?? j['task']) as String? ?? '',
        iteration: (j['iteration'] as num?)?.toInt() ?? 1,
        attempt: (j['attempt'] as num?)?.toInt() ?? 1,
        ownerId: (j['ownerId'] ?? j['owner']) as String? ?? '',
        state: OrchTaskStateInfo.fromWire(j['state']),
        startedAt: _optTime(j['startedAt']),
        finishedAt: _optTime(j['finishedAt']),
        lastActivityAt: _optTime(j['lastActivityAt']),
        lastNudgeAt: _optTime(j['lastNudgeAt']),
        nudges: (j['nudges'] as num?)?.toInt() ?? 0,
        stallFlagged: j['stallFlagged'] as bool? ?? false,
        turnKey: j['turnKey'] as String?,
        boardItemId: j['boardItemId'] as String?,
        worktree: j['worktree'] is Map ? TaskWorktreeInfo.fromJson((j['worktree'] as Map).cast<String, Object?>()) : null,
        report: j['report'] is Map ? TaskReportInfo.fromJson((j['report'] as Map).cast<String, Object?>()) : null,
      );
}

@immutable
class OrchestratorChannelState {
  const OrchestratorChannelState({
    required this.id,
    this.members = const [],
    this.rounds,
    this.effectiveLimit = 8,
    this.scope = 'perIteration',
    this.usedMessages = 0,
    this.usedRounds = 0,
    this.unreadByMember = const {},
    this.purpose = '',
  });
  final String id;
  final List<String> members;
  final int? rounds;
  final int effectiveLimit;
  final String scope;
  final int usedMessages;
  final int usedRounds;
  final Map<String, int> unreadByMember;
  final String purpose;

  bool get exhausted => usedRounds >= effectiveLimit && usedMessages >= effectiveLimit * (members.length < 2 ? 2 : members.length);

  factory OrchestratorChannelState.fromJson(OrchJson j) => OrchestratorChannelState(
        id: j['id'] as String? ?? '',
        members: _strList(j['members']),
        rounds: (j['rounds'] as num?)?.toInt(),
        effectiveLimit: (j['effectiveLimit'] as num?)?.toInt() ?? ((j['rounds'] as num?)?.toInt() ?? 8),
        scope: j['scope'] as String? ?? 'perIteration',
        usedMessages: (j['usedMessages'] as num?)?.toInt() ?? 0,
        usedRounds: (j['usedRounds'] as num?)?.toInt() ?? 0,
        unreadByMember: (j['unreadByMember'] as Map?)?.map(
              (k, v) => MapEntry(k.toString(), (v as num?)?.toInt() ?? 0),
            ) ??
            const {},
        purpose: j['purpose'] as String? ?? '',
      );
}

@immutable
class OrchestratorDiscussion {
  const OrchestratorDiscussion({
    required this.id,
    required this.topic,
    this.members = const [],
    this.roundsLimit = 2,
    this.usedRounds = 0,
    this.state = 'active',
    this.summary = '',
  });
  final String id;
  final String topic;
  final List<String> members;
  final int roundsLimit;
  final int usedRounds;
  final String state;
  final String summary;

  factory OrchestratorDiscussion.fromJson(OrchJson j) => OrchestratorDiscussion(
        id: j['id'] as String? ?? '',
        topic: j['topic'] as String? ?? '',
        members: _strList(j['members']),
        roundsLimit: (j['roundsLimit'] as num?)?.toInt() ?? 2,
        usedRounds: (j['usedRounds'] as num?)?.toInt() ?? 0,
        state: j['state'] as String? ?? 'active',
        summary: j['summary'] as String? ?? '',
      );
}

@immutable
class OrchestratorCheckResult {
  const OrchestratorCheckResult({
    required this.id,
    this.iteration = 1,
    this.argv = const [],
    this.command = '',
    this.workspace,
    this.preApproved = false,
    this.exitCode = 0,
    this.passed = true,
    this.summary = '',
    this.outputExcerpt = '',
    this.at,
  });
  final String id;
  final int iteration;
  final List<String> argv;
  final String command;
  final String? workspace;
  final bool preApproved;
  final int exitCode;
  final bool passed;
  final String summary;
  final String outputExcerpt;
  final DateTime? at;

  factory OrchestratorCheckResult.fromJson(OrchJson j) => OrchestratorCheckResult(
        id: j['id'] as String? ?? '',
        iteration: (j['iteration'] as num?)?.toInt() ?? 1,
        argv: _strList(j['argv']),
        command: j['command'] as String? ?? _strList(j['argv']).join(' '),
        workspace: j['workspace'] as String?,
        preApproved: j['preApproved'] as bool? ?? false,
        exitCode: (j['exitCode'] as num?)?.toInt() ?? 0,
        passed: j['passed'] as bool? ?? ((j['exitCode'] as num?)?.toInt() == 0),
        summary: j['summary'] as String? ?? '',
        outputExcerpt: j['outputExcerpt'] as String? ?? '',
        at: _optTime(j['at']),
      );
}

@immutable
class OrchestratorIterationSummary {
  const OrchestratorIterationSummary({
    required this.iteration,
    this.startedAt,
    this.finishedAt,
    this.testsPassed,
    this.testsFailed,
    this.testsTotal,
    this.reviewerId,
    this.approved,
    this.reviewSummary = '',
  });
  final int iteration;
  final DateTime? startedAt;
  final DateTime? finishedAt;
  final int? testsPassed;
  final int? testsFailed;
  final int? testsTotal;
  final String? reviewerId;
  final bool? approved;
  final String reviewSummary;

  factory OrchestratorIterationSummary.fromJson(OrchJson j) => OrchestratorIterationSummary(
        iteration: (j['iteration'] as num?)?.toInt() ?? 1,
        startedAt: _optTime(j['startedAt']),
        finishedAt: _optTime(j['finishedAt']),
        testsPassed: (j['testsPassed'] as num?)?.toInt(),
        testsFailed: (j['testsFailed'] as num?)?.toInt(),
        testsTotal: (j['testsTotal'] as num?)?.toInt(),
        reviewerId: j['reviewerId'] as String?,
        approved: j['approved'] as bool?,
        reviewSummary: j['reviewSummary'] as String? ?? '',
      );
}

@immutable
class RunUserItem {
  const RunUserItem({
    required this.id,
    required this.kind,
    this.title = '',
    this.question = '',
    this.options = const [],
    this.blocking = false,
    this.resolved = false,
    this.answer,
    this.metadata = const {},
    this.createdAt,
    this.resolvedAt,
  });

  final String id;
  final String kind;
  final String title;
  final String question;
  final List<String> options;
  final bool blocking;
  final bool resolved;
  final String? answer;
  final OrchJson metadata;
  final DateTime? createdAt;
  final DateTime? resolvedAt;

  String get kindLabel => switch (kind) {
        'plan_confirm' => '待确认开工',
        'question' || 'ask_user' => '等待你的决定',
        'checkpoint' => '阶段检查点',
        'plan_proposal' => '锁定改动提议',
        'budget_exhausted' || 'budget' => '预算已用完',
        'iteration_exhausted' || 'iteration_limit' => '已达迭代上限',
        'task_escalated' || 'stall' => '任务卡顿升级',
        'worktree_conflict' => '分支合并冲突',
        'approval_waiting' => '审批等待提醒',
        'compile_error' => '拟定安排失败',
        'habit_suggestion' => '习惯沉淀建议',
        _ => '待你处理',
      };

  factory RunUserItem.fromJson(OrchJson j) => RunUserItem(
        id: j['id'] as String? ?? '',
        kind: j['kind'] as String? ?? 'question',
        title: j['title'] as String? ?? '',
        question: j['question'] as String? ?? '',
        options: _strList(j['options']),
        blocking: j['blocking'] as bool? ?? false,
        resolved: j['resolved'] as bool? ?? false,
        answer: j['answer']?.toString(),
        metadata: (j['metadata'] as Map?)?.cast<String, Object?>() ?? const {},
        createdAt: _optTime(j['createdAt']),
        resolvedAt: _optTime(j['resolvedAt']),
      );
}

@immutable
class RunNote {
  const RunNote({required this.id, this.at, required this.text});
  final String id;
  final DateTime? at;
  final String text;

  factory RunNote.fromJson(OrchJson j) => RunNote(
        id: j['id'] as String? ?? '',
        at: _optTime(j['at']),
        text: j['text'] as String? ?? '',
      );
}

@immutable
class RunBudgetState {
  const RunBudgetState({
    this.turnsUsed = 0,
    this.maxTurns = 40,
    this.conductorTurns = 0,
    this.elapsedMinutes = 0,
    this.maxMinutes = 300,
    this.maxParallel = 3,
    this.warningIssued = false,
  });

  final int turnsUsed;
  final int maxTurns;
  final int conductorTurns;
  final int elapsedMinutes;
  final int maxMinutes;
  final int maxParallel;
  final bool warningIssued;

  double get turnsRatio => maxTurns > 0 ? (turnsUsed / maxTurns).clamp(0.0, 1.0) : 0;
  double get minutesRatio => maxMinutes > 0 ? (elapsedMinutes / maxMinutes).clamp(0.0, 1.0) : 0;

  factory RunBudgetState.fromJson(OrchJson j) => RunBudgetState(
        turnsUsed: (j['turnsUsed'] as num?)?.toInt() ?? 0,
        maxTurns: (j['maxTurns'] as num?)?.toInt() ?? 40,
        conductorTurns: (j['conductorTurns'] as num?)?.toInt() ?? 0,
        elapsedMinutes: (j['elapsedMinutes'] as num?)?.toInt() ?? 0,
        maxMinutes: (j['maxMinutes'] as num?)?.toInt() ?? 300,
        maxParallel: (j['maxParallel'] as num?)?.toInt() ?? 3,
        warningIssued: j['warningIssued'] as bool? ?? false,
      );
}

@immutable
class RunUsageMember {
  const RunUsageMember({
    required this.memberId,
    this.actorRole = 'member',
    this.model = '',
    this.turns = 0,
    this.measuredTurns = 0,
    this.durationMs = 0,
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.totalTokens = 0,
    this.cachedInputTokens = 0,
    this.reasoningOutputTokens = 0,
    this.estimatedUsd,
  });

  final String memberId;
  final String actorRole;
  final String model;
  final int turns;
  final int measuredTurns;
  final int durationMs;
  final int inputTokens;
  final int outputTokens;
  final int totalTokens;
  final int cachedInputTokens;
  final int reasoningOutputTokens;
  final double? estimatedUsd;

  factory RunUsageMember.fromJson(OrchJson j) => RunUsageMember(
        memberId: j['memberId'] as String? ?? '',
        actorRole: j['actorRole'] as String? ?? 'member',
        model: j['model'] as String? ?? '',
        turns: (j['turns'] as num?)?.toInt() ?? 0,
        measuredTurns: (j['measuredTurns'] as num?)?.toInt() ?? 0,
        durationMs: (j['durationMs'] as num?)?.toInt() ?? 0,
        inputTokens: (j['inputTokens'] as num?)?.toInt() ?? 0,
        outputTokens: (j['outputTokens'] as num?)?.toInt() ?? 0,
        totalTokens: (j['totalTokens'] as num?)?.toInt() ?? 0,
        cachedInputTokens: (j['cachedInputTokens'] as num?)?.toInt() ?? 0,
        reasoningOutputTokens: (j['reasoningOutputTokens'] as num?)?.toInt() ?? 0,
        estimatedUsd: (j['estimatedUsd'] as num?)?.toDouble(),
      );
}

@immutable
class RunUsageTask {
  const RunUsageTask({
    required this.taskId,
    this.iteration = 1,
    this.ownerId = '',
    this.turns = 0,
    this.measuredTurns = 0,
    this.durationMs = 0,
    this.totalTokens = 0,
    this.estimatedUsd,
  });
  final String taskId;
  final int iteration;
  final String ownerId;
  final int turns;
  final int measuredTurns;
  final int durationMs;
  final int totalTokens;
  final double? estimatedUsd;

  factory RunUsageTask.fromJson(OrchJson j) => RunUsageTask(
        taskId: j['taskId'] as String? ?? '',
        iteration: (j['iteration'] as num?)?.toInt() ?? 1,
        ownerId: j['ownerId'] as String? ?? '',
        turns: (j['turns'] as num?)?.toInt() ?? 0,
        measuredTurns: (j['measuredTurns'] as num?)?.toInt() ?? 0,
        durationMs: (j['durationMs'] as num?)?.toInt() ?? 0,
        totalTokens: (j['totalTokens'] as num?)?.toInt() ?? 0,
        estimatedUsd: (j['estimatedUsd'] as num?)?.toDouble(),
      );
}

@immutable
class RunUsageIteration {
  const RunUsageIteration({
    required this.iteration,
    this.turns = 0,
    this.measuredTurns = 0,
    this.conductorTurns = 0,
    this.durationMs = 0,
    this.totalTokens = 0,
    this.estimatedUsd,
  });
  final int iteration;
  final int turns;
  final int measuredTurns;
  final int conductorTurns;
  final int durationMs;
  final int totalTokens;
  final double? estimatedUsd;

  factory RunUsageIteration.fromJson(OrchJson j) => RunUsageIteration(
        iteration: (j['iteration'] as num?)?.toInt() ?? 1,
        turns: (j['turns'] as num?)?.toInt() ?? 0,
        measuredTurns: (j['measuredTurns'] as num?)?.toInt() ?? 0,
        conductorTurns: (j['conductorTurns'] as num?)?.toInt() ?? 0,
        durationMs: (j['durationMs'] as num?)?.toInt() ?? 0,
        totalTokens: (j['totalTokens'] as num?)?.toInt() ?? 0,
        estimatedUsd: (j['estimatedUsd'] as num?)?.toDouble(),
      );
}

@immutable
class RunUsageReport {
  const RunUsageReport({
    this.turns = 0,
    this.measuredTurns = 0,
    this.conductorTurns = 0,
    this.totalTokens = 0,
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.cachedInputTokens = 0,
    this.reasoningOutputTokens = 0,
    this.durationMs = 0,
    this.estimatedUsd,
    this.byMember = const [],
    this.byTask = const [],
    this.byIteration = const [],
  });

  final int turns;
  final int measuredTurns;
  final int conductorTurns;
  final int totalTokens;
  final int inputTokens;
  final int outputTokens;
  final int cachedInputTokens;
  final int reasoningOutputTokens;
  final int durationMs;
  final double? estimatedUsd;
  final List<RunUsageMember> byMember;
  final List<RunUsageTask> byTask;
  final List<RunUsageIteration> byIteration;

  factory RunUsageReport.fromJson(OrchJson j) => RunUsageReport(
        turns: (j['turns'] as num?)?.toInt() ?? 0,
        measuredTurns: (j['measuredTurns'] as num?)?.toInt() ?? 0,
        conductorTurns: (j['conductorTurns'] as num?)?.toInt() ?? 0,
        totalTokens: (j['totalTokens'] as num?)?.toInt() ?? 0,
        inputTokens: (j['inputTokens'] as num?)?.toInt() ?? 0,
        outputTokens: (j['outputTokens'] as num?)?.toInt() ?? 0,
        cachedInputTokens: (j['cachedInputTokens'] as num?)?.toInt() ?? 0,
        reasoningOutputTokens: (j['reasoningOutputTokens'] as num?)?.toInt() ?? 0,
        durationMs: (j['durationMs'] as num?)?.toInt() ?? 0,
        estimatedUsd: (j['estimatedUsd'] as num?)?.toDouble(),
        byMember: _mapList(j['byMember']).map(RunUsageMember.fromJson).toList(),
        byTask: _mapList(j['byTask']).map(RunUsageTask.fromJson).toList(),
        byIteration: _mapList(j['byIteration']).map(RunUsageIteration.fromJson).toList(),
      );
}

// ---------------------------------------------------------------------------
// RunSummary（Snapshot v2 与列表轻量摘要）与 OrchestratorRun（完整对象）
// ---------------------------------------------------------------------------

@immutable
class RunSummary {
  const RunSummary({
    required this.id,
    required this.roomId,
    required this.title,
    this.state = RunState.draft,
    this.observeOnly = false,
    this.iteration = 1,
    this.maxIterations = 3,
    this.planVersion = 1,
    this.activeTaskCount = 0,
    this.doneTaskCount = 0,
    this.totalTaskCount = 0,
    this.pendingUserItemCount = 0,
    this.turnsUsed = 0,
    this.maxTurns = 40,
    this.estimate,
    this.elapsedMinutes = 0,
    this.maxMinutes = 300,
    this.totalTokens = 0,
    this.estimatedUsd,
    this.rootMessageId,
    this.planCardMessageId,
    required this.createdAt,
    required this.updatedAt,
    this.finishedAt,
    this.revision = 1,
    this.etag = '',
  });

  final String id;
  final String roomId;
  final String title;
  final RunState state;
  final bool observeOnly;
  final int iteration;
  final int maxIterations;
  final int planVersion;
  final int activeTaskCount;
  final int doneTaskCount;
  final int totalTaskCount;
  final int pendingUserItemCount;
  final int turnsUsed;
  final int maxTurns;
  final RunEstimate? estimate;
  final int elapsedMinutes;
  final int maxMinutes;
  final int totalTokens;
  final double? estimatedUsd;
  final String? rootMessageId;
  final String? planCardMessageId;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? finishedAt;
  final int revision;
  final String etag;

  factory RunSummary.fromJson(OrchJson j) => RunSummary(
        id: j['id'] as String? ?? '',
        roomId: j['roomId'] as String? ?? '',
        title: j['title'] as String? ?? '圆桌指挥',
        state: RunStateInfo.fromWire(j['state']),
        observeOnly: j['observeOnly'] as bool? ?? false,
        iteration: (j['iteration'] as num?)?.toInt() ?? 1,
        maxIterations: (j['maxIterations'] as num?)?.toInt() ?? 3,
        planVersion: (j['planVersion'] as num?)?.toInt() ?? 1,
        activeTaskCount: (j['activeTaskCount'] as num?)?.toInt() ?? 0,
        doneTaskCount: (j['doneTaskCount'] as num?)?.toInt() ?? 0,
        totalTaskCount: (j['totalTaskCount'] as num?)?.toInt() ?? 0,
        pendingUserItemCount: (j['pendingUserItemCount'] as num?)?.toInt() ?? 0,
        turnsUsed: (j['turnsUsed'] as num?)?.toInt() ?? 0,
        maxTurns: (j['maxTurns'] as num?)?.toInt() ?? 40,
        estimate: j['estimate'] is Map ? RunEstimate.fromJson((j['estimate'] as Map).cast<String, Object?>()) : null,
        elapsedMinutes: (j['elapsedMinutes'] as num?)?.toInt() ?? 0,
        maxMinutes: (j['maxMinutes'] as num?)?.toInt() ?? 300,
        totalTokens: (j['totalTokens'] as num?)?.toInt() ?? 0,
        estimatedUsd: (j['estimatedUsd'] as num?)?.toDouble(),
        rootMessageId: j['rootMessageId'] as String?,
        planCardMessageId: j['planCardMessageId'] as String?,
        createdAt: _reqTime(j['createdAt']),
        updatedAt: _reqTime(j['updatedAt']),
        finishedAt: _optTime(j['finishedAt']),
        revision: (j['revision'] as num?)?.toInt() ?? 1,
        etag: j['etag'] as String? ?? '"run-${(j['revision'] as num?)?.toInt() ?? 1}"',
      );
}

@immutable
class OrchestratorRun {
  const OrchestratorRun({
    required this.id,
    required this.roomId,
    required this.title,
    this.state = RunState.draft,
    this.observeOnly = false,
    this.iteration = 1,
    this.maxIterations = 3,
    this.planVersion = 1,
    this.planEtag = '"plan-1"',
    this.rootMessageId,
    this.planCardMessageId,
    this.plan,
    this.estimate,
    this.checkCandidates = const [],
    this.approvedCheckGrants = const [],
    this.integration = const RunIntegrationState(),
    this.tasks = const [],
    this.channels = const [],
    this.discussions = const [],
    this.checks = const [],
    this.iterations = const [],
    this.userItems = const [],
    this.notes = const [],
    this.budget = const RunBudgetState(),
    this.usage = const RunUsageReport(),
    this.summary,
    this.memorySyncState = 'none',
    required this.createdAt,
    required this.updatedAt,
    this.finishedAt,
    this.revision = 1,
    this.etag = '"run-1"',
  });

  final String id;
  final String roomId;
  final String title;
  final RunState state;
  final bool observeOnly;
  final int iteration;
  final int maxIterations;
  final int planVersion;
  final String planEtag;
  final String? rootMessageId;
  final String? planCardMessageId;
  final OrchestratorPlan? plan;
  final RunEstimate? estimate;
  final List<CheckCandidate> checkCandidates;
  final List<ApprovedCheckGrant> approvedCheckGrants;
  final RunIntegrationState integration;
  final List<OrchestratorTaskRun> tasks;
  final List<OrchestratorChannelState> channels;
  final List<OrchestratorDiscussion> discussions;
  final List<OrchestratorCheckResult> checks;
  final List<OrchestratorIterationSummary> iterations;
  final List<RunUserItem> userItems;
  final List<RunNote> notes;
  final RunBudgetState budget;
  final RunUsageReport usage;
  final String? summary;
  final String memorySyncState;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? finishedAt;
  final int revision;
  final String etag;

  List<RunUserItem> get pendingUserItems => userItems.where((u) => !u.resolved).toList();
  bool get hasIsolatedWorktrees =>
      tasks.any((t) => t.worktree?.isolated == true) ||
      integration.state == 'conflict' ||
      integration.state == 'clean' ||
      integration.state == 'published';

  String get memorySyncLabel => switch (memorySyncState) {
        'proposed' => '已生成记忆提案',
        'synced' => '已写入圆桌记忆',
        _ => '未同步',
      };

  /// 返回指定迭代下每个计划任务的最新尝试记录。
  Map<String, OrchestratorTaskRun> tasksForIteration(int iter) {
    final byId = <String, OrchestratorTaskRun>{};
    final planTasks = {for (final t in plan?.tasks ?? const <PlanTask>[]) t.id: t};
    for (final tr in tasks) {
      final inCycle = planTasks[tr.taskId]?.inCycle ?? false;
      final targetIter = inCycle ? iter : 1;
      if (tr.iteration != targetIter) continue;
      final prev = byId[tr.taskId];
      if (prev == null || tr.attempt >= prev.attempt) {
        byId[tr.taskId] = tr;
      }
    }
    return byId;
  }

  RunSummary toSummary() {
    final cur = tasksForIteration(iteration).values;
    return RunSummary(
      id: id,
      roomId: roomId,
      title: title,
      state: state,
      observeOnly: observeOnly,
      iteration: iteration,
      maxIterations: maxIterations,
      planVersion: planVersion,
      activeTaskCount: cur.where((t) => t.state == OrchTaskState.working).length,
      doneTaskCount: cur.where((t) => t.state == OrchTaskState.done).length,
      totalTaskCount: plan?.tasks.length ?? cur.length,
      pendingUserItemCount: pendingUserItems.length,
      turnsUsed: budget.turnsUsed,
      maxTurns: budget.maxTurns,
      estimate: estimate,
      elapsedMinutes: budget.elapsedMinutes,
      maxMinutes: budget.maxMinutes,
      totalTokens: usage.totalTokens,
      estimatedUsd: usage.estimatedUsd,
      rootMessageId: rootMessageId,
      planCardMessageId: planCardMessageId,
      createdAt: createdAt,
      updatedAt: updatedAt,
      finishedAt: finishedAt,
      revision: revision,
      etag: etag,
    );
  }

  OrchestratorRun copyWith({
    String? title,
    RunState? state,
    bool? observeOnly,
    int? iteration,
    int? maxIterations,
    int? planVersion,
    String? planEtag,
    String? planCardMessageId,
    OrchestratorPlan? plan,
    RunEstimate? estimate,
    List<CheckCandidate>? checkCandidates,
    List<ApprovedCheckGrant>? approvedCheckGrants,
    RunIntegrationState? integration,
    List<OrchestratorTaskRun>? tasks,
    List<OrchestratorChannelState>? channels,
    List<OrchestratorDiscussion>? discussions,
    List<OrchestratorCheckResult>? checks,
    List<OrchestratorIterationSummary>? iterations,
    List<RunUserItem>? userItems,
    List<RunNote>? notes,
    RunBudgetState? budget,
    RunUsageReport? usage,
    String? summary,
    String? memorySyncState,
    DateTime? updatedAt,
    DateTime? finishedAt,
    int? revision,
    String? etag,
  }) =>
      OrchestratorRun(
        id: id,
        roomId: roomId,
        title: title ?? this.title,
        state: state ?? this.state,
        observeOnly: observeOnly ?? this.observeOnly,
        iteration: iteration ?? this.iteration,
        maxIterations: maxIterations ?? this.maxIterations,
        planVersion: planVersion ?? this.planVersion,
        planEtag: planEtag ?? this.planEtag,
        rootMessageId: rootMessageId,
        planCardMessageId: planCardMessageId ?? this.planCardMessageId,
        plan: plan ?? this.plan,
        estimate: estimate ?? this.estimate,
        checkCandidates: checkCandidates ?? this.checkCandidates,
        approvedCheckGrants: approvedCheckGrants ?? this.approvedCheckGrants,
        integration: integration ?? this.integration,
        tasks: tasks ?? this.tasks,
        channels: channels ?? this.channels,
        discussions: discussions ?? this.discussions,
        checks: checks ?? this.checks,
        iterations: iterations ?? this.iterations,
        userItems: userItems ?? this.userItems,
        notes: notes ?? this.notes,
        budget: budget ?? this.budget,
        usage: usage ?? this.usage,
        summary: summary ?? this.summary,
        memorySyncState: memorySyncState ?? this.memorySyncState,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
        finishedAt: finishedAt ?? this.finishedAt,
        revision: revision ?? this.revision,
        etag: etag ?? this.etag,
      );

  factory OrchestratorRun.fromJson(OrchJson j) {
    final rev = (j['revision'] as num?)?.toInt() ?? 1;
    final pVer = (j['planVersion'] as num?)?.toInt() ??
        ((j['plan'] is Map ? (j['plan'] as Map)['version'] as num? : null)?.toInt() ?? 1);
    return OrchestratorRun(
      id: j['id'] as String? ?? '',
      roomId: j['roomId'] as String? ?? '',
      title: j['title'] as String? ?? '圆桌指挥',
      state: RunStateInfo.fromWire(j['state']),
      observeOnly: j['observeOnly'] as bool? ?? false,
      iteration: (j['iteration'] as num?)?.toInt() ?? 1,
      maxIterations: (j['maxIterations'] as num?)?.toInt() ?? 3,
      planVersion: pVer,
      planEtag: j['planEtag'] as String? ?? '"plan-$pVer"',
      rootMessageId: j['rootMessageId'] as String?,
      planCardMessageId: j['planCardMessageId'] as String?,
      plan: j['plan'] is Map ? OrchestratorPlan.fromJson((j['plan'] as Map).cast<String, Object?>()) : null,
      estimate: j['estimate'] is Map ? RunEstimate.fromJson((j['estimate'] as Map).cast<String, Object?>()) : null,
      checkCandidates: _mapList(j['checkCandidates']).map(CheckCandidate.fromJson).toList(),
      approvedCheckGrants: _mapList(j['approvedCheckGrants']).map(ApprovedCheckGrant.fromJson).toList(),
      integration: j['integration'] is Map
          ? RunIntegrationState.fromJson((j['integration'] as Map).cast<String, Object?>())
          : const RunIntegrationState(),
      tasks: _mapList(j['tasks']).map(OrchestratorTaskRun.fromJson).toList(),
      channels: _mapList(j['channels']).map(OrchestratorChannelState.fromJson).toList(),
      discussions: _mapList(j['discussions']).map(OrchestratorDiscussion.fromJson).toList(),
      checks: _mapList(j['checks']).map(OrchestratorCheckResult.fromJson).toList(),
      iterations: _mapList(j['iterations']).map(OrchestratorIterationSummary.fromJson).toList(),
      userItems: _mapList(j['userItems']).map(RunUserItem.fromJson).toList(),
      notes: _mapList(j['notes']).map(RunNote.fromJson).toList(),
      budget: j['budget'] is Map
          ? RunBudgetState.fromJson((j['budget'] as Map).cast<String, Object?>())
          : const RunBudgetState(),
      usage: j['usage'] is Map
          ? RunUsageReport.fromJson((j['usage'] as Map).cast<String, Object?>())
          : const RunUsageReport(),
      summary: j['summary'] as String?,
      memorySyncState: j['memorySyncState'] as String? ?? 'none',
      createdAt: _reqTime(j['createdAt']),
      updatedAt: _reqTime(j['updatedAt']),
      finishedAt: _optTime(j['finishedAt']),
      revision: rev,
      etag: j['etag'] as String? ?? '"run-$rev"',
    );
  }
}

// ---------------------------------------------------------------------------
// 调度日志、分工习惯、沉淀建议、常用安排模板与 Worktree 批操作回执
// ---------------------------------------------------------------------------

@immutable
class RunLogEntry {
  const RunLogEntry({
    required this.seq,
    required this.id,
    required this.runId,
    required this.at,
    required this.actor,
    required this.kind,
    required this.title,
    this.detail = '',
    this.digest,
    this.tool,
    this.toolArgs,
    this.model,
    this.iteration,
    this.taskId,
  });

  final int seq;
  final String id;
  final String runId;
  final DateTime at;
  final String actor;
  final String kind;
  final String title;
  final String detail;
  final String? digest;
  final String? tool;
  final OrchJson? toolArgs;
  final String? model;
  final int? iteration;
  final String? taskId;

  String get kindLabel => switch (kind) {
        'wakeup' => '指挥唤醒',
        'tool_call' => '工具调度',
        'user_action' => '用户操作',
        'note' => '工作笔记',
        'check' => '验证检查',
        'error' => '异常记录',
        _ => '宿主事件',
      };

  factory RunLogEntry.fromJson(OrchJson j) => RunLogEntry(
        seq: (j['seq'] as num?)?.toInt() ?? 0,
        id: j['id'] as String? ?? '',
        runId: j['runId'] as String? ?? '',
        at: _reqTime(j['at']),
        actor: j['actor'] as String? ?? 'conductor',
        kind: j['kind'] as String? ?? 'system',
        title: j['title'] as String? ?? '',
        detail: j['detail'] as String? ?? '',
        digest: j['digest'] as String?,
        tool: j['tool'] as String?,
        toolArgs: (j['toolArgs'] as Map?)?.cast<String, Object?>(),
        model: j['model'] as String?,
        iteration: (j['iteration'] as num?)?.toInt(),
        taskId: j['taskId'] as String?,
      );
}

@immutable
class OrchestratorHabits {
  const OrchestratorHabits({
    this.scope = 'host',
    this.roomId,
    this.markdown = '',
    this.revision = 1,
    this.etag = '"habits-1"',
    this.updatedAt,
  });
  final String scope;
  final String? roomId;
  final String markdown;
  final int revision;
  final String etag;
  final DateTime? updatedAt;

  factory OrchestratorHabits.fromJson(OrchJson j) => OrchestratorHabits(
        scope: j['scope'] as String? ?? 'host',
        roomId: j['roomId'] as String?,
        markdown: j['markdown'] as String? ?? '',
        revision: (j['revision'] as num?)?.toInt() ?? 1,
        etag: j['etag'] as String? ?? '"habits-1"',
        updatedAt: _optTime(j['updatedAt']),
      );
}

@immutable
class HabitSuggestion {
  const HabitSuggestion({
    required this.id,
    required this.runId,
    this.roomId,
    this.scope = 'host',
    required this.proposedText,
    this.reason = '',
    this.state = 'pending',
    this.createdAt,
  });
  final String id;
  final String runId;
  final String? roomId;
  final String scope;
  final String proposedText;
  final String reason;
  final String state;
  final DateTime? createdAt;

  factory HabitSuggestion.fromJson(OrchJson j) => HabitSuggestion(
        id: j['id'] as String? ?? '',
        runId: j['runId'] as String? ?? '',
        roomId: j['roomId'] as String?,
        scope: j['scope'] as String? ?? 'host',
        proposedText: j['proposedText'] as String? ?? '',
        reason: j['reason'] as String? ?? '',
        state: j['state'] as String? ?? 'pending',
        createdAt: _optTime(j['createdAt']),
      );
}

@immutable
class OrchestratorTemplate {
  const OrchestratorTemplate({
    required this.id,
    required this.name,
    this.description = '',
    this.roomId,
    this.sourceRunId,
    this.planSkeleton = const {},
    this.tags = const [],
    this.useCount = 0,
    this.revision = 1,
    this.etag = '"tpl-1"',
    this.createdAt,
    this.updatedAt,
  });
  final String id;
  final String name;
  final String description;
  final String? roomId;
  final String? sourceRunId;
  final OrchJson planSkeleton;
  final List<String> tags;
  final int useCount;
  final int revision;
  final String etag;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  factory OrchestratorTemplate.fromJson(OrchJson j) => OrchestratorTemplate(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        description: j['description'] as String? ?? '',
        roomId: j['roomId'] as String?,
        sourceRunId: j['sourceRunId'] as String?,
        planSkeleton: (j['planSkeleton'] as Map?)?.cast<String, Object?>() ?? const {},
        tags: _strList(j['tags']),
        useCount: (j['useCount'] as num?)?.toInt() ?? 0,
        revision: (j['revision'] as num?)?.toInt() ?? 1,
        etag: j['etag'] as String? ?? '"tpl-1"',
        createdAt: _optTime(j['createdAt']),
        updatedAt: _optTime(j['updatedAt']),
      );
}

@immutable
class RunWorktreeMemberResult {
  const RunWorktreeMemberResult({
    required this.memberId,
    this.branch = '',
    this.ok = true,
    this.state = 'clean',
    this.dirty = false,
    this.conflicts = const [],
    this.error,
  });
  final String memberId;
  final String branch;
  final bool ok;
  final String state;
  final bool dirty;
  final List<String> conflicts;
  final String? error;

  factory RunWorktreeMemberResult.fromJson(OrchJson j) => RunWorktreeMemberResult(
        memberId: j['memberId'] as String? ?? '',
        branch: j['branch'] as String? ?? '',
        ok: j['ok'] as bool? ?? true,
        state: j['state'] as String? ?? 'clean',
        dirty: j['dirty'] as bool? ?? false,
        conflicts: _strList(j['conflicts']),
        error: j['error'] as String?,
      );
}

@immutable
class RunWorktreeMergeReceipt {
  const RunWorktreeMergeReceipt({
    required this.run,
    this.target = 'integration',
    this.integrationCommit,
    this.results = const [],
  });
  final OrchestratorRun run;
  final String target;
  final String? integrationCommit;
  final List<RunWorktreeMemberResult> results;

  factory RunWorktreeMergeReceipt.fromJson(OrchJson j) => RunWorktreeMergeReceipt(
        run: OrchestratorRun.fromJson((j['run'] as Map? ?? const {}).cast<String, Object?>()),
        target: j['target'] as String? ?? 'integration',
        integrationCommit: j['integrationCommit'] as String?,
        results: _mapList(j['results']).map(RunWorktreeMemberResult.fromJson).toList(),
      );
}

@immutable
class RunsPage {
  const RunsPage({required this.runs, this.nextBefore});
  final List<RunSummary> runs;
  final String? nextBefore;
}

@immutable
class RunLogsPage {
  const RunLogsPage({required this.logs, this.nextBeforeSeq});
  final List<RunLogEntry> logs;
  final int? nextBeforeSeq;
}
