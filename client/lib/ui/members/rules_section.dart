import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../widgets/common.dart';
import '../widgets/segmented_pill.dart';

/// 嵌入在成员单页「权限」标签中的审批规则与固定守卫区块。
class RulesSection extends StatefulWidget {
  const RulesSection({
    super.key,
    required this.doc,
    required this.loading,
    required this.busy,
    this.error,
    required this.onSaveRules,
    required this.onRefresh,
  });

  final ApprovalRulesDoc? doc;
  final bool loading;
  final bool busy;
  final String? error;
  final Future<bool> Function(List<ApprovalRule> next) onSaveRules;
  final VoidCallback onRefresh;

  @override
  State<RulesSection> createState() => _RulesSectionState();
}

class _RulesSectionState extends State<RulesSection> {
  String _match = 'commandPrefix';
  String _decision = 'allow';
  final _patternCtrl = TextEditingController();

  @override
  void dispose() {
    _patternCtrl.dispose();
    super.dispose();
  }

  Future<void> _addRule() async {
    final doc = widget.doc;
    if (doc == null || widget.busy) return;
    final raw = _patternCtrl.text.trim();
    if (raw.isEmpty) return;
    final ApprovalRule rule;
    if (_match == 'commandPrefix') {
      final tokens = raw.split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList();
      if (tokens.isEmpty) return;
      rule = ApprovalRule(id: '', match: 'commandPrefix', decision: _decision, prefix: tokens);
    } else {
      rule = ApprovalRule(id: '', match: 'pathGlob', decision: _decision, glob: raw);
    }
    final ok = await widget.onSaveRules([...doc.rules, rule]);
    if (ok && mounted) _patternCtrl.clear();
  }

  Future<void> _removeRule(ApprovalRule target) async {
    final doc = widget.doc;
    if (doc == null || widget.busy) return;
    final next = [for (final r in doc.rules) if (!identical(r, target)) r];
    await widget.onSaveRules(next);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final doc = widget.doc;
    final allowRules = [for (final r in doc?.rules ?? const <ApprovalRule>[]) if (r.decision == 'allow') r];
    final denyRules = [for (final r in doc?.rules ?? const <ApprovalRule>[]) if (r.decision == 'deny') r];
    final askRules = [for (final r in doc?.rules ?? const <ApprovalRule>[]) if (r.decision != 'allow' && r.decision != 'deny') r];
    final guards = doc?.guards ?? const <ApprovalGuard>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionLabel(
          '本桌放行与拒绝规则',
          trailing: IconAction(
            icon: Icons.refresh_rounded,
            size: 26,
            iconSize: 15,
            tooltip: '刷新规则',
            onTap: widget.loading ? null : widget.onRefresh,
          ),
        ),
        if (widget.loading && doc == null)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 18),
            child: Center(child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))),
          )
        else ...[
          if (allowRules.isNotEmpty) ...[
            _RuleGroupLabel(label: '自动放行（${allowRules.length}）', color: c.success),
            for (final r in allowRules)
              _RuleRow(rule: r, busy: widget.busy, onDelete: () => _removeRule(r)),
            const SizedBox(height: 6),
          ],
          if (denyRules.isNotEmpty) ...[
            _RuleGroupLabel(label: '总是拒绝（${denyRules.length}）', color: c.danger),
            for (final r in denyRules)
              _RuleRow(rule: r, busy: widget.busy, onDelete: () => _removeRule(r)),
            const SizedBox(height: 6),
          ],
          if (askRules.isNotEmpty) ...[
            _RuleGroupLabel(label: '每次询问（${askRules.length}）', color: c.warning),
            for (final r in askRules)
              _RuleRow(rule: r, busy: widget.busy, onDelete: () => _removeRule(r)),
            const SizedBox(height: 6),
          ],
          if (doc != null && doc.rules.isEmpty)
            Container(
              padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 12),
              margin: const EdgeInsets.only(bottom: 8),
              decoration: BoxDecoration(
                color: c.codeBg,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: c.paneBorder),
              ),
              child: Text(
                '暂无自定义规则。可在下方添加常用命令前缀或路径规则，或在审批卡片中一键「总是允许此前缀」。',
                style: TextStyle(fontSize: 12, color: c.textSecondary, height: 1.45),
              ),
            ),
          // 新增规则
          if (doc == null)
            Container(
              padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 12),
              decoration: BoxDecoration(
                color: c.codeBg,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: c.paneBorder),
              ),
              child: Text(
                '当前宿主未启用规则列表或加载失败，点击右上角刷新重试。',
                style: TextStyle(fontSize: 12, color: c.textSecondary, height: 1.45),
              ),
            )
          else
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: c.cardHigh,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: c.paneBorder),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: SegmentedPill<String>(
                        values: const ['commandPrefix', 'pathGlob'],
                        selected: _match,
                        label: (v) => v == 'commandPrefix' ? '命令前缀' : '路径规则',
                        height: 28,
                        onChanged: (v) => setState(() => _match = v),
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 152,
                      child: SegmentedPill<String>(
                        values: const ['allow', 'deny'],
                        selected: _decision,
                        label: (v) => v == 'allow' ? '自动放行' : '总是拒绝',
                        height: 28,
                        onChanged: (v) => setState(() => _decision = v),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        decoration: BoxDecoration(
                          color: c.codeBg,
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(color: c.paneBorder),
                        ),
                        child: TextField(
                          controller: _patternCtrl,
                          style: monoStyle(context, size: 12, color: c.text),
                          onSubmitted: (_) => _addRule(),
                          decoration: InputDecoration(
                            isDense: true,
                            border: InputBorder.none,
                            contentPadding: const EdgeInsets.symmetric(vertical: 8),
                            hintText: _match == 'commandPrefix' ? '例如：pytest -q 或 git status' : '例如：tests/**',
                            hintStyle: monoStyle(context, size: 11.5, color: c.textTertiary),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.tonal(
                      onPressed: widget.busy ? null : _addRule,
                      child: widget.busy
                          ? const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.8))
                          : const Text('添加'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (widget.error != null) ...[
            const SizedBox(height: 6),
            Text(widget.error!, style: TextStyle(fontSize: 12, color: c.danger)),
          ],
          if (guards.isNotEmpty) ...[
            const SizedBox(height: 12),
            const SectionLabel('固定守卫（只读，始终优先）'),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: c.codeBg,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.paneBorder),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < guards.length; i++) ...[
                    if (i > 0) const SizedBox(height: 6),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.shield_outlined, size: 14, color: c.textSecondary),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            guards[i].text,
                            style: TextStyle(fontSize: 12, color: c.textSecondary, height: 1.4),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ],
    );
  }
}

class _RuleGroupLabel extends StatelessWidget {
  const _RuleGroupLabel({required this.label, required this.color});
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Text(label, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: color)),
      );
}

class _RuleRow extends StatelessWidget {
  const _RuleRow({required this.rule, required this.busy, required this.onDelete});
  final ApprovalRule rule;
  final bool busy;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final (String decLabel, Color decColor) = switch (rule.decision) {
      'allow' => ('自动放行', c.success),
      'deny' => ('总是拒绝', c.danger),
      _ => ('每次询问', c.warning),
    };
    return AnimatedContainer(
      duration: Motion.fast,
      margin: const EdgeInsets.only(bottom: 5),
      padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
      decoration: BoxDecoration(
        color: c.cardHigh,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.paneBorder),
      ),
      child: Row(
        children: [
          Icon(
            rule.match == 'commandPrefix' ? Icons.terminal_rounded : Icons.folder_outlined,
            size: 15,
            color: c.textSecondary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              rule.patternLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: monoStyle(context, size: 12, color: c.text),
            ),
          ),
          const SizedBox(width: 6),
          Tag(decLabel, color: decColor, filled: true),
          const SizedBox(width: 2),
          IconAction(
            icon: Icons.delete_outline_rounded,
            size: 26,
            iconSize: 15,
            tooltip: '删除此规则',
            color: c.danger,
            onTap: busy ? null : onDelete,
          ),
        ],
      ),
    );
  }
}
