import 'dart:io' show Platform;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'core/motion.dart';
import 'core/system_bridge.dart';
import 'core/theme.dart';
import 'core/version.dart';
import 'data/models.dart';
import 'state/app_controller.dart';
import 'state/notification_center.dart';
import 'state/settings.dart';
import 'ui/connect/connect_screen.dart';
import 'ui/widgets/page_reveal.dart';
import 'ui/widgets/toast.dart';
import 'ui/shell/pip_view.dart';
import 'ui/shell/workspace_shell.dart';
import 'ui/widgets/ambient_background.dart';

class AgentsApp extends StatefulWidget {
  const AgentsApp({
    super.key,
    this.demo = false,
    this.autoplay = false,
    this.host,
    this.themeMode = ThemeMode.dark,
    this.layout = ChatLayout.timeline,
  });

  /// 启动后直接进入演示模式。
  final bool demo;
  final String? host;

  /// 启动时的外观。
  final ThemeMode themeMode;

  /// 演示模式下自动发起一次接力。
  final bool autoplay;

  /// 启动时的聊天显示方式。
  final ChatLayout layout;

  @override
  State<AgentsApp> createState() => _AgentsAppState();
}

class _AgentsAppState extends State<AgentsApp> {
  final _settings = AppSettings();
  late final _app = AppController(_settings);
  late final _notices = NotificationCenter(_app);

  @override
  void initState() {
    super.initState();
    SystemBridge.instance.install();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _notices.start();
    });
    if (widget.host!=null) _settings.serverUrl=widget.host!;
    _settings.themeMode = widget.themeMode;
    _settings.chatLayout = widget.layout;
    if (widget.demo) {
      _app.trySavedDeviceAtStartup = false;
      _app.startDemoAtStartup = true;
    }
  }

  Future<void> _playDemo() async {
    for (var i = 0; mounted && i < 40 && (_app.roomController?.loading ?? true); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    await Future<void>.delayed(const Duration(seconds: 2));
    if (!mounted || !_app.isDemo) return;
    await _app.roomController?.send(
      body: '断网恢复后再复核一遍：Carbon 跑一次断网模拟，Sol 补上连续超时的测试。',
      mode: SendMode.relay,
      recipients: const ['astra', 'carbon', 'sol'],
      handoffLimit: 6,
      doneWhen: 'Sol 提交测试并由我审阅',
    );
  }

  @override
  void dispose() {
    _notices.dispose();
    _app.dispose();
    _settings.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AppScope(
      controller: _app,
      child: ListenableBuilder(
        listenable: _settings,
        builder: (context, _) => MaterialApp(
          title: 'Agents',
          debugShowCheckedModeBanner: false,
          themeMode: _settings.themeMode,
          theme: buildTheme(AppColors.light),
          darkTheme: buildTheme(AppColors.dark),
          themeAnimationDuration: Motion.slow,
          builder: (context, child) {
            Toasts.viewportWidth = MediaQuery.sizeOf(context).width;
            return ValueListenableBuilder<int>(
            valueListenable: _app.activeStreamingCount,
            builder: (context, streamingCount, _) => VisualPrefs(
              reduceMotion: _settings.reduceMotion,
              glass: _settings.glass,
              blurScale: (_settings.adaptiveGlassOnStream && streamingCount >= 2) ? 0.45 : 1.0,
              child: _WindowChrome(child: PipSwitch(child: child ?? const SizedBox.shrink())),
            ),
          );
          },
          home: _Root(onDemoConnected: widget.autoplay ? _playDemo : null),
        ),
      ),
    );
  }
}

/// 根：常驻的环境流场 + 连接页 / 工作区之间的转场。
class _Root extends StatelessWidget {
  const _Root({this.onDemoConnected});
  final Future<void> Function()? onDemoConnected;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        AmbientBackground(mood: app.mood, intensity: app.connected ? 1.0 : 1.7),
        if (app.connected || app.phase == ConnectionPhase.preparing)
          Offstage(
            key: const ValueKey('workspace'),
            offstage: !app.connected,
            child: ExcludeFocus(excluding: !app.connected, child: TickerMode(
              enabled: app.connected,
              child: PageReveal(ready: app.connected, child: app.connected ? const WorkspaceShell() : const WorkspaceShell(preparing: true)),
            )),
          ),
        if (!app.connected)
          ConnectScreen(key: const ValueKey('connect'), onDemoConnected: onDemoConnected),
      ],
    );
  }
}

/// 让系统窗口外框与主题一致：Windows 标题栏配色与系统托盘配置同步、安卓状态栏 / 导航栏透明。
class _WindowChrome extends StatefulWidget {
  const _WindowChrome({required this.child});
  final Widget child;

  @override
  State<_WindowChrome> createState() => _WindowChromeState();
}

class _WindowChromeState extends State<_WindowChrome> {
  static const _channel = MethodChannel('agents/window');
  Color? _applied;
  AppController? _app;
  bool? _lastCloseToTray;
  String? _lastTooltip;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final c = context.colors;
    if ((Platform.isWindows || Platform.isLinux) && _applied != c.bg) {
      _applied = c.bg;
      // Windows（windows/runner/flutter_window.cpp）与 Linux（linux/runner/my_application.cc）实现；没有实现时静默忽略。
      _channel.invokeMethod<void>('setCaption', {'dark': c.isDark, 'color': c.bg.toARGB32()}).catchError((Object _) {});
    }
    final app = AppScope.read(context);
    if (!identical(app, _app)) {
      _detachApp();
      _app = app;
      app.addListener(_syncTray);
      app.settings.addListener(_syncTray);
      app.pendingApprovals.addListener(_syncTray);
      app.pendingQuestions.addListener(_syncTray);
      app.serverAttention.addListener(_syncTray);
      _syncTray();
    }
  }

  void _detachApp() {
    final app = _app;
    if (app == null) return;
    app.removeListener(_syncTray);
    app.settings.removeListener(_syncTray);
    app.pendingApprovals.removeListener(_syncTray);
    app.pendingQuestions.removeListener(_syncTray);
    app.serverAttention.removeListener(_syncTray);
    _app = null;
  }

  void _syncTray() {
    if (!Platform.isWindows) return;
    final app = _app;
    if (app == null) return;
    final closeToTray = app.settings.closeToTray;
    final pending = app.attentionCount;
    final tooltip = pending > 0
        ? 'Agents $kClientVersion · $pending 项待处理'
        : (app.connected ? 'Agents $kClientVersion · 已连接' : 'Agents $kClientVersion · 圆桌工作台');
    if (_lastCloseToTray == closeToTray && _lastTooltip == tooltip) return;
    _lastCloseToTray = closeToTray;
    _lastTooltip = tooltip;
    _channel.invokeMethod<void>('setTrayConfig', {
      'closeToTray': closeToTray,
      'tooltip': tooltip,
    }).catchError((Object _) {});
  }

  @override
  void dispose() {
    _detachApp();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dark = context.colors.isDark;
    final overlay = (dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark).copyWith(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarContrastEnforced: false,
    );
    return AnnotatedRegion<SystemUiOverlayStyle>(value: overlay, child: widget.child);
  }
}
