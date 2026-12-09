import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../members/agent_page.dart';
import '../widgets/common.dart';
import '../widgets/flow_loading.dart';
import 'member_admin.dart';
import 'sheet.dart';
import '../widgets/toast.dart';
import '../widgets/fit_text.dart';

/// 成员统一入口：直接打开单页成员管理（概况 / 角色 / 模型 / 权限）。
Future<void> showMemberSheet(
  BuildContext context,
  String memberId, {
  AgentPageTab initialTab = AgentPageTab.overview,
}) =>
    showAgentPage(context, memberId, initialTab: initialTab);

/// 席位 Worktree 合并预检与执行弹层（供成员单页「概况」调用）。
Future<void> showWorktreeMergeSheet(
  BuildContext context, {
  required String roomId,
  required String memberId,
  required String memberName,
}) =>
    showAdaptiveSheet<void>(
      context,
      maxWidth: 520,
      builder: (_) => _WorktreeMergeDialog(
        roomId: roomId,
        memberId: memberId,
        memberName: memberName,
      ),
    );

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
    if (!mounted) return;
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
        toastBar(action == 'merge' ? '已将 ${widget.memberName} 的 Worktree 合并回主工作区' : '已执行清理'),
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
            const Padding(padding: EdgeInsets.all(24), child: FlowLoading('正在读取成员'))
          else if (p != null) ...[
            SheetRow(label: '分支', icon: Icons.account_tree_outlined, child: Text(p.branch, style: monoStyle(context, size: 12))),
            if (p.baseCommit != null && p.baseCommit!.isNotEmpty)
              SheetRow(label: '基线提交', icon: Icons.commit_rounded, child: Text(p.baseCommit!, style: monoStyle(context, size: 12))),
            SheetRow(
              label: '隔离目录',
              icon: Icons.folder_outlined,
              child: FitText(p.worktreeRoot, style: monoStyle(context, size: 11)),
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
