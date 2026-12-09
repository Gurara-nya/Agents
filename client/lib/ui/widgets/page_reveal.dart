import 'package:flutter/widgets.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import 'flow_loading.dart';

/// Let the native window present a small first frame before starting the animated connection form.
class StartupSurface extends StatefulWidget {
  const StartupSurface({super.key, required this.dark, required this.child});
  final bool dark;
  final Widget child;

  @override
  State<StartupSurface> createState() => _StartupSurfaceState();
}

class _StartupSurfaceState extends State<StartupSurface> {
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.waitUntilFirstFrameRasterized.then((_) {
      if (mounted) setState(() => _ready = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_ready) return widget.child;
    final colors = widget.dark ? AppColors.dark : AppColors.light;
    return ColoredBox(
      color: colors.bg,
      child: Center(
        child: FlowMark(phase: const AlwaysStoppedAnimation<double>(.32), start: colors.accent, end: colors.info),
      ),
    );
  }
}

/// Reveal one stationary page. Only the solid foreground color animates.
class PageReveal extends StatefulWidget {
  const PageReveal({super.key, required this.child, this.ready = true, this.scene});
  final Widget child;
  final bool ready;
  final Object? scene;

  @override
  State<PageReveal> createState() => _PageRevealState();
}

class _PageRevealState extends State<PageReveal> with SingleTickerProviderStateMixin {
  late final _animation = AnimationController(vsync: this, duration: Motion.medium);
  bool _started = false;

  @override
  void initState() {
    super.initState();
    if (widget.scene != null) {
      _animation.value = 1;
      _started = true;
    }
  }

  void _start() {
    if (!widget.ready) return;
    if (VisualPrefs.reduced(context)) {
      _animation.value = 1;
      _started = true;
    } else if (!_started) {
      _started = true;
      _animation.forward(from: 0);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _start();
  }

  @override
  void didUpdateWidget(PageReveal old) {
    super.didUpdateWidget(old);
    if (old.scene != widget.scene) _started = false;
    _start();
  }

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.passthrough,
    children: [
      RepaintBoundary(child: widget.child),
      Positioned.fill(
        child: IgnorePointer(
          child: AnimatedBuilder(
            animation: _animation,
            builder: (context, _) {
              if (_animation.isCompleted) return const SizedBox.shrink();
              return ColoredBox(
                color: context.colors.bg.withValues(alpha: 1 - Motion.emphasizedDecel.transform(_animation.value)),
              );
            },
          ),
        ),
      ),
    ],
  );
}
