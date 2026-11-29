import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../widgets/common.dart';
import '../widgets/segmented_pill.dart';
import 'rules_section.dart';

/// 成员单页「权限」标签：5 档人话权限单选 + 当前生效摘要 + 内嵌规则与固定守卫 + 生效优先级 + 折叠「高级」区。
class PermissionTab extends StatefulWidget {
  const PermissionTab({
    super.key,
    required this.vendor,
    this.isCustomAcp = false,
    required this.model,
    required this.settings,
    required this.options,
    required this.supportsAgentPage,
    required this.selectedPreset,
    required this.planGate,
    required this.isolation,
    required this.agentNameCtrl,
    required this.approvalsReviewer,
    required this.rulesDoc,
    required this.rulesLoading,
    required this.rulesBusy,
    this.rulesError,
    required this.onPresetChanged,
    required this.onPlanGateChanged,
    required this.onIsolationChanged,
    required this.onApprovalsReviewerChanged,
    required this.onSaveRules,
    required this.onRefreshRules,
  });

  final Vendor vendor;
  final bool isCustomAcp;
  final String model;
  final AgentSettings? settings;
  final AgentOptions? options;
  final bool supportsAgentPage;
  final String selectedPreset;
  final String planGate;
  final String isolation;
  final TextEditingController agentNameCtrl;
  final String? approvalsReviewer;
  final ApprovalRulesDoc? rulesDoc;
  final bool rulesLoading;
  final bool rulesBusy;
  final String? rulesError;
  final ValueChanged<String> onPresetChanged;
  final ValueChanged<String> onPlanGateChanged;
  final ValueChanged<String> onIsolationChanged;
  final ValueChanged<String?> onApprovalsReviewerChanged;
  final Future<bool> Function(List<ApprovalRule> next) onSaveRules;
  final VoidCallback onRefreshRules;

  @override
  State<PermissionTab> createState() => _PermissionTabState();
}

class _PermissionTabState extends State<PermissionTab> {
  bool _advancedOpen = false;
  bool _diagOpen = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.settings;
    final opt = widget.options ?? AgentOptions(vendor: widget.vendor, model: widget.model);
    final presets = opt.effectivePermissionPresets;
    final summaryLines = s?.permissionSummaryLines ?? const <String>[];
    final restrictions = s?.permissionRestrictions ?? const <PermissionRestriction>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. 当前生效摘要与限制来源
        if (summaryLines.isNotEmpty || restrictions.isNotEmpty) ...[
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: c.cardHigh,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: c.paneBorder),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.verified_user_outlined, size: 15, color: c.accent),
                    const SizedBox(width: 6),
                    Text('当前生效摘要', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                    const Spacer(),
                    Tag(permissionPresetLabel(s?.effectivePermissionPreset ?? widget.selectedPreset), color: c.accent, filled: true),
                  ],
                ),
                const SizedBox(height: 6),
                for (final line in summaryLines)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 3),
                    child: Text('• $line', style: TextStyle(fontSize: 12, color: c.textSecondary, height: 1.4)),
                  ),
                if (restrictions.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  for (final r in restrictions)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            r.source == 'orchestratorTask' ? Icons.hub_outlined : Icons.shield_outlined,
                            size: 13.5,
                            color: r.source == 'orchestratorTask' ? c.warning : c.textTertiary,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              '${r.sourceLabel}：${r.text}',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: r.source == 'orchestratorTask' ? c.warning : c.textTertiary,
                                height: 1.35,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
                if (!widget.supportsAgentPage) ...[
                  const SizedBox(height: 4),
                  Text('当前主机由旧权限字段推算展示，升级宿主后可获得完整档位语义。', style: TextStyle(fontSize: 11, color: c.textTertiary)),
                ],
              ],
            ),
          ),
          const SizedBox(height: 14),
        ],

        // 2. 5 档人话权限单选卡
        const SectionLabel('本桌权限档位'),
        for (final p in presets) _buildPresetCard(context, p),
        const SizedBox(height: 12),

        // 3. 生效优先级说明条
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: c.codeBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: c.paneBorder),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.layers_outlined, size: 14, color: c.textTertiary),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  '生效优先级：宿主守卫 → 指挥运行限制 → 本桌档位 → 规则 → 原生审批弹窗',
                  style: TextStyle(fontSize: 11.5, color: c.textSecondary, height: 1.4),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // 4. 审批规则与固定守卫（直接内嵌）
        RulesSection(
          doc: widget.rulesDoc,
          loading: widget.rulesLoading,
          busy: widget.rulesBusy,
          error: widget.rulesError,
          onSaveRules: widget.onSaveRules,
          onRefresh: widget.onRefreshRules,
        ),
        const SizedBox(height: 14),

        // 5. 折叠「高级」区（计划先审、工作区隔离、Agent 名称、复核人、诊断信息）
        Container(
          decoration: BoxDecoration(
            color: c.cardHigh,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: c.paneBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => setState(() => _advancedOpen = !_advancedOpen),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: Row(
                    children: [
                      Icon(Icons.tune_rounded, size: 16, color: c.textSecondary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text('高级选项与诊断', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                      ),
                      Icon(
                        _advancedOpen ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                        size: 18,
                        color: c.textTertiary,
                      ),
                    ],
                  ),
                ),
              ),
              if (_advancedOpen)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Divider(height: 1, color: c.divider),
                      const SizedBox(height: 10),
                      // 计划先审
                      Text('计划先审', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.textSecondary)),
                      const SizedBox(height: 6),
                      SegmentedPill<String>(
                        values: const ['off', 'major', 'always'],
                        selected: widget.planGate,
                        height: 30,
                        label: (v) => switch (v) {
                          'major' => '大改动先审',
                          'always' => '每次先审',
                          _ => '关闭',
                        },
                        onChanged: widget.onPlanGateChanged,
                      ),
                      const SizedBox(height: 12),
                      // 工作区隔离
                      Text('工作区隔离', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.textSecondary)),
                      const SizedBox(height: 6),
                      SegmentedPill<String>(
                        values: const ['shared', 'worktree'],
                        selected: widget.isolation,
                        height: 30,
                        label: (v) => v == 'worktree' ? '独立 Worktree 分支' : '共享本桌目录',
                        onChanged: widget.onIsolationChanged,
                      ),
                      if (!widget.isCustomAcp && widget.vendor == Vendor.google && opt.supportsAgentName) ...[
                        const SizedBox(height: 12),
                        Text('Agy Agent 名称（可选）', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.textSecondary)),
                        const SizedBox(height: 6),
                        TextField(
                          controller: widget.agentNameCtrl,
                          style: monoStyle(context, size: 12, color: c.text),
                          decoration: InputDecoration(
                            isDense: true,
                            hintText: '留空使用默认 Agent',
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                            contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          ),
                        ),
                      ],
                      if (!widget.isCustomAcp && widget.vendor == Vendor.openai && opt.approvalsReviewers.length > 1) ...[
                        const SizedBox(height: 12),
                        Text('审批复核人', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.textSecondary)),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          children: [
                            for (final r in opt.approvalsReviewers)
                              ChoiceChip(
                                label: Text(r == 'user' ? '由我审批' : (r == 'auto_review' ? '自动复核' : r), style: const TextStyle(fontSize: 11.5)),
                                selected: (widget.approvalsReviewer ?? 'user') == r,
                                onSelected: (_) => widget.onApprovalsReviewerChanged(r),
                                visualDensity: VisualDensity.compact,
                              ),
                          ],
                        ),
                      ],
                      if (s != null) ...[
                        const SizedBox(height: 12),
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () => setState(() => _diagOpen = !_diagOpen),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: Row(
                              children: [
                                Icon(Icons.bug_report_outlined, size: 14, color: c.textTertiary),
                                const SizedBox(width: 6),
                                Text('诊断（运行时回执与原生参数）', style: TextStyle(fontSize: 11.5, color: c.textSecondary)),
                                const Spacer(),
                                Icon(_diagOpen ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 16, color: c.textTertiary),
                              ],
                            ),
                          ),
                        ),
                        if (_diagOpen) ...[
                          const SizedBox(height: 6),
                          Container(
                            padding: const EdgeInsets.all(9),
                            decoration: BoxDecoration(color: c.codeBg, borderRadius: BorderRadius.circular(9)),
                            child: SelectableText(
                              _formatDiagnostics(s),
                              style: monoStyle(context, size: 11, color: c.textSecondary),
                            ),
                          ),
                        ],
                      ],
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPresetCard(BuildContext context, PermissionPresetOption p) {
    final c = context.colors;
    final selected = widget.selectedPreset == p.id;
    final isDanger = p.id == 'fullAccess';
    final accent = isDanger ? c.danger : c.accent;

    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Pressable(
        onTap: p.available ? () => widget.onPresetChanged(p.id) : null,
        pressScale: 0.99,
        builder: (context, hi, _) => AnimatedContainer(
          duration: Motion.fast,
          padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
          decoration: BoxDecoration(
            color: !p.available
                ? c.codeBg.withValues(alpha: 0.55)
                : (selected
                    ? accent.withValues(alpha: c.isDark ? 0.16 : 0.1)
                    : (hi ? c.hover : c.cardHigh)),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: !p.available
                  ? c.divider
                  : (selected ? accent.withValues(alpha: 0.65) : c.paneBorder),
              width: selected ? 1.3 : 1,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  selected ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded,
                  size: 17,
                  color: !p.available ? c.textTertiary : (selected ? accent : c.textTertiary),
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          p.label,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: p.available ? c.text : c.textTertiary,
                          ),
                        ),
                        if (isDanger) ...[
                          const SizedBox(width: 6),
                          Tag('高风险 · 需二次确认', color: c.danger, filled: true),
                        ],
                        if (!p.available) ...[
                          const SizedBox(width: 6),
                          Tag('暂不可用', color: c.textTertiary),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      p.description,
                      style: TextStyle(fontSize: 11.5, color: p.available ? c.textSecondary : c.textTertiary, height: 1.4),
                    ),
                    if (!p.available && p.reason != null && p.reason!.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(p.reason!, style: TextStyle(fontSize: 11, color: c.warning)),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _formatDiagnostics(AgentSettings s) {
    final buf = StringBuffer()
      ..writeln('revision: v${s.revision}  etag: ${s.etag}')
      ..writeln('effective: ${s.effective}');
    if (s.applied != null) buf.writeln('applied: ${s.applied}');
    if (s.lastApplied != null) buf.writeln('lastApplied: ${s.lastApplied}');
    if (s.applied?['skipPermissionsFlag'] == true) {
      buf.writeln('cliFlag: --dangerously-skip-permissions (via Turbo)');
    }
    return buf.toString().trimRight();
  }
}
