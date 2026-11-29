import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/glass.dart';
import '../widgets/member_avatar.dart';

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
          // 停在标题栏下方，不遮住圆桌标题和右上角工具。
          top: top + (MediaQuery.sizeOf(context).width < 720 ? 64 : 76),
          left: 12,
          right: 12,
          child: Align(
            alignment: Alignment.topCenter,
            child: AnimatedSwitcher(
              duration: Motion.slow,
              reverseDuration: Motion.medium,
              // 从顶部弹入（不用透明度：玻璃在半透明图层里会失去模糊）。
              transitionBuilder: (child, a) {
                final curved = CurvedAnimation(parent: a, curve: Motion.spring, reverseCurve: Curves.easeInCubic);
                return SlideTransition(
                  position: Tween(begin: const Offset(0, -1.6), end: Offset.zero).animate(curved),
                  child: ScaleTransition(scale: Tween(begin: 0.9, end: 1.0).animate(curved), child: child),
                );
              },
              child: _current == null
                  ? const SizedBox.shrink(key: ValueKey('none'))
                  : ConstrainedBox(
                      key: ValueKey(_current!.id),
                      constraints: const BoxConstraints(maxWidth: 560),
                      child: _Toast(
                        approval: _current!,
                        onLater: _dismiss,
                        onView: () {
                          final targetRoomId = _current?.roomId;
                          _dismiss();
                          final app = AppScope.read(context);
                          if (targetRoomId != null && app.roomId != targetRoomId) {
                            app.selectRoom(targetRoomId, syncProject: true);
                          }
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

/// 紧凑的玻璃提醒胶囊：谁 · 要做什么 · 命令，一行内直接批准或拒绝。
class _Toast extends StatefulWidget {
  const _Toast({required this.approval, required this.onLater, required this.onView});
  final ApprovalRequest approval;
  final VoidCallback onLater;
  final VoidCallback onView;

  @override
  State<_Toast> createState() => _ToastState();
}

class _ToastState extends State<_Toast> {
  String? _busy;

  Future<void> _resolve(PermissionOption o) async {
    setState(() => _busy = o.id);
    try {
      await AppScope.read(context).resolveApproval(widget.approval, o.id);
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => _busy = null);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('提交失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final a = widget.approval;
    final allow = a.options.where((o) => o.kind == PermissionKind.allowOnce).firstOrNull;
    final reject = a.options.where((o) => !o.kind.isAllow).firstOrNull;
    return Material(
      type: MaterialType.transparency,
      child: LiquidGlass(
        radius: 24,
        elevation: 1.8,
        interactive: true,
        padding: const EdgeInsets.fromLTRB(8, 7, 7, 7),
        child: Row(
          children: [
            MemberAvatar(memberId: a.memberId, size: 34, status: MemberStatus.awaitingApproval),
            const SizedBox(width: 10),
            Expanded(
              child: Pressable(
                onTap: widget.onView,
                tooltip: '在协作面板里查看完整请求',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '${app.nameOf(a.memberId)} 请求${a.action}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: c.text, height: 1.3),
                    ),
                    Text(
                      () {
                        final lines = '\n'.allMatches(a.detail.trim()).length + 1;
                        final flat = a.detail.replaceAll('\n', ' ').trim();
                        return lines > 1 ? '[$lines 行 · 点此展开] $flat' : flat;
                      }(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: monoStyle(context, size: 11.5, color: c.textSecondary),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            if (reject != null)
              _ToastButton(
                label: reject.label,
                busy: _busy == reject.id,
                onTap: _busy == null ? () => _resolve(reject) : null,
              ),
            if (allow != null) ...[
              const SizedBox(width: 6),
              _ToastButton(
                label: allow.label,
                primary: true,
                busy: _busy == allow.id,
                onTap: _busy == null ? () => _resolve(allow) : null,
              ),
            ],
            const SizedBox(width: 2),
            IconAction(icon: Icons.close_rounded, size: 30, iconSize: 16, tooltip: '稍后处理', onTap: widget.onLater),
          ],
        ),
      ),
    );
  }
}

class _ToastButton extends StatelessWidget {
  const _ToastButton({required this.label, required this.onTap, this.primary = false, this.busy = false});
  final String label;
  final VoidCallback? onTap;
  final bool primary;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = primary ? Colors.white : c.text;
    return Pressable(
      onTap: onTap,
      pressScale: 0.92,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: primary
              ? Color.lerp(c.accent, Colors.white, hi ? 0.12 : 0)
              : (hi ? c.hover : (c.isDark ? Colors.white.withValues(alpha: 0.08) : Colors.black.withValues(alpha: 0.05))),
          borderRadius: BorderRadius.circular(16),
        ),
        child: busy
            ? SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.8, color: fg))
            : Text(label, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: fg)),
      ),
    );
  }
}
