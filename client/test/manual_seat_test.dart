import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/chat/manual_seat_panel.dart';

const _package = '# 圆桌 · 交给「Scout」\n\n## 本次交给你的内容\n\n请评估方案。\n\n## 回复要求\n\n写完后附交付块。\n';

/// 演示后端没有人工席位的回合；这里只替换取上下文与提交回复两个接口，并按正文模拟宿主的解析结果。
class _ManualBackend extends MockBackend {
  final calls = <Map<String, Object?>>[];

  @override
  Future<TurnContext> turnContext(String roomId, String turnKey) async =>
      TurnContext(turnKey: turnKey, memberId: 'scout', text: _package, charCount: _package.length);

  @override
  Future<ManualReply> submitManualReply(
    String roomId,
    String memberId, {
    required String turnKey,
    required String body,
    bool dryRun = false,
    bool deliver = true,
    List<String>? handoffTo,
    String? handoffNote,
    CallIntent? handoffIntent,
    Json? report,
  }) async {
    calls.add({
      'memberId': memberId,
      'turnKey': turnKey,
      'body': body,
      'dryRun': dryRun,
      'deliver': deliver,
      'handoffTo': handoffTo,
      'handoffIntent': handoffIntent?.name,
      'report': report,
    });
    if (body.contains('```report')) {
      return ManualReply.fromJson({
        'turnKey': turnKey,
        'body': body.split('```report').first.trim(),
        'handoff': {'to': <String>[], 'note': '', 'unknown': <String>[], 'deliver': false},
        'task': {'runId': 'run1', 'runTitle': '重试', 'taskId': 'task0', 'title': '读代码', 'kind': 'review'},
        'report': {
          'status': report?['status'] ?? 'done',
          'summary': '读完了',
          'risks': ['时间紧'],
          'source': report == null ? 'block' : 'override',
        },
        'problems': ['审阅任务最好写明 approved: yes 或 no'],
        'accepted': !dryRun,
      });
    }
    if (body.contains('```position')) {
      return ManualReply.fromJson({
        'turnKey': turnKey,
        'body': '**立场**：选 SQLite',
        'handoff': {'to': <String>[], 'note': '', 'unknown': <String>[], 'deliver': false},
        'debate': {
          'phase': 'position',
          'position': {'stance': '选 SQLite', 'confidence': 0.8, 'ok': true},
          'challenges': [
            {'target': 'Sol', 'objection': '没有证据', 'severity': 'major', 'ok': false, 'problem': '只有质询阶段可以提出质询'},
          ],
          'answers': <Object>[],
        },
        'problems': ['只有质询阶段可以提出质询'],
        'applied': dryRun ? <String>[] : ['立场已记录'],
        'accepted': !dryRun,
      });
    }
    final to = handoffTo ?? (body.contains('to: Sol') ? ['sol'] : <String>[]);
    return ManualReply.fromJson({
      'turnKey': turnKey,
      'body': body.split('```handoff').first.trim(),
      'handoff': {
        'to': to,
        'note': to.isEmpty ? '' : '请复核边界',
        'unknown': body.contains('Nobody') ? ['Nobody'] : <String>[],
        'source': handoffTo != null ? 'override' : (to.isEmpty ? null : 'block'),
        'intent': handoffIntent?.name ?? (body.contains('intent: 质疑') ? 'challenge' : 'talk'),
        'deliver': to.isNotEmpty && deliver,
        'reason': null,
      },
      'suggested': body.contains('@Carbon') ? ['carbon'] : <String>[],
      'accepted': !dryRun,
    });
  }
}

Future<void> _pumpFuture<T>(WidgetTester tester, Future<T> future) async {
  var done = false;
  Object? err;
  future.then((_) => done = true, onError: (Object e) {
    err = e;
    done = true;
  });
  for (var i = 0; i < 80 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  if (err != null) throw err!;
  expect(done, isTrue);
}

Future<void> _settle(WidgetTester tester, [int frames = 12]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

/// 连接演示后端、挂上转交面板，返回 (后端, 剪贴板读取器)。
Future<(_ManualBackend, String? Function())> _mount(WidgetTester tester, {Size size = const Size(1200, 1800)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  String? clipboard;
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') clipboard = (call.arguments as Map)['text'] as String?;
    if (call.method == 'Clipboard.getData') return {'text': clipboard};
    return null;
  });
  addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

  final backend = _ManualBackend();
  final app = AppController(AppSettings());
  addTearDown(() async {
    await app.disconnect();
    app.dispose();
  });
  await _pumpFuture(tester, app.connect(backend));
  final RoomController room = app.roomController!;
  final message = Message(
    id: 'm-manual-1',
    roomId: room.roomId,
    authorId: 'astra',
    createdAt: DateTime.now(),
    state: MessageState.streaming,
  );
  await tester.pumpWidget(
    AppScope(
      controller: app,
      child: MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: Scaffold(body: SingleChildScrollView(child: ManualSeatPanel(room: room, message: message))),
      ),
    ),
  );
  await _settle(tester);
  return (backend, () => clipboard);
}

void main() {
  test('ManualReply 解析宿主的预览结果', () {
    final r = ManualReply.fromJson({
      'turnKey': 'm-1',
      'body': '结论',
      'handoff': {'to': ['sol'], 'note': '请复核', 'unknown': ['Nobody'], 'source': 'block', 'deliver': true, 'reason': null},
      'suggested': ['carbon'],
      'task': {'runId': 'r1', 'taskId': 't1', 'title': '读代码', 'kind': 'test'},
      'report': {'status': 'blocked', 'summary': '缺环境', 'failures': 1, 'total': 3, 'source': 'block'},
      'debate': {
        'phase': 'challenge',
        'challenges': [
          {'target': 'Sol', 'objection': '证据不足', 'severity': 'blocking', 'ok': true},
          {'issueId': 'iss_2', 'objection': '仍未回答', 'ok': false, 'problem': '争点 iss_2 不需要继续追问'},
        ],
        'answers': <Object>[],
        'verdict': {'recommendation': '用 SQLite', 'needsUser': true, 'ok': false, 'problem': '只有主持人可以裁决'},
      },
      'problems': ['争点 iss_2 不需要继续追问'],
      'accepted': false,
    });
    expect((r.note, r.source, r.deliver), ('请复核', 'block', true));
    expect(r.to, ['sol']);
    expect(r.unknown, ['Nobody']);
    expect(r.suggested, ['carbon']);
    expect((r.task!.taskId, r.task!.kind), ('t1', 'test'));
    expect((r.report!.status, r.report!.failures, r.report!.total), (ManualReportStatus.blocked, 1, 3));
    expect(r.debate!.phaseLabel, '质询');
    expect([for (final i in r.debate!.items) (i.kind, i.ok)], [('challenge', true), ('challenge', false), ('verdict', false)]);
    expect(r.debate!.items.first.text, '质询 → Sol（阻塞）：证据不足');
    expect(r.debate!.items[1].text, '继续追问 iss_2（重要）：仍未回答');
    expect(r.problems, ['争点 iss_2 不需要继续追问']);

    final empty = ManualReply.fromJson({'turnKey': 'm-2', 'body': '只是回复'});
    expect(empty.to, isEmpty);
    expect((empty.source, empty.deliver, empty.task, empty.report, empty.debate), (null, false, null, null, null));
  });

  testWidgets('普通回合：复制完整 Markdown、粘贴回复、点头像改交付对象并提交', (tester) async {
    final (backend, clipboard) = await _mount(tester);

    expect(find.textContaining('${_package.length} 字'), findsOneWidget);
    await tester.tap(find.text('复制完整 Markdown'));
    await _settle(tester, 4);
    expect(clipboard(), _package);
    expect(find.text('已复制，可再次复制'), findsOneWidget);

    await tester.tap(find.text('预览'));
    await _settle(tester, 4);
    expect(find.textContaining('请评估方案。'), findsOneWidget);

    // 剪贴板里还是整理好的输入时不会误贴。
    await tester.tap(find.text('从剪贴板粘贴'));
    await _settle(tester, 4);
    expect(find.textContaining('请先复制外部助手的回复'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '方案可行，@Carbon 可以看看。\n\n```handoff\nto: Sol, Nobody\nnote: 请复核边界\n```');
    await _settle(tester, 12);
    expect(backend.calls.every((c) => c['dryRun'] == true), isTrue);
    expect(find.textContaining('发布后交给'), findsOneWidget);
    expect(find.textContaining('不在本桌、已忽略：Nobody'), findsOneWidget);
    expect(find.text('提交并交付'), findsOneWidget);

    // 点 Carbon 的头像：下一次预览带上覆盖后的交付对象。
    await tester.tap(find.byTooltip('交给 Carbon').first);
    await _settle(tester, 6);
    expect(backend.calls.last['handoffTo'], ['sol', 'carbon']);

    // 关掉交付开关后按钮变成只提交。
    await tester.tap(find.byType(Switch));
    await _settle(tester, 4);
    expect(find.text('提交回复'), findsOneWidget);
    await tester.tap(find.byType(Switch));
    await _settle(tester, 4);

    await tester.tap(find.text('提交并交付'));
    await _settle(tester, 6);
    final submit = backend.calls.lastWhere((c) => c['dryRun'] == false);
    expect((submit['deliver'], submit['memberId'], submit['turnKey']), (true, 'astra', 'm-manual-1'));
    expect(submit['handoffTo'], ['sol', 'carbon']);
  });

  testWidgets('指挥者任务：选择任务结果并提交给指挥者', (tester) async {
    final (backend, _) = await _mount(tester);
    await tester.enterText(find.byType(TextField), '读完了。\n\n```report\nstatus: done\nsummary: 读完了\n```');
    await _settle(tester, 12);
    expect(find.text('指挥者任务：读代码'), findsOneWidget);
    expect(find.textContaining('结论：读完了'), findsOneWidget);
    expect(find.textContaining('审阅任务最好写明'), findsOneWidget);
    expect(find.text('提交给指挥者'), findsOneWidget);

    await tester.tap(find.text('受阻'));
    await _settle(tester, 6);
    expect(backend.calls.last['report'], {'status': 'blocked'});

    // Ctrl+Enter 直接提交。
    await tester.tap(find.byType(TextField));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await _settle(tester, 6);
    final submit = backend.calls.lastWhere((c) => c['dryRun'] == false);
    expect(submit['report'], {'status': 'blocked'});
  });

  testWidgets('手机宽度下任务结果与交付头像不溢出', (tester) async {
    await _mount(tester, size: const Size(375, 1400));
    await tester.enterText(find.byType(TextField), '读完了。\n\n```report\nstatus: done\n```');
    await _settle(tester, 12);
    expect(find.text('提交给指挥者'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '方案可行。\n```handoff\nto: Sol\n```');
    await _settle(tester, 12);
    expect(find.byTooltip('交给 Carbon'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('讨论回合：逐条显示将记录的立场与不能记录的块', (tester) async {
    final (backend, _) = await _mount(tester);
    await tester.enterText(find.byType(TextField), '```position\nstance: 选 SQLite\n```\n```challenge\ntarget: Sol\n```');
    await _settle(tester, 12);
    expect(find.text('圆桌讨论 · 立论'), findsOneWidget);
    expect(find.text('将记录到讨论台账（立论阶段）：'), findsOneWidget);
    expect(find.text('立场（置信度 0.80）：选 SQLite'), findsOneWidget);
    expect(find.text('质询 → Sol（重要）：没有证据'), findsOneWidget);
    expect(find.text('只有质询阶段可以提出质询'), findsOneWidget);
    await tester.tap(find.text('提交发言'));
    await _settle(tester, 6);
    expect(backend.calls.where((c) => c['dryRun'] == false), hasLength(1));
    expect(find.textContaining('已提交。没有记录：只有质询阶段可以提出质询'), findsOneWidget);
  });
}
