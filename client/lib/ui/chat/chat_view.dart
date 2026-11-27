import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../sheets/member_sheet.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import '../widgets/orbit_logo.dart';
import 'composer.dart';
import 'message_tile.dart';
import 'relay_bar.dart';

/// 中栏：群头部、可引用的时间线、接力状态条、输入区。
class ChatView extends StatefulWidget {
  const ChatView({super.key, required this.room, required this.compact, this.onBack, this.onToggleContext});

  final RoomController room;
  final bool compact;
  final VoidCallback? onBack;
  final VoidCallback? onToggleContext;

  @override
  State<ChatView> createState() => _ChatViewState();
}

class _ChatViewState extends State<ChatView> {
  final _scroll = ScrollController();
  final Map<String, GlobalKey> _keys = {};
  bool _showJump = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    widget.room.highlight.addListener(_onHighlight);
  }

  @override
  void dispose() {
    widget.room.highlight.removeListener(_onHighlight);
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    final show = _scroll.hasClients && _scroll.offset > 420;
    if (show != _showJump) setState(() => _showJump = show);
  }

  /// 引用跳转：目标已构建就直接滚过去；否则先往旧消息方向滚一段再找。
  Future<void> _onHighlight() async {
    final id = widget.room.highlight.value;
    if (id == null) return;
    final reduced = VisualPrefs.reduced(context);
    for (var attempt = 0; attempt < 6; attempt++) {
      if (!mounted) return;
      final ctx = _keys[id]?.currentContext;
      if (ctx != null && ctx.mounted) {
        await Scrollable.ensureVisible(
          ctx,
          duration: reduced ? Duration.zero : const Duration(milliseconds: 520),
          curve: Motion.emphasized,
          alignment: 0.35,
        );
        return;
      }
      if (!_scroll.hasClients) return;
      final target = math.min(_scroll.position.maxScrollExtent, _scroll.offset + 1600);
      await _scroll.animateTo(target, duration: const Duration(milliseconds: 260), curve: Curves.easeOut);
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  @override
  Widget build(BuildContext context) {
    final compact = widget.compact;
    final hPad = compact ? 12.0 : 20.0;
    return Column(
      children: [
        _ChatHeader(room: widget.room, compact: compact, onBack: widget.onBack, onToggleContext: widget.onToggleContext),
        Expanded(
          child: Stack(
            children: [
              Positioned.fill(
                child: ShaderMask(
                  blendMode: BlendMode.dstIn,
                  shaderCallback: (rect) => const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, Colors.black, Colors.black, Colors.transparent],
                    stops: [0, 0.035, 0.985, 1],
                  ).createShader(rect),
                  child: ListenableBuilder(
                    listenable: widget.room,
                    builder: (context, _) => _buildList(context, hPad),
                  ),
                ),
              ),
              Positioned(
                right: hPad + 4,
                bottom: 12,
                child: IgnorePointer(
                  ignoring: !_showJump,
                  child: AnimatedScale(
                    scale: _showJump ? 1 : 0.4,
                    duration: Motion.medium,
                    curve: Motion.spring,
                    child: AnimatedOpacity(
                      opacity: _showJump ? 1 : 0,
                      duration: Motion.fast,
                      child: _JumpButton(
                        onTap: () => _scroll.animateTo(0, duration: const Duration(milliseconds: 520), curve: Motion.emphasized),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 0),
          child: RelayBar(room: widget.room, compact: compact),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(compact ? 8 : hPad, 0, compact ? 8 : hPad, compact ? 8 : 16),
          child: Composer(room: widget.room, compact: compact),
        ),
      ],
    );
  }

  Widget _buildList(BuildContext context, double hPad) {
    final room = widget.room;
    if (room.loading) return _Skeleton(compact: widget.compact);
    if (room.error != null) {
      return _ErrorState(error: room.error!, onRetry: room.load);
    }
    if (room.count == 0) return const _EmptyState();
    return ListView.builder(
      controller: _scroll,
      reverse: true,
      scrollCacheExtent: const ScrollCacheExtent.pixels(2400),
      padding: EdgeInsets.fromLTRB(hPad, 12, hPad, 12),
      itemCount: room.count,
      findChildIndexCallback: (key) {
        if (key is ValueKey<String>) {
          final i = room.newestIndexOf(key.value);
          return i < 0 ? null : i;
        }
        return null;
      },
      itemBuilder: (context, i) {
        final n = room.newest(i);
        final id = n.value.id;
        final globalKey = _keys.putIfAbsent(id, GlobalKey.new);
        final tile = MessageTile(notifier: n, room: room, compact: widget.compact);
        return KeyedSubtree(
          key: ValueKey<String>(id),
          child: KeyedSubtree(
            key: globalKey,
            child: room.fresh.contains(id)
                ? RiseIn(child: tile)
                : FadeSlideIn(delay: Duration(milliseconds: math.min(i, 8) * 45), child: tile),
          ),
        );
      },
    );
  }
}

class _ChatHeader extends StatelessWidget {
  const _ChatHeader({required this.room, required this.compact, this.onBack, this.onToggleContext});
  final RoomController room;
  final bool compact;
  final VoidCallback? onBack;
  final VoidCallback? onToggleContext;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final r = app.roomById(room.roomId);
    final project = app.project;
    if (r == null) return const SizedBox(height: 56);
    return Padding(
      padding: EdgeInsets.fromLTRB(compact ? 6 : 20, compact ? 6 : 14, compact ? 8 : 16, 6),
      child: Row(
        children: [
          if (onBack != null) ...[
            IconAction(icon: Icons.arrow_back_rounded, tooltip: '返回', onTap: onBack, size: 38, iconSize: 20),
            const SizedBox(width: 4),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(r.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.textStyles.titleLarge),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Icon(Icons.folder_outlined, size: 13, color: c.textTertiary),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        compact ? (project?.name ?? '') : (project?.path ?? ''),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: monoStyle(context, size: 11, color: c.textTertiary),
                      ),
                    ),
                    Text('  ·  ${r.memberIds.length} 位成员', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          for (final id in r.memberIds)
            if (app.member(id) case final n?)
              Padding(
                padding: const EdgeInsets.only(left: 4),
                child: ValueListenableBuilder<Member>(
                  valueListenable: n,
                  builder: (context, m, _) => Pressable(
                    onTap: () => showMemberSheet(context, id),
                    tooltip: '${m.name} · ${m.status.label}${m.activity == null ? '' : '\n${m.activity}'}',
                    pressScale: 0.9,
                    child: MemberAvatar(memberId: id, size: compact ? 30 : 34, status: m.status, queued: m.queued),
                  ),
                ),
              ),
          const SizedBox(width: 8),
          if (onToggleContext != null)
            ValueListenableBuilder<List<ApprovalRequest>>(
              valueListenable: app.pendingApprovals,
              builder: (context, pending, _) => ValueListenableBuilder<bool>(
                valueListenable: app.contextOpen,
                builder: (context, open, _) => IconAction(
                  icon: compact ? Icons.dashboard_customize_outlined : Icons.view_sidebar_outlined,
                  tooltip: '协作面板：任务、产物、差异、审批',
                  active: open && !compact,
                  badge: pending.where((a) => a.roomId == room.roomId).length,
                  onTap: onToggleContext,
                  size: 36,
                  iconSize: 19,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _JumpButton extends StatelessWidget {
  const _JumpButton({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      tooltip: '回到最新',
      pressScale: 0.9,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          color: hi ? c.cardHigh : c.card,
          shape: BoxShape.circle,
          border: Border.all(color: c.paneBorder),
          boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.25), blurRadius: 14, offset: const Offset(0, 4))],
        ),
        child: Icon(Icons.arrow_downward_rounded, size: 18, color: c.text),
      ),
    );
  }
}

class _Skeleton extends StatefulWidget {
  const _Skeleton({required this.compact});
  final bool compact;

  @override
  State<_Skeleton> createState() => _SkeletonState();
}

class _SkeletonState extends State<_Skeleton> with SingleTickerProviderStateMixin {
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
          decoration: BoxDecoration(color: c.hover, borderRadius: BorderRadius.circular(8)),
        );
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) => Opacity(
        opacity: 0.5 + 0.5 * math.sin(_c.value * math.pi * 2).abs(),
        child: ListView(
          reverse: true,
          padding: EdgeInsets.all(widget.compact ? 12 : 24),
          children: [
            for (var i = 0; i < 4; i++)
              Padding(
                padding: const EdgeInsets.only(bottom: 22),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(width: 34, height: 34, decoration: BoxDecoration(color: c.hover, shape: BoxShape.circle)),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [bar(120, 12), bar(double.infinity, 12), bar(220.0 + i * 40, 12)],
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
            const OrbitLogo(size: 88),
            const SizedBox(height: 16),
            Text('在这里开始讨论', style: context.textStyles.titleMedium),
            const SizedBox(height: 6),
            SizedBox(
              width: 320,
              child: Text(
                '全群发言只进时间线；点名、各自作答或接力时，才会为成员安排一轮。',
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
          Icon(Icons.cloud_off_rounded, size: 36, color: c.textTertiary),
          const SizedBox(height: 10),
          Text('没能载入这个群', style: context.textStyles.titleMedium),
          const SizedBox(height: 4),
          Text('$error', style: TextStyle(fontSize: 12, color: c.textSecondary)),
          const SizedBox(height: 12),
          TextButton.icon(onPressed: onRetry, icon: const Icon(Icons.refresh_rounded, size: 18), label: const Text('重试')),
        ],
      ),
    );
  }
}
