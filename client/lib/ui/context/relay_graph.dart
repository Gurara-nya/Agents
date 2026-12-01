import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/decor_ticker.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/member_avatar.dart';

/// 接力图：成员围成一圈，每次交接是一条带方向的弧线，
/// 最近一次交接上有光点沿弧线流动，当前持棒者发光。
class RelayGraph extends StatefulWidget {
  const RelayGraph({super.key, required this.task});
  final TaskInfo task;

  @override
  State<RelayGraph> createState() => _RelayGraphState();
}

class _RelayGraphState extends State<RelayGraph> with DecorTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 2200));

  bool get _flowing => widget.task.status == RelayStatus.running || widget.task.status == RelayStatus.awaitingUser;

  void _sync() {
    if (_flowing && !VisualPrefs.reduced(context)) {
      if (!_c.isAnimating) _c.repeat();
    } else {
      _c.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(RelayGraph oldWidget) {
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
    final app = AppScope.of(context);
    final c = context.colors;
    final task = widget.task;
    final nodes = [userId, ...task.participantIds.where((id) => id != userId)];
    return LayoutBuilder(
      builder: (context, cons) {
        final w = cons.maxWidth;
        final h = cons.maxHeight;
        final center = Offset(w / 2, h / 2 - 6);
        final rx = math.max(40.0, w / 2 - 40);
        final ry = math.max(30.0, h / 2 - 36);
        final pos = <String, Offset>{};
        for (var i = 0; i < nodes.length; i++) {
          final a = -math.pi / 2 + math.pi * 2 * i / nodes.length;
          pos[nodes[i]] = center + Offset(rx * math.cos(a), ry * math.sin(a));
        }
        return Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned.fill(
              child: CustomPaint(
                painter: _EdgePainter(
                  anim: _c,
                  chain: task.chain,
                  pos: pos,
                  flowing: _flowing,
                  dark: c.isDark,
                  track: c.divider,
                ),
              ),
            ),
            for (final id in nodes)
              if (pos[id] case final p?)
                AnimatedPositioned(
                  duration: Motion.slow,
                  curve: Motion.emphasized,
                  left: p.dx - 30,
                  top: p.dy - 21,
                  width: 60,
                  child: _Node(
                    id: id,
                    name: app.nameOf(id),
                    holder: task.holderId == id,
                    member: app.member(id),
                  ),
                ),
          ],
        );
      },
    );
  }
}

class _Node extends StatelessWidget {
  const _Node({required this.id, required this.name, required this.holder, required this.member});
  final String id;
  final String name;
  final bool holder;
  final ValueNotifier<Member>? member;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final style = memberStyle(id);
    Widget avatar(MemberStatus? s) => AnimatedContainer(
          duration: Motion.slow,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            boxShadow: holder ? [BoxShadow(color: style.solid.withValues(alpha: 0.55), blurRadius: 22, spreadRadius: 2)] : const [],
          ),
          child: MemberAvatar(memberId: id, size: 42, status: s),
        );
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        member == null
            ? avatar(null)
            : ValueListenableBuilder<Member>(valueListenable: member!, builder: (context, m, _) => avatar(m.status)),
        const SizedBox(height: 4),
        Text(
          name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 11,
            fontWeight: holder ? FontWeight.w500 : FontWeight.w500,
            color: holder ? style.ink(c.isDark) : c.textSecondary,
          ),
        ),
      ],
    );
  }
}

class _Edge {
  _Edge(this.from, this.to, this.index);
  final String from;
  final String to;
  int index;
  int count = 1;
}

class _EdgePainter extends CustomPainter {
  _EdgePainter({
    required this.anim,
    required this.chain,
    required this.pos,
    required this.flowing,
    required this.dark,
    required this.track,
  }) : super(repaint: anim);

  final Animation<double> anim;
  final List<Handoff> chain;
  final Map<String, Offset> pos;
  final bool flowing;
  final bool dark;
  final Color track;

  static const _nodeRadius = 25.0;

  @override
  void paint(Canvas canvas, Size size) {
    final edges = <String, _Edge>{};
    for (var i = 0; i < chain.length; i++) {
      final h = chain[i];
      final key = '${h.from}>${h.to}';
      final e = edges[key];
      if (e == null) {
        edges[key] = _Edge(h.from, h.to, i);
      } else {
        e.index = i;
        e.count++;
      }
    }
    final latest = chain.length - 1;
    final sorted = edges.values.toList()..sort((a, b) => a.index.compareTo(b.index));
    for (final e in sorted) {
      final a = pos[e.from];
      final b = pos[e.to];
      if (a == null || b == null) continue;
      final d = b - a;
      final len = d.distance;
      if (len < 1) continue;
      final dir = d / len;
      final p0 = a + dir * _nodeRadius;
      final p1 = b - dir * (_nodeRadius + 4);
      final normal = Offset(-dir.dy, dir.dx);
      final ctrl = (p0 + p1) / 2 + normal * (len * 0.2);
      final isLatest = e.index == latest;
      final from = memberStyle(e.from).solid;
      final to = memberStyle(e.to).solid;
      final alpha = isLatest ? 0.95 : 0.38;

      final path = Path()
        ..moveTo(p0.dx, p0.dy)
        ..quadraticBezierTo(ctrl.dx, ctrl.dy, p1.dx, p1.dy);
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = (isLatest ? 2.4 : 1.4) + (e.count - 1) * 0.6
        ..shader = LinearGradient(
          colors: [from.withValues(alpha: alpha * 0.7), to.withValues(alpha: alpha)],
        ).createShader(Rect.fromPoints(p0, p1));
      if (isLatest) {
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 7
            ..color = to.withValues(alpha: dark ? 0.12 : 0.1)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5),
        );
      }
      canvas.drawPath(path, paint);

      // 箭头
      final tangent = _tangent(p0, ctrl, p1, 0.98);
      final tipDir = tangent / math.max(0.001, tangent.distance);
      final side = Offset(-tipDir.dy, tipDir.dx);
      final arrow = Path()
        ..moveTo(p1.dx, p1.dy)
        ..lineTo((p1 - tipDir * 8 + side * 4).dx, (p1 - tipDir * 8 + side * 4).dy)
        ..lineTo((p1 - tipDir * 8 - side * 4).dx, (p1 - tipDir * 8 - side * 4).dy)
        ..close();
      canvas.drawPath(arrow, Paint()..color = to.withValues(alpha: alpha));

      // 流动光点
      if (isLatest && flowing) {
        for (var k = 0; k < 3; k++) {
          final t = (anim.value + k / 3) % 1.0;
          final p = _point(p0, ctrl, p1, t);
          final color = Color.lerp(from, to, t)!;
          final fade = math.sin(t * math.pi);
          canvas.drawCircle(
            p,
            5,
            Paint()
              ..color = color.withValues(alpha: 0.35 * fade)
              ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
          );
          canvas.drawCircle(p, 2.4, Paint()..color = Color.lerp(color, Colors.white, 0.4)!.withValues(alpha: fade));
        }
      }
    }
  }

  static Offset _point(Offset p0, Offset c, Offset p1, double t) {
    final u = 1 - t;
    return p0 * (u * u) + c * (2 * u * t) + p1 * (t * t);
  }

  static Offset _tangent(Offset p0, Offset c, Offset p1, double t) => (c - p0) * (2 * (1 - t)) + (p1 - c) * (2 * t);

  @override
  bool shouldRepaint(_EdgePainter old) =>
      old.chain != chain || old.pos.toString() != pos.toString() || old.flowing != flowing || old.dark != dark;
}
