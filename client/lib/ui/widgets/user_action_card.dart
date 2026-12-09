import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import 'common.dart';
import 'fit_text.dart';
import 'member_avatar.dart';

enum UserActionTone { accent, info, warning, danger, success }

enum UserActionButtonKind { primary, tonal, outlined, danger, subtle }

/// 统一待办/决策卡片底座：收敛权限审批、模型提问、执行计划门禁与指挥者等待项的视觉骨架与按钮条。
class UserActionCard extends StatelessWidget {
  const UserActionCard({
    super.key,
    required this.leading,
    required this.title,
    this.subtitle,
    required this.badgeLabel,
    this.badgeIcon,
    this.tone = UserActionTone.accent,
    this.headerTrailing,
    this.tags = const [],
    this.body,
    this.error,
    this.actions,
    this.dense = false,
    this.highlightBorder = true,
  });

  final Widget leading;
  final String title;
  final String? subtitle;
  final String badgeLabel;
  final IconData? badgeIcon;
  final UserActionTone tone;
  final Widget? headerTrailing;
  final List<Widget> tags;
  final Widget? body;
  final String? error;
  final Widget? actions;
  final bool dense;
  final bool highlightBorder;

  static Color toneColor(AppColors c, UserActionTone tone) => switch (tone) {
        UserActionTone.accent => c.accent,
        UserActionTone.info => c.info,
        UserActionTone.warning => c.warning,
        UserActionTone.danger => c.danger,
        UserActionTone.success => c.success,
      };

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final tint = toneColor(c, tone);
    return Container(
      padding: EdgeInsets.all(dense ? 11 : 14),
      decoration: BoxDecoration(
        color: c.cardHigh,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: tint.withValues(alpha: highlightBorder ? 0.46 : 0.24),
        ),
        boxShadow: highlightBorder
            ? [BoxShadow(color: tint.withValues(alpha: c.isDark ? 0.12 : 0.08), blurRadius: 18)]
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          // 窄（手机）时类型标签和右侧按钮移到标题上方，标题、副标题用满整行，不再被挤成省略号。
          LayoutBuilder(builder: (context, box) {
            final narrow = box.maxWidth < 440;
            final titleText = FitText(
              title,
              maxLines: narrow ? 3 : 2,
              style: TextStyle(fontSize: dense ? 13 : 13.5, fontWeight: FontWeight.w600, color: c.text),
            );
            final subtitleText = subtitle != null && subtitle!.isNotEmpty
                ? FitText(subtitle!, style: TextStyle(fontSize: 11.5, color: c.textTertiary))
                : null;
            final badge = Tag(badgeLabel, color: tint, filled: true, icon: badgeIcon);
            if (narrow) {
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  leading,
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(children: [
                          badge,
                          const Spacer(),
                          ?headerTrailing,
                        ]),
                        const SizedBox(height: 5),
                        titleText,
                        ?subtitleText,
                      ],
                    ),
                  ),
                ],
              );
            }
            return Row(
              children: [
                leading,
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [titleText, ?subtitleText],
                  ),
                ),
                if (headerTrailing != null) ...[
                  const SizedBox(width: 6),
                  headerTrailing!,
                ],
                const SizedBox(width: 6),
                badge,
              ],
            );
          }),
          if (tags.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(spacing: 6, runSpacing: 4, children: tags),
          ],
          if (body != null) ...[
            SizedBox(height: dense ? 8 : 10),
            body!,
          ],
          if (error != null && error!.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(error!, style: TextStyle(fontSize: 12, color: c.danger)),
          ],
          if (actions != null) ...[
            SizedBox(height: dense ? 10 : 12),
            actions!,
          ],
        ],
      ),
    );
  }
}

/// 统一待办卡片操作按钮（主操作 / 柔和选项 / 边框 / 危险拒绝 / 文本取消）。
class UserActionButton extends StatelessWidget {
  const UserActionButton({
    super.key,
    required this.label,
    required this.onTap,
    this.kind = UserActionButtonKind.outlined,
    this.icon,
    this.busy = false,
    this.disabled = false,
  });

  final String label;
  final VoidCallback? onTap;
  final UserActionButtonKind kind;
  final IconData? icon;
  final bool busy;
  final bool disabled;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final active = !disabled && !busy && onTap != null;
    final fg = switch (kind) {
      UserActionButtonKind.primary => Colors.white,
      UserActionButtonKind.tonal => c.accent,
      UserActionButtonKind.danger => c.danger,
      UserActionButtonKind.subtle => c.textSecondary,
      UserActionButtonKind.outlined => c.text,
    };

    return Pressable(
      onTap: active ? onTap : null,
      pressScale: 0.95,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          gradient: kind == UserActionButtonKind.primary
              ? LinearGradient(colors: [Color.lerp(c.accent, Colors.white, hi ? 0.18 : 0.1)!, c.accent])
              : null,
          color: switch (kind) {
            UserActionButtonKind.primary => null,
            UserActionButtonKind.tonal => c.accent.withValues(alpha: hi ? 0.22 : 0.14),
            UserActionButtonKind.danger => hi ? c.danger.withValues(alpha: 0.12) : Colors.transparent,
            UserActionButtonKind.subtle => hi ? c.hover : Colors.transparent,
            UserActionButtonKind.outlined => hi ? c.hover : Colors.transparent,
          },
          borderRadius: BorderRadius.circular(10),
          border: switch (kind) {
            UserActionButtonKind.primary || UserActionButtonKind.subtle => null,
            UserActionButtonKind.tonal => Border.all(color: c.accent.withValues(alpha: 0.35)),
            UserActionButtonKind.danger => Border.all(color: c.danger.withValues(alpha: 0.45)),
            UserActionButtonKind.outlined => Border.all(color: c.paneBorder),
          },
          boxShadow: kind == UserActionButtonKind.primary && hi
              ? [BoxShadow(color: c.accent.withValues(alpha: 0.38), blurRadius: 12)]
              : null,
        ),
        child: Opacity(
          opacity: disabled && !busy ? 0.55 : 1,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (busy)
                SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.8, color: fg))
              else if (icon != null)
                Icon(icon, size: 15, color: fg),
              if (busy || icon != null) const SizedBox(width: 6),
              Text(label, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: fg)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 指挥者待确认/裁决卡（基于统一的 UserActionCard，支持快捷选项与自由文字回复）。
class RunUserItemCard extends StatefulWidget {
  const RunUserItemCard({
    super.key,
    required this.item,
    required this.busy,
    required this.onOption,
    this.onText,
    this.dense = false,
  });

  final RunUserItem item;
  final bool busy;
  final ValueChanged<String> onOption;
  final ValueChanged<String>? onText;
  final bool dense;

  @override
  State<RunUserItemCard> createState() => _RunUserItemCardState();
}

class _RunUserItemCardState extends State<RunUserItemCard> {
  final _customCtrl = TextEditingController();
  bool _showCustom = false;

  @override
  void dispose() {
    _customCtrl.dispose();
    super.dispose();
  }

  void _submitCustom() {
    final text = _customCtrl.text.trim();
    if (text.isEmpty || widget.busy) return;
    if (widget.onText != null) {
      widget.onText!(text);
    } else {
      widget.onOption(text);
    }
    _customCtrl.clear();
    setState(() => _showCustom = false);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final item = widget.item;
    final options = item.options.isEmpty ? const ['确认继续', '暂缓'] : item.options;

    return UserActionCard(
      dense: widget.dense,
      tone: item.blocking ? UserActionTone.warning : UserActionTone.accent,
      leading: MemberAvatar(memberId: orchestratorId, size: widget.dense ? 26 : 30, ring: item.blocking),
      title: item.title.isNotEmpty ? item.title : item.question,
      subtitle: item.createdAt != null ? '指挥者 · ${relativeLabel(item.createdAt!)}' : '指挥者',
      badgeLabel: item.kindLabel,
      badgeIcon: item.blocking ? Icons.priority_high_rounded : Icons.help_outline_rounded,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (item.title.isNotEmpty && item.question.isNotEmpty)
            Text(item.question, style: TextStyle(fontSize: 12.5, height: 1.45, color: c.textSecondary)),
          if (_showCustom) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: c.codeBg,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: c.paneBorder),
              ),
              child: TextField(
                controller: _customCtrl,
                onSubmitted: (_) => _submitCustom(),
                style: TextStyle(fontSize: 12.5, color: c.text),
                decoration: InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                  contentPadding: const EdgeInsets.symmetric(vertical: 8),
                  hintText: '输入你的补充意见或裁决说明…',
                  hintStyle: TextStyle(fontSize: 12, color: c.textTertiary),
                ),
              ),
            ),
          ],
        ],
      ),
      actions: Wrap(
        spacing: 8,
        runSpacing: 6,
        alignment: WrapAlignment.end,
        children: [
          for (var i = 0; i < options.length; i++)
            UserActionButton(
              label: options[i],
              kind: i == 0 ? UserActionButtonKind.primary : UserActionButtonKind.outlined,
              icon: i == 0 ? Icons.check_rounded : null,
              disabled: widget.busy,
              onTap: () => widget.onOption(options[i]),
            ),
          if (widget.onText != null)
            UserActionButton(
              label: _showCustom ? '发送说明' : '补充说明',
              kind: _showCustom ? UserActionButtonKind.tonal : UserActionButtonKind.subtle,
              icon: _showCustom ? Icons.send_rounded : Icons.edit_outlined,
              disabled: widget.busy,
              onTap: () {
                if (_showCustom) {
                  _submitCustom();
                } else {
                  setState(() => _showCustom = true);
                }
              },
            ),
        ],
      ),
    );
  }
}
