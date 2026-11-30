import 'package:flutter/foundation.dart';

import 'models.dart';

// ---------------------------------------------------------------------------
// 圆桌讨论协议（立论 → 质询 → 答辩 → 裁决），见仓库根目录 DISCUSSION_DESIGN.md。
// 宿主声明能力 discussion.debate 时，讨论模式发送 discussion 参数开启；任务里带 protocol=debate 与 debate 状态，
// 每条讨论回复的 meta.debate 记录它在讨论里的角色（立场、质询了谁、回应了哪条争点）。
// ---------------------------------------------------------------------------

List<String> _strs(Object? v) => v is List ? v.map((e) => e.toString()).toList() : const [];
List<Json> _objs(Object? v) => v is List ? v.whereType<Map>().map((e) => e.cast<String, Object?>()).toList() : const [];
Json? _obj(Object? v) => v is Map ? v.cast<String, Object?>() : null;
double? _num(Object? v) => v is num ? v.toDouble() : null;
int _int(Object? v, [int fallback = 0]) => v is num ? v.toInt() : fallback;
T _pick<T extends Enum>(List<T> values, Object? name, T fallback) => values.asNameMap()[name] ?? fallback;

enum DebatePhase { position, challenge, rebuttal, verdict, done }

extension DebatePhaseInfo on DebatePhase {
  String get label => switch (this) {
        DebatePhase.position => '立论',
        DebatePhase.challenge => '质询',
        DebatePhase.rebuttal => '答辩',
        DebatePhase.verdict => '裁决',
        DebatePhase.done => '结束',
      };
}

enum IssueSeverity { blocking, major, minor }

extension IssueSeverityInfo on IssueSeverity {
  String get label => switch (this) {
        IssueSeverity.blocking => '阻塞',
        IssueSeverity.major => '重要',
        IssueSeverity.minor => '次要',
      };
}

enum IssueStatus { open, conceded, defended, refined, resolved, escalated }

extension IssueStatusInfo on IssueStatus {
  String get label => switch (this) {
        IssueStatus.open => '未决',
        IssueStatus.conceded => '已让步',
        IssueStatus.defended => '已坚持',
        IssueStatus.refined => '已修正',
        IssueStatus.resolved => '已解决',
        IssueStatus.escalated => '交给你',
      };

  /// 仍需要处理（未决、对方坚持或修正后还没被接受）。
  bool get unresolved => this == IssueStatus.open || this == IssueStatus.defended || this == IssueStatus.refined;
}

enum IssueOutcome { concede, defend, refine }

extension IssueOutcomeInfo on IssueOutcome {
  String get label => switch (this) {
        IssueOutcome.concede => '让步',
        IssueOutcome.defend => '坚持',
        IssueOutcome.refine => '修正',
      };
}

/// 讨论深度档位：一“轮”= 一轮质询 + 答辩。
enum DebateDepth { quick, standard, deep }

extension DebateDepthInfo on DebateDepth {
  int get rounds => switch (this) {
        DebateDepth.quick => 1,
        DebateDepth.standard => 2,
        DebateDepth.deep => 4,
      };
  String get label => switch (this) {
        DebateDepth.quick => '快速',
        DebateDepth.standard => '标准',
        DebateDepth.deep => '深入',
      };
}

/// 发起讨论时的参数（SendRequest.discussion）。
@immutable
class DebateOptions {
  const DebateOptions({
    this.depth = DebateDepth.standard,
    this.moderator = autoModerator,
    this.blind = true,
    this.devilsAdvocate = true,
  });

  static const autoModerator = 'auto';
  static const userModerator = 'user';

  final DebateDepth depth;

  /// auto（第一位没参与讨论的成员，没有则第一位参与者）/ 成员 ID / user（我来裁决）。
  final String moderator;
  final bool blind;
  final bool devilsAdvocate;

  bool get userDecides => moderator == userModerator;

  DebateOptions copyWith({DebateDepth? depth, String? moderator, bool? blind, bool? devilsAdvocate}) => DebateOptions(
        depth: depth ?? this.depth,
        moderator: moderator ?? this.moderator,
        blind: blind ?? this.blind,
        devilsAdvocate: devilsAdvocate ?? this.devilsAdvocate,
      );

  /// 回合上限 = 人数 ×（1 + 2 × 轮数）+ 裁决；答辩只有被质询的人发言，实际通常更少。
  int budget(int participants) => participants * (1 + 2 * depth.rounds) + (userDecides ? 0 : 1);

  /// 不再发送轮数：宿主按“分歧处理完 / 各方可以收敛 / 一轮没有新进展”自然结束讨论。
  Json toJson() => {
        'protocol': 'debate',
        'moderator': moderator,
        'blind': blind,
        'devilsAdvocate': devilsAdvocate ? 'auto' : 'off',
      };
}

@immutable
class DebatePosition {
  const DebatePosition({
    required this.stance,
    this.arguments = const [],
    this.assumptions = const [],
    this.confidence,
    this.wouldChangeMind = '',
    this.messageId,
    this.round = 0,
    this.phase = DebatePhase.position,
    this.inferred = false,
  });

  final String stance;
  final List<String> arguments;
  final List<String> assumptions;
  final double? confidence;
  final String wouldChangeMind;
  final String? messageId;
  final int round;
  final DebatePhase phase;

  /// 成员没有调用 debate_position，宿主用正文开头兜底记下的立场。
  final bool inferred;

  factory DebatePosition.fromJson(Json j) => DebatePosition(
        stance: j['stance'] as String? ?? '',
        arguments: _strs(j['arguments']),
        assumptions: _strs(j['assumptions']),
        confidence: _num(j['confidence']),
        wouldChangeMind: j['wouldChangeMind'] as String? ?? '',
        messageId: j['messageId'] as String?,
        round: _int(j['round']),
        phase: _pick(DebatePhase.values, j['phase'], DebatePhase.position),
        inferred: j['inferred'] == true,
      );
}

@immutable
class DebateAnswer {
  const DebateAnswer({required this.outcome, this.explanation = '', this.evidence = '', this.messageId, this.round = 0});

  final IssueOutcome outcome;
  final String explanation;
  final String evidence;
  final String? messageId;
  final int round;

  factory DebateAnswer.fromJson(Json j) => DebateAnswer(
        outcome: _pick(IssueOutcome.values, j['outcome'], IssueOutcome.refine),
        explanation: j['explanation'] as String? ?? '',
        evidence: j['evidence'] as String? ?? '',
        messageId: j['messageId'] as String?,
        round: _int(j['round']),
      );
}

/// 争点台账的一条：谁质询了谁的哪个论点、严重度、当前状态与答辩。
@immutable
class DebateIssue {
  const DebateIssue({
    required this.id,
    required this.raisedBy,
    required this.target,
    this.claim = '',
    this.objection = '',
    this.evidence = '',
    this.severity = IssueSeverity.major,
    this.status = IssueStatus.open,
    this.round = 1,
    this.challengeMessageId,
    this.messageIds = const [],
    this.answer,
  });

  final String id;
  final String raisedBy;
  final String target;
  final String claim;
  final String objection;
  final String evidence;
  final IssueSeverity severity;
  final IssueStatus status;
  final int round;
  final String? challengeMessageId;
  final List<String> messageIds;
  final DebateAnswer? answer;

  bool get blocking => severity == IssueSeverity.blocking;

  factory DebateIssue.fromJson(Json j) {
    final answer = _obj(j['answer']);
    return DebateIssue(
      id: j['id'] as String? ?? '',
      raisedBy: j['raisedBy'] as String? ?? '',
      target: j['target'] as String? ?? '',
      claim: j['claim'] as String? ?? '',
      objection: j['objection'] as String? ?? '',
      evidence: j['evidence'] as String? ?? '',
      severity: _pick(IssueSeverity.values, j['severity'], IssueSeverity.major),
      status: _pick(IssueStatus.values, j['status'], IssueStatus.open),
      round: _int(j['round'], 1),
      challengeMessageId: j['challengeMessageId'] as String?,
      messageIds: _strs(j['messageIds']),
      answer: answer == null ? null : DebateAnswer.fromJson(answer),
    );
  }
}

@immutable
class DebateDissent {
  const DebateDissent({required this.member, required this.argument});
  final String member;
  final String argument;

  factory DebateDissent.fromJson(Json j) =>
      DebateDissent(member: j['member'] as String? ?? '', argument: j['argument'] as String? ?? '');
}

@immutable
class DebateVerdict {
  const DebateVerdict({
    required this.recommendation,
    this.rationale = '',
    this.consensus = const [],
    this.dissent = const [],
    this.openQuestions = const [],
    this.confidence,
    this.needsUser = false,
    this.messageId,
    this.by,
    this.inferred = false,
  });

  final String recommendation;
  final String rationale;
  final List<String> consensus;
  final List<DebateDissent> dissent;
  final List<String> openQuestions;
  final double? confidence;
  final bool needsUser;
  final String? messageId;
  final String? by;
  final bool inferred;

  factory DebateVerdict.fromJson(Json j) => DebateVerdict(
        recommendation: j['recommendation'] as String? ?? '',
        rationale: j['rationale'] as String? ?? '',
        consensus: _strs(j['consensus']),
        dissent: _objs(j['dissent']).map(DebateDissent.fromJson).toList(),
        openQuestions: _strs(j['openQuestions']),
        confidence: _num(j['confidence']),
        needsUser: j['needsUser'] == true,
        messageId: j['messageId'] as String?,
        by: j['by'] as String?,
        inferred: j['inferred'] == true,
      );
}

/// 立场与置信度的变化记录。
@immutable
class DebateMove {
  const DebateMove({required this.member, required this.round, required this.phase, this.stance = '', this.confidence, this.messageId});
  final String member;
  final int round;
  final DebatePhase phase;
  final String stance;
  final double? confidence;
  final String? messageId;

  factory DebateMove.fromJson(Json j) => DebateMove(
        member: j['member'] as String? ?? '',
        round: _int(j['round']),
        phase: _pick(DebatePhase.values, j['phase'], DebatePhase.position),
        stance: j['stance'] as String? ?? '',
        confidence: _num(j['confidence']),
        messageId: j['messageId'] as String?,
      );
}

/// 任务上的讨论状态（Task.debate）。
@immutable
class DebateState {
  const DebateState({
    this.depth = 2,
    this.moderator = 'user',
    this.blind = true,
    this.devilsAdvocate = true,
    this.phase = DebatePhase.position,
    this.round = 0,
    this.phaseMembers = const [],
    this.advocate,
    this.positions = const {},
    this.history = const [],
    this.issues = const [],
    this.ready = const {},
    this.verdict,
    this.maxTurns = 0,
    this.usedTurns = 0,
  });

  final int depth;
  final String moderator;
  final bool blind;
  final bool devilsAdvocate;
  final DebatePhase phase;
  final int round;
  final List<String> phaseMembers;
  final String? advocate;
  final Map<String, DebatePosition> positions;
  final List<DebateMove> history;
  final List<DebateIssue> issues;
  final Map<String, bool> ready;
  final DebateVerdict? verdict;
  final int maxTurns;
  final int usedTurns;

  bool get finished => phase == DebatePhase.done;
  bool get userDecides => moderator == DebateOptions.userModerator;

  /// “第 2 轮 · 质询”“立论”“裁决”。
  String get stageLabel => switch (phase) {
        DebatePhase.challenge || DebatePhase.rebuttal => '第 $round 轮 · ${phase.label}',
        _ => phase.label,
      };

  Iterable<DebateIssue> get unresolved => issues.where((i) => i.status.unresolved);
  int get blockingOpen => unresolved.where((i) => i.blocking).length;
  int get escalated => issues.where((i) => i.status == IssueStatus.escalated).length;
  int get resolvedCount =>
      issues.where((i) => i.status == IssueStatus.resolved || i.status == IssueStatus.conceded).length;

  factory DebateState.fromJson(Json j) {
    final positions = _obj(j['positions']) ?? const {};
    final ready = _obj(j['ready']) ?? const {};
    final verdict = _obj(j['verdict']);
    return DebateState(
      depth: _int(j['depth'], 2),
      moderator: j['moderator'] as String? ?? 'user',
      blind: j['blind'] != false,
      devilsAdvocate: j['devilsAdvocate'] != 'off',
      phase: _pick(DebatePhase.values, j['phase'], DebatePhase.position),
      round: _int(j['round']),
      phaseMembers: _strs(j['phaseMembers']),
      advocate: j['advocate'] as String?,
      positions: {
        for (final e in positions.entries)
          if (e.value is Map) e.key: DebatePosition.fromJson((e.value as Map).cast<String, Object?>()),
      },
      history: _objs(j['history']).map(DebateMove.fromJson).toList(),
      issues: _objs(j['issues']).map(DebateIssue.fromJson).toList(),
      ready: {for (final e in ready.entries) e.key: e.value == true},
      verdict: verdict == null ? null : DebateVerdict.fromJson(verdict),
      maxTurns: _int(j['maxTurns']),
      usedTurns: _int(j['usedTurns']),
    );
  }
}

/// 一次质询：质询者在这条回复里指向 [target] 的争点。
@immutable
class DebateChallengeRef {
  const DebateChallengeRef({required this.issueId, required this.target, this.severity = IssueSeverity.major, this.objection = ''});
  final String issueId;
  final String target;
  final IssueSeverity severity;
  final String objection;
}

/// 一次答辩：这条回复回应了 [challenger] 在 [challengeMessageId] 里提出的争点。
@immutable
class DebateAnswerRef {
  const DebateAnswerRef({required this.issueId, required this.outcome, required this.challenger, this.challengeMessageId});
  final String issueId;
  final IssueOutcome outcome;
  final String challenger;
  final String? challengeMessageId;
}

/// 回复上的讨论标记（Message.meta.debate），回合流程据此画出交叉质询与答辩的连线。
@immutable
class DebateStamp {
  const DebateStamp({
    required this.taskId,
    required this.phase,
    this.round = 0,
    this.stance,
    this.confidence,
    this.challenges = const [],
    this.answers = const [],
    this.advocate = false,
    this.recommendation,
    this.needsUser = false,
    this.ready,
  });

  final String taskId;
  final DebatePhase phase;
  final int round;
  final String? stance;
  final double? confidence;
  final List<DebateChallengeRef> challenges;
  final List<DebateAnswerRef> answers;
  final bool advocate;
  final String? recommendation;
  final bool needsUser;

  /// 他在这一轮之后是否表示可以收敛（宿主记录了才有）。
  final bool? ready;

  static DebateStamp? of(Json? meta) {
    final j = _obj(meta?['debate']);
    if (j == null) return null;
    final verdict = _obj(j['verdict']);
    return DebateStamp(
      taskId: j['taskId'] as String? ?? '',
      phase: _pick(DebatePhase.values, j['phase'], DebatePhase.position),
      round: _int(j['round']),
      stance: j['stance'] as String?,
      confidence: _num(j['confidence']),
      challenges: [
        for (final c in _objs(j['challenges']))
          DebateChallengeRef(
            issueId: c['issueId'] as String? ?? '',
            target: c['target'] as String? ?? '',
            severity: _pick(IssueSeverity.values, c['severity'], IssueSeverity.major),
            objection: c['objection'] as String? ?? '',
          ),
      ],
      answers: [
        for (final a in _objs(j['answers']))
          DebateAnswerRef(
            issueId: a['issueId'] as String? ?? '',
            outcome: _pick(IssueOutcome.values, a['outcome'], IssueOutcome.refine),
            challenger: a['challenger'] as String? ?? '',
            challengeMessageId: a['challengeMessageId'] as String?,
          ),
      ],
      advocate: j['advocate'] == true,
      recommendation: verdict?['recommendation'] as String?,
      needsUser: verdict?['needsUser'] == true,
      ready: j['ready'] is bool ? j['ready'] as bool : null,
    );
  }
}

/// 阶段事件（system 消息 meta.type = debate.phase / debate.done / debate.halted）。
@immutable
class DebatePhaseEvent {
  const DebatePhaseEvent({required this.type, this.phase, this.round = 0, this.members = const [], this.advocate, this.needsUser = false});
  final String type;
  final DebatePhase? phase;
  final int round;
  final List<String> members;
  final String? advocate;
  final bool needsUser;

  bool get isPhase => type == 'debate.phase';
  bool get isDone => type == 'debate.done';
  bool get isHalted => type == 'debate.halted';

  static DebatePhaseEvent? of(Json? meta) {
    final type = meta?['type'];
    if (type is! String || !type.startsWith('debate.')) return null;
    final phase = meta!['phase'];
    return DebatePhaseEvent(
      type: type,
      phase: phase is String ? DebatePhase.values.asNameMap()[phase] : null,
      round: _int(meta['round']),
      members: _strs(meta['members']),
      advocate: meta['advocate'] as String?,
      needsUser: meta['needsUser'] == true,
    );
  }
}
