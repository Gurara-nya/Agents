import 'dart:async';

import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/chat/member_call_views.dart';
import 'package:agents_client/ui/chat/round_block.dart';
import 'package:agents_client/ui/chat/round_causality.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 对话模式里成员互相点名（交流 / 质疑 / 求助）：宿主能力位 members.calls。
class _SnapshotBackend extends MockBackend {
  _SnapshotBackend(this.snapshot);
  final RoomSnapshot snapshot;

  @override
  Future<RoomSnapshot> loadRoom(String roomId, {bool bounded = false}) async => snapshot;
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

final _t0 = DateTime.utc(2026, 12, 1, 10);
DateTime _at(int s) => _t0.add(Duration(seconds: s));

/// 宿主数据的形状（见 server/tests/test_member_calls.py）：你请 Astra、Sol 各自回答；
/// Astra 在回合里质疑 Sol，Sol 回应后交回 Astra 并唤醒 TA，Astra 的跟进把结论交回给你。
List<Message> _exchange() => [
      Message(
        id: 'root',
        roomId: 'r1',
        authorId: userId,
        roundId: 'root',
        createdAt: _at(0),
        to: const ['astra', 'sol'],
        body: '缓存怎么做？Astra 去反驳 Sol。',
        meta: const {'mode': 'fanout'},
      ),
      Message(
        id: 'astra_1',
        roomId: 'r1',
        authorId: 'astra',
        roundId: 'root',
        replyToId: 'root',
        createdAt: _at(1),
        to: const [userId],
        body: 'Astra：建议加分布式锁。',
        processRef: const ProcessRef(turnKey: 'astra_1'),
      ),
      Message(
        id: 'sol_1',
        roomId: 'r1',
        authorId: 'sol',
        roundId: 'root',
        replyToId: 'root',
        createdAt: _at(2),
        to: const [userId],
        body: 'Sol：用本地缓存。',
        processRef: const ProcessRef(turnKey: 'sol_1'),
      ),
      Message(
        id: 'post_call',
        roomId: 'r1',
        authorId: 'astra',
        roundId: 'root',
        replyToId: 'root',
        createdAt: _at(3),
        to: const ['sol'],
        body: '多实例下本地缓存会失效，你怎么保证一致性？',
        deliveryRecords: const {'sol': DeliveryRecord(state: 'done', replyId: 'sol_2')},
        meta: const {
          'producerTurnKey': 'astra_1',
          'call': {
            'intent': 'challenge',
            'expectReply': true,
            'targets': ['sol'],
            'origin': 'user',
          },
        },
      ),
      Message(
        id: 'sol_2',
        roomId: 'r1',
        authorId: 'sol',
        roundId: 'root',
        replyToId: 'post_call',
        createdAt: _at(4),
        to: const ['astra'],
        body: 'Sol：加版本号校验即可，不必上锁。',
        processRef: const ProcessRef(turnKey: 'sol_2'),
        meta: const {
          'callReply': {'callId': 'post_call', 'caller': 'astra', 'intent': 'challenge', 'wakes': true, 'origin': 'user'},
        },
      ),
      Message(
        id: 'astra_2',
        roomId: 'r1',
        authorId: 'astra',
        roundId: 'root',
        replyToId: 'sol_2',
        createdAt: _at(5),
        to: const [userId],
        body: 'Astra：接受，改成版本号校验。',
        processRef: const ProcessRef(turnKey: 'astra_2'),
        meta: const {
          'callFollowUp': {'callId': 'post_call', 'replyId': 'sol_2', 'with': 'sol', 'intent': 'challenge'},
        },
      ),
    ];

void main() {
  test('点名、回应与跟进的 meta 解析和文案', () {
    final m = _exchange();
    final call = m[3].call!;
    expect((call.intent, call.expectReply, call.origin), (CallIntent.challenge, true, userId));
    expect(call.targets, ['sol']);
    final back = m[4].callReply!;
    expect((back.callId, back.caller, back.intent, back.wakes), ('post_call', 'astra', CallIntent.challenge, true));
    final follow = m[5].callFollowUp!;
    expect((follow.replyId, follow.withMember, follow.intent), ('sol_2', 'sol', CallIntent.challenge));
    expect(m[1].inCallExchange, isFalse);
    expect([for (final i in CallIntent.values) i.phrase('Sol')], ['和 Sol 交流', '质疑 Sol', '向 Sol 求助']);
    expect(CallIntent.ask.answerPhrase('Astra'), '答复 Astra 的求助');
    expect(CallIntent.challenge.followUpPhrase('Sol'), '收到 Sol 的回应');
    expect(CallIntent.challenge.progress('Sol'), '质疑 Sol 中');
    expect(CallIntentInfo.parse('ask'), CallIntent.ask);
    expect(CallIntentInfo.parse('shout'), isNull);
    // 缺少 intent / caller / with 的 meta 不算往来。
    expect(MemberCall.of(const {'call': {}}), isNull);
    expect(CallReply.of(const {'callReply': {'intent': 'ask'}}), isNull);
    expect(CallFollowUp.of(const {'callFollowUp': {'intent': 'ask'}}), isNull);
  });

  test('点名消息并在发起者的卡片里，但不并进正文、收件人和回合小结；流程图标出质疑与回应', () async {
    final room = Room(id: 'r1', projectId: 'p1', name: '测试桌', memberIds: const ['astra', 'sol', 'carbon']);
    final backend = _SnapshotBackend(RoomSnapshot(room: room, messages: _exchange()));
    final ctrl = RoomController(roomId: 'r1', backend: backend, capabilities: await backend.capabilities());
    addTearDown(() {
      ctrl.dispose();
      backend.close();
    });
    await ctrl.load();

    expect(ctrl.rounds.single.items.map((n) => n.value.id), ['astra_1', 'sol_1', 'sol_2', 'astra_2']);
    final astra = ctrl.byId('astra_1')!.value;
    expect(ctrl.effectiveMessageId('post_call'), 'astra_1');
    expect([for (final p in ctrl.callPostsOf('astra_1')) p.value.id], ['post_call']);
    expect(ctrl.effectiveBodyOf(astra), 'Astra：建议加分布式锁。');
    expect(ctrl.effectiveRecipientsOf(astra), [userId]);
    expect(ctrl.turnReportOf(astra), isNull);

    final upstream = RoundUpstream.resolve(
      replies: [for (final n in ctrl.rounds.single.items) n.value],
      events: const [],
      rootId: 'root',
      canonical: ctrl.effectiveMessageId,
      lookup: (id) => ctrl.byId(id)?.value,
    );
    expect(upstream.links['astra_1']!.single.kind, UpstreamKind.root);
    final asked = upstream.links['sol_2']!.single;
    expect((asked.parent, asked.kind, asked.note), ('astra_1', UpstreamKind.call, '质疑'));
    final back = upstream.links['astra_2']!.single;
    expect((back.parent, back.kind, back.note), ('sol_2', UpstreamKind.callback, '回应'));

    // 回应还在写、宿主还没写进 meta 时，按触发它的点名消息也能认出来。
    final streaming = ctrl.byId('sol_2')!.value;
    final early = RoundUpstream.resolve(
      replies: [
        for (final n in ctrl.rounds.single.items)
          if (n.value.id == 'sol_2')
            Message(
              id: streaming.id,
              roomId: 'r1',
              authorId: 'sol',
              replyToId: 'post_call',
              createdAt: streaming.createdAt,
              state: MessageState.streaming,
              processRef: streaming.processRef,
            )
          else
            n.value,
      ],
      events: const [],
      rootId: 'root',
      canonical: ctrl.effectiveMessageId,
      lookup: (id) => ctrl.byId(id)?.value,
    );
    expect(early.links['sol_2']!.single.kind, UpstreamKind.call);
  });

  testWidgets('各自作答：回答放标签页，成员之间的交流按时间列在下面，卡片标出质疑、回应与跟进', (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final app = AppController(AppSettings());
    final room = Room(id: 'r1', projectId: 'p1', name: '测试桌', memberIds: const ['astra', 'sol', 'carbon']);
    final backend = _SnapshotBackend(RoomSnapshot(room: room, messages: _exchange()));
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    await _settle(tester, app.connect(backend));
    final ctrl = RoomController(roomId: 'r1', backend: backend, capabilities: await _settle(tester, backend.capabilities()));
    addTearDown(ctrl.dispose);
    await _settle(tester, ctrl.load());

    final round = ctrl.rounds.single;
    expect(round.mode, SendMode.fanout);
    await tester.pumpWidget(_wrap(
      app,
      SingleChildScrollView(
        child: RoundBlock(
          room: ctrl,
          round: round,
          collapsed: false,
          compact: false,
          keyFor: (id) => GlobalObjectKey('k:$id'),
        ),
      ),
    ));
    await _pumpMs(tester, 400);

    // 标签页只放直接回答你的两条；交流区按时间放 Sol 的回应和 Astra 的跟进。
    expect(find.text('成员之间的交流 · 2 条'), findsOneWidget);
    // Sol 的回应：一次是它自己的卡片，一次是 Astra 跟进卡片里的引用（读起来是一条线）。
    expect(find.text('Sol：加版本号校验即可，不必上锁。', findRichText: true), findsNWidgets(2));
    expect(find.text('Astra：接受，改成版本号校验。', findRichText: true), findsOneWidget);
    expect(find.text('回应 Astra 的质疑'), findsOneWidget);
    expect(find.text('收到 Sol 的回应'), findsOneWidget);

    // 默认选中的 Astra 标签：答案正文里不混进点名内容，点名单独成块，写明对象与进度。
    expect(find.text('Astra：建议加分布式锁。', findRichText: true), findsOneWidget);
    expect(find.byType(MemberCallBlock), findsOneWidget);
    expect(find.text('质疑 Sol'), findsOneWidget);
    // 点名块里一次，Sol 回应卡片的引用里一次。
    expect(find.text('多实例下本地缓存会失效，你怎么保证一致性？', findRichText: true), findsNWidgets(2));
    expect(find.text('Sol 已回应 · 查看'), findsOneWidget);

    // 切到 Sol 的标签：只看到 Sol 对你的回答，交流区不变。
    final solTab = find.byWidgetPredicate(
      (w) => w.runtimeType.toString() == '_FanoutTab' && (w as dynamic).memberId == 'sol',
    );
    expect(solTab, findsOneWidget);
    await tester.tap(solTab);
    await _pumpMs(tester, 300);
    expect(find.text('Sol：用本地缓存。', findRichText: true), findsOneWidget);
    expect(find.byType(MemberCallBlock), findsNothing);
    expect(find.text('成员之间的交流 · 2 条'), findsOneWidget);

    // 点回应 Sol 的卡片里的引用会跳到 Astra 的点名：切回 Astra 的标签并高亮那张卡片。
    await _settle(tester, ctrl.jumpTo('post_call'));
    await _pumpMs(tester, 300);
    expect(ctrl.highlight.value, 'astra_1');
    expect(find.byType(MemberCallBlock), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('演示模式：各自作答里要成员互相反驳时，模拟点名 → 回应 → 跟进三步', (tester) async {
    final app = AppController(AppSettings());
    final backend = MockBackend();
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    await _settle(tester, app.connect(backend));
    expect(app.capabilities.membersCalls, isTrue);
    final room = app.roomController!;
    await _settle(tester, room.load());
    // 消息里写“Carbon 去反驳 Astra”：Carbon 是发起者（虽然它排在收件人第二位）。
    await _settle(
      tester,
      room.send(body: '重试要不要加缓存？Carbon 去反驳 Astra', mode: SendMode.fanout, recipients: const ['astra', 'carbon']),
    );
    final follow = await _followUp(tester, app, backend, room);
    final items = [for (final n in room.rounds.last.items) n.value];
    final first = items.firstWhere((m) => m.authorId == 'carbon' && m.callFollowUp == null && m.callReply == null);
    final posts = room.callPostsOf(first.id);
    expect(posts, hasLength(1));
    expect(posts.single.value.call!.intent, CallIntent.challenge);
    expect(posts.single.value.call!.targets, ['astra']);
    final answer = items.firstWhere((m) => m.callReply != null);
    expect((answer.authorId, answer.callReply!.caller), ('astra', 'carbon'));
    expect(answer.to, ['carbon']);
    expect((follow.authorId, follow.callFollowUp!.withMember), ('carbon', 'astra'));
    expect(follow.to, [userId]);
    expect(posts.single.value.deliveryRecords['astra']?.replyId, answer.id);
    // 让剩下的模拟回合走完，避免测试结束时还有挂起的定时器。
    await _pumpMs(tester, 30000);
  });

  testWidgets('演示模式：单独提问时写“向 Sol 求助”，被问到的成员会向 Sol 求助；没点名就不演示', (tester) async {
    final app = AppController(AppSettings());
    final backend = MockBackend();
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    await _settle(tester, app.connect(backend));
    final room = app.roomController!;
    await _settle(tester, room.load());
    await _settle(tester, room.send(body: '帮忙看看重试逻辑', mode: SendMode.direct, recipients: const ['astra']));
    await _pumpMs(tester, 20000);
    expect(room.rounds.last.items.any((n) => n.value.inCallExchange), isFalse);

    await _settle(
      tester,
      room.send(body: '重试上限怎么定？拿不准就向 Sol 求助', mode: SendMode.direct, recipients: const ['astra']),
    );
    final follow = await _followUp(tester, app, backend, room);
    expect((follow.authorId, follow.callFollowUp!.intent, follow.callFollowUp!.withMember), ('astra', CallIntent.ask, 'sol'));
    final answer = room.rounds.last.items.map((n) => n.value).firstWhere((m) => m.callReply != null);
    expect((answer.authorId, answer.callReply!.intent), ('sol', CallIntent.ask));
    await _pumpMs(tester, 30000);
  });
}

/// 推进演示直到最后一轮出现发起者的跟进回复（演示里成员会跑命令，需要审批：一律允许）。
Future<Message> _followUp(WidgetTester tester, AppController app, MockBackend backend, RoomController room) async {
  Message? follow;
  for (var i = 0; i < 1200 && follow == null; i++) {
    await tester.pump(const Duration(milliseconds: 100));
    for (final a in app.pendingApprovals.value) {
      if (!a.isPending) continue;
      final allow = a.options.firstWhere((o) => o.kind.name.startsWith('allow'), orElse: () => a.options.first);
      unawaited(backend.resolveApproval(a.id, allow.id));
    }
    follow = room.rounds.lastOrNull?.items.map((n) => n.value).where((m) => m.callFollowUp != null && !m.isStreaming).firstOrNull;
  }
  expect(follow, isNotNull, reason: '演示应走完点名 → 回应 → 跟进');
  return follow!;
}
