import 'dart:async';

import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/process/turn_exchange.dart';
import 'package:agents_client/ui/widgets/markdown_text.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 卡片详情的「往来」页：谁交给他、实际收到的提示词、他的回复交给了谁、他在讨论里做的决定。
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

TaskInfo _task() => TaskInfo.fromJson({
      'id': 'task1',
      'roomId': 'r-retry',
      'goal': '重试要不要先做幂等？',
      'mode': 'discuss',
      'status': 'running',
      'participantIds': ['astra', 'carbon', 'sol'],
      'handoffs': 4,
      'handoffLimit': 64,
      'protocol': 'debate',
      'debate': {
        'moderator': 'sol',
        'phase': 'rebuttal',
        'round': 1,
        'phaseMembers': ['carbon'],
        'issues': [
          {
            'id': 'iss_1',
            'raisedBy': 'astra',
            'target': 'carbon',
            'claim': '先补齐异常路径再上线',
            'objection': '这样最先暴露的问题会被推迟到上线之后，完整的反驳理由写在这里',
            'severity': 'blocking',
            'status': 'open',
            'round': 1,
            'challengeMessageId': 'c1',
          },
        ],
        'ready': {'astra': false},
      },
    });

Message _challenge({MessageState state = MessageState.done, String body = '我质询 Carbon 的上线顺序。'}) => Message(
      id: 'c1',
      roomId: 'r-retry',
      authorId: 'astra',
      replyToId: 'phase1',
      createdAt: DateTime(2026, 11, 30, 12, 41),
      body: body,
      state: state,
      to: const ['carbon', 'sol'],
      meta: const {
        'debate': {
          'taskId': 'task1',
          'phase': 'challenge',
          'round': 1,
          'stance': '主路径优先',
          'confidence': 0.64,
          'ready': false,
          'advocate': true,
          'challenges': [
            {'issueId': 'iss_1', 'target': 'carbon', 'severity': 'blocking', 'objection': '截断的反驳…'},
          ],
        },
      },
    );

void main() {
  test('Markdown 表格：表头 + 分隔行开始，带竖线的行都属于表格；不是表格的竖线照常当正文', () {
    debugResetMarkdownCache();
    const src = '| 质询 | 需要对方回答的问题 |\n|---|:---:|\n| **Neon · `iss_4`** | 能否撤回“最高”的排序？ |\n'
        '| Sol | a \\| b |\n\n之后的正文';
    expect(debugParseMarkdownSummary(src), ['T:质询|需要对方回答的问题/2', 'P:之后的正文']);
    expect(debugParseMarkdownSummary('A | B\n---'), ['P:A | B\n---']);
  });

  test('来源：宿主的阶段安排、你的发言、接力交接都说清楚是谁', () {
    final app = AppController(AppSettings());
    addTearDown(app.dispose);
    final reply = _challenge();
    final host = turnSenderOf(app, reply, authorId: systemId, meta: const {
      'type': 'debate.phase',
      'phase': 'challenge',
      'round': 1,
      'advocate': 'astra',
      'members': ['astra', 'carbon', 'sol'],
    });
    expect((host.label, host.stage, host.memberId), ('圆桌主持（宿主）', '第 1 轮 · 质询', null));
    expect(host.note, contains('反方'));
    final user = turnSenderOf(app, reply, authorId: userId);
    expect((user.label, user.memberId), ('你', userId));
    final relay = turnSenderOf(app, reply, authorId: systemId, meta: const {'type': 'handoff', 'from': 'sol', 'to': 'astra'});
    expect((relay.memberId, relay.stage), ('sol', '接力交接'));
    expect(turnSenderOf(app, reply).label, '未知来源');
    expect(failureReason('TimeoutError'), contains('超时'));
    expect(failureReason('⚠ There was a network issue connecting to the server'), contains('网络'));
  });

  testWidgets('决定：立场、置信度、是否可以收敛，以及质询了谁（争点台账里的完整理由与后来的结果）', (tester) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final backend = MockBackend();
    final app = AppController(AppSettings());
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    await _settle(tester, app.connect(backend));
    final caps = await _settle(tester, backend.capabilities());
    final room = RoomController(roomId: 'r-retry', backend: backend, capabilities: caps);
    addTearDown(room.dispose);
    room.task = _task();

    await tester.pumpWidget(AppScope(
      controller: app,
      child: MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: Scaffold(body: TurnExchange(room: room, message: _challenge())),
      ),
    ));
    await _pumpMs(tester, 600);

    expect(find.text('收到'), findsOneWidget);
    expect(find.textContaining('的回复'), findsOneWidget);
    expect(find.textContaining('的决定'), findsOneWidget);
    expect(find.textContaining('他'), findsNothing); // 用成员名字，不用“他”
    expect(find.textContaining('交给了'), findsOneWidget);
    expect(find.textContaining('system'), findsNothing);
    expect(find.textContaining('置信度 0.64 · 还不能收敛'), findsOneWidget);
    expect(find.textContaining('· 阻塞 · iss_1'), findsOneWidget);
    // 卡片 meta 里的反驳被截断过，这里用争点台账里的完整理由，并写出后来的结果。
    expect(find.textContaining('完整的反驳理由写在这里'), findsOneWidget);
    expect(find.textContaining('后来：未决'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 没完成的回合：说清楚原因，不把 “TimeoutError” 当成发言。
    await tester.pumpWidget(AppScope(
      controller: app,
      child: MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: Scaffold(
          body: TurnExchange(room: room, message: _challenge(state: MessageState.uncertain, body: 'TimeoutError')),
        ),
      ),
    ));
    await _pumpMs(tester, 400);
    expect(find.textContaining('这一轮没有完成：等待模型返回超时'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await _pumpMs(tester, 1000);
  });
}
