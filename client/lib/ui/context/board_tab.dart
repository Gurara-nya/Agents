import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/fit_text.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import 'debate_panel.dart';
import 'relay_graph.dart';
import '../widgets/toast.dart';

/// 会议桌 · 跟踪面板：
/// 项目共享 Git 实况 + 5 态交互式进度 KPI + 原子跟踪卡片流 + 圆桌关系图 + 完成条件。
class BoardTab extends StatefulWidget {
  const BoardTab({super.key, required this.room, required this.onJump});
  final RoomController room;
  final ValueChanged<String> onJump;

  @override
  State<BoardTab> createState() => _BoardTabState();
}

class _BoardTabState extends State<BoardTab> {
  BoardItemStatus? _filter;
  bool _adding = false;
  final _title = TextEditingController();
  final _summary = TextEditingController();
  String? _owner;
  BoardItemStatus _newStatus = BoardItemStatus.todo;
  bool _saving = false;

  @override
  void dispose() {
    _title.dispose();
    _summary.dispose();
    super.dispose();
  }

  Future<void> _submitNewItem(AppController app) async {
    final t = _title.text.trim();
    if (t.isEmpty || _saving) return;
    setState(() => _saving = true);
    try {
      await widget.room.upsertBoardItem(
        title: t,
        status: _newStatus,
        ownerId: _owner ?? app.room?.memberIds.firstOrNull,
        summary: _summary.text.trim(),
        expectedVersion: 0,
      );
      if (!mounted) return;
      _title.clear();
      _summary.clear();
      setState(() => _adding = false);
    } on Object catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(toastBar('保存工作项失败：$e'));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return ListenableBuilder(
      listenable: Listenable.merge([widget.room, app.roomsTick]),
      builder: (context, _) {
        final board = widget.room.board;
        final task = widget.room.task;
        final project = app.project;
        final git = project?.git ?? board?.git ?? const GitState();
        final roomCount = project?.rooms.length ?? 1;
        final items = board?.items ?? const <BoardItem>[];
        final filtered = _filter == null ? items : items.where((i) => i.status == _filter).toList();
        final doneCriteria = task?.criteria.where((x) => x.done).length ?? 0;

        int countOf(BoardItemStatus s) => items.where((x) => x.status == s).length;

        return ListView(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 16),
          children: [
            // 1. 项目共享 Git 状态条（一项目多圆桌共用同一份 Git）
            _SharedGitCard(
              projectName: project?.name ?? '当前项目',
              roomCount: roomCount,
              git: git,
            ),

            // 2. 会议桌总览与状态脉冲（Swarm Overview 风格）
            _DeskCard(
              title: '本桌概况',
              trailing: board == null
                  ? null
                  : Text('v${board.version}', style: monoStyle(context, size: 10.5, color: c.textTertiary)),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              (board?.goal.isNotEmpty ?? false)
                                  ? board!.goal
                                  : (task?.goal ?? app.room?.name ?? '当前专题圆桌'),
                              style: context.textStyles.titleMedium?.copyWith(height: 1.38),
                            ),
                            if (task != null) ...[
                              const SizedBox(height: 8),
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text('主导', style: TextStyle(fontSize: 11, color: c.textTertiary)),
                                      const SizedBox(width: 5),
                                      MemberAvatar(memberId: task.ownerId, size: 18, ring: false),
                                      const SizedBox(width: 4),
                                      Text(
                                        app.nameOf(task.ownerId),
                                        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: c.text),
                                      ),
                                    ],
                                  ),
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text('参会', style: TextStyle(fontSize: 11, color: c.textTertiary)),
                                      const SizedBox(width: 5),
                                      for (final id in task.participantIds.take(6))
                                        Padding(
                                          padding: const EdgeInsets.only(right: 2),
                                          child: MemberAvatar(memberId: id, size: 18, ring: false),
                                        ),
                                    ],
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (task != null) ...[
                        const SizedBox(width: 10),
                        _ProgressRing(value: task.handoffs, max: task.participantIds.isEmpty ? 1 : task.participantIds.length),
                      ],
                    ],
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      _StatPill(
                        label: '全部',
                        count: items.length,
                        color: c.accent,
                        selected: _filter == null,
                        onTap: () => setState(() => _filter = null),
                      ),
                      for (final st in const [
                        BoardItemStatus.doing,
                        BoardItemStatus.review,
                        BoardItemStatus.blocked,
                        BoardItemStatus.todo,
                        BoardItemStatus.done,
                      ])
                        _StatPill(
                          label: st.label,
                          count: countOf(st),
                          color: _statusColor(c, st),
                          selected: _filter == st,
                          onTap: () => setState(() => _filter = _filter == st ? null : st),
                        ),
                    ],
                  ),
                ],
              ),
            ),

            // 3. 跟踪面板卡片流（可原地切换状态、设焦点、新增工作项）
            _DeskCard(
              title: '工作项 · ${filtered.length}',
              delay: 40,
              trailing: Pressable(
                onTap: () => setState(() {
                  _adding = !_adding;
                  _owner ??= app.room?.memberIds.firstOrNull;
                }),
                pressScale: 0.94,
                builder: (context, hi, _) => AnimatedContainer(
                  duration: Motion.fast,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: _adding ? c.accentSoft : (hi ? c.hover : Colors.transparent),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: _adding ? c.accent.withValues(alpha: 0.5) : c.paneBorder),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(_adding ? Icons.close_rounded : Icons.add_rounded, size: 13, color: c.accent),
                      const SizedBox(width: 3),
                      Text(_adding ? '取消' : '新增项', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: c.accent)),
                    ],
                  ),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  AnimatedSize(
                    duration: Motion.medium,
                    curve: Motion.emphasized,
                    child: !_adding
                        ? const SizedBox(width: double.infinity)
                        : _NewItemComposer(
                            titleController: _title,
                            summaryController: _summary,
                            members: app.room?.memberIds ?? const ['astra', 'carbon', 'sol'],
                            owner: _owner ?? app.room?.memberIds.firstOrNull,
                            status: _newStatus,
                            saving: _saving,
                            onOwner: (id) => setState(() => _owner = id),
                            onStatus: (s) => setState(() => _newStatus = s),
                            onSubmit: () => _submitNewItem(app),
                          ),
                  ),
                  if (filtered.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      child: Text(
                        _filter == null ? '桌上还没有工作项，点击右上角「新增项」或等待参会 AI 通过 MCP 上桌。' : '当前筛选下没有「${_filter!.label}」项。',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
                    )
                  else
                    for (final item in filtered)
                      _BoardItemRow(
                        item: item,
                        focused: board?.focusItemId == item.id,
                        onCycleStatus: () async {
                          try {
                            await widget.room.upsertBoardItem(
                              id: item.id,
                              title: item.title,
                              status: item.status.next,
                              ownerId: item.ownerId,
                              summary: item.summary,
                              expectedVersion: item.version,
                            );
                          } on Object catch (e) {
                            if (context.mounted) {
                              ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                                toastBar('更新失败（可能存在并发修改）：$e'),
                              );
                            }
                          }
                        },
                        onFocus: () async {
                          try {
                            await widget.room.setBoardFocus(
                              focusItemId: board?.focusItemId == item.id ? null : item.id,
                            );
                          } on Object catch (e) {
                            if (context.mounted) {
                              ScaffoldMessenger.maybeOf(context)?.showSnackBar(toastBar('$e'));
                            }
                          }
                        },
                        onOpenArtifact: app.openArtifact,
                      ),
                    if (items.any((i) => i.dependsOn.isNotEmpty)) ...[
                      const SizedBox(height: 8),
                      _DependencySummaryStrip(items: items),
                    ],
                ],
              ),
            ),

            // 3.4 圆桌讨论（立论 → 质询 → 答辩 → 裁决）：裁决、各方立场、争点台账
            if (task != null && task.isDebate)
              _DeskCard(
                title: '圆桌讨论',
                delay: 40,
                trailing: Text(
                  '已发言 ${task.debate!.usedTurns} 次',
                  style: TextStyle(fontSize: 11, color: c.textTertiary),
                ),
                child: DebatePanel(task: task, onJump: widget.onJump),
              ),

            // 3.5 讨论收敛信号（B6 discussion.signal）
            if (task?.convergence?.hasDetail == true && !(task?.isDebate ?? false))
              _DeskCard(
                title: '互评收敛信号',
                delay: 60,
                trailing: Tag(
                  task!.convergence!.converged || task.convergence!.readyToConverge ? '已达共识' : '讨论中',
                  color: task.convergence!.converged || task.convergence!.readyToConverge ? c.success : c.warning,
                  filled: true,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (task.convergence!.summary != null && task.convergence!.summary!.isNotEmpty)
                      Text(task.convergence!.summary!, style: TextStyle(fontSize: 12, height: 1.45, color: c.text)),
                    if (task.convergence!.disagreements.isNotEmpty || task.convergence!.blockingConcerns.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      for (final d in [...task.convergence!.blockingConcerns, ...task.convergence!.disagreements])
                        Text('• 分歧/阻塞：$d', style: TextStyle(fontSize: 11.5, color: c.warning)),
                    ],
                  ],
                ),
              ),

            // 4. 圆桌关系图（交接 / 互评拓扑；讨论协议的交叉质询画在回合流程里）
            if (task != null && !task.isDebate)
              _DeskCard(
                title: '圆桌关系图',
                delay: 80,
                trailing: Text('已流转 ${task.handoffs} 次', style: TextStyle(fontSize: 11, color: c.textTertiary)),
                child: SizedBox(height: 204, child: RelayGraph(task: task)),
              ),

            // 5. 完成条件
            if (task != null && task.criteria.isNotEmpty)
              _DeskCard(
                title: '完成条件',
                delay: 120,
                trailing: Text('$doneCriteria/${task.criteria.length}', style: monoStyle(context, size: 11, color: c.textTertiary)),
                child: Column(
                  children: [
                    for (final cr in task.criteria)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3.5),
                        child: Row(
                          children: [
                            Icon(
                              cr.done ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                              size: 16,
                              color: cr.done ? c.success : c.textTertiary,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                cr.text,
                                style: TextStyle(fontSize: 12.5, color: cr.done ? c.textSecondary : c.text),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}

Color _statusColor(AppColors c, BoardItemStatus s) => switch (s) {
      BoardItemStatus.todo => c.textSecondary,
      BoardItemStatus.doing => c.info,
      BoardItemStatus.review => c.accent,
      BoardItemStatus.blocked => c.danger,
      BoardItemStatus.done => c.success,
    };

class _SharedGitCard extends StatelessWidget {
  const _SharedGitCard({
    required this.projectName,
    required this.roomCount,
    required this.git,
  });

  final String projectName;
  final int roomCount;
  final GitState git;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final sharedWrites = app.sharedWrites;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.account_tree_rounded, size: 14, color: c.accent),
              const SizedBox(width: 6),
              Expanded(
                child: FitText('共享 Git', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text)),
              ),
              if (git.lastCommit.isNotEmpty) ...[
                Flexible(child: Tag(git.lastCommit, mono: true)),
                const SizedBox(width: 5),
              ],
              Tag('${git.dirtyCount} 改动', color: git.dirtyCount > 0 ? c.warning : c.textTertiary, mono: true),
            ],
          ),
          const SizedBox(height: 6),
          // 分支名单独一行：长分支名（feature/xxx-yyy）也能完整看到，再长就悬停看全文。
          Row(children: [
            Icon(Icons.commit_rounded, size: 13, color: c.textTertiary),
            const SizedBox(width: 6),
            Expanded(child: FitText(git.branch, style: monoStyle(context, size: 12, weight: FontWeight.w500))),
          ]),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: FitText(
                  '$projectName 下 $roomCount 个专题圆桌共用此仓库',
                  style: TextStyle(fontSize: 11, color: c.textTertiary),
                ),
              ),
              const SizedBox(width: 6),
              if (sharedWrites)
                Tooltip(
                  message: '多成员、多圆桌可并行编辑工作区',
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                    decoration: BoxDecoration(
                      color: c.success.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.edit_note_rounded, size: 12.5, color: c.success),
                        const SizedBox(width: 4),
                        Text(
                          '并行可写',
                          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: c.success),
                        ),
                      ],
                    ),
                  ),
                )
              else
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                  decoration: BoxDecoration(
                    color: c.warning.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '宿主版本过旧，请升级',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: c.warning),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _StatPill extends StatelessWidget {
  const _StatPill({
    required this.label,
    required this.count,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final int count;
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      pressScale: 0.94,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? color.withValues(alpha: 0.14) : (hi ? c.hover : Colors.transparent),
          borderRadius: BorderRadius.circular(9),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(width: 6, height: 6, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
            const SizedBox(width: 5),
            Text(label, style: TextStyle(fontSize: 11, fontWeight: selected ? FontWeight.w500 : FontWeight.w500, color: selected ? c.text : c.textSecondary)),
            const SizedBox(width: 4),
            Text('$count', style: monoStyle(context, size: 10.5, color: selected ? color : c.textTertiary, weight: FontWeight.w500)),
          ],
        ),
      ),
    );
  }
}

class _BoardItemRow extends StatelessWidget {
  const _BoardItemRow({
    required this.item,
    required this.focused,
    required this.onCycleStatus,
    required this.onFocus,
    required this.onOpenArtifact,
  });

  final BoardItem item;
  final bool focused;
  final VoidCallback onCycleStatus;
  final VoidCallback onFocus;
  final ValueChanged<String> onOpenArtifact;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final stColor = _statusColor(c, item.status);
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
      decoration: BoxDecoration(
        color: focused
            ? c.accent.withValues(alpha: c.isDark ? 0.09 : 0.06)
            : (c.isDark ? Colors.white.withValues(alpha: 0.035) : Colors.black.withValues(alpha: 0.025)),
        borderRadius: BorderRadius.circular(12),
        border: focused ? Border(left: BorderSide(color: c.accent, width: 2.5)) : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Pressable(
                onTap: onCycleStatus,
                tooltip: '点击切换状态（当前：${item.status.label} → ${item.status.next.label}）',
                pressScale: 0.92,
                builder: (context, hi, _) => Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: stColor.withValues(alpha: hi ? 0.16 : 0.1),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(item.status.label, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w500, color: stColor)),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  item.title,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: item.status == BoardItemStatus.done ? c.textSecondary : c.text,
                    decoration: item.status == BoardItemStatus.done ? TextDecoration.lineThrough : null,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              IconAction(
                icon: focused ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                size: 24,
                iconSize: 14,
                color: focused ? c.accent : c.textTertiary,
                tooltip: focused ? '取消桌面聚焦' : '设为桌面聚焦项',
                onTap: onFocus,
              ),
            ],
          ),
          if (item.summary.isNotEmpty) ...[
            const SizedBox(height: 5),
            Text(item.summary, style: TextStyle(fontSize: 11.5, height: 1.45, color: c.textSecondary)),
          ],
          const SizedBox(height: 7),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (item.claimedBy != null)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    MemberAvatar(memberId: item.claimedBy!, size: 17, ring: false),
                    const SizedBox(width: 5),
                    Tag('认领：${app.nameOf(item.claimedBy!)}', color: c.info, filled: true),
                  ],
                )
              else if (item.ownerId != null)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    MemberAvatar(memberId: item.ownerId!, size: 17, ring: false),
                    const SizedBox(width: 5),
                    Text(app.nameOf(item.ownerId!), style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: c.textSecondary)),
                  ],
                ),
              if (focused) Tag('聚焦中', color: c.accent, filled: true),
              if (item.runId != null && item.runId!.isNotEmpty)
                Pressable(
                  onTap: () => app.openOrchestratorConsole(runId: item.runId),
                  tooltip: '跳转到指挥台查看该任务所属编排 Run',
                  pressScale: 0.94,
                  builder: (context, hi, _) => Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: c.accent.withValues(alpha: hi ? 0.2 : 0.12),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.hub_rounded, size: 10.5, color: c.accent),
                        const SizedBox(width: 3),
                        Text(
                          item.iteration != null ? '指挥 · R${item.iteration}' : '指挥',
                          style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.accent),
                        ),
                      ],
                    ),
                  ),
                ),
              Text(
                '${app.nameOf(item.updatedBy)} · v${item.version} · ${clockLabel(item.updatedAt)}',
                style: TextStyle(fontSize: 10.5, color: c.textTertiary),
              ),
            ],
          ),
          if (item.dependsOn.isNotEmpty || item.paths.isNotEmpty || (item.acceptance != null && !item.acceptance!.isEmpty)) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 5,
              runSpacing: 4,
              children: [
                for (final dep in item.dependsOn) Tag('依赖 $dep', icon: Icons.link_rounded, color: c.warning),
                for (final path in item.paths) Tag(path, mono: true, icon: Icons.code_rounded, color: c.textSecondary),
                if (item.acceptance != null && !item.acceptance!.isEmpty)
                  Tag(
                    '验收：${item.acceptance!.displayLabel}',
                    mono: item.acceptance!.isCommand,
                    icon: Icons.verified_outlined,
                    color: c.success,
                  ),
              ],
            ),
          ],
          if (item.artifactIds.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final aid in item.artifactIds)
                  Pressable(
                    onTap: () => onOpenArtifact(aid),
                    pressScale: 0.95,
                    builder: (context, hi, _) => Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                      decoration: BoxDecoration(
                        color: hi ? c.selection : c.hover,
                        borderRadius: BorderRadius.circular(7),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.difference_outlined, size: 11, color: c.accent),
                          const SizedBox(width: 4),
                          Text(aid, style: monoStyle(context, size: 10.5, color: c.textSecondary)),
                        ],
                      ),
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

class _NewItemComposer extends StatelessWidget {
  const _NewItemComposer({
    required this.titleController,
    required this.summaryController,
    required this.members,
    required this.owner,
    required this.status,
    required this.saving,
    required this.onOwner,
    required this.onStatus,
    required this.onSubmit,
  });

  final TextEditingController titleController;
  final TextEditingController summaryController;
  final List<String> members;
  final String? owner;
  final BoardItemStatus status;
  final bool saving;
  final ValueChanged<String> onOwner;
  final ValueChanged<BoardItemStatus> onStatus;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.isDark ? Colors.white.withValues(alpha: 0.035) : Colors.black.withValues(alpha: 0.03),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.accent.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: titleController,
            style: TextStyle(fontSize: 12.5, color: c.text, fontWeight: FontWeight.w500),
            onSubmitted: (_) => onSubmit(),
            decoration: InputDecoration(
              isDense: true,
              border: InputBorder.none,
              hintText: '工作项标题（例如：补齐断网重连测试）',
              hintStyle: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
          ),
          Divider(height: 10, color: c.divider),
          TextField(
            controller: summaryController,
            style: TextStyle(fontSize: 12, color: c.textSecondary),
            decoration: InputDecoration(
              isDense: true,
              border: InputBorder.none,
              hintText: '补充说明或验收点（可选）',
              hintStyle: TextStyle(fontSize: 11.5, color: c.textTertiary),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final id in members)
                Pressable(
                  onTap: () => onOwner(id),
                  builder: (context, _, _) => Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                    decoration: BoxDecoration(
                      color: owner == id ? memberStyle(id).solid.withValues(alpha: 0.18) : Colors.transparent,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: owner == id ? memberStyle(id).solid : c.paneBorder),
                    ),
                    child: Text(app.nameOf(id), style: TextStyle(fontSize: 11, color: owner == id ? c.text : c.textSecondary)),
                  ),
                ),
              const SizedBox(width: 4),
              for (final st in const [BoardItemStatus.todo, BoardItemStatus.doing, BoardItemStatus.blocked])
                Pressable(
                  onTap: () => onStatus(st),
                  builder: (context, _, _) => Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                    decoration: BoxDecoration(
                      color: status == st ? _statusColor(c, st).withValues(alpha: 0.18) : Colors.transparent,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: status == st ? _statusColor(c, st) : c.paneBorder),
                    ),
                    child: Text(st.label, style: TextStyle(fontSize: 11, color: status == st ? _statusColor(c, st) : c.textTertiary)),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerRight,
            child: Pressable(
              onTap: saving ? null : onSubmit,
              pressScale: 0.95,
              builder: (context, _, _) => Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(color: c.accent, borderRadius: BorderRadius.circular(9)),
                child: Text(saving ? '保存中…' : '添加', style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: Colors.white)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DependencySummaryStrip extends StatelessWidget {
  const _DependencySummaryStrip({required this.items});
  final List<BoardItem> items;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final titleOf = {for (final i in items) i.id: i.title};
    final edges = <(String, String)>[];
    for (final item in items) {
      for (final dep in item.dependsOn) {
        edges.add((titleOf[dep] ?? dep, item.title));
      }
    }
    if (edges.isEmpty) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.all(9),
      decoration: BoxDecoration(
        color: c.isDark ? Colors.white.withValues(alpha: 0.03) : Colors.black.withValues(alpha: 0.025),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.account_tree_outlined, size: 13.5, color: c.accent),
              const SizedBox(width: 5),
              Text('依赖解锁链（${edges.length} 条）', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: c.textSecondary)),
            ],
          ),
          const SizedBox(height: 5),
          for (final (from, to) in edges)
            Padding(
              padding: const EdgeInsets.only(bottom: 3),
              child: Row(
                children: [
                  Flexible(child: FitText(from, style: TextStyle(fontSize: 11.5, color: c.textSecondary))),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 5),
                    child: Icon(Icons.arrow_forward_rounded, size: 12, color: c.accent),
                  ),
                  Flexible(child: FitText(to, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: c.text))),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _DeskCard extends StatelessWidget {
  const _DeskCard({required this.title, required this.child, this.trailing, this.delay = 0});
  final String title;
  final Widget child;
  final Widget? trailing;
  final int delay;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return FadeSlideIn(
      delay: Duration(milliseconds: delay),
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.fromLTRB(13, 11, 13, 12),
        decoration: BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(title, style: context.textStyles.labelSmall),
                const Spacer(),
                ?trailing,
              ],
            ),
            const SizedBox(height: 9),
            child,
          ],
        ),
      ),
    );
  }
}

class _ProgressRing extends StatelessWidget {
  const _ProgressRing({required this.value, required this.max});
  final int value;
  final int max;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return TweenAnimationBuilder<double>(
      // 不设上限：圆环只表示“已经流转了几次”，转满一圈后保持满环。
      tween: Tween(end: max == 0 ? 0 : (value / max).clamp(0.0, 1.0)),
      duration: const Duration(milliseconds: 900),
      curve: Motion.emphasized,
      builder: (context, v, _) => SizedBox(
        width: 54,
        height: 54,
        child: CustomPaint(
          painter: _RingPainter(v.clamp(0.0, 1.0), c.divider),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('$value', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500, color: c.text, height: 1.1)),
                Text('次', style: TextStyle(fontSize: 9, color: c.textTertiary)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.v, this.track);
  final double v;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(4);
    canvas.drawArc(
      rect,
      0,
      math.pi * 2,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4.5
        ..color = track,
    );
    if (v <= 0) return;
    canvas.drawArc(
      rect,
      -math.pi / 2,
      math.pi * 2 * v,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4.5
        ..strokeCap = StrokeCap.round
        ..shader = const SweepGradient(
          colors: [...brandGradient, Color(0xFFB09BFF)],
          transform: GradientRotation(-math.pi / 2),
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.v != v || old.track != track;
}
