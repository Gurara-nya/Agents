import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/events.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/chat/composer.dart';
import 'package:agents_client/ui/orchestrator/orchestrator_console.dart';
import 'package:agents_client/ui/orchestrator/orchestrator_sheets.dart';
import 'package:agents_client/ui/orchestrator/plan_card.dart';

Future<T> _pumpFuture<T>(WidgetTester tester, Future<T> future) async {
  var done = false;
  late T result;
  Object? err;
  StackTrace? st;
  future.then((v) {
    result = v;
    done = true;
  }, onError: (Object e, StackTrace s) {
    err = e;
    st = s;
    done = true;
  });
  for (var i = 0; i < 80 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  if (err != null) Error.throwWithStackTrace(err!, st ?? StackTrace.current);
  expect(done, isTrue);
  return result;
}

void main() {
  group('Windows Host 0.9 圆桌指挥者契约与事件解析', () {
    test('能力位、Run/Plan/Task/Channel/Worktree/Usage 与全部 12 类 WS 事件解析正确', () {
      final caps = HostCapabilities.fromJson({
        'features': [
          'orchestrator.v1',
          'orchestrator.controls',
          'orchestrator.multiRun',
          'members.aliases',
        ],
      });
      expect(caps.orchestratorV1, isTrue);
      expect(caps.orchestratorControls, isTrue);
      expect(caps.orchestratorMultiRun, isTrue);
      expect(caps.membersAliases, isTrue);

      final created = BackendEvent.fromJson({
        'seq': 201,
        'type': 'run.created',
        'data': {
          'roomId': 'r1',
          'run': {
            'id': 'run_abc',
            'roomId': 'r1',
            'title': '并行改造',
            'state': 'running',
            'iteration': 1,
            'maxIterations': 3,
            'etag': '"run-1"',
            'activeTaskCount': 1,
            'doneTaskCount': 1,
            'totalTaskCount': 3,
            'createdAt': '2026-11-29T00:00:00Z',
            'updatedAt': '2026-11-29T00:00:00Z',
          },
        },
      });
      expect(created, isA<RunCreatedEvent>());
      expect((created! as RunCreatedEvent).run.id, 'run_abc');

      for (final type in const [
        'run.updated',
        'run.plan.updated',
        'run.task.updated',
        'run.channel.updated',
        'run.check.recorded',
        'run.worktree.conflict',
        'run.user_item.updated',
      ]) {
        final ev = BackendEvent.fromJson({
          'seq': 202,
          'type': type,
          'data': {'roomId': 'r1', 'runId': 'run_abc'},
        });
        expect(ev, isNotNull, reason: '事件 $type 应正确解析');
      }

      final logEv = BackendEvent.fromJson({
        'seq': 203,
        'type': 'run.log',
        'data': {
          'roomId': 'r1',
          'runId': 'run_abc',
          'entry': {
            'seq': 5,
            'id': 'log_5',
            'runId': 'run_abc',
            'at': '2026-11-29T00:00:00Z',
            'actor': 'conductor',
            'kind': 'tool_call',
            'title': '派发任务 t2',
            'model': 'gpt-6.2-sol',
          },
        },
      });
      expect(logEv, isA<RunLogAppendedEvent>());
      expect((logEv! as RunLogAppendedEvent).entry.model, 'gpt-6.2-sol');

      expect(
        BackendEvent.fromJson({'seq': 204, 'type': 'orchestrator.habits.updated', 'data': {'scope': 'room'}}),
        isA<OrchestratorHabitsUpdatedEvent>(),
      );
      expect(
        BackendEvent.fromJson({'seq': 205, 'type': 'orchestrator.template.updated', 'data': {'templateId': 'tpl_1'}}),
        isA<OrchestratorTemplateUpdatedEvent>(),
      );
      expect(
        BackendEvent.fromJson({'seq': 206, 'type': 'orchestrator.settings.updated', 'data': {'roomId': 'r1'}}),
        isA<OrchestratorSettingsUpdatedEvent>(),
      );

      final item = BoardItem.fromJson({
        'id': 'bi-orch-1',
        'roomId': 'r1',
        'title': '指挥任务投影',
        'status': 'doing',
        'runId': 'run_abc',
        'orchestratorTaskId': 't1',
        'iteration': 2,
        'version': 1,
        'updatedAt': '2026-11-29T00:00:00Z',
      });
      expect(item.runId, 'run_abc');
      expect(item.orchestratorTaskId, 't1');
      expect(item.iteration, 2);
    });

    test('MockBackend 完整覆盖 0.9 指挥编排全链路（并发 Run / 审批授权 / 直接改图 / Worktree / 习惯 / 模板 / 用量）', () async {
      final b = MockBackend();
      addTearDown(b.close);

      // 1. 预置单活跃 Run + 历史完成 Run（r-retry），草案只读 Run 在 r-resume
      final page = await b.listRuns('r-retry');
      expect(page.runs.length, greaterThanOrEqualTo(2));
      final runningSummary = page.runs.firstWhere((r) => r.state == RunState.running);
      final resumePage = await b.listRuns('r-resume');
      final draftSummary = resumePage.runs.firstWhere((r) => r.state == RunState.draft);

      final detail = await b.getRun('r-retry', runningSummary.id);
      expect(detail.plan, isNotNull);
      expect(detail.plan!.tasks, isNotEmpty);
      expect(detail.plan!.channels, isNotEmpty);
      expect(detail.tasks, isNotEmpty);
      expect(detail.plan!.worktreeMode, WorktreeMode.auto);
      expect(detail.estimate, isNotNull);

      // 2. 分离 etag vs planEtag：直接修改 DAG 节点并校验 412 冲突
      await expectLater(
        () => b.patchRunPlan(
          'r-retry',
          detail.id,
          planEtag: '"stale-plan-etag"',
          ops: const [PlanPatchOp(op: 'add', path: 'tasks', value: {'id': 't_bad', 'title': 'x', 'owner': 'sol'})],
        ),
        throwsA(isA<BackendException>().having((e) => e.conflict, 'conflict', isTrue)),
      );
      final patched = await b.patchRunPlan(
        'r-retry',
        detail.id,
        planEtag: detail.planEtag,
        ops: const [
          PlanPatchOp(
            op: 'add',
            path: 'tasks',
            value: {
              'id': 't_doc',
              'title': '补充架构文档',
              'owner': 'carbon',
              'dependsOn': ['t_impl'],
              'access': 'write',
            },
          ),
        ],
      );
      expect(patched.plan!.tasks.any((t) => t.id == 't_doc'), isTrue);
      expect(patched.planEtag, isNot(detail.planEtag));

      // 3. 确认 draft 安排卡：结构化 checkIds 授权 + 拒绝不可授权项
      final draft = await b.getRun('r-resume', draftSummary.id);
      expect(draft.checkCandidates, isNotEmpty);
      final blockedCand = draft.checkCandidates.firstWhere((c) => !c.grantable);
      await expectLater(
        () => b.confirmRun('r-resume', draft.id, etag: draft.etag, checkIds: [blockedCand.id]),
        throwsA(isA<BackendException>().having((e) => e.code, 'code', 'invalid_request')),
      );
      final okCand = draft.checkCandidates.firstWhere((c) => c.grantable);
      final confirmed = await b.confirmRun(
        'r-resume',
        draft.id,
        etag: draft.etag,
        checkIds: [okCand.id],
      );
      expect(confirmed.state, RunState.running);
      expect(confirmed.approvedCheckGrants, isNotEmpty);

      // 4. 默认每圆桌单 Run：超限返回 409 run_limit；主机设置调高到 2 后允许并发新建
      await expectLater(
        () => b.sendMessage(const SendMessageRequest(
          clientMessageId: 'cm-orch-blocked',
          roomId: 'r-retry',
          body: '尝试在默认单 Run 上限下并发启动第二个 Run',
          mode: SendMode.orchestrate,
          orchestrate: {'observeOnly': true},
        )),
        throwsA(isA<BackendException>().having((e) => e.code, 'code', 'run_limit')),
      );
      final hs = await b.hostSettings();
      await b.patchHostSettings({'orchestrator': {'maxActiveRunsPerRoom': 2}}, etag: hs.etag);
      await b.sendMessage(const SendMessageRequest(
        clientMessageId: 'cm-orch-test',
        roomId: 'r-retry',
        body: '帮我调研一下重连退避参数并输出对比表',
        mode: SendMode.orchestrate,
        orchestrate: {'observeOnly': true, 'worktreeMode': 'auto'},
      ));
      final runsAfter = await b.listRuns('r-retry');
      expect(runsAfter.runs.length, page.runs.length + 1);

      final paused = await b.pauseRun('r-retry', patched.id, etag: patched.etag);
      expect(paused.state, RunState.paused);
      final resumed = await b.resumeRun('r-retry', patched.id, etag: paused.etag);
      expect(resumed.state, RunState.running);

      final pendingItem = resumed.pendingUserItems.firstOrNull;
      var latestRun = resumed;
      if (pendingItem != null) {
        final answered = await b.answerRunUserItem(
          'r-retry',
          latestRun.id,
          etag: latestRun.etag,
          userItemId: pendingItem.id,
          text: '同意按默认方案推进',
        );
        latestRun = answered.run;
        expect(answered.item.resolved, isTrue);
      }

      // 5. Worktree 合并预检、集成与记忆同步
      final preview = await b.mergeRunWorktrees('r-retry', latestRun.id, etag: latestRun.etag, action: 'preview');
      expect(preview.results, isNotEmpty);
      final merged = await b.mergeRunWorktrees(
        'r-retry',
        latestRun.id,
        etag: preview.run.etag,
        action: 'merge',
        target: 'workspace',
      );
      expect(merged.target, 'workspace');
      final synced = await b.syncRunToMemory('r-retry', latestRun.id, etag: merged.run.etag);
      expect(synced.memorySyncState, isNot('none'));

      // 6. 习惯（含建议采纳）、模板、房间配置与按 Run 归因用量
      final hostHabits = await b.getOrchestratorHabits();
      expect(hostHabits.markdown, isNotEmpty);
      final habits = await b.getOrchestratorHabits(roomId: 'r-retry');
      final savedHabits = await b.putOrchestratorHabits(
        '${habits.markdown}\n- 每次测试失败优先给 Sol 定位',
        roomId: 'r-retry',
        etag: habits.etag,
      );
      expect(savedHabits.revision, habits.revision + 1);
      final suggestions = await b.listHabitSuggestions(roomId: 'r-retry');
      if (suggestions.isNotEmpty) {
        final resolved = await b.resolveHabitSuggestion(suggestions.first.id, decision: 'accept');
        expect(resolved.state, 'accepted');
      }

      final templates = await b.listOrchestratorTemplates(roomId: 'r-retry');
      final createdTpl = await b.createOrchestratorTemplate(
        name: '测试保存模板',
        description: '验证从 Run 沉淀模板',
        sourceRunId: latestRun.id,
        roomId: 'r-retry',
      );
      expect(createdTpl.name, '测试保存模板');
      final afterCreate = await b.listOrchestratorTemplates(roomId: 'r-retry');
      expect(afterCreate.length, templates.length + 1);
      await b.deleteOrchestratorTemplate(createdTpl.id, etag: createdTpl.etag);

      final roomCfg = await b.getRoomOrchestratorSettings('r-retry');
      final patchedCfg = await b.patchRoomOrchestratorSettings(
        'r-retry',
        {'planningModel': 'gpt-6.2-astra', 'routineModel': 'gpt-6.2-sol'},
        etag: roomCfg.etag,
      );
      expect(patchedCfg.effective.planningModel, 'gpt-6.2-astra');

      final runUsage = await b.usageReport(runId: latestRun.id);
      expect(runUsage.byRun, isNotEmpty);
      final att = await b.getAttention();
      expect(att.counts.orchestrator, greaterThanOrEqualTo(0));
    });
  });

  group('0.4.0 指挥台 / 安排卡 / 收敛输入栏 UI 冒烟测试', () {
    testWidgets('OrchestratorConsole、OrchestratorPlanCard、3 模式 Composer 与习惯/模板弹层正常渲染', (tester) async {
      tester.view.physicalSize = const Size(1440, 920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final app = AppController(AppSettings());
      final backend = MockBackend();
      addTearDown(() async {
        await app.disconnect();
        app.dispose();
      });
      await _pumpFuture(tester, app.connect(backend));
      final room = app.roomController!;
      await _pumpFuture(tester, room.load());
      await _pumpFuture(tester, room.refreshRuns());
      if (room.runs.isNotEmpty) {
        await _pumpFuture(tester, room.selectRun(room.runs.first.id));
      }

      // 1. 全画布指挥台（单 Run 标题+历史下拉 + DAG 画布 + 右侧三标签抽屉「概览 / 记录 / 成本」）
      await tester.pumpWidget(
        AppScope(
          controller: app,
          child: MaterialApp(
            theme: buildTheme(AppColors.dark),
            home: Scaffold(
              body: OrchestratorConsole(room: room, compact: false, topInset: 0),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 200));
      expect(find.byType(OrchestratorConsole), findsOneWidget);
      expect(find.text('概览'), findsOneWidget);
      expect(find.text('记录'), findsOneWidget);
      expect(find.text('成本'), findsOneWidget);

      // 切换右侧抽屉到「记录」和「成本」
      await tester.tap(find.text('记录'));
      await tester.pumpAndSettle(const Duration(milliseconds: 120));
      await tester.tap(find.text('成本'));
      await tester.pumpAndSettle(const Duration(milliseconds: 120));

      // 2. 安排卡（r-resume 草案 Run）渲染：验证命令默认不勾选，展示回合估算
      final draftRun = await _pumpFuture(tester, backend.getRun('r-resume', 'run_orch_draft'));
      await tester.pumpWidget(
        AppScope(
          controller: app,
          child: MaterialApp(
            theme: buildTheme(AppColors.dark),
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: OrchestratorPlanCard(room: room, run: draftRun),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 200));
      expect(find.byType(OrchestratorPlanCard), findsOneWidget);
      expect(find.text('确认开工'), findsOneWidget);
      expect(find.textContaining('预计 4–8 回合，上限 10'), findsOneWidget);
      expect(find.textContaining('将免审执行'), findsNothing);

      // 3. 收敛三模式 Composer（默认「对话」，切到「指挥」后显示「指挥选项」与当前 Run 条）
      await tester.pumpWidget(
        AppScope(
          controller: app,
          child: MaterialApp(
            theme: buildTheme(AppColors.dark),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: Composer(room: room, compact: false),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('指挥'), findsOneWidget);
      expect(find.text('对话'), findsOneWidget);
      expect(find.text('讨论'), findsOneWidget);
      // 默认是「对话」模式，不是「指挥」模式
      expect(find.text('指挥选项'), findsNothing);

      // 点击切换到「指挥」模式，显示「指挥选项」与当前 Run 说话条
      await tester.tap(find.text('指挥'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('指挥选项'), findsOneWidget);
      expect(find.textContaining('说话'), findsOneWidget);

      // 4. 习惯与模板弹层冒烟
      await tester.pumpWidget(
        AppScope(
          controller: app,
          child: MaterialApp(
            theme: buildTheme(AppColors.dark),
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Row(
                  children: [
                    FilledButton(
                      onPressed: () => showOrchestratorHabitsSheet(ctx, roomId: room.roomId),
                      child: const Text('开习惯'),
                    ),
                    FilledButton(
                      onPressed: () => showOrchestratorTemplatesSheet(ctx, roomId: room.roomId, saveFromRun: room.selectedRun),
                      child: const Text('开模板'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('开习惯'));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.textContaining('分工习惯'), findsWidgets);
      await tester.tap(find.byIcon(Icons.close_rounded).last);
      await tester.pumpAndSettle(const Duration(milliseconds: 200));

      await tester.tap(find.text('开模板'));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.textContaining('常用安排模板'), findsWidgets);
    });
  }, skip: !orchestratorUiEnabled);
}
