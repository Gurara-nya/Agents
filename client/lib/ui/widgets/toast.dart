import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';

/// 全应用统一的提示（操作反馈、连接状态、新版本、审批请求…）。
///
/// * 每个窗口一层提示，盖在所有页面、弹层和对话框之上，位置固定在顶部居中（避开状态栏和标题栏）；
/// * 同一外观：按结果着色的图标、正文、可选的说明和一个操作按钮；审批这类提示可以自绘内容，外观和动画一致；
/// * 出现时从上方轻轻落下并放大到位，消失时淡出上移，下面的提示平滑补位；「减弱动效」时只淡入淡出；
/// * 同一句话重复出现时不叠加，只重新计时并轻弹一下；最多同时显示 3 条；
/// * 鼠标停在提示上时暂停计时；点一下或向上滑走即关闭。
///
/// 用法：`Toasts.of(context).show('已复制')`（先拿到再 await 也安全）或 `showToast(context, '已复制')`；
/// 没有 context 的地方用 `Toasts.show(...)`（主窗口）。
enum ToastKind { info, success, warning, error }

/// 发往某个窗口提示层的入口。
abstract interface class ToastSink {
  void show(
    String message, {
    ToastKind? kind,
    Duration? duration,
    String? actionLabel,
    VoidCallback? onAction,
    String? detail,
  });

  /// 自绘内容的提示（例如审批请求：头像、说明和按钮），和普通提示同一位置、外观与动画。
  /// 同一个 [id] 再次调用时替换内容；[duration] 为 null 时一直显示到 [ToastHandle.close]。
  ToastHandle custom(Object id, WidgetBuilder builder, {Duration? duration, VoidCallback? onTimeout});
}

/// 关闭一条自绘提示。
class ToastHandle {
  const ToastHandle(this._close);
  final VoidCallback _close;
  void close() => _close();
}

abstract final class Toasts {
  static _ToastQueue? _main;
  static final _overlays = Expando<_ToastQueue>('toasts');

  /// 离 [context] 最近的窗口的提示层。没有提示层时（单独的测试页面等）挂到最上层的 Overlay 上。
  static ToastSink of(BuildContext context) {
    final scoped = context.getInheritedWidgetOfExactType<_ToastScope>()?.queue ?? _main;
    if (scoped != null) return scoped;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return const _NoToasts();
    return _overlays[overlay] ?? _OverlayToasts(overlay);
  }

  /// 主窗口的提示层（用在没有 context 的地方）。
  static void show(
    String message, {
    ToastKind? kind,
    Duration? duration,
    String? actionLabel,
    VoidCallback? onAction,
    String? detail,
  }) =>
      (_main ?? const _NoToasts())
          .show(message, kind: kind, duration: duration, actionLabel: actionLabel, onAction: onAction, detail: detail);

  static ToastKind guess(String message) {
    final m = message.trim();
    if (RegExp(r'失败|无法|错误|出错|异常|不存在|未找到|找不到|不支持|被拒绝|已拒绝|连不上').hasMatch(m)) return ToastKind.error;
    if (RegExp(r'超过|最多|上限|请先|暂不|不能|未能|稍后|暂时').hasMatch(m)) return ToastKind.warning;
    if (m.startsWith('已') || m.contains('成功') || m.contains('完成')) return ToastKind.success;
    return ToastKind.info;
  }

  static IconData icon(ToastKind kind) => switch (kind) {
        ToastKind.success => Icons.check_circle_rounded,
        ToastKind.warning => Icons.warning_amber_rounded,
        ToastKind.error => Icons.error_rounded,
        ToastKind.info => Icons.info_rounded,
      };

  static Color tint(ToastKind kind) => switch (kind) {
        ToastKind.success => const Color(0xFF34D399),
        ToastKind.warning => const Color(0xFFFFB547),
        ToastKind.error => const Color(0xFFFF6B61),
        ToastKind.info => const Color(0xFF64B5FF),
      };

  /// 主窗口里正在显示的提示文字（测试用）。
  @visibleForTesting
  static List<String> get debugVisible => [for (final t in _main?.items ?? const <_Toast>[]) if (!t.leaving) t.message];
}

/// 在 [context] 所在窗口显示一条提示。
void showToast(
  BuildContext context,
  String message, {
  ToastKind? kind,
  Duration? duration,
  String? actionLabel,
  VoidCallback? onAction,
  String? detail,
}) =>
    Toasts.of(context)
        .show(message, kind: kind, duration: duration, actionLabel: actionLabel, onAction: onAction, detail: detail);

class _NoToasts implements ToastSink {
  const _NoToasts();
  @override
  void show(String message, {ToastKind? kind, Duration? duration, String? actionLabel, VoidCallback? onAction, String? detail}) {}
  @override
  ToastHandle custom(Object id, WidgetBuilder builder, {Duration? duration, VoidCallback? onTimeout}) => ToastHandle(() {});
}

/// 没有提示层时：第一次真正显示提示时才挂到 Overlay 上（构建过程中就等这一帧画完再挂）。
class _OverlayToasts implements ToastSink {
  _OverlayToasts(this.overlay);
  final OverlayState overlay;

  _ToastQueue _attach() {
    final known = Toasts._overlays[overlay];
    if (known != null) return known;
    final queue = _ToastQueue();
    Toasts._overlays[overlay] = queue;
    void insert() {
      if (overlay.mounted) overlay.insert(OverlayEntry(builder: (_) => _ToastLayer(queue: queue)));
    }

    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) => insert());
    } else {
      insert();
    }
    return queue;
  }

  @override
  void show(String message, {ToastKind? kind, Duration? duration, String? actionLabel, VoidCallback? onAction, String? detail}) =>
      _attach().show(message, kind: kind, duration: duration, actionLabel: actionLabel, onAction: onAction, detail: detail);

  @override
  ToastHandle custom(Object id, WidgetBuilder builder, {Duration? duration, VoidCallback? onTimeout}) =>
      _attach().custom(id, builder, duration: duration, onTimeout: onTimeout);
}

class _ToastScope extends InheritedWidget {
  const _ToastScope({required this.queue, required super.child});
  final _ToastQueue queue;
  @override
  bool updateShouldNotify(_ToastScope oldWidget) => !identical(queue, oldWidget.queue);
}

class _Toast {
  _Toast({
    required this.id,
    required this.message,
    required this.kind,
    required this.duration,
    this.detail,
    this.actionLabel,
    this.onAction,
    this.builder,
    this.customId,
    this.onTimeout,
  });

  final int id;
  final String message;
  final ToastKind kind;

  /// null：一直显示，直到被关闭。
  final Duration? duration;
  final String? detail;
  final String? actionLabel;
  final VoidCallback? onAction;
  WidgetBuilder? builder;
  final Object? customId;
  final VoidCallback? onTimeout;
  bool leaving = false;

  /// 重复出现时加一，让提示轻轻弹一下表示“又来了一次”。
  int repeats = 0;
}

/// 一个窗口的提示队列：显示中的提示（新的在上），最多 3 条。
class _ToastQueue extends ChangeNotifier implements ToastSink {
  static const _maxVisible = 3;
  final items = <_Toast>[];
  int _nextId = 0;
  bool _disposed = false;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void _trim() {
    final alive = items.where((t) => !t.leaving).toList();
    for (final extra in alive.skip(_maxVisible)) {
      extra.leaving = true;
    }
  }

  @override
  void show(
    String message, {
    ToastKind? kind,
    Duration? duration,
    String? actionLabel,
    VoidCallback? onAction,
    String? detail,
  }) {
    if (_disposed || message.trim().isEmpty) return;
    final k = kind ?? Toasts.guess(message);
    final hasAction = actionLabel != null && onAction != null;
    final d = duration ??
        (hasAction
            ? const Duration(seconds: 6)
            : k == ToastKind.error
                ? const Duration(seconds: 5)
                : const Duration(milliseconds: 2800));
    final same = items.where((t) => !t.leaving && t.builder == null && t.message == message && t.kind == k).firstOrNull;
    if (same != null) {
      same.repeats++;
      _changed();
      return;
    }
    items.insert(
      0,
      _Toast(
        id: _nextId++,
        message: message,
        kind: k,
        duration: d,
        detail: detail,
        actionLabel: hasAction ? actionLabel : null,
        onAction: hasAction ? onAction : null,
      ),
    );
    _trim();
    _changed();
  }

  @override
  ToastHandle custom(Object id, WidgetBuilder builder, {Duration? duration, VoidCallback? onTimeout}) {
    if (_disposed) return ToastHandle(() {});
    final existing = items.where((t) => !t.leaving && t.customId == id).firstOrNull;
    if (existing != null) {
      existing.builder = builder;
      _changed();
      return ToastHandle(() => leave(existing));
    }
    final t = _Toast(
      id: _nextId++,
      message: '',
      kind: ToastKind.info,
      duration: duration,
      builder: builder,
      customId: id,
      onTimeout: onTimeout,
    );
    items.insert(0, t);
    _trim();
    _changed();
    return ToastHandle(() => leave(t));
  }

  void leave(_Toast t) {
    if (_disposed || t.leaving) return;
    t.leaving = true;
    _changed();
  }

  void gone(_Toast t) {
    if (_disposed) return;
    items.remove(t);
    _changed();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// 一个窗口的提示层。放在 MaterialApp.builder 里（导航之上），提示就不会被弹层挡住。
class ToastHost extends StatefulWidget {
  const ToastHost({super.key, required this.child, this.main = true});
  final Widget child;

  /// 主窗口的提示层（[Toasts.show] 发到这里）。弹出的独立窗口传 false。
  final bool main;

  @override
  State<ToastHost> createState() => _ToastHostState();
}

class _ToastHostState extends State<ToastHost> {
  final _queue = _ToastQueue();

  /// 提示层自带一层 Overlay（提示里的按钮提示框需要它），变化时只重建这一层。
  late final OverlayEntry _entry = OverlayEntry(builder: (_) => _ToastLayer(queue: _queue));

  @override
  void initState() {
    super.initState();
    if (widget.main) Toasts._main = _queue;
  }

  @override
  void dispose() {
    if (identical(Toasts._main, _queue)) Toasts._main = null;
    _queue.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _ToastScope(
        queue: _queue,
        child: Stack(
          fit: StackFit.expand,
          children: [
            widget.child,
            Overlay(initialEntries: [_entry]),
          ],
        ),
      );
}

class _ToastLayer extends StatelessWidget {
  const _ToastLayer({required this.queue});
  final _ToastQueue queue;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: queue,
        builder: (context, _) {
          final items = queue.items;
          if (items.isEmpty) return const SizedBox.shrink();
          final media = MediaQuery.of(context);
          final width = math.min(460.0, media.size.width - 24);
          // 桌面窗口顶部有自绘标题栏（约 36）；手机避开状态栏。
          final top = media.padding.top + (media.size.width >= 720 ? 46.0 : 10.0);
          return Stack(
            children: [
              Positioned(
                top: top,
                left: 0,
                right: 0,
                child: Align(
                  alignment: Alignment.topCenter,
                  child: SizedBox(
                    width: width,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final t in items)
                          _ToastView(
                            key: ValueKey(t.id),
                            toast: t,
                            onTimeout: () {
                              t.onTimeout?.call();
                              queue.leave(t);
                            },
                            onDismiss: () => queue.leave(t),
                            onGone: () => queue.gone(t),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      );
}

class _ToastView extends StatefulWidget {
  const _ToastView({
    super.key,
    required this.toast,
    required this.onTimeout,
    required this.onDismiss,
    required this.onGone,
  });

  final _Toast toast;
  final VoidCallback onTimeout;
  final VoidCallback onDismiss;
  final VoidCallback onGone;

  @override
  State<_ToastView> createState() => _ToastViewState();
}

class _ToastViewState extends State<_ToastView> with TickerProviderStateMixin {
  late final AnimationController _show = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 420),
    reverseDuration: const Duration(milliseconds: 220),
  );

  /// 重复出现时的轻弹。
  late final AnimationController _pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 260));
  Timer? _timer;
  final _clock = Stopwatch();
  Duration _spent = Duration.zero;
  bool _hovered = false;
  double _drag = 0;
  int _repeats = 0;

  @override
  void initState() {
    super.initState();
    _repeats = widget.toast.repeats;
    unawaited(_show.forward());
    _startTimer();
  }

  @override
  void didUpdateWidget(_ToastView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final t = widget.toast;
    if (t.leaving && _show.status != AnimationStatus.reverse && _show.status != AnimationStatus.dismissed) {
      _timer?.cancel();
      _show.reverse().whenComplete(() {
        if (mounted) widget.onGone();
      });
    } else if (!t.leaving && t.repeats != _repeats) {
      _repeats = t.repeats;
      _spent = Duration.zero;
      _startTimer();
      unawaited(_pulse.forward(from: 0));
    }
  }

  void _startTimer() {
    _timer?.cancel();
    final duration = widget.toast.duration;
    if (_hovered || widget.toast.leaving || duration == null) return;
    _clock
      ..reset()
      ..start();
    final left = duration - _spent;
    _timer = Timer(left.isNegative ? Duration.zero : left, widget.onTimeout);
  }

  void _pause() {
    _timer?.cancel();
    _timer = null;
    _spent += _clock.elapsed;
    _clock.stop();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _show.dispose();
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.toast;
    // 没有应用主题的地方（测试页面等）按深色外观画。
    final c = Theme.of(context).extension<AppColors>() ?? AppColors.dark;
    final reduced = VisualPrefs.reduced(context);
    final tint = Toasts.tint(t.kind);
    final custom = t.builder;
    final card = Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: custom != null ? const EdgeInsets.all(7) : const EdgeInsetsDirectional.fromSTEB(14, 11, 8, 11),
      decoration: BoxDecoration(
        color: custom != null ? c.paneSolid : Color.alphaBlend(tint.withValues(alpha: c.isDark ? 0.06 : 0.04), c.paneSolid),
        borderRadius: BorderRadius.circular(custom != null ? 22 : 14),
        border: Border.all(color: c.paneBorder),
        boxShadow: [
          BoxShadow(color: c.shadow.withValues(alpha: c.isDark ? 0.45 : 0.16), blurRadius: 24, offset: const Offset(0, 8)),
        ],
      ),
      child: custom != null ? Builder(builder: custom) : Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(Toasts.icon(t.kind), size: 18, color: tint),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Padding(
              padding: const EdgeInsetsDirectional.only(end: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    t.message,
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13.5, height: 1.4, color: c.text, fontWeight: FontWeight.w500),
                  ),
                  if (t.detail != null && t.detail!.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        t.detail!,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, height: 1.35, color: c.textSecondary),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (t.actionLabel != null)
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                foregroundColor: c.accent,
                padding: const EdgeInsets.symmetric(horizontal: 10),
              ),
              onPressed: () {
                t.onAction?.call();
                widget.onDismiss();
              },
              child: Text(t.actionLabel!),
            ),
        ],
      ),
    );

    final interactive = MouseRegion(
      onEnter: (_) {
        _hovered = true;
        _pause();
      },
      onExit: (_) {
        _hovered = false;
        _startTimer();
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: t.actionLabel == null && t.builder == null ? widget.onDismiss : null,
        onVerticalDragUpdate: (d) => setState(() => _drag = math.min(0, _drag + d.delta.dy)),
        onVerticalDragEnd: (d) {
          if (_drag < -24 || (d.primaryVelocity ?? 0) < -300) {
            widget.onDismiss();
          } else {
            setState(() => _drag = 0);
          }
        },
        child: Semantics(liveRegion: true, container: true, child: Material(type: MaterialType.transparency, child: card)),
      ),
    );

    return AnimatedBuilder(
      animation: Listenable.merge([_show, _pulse]),
      child: interactive,
      builder: (context, child) {
        final leaving = _show.status == AnimationStatus.reverse;
        final v = _show.value;
        // 进入：减速曲线落下；离开：加速曲线淡出上移。高度随动画收放，下面的提示平滑补位。
        final eased = leaving ? Motion.emphasizedAccel.transform(v) : Motion.emphasizedDecel.transform(v);
        final size = Curves.easeOutCubic.transform(v);
        final pulse = math.sin(_pulse.value * math.pi) * 0.025;
        return ClipRect(
          child: Align(
            alignment: Alignment.topCenter,
            heightFactor: size,
            child: Opacity(
              opacity: eased.clamp(0.0, 1.0),
              child: reduced
                  ? child
                  : Transform.translate(
                      offset: Offset(0, (1 - eased) * (leaving ? -10 : -18) + _drag),
                      child: Transform.scale(scale: 0.96 + 0.04 * eased + pulse, child: child),
                    ),
            ),
          ),
        );
      },
    );
  }
}
