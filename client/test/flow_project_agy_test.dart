import 'dart:async';

import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/chat/round_block.dart' show excerpt;
import 'package:agents_client/ui/sheets/member_admin.dart';
import 'package:agents_client/ui/sheets/project_sheet.dart';
import 'package:agents_client/ui/widgets/flow_graph.dart';
import 'package:agents_client/ui/widgets/markdown_text.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(AppController app, Widget child) {
  return AppScope(
    controller: app,
    child: MaterialApp(
      theme: buildTheme(AppColors.dark),
      home: Scaffold(body: child),
    ),
  );
}

Future<void> _pumpFor(WidgetTester tester, Duration d) async {
  for (var i = 0; i < d.inMilliseconds ~/ 50; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<AppController> _connectedApp(WidgetTester tester) async {
  final app = AppController(AppSettings());
  final fut = app.connect(MockBackend());
  await _pumpFor(tester, const Duration(seconds: 3));
  await fut;
  return app;
}

Future<void> _tearDownApp(WidgetTester tester, AppController app) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  final fut = app.disconnect();
  await _pumpFor(tester, const Duration(seconds: 1));
  await fut;
}

void main() {
  testWidgets('MarkdownText 解析 :codex-file-citation 为可交互文件胶囊并净化摘要', (tester) async {
    final app = await _connectedApp(tester);

    const raw = '已生成并发布到圆桌。'
        'Markdown 源稿：:codex-file-citation{path="G:/Workshop/My Paper/1-Plane - 副本/roundtable_format_test.md" purpose="output"}'
        'PDF 样稿：:codex-file-citation{path="G:/Workshop/My Paper/1-Plane - 副本/output/pdf/roundtable_format_test.pdf" purpose="output"}。';

    final clean = excerpt(raw, max: 200);
    expect(clean, isNot(contains(':codex-file-citation')));
    expect(clean, contains('roundtable_format_test.md'));
    expect(clean, contains('roundtable_format_test.pdf'));

    await tester.pumpWidget(_host(app, const SingleChildScrollView(child: MarkdownText(raw))));
    await _pumpFor(tester, const Duration(milliseconds: 400));

    expect(find.byType(MarkdownFileChip), findsNWidgets(2));
    expect(find.text('roundtable_format_test.md'), findsOneWidget);
    expect(find.text('roundtable_format_test.pdf'), findsOneWidget);
    expect(find.text('产出'), findsNWidgets(2));
    expect(find.text('MD'), findsOneWidget);
    expect(find.text('PDF'), findsOneWidget);
    expect(find.textContaining(':codex-file-citation'), findsNothing);

    await _tearDownApp(tester, app);
  });

  test('FlowEdgeRouter 在同层跨越、换行回折和跨行跳跃场景下均自动避开中间卡片', () {
    void assertNoObstacleHit(RoutedFlowEdge routed, Map<String, Rect> rects, String from, String to) {
      final obstacles = [
        for (final entry in rects.entries)
          if (entry.key != from && entry.key != to) entry.value,
      ];
      expect(routed.points.length, greaterThanOrEqualTo(2));
      for (var i = 0; i + 1 < routed.points.length; i++) {
        for (final obs in obstacles) {
          expect(
            FlowEdgeRouter.segmentIntersectsRect(routed.points[i], routed.points[i + 1], obs),
            isFalse,
            reason: 'Segment ${routed.points[i]} -> ${routed.points[i + 1]} overlaps obstacle $obs',
          );
        }
      }
    }

    // 1. 同一行跨越中间卡片：A -> C 避开 B。
    final sameRow = {
      'A': const Rect.fromLTWH(40, 40, 260, 120),
      'B': const Rect.fromLTWH(360, 40, 260, 120),
      'C': const Rect.fromLTWH(680, 40, 260, 120),
    };
    final r1 = FlowEdgeRouter.route(fromId: 'A', toId: 'C', rects: sameRow, canvasWidth: 1000, hGap: 60, vGap: 44);
    assertNoObstacleHit(r1, sameRow, 'A', 'C');

    // 2. 跨行斜向回折：右上 card2 -> 左下 card3，避开左上 card1 与右下 card4。
    final grid = {
      'card1': const Rect.fromLTWH(40, 40, 280, 140),
      'card2': const Rect.fromLTWH(380, 40, 280, 140),
      'card3': const Rect.fromLTWH(40, 230, 280, 140),
      'card4': const Rect.fromLTWH(380, 230, 280, 140),
    };
    final r2 = FlowEdgeRouter.route(fromId: 'card2', toId: 'card3', rects: grid, canvasWidth: 720, hGap: 60, vGap: 50);
    assertNoObstacleHit(r2, grid, 'card2', 'card3');

    // 3. 跨多层直跳：root -> bottom，中间被 mid 完全挡住。
    final stacked = {
      'root': const Rect.fromLTWH(100, 20, 500, 100),
      'mid': const Rect.fromLTWH(100, 170, 500, 140),
      'bottom': const Rect.fromLTWH(100, 360, 500, 120),
    };
    final r3 = FlowEdgeRouter.route(fromId: 'root', toId: 'bottom', rects: stacked, canvasWidth: 700, hGap: 60, vGap: 50);
    assertNoObstacleHit(r3, stacked, 'root', 'bottom');

    // 4. 多端口自动分槽：扇出 3 条边按对端从左到右严格错开端口，无重叠且起止切线严格垂直。
    final fanRects = {
      'root': const Rect.fromLTWH(200, 20, 320, 90),
      'left': const Rect.fromLTWH(20, 180, 220, 100),
      'mid': const Rect.fromLTWH(260, 180, 220, 100),
      'right': const Rect.fromLTWH(500, 180, 220, 100),
    };
    const fanEdges = [
      FlowEdge('root', 'right'),
      FlowEdge('root', 'left'),
      FlowEdge('root', 'mid'),
    ];
    final ports = FlowEdgeRouter.allocatePorts(edges: fanEdges, rects: fanRects, hGap: 20);
    expect(ports[1]!.startAnchor.dx, lessThan(ports[2]!.startAnchor.dx));
    expect(ports[2]!.startAnchor.dx, lessThan(ports[0]!.startAnchor.dx));
    for (var i = 0; i < fanEdges.length; i++) {
      final routed = FlowEdgeRouter.route(
        fromId: fanEdges[i].from,
        toId: fanEdges[i].to,
        rects: fanRects,
        canvasWidth: 760,
        hGap: 20,
        vGap: 44,
        port: ports[i],
      );
      expect(routed.segments, isNotEmpty);
      // 起点控制点沿 startNormal（垂直向下），终点控制点沿 -endNormal（垂直向上），保证箭头严格垂直入卡。
      expect((routed.segments.first.c1.dx - routed.segments.first.p0.dx).abs(), lessThan(0.01));
      expect((routed.segments.last.c2.dx - routed.segments.last.p3.dx).abs(), lessThan(0.01));
      assertNoObstacleHit(routed, fanRects, fanEdges[i].from, fanEdges[i].to);
    }
  });

  testWidgets('FlowGraph 节点新增与尺寸变化时平滑过渡并干净收敛', (tester) async {
    Widget buildGraph(bool secondAdded) {
      return MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: Scaffold(
          body: SizedBox(
            width: 900,
            child: FlowGraph(
              packed: true,
              edgeColor: Colors.grey,
              labelStyle: const TextStyle(fontSize: 11, color: Colors.white),
              labelBackground: Colors.black,
              edges: [
                const FlowEdge('root', 'c1', label: '分发'),
                if (secondAdded) const FlowEdge('c1', 'c2', label: '交接 1/4'),
              ],
              children: [
                const FlowNode(
                  id: 'root',
                  level: 0,
                  shape: FlowNodeShape.wide,
                  child: SizedBox(height: 60, child: Text('Root')),
                ),
                const FlowNode(
                  id: 'c1',
                  level: 1,
                  span: 2,
                  child: SizedBox(height: 90, child: Text('Card 1')),
                ),
                if (secondAdded)
                  const FlowNode(
                    id: 'c2',
                    level: 2,
                    span: 2,
                    child: SizedBox(height: 90, child: Text('Card 2')),
                  ),
              ],
            ),
          ),
        ),
      );
    }

    await tester.pumpWidget(buildGraph(false));
    await tester.pumpAndSettle();
    final render = tester.allRenderObjects.whereType<RenderFlowGraph>().first;
    final c1Before = render.nodeRects['c1']!;

    await tester.pumpWidget(buildGraph(true));
    // 验证 FlowGraph 内部 Ticker 在平滑过渡后自动停止，pumpAndSettle 干净收敛！
    await tester.pumpAndSettle();
    final c1After = render.nodeRects['c1']!;
    expect(c1After.left, closeTo(c1Before.left, 0.5));
    expect(c1After.width, closeTo(c1Before.width, 0.5));
    expect(render.nodeRects['c2'], isNotNull);
  });

  testWidgets('打开/新建项目弹层：支持标签平滑切换、实时路径预览与创建项目', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final app = await _connectedApp(tester);

    await tester.pumpWidget(
      _host(
        app,
        Builder(
          builder: (ctx) => Center(
            child: FilledButton(
              onPressed: () => unawaited(showProjectSheet(ctx, initialTab: ProjectSheetTab.open)),
              child: const Text('打开项目页'),
            ),
          ),
        ),
      ),
    );
    await _pumpFor(tester, const Duration(milliseconds: 300));

    await tester.tap(find.text('打开项目页'));
    await _pumpFor(tester, const Duration(milliseconds: 600));
    expect(find.text('打开主机目录'), findsOneWidget);
    expect(find.textContaining('已接入项目'), findsOneWidget);

    // 切到“新建项目”
    await tester.tap(find.text('新建项目'));
    await _pumpFor(tester, const Duration(milliseconds: 600));
    expect(find.text('项目基本信息'), findsOneWidget);
    expect(find.text('允许在非空目录原地初始化'), findsOneWidget);

    // 输入新项目名并验证实时路径预览
    await tester.enterText(find.byType(TextField).first, 'aurora-demo');
    await _pumpFor(tester, const Duration(milliseconds: 300));
    expect(find.textContaining('aurora-demo'), findsWidgets);

    // 点击“创建并进入项目”
    await tester.tap(find.text('创建并进入项目'));
    await _pumpFor(tester, const Duration(milliseconds: 800));

    expect(app.project?.name, 'aurora-demo');
    expect(app.project?.git.branch, 'main');

    await _tearDownApp(tester, app);
  });

  testWidgets('Agy 成员单页权限设置：5 档人话选择吸收 Turbo，主界面不暴露 CLI 标志', (tester) async {
    tester.view.physicalSize = const Size(1280, 880);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final app = await _connectedApp(tester);

    await tester.pumpWidget(
      _host(
        app,
        Builder(
          builder: (ctx) => Center(
            child: FilledButton(
              onPressed: () => unawaited(showAgentSettingsSheet(ctx, 'carbon')),
              child: const Text('打开 Agy 设置'),
            ),
          ),
        ),
      ),
    );
    await _pumpFor(tester, const Duration(milliseconds: 300));

    await tester.tap(find.text('打开 Agy 设置'));
    await _pumpFor(tester, const Duration(milliseconds: 800));

    // 主界面展示 5 档人话权限，不暴露原始 CLI 参数
    expect(find.text('本桌权限档位'), findsOneWidget);
    expect(find.text('只读'), findsWidgets);
    expect(find.text('可改项目，先问我'), findsOneWidget);
    expect(find.text('可改项目，常用命令自动放行'), findsWidgets);
    expect(find.text('放手做'), findsOneWidget);
    expect(find.text('完全访问'), findsOneWidget);
    expect(find.textContaining('--dangerously-skip-permissions'), findsNothing);

    // 选择「放手做」（Agy 自动映射 Turbo）并经统一差异确认保存
    await tester.tap(find.text('放手做'));
    await _pumpFor(tester, const Duration(milliseconds: 300));
    expect(find.text('待保存改动 1 项'), findsOneWidget);

    await tester.tap(find.text('保存'));
    await _pumpFor(tester, const Duration(milliseconds: 400));
    expect(find.text('确认保存成员配置'), findsOneWidget);
    await tester.tap(find.text('确认保存'));
    await _pumpFor(tester, const Duration(milliseconds: 800));

    final saved = app.agentSettingsOf(app.roomId!, 'carbon');
    expect(saved?.effectivePermissionPreset, 'handsOff');
    expect(saved?.agyTurbo, isTrue);
    expect(saved?.effectiveAgyTurbo, isTrue);

    await _tearDownApp(tester, app);
  });
}
