import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/events.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/process_parse.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/state/turn_process.dart';
import 'package:agents_client/ui/chat/flow_view.dart';
import 'package:agents_client/ui/context/board_tab.dart';
import 'package:agents_client/ui/process/process_views.dart';
import 'package:agents_client/ui/process/turn_detail.dart';
import 'package:agents_client/ui/widgets/flow_graph.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// AgentsHost 0.6/0.7 前端适配验证：
/// * GET /api/v1/capabilities 与 projects.sharedWrites（去除单写锁 UI，保留旧宿主兼容）
/// * ProcessRef.summary 驱动的零额外 REST 流程卡与实时更新
/// * 重复成员对交接边的精确编号匹配
/// * 长日志 Unicode 码点游标（endOffset）+ textGeneration + 409 step_text_changed 自动重置
/// * 0.7 去重文件证据（/process/files）+ 409 turn_file_changed 恢复 + sourceMessage 回退
/// * Codex/Agy 用量口径（output 已含 reasoning，缓存读写，缺失字段不渲染为 0）
class _CountingBackend extends MockBackend {
  _CountingBackend({this.customCaps, this.simulateTextRewrite = false, this.simulateFileChanged = false});

  final HostCapabilities? customCaps;
  final bool simulateTextRewrite;
  final bool simulateFileChanged;

  int processStepsCalls = 0;
  int detailCalls = 0;
  int filePatchCalls = 0;
  bool _rewrittenOnce = false;
  bool _fileChangedOnce = false;
  int _fileVer = 1;

  @override
  Future<HostInfo> connect({void Function(ConnectStep step)? onStep}) async =>
      const HostInfo(name: '测试主机', version: '0.7.0');

  @override
  Future<int> ping() async => 5;

  @override
  Future<HostCapabilities> capabilities() async => customCaps ?? await super.capabilities();

  @override
  Future<ProcessStepPage> processSteps(
    String roomId,
    String turnKey, {
    String? group,
    int offset = 0,
    int limit = 200,
    String? fileFormat,
  }) {
    processStepsCalls++;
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
    detailCalls++;
    if (simulateTextRewrite && stepId == 'step_tool_emoji') {
      if (offset == 0 && !_rewrittenOnce) {
        // 首段含 emoji（UTF-16 占 2 个 code unit，Unicode 仅 1 个码点）：测试 endOffset。
        return const ProcessDetail(
          step: ProcessStep(
            id: 'step_tool_emoji',
            group: 'tools',
            kind: 'tool',
            title: 'emoji-log',
            status: StepStatus.running,
            hasText: true,
            detailLength: 6,
          ),
          text: '🚀AB',
          offset: 0,
          endOffset: 3,
          total: 6,
          nextOffset: 3,
          textGeneration: 1,
        );
      }
      if (offset == 3 && generation == 1 && !_rewrittenOnce) {
        _rewrittenOnce = true;
        throw const BackendException('步骤正文已被重写', status: 409, code: 'step_text_changed');
      }
      return const ProcessDetail(
        step: ProcessStep(
          id: 'step_tool_emoji',
          group: 'tools',
          kind: 'tool',
          title: 'emoji-log',
          status: StepStatus.done,
          hasText: true,
          detailLength: 7,
        ),
        text: '🚀NEW_OK',
        offset: 0,
        endOffset: 7,
        total: 7,
        textGeneration: 2,
      );
    }
    return super.processDetail(roomId, turnKey, stepId, offset: offset, limit: limit, generation: generation);
  }

  @override
  Future<TurnFilesPage> processFiles(String roomId, String turnKey, {int offset = 0, int limit = 50}) async {
    if (simulateFileChanged && turnKey == 't-file-conflict') {
      return TurnFilesPage(
        items: [
          TurnFileEvidence(
            id: 'f1',
            path: 'src/renamed.py',
            oldPath: 'src/old.py',
            operations: const ['rename', 'edit'],
            changed: true,
            basis: 'diff',
            additions: 4,
            deletions: 1,
            statsComplete: true,
            patchVersion: _fileVer,
            patchLength: 24,
          ),
          const TurnFileEvidence(
            id: 'f2',
            path: 'src/proposed.py',
            operations: ['edit'],
            changed: false,
            proposed: true,
            basis: 'proposal',
            statsComplete: false,
            patchVersion: 1,
            patchLength: 0,
          ),
        ],
        changedCount: 1,
        proposedCount: 1,
        total: 2,
      );
    }
    return super.processFiles(roomId, turnKey, offset: offset, limit: limit);
  }

  @override
  Future<TurnFilePatchPage> processFilePatch(
    String roomId,
    String turnKey,
    String fileId, {
    int offset = 0,
    int limit = 4096,
    int? version,
  }) async {
    filePatchCalls++;
    if (simulateFileChanged && turnKey == 't-file-conflict') {
      if (!_fileChangedOnce && version == 1) {
        _fileChangedOnce = true;
        _fileVer = 2;
        throw const BackendException('文件差异版本已过期', status: 409, code: 'turn_file_changed');
      }
      return TurnFilePatchPage(
        file: TurnFileEvidence(
          id: 'f1',
          path: 'src/renamed.py',
          oldPath: 'src/old.py',
          changed: true,
          patchVersion: _fileVer,
          patchLength: 24,
        ),
        text: '@@ -1 +1 @@\n-old\n+new\n',
        offset: 0,
        endOffset: 24,
        total: 24,
      );
    }
    return super.processFilePatch(roomId, turnKey, fileId, offset: offset, limit: limit, version: version);
  }
}

void main() {
  test('MessagePatched 解析 0.7 patch 嵌套与旧版平铺格式', () {
    final e1 = BackendEvent.fromJson({
      'type': 'message.updated',
      'data': {
        'roomId': 'r1',
        'messageId': 'm1',
        'patch': {
          'state': 'done',
          'body': '最终回复',
          'processRef': {
            'turnKey': 't1',
            'summary': {
              'state': 'done',
              'revision': 5,
              'counts': {'tools': 2, 'filesChanged': 1},
            },
          },
        },
      },
    })! as MessagePatched;
    expect(e1.state, MessageState.done);
    expect(e1.body, '最终回复');
    expect(e1.processRef?.summary?.counts.tools, 2);
    expect(e1.processRef?.summary?.counts.filesChanged, 1);

    final e2 = BackendEvent.fromJson({
      'type': 'message.updated',
      'data': {'roomId': 'r1', 'messageId': 'm2', 'state': 'cancelled'},
    })! as MessagePatched;
    expect(e2.state, MessageState.cancelled);
  });

  test('TurnProcess 使用 Unicode endOffset 与 textGeneration 并在 409 step_text_changed 时自动重置', () async {
    final backend = _CountingBackend(simulateTextRewrite: true);
    final caps = await backend.capabilities();
    final proc = TurnProcess(backend: backend, roomId: 'r-retry', turnKey: 'm2', capabilities: caps);

    // 首次读取：含 emoji 🚀，UTF-16 length 为 4 但 endOffset 为 3。
    await proc.loadDetail('step_tool_emoji');
    expect(proc.details['step_tool_emoji']?.text, '🚀AB');
    expect(proc.details['step_tool_emoji']?.resumeOffset, 3);
    expect(proc.details['step_tool_emoji']?.textGeneration, 1);

    // 续读：后端返回 409 step_text_changed -> 自动清空并从 offset=0 拉回第 2 代全文。
    await proc.loadDetail('step_tool_emoji', more: true);
    expect(proc.details['step_tool_emoji']?.text, '🚀NEW_OK');
    expect(proc.details['step_tool_emoji']?.textGeneration, 2);
    expect(backend.detailCalls, 3);

    proc.dispose();
    await backend.close();
  });

  test('TurnProcess 去重文件证据与 409 turn_file_changed 自动刷新重试', () async {
    final backend = _CountingBackend(simulateFileChanged: true);
    final caps = await backend.capabilities();
    final proc = TurnProcess(backend: backend, roomId: 'r-retry', turnKey: 't-file-conflict', capabilities: caps);

    await proc.loadFiles();
    expect(proc.fileEvidence?.changedCount, 1);
    expect(proc.fileEvidence?.proposedCount, 1);
    final f1 = proc.fileEvidence!.items.first;
    expect(f1.oldPath, 'src/old.py');

    // 首次请求 version=1 触发 409 -> 自动重拉文件清单拿到 version=2 并重拉 patch。
    await proc.loadFilePatch(f1);
    expect(proc.filePatches['f1']?.text, contains('+new'));
    expect(proc.filePatches['f1']?.file.patchVersion, 2);
    expect(backend.filePatchCalls, 2);

    proc.dispose();
    await backend.close();
  });

  testWidgets('TurnUsage / UsageDetail：Codex output 已含 reasoning 不重复相加，缺失字段不渲染 0', (tester) async {
    final u = TurnUsage.fromSummary(const {
      'inputTokens': 1000,
      'cachedReadTokens': 400,
      'cachedWriteTokens': 120,
      'outputTokens': 200,
      'reasoningOutputTokens': 60,
    });
    // 1000 + 200 = 1200（不是 1260）
    expect(u.tokens, 1200);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: Scaffold(body: UsageDetail(usage: u)),
      ),
    );
    expect(find.textContaining('200（含推理 60）'), findsOneWidget);
    expect(find.textContaining('缓存读取'), findsOneWidget);
    expect(find.textContaining('缓存写入'), findsOneWidget);
    expect(find.textContaining('上下文'), findsNothing);
  });

  Future<void> pumpFor(WidgetTester tester, Duration d) async {
    for (var i = 0; i < d.inMilliseconds ~/ 50; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('projects.sharedWrites：新主机显示「并行可写」隐藏写锁，旧主机提示升级', (tester) async {
    // 1. 新主机（支持 projects.sharedWrites）
    final modernBackend = _CountingBackend();
    final app1 = AppController(AppSettings());
    await app1.connect(modernBackend);
    await tester.pumpWidget(
      AppScope(
        controller: app1,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(body: BoardTab(room: app1.roomController!, onJump: (_) {})),
        ),
      ),
    );
    await pumpFor(tester, const Duration(milliseconds: 800));
    expect(app1.sharedWrites, isTrue);
    expect(find.text('并行可写'), findsOneWidget);
    expect(find.textContaining('写锁'), findsNothing);
    await app1.disconnect();
    await pumpFor(tester, const Duration(seconds: 1));

    // 2. 旧主机（capabilities 为空）
    final legacyBackend = _CountingBackend(customCaps: const HostCapabilities());
    final app2 = AppController(AppSettings());
    await app2.connect(legacyBackend);
    await tester.pumpWidget(
      AppScope(
        controller: app2,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(body: BoardTab(room: app2.roomController!, onJump: (_) {})),
        ),
      ),
    );
    await pumpFor(tester, const Duration(milliseconds: 800));
    expect(app2.sharedWrites, isFalse);
    expect(find.text('并行可写'), findsNothing);
    expect(find.text('宿主版本过旧，请升级'), findsOneWidget);
    expect(find.textContaining('写锁'), findsNothing);
    await app2.disconnect();
    await pumpFor(tester, const Duration(seconds: 1));
  });

  testWidgets('FlowCard 消费 ProcessRef.summary 零额外 processSteps 请求，且重复成员对交接边编号精确', (tester) async {
    final backend = _CountingBackend();
    final app = AppController(AppSettings());
    await app.connect(backend);
    final caps = await backend.capabilities();
    final room = RoomController(roomId: 'r-test', backend: backend, capabilities: caps);
    final now = DateTime.now();

    final summary1 = ProcessSummary(
      state: 'done',
      revision: 3,
      durationMs: 4200,
      counts: const ProcessActivityCounts(tools: 2, filesChanged: 1),
      usage: const {'inputTokens': 5000, 'outputTokens': 300, 'reasoningOutputTokens': 80, 'totalTokens': 5300},
      recentSteps: const [
        ProcessRecentStep(stepId: 's1', group: 'tools', kind: 'tool', title: 'pytest -q', status: StepStatus.done),
      ],
    );

    final mRoot = ValueNotifier(Message(id: 'u1', roomId: 'r-test', authorId: userId, createdAt: now, body: '多轮互评', meta: const {'mode': 'relay'}));
    final m1 = ValueNotifier(Message(id: 'a1', roomId: 'r-test', authorId: 'astra', replyToId: 'u1', createdAt: now, body: '第1稿', processRef: ProcessRef(turnKey: 'a1', summary: summary1)));
    final m2 = ValueNotifier(Message(id: 'c1', roomId: 'r-test', authorId: 'carbon', replyToId: 'a1', createdAt: now, body: '复核1', processRef: ProcessRef(turnKey: 'c1', summary: summary1)));
    final m3 = ValueNotifier(Message(id: 'a2', roomId: 'r-test', authorId: 'astra', replyToId: 'c1', createdAt: now, body: '第2稿', processRef: ProcessRef(turnKey: 'a2', summary: summary1)));
    final m4 = ValueNotifier(Message(id: 'c2', roomId: 'r-test', authorId: 'carbon', replyToId: 'a2', createdAt: now, body: '复核2', processRef: ProcessRef(turnKey: 'c2', summary: summary1)));

    final e1 = ValueNotifier(Message(id: 'ev1', roomId: 'r-test', authorId: systemId, kind: MessageKind.event, createdAt: now, body: 'h1', meta: const {'type': 'handoff', 'from': 'astra', 'to': 'carbon', 'fromMessageId': 'a1', 'toMessageId': 'c1', 'n': 1, 'limit': 6}));
    final e2 = ValueNotifier(Message(id: 'ev2', roomId: 'r-test', authorId: systemId, kind: MessageKind.event, createdAt: now, body: 'h2', meta: const {'type': 'handoff', 'from': 'carbon', 'to': 'astra', 'fromMessageId': 'c1', 'toMessageId': 'a2', 'n': 2, 'limit': 6}));
    final e3 = ValueNotifier(Message(id: 'ev3', roomId: 'r-test', authorId: systemId, kind: MessageKind.event, createdAt: now, body: 'h3', meta: const {'type': 'handoff', 'from': 'astra', 'to': 'carbon', 'fromMessageId': 'a2', 'toMessageId': 'c2', 'n': 3, 'limit': 6}));

    final round = TimelineRound(id: 'u1', root: mRoot, start: now)
      ..items.addAll([m1, e1, m2, e2, m3, e3, m4]);

    backend.processStepsCalls = 0;
    await tester.pumpWidget(
      AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(
            body: SingleChildScrollView(
              child: FlowRound(
                room: room,
                round: round,
                collapsed: false,
                compact: false,
                keyFor: (_) => GlobalKey(),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));

    // 4 张带 summary 的卡片都未发起 processSteps 请求！
    expect(backend.processStepsCalls, 0);
    expect(find.textContaining('5.3k tokens'), findsWidgets);
    expect(find.textContaining('2 工具'), findsWidgets);

    // Astra -> Carbon 出现了两次，分别准确显示 交接 1 与 交接 3（不再显示上限）！
    final graph = tester.widget<FlowGraph>(find.byType(FlowGraph));
    final edgeLabels = [for (final e in graph.edges) ?e.label];
    expect(edgeLabels, containsAll(['交接 1', '交接 2', '交接 3']));
    expect(edgeLabels.where((l) => l.contains('/')), isEmpty);

    room.dispose();
    await app.disconnect();
    await pumpFor(tester, const Duration(seconds: 1));
  });

  testWidgets('TurnDetail 在本地缺触发消息时回退显示 panel.sourceMessage 并标注截断', (tester) async {
    final backend = _CountingBackend();
    final app = AppController(AppSettings());
    await app.connect(backend);
    final room = RoomController(roomId: 'r-retry', backend: backend, capabilities: await backend.capabilities());

    // 本地房间未加载 m1，但 processPanel 会返回 sourceMessage。
    final msg = ValueNotifier(Message(
      id: 'm2',
      roomId: 'r-retry',
      authorId: 'astra',
      replyToId: 'm1',
      createdAt: DateTime.now(),
      body: '回答正文',
      processRef: const ProcessRef(turnKey: 'm2'),
    ));

    await tester.pumpWidget(
      AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(body: TurnDetail(room: room, message: msg, standalone: true)),
        ),
      ),
    );
    await pumpFor(tester, const Duration(milliseconds: 800));

    // 默认的「往来」页也用 panel.sourceMessage 补上触发消息。
    expect(find.textContaining('先拟重试方案'), findsOneWidget);
    expect(find.textContaining('来自 你'), findsOneWidget);
    await tester.tap(find.byWidgetPredicate((w) => w is Text && (w.data?.startsWith('过程') ?? false)).first);
    await pumpFor(tester, const Duration(milliseconds: 400));
    expect(find.textContaining('先拟重试方案'), findsOneWidget);
    expect(find.textContaining('收到的指令 · 来自 你'), findsOneWidget);

    room.dispose();
    await app.disconnect();
    await pumpFor(tester, const Duration(seconds: 1));
  });
}
