import 'dart:async';

import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/chat/composer.dart';
import 'package:agents_client/ui/chat/relay_bar.dart';
import 'package:agents_client/ui/context/debate_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 讨论协议的界面：输入区选项、会议桌讨论面板、状态条在宽 / 窄两种宽度下都不溢出，并把参数带进发送请求。
class _SpyBackend extends MockBackend {
  SendMessageRequest? last;

  @override
  Future<void> sendMessage(SendMessageRequest request) {
    last = request;
    return super.sendMessage(request);
  }
}

Future<T> _settle<T>(WidgetTester tester, Future<T> future) async {
  var done = false;
  late T value;
  unawaited(future.then((v) {
    value = v;
    done = true;
  }));
  for (var i = 0; i < 200 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(done, isTrue);
  return value;
}

Future<void> _pumpMs(WidgetTester tester, int ms) async {
  for (var i = 0; i < ms ~/ 50; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Widget _wrap(AppController app, Widget body) => AppScope(
      controller: app,
      child: MaterialApp(theme: buildTheme(AppColors.dark), home: Scaffold(body: body)),
    );

TaskInfo _debateTask() => TaskInfo.fromJson({
      'id': 'task1',
      'roomId': 'r-retry',
      'goal': '重试要不要先做幂等？',
      'mode': 'discuss',
      'status': 'awaitingUser',
      'participantIds': ['astra', 'carbon', 'sol'],
      'handoffs': 9,
      'handoffLimit': 16,
      'holderId': 'user',
      'criteria': [
        {'text': '给出裁决：结论、共识、保留分歧与需要你决定的点', 'done': false},
      ],
      'protocol': 'debate',
      'debate': {
        'depth': 2,
        'moderator': 'user',
        'blind': true,
        'devilsAdvocate': 'auto',
        'phase': 'done',
        'round': 2,
        'phaseMembers': ['astra', 'carbon', 'sol'],
        'advocate': 'carbon',
        'positions': {
          'astra': {'stance': '先做最小可行方案：只落一条主路径，验证后再扩展，这样改动面最小、回滚也最容易', 'confidence': 0.64, 'messageId': 'm1'},
          'carbon': {'stance': '先补齐异常路径（断网、并发、重复投递）再上线', 'confidence': 0.7, 'messageId': 'm2', 'inferred': true},
          'sol': {'stance': '先定义可测的完成标准，再决定方案', 'confidence': 0.68, 'messageId': 'm3'},
        },
        'history': [
          {'member': 'astra', 'round': 0, 'phase': 'position', 'stance': 'A', 'confidence': 0.72, 'messageId': 'm1'},
          {'member': 'astra', 'round': 1, 'phase': 'rebuttal', 'stance': 'A2', 'confidence': 0.64, 'messageId': 'm4'},
        ],
        'issues': [
          {
            'id': 'iss_1',
            'raisedBy': 'astra',
            'target': 'carbon',
            'claim': '先补齐异常路径再上线',
            'objection': '默认时间预算足够；若按这个顺序推进，最先暴露的问题会被推迟到上线之后',
            'severity': 'blocking',
            'status': 'escalated',
            'round': 1,
            'challengeMessageId': 'c1',
            'answer': {'outcome': 'defend', 'explanation': '异常路径占比 2%，推迟处理的代价可控', 'messageId': 'r1'},
          },
          {
            'id': 'iss_2',
            'raisedBy': 'carbon',
            'target': 'sol',
            'claim': '先定义完成标准',
            'objection': '标准本身也可能定错',
            'severity': 'minor',
            'status': 'resolved',
            'round': 1,
            'challengeMessageId': 'c2',
          },
        ],
        'ready': {'astra': true, 'sol': true},
        'verdict': {
          'recommendation': '采用“主路径优先 + 最关键异常路径同步纳入”的折中方案',
          'rationale': '双方都承认时间预算是前提',
          'consensus': ['先定义可测的完成标准'],
          'dissent': [
            {'member': 'carbon', 'argument': '异常路径占比 2%，推迟处理的代价可控'},
          ],
          'openQuestions': ['第一步纳入哪条异常路径'],
          'confidence': 0.78,
          'needsUser': true,
          'messageId': 'v1',
          'by': 'sol',
        },
        'maxTurns': 16,
        'usedTurns': 9,
      },
    });

void main() {
  testWidgets('输入区：讨论模式显示深度 / 主持 / 盲答 / 反方与预计回合，并把参数带进发送请求', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final app = AppController(AppSettings());
    final backend = _SpyBackend();
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    await _settle(tester, app.connect(backend));
    final room = app.roomController!;
    await _settle(tester, room.load());

    await tester.pumpWidget(_wrap(app, Align(alignment: Alignment.bottomCenter, child: Composer(room: room, compact: false))));
    await _pumpMs(tester, 300);
    await tester.tap(find.text('讨论'));
    await _pumpMs(tester, 400);

    expect(find.text('深度'), findsOneWidget);
    expect(find.text('盲答立论'), findsOneWidget);
    expect(find.text('轮值反方'), findsOneWidget);
    final members = app.roomById(room.roomId)!.memberIds.length;
    expect(find.text('预计 ≤ ${members * 5 + 1} 回合'), findsOneWidget);
    await tester.tap(find.text('快速'));
    await _pumpMs(tester, 300);
    expect(find.text('预计 ≤ ${members * 3 + 1} 回合'), findsOneWidget);
    await tester.tap(find.text('轮值反方'));
    await _pumpMs(tester, 200);

    await tester.enterText(find.byType(TextField).first, '重试要不要先做幂等？');
    await _pumpMs(tester, 150);
    await tester.tap(find.byTooltip('开始讨论'));
    await _pumpMs(tester, 600);
    final sent = backend.last!;
    expect(sent.mode, SendMode.discuss);
    expect(sent.discussion!.toJson(), {
      'protocol': 'debate',
      'depth': 1,
      'moderator': 'auto',
      'blind': true,
      'devilsAdvocate': 'off',
    });

    // 窄屏（手机宽度）也不溢出。
    tester.view.physicalSize = const Size(380, 860);
    await tester.pumpWidget(_wrap(app, Align(alignment: Alignment.bottomCenter, child: Composer(room: room, compact: true))));
    await _pumpMs(tester, 300);
    expect(tester.takeException(), isNull);
    // 让演示后端的模拟回合走完，避免测试结束时还有挂起的定时器。
    await _pumpMs(tester, 60000);
  });

  testWidgets('会议桌讨论面板与状态条：320 宽抽屉和窄状态条不溢出，筛选争点可用', (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final app = AppController(AppSettings());
    final backend = MockBackend();
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    await _settle(tester, app.connect(backend));
    final room = RoomController(roomId: 'r-retry', backend: backend, capabilities: await _settle(tester, backend.capabilities()));
    final task = _debateTask();
    room.task = task;
    final jumps = <String>[];

    await tester.pumpWidget(_wrap(
      app,
      Column(
        children: [
          SizedBox(width: 320, child: SingleChildScrollView(child: DebatePanel(task: task, onJump: jumps.add))),
          SizedBox(width: 360, child: RelayBar(room: room, compact: true)),
          SizedBox(width: 900, child: RelayBar(room: room, compact: false)),
        ],
      ),
    ));
    await _pumpMs(tester, 600);
    expect(tester.takeException(), isNull);
    expect(find.text('裁决 · 需要你决定'), findsOneWidget);
    expect(find.textContaining('讨论结束 · 等你裁决（1 条争点交给你）'), findsNWidgets(2));
    expect(find.text('正文推断'), findsOneWidget);

    await tester.tap(find.text('交给你 1'));
    await _pumpMs(tester, 200);
    expect(find.text('iss_1'), findsOneWidget);
    expect(find.text('iss_2'), findsNothing);
    await tester.tap(find.text('iss_1'));
    await _pumpMs(tester, 200);
    expect(jumps, ['c1']);
  });
}
