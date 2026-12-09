import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../widgets/ambient_background.dart';

/// 手机的页面栈（圆桌列表 → 聊天 → 协作面板）。
///
/// * 点按钮进出：新页面从右侧推入，下面的页面向左让开并略微压暗（macOS / iOS 的推入方式）；
/// * 安卓预测式返回：手指从屏幕边缘往里滑时，当前页面跟着手势缩小、圆角、向一侧偏移，
///   下面的上一页逐渐亮起；松手确认后当前页面从手势停下的位置继续滑出，取消则弹回原位；
/// * 系统返回键 / 三键导航：与点返回按钮相同。
///
/// [pages] 是从底到顶的页面标识；返回由父组件处理（[onPop]），本组件只负责动画。
/// 页面用标识做 key，在“底层 / 顶层”之间移动时状态（滚动位置、输入框）不会丢。
class PageStack extends StatefulWidget {
  const PageStack({super.key, required this.pages, required this.builder, required this.onPop});

  final List<Object> pages;
  final Widget Function(BuildContext context, Object page) builder;
  final VoidCallback onPop;

  @override
  State<PageStack> createState() => _PageStackState();
}

enum _Role { idle, entering, covered, leaving, under, gestureTop, gestureUnder }

class _PageStackState extends State<PageStack> with WidgetsBindingObserver, TickerProviderStateMixin {
  /// 推入 / 退出的进度（0 → 1）。
  late final AnimationController _nav = AnimationController(vsync: this, duration: Motion.page, value: 1);

  /// 预测式返回手势的进度（0 → 1，系统给出，已经过手势曲线处理）。
  late final AnimationController _gesture = AnimationController(vsync: this, duration: const Duration(milliseconds: 240));

  Object? _covered; // 推入时被盖住的页面
  Object? _leaving; // 退出时正在离开的页面
  bool _gestureActive = false;
  bool _commitPending = false;
  SwipeEdge _edge = SwipeEdge.left;

  /// 每次手势加一：上一次“取消”的回弹动画结束时，不能把新开始的手势清掉。
  int _gestureGen = 0;

  /// 手势确认时停下的进度：退出动画从这里接着走，不会跳回原位再滑出。
  double? _exitFrom;

  bool get _canGoBack => widget.pages.length > 1;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _nav.addStatusListener(_onNavStatus);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _nav.dispose();
    _gesture.dispose();
    super.dispose();
  }

  void _onNavStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed || !mounted) return;
    if (_covered == null && _leaving == null && _exitFrom == null) return;
    setState(() {
      _covered = null;
      _leaving = null;
      _exitFrom = null;
    });
  }

  @override
  void didUpdateWidget(PageStack old) {
    super.didUpdateWidget(old);
    final oldTop = old.pages.last;
    final top = widget.pages.last;
    if (oldTop == top) {
      _commitPending = false;
      return;
    }
    final reduced = VisualPrefs.reduced(context);
    final pop = widget.pages.length < old.pages.length || (old.pages.contains(top) && !widget.pages.contains(oldTop));
    _covered = null;
    _leaving = null;
    _exitFrom = null;
    if (reduced) {
      _gestureActive = false;
      _commitPending = false;
      _gesture.value = 0;
      _nav.value = 1;
      return;
    }
    if (pop) {
      _leaving = oldTop;
      if (_commitPending && _gestureActive) {
        // 预测式返回已经确认：从手势停下的位置接着滑出，时长更短（手已经“推”了一半）。
        _exitFrom = _gesture.value;
        _nav
          ..value = 0
          ..animateTo(1, duration: const Duration(milliseconds: 260), curve: Curves.easeOutCubic);
      } else {
        _nav
          ..value = 0
          ..animateTo(1, duration: Motion.page, curve: Curves.linear);
      }
    } else {
      _covered = oldTop;
      _nav
        ..value = 0
        ..animateTo(1, duration: Motion.page, curve: Curves.linear);
    }
    _gestureActive = false;
    _commitPending = false;
    _gesture.value = 0;
  }

  // -------------------------------------------------------------------------
  // 安卓预测式返回（Android 14+；targetSdk 36 默认开启）
  // -------------------------------------------------------------------------

  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) {
    if (backEvent.isButtonEvent || !_canGoBack || _covered != null || _leaving != null) return false;
    // 页面上面还压着弹层（详情、菜单、对话框）时，返回手势归弹层。
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return false;
    if (VisualPrefs.reduced(context)) return false;
    _gestureGen++;
    setState(() {
      _gestureActive = true;
      _commitPending = false;
      _edge = backEvent.swipeEdge;
      _gesture.value = backEvent.progress;
    });
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent backEvent) {
    if (!_gestureActive) return;
    _gesture.value = backEvent.progress;
  }

  @override
  void handleCancelBackGesture() {
    if (!_gestureActive) return;
    _springBack();
  }

  @override
  void handleCommitBackGesture() {
    if (!_gestureActive) return;
    _commitPending = true;
    widget.onPop();
    // 父组件没有真的返回（例如这一页不允许返回）：弹回原位，不要停在缩小的样子。
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        if (mounted && _gestureActive && _commitPending) {
          _commitPending = false;
          _springBack();
        }
      })
      ..ensureVisualUpdate();
  }

  void _springBack() {
    final gen = _gestureGen;
    _gesture.animateBack(0, duration: const Duration(milliseconds: 220), curve: Curves.easeOutCubic).whenCompleteOrCancel(() {
      if (mounted && gen == _gestureGen && _gestureActive && !_commitPending) setState(() => _gestureActive = false);
    });
  }

  // -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final pages = widget.pages;
    final top = pages.last;
    final roles = <Object, _Role>{top: _Role.idle};
    if (_leaving case final leaving?) {
      roles[top] = _Role.under;
      roles[leaving] = _Role.leaving;
    } else if (_covered case final covered?) {
      roles[covered] = _Role.covered;
      roles[top] = _Role.entering;
    } else if (_gestureActive && pages.length > 1) {
      roles[pages[pages.length - 2]] = _Role.gestureUnder;
      roles[top] = _Role.gestureTop;
    }
    final order = [if (_covered != null && !pages.contains(_covered)) _covered!, ...pages,
      if (_leaving != null && !pages.contains(_leaving)) _leaving!];
    return PopScope(
      canPop: !_canGoBack,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) widget.onPop();
      },
      child: ColoredBox(
        color: Colors.transparent,
        child: Stack(fit: StackFit.expand, children: [for (final page in order) _frame(context, page, roles[page])]),
      ),
    );
  }

  Widget _frame(BuildContext context, Object page, _Role? role) {
    final interactive = role == _Role.idle || role == _Role.entering || role == _Role.under || role == _Role.gestureTop;
    return KeyedSubtree(
      key: ValueKey<Object>(page),
      child: Offstage(
        offstage: role == null,
        child: TickerMode(
          enabled: role != null,
          child: ExcludeFocus(
            excluding: !interactive,
            child: _PageTransform(
              nav: _nav,
              gesture: _gesture,
              role: role ?? _Role.idle,
              edge: _edge,
              exitFrom: _exitFrom,
              interactive: interactive,
              child: Builder(builder: (context) => widget.builder(context, page)),
            ),
          ),
        ),
      ),
    );
  }
}

/// 每个页面外面同一套结构（变换 → 圆角裁剪 → 压暗），角色变化只改参数，页面本身不会重建状态。
class _PageTransform extends AnimatedWidget {
  _PageTransform({
    required this.nav,
    required this.gesture,
    required this.role,
    required this.edge,
    required this.exitFrom,
    required this.interactive,
    required this.child,
  }) : super(listenable: role == _Role.idle ? const AlwaysStoppedAnimation<double>(1) : Listenable.merge([nav, gesture]));

  final Animation<double> nav;
  final Animation<double> gesture;
  final _Role role;
  final SwipeEdge edge;
  final double? exitFrom;
  final bool interactive;
  final Widget child;

  static const _pushCurve = Motion.emphasized;
  static const double _parallax = 0.3;
  static const double _dim = 0.28;

  bool get _opaque => role == _Role.entering || role == _Role.leaving || role == _Role.gestureTop;

  @override
  Widget build(BuildContext context) {
    final w = MediaQuery.sizeOf(context).width;
    final sign = edge == SwipeEdge.left ? 1.0 : -1.0;
    var dx = 0.0;
    var scale = 1.0;
    var radius = 0.0;
    var scrim = 0.0;
    var shadow = 0.0;

    // 预测式返回的形态：缩到 90%、向手势一侧偏移约 1/20 屏宽、圆角 28（Material 3 规范）。
    double gestureScale(double p) => 1 - 0.1 * p;
    double gestureShift(double p) => sign * (w / 20) * p;

    switch (role) {
      case _Role.idle:
        break;
      case _Role.entering:
        final t = _pushCurve.transform(nav.value);
        dx = (1 - t) * w;
        shadow = 1 - t;
      case _Role.covered:
        final t = _pushCurve.transform(nav.value);
        dx = -_parallax * w * t;
        scrim = _dim * t;
      case _Role.leaving:
        final from = exitFrom;
        if (from == null) {
          final t = _pushCurve.transform(nav.value);
          dx = t * w;
          shadow = 1 - t;
        } else {
          // 接着手势：从缩小、偏移的状态继续朝同一侧滑出屏幕。
          final t = Curves.easeOutCubic.transform(nav.value);
          scale = gestureScale(from) + (0.9 - gestureScale(from)) * t;
          dx = gestureShift(from) + (sign * w * 1.05 - gestureShift(from)) * t;
          radius = 28 * math.max(from, 0.4);
          shadow = 1 - t;
        }
      case _Role.under:
        final t = _pushCurve.transform(nav.value);
        if (exitFrom == null) {
          dx = -_parallax * w * (1 - t);
          scrim = _dim * (1 - t);
        } else {
          final start = 1 - Curves.easeOut.transform(exitFrom!);
          dx = -_parallax * w * 0.3 * start * (1 - t);
          scrim = _dim * start * (1 - t);
        }
      case _Role.gestureTop:
        final p = gesture.value;
        scale = gestureScale(p);
        dx = gestureShift(p);
        radius = 28 * math.min(1.0, p * 3);
        shadow = p;
      case _Role.gestureUnder:
        final p = Curves.easeOut.transform(gesture.value);
        dx = -_parallax * w * 0.3 * (1 - p);
        scrim = _dim * (1 - p);
    }

    final matrix = Matrix4.translationValues(dx, 0, 0)..multiply(Matrix4.diagonal3Values(scale, scale, 1));
    return IgnorePointer(
      ignoring: !interactive,
      child: ExcludeSemantics(
        excluding: !interactive,
        child: Transform(
          transform: matrix,
          alignment: Alignment.center,
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(radius),
              boxShadow: shadow <= 0.01
                  ? null
                  : [BoxShadow(color: Colors.black.withValues(alpha: 0.28 * shadow), blurRadius: 24, offset: const Offset(-4, 0))],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(radius),
              clipBehavior: radius > 0.5 ? Clip.antiAlias : Clip.none,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // 页面本身是透明的：移动中的那一页垫一份与窗口对齐的壁纸，盖住下面那一页（槽位固定，页面状态不丢）。
                  if (_opaque) const WallpaperReplica() else const SizedBox.shrink(),
                  RepaintBoundary(child: child),
                  IgnorePointer(child: ColoredBox(color: Colors.black.withValues(alpha: scrim.clamp(0.0, 1.0)))),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
