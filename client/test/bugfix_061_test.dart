import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/events.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/process_parse.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/state/turn_process.dart';
import 'package:agents_client/ui/chat/flow_view.dart';
import 'package:agents_client/ui/chat/round_block.dart';
import 'package:agents_client/ui/chat/round_causality.dart';
import 'package:agents_client/ui/context/approval_card.dart';
import 'package:agents_client/ui/context/diff_view.dart';
import 'package:agents_client/ui/process/turn_detail.dart';
import 'package:agents_client/ui/sheets/file_preview_sheet.dart';
import 'package:agents_client/ui/widgets/question_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _TestBackend extends MockBackend {
  _TestBackend({
    this.customSnapshot,
    this.customPreview,
    this.customProcessPanel,
    this.customSteps,
    this.customDetail,
  });

  RoomSnapshot? customSnapshot;
  FilePreviewData? customPreview;
  ProcessPanel? customProcessPanel;
  Map<String, ProcessStepPage>? customSteps;
  Map<String, ProcessDetail>? customDetail;

  @override
  Future<RoomSnapshot> loadRoom(String roomId, {bool bounded = false}) async =>
      customSnapshot ?? await super.loadRoom(roomId, bounded: bounded);

  @override
  Future<FilePreviewData> previewProjectFile(
    String projectId,
    String path, {
    int page = 0,
    int offset = 0,
    int limit = 40,
    int? line,
  }) async =>
      customPreview ??
      await super.previewProjectFile(projectId, path, page: page, offset: offset, limit: limit, line: line);

  @override
  Future<ProcessPanel> processPanel(String roomId, String turnKey) async =>
      customProcessPanel ?? await super.processPanel(roomId, turnKey);

  @override
  Future<ProcessStepPage> processSteps(
    String roomId,
    String turnKey, {
    String? group,
    int offset = 0,
    int limit = 200,
    String? fileFormat,
  }) async {
    final hit = customSteps?[group ?? ''];
    if (hit != null) return hit;
    return super.processSteps(roomId, turnKey, group: group, offset: offset, limit: limit, fileFormat: fileFormat);
  }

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
    final hit = customDetail?[stepId];
    if (hit != null) return hit;
    return super.processDetail(
      roomId,
      turnKey,
      stepId,
      offset: offset,
      limit: limit,
      generation: generation,
      tail: tail,
    );
  }
}

void main() {
  final t0 = DateTime.utc(2026, 11, 29, 12, 0);
  DateTime at(int sec) => t0.add(Duration(seconds: sec));

  group('0.6.1 单模型伴随回复去重与折叠', () {
    test('同一回合 send_message(to:[user]) 伴随 post_* 自动折叠进回合卡片，不再显示两条重复回复', () async {
      final room = Room(id: 'r1', projectId: 'p1', name: '测试桌', memberIds: const ['astra', 'carbon']);
      final userMsg = Message(
        id: 'u1',
        roomId: 'r1',
        authorId: userId,
        roundId: 'u1',
        createdAt: at(0),
        to: const ['astra'],
        body: '帮我检查一下配置',
      );
      final turnMsg = Message(
        id: 'turn_1',
        roomId: 'r1',
        authorId: 'astra',
        roundId: 'u1',
        replyToId: 'u1',
        createdAt: at(1),
        to: const [userId],
        body: '配置检查完成，一切正常。',
        state: MessageState.done,
        processRef: const ProcessRef(turnKey: 'turn_1'),
      );
      final companionPost = Message(
        id: 'post_1',
        roomId: 'r1',
        authorId: 'astra',
        roundId: 'u1',
        replyToId: 'u1',
        createdAt: at(2),
        to: const [userId],
        body: '配置检查完成，一切正常。',
        attachmentIds: const ['att_1'],
        artifactIds: const ['art_1'],
        meta: const {'producerTurnKey': 'turn_1'},
      );
      final backend = _TestBackend(
        customSnapshot: RoomSnapshot(
          room: room,
          messages: [userMsg, turnMsg, companionPost],
        ),
      );
      final caps = await backend.capabilities();
      final ctrl = RoomController(roomId: 'r1', backend: backend, capabilities: caps);
      addTearDown(() {
        ctrl.dispose();
        backend.close();
      });

      await ctrl.load();

      expect(ctrl.rounds, hasLength(1));
      expect(ctrl.rounds.single.items.map((n) => n.value.id).toList(), ['turn_1']);
      expect(ctrl.countBy({'astra'}), 1);
      expect(ctrl.effectiveMessageId('post_1'), 'turn_1');
      expect(ctrl.effectiveBodyOf(turnMsg), '配置检查完成，一切正常。');
      expect(ctrl.effectiveAttachmentIdsOf(turnMsg), ['att_1']);
      expect(ctrl.effectiveArtifactIdsOf(turnMsg), ['art_1']);

      await ctrl.jumpTo('post_1');
      expect(ctrl.highlight.value, 'turn_1');
    });

    test('流式阶段先收到 companion post、收尾收到补充文本时动态合并；回合里发给其他成员的消息也并进同一张卡片', () async {
      final room = Room(id: 'r1', projectId: 'p1', name: '测试桌', memberIds: const ['astra', 'carbon']);
      final userMsg = Message(
        id: 'u1',
        roomId: 'r1',
        authorId: userId,
        roundId: 'u1',
        createdAt: at(0),
        to: const ['astra'],
        body: '分析并交给 Carbon',
      );
      final turnStreaming = Message(
        id: 'turn_1',
        roomId: 'r1',
        authorId: 'astra',
        roundId: 'u1',
        replyToId: 'u1',
        createdAt: at(1),
        to: const [userId],
        body: '',
        state: MessageState.streaming,
        processRef: const ProcessRef(turnKey: 'turn_1'),
      );
      final backend = _TestBackend(
        customSnapshot: RoomSnapshot(room: room, messages: [userMsg, turnStreaming]),
      );
      final caps = await backend.capabilities();
      final ctrl = RoomController(roomId: 'r1', backend: backend, capabilities: caps);
      addTearDown(() {
        ctrl.dispose();
        backend.close();
      });

      await ctrl.load();
      // 1) 回合进行中发出面向用户的 send_message
      ctrl.apply(MessageCreated(Message(
        id: 'post_user',
        roomId: 'r1',
        authorId: 'astra',
        roundId: 'u1',
        replyToId: 'u1',
        createdAt: at(2),
        to: const [userId],
        body: '阶段汇报：已定位根因。',
        meta: const {'producerTurnKey': 'turn_1'},
      )));
      expect(ctrl.rounds.single.items.map((n) => n.value.id).toList(), ['turn_1']);
      expect(ctrl.effectiveBodyOf(ctrl.byId('turn_1')!.value), '阶段汇报：已定位根因。');

      // 2) 回合进行中同时向 Carbon 发消息：仍是 Astra 这一个回合说的话，并进同一张卡片（收件人合并）
      ctrl.apply(MessageCreated(Message(
        id: 'post_peer',
        roomId: 'r1',
        authorId: 'astra',
        roundId: 'u1',
        replyToId: 'u1',
        createdAt: at(3),
        to: const ['carbon'],
        body: '@carbon 请协助复核边界。',
        meta: const {'producerTurnKey': 'turn_1'},
      )));
      expect(ctrl.rounds.single.items.map((n) => n.value.id).toList(), ['turn_1']);
      expect(ctrl.effectiveMessageId('post_peer'), 'turn_1');
      expect(ctrl.effectiveRecipientsOf(ctrl.byId('turn_1')!.value), unorderedEquals([userId, 'carbon']));

      // 3) Carbon 回复这条消息：时间线归到同一轮，因果图从 Astra 的回合卡片连过来，而不是挂回 root
      ctrl.apply(MessageCreated(Message(
        id: 'carbon_1',
        roomId: 'r1',
        authorId: 'carbon',
        replyToId: 'post_peer',
        createdAt: at(4),
        to: const ['astra'],
        body: '边界已复核。',
        state: MessageState.done,
        processRef: const ProcessRef(turnKey: 'carbon_1'),
      )));
      expect(ctrl.rounds.single.items.map((n) => n.value.id).toList(), ['turn_1', 'carbon_1']);
      final replies = [for (final n in ctrl.rounds.single.items) n.value];
      final upstream = RoundUpstream.resolve(
        replies: replies,
        events: const [],
        rootId: 'u1',
        canonical: ctrl.effectiveMessageId,
      );
      expect(upstream.links['carbon_1']!.single.parent, 'turn_1');
      expect(upstream.links['carbon_1']!.single.kind, UpstreamKind.reply);

      // 4) 回合结束补充了不同正文，应合并为一条完整正文
      ctrl.apply(const MessagePatched(
        roomId: 'r1',
        messageId: 'turn_1',
        state: MessageState.done,
        body: '最终补充：已同步交给 Carbon 复核。',
      ));
      expect(
        ctrl.effectiveBodyOf(ctrl.byId('turn_1')!.value),
        '阶段汇报：已定位根因。\n\n@carbon 请协助复核边界。\n\n最终补充：已同步交给 Carbon 复核。',
      );
      expect(ctrl.turnReportOf(ctrl.byId('turn_1')!.value), isNull);
    });

    test('接力 / 讨论：正文用 send_message 发给下一位、最终答复只是“已发送”小结时，一个回合只显示一张卡片', () async {
      // 形状取自真实宿主数据：Neon 用 send_message 把完整发言交给 Luna，回合最终答复是引用这条消息 ID 的小结；
      // Luna 的下一回合回复的是那条 send_message 消息。
      final room = Room(id: 'r1', projectId: 'p1', name: '测试桌', memberIds: const ['carbon', 'astra']);
      final userMsg = Message(
        id: 'u1',
        roomId: 'r1',
        authorId: userId,
        roundId: 'u1',
        createdAt: at(0),
        to: const ['carbon'],
        body: '选 A 还是 B？',
      );
      final carbonTurn = Message(
        id: 'reply_c',
        roomId: 'r1',
        authorId: 'carbon',
        roundId: 'u1',
        replyToId: 'u1',
        createdAt: at(1),
        to: const ['astra'],
        body: '已完成本轮公开发言（`post_c`）、互评结论提交与接力交接。',
        state: MessageState.done,
        processRef: const ProcessRef(turnKey: 'reply_c'),
      );
      final carbonPost = Message(
        id: 'post_c',
        roomId: 'r1',
        authorId: 'carbon',
        roundId: 'u1',
        replyToId: 'u1',
        createdAt: at(2),
        to: const ['astra'],
        body: '**独立投票：投 B。** B 已核实只迟到 4 次，A 已确认 5 次迟到，末次缺报还没有准点证据。',
        meta: const {'producerTurnKey': 'reply_c'},
      );
      final astraTurn = Message(
        id: 'reply_a',
        roomId: 'r1',
        authorId: 'astra',
        roundId: 'u1',
        replyToId: 'post_c',
        createdAt: at(3),
        to: const [userId],
        body: 'Luna 也投 B。',
        state: MessageState.done,
        processRef: const ProcessRef(turnKey: 'reply_a'),
      );
      final backend = _TestBackend(
        customSnapshot: RoomSnapshot(room: room, messages: [userMsg, carbonTurn, carbonPost, astraTurn]),
      );
      final caps = await backend.capabilities();
      final ctrl = RoomController(roomId: 'r1', backend: backend, capabilities: caps);
      addTearDown(() {
        ctrl.dispose();
        backend.close();
      });

      await ctrl.load();
      expect(ctrl.rounds.single.items.map((n) => n.value.id).toList(), ['reply_c', 'reply_a']);
      expect(ctrl.countBy({'carbon'}), 1);
      // 卡片正文是真正的发言，“已完成……”小结折叠在卡片底部。
      expect(ctrl.effectiveBodyOf(carbonTurn), carbonPost.body);
      expect(ctrl.turnReportOf(carbonTurn), carbonTurn.body);
      final upstream = RoundUpstream.resolve(
        replies: [for (final n in ctrl.rounds.single.items) n.value],
        events: const [],
        rootId: 'u1',
        canonical: ctrl.effectiveMessageId,
      );
      expect(upstream.links['reply_a']!.single.parent, 'reply_c');
      expect(upstream.links['reply_c']!.single.parent, RoundUpstream.root);
    });

    test('遗留无 producerTurnKey 的同轮同作者同正文 post_* 也能折叠去重', () async {
      final room = Room(id: 'r1', projectId: 'p1', name: '测试桌', memberIds: const ['sol']);
      final userMsg = Message(id: 'u1', roomId: 'r1', authorId: userId, roundId: 'u1', createdAt: at(0), body: '你好');
      final turnMsg = Message(
        id: 'turn_legacy',
        roomId: 'r1',
        authorId: 'sol',
        roundId: 'u1',
        replyToId: 'u1',
        createdAt: at(1),
        to: const [userId],
        body: '你好，我在。',
        processRef: const ProcessRef(turnKey: 'turn_legacy'),
      );
      final legacyPost = Message(
        id: 'post_legacy',
        roomId: 'r1',
        authorId: 'sol',
        roundId: 'u1',
        replyToId: 'u1',
        createdAt: at(2),
        to: const [userId],
        body: '你好，我在。',
      );
      final backend = _TestBackend(
        customSnapshot: RoomSnapshot(room: room, messages: [userMsg, turnMsg, legacyPost]),
      );
      final caps = await backend.capabilities();
      final ctrl = RoomController(roomId: 'r1', backend: backend, capabilities: caps);
      addTearDown(() {
        ctrl.dispose();
        backend.close();
      });

      await ctrl.load();
      expect(ctrl.rounds.single.items.map((n) => n.value.id).toList(), ['turn_legacy']);
      expect(ctrl.countBy({'sol'}), 1);
    });

    testWidgets('RoundBlock 与 FlowRound 对折叠后的单模型回复只渲染一份正文', (tester) async {
      tester.view.physicalSize = const Size(1280, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final room = Room(id: 'r-retry', projectId: 'p1', name: '测试桌', memberIds: const ['astra']);
      final backend = _TestBackend(
        customSnapshot: RoomSnapshot(
          room: room,
          messages: [
            Message(id: 'u1', roomId: 'r-retry', authorId: userId, roundId: 'u1', createdAt: at(0), to: const ['astra'], body: '只回一句'),
            Message(
              id: 'turn_1',
              roomId: 'r-retry',
              authorId: 'astra',
              roundId: 'u1',
              replyToId: 'u1',
              createdAt: at(1),
              to: const [userId],
              body: '唯一回复内容XYZ',
              processRef: const ProcessRef(turnKey: 'turn_1'),
            ),
            Message(
              id: 'post_1',
              roomId: 'r-retry',
              authorId: 'astra',
              roundId: 'u1',
              replyToId: 'u1',
              createdAt: at(2),
              to: const [userId],
              body: '唯一回复内容XYZ',
              meta: const {'producerTurnKey': 'turn_1'},
            ),
          ],
        ),
      );
      final app = AppController(AppSettings());
      await tester.runAsync(() => app.connect(backend));
      final caps = await tester.runAsync(() => backend.capabilities());
      final rc = RoomController(roomId: 'r-retry', backend: backend, capabilities: caps!);
      await tester.runAsync(rc.load);

      await tester.pumpWidget(AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: [
                  RoundBlock(
                    room: rc,
                    round: rc.rounds.single,
                    collapsed: false,
                    compact: false,
                    keyFor: (_) => GlobalKey(),
                  ),
                ],
              ),
            ),
          ),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('唯一回复内容XYZ'), findsOneWidget);

      await tester.pumpWidget(AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(
            body: SingleChildScrollView(
              child: FlowRound(
                room: rc,
                round: rc.rounds.single,
                collapsed: false,
                compact: false,
                keyFor: (_) => GlobalKey(),
              ),
            ),
          ),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('唯一回复内容XYZ'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      rc.dispose();
      await tester.runAsync(() => app.disconnect());
    });
  });

  group('0.6.1 核心状态、组件与解析回归测试', () {
    test('RoomController.load 复用已有 ValueNotifier 并去重重复 ID', () async {
      final room = Room(id: 'r1', projectId: 'p1', name: '测试桌', memberIds: const ['astra']);
      final m1 = Message(id: 'm1', roomId: 'r1', authorId: userId, createdAt: at(0), body: 'v1');
      final backend = _TestBackend(
        customSnapshot: RoomSnapshot(room: room, messages: [m1, m1]),
      );
      final caps = await backend.capabilities();
      final ctrl = RoomController(roomId: 'r1', backend: backend, capabilities: caps);
      addTearDown(() {
        ctrl.dispose();
        backend.close();
      });

      await ctrl.load();
      expect(ctrl.count, 1);
      final notifierBefore = ctrl.byId('m1')!;

      // 模拟 HostReset 重新加载快照，更新 m1 正文
      backend.customSnapshot = RoomSnapshot(
        room: room,
        messages: [m1.copyWith(body: 'v2')],
      );
      await ctrl.load();
      expect(identical(ctrl.byId('m1'), notifierBefore), isTrue);
      expect(notifierBefore.value.body, 'v2');
    });

    test('TurnProcess.changedFileCount 兼容 List 类型 files 属性并累计多步', () async {
      final backend = _TestBackend(
        customProcessPanel: const ProcessPanel(
          run: ProcessRun(turnKey: 't1', roomId: 'r1', memberId: 'astra', vendor: 'openai', state: 'done'),
          groups: [
            ProcessGroup(id: 'changes', title: '变更', count: 2),
          ],
        ),
        customSteps: {
          '': const ProcessStepPage(
            items: [
              ProcessStep(
                id: 's1',
                group: 'changes',
                kind: 'diff',
                title: '修改 2 个文件',
                status: StepStatus.done,
                attributes: {'files': ['a.dart', 'b.dart']},
              ),
              ProcessStep(
                id: 's2',
                group: 'changes',
                kind: 'diff',
                title: '修改 3 个文件',
                status: StepStatus.done,
                attributes: {'files': 3},
              ),
            ],
            total: 2,
          ),
        },
      );
      addTearDown(backend.close);
      final p = TurnProcess(backend: backend, roomId: 'r1', turnKey: 't1');
      addTearDown(p.dispose);

      await p.ensureSteps();
      expect(p.changedFileCount, 5);
    });

    test('parseAnsi 正确跳过 48;5;n 与 48;2;r;g;b 背景色扩展参数', () {
      final spans = parseAnsi('\x1b[48;5;196mhello\x1b[48;2;10;20;30m world\x1b[0m');
      final text = spans.map((s) => s.text).join();
      expect(text, 'hello world');
      // 48;5;196 和 48;2;10;20;30 的扩展参数都不应错误触发 dim(2) / fg / rgb
      for (final s in spans) {
        expect(s.dim, isFalse);
        expect(s.fg, isNull);
        expect(s.rgb, isNull);
      }
    });

    test('Member 与 MemberProfile 正确识别自定义 ACP / 非内置厂商标识', () {
      final m = Member.fromJson({
        'id': 'claude',
        'name': 'Claude',
        'vendor': 'acp:claude-code',
        'model': 'claude-sonnet-4',
      });
      expect(m.isCustomAcp, isTrue);
      expect(m.isKnownVendor, isFalse);
      expect(m.vendorLabel, 'acp:claude-code');
      expect(m.shortVendorLabel, 'ACP · claude-code');
      expect(m.runtimeLabel, 'generic acp');
      expect(m.sessionKey, 'sessionId');

      final p = MemberProfile.fromJson({
        'id': 'claude',
        'name': 'Claude',
        'vendor': 'acp:claude-code',
        'model': 'claude-sonnet-4',
      });
      expect(p.isCustomAcp, isTrue);
      expect(p.isKnownVendor, isFalse);
      expect(p.shortVendorLabel, 'ACP · claude-code');
    });

    testWidgets('QuestionCard 与 ApprovalCard 复用 State 切换新 ID 时不崩且刷新字段', (tester) async {
      final backend = MockBackend();
      final app = AppController(AppSettings());
      await tester.runAsync(() => app.connect(backend));

      final q1 = QuestionRequest(
        id: 'q1',
        roomId: 'r-retry',
        memberId: 'astra',
        turnKey: 't1',
        questions: const [QuestionField(id: 'field_a', question: '第一个问题')],
        createdAt: at(0),
      );
      final q2 = QuestionRequest(
        id: 'q2',
        roomId: 'r-retry',
        memberId: 'astra',
        turnKey: 't2',
        questions: const [QuestionField(id: 'field_b', question: '第二个问题')],
        createdAt: at(1),
      );

      final a1 = ApprovalRequest(
        id: 'a1',
        roomId: 'r-retry',
        memberId: 'astra',
        action: '执行命令 1',
        detail: 'ls',
        createdAt: at(0),
        options: const [PermissionOption(id: 'allow', label: '允许', kind: PermissionKind.allowOnce)],
      );
      final a2 = ApprovalRequest(
        id: 'a2',
        roomId: 'r-retry',
        memberId: 'astra',
        action: '执行命令 2',
        detail: 'pwd',
        createdAt: at(1),
        options: const [PermissionOption(id: 'allow', label: '允许', kind: PermissionKind.allowOnce)],
      );

      await tester.pumpWidget(AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: [
                  QuestionCard(question: q1),
                  ApprovalCard(approval: a1),
                ],
              ),
            ),
          ),
        ),
      ));
      await tester.pump();
      expect(find.textContaining('第一个问题'), findsOneWidget);
      expect(find.textContaining('执行命令 1'), findsOneWidget);

      // 不换 key 直接切换为新对象，验证 didUpdateWidget 重建控制器与状态
      await tester.pumpWidget(AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: [
                  QuestionCard(question: q2),
                  ApprovalCard(approval: a2),
                ],
              ),
            ),
          ),
        ),
      ));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('第二个问题'), findsOneWidget);
      expect(find.textContaining('执行命令 2'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => app.disconnect());
    });

    testWidgets('DiffView 保留 hunk 内 --/++ 代码行并在分栏模式稳定渲染', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const diff = '''
diff --git a/foo.sql b/foo.sql
--- a/foo.sql
+++ b/foo.sql
@@ -1,3 +1,3 @@
 SELECT 1;
--- old sql comment
+++ new line with pluses
\\ No newline at end of file
''';

      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: const Scaffold(
          body: SingleChildScrollView(
            child: DiffView(diff: diff, initialSplit: true),
          ),
        ),
      ));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('-- old sql comment'), findsOneWidget);
      expect(find.textContaining('++ new line with pluses'), findsOneWidget);
    });

    testWidgets('TurnDetail 展开 diff 变更步骤时不触发 IntrinsicHeight+LayoutBuilder 异常', (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const diffStep = ProcessStep(
        id: 'step_diff',
        group: 'changes',
        kind: 'diff',
        title: '修改 lib/a.dart',
        status: StepStatus.done,
        hasDetail: true,
        hasText: true,
        defaultCollapsed: false,
        preview: 'diff --git a/lib/a.dart b/lib/a.dart\n@@ -1,1 +1,1 @@\n-oldLine\n+newLine',
        attributes: {
          'files': [
            {
              'path': 'lib/a.dart',
              'kind': 'modify',
              'additions': 1,
              'deletions': 1,
              'diff': '@@ -1,1 +1,1 @@\n-oldLine\n+newLine',
            },
          ],
        },
      );
      final backend = _TestBackend(
        customProcessPanel: const ProcessPanel(
          run: ProcessRun(turnKey: 'turn_diff', roomId: 'r-retry', memberId: 'astra', vendor: 'openai', state: 'done'),
          groups: [ProcessGroup(id: 'changes', title: '文件变更', count: 1)],
        ),
        customSteps: {
          '': const ProcessStepPage(items: [diffStep], total: 1),
        },
        customDetail: {
          'step_diff': const ProcessDetail(
            step: diffStep,
            text: 'diff --git a/lib/a.dart b/lib/a.dart\n@@ -1,1 +1,1 @@\n-oldLine\n+newLine',
            total: 68,
          ),
        },
      );
      final app = AppController(AppSettings());
      await tester.runAsync(() => app.connect(backend));
      final caps = await tester.runAsync(() => backend.capabilities());
      final rc = RoomController(roomId: 'r-retry', backend: backend, capabilities: caps!);
      final msg = ValueNotifier(Message(
        id: 'turn_diff',
        roomId: 'r-retry',
        authorId: 'astra',
        createdAt: at(1),
        body: '已完成修改',
        processRef: const ProcessRef(turnKey: 'turn_diff'),
      ));

      await tester.pumpWidget(AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(
            body: TurnDetail(room: rc, message: msg, initialTab: 1), // 过程页
          ),
        ),
      ));
      await tester.runAsync(() => rc.process('turn_diff').ensureSteps());
      await tester.runAsync(() => rc.process('turn_diff').loadDetail(diffStep.id));
      await tester.pumpAndSettle();
      // 点击时间线中的变更步骤行展开 DiffView，验证不触发 IntrinsicHeight + LayoutBuilder 崩溃
      final header = find.textContaining('修改 a.dart');
      expect(header, findsOneWidget);
      await tester.tap(header);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(DiffView), findsWidgets);
      expect(find.textContaining('newLine'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      msg.dispose();
      rc.dispose();
      await tester.runAsync(() => app.disconnect());
    });

    testWidgets('FilePreviewSheet 表格预览对参差不齐的行与全空行不崩溃', (tester) async {
      tester.view.physicalSize = const Size(1000, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final backend = _TestBackend(
        customPreview: const FilePreviewData(
          name: 'ragged.xlsx',
          kind: 'workbook',
          mime: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
          size: 128,
          sheet: 0,
          sheets: ['Sheet1'],
          rows: [
            ['列A', '列B', '列C'],
            ['值1'],
            [],
          ],
        ),
      );
      final app = AppController(AppSettings());
      await tester.runAsync(() => app.connect(backend));

      await tester.pumpWidget(AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: const Scaffold(
            body: FilePreviewSheet(
              target: PreviewTarget.projectFile(projectId: 'p1', path: 'ragged.xlsx'),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('列A'), findsOneWidget);
      expect(find.text('列C'), findsOneWidget);
      expect(find.text('值1'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => app.disconnect());
    });
  });
}
