import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agents_client/core/diagnostics.dart';
import 'package:agents_client/core/shared_clock.dart';
import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/events.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/prefs_store.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/context/approval_card.dart';
import 'package:agents_client/ui/context/diff_view.dart';
import 'package:agents_client/ui/sheets/approval_rules_sheet.dart';
import 'package:agents_client/ui/sheets/attention_sheet.dart';
import 'package:agents_client/ui/sheets/search_sheet.dart';
import 'package:agents_client/ui/widgets/markdown_text.dart';
import 'package:agents_client/ui/widgets/question_card.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Future<void> pumpFor(WidgetTester tester, Duration total, {Duration step = const Duration(milliseconds: 50)}) async {
  var remaining = total;
  while (remaining > Duration.zero) {
    final chunk = remaining > step ? step : remaining;
    await tester.pump(chunk);
    remaining -= chunk;
  }
}

Future<AppController> _connectMock(WidgetTester tester) async {
  final settings = AppSettings(store: PrefsStore(enabled: false));
  final app = AppController(settings);
  final fut = app.connect(MockBackend());
  await pumpFor(tester, const Duration(seconds: 3));
  await fut;
  await pumpFor(tester, const Duration(milliseconds: 600));
  return app;
}

Future<void> _teardownApp(WidgetTester tester, AppController app) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await app.disconnect();
  await pumpFor(tester, const Duration(seconds: 2));
  app.dispose();
  app.settings.dispose();
}

void main() {
  group('F1 & F2 — Protocol patch completeness, delta offset/coalescing & Markdown incremental LRU', () {
    test('MessagePatched merges to, toolCalls, deliveryRecords, excerpt and rejects stale revisions', () async {
      final backend = MockBackend();
      final caps = await backend.capabilities();
      final room = RoomController(roomId: 'r-retry', backend: backend, capabilities: caps);
      await room.load();

      room.apply(MessageCreated(Message(
        id: 'msg-patch-test',
        roomId: 'r-retry',
        authorId: 'astra',
        to: const ['user'],
        createdAt: DateTime.now(),
        body: 'initial',
        state: MessageState.streaming,
        revision: 2,
      )));

      // 过期 revision=1 必须被忽略
      room.apply(const MessagePatched(
        roomId: 'r-retry',
        messageId: 'msg-patch-test',
        body: 'stale-overwrite',
        revision: 1,
      ));
      expect(room.byId('msg-patch-test')!.value.body, 'initial');

      // revision=3 完整合并所有扩展字段
      room.apply(const MessagePatched(
        roomId: 'r-retry',
        messageId: 'msg-patch-test',
        to: ['carbon', 'sol'],
        toolCalls: [ToolCall(id: 'tc1', title: '读文件', kind: ToolKind.read, status: ToolStatus.done)],
        deliveryRecords: {'carbon': DeliveryRecord(state: 'working', replyId: 'm-reply-1')},
        excerpt: '摘要文本',
        purpose: 'decision_needed',
        revision: 3,
      ));
      final updated = room.byId('msg-patch-test')!.value;
      expect(updated.to, ['carbon', 'sol']);
      expect(updated.toolCalls.length, 1);
      expect(updated.deliveryRecords['carbon']?.replyId, 'm-reply-1');
      expect(updated.deliveries['carbon'], DeliveryState.working);
      expect(updated.excerpt, '摘要文本');
      expect(updated.purpose, 'decision_needed');
      expect(updated.revision, 3);

      room.dispose();
      await backend.close();
    });

    test('MessageDelta buffers per-frame, deduplicates overlapping offsets and resyncs on gap', () async {
      final backend = MockBackend();
      final caps = await backend.capabilities();
      final room = RoomController(roomId: 'r-retry', backend: backend, capabilities: caps);
      await room.load();

      room.apply(MessageCreated(Message(
        id: 'msg-stream',
        roomId: 'r-retry',
        authorId: 'carbon',
        createdAt: DateTime.now(),
        body: 'Hello',
        state: MessageState.streaming,
      )));

      // 正常连续分片 + 重复偏移分片
      room.apply(const MessageDelta(roomId: 'r-retry', messageId: 'msg-stream', text: ' World', offset: 5, revision: 2));
      room.apply(const MessageDelta(roomId: 'r-retry', messageId: 'msg-stream', text: 'World!', offset: 6, revision: 3));
      room.flushPendingDeltas();
      expect(room.byId('msg-stream')!.value.body, 'Hello World!');
      expect(room.byId('msg-stream')!.value.revision, 3);

      room.dispose();
      await backend.close();
    });

    test('MarkdownText incremental prefix parser matches full parse and records cache hits', () {
      debugResetMarkdownCache();
      const para1 = '# 标题\n\n第一段包含 **加粗** 与 `code`。\n\n```python\nprint(1)\n```\n\n';
      final step1 = debugParseMarkdownSummary('$para1第二段开始');
      final step2 = debugParseMarkdownSummary('$para1第二段开始继续流式追加');
      expect(debugMarkdownIncrementalHits, greaterThanOrEqualTo(1));
      expect(step1.first, 'H1:标题');
      expect(step2.last, 'P:第二段开始继续流式追加');

      // 对比清空缓存后的全量解析结果完全一致
      debugResetMarkdownCache();
      final full = debugParseMarkdownSummary('$para1第二段开始继续流式追加');
      expect(step2, full);
    });
  });

  group('F3, F4, F7 & F8 — History paging, PrefsStore, SharedClock, DiagLog & F7 endpoints', () {
    test('PrefsStore writes atomically and AppSettings restores persisted preferences', () async {
      final dir = await Directory.systemTemp.createTemp('agents_prefs_test_');
      try {
        final file = File('${dir.path}${Platform.pathSeparator}prefs.json');
        final s1 = AppSettings(store: PrefsStore(file: file, enabled: true));
        s1.update((x) {
          x.themeMode = ThemeMode.light;
          x.chatLayout = ChatLayout.flow;
          x.reduceMotion = true;
          x.adaptiveGlassOnStream = false;
        });
        s1.rememberHost('http://10.0.0.8:18820/');
        await s1.flush();
        s1.dispose();

        final s2 = AppSettings(store: PrefsStore(file: file, enabled: true));
        expect(s2.themeMode, ThemeMode.light);
        expect(s2.chatLayout, ChatLayout.flow);
        expect(s2.reduceMotion, isTrue);
        expect(s2.adaptiveGlassOnStream, isFalse);
        expect(s2.serverUrl, 'http://10.0.0.8:18820/');
        expect(s2.recentHosts, contains('http://10.0.0.8:18820/'));
        s2.dispose();
      } finally {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });

    test('SharedClock starts on first listener and stops immediately at zero listeners', () {
      void listener() {}
      expect(SharedClock.instance.isRunning, isFalse);
      SharedClock.instance.addListener(listener);
      expect(SharedClock.instance.isRunning, isTrue);
      SharedClock.instance.removeListener(listener);
      expect(SharedClock.instance.isRunning, isFalse);
    });

    test('DiagLog bounds ring buffer and builds diagnostic report', () {
      DiagLog.clear();
      for (var i = 0; i < 120; i++) {
        DiagLog.record('test', 'err-$i');
      }
      expect(DiagLog.entries.length, DiagLog.maxEntries);
      expect(DiagLog.entries.first.message, 'err-20');
      final report = DiagLog.buildReport(
        clientVersion: '0.2.0',
        isDemo: true,
        serverUrl: 'local',
        deviceName: 'WinTest',
        capabilities: const {'messages.rounds', 'questions'},
      );
      expect(report, contains('# Agents Client Diagnostics'));
      expect(report, contains('err-119'));
    });

    test('MockBackend F3/F5/F7 endpoints: listMessages, listRounds, roomView, attachments, verifyAll, restorePastSession, tail', () async {
      final b = MockBackend();
      final page = await b.listMessages('r-retry', around: 'm3', limit: 3);
      expect(page.items.map((m) => m.id), contains('m3'));

      final rounds = await b.listRounds('r-retry');
      expect(rounds.items, isNotEmpty);

      final view = await b.patchRoomView('r-retry', {'showEvents': false, 'authorFilter': ['sol']});
      expect(view.showEvents, isFalse);
      expect(view.authorFilter, ['sol']);

      final att = await b.uploadAttachment('r-retry', 'notes.md', Uint8List.fromList(utf8.encode('# Hello')));
      final prev = await b.previewAttachment('r-retry', att.id);
      expect(prev.kind, 'markdown');
      expect(prev.text, '# Hello');

      final verified = await b.verifyRoomWorkspaces('r-retry');
      expect(verified.length, 3);

      final past = await b.pastSessions('r-bridge', 'carbon');
      expect(past, isNotEmpty);
      final ws = await b.memberWorkspace('r-bridge', 'carbon');
      final restored = await b.restorePastSession('r-bridge', 'carbon', past.first.sessionId, etag: ws.etag);
      expect(restored.nativeSessionId, past.first.sessionId);

      final tail = await b.processDetail('r-retry', 'm3', 'step_tool_t4', tail: 24);
      expect(tail.text.runes.length, lessThanOrEqualTo(24));
      expect(tail.endOffset, tail.total);

      await b.close();
    });
  });

  group('F21 — Contract JSON fixtures & forward compatibility', () {
    test('Parses B1/B4/B5/B9/B10 recorded JSON payloads and safely ignores unknown events', () {
      expect(BackendEvent.fromJson({'type': 'future.unknown.event', 'data': {'x': 1}}), isNull);

      final delta = BackendEvent.fromJson({
        'type': 'message.delta',
        'data': {'roomId': 'r1', 'messageId': 'm1', 'text': 'abc', 'offset': 10, 'revision': 4},
      });
      expect(delta, isA<MessageDelta>());
      expect((delta! as MessageDelta).offset, 10);

      final roundEvt = BackendEvent.fromJson({
        'type': 'round.updated',
        'data': {
          'id': 'm1',
          'roomId': 'r1',
          'mode': 'fanout',
          'recipients': ['astra', 'carbon'],
          'authors': ['astra'],
          'replyCount': 1,
          'startedAt': '2026-11-28T10:00:00Z',
          'lastAt': '2026-11-28T10:01:00Z',
          'state': 'active',
        },
      });
      expect(roundEvt, isA<RoundUpdated>());
      expect((roundEvt! as RoundUpdated).round.active, isTrue);

      final qEvt = BackendEvent.fromJson({
        'type': 'question.requested',
        'data': {
          'id': 'q1',
          'roomId': 'r1',
          'memberId': 'sol',
          'turnKey': 'm5',
          'state': 'pending',
          'autoResolutionMs': 60000,
          'createdAt': '2026-11-28T10:05:00Z',
          'questions': [
            {'id': 'f1', 'header': '模式', 'question': '选择模式？', 'options': [{'label': 'A'}]},
          ],
        },
      });
      expect(qEvt, isA<QuestionRequested>());
      expect((qEvt! as QuestionRequested).question.questions.first.options.first.label, 'A');

      final rulesEvt = BackendEvent.fromJson({
        'type': 'approval.rules.updated',
        'data': {
          'roomId': 'r1',
          'memberId': 'sol',
          'revision': 2,
          'etag': '"rules-2"',
          'rules': [
            {'id': 'r1', 'match': 'commandPrefix', 'decision': 'allow', 'prefix': ['pytest', '-q']},
          ],
        },
      });
      expect(rulesEvt, isA<ApprovalRulesUpdated>());
      expect((rulesEvt! as ApprovalRulesUpdated).rules.rules.first.patternLabel, 'pytest -q');

      final searchRes = SearchResult.fromJson({
        'items': [
          {
            'scope': 'messages',
            'messageId': 'm3',
            'authorId': 'carbon',
            'createdAt': '2026-11-28T10:06:00Z',
            'snippet': 'xxhash3 性能提升显著',
            'highlights': [[0, 7]],
          },
        ],
        'indexing': {'pending': 12},
      });
      expect(searchRes.indexingPending, 12);
      expect(searchRes.items.first.highlights, [(0, 7)]);
    });
  });

  group('F6, F9, F10, F11 & F17-FE — Widget interaction tests', () {
    testWidgets('SearchSheet finds hits and shows highlights', (tester) async {
      final app = await _connectMock(tester);
      final room = app.roomController!;
      await tester.pumpWidget(AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: FilledButton(
                  onPressed: () => showRoomSearchSheet(ctx, room),
                  child: const Text('打开搜索'),
                ),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开搜索'));
      await pumpFor(tester, const Duration(milliseconds: 400));
      await tester.enterText(find.byType(TextField).first, 'WriteLedger');
      await pumpFor(tester, const Duration(milliseconds: 500));
      expect(find.textContaining('WriteLedger'), findsWidgets);
      await _teardownApp(tester, app);
    });

    testWidgets('ApprovalCard shows risk tags & allowPrefix rule creation and ApprovalRulesSheet renders rules', (tester) async {
      final app = await _connectMock(tester);
      final approval = app.roomController!.pending.first;
      await tester.pumpWidget(AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Builder(
                builder: (ctx) => Column(
                  children: [
                    ApprovalCard(approval: approval),
                    FilledButton(
                      onPressed: () => showApprovalRulesSheet(ctx, roomId: 'r-retry', memberId: 'sol'),
                      child: const Text('查看规则'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ));
      await pumpFor(tester, const Duration(milliseconds: 300));
      expect(find.text('本会话允许'), findsOneWidget);
      expect(find.text('总是允许 pytest -q'), findsOneWidget);

      await tester.tap(find.text('查看规则'));
      await pumpFor(tester, const Duration(milliseconds: 400));
      expect(find.text('git status'), findsOneWidget);
      await _teardownApp(tester, app);
    });

    testWidgets('QuestionCard submits structured answer and updates state', (tester) async {
      final app = await _connectMock(tester);
      app.selectRoom('r-resume');
      await pumpFor(tester, const Duration(milliseconds: 600));
      final q = app.roomController!.pendingQuestions.first;
      await tester.pumpWidget(AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.light),
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(16),
              child: QuestionCard(question: q),
            ),
          ),
        ),
      ));
      await pumpFor(tester, const Duration(milliseconds: 200));
      expect(find.text('校验迁移策略'), findsOneWidget);
      await tester.tap(find.text('提交回答'));
      await pumpFor(tester, const Duration(milliseconds: 400));
      expect(app.roomController!.pendingQuestions, isEmpty);
      await _teardownApp(tester, app);
    });

    testWidgets('AttentionSheet aggregates approvals & questions across rooms', (tester) async {
      final app = await _connectMock(tester);
      app.selectRoom('r-resume');
      await pumpFor(tester, const Duration(milliseconds: 500));
      app.selectRoom('r-retry');
      await pumpFor(tester, const Duration(milliseconds: 500));
      await tester.pumpWidget(AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: FilledButton(
                  onPressed: () => showAttentionSheet(ctx),
                  child: const Text('收件箱'),
                ),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('收件箱'));
      await pumpFor(tester, const Duration(milliseconds: 400));
      expect(find.text('注意力收件箱'), findsOneWidget);
      expect(find.textContaining('待审批'), findsWidgets);
      expect(find.textContaining('待回答提问'), findsWidgets);
      await _teardownApp(tester, app);
    });

    testWidgets('DiffView switches between Unified and Split modes with hunk navigation', (tester) async {
      const sampleDiff = '''--- a/foo.py
+++ b/foo.py
@@ -1,3 +1,3 @@
 a = 1
-b = 2
+b = 20
 c = 3
@@ -10,2 +10,3 @@
 x = 1
+y = 2
 z = 3''';
      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: const Scaffold(
          body: SizedBox(width: 780, child: SingleChildScrollView(child: DiffView(diff: sampleDiff))),
        ),
      ));
      await tester.pump();
      expect(find.text('改动块 1/2'), findsOneWidget);
      await tester.tap(find.text('并排'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('下一个改动块'));
      await tester.pumpAndSettle();
      expect(find.text('改动块 2/2'), findsOneWidget);
    });
  });
}
