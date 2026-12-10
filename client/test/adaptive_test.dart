import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:agents_client/app.dart';
import 'package:agents_client/core/decor_ticker.dart';
import 'package:agents_client/core/theme.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/ui/chat/chat_view.dart';
import 'package:agents_client/ui/context/context_panel.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:agents_client/ui/sidebar/sidebar.dart';
import 'package:agents_client/ui/widgets/bounded_scroll.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'workspace_test_support.dart';

/// 自适应布局：安卓系统栏、折叠屏、宽屏侧栏收起、预测式返回、触屏下的内嵌滚动区、装饰动画帧率。
void main() {
  Future<void> pumpFor(WidgetTester tester, int ms) async {
    for (var i = 0; i < ms ~/ 50; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  void device(
    WidgetTester tester, {
    required Size size,
    double top = 0,
    double bottom = 0,
    TargetPlatform platform = TargetPlatform.android,
    List<DisplayFeature> features = const [],
  }) {
    debugDefaultTargetPlatformOverride = platform;
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.view.padding = FakeViewPadding(top: top, bottom: bottom);
    tester.view.viewPadding = FakeViewPadding(top: top, bottom: bottom);
    tester.view.displayFeatures = features;
    addTearDown(() {
      tester.view.reset();
      debugDefaultTargetPlatformOverride = null;
    });
  }

  Future<AppController> openDemo(WidgetTester tester, {bool openRoom = true}) async {
    await tester.pumpWidget(const AgentsApp(demo: true));
    await waitForWorkspace(tester);
    final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));
    if (find.byTooltip('稍后处理').evaluate().isNotEmpty) {
      await tester.tap(find.byTooltip('稍后处理').first);
      await pumpFor(tester, 600);
    }
    if (openRoom) {
      await tester.tap(find.text('重试机制设计').first);
      await pumpFor(tester, 1500);
    }
    return app;
  }

  Future<void> close(WidgetTester tester, AppController app) async {
    await app.disconnect();
    await pumpFor(tester, 1000);
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpFor(tester, 300);
  }

  Future<void> backGesture(WidgetTester tester, String method, [Map<String, Object?>? args]) async {
    final msg = const StandardMethodCodec().encodeMethodCall(MethodCall(method, args));
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage('flutter/backgesture', msg, (_) {});
  }

  Future<void> swipeBack(WidgetTester tester, {required bool commit}) async {
    await backGesture(tester, 'startBackGesture', {'touchOffset': [4.0, 400.0], 'progress': 0.0, 'swipeEdge': 0});
    await tester.pump();
    for (final p in [0.2, 0.45, 0.7]) {
      await backGesture(tester, 'updateBackGestureProgress', {'touchOffset': [p * 300, 400.0], 'progress': p, 'swipeEdge': 0});
      await tester.pump(const Duration(milliseconds: 16));
    }
    await backGesture(tester, commit ? 'commitBackGesture' : 'cancelBackGesture');
    await pumpFor(tester, 800);
  }

  Rect rectOf(WidgetTester tester, Finder f) => tester.getRect(f.first);

  testWidgets('宽而矮的窗口可以滚动到连接表单的底部', (tester) async {
    device(tester, size: const Size(960, 390), platform: TargetPlatform.windows);
    await tester.pumpWidget(const AgentsApp());
    await pumpFor(tester, 700);
    expect(tester.takeException(), isNull);
    final demo = find.text('进入演示模式');
    await tester.ensureVisible(demo);
    await pumpFor(tester, 300);
    expect(demo.hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('折叠屏内屏：侧栏、聊天和输入区都让开状态栏与底部任务栏（Dock）', (tester) async {
    device(tester, size: const Size(836, 942), top: 40, bottom: 48);
    final app = await openDemo(tester);
    final sidebar = rectOf(tester, find.byType(Sidebar));
    final chat = rectOf(tester, find.byType(ChatView));
    expect(sidebar.top, greaterThanOrEqualTo(40));
    expect(sidebar.bottom, lessThanOrEqualTo(942 - 48));
    expect(chat.top, greaterThanOrEqualTo(40));
    expect(chat.bottom, lessThanOrEqualTo(942 - 48));
    expect(tester.takeException(), isNull);
    await close(tester, app);
  });

  testWidgets('宽屏：左侧栏与协作面板都能收起（按钮 / Ctrl+B / Ctrl+Alt+B），状态会记住', (tester) async {
    device(tester, size: const Size(1440, 900), platform: TargetPlatform.windows);
    final app = await openDemo(tester);
    expect(find.byType(ContextPanel).hitTestable(), findsWidgets);

    await tester.tap(find.byTooltip('隐藏侧栏（Ctrl+B）'));
    await pumpFor(tester, 1000);
    expect(app.sidebarOpen.value, isFalse);
    expect(app.settings.sidebarOpen, isFalse);
    expect(find.byType(Sidebar).hitTestable(), findsNothing);
    // 聊天区随之变宽。
    expect(rectOf(tester, find.byType(ChatView)).left, lessThan(40));

    // 焦点在输入框里时快捷键照样生效（输入框不处理 Ctrl+B，事件冒泡到工作区）。
    await tester.tap(find.descendant(of: find.byType(ChatView), matching: find.byType(TextField)).first);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await pumpFor(tester, 1000);
    expect(app.sidebarOpen.value, isTrue);
    expect(find.byType(Sidebar).hitTestable(), findsWidgets);

    await tester.tap(find.byTooltip('收起协作面板（Ctrl+Alt+B）').first);
    await pumpFor(tester, 1000);
    expect(app.contextOpen.value, isFalse);
    expect(app.settings.inspectorOpen, isFalse);
    expect(find.byType(ContextPanel).hitTestable(), findsNothing);
    app.contextOpen.value = true;
    await pumpFor(tester, 800);
    await close(tester, app);
  });

  testWidgets('平板 / 折叠屏：协作面板从右侧浮出，返回键或预测式返回手势收起', (tester) async {
    device(tester, size: const Size(836, 942), top: 40, bottom: 48);
    final app = await openDemo(tester);
    expect(find.byType(ContextPanel).hitTestable(), findsNothing);

    await tester.tap(find.byTooltip('打开协作面板：任务、纪要、产物、审批（Ctrl+Alt+B）').first);
    await pumpFor(tester, 1000);
    expect(find.byType(ContextPanel).hitTestable(), findsWidgets);
    final panel = rectOf(tester, find.byType(ContextPanel));
    expect(panel.top, greaterThanOrEqualTo(40));
    expect(panel.bottom, lessThanOrEqualTo(942 - 48));

    // 系统返回（三键导航 / 旧版手势）：收起浮出的面板，而不是退出应用。
    await tester.binding.handlePopRoute();
    await pumpFor(tester, 1000);
    expect(find.byType(ContextPanel).hitTestable(), findsNothing);

    // 预测式返回：取消时面板弹回，确认后收起。
    await tester.tap(find.byTooltip('打开协作面板：任务、纪要、产物、审批（Ctrl+Alt+B）').first);
    await pumpFor(tester, 1000);
    await swipeBack(tester, commit: false);
    expect(find.byType(ContextPanel).hitTestable(), findsWidgets);
    await swipeBack(tester, commit: true);
    expect(find.byType(ContextPanel).hitTestable(), findsNothing);
    expect(tester.takeException(), isNull);
    await close(tester, app);
  });

  testWidgets('手机：预测式返回取消时留在聊天，确认后回到圆桌列表', (tester) async {
    device(tester, size: const Size(393, 852), top: 40, bottom: 24);
    final app = await openDemo(tester);
    expect(find.byType(ChatView), findsOneWidget);

    await swipeBack(tester, commit: false);
    expect(find.byType(ChatView), findsOneWidget);
    expect(find.byType(Sidebar), findsNothing);

    await swipeBack(tester, commit: true);
    expect(find.byType(ChatView), findsNothing);
    expect(find.byType(Sidebar), findsOneWidget);
    expect(tester.takeException(), isNull);
    await close(tester, app);
  });

  testWidgets('折叠屏折起 / 展开：接着显示刚才在看的圆桌', (tester) async {
    device(tester, size: const Size(836, 942), top: 40, bottom: 48);
    final app = await openDemo(tester);
    expect(find.byType(Sidebar), findsOneWidget);
    expect(find.byType(ChatView), findsOneWidget);

    // 折起：外屏直接是这张圆桌的聊天，而不是退回圆桌列表。
    tester.view.physicalSize = const Size(445, 1044);
    await pumpFor(tester, 1200);
    expect(find.byType(ChatView), findsOneWidget);
    expect(find.byType(Sidebar), findsNothing);

    // 在外屏打开协作面板，再展开：内屏上协作面板仍然开着。
    await tester.tap(find.byTooltip('打开协作面板：任务、纪要、产物、审批').first);
    await pumpFor(tester, 1200);
    tester.view.physicalSize = const Size(836, 942);
    await pumpFor(tester, 1200);
    expect(find.byType(ChatView), findsOneWidget);
    expect(find.byType(ContextPanel).hitTestable(), findsWidgets);
    expect(tester.takeException(), isNull);
    await close(tester, app);
  });

  testWidgets('半开的书本形态：圆桌列表和聊天分在折痕两侧，不压在折痕上', (tester) async {
    device(
      tester,
      size: const Size(836, 942),
      top: 40,
      bottom: 48,
      features: [
        DisplayFeature(
          bounds: const Rect.fromLTWH(418, 0, 0, 942),
          type: DisplayFeatureType.fold,
          state: DisplayFeatureState.postureHalfOpened,
        ),
      ],
    );
    final app = await openDemo(tester);
    expect(rectOf(tester, find.byType(Sidebar)).right, lessThanOrEqualTo(418));
    expect(rectOf(tester, find.byType(ChatView)).left, greaterThanOrEqualTo(418));
    expect(tester.takeException(), isNull);
    await close(tester, app);
  });

  for (final size in const [Size(300, 480), Size(360, 560)]) {
    testWidgets('安卓小窗（自由窗口）${size.width.toInt()}×${size.height.toInt()}：连接页、圆桌列表、聊天、协作面板都不溢出', (tester) async {
      device(tester, size: size, top: 0, bottom: 0);
      await tester.pumpWidget(const AgentsApp());
      await pumpFor(tester, 800);
      expect(tester.takeException(), isNull, reason: '连接页');
      await tester.ensureVisible(find.text('进入演示模式'));
      await pumpFor(tester, 200);
      await tester.tap(find.text('进入演示模式'));
      await waitForWorkspace(tester);
      final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));
      if (find.byTooltip('稍后处理').evaluate().isNotEmpty) {
        await tester.tap(find.byTooltip('稍后处理').first);
        await pumpFor(tester, 600);
      }
      expect(tester.takeException(), isNull, reason: '圆桌列表');
      await tester.tap(find.text('重试机制设计').first);
      await pumpFor(tester, 1500);
      expect(find.byType(ChatView), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '聊天');
      await tester.tap(find.byTooltip('打开协作面板：任务、纪要、产物、审批').first);
      await pumpFor(tester, 1200);
      expect(tester.takeException(), isNull, reason: '协作面板');
      await close(tester, app);
    });
  }

  for (final touch in [true, false]) {
    testWidgets(touch ? '触屏：终端输出等内嵌区域不再单独接管上下拖动，整页照常滚动' : '桌面：内嵌区域可以独立滚动', (tester) async {
      debugDefaultTargetPlatformOverride = touch ? TargetPlatform.android : TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final outer = ScrollController();
      addTearDown(outer.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(AppColors.dark),
          home: Scaffold(
            body: ListView(
              controller: outer,
              children: [
                const SizedBox(height: 120),
                BoundedScrollArea(
                  maxHeight: 300,
                  child: Column(children: [for (var i = 0; i < 60; i++) SizedBox(height: 30, child: Text('输出 $i'))]),
                ),
                const SizedBox(height: 1200),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.drag(find.text('输出 3'), const Offset(0, -160));
      await tester.pumpAndSettle();
      if (touch) {
        expect(outer.offset, greaterThan(100), reason: '手指落在输出上，整页也要跟着滚');
        expect(find.text('展开全部'), findsOneWidget);
      } else {
        expect(outer.offset, 0, reason: '鼠标拖动的是输出区域自己');
      }
    });
  }

  testWidgets('装饰动画走低帧率节拍：循环一秒只出约 30 帧，普通动画仍然满帧', (tester) async {
    var decor = 0;
    var full = 0;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Row(
          children: [
            _Looper(decor: true, onBuild: () => decor++),
            _Looper(decor: false, onBuild: () => full++),
          ],
        ),
      ),
    );
    decor = 0;
    full = 0;
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(microseconds: 16667));
    }
    expect(full, greaterThanOrEqualTo(58));
    expect(decor, inInclusiveRange(20, 32));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('列表滚动时装饰动画暂停，停下后自动继续；普通动画不受影响', (tester) async {
    var decor = 0;
    var full = 0;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Row(
          children: [
            _Looper(decor: true, onBuild: () => decor++),
            _Looper(decor: false, onBuild: () => full++),
          ],
        ),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(microseconds: 16667));
    }
    decor = 0;
    full = 0;
    // 每帧都在滚动：装饰动画一直等着。
    for (var i = 0; i < 30; i++) {
      DecorBeat.instance.quietFor(const Duration(milliseconds: 400));
      await tester.pump(const Duration(microseconds: 16667));
    }
    expect(DecorBeat.instance.quiet, isTrue);
    expect(decor, 0);
    expect(full, greaterThanOrEqualTo(29));
    // 滚动停下 0.4 秒后继续。
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(microseconds: 16667));
    }
    expect(DecorBeat.instance.quiet, isFalse);
    expect(decor, greaterThanOrEqualTo(10));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('没人用时装饰动画休眠（不出帧），醒来后接着动', (tester) async {
    var decor = 0;
    await tester.pumpWidget(
      Directionality(textDirection: TextDirection.ltr, child: _Looper(decor: true, onBuild: () => decor++)),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(microseconds: 16667));
    }
    DecorBeat.instance.setAsleep(true);
    // 休眠前已经排进这一帧的那一拍还会画完。
    await tester.pump(const Duration(microseconds: 16667));
    await tester.pump(const Duration(microseconds: 16667));
    decor = 0;
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(microseconds: 16667));
    }
    expect(decor, 0);
    DecorBeat.instance.setAsleep(false);
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(microseconds: 16667));
    }
    expect(decor, greaterThanOrEqualTo(8));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

class _Looper extends StatelessWidget {
  const _Looper({required this.decor, required this.onBuild});
  final bool decor;
  final VoidCallback onBuild;

  @override
  Widget build(BuildContext context) => decor ? _DecorLooper(onBuild: onBuild) : _FullLooper(onBuild: onBuild);
}

class _DecorLooper extends StatefulWidget {
  const _DecorLooper({required this.onBuild});
  final VoidCallback onBuild;

  @override
  State<_DecorLooper> createState() => _DecorLooperState();
}

class _FullLooper extends StatefulWidget {
  const _FullLooper({required this.onBuild});
  final VoidCallback onBuild;

  @override
  State<_FullLooper> createState() => _FullLooperState();
}

class _DecorLooperState extends State<_DecorLooper> with DecorTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(seconds: 1))..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _c,
        builder: (context, _) {
          widget.onBuild();
          return const SizedBox(width: 10, height: 10);
        },
      );
}

class _FullLooperState extends State<_FullLooper> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(seconds: 1))..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _c,
        builder: (context, _) {
          widget.onBuild();
          return const SizedBox(width: 10, height: 10);
        },
      );
}
