import 'package:agents_client/core/theme.dart';
import 'package:agents_client/ui/widgets/toast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _app(Widget home) => MaterialApp(
      theme: buildTheme(AppColors.dark),
      builder: (context, child) => ToastHost(child: child!),
      home: Scaffold(body: home),
    );

Future<void> _settle(WidgetTester tester, [int ms = 600]) async {
  for (var t = 0; t < ms; t += 50) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  testWidgets('提示盖在对话框之上，到时自动收起', (tester) async {
    late BuildContext page;
    await tester.pumpWidget(_app(Builder(builder: (context) {
      page = context;
      return const SizedBox.expand();
    })));
    showDialog<void>(context: page, builder: (_) => const AlertDialog(content: Text('对话框')));
    await _settle(tester);
    Toasts.of(page).show('已复制');
    await _settle(tester);
    expect(find.text('已复制'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
    // 提示画在对话框之后（更上层）。
    final toast = tester.getRect(find.text('已复制'));
    expect(tester.getTopLeft(find.text('对话框')).dy, greaterThan(toast.top));
    await _settle(tester, 3600);
    expect(find.text('已复制'), findsNothing);
    expect(Toasts.debugVisible, isEmpty);
  });

  testWidgets('同一句话不叠加；最多同时三条；点一下关闭', (tester) async {
    await tester.pumpWidget(_app(const SizedBox.expand()));
    for (var i = 0; i < 3; i++) {
      Toasts.show('已保存');
    }
    await _settle(tester);
    expect(find.text('已保存'), findsOneWidget);
    Toasts.show('第一条');
    Toasts.show('第二条');
    Toasts.show('第三条');
    await _settle(tester);
    expect(Toasts.debugVisible, ['第三条', '第二条', '第一条']);
    await tester.tap(find.text('第二条'));
    await _settle(tester);
    expect(find.text('第二条'), findsNothing);
    expect(Toasts.debugVisible, ['第三条', '第一条']);
  });

  testWidgets('带按钮的提示：点按钮执行并关闭；错误类提示用错误图标', (tester) async {
    await tester.pumpWidget(_app(const SizedBox.expand()));
    var opened = 0;
    Toasts.show('下载失败：连不上主机', actionLabel: '重试', onAction: () => opened++);
    await _settle(tester);
    expect(find.byIcon(Icons.error_rounded), findsOneWidget);
    await tester.tap(find.text('重试'));
    await _settle(tester);
    expect(opened, 1);
    expect(find.textContaining('下载失败'), findsNothing);
  });

  testWidgets('自绘提示一直显示到关闭；同一个编号替换内容', (tester) async {
    late BuildContext page;
    await tester.pumpWidget(_app(Builder(builder: (context) {
      page = context;
      return const SizedBox.expand();
    })));
    final sink = Toasts.of(page);
    final handle = sink.custom('approval', (_) => const Text('Sol 请求运行命令'));
    await _settle(tester, 6000);
    expect(find.text('Sol 请求运行命令'), findsOneWidget);
    sink.custom('approval', (_) => const Text('Sol 请求写入文件'));
    await _settle(tester);
    expect(find.text('Sol 请求运行命令'), findsNothing);
    expect(find.text('Sol 请求写入文件'), findsOneWidget);
    handle.close();
    await _settle(tester);
    expect(find.text('Sol 请求写入文件'), findsNothing);
  });

  testWidgets('没有提示层的页面也能显示（挂到最上层 Overlay）', (tester) async {
    late BuildContext page;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (context) {
      page = context;
      return const SizedBox.expand();
    }))));
    Toasts.of(page).show('已发送');
    await _settle(tester);
    expect(find.text('已发送'), findsOneWidget);
    await _settle(tester, 3600);
    expect(find.text('已发送'), findsNothing);
  });
}
