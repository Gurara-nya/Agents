import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';

/// 原生权限请求：带上发起成员、操作和路径，由用户决定。
class ApprovalCard extends StatefulWidget {
  const ApprovalCard({super.key, required this.approval, this.dense = false});
  final ApprovalRequest approval;
  final bool dense;

  @override
  State<ApprovalCard> createState() => _ApprovalCardState();
}

class _ApprovalCardState extends State<ApprovalCard> {
  String? _busy;

  Future<void> _resolve(PermissionOption o) async {
    setState(() => _busy = o.id);
    try {
      await AppScope.read(context).resolveApproval(widget.approval, o.id);
    } on Object catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('提交失败：$e')));
        setState(() => _busy = null);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final a = widget.approval;
    final roomName = app.roomById(a.roomId)?.name ?? a.roomId;
    return Container(
      padding: EdgeInsets.all(widget.dense ? 12 : 14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: c.warning.withValues(alpha: 0.45)),
        boxShadow: [BoxShadow(color: c.warning.withValues(alpha: 0.1), blurRadius: 22)],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              MemberAvatar(memberId: a.memberId, size: 32, status: MemberStatus.awaitingApproval),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${app.nameOf(a.memberId)} 请求${a.action}',
                      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: c.text),
                    ),
                    Text(
                      '$roomName · ${relativeLabel(a.createdAt)}',
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
              Tag('待审批', color: c.warning, filled: true, icon: Icons.front_hand_rounded),
            ],
          ),
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
            decoration: BoxDecoration(
              color: c.codeBg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: c.paneBorder),
            ),
            child: Text.rich(
              TextSpan(children: [
                TextSpan(text: '\$ ', style: TextStyle(color: c.textTertiary)),
                TextSpan(text: a.detail),
              ]),
              style: monoStyle(context, size: 12.5),
            ),
          ),
          if (a.cwd != null) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Icon(Icons.folder_outlined, size: 13, color: c.textTertiary),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(a.cwd!, maxLines: 1, overflow: TextOverflow.ellipsis, style: monoStyle(context, size: 11, color: c.textTertiary)),
                ),
              ],
            ),
          ],
          if (a.reason != null && !widget.dense) ...[
            const SizedBox(height: 6),
            Text(a.reason!, style: TextStyle(fontSize: 12, color: c.textSecondary)),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final o in a.options)
                _OptionButton(
                  option: o,
                  busy: _busy == o.id,
                  disabled: _busy != null,
                  onTap: () => _resolve(o),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _OptionButton extends StatelessWidget {
  const _OptionButton({required this.option, required this.busy, required this.disabled, required this.onTap});
  final PermissionOption option;
  final bool busy;
  final bool disabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final primary = option.kind == PermissionKind.allowOnce;
    final reject = !option.kind.isAllow;
    final fg = primary ? Colors.white : (reject ? c.danger : c.text);
    return Pressable(
      onTap: disabled ? null : onTap,
      pressScale: 0.94,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          gradient: primary ? const LinearGradient(colors: [Color(0xFF8D93FF), Color(0xFF6366F1)]) : null,
          color: primary ? null : (hi ? (reject ? c.danger.withValues(alpha: 0.12) : c.hover) : Colors.transparent),
          borderRadius: BorderRadius.circular(10),
          border: primary ? null : Border.all(color: reject ? c.danger.withValues(alpha: 0.45) : c.paneBorder),
          boxShadow: primary && hi ? [BoxShadow(color: const Color(0xFF6366F1).withValues(alpha: 0.45), blurRadius: 14)] : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (busy)
              SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.8, color: fg))
            else
              Icon(
                switch (option.kind) {
                  PermissionKind.allowOnce => Icons.check_rounded,
                  PermissionKind.allowAlways => Icons.done_all_rounded,
                  PermissionKind.rejectOnce || PermissionKind.rejectAlways => Icons.block_rounded,
                },
                size: 15,
                color: fg,
              ),
            const SizedBox(width: 6),
            Text(option.label, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: fg)),
          ],
        ),
      ),
    );
  }
}

/// 已处理的请求，一行显示结果。
class ResolvedApprovalRow extends StatelessWidget {
  const ResolvedApprovalRow({super.key, required this.approval});
  final ApprovalRequest approval;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final o = approval.resolvedOption;
    final allowed = o?.kind.isAllow ?? false;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          MemberAvatar(memberId: approval.memberId, size: 24, ring: false),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '${app.nameOf(approval.memberId)} · ${approval.detail}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: monoStyle(context, size: 11.5, color: c.textSecondary),
            ),
          ),
          const SizedBox(width: 8),
          Tag(o?.label ?? '已处理', color: allowed ? c.success : c.danger, filled: true),
        ],
      ),
    );
  }
}
