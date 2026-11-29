import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/chat/flow_view.dart';
import 'package:agents_client/ui/chat/round_causality.dart';
import 'package:agents_client/ui/widgets/flow_graph.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 回合流程的连线要反映“由谁引出”，而不是全部挂在你的发言下面。
///
/// 夹具按宿主真实数据的形状构造：指挥运行里每个成员回合由一条系统派单事件触发（replyToId 指向事件），
/// 计划是 设计 → 求解 ∥ 枚举 → 核对 → 评审，循环两轮迭代；第 2 轮里 Astra 还给 Carbon 发了一条消息并得到回复。
void main() {
  final t0 = DateTime.utc(2026, 11, 29, 2, 37);
  DateTime at(int sec) => t0.add(Duration(seconds: sec));

  Message user() => Message(id: 'u0', roomId: 'r', authorId: userId, createdAt: at(0), body: '测一下指挥台', meta: const {'mode': 'orchestrate'});

  Message dispatch(String id, String to, int sec, String task) => Message(
        id: id,
        roomId: 'r',
        authorId: systemId,
        kind: MessageKind.event,
        createdAt: at(sec),
        to: [to],
        body: '派单：$task',
        meta: {'type': 'orchestrator_dispatch', 'runId': 'run1', 'taskId': task},
      );

  Message reply(String id, String author, String? replyTo, int start, int end) => Message(
        id: id,
        roomId: 'r',
        authorId: author,
        replyToId: replyTo,
        createdAt: at(start),
        to: const [systemId],
        body: '$author 的汇报',
        processRef: ProcessRef(turnKey: id, summary: ProcessSummary(startedAt: at(start), finishedAt: at(end))),
      );

  // 时间轴（秒）：第 1 轮 设计 0–98，求解 119–217 ∥ 枚举 120–308，核对 323–570，评审 587–720；
  // 第 2 轮 设计 764–890，求解 906–1079 ∥ 枚举 906–1009，Astra 发消息 1080 → Carbon 回复 1085–1100，核对 1187–1411，评审 1426–1521。
  final events = [
    Message(id: 'plan', roomId: 'r', authorId: systemId, kind: MessageKind.event, createdAt: at(1), body: '安排：设计 → 求解/枚举 → 核对 → 评审', meta: const {'type': 'orchestrator.plan', 'runId': 'run1'}),
    dispatch('d1', 'sol', 2, 'design'),
    dispatch('d2', 'astra', 118, 'solve'),
    dispatch('d3', 'carbon', 118, 'enumerate'),
    dispatch('d4', 'carbon', 322, 'verify'),
    Message(id: 'note1', roomId: 'r', authorId: systemId, kind: MessageKind.event, createdAt: at(575), body: '核对 14 项 13 项通过', meta: const {'runId': 'run1'}),
    dispatch('d5', 'sol', 586, 'review'),
    dispatch('d6', 'sol', 763, 'design'),
    dispatch('d7', 'astra', 905, 'solve'),
    dispatch('d8', 'carbon', 905, 'enumerate'),
    dispatch('d9', 'carbon', 1186, 'verify'),
    dispatch('d10', 'sol', 1425, 'review'),
  ];
  final replies = [
    reply('design1', 'sol', 'd1', 3, 98),
    reply('solve1', 'astra', 'd2', 119, 217),
    reply('enum1', 'carbon', 'd3', 120, 308),
    reply('verify1', 'carbon', 'd4', 323, 570),
    reply('review1', 'sol', 'd5', 587, 720),
    reply('design2', 'sol', 'd6', 764, 890),
    reply('solve2', 'astra', 'd7', 906, 1079),
    reply('enum2', 'carbon', 'd8', 906, 1009),
    Message(id: 'astraPost', roomId: 'r', authorId: 'astra', createdAt: at(1080), to: const ['carbon'], body: '新版安排卡', meta: const {'runId': 'run1'}),
    reply('postReply', 'carbon', 'astraPost', 1085, 1100),
    reply('verify2', 'carbon', 'd9', 1187, 1411),
    reply('review2', 'sol', 'd10', 1426, 1521),
  ];

  OrchestratorRun run() {
    Map<String, Object?> task(String id, String title, String owner, List<String> deps) =>
        {'id': id, 'title': title, 'owner': owner, 'dependsOn': deps, 'inCycle': true};
    Map<String, Object?> tr(String task, int iter, String owner, String turnKey) =>
        {'taskId': task, 'iteration': iter, 'attempt': 1, 'ownerId': owner, 'state': 'done', 'turnKey': turnKey};
    return OrchestratorRun.fromJson({
      'id': 'run1',
      'roomId': 'r',
      'title': '测一下指挥台',
      'state': 'done',
      'iteration': 2,
      'maxIterations': 3,
      'createdAt': at(0).toIso8601String(),
      'updatedAt': at(1521).toIso8601String(),
      'plan': {
        'version': 1,
        'tasks': [
          task('design', '设计考卷', 'sol', []),
          task('solve', '求解安排', 'astra', ['design']),
          task('enumerate', '枚举对照', 'carbon', ['design']),
          task('verify', '核对结果', 'carbon', ['solve', 'enumerate']),
          task('review', '评审验收', 'sol', ['verify']),
        ],
      },
      'tasks': [
        tr('design', 1, 'sol', 'design1'),
        tr('solve', 1, 'astra', 'solve1'),
        tr('enumerate', 1, 'carbon', 'enum1'),
        tr('verify', 1, 'carbon', 'verify1'),
        tr('review', 1, 'sol', 'review1'),
        tr('design', 2, 'sol', 'design2'),
        tr('solve', 2, 'astra', 'solve2'),
        tr('enumerate', 2, 'carbon', 'enum2'),
        tr('verify', 2, 'carbon', 'verify2'),
        tr('review', 2, 'sol', 'review2'),
      ],
    });
  }

  List<String> parents(RoundUpstream u, String id) => [for (final l in u.links[id]!) l.parent];

  test('指挥运行：按计划依赖逐轮串起来，汇合任务接两条上游，下一轮迭代接上一轮的评审', () {
    final u = RoundUpstream.resolve(replies: replies, events: events, rootId: 'u0', run: run());
    expect(parents(u, 'design1'), [RoundUpstream.root]);
    expect(parents(u, 'solve1'), ['design1']);
    expect(parents(u, 'enum1'), ['design1']);
    expect(parents(u, 'verify1'), unorderedEquals(['solve1', 'enum1']));
    expect(parents(u, 'review1'), ['verify1']);
    expect(parents(u, 'design2'), ['review1']);
    expect(u.links['design2']!.single.kind, UpstreamKind.iteration);
    expect(u.links['design2']!.single.iteration, 2);
    expect(parents(u, 'solve2'), ['design2']);
    expect(parents(u, 'enum2'), ['design2']);
    expect(parents(u, 'astraPost'), ['solve2']);
    expect(u.links['astraPost']!.single.kind, UpstreamKind.post);
    expect(parents(u, 'postReply'), ['astraPost']);
    expect(u.links['postReply']!.single.kind, UpstreamKind.reply);
    expect(parents(u, 'verify2'), unorderedEquals(['solve2', 'enum2']));
    expect(parents(u, 'review2'), ['verify2']);
    // 只有第一个任务直接接在你的发言下面。
    expect(u.links.values.where((ls) => ls.any((l) => l.parent == RoundUpstream.root)), hasLength(1));
    expect(u.tasks['verify2']!.title, '核对结果');
    expect(u.tasks['verify2']!.iteration, 2);
  });

  test('没有运行详情时按时间推断：派单前最后完成的那条回复', () {
    final u = RoundUpstream.resolve(replies: replies, events: events, rootId: 'u0');
    expect(parents(u, 'design1'), [RoundUpstream.root]);
    expect(parents(u, 'solve1'), ['design1']);
    expect(parents(u, 'enum1'), ['design1']);
    expect(parents(u, 'verify1'), ['enum1'], reason: '核对派单前最后完成的是枚举（308s），晚于求解（217s）');
    expect(parents(u, 'review1'), ['verify1']);
    expect(parents(u, 'design2'), ['review1']);
    expect(parents(u, 'solve2'), ['design2']);
    expect(parents(u, 'astraPost'), ['solve2']);
    expect(parents(u, 'postReply'), ['astraPost']);
    expect(parents(u, 'review2'), ['verify2']);
    expect(u.links.values.where((ls) => ls.any((l) => l.parent == RoundUpstream.root)), hasLength(1));
  });

  test('接力 / 讨论：仍按 replyToId 串成一条链', () {
    final chain = [
      reply('a1', 'astra', 'u0', 10, 20),
      reply('c1', 'carbon', 'a1', 21, 30),
      reply('s1', 'sol', 'c1', 31, 40),
    ];
    final u = RoundUpstream.resolve(replies: chain, events: const [], rootId: 'u0');
    expect(parents(u, 'a1'), [RoundUpstream.root]);
    expect(parents(u, 'c1'), ['a1']);
    expect(parents(u, 's1'), ['c1']);
  });

  testWidgets('回合流程画布：指挥轮次只有一条连线从你的发言出发，迭代入口标注「第 2 轮迭代」', (tester) async {
    tester.view.physicalSize = const Size(1400, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final backend = MockBackend();
    final app = AppController(AppSettings());
    await tester.runAsync(() => app.connect(backend));
    final caps = await tester.runAsync(() => backend.capabilities());
    final room = RoomController(roomId: 'r', backend: backend, capabilities: caps!);
    room.runDetails['run1'] = run();

    final root = ValueNotifier(user());
    final round = TimelineRound(id: 'u0', root: root, start: at(0))
      ..items.addAll([
        for (final m in [...events, ...replies]..sort((a, b) => a.createdAt.compareTo(b.createdAt))) ValueNotifier(m),
      ]);

    await tester.pumpWidget(AppScope(
      controller: app,
      child: MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: Scaffold(
          body: SingleChildScrollView(
            child: FlowRound(room: room, round: round, collapsed: false, compact: false, keyFor: (_) => GlobalKey()),
          ),
        ),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 400));

    final graph = tester.widget<FlowGraph>(find.byType(FlowGraph));
    final fromRoot = graph.edges.where((e) => e.from == 'root').map((e) => e.to).toList();
    expect(fromRoot, ['design1']);
    bool has(String from, String to) => graph.edges.any((e) => e.from == from && e.to == to);
    expect(has('design1', 'solve1') && has('design1', 'enum1'), isTrue);
    expect(has('solve1', 'verify1') && has('enum1', 'verify1'), isTrue);
    expect(graph.edges.singleWhere((e) => e.to == 'design2').label, '第 2 轮迭代');
    expect(has('solve2', 'astraPost') && has('astraPost', 'postReply'), isTrue);
    // 卡片标出对应任务。
    expect(find.text('核对结果 · 第 2 轮'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    room.dispose();
    await tester.runAsync(() => app.disconnect());
  });
}
