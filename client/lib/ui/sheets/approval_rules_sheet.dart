import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import '../widgets/segmented_pill.dart';
import 'sheet.dart';

/// F10 / B9：单成员席位审批规则管理弹层（支持 commandPrefix / pathGlob，带 ETag 乐观锁）。
Future<void> showApprovalRulesSheet(
  BuildContext context, {
  required String roomId,
  required String memberId,
}) =>
    showAdaptiveSheet<void>(
      context,
      maxWidth: 560,
      builder: (_) => _ApprovalRulesBody(roomId: roomId, memberId: memberId),
    );

class _ApprovalRulesBody extends StatefulWidget {
  const _ApprovalRulesBody({required this.roomId, required this.memberId});
  final String roomId;
  final String memberId;

  @override
  State<_ApprovalRulesBody> createState() => _ApprovalRulesBodyState();
}

class _ApprovalRulesBodyState extends State<_ApprovalRulesBody> {
  ApprovalRulesDoc? _doc;
  bool _loading = true;
  bool _saving = false;
  String? _error;

  String _match = 'commandPrefix';
  String _decision = 'allow';
  final _pattern = TextEditingController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _pattern.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final doc = await AppScope.read(context).getApprovalRules(widget.roomId, widget.memberId);
      if (mounted) {
        setState(() {
          _doc = doc;
          _loading = false;
        });
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _loading = false;
        });
      }
    }
  }

  Future<void> _saveRules(List<ApprovalRule> next) async {
    final doc = _doc;
    if (doc == null || _saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final saved = await AppScope.read(context).putApprovalRules(
        widget.roomId,
        widget.memberId,
        next,
        etag: doc.etag,
      );
      if (mounted) {
        setState(() {
          _doc = saved;
          _saving = false;
        });
      }
    } on BackendException catch (e) {
      if (e.conflict) await _load();
      if (mounted) {
        setState(() {
          _saving = false;
          _error = e.conflict ? '规则已被其他设备修改，已刷新到最新版本，请重新操作。' : e.message;
        });
      }
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '$e';
        });
      }
    }
  }

  Future<void> _addRule() async {
    final doc = _doc;
    if (doc == null) return;
    final raw = _pattern.text.trim();
    if (raw.isEmpty) return;
    final ApprovalRule rule;
    if (_match == 'commandPrefix') {
      final tokens = raw.split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList();
      if (tokens.isEmpty) return;
      rule = ApprovalRule(id: '', match: 'commandPrefix', decision: _decision, prefix: tokens);
    } else {
      rule = ApprovalRule(id: '', match: 'pathGlob', decision: _decision, glob: raw);
    }
    _pattern.clear();
    await _saveRules([...doc.rules, rule]);
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final name = app.nameOf(widget.memberId);
    final doc = _doc;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 12, 10),
          child: Row(
            children: [
              MemberAvatar(memberId: widget.memberId, size: 34, ring: false),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('$name 的审批规则', style: context.textStyles.titleMedium),
                    Text(
                      doc == null ? '读取中…' : '本圆桌生效 · 共 ${doc.rules.length} 条规则 · 第 ${doc.revision} 版',
                      style: TextStyle(fontSize: 12, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
              IconAction(icon: Icons.refresh_rounded, tooltip: '刷新规则', onTap: _loading ? null : _load),
              IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.of(context).maybePop()),
            ],
          ),
        ),
        Divider(height: 1, color: c.divider),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
            child: _loading && doc == null
                ? const Padding(
                    padding: EdgeInsets.symmetric(vertical: 36),
                    child: Center(child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (doc != null && doc.rules.isEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 14),
                          decoration: BoxDecoration(
                            color: c.card,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: c.divider),
                          ),
                          child: Text(
                            '暂无自定义规则。可以在审批卡片里点「总是允许此前缀」，或在下方手动添加命令前缀 / 路径匹配规则。',
                            style: TextStyle(fontSize: 12.5, color: c.textSecondary, height: 1.5),
                          ),
                        ),
                      if (doc != null)
                        for (var i = 0; i < doc.rules.length; i++)
                          _RuleTile(
                            rule: doc.rules[i],
                            busy: _saving,
                            onDelete: () {
                              final next = List<ApprovalRule>.of(doc.rules)..removeAt(i);
                              _saveRules(next);
                            },
                          ),
                      const SizedBox(height: 14),
                      const SectionLabel('新增规则'),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: c.card,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: c.paneBorder),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: SegmentedPill<String>(
                                    values: const ['commandPrefix', 'pathGlob'],
                                    selected: _match,
                                    label: (v) => v == 'commandPrefix' ? '命令前缀' : '路径 Glob',
                                    height: 30,
                                    onChanged: (v) => setState(() => _match = v),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                SizedBox(
                                  width: 168,
                                  child: SegmentedPill<String>(
                                    values: const ['allow', 'ask', 'deny'],
                                    selected: _decision,
                                    label: (v) => switch (v) { 'allow' => '允许', 'deny' => '拒绝', _ => '询问' },
                                    height: 30,
                                    onChanged: (v) => setState(() => _decision = v),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                Expanded(
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 10),
                                    decoration: BoxDecoration(
                                      color: c.codeBg,
                                      borderRadius: BorderRadius.circular(10),
                                      border: Border.all(color: c.paneBorder),
                                    ),
                                    child: TextField(
                                      controller: _pattern,
                                      style: monoStyle(context, size: 12.5, color: c.text),
                                      onSubmitted: (_) => _addRule(),
                                      decoration: InputDecoration(
                                        isDense: true,
                                        border: InputBorder.none,
                                        contentPadding: const EdgeInsets.symmetric(vertical: 9),
                                        hintText: _match == 'commandPrefix' ? '例如：pytest -q' : '例如：tests/**',
                                        hintStyle: monoStyle(context, size: 12, color: c.textTertiary),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                FilledButton(
                                  onPressed: _saving ? null : _addRule,
                                  child: _saving
                                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.8))
                                      : const Text('添加'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      if (_error != null) ...[
                        const SizedBox(height: 10),
                        Text(_error!, style: TextStyle(fontSize: 12, color: c.danger)),
                      ],
                    ],
                  ),
          ),
        ),
      ],
    );
  }
}

class _RuleTile extends StatelessWidget {
  const _RuleTile({required this.rule, required this.busy, required this.onDelete});
  final ApprovalRule rule;
  final bool busy;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final (String decLabel, Color decColor) = switch (rule.decision) {
      'allow' => ('自动允许', c.success),
      'deny' => ('自动拒绝', c.danger),
      _ => ('每次询问', c.warning),
    };
    return AnimatedContainer(
      duration: Motion.fast,
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.divider),
      ),
      child: Row(
        children: [
          Icon(
            rule.match == 'commandPrefix' ? Icons.terminal_rounded : Icons.folder_outlined,
            size: 16,
            color: c.textSecondary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              rule.patternLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: monoStyle(context, size: 12.5, color: c.text),
            ),
          ),
          const SizedBox(width: 8),
          Tag(decLabel, color: decColor, filled: true),
          const SizedBox(width: 4),
          IconAction(
            icon: Icons.delete_outline_rounded,
            size: 28,
            iconSize: 16,
            tooltip: '删除此规则',
            color: c.danger,
            onTap: busy ? null : onDelete,
          ),
        ],
      ),
    );
  }
}
