// 多窗口基于 Flutter 实验性的 windowing 接口（@internal），稳定后去掉这两条忽略。
// ignore_for_file: invalid_use_of_internal_member, implementation_imports

import 'dart:io' show Platform;
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:flutter/src/foundation/_features.dart' show isWindowingEnabled;
import 'package:flutter/src/widgets/_window.dart' show Window, WindowController, WindowControllerDelegate, WindowScope;
import 'package:flutter/src/widgets/_window_win32.dart' show WindowControllerWin32;
import 'package:material_ui/material_ui.dart';

import '../widgets/toast.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../process/turn_detail.dart';

/// 在 WidgetsBinding 初始化之前调用：在 Windows 上打开 Flutter 实验性的多窗口。
///
/// 稳定渠道的 flutter 工具链不提供 windowing 开关（只在 master 渠道可用），也不允许用
/// --dart-define 设置 FLUTTER_ENABLED_FEATURE_FLAGS；引擎本身已经导出了多窗口接口，
/// 所以这里直接打开框架的运行时开关。传入 --single-window 可关闭。
void enableMultiWindow(List<String> args) {
  if (kIsWeb || !Platform.isWindows || args.contains('--single-window')) return;
  isWindowingEnabled = true;
}

/// 应用里的原生窗口：成员回合的完整工作过程等页面各开一个窗口，可以同时打开多个。
///
/// 所有窗口在同一个 isolate、同一棵组件树里：共享 AppController 与实时更新，不需要进程间通信。
/// 不支持时（测试、其他平台、创建失败）回退为应用内弹层。
class AppWindows extends ChangeNotifier {
  AppWindows._();
  static final instance = AppWindows._();

  final List<AppWindowEntry> entries = [];
  bool _failed = false;

  bool get supported => !_failed && isWindowingEnabled && !kIsWeb && Platform.isWindows;

  /// 打开（或激活已打开的同一页面）；返回 false 表示不支持，调用方回退。
  bool open({
    required String key,
    required String title,
    Size size = const Size(1180, 820),
    required WidgetBuilder builder,
  }) {
    if (!supported) return false;
    final existing = entries.where((e) => e.key == key).firstOrNull;
    if (existing != null) {
      existing.controller.activate();
      return true;
    }
    try {
      final delegate = _Delegate();
      final controller = WindowController(
        size: size,
        constraints: const BoxConstraints(minWidth: 640, minHeight: 480),
        title: title,
        delegate: delegate,
      );
      final entry = AppWindowEntry(key: key, title: title, controller: controller, builder: builder);
      delegate.onDestroyed = () => _remove(entry);
      entries.add(entry);
      notifyListeners();
      return true;
    } on Object catch (e) {
      debugPrint('多窗口不可用，改用应用内弹层：$e');
      _failed = true;
      return false;
    }
  }

  /// 关闭某个窗口（例如所在圆桌被关闭）。
  void close(String key) {
    for (final e in entries.where((e) => e.key == key).toList()) {
      e.controller.destroy();
    }
  }

  /// 断开或切换主机前关闭该连接打开的全部原生详情窗，避免持有已释放的 RoomController。
  void closeForConnection(String connectionKey) {
    final prefix = '$connectionKey:';
    for (final e in entries.where((e) => e.key.startsWith(prefix)).toList()) {
      e.controller.destroy();
    }
  }

  /// 淘汰或重置某个圆桌的 RoomController 前，关闭该圆桌打开的原生详情窗。
  void closeForRoom(String connectionKey, String roomId) {
    final prefix = '$connectionKey:turn:$roomId:';
    for (final e in entries.where((e) => e.key.startsWith(prefix)).toList()) {
      e.controller.destroy();
    }
  }

  /// 关闭全部独立窗口。
  void closeAll() {
    for (final e in entries.toList()) {
      e.controller.destroy();
    }
  }

  void _remove(AppWindowEntry e) {
    if (entries.remove(e)) notifyListeners();
  }

  /// 当前窗口的原生句柄（Windows），用于同步标题栏深浅色。
  static int? handleOf(BuildContext context) {
    try {
      final c = WindowScope.maybeOf(context);
      if (c is WindowControllerWin32) return c.windowHandle.address;
    } on Object {
      // 不是独立窗口
    }
    return null;
  }
}

class _Delegate with WindowControllerDelegate {
  VoidCallback? onDestroyed;

  @override
  void onWindowDestroyed() {
    onDestroyed?.call();
    super.onWindowDestroyed();
  }
}

class AppWindowEntry {
  AppWindowEntry({required this.key, required this.title, required this.controller, required this.builder});
  final String key;
  final String title;
  final WindowController controller;
  final WidgetBuilder builder;
}

/// 多窗口的根：主窗口（原生壳创建的隐式视图）+ 所有已打开的独立窗口。
class MultiWindowRoot extends StatelessWidget {
  const MultiWindowRoot({super.key, required this.app});
  final Widget app;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: AppWindows.instance,
        builder: (context, _) => ViewCollection(
          views: [
            View(view: PlatformDispatcher.instance.implicitView!, child: app),
            for (final e in AppWindows.instance.entries)
              Window(key: ValueKey('window:${e.key}'), controller: e.controller, child: Builder(builder: e.builder)),
          ],
        ),
      );
}

/// 打开成员这一轮的完整工作过程：支持多窗口时开一个新窗口，否则用应用内弹层。
void openTurnDetail(BuildContext context, {required RoomController room, required ValueNotifier<Message> message}) {
  final app = AppScope.read(context);
  final m = message.value;
  final key = '${app.connectionKey}:turn:${room.roomId}:${m.processRef?.turnKey ?? m.id}';
  final title = '${app.nameOf(m.authorId)} · 工作过程 · ${app.roomById(room.roomId)?.name ?? ''}';
  final opened = AppWindows.instance.open(
    key: key,
    title: title,
    builder: (_) => DetailWindowApp(
      app: app,
      child: TurnDetail(room: room, message: message, standalone: true),
    ),
  );
  if (!opened) showTurnDetail(context, room: room, message: message);
}

/// 独立窗口的外壳：共用主窗口的 AppController、主题与外观设置，标题栏跟随深浅色。
class DetailWindowApp extends StatelessWidget {
  const DetailWindowApp({super.key, required this.app, required this.child});
  final AppController app;
  final Widget child;

  @override
  Widget build(BuildContext context) => AppScope(
        controller: app,
        child: ListenableBuilder(
          listenable: app.settings,
          builder: (context, _) => MaterialApp(
            debugShowCheckedModeBanner: false,
            themeMode: app.settings.themeMode,
            theme: buildTheme(AppColors.light),
            darkTheme: buildTheme(AppColors.dark),
            themeAnimationDuration: Motion.slow,
            builder: (context, child) => VisualPrefs(
              reduceMotion: app.settings.reduceMotion,
              glass: app.settings.glass,
              child: _Caption(child: ToastHost(main: false, child: child ?? const SizedBox.shrink())),
            ),
            home: Scaffold(backgroundColor: Colors.transparent, body: _WindowBackground(child: child)),
          ),
        ),
      );
}

class _WindowBackground extends StatelessWidget {
  const _WindowBackground({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => ColoredBox(color: context.colors.paneSolid, child: SafeArea(child: child));
}

/// 独立窗口的标题栏深浅色（Windows 原生壳的 setCaptionFor）。
class _Caption extends StatefulWidget {
  const _Caption({required this.child});
  final Widget child;

  @override
  State<_Caption> createState() => _CaptionState();
}

class _CaptionState extends State<_Caption> {
  static const _channel = MethodChannel('agents/window');
  Color? _applied;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final c = context.colors;
    if (_applied == c.paneSolid) return;
    _applied = c.paneSolid;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final hwnd = AppWindows.handleOf(context);
      if (hwnd == null) return;
      _channel
          .invokeMethod<void>('setCaptionFor', {'hwnd': hwnd, 'dark': c.isDark, 'color': c.paneSolid.toARGB32()})
          .catchError((Object _) {});
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
