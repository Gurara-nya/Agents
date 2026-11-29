import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';

/// 指挥者工作安排卡：用于时间线内嵌确认，以及指挥台草案态展示。
class OrchestratorPlanCard extends StatefulWidget {
  const OrchestratorPlanCard({
    super.key,
    required this.room,
    required this.run,
    this.compact = false,
    this.onOpenConsole,
    this.onRequestEdit,
    this.onTapOrchestrator,
  });

  final RoomController room;
  final OrchestratorRun run;
  final bool compact;
  final VoidCallback? onOpenConsole;
  final VoidCallback? onRequestEdit;
  final VoidCallback? onTapOrchestrator;

  @override
  State<OrchestratorPlanCard> createState() => _OrchestratorPlanCardState();
}

class _OrchestratorPlanCardState extends State<OrchestratorPlanCard> {
  final Map<String, TextEditingController> _answers = {};
  final Set<String> _selectedCheckIds = {};
  late WorktreeMode _worktreeMode;
  bool _confirming = false;
  bool _cancelling = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _syncFromPlan(resetSelection: true);
  }

  @override
  void didUpdateWidget(covariant OrchestratorPlanCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.run.id != widget.run.id || oldWidget.run.planVersion != widget.run.planVersion) {
      _syncFromPlan(resetSelection: oldWidget.run.id != widget.run.id);
    }
  }

  void _syncFromPlan({required bool resetSelection}) {
    final plan = widget.run.plan;
    _worktreeMode = plan?.worktreeMode ?? WorktreeMode.auto;
    final questions = plan?.questions ?? const <PlanQuestion>[];
    final currentQIds = {for (final q in questions) q.id};
    if (resetSelection) {
      for (final c in _answers.values) {
        c.dispose();
      }
      _answers.clear();
      // 安全默认：验证命令全部默认不勾选，必须由用户显式勾选才免审放行。
      _selectedCheckIds.clear();
    } else {
      for (final staleId in _answers.keys.where((id) => !currentQIds.contains(id)).toList()) {
        _answers.remove(staleId)?.dispose();
      }
      final validIds = {for (final c in widget.run.checkCandidates) if (c.grantable) c.id};
      _selectedCheckIds.removeWhere((id) => !validIds.contains(id));
    }
    for (final q in questions) {
      _answers.putIfAbsent(q.id, () => TextEditingController(text: q.defaultAnswer));
    }
  }

  @override
  void dispose() {
    for (final c in _answers.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _confirm() async {
    if (_confirming) return;
    final app = AppScope.read(context);
    final supportsCheckIds = app.capabilities.orchestratorCheckIds;
    setState(() {
      _confirming = true;
      _error = null;
    });
    try {
      final ans = <String, String>{};
      for (final q in widget.run.plan?.questions ?? const <PlanQuestion>[]) {
        final v = _answers[q.id]?.text.trim() ?? '';
        if (v.isNotEmpty) ans[q.id] = v;
      }
      final hasOverlap = widget.run.plan?.hasOverlappingParallelWrites ?? false;
      await widget.room.confirmRun(
        widget.run.id,
        answers: ans.isEmpty ? null : ans,
        checkIds: supportsCheckIds ? _selectedCheckIds.toList() : null,
        worktreeMode: hasOverlap ? _worktreeMode : null,
      );
    } on BackendException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<void> _cancelCompiling() async {
    if (_cancelling) return;
    setState(() {
      _cancelling = true;
      _error = null;
    });
    try {
      await widget.room.stopRun(widget.run.id, reason: '取消拟定安排');
    } on BackendException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _cancelling = false);
    }
  }

  String _budgetEstimateLabel(OrchestratorRun run, OrchestratorPlan plan) {
    final est = run.estimate;
    final parts = <String>[
      if (est != null)
        '预计 ${est.rangeText} 回合，上限 ${plan.budget.maxTurns}'
      else
        '上限 ${plan.budget.maxTurns} 回合',
      '${plan.budget.maxMinutes} 分钟',
      if (plan.cycle != null) '最多 ${plan.cycle!.maxIterations} 轮迭代',
    ];
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final app = AppScope.of(context);
    final run = widget.run;
    final plan = run.plan;
    final isDraft = run.state == RunState.draft;
    final isCompiling = run.state == RunState.compiling;
    final supportsCheckIds = app.capabilities.orchestratorCheckIds;
    final candidates = run.checkCandidates;
    final legacyChecks = (!supportsCheckIds && candidates.isEmpty && plan != null) ? plan.proposedCheckItems : const <ProposedCheckCommand>[];

    return Container(
      decoration: BoxDecoration(
        color: c.paneSolid,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: isDraft ? c.accent.withValues(alpha: 0.45) : c.divider,
          width: isDraft ? 1.2 : 1,
        ),
      ),
      padding: EdgeInsets.all(widget.compact ? 12 : 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              GestureDetector(
                onTap: widget.onTapOrchestrator,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: c.accentSoft,
                    borderRadius: BorderRadius.circular(99),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.hub_rounded, size: 13, color: c.accent),
                      const SizedBox(width: 4),
                      Text(
                        run.observeOnly ? '只读观察安排' : '工作安排 · v${run.planVersion}',
                        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.accent),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  run.title,
                  style: context.textStyles.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              _RunStateChip(state: run.state),
            ],
          ),
          if (isCompiling || plan == null) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                if (isCompiling) ...[
                  SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: c.accent)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text('指挥者正在拟定安排…', style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
                  ),
                  TextButton(
                    onPressed: _cancelling ? null : _cancelCompiling,
                    style: TextButton.styleFrom(foregroundColor: c.danger, visualDensity: VisualDensity.compact),
                    child: Text(_cancelling ? '取消中…' : '取消'),
                  ),
                ] else ...[
                  Icon(Icons.info_outline_rounded, size: 16, color: c.warning),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      run.pendingUserItems.isNotEmpty
                          ? run.pendingUserItems.last.question
                          : '工作安排尚未生成，可在下方补充说明后重新拟定。',
                      style: TextStyle(fontSize: 12.5, color: c.textSecondary),
                    ),
                  ),
                  if (widget.onRequestEdit != null)
                    OutlinedButton(
                      onPressed: widget.onRequestEdit,
                      child: const Text('补充说明'),
                    ),
                ],
              ],
            ),
            if (_error != null) ...[
              const SizedBox(height: 6),
              Text(_error!, style: TextStyle(fontSize: 12, color: c.danger)),
            ],
          ] else ...[
            if (plan.roles.isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final r in plan.roles)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: c.cardHigh,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: c.paneBorder),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          MemberAvatar(memberId: r.member, name: app.nameOf(r.member), size: 18, ring: false),
                          const SizedBox(width: 6),
                          Text(app.nameOf(r.member), style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                          if (r.responsibility.isNotEmpty) ...[
                            Text(' · ', style: TextStyle(color: c.textTertiary, fontSize: 11.5)),
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 210),
                              child: Text(
                                r.responsibility,
                                style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 12),
            _CompactPlanFlow(plan: plan, nameOf: app.nameOf),
            if (plan.assumptions.isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: c.codeBg,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: c.paneBorder),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('指挥者补充的约定', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.textSecondary)),
                    const SizedBox(height: 4),
                    for (final a in plan.assumptions)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text('• $a', style: TextStyle(fontSize: 12, color: c.text)),
                      ),
                  ],
                ),
              ),
            ],
            if (isDraft && (candidates.isNotEmpty || legacyChecks.isNotEmpty)) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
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
                        Icon(Icons.verified_user_outlined, size: 14, color: c.accent),
                        const SizedBox(width: 6),
                        Text('验证命令', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text)),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            supportsCheckIds ? '默认均不放行；勾选的命令在本 Run 内可免审执行' : '宿主升级后可在此授权',
                            style: TextStyle(fontSize: 11, color: c.textTertiary),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (candidates.isNotEmpty)
                      for (final cand in candidates)
                        _CheckCandidateRow(
                          candidate: cand,
                          selected: _selectedCheckIds.contains(cand.id),
                          enabled: supportsCheckIds && cand.grantable && !_confirming,
                          onChanged: (v) {
                            setState(() {
                              if (v) {
                                _selectedCheckIds.add(cand.id);
                              } else {
                                _selectedCheckIds.remove(cand.id);
                              }
                            });
                          },
                        )
                    else
                      for (final item in legacyChecks)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 5),
                          child: Row(
                            children: [
                              Icon(Icons.terminal_rounded, size: 14, color: c.textTertiary),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  item.label.isNotEmpty ? '${item.label}（${item.commandText}）' : item.commandText,
                                  style: monoStyle(context, size: 11.5, color: c.textSecondary),
                                ),
                              ),
                              if (item.workspace != null && item.workspace!.isNotEmpty) Tag(item.workspace!, mono: true),
                            ],
                          ),
                        ),
                  ],
                ),
              ),
            ],
            if (isDraft && plan.questions.isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: c.cardHigh,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: c.info.withValues(alpha: 0.32)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.help_outline_rounded, size: 14, color: c.info),
                        const SizedBox(width: 6),
                        Text('待确认细节（留空将按默认值执行）', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.text)),
                      ],
                    ),
                    const SizedBox(height: 8),
                    for (final q in plan.questions)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(q.question, style: TextStyle(fontSize: 12, color: c.text)),
                            const SizedBox(height: 4),
                            TextField(
                              controller: _answers[q.id],
                              style: const TextStyle(fontSize: 12.5),
                              decoration: InputDecoration(
                                isDense: true,
                                hintText: q.defaultAnswer.isEmpty ? '输入确认值…' : '默认：${q.defaultAnswer}',
                                contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ],
            if (isDraft && !run.observeOnly && plan.hasOverlappingParallelWrites) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Icon(Icons.call_split_rounded, size: 14, color: c.warning),
                  const SizedBox(width: 6),
                  Text('并行改动存在目录重叠：', style: TextStyle(fontSize: 12, color: c.textSecondary)),
                  const SizedBox(width: 6),
                  ChoiceChip(
                    label: const Text('自动隔离', style: TextStyle(fontSize: 11.5)),
                    selected: _worktreeMode != WorktreeMode.serialize,
                    onSelected: (_) => setState(() => _worktreeMode = WorktreeMode.auto),
                    visualDensity: VisualDensity.compact,
                  ),
                  const SizedBox(width: 6),
                  ChoiceChip(
                    label: const Text('排队执行', style: TextStyle(fontSize: 11.5)),
                    selected: _worktreeMode == WorktreeMode.serialize,
                    onSelected: (_) => setState(() => _worktreeMode = WorktreeMode.serialize),
                    visualDensity: VisualDensity.compact,
                  ),
                ],
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: TextStyle(fontSize: 12, color: c.danger)),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              alignment: WrapAlignment.spaceBetween,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.speed_rounded, size: 14, color: c.textTertiary),
                    const SizedBox(width: 5),
                    Text(
                      _budgetEstimateLabel(run, plan),
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (isDraft && _selectedCheckIds.isNotEmpty)
                      Tag(
                        '将免审执行 ${_selectedCheckIds.length} 条命令',
                        color: c.warning,
                        filled: true,
                        icon: Icons.verified_user_outlined,
                      ),
                    if (widget.onOpenConsole != null)
                      TextButton.icon(
                        onPressed: widget.onOpenConsole,
                        icon: const Icon(Icons.space_dashboard_outlined, size: 15),
                        label: const Text('打开指挥台'),
                      ),
                    if (isDraft && widget.onRequestEdit != null)
                      OutlinedButton(
                        onPressed: _confirming ? null : widget.onRequestEdit,
                        child: const Text('说要改什么'),
                      ),
                    if (isDraft)
                      FilledButton.icon(
                        onPressed: _confirming ? null : _confirm,
                        icon: _confirming
                            ? const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                            : const Icon(Icons.play_arrow_rounded, size: 16),
                        label: const Text('确认开工'),
                      ),
                  ],
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _CheckCandidateRow extends StatelessWidget {
  const _CheckCandidateRow({
    required this.candidate,
    required this.selected,
    required this.enabled,
    required this.onChanged,
  });

  final CheckCandidate candidate;
  final bool selected;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final blocked = !candidate.grantable;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: enabled ? () => onChanged(!selected) : null,
      child: Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.fromLTRB(6, 6, 10, 6),
        decoration: BoxDecoration(
          color: blocked
              ? c.codeBg.withValues(alpha: 0.6)
              : (selected ? c.accent.withValues(alpha: c.isDark ? 0.14 : 0.08) : c.codeBg),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: blocked
                ? c.danger.withValues(alpha: 0.25)
                : (selected ? c.accent.withValues(alpha: 0.5) : c.paneBorder),
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 24,
              height: 24,
              child: Checkbox(
                value: selected,
                onChanged: enabled ? (v) => onChanged(v ?? false) : null,
                visualDensity: VisualDensity.compact,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          candidate.displayLabel,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: blocked ? c.textTertiary : c.text,
                          ),
                        ),
                      ),
                      if (candidate.workspace.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        Tag(candidate.workspace, mono: true),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    candidate.commandText,
                    style: monoStyle(context, size: 11, color: blocked ? c.textTertiary : c.textSecondary),
                  ),
                  if (blocked) ...[
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Icon(Icons.block_rounded, size: 12, color: c.danger),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            candidate.reason?.isNotEmpty == true ? candidate.reason! : '此命令不允许预授权免审',
                            style: TextStyle(fontSize: 11, color: c.danger),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CompactPlanFlow extends StatelessWidget {
  const _CompactPlanFlow({required this.plan, required this.nameOf});
  final OrchestratorPlan plan;
  final String Function(String id) nameOf;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final levels = computeTaskLevels(plan.tasks);
    final maxLevel = levels.values.fold<int>(0, (a, b) => a > b ? a : b);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.codeBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.paneBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                for (var lvl = 0; lvl <= maxLevel; lvl++) ...[
                  if (lvl > 0)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Icon(Icons.arrow_forward_rounded, size: 15, color: c.textTertiary),
                    ),
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final t in plan.tasks.where((x) => levels[x.id] == lvl))
                        Container(
                          margin: const EdgeInsets.symmetric(vertical: 3),
                          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                          decoration: BoxDecoration(
                            color: c.cardHigh,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: t.inCycle ? c.accent.withValues(alpha: 0.35) : c.divider,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              MemberAvatar(memberId: t.owner, name: nameOf(t.owner), size: 18, ring: false),
                              const SizedBox(width: 6),
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(t.title, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                                      if (plan.isTaskLocked(t.id)) ...[
                                        const SizedBox(width: 4),
                                        Tooltip(
                                          message: '这是你指定的，指挥者要改会先问你',
                                          child: Icon(Icons.lock_outline_rounded, size: 12.5, color: c.textTertiary),
                                        ),
                                      ],
                                    ],
                                  ),
                                  Text(
                                    '${nameOf(t.owner)} · ${t.kindLabel}'
                                    '${t.workspace != null ? ' · ${t.workspace}' : ''}'
                                    '${t.addedBy == 'conductor' ? ' · 指挥补充' : ''}',
                                    style: TextStyle(fontSize: 10.5, color: c.textTertiary),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
          if (plan.channels.isNotEmpty || plan.cycle != null) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final ch in plan.channels)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: c.cardHigh,
                      borderRadius: BorderRadius.circular(99),
                      border: Border.all(color: c.paneBorder),
                    ),
                    child: Text(
                      '↔ ${ch.members.map(nameOf).join(' ↔ ')}：${ch.rounds == null ? '不限(上限8)' : '${ch.rounds} 轮'}/${ch.scope == 'perIteration' ? '迭代' : '全程'}',
                      style: TextStyle(fontSize: 11, color: c.textSecondary),
                    ),
                  ),
                if (plan.cycle != null)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: c.accentSoft,
                      borderRadius: BorderRadius.circular(99),
                    ),
                    child: Text(
                      '↻ 最多迭代 ${plan.cycle!.maxIterations} 轮 · 满足完成标准自动收尾',
                      style: TextStyle(fontSize: 11, color: c.accent, fontWeight: FontWeight.w500),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _RunStateChip extends StatelessWidget {
  const _RunStateChip({required this.state});
  final RunState state;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final color = switch (state) {
      RunState.running => const Color(0xFF3BE6C4),
      RunState.draft || RunState.compiling => c.accent,
      RunState.waitingUser || RunState.paused => c.warning,
      RunState.done => c.success,
      RunState.stopped || RunState.failed => c.danger,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(99),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Text(state.label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: color)),
    );
  }
}

/// 计算 DAG 任务拓扑分层（用于安排卡与指挥台主画布）。
Map<String, int> computeTaskLevels(List<PlanTask> tasks) {
  final byId = {for (final t in tasks) t.id: t};
  final memo = <String, int>{};
  int depth(String id, Set<String> visiting) {
    if (memo.containsKey(id)) return memo[id]!;
    if (!visiting.add(id)) return 0;
    final t = byId[id];
    var best = 0;
    for (final dep in t?.dependsOn ?? const <String>[]) {
      if (byId.containsKey(dep)) {
        final d = depth(dep, visiting) + 1;
        if (d > best) best = d;
      }
    }
    visiting.remove(id);
    memo[id] = best;
    return best;
  }

  for (final t in tasks) {
    depth(t.id, {});
  }
  return memo;
}

/// 格式化 Token 与成本估算标签（estimatedUsd 为 null 时显式标明未配置单价）。
String formatUsageCostLabel(int totalTokens, double? estimatedUsd) {
  final tok = totalTokens >= 1000 ? '${(totalTokens / 1000).toStringAsFixed(1)}k tok' : '$totalTokens tok';
  if (estimatedUsd == null) return tok;
  return '$tok · \$${estimatedUsd.toStringAsFixed(2)}';
}

/// 格式化运行时长。
String formatElapsedMs(int ms) {
  if (ms < 1000) return '${ms}ms';
  final secs = (ms / 1000).round();
  if (secs < 60) return '$secs秒';
  return '${secs ~/ 60}分${secs % 60}秒';
}

/// 轻量耗时标签（用于任务卡）。
String formatSince(DateTime? at) => at == null ? '未开始' : clockLabel(at);
