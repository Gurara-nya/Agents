import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:agents_client/core/theme.dart';
import 'package:agents_client/core/version.dart';
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/events.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/context/plan_card.dart';
import 'package:agents_client/ui/sheets/attention_sheet.dart';
import 'package:agents_client/ui/sheets/memory_sheet.dart';
import 'package:agents_client/ui/sheets/settings_sheet.dart';

Future<void> _pumpFuture<T>(WidgetTester tester, Future<T> future) async {
  var done = false;
  Object? err;
  StackTrace? st;
  future.then((_) => done = true, onError: (Object e, StackTrace s) {
    err = e;
    st = s;
    done = true;
  });
  for (var i = 0; i < 80 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  if (err != null) Error.throwWithStackTrace(err!, st ?? StackTrace.current);
  expect(done, isTrue);
}

void main() {
  group('Windows Host 0.8 协议契约与 Unicode 码点增量', () {
    test('message.delta.offset 按 Unicode 码点（runes.length）跳过重叠，兼容中文与 emoji', () async {
      final backend = MockBackend();
      addTearDown(backend.close);
      final room = RoomController(
        roomId: 'r-retry',
        backend: backend,
        capabilities: await backend.capabilities(),
      );
      addTearDown(room.dispose);
      await room.load();

      const mid = 'm-unicode-1';
      room.apply(MessageCreated(Message(
        id: mid,
        roomId: 'r-retry',
        authorId: 'sol',
        createdAt: DateTime.now(),
        body: '',
        state: MessageState.streaming,
      )));

      // '🚀你好' = 3 个 Unicode 码点（UTF-16 长度为 4）。
      room.apply(const MessageDelta(roomId: 'r-retry', messageId: mid, offset: 0, text: '🚀你好', revision: 2));
      room.flushPendingDeltas();
      expect(room.byId(mid)!.value.body, '🚀你好');
      expect(room.byId(mid)!.value.body.runes.length, 3);

      // 重传第 1 个码点起（offset=1）重叠 2 个码点 '你好'，只追加 '世界✅'。
      room.apply(const MessageDelta(roomId: 'r-retry', messageId: mid, offset: 1, text: '你好世界✅', revision: 3));
      room.flushPendingDeltas();
      expect(room.byId(mid)!.value.body, '🚀你好世界✅');
    });

    test('解析 0.8 新增事件与全套数据模型（Attention/TurnContext/Plan/Review/Fork/Worktree/Memory/HostOps）', () {
      final caps = HostCapabilities.fromJson({
        'features': [
          'messageEvents.live',
          'snapshot.v2',
          'board.collaboration',
          'board.acceptanceGate',
          'board.expectedVersion',
          'plans.gate',
          'reviews',
          'turn.context',
          'turns.steer',
          'attention',
          'rooms.fork',
          'workspaces.worktree',
          'rooms.memory',
          'rooms.warm',
          'host.health',
          'host.settings',
          'host.storage',
          'host.usage',
          'runtimes.acpProfiles',
          'host.automations',
        ],
      });
      expect(caps.messageEventsLive, isTrue);
      expect(caps.boardCollaboration, isTrue);
      expect(caps.plansGate, isTrue);
      expect(caps.reviews, isTrue);
      expect(caps.roomsFork, isTrue);
      expect(caps.workspacesWorktree, isTrue);
      expect(caps.roomsMemory, isTrue);
      expect(caps.hostUsage, isTrue);
      expect(caps.runtimesAcpProfiles, isTrue);
      expect(caps.hostAutomations, isTrue);

      final planEv = BackendEvent.fromJson({
        'seq': 101,
        'type': 'plan.submitted',
        'data': {
          'id': 'plan_1',
          'roomId': 'r1',
          'memberId': 'sol',
          'turnKey': 'm5',
          'steps': ['第一步', '第二步'],
          'files': ['src/a.py'],
          'risks': ['注意向后兼容'],
          'state': 'pending',
          'revision': 1,
        },
      });
      expect(planEv, isA<PlanUpdated>());
      expect((planEv! as PlanUpdated).plan.steps.length, 2);

      final healthEv = BackendEvent.fromJson({
        'seq': 102,
        'type': 'host.health.updated',
        'data': {
          'status': 'degraded',
          'degraded': [
            {'component': 'scribe', 'failures': 2, 'lastError': 'timeout'},
          ],
          'effects': {'pending': 1},
          'hookFailures': 0,
        },
      });
      expect(healthEv, isA<HostHealthUpdated>());
      expect((healthEv! as HostHealthUpdated).health.isDegraded, isTrue);

      final item = BoardItem.fromJson({
        'id': 'bi-1',
        'roomId': 'r1',
        'title': '修复解析',
        'status': 'doing',
        'claimedBy': 'sol',
        'dependsOn': ['bi-0'],
        'paths': ['src/parser.py'],
        'acceptance': {'argv': ['python', '-m', 'pytest', '-q']},
        'version': 3,
        'updatedAt': '2026-11-28T10:30:00Z',
      });
      expect(item.claimedBy, 'sol');
      expect(item.dependsOn, ['bi-0']);
      expect(item.acceptance?.isCommand, isTrue);
      expect(item.acceptance?.argv, ['python', '-m', 'pytest', '-q']);
    });

    test('MockBackend 完整覆盖 0.8 协作接口：Plan / Review / Fork / Worktree / Memory / Board conflict / HostOps', () async {
      final b = MockBackend();
      addTearDown(b.close);

      // 1. Attention feed
      final att = await b.getAttention();
      expect(att.counts.total, greaterThan(0));
      expect(att.counts.plans, greaterThanOrEqualTo(1));

      // 2. TurnContext & Steer
      final ctx = await b.turnContext('r-retry', 'm-r2');
      expect(ctx.segments, isNotEmpty);
      expect(ctx.estimatedTokens, greaterThan(0));
      final steer = await b.steerMember('r-retry', 'sol', turnKey: 'm-r2', text: '先跑单测');
      expect(steer.delivered, isTrue);

      // 3. Plan resolve
      final plans = await b.listPlans('r-retry');
      expect(plans.any((p) => p.isPending), isTrue);
      final approved = await b.resolvePlan(plans.first.id, decision: 'approve', expectedVersion: plans.first.revision);
      expect(approved.state, 'approved');

      // 4. Reviews & artifact comments
      final rev = await b.startReview('r-retry', reviewerId: 'carbon', target: {'artifactId': 'art-retry-patch'}, focus: ['边界']);
      expect(rev.state, 'done');
      final comments = await b.listArtifactComments('r-retry', 'art-retry-patch');
      expect(comments, isNotEmpty);
      final posted = await b.postArtifactComment(
        'r-retry',
        'art-retry-patch',
        const ReviewComment(path: 'src/sync/retry.py', line: 10, body: '补个注释'),
      );
      expect(posted.id, isNotEmpty);

      // 5. Room Memory ETag & Proposals
      final mem = await b.getRoomMemory('r-retry');
      expect(mem.etag, isNotEmpty);
      await expectLater(
        () => b.putRoomMemory('r-retry', markdown: 'conflict', etag: '"wrong"'),
        throwsA(isA<BackendException>().having((e) => e.conflict, 'conflict', isTrue)),
      );
      final savedMem = await b.putRoomMemory('r-retry', markdown: '${mem.markdown}\n- 测试条目', etag: mem.etag);
      expect(savedMem.revision, mem.revision + 1);

      // 6. Fork & Worktree & Warm
      final fork = await b.forkRoom('r-retry', fromMessageId: 'm-r2', name: '分叉测试');
      expect(fork.roomId, isNotEmpty);
      expect(fork.copiedMessages, greaterThan(0));
      final mergePreview = await b.previewWorktreeMerge('r-retry', 'sol');
      expect(mergePreview.canMerge, isTrue);
      final warmed = await b.warmRoom('r-retry');
      expect(warmed, isNotEmpty);

      // 7. HostOps / Usage / ACP / Automations / Proactive
      final health = await b.hostHealth();
      expect(health.status, 'ok');
      final hs = await b.hostSettings();
      final hs2 = await b.patchHostSettings({'maxParallel': 6}, etag: hs.etag);
      expect(hs2.maxParallel, 6);
      final storage = await b.hostStorage();
      expect(storage.bytes, greaterThan(0));
      final usage = await b.usageReport();
      expect(usage.totalTokens, greaterThan(0));
      final acp = await b.listAcpProfiles();
      expect(acp, isNotEmpty);
      final autos = await b.listAutomations();
      expect(autos, isNotEmpty);
      final pro = await b.getProactive('r-retry');
      expect(pro.mode, 'observe');
    });
  });

  group('0.3.0 UI 交互冒烟测试', () {
    testWidgets('PlanCard、AttentionSheet、MemorySheet 与 0.3.0 SettingsSheet 均正常渲染并可交互', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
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
      await _pumpFuture(tester, app.roomController!.load());
      await _pumpFuture(tester, app.roomController!.refreshPlans());
      await _pumpFuture(tester, app.roomController!.refreshMemoryProposals());
      await _pumpFuture(tester, app.refreshAttention());

      await tester.pumpWidget(
        AppScope(
          controller: app,
          child: MaterialApp(
            theme: buildTheme(AppColors.dark),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Column(
                  children: [
                    if (app.roomController!.plans.isNotEmpty)
                      PlanCard(plan: app.roomController!.plans.first),
                    ElevatedButton(
                      onPressed: () => showAttentionSheet(ctx),
                      child: const Text('OPEN_ATTENTION'),
                    ),
                    ElevatedButton(
                      onPressed: () => showRoomMemorySheet(ctx, app.roomController!),
                      child: const Text('OPEN_MEMORY'),
                    ),
                    ElevatedButton(
                      onPressed: () => showSettingsSheet(ctx, initialTab: SettingsTab.hostOps),
                      child: const Text('OPEN_SETTINGS'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.textContaining('执行计划'), findsOneWidget);
      expect(find.text('批准执行'), findsOneWidget);

      // 打开全主机注意力收件箱
      await tester.tap(find.text('OPEN_ATTENTION'));
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('注意力收件箱'), findsOneWidget);
      expect(find.text('全主机聚合'), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await tester.pump(const Duration(milliseconds: 350));

      // 打开 0.3.0 设置（主机运维标签）
      await tester.tap(find.text('OPEN_SETTINGS'));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 80));
      }
      expect(find.text('Agents $kClientVersion'), findsOneWidget);
      expect(find.text('主机健康与后台队列'), findsOneWidget);
      expect(find.text('用量'), findsOneWidget);
      expect(find.text('ACP/自动'), findsOneWidget);
    });
  });
}
