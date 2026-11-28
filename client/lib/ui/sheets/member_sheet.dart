import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import 'approval_rules_sheet.dart';
import 'member_admin.dart';
import 'sheet.dart';

Future<void> showMemberSheet(BuildContext context, String memberId) =>
    showAdaptiveSheet<void>(context, maxWidth: 500, builder: (_) => _MemberBody(memberId: memberId));

/// 成员详情：身份与职责、模型与会话、本桌工作目录（核对 / 更换 / 历史会话），以及编辑角色、移出本桌。
class _MemberBody extends StatefulWidget {
  const _MemberBody({required this.memberId});
  final String memberId;

  @override
  State<_MemberBody> createState() => _MemberBodyState();
}

class _MemberBodyState extends State<_MemberBody> {
  List<PastSession>? _past;
  bool _pastOpen = false;
  bool _verifying = false;
  bool _removing = false;
  String? _error;

  AppController get app => AppScope.read(context);
  String get id => widget.memberId;

  bool get _inRoom => app.room?.memberIds.contains(id) ?? false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_inRoom) return;
      app.refreshWorkspace(id).then((_) {}, onError: (Object e) {
        if (mounted) setState(() => _error = describeMemberError(e));
      });
      app.loadAgentSettings(id).then((_) {}, onError: (Object _) {});
    });
  }

  Future<void> _verify() async {
    setState(() { _verifying = true; _error = null; });
    try {
      await app.verifyWorkspace(id);
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    } finally {
      if (mounted) setState(() => _verifying = false);
    }
  }

  Future<void> _togglePast() async {
    setState(() => _pastOpen = !_pastOpen);
    if (!_pastOpen || _past != null) return;
    try {
      final list = await app.pastSessions(id);
      if (mounted) setState(() => _past = list);
    } on Object catch (e) {
      if (mounted) setState(() { _past = const []; _error = describeMemberError(e); });
    }
  }

  Future<void> _restorePastSession(PastSession session) async {
    setState(() => _error = null);
    try {
      await app.restorePastSession(id, session.sessionId);
      final refreshed = await app.pastSessions(id);
      if (mounted) {
        setState(() => _past = refreshed);
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text('已恢复会话 ${shortId(session.sessionId, keep: 16)}')),
        );
      }
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    }
  }

  Future<void> _showWorktreeMergeSheet(BuildContext context, String rid) async {
    final app = AppScope.read(context);
    await showAdaptiveSheet<void>(
      context,
      maxWidth: 520,
      builder: (_) => _WorktreeMergeDialog(roomId: rid, memberId: id, memberName: app.nameOf(id)),
    );
  }

  Future<void> _showQuickSteerDialog(BuildContext context, Member m, String rid) async {
    final ctrl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('插话给 ${m.name}'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          minLines: 2,
          maxLines: 4,
          decoration: const InputDecoration(hintText: '输入补充方向或纠偏提示，热注入当前回合…'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('发送插话')),
        ],
      ),
    );
    ctrl.dispose();
    if (text == null || text.isEmpty || !context.mounted) return;
    try {
      final receipt = await app.steerMember(rid, m.id, turnKey: m.turnKey ?? 'active', text: text);
      if (context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('${m.name}：${receipt.label}')));
      }
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    }
  }

  Future<void> _remove(Member m) async {
    final room = app.room;
    if (room == null) return;
    final ok = await confirmAction(
      context,
      title: '把 ${m.name} 移出「${room.name}」？',
      body: '公开消息和历史回合都会保留。${m.name} 以后重新加入本桌时，可以续接原来的会话。',
      action: '移出',
      danger: true,
    );
    if (!ok || !mounted) return;
    setState(() { _removing = true; _error = null; });
    try {
      await app.removeMember(id);
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.of(context).maybePop();
      messenger?.showSnackBar(SnackBar(content: Text('${m.name} 已移出「${room.name}」')));
    } on Object catch (e) {
      if (mounted) setState(() { _removing = false; _error = describeMemberError(e); });
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final n = app.member(id);
    if (n == null) return const SizedBox(height: 120);
    return ListenableBuilder(
      listenable: Listenable.merge([n, app.roomsTick, app.workspacesTick]),
      builder: (context, _) {
        final m = n.value;
        final room = app.room;
        final ws = room == null ? null : app.workspaceOf(room.id, m.id);
        final session = ws != null ? ws.nativeSessionId : room?.sessions[m.id];
        final c = context.colors;
        final style = memberStyle(m.id, name: m.name);
        final inRoom = room?.memberIds.contains(m.id) ?? false;
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  MemberAvatar(memberId: m.id, name: m.name, size: 64, status: m.status, queued: m.queued),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(m.name, style: context.textStyles.headlineSmall?.copyWith(color: style.ink(c.isDark))),
                        const SizedBox(height: 2),
                        if (m.description.isNotEmpty)
                          Text(
                            m.description,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12.5, height: 1.45, color: c.textSecondary),
                          ),
                        Text(
                          '${m.vendor.label} · ${m.vendor.runtime}${m.builtin ? '' : ' · ${m.id}'}',
                          style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                        ),
                      ],
                    ),
                  ),
                  IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.of(context).maybePop()),
                ],
              ),
              const SizedBox(height: 14),
              SheetRow(
                label: '模型',
                icon: Icons.memory_rounded,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        m.model,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: monoStyle(context, size: 12.5, weight: FontWeight.w500),
                      ),
                    ),
                    const SizedBox(width: 8),
                    m.modelVerified
                        ? Tag('已验证', color: c.success, filled: true, icon: Icons.verified_rounded)
                        : Tag('待首轮验证', color: c.warning, filled: true),
                  ],
                ),
              ),
              if (inRoom && room != null) _SettingsRow(roomId: room.id, memberId: m.id),
              if (inRoom && room != null && (app.capabilities.approvalsRules || app.isDemo))
                SheetRow(
                  label: '审批规则',
                  icon: Icons.rule_rounded,
                  child: TextButton(
                    onPressed: () => showApprovalRulesSheet(context, roomId: room.id, memberId: m.id),
                    child: const Text('管理命令/路径白名单'),
                  ),
                ),
              SheetRow(
                label: '状态',
                icon: Icons.bolt_rounded,
                child: Text(
                  m.activity == null ? m.status.label : '${m.status.label} · ${m.activity}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(fontSize: 12.5, color: c.text),
                ),
              ),
              if (m.queued > 0)
                SheetRow(
                  label: '排队',
                  icon: Icons.queue_rounded,
                  child: Text('${m.queued} 条来信等待', style: TextStyle(fontSize: 12.5, color: c.text)),
                ),
              if (session != null)
                SheetRow(
                  label: m.vendor.sessionKey,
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
              if (inRoom && room != null && ws != null && (ws.isWorktree || app.agentSettingsOf(room.id, m.id)?.isolation == 'worktree') && (app.capabilities.workspacesWorktree || app.isDemo))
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
                        onPressed: () => _showWorktreeMergeSheet(context, room.id),
                        child: const Text('合并回主工作区'),
                      ),
                    ],
                  ),
                ),
              if (m.unavailableReason != null)
                Container(
                  margin: const EdgeInsets.only(top: 8),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: c.danger.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text('模型不可用：${m.unavailableReason}', style: TextStyle(fontSize: 12.5, color: c.danger)),
                ),
              if (inRoom && room != null) ...[
                const SizedBox(height: 14),
                _WorkspaceBlock(
                  roomId: room.id,
                  memberId: m.id,
                  verifying: _verifying,
                  onVerify: _verify,
                  onChange: () => showWorkspaceEditor(context, m.id),
                  pastOpen: _pastOpen,
                  past: _past,
                  onTogglePast: _togglePast,
                  onRestorePast: app.capabilities.workspacesRestoreSession || app.isDemo ? _restorePastSession : null,
                ),
              ],
              if (_error != null) ...[const SizedBox(height: 10), ErrorNote(_error!)],
              const SizedBox(height: 12),
              Text(
                '每张圆桌各有独立的原生会话和工作目录；成员每次只执行一轮，忙时来信排队。',
                style: TextStyle(fontSize: 11.5, height: 1.5, color: c.textTertiary),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () => showProfileEditor(context, m.id),
                      icon: const Icon(Icons.badge_outlined, size: 18),
                      label: const Text('编辑角色'),
                    ),
                  ),
                  if (inRoom) ...[
                    const SizedBox(width: 10),
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(foregroundColor: c.danger),
                        onPressed: _removing ? null : () => _remove(m),
                        icon: const Icon(Icons.person_remove_alt_1_outlined, size: 18),
                        label: const Text('移出本桌'),
                      ),
                    ),
                  ],
                ],
              ),
              AnimatedSize(
                duration: Motion.medium,
                curve: Motion.emphasized,
                child: m.status.isActive
                    ? Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: Row(
                          children: [
                            if (room != null && (app.capabilities.turnsSteer || app.isDemo)) ...[
                              Expanded(
                                child: OutlinedButton.icon(
                                  onPressed: () => _showQuickSteerDialog(context, m, room.id),
                                  icon: const Icon(Icons.campaign_outlined, size: 18),
                                  label: const Text('回合中插话'),
                                ),
                              ),
                              const SizedBox(width: 10),
                            ],
                            Expanded(
                              child: FilledButton.icon(
                                style: FilledButton.styleFrom(backgroundColor: c.danger, foregroundColor: Colors.white),
                                onPressed: () => app.cancelTurn(m.id),
                                icon: const Icon(Icons.stop_circle_outlined, size: 18),
                                label: const Text('取消当前回合'),
                              ),
                            ),
                          ],
                        ),
                      )
                    : const SizedBox(width: double.infinity),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 本桌工作目录：实际路径与证据、核对、更换，以及因换目录保留的历史会话。
class _WorkspaceBlock extends StatelessWidget {
  const _WorkspaceBlock({
    required this.roomId,
    required this.memberId,
    required this.verifying,
    required this.onVerify,
    required this.onChange,
    required this.pastOpen,
    required this.past,
    required this.onTogglePast,
    this.onRestorePast,
  });

  final String roomId;
  final String memberId;
  final bool verifying;
  final VoidCallback onVerify;
  final VoidCallback onChange;
  final bool pastOpen;
  final List<PastSession>? past;
  final VoidCallback onTogglePast;
  final Future<void> Function(PastSession session)? onRestorePast;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return ValueListenableBuilder<int>(
      valueListenable: app.workspacesTick,
      builder: (context, _, _) {
        final ws = app.workspaceOf(roomId, memberId);
        return Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 8),
          decoration: BoxDecoration(color: c.card, borderRadius: BorderRadius.circular(14)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.folder_open_rounded, size: 16, color: c.textTertiary),
                  const SizedBox(width: 8),
                  Text('本桌工作目录', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.textSecondary)),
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
                            onTap: onVerify,
                          ),
                  IconAction(
                    icon: Icons.drive_file_move_outline,
                    size: 28,
                    iconSize: 15,
                    tooltip: '更换目录',
                    onTap: onChange,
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
                        : Column(children: [
                            for (final s in past!)
                              _PastRow(
                                session: s,
                                onRestore: onRestorePast == null ? null : () => onRestorePast!(s),
                              ),
                          ]),
            ],
          ),
        );
      },
    );
  }
}

class _PastRow extends StatefulWidget {
  const _PastRow({required this.session, this.onRestore});
  final PastSession session;
  final Future<void> Function()? onRestore;

  @override
  State<_PastRow> createState() => _PastRowState();
}

class _PastRowState extends State<_PastRow> {
  bool _restoring = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.session;
    return Container(
      margin: const EdgeInsets.only(bottom: 4),
      padding: const EdgeInsets.fromLTRB(10, 7, 4, 7),
      decoration: BoxDecoration(
        color: c.isDark ? Colors.white.withValues(alpha: 0.03) : Colors.black.withValues(alpha: 0.025),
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

/// 运行设置的一行摘要与入口：模型、思考强度、权限、审批策略 / Agy 模式。
class _SettingsRow extends StatelessWidget {
  const _SettingsRow({required this.roomId, required this.memberId});
  final String roomId;
  final String memberId;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return ValueListenableBuilder<int>(
      valueListenable: app.workspacesTick,
      builder: (context, _, _) {
        final s = app.agentSettingsOf(roomId, memberId);
        return SheetRow(
          label: '运行设置',
          icon: Icons.tune_rounded,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  s == null ? '读取中…' : agentSettingsLine(s, sharedWrites: app.sharedWrites),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(fontSize: 12.5, color: !app.sharedWrites && s?.restrictedByWriteLock == true ? c.warning : c.text),
                ),
              ),
              TextButton(onPressed: () => showAgentSettingsSheet(context, memberId), child: const Text('调整')),
            ],
          ),
        );
      },
    );
  }
}

/// F19 / B26：席位 Worktree 合并预检与执行弹层。
class _WorktreeMergeDialog extends StatefulWidget {
  const _WorktreeMergeDialog({
    required this.roomId,
    required this.memberId,
    required this.memberName,
  });

  final String roomId;
  final String memberId;
  final String memberName;

  @override
  State<_WorktreeMergeDialog> createState() => _WorktreeMergeDialogState();
}

class _WorktreeMergeDialogState extends State<_WorktreeMergeDialog> {
  WorktreeMerge? _preview;
  bool _loading = true;
  bool _running = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final app = AppScope.read(context);
    try {
      final res = await app.backend.previewWorktreeMerge(widget.roomId, widget.memberId);
      if (mounted) setState(() => _preview = res);
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _execute(String action) async {
    if (_running) return;
    setState(() {
      _running = true;
      _error = null;
    });
    final app = AppScope.read(context);
    try {
      final res = await app.backend.mergeWorktree(widget.roomId, widget.memberId, action: action);
      if (!mounted) return;
      setState(() => _preview = res);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(action == 'merge' ? '已将 ${widget.memberName} 的 Worktree 合并回主工作区' : '已执行 $action')),
      );
    } on Object catch (e) {
      if (mounted) setState(() => _error = describeMemberError(e));
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final p = _preview;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.call_merge_rounded, size: 20, color: c.accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text('${widget.memberName} · Worktree 合并检查', style: context.textStyles.titleMedium),
              ),
              IconAction(icon: Icons.refresh_rounded, tooltip: '重新检查', onTap: _loading ? null : _load),
              IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.of(context).maybePop()),
            ],
          ),
          const SizedBox(height: 12),
          if (_loading)
            const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator(strokeWidth: 2)))
          else if (p != null) ...[
            SheetRow(label: '分支', icon: Icons.account_tree_outlined, child: Text(p.branch, style: monoStyle(context, size: 12))),
            if (p.baseCommit != null && p.baseCommit!.isNotEmpty)
              SheetRow(label: '基线提交', icon: Icons.commit_rounded, child: Text(p.baseCommit!, style: monoStyle(context, size: 12))),
            SheetRow(
              label: '隔离目录',
              icon: Icons.folder_outlined,
              child: Text(p.worktreeRoot, maxLines: 1, overflow: TextOverflow.ellipsis, style: monoStyle(context, size: 11)),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                Tag(p.merged ? '已合并' : (p.canMerge ? '可安全合并' : '暂不可合并'), color: p.merged || p.canMerge ? c.success : c.warning, filled: true),
                if (p.dirty) Tag('Worktree 有未提交变更', color: c.warning, filled: true),
                if (p.projectDirty) Tag('主项目有未提交变更', color: c.warning, filled: true),
              ],
            ),
            if (p.conflicts.isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: c.danger.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: c.danger.withValues(alpha: 0.35)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('检测到 ${p.conflicts.length} 个合并冲突文件：', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.danger)),
                    const SizedBox(height: 4),
                    for (final f in p.conflicts) Text('• $f', style: monoStyle(context, size: 11, color: c.text)),
                  ],
                ),
              ),
            ],
          ],
          if (_error != null) ...[
            const SizedBox(height: 10),
            ErrorNote(_error!),
          ],
          const SizedBox(height: 16),
          Row(
            children: [
              if (p != null && p.merged && !p.dirty)
                TextButton(
                  onPressed: _running ? null : () => _execute('abandon'),
                  style: TextButton.styleFrom(foregroundColor: c.danger),
                  child: const Text('清理已合并 Worktree'),
                ),
              const Spacer(),
              TextButton(onPressed: () => Navigator.of(context).maybePop(), child: const Text('关闭')),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _running || p == null || !p.canMerge ? null : () => _execute('merge'),
                icon: _running
                    ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.8, color: Colors.white))
                    : const Icon(Icons.call_merge_rounded, size: 16),
                label: const Text('合并回主工作区'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
