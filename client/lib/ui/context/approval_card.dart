import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../sheets/approval_rules_sheet.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';

/// 审批长文本自动折叠盒：超过 [maxCollapsedLines] 行或 [collapseChars] 字符时默认收起，支持展开查看与复制。
class CollapsibleApprovalText extends StatefulWidget {
  const CollapsibleApprovalText({
    super.key,
    required this.text,
    this.prefix,
    this.mono = true,
    this.maxCollapsedLines = 3,
    this.collapseChars = 160,
    this.maxExpandedHeight = 240,
  });

  final String text;
  final String? prefix;
  final bool mono;
  final int maxCollapsedLines;
  final int collapseChars;
  final double maxExpandedHeight;

  static bool shouldCollapse(String text, {int maxLines = 3, int maxChars = 160}) {
    final trimmed = text.trim();
    if (trimmed.length > maxChars) return true;
    return '\n'.allMatches(trimmed).length + 1 > maxLines;
  }

  @override
  State<CollapsibleApprovalText> createState() => _CollapsibleApprovalTextState();
}

class _CollapsibleApprovalTextState extends State<CollapsibleApprovalText> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final trimmed = widget.text.trim();
    final lineCount = '\n'.allMatches(trimmed).length + 1;
    final isLong = CollapsibleApprovalText.shouldCollapse(
      trimmed,
      maxLines: widget.maxCollapsedLines,
      maxChars: widget.collapseChars,
    );
    final style = widget.mono
        ? monoStyle(context, size: 12.2, color: c.text)
        : TextStyle(fontSize: 12, height: 1.5, color: c.textSecondary);

    Widget content() {
      if (!isLong) {
        return SelectableText.rich(
          TextSpan(children: [
            if (widget.prefix != null) TextSpan(text: widget.prefix, style: TextStyle(color: c.textTertiary)),
            TextSpan(text: trimmed),
          ]),
          style: style,
        );
      }
      if (!_expanded) {
        return Text.rich(
          TextSpan(children: [
            if (widget.prefix != null) TextSpan(text: widget.prefix, style: TextStyle(color: c.textTertiary)),
            TextSpan(text: trimmed),
          ]),
          maxLines: widget.maxCollapsedLines,
          overflow: TextOverflow.ellipsis,
          style: style,
        );
      }
      return ConstrainedBox(
        constraints: BoxConstraints(maxHeight: widget.maxExpandedHeight),
        child: SingleChildScrollView(
          child: SelectableText.rich(
            TextSpan(children: [
              if (widget.prefix != null) TextSpan(text: widget.prefix, style: TextStyle(color: c.textTertiary)),
              TextSpan(text: trimmed),
            ]),
            style: style,
          ),
        ),
      );
    }

    return Container(
      width: double.infinity,
      padding: widget.mono ? const EdgeInsets.fromLTRB(10, 8, 8, 8) : const EdgeInsets.fromLTRB(9, 6, 8, 6),
      decoration: BoxDecoration(
        color: widget.mono
            ? c.codeBg
            : (c.isDark ? Colors.white.withValues(alpha: 0.03) : Colors.black.withValues(alpha: 0.025)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          content(),
          if (isLong) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Pressable(
                  onTap: () => setState(() => _expanded = !_expanded),
                  pressScale: 0.96,
                  builder: (context, hi, _) => Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                    decoration: BoxDecoration(
                      color: hi ? c.hover : c.accent.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _expanded ? Icons.unfold_less_rounded : Icons.unfold_more_rounded,
                          size: 13,
                          color: c.accent,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          _expanded ? '收起内容' : '展开完整审批内容（$lineCount 行 · ${trimmed.length} 字）',
                          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: c.accent),
                        ),
                      ],
                    ),
                  ),
                ),
                const Spacer(),
                IconAction(
                  icon: Icons.content_copy_rounded,
                  size: 24,
                  iconSize: 12.5,
                  tooltip: '复制完整内容',
                  onTap: () => Clipboard.setData(ClipboardData(text: trimmed)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// 原生权限请求：带上发起成员、操作和路径，由用户决定；超长命令/原因自动折叠。
class ApprovalCard extends StatefulWidget {
  const ApprovalCard({super.key, required this.approval, this.dense = false});
  final ApprovalRequest approval;
  final bool dense;

  @override
  State<ApprovalCard> createState() => _ApprovalCardState();
}

class _ApprovalCardState extends State<ApprovalCard> {
  String? _busy;
  bool _editingPrefix = false;
  late final TextEditingController _prefixCtrl = TextEditingController(
    text: _defaultPrefix(widget.approval).join(' '),
  );

  static List<String> _defaultPrefix(ApprovalRequest a) {
    final optPrefix = a.options.where((o) => o.kind == PermissionKind.allowPrefix).firstOrNull?.prefix;
    if (optPrefix != null && optPrefix.isNotEmpty) return optPrefix;
    final sug = a.suggestedRule?.prefix;
    if (sug != null && sug.isNotEmpty) return sug;
    return a.detail.trim().split(RegExp(r'\s+')).where((t) => t.isNotEmpty).take(2).toList();
  }

  static String _riskLabel(String r) => switch (r) {
        'blocked' => '高危拦截',
        'force_push' => '强推风险',
        'protected_write' => '受保护写入',
        'protected_git' => '受保护 Git',
        'command' => '执行命令',
        'fileWrite' => '文件写入',
        _ => r,
      };

  @override
  void dispose() {
    _prefixCtrl.dispose();
    super.dispose();
  }

  Future<void> _resolve(PermissionOption o) async {
    setState(() => _busy = o.id);
    try {
      List<String>? customPrefix;
      if (o.kind == PermissionKind.allowPrefix) {
        final tokens = _prefixCtrl.text.trim().split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList();
        if (tokens.isNotEmpty) customPrefix = tokens;
      }
      await AppScope.read(context).resolveApproval(widget.approval, o.id, prefix: customPrefix);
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
    final hasPrefixOpt = a.options.any((o) => o.kind == PermissionKind.allowPrefix);
    final borderTone = a.isHighRisk ? c.danger : c.warning;
    return Container(
      padding: EdgeInsets.all(widget.dense ? 12 : 14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: borderTone.withValues(alpha: 0.48)),
        boxShadow: [BoxShadow(color: borderTone.withValues(alpha: 0.1), blurRadius: 22)],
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
                      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: c.text),
                    ),
                    Text(
                      '$roomName · ${relativeLabel(a.createdAt)}',
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
              if (app.capabilities.approvalsRules || app.isDemo)
                IconAction(
                  icon: Icons.rule_rounded,
                  size: 28,
                  iconSize: 15,
                  tooltip: '管理 ${app.nameOf(a.memberId)} 的审批规则',
                  onTap: () => showApprovalRulesSheet(context, roomId: a.roomId, memberId: a.memberId),
                ),
              const SizedBox(width: 2),
              Tag(a.isHighRisk ? '高风险待审批' : '待审批', color: borderTone, filled: true, icon: Icons.front_hand_rounded),
            ],
          ),
          if (a.risk.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final r in a.risk)
                  Tag(
                    _riskLabel(r),
                    color: const {'blocked', 'force_push', 'protected_write', 'protected_git'}.contains(r)
                        ? c.danger
                        : c.warning,
                    filled: true,
                    icon: const {'blocked', 'force_push', 'protected_write', 'protected_git'}.contains(r)
                        ? Icons.gpp_bad_outlined
                        : Icons.shield_outlined,
                  ),
              ],
            ),
          ],
          const SizedBox(height: 10),
          CollapsibleApprovalText(text: a.detail, prefix: r'$ '),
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
          if (a.reason != null && a.reason!.trim().isNotEmpty && !widget.dense) ...[
            const SizedBox(height: 6),
            CollapsibleApprovalText(
              text: a.reason!,
              mono: false,
              maxCollapsedLines: 2,
              collapseChars: 120,
              maxExpandedHeight: 160,
            ),
          ],
          if (hasPrefixOpt) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Pressable(
                  onTap: () => setState(() => _editingPrefix = !_editingPrefix),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.tune_rounded, size: 13, color: c.accent),
                      const SizedBox(width: 4),
                      Text(
                        _editingPrefix ? '收起自定义前缀' : '自定义允许前缀：${_prefixCtrl.text}',
                        style: monoStyle(context, size: 11, color: c.accent),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (_editingPrefix) ...[
              const SizedBox(height: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: c.codeBg,
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(color: c.paneBorder),
                ),
                child: TextField(
                  controller: _prefixCtrl,
                  onChanged: (_) => setState(() {}),
                  style: monoStyle(context, size: 12, color: c.text),
                  decoration: InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    contentPadding: const EdgeInsets.symmetric(vertical: 7),
                    hintText: '输入允许的命令前缀词元，例如 pytest -q',
                    hintStyle: monoStyle(context, size: 11.5, color: c.textTertiary),
                  ),
                ),
              ),
            ],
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

/// F10：同成员同命令前缀的待审批批量放行条（出现 >= 2 项同类请求时显示）。
class BatchApprovalBar extends StatefulWidget {
  const BatchApprovalBar({super.key, required this.approvals});
  final List<ApprovalRequest> approvals;

  @override
  State<BatchApprovalBar> createState() => _BatchApprovalBarState();
}

class _BatchApprovalBarState extends State<BatchApprovalBar> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final groups = <String, List<ApprovalRequest>>{};
    for (final a in widget.approvals) {
      if (!a.isPending || a.isHighRisk) continue;
      final prefix = a.detail.trim().split(RegExp(r'\s+')).take(2).join(' ');
      if (prefix.isEmpty) continue;
      final key = '${a.memberId}::$prefix';
      (groups[key] ??= []).add(a);
    }
    final batches = [for (final g in groups.values) if (g.length >= 2) g];
    if (batches.isEmpty) return const SizedBox.shrink();
    final app = AppScope.of(context);
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        children: [
          for (final batch in batches)
            Container(
              padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
              decoration: BoxDecoration(
                color: c.accent.withValues(alpha: c.isDark ? 0.14 : 0.08),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.accent.withValues(alpha: 0.35)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.playlist_add_check_rounded, size: 16, color: c.accent),
                  const SizedBox(width: 6),
                  Text(
                    '${app.nameOf(batch.first.memberId)} · ${batch.first.detail.trim().split(RegExp(r'\s+')).take(2).join(' ')} (${batch.length} 项)',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.text),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      minimumSize: const Size(0, 26),
                    ),
                    onPressed: _busy
                        ? null
                        : () async {
                            setState(() => _busy = true);
                            try {
                              for (final a in batch) {
                                final opt = a.options.where((o) => o.kind == PermissionKind.allowOnce).firstOrNull;
                                if (opt != null) await app.resolveApproval(a, opt.id);
                              }
                            } finally {
                              if (mounted) setState(() => _busy = false);
                            }
                          },
                    child: const Text('一键全部允许', style: TextStyle(fontSize: 11.5)),
                  ),
                ],
              ),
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
                  PermissionKind.allowSession => Icons.verified_user_outlined,
                  PermissionKind.allowPrefix => Icons.rule_rounded,
                  PermissionKind.allowAlways => Icons.done_all_rounded,
                  PermissionKind.rejectOnce || PermissionKind.rejectAlways => Icons.block_rounded,
                },
                size: 15,
                color: fg,
              ),
            const SizedBox(width: 6),
            Text(option.label, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: fg)),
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
              '${app.nameOf(approval.memberId)} · ${approval.detail.replaceAll('\n', ' ')}',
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
