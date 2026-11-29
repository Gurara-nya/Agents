import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../../data/models.dart';
import '../sheets/member_admin.dart';
import '../widgets/common.dart';

/// 成员单页「角色」标签：所有圆桌共用的名称、标识色、职责说明、每轮指令与别名。
class RoleTab extends StatefulWidget {
  const RoleTab({
    super.key,
    required this.profile,
    required this.nameCtrl,
    required this.descCtrl,
    required this.instCtrl,
    required this.color,
    required this.aliases,
    this.aliasError,
    required this.busy,
    required this.onColorChanged,
    required this.onAliasesChanged,
    this.onArchive,
  });

  final MemberProfile profile;
  final TextEditingController nameCtrl;
  final TextEditingController descCtrl;
  final TextEditingController instCtrl;
  final String? color;
  final List<String> aliases;
  final String? aliasError;
  final bool busy;
  final ValueChanged<String?> onColorChanged;
  final ValueChanged<List<String>> onAliasesChanged;
  final VoidCallback? onArchive;

  @override
  State<RoleTab> createState() => _RoleTabState();
}

class _RoleTabState extends State<RoleTab> {
  final _aliasInputCtrl = TextEditingController();

  @override
  void dispose() {
    _aliasInputCtrl.dispose();
    super.dispose();
  }

  void _addAlias() {
    final raw = _aliasInputCtrl.text.trim();
    if (raw.isEmpty) return;
    final parts = raw.split(RegExp(r'[,，\s]+')).where((s) => s.trim().isNotEmpty).toList();
    final next = List<String>.of(widget.aliases);
    for (final p in parts) {
      if (!next.any((e) => e.toLowerCase() == p.toLowerCase())) {
        next.add(p);
      }
    }
    _aliasInputCtrl.clear();
    widget.onAliasesChanged(next);
  }

  void _removeAlias(String a) {
    widget.onAliasesChanged([for (final x in widget.aliases) if (x != a) x]);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Tag('所有圆桌共用', color: c.info, filled: true, icon: Icons.public_rounded),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '角色名称、职责、每轮指令与别名会在该成员加入的所有圆桌同步生效。',
                style: TextStyle(fontSize: 11.5, color: c.textTertiary),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        const SectionLabel('名称'),
        TextField(
          controller: widget.nameCtrl,
          style: TextStyle(fontSize: 13.5, color: c.text),
          decoration: InputDecoration(
            isDense: true,
            hintText: '例如：Sol',
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          ),
        ),
        const SizedBox(height: 12),
        const SectionLabel('标识色'),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final hex in memberPalette)
              GestureDetector(
                onTap: () => widget.onColorChanged(widget.color == hex ? null : hex),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 140),
                  width: 26,
                  height: 26,
                  decoration: BoxDecoration(
                    color: _parseHex(hex),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: widget.color == hex ? c.text : Colors.transparent,
                      width: 2,
                    ),
                  ),
                  child: widget.color == hex
                      ? const Icon(Icons.check_rounded, size: 15, color: Colors.white)
                      : null,
                ),
              ),
          ],
        ),
        const SizedBox(height: 12),
        const SectionLabel('别名'),
        Text(
          '别的叫法，例如 6.2sol、小索；能力请写在职责说明里',
          style: TextStyle(fontSize: 11.5, color: c.textTertiary),
        ),
        const SizedBox(height: 6),
        if (widget.aliases.isNotEmpty) ...[
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final a in widget.aliases)
                InputChip(
                  label: Text(a, style: const TextStyle(fontSize: 12)),
                  onDeleted: () => _removeAlias(a),
                  visualDensity: VisualDensity.compact,
                ),
            ],
          ),
          const SizedBox(height: 6),
        ],
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _aliasInputCtrl,
                onSubmitted: (_) => _addAlias(),
                style: TextStyle(fontSize: 12.5, color: c.text),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '输入别名后按回车添加…',
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.tonal(
              onPressed: _addAlias,
              child: const Text('添加'),
            ),
          ],
        ),
        if (widget.aliasError != null && widget.aliasError!.isNotEmpty) ...[
          const SizedBox(height: 6),
          Row(
            children: [
              Icon(Icons.error_outline_rounded, size: 14, color: c.danger),
              const SizedBox(width: 5),
              Expanded(child: Text(widget.aliasError!, style: TextStyle(fontSize: 12, color: c.danger))),
            ],
          ),
        ],
        const SizedBox(height: 14),
        const SectionLabel('职责说明'),
        TextField(
          controller: widget.descCtrl,
          minLines: 2,
          maxLines: 4,
          style: TextStyle(fontSize: 12.5, color: c.text, height: 1.45),
          decoration: InputDecoration(
            isDense: true,
            hintText: '简述该成员擅长的领域、能力与在圆桌里的定位…',
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            contentPadding: const EdgeInsets.all(10),
          ),
        ),
        const SizedBox(height: 14),
        const SectionLabel('每轮指令（系统提示）'),
        TextField(
          controller: widget.instCtrl,
          minLines: 3,
          maxLines: 7,
          style: TextStyle(fontSize: 12.5, color: c.text, height: 1.5),
          decoration: InputDecoration(
            isDense: true,
            hintText: '每次唤醒该成员时自动附带的工作纪律与输出规范…',
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            contentPadding: const EdgeInsets.all(10),
          ),
        ),
        if (!widget.profile.builtin && widget.onArchive != null) ...[
          const SizedBox(height: 18),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: c.danger.withValues(alpha: c.isDark ? 0.1 : 0.06),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: c.danger.withValues(alpha: 0.3)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('归档角色', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.danger)),
                      Text(
                        '归档后不再出现在邀请列表里，历史消息仍可追溯，可随时恢复。',
                        style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(foregroundColor: c.danger),
                  onPressed: widget.busy ? null : widget.onArchive,
                  child: const Text('归档角色'),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Color _parseHex(String hex) {
    final clean = hex.replaceFirst('#', '');
    return Color(int.parse('FF$clean', radix: 16));
  }
}
