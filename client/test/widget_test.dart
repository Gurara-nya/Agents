import 'package:agents_client/app.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'workspace_test_support.dart';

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

      await tester.ensureVisible(find.text('进入演示模式'));
      await pumpFor(tester, const Duration(milliseconds: 300));
      await tester.tap(find.text('进入演示模式'));
      await waitForWorkspace(tester);
      expect(find.byType(WorkspaceShell), findsOneWidget);
      expect(find.text('重试机制设计'), findsWidgets);

      // 种子数据里 Sol 有一条待批准的命令，提醒会从顶部滑入。
      expect(find.byTooltip('稍后处理'), findsOneWidget);
      await tester.tap(find.byTooltip('稍后处理'));
      await pumpFor(tester, const Duration(milliseconds: 600));

      if (size.width < 720) {
        await tester.tap(find.text('重试机制设计').first);
        await pumpFor(tester, const Duration(seconds: 1));
      }
      // 最新的交接事件在可视区内；最早的那条在列表上方，只检查已构建。
      expect(find.textContaining('Sol 的回复就是本轮结果'), findsWidgets);
      expect(find.textContaining('先拟重试方案', skipOffstage: false), findsWidgets);

      // 验证「圆桌互评」模式切换与无溢出。
      if (find.text('互评').evaluate().isNotEmpty) {
        await tester.tap(find.text('互评').first);
        await pumpFor(tester, const Duration(milliseconds: 350));
      } else if (find.text('圆桌互评').evaluate().isNotEmpty) {
        await tester.tap(find.text('圆桌互评').first);
        await pumpFor(tester, const Duration(milliseconds: 350));
      }

      // 桌面端直接检验「会议桌」：跟踪面板（含共享 Git）与双轨时间对齐纪要。
      if (size.width >= 1180) {
        expect(find.text('协作面板'), findsOneWidget);
        expect(find.text('本桌概况'), findsOneWidget);
        expect(find.textContaining('共享 Git'), findsWidgets);

        await tester.tap(find.text('纪要').first);
        await pumpFor(tester, const Duration(milliseconds: 500));
        expect(find.text('双轨对齐'), findsWidgets);
        expect(find.text('轻量书记员'), findsWidgets);

        await tester.tap(find.text('产物').first);
        await pumpFor(tester, const Duration(milliseconds: 400));
      }

      final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));
      await app.disconnect();
      await pumpFor(tester, const Duration(seconds: 1));
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpFor(tester, const Duration(milliseconds: 300));
    });
  }
}
