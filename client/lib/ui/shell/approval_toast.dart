import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import '../widgets/toast.dart';
import '../widgets/fit_text.dart';
import '../widgets/orbit_loading.dart';

/// 新的原生权限请求出现在全应用统一的提示层里（和其他提示同一位置、外观与动画）；
/// 在别处处理掉、点「稍后处理」或 14 秒后自动收起。
class ApprovalToastHost extends StatefulWidget {
  const ApprovalToastHost({super.key, required this.child});
  final Widget child;

  @override
  State<ApprovalToastHost> createState() => _ApprovalToastHostState();
}

class _ApprovalToastHostState extends State<ApprovalToastHost> {
  AppController? _app;
  ToastSink? _toasts;
  final Set<String> _seen = {};
  String? _currentId;
  ToastHandle? _handle;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _toasts = Toasts.of(context);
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
    _handle?.close();
    _app?.pendingApprovals.removeListener(_onChange);
    super.dispose();
  }

  void _onChange() {
    if (!mounted) return;
    final list = _app!.pendingApprovals.value;
    if (_currentId != null && !list.any((a) => a.id == _currentId)) _dismiss();
    final fresh = list.where((a) => !_seen.contains(a.id)).toList();
    if (fresh.isEmpty) return;
    _seen.addAll(fresh.map((a) => a.id));
    final next = fresh.last;
    _handle?.close();
    _currentId = next.id;
    _handle = (_toasts ?? Toasts.of(context)).custom(
      'approval',
      (context) => _Toast(approval: next, onLater: _dismiss, onView: () => _view(next)),
      duration: const Duration(seconds: 14),
      onTimeout: () {
        _handle = null;
        _currentId = null;
      },
    );
  }

  void _dismiss() {
    _handle?.close();
    _handle = null;
    _currentId = null;
  }

  void _view(ApprovalRequest approval) {
    _dismiss();
    if (!mounted) return;
    final app = AppScope.read(context);
    final targetRoomId = approval.roomId;
    if (app.roomId != targetRoomId) {
      app.selectRoom(targetRoomId, syncProject: true);
    }
    app.showContext(ContextTab.approvals);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 审批提醒的内容：谁 · 要做什么 · 命令，一行内直接批准或拒绝。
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
      Toasts.of(context).show('提交失败：$e');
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
      child: Padding(
        padding: const EdgeInsets.only(left: 1),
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
                    FitText('${app.nameOf(a.memberId)} 请求${a.action}', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: c.text, height: 1.3)),
                    FitText(() {
                        final lines = '\n'.allMatches(a.detail.trim()).length + 1;
                        final flat = a.detail.replaceAll('\n', ' ').trim();
                        return lines > 1 ? '[$lines 行 · 点此展开] $flat' : flat;
                      }(), style: monoStyle(context, size: 11.5, color: c.textSecondary)),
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
            ? SizedBox(width: 14, height: 14, child: OrbitSpinner(color: fg))
            : Text(label, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: fg)),
      ),
    );
  }
}
