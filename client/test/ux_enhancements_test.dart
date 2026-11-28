import 'package:agents_client/core/file_links.dart';
import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/chat/chat_nav_rail.dart';
import 'package:agents_client/ui/chat/chat_view.dart';
import 'package:agents_client/ui/chat/flow_view.dart';
import 'package:agents_client/ui/chat/round_scribe_card.dart';
import 'package:agents_client/ui/context/approval_card.dart';
import 'package:agents_client/ui/process/process_views.dart';
import 'package:agents_client/ui/process/turn_detail.dart';
import 'package:agents_client/ui/sheets/file_preview_sheet.dart';
import 'package:agents_client/ui/widgets/markdown_text.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _TestBackend extends MockBackend {
  _TestBackend({this.remoteNoReveal = false});

  final bool remoteNoReveal;
  final List<(String memberId, String? roomId, String? turnKey)> cancelled = [];

  @override
  bool get isDemo => !remoteNoReveal;

  @override
  Future<HostInfo> connect({void Function(ConnectStep step)? onStep}) async =>
      const HostInfo(name: '测试主机', version: '0.8.0');

  @override
  Future<int> ping() async => 6;

  @override
  Future<HostCapabilities> capabilities() async => remoteNoReveal
      ? const HostCapabilities(features: {'projects.sharedWrites', 'artifacts.preview'}, localClient: false)
      : await super.capabilities();

  @override
  Future<void> cancelTurn(String memberId, {String? roomId, String? turnKey}) async {
    cancelled.add((memberId, roomId, turnKey));
    await super.cancelTurn(memberId, roomId: roomId, turnKey: turnKey);
  }
}

void main() {
  Future<void> pumpFor(WidgetTester tester, Duration d) async {
    for (var i = 0; i < d.inMilliseconds ~/ 50; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  test('stepArgumentEntries 提取 MCP arguments 与 commandActions', () {
    const step = ProcessStep(
      id: 's1',
      group: 'tools',
      kind: 'tool',
      title: 'minutes_append',
      status: StepStatus.done,
      attributes: {
        'server': 'roundtable',
        'tool': 'minutes_append',
        'arguments': {'title': '交接纪要', 'to': 'carbon'},
        'commandActions': [
          {'type': 'read', 'path': 'src/sync/retry.py'},
        ],
      },
    );
    final entries = stepArgumentEntries(step);
    final map = {for (final e in entries) e.$1: e.$2};
    expect(map['MCP 工具'], 'roundtable · minutes_append');
    expect(map['标题'], '交接纪要');
    expect(map['目标成员'], 'carbon');
    expect(map['识别动作'], '读 src/sync/retry.py');

    // 后端 0.8 将 arguments 序列化为受限 JSON 字符串，同时产生 kind=roundtableAction。
    const rtStep = ProcessStep(
      id: 's2',
      group: 'tools',
      kind: 'roundtableAction',
      title: '撰写纪要',
      status: StepStatus.done,
      attributes: {
        'server': 'roundtable',
        'tool': 'minutes_append',
        'arguments': '{"title":"交付记录","to":["sol"],"milestoneId":"ms-1"}',
        'resultSummary': '已写入纪要 ms-1',
      },
    );
    final rtMap = {for (final e in stepArgumentEntries(rtStep)) e.$1: e.$2};
    expect(rtMap['MCP 工具'], 'roundtable · minutes_append');
    expect(rtMap['标题'], '交付记录');
    expect(rtMap['目标成员'], 'sol');
    expect(rtMap['里程碑'], 'ms-1');
    expect(rtMap['结果摘要'], '已写入纪要 ms-1');
  });

  testWidgets('长审批内容默认折叠并支持一键展开/收起，短审批不折叠', (tester) async {
    final backend = _TestBackend();
    final app = AppController(AppSettings());
    await app.connect(backend);
    final now = DateTime.now();

    final longApproval = ApprovalRequest(
      id: 'ap-long',
      roomId: 'r-retry',
      memberId: 'sol',
      action: '执行命令',
      detail: 'python -c "import os"\nline2 --very-long-arg\nline3 --more-flags\nline4 --final-line\nline5 --tail',
      reason: '需要连续执行多行校验脚本并核对本地数据库表结构，确保每次写入都带有唯一 request_id 且没有遗漏任何边界用例。' * 2,
      createdAt: now,
      options: const [PermissionOption(id: 'allow_once', label: '允许一次', kind: PermissionKind.allowOnce)],
    );
    final shortApproval = ApprovalRequest(
      id: 'ap-short',
      roomId: 'r-retry',
      memberId: 'sol',
      action: '执行命令',
      detail: 'pytest -q tests/test_retry.py',
      createdAt: now,
      options: const [PermissionOption(id: 'allow_once', label: '允许一次', kind: PermissionKind.allowOnce)],
    );

    await tester.pumpWidget(
      AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: [
                  ApprovalCard(approval: longApproval),
                  const SizedBox(height: 12),
                  ApprovalCard(approval: shortApproval),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await pumpFor(tester, const Duration(milliseconds: 300));

    // 长审批默认折叠（detail 与 reason 都出现展开按钮）；短审批无展开按钮。
    expect(find.textContaining('展开完整审批内容（5 行'), findsOneWidget);
    await tester.tap(find.textContaining('展开完整审批内容（5 行'));
    await pumpFor(tester, const Duration(milliseconds: 300));
    expect(find.text('收起内容'), findsOneWidget);
    await tester.tap(find.text('收起内容'));
    await pumpFor(tester, const Duration(milliseconds: 300));
    expect(find.textContaining('展开完整审批内容（5 行'), findsOneWidget);

    await app.disconnect();
    await pumpFor(tester, const Duration(seconds: 1));
  });

  testWidgets('FlowCard 精细状态（撰写纪要中 / 收到 XX 任务 / 交付给 YY 中）与单卡停止任务按钮', (tester) async {
    final backend = _TestBackend();
    final app = AppController(AppSettings());
    await app.connect(backend);
    final room = RoomController(roomId: 'r-retry', backend: backend, capabilities: await backend.capabilities());
    final now = DateTime.now();

    final msg = ValueNotifier(Message(
      id: 'm-live-1',
      roomId: 'r-retry',
      authorId: 'astra',
      to: const ['carbon'],
      replyToId: 'm1',
      createdAt: now,
      state: MessageState.streaming,
      processRef: const ProcessRef(
        turnKey: 'm-live-1',
        summary: ProcessSummary(
          state: 'running',
          revision: 2,
          sourceAuthorId: 'user',
          targetMemberIds: ['carbon'],
          phase: TurnPhase(
            code: 'writing_minutes',
            label: '撰写纪要中',
            fromMemberId: 'user',
            toMemberIds: ['carbon'],
            target: 'minutes_append',
          ),
        ),
      ),
    ));

    await tester.pumpWidget(
      AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(
            body: Center(
              child: SizedBox(width: 420, child: FlowCard(room: room, message: msg)),
            ),
          ),
        ),
      ),
    );
    await pumpFor(tester, const Duration(milliseconds: 400));

    expect(find.text('撰写纪要中'), findsOneWidget);
    expect(find.text('收到 你 任务'), findsOneWidget);
    expect(find.text('交付给 Carbon 中'), findsOneWidget);
    expect(find.text('停止'), findsOneWidget);

    await tester.tap(find.text('停止'));
    await pumpFor(tester, const Duration(milliseconds: 400));
    expect(backend.cancelled, [('astra', 'r-retry', 'm-live-1')]);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    room.dispose();
    await app.disconnect();
    await pumpFor(tester, const Duration(seconds: 1));
  });

  testWidgets('TurnDetail 跟随最新开关 + 停止任务按钮 + 文件预览（本机显示打开所在位置，远程隐藏）', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // 1. 本机连接：FilePreviewSheet 显示「下载」与「打开所在位置」
    final localBackend = _TestBackend(remoteNoReveal: false);
    final appLocal = AppController(AppSettings());
    await appLocal.connect(localBackend);
    expect(appLocal.canRevealLocalFiles, isTrue);

    await tester.pumpWidget(
      AppScope(
        controller: appLocal,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: const Scaffold(
            body: FilePreviewSheet(
              target: PreviewTarget.projectFile(projectId: 'p-sync', path: 'src/sync/retry.py'),
            ),
          ),
        ),
      ),
    );
    await pumpFor(tester, const Duration(milliseconds: 500));
    expect(find.text('retry.py'), findsOneWidget);
    expect(find.text('下载'), findsOneWidget);
    expect(find.text('打开所在位置'), findsOneWidget);
    expect(find.textContaining('send_with_retry'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await appLocal.disconnect();
    await pumpFor(tester, const Duration(seconds: 1));

    // 2. 远程连接：FilePreviewSheet 保留「下载」，隐藏「打开所在位置」
    final remoteBackend = _TestBackend(remoteNoReveal: true);
    final appRemote = AppController(AppSettings());
    await appRemote.connect(remoteBackend);
    expect(appRemote.canRevealLocalFiles, isFalse);

    await tester.pumpWidget(
      AppScope(
        controller: appRemote,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: const Scaffold(
            body: FilePreviewSheet(
              target: PreviewTarget.projectFile(projectId: 'p-sync', path: 'src/sync/retry.py'),
            ),
          ),
        ),
      ),
    );
    await pumpFor(tester, const Duration(milliseconds: 500));
    expect(find.text('下载'), findsOneWidget);
    expect(find.text('打开所在位置'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    // 3. TurnDetail 里的「跟随最新」开关可切换
    final room = RoomController(roomId: 'r-retry', backend: remoteBackend, capabilities: await remoteBackend.capabilities());
    final msg = ValueNotifier(Message(
      id: 'm2',
      roomId: 'r-retry',
      authorId: 'astra',
      replyToId: 'm1',
      to: const ['carbon'],
      createdAt: DateTime.now(),
      body: '测试正文',
      processRef: const ProcessRef(turnKey: 'm2'),
    ));
    await tester.pumpWidget(
      AppScope(
        controller: appRemote,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(body: TurnDetail(room: room, message: msg, standalone: true)),
        ),
      ),
    );
    await pumpFor(tester, const Duration(milliseconds: 600));
    expect(find.text('跟随最新'), findsOneWidget);
    await tester.tap(find.text('跟随最新'));
    await pumpFor(tester, const Duration(milliseconds: 400));
    expect(find.text('已交付 Carbon'), findsWidgets);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    room.dispose();
    await appRemote.disconnect();
    await pumpFor(tester, const Duration(seconds: 1));
  });

  test('resolveFileRef 将 Windows 绝对路径（忽略盘符大小写、空格与中文）归一化为项目相对 POSIX 路径', () async {
    final backend = _TestBackend();
    final app = AppController(AppSettings());
    await app.connect(backend);
    app.registerProject(const Project(
      id: 'p-paper',
      name: '1-Plane',
      path: r'g:\Workshop\My Paper\1-Plane - 副本',
      rooms: [],
    ));

    final png = resolveFileRef(
      app,
      rawPath: 'G:/Workshop/My Paper/1-Plane - 副本/tmp/roundtable-sol-qa-52e1f82030d647e9a7a9a9642c07b67c.png',
      preferredProjectId: 'p-paper',
    );
    expect(png.projectId, 'p-paper');
    expect(png.relativePath, 'tmp/roundtable-sol-qa-52e1f82030d647e9a7a9a9642c07b67c.png');
    expect(png.hasProjectFile, isTrue);

    final pdf = resolveFileRef(
      app,
      rawPath: '<G:/Workshop/My Paper/1-Plane - 副本/output/pdf/roundtable_format_test_sol.pdf>',
      label: 'PDF《雨后庭院观测记录》',
      preferredProjectId: 'p-paper',
    );
    expect(pdf.projectId, 'p-paper');
    expect(pdf.relativePath, 'output/pdf/roundtable_format_test_sol.pdf');
    expect(fileVisualOf(pdf.fileName).badge, 'PDF');

    await app.disconnect();
  });

  testWidgets('Markdown 解析 Codex 尖括号文件路径为带类别图标的胶囊，支持左键预览与右键菜单', (tester) async {
    tester.view.physicalSize = const Size(1280, 840);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final backend = _TestBackend();
    final app = AppController(AppSettings());
    await app.connect(backend);
    app.registerProject(const Project(
      id: 'p-paper',
      name: '1-Plane',
      path: r'g:\Workshop\My Paper\1-Plane - 副本',
      rooms: [],
    ));

    const codexReply = '这次成功了。我（Sol）用现有的 Markdown 测试稿生成了单页 PDF，两份文件都已发布到圆桌测试事项，附件预览均可读取。'
        '•[PDF《雨后庭院观测记录》](<G:/Workshop/My Paper/1-Plane - 副本/output/pdf/roundtable_format_test_sol.pdf>)'
        '•[Markdown 源文件](<G:/Workshop/My Paper/1-Plane - 副本/roundtable_format_test.md>)'
        '我核对了 PDF 页面，中文、表格、任务清单和代码块均正常显示。';

    await tester.pumpWidget(
      AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: const Scaffold(
            body: Padding(
              padding: EdgeInsets.all(20),
              child: MarkdownText(codexReply),
            ),
          ),
        ),
      ),
    );
    await pumpFor(tester, const Duration(milliseconds: 300));

    expect(find.byType(MarkdownFileChip), findsNWidgets(2));
    expect(find.text('PDF《雨后庭院观测记录》'), findsOneWidget);
    expect(find.text('PDF'), findsOneWidget);
    expect(find.text('Markdown 源文件'), findsOneWidget);
    expect(find.text('MD'), findsOneWidget);

    // 右键文件胶囊弹出上下文菜单（预览、下载、打开所在位置、复制路径、复制文件名）。
    await tester.tap(find.text('PDF《雨后庭院观测记录》'), buttons: kSecondaryMouseButton);
    await pumpFor(tester, const Duration(milliseconds: 350));
    expect(find.text('预览文件'), findsOneWidget);
    expect(find.text('下载 / 另存为'), findsOneWidget);
    expect(find.text('打开所在位置'), findsOneWidget);
    expect(find.text('复制路径'), findsOneWidget);
    expect(find.text('复制文件名'), findsOneWidget);

    // 关闭右键菜单后，左键点击胶囊直接弹出 FilePreviewSheet（且路径已正确转为相对 POSIX 路径，不报错）。
    await tester.tapAt(const Offset(10, 10));
    await pumpFor(tester, const Duration(milliseconds: 300));
    await tester.tap(find.text('Markdown 源文件'));
    await pumpFor(tester, const Duration(milliseconds: 500));
    expect(find.byType(FilePreviewSheet), findsOneWidget);
    expect(find.textContaining('请传入项目相对路径'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await app.disconnect();
    await pumpFor(tester, const Duration(seconds: 1));
  });

  testWidgets('轻量书记员记录展示在用户消息节点右侧 + 聊天页右侧浮动导航条（对话/流程双视图）', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final backend = _TestBackend();
    final app = AppController(AppSettings());
    await app.connect(backend);
    final room = app.roomController!;

    await tester.pumpWidget(
      AppScope(
        controller: app,
        child: MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(body: ChatView(room: room, compact: false)),
        ),
      ),
    );
    await pumpFor(tester, const Duration(milliseconds: 700));

    // 对话视图：右侧浮动导航条与用户消息右侧的「书记记录」随行卡均可见。
    expect(find.byType(ChatNavRail), findsOneWidget);
    expect(find.byType(RoundScribeCard), findsOneWidget);
    expect(find.text('书记记录'), findsOneWidget);

    // 悬停到右侧导航条，触发弹簧展开并显示「轮次导航」和 R01。
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: Offset.zero);
    addTearDown(gesture.removePointer);
    await gesture.moveTo(tester.getCenter(find.byType(ChatNavRail)));
    await pumpFor(tester, const Duration(milliseconds: 600));
    expect(find.text('轮次导航'), findsOneWidget);
    expect(find.text('R01'), findsOneWidget);

    // 切换到流程视图：同样展示用户消息右侧的「书记记录」与右侧导航条。
    app.settings.chatLayout = ChatLayout.flow;
    await pumpFor(tester, const Duration(milliseconds: 700));
    expect(find.byType(ChatNavRail), findsOneWidget);
    expect(find.byType(RoundScribeCard), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await app.disconnect();
    await pumpFor(tester, const Duration(seconds: 1));
  });
}
