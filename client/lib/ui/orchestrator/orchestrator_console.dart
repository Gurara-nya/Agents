import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/flow_loading.dart';
import '../widgets/flow_graph.dart';
import '../widgets/member_avatar.dart';
import '../widgets/segmented_pill.dart';
import '../widgets/user_action_card.dart';
import '../windows/app_windows.dart';
import 'plan_card.dart';

enum _DrawerTab { overview, logs, cost }

/// 全画布交互式「指挥台」主视图：
/// 顶部 Run 标题/历史切换（多 Run 时自动展开并发栏）+ 中央实时可编辑 DAG 画布 + 右侧三标签详情抽屉（概览 / 记录 / 成本）。
/// 底部复用于全应用唯一的 Composer 输入区，不再自建第二套输入框。
class OrchestratorConsole extends StatefulWidget {
  const OrchestratorConsole({
    super.key,
    required this.room,
    required this.compact,
    required this.topInset,
    this.bottomInset = 0,
    this.onPrefillComposer,
    this.onRequestNewRun,
    this.onTapOrchestrator,
  });

  final RoomController room;
  final bool compact;
  final double topInset;
  final double bottomInset;
  final ValueChanged<String>? onPrefillComposer;
  final VoidCallback? onRequestNewRun;
  final VoidCallback? onTapOrchestrator;

  @override
  State<OrchestratorConsole> createState() => _OrchestratorConsoleState();
}

class _OrchestratorConsoleState extends State<OrchestratorConsole> {
  String? _selectedTaskId;
  String? _selectedChannelId;
  String? _hoverTaskId;
  int? _viewIteration;

  /// 「需要你决定」区是否展开；为空时按宽度自动：宽屏展开，窄屏收成一行，给编排图让出空间。
  bool? _itemsExpanded;
  _DrawerTab _drawerTab = _DrawerTab.overview;
  bool _drawerOpen = true;
  bool _canvasReady = false;
  bool _busy = false;
  String? _statusMsg;
  Timer? _statusTimer;
  RunWorktreeMergeReceipt? _lastMergeReceipt;

  final _taskInstCtrl = TextEditingController();
  String? _editingOwnerId;
  String? _syncedTaskKey;
  String? _observedRunId;

  @override
  void initState() {
    super.initState();
    _observedRunId = widget.room.selectedRunId.value;
    widget.room.selectedRunId.addListener(_onSelectedRunChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _canvasReady = true);
    });
  }

  @override
  void didUpdateWidget(covariant OrchestratorConsole oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.room, widget.room)) {
      oldWidget.room.selectedRunId.removeListener(_onSelectedRunChanged);
      widget.room.selectedRunId.addListener(_onSelectedRunChanged);
      _resetRunScopedState(widget.room.selectedRunId.value);
    }
  }

  void _onSelectedRunChanged() {
    final next = widget.room.selectedRunId.value;
    if (next == _observedRunId) return;
    if (mounted) {
      setState(() => _resetRunScopedState(next));
    } else {
      _resetRunScopedState(next);
    }
  }

  void _resetRunScopedState(String? nextRunId) {
    _observedRunId = nextRunId;
    _selectedTaskId = null;
    _selectedChannelId = null;
    _hoverTaskId = null;
    _viewIteration = null;
    _itemsExpanded = null;
    _lastMergeReceipt = null;
    _editingOwnerId = null;
    _syncedTaskKey = null;
    _statusTimer?.cancel();
    _statusMsg = null;
  }

  @override
  void dispose() {
    widget.room.selectedRunId.removeListener(_onSelectedRunChanged);
    _statusTimer?.cancel();
    _taskInstCtrl.dispose();
    super.dispose();
  }

  bool get _hasSelection => _selectedTaskId != null || _selectedChannelId != null;

  void _clearSelection() {
    if (!_hasSelection) return;
    setState(() {
      _selectedTaskId = null;
      _selectedChannelId = null;
    });
  }

  void _selectRun(String runId) {
    setState(() {
      _selectedTaskId = null;
      _selectedChannelId = null;
      _hoverTaskId = null;
      _viewIteration = null;
      _itemsExpanded = null;
      _lastMergeReceipt = null;
      _setStatus(null);
    });
    unawaited(widget.room.selectRun(runId));
  }

  void _selectTask(OrchestratorRun run, PlanTask task) {
    // 再点一次已选中的任务即取消选择。
    if (_selectedTaskId == task.id) {
      _clearSelection();
      return;
    }
    setState(() {
      _selectedTaskId = task.id;
      _selectedChannelId = null;
      _drawerOpen = true;
      _editingOwnerId = task.owner;
      _taskInstCtrl.text = task.instruction;
      _syncedTaskKey = '${run.id}/${run.planVersion}/${task.id}';
    });
  }

  void _selectChannel(String channelId) {
    if (_selectedChannelId == channelId) {
      _clearSelection();
      return;
    }
    setState(() {
      _selectedChannelId = channelId;
      _selectedTaskId = null;
      _drawerOpen = true;
    });
  }

  void _setHover(String taskId, bool hovering) {
    final next = hovering ? taskId : (_hoverTaskId == taskId ? null : _hoverTaskId);
    if (next != _hoverTaskId) setState(() => _hoverTaskId = next);
  }

  /// 操作反馈：底部小提示，6 秒后自动消失。
  void _setStatus(String? msg) {
    _statusTimer?.cancel();
    _statusTimer = null;
    _statusMsg = msg;
    if (msg != null) {
      _statusTimer = Timer(const Duration(seconds: 6), () {
        if (mounted) setState(() => _statusMsg = null);
      });
    }
  }

  Future<void> _runWithFeedback(Future<void> Function() action, String okText) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _setStatus(null);
    });
    try {
      await action();
      if (mounted) setState(() => _setStatus(okText));
    } on BackendException catch (e) {
      if (mounted) setState(() => _setStatus(e.message));
    } on Object catch (e) {
      if (mounted) setState(() => _setStatus('$e'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _answerUserItem(OrchestratorRun run, RunUserItem item, {String? option, String? text}) => _runWithFeedback(
        () => widget.room.answerRunUserItem(
          run.id,
          userItemId: item.id,
          option: option,
          text: text,
          approve: option != null && (option.contains('同意') || option.contains('继续') || option.contains('允许')),
          extendTurns: item.kind == 'budget_exhausted' && (option?.contains('追加') ?? false) ? 15 : null,
          extendIterations: item.kind == 'iteration_exhausted' && (option?.contains('再来') ?? false) ? 1 : null,
        ),
        '已提交裁决：${option ?? text ?? '已回复'}',
      );

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final app = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([widget.room, widget.room.selectedRunId, app.hostMaxActiveRunsPerRoom]),
      builder: (context, _) {
        final runs = widget.room.runs;
        final run = widget.room.selectedRun;
        final activeIter = (_viewIteration ?? run?.iteration ?? 1).clamp(1, math.max(1, run?.iteration ?? 1)).toInt();
        final bottomGap = widget.bottomInset > 0
            ? widget.bottomInset + (widget.compact ? 14 : 22)
            : (widget.compact ? 8.0 : 14.0);
        return Padding(
          padding: EdgeInsets.fromLTRB(
            widget.compact ? 8 : 16,
            widget.topInset + 8,
            widget.compact ? 8 : 16,
            bottomGap,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildRunTopBar(context, app, runs, run),
              const SizedBox(height: 10),
              Expanded(
                child: run == null
                    ? _runPlaceholder(context)
                    : !_canvasReady ? const FlowLoading('正在排布任务图') : LayoutBuilder(
                        builder: (context, cons) {
                          // 右侧抽屉并排时，编排图画布至少保留约 600px；放不下时概览排在编排图下方，
                          // 选中任务 / 渠道的详情以浮层贴在画布右侧，点哪个节点都能立刻看到详情。
                          final sideBySide = !widget.compact && cons.maxWidth >= 940;
                          final inspector = _buildInspector(context, app, run, activeIter);
                          final canvas = _buildMainCanvas(context, app, run, activeIter, inlineOverview: !sideBySide);
                          if (sideBySide && _drawerOpen) {
                            return Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Expanded(child: canvas),
                                const SizedBox(width: 12),
                                SizedBox(width: 320, child: inspector ?? _buildTabsPanel(context, app, run, activeIter)),
                              ],
                            );
                          }
                          return Stack(
                            children: [
                              Positioned.fill(child: canvas),
                              if (inspector != null)
                                Positioned(
                                  top: 0,
                                  right: 0,
                                  bottom: 0,
                                  width: math.min(340.0, cons.maxWidth - 24),
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(18),
                                      boxShadow: [
                                        BoxShadow(color: c.shadow, blurRadius: 28, offset: const Offset(-6, 10)),
                                      ],
                                    ),
                                    child: inspector,
                                  ),
                                ),
                            ],
                          );
                        },
                      ),
              ),
              if (_statusMsg != null) ...[
                const SizedBox(height: 8),
                Center(
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
                    decoration: BoxDecoration(
                      color: c.cardHigh,
                      borderRadius: BorderRadius.circular(99),
                      border: Border.all(color: c.paneBorder),
                      boxShadow: [BoxShadow(color: c.shadow.withValues(alpha: 0.18), blurRadius: 12, offset: const Offset(0, 3))],
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.info_outline_rounded, size: 14, color: c.accent),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            _statusMsg!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: c.textSecondary),
                          ),
                        ),
                        const SizedBox(width: 2),
                        IconAction(
                          icon: Icons.close_rounded,
                          size: 24,
                          iconSize: 13,
                          tooltip: '关闭提示',
                          onTap: () => setState(() => _setStatus(null)),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  /// 顶部 Run 标题栏：标题 + 状态，右侧是迭代 / 预算 / 成本迷你仪表、历史下拉与更多菜单；
  /// 只有同时存在多个进行中的 Run 时才换成并发胶囊切换栏。
  Widget _buildRunTopBar(BuildContext context, AppController app, List<RunSummary> runs, OrchestratorRun? current) {
    final c = context.colors;
    final activeRuns = widget.room.activeRuns;
    final multiConcurrent = activeRuns.length > 1;
    final canStartAnother = app.hostMaxActiveRunsPerRoom.value > 1 && activeRuns.length < app.hostMaxActiveRunsPerRoom.value;
    final standaloneControls = current != null && widget.bottomInset <= 0;

    final Widget title = multiConcurrent
        ? Row(
            children: [
              Text('并发运行', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.textSecondary)),
              const SizedBox(width: 10),
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final r in activeRuns)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: _RunCapsule(summary: r, selected: r.id == current?.id, onTap: () => _selectRun(r.id)),
                        ),
                    ],
                  ),
                ),
              ),
              if (canStartAnother && widget.onRequestNewRun != null)
                IconAction(icon: Icons.add_rounded, size: 28, iconSize: 16, tooltip: '新建并行运行', onTap: widget.onRequestNewRun),
            ],
          )
        : Row(
            children: [
              Flexible(
                child: Text(
                  current?.title ?? '圆桌指挥台',
                  style: context.textStyles.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (current != null) ...[
                const SizedBox(width: 8),
                _StateBadge(label: current.state.label, color: _runStateColor(c, current.state)),
                if (current.observeOnly) ...[
                  const SizedBox(width: 6),
                  _StateBadge(label: '只读观察', color: c.accent),
                ],
              ],
            ],
          );

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
      decoration: BoxDecoration(
        color: c.paneSolid.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: c.paneBorder),
      ),
      child: LayoutBuilder(
        builder: (context, cons) {
          final stats = current == null ? null : _RunStats(run: current);
          // 指标放同一行时，标题至少还要留约 220px；放不下就把指标排到第二行。
          final inlineStats = stats != null && cons.maxWidth >= (standaloneControls ? 920 : 860);
          final row = Row(
            children: [
              IconAction(
                icon: Icons.hub_rounded,
                size: 28,
                iconSize: 16,
                color: c.accent,
                tooltip: '指挥者设置',
                onTap: widget.onTapOrchestrator,
              ),
              const SizedBox(width: 4),
              Expanded(child: title),
              if (inlineStats) ...[const SizedBox(width: 12), stats],
              const SizedBox(width: 8),
              if (runs.isNotEmpty) _buildHistoryMenu(context, runs, current),
              if (current != null) _buildMoreMenu(context, current),
              if (standaloneControls) ...[
                if (current.state == RunState.running)
                  IconAction(
                    icon: Icons.pause_rounded,
                    size: 30,
                    iconSize: 17,
                    tooltip: '暂停运行',
                    onTap: _busy ? null : () => _runWithFeedback(() => widget.room.pauseRun(current.id), '已暂停运行'),
                  ),
                if (current.state == RunState.paused)
                  IconAction(
                    icon: Icons.play_arrow_rounded,
                    size: 30,
                    iconSize: 18,
                    color: c.accent,
                    tooltip: '继续运行',
                    onTap: _busy ? null : () => _runWithFeedback(() => widget.room.resumeRun(current.id), '已恢复运行'),
                  ),
                if (current.state.isLive)
                  IconAction(
                    icon: Icons.stop_rounded,
                    size: 30,
                    iconSize: 17,
                    color: c.danger,
                    tooltip: '停止运行',
                    onTap: _busy ? null : () => _runWithFeedback(() => widget.room.stopRun(current.id), '已停止运行'),
                  ),
              ],
              if (!widget.compact)
                IconAction(
                  icon: _drawerOpen ? Icons.view_sidebar_rounded : Icons.view_sidebar_outlined,
                  size: 30,
                  iconSize: 17,
                  active: _drawerOpen,
                  tooltip: _drawerOpen ? '收起右侧抽屉' : '展开右侧抽屉',
                  onTap: () => setState(() => _drawerOpen = !_drawerOpen),
                ),
            ],
          );
          if (stats == null || inlineStats) return row;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              row,
              Padding(padding: const EdgeInsets.fromLTRB(32, 2, 0, 2), child: stats),
            ],
          );
        },
      ),
    );
  }

  Widget _buildHistoryMenu(BuildContext context, List<RunSummary> runs, OrchestratorRun? current) {
    final c = context.colors;
    return PopupMenuButton<String>(
      tooltip: '切换或查看历史运行',
      position: PopupMenuPosition.under,
      onSelected: (value) {
        if (value == '__more__') {
          unawaited(widget.room.loadMoreRuns());
        } else {
          _selectRun(value);
        }
      },
      itemBuilder: (context) => [
        for (final r in runs)
          PopupMenuItem<String>(
            value: r.id,
            child: Row(
              children: [
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(color: _runStateColor(c, r.state), shape: BoxShape.circle),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    r.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, fontWeight: r.id == current?.id ? FontWeight.w700 : FontWeight.w400),
                  ),
                ),
                const SizedBox(width: 8),
                Text(r.state.label, style: TextStyle(fontSize: 11, color: c.textTertiary)),
              ],
            ),
          ),
        if (widget.room.runsNextBefore != null)
          PopupMenuItem<String>(
            value: '__more__',
            enabled: !widget.room.loadingMoreRuns,
            child: Text(widget.room.loadingMoreRuns ? '加载中…' : '加载更多历史…'),
          ),
      ],
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 9),
        decoration: BoxDecoration(
          color: c.cardHigh,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: c.paneBorder),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.history_rounded, size: 14, color: c.textSecondary),
            const SizedBox(width: 4),
            Text('历史 (${runs.length})', style: TextStyle(fontSize: 11.5, color: c.textSecondary, fontWeight: FontWeight.w500)),
            Icon(Icons.arrow_drop_down_rounded, size: 16, color: c.textSecondary),
          ],
        ),
      ),
    );
  }

  /// 次要操作收进「更多」：同步到圆桌记忆、查看指挥者设置。
  Widget _buildMoreMenu(BuildContext context, OrchestratorRun run) {
    final synced = run.memorySyncState == 'synced';
    return PopupMenuButton<String>(
      tooltip: '更多操作',
      position: PopupMenuPosition.under,
      icon: const Icon(Icons.more_horiz_rounded, size: 18),
      iconSize: 18,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 200),
      onSelected: (value) {
        switch (value) {
          case 'memory':
            unawaited(_runWithFeedback(() => widget.room.syncRunToMemory(run.id), '已提交圆桌记忆同步提案'));
          case 'conductor':
            widget.onTapOrchestrator?.call();
        }
      },
      itemBuilder: (context) => [
        PopupMenuItem<String>(
          value: 'memory',
          enabled: !_busy && !synced,
          child: Row(
            children: [
              Icon(synced ? Icons.check_circle_outline_rounded : Icons.psychology_outlined, size: 16),
              const SizedBox(width: 8),
              Text(run.memorySyncState == 'none' ? '同步到圆桌记忆' : run.memorySyncLabel),
            ],
          ),
        ),
        if (widget.onTapOrchestrator != null)
          const PopupMenuItem<String>(
            value: 'conductor',
            child: Row(
              children: [
                Icon(Icons.hub_outlined, size: 16),
                SizedBox(width: 8),
                Text('指挥者设置'),
              ],
            ),
          ),
      ],
    );
  }

  Widget _runPlaceholder(BuildContext context) {
    final room = widget.room;
    final selected = room.selectedRunId.value;
    final error = room.runReadErrors[selected] ?? room.runListError;
    if (error != null) {
      return Center(child: TextButton.icon(
        onPressed: () => selected == null ? room.refreshRuns() : room.selectRun(selected),
        icon: const Icon(Icons.refresh_rounded), label: const Text('读取运行失败，重试'),
      ));
    }
    if (room.loading || room.loadingRuns || room.selectedRunSummary != null) {
      return const FlowLoading('正在读取指挥运行');
    }
    return _buildEmptyState(context);
  }

  Widget _buildEmptyState(BuildContext context) {
    final c = context.colors;
    return Container(
      decoration: BoxDecoration(
        color: c.paneSolid.withValues(alpha: 0.94),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.paneBorder),
      ),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.hub_outlined, size: 40, color: c.accent.withValues(alpha: 0.85)),
              const SizedBox(height: 12),
              Text('用一段话启动圆桌指挥者', style: context.textStyles.titleMedium),
              const SizedBox(height: 6),
              Text(
                '在下方输入框直接交代目标、分工、交流轮次与迭代要求，指挥者会先拟定安排给你确认，确认后自动派单、跟进与验收。',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, color: c.textSecondary),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 画布：安排卡 / 收尾总结 → 待你决定 → 隔离分支横幅 → 任务编排图（主角）；窄屏时概览排在最下方。
  Widget _buildMainCanvas(
    BuildContext context,
    AppController app,
    OrchestratorRun run,
    int activeIter, {
    required bool inlineOverview,
  }) {
    final c = context.colors;
    final plan = run.plan;
    final taskRuns = run.tasksForIteration(activeIter);
    final pendingItems = [
      for (final item in run.pendingUserItems)
        if (!(run.state == RunState.draft && item.kind == 'plan_confirm')) item,
    ];
    final hasGraph = plan != null && plan.tasks.isNotEmpty;

    return Container(
      decoration: BoxDecoration(
        color: c.paneSolid.withValues(alpha: 0.95),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.paneBorder),
      ),
      // 点画布空白处取消选择（节点、按钮自己的点击优先）。
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _hasSelection ? _clearSelection : null,
        child: ListView(
          padding: const EdgeInsets.all(14),
          scrollCacheExtent: const ScrollCacheExtent.viewport(.3),
          children: [
              if (run.state == RunState.draft || run.state == RunState.compiling) ...[
                OrchestratorPlanCard(
                  key: ValueKey(run.id),
                  room: widget.room,
                  run: run,
                  onTapOrchestrator: widget.onTapOrchestrator,
                  onRequestEdit: widget.onPrefillComposer == null ? null : () => widget.onPrefillComposer!('帮我修改安排：'),
                ),
                const SizedBox(height: 14),
              ],
              if (run.summary != null && run.summary!.isNotEmpty) ...[
                _buildSummary(context, run),
                const SizedBox(height: 12),
              ],
              if (pendingItems.isNotEmpty) ...[
                _buildPendingBar(context, pendingItems, expanded: _itemsExpanded ?? !inlineOverview),
                if (_itemsExpanded ?? !inlineOverview)
                  for (final item in pendingItems)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: RunUserItemCard(
                        item: item,
                        busy: _busy,
                        dense: true,
                        onOption: (opt) => unawaited(_answerUserItem(run, item, option: opt)),
                        onText: (txt) => unawaited(_answerUserItem(run, item, text: txt)),
                      ),
                    ),
                const SizedBox(height: 12),
              ],
              if (run.hasIsolatedWorktrees) ...[
                _buildWorktreeBanner(context, app, run),
                const SizedBox(height: 12),
              ],
              if (hasGraph)
                Builder(builder: (ctx) => _buildInteractiveDag(ctx, app, run, plan, taskRuns, activeIter))
              else if (run.channels.isNotEmpty)
                _buildChannelChips(context, app, run),
              if (inlineOverview) ...[
                const SizedBox(height: 12),
                SizedBox(height: 380, child: Builder(builder: (ctx) => _buildTabsPanel(ctx, app, run, activeIter))),
              ],
          ],
        ),
      ),
    );
  }

  /// 「需要你决定」标题条：收起时一行显示第一项的问题，点一下展开处理；展开时作为分组标题，可再收起。
  Widget _buildPendingBar(BuildContext context, List<RunUserItem> items, {required bool expanded}) {
    final c = context.colors;
    final first = items.first;
    final preview = first.title.isNotEmpty ? first.title : first.question;
    return Pressable(
      onTap: () => setState(() => _itemsExpanded = !expanded),
      pressScale: 0.99,
      tooltip: expanded ? '收起，给编排图让出空间' : '展开处理',
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
        decoration: BoxDecoration(
          color: c.warning.withValues(alpha: (c.isDark ? 0.1 : 0.07) + (hi ? 0.05 : 0)),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: c.warning.withValues(alpha: 0.35)),
        ),
        child: Row(
          children: [
            Icon(Icons.flag_rounded, size: 15, color: c.warning),
            const SizedBox(width: 6),
            Text('需要你决定', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: c.warning)),
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 0.5),
              decoration: BoxDecoration(color: c.warning, borderRadius: BorderRadius.circular(99)),
              child: Text('${items.length}', style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: Colors.black)),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: expanded
                  ? const SizedBox.shrink()
                  : Text(
                      preview,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: c.text),
                    ),
            ),
            const SizedBox(width: 8),
            Text(expanded ? '收起' : '展开处理', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.warning)),
            Icon(expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 17, color: c.warning),
          ],
        ),
      ),
    );
  }

  Widget _buildSummary(BuildContext context, OrchestratorRun run) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
      decoration: BoxDecoration(
        color: c.success.withValues(alpha: c.isDark ? 0.1 : 0.07),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.success.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.task_alt_rounded, size: 15, color: c.success),
              const SizedBox(width: 6),
              Text('收尾总结', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: c.success)),
            ],
          ),
          const SizedBox(height: 6),
          Text(run.summary!, style: TextStyle(fontSize: 12.5, height: 1.5, color: c.text)),
        ],
      ),
    );
  }

  /// 仅当本次运行启用了隔离工作树（Worktree）时才出现的合入横幅：一行状态 + 三个由轻到重的操作。
  Widget _buildWorktreeBanner(BuildContext context, AppController app, OrchestratorRun run) {
    final c = context.colors;
    final hasConflict = run.integration.state == 'conflict';
    final tint = hasConflict ? c.warning : c.accent;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 9, 10, 9),
      decoration: BoxDecoration(
        color: tint.withValues(alpha: c.isDark ? 0.08 : 0.05),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: tint.withValues(alpha: 0.32)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.call_merge_rounded, size: 16, color: tint),
                  const SizedBox(width: 6),
                  Text('隔离分支合并', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                  const SizedBox(width: 8),
                  _StateBadge(label: run.integration.stateLabel, color: hasConflict ? c.warning : c.success),
                  if (run.integration.commit != null) ...[
                    const SizedBox(width: 6),
                    Text(run.integration.commit!, style: monoStyle(context, size: 11, color: c.textTertiary)),
                  ],
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _ConsoleButton(
                    label: '预检合并',
                    icon: Icons.fact_check_outlined,
                    kind: _ConsoleButtonKind.outlined,
                    onTap: _busy
                        ? null
                        : () => _runWithFeedback(() async {
                              final r = await widget.room.mergeRunWorktrees(run.id, action: 'preview', target: 'integration');
                              if (mounted) setState(() => _lastMergeReceipt = r);
                            }, '已完成集成预检'),
                  ),
                  _ConsoleButton(
                    label: '合入集成分支',
                    icon: Icons.merge_rounded,
                    kind: _ConsoleButtonKind.tonal,
                    onTap: _busy
                        ? null
                        : () => _runWithFeedback(() async {
                              final r = await widget.room.mergeRunWorktrees(run.id, action: 'merge', target: 'integration');
                              if (mounted) setState(() => _lastMergeReceipt = r);
                            }, '已合入集成分支'),
                  ),
                  _ConsoleButton(
                    label: '发布到主工作区',
                    icon: Icons.publish_rounded,
                    kind: _ConsoleButtonKind.filled,
                    onTap: _busy
                        ? null
                        : () => _runWithFeedback(() async {
                              final r = await widget.room.mergeRunWorktrees(run.id, action: 'merge', target: 'workspace');
                              if (mounted) setState(() => _lastMergeReceipt = r);
                            }, '已发布至主工作区'),
                  ),
                ],
              ),
            ],
          ),
          if (_lastMergeReceipt != null && _lastMergeReceipt!.results.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (final res in _lastMergeReceipt!.results)
              Container(
                margin: const EdgeInsets.only(bottom: 4),
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                decoration: BoxDecoration(
                  color: c.codeBg,
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(color: res.ok ? c.success.withValues(alpha: 0.35) : c.danger.withValues(alpha: 0.4)),
                ),
                child: Row(
                  children: [
                    Icon(res.ok ? Icons.check_rounded : Icons.error_outline_rounded, size: 14, color: res.ok ? c.success : c.danger),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '${app.nameOf(res.memberId)} · ${res.branch} → ${TaskWorktreeInfo.mergeStateLabelOf(res.state)}'
                        '${res.conflicts.isNotEmpty ? '（冲突：${res.conflicts.join(', ')}）' : ''}',
                        style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildChannelChips(BuildContext context, AppController app, OrchestratorRun run) {
    final c = context.colors;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text('交流渠道', style: TextStyle(fontSize: 11, color: c.textTertiary)),
        for (final ch in run.channels)
          Tooltip(
            message: '${ch.purpose.isEmpty ? '' : '${ch.purpose}\n'}已发 ${ch.usedMessages} 条 · 点选可直接改轮次上限',
            child: Pressable(
              onTap: () => _selectChannel(ch.id),
              pressScale: 0.96,
              builder: (context, hi, _) {
                final selected = _selectedChannelId == ch.id;
                return AnimatedContainer(
                  duration: Motion.fast,
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                  decoration: BoxDecoration(
                    color: selected ? c.accent.withValues(alpha: c.isDark ? 0.18 : 0.1) : (hi ? c.hover : c.cardHigh),
                    borderRadius: BorderRadius.circular(99),
                    border: Border.all(
                      color: selected ? c.accent : (ch.exhausted ? c.warning.withValues(alpha: 0.55) : c.paneBorder),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.compare_arrows_rounded, size: 13, color: ch.exhausted ? c.warning : c.accent),
                      const SizedBox(width: 4),
                      Text(
                        ch.members.map(app.nameOf).join(' ↔ '),
                        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.text),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '${ch.usedRounds}/${ch.rounds ?? '不限'} 轮',
                        style: TextStyle(fontSize: 11, color: ch.exhausted ? c.warning : c.textTertiary),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
      ],
    );
  }

  /// 任务编排图：标题行（任务数 · 迭代切换 · 迭代上限）+ 交流渠道 + 分层 DAG。
  /// 悬停或选中任务时高亮它的上下游连线；选中时其余任务淡出，依赖关系一目了然。
  Widget _buildInteractiveDag(
    BuildContext context,
    AppController app,
    OrchestratorRun run,
    OrchestratorPlan plan,
    Map<String, OrchestratorTaskRun> taskRuns,
    int activeIter,
  ) {
    final c = context.colors;
    final levels = computeTaskLevels(plan.tasks);
    final focus = _hoverTaskId ?? _selectedTaskId;
    final related = <String>{};
    final selected = _selectedTaskId;
    if (selected != null && plan.tasks.any((t) => t.id == selected)) {
      related.add(selected);
      for (final t in plan.tasks) {
        if (t.id == selected) related.addAll(t.dependsOn);
        if (t.dependsOn.contains(selected)) related.add(t.id);
      }
    }
    final edges = <FlowEdge>[
      for (final t in plan.tasks)
        for (final dep in t.dependsOn)
          if (taskRuns[t.id]?.state == OrchTaskState.working)
            FlowEdge(dep, t.id, live: true, color: c.accent)
          else if (focus != null && (t.id == focus || dep == focus))
            FlowEdge(dep, t.id, color: c.accent)
          else
            FlowEdge(dep, t.id),
    ];
    final done = taskRuns.values.where((tr) => tr.state == OrchTaskState.done).length;

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
      decoration: BoxDecoration(
        color: c.codeBg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: c.paneBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.account_tree_outlined, size: 14, color: c.textTertiary),
              const SizedBox(width: 6),
              Text('任务编排', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: c.text)),
              const SizedBox(width: 8),
              Text('$done/${plan.tasks.length} 完成', style: TextStyle(fontSize: 11, color: c.textTertiary)),
              const SizedBox(width: 4),
              Tooltip(
                message: '点选任务：改负责人、改说明、催办、跳过、重试或查看工作过程\n再点一次或点空白处取消选择',
                child: Icon(Icons.info_outline_rounded, size: 13, color: c.textTertiary),
              ),
              const Spacer(),
              if (run.iteration > 1)
                SizedBox(
                  width: 64.0 * run.iteration,
                  child: SegmentedPill<int>(
                    values: [for (var i = 1; i <= run.iteration; i++) i],
                    selected: activeIter,
                    label: (i) => '第 $i 轮',
                    height: 26,
                    onChanged: (i) => setState(() {
                      _viewIteration = i;
                      _hoverTaskId = null;
                    }),
                  ),
                ),
              if (plan.cycle != null) ...[
                const SizedBox(width: 8),
                Tooltip(
                  message: '验收不通过时自动进入下一轮迭代',
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.loop_rounded, size: 13, color: c.accent),
                      const SizedBox(width: 3),
                      Text(
                        '最多 ${plan.cycle!.maxIterations} 轮',
                        style: TextStyle(fontSize: 11, color: c.accent, fontWeight: FontWeight.w600),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
          if (run.channels.isNotEmpty) ...[
            const SizedBox(height: 8),
            _buildChannelChips(context, app, run),
          ],
          const SizedBox(height: 12),
          FlowGraph(
            edges: edges,
            edgeColor: c.textTertiary.withValues(alpha: 0.85),
            labelStyle: TextStyle(fontSize: 10.5, color: c.textSecondary),
            labelBackground: c.codeBg,
            nodeWidth: 270,
            minNodeWidth: 220,
            hGap: 20,
            vGap: 42,
            children: [
              for (final t in plan.tasks)
                FlowNode(
                  id: t.id,
                  level: levels[t.id] ?? 0,
                  child: _DagTaskCard(
                    task: t,
                    taskRun: taskRuns[t.id],
                    ownerName: app.nameOf(taskRuns[t.id]?.ownerId ?? t.owner),
                    locked: plan.isTaskLocked(t.id),
                    selected: _selectedTaskId == t.id,
                    dimmed: related.isNotEmpty && !related.contains(t.id),
                    onTap: () => _selectTask(run, t),
                    onHover: (h) => _setHover(t.id, h),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// 选中任务或交流渠道时的详情面板；没有选中时返回 null（显示概览抽屉）。
  Widget? _buildInspector(BuildContext context, AppController app, OrchestratorRun run, int activeIter) {
    final plan = run.plan;
    final task = (_selectedTaskId == null || plan == null) ? null : plan.tasks.where((t) => t.id == _selectedTaskId).firstOrNull;
    if (task != null) {
      final key = '${run.id}/${run.planVersion}/${task.id}';
      if (_syncedTaskKey != key) {
        // 安排版本变化时同步编辑草稿；输入框内容在本帧结束后再改，避免在构建期间通知输入框重建。
        _syncedTaskKey = key;
        _editingOwnerId = task.owner;
        final text = task.instruction;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _syncedTaskKey == key) _taskInstCtrl.text = text;
        });
      }
      return _buildTaskInspector(context, app, run, task, run.tasksForIteration(activeIter)[task.id], activeIter);
    }
    final channel = _selectedChannelId == null ? null : run.channels.where((ch) => ch.id == _selectedChannelId).firstOrNull;
    if (channel != null) return _buildChannelInspector(context, app, run, channel);
    return null;
  }

  /// 概览 / 记录 / 成本 三个标签的抽屉。
  Widget _buildTabsPanel(BuildContext context, AppController app, OrchestratorRun run, int activeIter) {
    final c = context.colors;
    return Container(
      decoration: BoxDecoration(
        color: c.paneSolid.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.paneBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
            child: SegmentedPill<_DrawerTab>(
              values: _DrawerTab.values,
              selected: _drawerTab,
              label: (tab) => switch (tab) {
                _DrawerTab.overview => '概览',
                _DrawerTab.logs => '记录',
                _DrawerTab.cost => '成本',
              },
              onChanged: (tab) => setState(() => _drawerTab = tab),
            ),
          ),
          Expanded(
            child: switch (_drawerTab) {
              _DrawerTab.overview => _buildOverviewTab(context, app, run, activeIter),
              _DrawerTab.logs => _buildLogsTab(context, app, run),
              _DrawerTab.cost => _buildCostTab(context, app, run),
            },
          ),
        ],
      ),
    );
  }

  Widget _buildTaskInspector(
    BuildContext context,
    AppController app,
    OrchestratorRun run,
    PlanTask task,
    OrchestratorTaskRun? tr,
    int activeIter,
  ) {
    final c = context.colors;
    final roomMembers = app.roomById(widget.room.roomId)?.memberIds ?? const <String>[];
    final currentOwner = _editingOwnerId ?? tr?.ownerId ?? task.owner;
    final ownerChoices = {...roomMembers, task.owner, currentOwner}.toList();
    final state = tr?.state ?? OrchTaskState.planned;
    final ownerId = tr?.ownerId ?? task.owner;

    Future<void> act(String action, String ok, {String? ownerOverride}) => _runWithFeedback(
          () => widget.room.runTaskAction(
            run.id,
            task.id,
            action: action,
            iteration: tr!.iteration,
            attempt: tr.attempt,
            ownerId: ownerOverride,
          ),
          ok,
        );

    return _InspectorFrame(
      leading: MemberAvatar(memberId: ownerId, name: app.nameOf(ownerId), size: 26, ring: state == OrchTaskState.working),
      title: task.title,
      subtitle: '${app.nameOf(ownerId)} · ${task.kindLabel}${task.workspace != null ? ' · ${task.workspace}' : ''}',
      onClose: _clearSelection,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(14, 2, 14, 14),
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              _StateBadge(label: state.label, color: _taskStateColor(c, state)),
              _StateBadge(label: task.accessLabel, color: c.accent),
              if (run.plan?.isTaskLocked(task.id) ?? false) _StateBadge(label: '你指定的', color: c.textSecondary),
              if ((tr?.nudges ?? 0) > 0) _StateBadge(label: '已催 ${tr!.nudges} 次', color: c.warning),
            ],
          ),
          if (tr?.report != null) ...[
            const SizedBox(height: 12),
            Container(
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
                      Text('最新汇报', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.textSecondary)),
                      const Spacer(),
                      _StateBadge(
                        label: tr!.report!.evidenceStatusLabel,
                        color: tr.report!.evidenceStatus == 'verified' ? c.success : c.warning,
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(tr.report!.summary, style: TextStyle(fontSize: 12, height: 1.45, color: c.text)),
                  for (final w in tr.report!.evidenceWarnings) ...[
                    const SizedBox(height: 4),
                    Text('⚠ $w', style: TextStyle(fontSize: 11.5, color: c.warning)),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 14),
          const SectionLabel('实时干预'),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (tr?.turnKey != null)
                _ConsoleButton(
                  label: '查看工作过程',
                  icon: Icons.open_in_new_rounded,
                  kind: _ConsoleButtonKind.tonal,
                  onTap: () {
                    final tk = tr!.turnKey!;
                    final notifier = widget.room.byTurnKey(tk) ??
                        ValueNotifier<Message>(
                          Message(
                            id: 'orch-turn-$tk',
                            roomId: widget.room.roomId,
                            authorId: tr.ownerId,
                            body: tr.report?.summary ?? task.title,
                            createdAt: tr.startedAt ?? DateTime.now(),
                            processRef: ProcessRef(turnKey: tk),
                          ),
                        );
                    openTurnDetail(context, room: widget.room, message: notifier);
                  },
                ),
              if (tr != null && tr.state == OrchTaskState.working)
                _ConsoleButton(
                  label: '催办',
                  icon: Icons.notifications_active_outlined,
                  onTap: _busy ? null : () => act('nudge', '已催办 ${app.nameOf(tr.ownerId)}'),
                ),
              _ConsoleButton(
                label: '跳过',
                icon: Icons.skip_next_rounded,
                onTap: _busy || tr == null ? null : () => act('skip', '已跳过任务「${task.title}」'),
              ),
              _ConsoleButton(
                label: '重试',
                icon: Icons.refresh_rounded,
                onTap: _busy || tr == null ? null : () => act('retry', '已触发重试「${task.title}」', ownerOverride: _editingOwnerId),
              ),
            ],
          ),
          const SizedBox(height: 16),
          const SectionLabel('调整安排'),
          const SizedBox(height: 8),
          Text('负责人', style: TextStyle(fontSize: 11.5, color: c.textSecondary)),
          const SizedBox(height: 4),
          DropdownButtonFormField<String>(
            initialValue: ownerChoices.contains(currentOwner) ? currentOwner : null,
            isDense: true,
            items: [
              for (final id in ownerChoices) DropdownMenuItem(value: id, child: Text(app.nameOf(id))),
            ],
            onChanged: (v) {
              if (v != null) setState(() => _editingOwnerId = v);
            },
          ),
          const SizedBox(height: 10),
          Text('任务说明', style: TextStyle(fontSize: 11.5, color: c.textSecondary)),
          const SizedBox(height: 4),
          TextField(
            controller: _taskInstCtrl,
            minLines: 3,
            maxLines: 6,
            style: const TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 8),
          ListenableBuilder(
            listenable: _taskInstCtrl,
            builder: (context, _) {
              final ownerChanged = _editingOwnerId != null && _editingOwnerId != task.owner;
              final textChanged = _taskInstCtrl.text.trim() != task.instruction;
              final dirty = ownerChanged || textChanged;
              return Row(
                children: [
                  Expanded(
                    child: Text(
                      dirty ? '改动会直接生效，指挥者会按新安排派单' : '修改负责人或说明后可应用',
                      style: TextStyle(fontSize: 11, color: dirty ? c.textSecondary : c.textTertiary),
                    ),
                  ),
                  if (dirty)
                    TextButton(
                      onPressed: () => setState(() {
                        _editingOwnerId = task.owner;
                        _taskInstCtrl.text = task.instruction;
                      }),
                      child: const Text('还原', style: TextStyle(fontSize: 12)),
                    ),
                  _ConsoleButton(
                    label: '应用改动',
                    icon: Icons.check_rounded,
                    kind: _ConsoleButtonKind.filled,
                    onTap: !dirty || _busy
                        ? null
                        : () => _runWithFeedback(
                              () => widget.room.patchRunPlan(
                                run.id,
                                [
                                  if (ownerChanged) PlanPatchOp(op: 'set', path: 'tasks.${task.id}.owner', value: _editingOwnerId),
                                  if (textChanged) PlanPatchOp(op: 'set', path: 'tasks.${task.id}.instruction', value: _taskInstCtrl.text.trim()),
                                ],
                                note: '指挥台调整任务 ${task.title}',
                              ),
                              '已更新任务安排',
                            ),
                  ),
                ],
              );
            },
          ),
          if (tr?.worktree != null && tr!.worktree!.isolated) ...[
            const SizedBox(height: 16),
            const SectionLabel('隔离工作分支'),
            const SizedBox(height: 6),
            Text(tr.worktree!.branch ?? '-', style: monoStyle(context, size: 11.5, color: c.text)),
            const SizedBox(height: 2),
            Text(
              '${tr.worktree!.mergeStateLabel}${tr.worktree!.dirty ? ' · 存在未提交修改' : ''}',
              style: TextStyle(fontSize: 11.5, color: tr.worktree!.dirty ? c.warning : c.textSecondary),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildChannelInspector(
    BuildContext context,
    AppController app,
    OrchestratorRun run,
    OrchestratorChannelState ch,
  ) {
    final c = context.colors;
    final limit = ch.rounds ?? ch.effectiveLimit;
    final ratio = limit > 0 ? (ch.usedRounds / limit).clamp(0.0, 1.0) : 0.0;
    return _InspectorFrame(
      leading: Container(
        width: 26,
        height: 26,
        decoration: BoxDecoration(color: c.accent.withValues(alpha: 0.14), shape: BoxShape.circle),
        child: Icon(Icons.compare_arrows_rounded, size: 15, color: c.accent),
      ),
      title: ch.members.map(app.nameOf).join(' ↔ '),
      subtitle: ch.purpose.isEmpty ? '交流渠道' : ch.purpose,
      onClose: _clearSelection,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(14, 2, 14, 14),
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '已用 ${ch.usedRounds} / ${ch.rounds == null ? '不限（安全上限 ${ch.effectiveLimit}）' : '${ch.rounds} 轮'} · 已发 ${ch.usedMessages} 条',
                  style: TextStyle(fontSize: 12, color: c.text),
                ),
              ),
              if (ch.exhausted) _StateBadge(label: '已用完', color: c.warning),
            ],
          ),
          const SizedBox(height: 8),
          _MiniBar(ratio: ratio, color: ch.exhausted ? c.warning : c.accent, width: double.infinity),
          const SizedBox(height: 16),
          const SectionLabel('轮次上限（修改直接生效）'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final val in <int?>[1, 2, 3, 4, 6, null])
                ChoiceChip(
                  label: Text(val == null ? '不限' : '$val 轮'),
                  selected: ch.rounds == val,
                  visualDensity: VisualDensity.compact,
                  onSelected: _busy
                      ? null
                      : (_) => _runWithFeedback(
                            () => widget.room.patchRunPlan(
                              run.id,
                              [PlanPatchOp(op: 'set', path: 'channels.${ch.id}.rounds', value: val)],
                              note: '调整交流渠道轮次为 ${val ?? '不限'}',
                            ),
                            '已更新交流渠道轮次',
                          ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildOverviewTab(BuildContext context, AppController app, OrchestratorRun run, int activeIter) {
    final c = context.colors;
    final taskRuns = run.tasksForIteration(activeIter).values.toList();
    final taskTitles = {for (final t in run.plan?.tasks ?? const <PlanTask>[]) t.id: t.title};
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      children: [
        const SectionLabel('成员动态'),
        const SizedBox(height: 6),
        for (final tr in taskRuns)
          Container(
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: c.cardHigh,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: c.paneBorder),
            ),
            child: Row(
              children: [
                MemberAvatar(memberId: tr.ownerId, name: app.nameOf(tr.ownerId), size: 22, ring: false),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${app.nameOf(tr.ownerId)} · ${taskTitles[tr.taskId] ?? tr.taskId}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                      Text(
                        '${tr.state.label} · 活动 ${formatSince(tr.lastActivityAt)}${tr.nudges > 0 ? ' · 已催 ${tr.nudges} 次' : ''}',
                        style: TextStyle(fontSize: 11, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        if (run.iterations.isNotEmpty) ...[
          const SizedBox(height: 8),
          const SectionLabel('迭代测试与评审'),
          const SizedBox(height: 6),
          for (final it in run.iterations)
            Container(
              margin: const EdgeInsets.only(bottom: 6),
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
                      Text('第 ${it.iteration} 轮', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                      const SizedBox(width: 8),
                      Expanded(
                        child: it.testsTotal == null
                            ? const SizedBox.shrink()
                            : Text(
                                '通过 ${it.testsPassed ?? 0}/${it.testsTotal}（失败 ${it.testsFailed ?? 0}）',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: (it.testsFailed ?? 0) == 0 ? c.success : c.warning,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                      ),
                      if (it.approved != null) ...[
                        const SizedBox(width: 6),
                        _StateBadge(label: it.approved! ? '已认可' : '待优化', color: it.approved! ? c.success : c.warning),
                      ],
                    ],
                  ),
                  if (it.reviewSummary.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(it.reviewSummary, style: TextStyle(fontSize: 11.5, color: c.textSecondary)),
                  ],
                ],
              ),
            ),
        ],
        if (run.checks.isNotEmpty) ...[
          const SizedBox(height: 8),
          const SectionLabel('验证命令记录'),
          const SizedBox(height: 6),
          for (final chk in run.checks)
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: c.cardHigh,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: chk.passed ? c.success.withValues(alpha: 0.35) : c.danger.withValues(alpha: 0.35)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(chk.command, style: const TextStyle(fontFamily: 'Consolas', fontSize: 11.5, fontWeight: FontWeight.w600)),
                  Text(
                    '第 ${chk.iteration} 轮 · ${chk.passed ? '通过' : '失败(${chk.exitCode})'} · ${chk.summary}',
                    style: TextStyle(fontSize: 11, color: chk.passed ? c.success : c.danger),
                  ),
                ],
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildLogsTab(BuildContext context, AppController app, OrchestratorRun run) {
    final c = context.colors;
    final logs = widget.room.runLogs[run.id] ?? const <RunLogEntry>[];
    if (logs.isEmpty) {
      return const EmptyHint(icon: Icons.receipt_long_outlined, title: '暂无调度记录', subtitle: '指挥者的每次唤醒、工具调用与笔记都会审计落盘。');
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      itemCount: logs.length,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (context, i) {
        final e = logs[logs.length - 1 - i];
        return Material(
          color: c.cardHigh,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: c.paneBorder),
          ),
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(clockLabel(e.at), style: TextStyle(fontSize: 10.5, color: c.textTertiary, fontFamily: 'Consolas')),
                    const SizedBox(width: 6),
                    Text(
                      e.actor == 'conductor' ? '指挥者' : (e.actor == 'host' ? '宿主' : app.nameOf(e.actor)),
                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.accent),
                    ),
                    const SizedBox(width: 6),
                    _StateBadge(label: e.kindLabel, color: c.textSecondary),
                    if (e.model != null) ...[
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          e.model!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.end,
                          style: TextStyle(fontSize: 10, color: c.textTertiary),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 4),
                Text(e.title, style: const TextStyle(fontSize: 12)),
                if (e.digest != null && e.digest!.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    dense: true,
                    shape: const Border(),
                    collapsedShape: const Border(),
                    title: Text('查看本次唤醒摘要', style: TextStyle(fontSize: 11, color: c.textSecondary)),
                    children: [
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(color: c.codeBg, borderRadius: BorderRadius.circular(8)),
                        child: SelectableText(e.digest!, style: const TextStyle(fontFamily: 'Consolas', fontSize: 10.5)),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildCostTab(BuildContext context, AppController app, OrchestratorRun run) {
    final c = context.colors;
    final u = run.usage;
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      children: [
        const SectionLabel('运行成本归因'),
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(color: c.cardHigh, borderRadius: BorderRadius.circular(12), border: Border.all(color: c.paneBorder)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '总计：${formatUsageCostLabel(u.totalTokens, u.estimatedUsd)}'
                '${u.estimatedUsd == null ? '（未配置单价）' : ''}',
                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 4),
              Text(
                '成员回合 ${u.turns}（已测 ${u.measuredTurns}）· 指挥唤醒 ${u.conductorTurns} · 耗时 ${formatElapsedMs(u.durationMs)}',
                style: TextStyle(fontSize: 11.5, color: c.textSecondary),
              ),
            ],
          ),
        ),
        if (u.byMember.isNotEmpty) ...[
          const SizedBox(height: 10),
          const SectionLabel('按成员拆分'),
          const SizedBox(height: 6),
          for (final m in u.byMember)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${app.nameOf(m.memberId)} (${m.model})',
                      style: const TextStyle(fontSize: 11.5),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Text(
                    '${m.turns} 轮 · ${formatUsageCostLabel(m.totalTokens, m.estimatedUsd)}',
                    style: TextStyle(fontSize: 11, color: c.textSecondary, fontFamily: 'Consolas'),
                  ),
                ],
              ),
            ),
        ],
        if (u.byIteration.isNotEmpty) ...[
          const SizedBox(height: 10),
          const SectionLabel('按迭代拆分'),
          const SizedBox(height: 6),
          for (final it in u.byIteration)
            Padding(
              padding: const EdgeInsets.only(bottom: 5),
              child: Row(
                children: [
                  Text('第 ${it.iteration} 轮', style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${it.turns} 回合 · ${formatUsageCostLabel(it.totalTokens, it.estimatedUsd)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                      style: monoStyle(context, size: 11, color: c.textSecondary),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ],
    );
  }
}

class _RunCapsule extends StatelessWidget {
  const _RunCapsule({required this.summary, required this.selected, required this.onTap});
  final RunSummary summary;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final dot = _runStateColor(c, summary.state);
    return InkWell(
      borderRadius: BorderRadius.circular(99),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? c.accentSoft : c.cardHigh,
          borderRadius: BorderRadius.circular(99),
          border: Border.all(color: selected ? c.accent : c.paneBorder),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(width: 7, height: 7, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
            const SizedBox(width: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 160),
              child: Text(
                summary.title,
                style: TextStyle(fontSize: 12, fontWeight: selected ? FontWeight.w700 : FontWeight.w500),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '第 ${summary.iteration}/${summary.maxIterations} 轮',
              style: TextStyle(fontSize: 10.5, color: c.textTertiary),
            ),
            if (summary.pendingUserItemCount > 0) ...[
              const SizedBox(width: 5),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(color: c.warning, borderRadius: BorderRadius.circular(99)),
                child: Text(
                  '${summary.pendingUserItemCount}',
                  style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: Colors.black),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _DagTaskCard extends StatelessWidget {
  const _DagTaskCard({
    required this.task,
    required this.taskRun,
    required this.ownerName,
    required this.locked,
    required this.selected,
    required this.onTap,
    this.dimmed = false,
    this.onHover,
  });

  final PlanTask task;
  final OrchestratorTaskRun? taskRun;
  final String ownerName;
  final bool locked;
  final bool selected;
  final VoidCallback onTap;

  /// 选中别的任务时，与它没有直接依赖关系的任务淡出。
  final bool dimmed;
  final ValueChanged<bool>? onHover;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final state = taskRun?.state ?? OrchTaskState.planned;
    final color = _taskStateColor(c, state);
    final evWarn = taskRun?.report?.evidenceWarnings.isNotEmpty ?? false;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: onHover == null ? null : (_) => onHover!(true),
      onExit: onHover == null ? null : (_) => onHover!(false),
      child: AnimatedOpacity(
        duration: Motion.fast,
        opacity: dimmed ? 0.42 : 1,
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: AnimatedContainer(
            duration: Motion.fast,
            decoration: BoxDecoration(
              color: selected ? Color.alphaBlend(c.accent.withValues(alpha: c.isDark ? 0.14 : 0.07), c.cardHigh) : c.cardHigh,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: selected ? c.accent : color.withValues(alpha: state == OrchTaskState.working ? 0.85 : 0.45),
                width: selected || state == OrchTaskState.working ? 1.5 : 1,
              ),
              boxShadow: selected
                  ? [BoxShadow(color: c.accent.withValues(alpha: 0.18), blurRadius: 14, offset: const Offset(0, 4))]
                  : null,
            ),
            padding: const EdgeInsets.all(10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    MemberAvatar(memberId: taskRun?.ownerId ?? task.owner, name: ownerName, size: 22, ring: false),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        task.title,
                        style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (locked)
                      Tooltip(
                        message: '这是你指定的，指挥者要改会先问你',
                        child: Icon(Icons.lock_outline_rounded, size: 13, color: c.textTertiary),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 5,
                  runSpacing: 4,
                  children: [
                    _StateBadge(label: state.label, color: color),
                    Text(
                      '$ownerName · ${task.kindLabel}${task.workspace != null ? ' · ${task.workspace}' : ''}',
                      style: TextStyle(fontSize: 11, color: c.textSecondary),
                    ),
                  ],
                ),
                if (taskRun?.worktree?.isolated == true || (taskRun?.nudges ?? 0) > 0 || evWarn) ...[
                  const SizedBox(height: 5),
                  Wrap(
                    spacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (taskRun?.worktree?.isolated == true)
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.call_split_rounded, size: 11.5, color: c.accent),
                            const SizedBox(width: 2),
                            Text('已隔离 · ${taskRun!.worktree!.mergeStateLabel}', style: TextStyle(fontSize: 10.5, color: c.accent)),
                          ],
                        ),
                      if ((taskRun?.nudges ?? 0) > 0)
                        Text('已催 ${taskRun!.nudges} 次', style: TextStyle(fontSize: 10.5, color: c.warning)),
                      if (evWarn)
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.warning_amber_rounded, size: 11.5, color: c.warning),
                            const SizedBox(width: 2),
                            Text('证据待核', style: TextStyle(fontSize: 10.5, color: c.warning)),
                          ],
                        ),
                    ],
                  ),
                ],
                if (taskRun?.report?.summary.isNotEmpty == true) ...[
                  const SizedBox(height: 5),
                  Text(
                    taskRun!.report!.summary,
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _StateBadge extends StatelessWidget {
  const _StateBadge({required this.label, required this.color});
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(99),
          border: Border.all(color: color.withValues(alpha: 0.35)),
        ),
        child: Text(label, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: color)),
      );
}

/// 详情面板外框：头像 / 图标 + 标题 + 副标题 + 关闭，下面是可滚动内容。
class _InspectorFrame extends StatelessWidget {
  const _InspectorFrame({
    required this.leading,
    required this.title,
    required this.subtitle,
    required this.onClose,
    required this.child,
  });

  final Widget leading;
  final String title;
  final String subtitle;
  final VoidCallback onClose;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      decoration: BoxDecoration(
        color: c.paneSolid,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.accent.withValues(alpha: 0.4)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 8, 10),
            child: Row(
              children: [
                leading,
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: c.text),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
                IconAction(
                  icon: Icons.close_rounded,
                  size: 28,
                  iconSize: 16,
                  tooltip: '关闭详情（再点一次节点也可取消选择）',
                  onTap: onClose,
                ),
              ],
            ),
          ),
          Divider(height: 1, color: c.divider),
          const SizedBox(height: 10),
          Expanded(child: child),
        ],
      ),
    );
  }
}

enum _ConsoleButtonKind { outlined, tonal, filled }

/// 指挥台统一的紧凑按钮：描边（一般操作）/ 浅强调（推荐）/ 实心（主操作），高度 30。
class _ConsoleButton extends StatelessWidget {
  const _ConsoleButton({
    required this.label,
    this.icon,
    this.kind = _ConsoleButtonKind.outlined,
    this.onTap,
  });

  final String label;
  final IconData? icon;
  final _ConsoleButtonKind kind;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final enabled = onTap != null;
    final (Color bg, Color fg, Color border) = switch (kind) {
      _ConsoleButtonKind.filled => (c.accent, Colors.white, Colors.transparent),
      _ConsoleButtonKind.tonal => (
          c.accent.withValues(alpha: c.isDark ? 0.16 : 0.1),
          c.accent,
          c.accent.withValues(alpha: 0.3),
        ),
      _ConsoleButtonKind.outlined => (
          Colors.transparent,
          c.text,
          c.isDark ? Colors.white.withValues(alpha: 0.14) : Colors.black.withValues(alpha: 0.12),
        ),
    };
    return Opacity(
      opacity: enabled ? 1 : 0.45,
      child: Pressable(
        onTap: onTap,
        pressScale: 0.96,
        builder: (context, hi, _) => AnimatedContainer(
          duration: Motion.fast,
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: hi && enabled
                ? (kind == _ConsoleButtonKind.filled ? Color.lerp(bg, Colors.white, 0.12) : Color.alphaBlend(c.hover, bg))
                : bg,
            borderRadius: BorderRadius.circular(15),
            border: Border.all(color: border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 14, color: fg),
                const SizedBox(width: 5),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: kind == _ConsoleButtonKind.filled ? FontWeight.w600 : FontWeight.w500,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 标题栏右侧的运行指标：迭代、回合预算、时长预算（带迷你进度条，80% 起变橙）与 Token 成本。
class _RunStats extends StatelessWidget {
  const _RunStats({required this.run});
  final OrchestratorRun run;

  @override
  Widget build(BuildContext context) {
    final b = run.budget;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (run.maxIterations > 1) ...[
          _Stat(
            icon: Icons.loop_rounded,
            text: '第 ${run.iteration}/${run.maxIterations} 轮',
            tooltip: '迭代轮次：验收不通过时进入下一轮',
          ),
          const SizedBox(width: 12),
        ],
        _Stat(
          icon: Icons.repeat_rounded,
          text: '${b.turnsUsed}/${b.maxTurns}',
          ratio: b.turnsRatio,
          tooltip: '成员回合预算：已用 ${b.turnsUsed}，上限 ${b.maxTurns}',
        ),
        const SizedBox(width: 12),
        _Stat(
          icon: Icons.schedule_rounded,
          text: '${b.elapsedMinutes}/${b.maxMinutes} 分',
          ratio: b.minutesRatio,
          tooltip: '时长预算：已用 ${b.elapsedMinutes} 分钟，上限 ${b.maxMinutes} 分钟',
        ),
        const SizedBox(width: 12),
        _Stat(
          icon: Icons.toll_rounded,
          text: formatUsageCostLabel(run.usage.totalTokens, run.usage.estimatedUsd),
          tooltip: 'Token 用量与估算成本（明细见右侧「成本」）',
        ),
      ],
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat({required this.icon, required this.text, required this.tooltip, this.ratio});
  final IconData icon;
  final String text;
  final String tooltip;
  final double? ratio;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final warn = (ratio ?? 0) >= 0.8;
    final tone = warn ? c.warning : c.textSecondary;
    return Tooltip(
      message: tooltip,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: warn ? c.warning : c.textTertiary),
          const SizedBox(width: 4),
          Text(text, style: monoStyle(context, size: 11, color: tone)),
          if (ratio != null) ...[
            const SizedBox(width: 6),
            _MiniBar(ratio: ratio!, color: warn ? c.warning : c.accent, width: 30),
          ],
        ],
      ),
    );
  }
}

class _MiniBar extends StatelessWidget {
  const _MiniBar({required this.ratio, required this.color, required this.width});
  final double ratio;
  final Color color;
  final double width;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      width: width,
      height: 4,
      alignment: Alignment.centerLeft,
      decoration: BoxDecoration(
        color: c.isDark ? Colors.white.withValues(alpha: 0.08) : Colors.black.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(2),
      ),
      child: FractionallySizedBox(
        widthFactor: ratio.clamp(0.0, 1.0),
        child: Container(decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(2))),
      ),
    );
  }
}

Color _runStateColor(AppColors c, RunState s) => switch (s) {
      RunState.running => const Color(0xFF3BE6C4),
      RunState.draft || RunState.compiling => c.accent,
      RunState.waitingUser || RunState.paused => c.warning,
      RunState.done => c.success,
      RunState.stopped || RunState.failed => c.danger,
    };

Color _taskStateColor(AppColors c, OrchTaskState s) => switch (s) {
      OrchTaskState.working => const Color(0xFF3BE6C4),
      OrchTaskState.done => c.success,
      OrchTaskState.planned || OrchTaskState.waitingMember => c.textSecondary,
      OrchTaskState.blocked || OrchTaskState.uncertain => c.warning,
      OrchTaskState.failed => c.danger,
      OrchTaskState.skipped => c.textTertiary,
    };
