import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../chat/member_call_views.dart' show callIcon, callTone;
import '../widgets/clamped.dart';
import '../widgets/common.dart';
import '../widgets/markdown_text.dart';
import '../widgets/member_avatar.dart';

/// 这一轮是谁、以什么身份交给他的。
@immutable
class TurnSender {
  const TurnSender({required this.label, this.memberId, this.stage, this.note});

  /// “你”“圆桌主持（宿主）”“Sol”“指挥者”。
  final String label;

  /// 有头像可画时的成员 ID（你、成员）；宿主 / 系统为空。
  final String? memberId;

  /// “第 1 轮 · 质询”“立论”“接力交接”。
  final String? stage;

  /// 额外说明，例如“本轮你被指定为反方”。
  final String? note;
}

/// 根据触发这一轮的消息判断来源：你的发言、讨论的阶段安排、接力交接或指挥派单。
TurnSender turnSenderOf(AppController app, Message reply, {String? authorId, Json meta = const {}}) {
  final stamp = DebateStamp.of(reply.meta);
  if (authorId == null) {
    return TurnSender(label: '未知来源', stage: stamp == null ? null : _stageOf(stamp.phase, stamp.round));
  }
  if (authorId == userId) {
    return TurnSender(
      label: '你',
      memberId: userId,
      stage: stamp?.phase == DebatePhase.position ? '立论 · 各自独立作答' : null,
    );
  }
  if (authorId == systemId) {
    final phase = DebatePhaseEvent.of(meta);
    if (phase != null && phase.isPhase) {
      return TurnSender(
        label: '圆桌主持（宿主）',
        stage: phase.phase == null ? null : _stageOf(phase.phase!, phase.round),
        note: phase.advocate == reply.authorId ? '这一轮被指定为反方：要为与多数相反的观点辩护' : null,
      );
    }
    final type = meta['type'];
    if (type == 'handoff' && meta['from'] is String) {
      final from = meta['from'] as String;
      return TurnSender(label: app.nameOf(from), memberId: from, stage: '接力交接');
    }
    if (meta['runId'] != null || (type is String && type.startsWith('orchestrator'))) {
      return const TurnSender(label: '指挥者', stage: '派单');
    }
    return TurnSender(label: '宿主', stage: stamp == null ? null : _stageOf(stamp.phase, stamp.round));
  }
  // 成员之间的点名往来：对方质疑 / 求助 / 交流，或回应了这位成员之前的点名。
  if (MemberCall.of(meta) case final call?) {
    return TurnSender(
      label: app.nameOf(authorId),
      memberId: authorId,
      stage: switch (call.intent) {
        CallIntent.challenge => '质疑',
        CallIntent.ask => '求助',
        CallIntent.talk => '交流',
      },
      note: call.expectReply
          ? '回复会交回 ${app.nameOf(authorId)}，并唤醒 TA 继续'
          : '回复会交给 ${app.nameOf(authorId)}，不会唤醒 TA',
    );
  }
  if (CallReply.of(meta) case final back? when back.caller == reply.authorId) {
    return TurnSender(
      label: app.nameOf(authorId),
      memberId: authorId,
      stage: switch (back.intent) {
        CallIntent.challenge => '回应质疑',
        CallIntent.ask => '答复求助',
        CallIntent.talk => '回复',
      },
      note: '这是对 ${app.nameOf(reply.authorId)} 之前点名的回应；结论交回最初请 TA 回答的人，不再唤醒对方',
    );
  }
  return TurnSender(label: app.nameOf(authorId), memberId: authorId, stage: '成员点名');
}

String _stageOf(DebatePhase phase, int round) => switch (phase) {
      DebatePhase.challenge || DebatePhase.rebuttal => '第 $round 轮 · ${phase.label}',
      DebatePhase.position => '立论 · 各自独立作答',
      _ => phase.label,
    };

/// 提示词里“要他做的事”的分段；其余（公开消息、记忆、工作目录……）是附带的参考材料。
const _primaryKinds = {'request', 'debate', 'call', 'handoff', 'quote', 'workItem', 'approvedPlan', 'review', 'planGate'};

String _segmentTitle(TurnContextSegment s) => switch (s.kind) {
      'request' => '原始问题',
      'debate' => '这一阶段要做的事（宿主的讨论简报）',
      'call' => '成员之间的往来（宿主的说明）',
      'handoff' => '上一位交接过来的结论',
      'delivery' => '圆桌通用规则',
      _ => s.title.isEmpty ? s.kind : s.title,
    };

/// 卡片详情的「往来」页：只讲三件事——
/// 1. 收到：谁交给他、实际发给他的提示词；
/// 2. 回复：他的公开回复、交给了谁；
/// 3. 决定：他在讨论里提交的立场、质询、答辩、裁决（或接力交给了谁）。
class TurnExchange extends StatefulWidget {
  const TurnExchange({super.key, required this.room, required this.message, this.fallbackSource});

  final RoomController room;
  final Message message;

  /// 本地还没加载触发消息时，宿主在 processPanel 里带回的摘要。
  final SourceMessageBrief? fallbackSource;

  @override
  State<TurnExchange> createState() => _TurnExchangeState();
}

class _TurnExchangeState extends State<TurnExchange> {
  TurnContext? _context;
  Object? _error;
  bool _loading = false;
  bool _requested = false;
  bool _showReference = false;

  String get _key => widget.message.processRef?.turnKey ?? widget.message.id;

  @override
  void didUpdateWidget(covariant TurnExchange oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.message.id != widget.message.id) {
      _context = null;
      _error = null;
      _requested = false;
    }
  }

  void _load(AppController app) {
    if (_requested || !(app.capabilities.turnContext || app.isDemo)) return;
    _requested = true;
    _loading = true;
    unawaited(() async {
      try {
        final ctx = await widget.room.backend.turnContext(widget.room.roomId, _key);
        if (mounted) setState(() => _context = ctx);
      } on Object catch (e) {
        if (mounted) setState(() => _error = e);
      } finally {
        if (mounted) setState(() => _loading = false);
      }
    }());
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    _load(app);
    final m = widget.message;
    final c = context.colors;
    final local = m.replyToId == null ? null : widget.room.byId(m.replyToId!)?.value;
    final brief = local == null ? widget.fallbackSource : null;
    final source = local ??
        (brief == null || brief.authorId.isEmpty
            ? null
            : Message(
                id: brief.id,
                roomId: widget.room.roomId,
                authorId: brief.authorId,
                createdAt: brief.createdAt ?? m.createdAt,
                body: brief.truncated ? '${brief.body}\n\n（触发消息较长，只显示了开头）' : brief.body,
              ));
    final sender = turnSenderOf(app, m, authorId: source?.authorId, meta: source?.meta ?? const {});
    final recipients = widget.room.effectiveRecipientsOf(m);
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 28),
      children: [
        _Section(
          icon: Icons.move_to_inbox_outlined,
          tone: c.info,
          title: '收到',
          trailing: source == null ? null : clockLabel(source.createdAt),
          child: _received(context, app, sender, source),
        ),
        const SizedBox(height: 14),
        _Section(
          icon: Icons.forum_outlined,
          tone: memberStyle(m.authorId, name: app.nameOf(m.authorId)).ink(c.isDark),
          title: '${app.nameOf(m.authorId)} 的回复',
          trailing: m.isStreaming ? '还在写' : clockLabel(m.createdAt),
          child: _reply(context, app, m, recipients),
        ),
        const SizedBox(height: 14),
        _Section(
          icon: Icons.fact_check_outlined,
          tone: c.success,
          title: '${app.nameOf(m.authorId)} 的决定',
          child: _decision(context, app, m, recipients),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------- 收到

  Widget _received(BuildContext context, AppController app, TurnSender sender, Message? source) {
    final c = context.colors;
    final ctx = _context;
    final shown = source?.body.trim() ?? '';
    final primary = [
      for (final s in ctx?.segments ?? const <TurnContextSegment>[])
        // 原始问题就是上面列出的触发消息时不再重复。
        if (_primaryKinds.contains(s.kind) && !(s.kind == 'request' && s.text.trim() == shown)) s,
    ];
    final reference = [
      for (final s in ctx?.segments ?? const <TurnContextSegment>[])
        if (!_primaryKinds.contains(s.kind) && s.text.trim().isNotEmpty) s,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            if (sender.memberId != null) ...[
              MemberAvatar(memberId: sender.memberId!, size: 22, ring: false),
              const SizedBox(width: 8),
            ] else ...[
              Icon(Icons.hub_outlined, size: 18, color: c.textSecondary),
              const SizedBox(width: 8),
            ],
            Flexible(
              child: Text.rich(
                TextSpan(children: [
                  const TextSpan(text: '来自 '),
                  TextSpan(text: sender.label, style: TextStyle(fontWeight: FontWeight.w700, color: c.text)),
                ]),
                style: TextStyle(fontSize: 13, color: c.textSecondary),
              ),
            ),
            if (sender.stage != null) ...[
              const SizedBox(width: 8),
              Tag(sender.stage!, color: c.accent, icon: Icons.flag_outlined),
            ],
          ],
        ),
        if (sender.note != null) ...[
          const SizedBox(height: 6),
          Text(sender.note!, style: TextStyle(fontSize: 12, color: c.warning)),
        ],
        if (source != null && source.body.trim().isNotEmpty) ...[
          const SizedBox(height: 8),
          _Quote(
            label: source.authorId == userId
                ? '你的原话'
                : source.authorId == systemId
                    ? '宿主的安排'
                    : '${app.nameOf(source.authorId)} 的消息',
            child: ClampedContent(
              maxHeight: source.authorId == userId ? 200 : 150,
              child: MarkdownText(
                source.body,
                fontSize: source.authorId == userId ? 13.5 : 13,
                color: source.authorId == userId ? null : c.textSecondary,
              ),
            ),
          ),
        ],
        const SizedBox(height: 10),
        if (_loading)
          Row(
            children: [
              const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.8)),
              const SizedBox(width: 8),
              Text('正在取回实际发出的提示词…', style: TextStyle(fontSize: 12, color: c.textTertiary)),
            ],
          )
        else if (ctx == null) ...[
          if (_error != null)
            Text('没能取回提示词：$_error', style: TextStyle(fontSize: 12, color: c.danger))
          else
            Text('这台主机没有保存这一轮实际发出的提示词，以上面的消息为准。',
                style: TextStyle(fontSize: 12, color: c.textTertiary)),
        ] else ...[
          Text('实际发给 ${app.nameOf(widget.message.authorId)} 的提示词',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.textSecondary)),
          const SizedBox(height: 6),
          for (final s in primary) ...[
            _Quote(
              label: _segmentTitle(s),
              child: ClampedContent(
                maxHeight: s.kind == 'debate' ? 320 : 180,
                child: s.kind == 'request'
                    ? MarkdownText(s.text, fontSize: 13.5)
                    : SelectableText(s.text.trim(), style: TextStyle(fontSize: 12.5, height: 1.55, color: c.text)),
              ),
            ),
            const SizedBox(height: 8),
          ],
          if (primary.isEmpty)
            Text('除上面的消息外没有单独的任务说明，按圆桌规则回应。', style: TextStyle(fontSize: 12, color: c.textTertiary)),
          if (reference.isNotEmpty) _referenceToggle(context, reference),
        ],
      ],
    );
  }

  Widget _referenceToggle(BuildContext context, List<TurnContextSegment> reference) {
    final c = context.colors;
    final summary = reference.map((s) => _segmentTitle(s)).join('、');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Pressable(
          onTap: () => setState(() => _showReference = !_showReference),
          pressScale: 0.99,
          builder: (context, hi, _) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                Icon(_showReference ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 16, color: c.textTertiary),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    _showReference ? '收起附带的参考材料' : '附带的参考材料：$summary',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: hi ? c.text : c.textTertiary),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (_showReference)
          for (final s in reference) ...[
            const SizedBox(height: 6),
            _Quote(
              label: '${_segmentTitle(s)} · ${s.chars > 0 ? s.chars : s.text.length} 字',
              child: ClampedContent(
                maxHeight: 160,
                child: SelectableText(s.text.trim(), style: monoStyle(context, size: 11.5, color: c.textSecondary)),
              ),
            ),
          ],
      ],
    );
  }

  // ---------------------------------------------------------------------- 回复

  Widget _reply(BuildContext context, AppController app, Message m, List<String> recipients) {
    final c = context.colors;
    final body = widget.room.effectiveBodyOf(m).trim();
    final failed = m.state == MessageState.failed || m.state == MessageState.uncertain;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (recipients.isNotEmpty && !failed)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Icon(Icons.subdirectory_arrow_right_rounded, size: 15, color: c.textTertiary),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    '${m.isStreaming ? '写完后交给' : '交给了'} ${recipients.map(app.nameOf).join('、')}',
                    style: TextStyle(fontSize: 12.5, color: c.textSecondary),
                  ),
                ),
              ],
            ),
          ),
        if (failed)
          _Notice(
            tone: c.danger,
            text: '这一轮没有完成${body.isEmpty ? '' : '：${failureReason(body)}'}',
          )
        else if (m.state == MessageState.cancelled)
          _Notice(tone: c.textTertiary, text: '这一轮被停止了')
        else if (body.isEmpty)
          Text(m.isStreaming ? '还在思考，回复写出来后会显示在这里。' : '（没有正文）',
              style: TextStyle(fontSize: 13, color: c.textTertiary))
        else
          MarkdownText(body, room: widget.room, memberId: m.authorId, turnKey: m.processRef?.turnKey, fontSize: 13.5, caretColor: m.isStreaming ? c.accent : null),
      ],
    );
  }

  // ---------------------------------------------------------------------- 决定

  Widget _decision(BuildContext context, AppController app, Message m, List<String> recipients) {
    final c = context.colors;
    final stamp = DebateStamp.of(m.meta);
    if (m.state == MessageState.failed || m.state == MessageState.uncertain || m.state == MessageState.cancelled) {
      return Text(
        m.state == MessageState.cancelled ? '这一轮被停止了，没有做出决定。' : '这一轮没有完成，没有做出决定。',
        style: TextStyle(fontSize: 12.5, color: c.textTertiary),
      );
    }
    if (stamp == null) {
      // 回合里点名了其他成员（交流 / 质疑 / 求助）：点名本身就是这一轮的决定，进行中也列出来。
      final calls = <Widget>[
        for (final post in widget.room.callPostsOf(m.id))
          if (post.value.call case final call?)
            _Line(
              icon: callIcon(call.intent),
              tone: callTone(c, call.intent),
              title: '${call.intent.phrase(call.targets.map(app.nameOf).join('、'))}'
                  '${call.expectReply ? ' · 回复会交回并唤醒 ${app.nameOf(m.authorId)}' : ''}',
              body: post.value.body,
            ),
      ];
      if (m.isStreaming) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ...calls,
            Text('还在进行，结束后这里会写出这一轮的决定。', style: TextStyle(fontSize: 12.5, color: c.textTertiary)),
          ],
        );
      }
      final toUser = recipients.contains(userId);
      final members = [for (final id in recipients) if (id != userId) app.nameOf(id)];
      final back = m.callReply;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ...calls,
          if (back != null)
            _Line(
              icon: Icons.reply_rounded,
              tone: callTone(c, back.intent),
              title: back.intent.answerPhrase(app.nameOf(back.caller)),
              body: back.wakes
                  ? '这段回复交回 ${app.nameOf(back.caller)}，并唤醒 TA 决定接受、继续追问还是收尾。'
                  : '这段回复交给 ${app.nameOf(back.caller)}，不会唤醒 TA。',
            )
          else
            _Line(
              icon: Icons.send_outlined,
              tone: c.textSecondary,
              title: members.isNotEmpty ? '把结果交给 ${members.join('、')}' : (toUser ? '把结果交回给你' : '直接回复'),
              body: members.isNotEmpty
                  ? '这一轮没有讨论里的结构化表态，这段回复就是交给下一位的内容。'
                  : toUser
                      ? '这一轮到此结束，上面的回复就是结果；有新要求直接在输入框发消息。'
                      : null,
            ),
        ],
      );
    }
    final task = widget.room.task;
    final debate = task != null && task.id == stamp.taskId ? task.debate : null;
    final issues = {for (final i in debate?.issues ?? const <DebateIssue>[]) i.id: i};
    final lines = <Widget>[];

    if (stamp.phase == DebatePhase.verdict) {
      final verdict = debate?.verdict;
      lines.add(_Line(
        icon: Icons.gavel_rounded,
        tone: c.success,
        title: '裁决${(verdict?.confidence ?? stamp.confidence) == null ? '' : ' · 置信度 ${_pct(verdict?.confidence ?? stamp.confidence!)}'}',
        body: verdict?.recommendation ?? stamp.recommendation ?? '（见上面的回复）',
      ));
      if (verdict != null) {
        for (final s in verdict.consensus) {
          lines.add(_Line(icon: Icons.handshake_outlined, tone: c.success, title: '共识', body: s));
        }
        for (final d in verdict.dissent) {
          lines.add(_Line(icon: Icons.call_split_rounded, tone: c.warning, title: '保留分歧 · ${app.nameOf(d.member)}', body: d.argument));
        }
        for (final q in verdict.openQuestions) {
          lines.add(_Line(icon: Icons.help_outline_rounded, tone: c.warning, title: '还没定的问题', body: q));
        }
      }
      lines.add(_Line(
        icon: (verdict?.needsUser ?? stamp.needsUser) ? Icons.how_to_vote_outlined : Icons.check_circle_outline,
        tone: (verdict?.needsUser ?? stamp.needsUser) ? c.warning : c.success,
        title: (verdict?.needsUser ?? stamp.needsUser) ? '需要你拍板' : '不需要你再决定什么',
        body: (verdict?.needsUser ?? stamp.needsUser)
            ? '看上面列出的分歧和问题，直接在输入框回复你的决定即可。'
            : '讨论到此结束；想继续追问，直接在输入框发消息。',
      ));
    } else {
      if (stamp.stance != null && stamp.stance!.isNotEmpty) {
        final extras = [
          if (stamp.confidence != null) '置信度 ${_pct(stamp.confidence!)}',
          if (stamp.ready != null) stamp.ready! ? '表示可以收敛' : '还不能收敛',
        ];
        lines.add(_Line(
          icon: Icons.flag_outlined,
          tone: c.accent,
          title: '${stamp.phase == DebatePhase.position ? '立场' : '更新后的立场'}${extras.isEmpty ? '' : ' · ${extras.join(' · ')}'}',
          body: stamp.stance,
        ));
      }
      for (final ch in stamp.challenges) {
        final issue = issues[ch.issueId];
        lines.add(_Line(
          icon: Icons.bolt_rounded,
          tone: ch.severity == IssueSeverity.blocking ? c.danger : c.warning,
          title: '质询 ${app.nameOf(ch.target)} · ${ch.severity.label}${ch.issueId.isEmpty ? '' : ' · ${ch.issueId}'}',
          body: [
            if (issue != null && issue.claim.isNotEmpty) '针对：${issue.claim}',
            issue?.objection ?? ch.objection,
            if (issue != null) '后来：${issue.status.label}',
          ].join('\n'),
        ));
      }
      for (final a in stamp.answers) {
        final issue = issues[a.issueId];
        lines.add(_Line(
          icon: switch (a.outcome) {
            IssueOutcome.concede => Icons.handshake_outlined,
            IssueOutcome.defend => Icons.shield_outlined,
            IssueOutcome.refine => Icons.edit_note_rounded,
          },
          tone: a.outcome == IssueOutcome.concede ? c.success : c.info,
          title: '${a.outcome.label} · 回应 ${app.nameOf(a.challenger)} 的 ${a.issueId}',
          body: [
            if (issue != null && issue.objection.isNotEmpty) '对方的质询：${issue.objection}',
            if (issue?.answer != null && issue!.answer!.explanation.isNotEmpty)
              '${app.nameOf(m.authorId)} 的回应：${issue.answer!.explanation}',
          ].join('\n'),
        ));
      }
      if (stamp.phase == DebatePhase.challenge && stamp.challenges.isEmpty) {
        lines.add(_Line(icon: Icons.do_not_disturb_on_outlined, tone: c.textTertiary, title: '这一轮没有提出新的质询'));
      }
      if (stamp.phase == DebatePhase.rebuttal && stamp.answers.isEmpty) {
        lines.add(_Line(icon: Icons.do_not_disturb_on_outlined, tone: c.textTertiary, title: '没有逐条回应指向自己的质询'));
      }
      if (lines.isEmpty) {
        lines.add(_Line(icon: Icons.info_outline_rounded, tone: c.textTertiary, title: '没有提交结构化的表态，以上面的回复为准'));
      }
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: lines);
  }
}

String _pct(double v) => v.toStringAsFixed(2);

/// 失败回合里宿主记下的原因，换成看得懂的话。
String failureReason(String raw) {
  final text = raw.trim();
  if (text == 'TimeoutError' || text.endsWith('TimeoutError')) return '等待模型返回超时（旧版主机有 15 分钟上限，新版已取消）';
  if (text.contains('network issue') || text.contains('网络')) return '模型服务的网络中断了';
  if (text.contains('ConnectionError') || text.contains('Connection lost') || text.contains('stdout closed')) {
    return '和成员的运行时断开了连接';
  }
  return text.length > 300 ? '${text.substring(0, 300)}…' : text;
}

class _Section extends StatelessWidget {
  const _Section({required this.icon, required this.tone, required this.title, required this.child, this.trailing});
  final IconData icon;
  final Color tone;
  final String title;
  final String? trailing;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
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
              Icon(icon, size: 16, color: tone),
              const SizedBox(width: 7),
              Expanded(
                child: Text(title, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: c.text)),
              ),
              if (trailing != null) Text(trailing!, style: monoStyle(context, size: 10.5, color: c.textTertiary)),
            ],
          ),
          const SizedBox(height: 10),
          child,
        ],
      ),
    );
  }
}

class _Quote extends StatelessWidget {
  const _Quote({required this.label, required this.child});
  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
      decoration: BoxDecoration(
        color: c.codeBg,
        borderRadius: BorderRadius.circular(10),
        border: Border(left: BorderSide(color: c.accent.withValues(alpha: 0.5), width: 2.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c.textTertiary)),
          const SizedBox(height: 5),
          child,
        ],
      ),
    );
  }
}

class _Line extends StatelessWidget {
  const _Line({required this.icon, required this.tone, required this.title, this.body});
  final IconData icon;
  final Color tone;
  final String title;
  final String? body;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(padding: const EdgeInsets.only(top: 1), child: Icon(icon, size: 15, color: tone)),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                if (body != null && body!.trim().isNotEmpty) ...[
                  const SizedBox(height: 3),
                  SelectableText(body!.trim(), style: TextStyle(fontSize: 12.5, height: 1.5, color: c.textSecondary)),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({required this.tone, required this.text});
  final Color tone;
  final String text;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: tone.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: tone.withValues(alpha: 0.35)),
        ),
        child: Text(text, style: TextStyle(fontSize: 12.5, color: tone)),
      );
}
