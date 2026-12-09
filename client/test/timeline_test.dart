import 'package:agents_client/app.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/turn_process.dart';
import 'package:agents_client/ui/chat/message_tile.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'workspace_test_support.dart';

/// 聊天时间线：按轮次组织、成员筛选、轮次折叠，以及成员回合的「工作过程」卡片。
void main() {
  Future<void> pumpFor(WidgetTester tester, Duration d) async {
    final steps = d.inMilliseconds ~/ 50;
    for (var i = 0; i < steps; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  test('计划文本按 “[status] 内容” 逐行解析，忽略其他行', () {
    final items = TurnProcess.parsePlan('[completed] 读代码\n  [in_progress]  写方案\n随便一行\n[pending] 补测试\n');
    expect(items.map((i) => i.text), ['读代码', '写方案', '补测试']);
    expect(items.map((i) => i.done), [true, false, false]);
    expect(items.map((i) => i.active), [false, true, false]);
  });

  testWidgets('成员筛选、轮次折叠与工作过程卡片', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const AgentsApp());
    await pumpFor(tester, const Duration(milliseconds: 600));
    await tester.tap(find.text('进入演示模式'));
    await waitForWorkspace(tester);
    expect(find.byType(WorkspaceShell), findsOneWidget);
    await tester.tap(find.byTooltip('稍后处理'));
    await pumpFor(tester, const Duration(milliseconds: 600));

    // 同一轮里有 Astra 的方案和 Carbon 的复核（Carbon 的回复会引用一行 Astra 原话，所以按作者找消息）。
    Finder tilesBy(String author) => find.byWidgetPredicate(
          (w) => w is MessageTile && w.notifier.value.authorId == author,
          skipOffstage: false,
        );
    final astra = tilesBy('astra');
    final carbon = tilesBy('carbon');
    expect(astra, findsWidgets);
    expect(carbon, findsOneWidget);

    // 只看 Carbon（顶栏放不下头像筛选条时在「视图选项」里）：Astra 的发言隐藏，标题栏副标题提示正在筛选。
    final inline = find.byTooltip('只看 Carbon（Ctrl 点击多选，右键查看详情）');
    if (inline.evaluate().isNotEmpty) {
      await tester.tap(inline);
    } else {
      await tester.tap(find.byTooltip('视图选项'));
      await pumpFor(tester, const Duration(milliseconds: 400));
      await tester.tap(find.text('只看 Carbon'));
    }
    await pumpFor(tester, const Duration(milliseconds: 600));
    expect(find.textContaining('只看 Carbon'), findsWidgets);
    expect(astra, findsNothing);
    expect(carbon, findsOneWidget);

    // 清除筛选后恢复全部成员。
    await tester.tap(find.text('清除'));
    await pumpFor(tester, const Duration(milliseconds: 600));
    expect(astra, findsWidgets);

    // Carbon 那条回复的工作过程在种子里是展开的：能看到「公开进度」分组；点标题收起再展开。
    final carbonTile = carbon;
    final header = find.descendant(of: carbonTile, matching: find.text('工作过程'), skipOffstage: false);
    expect(header, findsOneWidget);
    expect(find.descendant(of: carbonTile, matching: find.text('公开进度'), skipOffstage: false), findsOneWidget);
    await Scrollable.ensureVisible(tester.element(header), alignment: 0.5);
    await pumpFor(tester, const Duration(milliseconds: 400));
    await tester.tap(header);
    await pumpFor(tester, const Duration(milliseconds: 800));
    expect(find.descendant(of: carbonTile, matching: find.text('公开进度'), skipOffstage: false), findsNothing);
    await Scrollable.ensureVisible(tester.element(header), alignment: 0.5);
    await pumpFor(tester, const Duration(milliseconds: 200));
    await tester.tap(header);
    await pumpFor(tester, const Duration(milliseconds: 800));
    expect(find.descendant(of: carbonTile, matching: find.text('公开进度'), skipOffstage: false), findsOneWidget);

    // Sol 的回合停在待审批：展开后审批分组默认打开，那一步的命令全文要能读出来（不能一直转圈）。
    final solTile = tilesBy('sol');
    expect(solTile, findsOneWidget);
    final solHeader = find.descendant(of: solTile, matching: find.text('工作过程'), skipOffstage: false);
    await Scrollable.ensureVisible(tester.element(solHeader), alignment: 0.5);
    await pumpFor(tester, const Duration(milliseconds: 400));
    await tester.tap(solHeader);
    await pumpFor(tester, const Duration(milliseconds: 1200));
    expect(find.descendant(of: solTile, matching: find.text('等待操作审批'), skipOffstage: false), findsWidgets);
    // 审批那一步的正文（命令）在输出框里；工具分组默认收起，所以这里只会有这一个输出框。
    final output = find.descendant(
      of: solTile,
      matching: find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Output'),
      skipOffstage: false,
    );
    expect(
      find.descendant(of: output, matching: find.byType(SelectableText), skipOffstage: false),
      findsOneWidget,
    );
    final st = tester.widget<SelectableText>(find.descendant(of: output, matching: find.byType(SelectableText), skipOffstage: false));
    expect(st.data ?? st.textSpan?.toPlainText(), 'pytest -q tests/test_retry.py');
    expect(find.descendant(of: solTile, matching: find.text('允许一次'), skipOffstage: false), findsOneWidget);

    // 收起整轮：只留一行摘要；点摘要展开。
    final collapse = find.byTooltip('收起本轮', skipOffstage: false);
    expect(collapse, findsOneWidget);
    await Scrollable.ensureVisible(tester.element(collapse), alignment: 0.5);
    await pumpFor(tester, const Duration(milliseconds: 400));
    await tester.tap(collapse);
    await pumpFor(tester, const Duration(milliseconds: 800));
    expect(carbon, findsNothing);
    expect(find.text('展开'), findsOneWidget);
    await tester.tap(find.text('展开'));
    await pumpFor(tester, const Duration(milliseconds: 800));
    expect(carbon, findsOneWidget);

    final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));
    await app.disconnect();
    await pumpFor(tester, const Duration(seconds: 1));
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpFor(tester, const Duration(milliseconds: 300));
  });
}
