import 'package:flutter/foundation.dart';

import 'models.dart';

DateTime? _optTime(Object? v) => v is String ? DateTime.tryParse(v) : null;
List<String> _strList(Object? v) => v is List ? v.map((e) => e.toString()).toList() : const [];
List<Json> _mapList(Object? v) => v is List ? v.whereType<Map>().map((e) => e.cast<String, Object?>()).toList() : const [];

// ---------------------------------------------------------------------------
// 看板协作、完成门禁与互评收敛（B6 / B8 / B21 / B27）
// ---------------------------------------------------------------------------

@immutable
class AcceptanceSpec {
  const AcceptanceSpec({this.text, this.argv = const [], this.lastResult});

  final String? text;
  final List<String> argv;
  final Json? lastResult;

  bool get isCommand => argv.isNotEmpty;
  bool get isEmpty => (text == null || text!.trim().isEmpty) && argv.isEmpty;

  String get displayLabel => isCommand ? argv.join(' ') : (text ?? '');

  Object? toWire() {
    if (isCommand) return {'argv': argv};
    if (text != null && text!.trim().isNotEmpty) return text!.trim();
    return null;
  }

  static AcceptanceSpec? fromWire(Object? raw) {
    if (raw == null) return null;
    if (raw is String && raw.trim().isNotEmpty) {
      return AcceptanceSpec(text: raw.trim());
    }
    if (raw is Map) {
      final m = raw.cast<String, Object?>();
      final argv = _strList(m['argv']);
      final text = m['text'] as String?;
      final res = m['lastResult'] is Map ? (m['lastResult'] as Map).cast<String, Object?>() : null;
      if (argv.isEmpty && (text == null || text.isEmpty) && res == null) return null;
      return AcceptanceSpec(text: text, argv: argv, lastResult: res);
    }
    return null;
  }
}

@immutable
class DiscussionConvergence {
  const DiscussionConvergence({
    this.converged = false,
    this.readyToConverge = false,
    this.stance,
    this.summary,
    this.agreements = const [],
    this.disagreements = const [],
    this.blockingConcerns = const [],
    this.openQuestions = const [],
  });

  final bool converged;
  final bool readyToConverge;
  final String? stance;
  final String? summary;
  final List<String> agreements;
  final List<String> disagreements;
  final List<String> blockingConcerns;
  final List<String> openQuestions;

  bool get hasDetail =>
      converged ||
      readyToConverge ||
      (stance != null && stance!.isNotEmpty) ||
      (summary != null && summary!.isNotEmpty) ||
      disagreements.isNotEmpty ||
      blockingConcerns.isNotEmpty;

  factory DiscussionConvergence.fromJson(Json j) => DiscussionConvergence(
        converged: j['converged'] as bool? ?? false,
        readyToConverge: j['readyToConverge'] as bool? ?? (j['converged'] as bool? ?? false),
        stance: j['stance'] as String?,
        summary: j['summary'] as String?,
        agreements: _strList(j['agreements']),
        disagreements: _strList(j['disagreements']),
        blockingConcerns: _strList(j['blockingConcerns']),
        openQuestions: _strList(j['openQuestions']),
      );
}

// ---------------------------------------------------------------------------
// Snapshot v2 分页结果（B4）
// ---------------------------------------------------------------------------

@immutable
class MinutesPage {
  const MinutesPage({this.entries = const [], this.nextBefore});
  final List<MinuteEntry> entries;
  final String? nextBefore;

  factory MinutesPage.fromJson(Json j) => MinutesPage(
        entries: _mapList(j['entries']).map(MinuteEntry.fromJson).toList(),
        nextBefore: j['nextBefore'] as String?,
      );
}

@immutable
class ArtifactsPage {
  const ArtifactsPage({this.items = const [], this.nextOffset});
  final List<Artifact> items;
  final int? nextOffset;

  factory ArtifactsPage.fromJson(Json j) => ArtifactsPage(
        items: _mapList(j['items']).map(Artifact.fromJson).toList(),
        nextOffset: (j['nextOffset'] as num?)?.toInt(),
      );
}

@immutable
class ApprovalsPage {
  const ApprovalsPage({this.items = const [], this.nextBefore});
  final List<ApprovalRequest> items;
  final String? nextBefore;

  factory ApprovalsPage.fromJson(Json j) => ApprovalsPage(
        items: _mapList(j['items']).map(ApprovalRequest.fromJson).toList(),
        nextBefore: j['nextBefore'] as String?,
      );
}

// ---------------------------------------------------------------------------
// 统一注意力收件箱（B29 / F9）
// ---------------------------------------------------------------------------

@immutable
class AttentionCounts {
  const AttentionCounts({
    this.total = 0,
    this.approvals = 0,
    this.questions = 0,
    this.blockers = 0,
    this.plans = 0,
    this.reviews = 0,
    this.memoryProposals = 0,
    this.orchestrator = 0,
  });

  final int total;
  final int approvals;
  final int questions;
  final int blockers;
  final int plans;
  final int reviews;
  final int memoryProposals;
  final int orchestrator;

  factory AttentionCounts.fromJson(Json j) => AttentionCounts(
        total: (j['total'] as num?)?.toInt() ?? 0,
        approvals: (j['approvals'] as num?)?.toInt() ?? 0,
        questions: (j['questions'] as num?)?.toInt() ?? 0,
        blockers: (j['blockers'] as num?)?.toInt() ?? 0,
        plans: (j['plans'] as num?)?.toInt() ?? 0,
        reviews: (j['reviews'] as num?)?.toInt() ?? 0,
        memoryProposals: (j['memoryProposals'] as num?)?.toInt() ?? 0,
        orchestrator: (j['orchestrator'] as num?)?.toInt() ?? 0,
      );
}

@immutable
class AttentionItem {
  const AttentionItem({
    required this.id,
    required this.kind,
    required this.roomId,
    required this.title,
    this.priority = 0,
    this.memberId,
    this.messageId,
    this.approvalId,
    this.questionId,
    this.sourceId,
    this.source,
    this.runId,
    this.userItemId,
    this.blocking = false,
    this.createdAt,
  });

  final String id;

  /// approval / question / plan / review / memoryProposal / blocker / failed / uncertain / gate / scribe / orchestrator ...
  final String kind;
  final String roomId;
  final String title;
  final int priority;
  final String? memberId;
  final String? messageId;
  final String? approvalId;
  final String? questionId;
  final String? sourceId;
  final String? source;
  final String? runId;
  final String? userItemId;
  final bool blocking;
  final DateTime? createdAt;

  /// 审批、提问、计划、记忆提案或 blocking=true 的指挥裁决项必须明确决策，不能直接 ack。
  bool get requiresDecision =>
      blocking ||
      kind == 'manual_reply' ||
      kind == 'approval' ||
      kind == 'question' ||
      kind == 'plan' ||
      kind == 'memoryProposal' ||
      source == 'plan' ||
      source == 'memoryProposal';

  factory AttentionItem.fromJson(Json j) => AttentionItem(
        id: j['id'] as String? ?? '',
        kind: j['kind'] as String? ?? 'blocker',
        roomId: j['roomId'] as String? ?? '',
        title: j['title'] as String? ?? '',
        priority: (j['priority'] as num?)?.toInt() ?? 0,
        memberId: j['memberId'] as String?,
        messageId: j['messageId'] as String?,
        approvalId: j['approvalId'] as String?,
        questionId: j['questionId'] as String?,
        sourceId: j['sourceId'] as String?,
        source: j['source'] as String?,
        runId: j['runId'] as String?,
        userItemId: j['userItemId'] as String?,
        blocking: j['blocking'] as bool? ?? false,
        createdAt: _optTime(j['createdAt']),
      );
}

@immutable
class AttentionFeed {
  const AttentionFeed({this.items = const [], this.counts = const AttentionCounts()});
  final List<AttentionItem> items;
  final AttentionCounts counts;

  factory AttentionFeed.fromJson(Json j) => AttentionFeed(
        items: _mapList(j['items']).map(AttentionItem.fromJson).toList(),
        counts: j['counts'] is Map
            ? AttentionCounts.fromJson((j['counts'] as Map).cast<String, Object?>())
            : const AttentionCounts(),
      );
}

// ---------------------------------------------------------------------------
// 本轮上下文（B15 / F12）与回合中插话（B24 / F13）
// ---------------------------------------------------------------------------

@immutable
class TurnContextSegment {
  const TurnContextSegment({
    required this.kind,
    required this.title,
    this.chars = 0,
    this.preview = '',
    this.text = '',
    this.messageIds = const [],
    this.attachmentIds = const [],
    this.minuteIds = const [],
    this.focusItemId,
  });

  final String kind;
  final String title;
  final int chars;
  final String preview;
  final String text;
  final List<String> messageIds;
  final List<String> attachmentIds;
  final List<String> minuteIds;
  final String? focusItemId;

  factory TurnContextSegment.fromJson(Json j) => TurnContextSegment(
        kind: j['kind'] as String? ?? 'section',
        title: j['title'] as String? ?? '',
        chars: (j['chars'] as num?)?.toInt() ?? 0,
        preview: j['preview'] as String? ?? '',
        text: j['text'] as String? ?? '',
        messageIds: _strList(j['messageIds']),
        attachmentIds: _strList(j['attachmentIds']),
        minuteIds: _strList(j['minuteIds']),
        focusItemId: j['focusItemId'] as String?,
      );
}

@immutable
class TurnContext {
  const TurnContext({
    required this.turnKey,
    required this.memberId,
    this.mode = '',
    this.charCount = 0,
    this.estimatedTokens = 0,
    this.budgetTokens = 0,
    this.text = '',
    this.segments = const [],
  });

  final String turnKey;
  final String memberId;
  final String mode;
  final int charCount;
  final int estimatedTokens;
  final int budgetTokens;
  final String text;
  final List<TurnContextSegment> segments;

  factory TurnContext.fromJson(Json j) => TurnContext(
        turnKey: j['turnKey'] as String? ?? '',
        memberId: j['memberId'] as String? ?? '',
        mode: j['mode'] as String? ?? '',
        charCount: (j['charCount'] as num?)?.toInt() ?? 0,
        estimatedTokens: (j['estimatedTokens'] as num?)?.toInt() ?? 0,
        budgetTokens: (j['budgetTokens'] as num?)?.toInt() ?? 0,
        text: j['text'] as String? ?? '',
        segments: _mapList(j['segments']).map(TurnContextSegment.fromJson).toList(),
      );
}

@immutable
class SteerReceipt {
  const SteerReceipt({
    required this.turnKey,
    required this.memberId,
    required this.delivered,
    required this.mode,
    this.messageId,
    this.nextTurnKey,
  });

  final String turnKey;
  final String memberId;
  final bool delivered;

  /// live / queued_next_turn / uncertain
  final String mode;
  final String? messageId;
  final String? nextTurnKey;

  String get label => switch (mode) {
        'live' => '已热注入当前回合',
        'queued_next_turn' => '已排入下一回合',
        _ => '插话回执待核对',
      };

  factory SteerReceipt.fromJson(Json j) => SteerReceipt(
        turnKey: j['turnKey'] as String? ?? '',
        memberId: j['memberId'] as String? ?? '',
        delivered: j['delivered'] as bool? ?? false,
        mode: j['mode'] as String? ?? 'uncertain',
        messageId: j['messageId'] as String?,
        nextTurnKey: j['nextTurnKey'] as String?,
      );
}

/// 人工席位：宿主对粘贴回复的解析结果（`dryRun` 时只是预览）。
@immutable
class ManualReply {
  const ManualReply({
    required this.turnKey,
    required this.body,
    this.to = const [],
    this.note = '',
    this.intent = CallIntent.talk,
    this.unknown = const [],
    this.source,
    this.deliver = false,
    this.reason,
    this.suggested = const [],
    this.accepted = false,
    this.task,
    this.report,
    this.debate,
    this.problems = const [],
    this.applied = const [],
  });

  final String turnKey;

  /// 去掉结构化块之后、将发布到圆桌的正文（讨论块已换成易读文字）。
  final String body;

  /// 回复要求交给的成员 ID（已解析，不含用户和本席位）。
  final List<String> to;
  final String note;

  /// 交付方式：交流 / 质疑 / 求助（交付块的 `intent:`）。质疑和求助时对方的回复会交回这个席位。
  final CallIntent intent;

  /// 回复里写了、但不在本桌的名字。
  final List<String> unknown;

  /// block / line / override；没有交付要求时为空。
  final String? source;

  /// 宿主是否会在发布后交付。
  final bool deliver;

  /// 不交付的原因，例如接力任务由宿主按顺序交接。
  final String? reason;

  /// 正文里 @ 到、但没有写成交付要求的成员，仅作提示。
  final List<String> suggested;
  final bool accepted;

  /// 指挥者派的任务（这一轮的结果会作为任务报告交给指挥者）；普通回合为空。
  final ManualTask? task;
  final ManualReport? report;

  /// 讨论回合解析出的立场 / 质询 / 答辩 / 裁决；普通回合为空。
  final ManualDebate? debate;

  /// 需要你注意的问题（看不懂的字段、本轮不能记录的块等）。
  final List<String> problems;

  /// 正式提交时已经记录的结构化内容。
  final List<String> applied;

  factory ManualReply.fromJson(Json j) {
    final h = j['handoff'] is Map ? (j['handoff'] as Map).cast<String, Object?>() : const <String, Object?>{};
    return ManualReply(
      turnKey: j['turnKey'] as String? ?? '',
      body: j['body'] as String? ?? '',
      to: _strList(h['to']),
      note: h['note'] as String? ?? '',
      intent: CallIntent.values.asNameMap()[h['intent']] ?? CallIntent.talk,
      unknown: _strList(h['unknown']),
      source: h['source'] as String?,
      deliver: h['deliver'] as bool? ?? false,
      reason: h['reason'] as String?,
      suggested: _strList(j['suggested']),
      accepted: j['accepted'] as bool? ?? false,
      task: j['task'] is Map ? ManualTask.fromJson((j['task'] as Map).cast<String, Object?>()) : null,
      report: j['report'] is Map ? ManualReport.fromJson((j['report'] as Map).cast<String, Object?>()) : null,
      debate: j['debate'] is Map ? ManualDebate.fromJson((j['debate'] as Map).cast<String, Object?>()) : null,
      problems: _strList(j['problems']),
      applied: _strList(j['applied']),
    );
  }
}

@immutable
class ManualTask {
  const ManualTask({required this.taskId, required this.title, this.runId = '', this.runTitle = '', this.kind = '', this.access = ''});
  final String runId;
  final String runTitle;
  final String taskId;
  final String title;

  /// read / implement / test / review …
  final String kind;
  final String access;

  factory ManualTask.fromJson(Json j) => ManualTask(
        runId: j['runId'] as String? ?? '',
        runTitle: j['runTitle'] as String? ?? '',
        taskId: j['taskId'] as String? ?? '',
        title: j['title'] as String? ?? '',
        kind: j['kind'] as String? ?? '',
        access: j['access'] as String? ?? '',
      );
}

/// 任务结果：done（完成）/ blocked（受阻）/ failed（失败）/ progress（只是进展）。
enum ManualReportStatus {
  done('完成'),
  blocked('受阻'),
  failed('失败'),
  progress('进行中');

  const ManualReportStatus(this.label);
  final String label;

  static ManualReportStatus parse(Object? v) =>
      ManualReportStatus.values.where((s) => s.name == v).firstOrNull ?? ManualReportStatus.done;
}

@immutable
class ManualReport {
  const ManualReport({
    this.status = ManualReportStatus.done,
    this.summary = '',
    this.risks = const [],
    this.needs = const [],
    this.approved,
    this.failures,
    this.total,
    this.source = 'default',
  });
  final ManualReportStatus status;
  final String summary;
  final List<String> risks;
  final List<String> needs;
  final bool? approved;
  final int? failures;
  final int? total;

  /// block（回复里写了报告块）/ override（你在界面上选的）/ default（都没写，按完成处理）。
  final String source;

  factory ManualReport.fromJson(Json j) => ManualReport(
        status: ManualReportStatus.parse(j['status']),
        summary: j['summary'] as String? ?? '',
        risks: _strList(j['risks']),
        needs: _strList(j['needs']),
        approved: j['approved'] as bool?,
        failures: (j['failures'] as num?)?.toInt(),
        total: (j['total'] as num?)?.toInt(),
        source: j['source'] as String? ?? 'default',
      );
}

/// 讨论回合里一条结构化内容的解析结果；`ok` 为假时 `problem` 说明原因。
@immutable
class ManualDebateItem {
  const ManualDebateItem({required this.kind, required this.text, this.ok = true, this.problem});

  /// position / challenge / answer / verdict
  final String kind;

  /// 一行易读的摘要，例如“质询 → Sol（重要）：…”。
  final String text;
  final bool ok;
  final String? problem;
}

@immutable
class ManualDebate {
  const ManualDebate({this.phase, this.items = const []});

  /// position / challenge / rebuttal / verdict
  final String? phase;
  final List<ManualDebateItem> items;

  String get phaseLabel => switch (phase) {
        'position' => '立论',
        'challenge' => '质询',
        'rebuttal' => '答辩',
        'verdict' => '裁决',
        _ => '讨论',
      };

  factory ManualDebate.fromJson(Json j) {
    Json? m(Object? v) => v is Map ? v.cast<String, Object?>() : null;
    final items = <ManualDebateItem>[];
    ManualDebateItem item(String kind, Json v, String text) =>
        ManualDebateItem(kind: kind, text: text, ok: v['ok'] as bool? ?? true, problem: v['problem'] as String?);
    const severity = {'blocking': '阻塞', 'major': '重要', 'minor': '次要'};
    const outcome = {'concede': '让步', 'defend': '坚持', 'refine': '修正'};
    if (m(j['position']) case final p?) {
      final conf = (p['confidence'] as num?)?.toDouble();
      items.add(item('position', p, '立场${conf == null ? '' : '（置信度 ${conf.toStringAsFixed(2)}）'}：${p['stance'] ?? ''}'));
    }
    for (final raw in j['challenges'] is List ? j['challenges'] as List : const []) {
      final c = m(raw);
      if (c == null) continue;
      final sev = severity[c['severity']] ?? '重要';
      final target = (c['target'] as String? ?? '').isEmpty ? '继续追问 ${c['issueId'] ?? ''}' : '质询 → ${c['target']}';
      items.add(item('challenge', c, '$target（$sev）：${c['objection'] ?? ''}'));
    }
    for (final raw in j['answers'] is List ? j['answers'] as List : const []) {
      final a = m(raw);
      if (a == null) continue;
      items.add(item('answer', a, '答辩 ${a['issueId'] ?? ''}（${outcome[a['outcome']] ?? '?'}）：${a['explanation'] ?? ''}'));
    }
    if (m(j['verdict']) case final v?) {
      items.add(item('verdict', v, '裁决：${v['recommendation'] ?? ''}${v['needsUser'] == true ? '（需要你拍板）' : ''}'));
    }
    return ManualDebate(phase: j['phase'] as String?, items: items);
  }
}

// ---------------------------------------------------------------------------
// 计划先审（B22 / F16）
// ---------------------------------------------------------------------------

@immutable
class WorkPlan {
  const WorkPlan({
    required this.id,
    required this.roomId,
    required this.memberId,
    required this.turnKey,
    this.steps = const [],
    this.files = const [],
    this.risks = const [],
    this.state = 'pending',
    this.revision = 1,
    this.scope = const {},
    this.followupTurnKey,
  });

  final String id;
  final String roomId;
  final String memberId;
  final String turnKey;
  final List<String> steps;
  final List<String> files;
  final List<String> risks;
  final String state;
  final int revision;
  final Json scope;
  final String? followupTurnKey;

  bool get isPending => state == 'pending';

  factory WorkPlan.fromJson(Json j) => WorkPlan(
        id: j['id'] as String? ?? '',
        roomId: j['roomId'] as String? ?? '',
        memberId: j['memberId'] as String? ?? '',
        turnKey: j['turnKey'] as String? ?? '',
        steps: _strList(j['steps']),
        files: _strList(j['files']),
        risks: _strList(j['risks']),
        state: j['state'] as String? ?? 'pending',
        revision: (j['revision'] as num?)?.toInt() ?? 1,
        scope: (j['scope'] as Map?)?.cast<String, Object?>() ?? const {},
        followupTurnKey: j['followupTurnKey'] as String?,
      );
}

// ---------------------------------------------------------------------------
// 审阅与行内批注（B23 / F17）
// ---------------------------------------------------------------------------

@immutable
class ReviewComment {
  const ReviewComment({
    this.id = '',
    this.reviewId,
    this.artifactId,
    this.authorId,
    required this.path,
    required this.line,
    this.side = 'right',
    this.severity = 'comment',
    required this.body,
    this.suggestion,
    this.createdAt,
  });

  final String id;
  final String? reviewId;
  final String? artifactId;
  final String? authorId;
  final String path;
  final int line;
  final String side;
  final String severity;
  final String body;
  final String? suggestion;
  final DateTime? createdAt;

  Json toPostJson() => {
        'path': path,
        'line': line,
        'side': side,
        'severity': severity,
        'body': body,
        if (reviewId != null && reviewId!.isNotEmpty) 'reviewId': reviewId,
        if (suggestion != null && suggestion!.trim().isNotEmpty) 'suggestion': suggestion!.trim(),
      };

  factory ReviewComment.fromJson(Json j) => ReviewComment(
        id: j['id'] as String? ?? '',
        reviewId: j['reviewId'] as String?,
        artifactId: j['artifactId'] as String?,
        authorId: j['authorId'] as String?,
        path: j['path'] as String? ?? '',
        line: (j['line'] as num?)?.toInt() ?? 1,
        side: j['side'] as String? ?? 'right',
        severity: j['severity'] as String? ?? 'comment',
        body: j['body'] as String? ?? '',
        suggestion: j['suggestion'] as String?,
        createdAt: _optTime(j['createdAt']),
      );
}

@immutable
class CodeReview {
  const CodeReview({
    required this.id,
    required this.roomId,
    required this.target,
    required this.reviewerId,
    this.authorId,
    this.state = 'running',
    this.turnKey = '',
    this.result,
    this.comments = const [],
  });

  final String id;
  final String roomId;
  final String target;
  final String reviewerId;
  final String? authorId;
  final String state;
  final String turnKey;
  final String? result;
  final List<ReviewComment> comments;

  factory CodeReview.fromJson(Json j) => CodeReview(
        id: j['id'] as String? ?? '',
        roomId: j['roomId'] as String? ?? '',
        target: j['target']?.toString() ?? '',
        reviewerId: j['reviewerId'] as String? ?? '',
        authorId: j['authorId'] as String?,
        state: j['state'] as String? ?? 'running',
        turnKey: j['turnKey'] as String? ?? '',
        result: j['result'] as String?,
        comments: _mapList(j['comments']).map(ReviewComment.fromJson).toList(),
      );
}

// ---------------------------------------------------------------------------
// 讨论分叉（B25）、Worktree 合并（B26）、圆桌记忆（B28）
// ---------------------------------------------------------------------------

@immutable
class ForkReceipt {
  const ForkReceipt({
    required this.roomId,
    required this.sourceRoomId,
    required this.fromMessageId,
    this.messageId,
    this.copiedMessages = 0,
    this.partialMessageIds = const [],
  });

  final String roomId;
  final String sourceRoomId;
  final String fromMessageId;
  final String? messageId;
  final int copiedMessages;
  final List<String> partialMessageIds;

  factory ForkReceipt.fromJson(Json j) => ForkReceipt(
        roomId: j['roomId'] as String? ?? '',
        sourceRoomId: j['sourceRoomId'] as String? ?? '',
        fromMessageId: j['fromMessageId'] as String? ?? '',
        messageId: j['messageId'] as String?,
        copiedMessages: (j['copiedMessages'] as num?)?.toInt() ?? 0,
        partialMessageIds: _strList(j['partialMessageIds']),
      );
}

@immutable
class WorktreeMerge {
  const WorktreeMerge({
    this.worktreeRoot = '',
    this.branch = '',
    this.baseCommit,
    this.merged = false,
    this.dirty = false,
    this.projectDirty = false,
    this.conflicts = const [],
    this.canMerge = false,
  });

  final String worktreeRoot;
  final String branch;
  final String? baseCommit;
  final bool merged;
  final bool dirty;
  final bool projectDirty;
  final List<String> conflicts;
  final bool canMerge;

  factory WorktreeMerge.fromJson(Json j) => WorktreeMerge(
        worktreeRoot: j['worktreeRoot'] as String? ?? '',
        branch: j['branch'] as String? ?? '',
        baseCommit: j['baseCommit'] as String?,
        merged: j['merged'] as bool? ?? false,
        dirty: j['dirty'] as bool? ?? false,
        projectDirty: j['projectDirty'] as bool? ?? false,
        conflicts: _strList(j['conflicts']),
        canMerge: j['canMerge'] as bool? ?? false,
      );
}

@immutable
class RoomMemory {
  const RoomMemory({
    required this.roomId,
    this.revision = 1,
    this.markdown = '',
    this.etag = '',
    this.updatedAt,
  });

  final String roomId;
  final int revision;
  final String markdown;
  final String etag;
  final DateTime? updatedAt;

  factory RoomMemory.fromJson(Json j) => RoomMemory(
        roomId: j['roomId'] as String? ?? '',
        revision: (j['revision'] as num?)?.toInt() ?? 1,
        markdown: j['markdown'] as String? ?? '',
        etag: j['etag'] as String? ?? '',
        updatedAt: _optTime(j['updatedAt']),
      );
}

@immutable
class MemoryProposal {
  const MemoryProposal({
    required this.id,
    required this.roomId,
    this.title = '',
    this.summary = '',
    this.diff = '',
    this.baseEtag = '',
    this.state = 'pending',
    this.createdAt,
  });

  final String id;
  final String roomId;
  final String title;
  final String summary;
  final String diff;
  final String baseEtag;
  final String state;
  final DateTime? createdAt;

  bool get isPending => state == 'pending';

  factory MemoryProposal.fromJson(Json j) => MemoryProposal(
        id: j['id'] as String? ?? '',
        roomId: j['roomId'] as String? ?? '',
        title: j['title'] as String? ?? j['reason'] as String? ?? '记忆修订提案',
        summary: j['summary'] as String? ?? '',
        diff: j['diff'] as String? ?? j['patch'] as String? ?? '',
        baseEtag: j['baseEtag'] as String? ?? '',
        state: j['state'] as String? ?? 'pending',
        createdAt: _optTime(j['createdAt']),
      );
}

// ---------------------------------------------------------------------------
// 主机运维、诊断、健康、存储、用量、ACP 与自动化（B3 / B12 / B14 / B17 / B19 / B30–B32）
// ---------------------------------------------------------------------------

@immutable
class WarmSeatResult {
  const WarmSeatResult({
    required this.memberId,
    required this.state,
    this.sessionId,
    this.coldStartMs,
    this.reused = false,
    this.error,
  });

  final String memberId;
  final String state;
  final String? sessionId;
  final int? coldStartMs;
  final bool reused;
  final String? error;

  factory WarmSeatResult.fromJson(Json j) => WarmSeatResult(
        memberId: j['memberId'] as String? ?? '',
        state: j['state'] as String? ?? 'ready',
        sessionId: j['sessionId'] as String?,
        coldStartMs: (j['coldStartMs'] as num?)?.toInt(),
        reused: j['reused'] as bool? ?? false,
        error: j['error'] as String?,
      );
}

@immutable
class DegradedComponent {
  const DegradedComponent({
    required this.component,
    this.failures = 0,
    this.lastError,
    this.nextRetryAt,
    this.roomId,
  });

  final String component;
  final int failures;
  final String? lastError;
  final DateTime? nextRetryAt;
  final String? roomId;

  factory DegradedComponent.fromJson(Json j) => DegradedComponent(
        component: j['component'] as String? ?? '',
        failures: (j['failures'] as num?)?.toInt() ?? 0,
        lastError: j['lastError'] as String?,
        nextRetryAt: _optTime(j['nextRetryAt']),
        roomId: j['roomId'] as String?,
      );
}

@immutable
class HostHealth {
  const HostHealth({
    this.status = 'ok',
    this.degraded = const [],
    this.effects = const {},
    this.hookFailures = 0,
  });

  final String status;
  final List<DegradedComponent> degraded;
  final Json effects;
  final int hookFailures;

  bool get isDegraded => status != 'ok' || degraded.isNotEmpty;

  factory HostHealth.fromJson(Json j) => HostHealth(
        status: j['status'] as String? ?? 'ok',
        degraded: _mapList(j['degraded']).map(DegradedComponent.fromJson).toList(),
        effects: (j['effects'] as Map?)?.cast<String, Object?>() ?? const {},
        hookFailures: (j['hookFailures'] as num?)?.toInt() ?? 0,
      );
}

@immutable
class HostDiagnostics {
  const HostDiagnostics({
    this.generatedAt,
    this.hostName = '',
    this.hostVersion = '',
    this.pythonVersion = '',
    this.platform = '',
    this.runtimes = const [],
    this.recentErrors = const [],
    this.dbBytes = 0,
    this.attachmentsBytes = 0,
  });

  final DateTime? generatedAt;
  final String hostName;
  final String hostVersion;
  final String pythonVersion;
  final String platform;
  final List<Json> runtimes;
  final List<Json> recentErrors;
  final int dbBytes;
  final int attachmentsBytes;

  factory HostDiagnostics.fromJson(Json j) {
    final host = (j['host'] as Map?)?.cast<String, Object?>() ?? const {};
    final storage = (j['storage'] as Map?)?.cast<String, Object?>() ?? const {};
    return HostDiagnostics(
      generatedAt: _optTime(j['generatedAt']),
      hostName: host['name'] as String? ?? '',
      hostVersion: host['version'] as String? ?? '',
      pythonVersion: host['python'] as String? ?? '',
      platform: host['platform'] as String? ?? '',
      runtimes: _mapList(j['runtimes']),
      recentErrors: _mapList(j['recentErrors']),
      dbBytes: (storage['dbBytes'] as num?)?.toInt() ?? 0,
      attachmentsBytes: (storage['attachmentsBytes'] as num?)?.toInt() ?? 0,
    );
  }
}

@immutable
class HostSettingsDoc {
  const HostSettingsDoc({
    this.defaultMembers = const [],
    this.scribeModel = '',
    this.idleMinutes = 15,
    this.maxParallel = 4,
    this.contextBudgetTokens = 8192,
    this.scribeBatchSeconds = 12,
    this.retentionDays = 0,
    this.retentionTurns = 0,
    this.orchestrator,
    this.ultraMode = false,
    this.revision = 1,
    this.etag = '',
  });

  final List<String> defaultMembers;
  final String scribeModel;
  final int idleMinutes;
  final int maxParallel;
  final int contextBudgetTokens;
  final int scribeBatchSeconds;
  final int retentionDays;
  final int retentionTurns;
  final OrchestratorConfig? orchestrator;
  final bool ultraMode;
  final int revision;
  final String etag;

  factory HostSettingsDoc.fromJson(Json j) => HostSettingsDoc(
        defaultMembers: _strList(j['defaultMembers']),
        scribeModel: j['scribeModel'] as String? ?? '',
        idleMinutes: (j['idleMinutes'] as num?)?.toInt() ?? 15,
        maxParallel: (j['maxParallel'] as num?)?.toInt() ?? 4,
        contextBudgetTokens: (j['contextBudgetTokens'] as num?)?.toInt() ?? 8192,
        scribeBatchSeconds: (j['scribeBatchSeconds'] as num?)?.toInt() ?? 12,
        retentionDays: (j['retentionDays'] as num?)?.toInt() ?? 0,
        retentionTurns: (j['retentionTurns'] as num?)?.toInt() ?? 0,
        ultraMode: j['ultraMode'] == true,
        orchestrator: j['orchestrator'] is Map
            ? OrchestratorConfig.fromJson((j['orchestrator'] as Map).cast<String, Object?>())
            : null,
        revision: (j['revision'] as num?)?.toInt() ?? 1,
        etag: j['etag'] as String? ?? '',
      );
}

@immutable
class HostStorage {
  const HostStorage({
    this.bytes = 0,
    this.walBytes = 0,
    this.sizeSource = 'sqlite_pages',
    this.tables = const [],
  });

  final int bytes;
  final int walBytes;
  final String sizeSource;
  final List<Json> tables;

  factory HostStorage.fromJson(Json j) => HostStorage(
        bytes: (j['bytes'] as num?)?.toInt() ?? 0,
        walBytes: (j['walBytes'] as num?)?.toInt() ?? 0,
        sizeSource: j['sizeSource'] as String? ?? 'sqlite_pages',
        tables: _mapList(j['tables']),
      );
}

@immutable
class UsageGroup {
  const UsageGroup({
    required this.roomId,
    required this.memberId,
    required this.model,
    required this.day,
    this.turns = 0,
    this.measuredTurns = 0,
    this.inputTokens = 0,
    this.cachedInputTokens = 0,
    this.outputTokens = 0,
    this.reasoningOutputTokens = 0,
    this.totalTokens = 0,
    this.durationMs = 0,
  });

  final String roomId;
  final String memberId;
  final String model;
  final String day;
  final int turns;
  final int measuredTurns;
  final int inputTokens;
  final int cachedInputTokens;
  final int outputTokens;
  final int reasoningOutputTokens;
  final int totalTokens;
  final int durationMs;

  factory UsageGroup.fromJson(Json j) => UsageGroup(
        roomId: j['roomId'] as String? ?? '',
        memberId: j['memberId'] as String? ?? '',
        model: j['model'] as String? ?? '',
        day: j['day'] as String? ?? '',
        turns: (j['turns'] as num?)?.toInt() ?? 0,
        measuredTurns: (j['measuredTurns'] as num?)?.toInt() ?? 0,
        inputTokens: (j['inputTokens'] as num?)?.toInt() ?? 0,
        cachedInputTokens: (j['cachedInputTokens'] as num?)?.toInt() ?? 0,
        outputTokens: (j['outputTokens'] as num?)?.toInt() ?? 0,
        reasoningOutputTokens: (j['reasoningOutputTokens'] as num?)?.toInt() ?? 0,
        totalTokens: (j['totalTokens'] as num?)?.toInt() ?? 0,
        durationMs: (j['durationMs'] as num?)?.toInt() ?? 0,
      );
}

@immutable
class UsageReport {
  const UsageReport({
    this.groups = const [],
    this.byRun = const [],
    this.limitsStatus = 'unavailable',
    this.rateLimits,
    this.checkedAt,
  });

  final List<UsageGroup> groups;
  final List<Json> byRun;
  final String limitsStatus;
  final Json? rateLimits;
  final DateTime? checkedAt;

  int get totalTokens => groups.fold(0, (a, b) => a + b.totalTokens);
  int get totalTurns => groups.fold(0, (a, b) => a + b.turns);
  int get totalDurationMs => groups.fold(0, (a, b) => a + b.durationMs);

  factory UsageReport.fromJson(Json j) => UsageReport(
        groups: _mapList(j['groups']).map(UsageGroup.fromJson).toList(),
        byRun: _mapList(j['byRun']),
        limitsStatus: j['limitsStatus'] as String? ?? 'unavailable',
        rateLimits: (j['rateLimits'] as Map?)?.cast<String, Object?>(),
        checkedAt: _optTime(j['checkedAt']),
      );
}

@immutable
class AcpProfile {
  const AcpProfile({
    required this.id,
    required this.name,
    this.vendor = '',
    this.executable = '',
    this.args = const [],
    this.readOnlyArgs,
    this.models = const [],
    this.loginInstructions = '',
    this.enabled = false,
    this.termsAcknowledged = false,
    this.revision = 1,
    this.etag = '',
  });

  final String id;
  final String name;
  final String vendor;
  final String executable;
  final List<String> args;
  final List<String>? readOnlyArgs;
  final List<String> models;
  final String loginInstructions;
  final bool enabled;
  final bool termsAcknowledged;
  final int revision;
  final String etag;

  String get effectiveVendor => vendor.isNotEmpty ? vendor : 'acp:$id';

  factory AcpProfile.fromJson(Json j) => AcpProfile(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? j['id'] as String? ?? '',
        vendor: j['vendor'] as String? ?? '',
        executable: j['executable'] as String? ?? '',
        args: _strList(j['args']),
        readOnlyArgs: j['readOnlyArgs'] is List ? _strList(j['readOnlyArgs']) : null,
        models: _strList(j['models']),
        loginInstructions: j['loginInstructions'] as String? ?? '',
        enabled: j['enabled'] as bool? ?? false,
        termsAcknowledged: j['termsAcknowledged'] as bool? ?? false,
        revision: (j['revision'] as num?)?.toInt() ?? 1,
        etag: j['etag'] as String? ?? '',
      );
}

@immutable
class AutomationRule {
  const AutomationRule({
    required this.id,
    required this.name,
    required this.roomId,
    required this.prompt,
    this.mode = 'direct',
    this.recipients = const [],
    this.timezone = 'Asia/Shanghai',
    this.weekdays = const [1, 2, 3, 4, 5],
    this.time = '09:30',
    this.enabled = true,
    this.revision = 1,
    this.etag = '',
  });

  final String id;
  final String name;
  final String roomId;
  final String prompt;
  final String mode;
  final List<String> recipients;
  final String timezone;
  final List<int> weekdays;
  final String time;
  final bool enabled;
  final int revision;
  final String etag;

  factory AutomationRule.fromJson(Json j) => AutomationRule(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        roomId: j['roomId'] as String? ?? '',
        prompt: j['prompt'] as String? ?? '',
        mode: j['mode'] as String? ?? 'direct',
        recipients: _strList(j['recipients']),
        timezone: j['timezone'] as String? ?? 'Asia/Shanghai',
        weekdays: [
          for (final w in (j['weekdays'] as List? ?? const []))
            if (w is num) w.toInt(),
        ],
        time: j['time'] as String? ?? '09:30',
        enabled: j['enabled'] as bool? ?? true,
        revision: (j['revision'] as num?)?.toInt() ?? 1,
        etag: j['etag'] as String? ?? '',
      );
}

@immutable
class ProactiveConfig {
  const ProactiveConfig({
    required this.roomId,
    this.mode = 'off',
    this.etag = '',
    this.revision = 1,
  });

  final String roomId;
  final String mode;
  final String etag;
  final int revision;

  factory ProactiveConfig.fromJson(Json j) => ProactiveConfig(
        roomId: j['roomId'] as String? ?? '',
        mode: j['mode'] as String? ?? 'off',
        etag: j['etag'] as String? ?? '',
        revision: (j['revision'] as num?)?.toInt() ?? 1,
      );
}

@immutable
class ProactiveSuggestion {
  const ProactiveSuggestion({
    required this.id,
    required this.roomId,
    this.memberId,
    this.kind = '',
    this.reason = '',
    this.state = 'observed',
    this.reviewed = false,
    this.createdAt,
  });

  final String id;
  final String roomId;
  final String? memberId;
  final String kind;
  final String reason;
  final String state;
  final bool reviewed;
  final DateTime? createdAt;

  factory ProactiveSuggestion.fromJson(Json j) => ProactiveSuggestion(
        id: j['id'] as String? ?? '',
        roomId: j['roomId'] as String? ?? '',
        memberId: j['memberId'] as String?,
        kind: j['kind'] as String? ?? '',
        reason: j['reason'] as String? ?? '',
        state: j['state'] as String? ?? 'observed',
        reviewed: j['reviewed'] as bool? ?? false,
        createdAt: _optTime(j['createdAt']),
      );
}
