import 'package:agents_client/core/theme.dart';
import 'package:agents_client/ui/widgets/orbit_loading.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _app(Widget home, {AppColors colors = AppColors.dark, bool reduce = false}) => MaterialApp(
      theme: buildTheme(colors),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: reduce),
          child: Scaffold(body: Center(child: home)),
        ),
      ),
    );

double _phase(WidgetTester tester) => tester.widget<OrbitMark>(find.byType(OrbitMark)).phase.value;

void main() {
  testWidgets('大号：带说明，光球一直在转，一圈 1.8 秒', (tester) async {
    await tester.pumpWidget(_app(const OrbitLoading('正在读取圆桌')));
    expect(find.text('正在读取圆桌'), findsOneWidget);
    expect(find.bySemanticsLabel('正在读取圆桌'), findsOneWidget);
    expect(tester.getSize(find.byType(OrbitMark)), OrbitMark.bigSize);
    final start = _phase(tester);
    await tester.pump(const Duration(milliseconds: 450));
    expect(_phase(tester), closeTo((start + .25) % 1, .01));
    await tester.pump(const Duration(milliseconds: 1800));
    expect(_phase(tester), closeTo((start + .25) % 1, .01));
    expect(tester.widget<OrbitMark>(find.byType(OrbitMark)).resting, isFalse);
  });

  testWidgets('不显示说明时只有图形，读屏仍能读到说明', (tester) async {
    await tester.pumpWidget(_app(const OrbitLoading('正在连接主机', showLabel: false)));
    expect(find.text('正在连接主机'), findsNothing);
    expect(find.bySemanticsLabel('正在连接主机'), findsOneWidget);
  });

  testWidgets('小号跟随父级尺寸；给了颜色就画成单色', (tester) async {
    await tester.pumpWidget(_app(const Row(mainAxisSize: MainAxisSize.min, children: [
      SizedBox(width: 10, height: 10, child: OrbitSpinner(color: Colors.white)),
      OrbitSpinner(size: 18),
    ])));
    final marks = tester.widgetList<OrbitMark>(find.byType(OrbitMark)).toList();
    expect(marks, hasLength(2));
    expect(marks.every((m) => m.small), isTrue);
    expect(marks[0].tint, Colors.white);
    expect(marks[1].tint, isNull);
    expect(tester.getSize(find.byType(OrbitMark).at(0)), const Size(10, 10));
    expect(tester.getSize(find.byType(OrbitMark).at(1)), const Size(18, 18));
    await tester.pump(const Duration(milliseconds: 300));
  });

  testWidgets('减弱动效：停在三角站位，只留 2.4 秒一次的呼吸', (tester) async {
    await tester.pumpWidget(_app(const OrbitLoading('正在读取文件'), reduce: true));
    expect(tester.widget<OrbitMark>(find.byType(OrbitMark)).resting, isTrue);
    final start = _phase(tester);
    await tester.pump(const Duration(milliseconds: 600));
    expect(_phase(tester), closeTo((start + .25) % 1, .01));
    // 设置改回来，立刻恢复转动。
    await tester.pumpWidget(_app(const OrbitLoading('正在读取文件')));
    expect(tester.widget<OrbitMark>(find.byType(OrbitMark)).resting, isFalse);
  });

  testWidgets('浅色界面用调深的成员色；移除后不留动画', (tester) async {
    final show = ValueNotifier(true);
    addTearDown(show.dispose);
    await tester.pumpWidget(_app(
      ValueListenableBuilder<bool>(
        valueListenable: show,
        builder: (context, on, _) => on ? const OrbitSpinner() : const SizedBox(),
      ),
      colors: AppColors.light,
    ));
    expect(tester.widget<OrbitMark>(find.byType(OrbitMark)).dark, isFalse);
    expect(tester.binding.transientCallbackCount, greaterThan(0));
    show.value = false;
    await tester.pump();
    expect(find.byType(OrbitMark), findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
  });
}
