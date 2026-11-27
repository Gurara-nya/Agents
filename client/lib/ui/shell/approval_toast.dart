import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../context/approval_card.dart';

/// 新的原生权限请求从顶部滑入；处理后或超时自动收起。
class ApprovalToastHost extends StatefulWidget {
  const ApprovalToastHost({super.key, required this.child});
  final Widget child;

  @override
  State<ApprovalToastHost> createState() => _ApprovalToastHostState();
}

class _ApprovalToastHostState extends State<ApprovalToastHost> {
  AppController? _app;
  final Set<String> _seen = {};
  ApprovalRequest? _current;
  Timer? _timer;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.read(context);
    if (!identical(app, _app)) {
      _app?.pendingApprovals.removeListener(_onChange);
      _app = app;
      app.pendingApprovals.addListener(_onChange);
      WidgetsBinding.instance.addPostFrameCallback((_) => _onChange());
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _app?.pendingApprovals.removeListener(_onChange);
    super.dispose();
  }

  void _onChange() {
    if (!mounted) return;
    final list = _app!.pendingApprovals.value;
    var next = _current;
    if (next != null && !list.any((a) => a.id == next!.id)) next = null;
    final fresh = list.where((a) => !_seen.contains(a.id)).toList();
    if (fresh.isNotEmpty) {
      _seen.addAll(fresh.map((a) => a.id));
      next = fresh.last;
      _timer?.cancel();
      _timer = Timer(const Duration(seconds: 14), _dismiss);
    }
    if (!identical(next, _current)) setState(() => _current = next);
  }

  void _dismiss() {
    _timer?.cancel();
    _timer = null;
    if (mounted) setState(() => _current = null);
  }

  @override
  Widget build(BuildContext context) {
    final top = MediaQuery.paddingOf(context).top;
    return Stack(
      children: [
        Positioned.fill(child: widget.child),
        Positioned(
          top: top + 12,
          left: 12,
          right: 12,
          child: Align(
            alignment: Alignment.topCenter,
            child: AnimatedSwitcher(
              duration: Motion.slow,
              reverseDuration: Motion.medium,
              transitionBuilder: (child, a) {
                final curved = CurvedAnimation(parent: a, curve: Motion.emphasized);
                return FadeTransition(
                  opacity: curved,
                  child: SlideTransition(
                    position: Tween(begin: const Offset(0, -0.35), end: Offset.zero).animate(curved),
                    child: ScaleTransition(scale: Tween(begin: 0.96, end: 1.0).animate(curved), child: child),
                  ),
                );
              },
              child: _current == null
                  ? const SizedBox.shrink(key: ValueKey('none'))
                  : ConstrainedBox(
                      key: ValueKey(_current!.id),
                      constraints: const BoxConstraints(maxWidth: 460),
                      child: _Toast(
                        approval: _current!,
                        onLater: _dismiss,
                        onView: () {
                          _dismiss();
                          final app = AppScope.read(context);
                          if (app.roomId != _current?.roomId && _current != null) app.selectRoom(_current!.roomId);
                          app.showContext(ContextTab.approvals);
                        },
                      ),
                    ),
            ),
          ),
        ),
      ],
    );
  }
}

class _Toast extends StatelessWidget {
  const _Toast({required this.approval, required this.onLater, required this.onView});
  final ApprovalRequest approval;
  final VoidCallback onLater;
  final VoidCallback onView;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      type: MaterialType.transparency,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          boxShadow: [
            BoxShadow(color: Colors.black.withValues(alpha: c.isDark ? 0.45 : 0.15), blurRadius: 36, offset: const Offset(0, 14)),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            ApprovalCard(approval: approval, dense: true),
            const SizedBox(height: 4),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextButton(onPressed: onLater, child: Text('稍后处理', style: TextStyle(color: c.textSecondary, fontSize: 12.5))),
                TextButton(onPressed: onView, child: const Text('在面板中查看', style: TextStyle(fontSize: 12.5))),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
