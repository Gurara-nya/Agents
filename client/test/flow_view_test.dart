import 'package:agents_client/app.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/chat/flow_view.dart';
import 'package:agents_client/ui/process/process_views.dart';
import 'package:agents_client/ui/process/turn_detail.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:agents_client/ui/widgets/flow_graph.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'workspace_test_support.dart';

/// 流程视图：你的发言是节点，成员回复是卡片，交接用带标签的连线；点卡片看完整工作过程。
void main() {
  testWidgets('流程视图：卡片、交接连线与完整工作过程', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    Future<void> pumpFor(Duration d) async {
      for (var i = 0; i < d.inMilliseconds ~/ 50; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await tester.pumpWidget(const AgentsApp());
    await pumpFor(const Duration(milliseconds: 600));
    await tester.tap(find.text('进入演示模式'));
    await waitForWorkspace(tester);
    await tester.tap(find.byTooltip('稍后处理'));
    await pumpFor(const Duration(milliseconds: 600));
    final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));

    // 切到回合流程视图（不改持久化默认视图）。
    await tester.tap(find.byTooltip('流程图：看每条回复由谁引出、交给了谁'));
    await pumpFor(const Duration(milliseconds: 1500));
    expect(app.layoutForRoom(app.roomId!), ChatLayout.flow);
    expect(app.settings.chatLayout, ChatLayout.timeline);
    Finder cardOf(String author) => find.byWidgetPredicate(
          (w) => w is FlowCard && w.message.value.authorId == author,
          skipOffstage: false,
        );
    expect(cardOf('carbon'), findsOneWidget);
    expect(cardOf('sol'), findsOneWidget);

    // 接力链：交接连线带“交接 n”标签（不再显示上限），结束节点写清楚结果在哪、接下来怎么做。
    final graph = tester.widget<FlowGraph>(find.byType(FlowGraph, skipOffstage: false).last);
    final labels = [for (final e in graph.edges) ?e.label];
    expect(labels, containsAll(['交接 1', '交接 2', '交接 3']));
    expect(graph.edges.where((e) => e.to == 'end'), hasLength(1));
    expect(find.textContaining('等你审阅', skipOffstage: false), findsNothing);
    expect(find.text('接力完成 · Sol 的回复就是结果', skipOffstage: false), findsOneWidget);
    expect(find.text('查看结果', skipOffstage: false), findsOneWidget);

    // Sol 的卡片：待审批，最近几步里有等待审批。
    expect(find.descendant(of: cardOf('sol'), matching: find.text('待审批'), skipOffstage: false), findsOneWidget);

    // 点开 Sol 的完整过程：时间线 → 指令（终端）→ 文件 → 回复。
    // 最新一轮就在输入区上方，不用滚动；点卡片标题区（整张卡片都可点）。
    await tester.tap(find.descendant(of: cardOf('sol'), matching: find.text('待审批')));
    await pumpFor(const Duration(milliseconds: 1200));
    expect(find.byType(TurnDetail), findsOneWidget);
    Finder inDetail(Finder f) => find.descendant(of: find.byType(TurnDetail), matching: f);
    // 活跃卡片默认开启「跟随最新」并自动滚到最新审批步骤；往上滚可回到顶部的「收到的指令」。
    expect(inDetail(find.text('跟随最新')), findsOneWidget);
    final detailList = find.descendant(of: find.byType(TurnDetail), matching: find.byType(Scrollable)).first;
    final approvalRow = inDetail(find.textContaining('等待审批：pytest -q tests/test_retry.py'));
    await tester.scrollUntilVisible(approvalRow, 180, scrollable: detailList);
    await pumpFor(const Duration(milliseconds: 300));
    expect(approvalRow, findsOneWidget);
    final promptRow = inDetail(find.textContaining('收到的指令'));
    await tester.scrollUntilVisible(promptRow, -240, scrollable: detailList);
    await pumpFor(const Duration(milliseconds: 300));
    expect(promptRow, findsOneWidget);

    Finder tab(String name) => inDetail(find.byWidgetPredicate((w) => w is Text && (w.data == name || (w.data?.startsWith('$name ') ?? false))));
    await tester.tap(tab('指令'));
    await pumpFor(const Duration(milliseconds: 800));
    expect(inDetail(find.text('执行的命令')), findsOneWidget);
    expect(inDetail(find.byWidgetPredicate((w) => w is TerminalBlock && w.command == 'pytest -q tests/test_retry.py')), findsWidgets);

    await tester.tap(tab('文件'));
    await pumpFor(const Duration(milliseconds: 800));
    expect(inDetail(find.text('改动的文件')), findsOneWidget);
    expect(inDetail(find.byWidgetPredicate((w) => w is FileRow && w.path.endsWith('tests/test_retry.py'))), findsWidgets);

    // 点击「跟随最新」回到底部后，宽屏下最终回复直接呈现在主栏时间线末尾，无需切页。
    await tester.tap(inDetail(find.text('跟随最新')));
    await pumpFor(const Duration(milliseconds: 600));
    expect(inDetail(find.text('最终回复', skipOffstage: false)), findsOneWidget);
    await tester.tap(find.byTooltip('关闭').last);
    await pumpFor(const Duration(milliseconds: 600));
    expect(find.byType(TurnDetail), findsNothing);

    // 切回时间线视图。
    await tester.tap(find.byTooltip('时间线：按时间看所有发言'));
    await pumpFor(const Duration(milliseconds: 800));
    expect(find.byType(FlowCard, skipOffstage: false), findsNothing);

    await app.disconnect();
    await pumpFor(const Duration(seconds: 1));
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpFor(const Duration(milliseconds: 300));
  });
}
