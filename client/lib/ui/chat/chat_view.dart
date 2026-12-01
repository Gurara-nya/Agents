import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/decor_ticker.dart';
import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../../state/settings.dart';
import '../members/agent_page.dart';
import '../orchestrator/orchestrator_console.dart';
import '../orchestrator/orchestrator_sheets.dart';
import '../sheets/attention_sheet.dart';
import '../sheets/member_sheet.dart';
import '../sheets/memory_sheet.dart';
import '../sheets/search_sheet.dart';
import '../sheets/settings_sheet.dart';
import '../widgets/common.dart';
import '../widgets/glass.dart';
import '../widgets/member_avatar.dart';
import '../widgets/orbit_logo.dart';
import '../widgets/question_card.dart';
import '../widgets/sidebar_glyph.dart';
import '../widgets/size_reporter.dart';
import 'chat_nav_rail.dart';
import 'composer.dart';
import 'flow_view.dart';
import 'round_block.dart';
import 'relay_bar.dart';

/// 中栏（Liquid Glass 布局）：消息列表铺满，标题栏与输入区浮在列表之上，
/// 消息从玻璃下方滚过；输入区的实际高度决定列表底部留白。
class ChatView extends StatefulWidget {
  const ChatView({
    super.key,
    required this.room,
    required this.compact,
    this.onBack,
    this.onToggleContext,
    this.inspectorShown,
    this.onToggleSidebar,
    this.sidebarShown,
  });

  final RoomController room;
  final bool compact;
  final VoidCallback? onBack;
  final VoidCallback? onToggleContext;

  /// 宽屏：协作面板此刻是否展开（工具栏按钮的选中态）。手机上为 null（按钮是进入协作面板页）。
  final ValueListenable<bool>? inspectorShown;

  /// 宽屏：收起 / 展开左侧栏（顶栏最左边的按钮，macOS / iPadOS 的位置）。
  final VoidCallback? onToggleSidebar;
  final ValueListenable<bool>? sidebarShown;

  @override
  State<ChatView> createState() => _ChatViewState();
}

class _ChatViewState extends State<ChatView> {
  final _scroll = ScrollController();
  final Map<String, GlobalKey> _keys = {};
  final _bottomInset = ValueNotifier<double>(150);
  final _composerIntent = ValueNotifier<ComposerIntent?>(null);
  bool _showJump = false;

  /// 入场动画只给刚打开圆桌时第一屏的轮次：往回翻历史时轮次被懒加载重建，不再一条条淡入
  /// （每条淡入都要开一个离屏图层，快速滚动时会成片掉帧）。
  final Set<String> _introduced = {};
  DateTime _openedAt = DateTime.now();

  double get _headerHeight => widget.compact ? 58 : 68;

  bool _shouldIntro(String roundId) =>
      DateTime.now().difference(_openedAt) < const Duration(milliseconds: 900) && _introduced.add(roundId);

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    widget.room.highlight.addListener(_onHighlight);
  }

  @override
  void didUpdateWidget(covariant ChatView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.room, widget.room)) {
      oldWidget.room.highlight.removeListener(_onHighlight);
      widget.room.highlight.addListener(_onHighlight);
      _keys.clear();
      _introduced.clear();
      _openedAt = DateTime.now();
    }
  }

  @override
  void dispose() {
    widget.room.highlight.removeListener(_onHighlight);
    _scroll.dispose();
    _bottomInset.dispose();
    _composerIntent.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    final show = pos.pixels > 420;
    if (show != _showJump) setState(() => _showJump = show);
    // F3：reverse:true 列表中接近最大滚动位置即到达历史顶部，自动预加载更早消息。
    if (widget.room.hasMoreHistory &&
        !widget.room.loadingOlder &&
        pos.maxScrollExtent > 0 &&
        pos.pixels >= pos.maxScrollExtent - 360) {
      unawaited(widget.room.loadOlderHistory());
    }
  }

  /// 引用/导航跳转：目标已构建就直接滚过去；否则智能判断上下方向分段滚动查找。
  Future<void> _onHighlight() async {
    final id = widget.room.highlight.value;
    if (id == null) return;
    final reduced = VisualPrefs.reduced(context);
    final rounds = widget.room.rounds;
    final targetRoundId = widget.room.roundOf(id);
    final targetRoundIdx = targetRoundId == null ? -1 : rounds.indexWhere((r) => r.id == targetRoundId);
    for (var attempt = 0; attempt < 8; attempt++) {
      if (!mounted) return;
      final ctx = _keys[id]?.currentContext;
      if (ctx != null && ctx.mounted) {
        await Scrollable.ensureVisible(
          ctx,
          duration: reduced ? Duration.zero : const Duration(milliseconds: 520),
          curve: Motion.emphasized,
          alignment: 0.25,
        );
        return;
      }
      if (!_scroll.hasClients) return;
      final pos = _scroll.position;
      // 依据目标轮次在列表中的估算比例计算滚动方向（reverse: true -> 0 为最新，max 为最早）。
      double nextOffset;
      if (attempt == 0 && targetRoundIdx >= 0 && rounds.length > 1 && pos.maxScrollExtent > 0) {
        final frac = 1.0 - (targetRoundIdx / (rounds.length - 1));
        nextOffset = (pos.maxScrollExtent * frac).clamp(0.0, pos.maxScrollExtent);
      } else {
        // 先向旧消息滚动，如果已触底则反向回扫。
        final goOlder = targetRoundIdx < 0 || targetRoundIdx < rounds.length / 2;
        nextOffset = goOlder
            ? math.min(pos.maxScrollExtent, _scroll.offset + 1400)
            : math.max(0.0, _scroll.offset - 1400);
      }
      if ((nextOffset - _scroll.offset).abs() < 2) return;
      await _scroll.animateTo(
        nextOffset,
        duration: reduced ? Duration.zero : const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
      );
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  void _jumpToRound(TimelineRound r) {
    final id = r.root?.value.id ?? r.items.firstOrNull?.value.id;
    if (id != null) {
      widget.room.jumpTo(id);
      return;
    }
    if (!_scroll.hasClients) return;
    final rounds = widget.room.rounds;
    final idx = rounds.indexOf(r);
    if (idx < 0 || rounds.length <= 1) return;
    final frac = 1.0 - (idx / (rounds.length - 1));
    _scroll.animateTo(
      (_scroll.position.maxScrollExtent * frac).clamp(0.0, _scroll.position.maxScrollExtent),
      duration: const Duration(milliseconds: 480),
      curve: Motion.emphasized,
    );
  }

  void _jumpToTop() {
    if (!_scroll.hasClients) return;
    _scroll.animateTo(
      _scroll.position.maxScrollExtent,
      duration: const Duration(milliseconds: 560),
      curve: Motion.emphasized,
    );
  }

  void _jumpToBottom() {
    if (!_scroll.hasClients) return;
    _scroll.animateTo(
      0,
      duration: const Duration(milliseconds: 560),
      curve: Motion.emphasized,
    );
  }

  @override
  Widget build(BuildContext context) {
    final compact = widget.compact;
    final hPad = compact ? 10.0 : 24.0;
    final header = _headerHeight;
    final app = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([app.layoutTick, app.settings]),
      builder: (context, _) {
        final layout = app.layoutForRoom(widget.room.roomId);
        final flow = layout == ChatLayout.flow;
        final isOrchestrator = layout == ChatLayout.orchestrator;
        return Stack(
          children: [
            if (isOrchestrator)
              Positioned.fill(
                child: ValueListenableBuilder<double>(
                  valueListenable: _bottomInset,
                  builder: (context, bottom, _) => OrchestratorConsole(
                    room: widget.room,
                    compact: compact,
                    topInset: header,
                    bottomInset: bottom,
                    onPrefillComposer: (text) => _composerIntent.value = ComposerIntent(prefillText: text),
                    onRequestNewRun: () => _composerIntent.value = const ComposerIntent(startNewRun: true),
                    onTapOrchestrator: () => showAgentPage(context, orchestratorId),
                  ),
                ),
              )
            else
              // 消息：铺满整个中栏，顶部在标题栏下方淡出。
              Positioned.fill(
                child: LayoutBuilder(
                  builder: (context, cons) {
                    final fadeTo = (header / math.max(cons.maxHeight, 1)).clamp(0.0, 0.4);
                    return ShaderMask(
                      blendMode: BlendMode.dstIn,
                      shaderCallback: (rect) => LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: const [Colors.transparent, Colors.black],
                        stops: [fadeTo * 0.88, fadeTo * 1.5],
                      ).createShader(rect),
                      child: ValueListenableBuilder<double>(
                        valueListenable: _bottomInset,
                        builder: (context, bottom, _) => ListenableBuilder(
                          listenable: Listenable.merge([
                            widget.room,
                            widget.room.authorFilter,
                            widget.room.showEvents,
                            widget.room.foldTick,
                          ]),
                          builder: (context, _) => _buildList(context, hPad, header + 4, bottom + 14, flow: flow),
                        ),
                      ),
                    );
                  },
                ),
              ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: _ChatHeader(
                room: widget.room,
                compact: compact,
                height: header,
                onBack: widget.onBack,
                onToggleContext: widget.onToggleContext,
                inspectorShown: widget.inspectorShown,
                onToggleSidebar: widget.onToggleSidebar,
                sidebarShown: widget.sidebarShown,
              ),
            ),
            // 全应用唯一的底部 Composer（时间线 / 回合流程 / 指挥台三视图统一复用）。
            Positioned(
              left: compact ? 8 : hPad - 6,
              right: compact ? 8 : hPad - 6,
              bottom: compact ? 8 : 14,
              child: SizeReporter(
                onSize: (s) {
                  if ((s.height - _bottomInset.value).abs() > 0.5) _bottomInset.value = s.height;
                },
                child: Composer(
                  room: widget.room,
                  compact: compact,
                  inOrchestrator: isOrchestrator,
                  intentNotifier: _composerIntent,
                  header: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ListenableBuilder(
                        listenable: widget.room,
                        builder: (context, _) {
                          final qs = widget.room.pendingQuestions;
                          if (qs.isEmpty) return const SizedBox.shrink();
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: QuestionCard(
                              key: ValueKey(qs.first.id),
                              question: qs.first,
                              dense: true,
                              maxBodyHeight: 190,
                            ),
                          );
                        },
                      ),
                      if (!isOrchestrator) RelayBar(room: widget.room, compact: compact),
                    ],
                  ),
                ),
              ),
            ),
            // 窄屏显示独立「回到最新」按钮；宽屏由右侧导航条底部内置「回到最新」承担，避免遮挡内容。
            if (compact && !isOrchestrator)
              ValueListenableBuilder<double>(
                valueListenable: _bottomInset,
                builder: (context, bottom, child) => Positioned(
                  right: hPad,
                  bottom: bottom + 16,
                  child: child!,
                ),
                child: IgnorePointer(
                  ignoring: !_showJump,
                  child: SpringBuilder(
                    value: _showJump ? 1 : 0,
                    spring: AppSprings.bouncy,
                    builder: (context, t, child) => Transform.scale(
                      scale: 0.6 + 0.4 * t.clamp(0.0, 1.2),
                      child: Visibility(visible: t > 0.02, child: child!),
                    ),
                    child: GlassButton(
                      tooltip: '回到最新',
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 9),
                      onTap: _jumpToBottom,
                      child: Icon(Icons.arrow_downward_rounded, size: 18, color: context.colors.text),
                    ),
                  ),
                ),
              ),
            // 聊天页面右侧浮动轮次导航条（悬停 / 固定弹簧展开，支持时间线与回合流程双视图）。
            if (!compact && !isOrchestrator)
              ValueListenableBuilder<double>(
                valueListenable: _bottomInset,
                builder: (context, bottom, _) => Positioned(
                  top: header + 14,
                  bottom: bottom + 22,
                  right: 10,
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: ListenableBuilder(
                      listenable: Listenable.merge([widget.room, widget.room.authorFilter, widget.room.foldTick]),
                      builder: (context, _) {
                        final rounds = [for (final r in widget.room.rounds) if (_roundVisible(widget.room, r)) r];
                        if (rounds.isEmpty || widget.room.loading) return const SizedBox.shrink();
                        return ChatNavRail(
                          room: widget.room,
                          rounds: rounds,
                          scrollController: _scroll,
                          keyFor: (id) => _keys[id],
                          onJumpRound: _jumpToRound,
                          onJumpTop: _jumpToTop,
                          onJumpBottom: _jumpToBottom,
                        );
                      },
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildList(BuildContext context, double hPad, double top, double bottom, {bool flow = false}) {
    final room = widget.room;
    Widget centered(Widget child) => Padding(padding: EdgeInsets.only(top: top, bottom: bottom), child: child);
    if (room.loading) return centered(_Skeleton(compact: widget.compact));
    if (room.error != null) return centered(_ErrorState(error: room.error!, onRetry: room.load));
    if (room.count == 0) return centered(const _EmptyState());
    final rounds = [for (final r in room.rounds) if (_roundVisible(room, r)) r];
    if (rounds.isEmpty) return centered(_FilterEmpty(room: room));
    final maxWidth = widget.compact ? double.infinity : (flow ? 1100.0 : 940.0);
    final rightPad = widget.compact ? hPad : hPad + 30.0;
    final olderSummaries = room.filtering ? const <RoundSummary>[] : room.unloadedOlderRounds;
    final hasHistoryFooter = room.hasMoreHistory || room.loadingOlder || olderSummaries.isNotEmpty;
    final totalItems = rounds.length + (hasHistoryFooter ? 1 : 0);
    return ListView.builder(
      controller: _scroll,
      reverse: true,
      scrollCacheExtent: const ScrollCacheExtent.pixels(2400),
      padding: EdgeInsets.fromLTRB(hPad, top, rightPad, bottom),
      itemCount: totalItems,
      findChildIndexCallback: (key) {
        if (key is ValueKey<String>) {
          final i = rounds.indexWhere((r) => 'round:${r.id}' == key.value);
          return i < 0 ? null : rounds.length - 1 - i;
        }
        return null;
      },
      itemBuilder: (context, i) {
        if (i == rounds.length) {
          return Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxWidth),
              child: _HistoryTopBanner(room: room, olderSummaries: olderSummaries),
            ),
          );
        }
        final r = rounds[rounds.length - 1 - i];
        final Widget block = flow
            ? FlowRound(
                room: room,
                round: r,
                collapsed: room.isRoundCollapsed(r),
                compact: widget.compact,
                keyFor: (id) => _keys.putIfAbsent(id, GlobalKey.new),
              )
            : RoundBlock(
                room: room,
                round: r,
                collapsed: room.isRoundCollapsed(r),
                compact: widget.compact,
                keyFor: (id) => _keys.putIfAbsent(id, GlobalKey.new),
              );
        final fresh = r.root != null && room.fresh.contains(r.root!.value.id);
        return KeyedSubtree(
          key: ValueKey<String>('round:${r.id}'),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxWidth),
              child: FadeSlideIn(
                enabled: !fresh && _shouldIntro(r.id),
                delay: Duration(milliseconds: math.min(i, 5) * 45),
                offset: const Offset(0, 10),
                child: block,
              ),
            ),
          ),
        );
      },
    );
  }

  /// 筛选时只保留含目标成员发言的轮次（选了“你”则保留你发起的轮次）。
  bool _roundVisible(RoomController room, TimelineRound r) {
    if (!room.filtering) return true;
    final f = room.authorFilter.value;
    if (f.contains(userId) && r.root != null) return true;
    return r.items.any((n) => !n.value.isEvent && f.contains(n.value.authorId));
  }
}

class _ChatHeader extends StatelessWidget {
  const _ChatHeader({
    required this.room,
    required this.compact,
    required this.height,
    this.onBack,
    this.onToggleContext,
    this.inspectorShown,
    this.onToggleSidebar,
    this.sidebarShown,
  });

  final RoomController room;
  final bool compact;
  final double height;
  final VoidCallback? onBack;
  final VoidCallback? onToggleContext;
  final ValueListenable<bool>? inspectorShown;
  final VoidCallback? onToggleSidebar;
  final ValueListenable<bool>? sidebarShown;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final r = app.roomById(room.roomId);
    final project = app.project;
    if (r == null) return SizedBox(height: height);

    return SizedBox(
      height: height,
      child: Padding(
        padding: EdgeInsets.fromLTRB(compact ? 4 : (onToggleSidebar != null ? 12 : 24), compact ? 4 : 10, compact ? 8 : 18, 4),
        child: LayoutBuilder(
          builder: (context, cons) {
            // 顶栏按可用宽度逐级收纳，保证圆桌名与副标题可读（标题列至少留 130px）：
            // 先省掉副标题里的分支名（侧栏顶部已有），再把成员头像筛选条收进「视图选项」菜单，
            // 最后才把「时间线 / 流程图 / 指挥台 / 待处理」的文字收成只剩图标。
            const minTitle = 140.0, branchTitle = 280.0, restWithLabel = 500.0, restNoLabel = 332.0;
            final w = cons.maxWidth - (onToggleSidebar != null ? 46 : 0);
            final filterW = 56.0 + (r.memberIds.length + 1) * 29;
            var inlineFilter = !compact;
            var showLabel = true;
            double titleSpace() => w - (inlineFilter ? filterW : 0) - (showLabel ? restWithLabel : restNoLabel);
            if (inlineFilter && titleSpace() < minTitle) inlineFilter = false;
            if (titleSpace() < minTitle) showLabel = false;
            final showBranch = !compact && titleSpace() >= branchTitle;
            return _row(context, app, r, project, inlineFilter: inlineFilter, showLabel: showLabel, showBranch: showBranch);
          },
        ),
      ),
    );
  }

  Widget _row(
    BuildContext context,
    AppController app,
    Room r,
    Project? project, {
    required bool inlineFilter,
    required bool showLabel,
    required bool showBranch,
  }) {
    final c = context.colors;
    final subtitle = [
      if (project != null) project.name,
      if (project != null && showBranch) project.git.branch,
      '${r.memberIds.length} 位成员',
    ].join(' · ');
    Widget sub(Set<String> f) {
      if (f.isEmpty) {
        return Text(
          subtitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 12, color: c.textTertiary, height: 1.35),
        );
      }
      return Row(
        children: [
          Flexible(
            child: Text(
              '只看 ${f.map(app.nameOf).join('、')} · ${room.countBy(f)} 条发言',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: c.accent, height: 1.35),
            ),
          ),
          const SizedBox(width: 8),
          Pressable(
            onTap: room.clearFilter,
            child: Text('清除', style: TextStyle(fontSize: 12, color: c.textSecondary, decoration: TextDecoration.underline)),
          ),
        ],
      );
    }

    return Row(
          children: [
            if (onToggleSidebar != null) ...[
              _SidebarToggle(onTap: onToggleSidebar!, shown: sidebarShown),
              const SizedBox(width: 10),
            ],
            if (onBack != null) ...[
              GlassButton(
                tooltip: '返回',
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                onTap: onBack,
                child: Icon(Icons.chevron_left_rounded, size: 22, color: c.text),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    r.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: compact ? 16 : 19,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.3,
                      color: c.text,
                      height: 1.25,
                    ),
                  ),
                  ValueListenableBuilder<Set<String>>(
                    valueListenable: room.authorFilter,
                    builder: (context, f, _) => sub(f),
                  ),
                ],
              ),
            ),
            if (inlineFilter) ...[
              _MemberFilter(room: room, memberIds: r.memberIds),
              const SizedBox(width: 6),
            ],
            ValueListenableBuilder<HostHealth?>(
              valueListenable: app.hostHealth,
              builder: (context, h, _) {
                if (h == null || !h.isDegraded) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: IconAction(
                    icon: Icons.health_and_safety_outlined,
                    size: 34,
                    iconSize: 18,
                    color: c.warning,
                    badge: h.degraded.length,
                    tooltip: '主机有 ${h.degraded.length} 项功能暂时不正常，点击查看主机状态',
                    onTap: () => showSettingsSheet(context, initialTab: SettingsTab.hostOps),
                  ),
                );
              },
            ),
            // 手机宽度：搜索收进「视图选项」，三个视图合成一个按钮，给圆桌名留出位置。
            if (!compact && (app.capabilities.roomsSearch || app.isDemo)) ...[
              IconAction(
                icon: Icons.search_rounded,
                size: 34,
                iconSize: 18,
                tooltip: '搜索本圆桌（Ctrl+K）',
                onTap: () => showRoomSearchSheet(context, room),
              ),
              const SizedBox(width: 4),
            ],
            if (compact) _LayoutMenu(room: room) else _LayoutToggle(room: room, compact: compact, showLabel: showLabel),
            SizedBox(width: compact ? 2 : 4),
            _ViewMenu(
              room: room,
              memberIds: r.memberIds,
              filterInMenu: !inlineFilter,
              searchInMenu: compact && (app.capabilities.roomsSearch || app.isDemo),
            ),
            SizedBox(width: compact ? 4 : 8),
            if (onToggleContext != null)
              _Toolbar(
                room: room,
                compact: compact,
                showLabel: showLabel,
                onToggleContext: onToggleContext!,
                inspectorShown: inspectorShown,
              ),
          ],
        );
  }
}

/// 右上角的玻璃工具胶囊：会议桌开关 + 待审批。
class _Toolbar extends StatelessWidget {
  const _Toolbar({
    required this.room,
    required this.compact,
    required this.onToggleContext,
    this.showLabel = true,
    this.inspectorShown,
  });
  final RoomController room;
  final bool compact;
  final ValueListenable<bool>? inspectorShown;

  /// 顶栏宽度够时在铃铛旁写上「待处理」。
  final bool showLabel;
  final VoidCallback onToggleContext;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return ListenableBuilder(
      listenable: Listenable.merge([app.pendingApprovals, app.pendingQuestions, ?inspectorShown, room]),
      builder: (context, _) {
        final open = inspectorShown?.value ?? false;
        final waiting = app.pendingApprovals.value.where((a) => a.roomId == room.roomId).length;
        final attention = app.attentionCount;
        return LiquidGlass(
          radius: 19,
          interactive: true,
          elevation: 0.7,
          padding: const EdgeInsets.all(3),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (attention > 0 || waiting > 0)
                _ToolbarButton(
                  icon: Icons.notifications_active_outlined,
                  label: compact || !showLabel ? null : '待处理',
                  tooltip: '待处理：需要你批准、回答或决定的事（${attention > waiting ? attention : waiting} 项 · Ctrl+Shift+A）',
                  color: c.warning,
                  badge: attention > waiting ? attention : waiting,
                  onTap: () => showAttentionSheet(context),
                ),
              _ToolbarButton(
                icon: Icons.view_sidebar_outlined,
                glyph: SidebarGlyph(right: true, shown: open, color: open ? c.accent : c.textSecondary),
                tooltip: compact
                    ? '打开协作面板：任务、纪要、产物、审批'
                    : (open ? '收起协作面板（Ctrl+Alt+B）' : '打开协作面板：任务、纪要、产物、审批（Ctrl+Alt+B）'),
                active: open,
                onTap: onToggleContext,
              ),
            ],
          ),
        );
      },
    );
  }
}

class _ToolbarButton extends StatelessWidget {
  const _ToolbarButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.active = false,
    this.color,
    this.badge = 0,
    this.label,
    this.glyph,
  });

  final IconData icon;

  /// 代替 [icon] 的自绘图标（例如侧栏开关）。
  final Widget? glyph;

  /// 图标旁的文字（宽度允许时显示），让入口一眼看懂。
  final String? label;
  final String tooltip;
  final VoidCallback onTap;
  final bool active;
  final Color? color;
  final int badge;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      tooltip: tooltip,
      pressScale: 0.9,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        height: 32,
        padding: EdgeInsets.symmetric(horizontal: badge > 0 ? 8 : 7),
        decoration: BoxDecoration(
          color: active ? c.selection : (hi ? c.hover : Colors.transparent),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            glyph ?? Icon(icon, size: 18, color: color ?? (active ? c.accent : c.textSecondary)),
            if (label != null) ...[
              const SizedBox(width: 4),
              Text(label!, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: color ?? c.text)),
            ],
            if (badge > 0) ...[
              const SizedBox(width: 4),
              Text('$badge', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: color ?? c.text)),
            ],
          ],
        ),
      ),
    );
  }
}

/// 顶栏最左边的侧栏开关（macOS / iPadOS 工具栏的位置）。
class _SidebarToggle extends StatelessWidget {
  const _SidebarToggle({required this.onTap, this.shown});
  final VoidCallback onTap;
  final ValueListenable<bool>? shown;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Widget button(bool open) => Pressable(
          onTap: onTap,
          tooltip: open ? '隐藏侧栏（Ctrl+B）' : '显示侧栏（Ctrl+B）',
          pressScale: 0.9,
          builder: (context, hi, _) => AnimatedContainer(
            duration: Motion.fast,
            width: 36,
            height: 34,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: hi ? c.hover : Colors.transparent,
              borderRadius: BorderRadius.circular(10),
            ),
            child: SidebarGlyph(shown: open, size: 19, color: hi ? c.text : c.textSecondary),
          ),
        );
    final listenable = shown;
    if (listenable == null) return button(true);
    return ValueListenableBuilder<bool>(valueListenable: listenable, builder: (context, open, _) => button(open));
  }
}

class _Skeleton extends StatefulWidget {
  const _Skeleton({required this.compact});
  final bool compact;

  @override
  State<_Skeleton> createState() => _SkeletonState();
}

class _SkeletonState extends State<_Skeleton> with DecorTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1300))..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Widget bar(double w, double h) => Container(
          width: w,
          height: h,
          margin: const EdgeInsets.only(bottom: 8),
          decoration: BoxDecoration(color: c.hover, borderRadius: BorderRadius.circular(6)),
        );
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) => Opacity(
        opacity: 0.5 + 0.5 * math.sin(_c.value * math.pi * 2).abs(),
        child: ListView(
          reverse: true,
          padding: EdgeInsets.all(widget.compact ? 12 : 28),
          children: [
            for (var i = 0; i < 4; i++)
              Padding(
                padding: const EdgeInsets.only(bottom: 24),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(width: 30, height: 30, decoration: BoxDecoration(color: c.hover, shape: BoxShape.circle)),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [bar(110, 11), bar(double.infinity, 11), bar(200.0 + i * 40, 11)],
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: FadeSlideIn(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const OrbitLogo(size: 72),
            const SizedBox(height: 16),
            Text('在这里开始讨论', style: context.textStyles.titleMedium),
            const SizedBox(height: 6),
            SizedBox(
              width: 320,
              child: Text(
                '全群发言只进时间线；点名、各自作答、互评或接力时，才会为成员安排一轮。',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, height: 1.6, color: c.textSecondary),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ErrorState extends StatelessWidget {
  const _ErrorState({required this.error, required this.onRetry});
  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.cloud_off_rounded, size: 34, color: c.textTertiary),
          const SizedBox(height: 10),
          Text('没能载入这个圆桌', style: context.textStyles.titleMedium),
          const SizedBox(height: 4),
          Text('$error', style: TextStyle(fontSize: 12, color: c.textSecondary)),
          const SizedBox(height: 12),
          TextButton.icon(onPressed: onRetry, icon: const Icon(Icons.refresh_rounded, size: 18), label: const Text('重试')),
        ],
      ),
    );
  }
}

/// 标题栏里的成员筛选：点一下“只看 TA”，Ctrl / Shift 点击多选，右键查看成员详情。
class _MemberFilter extends StatelessWidget {
  const _MemberFilter({required this.room, required this.memberIds});
  final RoomController room;
  final List<String> memberIds;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return ValueListenableBuilder<Set<String>>(
      valueListenable: room.authorFilter,
      builder: (context, f, _) => Container(
        height: 34,
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: c.isDark ? Colors.white.withValues(alpha: 0.05) : Colors.black.withValues(alpha: 0.04),
          borderRadius: BorderRadius.circular(17),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Pressable(
              onTap: room.clearFilter,
              tooltip: '显示所有成员的发言',
              pressScale: 0.94,
              builder: (context, hi, _) => AnimatedContainer(
                duration: Motion.fast,
                height: 28,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: f.isEmpty ? (c.isDark ? Colors.white.withValues(alpha: 0.12) : Colors.white) : (hi ? c.hover : Colors.transparent),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Text(
                  '全部',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: f.isEmpty ? c.text : c.textSecondary),
                ),
              ),
            ),
            for (final id in [...memberIds, userId])
              Padding(
                padding: const EdgeInsets.only(left: 3),
                child: _FilterAvatar(
                  id: id,
                  member: app.member(id),
                  selected: f.contains(id),
                  dimmed: f.isNotEmpty && !f.contains(id),
                  onTap: () {
                    final multi = HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isShiftPressed;
                    room.toggleAuthor(id, exclusive: !multi);
                  },
                  onDetails: id == userId ? null : () => showMemberSheet(context, id),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _FilterAvatar extends StatelessWidget {
  const _FilterAvatar({
    required this.id,
    required this.member,
    required this.selected,
    required this.dimmed,
    required this.onTap,
    this.onDetails,
  });

  final String id;
  final ValueNotifier<Member>? member;
  final bool selected;
  final bool dimmed;
  final VoidCallback onTap;
  final VoidCallback? onDetails;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final who = id == userId ? '我的发言' : app.nameOf(id);
    Widget avatar(Member? m) => AnimatedOpacity(
          duration: Motion.fast,
          opacity: dimmed ? 0.38 : 1,
          child: AnimatedContainer(
            duration: Motion.medium,
            padding: const EdgeInsets.all(1.5),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: selected ? memberStyle(id).ink(c.isDark) : Colors.transparent,
                width: 1.5,
              ),
            ),
            child: MemberAvatar(
              memberId: id,
              size: 23,
              status: m?.status,
              queued: m?.queued ?? 0,
              ring: m?.status.isActive ?? false,
            ),
          ),
        );
    return Pressable(
      onTap: onTap,
      onSecondaryTap: onDetails,
      onLongPress: onDetails,
      pressScale: 0.9,
      tooltip: selected ? '取消只看 $who' : '只看 $who（Ctrl 点击多选${onDetails == null ? '' : '，右键查看详情'}）',
      child: member == null
          ? avatar(null)
          : ValueListenableBuilder<Member>(valueListenable: member!, builder: (context, m, _) => avatar(m)),
    );
  }
}

/// 视图选项：轮次折叠、系统事件，以及顶栏放不下头像筛选条时的成员筛选。
class _ViewMenu extends StatelessWidget {
  const _ViewMenu({required this.room, required this.memberIds, required this.filterInMenu, this.searchInMenu = false});
  final RoomController room;
  final List<String> memberIds;
  final bool filterInMenu;

  /// 手机宽度：顶栏放不下搜索按钮时，搜索放在菜单第一项。
  final bool searchInMenu;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return ListenableBuilder(
      listenable: Listenable.merge([room.showEvents, room.authorFilter]),
      builder: (context, _) => MenuAnchor(
        alignmentOffset: const Offset(-140, 6),
        menuChildren: [
          if (searchInMenu) ...[
            MenuItemButton(
              leadingIcon: const Icon(Icons.search_rounded, size: 16),
              onPressed: () => showRoomSearchSheet(context, room),
              child: const Text('搜索本圆桌…'),
            ),
            const Divider(height: 9),
          ],
          MenuItemButton(
            leadingIcon: const Icon(Icons.unfold_less_rounded, size: 16),
            onPressed: room.collapseEarlier,
            child: const Text('折叠较早的轮次'),
          ),
          MenuItemButton(
            leadingIcon: const Icon(Icons.unfold_more_rounded, size: 16),
            onPressed: room.expandAll,
            child: const Text('展开全部轮次'),
          ),
          const Divider(height: 9),
          MenuItemButton(
            leadingIcon: Icon(room.showEvents.value ? Icons.check_rounded : Icons.remove_rounded, size: 16),
            onPressed: () => room.setShowEvents(!room.showEvents.value),
            child: const Text('显示系统提示（交接、阶段切换等）'),
          ),
          if (app.capabilities.orchestratorV1 || app.isDemo) ...[
            const Divider(height: 9),
            MenuItemButton(
              leadingIcon: const Icon(Icons.auto_awesome_outlined, size: 16),
              onPressed: () => showOrchestratorHabitsSheet(context, roomId: room.roomId),
              child: const Text('指挥者分工习惯…'),
            ),
            MenuItemButton(
              leadingIcon: const Icon(Icons.bookmarks_outlined, size: 16),
              onPressed: () => showOrchestratorTemplatesSheet(context, roomId: room.roomId, saveFromRun: room.selectedRun),
              child: const Text('安排模板…'),
            ),
          ],
          if (app.capabilities.roomsMemory || app.capabilities.roomsWarm || app.isDemo) const Divider(height: 9),
          if (app.capabilities.roomsMemory || app.isDemo)
            MenuItemButton(
              leadingIcon: const Icon(Icons.auto_stories_outlined, size: 16),
              onPressed: () => showRoomMemorySheet(context, room),
              child: const Text('长期记忆…'),
            ),
          if (app.capabilities.roomsWarm || app.isDemo)
            MenuItemButton(
              leadingIcon: const Icon(Icons.whatshot_outlined, size: 16),
              onPressed: () async {
                try {
                  final results = await app.warmRoom(room.roomId);
                  if (!context.mounted) return;
                  final ready = results.where((x) => x.state == 'ready').length;
                  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                    SnackBar(content: Text('已提前启动 $ready/${results.length} 位成员，第一次回复会更快')),
                  );
                } on Object catch (e) {
                  if (context.mounted) {
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('提前启动失败：$e')));
                  }
                }
              },
              child: const Text('提前启动成员（第一次回复更快）'),
            ),
          if (filterInMenu) ...[
            const Divider(height: 9),
            MenuItemButton(
              leadingIcon: Icon(room.filtering ? Icons.remove_rounded : Icons.check_rounded, size: 16),
              onPressed: room.clearFilter,
              child: const Text('全部成员'),
            ),
            for (final id in [...memberIds, userId])
              MenuItemButton(
                leadingIcon: Icon(room.authorFilter.value.contains(id) ? Icons.check_rounded : Icons.person_outline_rounded, size: 16),
                onPressed: () => room.toggleAuthor(id),
                child: Text(id == userId ? '只看我的发言' : '只看 ${app.nameOf(id)}'),
              ),
          ],
        ],
        builder: (context, controller, _) => IconAction(
          icon: room.filtering ? Icons.filter_alt_rounded : Icons.tune_rounded,
          tooltip: '视图选项',
          size: 34,
          iconSize: 18,
          color: room.filtering ? c.accent : null,
          onTap: () => controller.isOpen ? controller.close() : controller.open(),
        ),
      ),
    );
  }
}

/// F3：时间线顶部更早历史翻页条 + 服务端未展开轮次摘要。
class _HistoryTopBanner extends StatelessWidget {
  const _HistoryTopBanner({required this.room, required this.olderSummaries});
  final RoomController room;
  final List<RoundSummary> olderSummaries;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (room.hasMoreHistory || room.loadingOlder)
            Center(
              child: TextButton.icon(
                onPressed: room.loadingOlder ? null : () => unawaited(room.loadOlderHistory()),
                icon: room.loadingOlder
                    ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.8))
                    : const Icon(Icons.history_rounded, size: 16),
                label: Text(room.loadingOlder ? '正在加载更早历史…' : '加载更早历史消息'),
              ),
            ),
          for (final s in olderSummaries)
            Pressable(
              onTap: () => unawaited(room.loadRoundMessages(s.id)),
              pressScale: 0.99,
              builder: (context, hi, _) => Container(
                margin: const EdgeInsets.only(top: 6),
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                decoration: BoxDecoration(
                  color: hi ? c.hover : c.card,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: c.divider),
                ),
                child: Row(
                  children: [
                    Icon(Icons.unfold_more_rounded, size: 16, color: c.accent),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${clockLabel(s.startedAt)} · ${s.mode.label} · ${s.replyCount} 条回复',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.textSecondary),
                          ),
                          if (s.lastExcerpt != null && s.lastExcerpt!.isNotEmpty)
                            Text(
                              '${s.lastAuthorId == null ? '' : '${app.nameOf(s.lastAuthorId!)}：'}${s.lastExcerpt}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                            ),
                        ],
                      ),
                    ),
                    Text('按需载入', style: TextStyle(fontSize: 11.5, color: c.accent)),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 筛选后没有匹配的发言。
class _FilterEmpty extends StatelessWidget {
  const _FilterEmpty({required this.room});
  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final names = room.authorFilter.value.map(app.nameOf).join('、');
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.filter_alt_off_outlined, size: 30, color: c.textTertiary),
          const SizedBox(height: 10),
          Text('$names 在已载入的记录里还没有发言', style: TextStyle(fontSize: 13, color: c.textSecondary)),
          const SizedBox(height: 8),
          TextButton(onPressed: room.clearFilter, child: const Text('显示全部成员')),
        ],
      ),
    );
  }
}

/// 手机宽度的视图切换：一个按钮显示当前视图，点开选时间线 / 流程图 / 指挥台。
class _LayoutMenu extends StatelessWidget {
  const _LayoutMenu({required this.room});
  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final showOrch = app.capabilities.orchestratorV1 || app.isDemo;
    return ListenableBuilder(
      listenable: Listenable.merge([room, app.layoutTick, app.settings]),
      builder: (context, _) {
        final current = app.layoutForRoom(room.roomId);
        final pending = room.pendingOrchestratorItems;
        (IconData, String) info(ChatLayout v) => switch (v) {
              ChatLayout.timeline => (Icons.forum_outlined, '时间线：按时间看所有发言'),
              ChatLayout.flow => (Icons.account_tree_outlined, '流程图：谁交给了谁、谁质疑了谁'),
              ChatLayout.orchestrator => (Icons.hub_outlined, '指挥台：指挥者的分工与进度'),
            };
        final (icon, _) = info(current);
        return MenuAnchor(
          alignmentOffset: const Offset(-150, 6),
          menuChildren: [
            for (final v in [ChatLayout.timeline, ChatLayout.flow, if (showOrch) ChatLayout.orchestrator])
              MenuItemButton(
                leadingIcon: Icon(info(v).$1, size: 16, color: v == current ? c.accent : null),
                trailingIcon: v == ChatLayout.orchestrator && pending > 0
                    ? Text('$pending', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.warning))
                    : (v == current ? Icon(Icons.check_rounded, size: 16, color: c.accent) : null),
                onPressed: v == current ? null : () => app.setRoomLayout(room.roomId, v),
                child: Text(info(v).$2),
              ),
          ],
          builder: (context, controller, _) => IconAction(
            icon: icon,
            tooltip: '切换视图',
            size: 34,
            iconSize: 18,
            color: c.text,
            badge: current == ChatLayout.orchestrator ? 0 : pending,
            onTap: () => controller.isOpen ? controller.close() : controller.open(),
          ),
        );
      },
    );
  }
}

/// 时间线 / 回合流程 / 指挥台 三视图切换（当前圆桌会话内状态，不改持久化默认视图）。
class _LayoutToggle extends StatelessWidget {
  const _LayoutToggle({required this.room, this.compact = false, this.showLabel = true});
  final RoomController room;
  final bool compact;

  /// 顶栏宽度紧张时只保留图标与待办角标，省掉「指挥台」三个字。
  final bool showLabel;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final showOrch = app.capabilities.orchestratorV1 || app.isDemo;
    return ListenableBuilder(
      listenable: Listenable.merge([room, app.layoutTick, app.settings]),
      builder: (context, _) {
        final current = app.layoutForRoom(room.roomId);
        final hasLiveRun = room.activeRuns.isNotEmpty;
        final pendingItems = room.pendingOrchestratorItems;
        Widget seg(IconData icon, String tip, ChatLayout v, {bool pulse = false, int badge = 0}) {
          final selected = current == v;
          return Pressable(
            onTap: selected ? null : () => app.setRoomLayout(room.roomId, v),
            tooltip: tip,
            pressScale: 0.92,
            builder: (context, hi, _) => AnimatedContainer(
              duration: Motion.fast,
              height: 28,
              padding: EdgeInsets.symmetric(horizontal: compact ? 6 : 8),
              decoration: BoxDecoration(
                color: selected ? (c.isDark ? Colors.white.withValues(alpha: 0.14) : Colors.white) : (hi ? c.hover : Colors.transparent),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Icon(icon, size: 16, color: selected ? c.text : (pulse ? c.accent : c.textSecondary)),
                      if (pulse && !selected)
                        Positioned(
                          right: -2,
                          top: -2,
                          child: Container(
                            width: 6,
                            height: 6,
                            decoration: const BoxDecoration(color: Color(0xFF3BE6C4), shape: BoxShape.circle),
                          ),
                        ),
                    ],
                  ),
                  if (!compact && showLabel) ...[
                    const SizedBox(width: 4),
                    Text(
                      switch (v) {
                        ChatLayout.timeline => '时间线',
                        ChatLayout.flow => '流程图',
                        ChatLayout.orchestrator => '指挥台',
                      },
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                        color: selected ? c.text : c.textSecondary,
                      ),
                    ),
                  ],
                  if (badge > 0 && !compact) ...[
                    const SizedBox(width: 4),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 0.5),
                      decoration: BoxDecoration(color: c.warning, borderRadius: BorderRadius.circular(99)),
                      child: Text(
                        '$badge',
                        style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: Colors.black),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
        }

        return Container(
          height: 34,
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: c.isDark ? Colors.white.withValues(alpha: 0.05) : Colors.black.withValues(alpha: 0.04),
            borderRadius: BorderRadius.circular(17),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              seg(Icons.forum_outlined, '时间线：按时间看所有发言', ChatLayout.timeline),
              const SizedBox(width: 2),
              seg(Icons.account_tree_outlined, '流程图：看每条回复由谁引出、交给了谁', ChatLayout.flow),
              if (showOrch) ...[
                const SizedBox(width: 2),
                seg(
                  Icons.hub_outlined,
                  '指挥台：看指挥者的分工、进度，并随时调整',
                  ChatLayout.orchestrator,
                  pulse: hasLiveRun,
                  badge: pendingItems,
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}
