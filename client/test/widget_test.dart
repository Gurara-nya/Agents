import 'package:agents_client/app.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

/// 冒烟测试：演示模式能连上，并在桌面 / 平板 / 手机三种宽度下无溢出地渲染工作区。
void main() {
  Future<void> pumpFor(WidgetTester tester, Duration d) async {
    final steps = d.inMilliseconds ~/ 50;
    for (var i = 0; i < steps; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  for (final size in const [Size(1440, 900), Size(1000, 760), Size(390, 844)]) {
    testWidgets('演示模式 · ${size.width.toInt()}×${size.height.toInt()}', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(const AgentsApp());
      await pumpFor(tester, const Duration(milliseconds: 600));
      expect(find.text('连接到主机'), findsOneWidget);

      await tester.tap(find.text('进入演示模式'));
      await pumpFor(tester, const Duration(seconds: 3));
      expect(find.byType(WorkspaceShell), findsOneWidget);
      expect(find.text('重试机制设计'), findsWidgets);

      // 种子数据里 Sol 有一条待批准的命令，提醒会从顶部滑入。
      expect(find.text('稍后处理'), findsOneWidget);
      await tester.tap(find.text('稍后处理'));
      await pumpFor(tester, const Duration(milliseconds: 600));

      if (size.width < 720) {
        await tester.tap(find.text('重试机制设计').first);
        await pumpFor(tester, const Duration(seconds: 1));
      }
      // 最新的交接事件在可视区内；最早的那条在列表上方，只检查已构建。
      expect(find.textContaining('把结果交回给你'), findsWidgets);
      expect(find.textContaining('先拟重试方案', skipOffstage: false), findsWidgets);

      final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));
      await app.disconnect();
      await pumpFor(tester, const Duration(seconds: 1));
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpFor(tester, const Duration(milliseconds: 300));
    });
  }
}
