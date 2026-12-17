import 'dart:async';

import 'package:agents_client/app.dart';
import 'package:agents_client/core/platform.dart';
import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/events.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/context/progress_tab.dart';
import 'package:agents_client/ui/process/turn_detail.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:agents_client/ui/widgets/markdown_text.dart';
import 'package:agents_client/ui/widgets/reading_pane.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'workspace_test_support.dart';

class _ProgressBackend extends MockBackend {
  final byTurn = <String, List<ProcessStep>>{};
  final reads = <String>[];
  final offsets = <int>[];
  final bodies = <String, String>{};
  final blocked = <String, Completer<void>>{};
  final failed = <String>{};

  @override
  Future<ProcessDetail> processDetail(
    String roomId,
    String turnKey,
    String stepId, {
    int offset = 0,
    int limit = 4096,
    int? generation,
    int? tail,
  }) async {
    final body = bodies[stepId]!;
    return ProcessDetail(
      step: byTurn[turnKey]!.firstWhere((s) => s.id == stepId),
      offset: offset,
      text: String.fromCharCodes(body.runes.skip(offset)),
      total: body.runes.length,
    );
  }

  @override
  Future<ProcessStepPage> processSteps(
    String roomId,
    String turnKey, {
    String? group,
    int offset = 0,
    int limit = 200,
    String? fileFormat,
  }) async {
    expectSync(group, isNull);
    reads.add(turnKey);
    offsets.add(offset);
    if (blocked[turnKey] case final gate?) await gate.future;
    if (failed.remove(turnKey)) throw StateError('temporary failure');
    final steps = byTurn[turnKey] ?? const [];
    return ProcessStepPage(items: steps.skip(offset).toList(), total: steps.length);
  }
}

void main() {
  testWidgets('慢回合不阻塞其他进度，部分失败时可以只重试失败项', (tester) async {
    final backend = _ProgressBackend();
    final room = RoomController(roomId: 'progress', backend: backend)..loading = false;
    final settings = AppSettings();
    final app = AppController(settings);
    for (final id in ['slow', 'retry', 'fast']) {
      room.apply(
        MessageCreated(
          Message(
            id: id,
            roomId: room.roomId,
            authorId: 'astra',
            createdAt: DateTime(2026),
            processRef: ProcessRef(turnKey: id),
          ),
        ),
      );
      backend.byTurn[id] = [
        ProcessStep(id: id, group: 'progress', kind: 'summary', title: '摘要', preview: id, status: StepStatus.done),
      ];
    }
    backend.blocked['slow'] = Completer<void>();
    backend.failed.add('retry');
    await tester.pumpWidget(
      AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(body: ProgressTab(room: room)),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(find.text('fast'), findsOneWidget);
    expect(find.text('slow'), findsNothing);
    await tester.tap(find.text('重试 1 个回合'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(find.text('retry'), findsOneWidget);
    expect(backend.reads.where((id) => id == 'fast'), hasLength(1));
    backend.blocked['slow']!.complete();
    await tester.pumpAndSettle();
    expect(find.text('slow'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    room.dispose();
    app.dispose();
    settings.dispose();
    await backend.close();
  });

  testWidgets('点击时间线成员卡片打开和流程图相同的工作过程', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const AgentsApp(demo: true));
    await waitForWorkspace(tester);
    final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));
    if (!orchestratorUiEnabled) {
      expect(find.text('指挥'), findsNothing);
      app.setRoomLayout(app.roomId!, ChatLayout.orchestrator);
      expect(app.layoutForRoom(app.roomId), ChatLayout.timeline);
    }
    final defer = find.byTooltip('稍后处理');
    if (defer.evaluate().isNotEmpty) {
      await tester.tap(defer);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 550));
    }
    final card = find.byKey(const ValueKey('timeline-turn-m5'));
    await tester.ensureVisible(card);
    final rect = tester.getRect(card);
    await tester.tapAt(Offset(rect.center.dx, rect.top + 15));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(TurnDetail), findsOneWidget);
    await app.disconnect();
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('进度直接显示公开正文，工具内容按需展开', (tester) async {
    final backend = _ProgressBackend();
    final room = RoomController(roomId: 'progress', backend: backend)..loading = false;
    final settings = AppSettings();
    final app = AppController(settings);
    final start = DateTime(2026);
    Message message(String id, String member) => Message(
      id: id,
      roomId: room.roomId,
      authorId: member,
      createdAt: start,
      processRef: ProcessRef(turnKey: id),
      state: MessageState.streaming,
    );
    ProcessStep step(String id, String kind, String text, int seconds) => ProcessStep(
      id: id,
      group: 'progress',
      kind: kind,
      title: kind,
      status: StepStatus.running,
      preview: text,
      startedAt: start.add(Duration(seconds: seconds)),
    );
    backend.byTurn['a'] = [step('summary', 'summary', '正在检查输入', 0)];
    room.apply(MessageCreated(message('a', 'astra')));
    await tester.pumpWidget(
      AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(body: ProgressTab(room: room)),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump();
    expect(find.text('正在检查输入'), findsOneWidget);
    expect(find.text('模型公开摘要'), findsNothing);
    expect(find.text('跟随最新'), findsOneWidget);
    backend.byTurn['a'] = [step('summary', 'summary', '已检查输入', 0), step('tool', 'toolProgress', '内部工具进度', 1)];
    backend.byTurn['b'] = [step('reply', 'narration', '已经复核结果', 2)];
    room.apply(MessageCreated(message('b', 'sol')));
    room.apply(const ProcessUpdated(roomId: 'progress', turnKey: 'a', group: 'progress'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 80));
    }
    expect(find.text('正在检查输入'), findsNothing);
    expect(find.text('已检查输入'), findsOneWidget);
    expect(find.text('已经复核结果'), findsOneWidget);
    expect(find.text('内部工具进度'), findsNothing);
    expect(room.count, 2);
    expect(backend.reads, contains('b'));
    expect(find.text('过程回复'), findsNothing);
    expect(find.byTooltip('展开 toolProgress'), findsOneWidget);
    await tester.tap(find.byTooltip('展开 toolProgress'));
    await tester.pump();
    expect(find.text('内部工具进度'), findsOneWidget);
    expect(find.text('已暂停跟随'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    room.dispose();
    app.dispose();
    settings.dispose();
    await backend.close();
  });

  testWidgets('长文独立滚动，暂停后追加不夺走位置，跟随可重新定位，多帧合并增量请求', (tester) async {
    final backend = _ProgressBackend();
    final room = RoomController(roomId: 'progress', backend: backend)..loading = false;
    final settings = AppSettings();
    final app = AppController(settings);
    final text = List.generate(80, (i) => '长文第 $i 行，含有中文与 🎯').join('\n');
    ProcessStep prose(String id, String body) => ProcessStep(
      id: id,
      group: 'progress',
      kind: 'narration',
      title: '过程回复',
      status: StepStatus.done,
      preview: body.substring(0, body.length.clamp(0, 18)),
      hasText: true,
      detailLength: body.runes.length,
    );
    backend.bodies['long'] = text;
    backend.byTurn['one'] = [prose('brief', '短文'), prose('long', text), prose('last', '原结尾')];
    room.apply(
      MessageCreated(
        Message(
          id: 'one',
          roomId: 'progress',
          authorId: 'astra',
          createdAt: DateTime(2026),
          state: MessageState.streaming,
          processRef: const ProcessRef(turnKey: 'one'),
        ),
      ),
    );
    await tester.pumpWidget(
      AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(
            body: SizedBox(width: 320, height: 300, child: ProgressTab(room: room)),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    final outer = tester.widget<ListView>(find.byType(ListView)).controller!;
    expect(outer.position.maxScrollExtent, greaterThan(0));
    expect(outer.position.extentAfter, lessThan(2));
    final pane = find.ancestor(of: find.text(text), matching: find.byType(ReadingPane));
    expect(tester.getSize(pane).height, lessThanOrEqualTo(216));
    final inner = tester
        .widget<SingleChildScrollView>(find.descendant(of: pane, matching: find.byType(SingleChildScrollView)))
        .controller!;
    await tester.drag(pane, const Offset(0, -80));
    await tester.pumpAndSettle();
    expect(inner.offset, greaterThan(0));
    await tester.drag(pane, const Offset(0, 50));
    await tester.pumpAndSettle();
    expect(find.text('已暂停跟随'), findsOneWidget);
    final saved = outer.offset;
    backend.byTurn['one']!.add(prose('new', '新的结尾'));
    for (var i = 0; i < 5; i++) {
      room.apply(ProcessUpdated(roomId: 'progress', turnKey: 'one', stepId: 'new', revision: i + 1));
    }
    await tester.pump(const Duration(milliseconds: 340));
    await tester.pumpAndSettle();
    expect(backend.offsets, [0, 3]);
    expect(outer.offset, closeTo(saved, 1));
    expect(outer.position.extentAfter, greaterThan(2));
    await tester.tap(find.text('跟随最新'));
    await tester.pumpAndSettle();
    expect(outer.position.extentAfter, lessThan(2));
    expect(find.text('新的结尾').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    room.dispose();
    app.dispose();
    settings.dispose();
    await backend.close();
  });

  testWidgets('同回合只画一个节点，连续工具合并，失败步骤和下一回合保持独立', (tester) async {
    final backend = _ProgressBackend();
    final room = RoomController(roomId: 'progress', backend: backend)..loading = false;
    final settings = AppSettings();
    final app = AppController(settings);
    final start = DateTime(2026, 1, 1, 9);
    for (final id in ['first', 'second']) {
      room.apply(
        MessageCreated(
          Message(
            id: id,
            roomId: room.roomId,
            authorId: 'sol',
            createdAt: start.add(Duration(minutes: id == 'first' ? 0 : 1)),
            processRef: ProcessRef(turnKey: id),
            state: MessageState.done,
          ),
        ),
      );
      backend.byTurn[id] = [
        for (var i = 0; i < (id == 'first' ? 3 : 1); i++) ...[
          ProcessStep(
            id: 'tool-$i',
            group: 'tools',
            kind: 'tool',
            title: '$id-$i',
            status: i == 2 ? StepStatus.failed : StepStatus.done,
            preview: '原文 $id-$i',
          ),
          if (id == 'first' && i == 0)
            const ProcessStep(
              id: 'progress-0',
              parentId: 'tool-0',
              group: 'progress',
              kind: 'toolProgress',
              title: '工具进度',
              status: StepStatus.done,
            ),
        ],
      ];
    }
    await tester.pumpWidget(
      AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.light),
          home: Scaffold(
            body: SizedBox(width: 300, child: ProgressTab(room: room)),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(find.byTooltip('打开 sol 的完整工作过程'), findsNWidgets(2));
    expect(find.byTooltip('展开 first-2'), findsOneWidget);
    expect(find.byTooltip('展开 second-0'), findsOneWidget);
    expect(find.byTooltip('展开 first-0'), findsNothing);
    await tester.tap(find.byTooltip('展开 工具调用（3 步）'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('展开 first-0'), findsOneWidget);
    expect(find.byTooltip('展开 工具进度'), findsOneWidget);
    await tester.tap(find.byTooltip('展开 first-1'));
    await tester.pump();
    expect(find.text('原文 first-1'), findsOneWidget);
    expect(find.text('原文 first-0'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    room.dispose();
    app.dispose();
    settings.dispose();
    await backend.close();
  });

  testWidgets('可以翻到较早回合的折叠进度', (tester) async {
    final backend = _ProgressBackend();
    final room = RoomController(roomId: 'progress', backend: backend)..loading = false;
    final settings = AppSettings();
    final app = AppController(settings);
    for (var day = 1; day <= 17; day++) {
      final id = 'turn-$day';
      room.apply(
        MessageCreated(
          Message(
            id: id,
            roomId: room.roomId,
            authorId: 'sol',
            createdAt: DateTime(2026, 1, day),
            processRef: ProcessRef(turnKey: id),
            state: MessageState.done,
          ),
        ),
      );
    }
    backend.byTurn['turn-1'] = [
      const ProcessStep(
        id: 'old',
        group: 'progress',
        kind: 'summary',
        title: 'summary',
        status: StepStatus.done,
        preview: '早期工作记录',
      ),
    ];
    await tester.pumpWidget(
      AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(body: ProgressTab(room: room)),
        ),
      ),
    );
    for (var batch = 0; batch < 4; batch++) {
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
    }
    expect(backend.reads, isNot(contains('turn-1')));
    await tester.tap(find.text('加载更早的进度'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(backend.reads, contains('turn-1'));
    expect(find.text('早期工作记录'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    room.dispose();
    app.dispose();
    settings.dispose();
    await backend.close();
  });

  testWidgets('公开回复里的裸链接和 Markdown 链接交给默认浏览器', (tester) async {
    const channel = MethodChannel('agents/window');
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'openUrl');
      calls.add((call.arguments as Map)['url'] as String);
      return true;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: const Scaffold(body: MarkdownText('https://example.com/page。\n\n[帮助](https://example.org/help)')),
      ),
    );
    await tester.tap(find.text('https://example.com/page'));
    await tester.pump();
    await tester.tap(find.text('帮助'));
    await tester.pump();
    expect(calls, ['https://example.com/page', 'https://example.org/help']);
  }, skip: !hasNativeBridge);
}
