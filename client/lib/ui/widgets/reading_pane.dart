import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import 'common.dart';

/// Long prose keeps its own selection and scroll offset. Short paragraphs
/// shrink to their natural height and leave gestures to the parent list.
class ReadingPane extends StatelessWidget {
  const ReadingPane({super.key, required this.child, this.maxHeight = 280, this.follow = false});

  final Widget child;
  final double maxHeight;
  final bool follow;

  @override
  Widget build(BuildContext context) {
    final height = (MediaQuery.sizeOf(context).height - MediaQuery.viewInsetsOf(context).bottom) * .38;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: height.clamp(96.0, maxHeight)),
      child: FollowScroll(
        active: follow,
        builder: (controller) => ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: Scrollbar(
            controller: controller,
            thickness: 3,
            radius: const Radius.circular(6),
            child: SingleChildScrollView(
              controller: controller,
              primary: false,
              physics: const ClampingScrollPhysics(),
              padding: const EdgeInsets.only(right: 6),
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

/// React to layout changes, including asynchronous text and lazy list
/// estimates, without restarting an animation on every token.
class FollowScroll extends StatefulWidget {
  const FollowScroll({super.key, required this.active, required this.builder, this.onPause});
  final bool active;
  final Widget Function(ScrollController controller) builder;
  final VoidCallback? onPause;

  @override
  State<FollowScroll> createState() => _FollowScrollState();
}

class _FollowScrollState extends State<FollowScroll> {
  final _scroll = ScrollController(keepScrollOffset: false);
  bool _paused = false;
  bool _scheduled = false;
  bool _animating = false;
  bool _initial = true;

  @override
  void didUpdateWidget(FollowScroll oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active == widget.active) return;
    _paused = false;
    if (widget.active) {
      _schedule();
    } else if (_animating && _scroll.hasClients) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _animating && !widget.active && _scroll.hasClients) _scroll.jumpTo(_scroll.offset);
      });
    }
  }

  void _schedule() {
    if (!widget.active || _paused || _scheduled || _animating) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      _scheduled = false;
      if (!mounted || !widget.active || _paused || !_scroll.hasClients) return;
      final pos = _scroll.position;
      final jump = _initial || VisualPrefs.reduced(context);
      _initial = false;
      if (!pos.hasContentDimensions || pos.extentAfter < 1) return;
      if (jump) {
        pos.jumpTo(pos.maxScrollExtent);
      } else {
        _animating = true;
        await pos.animateTo(
          pos.maxScrollExtent,
          duration: const Duration(milliseconds: 190),
          curve: Curves.easeOutCubic,
        );
        _animating = false;
        if (mounted && _scroll.hasClients && _scroll.position.extentAfter >= 1) _schedule();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  Widget build(BuildContext context) => NotificationListener<ScrollMetricsNotification>(
    onNotification: (n) {
      if (n.depth == 0) _schedule();
      return false;
    },
    child: NotificationListener<UserScrollNotification>(
      onNotification: (n) {
        if (n.metrics.axis == Axis.vertical && n.direction == ScrollDirection.forward && widget.active && !_paused) {
          _paused = true;
          widget.onPause?.call();
        }
        return false;
      },
      child: widget.builder(_scroll),
    ),
  );

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }
}

class FollowLatestButton extends StatelessWidget {
  const FollowLatestButton({super.key, required this.active, required this.onTap, this.compact = false});
  final bool active;
  final VoidCallback onTap;

  /// 窄屏只显示图标（说明在长按提示里）。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = active ? c.accent : c.textSecondary;
    return Pressable(
      onTap: onTap,
      tooltip: active ? '暂停跟随最新' : '跟随最新',
      pressScale: 0.95,
      builder: (context, hi, _) => AnimatedContainer(
        duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.fast,
        padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 4.5),
        decoration: BoxDecoration(
          color: active
              ? c.accent.withValues(alpha: hi ? 0.22 : 0.14)
              : (hi
                    ? c.hover
                    : (c.isDark ? Colors.white.withValues(alpha: 0.05) : Colors.black.withValues(alpha: 0.04))),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(color: active ? c.accent.withValues(alpha: 0.45) : c.paneBorder),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.vertical_align_bottom_rounded, size: compact ? 16 : 13.5, color: fg),
            if (!compact) ...[
              const SizedBox(width: 4),
              Text(
                '跟随最新',
                style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: fg),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
