import 'dart:async';

import 'package:agents_client/data/events.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/ui/chat/round_causality.dart';
import 'package:flutter_test/flutter_test.dart';

/// 圆桌讨论协议（立论 → 质询 → 答辩 → 裁决）：数据模型、发送参数、回合流程的交叉连线与演示后端。
void main() {
  final t0 = DateTime.utc(2026, 11, 29, 9);
  DateTime at(int sec) => t0.add(Duration(seconds: sec));

  Json task(Json debate) => {
        'id': 'task1',
        'roomId': 'r',
        'goal': '选 SQLite 还是 Postgres？',
        'mode': 'discuss',
        'status': 'running',
        'participantIds': ['sol', 'carbon'],
        'handoffs': 5,
        'handoffLimit': 7,
        'holderId': null,
        'protocol': 'debate',
        'debate': debate,
      };

  final hostDebate = <String, Object?>{
    'depth': 1,
    'moderator': 'astra',
    'blind': true,
    'devilsAdvocate': 'auto',
    'phase': 'rebuttal',
    'round': 1,
    'phaseMembers': ['sol', 'carbon'],
    'advocate': null,
    'positions': {
      'sol': {'stance': '用 SQLite', 'confidence': 0.7, 'messageId': 'p-sol', 'round': 0, 'phase': 'position'},
      'carbon': {'stance': '改为支持 SQLite', 'confidence': 0.8, 'messageId': 'r-carbon', 'round': 1, 'phase': 'rebuttal'},
    },
    'history': [
      {'member': 'carbon', 'round': 0, 'phase': 'position', 'stance': '用 Postgres', 'confidence': 0.6, 'messageId': 'p-carbon'},
      {'member': 'carbon', 'round': 1, 'phase': 'rebuttal', 'stance': '改为支持 SQLite', 'confidence': 0.8, 'messageId': 'r-carbon'},
    ],
    'issues': [
      {
        'id': 'iss_1',
        'raisedBy': 'sol',
        'target': 'carbon',
        'claim': '需要并发写入',
        'objection': '单用户桌面应用没有并发写入',
        'severity': 'blocking',
        'status': 'resolved',
        'round': 1,
        'challengeMessageId': 'c-sol',
        'messageIds': ['c-sol', 'r-carbon'],
        'answer': {'outcome': 'concede', 'explanation': '确实是单用户', 'messageId': 'r-carbon', 'round': 1},
      },
      {
        'id': 'iss_2',
        'raisedBy': 'carbon',
        'target': 'sol',
        'claim': '零运维',
        'objection': '备份仍需要运维',
        'severity': 'minor',
        'status': 'defended',
        'round': 1,
        'challengeMessageId': 'c-carbon',
        'messageIds': ['c-carbon'],
        'answer': null,
      },
    ],
    'ready': {'carbon': true},
    'verdict': null,
    'maxTurns': 7,
    'usedTurns': 5,
  };

  test('任务里的讨论状态：阶段、立场、争点台账与计数', () {
    final t = TaskInfo.fromJson(task(hostDebate));
    expect(t.isDebate, isTrue);
    expect(t.mode, 'discuss');
    final d = t.debate!;
    expect(d.stageLabel, '第 1 轮 · 答辩');
    expect(d.positions['carbon']!.confidence, 0.8);
    expect(d.issues.map((i) => i.status), [IssueStatus.resolved, IssueStatus.defended]);
    expect(d.issues.first.answer!.outcome, IssueOutcome.concede);
    expect(d.unresolved.map((i) => i.id), ['iss_2']);
    expect(d.blockingOpen, 0);
    expect(d.resolvedCount, 1);
    expect(d.ready, {'carbon': true});
    expect((d.usedTurns, d.maxTurns), (5, 7));
    // 旧宿主 / 接力式讨论没有 protocol。
    expect(TaskInfo.fromJson({...task(hostDebate), 'protocol': null}).isDebate, isFalse);
  });

  test('发送参数：讨论协议并行唤醒全体，预计回合数与宿主一致', () {
    const opts = DebateOptions(depth: DebateDepth.standard, moderator: 'user', blind: false, devilsAdvocate: false);
    final req = SendMessageRequest(
      clientMessageId: 'c1',
      roomId: 'r',
      body: '选型',
      mode: SendMode.discuss,
      recipients: const ['sol', 'carbon', 'astra'],
      handoffLimit: 4,
      discussion: opts,
    );
    expect(req.toJson()['discussion'], {
      'protocol': 'debate',
      'depth': 2,
      'moderator': 'user',
      'blind': false,
      'devilsAdvocate': 'off',
    });
    expect(req.firstWake, ['sol', 'carbon', 'astra']);
    expect(const DebateOptions().budget(3), 16);
    expect(const DebateOptions(depth: DebateDepth.deep).budget(3), 28);
    expect(opts.budget(3), 15);
    // 接力式讨论仍只唤醒第一位，也不带 discussion。
    final legacy = SendMessageRequest(
      clientMessageId: 'c2',
      roomId: 'r',
      body: '选型',
      mode: SendMode.discuss,
      recipients: const ['sol', 'carbon'],
    );
    expect(legacy.firstWake, ['sol']);
    expect(legacy.toJson().containsKey('discussion'), isFalse);
  });

  test('宿主回合结束后写入的 meta.debate 通过 message.updated 补丁到达', () {
    final event = BackendEvent.fromJson({
      'type': 'message.updated',
      'data': {
        'roomId': 'r',
        'messageId': 'c-sol',
        'revision': 4,
        'patch': {
          'meta': {
            'debate': {
              'taskId': 'task1',
              'phase': 'challenge',
              'round': 1,
              'advocate': true,
              'challenges': [
                {'issueId': 'iss_1', 'target': 'carbon', 'severity': 'blocking', 'objection': '没有并发写入'},
              ],
            },
          },
        },
      },
    });
    final patch = event! as MessagePatched;
    final m = Message(id: 'c-sol', roomId: 'r', authorId: 'sol', createdAt: t0).copyWith(meta: patch.meta);
    final stamp = DebateStamp.of(m.meta)!;
    expect(stamp.phase, DebatePhase.challenge);
    expect(stamp.advocate, isTrue);
    expect(stamp.challenges.single.target, 'carbon');
    expect(stamp.challenges.single.severity, IssueSeverity.blocking);
  });

  group('回合流程：讨论按阶段与争点连线', () {
    Message reply(String id, String author, String replyTo, int sec, Json? debate) => Message(
          id: id,
          roomId: 'r',
          authorId: author,
          replyToId: replyTo,
          createdAt: at(sec),
          body: '$author 的发言',
          processRef: ProcessRef(turnKey: id),
          meta: debate == null ? const {} : {'debate': {'taskId': 'task1', ...debate}},
        );
    Message phase(String id, int sec, String phase, int round, List<String> members) => Message(
          id: id,
          roomId: 'r',
          authorId: systemId,
          kind: MessageKind.event,
          createdAt: at(sec),
          body: '第 $round 轮 · $phase',
          meta: {'type': 'debate.phase', 'taskId': 'task1', 'phase': phase, 'round': round, 'members': members},
        );

    final events = [
      Message(
        id: 'start',
        roomId: 'r',
        authorId: systemId,
        kind: MessageKind.event,
        createdAt: at(1),
        body: '圆桌讨论开始',
        meta: const {'type': 'discuss.start', 'protocol': 'debate'},
      ),
      phase('e-c1', 60, 'challenge', 1, ['sol', 'carbon']),
      phase('e-r1', 120, 'rebuttal', 1, ['sol', 'carbon']),
      phase('e-v', 180, 'verdict', 1, ['astra']),
    ];
    final replies = [
      reply('p-sol', 'sol', 'u0', 2, {'phase': 'position', 'round': 0, 'stance': '用 SQLite', 'confidence': 0.7}),
      reply('p-carbon', 'carbon', 'u0', 3, {'phase': 'position', 'round': 0, 'stance': '用 Postgres', 'confidence': 0.6}),
      reply('c-sol', 'sol', 'e-c1', 61, {
        'phase': 'challenge',
        'round': 1,
        'challenges': [
          {'issueId': 'iss_1', 'target': 'carbon', 'severity': 'blocking'},
          {'issueId': 'iss_3', 'target': 'carbon', 'severity': 'major'},
        ],
      }),
      reply('c-carbon', 'carbon', 'e-c1', 62, {
        'phase': 'challenge',
        'round': 1,
        'challenges': [
          {'issueId': 'iss_2', 'target': 'sol', 'severity': 'minor'},
        ],
      }),
      reply('r-sol', 'sol', 'e-r1', 121, {
        'phase': 'rebuttal',
        'round': 1,
        'answers': [
          {'issueId': 'iss_2', 'outcome': 'defend', 'challenger': 'carbon', 'challengeMessageId': 'c-carbon'},
        ],
      }),
      reply('r-carbon', 'carbon', 'e-r1', 122, {
        'phase': 'rebuttal',
        'round': 1,
        'answers': [
          {'issueId': 'iss_1', 'outcome': 'concede', 'challenger': 'sol', 'challengeMessageId': 'c-sol'},
          {'issueId': 'iss_3', 'outcome': 'concede', 'challenger': 'sol', 'challengeMessageId': 'c-sol'},
        ],
      }),
      // 裁决还在进行：宿主尚未写入 meta.debate，按触发它的阶段事件推断。
      reply('v-astra', 'astra', 'e-v', 181, null),
    ];

    test('立论接你的问题；质询从被质询者的立论连过来；答辩从质询连过来；裁决汇总各方', () {
      final u = RoundUpstream.resolve(replies: replies, events: events, rootId: 'u0');
      List<String> parents(String id) => [for (final l in u.links[id]!) l.parent];
      expect(parents('p-sol'), [RoundUpstream.root]);
      expect(parents('p-carbon'), [RoundUpstream.root]);

      // 交叉质询：sol 质询 carbon → 连线从 carbon 的立论出发，反之亦然。
      final solChallenge = u.links['c-sol']!.single;
      expect((solChallenge.parent, solChallenge.kind), ('p-carbon', UpstreamKind.challenge));
      expect(solChallenge.note, '质询 ×2 · 阻塞');
      expect(parents('c-carbon'), ['p-sol']);
      expect(u.links['c-carbon']!.single.note, '质询');

      // 答辩：从对应的质询连过来，标注让步 / 坚持。
      final carbonAnswer = u.links['r-carbon']!.single;
      expect((carbonAnswer.parent, carbonAnswer.kind, carbonAnswer.note), ('c-sol', UpstreamKind.answer, '让步 ×2'));
      expect(u.links['r-sol']!.single.note, '坚持');

      // 裁决：汇总双方最后一条发言（各自的答辩）。
      expect(parents('v-astra'), unorderedEquals(['r-sol', 'r-carbon']));
      expect(u.links['v-astra']!.every((l) => l.kind == UpstreamKind.verdict), isTrue);
    });

    test('本轮没有提出质询的成员接着自己上一条发言', () {
      final quiet = [
        ...replies.take(2),
        reply('c-sol', 'sol', 'e-c1', 61, {'phase': 'challenge', 'round': 1}),
      ];
      final u = RoundUpstream.resolve(replies: quiet, events: events, rootId: 'u0');
      expect(u.links['c-sol']!.single.parent, 'p-sol');
      expect(u.links['c-sol']!.single.kind, UpstreamKind.stance);
    });
  });

  testWidgets('演示后端：快速档讨论走完立论 → 质询 → 答辩 → 裁决，回复带讨论标记', (tester) async {
    // 演示后端用定时器模拟回合；测试时钟是假的，等待它的 Future 时要边推进时钟边等。
    Future<T> settle<T>(Future<T> future) async {
      var done = false;
      late T value;
      unawaited(future.then((v) {
        value = v;
        done = true;
      }));
      for (var i = 0; i < 400 && !done; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(done, isTrue);
      return value;
    }

    final backend = MockBackend();
    addTearDown(backend.close);
    final tasks = <TaskInfo>[];
    final sub = backend.events.listen((e) {
      if (e is TaskChanged && e.task.isDebate) tasks.add(e.task);
    });
    addTearDown(sub.cancel);

    await settle(backend.sendMessage(const SendMessageRequest(
      clientMessageId: 'debate-1',
      roomId: 'r-retry',
      body: '重试要不要先做幂等？',
      mode: SendMode.discuss,
      recipients: ['astra', 'carbon'],
      discussion: DebateOptions(depth: DebateDepth.quick),
    )));
    for (var i = 0; i < 600 && !(tasks.lastOrNull?.debate?.finished ?? false); i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }

    final last = tasks.last;
    final d = last.debate!;
    expect(d.finished, isTrue);
    expect(last.status, RelayStatus.awaitingUser);
    expect(d.moderator, 'sol', reason: '自动主持：第一位没参与讨论的成员');
    expect(d.positions.keys, unorderedEquals(['astra', 'carbon']));
    expect(d.issues, hasLength(2));
    expect(d.issues.map((i) => (i.raisedBy, i.target)), unorderedEquals([('astra', 'carbon'), ('carbon', 'astra')]));
    expect(d.verdict?.by, 'sol');
    expect(d.usedTurns, lessThanOrEqualTo(d.maxTurns));
    // 阶段推进：立论 → 质询 → 答辩 → 裁决 → 结束。
    final phases = [for (final t in tasks) t.debate!.phase].fold(<DebatePhase>[], (acc, p) => acc.isNotEmpty && acc.last == p ? acc : [...acc, p]);
    expect(phases, [DebatePhase.position, DebatePhase.challenge, DebatePhase.rebuttal, DebatePhase.verdict, DebatePhase.done]);

    final page = await settle(backend.listMessages('r-retry', limit: 200));
    final round = page.items.skipWhile((m) => m.id != 'debate-1').toList();
    final replies = [for (final m in round) if (!m.isEvent && m.authorId != userId) m];
    final events = [for (final m in round) if (m.isEvent) m];
    expect(replies.where((m) => DebateStamp.of(m.meta) != null), hasLength(replies.length));
    final u = RoundUpstream.resolve(replies: replies, events: events, rootId: 'debate-1');
    final challengeEdges = [for (final ls in u.links.values) ...ls.where((l) => l.kind == UpstreamKind.challenge)];
    expect(challengeEdges, hasLength(2), reason: '两位成员互相质询，图上出现交叉连线');
    final verdict = replies.singleWhere((m) => DebateStamp.of(m.meta)!.phase == DebatePhase.verdict);
    expect(verdict.to, [userId]);
    expect(u.links[verdict.id]!.map((l) => l.kind).toSet(), {UpstreamKind.verdict});
    expect(events.any((e) => e.meta['type'] == 'debate.done'), isTrue);

    await tester.pump(const Duration(seconds: 5));
  });
}
