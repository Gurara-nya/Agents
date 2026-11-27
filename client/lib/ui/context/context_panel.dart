import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import '../widgets/segmented_pill.dart';
import 'approval_card.dart';
import 'diff_view.dart';
import 'relay_graph.dart';

/// 右栏：当前任务、产物、改动差异、待批准操作。
class ContextPanel extends StatelessWidget {
  const ContextPanel({super.key, required this.room, this.framed = true, this.onClose, this.onJump});

  final RoomController room;
  final bool framed;
  final VoidCallback? onClose;

  /// 点交接记录时跳到对应消息（窄屏需要先回到聊天页）。
  final ValueChanged<String>? onJump;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(16, framed ? 14 : 4, 10, 10),
          child: Row(
            children: [
              Text('协作面板', style: context.textStyles.titleMedium),
              const SizedBox(width: 8),
              ListenableBuilder(
                listenable: room,
                builder: (context, _) {
                  final t = room.task;
                  if (t == null) return const SizedBox.shrink();
                  return _StatusPill(status: t.status);
                },
              ),
              const Spacer(),
              if (onClose != null) IconAction(icon: Icons.close_rounded, tooltip: '收起', onTap: onClose),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: ListenableBuilder(
            listenable: Listenable.merge([room, app.contextTab]),
            builder: (context, _) => SegmentedPill<ContextTab>(
              values: ContextTab.values,
              selected: app.contextTab.value,
              label: (t) => t.label,
              badge: (t) => t == ContextTab.approvals ? room.pending.length : 0,
              onChanged: (t) => app.contextTab.value = t,
            ),
          ),
        ),
        const SizedBox(height: 4),
        Expanded(
          child: ValueListenableBuilder<ContextTab>(
            valueListenable: app.contextTab,
            builder: (context, tab, _) => AnimatedSwitcher(
              duration: Motion.medium,
              switchInCurve: Motion.emphasizedDecel,
              switchOutCurve: Curves.easeIn,
              transitionBuilder: (child, a) => FadeTransition(
                opacity: a,
                child: SlideTransition(
                  position: Tween(begin: const Offset(0.04, 0), end: Offset.zero).animate(a),
                  child: child,
                ),
              ),
              child: KeyedSubtree(
                key: ValueKey(tab),
                child: switch (tab) {
                  ContextTab.task => _TaskTab(room: room, onJump: onJump ?? room.jumpTo),
                  ContextTab.artifacts => _ArtifactsTab(room: room),
                  ContextTab.diff => _DiffTab(room: room),
                  ContextTab.approvals => _ApprovalsTab(room: room),
                },
              ),
            ),
          ),
        ),
      ],
    );
    if (!framed) return content;
    return GlassPanel(radius: 22, child: content);
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.status});
  final RelayStatus status;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final color = switch (status) {
      RelayStatus.running => const Color(0xFF3BE6C4),
      RelayStatus.paused => c.warning,
      RelayStatus.awaitingUser => c.accent,
      RelayStatus.finished => c.success,
      RelayStatus.stopped => c.danger,
      RelayStatus.idle => c.textTertiary,
    };
    return AnimatedSwitcher(
      duration: Motion.medium,
      transitionBuilder: (child, a) => ScaleTransition(scale: a, child: FadeTransition(opacity: a, child: child)),
      child: Tag(status.label, key: ValueKey(status), color: color, filled: true),
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({required this.title, required this.child, this.trailing, this.delay = 0});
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
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
        decoration: BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: c.paneBorder),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(title.toUpperCase(), style: context.textStyles.labelSmall),
                const Spacer(),
                ?trailing,
              ],
            ),
            const SizedBox(height: 10),
            child,
          ],
        ),
      ),
    );
  }
}

class _Hint extends StatelessWidget {
  const _Hint({required this.icon, required this.title, required this.text});
  final IconData icon;
  final String title;
  final String text;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: FadeSlideIn(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(color: c.accentSoft, borderRadius: BorderRadius.circular(16)),
                child: Icon(icon, color: c.accent),
              ),
              const SizedBox(height: 12),
              Text(title, style: context.textStyles.titleSmall),
              const SizedBox(height: 6),
              Text(text, textAlign: TextAlign.center, style: TextStyle(fontSize: 12, height: 1.6, color: c.textSecondary)),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 任务
// ---------------------------------------------------------------------------

class _TaskTab extends StatelessWidget {
  const _TaskTab({required this.room, required this.onJump});
  final RoomController room;
  final ValueChanged<String> onJump;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return ListenableBuilder(
      listenable: room,
      builder: (context, _) {
        final task = room.task;
        if (task == null) {
          return const _Hint(
            icon: Icons.route_rounded,
            title: '还没有接力任务',
            text: '在输入区选择“接力”，指定起点、交接上限和完成条件。\n成员之间的交接会画在这里。',
          );
        }
        final done = task.criteria.where((x) => x.done).length;
        return ListView(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
          children: [
            _Card(
              title: '任务目标',
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(task.goal, style: context.textStyles.titleMedium?.copyWith(height: 1.4)),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Text('负责人', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
                            const SizedBox(width: 6),
                            MemberAvatar(memberId: task.ownerId, size: 20, ring: false),
                            const SizedBox(width: 4),
                            Text(app.nameOf(task.ownerId), style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text)),
                            const SizedBox(width: 12),
                            Text('参与', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
                            const SizedBox(width: 6),
                            for (final id in task.participantIds)
                              Padding(
                                padding: const EdgeInsets.only(right: 2),
                                child: MemberAvatar(memberId: id, size: 20, ring: false),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  _ProgressRing(value: task.handoffs, max: task.handoffLimit),
                ],
              ),
            ),
            _Card(
              title: '接力图',
              delay: 60,
              trailing: Text('交接 ${task.handoffs} 次', style: TextStyle(fontSize: 11, color: c.textTertiary)),
              child: SizedBox(height: 220, child: RelayGraph(task: task)),
            ),
            _Card(
              title: '完成条件',
              delay: 120,
              trailing: Text('$done/${task.criteria.length}', style: monoStyle(context, size: 11, color: c.textTertiary)),
              child: Column(
                children: [
                  for (final cr in task.criteria)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(
                        children: [
                          AnimatedSwitcher(
                            duration: Motion.slow,
                            transitionBuilder: (child, a) =>
                                ScaleTransition(scale: CurvedAnimation(parent: a, curve: Motion.spring), child: child),
                            child: Icon(
                              cr.done ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                              key: ValueKey(cr.done),
                              size: 18,
                              color: cr.done ? c.success : c.textTertiary,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: AnimatedDefaultTextStyle(
                              duration: Motion.medium,
                              style: TextStyle(
                                fontFamily: AppFonts.family,
                                fontFamilyFallback: AppFonts.fallback,
                                fontSize: 13,
                                color: cr.done ? c.textSecondary : c.text,
                              ),
                              child: Text(cr.text),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            _Card(
              title: '交接记录',
              delay: 180,
              child: Column(
                children: [
                  for (var i = 0; i < task.chain.length; i++)
                    _HandoffRow(
                      handoff: task.chain[i],
                      index: i,
                      last: i == task.chain.length - 1,
                      onTap: task.chain[i].messageId == null ? null : () => onJump(task.chain[i].messageId!),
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

class _ProgressRing extends StatelessWidget {
  const _ProgressRing({required this.value, required this.max});
  final int value;
  final int max;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return TweenAnimationBuilder<double>(
      tween: Tween(end: max == 0 ? 0 : value / max),
      duration: const Duration(milliseconds: 900),
      curve: Motion.emphasized,
      builder: (context, v, _) => SizedBox(
        width: 58,
        height: 58,
        child: CustomPaint(
          painter: _RingPainter(v.clamp(0.0, 1.0), c.divider),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('$value', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: c.text, height: 1.1)),
                Text('/ $max', style: monoStyle(context, size: 9.5, color: c.textTertiary)),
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
        ..strokeWidth = 5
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
        ..strokeWidth = 5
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

class _HandoffRow extends StatelessWidget {
  const _HandoffRow({required this.handoff, required this.index, required this.last, this.onTap});
  final Handoff handoff;
  final int index;
  final bool last;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final color = memberStyle(handoff.to).solid;
    return Pressable(
      onTap: onTap,
      tooltip: onTap == null ? null : '跳到这条消息',
      pressScale: 0.98,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        decoration: BoxDecoration(color: hi ? c.hover : Colors.transparent, borderRadius: BorderRadius.circular(10)),
        child: IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: 22,
                child: Column(
                  children: [
                    const SizedBox(height: 10),
                    Container(
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(
                        color: last ? color : c.cardHigh,
                        shape: BoxShape.circle,
                        border: Border.all(color: color, width: 2),
                        boxShadow: last ? [BoxShadow(color: color.withValues(alpha: 0.6), blurRadius: 8)] : null,
                      ),
                    ),
                    if (!last) Expanded(child: Container(width: 1.5, color: c.divider)),
                  ],
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(4, 6, 8, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          MemberAvatar(memberId: handoff.from, size: 18, ring: false),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: Icon(Icons.arrow_forward_rounded, size: 12, color: c.textTertiary),
                          ),
                          MemberAvatar(memberId: handoff.to, size: 18, ring: false),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '${app.nameOf(handoff.from)} → ${app.nameOf(handoff.to)}',
                              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text),
                            ),
                          ),
                          Text(clockLabel(handoff.at), style: TextStyle(fontSize: 11, color: c.textTertiary)),
                        ],
                      ),
                      if (handoff.note != null) ...[
                        const SizedBox(height: 3),
                        Text(handoff.note!, style: TextStyle(fontSize: 12, color: c.textSecondary)),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 产物
// ---------------------------------------------------------------------------

class _ArtifactsTab extends StatelessWidget {
  const _ArtifactsTab({required this.room});
  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([room, room.selectedArtifact]),
      builder: (context, _) {
        final list = room.artifacts.reversed.toList();
        if (list.isEmpty) {
          return const _Hint(
            icon: Icons.inventory_2_outlined,
            title: '还没有产物',
            text: '成员提交的补丁、文件版本和测试结果会出现在这里，\n每一项都能定位到对应版本。',
          );
        }
        return ListView.builder(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
          itemCount: list.length,
          itemBuilder: (context, i) => FadeSlideIn(
            delay: Duration(milliseconds: 50 * i),
            child: _ArtifactCard(
              artifact: list[i],
              selected: list[i].id == room.selectedArtifact.value,
              onTap: () => app.openArtifact(list[i].id),
            ),
          ),
        );
      },
    );
  }
}

class _ArtifactCard extends StatelessWidget {
  const _ArtifactCard({required this.artifact, required this.selected, required this.onTap});
  final Artifact artifact;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final a = artifact;
    final (IconData icon, Color tint) = switch (a.kind) {
      ArtifactKind.patch => (Icons.difference_outlined, c.accent),
      ArtifactKind.tests => (Icons.science_outlined, c.success),
      ArtifactKind.file => (Icons.description_outlined, c.info),
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Pressable(
        onTap: onTap,
        pressScale: 0.98,
        builder: (context, hi, _) => AnimatedContainer(
          duration: Motion.medium,
          curve: Motion.emphasized,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: selected ? c.accent.withValues(alpha: 0.6) : (hi ? c.textTertiary.withValues(alpha: 0.4) : c.paneBorder)),
            boxShadow: selected ? [BoxShadow(color: c.accent.withValues(alpha: 0.15), blurRadius: 16)] : null,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(color: tint.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(10)),
                child: Icon(icon, size: 18, color: tint),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(a.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: monoStyle(context, size: 12.5, weight: FontWeight.w600)),
                    if (a.summary != null) ...[
                      const SizedBox(height: 2),
                      Text(a.summary!, style: TextStyle(fontSize: 12, color: c.textSecondary)),
                    ],
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        MemberAvatar(memberId: a.authorId, size: 18, ring: false),
                        const SizedBox(width: 5),
                        Text(app.nameOf(a.authorId), style: TextStyle(fontSize: 11.5, color: c.textSecondary)),
                        const SizedBox(width: 8),
                        Tag('v${a.version}', mono: true),
                        const Spacer(),
                        Text('+${a.additions}', style: monoStyle(context, size: 11.5, color: c.success)),
                        const SizedBox(width: 6),
                        Text('−${a.deletions}', style: monoStyle(context, size: 11.5, color: c.danger)),
                      ],
                    ),
                    if (a.status != null) ...[
                      const SizedBox(height: 8),
                      Tag(a.status!, color: c.warning, filled: true, icon: Icons.rate_review_outlined),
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

// ---------------------------------------------------------------------------
// 差异
// ---------------------------------------------------------------------------

class _DiffTab extends StatelessWidget {
  const _DiffTab({required this.room});
  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return ListenableBuilder(
      listenable: Listenable.merge([room, room.selectedArtifact]),
      builder: (context, _) {
        final a = room.artifact(room.selectedArtifact.value) ?? room.artifacts.lastOrNull;
        if (a == null || a.diff == null) {
          return const _Hint(icon: Icons.difference_outlined, title: '没有可查看的差异', text: '选中一个补丁或文件产物后，在这里审阅改动。');
        }
        return ListView(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
          children: [
            SizedBox(
              height: 34,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  for (final x in room.artifacts)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: Pressable(
                        onTap: () => room.selectedArtifact.value = x.id,
                        builder: (context, hi, _) => AnimatedContainer(
                          duration: Motion.medium,
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            color: x.id == a.id ? c.accentSoft : (hi ? c.hover : Colors.transparent),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: x.id == a.id ? c.accent.withValues(alpha: 0.5) : c.paneBorder),
                          ),
                          child: Text(
                            x.title.split('/').last,
                            style: monoStyle(context, size: 11.5, color: x.id == a.id ? c.text : c.textSecondary),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            FadeSlideIn(
              key: ValueKey(a.id),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(child: Text(a.path ?? a.title, style: monoStyle(context, size: 12.5, weight: FontWeight.w600))),
                      Text('+${a.additions}', style: monoStyle(context, size: 12, color: c.success)),
                      const SizedBox(width: 6),
                      Text('−${a.deletions}', style: monoStyle(context, size: 12, color: c.danger)),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${app.nameOf(a.authorId)} 提交 · v${a.version} · ${clockLabel(a.createdAt)}',
                    style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                  ),
                  const SizedBox(height: 10),
                  DiffView(diff: a.diff!),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// 审批
// ---------------------------------------------------------------------------

class _ApprovalsTab extends StatelessWidget {
  const _ApprovalsTab({required this.room});
  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return ListenableBuilder(
      listenable: room,
      builder: (context, _) {
        final pending = room.pending;
        final resolved = room.approvals.where((a) => !a.isPending).toList().reversed.toList();
        if (pending.isEmpty && resolved.isEmpty) {
          return const _Hint(
            icon: Icons.verified_user_outlined,
            title: '没有待批准的操作',
            text: '成员执行命令或写文件时，原生权限请求会带上成员、操作和路径出现在这里。',
          );
        }
        return ListView(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
          children: [
            for (final a in pending)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: FadeSlideIn(key: ValueKey(a.id), child: ApprovalCard(approval: a)),
              ),
            if (pending.isEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Row(
                  children: [
                    Icon(Icons.check_circle_outline_rounded, size: 16, color: c.success),
                    const SizedBox(width: 6),
                    Text('全部处理完了', style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
                  ],
                ),
              ),
            if (resolved.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(2, 6, 2, 4),
                child: Text('已处理 · ${resolved.length}', style: context.textStyles.labelSmall),
              ),
              for (final a in resolved) ResolvedApprovalRow(key: ValueKey(a.id), approval: a),
            ],
          ],
        );
      },
    );
  }
}
