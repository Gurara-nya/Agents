import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';

/// F16 / B22：计划先审卡片（展示步骤、涉及文件与风险，支持批准、要求修改附意见、拒绝）。
class PlanCard extends StatefulWidget {
  const PlanCard({super.key, required this.plan, this.dense = false});
  final WorkPlan plan;
  final bool dense;

  @override
  State<PlanCard> createState() => _PlanCardState();
}

class _PlanCardState extends State<PlanCard> {
  final _commentCtrl = TextEditingController();
  bool _showRevise = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _commentCtrl.dispose();
    super.dispose();
  }

  Future<void> _decide(AppController app, String decision) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final note = _commentCtrl.text.trim();
      await app.resolvePlan(
        widget.plan.id,
        decision: decision,
        comments: decision == 'revise' && note.isNotEmpty ? note : null,
        expectedVersion: widget.plan.revision,
      );
      if (mounted) {
        setState(() => _showRevise = false);
      }
    } on BackendException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final p = widget.plan;
    final tint = p.isPending
        ? c.accent
        : (p.state == 'approved' ? c.success : (p.state == 'rejected' ? c.danger : c.warning));
    final stateLabel = switch (p.state) {
      'pending' => '待你批准',
      'approved' => '已批准执行',
      'revision_requested' => '已退回修改',
      'rejected' => '已拒绝',
      _ => p.state,
    };

    return Container(
      padding: EdgeInsets.all(widget.dense ? 11 : 13),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: tint.withValues(alpha: p.isPending ? 0.45 : 0.25)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              MemberAvatar(memberId: p.memberId, size: 22, ring: false),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${app.nameOf(p.memberId)} · 执行计划 v${p.revision}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text),
                ),
              ),
              Tag(stateLabel, color: tint, filled: true),
            ],
          ),
          if (p.steps.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (var i = 0; i < p.steps.length; i++)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 18,
                      height: 18,
                      alignment: Alignment.center,
                      margin: const EdgeInsets.only(top: 1, right: 7),
                      decoration: BoxDecoration(
                        color: tint.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Text('${i + 1}', style: monoStyle(context, size: 10.5, weight: FontWeight.w600, color: tint)),
                    ),
                    Expanded(
                      child: Text(p.steps[i], style: TextStyle(fontSize: 12, height: 1.45, color: c.text)),
                    ),
                  ],
                ),
              ),
          ],
          if (p.files.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 5,
              runSpacing: 5,
              children: [
                for (final f in p.files) Tag(f, mono: true, icon: Icons.description_outlined, color: c.info),
              ],
            ),
          ],
          if (p.risks.isNotEmpty) ...[
            const SizedBox(height: 7),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              decoration: BoxDecoration(
                color: c.warning.withValues(alpha: c.isDark ? 0.12 : 0.08),
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: c.warning.withValues(alpha: 0.3)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final r in p.risks)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.warning_amber_rounded, size: 13.5, color: c.warning),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(r, style: TextStyle(fontSize: 11.5, height: 1.4, color: c.textSecondary)),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ],
          if (_showRevise && p.isPending) ...[
            const SizedBox(height: 8),
            TextField(
              controller: _commentCtrl,
              minLines: 2,
              maxLines: 4,
              style: TextStyle(fontSize: 12, color: c.text),
              decoration: InputDecoration(
                isDense: true,
                hintText: '填写修改意见（例如：先保留旧函数签名，再补边界测试）',
                hintStyle: TextStyle(fontSize: 11.5, color: c.textTertiary),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
              ),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 6),
            Text(_error!, style: TextStyle(fontSize: 11.5, color: c.danger)),
          ],
          if (p.isPending) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              alignment: WrapAlignment.end,
              children: [
                TextButton(
                  onPressed: _busy ? null : () => _decide(app, 'reject'),
                  style: TextButton.styleFrom(foregroundColor: c.danger),
                  child: const Text('拒绝'),
                ),
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () {
                          if (!_showRevise) {
                            setState(() => _showRevise = true);
                          } else {
                            _decide(app, 'revise');
                          }
                        },
                  child: Text(_showRevise ? '提交修改意见' : '要求修改'),
                ),
                FilledButton.icon(
                  onPressed: _busy ? null : () => _decide(app, 'approve'),
                  icon: _busy
                      ? const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.8, color: Colors.white))
                      : const Icon(Icons.check_rounded, size: 15),
                  label: const Text('批准执行'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
