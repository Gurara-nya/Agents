import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../sheets/member_admin.dart';
import '../sheets/member_sheet.dart';
import '../sheets/sheet.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';

/// 成员单页「概况」标签：状态、当前回合操作、模型/权限一行摘要、会话与工作目录、系统席位摘要。
class OverviewTab extends StatelessWidget {
  const OverviewTab({
    super.key,
    required this.memberId,
    required this.member,
    required this.inRoom,
    required this.room,
    required this.workspace,
    required this.settings,
    required this.verifying,
    required this.removing,
    required this.pastOpen,
    required this.past,
    required this.onJumpModel,
    required this.onJumpPermission,
    required this.onVerifyWorkspace,
    required this.onChangeWorkspace,
    required this.onTogglePast,
    required this.onRestorePast,
    required this.onSteer,
    required this.onCancelTurn,
    required this.onRemoveFromRoom,
  });

  final String memberId;
  final Member? member;
  final bool inRoom;
  final Room? room;
  final MemberWorkspace? workspace;
  final AgentSettings? settings;
  final bool verifying;
  final bool removing;
  final bool pastOpen;
  final List<PastSession>? past;
  final VoidCallback onJumpModel;
  final VoidCallback onJumpPermission;
  final VoidCallback onVerifyWorkspace;
  final VoidCallback onChangeWorkspace;
  final VoidCallback onTogglePast;
  final Future<void> Function(PastSession session)? onRestorePast;
  final VoidCallback onSteer;
  final VoidCallback onCancelTurn;
  final VoidCallback onRemoveFromRoom;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;

    if (memberId == orchestratorId) {
      return _buildOrchestratorOverview(context, app);
    }
    if (memberId == scribeId) {
      return _buildScribeOverview(context, app);
    }

    final m = member;
    if (m == null) return const SizedBox.shrink();
    if (m.vendor == Vendor.manual) return _buildManualOverview(context, app, m);
    final ws = workspace;
    final s = settings;
    final session = ws != null ? ws.nativeSessionId : room?.sessions[m.id];
    final orchRestriction = s?.orchestratorTaskRestriction;

    final modelSummary = s != null
        ? '${s.model}${s.followsProfileDefault ? '（跟随默认）' : '（本桌指定）'}'
        : m.model;
    final presetLabel = s != null ? permissionPresetLabel(s.effectivePermissionPreset) : '读取中…';
    final permFirstLine = s != null && s.permissionSummaryLines.isNotEmpty ? ' · ${s.permissionSummaryLines.first}' : '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 指挥运行只读限制横幅（显眼且清晰）
        if (orchRestriction != null) ...[
          Container(
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.all(11),
            decoration: BoxDecoration(
              color: c.warning.withValues(alpha: c.isDark ? 0.14 : 0.1),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: c.warning.withValues(alpha: 0.45)),
            ),
            child: Row(
              children: [
                Icon(Icons.hub_outlined, size: 17, color: c.warning),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    orchRestriction.text,
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.text),
                  ),
                ),
              ],
            ),
          ),
        ],

        // 实时状态与活动回合操作
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: c.cardHigh,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.paneBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.bolt_rounded, size: 16, color: c.accent),
                  const SizedBox(width: 7),
                  Text('当前状态', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                  const Spacer(),
                  Tag(
                    m.status.label,
                    color: switch (m.status) {
                      MemberStatus.error => c.danger,
                      MemberStatus.awaitingApproval => c.warning,
                      MemberStatus.offline => c.textTertiary,
                      MemberStatus.idle => c.success,
                      _ => c.accent,
                    },
                    filled: true,
                  ),
                ],
              ),
              if (m.activity != null && m.activity!.trim().isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(m.activity!, style: TextStyle(fontSize: 12, color: c.textSecondary)),
              ],
              if (m.queued > 0) ...[
                const SizedBox(height: 4),
                Text('排队中：${m.queued} 条来信等待处理', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
              ],
              if (m.unavailableReason != null) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(9),
                  decoration: BoxDecoration(
                    color: c.danger.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Text('模型不可用：${m.unavailableReason}', style: TextStyle(fontSize: 12, color: c.danger)),
                ),
              ],
              if (m.status.isActive) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    if (room != null && (app.capabilities.turnsSteer || app.isDemo)) ...[
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: onSteer,
                          icon: const Icon(Icons.campaign_outlined, size: 16),
                          label: const Text('回合中插话'),
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      // 与「停止任务」一致的浅色危险样式：醒目但不刺眼，避免大面积实心红压过主操作。
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: c.danger,
                          backgroundColor: c.danger.withValues(alpha: c.isDark ? 0.12 : 0.07),
                          side: BorderSide(color: c.danger.withValues(alpha: 0.45)),
                        ),
                        onPressed: onCancelTurn,
                        icon: const Icon(Icons.stop_circle_outlined, size: 16),
                        label: const Text('取消当前回合'),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 10),

        // 模型与权限一行人话摘要（点击直接切到对应标签）
        _QuickSummaryRow(
          icon: Icons.memory_rounded,
          label: '模型',
          value: modelSummary,
          badge: m.modelVerified
              ? Tag('已验证', color: c.success, filled: true)
              : Tag('待验证', color: c.warning, filled: true),
          onTap: onJumpModel,
        ),
        if (inRoom) ...[
          const SizedBox(height: 6),
          _QuickSummaryRow(
            icon: Icons.shield_outlined,
            label: '权限',
            value: '$presetLabel$permFirstLine',
            onTap: onJumpPermission,
          ),
        ],

        // 会话 ID 与 Worktree 合并入口
        if (session != null) ...[
          const SizedBox(height: 10),
          SheetRow(
            label: m.sessionKey,
            icon: Icons.fingerprint_rounded,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(session, maxLines: 1, overflow: TextOverflow.ellipsis, style: monoStyle(context, size: 11.5)),
                ),
                IconAction(
                  icon: Icons.content_copy_rounded,
                  size: 26,
                  iconSize: 13,
                  tooltip: '复制会话 ID',
                  onTap: () => Clipboard.setData(ClipboardData(text: session)),
                ),
              ],
            ),
          ),
        ],
        if (inRoom &&
            room != null &&
            ws != null &&
            (ws.isWorktree || s?.isolation == 'worktree') &&
            (app.capabilities.workspacesWorktree || app.isDemo)) ...[
          SheetRow(
            label: 'Worktree 隔离',
            icon: Icons.account_tree_outlined,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (ws.baseCommit != null && ws.baseCommit!.isNotEmpty) ...[
                  Tag(ws.baseCommit!.substring(0, ws.baseCommit!.length.clamp(0, 7)), mono: true),
                  const SizedBox(width: 6),
                ],
                TextButton(
                  onPressed: () => showWorktreeMergeSheet(context, roomId: room!.id, memberId: m.id, memberName: m.name),
                  child: const Text('合并回主工作区'),
                ),
              ],
            ),
          ),
        ],

        // 本桌工作目录与历史会话
        if (inRoom && room != null) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 8, 8),
            decoration: BoxDecoration(
              color: c.cardHigh,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: c.paneBorder),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.folder_open_rounded, size: 16, color: c.textTertiary),
                    const SizedBox(width: 8),
                    Text('本桌工作目录', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                    const Spacer(),
                    if (ws != null && ws.bound)
                      verifying
                          ? const Padding(
                              padding: EdgeInsets.all(7),
                              child: SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.8)),
                            )
                          : IconAction(
                              icon: Icons.fact_check_outlined,
                              size: 28,
                              iconSize: 15,
                              tooltip: '按会话 ID 核对实际目录',
                              onTap: onVerifyWorkspace,
                            ),
                    IconAction(
                      icon: Icons.drive_file_move_outline,
                      size: 28,
                      iconSize: 15,
                      tooltip: '更换目录',
                      onTap: onChangeWorkspace,
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                if (ws == null)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text('正在读取…', style: TextStyle(fontSize: 12, color: c.textTertiary)),
                  )
                else
                  Padding(padding: const EdgeInsets.only(right: 4), child: WorkspaceSummary(workspace: ws)),
                const SizedBox(height: 4),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: onTogglePast,
                    icon: Icon(pastOpen ? Icons.expand_less_rounded : Icons.history_rounded, size: 17),
                    label: Text(pastOpen && past != null ? '历史会话 · ${past!.length}' : '历史会话'),
                  ),
                ),
                if (pastOpen)
                  past == null
                      ? const Padding(
                          padding: EdgeInsets.all(8),
                          child: Center(child: SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.8))),
                        )
                      : past!.isEmpty
                          ? Padding(
                              padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
                              child: Text('没有因换目录保留的旧会话', style: TextStyle(fontSize: 12, color: c.textTertiary)),
                            )
                          : Column(
                              children: [
                                for (final item in past!)
                                  _PastSessionRow(
                                    session: item,
                                    onRestore: onRestorePast == null ? null : () => onRestorePast!(item),
                                  ),
                              ],
                            ),
              ],
            ),
          ),
        ],

        if (inRoom) ...[
          const SizedBox(height: 14),
          Align(
            alignment: Alignment.centerRight,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(foregroundColor: c.danger),
              onPressed: removing ? null : onRemoveFromRoom,
              icon: const Icon(Icons.person_remove_alt_1_outlined, size: 17),
              label: const Text('移出本桌'),
            ),
          ),
        ],
      ],
    );
  }

  /// 人工席位：没有模型、会话和工作目录，只说明用法，并在等待时直达转交面板。
  Widget _buildManualOverview(BuildContext context, AppController app, Member m) {
    final c = context.colors;
    final waiting = m.status == MemberStatus.awaitingReply && m.turnKey != null;
    final busy = m.status.isActive;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: c.cardHigh,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: waiting ? c.warning.withValues(alpha: 0.5) : c.paneBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.swap_horiz_rounded, size: 18, color: waiting ? c.warning : c.accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text('人工席位', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.text)),
                  ),
                  Tag(
                    waiting ? '待你转交' : m.status.label,
                    color: waiting ? c.warning : (m.status == MemberStatus.idle ? c.success : c.accent),
                    filled: true,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '没有模型，也不在本机执行任何操作。轮到它时，宿主把交给它的内容和前文整理成一份 Markdown；'
                '你复制给任意外部助手，再把回复粘贴回成员卡。回复里的交付块、任务报告块和讨论块会被圆桌读取。',
                style: TextStyle(fontSize: 12, height: 1.55, color: c.textSecondary),
              ),
              if (m.queued > 0) ...[
                const SizedBox(height: 6),
                Text('排队中：${m.queued} 条来信等待转交', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
              ],
              if (busy) ...[
                const SizedBox(height: 12),
                Row(
                  children: [
                    if (waiting) ...[
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: () {
                            Navigator.of(context).maybePop();
                            unawaited(app.roomController?.jumpTo(m.turnKey!));
                          },
                          icon: const Icon(Icons.content_paste_go_rounded, size: 16),
                          label: const Text('去转交'),
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: c.danger,
                          side: BorderSide(color: c.danger.withValues(alpha: 0.45)),
                        ),
                        onPressed: onCancelTurn,
                        icon: const Icon(Icons.stop_circle_outlined, size: 16),
                        label: const Text('取消本轮'),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 10),
        SheetRow(
          label: '权限',
          icon: Icons.shield_outlined,
          child: Text('只读（固定）', style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
        ),
        if (inRoom) ...[
          const SizedBox(height: 14),
          Align(
            alignment: Alignment.centerRight,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(foregroundColor: c.danger),
              onPressed: removing ? null : onRemoveFromRoom,
              icon: const Icon(Icons.person_remove_alt_1_outlined, size: 17),
              label: const Text('移出本桌'),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildOrchestratorOverview(BuildContext context, AppController app) {
    final c = context.colors;
    final activeRuns = app.roomController?.activeRuns ?? const <RunSummary>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: c.cardHigh,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.paneBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  MemberAvatar(memberId: orchestratorId, size: 28, ring: activeRuns.isNotEmpty),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('圆桌指挥者', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.text)),
                        Text('系统成员 · 负责分工、跟进与验收', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
                      ],
                    ),
                  ),
                  Tag(activeRuns.isEmpty ? '待命' : '${activeRuns.length} 个进行中', color: activeRuns.isEmpty ? c.success : c.accent, filled: true),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                '权限固定：指挥者不直接改写工作区代码，仅负责编译安排、给成员派单、汇总验证结果并向你确认关键决定。',
                style: TextStyle(fontSize: 12, color: c.textSecondary, height: 1.5),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  FilledButton.tonalIcon(
                    onPressed: () {
                      Navigator.of(context).maybePop();
                      app.openOrchestratorConsole();
                    },
                    icon: const Icon(Icons.hub_outlined, size: 16),
                    label: const Text('打开指挥台'),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: onJumpModel,
                    child: const Text('查看模型配置'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildScribeOverview(BuildContext context, AppController app) {
    final c = context.colors;
    final s = app.scribe.value;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: c.cardHigh,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.paneBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  MemberAvatar(memberId: scribeId, size: 28, ring: s.status == ScribeStatus.summarizing),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('轻量书记员', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.text)),
                        Text('系统成员 · 自动记录会议纪要', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
                      ],
                    ),
                  ),
                  Tag(
                    s.error != null ? '纪要异常' : (s.status == ScribeStatus.summarizing ? '整理中' : '就绪'),
                    color: s.error != null ? c.danger : c.success,
                    filled: true,
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                '权限固定：书记员始终以只读模式运行在宿主私有目录，不能修改项目文件或执行命令。',
                style: TextStyle(fontSize: 12, color: c.textSecondary, height: 1.5),
              ),
              if (s.pending > 0) ...[
                const SizedBox(height: 6),
                Text('待整理消息：${s.pending} 条', style: TextStyle(fontSize: 12, color: c.accent)),
              ],
              if (s.error != null) ...[
                const SizedBox(height: 6),
                Text('最近错误：${s.error}', style: TextStyle(fontSize: 12, color: c.danger)),
              ],
              const SizedBox(height: 12),
              Row(
                children: [
                  FilledButton.tonalIcon(
                    onPressed: () {
                      Navigator.of(context).maybePop();
                      app.showContext(ContextTab.minutes);
                    },
                    icon: const Icon(Icons.menu_book_outlined, size: 16),
                    label: const Text('查看双轨纪要'),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: onJumpModel,
                    child: const Text('查看模型配置'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _QuickSummaryRow extends StatelessWidget {
  const _QuickSummaryRow({
    required this.icon,
    required this.label,
    required this.value,
    this.badge,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final String value;
  final Widget? badge;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      pressScale: 0.99,
      builder: (context, hi, _) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: hi ? c.hover : c.cardHigh,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: c.paneBorder),
        ),
        child: Row(
          children: [
            Icon(icon, size: 16, color: c.textTertiary),
            const SizedBox(width: 8),
            Text(label, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.textSecondary)),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.text),
              ),
            ),
            if (badge != null) ...[
              const SizedBox(width: 8),
              badge!,
            ],
            const SizedBox(width: 6),
            Icon(Icons.chevron_right_rounded, size: 17, color: c.textTertiary),
          ],
        ),
      ),
    );
  }
}

class _PastSessionRow extends StatefulWidget {
  const _PastSessionRow({required this.session, this.onRestore});
  final PastSession session;
  final Future<void> Function()? onRestore;

  @override
  State<_PastSessionRow> createState() => _PastSessionRowState();
}

class _PastSessionRowState extends State<_PastSessionRow> {
  bool _restoring = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.session;
    return Container(
      margin: const EdgeInsets.only(bottom: 4),
      padding: const EdgeInsets.fromLTRB(10, 7, 4, 7),
      decoration: BoxDecoration(
        color: c.codeBg,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(shortId(s.sessionId, keep: 22), style: monoStyle(context, size: 11.5, color: c.text)),
                Text(
                  [
                    s.model,
                    if (s.workspace != null) s.workspace!.shownCwd,
                    if (s.endedAt != null) '${relativeLabel(s.endedAt!)}结束',
                  ].join(' · '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, height: 1.45, color: c.textTertiary),
                ),
              ],
            ),
          ),
          if (widget.onRestore != null)
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 28),
              ),
              onPressed: _restoring
                  ? null
                  : () async {
                      setState(() => _restoring = true);
                      try {
                        await widget.onRestore!();
                      } finally {
                        if (mounted) setState(() => _restoring = false);
                      }
                    },
              child: _restoring
                  ? const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.6))
                  : const Text('恢复此会话', style: TextStyle(fontSize: 11.5)),
            ),
          IconAction(
            icon: Icons.content_copy_rounded,
            size: 26,
            iconSize: 13,
            tooltip: '复制会话 ID',
            onTap: () => Clipboard.setData(ClipboardData(text: s.sessionId)),
          ),
        ],
      ),
    );
  }
}
