part of 'mock_backend.dart';

/// 演示模式的圆桌指挥者（Orchestrator · Host 0.9 全三期模拟引擎）。
class _MockOrchestrator {
  _MockOrchestrator(this.b);
  final MockBackend b;

  final Map<String, List<OrchestratorRun>> runsByRoom = {};
  final Map<String, List<RunLogEntry>> logsByRun = {};
  final Map<String, RoomOrchestratorSettings> roomSettings = {};
  OrchestratorHabits hostHabits = OrchestratorHabits(
    scope: 'host',
    markdown: '- 复杂架构设计与迭代评审优先交给 Astra\n'
        '- 前端/桌面端界面交给 Sol，后端/服务端与接口交给 Carbon\n'
        '- 前后端并行实现默认开放每轮 2 轮直接交流，超限分歧转交 Astra 裁决\n'
        '- 测试验证与安全审计完成后产出结构化报告，全过且设计认可后收尾\n',
    revision: 1,
    etag: '"habits-host-1"',
  );
  final Map<String, OrchestratorHabits> roomHabits = {};
  final List<HabitSuggestion> suggestions = [];
  final List<OrchestratorTemplate> templates = [];
  int _seq = 100;

  String _nextId(String prefix) => '${prefix}_${++_seq}';

  void seed(DateTime base) {
    hostHabits = OrchestratorHabits(
      scope: 'host',
      markdown: hostHabits.markdown,
      revision: 1,
      etag: '"habits-host-1"',
      updatedAt: base.subtract(const Duration(hours: 2)),
    );

    final activePlan = OrchestratorPlan(
      version: 2,
      source: '把圆桌指挥者做成核心功能：Astra 先设计，然后 Sol 做前端指挥台、Carbon 做后端运行引擎，可交流 2 轮，完成后回归测试并返回 Astra 评审，最多迭代 3 轮。',
      goal: '圆桌指挥者（Orchestrator）核心前后端并行交付',
      deliverables: const ['冻结接口契约与架构设计', '后端 Host 0.9 指挥引擎（server/）', '前端 0.4.0 交互式指挥台（client/）', '全量自动化回归测试报告'],
      doneWhen: const [
        PlanDoneCondition(id: 'tests', kind: 'testsPass', text: '前后端测试全部通过'),
        PlanDoneCondition(id: 'design', kind: 'approvedBy', member: 'astra', text: 'Astra 审阅最新测试报告后认可设计'),
      ],
      roles: const [
        PlanRole(member: 'astra', responsibility: '架构与接口契约负责人，负责每轮评审与优化'),
        PlanRole(member: 'sol', responsibility: '前端指挥台画布、安排卡与交互实现'),
        PlanRole(member: 'carbon', responsibility: '后端 SQLite 引擎、Worktree 预检与 MCP 工具实现'),
      ],
      tasks: const [
        PlanTask(
          id: 'design',
          title: '冻结契约与架构设计',
          owner: 'astra',
          kind: 'design',
          access: 'write',
          workspace: 'orchestrator',
          inCycle: true,
          instruction: '对齐 REST/WS/SQLite Migration 6 与 Worktree 累计集成契约。',
          addedBy: 'user',
        ),
        PlanTask(
          id: 'frontend',
          title: '前端 0.4.0 指挥台与安排卡',
          owner: 'sol',
          kind: 'implement',
          dependsOn: ['design'],
          access: 'write',
          workspace: 'client',
          acceptanceCommand: 'flutter test',
          inCycle: true,
          instruction: '实现时间线/流程/指挥台三视图联动、实时可编辑 DAG 画布与收敛三模式输入区。',
          addedBy: 'user',
        ),
        PlanTask(
          id: 'backend',
          title: '后端 Host 0.9 指挥引擎',
          owner: 'carbon',
          kind: 'implement',
          dependsOn: ['design'],
          access: 'write',
          workspace: 'server',
          acceptanceCommand: 'pytest -q server/tests',
          inCycle: true,
          instruction: '实现事件唤醒调度、双档模型切换、Worktree 隔离合并与成本归因。',
          addedBy: 'user',
        ),
        PlanTask(
          id: 'test',
          title: '联调回归测试与证据核对',
          owner: 'sol',
          kind: 'test',
          dependsOn: ['frontend', 'backend'],
          access: 'read-only',
          acceptanceCommand: 'flutter test',
          inCycle: true,
          instruction: '核对所有契约接口、Worktree 集成提交与客户端单测并回报失败项。',
          addedBy: 'user',
        ),
        PlanTask(
          id: 'review',
          title: '审阅测试报告与架构收口',
          owner: 'astra',
          kind: 'review',
          dependsOn: ['test'],
          access: 'read-only',
          inCycle: true,
          instruction: '审阅测试报告与关键 diff；全过则认可收尾，否则指出下一轮优化点。',
          addedBy: 'conductor',
        ),
      ],
      channels: const [
        PlanChannel(
          id: 'fe-be',
          members: ['sol', 'carbon'],
          rounds: 2,
          scope: 'perIteration',
          purpose: '前后端字段与 WS 增量事件对齐',
        ),
      ],
      cycle: const PlanCycle(
        tasks: ['design', 'frontend', 'backend', 'test', 'review'],
        maxIterations: 3,
        until: ['tests', 'design'],
        onExhausted: 'askUser',
      ),
      reports: const [
        PlanReportRoute(fromTask: 'test', to: 'astra', format: 'testReport'),
      ],
      checkpoints: const [
        PlanCheckpoint(after: 'design', action: 'showUser'),
      ],
      budget: const PlanBudget(maxTurns: 40, maxMinutes: 240, maxParallel: 3),
      worktreeMode: WorktreeMode.auto,
      proposedCheckItems: const [
        ProposedCheckCommand(
          id: 'chk_server_pytest',
          label: '运行后端全部单测',
          argv: ['pytest', '-q', 'server/tests'],
          workspace: 'server',
        ),
        ProposedCheckCommand(
          id: 'chk_client_flutter',
          label: '运行前端全部单测',
          argv: ['flutter', 'test'],
          workspace: 'client',
        ),
      ],
      proposedCheckCommands: const ['pytest -q server/tests', 'flutter test'],
      locks: const [
        'tasks.design.owner',
        'tasks.frontend.owner',
        'tasks.backend.owner',
        'channels.fe-be.rounds',
        'cycle.maxIterations',
      ],
      assumptions: const [
        '已按分工习惯补充 Astra 审阅步骤作为每轮迭代收口条件',
        '前后端目录不重叠且支持 Git Worktree 智能隔离，测试前自动预检合入集成分支',
      ],
      questions: const [],
    );

    final run1 = OrchestratorRun(
      id: 'run_orch_live',
      roomId: 'r-retry',
      title: '圆桌指挥者核心前后端交付',
      state: RunState.running,
      iteration: 2,
      maxIterations: 3,
      planVersion: 2,
      planEtag: '"plan-2"',
      rootMessageId: 'm-r1',
      planCardMessageId: 'm-r2',
      plan: activePlan,
      approvedCheckGrants: [
        ApprovedCheckGrant(
          id: 'grant_1',
          argv: const ['flutter', 'test'],
          workspace: 'client',
          grantedAt: base.subtract(const Duration(minutes: 42)),
        ),
      ],
      integration: const RunIntegrationState(
        branch: 'agents/r-retry/run-run_orch_live/integration',
        commit: '9b4e1c2',
        state: 'clean',
      ),
      tasks: [
        OrchestratorTaskRun(
          taskId: 'design',
          iteration: 1,
          ownerId: 'astra',
          state: OrchTaskState.done,
          startedAt: base.subtract(const Duration(minutes: 48)),
          finishedAt: base.subtract(const Duration(minutes: 39)),
          lastActivityAt: base.subtract(const Duration(minutes: 39)),
          report: TaskReportInfo(
            at: base.subtract(const Duration(minutes: 39)),
            summary: '完成 v1 冻结契约与 SQLite Migration 6 设计。',
            evidenceStatus: 'verified',
          ),
        ),
        OrchestratorTaskRun(
          taskId: 'design',
          iteration: 2,
          ownerId: 'astra',
          state: OrchTaskState.done,
          startedAt: base.subtract(const Duration(minutes: 20)),
          finishedAt: base.subtract(const Duration(minutes: 14)),
          lastActivityAt: base.subtract(const Duration(minutes: 14)),
          turnKey: 'm-r2',
          report: TaskReportInfo(
            at: base.subtract(const Duration(minutes: 14)),
            summary: 'v2 补齐 planEtag 分离与 Worktree 累计集成预检，解除了第 1 轮 2 项失败原因。',
            artifacts: const ['art-retry-patch'],
            evidenceStatus: 'verified',
          ),
        ),
        OrchestratorTaskRun(
          taskId: 'frontend',
          iteration: 2,
          ownerId: 'sol',
          state: OrchTaskState.working,
          startedAt: base.subtract(const Duration(minutes: 13)),
          lastActivityAt: base.subtract(const Duration(minutes: 1)),
          turnKey: 'm-r2',
          boardItemId: 'bi-retry-1',
          worktree: const TaskWorktreeInfo(
            isolated: true,
            branch: 'agents/r-retry/run-run_orch_live/sol',
            baseCommit: '9b4e1c2',
            headCommit: 'c4f92a1',
            mergeState: 'clean',
          ),
        ),
        OrchestratorTaskRun(
          taskId: 'backend',
          iteration: 2,
          ownerId: 'carbon',
          state: OrchTaskState.working,
          startedAt: base.subtract(const Duration(minutes: 13)),
          lastActivityAt: base.subtract(const Duration(minutes: 2)),
          nudges: 1,
          turnKey: 'm-r3',
          boardItemId: 'bi-retry-2',
          worktree: const TaskWorktreeInfo(
            isolated: true,
            branch: 'agents/r-retry/run-run_orch_live/carbon',
            baseCommit: '9b4e1c2',
            headCommit: 'e71a03b',
            mergeState: 'clean',
          ),
        ),
        const OrchestratorTaskRun(
          taskId: 'test',
          iteration: 2,
          ownerId: 'sol',
          state: OrchTaskState.planned,
        ),
        const OrchestratorTaskRun(
          taskId: 'review',
          iteration: 2,
          ownerId: 'astra',
          state: OrchTaskState.planned,
        ),
      ],
      channels: const [
        OrchestratorChannelState(
          id: 'fe-be',
          members: ['sol', 'carbon'],
          rounds: 2,
          effectiveLimit: 2,
          scope: 'perIteration',
          usedMessages: 2,
          usedRounds: 1,
          unreadByMember: {'sol': 0, 'carbon': 0},
          purpose: '前后端字段与 WS 增量事件对齐',
        ),
      ],
      checks: [
        OrchestratorCheckResult(
          id: 'chk_1',
          iteration: 1,
          argv: const ['flutter', 'test'],
          command: 'flutter test',
          workspace: 'client',
          preApproved: true,
          exitCode: 0,
          passed: true,
          summary: '64 passed, 0 failed',
          outputExcerpt: '00:10 +64: All tests passed!',
          at: base.subtract(const Duration(minutes: 24)),
        ),
      ],
      iterations: [
        OrchestratorIterationSummary(
          iteration: 1,
          startedAt: base.subtract(const Duration(minutes: 48)),
          finishedAt: base.subtract(const Duration(minutes: 21)),
          testsPassed: 12,
          testsFailed: 2,
          testsTotal: 14,
          reviewerId: 'astra',
          approved: false,
          reviewSummary: '发现 planEtag 冲突与 Worktree 多支累计预检缺口，进入第 2 轮修复。',
        ),
        OrchestratorIterationSummary(
          iteration: 2,
          startedAt: base.subtract(const Duration(minutes: 20)),
          testsPassed: 14,
          testsFailed: 0,
          testsTotal: 14,
          reviewerId: 'astra',
          reviewSummary: '第 2 轮前后端并行实现中…',
        ),
      ],
      userItems: [
        RunUserItem(
          id: 'ui_orch_1',
          kind: 'plan_proposal',
          title: 'Sol 建议将前后端交流额度由 2 轮放宽至 3 轮',
          question: 'fe-be 交流轮次属于你锁定的约定，是否同意本轮放宽到 3 轮？',
          options: const ['同意放宽至 3 轮', '保持 2 轮，分歧转 Astra'],
          blocking: false,
          createdAt: base.subtract(const Duration(minutes: 3)),
        ),
      ],
      notes: [
        RunNote(
          id: 'note_1',
          at: base.subtract(const Duration(minutes: 15)),
          text: '第 2 轮启用按 (run, member) Worktree 智能隔离，测试前将执行 merge-tree 累计预检。',
        ),
      ],
      budget: const RunBudgetState(
        turnsUsed: 9,
        maxTurns: 40,
        conductorTurns: 11,
        elapsedMinutes: 46,
        maxMinutes: 240,
        maxParallel: 3,
      ),
      estimate: const RunEstimate(turnsMin: 12, turnsMax: 20),
      checkCandidates: const [
        CheckCandidate(
          id: 'chk_server_pytest',
          label: '运行后端全部单测',
          argv: ['pytest', '-q', 'server/tests'],
          workspace: 'server',
          grantable: true,
        ),
        CheckCandidate(
          id: 'chk_client_flutter',
          label: '运行前端全部单测',
          argv: ['flutter', 'test'],
          workspace: 'client',
          grantable: true,
        ),
      ],
      usage: const RunUsageReport(
        turns: 9,
        measuredTurns: 9,
        conductorTurns: 11,
        totalTokens: 164800,
        inputTokens: 118200,
        outputTokens: 46600,
        cachedInputTokens: 54000,
        reasoningOutputTokens: 18200,
        durationMs: 412000,
        estimatedUsd: null,
        byMember: [
          RunUsageMember(
            memberId: 'astra',
            model: 'gpt-6.2-astra',
            turns: 3,
            measuredTurns: 3,
            durationMs: 140000,
            inputTokens: 46000,
            outputTokens: 16200,
            totalTokens: 62200,
          ),
          RunUsageMember(
            memberId: 'sol',
            model: 'gpt-6.2-sol',
            turns: 3,
            measuredTurns: 3,
            durationMs: 112000,
            inputTokens: 32000,
            outputTokens: 13800,
            totalTokens: 45800,
          ),
          RunUsageMember(
            memberId: 'carbon',
            model: 'gemini-4-carbon',
            turns: 3,
            measuredTurns: 3,
            durationMs: 108000,
            inputTokens: 28000,
            outputTokens: 11200,
            totalTokens: 39200,
          ),
          RunUsageMember(
            memberId: orchestratorId,
            actorRole: 'conductor',
            model: 'gpt-6.2-sol',
            turns: 11,
            measuredTurns: 11,
            durationMs: 52000,
            inputTokens: 12200,
            outputTokens: 5400,
            totalTokens: 17600,
          ),
        ],
        byTask: [
          RunUsageTask(taskId: 'design', iteration: 2, ownerId: 'astra', turns: 2, measuredTurns: 2, durationMs: 96000, totalTokens: 42100),
          RunUsageTask(taskId: 'frontend', iteration: 2, ownerId: 'sol', turns: 2, measuredTurns: 2, durationMs: 82000, totalTokens: 31400),
          RunUsageTask(taskId: 'backend', iteration: 2, ownerId: 'carbon', turns: 2, measuredTurns: 2, durationMs: 79000, totalTokens: 28600),
        ],
        byIteration: [
          RunUsageIteration(iteration: 1, turns: 5, measuredTurns: 5, conductorTurns: 6, durationMs: 224000, totalTokens: 92400),
          RunUsageIteration(iteration: 2, turns: 4, measuredTurns: 4, conductorTurns: 5, durationMs: 188000, totalTokens: 72400),
        ],
      ),
      createdAt: base.subtract(const Duration(minutes: 50)),
      updatedAt: base.subtract(const Duration(minutes: 1)),
      revision: 12,
      etag: '"run-12"',
    );

    final observePlan = OrchestratorPlan(
      version: 1,
      source: '帮我巡检断网重连与退避模块是否存在潜在死锁或未覆盖边界，只读分析后输出报告。',
      goal: '断网重连与退避边界只读巡检（待确认）',
      deliverables: const ['边界风险清单', '建议单测补全项'],
      doneWhen: const [
        PlanDoneCondition(id: 'review', kind: 'approvedBy', member: 'astra', text: 'Astra 复核巡检报告'),
      ],
      roles: const [
        PlanRole(member: 'sol', responsibility: '静态扫描与重连状态机走查'),
        PlanRole(member: 'astra', responsibility: '风险定级与修复建议汇总'),
      ],
      tasks: const [
        PlanTask(
          id: 'scan',
          title: '走查重连状态机与退避边界',
          owner: 'sol',
          kind: 'read',
          access: 'read-only',
          workspace: 'src/sync',
          instruction: '只读核查 decorrelated jitter 与 Retry-After 溢出边界，不修改源码。',
          addedBy: 'user',
        ),
        PlanTask(
          id: 'audit',
          title: '汇总巡检结论与优先级',
          owner: 'astra',
          kind: 'review',
          dependsOn: ['scan'],
          access: 'read-only',
          instruction: '结合扫描结论输出可执行修复建议与风险等级。',
          addedBy: 'conductor',
        ),
      ],
      budget: const PlanBudget(maxTurns: 10, maxMinutes: 45, maxParallel: 2),
      worktreeMode: WorktreeMode.serialize,
      readOnlyObserve: true,
      proposedCheckItems: const [
        ProposedCheckCommand(
          id: 'chk_retry_pytest',
          label: '运行断网重连只读单测',
          argv: ['pytest', '-q', 'tests/test_retry.py'],
          workspace: 'src/sync',
        ),
        ProposedCheckCommand(
          id: 'chk_risky_reset',
          label: '清理并强制重置缓存',
          argv: ['git', 'clean', '-fdx'],
          workspace: '.',
        ),
      ],
      proposedCheckCommands: const ['pytest -q tests/test_retry.py'],
      locks: const ['tasks.scan.owner'],
      assumptions: const ['巡检任务保持全程只读观察，不触碰工作区源码'],
      questions: const [
        PlanQuestion(id: 'scope', question: '报告是否需要附带建议单测补全清单？', defaultAnswer: '需要，按优先级列出 3 项以内'),
      ],
    );

    final runDone = OrchestratorRun(
      id: 'run_orch_done',
      roomId: 'r-retry',
      title: '同步协议幂等重试首轮收口',
      state: RunState.done,
      iteration: 1,
      maxIterations: 2,
      planVersion: 1,
      planEtag: '"plan-done-1"',
      summary: '已完成断网前后双路径幂等重试重构，3 条回归测试全部通过，Astra 审阅认可。',
      tasks: [
        OrchestratorTaskRun(
          taskId: 'design',
          iteration: 1,
          ownerId: 'astra',
          state: OrchTaskState.done,
          startedAt: base.subtract(const Duration(hours: 3, minutes: 20)),
          finishedAt: base.subtract(const Duration(hours: 3, minutes: 10)),
          lastActivityAt: base.subtract(const Duration(hours: 3, minutes: 10)),
        ),
      ],
      budget: const RunBudgetState(
        turnsUsed: 6,
        maxTurns: 20,
        conductorTurns: 5,
        elapsedMinutes: 28,
        maxMinutes: 120,
        maxParallel: 2,
      ),
      estimate: const RunEstimate(turnsMin: 5, turnsMax: 10),
      createdAt: base.subtract(const Duration(hours: 3, minutes: 25)),
      updatedAt: base.subtract(const Duration(hours: 2, minutes: 55)),
      finishedAt: base.subtract(const Duration(hours: 2, minutes: 55)),
      revision: 6,
      etag: '"run-done-6"',
    );

    final run2 = OrchestratorRun(
      id: 'run_orch_draft',
      roomId: 'r-resume',
      title: '断网重连边界只读巡检',
      state: RunState.draft,
      observeOnly: true,
      iteration: 1,
      maxIterations: 1,
      planVersion: 1,
      planEtag: '"plan-1"',
      plan: observePlan,
      checkCandidates: const [
        CheckCandidate(
          id: 'chk_retry_pytest',
          label: '运行断网重连只读单测',
          argv: ['pytest', '-q', 'tests/test_retry.py'],
          workspace: 'src/sync',
          grantable: true,
        ),
        CheckCandidate(
          id: 'chk_risky_reset',
          label: '清理并强制重置缓存',
          argv: ['git', 'clean', '-fdx'],
          workspace: '.',
          grantable: false,
          reason: '包含破坏性工作区清理命令，不允许预授权免审',
        ),
      ],
      estimate: const RunEstimate(turnsMin: 4, turnsMax: 8),
      tasks: const [
        OrchestratorTaskRun(taskId: 'scan', iteration: 1, ownerId: 'sol', state: OrchTaskState.planned),
        OrchestratorTaskRun(taskId: 'audit', iteration: 1, ownerId: 'astra', state: OrchTaskState.planned),
      ],
      userItems: [
        RunUserItem(
          id: 'ui_draft_confirm',
          kind: 'plan_confirm',
          title: '安排卡「断网重连边界只读巡检」待确认开工',
          question: '确认这份只读巡检安排并开始执行吗？',
          options: const ['确认开工', '继续修改'],
          blocking: true,
          createdAt: base.subtract(const Duration(minutes: 4)),
        ),
      ],
      budget: const RunBudgetState(maxTurns: 10, maxMinutes: 45, maxParallel: 2),
      createdAt: base.subtract(const Duration(minutes: 4)),
      updatedAt: base.subtract(const Duration(minutes: 4)),
      revision: 1,
      etag: '"run-1"',
    );

    runsByRoom['r-retry'] = [run1, runDone];
    runsByRoom['r-resume'] = [run2];
    logsByRun[run1.id] = [
      RunLogEntry(
        seq: 1,
        id: 'rlog_1',
        runId: run1.id,
        at: base.subtract(const Duration(minutes: 48)),
        actor: 'conductor',
        kind: 'wakeup',
        title: '规划档编译通过并正式开工（第 1 轮）',
        model: 'gpt-6.2-astra',
        iteration: 1,
        digest: '[00:00 · 第 1/3 轮 · 回合 0/40 · 进行中]\n完成标准：前后端测试全部通过（未满足）；Astra 认可设计（未满足）\n可以派单：design（Astra）',
      ),
      RunLogEntry(
        seq: 2,
        id: 'rlog_2',
        runId: run1.id,
        at: base.subtract(const Duration(minutes: 21)),
        actor: 'conductor',
        kind: 'tool_call',
        tool: 'start_iteration',
        title: '开启第 2 轮迭代：修复 planEtag 与 Worktree 预检',
        model: 'gpt-6.2-astra',
        iteration: 2,
      ),
      RunLogEntry(
        seq: 3,
        id: 'rlog_3',
        runId: run1.id,
        at: base.subtract(const Duration(minutes: 13)),
        actor: 'conductor',
        kind: 'dispatch',
        tool: 'assign',
        title: '→ Sol & Carbon：并行实现前端指挥台与后端引擎（第 2 轮）',
        model: 'gpt-6.2-sol',
        iteration: 2,
        taskId: 'frontend',
      ),
      RunLogEntry(
        seq: 4,
        id: 'rlog_4',
        runId: run1.id,
        at: base.subtract(const Duration(minutes: 6)),
        actor: 'sol',
        kind: 'peer_message',
        title: 'Sol ↔ Carbon：对齐 run.updated 增量 patch 字段（交流第 1/2 轮）',
        iteration: 2,
      ),
      RunLogEntry(
        seq: 5,
        id: 'rlog_5',
        runId: run1.id,
        at: base.subtract(const Duration(minutes: 3)),
        actor: 'conductor',
        kind: 'note',
        tool: 'ask_user',
        title: '生成锁定改动提议：fe-be 交流轮次 2 → 3 轮（等待用户裁决）',
        model: 'gpt-6.2-sol',
        iteration: 2,
      ),
    ];
    logsByRun[run2.id] = [
      RunLogEntry(
        seq: 1,
        id: 'rlog_d1',
        runId: run2.id,
        at: base.subtract(const Duration(minutes: 4)),
        actor: 'conductor',
        kind: 'wakeup',
        title: '已编译只读巡检安排卡（第 1 版），等待用户确认开工',
        model: 'gpt-6.2-astra',
        iteration: 1,
      ),
    ];

    suggestions.add(
      HabitSuggestion(
        id: 'hsug_1',
        runId: run1.id,
        roomId: 'r-retry',
        scope: 'host',
        proposedText: '前后端并行实现时默认启用 Worktree 智能隔离，并在测试前自动执行累计集成预检。',
        reason: '你在最近 2 次全栈指挥运行中都选择了 Worktree auto 模式并顺利隔离交付。',
        createdAt: base.subtract(const Duration(minutes: 8)),
      ),
    );

    templates.addAll([
      OrchestratorTemplate(
        id: 'tpl_fullstack_iter',
        name: '架构设计 → 前后端并行 → 测试迭代',
        description: 'Astra 设计，Sol 与 Carbon 并行实现并开放每轮 2 轮交流，测试回归后返回 Astra 审阅（最多 3 轮）',
        sourceRunId: run1.id,
        planSkeleton: activePlan.toJson(),
        tags: const ['全栈', '并行', '迭代'],
        useCount: 4,
        createdAt: base.subtract(const Duration(days: 1)),
        updatedAt: base.subtract(const Duration(hours: 3)),
      ),
      OrchestratorTemplate(
        id: 'tpl_readonly_audit',
        name: '只读巡检与风险评估',
        description: '全程只读扫描代码边界、汇总风险等级与建议单测，不修改任何工作区文件',
        sourceRunId: run2.id,
        planSkeleton: observePlan.toJson(),
        tags: const ['只读', '巡检', '观察'],
        useCount: 2,
        createdAt: base.subtract(const Duration(days: 2)),
        updatedAt: base.subtract(const Duration(hours: 5)),
      ),
    ]);
  }

  OrchestratorRun _requireRun(String roomId, String runId) {
    final list = runsByRoom[roomId] ?? const <OrchestratorRun>[];
    final hit = list.where((r) => r.id == runId).firstOrNull;
    if (hit == null) throw const BackendException('运行记录不存在', status: 404, code: 'run_not_found');
    return hit;
  }

  OrchestratorRun _saveRun(OrchestratorRun next) {
    final list = runsByRoom.putIfAbsent(next.roomId, () => []);
    final idx = list.indexWhere((r) => r.id == next.id);
    if (idx >= 0) {
      list[idx] = next;
    } else {
      list.insert(0, next);
    }
    return next;
  }

  void _appendLog(String roomId, String runId, String actor, String kind, String title, {String detail = '', String? tool, int? iteration, String? taskId}) {
    final logs = logsByRun.putIfAbsent(runId, () => []);
    final entry = RunLogEntry(
      seq: logs.length + 1,
      id: _nextId('rlog'),
      runId: runId,
      at: DateTime.now(),
      actor: actor,
      kind: kind,
      title: title,
      detail: detail,
      tool: tool,
      iteration: iteration,
      taskId: taskId,
    );
    logs.add(entry);
    b._emit(RunLogAppendedEvent(roomId: roomId, runId: runId, entry: entry));
  }

  OrchestratorRun compileFromMessage(String roomId, String rootMessageId, String body, Json? opts) {
    final autoStart = (opts?['autoStart'] == true) || body.contains('直接开始') || body.contains('跳过确认');
    final observeOnly = opts?['observeOnly'] == true;
    final wtMode = WorktreeModeInfo.fromWire(opts?['worktreeMode']);
    final templateId = opts?['templateId'] as String?;
    final existingRunId = opts?['runId'] as String?;

    if (existingRunId != null && existingRunId.isNotEmpty) {
      final cur = _requireRun(roomId, existingRunId);
      final rev = cur.revision + 1;
      final now = DateTime.now();
      final note = RunNote(id: _nextId('note'), at: now, text: '收到你的插话：$body');
      final next = cur.copyWith(
        notes: [...cur.notes, note],
        updatedAt: now,
        revision: rev,
        etag: '"run-$rev"',
      );
      _saveRun(next);
      _appendLog(roomId, cur.id, 'user', 'user_action', '你向指挥者说：$body', iteration: cur.iteration);
      b._emit(RunUpdatedEvent(roomId: roomId, runId: cur.id, revision: rev, patch: {'updatedAt': now.toIso8601String()}));
      return next;
    }

    final members = b._rooms[roomId]?.memberIds ?? const ['astra', 'sol', 'carbon'];
    final lead = members.contains('astra') ? 'astra' : members.first;
    final fe = members.contains('sol') ? 'sol' : members.first;
    final be = members.contains('carbon') ? 'carbon' : (members.length > 1 ? members[1] : members.first);
    final runId = _nextId('run');
    final now = DateTime.now();
    final title = body.trim().length > 26 ? '${body.trim().substring(0, 26)}…' : body.trim();

    final plan = OrchestratorPlan(
      version: 1,
      source: body,
      goal: title.isEmpty ? '新圆桌指挥任务' : title,
      deliverables: observeOnly ? const ['只读巡检报告', '问题与建议清单'] : const ['整体设计方案', '核心实现代码', '测试验收报告'],
      doneWhen: [
        if (!observeOnly) const PlanDoneCondition(id: 'tests', kind: 'testsPass', text: '测试全部通过'),
        PlanDoneCondition(id: 'approved', kind: 'approvedBy', member: lead, text: '${b._name(lead)} 审阅认可'),
      ],
      roles: [
        PlanRole(member: lead, responsibility: '总体设计与审阅把关'),
        if (fe != lead) PlanRole(member: fe, responsibility: '前端/客户端实现'),
        if (be != lead && be != fe) PlanRole(member: be, responsibility: '后端/服务实现与验证'),
      ],
      tasks: [
        PlanTask(
          id: 'design',
          title: observeOnly ? '只读代码走查' : '方案设计与任务拆解',
          owner: lead,
          kind: observeOnly ? 'read' : 'design',
          access: observeOnly ? 'read-only' : 'write',
          workspace: observeOnly ? null : 'docs',
          inCycle: !observeOnly,
          instruction: '根据用户目标分析现状并输出清晰分工方案。',
        ),
        if (!observeOnly) ...[
          PlanTask(
            id: 'frontend',
            title: '前端与交互实现',
            owner: fe,
            kind: 'implement',
            dependsOn: const ['design'],
            access: 'write',
            workspace: 'client',
            inCycle: true,
            instruction: '按设计实现界面与交互逻辑。',
          ),
          PlanTask(
            id: 'backend',
            title: '后端接口与引擎实现',
            owner: be,
            kind: 'implement',
            dependsOn: const ['design'],
            access: 'write',
            workspace: 'server',
            inCycle: true,
            instruction: '按设计实现后端服务、存储与单测。',
          ),
        ],
        PlanTask(
          id: 'verify',
          title: observeOnly ? '风险定级与报告汇总' : '回归测试与最终审阅',
          owner: lead,
          kind: observeOnly ? 'review' : 'test',
          dependsOn: observeOnly ? const ['design'] : const ['frontend', 'backend'],
          access: 'read-only',
          inCycle: !observeOnly,
          instruction: observeOnly ? '复核走查结果并给出修复建议。' : '核验测试通过并确认达到完成标准。',
          addedBy: 'conductor',
        ),
      ],
      channels: [
        if (!observeOnly && fe != be)
          PlanChannel(id: 'impl-sync', members: [fe, be], rounds: 2, scope: 'perIteration', purpose: '并行实现接口对齐'),
      ],
      cycle: observeOnly
          ? null
          : const PlanCycle(
              tasks: ['design', 'frontend', 'backend', 'verify'],
              maxIterations: 3,
              until: ['tests', 'approved'],
              onExhausted: 'askUser',
            ),
      budget: PlanBudget(maxTurns: observeOnly ? 12 : 30, maxMinutes: observeOnly ? 60 : 180, maxParallel: 3),
      worktreeMode: wtMode,
      readOnlyObserve: observeOnly,
      proposedCheckItems: observeOnly
          ? const []
          : const [
              ProposedCheckCommand(
                id: 'chk_flutter_test',
                label: '运行前端回归测试',
                argv: ['flutter', 'test'],
                workspace: 'client',
              ),
            ],
      proposedCheckCommands: observeOnly ? const [] : const ['flutter test'],
      templateId: templateId,
      locks: const ['tasks.design.owner'],
      assumptions: [
        '已结合分工习惯自动补全负责人与审阅节点',
        if (observeOnly) '只读观察模式：全程禁止写入工作区',
      ],
      questions: const [],
    );

    final run = OrchestratorRun(
      id: runId,
      roomId: roomId,
      title: plan.goal,
      state: autoStart ? RunState.running : RunState.draft,
      observeOnly: observeOnly,
      iteration: 1,
      maxIterations: plan.cycle?.maxIterations ?? 1,
      planVersion: 1,
      planEtag: '"plan-1"',
      rootMessageId: rootMessageId,
      plan: plan,
      checkCandidates: [
        for (final item in plan.proposedCheckItems)
          CheckCandidate(
            id: item.id,
            label: item.label,
            argv: item.argv,
            workspace: item.workspace ?? '.',
            grantable: true,
          ),
      ],
      estimate: RunEstimate(
        turnsMin: observeOnly ? 3 : 8,
        turnsMax: observeOnly ? 6 : 16,
      ),
      tasks: [
        for (final t in plan.tasks)
          OrchestratorTaskRun(
            taskId: t.id,
            iteration: 1,
            ownerId: t.owner,
            state: autoStart && t.dependsOn.isEmpty ? OrchTaskState.working : OrchTaskState.planned,
            startedAt: autoStart && t.dependsOn.isEmpty ? now : null,
            lastActivityAt: autoStart && t.dependsOn.isEmpty ? now : null,
          ),
      ],
      channels: [
        for (final c in plan.channels)
          OrchestratorChannelState(
            id: c.id,
            members: c.members,
            rounds: c.rounds,
            effectiveLimit: c.rounds ?? 8,
            scope: c.scope,
            purpose: c.purpose,
          ),
      ],
      userItems: autoStart
          ? const []
          : [
              RunUserItem(
                id: _nextId('ui'),
                kind: 'plan_confirm',
                title: '安排卡「${plan.goal}」待确认开工',
                question: '确认这份工作安排并开始执行吗？',
                options: const ['确认开工', '继续修改'],
                blocking: true,
                createdAt: now,
              ),
            ],
      budget: RunBudgetState(
        turnsUsed: autoStart ? 1 : 0,
        maxTurns: plan.budget.maxTurns,
        conductorTurns: 1,
        maxMinutes: plan.budget.maxMinutes,
        maxParallel: plan.budget.maxParallel,
      ),
      createdAt: now,
      updatedAt: now,
      revision: 1,
      etag: '"run-1"',
    );
    _saveRun(run);
    _appendLog(
      roomId,
      run.id,
      'conductor',
      'wakeup',
      autoStart ? '已编译安排并直接开工（第 1 轮）' : '已编译工作安排卡（第 1 版），等待确认开工',
      iteration: 1,
    );
    b._emit(RunCreatedEvent(roomId: roomId, run: run.toSummary()));
    b._emit(AttentionChanged(roomId: roomId));
    return run;
  }
}

extension MockBackendOrchestrator on MockBackend {
  Future<RunsPage> _listRuns(String roomId, {String state = 'all', int limit = 30, String? before}) async {
    await _sleep(25);
    final all = _orch.runsByRoom[roomId] ?? const <OrchestratorRun>[];
    final filtered = [
      for (final r in all)
        if (state == 'all' || (state == 'active' ? r.state.isLive : r.state.isTerminal)) r.toSummary(),
    ];
    return RunsPage(runs: filtered.take(limit).toList());
  }

  Future<OrchestratorRun> _getRun(String roomId, String runId) async {
    await _sleep(25);
    return _orch._requireRun(roomId, runId);
  }

  Future<RunLogsPage> _listRunLogs(String roomId, String runId, {int limit = 100, int? beforeSeq, String? kind}) async {
    await _sleep(20);
    _orch._requireRun(roomId, runId);
    final all = _orch.logsByRun[runId] ?? const <RunLogEntry>[];
    final filtered = [
      for (final e in all)
        if ((beforeSeq == null || e.seq < beforeSeq) && (kind == null || kind.isEmpty || e.kind == kind)) e,
    ];
    final slice = filtered.length > limit ? filtered.sublist(filtered.length - limit) : filtered;
    return RunLogsPage(logs: slice, nextBeforeSeq: slice.isNotEmpty && slice.first.seq > 1 ? slice.first.seq : null);
  }

  Future<RunUsageReport> _getRunUsage(String roomId, String runId) async {
    await _sleep(20);
    return _orch._requireRun(roomId, runId).usage;
  }

  Future<OrchestratorRun> _confirmRun(
    String roomId,
    String runId, {
    required String etag,
    Map<String, String>? answers,
    List<String>? checkIds,
    List<Json>? approvedCheckGrants,
    WorktreeMode? worktreeMode,
  }) async {
    await _sleep(35);
    final cur = _orch._requireRun(roomId, runId);
    final now = DateTime.now();
    final rev = cur.revision + 1;
    final plan = cur.plan == null
        ? null
        : OrchestratorPlan.fromJson({
            ...cur.plan!.toJson(),
            if (worktreeMode != null) 'worktreeMode': worktreeMode.name,
          });
    final resolvedFromIds = <ApprovedCheckGrant>[];
    if (checkIds != null) {
      final byId = {for (final c in cur.checkCandidates) c.id: c};
      for (final cid in checkIds) {
        final cand = byId[cid];
        if (cand == null) {
          throw BackendException('未知的验证命令 ID：$cid', status: 400, code: 'invalid_request');
        }
        if (!cand.grantable) {
          throw BackendException(
            cand.reason?.isNotEmpty == true ? cand.reason! : '该命令不允许预授权免审',
            status: 400,
            code: 'invalid_request',
          );
        }
        resolvedFromIds.add(ApprovedCheckGrant(
          id: _orch._nextId('grant'),
          argv: cand.argv,
          workspace: cand.workspace,
          grantedAt: now,
        ));
      }
    }
    final grants = [
      ...cur.approvedCheckGrants,
      ...resolvedFromIds,
      if (checkIds == null)
        for (final g in approvedCheckGrants ?? const <Json>[])
          ApprovedCheckGrant(
            id: _orch._nextId('grant'),
            argv: (g['argv'] as List? ?? const []).map((e) => e.toString()).toList(),
            workspace: g['workspace'] as String? ?? '',
            grantedAt: now,
          ),
    ];
    final tasks = [
      for (final tr in cur.tasks)
        if (tr.state == OrchTaskState.planned &&
            (plan?.tasks.where((t) => t.id == tr.taskId).firstOrNull?.dependsOn.isEmpty ?? false))
          OrchestratorTaskRun(
            taskId: tr.taskId,
            iteration: tr.iteration,
            attempt: tr.attempt,
            ownerId: tr.ownerId,
            state: OrchTaskState.working,
            startedAt: now,
            lastActivityAt: now,
          )
        else
          tr,
    ];
    final userItems = [
      for (final u in cur.userItems)
        if (u.kind == 'plan_confirm')
          RunUserItem(
            id: u.id,
            kind: u.kind,
            title: u.title,
            question: u.question,
            options: u.options,
            blocking: u.blocking,
            resolved: true,
            answer: '已确认开工',
            createdAt: u.createdAt,
            resolvedAt: now,
          )
        else
          u,
    ];
    final next = cur.copyWith(
      state: RunState.running,
      plan: plan,
      approvedCheckGrants: grants,
      tasks: tasks,
      userItems: userItems,
      budget: RunBudgetState(
        turnsUsed: cur.budget.turnsUsed + 1,
        maxTurns: cur.budget.maxTurns,
        conductorTurns: cur.budget.conductorTurns + 1,
        elapsedMinutes: cur.budget.elapsedMinutes,
        maxMinutes: cur.budget.maxMinutes,
        maxParallel: cur.budget.maxParallel,
      ),
      updatedAt: now,
      revision: rev,
      etag: '"run-$rev"',
    );
    _orch._saveRun(next);
    _orch._appendLog(roomId, runId, 'user', 'user_action', '确认安排卡并开始运行', iteration: next.iteration);
    _emit(RunUpdatedEvent(roomId: roomId, runId: runId, revision: rev, patch: {'state': 'running'}));
    _emit(AttentionChanged(roomId: roomId));
    return next;
  }

  Future<OrchestratorRun> _pauseRun(String roomId, String runId, {required String etag, String? reason}) async {
    await _sleep(25);
    final cur = _orch._requireRun(roomId, runId);
    final rev = cur.revision + 1;
    final next = cur.copyWith(state: RunState.paused, updatedAt: DateTime.now(), revision: rev, etag: '"run-$rev"');
    _orch._saveRun(next);
    _orch._appendLog(roomId, runId, 'user', 'user_action', '暂停运行${reason != null && reason.isNotEmpty ? '：$reason' : ''}');
    _emit(RunUpdatedEvent(roomId: roomId, runId: runId, revision: rev, patch: {'state': 'paused'}));
    return next;
  }

  Future<OrchestratorRun> _resumeRun(String roomId, String runId, {required String etag}) async {
    await _sleep(25);
    final cur = _orch._requireRun(roomId, runId);
    final rev = cur.revision + 1;
    final next = cur.copyWith(state: RunState.running, updatedAt: DateTime.now(), revision: rev, etag: '"run-$rev"');
    _orch._saveRun(next);
    _orch._appendLog(roomId, runId, 'user', 'user_action', '继续运行');
    _emit(RunUpdatedEvent(roomId: roomId, runId: runId, revision: rev, patch: {'state': 'running'}));
    return next;
  }

  Future<OrchestratorRun> _stopRun(
    String roomId,
    String runId, {
    required String etag,
    String? reason,
    bool cancelActiveTurns = true,
  }) async {
    await _sleep(25);
    final cur = _orch._requireRun(roomId, runId);
    final now = DateTime.now();
    final rev = cur.revision + 1;
    final next = cur.copyWith(
      state: RunState.stopped,
      summary: reason != null && reason.isNotEmpty ? '已手动停止：$reason' : '已由用户停止运行。',
      updatedAt: now,
      finishedAt: now,
      revision: rev,
      etag: '"run-$rev"',
    );
    _orch._saveRun(next);
    _orch._appendLog(roomId, runId, 'user', 'user_action', '停止运行');
    _emit(RunUpdatedEvent(roomId: roomId, runId: runId, revision: rev, patch: {'state': 'stopped'}));
    return next;
  }

  Future<OrchestratorRun> _patchRunPlan(
    String roomId,
    String runId, {
    required String planEtag,
    required List<PlanPatchOp> ops,
    String? note,
  }) async {
    await _sleep(30);
    final cur = _orch._requireRun(roomId, runId);
    if (cur.plan == null) throw const BackendException('安排尚未就绪', status: 409);
    if (planEtag.isNotEmpty && planEtag != cur.planEtag) {
      throw const BackendException('安排版本已变化，请刷新后重试', status: 412, code: 'revision_conflict');
    }
    final raw = jsonDecode(jsonEncode(cur.plan!.toJson())) as Map<String, Object?>;
    for (final op in ops) {
      final segs = op.path.split('.');
      if (op.op == 'set' && segs.length == 3 && (segs[0] == 'tasks' || segs[0] == 'channels')) {
        final list = (raw[segs[0]] as List).cast<Map<String, Object?>>();
        final item = list.where((e) => e['id'] == segs[1]).firstOrNull;
        if (item != null) item[segs[2]] = op.value;
      } else if (op.op == 'add' && segs.length == 1 && (segs[0] == 'tasks' || segs[0] == 'channels') && op.value is Map) {
        final list = (raw[segs[0]] as List);
        list.add(Map<String, Object?>.from((op.value as Map).cast<String, Object?>()));
      } else if (op.op == 'remove' && segs.length == 2 && (segs[0] == 'tasks' || segs[0] == 'channels')) {
        final list = (raw[segs[0]] as List);
        list.removeWhere((e) => e is Map && e['id'] == segs[1]);
      } else if (op.op == 'set' && segs.length == 1) {
        raw[segs[0]] = op.value;
      } else if (op.op == 'set' && segs.length == 2 && raw[segs[0]] is Map) {
        (raw[segs[0]] as Map<String, Object?>)[segs[1]] = op.value;
      }
    }
    final nextVer = cur.planVersion + 1;
    raw['version'] = nextVer;
    final updatedPlan = OrchestratorPlan.fromJson(raw);
    final nextTasks = [
      for (final tr in cur.tasks)
        if (tr.state == OrchTaskState.planned)
          OrchestratorTaskRun(
            taskId: tr.taskId,
            iteration: tr.iteration,
            attempt: tr.attempt,
            ownerId: updatedPlan.tasks.where((t) => t.id == tr.taskId).firstOrNull?.owner ?? tr.ownerId,
            state: tr.state,
            boardItemId: tr.boardItemId,
            worktree: tr.worktree,
          )
        else
          tr,
    ];
    final nextChannels = [
      for (final ch in updatedPlan.channels)
        () {
          final prev = cur.channels.where((c) => c.id == ch.id).firstOrNull;
          return OrchestratorChannelState(
            id: ch.id,
            members: ch.members,
            rounds: ch.rounds,
            effectiveLimit: ch.rounds ?? 8,
            scope: ch.scope,
            usedMessages: prev?.usedMessages ?? 0,
            usedRounds: prev?.usedRounds ?? 0,
            unreadByMember: prev?.unreadByMember ?? const {},
            purpose: ch.purpose,
          );
        }(),
    ];
    final rev = cur.revision + 1;
    final next = cur.copyWith(
      planVersion: nextVer,
      planEtag: '"plan-$nextVer"',
      plan: updatedPlan,
      tasks: nextTasks,
      channels: nextChannels,
      updatedAt: DateTime.now(),
      revision: rev,
      etag: '"run-$rev"',
    );
    _orch._saveRun(next);
    _orch._appendLog(roomId, runId, 'user', 'user_action', '你在指挥台直接修改了安排（第 $nextVer 版）${note != null && note.isNotEmpty ? '：$note' : ''}');
    _emit(RunPlanUpdatedEvent(
      roomId: roomId,
      runId: runId,
      revision: rev,
      planVersion: nextVer,
      planEtag: next.planEtag,
      plan: updatedPlan,
      actor: 'user',
      note: note ?? '',
    ));
    return next;
  }

  Future<({OrchestratorRun run, OrchestratorTaskRun task})> _runTaskAction(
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
  }) async {
    await _sleep(30);
    final cur = _orch._requireRun(roomId, runId);
    final now = DateTime.now();
    OrchestratorTaskRun? updatedTask;
    final tasks = <OrchestratorTaskRun>[];
    for (final tr in cur.tasks) {
      if (tr.taskId == taskId && tr.iteration == iteration) {
        updatedTask = switch (action) {
          'skip' || 'cancel' => OrchestratorTaskRun(
              taskId: tr.taskId,
              iteration: tr.iteration,
              attempt: tr.attempt,
              ownerId: tr.ownerId,
              state: OrchTaskState.skipped,
              startedAt: tr.startedAt,
              finishedAt: now,
              lastActivityAt: now,
              nudges: tr.nudges,
              worktree: tr.worktree,
            ),
          'retry' => OrchestratorTaskRun(
              taskId: tr.taskId,
              iteration: tr.iteration,
              attempt: tr.attempt + 1,
              ownerId: ownerId ?? tr.ownerId,
              state: OrchTaskState.working,
              startedAt: now,
              lastActivityAt: now,
              worktree: tr.worktree,
            ),
          'nudge' => OrchestratorTaskRun(
              taskId: tr.taskId,
              iteration: tr.iteration,
              attempt: tr.attempt,
              ownerId: tr.ownerId,
              state: tr.state,
              startedAt: tr.startedAt,
              lastActivityAt: now,
              lastNudgeAt: now,
              nudges: tr.nudges + 1,
              worktree: tr.worktree,
              turnKey: tr.turnKey,
            ),
          'reassign' => OrchestratorTaskRun(
              taskId: tr.taskId,
              iteration: tr.iteration,
              attempt: tr.attempt,
              ownerId: ownerId ?? tr.ownerId,
              state: tr.state,
              startedAt: tr.startedAt,
              lastActivityAt: now,
              nudges: tr.nudges,
              worktree: tr.worktree,
              turnKey: tr.turnKey,
            ),
          _ => tr,
        };
        tasks.add(updatedTask);
      } else {
        tasks.add(tr);
      }
    }
    if (updatedTask == null) throw const BackendException('任务实例不存在', status: 404);
    final rev = cur.revision + 1;
    final next = cur.copyWith(tasks: tasks, updatedAt: now, revision: rev, etag: '"run-$rev"');
    _orch._saveRun(next);
    _orch._appendLog(roomId, runId, 'user', action == 'nudge' ? 'nudge' : 'user_action', '对任务 $taskId 执行：$action', iteration: iteration, taskId: taskId);
    _emit(RunTaskUpdatedEvent(roomId: roomId, runId: runId, revision: rev, task: updatedTask));
    return (run: next, task: updatedTask);
  }

  Future<({OrchestratorRun run, RunUserItem item})> _answerRunUserItem(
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
  }) async {
    await _sleep(30);
    final cur = _orch._requireRun(roomId, runId);
    final now = DateTime.now();
    RunUserItem? resolvedItem;
    final items = <RunUserItem>[];
    for (final u in cur.userItems) {
      if (u.id == userItemId) {
        resolvedItem = RunUserItem(
          id: u.id,
          kind: u.kind,
          title: u.title,
          question: u.question,
          options: u.options,
          blocking: u.blocking,
          resolved: true,
          answer: option ?? text ?? (approve == true ? '同意' : '已回复'),
          metadata: u.metadata,
          createdAt: u.createdAt,
          resolvedAt: now,
        );
        items.add(resolvedItem);
      } else {
        items.add(u);
      }
    }
    if (resolvedItem == null) throw const BackendException('待处理项不存在', status: 404);
    final rev = cur.revision + 1;
    final nextState = cur.state == RunState.waitingUser && !items.any((u) => !u.resolved && u.blocking)
        ? RunState.running
        : cur.state;
    final next = cur.copyWith(
      state: nextState,
      userItems: items,
      budget: RunBudgetState(
        turnsUsed: cur.budget.turnsUsed,
        maxTurns: cur.budget.maxTurns + (extendTurns ?? 0),
        conductorTurns: cur.budget.conductorTurns,
        elapsedMinutes: cur.budget.elapsedMinutes,
        maxMinutes: cur.budget.maxMinutes + (extendMinutes ?? 0),
        maxParallel: cur.budget.maxParallel,
      ),
      maxIterations: cur.maxIterations + (extendIterations ?? 0),
      updatedAt: now,
      revision: rev,
      etag: '"run-$rev"',
    );
    _orch._saveRun(next);
    _orch._appendLog(roomId, runId, 'user', 'user_action', '裁决「${resolvedItem.title}」：${resolvedItem.answer}');
    _emit(RunUserItemUpdatedEvent(roomId: roomId, runId: runId, revision: rev, item: resolvedItem));
    _emit(AttentionChanged(roomId: roomId, resolved: true));
    return (run: next, item: resolvedItem);
  }

  Future<RunWorktreeMergeReceipt> _mergeRunWorktrees(
    String roomId,
    String runId, {
    required String etag,
    String action = 'preview',
    String target = 'integration',
    String? memberId,
  }) async {
    await _sleep(35);
    final cur = _orch._requireRun(roomId, runId);
    final members = <String, TaskWorktreeInfo>{};
    for (final tr in cur.tasks) {
      if (tr.worktree != null && tr.worktree!.isolated && (memberId == null || tr.ownerId == memberId)) {
        members[tr.ownerId] = tr.worktree!;
      }
    }
    final results = [
      for (final e in members.entries)
        RunWorktreeMemberResult(
          memberId: e.key,
          branch: e.value.branch ?? '',
          ok: true,
          state: action == 'merge' ? 'merged' : (action == 'abandon' ? 'abandoned' : 'clean'),
          dirty: e.value.dirty,
          conflicts: e.value.conflicts,
        ),
    ];
    final rev = cur.revision + 1;
    final next = action == 'preview'
        ? cur
        : cur.copyWith(
            integration: RunIntegrationState(
              branch: cur.integration.branch ?? 'agents/$roomId/run-$runId/integration',
              commit: 'a81f4d2',
              state: target == 'workspace' ? 'published' : 'clean',
            ),
            updatedAt: DateTime.now(),
            revision: rev,
            etag: '"run-$rev"',
          );
    if (action != 'preview') {
      _orch._saveRun(next);
      _orch._appendLog(roomId, runId, 'host', 'worktree', 'Worktree $action（目标：$target）：${results.length} 个隔离分支全部通过');
    }
    return RunWorktreeMergeReceipt(
      run: next,
      target: target,
      integrationCommit: next.integration.commit,
      results: results,
    );
  }

  Future<OrchestratorRun> _syncRunToMemory(
    String roomId,
    String runId, {
    required String etag,
    String mode = 'propose',
    String? markdown,
  }) async {
    await _sleep(25);
    final cur = _orch._requireRun(roomId, runId);
    final rev = cur.revision + 1;
    final next = cur.copyWith(
      memorySyncState: mode == 'append' ? 'synced' : 'proposed',
      updatedAt: DateTime.now(),
      revision: rev,
      etag: '"run-$rev"',
    );
    _orch._saveRun(next);
    _orch._appendLog(roomId, runId, 'user', 'user_action', '已将运行结论${mode == 'append' ? '写入' : '提议同步至'}圆桌长期记忆');
    return next;
  }

  Future<RoomOrchestratorSettings> _getRoomOrchestratorSettings(String roomId) async {
    await _sleep(20);
    return _orch.roomSettings[roomId] ??
        RoomOrchestratorSettings(
          roomId: roomId,
          effective: _collab.hostSettings.orchestrator ?? const OrchestratorConfig(),
          etag: '"room-orch-1"',
        );
  }

  Future<RoomOrchestratorSettings> _patchRoomOrchestratorSettings(
    String roomId,
    Json patch, {
    required String etag,
  }) async {
    await _sleep(25);
    final prev = await _getRoomOrchestratorSettings(roomId);
    final mergedOverrides = {...prev.overrides, ...patch};
    final baseJson = (_collab.hostSettings.orchestrator ?? const OrchestratorConfig()).toJson();
    for (final e in mergedOverrides.entries) {
      if (e.value != null) baseJson[e.key] = e.value;
    }
    final next = RoomOrchestratorSettings(
      roomId: roomId,
      overrides: mergedOverrides,
      effective: OrchestratorConfig.fromJson(baseJson),
      revision: prev.revision + 1,
      etag: '"room-orch-${prev.revision + 1}"',
    );
    _orch.roomSettings[roomId] = next;
    _emit(OrchestratorSettingsUpdatedEvent(roomId: roomId));
    return next;
  }

  Future<OrchestratorHabits> _getOrchestratorHabits({String? roomId}) async {
    await _sleep(20);
    if (roomId == null) return _orch.hostHabits;
    return _orch.roomHabits[roomId] ??
        OrchestratorHabits(scope: 'room', roomId: roomId, markdown: '', revision: 1, etag: '"habits-room-1"');
  }

  Future<OrchestratorHabits> _putOrchestratorHabits(
    String markdown, {
    String? roomId,
    required String etag,
  }) async {
    await _sleep(25);
    final prev = await _getOrchestratorHabits(roomId: roomId);
    final next = OrchestratorHabits(
      scope: roomId == null ? 'host' : 'room',
      roomId: roomId,
      markdown: markdown,
      revision: prev.revision + 1,
      etag: '"habits-${roomId ?? 'host'}-${prev.revision + 1}"',
      updatedAt: DateTime.now(),
    );
    if (roomId == null) {
      _orch.hostHabits = next;
    } else {
      _orch.roomHabits[roomId] = next;
    }
    _emit(OrchestratorHabitsUpdatedEvent(roomId: roomId, habits: next));
    return next;
  }

  Future<List<HabitSuggestion>> _listHabitSuggestions({String? roomId, String state = 'pending'}) async {
    await _sleep(20);
    return [
      for (final s in _orch.suggestions)
        if ((roomId == null || s.roomId == roomId) && (state == 'all' || s.state == state)) s,
    ];
  }

  Future<HabitSuggestion> _resolveHabitSuggestion(
    String suggestionId, {
    required String decision,
    String? scope,
  }) async {
    await _sleep(25);
    final idx = _orch.suggestions.indexWhere((s) => s.id == suggestionId);
    if (idx < 0) throw const BackendException('习惯建议不存在', status: 404);
    final prev = _orch.suggestions[idx];
    final next = HabitSuggestion(
      id: prev.id,
      runId: prev.runId,
      roomId: prev.roomId,
      scope: scope ?? prev.scope,
      proposedText: prev.proposedText,
      reason: prev.reason,
      state: decision == 'accept' ? 'accepted' : 'dismissed',
      createdAt: prev.createdAt,
    );
    _orch.suggestions[idx] = next;
    if (decision == 'accept') {
      final targetRoom = next.scope == 'room' ? next.roomId : null;
      final curH = await _getOrchestratorHabits(roomId: targetRoom);
      final appended = '${curH.markdown.trimRight()}\n- ${next.proposedText}\n';
      await _putOrchestratorHabits(appended, roomId: targetRoom, etag: curH.etag);
    }
    return next;
  }

  Future<List<OrchestratorTemplate>> _listOrchestratorTemplates({String? roomId}) async {
    await _sleep(20);
    return [
      for (final t in _orch.templates)
        if (roomId == null || t.roomId == null || t.roomId == roomId) t,
    ];
  }

  Future<OrchestratorTemplate> _createOrchestratorTemplate({
    required String name,
    String description = '',
    String? sourceRunId,
    String? roomId,
    List<String> tags = const [],
    Json? planSkeleton,
  }) async {
    await _sleep(25);
    Json skeleton = planSkeleton ?? const {};
    if (skeleton.isEmpty && sourceRunId != null && roomId != null) {
      skeleton = _orch._requireRun(roomId, sourceRunId).plan?.toJson() ?? const {};
    }
    final now = DateTime.now();
    final tpl = OrchestratorTemplate(
      id: _orch._nextId('tpl'),
      name: name,
      description: description,
      roomId: roomId,
      sourceRunId: sourceRunId,
      planSkeleton: skeleton,
      tags: tags,
      createdAt: now,
      updatedAt: now,
    );
    _orch.templates.insert(0, tpl);
    _emit(OrchestratorTemplateUpdatedEvent(roomId: roomId, templateId: tpl.id));
    return tpl;
  }

  Future<OrchestratorTemplate> _updateOrchestratorTemplate(
    String templateId,
    Json patch, {
    required String etag,
  }) async {
    await _sleep(25);
    final idx = _orch.templates.indexWhere((t) => t.id == templateId);
    if (idx < 0) throw const BackendException('模板不存在', status: 404);
    final prev = _orch.templates[idx];
    final next = OrchestratorTemplate(
      id: prev.id,
      name: (patch['name'] as String?) ?? prev.name,
      description: (patch['description'] as String?) ?? prev.description,
      roomId: prev.roomId,
      sourceRunId: prev.sourceRunId,
      planSkeleton: prev.planSkeleton,
      tags: patch['tags'] is List ? (patch['tags'] as List).map((e) => e.toString()).toList() : prev.tags,
      useCount: prev.useCount,
      revision: prev.revision + 1,
      etag: '"tpl-${prev.revision + 1}"',
      createdAt: prev.createdAt,
      updatedAt: DateTime.now(),
    );
    _orch.templates[idx] = next;
    _emit(OrchestratorTemplateUpdatedEvent(roomId: next.roomId, templateId: next.id));
    return next;
  }

  Future<void> _deleteOrchestratorTemplate(String templateId, {required String etag}) async {
    await _sleep(25);
    _orch.templates.removeWhere((t) => t.id == templateId);
    _emit(OrchestratorTemplateUpdatedEvent(templateId: templateId, deleted: true));
  }
}
