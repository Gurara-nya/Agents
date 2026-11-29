import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';

/// 会议桌 · 讨论：裁决、各方立场与置信度变化、争点台账（DISCUSSION_DESIGN.md §7）。
class DebatePanel extends StatefulWidget {
  const DebatePanel({super.key, required this.task, required this.onJump});
  final TaskInfo task;
  final ValueChanged<String> onJump;

  @override
  State<DebatePanel> createState() => _DebatePanelState();
}

enum _IssueFilter { all, open, settled, escalated }

extension on _IssueFilter {
  String get label => switch (this) {
        _IssueFilter.all => '全部',
        _IssueFilter.open => '未决',
        _IssueFilter.settled => '已处理',
        _IssueFilter.escalated => '交给你',
      };

  bool test(DebateIssue i) => switch (this) {
        _IssueFilter.all => true,
        _IssueFilter.open => i.status.unresolved,
        _IssueFilter.settled => !i.status.unresolved && i.status != IssueStatus.escalated,
        _IssueFilter.escalated => i.status == IssueStatus.escalated,
      };
}

class _DebatePanelState extends State<DebatePanel> {
  _IssueFilter _filter = _IssueFilter.all;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final d = widget.task.debate!;
    final moderator = d.userDecides ? '你' : app.nameOf(d.moderator);
    final issues = [for (final i in d.issues) if (_filter.test(i)) i];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Tag(d.stageLabel, color: d.finished ? c.success : c.accent, icon: Icons.forum_outlined, filled: true),
            Tag('主持 · $moderator', icon: Icons.gavel_rounded),
            Tag('深度 ${d.depth} 轮'),
            if (d.blind) const Tag('盲答立论', icon: Icons.visibility_off_outlined),
            if (d.advocate != null) Tag('反方 · ${app.nameOf(d.advocate!)}', icon: Icons.theater_comedy_outlined),
          ],
        ),
        if (d.verdict != null) ...[
          const SizedBox(height: 10),
          _VerdictCard(verdict: d.verdict!, onJump: widget.onJump),
        ],
        const SizedBox(height: 12),
        _Heading(text: '各方立场', trailing: '可收敛 ${d.ready.values.where((v) => v).length}/${widget.task.participantIds.length}'),
        for (final id in widget.task.participantIds)
          _PositionRow(
            memberId: id,
            position: d.positions[id],
            moves: [for (final h in d.history) if (h.member == id && h.confidence != null) h],
            ready: d.ready[id] == true,
            onJump: widget.onJump,
          ),
        const SizedBox(height: 12),
        _Heading(
          text: '争点台账',
          trailing: d.issues.isEmpty ? '暂无' : '未决 ${d.unresolved.length} · 阻塞 ${d.blockingOpen}',
        ),
        if (d.issues.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text(
              d.phase == DebatePhase.position ? '立论结束后，成员的交叉质询会在这里逐条登记。' : '还没有人提出质询。',
              style: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
          )
        else ...[
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final f in _IssueFilter.values)
                ChoiceChip(
                  label: Text('${f.label} ${d.issues.where(f.test).length}', style: const TextStyle(fontSize: 11)),
                  selected: _filter == f,
                  visualDensity: VisualDensity.compact,
                  onSelected: (_) => setState(() => _filter = f),
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (issues.isEmpty)
            Text('没有符合条件的争点', style: TextStyle(fontSize: 12, color: c.textTertiary))
          else
            for (final i in issues) _IssueRow(issue: i, onJump: widget.onJump),
        ],
      ],
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading({required this.text, this.trailing});
  final String text;
  final String? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: [
          Text(text, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.textSecondary)),
          const Spacer(),
          if (trailing != null) Text(trailing!, style: monoStyle(context, size: 10.5, color: c.textTertiary)),
        ],
      ),
    );
  }
}

class _VerdictCard extends StatelessWidget {
  const _VerdictCard({required this.verdict, required this.onJump});
  final DebateVerdict verdict;
  final ValueChanged<String> onJump;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final tone = verdict.needsUser ? c.warning : c.success;
    Widget bullet(String text, {Color? color}) => Padding(
          padding: const EdgeInsets.only(top: 3),
          child: Text('• $text', style: TextStyle(fontSize: 11.5, height: 1.4, color: color ?? c.textSecondary)),
        );
    return Pressable(
      onTap: verdict.messageId == null ? null : () => onJump(verdict.messageId!),
      tooltip: verdict.messageId == null ? null : '定位到裁决原文',
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: const EdgeInsets.fromLTRB(11, 9, 11, 10),
        decoration: BoxDecoration(
          color: tone.withValues(alpha: hi ? 0.12 : 0.08),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: tone.withValues(alpha: 0.3)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.gavel_rounded, size: 14, color: tone),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    verdict.needsUser ? '裁决 · 需要你决定' : '裁决${verdict.by == null ? '' : ' · ${app.nameOf(verdict.by!)}'}',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text),
                  ),
                ),
                if (verdict.confidence != null)
                  Text('置信 ${verdict.confidence!.toStringAsFixed(2)}', style: monoStyle(context, size: 10.5, color: c.textTertiary)),
              ],
            ),
            const SizedBox(height: 6),
            Text(verdict.recommendation, style: TextStyle(fontSize: 12.5, height: 1.45, color: c.text)),
            if (verdict.rationale.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                verdict.rationale,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, height: 1.4, color: c.textSecondary),
              ),
            ],
            for (final x in verdict.consensus) bullet('共识：$x'),
            for (final x in verdict.dissent) bullet('保留分歧（${app.nameOf(x.member)}）：${x.argument}', color: c.warning),
            for (final x in verdict.openQuestions) bullet('未决：$x'),
          ],
        ),
      ),
    );
  }
}

class _PositionRow extends StatelessWidget {
  const _PositionRow({
    required this.memberId,
    required this.position,
    required this.moves,
    required this.ready,
    required this.onJump,
  });

  final String memberId;
  final DebatePosition? position;
  final List<DebateMove> moves;
  final bool ready;
  final ValueChanged<String> onJump;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final p = position;
    final confidence = p?.confidence;
    final trend = moves.length > 1
        ? moves.map((m) => m.confidence!.toStringAsFixed(2)).toList().sublist(moves.length > 3 ? moves.length - 3 : 0).join(' → ')
        : null;
    return Pressable(
      onTap: p?.messageId == null ? null : () => onJump(p!.messageId!),
      tooltip: p?.messageId == null ? null : '定位到这条立场的原文',
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.fromLTRB(8, 7, 8, 8),
        decoration: BoxDecoration(
          color: hi ? c.hover : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: c.divider),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            MemberAvatar(memberId: memberId, size: 22),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          app.nameOf(memberId),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text),
                        ),
                      ),
                      if (ready) ...[
                        const SizedBox(width: 5),
                        Tooltip(
                          message: '表示可以收敛',
                          child: Icon(Icons.check_circle_rounded, size: 13, color: c.success),
                        ),
                      ],
                      if (p?.inferred ?? false) ...[
                        const SizedBox(width: 5),
                        Tag('正文推断', color: c.textTertiary),
                      ],
                      const Spacer(),
                      if (confidence != null)
                        Text(confidence.toStringAsFixed(2), style: monoStyle(context, size: 11, color: c.textSecondary)),
                    ],
                  ),
                  if (confidence != null) ...[
                    const SizedBox(height: 4),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(2),
                      child: LinearProgressIndicator(
                        value: confidence.clamp(0.0, 1.0),
                        minHeight: 3,
                        backgroundColor: c.divider,
                        valueColor: AlwaysStoppedAnimation(c.accent),
                      ),
                    ),
                  ],
                  const SizedBox(height: 4),
                  Text(
                    p == null ? '尚未立论' : p.stance,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, height: 1.4, color: p == null ? c.textTertiary : c.textSecondary),
                  ),
                  if (trend != null) ...[
                    const SizedBox(height: 3),
                    Text('置信度 $trend', style: monoStyle(context, size: 10, color: c.textTertiary)),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _IssueRow extends StatelessWidget {
  const _IssueRow({required this.issue, required this.onJump});
  final DebateIssue issue;
  final ValueChanged<String> onJump;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final i = issue;
    final severity = switch (i.severity) {
      IssueSeverity.blocking => c.danger,
      IssueSeverity.major => c.warning,
      IssueSeverity.minor => c.textTertiary,
    };
    final status = switch (i.status) {
      IssueStatus.open => c.warning,
      IssueStatus.defended || IssueStatus.refined => c.info,
      IssueStatus.conceded || IssueStatus.resolved => c.success,
      IssueStatus.escalated => c.danger,
    };
    final answer = i.answer;
    return Pressable(
      onTap: i.challengeMessageId == null ? null : () => onJump(i.challengeMessageId!),
      tooltip: i.challengeMessageId == null ? null : '定位到这条质询的原文',
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.fromLTRB(9, 7, 9, 8),
        decoration: BoxDecoration(
          color: hi ? c.hover : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          border: Border(left: BorderSide(color: severity, width: 2.5)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 5,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(i.id, style: monoStyle(context, size: 10.5, color: c.textTertiary)),
                Tag(i.severity.label, color: severity),
                Tag(i.status.label, color: status, filled: true),
                Text(
                  '${app.nameOf(i.raisedBy)} → ${app.nameOf(i.target)} · 第 ${i.round} 轮',
                  style: TextStyle(fontSize: 11, color: c.textSecondary),
                ),
              ],
            ),
            if (i.claim.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                '“${i.claim}”',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, height: 1.4, fontStyle: FontStyle.italic, color: c.textTertiary),
              ),
            ],
            const SizedBox(height: 3),
            Text(
              i.objection,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, height: 1.4, color: c.text),
            ),
            if (answer != null) ...[
              const SizedBox(height: 4),
              Text(
                '${app.nameOf(i.target)}${answer.outcome.label}：${answer.explanation}',
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, height: 1.4, color: c.textSecondary),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
