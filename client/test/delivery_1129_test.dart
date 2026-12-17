import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:agents_client/core/theme.dart';
import 'package:agents_client/core/version.dart';
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/chat/composer.dart';
import 'package:agents_client/ui/context/approval_card.dart';
import 'package:agents_client/ui/context/plan_card.dart';
import 'package:agents_client/ui/members/agent_page.dart';
import 'package:agents_client/ui/members/model_tab.dart';
import 'package:agents_client/ui/orchestrator/orchestrator_console.dart';
import 'package:agents_client/ui/orchestrator/plan_card.dart';
import 'package:agents_client/ui/sheets/settings_sheet.dart';
import 'package:agents_client/ui/sheets/member_admin.dart';
import 'package:agents_client/ui/sidebar/sidebar.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:agents_client/ui/widgets/question_card.dart';
import 'package:agents_client/ui/widgets/user_action_card.dart';

/// 覆写能力位与记录写入载荷的测试用 MockBackend，用于验证旧宿主兜底、checkIds 载荷及 412 冲突等场景。
class _SpyMockBackend extends MockBackend {
  _SpyMockBackend({this.dropCapabilities = const {}});

  final Set<String> dropCapabilities;
  List<String>? lastConfirmedCheckIds;
  SendMessageRequest? lastSendRequest;
  Completer<SendReceipt>? delayedSend;
  Json? lastSeatSettingsPatch;
  bool forceNextSettingsConflict = false;

  @override
  Future<HostCapabilities> capabilities() async {
    final base = await super.capabilities();
    if (dropCapabilities.isEmpty) return base;
    return HostCapabilities(
      features: base.features.difference(dropCapabilities),
      localClient: base.localClient,
      projectsHome: base.projectsHome,
      defaultBranch: base.defaultBranch,
    );
  }

  @override
  Future<OrchestratorRun> confirmRun(
    String roomId,
    String runId, {
    required String etag,
    Map<String, String>? answers,
    List<String>? checkIds,
    List<Json>? approvedCheckGrants,
    WorktreeMode? worktreeMode,
  }) async {
    lastConfirmedCheckIds = checkIds == null ? null : List<String>.of(checkIds);
    return super.confirmRun(
      roomId,
      runId,
      etag: etag,
      answers: answers,
      checkIds: checkIds,
      approvedCheckGrants: approvedCheckGrants,
      worktreeMode: worktreeMode,
    );
  }

  @override
  Future<SendReceipt> sendMessage(SendMessageRequest request) async {
    lastSendRequest = request;
    if (delayedSend case final pending?) return pending.future;
    return super.sendMessage(request);
  }

  @override
  Future<AgentSettings> updateAgentSettings(
    String roomId,
    String memberId,
    Json patch, {
    required String etag,
  }) async {
    lastSeatSettingsPatch = Map<String, Object?>.of(patch);
    if (forceNextSettingsConflict) {
      forceNextSettingsConflict = false;
      // 模拟另一台设备刚修改了同一成员的远端设置，使当前 ETag 过期触发 412。
      final fresh = await agentSettings(roomId, memberId);
      await super.updateAgentSettings(
        roomId,
        memberId,
        {'reasoningEffort': fresh.reasoningEffort == 'high' ? 'medium' : 'high'},
        etag: fresh.etag,
      );
      throw BackendException('revision_conflict', status: 412, code: 'revision_conflict');
    }
    return super.updateAgentSettings(roomId, memberId, patch, etag: etag);
  }
}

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
  for (var i = 0; i < 100 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  if (err != null) Error.throwWithStackTrace(err!, st ?? StackTrace.current);
  expect(done, isTrue, reason: '异步 Future 在规定泵帧内未完成');
  return result;
}

Future<void> _pumpMs(WidgetTester tester, [int ms = 400]) async {
  final steps = (ms / 50).ceil();
  for (var i = 0; i < steps; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Widget _wrapApp(AppController app, Widget body, {AppColors? colors}) => AppScope(
      controller: app,
      child: MaterialApp(
        theme: buildTheme(colors ?? AppColors.dark),
        home: Scaffold(body: body),
      ),
    );

class _PagedFolders extends MockBackend {
  final offsets = <int>[];

  @override
  Future<DirListing> listDirectory(String projectId, String path,
      {int offset = 0, int limit = 200, String? type, String? query}) async {
    expect(type, 'directory');
    offsets.add(offset);
    if (path.isNotEmpty) return DirListing(path: path);
    final name = offset == 0 ? '第一页' : '第二页';
    return DirListing(path: path, items: [DirEntry(path: name, name: name)], nextOffset: offset == 0 ? 200 : null);
  }
}

class _EmptyProjectHost extends MockBackend {
  @override
  Future<List<Project>> listProjects() async => [
    for (final p in await super.listProjects()) p.copyWith(rooms: []),
  ];
}

void main() {
  testWidgets('同桌连续发两组看板，每组工作项都有独立编号', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = AppController(AppSettings()..showLegacySendModes = true);
    final host = _SpyMockBackend();
    addTearDown(() async { await app.disconnect(); app.dispose(); });
    await _pumpFuture(tester, app.connect(host));
    await tester.pumpWidget(_wrapApp(app, Align(alignment: Alignment.bottomCenter,
        child: Composer(room: app.roomController!, compact: false))));
    await _pumpMs(tester);
    await tester.tap(find.byTooltip('旧版发送方式（接力 / 看板协作）'));
    await _pumpMs(tester);
    await tester.tap(find.text('看板协作：按工作项分工完成'));
    await _pumpMs(tester);
    final ids = <String>[];
    for (final title in ['首次检查', '复核']) {
      await tester.enterText(find.byType(TextField).first, title);
      await tester.pump();
      host.delayedSend = Completer<SendReceipt>();
      await tester.tap(find.byTooltip('下发看板任务'));
      await tester.pump();
      final send = host.lastSendRequest!;
      expect(send.mode, SendMode.board);
      expect(send.firstWake, isEmpty);
      ids.add(((send.board!['items'] as List).single as Map)['id'] as String);
      host.delayedSend!.complete(SendReceipt(id: send.clientMessageId));
      await _pumpMs(tester);
    }
    expect(ids.toSet().length, 2);
  });

  testWidgets('没有圆桌的项目从工作区直接建桌并打开', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = AppController(AppSettings());
    addTearDown(() async { await app.disconnect(); app.dispose(); });
    await _pumpFuture(tester, app.connect(_EmptyProjectHost()));
    app.sidebarOpen.value = false;
    await tester.pumpWidget(_wrapApp(app, const WorkspaceShell()));
    await _pumpMs(tester);
    expect(find.text('这个项目还没有圆桌'), findsOneWidget);
    await tester.tap(find.text('新建专题圆桌'));
    await _pumpMs(tester);
    await tester.enterText(find.byType(TextField).first, '验收讨论');
    await tester.tap(find.text('创建圆桌'));
    await _pumpMs(tester, 1400);
    expect(app.room?.name, '验收讨论');
    expect(tester.takeException(), isNull);
  });

  testWidgets('成员工作目录可以续页并选择后续页面的文件夹', (tester) async {
    final app = AppController(AppSettings());
    final host = _PagedFolders();
    addTearDown(() async { await app.disconnect(); app.dispose(); });
    await _pumpFuture(tester, app.connect(host));
    final picked = <String>[];
    await tester.pumpWidget(_wrapApp(app, DirectoryPicker(onChanged: (_, path) => picked.add(path))));
    await _pumpMs(tester);
    await tester.tap(find.text('加载更多文件夹'));
    await _pumpMs(tester);
    expect(host.offsets, [0, 200]);
    expect(picked, ['']);
    expect(find.text('第一页'), findsOneWidget);
    await tester.tap(find.text('第二页'));
    await _pumpMs(tester);
    expect(picked.last, '第二页');
    expect(find.text('加载更多文件夹'), findsNothing);
  });

  testWidgets('中文组字不会误发，迟到的发送失败不会覆盖新输入或触碰已关闭的输入框', (tester) async {
    final app = AppController(AppSettings());
    final host = _SpyMockBackend();
    addTearDown(() async { await app.disconnect(); app.dispose(); });
    await _pumpFuture(tester, app.connect(host));
    await tester.pumpWidget(_wrapApp(app, Align(
      alignment: Alignment.bottomCenter, child: Composer(room: app.roomController!, compact: true),
    )));
    await _pumpMs(tester);
    final field = find.byType(TextField).first;
    await tester.showKeyboard(field);
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: '@S', selection: TextSelection.collapsed(offset: 2), composing: TextRange(start: 1, end: 2),
    ));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(tester.widget<TextField>(field).controller!.text, '@S');
    expect(host.lastSendRequest, isNull);
    await tester.enterText(field, '第一条消息');
    await tester.pump();
    host.delayedSend = Completer<SendReceipt>();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(host.lastSendRequest?.body, '第一条消息');
    await tester.enterText(field, '接着写的内容');
    host.delayedSend!.completeError(const BackendException('请重新提交', status: 409));
    await _pumpMs(tester);
    expect(tester.widget<TextField>(field).controller!.text, '接着写的内容');
    host.delayedSend = Completer<SendReceipt>();
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpWidget(const SizedBox.shrink());
    host.delayedSend!.completeError(const BackendException('超时'));
    await _pumpMs(tester);
    expect(tester.takeException(), isNull);
  });

  group('F2 指挥者交互收敛验收', () {
    testWidgets('按圆桌记住发言方式（首次默认对话）、指挥台自动切换与视图导航不写持久化偏好', (tester) async {
      tester.view.physicalSize = const Size(1440, 920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final settings = AppSettings();
      expect(settings.chatLayout, ChatLayout.timeline);
      final app = AppController(settings);
      final backend = _SpyMockBackend();
      addTearDown(() async {
        await app.disconnect();
        app.dispose();
      });

      await _pumpFuture(tester, app.connect(backend));
      final retryRoom = app.roomController!;
      await _pumpFuture(tester, retryRoom.load());
      await _pumpFuture(tester, retryRoom.refreshRuns());

      // 1. 新圆桌默认发言方式为「对话」；在 r-retry 切到「指挥」后被记住，另一圆桌 r-resume 仍默认为「对话」。
      expect(app.sendModeForRoom('r-retry'), SendMode.direct);
      expect(app.sendModeForRoom('r-resume'), SendMode.direct);

      await tester.pumpWidget(_wrapApp(
        app,
        Align(alignment: Alignment.bottomCenter, child: Composer(room: retryRoom, compact: false)),
      ));
      await _pumpMs(tester, 300);
      expect(find.text('指挥选项'), findsNothing);

      await tester.tap(find.text('指挥'));
      await _pumpMs(tester, 300);
      expect(app.sendModeForRoom('r-retry'), SendMode.orchestrate);
      expect(app.sendModeForRoom('r-resume'), SendMode.direct);
      expect(find.text('指挥选项'), findsOneWidget);
      expect(find.textContaining('说话'), findsOneWidget);

      // 2. 已有进行中 Run 时，直接发言应自动携带 orchestrate.runId 落到当前 Run 上。
      final activeRun = retryRoom.runs.firstWhere((r) => r.state.isLive);
      await tester.enterText(find.byType(TextField).first, '把验收清单里的回归用例补全');
      await _pumpMs(tester, 150);
      await tester.tap(find.byTooltip('交给指挥者'));
      await _pumpMs(tester, 500);
      expect(backend.lastSendRequest, isNotNull);
      expect(backend.lastSendRequest!.mode, SendMode.orchestrate);
      expect(backend.lastSendRequest!.orchestrate?['runId'], activeRun.id);

      // 3. 在指挥台模式下，Run 快捷条右侧只提供「暂停 / 继续 / 停止」，且切至指挥台不改写 settings.chatLayout。
      app.openOrchestratorConsole(targetRoomId: 'r-retry', runId: activeRun.id);
      expect(app.layoutForRoom('r-retry'), ChatLayout.orchestrator);
      expect(app.layoutForRoom('r-resume'), ChatLayout.timeline, reason: '别的圆桌仍保持原视图');
      expect(settings.chatLayout, ChatLayout.timeline, reason: '打开指挥台不写持久化默认视图偏好');

      final intentNotifier = ValueNotifier<ComposerIntent?>(null);
      addTearDown(intentNotifier.dispose);
      await tester.pumpWidget(_wrapApp(
        app,
        Align(
          alignment: Alignment.bottomCenter,
          child: Composer(room: retryRoom, compact: false, inOrchestrator: true, intentNotifier: intentNotifier),
        ),
      ));
      await _pumpMs(tester, 300);
      expect(find.text('暂停'), findsOneWidget);
      expect(find.text('停止'), findsOneWidget);

      // 4. 在默认单 Run 上限（1）下强行发起新 Run，收到 409 run_limit 时不新增消息并给出清晰内联提示。
      final roundsBefore = retryRoom.rounds.length;
      intentNotifier.value = const ComposerIntent(startNewRun: true, prefillText: '同时再开一个并行重构任务');
      await _pumpMs(tester, 250);
      expect(find.text('指挥者会先拟定安排给你确认'), findsOneWidget);

      await tester.tap(find.byTooltip('交给指挥者'));
      await _pumpMs(tester, 600);
      expect(retryRoom.rounds.length, roundsBefore, reason: '409 run_limit 应回滚乐观发送的用户消息');
      expect(find.text('查看当前 Run'), findsOneWidget);
      expect(find.text('主机设置'), findsOneWidget);
    });

    testWidgets('安排卡：编译态取消、验证命令默认全不选与仅传 checkIds、重叠写隔离与旧宿主兜底', (tester) async {
      tester.view.physicalSize = const Size(1440, 920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final app = AppController(AppSettings());
      final backend = _SpyMockBackend();
      addTearDown(() async {
        await app.disconnect();
        app.dispose();
      });
      await _pumpFuture(tester, app.connect(backend));
      app.selectRoom('r-resume');
      final room = app.roomController!;
      await _pumpFuture(tester, room.load());
      await _pumpFuture(tester, room.refreshRuns());
      final draft = await _pumpFuture(tester, backend.getRun('r-resume', 'run_orch_draft'));

      // 1. 编译态显示「指挥者正在拟定安排…」与「取消」。
      final compilingRun = OrchestratorRun(
        id: 'run_compiling_test',
        roomId: 'r-resume',
        title: '正在拟定架构改造',
        state: RunState.compiling,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
      await tester.pumpWidget(_wrapApp(
        app,
        SingleChildScrollView(child: OrchestratorPlanCard(room: room, run: compilingRun)),
      ));
      await _pumpMs(tester, 200);
      expect(find.text('指挥者正在拟定安排…'), findsOneWidget);
      expect(find.text('取消'), findsOneWidget);

      // 2. 草案态：验证命令默认不勾选；不可授权命令禁用并展示原因；勾选后显示「将免审执行 1 条命令」并只回传 checkIds。
      await tester.pumpWidget(_wrapApp(
        app,
        SingleChildScrollView(child: OrchestratorPlanCard(room: room, run: draft)),
      ));
      await _pumpMs(tester, 250);
      expect(find.text('验证命令'), findsOneWidget);
      expect(find.textContaining('预计 4–8 回合，上限 10'), findsOneWidget);
      expect(find.textContaining('锁定 '), findsNothing, reason: '不应再显示「锁定 N 项」术语');
      expect(find.textContaining('将免审执行'), findsNothing, reason: '默认 0 条命令被勾选');

      final blocked = draft.checkCandidates.firstWhere((c) => !c.grantable);
      final grantable = draft.checkCandidates.firstWhere((c) => c.grantable);
      expect(find.textContaining(blocked.reason ?? '禁止'), findsWidgets);

      // 勾选可授权命令
      await tester.tap(find.text(grantable.label));
      await _pumpMs(tester, 200);
      expect(find.text('将免审执行 1 条命令'), findsOneWidget);

      // 确认开工，验证回传的是 checkIds 而非客户端切分 argv
      await tester.tap(find.text('确认开工'));
      await _pumpMs(tester, 450);
      expect(backend.lastConfirmedCheckIds, equals([grantable.id]));

      // 3. 存在重叠并行写目录时才出现「自动隔离 / 排队执行」，默认不显示。
      final overlappingPlan = OrchestratorPlan(
        goal: '并发修改同一目录',
        tasks: const [
          PlanTask(id: 't1', title: '修改控制器 A', owner: 'sol', access: 'write', workspace: 'client/lib/ui', worktree: 'inherit'),
          PlanTask(id: 't2', title: '修改控制器 B', owner: 'carbon', access: 'write', workspace: 'client/lib/ui', worktree: 'inherit'),
        ],
        locks: const ['tasks.t1.owner'],
      );
      expect(overlappingPlan.hasOverlappingParallelWrites, isTrue);
      final overlapRun = OrchestratorRun(
        id: 'run_overlap',
        roomId: 'r-resume',
        title: '重叠并行写验证',
        state: RunState.draft,
        plan: overlappingPlan,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
      await tester.pumpWidget(_wrapApp(
        app,
        SingleChildScrollView(child: OrchestratorPlanCard(room: room, run: overlapRun)),
      ));
      await _pumpMs(tester, 200);
      expect(find.text('自动隔离'), findsOneWidget);
      expect(find.text('排队执行'), findsOneWidget);
      expect(find.byTooltip('这是你指定的，指挥者要改会先问你'), findsOneWidget);

      // 4. 旧宿主缺少 orchestrator.checkIds 时，只展示命令不授权，并显示「宿主升级后可在此授权」。
      final legacyApp = AppController(AppSettings());
      final legacyBackend = _SpyMockBackend(dropCapabilities: const {'orchestrator.checkIds'});
      addTearDown(() async {
        await legacyApp.disconnect();
        legacyApp.dispose();
      });
      await _pumpFuture(tester, legacyApp.connect(legacyBackend));
      legacyApp.selectRoom('r-resume');
      final legacyRoom = legacyApp.roomController!;
      await _pumpFuture(tester, legacyRoom.load());
      final legacyDraft = await _pumpFuture(tester, legacyBackend.getRun('r-resume', 'run_orch_draft'));
      await tester.pumpWidget(_wrapApp(
        legacyApp,
        SingleChildScrollView(child: OrchestratorPlanCard(room: legacyRoom, run: legacyDraft)),
      ));
      await _pumpMs(tester, 200);
      expect(find.text('宿主升级后可在此授权'), findsOneWidget);
      final checkboxes = tester.widgetList<Checkbox>(find.byType(Checkbox)).toList();
      expect(checkboxes, isNotEmpty);
      expect(checkboxes.every((cb) => cb.onChanged == null), isTrue, reason: '旧宿主不支持 checkIds 时应禁用勾选');
    });

    testWidgets('指挥台单 Run 隐藏多 Run 胶囊栏、抽屉仅三标签且无原始枚举值；待办卡共用 UserActionCard', (tester) async {
      tester.view.physicalSize = const Size(1440, 920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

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
      await _pumpFuture(tester, room.selectRun(room.runs.first.id));

      await tester.pumpWidget(_wrapApp(
        app,
        OrchestratorConsole(room: room, compact: false, topInset: 0),
      ));
      await _pumpMs(tester, 350);

      // 只有 1 个活跃 Run：不显示并发新开按钮，历史 Run 收进「历史」下拉
      expect(find.textContaining('历史'), findsWidgets);
      expect(find.text('发起新并行 Run'), findsNothing);
      expect(find.text('概览'), findsOneWidget);
      expect(find.text('记录'), findsOneWidget);
      expect(find.text('成本'), findsOneWidget);
      expect(find.text('集成 none'), findsNothing);
      expect(find.text('clean'), findsNothing);
      expect(find.text('plan_proposal'), findsNothing);
      expect(find.text('verified'), findsNothing);

      // 统一待办卡组件验证：ApprovalCard / QuestionCard / PlanCard / RunUserItemCard 均构建 UserActionCard
      final approval = room.approvals.first;
      final q = QuestionRequest(
        id: 'q-uac',
        roomId: room.roomId,
        memberId: 'sol',
        turnKey: 'tk-uac',
        questions: const [
          QuestionField(
            id: 'f1',
            header: '兼容策略',
            question: '是否保留旧兼容接口？',
            options: [QuestionOption(label: '保留'), QuestionOption(label: '移除')],
          ),
        ],
        createdAt: DateTime.now(),
      );
      final planProp = WorkPlan.fromJson({
        'id': 'pl-uac',
        'roomId': room.roomId,
        'memberId': 'carbon',
        'title': '重构路由表',
        'summary': '先抽离接口层再迁移视图',
        'state': 'pending',
        'version': 1,
        'createdAt': DateTime.now().toIso8601String(),
      });
      final runItem = RunUserItem(
        id: 'ui-uac',
        kind: 'question',
        question: '确认是否合并分支？',
        options: const ['立即合并', '先预览'],
        createdAt: DateTime.now(),
      );
      await tester.pumpWidget(_wrapApp(
        app,
        SingleChildScrollView(
          child: Column(
            children: [
              ApprovalCard(approval: approval),
              QuestionCard(question: q),
              PlanCard(plan: planProp),
              RunUserItemCard(item: runItem, busy: false, onOption: (_) {}),
            ],
          ),
        ),
      ));
      await _pumpMs(tester, 200);
      expect(find.byType(UserActionCard), findsNWidgets(4));
    });
  }, skip: !orchestratorUiEnabled);

  group('F1 成员单页与系统席位验收', () {
    testWidgets('4 页签统一草稿、作用范围切换、改动摘要确认、完全访问二次确认与内嵌审批规则/守卫', (tester) async {
      tester.view.physicalSize = const Size(1440, 920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final app = AppController(AppSettings());
      final backend = _SpyMockBackend();
      addTearDown(() async {
        await app.disconnect();
        app.dispose();
      });
      await _pumpFuture(tester, app.connect(backend));
      final room = app.roomController!;
      await _pumpFuture(tester, room.load());
      await _pumpFuture(tester, room.refreshRuns());

      late BuildContext hostCtx;
      await tester.pumpWidget(_wrapApp(
        app,
        Builder(builder: (ctx) {
          hostCtx = ctx;
          return const SizedBox.expand();
        }),
      ));
      await _pumpMs(tester, 100);

      // 先打开 Astra 的成员单页：验证活跃指挥运行限制为只读的顶部提示
      unawaited(showAgentPage(hostCtx, 'astra'));
      await _pumpMs(tester, 550);
      expect(find.textContaining('限制为只读'), findsOneWidget);
      Navigator.of(hostCtx).pop();
      await _pumpMs(tester, 200);

      // 打开 Carbon 的成员单页（Google / Agy 席位）：测试 4 页签、模型作用域切换、完全访问二次确认与规则/守卫
      unawaited(showAgentPage(hostCtx, 'carbon'));
      await _pumpMs(tester, 600);

      // 1. 顶部 4 页签齐全，底部仅一个「保存」按钮
      expect(find.text('概况'), findsOneWidget);
      expect(find.text('角色'), findsOneWidget);
      expect(find.text('模型'), findsWidgets);
      expect(find.text('权限'), findsWidgets);
      expect(find.text('保存'), findsOneWidget);

      // 2. 切换到「角色」页签，检查别名新提示与「所有圆桌共用」标注，修改职责说明
      await tester.tap(find.text('角色').first);
      await _pumpMs(tester, 250);
      expect(find.text('所有圆桌共用'), findsWidgets);
      expect(find.textContaining('能力请写在职责说明里'), findsWidgets);

      // 3. 切换到「模型」页签，全页唯一模型选择器，切作用范围到「仅本桌」换一个模型，再验证「待保存改动」保留
      await tester.tap(find.text('模型').first);
      await _pumpMs(tester, 350);
      expect(find.byType(ModelEffortPicker), findsOneWidget);
      expect(find.text('仅本桌'), findsOneWidget);
      expect(find.text('作为默认（所有圆桌）'), findsOneWidget);

      // 选择一个不同模型
      final catalog = await _pumpFuture(tester, backend.modelCatalog(Vendor.google));
      final altModel = catalog.models.firstWhere((m) => m != 'gemini-4-pro');
      await tester.tap(find.text(catalog.displayNameOf(altModel) ?? altModel));
      await _pumpMs(tester, 250);
      expect(find.textContaining('待保存改动'), findsOneWidget);

      // 4. 切换到「权限」页签：默认折叠高级区，界面看不到 CLI 参数；能看到 5 档卡片与固定守卫
      await tester.tap(find.text('权限').first);
      await _pumpMs(tester, 300);
      expect(find.text('只读'), findsWidgets);
      expect(find.text('可改项目，先问我'), findsOneWidget);
      expect(find.text('放手做'), findsOneWidget);
      expect(find.text('完全访问'), findsOneWidget);
      expect(find.textContaining('生效优先级'), findsOneWidget);
      expect(find.textContaining('固定守卫'), findsWidgets);
      expect(find.textContaining('--dangerously-skip-permissions'), findsNothing, reason: '默认折叠诊断，界面不得露出 CLI 参数');

      // 选「完全访问」并点「保存」：先弹出高风险二次确认，再弹出改动摘要确认（旧值 → 新值）
      await tester.scrollUntilVisible(find.text('完全访问'), 120, scrollable: find.byType(Scrollable).last);
      await tester.tap(find.text('完全访问'));
      await _pumpMs(tester, 200);
      expect(find.textContaining('待保存改动 2 项'), findsOneWidget);

      await tester.tap(find.text('保存'));
      await _pumpMs(tester, 250);
      expect(find.text('确认开启「完全访问」？'), findsOneWidget);
      await tester.tap(find.text('确认开启完全访问'));
      await _pumpMs(tester, 250);

      // 改动摘要确认弹窗
      expect(find.text('确认保存成员配置'), findsOneWidget);
      expect(find.textContaining('→'), findsWidgets);
      await tester.tap(find.text('确认保存'));
      await _pumpMs(tester, 600);

      // 验证 PATCH 使用了新契约 permissionPreset 且成员本桌模型变为单独覆盖
      expect(backend.lastSeatSettingsPatch?['permissionPreset'], 'fullAccess');
      expect(backend.lastSeatSettingsPatch?['model'], altModel);

      // 5. 切回「模型」页签点击「恢复跟随默认」，保存后验证发送 model: null
      await tester.tap(find.text('模型'));
      await _pumpMs(tester, 250);
      expect(find.text('恢复跟随默认'), findsOneWidget);
      await tester.tap(find.text('恢复跟随默认'));
      await _pumpMs(tester, 200);
      await tester.tap(find.text('保存'));
      await _pumpMs(tester, 250);
      await tester.tap(find.text('确认保存'));
      await _pumpMs(tester, 600);
      expect(backend.lastSeatSettingsPatch?.containsKey('model'), isTrue);
      expect(backend.lastSeatSettingsPatch?['model'], isNull);

      Navigator.of(hostCtx).pop();
      await _pumpMs(tester, 200);
    });

    testWidgets('409 alias_conflict 行内报错与 412 revision_conflict 保留草稿并排对比', (tester) async {
      tester.view.physicalSize = const Size(1440, 920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final app = AppController(AppSettings());
      final backend = _SpyMockBackend();
      addTearDown(() async {
        await app.disconnect();
        app.dispose();
      });
      await _pumpFuture(tester, app.connect(backend));
      final room = app.roomController!;
      await _pumpFuture(tester, room.load());

      late BuildContext hostCtx;
      await tester.pumpWidget(_wrapApp(
        app,
        Builder(builder: (ctx) {
          hostCtx = ctx;
          return const SizedBox.expand();
        }),
      ));
      await _pumpMs(tester, 100);

      unawaited(showAgentPage(hostCtx, 'carbon', initialTab: AgentPageTab.role));
      await _pumpMs(tester, 550);

      // 1. 添加与 Sol 冲突的别名「Sol」，保存触发 409 alias_conflict，在别名框下展示冲突提示
      final aliasField = find.widgetWithText(TextField, '输入别名后按回车添加…');
      await tester.scrollUntilVisible(aliasField, 120, scrollable: find.byType(Scrollable).last);
      await tester.enterText(aliasField, 'Sol');
      await _pumpMs(tester, 150);
      await tester.tap(find.text('添加'));
      await _pumpMs(tester, 200);

      await tester.tap(find.text('保存'));
      await _pumpMs(tester, 250);
      await tester.tap(find.text('确认保存'));
      await _pumpMs(tester, 500);
      expect(find.textContaining('冲突'), findsWidgets);

      // 移除冲突别名以恢复干净草稿
      await tester.tap(find.descendant(of: find.byType(InputChip), matching: find.byType(Icon)).first);
      await _pumpMs(tester, 150);

      // 2. 切换到权限页签修改档位，强制触发 412 revision_conflict，应保留草稿并弹出并排对比框
      await tester.tap(find.text('权限').first);
      await _pumpMs(tester, 300);
      await tester.tap(find.text('只读').first);
      await _pumpMs(tester, 200);
      expect(find.textContaining('待保存改动 1 项'), findsOneWidget);

      backend.forceNextSettingsConflict = true;
      await tester.tap(find.text('保存'));
      await _pumpMs(tester, 250);
      await tester.tap(find.text('确认保存'));
      await _pumpMs(tester, 1800);

      expect(find.text('配置已在其他设备更新（412 冲突）'), findsOneWidget);
      expect(find.textContaining('你的草稿'), findsWidgets);
      expect(find.textContaining('远端最新'), findsWidgets);
      await tester.tap(find.text('保留我的草稿并重试保存'));
      await _pumpMs(tester, 1200);
      expect(backend.lastSeatSettingsPatch?['permissionPreset'], 'readOnly');

      Navigator.of(hostCtx).pop();
      await _pumpMs(tester, 200);
    });

    testWidgets('旧宿主缺失 members.agentPage 兜底回退与系统席位（指挥者 / 书记员）2 页签入口', (tester) async {
      tester.view.physicalSize = const Size(1440, 920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // 1. 旧宿主缺失 members.agentPage：模型页提示「需要宿主升级才能跟随默认」，修改权限写回旧字段而非 permissionPreset
      final legacyApp = AppController(AppSettings());
      final legacyBackend = _SpyMockBackend(dropCapabilities: const {'members.agentPage'});
      addTearDown(() async {
        await legacyApp.disconnect();
        legacyApp.dispose();
      });
      await _pumpFuture(tester, legacyApp.connect(legacyBackend));
      await _pumpFuture(tester, legacyApp.roomController!.load());

      late BuildContext legacyCtx;
      await tester.pumpWidget(_wrapApp(
        legacyApp,
        Builder(builder: (ctx) {
          legacyCtx = ctx;
          return const SizedBox.expand();
        }),
      ));
      await _pumpMs(tester, 100);

      unawaited(showAgentPage(legacyCtx, 'sol', initialTab: AgentPageTab.model));
      await _pumpMs(tester, 550);
      expect(find.textContaining('需要宿主升级才能跟随默认'), findsOneWidget);

      await tester.tap(find.text('权限'));
      await _pumpMs(tester, 250);
      await tester.tap(find.text('只读').first);
      await _pumpMs(tester, 150);
      await tester.tap(find.text('保存'));
      await _pumpMs(tester, 200);
      await tester.tap(find.text('确认保存'));
      await _pumpMs(tester, 550);
      expect(legacyBackend.lastSeatSettingsPatch?.containsKey('permissionPreset'), isFalse);
      expect(legacyBackend.lastSeatSettingsPatch?['accessMode'], 'read-only');

      Navigator.of(legacyCtx).pop();
      await _pumpMs(tester, 200);

      // 2. 系统席位：侧栏展示「系统席位」分组，点开指挥者与书记员均为 2 页签（概况 / 模型），无角色/权限编辑
      final app = AppController(AppSettings());
      final backend = MockBackend();
      addTearDown(() async {
        await app.disconnect();
        app.dispose();
      });
      await _pumpFuture(tester, app.connect(backend));
      await _pumpFuture(tester, app.roomController!.load());

      late BuildContext sysCtx;
      await tester.pumpWidget(_wrapApp(
        app,
        Row(
          children: [
            SizedBox(
              width: 260,
              child: Builder(builder: (ctx) {
                sysCtx = ctx;
                return const Sidebar();
              }),
            ),
            const Expanded(child: SizedBox.shrink()),
          ],
        ),
      ));
      await _pumpMs(tester, 300);
      expect(find.text('系统成员'), findsOneWidget);
      expect(find.text('指挥者'), orchestratorUiEnabled ? findsWidgets : findsNothing);
      expect(find.text('书记员'), findsWidgets);
      if (!orchestratorUiEnabled) return;

      unawaited(showAgentPage(sysCtx, orchestratorId));
      await _pumpMs(tester, 350);
      expect(find.text('概况'), findsOneWidget);
      expect(find.text('模型'), findsOneWidget);
      expect(find.text('角色'), findsNothing);
      expect(find.text('权限'), findsNothing);
      await tester.tap(find.text('模型'));
      await _pumpMs(tester, 200);
      expect(find.text('前往主机设置修改指挥者模型'), findsOneWidget);

      Navigator.of(sysCtx).pop();
      await _pumpMs(tester, 200);
    });

    testWidgets('0.5.0 版本号与 Windows 关闭到系统托盘偏好开关', (tester) async {
      tester.view.physicalSize = const Size(1440, 920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final settings = AppSettings();
      expect(settings.closeToTray, isTrue);
      expect(settings.toJson()['closeToTray'], isTrue);

      final app = AppController(settings);
      final backend = MockBackend();
      addTearDown(() async {
        await app.disconnect();
        app.dispose();
      });
      await _pumpFuture(tester, app.connect(backend));

      late BuildContext hostCtx;
      await tester.pumpWidget(_wrapApp(
        app,
        Builder(builder: (ctx) {
          hostCtx = ctx;
          return const SizedBox.expand();
        }),
      ));
      await _pumpMs(tester, 100);

      unawaited(showSettingsSheet(hostCtx, initialTab: SettingsTab.general));
      await _pumpMs(tester, 350);
      expect(find.text('Agents $kClientVersion'), findsOneWidget);
      // 系统托盘只在 Windows 桌面端提供；其他平台的设置页不显示这一项。
      if (Platform.isWindows) {
        expect(find.text('关闭时退至系统托盘'), findsOneWidget);

        await tester.scrollUntilVisible(find.text('关闭时退至系统托盘'), 100, scrollable: find.byType(Scrollable).last);
        final traySwitch = find.descendant(
          of: find.ancestor(of: find.text('关闭时退至系统托盘'), matching: find.byType(Row)).first,
          matching: find.byType(Switch),
        );
        await tester.tap(traySwitch);
        await _pumpMs(tester, 150);
        expect(settings.closeToTray, isFalse);
        expect(settings.toJson()['closeToTray'], isFalse);
      } else {
        expect(find.text('关闭时退至系统托盘'), findsNothing);
      }

      Navigator.of(hostCtx).pop();
      await _pumpMs(tester, 200);
    });
  });
}
