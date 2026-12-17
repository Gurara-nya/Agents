import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import '../core/diagnostics.dart';
import '../core/format.dart';
import '../data/backend.dart';
import '../data/events.dart';
import '../data/models.dart';
import 'composer_draft.dart';
import 'turn_process.dart';

/// 单个专题圆桌的客户端状态：
/// * F1：完整 message.updated 补丁合并、revision 单调递增、deliveryRecords 跟踪；
/// * F2：按帧合并（SchedulerBinding）+ StringBuffer 流式 delta 累加 + offset 去重与缺口重拉；
/// * F3：历史分页（before / roundId / around）、服务端轮次摘要、rooms/view 偏好同步与窗口上限裁剪；
/// * F5 / F11：消息附件发送与模型提问卡状态同步。
class RoomController extends ChangeNotifier {
  RoomController({
    required this.roomId,
    required this.backend,
    this.onSnapshot,
    this.capabilities = const HostCapabilities(),
    ComposerDraft? draft,
  }) : draft = draft ?? ComposerDraft();

  final ComposerDraft draft;

  static const int maxLoadedMessages = 1000;

  final String roomId;
  final void Function(RoomSnapshot)? onSnapshot;
  final HostCapabilities capabilities;
  int _snapshotCursor = 0;
  int _loadGeneration = 0;
  final RoomBackend backend;
  Completer<void>? _initialReady;
  int _viewEdits = 0;
  final _runReads = <String, Future<OrchestratorRun?>>{};
  final _wantedRunRevision = <String, int>{};
  final _unversionedRunChanges = <String>{};
  SendMessageRequest? _unconfirmedSend;

  bool loading = true;
  bool hasSnapshot = false;
  bool loadingOlder = false;
  bool hasMoreHistory = false;
  String? _nextBefore;
  Object? error;
  TaskInfo? task;
  BoardSnapshot? board;
  List<MinuteEntry> minutes = const [];
  List<Artifact> artifacts = const [];
  List<ApprovalRequest> approvals = const [];
  List<QuestionRequest> questions = const [];
  List<RoundSummary> serverRounds = const [];
  List<WorkPlan> plans = const [];
  List<CodeReview> reviews = const [];
  List<MemoryProposal> memoryProposals = const [];

  /// 0.9 圆桌指挥者：本圆桌运行摘要列表、完整运行详情与审计日志缓存。
  List<RunSummary> runs = const [];
  String? runsNextBefore;
  bool loadingMoreRuns = false;
  bool loadingRuns = false;
  int _runListRequest = 0;
  Object? runListError;
  final runReadErrors = <String, Object>{};
  final Map<String, OrchestratorRun> runDetails = {};
  final Map<String, List<RunLogEntry>> runLogs = {};
  final Map<String, int?> runLogsNextBefore = {};
  final selectedRunId = ValueNotifier<String?>(null);

  List<RunSummary> get activeRuns => runs.where((r) => r.state.isLive).toList();
  OrchestratorRun? get selectedRun => selectedRunId.value == null ? null : runDetails[selectedRunId.value!];
  RunSummary? get selectedRunSummary =>
      selectedRunId.value == null ? null : runs.where((r) => r.id == selectedRunId.value).firstOrNull;
  int get pendingOrchestratorItems => runs.fold(0, (a, b) => a + b.pendingUserItemCount);

  String? minutesCursor;
  int? artifactsNextOffset;
  String? pendingApprovalsCursor;
  String? resolvedApprovalsCursor;
  bool loadingMoreMinutes = false;
  bool loadingMoreArtifacts = false;
  bool loadingMoreApprovals = false;
  final Set<String> _loadingArtifacts = {};

  final List<String> _order = [];
  final Map<String, ValueNotifier<Message>> _messages = {};
  final _removedIds = <String>{};
  final _queue = ValueNotifier<List<Message>>(const []);
  bool _hasLegacyPosts = false;
  final List<BackendEvent> _buffer = [];
  bool _replaying = false;
  bool _roundsDirty = false;
  final Map<String, _PendingDelta> _pendingDeltas = {};
  final _bodyLengths = Expando<int>();
  final Set<String> _resyncingMessages = {};
  final Set<String> _repeatMessageSync = {};
  bool _deltaFrameScheduled = false;
  Timer? _viewSyncTimer;
  bool _suppressViewSync = false;
  bool _disposed = false;

  /// 打开群之后新到的消息，用于入场动画。
  final Set<String> fresh = {};

  /// 输入框上方的“回复”引用条。
  final replyTo = ValueNotifier<Message?>(null);

  /// 跳转并高亮的消息 ID。
  final highlight = ValueNotifier<String?>(null);

  /// 右栏“产物与差异”页正在查看的产物。
  final selectedArtifact = ValueNotifier<String?>(null);

  // ---------------------------------------------------------------------------
  // 时间线：轮次、筛选与折叠
  // ---------------------------------------------------------------------------

  List<TimelineRound> _rounds = const [];
  final Map<String, String> _roundOf = {};
  final Map<String, String> _foldedInto = {};
  final Map<String, List<ValueNotifier<Message>>> _companionPosts = {};
  String? _pendingJumpId;

  /// 按轮次组织的时间线（正序）。一轮 = 你的一条发言 + 它引发的全部成员回复与系统事件。
  List<TimelineRound> get rounds => _rounds;
  String? roundOf(String messageId) => _roundOf[effectiveMessageId(messageId)];

  /// 若某条消息（例如同回合内 `send_message` 面向用户/全群发出的伴随 `post_*`）已折叠进所属回合消息，
  /// 返回其宿主回合消息 ID；否则返回原 ID。
  String effectiveMessageId(String messageId) => _foldedInto[messageId] ?? messageId;

  /// 与某条回合回复折叠合并的同回合伴随消息（例如 `meta.producerTurnKey` 指向本回合的 `post_*`）。
  List<ValueNotifier<Message>> companionPostsOf(String messageId) => _companionPosts[messageId] ?? const [];

  /// 回合里点名其他成员交流 / 质疑 / 求助的消息（`meta.call`）。它们也并在回合卡片里，但单独画成“点名”块，
  /// 不并进正文、不算回合小结，收件人也不并进卡片头部。
  List<ValueNotifier<Message>> callPostsOf(String messageId) => [
        for (final c in _companionPosts[messageId] ?? const <ValueNotifier<Message>>[])
          if (c.value.call != null) c,
      ];

  /// 并进正文的伴随发言（去掉点名消息）。
  List<ValueNotifier<Message>>? _bodyCompanions(String messageId) {
    final all = _companionPosts[messageId];
    if (all == null || all.every((c) => c.value.call == null)) return all;
    return [for (final c in all) if (c.value.call == null) c];
  }

  static String _normText(String s) => s.trim().replaceAll(RegExp(r'\s+'), ' ');

  /// 回合的最终答复是不是对同回合 send_message 发言的“小结”（例如“已在圆桌回复……（post_…）”）：
  /// 提到了伴随消息的 ID，或不比最长的伴随发言更长。进行中的回合不判定，避免正文来回跳。
  bool _isTurnReport(Message m, List<ValueNotifier<Message>> companions) {
    if (m.isStreaming) return false;
    final own = _normText(m.body);
    if (own.isEmpty) return false;
    if (companions.any((c) => own.contains(c.value.id))) return true;
    var longest = 0;
    for (final c in companions) {
      final len = _normText(c.value.body).length;
      if (len > longest) longest = len;
    }
    return longest > 0 && own.length <= longest;
  }

  /// 回合回复的最终展示正文：并入同回合伴随发言并去重，一个模型一轮只显示一份正文。
  /// 伴随发言是正文、最终答复只是小结时，小结改由 [turnReportOf] 单独提供。
  String effectiveBodyOf(Message m) {
    final companions = _bodyCompanions(m.id);
    if (companions == null || companions.isEmpty) return m.body;
    final report = _isTurnReport(m, companions);
    final parts = <String>[];
    final seen = <String>{};
    void add(String raw) {
      final text = raw.trim();
      if (text.isEmpty) return;
      final norm = _normText(text);
      if (seen.any((s) => s.contains(norm))) return;
      seen.add(norm);
      parts.add(text);
    }

    // 按时间顺序：回合中途发出的消息在前，最终答复（不只是小结时）在后。
    for (final c in companions) {
      add(c.value.body);
    }
    if (!report) add(m.body);
    return parts.isEmpty ? m.body : parts.join('\n\n');
  }

  /// 回合小结：同回合用 send_message 发了正文时，最终答复（“已发送 / 已完成……”）折叠显示在卡片底部。
  String? turnReportOf(Message m) {
    final companions = _bodyCompanions(m.id);
    if (companions == null || companions.isEmpty || !_isTurnReport(m, companions)) return null;
    final own = m.body.trim();
    final norm = _normText(own);
    if (own.isEmpty || companions.any((c) => _normText(c.value.body).contains(norm))) return null;
    return own;
  }

  /// 回合卡片的收件人：回合本身与同回合伴随消息的收件人合并（去掉自己；有具体对象时去掉 system）。
  List<String> effectiveRecipientsOf(Message m) {
    final companions = _bodyCompanions(m.id);
    if (companions == null || companions.isEmpty) return m.to;
    final all = <String>{
      ...m.to,
      for (final c in companions) ...c.value.to,
    }..remove(m.authorId);
    if (all.length > 1) all.remove(systemId);
    return all.toList();
  }

  /// 回合回复的有效附件 ID（含已折叠同回合伴随消息的附件，去重保序）。
  List<String> effectiveAttachmentIdsOf(Message m) {
    final companions = _companionPosts[m.id];
    if (companions == null || companions.isEmpty) return m.attachmentIds;
    return [
      ...{
        ...m.attachmentIds,
        for (final c in companions) ...c.value.attachmentIds,
      },
    ];
  }

  /// 回合回复的有效产物 ID（含已折叠同回合伴随消息的产物，去重保序）。
  List<String> effectiveArtifactIdsOf(Message m) {
    final companions = _companionPosts[m.id];
    if (companions == null || companions.isEmpty) return m.artifactIds;
    return [
      ...{
        ...m.artifactIds,
        for (final c in companions) ...c.value.artifactIds,
      },
    ];
  }

  /// 尚未载入完整消息的更早轮次摘要（来自 `GET rooms/{r}/rounds`）。
  List<RoundSummary> get unloadedOlderRounds {
    final loadedIds = {for (final r in _rounds) r.id};
    return [for (final s in serverRounds) if (!loadedIds.contains(s.id)) s];
  }

  /// 只看这些作者（空集合表示全部）。
  final authorFilter = ValueNotifier<Set<String>>(const {});

  /// 是否显示交接、暂停等系统事件。
  final showEvents = ValueNotifier<bool>(true);

  /// 轮次折叠状态变化时递增。
  final foldTick = ValueNotifier<int>(0);
  final Map<String, bool> _roundCollapsed = {};

  bool get filtering => authorFilter.value.isNotEmpty;

  /// 默认只展开最近两轮；进行中的轮次永远展开；用户手动折叠 / 展开后以用户为准。
  bool isRoundCollapsed(TimelineRound r) {
    final explicit = _roundCollapsed[r.id];
    if (explicit != null) return explicit;
    final i = _rounds.indexOf(r);
    return r.items.isNotEmpty && i >= 0 && i < _rounds.length - 2 && !r.active;
  }

  void setRoundCollapsed(String id, bool collapsed) {
    _roundCollapsed[id] = collapsed;
    foldTick.value++;
    _scheduleViewSync();
  }

  /// 折叠除最新一轮以外的所有轮次。
  void collapseEarlier() {
    for (final r in _rounds) {
      _roundCollapsed[r.id] = r != _rounds.lastOrNull && r.items.isNotEmpty && !r.active;
    }
    foldTick.value++;
    _scheduleViewSync();
  }

  void expandAll() {
    for (final r in _rounds) {
      _roundCollapsed[r.id] = false;
    }
    foldTick.value++;
    _scheduleViewSync();
  }

  void setShowEvents(bool show) {
    if (showEvents.value == show) return;
    showEvents.value = show;
    _scheduleViewSync();
  }

  /// 切换“只看某位”；exclusive 为真时只保留这一位。
  void toggleAuthor(String id, {bool exclusive = false}) {
    final next = {...authorFilter.value};
    if (exclusive) {
      authorFilter.value = next.length == 1 && next.contains(id) ? const {} : {id};
    } else {
      if (!next.remove(id)) next.add(id);
      authorFilter.value = next;
    }
    _scheduleViewSync();
    if (authorFilter.value.isNotEmpty && hasMoreHistory && capabilities.messagesRounds) {
      unawaited(_fetchFilteredHistory(authorFilter.value.toList()));
    }
  }

  void clearFilter() {
    if (authorFilter.value.isEmpty) return;
    authorFilter.value = const {};
    _scheduleViewSync();
  }

  Future<void> _fetchFilteredHistory(List<String> authors) async {
    try {
      final page = await backend.listMessages(
        roomId,
        authorIds: authors,
        includeRoots: true,
        limit: 120,
      );
      if (_disposed || page.items.isEmpty) return;
      _mergeMessages(page.items, prune: false);
    } on Object catch (e) {
      DiagLog.record('room.filterFetch', e);
    }
  }

  void _scheduleViewSync() {
    if (_suppressViewSync || !capabilities.roomsView || _disposed) return;
    _viewEdits++;
    _viewSyncTimer?.cancel();
    _viewSyncTimer = Timer(const Duration(milliseconds: 450), () {
      if (_disposed) return;
      final patch = <String, Object?>{
        'authorFilter': authorFilter.value.toList(),
        'showEvents': showEvents.value,
        'rounds': Map<String, bool>.from(_roundCollapsed),
      };
      unawaited(backend.patchRoomView(roomId, patch).then((_) {}, onError: (Object e) {
        DiagLog.record('room.patchView', e);
      }));
    });
  }

  /// 某条消息在当前筛选下是否可见。
  bool visible(Message m) {
    if (m.isEvent) return showEvents.value && !filtering;
    return !filtering || authorFilter.value.contains(m.authorId);
  }

  /// 按作者统计已加载的发言条数（用于筛选提示；已折叠进回合的伴随消息不重复计数）。
  int countBy(Set<String> authors) => _messages.values
      .where((n) => !n.value.isEvent && !_foldedInto.containsKey(n.value.id) && authors.contains(n.value.authorId))
      .length;

  void _rebuildRounds() {
    if (_replaying) {
      _roundsDirty = true;
      return;
    }
    final rounds = <TimelineRound>[];
    final byId = <String, TimelineRound>{};
    _roundOf.clear();
    _foldedInto.clear();
    _companionPosts.clear();
    _hasLegacyPosts = false;
    final queued = <Message>[];

    // 预索引：turnKey -> 回合消息 ID、被引用的消息 ID、跨成员交接来源 ID。
    final byTurnKey = <String, String>{};
    Map<(String, bool, String, String), (int, String)>? legacyParents;
    final repliedTo = <String>{};
    final handoffSources = <String>{};
    for (final id in _order) {
      final m = _messages[id]?.value;
      if (m == null) continue;
      if (m.canRecall) queued.add(m);
      if (!m.isEvent && !m.isUser) {
        final tk = m.processRef?.turnKey;
        if (tk != null && tk.isNotEmpty) byTurnKey[tk] = m.id;
      }
      if (m.replyToId != null) repliedTo.add(m.replyToId!);
      if (m.isEvent && m.meta['type'] == 'handoff') {
        final src = m.meta['fromMessageId'];
        final to = m.meta['to'];
        if (src is String && src.isNotEmpty && to != userId) {
          handoffSources.add(src);
        }
      }
    }

    // 一位成员的一个回合只显示为一张卡片：回合里调用 send_message 发出的消息（meta.producerTurnKey 指向本回合，
    // 无论发给谁、是否被接力引用）都并进这个回合。宿主会把回合的最终答复也公开发布，
    // 所以不合并时，同一个模型一轮会出现“正文一条 + 『已发送……』小结一条”两条回复。
    // 被引用的已合并消息通过 effectiveMessageId 映射回回合卡片（时间线归轮、回合流程连线、跳转）。
    for (final id in _order) {
      final n = _messages[id];
      if (n == null) continue;
      final m = n.value;
      if (m.isEvent || m.isUser || m.processRef != null) continue;

      String? parentId;
      final producerKey = m.meta['producerTurnKey'];
      final legacy = producerKey is! String || producerKey.isEmpty;
      // 旧宿主没有回填 producerTurnKey 时只按正文一致判断，且不动发给其他成员 / 被接力引用的消息。
      if (legacy && m.to.any((target) => target != userId && target != m.authorId)) continue;
      if (legacy && (repliedTo.contains(m.id) || handoffSources.contains(m.id))) continue;
      if (!legacy) {
        final cand = byTurnKey[producerKey] ?? (_messages.containsKey(producerKey) ? producerKey : null);
        final parent = cand == null ? null : _messages[cand]?.value;
        if (parent != null &&
            parent.id != m.id &&
            !parent.isEvent &&
            !parent.isUser &&
            parent.authorId == m.authorId) {
          parentId = parent.id;
        }
      } else if (m.id.startsWith('post_')) {
        _hasLegacyPosts = true;
        if (m.body.trim().isEmpty) continue;
        // Old posts match the earliest turn with the same author, body and round or reply parent.
        legacyParents ??= _legacyParents();
        final norm = _normText(m.body);
        final byRound = m.roundId == null ? null : legacyParents[(m.authorId, true, m.roundId!, norm)];
        final byReply = m.replyToId == null ? null : legacyParents[(m.authorId, false, m.replyToId!, norm)];
        parentId = byRound == null || (byReply != null && byReply.$1 < byRound.$1) ? byReply?.$2 : byRound.$2;
      }
      if (parentId != null) {
        _foldedInto[m.id] = parentId;
        (_companionPosts[parentId] ??= []).add(n);
      }
    }

    TimelineRound? latest;
    for (final id in _order) {
      if (_foldedInto.containsKey(id)) continue;
      final n = _messages[id];
      if (n == null) continue;
      final m = n.value;
      TimelineRound? target = m.roundId == null ? null : byId[m.roundId!];
      if (target == null && m.isUser && !m.isEvent) {
        final r = TimelineRound(id: m.roundId ?? m.id, root: n, start: m.createdAt);
        rounds.add(r);
        byId[r.id] = r;
        _roundOf[m.id] = r.id;
        latest = r;
        continue;
      }
      if (target == null && m.replyToId != null) {
        final rid = _roundOf[effectiveMessageId(m.replyToId!)];
        if (rid != null) target = byId[rid];
      }
      // A deleted root (or one outside this page) must not attach its replies
      // to the previous question.
      if (target == null && m.roundId != null) {
        target = TimelineRound(id: m.roundId!, start: m.createdAt);
        rounds.add(target);
        byId[target.id] = target;
        latest = target;
      }
      target ??= latest;
      if (target == null) {
        target = TimelineRound(id: 'round:${m.id}', start: m.createdAt);
        rounds.add(target);
        byId[target.id] = target;
        latest = target;
      }
      target.items.add(n);
      _roundOf[m.id] = target.id;
    }
    for (final entry in _foldedInto.entries) {
      final parentRound = _roundOf[entry.value];
      if (parentRound != null) _roundOf[entry.key] = parentRound;
    }
    _rounds = rounds;
    _publishQueue(queued.reversed.toList(growable: false));
  }

  Map<(String, bool, String, String), (int, String)> _legacyParents() {
    final result = <(String, bool, String, String), (int, String)>{};
    for (final (index, id) in _order.indexed) {
      final m = _messages[id]!.value;
      if (m.isEvent || m.isUser || m.processRef == null || m.body.trim().isEmpty) continue;
      final text = _normText(m.body);
      if (m.roundId case final key?) result.putIfAbsent((m.authorId, true, key, text), () => (index, id));
      if (m.replyToId case final key?) result.putIfAbsent((m.authorId, false, key, text), () => (index, id));
    }
    return result;
  }

  // ---------------------------------------------------------------------------
  // 回合过程（按 turnKey 缓存，卡片可见时按需读取）
  // ---------------------------------------------------------------------------

  final Map<String, TurnProcess> _processes = {};
  final processEvent = ValueNotifier<ProcessUpdated?>(null);

  TurnProcess process(String turnKey, {ProcessSummary? initialSummary}) {
    final p = _processes.putIfAbsent(
      turnKey,
      () => TurnProcess(
        backend: backend,
        roomId: roomId,
        turnKey: turnKey,
        initialSummary: initialSummary,
        capabilities: capabilities,
      ),
    );
    if (initialSummary != null) p.adoptSummary(initialSummary, notify: false);
    return p;
  }

  int get count => _order.length;

  ValueListenable<List<Message>> get queue => _queue;
  List<Message> get queuedMessages => _queue.value;

  void _publishQueue(List<Message> next) {
    if (!listEquals(next, _queue.value)) _queue.value = List.unmodifiable(next);
  }

  // Delivery updates touch only the pending items, independent of history size.
  void _updateQueue(Message before, Message after) {
    if (!before.canRecall && !after.canRecall) return;
    final items = _queue.value.where((m) => m.id != after.id).toList();
    if (after.canRecall) {
      final index = items.indexWhere((m) => !m.createdAt.isAfter(after.createdAt));
      items.insert(index < 0 ? items.length : index, after);
    }
    _publishQueue(items);
  }

  bool get hasLocalWork => pending.isNotEmpty ||
      runs.any((r) => r.state == RunState.compiling || r.state == RunState.running) ||
      _messages.values.any((n) => n.value.isStreaming || n.value.deliveries.values.any(
        (s) => s == DeliveryState.queued || s == DeliveryState.working || s == DeliveryState.delivered,
      ));

  /// 0 表示最新一条（聊天列表倒序排布）。
  ValueNotifier<Message> newest(int index) => _messages[_order[_order.length - 1 - index]]!;
  ValueNotifier<Message>? byId(String id) => _messages[id];
  ValueNotifier<Message>? byTurnKey(String turnKey) =>
      _messages[turnKey] ?? _messages.values.where((n) => n.value.processRef?.turnKey == turnKey).firstOrNull;
  int newestIndexOf(String id) {
    final i = _order.indexOf(id);
    return i < 0 ? -1 : _order.length - 1 - i;
  }

  Artifact? artifact(String? id) => id == null ? null : artifacts.where((a) => a.id == id).firstOrNull;
  List<ApprovalRequest> get pending => approvals.where((a) => a.isPending).toList();
  List<QuestionRequest> get pendingQuestions => questions.where((q) => q.isPending).toList();
  List<WorkPlan> get pendingPlans => plans.where((p) => p.isPending).toList();
  List<MemoryProposal> get pendingMemoryProposals => memoryProposals.where((p) => p.isPending).toList();

  /// 需要用户注意的失败/待核对/阻塞消息（供注意力收件箱聚合）。
  List<Message> get attentionMessages => [
        for (final id in _order.reversed)
          if (!_foldedInto.containsKey(id))
            if (_messages[id]?.value case final m?)
              if (!m.isEvent &&
                  (m.state == MessageState.failed ||
                      m.state == MessageState.uncertain ||
                      m.purpose == 'blocker' ||
                      m.purpose == 'decision_needed'))
                m,
      ];

  /// 将双轨纪要按 milestoneId 与时间锚点（alignedAt）对齐分组，最新节点在最下方（正序时间轴）。
  List<AlignedMilestone> get alignedMilestones {
    final sorted = List.of(minutes)
      ..sort((a, b) {
        final cmp = a.alignedAt.compareTo(b.alignedAt);
        return cmp != 0 ? cmp : a.seq.compareTo(b.seq);
      });
    final map = <String, _MilestoneAcc>{};
    for (final e in sorted) {
      final acc = map.putIfAbsent(e.milestoneId, () => _MilestoneAcc(e.milestoneId, e.alignedAt, e.kind));
      switch (e.track) {
        case MinuteTrack.participant:
          acc.participant.add(e);
        case MinuteTrack.scribe:
          acc.scribe.add(e);
        case MinuteTrack.user:
          acc.user.add(e);
      }
    }
    return [
      for (final a in map.values)
        AlignedMilestone(
          milestoneId: a.id,
          alignedAt: a.alignedAt,
          kind: a.kind,
          participantEntries: List.unmodifiable(a.participant),
          scribeEntries: List.unmodifiable(a.scribe),
          userEntries: List.unmodifiable(a.user),
        ),
    ];
  }

  /// 返回与指定轮次关联的轻量书记员记录（优先按 refMessageIds 关联，其次按时间锚点落在本轮区间内）。
  List<MinuteEntry> scribeMinutesForRound(TimelineRound round) {
    final ids = <String>{
      if (round.root != null) round.root!.value.id,
      for (final n in round.items) ...[
        n.value.id,
        for (final c in companionPostsOf(n.value.id)) c.value.id,
      ],
    };
    final idx = _rounds.indexOf(round);
    final nextStart = (idx >= 0 && idx + 1 < _rounds.length) ? _rounds[idx + 1].start : null;
    final out = <MinuteEntry>[];
    for (final e in minutes) {
      if (e.track != MinuteTrack.scribe) continue;
      if (e.refMessageIds.isNotEmpty) {
        if (e.refMessageIds.any(ids.contains)) out.add(e);
      } else if (!e.alignedAt.isBefore(round.start) && (nextStart == null || e.alignedAt.isBefore(nextStart))) {
        out.add(e);
      }
    }
    out.sort((a, b) {
      final cmp = a.alignedAt.compareTo(b.alignedAt);
      return cmp != 0 ? cmp : a.seq.compareTo(b.seq);
    });
    return out;
  }

  Future<void> open() {
    if (_initialReady == null) {
      _initialReady = Completer<void>();
      unawaited(load());
    }
    return _initialReady!.future;
  }

  void _finishOpening() {
    final ready = _initialReady;
    if (ready != null && !ready.isCompleted) ready.complete();
  }

  void invalidateLoad() {
    _loadGeneration++;
    _finishOpening();
  }

  Future<void> load() async {
    final generation = ++_loadGeneration;
    final viewEdits = _viewEdits;
    final bounded = capabilities.snapshotV2 || capabilities.messagesRounds;
    loading = true;
    error = null;
    if (_pendingDeltas.isNotEmpty) flushPendingDeltas();
    _notify();
    final fresh = backend.loadRoom(roomId, bounded: bounded);
    unawaited(fresh.then((_) {}, onError: (Object _) {}));
    if (!hasSnapshot) {
      // 先显示本机缓存（上次打开时的样子），同时照常向主机读取；主机的回复到了再换上。
      // 在那之前 loading 仍为 true：这期间到达的事件先攒着，换上新快照后再按游标补上。
      try {
        final cached = await backend.cachedRoom(roomId, bounded: bounded);
        if (cached != null && !_disposed && generation == _loadGeneration && !hasSnapshot) {
          _applySnapshot(cached, viewEdits);
          hasSnapshot = true;
          showingCache = true;
          _notify();
        }
      } on Object catch (e) {
        DiagLog.record('room.cache:$roomId', e);
      }
    }
    try {
      final snap = await fresh;
      if (_disposed || generation != _loadGeneration) return;
      onSnapshot?.call(snap);
      _applySnapshot(snap, viewEdits);
      showingCache = false;
      loading = false;
      hasSnapshot = true;
      _replayBuffered();
      if (snap.view == null && capabilities.roomsView) unawaited(_loadViewPrefs(generation, viewEdits));
      if (snap.roundsPage == null && capabilities.messagesRounds) unawaited(_loadInitialRounds(generation));
      if (capabilities.plansGate) unawaited(_loadPlans(generation));
      if (capabilities.reviews) unawaited(_loadReviews(generation));
      if (capabilities.roomsMemory) unawaited(_loadMemoryProposals(generation));
      if (capabilities.orchestratorV1 || backend.isDemo) unawaited(_loadRuns(generation));
      if (selectedArtifact.value != null) unawaited(ensureArtifactDiff(selectedArtifact.value!));
      final pendingJump = _pendingJumpId;
      _pendingJumpId = null;
      if (pendingJump != null) {
        unawaited(jumpTo(pendingJump));
      }
    } on Object catch (e) {
      if (_disposed) return;
      if (generation != _loadGeneration) return;
      DiagLog.record('room.load:$roomId', e);
      error = e;
      loading = false;
      if (hasSnapshot) {
        _replayBuffered();
      }
    }
    _finishOpening();
    _notify();
  }

  /// 正在显示本机缓存（主机的最新快照还没到）。
  bool showingCache = false;

  /// 主机每次改动消息都会提高 revision 并更新 updatedAt；流式草稿和实时工具调用另外比对。
  static bool _sameMessage(Message a, Message b) =>
      identical(a, b) ||
      (a.revision == b.revision &&
          a.updatedAt == b.updatedAt &&
          a.state == b.state &&
          a.body == b.body &&
          a.thoughts == b.thoughts &&
          a.toolCalls.length == b.toolCalls.length);

  void _applySnapshot(RoomSnapshot snap, int viewEdits) {
    _snapshotCursor = snap.cursor;
    final oldMessages = Map<String, ValueNotifier<Message>>.of(_messages);
    _order.clear();
    _messages.clear();
    for (final m in snap.messages) {
      if (_removedIds.contains(m.id) || m.meta['removed'] != null) continue;
      final existing = _messages[m.id];
      if (existing != null) {
        if (m.revision >= existing.value.revision) {
          existing.value = m;
        }
        continue;
      }
      _order.add(m.id);
      final reused = oldMessages.remove(m.id);
      if (reused != null) {
        // 本机缓存换成主机快照时，没变的消息不重建（打开圆桌那一帧就不会因为整屏重排而卡一下）。
        if (!_sameMessage(reused.value, m)) reused.value = m;
        _messages[m.id] = reused;
      } else {
        _messages[m.id] = ValueNotifier(m);
      }
    }
    for (final stale in oldMessages.values) {
      stale.dispose();
    }
    _rebuildRounds();
    task = snap.task;
    board = snap.board;
    minutes = snap.minutes;
    artifacts = snap.artifacts;
    approvals = snap.approvals;
    questions = snap.questions;
    minutesCursor = snap.minutesCursor;
    artifactsNextOffset = snap.artifactsNextOffset;
    pendingApprovalsCursor = snap.pendingApprovalsCursor;
    resolvedApprovalsCursor = snap.resolvedApprovalsCursor;
    runs = snap.activeRuns;
    runsNextBefore = snap.runsNextBefore;
    if (runs.isNotEmpty) {
      selectedRunId.value ??= (activeRuns.firstOrNull ?? runs.first).id;
    }
    selectedArtifact.value ??= artifacts.isEmpty ? null : artifacts.first.id;
    _nextBefore = _order.isEmpty ? null : _order.first;
    hasMoreHistory = capabilities.messagesRounds && snap.messages.length >= 80;
    if (snap.view case final prefs?) {
      if (_viewEdits == viewEdits) _applyViewPrefs(prefs);
    }
    if (snap.roundsPage case final page?) _applyRoundPage(page);
  }

  void _applyViewPrefs(RoomViewPrefs prefs) {
    _suppressViewSync = true;
    try {
      final filter = prefs.authorFilter.toSet();
      if (!setEquals(authorFilter.value, filter)) authorFilter.value = filter;
      showEvents.value = prefs.showEvents;
      if (!mapEquals(_roundCollapsed, prefs.rounds)) {
        _roundCollapsed..clear()..addAll(prefs.rounds);
        foldTick.value++;
      }
    } finally {
      _suppressViewSync = false;
    }
  }

  Future<void> _loadViewPrefs(int generation, int viewEdits) async {
    try {
      final prefs = await backend.getRoomView(roomId);
      if (_disposed || generation != _loadGeneration || viewEdits != _viewEdits) return;
      _applyViewPrefs(prefs);
    } on Object catch (e) {
      DiagLog.record('room.getView', e);
    }
  }

  void _applyRoundPage(RoundsPage page) {
    serverRounds = page.items;
    final loaded = {for (final r in _rounds) r.id};
    if (page.nextBefore != null || page.items.any((r) => !loaded.contains(r.id))) hasMoreHistory = true;
  }

  Future<void> _loadInitialRounds(int generation) async {
    try {
      final page = await backend.listRounds(roomId, limit: 30);
      if (_disposed || generation != _loadGeneration) return;
      _applyRoundPage(page);
      _notify();
    } on Object catch (e) {
      DiagLog.record('room.listRounds', e);
    }
  }

  Future<void> _loadPlans(int generation) async {
    try {
      final items = await backend.listPlans(roomId);
      if (_disposed || generation != _loadGeneration) return;
      plans = items;
      _notify();
    } on Object catch (e) {
      DiagLog.record('room.listPlans', e);
    }
  }

  Future<void> _loadReviews(int generation) async {
    try {
      final items = await backend.listReviews(roomId);
      if (_disposed || generation != _loadGeneration) return;
      reviews = items;
      _notify();
    } on Object catch (e) {
      DiagLog.record('room.listReviews', e);
    }
  }

  Future<void> _loadMemoryProposals(int generation) async {
    try {
      final items = await backend.listMemoryProposals(roomId);
      if (_disposed || generation != _loadGeneration) return;
      memoryProposals = items;
      _notify();
    } on Object catch (e) {
      DiagLog.record('room.listMemoryProposals', e);
    }
  }

  Future<void> refreshPlans() => _loadPlans(_loadGeneration);
  Future<void> refreshReviews() => _loadReviews(_loadGeneration);
  Future<void> refreshMemoryProposals() => _loadMemoryProposals(_loadGeneration);

  Future<void> _loadRuns(int generation) async {
    final request = ++_runListRequest;
    loadingRuns = true;
    runListError = null;
    _notify();
    final before = {for (final run in runs) run.id: run.revision};
    try {
      final page = await backend.listRuns(roomId, limit: 30);
      if (_disposed || generation != _loadGeneration || request != _runListRequest) return;
      final current = {for (final run in runs) run.id: run};
      final listed = {for (final run in page.runs) run.id};
      runs = [
        for (final run in runs)
          if (!listed.contains(run.id) && before[run.id] != run.revision) run,
        for (final run in page.runs)
          if ((current[run.id]?.revision ?? -1) > run.revision) current[run.id]! else run,
      ];
      runsNextBefore = page.nextBefore;
      final preferred = selectedRunId.value != null && runs.any((r) => r.id == selectedRunId.value)
          ? selectedRunId.value
          : (activeRuns.firstOrNull ?? runs.firstOrNull)?.id;
      selectedRunId.value = preferred;
      _notify();
      if (preferred != null) {
        await Future.wait([refreshRun(preferred), refreshRunLogs(preferred)]);
      }
      // 预加载活跃草案安排卡，便于时间线直接渲染安排卡。
      for (final r in runs.where((e) => e.state == RunState.draft || e.state == RunState.running).take(3)) {
        if (!runDetails.containsKey(r.id)) {
          unawaited(refreshRun(r.id));
        }
      }
    } on Object catch (e) {
      if (_disposed || generation != _loadGeneration || request != _runListRequest) return;
      runListError = e;
      DiagLog.record('room.listRuns', e);
    } finally {
      if (request == _runListRequest) {
        loadingRuns = false;
        _notify();
      }
    }
  }

  Future<void> refreshRuns() => _loadRuns(_loadGeneration);

  Future<void> loadMoreRuns() async {
    if (_disposed || loadingMoreRuns || runsNextBefore == null) return;
    loadingMoreRuns = true;
    _notify();
    try {
      final page = await backend.listRuns(roomId, before: runsNextBefore, limit: 30);
      if (_disposed) return;
      runsNextBefore = page.nextBefore;
      final seen = {for (final r in runs) r.id};
      runs = [...runs, for (final r in page.runs) if (!seen.contains(r.id)) r];
    } on Object catch (e) {
      DiagLog.record('room.loadMoreRuns', e);
    } finally {
      loadingMoreRuns = false;
      _notify();
    }
  }

  Future<void> selectRun(String runId) async {
    selectedRunId.value = runId;
    _notify();
    await Future.wait([refreshRun(runId), refreshRunLogs(runId)]);
  }

  Future<OrchestratorRun?> refreshRun(String runId, {int? revision}) {
    if (_disposed) return Future.value();
    if (revision != null && revision > 0) {
      final known = runDetails[runId];
      if (known != null && known.revision >= revision) return Future.value(known);
      if (revision > (_wantedRunRevision[runId] ?? 0)) _wantedRunRevision[runId] = revision;
    } else if (revision != null && _runReads.containsKey(runId)) {
      _unversionedRunChanges.add(runId);
    }
    return _runReads.putIfAbsent(runId, () => _readRun(runId).whenComplete(() {
      _runReads.remove(runId);
      _wantedRunRevision.remove(runId);
      _unversionedRunChanges.remove(runId);
    }));
  }

  Future<OrchestratorRun?> _readRun(String runId) async {
    runReadErrors.remove(runId);
    var retriedRevision = 0;
    try {
      while (!_disposed) {
        final full = await backend.getRun(roomId, runId);
        if (_disposed) return full;
        _storeRun(full);
        final wanted = _wantedRunRevision[runId] ?? 0;
        if (_unversionedRunChanges.remove(runId)) continue;
        if (wanted > full.revision && wanted > retriedRevision) {
          retriedRevision = wanted;
          continue;
        }
        return full;
      }
      return null;
    } on Object catch (e) {
      if (!_disposed) {
        runReadErrors[runId] = e;
        _notify();
      }
      DiagLog.record('room.getRun:$runId', e);
      return null;
    }
  }

  Future<void> refreshRunLogs(String runId, {int? beforeSeq, String? kind}) async {
    final atStart = runLogs[runId]?.lastOrNull?.seq ?? 0;
    try {
      final page = await backend.listRunLogs(roomId, runId, beforeSeq: beforeSeq, kind: kind, limit: 100);
      if (_disposed) return;
      if (beforeSeq == null) {
        final last = page.logs.lastOrNull?.seq ?? 0;
        final newer = (runLogs[runId] ?? const <RunLogEntry>[])
            .where((entry) => entry.seq > last && entry.seq > atStart && (kind == null || entry.kind == kind));
        runLogs[runId] = [...page.logs, ...newer];
      } else {
        final existing = {for (final e in runLogs[runId] ?? const <RunLogEntry>[]) e.seq};
        runLogs[runId] = [
          for (final e in page.logs) if (!existing.contains(e.seq)) e,
          ...?runLogs[runId],
        ];
      }
      runLogsNextBefore[runId] = page.nextBeforeSeq;
      _notify();
    } on Object catch (e) {
      DiagLog.record('room.listRunLogs:$runId', e);
    }
  }

  bool _mergeRunSummary(RunSummary sum) {
    final idx = runs.indexWhere((r) => r.id == sum.id);
    if (idx < 0) {
      runs = [sum, ...runs];
    } else {
      if (sum.revision <= runs[idx].revision) return false;
      runs = [for (var i = 0; i < runs.length; i++) i == idx ? sum : runs[i]];
    }
    return true;
  }

  void _storeRun(OrchestratorRun full) {
    final known = runs.where((r) => r.id == full.id).firstOrNull;
    if (known != null && full.revision < known.revision) return;
    runDetails[full.id] = full;
    _mergeRunSummary(full.toSummary());
    selectedRunId.value ??= full.id;
    _notify();
  }

  Future<OrchestratorRun> confirmRun(
    String runId, {
    Map<String, String>? answers,
    List<String>? checkIds,
    List<Json>? approvedCheckGrants,
    WorktreeMode? worktreeMode,
  }) async {
    final cur = runDetails[runId] ?? await backend.getRun(roomId, runId);
    final updated = await backend.confirmRun(
      roomId,
      runId,
      etag: cur.planEtag.isNotEmpty ? cur.planEtag : cur.etag,
      answers: answers,
      checkIds: checkIds,
      approvedCheckGrants: approvedCheckGrants,
      worktreeMode: worktreeMode,
    );
    if (!_disposed) _storeRun(updated);
    return updated;
  }

  Future<OrchestratorRun> pauseRun(String runId, {String? reason}) async {
    final cur = runDetails[runId] ?? await backend.getRun(roomId, runId);
    final updated = await backend.pauseRun(roomId, runId, etag: cur.etag, reason: reason);
    if (!_disposed) _storeRun(updated);
    return updated;
  }

  Future<OrchestratorRun> resumeRun(String runId) async {
    final cur = runDetails[runId] ?? await backend.getRun(roomId, runId);
    final updated = await backend.resumeRun(roomId, runId, etag: cur.etag);
    if (!_disposed) _storeRun(updated);
    return updated;
  }

  Future<OrchestratorRun> stopRun(String runId, {String? reason}) async {
    final cur = runDetails[runId] ?? await backend.getRun(roomId, runId);
    final updated = await backend.stopRun(roomId, runId, etag: cur.etag, reason: reason);
    if (!_disposed) _storeRun(updated);
    return updated;
  }

  Future<OrchestratorRun> patchRunPlan(String runId, List<PlanPatchOp> ops, {String? note}) async {
    final cur = runDetails[runId] ?? await backend.getRun(roomId, runId);
    final updated = await backend.patchRunPlan(roomId, runId, planEtag: cur.planEtag, ops: ops, note: note);
    if (!_disposed) _storeRun(updated);
    return updated;
  }

  Future<OrchestratorRun> runTaskAction(
    String runId,
    String taskId, {
    required String action,
    required int iteration,
    int? attempt,
    String? ownerId,
    String? instruction,
    String? reason,
  }) async {
    final cur = runDetails[runId] ?? await backend.getRun(roomId, runId);
    final res = await backend.runTaskAction(
      roomId,
      runId,
      taskId,
      etag: cur.etag,
      action: action,
      iteration: iteration,
      attempt: attempt,
      ownerId: ownerId,
      instruction: instruction,
      reason: reason,
    );
    if (!_disposed) _storeRun(res.run);
    return res.run;
  }

  Future<OrchestratorRun> answerRunUserItem(
    String runId, {
    required String userItemId,
    String? text,
    String? option,
    bool? approve,
    int? extendTurns,
    int? extendMinutes,
    int? extendIterations,
  }) async {
    final cur = runDetails[runId] ?? await backend.getRun(roomId, runId);
    final res = await backend.answerRunUserItem(
      roomId,
      runId,
      etag: cur.etag,
      userItemId: userItemId,
      text: text,
      option: option,
      approve: approve,
      extendTurns: extendTurns,
      extendMinutes: extendMinutes,
      extendIterations: extendIterations,
    );
    if (!_disposed) _storeRun(res.run);
    return res.run;
  }

  Future<RunWorktreeMergeReceipt> mergeRunWorktrees(
    String runId, {
    String action = 'preview',
    String target = 'integration',
    String? memberId,
  }) async {
    final cur = runDetails[runId] ?? await backend.getRun(roomId, runId);
    final receipt = await backend.mergeRunWorktrees(
      roomId,
      runId,
      etag: cur.etag,
      action: action,
      target: target,
      memberId: memberId,
    );
    if (!_disposed) _storeRun(receipt.run);
    return receipt;
  }

  Future<OrchestratorRun> syncRunToMemory(String runId, {String mode = 'propose', String? markdown}) async {
    final cur = runDetails[runId] ?? await backend.getRun(roomId, runId);
    final updated = await backend.syncRunToMemory(roomId, runId, etag: cur.etag, mode: mode, markdown: markdown);
    if (!_disposed) _storeRun(updated);
    return updated;
  }

  /// 0.8 Snapshot v2：按游标续读更早纪要。
  Future<void> loadMoreMinutes() async {
    if (_disposed || loadingMoreMinutes || minutesCursor == null) return;
    loadingMoreMinutes = true;
    _notify();
    try {
      final page = await backend.listMinutes(roomId, before: minutesCursor, limit: 50);
      if (_disposed) return;
      minutesCursor = page.nextBefore;
      final existing = {for (final e in minutes) e.id};
      final added = [for (final e in page.entries) if (!existing.contains(e.id)) e];
      if (added.isNotEmpty) {
        minutes = [...added, ...minutes];
      }
    } on Object catch (e) {
      DiagLog.record('room.loadMoreMinutes', e);
    } finally {
      loadingMoreMinutes = false;
      _notify();
    }
  }

  /// 0.8 Snapshot v2：按偏移量续读更多产物。
  Future<void> loadMoreArtifacts() async {
    if (_disposed || loadingMoreArtifacts || artifactsNextOffset == null) return;
    loadingMoreArtifacts = true;
    _notify();
    try {
      final page = await backend.listArtifacts(roomId, offset: artifactsNextOffset!, limit: 50);
      if (_disposed) return;
      artifactsNextOffset = page.nextOffset;
      final existing = {for (final a in artifacts) a.id};
      final added = [for (final a in page.items) if (!existing.contains(a.id)) a];
      if (added.isNotEmpty) {
        artifacts = [...artifacts, ...added];
      }
    } on Object catch (e) {
      DiagLog.record('room.loadMoreArtifacts', e);
    } finally {
      loadingMoreArtifacts = false;
      _notify();
    }
  }

  /// 0.8 Snapshot v2：产物列表省略 diff 正文，选中补丁产物时按需拉取详情。
  Future<void> ensureArtifactDiff(String artifactId) async {
    final cur = artifact(artifactId);
    if (cur == null || cur.diff != null || cur.kind != ArtifactKind.patch) return;
    if (_disposed || !_loadingArtifacts.add(artifactId)) return;
    try {
      final full = await backend.getArtifact(roomId, artifactId);
      if (_disposed) return;
      artifacts = [for (final a in artifacts) a.id == artifactId ? full : a];
      _notify();
    } on Object catch (e) {
      DiagLog.record('room.getArtifact:$artifactId', e);
    } finally {
      _loadingArtifacts.remove(artifactId);
    }
  }

  /// 0.8 Snapshot v2：按游标续读更多已处理审批。
  Future<void> loadMoreApprovals({bool resolved = true}) async {
    final cursor = resolved ? resolvedApprovalsCursor : pendingApprovalsCursor;
    if (_disposed || loadingMoreApprovals || cursor == null) return;
    loadingMoreApprovals = true;
    _notify();
    try {
      final page = await backend.listApprovals(
        roomId,
        state: resolved ? 'resolved' : 'pending',
        before: cursor,
        limit: 40,
      );
      if (_disposed) return;
      if (resolved) {
        resolvedApprovalsCursor = page.nextBefore;
      } else {
        pendingApprovalsCursor = page.nextBefore;
      }
      final existing = {for (final a in approvals) a.id};
      final added = [for (final a in page.items) if (!existing.contains(a.id)) a];
      if (added.isNotEmpty) {
        approvals = [...added, ...approvals];
      }
    } on Object catch (e) {
      DiagLog.record('room.loadMoreApprovals', e);
    } finally {
      loadingMoreApprovals = false;
      _notify();
    }
  }

  /// F3：向上滚动到顶部时分页加载更早消息。
  Future<bool> loadOlderHistory({int limit = 80}) async {
    if (_disposed || loading || loadingOlder || !hasMoreHistory) return false;
    final cursor = _nextBefore ?? (_order.isEmpty ? null : _order.first);
    if (cursor == null) {
      hasMoreHistory = false;
      _notify();
      return false;
    }
    loadingOlder = true;
    _notify();
    try {
      final fresh = backend.listMessages(roomId, before: cursor, limit: limit);
      unawaited(fresh.then((_) {}, onError: (Object _) {}));
      // 翻过的历史再翻到时先用本机缓存里的这一页（立刻出现），再用主机的回复核对、补齐。
      try {
        final cached = await backend.cachedMessages(roomId, before: cursor, limit: limit);
        if (cached != null && cached.items.isNotEmpty && !_disposed) {
          _mergeMessages(cached.items, pruneFromEnd: true);
          _notify();
        }
      } on Object catch (e) {
        DiagLog.record('room.cacheOlder', e);
      }
      final page = await fresh;
      if (_disposed) return false;
      _nextBefore = page.nextBefore;
      hasMoreHistory = page.nextBefore != null && page.items.isNotEmpty;
      if (page.items.isEmpty) {
        hasMoreHistory = false;
        return false;
      }
      _mergeMessages(page.items, pruneFromEnd: true);
      return true;
    } on Object catch (e) {
      DiagLog.record('room.loadOlder', e);
      return false;
    } finally {
      loadingOlder = false;
      _notify();
    }
  }

  /// F3：展开更早轮次摘要时按 `roundId` 拉取该轮完整消息。
  Future<void> loadRoundMessages(String roundId) async {
    try {
      final page = await backend.listMessages(roomId, roundId: roundId, limit: 200);
      if (_disposed || page.items.isEmpty) return;
      _mergeMessages(page.items, prune: false);
      setRoundCollapsed(roundId, false);
    } on Object catch (e) {
      DiagLog.record('room.loadRound:$roundId', e);
    }
  }

  void _mergeMessages(List<Message> incoming, {bool prune = true, bool pruneFromEnd = false}) {
    var added = false;
    for (final m in incoming) {
      if (_removedIds.contains(m.id) || m.meta['removed'] != null) continue;
      final existing = _messages[m.id];
      if (existing != null) {
        if (m.revision >= existing.value.revision && !_sameMessage(existing.value, m)) {
          _updateQueue(existing.value, m);
          existing.value = m;
        }
      } else {
        _messages[m.id] = ValueNotifier(m);
        _order.add(m.id);
        added = true;
      }
    }
    if (added) {
      _order.sort((a, b) {
        final ma = _messages[a]?.value;
        final mb = _messages[b]?.value;
        if (ma == null || mb == null) return 0;
        final cmp = ma.createdAt.compareTo(mb.createdAt);
        return cmp != 0 ? cmp : a.compareTo(b);
      });
      if (prune && _order.length > maxLoadedMessages) {
        final excess = _order.length - maxLoadedMessages;
        if (pruneFromEnd) {
          // 加载更早历史时仅超过上限才裁剪最末尾非流式消息
          for (var i = 0; i < excess && _order.isNotEmpty; i++) {
            final lastId = _order.last;
            if (_messages[lastId]?.value.isStreaming == true) break;
            _order.removeLast();
            _messages.remove(lastId)?.dispose();
          }
        } else {
          for (var i = 0; i < excess && _order.isNotEmpty; i++) {
            final firstId = _order.removeAt(0);
            _messages.remove(firstId)?.dispose();
            hasMoreHistory = true;
          }
          _nextBefore = _order.isEmpty ? null : _order.first;
        }
      }
      _rebuildRounds();
      _notify();
    }
  }

  void updateSharedGit(GitState git) {
    final b = board;
    if (b == null) return;
    board = b.copyWith(git: git);
    _notify();
  }

  void apply(BackendEvent e) {
    if (loading) {
      _buffer.add(e);
      return;
    }
    _apply(e);
  }

  /// F2：将当前帧积攒的流式 delta 一次性提交到各自的 ValueNotifier，每帧最多触发一次重建。
  void flushPendingDeltas() {
    _deltaFrameScheduled = false;
    if (_disposed || _pendingDeltas.isEmpty) return;
    final batch = Map<String, _PendingDelta>.from(_pendingDeltas);
    _pendingDeltas.clear();
    for (final entry in batch.entries) {
      final n = _messages[entry.key];
      if (n == null) continue;
      final m = n.value;
      final d = entry.value;
      final nextText = d.text.toString();
      final nextThought = d.thought.toString();
      if (nextText.isEmpty && nextThought.isEmpty && d.revision == null) continue;
      final next = m.copyWith(
        body: nextText.isEmpty ? m.body : m.body + nextText,
        thoughts: nextThought.isEmpty ? m.thoughts : m.thoughts + nextThought,
        revision: (d.revision != null && d.revision! > m.revision) ? d.revision : m.revision,
        updatedAt: d.updatedAt ?? m.updatedAt,
      );
      _bodyLengths[next] = (_bodyLengths[m] ?? m.body.runes.length) + d.codepoints;
      n.value = next;
    }
  }

  void _scheduleDeltaFlush() {
    if (_deltaFrameScheduled || _disposed) return;
    _deltaFrameScheduled = true;
    try {
      SchedulerBinding.instance.scheduleFrameCallback((_) => flushPendingDeltas());
      SchedulerBinding.instance.ensureVisualUpdate();
    } on Object {
      scheduleMicrotask(flushPendingDeltas);
    }
  }

  Future<void> _resyncMessage(String messageId) async {
    if (_disposed) return;
    if (!_resyncingMessages.add(messageId)) {
      _repeatMessageSync.add(messageId);
      return;
    }
    try {
      do {
        _repeatMessageSync.remove(messageId);
        final freshMsg = await backend.getMessage(roomId, messageId);
        if (_disposed) return;
        flushPendingDeltas();
        final n = _messages[messageId];
        if (n != null && freshMsg.revision >= n.value.revision) {
          _updateQueue(n.value, freshMsg);
          n.value = freshMsg;
        }
      } while (_repeatMessageSync.contains(messageId));
    } on Object catch (e) {
      DiagLog.record('room.resyncMessage:$messageId', e);
    } finally {
      _resyncingMessages.remove(messageId);
      _repeatMessageSync.remove(messageId);
    }
  }

  void _apply(BackendEvent e) {
    final seq = BackendEvent.sequences[e];
    if (seq != null && seq <= _snapshotCursor) return;

    // F2：流式 delta 先进入按帧合批缓冲 + offset Unicode 码点幂等/缺口检测（COLLABORATION.md）。
    if (e is MessageDelta) {
      final n = _messages[e.messageId];
      if (n == null) return;
      final pending = _pendingDeltas[e.messageId];
      var textToAppend = e.text;
      if (e.offset != null && textToAppend.isNotEmpty) {
        final length = _bodyLengths[n.value] ??= n.value.body.runes.length;
        final currentBodyRunes = length + (pending?.codepoints ?? 0);
        final off = e.offset!;
        if (off > currentBodyRunes) {
          // 检测到中间缺口：触发单条消息重拉兜底。
          unawaited(_resyncMessage(e.messageId));
          return;
        }
        if (off < currentBodyRunes) {
          final overlap = currentBodyRunes - off;
          final runes = textToAppend.runes;
          if (overlap >= runes.length) {
            textToAppend = '';
          } else {
            textToAppend = String.fromCharCodes(runes.skip(overlap));
          }
        }
      }
      if (textToAppend.isEmpty && e.thought.isEmpty && e.revision == null) return;
      final acc = _pendingDeltas.putIfAbsent(e.messageId, _PendingDelta.new);
      if (textToAppend.isNotEmpty) {
        acc.text.write(textToAppend);
        acc.codepoints += textToAppend.runes.length;
      }
      if (e.thought.isNotEmpty) acc.thought.write(e.thought);
      if (e.revision != null && (acc.revision == null || e.revision! > acc.revision!)) {
        acc.revision = e.revision;
      }
      if (e.updatedAt != null) acc.updatedAt = e.updatedAt;
      _scheduleDeltaFlush();
      return;
    }

    // 非 delta 事件到来前先刷新所有待合批 delta，保证顺序绝对一致。
    if (_pendingDeltas.isNotEmpty) flushPendingDeltas();

    switch (e) {
      case MessageCreated(:final message):
        if (message.meta['removed'] != null) {
          _forgetMessages([message.id]);
          return;
        }
        if (_removedIds.contains(message.id)) return;
        if (message.processRef?.summary case final s?) {
          _processes[message.processRef!.turnKey]?.adoptSummary(s);
        }
        final existing = _messages[message.id];
        if (existing != null) {
          if (message.revision >= existing.value.revision) {
            final prev = existing.value;
            existing.value = message;
            if (prev.roundId != message.roundId ||
                prev.replyToId != message.replyToId ||
                prev.processRef?.turnKey != message.processRef?.turnKey ||
                prev.meta['producerTurnKey'] != message.meta['producerTurnKey']) {
              _rebuildRounds();
              _notify();
            } else {
              _updateQueue(prev, message);
              if (prev.isStreaming != message.isStreaming) _notify();
            }
          }
          return;
        }
        _order.add(message.id);
        _messages[message.id] = ValueNotifier(message);
        fresh.add(message.id);
        if (message.artifactIds.isNotEmpty) selectedArtifact.value = message.artifactIds.first;
        // 仅在超过上限且非初始加载时裁剪最老消息，保持有界内存。
        if (_order.length > maxLoadedMessages) {
          final oldestId = _order.removeAt(0);
          _messages.remove(oldestId)?.dispose();
          hasMoreHistory = true;
          _nextBefore = _order.isEmpty ? null : _order.first;
        }
        _rebuildRounds();
        _notify();
      case final MessagePatched p:
        if (p.meta?['removed'] != null) {
          _forgetMessages([p.messageId]);
          return;
        }
        final n = _messages[p.messageId];
        if (n == null) return;
        final m = n.value;
        // F1：按 revision 单调递增丢弃过期补丁。
        if (p.revision != null && m.revision > 0 && p.revision! < m.revision) return;
        var tools = m.toolCalls;
        if (p.toolCalls != null) {
          tools = p.toolCalls!;
        } else if (p.toolCall != null) {
          final tc = p.toolCall!;
          final i = tools.indexWhere((x) => x.id == tc.id);
          tools = i < 0 ? [...tools, tc] : [for (final x in tools) x.id == tc.id ? tc : x];
        }
        final nextRef = p.processRef ?? m.processRef;
        if (p.processRef?.summary case final s?) {
          _processes[p.processRef!.turnKey]?.adoptSummary(s);
        }
        // F1：合并 deliveryRecords，并同步更新简化版 deliveries 映射。
        Map<String, DeliveryRecord>? nextDeliveryRecords;
        Map<String, DeliveryState>? nextDeliveries;
        if (p.deliveryRecords != null) {
          nextDeliveryRecords = {...m.deliveryRecords, ...p.deliveryRecords!};
          nextDeliveries = {
            ...m.deliveries,
            for (final e in p.deliveryRecords!.entries)
              e.key: deliveryStateOf(e.value.state),
          };
        }
        if (p.deliveries != null) {
          nextDeliveries = {...(nextDeliveries ?? m.deliveries), ...p.deliveries!};
        }
        final nextArtifactIds = p.artifactIds ?? m.artifactIds;
        if (p.artifactIds != null && p.artifactIds!.isNotEmpty) {
          selectedArtifact.value = p.artifactIds!.first;
        }
        final wasStreaming = m.isStreaming;
        n.value = m.copyWith(
          body: p.body,
          to: p.to,
          state: p.state,
          thinkingSeconds: p.thinkingSeconds ?? m.thinkingSeconds,
          toolCalls: tools,
          deliveries: nextDeliveries,
          deliveryRecords: nextDeliveryRecords,
          artifactIds: nextArtifactIds,
          attachmentIds: p.attachmentIds,
          processRef: nextRef,
          excerpt: p.excerpt,
          revision: p.revision != null && p.revision! > m.revision ? p.revision : m.revision,
          updatedAt: p.updatedAt ?? m.updatedAt,
          purpose: p.purpose,
          systemPurpose: p.systemPurpose,
          meta: p.meta,
        );
        if (m.processRef?.turnKey != nextRef?.turnKey || m.meta['producerTurnKey'] != n.value.meta['producerTurnKey']) {
          _rebuildRounds();
          _notify();
          return;
        }
        if (m.isUser) _updateQueue(m, n.value);
        if (_hasLegacyPosts && p.body != null) {
          final prevFolded = _foldedInto.length;
          _rebuildRounds();
          if (_foldedInto.length != prevFolded) _notify();
        }
        if (n.value.isStreaming != wasStreaming ||
            (nextDeliveries != null && backend.isDemo) ||
            p.state == MessageState.failed ||
            p.state == MessageState.uncertain ||
            _foldedInto.containsKey(p.messageId)) {
          _notify();
        }
      case RoundUpdated(:final round):
        final idx = serverRounds.indexWhere((r) => r.id == round.id);
        serverRounds = idx < 0
            ? [...serverRounds, round]
            : [for (var i = 0; i < serverRounds.length; i++) i == idx ? round : serverRounds[i]];
        _notify();
      case TaskChanged(task: final t):
        task = t;
        _notify();
      case BoardChanged(board: final b):
        board = b;
        _notify();
      case MinuteAppended(:final entry):
        if (!minutes.any((m) => m.id == entry.id)) {
          minutes = [...minutes, entry];
          _notify();
        }
      case ArtifactAdded(:final artifact):
        artifacts = [...artifacts.where((a) => a.id != artifact.id), artifact];
        _notify();
      case ApprovalRequested(:final approval):
        approvals = [...approvals.where((a) => a.id != approval.id), approval];
        _notify();
      case ApprovalResolved(:final approvalId, :final optionId):
        approvals = [for (final a in approvals) a.id == approvalId ? a.resolve(optionId) : a];
        _notify();
      case QuestionRequested(:final question):
        questions = [...questions.where((q) => q.id != question.id), question];
        _notify();
      case QuestionAnswered(:final question):
        questions = [
          for (final q in questions) q.id == question.id ? question : q,
          if (!questions.any((q) => q.id == question.id)) question,
        ];
        _notify();
      case ProcessUpdated(:final turnKey):
        _processes[turnKey]?.onUpdated(e);
        processEvent.value = e;
      case PlanUpdated(:final plan):
        plans = [
          for (final x in plans) x.id == plan.id ? plan : x,
          if (!plans.any((x) => x.id == plan.id)) plan,
        ];
        _notify();
      case ReviewUpdated(:final review):
        if (review != null) {
          reviews = [
            for (final x in reviews) x.id == review.id ? review : x,
            if (!reviews.any((x) => x.id == review.id)) review,
          ];
          _notify();
        } else if (capabilities.reviews) {
          unawaited(refreshReviews());
        }
      case MemoryProposalUpdated(:final proposal):
        if (proposal != null) {
          memoryProposals = [
            for (final x in memoryProposals) x.id == proposal.id ? proposal : x,
            if (!memoryProposals.any((x) => x.id == proposal.id)) proposal,
          ];
          _notify();
        } else if (capabilities.roomsMemory) {
          unawaited(refreshMemoryProposals());
        }
      case MemoryUpdated():
      case BoardActivityEvent():
      case AttentionChanged():
      case HostHealthUpdated():
      case HostSettingsUpdated():
      case AcpProfileUpdated():
        break;
      case RunCreatedEvent(:final run):
        if (!_mergeRunSummary(run)) break;
        selectedRunId.value ??= run.id;
        unawaited(refreshRun(run.id));
        unawaited(refreshRunLogs(run.id));
        _notify();
      case RunUpdatedEvent(:final runId, :final revision):
      case RunPlanUpdatedEvent(:final runId, :final revision):
      case RunTaskUpdatedEvent(:final runId, :final revision):
      case RunChannelUpdatedEvent(:final runId, :final revision):
      case RunCheckRecordedEvent(:final runId, :final revision):
      case RunWorktreeConflictEvent(:final runId, :final revision):
      case RunUserItemUpdatedEvent(:final runId, :final revision):
        unawaited(refreshRun(runId, revision: revision));
      case RunLogAppendedEvent(:final runId, :final entry):
        final list = runLogs[runId] ?? const <RunLogEntry>[];
        if (list.isEmpty || list.last.seq < entry.seq) {
          runLogs[runId] = [...list, entry];
          _notify();
        } else if (!list.any((e) => e.seq == entry.seq)) {
          runLogs[runId] = [...list, entry]..sort((a, b) => a.seq.compareTo(b.seq));
          _notify();
        }
      case OrchestratorHabitsUpdatedEvent():
      case OrchestratorTemplateUpdatedEvent():
      case OrchestratorSettingsUpdatedEvent():
      case AutomationUpdated():
      case ProactiveUpdated():
      case UsageUpdated():
      case ApprovalRulesUpdated():
      case MessageDelta():
      case MemberChanged():
      case HostReset():
      case ProjectChanged():
      case RoomActivityChanged():
      case RoomChanged():
      case ProjectGitChanged():
      case ScribeStatusChanged():
      case MemberProfileChanged():
      case RosterChanged():
      case WorkspaceChanged():
      case AgentSettingsChanged():
      case AutocompleteSettingsChanged():
        break;
    }
  }

  Future<WorkPlan> resolvePlan(String planId, {required String decision, Object? comments, int? expectedVersion}) async {
    final updated = await backend.resolvePlan(
      planId,
      decision: decision,
      comments: comments,
      expectedVersion: expectedVersion,
    );
    if (_disposed) return updated;
    plans = [
      for (final x in plans) x.id == updated.id ? updated : x,
      if (!plans.any((x) => x.id == updated.id)) updated,
    ];
    _notify();
    return updated;
  }

  Future<void> resolveMemoryProposal(String proposalId, {required String decision}) async {
    await backend.resolveMemoryProposal(roomId, proposalId, decision: decision);
    if (_disposed) return;
    await refreshMemoryProposals();
  }

  Future<void> answerQuestion(QuestionRequest q, {Json? answers, bool cancel = false}) async {
    final updated = await backend.answerQuestion(q.id, answers: answers, cancel: cancel);
    if (_disposed) return;
    questions = [
      for (final x in questions) x.id == updated.id ? updated : x,
      if (!questions.any((x) => x.id == updated.id)) updated,
    ];
    _notify();
  }

  Future<void> upsertBoardItem({
    String? id,
    required String title,
    required BoardItemStatus status,
    String? ownerId,
    String summary = '',
    int? expectedVersion,
    List<String>? dependsOn,
    List<String>? paths,
    AcceptanceSpec? acceptance,
  }) async {
    final next = await backend.upsertBoardItem(
      roomId,
      id: id,
      title: title,
      status: status,
      ownerId: ownerId,
      summary: summary,
      expectedVersion: capabilities.boardExpectedVersion ? expectedVersion : null,
      dependsOn: dependsOn,
      paths: paths,
      acceptance: acceptance,
    );
    board = next;
    _notify();
  }

  Future<void> setBoardFocus({String? goal, String? focusItemId}) async {
    final next = await backend.setBoardFocus(
      roomId,
      goal: goal,
      focusItemId: focusItemId,
      expectedVersion: capabilities.boardExpectedVersion ? board?.version : null,
    );
    board = next;
    _notify();
  }

  Future<void> appendUserMinute({
    required String title,
    required List<String> bullets,
    MinuteKind kind = MinuteKind.decision,
    bool triggerScribe = true,
  }) async {
    final entry = await backend.appendUserMinute(
      roomId,
      title: title,
      bullets: bullets,
      kind: kind,
      triggerScribe: triggerScribe,
    );
    if (!minutes.any((m) => m.id == entry.id)) {
      minutes = [...minutes, entry];
      _notify();
    }
  }

  String exportMinutesMarkdown(String roomName, String Function(String id) nameOf) {
    final b = board;
    final buf = StringBuffer()
      ..writeln('# 会议纪要 · $roomName')
      ..writeln()
      ..writeln('- 目标：${b?.goal.isNotEmpty == true ? b!.goal : roomName}')
      ..writeln('- 共享 Git：`${b?.git.branch ?? 'main'}`（改动 ${b?.git.dirtyCount ?? 0}）')
      ..writeln()
      ..writeln('---')
      ..writeln();
    final list = alignedMilestones;
    for (var i = 0; i < list.length; i++) {
      final ms = list[i];
      buf.writeln('## #${i + 1} · ${clockLabel(ms.alignedAt)} · ${ms.kind.label} (`${ms.milestoneId}`)');
      buf.writeln();
      for (final e in ms.userEntries) {
        buf.writeln('### [用户拍板] ${e.title}');
        for (final line in e.bullets) {
          buf.writeln('- $line');
        }
        buf.writeln();
      }
      for (final e in ms.participantEntries) {
        buf.writeln('### [参会交接 · ${nameOf(e.authorId)}] ${e.title}');
        for (final line in e.bullets) {
          buf.writeln('- $line');
        }
        buf.writeln();
      }
      for (final e in ms.scribeEntries) {
        buf.writeln('### [轻量书记员 · 时间对齐] ${e.title}');
        for (final line in e.bullets) {
          buf.writeln('- $line');
        }
        buf.writeln();
      }
    }
    return buf.toString();
  }

  void _forgetMessages(List<String> ids) {
    var changed = false;
    for (final id in ids) {
      _removedIds.add(id);
      _pendingDeltas.remove(id);
      fresh.remove(id);
      if (replyTo.value?.id == id) replyTo.value = null;
      if (highlight.value == id) highlight.value = null;
      if (_unconfirmedSend?.clientMessageId == id) _unconfirmedSend = null;
      final notifier = _messages.remove(id);
      if (notifier == null) continue;
      _order.remove(id);
      final old = notifier.value;
      notifier.value = Message(
        id: id, roomId: roomId, authorId: old.authorId, createdAt: old.createdAt, meta: const {'removed': true},
      );
      notifier.dispose();
      changed = true;
    }
    if (!changed) return;
    _rebuildRounds();
    serverRounds = serverRounds.where((r) => !_removedIds.contains(r.id) || _roundOf.containsValue(r.id)).toList();
    _notify();
  }

  Future<MessageRemoval> removeMessage(String id, {required bool recall}) async {
    final result = await backend.removeMessage(roomId, id, recall: recall);
    if (!_disposed) {
      _forgetMessages(result.removedIds);
      if (result.removedIds.isEmpty && result.cancelled.isNotEmpty) {
        await _resyncMessage(id);
      }
    }
    return result;
  }

  Future<void> send({
    required String body,
    required SendMode mode,
    required List<String> recipients,
    int? handoffLimit,
    String? doneWhen,
    List<String> attachmentIds = const [],
    Json? board,
    Json? orchestrate,
    DebateOptions? discussion,
    bool allowMemberCalls = true,
  }) async {
    final reply = replyTo.value;
    final selectedBefore = selectedRunId.value;
    SendMessageRequest request(String id) => SendMessageRequest(
      clientMessageId: id,
      roomId: roomId,
      body: body,
      mode: mode,
      recipients: recipients,
      replyToId: reply?.id,
      handoffLimit: handoffLimit,
      doneWhen: doneWhen,
      attachmentIds: attachmentIds,
      board: board,
      orchestrate: orchestrate,
      discussion: mode == SendMode.discuss ? discussion : null,
      allowMemberCalls: allowMemberCalls,
    );
    // A retry after a lost acknowledgement must address the same host transaction.
    final pending = _unconfirmedSend;
    final req = pending != null &&
            jsonEncode(request(pending.clientMessageId).toJson()) == jsonEncode(pending.toJson())
        ? pending
        : request(newId('msg'));
    final wakes = mode != SendMode.group && mode != SendMode.orchestrate;
    final firstHop = req.firstWake;
    _apply(MessageCreated(Message(
      id: req.clientMessageId,
      roomId: roomId,
      authorId: userId,
      to: req.recipients,
      replyToId: req.replyToId,
      createdAt: DateTime.now(),
      body: body,
      revision: 0,
      deliveries: {if (wakes) for (final m in firstHop) m: DeliveryState.queued},
      deliveryRecords: {if (wakes) for (final m in firstHop) m: const DeliveryRecord(state: 'queued')},
      attachmentIds: attachmentIds,
      meta: {
        'mode': mode.name,
        if (mode.isChatMode && !allowMemberCalls) 'allowMemberCalls': false,
      },
    )));
    try {
      final receipt = await backend.sendMessage(req);
      if (_disposed) return;
      if (receipt.message case final message?) _apply(MessageCreated(message));
      if (receipt.run case final run?) {
        final changed = _mergeRunSummary(run);
        if (selectedRunId.value == selectedBefore) selectedRunId.value = run.id;
        if (changed) {
          unawaited(refreshRun(run.id));
          unawaited(refreshRunLogs(run.id));
        }
        _notify();
      }
    } on BackendException catch (e) {
      if (_disposed) rethrow;
      final record = _messages[req.clientMessageId];
      // The socket may already have delivered the committed message before HTTP timed out.
      if (record == null || record.value.revision == 0) {
        if (e.status == null || e.status! >= 500) {
          _unconfirmedSend = req;
          if (record != null) record.value = record.value.copyWith(state: MessageState.uncertain);
        } else {
          if (identical(_unconfirmedSend, req)) _unconfirmedSend = null;
          _messages.remove(req.clientMessageId)?.dispose();
          _order.remove(req.clientMessageId);
          fresh.remove(req.clientMessageId);
          _rebuildRounds();
        }
        _notify();
        rethrow;
      }
    }
    if (identical(_unconfirmedSend, req)) _unconfirmedSend = null;
    if (identical(replyTo.value, reply)) replyTo.value = null;
  }

  Future<void> relay(RelayCommand command) => backend.relayControl(roomId, command);

  /// F3：支持跳转到尚未加载的历史消息（优先 `messages?around=<id>&limit=41`，回退单条查询）。
  Future<void> jumpTo(String messageId) async {
    if (_disposed) return;
    if (loading) {
      _pendingJumpId = messageId;
      return;
    }
    var resolvedId = effectiveMessageId(messageId);
    if (!_messages.containsKey(resolvedId)) {
      try {
        if (capabilities.messagesRounds) {
          final page = await backend.listMessages(roomId, around: messageId, limit: 41);
          if (_disposed) return;
          if (page.items.isNotEmpty) {
            _mergeMessages(page.items, prune: false);
          }
        }
        resolvedId = effectiveMessageId(messageId);
        if (!_messages.containsKey(resolvedId)) {
          final msg = await backend.getMessage(roomId, messageId);
          if (_disposed) return;
          _mergeMessages([msg], prune: false);
        }
      } on Object catch (e) {
        DiagLog.record('room.jumpTo:$messageId', e);
        return;
      }
    }
    if (_disposed) return;
    resolvedId = effectiveMessageId(messageId);
    final target = _messages[resolvedId]?.value;
    if (target != null && !visible(target)) {
      if (target.isEvent) showEvents.value = true;
      clearFilter();
    }
    final rid = _roundOf[resolvedId];
    final round = rid == null ? null : _rounds.where((r) => r.id == rid).firstOrNull;
    if (round != null && isRoundCollapsed(round) && round.root?.value.id != resolvedId) {
      setRoundCollapsed(round.id, false);
    }
    if (_disposed) return;
    highlight.value = null;
    highlight.value = resolvedId;
  }

  void _replayBuffered() {
    _replaying = true;
    try {
      final buffered = List.of(_buffer);
      _buffer.clear();
      buffered.forEach(_apply);
      flushPendingDeltas();
    } finally {
      _replaying = false;
      if (_roundsDirty) {
        _roundsDirty = false;
        _rebuildRounds();
      }
    }
  }

  void _notify() {
    if (!_disposed && !_replaying) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    invalidateLoad();
    _viewSyncTimer?.cancel();
    _pendingDeltas.clear();
    for (final n in _messages.values) {
      n.dispose();
    }
    for (final p in _processes.values) {
      p.dispose();
    }
    processEvent.dispose();
    _queue.dispose();
    replyTo.dispose();
    highlight.dispose();
    selectedArtifact.dispose();
    selectedRunId.dispose();
    authorFilter.dispose();
    showEvents.dispose();
    foldTick.dispose();
    super.dispose();
  }
}

class _PendingDelta {
  int codepoints = 0;
  final StringBuffer text = StringBuffer();
  final StringBuffer thought = StringBuffer();
  int? revision;
  DateTime? updatedAt;
}

class _MilestoneAcc {
  _MilestoneAcc(this.id, this.alignedAt, this.kind);
  final String id;
  final DateTime alignedAt;
  final MinuteKind kind;
  final List<MinuteEntry> participant = [];
  final List<MinuteEntry> scribe = [];
  final List<MinuteEntry> user = [];
}

/// 一轮讨论：根（你的发言）+ 它引发的成员回复、成员间交接与系统事件（按时间排列）。
class TimelineRound {
  TimelineRound({required this.id, this.root, required this.start});

  final String id;
  final ValueNotifier<Message>? root;
  final DateTime start;
  final List<ValueNotifier<Message>> items = [];

  SendMode? get mode => root == null ? null : SendMode.values.asNameMap()[root!.value.meta['mode']];

  Iterable<Message> get replies => items.map((n) => n.value).where((m) => !m.isEvent);

  /// 按首次出现顺序排列的回复者。
  List<String> get authors => [...{for (final m in replies) m.authorId}];

  bool get active => items.any((n) => n.value.isStreaming);

  DateTime get last => items.isEmpty ? start : items.last.value.createdAt;
}
