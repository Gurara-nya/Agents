import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'core/decor_ticker.dart';
import 'core/motion.dart';
import 'core/system_bridge.dart';
import 'core/theme.dart';
import 'core/version.dart';
import 'data/local_cache.dart';
import 'data/models.dart';
import 'state/app_controller.dart';
import 'state/notification_center.dart';
import 'state/settings.dart';
import 'ui/connect/connect_screen.dart';
import 'ui/connect/web_connect_screen.dart';
import 'ui/widgets/page_reveal.dart';
import 'ui/widgets/toast.dart';
import 'ui/shell/pip_view.dart';
import 'ui/shell/workspace_shell.dart';
import 'ui/widgets/ambient_background.dart';
import 'ui/widgets/ultra_switch.dart';
import 'core/platform.dart';

class AgentsApp extends StatefulWidget {
  const AgentsApp({
    super.key,
    this.demo = false,
    this.autoplay = false,
    this.host,
    this.themeMode,
    this.layout,
    this.initialSettings,
  });

  /// 启动后直接进入演示模式。
  final bool demo;
  final String? host;

  /// 启动时的外观。
  final ThemeMode? themeMode;
  final AppSettings? initialSettings;

  /// 演示模式下自动发起一次接力。
  final bool autoplay;

  /// 启动时的聊天显示方式。
  final ChatLayout? layout;

  @override
  State<AgentsApp> createState() => _AgentsAppState();
}

class _AgentsAppState extends State<AgentsApp> {
  late final _settings = widget.initialSettings ?? AppSettings();
  late final _app = AppController(_settings);
  late final _notices = NotificationCenter(_app);

  @override
  void initState() {
    super.initState();
    SystemBridge.instance.install();
    if (!NativePlatform.isWeb) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _notices.start();
      });
    }
    if (widget.host!=null) _settings.serverUrl=widget.host!;
    _settings.addListener(_applyCacheLimit);
    _applyCacheLimit();
    // 自动检查更新（设置里可以关掉）；测试和演示启动时不检查。
    if (!NativePlatform.isWeb && !widget.demo && NativePlatform.environment['FLUTTER_TEST'] != 'true') {
      _app.updates.start();
    }
    if (widget.themeMode case final theme?) _settings.themeMode = theme;
    if (widget.layout case final layout?) _settings.chatLayout = layout;
    if (widget.demo) {
      _app.trySavedDeviceAtStartup = false;
      _app.startDemoAtStartup = true;
    }
  }

  void _applyCacheLimit() => LocalCache.maxBytes = _settings.cacheLimitMB * 1024 * 1024;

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
        listenable: Listenable.merge([_settings, _app.hostSettingsDoc]),
        builder: (context, _) => MaterialApp(
          title: 'Agents',
          debugShowCheckedModeBanner: false,
          themeMode: _settings.themeMode,
          theme: buildTheme(AppColors.light.copyWith(enableUltra: _app.hostSettingsDoc.value?.ultraMode == true)),
          darkTheme: buildTheme(AppColors.dark.copyWith(enableUltra: _app.hostSettingsDoc.value?.ultraMode == true)),
          themeAnimationDuration: _settings.reduceMotion || MediaQuery.maybeDisableAnimationsOf(context) == true
              ? Duration.zero : Motion.slow,
          themeAnimationCurve: Motion.emphasized,
          builder: (context, child) {
            return ValueListenableBuilder<int>(
            valueListenable: _app.activeStreamingCount,
            builder: (context, streamingCount, _) => VisualPrefs(
              reduceMotion: _settings.reduceMotion,
              glass: _settings.glass,
              blurScale: (_settings.adaptiveGlassOnStream && streamingCount >= 2) ? 0.45 : 1.0,
              child: _WindowChrome(child: ToastHost(child: PipSwitch(child: Stack(
                fit: StackFit.expand,
                children: [
                  child ?? const SizedBox.shrink(),
                  UltraActivation(enabled: _app.hostSettingsDoc.value?.ultraMode == true),
                ],
              )))),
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
          NativePlatform.isWeb
              ? const WebConnectScreen()
              : ConnectScreen(key: const ValueKey('connect'), onDemoConnected: onDemoConnected),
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
    if ((NativePlatform.isWindows || NativePlatform.isLinux) && _applied != c.bg) {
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
    if (!NativePlatform.isWindows) return;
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
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlay,
      // 任何列表在滚动时，装饰动画（壁纸、光环、跳动的点）停一停，滚动结束后自动继续。
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n is ScrollStartNotification || n is ScrollUpdateNotification) {
            DecorBeat.instance.quietFor(const Duration(milliseconds: 400));
          }
          return false;
        },
        child: _IdleWatcher(child: widget.child),
      ),
    );
  }
}

/// 没人在用时让装饰动画休眠：20 秒没有触摸、鼠标和键盘操作，也没有成员在工作或输出时，
/// 壁纸和光环停下，界面不再出帧；窗口缩到托盘或切到后台时也停。一有操作或新动静立刻醒来。
class _IdleWatcher extends StatefulWidget {
  const _IdleWatcher({required this.child});
  final Widget child;

  @override
  State<_IdleWatcher> createState() => _IdleWatcherState();
}

class _IdleWatcherState extends State<_IdleWatcher> with WidgetsBindingObserver {
  static const _idleAfter = Duration(seconds: 20);
  Timer? _timer;
  AppController? _app;
  bool _visible = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_onKey);
    _arm();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.read(context);
    if (!identical(app, _app)) {
      _app?.activeStreamingCount.removeListener(_activity);
      _app?.mood.removeListener(_activity);
      _app = app;
      app.activeStreamingCount.addListener(_activity);
      app.mood.addListener(_activity);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(_onKey);
    _app?.activeStreamingCount.removeListener(_activity);
    _app?.mood.removeListener(_activity);
    DecorBeat.instance.setAsleep(false);
    super.dispose();
  }

  bool get _busy {
    final app = _app;
    return app != null && (app.activeStreamingCount.value > 0 || app.mood.value.energy > 0.2);
  }

  void _arm() {
    _timer?.cancel();
    if (!_visible) {
      DecorBeat.instance.setAsleep(true);
      return;
    }
    DecorBeat.instance.setAsleep(false);
    _timer = Timer(_idleAfter, () {
      if (!mounted) return;
      // 成员还在工作或输出：过一会儿再看。
      if (_busy) {
        _arm();
      } else {
        DecorBeat.instance.setAsleep(true);
      }
    });
  }

  DateTime _lastInput = DateTime.fromMillisecondsSinceEpoch(0);

  /// 鼠标移动这类高频事件每秒最多处理一次。
  void _input([Object? _]) {
    final now = DateTime.now();
    if (!DecorBeat.instance.asleep && now.difference(_lastInput) < const Duration(seconds: 1)) return;
    _lastInput = now;
    _arm();
  }

  bool _onKey(KeyEvent _) {
    _input();
    return false;
  }

  void _activity() {
    if (_busy && DecorBeat.instance.asleep) _arm();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final visible = state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;
    if (visible == _visible) return;
    _visible = visible;
    _arm();
  }

  @override
  Widget build(BuildContext context) => Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: _input,
        onPointerHover: _input,
        onPointerSignal: _input,
        onPointerPanZoomStart: _input,
        child: widget.child,
      );
}
