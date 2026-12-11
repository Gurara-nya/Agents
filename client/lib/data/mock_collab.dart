part of 'mock_backend.dart';

/// 演示模式的 Windows 宿主 0.8 协作与平台管理能力模拟（F9/F12/F13/F15–F19）。
class _MockCollab {
  _MockCollab(this.b);
  final MockBackend b;

  final Map<String, List<WorkPlan>> plans = {};
  final Map<String, List<CodeReview>> reviews = {};
  final Map<String, List<ReviewComment>> artifactComments = {};
  final Map<String, RoomMemory> memories = {};
  final Map<String, List<MemoryProposal>> memoryProposals = {};
  final Set<String> ackedAttention = {};
  final Map<String, ProactiveConfig> proactive = {};
  final Map<String, List<ProactiveSuggestion>> suggestions = {};
  final List<AcpProfile> acpProfiles = [];
  final List<AutomationRule> automations = [];

  HostHealth health = const HostHealth(
    status: 'ok',
    degraded: [],
    effects: {'pending': 0, 'retrying': 0, 'completed': 18},
    hookFailures: 0,
  );

  HostSettingsDoc hostSettings = const HostSettingsDoc(
    defaultMembers: ['astra', 'carbon', 'sol'],
    scribeModel: 'gpt-6-luna',
    idleMinutes: 20,
    maxParallel: 4,
    contextBudgetTokens: 16384,
    scribeBatchSeconds: 10,
    retentionDays: 0,
    retentionTurns: 0,
    orchestrator: OrchestratorConfig(),
    revision: 1,
    etag: '"host-settings-1"',
  );

  void seed(DateTime base) {
    plans['r-retry'] = [
      const WorkPlan(
        id: 'plan-sol-retry',
        roomId: 'r-retry',
        memberId: 'sol',
        turnKey: 'm-r2',
        steps: [
          '为 retry.py 添加可注入时钟参数，避免测试等待真实退避时间',
          '补充 jitter 边界、429 Retry-After 与熔断重置 3 组单元测试',
          '运行 pytest -q 并将结果作为补丁产物发布到圆桌',
        ],
        files: ['src/sync/retry.py', 'tests/test_retry.py'],
        risks: ['变更 retry 默认签名时需保持向后兼容，避免影响旧调用方'],
        state: 'pending',
        revision: 1,
      ),
    ];

    const seedComment = ReviewComment(
      id: 'rc-1',
      reviewId: 'rev-carbon-1',
      artifactId: 'art-retry-patch',
      authorId: 'carbon',
      path: 'src/sync/retry.py',
      line: 24,
      side: 'right',
      severity: 'warning',
      body: '当 Retry-After 为 HTTP-date 格式或超大秒数时，建议做上限截断防止单次休眠过久。',
      suggestion: 'delay = min(max_backoff, max(0.0, parsed_retry_after))',
    );
    artifactComments['r-retry/art-retry-patch'] = [seedComment];
    reviews['r-retry'] = [
      const CodeReview(
        id: 'rev-carbon-1',
        roomId: 'r-retry',
        target: 'art-retry-patch',
        reviewerId: 'carbon',
        authorId: 'sol',
        state: 'done',
        turnKey: 'm-r3',
        result: '发现 1 处边界建议（Retry-After 上限保护），整体逻辑清晰。',
        comments: [seedComment],
      ),
    ];

    memories['r-retry'] = RoomMemory(
      roomId: 'r-retry',
      revision: 2,
      etag: '"mem-2"',
      updatedAt: base.subtract(const Duration(minutes: 12)),
      markdown: '# 圆桌共识记忆 · 断网重连与退避\n\n'
          '- **退避策略**：采用 decorrelated jitter，初始 0.5s，上限 30s。\n'
          '- **幂等要求**：所有写操作继续复用 `clientMessageId`，禁止重复落库。\n'
          '- **并行编辑**：项目已开启 `projects.sharedWrites`，成员可在各自关注模块并行修改。\n',
    );
    memoryProposals['r-retry'] = [
      MemoryProposal(
        id: 'mp-retry-1',
        roomId: 'r-retry',
        title: '补充 Retry-After 上限约束',
        summary: '书记员根据本轮 Carbon 审阅建议提取长期约束',
        diff: '@@ -3,2 +3,3 @@\n - **退避策略**：采用 decorrelated jitter，初始 0.5s，上限 30s。\n+- **服务端限流**：429 Retry-After 须做 60s 上限截断，防止单次挂起。\n - **幂等要求**：所有写操作继续复用 `clientMessageId`，禁止重复落库。',
        baseEtag: '"mem-2"',
        state: 'pending',
        createdAt: base.subtract(const Duration(minutes: 2)),
      ),
    ];

    proactive['r-retry'] = const ProactiveConfig(roomId: 'r-retry', mode: 'observe', etag: '"proactive-1"', revision: 1);
    suggestions['r-retry'] = [
      ProactiveSuggestion(
        id: 'sug-1',
        roomId: 'r-retry',
        memberId: 'sol',
        kind: 'stale_review',
        reason: '补丁 art-retry-patch 已有 1 条待跟进的审阅意见，建议转发给 Sol 修改',
        state: 'observed',
        reviewed: false,
        createdAt: base.subtract(const Duration(minutes: 5)),
      ),
    ];

    acpProfiles.addAll(const [
      AcpProfile(
        id: 'claude-acp',
        name: 'Claude Code (ACP)',
        vendor: 'acp:claude-acp',
        executable: r'C:\tools\claude-acp\claude-acp.exe',
        args: ['--stdio'],
        readOnlyArgs: ['--stdio', '--read-only'],
        models: ['claude-sonnet-4-6', 'claude-opus-4-6'],
        loginInstructions: '在本机终端运行 `claude login` 完成账号授权后再启用。',
        enabled: false,
        termsAcknowledged: false,
        revision: 1,
        etag: '"acp-claude-1"',
      ),
    ]);

    automations.addAll(const [
      AutomationRule(
        id: 'auto-fri-check',
        name: '周五验收核对',
        roomId: 'r-retry',
        prompt: '请汇总本周尚未完成的看板工作项与测试覆盖情况，写入双轨纪要。',
        mode: 'direct',
        recipients: ['sol'],
        timezone: 'Asia/Shanghai',
        weekdays: [5],
        time: '17:30',
        enabled: true,
        revision: 1,
        etag: '"auto-1"',
      ),
    ]);
  }
}

extension MockBackendCollab on MockBackend {
  Future<MinutesPage> _listMinutes(String roomId, {String? before, int limit = 50}) async {
    await _sleep(35);
    final all = _minutes[roomId] ?? const <MinuteEntry>[];
    var end = all.length;
    if (before != null) {
      final idx = all.indexWhere((e) => e.id == before);
      if (idx >= 0) end = idx;
    }
    final start = max(0, end - limit);
    final slice = all.sublist(start, end);
    return MinutesPage(entries: slice, nextBefore: start > 0 ? slice.first.id : null);
  }

  Future<ArtifactsPage> _listArtifacts(String roomId, {int offset = 0, int limit = 50}) async {
    await _sleep(35);
    final all = _artifacts[roomId] ?? const <Artifact>[];
    final start = offset.clamp(0, all.length);
    final end = min(all.length, start + limit);
    return ArtifactsPage(items: all.sublist(start, end), nextOffset: end < all.length ? end : null);
  }

  Future<Artifact> _getArtifact(String roomId, String artifactId) async {
    await _sleep(30);
    final hit = (_artifacts[roomId] ?? const <Artifact>[]).where((a) => a.id == artifactId).firstOrNull;
    if (hit == null) throw const BackendException('产物不存在', status: 404);
    return hit;
  }

  Future<ApprovalsPage> _listApprovals(String roomId, {String? state, String? before, int limit = 40}) async {
    await _sleep(35);
    final raw = _approvals[roomId] ?? const <ApprovalRequest>[];
    final filtered = [
      for (final a in raw)
        if (state == null || (state == 'pending' ? a.isPending : !a.isPending)) a,
    ];
    var end = filtered.length;
    if (before != null) {
      final idx = filtered.indexWhere((a) => a.id == before);
      if (idx >= 0) end = idx;
    }
    final start = max(0, end - limit);
    final slice = filtered.sublist(start, end);
    return ApprovalsPage(items: slice, nextBefore: start > 0 ? slice.first.id : null);
  }

  Future<ApprovalRequest> _getApproval(String roomId, String approvalId) async {
    await _sleep(25);
    final hit = (_approvals[roomId] ?? const <ApprovalRequest>[]).where((a) => a.id == approvalId).firstOrNull;
    if (hit == null) throw const BackendException('审批不存在', status: 404, code: 'approval_not_found');
    return hit;
  }

  Future<AttentionFeed> _getAttention({String? roomId}) async {
    await _sleep(30);
    final items = <AttentionItem>[];
    var approvals = 0;
    var questions = 0;
    var blockers = 0;
    var plansCount = 0;
    var reviewsCount = 0;
    var proposalsCount = 0;

    bool matchRoom(String rid) => roomId == null || roomId.isEmpty || rid == roomId;

    for (final entry in _approvals.entries) {
      if (!matchRoom(entry.key)) continue;
      for (final a in entry.value) {
        if (!a.isPending) continue;
        approvals++;
        items.add(AttentionItem(
          id: 'att-ap-${a.id}',
          kind: 'approval',
          roomId: a.roomId,
          title: '${_name(a.memberId)} 请求权限：${a.action}',
          priority: 100,
          memberId: a.memberId,
          approvalId: a.id,
          sourceId: a.id,
          createdAt: a.createdAt,
        ));
      }
    }
    for (final entry in _questions.entries) {
      if (!matchRoom(entry.key)) continue;
      for (final q in entry.value) {
        if (!q.isPending) continue;
        questions++;
        items.add(AttentionItem(
          id: 'att-q-${q.id}',
          kind: 'question',
          roomId: q.roomId,
          title: '${_name(q.memberId)} 提出确认问题',
          priority: 95,
          memberId: q.memberId,
          questionId: q.id,
          sourceId: q.id,
          createdAt: q.createdAt,
        ));
      }
    }
    for (final entry in _collab.plans.entries) {
      if (!matchRoom(entry.key)) continue;
      for (final p in entry.value) {
        if (!p.isPending) continue;
        plansCount++;
        items.add(AttentionItem(
          id: 'att-plan-${p.id}',
          kind: 'plan',
          source: 'plan',
          roomId: p.roomId,
          title: '${_name(p.memberId)} 提交了执行计划（${p.steps.length} 步）待批准',
          priority: 90,
          memberId: p.memberId,
          sourceId: p.id,
        ));
      }
    }
    for (final entry in _collab.memoryProposals.entries) {
      if (!matchRoom(entry.key)) continue;
      for (final mp in entry.value) {
        if (!mp.isPending) continue;
        proposalsCount++;
        items.add(AttentionItem(
          id: 'att-mp-${mp.id}',
          kind: 'memoryProposal',
          source: 'memoryProposal',
          roomId: mp.roomId,
          title: '记忆修订提案：${mp.title}',
          priority: 75,
          sourceId: mp.id,
          createdAt: mp.createdAt,
        ));
      }
    }
    for (final entry in _collab.reviews.entries) {
      if (!matchRoom(entry.key)) continue;
      for (final rev in entry.value) {
        final attId = 'att-rev-${rev.id}';
        if (rev.state != 'done' || _collab.ackedAttention.contains(attId)) continue;
        reviewsCount++;
        items.add(AttentionItem(
          id: attId,
          kind: 'review',
          roomId: rev.roomId,
          title: '${_name(rev.reviewerId)} 已完成审阅（${rev.comments.length} 条批注）',
          priority: 70,
          memberId: rev.reviewerId,
          sourceId: rev.id,
        ));
      }
    }
    for (final entry in _messages.entries) {
      if (!matchRoom(entry.key)) continue;
      for (final m in entry.value) {
        if (m.state != MessageState.failed && m.state != MessageState.uncertain && m.purpose != 'blocker') continue;
        final attId = 'att-msg-${m.id}';
        if (_collab.ackedAttention.contains(attId)) continue;
        blockers++;
        items.add(AttentionItem(
          id: attId,
          kind: m.state == MessageState.failed ? 'failed' : (m.state == MessageState.uncertain ? 'uncertain' : 'blocker'),
          roomId: m.roomId,
          title: '${_name(m.authorId)}：${MockBackend._firstLine(m.body, max: 40)}',
          priority: 80,
          memberId: m.authorId,
          messageId: m.id,
          sourceId: m.id,
          createdAt: m.createdAt,
        ));
      }
    }

    var orchestratorCount = 0;
    for (final entry in _orch.runsByRoom.entries) {
      if (!matchRoom(entry.key)) continue;
      for (final run in entry.value) {
        for (final u in run.pendingUserItems) {
          final attId = 'att-orch-${u.id}';
          if (!u.blocking && _collab.ackedAttention.contains(attId)) continue;
          orchestratorCount++;
          items.add(AttentionItem(
            id: attId,
            kind: 'orchestrator',
            source: u.kind,
            roomId: run.roomId,
            title: '【指挥者】${u.title.isNotEmpty ? u.title : u.question}',
            priority: u.blocking ? 98 : 85,
            memberId: orchestratorId,
            sourceId: u.id,
            runId: run.id,
            userItemId: u.id,
            blocking: u.blocking,
            createdAt: u.createdAt,
          ));
        }
      }
    }

    items.sort((a, b) => b.priority.compareTo(a.priority));
    return AttentionFeed(
      items: items,
      counts: AttentionCounts(
        total: items.length,
        approvals: approvals,
        questions: questions,
        blockers: blockers,
        plans: plansCount,
        reviews: reviewsCount,
        memoryProposals: proposalsCount,
        orchestrator: orchestratorCount,
      ),
    );
  }

  Future<void> _ackAttention(String roomId, String attentionId) async {
    await _sleep(25);
    _collab.ackedAttention.add(attentionId);
    _emit(AttentionChanged(roomId: roomId, resolved: true));
  }

  Future<TurnContext> _turnContext(String roomId, String turnKey) async {
    await _sleep(45);
    final msgs = _messages[roomId] ?? const <Message>[];
    final target = msgs.where((m) => m.id == turnKey || m.processRef?.turnKey == turnKey).firstOrNull;
    final recentIds = [for (final m in msgs.take(3)) m.id];
    final board = _boards[roomId];
    final mem = _collab.memories[roomId];
    final segs = <TurnContextSegment>[
      TurnContextSegment(
        kind: 'system',
        title: '角色指令与协作规则',
        chars: 640,
        preview: '当前席位职责、并行可写规范与 MCP 工具白名单。',
        text: '你作为圆桌成员参与本专题讨论。写代码前请先核对看板焦点与已有共识记忆；完成修改后发布产物并更新进度。',
      ),
      if (mem != null && mem.markdown.trim().isNotEmpty)
        TurnContextSegment(
          kind: 'memory',
          title: '圆桌长期记忆（MEMORY.md · v${mem.revision}）',
          chars: mem.markdown.length,
          preview: MockBackend._firstLine(mem.markdown, max: 60),
          text: mem.markdown,
        ),
      if (board != null)
        TurnContextSegment(
          kind: 'board',
          title: '会议桌焦点与工作项（v${board.version}）',
          chars: 320,
          preview: '目标：${board.goal} · ${board.items.length} 个工作项',
          text: '目标：${board.goal}\n${board.items.map((i) => '- [${i.status.label}] ${i.title}').join('\n')}',
          focusItemId: board.focusItemId,
        ),
      TurnContextSegment(
        kind: 'messages',
        title: '近期圆桌公开消息（${recentIds.length} 条）',
        chars: 1180,
        preview: '包含触发指令、上下文引用及最近交接结论。',
        text: msgs.take(3).map((m) => '[${_name(m.authorId)}] ${MockBackend._firstLine(m.body, max: 80)}').join('\n'),
        messageIds: recentIds,
        attachmentIds: target?.attachmentIds ?? const [],
      ),
    ];
    final totalChars = segs.fold(0, (a, s) => a + s.chars);
    return TurnContext(
      turnKey: turnKey,
      memberId: target?.authorId ?? 'sol',
      mode: (target?.meta['mode'] as String?) ?? 'direct',
      charCount: totalChars,
      estimatedTokens: (totalChars / 2.2).round(),
      budgetTokens: _collab.hostSettings.contextBudgetTokens,
      text: segs.map((s) => '## ${s.title}\n${s.text}').join('\n\n'),
      segments: segs,
    );
  }

  Future<SteerReceipt> _steerMember(
    String roomId,
    String memberId, {
    required String turnKey,
    required String text,
    String? clientMessageId,
  }) async {
    await _sleep(55);
    final m = _members[memberId];
    final live = m?.status.isBusy ?? false;
    final receipt = SteerReceipt(
      turnKey: turnKey,
      memberId: memberId,
      delivered: true,
      mode: live ? 'live' : 'queued_next_turn',
      messageId: clientMessageId ?? newId('steer'),
    );
    _addMessage(Message(
      id: newId('e'),
      roomId: roomId,
      authorId: systemId,
      createdAt: DateTime.now(),
      kind: MessageKind.event,
      body: '已向 ${_name(memberId)} 插话（${receipt.label}）：${MockBackend._firstLine(text, max: 48)}',
      meta: {'type': 'turn.steer', 'memberId': memberId, 'turnKey': turnKey},
    ));
    return receipt;
  }

  Future<List<WorkPlan>> _listPlans(String roomId) async {
    await _sleep(30);
    return List.of(_collab.plans[roomId] ?? const <WorkPlan>[]);
  }

  Future<WorkPlan> _resolvePlan(String planId, {required String decision, Object? comments, int? expectedVersion}) async {
    await _sleep(50);
    for (final entry in _collab.plans.entries) {
      final idx = entry.value.indexWhere((p) => p.id == planId);
      if (idx < 0) continue;
      final old = entry.value[idx];
      if (!old.isPending) throw const BackendException('计划已处理', status: 409, code: 'plan_closed');
      if (expectedVersion != null && expectedVersion != old.revision) {
        throw const BackendException('计划版本已更新，请刷新后重试', status: 409, code: 'revision_conflict');
      }
      final nextState = switch (decision) {
        'approve' => 'approved',
        'revise' => 'revision_requested',
        _ => 'rejected',
      };
      final updated = WorkPlan(
        id: old.id,
        roomId: old.roomId,
        memberId: old.memberId,
        turnKey: old.turnKey,
        steps: old.steps,
        files: old.files,
        risks: old.risks,
        state: nextState,
        revision: old.revision + 1,
        scope: old.scope,
        followupTurnKey: decision == 'approve' ? newId('m') : old.followupTurnKey,
      );
      entry.value[idx] = updated;
      _emit(PlanUpdated(updated));
      _emit(AttentionChanged(roomId: old.roomId, resolved: true));
      return updated;
    }
    throw const BackendException('没有找到该计划', status: 404, code: 'plan_not_found');
  }

  Future<List<CodeReview>> _listReviews(String roomId) async {
    await _sleep(30);
    return List.of(_collab.reviews[roomId] ?? const <CodeReview>[]);
  }

  Future<CodeReview> _startReview(
    String roomId, {
    required String reviewerId,
    required Object target,
    List<String> focus = const [],
  }) async {
    await _sleep(80);
    final targetStr = target is Map ? (target['artifactId'] ?? target['turnKey'] ?? target['range'] ?? '').toString() : target.toString();
    final id = newId('rev');
    final review = CodeReview(
      id: id,
      roomId: roomId,
      target: targetStr,
      reviewerId: reviewerId,
      authorId: 'sol',
      state: 'done',
      turnKey: newId('m'),
      result: '${_name(reviewerId)} 已完成只读审阅${focus.isEmpty ? '' : '（关注：${focus.join('、')}）'}。',
      comments: [
        ReviewComment(
          id: newId('rc'),
          reviewId: id,
          artifactId: targetStr,
          authorId: reviewerId,
          path: 'src/sync/retry.py',
          line: 18,
          side: 'right',
          severity: 'suggestion',
          body: '建议对负值延迟做下限保护，保证退避计时非负。',
          createdAt: DateTime.now(),
        ),
      ],
    );
    (_collab.reviews[roomId] ??= []).insert(0, review);
    if (targetStr.isNotEmpty) {
      (_collab.artifactComments['$roomId/$targetStr'] ??= []).addAll(review.comments);
    }
    _emit(ReviewUpdated(roomId: roomId, reviewId: id, review: review));
    _emit(AttentionChanged(roomId: roomId));
    return review;
  }

  Future<CodeReview> _getReview(String roomId, String reviewId) async {
    await _sleep(25);
    final hit = (_collab.reviews[roomId] ?? const <CodeReview>[]).where((r) => r.id == reviewId).firstOrNull;
    if (hit == null) throw const BackendException('审阅不存在', status: 404);
    return hit;
  }

  Future<List<ReviewComment>> _listArtifactComments(String roomId, String artifactId) async {
    await _sleep(25);
    return List.of(_collab.artifactComments['$roomId/$artifactId'] ?? const <ReviewComment>[]);
  }

  Future<ReviewComment> _postArtifactComment(String roomId, String artifactId, ReviewComment comment) async {
    await _sleep(40);
    final saved = ReviewComment(
      id: newId('rc'),
      reviewId: comment.reviewId,
      artifactId: artifactId,
      authorId: userId,
      path: comment.path,
      line: comment.line,
      side: comment.side,
      severity: comment.severity,
      body: comment.body,
      suggestion: comment.suggestion,
      createdAt: DateTime.now(),
    );
    (_collab.artifactComments['$roomId/$artifactId'] ??= []).add(saved);
    _emit(ReviewUpdated(roomId: roomId, reviewId: comment.reviewId));
    return saved;
  }

  Future<void> _forwardReviewComments(String roomId, String reviewId, List<String> commentIds) async {
    await _sleep(50);
    _addMessage(Message(
      id: newId('e'),
      roomId: roomId,
      authorId: systemId,
      createdAt: DateTime.now(),
      kind: MessageKind.event,
      body: '已将 ${commentIds.length} 条审阅批注转发回作者修改（review $reviewId）',
      meta: {'type': 'review.forwarded', 'reviewId': reviewId},
    ));
  }

  Future<ForkReceipt> _forkRoom(
    String roomId, {
    required String fromMessageId,
    required String name,
    String? clientRequestId,
  }) async {
    await _sleep(120);
    final src = _rooms[roomId];
    if (src == null) throw const BackendException('源圆桌不存在', status: 404);
    final msgs = _messages[roomId] ?? const <Message>[];
    final cut = msgs.indexWhere((m) => m.id == fromMessageId);
    final copied = cut < 0 ? msgs : msgs.sublist(0, cut + 1);
    final created = await createRoom(src.projectId, name: name.trim().isEmpty ? '${src.name}（分叉）' : name.trim(), memberIds: src.memberIds);
    _messages[created.id] = [
      for (final m in copied)
        Message(
          id: '${created.id}-${m.id}',
          roomId: created.id,
          authorId: m.authorId,
          createdAt: m.createdAt,
          to: m.to,
          body: m.body,
          kind: m.kind,
          state: m.state,
        ),
    ];
    return ForkReceipt(
      roomId: created.id,
      sourceRoomId: roomId,
      fromMessageId: fromMessageId,
      messageId: copied.isEmpty ? null : '${created.id}-${copied.last.id}',
      copiedMessages: copied.length,
    );
  }

  Future<WorktreeMerge> _previewWorktreeMerge(String roomId, String memberId) async {
    await _sleep(60);
    return WorktreeMerge(
      worktreeRoot: r'C:\Users\demo\.agents\worktrees\' '$roomId\\$memberId',
      branch: 'agents/$roomId/$memberId',
      baseCommit: '7c4e91a',
      merged: false,
      dirty: false,
      projectDirty: false,
      conflicts: const [],
      canMerge: true,
    );
  }

  Future<WorktreeMerge> _mergeWorktree(String roomId, String memberId, {String action = 'merge'}) async {
    await _sleep(90);
    return WorktreeMerge(
      worktreeRoot: r'C:\Users\demo\.agents\worktrees\' '$roomId\\$memberId',
      branch: 'agents/$roomId/$memberId',
      baseCommit: '7c4e91a',
      merged: action == 'merge',
      dirty: false,
      projectDirty: false,
      conflicts: const [],
      canMerge: false,
    );
  }

  Future<RoomMemory> _getRoomMemory(String roomId) async {
    await _sleep(35);
    return _collab.memories[roomId] ??
        RoomMemory(
          roomId: roomId,
          revision: 1,
          markdown: '# 圆桌长期记忆\n\n- 尚未写入记忆要点。\n',
          etag: '"mem-1"',
          updatedAt: DateTime.now(),
        );
  }

  Future<RoomMemory> _putRoomMemory(String roomId, {required String markdown, required String etag}) async {
    await _sleep(45);
    final cur = await _getRoomMemory(roomId);
    if (etag.isNotEmpty && etag != cur.etag) {
      throw const BackendException('记忆已被其他设备修改，请先刷新', status: 412, code: 'revision_conflict');
    }
    final next = RoomMemory(
      roomId: roomId,
      revision: cur.revision + 1,
      markdown: markdown,
      etag: '"mem-${cur.revision + 1}"',
      updatedAt: DateTime.now(),
    );
    _collab.memories[roomId] = next;
    _emit(MemoryUpdated(roomId: roomId));
    return next;
  }

  Future<List<MemoryProposal>> _listMemoryProposals(String roomId) async {
    await _sleep(30);
    return List.of(_collab.memoryProposals[roomId] ?? const <MemoryProposal>[]);
  }

  Future<void> _resolveMemoryProposal(String roomId, String proposalId, {required String decision}) async {
    await _sleep(45);
    final list = _collab.memoryProposals[roomId];
    if (list == null) throw const BackendException('提案不存在', status: 404);
    final idx = list.indexWhere((p) => p.id == proposalId);
    if (idx < 0) throw const BackendException('提案不存在', status: 404);
    final old = list[idx];
    list[idx] = MemoryProposal(
      id: old.id,
      roomId: old.roomId,
      title: old.title,
      summary: old.summary,
      diff: old.diff,
      baseEtag: old.baseEtag,
      state: decision == 'approve' ? 'approved' : 'rejected',
      createdAt: old.createdAt,
    );
    if (decision == 'approve') {
      final cur = await _getRoomMemory(roomId);
      _collab.memories[roomId] = RoomMemory(
        roomId: roomId,
        revision: cur.revision + 1,
        markdown: '${cur.markdown.trimRight()}\n- **服务端限流**：429 Retry-After 须做 60s 上限截断，防止单次挂起。\n',
        etag: '"mem-${cur.revision + 1}"',
        updatedAt: DateTime.now(),
      );
      _emit(MemoryUpdated(roomId: roomId));
    }
    _emit(MemoryProposalUpdated(roomId: roomId, proposal: list[idx]));
    _emit(AttentionChanged(roomId: roomId, resolved: true));
  }

  Future<List<WarmSeatResult>> _warmRoom(String roomId, {List<String>? memberIds}) async {
    await _sleep(120);
    final ids = memberIds ?? _rooms[roomId]?.memberIds ?? const ['astra', 'carbon', 'sol'];
    return [
      for (var i = 0; i < ids.length; i++)
        WarmSeatResult(
          memberId: ids[i],
          state: 'ready',
          sessionId: _rooms[roomId]?.sessions[ids[i]],
          coldStartMs: 140 + i * 65,
          reused: i == 0,
        ),
    ];
  }

  Future<HostDiagnostics> _hostDiagnostics() async {
    await _sleep(40);
    return HostDiagnostics(
      generatedAt: DateTime.now(),
      hostName: '演示主机',
      hostVersion: 'room-server $kClientVersion（演示）',
      pythonVersion: '3.12.7',
      platform: 'Windows-11-x64',
      runtimes: const [
        {'vendor': 'openai', 'binary': 'codex', 'version': '0.171.0-alpha.13.2', 'status': 'ready', 'recentStderr': []},
        {'vendor': 'google', 'binary': 'agy', 'version': '1.5.18', 'status': 'ready', 'recentStderr': []},
        {'vendor': 'deepseek', 'binary': 'dsh', 'version': '0.2.2-rc.5', 'status': 'ready', 'recentStderr': []},
      ],
      recentErrors: const [],
      dbBytes: 2457600,
      attachmentsBytes: 819200,
    );
  }

  Future<HostHealth> _hostHealth() async {
    await _sleep(25);
    return _collab.health;
  }

  Future<HostSettingsDoc> _hostSettings() async {
    await _sleep(30);
    return _collab.hostSettings;
  }

  Future<HostSettingsDoc> _patchHostSettings(Json patch, {required String etag}) async {
    await _sleep(50);
    final cur = _collab.hostSettings;
    if (etag.isNotEmpty && etag != cur.etag) {
      throw const BackendException('主机配置已被修改，请刷新', status: 412, code: 'revision_conflict');
    }
    final nextRev = cur.revision + 1;
    _collab.hostSettings = HostSettingsDoc(
      defaultMembers: patch['defaultMembers'] is List ? (patch['defaultMembers'] as List).map((e) => '$e').toList() : cur.defaultMembers,
      scribeModel: (patch['scribeModel'] as String?) ?? cur.scribeModel,
      idleMinutes: (patch['idleMinutes'] as num?)?.toInt() ?? cur.idleMinutes,
      maxParallel: (patch['maxParallel'] as num?)?.toInt() ?? cur.maxParallel,
      contextBudgetTokens: (patch['contextBudgetTokens'] as num?)?.toInt() ?? cur.contextBudgetTokens,
      scribeBatchSeconds: (patch['scribeBatchSeconds'] as num?)?.toInt() ?? cur.scribeBatchSeconds,
      retentionDays: (patch['retentionDays'] as num?)?.toInt() ?? cur.retentionDays,
      retentionTurns: (patch['retentionTurns'] as num?)?.toInt() ?? cur.retentionTurns,
      ultraMode: (patch['ultraMode'] as bool?) ?? cur.ultraMode,
      orchestrator: patch['orchestrator'] is Map
          ? OrchestratorConfig.fromJson({
              ...(cur.orchestrator ?? const OrchestratorConfig()).toJson(),
              ...(patch['orchestrator'] as Map).cast<String, Object?>(),
            })
          : cur.orchestrator,
      revision: nextRev,
      etag: '"host-settings-$nextRev"',
    );
    _emit(HostSettingsUpdated(_collab.hostSettings));
    return _collab.hostSettings;
  }

  Future<HostStorage> _hostStorage() async {
    await _sleep(35);
    return const HostStorage(
      bytes: 2457600,
      walBytes: 131072,
      sizeSource: 'sqlite_pages',
      tables: [
        {'name': 'messages', 'rows': 142, 'bytes': 512000},
        {'name': 'process_steps', 'rows': 468, 'bytes': 1140000},
        {'name': 'artifacts', 'rows': 18, 'bytes': 390000},
      ],
    );
  }

  Future<UsageReport> _usageReport({String? roomId, String? runId, String? from, String? to}) async {
    await _sleep(45);
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final all = [
      UsageGroup(
        roomId: 'r-retry',
        memberId: 'sol',
        model: 'gpt-6.2-sol',
        day: today,
        turns: 6,
        measuredTurns: 6,
        inputTokens: 48200,
        cachedInputTokens: 31000,
        outputTokens: 6420,
        reasoningOutputTokens: 2180,
        totalTokens: 54620,
        durationMs: 42300,
      ),
      UsageGroup(
        roomId: 'r-retry',
        memberId: 'carbon',
        model: 'gemini-4-carbon',
        day: today,
        turns: 4,
        measuredTurns: 4,
        inputTokens: 31500,
        cachedInputTokens: 14200,
        outputTokens: 4120,
        reasoningOutputTokens: 980,
        totalTokens: 35620,
        durationMs: 28900,
      ),
      UsageGroup(
        roomId: 'r-resume',
        memberId: 'astra',
        model: 'gpt-6.2-astra',
        day: today,
        turns: 3,
        measuredTurns: 3,
        inputTokens: 22400,
        cachedInputTokens: 12000,
        outputTokens: 3280,
        reasoningOutputTokens: 1120,
        totalTokens: 25680,
        durationMs: 19400,
      ),
    ];
    final byRun = <Json>[];
    for (final entry in _orch.runsByRoom.entries) {
      if (roomId != null && roomId.isNotEmpty && entry.key != roomId) continue;
      for (final r in entry.value) {
        if (runId != null && runId.isNotEmpty && r.id != runId) continue;
        byRun.add({
          'runId': r.id,
          'roomId': r.roomId,
          'title': r.title,
          'state': r.state.wire,
          'turns': r.usage.turns,
          'conductorTurns': r.usage.conductorTurns,
          'totalTokens': r.usage.totalTokens,
          'durationMs': r.usage.durationMs,
          'estimatedUsd': r.usage.estimatedUsd,
        });
      }
    }
    return UsageReport(
      groups: roomId == null || roomId.isEmpty ? all : all.where((g) => g.roomId == roomId).toList(),
      byRun: byRun,
      limitsStatus: 'ok',
      rateLimits: const {'primaryWindowPercent': 18, 'secondaryWindowPercent': 9},
      checkedAt: DateTime.now(),
    );
  }

  Future<List<AcpProfile>> _listAcpProfiles() async {
    await _sleep(30);
    return List.of(_collab.acpProfiles);
  }

  Future<AcpProfile> _createAcpProfile(Json body) async {
    await _sleep(50);
    final id = (body['id'] as String?)?.trim().isNotEmpty == true ? (body['id'] as String).trim() : newId('acp');
    final created = AcpProfile(
      id: id,
      name: (body['name'] as String?) ?? id,
      vendor: 'acp:$id',
      executable: (body['executable'] as String?) ?? '',
      args: (body['args'] as List? ?? const []).map((e) => '$e').toList(),
      readOnlyArgs: body['readOnlyArgs'] is List ? (body['readOnlyArgs'] as List).map((e) => '$e').toList() : null,
      models: (body['models'] as List? ?? const []).map((e) => '$e').toList(),
      loginInstructions: (body['loginInstructions'] as String?) ?? '',
      enabled: body['enabled'] == true && body['termsAcknowledged'] == true,
      termsAcknowledged: body['termsAcknowledged'] == true,
      revision: 1,
      etag: '"acp-$id-1"',
    );
    _collab.acpProfiles.add(created);
    _emit(const AcpProfileUpdated());
    return created;
  }

  Future<AcpProfile> _updateAcpProfile(String id, Json body, {required String etag}) async {
    await _sleep(45);
    final idx = _collab.acpProfiles.indexWhere((p) => p.id == id);
    if (idx < 0) throw const BackendException('ACP 运行时不存在', status: 404);
    final old = _collab.acpProfiles[idx];
    final nextRev = old.revision + 1;
    final next = AcpProfile(
      id: old.id,
      name: (body['name'] as String?) ?? old.name,
      vendor: old.vendor,
      executable: (body['executable'] as String?) ?? old.executable,
      args: body['args'] is List ? (body['args'] as List).map((e) => '$e').toList() : old.args,
      readOnlyArgs: body['readOnlyArgs'] is List ? (body['readOnlyArgs'] as List).map((e) => '$e').toList() : old.readOnlyArgs,
      models: body['models'] is List ? (body['models'] as List).map((e) => '$e').toList() : old.models,
      loginInstructions: (body['loginInstructions'] as String?) ?? old.loginInstructions,
      enabled: body.containsKey('enabled') ? body['enabled'] == true : old.enabled,
      termsAcknowledged: body.containsKey('termsAcknowledged') ? body['termsAcknowledged'] == true : old.termsAcknowledged,
      revision: nextRev,
      etag: '"acp-$id-$nextRev"',
    );
    _collab.acpProfiles[idx] = next;
    _emit(const AcpProfileUpdated());
    return next;
  }

  Future<void> _deleteAcpProfile(String id, {required String etag}) async {
    await _sleep(40);
    _collab.acpProfiles.removeWhere((p) => p.id == id);
    _emit(const AcpProfileUpdated());
  }

  Future<List<AutomationRule>> _listAutomations() async {
    await _sleep(30);
    return List.of(_collab.automations);
  }

  Future<AutomationRule> _createAutomation(Json body) async {
    await _sleep(45);
    final id = newId('auto');
    final rule = AutomationRule(
      id: id,
      name: (body['name'] as String?) ?? '定时任务',
      roomId: (body['roomId'] as String?) ?? 'r-retry',
      prompt: (body['prompt'] as String?) ?? '',
      mode: (body['mode'] as String?) ?? 'direct',
      recipients: (body['recipients'] as List? ?? const []).map((e) => '$e').toList(),
      timezone: (body['timezone'] as String?) ?? 'Asia/Shanghai',
      weekdays: [
        for (final w in (body['weekdays'] as List? ?? const [1, 2, 3, 4, 5]))
          if (w is num) w.toInt(),
      ],
      time: (body['time'] as String?) ?? '09:30',
      enabled: body['enabled'] != false,
      revision: 1,
      etag: '"$id-1"',
    );
    _collab.automations.add(rule);
    _emit(AutomationUpdated(type: 'automation.updated', data: {'id': id}));
    return rule;
  }

  Future<AutomationRule> _updateAutomation(String id, Json body, {required String etag}) async {
    await _sleep(40);
    final idx = _collab.automations.indexWhere((a) => a.id == id);
    if (idx < 0) throw const BackendException('自动化任务不存在', status: 404);
    final old = _collab.automations[idx];
    final nextRev = old.revision + 1;
    final next = AutomationRule(
      id: old.id,
      name: (body['name'] as String?) ?? old.name,
      roomId: (body['roomId'] as String?) ?? old.roomId,
      prompt: (body['prompt'] as String?) ?? old.prompt,
      mode: (body['mode'] as String?) ?? old.mode,
      recipients: body['recipients'] is List ? (body['recipients'] as List).map((e) => '$e').toList() : old.recipients,
      timezone: (body['timezone'] as String?) ?? old.timezone,
      weekdays: body['weekdays'] is List ? [for (final w in (body['weekdays'] as List)) if (w is num) w.toInt()] : old.weekdays,
      time: (body['time'] as String?) ?? old.time,
      enabled: body.containsKey('enabled') ? body['enabled'] == true : old.enabled,
      revision: nextRev,
      etag: '"$id-$nextRev"',
    );
    _collab.automations[idx] = next;
    _emit(AutomationUpdated(type: 'automation.updated', data: {'id': id}));
    return next;
  }

  Future<void> _deleteAutomation(String id, {required String etag}) async {
    await _sleep(35);
    _collab.automations.removeWhere((a) => a.id == id);
    _emit(AutomationUpdated(type: 'automation.updated', data: {'id': id}));
  }

  Future<ProactiveConfig> _getProactive(String roomId) async {
    await _sleep(25);
    return _collab.proactive[roomId] ?? ProactiveConfig(roomId: roomId, mode: 'off', etag: '"proactive-1"', revision: 1);
  }

  Future<ProactiveConfig> _setProactive(String roomId, String mode, {required String etag}) async {
    await _sleep(40);
    final cur = await _getProactive(roomId);
    final nextRev = cur.revision + 1;
    final next = ProactiveConfig(roomId: roomId, mode: mode, etag: '"proactive-$nextRev"', revision: nextRev);
    _collab.proactive[roomId] = next;
    _emit(ProactiveUpdated(roomId: roomId));
    return next;
  }

  Future<List<ProactiveSuggestion>> _listSuggestions(String roomId) async {
    await _sleep(25);
    return List.of(_collab.suggestions[roomId] ?? const <ProactiveSuggestion>[]);
  }

  Future<ProactiveSuggestion> _reviewSuggestion(String roomId, String suggestionId) async {
    await _sleep(35);
    final list = _collab.suggestions[roomId] ?? const <ProactiveSuggestion>[];
    final idx = list.indexWhere((s) => s.id == suggestionId);
    if (idx < 0) throw const BackendException('观察建议不存在', status: 404);
    final old = list[idx];
    final updated = ProactiveSuggestion(
      id: old.id,
      roomId: old.roomId,
      memberId: old.memberId,
      kind: old.kind,
      reason: old.reason,
      state: 'reviewed',
      reviewed: true,
      createdAt: old.createdAt,
    );
    list[idx] = updated;
    _emit(ProactiveUpdated(roomId: roomId));
    return updated;
  }
}
