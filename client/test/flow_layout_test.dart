import 'package:agents_client/core/theme.dart';
import 'package:agents_client/ui/widgets/flow_graph.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 回合流程 / 指挥台共用的分层布局规则：
/// * 同一层永远排成一行（不再拆成多行导致连线穿缝绕行）；
/// * 回复落在被回复卡片的正下方，层内按父节点重排、零交叉；
/// * 放不下时整体收窄卡片，仍放不下才让画布变宽、在画布内横向滚动；
/// * 跨层长边从中间层预留的通道穿过，不压在任何卡片上。
void main() {
  Widget host(double width, List<FlowEdge> edges, List<FlowNode> nodes) => MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: Scaffold(
          body: SingleChildScrollView(
            child: Center(
              child: SizedBox(
                width: width,
                child: FlowGraph(
                  edges: edges,
                  edgeColor: Colors.grey,
                  labelStyle: const TextStyle(fontSize: 10.5, color: Colors.white),
                  labelBackground: Colors.black,
                  nodeWidth: 270,
                  minNodeWidth: 180,
                  hGap: 20,
                  vGap: 44,
                  children: nodes,
                ),
              ),
            ),
          ),
        ),
      );

  FlowNode node(String id, int level, {double h = 90}) => FlowNode(id: id, level: level, child: SizedBox(height: h));

  RenderFlowGraph graphOf(WidgetTester tester) => tester.allRenderObjects.whereType<RenderFlowGraph>().first;

  void bigWindow(WidgetTester tester) {
    tester.view.physicalSize = const Size(1280, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  testWidgets('交叉互评：回复对齐到被回复卡片正下方，同层一行', (tester) async {
    bigWindow(tester);
    // 插入顺序故意与父节点顺序不一致：c→x、a→y、b→z。
    await tester.pumpWidget(host(900, const [
      FlowEdge('root', 'a'),
      FlowEdge('root', 'b'),
      FlowEdge('root', 'c'),
      FlowEdge('c', 'x', label: '互评 1'),
      FlowEdge('a', 'y', label: '互评 2'),
      FlowEdge('b', 'z', label: '互评 3'),
    ], [
      node('root', 0, h: 60),
      node('a', 1),
      node('b', 1, h: 60),
      node('c', 1),
      node('x', 2),
      node('y', 2),
      node('z', 2),
    ]));
    await tester.pumpAndSettle();
    final g = graphOf(tester);
    final r = g.nodeRects;

    expect(g.overflowing, isFalse);
    expect({r['a']!.top, r['b']!.top, r['c']!.top}, hasLength(1));
    expect({r['x']!.top, r['y']!.top, r['z']!.top}, hasLength(1));
    expect(r['y']!.center.dx, closeTo(r['a']!.center.dx, 0.5));
    expect(r['z']!.center.dx, closeTo(r['b']!.center.dx, 0.5));
    expect(r['x']!.center.dx, closeTo(r['c']!.center.dx, 0.5));
    // 统一卡宽（宽度够时用满 nodeWidth），发起节点居中于子节点之上。
    for (final id in ['root', 'b', 'c', 'x', 'y', 'z']) {
      expect(r[id]!.width, closeTo(r['a']!.width, 0.01));
    }
    expect(r['a']!.width, closeTo(270, 0.01));
    expect(r['root']!.center.dx, closeTo(r['b']!.center.dx, 0.5));
  });

  testWidgets('并行三人在窄画布里收窄卡片排成一行，不换行', (tester) async {
    bigWindow(tester);
    await tester.pumpWidget(host(640, const [
      FlowEdge('root', 'a'),
      FlowEdge('root', 'b'),
      FlowEdge('root', 'c'),
    ], [
      node('root', 0, h: 60),
      node('a', 1),
      node('b', 1),
      node('c', 1),
    ]));
    await tester.pumpAndSettle();
    final g = graphOf(tester);
    final r = g.nodeRects;
    expect(g.overflowing, isFalse);
    expect({r['a']!.top, r['b']!.top, r['c']!.top}, hasLength(1));
    expect(r['a']!.width, lessThan(270));
    expect(r['a']!.width, greaterThanOrEqualTo(180));
    expect(r['c']!.right - r['a']!.left, lessThanOrEqualTo(640));
  });

  testWidgets('并行六人放不下时画布变宽、在画布内横向滚动，而不是拆成多行', (tester) async {
    bigWindow(tester);
    await tester.pumpWidget(host(640, [
      for (var i = 0; i < 6; i++) FlowEdge('root', 'k$i'),
    ], [
      node('root', 0, h: 60),
      for (var i = 0; i < 6; i++) node('k$i', 1),
    ]));
    await tester.pumpAndSettle();
    final g = graphOf(tester);
    final r = g.nodeRects;
    expect(g.overflowing, isTrue);
    expect({for (var i = 0; i < 6; i++) r['k$i']!.top}, hasLength(1));
    expect(r['k0']!.width, closeTo(180, 0.5));
    final scroll = tester.state<ScrollableState>(
      find.descendant(of: find.byType(FlowGraph), matching: find.byType(Scrollable)),
    );
    expect(scroll.position.axis, Axis.horizontal);
    expect(scroll.position.maxScrollExtent, greaterThan(0));
    // 首次超宽时自动居中到发起节点附近。
    expect(scroll.position.pixels, closeTo(scroll.position.maxScrollExtent / 2, 1));
  });

  testWidgets('跨层长边从中间层的预留通道穿过，不贴着或压住中间层卡片', (tester) async {
    bigWindow(tester);
    await tester.pumpWidget(host(900, const [
      FlowEdge('a', 'b'),
      FlowEdge('a', 'c'),
      FlowEdge('b', 'd'),
      FlowEdge('c', 'd'),
      FlowEdge('a', 'd'),
    ], [
      node('a', 0),
      node('b', 1, h: 130),
      node('c', 1, h: 60),
      node('d', 2),
    ]));
    await tester.pumpAndSettle();
    final g = graphOf(tester);
    final r = g.nodeRects;
    expect(g.overflowing, isFalse);
    expect(r['d']!.top, greaterThan(r['b']!.bottom));
    // a→d（下标 4）在第 1 层有且只有一条通道，与 b、c 两张卡片都至少隔开 16px。
    final lanes = g.debugLaneXs[4]!;
    expect(lanes, hasLength(1));
    for (final id in ['b', 'c']) {
      final card = r[id]!;
      expect(lanes.single < card.left - 15.5 || lanes.single > card.right + 15.5, isTrue, reason: 'lane hugs $id');
    }
    // 相邻层连线没有通道。
    expect(g.debugLaneXs[0], isEmpty);
  });
}
