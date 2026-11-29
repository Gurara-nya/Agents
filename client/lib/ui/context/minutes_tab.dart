import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../sheets/memory_sheet.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import '../widgets/segmented_pill.dart';

enum _TrackFilter { dual, participant, scribe }

/// 会议桌 · 双轨时间对齐纪要：
/// 参会 AI 交接简报轨（MCP minutes_append）与独立轻量书记员客观纪要轨按同一时间锚点对齐展示。
class MinutesTab extends StatefulWidget {
  const MinutesTab({super.key, required this.room, required this.onJump});
  final RoomController room;
  final ValueChanged<String> onJump;

  @override
  State<MinutesTab> createState() => _MinutesTabState();
}

class _MinutesTabState extends State<MinutesTab> {
  _TrackFilter _filter = _TrackFilter.dual;
  bool _composing = false;
  bool _syncScribe = true;
  bool _saving = false;
  MinuteKind _kind = MinuteKind.decision;
  final _title = TextEditingController();
  final _bullets = TextEditingController();

  @override
  void dispose() {
    _title.dispose();
    _bullets.dispose();
    super.dispose();
  }

  Future<void> _saveUserMinute() async {
    final t = _title.text.trim();
    final lines = _bullets.text.split('\n').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
    if (t.isEmpty || _saving) return;
    setState(() => _saving = true);
    try {
      await widget.room.appendUserMinute(
        title: t,
        bullets: lines.isEmpty ? [t] : lines,
        kind: _kind,
        triggerScribe: _syncScribe,
      );
      if (!mounted) return;
      _title.clear();
      _bullets.clear();
      setState(() => _composing = false);
    } on Object catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('保存纪要失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _copyMarkdown(BuildContext context, AppController app) async {
    final md = app.remote == null ? widget.room.exportMinutesMarkdown(app.room?.name ?? widget.room.roomId, app.nameOf) : await app.remote!.exportMinutes(widget.room.roomId);
    await Clipboard.setData(ClipboardData(text: md));
    if (!context.mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('已复制双轨时间对齐纪要（MINUTES.md）到剪贴板')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return ListenableBuilder(
      listenable: Listenable.merge([widget.room, app.scribe]),
      builder: (context, _) {
        final milestones = widget.room.alignedMilestones;
        final scribe = app.scribe.value;
        final dualCount = milestones.where((m) => m.isDualAligned).length;
        final visible = [
          for (final ms in milestones)
            if (_filter == _TrackFilter.dual ||
                (_filter == _TrackFilter.participant && (ms.participantEntries.isNotEmpty || ms.userEntries.isNotEmpty)) ||
                (_filter == _TrackFilter.scribe && ms.scribeEntries.isNotEmpty))
              ms,
        ];

        return ListView(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 16),
          children: [
            // 1. 双轨纪要状态卡 & 书记员心跳
            Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (scribe.error != null) ListTile(
                    title: Text('纪要待补 · ${scribe.pending} 项'),
                    subtitle: Text(scribe.error!, maxLines: 2, overflow: TextOverflow.ellipsis),
                    trailing: TextButton(
                      onPressed: () {
                        final r = app.remote;
                        if (r == null) return;
                        final messenger = ScaffoldMessenger.maybeOf(context);
                        r.request('POST', 'rooms/${widget.room.roomId}/scribe/retry').then((_) {}, onError: (Object e) {
                          if (mounted) {
                            messenger?.showSnackBar(SnackBar(content: Text('重试失败：$e')));
                          }
                        });
                      },
                      child: const Text('重试'),
                    ),
                  ),
                  Row(
                    children: [
                      PulseDot(
                        color: scribe.status == ScribeStatus.summarizing ? c.warning : memberStyle(scribeId).solid,
                        size: 7,
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Text(scribe.name, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.text)),
                                const SizedBox(width: 6),
                                Tag(scribe.status.label, color: memberStyle(scribeId).ink(c.isDark), filled: true),
                              ],
                            ),
                            const SizedBox(height: 1),
                            Text(
                              '${scribe.model} · 已对齐 $dualCount/${milestones.length} 节点',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 10.5, color: c.textTertiary),
                            ),
                          ],
                        ),
                      ),
                      if (app.capabilities.roomsMemory || app.isDemo)
                        IconAction(
                          icon: Icons.auto_stories_outlined,
                          size: 28,
                          iconSize: 15,
                          badge: widget.room.pendingMemoryProposals.length,
                          tooltip: '圆桌长期记忆（MEMORY.md）与修订提案',
                          onTap: () => showRoomMemorySheet(context, widget.room),
                        ),
                      IconAction(
                        icon: Icons.copy_all_rounded,
                        size: 28,
                        iconSize: 15,
                        tooltip: '复制双轨 MINUTES.md',
                        onTap: () => _copyMarkdown(context, app),
                      ),
                      const SizedBox(width: 2),
                      Pressable(
                        onTap: () => setState(() => _composing = !_composing),
                        pressScale: 0.94,
                        builder: (context, hi, _) => Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                          decoration: BoxDecoration(
                            color: _composing ? c.accentSoft : (hi ? c.hover : Colors.transparent),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: _composing ? c.accent.withValues(alpha: 0.5) : c.paneBorder),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(_composing ? Icons.close_rounded : Icons.edit_note_rounded, size: 14, color: c.accent),
                              const SizedBox(width: 3),
                              Text(_composing ? '收起' : '记一笔', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: c.accent)),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 9),
                  SegmentedPill<_TrackFilter>(
                    values: _TrackFilter.values,
                    selected: _filter,
                    height: 30,
                    label: (f) => switch (f) {
                      _TrackFilter.dual => '双轨对齐',
                      _TrackFilter.participant => '参会交接',
                      _TrackFilter.scribe => '轻量书记员',
                    },
                    onChanged: (f) => setState(() => _filter = f),
                  ),
                  AnimatedSize(
                    duration: Motion.medium,
                    curve: Motion.emphasized,
                    child: !_composing
                        ? const SizedBox(width: double.infinity)
                        : _ManualNoteBox(
                            titleController: _title,
                            bulletsController: _bullets,
                            kind: _kind,
                            syncScribe: _syncScribe,
                            saving: _saving,
                            onKind: (k) => setState(() => _kind = k),
                            onSyncScribe: (v) => setState(() => _syncScribe = v),
                            onSubmit: _saveUserMinute,
                          ),
                  ),
                ],
              ),
            ),

            // 2. 双轨时间对齐时间轴
            if (visible.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 32, horizontal: 16),
                child: Column(
                  children: [
                    Icon(Icons.history_edu_rounded, size: 32, color: c.textTertiary),
                    const SizedBox(height: 10),
                    Text('尚无纪要节点', style: context.textStyles.titleSmall),
                    const SizedBox(height: 6),
                    Text(
                      '参会 AI 交接时会自动写入交接简报，轻量书记员会在同一时间锚点并行追加客观纪要。',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12, height: 1.55, color: c.textSecondary),
                    ),
                  ],
                ),
              )
            else
              for (var i = visible.length - 1; i >= 0; i--)
                _AlignedMilestoneCard(
                  index: i + 1,
                  milestone: visible[i],
                  filter: _filter,
                  last: i == 0,
                  onJump: widget.onJump,
                ),
            if (widget.room.minutesCursor != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: TextButton.icon(
                  onPressed: widget.room.loadingMoreMinutes ? null : () => unawaited(widget.room.loadMoreMinutes()),
                  icon: widget.room.loadingMoreMinutes
                      ? const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.8))
                      : const Icon(Icons.history_rounded, size: 16),
                  label: Text(widget.room.loadingMoreMinutes ? '加载中…' : '加载更早纪要'),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _AlignedMilestoneCard extends StatelessWidget {
  const _AlignedMilestoneCard({
    required this.index,
    required this.milestone,
    required this.filter,
    required this.last,
    required this.onJump,
  });

  final int index;
  final AlignedMilestone milestone;
  final _TrackFilter filter;
  final bool last;
  final ValueChanged<String> onJump;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final kindColor = switch (milestone.kind) {
      MinuteKind.decision => c.accent,
      MinuteKind.handoff => const Color(0xFF3BE6C4),
      MinuteKind.progress => c.info,
      MinuteKind.risk => c.danger,
      MinuteKind.artifact => c.success,
    };
    final showParticipant = filter != _TrackFilter.scribe;
    final showScribe = filter != _TrackFilter.participant;

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 左侧对齐时间锚点竖线
          SizedBox(
            width: 20,
            child: Column(
              children: [
                const SizedBox(height: 10),
                Container(
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(
                    color: kindColor,
                    shape: BoxShape.circle,
                    boxShadow: [BoxShadow(color: kindColor.withValues(alpha: 0.45), blurRadius: 8)],
                  ),
                ),
                if (!last) Expanded(child: Container(width: 1.5, color: c.divider)),
              ],
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Container(
              margin: const EdgeInsets.only(bottom: 12),
              padding: const EdgeInsets.fromLTRB(11, 9, 11, 10),
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 共享时间锚点头
                  Row(
                    children: [
                      Text('#$index', style: monoStyle(context, size: 11, weight: FontWeight.w500, color: c.textSecondary)),
                      const SizedBox(width: 6),
                      Text(clockLabel(milestone.alignedAt), style: monoStyle(context, size: 11, color: c.textTertiary)),
                      const SizedBox(width: 6),
                      Tag(milestone.kind.label, color: kindColor, filled: true),
                      const Spacer(),
                      if (milestone.isDualAligned)
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.sync_rounded, size: 12, color: c.success),
                            const SizedBox(width: 3),
                            Text('双轨对齐', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w500, color: c.success)),
                          ],
                        )
                      else if (milestone.participantEntries.isNotEmpty && milestone.scribeEntries.isEmpty)
                        Text('书记员对齐中…', style: TextStyle(fontSize: 10.5, color: c.warning)),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (showParticipant) ...[
                    for (final e in milestone.userEntries) _TrackEntryTile(entry: e, onJump: onJump),
                    for (final e in milestone.participantEntries) _TrackEntryTile(entry: e, onJump: onJump),
                  ],
                  if (showScribe)
                    for (final e in milestone.scribeEntries) _TrackEntryTile(entry: e, anchor: milestone.alignedAt, onJump: onJump),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TrackEntryTile extends StatelessWidget {
  const _TrackEntryTile({required this.entry, this.anchor, required this.onJump});
  final MinuteEntry entry;
  final DateTime? anchor;
  final ValueChanged<String> onJump;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final isScribe = entry.track == MinuteTrack.scribe;
    final isUser = entry.track == MinuteTrack.user;
    final style = memberStyle(entry.authorId);
    final barColor = isScribe ? memberStyle(scribeId).ink(c.isDark) : (isUser ? c.accent : style.ink(c.isDark));
    final trackBadge = switch (entry.track) {
      MinuteTrack.participant => '${app.nameOf(entry.authorId)} · 交接简报 (MCP)',
      MinuteTrack.scribe => '轻量书记员 · 客观纪要',
      MinuteTrack.user => '你 · 人工拍板',
    };
    final deltaSec = anchor == null ? 0 : entry.createdAt.difference(anchor!).inSeconds;

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(9, 7, 9, 8),
      decoration: BoxDecoration(
        color: isScribe
            ? memberStyle(scribeId).solid.withValues(alpha: c.isDark ? 0.07 : 0.08)
            : (c.isDark ? Colors.white.withValues(alpha: 0.03) : Colors.black.withValues(alpha: 0.025)),
        borderRadius: BorderRadius.circular(10),
        border: Border(left: BorderSide(color: barColor, width: 2.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              MemberAvatar(memberId: entry.authorId, size: 17, ring: false),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  trackBadge,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: barColor),
                ),
              ),
              if (isScribe && deltaSec >= 0)
                Text('+${deltaSec}s', style: monoStyle(context, size: 10, color: c.textTertiary)),
              if (entry.refMessageIds.isNotEmpty) ...[
                const SizedBox(width: 6),
                Pressable(
                  onTap: () => onJump(entry.refMessageIds.first),
                  tooltip: '跳回聊天原话',
                  builder: (context, hi, _) => Text(
                    '原话',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w500,
                      color: hi ? c.accent : c.textTertiary,
                      decoration: TextDecoration.underline,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 4),
          Text(entry.title, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.text)),
          const SizedBox(height: 3),
          for (final b in entry.bullets)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('• ', style: TextStyle(fontSize: 11.5, color: barColor)),
                  Expanded(child: Text(b, style: TextStyle(fontSize: 11.5, height: 1.45, color: c.textSecondary))),
                ],
              ),
            ),
          if (entry.gitRef != null) ...[
            const SizedBox(height: 4),
            Tag('git ${entry.gitRef}', mono: true),
          ],
        ],
      ),
    );
  }
}

class _ManualNoteBox extends StatelessWidget {
  const _ManualNoteBox({
    required this.titleController,
    required this.bulletsController,
    required this.kind,
    required this.syncScribe,
    required this.saving,
    required this.onKind,
    required this.onSyncScribe,
    required this.onSubmit,
  });

  final TextEditingController titleController;
  final TextEditingController bulletsController;
  final MinuteKind kind;
  final bool syncScribe;
  final bool saving;
  final ValueChanged<MinuteKind> onKind;
  final ValueChanged<bool> onSyncScribe;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      margin: const EdgeInsets.only(top: 10),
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
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.text),
            decoration: InputDecoration(
              isDense: true,
              border: InputBorder.none,
              hintText: '拍板 / 节点标题（例如：采用 xxhash3 校验）',
              hintStyle: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
          ),
          Divider(height: 10, color: c.divider),
          TextField(
            controller: bulletsController,
            minLines: 2,
            maxLines: 4,
            style: TextStyle(fontSize: 12, color: c.textSecondary),
            decoration: InputDecoration(
              isDense: true,
              border: InputBorder.none,
              hintText: '每行一条要点（可选）',
              hintStyle: TextStyle(fontSize: 11.5, color: c.textTertiary),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final k in const [MinuteKind.decision, MinuteKind.progress, MinuteKind.risk])
                Pressable(
                  onTap: () => onKind(k),
                  builder: (context, _, _) => Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                    decoration: BoxDecoration(
                      color: kind == k ? c.accentSoft : Colors.transparent,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: kind == k ? c.accent : c.paneBorder),
                    ),
                    child: Text(k.label, style: TextStyle(fontSize: 11, color: kind == k ? c.text : c.textTertiary)),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Pressable(
                  onTap: () => onSyncScribe(!syncScribe),
                  builder: (context, _, _) => Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        syncScribe ? Icons.check_box_rounded : Icons.check_box_outline_blank_rounded,
                        size: 15,
                        color: syncScribe ? c.accent : c.textTertiary,
                      ),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          '同步触发书记员对齐',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: c.textSecondary),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Pressable(
                onTap: saving ? null : onSubmit,
                pressScale: 0.95,
                builder: (context, _, _) => Container(
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5.5),
                  decoration: BoxDecoration(color: c.accent, borderRadius: BorderRadius.circular(9)),
                  child: Text(saving ? '记录中…' : '写入纪要', style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: Colors.white)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
