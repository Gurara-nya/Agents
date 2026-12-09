import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/decor_ticker.dart';
import '../../core/motion.dart';
import '../../core/platform.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/mock_backend.dart';
import '../../data/remote_backend.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/flow_loading.dart';
import '../widgets/glass.dart';
import '../widgets/orbit_logo.dart';

/// 首次启动：连接本机服务并配对，或直接进入演示模式。
class ConnectScreen extends StatefulWidget {
  static const stepDwell = Duration(milliseconds: 700);
  static const exitDuration = Duration(milliseconds: 300);
  const ConnectScreen({super.key, this.createDemoBackend = MockBackend.new, this.onDemoConnected});
  final RoomBackend Function() createDemoBackend;
  final Future<void> Function()? onDemoConnected;

  @override
  State<ConnectScreen> createState() => _ConnectScreenState();
}

class _ConnectScreenState extends State<ConnectScreen> with TickerProviderStateMixin {
  late final _url = TextEditingController(text: AppScope.read(context).settings.serverUrl);
  final _code = TextEditingController();
  late final AnimationController _shake = AnimationController(vsync: this, duration: const Duration(milliseconds: 520));
  late final _exit = AnimationController(vsync: this, duration: ConnectScreen.exitDuration);
  final List<ConnectStep> _done = [];
  ConnectStep? _step;
  bool _busy = false;
  bool _demo = false;
  String? _error;
  int _availableStep = -1;
  Timer? _stepTimer;
  bool _holdingStep = false;
  Completer<void>? _presentation;

  void _showAvailableSteps() {
    if (!mounted || !_busy || _holdingStep) return;
    final next = _done.length + (_step == null ? 0 : 1);
    if (next > _availableStep) return;
    _holdingStep = true;
    final gate = _presentation;
    setState(() {
      if (_step != null) _done.add(_step!);
      _step = next < ConnectStep.values.length ? ConnectStep.values[next] : null;
    });
    // Count each dwell from the frame that actually displayed this step.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || gate != _presentation) return;
      _stepTimer = Timer(ConnectScreen.stepDwell, () {
        _stepTimer = null;
        if (_step != null) {
          _holdingStep = false;
          _showAvailableSteps();
          return;
        }
        if (VisualPrefs.reduced(context)) {
          _stepTimer = Timer(ConnectScreen.exitDuration, () => _finishAfterFrame(gate));
        } else {
          _exit.forward(from: 0).whenCompleteOrCancel(() {
            if (mounted && gate == _presentation) _finishAfterFrame(gate);
          });
        }
      });
    });
  }

  void _finishAfterFrame(Completer<void>? gate) {
    WidgetsBinding.instance.endOfFrame.then((_) {
      if (mounted && gate == _presentation) _finishPresentation();
    });
  }

  void _finishPresentation() {
    _stepTimer?.cancel();
    _stepTimer = null;
    _holdingStep = false;
    _presentation?.complete();
    _presentation = null;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final app = AppScope.read(context);
      if (app.startDemoAtStartup) {
        app.startDemoAtStartup = false;
        final play = widget.onDemoConnected;
        await _connect(demo: true);
        if (app.connected && app.isDemo && play != null) unawaited(play());
        return;
      }
      if (!app.trySavedDeviceAtStartup || app.phase != ConnectionPhase.disconnected) return;
      app.trySavedDeviceAtStartup = false;
      try {
        final saved = await RemoteBackend.hasSavedDevice(_url.text);
        if (mounted && saved && !_busy && app.phase == ConnectionPhase.disconnected) await _connect(demo: false);
      } on Object {
        /* The connection form remains available on a new device. */
      }
    });
  }

  @override
  void dispose() {
    _finishPresentation();
    _url.dispose();
    _code.dispose();
    _shake.dispose();
    _exit.dispose();
    super.dispose();
  }

  Future<void> _connect({required bool demo}) async {
    if (_busy) return;
    final app = AppScope.read(context);
    RoomBackend backend;
    try {
      if (demo) {
        backend = widget.createDemoBackend();
      } else {
        if (_url.text.trim().isEmpty) throw const BackendException('请填写主机地址');
        backend = RemoteBackend(
          baseUrl: _url.text,
          pairingCode: _code.text.trim(),
          deviceName: app.settings.deviceName,
        );
        app.settings.update((s) => s.serverUrl = _url.text.trim());
      }
    } on BackendException catch (e) {
      _fail(e.message);
      return;
    }
    setState(() {
      _busy = true;
      _demo = demo;
      _error = null;
      _done.clear();
      _step = null;
      _availableStep = -1;
      _exit.value = 0;
      _presentation = Completer<void>();
    });
    try {
      await app.connect(
        backend,
        onStep: (s) {
          if (!mounted) return;
          _availableStep = s.index;
          _showAvailableSteps();
        },
        beforeEnteringWorkspace: () {
          _availableStep = ConnectStep.values.length;
          _showAvailableSteps();
          return _presentation?.future ?? Future<void>.value();
        },
      );
    } on Object catch (e) {
      _fail(e is BackendException ? e.message : '$e');
    }
  }

  void _fail(String message) {
    if (!mounted) return;
    _finishPresentation();
    setState(() {
      _busy = false;
      _error = message;
      _step = null;
    });
    if (!VisualPrefs.reduced(context)) _shake.forward(from: 0);
  }

  void _cancel() {
    unawaited(AppScope.read(context).disconnect());
    _finishPresentation();
    _exit.reset();
    setState(() {
      _busy = false;
      _step = null;
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final page = Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, cons) {
            final wide = cons.maxWidth >= 900;
            final card = AnimatedBuilder(
              animation: _shake,
              builder: (context, child) => Transform.translate(
                offset: Offset(math.sin(_shake.value * math.pi * 6) * 10 * (1 - _shake.value), 0),
                child: child,
              ),
              child: _card(context),
            );
            if (wide) {
              return SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: cons.maxHeight),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 20),
                    child: Row(
                      children: [
                        Expanded(child: Center(child: _hero(context, big: true))),
                        Padding(
                          padding: const EdgeInsets.only(right: 72),
                          child: SizedBox(
                            width: 420,
                            child: GlassEntrance(delay: const Duration(milliseconds: 120), child: card),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }
            return Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 24, 20, 24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 440),
                  child: Column(
                    children: [
                      _hero(context, big: false),
                      const SizedBox(height: 28),
                      GlassEntrance(delay: const Duration(milliseconds: 120), child: card),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
    return Stack(fit: StackFit.expand, children: [
      page,
      IgnorePointer(child: AnimatedBuilder(animation: _exit, builder: (context, _) {
        if (_exit.isDismissed) return const SizedBox.shrink();
        return ColoredBox(color: context.colors.bg.withValues(alpha: Curves.easeInOut.transform(_exit.value)));
      })),
    ]);
  }

  Widget _hero(BuildContext context, {required bool big}) {
    final c = context.colors;
    return FadeSlideIn(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: big ? CrossAxisAlignment.start : CrossAxisAlignment.center,
        children: [
          OrbitLogo(size: big ? 128 : 96),
          SizedBox(height: big ? 28 : 18),
          GradientText(
            'Agents',
            style: context.textStyles.displaySmall?.copyWith(
              fontSize: big ? 52 : 40,
              fontWeight: FontWeight.w600,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '多 AI 项目群 · 让圆桌成员在同一个项目中协作',
            textAlign: big ? TextAlign.start : TextAlign.center,
            style: TextStyle(fontSize: big ? 16 : 14, color: c.textSecondary),
          ),
          SizedBox(height: big ? 36 : 22),
          const FittedBox(fit: BoxFit.scaleDown, child: _ArchitectureStrip()),
        ],
      ),
    );
  }

  Widget _card(BuildContext context) {
    final c = context.colors;
    return GlassPanel(
      radius: 26,
      wallpaperOnly: true,
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('连接到主机', style: context.textStyles.headlineSmall),
          const SizedBox(height: 6),
          Text(
            isPhone
                ? '主机运行在电脑上。用数据线连接时，在电脑上运行 adb reverse tcp:18820 tcp:18820，地址保持默认；'
                    '远程时填主机的 HTTPS 地址。配对码：右键电脑任务栏的 AgentsHost 图标，选「获取配对码」。'
                : '第一次连接：在主机电脑任务栏右下角找到 AgentsHost 图标，右键选择「获取配对码」，'
                    '把 6 位数字填在下面。配对过的设备以后直接点「连接」。',
            style: TextStyle(fontSize: 12.5, height: 1.6, color: c.textSecondary),
          ),
          const SizedBox(height: 20),
          _Field(
            controller: _url,
            label: isPhone ? '主机地址（数据线连接保持默认，远程填 https://）' : '主机地址（主机就在这台电脑上时保持默认）',
            hint: 'http://127.0.0.1:18820/',
            icon: Icons.link_rounded,
            enabled: !_busy,
            mono: true,
          ),
          const SizedBox(height: 12),
          _Field(
            controller: _code,
            label: '配对码',
            hint: '第一次连接时填写，5 分钟内有效',
            icon: Icons.pin_outlined,
            enabled: !_busy,
            mono: true,
            onSubmitted: (_) => _connect(demo: false),
          ),
          AnimatedSize(
            duration: Motion.medium,
            curve: Motion.emphasized,
            child: _error == null
                ? const SizedBox(width: double.infinity)
                : Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.error_outline_rounded, size: 16, color: c.danger),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(_error!, style: TextStyle(fontSize: 12.5, color: c.danger, height: 1.45)),
                        ),
                      ],
                    ),
                  ),
          ),
          AnimatedSize(
            duration: Motion.medium,
            curve: Motion.emphasized,
            child: !_busy
                ? const SizedBox(width: double.infinity)
                : Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Row(children: [
                        const Expanded(child: FlowLoading('正在连接主机', showLabel: false)),
                        TextButton(onPressed: _cancel, child: const Text('取消连接')),
                      ]),
                      _Steps(done: _done, current: _step),
                    ]),
                  ),
          ),
          const SizedBox(height: 20),
          _PrimaryButton(
            label: _busy && !_demo ? '正在连接…' : '连接',
            busy: _busy && !_demo,
            onTap: _busy ? null : () => _connect(demo: false),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(child: Divider(color: c.divider)),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Text('或', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
              ),
              Expanded(child: Divider(color: c.divider)),
            ],
          ),
          const SizedBox(height: 10),
          Pressable(
            onTap: _busy ? null : () => _connect(demo: true),
            builder: (context, hi, _) => AnimatedContainer(
              duration: Motion.fast,
              height: 44,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: hi ? c.hover : Colors.transparent,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: c.paneBorder),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_busy && _demo)
                    SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: c.accent))
                  else
                    Icon(Icons.auto_awesome_rounded, size: 17, color: c.accent),
                  const SizedBox(width: 8),
                  Text(
                    '进入演示模式',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: c.text),
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      '不用安装主机，先看看怎么用',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Field extends StatelessWidget {
  const _Field({
    required this.controller,
    required this.label,
    required this.hint,
    required this.icon,
    this.enabled = true,
    this.mono = false,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final String label;
  final String hint;
  final IconData icon;
  final bool enabled;
  final bool mono;
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: BorderSide(color: c.paneBorder),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.textSecondary),
        ),
        const SizedBox(height: 6),
        TextField(
          controller: controller,
          enabled: enabled,
          onSubmitted: onSubmitted,
          style: mono ? monoStyle(context, size: 13.5) : TextStyle(fontSize: 14, color: c.text),
          decoration: InputDecoration(
            isDense: true,
            prefixIcon: Icon(icon, size: 18, color: c.textTertiary),
            hintText: hint,
            hintStyle: TextStyle(fontSize: 13, color: c.textTertiary),
            filled: true,
            fillColor: c.isDark ? Colors.white.withValues(alpha: 0.035) : Colors.black.withValues(alpha: 0.03),
            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
            enabledBorder: border,
            disabledBorder: border,
            focusedBorder: border.copyWith(borderSide: BorderSide(color: c.accent, width: 1.4)),
          ),
        ),
      ],
    );
  }
}

class _PrimaryButton extends StatelessWidget {
  const _PrimaryButton({required this.label, required this.busy, required this.onTap});
  final String label;
  final bool busy;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Pressable(
      onTap: onTap,
      pressScale: 0.97,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.medium,
        height: 46,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          gradient: const LinearGradient(colors: [Color(0xFF9A8CFF), Color(0xFF6366F1), Color(0xFF2D9CFF)]),
          boxShadow: [
            BoxShadow(
              color: const Color(0xFF6366F1).withValues(alpha: hi ? 0.55 : 0.35),
              blurRadius: hi ? 26 : 16,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedSwitcher(
              duration: Motion.medium,
              child: busy
                  ? const SizedBox(
                      key: ValueKey('busy'),
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : const Icon(Icons.bolt_rounded, key: ValueKey('idle'), size: 18, color: Colors.white),
            ),
            const SizedBox(width: 8),
            Text(
              label,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Colors.white),
            ),
          ],
        ),
      ),
    );
  }
}

class _Steps extends StatelessWidget {
  const _Steps({required this.done, required this.current});
  final List<ConnectStep> done;
  final ConnectStep? current;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      children: [
        for (final s in ConnectStep.values)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Row(
              children: [
                SizedBox(
                  width: 18,
                  height: 18,
                  child: AnimatedSwitcher(
                    duration: Motion.medium,
                    transitionBuilder: (child, a) => ScaleTransition(
                      scale: CurvedAnimation(parent: a, curve: Motion.spring),
                      child: child,
                    ),
                    child: done.contains(s)
                        ? Icon(Icons.check_circle_rounded, key: const ValueKey('done'), size: 18, color: c.success)
                        : current == s
                        ? Padding(
                            key: const ValueKey('run'),
                            padding: const EdgeInsets.all(2),
                            child: CircularProgressIndicator(strokeWidth: 2, color: c.accent),
                          )
                        : Icon(Icons.circle_outlined, key: const ValueKey('wait'), size: 16, color: c.textTertiary),
                  ),
                ),
                const SizedBox(width: 10),
                AnimatedDefaultTextStyle(
                  duration: Motion.medium,
                  style: TextStyle(
                    fontFamily: AppFonts.family,
                    fontFamilyFallback: AppFonts.fallback,
                    fontSize: 12.5,
                    color: done.contains(s) || current == s ? c.text : c.textTertiary,
                    fontWeight: current == s ? FontWeight.w500 : FontWeight.w400,
                  ),
                  child: Text(s.label),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// 主机 → 本地服务 → 这台设备，连线上有光点流动。
class _ArchitectureStrip extends StatefulWidget {
  const _ArchitectureStrip();

  @override
  State<_ArchitectureStrip> createState() => _ArchitectureStripState();
}

class _ArchitectureStripState extends State<_ArchitectureStrip> with DecorTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (VisualPrefs.reduced(context)) {
      _c.stop();
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Widget node(IconData icon, String title, String sub) => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.paneBorder),
          ),
          child: Icon(icon, size: 20, color: c.text),
        ),
        const SizedBox(height: 6),
        Text(
          title,
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.text),
        ),
        Text(sub, style: TextStyle(fontSize: 10.5, color: c.textTertiary)),
      ],
    );
    Widget link(int i) => SizedBox(
      width: 64,
      height: 44,
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) => CustomPaint(painter: _LinkPainter((_c.value + i * 0.5) % 1.0, c.divider)),
      ),
    );
    // 窄屏时整体等比缩小，三步说明永远完整显示。
    return FittedBox(
      fit: BoxFit.scaleDown,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (isPhone) ...[
            node(Icons.computer_rounded, '① 电脑运行主机', '运行 AgentsHost'),
            link(0),
            node(Icons.cable_rounded, '② 连到电脑', '数据线或 HTTPS'),
            link(1),
            node(Icons.pin_rounded, '③ 填配对码', '右键托盘图标'),
          ] else ...[
            node(Icons.download_rounded, '① 安装主机', '运行 AgentsHost'),
            link(0),
            node(Icons.pin_rounded, '② 获取配对码', '右键托盘图标'),
            link(1),
            node(Icons.forum_rounded, '③ 开始协作', '在这里连接'),
          ],
        ],
      ),
    );
  }
}

class _LinkPainter extends CustomPainter {
  _LinkPainter(this.t, this.track);
  final double t;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    final y = 22.0;
    final p = Paint()
      ..color = track
      ..strokeWidth = 1.5;
    for (var x = 6.0; x < size.width - 6; x += 7) {
      canvas.drawLine(Offset(x, y), Offset(x + 3, y), p);
    }
    for (var k = 0; k < 2; k++) {
      final tt = (t + k * 0.5) % 1.0;
      final x = 6 + (size.width - 12) * tt;
      final color = Color.lerp(brandGradient[0], brandGradient[1], tt)!;
      final fade = math.sin(tt * math.pi);
      canvas.drawCircle(
        Offset(x, y),
        5,
        Paint()
          ..color = color.withValues(alpha: 0.4 * fade)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
      );
      canvas.drawCircle(Offset(x, y), 2.2, Paint()..color = color.withValues(alpha: fade));
    }
  }

  @override
  bool shouldRepaint(_LinkPainter old) => old.t != t || old.track != track;
}
