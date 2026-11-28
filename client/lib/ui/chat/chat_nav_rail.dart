import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/glass.dart';
import '../widgets/member_avatar.dart';
import 'round_block.dart' show excerpt;

/// 聊天页面右侧浮动导航条（对话视图 & 流程视图通用）：
///
/// * 静止态：极简半透明纵向胶囊轨（30px），当前可见轮次平滑拉长并带强调光晕，待审批/进行中/书记记录一目了然；
/// * 悬停 / 固定展开态：弹簧动画（AppSprings.smooth）向右展开毛玻璃轮次目录，展示轮次序号、发言摘要、参会头像与状态，
///   点击任意轮次平滑滚动定位，并支持一键回到顶部 / 跳至最新。
class ChatNavRail extends StatefulWidget {
  const ChatNavRail({
    super.key,
    required this.room,
    required this.rounds,
    required this.scrollController,
    required this.keyFor,
    required this.onJumpRound,
    required this.onJumpTop,
    required this.onJumpBottom,
  });

  final RoomController room;
  final List<TimelineRound> rounds;
  final ScrollController scrollController;
  final GlobalKey? Function(String id) keyFor;
  final ValueChanged<TimelineRound> onJumpRound;
  final VoidCallback onJumpTop;
  final VoidCallback onJumpBottom;

  @override
  State<ChatNavRail> createState() => _ChatNavRailState();
}

class _ChatNavRailState extends State<ChatNavRail> {
  bool _hovered = false;
  bool _pinned = false;
  int _activeIndex = 0;
  Timer? _hoverTimer;

  bool get _expanded => _hovered || _pinned;

  @override
  void initState() {
    super.initState();
    _activeIndex = math.max(0, widget.rounds.length - 1);
    widget.scrollController.addListener(_updateActive);
    WidgetsBinding.instance.addPostFrameCallback((_) => _updateActive());
  }

  @override
  void didUpdateWidget(ChatNavRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.scrollController, widget.scrollController)) {
      oldWidget.scrollController.removeListener(_updateActive);
      widget.scrollController.addListener(_updateActive);
    }
    if (widget.rounds.length != oldWidget.rounds.length) {
      _activeIndex = _activeIndex.clamp(0, math.max(0, widget.rounds.length - 1));
      WidgetsBinding.instance.addPostFrameCallback((_) => _updateActive());
    }
  }

  @override
  void dispose() {
    _hoverTimer?.cancel();
    widget.scrollController.removeListener(_updateActive);
    super.dispose();
  }

  void _setHover(bool value) {
    _hoverTimer?.cancel();
    _hoverTimer = Timer(Duration(milliseconds: value ? 70 : 240), () {
      if (mounted && _hovered != value) setState(() => _hovered = value);
    });
  }

  void _updateActive() {
    if (!mounted || widget.rounds.isEmpty) return;
    final rounds = widget.rounds;
    final midY = MediaQuery.sizeOf(context).height * 0.42;
    int? bestIdx;
    var bestDist = double.infinity;
    for (var i = 0; i < rounds.length; i++) {
      final id = rounds[i].root?.value.id ?? rounds[i].items.firstOrNull?.value.id;
      if (id == null) continue;
      final ctx = widget.keyFor(id)?.currentContext;
      if (ctx == null || !ctx.mounted) continue;
      final box = ctx.findRenderObject();
      if (box is! RenderBox || !box.hasSize) continue;
      final top = box.localToGlobal(Offset.zero).dy;
      final dist = (top - midY).abs();
      if (dist < bestDist) {
        bestDist = dist;
        bestIdx = i;
      }
    }
    if (bestIdx == null && widget.scrollController.hasClients) {
      final pos = widget.scrollController.position;
      if (pos.maxScrollExtent <= 0) {
        bestIdx = rounds.length - 1;
      } else {
        // ListView 是 reverse: true，offset 0 为最新一轮，maxScrollExtent 为最早一轮。
        final frac = (pos.pixels / pos.maxScrollExtent).clamp(0.0, 1.0);
        bestIdx = ((1.0 - frac) * (rounds.length - 1)).round().clamp(0, rounds.length - 1);
      }
    }
    if (bestIdx != null && bestIdx != _activeIndex) {
      setState(() => _activeIndex = bestIdx!);
    }
  }

  String _roundTitle(TimelineRound r, int index) {
    final body = r.root?.value.body ?? r.items.firstOrNull?.value.body ?? '';
    final clean = excerpt(body, max: 32);
    return clean.isEmpty ? '第 ${index + 1} 轮讨论' : clean;
  }

  bool _roundHasPendingApproval(TimelineRound r) {
    final pendingMembers = {for (final a in widget.room.pending) a.memberId};
    if (pendingMembers.isEmpty) return false;
    return r.items.any((n) {
      final m = n.value;
      if (!pendingMembers.contains(m.authorId)) return false;
      final p = m.processRef == null ? null : widget.room.process(m.processRef!.turnKey);
      return m.isStreaming || (p?.live ?? false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final rounds = widget.rounds;
    if (rounds.isEmpty) return const SizedBox.shrink();
    final c = context.colors;
    const collapsedW = 32.0;
    const expandedW = 248.0;

    return MouseRegion(
      onEnter: (_) => _setHover(true),
      onExit: (_) => _setHover(false),
      child: SpringBuilder(
        value: _expanded ? 1.0 : 0.0,
        spring: AppSprings.smooth,
        builder: (context, t, _) {
          final clamped = t.clamp(0.0, 1.0);
          final width = collapsedW + (expandedW - collapsedW) * clamped;
          final showExpanded = clamped > 0.25;
          final maxH = math.min(460.0, MediaQuery.sizeOf(context).height * 0.56);
          return ConstrainedBox(
            constraints: BoxConstraints(minWidth: collapsedW, maxWidth: expandedW, maxHeight: maxH),
            child: LiquidGlass(
              radius: 16,
              elevation: 0.9,
              interactive: true,
              padding: EdgeInsets.zero,
              child: ClipRect(
                child: showExpanded
                    ? Align(
                        alignment: Alignment.topRight,
                        widthFactor: (width / expandedW).clamp(0.0, 1.0),
                        heightFactor: 1.0,
                        child: SizedBox(
                          width: expandedW,
                          child: Opacity(
                            opacity: ((clamped - 0.25) / 0.75).clamp(0.0, 1.0),
                            child: _buildExpanded(context, c, rounds),
                          ),
                        ),
                      )
                    : SizedBox(width: width, child: _buildCollapsed(context, c, rounds)),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildCollapsed(BuildContext context, AppColors c, List<TimelineRound> rounds) {
    final shown = rounds.length <= 16 ? rounds : rounds.sublist(rounds.length - 16);
    final baseIndex = rounds.length - shown.length;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _RailMiniBtn(icon: Icons.keyboard_arrow_up_rounded, tooltip: '跳到最早轮次', onTap: widget.onJumpTop),
          const SizedBox(height: 4),
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < shown.length; i++) ...[
                    _CollapsedDot(
                      index: baseIndex + i,
                      active: baseIndex + i == _activeIndex,
                      live: shown[i].active,
                      pendingApproval: _roundHasPendingApproval(shown[i]),
                      hasScribe: widget.room.scribeMinutesForRound(shown[i]).isNotEmpty,
                      tooltip: 'R${baseIndex + i + 1} · ${_roundTitle(shown[i], baseIndex + i)}',
                      onTap: () {
                        setState(() => _activeIndex = baseIndex + i);
                        widget.onJumpRound(shown[i]);
                      },
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 4),
          _RailMiniBtn(icon: Icons.keyboard_arrow_down_rounded, tooltip: '回到最新', onTap: widget.onJumpBottom),
        ],
      ),
    );
  }

  Widget _buildExpanded(BuildContext context, AppColors c, List<TimelineRound> rounds) {
    final scribeInk = memberStyle(scribeId).ink(c.isDark);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 6, 6),
          child: Row(
            children: [
              Icon(Icons.segment_rounded, size: 14, color: c.accent),
              const SizedBox(width: 6),
              Text('轮次导航', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text)),
              const SizedBox(width: 6),
              Text('${rounds.length}', style: monoStyle(context, size: 11, color: c.textTertiary)),
              const Spacer(),
              IconAction(
                icon: Icons.vertical_align_top_rounded,
                size: 24,
                iconSize: 13.5,
                tooltip: '最早轮次',
                onTap: widget.onJumpTop,
              ),
              IconAction(
                icon: Icons.vertical_align_bottom_rounded,
                size: 24,
                iconSize: 13.5,
                tooltip: '最新消息',
                onTap: widget.onJumpBottom,
              ),
              IconAction(
                icon: _pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                size: 24,
                iconSize: 13.5,
                color: _pinned ? c.accent : null,
                tooltip: _pinned ? '取消固定导航条' : '固定展开导航条',
                onTap: () => setState(() => _pinned = !_pinned),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: c.divider),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(6, 6, 6, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < rounds.length; i++) _buildRoundRow(context, c, scribeInk, rounds[i], i),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildRoundRow(BuildContext context, AppColors c, Color scribeInk, TimelineRound r, int i) {
    final active = i == _activeIndex;
    final pending = _roundHasPendingApproval(r);
    final scribeCount = widget.room.scribeMinutesForRound(r).length;
    final authors = r.authors.take(4).toList();
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Pressable(
        onTap: () {
          setState(() => _activeIndex = i);
          widget.onJumpRound(r);
        },
        pressScale: 0.98,
        builder: (context, hi, _) => AnimatedContainer(
          duration: Motion.fast,
          padding: const EdgeInsets.fromLTRB(7, 6, 8, 6),
          decoration: BoxDecoration(
            color: active ? c.accent.withValues(alpha: c.isDark ? 0.17 : 0.11) : (hi ? c.hover : Colors.transparent),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: active ? c.accent.withValues(alpha: 0.42) : Colors.transparent,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AnimatedContainer(
                duration: Motion.medium,
                curve: Motion.emphasized,
                width: 3,
                height: active ? 28 : 14,
                margin: const EdgeInsets.only(top: 2, right: 7),
                decoration: BoxDecoration(
                  color: pending ? c.warning : (active ? c.accent : c.textTertiary.withValues(alpha: 0.35)),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Text(
                          'R${(i + 1).toString().padLeft(2, '0')}',
                          style: monoStyle(
                            context,
                            size: 10.5,
                            weight: FontWeight.w600,
                            color: active ? c.accent : c.textTertiary,
                          ),
                        ),
                        const SizedBox(width: 5),
                        Text(clockLabel(r.start), style: monoStyle(context, size: 10, color: c.textTertiary)),
                        const Spacer(),
                        if (pending)
                          Tag('待审', color: c.warning)
                        else if (r.active)
                          PulseDot(color: c.accent, size: 6)
                        else if (scribeCount > 0)
                          Tag('书记 $scribeCount', color: scribeInk),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _roundTitle(r, i),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                        color: active ? c.text : c.textSecondary,
                        height: 1.3,
                      ),
                    ),
                    if (authors.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          for (var j = 0; j < authors.length; j++)
                            Padding(
                              padding: EdgeInsets.only(right: j == authors.length - 1 ? 0 : 3),
                              child: MemberAvatar(memberId: authors[j], size: 15, ring: false),
                            ),
                          const SizedBox(width: 5),
                          Text(
                            '${r.replies.length} 回复',
                            style: TextStyle(fontSize: 10, color: c.textTertiary),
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
      ),
    );
  }
}

class _RailMiniBtn extends StatelessWidget {
  const _RailMiniBtn({required this.icon, required this.tooltip, required this.onTap});
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      tooltip: tooltip,
      pressScale: 0.88,
      builder: (context, hi, _) => Container(
        width: 22,
        height: 22,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: hi ? c.hover : Colors.transparent,
          borderRadius: BorderRadius.circular(7),
        ),
        child: Icon(icon, size: 15, color: hi ? c.text : c.textTertiary),
      ),
    );
  }
}

class _CollapsedDot extends StatelessWidget {
  const _CollapsedDot({
    required this.index,
    required this.active,
    required this.live,
    required this.pendingApproval,
    required this.hasScribe,
    required this.tooltip,
    required this.onTap,
  });

  final int index;
  final bool active;
  final bool live;
  final bool pendingApproval;
  final bool hasScribe;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final scribeColor = memberStyle(scribeId).ink(c.isDark);
    final Color fill = pendingApproval
        ? c.warning
        : (active
            ? c.accent
            : (live
                ? c.accent.withValues(alpha: 0.65)
                : (hasScribe ? scribeColor.withValues(alpha: 0.62) : c.textTertiary.withValues(alpha: 0.42))));
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 220),
      child: Pressable(
        onTap: onTap,
        pressScale: 0.85,
        builder: (context, hi, _) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 3.5),
          child: Center(
            child: AnimatedContainer(
              duration: Motion.medium,
              curve: Motion.emphasized,
              width: active || hi ? 7 : 5.5,
              height: active ? 22 : (hi ? 12 : 6),
              decoration: BoxDecoration(
                color: fill,
                borderRadius: BorderRadius.circular(4),
                boxShadow: active || pendingApproval
                    ? [BoxShadow(color: fill.withValues(alpha: 0.5), blurRadius: 8)]
                    : null,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
