import 'package:agents_client/app.dart';
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/remote_backend.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/process/turn_detail.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'workspace_test_support.dart';

/// 手机（Android）上的界面与连接：模拟 393×852 的手机屏幕，状态栏和导航条占位，按 Android 平台渲染。
void main() {
  Future<void> pumpFor(WidgetTester tester, int ms) async {
    for (var i = 0; i < ms ~/ 50; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  void phone(WidgetTester tester) {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    tester.view.physicalSize = const Size(393, 852);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 40, bottom: 24);
    tester.view.viewPadding = const FakeViewPadding(top: 40, bottom: 24);
    addTearDown(() {
      tester.view.reset();
      debugDefaultTargetPlatformOverride = null;
    });
  }

  test('手机上只能填 HTTPS 地址或用数据线转发到本机回环地址，并说清楚怎么填', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    expect(
      () => RemoteBackend(baseUrl: 'http://192.168.1.20:18820', deviceName: 'p'),
      throwsA(isA<BackendException>().having((e) => e.message, 'message', contains('https://'))),
    );
    expect(RemoteBackend(baseUrl: 'http://127.0.0.1:18820', deviceName: 'p').base.host, '127.0.0.1');
    expect(RemoteBackend(baseUrl: 'agents.example.ts.net', deviceName: 'p').base.scheme, 'https');
  });

  testWidgets('手机：连接页说明主机在电脑上，工作区顶栏收纳，卡片详情显示成员名字', (tester) async {
    phone(tester);
    await tester.pumpWidget(const AgentsApp());
    await pumpFor(tester, 800);

    // 连接页：三步说明与地址提示都按手机写。
    expect(find.text('① 电脑运行主机'), findsOneWidget);
    expect(find.textContaining('adb reverse tcp:18820 tcp:18820'), findsOneWidget);
    expect(find.textContaining('远程填 https://'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.ensureVisible(find.text('进入演示模式'));
    await pumpFor(tester, 300);
    await tester.tap(find.text('进入演示模式'));
    await waitForWorkspace(tester);
    expect(find.byType(WorkspaceShell), findsOneWidget);
    if (find.byTooltip('稍后处理').evaluate().isNotEmpty) {
      await tester.tap(find.byTooltip('稍后处理'));
      await pumpFor(tester, 600);
    }
    await tester.tap(find.text('重试机制设计').first);
    await pumpFor(tester, 1200);

    // 顶栏：三个视图合成一个按钮，搜索收进「视图选项」，圆桌名完整显示。
    expect(find.byTooltip('切换视图'), findsOneWidget);
    expect(find.byTooltip('时间线：按时间看所有发言'), findsNothing);
    expect(find.byTooltip('搜索本圆桌（Ctrl+K）'), findsNothing);
    await tester.tap(find.byTooltip('切换视图'));
    await pumpFor(tester, 500);
    await tester.tap(find.text('流程图：谁交给了谁、谁质疑了谁'));
    await pumpFor(tester, 1500);
    final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));
    expect(app.layoutForRoom(app.roomId!), ChatLayout.flow);

    // 软键盘弹出时不溢出。
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await pumpFor(tester, 400);
    expect(tester.takeException(), isNull);
    tester.view.viewInsets = FakeViewPadding.zero;
    await pumpFor(tester, 400);

    // 卡片详情：窄屏上「跟随最新」只剩图标，成员名字仍然可见。
    final open = find.text('完整过程').hitTestable();
    expect(open, findsWidgets);
    await tester.tap(open.last);
    await pumpFor(tester, 1500);
    expect(find.byType(TurnDetail), findsOneWidget);
    expect(find.descendant(of: find.byType(TurnDetail), matching: find.text('跟随最新')), findsNothing);
    expect(
      find.descendant(of: find.byType(TurnDetail), matching: find.textContaining(app.nameOf('sol'))),
      findsWidgets,
    );
    expect(tester.takeException(), isNull);

    await app.disconnect();
    await pumpFor(tester, 1000);
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpFor(tester, 300);
  });
}
