import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../sheets/file_preview_sheet.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import '../widgets/question_card.dart';
import '../widgets/segmented_pill.dart';
import '../widgets/sidebar_glyph.dart';
import 'approval_card.dart';
import 'board_tab.dart';
import 'diff_view.dart';
import 'minutes_tab.dart';
import 'plan_card.dart';

/// 右栏「协作面板」：任务、纪要、产物与差异、权限审批。
class ContextPanel extends StatelessWidget {
  const ContextPanel({
    super.key,
    required this.room,
    this.framed = true,
    this.onClose,
    this.onJump,
    this.overContent = false,
  });

  final RoomController room;
  final bool framed;
  final VoidCallback? onClose;

  /// 浮在聊天内容上（浮出面板）：玻璃要真的模糊下面的内容；并排时后面只有壁纸。
  final bool overContent;

  /// 点纪要原话跳转时回到聊天页并高亮对应消息。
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
              if (onClose != null) _CollapseButton(onTap: onClose!),
            ],
          ),
        ),
        ListenableBuilder(
          listenable: room,
          builder: (context, _) {
            final live = room.activeRuns;
            if (live.isEmpty) return const SizedBox.shrink();
            final top = live.first;
            final c = context.colors;
            return Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => app.openOrchestratorConsole(runId: top.id),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  // 浅色强调底（withValues 是替换透明度而非相乘，直接在 accentSoft 上设 0.65 会变成整块实心蓝，「打开指挥台」蓝字就看不清了）。
                  decoration: BoxDecoration(
                    color: c.accent.withValues(alpha: c.isDark ? 0.14 : 0.08),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: c.accent.withValues(alpha: 0.35)),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.hub_rounded, size: 15, color: c.accent),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          '${top.title} · ${top.state.label}${live.length > 1 ? ' (+${live.length - 1})' : ''}',
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text('打开指挥台 →', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c.accent)),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: ListenableBuilder(
            listenable: Listenable.merge([room, app.contextTab]),
            builder: (context, _) => SegmentedPill<ContextTab>(
              values: ContextTab.values,
              selected: app.contextTab.value,
              label: (t) => t.label,
              badge: (t) => t == ContextTab.approvals
                  ? (room.pending.length + room.pendingQuestions.length + room.pendingPlans.length)
                  : 0,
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
                key: ValueKey((room.roomId, tab)),
                child: switch (tab) {
                  ContextTab.board => BoardTab(room: room, onJump: onJump ?? room.jumpTo),
                  ContextTab.minutes => MinutesTab(room: room, onJump: onJump ?? room.jumpTo),
                  ContextTab.artifacts => _ArtifactsAndDiffTab(room: room),
                  ContextTab.approvals => _ApprovalsTab(room: room),
                },
              ),
            ),
          ),
        ),
      ],
    );
    if (!framed) return content;
    return GlassPanel(radius: 22, wallpaperOnly: !overContent, child: content);
  }
}

/// 面板右上角的“收起”：与顶栏的侧栏开关同一个图标，一眼看出是把这一栏收起来。
class _CollapseButton extends StatelessWidget {
  const _CollapseButton({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      tooltip: '收起协作面板（Ctrl+Alt+B）',
      pressScale: 0.9,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        width: 34,
        height: 32,
        alignment: Alignment.center,
        decoration: BoxDecoration(color: hi ? c.hover : Colors.transparent, borderRadius: BorderRadius.circular(10)),
        child: SidebarGlyph(right: true, shown: true, size: 18, color: hi ? c.text : c.textSecondary),
      ),
    );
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
// 产物与差异（合并视图：顶部产物切换 + 下方内联 Diff）
// ---------------------------------------------------------------------------

class _ArtifactsAndDiffTab extends StatelessWidget {
  const _ArtifactsAndDiffTab({required this.room});
  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return ListenableBuilder(
      listenable: Listenable.merge([room, room.selectedArtifact]),
      builder: (context, _) {
        final list = room.artifacts.reversed.toList();
        if (list.isEmpty) {
          return const _Hint(
            icon: Icons.inventory_2_outlined,
            title: '桌上还没有产物',
            text: '成员提交的补丁、文件版本和测试结果会摆在这里，\n选中即可直接审阅双行号差异。',
          );
        }
        final active = room.artifact(room.selectedArtifact.value) ?? list.first;
        final activeTarget = PreviewTarget.artifact(
          roomId: room.roomId,
          artifactId: active.id,
          title: active.title,
          path: active.path,
        );
        return ListView(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 14),
          children: [
            for (final a in list)
              _CompactArtifactCard(
                artifact: a,
                selected: a.id == active.id,
                onTap: () {
                  room.selectedArtifact.value = a.id;
                  unawaited(room.ensureArtifactDiff(a.id));
                },
                onPreview: () => showFilePreviewSheet(
                  context,
                  PreviewTarget.artifact(roomId: room.roomId, artifactId: a.id, title: a.title, path: a.path),
                ),
              ),
            if (room.artifactsNextOffset != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: TextButton.icon(
                  onPressed: room.loadingMoreArtifacts ? null : () => unawaited(room.loadMoreArtifacts()),
                  icon: room.loadingMoreArtifacts
                      ? const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.8))
                      : const Icon(Icons.expand_more_rounded, size: 16),
                  label: Text(room.loadingMoreArtifacts ? '加载中…' : '加载更多产物'),
                ),
              ),
            const SizedBox(height: 6),
            FadeSlideIn(
              key: ValueKey(active.id),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          active.path ?? active.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: monoStyle(context, size: 12, weight: FontWeight.w500),
                        ),
                      ),
                      if (active.additions > 0 || active.deletions > 0) ...[
                        Text('+${active.additions}', style: monoStyle(context, size: 11.5, color: c.success)),
                        const SizedBox(width: 6),
                        Text('−${active.deletions}', style: monoStyle(context, size: 11.5, color: c.danger)),
                      ],
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '${app.nameOf(active.authorId)} 提交 · v${active.version} · ${clockLabel(active.createdAt)}'
                    '${active.diffBytes > 0 ? ' · ${(active.diffBytes / 1024).toStringAsFixed(1)} KB' : ''}',
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      _ArtifactActionChip(
                        icon: Icons.preview_outlined,
                        label: '预览文件',
                        accent: true,
                        onTap: () => showFilePreviewSheet(context, activeTarget),
                      ),
                      _ArtifactActionChip(
                        icon: Icons.download_rounded,
                        label: '下载',
                        onTap: () => downloadPreviewTarget(context, activeTarget),
                      ),
                      if (app.canRevealLocalFiles && active.path != null && active.path!.isNotEmpty)
                        _ArtifactActionChip(
                          icon: Icons.folder_open_rounded,
                          label: '打开所在位置',
                          onTap: () => revealPreviewTarget(context, activeTarget),
                        ),
                      if (app.capabilities.reviews || app.isDemo)
                        _ArtifactActionChip(
                          icon: Icons.rate_review_outlined,
                          label: '请成员审阅',
                          onTap: () => _showRequestReviewDialog(context, app, room, active),
                        ),
                    ],
                  ),
                  if (active.diff != null) ...[
                    const SizedBox(height: 8),
                    DiffView(diff: active.diff!),
                  ] else if (active.kind == ArtifactKind.patch) ...[
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      onPressed: () => unawaited(room.ensureArtifactDiff(active.id)),
                      icon: const Icon(Icons.difference_outlined, size: 15),
                      label: const Text('按需加载完整差异正文'),
                    ),
                  ],
                  if (app.capabilities.reviews || app.isDemo) ...[
                    const SizedBox(height: 12),
                    _ArtifactReviewSection(key: ValueKey('rev:${active.id}'), room: room, artifact: active),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _ArtifactActionChip extends StatelessWidget {
  const _ArtifactActionChip({required this.icon, required this.label, required this.onTap, this.accent = false});
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = accent ? c.accent : c.textSecondary;
    return Pressable(
      onTap: onTap,
      pressScale: 0.95,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 4.5),
        decoration: BoxDecoration(
          color: accent
              ? c.accent.withValues(alpha: hi ? 0.22 : 0.13)
              : (hi ? c.hover : (c.isDark ? Colors.white.withValues(alpha: 0.05) : Colors.black.withValues(alpha: 0.04))),
          borderRadius: BorderRadius.circular(8),
          border: accent ? Border.all(color: c.accent.withValues(alpha: 0.35)) : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13.5, color: fg),
            const SizedBox(width: 4.5),
            Text(label, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: fg)),
          ],
        ),
      ),
    );
  }
}

class _CompactArtifactCard extends StatelessWidget {
  const _CompactArtifactCard({required this.artifact, required this.selected, required this.onTap, required this.onPreview});
  final Artifact artifact;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onPreview;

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
      padding: const EdgeInsets.only(bottom: 8),
      child: Pressable(
        onTap: onTap,
        pressScale: 0.98,
        builder: (context, hi, _) => AnimatedContainer(
          duration: Motion.medium,
          padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
          decoration: BoxDecoration(
            color: selected ? c.accent.withValues(alpha: c.isDark ? 0.16 : 0.09) : (hi ? c.selection : c.card),
            borderRadius: BorderRadius.circular(12),
            border: selected ? Border.all(color: c.accent.withValues(alpha: 0.45)) : null,
          ),
          child: Row(
            children: [
              Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(color: tint.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(8)),
                child: Icon(icon, size: 15, color: tint),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            a.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: monoStyle(context, size: 12, weight: FontWeight.w500),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text('+${a.additions}', style: monoStyle(context, size: 11, color: c.success)),
                        const SizedBox(width: 4),
                        Text('−${a.deletions}', style: monoStyle(context, size: 11, color: c.danger)),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        MemberAvatar(memberId: a.authorId, size: 15, ring: false),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            a.summary ?? app.nameOf(a.authorId),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11, color: c.textSecondary),
                          ),
                        ),
                        if (a.status != null) ...[
                          const SizedBox(width: 6),
                          Tag(a.status!, color: c.warning, filled: true),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              IconAction(icon: Icons.preview_outlined, size: 26, iconSize: 14, tooltip: '预览产物', onTap: onPreview),
            ],
          ),
        ),
      ),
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
        final pendingQuestions = room.pendingQuestions;
        final pendingPlans = room.pendingPlans;
        final resolvedPlans = room.plans.where((p) => !p.isPending).toList();
        final resolved = room.approvals.where((a) => !a.isPending).toList().reversed.toList();
        if (pending.isEmpty && pendingQuestions.isEmpty && pendingPlans.isEmpty && resolved.isEmpty && resolvedPlans.isEmpty) {
          return const _Hint(
            icon: Icons.verified_user_outlined,
            title: '没有待批准的操作',
            text: '成员执行命令、写文件、提交执行计划或向你提问时，会带上上下文与风险标示出现在这里。',
          );
        }
        return ListView(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
          children: [
            if (pending.isNotEmpty) BatchApprovalBar(approvals: pending),
            for (final a in pending)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: FadeSlideIn(key: ValueKey(a.id), child: ApprovalCard(approval: a)),
              ),
            if (pendingQuestions.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(2, 4, 2, 6),
                child: Text('待回答提问 · ${pendingQuestions.length}', style: context.textStyles.labelSmall),
              ),
              for (final q in pendingQuestions)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: FadeSlideIn(key: ValueKey(q.id), child: QuestionCard(question: q, dense: true)),
                ),
            ],
            if (pendingPlans.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(2, 4, 2, 6),
                child: Text('待批准计划 · ${pendingPlans.length}', style: context.textStyles.labelSmall),
              ),
              for (final p in pendingPlans)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: FadeSlideIn(key: ValueKey(p.id), child: PlanCard(plan: p, dense: true)),
                ),
            ],
            if (pending.isEmpty && pendingQuestions.isEmpty && pendingPlans.isEmpty)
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
            if (resolvedPlans.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(2, 6, 2, 4),
                child: Text('已处理计划 · ${resolvedPlans.length}', style: context.textStyles.labelSmall),
              ),
              for (final p in resolvedPlans)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: PlanCard(plan: p, dense: true),
                ),
            ],
            if (resolved.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(2, 6, 2, 4),
                child: Text('已处理审批 · ${resolved.length}', style: context.textStyles.labelSmall),
              ),
              for (final a in resolved) ResolvedApprovalRow(key: ValueKey(a.id), approval: a),
            ],
            if (room.resolvedApprovalsCursor != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: TextButton.icon(
                  onPressed: room.loadingMoreApprovals ? null : () => unawaited(room.loadMoreApprovals(resolved: true)),
                  icon: room.loadingMoreApprovals
                      ? const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.8))
                      : const Icon(Icons.expand_more_rounded, size: 16),
                  label: Text(room.loadingMoreApprovals ? '加载中…' : '加载更多历史审批'),
                ),
              ),
          ],
        );
      },
    );
  }
}

Future<void> _showRequestReviewDialog(
  BuildContext context,
  AppController app,
  RoomController room,
  Artifact artifact,
) async {
  final candidates = [
    for (final id in app.roomById(room.roomId)?.memberIds ?? const <String>[])
      if (id != artifact.authorId) id,
  ];
  final allMembers = candidates.isNotEmpty ? candidates : (app.roomById(room.roomId)?.memberIds ?? const <String>[]);
  if (allMembers.isEmpty) return;
  var reviewer = allMembers.first;
  final focusCtrl = TextEditingController(text: '边界条件, 错误处理');
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDlg) => AlertDialog(
        title: const Text('发起只读代码审阅'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('审阅目标：${artifact.path ?? artifact.title}', style: monoStyle(ctx, size: 11.5)),
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final id in allMembers)
                  ChoiceChip(
                    label: Text(app.nameOf(id)),
                    selected: reviewer == id,
                    onSelected: (_) => setDlg(() => reviewer = id),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              controller: focusCtrl,
              decoration: const InputDecoration(labelText: '关注点（逗号分隔）', isDense: true),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('发起审阅')),
        ],
      ),
    ),
  );
  final focus = focusCtrl.text.split(RegExp(r'[,，]')).map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
  focusCtrl.dispose();
  if (ok != true || !context.mounted) return;
  try {
    await room.backend.startReview(
      room.roomId,
      reviewerId: reviewer,
      target: {'artifactId': artifact.id},
      focus: focus,
    );
    await room.refreshReviews();
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('已指派 ${app.nameOf(reviewer)} 审阅「${artifact.title}」')),
      );
    }
  } on Object catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('发起审阅失败：$e')));
    }
  }
}

/// F17 / B23：产物行内批注列表、发表批注、勾选并一键「发给作者修改」。
class _ArtifactReviewSection extends StatefulWidget {
  const _ArtifactReviewSection({super.key, required this.room, required this.artifact});
  final RoomController room;
  final Artifact artifact;

  @override
  State<_ArtifactReviewSection> createState() => _ArtifactReviewSectionState();
}

class _ArtifactReviewSectionState extends State<_ArtifactReviewSection> {
  List<ReviewComment> _comments = const [];
  final Set<String> _selectedIds = {};
  bool _loading = false;
  bool _composing = false;
  bool _submitting = false;
  bool _forwarding = false;
  final _lineCtrl = TextEditingController(text: '1');
  final _bodyCtrl = TextEditingController();
  final _suggestionCtrl = TextEditingController();
  String _severity = 'warning';

  @override
  void initState() {
    super.initState();
    unawaited(_loadComments());
  }

  @override
  void dispose() {
    _lineCtrl.dispose();
    _bodyCtrl.dispose();
    _suggestionCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadComments() async {
    if (!mounted) return;
    setState(() => _loading = true);
    try {
      final list = await widget.room.backend.listArtifactComments(widget.room.roomId, widget.artifact.id);
      if (mounted) setState(() => _comments = list);
    } on Object {
      // 老宿主可能不支持批注。
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _postComment() async {
    final text = _bodyCtrl.text.trim();
    if (text.isEmpty || _submitting) return;
    final line = int.tryParse(_lineCtrl.text.trim()) ?? 1;
    final matchingReview = widget.room.reviews.where((r) => r.target == widget.artifact.id).firstOrNull;
    setState(() => _submitting = true);
    try {
      await widget.room.backend.postArtifactComment(
        widget.room.roomId,
        widget.artifact.id,
        ReviewComment(
          reviewId: matchingReview?.id,
          path: widget.artifact.path ?? widget.artifact.title,
          line: line < 1 ? 1 : line,
          side: 'right',
          severity: _severity,
          body: text,
          suggestion: _suggestionCtrl.text.trim().isEmpty ? null : _suggestionCtrl.text.trim(),
        ),
      );
      if (!mounted) return;
      _bodyCtrl.clear();
      _suggestionCtrl.clear();
      setState(() => _composing = false);
      await _loadComments();
    } on Object catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('发布批注失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _forwardSelected(CodeReview review) async {
    if (_selectedIds.isEmpty || _forwarding) return;
    setState(() => _forwarding = true);
    try {
      await widget.room.backend.forwardReviewComments(widget.room.roomId, review.id, _selectedIds.toList());
      if (mounted) {
        final count = _selectedIds.length;
        setState(() => _selectedIds.clear());
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('已将 $count 条批注转发给作者修改')));
      }
    } on Object catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('转发失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _forwarding = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final reviews = widget.room.reviews.where((r) => r.target == widget.artifact.id).toList();
    final primaryReview = reviews.firstOrNull;

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.paneBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.comment_outlined, size: 15, color: c.accent),
              const SizedBox(width: 6),
              Text('审阅与行内批注 · ${_comments.length}', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text)),
              const Spacer(),
              if (_loading)
                const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.6))
              else
                TextButton(
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => setState(() => _composing = !_composing),
                  child: Text(_composing ? '收起' : '+ 写批注', style: const TextStyle(fontSize: 11.5)),
                ),
            ],
          ),
          for (final rev in reviews)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: c.isDark ? Colors.white.withValues(alpha: 0.03) : Colors.black.withValues(alpha: 0.025),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        MemberAvatar(memberId: rev.reviewerId, size: 16, ring: false),
                        const SizedBox(width: 5),
                        Text('${app.nameOf(rev.reviewerId)} 审阅', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: c.text)),
                        const Spacer(),
                        Tag(rev.state == 'done' ? '已完成' : rev.state, color: rev.state == 'done' ? c.success : c.warning),
                      ],
                    ),
                    if (rev.result != null && rev.result!.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(rev.result!, style: TextStyle(fontSize: 11.5, color: c.textSecondary, height: 1.4)),
                    ],
                  ],
                ),
              ),
            ),
          if (_composing) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                SizedBox(
                  width: 72,
                  child: TextField(
                    controller: _lineCtrl,
                    keyboardType: TextInputType.number,
                    style: monoStyle(context, size: 11.5, color: c.text),
                    decoration: const InputDecoration(isDense: true, labelText: '行号', border: OutlineInputBorder()),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: SegmentedPill<String>(
                    values: const ['comment', 'warning', 'blocker'],
                    selected: _severity,
                    height: 30,
                    label: (s) => switch (s) {
                      'blocker' => '阻塞',
                      'warning' => '建议',
                      _ => '批注',
                    },
                    onChanged: (s) => setState(() => _severity = s),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _bodyCtrl,
              minLines: 2,
              maxLines: 3,
              style: TextStyle(fontSize: 12, color: c.text),
              decoration: const InputDecoration(isDense: true, hintText: '输入行内审阅意见…', border: OutlineInputBorder()),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _suggestionCtrl,
              style: monoStyle(context, size: 11.5, color: c.text),
              decoration: const InputDecoration(isDense: true, hintText: '可选：建议替换代码片段', border: OutlineInputBorder()),
            ),
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton(
                onPressed: _submitting ? null : _postComment,
                child: Text(_submitting ? '提交中…' : '发布批注'),
              ),
            ),
          ],
          if (_comments.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (final cm in _comments)
              Container(
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.fromLTRB(6, 6, 8, 6),
                decoration: BoxDecoration(
                  color: c.isDark ? Colors.white.withValues(alpha: 0.03) : Colors.black.withValues(alpha: 0.025),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (cm.id.isNotEmpty && primaryReview != null)
                      Checkbox(
                        visualDensity: VisualDensity.compact,
                        value: _selectedIds.contains(cm.id),
                        onChanged: (v) => setState(() => v == true ? _selectedIds.add(cm.id) : _selectedIds.remove(cm.id)),
                      ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Tag('L${cm.line}', mono: true, color: c.accent),
                              const SizedBox(width: 5),
                              Tag(cm.severity, color: cm.severity == 'blocker' ? c.danger : c.warning),
                              const SizedBox(width: 6),
                              if (cm.authorId != null)
                                Text(app.nameOf(cm.authorId!), style: TextStyle(fontSize: 11, color: c.textTertiary)),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(cm.body, style: TextStyle(fontSize: 12, height: 1.45, color: c.text)),
                          if (cm.suggestion != null && cm.suggestion!.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(6),
                              decoration: BoxDecoration(color: c.codeBg, borderRadius: BorderRadius.circular(6)),
                              child: Text(cm.suggestion!, style: monoStyle(context, size: 11)),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
          ],
          if (primaryReview != null && _selectedIds.isNotEmpty)
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                onPressed: _forwarding ? null : () => _forwardSelected(primaryReview),
                icon: const Icon(Icons.send_rounded, size: 14),
                label: Text(_forwarding ? '转发中…' : '发给作者修改（${_selectedIds.length}）'),
              ),
            ),
        ],
      ),
    );
  }
}
