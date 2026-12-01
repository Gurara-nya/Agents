import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/decor_ticker.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import 'common.dart';

/// 成员头像：渐变球 + 状态环。
///
/// 忙碌时状态环旋转发光，等待审批时琥珀色呼吸，排队时变成虚线并显示排队数。
class MemberAvatar extends StatefulWidget {
  const MemberAvatar({
    super.key,
    required this.memberId,
    this.name,
    this.status,
    this.size = 36,
    this.queued = 0,
    this.ring = true,
    this.dimmed = false,
  });

  final String memberId;
  final String? name;
  final MemberStatus? status;
  final double size;
  final int queued;
  final bool ring;
  final bool dimmed;

  @override
  State<MemberAvatar> createState() => _MemberAvatarState();
}

class _MemberAvatarState extends State<MemberAvatar> with DecorTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1700));

  bool get _animated =>
      widget.ring && ((widget.status?.isBusy ?? false) || widget.status == MemberStatus.awaitingApproval);

  void _sync() {
    if (_animated && !VisualPrefs.reduced(context)) {
      if (!_c.isAnimating) _c.repeat();
    } else if (_c.isAnimating) {
      _c.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(MemberAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final style = memberStyle(widget.memberId, name: widget.name);
    final s = widget.size;
    final ringW = widget.ring ? math.max(1.6, s * 0.055) : 0.0;
    final gap = widget.ring ? math.max(1.6, s * 0.06) : 0.0;
    final inner = s - 2 * (ringW + gap);
    final busy = widget.status?.isBusy ?? false;
    final isUser = widget.memberId == userId;

    final core = AnimatedContainer(
      duration: Motion.medium,
      width: inner,
      height: inner,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: style.gradient,
        ),
        boxShadow: [
          BoxShadow(
            color: style.solid.withValues(alpha: busy ? 0.55 : 0.22),
            blurRadius: busy ? inner * 0.7 : inner * 0.3,
          ),
        ],
      ),
      child: Text(
        style.glyph,
        style: TextStyle(
          color: isUser ? const Color(0xFF1B2030) : Colors.white,
          fontSize: inner * (isUser ? 0.42 : 0.46),
          fontWeight: FontWeight.w600,
          height: 1,
          shadows: isUser ? null : [Shadow(color: Colors.black.withValues(alpha: 0.25), blurRadius: 4)],
        ),
      ),
    );

    Widget w = SizedBox.square(
      dimension: s,
      child: CustomPaint(
        painter: widget.ring
            ? _RingPainter(
                anim: _c,
                status: widget.status,
                style: style,
                width: ringW,
                warning: c.warning,
                track: c.textTertiary.withValues(alpha: 0.4),
              )
            : null,
        child: Center(child: core),
      ),
    );

    if (widget.queued > 0 || widget.status == MemberStatus.offline || widget.status == MemberStatus.error) {
      w = Stack(
        clipBehavior: Clip.none,
        children: [
          w,
          if (widget.status == MemberStatus.offline || widget.status == MemberStatus.error)
            Positioned(
              right: 0,
              bottom: 0,
              child: Container(
                width: s * 0.28,
                height: s * 0.28,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: widget.status == MemberStatus.error ? c.danger : c.textTertiary,
                  border: Border.all(color: c.paneSolid, width: 2),
                ),
              ),
            ),
          if (widget.queued > 0)
            Positioned(right: -5, top: -5, child: CountBadge(widget.queued, small: true, color: c.info)),
        ],
      );
    }
    if (widget.dimmed) w = Opacity(opacity: 0.45, child: w);
    return w;
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter({
    required this.anim,
    required this.status,
    required this.style,
    required this.width,
    required this.warning,
    required this.track,
  }) : super(repaint: anim);

  final Animation<double> anim;
  final MemberStatus? status;
  final MemberStyle style;
  final double width;
  final Color warning;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(width / 2);
    final p = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round;
    final st = status;
    if (st != null && st.isBusy) {
      p.shader = SweepGradient(
        colors: [
          style.solid.withValues(alpha: 0),
          style.solid,
          style.deep,
          style.solid.withValues(alpha: 0),
        ],
        stops: const [0, 0.45, 0.8, 1],
        transform: GradientRotation(anim.value * math.pi * 2),
      ).createShader(rect);
      canvas.drawOval(rect, p);
      return;
    }
    switch (st) {
      case MemberStatus.awaitingApproval:
        final pulse = 0.5 + 0.5 * math.sin(anim.value * math.pi * 4);
        p.color = warning.withValues(alpha: 0.4 + 0.6 * pulse);
        canvas.drawOval(rect, p);
      case MemberStatus.queued:
        p.color = style.solid.withValues(alpha: 0.6);
        const n = 10;
        for (var i = 0; i < n; i++) {
          canvas.drawArc(rect, i * math.pi * 2 / n, math.pi * 2 / n * 0.5, false, p);
        }
      case MemberStatus.offline:
      case MemberStatus.error:
        p.color = track;
        canvas.drawOval(rect, p);
      default:
        p.color = style.solid.withValues(alpha: 0.32);
        canvas.drawOval(rect, p);
    }
  }

  @override
  bool shouldRepaint(_RingPainter old) =>
      old.status != status || old.style != style || old.width != width || old.warning != warning;
}
